# rate_cdc.tcl: bus-skew bounds for qsfp10g.v's rate_meter Gray counters (design-owned: eth_cdc.tcl covers
# only the vendored verilog-ethernet FIFOs). Byte-identical copies in ku5p_10g and ku5p_exchange (same
# qsfp10g.v rate_meter); change them together.
#
# Each rate_meter counts events in its own clock (a GT RX user clock per lane, or lane 0's TX user clock
# for the TX rate) and crosses the 32-bit Gray count gray_reg into the register clock (g1_reg, then g2_reg,
# ASYNC_REG in the RTL). All clocks are in set_clock_groups -asynchronous, so only set_bus_skew bounds the
# bits against each other: min(source, destination period), the same as eth_cdc.tcl and xpm_cdc_gray. The
# Gray MSB equals the binary MSB, so synthesis may merge it into cnt_reg: cnt_reg is in -from too.
# Uses eth_cdc.tcl's ethcdc_skew, which fails on a missing path or a source of another clock not in -from.
# Expected: 4 lanes x 6 meters (RX clock, idle, LF, RF, bad blocks, frame starts) + the TX clock meter = 25.
# Source after eth_cdc.tcl (it defines ethcdc_skew), before opt_design.
set ratecdc_n 0
foreach c [lsort [get_cells -quiet -hier -regexp {(.*/)?qsfp/(rm\[\d\]\.m\d|m_tx)/g1_reg\[0\]}]] {
  set pf [regsub {g1_reg\[0\]$} $c ""]
  incr ratecdc_n [ethcdc_skew [list "${pf}gray_reg[*]" "${pf}cnt_reg[*]"] "${pf}g1_reg[*]" "${pf} rate_meter"]
}
puts "rate_cdc: $ratecdc_n rate_meter bus-skew constraints"
if {$ratecdc_n != 25} { error "rate_cdc: $ratecdc_n rate_meter crossings constrained, expected 25 (register names changed?)" }
