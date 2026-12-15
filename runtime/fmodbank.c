/*
 * fmodbank.c - native C FMOD bank parser (see fmodbank.h).
 *
 * A direct port of the verified Python POC parsers
 * (poc/fmod-engine/chunks.py, resolver.py, events.py STDT,
 * gen_native_table.py ClipResolver) to C - file layouts re-verified
 * against the 2.01.05 DLL readers in docs/AUDIO-POC.md passes 1-4.
 * All parsers are exact-consumption at bank format 135. Deduplication
 * is first-wins in sorted-bankBasename order, history-compatible with
 * the Python resolver's setdefault behaviour.
 */
#include <dirent.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#include "fmodbank.h"

/* ------------------------------------------------------------------ */
/* small helpers                                                       */
/* ------------------------------------------------------------------ */

typedef unsigned char Guid[16];

static uint16_t rd16(const uint8_t *p) { return (uint16_t)(p[0] | (p[1] << 8)); }
static uint32_t rd32(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}
static float rdf32(const uint8_t *p) { uint32_t u = rd32(p); float f; memcpy(&f, &u, 4); return f; }

static char *xstrdup(const char *s) {
    size_t n = strlen(s) + 1;
    char *p = malloc(n);
    memcpy(p, s, n);
    return p;
}
static char *xstrndup(const char *s, size_t n) {
    char *p = malloc(n + 1);
    memcpy(p, s, n);
    p[n] = 0;
    return p;
}
static void errf(char *err, size_t cap, const char *msg) {
    if (err && cap) snprintf(err, cap, "%s", msg);
}
#define GROW(arr, count, cap)                                                     \
    do {                                                                          \
        if ((count) >= (cap)) {                                                   \
            (cap) = (cap) ? (cap) * 2 : 16;                                       \
            (arr) = realloc((arr), (cap) * sizeof *(arr));                        \
        }                                                                         \
    } while (0)

/* Cursor with sticky error flag. */
typedef struct {
    const uint8_t *p, *end;
    int err;
} Cur;

static uint32_t cur_u32(Cur *c) {
    if (c->err || c->end - c->p < 4) { c->err = 1; return 0; }
    uint32_t v = rd32(c->p);
    c->p += 4;
    return v;
}
static uint16_t cur_u16(Cur *c) {
    if (c->err || c->end - c->p < 2) { c->err = 1; return 0; }
    uint16_t v = rd16(c->p);
    c->p += 2;
    return v;
}
static float cur_f32(Cur *c) {
    if (c->err || c->end - c->p < 4) { c->err = 1; return 0; }
    float v = rdf32(c->p);
    c->p += 4;
    return v;
}
static uint8_t cur_u8(Cur *c) {
    if (c->err || c->end - c->p < 1) { c->err = 1; return 0; }
    return *c->p++;
}
static void cur_guid(Cur *c, Guid g) {
    if (c->err || c->end - c->p < 16) { c->err = 1; memset(g, 0, 16); return; }
    memcpy(g, c->p, 16);
    c->p += 16;
}
/* Studio varint (events.read_varint). */
static uint32_t cur_varint(Cur *c) {
    uint32_t w = cur_u16(c);
    if (w & 0x8000) {
        uint32_t w2 = cur_u16(c);
        return (w & 0x7fff) | (w2 << 15);
    }
    return w;
}
/* char* copy of a varint-length string; also returns length. */
static char *cur_str(Cur *c, unsigned *len) {
    uint32_t w = cur_varint(c);
    if (c->err || (uint32_t)(c->end - c->p) < w) {
        c->err = 1;
        if (len) *len = 0;
        return xstrdup("");
    }
    char *s = xstrndup((const char *)c->p, w);
    c->p += w;
    if (len) *len = w;
    return s;
}

/*
 * Studio bounded array (DLL 0x10097e50/0x10098030): varint word
 * (count = w>>1, bit0 = uniform bound), u16 bound before element 0
 * (uniform) or before each element, elements seek-aligned to bound.
 */
typedef struct {
    Cur *c;
    int n, uniform, i;
    uint16_t bound;
    const uint8_t *elem_start;
    int err;
} Arr;

static void arr_begin(Arr *a, Cur *c) {
    memset(a, 0, sizeof *a);
    a->c = c;
    uint32_t w = cur_varint(c);
    a->n = (int)(w >> 1);
    a->uniform = (int)(w & 1);
    a->err = c->err;
    if (a->n < 0 || a->n > 100000) a->err = 1;
}
static void arr_elem_begin(Arr *a) {
    Cur *c = a->c;
    if (a->i == 0 || !a->uniform) a->bound = cur_u16(c);
    a->elem_start = c->p;
    if (c->err) a->err = 1;
}
static void arr_elem_end(Arr *a) {
    Cur *c = a->c;
    const uint8_t *want = a->elem_start + a->bound;
    if (want > c->end) { a->err = 1; c->err = 1; }
    c->p = want;
    a->i++;
}

/* Tagged tail entry store (INST/TRNB conditions; others discard). */
typedef struct {
    uint32_t tag;
    Guid guid;      /* tag&0xff == 17 */
    float f0, f1;   /* tag&0xff == 32 (range) or 16 */
} TagEnt;

/* Parse the tagged tail at the cursor; store up to cap entries. */
static int cur_tagged(Cur *c, TagEnt *store, int cap, int *nstore) {
    uint32_t total = cur_u32(c);
    if (c->err) return -1;
    const uint8_t *end = c->p + total;
    if (end > c->end) { c->err = 1; return -1; }
    int ns = 0;
    while (c->p < end) {
        TagEnt e;
        memset(&e, 0, sizeof e);
        e.tag = cur_u32(c);
        uint32_t t = e.tag & 0xff;
        if (t == 0 || t == 1 || t == 2 || t == 3 || t == 48) {
        } else if (t == 16) {
            e.f0 = cur_f32(c);
        } else if (t == 32) {
            e.f0 = cur_f32(c);
            e.f1 = cur_f32(c);
        } else if (t == 17) {
            cur_guid(c, e.guid);
        } else {
            c->err = 1;
            return -1;
        }
        if (store && ns < cap) store[ns] = e, ns++;
    }
    if (c->p != end || c->err) return -1;
    if (nstore) *nstore = ns;
    return 0;
}

static int cur_done(Cur *c) { return (c->err || c->p != c->end) ? -1 : 0; }

/* ------------------------------------------------------------------ */
/* SpookyHash parameter IDs (DLL 0x100b7c40 -> 0x10001040 short path) */
/* ------------------------------------------------------------------ */

static uint32_t rol32(uint32_t x, int n) { return (x << n) | (x >> (32 - n)); }
static uint32_t ror32(uint32_t x, int n) { return (x >> n) | (x << (32 - n)); }

static uint32_t le_word(const unsigned char *d, int off, int avail) {
    uint32_t v = 0;
    for (int i = 0; i < 4 && i < avail; i++) v |= (uint32_t)d[off + i] << (8 * i);
    return v;
}
static uint16_t le_half(const unsigned char *d, int off) {
    return (uint16_t)(d[off] | (d[off + 1] << 8));
}

static void spooky_chunk(const unsigned char *data, int ln, uint32_t s1, uint32_t s2,
                         uint32_t *o1, uint32_t *o2) {
    uint32_t edi = s1 + (uint32_t)ln + 0xdeadbeefu + s2;
    uint32_t esi = s1 + (uint32_t)ln + 0xdeadbeefu;
    uint32_t ecx = esi;
    if (ln == 0) { *o1 = edi, *o2 = ecx; return; }
    if (ln >= 9) {
        if (ln == 9) edi += data[8];
        else if (ln == 10) edi += le_half(data, 8);
        else if (ln == 11) edi += le_word(data, 8, 3);
        else edi += le_word(data, 8, 4);
    }
    if (ln >= 5) {
        if (ln == 5) ecx += data[4];
        else if (ln == 6) ecx += le_half(data, 4);
        else if (ln == 7) ecx += le_word(data, 4, 3);
        else ecx += le_word(data, 4, 4);
        esi += le_word(data, 0, 4);
    } else if (ln == 4) {
        esi += le_word(data, 0, 4);
    } else if (ln == 3) {
        esi += le_word(data, 0, 3);
    } else if (ln == 2) {
        esi += le_half(data, 0);
    } else {
        esi += data[0];
    }
    uint32_t w = esi;
    edi ^= ecx;
    edi -= rol32(ecx, 14);
    esi = (edi ^ w) - rol32(edi, 11);
    ecx ^= esi;
    ecx -= ror32(esi, 7);
    edi ^= ecx;
    edi -= rol32(ecx, 16);
    uint32_t edx = (edi ^ esi) - rol32(edi, 4);
    ecx ^= edx;
    ecx -= rol32(edx, 14);
    edi ^= ecx;
    edi -= ror32(ecx, 8);
    *o1 = edi;
    *o2 = ecx;
}

void nf_guid_to_param_id(const unsigned char guid[16], unsigned int *id1, unsigned int *id2) {
    uint32_t s1 = 0, s2 = 0;
    static const struct { int off, ln; } chunks[4] = {{0, 4}, {4, 2}, {6, 2}, {8, 8}};
    for (int i = 0; i < 4; i++)
        spooky_chunk(guid + chunks[i].off, chunks[i].ln, s1, s2, &s1, &s2);
    *id1 = s1;
    *id2 = s2;
}

/* ------------------------------------------------------------------ */
/* resolver graph storage                                              */
/* ------------------------------------------------------------------ */

typedef struct { Guid guid; char *path; } StrEnt;
typedef struct { char *name; unsigned nlen; float v; } PropF;
typedef struct { char *name; unsigned nlen; char *val; unsigned vlen; } PropS;
typedef struct {
    Guid guids[5];
    uint32_t max_instances;   /* EVTB u50: concurrent-instance cap (oracle) */
    uint32_t steal_mode;      /* EVTB u_b: 0 fail-new, 1 unlimited, 2 oldest, 3 quietest */
    float cooldown;           /* EVTB f_c: min seconds between successful Starts */
    Guid *sheets; int nsheets, capsheets;
    PropF *upf; int nupf, capupf;
    PropS *ups; int nups, capups;
    Guid *bus_guids; int nbus, capbus;
    uint32_t *pairs; int npairs, cappairs; /* paramid hash pairs (2 per) */
    char *bank;
} Evtb;
typedef struct { Guid guid; uint32_t pos, len; } TlClip;
typedef struct { uint32_t pos; char *name; unsigned nlen; uint32_t aux; Guid guid; } TlMarker;
typedef struct { uint32_t upper, lower, pos; float tempo; } TlBeat;
typedef struct {
    Guid own;
    TlClip *a1; int na1, capa1;
    TlClip *a2; int na2, capa2;
    TlMarker *markers; int nmarkers, capmarkers;
    TlBeat *beats; int nbeats, capbeats;
} Tl;
typedef struct { Guid tl, marker; uint32_t ub; int gated; float lo, hi; } TrackEnd;
typedef struct {
    Guid own, param;
    Guid *insts; int ninsts, capinsts;
    Guid *ctro; int nctro, capctro;
} Pmlb;
typedef struct {
    Guid guid;
    uint32_t type;
    char *name;
    float f[6];
} Prmb;
typedef struct { Guid pg; float lo, hi; int has; } InstCond;
typedef struct {
    Guid guid, track;
    InstCond cond;
    float f80, semitones;
    uint32_t source_frame;
    Guid nested;
} InstRec;
typedef struct { uint32_t key; Guid pg; float v; } EvibParam;
typedef struct {
    Guid own, target;
    EvibParam *params; int nparams, capparams;
} EvitRec;
typedef struct { Guid ig, wg; char *bank; } WaitWg;
typedef struct { Guid ig; float w; } PlItem;
typedef struct { Guid own; PlItem *items; int nitems, capitems; char *bank; } Playlist;
typedef struct { Guid wg; char *bank; int fsb, sample; } WavLoc;
typedef struct { Guid own; Guid *a1; int n1, cap1; Guid *a2; int n2, cap2; Guid *a3; int n3, cap3; float pair_a, pair_b; } BusRec;
enum { SB_GB = 0, SB_MB, SB_RB, SB_IB };
typedef struct { Guid own; int kind; Guid nested; } SbRec;
typedef struct {
    Guid own;
    uint32_t type;
    uint8_t bypass;
    double *vals; int nvals, capvals;
} BefbRec;
typedef struct { Guid guid, target, curve; uint32_t prop; } CtrlRec;
typedef struct { uint32_t w0; float y, tan; uint32_t w3; } CurvKnot;
typedef struct { Guid guid, owner; CurvKnot *knots; int nknots, capknots; } CurvRec;
typedef struct {
    Guid g1, g2; uint32_t ua, type, uc;
    float floats[11]; int nfloats; uint8_t flag;
} ModbRec;
/* PASS 7: property attachment + snapshot sends (see docs/AUDIO-POC.md). */
typedef struct {
    Guid owner, map;
    uint32_t key, h1, h2;
    Guid *ctrl; int nctrl, capctrl;   /* PROP a1: CTRL GUIDs */
    Guid *modb; int nmodb, capmodb;   /* PROP a2: MODB g1 GUIDs */
} PropRec;
typedef struct { Guid guid, target; float f; uint8_t flag; } SefbRec;
typedef struct { uint32_t key; Guid guid; uint32_t u; float f; } SnapEntRec;
typedef struct {
    Guid guid; uint32_t ua, ub; uint8_t flag; float f;
    SnapEntRec *ents; int nents, capents;
} SnabRec;
typedef struct { float x, y; } MapKnot;
typedef struct { Guid guid; MapKnot *knots; int nknots, capknots; } MapRec;
/* Pass 11 scatterer definition (SPIB body fields). */
typedef struct {
    Guid own;
    uint32_t u_a;
    float pair_a, pair_b, gate5e;
    uint32_t gate39;
} SpibRec;

struct NfBankDb {
    StrEnt *strings; int nstrings, capstrings;
    Evtb *evtb; int nevtb, capevtb;
    Tl *tls; int ntls, captls;
    TrackEnd *tracks; int ntracks, captracks;
    Pmlb *pmlb; int npmlb, cappmlb;
    Prmb *prmb; int nprmb, capprmb;
    InstRec *inst; int ninst, capinst;
    EvitRec *evit; int nevit, capevit;
    WaitWg *waitwg; int nwaitwg, capwaitwg;
    Playlist *playlists; int nplaylists, capplaylists;
    WavLoc *wavloc; int nwavloc, capwavloc;
    BusRec *bus; int nbus, capbus;          /* *SB own guid -> BUS arrays */
    SbRec *sbs; int nsbs, capsbs;
    BefbRec *befb; int nbefb, capbefb;
    CtrlRec *ctrl; int nctrl, capctrl;
    CurvRec *curv; int ncurv, capcurv;
    ModbRec *modb; int nmodb, capmodb;
    PropRec *prop; int nprop, capprop;
    SefbRec *sefb; int nsefb, capsefb;
    SnabRec *snab; int nsnab, capsnab;
    MapRec *map; int nmap, capmap;
    SpibRec *spib; int nspib, capspib;
    int paramid_checked, paramid_ok;
};

/* first-wins lookups (linear; tables are a few thousand entries) */
static StrEnt *find_str(NfBankDb *db, const Guid g) {
    for (int i = 0; i < db->nstrings; i++)
        if (!memcmp(db->strings[i].guid, g, 16)) return &db->strings[i];
    return NULL;
}
static const char *path_of(NfBankDb *db, const Guid g) {
    StrEnt *s = find_str(db, g);
    return s ? s->path : "";
}
static Evtb *find_evtb(NfBankDb *db, const Guid g) {
    for (int i = 0; i < db->nevtb; i++)
        if (!memcmp(db->evtb[i].guids[0], g, 16)) return &db->evtb[i];
    return NULL;
}
static Tl *find_tl(NfBankDb *db, const Guid g) {
    for (int i = 0; i < db->ntls; i++)
        if (!memcmp(db->tls[i].own, g, 16)) return &db->tls[i];
    return NULL;
}
static Pmlb *find_pmlb(NfBankDb *db, const Guid g) {
    for (int i = 0; i < db->npmlb; i++)
        if (!memcmp(db->pmlb[i].own, g, 16)) return &db->pmlb[i];
    return NULL;
}
static Prmb *find_prmb(NfBankDb *db, const Guid g) {
    for (int i = 0; i < db->nprmb; i++)
        if (!memcmp(db->prmb[i].guid, g, 16)) return &db->prmb[i];
    return NULL;
}
static InstRec *find_inst(NfBankDb *db, const Guid g) {
    for (int i = 0; i < db->ninst; i++)
        if (!memcmp(db->inst[i].guid, g, 16)) return &db->inst[i];
    return NULL;
}
static EvitRec *find_evit(NfBankDb *db, const Guid g) {
    for (int i = 0; i < db->nevit; i++)
        if (!memcmp(db->evit[i].own, g, 16)) return &db->evit[i];
    return NULL;
}
static WaitWg *find_waitwg(NfBankDb *db, const Guid g) {
    for (int i = 0; i < db->nwaitwg; i++)
        if (!memcmp(db->waitwg[i].ig, g, 16)) return &db->waitwg[i];
    return NULL;
}
static Playlist *find_playlist(NfBankDb *db, const Guid g) {
    for (int i = 0; i < db->nplaylists; i++)
        if (!memcmp(db->playlists[i].own, g, 16)) return &db->playlists[i];
    return NULL;
}
static WavLoc *find_wavloc(NfBankDb *db, const Guid g) {
    for (int i = 0; i < db->nwavloc; i++)
        if (!memcmp(db->wavloc[i].wg, g, 16)) return &db->wavloc[i];
    return NULL;
}
static BusRec *find_bus(NfBankDb *db, const Guid g) {
    for (int i = 0; i < db->nbus; i++)
        if (!memcmp(db->bus[i].own, g, 16)) return &db->bus[i];
    return NULL;
}
static SbRec *find_sb(NfBankDb *db, const Guid g) {
    for (int i = 0; i < db->nsbs; i++)
        if (!memcmp(db->sbs[i].own, g, 16)) return &db->sbs[i];
    return NULL;
}
static BefbRec *find_befb(NfBankDb *db, const Guid g) {
    for (int i = 0; i < db->nbefb; i++)
        if (!memcmp(db->befb[i].own, g, 16)) return &db->befb[i];
    return NULL;
}

