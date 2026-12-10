#!/usr/bin/env python3
"""
chunks.py - NoitaForge POC: FMOD Studio bank chunk parsers pinned against
fmodstudio.dll 2.01.05 deserializers (see docs/AUDIO-POC.md for the DLL
evidence: function addresses and reader primitives).

Parsers implemented here (all bank-format 0x87 / fmt 135, every version gate
in the DLL readers passes):

  INST  common instrument body (LISTWAIS/LISTMUIS/LISTEVIS/LISTSPIS):
        GUID track, floats/u32s, nested bounded parameter ref, tagged tail.
  EVIB  event/snapshot instrument body target: GUID, GUID, float, array of
        {u32, GUID, float} parameter entries.
  TLNB  timeline body: GUID, three GUID arrays, marker array (named),
        beat-style array {GUID, u32, u32, u32, float tempo}.

Shared Studio serialization helpers, read from the DLL reader primitives:
  readGUID  0x10082550  u32 + u16 + u16 + 8 bytes (16 total)
  readF32   0x10082450  4 raw bytes reinterpreted as float
  readU32   0x10089700 / 0x10081e50  4 raw bytes
  readU16   0x10089690  2 raw bytes
  readString 0x10088eb0 varint length + bytes
  arrays    varint count (bit0 = uniform element bound, else per-element
            u16 bound), elements bounded and seek-aligned
  tagged    u32 byte count, then {u32 tag, payload by tag & 0xff} entries:
            tags 0..3,48 -> 4 bytes total; 16 -> +f32; 32 -> +f32+f32;
            17 -> +GUID. Jump table at DLL VA 0x10082400.

Every parser asserts exact consumption of the chunk body. The `check`
command validates INST/EVIB/TLNB across all banks in a game dir and prints
a census. No game data is written or committed by this tool.
"""
import argparse
import collections
import os
import struct
import sys

import fsb5lib
import events

STRINGS_DEFAULT = "/Users/lochy/Library/Application Support/noitaforge/game/data/audio/Desktop/Master Bank.strings.bank"


def u32(b, o):
    return struct.unpack_from('<I', b, o)[0], o + 4


def i32(b, o):
    return struct.unpack_from('<i', b, o)[0], o + 4


def u16(b, o):
    return struct.unpack_from('<H', b, o)[0], o + 2


def f32(b, o):
    return struct.unpack_from('<f', b, o)[0], o + 4


def guid16(b, o):
    return b[o:o + 16], o + 16


def read_array(body, o, parse_elem):
    """Studio bounded array (DLL readers 0x1008bd00/0x10094200/0x1008ca70).

    varint w: count = w>>1, uniform = w&1. If uniform, one u16 element
    bound is read before element 0 and reused; otherwise each element is
    preceded by its own u16 bound. After each element the reader seeks to
    elementStart + bound (DLL 0x10097e50 enter / 0x10098030 leave).
    """
    w, o = events.read_varint(body, o)
    n, uniform = w >> 1, w & 1
    out, bound = [], None
    for i in range(n):
        if i == 0 or not uniform:
            bound, o = u16(body, o)
        start = o
        el, o = parse_elem(body, o)
        out.append(el)
        o = start + bound
    return out, o


def parse_tagged(body, o):
    """Tagged property tail (DLL INST reader tail via 0x100822b0)."""
    total, o = u32(body, o)
    end = o + total
    ents = []
    while o < end:
        tag, o = u32(body, o)
        t = tag & 0xff
        if t in (0, 1, 2, 3, 48):
            ents.append((tag, None))
        elif t == 16:
            v, o = f32(body, o)
            ents.append((tag, v))
        elif t == 32:
            a, o = f32(body, o)
            b, o = f32(body, o)
            ents.append((tag, (a, b)))
        elif t == 17:
            g, o = guid16(body, o)
            ents.append((tag, g))
        else:
            raise ValueError('bad tagged-entry tag %#x at %#x' % (tag, o))
    if o != end:
        raise ValueError('tagged tail overrun: %d != %d' % (o, end))
    return ents, o


