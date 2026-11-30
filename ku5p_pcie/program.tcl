# Volatile JTAG programming of $KU_BUILD/top.bit (default build/) through hw_server, then optionally
# run a JTAG-AXI command (jtag_flash.tcl procs) against the registers.
# Usage: vivado -mode batch -source program.tcl -tclargs [host:port] [noprog] ["tcl cmd"]
# Vivado 2024.2. The oldgamer hw_server also serves the K7's cable: open_ku5p.tcl picks the KU5P's
# cable by serial (KU5P_JTAG_SERIAL, default 13620207920da2) and checks for an xcku5p.
set url [expr {[llength $argv] > 0 ? [lindex $argv 0] : "localhost:3121"}]
set noprog [expr {[lsearch $argv noprog] >= 0}]
set d [file normalize [file dirname [info script]]]
set bdir [expr {[info exists ::env(KU_BUILD)] ? $::env(KU_BUILD) : "build"}]
set bit $bdir/top.bit; set ltx $bdir/top.ltx
puts "bitstream: $d/$bit"
source $d/open_ku5p.tcl
set dev [open_ku5p $url]
set_property PROBES.FILE $d/$ltx $dev
set_property FULL_PROBES.FILE $d/$ltx $dev
if {!$noprog} {
  set_property PROGRAM.FILE $d/$bit $dev
  program_hw_devices $dev
  puts "DONE pin: [get_property REGISTER.CONFIG_STATUS.BIT14_DONE_PIN $dev]"
  after 1000
}
refresh_hw_device $dev
source $d/jtag_flash.tcl
if {[llength $argv] > 2} { eval [lindex $argv 2] }
close_hw_target
disconnect_hw_server
close_hw_manager
