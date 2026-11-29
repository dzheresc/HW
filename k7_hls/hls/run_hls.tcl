# Vitis HLS 2024.2: csim, csynth, cosim, Verilog for build.tcl.
#   HLS_PART=<part> HLS_NS=<clock ns> [HLS_SYNTH=1] vitis-run --mode hls --tcl run_hls.tcl
# (vitis-run takes no Tcl arguments, hence the environment.) HLS_SYNTH=1: csynth only, which
# also runs on the VM without make/gcc; the full flow needs them, so run it in Docker (run_hls.sh).
set part   $::env(HLS_PART)
set period $::env(HLS_NS)
set only_synth [expr {[info exists ::env(HLS_SYNTH)] && $::env(HLS_SYNTH) == 1}]
cd [file dirname [info script]]
open_project -reset prj
set_top hls_test
add_files hls_test.cpp
add_files -tb tb.cpp
open_solution -reset sol -flow_target vivado
set_part $part
create_clock -period $period
if {!$only_synth} { csim_design }
csynth_design
if {!$only_synth} { cosim_design }
exit
