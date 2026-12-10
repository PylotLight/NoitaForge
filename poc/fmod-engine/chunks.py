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


def _sb_nested(body, o):
    """*SB nested block shared by GBSB/MBSB (DLL 0x10085460 via the GBUS
    handler at 0x10083de3): u16 bound, GUID, u32, u32; seek to start+bound.
    In GBSB the nested GUID varies per bus; in MBSB it is all zero."""
    bound, o = u16(body, o)
    start = o
    g, o = guid16(body, o)
    e, o = u32(body, o)
    v, o = u32(body, o)
    return (g, e, v), start + bound


def parse_gbsb(body):
    """GBSB/MBSB/RBSB/IBSB body (42 bytes in all Noita banks): own GUID plus
    the nested bounded block (GUID, u32, u32)."""
    o = 0
    own, o = guid16(body, o)
    (ng, ne, nv), o = _sb_nested(body, o)
    if o != len(body):
        raise ValueError('*SB misaligned: consumed %d of %d' % (o, len(body)))
    return {'own_guid': own, 'nested_guid': ng, 'nested_enum': ne,
            'nested_u32': nv}


def parse_bus(body):
    """BUS body (DLL reader 0x10083e71 in the GBUS handler, fmt 135): u8
    flag, u32 enum (reader 0x100977a0, direct u32 at fmt>=0x3b), GUID array
    a1 (reader 0x1008c170), GUID array a2, bounded float pair (sub-reader
    0x10084760: u16 bound, two f32, seek to start+bound), GUID array a3
    (reader 0x1008c950, fmt>=0x6c), two gated u32s (0x1008e340 @0x42), two
    u32 arrays (reader 0x1008abd0, fmt>=0x5b), gated u32 (0x1008e340 @0x6f).
    For MBUS the a1 array is the effect chain (BEFB GUIDs; the PAN effect
    carries the event 3D min/max distance at PMEF indices 12/13)."""
    o = 0
    r = {}
    r['flag'] = body[o]
    o += 1
    r['enum'], o = u32(body, o)
    r['a1'], o = read_array(body, o, _guid_only)
    r['a2'], o = read_array(body, o, _guid_only)
    bound, o = u16(body, o)
    start = o
    r['pair_a'], o = f32(body, o)
    r['pair_b'], o = f32(body, o)
    o = start + bound
    r['a3'], o = read_array(body, o, _guid_only)
    r['gate42_a'], o = u32(body, o)
    r['gate42_b'], o = u32(body, o)
    r['u32s_a'], o = read_array(body, o, lambda b, oo: u32(b, oo))
    r['u32s_b'], o = read_array(body, o, lambda b, oo: u32(b, oo))
    r['gate6f'], o = u32(body, o)
    if o != len(body):
        raise ValueError('BUS misaligned: consumed %d of %d' % (o, len(body)))
    return r


def parse_modb(body):
    """MODB body (DLL reader 0x1008a4e0, fmt 135): u16 bound, GUID g1,
    GUID g2, u32 ua, u32 type, gated u32 uc (fmt>=0x55), seek to
    start+bound (the bound covers the 44 fixed bytes after it), then a
    type switch on the second u32 (jump table at 0x1008a7d4):
    type 0: 10 floats + gated float (0x1008e480 @0x74) - 44 bytes;
    type 1: one float - 4 bytes;
    type 2: 5 floats + gated bool byte (0x1008e620 @0x7d) - 21 bytes
    (unobserved in Noita: only types 0 (127) and 1 (829) occur);
    type 3: u32, u32, 4 floats - 24 bytes (also unobserved).
    Bodies are 50 (type 1) or 90 (type 0) bytes in Noita's banks."""
    o = 0
    bound, o = u16(body, o)
    start = o
    g1, o = guid16(body, o)
    g2, o = guid16(body, o)
    ua, o = u32(body, o)
    typ, o = u32(body, o)
    uc, o = u32(body, o)
    o = start + bound
    r = {'bound': bound, 'g1': g1, 'g2': g2, 'ua': ua, 'type': typ, 'uc': uc}
    if typ == 0:
        vals = []
        for _ in range(10):
            v, o = f32(body, o)
            vals.append(v)
        gated, o = f32(body, o)
        r['floats'], r['gated'] = vals, gated
    elif typ == 1:
        v, o = f32(body, o)
        r['f'] = v
    elif typ == 2:
        vals = []
        for _ in range(5):
            v, o = f32(body, o)
            vals.append(v)
        r['floats'] = vals
        r['flag'] = body[o]
        o += 1
    elif typ == 3:
        r['u_pair'] = []
        for _ in range(2):
            v, o = u32(body, o)
            r['u_pair'].append(v)
        vals = []
        for _ in range(4):
            v, o = f32(body, o)
            vals.append(v)
        r['floats'] = vals
    else:
        raise ValueError('MODB bad type %d' % typ)
    if o != len(body):
        raise ValueError('MODB misaligned: consumed %d of %d' % (o, len(body)))
    return r


