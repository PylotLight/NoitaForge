#!/usr/bin/env python3
"""
events.py — NoitaForge POC: map FMOD Studio event paths to the FSB5 samples
they play, inside Noita's FEV banks.

The chain (documented by fuckula/rebank, verified against Noita's data):

  strings.bank STDT      GUID(16B) -> "event:/folder/name" path
  bank LISTEVTS/EVNT     EVTB body: [0x00] event GUID, [0x20] output/mixer track
                        GUID, [0x40] master track GUID
  bank LISTWAIS/WAIT     WAIB: [0x00] instrument GUID, [0x10] waveform GUID;
                        INST: [0x00] track GUID the instrument sits on
  bank LISTMUIS/MUIT     playlist instruments (same idea, multiple items)
  bank LISTWAVS/WAV      [0x00] waveform GUID, [0x14]>>16 = FSB5 sample index
                        (repeated index -> next FSB container)
  bank LISTEVIS/EVIT     nested events: EVIB[0x10] inner event GUID

  event path -> GUID -> EVTB -> track GUID -> WAIT/MUIT -> waveform GUID
             -> WAV -> (fsb index, sample index) -> FSB5 sample name

Usage:
  events.py list BANK.bank...                 events per bank + sample counts
  events.py show BANK.bank... "event:PATH"    samples an event plays
  events.py find PATTERN                      search event paths (all banks)
  events.py extract BANK.bank... "event:PATH" -o DIR
"""
import argparse
import os
import struct
import sys

import fsb5lib

STRINGS_DEFAULT = "/Users/lochy/Library/Application Support/noitaforge/game/data/audio/Desktop/Master Bank.strings.bank"


def read_varint(buf, off):
    w = struct.unpack_from('<H', buf, off)[0]
    off += 2
    if w & 0x8000:
        w2 = struct.unpack_from('<H', buf, off)[0]
        off += 2
        return ((w & 0x7FFF) | (w2 << 15)), off
    return w, off


def read_array(buf, off):
    """Studio reader array: varint n (raw>>1), u16 elemSize once, n*es bytes."""
    w, off = read_varint(buf, off)
    n = w >> 1
    if n == 0:
        return [], off
    es = struct.unpack_from('<H', buf, off)[0]
    off += 2
    end = off + es * n
    if end > len(buf):
        raise ValueError('array overrun')
    return [buf[off + es * i:off + es * (i + 1)] for i in range(n)], end


def guid_str(raw):
    d1, d2, d3 = struct.unpack('<IHH', raw[:8])
    d4 = raw[8:16]
    return '{%08x-%04x-%04x-%s-%s}' % (d1, d2, d3, d4[:2].hex(), d4[2:].hex())


# ---------------------------------------------------------------- strings.bank

def parse_strings_bank(path):
    """GUID (16 raw bytes) -> path. Adapted from fuckula/rebank (parse_strings_bank)."""
    data = open(path, 'rb').read()
    stdt = None
    for p, cid, sz, typ in fsb5lib.walk_chunks(data, 12, len(data)):
        if cid == b'LIST' and typ == b'PROJ':
            for q, c2, s2, _ in fsb5lib.walk_chunks(data, p + 12, p + 8 + sz):
                if c2 == b'STDT':
                    stdt = data[q + 8:q + 8 + s2]
                    break
            break
    if stdt is None:
        raise ValueError('STDT chunk not found')
    off = 4
    nodes_raw, off = read_array(stdt, off)
    nodes = []
    for raw in nodes_raw:
        v1, v2 = struct.unpack('<II', raw[:8])
        nodes.append((v1 & 0xFFFFFF, v2 & 0xFFFFFF, (v2 >> 24) & 0xFF))
    guids_raw, off = read_array(stdt, off)
    guids = [bytes(raw[:16]) for raw in guids_raw]
    sl, off = read_varint(stdt, off)
    pool = stdt[off:off + sl]
    off += sl

    def u24_at(o):
        return stdt[o] | (stdt[o + 1] << 8) | (stdt[o + 2] << 16)

    mc = struct.unpack_from('<H', stdt, off)[0]
    off += 2 + mc * 3
    pc = struct.unpack_from('<H', stdt, off)[0]
    off += 2
    parents = [u24_at(off + 3 * i) for i in range(pc)]
    parents = [v if v != 0xFFFFFF else -1 for v in parents]
    out = {}
    for idx, (_so, cg, cc) in enumerate(nodes):
        if cc == 0 and idx != 0:
            segs, cur = [], idx
            while cur != -1:
                s_off = nodes[cur][0]
                if s_off != 0xFFFFFF and s_off < len(pool):
                    e = pool.find(b'\x00', s_off)
                    segs.append(pool[s_off:e].decode('utf-8', 'replace'))
                cur = parents[cur]
            if cg < len(guids):
                out[guids[cg]] = ''.join(reversed(segs))
    return out


