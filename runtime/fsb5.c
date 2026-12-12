/*
 * fsb5.c - FEV/FSB5 parsing and PCM16/Vorbis decode (see fsb5.h).
 *
 * Format details ported from the verified Python POC
 * (poc/fmod-engine/fsb5lib.py, oggmux.py, vorbis_tables.py, decoders.py):
 * SNDH entries are (offset, size) from byte 4, 8 bytes each; the FSB5
 * sample header bitfields and chunk walk match fsb5lib exactly; Vorbis
 * packets are [u16 size][packet] frames rebuilt into Ogg pages whose
 * granulepos follows (blocksizesum)/4 with the blocksize flag read from
 * each audio packet's byte 0 bit 1 (ident blocksize nibbles 256/2048)
 * instead of libvorbis queries; a page flush after the three header
 * packets keeps stb_vorbis's first-audio-page scan correct on short
 * samples (the Python POC's flush, FINDINGS section 4).
 */
#define STB_VORBIS_HEADER_ONLY
#include "stb_vorbis.c"

#include <fcntl.h>
#include <unistd.h>
#include <os/lock.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>

#include "fsb5.h"

static uint16_t rd16(const uint8_t *p) { return (uint16_t)(p[0] | (p[1] << 8)); }
static uint32_t rd32(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}
static uint64_t rd64(const uint8_t *p) { return rd32(p) | ((uint64_t)rd32(p + 4) << 32); }
static void put32(uint8_t *p, uint32_t v) {
    p[0] = v & 0xff, p[1] = (v >> 8) & 0xff, p[2] = (v >> 16) & 0xff, p[3] = (v >> 24) & 0xff;
}
static void put64(uint8_t *p, uint64_t v) { put32(p, (uint32_t)v), put32(p + 4, (uint32_t)(v >> 32)); }
static void errf(char *err, size_t cap, const char *msg) {
    if (err && cap) snprintf(err, cap, "%s", msg);
}

/* ------------------------------------------------------------------ */
/* CRCs: Ogg (non-reflected, init 0) and zlib (reflected, init ~0)     */
/* ------------------------------------------------------------------ */

static uint32_t ogg_crc(const uint8_t *data, size_t len) {
    static uint32_t table[256];
    static int ready;
    if (!ready) {
        for (int i = 0; i < 256; i++) {
            uint32_t r = (uint32_t)i << 24;
            for (int k = 0; k < 8; k++) r = (r & 0x80000000u) ? ((r << 1) ^ 0x04c11db7u) : (r << 1);
            table[i] = r;
        }
        ready = 1;
    }
    uint32_t crc = 0;
    for (size_t i = 0; i < len; i++) crc = table[((crc >> 24) ^ data[i]) & 0xff] ^ (crc << 8);
    return crc;
}

static uint32_t zlib_crc32(const uint8_t *data, size_t len) {
    static uint32_t table[256];
    static int ready;
    if (!ready) {
        for (int i = 0; i < 256; i++) {
            uint32_t c = (uint32_t)i;
            for (int k = 0; k < 8; k++) c = (c & 1) ? (0xedb88320u ^ (c >> 1)) : (c >> 1);
            table[i] = c;
        }
        ready = 1;
    }
    uint32_t crc = 0xffffffffu;
    for (size_t i = 0; i < len; i++) crc = table[(crc ^ data[i]) & 0xff] ^ (crc >> 8);
    return crc ^ 0xffffffffu;
}

/* ------------------------------------------------------------------ */
/* Bank: FEV walk + FSB5 sample tables (parsed once at open)           */
/* ------------------------------------------------------------------ */

typedef struct {
    size_t off; /* FSB5 container offset in bank */
    int codec, nsamples;
    Fsb5SampleInfo *samples;
    size_t *data_off; /* absolute offset of each sample's data */
    size_t *data_len;
} FsbWrap;

struct Fsb5Bank {
    uint8_t *base;
    size_t size;
    int fd;
    FsbWrap *fsbs;
    int nfsbs;
};

