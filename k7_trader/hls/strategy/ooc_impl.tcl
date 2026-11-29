# Out-of-context Vivado synth + place + route of the HLS RTL, for a post-route WNS.
# Usage (after ./run.sh csynth): vivado -mode batch -nojournal -source ooc_impl.tcl  (or ./run.sh ooc)
# Outputs in work/ooc/: timing.rpt (summary + 20 worst paths), util.rpt. Clock: ap_clk at the HLS period.
set d [file normalize [file dirname [info script]]]
set part xc7k325t-ffg676-2
set period 6.2
file mkdir $d/work/ooc
create_project -in_memory -part $part
read_verilog [glob $d/work/hls/syn/verilog/*.v]
synth_design -top strategy -part $part -mode out_of_context -flatten_hierarchy rebuilt
create_clock -name ap_clk -period $period [get_ports ap_clk]
# OOC: ports are registered by the HLS regslices; give the I/O a nominal budget so they are not ignored
set_input_delay -clock ap_clk 0.5 [get_ports -filter {DIRECTION == IN && NAME != ap_clk}]
set_output_delay -clock ap_clk 0.5 [get_ports -filter {DIRECTION == OUT}]
opt_design
place_design
phys_opt_design
route_design
report_timing_summary -max_paths 20 -file $d/work/ooc/timing.rpt
report_utilization -file $d/work/ooc/util.rpt
puts "OOC RESULT WNS [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]] WHS [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -hold]]"