def parse_inst(body):
    """INST body. DLL reader 0x10084360 (EVIS) - same body in WAIT/MUIT/SPI.

    Field order and object offsets from the DLL; file offsets are sequential
    in call order. Assumes fmt version 135 (all version gates pass).
    """
    o = 0
    r = {}
    r['track_guid'], o = guid16(body, o)          # 0x00
    r['f80'], o = f32(body, o)                    # 0x10
    r['f94'], o = f32(body, o)                    # 0x14
    r['u_a0'], o = u32(body, o)                   # 0x18
    r['flags_a8'], o = u32(body, o)               # 0x1c (fmt<130: u8 bool)
    r['f84'], o = f32(body, o)                    # 0x20
    r['f88'], o = f32(body, o)                    # 0x24
    r['f70'], o = f32(body, o)                    # 0x28
    r['f74'], o = f32(body, o)                    # 0x2c
    r['enum78'], o = u32(body, o)                 # 0x30 (DLL validates <=2)
    r['u7c'], o = u32(body, o)                    # 0x34
    r['guid60'], o = guid16(body, o)              # 0x38
    r['f98'], o = f32(body, o)                    # 0x48
    r['f8c'], o = f32(body, o)                    # 0x4c
    r['u_a4'], o = u32(body, o)                   # 0x50
    # nested bounded block (DLL 0x10085460): u16 bound, GUID, u32, u32
    bound, o = u16(body, o)                       # 0x54
    start = o
    ng, o = guid16(body, o)
    ne, o = u32(body, o)
    nv, o = u32(body, o)
    o = start + bound
    r['nested_guid'], r['nested_enum'], r['nested_u32'] = ng, ne, nv
    # version-gated scalars (fmt thresholds 0x35/0x47/0x48/0x50, all pass)
    r['u_ac'], o = u32(body, o)
    r['u_b0'], o = u32(body, o)
    r['f90'], o = f32(body, o)
    r['f9c'], o = f32(body, o)
    # tagged tail (fmt>=0x82)
    r['tail'], o = parse_tagged(body, o)
    if o != len(body):
        raise ValueError('INST misaligned: consumed %d of %d' % (o, len(body)))
    return r


def _evib_entry(body, o):
    a, o = u32(body, o)
    g, o = guid16(body, o)
    f, o = f32(body, o)
    return (a, g, f), o


def parse_evib(body):
    """EVIB body. DLL reader 0x100841e0."""
    o = 0
    own, o = guid16(body, o)                      # 0x00 own instrument GUID
    target, o = guid16(body, o)                   # 0x10 target event/snapshot
    pitch, o = f32(body, o)                       # 0x20
    params, o = read_array(body, o, _evib_entry)  # 0x24
    if o != len(body):
        raise ValueError('EVIB misaligned: consumed %d of %d' % (o, len(body)))
    return {'own_guid': own, 'target_guid': target, 'pitch': pitch,
            'params': params}


def _elem_guu(body, o):
    g, o = guid16(body, o)
    a, o = u32(body, o)
    b, o = u32(body, o)
    return (g, a, b), o


def _elem_marker(body, o):
    g, o = guid16(body, o)
    a, o = u32(body, o)
    w, o = events.read_varint(body, o)
    name = body[o:o + w]
    o += w
    b, o = u32(body, o)
    return (g, a, name, b), o


def _elem_beat(body, o):
    g, o = guid16(body, o)
    a, o = u32(body, o)
    b, o = u32(body, o)
    c, o = u32(body, o)
    f, o = f32(body, o)
    return (g, a, b, c, f), o


def _elem_u32_tagged(body, o):
    a, o = u32(body, o)
    ents, o = parse_tagged(body, o)
    return (a, ents), o


def parse_tlnb(body):
    """TLNB body. DLL reader 0x10086000 (fmt 135: second-GUID gate skipped)."""
    o = 0
    own, o = guid16(body, o)                      # 0x00
    a1, o = read_array(body, o, _elem_guu)        # obj+0x2c
    a2, o = read_array(body, o, _elem_guu)        # obj+0x38
    a3, o = read_array(body, o, _elem_u32_tagged)  # obj+0x44 (fmt>=0x84)
    markers, o = read_array(body, o, _elem_marker)  # obj+0x54
    beats, o = read_array(body, o, _elem_beat)      # obj+0x60
    if o != len(body):
        raise ValueError('TLNB misaligned: consumed %d of %d' % (o, len(body)))
    return {'own_guid': own, 'a1': a1, 'a2': a2, 'a3': a3,
            'markers': markers, 'beats': beats}


