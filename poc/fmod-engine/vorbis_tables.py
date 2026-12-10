"""
vorbis_tables — harvest FMOD's Vorbis setup (codebook) packets from a Windows
FMOD DLL (PE32), keyed by the CRC32 that FSB5 samples reference.

Why this exists: FSB5 Vorbis samples do NOT carry the Vorbis setup header —
each sample's VORBISDATA chunk holds only a CRC32 identifying which prebuilt
setup packet FMOD used. FMOD's runtime binary contains a table of these
packets. Noita ships fmod.dll, so we can extract exactly the tables its banks
reference — no download, no guessing.

Method (after HearthSim/python-fsb5's scripts/generate_vorbis_header_lookup.py,
MIT): locate the DLL's table of 24-byte entries
    {u32 buf1, u32 len1, u32 crc32, u32 buf2, u32 ofs, u32 len2}
by finding 4-byte VA references to each b'\\x05vorbis' occurrence, then walk
entries. Each entry describes a setup header blob, possibly split across two
buffers. We self-check every candidate: assembled bytes must start with
0x05 'vorbis' and their CRC32 must equal the entry's crc32 field.

This is a research/POC harvest; a shipping tool would run it once at build
time and bundle the (tiny) table.
"""
import struct
import zlib


def _parse_pe_sections(data):
    if data[:2] != b'MZ':
        raise ValueError('not a PE file')
    e_lfanew = struct.unpack_from('<I', data, 0x3C)[0]
    if data[e_lfanew:e_lfanew + 4] != b'PE\0\0':
        raise ValueError('not a PE file (no NT headers)')
    off = e_lfanew + 4
    nsections, = struct.unpack_from('<H', data, off + 2)[0:1]
    sizeopt, = struct.unpack_from('<H', data, off + 16)[0:1]
    opt = off + 20
    magic, = struct.unpack_from('<H', data, opt)[0:1]
    if magic != 0x10B:
        raise ValueError(f'expected PE32 (magic {magic:#x}); this harvester handles 32-bit DLLs')
    image_base, = struct.unpack_from('<I', data, opt + 0x1C)[0:1]
    sections_off = opt + sizeopt
    secs = []
    for i in range(nsections):
        s = sections_off + 40 * i
        name = data[s:s + 8].rstrip(b'\x00').decode('latin1')
        vsize, va, rawsize, rawoff = struct.unpack_from('<IIII', data, s + 8)[0:4]
        secs.append({'name': name, 'va': va + image_base, 'vsize': vsize or rawsize,
                     'rawsize': rawsize, 'rawoff': rawoff})
    return secs, image_base


def _va_to_off(secs, va, data_len):
    for s in secs:
        if s['va'] <= va < s['va'] + max(s['vsize'], s['rawsize']):
            o = va - s['va'] + s['rawoff']
            return o if 0 <= o and o < data_len else None
    return None


def harvest_from_dll(path, want_crcs=None):
    """Return {crc32: setup_header_bytes} for every Vorbis setup packet found
    in a 32-bit FMOD DLL. want_crcs: optional set to filter (None = all)."""
    data = open(path, 'rb').read()
    n = len(data)
    secs, _image_base = _parse_pe_sections(data)

    # 1. every b'\x05vorbis' occurrence -> candidate packet VAs
    vas = set()
    i = data.find(b'\x05vorbis')
    while i != -1:
        # VA of this file offset
        for s in secs:
            if s['rawoff'] <= i < s['rawoff'] + s['rawsize']:
                vas.add(s['va'] + (i - s['rawoff']))
                break
        i = data.find(b'\x05vorbis', i + 1)
    if not vas:
        return {}

    # 2. find 4-byte LE references to those VAs -> candidate table entries.
    # Entries are 24 bytes: {buf1, len1, crc, buf2, ofs, len2}. A reference can
    # land on the buf1 field (plain packet, entry starts at the ref) or on the
    # buf2 field (split packet whose main buffer is the \x05vorbis blob, entry
    # starts 12 bytes earlier). Try both alignments; the CRC self-check filters.
    table = {}

    def try_entry(r):
        if r < 0 or r + 24 > n:
            return
        buf1, len1, crc, buf2, ofs, len2 = struct.unpack_from('<IIIIII', data, r)[0:6]
        if not (crc and 0 < len1 <= 8192 and len2 <= 8192 and buf1):
            return
        o1 = _va_to_off(secs, buf1, n)
        o2 = _va_to_off(secs, buf2, n) if buf2 else None
        if o1 is None or (buf2 and o2 is None):
            return
        # assembly per python-fsb5's generator: base = buf2 if present,
        # then patch hdr[ofs:ofs+len2] from buf1
        base = o2 if buf2 else o1
        hdr = bytearray(data[base:base + len1])
        if len(hdr) < len1:
            return
        if buf2:
            if ofs + len2 > len1 or o1 + len2 > n:
                return
            hdr[ofs:ofs + len2] = data[o1:o1 + len2]
        if bytes(hdr[:7]) == b'\x05vorbis' and zlib.crc32(bytes(hdr)) & 0xFFFFFFFF == crc:
            if want_crcs is None or crc in want_crcs:
                table[crc] = bytes(hdr)

    for va in vas:
        word = struct.pack('<I', va)
        r = data.find(word)
        while r != -1:
            try_entry(r)
            try_entry(r - 12)
            r = data.find(word, r + 1)
    return table


def collect_wanted_crcs(fsb5_samples):
    """fsb5_samples: iterable of dicts with 'chunks' (parse_fsb5 Sample objects)."""
    crcs = set()
    for s in fsb5_samples:
        vd = s.chunks.get('VORBISDATA')
        if vd and len(vd) >= 4:
            crcs.add(struct.unpack_from('<I', vd, 0)[0])
    return crcs