static int parse_fsb5(Fsb5Bank *b, size_t off, FsbWrap *w, char *err, size_t cap) {
    const uint8_t *d = b->base;
    if (off + 0x3c > b->size || memcmp(d + off, "FSB5", 4)) { errf(err, cap, "no FSB5 magic"); return -1; }
    uint32_t version = rd32(d + off + 4), nsamp = rd32(d + off + 8);
    uint32_t hdr_samples = rd32(d + off + 12), hdr_names = rd32(d + off + 16);
    uint32_t data_size = rd32(d + off + 20), atype = rd32(d + off + 24);
    size_t header_size = version == 0 ? 0x40 : 0x3c;
    memset(w, 0, sizeof *w);
    w->off = off, w->codec = (int)atype, w->nsamples = (int)nsamp;
    w->samples = calloc(nsamp ? nsamp : 1, sizeof *w->samples);
    w->data_off = calloc(nsamp ? nsamp : 1, sizeof *w->data_off);
    w->data_len = calloc(nsamp ? nsamp : 1, sizeof *w->data_len);
    if (!w->samples || !w->data_off || !w->data_len) { errf(err, cap, "out of memory"); return -1; }
    size_t p = off + header_size;
    size_t data_start = off + header_size + hdr_samples + hdr_names;
    static const int freq_tab[11] = {4000, 8000, 11000, 12000, 16000, 22050, 24000, 32000, 44100, 48000, 96000};
    static const int chan_tab[4] = {1, 2, 6, 8};
    for (uint32_t i = 0; i < nsamp; i++) {
        if (p + 8 > b->size) { errf(err, cap, "sample header overrun"); return -1; }
        uint64_t raw = rd64(d + p);
        p += 8;
        Fsb5SampleInfo *s = &w->samples[i];
        memset(s, 0, sizeof *s);
        s->index = (int)i;
        s->codec = (int)atype;
        s->loop_begin = s->loop_end = -1;
        int has_chunks = (int)(raw & 1u);
        int fid = (int)((raw >> 1) & 0xf);
        s->channels = chan_tab[(raw >> 5) & 3];
        uint32_t doff = (uint32_t)((raw >> 7) & 0x7ffffffULL) * 32u;
        s->frames = (unsigned)((raw >> 34) & 0x3fffffffULL);
        s->rate = (fid >= 0 && fid <= 10) ? freq_tab[fid] : fid;
        w->data_off[i] = data_start + doff;
        while (has_chunks) {
            if (p + 4 > b->size) { errf(err, cap, "chunk overrun"); return -1; }
            uint32_t info = rd32(d + p);
            p += 4;
            has_chunks = (int)(info & 1u);
            uint32_t csize = (info >> 1) & 0xffffffu;
            uint32_t ctype = (info >> 25) & 0x7f;
            if (p + csize > b->size) { errf(err, cap, "chunk payload overrun"); return -1; }
            if (ctype == 2 && csize >= 4) s->rate = (int)rd32(d + p);
            else if (ctype == 1 && csize >= 1) s->channels = d[p];
            else if (ctype == 3 && csize >= 8) s->loop_begin = (int)rd32(d + p), s->loop_end = (int)rd32(d + p + 4);
            else if (ctype == 11 && csize >= 4) s->vorbis_crc = rd32(d + p);
            p += csize;
        }
    }
    /* Name table follows the sample headers. */
    if (hdr_names) {
        size_t nt = p;
        for (uint32_t i = 0; i < nsamp; i++) {
            if (nt + 4 * i + 4 > b->size) break;
            size_t noff = nt + rd32(d + nt + 4 * i);
            if (noff >= nt + hdr_names || noff >= b->size) continue;
            size_t maxlen = b->size - noff;
            size_t span = hdr_names - (noff - nt);
            if (span < maxlen) maxlen = span;
            size_t len = 0;
            while (len < maxlen && len < sizeof w->samples[i].name - 1 && d[noff + len]) len++;
            memcpy(w->samples[i].name, d + noff, len);
            w->samples[i].name[len] = 0;
        }
    }
    for (uint32_t i = 0; i < nsamp; i++) {
        size_t end = (i + 1 < nsamp) ? w->data_off[i + 1] : data_start + data_size;
        w->data_len[i] = end > w->data_off[i] ? end - w->data_off[i] : 0;
    }
    return 0;
}