/* ------------------------------------------------------------------ */
/* RIFF walk                                                           */
/* ------------------------------------------------------------------ */

typedef struct {
    const uint8_t *base;
    size_t size;
} Map;

/* Iterate chunks in [start,end). cb(off, fourcc, sz, listtype|NULL). */
typedef int (*WalkCb)(void *ctx, const Map *m, size_t off, const char cid[4],
                      uint32_t sz, const char ltype[4]);

static int walk_range(const Map *m, size_t start, size_t end, WalkCb cb, void *ctx) {
    size_t p = start;
    while (p + 8 <= end && p + 8 <= m->size) {
        uint32_t sz = rd32(m->base + p + 4);
        if (p + 8 + sz > end || p + 8 + sz > m->size) return -1;
        char lt[4] = {0, 0, 0, 0};
        if (!memcmp(m->base + p, "LIST", 4) && sz >= 4) memcpy(lt, m->base + p + 8, 4);
        if (cb(ctx, m, p, (const char *)m->base + p, sz, lt)) return -1;
        p += 8 + sz + (sz & 1);
    }
    return 0;
}

typedef struct {
    char key[16]; /* "LISTEVTS" or "STDT" etc */
    size_t off;
    uint32_t sz;
} Section;

typedef struct {
    Section *secs;
    int nsecs, capsecs;
    size_t proj_off;
    uint32_t proj_sz;
} Fev;

static void fev_add(Fev *f, const char *key, size_t off, uint32_t sz) {
    GROW(f->secs, f->nsecs, f->capsecs);
    Section *s = &f->secs[f->nsecs++];
    memset(s, 0, sizeof *s);
    size_t n = strlen(key);
    if (n > 15) n = 15;
    memcpy(s->key, key, n);
    s->off = off;
    s->sz = sz;
}

struct proj_ctx { Fev *f; };
static int proj_cb(void *ctxv, const Map *m, size_t off, const char cid[4], uint32_t sz, const char lt[4]) {
    Fev *f = ((struct proj_ctx *)ctxv)->f;
    char key[16];
    memset(key, 0, sizeof key);
    memcpy(key, cid, 4);
    if (lt[0]) memcpy(key + 4, lt, 4);
    fev_add(f, key, off, sz);
    (void)m;
    return 0;
}
struct top_ctx { Fev *f; int found; };
static int top_cb(void *ctxv, const Map *m, size_t off, const char cid[4], uint32_t sz, const char lt[4]) {
    struct top_ctx *t = ctxv;
    if (!memcmp(cid, "LIST", 4) && !memcmp(lt, "PROJ", 4) && !t->found) {
        t->found = 1;
        t->f->proj_off = off;
        t->f->proj_sz = sz;
        struct proj_ctx pc = {t->f};
        walk_range(m, off + 12, off + 8 + sz, proj_cb, &pc);
    }
    return 0;
}

static int fev_parse(const Map *m, Fev *f) {
    memset(f, 0, sizeof *f);
    if (m->size < 12 || memcmp(m->base, "RIFF", 4) || memcmp(m->base + 8, "FEV ", 4))
        return -1;
    struct top_ctx t = {f, 0};
    if (walk_range(m, 12, m->size, top_cb, &t) || !t.found) return -1;
    return 0;
}

static Section *fev_section(Fev *f, const char *key) {
    /* first match (python keeps lists; banks have one of each) */
    for (int i = 0; i < f->nsecs; i++)
        if (!strcmp(f->secs[i].key, key)) return &f->secs[i];
    return NULL;
}

/* Body cursor for a chunk at off with size sz. */
static Cur chunk_cur(const Map *m, size_t off, uint32_t sz) {
    Cur c;
    c.p = m->base + off + 8;
    c.end = m->base + off + 8 + sz;
    if (c.end > m->base + m->size) { c.end = m->base + m->size; c.err = 1; }
    else c.err = 0;
    return c;
}

/* ------------------------------------------------------------------ */
/* chunk body parsers (exact consumption at fmt 135)                   */
/* ------------------------------------------------------------------ */

static int read_guid_array(Cur *c, Guid **out, int *n, int *cap) {
    Arr a;
    arr_begin(&a, c);
    Guid *arr = NULL;
    int cnt = 0, cp = 0;
    for (int i = 0; i < a.n && !a.err; i++) {
        arr_elem_begin(&a);
        Guid g;
        cur_guid(c, g);
        GROW(arr, cnt, cp);
        memcpy(arr[cnt++], g, 16);
        arr_elem_end(&a);
    }
    if (a.err || c->err) { free(arr); return -1; }
    *out = arr, *n = cnt, *cap = cp;
    return 0;
}
static int read_u32_array(Cur *c, uint32_t **out, int *n, int *cap) {
    Arr a;
    arr_begin(&a, c);
    uint32_t *arr = NULL;
    int cnt = 0, cp = 0;
    for (int i = 0; i < a.n && !a.err; i++) {
        arr_elem_begin(&a);
        uint32_t v = cur_u32(c);
        GROW(arr, cnt, cp);
        arr[cnt++] = v;
        arr_elem_end(&a);
    }
    if (a.err || c->err) { free(arr); return -1; }
    *out = arr, *n = cnt, *cap = cp;
    return 0;
}

static int parse_evtb(Cur *c, Evtb *e) {
    memset(e, 0, sizeof *e);
    for (int i = 0; i < 5; i++) cur_guid(c, e->guids[i]);
    e->max_instances = cur_u32(c); (void)cur_u32(c); (void)cur_u8(c); (void)cur_u32(c);
    if (read_guid_array(c, &e->sheets, &e->nsheets, &e->capsheets)) return -1;
    {   /* {string,f32} */
        Arr a; arr_begin(&a, c);
        for (int i = 0; i < a.n && !a.err; i++) {
            arr_elem_begin(&a);
            unsigned nl; char *nm = cur_str(c, &nl); float v = cur_f32(c);
            GROW(e->upf, e->nupf, e->capupf);
            e->upf[e->nupf].name = nm, e->upf[e->nupf].nlen = nl, e->upf[e->nupf].v = v, e->nupf++;
            arr_elem_end(&a);
        }
        if (a.err) return -1;
    }
    {   /* {string,string} */
        Arr a; arr_begin(&a, c);
        for (int i = 0; i < a.n && !a.err; i++) {
            arr_elem_begin(&a);
            unsigned nl, vl; char *nm = cur_str(c, &nl); char *vv = cur_str(c, &vl);
            GROW(e->ups, e->nups, e->capups);
            e->ups[e->nups].name = nm, e->ups[e->nups].nlen = nl;
            e->ups[e->nups].val = vv, e->ups[e->nups].vlen = vl, e->nups++;
            arr_elem_end(&a);
        }
        if (a.err) return -1;
    }
    (void)cur_f32(c); e->steal_mode = cur_u32(c); e->cooldown = cur_f32(c); (void)cur_u32(c);
    if (read_guid_array(c, &e->bus_guids, &e->nbus, &e->capbus)) return -1;
    {   /* {u32,u32} param hash pairs */
        Arr a; arr_begin(&a, c);
        for (int i = 0; i < a.n && !a.err; i++) {
            arr_elem_begin(&a);
            uint32_t x = cur_u32(c), y = cur_u32(c);
            GROW(e->pairs, e->npairs, e->cappairs);
            e->pairs[e->npairs++] = x;
            GROW(e->pairs, e->npairs, e->cappairs);
            e->pairs[e->npairs++] = y;
            arr_elem_end(&a);
        }
        if (a.err) return -1;
    }
    { Guid *tmp = NULL; int n = 0, cp = 0; if (read_guid_array(c, &tmp, &n, &cp)) return -1; free(tmp); }
    return cur_done(c);
}

static int read_clip_array(Cur *c, TlClip **out, int *n, int *cap) {
    Arr a; arr_begin(&a, c);
    TlClip *arr = NULL; int cnt = 0, cp = 0;
    for (int i = 0; i < a.n && !a.err; i++) {
        arr_elem_begin(&a);
        TlClip cl;
        cur_guid(c, cl.guid);
        cl.pos = cur_u32(c);
        cl.len = cur_u32(c);
        GROW(arr, cnt, cp);
        arr[cnt++] = cl;
        arr_elem_end(&a);
    }
    if (a.err || c->err) { free(arr); return -1; }
    *out = arr, *n = cnt, *cap = cp;
    return 0;
}

static int parse_tlnb(Cur *c, Tl *t) {
    memset(t, 0, sizeof *t);
    cur_guid(c, t->own);
    if (read_clip_array(c, &t->a1, &t->na1, &t->capa1)) return -1;
    if (read_clip_array(c, &t->a2, &t->na2, &t->capa2)) return -1;
    {   /* a3: {u32, tagged} - validate only */
        Arr a; arr_begin(&a, c);
        for (int i = 0; i < a.n && !a.err; i++) {
            arr_elem_begin(&a);
            (void)cur_u32(c);
            if (cur_tagged(c, NULL, 0, NULL)) a.err = 1;
            arr_elem_end(&a);
        }
        if (a.err) return -1;
    }
    {   /* markers {guid, u32, string, u32} */
        Arr a; arr_begin(&a, c);
        for (int i = 0; i < a.n && !a.err; i++) {
            arr_elem_begin(&a);
            Guid g; cur_guid(c, g);
            uint32_t pos = cur_u32(c);
            unsigned nl; char *nm = cur_str(c, &nl);
            uint32_t aux = cur_u32(c); /* pass 19: loop-region length */
            GROW(t->markers, t->nmarkers, t->capmarkers);
            memcpy(t->markers[t->nmarkers].guid, g, 16);
            t->markers[t->nmarkers].pos = pos;
            t->markers[t->nmarkers].name = nm;
            t->markers[t->nmarkers].nlen = nl;
            t->markers[t->nmarkers].aux = aux;
            t->nmarkers++;
            arr_elem_end(&a);
        }
        if (a.err) return -1;
    }
    {   /* beats {guid, upper, lower, pos, tempo} */
        Arr a; arr_begin(&a, c);
        for (int i = 0; i < a.n && !a.err; i++) {
            arr_elem_begin(&a);
            Guid g; cur_guid(c, g);
            TlBeat b;
            b.upper = cur_u32(c); b.lower = cur_u32(c); b.pos = cur_u32(c); b.tempo = cur_f32(c);
            GROW(t->beats, t->nbeats, t->capbeats);
            t->beats[t->nbeats++] = b;
            arr_elem_end(&a);
        }
        if (a.err) return -1;
    }
    return cur_done(c);
}

static int parse_trnb(Cur *c, TrackEnd *track) {
    Guid own;
    cur_guid(c, own);
    cur_guid(c, track->marker);
    (void)cur_u32(c);
    track->ub = cur_u32(c);
    TagEnt tail[2];
    int n = 0;
    if (cur_tagged(c, tail, 2, &n)) return -1;
    if (n == 2 && tail[0].tag == 17 && tail[1].tag == 0x5020) {
        track->gated = 1;
        track->lo = tail[1].f0;
        track->hi = tail[1].f1;
    }
    (void)cur_u32(c); (void)cur_u32(c); (void)cur_f32(c); (void)cur_u32(c);
    return cur_done(c);
}

static int parse_pmlb(Cur *c, Pmlb *p) {
    memset(p, 0, sizeof *p);
    cur_guid(c, p->own);
    cur_guid(c, p->param);
    if (read_guid_array(c, &p->insts, &p->ninsts, &p->capinsts)) return -1;
    (void)cur_u32(c);
    return cur_done(c);
}

static int parse_prmb(Cur *c, Prmb *p) {
    memset(p, 0, sizeof *p);
    cur_guid(c, p->guid);
    (void)cur_u32(c);
    p->type = cur_u32(c);
    unsigned nl;
    p->name = cur_str(c, &nl);
    for (int i = 0; i < 6; i++) p->f[i] = cur_f32(c);
    return cur_done(c);
}

static int parse_inst(Cur *c, InstRec *r) {
    memset(r, 0, sizeof *r);
    cur_guid(c, r->track);
    r->f80 = cur_f32(c); r->semitones = cur_f32(c);
    (void)cur_u32(c); (void)cur_u32(c);
    (void)cur_f32(c); (void)cur_f32(c); (void)cur_f32(c); (void)cur_f32(c);
    (void)cur_u32(c); (void)cur_u32(c);
    Guid g60; cur_guid(c, g60);
    (void)cur_f32(c); (void)cur_f32(c); (void)cur_u32(c);
    {   /* nested bounded block */
        uint16_t bound = cur_u16(c);
        const uint8_t *start = c->p;
        Guid ng; cur_guid(c, ng);
        memcpy(r->nested, ng, 16); /* pass 17: GBUS chain resolution at emit */
        (void)cur_u32(c); (void)cur_u32(c);
        if (start + bound > c->end) { c->err = 1; return -1; }
        c->p = start + bound;
    }
    (void)cur_u32(c); r->source_frame = cur_u32(c); (void)cur_f32(c); (void)cur_f32(c);
    TagEnt tail[16];
    int ntail = 0;
    if (cur_tagged(c, tail, 16, &ntail)) return -1;
    Guid pg; int have_pg = 0;
    memset(pg, 0, 16);
    for (int i = 0; i < ntail; i++) {
        uint32_t t = tail[i].tag & 0xff;
        if (t == 17) { memcpy(pg, tail[i].guid, 16), have_pg = 1; }
        else if (t == 32 && have_pg) {
            r->cond.has = 1;
            memcpy(r->cond.pg, pg, 16);
            r->cond.lo = tail[i].f0;
            r->cond.hi = tail[i].f1;
            break;
        }
    }
    return cur_done(c);
}

static int parse_evib(Cur *c, EvitRec *e) {
    memset(e, 0, sizeof *e);
    cur_guid(c, e->own);
    cur_guid(c, e->target);
    (void)cur_f32(c);
    Arr a; arr_begin(&a, c);
    for (int i = 0; i < a.n && !a.err; i++) {
        arr_elem_begin(&a);
        EvibParam p;
        p.key = cur_u32(c);
        cur_guid(c, p.pg);
        p.v = cur_f32(c);
        GROW(e->params, e->nparams, e->capparams);
        e->params[e->nparams++] = p;
        arr_elem_end(&a);
    }
    if (a.err) return -1;
    return cur_done(c);
}

static int parse_plst(Cur *c, PlItem **out, int *n, int *cap) {
    (void)cur_u32(c); (void)cur_u32(c);
    Arr a; arr_begin(&a, c);
    PlItem *arr = NULL; int cnt = 0, cp = 0;
    for (int i = 0; i < a.n && !a.err; i++) {
        arr_elem_begin(&a);
        PlItem it;
        cur_guid(c, it.ig);
        it.w = cur_f32(c);
        GROW(arr, cnt, cp);
        arr[cnt++] = it;
        arr_elem_end(&a);
    }
    if (a.err || c->err) { free(arr); return -1; }
    *out = arr, *n = cnt, *cap = cp;
    return cur_done(c);
}

static int parse_sb_body(Cur *c, SbRec *r) {
    memset(r, 0, sizeof *r);
    cur_guid(c, r->own);
    uint16_t bound = cur_u16(c);
    const uint8_t *start = c->p;
    cur_guid(c, r->nested);
    (void)cur_u32(c); (void)cur_u32(c);
    if (start + bound > c->end) { c->err = 1; return -1; }
    c->p = start + bound;
    return cur_done(c);
}

static int parse_bus_body(Cur *c, BusRec *b) {
    memset(b, 0, sizeof *b);
    (void)cur_u8(c);
    (void)cur_u32(c);
    if (read_guid_array(c, &b->a1, &b->n1, &b->cap1)) return -1;
    if (read_guid_array(c, &b->a2, &b->n2, &b->cap2)) return -1;
    {   /* bounded float pair */
        uint16_t bound = cur_u16(c);
        const uint8_t *start = c->p;
        b->pair_a = cur_f32(c); b->pair_b = cur_f32(c);
        if (start + bound > c->end) { c->err = 1; return -1; }
        c->p = start + bound;
    }
    if (read_guid_array(c, &b->a3, &b->n3, &b->cap3)) return -1;
    (void)cur_u32(c); (void)cur_u32(c);
    { uint32_t *t = NULL; int n = 0, cp = 0; if (read_u32_array(c, &t, &n, &cp)) return -1; free(t); }
    { uint32_t *t = NULL; int n = 0, cp = 0; if (read_u32_array(c, &t, &n, &cp)) return -1; free(t); }
    (void)cur_u32(c);
    return cur_done(c);
}

