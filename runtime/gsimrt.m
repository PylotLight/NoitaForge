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
 *      first run, every 600 runs, and at exit;
 *   5. WRITES IT BACK (Slice B; NOITAFORGE_SIM_WRITEBACK=on|gpu opts in —
 *      `gpu` alone stays hold-only): the kernel records every pass's accepted
 *      moves (the Mv record + the sparse mover lists); this module snapshots
 *      the slot table during the projection, preflights the move log against
 *      the live grid (phase A — a full re-read of the window + per-event
 *      identity/material/vtable checks, before the first store), then replays
 *      it (phase B) through the guest's own vtable slots — position setters
 *      (removal on a false AL), the dirty-region merge, the counter decrement
 *      and the weighted accumulators (liquid movers only) — on the THREADED
 *      world receiver, so the live world changes. The replayed table's
 *      checksum is the prediction; the next frame's grid checksum must equal
 *      it slot-for-slot unless the guest sim moved cells since (the
 *      idle-swap assertion, extended). Full detail: inframe-re.md Outcome 5.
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
#include "proc.h"
#include "host.h"
#include "gsimrt.h"

/* ---- engine hook-facing entries (poc/gpu-sim/gsim.m, GSIM_LIB build) ---- */
typedef struct GsimGpu GsimGpu;
extern GsimGpu *gsim_gpu_create(id<MTLDevice> dev, int w, int h, int rec);
extern int gsim_gpu_run(GsimGpu *g, const float *density, int passes);
extern const float *gsim_gpu_result(const GsimGpu *g);
extern const unsigned char *gsim_gpu_wake(const GsimGpu *g);
extern const unsigned char *gsim_gpu_mv(const GsimGpu *g);   /* the per-pass move records (rec sims) */
extern const uint32_t *gsim_gpu_ev_counts(const GsimGpu *g); /* per-pass mover counts (sparse) */
extern const uint64_t *gsim_gpu_ev_list(const GsimGpu *g);   /* per-pass mover entries (sparse) */
extern int gsim_gpu_w(const GsimGpu *g);
extern int gsim_gpu_h(const GsimGpu *g);
extern double gsim_gpu_last_ms(const GsimGpu *g);
extern int gsim_kernel_version(void);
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

/* Slice B's writeback targets (steam-grid-re.md's liquid move contract):
 * vtable entries are 4-byte slots (slot N at +4N), thiscall ecx = self. */
#define RT_SIM_VT_SETPOS  0x4cu       /* cell vtable slot 19: set_position(x, y) -> al */
#define RT_SIM_VT_MFLAG   0x64u       /* cell vtable slot 25: the mover flag (material byte +160) */
#define RT_SIM_VT_WDIRTY  0x14u       /* world vtable slot 5: the dirty-rect merge (x, y, flag) */
#define RT_SIM_VT_WREM    0x48u       /* world vtable slot 18: the removed-cell handoff */
#define RT_SIM_CELL_CNT   0x21u       /* the movement counter byte (decremented per move) */
#define RT_SIM_CELL_REM   0x24u       /* the remaining-movement float */
#define RT_SIM_REM_CONST  0x01053780u /* the remaining-movement threshold constant */
#define RT_SIM_W_ACC1     0x08u       /* accumulator group 1 (x, y, weight, count) */
#define RT_SIM_W_ACC2     0x128u      /* accumulator group 2 (x, y, weight, count) */
#define RT_SIM_WB_VERSION 1           /* the snapshot/log format (this module) */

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
    const char *dumpPath;       /* NOITAFORGE_SIM_DUMP: the first wb run's scene */
    int dumped;
    int traceCell;              /* NOITAFORGE_SIM_TRACE_CELL: walk-event trace */
    char *censusDir;        /* where census-run*.txt land (artifact's dir) */
    /* records */
    unsigned long long swaps, runs;
    unsigned long long skipped[SKIP_COUNT];
    int artifactLogged;
    /* census snapshot (first run + every milestone run) */
    unsigned long long *cenCount;
    float *cenDens;
    unsigned long long cenMatch, cenTotal;
    /* writeback (Slice B) */
    int wb;                 /* effective: the env said on AND the tables exist */
    int wbLogged;           /* the degrade/first-record log fired */
    uint32_t *snap;         /* the cell pointer per raster slot (the versioned snapshot) */
    uint32_t *snapMat;      /* the material pointer per raster slot (same snapshot) */
    uint32_t *matRun;       /* the running expected materials (the replay's twin) */
    uint32_t *replay;       /* the prediction: the replayed table (running state) */
    uint32_t *prevPredict;  /* the last writeback's final table (the idle-swap delta) */
    uint32_t *slotBase;     /* the resident chunks' slot-array bases (RT_SIM_SLOTS) */
    uint32_t *chunkSnap;    /* the chunk table at snapshot time (RT_SIM_SLOTS) */
    uint32_t *evBuf;        /* the materialised event list (src, dst pairs) */
    unsigned evCap, evCount;
    unsigned evPassStart[1025];  /* the event count at each pass boundary */
    uint32_t tworld;        /* the threaded world (the writeback receiver) */
    int twLogged;
    int twDbg;
    unsigned long long predSum;   /* the predicted grid checksum */
    int predValid;                /* a writeback prediction awaits the next frame */
    int predArcX, predArcY, predStartX, predStartY;  /* the prediction's scope */
    unsigned predNchunks;
    unsigned long long wbEvents, wbApplied, wbRemovals, wbHoles;
    unsigned long long wbVerifyFails, wbMvFails, wbSparseFails, wbOverflow;
    unsigned long long wbUnsupported, wbMatFails, wbMidFails;
    double wbMs;                  /* the last writeback's cost (the run record) */
} S;

/* The kernel's sparse-list capacity (gsim.m: EvList[pass * GSIM_EV_CAP]). */
#define GSIM_EV_CAP 65536u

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

/* ---- writeback helpers (Slice B) ------------------------------------------ */

/* The opposite move direction: a head-on (mutual) pair's two records point at
 * each other — that detection is what makes the pair ONE exchange event. */
static int rt_opp(int m) {
    return m == 1 ? 4 : m == 4 ? 1 : m == 2 ? 3 : 2;
}

/* The sparse list's raster-order sort key: the entry's low 40 bits (the cell
 * index — one mover per cell, so the index alone is a total order; the
 * direction byte must not leak into the comparison). */
static int rt_cmp_ev(const void *a, const void *b) {
    uint64_t x = *(const uint64_t *) a & 0xFFFFFFFFFFull;
    uint64_t y = *(const uint64_t *) b & 0xFFFFFFFFFFull;
    return (x > y) - (x < y);
}

