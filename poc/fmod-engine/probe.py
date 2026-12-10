#!/usr/bin/env python3
"""Probe Noita's FEV banks: chunk tree + embedded FSB5 headers. Research scratch."""
import struct, sys, os

def walk(data, start, end):
    p = start
    while p + 8 <= end:
        cid = data[p:p+4]
        sz = struct.unpack('<I', data[p+4:p+8])[0]
        typ = data[p+8:p+12] if cid == b'LIST' else None
        yield p, cid, sz, typ
        p += 8 + sz + (sz & 1)

def probe(path):
    d = open(path, 'rb').read()
    print(f"== {os.path.basename(path)}  {len(d):,} bytes")
    assert d[:4] == b'RIFF' and d[8:12] == b'FEV ', 'not FEV'
    fmt_sz = struct.unpack('<I', d[16:20])[0]
    print(f"  FMT payload: {d[20:20+fmt_sz].hex()}  (fmt_version u32 @{20} = {struct.unpack('<I', d[20:24])[0]} = 0x{struct.unpack('<I', d[20:24])[0]:x})")
    top = list(walk(d, 12, len(d)))
    print("  top chunks:", [(c.decode('latin1'), s) for _, c, s, _ in top])
    for p, cid, sz, typ in top:
        if cid == b'LIST' and typ == b'PROJ':
            secs = {}
            for q, c2, s2, t2 in walk(d, p+12, p+8+sz):
                key = (c2 + (t2 or b'')).decode('latin1')
                secs.setdefault(key, []).append((q, s2))
            print("  PROJ sections:", {k: [s for _, s in v] for k, v in secs.items()})
            # SNDH: table of (offset u32, size u32)?
            for q, s2 in secs.get('SNDH', []):
                h = d[q+8:q+8+s2]
                n = (s2 - 4) // 8
                print(f"  SNDH @ {q}: {n} entries")
                for i in range(min(n, 8)):
                    off, size = struct.unpack('<II', h[4+8*i:12+8*i])
                    magic = d[off:off+4] if off < len(d) else b'?'
                    if magic == b'FSB5':
                        ver, ns, ssh, snt, sdata, atype = struct.unpack('<6I', d[off+4:off+28])
                        print(f"    snd[{i}] off={off:#x} size={size:#x} FSB5 ver={ver} nsounds={ns} hdrsize={ssh} nametable={snt} data={sdata} audiotype={atype}")
                    else:
                        print(f"    snd[{i}] off={off:#x} size={size:#x} magic={magic!r}")
                if n > 8: print(f"    ... {n-8} more")
    print()

for p in sys.argv[1:]:
    probe(p)