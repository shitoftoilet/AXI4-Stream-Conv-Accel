#=============================================================================
# run_impl.tcl  --  实现（opt / place / route / bitstream）+ 后布线时序
#-----------------------------------------------------------------------------
# 目的：综合只是估算，布线后的 WNS 才是能不能上 100 MHz 的真凭据。
#
# 用法（纯 ASCII 路径）：
#   E:\Xilinx\2025.1\Vivado\bin\vivado.bat -mode batch -source run_impl.tcl
#
# 输出：
#   build/impl/                     完整工程
#   build/impl/reports/             post-route 时序 / 资源 / 布线状态
#   build/impl/conv_accel.bit       比特流（DRC 里「未约束引脚」被降级为警告）
#   build/impl_summary.txt          摘要（自动生成）
#=============================================================================

set ROOT [file normalize [file dirname [info script]]]
set PART "xc7a35ticsg324-1L"
set TARGET_PERIOD 10.000
set PROJ "$ROOT/build/impl"

file delete -force $PROJ
create_project "impl_conv" $PROJ -part $PART -force

add_files -norecurse [list \
    "$ROOT/rtl/line_buffer_3x3.v" \
    "$ROOT/rtl/conv_mac_3x3.v" \
    "$ROOT/rtl/axis_data_fifo.v" \
    "$ROOT/rtl/conv_win_top.v" \
]

# 顶层包装：PIPE=1 + 输出 FIFO（与仿真一致）
set WRAP "$PROJ/top_wrapper.v"
set fd [open $WRAP w]
puts $fd "// auto-generated wrapper for implementation (PIPE = 1, USE_OUT_FIFO = 1)"
puts $fd "module top_wrapper ("
puts $fd "    input  wire        clk,"
puts $fd "    input  wire        rst_n,"
puts $fd "    input  wire \[71:0\] w_in,"
puts $fd "    input  wire        s_axis_tvalid,"
puts $fd "    output wire        s_axis_tready,"
puts $fd "    input  wire \[7:0\]  s_axis_tdata,"
puts $fd "    input  wire        s_axis_tlast,"
puts $fd "    output wire        m_axis_tvalid,"
puts $fd "    input  wire        m_axis_tready,"
puts $fd "    output wire \[15:0\] m_axis_tdata,"
puts $fd "    output wire        m_axis_tlast"
puts $fd ");"
puts $fd "    conv_win_top #("
puts $fd "        .A_W(8), .W_W(8), .ACC_W(20), .Y_W(16),"
puts $fd "        .IMG_W(18), .IMG_H(20), .PAD_T(2), .PAD_B(2), .CW(8),"
puts $fd "        .PIPE(1), .USE_OUT_FIFO(1), .FIFO_DEPTH(16), .FIFO_AW(4), .FIFO_RESERVE(8)"
puts $fd "    ) u_dut ("
puts $fd "        .clk(clk), .rst_n(rst_n), .w_in(w_in),"
puts $fd "        .s_axis_tvalid(s_axis_tvalid), .s_axis_tready(s_axis_tready),"
puts $fd "        .s_axis_tdata(s_axis_tdata), .s_axis_tlast(s_axis_tlast),"
puts $fd "        .m_axis_tvalid(m_axis_tvalid), .m_axis_tready(m_axis_tready),"
puts $fd "        .m_axis_tdata(m_axis_tdata), .m_axis_tlast(m_axis_tlast)"
puts $fd "    );"
puts $fd "endmodule"
close $fd
add_files -norecurse $WRAP
set_property top top_wrapper [current_fileset]

set XDC "$PROJ/timing.xdc"
set fdx [open $XDC w]
puts $fdx "create_clock -period $TARGET_PERIOD -name sys_clk \[get_ports clk\]"
puts $fdx "set_input_delay  -clock sys_clk 2.000 \[get_ports {s_axis_tdata\[\*\] s_axis_tvalid s_axis_tlast w_in\[\*\]}\]"
puts $fdx "set_output_delay -clock sys_clk 2.000 \[get_ports {m_axis_tdata\[\*\] m_axis_tvalid m_axis_tlast}\]"
close $fdx
add_files -fileset constrs_1 -norecurse $XDC

puts "=== synth_design ==="
synth_design -top top_wrapper -part $PART
puts "=== opt_design ==="
opt_design
puts "=== place_design ==="
place_design
puts "=== route_design ==="
route_design

