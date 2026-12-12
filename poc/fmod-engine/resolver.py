#!/usr/bin/env python3
"""
resolver.py - NoitaForge POC: bank resolver prototype.

Walks a set of FMOD banks the way the native engine would: for each event
(EVTB) it resolves the parameter sheet from the EVTB parameter-sheet GUID
array through PMLB to PRMB parameter descriptions, derives the event
length from TLNB instrument clips (0 when the timeline has no clips, e.g.
nested-only events), and classifies snapshots by path prefix.

    resolver.py check --oracle DUMP BANKDIR...
    resolver.py show BANKDIR... event:/path

The oracle dump is the output of oracle.c `info` mode (scratch file, never
committed). Coverage is reported per oracle entry for parameters (name,
min, max, default, type), length in ms, and snapshot flag.
"""
import argparse
import collections
import glob
import os
import re
import sys

import chunks
import events
import fsb5lib

STRINGS_DEFAULT = "/Users/lochy/Library/Application Support/noitaforge/game/data/audio/Desktop/Master Bank.strings.bank"


def _items(data, s, e):
    return [(p, c, sz, t) for p, c, sz, t in fsb5lib.walk_chunks(data, s, e)]


def _lists(data, bank, section, list_type):
    for p0, sz0 in bank['sections'].get(section, []):
        for p, cid, sz, typ in _items(data, p0 + 12, p0 + 8 + sz0):
            if cid == b'LIST' and typ == list_type:
                ch = {}
                for q, c2, s2, _ in _items(data, p + 12, p + 8 + sz):
                    ch.setdefault(c2, []).append(data[q + 8:q + 8 + s2])
                yield ch


