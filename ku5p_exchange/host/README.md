# ku5p_exchange/host

`exlog` drains the ku5p_exchange event log from the KU5P card (10ee:9021, BAR0 ID "KUPC") over PCIe BAR0, following the v1 PIO transport in `ku5p_exchange/doc/protocol.md` ("Logging").
- It reads `LOG_COUNT`, then 16 × `LOG_DATA` per record; the FPGA pops a record on its 16th word.
- It appends the raw 64-byte records to a file and/or decodes them to stdout.
- It warns on `log_seq` gaps and reports `LOG_DROPS`.

The core is `fpgalog.h` (sha256 prefix `ff15dcceee6a7f3f`). Byte-identical copies are in `ku5p_exchange/host/` and `k7_trader/host/`, as is `test_fake.sh`; change both copies together. `exlog.cpp` only names the target.

## Build

On the build VM, in `hw-cxx:1` (node 0), from this folder:

    docker run --rm --cpuset-cpus=0-13 --cpuset-mems=0 -u $(id -u):$(id -g) -v $PWD/..:/w -w /w/host hw-cxx:1 make

This produces `build/exlog`, a static binary; copy it to oldgamer. Don't build on the lab hosts.

## Run (oldgamer, root, no driver bound)

    exlog --list                          # matching PCI functions
    exlog                                 # drain what is waiting, decode to stdout, exit
    exlog -o ex.log --follow              # append raw records until Ctrl-C
    exlog -o ex.log --decode --follow --duration 60

Options:
- `-d BDF`: pick the device when there are several.
- `--batch N`: at most N records per `LOG_COUNT` read (default 256).
- `--interval-us N`: poll interval while the FIFO is empty (default 1000).
- `--quiet`.

The raw file is the input for `oec log-dump`, which decodes and merges it with `oec`'s and the other card's logs.

**Exit codes:** 0 = clean; 1 = `log_seq` gaps or `LOG_DROPS` grew, so a replay is not exact; 2 = error or wrong device.

## Safety

- **Device check:** before touching the FIFO, exlog checks the PCI ID, the BAR0 ID register (0x000) and the VERSION family (`VERSION >> 16`). It refuses any other design, because a `LOG_DATA` read on a wrong design could have side effects.
- **VERSION family:** the expected value `0x0010` is **provisional** until the design's BAR0 map assigns one. `--expect-major 0xNNNN` overrides it, for bring-up only.
- **Link down:** a BAR that reads all-ones (link down) stops the tool.
- **Writes:** exlog never writes a register. `LOG_CTRL` is only printed, because its bit layout is not defined yet.

## Registers (constants in `fpgalog.h`, the same on both cards)

| offset | name | use |
|---|---|---|
| 0x000 | ID | board ID, checked |
| 0x004 | VERSION | design family in bits 31:16, checked |
| 0xE00 | LOG_COUNT | complete records waiting; a read restarts a partially read record |
| 0xE04 | LOG_DATA | 16 reads = one record (little-endian words), popped on the 16th |
| 0xE08 | LOG_DROPS | records dropped because the FIFO was full (cumulative) |
| 0xE0C | LOG_CTRL | enable bit per kind + LOG_CLEAR (read only here) |

A dropped record shows up both as a `LOG_DROPS` increment and as a `log_seq` gap in the next record that gets through. A drop at the very end of a run is only visible in `LOG_DROPS`.

## Tests (no hardware)

    make test         # = ./test_fake.sh build/exlog [REAL_LOG]

`--fake-bar FILE` replaces `resource0` with an mmap'd file: ID, VERSION, LOG_DROPS and LOG_CTRL are read from it at their offsets. `--fake-fifo RECORDS` feeds a model of the log FIFO with the hardware's read side effects:
- a record is popped on its 16th word;
- a `LOG_COUNT` read restarts a partial record;
- `--fake-visible N` lets N more records arrive per `LOG_COUNT` read;
- `--fake-drop-every N` drops every Nth record and bumps LOG_DROPS in the file.

`test_fake.sh` covers:
- design identification: wrong ID or VERSION family refused, `--expect-major`, all-ones;
- a byte-identical drain and the decoding;
- trickling arrival with `--follow`;
- drops, where the surviving records must be byte-identical and the gaps must match LOG_DROPS;
- `--batch 1`;
- records of another component;
- optionally, a real log of component 1 (exchange) pushed through the fake FIFO (`exsim`'s log for exlog).
