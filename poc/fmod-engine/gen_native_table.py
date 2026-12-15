#!/usr/bin/env python3
"""
gen_native_table.py - NoitaForge POC: emit the resolver table consumed by
the native backend skeleton (runtime/fmod_native.c) from Noita's banks.

    gen_native_table.py TABLE_OUT BANKDIR...

TABLE_OUT is a TSV file (scratch output, never committed: it is derived
from game banks). One line per record, tab-separated fields:

  EVENT\tbank\tpath\tlen_ms\tmin\tmax\tsnap\tmax_instances\tsteal_mode\tcooldown
      (max_instances = EVTB u50 concurrent-instance cap, INT_MAX when
      unlimited; steal_mode = EVTB u_b, 0 fail-new / 1 unlimited /
      2 steal oldest / 3 steal quietest; cooldown = EVTB f_c minimum
      seconds between successful Starts of the description. Oracle-pinned
      in docs/AUDIO-POC.md pass 10; trailing fields may be absent in old
      tables, where the native parser defaults to unlimited.)
  PARAM\teventpath\tname\tfullpath\tid1hex\tid2hex\tmin\tmax\tdef\ttype\tdescflags\tseek_up\tseek_down
  SEG\teventpath\tupper\tlower\tpos_samples\ttempo
  MARKER\teventpath\tpos_samples\tname\tlength[\tpriority\tlo\thi]
  USERPROPF\teventpath\tname\tvalue
  USERPROPS\teventpath\tname\tvalue
  CLIP\teventpath\tpos\tlen\tbank\tfsb\tsample\tcond1\tcond2\tweight\tgroup\tiguidhex\tlayer\tloop
      cond = id1hex,id2hex,lo,hi (INST tail tag-17 GUID + range pair,
      identified by the parameter's spooky ID) or "-"
      weight/group (pass 6): playlist-origin clips emit one CLIP line
      per candidate sample with the item weight and a group id shared
      by the candidates of one clip site; the native backend picks
      weighted-random within a group per Start. Standalone clips
      emit weight 1 / group 0 (pass 7 normalization). The trailing
      instrument GUID (pass 7) keys the instrument's PROP entries
      (CTRL/CURV controllers and MODB modulators on the clip).
      layer/loop (pass 11): layer 0 marks timeline clips; layer > 0
      marks PMLB parameter-sheet layer clips (spawned/stopped by the
      runtime's continuous sheet evaluation, never Start-gated),
      loop=1 when the flattened target timeline carries a TRNB
      track (layer retriggers on natural end while its condition
      holds). Trailing fields absent in pre-pass-11 tables parse
      as 0/0.
  SHEETSNP\teventpath\tlayer\tcond1\tcond2\tsnappath
      (pass 11: parameter-sheet layer targeting a snapshot; the
      snapshot's sends/lowpass/DSP register on the owner instance
      while the condition holds on its finalvalues.)
  SCATDEF\teventpath\tidx\tminint\tmaxint\tmaxconc\tprob\tpos\tlen
      (pass 11: SPIB scatterer on this event's timeline; its child
      candidate CLIP lines carry layer=-idx. The runtime spawns a
      weighted-random child every uniform[minint,maxint] seconds
      (each expiry gated by prob percent, SPIB gate5e) while the
      parent timeline position is inside [pos,pos+len). maxconc is
      SPIB u_a, carried but not enforced in v1 - oracle timing
      shows air_whoosh running ~5 concurrent children at u_a=2,
      so u_a is not a hard concurrency cap.)
  BUS\teventpath\tbuspath[\troute_db[\tsend_guid]]
      named bus for the event: EVTB slot-3 (IBSB) nested GUID resolved
      through the strings bank (bus:/game_sfx, bus:/music, bus:/Ui,
      bus:/music_intro_etc, bus:/ambient, or bus:/ for master).
      Snapshots have a zero slot 3 and emit no BUS line.
  NESTEDCLIP\teventpath\tpos\tlen\ttargetpath\ttargetguidhex
  NSEG\teventpath\ttargetguidhex\tupper\tlower\tpos_samples\ttempo
      (nested timeline tempo segments; needed because unnamed internal
      nested targets like intro/00's have no EVENT/SEG records)
  EVENTMBUS\teventpath\tslot1hex\tslot3hex\tslot4hex[\ta1fxhex...] (pass 7: EVTB
      slot 1 = SNAB GUID for snapshots, slot 3 = IBSB, slot 4 = MBUS;
      keys MODB/PROP attachment resolution in the runtime)
  MODB\tg1hex\tg2hex\tua\ttype\tuc\tfloats (pass 7; type 0 carries
      11 floats: 10 file floats + gated; type 1 carries 1 float)
  PROP\townerguidhex\tkey\th1\th2\tmapguidhex\tctrlguids\tmodbguids
      (pass 7; "-" for empty GUID lists, comma-joined otherwise;
      a1 = CTRL GUIDs, a2 = MODB g1 GUIDs)
  CTRL\tguidhex\ttargetguidhex\tcurvehex\tprop
  CURV\tguidhex\t(w0hex\ty\ttan\tw3) per knot, tab-separated
  MAP\tguidhex\t(x\ty) per knot, tab-separated
  SEFB\tguidhex\ttargetguidhex\tf\tflag
  SNAB\tguidhex\tua\tflag\tub\tf\t(key\tsefbhex\tu\tf) per entry
  CTRO\tpmlbownhex\tparamguidhex\tcurvguidhex
      (pass 7 tail section: raw modulator/controller graph records,
      sorted by GUID key; the runtime resolves attachment)
  GBUSNEST\tgbusownhex\tnestedhex (pass 8: GBUS own -> parent guid;
      events resolve GBUS-owned PROP entries by matching the nested
      MBUS guid against EVTB slot 4)

descflags are the FMOD-visible FMOD_STUDIO_PARAMETER_DESCRIPTION flags
the oracle reports (0 for game params, 3 = READONLY|AUTOMATIC for the
automatic Distance params), NOT the raw PRMB u32: every type-0 param
reports 0 and every type-1 reports 3 across all 987 oracle events,
and no Noita parameter is GLOBAL. seek_up/seek_down are PRMB floats
4/5: measured against the oracle, finalvalue seeks toward the target
at seek_up units/s when rising and seek_down when falling (0 in a
direction means snap); see docs/AUDIO-POC.md pass 5.

CLIP lines resolve TLNB instruments to FSB5 samples: WAIT waveform
GUIDs through WAV (fsb, sample) with events.py's counting rule,
MUIT/SPIT playlists to all candidate samples with their weights
(pass 5 picked the highest-weight item deterministically; pass 6
emits the group and the backend picks weighted-random per Start,
as stock FMOD does), EVIT nested events flattened recursively with EVIB
parameter assignments seeding inner INST-tail gates. NESTEDCLIP
lines keep the unflattened nesting for nested-beat callbacks.

Event paths come from the strings bank, lengths/min/max/parameters from
the resolver graph, tempo segments and markers from TLNB, user
properties from EVTB. Parameter IDs are synthesized with
chunks.guid_to_param_id (DLL 0x100b7c40) and must equal the stored EVTB
pairs - the resolver check verifies this independently.
"""
import collections
import glob
import os
import struct
import sys

