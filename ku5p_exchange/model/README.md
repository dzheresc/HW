# ku5p_exchange/model: C++ reference model and exsim

The exchange's matching engine as plain C++17 (STL only, no threads, deterministic), following
`doc/protocol.md` (protocol version 2, spec rev 3). It is the golden model for the HLS `match_engine`
testbench and for checking FPGA logs offline, and it is the core of `exsim`, the software exchange
that `oec` and the trader logic are tested against.

| file | what |
|---|---|
| `match_engine.h/.cpp` | `tx::MatchEngine` |
| `md_book.h` | `tx::MdBook`: rebuilds the books from MD `'A'`/`'E'`/`'X'` alone and checks every `'Q'` (tests; offline MD-capture checks) |
| `test_engine.cpp` | directed unit tests |
| `fuzz.cpp` | randomized streams with invariant checks |
| `exsim.cpp` | UDP software exchange |

## Build and test

The VM has no g++, so build in `hw-cxx:1`, pinned to your node (node 1 shown):

    cd ku5p_exchange
    docker run --rm --cpuset-cpus=14-27 --cpuset-mems=1 -u $(id -u):$(id -g) -v $PWD:/w -w /w/model hw-cxx:1 make test

`make` builds `build/test_engine`, `build/fuzz` and `build/exsim`. `make test` runs the unit tests and
a 1M-message plus a 200k-message (64-slot) fuzz run. Each prints `PASS` or `FAIL` and exits 1 on failure.
Other runs: `build/fuzz -n 10000000 -seed S [-cap SLOTS] [-full EVERY]`.

## API

```cpp
tx::MatchEngine me;                          // 16384 slots, band base 10000 for every symbol
tx::Output out;                              // reuse it: every call clears it first
me.process(msg, tag, now_ns, out);           // one OE input message (client -> exchange)
me.clear(now_ns, out);                       // operator CLEAR
me.set_band(sym, base, now_ns, out);         // false (and a kind 0x30 record): book not empty
me.set_halt(sym, on, now_ns, out);
```

- `out.oe`: the OE responses `{dst tag, 32-byte message}`, in processing order.
- `out.md`: the MD messages in publishing order. They carry no header and no sequence number; the
  transport adds those. `out.new_epoch` is set by `clear()`: everything in `out` belongs to the old
  epoch, and the next MD message is seq 1.
- `out.log`: the engine's log records in order. `log_seq` and `dgram_id` are 0; the logger fills them in.
- `tag` is opaque: it is stored with each resting order and returned as the destination of that order's
  `'E'`/`'C'`. exsim uses `tx::make_tag(lane, ip, port)`. An HLS testbench can pass the session index.
- The caller passes the time: every output of one call carries that `ts`. Nothing else is
  time-dependent, so a run is a pure function of its input sequence.
- Inspection: `book(sym)` (resting orders in priority order), `top(sym)`, `live()`, `epoch()`,
  `next_match()`, `stats()`, `band_base()`, `halted()`.
- For HLS comparisons, mask `ts` as protocol.md says. Everything else (refs, slots, match ids, response
  and MD order, log record content) is meant to be bit-exact.

## Points the spec does not pin down (MODEL-CHOICE in the code)

1. **Slot release order inside one event** matters, because the free list is LIFO. The model releases
   a resting order's slot as soon as a fill empties it, in matching order. The aggressor's slot is
   released after matching, on a full fill or after the `'C'` `'I'`. So when one fill empties both
   orders, the resting slot goes on the free list first and the aggressor's slot is reused first.
2. A band base whose band would pass 2^32-1 (`base > 2^32 - 4096`) is ignored like a band write on a
   non-empty book (kind 0x30).

## Log event codes (proposal for the ku5p_exchange README)

Message copies (0x01 OE in, 0x02 OE out, 0x03 MD out) have code 0, peer = the session's (lane, IPv4,
UDP port), and the message in `msg`. 0x05 headers: code 1 in, 2 out, with the header in `msg[0..15]`.

| kind | code | name | peer_ip | peer_port | aux | msg |
|---|---|---|---|---|---|---|
| 0x10 | 1 | reject | 0 | 0 | reason char | the input message |
| 0x10 | 2 | accept | order ref | 0 | slot | the input |
| 0x10 | 3 | match | aggressor ref | 0 | match id | the MD `'E'` |
| 0x10 | 4 | rest | order ref | 0 | slot | the MD `'A'` |
| 0x10 | 5 | IOC remainder canceled | order ref | 0 | canceled qty | the input |
| 0x10 | 6 | user cancel | order ref | 0 | canceled qty | the input `'X'` |
| 0x20 | 1 / 2 | book full on / off | 0 | 0 | live orders | - |
| 0x20 | 3 | halt | symbol | 0 | 1 halted / 0 running | - |
| 0x20 | 4 | band | symbol | 0 | new base | - |
| 0x20 | 5 | CLEAR | 0 | new epoch | orders canceled | - |
| 0x30 | 1 | band write ignored | symbol | 0 | requested base | - |
| 0x30 | 2..6 | bad magic / version / length / count, unknown port | peer | peer port | the bad value | first 32 bytes of the datagram |
| 0x30 | 7 | session table full | peer | peer port | sessions | first 32 bytes |
| 0x30 | 8 | engine input FIFO full (RTL) | peer | peer port | - | - |
| 0x30 | 9 | socket error (exsim) | peer | peer port | errno | the header |
| 0x40 | 1 | stats | rx messages | sessions | drops | u32 words: orders, fills, cancels, rejects, live, next MD seq, rx datagrams, tx datagrams |