def parse_prop(body):
    """PROP body (DLL reader 0x100852d0 in the GBUS handler, fmt 135; the
    PRPS list reader): u32 key (lookup id for the property object), u16,
    u16, GUID, GUID array (reader 0x1008c050), GUID array (reader
    0x1008c5f0). PROP bodies occur only inside GBUS PRPS lists in Noita
    (527); MODU PRPS lists are always empty."""
    o = 0
    key, o = u32(body, o)
    h1, o = u16(body, o)
    h2, o = u16(body, o)
    g, o = guid16(body, o)
    a1, o = read_array(body, o, _guid_only)
    a2, o = read_array(body, o, _guid_only)
    if o != len(body):
        raise ValueError('PROP misaligned: consumed %d of %d' % (o, len(body)))
    return {'key': key, 'h1': h1, 'h2': h2, 'guid': g, 'a1': a1, 'a2': a2}


def parse_spib(body):
    """SPIB body (scatterer instrument, DLL reader 0x10085cb0, fmt 135):
    GUID, u32, u32, float pair (reader 0x10081f70: two f32), gated u32
    (0x1008e340 @0x39), gated f32 (0x1008e440 @0x5e), enum pair
    (0x100820e0: u32 validated <=2, then u32; fmt>=0x85). 48 bytes in all
    16 Noita bodies. The fmt<0x68 branch (two legacy f32 reads into stack
    slots) is skipped at fmt>=0x68."""
    o = 0
    r = {}
    r['own_guid'], o = guid16(body, o)
    r['u_a'], o = u32(body, o)
    r['u_b'], o = u32(body, o)
    r['pair_a'], o = f32(body, o)
    r['pair_b'], o = f32(body, o)
    r['gate39'], o = u32(body, o)
    r['gate5e'], o = f32(body, o)
    r['enum'], o = u32(body, o)
    r['u_next'], o = u32(body, o)
    if o != len(body):
        raise ValueError('SPIB misaligned: consumed %d of %d' % (o, len(body)))
    return r


def _plst_elem(body, o):
    g, o = guid16(body, o)
    f, o = f32(body, o)
    return (g, f), o


def parse_plst(body):
    """PLST body (playlist, DLL reader 0x10084fa0, fmt 135): u32 validated
    <=4, u32 validated <=2, bounded array of {GUID, f32} items (20-byte
    elements). A trailing bool is read only at fmt 0x65..0x67."""
    o = 0
    a, o = u32(body, o)
    b, o = u32(body, o)
    items, o = read_array(body, o, _plst_elem)
    if o != len(body):
        raise ValueError('PLST misaligned: consumed %d of %d' % (o, len(body)))
    return {'ua': a, 'ub': b, 'items': items}


def _str_bytes(body, o):
    w, o = events.read_varint(body, o)
    return body[o:o + w], o + w


def parse_sefb(body):
    """SEFB body (DLL reader 0x100885c0 in the SEFF handler, fmt 135):
    GUID, GUID, f32, gated bool byte (0x1008e620 @0x3d). 37 bytes in all
    238 Noita bodies. The enclosing LIST/SEFF item also carries a PRPS
    property list (read by 0x10088170), as do SNAP items."""
    o = 0
    g1, o = guid16(body, o)
    g2, o = guid16(body, o)
    f, o = f32(body, o)
    flag = body[o]
    o += 1
    if o != len(body):
        raise ValueError('SEFB misaligned: consumed %d of %d' % (o, len(body)))
    return {'guid': g1, 'target_guid': g2, 'f': f, 'flag': flag}