import chunks
import resolver


prop_key0 = {}  # pass 17: PROP owner (bytes) -> key0 CTRL guids, filled by the record collector


class ClipResolver:
    """Instrument GUID -> (bank, fsb, sample) plus INST-tail conditions,
    and EVIT nesting. Per-bank maps are built with events.py's WAV
    counting rule ((seen-1, index>>16) -> (fsb, sample)), verified
    against the FSB5 name tables on every bank in pass 5."""

    def __init__(self, banks, r):
        self.r = r
        self.wait_wg = {}    # ig -> (bank, waveform guid)
        self.playlist = {}   # ig -> [(wait ig, weight)]
        self.spib = {}       # scatterer ig -> SPIB fields (pass 11)
        self.sample_wig = {} # (bank,fsb,sample) -> wait ig (pass 13)
        self.evit = {}       # ig -> (target guid, [(key, param guid, value)])
        self.wav_loc = {}    # waveform guid -> (bank, fsb, sample idx)
        import fsb5lib
        for path in banks:
            bn = os.path.basename(path)
            data = open(path, 'rb').read()
            bank = fsb5lib.parse_fev(data)
            seen = {}
            # WAV descriptors: LISTWAVS items are bare 'WAV ' chunks.
            for p0, sz0 in bank['sections'].get('LISTWAVS', []):
                for p, cid, sz, _t in fsb5lib.walk_chunks(data, p0 + 12, p0 + 8 + sz0):
                    if cid == b'WAV ' and sz >= 24:
                        body = data[p + 8:p + 8 + sz]
                        wg = body[0:16]
                        idx = struct.unpack_from('<I', body, 20)[0] >> 16
                        seen[idx] = seen.get(idx, 0) + 1
                        self.wav_loc.setdefault(wg, (bn, seen[idx] - 1, idx))
            for ch in resolver._lists(data, bank, 'LISTWAIS', b'WAIT'):
                waib = ch[b'WAIB'][0]
                if len(waib) >= 32:
                    self.wait_wg.setdefault(waib[0:16], (bn, waib[16:32]))
            for sec, lt in (('LISTMUIS', b'MUIT'), ('LISTSPIS', b'SPIT')):
                for ch in resolver._lists(data, bank, sec, lt):
                    head = ch.get(b'MUIB') or ch.get(b'SPIB')
                    if not head or b'PLST' not in ch:
                        continue
                    pl = chunks.parse_plst(ch[b'PLST'][0])
                    self.playlist.setdefault(head[0][:16], list(pl['items']))
                    if head is ch.get(b'SPIB') and b'SPIB' in ch:
                        sp = chunks.parse_spib(ch[b'SPIB'][0])
                        self.spib.setdefault(sp['own_guid'], sp)
            for ch in resolver._lists(data, bank, 'LISTEVIS', b'EVIT'):
                ev = chunks.parse_evib(ch[b'EVIB'][0])
                self.evit.setdefault(ev['own_guid'],
                                     (ev['target_guid'], list(ev['params'])))
        for wig, loc in self.wav_loc.items():
            self.sample_wig.setdefault(loc, wig)

    def inst_cond(self, ig):
        """(param guid, lo, hi) from the instrument's INST tagged tail
        (tag 17 GUID + following range pair), or None."""
        ent = self.r.inst_by_guid.get(ig)
        if not ent:
            return None
        tail = ent[1].get('tail') or []
        pg = None
        for tag, val in tail:
            if (tag & 0xff) == 17:
                pg = val
            elif (tag & 0xff) == 32 and pg is not None:
                return (pg, val[0], val[1])
        return None

    def clip_gain_db(self, ig, wig, parent=True):
        """INST f80 (per-clip volume dB): clip instrument plus
        candidate instrument gains sum (pass 21: MUIT playlist
        instruments carry their own f80, e.g. step_gravel -28.5 dB,
        which candidate-only gain missed entirely). Pass 30: SPIB
        scatterer candidates pass parent=False (the SPIT generator
        gain is not applied to spawned children; gold measured
        +10.9 dB hot with it included)."""
        def f80(g):
            ent = self.r.inst_by_guid.get(g) if g else None
            return ent[1]['f80'] if ent else 0.0
        return (f80(ig) if parent else 0.0) + (f80(wig) if wig != ig else 0.0)

    def cond_str(self, cond, seeded):
        """Format a runtime condition, or b'?' sentinel handled by caller:
        returns ('drop',) when a seeded value fails the gate, ('static',)
        when it passes, else the formatted cond string."""
        if cond is None:
            return None
        pg, lo, hi = cond
        if seeded is not None and pg in seeded:
            return ('static',) if lo <= seeded[pg] <= hi else ('drop',)
        i1, i2 = chunks.guid_to_param_id(pg)
        return '%08x,%08x,%r,%r' % (i1, i2, lo, hi)

    def resolve(self, ig):
        """-> ('sample', bank, fsb, sample) | ('nested', target_guid, params) | None"""
        if ig in self.wait_wg:
            bn, wg = self.wait_wg[ig]
            loc = self.wav_loc.get(wg)
            return ('sample',) + loc if loc else None
        if ig in self.playlist:
            items = self.playlist[ig]
            if not items:
                return None
            # Highest weight wins (ties: first); documented v1 choice.
            wig = max(range(len(items)), key=lambda i: items[i][1])
            return self.resolve(items[wig][0])
        if ig in self.evit:
            tg, params = self.evit[ig]
            return ('nested', tg, params)
        return None

    def resolve_all(self, ig, depth=0):
        """-> ('samples', [(bank, fsb, sample, weight)...], from_playlist)
        | ('nested', target_guid, params) | None

        Playlist instruments expand to every candidate sample with
        product weights through nested playlists (pass 6 weighted
        pick). A playlist item that resolves nested falls back to the
        pass-5 highest-weight single resolution for the whole clip;
        that case does not occur in Noita's banks (all 2,969 playlist
        items resolve to samples)."""
        if ig in self.wait_wg:
            bn, wg = self.wait_wg[ig]
            loc = self.wav_loc.get(wg)
            return ('samples', [(loc[0], loc[1], loc[2], 1.0, ig)], False) if loc else None
        if ig in self.playlist:
            out = []
            for wig, w in self.playlist[ig]:
                sub = self.resolve_all(wig, depth + 1) if depth < 8 else None
                if sub is None:
                    continue
                if sub[0] == 'nested':
                    r = self.resolve(ig)
                    if r is None:
                        return None
                    if r[0] == 'nested':
                        return r
                    return ('samples', [(r[1], r[2], r[3], 1.0, ig)], False)
                out.extend((b, f, s, w * sw, wig2) for b, f, s, sw, wig2 in sub[1])
            return ('samples', out, True) if out else None
        if ig in self.evit:
            tg, params = self.evit[ig]
            return ('nested', tg, params)
        return None


