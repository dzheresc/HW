#!/usr/bin/env python3
# test_layout.py SIMCHECK: simcheck on hand-made logs in the FPGA/spec record layouts (protocol.md, architecture.md):
# trader 0x10 fired (peer_ip = fv, peer_port = side << 8 | symbol, msg = the order), 0x20/1 param (peer_ip = id,
# peer_port = symbol, aux = value), 0x20/3 position (peer_ip = position s32, peer_port = symbol, aux = qty), OE copies,
# and the K7 t2t aux in cycles (--t2t-scale k7 = 6.4 ns). Checks the decoded values, then that a wrong position is
# caught. Exit 0 = PASS.
import os, struct, subprocess, sys, tempfile
sc = sys.argv[1]
def rec(comp, kind, code=0, peer_ip=0, peer_port=0, aux=0, msg=b'', ts=1000):
    return struct.pack('<QBBBBHHIIHHI', ts, comp, kind, 0, 0, code, 0, 0, peer_ip, peer_port, 0, aux) + msg.ljust(32, b'\0')
def order(side, sym, token, px, qty):   # 'O' IOC
    return struct.pack('<BBBBHHIII', ord('O'), ord(side), 1, 0, sym, 100, token, px, qty) + b'\0' * 12
def execd(side, liq, sym, user, token, px, qty, ref, match, leaves):
    return struct.pack('<BBBBHHIIIIII', ord('E'), ord(side), ord(liq), 0, sym, user, token, px, qty, ref, match, leaves)
def md_add(side, sym, ref, px, qty):
    return struct.pack('<BBHHHIIII', ord('A'), ord(side), 0, sym, 0, ref, px, qty, 0) + struct.pack('<Q', 900)
def md_exec(side, sym, ref, px, qty, match):
    return struct.pack('<BBHHHIIII', ord('E'), ord(side), 0, sym, 0, ref, px, qty, match) + struct.pack('<Q', 1000)
def write(path, recs):
    with open(path, 'wb') as f:
        for i, r in enumerate(recs):
            b = bytearray(r); struct.pack_into('<I', b, 16, i + 1); f.write(b)
def run(d, pos):
    write(f'{d}/ex.log', [
        rec(1, 0x03, msg=md_add('S', 0, 0x4000, 12050, 3)),
        rec(1, 0x02, peer_ip=0x0A1E0002, peer_port=9002, msg=execd('S', 'A', 0, 2, 55, 12050, 3, 0x4000, 1, 0)),
        rec(1, 0x02, peer_ip=0x0A140001, peer_port=9200, msg=execd('B', 'R', 0, 100, 1, 12050, 3, 0x8001, 1, 0)),
        rec(1, 0x03, msg=md_exec('S', 0, 0x4000, 12050, 3, 1))])
    o = order('B', 0, 1, 12050, 3)
    write(f'{d}/tr.log', [
        rec(2, 0x20, 1, peer_ip=4, peer_port=0, aux=10),                       # max_pos[0] = 10
        rec(2, 0x10, 1, peer_ip=12060, peer_port=(ord('B') << 8) | 0, aux=3, msg=o),  # fired, fv 12060
        rec(2, 0x02, aux=640, msg=o),                                          # order out, t2t 640 cycles
        rec(2, 0x01, msg=execd('B', 'R', 0, 100, 1, 12050, 3, 0x8001, 1, 0)),  # its fill
        rec(2, 0x20, 3, peer_ip=pos & 0xFFFFFFFF, peer_port=0, aux=3)])        # position
    return subprocess.run([sc, '--t2t-scale', 'k7', f'{d}/ex.log', f'{d}/tr.log'], capture_output=True, text=True)
ok = True
with tempfile.TemporaryDirectory() as d:
    r = run(d, 3)
    for want in ['sym 0: pos 3 (max |pos| 3, max_pos 10), realised edge buy 30 sell 0', 'tick-to-trade (ns): n 1  min 4096',
                 'PASS: 0']:
        if want not in r.stdout: print('FAIL layout: missing', repr(want)); ok = False
    if r.returncode != 0: print('FAIL layout: exit', r.returncode); ok = False
    r = run(d, 4)
    if r.returncode != 1 or 'position = exchange fills' not in r.stdout.split('invariants')[0]:
        print('FAIL layout: a wrong position was not caught'); ok = False
print('PASS layout: spec-layout records decoded (pos 3, edge +30, t2t 640 cycles = 4096 ns); wrong position caught' if ok else 'FAIL layout')
sys.exit(0 if ok else 1)