Fsb5Bank *fsb5_open(const char *path, char *err, size_t cap) {
    int fd = open(path, O_RDONLY);
    if (fd < 0) { errf(err, cap, "open failed"); return NULL; }
    struct stat st;
    if (fstat(fd, &st) || st.st_size < 12) { errf(err, cap, "short file"); close(fd); return NULL; }
    uint8_t *base = mmap(NULL, (size_t)st.st_size, PROT_READ, MAP_PRIVATE, fd, 0);
    if (base == MAP_FAILED) { errf(err, cap, "mmap failed"); close(fd); return NULL; }
    Fsb5Bank *b = calloc(1, sizeof *b);
    b->base = base, b->size = (size_t)st.st_size, b->fd = fd;
    if (memcmp(base, "RIFF", 4) || memcmp(base + 8, "FEV ", 4)) { errf(err, cap, "not an FEV bank"); fsb5_close(b); return NULL; }
    /* Top-level walk to LIST PROJ, then its children to SNDH. */
    size_t proj = 0;
    for (size_t p = 12; p + 8 <= b->size;) {
        uint32_t sz = rd32(base + p + 4);
        if (!memcmp(base + p, "LIST", 4) && p + 12 <= b->size && !memcmp(base + p + 8, "PROJ", 4)) { proj = p; break; }
        p += 8 + sz + (sz & 1);
    }
    if (!proj) { errf(err, cap, "no LIST PROJ"); fsb5_close(b); return NULL; }
    size_t proj_end = proj + 8 + rd32(base + proj + 4);
    for (size_t p = proj + 12; p + 8 <= proj_end && p + 8 <= b->size;) {
        uint32_t sz = rd32(base + p + 4);
        if (!memcmp(base + p, "SNDH", 4)) {
            size_t payload = p + 8;
            /* Python: n = (sz - 4) / 8, entries start at payload + 4. */
            int n = (int)((sz - 4) / 8);
            if (n < 0) n = 0;
            b->fsbs = calloc(n ? n : 1, sizeof *b->fsbs);
            b->nfsbs = n;
            for (int i = 0; i < n; i++) {
                size_t e = payload + 4 + (size_t)i * 8;
                if (e + 8 > b->size) break;
                uint32_t off = rd32(base + e);
                if (off && off + 4 <= b->size && !memcmp(base + off, "FSB5", 4)) {
                    if (parse_fsb5(b, off, &b->fsbs[i], err, cap)) { fsb5_close(b); return NULL; }
                }
            }
            break;
        }
        p += 8 + sz + (sz & 1);
    }
    return b;
}

void fsb5_close(Fsb5Bank *b) {
    if (!b) return;
    for (int i = 0; i < b->nfsbs; i++) free(b->fsbs[i].samples), free(b->fsbs[i].data_off), free(b->fsbs[i].data_len);
    free(b->fsbs);
    if (b->base) munmap(b->base, b->size);
    if (b->fd >= 0) close(b->fd);
    free(b);
}

int fsb5_fsb_count(Fsb5Bank *b) { return b ? b->nfsbs : 0; }
int fsb5_sample_count(Fsb5Bank *b, int fsb) {
    return (b && fsb >= 0 && fsb < b->nfsbs) ? b->fsbs[fsb].nsamples : -1;
}
int fsb5_sample_info(Fsb5Bank *b, int fsb, int sample, Fsb5SampleInfo *out) {
    if (!b || fsb < 0 || fsb >= b->nfsbs || sample < 0 || sample >= b->fsbs[fsb].nsamples) return -1;
    *out = b->fsbs[fsb].samples[sample];
    return 0;
}
int fsb5_find_sample(Fsb5Bank *b, const char *name, int *fsb, int *sample) {
    if (!b || !name) return -1;
    for (int f = 0; f < b->nfsbs; f++)
        for (int s = 0; s < b->fsbs[f].nsamples; s++)
            if (!strcmp(b->fsbs[f].samples[s].name, name)) { *fsb = f, *sample = s; return 0; }
    return -1;
}

/* ------------------------------------------------------------------ */
/* Vorbis setup harvest from a PE32 fmod.dll (C port of vorbis_tables)*/
/* ------------------------------------------------------------------ */

typedef struct { uint32_t crc; uint8_t *packet; uint32_t len; } SetupEnt;
static SetupEnt *SETUPS;
static int NSETUPS, SETUPS_DONE;
static os_unfair_lock SETUP_LOCK = OS_UNFAIR_LOCK_INIT;

typedef struct { const uint8_t *data; size_t len; uint32_t image_base; struct { uint32_t va, vsize, rawsize, rawoff; } secs[32]; int nsecs; } PeFile;

