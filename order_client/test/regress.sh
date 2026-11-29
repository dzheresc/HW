#!/bin/bash
# regress.sh - oec regression tests against oec-stub on localhost (no exchange needed).
# Usage: test/regress.sh [build dir]   (default: build next to this script's parent)
# Each case starts its own stub on its own port pair, so sessions never leak between cases.
# Exit code: number of failed cases.
B=${1:-$(cd "$(dirname "$0")/.." && pwd)/build}
OEC=$B/oec
STUB=$B/oec-stub
W=$(mktemp -d "${TMPDIR:-/tmp}/oec-regress.XXXXXX")
trap 'kill $(jobs -p) 2>/dev/null; rm -rf "$W"' EXIT
cd "$W" || exit 1
fails=0
port=19200

pass() { echo "PASS  $1"; }
fail() { echo "FAIL  $1: $2"; fails=$((fails + 1)); }

# start_stub ARGS...: starts a stub on a new port pair; sets OP (OE port), MP (MD port), SPID.
start_stub() {
  port=$((port + 2))
  OP=$port
  MP=$((port + 1))
  "$STUB" --port "$OP" --md-port "$MP" "$@" > stub.out 2> stub.err &
  SPID=$!
  sleep 0.2
}
# stop_stub: prints the stub's resting order count.
stop_stub() {
  kill -TERM "$SPID" 2>/dev/null
  wait "$SPID" 2>/dev/null
  sed -n 's/^resting //p' stub.out
}
oec() { timeout 30 "$OEC" --host 127.0.0.1 --port "$OP" --md-port "$MP" --log "${LOG:-cl.log}" "$@"; }

# 1. Numbers are decimal: a leading zero is not octal (review MEDIUM 1).
start_stub
printf 'side,symbol,qty,price,tif\nB,0,010,010100,DAY\nS,0,3,0x2774,DAY\n' > oct.csv
out=$(oec batch oct.csv 2>&1)
if grep -q 'B DAY 10@10100(' <<< "$out" && grep -q 'S DAY 3@10100(' <<< "$out"; then pass "decimal parsing (010 = 10, 0x2774 = 10100)"
else fail "decimal parsing" "$(grep '^->' <<< "$out")"; fi
out=$(oec buy 0 010@010100 2>&1)
grep -q '10@10100(' <<< "$out" && pass "decimal parsing on the command line" || fail "decimal parsing CLI" "$out"
oec buy 0 1@1x2 > /dev/null 2>&1; [ $? -eq 2 ] && pass "trailing junk rejected" || fail "trailing junk" "accepted"
stop_stub > /dev/null

# 2. A late 'A' (after --timeout) is canceled at once; nothing rests after flow (MEDIUM 2, 3).
start_stub --delay-every 7 --delay-ms 400
out=$(oec flow --rate 300 --duration 2 --timeout 150 --seed 1 2>&1); rc=$?
rest=$(stop_stub)
late=$(sed -n "s/^flow: \([0-9]*\) late 'A's.*/\1/p" <<< "$out")
if [ "$rc" = 0 ] && [ "$rest" = 0 ] && [ "${late:-0}" -gt 0 ]; then pass "late 'A' canceled on arrival ($late late, 0 resting)"
else fail "late 'A'" "rc $rc, resting $rest, late ${late:-0}; $(tail -3 <<< "$out")"; fi

# 3. Cleanup loops until nothing is open: orders sent but unacked when cleanup starts (MEDIUM 3).
start_stub --delay-every 2 --delay-ms 300
out=$(oec flow --rate 400 --duration 0.5 --timeout 1000 --seed 2 2>&1); rc=$?
rest=$(stop_stub)
if [ "$rc" = 0 ] && [ "$rest" = 0 ] && grep -q 'cleanup: done, nothing open' <<< "$out"; then pass "cleanup covers orders acked during cleanup"
else fail "cleanup loop" "rc $rc, resting $rest; $(tail -3 <<< "$out")"; fi

# 4. A 'J' (not 'R') to a cancel keeps the order tracked; it is retried and canceled (LOW).
#    The stub rejects the first cancel of every 3rd ref (a transient 'W').
start_stub --reject-first-cancel 3
out=$(oec flow --rate 300 --duration 1.5 --seed 3 2>&1); rc=$?
rest=$(stop_stub)
rej=$("$OEC" log-dump cl.log 2>/dev/null | grep -c 'cancel-rejected')
if [ "$rc" = 0 ] && [ "$rest" = 0 ] && [ "$rej" -gt 0 ]; then pass "cancel 'J' 'W' keeps the order ($rej rejects, 0 resting)"
else fail "cancel J W" "rc $rc, resting $rest, rejects $rej; $(tail -3 <<< "$out")"; fi

# 4b. Cancels that always fail: bounded cleanup with a clear report and rc 1.
start_stub --reject-all-cancels
out=$(oec flow --rate 300 --duration 0.5 --seed 4 2>&1); rc=$?
rest=$(stop_stub)
if [ "$rc" = 1 ] && grep -q 'cleanup incomplete' <<< "$out" && [ "$rest" -gt 0 ]; then pass "stuck cancels: bounded cleanup, reported, rc 1 ($rest rest)"
else fail "stuck cancels" "rc $rc, resting $rest; $(tail -2 <<< "$out")"; fi

# 5. The MD port is exclusive: a second listener fails loudly (LOW).
start_stub
oec md --duration 2 --quiet > md1.out 2>&1 &
M1=$!
sleep 0.3
out=$(oec md --duration 1 --quiet 2>&1); rc=$?
wait $M1
stop_stub > /dev/null
if [ "$rc" != 0 ] && grep -q 'in use' <<< "$out"; then pass "second md listener refused"
else fail "md port exclusive" "rc $rc: $out"; fi