def _props_in_list(body):
    """PROP records from a LIST/PRPS body (type fourcc already checked)."""
    import struct as _st
    out = []
    off = 4
    while off + 8 <= len(body):
        cid = body[off:off + 4]
        sz = _st.unpack_from('<I', body, off + 4)[0]
        if cid == b'PROP':
            out.append(chunks.parse_prop(body[off + 8:off + 8 + sz]))
        off += 8 + sz
        if sz == 0:
            break
    return out


def collect_raw(banks, r, lines, stats):
    """Pass 7 tail: raw MODB/PROP/CTRL/CURV/MAP/SEFB/SNAB/CTRO records.

    Mirrors runtime/fmodbank.c's stored records (every body occurrence,
    sorted by GUID key within each kind) so the C-vs-Python TSV parity
    check of pass 6 covers the modulator graph too. Attachment
    (PROP owner -> MODB/CTRL -> target chain) is resolved by the
    runtime from EVENTMBUS + these records, not here.
    """
    import fsb5lib
    recs = collections.defaultdict(list)  # kind -> [(sortkey, line)]
    _ctro_seen = set()
    sends = {}
    bypassed = set()

    def add(kind, key, line):
        recs[kind].append((key, line))

    for path in banks:
        data = open(path, 'rb').read()
        bank = fsb5lib.parse_fev(data)
        for ch in resolver._lists(data, bank, 'LISTBEFX', b'BEFF'):
            effect = chunks.parse_befb(ch[b'BEFB'][0])
            if effect['flag']:
                bypassed.add(effect['own_guid'])
        for ch in resolver._lists(data, bank, 'LISTMODS', b'MODU'):
            m = chunks.parse_modb(ch[b'MODB'][0])
            if m['type'] == 0:
                fl = '\t'.join('%r' % v for v in m['floats'] + [m['gated']])
            elif m['type'] == 1:
                fl = '%r' % m['f']
            elif m['type'] == 2:
                fl = '\t'.join('%r' % v for v in m['floats']) + '\t%d' % m['flag']
            else:
                fl = '\t'.join('%r' % v for v in m['floats'])
            line = 'MODB\t%s\t%s\t%d\t%d\t%d\t%s' % (
                m['g1'].hex(), m['g2'].hex(), m['ua'], m['type'], m['uc'], fl)
            add('modb', (m['g1'].hex(), m['g2'].hex()), line)
            stats['modbs'] += 1
        for sec, kind in (('LISTCTRS', b'CTRL'), ('LISTCRVS', b'CURV')):
            for p0, sz0 in bank['sections'].get(sec, []):
                for p, cid, s, _t in resolver._items(data, p0 + 12, p0 + 8 + sz0):
                    if cid != kind:
                        continue
                    body = data[p + 8:p + 8 + s]
                    if kind == b'CTRL':
                        c = chunks.parse_ctrl(body)
                        line = 'CTRL\t%s\t%s\t%s\t%d' % (
                            c['guid'].hex(), c['target_guid'].hex(),
                            c['curve_guid'].hex(), c['property_index'])
                        add('ctrl', (c['guid'].hex(),), line)
                        stats['ctrls'] += 1
                    else:
                        c = chunks.parse_curv(body)
                        knots = '\t'.join('%08x\t%r\t%r\t%d' % (w0, y, tan, w3)
                                          for (w0, y, tan, w3) in c['knots'])
                        line = 'CURV\t%s\t%s' % (c['guid'].hex(), knots)
                        add('curv', (c['guid'].hex(),), line)
                        stats['curvs'] += 1
        for p0, sz0 in bank['sections'].get('LISTMPGS', []):
            for p, cid, s, _t in fsb5lib.walk_chunks(data, p0 + 12, p0 + 8 + sz0):
                if cid == b'MAP ':
                    mp = chunks.parse_map(data[p + 8:p + 8 + s])
                    knots = '\t'.join('%r\t%r' % (x, y) for (x, y) in mp['knots'])
                    add('map', (mp['guid'].hex(),),
                        'MAP\t%s\t%s' % (mp['guid'].hex(), knots))
                    stats['maps'] += 1
        for ch in resolver._lists(data, bank, 'LISTSEFX', b'SEFF'):
            if b'SEFB' in ch:
                srec = chunks.parse_sefb(ch[b'SEFB'][0])
                sends.setdefault(srec['guid'], srec)
                add('sefb', (srec['guid'].hex(),),
                    'SEFB\t%s\t%s\t%r\t%d' % (srec['guid'].hex(),
                                              srec['target_guid'].hex(),
                                              srec['f'], srec['flag']))
                stats['sefbs'] += 1
        for ch in resolver._lists(data, bank, 'LISTSNAS', b'SNAP'):
            if b'SNAB' in ch:
                srec = chunks.parse_snab(ch[b'SNAB'][0])
                ents = '\t'.join('%d\t%s\t%d\t%r' % (k, g.hex(), u, f)
                                 for (k, g, u, f) in srec['entries'])
                add('snab', (srec['guid'].hex(),),
                    'SNAB\t%s\t%d\t%d\t%d\t%r%s' % (
                        srec['guid'].hex(), srec['ua'], srec['flag'],
                        srec['ub'], srec['f'],
                        ('\t' + ents) if ents else ''))
                stats['snabs'] += 1
        for ch in resolver._lists(data, bank, 'LISTPMLS', b'PMLO'):
            if b'PMLB' not in ch:
                continue
            pm = chunks.parse_pmlb(ch[b'PMLB'][0])
            # First-wins by PMLB own GUID across banks, matching the
            # C parser's deduplicated pmlb table (pass 7 parity).
            if pm['own_guid'] in _ctro_seen:
                continue
            _ctro_seen.add(pm['own_guid'])
            for cg in (chunks.parse_ctro(ch[b'CTRO'][0]) if b'CTRO' in ch else []):
                add('ctro', (pm['own_guid'].hex(), cg.hex()),
                    'CTRO\t%s\t%s\t%s' % (pm['own_guid'].hex(),
                                         pm['param_guid'].hex(), cg.hex()))
                stats['ctros'] += 1
        # PROP attachment records, owner = item head GUID.
        prop_secs = [
            ('LISTGBSS', b'GBUS', b'GBSB'), ('LISTMBSS', b'MBUS', b'MBSB'),
            ('LISTRBSS', b'RBUS', b'RBSB'), ('LISTIBSS', b'IBUS', b'IBSB'),
            ('LISTSEFX', b'SEFF', b'SEFB'), ('LISTSNAS', b'SNAP', b'SNAB'),
            ('LISTWAIS', b'WAIT', b'WAIB'), ('LISTMUIS', b'MUIT', b'MUIB'),
            ('LISTEVIS', b'EVIT', b'EVIB'), ('LISTSPIS', b'SPIT', b'SPIB'),
        ]
        for sec, lt, head in prop_secs:
            for ch in resolver._lists(data, bank, sec, lt):
                if head not in ch:
                    continue
                owner = ch[head][0][0:16]
                for lb in ch.get(b'LIST', []):
                    if not lb or lb[:4] != b'PRPS':
                        continue
                    for pr in _props_in_list(lb):
                        a1 = ','.join(g.hex() for g in pr['a1']) or '-'
                        a2 = ','.join(g.hex() for g in pr['a2']) or '-'
                        line = 'PROP\t%s\t%d\t%d\t%d\t%s\t%s\t%s' % (
                            owner.hex(), pr['key'], pr['h1'], pr['h2'],
                            pr['guid'].hex(), a1, a2)
                        add('prop', (owner.hex(), pr['key']), line)
                        if pr['key'] == 0:
                            prop_key0.setdefault(owner, []).extend(pr['a1'])
                        stats['props'] += 1
    # Pass 7: bus-string GUIDs and BEFB -> owning named bus (runtime
    # snapshot-send resolution). Dedup first-wins by GUID.
    seen_str = set()
    for g, p in sorted(r.path_by_guid.items()):
        if p.startswith('bus:/') and g not in seen_str:
            seen_str.add(g)
            add('strguid', (g.hex(),), 'STRGUID\t%s\t%s' % (g.hex(), p))
    stats['strguids'] = len(seen_str)
    befb_bus = {}
    buses = {}
    gbus_nest = {}  # GBUS own -> nested (parent) guid (pass 8)
    for path in banks:
        data = open(path, 'rb').read()
        bank = fsb5lib.parse_fev(data)
        for sec, lt, sbk in (('LISTGBSS', b'GBUS', b'GBSB'), ('LISTMBSS', b'MBUS', b'MBSB'),
                             ('LISTRBSS', b'RBUS', b'RBSB'), ('LISTIBSS', b'IBUS', b'IBSB')):
            for ch in resolver._lists(data, bank, sec, lt):
                if sbk not in ch or b'BUS ' not in ch:
                    continue
                sb = chunks.parse_gbsb(ch[sbk][0])
                bus = chunks.parse_bus(ch[b'BUS '][0])
                own = sb['own_guid']
                buses.setdefault(own, bus)
                if sec == 'LISTGBSS' and own not in gbus_nest:
                    gbus_nest[own] = sb['nested_guid']
                for arr in (bus['a1'], bus['a2'], bus['a3']):
                    for bg in arr:
                        if bg in r.befb_by_guid and bg not in befb_bus:
                            befb_bus[bg] = (own, sb['nested_guid'], sec)
    ev_by_mbus = {}
    for guid, pth in r.path_by_guid.items():
        ev = r.evtb_by_guid.get(guid)
        if ev:
            ev_by_mbus.setdefault(ev['guids'][4], pth)
    for bg, (own, nested, sec) in sorted(befb_bus.items()):
        buspath = ''
        if sec == 'LISTMBSS':
            ep = ev_by_mbus.get(own)
            if ep:
                ev = r.evtb_by_guid.get(r.guid_by_path[ep])
                if ev and any(ev['guids'][3]) and ev['guids'][3] in r.ibsb_nested:
                    buspath = r.path_by_guid.get(r.ibsb_nested[ev['guids'][3]], '')
            if not buspath:
                ownpath = r.path_by_guid.get(own, '')
                if ownpath.startswith('bus:/'):
                    buspath = ownpath
        else:
            # GBUS/RBUS chains: the effect's bus is the owner's own named
            # path when it has one (bus:/reverb, bus:/music, ...), else
            # the nested parent (pass 8: reverb returns resolved to
            # bus:/ via the parent before this fix).
            ownpath = r.path_by_guid.get(own, '')
            if ownpath.startswith('bus:/'):
                buspath = ownpath
            else:
                buspath = r.path_by_guid.get(nested, '')
        if buspath:
            # PMEF typed entries: strings carry no numeric value (the C
            # parser emits 0, keeping param alignment); bools are 0/1.
            def _num(v):
                if isinstance(v, bool):
                    return int(v)
                return v if isinstance(v, (int, float)) else 0
            vals = ''.join('\t%r' % (_num(v),) for v in r.befb_by_guid[bg][1])
            add('befb', (bg.hex(),), 'BEFBUS\t%s\t%d\t%s%s' % (
                bg.hex(), r.befb_by_guid[bg][0], buspath, vals))
            stats['befbs'] += 1
    # Pass 19: static master-bus (bus:/) effect chain, in bank order.
    _mb = r.mbus_by_guid.get(r.guid_by_path.get('bus:/'))
    stats['mchain'] = 0
    if _mb:
        def _num2(v):
            if isinstance(v, bool):
                return int(v)
            return v if isinstance(v, (int, float)) else 0
        for _arr in ('a1', 'a2', 'a3'):
            for _bg in _mb.get(_arr, []):
                _fx = r.befb_by_guid.get(_bg)
                if not _fx or _bg in bypassed:
                    continue
                _vals = ''.join('\t%r' % (_num2(v),) for v in _fx[1])
                lines.append('MCHAIN\t%d\t%d%s' % (stats['mchain'], _fx[0], _vals))
                stats['mchain'] += 1
    for own, nested in sorted(gbus_nest.items()):
        add('gbusnest', (own.hex(),), 'GBUSNEST\t%s\t%s' % (own.hex(), nested.hex()))
        stats['gbusnests'] += 1
    for kind in ('modb', 'prop', 'ctrl', 'curv', 'map', 'sefb', 'snab', 'ctro', 'strguid', 'befb', 'gbusnest'):
        for _key, line in sorted(recs[kind], key=lambda kv: kv[0]):
            lines.append(line)
    return buses, sends


