/*
 * gsimrt.m — GPU sim at the frame boundary (Slice A's in-frame read point).
 *
 * NOITAFORGE_SIM=gpu installs it; unset/off/anything else fails closed to the
 * guest sim. At the SDL swap boundary — the point the streaming trace proved
 * quiescent (poc/gpu-sim/inframe-re.md, the Outcome-4 section): streaming
 * pending [0120800c]==0, the frame's jobs joined inside the frame, the
 * main-world root stable across 6840 sampled swaps with two consecutive idle
 * swaps checksum-equal — this module:
 *
 *   1. resolves the live grid the same way the trace did:
 *      [[0122374c]+10] -> main world (vtable 010013bc, slot +0c = 004ad900)
 *      -> the embedded grid at +500 -> the 512x512 chunk table at grid+8;
 *   2. projects every occupied cell slot over the resident chunks' bounding
 *      box into the CA density field: empty slot = air 0; occupied cell ->
 *      material via cell+0x14 (the getter 004ac0d0 "mov eax,[ecx+14]; ret" is
 *      shared by all five cell vtables) -> u16 id at material+0x34 -> the
 *      family table. Families are the materials.xml parent chain, exactly the
 *      saveprobe projection: air=0, water family=1, lava family=1.5, plus the
 *      CA's fire=0.25 for the fire family; everything else frozen at 3;
 *   3. runs NOITAFORGE_SIM_PASSES (default 60) GPU passes through the engine's
 *      cached Metal pipeline (poc/gpu-sim/gsim.m GSIM_LIB entries — the same
 *      kernel the harness proves bit-exact);
 *   4. HOLDS the result: a density PPM artifact + a stderr record at the
 *      first run, every 600 runs, and at exit.
 *
 * The first run also logs a census: per material id, live count + the live
 * movement density (material+0x15c, the 0070b2b4 comiss operand) against the
 * materials.xml density — so the id-order assumption is checked against live
 * data, not trusted. The census REFUTED plain document order and established
 * the two-pass id space: ids 0..223 are the CellData list in document order
 * (id 5/8/34/116/135/140/158 == sand_static/rock_static/wood_static/soil/
 * gold/coal/grass, exact density matches 10/10/11/6/9/6/6), ids 224..468 the
 * CellDataChild list in REVERSE document order (prepend-style registration).
 * 37 of 39 census ids match the inherited XML density exactly; the two
 * exceptions have a mechanism (id 203 rock_box2d: name collision with a child
 * entry, the loader's overwrite; id 319 meat_cursed_dry: a grandchild
 * registered before its parent, default density). Full per-id tables dump to
 * census-run*.txt beside the artifact. A cell whose material or id does not
 * resolve is counted and frozen at 3 (fail-closed per cell, never a crash).
 *
 * Guest addresses are the Steam build's (808d2a0a...), as in inframe-re.md.
 */

#import <Metal/Metal.h>

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "cpu.h"
#include "gsimrt.h"

/* ---- engine hook-facing entries (poc/gpu-sim/gsim.m, GSIM_LIB build) ---- */
typedef struct GsimGpu GsimGpu;
extern GsimGpu *gsim_gpu_create(id<MTLDevice> dev, int w, int h);
extern int gsim_gpu_run(GsimGpu *g, const float *density, int passes);
extern const float *gsim_gpu_result(const GsimGpu *g);
extern const unsigned char *gsim_gpu_wake(const GsimGpu *g);
extern int gsim_gpu_w(const GsimGpu *g);
extern int gsim_gpu_h(const GsimGpu *g);
extern double gsim_gpu_last_ms(const GsimGpu *g);
extern void gsim_gpu_destroy(GsimGpu *g);
extern void gsim_cell_rgb(float d, unsigned char *r, unsigned char *g, unsigned char *b);
extern int gsim_write_ppm(const char *path, const float *g, int w, int h);