On the FPGA, the PCIe writes are also logged as 0x20 with the register address and value
(protocol.md). The model logs the engine-level effect, as above.

## Invariant checker (`fuzz`)

The generator varies its mix in 20k-message phases: build (few cancels, mostly passive prices, books
fill up to the slot limit), normal, and drain. It spreads orders over 4 symbols, 8 users and 6
sessions around a drifting mid. It also sends band-edge and out-of-band prices, bad symbols, sides,
tifs and qtys, cancels with wrong owners, symbols and stale refs, and unknown types. Rarely it
issues CLEAR, halts and band writes. It checks, after every message:

- response shape and routing;
- fills at the resting price, within the limit, best price first, oldest first;
- match ids;
- per-order quantity conservation (qty = filled + canceled + leaves);
- reject reasons against the validation order;
- refs bit-exact against an independent shadow of the slot/generation allocation rule;
- the book never crossed;
- a `'Q'` exactly when the top changed, and last;
- the MD replica's top equal to the engine's.

Every 1000 messages and after each CLEAR it also checks that the engine book, the ledger built from
the OE responses, and the MD replica hold the same orders in the same priority order.

Results: 6 seeds of 10M messages each (4 with 16384 slots, 2 with 64), all PASS, about 12 s per 10M
on one core. The unit tests and fuzz were mutation-tested with 20 engine mutations: 19 were caught.
The 20th special-cased a user id that no test sends.

## exsim

    build/exsim [--bind IP] [--port 9000] [--md IP[:PORT]]... [--log FILE | --no-log]
                [--band-base B] [--band SYM=B]... [--halt SYM]... [--lane N]
                [--hb-ms 1] [--stats-ms 100] [--cap SLOTS] [-v] [--quiet]

- Defaults: OE on 127.0.0.1:9000, MD to 127.0.0.1:9100, log `exsim-<date>.log` (appended), band base
  10000. On zlab, use `--bind 10.30.0.1` (or `0.0.0.0`) and `--md` for each consumer.
- Control on stdin, one command per line: `clear`, `halt SYM`, `resume SYM`, `band SYM BASE`, `stats`,
  `quit`. SIGINT and SIGTERM also stop it; the log is flushed every 100 ms and at exit.
- Datagram validation as in protocol.md: magic OE, version 2, count ≤ 40, payload = 16 + 32 × count.
  Anything else is dropped with a kind 0x30 record and no `'J'`.
- Sessions: 16 entries keyed by (lane, source IPv4, source UDP port). An entry is created by the first
  valid datagram (including `count = 0`, which gets no response). `CLEAR` empties the table. When the
  table is full, datagrams from a new key are dropped (0x30 code 7).
- OE responses go per session, in order, ≤ 40 per datagram. The header seq is the per-session message
  counter, which starts at 1 in each epoch. MD goes to every `--md` destination with the same seq and
  epoch, ≤ 40 per datagram. Every 1 ms a `SNAPSHOT` datagram with one `'Q'` per symbol goes out
  (seq = next MD seq, not consumed). CLEAR's cancels and `'Q'`s go out in the old epoch; then the epoch
  goes up by 1, the MD seq goes back to 1, and the session table is emptied.
- MD is sent from an ephemeral source port, so an `oec md` on the same host can bind 9100.
- Timestamps: `CLOCK_REALTIME` ns; headers carry the low 48 bits.
- Log: binary 64-byte records, `log_seq` from 1 per run. An input datagram's header record (0x05
  code 1) comes before its message records. Output message records carry the `dgram_id` of the
  datagram they were sent in. The output header records follow them (one per MD copy, stamped with
  the send time). There is a stats record (0x40) every `--stats-ms`. `oec log-dump` decodes the file.
- Tested on loopback with `oec` (order_client at cb9163e): single orders, a fill, rejects, cancel,
  3 s of `oec flow` at about 1900 msg/s, IOC takers, and CLEAR with the epoch change. `oec md --check`
  over the run: 0 gaps, 0 L3 mismatches.
