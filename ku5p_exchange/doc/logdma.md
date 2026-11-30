# Log DMA (v2 log transport, both FPGAs)

The common contract for the v2 log transport of ku5p_exchange (KU5P) and k7_trader (K7). Both
cards implement exactly this register block and behaviour, so the host has one DMA path
(`fpgalog.h`, shared by `exlog` and `trlog`). protocol.md "Transport to the host" points here.
The model is k7_cap's capture DMA (k7_cap/rtl/cap_dma.v, k7cap.cpp), proven on hardware: a ring
of host memory blocks given by a block table, a byte head that the card writes back to host memory,
and a byte tail that the host writes to BAR0. There are no interrupts; the host polls memory.

What does not change: the 64-byte record (protocol.md "Log record"), log_seq numbering, the
on-chip FIFO, `LOG_CTRL` kind enables, `LOG_SEQ`, `LOG_DROPS`, `LOG_CLEAR`. With DMA off (the
reset state) the card is exactly v1 PIO, so old host tools keep working.

## Registers (BAR0 0x100..0x17F, both cards)

0x100..0x1FF is unused on both cards (spi_regs decodes 0x000..0x0FC and answers 0 above it; the
per-port, trading and buffer registers are elsewhere). The block runs on the PCIe user clock (250 MHz on both
cards). These are transport settings, not trading state: writes here are **not** logged (no
0x20/0x0100 record; that would keep the log from ever going idle) and do not go through the
trader's write queue; RW registers read back at once. All registers are 32-bit; 64-bit values are
split LO/HI.

| offset | name | access | meaning |
|---|---|---|---|
| 0x100 | `LDMA_CTRL` | RW | [0] `EN`; [1] `RESET` (write 1, self-clearing, reads 0): head, reported head, block index and the engine's buffer go to 0. `RESET` is ignored while `BUSY`. |
| 0x104 | `LDMA_STATUS` | R | [0] `EN` as applied; [1] `BUSY`: EN, or records in the engine's buffer, or head not yet written back; [2] bus master enable (PCI command bit 2); [3] waiting for ring space now |
| 0x108 | — | R | reserved, 0 |
| 0x10C | `LDMA_BLKCFG` | RW | [4:0] `blk_shift` (block size 2^blk_shift bytes), clamped to 12..30; [26:16] `nblocks`, clamped to 1..64 (0 reads 1); reads back the clamped values; reset shift 21, 1 block |
| 0x110 | `LDMA_TBL_IDX` | RW | [5:0] block table index for the next LO/HI write (no auto-increment) |
| 0x114 | `LDMA_TBL_LO` | RW | bus address of block IDX, low 32 bits (staged) |
| 0x118 | `LDMA_TBL_HI` | RW | high 32 bits; the write stores {HI, LO} into table[IDX] |
| 0x11C | `LDMA_TIMEOUT` | RW | [15:0] idle limit in 4 ns units (0 reads 1; reset 2500 = 10 µs): a partial batch is sent, and an unreported head written back, once it has waited this long |
| 0x120 / 0x124 | `LDMA_STAT_LO` / `HI` | RW | bus address of the 8-byte head writeback (8-byte aligned) |
| 0x128 | `LDMA_STAT_THR` | RW | write the head back after at most this many new bytes (reset 4096) |
| 0x12C | `LDMA_TAIL` | RW | host: bytes consumed, low 32 bits (free-running, from 0 after `RESET`) |
| 0x130 / 0x134 | `LDMA_HEAD_LO` / `HI` | R | bytes written to the ring since `RESET` (64-bit); reading LO latches HI |
| 0x138 | `LDMA_RECORDS` | R | records handed to the ring since `RESET` (low 32 bits) |
| 0x13C | `LDMA_TLPS` | R | memory write TLPs sent, data and head writebacks (low 32 bits) |
| 0x140 | `LDMA_STALLS` | R | waits for ring space: +1 each time the engine starts waiting with data to send (low 32 bits) |
| 0x17C | `LDMA_ID` | R | 0x4C444D41 "LDMA": the card has this block |

Other offsets in 0x100..0x17F read 0 and ignore writes. The block table has no reset value: the host
writes every entry it uses. Counters (0x138..0x140) restart at 0 on `RESET`. Designs with the block bump their VERSION
minor (0x0010xxxx / 0x0011xxxx families unchanged); the host probes `LDMA_ID`, not VERSION.

## Ring in host memory

- The ring is `nblocks` blocks of 2^`blk_shift` bytes; block i starts at bus address table[i]
  (aligned to its size, at least 4 KB). Ring size R = nblocks << blk_shift, at most 1 GB. The host
  uses 2 MB hugepages (`blk_shift` 21), default 8 blocks = 16 MB, plus one more page for the head
  writeback. No IOMMU (bus address = physical address from /proc/self/pagemap), as k7cap.