static const uint32_t *pe_u32s(const PeFile *pe) { (void)pe; return NULL; }
static int pe_va2off(const PeFile *pe, uint32_t va, size_t *off) {
    for (int i = 0; i < pe->nsecs; i++) {
        uint32_t span = pe->secs[i].vsize > pe->secs[i].rawsize ? pe->secs[i].vsize : pe->secs[i].rawsize;
        if (va >= pe->secs[i].va && va < pe->secs[i].va + span) {
            size_t o = pe->secs[i].rawoff + (va - pe->secs[i].va);
            if (o < pe->len) { *off = o; return 0; }
            return -1;
        }
    }
    return -1;
}
static int pe_off2va(const PeFile *pe, size_t off, uint32_t *va) {
    for (int i = 0; i < pe->nsecs; i++)
        if (off >= pe->secs[i].rawoff && off < (size_t)pe->secs[i].rawoff + pe->secs[i].rawsize) {
            *va = pe->secs[i].va + (uint32_t)(off - pe->secs[i].rawoff);
            return 0;
        }
    return -1;
}

static void setup_try_entry(const PeFile *pe, long r) {
    if (r < 0 || (size_t)r + 24 > pe->len) return;
    uint32_t buf1 = rd32(pe->data + r), len1 = rd32(pe->data + r + 4), crc = rd32(pe->data + r + 8);
    uint32_t buf2 = rd32(pe->data + r + 12), ofs = rd32(pe->data + r + 16), len2 = rd32(pe->data + r + 20);
    if (!crc || !len1 || len1 > 8192 || len2 > 8192 || !buf1) return;
    size_t o1, o2;
    if (pe_va2off(pe, buf1, &o1)) return;
    const uint8_t *basep;
    if (buf2) {
        if (pe_va2off(pe, buf2, &o2)) return;
        basep = pe->data + o2;
    } else basep = pe->data + o1;
    if (o1 + len1 > pe->len && !buf2) return;
    if (buf2 && (ofs + len2 > len1 || o1 + len2 > pe->len)) return;
    uint8_t hdr[8192];
    if ((size_t)len1 > sizeof hdr) return;
    memcpy(hdr, basep, len1 <= pe->len - (size_t)(basep - pe->data) ? len1 : 0);
    if (buf2) memcpy(hdr + ofs, pe->data + o1, len2);
    if (len1 < 7 || memcmp(hdr, "\x05vorbis", 7)) return;
    if (zlib_crc32(hdr, len1) != crc) return;
    for (int i = 0; i < NSETUPS; i++) if (SETUPS[i].crc == crc) return;
    SETUPS = realloc(SETUPS, sizeof *SETUPS * (NSETUPS + 1));
    SETUPS[NSETUPS].crc = crc;
    SETUPS[NSETUPS].len = len1;
    SETUPS[NSETUPS].packet = malloc(len1);
    memcpy(SETUPS[NSETUPS].packet, hdr, len1);
    NSETUPS++;
}

static int harvest_setups(const char *dll_path) {
    FILE *f = fopen(dll_path, "rb");
    if (!f) return -1;
    fseek(f, 0, SEEK_END);
    long flen = ftell(f);
    fseek(f, 0, SEEK_SET);
    uint8_t *data = malloc(flen);
    if (!data || fread(data, 1, flen, f) != (size_t)flen) { fclose(f), free(data); return -1; }
    fclose(f);
    PeFile pe;
    memset(&pe, 0, sizeof pe);
    pe.data = data, pe.len = (size_t)flen;
    if (flen < 0x40 || memcmp(data, "MZ", 2)) { free(data); return -1; }
    uint32_t e = rd32(data + 0x3c);
    if (e + 24 > (size_t)flen || memcmp(data + e, "PE\0\0", 4)) { free(data); return -1; }
    int nsec = rd16(data + e + 6);
    int optsz = rd16(data + e + 20);
    if (rd16(data + e + 24) != 0x10b) { free(data); return -1; } /* PE32 only */
    pe.image_base = rd32(data + e + 24 + 28);
    size_t secoff = e + 24 + optsz;
    if (nsec > 32) nsec = 32;
    pe.nsecs = nsec;
    for (int i = 0; i < nsec; i++) {
        size_t s = secoff + 40 * (size_t)i;
        pe.secs[i].vsize = rd32(data + s + 8);
        pe.secs[i].va = pe.image_base + rd32(data + s + 12);
        pe.secs[i].rawsize = rd32(data + s + 16);
        pe.secs[i].rawoff = rd32(data + s + 20);
    }
    (void)pe_u32s;
    /* Every b"\x05vorbis" occurrence -> VA -> every 4-byte ref to it. */
    static const char needle[] = "\x05vorbis";
    for (size_t i = 0; i + 7 <= pe.len; i++) {
        if (memcmp(data + i, needle, 7)) continue;
        uint32_t va;
        if (pe_off2va(&pe, i, &va)) continue;
        uint8_t word[4];
        put32(word, va);
        for (size_t r = 0; r + 4 <= pe.len; r++) {
            if (memcmp(data + r, word, 4)) continue;
            setup_try_entry(&pe, (long)r);
            setup_try_entry(&pe, (long)r - 12);
        }
    }
    free(data);
    return NSETUPS;
}

