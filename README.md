# Hardware building blocks

A library of proven FPGA blocks and host tools for the lab's two PCIe cards: a Kintex-7 325T and a Kintex UltraScale+ KU5P. Four of the projects are the blocks the trading sim was built from (exchange on the KU5P, trader on the K7; the sim now lives in [dzheresc/dromos](https://github.com/dzheresc/dromos)), and `ku5p_ddr` is the KU5P DDR4 example.

The project folders below each build and run on their own. To reuse a block, copy the files from the table. Older experiments and everything else are in [`archive/`](#archive). You don't need to read it to start something new.

## Blocks

| You need | Take | From |
|---|---|---|
| PCIe endpoint with BAR0 registers, KU5P (Gen3 x8, 256-bit) | `rtl/pcie_cq_pio.v`, `gen_ip.tcl` | `ku5p_pcie` |
| PCIe endpoint with BAR0 registers, K7 (Gen2 x4, 64-bit) | `rtl/pcie_pio.v`, `ip/pcie_x4` | `k7_cap` |
| Config-flash SPI master, ID / VERSION / FEAT registers | `rtl/spi_regs.v` | `ku5p_pcie` (KU5P), `k7_cap` (K7) |
| Reload the FPGA from flash by a register write (IPROG) | `rtl/fpga_reboot.v` (+ `sim/tb_reboot.v` in ku5p_pcie) | `ku5p_pcie` (KU5P), `k7_link` (K7) |
| Flash tool for both cards over PCIe (`info`, `read`, `write`, `verify`, `reboot`) | `host/fpgaflash.cpp` | `ku5p_pcie` |
| MultiBoot layout tools (KU5P) | `tools/`, `rtl/mb_layout.vh` | `ku5p_pcie` |
| 10GBASE-R on GTY (UltraScale+), QSFP28 as 4 x 10G | `rtl/qsfp10g.v`, `rtl/rx_lock_wd.v`, `gen_ip.tcl`, `clock_groups.tcl` | `ku5p_10g` |
| 10GBASE-R on GTX (7-series), license-free PCS | `rtl/eth10g.v`, `rtl/gearbox.v`, `rtl/rx_lock_wd.v` | `k7_link` |
| 10G MAC port with an ARP / ping / UDP-echo responder and counters | `rtl/link_port.v`, `rtl/echo_core.v`, `sim/tb_link.sv` | `k7_link` (K7), `ku5p_10g` (KU5P) |
| CDC constraints for the vendored verilog-ethernet modules | `eth_cdc.tcl` (both), `rate_cdc.tcl` (ku5p_10g) | `ku5p_10g`, `k7_link` |
| DMA into a host hugepage ring | `rtl/cap_dma.v`, `rtl/afifo.v`, `host/k7cap.cpp` | `k7_cap` |
| Dual-clock FIFO (block RAM, Gray pointers, FWFT) | `rtl/afifo.v` | `k7_cap` |
| Echo latency generator / timestamps | `rtl/lat_gen.v`, `sim/tb_lat.sv` | `ku5p_10g` |
| JTAG load and JTAG-to-AXI register access | `program.tcl`, `open_*.tcl` (the four sim blocks); `jtag_flash.tcl` (not ku5p_10g); `load_jtag.sh` (ku5p_10g: PCI remove, load, rescan) | all four |
| K7 board pins (master XDC) | `k7_325t_board_master.xdc` | `xdc/` |
| KU5P x8 card pins: PCIe, LEDs, config, QSFP28, DDR4 (master XDC) | `ku5p_x8_board_master.xdc` | `xdc/` |
| DDR4 (MIG, 2 GB, 2400 MT/s): IP settings, user-clock bridge, in-fabric memtest | `gen_ip.tcl`, `rtl/ddr_bridge.v`, `rtl/ddr_memtest.v`, `top.xdc` | `ku5p_ddr` |
| Host <-> DDR DMA over PCIe (single transfer) and its BAR0 registers | `rtl/ddr_dma.v`, `rtl/ddr_ctrl.v`, `host/ku5pddr.cpp` | `ku5p_ddr` |
| FPGA die temperature (SYSMONE4) | `rtl/temp_mon.v` | `ku5p_ddr` |
| MIG simulation with the Micron DDR4 model | `sim/mig/` | `ku5p_ddr` |
| Lab wiring: hosts, cards, 10G ports, addresses | `10g-lab-map.html` (open in a browser) | `docs/` |

The newer versions of some blocks live in the trading-sim designs in dromos, and so does the log DMA:
- `ku5p_exchange/rtl/ex_logdma.v` (log DMA);
- `k7_trader/rtl/tr_logdma.v` (log DMA);
- the HLS core wrappers.

## Projects

- `ku5p_pcie/`: KU5P PCIe endpoint, flash programming and reload over PCIe, and the `fpgaflash` host tool.
- `ku5p_10g/`: `ku5p_pcie` plus QSFP28 as 4 x 10GBASE-R (40G-to-4x10G breakout), a MAC and responder on each port, and the `qsfp10g` host tool.
  - It was the KU5P flash image until 2026-12-01, and all 4 ports were verified on hardware.
  - Its build takes `fpgaflash.cpp` from `../ku5p_pcie`.
- `k7_link/`: K7 dual-port 10G with an ARP / ping / UDP-echo responder on both SFP+ ports and a 1/s ARP heartbeat on port A, plus the `k7link` host tool.
  - It was the K7 flash image 2026-11-29 to 2026-12-01.
- `k7_cap/`: K7 10G packet capture from SFP A into a host hugepage ring by DMA over PCIe Gen2 x4, plus the `k7cap` pcap tool.
- `ku5p_ddr/`: KU5P DDR4 example: `ku5p_pcie` plus the 2 GB DDR4 (MIG at 2400 MT/s), an in-fabric memory test, host <-> DDR DMA, die temperature and the `ku5pddr` host tool.
  - Simulation passes on the real MIG RTL with the Micron model (2024.2). The 2024.2 build meets timing but has **no hardware result yet**; the 2017.4 MIG calibrated on this board but returned corrupt reads. Status in its README.

Each README has the build steps, the register map and the last hardware result.

## Toolchain

- **Vivado 2024.2 for everything.** KU5P projects need the UltraScale+ devices installed. K7 projects read the committed `.xci` files; run `upgrade_ip.tcl` once per checkout before `build.tcl`.
- Verilog for designs, SystemVerilog only in some testbenches. Host tools are C++ for Linux.
- Build outputs (bitstreams, checkpoints, reports, generated IP) are not committed.
- `./timed_build.sh <dir> 2024.2 <numa node> <steps...>` runs and times the Tcl steps, for example `./timed_build.sh ku5p_10g 2024.2 0 gen_ip build`. `<dir>` can be in the archive: `archive/k7_echo`.
- `./run_all_sims.sh <numa node> [project ...]` runs the behavioural sims and prints a PASS/FAIL table.

Typical build, from a project folder:

    vivado -mode batch -source gen_ip.tcl      # KU5P projects: once, creates the IP
    vivado -mode batch -source build.tcl       # build/top.bit (plus top.bin where the design boots from flash)
    vivado -mode batch -source program.tcl     # volatile JTAG load

Scripts and READMEs use the addresses and paths of the original lab:
- `192.168.0.215`, also called `shed` or `oldgamer`, is the PC holding the cards;
- `C:\develop\...` is the workstation.

Pass your own `host:port` to `program.tcl`.

## Boards

**K7 board**: `xc7k325tffg676-2` (speed grade not confirmed), PCIe Gen2 x4, two SFP+ cages, 32 MB QSPI.
- 100 MHz clock F17, LEDs A19 B20 A20 A17 B17 A18 (LVCMOS33)
- PCIe refclk H6/H5, PERST# E17, lane 0 = X0Y3 (J4) down to lane 3 = X0Y0 (R4). The lanes are reversed, so
  `top.xdc` has to override the IP placement
- SFP refclk 156.25 MHz F6/F5. SFP A = X0Y7 (RX B6/B5, TX A4/A3), SFP B = X0Y6
- Flash S25FL256S: FCS_B C23, D0..D3 B24 A25 B22 A22, clock through STARTUPE2

**KU5P x8 card**: `xcku5p-ffvb676-1-e`, 16 MB QSPI (MT25QU128, 1.8 V), PCIe Gen3 x8, 2 GB DDR4.
- PCIe refclk P7/P6, PERST# K9, lane 0 = X0Y11 (F2) down to lane 7 = X0Y4 (Y2)
- DDR clock 100 MHz H23/H24, LEDs J11 H12 J12 J13 J14 J15. DDR4 pins: `ku5p_ddr/top.xdc`; all KU5P pins in one file: `xdc/ku5p_x8_board_master.xdc`

**RK-XCKU5P-F V1.2**: `xcku5p-ffvb676-2-i`, USB-C JTAG/UART, 2 GB DDR4.
- 200 MHz clock T24/U24 (the 50 MHz PL_CLK on AC13 did not toggle), LEDs H9 J9 G11 H11, UART TX/RX AC14/AD13

**Arty A7-35T**: `xc7a35ticsg324-1L`, 100 MHz clock E3.

Related: Arty and RK-XCKU5P-F board bring-up (UART, DDR, Ethernet) is in the separate `squeeze` repository.

## Third-party code

The `rtl/verilog-ethernet/` folders come from the verilog-ethernet project (see `COPYING` there). Some files
are patched locally, as noted in the project READMEs.

## Archive

`archive/` holds everything else, unchanged except for its path: earlier bring-up designs, experiments, host benchmarks, and the trading-sim copies as of 2026-12-01 (5a8311d). When a README names a project that isn't at the root, look in `archive/<name>`. The paths inside each folder didn't change, so `./timed_build.sh archive/<name> ...` still works.

- K7:
  - `k7_blink` (openXC7);
  - `k7_10g` (Xilinx PCS/PMA core);
  - `k7_10g_os` (first license-free PCS);
  - `k7_pcie` (Gen2 x1 + flash);
  - `k7_nic`;
  - `k7_udp`;
  - `k7_cap_ab` (capture on both cages, pcapng);
  - `k7_echo` (cut-through echo, 40-50 ns, latency over PCIe);
  - `k7_hls` (HLS kernel behind BAR0);
  - `k7_host_ram`.
- KU5P:
  - `ku5pf_ddr` (RK-XCKU5P-F DDR4 over JTAG);
  - `ku5p_hls`.
- Trading sim:
  - `ku5p_exchange`, `k7_trader`, `order_client`, `trading_sim`;
  - `docs/exchange-guide.md`.

  These are frozen copies: work on them in dromos.
- Host tools:
  - `rdma-rtt` (TCP/UDP/RDMA RTT on 25G, `echo10g`);
  - `fpga-rdma` (software RoCE v2 READ requester).
- Arty and legacy project-mode designs:
  - `arty_blink`, `blink`, `blink.up`, `eth_recv`, `udp`, `udp_2`;
  - `proj_build.tcl`.
- Notes:
  - `docs/echo-latency.md` (echo latency, KU5P end 2 to K7 SFP A);
  - `build_queue.sh` (the 2026-11-27 full rebuild; historical).
