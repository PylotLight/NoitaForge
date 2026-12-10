#!/usr/bin/env python3
"""
beatengine.py - NoitaForge POC: timeline beat/marker engine prototype.

Generates FMOD timeline callbacks from a TLNB body (chunks.parse_tlnb):
tempo segments reset bar/beat at their sample position, beats fall every
60/tempo seconds from the segment start, and named markers fire at their
sample positions. Positions are reported in milliseconds (samples at
48 kHz, truncated), markers before a beat callback at the same position.
Empty-name markers never fire (verified against oracle captures).

    beatengine.py predict BANKDIR... EVENT [--until-ms N]
    beatengine.py check CAPTURE...

Captures are oracle.c `beats` output files (scratch, never committed).
`check` regenerates the callback sequence up to the capture's END
position and diffs it line by line.

Verified captures (2026-12-11): menu/loading00 at 90 BPM, coalmine/03 at
110 BPM, potion_mimics/01 at 120 BPM, menu/main at 122 BPM, plus the
credits/02 and credits/03 segment-offset edge cases (no beats before the
first tempo segment).
"""
import argparse
import glob
import os
import sys

import resolver


def _pos_ms(pos_samples):
    return int(pos_samples * 1000 / 48000)


def timeline_events(tlnb, end_samples=None):
    """Yield ('marker', name, pos_ms) and ('beat', bar, beat, pos_ms, tempo,
    upper, lower) in firing order from a parsed TLNB body."""
    segs = sorted(tlnb['beats'], key=lambda b: b[3])
    events = []  # (pos_samples float, order, payload)
    for idx, (_g, upper, lower, pos, tempo) in enumerate(segs):
        if tempo <= 0:
            continue
        seg_end = segs[idx + 1][3] if idx + 1 < len(segs) else None
        if end_samples is None:
            end_samples = seg_end
        spb = 48000.0 * 60.0 / tempo
        lo = lower if lower > 0 else 4
        k = 0
        while True:
            p = pos + k * spb
            if seg_end is not None and p >= seg_end:
                break
            if end_samples is not None and p >= end_samples:
                break
            events.append((p, 1, ('beat', 1 + k // lo, 1 + k % lo,
                                   _pos_ms(p), tempo, upper, lower)))
            k += 1
    for name in tlnb['markers']:
        _g, pos, raw, _tail = name
        if not raw:
            continue
        if end_samples is not None and pos >= end_samples:
            continue
        events.append((float(pos), 0, ('marker', raw.decode('utf-8', 'replace'),
                                        _pos_ms(pos))))
    events.sort(key=lambda e: (e[0], e[1]))
    for _p, _order, payload in events:
        yield payload


def format_event(ev):
    if ev[0] == 'marker':
        return 'MARKER name=%s pos=%d' % (ev[1], ev[2])
    _kind, bar, beat, pos, tempo, upper, lower = ev
    return 'BEAT bar=%d beat=%d pos=%d tempo=%g sig=%d/%d' % (
        bar, beat, pos, tempo, upper, lower)


def load_resolver(bank_args, strings):
    banks = []
    for a in bank_args:
        banks.extend(sorted(glob.glob(os.path.join(a, '*.bank'))
                            if os.path.isdir(a) else [a]))
    return resolver.Resolver(banks, strings)


def cmd_predict(args):
    r = load_resolver(args.banks[:-1], args.strings)
    info = r.event_info(args.banks[-1])
    if info is None or info['timeline'] is None:
        print('no timeline for %s' % args.banks[-1])
        return 1
    end_samples = args.until_ms * 48 if args.until_ms else None
    for ev in timeline_events(info['timeline'], end_samples):
        print(format_event(ev))
    return 0


def parse_capture(text):
    path = None
    end_pos = None
    lines = []
    for line in text.splitlines():
        if line.startswith('EVENT '):
            path = line.split()[1]
        elif line.startswith('END pos='):
            end_pos = int(line.split()[1].split('=')[1])
        elif line.startswith('BEAT ') or line.startswith('MARKER '):
            lines.append(line)
    return path, end_pos, lines


def cmd_check(args):
    r = None
    bank_args = [args.bank_dir]
    ok = True
    for cap_path in args.captures:
        path, end_pos, expected = parse_capture(open(cap_path).read())
        if r is None:
            r = load_resolver(bank_args, args.strings)
        info = r.event_info(path)
        if info is None or info['timeline'] is None:
            print('%s: cannot resolve %s' % (cap_path, path))
            ok = False
            continue
        end_samples = (end_pos + 1) * 48 if end_pos is not None else None
        got = [format_event(ev) for ev in
               timeline_events(info['timeline'], end_samples)]
        if got == expected:
            print('%s: OK (%d callbacks, %s)' % (cap_path, len(got), path))
        else:
            ok = False
            print('%s: MISMATCH (%s)' % (cap_path, path))
            for i in range(max(len(got), len(expected))):
                g = got[i] if i < len(got) else '<missing>'
                e = expected[i] if i < len(expected) else '<extra>'
                if g != e:
                    print('  [%d] got %r expected %r' % (i, g, e))
    return 0 if ok else 1


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('--strings', default=resolver.STRINGS_DEFAULT)
    sub = ap.add_subparsers(dest='cmd', required=True)
    sp = sub.add_parser('predict')
    sp.add_argument('--until-ms', type=int, default=0)
    sp.add_argument('banks', nargs='+')
    sp.set_defaults(fn=cmd_predict)
    sp = sub.add_parser('check')
    sp.add_argument('--bank-dir', required=True)
    sp.add_argument('captures', nargs='+')
    sp.set_defaults(fn=cmd_check)
    args = ap.parse_args()
    sys.exit(args.fn(args))


if __name__ == '__main__':
    main()
