# ku5p_10g: 4 x 10GBASE-R on the KU5P board's QSFP28 (40G-to-4x10G breakout)

`ku5p_pcie` (PCIe endpoint 10ee:9021, ID "KUPC", BAR0 4 KB, config-flash SPI master, REBOOT register,
so `fpgaflash -b ku5p` keeps working and the card can always be re-flashed over PCIe) plus four
independent 10GBASE-R PCS lanes on the QSFP28 cage. License-free: GT wizard + open-source PCS.

## Lab cabling (2026-11-28)

| lane | breakout end | GTY | goes to |
|---|---|---|---|
| 0 | 1 | X0Y12 | LAN switch |
| 1 | 2 | X0Y13 | K7 card SFP A |
| 2 | 3 | X0Y14 | zlab ConnectX-3 port A (`ens6`) |
| 3 | 4 | X0Y15 | elsewhere, down |

## Board facts (vendor package `XCKU5P-FFVB676`, schematic sheet 11, `Demo/ibert_25gx4`)
- QSFP28 on GTY quad 227. Connector Rx1..4 / Tx1..4 go to MGT227 channel 0..3, P to P.
  RX P pins D2 C4 B2 A4, TX P pins F7 E5 D7 B7.
- QSFP reference clock: 100 MHz oscillator on MGTREFCLK0_227 (K7/K6). REFCLK1_227 (H7/H6) is also
  declared in the vendor IBERT but not used here.
- Control on bank 86 (3.3 V): ModSelL J9, ResetL A10, LPMode E11, ModPrsL G10, IntL C9, SCL A9, SDA H9.
  The vendor IBERT XDC declares LPMode/ResetL as LVCMOS25, which is wrong for a 3.3 V bank.

## Design
- `gen_ip.tcl`: `pcie_ku` and `jtag_axi_m` (same as ku5p_pcie), `gty10g_full` and `gty10g_ch`.
  Both GT wizards use the `GTY-10GBASE-R` preset, 10.3125 Gb/s from 100 MHz. That needs QPLL0
  fractional-N: N = 103.125 (FBDIV 103, SDM0DATA 0x200000, QPLL0_SDM_CFG0 0x0000).
  The 64B66B_ASYNC gearbox with 64-bit data gives TXUSRCLK2 = RXUSRCLK2 = 156.25 MHz, the
  10GBASE-R block rate, so unlike the K7 designs there is no fabric gearbox and no gated clock.
  There is one wizard per lane, as in Corundum's `eth_xcvr_phy_10g_gty_quad_wrapper`:
  `gty10g_full` has the COMMON (QPLL0) plus lane 0, and `gty10g_ch` (lanes 1-3) takes QPLL0 from it.
  Each lane has its own reset controller and RX user clock.
- `rtl/qsfp10g.v`: the 4 lanes and `eth_phy_10g` (verilog-ethernet, `BIT_REVERSE=1` as in Corundum
  for the GTY gearbox). TX sends XGMII idles. It counts RX events per second and syncs the status
  into the PCIe clock.
  The wizards' free-running clock is the QSFP refclk via BUFG_GT (100 MHz).
- `rtl/top.v`: ku5p_pcie top plus the QSFP block. VERSION 0x000A0001, FEAT bit 3 = QSFP 4x10G.
  LEDs: LED6 = QPLL0 lock, LED7 = any lane with block lock.
- `host/qsfp10g.cpp`: `status [-w N]`, `reset [lane mask]`, `rxpol`, `txpol`, `loopback`, `diff`,
  `lpmode`, `modreset`, `raw`.

