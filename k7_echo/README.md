# k7_echo: echo-latency test (xc7k325t board)

SFP A echoes frames back with as little delay as the 10GBASE-R datapath allows, and timestamps
each one: from the first byte of the request coming in to the last byte of the reply going out.
Results are read over PCIe with `host/k7echo`. The requests come from the KU5P x8 card
(`ku5p_10g`, QSFP breakout lane 1), which also consumes the replies.

| port | cage | connected to | function |
|---|---|---|---|
| A | SFP A (GTX X0Y7) | KU5P lane 1 (10.20.0.2, 02:4B:55:00:02:01) | latency echo, MAC 02:4B:37:00:00:6E |
| B | SFP B (GTX X0Y6) | zlab CX3 port B (`ens6d1`, 10.10.0.2) | k7_link responder: 10.10.0.1, ARP, ping, UDP 7 |

Started as a copy of `k7_link` (PCS, PCIe, flash, port B unchanged). VERSION 0x00060002.

## Echo datapath (`rtl/lat_echo.v`)

No MAC and no store-and-forward. The echo works on the 64-bit XGMII between the RX and TX PCS:

1. **Aligner** (combinational): a start in lane 4 is realigned to lane 0.
2. **Lookahead** (one RX word): needed to decide, before the start word goes out, that the
   destination MAC is ours; to swap destination and source MAC; and to place the FCS. The FCS is
   recomputed on the fly over the outgoing bytes.
3. **Async FIFO** (16 words, Gray pointers) from the RX recovered clock to the TX clock.
4. **TX** starts a frame once `prefill` words are buffered (default 3; 2 lost 0.05-2 % of frames on hardware). Both PCS clocks are
   gated (32 of 33 edges of 161 MHz, the 66b/64b gearbox), at different moments. A reader that
   starts right behind the writer runs dry inside long frames: with prefill 1 the simulation
   underflows in about half the frames.

Request format: destination 02:4B:37:00:00:6E, any source, any EtherType (0x88B5 proposed), the
first 4 payload bytes a sequence number (logged), 64..9000 bytes. Other destinations are dropped
and counted. Reply: same frame with the MACs swapped and a new FCS.
**Raw mode** (`k7echo clear raw`) sends every frame back unchanged: no filter, no swap, original
FCS. It skips the lookahead, which saves one RX word (6.4 ns).
Back-to-back requests (a new /S/ in the same word as the previous /T/) are not supported:
leave at least one idle word between requests. One request in flight at a time is the intent.

## Measurement

Timestamps are counted in TXUSRCLK (322.27 MHz, 3.103 ns, ungated, phase-locked to the TX PCS
clock):

- RX: the /S/ leaving the RX PCS (a toggle through a 2-flop synchroniser)
- TX: the /S/ and the /T/ entering the TX PCS (synchronous)

`first` = TX /S/ minus RX /S/, `total` = TX /T/ minus RX /S/ (the /T/ follows right after the last
FCS byte). `k7echo` adds the lane offsets (0.8 ns a byte) and a fixed bias, both from
`sim/tb_echo.sv`, which compares the counts with the true times: true minus counted is
+14.45 ns (first) and +14.58 ns (total) on average. Per frame the spread is about 10 ns, from the
gated PCS clocks and the synchroniser. Since the K7 and KU5P clocks drift against each other,
the mean converges; the min and max include that spread.

These are XGMII-to-XGMII times inside the FPGA. Wire to wire adds the RX path (GTX, fabric gearbox,
eth_phy_10g RX) and the TX path (eth_phy_10g TX, gearbox, GTX). The KU5P round trip minus the
K7 total gives that path for both cards and the cable together (results below).

The hardware keeps min, max and sum of both, a 256-bin histogram of `first`, and the last 64
frames (seq, length, lanes, both times).

## Registers (BAR0)