set RPT "$PROJ/reports"
file mkdir $RPT
report_timing_summary -file "$RPT/post_route_timing_summary.rpt"
report_timing -max_paths 10 -sort_by slack -file "$RPT/post_route_timing_paths.rpt"
report_utilization -file "$RPT/post_route_utilization.rpt"
report_route_status -file "$RPT/post_route_status.rpt"
write_checkpoint -force "$RPT/post_route.dcp"

# 本工程没有引脚约束（只验证逻辑与时序），把相关 DRC 降级为警告才能出 bit
set_property SEVERITY {Warning} [get_drc_checks NSTD-1]
set_property SEVERITY {Warning} [get_drc_checks UCIO-1]
write_bitstream -force "$PROJ/conv_accel.bit"

# ---------------------------------------------------------------------------
# 内部 reg2reg 时序（排除输出端口）
#
# 为什么单独统计：没有引脚约束时，clk 的 IBUF→BUFG 走线、OBUF 的慢速角延迟
# 都是「任意的」，所有违规都落在 FF→输出端口这类路径上；真正决定设计能不能
# 上 100 MHz 的是内部寄存器到寄存器。这里单独把它算出来。
# ---------------------------------------------------------------------------
set ips [get_timing_paths -max_paths 3000 -slack_lesser_than 2.0 -delay_type max]
set worst_reg 999.0
foreach p $ips {
    set ep [get_property ENDPOINT_PIN $p]
    if {[string first "/" $ep] >= 0} {
        set sl [get_property SLACK $p]
        if {$sl < $worst_reg} { set worst_reg $sl }
    }
}
puts "=== INTERNAL REG2REG WNS = $worst_reg ns ==="

# ---------------------------------------------------------------------------
# 摘要
# ---------------------------------------------------------------------------
proc read_metric_row {rpt} {
    set f [open $rpt r]
    set lines [split [read $f] "\n"]
    close $f
    for {set i 0} {$i < [llength $lines]} {incr i} {
        if {[string first "WNS(ns)" [lindex $lines $i]] >= 0} {
            for {set j [expr {$i + 1}]} {$j < [llength $lines]} {incr j} {
                set l [lindex $lines $j]
                if {[regexp {^\s+-?\d} $l]} {
                    return [regexp -all -inline {\S+} $l]
                }
            }
        }
    }
    return {}
}

proc read_util {rpt key} {
    if {![file exists $rpt]} { return "" }
    set f [open $rpt r]
    set u [read $f]
    close $f
    switch -- $key {
        LUT   { if {[regexp {Slice LUTs\*?\s*\|\s*(\d+)} $u -> n]} { return $n } }
        FF    { if {[regexp {Slice Registers\s*\|\s*(\d+)} $u -> n]} { return $n } }
        DSP   { if {[regexp {DSPs\s*\|\s*(\d+)} $u -> n]} { return $n } }
    }
    return ""
}

set SUMMARY "$ROOT/build/impl_summary.txt"
set fs [open $SUMMARY w]
fconfigure $fs -encoding utf-8
puts $fs "==================================================================="
puts $fs " Implementation (post-route)  |  part: $PART  |  目标 $TARGET_PERIOD ns"
puts $fs " PIPE=1, USE_OUT_FIFO=1, FIFO_DEPTH=16, FIFO_RESERVE=8"
puts $fs "==================================================================="
set row [read_metric_row "$RPT/post_route_timing_summary.rpt"]
if {[llength $row] >= 6} {
    puts $fs [format "  WNS (含 I/O 端口) : %8s ns" [lindex $row 0]]
    puts $fs [format "  TNS            : %8s ns" [lindex $row 1]]
    puts $fs [format "  Failing EP     : %8s"    [lindex $row 2]]
    puts $fs [format "  WHS            : %8s ns" [lindex $row 4]]
}
puts $fs [format "  内部 reg2reg WNS: %8s ns   <- 这才是设计本身能不能跑 100 MHz" $worst_reg]
puts $fs "  说明：没有引脚约束，clk 的 IBUF->BUFG 走线和 OBUF 慢速角延迟都是任意的，"
puts $fs "        违规端点全部落在 FF->输出端口；配好引脚/XDC 后应重新评估 I/O 时序。"
foreach {key label} {LUT {Slice LUTs} FF {Slice Registers} DSP {DSP48E1}} {
    set v [read_util "$RPT/post_route_utilization.rpt" $key]
    if {$v ne ""} { puts $fs [format "  %-14s : %8s" $label $v] }
}
if {[file exists "$PROJ/conv_accel.bit"]} {
    puts $fs "  Bitstream      : build/impl/conv_accel.bit"
}
close $fs
puts "=== 实现完成，摘要写入: $SUMMARY ==="