def _guid_only(body, o):
    g, o = guid16(body, o)
    return g, o


def parse_pmlb(body):
    """PMLB body (DLL reader 0x10084930): own GUID, parameter GUID,
    instrument GUID array, trailing u32."""
    o = 0
    own, o = guid16(body, o)                      # 0x00
    param, o = guid16(body, o)                    # 0x10
    instruments, o = read_array(body, o, _guid_only)  # 0x20
    tail, o = u32(body, o)
    if o != len(body):
        raise ValueError('PMLB misaligned: consumed %d of %d' % (o, len(body)))
    return {'own_guid': own, 'param_guid': param,
            'instruments': instruments, 'tail_u32': tail}


def parse_ctro(body):
    """CTRO body (DLL reader 0x10084080): array of GUIDs only."""
    out, o = read_array(body, 0, _guid_only)
    if o != len(body):
        raise ValueError('CTRO misaligned: consumed %d of %d' % (o, len(body)))
    return out


def parse_befb(body):
    """BEFB body (21 bytes in all Noita banks): GUID, u32 effect type,
    u8 flag. DLL reader 0x10083950."""
    own, o = guid16(body, 0)
    etype, o = u32(body, o)
    flag = body[o]
    o += 1
    if o != len(body):
        raise ValueError('BEFB misaligned: consumed %d of %d' % (o, len(body)))
    return {'own_guid': own, 'effect_type': etype, 'flag': flag}


def parse_pmef(body):
    """PMEF body (DLL reader in BEFF handler at 0x10083950): u32 count,
    typed entries {u32 type; 0:f32, 1:u32, 2:u8, 3:string}, trailing u8."""
    o = 0
    count, o = u32(body, o)
    out = []
    for _ in range(count):
        t, o = u32(body, o)
        if t == 0:
            v, o = f32(body, o)
        elif t == 1:
            v, o = u32(body, o)
        elif t == 2:
            v = body[o]
            o += 1
        elif t == 3:
            w, o = events.read_varint(body, o)
            v = body[o:o + w]
            o += w
        else:
            raise ValueError('bad PMEF entry type %d at %d' % (t, o))
        out.append((t, v))
    tail = body[o]
    o += 1
    if o != len(body):
        raise ValueError('PMEF misaligned: consumed %d of %d' % (o, len(body)))
    return {'entries': out, 'tail_u8': tail}


def parse_prmb(body):
    """PRMB body (DLL reader 0x10084bc0): GUID, u32 flags, u32 type,
    name string, six floats (min, max, default, then three more; the
    last is version-gated at fmt>=0x52). u32 type matches the oracle
    parameter type (0 game, 1 global) on every matched parameter."""
    o = 0
    g, o = guid16(body, o)
    a, o = u32(body, o)
    b, o = u32(body, o)
    w, o = events.read_varint(body, o)
    name = body[o:o + w].decode('utf-8', 'replace')
    o += w
    floats = []
    for _ in range(6):
        v, o = f32(body, o)
        floats.append(v)
    if o != len(body):
        raise ValueError('PRMB misaligned: consumed %d of %d' % (o, len(body)))
    return {'guid': g, 'u_a': a, 'type': b, 'name': name,
            'minimum': floats[0], 'maximum': floats[1],
            'default': floats[2], 'f3': floats[3], 'f4': floats[4],
            'f5': floats[5]}


