# KU5P–K7 10G Echo Latency

2026-11-29

## Summary

A 10G frame sent from the KU5P card to the K7 card and echoed straight back takes about 400 ns from its first byte out to its first byte back. The K7's own forwarding is 40–53 ns of that. The remaining **~353 ns** is the link itself in both directions: transceivers, 10GBASE-R coding logic and cable. That is roughly **167 ns per direction**.

- The path latency is the same within 3 ns at every frame size (64, 1518, 9000 bytes) and in both K7 echo modes.
- Jitter is 2–3 clock cycles: every KU5P first-byte-back reading fell between 384 and 416 ns.
- The final run set lost no frames: 120,000 of 120,000 came back intact.
- The first runs lost up to 2 % of frames. That exposed two bugs in the K7 echo design, both fixed the same day.

## Setup

The link under test is KU5P QSFP28 breakout end 2 to K7 SFP+ cage A, one 10GBASE-R lane, both cards in oldgamer.

- **KU5P (xcku5p), ku5p_10g VER 0x000A0003:** the `lat_gen` generator feeds the port's 10G MAC (verilog-ethernet), then the open-source PCS and a GTY transceiver. It timestamps at the MAC-to-PCS interface (XGMII) in 6.4 ns cycles: t0 at its first byte out, t1 at the first byte back and t2 at the last byte back. That gives A = t2 − t0 and B = t1 − t0.
- **K7 (xc7k325t), k7_echo VER 0x00060002 (R3):** a cut-through echo at the XGMII, with no MAC and no store-and-forward. Swap mode returns the frame with source and destination MAC swapped and a new FCS; raw mode returns it unchanged. It times first byte in to first byte out and to last byte out, in 3.1 ns ticks.

![Signal path KU5P end 2 to K7 SFP A and the timestamp points](echo-latency-setup.png)

Everything between the two dashed lines is the "link path": transceivers, coding logic and cable, crossed once in each direction.

## Method

The KU5P keeps exactly one test frame in flight. It sends a frame, waits for the echo, waits a 1 µs gap, and sends the next.

- **Frame:** addressed to the K7 port A MAC (02:4B:37:00:00:6E) with EtherType 0x88B5. Bytes 14–17 carry a big-endian sequence number; the rest is a fixed byte pattern. Lengths include the FCS.
- **Reply check:** a reply counts only if it has a good FCS and the same EtherType, sequence number and length. Anything else ends the wait as "bad"; no reply within 1 ms counts as "lost".
- **Run matrix:** 10,000 frames per run at 64, 1518 and 9000 bytes. Each size ran with the K7 in swap and raw mode, and at two K7 prefill depths (3 and 4 words), for 12 runs in all.
- **K7 counters:** cleared before each run with `k7echo clear` (which also sets the mode) and read after it.

The link path is the KU5P's round trip minus the time the frame spends inside the K7:

    path = A(KU5P) − T(K7, first in → last out)

A runs from the KU5P's first byte out to its last byte back. Subtracting the K7's first-in to last-out time leaves the two link crossings, independent of frame length. Using B (first byte back) minus the K7's first-in to first-out time gives the same figure to within a few ns.

## Results

All 12 runs on the fixed K7 build (k7_echo 0x00060002) returned 10,000 of 10,000 frames, with no bad frames and no K7 underflows. Values are means in ns; A and B are KU5P measurements, the two K7 columns come from `k7echo`.

| K7 mode | K7 prefill | Size (B) | A: out → last back | B: out → first back | K7 first in → first out | K7 first in → last out | Link path, both ways |
| --- | --- | --- | --- | --- | --- | --- | --- |
| swap | 3 words | 64 | 460.3 | 402.6 | 50.0 | 106.7 | 353.6 |
| swap | 3 words | 1518 | 1614.7 | 398.6 | 46.1 | 1262.4 | 352.3 |
| swap | 3 words | 9000 | 7606.4 | 399.9 | 46.4 | 7252.9 | 353.5 |
| raw | 3 words | 64 | 452.2 | 394.5 | 40.5 | 98.7 | 353.5 |
| raw | 3 words | 1518 | 1607.8 | 391.7 | 40.2 | 1256.7 | 351.1 |
| raw | 3 words | 9000 | 7600.1 | 393.5 | 40.1 | 7246.3 | 353.8 |
| swap | 4 words | 64 | 461.7 | 404.0 | 53.7 | 109.7 | 352.0 |
| swap | 4 words | 1518 | 1622.0 | 405.9 | 52.7 | 1268.9 | 353.1 |
| swap | 4 words | 9000 | 7612.9 | 406.4 | 53.0 | 7259.5 | 353.4 |
| raw | 4 words | 64 | 460.8 | 403.1 | 51.1 | 107.2 | 353.6 |
| raw | 4 words | 1518 | 1614.6 | 398.5 | 46.1 | 1262.4 | 352.2 |
| raw | 4 words | 9000 | 7606.4 | 399.9 | 46.4 | 7252.9 | 353.5 |

