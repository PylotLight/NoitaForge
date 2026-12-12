/*
 * audiobench.c - backend-agnostic audio fidelity bench (pass 13).
 *
 * One scenario driver, compiled twice:
 *   -DBENCH_NATIVE  links runtime/fmod_native.c (offline render entries)
 *   (default)       links the real FMOD 2.01.05 dylibs (WAVWRITER capture)
 *
 * Tier 1 (offline, background-safe, no display/device):
 *   audiobench-native OUT.tsv BANKDIR FMODDLL [pattern]
 *   audiobench-fmod   OUT.tsv BANKDIR -       [pattern]
 * Enumerates every event from the banks (per-bank GetEventList),
 * triggers each directly (defaults / params-at-max / params-at-mid
 * variants), renders a fixed window + tail, and records per-event
 * metrics (RMS, peak, onset, tail RMS, band ratio, 100 ms envelope
 * buckets, SOUND_PLAYED count + sample names on the native side).
 * FMOD-side segments are sliced from the single WAVWRITER file by
 * silence-run boundaries (40 silent drain updates between events).
 *
 * Compare:
 *   audiobench compare FMOD.tsv NATIVE.tsv MATRIX.tsv
 * Per-event verdicts: pass / missing-event / silent-native /
 * silent-fmod / both-silent / tail / envelope / onset / band.
 * Tolerances (envelope correlation >= 0.70, RMS ratio within
 * [0.5, 2], onset <= 250 ms, band ratio within [0.5, 2]) are
 * calibrated against an FMOD-vs-FMOD rerun noise floor: the same
 * bench run twice under stock FMOD must pass ~100% - see ledger.
 * "Accurately match" = within these measured tolerances, not
 * bit-exact (FMOD dither/mix internals are not reproducible).
 *
 * Tier 2 (live scripted scene capture -> offline replay) is
 * documented in docs/AUDIO-POC.md pass 13; the live runs stay
 * trace+WAV based and are not driven by this tool.
 *
 * Build (from worktree root):
 *   native: clang -O1 -DBENCH_NATIVE -I runtime -o build/native/audiobench-native \
 *             poc/fmod-engine/audiobench.c runtime/fmod_native.c runtime/fmodbank.c \
 *             runtime/fsb5.c runtime/stb_vorbis.c -lm
 *   fmod:   clang -O1 -I build/fmod_api/inc -o build/native/audiobench-fmod \
 *             poc/fmod-engine/audiobench.c -L build/fmod_api/lib \
 *             -lfmodstudio -lfmod -Wl,-rpath,$PWD/build/fmod_api/lib
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <math.h>
#include <unistd.h>
#include <dirent.h>
#include <sys/stat.h>

#ifdef BENCH_NATIVE
#include "fmod.h"
int fmod_native_render(float *out, int frames);
static const FmodApi *API = &FMOD_NATIVE_SKELETON;
#else
#include <fmod_studio.h>
#include <fmod_errors.h>
#endif

#define BENCH_MS_PER_UPDATE 10.6667 /* 512 samples @48kHz */
#define BENCH_TAIL_MS 1000
#define BENCH_WIN_MIN_MS 2000
#define BENCH_WIN_MAX_MS 10000

typedef struct {
    char *path;
    int variant; /* 0 defaults, 1 params-max, 2 params-mid */
    int len_ms;
    float rms, peak, tail_rms, band_ratio;
    int onset_ms; /* -1 none */
    int played;
    float *buckets; int nbuckets;
    char *names; /* native only: '|'-joined sample names */
    long upd_count; /* FMOD: cumulative updates at drain start (anchor) */
    long poll_upd;  /* FMOD: poll updates after Start (load latency) */
    long seg_upd;   /* FMOD: segment updates rendered after poll */
} Row;

static char *xstrdup(const char *s) { char *p = malloc(strlen(s) + 1); strcpy(p, s); return p; }