/* Cell-vtable classification (REVIEW-Astra §3.1/§3.3): the mover's vtable
 * slots 19/21 prove the setter AND the field layout. Liquid: set_position
 * 0070cd80 (stores +18/+1c, notifies via +3c, returns true), slot 21 marker
 * 0070c6e0, mover flag 0070b110 (the material byte, in AL). Gas: set_position
 * 0070ab80 (stores +20/+24, returns true), slot 21 marker 00709fc0. Fire
 * (CFireCell, inframe-re.md: 010096e0): set_position 0070a480 (stores
 * +18/+1c, returns true), slot 21 marker 00709fc0, mover flag 004abfb0
 * (xor al,al; ret — ALWAYS zero, so the dirty merge's third argument is 1).
 * An unknown vtable holds the batch — the CA density is NOT permission to
 * write liquid +21/+24. */
#define RT_SIM_SETPOS_LIQUID 0x0070cd80u
#define RT_SIM_SETPOS_GAS    0x0070ab80u
#define RT_SIM_SETPOS_FIRE   0x0070a480u
#define RT_SIM_VT_M21_OFF    0x54u    /* vtable slot 21 */
#define RT_SIM_VT_LIQUID_M21 0x0070c6e0u
#define RT_SIM_VT_GAS_M21    0x00709fc0u
enum { VTK_UNKNOWN = 0, VTK_LIQUID, VTK_GAS, VTK_FIRE };
static struct { uint32_t vt; int kind; } rt_vtCache[16];

static int rt_vt_kind(uint32_t vt) {
    for (int i = 0; i < 16; i++)
        if (rt_vtCache[i].vt == vt) return rt_vtCache[i].kind;
    int kind = VTK_UNKNOWN;
    uint32_t setpos = rd32(vt + RT_SIM_VT_SETPOS);
    uint32_t m21 = rd32(vt + RT_SIM_VT_M21_OFF);
    if (setpos == RT_SIM_SETPOS_LIQUID && m21 == RT_SIM_VT_LIQUID_M21) kind = VTK_LIQUID;
    else if (setpos == RT_SIM_SETPOS_GAS && m21 == RT_SIM_VT_GAS_M21) kind = VTK_GAS;
    else if (setpos == RT_SIM_SETPOS_FIRE && m21 == RT_SIM_VT_GAS_M21) kind = VTK_FIRE;
    for (int i = 0; i < 16; i++)
        if (!rt_vtCache[i].vt) { rt_vtCache[i].vt = vt; rt_vtCache[i].kind = kind; break; }
    return kind;
}

static int rt_coord_off(int kind) { return kind == VTK_GAS ? 0x20 : 0x18; }

/* The move context's world (REVIEW-Astra §3.1): the observed 0070cc00
 * receiver is the THREADED world (vtable 01017b24: grid +0c 007222b0, dirty
 * +14 0072b080, removal +48 0072b320) — not the main world the frame
 * resolves (010013bc). Find it among the singleton's/main world's fields: a
 * pointer to a vtable-01017b24 object whose getgrid returns the SAME grid
 * table the projection reads. 0 = unproven (the writeback holds). */
#define RT_SIM_TWTABLE   0x01017b24u
#define RT_SIM_TW_GETGRID 0x007222b0u

/* A field value that could be a guest object pointer. The scan dereferences
 * it, and two value classes fault or mislead: the very top of the 4 GiB
 * window (0xFFFFFFFF — a word read there crosses the mapping's end; a -1
 * sentinel is not an object) and the whole thread-stack slot region (its
 * PROT_NONE guards fault — the observed guard sat at STACKS_LO+0x4000, not
 * at a slot boundary — and a stack pointer never heads a vtable; objects
 * live on the heap). */
static int rt_plausible(uint32_t p) {
    if (p < 0x10000u || p >= 0xC0000000u) return 0;
    if (p >= STACKS_LO && p < STACKS_LO + MAX_THREADS * STACK_SLOT) return 0;
    return 1;
}

static uint32_t rt_find_tworld(uint32_t singleton, uint32_t mainWorld, uint32_t table) {
    /* The threaded world is NOT in the singleton's or main world's own
     * fields (probed): it lives behind the threaded driver, which the main
     * world stores at +0x5d0 (inframe-re.md: 00718655 stores its driver in
     * [world+5d0]). Scan: singleton, main world, then the driver object. */
    for (int pass = 0; pass < 3; pass++) {
        uint32_t obj, span;
        if (pass == 0) { obj = singleton; span = 0x100; }
        else if (pass == 1) { obj = mainWorld; span = 0x2000; }
        else {
            uint32_t drv = rd32(mainWorld + 0x5d0);
            if (!rt_plausible(drv)) continue;
            if (!S.twDbg) {
                S.twDbg = 1;
                fprintf(stderr, "[gsimrt] wb driver probe: [%08x+5d0]=%08x vtable=%08x "
                                "(table=%08x)\n", mainWorld, drv, rd32(drv), table);
            }
            /* the driver might BE the threaded world: test it directly */
            uint32_t p = drv, vt = rd32(p);
            if (vt == RT_SIM_TWTABLE && rd32(vt + 0xc) == RT_SIM_TW_GETGRID) {
                uint32_t g = rd32(p + 0x45c);
                if (rt_plausible(g) && rd32(g + 8) == table) return p;
            }
            obj = drv; span = 0x400;
        }
        for (uint32_t off = 0; off < span; off += 4) {
            uint32_t p = rd32(obj + off);
            if (!rt_plausible(p)) continue;
            uint32_t vt = rd32(p);
            if (vt != RT_SIM_TWTABLE) continue;
            if (rd32(vt + 0xc) != RT_SIM_TW_GETGRID) continue;
            /* GridWorldThreaded@grid returns [ecx+45c]: the grid is BEHIND a
             * pointer (unlike the main world's embedded grid) — the table is
             * [grid+8]. */
            uint32_t g = rd32(p + 0x45c);
            fprintf(stderr, "[gsimrt] wb receiver candidate: %08x at [%08x+%03x] "
                            "grid=%08x table=%08x grid+8=%08x\n",
                    p, obj, off, g, table, rt_plausible(g) ? rd32(g + 8) : 0);
            if (!rt_plausible(g) || rd32(g + 8) != table) continue;
            return p;
        }
    }
    /* Last resort: the whole guest memory, one-shot. Find every object whose
     * first word is the threaded vtable, and keep the one whose grid is OURS.
     * The window has PROT_NONE holes (the thread-stack guards at STACKS_LO):
     * skip the known guard slots, never fault. (A code immediate can equal
     * the vtable value — the grid check below filters those.) */
    {
        const u32u *m = (const u32u *)MEM;
        unsigned found = 0;
        for (size_t k = 0; k < (size_t)1 << 30; k++) {
            uint32_t a = (uint32_t)(k * 4);
            /* the thread-stack slot region holds PROT_NONE guards at offsets
             * this scan must not assume (the observed guard sat at
             * STACKS_LO+0x4000): skip the whole region — objects are heap. */
            if (a >= STACKS_LO && a < STACKS_LO + MAX_THREADS * STACK_SLOT) continue;
            if (m[k] != RT_SIM_TWTABLE) continue;
            uint32_t p = a;
            /* the grid is BEHIND the +0x45c pointer (getgrid returns
             * [ecx+45c]): the table is [grid+8] */
            uint32_t g = rd32(p + 0x45c);
            if (++found <= 6)
                fprintf(stderr, "[gsimrt] wb memscan: vtable-01017b24 word at %08x "
                                "grid=%08x grid+8=%08x (table=%08x)\n",
                        p, g, g ? rd32(g + 8) : 0, table);
            if (g && rd32(g + 8) == table) return p;
        }
        if (!found)
            fprintf(stderr, "[gsimrt] wb memscan: no vtable-01017b24 word in guest "
                            "memory\n");
    }
    return 0;
}

