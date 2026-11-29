# Trading sim protocol (v1)

Canonical spec for `ku5p_exchange`, `k7_trader` and `order_client`. The C++ definitions are in
`ku5p_exchange/include/trading_proto.h`. `k7_trader/include/` and `order_client/include/` hold
byte-identical copies (folders stay self-contained); each README records the sha256 of its copy,
and a PR that changes one copy must change all three.

## Conventions
- Transport: UDP/IPv4 over 10GBASE-R, no IP fragmentation, MTU 1500. Checksum 0 on transmit.
- **Little-endian** for all multi-byte fields.
- Every datagram is a **16-byte header** followed by `count` **32-byte messages** (max 40 per
  datagram). Fixed sizes keep the FPGA parsers to "4 beats of 64 bits per message".
- Prices are `u32` ticks (tick size is a display convention, default 0.01). Quantities are `u32`.
  `qty = 0` is invalid. Symbols are `u16` ids `0..NSYM-1` (v1: `NSYM = 4`).
- Reserved bytes are sent as 0 and ignored on receive.
- Timestamps are `u64` nanoseconds since the sending FPGA's last reset or `CLEAR` (from its own
  counter; the two FPGAs are not synchronised). `order_client` and `exsim` use `CLOCK_REALTIME` ns.
- IPv4 addresses in log records and registers are the numeric value stored little-endian
  (10.30.0.1 = `0x0A1E0001`).

## Network map (lab, see HW/ku5p_10g/README.md)

| link | exchange side | peer | carries |
|---|---|---|---|
| KU5P lane 1 ↔ K7 SFP A | 10.20.0.2 | k7_trader 10.20.0.1 | market data → bot, bot orders ↔ exchange |
| KU5P lane 2 ↔ zlab `ens6` | 10.30.0.1 | order_client 10.30.0.2 | client orders ↔ exchange, market data copy |
| K7 SFP B ↔ zlab `ens6d1` | — | 10.10.0.1 (bot) / 10.10.0.2 (zlab) | bot monitoring copy (optional, v2) |

UDP ports: **9000** order entry (exchange listens; responses go back to the request's source IP and
port), **9100** market data (exchange sends to each configured destination, same sequence numbers on
every copy). ARP/ping/UDP-echo port 7 keep working on all ports as in ku5p_10g / k7_link.

## Datagram header (16 bytes)

| off | size | field | notes |
|---|---|---|---|
| 0 | 2 | magic | `0x454F` "OE" for order entry (both directions), `0x444D` "MD" for market data |
| 2 | 1 | count | number of 32-byte messages that follow (0 = heartbeat) |
| 3 | 1 | version | 1 |
| 4 | 4 | seq | OE client→exchange: client's own counter (echoed in no response; for logs). OE exchange→client: per-session response counter. MD: sequence number of the first message (messages are numbered consecutively, the first message after reset is 1) |
| 8 | 8 | ts | sender timestamp (ns) when the datagram was built |

An MD datagram with `count = 0` is a heartbeat, sent after 1 ms without market data; its `seq` is
the next sequence number to be used. A gap in MD `seq` means lost data; v1 has no retransmission.

## Order entry: client → exchange

