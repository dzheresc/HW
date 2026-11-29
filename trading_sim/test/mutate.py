#!/usr/bin/env python3
# mutate.py: apply one targeted corruption to a trading_sim log set, for test_simcheck.sh.
#   mutate.py IN_DIR OUT_DIR MUTATION      (files: exsim.log trsim.log flow.log md.log)
import os, shutil, struct, sys
src, dst, mut = sys.argv[1], sys.argv[2], sys.argv[3]
os.makedirs(dst, exist_ok=True)
for f in os.listdir(src): shutil.copy(os.path.join(src, f), dst)
def load(n): b = open(os.path.join(dst, n), 'rb').read(); return [bytearray(b[i:i+64]) for i in range(0, len(b), 64)]
def save(n, recs, renumber=True):
    if renumber:
        for i, r in enumerate(recs): struct.pack_into('<I', r, 16, i + 1)
    open(os.path.join(dst, n), 'wb').write(b''.join(bytes(r) for r in recs))
kind = lambda r: r[9]
code = lambda r: struct.unpack_from('<H', r, 12)[0]
mtype = lambda r: chr(r[32])
def first(recs, pred):
    for i, r in enumerate(recs):
        if pred(r): return i
    raise SystemExit('mutation target not found')
if mut == 'dup_fill':          # the trader counts one fill twice
    t = load('trsim.log'); i = first(t, lambda r: kind(r) == 0x01 and mtype(r) == 'E'); t.insert(i + 1, bytearray(t[i])); save('trsim.log', t)
elif mut == 'missing_fill':    # a fill the exchange sent never reached the trader
    t = load('trsim.log'); i = first(t, lambda r: kind(r) == 0x01 and mtype(r) == 'E'); del t[i]; save('trsim.log', t)
elif mut == 'lost_md_add':     # the exchange's MD is missing an 'A'
    e = load('exsim.log'); i = first(e, lambda r: kind(r) == 0x03 and mtype(r) == 'A'); del e[i]; save('exsim.log', e)
elif mut == 'crossed':         # a crossed top of book (and so an L3 mismatch)
    e = load('exsim.log'); i = first(e, lambda r: kind(r) == 0x03 and mtype(r) == 'Q' and (r[33] & 3) == 3)
    bid, ask = struct.unpack_from('<I', e[i], 40)[0], struct.unpack_from('<I', e[i], 48)[0]
    struct.pack_into('<I', e[i], 40, ask + 1); save('exsim.log', e)
elif mut == 'md_seq':          # the exchange skips MD sequence numbers
    e = load('exsim.log'); i = first(e, lambda r: kind(r) == 0x05 and code(r) == 2 and struct.unpack_from('<H', r, 32)[0] == 0x444D and (r[41] & 1) == 0 and struct.unpack_from('<I', r, 36)[0] > 10)
    did = struct.unpack_from('<H', e[i], 14)[0]
    for r in e:
        if kind(r) == 0x05 and struct.unpack_from('<H', r, 14)[0] == did: struct.pack_into('<I', r, 36, struct.unpack_from('<I', r, 36)[0] + 5)
    save('exsim.log', e)
elif mut == 'pos_limit':       # a position past max_pos
    t = load('trsim.log'); i = first(t, lambda r: kind(r) == 0x20 and code(r) == 3); struct.pack_into('<i', t[i], 20, 1000); save('trsim.log', t)
elif mut == 'lost_record':     # a log record dropped (log_seq gap)
    t = load('trsim.log'); del t[len(t) // 2]; save('trsim.log', t, renumber=False)
elif mut == 'socket_drop':     # the client's kernel socket dropped datagrams
    m = load('md.log'); r = bytearray(m[-1]); r[9] = 0x30; struct.pack_into('<H', r, 12, 12); struct.pack_into('<I', r, 20, 3); m.append(r); save('md.log', m)
else:
    raise SystemExit('unknown mutation ' + mut)
