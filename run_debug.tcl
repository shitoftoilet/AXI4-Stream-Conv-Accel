# run_debug.tcl -- 最小调试仿真
set ROOT [file normalize [file dirname [info script]]]
set PROJ "$ROOT/build/debug_proj"
file delete -force $PROJ
create_project debug_proj $PROJ -part xc7a35ticsg324-1L -force

add_files -norecurse [list \
    "$ROOT/rtl/line_buffer_3x3.v" \
    "$ROOT/rtl/conv_mac_3x3.v" \
    "$ROOT/rtl/conv_win_top.v" \
]
add_files -fileset sim_1 -norecurse "$ROOT/tb/tb_debug.v"
set_property top tb_debug [get_filesets sim_1]
set_property -name {xsim.simulate.runtime} -value {all} -objects [get_filesets sim_1]
launch_simulation
run all