class Resolver:
    def __init__(self, bank_paths, strings_path=STRINGS_DEFAULT):
        self.strings = events.parse_strings_bank(strings_path)
        self.path_by_guid = self.strings
        self.guid_by_path = {v: k for k, v in self.strings.items()}
        self.evtb_by_guid = {}
        self.tl_by_own = {}
        self.pmlb_by_own = {}
        self.prmb_by_guid = {}
        self.inst_by_guid = {}     # guid -> (kind, INST dict)
        self.inst_by_track = collections.defaultdict(list)
        self.mbus_by_guid = {}     # MBSB guid -> BUS dict (EVTB slot 4)
        self.ibsb_nested = {}      # IBSB guid -> nested GUID (named parent bus)
        self.gbus_by_guid = {}     # GBSB guid -> (nested guid, BUS dict) (pass 13)
        self.befb_by_guid = {}     # BEFB guid -> (effect type, PMEF values)
        self.tracks_by_tl = collections.defaultdict(list)  # TLNB guid -> [TRNB]
        for path in bank_paths:
            self._load(path)

    def _load(self, path):
        data = open(path, 'rb').read()
        bank = fsb5lib.parse_fev(data)
        for ch in _lists(data, bank, 'LISTEVTS', b'EVNT'):
            e = chunks.parse_evtb(ch[b'EVTB'][0])
            self.evtb_by_guid.setdefault(e['guids'][0], e)
        for ch in _lists(data, bank, 'LISTTLNS', b'TMLN'):
            t = chunks.parse_tlnb(ch[b'TLNB'][0])
            self.tl_by_own.setdefault(t['own_guid'], t)
        # TRNB tracks per timeline (TRNS/TRAN/TRNB inside each TMLN item).
        # Open tracks (gated u32 = 2, empty tail) carry the segment end in
        # samples in both u32s; parameter-gated tracks carry 0/0.
        for p0, sz0 in bank['sections'].get('LISTTLNS', []):
            for p, cid, s, typ in _items(data, p0 + 12, p0 + 8 + sz0):
                if cid != b'LIST' or typ != b'TMLN':
                    continue
                tl_guid, trnbs = None, []
                for q, c2, s2, t2 in _items(data, p + 12, p + 8 + s):
                    if c2 == b'TLNB':
                        tl_guid = data[q + 8:q + 8 + 16]
                    elif c2 == b'LIST' and t2 == b'TRNS':
                        for q3, c3, s3, t3 in _items(data, q + 12, q + 8 + s2):
                            if c3 == b'LIST' and t3 == b'TRAN':
                                for q4, c4, s4, _t4 in _items(data, q3 + 12, q3 + 8 + s3):
                                    if c4 == b'TRNB':
                                        trnbs.append(chunks.parse_trnb(
                                            data[q4 + 8:q4 + 8 + s4]))
                if tl_guid is not None:
                    self.tracks_by_tl[tl_guid].extend(trnbs)
        for ch in _lists(data, bank, 'LISTPMLS', b'PMLO'):
            pm = chunks.parse_pmlb(ch[b'PMLB'][0])
            self.pmlb_by_own.setdefault(pm['own_guid'], pm)
        for ch in _lists(data, bank, 'LISTPRMS', b'PARM'):
            prm = chunks.parse_prmb(ch[b'PRMB'][0])
            self.prmb_by_guid.setdefault(prm['guid'], prm)
        for sec, lt, kind in (('LISTWAIS', b'WAIT', 'WAIT'),
                              ('LISTMUIS', b'MUIT', 'MUIT'),
                              ('LISTSPIS', b'SPIT', 'SPIT'),
                              ('LISTEVIS', b'EVIT', 'EVIT')):
            for ch in _lists(data, bank, sec, lt):
                inst = chunks.parse_inst(ch[b'INST'][0])
                if kind == 'EVIT':
                    guid = chunks.parse_evib(ch[b'EVIB'][0])['own_guid']
                elif kind == 'WAIT':
                    guid = ch[b'WAIB'][0][:16]
                elif kind == 'SPIT':
                    guid = ch[b'SPIB'][0][:16]
                else:
                    guid = ch[b'MUIB'][0][:16]
                self.inst_by_guid.setdefault(guid, (kind, inst))
                self.inst_by_track[inst['track_guid']].append(guid)
        for ch in _lists(data, bank, 'LISTMBSS', b'MBUS'):
            sb = chunks.parse_gbsb(ch[b'MBSB'][0])
            self.mbus_by_guid.setdefault(sb['own_guid'],
                                         chunks.parse_bus(ch[b'BUS '][0]))
        for ch in _lists(data, bank, 'LISTIBSS', b'IBUS'):
            sb = chunks.parse_gbsb(ch[b'IBSB'][0])
            self.ibsb_nested.setdefault(sb['own_guid'], sb['nested_guid'])
        for ch in _lists(data, bank, 'LISTGBSS', b'GBUS'):
            sb = chunks.parse_gbsb(ch[b'GBSB'][0])
            self.gbus_by_guid.setdefault(
                sb['own_guid'],
                (sb['nested_guid'], chunks.parse_bus(ch[b'BUS '][0])))
        for ch in _lists(data, bank, 'LISTBEFX', b'BEFF'):
            be = chunks.parse_befb(ch[b'BEFB'][0])
            pm = chunks.parse_pmef(ch[b'PMEF'][0])
            self.befb_by_guid.setdefault(
                be['own_guid'],
                (be['effect_type'], [v for _t, v in pm['entries']]))

    def event_guid(self, path):
        return self.guid_by_path.get(path)

    def event_info(self, path):
        """Resolve one event path to its parameter sheet, clips and length."""
        eg = self.event_guid(path)
        if eg is None:
            return None
        return self._event_info_guid(eg, path)

    def event_info_by_guid(self, eg):
        """Same as event_info but for unnamed internal events (EVTB bodies
        with no strings.bank path, e.g. EVIT nested targets): path is
        None and snapshot classification is False."""
        return self._event_info_guid(eg, None)

    def _event_info_guid(self, eg, path):
        if eg not in self.evtb_by_guid:
            return None
        e = self.evtb_by_guid[eg]
        params = []
        for sheet_guid in e['param_sheets']:
            pm = self.pmlb_by_own.get(sheet_guid)
            if not pm:
                continue
            prm = self.prmb_by_guid.get(pm['param_guid'])
            if prm:
                params.append({
                    'name': prm['name'], 'minimum': prm['minimum'],
                    'maximum': prm['maximum'], 'default': prm['default'],
                    'type': prm['type'], 'flags': prm['u_a'],
                    'param_guid': pm['param_guid'],
                    'sheet_guid': sheet_guid,
                    # FMOD_STUDIO_PARAMETER_ID synthesized from the
                    # parameter GUID (DLL 0x100b7c40); must equal the
                    # EVTB pair stored beside this sheet (see cmd_check).
                    'id': chunks.guid_to_param_id(pm['param_guid']),
                })
        tl = self.tl_by_own.get(e['guids'][2])
        clips = []
        if tl:
            for arr_name in ('a1', 'a2'):
                for guid, pos, length in tl[arr_name]:
                    kind = self.inst_by_guid.get(guid, ('UNKNOWN', None))[0]
                    clips.append({'array': arr_name, 'guid': guid,
                                  'kind': kind, 'position': pos,
                                  'length': length})
        # Length: latest end among TLNB clips and TRNB track segment ends
        # (open tracks carry the segment end in u_a/u_b samples; gated
        # tracks carry 0). This closes the no-clip events whose oracle
        # length is the track end (fire_wood family 48000 = 1000 ms,
        # wizardcave/00 5063040, temple/enter and credits/00).
        ends = [c['position'] + c['length'] for c in clips]
        for tr in self.tracks_by_tl.get(e['guids'][2], []):
            ends.append(tr['u_b'])
        length_ms = max(ends) * 1000 // 48000 if ends else 0
        # 3D min/max distance: PAN effect (FMOD DSP type 27, PMEF indices
        # 12/13 = FMOD_DSP_PAN_3D_MIN/MAX_DISTANCE) on the event's MBUS
        # (EVTB slot 4 = MBSB GUID). The last PAN in chain order wins
        # (materials/lava and materials/magical carry two PANs in a1 and
        # the oracle reports the second; every other event has at most
        # one). No PAN on the bus means the oracle reports (0, 0).
        min_dist, max_dist = 0.0, 0.0
        rolloff = 1
        bus = self.mbus_by_guid.get(e['guids'][4])
        if bus is not None:
            for arr in ('a1', 'a2', 'a3'):
                for eguid in bus[arr]:
                    fx = self.befb_by_guid.get(eguid)
                    if fx is not None and fx[0] == 27 and len(fx[1]) >= 14:
                        min_dist, max_dist = fx[1][12], fx[1][13]
                        # FMOD_DSP_PAN_3D_ROLLOFF (PMEF idx 11): 0 linear-squared,
                        # 1 linear, 2 inverse, 3 inverse-tapered, 4 custom.
                        try:
                            rolloff = int(fx[1][11])
                        except (TypeError, ValueError):
                            pass
        return {
            'path': path, 'guid': eg, 'evtb': e, 'timeline': tl,
            'snapshot': bool(path) and path.startswith('snapshot:/'),
            'length_ms': length_ms, 'params': params, 'clips': clips,
            'min_dist': min_dist, 'max_dist': max_dist, 'rolloff': rolloff,
        }


