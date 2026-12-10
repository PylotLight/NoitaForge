#!/usr/bin/env python3
"""
extract.py — NoitaForge audio POC: FEV .bank -> decoded samples.

Usage:
  extract.py list BANK.bank...                 list FSB5s + samples
  extract.py extract BANK.bank -o OUT [--fsb N] [--sample GLOB] [--wav]
  extract.py crcs BANK.bank...                 list Vorbis setup CRCs referenced

--wav additionally ffmpeg-decodes each rebuilt .ogg to .wav (dev-time helper).
Vorbis setup packets are harvested from the game's own fmod.dll (32-bit PE):
pass --fmod-dll, or it is looked up next to the bank's game root.
"""
import argparse
import fnmatch
import json
import os
import struct
import subprocess
import sys

import fsb5lib
import decoders
import vorbis_tables

GAME_DEFAULT = "/Users/lochy/Library/Application Support/noitaforge/game"


def load_bank(path):
    data = open(path, 'rb').read()
    return fsb5lib.parse_fev(data)


def iter_samples(bank):
    """Yield (fsb_index, sample) for every sample of an FEV bank."""
    for fi, f in enumerate(bank['fsbs']):
        _hdr, samples = fsb5lib.parse_fsb5(bank['data'], f['offset'])
        for s in samples:
            yield fi, s


def harvest_setup_table(bank_paths, fmod_dll):
    crcs = set()
    for p in bank_paths:
        bank = load_bank(p)
        for _fi, s in iter_samples(bank):
            vd = s.chunks.get('VORBISDATA')
            if vd and len(vd) >= 4:
                crcs.add(struct.unpack_from('<I', vd, 0)[0])
    if not crcs:
        return {}
    table = vorbis_tables.harvest_from_dll(fmod_dll, want_crcs=crcs)
    missing = crcs - set(table)
    if missing:
        print(f"WARNING: {len(missing)} setup CRC(s) not found in {fmod_dll}: "
              f"{[hex(c) for c in sorted(missing)]}", file=sys.stderr)
    return table


def sanitize(name):
    return ''.join(c if c.isalnum() or c in '-_.' else '_' for c in name)


def cmd_list(args):
    for p in args.banks:
        bank = load_bank(p)
        print(f"== {os.path.basename(p)}  fmt_version={bank['fmt_version']:#x}  "
              f"{len(bank['fsbs'])} FSB5 container(s)")
        for fi, f in enumerate(bank['fsbs']):
            h = f['header']
            print(f"  FSB5[{fi}] @{f['offset']:#x} size={f['size']:,}  {h}")
            _hdr, samples = fsb5lib.parse_fsb5(bank['data'], f['offset'])
            for s in samples:
                vd = s.chunks.get('VORBISDATA')
                crc = f" crc={struct.unpack_from('<I', vd, 0)[0]:#010x}" if vd else ""
                print(f"    #{s.index:<4} {s.name or '?':40s} {s.frequency:>6}Hz x{s.channels} "
                      f"{s.sample_count:>9} frames{crc}")


def cmd_crcs(args):
    crcs = set()
    for p in args.banks:
        bank = load_bank(p)
        for _fi, s in iter_samples(bank):
            vd = s.chunks.get('VORBISDATA')
            if vd and len(vd) >= 4:
                crcs.add(struct.unpack_from('<I', vd, 0)[0])
    for c in sorted(crcs):
        print(hex(c))


