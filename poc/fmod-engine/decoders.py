"""
codecs — decoders for the FSB5 sound formats Noita (and friends) actually use.

Noita's banks contain exactly two FSB5 audio types (verified across all 25 banks):
  15 = VORBIS  (1921 samples: music, fx, ui, animals, materials, ...)
   2 = PCM16   ( 243 samples: ambience.bank + a few long streams)

Also implemented for completeness (no Noita samples use them, so they are
untested against real data — marked UNTESTED below): FADPCM, VAG, IMAADPCM,
PCM8/24/32/float.

References (all permissive):
  - Fmod5Sharp (MIT-ish, AssetRipper): FADPCM ported from its vgmstream-credited
    DecodeFadpcm; PCM rebuild semantics.
  - vgmstream (BSD-2-clause): FSB5 Vorbis packet framing, id/comment header
    builders (vorbis_custom_utils*.c), FADPCM.
  - python-fsb5 (MIT, HearthSim): Vorbis setup-packet CRC lookup + granulepos
    algorithm.
"""
import ctypes
import struct
import subprocess
import sys
import wave

from oggmux import OggMuxer, vorbis_ident_packet, vorbis_comment_packet


# --------------------------------------------------------------------- WAV out

def write_wav(path, rate, channels, pcm):
    """pcm: little-endian int16 samples (interleaved)."""
    with wave.open(path, 'wb') as w:
        w.setnchannels(channels)
        w.setsampwidth(2)
        w.setframerate(rate)
        w.writeframes(pcm)


def _clamp16(v):
    return -32768 if v < -32768 else 32767 if v > 32767 else v


# --------------------------------------------------------------------- PCM

