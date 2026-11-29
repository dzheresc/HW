#!/bin/bash
# test_trsim.sh TRSIM: trsim's OE-response seq rule (protocol.md "Received OE responses"), with crafted datagrams to
# its OE port: in order, duplicate (behind by 1), wrapped duplicate (behind by 260, across 2^32), restart (behind by
# 2000: resync and deliver), gap (ahead), an epoch change (expect 1 again), and an early restart (seq 1 while
# behind: restart, not duplicate). Needs python3. Exit 0 = PASS.
set -u
TR=$1
T=$(mktemp -d /tmp/test_trsim.XXXXXX)
PORT=19200
mkfifo "$T/ctl"
( "$TR" --src-port $PORT --md-bind 127.0.0.1:19101 --port 19000 --log "$T/tr.log" --quiet < "$T/ctl" > "$T/out" 2>&1 ) &
exec 3>"$T/ctl"
sleep 0.3
python3 - "$PORT" <<'P'
import socket, struct, sys, time
port = int(sys.argv[1])
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
def send(seq, epoch, n=1):
    body = b''
    for _ in range(n):
        m = bytearray(32); m[0] = ord('C'); m[1] = ord('I'); struct.pack_into('<HHI', m, 4, 0, 100, 4242); body += bytes(m)
    s.sendto(struct.pack('<HBBIBB', 0x454F, n, 2, seq & 0xFFFFFFFF, epoch, 0) + b'\0' * 6 + body, ('127.0.0.1', port))
    time.sleep(0.02)
send(1, 1); send(2, 1, 2)          # in order: expected becomes 4
send(3, 1)                         # behind by 1: duplicate, dropped
send(4 - 260, 1)                   # behind by 260 (wraps below 0): duplicate, dropped
send(4, 1)                         # in order: expected 5
send(5 - 2000, 1)                  # behind by 2000: restart, resync to this one, delivered (expected 5 - 1999)
send(5 - 1999 + 10, 1)             # ahead by 10: gap, delivered
send(1, 2)                         # new epoch: seq 1 is in order
send(2, 2)                         # in order: expected 3
send(2, 2)                         # behind by 1: duplicate
send(1, 2)                         # back at 1 while behind: an early restart, resynced and delivered
send(1, 2)                         # now seq 1 again is behind by 1 but still seq 1: restart again (not a duplicate)
P
sleep 0.2; echo quit >&3; exec 3>&-; wait
python3 - "$T/tr.log" <<'P'
import struct, sys
r = open(sys.argv[1], 'rb').read()
got = []
for i in range(len(r) // 64):
    k, code = r[64*i+9], struct.unpack_from('<H', r, 64*i+12)[0]
    if k == 0x30 and code >= 0x0119: got.append(hex(code))
    if k == 0x01: got.append('in')    # an OE response message delivered to the strategy
want = ['in', 'in', 'in', '0x119', '0x119', 'in', '0x11f', 'in', '0x11a', 'in', 'in', 'in', '0x119',
        '0x11f', 'in', '0x11f', 'in']
print('got ', ' '.join(got)); print('want', ' '.join(want))
print('PASS' if got == want else 'FAIL'); sys.exit(0 if got == want else 1)
P
RC=$?
rm -rf "$T"
exit $RC