/* ---- guest addresses (Steam build; inframe-re.md / steam-grid-re.md) ---- */
#define RT_SIM_SINGLETON 0x0122374cu /* world singleton: +10 = the main world */
#define RT_SIM_PENDING   0x0120800cu /* streaming pending count */
#define RT_SIM_VTABLE    0x010013bcu /* GridWorld@grid vtable */
#define RT_SIM_GETGRID   0x004ad900u /* vtable +0c: lea eax,[ecx+500]; ret */
#define RT_SIM_OWNER_OFF 0x10u
#define RT_SIM_GRID_OFF  0x500u
#define RT_SIM_CELL_MAT  0x14u  /* cell+0x14: every cell vtable slot 12 returns it */
#define RT_SIM_MAT_ID    0x34u  /* material+0x34: u16 index (the rasterizer's word) */
#define RT_SIM_MAT_DENS  0x15cu /* material+0x15c: float move density */
#define RT_SIM_SLOTS     (512u * 512u)
#define RT_SIM_MILESTONE 600ull /* artifact/record/census cadence, in runs */

enum { SKIP_PENDING, SKIP_NOWORLD, SKIP_ROOT, SKIP_NOTABLE, SKIP_EMPTY,
       SKIP_BBOX, SKIP_ALLOC, SKIP_GPUCREATE, SKIP_GPURUN, SKIP_COUNT };
static const char *const skipNames[SKIP_COUNT] = {
    "pending", "no-world", "root", "no-table", "no-chunks",
    "bbox-cap", "alloc", "gpu-create", "gpu-run"
};

static struct {
    int on;
    /* materials.xml, the census-proven two-pass id order: CellData in document
     * order (0..223), then CellDataChild in REVERSE document order (224..468) */
    int nmat;
    char **names;
    char **parentNames;
    int *parent;
    float *xdens;   /* XML density, inherited; NaN when unknown */
    float *dens;    /* id -> CA density */
    /* sim */
    id<MTLDevice> dev;
    GsimGpu *gpu;
    int fw, fh;
    float *field;
    long passes;
    int capChunks;          /* bbox cap, chunks per side (NOITAFORGE_SIM_CAP) */
    const char *artifact;
    char *censusDir;        /* where census-run*.txt land (artifact's dir) */
    /* records */
    unsigned long long swaps, runs;
    unsigned long long skipped[SKIP_COUNT];
    int artifactLogged;
    /* census snapshot (first run + every milestone run) */
    unsigned long long *cenCount;
    float *cenDens;
    unsigned long long cenMatch, cenTotal;
} S;

static double rt_now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC_RAW, &ts);
    return ts.tv_sec * 1e3 + ts.tv_nsec / 1e6;
}

static void skip(int reason) {
    S.skipped[reason]++;
    unsigned long long n = S.skipped[reason];
    if (n <= 3 || n % 1000 == 0)
        fprintf(stderr, "[gsimrt] skip %s #%llu swap=%llu\n", skipNames[reason], n, S.swaps);
}

/* The smallest arc (in the wrapped 0..511 index space) covering every set
 * bit: the largest cyclic gap between set bits is the empty side; the arc is
 * its complement, starting at the first set bit after that gap. Returns the
 * arc length in positions (0..512); *startOut is the arc's first index. */
static int rt_arc(const uint64_t *bits, int *startOut) {
    int coords[512], n = 0;
    for (int i = 0; i < 512; i++)
        if ((bits[i >> 6] >> (i & 63)) & 1) coords[n++] = i;
    if (!n) { *startOut = 0; return 0; }
    if (n == 1) { *startOut = coords[0]; return 1; }
    int bestGap = -1, start = coords[0];
    for (int k = 0; k < n; k++) {
        int a = coords[k];
        int b = (k + 1 < n) ? coords[k + 1] : coords[0] + 512;
        int g = b - a - 1;  /* empty positions between a and b (exclusive) */
        if (g > bestGap) { bestGap = g; start = b & 511; }
    }
    *startOut = start;
    return 512 - bestGap;
}

/* The full census table (every id with count > 0): id, cell count, the live
 * movement density (material+0x15c), and this module's XML name + inherited
 * density under the CD-first order — the offline ground truth for the
 * id <-> materials.xml mapping. */
