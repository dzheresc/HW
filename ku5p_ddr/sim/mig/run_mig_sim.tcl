# Sets up the behavioral sim of ddr_memtest on the real MIG RTL + Micron DDR4 models (MIG example design).
# Vivado 2024.2, headless. Run by run_mig_sim.sh (which then runs xsim in Docker); by hand:
#   vivado -mode batch -source run_mig_sim.tcl [-tclargs [DDR_PERIOD_PS]]
# Creates ddr4_0 with the same settings as ../../gen_ip.tcl (keep in sync) in work/ip, opens its example
# project in work/ddr4_0_ex, swaps in our example_tb.sv and writes the xsim scripts (launch_simulation -scripts_only).
set d [file normalize [file dirname [info script]]]
set w $d/work
set tck [expr {[llength $argv] > 0 ? [lindex $argv 0] : 833}]
file delete -force $w
file mkdir $w/ip
create_project -in_memory -part xcku5p-ffvb676-1-e
create_ip -name ddr4 -vendor xilinx.com -library ip -module_name ddr4_0 -dir $w/ip
set m [get_ips ddr4_0]
set_property -dict [list \
  CONFIG.C0.DDR4_MemoryType {Components} \
  CONFIG.C0.DDR4_MemoryPart {MT40A512M16HA-075E} \
  CONFIG.C0.DDR4_DataWidth {32} \
  CONFIG.C0.DDR4_DataMask {DM_NO_DBI} \
  CONFIG.C0.DDR4_Ecc {false} \
  CONFIG.C0.DDR4_AxiSelection {false} \
  CONFIG.C0.DDR4_TimePeriod $tck \
] $m
if {$tck == 833} {
  set_property -dict [list CONFIG.C0.DDR4_InputClockPeriod {9996} CONFIG.C0.DDR4_CasLatency {17} CONFIG.C0.DDR4_CasWriteLatency {12}] $m
} else {
  set_property -dict [list CONFIG.C0.DDR4_InputClockPeriod {10057} CONFIG.C0.DDR4_CasLatency {10} CONFIG.C0.DDR4_CasWriteLatency {9}] $m
}
set_property -dict [list CONFIG.System_Clock {Differential} CONFIG.Reference_Clock {Differential} \
  CONFIG.C0.DDR4_Mem_Add_Map {ROW_COLUMN_BANK} CONFIG.C0.DDR4_Ordering {Normal} CONFIG.Debug_Signal {Disable}] $m
generate_target all $m
open_example_project -force -in_process -dir $w $m

set f [get_files -quiet -of [get_filesets sim_1] *example_tb.sv]
if {$f ne ""} { remove_files -fileset sim_1 $f }
set f [get_files -quiet -of [get_filesets sources_1] *example_tb.sv]
if {$f ne ""} { remove_files $f }
add_files -fileset sim_1 [list $d/example_tb.sv $d/../../rtl/ddr_memtest.v]
set_property top sim_tb_top [get_filesets sim_1]
set_property -name {xsim.simulate.runtime} -value {all} -objects [get_filesets sim_1]
launch_simulation -mode behavioral -scripts_only
puts "SIMDIR [get_property DIRECTORY [current_project]]/[current_project].sim/sim_1/behav/xsim"