def _snap_elem(body, o):
    """SNAP array element (DLL array reader 0x1008d4b0): u32 key, GUID,
    u32, f32 - 28 bytes (the uniform bound in every Noita body)."""
    key, o = u32(body, o)
    g, o = guid16(body, o)
    u, o = u32(body, o)
    f, o = f32(body, o)
    return (key, g, u, f), o


def parse_snab(body):
    """SNAB body (DLL reader 0x10088850 in the SNAP handler, fmt 135):
    GUID, u32, bounded array of 28-byte {u32, GUID, u32, f32} entries
    (reader 0x1008d4b0), bool byte (0x10089660), u32, gated f32
    (0x1008e480 @0x33). Sizes are 61 + 28*n in Noita (n = 1,3,8,12,15)."""
    o = 0
    g, o = guid16(body, o)
    ua, o = u32(body, o)
    entries, o = read_array(body, o, _snap_elem)
    flag = body[o]
    o += 1
    ub, o = u32(body, o)
    f, o = f32(body, o)
    if o != len(body):
        raise ValueError('SNAB misaligned: consumed %d of %d' % (o, len(body)))
    return {'guid': g, 'ua': ua, 'entries': entries, 'flag': flag,
            'ub': ub, 'f': f}


def parse_scef(body):
    """SCEF body (DLL reader 0x100886b0, fmt 135): GUID, bool byte,
    GUID array (reader 0x1008e0d0 into obj+0x34), GUID array (reader
    0x1008e270 @fmt>=0x53 into obj+0x40). A seek-skip (0x10097840) runs
    only at fmt 0x4a..0x5a. 39 bytes in both Noita bodies (arrays of 1
    and 0 GUIDs)."""
    o = 0
    g, o = guid16(body, o)
    flag = body[o]
    o += 1
    a1, o = read_array(body, o, _guid_only)
    a2, o = read_array(body, o, _guid_only)
    if o != len(body):
        raise ValueError('SCEF misaligned: consumed %d of %d' % (o, len(body)))
    return {'guid': g, 'flag': flag, 'a1': a1, 'a2': a2}


def _elem_ff(body, o):
    a, o = f32(body, o)
    b, o = f32(body, o)
    return (a, b), o


def parse_map(body):
    """MAP body (DLL reader 0x10084610, fmt 135): GUID, bounded array of
    {f32, f32} knots (8-byte elements). Sizes are 20 + 8*n in Noita."""
    o = 0
    g, o = guid16(body, o)
    knots, o = read_array(body, o, _elem_ff)
    if o != len(body):
        raise ValueError('MAP misaligned: consumed %d of %d' % (o, len(body)))
    return {'guid': g, 'knots': knots}