static const SetupEnt *setup_find(uint32_t crc) {
    for (int i = 0; i < NSETUPS; i++) if (SETUPS[i].crc == crc) return &SETUPS[i];
    return NULL;
}

int fsb5_vorbis_table_count(const char *dll_path) {
    os_unfair_lock_lock(&SETUP_LOCK);
    if (!SETUPS_DONE && dll_path) {
        /* Pass 18: only latch DONE once a real dll path was offered;
         * an early NULL-path decode must not poison the pool empty
         * for the whole process. */
        SETUPS_DONE = 1;
        harvest_setups(dll_path);
    }
    int n = NSETUPS;
    os_unfair_lock_unlock(&SETUP_LOCK);
    return n;
}

/* ------------------------------------------------------------------ */
/* Ogg rebuild (C port of oggmux.py + decoders.vorbis_to_ogg)          */
/* ------------------------------------------------------------------ */

typedef struct {
    uint8_t *out;
    size_t len, cap;
    uint32_t serial;
    unsigned seq;
    uint8_t segs[255];
    int nseg;
    uint8_t *body;
    size_t body_len, body_cap;
    int64_t last_granule;
    int pending_eos, mid_packet, page_started_mid;
} OggMux;

static void mux_put(OggMux *m, const void *p, size_t n) {
    if (m->len + n > m->cap) { m->cap = (m->len + n) * 2 + 8192; m->out = realloc(m->out, m->cap); }
    memcpy(m->out + m->len, p, n);
    m->len += n;
}
static void mux_flush(OggMux *m, int64_t granule, int header_type) {
    if (!m->nseg) return;
    if (m->page_started_mid) header_type |= 0x01;
    uint8_t hdr[27];
    memcpy(hdr, "OggS", 4);
    hdr[4] = 0;
    hdr[5] = (uint8_t)header_type;
    put64(hdr + 6, (uint64_t)granule);
    put32(hdr + 14, m->serial);
    put32(hdr + 18, m->seq);
    put32(hdr + 22, 0);
    hdr[26] = (uint8_t)m->nseg;
    /* CRC over header (zero crc field) + body. */
    size_t total = 27 + m->nseg + m->body_len;
    uint8_t *page = malloc(total);
    memcpy(page, hdr, 27);
    memcpy(page + 27, m->segs, m->nseg);
    memcpy(page + 27 + m->nseg, m->body, m->body_len);
    put32(page + 22, ogg_crc(page, total));
    mux_put(m, page, total);
    free(page);
    m->seq++;
    m->nseg = 0;
    m->body_len = 0;
    m->page_started_mid = 0;
}
static void mux_write_packet(OggMux *m, const uint8_t *pkt, size_t n, int64_t granule, int bos, int eos) {
    size_t full = n / 255, rem = n % 255;
    size_t count = full + (rem ? 1 : 1); /* python: [255]*full + ([rem] if rem else [0]) */
    count = full + 1;
    size_t off = 0;
    for (size_t si = 0; si < count; si++) {
        size_t s = (si < full) ? 255 : (n - off);
        if (!m->nseg && m->mid_packet) m->page_started_mid = 1;
        if (m->body_len + s > m->body_cap) { m->body_cap = (m->body_len + s) * 2 + 8192; m->body = realloc(m->body, m->body_cap); }
        memcpy(m->body + m->body_len, pkt + off, s);
        m->body_len += s;
        off += s;
        m->segs[m->nseg++] = (uint8_t)s;
        int last_seg = (off == n);
        if (m->nseg == 255 && !(eos && last_seg)) {
            mux_flush(m, last_seg ? granule : m->last_granule, 0);
            m->mid_packet = !last_seg;
        }
        if (last_seg) { m->last_granule = granule; m->mid_packet = 0; }
    }
    if (bos) mux_flush(m, granule, 0x02);
    if (eos) { m->pending_eos = 1; m->last_granule = granule; }
}
static void mux_finish(OggMux *m) {
    if (m->nseg) mux_flush(m, m->last_granule, m->pending_eos ? 0x04 : 0);
}

