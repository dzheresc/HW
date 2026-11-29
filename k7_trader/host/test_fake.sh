#!/bin/bash
# test_fake.sh - tests exlog / trlog against a fake BAR (no hardware). Byte-identical copies in
# ku5p_exchange/host/ and k7_trader/host/.
# Usage: ./test_fake.sh build/exlog|build/trlog [REAL_LOG]
#   REAL_LOG (optional): a real log of this component (e.g. exsim's ex.log) to push through the fake
#   FIFO as well. Exit code: number of failed checks.
TOOL=$(readlink -f "${1:?usage: test_fake.sh build/TOOL [REAL_LOG]}")
REAL=${2:-}
case "$(basename "$TOOL")" in
  exlog) ID=0x4B555043; MAJOR=0x0010; COMP=1 ;;
  trlog) ID=0x4B375043; MAJOR=0x0011; COMP=2 ;;
  *) echo "unknown tool $TOOL"; exit 1 ;;
esac
W=$(mktemp -d "${TMPDIR:-/tmp}/fpgalog-test.XXXXXX")
trap 'rm -rf "$W"' EXIT
cd "$W" || exit 1
fails=0
pass() { echo "PASS  $1"; }
fail() { echo "FAIL  $1: $2"; fails=$((fails + 1)); }

# mkbar FILE ID VERSION: a 4 KB fake BAR0 (ID, VERSION, LOG_DROPS = 0, LOG_CTRL = 0x1ff).
mkbar() {
  python3 - "$@" <<'PY'
import struct, sys
f, ident, ver = sys.argv[1], int(sys.argv[2], 0), int(sys.argv[3], 0)
b = bytearray(4096)
struct.pack_into('<II', b, 0, ident, ver)
struct.pack_into('<II', b, 0xE08, 0, 0x1FF)
open(f, 'wb').write(b)
PY
}
# mkrecs FILE N COMP: N records, log_seq 1..N, a mix of OE 'O' copies, headers and stats.
mkrecs() {
  python3 - "$@" <<'PY'
import struct, sys
f, n, comp = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
out = bytearray()
for i in range(1, n + 1):
    kind = (1, 5, 2, 0x40)[i % 4]
    msg = bytearray(32)
    # Requests ('O') travel OE-in on the exchange and OE-out elsewhere; responses ('A') the other way.
    request = (kind == 1) == (comp == 1)
    if kind in (1, 2) and request:  # 'O': side B, DAY, sym i%4, user 7, token i, price 10000+i%4096, qty 1+i%9
        struct.pack_into('<BBBBHHIII', msg, 0, ord('O'), ord('B'), 0, 0, i % 4, 7, i, 10000 + i % 4096, 1 + i % 9)
    elif kind in (1, 2):            # 'A' for the same order, ref = i
        struct.pack_into('<BBBBHHIIIIQ', msg, 0, ord('A'), ord('B'), 0, 0, i % 4, 7, i, 10000 + i % 4096,
                         1 + i % 9, i, 0)
    elif kind == 5:
        struct.pack_into('<HBBIBB', msg, 0, 0x454F, 1, 2, i, 1, 0)
    rec = struct.pack('<QBBBBHHIIHHI', 1000 * i, comp, kind, 2, 0, 1 if kind == 5 else 0, i % 65536, i,
                      0x0A1E0002, 9001, 0, 7 if kind == 2 else 0) + bytes(msg)
    assert len(rec) == 64
    out += rec
open(f, 'wb').write(out)
PY
}
run() { timeout 30 "$TOOL" --fake-bar bar "$@"; }

N=20000
mkbar bar $ID $(printf '0x%04x0003' $MAJOR)
mkrecs recs $N $COMP

# 1. Identification: wrong ID, wrong VERSION family and an all-ones BAR are refused before any
#    LOG_DATA read; --expect-major overrides the family.
mkbar badid 0x12345678 $(printf '0x%04x0003' $MAJOR)
out=$(timeout 10 "$TOOL" --fake-bar badid --fake-fifo recs -o x 2>&1); rc=$?
[ $rc = 2 ] && grep -q 'is not' <<< "$out" && [ ! -s x ] && pass "wrong ID refused" || fail "wrong ID" "rc $rc: $out"
mkbar badver $ID 0x00050001
out=$(timeout 10 "$TOOL" --fake-bar badver --fake-fifo recs -o x 2>&1); rc=$?
[ $rc = 2 ] && grep -q 'VERSION 0x00050001 is not' <<< "$out" && pass "wrong VERSION family refused" || fail "wrong VERSION" "rc $rc: $out"
out=$(timeout 10 "$TOOL" --fake-bar badver --fake-fifo recs --expect-major 0x0005 -o x2 2>&1); rc=$?
[ $rc = 0 ] && [ "$(stat -c %s x2)" = $((N * 64)) ] && pass "--expect-major 0x0005 accepted" || fail "--expect-major" "rc $rc: $out"
mkbar ones 0xFFFFFFFF 0xFFFFFFFF
out=$(timeout 10 "$TOOL" --fake-bar ones 2>&1); rc=$?
[ $rc = 2 ] && grep -q 'all-ones' <<< "$out" && pass "all-ones BAR refused (link down)" || fail "all-ones" "rc $rc: $out"