def cmd_extract(args):
    out = args.out
    os.makedirs(out, exist_ok=True)
    fmod_dll = args.fmod_dll or os.path.join(GAME_DEFAULT, 'fmod.dll')
    table = harvest_setup_table(args.banks, fmod_dll) if not args.no_vorbis else {}
    manifest = []
    for p in args.banks:
        bank = load_bank(p)
        bname = os.path.splitext(os.path.basename(p))[0]
        for fi, f in enumerate(bank['fsbs']):
            if args.fsb is not None and fi != args.fsb:
                continue
            hdr, samples = fsb5lib.parse_fsb5(bank['data'], f['offset'])
            sub = os.path.join(out, f"{bname}_fsb{fi}")
            os.makedirs(sub, exist_ok=True)
            for s in samples:
                if args.sample and not fnmatch.fnmatch(s.name or '', args.sample):
                    continue
                base = sanitize(s.name or f'sample_{s.index}')
                rec = {'bank': os.path.basename(p), 'fsb': fi, 'index': s.index,
                       'name': s.name, 'rate': s.frequency, 'channels': s.channels,
                       'frames': s.sample_count, 'codec': hdr.audio_type_name,
                       'data_bytes': len(s.data)}
                if hdr.audio_type in (1, 2, 3, 4, 5):  # PCM*
                    width = {1: 1, 2: 2, 3: 3, 4: 4, 5: 4}[hdr.audio_type]
                    pcm = decoders.decode_pcm(s.data, width, s.sample_count, s.channels)
                    path = os.path.join(sub, base + '.wav')
                    decoders.write_wav(path, s.frequency, s.channels, pcm)
                    rec['file'] = path
                elif hdr.audio_type == 16:  # FADPCM
                    pcm = decoders.decode_fadpcm(s.data, s.channels, s.sample_count)
                    path = os.path.join(sub, base + '.wav')
                    decoders.write_wav(path, s.frequency, s.channels, pcm)
                    rec['file'] = path
                elif hdr.audio_type == 7:  # IMAADPCM (untested on Noita)
                    pcm = decoders.decode_ima_adpcm(s.data, s.channels, s.sample_count)
                    path = os.path.join(sub, base + '.wav')
                    decoders.write_wav(path, s.frequency, s.channels, pcm)
                    rec['file'] = path
                elif hdr.audio_type == 15:  # VORBIS
                    vd = s.chunks.get('VORBISDATA')
                    if not vd or len(vd) < 4:
                        print(f"  skip #{s.index} {s.name}: no VORBISDATA", file=sys.stderr)
                        continue
                    crc = struct.unpack_from('<I', vd, 0)[0]
                    setup = table.get(crc)
                    if setup is None:
                        print(f"  skip #{s.index} {s.name}: setup crc {crc:#x} unavailable",
                              file=sys.stderr)
                        continue
                    ogg, granule = decoders.vorbis_to_ogg(s, setup)
                    opath = os.path.join(sub, base + '.ogg')
                    with open(opath, 'wb') as fh:
                        fh.write(ogg)
                    rec['file'] = opath
                    rec['granule'] = granule
                    if args.wav:
                        wpath = os.path.join(sub, base + '.wav')
                        decoders.decode_ogg_to_wav(opath, wpath, ffmpeg=args.ffmpeg)
                        rec['wav'] = wpath
                else:
                    print(f"  skip #{s.index} {s.name}: codec {hdr.audio_type_name} "
                          f"not implemented", file=sys.stderr)
                    continue
                manifest.append(rec)
                print(f"  -> {rec.get('file')}  ({s.frequency}Hz x{s.channels}, "
                      f"{s.sample_count} frames, {hdr.audio_type_name})")
    mpath = os.path.join(out, 'manifest.json')
    with open(mpath, 'w') as fh:
        json.dump(manifest, fh, indent=1)
    print(f"\n{len(manifest)} samples extracted; manifest: {mpath}")


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('--ffmpeg', default='ffmpeg')
    sub = ap.add_subparsers(dest='cmd', required=True)
    for name, fn in (('list', cmd_list), ('crcs', cmd_crcs), ('extract', cmd_extract)):
        sp = sub.add_parser(name)
        sp.add_argument('banks', nargs='+')
        sp.set_defaults(fn=fn)
        if name == 'extract':
            sp.add_argument('-o', '--out', required=True)
            sp.add_argument('--fsb', type=int, help='only this FSB5 index')
            sp.add_argument('--sample', help='glob filter on sample name')
            sp.add_argument('--wav', action='store_true', help='also decode ogg->wav via ffmpeg')
            sp.add_argument('--no-vorbis', action='store_true')
            sp.add_argument('--fmod-dll', help='32-bit fmod.dll to harvest Vorbis setups from')
    args = ap.parse_args()
    args.fn(args)


if __name__ == '__main__':
    main()