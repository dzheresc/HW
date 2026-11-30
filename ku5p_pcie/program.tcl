# Volatile JTAG programming of $KU_BUILD/top.bit (default build/) through hw_server, then optionally
# run a JTAG-AXI command (jtag_flash.tcl procs) against the registers.
# Usage: vivado -mode batch -source program.tcl -tclargs [host:port] [noprog] ["tcl cmd"]
# Vivado 2024.2. The oldgamer hw_server also serves the K7's cable: open_ku5p.tcl picks the KU5P's
# cable by serial (KU5P_JTAG_SERIAL, default 13620207920da2) and checks for an xcku5p.
set url [expr {[llength $argv] > 0 ? [lindex $argv 0] : "localhost:3121"}]
set noprog [expr {[lsearch $argv noprog] >= 0}]
set d [file normalize [file dirname [info script]]]
set bdir [expr {[info exists ::env(KU_BUILD)] ? $::env(KU_BUILD) : "build"}]
set bp [file normalize [file join $d $bdir]]   ;# KU_BUILD absolute, or relative to this folder
set bit $bp/top.bit; set ltx $bp/top.ltx
puts "bitstream: $bit"
source $d/open_ku5p.tcl
set dev [open_ku5p $url]
set_property PROBES.FILE $ltx $dev
set_property FULL_PROBES.FILE $ltx $dev
if {!$noprog} {
  set_property PROGRAM.FILE $bit $dev
  program_hw_devices $dev
  ku5p_done $dev
  after 1000
}
refresh_hw_device $dev
source $d/jtag_flash.tcl
if {[llength $argv] > 2} { eval [lindex $argv 2] }
close_hw_target
disconnect_hw_server
close_hw_manager
