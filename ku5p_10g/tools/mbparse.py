#!/usr/bin/env python3
"""Decode the configuration packets of a Xilinx UltraScale(+) bitstream (.bit or .bin).

Prints every register write and command (frame data is summarised, not dumped), so a
MultiBoot layout can be checked offline: WBSTAR / IPROG in a header, COR1/CTL0 fallback
settings, TIMER, IDCODE, and where each sync word is.

  mbparse.py FILE [--offset N]   decode one image (in a .bin: the image starting at N)
  mbparse.py FILE --scan         list every sync word in a flash image (MultiBoot slots)
  mbparse.py FILE --check golden|update [--wbstar 0x...]   exit 1 if the image breaks the rules:
      update: no IPROG and no nonzero WBSTAR (it must not jump on)
      golden: no IPROG (golden-first layout) unless --wbstar is given, then WBSTAR must match
      both:   an IDCODE write (printed, compare with the part: xcku5p 04a62093)
  Note: on UltraScale+ BITSTREAM.CONFIG.CONFIGFALLBACK does not change the packet stream (checked
  with Vivado 2024.2, xcku5p), so fallback cannot be checked here.
Run with python3 -I (no site packages needed).
"""
import argparse
import struct
import sys

SYNC = 0xAA995566
REG = {0x00: "CRC", 0x01: "FAR", 0x02: "FDRI", 0x03: "FDRO", 0x04: "CMD", 0x05: "CTL0",
       0x06: "MASK", 0x07: "STAT", 0x08: "LOUT", 0x09: "COR0", 0x0A: "MFWR", 0x0B: "CBC",
       0x0C: "IDCODE", 0x0D: "AXSS", 0x0E: "COR1", 0x10: "WBSTAR", 0x11: "TIMER",
       0x13: "RBCRC_SW", 0x16: "BOOTSTS", 0x18: "CTL1", 0x1F: "BSPI"}
CMD = {0x00: "NULL", 0x01: "WCFG", 0x02: "MFW", 0x03: "DGHIGH/LFRM", 0x04: "RCFG", 0x05: "START",
       0x07: "RCRC", 0x08: "AGHIGH", 0x09: "SWITCH", 0x0A: "GRESTORE", 0x0B: "SHUTDOWN",
       0x0D: "DESYNC", 0x0F: "IPROG", 0x10: "CRCC", 0x11: "LTIMER", 0x12: "BSPI_READ",
       0x13: "FALL_EDGE"}


def words_from(data, start):
    n = (len(data) - start) // 4
    return struct.unpack(">%dI" % n, data[start:start + 4 * n])


def find_syncs(data):
    pat = struct.pack(">I", SYNC)
    out, i = [], data.find(pat)
    while i >= 0:
        out.append(i)
        i = data.find(pat, i + 4)
    return out


def decode(data, start):
    """Yield (byte offset, register name, values) from the first sync word at/after start."""
    i = data.find(struct.pack(">I", SYNC), start)
    if i < 0:
        raise SystemExit("no sync word after 0x%x" % start)
    yield (i, "SYNC", [])
    w = words_from(data, i + 4)
    k, last_reg = 0, None
    while k < len(w):
        h = w[k]
        off = i + 4 + 4 * k
        typ = h >> 29
        if h == 0xFFFFFFFF:          # dummy / padding
            k += 1
            continue
        if typ == 1:
            op, reg, cnt = (h >> 27) & 3, (h >> 13) & 0x3FFF, h & 0x7FF
            last_reg = reg
            if op == 0:
                k += 1
                continue                # NOOP
            vals = list(w[k + 1:k + 1 + cnt])
            yield (off, ("R " if op == 1 else "") + REG.get(reg, "reg%02x" % reg), vals)
            if op == 2 and reg == 0x04 and vals and vals[0] == 0x0D:
                return                  # DESYNC: end of this image's packet stream
            k += 1 + (cnt if op == 2 else 0)
        elif typ == 2:
            cnt = h & 0x7FFFFFF
            yield (off, "T2 " + REG.get(last_reg, "reg%02x" % last_reg), [cnt])
            k += 1 + cnt
        else:
            yield (off, "?%08x" % h, [])
            k += 1


def fmt(name, vals):
    if name == "CMD" and vals:
        return "CMD %s" % CMD.get(vals[0], "%x" % vals[0])
    if name.startswith("T2"):
        return "%s: %d words" % (name, vals[0])
    if name == "FDRI" and len(vals) > 4:
        return "FDRI: %d words" % len(vals)
    return "%s %s" % (name, " ".join("%08x" % v for v in vals[:4]) + (" ..." if len(vals) > 4 else ""))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("file")
    ap.add_argument("--offset", type=lambda s: int(s, 0), default=0)
    ap.add_argument("--scan", action="store_true")
    ap.add_argument("--check", choices=["golden", "update"])
    ap.add_argument("--wbstar", type=lambda s: int(s, 0))
    ap.add_argument("--quiet", action="store_true")
    a = ap.parse_args()
    data = open(a.file, "rb").read()
    if a.scan:
        for s in find_syncs(data):
            print("sync at 0x%08x" % s)
        return 0
    seen = {}
    for off, name, vals in decode(data, a.offset):
        seen.setdefault(name, []).append(vals)
        if not a.quiet:
            print("0x%08x  %s" % (off, fmt(name, vals)))
    if not a.check:
        return 0
    cmds = [v[0] for v in seen.get("CMD", []) if v]
    iprog = 0x0F in cmds
    wb = [v[0] for v in seen.get("WBSTAR", []) if v]
    errs = []
    if a.check == "update":
        if iprog or any(wb):
            errs.append("update image writes WBSTAR %s / IPROG %s: it must not jump" % (wb, iprog))
    else:
        if a.wbstar is None and iprog:
            errs.append("golden-first golden must not IPROG (WBSTAR %s)" % wb)
        if a.wbstar is not None and (not iprog or wb[-1:] != [a.wbstar]):
            errs.append("golden header: want WBSTAR %08x + IPROG, got %s / %s" % (a.wbstar, wb, iprog))
    if "IDCODE" not in seen:
        errs.append("no IDCODE write")
    for e in errs:
        print("CHECK FAIL:", e)
    print("CHECK %s: %s (IDCODE %s)" % (a.check, "FAIL" if errs else "PASS",
                                       " ".join("%08x" % v[0] for v in seen.get("IDCODE", []))))
    return 1 if errs else 0


if __name__ == "__main__":
    sys.exit(main())