/* The guest's own thiscall: ecx = self, stack args, eax out. call_guest
 * restores the caller-saved registers; the lifted guest functions read the
 * CPU struct directly — the same dispatch the guest's indirect calls use. */
static uint32_t rt_thiscall(CPU *c, uint32_t fn, uint32_t self,
                            const uint32_t *args, int nargs) {
    if (!fn) return 0;
    c->ecx = self;
    return call_guest(c, fn, nargs, args);
}

/* cell vtable slot 19: set_position(x, y) -> al. The observed liquid setter
 * (0070cd80) stores +18/+1c and returns true; the gas setter (0070ab80)
 * stores +20/+24 and returns true; other types' setters are unclassified —
 * the guest call IS the contract (steam-grid-re.md's writeback section). */
static uint32_t rt_setpos(CPU *c, uint32_t cell, int x, int y) {
    uint32_t args[2] = { (uint32_t) x, (uint32_t) y };
    return rt_thiscall(c, rd32(rd32(cell) + RT_SIM_VT_SETPOS), cell, args, 2);
}

/* raster slot -> the guest slot-array address (the projection's inverse: the
 * bbox arc's start chunk maps the field origin; a hole reads 0). */
/* The field width's log2 when W is a power of two (the sim width is always
 * a multiple of 512; 512/1024/2048... the common cases): slot addressing
 * costs four integer divisions per event otherwise. -1 = general path. Set
 * once per writeback (the extent is fixed within a run). */
static int rt_lgW = -1;

static uint32_t rt_slot_addr(int idx, int W, int startX, int startY) {
    int fx, fy;
    if (rt_lgW >= 0) { fx = idx & (W - 1); fy = idx >> rt_lgW; }
    else { fx = idx % W; fy = idx / W; }
    int cx = startX + fx / 512;
    int cy = startY + fy / 512;
    unsigned tidx = (unsigned) ((cy & 511) << 9) | (unsigned) (cx & 511);
    uint32_t base = S.slotBase[tidx];
    if (!base) return 0;
    return base + 4u * (unsigned) ((fy % 512) * 512 + (fx % 512));
}

/* The 1-entry cell memo for the phase-A walk: chain events revisit the same
 * mover/displaced cell within a pass (the "moves twice" semantics), and the
 * walk is READ-ONLY (the exclusive window holds — no guest call between
 * events), so a memo cannot go stale mid-walk. Fills the vtable + material
 * reads that otherwise miss cache per event. */
static uint32_t rt_memoCell, rt_memoVT, rt_memoMat;
static void rt_cell_probe(uint32_t cell, uint32_t *vt, uint32_t *mat) {
    if (cell == rt_memoCell) { *vt = rt_memoVT; *mat = rt_memoMat; return; }
    *vt = rd32(cell);
    *mat = rd32(cell + RT_SIM_CELL_MAT);
    rt_memoCell = cell; rt_memoVT = *vt; rt_memoMat = *mat;
}

/* The grid checksum: FNV-1a over the raster-ordered slot pointers (u32 steps)
 * — the idle-swap assertion's hash, this module's own scope: every raster
 * slot of the field, occupied or not. */
static uint64_t rt_grid_sum(const uint32_t *snap, size_t n) {
    uint64_t h = 1469598103934665603ull;
    for (size_t k = 0; k < n; k++) { h ^= snap[k]; h *= 1099511628211ull; }
    return h;
}

/* The projection's per-cell density (the reproject check's mirror). */
static float rt_cell_dens(uint32_t cell) {
    uint32_t mat = rd32(cell + RT_SIM_CELL_MAT);
    if (!mat) return 3.0f;
    unsigned id = rd16(mat + RT_SIM_MAT_ID);
    if (id >= (unsigned) S.nmat) return 3.0f;
    return S.dens[id];
}

/* ---- the writeback (Slice B) ------------------------------------------------
 * Replay the move log against the snapshot and land the sim's permutation on
 * the live cell objects, inside the same exclusive window the read took (the
 * swap call enqueues nothing; the trace proved the window holds until the
 * read finishes — and the write is part of that read's frame). The receiver
 * is the THREADED world (REVIEW-Astra §3.1): the observed 0070cc00 move
 * context — its vtable's slot 5 (dirty rect), slot 18 (removal) and its
 * +08/+128 accumulator groups are what the guest's own moves touch.
 *
 * Phase A validates BEFORE the first store: the live grid must be
 * byte-identical to the snapshot (a full re-read of the resident slots — the
 * exclusive window) and the chunk table unchanged; then every event is
 * prefetched read-only: the cell at each position must still be the expected
 * one, with its material and a PROVEN vtable (a recreated cell can reuse an
 * address). Any incompleteness — a missing-chunk event, a pass that outgrew
 * the sparse list, an unsupported setter — rejects the WHOLE dependent batch
 * (a dropped event would make a later move refer to the wrong object). The
 * prediction is built host-side from the snapshot + the log.
 *
 * Phase B applies, per event, the guest's own move sequence (steam-grid-re.md
 * steps 1-5) through the guest's vtable slots, with the immediate
 * verification (REVIEW-Astra §3.5): the live slots and the mover's/
 * displaced's coordinates are re-checked at apply time. The mover takes the
 * destination slot and the displaced the source slot; the displaced setter's
 * false AL return removes it from the grid (world slot 18); the mover's
 * setter, the mover flag (AL, slot 25) and the dirty-region merge (world
 * slot 5); the counter decrement and the weighted accumulators — the last
 * host-side over the same fields, and LIQUID movers only (a CA density is
 * not permission to write liquid +21/+24).
 *
 * Event semantics: (src = the mover's position, dst = the mover's target);
 * the mover is the cell at src at replay time, the displaced the cell at dst.
 * A mutual (head-on) pair is one exchange with the lower-index cell as the
 * canonical mover — the guest's sequential call model has no canonical second
 * mover for it, so its displaced cell gets the position setter but not a
 * second accumulator update (the documented approximation). Chain events
 * replay in raster order; each event's mover is whatever occupies src then,
 * which is exactly the identity the density permutation implies ([lava,
 * water, air] swapping 0->1 then 1->2 moves the LAVA twice, and the final
 * densities cannot certify whose counter changed — the replay can).
 * The field masks MISSING chunks as stone (the guest's moves verify present
 * slots — the 0089c0d0 sentinel is not writable), so events stay inside
 * resident chunks; an empty slot in a resident chunk is air. */
