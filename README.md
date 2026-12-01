# Hardware projects

FPGA designs and host tools, one self-contained folder per project: Verilog, XDC, Tcl scripts, Linux
host tools, simulation. To reuse one, copy its folder; nothing is shared between folders.

## Start here

| You need | Copy from |
|---|---|
| K7 board pins | `xdc/k7_325t_board_master.xdc` |
| 10GBASE-R without a licensed core | `k7_10g_os` (newest PCS copy: `k7_link/rtl/eth10g.v`, `gearbox.v`) |
| 10G MAC that replies to ARP, ping and UDP echo | `k7_link` |
| Send UDP from the FPGA | `k7_udp` |
| PCIe endpoint with BAR0 registers, flash over PCIe | `k7_pcie` (K7, Gen2 x1), `k7_cap` (K7, Gen2 x4), `ku5p_pcie` (KU5P) |
| DMA to host memory | `k7_cap` (K7), `ku5p_ddr` (KU5P) |
| 10G packet capture into host hugepages (pcap, pcapng) | `k7_cap` (SFP A), `k7_cap_ab` (both SFP+ cages) |
| DDR4 memory test | `ku5p_ddr` (PCIe), `ku5pf_ddr` (JTAG only) |
| 10GBASE-R on GTY (UltraScale+), QSFP 4x10G | `ku5p_10g` (GT wizard 64B66B_ASYNC + verilog-ethernet PCS) |
| Reload the FPGA from flash by a register write | `rtl/fpga_reboot.v` in `k7_cap`, `k7_link`, `ku5p_pcie` |
| Flash tool for the K7 and KU5P cards | `ku5p_pcie/host/fpgaflash.cpp` |

## Toolchain

- **Vivado 2024.2 for everything.** Every Vivado project here built with 2024.2 on 2026-11-27. 2017.4 is only named in past results.
  K7 projects with IP have an `upgrade_ip.tcl`: run it once per checkout before `build.tcl` (2017.4 `.xci` files go to 2024.2).
  KU5P projects need the UltraScale+ devices installed. Project-mode folders (create_project.tcl only) build with `../proj_build.tcl`.
  `timed_build.sh <dir> 2024.2 <numa node> <steps...>` runs and times the steps; `build_queue.sh` rebuilds all.
- Verilog for designs, SystemVerilog only in some testbenches. Host tools are C++ for Linux.
- Build outputs (bitstreams, checkpoints, reports, generated IP) are not committed.

Typical build, from a project folder (each README has the exact steps and the last result):

    vivado -mode batch -source gen_ip.tcl      # KU5P projects: once, creates the IP
    vivado -mode batch -source build.tcl       # build/top.bit (plus top.bin where the design boots from flash)
    vivado -mode batch -source program.tcl     # volatile JTAG load

K7 projects read the committed `.xci` files; their `gen_ip.tcl` is only for changing the IP.
`k7_blink` uses openXC7 in Docker instead (`build.ps1` / `build.sh`).

Scripts and READMEs contain addresses and paths of the original lab (`192.168.0.215`, also called `shed` or
`oldgamer`, is the PC holding the cards; `C:\develop\...` is the workstation). Pass your own `host:port` to
`program.tcl`.

## Boards

**K7 board**: `xc7k325tffg676-2` (speed grade not confirmed), PCIe Gen2 x4, two SFP+ cages, 32 MB QSPI.
- 100 MHz clock F17, LEDs A19 B20 A20 A17 B17 A18 (LVCMOS33)
- PCIe refclk H6/H5, PERST# E17, lane 0 = X0Y3 (J4) down to lane 3 = X0Y0 (R4). The lanes are reversed, so
  `top.xdc` has to override the IP placement
- SFP refclk 156.25 MHz F6/F5. SFP A = X0Y7 (RX B6/B5, TX A4/A3), SFP B = X0Y6
- Flash S25FL256S: FCS_B C23, D0..D3 B24 A25 B22 A22, clock through STARTUPE2

**KU5P x8 card**: `xcku5p-ffvb676-1-e`, 16 MB QSPI (MT25QU128, 1.8 V), PCIe Gen3 x8, 2 GB DDR4.
- PCIe refclk P7/P6, PERST# K9, lane 0 = X0Y11 (F2) down to lane 7 = X0Y4 (Y2)
- DDR clock 100 MHz H23/H24, LEDs J11 H12 J12 J13 J14 J15. DDR4 pins: `ku5p_ddr/top.xdc`

**RK-XCKU5P-F V1.2**: `xcku5p-ffvb676-2-i`, USB-C JTAG/UART, 2 GB DDR4.
- 200 MHz clock T24/U24 (the 50 MHz PL_CLK on AC13 did not toggle), LEDs H9 J9 G11 H11, UART TX/RX AC14/AD13

**Arty A7-35T**: `xc7a35ticsg324-1L`, 100 MHz clock E3.

## Projects