static void rt_census_dump(unsigned long long runNo) {
    if (!S.censusDir) return;
    char path[4300];
    snprintf(path, sizeof path, "%s/census-run%llu.txt", S.censusDir, runNo);
    FILE *f = fopen(path, "w");
    if (!f) { fprintf(stderr, "[gsimrt] census table open failed: %s\n", path); return; }
    fprintf(f, "# census run=%llu: id count live-density xml-name xml-inherited-density\n",
            runNo);
    for (int i = 0; i < S.nmat; i++) {
        if (!S.cenCount[i]) continue;
        fprintf(f, "%d %llu %.9g %s %.9g\n", i, S.cenCount[i], S.cenDens[i], S.names[i],
                isfinite(S.xdens[i]) ? S.xdens[i] : NAN);
    }
    fclose(f);
    fprintf(stderr, "[gsimrt] census table: %s\n", path);
}

/* ---- materials.xml ------------------------------------------------------- */

static char *rt_read_file(const char *path, size_t *outLen) {
    FILE *f = fopen(path, "rb");
    if (!f) return NULL;
    fseek(f, 0, SEEK_END);
    long n = ftell(f);
    fseek(f, 0, SEEK_SET);
    if (n <= 0) { fclose(f); return NULL; }
    char *b = malloc((size_t) n + 1);
    if (!b || fread(b, 1, (size_t) n, f) != (size_t) n) { free(b); fclose(f); return NULL; }
    b[n] = 0;
    fclose(f);
    *outLen = (size_t) n;
    return b;
}

/* name="..." inside [p, tagEnd): the match must start an attribute (preceded
 * by whitespace), so ui_name= never answers for name=. */
static int rt_find_attr(const char *p, const char *tagEnd, const char *name,
                        const char **vout, const char **vend) {
    size_t nl = strlen(name);
    const char *q = p;
    while (q + nl + 2 <= tagEnd) {
        const char *m = memchr(q, name[0], (size_t) (tagEnd - q));
        if (!m || m + nl + 2 > tagEnd) return 0;
        q = m;
        int boundary = q == p || q[-1] == ' ' || q[-1] == '\t' || q[-1] == '\n' || q[-1] == '\r';
        if (boundary && !memcmp(q, name, nl) && q[nl] == '=' && q[nl + 1] == '"') {
            const char *v = q + nl + 2;
            const char *e = memchr(v, '"', (size_t) (tagEnd - v));
            if (!e) return 0;
            *vout = v, *vend = e;
            return 1;
        }
        q = m + 1;
    }
    return 0;
}

static int rt_name_idx(const char *nm) {
    for (int i = 0; i < S.nmat; i++)
        if (!strcmp(S.names[i], nm)) return i;
    return -1;
}

/* The CA palette by family, over the parent chain: air=0, water=1, lava=1.5,
 * fire=0.25, else frozen 3 (the saveprobe projection + the engine's fire). */
static float rt_ca_of(int idx) {
    for (int depth = 0; idx >= 0 && idx < S.nmat && depth < 64; depth++) {
        const char *n = S.names[idx];
        if (!strcmp(n, "air")) return 0.0f;
        if (!strcmp(n, "water")) return 1.0f;
        if (!strcmp(n, "lava")) return 1.5f;
        if (!strcmp(n, "fire")) return 0.25f;
        idx = S.parent[idx];
    }
    return 3.0f;
}

static float rt_inherited_dens(int idx, int depth) {
    if (idx < 0 || idx >= S.nmat || depth > 64) return NAN;
    if (isfinite(S.xdens[idx])) return S.xdens[idx];
    return rt_inherited_dens(S.parent[idx], depth + 1);
}

static uint32_t rt_le32(const char *p, size_t off) {
    return (uint32_t) (uint8_t) p[off] | ((uint32_t) (uint8_t) p[off + 1] << 8) |
           ((uint32_t) (uint8_t) p[off + 2] << 16) | ((uint32_t) (uint8_t) p[off + 3] << 24);
}

/* The depot packs data/materials.xml into data/data.wak (no extracted file at
 * runtime): the WAK directory is u32 count at byte 4, directory end at byte 8,
 * and (u32 fileOffset, u32 fileSize, u32 pathBytes, path) entries from byte 16
 * with absolute offsets — the wakextract.swift format. Entries are stored raw. */