static void rt_writeback(CPU *c, uint32_t world, uint32_t table,
                         const unsigned char *mv, int passes, GsimGpu *gpu,
                         int W, int H, int ox, int oy, int startX, int startY,
                         unsigned nchunks, int milestone) {
    double t0 = rt_now_ms();
    double tA = t0, tP = tA, tB = tP;
    size_t n = (size_t) W * H;
    int ni = (int) n;
    float remConst = rdf32(RT_SIM_REM_CONST);
    rt_lgW = (W & (W - 1)) == 0 ? __builtin_ctz(W) : -1;
    rt_memoCell = 0;  /* the walk's memo starts empty */
    /* NOITAFORGE_SIM_DUMP: the first writeback run's scene — the projected
     * field, the rec log and the sparse lists — so the CLI can replay the
     * live scene pass-by-pass (kernel vs sequential replay). */
    if (S.dumpPath && !S.dumped) {
        S.dumped = 1;
        const uint32_t *dc = gsim_gpu_ev_counts(gpu);
        const uint64_t *dl = gsim_gpu_ev_list(gpu);
        FILE *df = fopen(S.dumpPath, "wb");
        if (!df) fprintf(stderr, "[gsimrt] dump: cannot open %s\n", S.dumpPath);
        else {
            int hdr[4] = { W, H, passes, dc && dl ? 1 : 0 };
            fwrite(hdr, sizeof hdr, 1, df);
            fwrite(S.field, sizeof(float), n, df);
            fwrite(mv, 1, (size_t) passes * n, df);
            fwrite(dc, sizeof(uint32_t), (size_t) passes, df);
            fwrite(dl, sizeof(uint64_t), (size_t) passes * GSIM_EV_CAP, df);
            fclose(df);
            fprintf(stderr, "[gsimrt] dump: %s (%dx%d passes=%d)\n",
                    S.dumpPath, W, H, passes);
        }
    }
    /* the receiver re-validation: the threaded world must still be the
     * threaded world, and its grid (BEHIND the +0x45c pointer) must still be
     * the projected table */
    uint32_t twg = rd32(world + 0x45c);
    if (rd32(world) != RT_SIM_TWTABLE || !twg || rd32(twg + 8) != table) {
        S.wbVerifyFails++;
        if (S.wbVerifyFails <= 3)
            fprintf(stderr, "[gsimrt] wb verify fail #%llu swap=%llu (receiver moved; held)\n",
                    S.wbVerifyFails, S.swaps);
        S.wbMs = rt_now_ms() - t0;
        return;
    }
    uint32_t wvt = rd32(world);
    uint32_t fnDirty = rd32(wvt + RT_SIM_VT_WDIRTY);
    uint32_t fnRem = rd32(wvt + RT_SIM_VT_WREM);

    /* Phase A: the window assertion. The live grid must be byte-identical to
     * the snapshot (no mutation from either side since the projection — the
     * exclusive window holds) and the chunk table must be unchanged: a full
     * re-read of the resident slots. The per-event expectation does NOT live
     * here: events overlap within a pass (a chain's middle cell is displaced
     * and mover in the same pass) and passes advance the replay past the
     * frozen grid, so the live grid is only valid against the INITIAL table.
     * The prediction is built host-side from the snapshot + the log. */
    memcpy(S.replay, S.snap, n * sizeof(uint32_t));
    int ok = 1;
    for (unsigned i = 0; ok && i < RT_SIM_SLOTS; i++)
        if (rd32(table + 4 * i) != S.chunkSnap[i]) {
            ok = 0;
            if (S.wbVerifyFails < 3)
                fprintf(stderr, "[gsimrt] wb verify detail: chunk table idx=%u snap=%x live=%x\n",
                        i, S.chunkSnap[i], rd32(table + 4 * i));
        }
    for (unsigned i = 0; ok && i < RT_SIM_SLOTS; i++) {
        uint32_t chunk = rd32(table + 4 * i);
        if (!chunk) continue;
        uint32_t slots = rd32(chunk);
        if (slots != S.slotBase[i]) {  /* the slot array changed (incl. badSlots) */
            ok = 0;
            if (S.wbVerifyFails < 3)
                fprintf(stderr, "[gsimrt] wb verify detail: chunk idx=%u slots snap=%x live=%x\n",
                        i, S.slotBase[i], slots);
            break;
        }
        if (!slots) continue;
        unsigned cx = i & 511, cy = i >> 9;
        int baseX = (((int) cx - startX) & 511) * 512;
        int baseY = (((int) cy - startY) & 511) * 512;
        for (unsigned j = 0; j < RT_SIM_SLOTS; j++) {
            int ridx = (baseY + (int) (j >> 9)) * W + (baseX + (int) (j & 511));
            uint32_t live = rd32(slots + 4 * j);
            if (live != S.snap[ridx]) {
                ok = 0;
                if (S.wbVerifyFails < 3)
                    fprintf(stderr, "[gsimrt] wb verify detail: slot idx=%u snap=%x live=%x\n",
                            (unsigned) ridx, S.snap[ridx], live);
                break;
            }
        }
    }
    if (!ok) {
        S.wbVerifyFails++;
        if (S.wbVerifyFails <= 3)
            fprintf(stderr, "[gsimrt] wb verify fail #%llu swap=%llu (the window moved; held)\n",
                    S.wbVerifyFails, S.swaps);
        S.wbMs = rt_now_ms() - t0;
        return;
    }

    /* The prediction: replay the log against the snapshot (pure host-side;
     * phase A proved the live grid equals the snapshot at every slot). The
     * events come from the kernel's SPARSE mover lists (the rec scan is 252M
     * iterations at 2048^2; the lists are ~10^4): each pass's list is sorted
     * into raster order (the deterministic serialization), mutual pairs are
     * deduped (the lower-index mover emits), hole events resolve (drop). The
     * event list is materialised here; phase B replays exactly it. */
    tP = rt_now_ms();
    const uint32_t *evCnt = gsim_gpu_ev_counts(gpu);
    const uint64_t *evList = gsim_gpu_ev_list(gpu);
    if (!evCnt || !evList) {
        S.wbSparseFails++;
        if (S.wbSparseFails <= 3)
            fprintf(stderr, "[gsimrt] wb: no sparse mover lists; held run #%llu\n", S.runs);
        S.wbMs = rt_now_ms() - t0;
        return;
    }
    S.evCount = 0;
    long long events = 0;
    unsigned long long holes = 0;
    int reject = 0, rejectWhy = 0;
    memcpy(S.matRun, S.snapMat, n * sizeof(uint32_t));
    for (int p = 0; !reject && p < passes; p++) {
        S.evPassStart[p] = S.evCount;
        uint32_t cnt = evCnt[p];
        if (cnt > GSIM_EV_CAP) { reject = 1; rejectWhy = 1; break; }  /* a pass outgrew the list */
        uint64_t *ev = (uint64_t *) (evList + (size_t) p * GSIM_EV_CAP);
        qsort(ev, cnt, sizeof(uint64_t), rt_cmp_ev);
        const unsigned char *rec = mv + (size_t) p * n;
        for (uint32_t k = 0; k < cnt; k++) {
            uint64_t e = ev[k];
            int i = (int) (e & 0xFFFFFFFFFFull);
            int m = (int) (e >> 40);
            int j = (m == 1) ? i + W : (m == 2) ? i - 1 : (m == 3) ? i + 1 : i - W;
            if (S.traceCell && S.runs <= 1 && (i == S.traceCell || j == S.traceCell))
                fprintf(stderr, "[gsimrt] trace: pass=%d event %d -> %d (m=%d) "
                                "M=%08x D=%08x rec[i]=%d rec[j]=%d dedup=%d\n",
                        p, i, j, m, S.replay[i], S.replay[j], rec[i], rec[j],
                        (rec[j] == rt_opp(m) && j < i));
            if (j < 0 || j >= ni) continue;
            if (rec[j] == rt_opp(m) && j < i) continue;  /* mutual: emitted at j */
            uint32_t ai = rt_slot_addr(i, W, startX, startY);
            uint32_t aj = rt_slot_addr(j, W, startX, startY);
            if (!ai || !aj) { holes++; reject = 1; rejectWhy = 2; break; }
            /* Preflight (read-only, before the first store): the cell at each
             * position must still be the expected one, with its material and
             * a PROVEN vtable — a recreated cell can reuse an address. */
            uint32_t M = S.replay[i], D = S.replay[j];
            if (!M && S.wbUnsupported < 2) {
                fprintf(stderr, "[gsimrt] wb null-mover: pass=%d src=%d dir=%d dst=%d "
                                "evCount=%u rec[i]=%d rec[j]=%d snap=%08x "
                                "field[i]=%.2f field[j]=%.2f snap[j]=%08x\n",
                        p, i, m, j, S.evCount, rec[i], rec[j], S.snap[i],
                        S.field[i], S.field[j], S.snap[j]);
                /* the events so far that touched src — who emptied it? */
                int shown = 0;
                for (int z = (int) S.evCount * 2 - 2; z >= 0 && shown < 6; z -= 2) {
                    int pi = (int) S.evBuf[z], pj = (int) S.evBuf[z + 1];
                    if (pi == i || pj == i) {
                        int tp = 0;
                        while (tp < p && (int) S.evPassStart[tp + 1] <= z / 2) tp++;
                        fprintf(stderr, "[gsimrt]   prev touch: pass=%d %d -> %d "
                                        "(event #%d) snap[i]=%08x snap[j]=%08x "
                                        "field[i]=%.2f field[j]=%.2f\n",
                                tp, pi, pj, z / 2, S.snap[pi], S.snap[pj],
                                S.field[pi], S.field[pj]);
                        shown++;
                    }
                }
                if (!shown) fprintf(stderr, "[gsimrt]   (no earlier event touched src)\n");
            }
            uint32_t vtM, matM;
            rt_cell_probe(M, &vtM, &matM);
            if (rt_vt_kind(vtM) == VTK_UNKNOWN) {
                if (S.wbUnsupported < 2) {
                    uint32_t mat = matM;
                    fprintf(stderr, "[gsimrt] wb preflight: mover %08x vtable %08x "
                                    "unknown (event src=%d): vt+4c=%08x vt+54=%08x "
                                    "vt+64=%08x mat=%08x id=%u dens=%f\n",
                            M, vtM, i, rd32(vtM + 0x4c), rd32(vtM + 0x54),
                            rd32(vtM + 0x64), mat, mat ? rd16(mat + 0x34) : 0,
                            mat ? rdf32(mat + 0x15c) : 0.0f);
                }
                reject = 1; rejectWhy = 3; break;
            }
            if (matM != S.matRun[i]) { reject = 1; rejectWhy = 4; break; }
            if (D) {
                uint32_t vtD, matD;
                rt_cell_probe(D, &vtD, &matD);
                if (rt_vt_kind(vtD) == VTK_UNKNOWN) {
                    if (S.wbUnsupported < 2)
                        fprintf(stderr, "[gsimrt] wb preflight: displaced %08x vtable "
                                        "%08x unknown (event dst=%d)\n", D, vtD, j);
                    reject = 1; rejectWhy = 3; break;
                }
                if (matD != S.matRun[j]) { reject = 1; rejectWhy = 4; break; }
            }
            if ((size_t) S.evCount * 2 == (size_t) S.evCap) {
                unsigned nc = S.evCap ? S.evCap * 2 : 4096;
                uint32_t *nb = realloc(S.evBuf, (size_t) nc * 2 * sizeof(uint32_t));
                if (!nb) { reject = 1; rejectWhy = 5; break; }
                S.evBuf = nb; S.evCap = nc;
            }
            S.evBuf[2 * S.evCount] = (uint32_t) i;
            S.evBuf[2 * S.evCount + 1] = (uint32_t) j;
            S.evCount++;
            uint32_t t = S.replay[i]; S.replay[i] = S.replay[j]; S.replay[j] = t;
            uint32_t tm = S.matRun[i]; S.matRun[i] = S.matRun[j]; S.matRun[j] = tm;
            events++;
        }
    }
    if (reject) {
        /* The whole dependent batch holds: a dropped event would make a later
         * move refer to the wrong object (or a null mover). */
        if (rejectWhy == 1 || rejectWhy == 5) S.wbOverflow++;
        else if (rejectWhy == 2) S.wbHoles++;
        else if (rejectWhy == 3) S.wbUnsupported++;
        else S.wbMatFails++;
        unsigned long long rejects = S.wbOverflow + S.wbHoles + S.wbUnsupported + S.wbMatFails;
        if (rejects <= 3)
            fprintf(stderr, "[gsimrt] wb reject #%llu swap=%llu why=%d holes=%llu "
                            "(the batch must be complete; held)\n",
                    rejects, S.swaps, rejectWhy, holes);
        S.wbMs = rt_now_ms() - t0;
        return;
    }

    /* Phase B: apply — the slot swaps + the guest's side effects, over
     * exactly the materialised event list (the prediction's order), with the
     * immediate verification (REVIEW-Astra §3.5): each event's live slots
     * and coordinates are checked at apply time. The receiver is the
     * THREADED world (the caller passes it) — the observed move context. */
    tB = rt_now_ms();
    memcpy(S.replay, S.snap, n * sizeof(uint32_t));
    unsigned long long applied = 0, removals = 0;
    int midFail = 0;
    for (unsigned long long e2 = 0; e2 < 2 * (unsigned long long) events; e2 += 2) {
        int i = (int) S.evBuf[e2], j = (int) S.evBuf[e2 + 1];
        uint32_t ai = rt_slot_addr(i, W, startX, startY);
        uint32_t aj = rt_slot_addr(j, W, startX, startY);
        uint32_t M = S.replay[i], D = S.replay[j];
        int srcX = ox + i % W, srcY = oy + i / W;
        int dstX = ox + j % W, dstY = oy + j / W;
        /* immediate identity: the live slots still hold the expected cells */
        if (rd32(ai) != M || rd32(aj) != D) { midFail = 1; break; }
        /* immediate coordinates: the mover/displaced hold the positions the
         * replay believes (an earlier event's setter updated them) */
        int kindM = rt_vt_kind(rd32(M));
        int coffM = rt_coord_off(kindM);
        if ((int) rd32(M + coffM) != srcX || (int) rd32(M + coffM + 4) != srcY) { midFail = 1; break; }
        if (D) {
            int coffD = rt_coord_off(rt_vt_kind(rd32(D)));
            if ((int) rd32(D + coffD) != dstX || (int) rd32(D + coffD + 4) != dstY) { midFail = 1; break; }
        }
        /* 1. the mover takes the destination slot; the displaced the source */
        wr32(aj, M);
        wr32(ai, D);
        /* 2. the displaced setter: a false AL return removes it from the grid */
        int removed = 0;
        if (D) {
            uint32_t rD = rt_setpos(c, D, srcX, srcY);
            if ((rD & 0xffu) == 0) {
                wr32(ai, 0);
                uint32_t a1 = D;
                rt_thiscall(c, fnRem, world, &a1, 1);
                removed = 1;
                removals++;
            }
        }
        /* 3. the mover's setter: outcome ignored */
        rt_setpos(c, M, dstX, dstY);
        /* 4. the mover flag (AL: 0070cc00 tests AL) + the dirty-region merge */
        uint32_t r25 = rt_thiscall(c, rd32(rd32(M) + RT_SIM_VT_MFLAG), M, NULL, 0);
        uint32_t a3[3] = { (uint32_t) dstX, (uint32_t) dstY, (r25 & 0xffu) ? 0u : 1u };
        rt_thiscall(c, fnDirty, world, a3, 3);
        /* 5. the counter + the weighted accumulators — LIQUID movers only:
         * a CA density is not permission to write liquid +21/+24. Both groups
         * share the layout (x-weighted, y-weighted, weight, count). */
        if (kindM == VTK_LIQUID) {
            uint8_t cnt = rd8(M + RT_SIM_CELL_CNT);
            if (cnt) wr8(M + RT_SIM_CELL_CNT, (uint8_t) (cnt - 1));
            float rem = rdf32(M + RT_SIM_CELL_REM);
            if (rem > remConst) {
                uint32_t r25b = rt_thiscall(c, rd32(rd32(M) + RT_SIM_VT_MFLAG), M, NULL, 0);
                uint32_t base = (r25b & 0xffu) ? RT_SIM_W_ACC2 : RT_SIM_W_ACC1;
                wr32(world + base + 12, rd32(world + base + 12) + 1);
                wrf32(world + base + 8, rdf32(world + base + 8) + rem);
                wrf32(world + base + 0, rdf32(world + base + 0) + (float) dstX * rem);
                wrf32(world + base + 4, rdf32(world + base + 4) + (float) dstY * rem);
            }
        }
        uint32_t t = S.replay[i]; S.replay[i] = S.replay[j]; S.replay[j] = t;
        if (removed) S.replay[i] = 0;
        applied++;
    }
    double tB2 = rt_now_ms();
    if (midFail) {
        /* a partly committed replay cannot roll back: record ITS prediction
         * (the committed state is the new reality) and hold the rest */
        S.wbMidFails++;
        if (S.wbMidFails <= 3)
            fprintf(stderr, "[gsimrt] wb mid-replay mismatch #%llu swap=%llu "
                            "(partly committed; the rest held)\n", S.wbMidFails, S.swaps);
        memcpy(S.prevPredict, S.replay, n * sizeof(uint32_t));
        S.predSum = rt_grid_sum(S.replay, n);
        S.predValid = 1;
        S.predArcX = W / 512; S.predArcY = H / 512;
        S.predStartX = startX; S.predStartY = startY;
        S.predNchunks = nchunks;
        S.wbMs = rt_now_ms() - t0;
        return;
    }

    /* The prediction: the replayed table's checksum + the next frame's delta
     * baseline. The idle-swap assertion extends to the writeback path: the
     * next quiescent swap's checksum must equal this, slot-for-slot — and it
     * is compared ONLY on an identical extent + generation (REVIEW-Astra
     * §3.5: the scope travels with the prediction). The copy and the hash
     * are one pass (the hash basis matches rt_grid_sum's). */
    {
        uint64_t h = 1469598103934665603ull;
        for (size_t k = 0; k < n; k++) {
            uint32_t v = S.replay[k];
            S.prevPredict[k] = v;
            h ^= v; h *= 1099511628211ull;
        }
        S.predSum = h;
    }
    S.predValid = 1;
    S.predArcX = W / 512; S.predArcY = H / 512;
    S.predStartX = startX; S.predStartY = startY;
    S.predNchunks = nchunks;
    S.wbEvents += (unsigned long long) events;
    S.wbApplied += applied;
    S.wbRemovals += removals;
    S.wbHoles += holes;
    S.wbMs = rt_now_ms() - t0;

    if (milestone) {
        uint64_t snapSum = rt_grid_sum(S.snap, n);
        fprintf(stderr, "[gsimrt] wb run #%llu: events=%lld holes=%llu applied=%llu removals=%llu "
                        "sum %016llx->%016llx wb=%.2fms [verify=%.2f pred=%.2f apply=%.2f post=%.2f]\n",
                S.runs, events, holes, applied, removals, snapSum, S.predSum, S.wbMs,
                tP - tA, tB - tP, tB2 - tB, S.wbMs - (tB2 - tA));
        fprintf(stderr, "[gsimrt] snapshot v%d: frame=%llu kernel=%d recv=%08x origin=(%d,%d) "
                        "extent=%dx%d chunks=%u passes=%d sum=%016llx\n",
                RT_SIM_WB_VERSION, S.swaps, gsim_kernel_version(), world, ox, oy, W, H,
                nchunks, passes, S.predSum);
        /* The reproject check: the live grid must project back to the sim's
         * result — the writeback landed in-world, not just on paper. The
         * expected mismatches are the hole drops and the removals. */
        const float *res = gsim_gpu_result(gpu);
        double tR0 = rt_now_ms();
        int mism = 0;
        for (unsigned i = 0; i < RT_SIM_SLOTS; i++) {
            uint32_t chunk = rd32(table + 4 * i);
            if (!chunk) continue;
            uint32_t slots = rd32(chunk);
            if (!slots) continue;
            unsigned cx = i & 511, cy = i >> 9;
            int baseX = (((int) cx - startX) & 511) * 512;
            int baseY = (((int) cy - startY) & 511) * 512;
            for (unsigned jj = 0; jj < RT_SIM_SLOTS; jj++) {
                uint32_t cell = rd32(slots + 4 * jj);
                int idx = (baseY + (int) (jj >> 9)) * W + (baseX + (int) (jj & 511));
                float d = cell ? rt_cell_dens(cell) : 0.0f;
                if (res[idx] != d) mism++;
            }
        }
        fprintf(stderr, "[gsimrt] wb reproject: %s (%d/%zu cells differ: holes/removals) %.2fms\n",
                mism ? "MISMATCH" : "EXACT", mism, n, rt_now_ms() - tR0);
        /* The writeback artifact: the result's colours with every slot the
         * writeback moved highlighted — the world's own change, not a held one */
        if (S.censusDir) {
            char path[4400];
            snprintf(path, sizeof path, "%s/inframe-live-wb.ppm", S.censusDir);
            FILE *f = fopen(path, "wb");
            if (f) {
                fprintf(f, "P6\n%d %d\n255\n", W, H);
                unsigned char *row = malloc((size_t) W * 3);
                for (int y = 0; y < H; y++) {
                    for (int x = 0; x < W; x++) {
                        int k = y * W + x;
                        if (S.snap[k] != S.replay[k]) {
                            row[x * 3] = 255; row[x * 3 + 1] = 255; row[x * 3 + 2] = 255;
                        } else {
                            gsim_cell_rgb(res[k], &row[x * 3], &row[x * 3 + 1], &row[x * 3 + 2]);
                        }
                    }
                    fwrite(row, 1, (size_t) W * 3, f);
                }
                free(row);
                fclose(f);
            }
        }
    }
}

