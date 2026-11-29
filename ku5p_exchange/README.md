# ku5p_exchange

Exchange on the KU5P card: order ingestion, order books, matching engine, market data publisher, event log over PCIe. Part of the trading sim; see `ku5p_exchange/doc/architecture.md` and `ku5p_exchange/doc/protocol.md`.

Status: phase 2. `model/` holds the C++ reference model (MatchEngine, unit tests, randomized invariant checker) and `exsim`, the UDP software exchange; see `model/README.md`. No FPGA design yet.

`include/trading_proto.h` is the canonical protocol header (copies in `k7_trader/include` and `order_client/include`) (sha256 prefix `17bc4acf34d6d9b4`); change all three copies together.

## Log event codes (authoritative)

Every engine record has component 1, `port` = the input's lane, the call's `ts`, and the input
message (OE message or CTRL container) in `msg`, except where noted. The 0x20 and 0x30 engine
events are the HLS core's table (`hls/match_engine`), field for field.

Message copies (0x01 OE in, 0x02 OE out, 0x03 MD out) have code 0, peer = the session's (IPv4, UDP
port), and the message in `msg`. 0x05 headers: code 1 in, 2 out, with the header in `msg[0..15]`.
On the FPGA the RTL logger makes the copies and the 0x10 decisions are not emitted. Set
`log_opts = {false, false}` to get the same set from the C++ model (`model/`).

| kind | code | name | peer_ip | peer_port | aux | msg |
|---|---|---|---|---|---|---|
| 0x20 | 1 | CLEAR done | 1 (next match id) | 0 | orders canceled | input |
| 0x20 | 2 | band base set | base | symbol | 0 | input |
| 0x20 | 3 | halt changed | 1 halted / 0 resumed | symbol | 0 | input |
| 0x20 | 4 | book full (first `'F'` since a slot was last free) | 0 | symbol | capacity | input |
| 0x30 | 1 | band change ignored (orders resting, symbol ≥ NSYM, or band past 2^32-1) | base | symbol | 0 | input |
| 0x30 | 2 | unknown CTRL type, or halt for symbol ≥ NSYM | type | symbol | 0 | input |
| 0x30 | 0x0110..0x0114 | transport: bad magic / version / length / count, unknown port | peer | peer port | the bad value | first 32 bytes of the datagram |
| 0x30 | 0x0115 | session table full | peer | peer port | sessions | first 32 bytes |
| 0x30 | 0x0116 | engine input FIFO full (RTL) | peer | peer port | - | - |
| 0x30 | 0x0117 | socket error (exsim) | peer | peer port | errno | the header |
| 0x10 | 1 | reject | 0 | 0 | reason char | input |
| 0x10 | 2 | accept | order ref | 0 | slot | input |
| 0x10 | 3 | match | aggressor ref | 0 | match id | the MD `'E'` |
| 0x10 | 4 | rest | order ref | 0 | slot | the MD `'A'` |
| 0x10 | 5 | IOC remainder canceled | order ref | 0 | canceled qty | input |
| 0x10 | 6 | user cancel | order ref | 0 | canceled qty | input |
| 0x40 | 1 | stats snapshot, every 100 ms | rx messages | sessions | drops | see below |

Transport codes are 0x0110..0x0117: on the FPGA they come from the RTL front end, which owns codes
0x0100 and up (protocol.md "Event code ranges"), so they can't collide with the engine's 0x30 codes.

### Stats record (kind 0x40, code 1)

| field | value |
|---|---|
| `peer_ip` | OE messages received |
| `peer_port` | sessions in the table |
| `aux` | datagrams dropped (all 0x30 transport drops) |
| `msg` words 0..7 (u32) | orders accepted, fills, cancels (user + IOC + CLEAR), rejects, live orders, next MD seq, rx datagrams, tx datagrams |

Counters are since reset/start and not cleared by `CLEAR`, except `live` and the MD seq. On the FPGA,
rx/tx datagrams are summed over the lanes; per-lane counts are in the BAR0 counters.

## BAR0 trading registers (0xE00–0xFFC)

The pre-existing ku5p_pcie / ku5p_10g map below 0xE00 (VERSION, FEAT, SPI flash, REBOOT, per-port
registers) is unchanged; ku5p_10g's latency generator (0xE00–0xE7C) is not part of this design.
All registers are 32-bit. Writes to RW/WO registers in this range are logged as kind 0x20 code
0x0100 (protocol.md); writes to RO or reserved registers are ignored and not logged.