The KU5P's own transmit time for one frame (start to terminate at its MAC interface) was 57.6 ns at 64 B, 1216.0 ns at 1518 B and 7206.4 ns at 9000 B. That matches the 10 Gb/s serialization time of the frame plus its 8-byte preamble, so A − B tracks frame length as expected.

## Analysis

The link costs about 167 ns per direction, and nothing in the test changes it.

- **Path:** 351.1–353.8 ns over all 12 runs. Taking off the ~19 ns the KU5P spends moving its receive timestamps across clock domains leaves about 334 ns, or ~167 ns each way. That covers transmit coding and transceiver on one card, the cable, and transceiver and receive coding on the other. This test cannot split it further.
- **Frame size:** no effect beyond 3 ns. Both cards forward cut-through at this level, so only the first word's path matters.
- **K7 forwarding:** 40.1–53.7 ns from first byte in to first byte out. Raw mode is 6–10 ns faster than swap at the same prefill, because swap recomputes the FCS on the way out.
- **K7 prefill:** each extra buffered word adds about 6 ns, one K7 clock word. The 3-word default had no underflows in 60,000 frames, so the 4-word option only adds latency.
- **Jitter:** the KU5P's first-byte-back readings spanned 384–416 ns over all runs, 2–3 cycles of its 6.4 ns clock. The K7's histogram of first in to first out (raw, 4 words, 9000 B) spans 42.4–61.0 ns, with 64 % in the two bins at 45.5 and 48.6 ns.

## Bugs found on the way

The first run set, on k7_echo 0x00060000, found two K7 bugs. R3 fixed both in 0x00060002.

| Bug | What the test showed | Cause (R3) | Fix |
| --- | --- | --- | --- |
| K7 transmit underflow | Lost frames matched the K7's underflow count one for one in all 6 runs: 0.05 % at 64 B, 0.6 % at 1518 B, 2 % at 9000 B. The KU5P counted each one as a bad frame. | The two cards' clocks are only ~2 ppm apart, so the K7's receive and transmit clock edges sat almost together for long stretches. Its pointer synchronizer then jittered by a cycle, and with a receive gearbox skip on top that drained the 2-word lead. Simulation used clocks 37 ppm apart and never hit it. | Default prefill raised from 2 to 3 words. |
| K7 raw-mode statistics | `k7echo` reported raw-mode first in → first out means of 391 ns to 5.1 µs and a maximum of 58.8 µs, while the KU5P's B stayed flat at ~391 ns. So the echo was fine and only the K7's measurement was wrong. | Two event toggles flipped on the same receive edge and crossed into the measurement clock through separate synchronizers. When one landed first, a frame was paired with the previous frame's timestamp. | The second toggle now flips one cycle later, as swap mode already did. |

Before the fixes, the path figure read ~357 ns; the clean runs settled it at ~353 ns.

## Limits and caveats

- **Resolution:** the KU5P timestamps in whole 6.4 ns cycles of its 156.25 MHz transmit clock. The K7 measures in 3.1 ns ticks. Frame starts that land in the upper half of a 64-bit word are not resolved below one word.
- **Clock-domain sync:** the KU5P's receive events cross into its transmit clock through a 3-stage synchronizer. That adds about 3 cycles (~19 ns) to A and B, with up to one cycle of jitter. The ~167 ns per direction above has it removed; the 353 ns path figure includes it.
- **Not separated:** the two directions are assumed equal. Coding logic, transceiver and cable are measured together, not individually. The cable length and its own delay were not measured.
- **Measurement point:** both cards timestamp at their MAC-to-PCS interface. The MAC's own FIFOs, and on the KU5P the PCIe path to the host, are outside the measurement.
- **One link, one load:** results are for one frame in flight on KU5P end 2 to K7 SFP A. Latency under load, or on the other breakout ends, was not tested.

## How to reproduce

Both designs are on main of the HW repo (commit f2403ef). All commands run on oldgamer.

| Card | Image | Where | Load |
| --- | --- | --- | --- |
| KU5P | ku5p_10g VER 0x000A0003 | `~/ku5p_10g/v3/top.bin` (in flash since 2026-11-29) | `fpgaflash -b ku5p write`, then `reboot` |
| K7 | k7_echo VER 0x00060002 | R3's build, `~/k7_echo/` | JTAG only; flash still holds k7_link 0x00050001, which a power cycle restores |

1. Clear the K7 and pick its mode: `sudo ~/k7_echo/k7echo clear` (swap), `clear raw`, or add `pf 3` for 4-word prefill.
2. Run the KU5P generator: `sudo ~/ku5p_10g/v3/qsfp10g lat -n 10000 -l 1518`. Options: `-g` gap in ns, `-t` timeout in µs.
3. Read the K7 side: `sudo ~/k7_echo/k7echo`, plus `hist` or `log 16` for detail.

In the repo: `ku5p_10g/rtl/lat_gen.v` is the generator, `ku5p_10g/sim/tb_lat.sv` its testbench (`run_sim.sh tb_lat`), and `ku5p_10g/README.md` the register map. The K7 side is `k7_echo/` with its own README.
