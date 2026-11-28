# run_lb.tcl -- 只测行缓冲
# 用法：vivado -mode batch -source G:\AXI4-Stream-Conv-Accel\run_lb.tcl
#       （目录名必须纯 ASCII，见 README §5.2）
set ROOT [file normalize [file dirname [info script]]]
set PROJ "$ROOT/build/lb_proj"

# 旧工程目录先删掉。偶尔上次的 xsimk 进程没退，会锁住 simulate.log 删不掉，
# 这里只告警不中断——后面 create_project -force 会覆盖。
if {[catch {file delete -force $PROJ} err]} {
    puts "WARNING: 旧工程删不干净（$err），继续用 -force 覆盖"
}
create_project lb_proj $PROJ -part xc7a35ticsg324-1L -force

add_files -norecurse "$ROOT/rtl/line_buffer_3x3.v"
add_files -fileset sim_1 -norecurse "$ROOT/tb/tb_lb.v"
set_property top tb_lb [get_filesets sim_1]
set_property -name {xsim.simulate.runtime} -value {all} -objects [get_filesets sim_1]
launch_simulation
# 不要再跟一句 `run all`：runtime 已经设成 all，launch_simulation 里 xsim 已经跑完，
# 外面这句会让 Vivado 在 batch 模式下一直挂着不退（实测卡到超时被强杀）。

# batch 模式下 xsim 会把信号写进 .wdb（可达 GB 级）。这里尽力删，
# 但 xsimk 进程可能还锁着文件，删不掉就 catch 掉，别让脚本以非零退出码结束。
foreach w [glob -nocomplain "$PROJ/lb_proj.sim/sim_1/behav/xsim/*.wdb"] {
    if {[catch {file delete -force $w} err]} {
        puts "  波形库仍被占用，稍后手动删: $w"
    } else {
        puts "  清理波形库: [file tail $w]"
    }
}