def parse_oracle_dump(text):
    """oracle.c info output -> list of {path, len, min, max, snap, params}."""
    out = []
    cur = None
    for line in text.splitlines():
        m = re.match(r'EVENT (\S+) len=(\d+) min=(\S+) max=(\S+) snap=(\d+) params=(\d+)', line)
        if m:
            cur = {'path': m.group(1), 'len': int(m.group(2)),
                   'min': float(m.group(3)), 'max': float(m.group(4)),
                   'snap': int(m.group(5)), 'params': []}
            out.append(cur)
            continue
        m = re.match(r'\s+PARAM (.+?) min=(\S+) max=(\S+) def=(\S+) type=(\d+) flags=(\d+)', line)
        if m and cur is not None:
            cur['params'].append((m.group(1), float(m.group(2)),
                                  float(m.group(3)), float(m.group(4)),
                                  int(m.group(5)), int(m.group(6))))
    return out


def _close(a, b):
    return abs(a - b) <= 1e-5 * max(1.0, abs(a), abs(b))


def cmd_check(args):
    banks = []
    for a in args.banks:
        banks.extend(sorted(glob.glob(os.path.join(a, '*.bank')) if os.path.isdir(a) else [a]))
    r = Resolver(banks, args.strings)
    oracle = parse_oracle_dump(open(args.oracle).read())
    stats = collections.Counter()
    fails = []
    for ent in oracle:
        info = r.event_info(ent['path']) if ent['path'] != '?' else None
        if info is None:
            stats['unresolved'] += 1
            continue
        stats['total'] += 1
        pred = [(p['name'], p['minimum'], p['maximum'], p['default'], p['type'])
                for p in info['params']]
        ora = [(n, mn, mx, d, t) for n, mn, mx, d, t, f in ent['params']]
        params_ok = (len(pred) == len(ora) and
                     all(any(o[0] == p[0] and _close(o[1], p[1]) and
                             _close(o[2], p[2]) and _close(o[3], p[3]) and
                             o[4] == p[4] for p in pred) for o in ora) and
                     collections.Counter(o[0] for o in ora) ==
                     collections.Counter(p[0] for p in pred))
        len_ok = info['length_ms'] == ent['len']
        snap_ok = info['snapshot'] == bool(ent['snap'])
        dist_ok = (_close(info['min_dist'], ent['min']) and
                   _close(info['max_dist'], ent['max']))
        # Parameter-ID check: the spooky GUID hash of every sheet's
        # parameter must equal the EVTB pair stored beside that sheet.
        # info['params'] is in sheet order, as is param_hash_pairs.
        pairs = info['evtb']['param_hash_pairs']
        stats['paramid_checked'] += len(pairs)
        stats['paramid_ok'] += sum(1 for p, pair in zip(info['params'], pairs)
                                    if p['id'] == pair)
        stats['params_ok'] += params_ok
        stats['len_ok'] += len_ok
        stats['snap_ok'] += snap_ok
        stats['dist_ok'] += dist_ok
        stats['all_ok'] += params_ok and len_ok and snap_ok and dist_ok
        if not (params_ok and len_ok and snap_ok and dist_ok) and len(fails) < 12:
            fails.append((ent['path'], ora, pred, ent['len'],
                          info['length_ms']))
    total = stats['total']
    print('oracle entries resolved: %d/%d (unresolved %d)' %
          (total, len(oracle), stats['unresolved']))
    print('param id     exact %d/%d (%.2f%%)' %
          (stats['paramid_ok'], stats['paramid_checked'],
           100.0 * stats['paramid_ok'] / stats['paramid_checked']
           if stats['paramid_checked'] else 0))
    for label, key in (('params', 'params_ok'), ('length_ms', 'len_ok'),
                       ('snapshot', 'snap_ok'), ('min/max', 'dist_ok'),
                       ('all four', 'all_ok')):
        print('%-10s exact %d/%d (%.2f%%)' % (label, stats[key], total,
                                              100.0 * stats[key] / total if total else 0))
    for path, ora, pred, olen, plen in fails:
        print('FAIL %s oracle_len=%d pred_len=%d\n  oracle %s\n  pred   %s' %
              (path, olen, plen, ora, pred))
    return 0