static char *rt_read_materials_xml(size_t *outLen) {
    char *b = rt_read_file("data/materials.xml", outLen);
    if (b) return b;
    size_t wlen = 0;
    char *wak = rt_read_file("data/data.wak", &wlen);
    if (!wak || wlen < 16) { free(wak); return NULL; }
    uint32_t count = rt_le32(wak, 4);
    size_t cursor = 16;
    for (uint32_t i = 0; i < count; i++) {
        if (cursor + 12 > wlen) break;
        uint32_t start = rt_le32(wak, cursor), length = rt_le32(wak, cursor + 4);
        uint32_t pathLen = rt_le32(wak, cursor + 8);
        cursor += 12;
        if (cursor + pathLen > wlen || start + length > wlen) break;
        char path[160];
        size_t pl = pathLen < sizeof path - 1 ? pathLen : sizeof path - 1;
        memcpy(path, wak + cursor, pl);
        path[pl] = 0;
        cursor += pathLen;
        if (!strcmp(path, "data/materials.xml")) {
            char *out = malloc((size_t) length + 1);
            if (!out) break;
            memcpy(out, wak + start, length);
            out[length] = 0;
            free(wak);
            *outLen = length;
            return out;
        }
    }
    free(wak);
    return NULL;
}

static int parse_materials(void) {
    size_t len = 0;
    char *buf = rt_read_materials_xml(&len);
    if (!buf) return 0;
    enum { CAP0 = 1024 };
    int cap = CAP0, idx = 0;
    S.names = calloc((size_t) cap, sizeof(char *));
    S.parentNames = calloc((size_t) cap, sizeof(char *));
    S.parent = calloc((size_t) cap, sizeof(int));
    S.xdens = calloc((size_t) cap, sizeof(float));
    int *kinds = malloc((size_t) cap * sizeof(int));  /* 0 = CellData, 1 = CellDataChild */
    if (!S.names || !S.parentNames || !S.parent || !S.xdens || !kinds) return 0;
    for (int i = 0; i < cap; i++) { S.parent[i] = -1; S.xdens[i] = NAN; }
    const char *p = buf, *end = buf + len;
    while (p < end) {
        const char *lt = memchr(p, '<', (size_t) (end - p));
        if (!lt) break;
        p = lt;
        if (end - p >= 9 && !memcmp(p, "<CellData", 9)) {
            const char *after = p + 9;
            int child = after < end && ((*after >= 'A' && *after <= 'Z') || (*after >= 'a' && *after <= 'z'));
            int real = child || (after < end && (*after == ' ' || *after == '\t' || *after == '\n' ||
                                                 *after == '\r' || *after == '>'));
            if (real) {
                const char *tagEnd = memchr(p, '>', (size_t) (end - p));
                if (!tagEnd) break;
                const char *v, *ve;
                if (rt_find_attr(p, tagEnd, "name", &v, &ve)) {
                    char nm[64];
                    size_t nl = (size_t) (ve - v);
                    if (nl > 63) nl = 63;
                    memcpy(nm, v, nl);
                    nm[nl] = 0;
                    if (idx == cap) { /* generous headroom; never seen past 469 */
                        cap *= 2;
                        S.names = realloc(S.names, (size_t) cap * sizeof(char *));
                        S.parentNames = realloc(S.parentNames, (size_t) cap * sizeof(char *));
                        S.parent = realloc(S.parent, (size_t) cap * sizeof(int));
                        S.xdens = realloc(S.xdens, (size_t) cap * sizeof(float));
                        kinds = realloc(kinds, (size_t) cap * sizeof(int));
                        for (int i = idx; i < cap; i++) { S.parent[i] = -1; S.xdens[i] = NAN; }
                    }
                    S.names[idx] = strdup(nm);
                    kinds[idx] = child;
                    /* the child attribute is _parent (the parent tag's own chain
                     * is absent); rt_find_attr's whitespace boundary keeps it from
                     * matching anything else */
                    if (rt_find_attr(p, tagEnd, "_parent", &v, &ve)) {
                        char pn[64];
                        size_t pnlen = (size_t) (ve - v);
                        if (pnlen > 63) pnlen = 63;
                        memcpy(pn, v, pnlen);
                        pn[pnlen] = 0;
                        S.parentNames[idx] = strdup(pn);
                    }
                    if (rt_find_attr(p, tagEnd, "density", &v, &ve))
                        S.xdens[idx] = (float) strtod(v, NULL);
                    idx++;
                }
                p = tagEnd + 1;
                continue;
            }
        }
        p++;
    }
    free(buf);
    /* The live id space is NOT the document order: the census (this module,
     * census-run*.txt) refuted it and established the two-pass registration —
     * ids 0..223 = CellData in document order (id 5/8/34/116/135/140/158 ==
     * sand_static/rock_static/wood_static/soil/gold/coal/grass, exact density
     * matches 10/10/11/6/9/6/6), ids 224..468 = CellDataChild in REVERSE
     * document order (a prepend-style registration). 37 of the 39 census ids
     * match the inherited XML density exactly; the two exceptions have a
     * mechanism: id 203 (rock_box2d — the name also exists as a child entry
     * under aluminium; the loader's overwrite leaves the child's density 8)
     * and id 319 (meat_cursed_dry — a grandchild registered before its parent,
     * which falls back to the default density 10). */
    {
        char **onames = S.names, **opar = S.parentNames;
        float *odens = S.xdens;
        S.names = malloc((size_t) idx * sizeof(char *));
        S.parentNames = malloc((size_t) idx * sizeof(char *));
        S.xdens = malloc((size_t) idx * sizeof(float));
        if (S.names && S.parentNames && S.xdens) {
            int w = 0;
            for (int i = 0; i < idx; i++)           /* CellData: document order */
                if (kinds[i] == 0) {
                    S.names[w] = onames[i];
                    S.parentNames[w] = opar[i];
                    S.xdens[w] = odens[i];
                    w++;
                }
            for (int i = idx - 1; i >= 0; i--)      /* CellDataChild: REVERSE document order */
                if (kinds[i] == 1) {
                    S.names[w] = onames[i];
                    S.parentNames[w] = opar[i];
                    S.xdens[w] = odens[i];
                    w++;
                }
            free(onames); free(opar); free(odens);
        }
    }
    free(kinds);
    S.nmat = idx;
    /* TWO passes: resolve every parent first, then inherit densities — a child's
     * parent can carry a HIGHER id than the child (the reversed children block),
     * so a single ascending pass would see unresolved parents and NaN out. */
    for (int i = 0; i < idx; i++)
        if (S.parentNames[i]) S.parent[i] = rt_name_idx(S.parentNames[i]);
    for (int i = 0; i < idx; i++)
        if (!isfinite(S.xdens[i])) S.xdens[i] = rt_inherited_dens(S.parent[i], 0);
    S.dens = malloc((size_t) (idx > 0 ? idx : 1) * sizeof(float));
    if (!S.dens) return 0;
    for (int i = 0; i < idx; i++) S.dens[i] = rt_ca_of(i);
    return idx > 0;
}