static int parse_befb(Cur *c, Guid own, uint32_t *type, uint8_t *bypass) {
    cur_guid(c, own);
    *type = cur_u32(c);
    *bypass = cur_u8(c);
    return cur_done(c);
}

static int parse_pmef(Cur *c, double **vals, int *nvals, int *capvals) {
    uint32_t count = cur_u32(c);
    double *arr = NULL; int cnt = 0, cp = 0;
    for (uint32_t i = 0; i < count && !c->err; i++) {
        uint32_t t = cur_u32(c);
        double v = 0;
        if (t == 0) v = cur_f32(c);
        else if (t == 1) v = cur_u32(c);
        else if (t == 2) v = cur_u8(c);
        else if (t == 3) { unsigned nl; char *s = cur_str(c, &nl); free(s); }
        else { c->err = 1; break; }
        GROW(arr, cnt, cp);
        arr[cnt++] = v;
    }
    (void)cur_u8(c);
    if (c->err) { free(arr); return -1; }
    *vals = arr, *nvals = cnt, *capvals = cp;
    return cur_done(c);
}

static int parse_ctrl(Cur *c, CtrlRec *r) {
    memset(r, 0, sizeof *r);
    cur_guid(c, r->guid);
    cur_guid(c, r->target);
    cur_guid(c, r->curve);
    r->prop = cur_u32(c);
    return cur_done(c);
}

static int parse_curv(Cur *c, CurvRec *r) {
    memset(r, 0, sizeof *r);
    cur_guid(c, r->guid);
    cur_guid(c, r->owner);
    Arr a; arr_begin(&a, c);
    for (int i = 0; i < a.n && !a.err; i++) {
        arr_elem_begin(&a);
        CurvKnot k;
        k.w0 = cur_u32(c); k.y = cur_f32(c); k.tan = cur_f32(c); k.w3 = cur_u32(c);
        GROW(r->knots, r->nknots, r->capknots);
        r->knots[r->nknots++] = k;
        arr_elem_end(&a);
    }
    if (a.err) return -1;
    return cur_done(c);
}

static int parse_modb(Cur *c, ModbRec *r) {
    memset(r, 0, sizeof *r);
    uint16_t bound = cur_u16(c);
    const uint8_t *start = c->p;
    cur_guid(c, r->g1);
    cur_guid(c, r->g2);
    r->ua = cur_u32(c);
    r->type = cur_u32(c);
    r->uc = cur_u32(c);
    if (start + bound > c->end) { c->err = 1; return -1; }
    c->p = start + bound;
    if (r->type == 0) {
        for (int i = 0; i < 10; i++) r->floats[i] = cur_f32(c);
        r->floats[10] = cur_f32(c);
        r->nfloats = 11;
    } else if (r->type == 1) {
        r->floats[0] = cur_f32(c);
        r->nfloats = 1;
    } else if (r->type == 2) {
        for (int i = 0; i < 5; i++) r->floats[i] = cur_f32(c);
        r->flag = cur_u8(c);
        r->nfloats = 5;
    } else if (r->type == 3) {
        (void)cur_u32(c); (void)cur_u32(c);
        for (int i = 0; i < 4; i++) r->floats[i] = cur_f32(c);
        r->nfloats = 4;
    } else {
        c->err = 1;
        return -1;
    }
    return cur_done(c);
}

static int parse_prop(Cur *c, PropRec *r) {
    memset(r, 0, sizeof *r);
    r->key = cur_u32(c); r->h1 = cur_u16(c); r->h2 = cur_u16(c);
    cur_guid(c, r->map);
    if (read_guid_array(c, &r->ctrl, &r->nctrl, &r->capctrl)) return -1;
    if (read_guid_array(c, &r->modb, &r->nmodb, &r->capmodb)) return -1;
    return cur_done(c);
}

static int parse_sefb(Cur *c, SefbRec *r) {
    memset(r, 0, sizeof *r);
    cur_guid(c, r->guid); cur_guid(c, r->target);
    r->f = cur_f32(c); r->flag = cur_u8(c);
    return cur_done(c);
}

static int parse_snab(Cur *c, SnabRec *r) {
    memset(r, 0, sizeof *r);
    cur_guid(c, r->guid);
    r->ua = cur_u32(c);
    Arr a; arr_begin(&a, c);
    for (int i = 0; i < a.n && !a.err; i++) {
        arr_elem_begin(&a);
        SnapEntRec e;
        memset(&e, 0, sizeof e);
        e.key = cur_u32(c);
        cur_guid(c, e.guid);
        e.u = cur_u32(c); e.f = cur_f32(c);
        GROW(r->ents, r->nents, r->capents);
        r->ents[r->nents++] = e;
        arr_elem_end(&a);
    }
    if (a.err) return -1;
    r->flag = cur_u8(c); r->ub = cur_u32(c); r->f = cur_f32(c);
    return cur_done(c);
}

static int parse_scef(Cur *c) {
    Guid g; cur_guid(c, g);
    (void)cur_u8(c);
    Guid *t = NULL; int n = 0, cp = 0;
    if (read_guid_array(c, &t, &n, &cp)) return -1;
    free(t); t = NULL; n = 0; cp = 0;
    if (read_guid_array(c, &t, &n, &cp)) return -1;
    free(t);
    return cur_done(c);
}

static int parse_map(Cur *c, MapRec *r) {
    memset(r, 0, sizeof *r);
    cur_guid(c, r->guid);
    Arr a; arr_begin(&a, c);
    for (int i = 0; i < a.n && !a.err; i++) {
        arr_elem_begin(&a);
        MapKnot k;
        k.x = cur_f32(c); k.y = cur_f32(c);
        GROW(r->knots, r->nknots, r->capknots);
        r->knots[r->nknots++] = k;
        arr_elem_end(&a);
    }
    if (a.err) return -1;
    return cur_done(c);
}

static int parse_spib(Cur *c, SpibRec *r) {
    memset(r, 0, sizeof *r);
    cur_guid(c, r->own);
    r->u_a = cur_u32(c); (void)cur_u32(c);
    r->pair_a = cur_f32(c); r->pair_b = cur_f32(c);
    r->gate39 = cur_u32(c); r->gate5e = cur_f32(c);
    (void)cur_u32(c); (void)cur_u32(c);
    return cur_done(c);
}

static SpibRec *find_spib(NfBankDb *db, const Guid g) {
    for (int i = 0; i < db->nspib; i++)
        if (!memcmp(db->spib[i].own, g, 16)) return &db->spib[i];
    return NULL;
}

/* ------------------------------------------------------------------ */
/* section/item walking + per-bank load                                */
/* ------------------------------------------------------------------ */

typedef struct { char cid[4]; char lt[4]; size_t off; uint32_t sz; } ChEnt;
typedef struct { ChEnt ch[32]; int n; } ChList;

static int collect_cb(void *ctxv, const Map *m, size_t off, const char cid[4], uint32_t sz, const char lt[4]) {
    (void)m;
    ChList *l = ctxv;
    if (l->n >= 32) return 0;
    ChEnt *e = &l->ch[l->n++];
    memcpy(e->cid, cid, 4);
    memcpy(e->lt, lt, 4);
    e->off = off;
    e->sz = sz;
    return 0;
}
static void collect_children(const Map *m, size_t off, uint32_t sz, ChList *out) {
    memset(out, 0, sizeof *out);
    if (sz < 4) return;
    walk_range(m, off + 12, off + 8 + sz, collect_cb, out);
}
static const ChEnt *ch_find(const ChList *l, const char cid[4]) {
    for (int i = 0; i < l->n; i++)
        if (!memcmp(l->ch[i].cid, cid, 4)) return &l->ch[i];
    return NULL;
}

typedef struct {
    NfBankDb *db;
    const Map *m;
    const char *bank;
    NfParseCounts *counts;
} PCtx;

typedef int (*ItemCb)(PCtx *pc, size_t off, uint32_t sz);
typedef struct {
    PCtx *pc;
    const char *want_lt; /* NULL: match bare cid == want_cid */
    const char *want_cid;
    ItemCb cb;
} SecWalk;

static int secwalk_cb(void *ctxv, const Map *m, size_t off, const char cid[4], uint32_t sz, const char lt[4]) {
    (void)m;
    SecWalk *w = ctxv;
    if (w->want_lt) {
        if (memcmp(cid, "LIST", 4) || memcmp(lt, w->want_lt, 4)) return 0;
    } else {
        if (memcmp(cid, w->want_cid, 4)) return 0;
    }
    return w->cb(w->pc, off, sz);
}

static void walk_section(PCtx *pc, Fev *f, const char *secname,
                         const char *want_lt, const char *want_cid, ItemCb cb) {
    Section *s = fev_section(f, secname);
    if (!s) return;
    SecWalk w = {pc, want_lt, want_cid, cb};
    walk_range(pc->m, s->off + 12, s->off + 8 + s->sz, secwalk_cb, &w);
}

static void note_ok(PCtx *pc, long *field) {
    if (pc->counts) (*field)++;
}
static void note_err(PCtx *pc, long *field) {
    (void)field;
    if (pc->counts) pc->counts->errors++;
}

/* ---- individual item handlers ---- */

static int item_evtb(PCtx *pc, size_t off, uint32_t sz) {
    ChList l;
    collect_children(pc->m, off, sz, &l);
    const ChEnt *e = ch_find(&l, "EVTB");
    if (!e) { note_err(pc, &pc->counts->evtb); return 0; }
    Cur c = chunk_cur(pc->m, e->off, e->sz);
    Evtb rec;
    if (parse_evtb(&c, &rec)) { note_err(pc, &pc->counts->evtb); return 0; }
    note_ok(pc, &pc->counts->evtb);
    if (find_evtb(pc->db, rec.guids[0])) {
        /* duplicate: free parsed arrays, keep first */
        free(rec.sheets); free(rec.bus_guids); free(rec.pairs);
        for (int i = 0; i < rec.nupf; i++) free(rec.upf[i].name);
        for (int i = 0; i < rec.nups; i++) free(rec.ups[i].name), free(rec.ups[i].val);
        free(rec.upf); free(rec.ups);
        return 0;
    }
    rec.bank = xstrdup(pc->bank);
    GROW(pc->db->evtb, pc->db->nevtb, pc->db->capevtb);
    pc->db->evtb[pc->db->nevtb++] = rec;
    return 0;
}

static int item_tlnb(PCtx *pc, size_t off, uint32_t sz) {
    ChList l;
    collect_children(pc->m, off, sz, &l);
    Guid tlg;
    memset(tlg, 0, 16);
    const ChEnt *te = ch_find(&l, "TLNB");
    if (te && te->sz >= 16) memcpy(tlg, pc->m->base + te->off + 8, 16);
    for (int i = 0; i < l.n; i++) {
        const ChEnt *e = &l.ch[i];
        if (!memcmp(e->cid, "TLNB", 4)) {
            Cur c = chunk_cur(pc->m, e->off, e->sz);
            Tl t;
            if (parse_tlnb(&c, &t)) { note_err(pc, &pc->counts->tlnb); continue; }
            note_ok(pc, &pc->counts->tlnb);
            if (!find_tl(pc->db, t.own)) {
                GROW(pc->db->tls, pc->db->ntls, pc->db->captls);
                pc->db->tls[pc->db->ntls++] = t;
            } else {
                free(t.a1); free(t.a2);
                for (int k = 0; k < t.nmarkers; k++) free(t.markers[k].name);
                free(t.markers); free(t.beats);
            }
        } else if (!memcmp(e->cid, "LIST", 4) && !memcmp(e->lt, "TRNS", 4)) {
            ChList trns;
            collect_children(pc->m, e->off, e->sz, &trns);
            for (int j = 0; j < trns.n; j++) {
                const ChEnt *tr = &trns.ch[j];
                if (memcmp(tr->cid, "LIST", 4) || memcmp(tr->lt, "TRAN", 4)) continue;
                ChList tran;
                collect_children(pc->m, tr->off, tr->sz, &tran);
                for (int k = 0; k < tran.n; k++) {
                    const ChEnt *tb = &tran.ch[k];
                    if (!memcmp(tb->cid, "TRNB", 4)) {
                        Cur c = chunk_cur(pc->m, tb->off, tb->sz);
                        TrackEnd track = {0};
                        if (parse_trnb(&c, &track)) { note_err(pc, &pc->counts->trnb); continue; }
                        note_ok(pc, &pc->counts->trnb);
                        GROW(pc->db->tracks, pc->db->ntracks, pc->db->captracks);
                        memcpy(track.tl, tlg, 16);
                        pc->db->tracks[pc->db->ntracks++] = track;
                    } else if (!memcmp(tb->cid, "TRTL", 4)) {
                        if (tb->sz != 0) note_err(pc, &pc->counts->trtl);
                        else note_ok(pc, &pc->counts->trtl);
                    }
                }
            }
        }
    }
    return 0;
}

static int item_pmlb(PCtx *pc, size_t off, uint32_t sz) {
    ChList l;
    collect_children(pc->m, off, sz, &l);
    const ChEnt *e = ch_find(&l, "PMLB");
    Pmlb rec;
    int have = 0;
    if (e) {
        Cur c = chunk_cur(pc->m, e->off, e->sz);
        if (parse_pmlb(&c, &rec)) { note_err(pc, &pc->counts->pmlb); }
        else { note_ok(pc, &pc->counts->pmlb); have = 1; }
    } else note_err(pc, &pc->counts->pmlb);
    const ChEnt *ct = ch_find(&l, "CTRO");
    Guid *ctarr = NULL; int nct = 0, cpct = 0;
    if (ct) {
        Cur c = chunk_cur(pc->m, ct->off, ct->sz);
        if (read_guid_array(&c, &ctarr, &nct, &cpct) || cur_done(&c)) {
            note_err(pc, &pc->counts->ctro); free(ctarr); ctarr = NULL; nct = 0;
        } else note_ok(pc, &pc->counts->ctro);
    } else note_err(pc, &pc->counts->ctro);
    if (have) {
        rec.ctro = ctarr; rec.nctro = nct; rec.capctro = cpct;
        if (!find_pmlb(pc->db, rec.own)) {
            GROW(pc->db->pmlb, pc->db->npmlb, pc->db->cappmlb);
            pc->db->pmlb[pc->db->npmlb++] = rec;
        } else {
            free(rec.insts); free(rec.ctro);
        }
    } else free(ctarr);
    return 0;
}

static int item_prmb(PCtx *pc, size_t off, uint32_t sz) {
    ChList l;
    collect_children(pc->m, off, sz, &l);
    const ChEnt *e = ch_find(&l, "PRMB");
    if (!e) { note_err(pc, &pc->counts->prmb); return 0; }
    Cur c = chunk_cur(pc->m, e->off, e->sz);
    Prmb rec;
    if (parse_prmb(&c, &rec)) { note_err(pc, &pc->counts->prmb); free(rec.name); return 0; }
    note_ok(pc, &pc->counts->prmb);
    if (!find_prmb(pc->db, rec.guid)) {
        GROW(pc->db->prmb, pc->db->nprmb, pc->db->capprmb);
        pc->db->prmb[pc->db->nprmb++] = rec;
    } else free(rec.name);
    return 0;
}

/* WAIT/MUIT/EVIT shared: parse INST, register under instrument guid. */
static void handle_prps(PCtx *pc, const ChList *l, const Guid owner);

static void handle_inst_item(PCtx *pc, const ChList *l, const Guid own, long *count) {
    const ChEnt *e = ch_find(l, "INST");
    if (!e) { note_err(pc, count); return; }
    Cur c = chunk_cur(pc->m, e->off, e->sz);
    InstRec rec;
    rec.track[0] = 0;
    if (parse_inst(&c, &rec)) { note_err(pc, count); return; }
    note_ok(pc, count);
    memcpy(rec.guid, own, 16);
    if (!find_inst(pc->db, own)) {
        GROW(pc->db->inst, pc->db->ninst, pc->db->capinst);
        pc->db->inst[pc->db->ninst++] = rec;
    }
}

static int item_wait(PCtx *pc, size_t off, uint32_t sz) {
    ChList l;
    collect_children(pc->m, off, sz, &l);
    const ChEnt *wb = ch_find(&l, "WAIB");
    Guid zero = {0};
    Guid ig;
    memcpy(ig, zero, 16);
    if (wb && wb->sz >= 32) {
        memcpy(ig, pc->m->base + wb->off + 8, 16);
        WaitWg w;
        memcpy(w.ig, ig, 16);
        memcpy(w.wg, pc->m->base + wb->off + 24, 16);
        w.bank = xstrdup(pc->bank);
        if (!find_waitwg(pc->db, w.ig)) {
            GROW(pc->db->waitwg, pc->db->nwaitwg, pc->db->capwaitwg);
            pc->db->waitwg[pc->db->nwaitwg++] = w;
        } else free(w.bank);
    }
    handle_inst_item(pc, &l, ig, &pc->counts->inst_wait);
    handle_prps(pc, &l, ig);
    return 0;
}

