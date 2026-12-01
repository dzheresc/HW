################################################################################
##  Master constraints: KU5P x8 PCIe card (xcku5p-ffvb676-1-e)
##  PCIe Gen3 x8, QSFP28 (4 x GTY), 6 LEDs, 16 MB QSPI, 2 GB DDR4 (32-bit)
##
##  Merged on 2026-12-01 from:
##    ku5p_10g/top.xdc        PCIe, LEDs, config flash, QSFP28: proven on hardware (all 4 ports)
##    ku5p_ddr/top.xdc        DDR4 pins and I/O standards: NOT proven. The 2017.4 MIG calibrated
##                            on hardware but every read was corrupt; the 2024.2 build has no
##                            hardware result (memtest passes on the real MIG RTL in sim)
##  Pin source of both: the vendor demo (Demo/XCKU5P_PCIe_DDR4_ETH/IO_KU5P.xdc) and
##  the schematic.
##
##  Usage: each section stands on its own. Delete the ones your top level
##  doesn't use: a missing port gives a CRITICAL WARNING ('set_property expects
##  at least one object' / create_clock / set_false_path 'No valid object(s)'), nothing worse.
##  Checked 2026-12-01 with Vivado 2024.2 against a dummy top: all 85 non-GT
##  pins land on their sites with these I/O standards.
##  Design-specific timing (STARTUPE3/ICAP crossings, CDC, clock groups)
##  is NOT here: copy it from ku5p_pcie/top.xdc or ku5p_10g/top.xdc +
##  clock_groups.tcl together with the RTL it belongs to.
##
##  Port naming (rename here or in your top level, but keep them in sync):
##    pcie_perst_n                 PERST# from the edge connector
##    pcie_refclk_p/n              100 MHz PCIe reference clock
##    pci_exp_rxp/rxn/txp/txn[7:0] PCIe lanes (Xilinx IP default names)
##    led[5:0]                     user LEDs LED2..LED7
##    qsfp_refclk_p/n              QSFP28 GTY reference clock (quad 227)
##    qsfp_rx_p/n, qsfp_tx_p/n[3:0] QSFP28 lanes 0..3
##    qsfp_*                       QSFP control / status
##    c0_sys_clk_p/n, c0_ddr4_*    DDR4 (MIG / DDR4 IP default names)
##
##  No free-running fabric clock except the DDR4 100 MHz clock (H23/H24) and
##  the GT reference clocks. Simple designs clock from the PCIe refclk
##  (IBUFDS_GTE4 ODIV2) or STARTUPE3 CFGMCLK.
################################################################################


################################################################################
## 1. PCIe Gen3 x8 (GTY quads 225-226, hard block PCIE40E4)
################################################################################
# PERST# from the edge connector (schematic net PCIe_RST, bank 84, 3.3 V)
set_property -dict {PACKAGE_PIN K9 IOSTANDARD LVCMOS33} [get_ports -quiet pcie_perst_n]
set_property PULLUP true [get_ports -quiet pcie_perst_n]
set_false_path -from [get_ports -quiet pcie_perst_n]

# 100 MHz edge-connector refclk on MGTREFCLK0_226 (P7/P6).
set_property PACKAGE_PIN P7 [get_ports -quiet pcie_refclk_p]
set_property PACKAGE_PIN P6 [get_ports -quiet pcie_refclk_n]
create_clock -period 10.000 -name pcie_refclk [get_ports -quiet pcie_refclk_p]

