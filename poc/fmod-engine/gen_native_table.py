#!/usr/bin/env python3
"""
gen_native_table.py - NoitaForge POC: emit the resolver table consumed by
the native backend skeleton (runtime/fmod_native.c) from Noita's banks.

    gen_native_table.py TABLE_OUT BANKDIR...

TABLE_OUT is a TSV file (scratch output, never committed: it is derived
from game banks). One line per record, tab-separated fields:

  EVENT\tbank\tpath\tlen_ms\tmin\tmax\tsnap
  PARAM\teventpath\tname\tfullpath\tid1hex\tid2hex\tmin\tmax\tdef\ttype\tflags
  SEG\teventpath\tupper\tlower\tpos_samples\ttempo
  MARKER\teventpath\tpos_samples\tname        (named markers only)
  USERPROPF\teventpath\tname\tvalue
  USERPROPS\teventpath\tname\tvalue

Event paths come from the strings bank, lengths/min/max/parameters from
the resolver graph, tempo segments and markers from TLNB, user
properties from EVTB. Parameter IDs are synthesized with
chunks.guid_to_param_id (DLL 0x100b7c40) and must equal the stored EVTB
pairs - the resolver check verifies this independently.
"""
import collections
import glob
import os
import sys

import chunks
import resolver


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
    lines = []
    stats = collections.Counter()
    for guid, path in sorted(r.path_by_guid.items(), key=lambda kv: kv[1]):
        info = r.event_info(path)
        if info is None:
            continue
        bn = bank_of.get(guid, '?')
        lines.append('EVENT\t%s\t%s\t%d\t%r\t%r\t%d' % (
            bn, path, info['length_ms'], info['min_dist'], info['max_dist'],
            1 if info['snapshot'] else 0))
        stats['events'] += 1
        for p in info['params']:
            full = r.path_by_guid.get(p['param_guid'], '')
            lines.append('PARAM\t%s\t%s\t%s\t%08x\t%08x\t%r\t%r\t%r\t%d\t%d' % (
                path, p['name'], full, p['id'][0], p['id'][1],
                p['minimum'], p['maximum'], p['default'], p['type'],
                p['flags']))
            stats['params'] += 1
        tl = info['timeline']
        if tl:
            for (_g, upper, lower, pos, tempo) in tl['beats']:
                lines.append('SEG\t%s\t%d\t%d\t%d\t%r' % (
                    path, upper, lower, pos, tempo))
                stats['segs'] += 1
            for (_g, pos, name, _u) in tl['markers']:
                if name:
                    lines.append('MARKER\t%s\t%d\t%s' % (
                        path, pos, name.decode('utf-8', 'replace')))
                    stats['markers'] += 1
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
