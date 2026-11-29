# match_engine (HLS): design note

Status: design note for review. No code yet.

This is the ku5p_exchange matching engine. It is a Vitis HLS 2024.2 C++ core, free-running
(`ap_ctrl_none`), and targets xcku5p-ffvb676-1-e (the part ku5p_10g builds for) at
156.25 MHz (6.4 ns). Protocol: `../../doc/protocol.md`. Golden model:
`../../model` (verif, branch tx-model).

## Interface

All ports are `hls::stream` (AXI-Stream in the exported IP) plus one scalar.

| port | dir | width | content |
|---|---|---|---|
| `in` | in | 256 + 128 | 32-byte message + tag `{src[1:0], lane[3:0], peer_ip[31:0], peer_port[15:0], rx_ts[63:0]}`. `src` = OE (0) or CTRL (1, from the PCIe register block) |
| `oe_out` | out | 256 + 64 + 1 | response message + destination `{lane, peer_ip, peer_port}` + `last` (last response of this input message) |
| `md_out` | out | 256 + 1 | MD message + `last` (end of event, so the back end can flush the datagram) |
| `log_out` | out | 512 | 64-byte log record, with `log_seq` left 0 (the logger numbers records, because it merges several sources) |
| `now_ns` | in (ap_none) | 64 | the exchange ns clock, used to stamp `ts` fields |

CTRL messages use the same 32-byte container, with type bytes that are not protocol message types:
- `'K'` CLEAR
- `'B'` set band base (symbol, base)
- `'H'` halt/unhalt (symbol, flag)

Because CTRL messages share the input stream, they are ordered against orders. A band base change
is applied only while both of that symbol's books are empty. Otherwise it is refused, and a
state-change log record says so. Changing the base under resting orders would re-index the level
array.

## Data structures

Books: 4 symbols × 2 sides = 8 book sides of 4096 levels each. A level is addressed by
`price - base` (12 bits).

| structure | contents | size | memory |
|---|---|---|---|
| level table | per level: `head[13:0]`, `tail[13:0]`, `total_qty[43:0]` = 72 bits | 8 × 4096 × 72 | **8 URAM** (one 4K×72 per book side, an exact fit) |
| level bitmap | 1 bit per level, "non-empty" | 8 × 64 words × 64 b, plus a 64-bit summary word per book side | 8 × 64×64 LUTRAM (or 1 BRAM36); summaries in FFs (512) |
| best | per book side: best level index, valid, qty at best | 8 × ~60 b | FFs |
| order table | per slot: `leaves[31:0]`, `user[15:0]`, `token[31:0]`, `gen[17:0]`, `poff[11:0]`, `side`, `sym[1:0]`, `valid`, session `{lane, peer_ip, peer_port}` (52 b) = 166 b | 16384 × 216 (3 URAM columns) | **12 URAM** |
| `next[]`, `prev[]` | per-slot FIFO links within a level (doubly linked, so a cancel unlinks in O(1)) | 2 × 16384 × 14 | 2 × 7 BRAM36 (kept apart from the order table, so neighbor updates are write-only) |
| free list | LIFO stack of free slots + high-water mark (slots are first handed out 0, 1, 2, ... after reset/CLEAR, so no init sweep is needed) | 16384 × 14 | 7 BRAM36 |

`total_qty` is 44 bits so it cannot overflow: 16384 orders × u32 fits. The MD `'Q'` reports it
saturated to u32 (**open point for the model**).

### Order ref (needs a protocol.md change)

`ref = {gen[17:0], slot[13:0]}`, where `gen` is a per-slot reuse counter. It starts at 1 after
reset/CLEAR, so the first refs are 0x4000, 0x4001, ...

A cancel then needs no lookup table: `slot = ref[13:0]`, and the ref is valid only if
`order[slot].valid && order[slot].gen == ref[31:14]`; otherwise the reject is `'R'`.

The ref stays unique until one slot has been reused 2^18 times.

The spec's "counter starting at 1" (sequential refs) would need a ref→slot map. A 64K-entry
direct-mapped table breaks when a long-lived order collides with a new one, and a CAM is too
big. Proposal: protocol.md says "order ref: unique, opaque" and the model copies the slot
allocation (LIFO free list + high-water mark + gen). Match id stays a plain counter from 1.

### Finding the next best level

When the best level empties:
1. Clear its bitmap bit, and clear the summary bit if the 64-bit word became 0.
2. Bid: priority-encode the highest set bit of the summary, then the highest set bit of that
   word. Ask: the same with the lowest set bit.

