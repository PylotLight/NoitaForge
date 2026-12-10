"""
fsb5lib — parser for FMOD's FSB5 sample-bank container, as embedded in Noita's
FEV (.bank) RIFF files.

Research POC for NoitaForge. Format references:
  - AssetRipper/Fmod5Sharp  (FsbLoader.cs / FmodAudioHeader.cs / FmodSampleMetadata.cs)
  - HearthSim/python-fsb5   (fsb5/__init__.py)
  - fuckula/rebank          (FEV bank walking, SNDH table)
  - vgmstream fadpcm_decoder.c (FADPCM algorithm)

FEV bank layout (what Noita's data/audio/Desktop/*.bank are):
  "RIFF" <u32 size> "FEV " <chunks...>
    "FMT "  payload: u32 fmt_version (0x87 = 135 for Noita / FMOD 2.01.05), u32 ?
    "LIST" type "PROJ"
       sections keyed by 4cc: BNKI, LISTxxxx (metadata), SNDH, STDT, STBL, HASH, ...
       "SNDH": u32 count? then count x (u32 offset, u32 size) — each points at an
               embedded FSB5 container (also present as a top-level "SND " chunk).
  The metadata sections (LISTEVTS/EVTB events, LISTWAIS/WAIT instruments, LISTWAVS
  waveform descriptors, ...) map events -> instruments -> waveform -> FSB5 sample
  index. ReBank's rebank.py documents that chain; strings.bank maps GUIDs to paths.

FSB5 container layout (little-endian):
  0x00 "FSB5"
  0x04 u32 version        (1 observed in Noita; 0 gets a 0x40-byte header)
  0x08 u32 num_samples
  0x0C u32 size_of_sample_headers
  0x10 u32 size_of_name_table
  0x14 u32 size_of_data
  0x18 u32 audio_type     (SoundFormat enum below; Noita: 15=VORBIS, 2=PCM16)
  0x1C u32 0
  0x20 u32 flags          (version==0: extra u32 here, header is 0x40 bytes)
  0x24 u64 hash_lo, 0x30 u64 hash_hi, 0x34 u64 unknown
  header size = 0x3C (version != 0) or 0x40 (version == 0)
  then num_samples x 8-byte sample headers:
      bit 0      : has chunks
      bits 1-4   : frequency id (index into freq table, unless FREQUENCY chunk)
      bits 5-6   : channel code 0->1, 1->2, 2->6, 3->8 channels
      bits 7-33  : data offset, in units of 32 bytes, relative to data section
      bits 34-63 : sample count (frames per channel)
    followed by chunks while "more" bit set:
      u32: bit0 more, bits1-24 size, bits25-31 type
      types: 1 CHANNELS(u8) 2 FREQUENCY(u32) 3 LOOP(u32,u32) 4 COMMENT 6 XMASEEK
             7 DSPCOEFF 9 ATRAC 10 XWMA 11 VORBISDATA(u32 crc32 + padding) ...
  then name table: num_samples x u32 offsets (relative to name-table start),
    then null-terminated names.
  then data section: sample i occupies [off_i, off_{i+1}) (last: dataSize).
"""
import struct

# ------------------------------------------------------------------ FEV bank

def walk_chunks(data, start, end):
    """Yield (offset, fourcc, size, list_type) for RIFF-style chunks in [start, end)."""
    p = start
    while p + 8 <= end:
        cid = data[p:p + 4]
        sz = struct.unpack_from('<I', data, p + 4)[0]
        typ = data[p + 8:p + 12] if cid == b'LIST' else None
        yield p, cid, sz, typ
        p += 8 + sz + (sz & 1)


def parse_fev(data):
    """Parse a Noita FEV bank -> dict with sections + embedded FSB5 blobs.

    Returns {'fmt_version': int, 'sections': {name: [(off,size),...]},
             'fsbs': [{'offset','size','header':FSB5Header}], 'data': bytes}
    """
    if data[:4] != b'RIFF' or data[8:12] != b'FEV ':
        raise ValueError('not an FEV bank')
    fmt_version = struct.unpack_from('<I', data, 20)[0]
    proj = None
    for p, cid, sz, typ in walk_chunks(data, 12, len(data)):
        if cid == b'LIST' and typ == b'PROJ':
            proj = (p, sz)
            break
    if proj is None:
        raise ValueError('no LIST PROJ')
    sections = {}
    for p, cid, sz, typ in walk_chunks(data, proj[0] + 12, proj[0] + 8 + sz):
        key = (cid + (typ or b'')).decode('latin1')
        sections.setdefault(key, []).append((p, sz))
    fsbs = []
    for p, sz in sections.get('SNDH', []):
        h = data[p + 8:p + 8 + sz]
        n = (sz - 4) // 8
        for i in range(n):
            off, size = struct.unpack_from('<II', h, 4 + 8 * i)
            if off and data[off:off + 4] == b'FSB5':
                fsbs.append({'offset': off, 'size': size, 'header': parse_fsb5_header(data, off)})
    return {'fmt_version': fmt_version, 'sections': sections, 'fsbs': fsbs, 'data': data}


# ------------------------------------------------------------------ FSB5

