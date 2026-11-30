# eth_cdc.tcl: constraints for the clock-domain crossings inside the vendored verilog-ethernet modules
# (axis_async_fifo, also inside eth_mac_10g_fifo), after upstream's syn/vivado/axis_async_fifo.tcl and
# eth_mac_fifo.tcl. Shared file: byte-identical copies in every design folder that uses verilog-ethernet
# (k7_trader, k7_link, ku5p_exchange, ...); change them together. Owner: R3.
#
# Method: set_bus_skew only. The designs put all clocks in set_clock_groups -asynchronous, which overrides
# set_max_delay -datapath_only between those clocks (it would be ignored: see report_exceptions -ignored),
# but set_bus_skew still applies. So every multi-bit crossing gets a skew bound of one destination clock
# period, which is what a Gray pointer (and a handshake-captured bus) needs; single-bit synchronizers get
# ASYNC_REG (placement, report_cdc). XPM CDCs (xpm_fifo_async, xpm_cdc_*) carry their own constraints.
#
# Instances are found by their synchronizer registers, so flattened hierarchy and any instance name work:
# every axis_async_fifo has rd_ptr_gray_sync1_reg_reg[*] (read pointer, Gray, into the write clock). Its
# write pointer crosses either as Gray (wr_ptr_gray_sync1_reg_reg[*], plain FIFO) or, in frame FIFOs (the
# eth_mac_10g_fifo copies), as the committed pointer captured after a synced update toggle
# (wr_ptr_sync_commit_reg_reg -> wr_ptr_commit_sync_reg_reg); one of the two must exist. The count is
# cross-checked against the hierarchical cells of type axis_async_fifo when the hierarchy is kept.
# Errors (stops the build): no instance at all, or an instance without a write-pointer crossing.
# Source after synth_design, before opt_design:   source $d/eth_cdc.tcl

proc ethcdc_re {s} { return [regsub -all {[][{}()*+?.\\^$|]} $s {\\&}] }
proc ethcdc_clk {cells} {
  set p [get_pins -quiet -of_objects [lindex $cells 0] -filter {REF_PIN_NAME == C}]
  return [get_clocks -quiet -of_objects $p]
}
proc ethcdc_skew {from to what} {
  set from [get_cells -quiet $from]
  set to [get_cells -quiet $to]
  if {![llength $from] || ![llength $to]} { error "eth_cdc: $what: missing registers" }
  set dclk [ethcdc_clk $to]
  if {![llength $dclk]} { error "eth_cdc: $what: no clock on [lindex $to 0]" }
  set_bus_skew -from $from -to $to [get_property -min PERIOD $dclk]
}

set ethcdc_n 0
set ethcdc_nskew 0
foreach a [get_cells -quiet -hier -regexp {.*rd_ptr_gray_sync1_reg_reg\[0\]}] {
  set p [regsub {/?rd_ptr_gray_sync1_reg_reg\[0\]$} $a ""]
  set pf [expr {$p eq "" ? "" : "$p/"}]
  # read pointer (Gray) -> write clock
  ethcdc_skew "${pf}rd_ptr_gray_reg_reg[*]" "${pf}rd_ptr_gray_sync1_reg_reg[*]" "$p rd_ptr_gray"
  incr ethcdc_nskew
  # write pointer -> read clock: Gray, or the frame FIFO's committed pointer
  set wg [get_cells -quiet "${pf}wr_ptr_gray_sync1_reg_reg[*]"]
  set wc [get_cells -quiet "${pf}wr_ptr_commit_sync_reg_reg[*]"]
  if {[llength $wg]} {
    ethcdc_skew "${pf}wr_ptr_gray_reg_reg[*]" $wg "$p wr_ptr_gray"
    incr ethcdc_nskew
  }
  if {[llength $wc]} {
    ethcdc_skew "${pf}wr_ptr_sync_commit_reg_reg[*]" $wc "$p wr_ptr_commit"
    incr ethcdc_nskew
  }
  if {![llength $wg] && ![llength $wc]} { error "eth_cdc: $p: no write-pointer crossing found" }
  # synchronizer stages
  foreach re [list "(wr|rd)_ptr_gray_sync\[12\]_reg_reg\\\[\\d+\\\]" "wr_ptr_commit_sync_reg_reg\\\[\\d+\\\]" \
                   "wr_ptr_update(_ack)?_sync\[123\]_reg_reg" "(overflow|bad_frame|good_frame)_sync\[234\]_reg_reg"] {
    set c [get_cells -quiet -regexp "[ethcdc_re $pf]$re"]
    if {[llength $c]} { set_property ASYNC_REG TRUE $c }
  }
  # reset synchronizers: asserted asynchronously, released through the sync chain
  set rst [get_cells -quiet -regexp "[ethcdc_re $pf](s|m)_rst_sync\[123\]_reg_reg"]
  if {[llength $rst]} {
    set_property ASYNC_REG TRUE $rst
    set rp [get_pins -quiet -of_objects $rst -filter {IS_PRESET || IS_CLEAR}]
    if {[llength $rp]} { set_false_path -to $rp }
  }
  incr ethcdc_n
}
if {$ethcdc_n == 0} { error "eth_cdc: no axis_async_fifo found (register names changed?)" }

# eth_mac_10g_fifo status toggles (independent bits: ASYNC_REG on the synchronizer stages only)
set ethcdc_nmac 0
foreach a [get_cells -quiet -hier -regexp {.*(tx|rx)_sync_reg_2_reg\[0\]}] {
  set p [regsub {/?(tx|rx)_sync_reg_2_reg\[0\]$} $a ""]
  set c [get_cells -quiet -regexp "[ethcdc_re [expr {$p eq "" ? "" : "$p/"}]](tx|rx)_sync_reg_\[23\]_reg\\\[\\d+\\\]"]
  if {[llength $c]} { set_property ASYNC_REG TRUE $c; incr ethcdc_nmac }
}

# cross-check against the cell type where the hierarchy is kept
set ethcdc_ntype 0
foreach c [get_cells -quiet -hier -filter {IS_PRIMITIVE == 0 && (ORIG_REF_NAME == axis_async_fifo || REF_NAME =~ axis_async_fifo__parameterized*)}] {
  incr ethcdc_ntype
}
if {$ethcdc_ntype > 0 && $ethcdc_ntype != $ethcdc_n} {
  error "eth_cdc: $ethcdc_n axis_async_fifo found by register names, $ethcdc_ntype by cell type"
}
puts "eth_cdc: $ethcdc_n axis_async_fifo ($ethcdc_ntype by cell type), $ethcdc_nskew bus-skew constraints, $ethcdc_nmac eth_mac_10g_fifo status synchronizers"