### `'O'` Enter order
| off | size | field |
|---|---|---|
| 0 | 1 | type `'O'` (0x4F) |
| 1 | 1 | side `'B'` / `'S'` |
| 2 | 1 | tif: 0 = DAY (rest the remainder), 1 = IOC (cancel the remainder) |
| 3 | 1 | reserved |
| 4 | 2 | symbol |
| 6 | 2 | user id (1..99 people / client tools, 100..109 bots) |
| 8 | 4 | token (client's id for this order, echoed in every response) |
| 12 | 4 | limit price |
| 16 | 4 | qty |
| 20 | 12 | reserved |

### `'X'` Cancel order
| off | size | field |
|---|---|---|
| 0 | 1 | type `'X'` (0x58) |
| 1 | 3 | reserved |
| 4 | 2 | symbol |
| 6 | 2 | user id (must own the order) |
| 8 | 4 | token (echoed) |
| 12 | 4 | reserved |
| 16 | 4 | order ref (from the `'A'` response) |
| 20 | 12 | reserved |

## Order entry: exchange → client

Every `'O'` gets exactly one `'A'` or `'J'`, then zero or more `'E'`, and for IOC or cancel a final
`'C'`. Every `'X'` gets a `'C'` or a `'J'`. Responses keep the order of processing.

### `'A'` Accepted
| off | size | field |
|---|---|---|
| 0 | 1 | `'A'` |
| 1 | 1 | side |
| 2 | 1 | tif |
| 3 | 1 | reserved |
| 4 | 2 | symbol |
| 6 | 2 | user |
| 8 | 4 | token |
| 12 | 4 | price |
| 16 | 4 | qty (as entered) |
| 20 | 4 | order ref (exchange-wide unique, also used in market data) |
| 24 | 8 | ts: exchange timestamp when the order was accepted |

### `'E'` Executed (one per fill of this user's order)
| off | size | field |
|---|---|---|
| 0 | 1 | `'E'` |
| 1 | 1 | side of this user's order |
| 2 | 1 | liquidity: `'A'` added (was resting), `'R'` removed (was aggressor) |
| 3 | 1 | reserved |
| 4 | 2 | symbol |
| 6 | 2 | user |
| 8 | 4 | token |
| 12 | 4 | exec price (always the resting order's price) |
| 16 | 4 | exec qty |
| 20 | 4 | order ref |
| 24 | 4 | match id (exchange-wide, same in the MD `'E'`) |
| 28 | 4 | leaves qty (still open after this fill) |

### `'C'` Canceled
| off | size | field |
|---|---|---|
| 0 | 1 | `'C'` |
| 1 | 1 | reason: `'U'` user cancel, `'I'` IOC remainder, `'K'` killed by operator (CLEAR) |
| 2 | 2 | reserved |
| 4 | 2 | symbol |
| 6 | 2 | user |
| 8 | 4 | token |
| 12 | 4 | reserved |
| 16 | 4 | canceled qty |
| 20 | 4 | order ref |
| 24 | 8 | ts |

### `'J'` Rejected
| off | size | field |
|---|---|---|
| 0 | 1 | `'J'` |
| 1 | 1 | reason: `'S'` bad symbol, `'P'` price outside the symbol's band, `'Q'` qty 0, `'D'` bad side/tif, `'F'` book full, `'R'` unknown order ref, `'W'` not the owner, `'H'` symbol halted, `'T'` unknown message type |
| 2 | 1 | type of the rejected message (`'O'` / `'X'` / other) |
| 3 | 1 | reserved |
| 4 | 2 | symbol (as received) |
| 6 | 2 | user (as received) |
| 8 | 4 | token (as received) |
| 12 | 12 | reserved |
| 24 | 8 | ts |

## Market data: exchange → feed (port 9100)

Every book change produces L3 messages (`'A'`/`'E'`/`'X'`), followed by one `'Q'` for each symbol
whose top of book changed, in the same datagram where possible. Consumers that only need the top
of book (k7_trader v1) can ignore everything except `'Q'`.

### `'A'` Add order (an order now rests in the book)
| off | size | field |
|---|---|---|
| 0 | 1 | `'A'` |
| 1 | 1 | side |
| 2 | 2 | reserved |
| 4 | 2 | symbol |
| 6 | 2 | reserved (the user id is not published) |
| 8 | 4 | order ref |
| 12 | 4 | price |
| 16 | 4 | qty resting |
| 20 | 4 | reserved |
| 24 | 8 | ts |

### `'E'` Order executed (a resting order was hit)
| off | size | field |
|---|---|---|
| 0 | 1 | `'E'` |
| 1 | 1 | side of the resting order |
| 2 | 2 | reserved |
| 4 | 2 | symbol |
| 6 | 2 | reserved |
| 8 | 4 | order ref (resting) |
| 12 | 4 | exec price |
| 16 | 4 | exec qty |
| 20 | 4 | match id |
| 24 | 8 | ts |

### `'X'` Order reduced or deleted
| off | size | field |
|---|---|---|
| 0 | 1 | `'X'` |
| 1 | 1 | side |
| 2 | 2 | reserved |
| 4 | 2 | symbol |
| 6 | 2 | reserved |
| 8 | 4 | order ref |
| 12 | 4 | canceled qty |
| 16 | 4 | remaining qty (0 = order removed from the book) |
| 20 | 4 | reserved |
| 24 | 8 | ts |

(A fill that empties a resting order is only an `'E'`; consumers remove the order when the
cumulative executed qty reaches its qty. `'X'` is for cancels.)

### `'Q'` Top of book
| off | size | field |
|---|---|---|
| 0 | 1 | `'Q'` |
| 1 | 1 | flags: bit 0 bid valid, bit 1 ask valid |
| 2 | 2 | reserved |
| 4 | 2 | symbol |
| 6 | 2 | reserved |
| 8 | 4 | best bid price |
| 12 | 4 | total qty at best bid |
| 16 | 4 | best ask price |
| 20 | 4 | total qty at best ask |
| 24 | 8 | ts |

## Matching rules (exchange)
- One book per symbol, **price-time priority**. A buy matches asks priced ≤ its limit, best price
  first, oldest first within a price; a sell matches bids ≥ its limit. Every fill is at the resting
  order's price.
- Each symbol has a price band `[base, base + 4095]` ticks (set over PCIe). Orders outside the band
  are rejected `'P'`. Book capacity: at least 16384 resting orders in total; when full, `'F'`.
- Self-matching is allowed (it's a sim). No market orders in v1 (send IOC at an extreme price).
- A halted symbol (PCIe) rejects new orders with `'H'` but still accepts cancels.
- `CLEAR` (PCIe) cancels every resting order (reason `'K'`, MD `'X'`), resets the MD sequence to 1
  and the order ref / match id counters to 1.

## Logging (every component, everything)

Every component logs **every message it sends or receives and every internal decision**, in one
common record format, so a whole run can be merged by timestamp and replayed. On the FPGAs the log
goes to the host over PCIe; `order_client` writes the same records to a file.

### Log record (64 bytes)

| off | size | field |
|---|---|---|
| 0 | 8 | ts (ns, the component's protocol clock) |
| 8 | 1 | component: 1 exchange (ku5p_exchange), 2 trader (k7_trader), 3 client (order_client) |
| 9 | 1 | kind: 0x01 OE in, 0x02 OE out, 0x03 MD out, 0x04 MD in, 0x05 datagram header (code 1 = in, 2 = out; the 16-byte header is in `msg[0..15]`, bytes 16..31 zero), 0x10 decision, 0x20 state change, 0x30 error / drop, 0x40 stats snapshot |
| 10 | 1 | port / lane (FPGA port number; client: 0) |
| 11 | 1 | reserved |
| 12 | 2 | event code (kind-specific, table in each component's README; 0 for message copies) |
| 14 | 2 | reserved |
| 16 | 4 | log sequence number (per component, starts at 1; gaps = dropped records) |
| 20 | 4 | peer IPv4 address (message copies), else event word |
| 24 | 2 | peer UDP port (message copies), else event word |
| 26 | 2 | reserved |
| 28 | 4 | aux: latency in clock cycles where meaningful (e.g. OE in → first response out, MD in → order out), else event word |
| 32 | 32 | the **full** 32-byte protocol message (message copies), or event-specific words |

Required coverage, all enabled by default:
- **exchange**: every OE message in and out, every MD message out, every datagram header in/out
  (kind 0x05), every reject reason, book-full / band / halt state changes, `CLEAR`, link up/down,
  MAC/UDP drops (bad magic, bad length, unknown port), and a stats snapshot (kind 0x40) every 100 ms
  (orders, fills, cancels, rejects, resting count, MD seq, per-port rx/tx frames).
- **trader**: every MD message in (including heartbeats and seq gaps as kind 0x30), every OE message
  out and in, every strategy evaluation that fires or is suppressed and why (kind 0x10: fired,
  edge not met, position limit, rate limit, order outstanding, kill switch, disabled), position /
  fair-value / parameter changes (0x20), tick-to-trade latency per order in `aux`, and a 100 ms stats
  snapshot.
- **client**: every OE message sent and received, every MD message received (when listening),
  flow-mode schedule events, timeouts and socket errors.

### Transport to the host (FPGAs)

- **v1 (PIO)**: records go into an on-chip FIFO (≥ 4096 records = 256 KB, URAM/BRAM) that the host
  reads through BAR0 (`LOG_COUNT`, then `LOG_DATA` 16 × 32-bit reads per record). Full FIFO: the
  record is dropped and `LOG_DROPS` counts it; the log sequence gap shows where.
- **v2 (DMA)**: bus-master DMA of records into a host ring buffer in hugepages (same mechanism as
  k7_cap capture / ku5p_ddr DMA). The host writes ring base and size; the FPGA writes records and
  a head pointer to host memory; the host advances the tail in BAR0. v2 is needed before the flow
  mode runs at full rate with full logging.
- `LOG_CTRL` has one enable bit per kind (all on after reset) and a `LOG_CLEAR` bit.

### Host side

- `exlog` (ku5p_exchange/host) and `trlog` (k7_trader/host) drain the FPGA log on oldgamer to a
  binary file (raw 64-byte records) and/or stdout (decoded, one line per record).
- `order_client` writes its own records to `--log <file>` (default `oec-<date>.log` in the current
  dir) and has `oec log-dump <files...>` to decode and **merge several logs by timestamp** (per
  component clock; merging across components is approximate since the clocks are not synchronised,
  with an optional per-file offset).

## Change rules
Any change bumps `version` in the header and the design VERSION register, and updates all three
copies of `trading_proto.h` and this file in the same PR.