/* ------------------------------------------------------------------ */
/* Decoder                                                             */
/* ------------------------------------------------------------------ */

struct Fsb5Decoder {
    Fsb5Bank *bank;
    int codec, channels;
    unsigned frames;      /* total frames (metadata) */
    unsigned pos;         /* PCM16 cursor */
    const int16_t *pcm;   /* PCM16 data pointer into the mapping */
    size_t pcm_frames_avail;
    /* Vorbis */
    stb_vorbis *vorb;
    uint8_t *ogg;
};

static uint8_t *build_ogg(Fsb5Bank *b, int fsb, int sample, const SetupEnt *setup, size_t *out_len) {
    FsbWrap *w = &b->fsbs[fsb];
    Fsb5SampleInfo *info = &w->samples[sample];
    const uint8_t *data = b->base + w->data_off[sample];
    size_t dlen = w->data_len[sample];
    OggMux m;
    memset(&m, 0, sizeof m);
    m.serial = 0x1234;
    /* Ident header: blocksize nibbles are log2 (256/2048). */
    uint8_t ident[30];
    memset(ident, 0, sizeof ident);
    memcpy(ident, "\x01vorbis", 7);
    ident[11] = (uint8_t)info->channels;
    put32(ident + 12, (uint32_t)info->rate);
    ident[28] = (uint8_t)((11 << 4) | 8);
    ident[29] = 1;
    /* Comment header. */
    static const char vendor[] = "noitaforge-poc";
    uint8_t comment[64];
    size_t clen = 7 + 4 + sizeof vendor - 1 + 4 + 1;
    memset(comment, 0, sizeof comment);
    memcpy(comment, "\x03vorbis", 7);
    put32(comment + 7, (uint32_t)(sizeof vendor - 1));
    memcpy(comment + 11, vendor, sizeof vendor - 1);
    put32(comment + 11 + sizeof vendor - 1, 0);
    comment[clen - 1] = 1;
    mux_write_packet(&m, ident, sizeof ident, 0, 1, 0);
    mux_write_packet(&m, comment, clen, 0, 0, 0);
    mux_write_packet(&m, setup->packet, setup->len, 0, 0, 0);
    mux_flush(&m, m.last_granule, 0); /* first audio packet starts a fresh page */
    /* Audio packets: [u16 size][packet]... granulepos by overlap-add. */
    size_t pos = 0;
    int64_t granule = 0;
    int prev_bs = 0;
    /* Collect packet offsets first to know the last. */
    size_t cap_pk = 64, npk = 0;
    size_t *pk_off = malloc(cap_pk * sizeof *pk_off), *pk_len = malloc(cap_pk * sizeof *pk_len);
    while (pos + 2 <= dlen) {
        uint32_t sz = rd16(data + pos);
        pos += 2;
        if (!sz || sz == 0xffff) break;
        if (pos + sz > dlen) break;
        if (npk == cap_pk) { cap_pk *= 2; pk_off = realloc(pk_off, cap_pk * sizeof *pk_off); pk_len = realloc(pk_len, cap_pk * sizeof *pk_len); }
        pk_off[npk] = pos, pk_len[npk] = sz, npk++;
        pos += sz;
    }
    for (size_t i = 0; i < npk; i++) {
        const uint8_t *pkt = data + pk_off[i];
        int bs = (pkt[0] & 2) ? 2048 : 256;
        if (prev_bs == 0) granule = 0;
        else granule += (bs + prev_bs) / 4;
        if (granule > (int64_t)info->frames) granule = info->frames;
        prev_bs = bs;
        mux_write_packet(&m, pkt, pk_len[i], granule, 0, i + 1 == npk);
    }
    free(pk_off), free(pk_len);
    mux_finish(&m);
    free(m.body);
    *out_len = m.len;
    return m.out;
}