def parse_trnb(body):
    """TRNB body (DLL reader 0x100863e0, fmt 135): track GUID, segment marker
    GUID, two u32s (both zero on parameter-gated segment tracks, both equal
    to the segment end sample on the long track), tagged tail (parameter
    condition on gated tracks: tag 17 parameter GUID, then tag&0xff == 32
    float range), enum<=2 plus u32, f32 (100.0 in every Noita track), and a
    version-gated u32 (>=0x7f). The sibling TRTL chunk is always empty in
    Noita (541/541), so this parser covers the 60- and 92-byte bodies."""
    o = 0
    r = {}
    r['own_guid'], o = guid16(body, o)            # 0x00 track GUID
    r['marker_guid'], o = guid16(body, o)         # 0x10 segment-start marker
    r['u_a'], o = u32(body, o)                    # 0x20
    r['u_b'], o = u32(body, o)                    # 0x24
    r['tail'], o = parse_tagged(body, o)          # 0x28 tagged condition
    r['enum'], o = u32(body, o)                   # <=2 (validated 0x100820e0)
    r['u_next'], o = u32(body, o)
    r['f'], o = f32(body, o)
    r['u_gated'], o = u32(body, o)                # >=0x7f (0x1008e3c0)
    if o != len(body):
        raise ValueError('TRNB misaligned: consumed %d of %d' % (o, len(body)))
    return r


def parse_trtl(body):
    """TRTL body: always empty in Noita (the DLL reader only parses its
    sub-object when the chunk is nonempty or fmt < 0x44)."""
    if body:
        raise ValueError('TRTL nonempty: %d bytes' % len(body))
    return []


def parse_ctrl(body):
    """CTRL body (DLL reader 0x10083f90, fmt 135): GUID, GUID, GUID and a
    u32 property index - 52 bytes fixed. The third GUID is only stored when
    fmt < 0x5a; at fmt 135 the stored GUIDs are the curve GUID, the target
    GUID and the curve GUID again (field 1 == field 3 in every Noita body).
    Property index 0 dominates (1,890), then 4, 1, 3, 22 and DSP parameter
    indices >= 1000."""
    o = 0
    g1, o = guid16(body, o)
    g2, o = guid16(body, o)
    g3, o = guid16(body, o)
    prop, o = u32(body, o)
    if o != len(body):
        raise ValueError('CTRL misaligned: consumed %d of %d' % (o, len(body)))
    return {'guid': g1, 'target_guid': g2, 'curve_guid': g3,
            'property_index': prop}


def _curv_knot(body, o):
    """CURV knot (DLL array reader 0x1008b060): raw word0, f32, f32, u32.
    Word0 is a float parameter value on CTRO-linked curves and a u32 sample
    position on the 204 timeline curves; the raw word is kept here."""
    w0, o = u32(body, o)
    y, o = f32(body, o)
    tan, o = f32(body, o)
    w3, o = u32(body, o)
    return (w0, y, tan, w3), o


def parse_curv(body):
    """CURV body (DLL reader at 0x1008fc26 cluster): GUID, owner GUID (same
    value in every Noita body), bounded array of 16-byte knots. Sizes are
    36 + 16*knots in Noita (52..292 bytes)."""
    o = 0
    g1, o = guid16(body, o)
    g2, o = guid16(body, o)
    knots, o = read_array(body, o, _curv_knot)
    if o != len(body):
        raise ValueError('CURV misaligned: consumed %d of %d' % (o, len(body)))
    return {'guid': g1, 'owner_guid': g2, 'knots': knots}


def _str_bytes(body, o):
    w, o = events.read_varint(body, o)
    return body[o:o + w], o + w


def parse_evtb(body):
    """EVTB body (DLL reader 0x10089770, fmt 135): event GUID, GUID (mostly
    zero), timeline GUID, GUID, GUID, u32, u32, u8 flag, u32 priority,
    GUID array (parameter-sheet/PMLB GUIDs for this event), {string,f32}
    array (user properties), {string,string} array, gated f32/u32/f32/u32,
    GUID array (bus GUIDs), {u32,u32} array (one pair per parameter sheet,
    consistent per parameter GUID), GUID array (empty in Noita)."""
    o = 0
    r = {}
    r['guids'] = []
    for _ in range(5):
        g, o = guid16(body, o)
        r['guids'].append(g)
    r['u50'], o = u32(body, o)
    r['u54'], o = u32(body, o)
    r['flag58'] = body[o]
    o += 1
    r['priority'], o = u32(body, o)
    r['param_sheets'], o = read_array(body, o, _guid_only)

    def _sf(b, oo):
        s, oo = _str_bytes(b, oo)
        fv, oo = f32(b, oo)
        return (s, fv), oo

    def _ss(b, oo):
        s, oo = _str_bytes(b, oo)
        s2, oo = _str_bytes(b, oo)
        return (s, s2), oo

    r['user_props_f'], o = read_array(body, o, _sf)
    r['user_props_s'], o = read_array(body, o, _ss)
    r['f_a'], o = f32(body, o)
    r['u_b'], o = u32(body, o)
    r['f_c'], o = f32(body, o)
    r['u_d'], o = u32(body, o)
    r['bus_guids'], o = read_array(body, o, _guid_only)

    def _uu(b, oo):
        a, oo = u32(b, oo)
        cv, oo = u32(b, oo)
        return (a, cv), oo

    r['param_hash_pairs'], o = read_array(body, o, _uu)
    r['tail_guids'], o = read_array(body, o, _guid_only)
    if o != len(body):
        raise ValueError('EVTB misaligned: consumed %d of %d' % (o, len(body)))
    return r


