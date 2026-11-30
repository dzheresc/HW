# ku5p_10g: 4 x 10GBASE-R on the KU5P board's QSFP28 (40G-to-4x10G breakout)

`ku5p_pcie` (PCIe endpoint 10ee:9021, ID "KUPC", BAR0 4 KB, config-flash SPI master, REBOOT register,
so `fpgaflash -b ku5p` keeps working and the card can always be re-flashed over PCIe) plus four
independent 10GBASE-R ports on the QSFP28 cage, each with a 10G MAC and an ARP / ping / UDP-echo
responder (as in k7_link). License-free: GT wizard + open-source PCS and MAC (verilog-ethernet).

## Lab cabling (2026-11-28)

| lane | breakout end | GTY | goes to | KU5P IP (default) | MAC | partner |
|---|---|---|---|---|---|---|
| 0 | 1 | X0Y12 | LAN switch | 192.168.1.110/23 LAN | 02:4B:55:00:01:01 | LAN hosts |
| 1 | 2 | X0Y13 | K7 card SFP A (k7_link) | 10.20.0.2 | 02:4B:55:00:02:01 | K7 10.20.0.1 |
| 2 | 3 | X0Y14 | zlab ConnectX-3 port A (`ens6`) | 10.30.0.1 | 02:4B:55:00:03:01 | zlab 10.30.0.2 (netplan `63-10g-ku5p.yaml`) |
| 3 | 4 | X0Y15 | Proxmox main host (`vmbr1`, MTU 1500) | 10.40.0.1 | 02:4B:55:00:04:01 | Proxmox 10.40.0.2 |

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
- `rtl/qsfp10g.v`: the 4 lanes, each `eth_phy_10g` (verilog-ethernet, `BIT_REVERSE=1` as in Corundum
  for the GTY gearbox) plus a `link_port`. It counts RX PCS events per second and syncs the status
  into the PCIe clock. The wizards' free-running clock is the QSFP refclk via BUFG_GT (100 MHz);
  the 1 s measuring window is timed from it too, so the Hz readings are right even though
  oldgamer's PCIe reference clock is ~2 % fast.
- `rtl/link_port.v`, `rtl/echo_core.v`: from k7_link (`eth_mac_10g_fifo` + reply-only responder,
  line rate, jumbo frames), with MAC and IP as run-time inputs instead of parameters. Answered: ARP
  requests for the port's IP, unicast ping, UDP to port 7. The port never starts traffic.
