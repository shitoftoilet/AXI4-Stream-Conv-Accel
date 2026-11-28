#=============================================================================
# run_synth.tcl  --  综合 + 时序/资源对比（PIPE=1 vs PIPE=0）
#-----------------------------------------------------------------------------
# 目的：拿到「流水线对时序改善」的真实数据，这是报告/面试的核心证据。
#
# 用法（必须放在纯 ASCII 路径下）：
#   E:\Xilinx\2025.1\Vivado\bin\vivado.bat -mode batch -source run_synth.tcl
#
# 输出：
#   build/synth/PIPE1/       完整工程
#   build/synth/PIPE0/       完整工程
#   build/synth_report.txt   对比汇总（自动生成）
#=============================================================================

set ROOT [file normalize [file dirname [info script]]]
set PART "xc7a35ticsg324-1L"

# 目标时钟周期（ns）= 100 MHz
set TARGET_PERIOD 10.000

foreach PIPE_VAL {1 0} {

    set PROJ "$ROOT/build/synth/PIPE$PIPE_VAL"
    file delete -force $PROJ
    create_project "synth_pipe$PIPE_VAL" $PROJ -part $PART -force

    add_files -norecurse [list \
        "$ROOT/rtl/line_buffer_3x3.v" \
        "$ROOT/rtl/conv_mac_3x3.v" \
        "$ROOT/rtl/axis_data_fifo.v" \
        "$ROOT/rtl/conv_win_top.v" \
    ]

    # 顶层包装：把 PIPE 参数固定下来，方便综合时切换
    set WRAP "$PROJ/top_wrapper.v"
    set fd [open $WRAP w]
    puts $fd "// auto-generated wrapper, PIPE = $PIPE_VAL"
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
    puts $fd "        .PIPE($PIPE_VAL)"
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

    # 约束：100 MHz 时钟 + IO 时序
    set XDC "$PROJ/timing.xdc"
    set fdx [open $XDC w]
    puts $fdx "create_clock -period $TARGET_PERIOD -name sys_clk \[get_ports clk\]"
    puts $fdx "set_input_delay  -clock sys_clk 2.000 \[get_ports {s_axis_tdata\[\*\] s_axis_tvalid s_axis_tlast w_in\[\*\]}\]"
    puts $fdx "set_output_delay -clock sys_clk 2.000 \[get_ports {m_axis_tdata\[\*\] m_axis_tvalid m_axis_tlast}\]"
    close $fdx
    add_files -fileset constrs_1 -norecurse $XDC

    puts "=== 开始综合 PIPE=$PIPE_VAL ==="
    synth_design -top top_wrapper -part $PART
    puts "=== 综合完成 PIPE=$PIPE_VAL ==="

    set RPT "$PROJ/reports"
    file mkdir $RPT
    report_timing_summary -file "$RPT/timing_summary.rpt"
    report_timing -max_paths 10 -sort_by slack -file "$RPT/timing_paths.rpt"
    report_utilization -file "$RPT/utilization.rpt"
    write_checkpoint -force "$RPT/post_synth.dcp"
}

# ---------------------------------------------------------------------------
# 汇总对比
#
# 注意 timing_summary.rpt 的表格是「表头 / 分隔线 / 数据行」三行结构，
# 早期版本用单个 regexp 抓 WNS，结果 WHS 也抓到同一个数（表格宽度对不齐）。
# 这里改成先定位表头，再取紧跟其后的第一条数据行，按空白切分取列。
# 列顺序：WNS TNS TNS_FAIL TNS_TOT WHS THS THS_FAIL THS_TOT ...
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
        LUT   { if {[regexp {Slice LUTs\*\s*\|\s*(\d+)} $u -> n]} { return $n } }
        FF    { if {[regexp {Slice Registers\s*\|\s*(\d+)} $u -> n]} { return $n } }
        DSP   { if {[regexp {DSPs\s*\|\s*(\d+)} $u -> n]} { return $n } }
    }
    return ""
}

set SUMMARY "$ROOT/build/synth_report.txt"
set fs [open $SUMMARY w]
fconfigure $fs -encoding utf-8
puts $fs "==================================================================="
puts $fs " Synthesis comparison  |  part: $PART  |  target: $TARGET_PERIOD ns (100 MHz)"
puts $fs " Clock: sys_clk 10 ns ; IO constraint: input/output delay 2 ns"
puts $fs "==================================================================="
puts $fs ""

foreach PIPE_VAL {1 0} {
    set RPT "$ROOT/build/synth/PIPE$PIPE_VAL/reports"
    puts $fs "-----------------------------"
    puts $fs " PIPE = $PIPE_VAL"
    puts $fs "-----------------------------"

    set row [read_metric_row "$RPT/timing_summary.rpt"]
    if {[llength $row] >= 6} {
        puts $fs [format "  WNS            : %8s ns" [lindex $row 0]]
        puts $fs [format "  TNS            : %8s ns" [lindex $row 1]]
        puts $fs [format "  WHS            : %8s ns" [lindex $row 4]]
        puts $fs [format "  Failing EP     : %8s"    [lindex $row 2]]
    }
    foreach {key label} {LUT {Slice LUTs} FF {Slice Registers} DSP {DSP48E1}} {
        set v [read_util "$RPT/utilization.rpt" $key]
        if {$v ne ""} { puts $fs [format "  %-14s : %8s" $label $v] }
    }
    puts $fs ""
}
close $fs
puts "=== 汇总写入: $SUMMARY ==="