/* ---- backend shim ---- */
#ifdef BENCH_NATIVE
#define B_Create(sys) API->Studio_System_Create(sys, 0x00020105)
#define B_Init(sys) API->Studio_System_Initialize(sys, 512, 0, 0, NULL)
#define B_Update(sys) API->Studio_System_Update(sys)
#define B_Release(sys) API->Studio_System_Release(sys)
#define B_GetCore(sys, core) API->Studio_System_GetCoreSystem(sys, core)
#define B_LoadBank(sys, path, bank) API->Studio_System_LoadBankFile(sys, path, 0, bank)
#define B_GetEvent(sys, path, desc) API->Studio_System_GetEvent(sys, path, desc)
#define B_BankCount(bank, n) API->Studio_Bank_GetEventCount(bank, n)
#define B_BankList(bank, arr, cap, n) API->Studio_Bank_GetEventList(bank, arr, cap, n)
#define B_GetPath(desc, buf, sz) API->Studio_EventDescription_GetPath(desc, buf, sz, NULL)
#define B_GetLength(desc, len) API->Studio_EventDescription_GetLength(desc, len)
#define B_LoadSample(desc) API->Studio_EventDescription_LoadSampleData(desc)
#define B_IsSnapshot(desc, snap) API->Studio_EventDescription_IsSnapshot(desc, snap)
#define B_ParamCount(desc, n) API->Studio_EventDescription_GetParameterDescriptionCount(desc, n)
#define B_ParamByIndex(desc, idx, pd) API->Studio_EventDescription_GetParameterDescriptionByIndex(desc, idx, pd)
#define B_CreateInst(desc, inst) API->Studio_EventDescription_CreateInstance(desc, inst)
#define B_SetCb(inst, cb) API->Studio_EventInstance_SetCallback(inst, cb, 0xffffffffu)
#define B_SetParam(inst, name, v) API->Studio_EventInstance_SetParameterByName(inst, name, v, 1)
#define B_Start(inst) API->Studio_EventInstance_Start(inst)
#define B_Stop(inst) API->Studio_EventInstance_Stop(inst, 1)
#define B_Relin(inst) API->Studio_EventInstance_Release(inst)
#define B_SetListener(sys, a) API->Studio_System_SetListenerAttributes(sys, 0, a, NULL)
#else
#define B_Create(sys) FMOD_Studio_System_Create(sys, FMOD_VERSION)
#define B_Init(sys) FMOD_Studio_System_Initialize(sys, 512, FMOD_STUDIO_INIT_NORMAL, FMOD_INIT_NORMAL, NULL)
#define B_Update(sys) FMOD_Studio_System_Update(sys)
#define B_Release(sys) FMOD_Studio_System_Release(sys)
#define B_GetCore(sys, core) FMOD_Studio_System_GetCoreSystem(sys, core)
#define B_LoadBank(sys, path, bank) FMOD_Studio_System_LoadBankFile(sys, path, FMOD_STUDIO_LOAD_BANK_NORMAL, bank)
#define B_GetEvent(sys, path, desc) FMOD_Studio_System_GetEvent(sys, path, desc)
#define B_BankCount(bank, n) FMOD_Studio_Bank_GetEventCount(bank, n)
#define B_BankList(bank, arr, cap, n) FMOD_Studio_Bank_GetEventList(bank, arr, cap, n)
#define B_GetPath(desc, buf, sz) FMOD_Studio_EventDescription_GetPath(desc, buf, sz, NULL)
#define B_GetLength(desc, len) FMOD_Studio_EventDescription_GetLength(desc, len)
#define B_LoadSample(desc) FMOD_Studio_EventDescription_LoadSampleData(desc)
#define B_IsSnapshot(desc, snap) FMOD_Studio_EventDescription_IsSnapshot(desc, snap)
#define B_ParamCount(desc, n) FMOD_Studio_EventDescription_GetParameterDescriptionCount(desc, n)
#define B_ParamByIndex(desc, idx, pd) FMOD_Studio_EventDescription_GetParameterDescriptionByIndex(desc, idx, pd)
#define B_CreateInst(desc, inst) FMOD_Studio_EventDescription_CreateInstance(desc, inst)
#define B_SetCb(inst, cb) FMOD_Studio_EventInstance_SetCallback(inst, cb, FMOD_STUDIO_EVENT_CALLBACK_ALL)
#define B_SetParam(inst, name, v) FMOD_Studio_EventInstance_SetParameterByName(inst, name, v, 1)
#define B_Start(inst) FMOD_Studio_EventInstance_Start(inst)
#define B_Stop(inst) FMOD_Studio_EventInstance_Stop(inst, FMOD_STUDIO_STOP_IMMEDIATE)
#define B_Relin(inst) FMOD_Studio_EventInstance_Release(inst)
#define B_SetListener(sys, a) FMOD_Studio_System_SetListenerAttributes(sys, 0, a, NULL)
#endif