def cmd_show(args):
    banks = []
    for a in args.banks[:-1]:
        banks.extend(sorted(glob.glob(os.path.join(a, '*.bank')) if os.path.isdir(a) else [a]))
    r = Resolver(banks, args.strings)
    path = args.banks[-1]
    info = r.event_info(path)
    if info is None:
        print('no such event: %s' % path)
        return 1
    print('%s snapshot=%s length_ms=%d params=%d clips=%d min=%g max=%g' %
          (path, info['snapshot'], info['length_ms'],
           len(info['params']), len(info['clips']),
           info['min_dist'], info['max_dist']))
    for p in info['params']:
        print('  PARAM %s min=%g max=%g def=%g type=%d flags=%d id=%08x %08x' %
              (p['name'], p['minimum'], p['maximum'], p['default'],
               p['type'], p['flags'], p['id'][0], p['id'][1]))
    for c in info['clips']:
        print('  CLIP %s %s %s pos=%d len=%d' %
              (c['array'], c['kind'], events.guid_str(c['guid']), c['position'], c['length']))
    return 0


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('--strings', default=STRINGS_DEFAULT)
    sub = ap.add_subparsers(dest='cmd', required=True)
    sp = sub.add_parser('check')
    sp.add_argument('--oracle', required=True)
    sp.add_argument('banks', nargs='+')
    sp.set_defaults(fn=cmd_check)
    sp = sub.add_parser('show')
    sp.add_argument('banks', nargs='+')
    sp.set_defaults(fn=cmd_show)
    args = ap.parse_args()
    sys.exit(args.fn(args))


if __name__ == '__main__':
    main()