# FMOD DSP types in FMOD 2.01.05 header order (build/fmod_api/inc/
# fmod_dsp_effects.h). In the 2.01.05 DLL the BEFB reader's jump table at
# 0x10083d4c is the identity map for disk types 0..36, and PMEF entry
# counts match these types' parameter counts (PAN 22, THREE_EQ 6,
# LOWPASS_SIMPLE 1, MULTIBAND_EQ 20), so disk type == this index.
FMOD_DSP_TYPE_NAMES = [
    'UNKNOWN', 'MIXER', 'OSCILLATOR', 'LOWPASS', 'ITLOWPASS', 'HIGHPASS',
    'ECHO', 'FADER', 'FLANGE', 'DISTORTION', 'NORMALIZE', 'LIMITER',
    'PARAMEQ', 'PITCHSHIFT', 'CHORUS', 'VSTPLUGIN', 'WINAMPPLUGIN',
    'ITECHO', 'COMPRESSOR', 'SFXREVERB', 'LOWPASS_SIMPLE', 'DELAY',
    'TREMOLO', 'LADSPAPLUGIN', 'SEND', 'RETURN', 'HIGHPASS_SIMPLE', 'PAN',
    'THREE_EQ', 'FFT', 'LOUDNESS_METER', 'ENVELOPEFOLLOWER',
    'CONVOLUTIONREVERB', 'CHANNELMIX', 'TRANSCEIVER', 'OBJECTPAN',
    'MULTIBAND_EQ',
]


def _check_dsp(body):
    etype = parse_befb(body)['effect_type']
    if etype >= len(FMOD_DSP_TYPE_NAMES):
        raise ValueError('unknown DSP disk type %d' % etype)
    return dsp_type_name(etype)


def dsp_type_name(disk_type):
    if 0 <= disk_type < len(FMOD_DSP_TYPE_NAMES):
        return FMOD_DSP_TYPE_NAMES[disk_type]
    return 'TYPE_%d' % disk_type


def _lists(data, bank, section, list_type):
    """Yield (offset, {fourcc: [body,...]}) for LIST<list_type> items."""
    for p0, sz0 in bank['sections'].get(section, []):
        for p, cid, s, typ in fsb5lib.walk_chunks(data, p0 + 12, p0 + 8 + sz0):
            if cid == b'LIST' and typ == list_type:
                ch = {}
                for q, c2, s2, _ in fsb5lib.walk_chunks(data, p + 12, p + 8 + s):
                    if c2 != b'LIST':
                        ch.setdefault(c2, []).append(data[q + 8:q + 8 + s2])
                yield p, ch