- Head H (bytes, 64-bit, from 0 after `RESET`) only grows. Ring byte offset of H is H mod R, in
  block (H mod R) >> blk_shift at (H mod R) & (2^blk_shift − 1).
- **Framing:** the ring holds whole 64-byte records back to back, each byte-identical to the 16
  `LOG_DATA` words of v1 in order (the `tp::LogRecord` image). Record k since `RESET` is at byte
  64k. Records never straddle a block (R and the block size are multiples of 64). No padding, no
  marker records (the `LOG_CLEAR` marker never leaves the card). Order = log_seq order.
- **TLPs:** posted memory writes, payload ≤ min(MPS, 256 B), never crossing an MPS-aligned
  boundary (hence never a block or 4 KB boundary). The batch size is the card's choice; the host
  never assumes a record per TLP.
- **Head writeback:** an 8-byte memory write of H (little-endian u64) to `LDMA_STAT` after at most
  `LDMA_STAT_THR` new bytes, and when H has been unreported for `LDMA_TIMEOUT`. It follows the data
  in the same posted stream, so every byte below a written-back H is in host memory when the host
  sees H. The written-back H is always a multiple of 64. A card may write it back earlier (for
  example as soon as its buffer is empty after `EN` = 0); data is preferred over a timeout
  writeback, not over a threshold one.
- **Flow control:** the card never writes byte H while H − T ≥ R, where T is `LDMA_TAIL`
  (compared modulo 2^32: R ≤ 1 GB keeps it exact; a larger geometry that passes the clamps is
  flow-controlled on min(R, 1 GB), so it only stalls earlier, never overwrites). A full ring stalls the engine; records then
  wait in the on-chip FIFO, and when that is full they are dropped and counted in `LOG_DROPS` with
  their log_seq used up, exactly as in v1. A slow host shows up as log_seq gaps, never as
  overwritten records.

## Polling contract (host)

1. Take the drainer lock (as v1). Check `LDMA_ID`. With `EN` = 0 wait until `BUSY` = 0.
2. Set bus master (PCI command bit 2) and memory decoding. Allocate and zero the ring and the
   writeback page. Write `LDMA_CTRL` = 2 (`RESET`), `LDMA_BLKCFG`, the table (IDX, LO, HI per
   block), `LDMA_STAT_LO/HI`, `LDMA_STAT_THR` (default 4096), `LDMA_TIMEOUT` (default 2500 =
   10 µs), `LDMA_TAIL` = 0, then `LDMA_CTRL` = 1. Optional `LOG_CTRL` writes (enables, `LOG_CLEAR`)
   work as in v1, before or after.
3. Loop: read H from the writeback page (an acquire load of cached memory). Consume the records in
   [T, H). Write `LDMA_TAIL` = T (low 32 bits) whenever T has advanced by R/8 since the last write,
   and whenever the host catches up with H. If H did not move, sleep `--interval-us` (default
   100 µs) and poll again. The same log_seq gap / `LOG_DROPS` accounting as v1 applies.
4. Stop: write `LDMA_CTRL` = 0. The engine stops taking records from the FIFO, sends what it holds
   and writes the final head back, then clears `BUSY`. Keep consuming and returning tail until
   `BUSY` = 0, then consume up to the final H (`LDMA_HEAD` = the last written-back H). Records that
   arrive afterwards stay in the on-chip FIFO for the next reader (PIO or DMA): nothing is lost
   by stopping.
5. A host that dies with `EN` = 1 leaves the engine writing into memory it no longer owns. The next
   drainer starts with `LDMA_CTRL` = 0 and waits for `BUSY` = 0 (step 1); the card stops when the
   ring is full anyway, since T no longer moves. (Hugepages of a dead process go back to the kernel,
   so a long-lived host should free and reallocate rather than assume.)

## Log registers in DMA mode

- `LOG_DATA` reads return 0 and pop nothing while `EN` = 1 or `BUSY` = 1 (one reader at a time).
- `LOG_COUNT` = records in the on-chip FIFO not yet taken by the engine (informational).
- `LOG_SEQ`, `LOG_DROPS`, `LOG_CTRL` unchanged.
- `LOG_CLEAR`: as v1, the records still in the on-chip FIFO up to the marker are discarded and
  `LOG_DROPS` is zeroed; the `LOG_CLEAR` write record is the first record after the gap. Records the
  engine already holds (at most a few batches) are still delivered: they precede the gap. The ring
  pointers are not touched.
- Switching between PIO and DMA only with no reader active (`EN` = 0, `BUSY` = 0).

## Rates

v1 PIO tops out at about 35k records/s on both cards (16 dependent 32-bit reads of ~1.8 µs each,
measured 2026-11-30 at 5k msg/s). DMA is bounded by the link and the logger, not the host: K7
Gen2 x4 ~1.3 GB/s measured with k7_cap ≈ 20M records/s; KU5P Gen3 x8 more. Need at 20k msg/s:
about 244k records/s (exchange) and 153k (trader), about 16 MB/s.