def parse_evtb(body):
    """EVTB body (DLL reader 0x10089770, fmt 135): event GUID, GUID (mostly
    zero), timeline GUID, IBSB (instrument bus) GUID, MBUS (master bus)
    GUID, u32, u32, u8 flag, u32 priority,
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


# ---------------------------------------------------------------------------
# Parameter ID hash (DLL 0x100b7c40 -> SpookyHash short path 0x10001040).
#
# FMOD_STUDIO_PARAMETER_ID {data1, data2} for a parameter is synthesized at
# runtime from the parameter GUID by DLL function 0x100b7c40: the GUID is
# hashed in four chunks (Data1 4 bytes, Data2 2, Data3 2, Data4 8) with
# state (data1, data2) carried between chunks, each chunk going through
# the 32-bit SpookyHash short-input path at 0x10001040 (seeds folded in as
# state = seed + len + 0xdeadbeef). The EVTB {u32, u32} pairs are exactly
# these IDs, stored per parameter sheet; verified byte-exact for all 48
# Noita parameters and against the oracle's GetParameterDescriptionByIndex
# IDs. The >12-byte block loop of 0x10001040 exists in the DLL but this
# caller never reaches it (all chunks are <= 8 bytes), so only the short
# path is implemented here.
_M32 = 0xffffffff


def _rol32(x, n):
    return ((x << n) | (x >> (32 - n))) & _M32


def _ror32(x, n):
    return ((x >> n) | (x << (32 - n))) & _M32


def spooky_chunk(data, s1, s2):
    """DLL 0x10001040 short path (len <= 12): hash one chunk with carried
    32-bit state (s1, s2), returning the new (data1, data2)."""
    ln = len(data)
    if ln > 12:
        raise ValueError('spooky_chunk: len %d > 12 (block loop not '
                         'implemented; the parameter-ID caller never '
                         'reaches it)' % ln)
    edi = (s1 + ln + 0xDEADBEEF + s2) & _M32
    esi = (s1 + ln + 0xDEADBEEF) & _M32
    ecx = esi
    if ln == 0:
        return edi, ecx

    def u32(off):
        return struct.unpack_from('<I', data + b'\0' * 4, off)[0]

    def u16(off):
        return struct.unpack_from('<H', data, off)[0]

    if ln >= 9:
        if ln == 9:
            edi = (edi + data[8]) & _M32
        elif ln == 10:
            edi = (edi + u16(8)) & _M32
        elif ln == 11:
            edi = (edi + (u32(8) & 0xFFFFFF)) & _M32
        else:
            edi = (edi + u32(8)) & _M32
    if ln >= 5:
        if ln == 5:
            ecx = (ecx + data[4]) & _M32
        elif ln == 6:
            ecx = (ecx + u16(4)) & _M32
        elif ln == 7:
            ecx = (ecx + (u32(4) & 0xFFFFFF)) & _M32
        else:
            ecx = (ecx + u32(4)) & _M32
        esi = (esi + u32(0)) & _M32
    elif ln == 4:
        esi = (esi + u32(0)) & _M32
    elif ln == 3:
        esi = (esi + (u32(0) & 0xFFFFFF)) & _M32
    elif ln == 2:
        esi = (esi + u16(0)) & _M32
    else:
        esi = (esi + data[0]) & _M32
    w = esi
    edi ^= ecx
    edi = (edi - _rol32(ecx, 14)) & _M32
    esi = ((edi ^ w) - _rol32(edi, 11)) & _M32
    ecx ^= esi
    ecx = (ecx - _ror32(esi, 7)) & _M32
    edi ^= ecx
    edi = (edi - _rol32(ecx, 16)) & _M32
    edx = ((edi ^ esi) - _rol32(edi, 4)) & _M32
    ecx ^= edx
    ecx = (ecx - _rol32(edx, 14)) & _M32
    edi ^= ecx
    edi = (edi - _ror32(ecx, 8)) & _M32
    return edi, ecx


def guid_to_param_id(guid):
    """FMOD_STUDIO_PARAMETER_ID (data1, data2) for a 16-byte parameter
    GUID, per DLL 0x100b7c40 (chunked 4/2/2/8 with carried state)."""
    s1 = s2 = 0
    for off, ln in ((0, 4), (4, 2), (6, 2), (8, 8)):
        s1, s2 = spooky_chunk(guid[off:off + ln], s1, s2)
    return s1, s2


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
        # Pass 7: instrument items also carry LIST/PRPS PROP bodies
        # (controllers/modulators on instruments); count them too so
        # the census matches runtime/fmodbank.c's walk.
        for _sec, _lt in (('LISTWAIS', b'WAIT'), ('LISTMUIS', b'MUIT'),
                          ('LISTEVIS', b'EVIT'), ('LISTSPIS', b'SPIT')):
            for p0, sz0 in bank['sections'].get(_sec, []):
                for p, cid, s, typ in fsb5lib.walk_chunks(data, p0 + 12, p0 + 8 + sz0):
                    if cid != b'LIST' or typ != _lt:
                        continue
                    for q, c2, s2, t2 in fsb5lib.walk_chunks(data, p + 12, p + 8 + s):
                        if c2 == b'LIST' and t2 == b'PRPS':
                            for q3, c3, s3, _ in fsb5lib.walk_chunks(data, q + 12, q + 8 + s2):
                                if c3 == b'PROP':
                                    note('PROP', path, lambda b=data[q3 + 8:q3 + 8 + s3]: parse_prop(b))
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
        # bus sections: *SB + BUS + PRPS/PROP (GBUS/MBUS/RBUS/IBUS share the
        # BUS body reader; *SB bodies share the GBSB layout)
        for sec, lt, sbk in (('LISTGBSS', b'GBUS', b'GBSB'),
                             ('LISTMBSS', b'MBUS', b'MBSB'),
                             ('LISTRBSS', b'RBUS', b'RBSB'),
                             ('LISTIBSS', b'IBUS', b'IBSB')):
            for p0, sz0 in bank['sections'].get(sec, []):
                for p, cid, s, typ in fsb5lib.walk_chunks(data, p0 + 12, p0 + 8 + sz0):
                    if cid != b'LIST' or typ != lt:
                        continue
                    for q, c2, s2, t2 in fsb5lib.walk_chunks(data, p + 12, p + 8 + s):
                        if c2 == sbk:
                            note('*SB', path, lambda b=data[q + 8:q + 8 + s2]: parse_gbsb(b))
                        elif c2 == b'BUS ':
                            note('BUS', path, lambda b=data[q + 8:q + 8 + s2]: parse_bus(b))
                        elif c2 == b'LIST' and t2 == b'PRPS':
                            for q3, c3, s3, _ in fsb5lib.walk_chunks(data, q + 12, q + 8 + s2):
                                if c3 == b'PROP':
                                    note('PROP', path, lambda b=data[q3 + 8:q3 + 8 + s3]: parse_prop(b))
        for _, ch in _lists(data, bank, 'LISTMODS', b'MODU'):
            note('MODB', path, lambda ch=ch: parse_modb(ch[b'MODB'][0]))
        for _, ch in _lists(data, bank, 'LISTSPIS', b'SPIT'):
            note('SPIB', path, lambda ch=ch: parse_spib(ch[b'SPIB'][0]))
            if b'PLST' in ch:
                note('PLST', path, lambda ch=ch: parse_plst(ch[b'PLST'][0]))
        for _, ch in _lists(data, bank, 'LISTMUIS', b'MUIT'):
            if b'PLST' in ch:
                note('PLST', path, lambda ch=ch: parse_plst(ch[b'PLST'][0]))
        # send effects and snapshots: LIST/SEFF (SEFB + PRPS) and
        # LIST/SNAP (SNAB + PRPS); PRPS holds PROP bodies like the bus lists.
        for sec, lt, bk, kind, fn in (('LISTSEFX', b'SEFF', b'SEFB',
                                       'SEFB', parse_sefb),
                                      ('LISTSNAS', b'SNAP', b'SNAB',
                                       'SNAB', parse_snab)):
            for p0, sz0 in bank['sections'].get(sec, []):
                for p, cid, s, typ in fsb5lib.walk_chunks(data, p0 + 12, p0 + 8 + sz0):
                    if cid != b'LIST' or typ != lt:
                        continue
                    for q, c2, s2, t2 in fsb5lib.walk_chunks(data, p + 12, p + 8 + s):
                        if c2 == bk:
                            note(kind, path, lambda b=data[q + 8:q + 8 + s2]: fn(b))
                        elif c2 == b'LIST' and t2 == b'PRPS':
                            for q3, c3, s3, _ in fsb5lib.walk_chunks(data, q + 12, q + 8 + s2):
                                if c3 == b'PROP':
                                    note('PROP', path, lambda b=data[q3 + 8:q3 + 8 + s3]: parse_prop(b))
        for p0, sz0 in bank['sections'].get('LISTSCFX', []):
            for p, cid, s, typ in fsb5lib.walk_chunks(data, p0 + 12, p0 + 8 + sz0):
                if cid == b'SCEF':
                    note('SCEF', path, lambda b=data[p + 8:p + 8 + s]: parse_scef(b))
        for p0, sz0 in bank['sections'].get('LISTMPGS', []):
            for p, cid, s, typ in fsb5lib.walk_chunks(data, p0 + 12, p0 + 8 + sz0):
                if cid == b'MAP ':
                    note('MAP', path, lambda b=data[p + 8:p + 8 + s]: parse_map(b))
    for kind in ('INST-wait', 'INST-muit', 'INST-evis', 'EVIB', 'TLNB',
                 'PMLB', 'CTRO', 'BEFB', 'BEFB-DSP', 'PMEF', 'PRMB', 'TRNB', 'TRTL',
                 'CTRL', 'CURV', 'EVTB', '*SB', 'BUS', 'PROP', 'MODB', 'SPIB', 'PLST',
                 'SEFB', 'SNAB', 'SCEF', 'MAP'):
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