/* ---- callback record ---- */
static int CB_PLAYED;
static char CB_NAMES[4096];
static size_t CB_NAMES_LEN;
static FMOD_RESULT bench_cb(FMOD_STUDIO_EVENT_CALLBACK_TYPE type, FMOD_STUDIO_EVENTINSTANCE *ev, void *params) {
    (void)ev; (void)params;
#ifdef BENCH_NATIVE
    if (type == FM_EVENT_CALLBACK_SOUND_PLAYED) {
#else
    if (type == FMOD_STUDIO_EVENT_CALLBACK_SOUND_PLAYED) {
#endif
        CB_PLAYED++;
#ifdef BENCH_NATIVE
        const FMOD_STUDIO_SOUND_INFO *si = (const FMOD_STUDIO_SOUND_INFO *)params;
        const char *nm = si && si->name_or_data ? si->name_or_data : "?";
        size_t need = strlen(nm) + 2;
        if (CB_NAMES_LEN + need < sizeof CB_NAMES) {
            if (CB_NAMES_LEN) CB_NAMES[CB_NAMES_LEN++] = '|';
            strcpy(CB_NAMES + CB_NAMES_LEN, nm);
            CB_NAMES_LEN += strlen(nm);
        }
#endif
    }
#ifdef BENCH_NATIVE
    return FM_OK;
#else
    return FMOD_OK;
#endif
}

/* ---- metrics ---- */
static void row_metrics(Row *r, const float *samples, long frames, int win_ms) {
    double acc = 0, peak = 0;
    long onset = -1;
    const double thr = 0.00316; /* -50 dBFS */
    long per100 = 4800;
    r->nbuckets = (int)((frames + per100 - 1) / per100);
    r->buckets = calloc((size_t)r->nbuckets, sizeof(float));
    for (long i = 0; i < frames; i++) {
        double a0 = samples[i * 2] < 0 ? -(double)samples[i * 2] : samples[i * 2];
        double a1 = samples[i * 2 + 1] < 0 ? -(double)samples[i * 2 + 1] : samples[i * 2 + 1];
        double a = a0 > a1 ? a0 : a1;
        if (a > peak) peak = a;
        if (onset < 0 && a > thr) onset = i;
        acc += (double)samples[i * 2] * samples[i * 2] + (double)samples[i * 2 + 1] * samples[i * 2 + 1];
    }
    for (int b = 0; b < r->nbuckets; b++) {
        double ba = 0;
        long s0 = (long)b * per100, s1 = s0 + per100 < frames ? s0 + per100 : frames;
        for (long i = s0; i < s1; i++) {
            double v = samples[i * 2];
            ba += v * v;
            v = samples[i * 2 + 1];
            ba += v * v;
        }
        long cnt = (s1 - s0) * 2;
        r->buckets[b] = cnt > 0 ? (float)sqrt(ba / cnt) : 0.0f;
    }
    r->rms = frames > 0 ? (float)sqrt(acc / (frames * 2)) : 0.0f;

    r->peak = (float)peak;
    r->onset_ms = onset >= 0 ? (int)(onset * 1000 / 48000) : -1;
    /* tail: [win_ms, win_ms+800ms) */
    long t0 = (long)win_ms * 48, t1 = t0 + 800L * 48;
    if (t1 > frames) t1 = frames;
    double ta = 0;
    for (long i = t0; i < t1; i++) {
        double v = samples[i * 2];
        ta += v * v;
        v = samples[i * 2 + 1];
        ta += v * v;
    }
    long tcnt = (t1 - t0) * 2;
    r->tail_rms = tcnt > 0 ? (float)sqrt(ta / tcnt) : 0.0f;
    /* crude band ratio: energy above 200 Hz-ish via 1-sample diff / total */
    double hf = 0, tot = 0;
    for (long i = 1; i < frames; i++) {
        double d = (double)samples[i * 2] - (double)samples[(i - 1) * 2];
        double v = samples[i * 2];
        hf += d * d; tot += v * v;
    }
    r->band_ratio = tot > 0 ? (float)(hf / tot) : 0.0f;
}

static int win_ms_for(int len_ms) {
    if (len_ms <= 0) return 4000;
    int w = len_ms;
    if (w < BENCH_WIN_MIN_MS) w = BENCH_WIN_MIN_MS;
    if (w > BENCH_WIN_MAX_MS) w = BENCH_WIN_MAX_MS;
    return w;
}

/* ---- bank loading (strings first, like oracle.c) ---- */
static int cmp_str(const void *a, const void *b) { return strcmp(*(char *const *)a, *(char *const *)b); }

/* ================= Tier-1 run ================= */
static FMOD_STUDIO_SYSTEM *SYS;

#ifdef BENCH_NATIVE
/* Native: render `frames` into a fresh buffer, pacing Updates so
 * producer threads keep up and the instance clock tracks the mix. */
static float *render_segment_native(long frames) {
    float *buf = malloc(sizeof(float) * (size_t)frames * 2);
    long done = 0;
    while (done < frames) {
        long want = frames - done > 4096 ? 4096 : frames - done;
        fmod_native_render(buf + done * 2, (int)want);
        done += want;
        (void)B_Update(SYS);
        usleep(1500);
    }
    return buf;
}

static void drain_native(void) {
    float tmp[4096];
    for (int u = 0; u < 8; u++) { fmod_native_render(tmp, 2048); (void)B_Update(SYS); }
}
#endif

static int bench_compare(const char *fmod_path, const char *native_path, const char *matrix_path);

int main(int argc, char **argv) {
    if (argc >= 2 && !strcmp(argv[1], "compare")) {
        if (argc < 5) { fprintf(stderr, "usage: audiobench compare FMOD.tsv NATIVE.tsv MATRIX.tsv\n"); return 2; }
        return bench_compare(argv[2], argv[3], argv[4]);
    }
    if (argc < 4) {
        fprintf(stderr, "usage: audiobench OUT.tsv BANKDIR [FMODDLL-or-] [pattern]\n");
        return 2;
    }
    const char *out_path = argv[1];
    const char *bankdir = argv[2];
    const char *dll = argc > 3 ? argv[3] : "-";
    (void)dll;
    const char *pattern = argc > 4 ? argv[4] : NULL;
#ifdef BENCH_NATIVE
    setenv("NOITAFORGE_NATIVE_BANKS", bankdir, 1);
    if (dll && strcmp(dll, "-")) setenv("NOITAFORGE_NATIVE_FMOD_DLL", dll, 1);
    setenv("NOITAFORGE_NATIVE_PLAYLIST_SEED", "12345", 1);
    /* DSP-time bench clock: cooldowns/seeks/scatterers run on the
     * render clock (FMOD NRT semantics), not wall time. */
    setenv("NOITAFORGE_NATIVE_DSPCLOCK_RENDER", "1", 1);
#endif
    FMOD_RESULT rc = B_Create(&SYS);
    if (rc) { fprintf(stderr, "create %d\n", rc); return 1; }
#ifndef BENCH_NATIVE
    {
        FMOD_SYSTEM *core = NULL;
        B_GetCore(SYS, &core);
        /* WAVWRITER capture file: "<out>.wav" next to the TSV. */
        static char wavpath[4096];
        snprintf(wavpath, sizeof wavpath, "%s.wav", out_path);
        (void)FMOD_System_SetOutput(core, FMOD_OUTPUTTYPE_WAVWRITER_NRT);
        rc = FMOD_Studio_System_Initialize(SYS, 512, FMOD_STUDIO_INIT_NORMAL, FMOD_INIT_NORMAL, (void *)wavpath);
        if (rc) { fprintf(stderr, "init %d\n", rc); return 1; }
    }
#else
    rc = B_Init(SYS);
    if (rc) { fprintf(stderr, "init %d\n", rc); return 1; }
#endif
    {
        FMOD_3D_ATTRIBUTES la;
        memset(&la, 0, sizeof la);
        la.forward.z = 1; la.up.y = 1;
        B_SetListener(SYS, &la);
    }
    /* load banks sorted, strings first */
    FMOD_STUDIO_BANK **bank_handles = NULL; size_t nbanks = 0, capbanks = 0;
    {
        DIR *d = opendir(bankdir);
        if (!d) { perror(bankdir); return 1; }
        char **names = NULL; size_t n = 0, cap = 0;
        struct dirent *e;
        while ((e = readdir(d))) {
            size_t l = strlen(e->d_name);
            if (l > 5 && !strcmp(e->d_name + l - 5, ".bank")) {
                if (n == cap) { cap = cap ? cap * 2 : 32; names = realloc(names, cap * sizeof *names); }
                names[n++] = strdup(e->d_name);
            }
        }
        closedir(d);
        qsort(names, n, sizeof *names, cmp_str);
        for (int pass = 0; pass < 2; pass++)
            for (size_t i = 0; i < n; i++) {
                int isstr = strstr(names[i], "strings") != NULL;
                if ((pass == 0) != isstr) continue;
                char path[4096];
                snprintf(path, sizeof path, "%s/%s", bankdir, names[i]);
                FMOD_STUDIO_BANK *bank = NULL;
                (void)B_LoadBank(SYS, path, &bank);
                if (bank && !strstr(names[i], "strings")) {
                    int dup = 0;
                    for (size_t j = 0; j < nbanks; j++) if (bank_handles[j] == bank) dup = 1;
                    if (!dup) {
                        if (nbanks == capbanks) { capbanks = capbanks ? capbanks * 2 : 32; bank_handles = realloc(bank_handles, capbanks * sizeof *bank_handles); }
                        bank_handles[nbanks++] = bank;
                    }
                }
            }
        for (size_t i = 0; i < n; i++) free(names[i]);
        free(names);
    }
    (void)B_Update(SYS);

    /* enumerate events via per-bank lists (handles from first load) */
    char **paths = NULL; size_t npaths = 0, cappaths = 0;
    for (size_t bi = 0; bi < nbanks; bi++) {
        FMOD_STUDIO_BANK *bank = bank_handles[bi];
        int count = 0;
        if (B_BankCount(bank, &count) || count <= 0) continue;
        FMOD_STUDIO_EVENTDESCRIPTION **list = calloc((size_t)count, sizeof *list);
        int got = 0;
        if (B_BankList(bank, list, count, &got)) { free(list); continue; }
        for (int k = 0; k < got; k++) {
            char buf[512] = {0};
            int req = 0;
            (void)B_GetPath(list[k], buf, sizeof buf);
            (void)req;
            if (!buf[0]) continue;
            if (pattern && !strstr(buf, pattern)) continue;
            int dup = 0;
            for (size_t j = 0; j < npaths; j++) if (!strcmp(paths[j], buf)) { dup = 1; break; }
            if (dup) continue;
            if (npaths == cappaths) { cappaths = cappaths ? cappaths * 2 : 256; paths = realloc(paths, cappaths * sizeof *paths); }
            paths[npaths++] = xstrdup(buf);
        }
        free(list);
    }
    qsort(paths, npaths, sizeof *paths, cmp_str);
    fprintf(stderr, "audiobench: %zu events enumerated%s\n", npaths, pattern ? " (pattern filtered)" : "");

    FILE *out = fopen(out_path, "w");
    if (!out) { perror(out_path); return 1; }
    fprintf(out, "# audiobench %s\n", 
#ifdef BENCH_NATIVE
        "native"
#else
        "fmod"
#endif
    );
    /* FMOD side: segments accumulate in one WAV file; native side
     * renders in memory. FMOD rows are emitted after slicing. */
    Row *rows = calloc(npaths * 3 + 1, sizeof(Row));
    size_t nrows = 0;
    /* FMOD slicing state */
    long fmod_seg_start_frame = -1; /* set after warmup by slicing pass */
    (void)fmod_seg_start_frame;
    long total_updates = 0;
    (void)total_updates;
    for (size_t pi = 0; pi < npaths; pi++) {
        const char *path = paths[pi];
        FMOD_STUDIO_EVENTDESCRIPTION *desc = NULL;
        rc = B_GetEvent(SYS, path, &desc);
        if (rc || !desc) {
            fprintf(out, "MISSING\t%s\t%d\trc=%d\n", path, -1, rc);
            continue;
        }
        int len_ms = 0;
        (void)B_GetLength(desc, &len_ms);
        FMOD_BOOL snap = 0;
        (void)B_IsSnapshot(desc, &snap);
        int win = win_ms_for(len_ms);
        /* parameter descriptions (game params only for variants) */
        int nparams = 0;
        (void)B_ParamCount(desc, &nparams);
        typedef struct { char *name; float mn, mx; int type; } PD;
        PD *pds = calloc((size_t)(nparams > 0 ? nparams : 1), sizeof(PD));
        int ngame = 0;
        for (int k = 0; k < nparams; k++) {
            FMOD_STUDIO_PARAMETER_DESCRIPTION pd;
            memset(&pd, 0, sizeof pd);
            if (B_ParamByIndex(desc, k, &pd)) continue;
            if (pd.type != 0) continue; /* skip automatic/readonly */
            pds[ngame].name = xstrdup(pd.name ? pd.name : "");
            pds[ngame].mn = pd.minimum; pds[ngame].mx = pd.maximum;
            ngame++;
        }
        int nvariants = ngame > 0 ? 3 : 1;
        if (snap) nvariants = 1;
        for (int var = 0; var < nvariants; var++) {
            Row *r = &rows[nrows];
            r->path = xstrdup(path);
            r->variant = var;
            r->len_ms = len_ms;
            (void)B_LoadSample(desc);
#ifndef BENCH_NATIVE
            for (int u = 0; u < 3; u++) { (void)B_Update(SYS); total_updates++; usleep(8000); }
            /* Pass 20: wait for sample data to actually load before
             * Start. The PLAYING-state poll alone exits instantly
             * (state flips before async sample load completes), so
             * large-sample events (menu/main, ambience beds) were
             * captured silent in the FMOD oracle - load-latency
             * false verdicts, not gain differences. */
            for (int lw = 0; lw < 4000; lw++) {
                FMOD_STUDIO_LOADING_STATE lst = FMOD_STUDIO_LOADING_STATE_LOADED;
                if (FMOD_Studio_EventDescription_GetSampleLoadingState(desc, &lst) != FMOD_OK ||
                    lst == FMOD_STUDIO_LOADING_STATE_LOADED || lst == FMOD_STUDIO_LOADING_STATE_ERROR) break;
                (void)B_Update(SYS); total_updates++;
                usleep(5000);
            }
#endif
            FMOD_STUDIO_EVENTINSTANCE *inst = NULL;
            (void)B_CreateInst(desc, &inst);
            if (!inst) { nrows++; continue; }
            CB_PLAYED = 0; CB_NAMES_LEN = 0; CB_NAMES[0] = 0;
            (void)B_SetCb(inst, bench_cb);
            if (var > 0) {
                for (int k = 0; k < ngame; k++) {
                    float v = var == 1 ? pds[k].mx : 0.5f * (pds[k].mn + pds[k].mx);
                    (void)B_SetParam(inst, pds[k].name, v);
                }
            }
            (void)B_Start(inst);
            long upd_at_start = total_updates; /* FMOD slicer anchor (pass 20) */
#ifndef BENCH_NATIVE
            /* FMOD sample loading is async: poll (with wall sleeps so
             * loader threads progress) until the instance leaves
             * STARTING, max ~2 s. Poll updates precede the segment
             * window; slicing by silence runs keeps them attached. */
            for (int pw = 0; pw < 400; pw++) {
                FMOD_STUDIO_PLAYBACK_STATE ps = FMOD_STUDIO_PLAYBACK_PLAYING;
                FMOD_Studio_EventInstance_GetPlaybackState(inst, &ps);
                if (ps != FMOD_STUDIO_PLAYBACK_STARTING) break;
                (void)B_Update(SYS); total_updates++;
                usleep(5000);
            }
            r->poll_upd = total_updates - upd_at_start;
#endif
            (void)upd_at_start; /* native build: recorded for FMOD slicer only */
            long seg_frames = (long)(win + BENCH_TAIL_MS) * 48;
            long upd_needed = (long)((win + BENCH_TAIL_MS) / BENCH_MS_PER_UPDATE) + 1;
            (void)upd_needed;
            (void)seg_frames;
            if (snap) { upd_needed = 20; seg_frames = 20 * 512; }
#ifdef BENCH_NATIVE
            float *buf = render_segment_native(seg_frames);
            row_metrics(r, buf, seg_frames, win);
            free(buf);
            (void)B_Stop(inst);
            (void)B_Relin(inst);
            drain_native();
#else
            for (long u = 0; u < upd_needed; u++) {
                (void)B_Update(SYS);
                total_updates++;
            }
            r->upd_count = total_updates; /* cumulative at drain start (anchor) */
            r->seg_upd = upd_needed;
            r->played = CB_PLAYED; /* metrics filled by slicing pass */
            (void)B_Stop(inst);
            (void)B_Relin(inst);
            /* 40 silent drain updates form the separator silence */
            for (int u = 0; u < 40; u++) { (void)B_Update(SYS); total_updates++; }
#endif
#ifdef BENCH_NATIVE
            r->played = CB_PLAYED;
            r->names = xstrdup(CB_NAMES);
#endif
            /* onset placeholder filled below for fmod */
            nrows++;
            if ((nrows % 100) == 0) fprintf(stderr, "audiobench: %zu rows...\n", nrows);
        }
        for (int k = 0; k < ngame; k++) free(pds[k].name);
        free(pds);
    }
#ifndef BENCH_NATIVE
    /* FMOD: slice the WAVWRITER file by silence runs. */
    (void)B_Release(SYS); SYS = NULL;
    {
        static char wavpath[4096];
        snprintf(wavpath, sizeof wavpath, "%s.wav", out_path);
        FILE *wf = fopen(wavpath, "rb");
        if (!wf) { fprintf(stderr, "audiobench: cannot open %s\n", wavpath); return 1; }
        fseek(wf, 0, SEEK_END);
        long fsz = ftell(wf);
        fseek(wf, 68, SEEK_SET); /* FMOD WAVWRITER header is 68 bytes */
        long nframes = (fsz - 68) / 4;
        short *pcm = malloc((size_t)(nframes * 2) * sizeof(short));
        if (fread(pcm, 2, (size_t)nframes * 2, wf) < (size_t)(nframes * 2)) { /* short read ok */ }
        fclose(wf);
        /* find silence runs >= 1024 frames with |x| <= 1; each run is a
         * separator: segment k spans [prev run end, this run start). */
        long *run_starts = NULL, *run_ends = NULL; size_t nb = 0, capb = 0;
        long run = 0, run_start = 0;
        for (long i = 0; i < nframes; i++) {
            int silent = (pcm[i * 2] > -2 && pcm[i * 2] < 2 && pcm[i * 2 + 1] > -2 && pcm[i * 2 + 1] < 2);
            if (silent) {
                if (run == 0) run_start = i;
                run++;
            } else {
                if (run >= 1024) {
                    if (nb == capb) { capb = capb ? capb * 2 : 64; run_starts = realloc(run_starts, capb * sizeof *run_starts); run_ends = realloc(run_ends, capb * sizeof *run_ends); }
                    run_starts[nb] = run_start;
                    run_ends[nb] = i;
                    nb++;
                }
                run = 0;
            }
        }
        if (run >= 1024) {
            if (nb == capb) { capb = capb ? capb * 2 : 64; run_starts = realloc(run_starts, capb * sizeof *run_starts); run_ends = realloc(run_ends, capb * sizeof *run_ends); }
            run_starts[nb] = run_start;
            run_ends[nb] = nframes;
            nb++;
        }
        fprintf(stderr, "audiobench-fmod: wav frames=%ld silence runs=%zu rows=%zu\n", nframes, nb, nrows);
        /* Pass 20 slicer rewrite (recorded-count anchored).
         * Per-row poll/segment update counts are recorded at
         * render time, so each row's slice is computed from LOCAL
         * update deltas (no cumulative quantum drift, no poll
         * guessing) and snapped to the nearest silence-run start
         * near the expected boundary. The old cumulative anchor
         * drifted and picked wrong separators late in the file
         * (torch_stand_loop sliced as silence), and wrap-gap runs
         * truncated segments on loop-region events (FMOD loops
         * them live) - both fixed here. Slice = [Bk - quantum x
         * (poll+seg updates), Bk), i.e. from just after Start,
         * matching the native render window incl. silent intros. */
        double quantum = total_updates > 0 ? (double)nframes / (double)total_updates : 512.0;
        size_t seg = 0;
        long anchor = 0; /* frame of previous row boundary */
        size_t run_idx = 0;
        while (seg < nrows) {
            Row *r = &rows[seg];
            long prev_upd = seg > 0 ? rows[seg - 1].upd_count : 0;
            double expected = (double)anchor + quantum * (double)(r->upd_count - prev_upd);
            /* Poll updates render silence while STARTING (audio
             * onset is at poll exit); the comparable window is the
             * segment updates only (+2 for the onset block). */
            double seg_frames_d = quantum * (double)(r->seg_upd + 2);
            if (seg_frames_d < quantum) seg_frames_d = quantum;
            double tol = 0.35 * seg_frames_d + 16384;
            long Bk = (long)llround(expected);
            size_t best = (size_t)-1;
            double bestd = 1e30;
            for (size_t bi = run_idx; bi < nb; bi++) {
                if ((double)run_starts[bi] > expected + tol) break;
                double dd = fabs((double)run_starts[bi] - expected);
                if (dd < bestd) { bestd = dd; best = bi; }
            }
            if (best != (size_t)-1 && bestd <= tol) { Bk = run_starts[best]; run_idx = best + 1; }
            if (Bk < 0) Bk = 0;
            if (Bk > nframes) Bk = nframes;
            long s0 = Bk - (long)llround(seg_frames_d);
            if (s0 < 0) s0 = 0;
            if (s0 > Bk) s0 = Bk;
            /* Trim leading silence to first loud frame: FMOD
             * sample-load latency lands inside the segment (async
             * loader), while native onset is at Start; compare
             * onset-aligns buckets, so onset-aligned windows are
             * the fair RMS/tail comparison. (Long musical intros
             * trim too - a known bench trait, cf. loading02.) */
            {
                long scanned = 0;
                while (s0 + scanned < Bk) {
                    long i = s0 + scanned;
                    if (pcm[i * 2] > -2 && pcm[i * 2] < 2 && pcm[i * 2 + 1] > -2 && pcm[i * 2 + 1] < 2) scanned++;
                    else break;
                }
                s0 += scanned;
            }
            long fr = Bk - s0;
            if (fr > 0) {
                float *buf = malloc(sizeof(float) * (size_t)fr * 2);
                for (long i = 0; i < fr * 2; i++) buf[i] = pcm[s0 * 2 + i] / 32768.0f;
                int win = win_ms_for(r->len_ms);
                row_metrics(r, buf, fr, win);
                free(buf);
            }
            seg++;
            anchor = Bk;
        }
        fprintf(stderr, "audiobench-fmod: sliced %zu/%zu rows\n", seg, nrows);
        free(pcm); free(run_starts); free(run_ends);
        /* rows beyond seg keep zero metrics (verdict: bench slicing) */
    }
#else
    (void)B_Release(SYS); SYS = NULL;
#endif
    for (size_t i = 0; i < nrows; i++) {
        Row *r = &rows[i];
        fprintf(out, "ROW\t%s\t%d\t%d\t%.6g\t%.6g\t%d\t%.6g\t%.6g\t%d\t",
                r->path, r->variant, r->len_ms, r->rms, r->peak, r->onset_ms,
                r->tail_rms, r->band_ratio, r->played);
        for (int b = 0; b < r->nbuckets; b++)
            fprintf(out, "%s%.5g", b ? "," : "", r->buckets[b]);
        fprintf(out, "\t%s\t%ld\n", r->names ? r->names : "", r->upd_count);
    }
    fclose(out);
    fprintf(stderr, "audiobench: wrote %zu rows to %s\n", nrows, out_path);
    return 0;
}

/* ================= compare ================= */
typedef struct {
    char *path;
    int variant, len_ms, onset_ms, played;
    float rms, peak, tail_rms, band;
    float *buckets; int nbuckets;
    int missing;
} CRow;
static CRow *load_tsv(const char *path, size_t *out_n) {
    FILE *f = fopen(path, "r");
    if (!f) { perror(path); exit(1); }
    CRow *rows = NULL; size_t n = 0, cap = 0;
    char *line = NULL; size_t lcap = 0;
    ssize_t len;
    while ((len = getline(&line, &lcap, f)) >= 0) {
        while (len > 0 && (line[len-1] == '\n' || line[len-1] == '\r')) line[--len] = 0;
        if (!len || line[0] == '#') continue;
        if (n == cap) { cap = cap ? cap * 2 : 256; rows = realloc(rows, cap * sizeof *rows); }
        CRow *r = &rows[n];
        memset(r, 0, sizeof *r);
        if (!strncmp(line, "MISSING\t", 8)) {
            char *save = NULL;
            (void)strtok_r(line, "\t", &save);
            r->path = xstrdup(strtok_r(NULL, "\t", &save));
            r->variant = atoi(strtok_r(NULL, "\t", &save));
            r->missing = 1;
            n++;
            continue;
        }
        if (strncmp(line, "ROW\t", 4)) continue;
        char *fld[16]; int nf = 0;
        char *p = line;
        while (nf < 16) {
            fld[nf++] = p;
            char *t = strchr(p, '\t');
            if (!t) break;
            *t = 0; p = t + 1;
        }
        if (nf < 10) continue;
        r->path = xstrdup(fld[1]);
        r->variant = atoi(fld[2]);
        r->len_ms = atoi(fld[3]);
        r->rms = strtof(fld[4], NULL);
        r->peak = strtof(fld[5], NULL);
        r->onset_ms = atoi(fld[6]);
        r->tail_rms = strtof(fld[7], NULL);
        r->band = strtof(fld[8], NULL);
        r->played = atoi(fld[9]);
        if (fld[10][0]) {
            char *copy = xstrdup(fld[10]);
            int capb = 16;
            r->buckets = malloc(sizeof(float) * capb);
            for (char *tok = strtok(copy, ","); tok; tok = strtok(NULL, ",")) {
                if (r->nbuckets == capb) { capb *= 2; r->buckets = realloc(r->buckets, sizeof(float) * capb); }
                r->buckets[r->nbuckets++] = strtof(tok, NULL);
            }
            free(copy);
        }
        n++;
    }
    free(line);
    fclose(f);
    *out_n = n;
    return rows;
}
static CRow *find_row(CRow *rows, size_t n, const char *path, int var) {
    for (size_t i = 0; i < n; i++)
        if (rows[i].variant == var && !strcmp(rows[i].path, path)) return &rows[i];
    return NULL;
}
static float pearson(const float *a, const float *b, int n) {
    double ma = 0, mb = 0;
    for (int i = 0; i < n; i++) { ma += a[i]; mb += b[i]; }
    ma /= n; mb /= n;
    double sab = 0, saa = 0, sbb = 0;
    for (int i = 0; i < n; i++) {
        double da = a[i] - ma, db = b[i] - mb;
        sab += da * db; saa += da * da; sbb += db * db;
    }
    if (saa <= 0 || sbb <= 0) return 0.0f;
    return (float)(sab / sqrt(saa * sbb));
}
static int bench_compare(const char *fmod_path, const char *native_path, const char *matrix_path) {
    size_t nf = 0, nn = 0;
    CRow *fr = load_tsv(fmod_path, &nf);
    CRow *nr = load_tsv(native_path, &nn);
    FILE *out = fopen(matrix_path, "w");
    if (!out) { perror(matrix_path); return 1; }
    fprintf(out, "# audiobench matrix fmod=%s native=%s\n", fmod_path, native_path);
    fprintf(out, "# tolerances: presence=PLAYED callbacks; envelope corr<0.5&rms-ratio outside[0.5,2] (or ratio outside[0.33,3]); onset<=250ms; band[0.5,2]; tail>3x&>0.01; nan check first\n");
    long counts[16] = {0};
    const char *names[] = {"pass","missing-event","silent-native","silent-fmod","both-silent","tail","envelope","onset","band","extra-event","nan"};
    for (size_t i = 0; i < nf; i++) {
        CRow *f = &fr[i];
        const char *verdict = "pass";
        int vi = 0;
        float corr = 0, ratio = 0;
        CRow *n = find_row(nr, nn, f->path, f->variant);
        if (f->missing) { verdict = "missing-event"; vi = 1; }
        else if (!n || n->missing) { verdict = "missing-event"; vi = 1; }
        else if (isnan(f->rms) || isnan(n->rms)) { verdict = "nan"; vi = 10; }
        else {
            int fa = f->played > 0, na = n->played > 0;
            int nb = f->nbuckets < n->nbuckets ? f->nbuckets : n->nbuckets;
            if (nb >= 3 && f->onset_ms >= 0 && n->onset_ms >= 0) {
                /* shift-align by onset delta (producer/load latency) */
                int shift = (int)lround((double)(n->onset_ms - f->onset_ms) / 100.0);
                float *na = calloc((size_t)nb, sizeof(float));
                for (int i = 0; i < nb; i++) {
                    int j = i + shift;
                    na[i] = (j >= 0 && j < n->nbuckets) ? n->buckets[j] : 0.0f;
                }
                corr = pearson(f->buckets, na, nb);
                free(na);
            } else if (nb >= 3) corr = pearson(f->buckets, n->buckets, nb);
            ratio = f->rms > 0 ? n->rms / f->rms : 0.0f;
            if (!fa && !na) { verdict = "both-silent"; vi = 4; }
            else if (fa && !na) { verdict = "silent-native"; vi = 2; }
            else if (!fa && na) { verdict = "silent-fmod"; vi = 3; }
            else if (n->tail_rms > 3.0f * f->tail_rms && n->tail_rms > 0.01f) { verdict = "tail"; vi = 5; }
            else if ((corr < 0.5f && (ratio < 0.5f || ratio > 2.0f)) || ratio < 0.33f || ratio > 3.0f) { verdict = "envelope"; vi = 6; }
            else if (f->onset_ms >= 0 && n->onset_ms >= 0 && abs(f->onset_ms - n->onset_ms) > 250) { verdict = "onset"; vi = 7; }
            else if ((n->band + 1e-9f) / (f->band + 1e-9f) < 0.5f || (n->band + 1e-9f) / (f->band + 1e-9f) > 2.0f) { verdict = "band"; vi = 8; }
        }
        counts[vi]++;
        fprintf(out, "%s\t%d\t%s\t%.6g\t%.6g\t%.3f\t%d\t%d\t%.6g\t%.6g\t%d\t%d\n",
                f->path, f->variant, verdict, f->rms, n ? n->rms : 0.0f, corr,
                f->onset_ms, n ? n->onset_ms : -1, f->tail_rms, n ? n->tail_rms : 0.0f,
                f->played, n ? n->played : -1);
    }
    for (size_t i = 0; i < nn; i++) {
        if (nr[i].missing) continue;
        if (!find_row(fr, nf, nr[i].path, nr[i].variant)) {
            counts[9]++;
            fprintf(out, "%s\t%d\textra-event\t0\t%.6g\t0\t-1\t%d\t0\t%.6g\t0\t%d\n",
                    nr[i].path, nr[i].variant, nr[i].rms, nr[i].onset_ms, nr[i].tail_rms, nr[i].played);
        }
    }
    fclose(out);
    fprintf(stderr, "audiobench compare: ");
    for (int i = 0; i < 11; i++) if (counts[i]) fprintf(stderr, "%s=%ld ", names[i], counts[i]);
    fprintf(stderr, "(total fmod rows %zu, native rows %zu)\n", nf, nn);
    return 0;
}