/* ---- records -------------------------------------------------------------- */

static uint64_t rt_fnv1a(const float *g, size_t n) {
    uint64_t h = 1469598103934665603ull;
    const unsigned char *b = (const unsigned char *) g;
    for (size_t k = 0; k < n * 4; k++) h = (h ^ b[k]) * 1099511628211ull;
    return h;
}

static void rt_write_artifact(void) {
    if (!S.artifact || !S.gpu || !S.runs) return;
    int W = gsim_gpu_w(S.gpu), H = gsim_gpu_h(S.gpu);
    const float *res = gsim_gpu_result(S.gpu);
    if (!res) return;
    if (!gsim_write_ppm(S.artifact, res, W, H)) {
        if (!S.artifactLogged) {
            S.artifactLogged = 1;
            fprintf(stderr, "[gsimrt] artifact write failed: %s\n", S.artifact);
        }
        return;
    }
    if (!S.artifactLogged) {
        S.artifactLogged = 1;
        fprintf(stderr, "[gsimrt] artifact held: %s (%dx%d)\n", S.artifact, W, H);
    }
}

/* ---- the boundary hook ---------------------------------------------------- */

void gsimrt_frame(void) {
    if (!S.on) return;
    S.swaps++;

    /* The gate the trace proved: streaming quiescent at the swap boundary.
     * The frame's own jobs (checkerboard workers, world-bg, save/delete) join
     * inside the frame — active=000 at every sampled swap across the trace —
     * and nothing enqueues during the swap call itself, so pending==0 here
     * means no writer can touch the grid until the read finishes. */
    if (rd32_acq(RT_SIM_PENDING)) return skip(SKIP_PENDING);

    uint32_t singleton = rd32(RT_SIM_SINGLETON);
    if (!singleton) return skip(SKIP_NOWORLD);
    uint32_t world = rd32(singleton + RT_SIM_OWNER_OFF);
    if (!world || rd32(world) != RT_SIM_VTABLE || rd32(RT_SIM_VTABLE + 0xc) != RT_SIM_GETGRID)
        return skip(SKIP_ROOT);
    uint32_t grid = world + RT_SIM_GRID_OFF;
    uint32_t table = rd32(grid + 8);
    if (!table) return skip(SKIP_NOTABLE);

    /* Pass 1: the resident chunks' bounding box — the SMALLEST enclosing arc
     * per axis on the wrapped 512-wide index space (largest-gap method), so a
     * set straddling the 511->0 world wrap measures its true width. Table
     * index = ((chunkY-256)&511)<<9 | ((chunkX-256)&511); signed chunk coord
     * = index-256 (the lookup fn 0089c0d0 confirms both). Wider than the cap
     * per side -> honest skip, never a tear. The trace-save world is several
     * disconnected explored clusters (world_*_-3584..512.png_petri), so the
     * cap is generous (default 10 chunks/side) and the skip diagnostics print
     * the true arcs. */
    uint64_t xbits[8] = {0}, ybits[8] = {0};
    unsigned nchunks = 0;
    for (unsigned i = 0; i < RT_SIM_SLOTS; i++) {
        if (!rd32(table + 4 * i)) continue;
        nchunks++;
        unsigned cx = i & 511, cy = i >> 9;
        xbits[cx >> 6] |= 1ull << (cx & 63);
        ybits[cy >> 6] |= 1ull << (cy & 63);
    }
    if (!nchunks) return skip(SKIP_EMPTY);
    int startX, startY;
    int arcX = rt_arc(xbits, &startX), arcY = rt_arc(ybits, &startY);
    if (arcX > S.capChunks || arcY > S.capChunks) {
        skip(SKIP_BBOX);
        unsigned long long nb = S.skipped[SKIP_BBOX];
        if (nb <= 3 || nb % 1000 == 0) {
            fprintf(stderr, "[gsimrt] bbox %dx%d chunks (cap %d) over %u resident:",
                    arcX, arcY, S.capChunks, nchunks);
            int shown = 0;
            for (unsigned i = 0; i < RT_SIM_SLOTS && shown < 16; i++) {
                if (!rd32(table + 4 * i)) continue;
                fprintf(stderr, " (%d,%d)", (int) (i & 511) - 256, (int) (i >> 9) - 256);
                shown++;
            }
            fprintf(stderr, "\n");
        }
        return;
    }
    int W = arcX * 512, H = arcY * 512;
    int ox = (startX - 256) * 512, oy = (startY - 256) * 512;  // true pixel origin, signed

    /* Pass 2: project the field. Empty slot = air; occupied cell -> material
     * -> id -> family density. Unresolvable cells freeze at 3 and are counted. */
    if (!S.field || S.fw != W || S.fh != H) {
        free(S.field);
        S.field = malloc((size_t) W * H * sizeof(float));
        if (!S.field) { S.fw = S.fh = 0; return skip(SKIP_ALLOC); }
        S.fw = W, S.fh = H;
    }
    memset(S.field, 0, (size_t) W * H * sizeof(float));
    unsigned occupied = 0;
    int badMat = 0, badId = 0, badSlots = 0;
    double mass = 0;
    /* Census snapshot frames: the first run and every milestone run — fresh
     * arrays each time, so the dump is one frame's world. */
    int census = S.runs == 0 || (S.runs + 1) % RT_SIM_MILESTONE == 0;
    if (census) {
        free(S.cenCount); free(S.cenDens);
        S.cenCount = calloc((size_t) S.nmat, sizeof(unsigned long long));
        S.cenDens = calloc((size_t) S.nmat, sizeof(float));
        S.cenMatch = S.cenTotal = 0;
        if (!S.cenCount || !S.cenDens) census = 0;
    }
    for (unsigned i = 0; i < RT_SIM_SLOTS; i++) {
        uint32_t chunk = rd32(table + 4 * i);
        if (!chunk) continue;
        uint32_t slots = rd32(chunk);
        if (!slots) { badSlots++; continue; }
        unsigned cx = i & 511, cy = i >> 9;
        int baseX = (((int) cx - startX) & 511) * 512;
        int baseY = (((int) cy - startY) & 511) * 512;
        for (unsigned j = 0; j < RT_SIM_SLOTS; j++) {
            uint32_t cell = rd32(slots + 4 * j);
            if (!cell) continue;
            occupied++;
            uint32_t mat = rd32(cell + RT_SIM_CELL_MAT);
            float d = 3.0f;
            if (!mat) {
                badMat++;
            } else {
                unsigned id = rd16(mat + RT_SIM_MAT_ID);
                if (id >= (unsigned) S.nmat) {
                    badId++;
                } else {
                    d = S.dens[id];
                    if (census) {
                        float ld = rdf32(mat + RT_SIM_MAT_DENS);
                        S.cenCount[id]++;
                        S.cenDens[id] = ld;
                        S.cenTotal++;
                        float xd = S.xdens[id];
                        if (isfinite(xd) && fabsf(ld - xd) < 0.01f) S.cenMatch++;
                    }
                }
            }
            mass += d;
            S.field[(size_t) (baseY + (int) (j >> 9)) * W + (baseX + (int) (j & 511))] = d;
        }
    }

    if (census && S.cenCount) {
        fprintf(stderr, "[gsimrt] census: %u occupied, bad-mat=%d bad-id=%d null-slots=%d, "
                        "density-match %llu/%llu\n",
                occupied, badMat, badId, badSlots, S.cenMatch, S.cenTotal);
        /* top 12 ids by count, with the live/XML density pair */
        int used[12];
        for (int t = 0; t < 12; t++) {
            int best = -1;
            unsigned long long bn = 0;
            for (int i = 0; i < S.nmat; i++) {
                int seen = 0;
                for (int u = 0; u < t; u++) if (used[u] == i) { seen = 1; break; }
                if (!seen && S.cenCount[i] > bn) { bn = S.cenCount[i]; best = i; }
            }
            used[t] = best;
            if (best < 0 || !bn) break;
            fprintf(stderr, "[gsimrt] census id=%d n=%llu live=%.4g xml=%s/%.4g\n",
                    best, S.cenCount[best], S.cenDens[best], S.names[best],
                    isfinite(S.xdens[best]) ? S.xdens[best] : -1.0f);
        }
        rt_census_dump(S.runs + 1);
    }

    /* The cached sim: one pipeline per process (gsim.m), buffers per size. */
    if (!S.gpu || gsim_gpu_w(S.gpu) != W || gsim_gpu_h(S.gpu) != H) {
        gsim_gpu_destroy(S.gpu);
        S.gpu = NULL;
        S.gpu = gsim_gpu_create(S.dev, W, H);
        if (!S.gpu) return skip(SKIP_GPUCREATE);
        fprintf(stderr, "[gsimrt] sim created %dx%d over %u chunks\n", W, H, nchunks);
    }
    double t0 = rt_now_ms();
    if (gsim_gpu_run(S.gpu, S.field, (int) S.passes)) return skip(SKIP_GPURUN);
    double gpuMs = gsim_gpu_last_ms(S.gpu);
    S.runs++;

    if (S.runs == 1 || S.runs % RT_SIM_MILESTONE == 0) {
        const float *res = gsim_gpu_result(S.gpu);
        const unsigned char *wk = gsim_gpu_wake(S.gpu);
        size_t n = (size_t) W * H;
        unsigned awake = 0;
        double rmass = 0;
        for (size_t k = 0; k < n; k++) { awake += wk[k]; rmass += res[k]; }
        fprintf(stderr, "[gsimrt] run #%llu swap=%llu root=%08x chunks=%u origin=(%d,%d) "
                        "extent=%dx%d occupied=%u mass=%.1f gpu=%.2fms total=%.2fms "
                        "resmass=%.1f hash=%016llx awake=%u\n",
                S.runs, S.swaps, grid, nchunks, ox, oy, W, H, occupied, mass,
                gpuMs, rt_now_ms() - t0, rmass,
                (unsigned long long) rt_fnv1a(res, n), awake);
        rt_write_artifact();
    }
}