/* ---- the boundary hook ---------------------------------------------------- */

void gsimrt_frame(CPU *c) {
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
        uint32_t chunk = rd32(table + 4 * i);
        if (S.wb) S.chunkSnap[i] = chunk;  /* the writeback's identity anchor */
        if (!chunk) continue;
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
     * -> id -> family density. Unresolvable cells freeze at 3 and are counted.
     * With writeback on, the same walk snapshots the slot table (the cell
     * pointer per raster slot) and the resident chunks' slot-array bases. */
    if (!S.field || S.fw != W || S.fh != H) {
        free(S.field); free(S.snap); free(S.replay); free(S.prevPredict);
        free(S.snapMat); free(S.matRun);
        S.field = malloc((size_t) W * H * sizeof(float));
        S.snap = S.wb ? malloc((size_t) W * H * sizeof(uint32_t)) : NULL;
        S.replay = S.wb ? malloc((size_t) W * H * sizeof(uint32_t)) : NULL;
        S.prevPredict = S.wb ? malloc((size_t) W * H * sizeof(uint32_t)) : NULL;
        S.snapMat = S.wb ? malloc((size_t) W * H * sizeof(uint32_t)) : NULL;
        S.matRun = S.wb ? malloc((size_t) W * H * sizeof(uint32_t)) : NULL;
        /* The scope changed (streaming): the pending writeback prediction is
         * for the old extent — drop it rather than compare across scopes. */
        S.predValid = 0;
        if (!S.field || (S.wb && (!S.snap || !S.replay || !S.prevPredict ||
                                  !S.snapMat || !S.matRun))) {
            S.fw = S.fh = 0;
            if (!S.field) return skip(SKIP_ALLOC);
            /* the wb tables short: hold-only from here (the sim needs the field) */
            free(S.snap); free(S.replay); free(S.prevPredict);
            free(S.snapMat); free(S.matRun);
            S.snap = S.replay = S.prevPredict = NULL;
            S.snapMat = S.matRun = NULL;
            S.wb = 0;
            fprintf(stderr, "[gsimrt] wb tables unallocatable at %dx%d: hold-only\n", W, H);
        }
        S.fw = W, S.fh = H;
    }
    memset(S.field, 0, (size_t) W * H * sizeof(float));
    if (S.snap) memset(S.snap, 0, (size_t) W * H * sizeof(uint32_t));
    if (S.wb) memset(S.slotBase, 0, RT_SIM_SLOTS * sizeof(uint32_t));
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
        if (S.wb) S.slotBase[i] = slots;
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
            int ridx = (baseY + (int) (j >> 9)) * W + (baseX + (int) (j & 511));
            S.field[ridx] = d;
            if (S.wb) { S.snap[ridx] = cell; S.snapMat[ridx] = mat; }
        }
    }

    /* Mask MISSING chunks as stone (REVIEW-Astra §3.2): the guest's own moves
     * verify present slots — the 0089c0d0 sentinel is not writable — so the
     * field's hole air is not permission to move. An empty slot in a RESIDENT
     * chunk is air; a missing chunk is impassable. (Hold-only runs keep the
     * shadow semantics: holes are air there.) */
    if (S.wb) {
        for (unsigned i = 0; i < RT_SIM_SLOTS; i++) {
            if (rd32(table + 4 * i)) continue;  /* resident: walked above */
            unsigned cx = i & 511, cy = i >> 9;
            int baseX = (((int) cx - startX) & 511) * 512;
            int baseY = (((int) cy - startY) & 511) * 512;
            if (baseX >= W || baseY >= H) continue;  /* outside the arc */
            for (int yy = 0; yy < 512; yy++) {
                int row = (baseY + yy) * W + baseX;
                for (int xx = 0; xx < 512; xx++) S.field[row + xx] = 3.0f;
            }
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

    /* The idle-swap assertion, extended to the writeback path: after a
     * writeback, this frame's grid checksum must equal the predicted one —
     * slot-for-slot — unless the guest's own sim moved cells since (delta).
     * The prediction compares ONLY on an identical extent + generation
     * (REVIEW-Astra §3.5), and the hash basis matches rt_grid_sum's.
     * One merged pass: hash + delta count. */
    if (S.wb && S.snap) {
        if (S.predValid && (W / 512 != S.predArcX || H / 512 != S.predArcY ||
                            startX != S.predStartX || startY != S.predStartY ||
                            nchunks != S.predNchunks))
            S.predValid = 0;  /* a different extent/generation: no comparison */
        uint64_t sum = 1469598103934665603ull;
        int delta = 0;
        for (size_t k = 0; k < (size_t) W * H; k++) {
            sum ^= S.snap[k]; sum *= 1099511628211ull;
            if (S.predValid && S.snap[k] != S.prevPredict[k]) delta++;
        }
        if (S.predValid) {
            S.predValid = 0;
            int milestone = S.runs == 0 || (S.runs + 1) % RT_SIM_MILESTONE == 0;
            if (delta == 0 || milestone)
                fprintf(stderr, "[gsimrt] idle-swap check: predicted %016llx actual %016llx "
                                "delta=%d %s\n",
                        S.predSum, sum, delta,
                        delta == 0 ? "PASS" : "the guest sim moved cells since");
        }
    }

    /* The cached sim: one pipeline per process (gsim.m), buffers per size. */
    if (!S.gpu || gsim_gpu_w(S.gpu) != W || gsim_gpu_h(S.gpu) != H) {
        gsim_gpu_destroy(S.gpu);
        S.gpu = NULL;
        S.gpu = gsim_gpu_create(S.dev, W, H, S.wb);
        if (!S.gpu) return skip(SKIP_GPUCREATE);
        fprintf(stderr, "[gsimrt] sim created %dx%d over %u chunks%s\n", W, H, nchunks,
                S.wb ? " (rec on)" : "");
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

    /* Slice B: land the result — the writeback replays the move log inside
     * the same exclusive window (the frame's read finishes inside it; the
     * swap call enqueues nothing — the trace proved the window holds). The
     * receiver is the THREADED world (REVIEW-Astra §3.1): find it once, the
     * writeback re-validates it per run. */
    if (S.wb && S.snap) {
        const unsigned char *mv = gsim_gpu_mv(S.gpu);
        if (!mv) {
            S.wbMvFails++;
            if (S.wbMvFails <= 3)
                fprintf(stderr, "[gsimrt] wb: no move records (rec degraded); held run #%llu\n",
                        S.runs);
        } else {
            if (!S.twLogged) {
                S.twLogged = 1;
                S.tworld = rt_find_tworld(singleton, world, table);
                if (S.tworld)
                    fprintf(stderr, "[gsimrt] wb receiver: threaded world %08x "
                                    "(vtable 01017b24; its grid == the projected table)\n",
                            S.tworld);
                else {
                    fprintf(stderr, "[gsimrt] wb receiver: UNPROVEN (no vtable-01017b24 "
                                    "object whose +0x45c grid is the table was found: "
                                    "singleton/main-world fields, the +5d0 driver, and a "
                                    "full-memory scan all failed): hold-only\n");
                    S.wb = 0;
                }
            }
            if (S.tworld) {
                int milestone = S.runs == 1 || S.runs % RT_SIM_MILESTONE == 0;
                rt_writeback(c, S.tworld, table, mv, (int) S.passes, S.gpu, W, H,
                             ox, oy, startX, startY, nchunks, milestone);
            }
        }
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
    /* Slice B: writes are EXPLICIT OPT-IN (REVIEW-Astra verdict 1) — `gpu`
     * alone stays the safe shadow command (hold-only, Slice A's semantics);
     * NOITAFORGE_SIM_WRITEBACK=on|gpu installs the writeback. Unknown values
     * warn and hold. */
    const char *wbe = getenv("NOITAFORGE_SIM_WRITEBACK");
    S.wb = 0;
    if (wbe && *wbe) {
        if (!strcmp(wbe, "on") || !strcmp(wbe, "gpu")) S.wb = 1;
        else fprintf(stderr, "[gsimrt] NOITAFORGE_SIM_WRITEBACK=%s unknown (want on|gpu|off): hold-only\n", wbe);
    }
    if (!parse_materials()) {
        fprintf(stderr, "[gsimrt] materials unreadable (data/materials.xml or data/data.wak): guest sim (fail-closed)\n");
        S.on = 0;
        return;
    }
    if (S.wb) {
        S.slotBase = calloc(RT_SIM_SLOTS, sizeof(uint32_t));
        S.chunkSnap = calloc(RT_SIM_SLOTS, sizeof(uint32_t));
        if (!S.slotBase || !S.chunkSnap) {
            fprintf(stderr, "[gsimrt] wb identity tables unallocatable: hold-only\n");
            S.wb = 0;
        }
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
    S.dumpPath = getenv("NOITAFORGE_SIM_DUMP");  /* the first wb run's scene+log */
    {
        const char *tce = getenv("NOITAFORGE_SIM_TRACE_CELL");
        S.traceCell = tce && *tce ? atoi(tce) : 0;
    }
    S.on = 1;
    /* the guest quit exits via CRT exit() inside guest code, bypassing the
     * post-entry finish (the lift-ga precedent): atexit covers it; the once
     * guard below makes the two paths idempotent */
    atexit(gsimrt_finish);
    fprintf(stderr, "[gsimrt] init mode=gpu passes=%ld materials=%d cap=%dchunks wb=%d artifact=%s\n",
            S.passes, S.nmat, S.capChunks, S.wb, S.artifact);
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
    fprintf(stderr, "[gsimrt] finish runs=%llu swaps=%llu skipped=%llu%s%s%s "
                    "wb events=%llu applied=%llu removals=%llu holes=%llu "
                    "verifyFails=%llu mvFails=%llu sparseFails=%llu overflow=%llu "
                    "unsupported=%llu matFails=%llu midFails=%llu "
                    "artifact=%s\n",
            S.runs, S.swaps, skipTotal, reasons[0] ? " [" : "", reasons,
            reasons[0] ? "]" : "",
            S.wbEvents, S.wbApplied, S.wbRemovals, S.wbHoles,
            S.wbVerifyFails, S.wbMvFails, S.wbSparseFails, S.wbOverflow,
            S.wbUnsupported, S.wbMatFails, S.wbMidFails,
            S.artifact ? S.artifact : "-");
    gsim_gpu_destroy(S.gpu);
    S.gpu = NULL;
    free(S.field);
    S.field = NULL, S.fw = S.fh = 0;
    free(S.snap), free(S.replay), free(S.prevPredict);
    S.snap = S.replay = S.prevPredict = NULL;
    free(S.snapMat), free(S.matRun);
    S.snapMat = S.matRun = NULL;
    free(S.slotBase), free(S.chunkSnap);
    S.slotBase = S.chunkSnap = NULL;
    free(S.evBuf);
    S.evBuf = NULL, S.evCap = S.evCount = 0;
    for (int i = 0; i < S.nmat; i++) { free(S.names[i]); free(S.parentNames[i]); }
    free(S.names), free(S.parentNames), free(S.parent), free(S.xdens), free(S.dens);
    free(S.censusDir);
    S.censusDir = NULL;
    free(S.cenCount), free(S.cenDens);
    S.names = NULL, S.parentNames = NULL, S.parent = NULL, S.xdens = NULL, S.dens = NULL;
    S.cenCount = NULL, S.cenDens = NULL;
    S.on = 0;  /* once-guard: the post-entry call and the atexit call are the same finish */
}
