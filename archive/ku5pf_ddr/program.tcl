# Volatile JTAG load of build/top.bit (no flash access), then the DDR demo over JTAG-to-AXI.
# Usage (Dell, board on its USB-C JTAG):
#   C:\Xilinx\Vivado\2024.2\bin\vivado.bat -mode batch -source program.tcl -tclargs [host:port] [noprog] ["tcl cmd"]
# Default command: demo  (status, one burst write/read, burst_test, memtest over all 2 GB)
set url [expr {[llength $argv] > 0 && [string match *:* [lindex $argv 0]] ? [lindex $argv 0] : "localhost:3121"}]
set noprog [expr {[lsearch $argv noprog] >= 0}]
set cmd demo
foreach a $argv { if {![string match *:* $a] && $a ne "noprog"} { set cmd $a } }
set d [file normalize [file dirname [info script]]]
set bit $d/build/top.bit; set ltx $d/build/top.ltx
# Copy of ku5p_done from ku5p_exchange/open_ku5p.tcl (also in ku5p_10g, ku5p_pcie); keep them in step.
# DONE check after program_hw_devices. The 7-series scripts read REGISTER.CONFIG_STATUS.BIT14_DONE_PIN, which
# the xcku5p does not have under Vivado 2024.2 (2017.4 had it), so a hard-coded get_property errored after a
# good load. This checks every REGISTER.CONFIG_STATUS / REGISTER.IR property with DONE in its name, whatever
# the bit prefix (BIT14_DONE_PIN, BIT05_DONE, DONE_PIN, DONE_INTERNAL_SIGNAL_STATUS, ...), and fails closed:
# any value other than 1 (0, empty, non-numeric) is an error. ISC_DONE (IR bit 2) is only printed, since it
# reflects the ISC programming flow, not the end of configuration. With no DONE property at all it lists the
# REGISTER.CONFIG_STATUS / REGISTER.IR names (to pin the real name later) and relies on program_hw_devices,
# which itself fails unless the end-of-startup status is HIGH ([Labtools 27-3164]).
proc ku5p_done {dev} {
  catch {refresh_hw_device -update_hw_probes false $dev}
  set props [list_property $dev]
  set regs [lsearch -all -inline -nocase -regexp $props {^REGISTER\.(CONFIG_STATUS|IR)\.}]
  set done [lsearch -all -inline -nocase -regexp $regs {^REGISTER\.[^.]+\.[^.]*DONE}]
  set check [lsearch -all -inline -nocase -not -regexp $done {ISC_DONE}]
  foreach p [lsearch -all -inline -nocase -regexp $done {ISC_DONE}] { puts "DONE: $p = [get_property $p $dev] (not checked)" }
  if {$check eq ""} {
    puts "DONE: no DONE property to check (ISC_DONE aside) on [get_property PART $dev]; program_hw_devices succeeded (end of startup HIGH)"
    puts "  register properties: $regs"
    return
  }
  foreach p $check {
    set v [get_property $p $dev]
    puts "DONE: $p = $v"
    if {!([string is integer -strict $v] && $v == 1)} { error "KU5P DONE not 1 after programming ($p = '$v')" }
  }
}

open_hw
connect_hw_server -url $url
set dev ""
foreach t [get_hw_targets] {
  open_hw_target $t
  set dev [lindex [get_hw_devices -quiet xcku5p*] 0]
  if {$dev ne ""} { puts "KU5P on target $t"; break }
  close_hw_target $t
}
if {$dev eq ""} { error "No xcku5p on any JTAG target of $url" }
current_hw_device $dev
set_property PROBES.FILE $ltx $dev
set_property FULL_PROBES.FILE $ltx $dev
if {!$noprog} {
  set_property PROGRAM.FILE $bit $dev
  program_hw_devices $dev
  ku5p_done $dev
}
refresh_hw_device $dev
source $d/ddr_jtag.tcl
# MIG calibration report from the debug core (if present)
set mig [get_hw_migs -quiet]
if {$mig ne ""} {
  refresh_hw_mig $mig
  puts "MIG: CAL_STATUS=[get_property -quiet CAL_STATUS $mig]  [report_property -quiet -return_string $mig *STATUS*]"
}
wait_calib 5000
eval $cmd
close_hw_target
disconnect_hw_server
close_hw