static int item_playlist(PCtx *pc, size_t off, uint32_t sz, int is_spit) {
    ChList l;
    collect_children(pc->m, off, sz, &l);
    const char *headcid = is_spit ? "SPIB" : "MUIB";
    const ChEnt *hb = ch_find(&l, headcid);
    Guid own;
    memset(own, 0, 16);
    if (hb && hb->sz >= 16) memcpy(own, pc->m->base + hb->off + 8, 16);
    if (is_spit) {
        handle_inst_item(pc, &l, own, &pc->counts->inst_spit);
        const ChEnt *sb = ch_find(&l, "SPIB");
        if (sb) {
            Cur c = chunk_cur(pc->m, sb->off, sb->sz);
            SpibRec rec;
            if (parse_spib(&c, &rec)) note_err(pc, &pc->counts->spib);
            else {
                note_ok(pc, &pc->counts->spib);
                if (!find_spib(pc->db, rec.own)) {
                    GROW(pc->db->spib, pc->db->nspib, pc->db->capspib);
                    pc->db->spib[pc->db->nspib++] = rec;
                }
            }
        } else note_err(pc, &pc->counts->spib);
    } else {
        handle_inst_item(pc, &l, own, &pc->counts->inst_muit);
    }
    const ChEnt *pl = ch_find(&l, "PLST");
    if (pl) {
        Cur c = chunk_cur(pc->m, pl->off, pl->sz);
        Playlist p;
        memset(&p, 0, sizeof p);
        memcpy(p.own, own, 16);
        if (parse_plst(&c, &p.items, &p.nitems, &p.capitems)) {
            note_err(pc, &pc->counts->plst);
        } else {
            note_ok(pc, &pc->counts->plst);
            p.bank = xstrdup(pc->bank);
            if (!find_playlist(pc->db, own)) {
                GROW(pc->db->playlists, pc->db->nplaylists, pc->db->capplaylists);
                pc->db->playlists[pc->db->nplaylists++] = p;
            } else { free(p.items); free(p.bank); }
        }
    }
    handle_prps(pc, &l, own);
    return 0;
}
static int item_muit(PCtx *pc, size_t off, uint32_t sz) { return item_playlist(pc, off, sz, 0); }
static int item_spit(PCtx *pc, size_t off, uint32_t sz) { return item_playlist(pc, off, sz, 1); }

static int item_evit(PCtx *pc, size_t off, uint32_t sz) {
    ChList l;
    collect_children(pc->m, off, sz, &l);
    const ChEnt *eb = ch_find(&l, "EVIB");
    Guid own;
    memset(own, 0, 16);
    if (eb) {
        Cur c = chunk_cur(pc->m, eb->off, eb->sz);
        EvitRec rec;
        if (parse_evib(&c, &rec)) note_err(pc, &pc->counts->evib);
        else {
            note_ok(pc, &pc->counts->evib);
            memcpy(own, rec.own, 16);
            if (!find_evit(pc->db, rec.own)) {
                GROW(pc->db->evit, pc->db->nevit, pc->db->capevit);
                pc->db->evit[pc->db->nevit++] = rec;
            } else free(rec.params);
        }
    } else note_err(pc, &pc->counts->evib);
    handle_inst_item(pc, &l, own, &pc->counts->inst_evis);
    handle_prps(pc, &l, own);
    return 0;
}

/* LIST PRPS inside an item -> PROP bodies, stored with the item's
 * head GUID as owner (pass 7 attachment; owner may be all-zero when
 * the head chunk is missing, matching the raw-byte fallback). */
static void handle_prps(PCtx *pc, const ChList *l, const Guid owner) {
    for (int i = 0; i < l->n; i++) {
        const ChEnt *e = &l->ch[i];
        if (memcmp(e->cid, "LIST", 4) || memcmp(e->lt, "PRPS", 4)) continue;
        ChList sub;
        collect_children(pc->m, e->off, e->sz, &sub);
        for (int j = 0; j < sub.n; j++) {
            if (memcmp(sub.ch[j].cid, "PROP", 4)) continue;
            Cur c = chunk_cur(pc->m, sub.ch[j].off, sub.ch[j].sz);
            PropRec rec;
            if (parse_prop(&c, &rec)) {
                note_err(pc, &pc->counts->prop);
                free(rec.ctrl); free(rec.modb);
            } else {
                note_ok(pc, &pc->counts->prop);
                memcpy(rec.owner, owner, 16);
                GROW(pc->db->prop, pc->db->nprop, pc->db->capprop);
                pc->db->prop[pc->db->nprop++] = rec;
            }
        }
    }
}

static int item_bus_common(PCtx *pc, size_t off, uint32_t sz, const char *sbcid, int kind) {
    ChList l;
    collect_children(pc->m, off, sz, &l);
    const ChEnt *sb = ch_find(&l, sbcid);
    const ChEnt *bus = ch_find(&l, "BUS ");
    SbRec srec;
    memset(&srec, 0, sizeof srec);
    srec.kind = kind;
    int have_sb = 0;
    if (sb) {
        Cur c = chunk_cur(pc->m, sb->off, sb->sz);
        if (parse_sb_body(&c, &srec)) note_err(pc, &pc->counts->sb);
        else { note_ok(pc, &pc->counts->sb); have_sb = 1; }
    } else note_err(pc, &pc->counts->sb);
    if (bus) {
        Cur c = chunk_cur(pc->m, bus->off, bus->sz);
        BusRec brec;
        if (parse_bus_body(&c, &brec)) {
            note_err(pc, &pc->counts->bus);
            free(brec.a1); free(brec.a2); free(brec.a3);
        } else {
            note_ok(pc, &pc->counts->bus);
            if (have_sb && !find_bus(pc->db, srec.own)) {
                memcpy(brec.own, srec.own, 16);
                GROW(pc->db->bus, pc->db->nbus, pc->db->capbus);
                pc->db->bus[pc->db->nbus++] = brec;
            } else { free(brec.a1); free(brec.a2); free(brec.a3); }
        }
    } else note_err(pc, &pc->counts->bus);
    if (have_sb && !find_sb(pc->db, srec.own)) {
        srec.kind = kind; /* parse_sb_body memsets; restore kind */
        GROW(pc->db->sbs, pc->db->nsbs, pc->db->capsbs);
        pc->db->sbs[pc->db->nsbs++] = srec;
    }
    {
        Guid owner;
        memset(owner, 0, 16);
        if (sb && sb->sz >= 16) memcpy(owner, pc->m->base + sb->off + 8, 16);
        handle_prps(pc, &l, owner);
    }
    return 0;
}
static int item_gbus(PCtx *pc, size_t o, uint32_t s) { return item_bus_common(pc, o, s, "GBSB", SB_GB); }
static int item_mbus(PCtx *pc, size_t o, uint32_t s) { return item_bus_common(pc, o, s, "MBSB", SB_MB); }
static int item_rbus(PCtx *pc, size_t o, uint32_t s) { return item_bus_common(pc, o, s, "RBSB", SB_RB); }
static int item_ibus(PCtx *pc, size_t o, uint32_t s) { return item_bus_common(pc, o, s, "IBSB", SB_IB); }

static int item_beff(PCtx *pc, size_t off, uint32_t sz) {
    ChList l;
    collect_children(pc->m, off, sz, &l);
    const ChEnt *bb = ch_find(&l, "BEFB");
    Guid own;
    memset(own, 0, 16);
    uint32_t type = 0;
    uint8_t bypass = 0;
    int have = 0;
    if (bb) {
        Cur c = chunk_cur(pc->m, bb->off, bb->sz);
        if (parse_befb(&c, own, &type, &bypass)) note_err(pc, &pc->counts->befb);
        else { note_ok(pc, &pc->counts->befb); have = 1; }
    } else note_err(pc, &pc->counts->befb);
    const ChEnt *pm = ch_find(&l, "PMEF");
    double *vals = NULL; int nv = 0, capv = 0;
    if (pm) {
        Cur c = chunk_cur(pc->m, pm->off, pm->sz);
        if (parse_pmef(&c, &vals, &nv, &capv)) { note_err(pc, &pc->counts->pmef); free(vals); vals = NULL; }
        else note_ok(pc, &pc->counts->pmef);
    }
    if (have && !find_befb(pc->db, own)) {
        BefbRec r;
        memcpy(r.own, own, 16);
        r.type = type;
        r.bypass = bypass;
        r.vals = vals; r.nvals = nv; r.capvals = capv;
        GROW(pc->db->befb, pc->db->nbefb, pc->db->capbefb);
        pc->db->befb[pc->db->nbefb++] = r;
    } else free(vals);
    return 0;
}

static int item_modu(PCtx *pc, size_t off, uint32_t sz) {
    ChList l;
    collect_children(pc->m, off, sz, &l);
    const ChEnt *mb = ch_find(&l, "MODB");
    if (!mb) { note_err(pc, &pc->counts->modb); return 0; }
    Cur c = chunk_cur(pc->m, mb->off, mb->sz);
    ModbRec rec;
    if (parse_modb(&c, &rec)) { note_err(pc, &pc->counts->modb); return 0; }
    note_ok(pc, &pc->counts->modb);
    GROW(pc->db->modb, pc->db->nmodb, pc->db->capmodb);
    pc->db->modb[pc->db->nmodb++] = rec;
    return 0;
}

static int item_seff(PCtx *pc, size_t off, uint32_t sz) {
    ChList l;
    collect_children(pc->m, off, sz, &l);
    const ChEnt *e = ch_find(&l, "SEFB");
    Guid owner;
    memset(owner, 0, 16);
    if (e) {
        Cur c = chunk_cur(pc->m, e->off, e->sz);
        SefbRec rec;
        if (parse_sefb(&c, &rec)) note_err(pc, &pc->counts->sefb);
        else {
            note_ok(pc, &pc->counts->sefb);
            memcpy(owner, rec.guid, 16);
            GROW(pc->db->sefb, pc->db->nsefb, pc->db->capsefb);
            pc->db->sefb[pc->db->nsefb++] = rec;
        }
        if (!owner[0] && !owner[1] && e->sz >= 16)
            memcpy(owner, pc->m->base + e->off + 8, 16);
    } else note_err(pc, &pc->counts->sefb);
    handle_prps(pc, &l, owner);
    return 0;
}
static int item_snap(PCtx *pc, size_t off, uint32_t sz) {
    ChList l;
    collect_children(pc->m, off, sz, &l);
    const ChEnt *e = ch_find(&l, "SNAB");
    Guid owner;
    memset(owner, 0, 16);
    if (e) {
        Cur c = chunk_cur(pc->m, e->off, e->sz);
        SnabRec rec;
        if (parse_snab(&c, &rec)) { note_err(pc, &pc->counts->snab); free(rec.ents); }
        else {
            note_ok(pc, &pc->counts->snab);
            memcpy(owner, rec.guid, 16);
            GROW(pc->db->snab, pc->db->nsnab, pc->db->capsnab);
            pc->db->snab[pc->db->nsnab++] = rec;
        }
        if (!owner[0] && !owner[1] && e->sz >= 16)
            memcpy(owner, pc->m->base + e->off + 8, 16);
    } else note_err(pc, &pc->counts->snab);
    handle_prps(pc, &l, owner);
    return 0;
}

static int item_ctrl_bare(PCtx *pc, size_t off, uint32_t sz) {
    Cur c = chunk_cur(pc->m, off, sz);
    CtrlRec rec;
    if (parse_ctrl(&c, &rec)) { note_err(pc, &pc->counts->ctrl); return 0; }
    note_ok(pc, &pc->counts->ctrl);
    GROW(pc->db->ctrl, pc->db->nctrl, pc->db->capctrl);
    pc->db->ctrl[pc->db->nctrl++] = rec;
    return 0;
}
static int item_curv_bare(PCtx *pc, size_t off, uint32_t sz) {
    Cur c = chunk_cur(pc->m, off, sz);
    CurvRec rec;
    if (parse_curv(&c, &rec)) { note_err(pc, &pc->counts->curv); free(rec.knots); return 0; }
    note_ok(pc, &pc->counts->curv);
    GROW(pc->db->curv, pc->db->ncurv, pc->db->capcurv);
    pc->db->curv[pc->db->ncurv++] = rec;
    return 0;
}
static int item_scef_bare(PCtx *pc, size_t off, uint32_t sz) {
    Cur c = chunk_cur(pc->m, off, sz);
    if (parse_scef(&c)) note_err(pc, &pc->counts->scef);
    else note_ok(pc, &pc->counts->scef);
    return 0;
}
static int item_map_bare(PCtx *pc, size_t off, uint32_t sz) {
    Cur c = chunk_cur(pc->m, off, sz);
    MapRec rec;
    if (parse_map(&c, &rec)) { note_err(pc, &pc->counts->map); free(rec.knots); return 0; }
    note_ok(pc, &pc->counts->map);
    GROW(pc->db->map, pc->db->nmap, pc->db->capmap);
    pc->db->map[pc->db->nmap++] = rec;
    return 0;
}

/* WAV items are bare 'WAV ' chunks directly in LISTWAVS. */
typedef struct {
    PCtx *pc;
    uint32_t *seen_idx;
    int *seen_cnt, nseen, capseen;
} WavCtx;
static int wav_cb(void *ctxv, const Map *m, size_t off, const char cid[4], uint32_t sz, const char lt[4]) {
    (void)lt;
    WavCtx *w = ctxv;
    if (memcmp(cid, "WAV ", 4)) return 0;
    if (sz < 24) return 0;
    const uint8_t *body = m->base + off + 8;
    Guid wg;
    memcpy(wg, body, 16);
    uint32_t idx = rd32(body + 20) >> 16;
    int at = -1;
    for (int i = 0; i < w->nseen; i++)
        if (w->seen_idx[i] == idx) { at = i; break; }
    if (at < 0) {
        if (w->nseen >= w->capseen) {
            w->capseen = w->capseen ? w->capseen * 2 : 16;
            w->seen_idx = realloc(w->seen_idx, sizeof(uint32_t) * w->capseen);
            w->seen_cnt = realloc(w->seen_cnt, sizeof(int) * w->capseen);
        }
        at = w->nseen++;
        w->seen_idx[at] = idx;
        w->seen_cnt[at] = 0;
    }
    int occ = w->seen_cnt[at]++;
    if (!find_wavloc(w->pc->db, wg)) {
        WavLoc loc;
        memcpy(loc.wg, wg, 16);
        loc.bank = xstrdup(w->pc->bank);
        loc.fsb = occ;
        loc.sample = (int)idx;
        GROW(w->pc->db->wavloc, w->pc->db->nwavloc, w->pc->db->capwavloc);
        w->pc->db->wavloc[w->pc->db->nwavloc++] = loc;
    }
    return 0;
}

static int load_bank_file(NfBankDb *db, const char *path, const char *basename,
                          NfParseCounts *counts) {
    int fd = open(path, O_RDONLY);
    if (fd < 0) return -1;
    struct stat st;
    if (fstat(fd, &st) || st.st_size < 12) { close(fd); return -1; }
    uint8_t *base = mmap(NULL, (size_t)st.st_size, PROT_READ, MAP_PRIVATE, fd, 0);
    if (base == MAP_FAILED) { close(fd); return -1; }
    Map m = {base, (size_t)st.st_size};
    Fev f;
    int rc = fev_parse(&m, &f);
    if (!rc) {
        PCtx pc = {db, &m, basename, counts};
        walk_section(&pc, &f, "LISTEVTS", "EVNT", NULL, item_evtb);
        walk_section(&pc, &f, "LISTTLNS", "TMLN", NULL, item_tlnb);
        walk_section(&pc, &f, "LISTPMLS", "PMLO", NULL, item_pmlb);
        walk_section(&pc, &f, "LISTPRMS", "PARM", NULL, item_prmb);
        walk_section(&pc, &f, "LISTWAIS", "WAIT", NULL, item_wait);
        walk_section(&pc, &f, "LISTMUIS", "MUIT", NULL, item_muit);
        walk_section(&pc, &f, "LISTEVIS", "EVIT", NULL, item_evit);
        walk_section(&pc, &f, "LISTSPIS", "SPIT", NULL, item_spit);
        walk_section(&pc, &f, "LISTGBSS", "GBUS", NULL, item_gbus);
        walk_section(&pc, &f, "LISTMBSS", "MBUS", NULL, item_mbus);
        walk_section(&pc, &f, "LISTRBSS", "RBUS", NULL, item_rbus);
        walk_section(&pc, &f, "LISTIBSS", "IBUS", NULL, item_ibus);
        walk_section(&pc, &f, "LISTBEFX", "BEFF", NULL, item_beff);
        walk_section(&pc, &f, "LISTMODS", "MODU", NULL, item_modu);
        walk_section(&pc, &f, "LISTCTRS", NULL, "CTRL", item_ctrl_bare);
        walk_section(&pc, &f, "LISTCRVS", NULL, "CURV", item_curv_bare);
        walk_section(&pc, &f, "LISTSEFX", "SEFF", NULL, item_seff);
        walk_section(&pc, &f, "LISTSNAS", "SNAP", NULL, item_snap);
        walk_section(&pc, &f, "LISTSCFX", NULL, "SCEF", item_scef_bare);
        walk_section(&pc, &f, "LISTMPGS", NULL, "MAP ", item_map_bare);
        {   /* WAV counting needs a per-bank seen map, in file order */
            Section *s = fev_section(&f, "LISTWAVS");
            if (s) {
                WavCtx w;
                memset(&w, 0, sizeof w);
                w.pc = &pc;
                walk_range(&m, s->off + 12, s->off + 8 + s->sz, wav_cb, &w);
                free(w.seen_idx);
                free(w.seen_cnt);
            }
        }
    }
    free(f.secs);
    munmap(base, (size_t)st.st_size);
    close(fd);
    return rc;
}