That takes 3 cycles, independent of the distance to the next level. When a level becomes
non-empty, `best = max/min(best, new)`, 0 cycles. An empty book side has an all-zero summary,
which gives `valid = 0`.

## Processing

One input message at a time, run to completion (the FSM does not overlap messages in v1).

Validation order, which **the model must match**:
- `'O'`: type `T` → symbol `S` → side/tif `D` → qty `Q` → band `P` → halted `H` → full `F`.
- `'X'`: symbol `S` → ref `R` → owner `W`.

A `'F'` reject is decided at arrival: every `'O'` takes a slot, including IOC orders. The slot
goes back to the free list at the end if nothing rests.

Output order within one input message (the TB compares each stream in order):
- OE: `A`, then per fill `E` (resting owner) then `E` (aggressor), then `C` (IOC remainder).
- MD: per fill `E`, then `A` if a remainder rests, then `Q` if the top changed. "Top changed"
  means that flags, price or qty at the best bid or ask differ from before the message.

CLEAR goes symbol 0..3, bids best→worst, then asks best→worst, oldest first within a level. Per
order it sends OE `C 'K'` and MD `X`, then one `Q` per symbol that had orders. Then it resets the
match id, the free list, the per-slot `gen` (a 16384-cycle sweep, about 105 µs) and the MD
sequence. (The MD sequence lives in the back end; the engine sends it a flag.)

`ts` fields come from `now_ns`. The TB masks them (and `rx_ts`) when it compares against the model.

### Expected cycles per message (latency ≈ issue interval in v1, URAM read latency 2)

| message | cycles | notes |
|---|---|---|
| reject (any) | ~4 | decode, check, emit `J` |
| passive add (no cross) | ~8 | slot alloc ‖ level read; write order, `next[tail]`, level, bitmap; emit `A`, MD `A`, MD `Q` |
| cancel | ~10, +3 if it empties the best level | order read, check, `prev`/`next` read, unlink, level update; emit `C`, MD `X`, MD `Q` |
| aggressive, k fills over L levels | ~8 + 4·k + 4·L | per fill: read the head order (prefetch via `next[]`), 2 OE + 1 MD outputs; per emptied level: level write + next-best search |

Examples: one full fill ≈ 16 cycles; 10 fills over 3 levels ≈ 60 cycles. A passive add rate of
~20 M msg/s means the engine is not line rate for a full 10G port of 32-byte messages
(~37 M msg/s). For this sim that is fine; the front end's input FIFO absorbs bursts. A later
step can bring fills to 2 cycles each (the OE stream, 2 responses per fill, is the bound) and
overlap the decode of the next message.

### Log stream (proposal)

If the engine wrote a 64-byte record for every message copy (OE in, every OE out, every MD out),
a passive add would need 4 log beats and a fill 3. That would make the log stream the
bottleneck. Proposal: the RTL logger makes the message copies (kinds 0x01/0x02/0x03/0x05) by
tapping `in`, `oe_out` and `md_out`; the engine's `log_out` carries only the decisions and
state events (rejects with reason, band/halt/CLEAR, book full). Coverage stays as in
protocol.md. If the engine must emit everything itself, multiply the cycles above by about 1.5.

## Resource estimate (xcku5p: 64 URAM, 480 BRAM36, 217k LUT)

| | estimate |
|---|---|
| URAM | 20 (8 levels + 12 orders), 31 % |
| BRAM36 | ~25 (next/prev 14, free list 7, bitmaps + I/O FIFOs ~4), 5 % |
| LUT | 10-15k (FSM, 64-bit priority encoders, 256/512-bit output muxes), ~6 % |
| FF | ~10k |
| DSP | 0 |

The timing risk at 6.4 ns is the 44-bit qty compare/subtract chained with the priority encoders
and URAM read paths. I'll register between stages, and the HLS schedule absorbs that.

## Verification plan

- C-sim TB: randomized streams (configurable symbol, price and size distributions; a mix of
  passive, aggressive, IOC, cancel by live and stale refs, rejects, CLEAR, halt, band changes,
  and book-full pressure). Each input goes to the DUT and to the model, and the OE, MD and log
  outputs are compared message by message (ts masked). The TB fails on the first mismatch and
  dumps context.
- Until verif's model lands, the model call is a stub, and the TB checks only invariants (one
  `A`/`J` per `O`, fill qty conservation, book never crossed).
- Co-sim: the same TB with a shorter stream (~10k messages). C-sim: millions.
