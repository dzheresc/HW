# Trading sim: architecture and plan

Three new projects, each a self-contained folder in HW (protocol: `doc/protocol.md`):

| folder | runs on | what |
|---|---|---|
| `ku5p_exchange` | KU5P card in oldgamer | order ingestion, order books, matching engine, market data publisher, event log over PCIe |
| `k7_trader` | K7 card in oldgamer | fair-value arbitrage market taker, event log over PCIe |
| `order_client` | zlab (Linux C++) | `oec` CLI: single orders, CSV batches, flow mode (liquidity), log decode and merge |

```
 zlab (order_client)            KU5P (ku5p_exchange)                 K7 (k7_trader)
 ens6 10.30.0.2  <-- lane 2 -->  10.30.0.1   OE :9000 / MD :9100
                                10.20.0.2   <-- lane 1 / SFP A -->  10.20.0.1
                                  MD :9100 ----------------------->  feed handler -> strategy
                                  OE :9000 <-----------------------  order gen (IOC)
 oldgamer PCIe: exlog / exctl (KU5P BAR0)          trlog / trctl (K7 BAR0)
```

## Common FPGA structure (both cards)

- **RTL (Verilog, from ku5p_10g / k7_link):** GT + 10GBASE-R PCS + verilog-ethernet 10G MAC,
  64-bit AXIS at 156.25 MHz; ARP / ping / UDP echo kept; a small **UDP/IP front end** that checks
  magic, version and length, splits datagrams into 32-byte messages (4 beats) and tags each with
  `{port, peer ip, peer udp port, rx ts}`; a **UDP/IP back end** that packs outgoing messages into
  datagrams (header + up to 40 messages, flushed at the end of each input event or after a short
  timeout) and builds Ethernet/IP/UDP headers; PCIe BAR0 registers (ku5p_pcie / k7_cap base,
  flash programmer and REBOOT **unchanged**); the event logger (FIFO v1, DMA v2).
- **HLS (Vitis HLS 2024.2, C++):** the message-level cores, with `hls::stream` of 256-bit messages
  plus a tag sideband in and out, `ap_ctrl_none` free-running, 156.25 MHz target (6.4 ns).
- **C++ reference model** (`ku5p_exchange/model/`): the matching engine as plain C++, used as the
  HLS testbench golden model, inside `exsim` (a UDP software exchange for testing `oec` and the
  trader logic without hardware), and to check FPGA logs offline.

## ku5p_exchange

- HLS `match_engine`: per-symbol books with price levels as an array over the 4096-tick band
  (head/tail of a FIFO list per level, total qty per level, best bid/ask indices) and an order
  table (≥ 16384 entries, URAM) linked per level; a free list for order slots. Processes one input
  message at a time to completion (walks levels for aggressive orders), emits OE responses to the
  originating session and MD messages, and a log record for each.
- Market data is replicated by RTL to every enabled destination (lane 1 → K7, lane 2 → zlab).
- The session table (16 entries, key lane/ip/port, plus MAC) is in the RTL front end; the engine
  sees a 4-bit session index in the input tag and returns it on OE outputs.
- PCIe registers: per-symbol band base / halt, `CLEAR`, MD destinations (ip/mac/port per lane),
  counters, log FIFO / DMA, VERSION, FEAT.
- Must keep ku5p_pcie's PCIe endpoint, flash SPI and REBOOT working: the KU5P has **no JTAG**, so a
  bad image can only be recovered with a cable on J4. Gates before any exchange image is flashed:
  1. **Bitstream compression + MultiBoot layout** (golden ku5p_10g/ku5p_pcie image at 0, the exchange
     in the upper half, fallback to golden on a configuration error): the 16 MB flash cannot hold two
     uncompressed images. This is its own task, done and tested with known images first.
  2. ku5p_pcie's `tb` / `tb_reboot` simulations rerun against the exchange's BAR0 decode.
  3. A current flash backup (2026-11-29: oldgamer `~/ku5p_flash_backup_ku5p10g_v3_2026-11-29.bin`).
- Logging: the RTL logger taps the engine's input and output streams at the engine boundary (so
  log order = processing order); the HLS core emits only decision / state records itself.

## k7_trader (fair-value arbitrage)

- Inputs: MD `'Q'` top of book per symbol (the other MD messages are logged and otherwise
  ignored in v1), OE responses to its own orders, and parameters from PCIe.
- Per symbol parameters: `fv` (ticks), `edge` (ticks), `clip` (max qty per order), `max_pos`
  (|position| limit), `enable`. Global: `kill`, `user` id (default 100), max orders per ms.
- The last `'Q'` per symbol is marked **unknown** on an MD sequence gap or an epoch change, and
  nothing fires for that symbol until a fresh `'Q'` (sequenced or from the 1 ms snapshot).
- Rule, evaluated on every `'Q'` and on every `fv`/parameter write (against the last known `'Q'`):
  - ask valid and `ask_px <= fv - edge` and `pos + q <= max_pos` → **IOC buy** `q = min(ask_qty, clip, max_pos - pos)` at `ask_px`;
  - bid valid and `bid_px >= fv + edge` and `pos - q >= -max_pos` → **IOC sell** `q = min(bid_qty, clip, max_pos + pos)` at `bid_px`;
  - at most **one outstanding order per symbol** (until its final `'C'`/`'J'` or a full fill), plus
    the rate limit and the kill switch.
- Position from `'E'` responses. Counters: orders, fills, filled qty, rejects, position, realised
  edge `Σ (fv − px) × qty` per side, MD seq gaps; **tick-to-trade** latency (MD datagram first beat
  in → order first beat out, in cycles) per order in the log and as a min/max/histogram register set.
- HLS `strategy` core; RTL as for the exchange (from k7_link, PCIe Gen2 x4 from k7_cap).
- The K7 card is shared with the R3 session (work-3-e5): warn it before any JTAG load / reflash.

## order_client (`oec`, C++17, runs on zlab)

- `oec buy|sell SYM QTY@PRICE [--ioc] [--user N] [--token T]`, `oec cancel SYM REF`,
  `oec batch file.csv` (side,symbol,qty,price,tif[,user,token] per line), printing every response.
- `oec flow`: liquidity for the bot. Rests DAY orders on both sides around a drifting mid
  (random walk, configurable spread, depth, size, rate, seed) and cancels / replaces them; or
  `--replay file.csv` with timestamps. This is what the bot trades against.
- `oec md`: listen to the market data copy on zlab, print decoded messages / a live top of book,
  detect sequence gaps.
- `oec log-dump`: decode and merge 64-byte log records (its own, `exlog`'s, `trlog`'s).
- Logs everything it sends and receives (`--log`).
- Target: talks to `exsim` on localhost first, then to the KU5P over `ens6`.

## Phases

1. **Spec** (this PR): protocol, header, architecture, folder skeletons.
2. **Software first**: `model/` + `exsim` (exchange in software), `oec` against `exsim`, a software
   model of the strategy; end-to-end on localhost with full logs.
3. **HLS cores**: `match_engine` and `strategy` in csim/cosim against the model (randomised order
   streams, millions of messages in csim), then synthesised at 156.25 MHz.
4. **RTL integration and simulation**: UDP front/back ends + HLS IP + logger in each design;
   xsim of whole designs with the existing MAC testbenches; builds with timing met.
5. **Bench**: K7 JTAG load (volatile), KU5P flash with backup; `oec` ↔ exchange, then bot live;
   latency measurements from the logs.