/* ---- init / finish --------------------------------------------------------- */

void gsimrt_init(void) {
    const char *e = getenv("NOITAFORGE_SIM");
    if (!e || !*e || !strcmp(e, "off")) {
        fprintf(stderr, "[gsimrt] NOITAFORGE_SIM=%s: guest sim in charge\n", (!e || !*e) ? "(unset)" : e);
        S.on = 0;
        return;
    }
    if (strcmp(e, "gpu")) {
        fprintf(stderr, "[gsimrt] NOITAFORGE_SIM=%s unknown (want gpu|off): guest sim (fail-closed)\n", e);
        S.on = 0;
        return;
    }
    long p = 60;
    const char *pe = getenv("NOITAFORGE_SIM_PASSES");
    if (pe && *pe) p = atol(pe);
    if (p < 1 || p > 100000) p = 60;
    S.passes = p;
    long cc = 10;  // chunks per side; the trace-save world spans 7x9 clusters
    const char *ce = getenv("NOITAFORGE_SIM_CAP");
    if (ce && *ce) cc = atol(ce);
    if (cc < 1 || cc > 64) cc = 10;
    S.capChunks = (int) cc;
    if (!parse_materials()) {
        fprintf(stderr, "[gsimrt] materials unreadable (data/materials.xml or data/data.wak): guest sim (fail-closed)\n");
        S.on = 0;
        return;
    }
    S.dev = MTLCreateSystemDefaultDevice();
    if (!S.dev) {
        fprintf(stderr, "[gsimrt] no Metal device: guest sim (fail-closed)\n");
        S.on = 0;
        return;
    }
    const char *ae = getenv("NOITAFORGE_SIM_ARTIFACT");
    if (ae && *ae) {
        S.artifact = ae;
    } else {
        static char buf[4096];
        const char *root = getenv("NOITAFORGE_ROOT");
        if (root && *root) snprintf(buf, sizeof buf, "%s/build/gpu-sim/inframe-live-sim.ppm", root);
        else snprintf(buf, sizeof buf, "build/gpu-sim/inframe-live-sim.ppm");
        S.artifact = buf;
    }
    /* census tables land beside the artifact */
    S.censusDir = strdup(S.artifact);
    char *slash = S.censusDir ? strrchr(S.censusDir, '/') : NULL;
    if (slash) *slash = 0;
    else { free(S.censusDir); S.censusDir = strdup("."); }
    S.on = 1;
    /* the guest quit exits via CRT exit() inside guest code, bypassing the
     * post-entry finish (the lift-ga precedent): atexit covers it; the once
     * guard below makes the two paths idempotent */
    atexit(gsimrt_finish);
    fprintf(stderr, "[gsimrt] init mode=gpu passes=%ld materials=%d cap=%dchunks artifact=%s\n",
            S.passes, S.nmat, S.capChunks, S.artifact);
}

