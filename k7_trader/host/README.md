# k7_trader/host

`trlog` drains the k7_trader event log from the K7 card (10ee:7022, BAR0 ID "K7PC") over PCIe BAR0, following the v1 PIO transport in `ku5p_exchange/doc/protocol.md` ("Logging").
- It reads `LOG_COUNT`, then 16 × `LOG_DATA` per record; the FPGA pops a record on its 16th word.
- It appends the raw 64-byte records to a file and/or decodes them to stdout.
- It warns on `log_seq` gaps and reports `LOG_DROPS`.

The core is `fpgalog.h` (sha256 prefix `a3544d73c03dd16c`). Byte-identical copies are in `ku5p_exchange/host/` and `k7_trader/host/`, as is `test_fake.sh`; change both copies together. `trlog.cpp` only names the target.

## Build

On the build VM, in `hw-cxx:1` (node 0), from this folder:

    docker run --rm --cpuset-cpus=0-13 --cpuset-mems=0 -u $(id -u):$(id -g) -v $PWD/..:/w -w /w/host hw-cxx:1 make

This produces `build/trlog`, a static binary. Don't build on the lab hosts.

Deploy to oldgamer with `./deploy.sh` (`-n` first to see what it would do). It copies this folder's built tools to `~/hwtools/bin` there with scp: each file goes to a temporary name, its sha256 is compared on the target, and only then is it renamed into place, so a running copy keeps its old file. Nothing is built on the target. `./test_deploy.sh` tests it in `--local` mode.

## Run (oldgamer, root, no driver bound)

    trlog --list                          # matching PCI functions
    trlog                                 # drain what is waiting, decode to stdout, exit
    trlog -o tr.log --follow              # append raw records until Ctrl-C
    trlog -o tr.log --decode --follow --duration 60

Options:
- `-d BDF`: pick the device when there are several.
- `--clear`, `--enable K,...`: see Safety.
- `--stats`: print the trader's BAR0 state and exit. Read-only: no FIFO access, no writes. Map: R3's `k7_trader/README.md`, tx-k7-shell d569355. It shows:
  - STATUS, KILL, USER and RATE;
  - the counters at EC0..EEC;
  - the per-symbol FV/EDGE/CLIP/MAX_POS/ENABLE (stride 0x20);
  - tick-to-trade count/min/max/mean in cycles and ns (6.4 ns per counted cycle);
  - the non-zero 4-cycle histogram bins.
- `--batch N`: at most N records per `LOG_COUNT` read (default 256).
- `--interval-us N`: poll interval while the FIFO is empty (default 1000).
- `--quiet`.

The raw file is the input for `oec log-dump`, which decodes and merges it with `oec`'s and the other card's logs.

**Exit codes:** 0 = clean; 1 = `log_seq` gaps or `LOG_DROPS` grew, so a replay is not exact; 2 = error or wrong device.

## Safety

- **Device check:** before touching the FIFO, trlog checks the PCI ID, the BAR0 ID register (0x000), the VERSION family (`VERSION >> 16` = `0x0011`) and MAGIC (0xE28 = "TRDR" (0x54524452)). It refuses any other design, because a `LOG_DATA` read on a wrong design could have side effects. `--expect-major 0xNNNN` overrides the family, for bring-up only.
- **Link down:** a BAR that reads all-ones (link down) stops the tool.
- **One drainer per card:** `LOG_DATA` pops and a `LOG_COUNT` read restarts the head record, so two readers would corrupt each other's records. The tool takes an exclusive `flock` on `/run/lock/fpgalog-<bdf>.lock` and refuses to run if another exlog/trlog holds it.
- **Access width:** every register access is a single 32-bit volatile load or store; a 64-bit read of `LOG_DATA` would also hit the next register.
- **Writes:** trlog writes only `LOG_CTRL`, and only with an explicit flag:
  - `--clear` sets LOG_CLEAR (bit 31): this empties the FIFO and zeroes LOG_DROPS, and the bit self-clears; log_seq continues.
  - `--enable all|none|K,...` sets the enable bits of record kinds 0x01..0x05, 0x10, 0x20, 0x30, 0x40.

  The FPGA logs every write (kind 0x20 code 0x0100).

