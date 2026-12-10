"""
oggmux — minimal pure-Python Ogg multiplexer, just enough to wrap FSB5 Vorbis
audio packets (plus the three Vorbis header packets) into a standard .ogg file.

Page format: https://xiph.org/vorbis/doc/OggSpec.html (OggS capture pattern,
segment table, CRC-32 with poly 0x04c11db7, init 0, no reflection, no final xor).
"""
import struct

_OGG_CRC_TABLE = []


def _init_crc():
    for i in range(256):
        r = i << 24
        for _ in range(8):
            r = ((r << 1) ^ 0x04c11db7) if r & 0x80000000 else r << 1
        _OGG_CRC_TABLE.append(r & 0xFFFFFFFF)


_init_crc()


def ogg_crc(data: bytes) -> int:
    crc = 0
    for b in data:
        crc = ((_OGG_CRC_TABLE[(crc >> 24) ^ b] ^ (crc << 8)) & 0xFFFFFFFF)
    return crc


class OggMuxer:
    """Writes Ogg pages. Call write_packet(packet, granulepos, bos/eos hints);
    finish() flushes. Serial number is fixed; pages are numbered from 0."""

    BOS = 0x02
    EOS = 0x04

    def __init__(self, serial=0x1234):
        self.serial = serial
        self.page_seq = 0
        self.segments = []        # segment-table entries for the current page
        self.body = bytearray()   # current page body
        self.last_granule = 0     # granulepos of the last completed packet
        self.pages = bytearray()
        self._pending_eos = False
        self._mid_packet = False      # previous flush ended mid-packet
        self.page_started_mid = False  # current page opens with a continuation

    def _flush_page(self, granule, header_type=0):
        if not self.segments:
            return
        if self.page_started_mid:
            header_type |= 0x01  # "page contains segments of a continued packet"
        nseg = len(self.segments)
        header = struct.pack('<4sBBqIII', b'OggS', 0, header_type, granule,
                             self.serial, self.page_seq, 0) + bytes([nseg]) + bytes(self.segments)
        crc = ogg_crc(bytes(header) + bytes(self.body))
        header = header[:22] + struct.pack('<I', crc) + header[26:]
        self.pages += header + bytes(self.body)
        self.page_seq += 1
        self.segments = []
        self.body = bytearray()
        self.page_started_mid = False

    def write_packet(self, packet: bytes, granulepos: int, bos=False, eos=False):
        """Append one Vorbis packet; emits pages as they fill (max 255 segments).

        bos: flush this packet as its own page flagged start-of-stream.
        eos: this is the final packet; the page holding its last segment gets the
        end-of-stream flag (emitted by finish()).

        Page granulepos follows the real-world convention (ffmpeg/libvorbisenc):
        the granulepos of the last packet completed on the page, carried forward
        when a page ends mid-packet — monotonically non-decreasing. Pages that
        open mid-packet get the Ogg 'continued packet' header flag (0x01).
        """
        n = len(packet)
        full, rem = divmod(n, 255)
        segs = [255] * full + ([rem] if rem else [0])
        off = 0
        for s in segs:
            if not self.segments and self._mid_packet:
                self.page_started_mid = True
            self.body += packet[off:off + s]
            off += s
            self.segments.append(s)
            last_seg = off == n
            if len(self.segments) == 255 and not (eos and last_seg):
                self._flush_page(granulepos if last_seg else self.last_granule)
                self._mid_packet = not last_seg
            if last_seg:
                self.last_granule = granulepos
                self._mid_packet = False
        if bos:
            self._flush_page(granulepos, self.BOS)
        if eos:
            self._pending_eos = True
            self.last_granule = granulepos

    def finish(self):
        if self.segments:
            self._flush_page(self.last_granule, self.EOS if self._pending_eos else 0)
        return bytes(self.pages)


def vorbis_ident_packet(channels: int, rate: int, short_block=256, long_block=2048) -> bytes:
    import math
    s = int(math.log2(short_block))
    l = int(math.log2(long_block))
    return (b'\x01vorbis' + struct.pack('<I', 0) + bytes([channels])
            + struct.pack('<I', rate) + struct.pack('<III', 0, 0, 0)
            + bytes([(l << 4) | s, 1]))


def vorbis_comment_packet(vendor=b'noitaforge-poc') -> bytes:
    return (b'\x03vorbis' + struct.pack('<I', len(vendor)) + vendor
            + struct.pack('<I', 0) + b'\x01')