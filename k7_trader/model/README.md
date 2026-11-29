# k7_trader/model: C++ reference model of the strategy, and trsim

The fair-value strategy of `ku5p_exchange/doc/architecture.md` "k7_trader" as plain C++17 (STL only, no
threads, deterministic, time passed in). It is the golden model for the HLS `strategy` core and the core of
`trsim`, the trader as a UDP process.

| file | what |
|---|---|
| `strategy.h/.cpp` | `tr::Strategy` |
| `test_strategy.cpp` | directed unit tests |
| `fuzz_strategy.cpp` | randomized streams, checked against a shadow trader and invariants |
| `trsim.cpp` | the trader over UDP |

## Build and test

    cd k7_trader
    docker run --rm --cpuset-cpus=14-27 --cpuset-mems=1 -u $(id -u):$(id -g) -v $PWD:/w -w /w/model hw-cxx:1 make test

## API

```cpp
tr::Strategy st;                                  // defaults: every symbol disabled, kill 0, user 100, rate 1/ms
tr::Output out;                                   // cleared by every call
st.on_param(tr::kPFv, sym, value, now_ns, out);   // param_wr: kPFv kPEdge kPClip kPMaxPos kPEnable (per symbol),
                                                  //           kPKill kPUser kPRate (global)
st.on_md(msg, {gap, epoch_change, snapshot}, now_ns, out);  // each MD message; the flags go with the first message
                                                  // of a datagram (the transport tracks seq and epoch)
st.on_oe(msg, now_ns, out);                       // each OE response
st.log_opts.copies = false;                       // leave the message copies to the logger tap (HLS comparison)
```

`out.orders` holds the IOC `'O'` messages to send. `out.log` holds the component-2 log records. The
transport fills in `log_seq`, `dgram_id`, the peer address and the tick-to-trade `aux` of the OE-out copy.

## Rules

The exact rules, including the core interface, are in `ku5p_exchange/doc/architecture.md` "Strategy core:
interface and exact rules", decided 2026-11-29. In short:

- **Check order:** top unknown, kill, disabled (enable 0, clip 0, or timed out), outstanding, edge,
  position limit, rate, fired.
- **Rate:** fixed 1 ms rate windows, and rate 0 blocks.
- **Ack timeout:** `ack_timeout_us` (param 19, BAR0 E3C, default 1000 µs; 0 = never) disables the
  symbol until the next enable write. Late responses still move the position.
- **Realised edge:** per side, against the fv at order time.

`on_word(msg, flags16, now, out, rx_ts)` takes the core's 16-bit input flags directly. `out.aux[i]` is the
t2t start of order i (low 32 bits of `rx_ts`, or 0 for a parameter-triggered order).

## Log codes (core range 1..0xFF; 0x0100+ belong to the shell)

Component 2, `port` 0 (SFP A). Message copies: 0x04 MD in, 0x01 OE in, 0x02 OE out (with `aux` =
tick-to-trade). Headers: 0x05 code 1 in, 2 out.

| kind | code | name | peer_ip | peer_port | aux | byte 11 | msg |
|---|---|---|---|---|---|---|---|
| 0x10 | 1 | fired | fv | symbol | order qty | side | the order |
| 0x10 | 2 | edge not met | fv | symbol | 0 | 0 | the top used |
| 0x10 | 3 | position limit | fv | symbol | 0 | side | the top used |
| 0x10 | 4 | rate limit | fv | symbol | the qty it would have sent | side | the top used |
| 0x10 | 5 | order outstanding | fv | symbol | 0 | 0 | the top used |
| 0x10 | 6 | kill switch | fv | symbol | 0 | 0 | the top used |
| 0x10 | 7 | disabled (enable 0, clip 0, or timed out) | fv | symbol | 0 | 0 | the top used |
| 0x10 | 8 | top unknown | fv | symbol | 0 | 0 | 0 |
| 0x20 | 1 | parameter written | param id | symbol (0 for global) | value after clamping | | |
| 0x20 | 2 | tops unknown | | | 1 gap / 2 epoch / 3 both | | |
| 0x20 | 3 | position change | new position (s32) | symbol | fill qty | | the `'E'` |
| 0x20 | 4 | order done | token | symbol | filled qty | | the final response |
| 0x30 | 1 | unmatched OE response | token | symbol | | | the response |
| 0x30 | 2 | bad parameter (id or symbol) | param id | symbol | value | | |
| 0x30 | 3 | order timeout (symbol disabled until the next enable write) | token | symbol | filled qty so far | | |
| 0x30 | 4 | late response to a timed-out order (position still updated) | token | symbol | fill qty (0 if not an `'E'`) | | the response |
| 0x30 | 16..19, 23 | transport drops (as the exchange: bad magic, version, length, count; socket) | peer | peer port | value | | first 32 bytes |
| 0x30 | 24 | MD sequence gap (trsim) | seq received | expected seq (low 16) | messages lost | | |
| 0x40 | 1 | stats (trsim, every 100 ms) | OE datagrams in | drops | datagrams out | | u32: orders, fills, filled qty, rejects, gaps, epochs, timeouts, MD datagrams |