# Lanes run DOWNWARD over quads 226-225 (vendor IO_KU5P.xdc pins; their IP's
# select_quad says 225, but these pins override it):
#   lane 0 = RXP3_226 F2 / TXP3_226 G5 = X0Y11 ... lane 7 = RXP0_225 Y2 / TXP0_225 AA5 = X0Y4
# Pin the ports exactly like the vendor XDC; these override the IP's own channel LOCs
# (each 4-lane channel container still lands whole in one quad).
set_property PACKAGE_PIN F2  [get_ports -quiet {pci_exp_rxp[0]}]
set_property PACKAGE_PIN H2  [get_ports -quiet {pci_exp_rxp[1]}]
set_property PACKAGE_PIN K2  [get_ports -quiet {pci_exp_rxp[2]}]
set_property PACKAGE_PIN M2  [get_ports -quiet {pci_exp_rxp[3]}]
set_property PACKAGE_PIN P2  [get_ports -quiet {pci_exp_rxp[4]}]
set_property PACKAGE_PIN T2  [get_ports -quiet {pci_exp_rxp[5]}]
set_property PACKAGE_PIN V2  [get_ports -quiet {pci_exp_rxp[6]}]
set_property PACKAGE_PIN Y2  [get_ports -quiet {pci_exp_rxp[7]}]
set_property PACKAGE_PIN G5  [get_ports -quiet {pci_exp_txp[0]}]
set_property PACKAGE_PIN J5  [get_ports -quiet {pci_exp_txp[1]}]
set_property PACKAGE_PIN L5  [get_ports -quiet {pci_exp_txp[2]}]
set_property PACKAGE_PIN N5  [get_ports -quiet {pci_exp_txp[3]}]
set_property PACKAGE_PIN R5  [get_ports -quiet {pci_exp_txp[4]}]
set_property PACKAGE_PIN U5  [get_ports -quiet {pci_exp_txp[5]}]
set_property PACKAGE_PIN W5  [get_ports -quiet {pci_exp_txp[6]}]
set_property PACKAGE_PIN AA5 [get_ports -quiet {pci_exp_txp[7]}]


################################################################################
## 2. User LEDs (silkscreen LED2..LED7), bank 84, 3.3 V
################################################################################
set_property -dict {PACKAGE_PIN J11 IOSTANDARD LVCMOS33} [get_ports -quiet {led[0]}]
set_property -dict {PACKAGE_PIN H12 IOSTANDARD LVCMOS33} [get_ports -quiet {led[1]}]
set_property -dict {PACKAGE_PIN J12 IOSTANDARD LVCMOS33} [get_ports -quiet {led[2]}]
set_property -dict {PACKAGE_PIN J13 IOSTANDARD LVCMOS33} [get_ports -quiet {led[3]}]
set_property -dict {PACKAGE_PIN J14 IOSTANDARD LVCMOS33} [get_ports -quiet {led[4]}]
set_property -dict {PACKAGE_PIN J15 IOSTANDARD LVCMOS33} [get_ports -quiet {led[5]}]
set_false_path -to [get_ports -quiet {led[*]}]


################################################################################
## 3. Configuration and config flash
################################################################################
# MT25QU128ABA1ESE (128 Mbit, 1.8 V) on the dedicated bank-0 pins. User access
# goes through STARTUPE3, so there are no LOCs. 16 MB means 3-byte addressing.
# Vendor demo: SPIx4 at 51 MHz.
set_property CONFIG_VOLTAGE 1.8 [current_design]
set_property CONFIG_MODE SPIx4 [current_design]
set_property BITSTREAM.CONFIG.CONFIGRATE 51.0 [current_design]
set_property BITSTREAM.GENERAL.COMPRESS TRUE [current_design]
# With an SPI master on STARTUPE3 (instance "startup", as in ku5p_pcie/rtl/top.v),
# SCK <= 16 MHz and both ends are registered, so no timing is needed:
# set_false_path -through [get_pins {startup/DO[*]}]
# set_false_path -through [get_pins startup/FCSBO]
# set_false_path -through [get_pins startup/USRCCLKO]
# set_false_path -through [get_pins {startup/DI[*]}]
# create_clock -period 16.000 -name cfgmclk [get_pins startup/CFGMCLK]   ;# if you use CFGMCLK (nominal 50 MHz)