/* ------------------------------------------------------------------ */
/* STDT strings bank (port of events.parse_strings_bank)               */
/* ------------------------------------------------------------------ */

static int stdt_simple_array(Cur *c, const uint8_t **data, int *n, int *es) {
    uint32_t w = cur_varint(c);
    *n = (int)(w >> 1);
    *es = 0;
    *data = c->p;
    if (*n <= 0) return c->err ? -1 : 0;
    *es = cur_u16(c);
    *data = c->p;
    if (c->err || (size_t)(c->end - c->p) < (size_t)(*n) * (size_t)(*es)) return -1;
    c->p += (size_t)(*n) * (size_t)(*es);
    return 0;
}

static int parse_stdt_body(const uint8_t *body, size_t len, NfBankDb *db) {
    Cur c = {body, body + len, 0};
    if (len < 4) return -1;
    c.p += 4;
    const uint8_t *nodes_raw; int nnodes, nes;
    if (stdt_simple_array(&c, &nodes_raw, &nnodes, &nes)) return -1;
    uint32_t *nso = malloc(sizeof(uint32_t) * (nnodes ? nnodes : 1));
    uint32_t *ncg = malloc(sizeof(uint32_t) * (nnodes ? nnodes : 1));
    uint8_t *ncc = malloc(nnodes ? nnodes : 1);
    for (int i = 0; i < nnodes; i++) {
        const uint8_t *r = nodes_raw + (size_t)i * nes;
        uint32_t v1 = rd32(r), v2 = rd32(r + 4);
        nso[i] = v1 & 0xffffffu;
        ncg[i] = v2 & 0xffffffu;
        ncc[i] = (uint8_t)((v2 >> 24) & 0xff);
    }
    const uint8_t *guids_raw; int nguids, ges;
    if (stdt_simple_array(&c, &guids_raw, &nguids, &ges)) { free(nso); free(ncg); free(ncc); return -1; }
    uint32_t sl = cur_varint(&c);
    const uint8_t *pool = c.p;
    if ((size_t)(c.end - c.p) < sl) { free(nso); free(ncg); free(ncc); return -1; }
    c.p += sl;
    uint16_t mc = cur_u16(&c);
    if ((size_t)(c.end - c.p) < 2 + (size_t)mc * 3) { free(nso); free(ncg); free(ncc); return -1; }
    c.p += (size_t)mc * 3; /* mc field itself already consumed by cur_u16 */
    uint16_t pc = cur_u16(&c);
    if ((size_t)(c.end - c.p) < (size_t)pc * 3) { free(nso); free(ncg); free(ncc); return -1; }
    int32_t *parents = malloc(sizeof(int32_t) * (pc ? pc : 1));
    for (int i = 0; i < pc; i++) {
        uint32_t v = c.p[0] | (c.p[1] << 8) | ((uint32_t)c.p[2] << 16);
        c.p += 3;
        parents[i] = v == 0xffffffu ? -1 : (int32_t)v;
    }
    for (int idx = 0; idx < nnodes; idx++) {
        if (ncc[idx] != 0 || idx == 0) continue;
        const char *segs[64];
        unsigned seglens[64];
        int nseg = 0;
        int32_t cur = idx;
        int guard = 0;
        while (cur != -1 && guard++ < 10000) {
            if (cur >= pc && cur != idx) break;
            if (cur < 0 || cur >= nnodes) break;
            uint32_t soff = nso[cur];
            if (soff != 0xffffffu && soff < sl && nseg < 64) {
                unsigned maxl = sl - soff;
                unsigned l = 0;
                while (l < maxl && pool[soff + l]) l++;
                segs[nseg] = (const char *)pool + soff;
                seglens[nseg] = l;
                nseg++;
            }
            if (cur >= pc) break;
            cur = parents[cur];
        }
        unsigned cg = ncg[idx];
        if (cg >= (unsigned)nguids) continue;
        const uint8_t *graw = guids_raw + (size_t)cg * ges;
        if (ges < 16) continue;
        size_t total = 0;
        for (int i = 0; i < nseg; i++) total += seglens[i];
        char *path = malloc(total + 1);
        char *w = path;
        for (int i = nseg - 1; i >= 0; i--) { memcpy(w, segs[i], seglens[i]); w += seglens[i]; }
        *w = 0;
        Guid g;
        memcpy(g, graw, 16);
        StrEnt *ex = find_str(db, g);
        if (ex) { free(ex->path); ex->path = path; }
        else {
            GROW(db->strings, db->nstrings, db->capstrings);
            StrEnt *s = &db->strings[db->nstrings++];
            memcpy(s->guid, g, 16);
            s->path = path;
        }
    }
    free(nso); free(ncg); free(ncc); free(parents);
    return 0;
}

static int load_strings_bank(NfBankDb *db, const char *path) {
    int fd = open(path, O_RDONLY);
    if (fd < 0) return -1;
    struct stat st;
    if (fstat(fd, &st) || st.st_size < 12) { close(fd); return -1; }
    uint8_t *base = mmap(NULL, (size_t)st.st_size, PROT_READ, MAP_PRIVATE, fd, 0);
    if (base == MAP_FAILED) { close(fd); return -1; }
    Map m = {base, (size_t)st.st_size};
    Fev f;
    int rc = fev_parse(&m, &f);
    if (!rc) {
        Section *s = fev_section(&f, "STDT");
        if (!s) rc = -1;
        else rc = parse_stdt_body(m.base + s->off + 8, s->sz, db);
    }
    free(f.secs);
    munmap(base, (size_t)st.st_size);
    close(fd);
    return rc;
}

/* ------------------------------------------------------------------ */
/* public load/free                                                    */
/* ------------------------------------------------------------------ */

static int cmp_str(const void *a, const void *b) {
    return strcmp(*(char *const *)a, *(char *const *)b);
}

NfBankDb *nf_banks_load(const char *dir, NfParseCounts *counts,
                        char *err, size_t errcap) {
    if (counts) memset(counts, 0, sizeof *counts);
    DIR *d = opendir(dir);
    if (!d) { errf(err, errcap, "cannot open bank dir"); return NULL; }
    char **names = NULL;
    int nnames = 0, capnames = 0;
    struct dirent *de;
    while ((de = readdir(d))) {
        size_t l = strlen(de->d_name);
        if (l > 5 && !strcmp(de->d_name + l - 5, ".bank")) {
            GROW(names, nnames, capnames);
            names[nnames++] = xstrdup(de->d_name);
        }
    }
    closedir(d);
    if (!nnames) {
        errf(err, errcap, "no .bank files in dir");
        free(names);
        return NULL;
    }
    qsort(names, nnames, sizeof *names, cmp_str);
    NfBankDb *db = calloc(1, sizeof *db);
    char pathbuf[4096];
    /* strings first (STDT lives in Master Bank.strings.bank) */
    for (int i = 0; i < nnames; i++) {
        if (!strcmp(names[i], "Master Bank.strings.bank")) {
            snprintf(pathbuf, sizeof pathbuf, "%s/%s", dir, names[i]);
            load_strings_bank(db, pathbuf);
            break;
        }
    }
    int loaded = 0;
    for (int i = 0; i < nnames; i++) {
        snprintf(pathbuf, sizeof pathbuf, "%s/%s", dir, names[i]);
        if (load_bank_file(db, pathbuf, names[i], counts) == 0) loaded++;
        else if (counts) counts->errors++;
        free(names[i]);
    }
    free(names);
    if (!loaded) {
        errf(err, errcap, "no bank parsed as FEV");
        nf_banks_free(db);
        return NULL;
    }
    /* parameter-ID verification: spooky(sheet param GUID) == EVTB pair */
    for (int i = 0; i < db->nevtb; i++) {
        Evtb *e = &db->evtb[i];
        int npairs = e->npairs / 2;
        int n = e->nsheets < npairs ? e->nsheets : npairs;
        for (int k = 0; k < n; k++) {
            Pmlb *pm = find_pmlb(db, e->sheets[k]);
            if (!pm) continue;
            unsigned int i1, i2;
            nf_guid_to_param_id(pm->param, &i1, &i2);
            db->paramid_checked++;
            if (i1 == e->pairs[2 * k] && i2 == e->pairs[2 * k + 1]) db->paramid_ok++;
        }
    }
    return db;
}

void nf_banks_free(NfBankDb *db) {
    if (!db) return;
    for (int i = 0; i < db->nstrings; i++) free(db->strings[i].path);
    free(db->strings);
    for (int i = 0; i < db->nevtb; i++) {
        Evtb *e = &db->evtb[i];
        free(e->sheets); free(e->bus_guids); free(e->pairs);
        for (int k = 0; k < e->nupf; k++) free(e->upf[k].name);
        for (int k = 0; k < e->nups; k++) free(e->ups[k].name), free(e->ups[k].val);
        free(e->upf); free(e->ups); free(e->bank);
    }
    free(db->evtb);
    for (int i = 0; i < db->ntls; i++) {
        free(db->tls[i].a1); free(db->tls[i].a2); free(db->tls[i].beats);
        for (int k = 0; k < db->tls[i].nmarkers; k++) free(db->tls[i].markers[k].name);
        free(db->tls[i].markers);
    }
    free(db->tls);
    free(db->tracks);
    for (int i = 0; i < db->npmlb; i++) free(db->pmlb[i].insts), free(db->pmlb[i].ctro);
    free(db->pmlb);
    for (int i = 0; i < db->nprmb; i++) free(db->prmb[i].name);
    free(db->prmb);
    free(db->inst);
    for (int i = 0; i < db->nevit; i++) free(db->evit[i].params);
    free(db->evit);
    for (int i = 0; i < db->nwaitwg; i++) free(db->waitwg[i].bank);
    free(db->waitwg);
    for (int i = 0; i < db->nplaylists; i++) free(db->playlists[i].items), free(db->playlists[i].bank);
    free(db->playlists);
    for (int i = 0; i < db->nwavloc; i++) free(db->wavloc[i].bank);
    free(db->wavloc);
    for (int i = 0; i < db->nbus; i++) free(db->bus[i].a1), free(db->bus[i].a2), free(db->bus[i].a3);
    free(db->bus);
    free(db->sbs);
    for (int i = 0; i < db->nbefb; i++) free(db->befb[i].vals);
    free(db->befb);
    free(db->ctrl);
    for (int i = 0; i < db->ncurv; i++) free(db->curv[i].knots);
    free(db->curv);
    free(db->modb);
    for (int i = 0; i < db->nprop; i++) free(db->prop[i].ctrl), free(db->prop[i].modb);
    free(db->prop);
    free(db->sefb);
    for (int i = 0; i < db->nsnab; i++) free(db->snab[i].ents);
    free(db->snab);
    for (int i = 0; i < db->nmap; i++) free(db->map[i].knots);
    free(db->map);
    free(db->spib);
    free(db);
}

/* ------------------------------------------------------------------ */
/* TSV emission (gen_native_table.py mirror)                           */
/* ------------------------------------------------------------------ */

typedef struct { Guid pg; float lo, hi; } Cond;
typedef struct { Guid pg; float v; } Seed;

static void fmt_f(char *buf, size_t cap, double v) { snprintf(buf, cap, "%.9g", v); }

/* Flattening an EVIB removes its event boundary, but the nested mix
 * still passes through the enclosing instrument's group bus. */
typedef struct ParentRoute {
    const unsigned char *instrument;
    const struct ParentRoute *outer;
} ParentRoute;

typedef struct {
    NfBankDb *db;
    FILE *out;
    NfTableStats *stats;
    int next_group;
    int scat_idx; /* pass 11: per-event scatterer counter */
    int sheet_layer_box; /* pass 13: per-event sheet layer counter */
    Guid mbus; /* pass 17: current event MBUS guid (CLIPBUS chain end) */
    const ParentRoute *route;
    const Evtb *top;
} EmitCtx;

static void guid_hex(const Guid g, char hex[33]) {
    static const char *h = "0123456789abcdef";
    for (int i = 0; i < 16; i++) hex[2 * i] = h[g[i] >> 4], hex[2 * i + 1] = h[g[i] & 15];
    hex[32] = 0;
}

static float clip_gain_cand_of(NfBankDb *db, const Guid wig) {
    InstRec *wr = find_inst(db, wig);
    return wr ? wr->f80 : 0.0f;
}
static float clip_gain_db_of(NfBankDb *db, const Guid ig, const Guid wig) {
    /* Pass 21: clip instrument f80 + candidate f80 sum (MUIT
     * playlist instruments carry their own gain, e.g. -28.5 dB). */
    InstRec *ir = find_inst(db, ig);
    float g = ir ? ir->f80 : 0.0f;
    if (memcmp(ig, wig, 16)) {
        InstRec *wr = find_inst(db, wig);
        if (wr) g += wr->f80;
    }
    return g;
}

/* resolve: 0 none, 1 sample, 2 nested */
static int resolve_clip(NfBankDb *db, const Guid ig, char **bank, int *fsb, int *sample,
                        Guid target, const EvitRec **evit_out, int depth) {
    WaitWg *w = find_waitwg(db, ig);
    if (w) {
        WavLoc *loc = find_wavloc(db, w->wg);
        if (!loc) return 0;
        *bank = loc->bank, *fsb = loc->fsb, *sample = loc->sample;
        return 1;
    }
    Playlist *pl = find_playlist(db, ig);
    if (pl) {
        if (!pl->nitems || depth > 8) return 0;
        int best = 0;
        for (int i = 1; i < pl->nitems; i++)
            if (pl->items[i].w > pl->items[best].w) best = i;
        return resolve_clip(db, pl->items[best].ig, bank, fsb, sample, target, evit_out, depth + 1);
    }
    EvitRec *ev = find_evit(db, ig);
    if (ev) {
        memcpy(target, ev->target, 16);
        *evit_out = ev;
        return 2;
    }
    return 0;
}

static InstCond *inst_cond_of(NfBankDb *db, const Guid ig) {
    InstRec *r = find_inst(db, ig);
    return (r && r->cond.has) ? &r->cond : NULL;
}

typedef struct { char *bank; int fsb, sample; float w; Guid wig; } Cand;

/* Collect playlist candidates (gen_native_table.ClipResolver.resolve_all). */
static int collect_rec(NfBankDb *db, const Guid ig, int depth, float wmul,
                       Cand **arr, int *n, int *cap, int *from_pl,
                       Guid target, const EvitRec **ev_out) {
    WaitWg *w = find_waitwg(db, ig);
    if (w) {
        WavLoc *loc = find_wavloc(db, w->wg);
        if (!loc) return 0;
        GROW(*arr, *n, *cap);
        (*arr)[*n].bank = loc->bank, (*arr)[*n].fsb = loc->fsb,
        (*arr)[*n].sample = loc->sample, (*arr)[*n].w = wmul;
        memcpy((*arr)[*n].wig, ig, 16);
        (*n)++;
        return 1;
    }
    Playlist *pl = find_playlist(db, ig);
    if (pl) {
        if (depth > 8) return 0;
        *from_pl = 1;
        for (int i = 0; i < pl->nitems; i++) {
            int r = collect_rec(db, pl->items[i].ig, depth + 1, wmul * pl->items[i].w,
                                arr, n, cap, from_pl, target, ev_out);
            if (r == 2) {
                /* nested item: fall back to pass-5 single resolution */
                *n = 0;
                *from_pl = 0;
                char *b = NULL; int f = 0, s = 0;
                Guid t2; memset(t2, 0, 16);
                const EvitRec *ev2 = NULL;
                int rr = resolve_clip(db, ig, &b, &f, &s, t2, &ev2, 0);
                if (rr == 1) {
                    GROW(*arr, *n, *cap);
                    (*arr)[*n].bank = b, (*arr)[*n].fsb = f, (*arr)[*n].sample = s, (*arr)[*n].w = 1.0f;
                    (*n)++;
                    return 1;
                }
                if (rr == 2) { memcpy(target, t2, 16), *ev_out = ev2; return 2; }
                return 0;
            }
        }
        return *n > 0 ? 1 : 0;
    }
    EvitRec *ev = find_evit(db, ig);
    if (ev) {
        memcpy(target, ev->target, 16);
        *ev_out = ev;
        return 2;
    }
    return 0;
}

/* Shared condition evaluation (pass 11): formats up to two runtime
 * cond strings from the cond list, honouring seeded EVIB values
 * statically. Returns 1 when a seeded value fails (clip dropped). */