Parameter ids: 1 fv, 2 edge, 3 clip, 4 max_pos, 5 enable, 16 kill, 17 user, 18 rate, 19 ack_timeout_us. R3's shell
also logs 0x20/0x0100 register writes and 0x20/0x0101 MD epoch changes. trsim will log 0x0100 records once the
trader's BAR0 offsets for fv..rate are published (only ACK_TIMEOUT = E3C is known now). On the FPGA, a PCIe
write is also logged with its address (protocol.md).

Log volume: a decision record per `'Q'`, so a quiet book with the 1 ms snapshots gives 4 records/ms (about
256 KB/s). That is fine for trsim. On the FPGA's v1 PIO log it would fill the 4096-record FIFO in about 1 s,
so v1 may need the log-control enable bit for kind 0x10, or to skip decisions on unchanged snapshot tops.

## Checks

- `test_strategy`: 181 checks. They cover:
  - every decision code and the check order;
  - the edge boundaries (equal fires, one tick short doesn't), one-sided and empty books, and signed
    fv ± edge at both ends of u32;
  - clip (0 = disabled), position and max_pos lowering;
  - the rate window edges and `rate = 0`;
  - kill over outstanding and disabled;
  - gap and epoch (incl. a `'Q'` in the same datagram), and snapshots;
  - ack timeout (at, and one ns past, the limit; 0 = never; re-enable), late fills and the late final
    response;
  - `on_word` flag mapping and per-order aux;
  - unmatched responses, bad params, and log options.
- `fuzz_strategy`: a separately written shadow trader predicts every decision (code, side, qty), every
  order (side, price, qty, user, token), the positions and the realised edge.
  - Exchange side: it answers with `'J'`, or with `'A'`, partial fills and `'C'`, after random delays.
    Some answers come after the timeout, some never come, and the ack timeout is written as 0, 50,
    200, 1000, 5000, 20000 or 100000 µs.
  - Invariants:
    - |pos| ≤ max_pos, plus any late-fill qty, which the spec accepts after a timeout and re-enable;
    - with `-shrink 1`, a buy never ends above +max_pos and a sell never below −max_pos;
    - one outstanding order per symbol;
    - nothing fires on an unknown top, under kill, or when disabled/timed out;
    - orders per window ≤ rate;
    - one decision per evaluated symbol.
- Results: 4 seeds × 10M events (2 without and 2 with `-shrink`) PASS, with about 1M orders, 29k timeouts
  and 145k late-fill qty checked exactly.
- Mutation check: 21 strategy mutations (incl. the timeout boundary, the timeout latch, late fills,
  clip 0); every one is caught by the unit tests, and all but the timeout boundary by the fuzz.

## trsim

    build/trsim [--host IP] [--port 9000] [--bind IP] [--src-port 9200] [--md-bind IP:PORT]
                [--log FILE | --no-log] [--user N] [--rate N] [--ack-timeout US] [--kill]
                [--sym S:fv=F,edge=E,clip=C,max_pos=M,enable=0|1]... [--stats-ms 100] [-v] [--quiet]

- Defaults: exchange 127.0.0.1:9000, OE from 127.0.0.1:9200, MD on 127.0.0.1:9100, log
  `trsim-<date>.log` (appended).
- stdin commands: `fv S V`, `edge S V`, `clip S V`, `maxpos S V`, `enable S 0|1`, `kill 0|1`, `user N`,
  `rate N`, `acktimeout US`, `stats`, `quit`.
- It sends a `count = 0` OE heartbeat at start (to create the session), then one IOC per datagram.
- MD receive follows protocol.md: magic/version/count/length validation; an epoch change → tops
  unknown, expect seq 1; a seq gap → tops unknown plus a 0x30/24 record; `SNAPSHOT` datagrams don't
  advance seq, and a snapshot whose seq is above the expected one is a gap.
- Tick-to-trade is ns from MD datagram receive to order send (software has no cycles), in `aux` of the
  OE-out copy.
- On one host with `oec md`, give exsim two `--md-dest` (9100 for `oec md`, 9101 for `trsim --md-bind
  127.0.0.1:9101`).

End-to-end on localhost (2026-11-29), all four in one container on node 1:

- **Setup:** exsim, `oec flow --syms 0,1 --rate 500` (resting ladder around mid ≈ 12048), trsim with
  sym 0 fv 12060 / sym 1 fv 12035 (edge 2, clip 5, max_pos 30, rate 2/ms, ack timeout 1000 µs), and
  `oec md --check`, started before the others so that its L3 check sees seq 1.
- **Trading:** trsim bought sym 0's mispriced asks up to +30, then stopped (position limit), and sold
  sym 1's bids down to −30. After `maxpos 0 40` on stdin it bought 10 more. Under `kill 1` (1.5 s) it
  made about 6100 kill decisions and no orders. `clip 1 0` disabled sym 1. In total: 16-18 orders, all
  filled, with positive realised edge, and no timeouts.
- **Checks:** a log checker over trsim's ~100k records found no invariant violation (positions, one
  outstanding order, rate, kill). `oec md`: 0 gaps, 0 L3 mismatches. `oec log-dump` merged the
  exsim, flow, md and trsim logs (rc 0).