################################################################################
## 4. QSFP28 on GTY quad 227 (4 x 10GBASE-R proven; 40G-to-4x10G breakout)
################################################################################
## Schematic sheet 11: connector Rx1..4 / Tx1..4 -> MGT227 channel 0..3, P to P,
## so no polarity swap at the cage. Lane n = X0Y(12+n). The pins place the channels.
set_property PACKAGE_PIN K7 [get_ports -quiet qsfp_refclk_p]
set_property PACKAGE_PIN K6 [get_ports -quiet qsfp_refclk_n]
create_clock -period 10.000 -name qsfp_refclk [get_ports -quiet qsfp_refclk_p]
set_property PACKAGE_PIN D2 [get_ports -quiet {qsfp_rx_p[0]}]
set_property PACKAGE_PIN C4 [get_ports -quiet {qsfp_rx_p[1]}]
set_property PACKAGE_PIN B2 [get_ports -quiet {qsfp_rx_p[2]}]
set_property PACKAGE_PIN A4 [get_ports -quiet {qsfp_rx_p[3]}]
set_property PACKAGE_PIN F7 [get_ports -quiet {qsfp_tx_p[0]}]
set_property PACKAGE_PIN E5 [get_ports -quiet {qsfp_tx_p[1]}]
set_property PACKAGE_PIN D7 [get_ports -quiet {qsfp_tx_p[2]}]
set_property PACKAGE_PIN B7 [get_ports -quiet {qsfp_tx_p[3]}]

## QSFP control/status, bank 86 (3.3 V; the vendor ibert XDC says LVCMOS25, which is wrong for this bank).
## SCL A9 / SDA H9 are not used yet.
set_property -dict {PACKAGE_PIN J9  IOSTANDARD LVCMOS33} [get_ports -quiet qsfp_modsel_n]
set_property -dict {PACKAGE_PIN A10 IOSTANDARD LVCMOS33} [get_ports -quiet qsfp_reset_n]
set_property -dict {PACKAGE_PIN E11 IOSTANDARD LVCMOS33} [get_ports -quiet qsfp_lpmode]
set_property -dict {PACKAGE_PIN G10 IOSTANDARD LVCMOS33} [get_ports -quiet qsfp_modprs_n]
set_property -dict {PACKAGE_PIN C9  IOSTANDARD LVCMOS33} [get_ports -quiet qsfp_int_n]
set_false_path -to [get_ports -quiet {qsfp_modsel_n qsfp_reset_n qsfp_lpmode}]
set_false_path -from [get_ports -quiet {qsfp_modprs_n qsfp_int_n}]