## Registers (constants in `fpgalog.h`, the same on both cards)

| offset | name | use |
|---|---|---|
| 0x000 | ID | board ID, checked |
| 0x004 | VERSION | design family in bits 31:16, checked |
| 0xE00 | LOG_COUNT | records waiting, including a partly read head record; a read restarts the head at word 0 |
| 0xE04 | LOG_DATA | 16 reads = one record (little-endian words), popped on the 16th; returns 0 and doesn't advance when the FIFO is empty |
| 0xE08 | LOG_DROPS | records dropped because the FIFO was full; cumulative since reset or LOG_CLEAR |
| 0xE0C | LOG_CTRL | bits 0..8 enable kinds 0x01, 0x02, 0x03, 0x04, 0x05, 0x10, 0x20, 0x30, 0x40 (reset 0x1FF); bit 31 LOG_CLEAR |
| 0xE28 | MAGIC | design magic, checked |
| 0xE34 | LOG_SEQ | last log_seq assigned, including to dropped records |

**Gap accounting:**
- **FIFO full:** a dropped record bumps `LOG_DROPS` and leaves a `log_seq` gap at the next record that gets through.
- **Last record dropped:** no later record reveals the gap, so the tool reads `LOG_SEQ` before `LOG_COUNT`; when the FIFO is empty, anything numbered up to `LOG_SEQ` and not seen was dropped ("lost after the last record").
- **LOG_CLEAR:** a gap that ends at the LOG_CLEAR's own register-write record (0x20/0x0100, offset E0C, bit 31) is reported as "explained by LOG_CLEAR" and doesn't count toward exit 1. LOG_DROPS restarting from 0 after a clear isn't counted as loss either.
- **Decoding:** event records are decoded with the names from R3's k7_trader/README.md (BAR0 map, log event codes). Register writes include the register name, for example `reg write 0xE0C LOG_CTRL = 0x800001FF (LOG_CLEAR)`. Records it doesn't know are printed as numeric words.

## Tests (no hardware)

    make test         # = ./test_fake.sh build/trlog [REAL_LOG]

`--fake-bar FILE` replaces `resource0` with an mmap'd file: ID, VERSION, LOG_DROPS and LOG_CTRL are read from it at their offsets. `--fake-fifo RECORDS` feeds a model of the log FIFO with the hardware's read side effects:
- a record is popped on its 16th word;
- a `LOG_COUNT` read restarts a partial record;
- `--fake-visible N` lets N more records arrive per `LOG_COUNT` read;
- `--fake-drop-every N` drops every Nth record and bumps LOG_DROPS in the file;
- `--fake-preload N` puts N records in the FIFO before the tool starts;
- LOG_SEQ, the LOG_CTRL enables and LOG_CLEAR behave as on the FPGA: records of a disabled kind use no log_seq; a write to a RW/WO register in 0xE00..0xFFC is always logged (0x20/0x0100), whatever LOG_CTRL says.

`test_fake.sh` covers:
- design identification: wrong ID, VERSION family or MAGIC refused, `--expect-major`, all-ones;
- a byte-identical drain and the decoding;
- trickling arrival with `--follow`;
- drops, where the surviving records must be byte-identical and the gaps must match LOG_DROPS;
- `--batch 1`;
- records of another component;
- `--clear` (byte-exact expected output), a gap explained by LOG_CLEAR against a real loss, `--enable` filtering, register-write decoding, and the tail drop seen via LOG_SEQ;
- optionally, a real log of component 2 (trader) pushed through the fake FIFO (`exsim`'s log for exlog).