## Registers (BAR0, 0xC00..0xCFC; the rest as in ku5p_pcie)
| offset | | |
|---|---|---|
| 0xC00 QCTRL | RW | [0] reset all lanes, [7:4] RX datapath reset per lane, [11:8] RX polarity, [15:12] TX polarity, [18:16] GTY LOOPBACK, [23:19] TXDIFFCTRL (reset 24), [24] LPMode, [25] hold ResetL low, [26] ModSelL high |
| 0xC04 QSTAT | RO | [0] QPLL0 lock, [1] ModPrsL, [2] IntL, [7:4] gtpowergood, [11:8] tx reset done, [15:12] rx reset done, [19:16] tx usrclk active, [23:20] rx usrclk active, [27:24] CDR lock, [31:28] rx datavalid dropped (sticky) |
| 0xC08 TXHZ | RO | TX PCS clock in Hz (expect 156250000) |
| 0xC0C QID | RO | 0x51534650 "QSFP" |
| 0xC20 + 0x20*n | RO | lane n: +0 [0] block lock [1] high BER [2] rx_status; +4 RX clock Hz; +8 idle words/s; +0xC local fault/s; +0x10 remote fault/s; +0x14 bad blocks/s; +0x18 frame starts/s |

## Build and load
    vivado -mode batch -source gen_ip.tcl     # once
    vivado -mode batch -source build.tcl      # build/top.bit, build/top.bin
    # on oldgamer (the KU5P has no JTAG cable: flash only)
    sudo ~/ku5p_pcie/bin/fpgaflash -b ku5p write top.bin && sudo ~/ku5p_pcie/bin/fpgaflash -b ku5p reboot
    sudo ./qsfp10g status -w 5

To go back to the previous image, write the flash backup the same way. The 2026-11-28 backup is
`oldgamer:~/ku5p_flash_backup_ku5pddr_2026-11-28.bin` (ku5p_ddr VER 0x00030000, sha256 1e6907fe...).
If an image ever breaks PCIe, recovery needs a JTAG cable on the KU5P (J4, 14-pin 1.8 V).

## Status (2026-11-28)
Built with Vivado 2024.2 on the agentic VM (node 0) in 18 min: WNS +0.694 ns, WHS +0.010 ns, 0 critical warnings.
Uses 9.1k LUTs, 22 BUFG_GT, 12 GTY channels (8 PCIe + 4 QSFP) and 3 COMMONs, no MMCM.
Flashed at 0x0 (sha256 bdcc289f...), booted with `fpgaflash -b ku5p reboot`. PCIe came back at Gen3 x8 in 0.5 s.

First boot, no tuning (polarity, swing and equalisation all at default):

| lane | end | partner | block lock | high BER | LF/RF/s | bad blocks/s | partner's view |
|---|---|---|---|---|---|---|---|
| 0 | 1 | LAN switch | 1 | 0 | 0 / 0 | 0 | 7-8 frame starts/s of LAN traffic received |
| 1 | 2 | K7 SFP A (k7_link) | 1 | 0 | 0 / 0 | 0 | K7: LINK UP, RX PCS 156,250,351 Hz (+6.7 ppm vs K7 TX), 156.25 M idles/s |
| 2 | 3 | zlab CX3 `ens6` | 1 | 0 | 0 / 0 | 0 | zlab: carrier, 10000 Mb/s |
| 3 | 4 | (unknown) | 1 | 0 | 0 / 0 | 0 | |

The TXHZ and per-lane RX clock rates read about 153.19 MHz instead of 156.25. Those are measured
against PCIe user_clk, assumed to be 250 MHz, but on oldgamer it runs at about 255 MHz: the slot's
100 MHz PCIe reference is about 2 % fast (probably a BCLK overclock on the Z77 board). The K7 measures the
line correctly against its own oscillator. The rates are therefore scaled by 0.98. Next revision: time
the per-second window from the QSFP 100 MHz oscillator instead.

Next steps: a 10G MAC on each lane (ARP/ping/UDP echo as in k7_link; 10.20.0.2 on lane 1 toward the
K7's 10.20.0.1), the QSFP I2C (module EEPROM), and a multiboot layout (golden image at 0x0,
test images at 8 MB) so a bad image can never take PCIe away.
