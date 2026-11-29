# Volatile JTAG load of build/top.bit through a remote hw_server.
# Usage: vivado -mode batch -source program.tcl -tclargs [host:port]
set url [expr {[llength $argv] > 0 ? [lindex $argv 0] : "192.168.0.215:3121"}]
set d [file normalize [file dirname [info script]]]
source $d/open_k7.tcl
set dev [open_k7 $url]
set_property PROGRAM.FILE $d/build/top.bit $dev
set_property PROBES.FILE {} $dev
program_hw_devices $dev
puts "DONE pin: [get_property REGISTER.CONFIG_STATUS.BIT14_DONE_PIN $dev]"
close_hw_target
disconnect_hw_server
close_hw_manager