| offset | name | |
|---|---|---|
| 0x200 | RX_STARTS | every /S/ seen on SFP A |
| 0x204 | DROPPED | not for our MAC (swap mode) |
| 0x208 | ECHOED | replies sent (live) |
| 0x20C | UNDERFLOW | TX FIFO ran dry inside a frame (the reply then ends with /E/) |
| 0x210 | CTRL | RW. [0] raw mode, [5:4] prefill-1 (reset 2), [8] window page; writing [31]=1 clears stats, histogram |
| 0x214 / 0x218 | FIRST / TOTAL | [15:0] min, [31:16] max (ticks) |
| 0x21C..0x228 | FIRST_SUM, TOTAL_SUM | 48-bit sums (lo, hi) |
| 0x22C | LINK | [0] SFP A up |
| 0x230 | STAT_COUNT | frames in min/max/sum/histogram |
| 0x234 | TICK_PS | 3103 |
| 0x238 | LOG_COUNT | log entries written (never cleared) |
| 0x23C | MAGIC | 0x4543484F "ECHO" |
| 0xC00..0xFFC, page 0 | HIST[i] | frames with first == i ticks (255: >= 255) |
| 0xC00..0xFFC, page 1 | LOG | entry n mod 64 at 0xC00 + 16 (n mod 64), layout in `lat_echo.v` |

Stats registers (0x214..0x230) are a snapshot taken every 51 us. Port B: as in `k7_link`, at 0x240.
BAR0 is 4 KB, so the histogram and the log share the free window 0xC00..0xFFF. The rest of
the map is as in `k7_link`.

## Build, simulate, load

    sh sim/run_sim.sh                                       # PASS, plus the bias constants
    vivado -mode batch -source upgrade_ip.tcl               # once per checkout
    vivado -mode batch -source build.tcl                    # build/top.bit, build/top.bin

Build 2026-11-29, Vivado 2024.2 on the agentic VM, `timed_build.sh k7_echo 2024.2 0 upgrade_ip build` (node 0):
24 min (upgrade_ip 30 s, build 24 min 5 s), WNS +0.183 ns, WHS +0.040 ns, 0 critical warnings, 13.2k LUTs,
15.5 BRAM tiles. This rebuild was not loaded onto hardware.

The VM has no gcc: run the simulation and build `k7echo` in Docker (`node:22-bookworm`,
`g++ -O2 -std=c++23 -static`), see `sim/run_sim.sh`. Copy the static binary to the card's PC.

Volatile load over JTAG (flash untouched), from the build VM, hw_server on oldgamer:

    ssh oldgamer 'echo 1 | sudo tee /sys/bus/pci/devices/0000:02:00.0/remove'
    vivado -mode batch -source program.tcl -tclargs 192.168.0.215:3121
    ssh oldgamer 'echo 1 | sudo tee /sys/bus/pci/rescan'
    ssh oldgamer sudo ~/k7_echo/k7echo

## Results (2026-11-29, 0x00060002, KU5P `ku5p_10g` 0x000A0003 as the source)

Requests from KU5P lane 1, one in flight, 1 us gap, 10,000 frames per line. KU5P times (R1's
measurement, XGMII between its MAC and PCS): A = first byte out to last byte back, B = first byte
out to first byte back. K7 times from `k7echo` (means). Path = A minus K7 total: both directions of
cable + GT + PCS on both cards, plus ~19 ns of KU5P RX synchroniser. All in ns.

| mode | prefill | bytes | KU5P A | KU5P B | K7 first in -> first out | K7 first in -> last out | path |
|---|---|---|---|---|---|---|---|
| swap | 3 (default) | 64 | 460.3 | 402.6 | 50.01 | 106.73 | 353.6 |
| swap | 3 | 1518 | 1614.7 | 398.6 | 46.13 | 1262.40 | 352.3 |
| swap | 3 | 9000 | 7606.4 | 399.9 | 46.40 | 7252.90 | 353.5 |
| raw | 3 | 64 | 452.2 | 394.5 | 40.49 | 98.67 | 353.5 |
| raw | 3 | 1518 | 1607.8 | 391.7 | 40.17 | 1256.66 | 351.1 |
| raw | 3 | 9000 | 7600.1 | 393.5 | 40.10 | 7246.32 | 353.8 |
| swap | 4 | 64 | 461.7 | 404.0 | 53.65 | 109.73 | 352.0 |
| swap | 4 | 1518 | 1622.0 | 405.9 | 52.68 | 1268.88 | 353.1 |
| swap | 4 | 9000 | 7612.9 | 406.4 | 52.98 | 7259.51 | 353.4 |
| raw | 4 | 64 | 460.8 | 403.1 | 51.05 | 107.18 | 353.6 |
| raw | 4 | 1518 | 1614.6 | 398.5 | 46.10 | 1262.38 | 352.2 |
| raw | 4 | 9000 | 7606.4 | 399.9 | 46.38 | 7252.88 | 353.5 |