SOUND_FORMATS = {
    0: 'NONE', 1: 'PCM8', 2: 'PCM16', 3: 'PCM24', 4: 'PCM32', 5: 'PCMFLOAT',
    6: 'GCADPCM', 7: 'IMAADPCM', 8: 'VAG', 9: 'HEVAG', 10: 'XMA', 11: 'MPEG',
    12: 'CELT', 13: 'AT9', 14: 'XWMA', 15: 'VORBIS', 16: 'FADPCM', 17: 'OPUS',
}

CHUNK_TYPES = {1: 'CHANNELS', 2: 'FREQUENCY', 3: 'LOOP', 4: 'COMMENT', 6: 'XMASEEK',
               7: 'DSPCOEFF', 9: 'AT9CFG', 10: 'XWMADATA', 11: 'VORBISDATA',
               13: 'PEAKVOLUME', 14: 'VORBISINTRALAYERS', 15: 'OPUSDATALEN'}

# frequency id -> Hz. Fmod5Sharp's table (0..10); python-fsb5 differs on id 3.
# Noita's samples carry explicit FREQUENCY chunks, so this is only a fallback.
FREQ_TABLE = {0: 4000, 1: 8000, 2: 11000, 3: 12000, 4: 16000, 5: 22050,
              6: 24000, 7: 32000, 8: 44100, 9: 48000, 10: 96000}


class FSB5Header:
    __slots__ = ('version', 'num_samples', 'size_of_sample_headers', 'size_of_name_table',
                 'size_of_data', 'audio_type', 'audio_type_name', 'flags', 'header_size',
                 'hash')

    def __repr__(self):
        return (f'FSB5Header(v{self.version}, {self.num_samples} samples, '
                f'{self.audio_type_name}, data={self.size_of_data:,}B)')


def parse_fsb5_header(data, off):
    if data[off:off + 4] != b'FSB5':
        raise ValueError(f'no FSB5 magic at {off:#x}')
    h = FSB5Header()
    (h.version, h.num_samples, h.size_of_sample_headers, h.size_of_name_table,
     h.size_of_data, atype, _zero, h.flags) = struct.unpack_from('<8I', data, off + 4)
    h.audio_type = atype
    h.audio_type_name = SOUND_FORMATS.get(atype, f'?{atype}')
    h.hash = struct.unpack_from('<QQ', data, off + 0x24)
    h.header_size = 0x40 if h.version == 0 else 0x3C
    return h


def _bits(val, start, length):
    return (val >> start) & ((1 << length) - 1)


class Sample:
    __slots__ = ('index', 'name', 'frequency', 'channels', 'data_offset', 'sample_count',
                 'chunks', 'data')

    def __repr__(self):
        return (f'#{self.index} {self.name!r} {self.frequency}Hz x{self.channels} '
                f'{self.sample_count} frames off={self.data_offset} chunks={list(self.chunks)}')


def parse_fsb5(data, off=0):
    """Parse a standalone FSB5 blob (bytes starting at FSB5 magic)."""
    hdr = parse_fsb5_header(data, off)
    p = off + hdr.header_size
    end = p + hdr.size_of_sample_headers
    samples = []
    for i in range(hdr.num_samples):
        raw = struct.unpack_from('<Q', data, p)[0]
        p += 8
        s = Sample()
        s.index = i
        s.name = None
        s.chunks = {}
        has_chunks = _bits(raw, 0, 1)
        fid = _bits(raw, 1, 4)
        chcode = _bits(raw, 5, 2)
        s.channels = {0: 1, 1: 2, 2: 6, 3: 8}[chcode]
        s.data_offset = _bits(raw, 7, 27) * 32
        s.sample_count = _bits(raw, 34, 30)
        s.frequency = FREQ_TABLE.get(fid, fid)
        while has_chunks:
            info = struct.unpack_from('<I', data, p)[0]
            p += 4
            has_chunks = _bits(info, 0, 1)
            csize = _bits(info, 1, 24)
            ctype = _bits(info, 25, 7)
            payload = data[p:p + csize]
            p += csize
            cname = CHUNK_TYPES.get(ctype, f'?{ctype}')
            if ctype == 2 and csize >= 4:  # FREQUENCY
                s.frequency = struct.unpack_from('<I', payload, 0)[0]
            elif ctype == 1 and csize >= 1:  # CHANNELS
                s.channels = payload[0]
            elif ctype == 3 and csize >= 8:  # LOOP
                s.chunks['LOOP'] = struct.unpack_from('<II', payload, 0)
            elif ctype == 11:  # VORBISDATA: u32 crc32 + trailing bytes
                s.chunks['VORBISDATA'] = payload
            else:
                s.chunks[cname] = payload
        samples.append(s)
    # name table
    if hdr.size_of_name_table:
        nt = p
        for i in range(hdr.num_samples):
            noff = struct.unpack_from('<I', data, nt + 4 * i)[0]
            start = nt + noff
            z = data.find(b'\x00', start, nt + hdr.size_of_name_table)
            if z < 0:
                z = start
            samples[i].name = data[start:z].decode('utf-8', 'replace')
    # data section
    assert p == end, f'sample headers ended at {p}, expected {end}'
    data_start = off + hdr.header_size + hdr.size_of_sample_headers + hdr.size_of_name_table
    for i, s in enumerate(samples):
        d0 = data_start + s.data_offset
        d1 = data_start + (samples[i + 1].data_offset if i + 1 < len(samples) else hdr.size_of_data)
        s.data = data[d0:d1]
    return hdr, samples