# 6. batch is paced by default (10k msg/s) and gets every answer (LOW).
start_stub
python3 -c "
import sys
print('side,symbol,qty,price,tif')
for i in range(3000): print('B,%d,1,%d,DAY' % (i % 4, 10000 + i % 4096))" > big.csv
t0=$(date +%s%N)
out=$(oec batch big.csv --quiet 2>&1); rc=$?
ms=$(( ($(date +%s%N) - t0) / 1000000 ))
stop_stub > /dev/null
if [ "$rc" = 0 ] && grep -q 'A 3000 ' <<< "$out" && [ "$ms" -ge 280 ]; then pass "batch paced: 3000 orders in $ms ms, 3000 A"
else fail "batch pacing" "rc $rc, $ms ms: $(tail -1 <<< "$out")"; fi

# 7. A snapshot between an event's L3 and its 'Q' is not a mismatch (LOW).
start_stub --split-md
oec md --check --duration 2.5 --quiet > md.out 2>&1 &
M1=$!
sleep 0.3
oec flow --rate 300 --duration 1.5 --seed 5 --quiet > /dev/null 2>&1
wait $M1; mrc=$?
stop_stub > /dev/null
if [ "$mrc" = 0 ] && grep -q 'L3 mismatches 0' md.out; then pass "split MD around a snapshot: no false mismatch"
else fail "split MD" "rc $mrc: $(tail -1 md.out)"; fi

# 8. Basics still work: buy, IOC, cancel, reject.
start_stub
o1=$(oec buy 0 10@10100 2>&1); r1=$?
ref=$(sed -n 's/.*A accept.* ref \([0-9]*\) .*/\1/p' <<< "$o1")
o2=$(oec sell 1 5@10100 --ioc 2>&1); r2=$?
o3=$(oec cancel 0 "$ref" 2>&1); r3=$?
o4=$(oec cancel 0 "$ref" 2>&1); r4=$?
stop_stub > /dev/null
if [ "$r1$r2$r3$r4" = 0001 ] && grep -q 'reason I' <<< "$o2" && grep -q 'reason U' <<< "$o3" && grep -q 'reason R' <<< "$o4"; then
  pass "buy / IOC / cancel / cancel-unknown"
else fail "basics" "rc $r1$r2$r3$r4"; fi

# 9. --seed repeats the run: same orders and tokens (stub answers at once, low rate) (LOW).
seq_of() { "$OEC" log-dump "$1" --kind 2 2>/dev/null | grep 'OE-out  O' | sed 's/^[0-9]* //; s/ \[.*//' | cut -c24-; }
start_stub
LOG=s1.log oec flow --rate 100 --duration 1 --seed 42 --quiet > /dev/null 2>&1
stop_stub > /dev/null
start_stub
LOG=s2.log oec flow --rate 100 --duration 1 --seed 42 --quiet > /dev/null 2>&1
stop_stub > /dev/null
n1=$(seq_of s1.log | wc -l)
if [ "$n1" -gt 50 ] && diff <(seq_of s1.log) <(seq_of s2.log) > /dev/null; then pass "--seed 42 twice: identical $n1 orders (prices, sizes, tokens)"
else fail "seed determinism" "$n1 orders, diff: $(diff <(seq_of s1.log) <(seq_of s2.log) | head -2)"; fi

# 10. The first response carries the request latency in aux (log-dump "lat N ns").
start_stub
LOG=lat.log oec buy 0 1@10100 > /dev/null 2>&1
stop_stub > /dev/null
if "$OEC" log-dump lat.log 2>/dev/null | grep -q 'A accept.* lat [0-9]* ns'; then pass "aux latency on the first response"
else fail "aux latency" "$("$OEC" log-dump lat.log 2>/dev/null | grep 'OE-in' | head -1)"; fi

# 11. A sequenced MD datagram with count = 0 (not a snapshot): no out-of-bounds read, no seq change.
#     Run with OEC_MD=build/oec-asan (inside hw-cxx:1) to have ASan check the read.
start_stub
MDBIN=${OEC_MD:-$OEC}
timeout 10 "$MDBIN" --md-port "$((MP + 100))" --log md0.log md --check --duration 1.2 > md0.out 2>&1 &
M1=$!
sleep 0.3
python3 - "$((MP + 100))" <<'PY'
import socket, struct, sys, time
port = int(sys.argv[1])
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
def dg(seq, msgs, flags=0):
    ts = time.time_ns() & ((1 << 48) - 1)
    h = struct.pack('<HBBIBB', 0x444D, len(msgs), 2, seq, 1, flags) + ts.to_bytes(6, 'little')
    s.sendto(h + b''.join(msgs), ('127.0.0.1', port))
def q(sym):  # empty top of book
    return struct.pack('<BBHHHIIIIQ', ord('Q'), 0, 0, sym, 0, 0, 0, 0, 0, 0)
dg(1, [q(0)]); dg(2, []); dg(2, [q(1)]); dg(3, [])
PY
wait $M1; mrc=$?
stop_stub > /dev/null
if [ "$mrc" = 0 ] && grep -q '2 messages.* 0 gaps.* 0 backwards' md0.out && ! grep -q 'ERROR: AddressSanitizer\|runtime error' md0.out; then
  pass "count=0 sequenced MD datagram ($( [ -n "$OEC_MD" ] && echo ASan || echo plain))"
else fail "count=0 MD" "rc $mrc: $(grep -m2 -E 'md:|Sanitizer|runtime error' md0.out)"; fi

echo "$fails failed"
exit $fails