Kintex-7 xc7k325t:
- `k7_blink/` - LED blink with the open-source openXC7 flow (yosys + nextpnr)
- `k7_10g/` - 10GBASE-R link bring-up on SFP A with the Xilinx PCS/PMA core
- `k7_10g_os/` - 10G link using a raw GTX plus open-source PCS (verilog-ethernet)
- `k7_pcie/` - PCIe Gen2 x1 endpoint with BAR0 registers and QSPI flash access
- `k7_nic/` - PCIe plus 10G on both cages combined
- `k7_udp/` - 1 Hz UDP counter sender over 10G, controlled through BAR0
- `k7_cap/` - 10G packet capture: SFP A to a host hugepage ring by DMA over PCIe Gen2 x4, C++ pcap tool
- `k7_cap_ab/` - k7_cap with both SFP+ cages captured into one hugepage ring (port in every record, one pcapng
  interface per cage); flash programmer and REBOOT kept (2024.2; verified on hardware by JTAG load)
- `k7_link/` - dual-port 10G test: replies to ARP, ping and UDP echo on both SFP+ ports, port A also sends a
  1/s ARP heartbeat to the KU5P (2024.2; in the K7 flash 2026-11-29 to 2026-12-01; both ports verified on hardware)
- `k7_echo/` - cut-through 10G echo on SFP A with per-frame latency over PCIe (`k7echo`); 40-50 ns
  first byte in to first byte out, requests from `ku5p_10g`
- `k7_hls/` - Vitis HLS test kernel behind BAR0 (AXI-Lite bridge), checked from the host with `hlstest`

Lab wiring (hosts, cards, 10G ports, addresses): `docs/10g-lab-map.html` (open in a browser).
Echo-latency findings, KU5P end 2 to K7 SFP A: `docs/echo-latency.md`.
Trading sim for newcomers (components, topology, a first live session): `docs/exchange-guide.md`.

Kintex UltraScale+ KU5P:
- `ku5p_pcie/` - x8 card: PCIe endpoint, flash programming and reload over PCIe, `fpgaflash` host tool
- `ku5p_ddr/` - x8 card: DDR4 memory test and host DMA over PCIe, C++ test tool (status in its README)
- `ku5p_10g/` - x8 card: QSFP28 as 4 x 10GBASE-R (40G-to-4x10G breakout), a MAC with an ARP / ping / UDP-echo
  responder on each port, `qsfp10g` host tool (2024.2; in flash until 2026-12-01; all 4 ports verified on hardware)
- `ku5pf_ddr/` - RK-XCKU5P-F: DDR4 test over JTAG
- `ku5p_hls/` - x8 card: the same Vitis HLS test kernel on the KU5P (was flash-loaded; load over JTAG now, since the flash holds ku5p_exchange)

Trading sim (both cards plus zlab; spec and architecture in `ku5p_exchange/doc/`):
- `ku5p_exchange/` - KU5P: exchange with 4 order books, an HLS matching engine, market data over 10G, and an event log
  by PCIe DMA; `exlog` / `exctl` host tools (in the KU5P flash since 2026-12-01)
- `k7_trader/` - K7: fair-value arbitrage trader with an HLS strategy core, kill switch and rate limit, and log DMA;
  `trlog` / `trctl` (in the K7 flash since 2026-12-01)
- `order_client/` - `oec` on zlab: single orders, liquidity flow, market-data listener, log decode; bench runbook `BENCH.md`
- `trading_sim/` - the whole system in software (exsim, trsim, oec) and `simcheck`, the log checker for software and card runs

Host tools (no FPGA design):
- `rdma-rtt/` - TCP/UDP/RDMA RTT benchmark, overload and tuning tests on the zlab-oldgamer 25G links; `echo10g` for
  the K7 10G echo and capture tests
- `fpga-rdma/` - software RoCE v2 RDMA READ requester (a model of a future FPGA engine), RNIC responder, golden capture

Arty A7-35T:
- `arty_blink/` - LED blinker with self-checking testbench and flash script (2024.2)

Related: Arty and RK-XCKU5P-F board bring-up (UART, DDR, Ethernet) is in the separate `squeeze` repository.

## Third-party code

The `rtl/verilog-ethernet/` folders come from the verilog-ethernet project (see `COPYING` there). Some files
are patched locally, as noted in the project READMEs.

## Legacy

Earlier projects with Vivado project-mode scripts (`create_project.tcl`). They were written for 2017.4 and build with 2024.2.

- `blink/` - 1 Hz LED blinker for the Arty A7-35 (xc7a35t)
- `blink.up/` - LED blinker for the KU5P board (xcku5p-ffvb676-2-i), differential system clock, non-project build and JTAG program scripts
- `eth_recv/` - Arty A7-35: shows received MII Ethernet nibbles (`eth_rxd[3:0]`) live on the LEDs
- `udp/` - first UDP sender attempt: a single-module UDP/IP/Ethernet stack sending to 192.168.0.98:5555 over GMII
- `udp_2/` - second UDP sender for the Arty A7-35 over MII (on-board LAN8710A PHY), split into packet generator and MII TX modules