# 2. Drain once: raw output is byte-identical, decode has one line per record, rc 0.
out=$(run --fake-fifo recs -o raw1 --decode 2> err1 > dec1); rc=$?
if [ $rc = 0 ] && cmp -s recs raw1 && [ "$(wc -l < dec1)" = $N ] && grep -q "$N records.*gaps 0" err1; then pass "drain: $N records byte-identical, $N decoded lines"
else fail "drain" "rc $rc, $(cat err1 | tail -1)"; fi
# record 4 is OE-in, record 2 OE-out (kind = (1, 5, 2, 0x40)[i % 4])
if [ $COMP = 1 ]; then IN='O enter   sym 0 B DAY 5@10004 user 7 tok 4'; OUTM='A accept  sym 2 B DAY 3@10002 user 7 tok 2 ref 2'
else IN='A accept  sym 0 B DAY 5@10004 user 7 tok 4 ref 4'; OUTM='O enter   sym 2 B DAY 3@10002 user 7 tok 2'; fi
! grep -q ' ? ' dec1 && grep -q "OE-in  $IN \[10.30.0.2:9001\]" dec1 \
  && grep -q "OE-out $OUTM \[10.30.0.2:9001\] lat 7 cyc" dec1 \
  && grep -q 'HDR    in  OE(454f) v2 count 1 seq 1 epoch 1' dec1 \
  && pass "decode: OE copies, peer, aux latency, header" || fail "decode" "$(sed -n 1,4p dec1)"

# 3. Records trickle in (7 per LOG_COUNT read) while --follow polls: nothing lost or duplicated.
out=$(run --fake-fifo recs --fake-visible 7 --follow --duration 1.5 --interval-us 10 -o raw2 2>&1); rc=$?
cmp -s recs raw2 && [ $rc = 0 ] && pass "trickle (7/read) with --follow: byte-identical" || fail "trickle" "rc $rc: $(tail -1 <<< "$out")"

# 4. FIFO full: every 100th record dropped. Warning, rc 1, and the output is exactly the surviving
#    records. LOG_DROPS counts all N/100 drops; log_seq shows one gap fewer, because the drop of the
#    very last record has no later record to reveal it (that is why LOG_DROPS is reported too).
out=$(run --fake-fifo recs --fake-drop-every 100 --fake-visible 50 --follow --duration 1.5 --interval-us 10 -o raw3 2>&1); rc=$?
python3 - <<'PY' > expect3
import sys
d = open('recs', 'rb').read()
sys.stdout.buffer.write(b''.join(d[i*64:(i+1)*64] for i in range(len(d)//64) if (i + 1) % 100 != 0))
PY
want=$((N / 100))
if [ $rc = 1 ] && cmp -s expect3 raw3 && grep -q "gaps $((want - 1)) ($((want - 1)) lost), LOG_DROPS 0 -> $want (+$want)" <<< "$out" && grep -q 'WARNING log_seq gap' <<< "$out"; then
  pass "drops: LOG_DROPS +$want, $((want - 1)) log_seq gaps (tail drop invisible), rc 1, survivors byte-identical"
else fail "drops" "rc $rc: $(tail -1 <<< "$out")"; fi

# 5. --batch 1 (one record per LOG_COUNT read).
run --fake-fifo recs --batch 1 -o raw4 > /dev/null 2>&1
cmp -s recs raw4 && pass "--batch 1: byte-identical" || fail "--batch 1" "differs"

# 6. Records of another component are flagged.
mkrecs other 100 3
out=$(run --fake-fifo other -o raw5 2>&1)
grep -q 'records of another component' <<< "$out" && pass "foreign component flagged" || fail "foreign component" "$out"

# 7. Optional: a real log of this component (e.g. exsim's), pushed through the fake FIFO.
if [ -n "$REAL" ]; then
  head -c $((64 * 200000)) "$REAL" > real
  n=$(( $(stat -c %s real) / 64 ))
  out=$(run --fake-fifo real --fake-visible 1000 --follow --duration 3 --interval-us 10 -o raw6 --decode 2>&1 > dec6); rc=$?
  bad=$(grep -c ' ? ' dec6)
  if cmp -s real raw6 && [ "$(wc -l < dec6)" = $n ] && [ "$bad" = 0 ]; then pass "real log: $n records byte-identical, all decoded"
  else fail "real log" "rc $rc, undecoded $bad: $(tail -1 <<< "$out")"; fi
fi

echo "$fails failed"
exit $fails
