# Non-project build: vivado -mode batch -source build.tcl   (Vivado 2024.2)
# ip/*.xci started as copies from k7_cap (2017.4) and were upgraded by upgrade_ip.tcl.
set d [file normalize [file dirname [info script]]]
cd $d
file mkdir build
create_project -in_memory -part xc7k325tffg676-2
read_ip [list $d/ip/gtx10g/gtx10g.xci $d/ip/status_vio/status_vio.xci \
              $d/ip/pcie_x4/pcie_x4.xci $d/ip/jtag_axi_m/jtag_axi_m.xci]
set_property generate_synth_checkpoint false [get_files *.xci]
generate_target all [get_ips]
# the HLS strategy core: generate it first with hls/strategy/run.sh csynth
set hv [glob -nocomplain $d/hls/strategy/work/hls/syn/verilog/*.v]
if {[llength $hv] == 0} { error "no HLS core: run hls/strategy/run.sh csynth first" }
read_verilog [concat [glob $d/rtl/*.v] [glob $d/rtl/verilog-ethernet/*.v] $hv]
read_xdc $d/top.xdc
# TRADER_PORT=A|B in the environment picks the cage that carries the trader (default A)
set tp [expr {[info exists env(TRADER_PORT)] ? $env(TRADER_PORT) : "A"}]
if {$tp ni {A B}} { error "TRADER_PORT must be A or B" }
puts "TRADER_PORT $tp"
synth_design -top top -include_dirs $d/rtl -generic TRADER_PORT=\"$tp\"
# verilog-ethernet CDCs: bus-skew bounds on the async FIFO pointers, ASYNC_REG (shared file, see header)
source $d/eth_cdc.tcl
write_checkpoint -force build/synth.dcp
opt_design
place_design
phys_opt_design
route_design
phys_opt_design
write_checkpoint -force build/routed.dcp
report_timing_summary -file build/timing.rpt
report_utilization -file build/util.rpt
report_clock_interaction -file build/clock_interaction.rpt
report_cdc -file build/cdc.rpt
report_drc -file build/drc.rpt
set bskew [report_bus_skew -return_string]
set f [open build/bus_skew.rpt w]; puts $f $bskew; close $f
report_exceptions -ignored -file build/exceptions_ignored.rpt
if {[regexp {VIOLATED} $bskew]} { error "bus skew VIOLATED: see build/bus_skew.rpt" }
if {[regexp {No bus skew paths found} $bskew]} { error "a set_bus_skew constraint has no paths: see build/bus_skew.rpt" }
# Timing gate: no bitstream from a design that fails setup or hold, unless ALLOW_TIMING_FAIL=1
# (bring-up only; the run then says so)
set wns [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]]
set whs [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -hold]]
puts "TIMING WNS $wns WHS $whs"
if {$wns < 0 || $whs < 0} {
  if {[info exists env(ALLOW_TIMING_FAIL)] && $env(ALLOW_TIMING_FAIL) eq "1"} {
    puts "WARNING timing FAILED (WNS $wns, WHS $whs): bitstream written anyway because ALLOW_TIMING_FAIL=1"
  } else {
    error "timing FAILED (WNS $wns, WHS $whs): no bitstream (see build/timing.rpt; ALLOW_TIMING_FAIL=1 overrides)"
  }
}
write_bitstream -force build/top.bit
write_debug_probes -force build/top.ltx
write_cfgmem -force -format bin -interface SPIx4 -size 32 -loadbit "up 0x0 build/top.bit" -file build/top.bin
