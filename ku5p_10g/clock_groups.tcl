# Sourced by build.tcl after synth_design (the GT user clocks are auto-derived and only exist from then on).
# All domains are asynchronous to each other. Crossings are 2-flop syncs, gray-coded counters (rate_meter)
# and reset synchronizers. The GT user clocks are generated from qsfp_refclk, so they need their own groups:
# the four TX clocks come from one QPLL0 (one group, no crossings between lanes), and each RX clock is
# recovered from its own link partner.
set tx [get_clocks -quiet -filter {NAME =~ gtwiz_userclk_tx_srcclk_out*}]
set rx [lsort [get_clocks -quiet -filter {NAME =~ gtwiz_userclk_rx_srcclk_out*}]]
puts "CLOCKS tx: $tx"
puts "CLOCKS rx: $rx"
if {[llength $tx] != 4 || [llength $rx] != 4} { error "expected 4 TX and 4 RX GT user clocks" }
set groups [list -group [get_clocks cfgmclk] -group [get_clocks -include_generated_clocks pcie_refclk] \
                 -group [get_clocks qsfp_refclk] -group $tx]
foreach c $rx { lappend groups -group $c }
set_clock_groups -name async_all -asynchronous {*}$groups