static int eval_conds(const Cond *all, int nall, const Seed *seeded, int nseeded,
                      char condstr[2][160], int *nconds_out, int nouter) {
    /* Pass 30: seeded EVIB values belong to the nested scope; ancestor
     * conds (i < nouter) were formed above this nesting level and must
     * format as runtime conds, never seeded-dropped (explosion sheet2
     * seeds size=0 into its target and was dropping its sub-layers). */
    int nconds = 0;
    for (int i = 0; i < nall; i++) {
        float sv = 0;
        int seeded_hit = 0;
        if (i >= nouter)
            for (int k = 0; k < nseeded; k++)
                if (!memcmp(seeded[k].pg, all[i].pg, 16)) { sv = seeded[k].v, seeded_hit = 1; break; }
        if (seeded_hit) {
            if (sv < all[i].lo || sv > all[i].hi) return 1;
            continue;
        }
        unsigned int i1, i2;
        nf_guid_to_param_id(all[i].pg, &i1, &i2);
        char lob[64], hib[64];
        fmt_f(lob, sizeof lob, all[i].lo);
        fmt_f(hib, sizeof hib, all[i].hi);
        if (nconds < 2) snprintf(condstr[nconds], sizeof condstr[0], "%08x,%08x,%s,%s", i1, i2, lob, hib);
        nconds++;
    }
    *nconds_out = nconds;
    return 0;
}

static int tl_has_track(NfBankDb *db, const Guid tl) {
    for (int i = 0; i < db->ntracks; i++)
        if (!memcmp(db->tracks[i].tl, tl, 16)) return 1;
    return 0;
}

static void emit_sheet_walk(EmitCtx *ec, const char *top_path, Evtb *e,
                            const Seed *seeded, int nseeded,
                            const Cond *outer, int nouter,
                            Guid *seen, int nseen, int *layer_box);
/* Pass 17: GBUS-chain key0 busctrl GUIDs for a clip voice: INST
 * nested_guid -> GBUS (collect key0 ctrls) -> parent GBUS ... until
 * the event MBUS (whose ctrls stay event-global in the runtime). */
static int clip_chain_ctrls(NfBankDb *db, const Guid ig, const Guid mbus, Guid *out, int maxout) {
    InstRec *ir = find_inst(db, ig);
    if (!ir) return 0;
    int mzero = 1;
    for (int k = 0; k < 16; k++) mzero &= !mbus[k];
    if (mzero) return 0;
    Guid cur;
    memcpy(cur, ir->nested, 16);
    Guid seen[8];
    int nseen = 0, n = 0;
    for (int depth = 0; depth < 8; depth++) {
        int zero = 1, dup = 0;
        for (int k = 0; k < 16; k++) zero &= !cur[k];
        if (zero) break;
        for (int k = 0; k < nseen; k++)
            if (!memcmp(seen[k], cur, 16)) dup = 1;
        if (dup) break;
        memcpy(seen[nseen++], cur, 16);
        for (int pi = 0; pi < db->nprop; pi++) {
            PropRec *p = &db->prop[pi];
            if (memcmp(p->owner, cur, 16) || p->key != 0) continue;
            for (int ci = 0; ci < p->nctrl && n < maxout; ci++) {
                int d2 = 0;
                for (int k = 0; k < n; k++)
                    if (!memcmp(out[k], p->ctrl[ci], 16)) d2 = 1;
                if (!d2) memcpy(out[n++], p->ctrl[ci], 16);
            }
        }
        SbRec *sb = find_sb(db, cur);
        if (!sb) break;
        if (!memcmp(sb->nested, mbus, 16)) break;
        memcpy(cur, sb->nested, 16);
    }
    return n;
}

/* Studio's channel-group volume follows key 0 instead of pair_a when
 * automated. Exclude only that fader, not the whole nested bus chain. */
static int automated_volume(NfBankDb *db, const Guid owner, const Evtb *top) {
    for (int i = 0; i < db->nprop; i++) {
        PropRec *p = &db->prop[i];
        if (p->key || !p->nctrl || memcmp(p->owner, owner, 16)) continue;
        /* A controller without any parameter-sheet input runs on the
         * timeline. Only unbound parameter inputs need static fallback. */
        if (!top) return 1;
        for (int ci = 0; ci < p->nctrl; ci++) {
            int on_sheet = 0;
            for (int j = 0; j < db->npmlb && !on_sheet; j++) {
                Pmlb *pm = &db->pmlb[j];
                for (int k = 0; k < pm->nctro; k++)
                    if (!memcmp(pm->ctro[k], p->ctrl[ci], 16)) { on_sheet = 1; break; }
            }
            if (!on_sheet) return 1;
        }
        for (int j = 0; j < top->nsheets; j++) {
            Pmlb *pm = find_pmlb(db, top->sheets[j]);
            if (!pm) continue;
            for (int k = 0; k < pm->nctro; k++)
                for (int ci = 0; ci < p->nctrl; ci++)
                    if (!memcmp(pm->ctro[k], p->ctrl[ci], 16)) return 1;
        }
    }
    return 0;
}

/* Pass 20: summed GBUS pair_a (dB) over the same chain walk as
 * clip_chain_ctrls (MBUS pair rides EVENT busgain, excluded). */
static float clip_chain_pair_db(EmitCtx *ec, const Guid ig) {
    NfBankDb *db = ec->db;
    const unsigned char *mbus = ec->mbus;
    InstRec *ir = find_inst(db, ig);
    if (!ir) return 0.0f;
    int mzero = 1;
    for (int k = 0; k < 16; k++) mzero &= !mbus[k];
    if (mzero) return 0.0f;
    Guid cur;
    memcpy(cur, ir->nested, 16);
    Guid seen[8];
    int nseen = 0;
    float total = 0.0f;
    for (int depth = 0; depth < 8; depth++) {
        int zero = 1, dup = 0;
        for (int k = 0; k < 16; k++) zero &= !cur[k];
        if (zero) break;
        for (int k = 0; k < nseen; k++)
            if (!memcmp(seen[k], cur, 16)) dup = 1;
        if (dup) break;
        memcpy(seen[nseen++], cur, 16);
        SbRec *sb = find_sb(db, cur);
        if (!sb) break;
        for (int j = 0; j < db->nbus; j++)
            if (!memcmp(db->bus[j].own, cur, 16)) {
                if (!automated_volume(db, cur, ec->top)) total += db->bus[j].pair_a;
                break;
            }
        if (!memcmp(sb->nested, mbus, 16)) break;
        memcpy(cur, sb->nested, 16);
    }
    return total;
}

static void emit_clipbus(EmitCtx *ec, const Guid ig) {
    Guid out[16];
    Guid sg[16];
    int nsg = 0;
    int n = clip_chain_ctrls(ec->db, ig, ec->mbus, out, 16);
    float pdb = clip_chain_pair_db(ec, ig);
    for (const ParentRoute *r = ec->route; r; r = r->outer) {
        n += clip_chain_ctrls(ec->db, r->instrument, ec->mbus, out + n, 16 - n);
        pdb += clip_chain_pair_db(ec, r->instrument);
        /* (sheet-window collection for this route parent below) */
        /* Flattening a child preserves its enclosing event instrument's
         * volume as well as the group it feeds. */
        if (automated_volume(ec->db, r->instrument, ec->top)) {
            for (int i = 0; i < ec->db->nprop; i++) {
                PropRec *p = &ec->db->prop[i];
                if (p->key || memcmp(p->owner, r->instrument, 16)) continue;
                for (int k = 0; k < p->nctrl && n < 16; k++)
                    memcpy(out[n++], p->ctrl[k], 16);
            }
        } else {
            InstRec *parent = find_inst(ec->db, r->instrument);
            if (parent) pdb += parent->f80;
        }
    }
    /* Pass 37/39: sheet-layer window curves. A sheet instrument that is
     * a ParentRoute enclosing this clip - or the clip's own instrument
     * for direct-sample sheet layers (emit_sheet_walk sample branch,
     * which never pushes the route) - carries PMLB CTRO curves
     * (prop==4, target==instrument) that window the nested instance
     * volume over the sheet parameter in stock (measured: explosion
     * master volumes and rock layer-1 fade follow these curves). */
    {
        const unsigned char *cand[18];
        int ncand = 0;
        cand[ncand++] = ig; /* decayed param pointer (bytes), NOT &ig */
        for (const ParentRoute *r = ec->route; r && ncand < 18; r = r->outer) cand[ncand++] = r->instrument;
        NfBankDb *db = ec->db;
        for (int cii = 0; cii < ncand; cii++) {
            for (int pi = 0; pi < db->npmlb; pi++) {
                Pmlb *pm = &db->pmlb[pi];
                int owns = 0;
                for (int ii = 0; ii < pm->ninsts; ii++)
                    if (!memcmp(pm->insts[ii], cand[cii], 16)) owns = 1;
                if (!owns) continue;
                for (int ci = 0; ci < pm->nctro; ci++) {
                    CtrlRec *c = NULL;
                    for (int k = 0; k < db->nctrl; k++)
                        if (!memcmp(db->ctrl[k].guid, pm->ctro[ci], 16)) { c = &db->ctrl[k]; break; }
                    if (!c || c->prop != 4 || memcmp(c->target, cand[cii], 16)) continue;
                    int dup = 0;
                    for (int k = 0; k < nsg; k++)
                        if (!memcmp(sg[k], c->guid, 16)) dup = 1;
                    if (!dup && nsg < 16) memcpy(sg[nsg++], c->guid, 16);
                }
            }
        }
    }
    if (n) {
        fputs("CLIPBUS\t", ec->out);
        for (int i = 0; i < n; i++) {
            char h[33];
            guid_hex(out[i], h);
            fprintf(ec->out, "%s%s", i ? "," : "", h);
        }
        fputc('\n', ec->out);
    }
    {
        char vb[40];
        fmt_f(vb, sizeof vb, pdb);
        fprintf(ec->out, "CLIPPAIR\t%s\n", vb);
    }
    /* Pass 37: canonical sorted order (mirror of gen_native_table.py). */
    for (int i = 0; i < nsg; i++)
        for (int j = i + 1; j < nsg; j++)
            if (memcmp(sg[j], sg[i], 16) < 0) { Guid t; memcpy(t, sg[i], 16); memcpy(sg[i], sg[j], 16); memcpy(sg[j], t, 16); }
    for (int i = 0; i < nsg; i++) {
        char h[33];
        guid_hex(sg[i], h);
        fprintf(ec->out, "SHEETGAIN\t%s\n", h);
    }
}

static void emit_clips(EmitCtx *ec, const char *top_path, const Tl *tl, long offset,
                       const Seed *seeded, int nseeded,
                       const Cond *outer, int nouter,
                       Guid *seen, int nseen, int depth,
                       int sheet_layer, int sheet_loop) {
    NfBankDb *db = ec->db;
    const TlClip *arrs[2] = {tl->a1, tl->a2};
    int ns[2] = {tl->na1, tl->na2};
    for (int ai = 0; ai < 2; ai++) {
        for (int ci = 0; ci < ns[ai]; ci++) {
            const TlClip *clip = &arrs[ai][ci];
            long pos = offset + (long)clip->pos;
            /* Pass 11 scatterer (mirror of gen_native_table.py). */
            if (depth == 0 && offset == 0 && !sheet_layer) {
                SpibRec *sp = find_spib(db, clip->guid);
                if (sp) {
                    int sidx = ++ec->scat_idx;
                    char pa[64], pb[64], pg[64];
                    fmt_f(pa, sizeof pa, sp->pair_a);
                    fmt_f(pb, sizeof pb, sp->pair_b);
                    fmt_f(pg, sizeof pg, sp->gate5e);
                    char ighex2[33];
                    guid_hex(clip->guid, ighex2);
                    fprintf(ec->out, "SCATDEF\t%s\t%d\t%s\t%s\t%u\t%s\t%u\t%u\t%s\n",
                            top_path, sidx, pa, pb, sp->u_a, pg,
                            clip->pos, clip->len, ighex2);
                    ec->stats->scatters++;
                    Guid tgt2;
                    memset(tgt2, 0, 16);
                    const EvitRec *ev2 = NULL;
                    Cand *sc = NULL;
                    int nsc = 0, capsc = 0, fpl = 0;
                    int sres = collect_rec(db, clip->guid, 0, 1.0f, &sc, &nsc, &capsc,
                                           &fpl, tgt2, &ev2);
                    if (sres != 1) {
                        ec->stats->clip_unresolved++;
                    } else {
                        for (int k2 = 0; k2 < nsc; k2++) {
                            char wb[64], ighex[33];
                            fmt_f(wb, sizeof wb, sc[k2].w);
                            guid_hex(clip->guid, ighex);
                            { char gb[64]; fmt_f(gb, sizeof gb, clip_gain_cand_of(db, sc[k2].wig)); /* pass 30: SPIT parent gain not applied to spawned children */
                            fprintf(ec->out, "CLIP\t%s\t%d\t%d\t%s\t%d\t%d\t-\t-\t%s\t%d\t%s\t%d\t%d\t%s\n",
                                    top_path, 0, 0, sc[k2].bank, sc[k2].fsb,
                                    sc[k2].sample, wb, 0, ighex, -sidx, 0, gb); }
                            /* SPIB owns the route; the selected WAIT has no bus.
                             * Pass 40 MUTANT TEST: push scatterer as parent
                             * route only when it carries a key22 PROP. */
                            {
                                int has22 = 0;
                                for (int pi = 0; pi < db->nprop; pi++)
                                    if (!memcmp(db->prop[pi].owner, clip->guid, 16) && db->prop[pi].key == 22) has22 = 1;
                                ParentRoute sroute = {clip->guid, ec->route};
                                if (has22) ec->route = &sroute;
                                emit_clipbus(ec, clip->guid);
                                if (has22) ec->route = sroute.outer;
                            }
                            ec->stats->clips++;
                            ec->stats->sheet_clips++;
                        }
                    }
                    free(sc);
                    continue;
                }
            }
            InstCond *ic = inst_cond_of(db, clip->guid);
            Guid target;
            memset(target, 0, 16);
            const EvitRec *ev = NULL;
            Cand *cands = NULL;
            int ncands = 0, capcands = 0, from_pl = 0;
            int res = collect_rec(db, clip->guid, 0, 1.0f, &cands, &ncands, &capcands,
                                  &from_pl, target, &ev);
            if (!res) { ec->stats->clip_unresolved++; free(cands); continue; }
            if (res == 2) {
                char hex[33];
                Evtb *tev = find_evtb(db, target);
                Guid nguid;
                memcpy(nguid, tev ? tev->guids[2] : target, 16);
                guid_hex(nguid, hex);
                if (depth == 0) {
                    fprintf(ec->out, "NESTEDCLIP\t%s\t%ld\t%u\t%s\t%s\n",
                            top_path, pos, clip->len, path_of(db, target), hex);
                    ec->stats->nestedclips++;
                    Tl *ttl = tev ? find_tl(db, tev->guids[2]) : NULL;
                    if (ttl) {
                        for (int i = 0; i < ttl->nbeats; i++) {
                            char tb[64];
                            fmt_f(tb, sizeof tb, ttl->beats[i].tempo);
                            fprintf(ec->out, "NSEG\t%s\t%s\t%u\t%u\t%u\t%s\n",
                                    top_path, hex, ttl->beats[i].upper, ttl->beats[i].lower,
                                    ttl->beats[i].pos, tb);
                            ec->stats->nsegs++;
                        }
                    }
                }
                int inseen = 0;
                for (int i = 0; i < nseen; i++)
                    if (!memcmp(seen[i], target, 16)) inseen = 1;
                if (inseen || depth > 4 || !tev) { ec->stats->nested_dropped++; free(cands); continue; }
                Tl *ttl = find_tl(db, tev->guids[2]);
                Seed seed2[64];
                int ns2 = nseeded < 64 ? nseeded : 64;
                for (int i = 0; i < ns2; i++) seed2[i] = seeded[i];
                for (int i = 0; i < ev->nparams && ns2 < 64; i++) {
                    int at = -1;
                    for (int k = 0; k < ns2; k++)
                        if (!memcmp(seed2[k].pg, ev->params[i].pg, 16)) at = k;
                    if (at >= 0) seed2[at].v = ev->params[i].v;
                    else seed2[ns2].pg[0] = 0, memcpy(seed2[ns2].pg, ev->params[i].pg, 16),
                         seed2[ns2].v = ev->params[i].v, ns2++;
                }
                Cond outer2[16];
                int no2 = nouter < 15 ? nouter : 15;
                for (int i = 0; i < no2; i++) outer2[i] = outer[i];
                if (ic) {
                    memcpy(outer2[no2].pg, ic->pg, 16);
                    outer2[no2].lo = ic->lo, outer2[no2].hi = ic->hi;
                    no2++;
                }
                Guid seen2[32];
                int nsn2 = nseen < 31 ? nseen : 31;
                for (int i = 0; i < nsn2; i++) memcpy(seen2[i], seen[i], 16);
                memcpy(seen2[nsn2++], target, 16);
                ParentRoute route = {clip->guid, ec->route};
                ec->route = &route;
                if (ttl) emit_clips(ec, top_path, ttl, pos, seed2, ns2, outer2, no2, seen2, nsn2, depth + 1, sheet_layer, sheet_loop);
                /* Pass 13: nested target may be sheet-only (lantern -> glass). */
                emit_sheet_walk(ec, top_path, tev, seed2, ns2, outer2, no2, seen2, nsn2, &ec->sheet_layer_box);
                ec->route = route.outer;
                free(cands);
                continue;
            }
            /* sample: evaluate conditions */
            Cond all[20];
            int nall = nouter < 20 ? nouter : 20;
            for (int i = 0; i < nall; i++) all[i] = outer[i];
            if (ic && nall < 20) { memcpy(all[nall].pg, ic->pg, 16), all[nall].lo = ic->lo, all[nall].hi = ic->hi, nall++; }
            char condstr[2][160];
            int nconds = 0;
            if (eval_conds(all, nall, seeded, nseeded, condstr, &nconds, nouter)) { ec->stats->clip_gated_drop++; free(cands); continue; }
            int gid = 0;
            if (from_pl) {
                ec->stats->playlist_clips++;
                gid = ++ec->next_group;
            }
            for (int ci2 = 0; ci2 < ncands; ci2++) {
                char wb[64], ighex[33];
                fmt_f(wb, sizeof wb, from_pl ? cands[ci2].w : 1.0);
                guid_hex(clip->guid, ighex);
                { char gb[64]; fmt_f(gb, sizeof gb, clip_gain_db_of(db, clip->guid, cands[ci2].wig));
                fprintf(ec->out, "CLIP\t%s\t%ld\t%u\t%s\t%d\t%d\t%s\t%s\t%s\t%d\t%s\t%d\t%d\t%s",
                        top_path, pos, clip->len, cands[ci2].bank, cands[ci2].fsb,
                        cands[ci2].sample,
                        nconds > 0 ? condstr[0] : "-", nconds > 1 ? condstr[1] : "-",
                        wb, gid, ighex, sheet_layer, sheet_loop, gb); }
                /* A timeline playlist carries group pitch. Only a direct
                 * waveform owns a PCM offset at this level. */
                if (!sheet_layer) {
                    InstRec *ir = find_inst(db, clip->guid);
                    uint32_t offset_frames = ir && !from_pl ? ir->source_frame : 0;
                    if (ir && (offset_frames || ir->semitones))
                        fprintf(ec->out, "\t%u\t%.9g", offset_frames, ir->semitones);
                }
                fputc('\n', ec->out);
                emit_clipbus(ec, clip->guid);
                ec->stats->clips++;
                if (sheet_layer) ec->stats->sheet_clips++;
                if (nconds > 0) ec->stats->clips_cond++;
            }
            free(cands);
        }
    }
}