Fsb5Decoder *fsb5_decoder_open(Fsb5Bank *b, int fsb, int sample, const char *dll_path, char *err, size_t cap) {
    Fsb5SampleInfo info;
    if (fsb5_sample_info(b, fsb, sample, &info)) { errf(err, cap, "bad sample index"); return NULL; }
    Fsb5Decoder *d = calloc(1, sizeof *d);
    d->bank = b, d->codec = info.codec, d->channels = info.channels, d->frames = info.frames;
    if (info.codec == 2) {
        FsbWrap *w = &b->fsbs[fsb];
        d->pcm = (const int16_t *)(b->base + w->data_off[sample]);
        size_t avail = w->data_len[sample] / (2u * (unsigned)info.channels);
        d->pcm_frames_avail = avail < info.frames ? avail : info.frames;
        return d;
    }
    if (info.codec == 15) {
        if (dll_path) fsb5_vorbis_table_count(dll_path);
        const SetupEnt *setup = setup_find(info.vorbis_crc);
        if (!setup) { errf(err, cap, "Vorbis setup packet not harvested (pass fmod.dll)"); free(d); return NULL; }
        size_t ogg_len;
        d->ogg = build_ogg(b, fsb, sample, setup, &ogg_len);
        if (getenv("FSB5_DUMP_OGG")) { /* pass 19 debug: dump rebuilt ogg for reference decode */
            FILE *df = fopen(getenv("FSB5_DUMP_OGG"), "wb");
            if (df) { fwrite(d->ogg, 1, ogg_len, df); fclose(df); }
        }
        int e = 0;
        d->vorb = stb_vorbis_open_memory(d->ogg, (int)ogg_len, &e, NULL);
        if (!d->vorb) { errf(err, cap, "stb_vorbis open failed"); fsb5_decoder_close(d); return NULL; }
        return d;
    }
    errf(err, cap, "unsupported FSB5 codec");
    free(d);
    return NULL;
}

int fsb5_decoder_read(Fsb5Decoder *d, float *out, int max_frames) {
    if (!d || max_frames <= 0) return -1;
    if (d->codec == 2) {
        unsigned can = d->pcm_frames_avail - d->pos;
        int take = (int)(can < (unsigned)max_frames ? can : (unsigned)max_frames);
        const int16_t *src = d->pcm + (size_t)d->pos * d->channels;
        for (int i = 0; i < take * d->channels; i++) out[i] = src[i] / 32768.0f;
        d->pos += (unsigned)take;
        return take;
    }
    if (d->codec == 15 && d->vorb)
        return stb_vorbis_get_samples_float_interleaved(d->vorb, d->channels, out, max_frames * d->channels);
    return -1;
}

void fsb5_decoder_close(Fsb5Decoder *d) {
    if (!d) return;
    if (d->vorb) stb_vorbis_close(d->vorb);
    free(d->ogg);
    free(d);
}

int fsb5_decode_all(Fsb5Bank *b, int fsb, int sample, const char *dll_path,
                    float **out_pcm, unsigned *out_frames, char *err, size_t cap) {
    Fsb5SampleInfo info;
    if (fsb5_sample_info(b, fsb, sample, &info)) { errf(err, cap, "bad sample index"); return -1; }
    Fsb5Decoder *d = fsb5_decoder_open(b, fsb, sample, dll_path, err, cap);
    if (!d) return -1;
    unsigned capf = info.frames + 4096;
    float *pcm = malloc(sizeof(float) * capf * (unsigned)info.channels);
    unsigned got = 0;
    for (;;) {
        if (got >= capf) { capf *= 2; pcm = realloc(pcm, sizeof(float) * capf * (unsigned)info.channels); }
        int r = fsb5_decoder_read(d, pcm + (size_t)got * info.channels, (int)(capf - got));
        if (r < 0) { free(pcm), fsb5_decoder_close(d); errf(err, cap, "decode failed"); return -1; }
        if (!r) break;
        got += (unsigned)r;
    }
    fsb5_decoder_close(d);
    *out_pcm = pcm, *out_frames = got;
    return 0;
}