def cmd_check(args):
    strings = events.parse_strings_bank(args.strings)
    stats = collections.Counter()
    bad = []

    def note(kind, bankname, fn):
        try:
            fn()
            stats[(kind, 'ok')] += 1
        except Exception as e:
            stats[(kind, 'err')] += 1
            if len(bad) < 8:
                bad.append((kind, os.path.basename(bankname), str(e)))

    for path in sorted(args.banks):
        data = open(path, 'rb').read()
        bank = fsb5lib.parse_fev(data)
        for _, ch in _lists(data, bank, 'LISTWAIS', b'WAIT'):
            note('INST-wait', path, lambda ch=ch: parse_inst(ch[b'INST'][0]))
        for _, ch in _lists(data, bank, 'LISTMUIS', b'MUIT'):
            note('INST-muit', path, lambda ch=ch: parse_inst(ch[b'INST'][0]))
        for _, ch in _lists(data, bank, 'LISTEVIS', b'EVIT'):
            note('INST-evis', path, lambda ch=ch: parse_inst(ch[b'INST'][0]))
            note('EVIB', path, lambda ch=ch: parse_evib(ch[b'EVIB'][0]))
        for _, ch in _lists(data, bank, 'LISTTLNS', b'TMLN'):
            note('TLNB', path, lambda ch=ch: parse_tlnb(ch[b'TLNB'][0]))
        for _, ch in _lists(data, bank, 'LISTPMLS', b'PMLO'):
            note('PMLB', path, lambda ch=ch: parse_pmlb(ch[b'PMLB'][0]))
            note('CTRO', path, lambda ch=ch: parse_ctro(ch[b'CTRO'][0]))
        for _, ch in _lists(data, bank, 'LISTBEFX', b'BEFF'):
            note('BEFB', path, lambda ch=ch: parse_befb(ch[b'BEFB'][0]))
            note('BEFB-DSP', path, lambda ch=ch: _check_dsp(ch[b'BEFB'][0]))
            if b'PMEF' in ch:
                note('PMEF', path, lambda ch=ch: parse_pmef(ch[b'PMEF'][0]))
        for _, ch in _lists(data, bank, 'LISTPRMS', b'PARM'):
            note('PRMB', path, lambda ch=ch: parse_prmb(ch[b'PRMB'][0]))
        for p0, sz0 in bank['sections'].get('LISTTLNS', []):
            for p, cid, s, typ in fsb5lib.walk_chunks(data, p0 + 12, p0 + 8 + sz0):
                if cid != b'LIST' or typ != b'TMLN':
                    continue
                for q, c2, s2, t2 in fsb5lib.walk_chunks(data, p + 12, p + 8 + s):
                    if c2 == b'LIST' and t2 == b'TRNS':
                        for q3, c3, s3, t3 in fsb5lib.walk_chunks(data, q + 12, q + 8 + s2):
                            if c3 == b'LIST' and t3 == b'TRAN':
                                for q4, c4, s4, _ in fsb5lib.walk_chunks(data, q3 + 12, q3 + 8 + s3):
                                    if c4 == b'TRNB':
                                        note('TRNB', path, lambda b=data[q4 + 8:q4 + 8 + s4]: parse_trnb(b))
                                    elif c4 == b'TRTL':
                                        note('TRTL', path, lambda b=data[q4 + 8:q4 + 8 + s4]: parse_trtl(b))
        for sec, kind, fn in (('LISTCTRS', 'CTRL', parse_ctrl),
                              ('LISTCRVS', 'CURV', parse_curv)):
            for p0, sz0 in bank['sections'].get(sec, []):
                for p, cid, s, typ in fsb5lib.walk_chunks(data, p0 + 12, p0 + 8 + sz0):
                    if cid == kind.encode():
                        note(kind, path, lambda b=data[p + 8:p + 8 + s]: fn(b))
        for _, ch in _lists(data, bank, 'LISTEVTS', b'EVNT'):
            note('EVTB', path, lambda ch=ch: parse_evtb(ch[b'EVTB'][0]))
    for kind in ('INST-wait', 'INST-muit', 'INST-evis', 'EVIB', 'TLNB',
                 'PMLB', 'CTRO', 'BEFB', 'BEFB-DSP', 'PMEF', 'PRMB', 'TRNB', 'TRTL',
                 'CTRL', 'CURV', 'EVTB'):
        print('%-10s ok=%-6d err=%d' % (kind, stats[(kind, 'ok')],
                                        stats[(kind, 'err')]))
    for b in bad:
        print('BAD', b)
    return 1 if any('err' in k and v for k, v in stats.items()) else 0