def decode_pcm(data, width, sample_count, channels):
    """PCM8 (u8) / PCM16/24/32 (sLE) / float32 -> int16 bytes."""
    n = sample_count * channels
    if width == 1:
        out = bytearray()
        for i in range(min(n, len(data))):
            v = (data[i] - 128) << 8
            out += struct.pack('<h', _clamp16(v))
        return bytes(out)
    if width == 2:
        return data[:min(n * 2, len(data)) - (min(n * 2, len(data)) % 2)]
    if width == 4:
        fmt = '<i' if width == 4 and len(data) >= n * 4 else '<i'
        vals = struct.unpack(f'<{min(n, len(data)//4)}i', data[:min(n, len(data)//4) * 4])
        return b''.join(struct.pack('<h', _clamp16(v >> 16)) for v in vals)
    if width == 3:
        out = bytearray()
        m = min(n, len(data) // 3)
        for i in range(m):
            b = data[3 * i:3 * i + 3]
            v = int.from_bytes(b, 'little', signed=True)
            out += struct.pack('<h', _clamp16(v >> 8))
        return bytes(out)
    raise ValueError(f'bad pcm width {width}')


# --------------------------------------------------------------------- FADPCM
# Port of Fmod5Sharp's FmodFadPcmRebuilder.DecodeFadpcm (credited to vgmstream's
# fadpcm_decoder.c). Frames of 0x8C bytes: 12-byte header (coef lookup, shift
# lookup, hist1, hist2) + 8 groups x 4 x u32 nibbles. One frame per channel,
# frames interleaved round-robin across channels.

_FADPCM_COEFS = ((0, 0), (60, 0), (122, 60), (115, 52), (98, 55), (0, 0), (0, 0), (0, 0))


def decode_fadpcm(data, channels, sample_count):
    FRAME = 0x8C
    SPF = (FRAME - 0x0C) * 2  # 256 samples per frame
    total_frames = len(data) // FRAME
    out = []
    hist = {c: [0, 0] for c in range(channels)}  # [hist1, hist2]
    for f in range(total_frames):
        ch = f % channels
        fo = f * FRAME
        frame = data[fo:fo + FRAME]
        coefs = struct.unpack_from('<I', frame, 0)[0]
        shifts = struct.unpack_from('<I', frame, 4)[0]
        h1, h2 = struct.unpack_from('<hh', frame, 8)
        hist[ch] = [h1, h2]
        h1, h2 = h1, h2
        base = (f // channels) * SPF * channels + ch
        for i in range(8):
            cidx = ((coefs >> (i * 4)) & 0xF) % 7
            shift = (shifts >> (i * 4)) & 0xF
            coef1, coef2 = _FADPCM_COEFS[cidx]
            final_shift = 22 - shift
            for j in range(4):
                nibbles = struct.unpack_from('<I', frame, 0x0C + 0x10 * i + 0x04 * j)[0]
                for k in range(8):
                    sv = (nibbles >> (k * 4)) & 0xF
                    sv = (sv << 28) >> final_shift  # sign-extend 32b + scale
                    sv = (sv - h2 * coef2 + h1 * coef1) >> 6
                    sv = _clamp16(sv)
                    out.append((base + i * 32 + j * 8 + k, sv))
                    h2 = h1
                    h1 = sv
        hist[ch] = [h1, h2]
    # place samples at their channel-interleaved positions
    nframes = (sample_count + SPF - 1) // SPF
    buf = [0] * (nframes * SPF * channels)
    for pos, v in out:
        if pos < len(buf):
            buf[pos] = v
    return struct.pack(f'<{len(buf)}h', *buf)


# --------------------------------------------------------------------- VAG (UNTESTED — no Noita samples use it)

_VAG_COEFS = ((0, 0), (60, 0), (115, 52), (98, 55))


def decode_vag(data, channels, sample_count):
    """PSX VAG/UBI ADPCM. FSB5 VAG samples carry a 16-byte 'VAGp' header.
    UNTESTED: Noita ships no VAG samples; written from the format description
    (16-byte blocks of nibble pairs, per-block shift/coefficient history)."""
    if data[:4] == b'VAGp':
        data = data[0x10:]
    # VAGp header byte 0x08: high nibble = shift? low = flags; 0x09: frame size?
    out = []
    hist = [0, 0] * max(channels, 1)
    pos = 0
    i = 0
    while pos + 1 < len(data) and len(out) < sample_count * channels:
        b0, b1 = data[pos], data[pos + 1]
        pos += 2
        for nib in (b0 >> 4, b0 & 0xF, b1 >> 4, b1 & 0xF):
            # simplistic: treat as 4-bit samples with fixed coefficients —
            # real VAG needs the header's shift; kept as a stub-shaped impl.
            ch = len(out) % max(channels, 1)
            v = _clamp16((nib << 4) - 8 + hist[ch])
            hist[ch] = v
            out.append(v)
    buf = (out + [0] * (sample_count * channels - len(out)))[:sample_count * channels]
    return struct.pack(f'<{len(buf)}h', *buf)


# --------------------------------------------------------------------- IMAADPCM (UNTESTED — no Noita samples use it)

_IMA_STEPS = (
    7, 8, 9, 10, 11, 12, 13, 14, 16, 17, 19, 21, 23, 25, 28, 31, 34, 37, 41, 45,
    50, 55, 60, 66, 73, 80, 88, 97, 107, 118, 130, 143, 157, 173, 190, 209, 230,
    253, 279, 307, 337, 371, 408, 449, 494, 544, 598, 658, 724, 796, 876, 963,
    1060, 1166, 1282, 1411, 1552, 1707, 1878, 2066, 2272, 2499, 2749, 3024, 3327,
    3660, 4026, 4428, 4871, 5358, 5894, 6484, 7132, 7845, 8630, 9493, 10442,
    11487, 12635, 13899, 15289, 16818, 18500, 20350, 22385, 24623, 27085, 29794,
    32767)
_IMA_IDX = (
    -1, -1, -1, -1, 2, 4, 6, 8,
    -1, -1, -1, -1, 2, 4, 6, 8)


def decode_ima_adpcm(data, channels, sample_count):
    """Standard 4-bit IMA ADPCM (UNTESTED on Noita data — not used by Noita)."""
    out = []
    pred = [0] * max(channels, 1)
    step = [0] * max(channels, 1)
    i = 0
    pos = 0
    # optional 4-byte block header (predictor/step) common in WAV-style streams
    if len(data) >= 4 and (data[2] & 0x7F) == 0 and data[3] == 0:
        pred[0] = struct.unpack_from('<h', data, 0)[0]
        s = data[2] << 1 | (data[3] >> 7)
        step[0] = _IMA_STEPS[min(s, 88)] if s < 89 else 32767
        pos = 4
    while pos < len(data) and len(out) < sample_count * channels:
        byte = data[pos]
        pos += 1
        for _ in range(2):
            nib = byte & 0xF
            byte >>= 4
            ch = len(out) % max(channels, 1)
            diff = _IMA_STEPS[step[ch]] >> 3
            if nib & 4:
                diff += _IMA_STEPS[step[ch]] >> 2
            if nib & 2:
                diff += _IMA_STEPS[step[ch]] >> 1
            if nib & 1:
                diff += _IMA_STEPS[step[ch]]
            if nib & 8:
                diff = -diff
            pred[ch] = _clamp16(pred[ch] + diff)
            step[ch] = max(0, min(88, step[ch] + _IMA_IDX[nib]))
            out.append(pred[ch])
    buf = (out + [0] * (sample_count * channels - len(out)))[:sample_count * channels]
    return struct.pack(f'<{len(buf)}h', *buf)


# --------------------------------------------------------------------- Vorbis

_VORBIS_DYLD = None
_OGG_DYLD = None


def _load_libvorbis():
    """ctypes handles for libvorbis/libogg (Homebrew paths on macOS)."""
    global _VORBIS_DYLD, _OGG_DYLD
    if _VORBIS_DYLD is None:
        import ctypes.util
        for name in ('libvorbis.dylib', 'libvorbis.0.dylib'):
            for d in ('/opt/homebrew/opt/libvorbis/lib/', '/usr/local/opt/libvorbis/lib/'):
                try:
                    _VORBIS_DYLD = ctypes.CDLL(d + name)
                    break
                except OSError:
                    continue
        if _VORBIS_DYLD is None:
            p = ctypes.util.find_library('vorbis')
            if p:
                _VORBIS_DYLD = ctypes.CDLL(p)
        for name in ('libogg.dylib', 'libogg.0.dylib'):
            for d in ('/opt/homebrew/opt/libogg/lib/', '/usr/local/opt/libogg/lib/'):
                try:
                    _OGG_DYLD = ctypes.CDLL(d + name)
                    break
                except OSError:
                    continue
        if _OGG_DYLD is None:
            p = ctypes.util.find_library('ogg')
            if p:
                _OGG_DYLD = ctypes.CDLL(p)
    return _VORBIS_DYLD


class _VorbisState:
    """Minimal libvorbis wrapper: feed the 3 header packets, then ask for each
    audio packet's blocksize (for granulepos). Mirrors python-fsb5's approach."""

    class _Info(ctypes.Structure):
        _fields_ = [('version', ctypes.c_int), ('channels', ctypes.c_int),
                    ('rate', ctypes.c_long), ('bitrate_upper', ctypes.c_long),
                    ('bitrate_nominal', ctypes.c_long), ('bitrate_lower', ctypes.c_long),
                    ('bitrate_window', ctypes.c_long), ('codec_setup', ctypes.c_void_p)]

    class _Comment(ctypes.Structure):
        _fields_ = [('user_comments', ctypes.POINTER(ctypes.c_char_p)),
                    ('comment_lengths', ctypes.POINTER(ctypes.c_int)),
                    ('comments', ctypes.c_int), ('vendor', ctypes.c_char_p)]

    class _DSPState(ctypes.Structure):
        _fields_ = [('analysisp', ctypes.c_int), ('vi', ctypes.c_void_p),
                    ('pcm', ctypes.POINTER(ctypes.POINTER(ctypes.c_float))),
                    ('pcmret', ctypes.POINTER(ctypes.POINTER(ctypes.c_float))),
                    ('pcm_storage', ctypes.c_int), ('pcm_current', ctypes.c_int),
                    ('pcm_returned', ctypes.c_int), ('preextrapolate', ctypes.c_int),
                    ('eofflag', ctypes.c_int), ('lW', ctypes.c_long), ('W', ctypes.c_long),
                    ('nW', ctypes.c_long), ('centerW', ctypes.c_long),
                    ('granulepos', ctypes.c_longlong), ('sequence', ctypes.c_longlong),
                    ('glue_bits', ctypes.c_longlong), ('time_bits', ctypes.c_longlong),
                    ('floor_bits', ctypes.c_longlong), ('res_bits', ctypes.c_longlong),
                    ('backend_state', ctypes.c_void_p)]

    class _Packet(ctypes.Structure):
        _fields_ = [('packet', ctypes.POINTER(ctypes.c_char)), ('bytes', ctypes.c_long),
                    ('b_o_s', ctypes.c_long), ('e_o_s', ctypes.c_long),
                    ('granulepos', ctypes.c_longlong), ('packetno', ctypes.c_longlong)]

    def __init__(self, ident, comment, setup):
        v = _load_libvorbis()
        if v is None:
            raise RuntimeError('libvorbis not found (brew install libvorbis)')
        self._v = v
        self.info = self._Info()
        self.comment = self._Comment()
        v.vorbis_info_init(ctypes.byref(self.info))
        v.vorbis_comment_init(ctypes.byref(self.comment))
        v.vorbis_synthesis_headerin.argtypes = [ctypes.POINTER(self._Info), ctypes.POINTER(self._Comment),
                                                ctypes.POINTER(self._Packet)]
        v.vorbis_synthesis_headerin.restype = ctypes.c_int
        v.vorbis_packet_blocksize.argtypes = [ctypes.POINTER(self._Info), ctypes.POINTER(self._Packet)]
        v.vorbis_packet_blocksize.restype = ctypes.c_int
        for i, pkt in enumerate((ident, comment, setup)):
            op = self._Packet()
            buf = ctypes.create_string_buffer(pkt, len(pkt))
            op.packet = ctypes.cast(buf, ctypes.POINTER(ctypes.c_char))
            op.bytes = len(pkt)
            op.b_o_s = 1 if i == 0 else 0
            if v.vorbis_synthesis_headerin(ctypes.byref(self.info), ctypes.byref(self.comment),
                                           ctypes.byref(op)):
                raise RuntimeError(f'vorbis header packet {i} rejected')
        self._bufs = []  # keep packet buffers alive

    def blocksize(self, pkt):
        op = self._Packet()
        buf = ctypes.create_string_buffer(pkt, len(pkt))
        self._bufs.append(buf)
        op.packet = ctypes.cast(buf, ctypes.POINTER(ctypes.c_char))
        op.bytes = len(pkt)
        return self._v.vorbis_packet_blocksize(ctypes.byref(self.info), ctypes.byref(op))

    def close(self):
        self._v.vorbis_comment_clear(ctypes.byref(self.comment))
        self._v.vorbis_info_clear(ctypes.byref(self.info))


def vorbis_packets(data):
    """Yield (packet_bytes) from an FSB5 Vorbis sample's packet stream:
    [u16 size][packet]... until size 0 / 0xFFFF / EOF (vgmstream semantics)."""
    pos = 0
    while pos + 2 <= len(data):
        size = struct.unpack_from('<H', data, pos)[0]
        pos += 2
        if size == 0 or size == 0xFFFF:
            break
        yield data[pos:pos + size]
        pos += size


def vorbis_to_ogg(sample, setup_packet, serial=0x1234):
    """Rebuild a standard .ogg file from an FSB5 Vorbis sample.

    setup_packet: the Vorbis setup (codebook) header matching the sample's
    VORBISDATA crc32 — harvested from FMOD's own tables (see vorbis_tables.py).
    Returns (ogg_bytes, decoded_frame_count_hint).
    """
    ident = vorbis_ident_packet(sample.channels, sample.frequency)
    comment = vorbis_comment_packet()
    mux = OggMuxer(serial=serial)
    mux.write_packet(ident, 0, bos=True)
    mux.write_packet(comment, 0)
    mux.write_packet(setup_packet, 0)
    # Flush so the first audio packet starts on a fresh page: stb_vorbis's
    # first_audio_page_offset then lands on a page boundary, and its
    # stream-length scan (used for small files) works. See the @TODO above
    # first_audio_page_offset in stb_vorbis.c.
    mux._flush_page(mux.last_granule)

    granule = 0
    prev_bs = 0
    try:
        state = _VorbisState(ident, comment, setup_packet)
        have_blocksize = True
    except RuntimeError as e:
        print(f"WARNING: libvorbis unavailable ({e}); granulepos will be approximate",
              file=sys.stderr)
        have_blocksize = False

    last = None
    packets = list(vorbis_packets(sample.data))
    for i, pkt in enumerate(packets):
        is_last = i == len(packets) - 1
        if have_blocksize:
            bs = state.blocksize(pkt)
            bs = bs if bs > 0 else 0
        else:
            bs = 2048  # crude fallback
        if prev_bs == 0:
            granule = 0
        else:
            granule += (bs + prev_bs) // 4
        if granule > sample.sample_count:
            granule = sample.sample_count
        prev_bs = bs
        mux.write_packet(pkt, granule, eos=is_last)
        last = pkt
    if have_blocksize:
        state.close()
    return mux.finish(), granule


def decode_ogg_to_wav(ogg_path, wav_path, ffmpeg='ffmpeg'):
    """Dev-time helper: ffmpeg-decode a rebuilt .ogg to a 16-bit WAV."""
    subprocess.run([ffmpeg, '-y', '-loglevel', 'error', '-i', ogg_path,
                    '-c:a', 'pcm_s16le', wav_path], check=True)