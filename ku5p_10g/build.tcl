# ku5p_10g non-project build (run gen_ip.tcl once first):
#   vivado -mode batch -source build.tcl [-tclargs [dual] [noleds] [mb=golden|update]]
#   dual:   also drive the second flash of a dual QSPI pair (SPI_BUSWIDTH 8; not on this board)
#   noleds: leave the six user LEDs undriven
#   mb=...: MultiBoot image (README, MultiBoot; layout in rtl/mb_layout.vh), output in build_<mb>/:
#           golden  slot 0 image, golden-first (no NEXT_CONFIG jump), VERSION 0x000A0004
#           update  update-slot test image (same RTL), VERSION 0x000A0005, with the TIMER_CFG watchdog
#           Both set CONFIGFALLBACK ENABLE. Gates (the build fails): the golden must end below the
#           boundary, the update must fit 16 MB minus the boundary, and fpgaflash's kUpdate must equal
#           MB_UPDATE_ADDR.
# Outputs: build/top.bit, build/top.ltx, and the flash image(s) build/top*.bin
# (write_cfgmem; with dual, build/top_primary.bin and build/top_secondary.bin), build/routed.dcp.
# env: ALLOW_TIMING_FAIL=1 writes the bitstream even if timing fails (bring-up only; BUILD DONE then
# says TIMING FAILED (overridden)). Earlier outputs are deleted at the start.
set d [file normalize [file dirname [info script]]]
cd $d
set dual [expr {[lsearch $argv dual] >= 0}]
set leds [expr {[lsearch $argv noleds] < 0}]
set mb ""
foreach a $argv { if {[regexp {^mb=(golden|update)$} $a -> m]} { set mb $m } elseif {[string match mb=* $a]} { error "bad $a" } }
set b [expr {$mb eq "" ? "build" : "build_$mb"}]
file mkdir $b
# no image of an earlier build may survive a failed (or gated) one
file delete -force {*}[glob -nocomplain $b/top.bit $b/top.ltx $b/top*.bin $b/top*.prm]
# MultiBoot layout: rtl/mb_layout.vh is the source; fpgaflash must agree (checked before the long build)
set fh [open $d/rtl/mb_layout.vh]; set lay [read $fh]; close $fh
if {![regexp {MB_UPDATE_ADDR\s+32'h([0-9A-Fa-f_]+)} $lay -> ua]} { error "MB_UPDATE_ADDR not found in mb_layout.vh" }
set mb_update [expr {"0x[string map {_ {}} $ua]"}]
set ff $d/../ku5p_pcie/host/fpgaflash.cpp
if {$mb ne ""} {
  if {![file exists $ff]} { error "MB GATE: $ff not found (needed to check the layout)" }
  set fh [open $ff]; set src [read $fh]; close $fh
  if {![regexp {kUpdate = (0x[0-9A-Fa-f]+)} $src -> fu] || $fu != $mb_update} {
    error "MB GATE: fpgaflash kUpdate ([expr {[info exists fu] ? $fu : {?}}]) != mb_layout.vh MB_UPDATE_ADDR ($mb_update)"
  }
  if {$mb_update % 65536 != 0} { error "MB GATE: MB_UPDATE_ADDR [format 0x%06x $mb_update] is not a multiple of the 64 KB sector" }
  puts "MB layout: update slot at [format 0x%06x $mb_update] (fpgaflash agrees, sector aligned)"
}
create_project -in_memory -part xcku5p-ffvb676-1-e
read_ip [list $d/ip/pcie_ku/pcie_ku.xci $d/ip/jtag_axi_m/jtag_axi_m.xci $d/ip/gty10g_full/gty10g_full.xci $d/ip/gty10g_ch/gty10g_ch.xci]
set part [get_property PART [lindex [get_ips pcie_ku] 0]]
if {$part ne "" && $part ne [get_property PART [current_project]]} { set_property PART $part [current_project] }
set_property generate_synth_checkpoint false [get_files *.xci]
generate_target all [get_ips]
read_verilog [concat [glob $d/rtl/*.v] [glob $d/rtl/verilog-ethernet/*.v]]
read_xdc $d/top.xdc
if {$dual} { read_xdc $d/dual_qspi.xdc }
set defs {}
if {$dual} { lappend defs DUAL_QSPI }
if {$leds} { lappend defs BOARD_LEDS }
if {$mb eq "update"} { lappend defs MB_UPDATE }
set sargs [list -top top -generic LANES=8 -generic DATA_W=256 -include_dirs $d/rtl]
foreach v $defs { lappend sargs -verilog_define $v }
synth_design {*}$sargs
source $d/clock_groups.tcl
# verilog-ethernet CDC constraints: the shared eth_cdc.tcl (byte-identical copy of ku5p_exchange's / k7_trader's,
# sha256 c249a81f...), after synth_design, before opt_design
source $d/eth_cdc.tcl
# qsfp10g's own Gray crossings (rate_meter), design-owned, in the same style (uses eth_cdc.tcl's ethcdc_skew)
source $d/rate_cdc.tcl
opt_design
place_design
phys_opt_design
route_design
# routed checkpoint: lets constraint changes (eth_cdc.tcl, rate_cdc.tcl) be checked without a rebuild:
#   open_checkpoint build/routed.dcp; source eth_cdc.tcl; source rate_cdc.tcl; report_bus_skew
write_checkpoint -force $b/routed.dcp
report_timing_summary -file $b/timing.rpt
report_utilization -file $b/util.rpt
report_clocks -file $b/clocks.rpt
report_drc -file $b/drc.rpt
report_bus_skew -file $b/bus_skew.rpt
report_cdc -details -file $b/cdc.rpt
report_exceptions -ignored -file $b/exceptions_ignored.rpt
set bs [report_bus_skew -return_string]
set nviol [regexp -all {VIOLATED} $bs]
set cdcs [report_cdc -return_string]
set ncrit [regexp -all -line {^\S.*\s+Critical\s} $cdcs]
puts "CDC CHECK: bus skew violations $nviol, report_cdc Critical lines $ncrit ($b/bus_skew.rpt, $b/cdc.rpt)"
if {$nviol > 0} { error "CDC CHECK: $nviol bus skew violations ($b/bus_skew.rpt)" }
if {[regexp {No bus skew paths found} $bs]} { error "CDC CHECK: a set_bus_skew constraint has no paths ($b/bus_skew.rpt)" }
if {[regexp -all {Slack \(MET\)} $bs] == 0} { error "CDC CHECK: no met bus skew constraint at all ($b/bus_skew.rpt)" }
# Timing gate: no bitstream unless every timing constraint is met (setup, hold, recovery/removal,
# pulse width: report_timing_summary's own verdict) and WNS/WHS are numbers, unless
# ALLOW_TIMING_FAIL=1 (exactly "1"; bring-up only: the run then says so, also on BUILD DONE).
set tsum [report_timing_summary -no_detailed_paths -return_string]
set wns [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]]
set whs [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -hold]]
set tmet [regexp {All user specified timing constraints are met} $tsum]
set tnum [expr {[string is double -strict $wns] && [string is double -strict $whs]}]
puts "TIMING WNS $wns WHS $whs, constraints [expr {$tmet ? {met} : {NOT met}}]"
set tnote ""
if {!$tnum || !$tmet || $wns < 0 || $whs < 0} {
  set why [expr {$tnum ? "WNS $wns, WHS $whs, constraints [expr {$tmet ? {met} : {NOT met (incl. pulse width)}}]" : "no timing numbers (unconstrained?)"}]
  if {[info exists env(ALLOW_TIMING_FAIL)] && $env(ALLOW_TIMING_FAIL) eq "1"} {
    puts "WARNING timing FAILED ($why): bitstream written anyway because ALLOW_TIMING_FAIL=1"
    set tnote "  TIMING FAILED (overridden)"
  } else {
    error "timing FAILED ($why): no bitstream (see $b/timing.rpt; ALLOW_TIMING_FAIL=1 overrides)"
  }
}
set fp [open $b/pins.txt w]
foreach p [lsort [get_ports]] { puts $fp "$p [get_property PACKAGE_PIN $p]" }
close $fp
if {$dual} {
  set_property BITSTREAM.CONFIG.SPI_BUSWIDTH 8 [current_design]
} else {
  set_property BITSTREAM.CONFIG.SPI_BUSWIDTH 4 [current_design]
}
if {$mb ne ""} {
  set_property BITSTREAM.CONFIG.CONFIGFALLBACK ENABLE [current_design]
  if {$mb eq "update"} {
    # Watchdog for the update load (TIMER register, armed from this image's own header; README, MultiBoot:
    # about 2x the measured load time; the count units are still to be confirmed in UG570)
    set_property BITSTREAM.CONFIG.TIMER_CFG 0x00030000 [current_design]
  }
}
write_bitstream -force $b/top.bit
write_debug_probes -force $b/top.ltx
# Flash image(s) for fpgaflash (board flash: MT25QU128, 16 MB).
if {$dual} {
  write_cfgmem -force -format bin -size 32 -interface SPIx8 -loadbit "up 0x0 $b/top.bit" $b/top.bin
} else {
  write_cfgmem -force -format bin -size 16 -interface SPIx4 -loadbit "up 0x0 $b/top.bit" $b/top.bin
}
# MultiBoot size gates (bytes of the single-slot .bin)
if {$mb ne ""} {
  set sz [file size $b/top.bin]
  if {$mb eq "golden" && $sz >= $mb_update} {
    error "MB GATE: golden is $sz bytes, ends at [format 0x%06x $sz] >= boundary [format 0x%06x $mb_update]"
  }
  if {$mb eq "update" && $sz > 16*1024*1024 - $mb_update} {
    error "MB GATE: update is $sz bytes > slot [expr {16*1024*1024 - $mb_update}] bytes"
  }
  puts "MB GATE OK: $mb $sz bytes ([format 0x%06x $sz]), boundary [format 0x%06x $mb_update]"
}
puts "BUILD DONE  part $part  dual $dual  mb $mb  WNS $wns  WHS $whs$tnote"