def cmd_evis(args):
    """Resolve every EVIS instrument: owner tracks, target class, params."""
    strings = events.parse_strings_bank(args.strings)
    for path in args.banks:
        data = open(path, 'rb').read()
        bank = fsb5lib.parse_fev(data)
        # track GUID -> event path, from EVTB slots 0x20/0x30/0x40
        track_owner = {}
        for _, ch in _lists(data, bank, 'LISTEVTS', b'EVNT'):
            body = ch[b'EVTB'][0]
            ev = strings.get(body[:16], events.guid_str(body[:16]))
            for off in (0x20, 0x30, 0x40):
                g = body[off:off + 16]
                if any(g):
                    track_owner.setdefault(g, ev)
        # timeline track GUIDs from TRNB (TRNS/TRAN/TRNB[0x10])
        trk_owner = {}
        for _, ch in _lists(data, bank, 'LISTTLNS', b'TMLN'):
            pass  # TRNS handling is in the census below via raw walk
        for p0, sz0 in bank['sections'].get('LISTTLNS', []):
            for p, cid, s, typ in fsb5lib.walk_chunks(data, p0 + 12, p0 + 8 + sz0):
                if cid == b'LIST' and typ == b'TMLN':
                    tlnb = None
                    for q, c2, s2, _ in fsb5lib.walk_chunks(data, p + 12, p + 8 + s):
                        if c2 == b'TLNB':
                            tlnb = data[q + 8:q + 8 + s2]
                        elif c2 == b'LIST':
                            for q3, c3, s3, t3 in fsb5lib.walk_chunks(data, q + 12, q + 8 + s2):
                                if c3 == b'LIST' and t3 == b'TRAN':
                                    for q4, c4, s4, _ in fsb5lib.walk_chunks(data, q3 + 12, q3 + 8 + s3):
                                        if c4 == b'TRNB':
                                            tb = data[q4 + 8:q4 + 8 + s4]
                                            if tlnb:
                                                eg = parse_tlnb(tlnb)['own_guid']
                                                trk_owner[tb[16:32]] = strings.get(eg, events.guid_str(eg))
        # parameter-sheet index: EVIB own GUID -> PMLB parameter path
        pmlb_owner = {}
        for _, ch in _lists(data, bank, 'LISTPMLS', b'PMLO'):
            pm = parse_pmlb(ch[b'PMLB'][0])
            pname = strings.get(pm['param_guid'],
                                events.guid_str(pm['param_guid']))
            for ig in pm['instruments']:
                pmlb_owner.setdefault(ig, pname)
        for p, ch in _lists(data, bank, 'LISTEVIS', b'EVIT'):
            ev = parse_evib(ch[b'EVIB'][0])
            inst = parse_inst(ch[b'INST'][0])
            tgt = strings.get(ev['target_guid'], events.guid_str(ev['target_guid']))
            owner = (track_owner.get(inst['track_guid']) or
                     track_owner.get(inst['guid60']) or
                     trk_owner.get(inst['track_guid']) or
                     trk_owner.get(inst['guid60']) or
                     pmlb_owner.get(ev['own_guid']) or
                     ('zero-track' if not any(inst['track_guid']) else '?'))
            nested = strings.get(inst['nested_guid'],
                                 events.guid_str(inst['nested_guid']))
            params = [(a, strings.get(g, events.guid_str(g))[:44], f)
                      for a, g, f in ev['params']]
            print('%s EVIS@%#x inst=%d flags=%d enum78=%d nested=%s/%d/%d '
                  'tail=%d owner=%s target=%s params=%s' % (
                      os.path.basename(path), p, len(ch[b'INST'][0]),
                      inst['flags_a8'], inst['enum78'], nested,
                      inst['nested_enum'], inst['nested_u32'],
                      len(inst['tail']), owner, tgt, params))


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('--strings', default=STRINGS_DEFAULT)
    sub = ap.add_subparsers(dest='cmd', required=True)
    sp = sub.add_parser('check')
    sp.add_argument('banks', nargs='+')
    sp.set_defaults(fn=cmd_check)
    sp = sub.add_parser('evis')
    sp.add_argument('banks', nargs='+')
    sp.set_defaults(fn=cmd_evis)
    args = ap.parse_args()
    sys.exit(args.fn(args))


if __name__ == '__main__':
    main()