################################################################################
## 5. DDR4: 2 x MT40A512M16HA-075E (x16) = 32-bit, 2 GB, banks 65/66
################################################################################
## Pins here; INTERNAL_VREF and the I/O standards at the end of this section.
# 100 MHz DDR system clock (the MIG creates the clock)
set_property PACKAGE_PIN H23 [get_ports -quiet c0_sys_clk_p]
set_property PACKAGE_PIN H24 [get_ports -quiet c0_sys_clk_n]
set_property PACKAGE_PIN L22 [get_ports -quiet {c0_ddr4_bg[0]}]
set_property PACKAGE_PIN E26 [get_ports -quiet {c0_ddr4_odt[0]}]
set_property PACKAGE_PIN D25 [get_ports -quiet {c0_ddr4_adr[0]}]
set_property PACKAGE_PIN J23 [get_ports -quiet {c0_ddr4_adr[1]}]
set_property PACKAGE_PIN C26 [get_ports -quiet {c0_ddr4_adr[2]}]
set_property PACKAGE_PIN J26 [get_ports -quiet {c0_ddr4_adr[3]}]
set_property PACKAGE_PIN E25 [get_ports -quiet {c0_ddr4_adr[4]}]
set_property PACKAGE_PIN G26 [get_ports -quiet {c0_ddr4_adr[5]}]
set_property PACKAGE_PIN K23 [get_ports -quiet {c0_ddr4_adr[6]}]
set_property PACKAGE_PIN D24 [get_ports -quiet {c0_ddr4_adr[7]}]
set_property PACKAGE_PIN K26 [get_ports -quiet {c0_ddr4_adr[8]}]
set_property PACKAGE_PIN F24 [get_ports -quiet {c0_ddr4_adr[9]}]
set_property PACKAGE_PIN D26 [get_ports -quiet {c0_ddr4_adr[10]}]
set_property PACKAGE_PIN J24 [get_ports -quiet {c0_ddr4_adr[11]}]
set_property PACKAGE_PIN H26 [get_ports -quiet {c0_ddr4_adr[12]}]
set_property PACKAGE_PIN B25 [get_ports -quiet {c0_ddr4_adr[13]}]
set_property PACKAGE_PIN M25 [get_ports -quiet {c0_ddr4_adr[14]}]
set_property PACKAGE_PIN F23 [get_ports -quiet {c0_ddr4_adr[15]}]
set_property PACKAGE_PIN H22 [get_ports -quiet {c0_ddr4_adr[16]}]
set_property PACKAGE_PIN N23 [get_ports -quiet {c0_ddr4_dqs_t[3]}]
set_property PACKAGE_PIN P23 [get_ports -quiet {c0_ddr4_dqs_c[3]}]
set_property PACKAGE_PIN U26 [get_ports -quiet {c0_ddr4_dqs_t[2]}]
set_property PACKAGE_PIN V26 [get_ports -quiet {c0_ddr4_dqs_c[2]}]
set_property PACKAGE_PIN W25 [get_ports -quiet {c0_ddr4_dqs_t[1]}]
set_property PACKAGE_PIN W26 [get_ports -quiet {c0_ddr4_dqs_c[1]}]
set_property PACKAGE_PIN V21 [get_ports -quiet {c0_ddr4_dqs_t[0]}]
set_property PACKAGE_PIN V22 [get_ports -quiet {c0_ddr4_dqs_c[0]}]
set_property PACKAGE_PIN W19 [get_ports -quiet {c0_ddr4_dq[0]}]
set_property PACKAGE_PIN T20 [get_ports -quiet {c0_ddr4_dq[1]}]
set_property PACKAGE_PIN U20 [get_ports -quiet {c0_ddr4_dq[2]}]
set_property PACKAGE_PIN U22 [get_ports -quiet {c0_ddr4_dq[3]}]
set_property PACKAGE_PIN W20 [get_ports -quiet {c0_ddr4_dq[4]}]
set_property PACKAGE_PIN T23 [get_ports -quiet {c0_ddr4_dq[5]}]
set_property PACKAGE_PIN U21 [get_ports -quiet {c0_ddr4_dq[6]}]
set_property PACKAGE_PIN T22 [get_ports -quiet {c0_ddr4_dq[7]}]
set_property PACKAGE_PIN Y25 [get_ports -quiet {c0_ddr4_dq[8]}]
set_property PACKAGE_PIN V24 [get_ports -quiet {c0_ddr4_dq[9]}]
set_property PACKAGE_PIN AA25 [get_ports -quiet {c0_ddr4_dq[10]}]
set_property PACKAGE_PIN W23 [get_ports -quiet {c0_ddr4_dq[11]}]
set_property PACKAGE_PIN AA24 [get_ports -quiet {c0_ddr4_dq[12]}]
set_property PACKAGE_PIN V23 [get_ports -quiet {c0_ddr4_dq[13]}]
set_property PACKAGE_PIN Y26 [get_ports -quiet {c0_ddr4_dq[14]}]
set_property PACKAGE_PIN W24 [get_ports -quiet {c0_ddr4_dq[15]}]
set_property PACKAGE_PIN T25 [get_ports -quiet {c0_ddr4_dq[16]}]
set_property PACKAGE_PIN N24 [get_ports -quiet {c0_ddr4_dq[17]}]
set_property PACKAGE_PIN P24 [get_ports -quiet {c0_ddr4_dq[18]}]
set_property PACKAGE_PIN P26 [get_ports -quiet {c0_ddr4_dq[19]}]
set_property PACKAGE_PIN U25 [get_ports -quiet {c0_ddr4_dq[20]}]
set_property PACKAGE_PIN P25 [get_ports -quiet {c0_ddr4_dq[21]}]
set_property PACKAGE_PIN R26 [get_ports -quiet {c0_ddr4_dq[22]}]
set_property PACKAGE_PIN R25 [get_ports -quiet {c0_ddr4_dq[23]}]
set_property PACKAGE_PIN P20 [get_ports -quiet {c0_ddr4_dq[24]}]
set_property PACKAGE_PIN N19 [get_ports -quiet {c0_ddr4_dq[25]}]
set_property PACKAGE_PIN P21 [get_ports -quiet {c0_ddr4_dq[26]}]
set_property PACKAGE_PIN N21 [get_ports -quiet {c0_ddr4_dq[27]}]
set_property PACKAGE_PIN R21 [get_ports -quiet {c0_ddr4_dq[28]}]
set_property PACKAGE_PIN P19 [get_ports -quiet {c0_ddr4_dq[29]}]
set_property PACKAGE_PIN R20 [get_ports -quiet {c0_ddr4_dq[30]}]
set_property PACKAGE_PIN N22 [get_ports -quiet {c0_ddr4_dq[31]}]
set_property PACKAGE_PIN J25 [get_ports -quiet {c0_ddr4_cs_n[0]}]
set_property PACKAGE_PIN G24 [get_ports -quiet {c0_ddr4_ck_t[0]}]
set_property PACKAGE_PIN G25 [get_ports -quiet {c0_ddr4_ck_c[0]}]
set_property PACKAGE_PIN K22 [get_ports -quiet {c0_ddr4_cke[0]}]
set_property PACKAGE_PIN K25 [get_ports -quiet c0_ddr4_reset_n]
set_property PACKAGE_PIN F25 [get_ports -quiet c0_ddr4_act_n]
set_property PACKAGE_PIN L23 [get_ports -quiet {c0_ddr4_ba[0]}]
set_property PACKAGE_PIN F22 [get_ports -quiet {c0_ddr4_ba[1]}]
set_property PACKAGE_PIN U19 [get_ports -quiet {c0_ddr4_dm_dbi_n[0]}]
set_property PACKAGE_PIN Y22 [get_ports -quiet {c0_ddr4_dm_dbi_n[1]}]
set_property PACKAGE_PIN T24 [get_ports -quiet {c0_ddr4_dm_dbi_n[2]}]
set_property PACKAGE_PIN R22 [get_ports -quiet {c0_ddr4_dm_dbi_n[3]}]
# As in the vendor DDR4 demos (IO_KU5P.xdc): internal VREF on the DDR banks and
# the I/O standards (the MIG would otherwise use DIFF_SSTL12 for the system clock).
set_property INTERNAL_VREF 0.6 [get_iobanks 65]
set_property INTERNAL_VREF 0.6 [get_iobanks 66]
set_property IOSTANDARD DIFF_POD12_DCI [get_ports -quiet {c0_sys_clk_p c0_sys_clk_n}]
set_property IOSTANDARD POD12_DCI [get_ports -quiet {c0_ddr4_dq[*] c0_ddr4_dm_dbi_n[*]}]
set_property IOSTANDARD DIFF_POD12_DCI [get_ports -quiet {c0_ddr4_dqs_t[*] c0_ddr4_dqs_c[*]}]
set_property IOSTANDARD SSTL12_DCI [get_ports -quiet {c0_ddr4_odt[*]}]