# ---------------------------------------------------------------- bank events

class BankEvents:
    def __init__(self, path, strings):
        self.path = path
        self.bank = fsb5lib.parse_fev(open(path, 'rb').read())
        self.strings = strings
        d = self.bank['data']
        self.events = {}    # event guid -> {'path', 'tracks': [guids]}
        self.waits = []     # {'ig', 'wg', 'tg'}
        self.muits = []     # {'tg', 'items': [guids], 'guid'}
        self.wavs = []      # {'guid', 'index', 'fsb_hint'}
        self.evis = []      # (inner guid, track guid)
        self._parse()

    def _section(self, name):
        return self.bank['sections'].get(name, [])

    def _parse(self):
        d = self.bank['data']
        # events
        sec = self._section('LISTEVTS')
        if sec:
            p0, sz0 = sec[0]
            for p, cid, s, _ in fsb5lib.walk_chunks(d, p0 + 12, p0 + 8 + sz0):
                if cid == b'LIST' and _ == b'EVNT':
                    for q, c2, s2, _2 in fsb5lib.walk_chunks(d, p + 12, p + 8 + s):
                        if c2 == b'EVTB' and s2 >= 0x50:
                            body = d[q + 8:q + 8 + s2]
                            eg = body[0:16]
                            self.events[eg] = {
                                'path': self.strings.get(eg),
                                'tracks': [body[0x20:0x30], body[0x40:0x50]],
                            }
        # single instruments
        sec = self._section('LISTWAIS')
        if sec:
            p0, sz0 = sec[0]
            for p, cid, s, _ in fsb5lib.walk_chunks(d, p0 + 12, p0 + 8 + sz0):
                if cid == b'LIST' and _ == b'WAIT':
                    waib = inst = None
                    for q, c2, s2, _2 in fsb5lib.walk_chunks(d, p + 12, p + 8 + s):
                        if c2 == b'WAIB':
                            waib = d[q + 8:q + 8 + s2]
                        elif c2 == b'INST':
                            inst = d[q + 8:q + 8 + s2]
                    if waib and len(waib) >= 32:
                        self.waits.append({'ig': waib[0:16], 'wg': waib[16:32],
                                           'tg': inst[0:16] if inst and len(inst) >= 16 else None})
        # multi instruments (playlists)
        sec = self._section('LISTMUIS')
        if sec:
            p0, sz0 = sec[0]
            for p, cid, s, _ in fsb5lib.walk_chunks(d, p0 + 12, p0 + 8 + sz0):
                if cid == b'LIST' and _ == b'MUIT':
                    muib = plst = inst = None
                    for q, c2, s2, _2 in fsb5lib.walk_chunks(d, p + 12, p + 8 + s):
                        if c2 == b'MUIB':
                            muib = d[q + 8:q + 8 + s2]
                        elif c2 == b'PLST':
                            plst = d[q + 8:q + 8 + s2]
                        elif c2 == b'INST':
                            inst = d[q + 8:q + 8 + s2]
                    if plst:
                        try:
                            cnt_raw, plst_off = read_varint(plst, 8)
                            cnt = cnt_raw >> 1
                            items = [plst[plst_off + 2 + 20 * i:plst_off + 2 + 20 * i + 16]
                                     for i in range(cnt)]
                            self.muits.append({'tg': inst[0:16] if inst and len(inst) >= 16 else None,
                                               'items': items,
                                               'guid': muib[:16] if muib and len(muib) >= 16 else None})
                        except (struct.error, IndexError):
                            pass
        # waveform descriptors
        sec = self._section('LISTWAVS')
        if sec:
            p0, sz0 = sec[0]
            for p, cid, s, _ in fsb5lib.walk_chunks(d, p0 + 12, p0 + 8 + sz0):
                if cid == b'WAV ' and s >= 30:
                    b = d[p + 8:p + 8 + s]
                    self.wavs.append({'guid': b[0:16],
                                      'index': struct.unpack_from('<I', b, 20)[0] >> 16})
        # nested events
        sec = self._section('LISTEVIS')
        if sec:
            p0, sz0 = sec[0]
            for p, cid, s, _ in fsb5lib.walk_chunks(d, p0 + 12, p0 + 8 + sz0):
                if cid == b'LIST' and _ == b'EVIT':
                    evib = inst = None
                    for q, c2, s2, _2 in fsb5lib.walk_chunks(d, p + 12, p + 8 + s):
                        if c2 == b'EVIB':
                            evib = d[q + 8:q + 8 + s2]
                        elif c2 == b'INST':
                            inst = d[q + 8:q + 8 + s2]
                    if evib and inst and len(evib) >= 32 and len(inst) >= 16:
                        self.evis.append((evib[16:32], inst[0:16]))

    def samples_for_event(self, event_path, _depth=0, _seen=None):
        """-> list of (fsb_index, sample_index, sample_name_or_None).

        Follows nested events (EVIS instruments): an event whose track carries
        an event-instrument plays the inner event's samples too.
        """
        if _seen is None:
            _seen = set()
        eg = next((g for g, e in self.events.items() if e['path'] == event_path), None)
        if eg is None or eg in _seen or _depth > 4:
            return [] if eg else None
        _seen.add(eg)
        tracks = {t for t in self.events[eg]['tracks'] if t and t != b'\x00' * 16}
        # nested-event owners credit their instruments to the outer event
        out2ev = {}
        for g, e in self.events.items():
            for t in e['tracks']:
                if t and t != b'\x00' * 16:
                    out2ev[t] = g
        wg2wav = {}
        seen = {}
        for w in self.wavs:
            k = w['index']
            seen[k] = seen.get(k, 0) + 1
            wg2wav[w['guid']] = (seen[k] - 1, w['index'])
        ig2w = {w['ig']: w for w in self.waits}
        hits = set()

        def credit(tg, wg):
            if tg in tracks or out2ev.get(tg) == eg:
                rec = wg2wav.get(wg)
                if rec:
                    hits.add(rec)

        for w in self.waits:
            credit(w['tg'], w['wg'])
        for m in self.muits:
            for it in m['items']:
                w = ig2w.get(it)
                if w:
                    credit(m['tg'], w['wg'])
        # nested events played from this event's tracks
        for inner, tg in self.evis:
            if tg in tracks or out2ev.get(tg) == eg:
                inner_path = self.strings.get(inner)
                if inner_path:
                    for r in self.samples_for_event(inner_path, _depth + 1, _seen):
                        hits.add(r)
        # sample names from the FSB5s
        names = {}
        for fi, f in enumerate(self.bank['fsbs']):
            _h, samples = fsb5lib.parse_fsb5(self.bank['data'], f['offset'])
            for s in samples:
                names[(fi, s.index)] = s.name
        return sorted((fi, idx, names.get((fi, idx))) for fi, idx in hits)