- 120,000 frames: 0 lost, 0 bad FCS on the KU5P, 0 underflows on the K7.
- Cut-through: first in -> last out is the frame time plus a constant. At 64 B, 106.7 - 50.0 =
  56.7 ns, against 57.6 ns for 72 bytes (preamble + frame) on the wire.
- Each prefill word costs about 6 ns. Raw mode is 6-10 ns faster than swap (no lookahead word).
- The path outside the K7 echo is 352-354 ns for both directions and does not depend on size or
  mode: roughly 165-170 ns each way through cable, GTs and PCS of both cards.
- Spread (histogram, raw, prefill 4, 9000 B): first in -> first out 42.4-61.0 ns, 64 % in
  45.5-48.6 ns.

Earlier, on 0x00060000 (prefill 2), 0.05 % (64 B), 0.6 % (1518 B) and 2 % (9000 B) of the replies
underflowed and arrived with a bad FCS. The K7 and KU5P clocks are ~2 ppm apart, so the gated RX
and TX clock edges stay nearly lined up for long stretches. The FIFO pointer synchroniser then
jitters by a cycle, and that stacks with a gearbox skip. The simulation ran the clocks 37 ppm apart
and never hit this. The same build paired raw-mode frames with the previous frame's RX timestamp
(two synchronisers racing), which is fixed in 0x00060002.

Next steps for less latency: bypass the GTX TX/RX buffers, a shorter RX gearbox, and a
1-word prefill with a phase-aware start instead of a fixed count.

## GT RX lock recovery

`rtl/rx_lock_wd.v`, one per cage in `rtl/eth10g.v`, is the same as in k7_trader; see its README.
- eth_phy_10g's RX reset request (about every 2 ms without a good lock) and a 100 ms no-lock backstop each
  force the GT wizard's `data_valid` low for 150 us. The wizard's RX FSM then restarts that cage's RX:
  GTRXRESET and RX MMCM reset, never the shared QPLL.
- This covers what the wizard's own 100 us no-lock retry misses: a block lock toggling faster than 100 us,
  lock held with saturated bad blocks, and an RX PCS clock that stopped with lock frozen at 1.
- Escalation: after 0.75 s without a qualified lock (10 ms of block lock with heartbeats), however many
  firings came in between, `rx_wd_esc` pulses the wizard's `soft_reset_rx_in`.
  That restarts both cages' RX and clears the DFE AGC / LF hold, which per-cage restarts keep. It never
  touches TX or the QPLL. At most one per 10 s; the other cage's RX blips for about 40 us. A cage asks only
  while its hold may be set (`data_valid` 3 ms after its last RX restart), so an empty or dead cage
  escalates at most once per outage. The 0.75 s count only while the hold is armed, so a late first lock
  or a relock after a long outage does not escalate (PR #77 review).
- Registers (RO), each count saturating at 255:
  - 0x044 ETH_RXWD: [7:0] A, [15:8] B watchdog firings; [23:16] A, [31:24] B all full RX restarts by the
    wizard, including bring-up.
  - 0x048 ETH_RXESC: [7:0] A, [15:8] B escalations requested by that cage.
- `sim/run_rxwd.sh` runs `tb_rxwd` and `tb_rxwd_fsm`, both PASS. `tb_rxwd_fsm` uses the generated wizard RX
  FSM; without the generated IP it runs `sim/gen_gtx10g.tcl` first.