- `rtl/lat_gen.v` (since 0x000A0003): echo-latency generator on lane 1 (end 2, toward K7 SFP A running
  R3's `k7_echo`). One test frame in flight (EtherType 0x88B5, big-endian sequence at bytes 14..17),
  timestamped at the XGMII: A = first byte out to last byte back, B = first byte out to first byte back
  (6.4 ns resolution; RX events cross into the TX clock, ~3 cycles included). It goes into the MAC TX
  between replies (link_port aux input); the reply is checked on the MAC RX stream.
- `rtl/top.v`: ku5p_pcie top plus the QSFP block. VERSION 0x000A0003, FEAT bit 3 = QSFP 4x10G.
  LEDs: LED6 = QPLL0 lock, LED7 = any lane with block lock.
- `clock_groups.tcl`: the asynchronous clock groups, sourced after `synth_design` (the GT user
  clocks don't exist while the XDC is read during synthesis, so groups set there come out empty).
- `eth_cdc.tcl`: the shared verilog-ethernet CDC constraints (byte-identical to ku5p_exchange's and
  k7_trader's, sha256 c249a81f...): set_bus_skew on every axis_async_fifo pointer crossing, found by
  its synchronizer registers, sourced after `clock_groups.tcl`. build.tcl writes `bus_skew.rpt`,
  `cdc.rpt` and `exceptions_ignored.rpt` and fails on a violated bus skew, on a constraint without
  paths, or when no bus skew constraint is met at all.
- `rate_cdc.tcl`: set_bus_skew (min source / destination period, 4 ns) on qsfp10g's 25 rate_meter Gray
  counters (4 lanes x 6 + the TX clock meter) into the register clock, through eth_cdc.tcl's
  `ethcdc_skew` (fails on a missing path); fails unless it finds exactly 25. Byte-identical copy in
  ku5p_exchange.
- Build gates and outputs: no bitstream unless every timing constraint is met (report_timing_summary's
  verdict, so pulse width and recovery / removal count too) and WNS / WHS are numbers;
  `ALLOW_TIMING_FAIL=1` (bring-up only) writes it anyway and BUILD DONE says "TIMING FAILED
  (overridden)". The old top.bit / ltx / bin / prm are deleted at the start, so a failed build leaves
  none behind. `build/routed.dcp` lets constraint changes be checked without a rebuild.
- `host/qsfp10g.cpp`: `status [-w N]`, `reset [lane mask]`, `rxpol`, `txpol`, `loopback`, `diff`,
  `lpmode`, `modreset`, `ip LANE A.B.C.D`, `mac LANE XX:..`, `lat [-n N] [-l LEN] [-g GAP_NS] [-t TIMEOUT_US]`,
  `lat show|stop`, `raw`.
- `sim/`: `run_sim.sh [tb_link|tb_lat]` (xsim in Docker). tb_link: the k7_link responder testbench; tb_lat:
  lat_gen through a 40-word XGMII loop at 64/1518/9000/65 B plus lost counting. Both PASS.

## Registers (BAR0, 0xC00..0xDFC; the rest as in ku5p_pcie)
| offset | | |
|---|---|---|
| 0xC00 QCTRL | RW | [0] reset all lanes, [7:4] RX datapath reset per lane, [11:8] RX polarity, [15:12] TX polarity, [18:16] GTY LOOPBACK, [23:19] TXDIFFCTRL (reset 24), [24] LPMode, [25] hold ResetL low, [26] ModSelL high |
| 0xC04 QSTAT | RO | [0] QPLL0 lock, [1] ModPrsL, [2] IntL, [7:4] gtpowergood, [11:8] tx reset done, [15:12] rx reset done, [19:16] tx usrclk active, [23:20] rx usrclk active, [27:24] CDR lock, [31:28] rx datavalid dropped (sticky) |
| 0xC08 TXHZ | RO | TX PCS clock in Hz (expect 156250000) |
| 0xC0C QID | RO | 0x51534650 "QSFP" |
| 0xC20 + 0x20*n | RO | lane n: +0 [0] block lock [1] high BER [2] rx_status [15:8] lock-loss episodes after a 10 ms qualified lock (bring-up and lock blips during an outage count 0; a link that never holds lock 10 ms counts 0 episodes: check [23:16] retries and the port's RX_BAD_FCS, 0xD04 + 0x40 n) [23:16] all RX resets by the lock watchdog (`rtl/rx_lock_wd.v`, same as ku5p_exchange: PHY reset request ~every 2 ms or 100 ms without lock; both saturate at 255); +4 RX clock Hz; +8 idle words/s; +0xC local fault/s; +0x10 remote fault/s; +0x14 bad blocks/s; +0x18 frame starts/s |
| 0xD00 + 0x40*n | RO | port n counters: +00 rx good, +04 bad FCS, +08 bad frames, +0C RX FIFO overflow, +10 ARP replies, +14 ping replies, +18 UDP replies, +1C TX frames |
| 0xE00..0xE1C | RW | latency generator: +00 CTRL [0] run (0->1 clears stats), +04 LEN (incl. FCS, 64..9000), +08 GAP cycles, +0C COUNT (0 = until stopped), +10/+14 DMAC, +18 EtherType, +1C timeout cycles |
| 0xE40..0xE7C | RO | sent, good, lost, bad; A last/min/max/sum[47:0]; B last/min/max/sum[47:0]; TX duration; [0] running [1] done [2] waiting |
| 0xD20 + 0x40*n | RW | port n IP; +0x24 MAC[47:32], +0x28 MAC[31:0]. Volatile: back to the defaults above on reboot |

## Build and load
All builds (bitstream and host tool) run on the build machine; oldgamer only hosts the card and runs the
tests. Copy `build/top.bin` and `host/qsfp10g` to oldgamer `~/ku5p_10g/`.

    vivado -mode batch -source gen_ip.tcl     # once
    vivado -mode batch -source build.tcl      # build/top.bit, build/top.bin
    # host tool (no gcc on the build VM: use Docker), static binary
    docker run --rm -u $(id -u):$(id -g) -v $PWD/host:/w -w /w node:22-bookworm g++ -O2 -Wall -static -o qsfp10g qsfp10g.cpp
**Load for testing (volatile, JTAG; since 2026-11-30 the KU5P has its own cable, hw_server target serial
13620207920da2):** from the build VM, with `hw_server -d -s TCP::3121` running on oldgamer and R3 / lab told:

    ./load_jtag.sh [build dir]    # PCI remove of 01:00.0 on oldgamer, program.tcl (open_ku5p.tcl: cable
                                  # KU5P_JTAG_SERIAL, xcku5p check), rescan; the flash is not touched
    sudo ./qsfp10g status -w 5    # on oldgamer

A power cycle or `fpgaflash -b ku5p reboot` returns to the flash image.

**Write the flash (persistent; single image at address 0):** the flash holds one image at 0 (v3,
0x000A0003). The fpgaflash on oldgamer (`~/ku5p_pcie/bin/fpgaflash`) is still the 2026-11-20 build, which
writes at 0 without asking. The current fpgaflash (ku5p_pcie/host, MultiBoot guards) refuses any write
that touches 0x000000-0x4FFFFF unless `--golden` is given, so with it a single-image write is

    sudo fpgaflash -b ku5p --golden write top.bin && sudo fpgaflash -b ku5p reboot

(`-s update` writes belong to the shelved MultiBoot plan below, not to the single-image flash.)
To go back to the previous image, write the flash backup the same way. The 2026-11-28 backup is
`oldgamer:~/ku5p_flash_backup_ku5pddr_2026-11-28.bin` (ku5p_ddr VER 0x00030000, sha256 1e6907fe...).
If an image ever breaks PCIe, it is recovered over JTAG (load_jtag.sh with a working image, then rewrite
the flash); before 2026-11-30 that needed a cable on J4.

## Status: first image, PCS only (2026-11-28, VER 0x000A0001)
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

## Status: MAC + responder on all 4 ports (2026-11-28/29, VER 0x000A0002, in flash)
Built on the agentic VM: WNS +0.513 ns, WHS +0.012 ns, 0 critical warnings. 18.9k LUTs (8.7 %),
28.3k FFs (6.5 %), 60.5 BRAM36 (12.6 %), 12 of 16 GTY, 22 BUFG_GT. Flash sha256 edeca720...
TX clock now reads 156.250001 MHz.

| end | partner | test | result |
|---|---|---|---|
| 1 | LAN switch | ping 192.168.1.110 from oldgamer | 3/3, 49 µs |
| 2 | K7 SFP A | k7_link 0x00050001 sends an ARP request for 10.20.0.2 every second | every one answered (621/621 ARP replies after ~10 min) |
| 3 | zlab `ens6` (10.30.0.2/24) | ping 10.30.0.1 | 5/5, 63 µs; 1472-byte DF pings 3/3 |
| 4 | Proxmox `vmbr1` (10.40.0.2/24) | ping 10.40.0.1 | 26/26 |

The bad-frame / bad-FCS counts that appear on a port come from its link going up or down (the
partner rebooting or being reprogrammed). They do not grow while the link is up.

Next steps: the QSFP I2C (module EEPROM), and a multiboot layout (golden image at 0x0, test
images at 8 MB) so a bad image can never take PCIe away.

## Echo latency to the K7 (2026-11-29, VER 0x000A0003, in flash)
Built in 27 min: WNS +0.500 ns, WHS +0.011 ns, 0 critical warnings, 19.9k LUTs (9.2 %), 30.6k FFs (7.0 %).
Flash sha256 f99a4a07... (oldgamer `~/ku5p_10g/v3/`). The K7 ran R3's `k7_echo` 0x00060002 (JTAG). 10,000 frames
per run, 1 µs gap, 0 lost / 0 bad in all 12 runs. Means in ns; "path" = A minus the K7's own first-in to
last-out time = both directions of cable + GTY/GTX + PCS (+ ~19 ns sync on the KU5P).

| K7 mode | size | A (out -> last back) | B (out -> first back) | K7 first in -> first out | K7 first in -> last out | path |
|---|---|---|---|---|---|---|
| swap, prefill 3 | 64 | 460.3 | 402.6 | 50.0 | 106.7 | 353.6 |
| swap, prefill 3 | 1518 | 1614.7 | 398.6 | 46.1 | 1262.4 | 352.3 |
| swap, prefill 3 | 9000 | 7606.4 | 399.9 | 46.4 | 7252.9 | 353.5 |
| raw, prefill 3 | 64 | 452.2 | 394.5 | 40.5 | 98.7 | 353.5 |
| raw, prefill 3 | 1518 | 1607.8 | 391.7 | 40.2 | 1256.7 | 351.1 |
| raw, prefill 3 | 9000 | 7600.1 | 393.5 | 40.1 | 7246.3 | 353.8 |

So about 353 ns for the two link directions, or ~167 ns per direction once the KU5P's sync is taken off,
independent of frame size. KU5P B varies by 2-3 cycles (384-416 ns over all runs). On the first K7 build
(prefill 2) the lost frames matched the K7's TX underflows one for one (0.05 % at 64 B, 2 % at 9000 B),
which is how that bug was found.

## MultiBoot (golden + update slot; plan step S0 = offline only, nothing written to flash)

**Status: MultiBoot v2 built and reviewed, not deployed (2026-11-30).** The KU5P has JTAG (target
13620207920da2), so recovery is by JTAG; the flash still holds v3 0x000A0003. The hardware steps S1-S7
below are shelved; the v2 images stay in the ku5p-multiboot-v2 worktree's build dirs.

A bad image at flash address 0 leaves the card without PCIe: recovery needs JTAG (since 2026-11-30 the KU5P
has a JTAG cable, hw_server target serial 13620207920da2; before that only a cable on J4). The
MultiBoot layout keeps a proven **golden** image at 0 that the card always boots, and puts new images
(the exchange) in an **update** slot that is only started on request.

**v2 (2026-11-30, the user's decision):** the golden is **ku5p_pcie** + the MultiBoot delta (its
`build.tcl mb=golden`, VERSION 0x00020002), not this design: the exchange image (10.1-10.5 MB compressed)
did not fit next to a 6.35 MB ku5p_10g golden. This design stays the **update-slot test image**
(`build.tcl mb=update`, VERSION 0x000A0005). The v1 sections further down (S0 results, the PR #35
rebuild) describe the superseded layout with the boundary at 0x680000.

**Layout** (MT25QU128, 16 MB, 3-byte addresses; the boundary is set only in `rtl/mb_layout.vh`, and
`fpgaflash`'s `kUpdate` must match: `build.tcl mb=...` checks it before synthesis):

| range | slot | content |
|---|---|---|
| 0x000000-0x4FFFFF | golden (5 MB) | ku5p_pcie + MultiBoot delta, VERSION 0x00020002 |
| 0x500000-0xFFFFFF | update (11 MB, 11534336 bytes) | the exchange; for tests this design, VERSION 0x000A0005 |

Boundary from the real golden size: 4946232 B + 256 KB margin = 5208376 -> next 64 KB sector 0x500000
(golden margin 296648 B; update slot 16777216 - 5242880 = 11534336 B).

Today's flash (2026-11-29) holds v3 (0x000A0003) **compressed**: 6469612 bytes, ending at 0x62B7EB, which
is **above** the v2 boundary: writing the update slot first would overwrite the tail of the image the card
boots from. So in v2 the golden is written first (S4 before S3, see the plan), with no reboot or power-off
until both are written and verified.

**Golden-first**: power-on and REBOOT "BOOT" always load the golden (it has no NEXT_CONFIG jump).
The host starts the update image explicitly with `fpgaflash -b ku5p reboot -s update` (REBOOT "UPDT",
IPROG with WBSTAR = 0x500000). Why not a golden that jumps on by itself: an update image that configures
fine but is functionally broken (PCIe dead) is not caught by fallback, and every power cycle would land
in it again. With golden-first, a power cycle always returns to the golden. The cost: after a host power
cycle the host runs `reboot -s update` once (~0.5 s, the BAR works straight after, as with today's reboot).
"Reboot to golden" is REBOOT "BOOT" (or "GOLD", the same WBSTAR 0 in this layout) from the update image.
A configuration error while loading the update slot (CRC, IDCODE, watchdog) falls back to the golden.

**Registers added** (FEAT[2]; the rest as in ku5p_pcie): REBOOT 0x0FC also takes 0x55504454 "UPDT" and
0x474F4C44 "GOLD"; 0x030 BOOTSTS (the last configuration BOOTSTS value read through the ICAP; reading it
starts a new ICAP read, on demand), 0x034 BOOTINFO ([31] a read completed, [30] nothing returned, [29] AVAIL
timeout, [28] aborted by a reboot, [27:16] completed reads, [15:8] nonzero words, [7:0] read cycle), 0x038
MBADDR (the update-slot address the design uses). `fpgaflash ... bootsts` triggers a read and prints them.
REBOOT never depends on that read (PR #35 review): there is no start-up ICAP read, a reboot from idle goes
straight to the v3 IPROG sequence; a reboot while a read's sync words go out (before its read command)
aborts it with DESYNC and then sends the same sequence; once the read command is out, the bounded read
(< 1 us) completes first and the v3 sequence follows (aborting a pending readback is not a documented UG570
sequence); every read state is bounded (AVAIL wait: timeout).

**Bitstream settings** (`build.tcl mb=golden|update`, output in `build_golden/` / `build_update/`):
both COMPRESS, SPIx4, 51 MHz, CONFIGFALLBACK ENABLE; the update also TIMER_CFG 0x30000 (watchdog for its
own load). What Vivado 2024.2 writes for xcku5p was checked by decoding bitstreams
(`tools/mb_encoding.tcl` + `tools/mbparse.py`):
- NEXT_CONFIG_ADDR 0x800000 + NEXT_CONFIG_REBOOT: WBSTAR 00800000 then CMD IPROG right after the sync word
  (WBSTAR is the plain byte address with RS bits 0; fpga_reboot writes the same encoding).
- CONFIGFALLBACK ENABLE: **no change in the packet stream** (identical to a bitstream without it; Vivado
  logs "ConfigFallback is enabled for multi-boot bitstream" for the jumping image). So fallback cannot be
  shown from the decoded packets; it has to be shown on hardware (S6).
- TIMER_CFG 0x10000: TIMER register 40010000 (bit 30 = config watchdog on).

**Offline checks (S0)**: `sim/run_mb_sim.sh` (Docker, see its header) runs tb_regs (register decode at
DATA_W 64/128/256), tb_reboot (BOOTSTS read + DESYNC + IPROG word sequences for BOOT/UPDT/GOLD, the UPDT
ICAP word asserted as the computed bit swap of MB_UPDATE_ADDR; BOOT with AVAIL stuck low and no read gives
exactly the v3 sequence; a read with AVAIL stuck low times out; a reboot in the read window or right after
the read command completes the read, then sends the v3 sequence; a reboot before the read command aborts it
(DESYNC, no read command sent) and then sends the v3 sequence; RDWRB only switched with CSIB high) and
tb_icap_unisim (on Xilinx's ICAPE3/SIM_CONFIGE3 model: an on-demand register read returns the model's
IDCODE, and an UPDT reboot issued during a read ends with WBSTAR = MB_UPDATE_ADDR (00500000 in v2) and an IPROG in the model). The model leaves BOOTSTS at 0. The read sends the
bus width words 000000BB/11220044 before sync: the model ignores ICAP traffic without them.
`tools/mbparse.py IMAGE --check golden|update` decodes an image and fails a golden that IPROGs (or jumps
anywhere but the update slot) and an update image that jumps on. `fpgaflash -b ku5p --dry-run ...` prints
what a write or erase would do and runs the image checks without a device.

**fpgaflash** (ku5p_pcie/host): `-s golden|update` names a slot; any erase/write in 0x000000-0x67FFFF needs
`--golden`; a KU5P write is refused for a .bit, no sync word, an IDCODE other than 04a62093, an image larger
than its slot, or any image that IPROGs (golden-first: the golden does not jump either). `reboot -s update`
is refused unless MBADDR equals fpgaflash's layout and the slot reads back with a sync word, the KU5P
IDCODE and no IPROG. The boundary must be a multiple of the 64 KB sector (fpgaflash static_assert,
build.tcl gate). One
command per run: a write and a reboot are always separate invocations, and a write always verifies.

### S0 results (2026-11-29, Vivado 2024.2, agentic VM node 0; nothing written to flash)

| image | build | WNS / WHS | critical warnings | `.bin` size | ends at | slot |
|---|---|---|---|---|---|---|
| `build.tcl mb=golden` (VER 0x000A0004) | 28 min 34 s | +0.587 / +0.012 ns | 0 | 6381072 B | 0x615E0F | golden, 433 KB below 0x680000 |
| `build.tcl mb=update` (VER 0x000A0005) | 27 min 49 s | +0.397 / +0.011 ns | 0 | 6224660 B | 0x680000 + 0x5EFB13 | update (9961472 B) |

(gen_ip 2 min 51 s; golden: 19966 LUTs, 30656 FFs, 60.5 BRAM tiles.) Packet decode (`tools/mbparse.py`):
both images have one sync word (0x50), IDCODE 04a62093, WBSTAR 0 and no IPROG; the only header
difference is TIMER: 00000000 in the golden, 40030000 in the update (config watchdog on). Both pass
`--check golden` / `--check update`. CONFIGFALLBACK does not appear in either packet stream (see above).
`tools/mb_layout.tcl` (write_cfgmem) accepts the combined layout: golden 0x000000-0x615E0F, update
0x680000-0xC6FB13, sync words at 0x000050 and 0x680050. `sim/run_mb_sim.sh`: all 5 PASS.

### Rebuild after the PR #35 fixes (2026-11-30, commit e38b2df RTL, node 0; nothing written to flash)

These are the images for the hardware steps (the S0 ones above are superseded and kept in
`build_{golden,update}_s0/`, ignored).

| image | build | WNS / WHS | critical warnings | `.bin` size | ends at | sha256 (`top.bin`) |
|---|---|---|---|---|---|---|
| `build_golden/` (VER 0x000A0004) | 29 min 13 s | +0.388 / +0.010 ns | 0 | 6347424 B | 0x60DA9F (468 KB below 0x680000) | `e44f317b5531bf38ef9997cb72917fc747a7f8155edf63edecd93e40a53fb659` |
| `build_update/` (VER 0x000A0005) | 28 min 1 s | +0.467 / +0.011 ns | 0 | 6597024 B | 0x680000 + 0x64A99F (slot 9961472 B) | `17676d5dc6431f5dc1e39b1c93aa96a0f4870d839b34cc0af534d7d7f81e6c7a` |

`sha256.txt` next to each image also has the `.bit`. Packet decode: one sync word, IDCODE 04a62093,
WBSTAR 0, no IPROG in either; TIMER 00000000 (golden) / 40030000 (update); `--check golden` and
`--check update` PASS.

### v2 images (2026-11-30, commit c5f192d RTL, node 0; nothing written to flash)

| image | build | WNS / WHS | critical warnings | `.bin` size | ends at | sha256 (`top.bin`) |
|---|---|---|---|---|---|---|
| ku5p_pcie `build_golden/` (VER 0x00020002) | 11 min 45 s | +0.608 / +0.010 ns | 0 | 4946232 B | 0x4B7937 (296648 B below 0x500000) | `10d6445acd950fb88e5249a6dd7daeb3be4af995e4c997db78a08f10f07d7d79` |
| ku5p_10g `build_update/` (VER 0x000A0005) | 28 min 53 s | +0.446 / +0.011 ns | 0 | 6501880 B | 0x500000 + 0x6335F7 (slot 11534336 B) | `864ef701ff3361baf1503afa6e1397fa5ee38dcc0802eef2b829dd097c5e5034` |

`sha256.txt` next to each image also has the `.bit`. Packet decode: one sync word, IDCODE 04a62093,
WBSTAR 0, no IPROG in either; TIMER 00000000 (golden) / 40030000 (update); `--check golden` / `--check
update` PASS. write_cfgmem (`tools/mb_layout.tcl`) accepts the combined image: golden 0x000000-0x4B7937,
update sync word at 0x500050. `sim/run_mb_sim.sh` 5/5 PASS in ku5p_pcie and in ku5p_10g (model WBSTAR
00500000). The exchange (ku5p_exchange) gates its image against the 11534336-byte slot.

### Hardware plan (S1-S7: each needs review and the user's go; not done)
- **S1 rehearsal on the RK-XCKU5P-F** (same die, USB-C JTAG): required before S4 and for the blank-slot
  tests. On 2026-11-29 the board is not connected to oldgamer or zlab (lsusb: only the Platform Cable on
  the K7), and its flash part is not recorded here (the `squeeze` repo is not on the build VM). Either it
  gets connected first, or the user accepts S4 without a rehearsal.
- **S2**: heads-up to R3 / lab; a fresh full backup (`fpgaflash -b ku5p read`), verified against the file.
- **Gate before S4**: the flash prefix must equal v3/top.bin (6469612 bytes from 0) and nothing else
  bootable may be in the flash (`fpgaflash read`, `mbparse.py --scan`: one sync word, at 0x50).
- **v2 order: S4, then S3**, because the v3 image now in flash (to 0x62B7EB) overlaps the update slot
  (from 0x500000). No reboot or power-off between them.
- **S4**: `fpgaflash -b ku5p -s golden --golden write ku5p_pcie/build_golden/top.bin` (verified; the running
  image is unaffected, so a failed write is redone or the backup restored **before** any reboot or
  power-off). This is the only step that can brick the card. The golden is written once. Its erase
  stops at its last sector (0x4BFFFF), so the v3 data at 0x4C0000-0x62B7EB is left in place until S3
  rewrites from 0x500000 (0x4C0000-0x4FFFFF stays): it is never read, the golden ends first.
  Recovery since 2026-11-30: the KU5P has a JTAG cable (hw_server target serial 13620207920da2), so a
  failed S4 is recovered by loading an image over JTAG (`program.tcl`) and rewriting the flash with
  fpgaflash; before that, only a cable on J4 could.
- **S3**: `fpgaflash -b ku5p -s update write ku5p_10g/build_update/top.bin` (verified).
- **S5**: `reboot` -> VER 0x00020002 and `bootsts`; `reboot -s update` -> 0x000A0005; `reboot` -> golden.
  Pass: UPDT reaches VER 0x000A0005 and `bootsts` shows no watchdog timeout (WTO) for it. (TIMER_CFG
  0x30000: review's best reading is CFGMCLK/256 units, ~0.8-1.0 s, against a ~0.25 s load.)
- **S6, fallback** (update slot only): a 64 KB erase mid-image (CRC error) and a K7 image (wrong IDCODE)
  -> `reboot -s update` must land in the golden with BOOTSTS showing the fallback. A blank slot and a slot
  cut before its sync word are tested on the RK board only. Open: whether an IPROG to a slot with no sync
  word falls back (watchdog) or hangs until a power cycle; under golden-first a hang only follows an explicit
  UPDT and a power cycle recovers it, which is acceptable but must be written down from the result.
- **S7**: a real power-off (a host warm reboot / PERST# does not reconfigure the FPGA: the user or a remote
  switch). Pass: after the cold boot the card enumerates with the golden.
- **Proposal after S5, not part of S0**: write-protect the golden slot with the MT25Q BP[3:0]+TB bits,
  cleared by fpgaflash only with `--golden`. The design drives D02 (W#) high in user mode (STARTUPE3 DO),
  so SRWD cannot lock the register while it runs; check the board's W# wiring before doing it, and do not
  if there is any doubt that it can be undone.

**To confirm in UG570 before S3** (not checkable offline): the TIMER_CFG count unit (0x30000 is meant as
about 2x the update load time: 6.47 MB at 51 MHz x4 is ~0.25 s), and that fallback is on for US+ SPI with
this bitstream (it does not show in the packet stream). If the timer unit makes 0x30000 too short, the
update load always falls back to the golden: the safe direction, visible in BOOTSTS.