# ---------------------------------------------------------------- CLI

def load_strings(path):
    return parse_strings_bank(path)


def cmd_list(args):
    strings = load_strings(args.strings)
    for p in args.banks:
        be = BankEvents(p, strings)
        named = sum(1 for e in be.events.values() if e['path'])
        print(f"== {os.path.basename(p)}: {len(be.events)} events ({named} named), "
              f"{len(be.waits)} instruments, {len(be.wavs)} waveforms, {len(be.muits)} playlists")
        for eg, e in sorted(be.events.items(), key=lambda kv: kv[1]['path'] or ''):
            if e['path'] and e['path'].startswith('event:/'):
                n = len(be.samples_for_event(e['path']) or [])
                print(f"   {e['path']:60s} -> {n} samples")


def cmd_show(args):
    strings = load_strings(args.strings)
    for p in args.banks:
        be = BankEvents(p, strings)
        hits = be.samples_for_event(args.event)
        if hits is None:
            continue
        print(f"== {os.path.basename(p)}: {args.event}")
        for fi, idx, name in hits:
            print(f"   fsb[{fi}] sample #{idx}: {name}")


def cmd_find(args):
    strings = load_strings(args.strings)
    seen = set()
    for p in args.banks:
        be = BankEvents(p, strings)
        for eg, e in be.events.items():
            if e['path'] and args.pattern.lower() in e['path'].lower() and e['path'] not in seen:
                seen.add(e['path'])
                n = len(be.samples_for_event(e['path']) or [])
                print(f"   {e['path']:60s} ({os.path.basename(p)}) -> {n} samples")


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('--strings', default=STRINGS_DEFAULT)
    sub = ap.add_subparsers(dest='cmd', required=True)
    for name in ('list', 'show', 'find'):
        sp = sub.add_parser(name)
        sp.add_argument('banks', nargs='+')
        if name in ('show',):
            sp.add_argument('event')
            sp.add_argument('--quiet', action='store_true')
        if name == 'find':
            sp.add_argument('pattern')
        sp.set_defaults(fn={'list': cmd_list, 'show': cmd_show, 'find': cmd_find}[name])
    args = ap.parse_args()
    args.fn(args)


if __name__ == '__main__':
    main()