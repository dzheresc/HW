# ku5p_hls: generate the PCIe IP once: vivado -mode batch -source gen_ip.tcl
# (the pcie_ku part of ku5p_10g/gen_ip.tcl, unchanged)
# Needs Vivado 2024.2 with Kintex UltraScale+ devices.
#
# pcie_ku     PCIe endpoint, same settings as ku5p_pcie (Gen3 x8, 256-bit @ 250 MHz, 10ee:9021, BAR0 4 KB)
set d [file normalize [file dirname [info script]]]
set part "xcku5p-ffvb676-1-e"
create_project -in_memory -part $part
file mkdir $d/ip
set width X8
set speed 8.0_GT/s
set ifw 256_bit
set freq 250
set quad GTY_Quad_226
# PCIe endpoint (pcie4_uscale_plus): 10ee:9021, BAR0 = 4 KB 32-bit memory, no interrupts
file delete -force $d/ip/pcie_ku
create_ip -name pcie4_uscale_plus -vendor xilinx.com -library ip -module_name pcie_ku -dir $d/ip
set ip [get_ips pcie_ku]
set cfg [list \
  CONFIG.mode_selection {Advanced} \
  CONFIG.PL_LINK_CAP_MAX_LINK_WIDTH $width CONFIG.PL_LINK_CAP_MAX_LINK_SPEED $speed \
  CONFIG.axisten_if_width $ifw CONFIG.axisten_freq $freq \
  CONFIG.AXISTEN_IF_RC_STRADDLE {false} \
  CONFIG.coreclk_freq {250} CONFIG.en_ext_clk {false} \
  CONFIG.REF_CLK_FREQ {100_MHz} \
  CONFIG.PF0_DEVICE_ID {9021} CONFIG.PF0_SUBSYSTEM_VENDOR_ID {10EE} CONFIG.PF0_SUBSYSTEM_ID {0007} \
  CONFIG.PF0_CLASS_CODE {058000} \
  CONFIG.pf0_bar0_enabled {true} CONFIG.pf0_bar0_type {Memory} CONFIG.pf0_bar0_64bit {false} \
  CONFIG.pf0_bar0_prefetchable {false} CONFIG.pf0_bar0_scale {Kilobytes} CONFIG.pf0_bar0_size {4} \
  CONFIG.PF0_INTERRUPT_PIN {NONE} CONFIG.pf0_msi_enabled {false} CONFIG.pf0_msix_enabled {false} \
]
set_property -dict $cfg $ip
if {$quad ne ""} {
  set_property -dict [list CONFIG.en_gt_selection {true} CONFIG.select_quad $quad] $ip
}
# IDs last: changing link/quad settings re-derives the default device ID
set_property -dict [list CONFIG.PF0_DEVICE_ID {9021} CONFIG.PF0_SUBSYSTEM_VENDOR_ID {10EE} CONFIG.PF0_SUBSYSTEM_ID {0007}] $ip
# vendor XDMA on this -1 part runs the PCIe core clock at 250 MHz (2017.4 defaults to 500)
set_property CONFIG.coreclk_freq {250} $ip
generate_target all $ip
