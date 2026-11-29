# strategy (HLS): design note

Status: design note, before implementation.

This is the k7_trader fair-value strategy core, in Vitis HLS 2024.2 C++ and free-running
(`ap_ctrl_none`).
- Part: **xc7k325t-ffg676-2**, the part k7_link's build.tcl uses.
- Clock: **6.2 ns**, the K7 core clock, a gated 161.13 MHz.
- Rules: `../../../ku5p_exchange/doc/architecture.md` "Strategy core: interface and exact rules".
- Golden model: `../../model` (`tr::Strategy`, verif), compared bit for bit.

## Interface

| port | dir | type | content |
|---|---|---|---|
| `in` | in | `hls::stream<ap_uint<400>>` | `[255:0]` msg, `[383:256]` tag `{rx_ts_cycles[63:0], peer_ip, peer_port, dgram_id}`, `[399:384]` flags (`[0]` MD, `[1]` first, `[2]` last, `[3]` gap, `[4]` epoch change, `[5]` snapshot, `[15:8]` epoch) |
| `prm` | in | `hls::stream<ap_uint<64>>` | parameter write `{value[31:0], sym[15:0], id[7:0]}`, one beat per BAR0 write (**see the proposal below**) |
| `orders` | out | `hls::stream<ap_uint<288>>` | `[255:0]` IOC `'O'` message, `[287:256]` aux = t2t start (low 32 bits of the triggering input's `rx_ts_cycles`, 0 for a parameter write) |
| `log` | out | `hls::stream<ap_uint<512>>` | 64-byte record with kind, code, byte 11 and words set. `ts`, `component`, `log_seq` and `dgram_id` are 0, for the shell to fill |
| `now_ns` | in (ap_none) | 64 | trader clock in ns, sampled once per event |

**Proposal: parameter writes as a stream, not a pulse.** The core is not II=1 for every event (a
global write evaluates 4 symbols). A one-cycle `param_wr` pulse sampled by `ap_none` could
therefore be missed while the core is busy. A 1-deep stream (`prm`) is the same 6 wires plus a
valid/ready pair, and the shell turns each BAR0 write into one beat. The read-only register file
stays in the shell for BAR0 reads.
- The core keeps its own, clamped copy of each value. That copy is what the model uses: `clip`
  clamped to 2^20-1, `max_pos` to 2^31-1, the timed-out latch.
- If `prm` and `in` both have data, the parameter goes first. The two sources have no defined
  order in hardware anyway.

## State (all registers / LUTRAM; the K7 has no URAM and the state is tiny)

| per symbol (×4) | bits |
|---|---|
| params: fv 32, edge 32, clip 20, max_pos 31, enable 1 | 116 |
| last top: flags 2, bid px/qty, ask px/qty (4 × 32), known 1 | 131 |
| position (int64), timed-out latch | 65 |
| outstanding: active, token 32, side 1, fv 32, filled 32, sent_ns 64 | 162 |
| late (last timed-out order): active, token, side, fv, filled | 98 |

Global state:
- `kill`, `user` 16, `rate` 32, and `ack_ns` = ack_timeout_us × 1000 (computed at the write, so
  the per-event check is a subtract and compare);
- the rate window index, the count within the window, and `next_token` 32.

That is about 2.3k FF in total. The realised edge per side is not in the core interface, so v0
leaves it out; it can come back as ap_none outputs if R3's shell wants the registers.

## Processing (one event per call)

1. **Timeouts:** 4 parallel `now - sent > ack_ns` checks (skipped if ack_ns = 0). In symbol order,
   each hit logs 0x30/3, moves the order to `late`, and sets the latch.
2. **Event:**
   - parameter: clamp, store, log 0x20/1, then evaluate (one symbol, or 0..3);
   - MD: gap/epoch → all tops unknown + 0x20/2; a `'Q'` for a symbol below NSYM → store the top and
     evaluate;
   - OE: match by (symbol, token) against `late`, then the outstanding order. `'E'` moves the
     position (0x20/3) and a final response ends the order (0x20/4); otherwise 0x30/1 or 0x30/4.
3. **Evaluate:** the checks run in parallel, and a priority encoder picks the first failing one:
   top unknown, kill, disabled, outstanding, edge, position (`q ≤ 0`), rate, fired.
   - Edge uses 34-bit signed `fv ± edge`, buy first.
   - `q = min(touch, clip, max_pos ∓ pos)` in 65-bit signed.
   - Rate: `w = floor(now / 1e6)`, computed from `now_ns` at event start by an exact reciprocal
     multiply (`(now >> 6) × ceil(2^72 / 15625) >> 72`, 58×59 bits, about 12 DSP48, 3-4 pipeline
     stages). It runs in parallel with decode, so it adds no latency to the `'Q'` path. A
     **simpler option** for the shell: pass `now_ms` = floor(now_ns / 1e6) next to `now_ns`. An RTL
     counter makes that trivially and bit-exactly, and saves the DSPs.
   - Fired: one 0x10/1 record and the order beat. Every other outcome writes one 0x10 record.

## Expected latency and throughput

- **`'Q'` in → order out: about 6-8 cycles** (≈ 37-50 ns at 6.2 ns). That covers the stream read,
  decode, the timeout compares, the edge/min/room logic over 2 stages, rate, and the order write.
  It is single digit.
- **Throughput: about 6-8 cycles per message in v0** (one event at a time). Inputs arrive at most
  one 32-byte message per **4 beats** (64-bit AXIS), so 4 cycles per message is the line-rate
  bound. Strict II = 1 is not needed.
  - Most MD messages are L3 `'A'`/`'E'`/`'X'`, which the core just ignores. That path is about 3
    cycles, so the shell's input FIFO keeps up, and v0 is fine for a 1-`'Q'` datagram.
  - If cosim shows the Q path above 4 cycles per message, v1 pipelines the event path to II = 4.
    Only the per-symbol state feeds back across events.
- A global parameter write takes about 4 × 2 cycles more (4 evaluations, each with a log record).

## Resources (estimate, xc7k325t: 203k LUT, 407k FF, 445 BRAM36, 840 DSP)

- LUT 3-5k, FF 3k, BRAM 0, DSP about 12 (the rate divider; 0 with `now_ms`).
- The timing risk at 6.2 ns is the edge/min/room chain (34-bit compares, 65-bit adds). It gets
  split over 2 stages.

## Verification plan (same pattern as match_engine)

- The TB drives a random stream:
  - `'Q'`s, both sequenced and snapshot, and L3 noise;
  - gaps and epochs;
  - parameter writes, including bad ids/symbols and the clamp edges;
  - exchange responses to the core's own orders: A/E/C/J with random delays, timeouts, late
    responses and unmatched responses.
- Each event goes to the DUT and to `tr::Strategy` (copies off), with ts/component zeroed in the
  model's records. Orders + aux and log words are compared bit for bit.
- Mutation checks and a `run.sh regress` (seeds + co-sim), and the TB reports the cycles from `'Q'`
  to order in co-sim.
