# ku5p_ddr: DDR4 demo for the KU5P board (memory test + host DMA over PCIe)

Builds on `ku5p_pcie` (same PCIe endpoint 10ee:9021, ID "KUPC", BAR0 4 KB, config-flash SPI
master and the REBOOT register at 0x0FC, so `fpgaflash -b ku5p` keeps working and the card can
always be re-flashed over PCIe) and adds the board's 2 GB of DDR4.

## Memory on the board (vendor docs, `XCKU5P-FFVB676-slim`)
- Two Micron MT40A512M16HA-075E (8 Gb, x16) side by side: 32-bit bus, 2 GB, single rank,
  no ECC, data mask used (DM_NO_DBI). Banks 65/66 (HP, 1.2 V).
- 100 MHz differential DDR system clock on H23/H24. Pinout in `top.xdc` (from the vendor's
  `Demo/KU5P_DDR4_TEST/IO_KU5P.xdc`; DM pins renamed to the MIG's `c0_ddr4_dm_dbi_n`).
- The vendor's PCIe+DDR demo runs it at 2400 MT/s (tCK 833 ps, CL17/CWL12), their plain DDR test
  at 1250 MT/s. This design uses 2400 MT/s: ui_clk 300 MHz, 256-bit app data = one BL8 burst
  (32 bytes) per command, peak 9.6 GB/s. `gen_ip.tcl 1250` regenerates the MIG at 1600 MT/s
  (tCK 1250 ps) if 2400 does not calibrate.

## Design
- `rtl/top.v`          ku5p_pcie top + MIG (`ddr4_0`, native interface) + the blocks below.
- `rtl/ddr_bridge.v`   user_clk (250 MHz) <-> ui_clk (300 MHz) DDR port: async command FIFO and
                       read-data FIFO (XPM), reads only issued when the read FIFO has room.
                       Hands the MIG to the memory test while that runs.
- `rtl/ddr_memtest.v`  In-fabric write pass + read/verify pass straight on the MIG at full rate,
                       four patterns (address^seed, inverted, xorshift, seed/~seed alternating),
                       error count, first failing address/expected/read word, cycle counts.
- `rtl/ddr_dma.v`      One-transfer-at-a-time DMA on the PCIe requester interfaces (RQ/RC,
                       client tags): host->DDR with memory reads of min(MRRS, 512) bytes and up to
                       16 tags in flight (completions are placed by tag + byte count, so they may
                       arrive split and out of order); DDR->host with memory writes of
                       min(MPS, 256) bytes.
- `rtl/ddr_ctrl.v`     Registers 0xC00..0xCBC (map at the top of the file), single 32-byte
                       accesses, clock-domain crossings.
- `rtl/spi_regs.v`, `pcie_cq_pio.v`, `fpga_reboot.v` unchanged from ku5p_pcie.
- `sim/tb_ddr.sv`      Datapath test against a behavioral MIG (random ready, 20-40 cycle read
                       latency) and a host model (RCB splitting, interleaved completions):
                       `sim/run_sim.sh` (see Simulation).
- `host/ku5pddr.cpp`   Linux tool: `status`, `memtest`, `dmatest` (random data over all 2 GB from
                       the host, read back, verify, bandwidth), `write`/`read` a file, `peek`/`poke`,
                       `recal`. DMA buffers are 2 MB hugepages (root, no IOMMU, like k7cap).

LEDs (silkscreen LED2..LED7): heartbeat, PERST# released, link up, SPI busy, DDR calibrated,
memory test found errors.

## Build (Vivado 2024.2 with UltraScale+; do not use 2017.4)
    vivado -mode batch -source gen_ip.tcl      # once (PCIe, MIG, JTAG-AXI)
    vivado -mode batch -source build.tcl       # -> build/top.bit, build/top.bin
    g++ -O2 -std=c++17 -o bin/ku5pddr host/ku5pddr.cpp

## Simulation (Vivado 2024.2 xsim)
`sim/run_sim.sh` runs `tb_ddr` and prints PASS or FAIL. It uses only the RTL and the precompiled XPM
library, so it needs no `gen_ip.tcl`. The build VM has no gcc, so run it in Docker from this folder:

    docker run --rm --cpuset-cpus=0-13 --cpuset-mems=0 -u $(id -u):$(id -g) -e HOME=/tmp \
      -v /usr/lib/locale/locale-archive:/usr/lib/locale/locale-archive:ro \
      -v /opt/Xilinx:/opt/Xilinx:ro -v $PWD:/w -w /w/sim node:22-bookworm sh -c \
      'mkdir -p /tmp/lib && ln -sf /usr/lib/x86_64-linux-gnu/libtinfo.so.6 /tmp/lib/libtinfo.so.5 && LD_LIBRARY_PATH=/tmp/lib ./run_sim.sh'

Result 2026-11-29 (2024.2): PASS, 0 failures, 38.9 us simulated, 32 s wall including the compile.
The 4 memtest modes, 3 DMA passes in each direction of 8 KB (16-96 MRd, up to 256-byte MWr), and the
bad-argument error code are all checked.

`sim/mig/run_mig_sim.sh [numa node] [DDR_PERIOD_PS]` runs `ddr_memtest` on the real MIG RTL and the Micron
DDR4 model from the MIG example design. Run it natively on the build VM. Vivado (numactl-pinned) creates
`ddr4_0` (same settings as `gen_ip.tcl`), opens its example project in `sim/mig/work/` (gitignored), swaps in
`sim/mig/example_tb.sv` and writes the xsim scripts. xsim then runs in Docker pinned to the same node. Prints PASS or FAIL.
Result 2026-11-29 (2024.2, 833 ps): PASS, calibration done, memtest modes 0-2 with 0 errors, 16 us
simulated, 160 s wall (about 110 s of it is IP and example-project generation).
A watchdog in `example_tb.sv` ends a hung run at 200 us sim time with TEST FAILED (timeout); `MIG_SIM_TIMEOUT`
(default 1800 s) bounds the xsim step in wall time. PASS needs exit 0, TEST PASSED, no TEST FAILED and no
`ERROR`/`FATAL`/`Error`/`Fatal` line; the node argument must be 0 or 1 (else exit 2). Checked 2026-11-29: a forced
hang (TB waiting on a calibration value that never comes) gives FAIL, exit 1, after 260 s. The xsim container runs
with `--init` (tini as PID 1, signals to the whole process group) under `timeout -k 10`, and is also killed by name
on expiry: with `MIG_SIM_TIMEOUT=60` on a forced hang the script exits 59.6 s after the container starts (FAIL,
exit 1, xsim step rc 124) and no container is left (2026-11-29).

## Status (2026-11-21)
- Latest build, in 2024.2 with the die temperature register (0xC74): timing met, WNS +0.221 ns,
  WHS +0.010 ns. No hardware result for the 2024.2 build is recorded here.
- **The MIG from Vivado 2017.4 does not work on this board**: calibration passes but every read returns
  a corrupt lower half of the burst (the writes are correct, checked with an ILA). 1250 MT/s did not calibrate.
- Datapath simulation passes (2024.2, see Simulation). A host to DDR DMA timed out once on hardware (2017.4 build) and was not
  debugged; counters were added at 0xC60..0xC70 (`ku5pddr regs` dumps them).
- Debug aids: `build.tcl -tclargs debug` (with `gen_ip.tcl ... debug`) and `mig_report.tcl`;
  `build.tcl -tclargs ila` and `ila_capture.tcl`. `sim/mig` runs the memory test on the real MIG RTL
  (see Simulation).

## Load and run
Normal path (no JTAG): write the image with the ku5p_pcie tool, then reload the FPGA from flash with
the REBOOT register (verified on ku5p_pcie v7: back on the bus in ~0.5 s, BARs working, no host
reboot; a warm reboot of the PC is only needed after a JTAG load):

    sudo ~/ku5p_pcie/bin/fpgaflash -b ku5p write build/top.bin
    sudo ~/ku5p_pcie/bin/fpgaflash -b ku5p reboot

Then:

    sudo bin/ku5pddr status          # calibration, link, MPS/MRRS
    sudo bin/ku5pddr memtest         # all 2 GB, 4 patterns, in the FPGA
    sudo bin/ku5pddr dmatest         # all 2 GB from the host over PCIe
    sudo bin/ku5pddr peek 0x1000

If anything goes wrong the flash can be rewritten over PCIe as long as the link comes up (this
design keeps the SPI registers), and the factory image backup is at oldgamer `~/ku5p_factory_a.bin`.

Rebuild 2026-11-27 (2024.2, agentic VM, `../timed_build.sh ku5p_ddr 2024.2 0 gen_ip`, one NUMA node): gen_ip 2 min 27 s, build 24 min 55 s.
Timing met: WNS +0.343 ns, WHS +0.011 ns. 16.5k LUTs, 58 BRAM tiles, 0 critical warnings. Not flashed. This is the longest build in the repo.