| offset | name | access | meaning |
|---|---|---|---|
| 0xE00 | `LOG_COUNT` | RO | protocol.md "Log registers" |
| 0xE04 | `LOG_DATA` | RO | 32-bit reads only |
| 0xE08 | `LOG_DROPS` | RO | |
| 0xE0C | `LOG_CTRL` | RW | |
| 0xE10 | `CLEAR` | WO | write 0x434C5221 ("CLR!") to run CLEAR; other values are ignored (and logged); reads 0; CLEAR is done when `EPOCH` has incremented |
| 0xE14 | `SNAP_MS` | RW | MD snapshot period in ms, 1..1000 (larger values are clamped to 1000), reset 1; 0 = snapshots off (bring-up only; receivers then rely on sequenced `'Q'`s) |
| 0xE28 | `MAGIC` | RO | 0x45584348 "EXCH" |
| 0xE34 | `LOG_SEQ` | RO | last log sequence number assigned |
| 0xE38 | `EPOCH` | RO | current epoch |
| 0xE40 + 0x10·s | `BAND_BASE[s]` | RW | price band base of symbol s (0..3), reset 10000; applied only while the symbol's books are empty and `base + 4095 ≤ 2^32-1`; **reads return the applied value**, so a refused write is visible as no change |
| 0xE44 + 0x10·s | `HALT[s]` | RW | write: any nonzero 32-bit value = halt, 0 = resume; reads 1 / 0 (the applied state) |
| 0xE80 + 0x10·l | `MD_DST_IP[l]` | RW | MD destination for lane l (0..3), IPv4 numeric |
| 0xE84 + 0x10·l | `MD_DST_MAC_LO[l]` | RW | MAC[31:0], i.e. the last four bytes (02:4B:37:00:00:6E → 0x3700006E), same convention as ku5p_10g's port MAC registers |
| 0xE88 + 0x10·l | `MD_DST_MAC_HI[l]` | RW | [15:0] MAC[47:32], the first two bytes (→ 0x024B); [31] enable |
| 0xE8C + 0x10·l | `MD_DST_PORT[l]` | RW | UDP port, reset 9100 |
| 0xE18–0xE24, 0xE2C–0xE30, 0xE3C, 0xEC0–0xEFC, 0xF28–0xF3C, 0xF80+36–0xFFC | reserved | RO 0 | writes ignored and not logged |
| 0xF00 | `CNT_OE_IN` | RO | OE messages accepted into the engine |
| 0xF04 | `CNT_ACCEPTED` | RO | `'A'` sent |
| 0xF08 | `CNT_REJECTED` | RO | `'J'` sent |
| 0xF0C | `CNT_FILLS` | RO | fills (match ids issued) |
| 0xF10 | `CNT_CANCELED` | RO | `'C'` sent (all reasons) |
| 0xF14 | `RESTING` | RO | orders resting now |
| 0xF18 | `MD_SEQ` | RO | next MD sequence number |
| 0xF1C | `CNT_MD_OUT` | RO | MD messages sent (sequenced, one copy counted) |
| 0xF20 | `CNT_IN_DROPS` | RO | datagrams dropped: input FIFO full |
| 0xF24 | `SESSIONS` | RO | session table entries in use |
| 0xF40 + 0x10·l | `LANE_RX[l]` | RO | frames received on lane l |
| 0xF44 + 0x10·l | `LANE_TX[l]` | RO | frames sent on lane l |
| 0xF48 + 0x10·l | `LANE_DROP[l]` | RO | datagrams dropped by validation on lane l |
| 0xF4C + 0x10·l | `LANE_FCS[l]` | RO | frames with a bad FCS on lane l |
| 0xF80 + 4·i | `CNT_REJ[i]` | RO | `'J'` per reason, i = 0..8 for S, P, Q, D, F, R, W, H, T |

All counters are 32-bit, wrap, reset at power-up / reset (not by `CLEAR`, except `RESTING`, `MD_SEQ` and `SESSIONS`, which follow the state).

Reset MD destinations, port 9100: lane 1 → 10.20.0.1 / 02:4B:37:00:00:6E (K7 SFP A, k7_link), lane 2 →
10.30.0.2 / 24:8A:07:6E:19:B0 (zlab ens6), both enabled; lanes 0 and 3 disabled. A destination with an
all-zero MAC is never sent to, even if enabled. `exsim` accepts the same writes on stdin (`w <offset> <value>`) and logs them
the same way.
