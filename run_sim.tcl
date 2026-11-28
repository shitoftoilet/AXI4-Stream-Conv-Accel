#=============================================================================
# run_sim.tcl  --  Vivado 行为仿真（命令行模式）
#-----------------------------------------------------------------------------
# 用法（在 Vivado Tcl Console 里）：
#     cd <项目根目录>
#     source run_sim.tcl
#
# 或从 Windows 命令行：
#     E:\Xilinx\2025.1\Vivado\bin\vivado.bat -mode batch -source run_sim.tcl
#
# 需要先运行： python tb/Python/gen_stim.py
#=============================================================================

set ROOT [file normalize [file dirname [info script]]]

puts "=== ROOT = $ROOT ==="

# ---------------------------------------------------------------------------
# 创建工程
# ---------------------------------------------------------------------------
set PROJ "$ROOT/build/sim_proj"
# 旧工程先删；上次 xsimk 没退时文件会被锁住，这里只告警不中断
if {[catch {file delete -force $PROJ} err]} {
    puts "WARNING: 旧工程删不干净（$err），继续用 -force 覆盖"
}
create_project sim_proj $PROJ -part xc7a35ticsg324-1L -force

# ---------------------------------------------------------------------------
# 添加源文件
# ---------------------------------------------------------------------------
set RTL_FILES [list \
    "$ROOT/rtl/line_buffer_3x3.v" \
    "$ROOT/rtl/conv_mac_3x3.v" \
    "$ROOT/rtl/axis_data_fifo.v" \
    "$ROOT/rtl/conv_win_top.v" \
]
foreach f $RTL_FILES {
    if {![file exists $f]} {
        puts "ERROR: 源文件不存在: $f"
        exit 1
    }
    add_files -norecurse $f
    puts "  added RTL: [file tail $f]"
}

set TB_FILES [list "$ROOT/tb/tb_conv_win.v"]
foreach f $TB_FILES {
    if {![file exists $f]} {
        puts "ERROR: TB 文件不存在: $f"
        exit 1
    }
    add_files -fileset sim_1 -norecurse $f
    puts "  added TB:  [file tail $f]"
}

# ---------------------------------------------------------------------------
# 仿真目录：TB 用相对路径读激励，xsim 在 <proj>.sim/sim_1/behav/xsim 下运行。
# 最稳妥的做法：直接在这里算出所有候选目录并逐个拷贝。
# ---------------------------------------------------------------------------
set CANDIDATE_DIRS [list \
    "$PROJ/sim_1/new" \
    "$PROJ.sim/sim_1/behav/xsim" \
    "$ROOT/build/sim_proj/sim_proj.sim/sim_1/behav/xsim" \
]
foreach d $CANDIDATE_DIRS {
    file mkdir $d
    foreach f {stimulus.mem stim_last.mem weights.mem expected.txt} {
        set src "$ROOT/tb/$f"
        if {[file exists $src]} {
            file copy -force $src "$d/$f"
        } else {
            puts "WARNING: 激励文件不存在: $src （请先运行 gen_stim.py）"
        }
    }
    puts "  stim -> $d"
}

# ---------------------------------------------------------------------------
# 设置顶层与仿真参数
# ---------------------------------------------------------------------------
set_property top tb_conv_win [get_filesets sim_1]
set_property top_lib xil_defaultlib [get_filesets sim_1]
set_property -name {xsim.simulate.runtime} -value {all} -objects [get_filesets sim_1]

# 反压测试：设置环境变量 BP=1 即可（编译加 `define BP_TEST，TB 换成随机 tready）
if {[info exists ::env(BP)] && $::env(BP) eq "1"} {
    set_property verilog_define {BP_TEST} [get_filesets sim_1]
    puts "  模式: 反压测试（BP_TEST 已定义，TB 用随机 tready）"
} else {
    puts "  模式: 常规测试（下游 tready 恒 1）"
}

# ---------------------------------------------------------------------------
# 运行
# ---------------------------------------------------------------------------
puts "=== 启动仿真 ==="
launch_simulation
# runtime 已设成 all，launch_simulation 里 xsim 已经跑到底；
# 不要再跟 `run all`，batch 模式下那句会让 Vivado 挂住不退。

# ---------------------------------------------------------------------------
# 把仿真输出 CSV 拷回 tb/ 目录，方便 compare.py 直接找到
#
# 【重要】目录名里不能有非 ASCII 字符：本项目原来叫 `AXI4‑Stream 卷积…`，
#   那个 U+2011 连字符会让 Vivado 读不到任何文件（路径转 ANSI 后变 '?'）。
#   现在目录统一叫 AXI4-Stream-Conv-Accel，纯 ASCII 路径直接跑，不需要拷到别处。
# ---------------------------------------------------------------------------
foreach d [list "$PROJ.sim/sim_1/behav/xsim" "$ROOT/build/sim_proj/sim_proj.sim/sim_1/behav/xsim"] {
    foreach name {hw_out.csv hw_out_bp.csv} {
        set csv "$d/$name"
        if {[file exists $csv]} {
            file copy -force $csv "$ROOT/tb/$name"
            puts "  仿真输出已复制: $ROOT/tb/$name"
        }
    }
}

puts "=== 仿真结束 ==="

# batch 模式下 xsim 会把信号写进 .wdb（可达 GB 级），结果已经从 hw_out.csv 拿到了。
# 尽力删；xsimk 还锁着文件时 catch 掉，不要让脚本以非零退出码结束。
foreach w [glob -nocomplain "$PROJ.sim/sim_1/behav/xsim/*.wdb" \
                        "$PROJ/sim_proj.sim/sim_1/behav/xsim/*.wdb"] {
    if {[catch {file delete -force $w} err]} {
        puts "  波形库仍被占用，稍后手动删: $w"
    } else {
        puts "  清理波形库: [file tail $w]"
    }
}