/* Pass 11: PMLB parameter-sheet layers (mirror of
 * gen_native_table.emit_sheet_walk). */
static void emit_sheet_walk(EmitCtx *ec, const char *top_path, Evtb *e,
                            const Seed *seeded, int nseeded,
                            const Cond *outer, int nouter,
                            Guid *seen, int nseen, int *layer_box) {
    NfBankDb *db = ec->db;
    for (int si = 0; si < e->nsheets; si++) {
        Pmlb *pm = find_pmlb(db, e->sheets[si]);
        if (!pm) continue;
        for (int ii = 0; ii < pm->ninsts; ii++) {
            Guid ig;
            memcpy(ig, pm->insts[ii], 16);
            int layer = ++(*layer_box);
            InstCond *ic = inst_cond_of(db, ig);
            Cond all[20];
            int nall = nouter < 19 ? nouter : 19;
            for (int i = 0; i < nall; i++) all[i] = outer[i];
            if (ic) { memcpy(all[nall].pg, ic->pg, 16), all[nall].lo = ic->lo, all[nall].hi = ic->hi, nall++; }
            Guid target;
            memset(target, 0, 16);
            const EvitRec *ev = NULL;
            Cand *cands = NULL;
            int ncands = 0, capcands = 0, from_pl = 0;
            int res = collect_rec(db, ig, 0, 1.0f, &cands, &ncands, &capcands,
                                  &from_pl, target, &ev);
            if (!res) { ec->stats->sheet_unresolved++; free(cands); continue; }
            char condstr[2][160];
            int nconds = 0;
            int drop = eval_conds(all, nall, seeded, nseeded, condstr, &nconds, nouter);
            if (res == 2) {
                const char *tpath = path_of(db, target);
                if (!strncmp(tpath, "snapshot:/", 10)) {
                    if (drop) { ec->stats->clip_gated_drop++; free(cands); continue; }
                    fprintf(ec->out, "SHEETSNP\t%s\t%d\t%s\t%s\t%s\n",
                            top_path, layer,
                            nconds > 0 ? condstr[0] : "-", nconds > 1 ? condstr[1] : "-",
                            tpath);
                    ec->stats->sheetsnaps++;
                    free(cands);
                    continue;
                }
                Evtb *tev = find_evtb(db, target);
                int inseen = 0;
                for (int i = 0; i < nseen; i++)
                    if (!memcmp(seen[i], target, 16)) inseen = 1;
                if (!tev || inseen) { ec->stats->sheet_unresolved++; free(cands); continue; }
                Tl *ttl = find_tl(db, tev->guids[2]);
                Seed seed2[64];
                int ns2 = nseeded < 64 ? nseeded : 64;
                for (int i = 0; i < ns2; i++) seed2[i] = seeded[i];
                for (int i = 0; i < ev->nparams && ns2 < 64; i++) {
                    int at = -1;
                    for (int k = 0; k < ns2; k++)
                        if (!memcmp(seed2[k].pg, ev->params[i].pg, 16)) at = k;
                    if (at >= 0) seed2[at].v = ev->params[i].v;
                    else memcpy(seed2[ns2].pg, ev->params[i].pg, 16),
                         seed2[ns2].v = ev->params[i].v, ns2++;
                }
                Guid seen2[32];
                int nsn2 = nseen < 31 ? nseen : 31;
                for (int i = 0; i < nsn2; i++) memcpy(seen2[i], seen[i], 16);
                memcpy(seen2[nsn2++], target, 16);
                int loop = tl_has_track(db, tev->guids[2]);
                ParentRoute route = {ig, ec->route};
                ec->route = &route;
                if (ttl) emit_clips(ec, top_path, ttl, 0, seed2, ns2, all, nall, seen2, nsn2, 1, layer, loop);
                if (ttl) {
                    char mb[33];
                    guid_hex(tev->guids[4], mb);
                    /* Pass 50: sheet-master MBUS PAN (type 27, last wins -
                     * mirrors the EVENT PAN resolution order). */
                    double spmin = 0, spmax = 0; int sproll = 0, hassp = 0;
                    BusRec *mbus = find_bus(db, tev->guids[4]);
                    if (mbus) {
                        Guid *arrs[3] = {mbus->a1, mbus->a2, mbus->a3};
                        int ns_[3] = {mbus->n1, mbus->n2, mbus->n3};
                        for (int a = 0; a < 3; a++)
                            for (int i = 0; i < ns_[a]; i++) {
                                BefbRec *fx = find_befb(db, arrs[a][i]);
                                if (fx && fx->type == 27 && fx->nvals >= 14)
                                    spmin = fx->vals[12], spmax = fx->vals[13], sproll = (int)fx->vals[11], hassp = 1;
                            }
                    }
                    if (hassp) {
                        char b1[64], b2[64];
                        fmt_f(b1, sizeof b1, spmin);
                        fmt_f(b2, sizeof b2, spmax);
                        fprintf(ec->out, "SHEETMASTER\t%s\t%d\t%s\t%s\t%s\t%d\n", top_path, layer, mb, b1, b2, sproll);
                    } else {
                        fprintf(ec->out, "SHEETMASTER\t%s\t%d\t%s\n", top_path, layer, mb);
                    }
                }
                emit_sheet_walk(ec, top_path, tev, seed2, ns2, all, nall, seen2, nsn2, layer_box);
                ec->route = route.outer;
                free(cands);
                continue;
            }
            if (drop) { ec->stats->clip_gated_drop++; free(cands); continue; }
            int gid = 0;
            if (from_pl) {
                ec->stats->playlist_clips++;
                gid = ++ec->next_group;
            }
            for (int ci2 = 0; ci2 < ncands; ci2++) {
                char wb[64], ighex[33];
                fmt_f(wb, sizeof wb, from_pl ? cands[ci2].w : 1.0);
                guid_hex(ig, ighex);
                { char gb[64]; fmt_f(gb, sizeof gb, clip_gain_db_of(db, ig, cands[ci2].wig));
                fprintf(ec->out, "CLIP\t%s\t%d\t%d\t%s\t%d\t%d\t%s\t%s\t%s\t%d\t%s\t%d\t%d\t%s\n",
                        top_path, 0, 0, cands[ci2].bank, cands[ci2].fsb,
                        cands[ci2].sample,
                        nconds > 0 ? condstr[0] : "-", nconds > 1 ? condstr[1] : "-",
                        wb, gid, ighex, layer, 0, gb); }
                emit_clipbus(ec, ig);
                ec->stats->clips++;
                ec->stats->sheet_clips++;
                if (nconds > 0) ec->stats->clips_cond++;
            }
            free(cands);
        }
    }
}

/* Pass 7 tail: raw modulator-graph records sorted by GUID key,
 * mirroring gen_native_table.py's collect_raw. */
typedef struct { char *key; char *line; } SortRec;
static int sortrec_cmp(const void *a, const void *b) {
    const SortRec *x = a, *y = b;
    int c = strcmp(x->key, y->key);
    return c ? c : strcmp(x->line, y->line);
}
static void sortrec_add(SortRec **arr, int *n, int *cap, char *key, char *line) {
    if (*n >= *cap) { *cap = *cap ? *cap * 2 : 64; *arr = realloc(*arr, *cap * sizeof **arr); }
    (*arr)[(*n)++] = (SortRec){key, line};
}
static void sortrec_flush(FILE *out, SortRec *arr, int n) {
    qsort(arr, n, sizeof *arr, sortrec_cmp);
    for (int i = 0; i < n; i++) { fputs(arr[i].line, out); free(arr[i].key); free(arr[i].line); }
    free(arr);
}
static char *xasprintf_key(const char *fmt, ...) {
    char *buf = NULL;
    va_list ap;
    va_start(ap, fmt);
    if (vasprintf(&buf, fmt, ap) < 0) buf = NULL;
    va_end(ap);
    return buf;
}
static void emit_tail(NfBankDb *db, FILE *out, NfTableStats *stats) {
    char hex[33], hex2[33], fb[64];
    SortRec *arr = NULL;
    int n = 0, cap = 0;
    /* MODB */
    for (int i = 0; i < db->nmodb; i++) {
        ModbRec *m = &db->modb[i];
        char *line = NULL, *ls = NULL;
        size_t lcap = 0;
        FILE *ms = open_memstream(&ls, &lcap);
        if (!ms) continue;
        char g1[33], g2[33];
        guid_hex(m->g1, g1);
        guid_hex(m->g2, g2);
        fprintf(ms, "MODB\t%s\t%s\t%u\t%u\t%u", g1, g2, m->ua, m->type, m->uc);
        if (m->type == 0) {
            for (int k = 0; k < m->nfloats; k++) { fmt_f(fb, sizeof fb, m->floats[k]); fprintf(ms, "\t%s", fb); }
        } else if (m->type == 1) {
            for (int k = 0; k < m->nfloats; k++) { fmt_f(fb, sizeof fb, m->floats[k]); fprintf(ms, "\t%s", fb); }
        } else if (m->type == 2) {
            for (int k = 0; k < m->nfloats; k++) { fmt_f(fb, sizeof fb, m->floats[k]); fprintf(ms, "\t%s", fb); }
            fprintf(ms, "\t%u", m->flag);
        } else {
            for (int k = 0; k < m->nfloats; k++) { fmt_f(fb, sizeof fb, m->floats[k]); fprintf(ms, "\t%s", fb); }
        }
        fprintf(ms, "\n");
        fclose(ms);
        line = ls;
        char *key = xasprintf_key("%s\t%s", g1, g2);
        sortrec_add(&arr, &n, &cap, key, line);
        stats->modbs++;
    }
    sortrec_flush(out, arr, n);
    arr = NULL, n = cap = 0;
    /* PROP */
    for (int i = 0; i < db->nprop; i++) {
        PropRec *p = &db->prop[i];
        char *ls = NULL;
        size_t lcap = 0;
        FILE *ms = open_memstream(&ls, &lcap);
        if (!ms) continue;
        char ow[33], mp[33];
        guid_hex(p->owner, ow);
        guid_hex(p->map, mp);
        fprintf(ms, "PROP\t%s\t%u\t%u\t%u\t%s\t", ow, p->key, p->h1, p->h2, mp);
        if (!p->nctrl) fputs("-", ms);
        for (int k = 0; k < p->nctrl; k++) { guid_hex(p->ctrl[k], hex); fprintf(ms, "%s%s", k ? "," : "", hex); }
        fputc('\t', ms);
        if (!p->nmodb) fputs("-", ms);
        for (int k = 0; k < p->nmodb; k++) { guid_hex(p->modb[k], hex); fprintf(ms, "%s%s", k ? "," : "", hex); }
        fputc('\n', ms);
        fclose(ms);
        sortrec_add(&arr, &n, &cap, xasprintf_key("%s\t%u", ow, p->key), ls);
        stats->props++;
    }
    sortrec_flush(out, arr, n);
    arr = NULL, n = cap = 0;
    /* CTRL */
    for (int i = 0; i < db->nctrl; i++) {
        CtrlRec *c = &db->ctrl[i];
        char *ls = NULL;
        size_t lcap = 0;
        FILE *ms = open_memstream(&ls, &lcap);
        if (!ms) continue;
        char g[33], h2_[33], t_[33];
        guid_hex(c->guid, g);
        guid_hex(c->target, h2_);
        guid_hex(c->curve, t_);
        fprintf(ms, "CTRL\t%s\t%s\t%s\t%u\n", g, h2_, t_, c->prop);
        fclose(ms);
        sortrec_add(&arr, &n, &cap, xasprintf_key("%s", g), ls);
        stats->ctrls++;
    }
    sortrec_flush(out, arr, n);
    arr = NULL, n = cap = 0;
    /* CURV */
    for (int i = 0; i < db->ncurv; i++) {
        CurvRec *c = &db->curv[i];
        char *ls = NULL;
        size_t lcap = 0;
        FILE *ms = open_memstream(&ls, &lcap);
        if (!ms) continue;
        guid_hex(c->guid, hex);
        fprintf(ms, "CURV\t%s", hex);
        for (int k = 0; k < c->nknots; k++) {
            char yb[64], tb[64];
            fmt_f(yb, sizeof yb, c->knots[k].y);
            fmt_f(tb, sizeof tb, c->knots[k].tan);
            fprintf(ms, "\t%08x\t%s\t%s\t%u", c->knots[k].w0, yb, tb, c->knots[k].w3);
        }
        fputc('\n', ms);
        fclose(ms);
        sortrec_add(&arr, &n, &cap, xasprintf_key("%s", hex), ls);
        stats->curvs++;
    }
    sortrec_flush(out, arr, n);
    arr = NULL, n = cap = 0;
    /* MAP */
    for (int i = 0; i < db->nmap; i++) {
        MapRec *mp = &db->map[i];
        char *ls = NULL;
        size_t lcap = 0;
        FILE *ms = open_memstream(&ls, &lcap);
        if (!ms) continue;
        guid_hex(mp->guid, hex);
        fprintf(ms, "MAP\t%s", hex);
        for (int k = 0; k < mp->nknots; k++) {
            char xb[64], yb[64];
            fmt_f(xb, sizeof xb, mp->knots[k].x);
            fmt_f(yb, sizeof yb, mp->knots[k].y);
            fprintf(ms, "\t%s\t%s", xb, yb);
        }
        fputc('\n', ms);
        fclose(ms);
        sortrec_add(&arr, &n, &cap, xasprintf_key("%s", hex), ls);
        stats->maps++;
    }
    sortrec_flush(out, arr, n);
    arr = NULL, n = cap = 0;
    /* SEFB */
    for (int i = 0; i < db->nsefb; i++) {
        SefbRec *s = &db->sefb[i];
        char *ls = NULL;
        size_t lcap = 0;
        FILE *ms = open_memstream(&ls, &lcap);
        if (!ms) continue;
        char g[33], h2_[33];
        guid_hex(s->guid, g);
        guid_hex(s->target, h2_);
        fmt_f(fb, sizeof fb, s->f);
        fprintf(ms, "SEFB\t%s\t%s\t%s\t%u\n", g, h2_, fb, s->flag);
        fclose(ms);
        sortrec_add(&arr, &n, &cap, xasprintf_key("%s", g), ls);
        stats->sefbs++;
    }
    sortrec_flush(out, arr, n);
    arr = NULL, n = cap = 0;
    /* SNAB */
    for (int i = 0; i < db->nsnab; i++) {
        SnabRec *s = &db->snab[i];
        char *ls = NULL;
        size_t lcap = 0;
        FILE *ms = open_memstream(&ls, &lcap);
        if (!ms) continue;
        guid_hex(s->guid, hex);
        fmt_f(fb, sizeof fb, s->f);
        fprintf(ms, "SNAB\t%s\t%u\t%u\t%u\t%s", hex, s->ua, s->flag, s->ub, fb);
        for (int k = 0; k < s->nents; k++) {
            char eb[64], fh[33];
            guid_hex(s->ents[k].guid, fh);
            fmt_f(eb, sizeof eb, s->ents[k].f);
            fprintf(ms, "\t%u\t%s\t%u\t%s", s->ents[k].key, fh, s->ents[k].u, eb);
        }
        fputc('\n', ms);
        fclose(ms);
        sortrec_add(&arr, &n, &cap, xasprintf_key("%s", hex), ls);
        stats->snabs++;
    }
    sortrec_flush(out, arr, n);
    arr = NULL, n = cap = 0;
    /* CTRO */
    for (int i = 0; i < db->npmlb; i++) {
        Pmlb *pm = &db->pmlb[i];
        char ow[33], pg[33];
        guid_hex(pm->own, ow);
        guid_hex(pm->param, pg);
        for (int k = 0; k < pm->nctro; k++) {
            char *ls = NULL;
            size_t lcap = 0;
            FILE *ms = open_memstream(&ls, &lcap);
            if (!ms) continue;
            guid_hex(pm->ctro[k], hex);
            fprintf(ms, "CTRO\t%s\t%s\t%s\n", ow, pg, hex);
            fclose(ms);
            sortrec_add(&arr, &n, &cap, xasprintf_key("%s\t%s", ow, hex), ls);
            stats->ctros++;
        }
    }
    sortrec_flush(out, arr, n);
    arr = NULL, n = cap = 0;
    /* STRGUID: bus:/ strings GUIDs (dedup first-wins, sorted by guid). */
    for (int i = 0; i < db->nstrings; i++) {
        StrEnt *se = &db->strings[i];
        if (strncmp(se->path, "bus:/", 5)) continue;
        char *ls = NULL;
        size_t lcap = 0;
        FILE *ms = open_memstream(&ls, &lcap);
        if (!ms) continue;
        guid_hex(se->guid, hex);
        fprintf(ms, "STRGUID\t%s\t%s\n", hex, se->path);
        fclose(ms);
        sortrec_add(&arr, &n, &cap, xasprintf_key("%s", hex), ls);
        stats->strguids++;
    }
    sortrec_flush(out, arr, n);
    arr = NULL, n = cap = 0;
    /* BEFBUS: BEFB guid -> owning named bus (first-wins by befb guid,
     * mirroring gen_native_table.py). */
    for (int i = 0; i < db->nbefb; i++) {
        BefbRec *fx = &db->befb[i];
        const char *buspath = NULL;
        for (int j = 0; j < db->nbus && !buspath; j++) {
            BusRec *br = &db->bus[j];
            Guid *arrs[3] = {br->a1, br->a2, br->a3};
            int ns_[3] = {br->n1, br->n2, br->n3};
            int hit = 0;
            for (int a = 0; a < 3 && !hit; a++)
                for (int k = 0; k < ns_[a]; k++)
                    if (!memcmp(arrs[a][k], fx->own, 16)) { hit = 1; break; }
            if (!hit) continue;
            SbRec *sb = find_sb(db, br->own);
            if (!sb) continue;
            if (sb->kind == SB_MB) {
                for (int e2 = 0; e2 < db->nevtb && !buspath; e2++) {
                    Evtb *ev = &db->evtb[e2];
                    if (memcmp(ev->guids[4], br->own, 16)) continue;
                    SbRec *ib = find_sb(db, ev->guids[3]);
                    if (ib && ib->kind == SB_IB) {
                        const char *bp = path_of(db, ib->nested);
                        if (*bp) buspath = bp;
                    }
                }
                if (!buspath) {
                    const char *op = path_of(db, br->own);
                    if (!strncmp(op, "bus:/", 5)) buspath = op;
                }
            } else {
                /* GBUS/RBUS: prefer the owner's own named bus path
                 * (bus:/reverb, bus:/music) over the nested parent. */
                const char *op = path_of(db, sb->own);
                if (!strncmp(op, "bus:/", 5)) buspath = op;
                else {
                    const char *bp = path_of(db, sb->nested);
                    if (*bp) buspath = bp;
                }
            }
        }
        if (!buspath) continue;
        char *ls = NULL;
        size_t lcap = 0;
        FILE *ms = open_memstream(&ls, &lcap);
        if (!ms) continue;
        guid_hex(fx->own, hex);
        fprintf(ms, "BEFBUS\t%s\t%u\t%s", hex, fx->type, buspath);
        for (int vi = 0; vi < fx->nvals; vi++) {
            char vb[40];
            fmt_f(vb, sizeof vb, fx->vals[vi]);
            fprintf(ms, "\t%s", vb);
        }
        fprintf(ms, "\n");
        fclose(ms);
        sortrec_add(&arr, &n, &cap, xasprintf_key("%s", hex), ls);
        stats->befbs++;
    }
    sortrec_flush(out, arr, n);
    arr = NULL, n = cap = 0;
    {   /* MCHAIN: static master-bus (bus:/) chain, bank order. */
        for (int j = 0; j < db->nbus; j++) {
            BusRec *br = &db->bus[j];
            if (strcmp(path_of(db, br->own), "bus:/")) continue;
            Guid *arrs[3] = {br->a1, br->a2, br->a3};
            int ns_[3] = {br->n1, br->n2, br->n3};
            int seq = 0;
            for (int a = 0; a < 3; a++)
                for (int k = 0; k < ns_[a]; k++) {
                    BefbRec *fx = NULL;
                    for (int bi = 0; bi < db->nbefb; bi++)
                        if (!memcmp(db->befb[bi].own, arrs[a][k], 16)) { fx = &db->befb[bi]; break; }
                    /* Keep BEFBUS for snapshot references. Only the active
                     * nodes belong in the static master render chain. */
                    if (!fx || fx->bypass) continue;
                    fprintf(out, "MCHAIN\t%d\t%u", seq, fx->type);
                    for (int vi = 0; vi < fx->nvals; vi++) {
                        char vb[40];
                        fmt_f(vb, sizeof vb, fx->vals[vi]);
                        fprintf(out, "\t%s", vb);
                    }
                    fprintf(out, "\n");
                    seq++;
                    stats->mchain++;
                }
            break;
        }
    }
    /* GBUSNEST: GBUS own guid -> nested (parent) guid (pass 8; the
     * runtime resolves GBUS-owned PROP entries for an event by matching
     * the nested MBUS guid against EVTB slot 4). */
    for (int i = 0; i < db->nsbs; i++) {
        SbRec *sb = &db->sbs[i];
        if (sb->kind != SB_GB) continue;
        char *ls = NULL;
        size_t lcap = 0;
        FILE *ms = open_memstream(&ls, &lcap);
        if (!ms) continue;
        char nhex[33];
        guid_hex(sb->own, hex);
        guid_hex(sb->nested, nhex);
        fprintf(ms, "GBUSNEST\t%s\t%s\n", hex, nhex);
        fclose(ms);
        sortrec_add(&arr, &n, &cap, xasprintf_key("%s", hex), ls);
        stats->gbusnests++;
    }
    sortrec_flush(out, arr, n);
    (void)hex2;
}