void gsimrt_finish(void) {
    if (!S.on) return;
    rt_write_artifact();
    unsigned long long skipTotal = 0;
    char reasons[512];
    size_t ro = 0;
    for (int i = 0; i < SKIP_COUNT; i++) {
        skipTotal += S.skipped[i];
        if (S.skipped[i] && (size_t) ro < sizeof reasons - 48)
            ro += (size_t) snprintf(reasons + ro, sizeof reasons - ro, "%s%s=%llu",
                                    i ? " " : "", skipNames[i], S.skipped[i]);
    }
    fprintf(stderr, "[gsimrt] finish runs=%llu swaps=%llu skipped=%llu%s%s%s artifact=%s\n",
            S.runs, S.swaps, skipTotal, reasons[0] ? " [" : "", reasons,
            reasons[0] ? "]" : "", S.artifact ? S.artifact : "-");
    gsim_gpu_destroy(S.gpu);
    S.gpu = NULL;
    free(S.field);
    S.field = NULL, S.fw = S.fh = 0;
    for (int i = 0; i < S.nmat; i++) { free(S.names[i]); free(S.parentNames[i]); }
    free(S.names), free(S.parentNames), free(S.parent), free(S.xdens), free(S.dens);
    free(S.censusDir);
    S.censusDir = NULL;
    free(S.cenCount), free(S.cenDens);
    S.names = NULL, S.parentNames = NULL, S.parent = NULL, S.xdens = NULL, S.dens = NULL;
    S.cenCount = NULL, S.cenDens = NULL;
    S.on = 0;  /* once-guard: the post-entry call and the atexit call are the same finish */
}