def main(argv):
    if len(argv) < 3:
        print(__doc__)
        return 2
    out_path, bank_args = argv[1], argv[2:]
    banks = []
    for a in bank_args:
        banks.extend(sorted(glob.glob(os.path.join(a, '*.bank'))
                            if os.path.isdir(a) else [a]))
    r = resolver.Resolver(banks)
    # bank basename per event GUID: which bank file carries the EVTB
    bank_of = {}
    import fsb5lib
    for path in banks:
        data = open(path, 'rb').read()
        bank = fsb5lib.parse_fev(data)
        for ch in resolver._lists(data, bank, 'LISTEVTS', b'EVNT'):
            e = chunks.parse_evtb(ch[b'EVTB'][0])
            # EVTB bodies repeat across banks (Master Bank carries a copy
            # of each); the first bank in sorted order wins, matching the
            # resolver's setdefault behaviour.
            bank_of.setdefault(e['guids'][0], os.path.basename(path))
    cr = ClipResolver(banks, r)

    group_counter = [0]
    scat_counter = [0]  # per-top-event scatterer index (reset in main loop)

    def chain_ctrls(ig, mbus_guid):
        # Pass 17: GBUS-chain key0 busctrl GUIDs for a clip voice:
        # INST nested_guid -> GBUS (collect its key0 ctrls) -> parent
        # GBUS ... until the event MBUS (whose ctrls stay event-global).
        ent = r.inst_by_guid.get(ig)
        if not ent or not mbus_guid:
            return []
        cur = ent[1].get('nested_guid')
        out = []
        seen = set()
        for _ in range(8):
            if not cur or cur in seen:
                break
            seen.add(cur)
            for cg in prop_key0.get(cur, []):
                if cg not in out:
                    out.append(cg)
            gb = r.gbus_by_guid.get(cur)
            if not gb:
                break
            parent = gb[0]
            if parent == mbus_guid:
                break
            cur = parent
        return out

    def chain_pair_db(ig, mbus_guid):
        # Pass 20: summed GBUS pair_a (dB) over the same chain walk
        # as chain_ctrls (INST nested -> GBUS parents until MBUS;
        # the MBUS pair rides the EVENT busgain, excluded here).
        ent = r.inst_by_guid.get(ig)
        if not ent or not mbus_guid:
            return 0.0
        cur = ent[1].get('nested_guid')
        total = 0.0
        seen = set()
        for _ in range(8):
            if not cur or cur in seen:
                break
            seen.add(cur)
            gb = r.gbus_by_guid.get(cur)
            if gb:
                if not bound_ctrls.intersection(prop_key0.get(cur, ())):
                    total += gb[1].get('pair_a', 0.0)
                parent = gb[0]
                if parent == mbus_guid:
                    break
                cur = parent
                continue
            # Intermediate MBUS (nested-event routing): its pair is
            # a gain on this clip's path; the event MBUS pair rides
            # EVENT busgain instead. The C walk continues via SbRec
            # parents; both stop at the event MBUS.
            mb = r.mbus_by_guid.get(cur)
            if mb is not None and cur != mbus_guid and not bound_ctrls.intersection(prop_key0.get(cur, ())):
                total += mb.get('pair_a', 0.0)
            break
        return total

    def emit_route(lines, ig, parents, mbus_guid):
        # Nested events still feed their enclosing EVIB instruments.
        route = (ig,) + parents
        ctrls = [c for g in route for c in chain_ctrls(g, mbus_guid)]
        gain = sum(chain_pair_db(g, mbus_guid) for g in route)
        for parent in parents:
            volume = prop_key0.get(parent, ())
            if bound_ctrls.intersection(volume):
                ctrls.extend(volume)
            elif parent in r.inst_by_guid:
                gain += r.inst_by_guid[parent][1]['f80']
        if ctrls:
            lines.append('CLIPBUS\t%s' % ','.join(c.hex() for c in ctrls))
        lines.append('CLIPPAIR\t%r' % gain)
        # Pass 37: sheet-layer window curves (PMLB CTRO prop==4 targeting a
        # sheet instrument in the route), sorted canonically like the C
        # emitter (fmodbank.c emit_clipbus).
        sgs = set()
        for parent in route:
            for own in sheet_owner.get(parent, ()):
                for cg in by_sheet.get(own, ()):
                    info = ctrl_map.get(cg)
                    if info and info[0] == parent and info[1] == 4:
                        sgs.add(cg)
        for cg in sorted(sgs):
            lines.append('SHEETGAIN\t%s' % cg.hex())

    def emit_clips(top_path, info, lines, stats, offset=0, seeded=None,
                   outer_conds=(), seen=frozenset(), depth=0,
                   sheet_layer=0, sheet_loop=0, sheet_box=None,
                   mbus_guid=None, parents=()):
        for clip in info['clips']:
            ig = clip['guid']
            pos = offset + clip['position']
            if ig in cr.spib and depth == 0 and offset == 0 and not sheet_layer:
                # Pass 11 scatterer: runtime spawns children on its
                # interval timer (SCATDEF), not at Start. Candidates
                # are the scatterer's playlist samples at layer=-idx.
                sp = cr.spib[ig]
                scat_counter[0] += 1
                sidx = scat_counter[0]
                lines.append('SCATDEF\t%s\t%d\t%r\t%r\t%d\t%r\t%d\t%d\t%s' % (
                    top_path, sidx, sp['pair_a'], sp['pair_b'], sp['u_a'],
                    sp['gate5e'], clip['position'], clip['length'], ig.hex()))
                stats['scatters'] += 1
                sres = cr.resolve_all(ig)
                if sres is None or sres[0] != 'samples':
                    stats['clip_unresolved'] += 1
                    continue
                for bn2, fsb_i, samp_i, wt, wig2 in sres[1]:
                    lines.append('CLIP\t%s\t%d\t%d\t%s\t%d\t%d\t-\t-\t%r\t%d\t%s\t%d\t%d\t%r' % (
                        top_path, 0, 0, bn2, fsb_i, samp_i, wt, 0, ig.hex(),
                        -sidx, 0, cr.clip_gain_db(ig, wig2, parent=False)))
                    # Pass 40: key22-carrying scatterers push themselves as
                    # parent route (mirrors C emitter; gold has no key22).
                    emit_route(lines, ig, parents + ((ig,) if ig in prop22_owners else ()), mbus_guid)
                    stats['clips'] += 1
                    stats['sheet_clips'] += 1
                continue
            cond = cr.inst_cond(ig)
            res = cr.resolve_all(ig)
            if res is None:
                stats['clip_unresolved'] += 1
                continue
            if res[0] == 'nested':
                _k, tg, params = res
                tpath = r.path_by_guid.get(tg, '')
                # The nested-beat event GUID FMOD reports is the target
                # event's EVTB slot-2 (timeline) GUID (oracle intro/00:
                # ev=3c4b486b-ed69-4181 = guids[2] of the unnamed target,
                # not its EVTB slot-0 GUID). Emit that as the clip GUID.
                tg_ev = r.evtb_by_guid.get(tg)
                nguid = tg_ev['guids'][2] if tg_ev else tg
                if depth == 0:
                    lines.append('NESTEDCLIP\t%s\t%d\t%d\t%s\t%s' % (
                        top_path, pos, clip['length'], tpath, nguid.hex()))
                    stats['nestedclips'] += 1
                    # Tempo segments of the nested timeline, keyed by GUID:
                    # unnamed internal targets (e.g. intro/00's) have no
                    # EVENT/SEG records of their own in the table.
                    tinfo0 = r.event_info_by_guid(tg)
                    if tinfo0 and tinfo0['timeline']:
                        for (_g, upper, lower, spos, tempo) in tinfo0['timeline']['beats']:
                            lines.append('NSEG\t%s\t%s\t%d\t%d\t%d\t%r' % (
                                top_path, nguid.hex(), upper, lower, spos, tempo))
                            stats['nsegs'] += 1
                if tg in seen or depth > 4:
                    stats['nested_dropped'] += 1
                    continue
                tinfo = r.event_info_by_guid(tg)
                if tinfo is None:
                    stats['nested_dropped'] += 1
                    continue
                seed2 = dict(seeded or {})
                for _key, pg, val in params:
                    seed2[pg] = val
                emit_clips(top_path, tinfo, lines, stats, offset=pos,
                           seeded=seed2,
                           outer_conds=outer_conds + ((cond,) if cond else ()),
                           seen=seen | {tg}, depth=depth + 1,
                           sheet_layer=sheet_layer, sheet_loop=sheet_loop,
                           sheet_box=sheet_box, mbus_guid=mbus_guid, parents=(ig,) + parents)
                # Pass 13: a nested target may itself be sheet-only
                # (e.g. lantern/_destroy -> collision/glass): walk its
                # sheet layers too, EVIB-seeded, or it voices nothing.
                emit_sheet_walk(top_path, tinfo, lines, stats,
                                outer_conds=outer_conds + ((cond,) if cond else ()),
                                seeded=seed2, seen=seen | {tg},
                                layer_box=sheet_box, mbus_guid=mbus_guid, parents=(ig,) + parents)
                continue
            _k, candidates, from_playlist = res
            conds = []
            drop = False
            # pass 30: ancestor conds format unseeded (their scope is
            # above this nesting level); only the own cond sees seeds
            for c in list(outer_conds):
                s = cr.cond_str(c, None)
                if s == ('drop',):
                    drop = True
                    break
                if s is None or s == ('static',):
                    continue
                conds.append(s)
            if not drop and cond:
                s = cr.cond_str(cond, seeded)
                if s == ('drop',):
                    drop = True
                elif s is None or s == ('static',):
                    pass
                else:
                    conds.append(s)
            if drop:
                stats['clip_gated_drop'] += 1
                continue
            cond1 = conds[0] if conds else '-'
            cond2 = conds[1] if len(conds) > 1 else '-'
            if from_playlist:
                stats['playlist_clips'] += 1
                group_counter[0] += 1
                gid = group_counter[0]
            for bn2, fsb_i, samp_i, wt, wig2 in candidates:
                # Pass 7: always emit weight/group + instrument GUID
                # (standalone clips: weight 1, group 0). Pass 11 adds
                # sheet layer id + loop flag (0/0 for timeline clips).
                lines.append('CLIP\t%s\t%d\t%d\t%s\t%d\t%d\t%s\t%s\t%r\t%d\t%s\t%d\t%d\t%r' % (
                    top_path, pos, clip['length'], bn2, fsb_i, samp_i,
                    cond1, cond2, wt if from_playlist else 1.0,
                    gid if from_playlist else 0, ig.hex(),
                    sheet_layer, sheet_loop, cr.clip_gain_db(ig, wig2)))
                if not sheet_layer and ig in r.inst_by_guid:
                    inst = r.inst_by_guid[ig][1]
                    offset_frames = 0 if from_playlist else inst['u_b0']
                    if offset_frames or inst['f94']:
                        lines[-1] += '\t%d\t%.9g' % (offset_frames, inst['f94'])
                emit_route(lines, ig, parents, mbus_guid)
                stats['clips'] += 1
                if sheet_layer:
                    stats['sheet_clips'] += 1
                if conds:
                    stats['clips_cond'] += 1

    def emit_sheet_walk(top_path, info, lines, stats, outer_conds=(),
                        seeded=None, seen=frozenset(), layer_box=None,
                        mbus_guid=None, parents=()):
        """Pass 11: PMLB parameter-sheet layers for one event.

        Sheet instruments are not on any timeline: stock spawns each
        layer while its INST-tail parameter condition holds on the
        owner's finalvalue (oracle-pinned continuous evaluation,
        docs/AUDIO-POC.md pass 11). Sample layers flatten to CLIP
        lines with layer>0 (runtime-managed, never Start-gated like
        timeline clips); snapshot-target layers emit SHEETSNP.
        Loop flag: the flattened target event's timeline carries a
        TRNB track (liquid_flow layers retrigger on end; explosion
        layers, trackless, play once)."""
        if layer_box is None:
            layer_box = [0]
        for sg in info['evtb']['param_sheets']:
            pm = r.pmlb_by_own.get(sg)
            if not pm:
                continue
            for ig in pm['instruments']:
                layer_box[0] += 1
                layer = layer_box[0]
                cond = cr.inst_cond(ig)
                all_conds = list(outer_conds) + ([cond] if cond else [])
                res = cr.resolve_all(ig)
                if res is None:
                    stats['sheet_unresolved'] += 1
                    continue
                if res[0] == 'nested':
                    _k, tg, params = res
                    tpath = r.path_by_guid.get(tg, '')
                    if tpath.startswith('snapshot:/'):
                        conds = []
                        drop = False
                        for ci_, c in enumerate(all_conds):
                            s = cr.cond_str(c, seeded if (cond and ci_ == len(all_conds) - 1) else None)
                            if s == ('drop',):
                                drop = True
                                break
                            if s is None or s == ('static',) or not isinstance(s, str):
                                continue
                            conds.append(s)
                        if drop:
                            stats['clip_gated_drop'] += 1
                            continue
                        lines.append('SHEETSNP\t%s\t%d\t%s\t%s\t%s' % (
                            top_path, layer,
                            conds[0] if conds else '-',
                            conds[1] if len(conds) > 1 else '-',
                            tpath))
                        stats['sheetsnaps'] += 1
                        continue
                    tinfo = r.event_info_by_guid(tg)
                    if tinfo is None or tg in seen:
                        stats['sheet_unresolved'] += 1
                        continue
                    seed2 = dict(seeded or {})
                    for _key, pg, val in params:
                        seed2[pg] = val
                    loop = 1 if r.tracks_by_tl.get(tinfo['evtb']['guids'][2]) else 0
                    emit_clips(top_path, tinfo, lines, stats, offset=0,
                               seeded=seed2, outer_conds=tuple(all_conds),
                               seen=seen | {tg}, depth=1,
                               sheet_layer=layer, sheet_loop=loop,
                               mbus_guid=mbus_guid, parents=(ig,) + parents)
                    if tinfo['timeline'] is not None:
                        _sm = 'SHEETMASTER\t%s\t%d\t%s' % (
                            top_path, layer, tinfo['evtb']['guids'][4].hex())
                        # Pass 50: sheet-master MBUS PAN (type 27, last wins).
                        _mbus = r.mbus_by_guid.get(tinfo['evtb']['guids'][4])
                        _pan = None
                        if _mbus:
                            for _arr in ('a1', 'a2', 'a3'):
                                for _fg in _mbus.get(_arr, []):
                                    _bt = r.befb_by_guid.get(_fg)
                                    if _bt and _bt[0] == 27 and len(_bt[1]) >= 14:
                                        _pan = (_bt[1][12], _bt[1][13], int(_bt[1][11]))
                        if _pan is not None:
                            _sm += '\t%r\t%r\t%d' % _pan
                        lines.append(_sm)
                    emit_sheet_walk(top_path, tinfo, lines, stats,
                                    outer_conds=tuple(all_conds),
                                    seeded=seed2, seen=seen | {tg},
                                    layer_box=layer_box, mbus_guid=mbus_guid, parents=(ig,) + parents)
                    continue
                _k, candidates, from_playlist = res
                conds = []
                drop = False
                for ci_, c in enumerate(all_conds):
                    # pass 30: ancestor conds unseeded; sheet cond seeded
                    s = cr.cond_str(c, seeded if (cond and ci_ == len(all_conds) - 1) else None)
                    if s == ('drop',):
                        drop = True
                        break
                    if s is None or s == ('static',):
                        continue
                    conds.append(s)
                if drop:
                    stats['clip_gated_drop'] += 1
                    continue
                cond1 = conds[0] if conds else '-'
                cond2 = conds[1] if len(conds) > 1 else '-'
                if from_playlist:
                    stats['playlist_clips'] += 1
                    group_counter[0] += 1
                    gid = group_counter[0]
                for bn2, fsb_i, samp_i, wt, wig2 in candidates:
                    lines.append('CLIP\t%s\t%d\t%d\t%s\t%d\t%d\t%s\t%s\t%r\t%d\t%s\t%d\t%d\t%r' % (
                        top_path, 0, 0, bn2, fsb_i, samp_i,
                        cond1, cond2, wt if from_playlist else 1.0,
                        gid if from_playlist else 0, ig.hex(),
                        layer, 0, cr.clip_gain_db(ig, wig2)))
                    emit_route(lines, ig, parents, mbus_guid)
                    stats['clips'] += 1
                    stats['sheet_clips'] += 1
                    if conds:
                        stats['clips_cond'] += 1

    # Pass 20: MBUS pair_a IS emitted as gain (pass 14's revert was
    # confounded by the pass-17 release/busctrl bugs; bench-grouped
    # ratios scale with pair_a exactly as a gain predicts - see
    # GBUSPAIR note in collect_raw).
    def bus_gain_db(info):
        owner = info['evtb']['guids'][4]
        if prop_key0.get(owner):
            return 0.0
        _b = r.mbus_by_guid.get(owner)
        return _b['pair_a'] if _b else 0.0

    lines = []
    stats = collections.Counter()
    buses, sends = collect_raw(banks, r, lines, stats)
    by_sheet = collections.defaultdict(set)
    ctrl_map = {}
    for line in lines:
        if line.startswith('CTRO\t'):
            _, sheet, _, ctrl = line.split('\t')
            by_sheet[bytes.fromhex(sheet)].add(bytes.fromhex(ctrl))
        elif line.startswith('CTRL\t'):
            _f = line.split('\t')
            ctrl_map[bytes.fromhex(_f[1])] = (bytes.fromhex(_f[2]), int(_f[4]))
    prop22_owners = set()
    for line in lines:
        if line.startswith('PROP\t'):
            _f = line.split('\t')
            if len(_f) > 2 and _f[2] == '22':
                prop22_owners.add(bytes.fromhex(_f[1]))
    sheet_owner = collections.defaultdict(list)
    for _own, _pm in r.pmlb_by_own.items():
        for _inst in _pm.get('instruments', ()):
            sheet_owner[_inst].append(_own)
    timeline_ctrls = {ctrl for controls in prop_key0.values() for ctrl in controls}
    for controls in by_sheet.values():
        timeline_ctrls.difference_update(controls)
    for guid, path in sorted(r.path_by_guid.items(), key=lambda kv: kv[1]):
        info = r.event_info(path)
        if info is None:
            continue
        bn = bank_of.get(guid, '?')
        bound_ctrls = timeline_ctrls.union(*(by_sheet[s] for s in info['evtb']['param_sheets']))
        lines.append('EVENT\t%s\t%s\t%d\t%r\t%r\t%d\t%d\t%d\t%r\t%r\t%d' % (
            bn, path, info['length_ms'], info['min_dist'], info['max_dist'],
            1 if info['snapshot'] else 0, info['evtb']['u50'],
            info['evtb']['u_b'], info['evtb']['f_c'], bus_gain_db(info),
            info.get('rolloff', 1)))
        stats['events'] += 1
        for p in info['params']:
            full = r.path_by_guid.get(p['param_guid'], '')
            prm = r.prmb_by_guid[p['param_guid']]
            # FMOD-visible description flags (oracle-verified): 3 for the
            # automatic Distance params, else 0. Never PRMB u_a.
            descflags = 3 if p['type'] == 1 else 0
            lines.append('PARAM\t%s\t%s\t%s\t%08x\t%08x\t%r\t%r\t%r\t%d\t%d\t%r\t%r' % (
                path, p['name'], full, p['id'][0], p['id'][1],
                p['minimum'], p['maximum'], p['default'], p['type'],
                descflags, prm['f4'], prm['f5']))
            stats['params'] += 1
        # Named bus: EVTB slot 3 (IBSB) nested GUID -> strings path.
        slot3 = info['evtb']['guids'][3]
        buspath = ''
        if any(slot3) and slot3 in r.ibsb_nested:
            buspath = r.path_by_guid.get(r.ibsb_nested[slot3], '')
        if buspath:
            route = ''
            group = buses.get(r.ibsb_nested[slot3])
            if group and buspath in ('bus:/music', 'bus:/music_intro_etc', 'bus:/Ui'):
                route = '\t%.9g' % group['pair_a']
            elif group and buspath == 'bus:/ambient':
                target = r.guid_by_path.get('bus:/ambience+reverb')
                for fx in group['a1']:
                    send = sends.get(fx)
                    if send and send['target_guid'] == target and target in buses:
                        route = '\t%.9g\t%s' % (send['f'] + buses[target]['pair_a'], fx.hex())
                        break
            lines.append('BUS\t%s\t%s%s' % (path, buspath, route))
            stats['buses'] += 1
        # Pass 7: EVTB GUID slots for modulator attachment (slot 1 is
        # the SNAB GUID on snapshots, zero elsewhere).
        a1 = r.mbus_by_guid.get(info['evtb']['guids'][4], {}).get('a1', ())
        lines.append('EVENTMBUS\t%s\t%s\t%s\t%s%s' % (
            path, info['evtb']['guids'][1].hex(),
            info['evtb']['guids'][3].hex(), info['evtb']['guids'][4].hex(),
            ''.join('\t' + g.hex() for g in a1)))
        stats['eventmbus'] += 1
        tl = info['timeline']
        if tl:
            for (_g, upper, lower, pos, tempo) in tl['beats']:
                lines.append('SEG\t%s\t%d\t%d\t%d\t%r' % (
                    path, upper, lower, pos, tempo))
                stats['segs'] += 1
            gates = {}
            for tr in r.tracks_by_tl.get(info['evtb']['guids'][2], ()):
                tail = tr['tail']
                if [tag for tag, value in tail] == [17, 0x5020]:
                    gates[tr['marker_guid']] = (len(gates) + 1, *tail[1][1])
            for (_g, pos, name, _u) in tl['markers']:
                # Pass 19: emit empty-name markers too: (pos, aux) with
                # aux > 0 is a timeline loop region.
                gate = '\t%d\t%.9g\t%.9g' % gates[_g] if _g in gates else ''
                lines.append('MARKER\t%s\t%d\t%s\t%d%s' % (
                    path, pos, name.decode('utf-8', 'replace'), _u, gate))
                stats['markers'] += 1
        scat_counter[0] = 0
        sheet_box = [0]
        emit_clips(path, info, lines, stats, sheet_box=sheet_box,
                   mbus_guid=info['evtb']['guids'][4])
        emit_sheet_walk(path, info, lines, stats, layer_box=sheet_box,
                        mbus_guid=info['evtb']['guids'][4])
        for name, val in info['evtb']['user_props_f']:
            lines.append('USERPROPF\t%s\t%s\t%r' % (
                path, name.decode('utf-8', 'replace'), val))
            stats['props_f'] += 1
        for name, val in info['evtb']['user_props_s']:
            lines.append('USERPROPS\t%s\t%s\t%s' % (
                path, name.decode('utf-8', 'replace'),
                val.decode('utf-8', 'replace')))
            stats['props_s'] += 1
    with open(out_path, 'w') as f:
        f.write('# noitaforge native resolver table (generated, do not commit)\n')
        f.write('\n'.join(lines))
        f.write('\n')
    print('wrote %s: %s' % (out_path, dict(stats)))
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))