/* Pass 20: MBUS pair_a IS a runtime gain in dB (pass 14 revert
 * was confounded; bench-grouped native/FMOD ratios scale with
 * pair_a exactly as a gain predicts). See gen_native_table.py. */
static float bus_gain_db(NfBankDb *db, Evtb *e) {
    if (automated_volume(db, e->guids[4], NULL)) return 0.0f;
    for (int i = 0; i < db->nbus; i++)
        if (!memcmp(db->bus[i].own, e->guids[4], 16)) return db->bus[i].pair_a;
    return 0.0f;
}

/* Ambient has a muted dry fader. Its pre-fader send and return are
 * both in the audible path.
 * The guest's volume on that return is applied separately at mix time. */
static void emit_ambient_route(NfBankDb *db, const Guid guid, FILE *out) {
    BusRec *bus = find_bus(db, guid);
    if (!bus) return;
    for (int i = 0; i < bus->n1; i++) {
        for (int j = 0; j < db->nsefb; j++) {
            SefbRec *send = &db->sefb[j];
            if (memcmp(send->guid, bus->a1[i], 16) ||
                strcmp(path_of(db, send->target), "bus:/ambience+reverb")) continue;
            BusRec *ret = find_bus(db, send->target);
            if (ret) {
                char hex[33];
                guid_hex(send->guid, hex);
                fprintf(out, "\t%.9g\t%s", send->f + ret->pair_a, hex);
                return;
            }
        }
    }
}

int nf_banks_emit_tsv(NfBankDb *db, FILE *out, NfTableStats *stats) {
    NfTableStats local;
    memset(&local, 0, sizeof local);
    if (!stats) stats = &local;
    memset(stats, 0, sizeof *stats);
    stats->paramid_checked = db->paramid_checked;
    stats->paramid_ok = db->paramid_ok;
    EmitCtx ec = {.db = db, .out = out, .stats = stats};
    fprintf(out, "# noitaforge native resolver table (generated, do not commit)\n");
    /* stable order: sort pointers by (path, original index) */
    StrEnt **order = malloc(sizeof *order * (db->nstrings ? db->nstrings : 1));
    for (int i = 0; i < db->nstrings; i++) order[i] = &db->strings[i];
    /* insertion sort: string count is a few thousand; stability trivial */
    for (int i = 1; i < db->nstrings; i++) {
        StrEnt *v = order[i];
        int j = i - 1;
        while (j >= 0 && strcmp(order[j]->path, v->path) > 0) { order[j + 1] = order[j]; j--; }
        order[j + 1] = v;
    }
    char b1[64], b2[64], b3[64], b4[64], b5[64];
    for (int oi = 0; oi < db->nstrings; oi++) {
        StrEnt *se = order[oi];
        Evtb *e = find_evtb(db, se->guid);
        if (!e) continue;
        const char *path = se->path;
        /* length: max clip end / track end */
        uint64_t maxend = 0;
        int have_end = 0;
        Tl *tl = find_tl(db, e->guids[2]);
        if (tl) {
            for (int i = 0; i < tl->na1; i++) { uint64_t x = (uint64_t)tl->a1[i].pos + tl->a1[i].len; if (!have_end || x > maxend) maxend = x, have_end = 1; }
            for (int i = 0; i < tl->na2; i++) { uint64_t x = (uint64_t)tl->a2[i].pos + tl->a2[i].len; if (!have_end || x > maxend) maxend = x, have_end = 1; }
        }
        for (int i = 0; i < db->ntracks; i++)
            if (!memcmp(db->tracks[i].tl, e->guids[2], 16)) {
                uint64_t x = db->tracks[i].ub;
                if (!have_end || x > maxend) maxend = x, have_end = 1;
            }
        long len_ms = have_end ? (long)(maxend * 1000 / 48000) : 0;
        /* min/max distance via MBUS PAN chain (last PAN wins) */
        double mind = 0, maxd = 0;
        int rolloff = 1; /* FMOD_DSP_PAN_3D_ROLLOFF (PMEF idx 11), pass 28 */
        BusRec *bus = find_bus(db, e->guids[4]);
        if (bus) {
            Guid *arrs[3] = {bus->a1, bus->a2, bus->a3};
            int ns_[3] = {bus->n1, bus->n2, bus->n3};
            for (int a = 0; a < 3; a++)
                for (int i = 0; i < ns_[a]; i++) {
                    BefbRec *fx = find_befb(db, arrs[a][i]);
                    if (fx && fx->type == 27 && fx->nvals >= 14)
                        mind = fx->vals[12], maxd = fx->vals[13], rolloff = (int)fx->vals[11];
                }
        }
        int snapshot = !strncmp(path, "snapshot:/", 10);
        fmt_f(b1, sizeof b1, mind);
        fmt_f(b2, sizeof b2, maxd);
        fmt_f(b3, sizeof b3, e->cooldown);
        { char bg[64]; fmt_f(bg, sizeof bg, bus_gain_db(db, e));
        fprintf(out, "EVENT\t%s\t%s\t%ld\t%s\t%s\t%d\t%u\t%u\t%s\t%s\t%d\n",
                e->bank, path, len_ms, b1, b2, snapshot,
                e->max_instances, e->steal_mode, b3, bg, rolloff); }
        stats->events++;
        for (int i = 0; i < e->nsheets; i++) {
            Pmlb *pm = find_pmlb(db, e->sheets[i]);
            if (!pm) continue;
            Prmb *prm = find_prmb(db, pm->param);
            if (!prm) continue;
            unsigned int i1, i2;
            nf_guid_to_param_id(pm->param, &i1, &i2);
            fmt_f(b1, sizeof b1, prm->f[0]);
            fmt_f(b2, sizeof b2, prm->f[1]);
            fmt_f(b3, sizeof b3, prm->f[2]);
            fmt_f(b4, sizeof b4, prm->f[4]);
            fmt_f(b5, sizeof b5, prm->f[5]);
            fprintf(out, "PARAM\t%s\t%s\t%s\t%08x\t%08x\t%s\t%s\t%s\t%u\t%d\t%s\t%s\n",
                    path, prm->name, path_of(db, pm->param), i1, i2,
                    b1, b2, b3, prm->type, prm->type == 1 ? 3 : 0, b4, b5);
            stats->params++;
        }
        {   /* named bus via EVTB slot-3 IBSB nested GUID */
            SbRec *ib = find_sb(db, e->guids[3]);
            if (ib && ib->kind == SB_IB) {
                const char *bp = path_of(db, ib->nested);
                if (*bp) {
                    fprintf(out, "BUS\t%s\t%s", path, bp);
                    if (!strcmp(bp, "bus:/ambient"))
                        emit_ambient_route(db, ib->nested, out);
                    else if (!strcmp(bp, "bus:/music") || !strcmp(bp, "bus:/music_intro_etc") ||
                             !strcmp(bp, "bus:/Ui")) {
                        BusRec *group = find_bus(db, ib->nested);
                        if (group) fprintf(out, "\t%.9g", group->pair_a);
                    }
                    fputc('\n', out);
                    stats->buses++;
                }
            }
        }
        {   /* pass 7: EVTB slots 1 (SNAB) / 3 (IBSB) / 4 (MBUS) */
            char s1[33], s3[33], s4[33];
            guid_hex(e->guids[1], s1);
            guid_hex(e->guids[3], s3);
            guid_hex(e->guids[4], s4);
            fprintf(out, "EVENTMBUS\t%s\t%s\t%s\t%s", path, s1, s3, s4);
            /* a1 is before the event fader. Keep its effect IDs so the
             * runtime can resolve sends even when the dry route is muted. */
            if (bus) for (int i = 0; i < bus->n1; i++) {
                char fx[33];
                guid_hex(bus->a1[i], fx);
                fprintf(out, "\t%s", fx);
            }
            fputc('\n', out);
            stats->eventmbus++;
        }
        ec.top = e;
        memcpy(ec.mbus, e->guids[4], 16);
        ec.scat_idx = ec.sheet_layer_box = 0;
        if (tl) {
            for (int i = 0; i < tl->nbeats; i++) {
                fmt_f(b1, sizeof b1, tl->beats[i].tempo);
                fprintf(out, "SEG\t%s\t%u\t%u\t%u\t%s\n", path, tl->beats[i].upper, tl->beats[i].lower, tl->beats[i].pos, b1);
                stats->segs++;
            }
            for (int i = 0; i < tl->nmarkers; i++) {
                /* Pass 19: emit empty-name markers too (loop regions). */
                fprintf(out, "MARKER\t%s\t%u\t", path, tl->markers[i].pos);
                fwrite(tl->markers[i].name, 1, tl->markers[i].nlen, out);
                fprintf(out, "\t%u", tl->markers[i].aux);
                int priority = 0;
                for (int j = 0; j < db->ntracks; j++) {
                    TrackEnd *tr = &db->tracks[j];
                    if (!tr->gated || memcmp(tr->tl, e->guids[2], 16)) continue;
                    priority++;
                    if (memcmp(tr->marker, tl->markers[i].guid, 16)) continue;
                    fprintf(out, "\t%d\t%.9g\t%.9g", priority, tr->lo, tr->hi);
                    break;
                }
                fputc('\n', out);
                stats->markers++;
            }
            Guid seen[1] = {{0}};
            emit_clips(&ec, path, tl, 0, NULL, 0, NULL, 0, seen, 0, 0, 0, 0);
        }
        {   /* pass 11: PMLB parameter-sheet layers */
            Guid seen[1] = {{0}};
            emit_sheet_walk(&ec, path, e, NULL, 0, NULL, 0, seen, 0, &ec.sheet_layer_box);
        }
        for (int i = 0; i < e->nupf; i++) {
            fmt_f(b1, sizeof b1, e->upf[i].v);
            fprintf(out, "USERPROPF\t%s\t", path);
            fwrite(e->upf[i].name, 1, e->upf[i].nlen, out);
            fprintf(out, "\t%s\n", b1);
            stats->props_f++;
        }
        for (int i = 0; i < e->nups; i++) {
            fprintf(out, "USERPROPS\t%s\t", path);
            fwrite(e->ups[i].name, 1, e->ups[i].nlen, out);
            fputc('\t', out);
            fwrite(e->ups[i].val, 1, e->ups[i].vlen, out);
            fputc('\n', out);
            stats->props_s++;
        }
    }
    emit_tail(db, out, stats);
    free(order);
    return 0;
}


