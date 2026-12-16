#include <dlfcn.h>
#include <limits.h>
#include <math.h>
#include <unistd.h>
#include <stdarg.h>
#include <time.h>
#include <mach-o/dyld.h>
#include <os/lock.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "fmod.h"
#include "rt.h"
#include "hle.h"
#include "host.h"
#include "proc.h"

#ifdef FMOD_REAL_HEADERS  // every table entry has the SDK's prototype
#define FMOD_API_CHECK(ret, name, params) \
    _Static_assert(__builtin_types_compatible_p(__typeof__(&FMOD_##name), ret(*) params), #name);
FMOD_API(FMOD_API_CHECK)
#endif

enum { K_SYSTEM = 1, K_CORE, K_CHANNELGROUP, K_BANK, K_BUS, K_DESC, K_INSTANCE };
enum { SLOT_BITS = 20, SLOTS = 1 << SLOT_BITS };
enum { HOST_STACK = 64 << 20 };  // as thread.c: recompiled code keeps its C frames on the host stack

static const FmodApi *F;

typedef struct { void *host; uint32_t handle, user, cb, mask, next_free; char path[160]; int d_played, d_stopped, d_failed, d_started; } Entry; /* d_* = pass-29 dual primary callback counters */
static Entry *TAB;
static uint32_t NEXT_SLOT = 1, FREE_SLOT;
static os_unfair_lock LOCK = OS_UNFAIR_LOCK_INIT;

static uint32_t handle_new(uint32_t kind, void *host) {
    os_unfair_lock_lock(&LOCK);
    if (!TAB) TAB = calloc(SLOTS, sizeof *TAB);
    uint32_t n = FREE_SLOT;
    if (n) FREE_SLOT = TAB[n].next_free;
    else if (NEXT_SLOT < SLOTS) n = NEXT_SLOT++;
    else { fprintf(stderr, "fmod: out of handles\n"); exit(2); }
    Entry *e = &TAB[n];
    uint32_t gen = ((e->handle >> 24) + 1) & 0xff;
    *e = (Entry){.host = host, .handle = gen << 24 | n << 4 | kind};
    os_unfair_lock_unlock(&LOCK);
    return e->handle;
}
static Entry *entry(uint32_t h, uint32_t kind) {
    uint32_t n = h >> 4 & (SLOTS - 1);
    if (!TAB || (h & 15) != kind || !n) return NULL;
    Entry *e = &TAB[n];
    return __atomic_load_n(&e->handle, __ATOMIC_ACQUIRE) == h ? e : NULL;
}
static void *host_of(uint32_t h, uint32_t kind) {
    Entry *e = entry(h, kind);
    return e ? e->host : NULL;
}
static void handle_retire(uint32_t h, uint32_t kind) {
    os_unfair_lock_lock(&LOCK);
    Entry *e = entry(h, kind);
    if (e) {
        uint32_t n = e - TAB;
        e->host = NULL, e->next_free = FREE_SLOT, FREE_SLOT = n;
        __atomic_store_n(&e->handle, e->handle & 0xff000000u, __ATOMIC_RELEASE);  // keeps the generation
    }
    os_unfair_lock_unlock(&LOCK);
}

typedef struct Wrap { struct Wrap *next; void *host; uint32_t handle; } Wrap;
static Wrap *WRAPS[4096];
static os_unfair_lock WRAP_LOCK = OS_UNFAIR_LOCK_INIT;
static uint32_t wrap(uint32_t kind, void *host) {
    if (!host) return 0;
    Wrap **b = &WRAPS[((uintptr_t)host >> 4) * 0x9e3779b1u % 4096], *w;
    os_unfair_lock_lock(&WRAP_LOCK);
    for (w = *b; w && (w->host != host || (w->handle & 15) != kind); w = w->next) {}
    if (!w) {
        w = malloc(sizeof *w);
        *w = (Wrap){.next = *b, .host = host, .handle = handle_new(kind, host)};
        *b = w;
    }
    os_unfair_lock_unlock(&WRAP_LOCK);
    return w->handle;
}

// The game polls seven buses every frame (35,518 getBus calls in an 85 s
// menu trace, 99.7% of all FMOD calls with setters). GetBus is a pure
// path-to-object lookup, so cache successful results by (system, path);
// setters stay uncached pass-throughs (see docs/AUDIO-POC.md pass 2).
typedef struct { void *sys; char path[96]; uint32_t handle; } BusCache;
static BusCache BUSCACHE[64];
static int NBUSCACHE;

typedef struct Interned { struct Interned *next; uint32_t g; char s[]; } Interned;
static Interned *STRS[1024];
static uint32_t intern(const char *s) {
    if (!s) return 0;
    uint32_t hash = 0;
    for (const char *p = s; *p; p++) hash = hash * 31 + (uint8_t)*p;
    Interned **b = &STRS[hash % 1024], *n;
    os_unfair_lock_lock(&WRAP_LOCK);
    for (n = *b; n && strcmp(n->s, s); n = n->next) {}
    if (!n) {
        n = malloc(sizeof *n + strlen(s) + 1);
        n->next = *b, n->g = guest_strdup(s);
        strcpy(n->s, s);
        *b = n;
    }
    os_unfair_lock_unlock(&WRAP_LOCK);
    return n->g;
}

static FmodApi NATIVE;
/* Pass 32: populate a caller-provided table; publish only on complete
 * success (soft saved-FMOD requests must never half-publish). */
static const char *load_native_into(FmodApi *tbl) {
    static char err[PATH_MAX + 256];
    char dir[PATH_MAX], exe[PATH_MAX], path[PATH_MAX];
    const char *env = getenv("NOITAFORGE_FMOD");
    if (env) snprintf(dir, sizeof dir, "%s", env);
    else {
        uint32_t n = sizeof exe;
        if (_NSGetExecutablePath(exe, &n) || !realpath(exe, path)) return "can't find the launcher's directory";
        *strrchr(path, '/') = 0;
        snprintf(dir, sizeof dir, "%s/fmod_api/lib", path);
    }
    void *libs[2];
    const char *names[2] = {"libfmod.dylib", "libfmodstudio.dylib"};  // core first: studio links @rpath/libfmod.dylib
    for (int i = 0; i < 2; i++) {
        snprintf(path, sizeof path, "%s/%s", dir, names[i]);
        if (!(libs[i] = dlopen(path, RTLD_NOW | RTLD_GLOBAL))) {
            snprintf(err, sizeof err, "%s", dlerror());
            return err;
        }
    }
#define FMOD_API_SYM(ret, name, params)                                                                \
    if (!(*(void **)&tbl->name = dlsym(RTLD_DEFAULT, "FMOD_" #name))) {                                \
        snprintf(err, sizeof err, "%s has no FMOD_%s", dir, #name);                                    \
        return err;                                                                                    \
    }
    FMOD_API(FMOD_API_SYM)
#undef FMOD_API_SYM
    return NULL;
}
static const char *load_native(void) { return load_native_into(&NATIVE); }
static void trace_open(void);
static void pair_open(void);
/* Pass 28 (docs/AUDIO-PASS-27.md): structured paired-stream capture at
 * this backend boundary. NOITAFORGE_AUDIO_PAIR names a JSONL file (or
 * "-" for stderr); unset means zero records and no behavior change.
 * The same bridge hooks fire for the native and stock-FMOD backends,
 * so the two streams are directly joinable by poc/fmod-engine/
 * scenediff.py. "upd" is the Studio_System_Update call count (the
 * closest cross-backend frame proxy available here); "seq" is a
 * monotonic record sequence within one run. */
static FILE *PAIRF;
static os_unfair_lock PAIR_LOCK = OS_UNFAIR_LOCK_INIT;
static uint64_t PAIR_SEQ, UPDATE_SEQ;
static const char *pair_backend_name(void) {
    return F == &FMOD_NATIVE_SKELETON ? "native" : F == &FMOD_STUB ? "stub" : F ? "fmod" : "unknown";
}
static void pair_open(void) {
    const char *p = getenv("NOITAFORGE_AUDIO_PAIR");
    if (!p || PAIRF) return;
    PAIRF = !strcmp(p, "-") ? stderr : fopen(p, "w");
    if (!PAIRF) fprintf(stderr, "[noitaforge] NOITAFORGE_AUDIO_PAIR=%s: cannot open, paired capture off\n", p);
}
static char *pair_jesc(const char *s) {
    static _Thread_local char bufs[4][512];
    static _Thread_local int slot;
    char *buf = bufs[slot++ & 3]; /* rotate: one call may escape several strings */
    size_t n = 0;
    if (!s) s = "?";
    for (const char *p = s; *p && n + 7 < 512; p++) {
        unsigned char c = (unsigned char)*p;
        if (c == '"' || c == '\\') buf[n++] = '\\', buf[n++] = (char)c;
        else if (c < 0x20) n += (size_t)snprintf(buf + n, 512 - n, "\\u%04x", c);
        else buf[n++] = (char)c;
    }
    buf[n] = 0;
    return buf;
}
static double pair_num(double v) { return isfinite(v) ? v : 0.0; }
static void pair_log(const char *op, const char *fmt, ...) {
    if (!PAIRF) return;
    static int header_done;
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    uint64_t seq = __atomic_add_fetch(&PAIR_SEQ, 1, __ATOMIC_RELAXED);
    uint64_t upd = __atomic_load_n(&UPDATE_SEQ, __ATOMIC_RELAXED);
    os_unfair_lock_lock(&PAIR_LOCK);
    if (!__atomic_exchange_n(&header_done, 1, __ATOMIC_RELAXED))
        fprintf(PAIRF,
                "{\"seq\":0,\"t\":%lld.%03lld,\"upd\":%llu,\"backend\":\"%s\",\"op\":\"header\","
                "\"pair_version\":1,\"pid\":%d,\"seed_env\":\"%s\"}\n",
                (long long)ts.tv_sec, (long long)(ts.tv_nsec / 1000000), (unsigned long long)upd,
                pair_backend_name(), (int)getpid(), pair_jesc(getenv("NOITAFORGE_WORLD_SEED") ?: ""));
    fprintf(PAIRF, "{\"seq\":%llu,\"t\":%lld.%03lld,\"upd\":%llu,\"backend\":\"%s\",\"op\":\"%s\"",
            (unsigned long long)seq, (long long)ts.tv_sec, (long long)(ts.tv_nsec / 1000000),
            (unsigned long long)upd, pair_backend_name(), op);
    if (fmt && *fmt) {
        va_list ap;
        va_start(ap, fmt);
        fputc(',', PAIRF);
        vfprintf(PAIRF, fmt, ap);
        va_end(ap);
    }
    fputs("}\n", PAIRF);
    fflush(PAIRF);
    os_unfair_lock_unlock(&PAIR_LOCK);
}
/* Pass 29 dual-path mirror (docs/AUDIO-PASS-28-DUALPATH.md): dev-only
 * shadow behind the primary backend, env NOITAFORGE_AUDIO_DUAL=1.
 * The primary alone answers the guest (its callbacks are the only ones
 * delivered); every lifecycle call is also forwarded to the shadow
 * engine (stock FMOD NOSOUND when primary is native, native silent
 * render when primary is stock) under a handle map, and results are
 * compared at DSP-frame watermarks. First divergence freezes the
 * comparison and logs one [dual] FREEZE record to stderr; mirroring
 * continues but no further divergences are reported. Zero behavior
 * change when the env is unset. Never linked into shipped bundles as
 * an FMOD dependency: stock libraries are dlopen'd dev-only here. */
extern int fmod_native_render(float *out, int frames);
extern long fmod_native_mix_frames(void);
typedef FMOD_RESULT (*DualDspClockFn)(FMOD_CHANNELGROUP *, unsigned long long *, unsigned long long *);
static int DUAL_ON, DUAL_TRIED, DUAL_FROZEN, DUAL_SH_INITED;
static const FmodApi *DUAL_SH;
static FMOD_STUDIO_SYSTEM *DUAL_SH_SYS, *DUAL_PR_SYS;
static void *DUAL_SH_CORE, *DUAL_PR_CORE;
static FMOD_CHANNELGROUP *DUAL_SH_MASTER, *DUAL_PR_MASTER;
static DualDspClockFn DUAL_DSPCLOCK;
static uint64_t DUAL_SEQ, DUAL_PR_FRAMES, DUAL_SH_FRAMES, DUAL_INVALID_WINDOWS, DUAL_LAG_MAX, DUAL_UPDATES;
static int DUAL_MAX_PLAYED_DELTA;
static uint64_t DUAL_ANCHOR_PR, DUAL_ANCHOR_SH;
static int DUAL_ANCHORED;
static os_unfair_lock DUAL_LOCK = OS_UNFAIR_LOCK_INIT;
static os_unfair_lock DUAL_SH_LOCK = OS_UNFAIR_LOCK_INIT;
static void dual_log(const char *op, const char *fmt, ...) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    uint64_t seq = __atomic_add_fetch(&DUAL_SEQ, 1, __ATOMIC_RELAXED);
    os_unfair_lock_lock(&DUAL_LOCK);
    fprintf(stderr, "[dual] seq=%llu t=%lld.%03lld op=%s", (unsigned long long)seq,
            (long long)ts.tv_sec, (long long)(ts.tv_nsec / 1000000), op);
    if (fmt && *fmt) {
        va_list ap;
        va_start(ap, fmt);
        fputc(' ', stderr);
        vfprintf(stderr, fmt, ap);
        va_end(ap);
    }
    fputc('\n', stderr);
    fflush(stderr);
    os_unfair_lock_unlock(&DUAL_LOCK);
}
static void dual_freeze(const char *cls, const char *fmt, ...) {
    if (DUAL_FROZEN) return;
    DUAL_FROZEN = 1;
    char detail[512];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(detail, sizeof detail, fmt, ap);
    va_end(ap);
    int64_t alag = 0;
    if (DUAL_ANCHORED) {
        int64_t pd = (int64_t)(DUAL_PR_FRAMES - DUAL_ANCHOR_PR), sd = (int64_t)(DUAL_SH_FRAMES - DUAL_ANCHOR_SH);
        alag = pd - sd;
    }
    dual_log("FREEZE", "class=%s %s pr_frames=%llu sh_frames=%llu anchored_lag=%lld invalid=%llu",
             cls, detail, (unsigned long long)DUAL_PR_FRAMES, (unsigned long long)DUAL_SH_FRAMES,
             (long long)alag,
             (unsigned long long)DUAL_INVALID_WINDOWS);
}
typedef struct DualEnt {
    void *prim, *shad;
    uint32_t kind, pair, handle; /* primary bridge handle (instances) */
    int played, stopped, failed, started, destroyed, mismatch, drift_streak;
    struct DualEnt *next;
} DualEnt;
static DualEnt *DUAL_MAP[1024];
static uint32_t DUAL_PAIR_SEQ;
static DualEnt *dual_find(void *prim, uint32_t kind) {
    if (!prim) return NULL;
    DualEnt **b = &DUAL_MAP[((uintptr_t)prim >> 4) * 0x9e3779b1u % 1024];
    os_unfair_lock_lock(&DUAL_SH_LOCK);
    DualEnt *r = NULL;
    for (DualEnt *e = *b; e; e = e->next)
        if (e->prim == prim && e->kind == kind) { r = e; break; }
    os_unfair_lock_unlock(&DUAL_SH_LOCK);
    return r;
}
static DualEnt *dual_put(void *prim, uint32_t kind, void *shad, uint32_t handle) {
    if (!prim) return NULL;
    DualEnt **b = &DUAL_MAP[((uintptr_t)prim >> 4) * 0x9e3779b1u % 1024];
    os_unfair_lock_lock(&DUAL_SH_LOCK);
    DualEnt *e = NULL;
    for (e = *b; e; e = e->next)
        if (e->prim == prim && e->kind == kind) break;
    if (!e) {
        e = calloc(1, sizeof *e);
        e->prim = prim, e->kind = kind, e->pair = ++DUAL_PAIR_SEQ;
        e->next = *b, *b = e;
    }
    e->shad = shad;
    if (handle) e->handle = handle;
    os_unfair_lock_unlock(&DUAL_SH_LOCK);
    return e;
}
static void *dual_shadow_of(void *prim, uint32_t kind) {
    DualEnt *e = dual_find(prim, kind);
    return e && !e->destroyed ? e->shad : NULL;
}
static FMOD_RESULT dual_recorder(FMOD_STUDIO_EVENT_CALLBACK_TYPE type, FMOD_STUDIO_EVENTINSTANCE *ev, void *params) {
    (void)params;
    void *u = NULL;
    if (!DUAL_SH || !ev) return FM_OK;
    DUAL_SH->Studio_EventInstance_GetUserData(ev, &u);
    DualEnt *e = u;
    if (!e) return FM_OK;
    if (type == FM_EVENT_CALLBACK_SOUND_PLAYED) __atomic_add_fetch(&e->played, 1, __ATOMIC_RELAXED);
    else if (type == FM_EVENT_CALLBACK_SOUND_STOPPED) __atomic_add_fetch(&e->stopped, 1, __ATOMIC_RELAXED);
    else if (type == FM_EVENT_CALLBACK_START_FAILED) __atomic_add_fetch(&e->failed, 1, __ATOMIC_RELAXED);
    else if (type == FM_EVENT_CALLBACK_STARTED) __atomic_add_fetch(&e->started, 1, __ATOMIC_RELAXED);
    else if (type == FM_EVENT_CALLBACK_DESTROYED) __atomic_store_n(&e->destroyed, 1, __ATOMIC_RELAXED);
    return FM_OK;
}
#define DUAL_CB_MASK (FM_EVENT_CALLBACK_CREATED | FM_EVENT_CALLBACK_STARTING | FM_EVENT_CALLBACK_STARTED | \
                      FM_EVENT_CALLBACK_STOPPED | FM_EVENT_CALLBACK_DESTROYED | FM_EVENT_CALLBACK_START_FAILED | \
                      FM_EVENT_CALLBACK_SOUND_PLAYED | FM_EVENT_CALLBACK_SOUND_STOPPED)
static void dual_init(void) {
    DUAL_TRIED = 1;
    const char *e = getenv("NOITAFORGE_AUDIO_DUAL");
    if (!e || !*e || !strcmp(e, "0")) return;
    if (F == &FMOD_STUB) { dual_log("dual_disabled", "reason=stub-primary"); return; }
    if (F == &FMOD_NATIVE_SKELETON) {
        FmodApi tmp;
        memset(&tmp, 0, sizeof tmp);
        const char *err = load_native_into(&tmp);
        if (err) { dual_log("dual_disabled", "reason=stock-load-failed err=%s", err); return; }
        NATIVE = tmp;
        DUAL_SH = &NATIVE;
    } else {
        DUAL_SH = &FMOD_NATIVE_SKELETON;
        unsetenv("NOITAFORGE_NATIVE_AUDIO_OUT"); /* shadow native must stay silent */
    }
    if (F == &NATIVE || DUAL_SH == &NATIVE)
        DUAL_DSPCLOCK = (DualDspClockFn)dlsym(RTLD_DEFAULT, "FMOD_ChannelGroup_GetDSPClock");
    DUAL_ON = 1;
    dual_log("dual_init", "primary=%s shadow=%s dspclock=%d", pair_backend_name(),
             DUAL_SH == &FMOD_NATIVE_SKELETON ? "native" : "fmod", DUAL_DSPCLOCK != NULL);
}
static uint64_t dual_clock_of(FMOD_CHANNELGROUP *g, int is_native_side) {
    if (is_native_side) return (uint64_t)fmod_native_mix_frames();
    if (g && DUAL_DSPCLOCK) {
        unsigned long long v = 0;
        if (!DUAL_DSPCLOCK(g, &v, NULL)) return v;
    }
    return UPDATE_SEQ * 768ull; /* degraded fallback: ~16 ms updates at 48 kHz */
}
static void dual_compare_callbacks(void) {
    for (int b = 0; b < 1024 && !DUAL_FROZEN; b++) {
        /* snapshot-free walk: entries are only added on the guest
         * thread (this path); recorder touches atomics only */
        for (DualEnt *e = DUAL_MAP[b]; e; e = e->next) {
            if (e->kind != K_INSTANCE || !e->shad || e->destroyed) continue;
            Entry *pe = entry(e->handle, K_INSTANCE);
            if (!pe) continue;
            int pp = __atomic_load_n(&pe->d_played, __ATOMIC_RELAXED);
            int sp = __atomic_load_n(&e->played, __ATOMIC_RELAXED);
            int delta = pp > sp ? pp - sp : sp - pp;
            { int cur = __atomic_load_n(&DUAL_MAX_PLAYED_DELTA, __ATOMIC_RELAXED);
              if (delta > cur) __atomic_store_n(&DUAL_MAX_PLAYED_DELTA, delta, __ATOMIC_RELAXED); }
            /* Randomized scatter/sheet children legitimately draw
             * different counts on each engine; only a one-sided
             * missing/extra child set is a semantic divergence. */
            if ((pp == 0) != (sp == 0)) {
                if (++e->mismatch >= 10) {
                    dual_freeze("PLAYED_MISSING_OR_EXTRA", "pair=%u path=%s primary_played=%d shadow_played=%d primary_failed=%d shadow_failed=%d",
                                e->pair, pe->path[0] ? pe->path : "?", pp, sp,
                                __atomic_load_n(&pe->d_failed, __ATOMIC_RELAXED),
                                __atomic_load_n(&e->failed, __ATOMIC_RELAXED));
                    return;
                }
            } else {
                e->mismatch = 0;
            }
        }
    }
}
static void dual_advance(void) {
    DUAL_PR_FRAMES = dual_clock_of(DUAL_PR_MASTER, F == &FMOD_NATIVE_SKELETON);
    if (DUAL_SH == &FMOD_NATIVE_SKELETON) {
        static float scratch[1024];
        int budget = 32768;
        while (DUAL_SH_FRAMES + 512 <= DUAL_PR_FRAMES && budget >= 512) {
            fmod_native_render(scratch, 512);
            DUAL_SH_FRAMES += 512;
            budget -= 512;
        }
        if (DUAL_SH_FRAMES + 512 <= DUAL_PR_FRAMES) DUAL_INVALID_WINDOWS++;
        if (DUAL_SH_SYS) DUAL_SH->Studio_System_Update(DUAL_SH_SYS);
        DUAL_SH_FRAMES = dual_clock_of(NULL, 1);
    } else if (DUAL_SH_SYS) {
        DUAL_SH->Studio_System_Update(DUAL_SH_SYS);
        DUAL_SH_FRAMES = dual_clock_of(DUAL_SH_MASTER, 0);
    }
    if (!DUAL_ANCHORED && DUAL_PR_FRAMES > 0 && DUAL_SH_FRAMES > 0) {
        DUAL_ANCHOR_PR = DUAL_PR_FRAMES, DUAL_ANCHOR_SH = DUAL_SH_FRAMES, DUAL_ANCHORED = 1;
        dual_log("anchor", "pr=%llu sh=%llu (clock origins differ; lag measured from here)",
                 (unsigned long long)DUAL_ANCHOR_PR, (unsigned long long)DUAL_ANCHOR_SH);
    }
    if (!DUAL_ANCHORED) return; /* one clock not live yet: no lag judgement */
    uint64_t pd = DUAL_PR_FRAMES - DUAL_ANCHOR_PR, sd = DUAL_SH_FRAMES - DUAL_ANCHOR_SH;
    uint64_t lag = pd > sd ? pd - sd : sd - pd;
    if (lag > DUAL_LAG_MAX) DUAL_LAG_MAX = lag;
    if (lag > 4096) DUAL_INVALID_WINDOWS++;
    else if (!DUAL_FROZEN) dual_compare_callbacks();
    if (++DUAL_UPDATES % 600 == 0)
        dual_log("watermark", "pr_frames=%llu sh_frames=%llu lag=%llu max_lag=%llu invalid=%llu max_played_delta=%d frozen=%d",
                 (unsigned long long)DUAL_PR_FRAMES, (unsigned long long)DUAL_SH_FRAMES,
                 (unsigned long long)lag, (unsigned long long)DUAL_LAG_MAX,
                 (unsigned long long)DUAL_INVALID_WINDOWS,
                 __atomic_load_n(&DUAL_MAX_PLAYED_DELTA, __ATOMIC_RELAXED), DUAL_FROZEN);
}
static void dual_compare_ret(const char *op, uint32_t pair, int pret, int sret) {
    if (pret == sret || DUAL_FROZEN) return;
    dual_freeze("RET_MISMATCH", "op=%s pair=%u primary_ret=%d shadow_ret=%d", op, pair, pret, sret);
}

/* Cont56: lifted selection comes ONLY from main.c's single pre-mapping
 * derivation (nf_audio_lifted_resolved) — fmod.c never re-reads env for
 * selection. AUDIO_SOFT is read solely to label the status source
 * (2=saved) vs env-resolved (1). */
static int nf_lifted_selected(int *src_out) {
    const char *soft0 = getenv("NOITAFORGE_AUDIO_SOFT");
    if (src_out) *src_out = ((soft0 && !strcmp(soft0, "lifted-fmod")) || nf_audio_lifted_soft) ? 2 : 1;  // cont85: soft incl. raw-binary default candidate
    return nf_audio_lifted_resolved != 0;
}

/* Cont56 status semantics: guest Initialize rc=0 alone is NOT ready — the
 * endpoint decision (null plugin bound / AUHAL backend started) must
 * complete first. Consumers (sdl2 title, lua51 rows) read !audio_ready as
 * "unknown", so a not-ready id3 can never masquerade as a live backend. */
void nf_audio_lifted_initialized(void) {
    int src = 0;
    if (!nf_lifted_selected(&src)) return;
    nf_engines_publish_audio_ready(3, src, "lifted-fmod initialized (endpoint pending)", 0);
    fprintf(stderr, "[noitaforge] audio: lifted-fmod initialized (engine id=3 ready=0 endpoint-pending)\n");
}

void nf_audio_lifted_endpoint_ready(void) {
    int src = 0;
    if (!nf_lifted_selected(&src)) return;
    nf_engines_publish_audio_ready(3, src, "", 1);
    fprintf(stderr, "[noitaforge] audio: lifted-fmod endpoint ready (engine id=3 ready=1)\n");
}

static void select_backend(void) {
    if (F) return;
    trace_open();
    pair_open();
    /* Cont56 STATUS-ONLY lifted branch: lifted-fmod guest routing is
     * main.c's bind-time job (lift_null GA wrappers) — this F-table
     * selector must NEVER engage for it. Selection is main.c's single
     * pre-mapping derivation (nf_audio_lifted_resolved; env conflicts
     * die in main before mapping). Publishes engine id 3 ready=0 and
     * returns WITHOUT setting F (no guest objects enter this table;
     * F-table entry fails closed at create). */
    {
        int src = 0;
        if (nf_lifted_selected(&src)) {
            nf_engines_publish_audio_ready(3, src, "lifted-fmod not-bound", 0);
            fprintf(stderr, "[noitaforge] audio: lifted-fmod selected (status-only in fmod.c, ready=0 not-bound; guest routing is main.c binding)\n");
            return;
        }
    }
    const char *mode = getenv("NOITAFORGE_AUDIO");
    int explicit_override = mode != NULL; /* pass 32: any explicit env clears soft requests */
    if (mode && strcmp(mode, "stub") && strcmp(mode, "fmod") && strcmp(mode, "native")) {
        fprintf(stderr, "[noitaforge] NOITAFORGE_AUDIO=%s: expected fmod, stub or native\n", mode);
        mode = NULL;
    }
    if (mode && !strcmp(mode, "stub")) { F = &FMOD_STUB; nf_engines_publish_audio(0, 1, ""); return; }
    if (mode && !strcmp(mode, "native")) {
        F = &FMOD_NATIVE_SKELETON;
        nf_engines_publish_audio(1, 1, "");
        fprintf(stderr, "[noitaforge] audio: native backend active (resolver table%s)\n",
                getenv("NOITAFORGE_NATIVE_TABLE") ? "" : " absent: permissive");
        return;
    }
    /* Pass 32 soft request (saved settings via launcher/script): only
     * when NOITAFORGE_AUDIO is unset. Complete-or-nothing publish;
     * failure falls back to native with a log line, never exit(2). */
    if (!mode && !explicit_override) {
        const char *soft = getenv("NOITAFORGE_AUDIO_SOFT");
        if (soft && !strcmp(soft, "native")) {  // saved native, conveyed by the launch resolvers
            F = &FMOD_NATIVE_SKELETON;
            nf_engines_publish_audio(1, 2, "");
            fprintf(stderr, "[noitaforge] audio: native backend active (saved selection)\n");
            return;
        }
        if (soft && !strcmp(soft, "lifted-fallback")) {  // cont82: binary-level soft fallback (artifact failed AFTER resolver capability pass)
            F = &FMOD_NATIVE_SKELETON;
            nf_engines_publish_audio(1, 2, "lifted-fmod artifact unavailable (soft fallback)");
            fprintf(stderr, "[noitaforge] audio: native backend active (lifted-fmod soft fallback, artifact unavailable; source=native-fallback)\n");
            return;
        }
        if (soft && !strcmp(soft, "fallback")) {  // saved FMOD, launcher probe already failed
            F = &FMOD_NATIVE_SKELETON;
            nf_engines_publish_audio(1, 2, "FMOD unavailable (probe)");
            fprintf(stderr, "[noitaforge] saved FMOD unavailable (launch probe): using native backend\n");
            return;
        }
        if (soft && !strcmp(soft, "fmod")) {
            FmodApi tmp;
            memset(&tmp, 0, sizeof tmp);
            const char *err = load_native_into(&tmp);
            if (!err) {
                NATIVE = tmp;
                F = &NATIVE;
                nf_engines_publish_audio(2, 2, "");
                fprintf(stderr, "[noitaforge] audio: FMOD backend active (saved selection)%s\n",
                        getenv("NOITAFORGE_FMOD") ? " ($NOITAFORGE_FMOD)" : "");
                for (int t = FM_THREAD_TYPE_STUDIO_UPDATE; t <= FM_THREAD_TYPE_STUDIO_LOAD_SAMPLE; t++)
                    F->Thread_SetAttributes(t, FM_THREAD_AFFINITY_GROUP_DEFAULT, FM_THREAD_PRIORITY_DEFAULT, HOST_STACK);
                return;
            }
            fprintf(stderr, "[noitaforge] saved FMOD unavailable (%s): using native backend\n", err);
            F = &FMOD_NATIVE_SKELETON;
            nf_engines_publish_audio(1, 2, err);
            return;
        }
    }
    if (!mode) {
        /* Default backend (pass 10): the native skeleton replaces
         * FMOD out of the box; NOITAFORGE_AUDIO=fmod stays opt-in. */
        F = &FMOD_NATIVE_SKELETON;
        nf_engines_publish_audio(1, 0, "");
        fprintf(stderr, "[noitaforge] audio: native backend active (default; NOITAFORGE_AUDIO=fmod for FMOD)%s\n",
                getenv("NOITAFORGE_NATIVE_TABLE") ? "" : " (resolver table absent: permissive unless banks load)");
        return;
    }
    const char *err = load_native();
    if (!err) {
        F = &NATIVE;
        nf_engines_publish_audio(2, 1, "");
        fprintf(stderr, "[noitaforge] audio: native FMOD backend active%s\n",
                getenv("NOITAFORGE_FMOD") ? " ($NOITAFORGE_FMOD)" : "");
        for (int t = FM_THREAD_TYPE_STUDIO_UPDATE; t <= FM_THREAD_TYPE_STUDIO_LOAD_SAMPLE; t++)
            F->Thread_SetAttributes(t, FM_THREAD_AFFINITY_GROUP_DEFAULT, FM_THREAD_PRIORITY_DEFAULT, HOST_STACK);
        return;
    }
    if (mode) { fprintf(stderr, "[noitaforge] NOITAFORGE_AUDIO=fmod: %s\n", err); exit(2); }
    fprintf(stderr, "[noitaforge] no FMOD (%s; run the setup wizard's sound step): audio is silent\n", err);
    F = &FMOD_STUB;
    nf_engines_publish_audio(0, 0, err);
}

static CPU *callback_cpu(void) {
    if (!rt_thread_cpu) {  // a host thread of FMOD's: give it a guest thread
        CPU *c = calloc(1, sizeof *c);
        c->fpu_cw = 0x27f;
        rt_thread_init(c);
    }
    return rt_thread_cpu;
}
static uint32_t stack_copy(CPU *c, const void *p, uint32_t n) {  // below esp, 16-byte aligned
    c->esp = (c->esp - n) & ~15u;
    memcpy(P(c->esp), p, n);
    return c->esp;
}

// Optional session trace for the native-audio corpus: NOITAFORGE_AUDIO_TRACE
// names a file (or "-" for stderr) receiving one line per FMOD call and
// timeline callback. Off entirely when unset.
static FILE *TRACEF;
static const char *TRACE_PATH; /* pass 18: reopen target after fd death */
static os_unfair_lock TRACE_LOCK = OS_UNFAIR_LOCK_INIT;
static void trace_open(void) {
    const char *p = getenv("NOITAFORGE_AUDIO_TRACE");
    if (p && !TRACEF) TRACE_PATH = p, TRACEF = !strcmp(p, "-") ? stderr : fopen(p, "a");
}
static void tracef(const char *fmt, ...) {
    if (!TRACEF) return;
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    os_unfair_lock_lock(&TRACE_LOCK);
    fprintf(TRACEF, "t=%lld.%03lld ", (long long)ts.tv_sec, (long long)(ts.tv_nsec / 1000000));
    va_list ap;
    va_start(ap, fmt);
    vfprintf(TRACEF, fmt, ap);
    va_end(ap);
    fputc('\n', TRACEF);
    int bad = fflush(TRACEF) != 0 || ferror(TRACEF);
    os_unfair_lock_unlock(&TRACE_LOCK);
    if (bad && TRACEF != stderr) {
        /* Pass 18: fd died under us in a live session (guest file-API
         * translations closing host descriptors); reopen append. */
        fclose(TRACEF);
        TRACEF = TRACE_PATH ? fopen(TRACE_PATH, "a") : NULL;
        fprintf(stderr, "[noitaforge] audio trace write failed, reopened\n");
    }
}
static const char *desc_path(void *desc) {
    static _Thread_local char buf[256];
    int n = 0;
    buf[0] = 0;
    if (desc && F) F->Studio_EventDescription_GetPath(desc, buf, sizeof buf, &n);
    return buf[0] ? buf : "?";
}
static const char *inst_path(uint32_t h) {
    Entry *e = entry(h, K_INSTANCE);
    return e && e->path[0] ? e->path : "?";
}

static FMOD_RESULT event_callback(FMOD_STUDIO_EVENT_CALLBACK_TYPE type, FMOD_STUDIO_EVENTINSTANCE *ev, void *params) {
    void *u = NULL;
    F->Studio_EventInstance_GetUserData(ev, &u);
    uint32_t h = (uint32_t)(uintptr_t)u;
    Entry *e = entry(h, K_INSTANCE);
    if (PAIRF) {
        const char *p = e && e->path[0] ? e->path : "?";
        const char *tn = type == FM_EVENT_CALLBACK_SOUND_PLAYED ? "SOUND_PLAYED"
            : type == FM_EVENT_CALLBACK_SOUND_STOPPED ? "SOUND_STOPPED"
            : type == FM_EVENT_CALLBACK_TIMELINE_MARKER ? "TIMELINE_MARKER"
            : type == FM_EVENT_CALLBACK_TIMELINE_BEAT ? "TIMELINE_BEAT"
            : type == FM_EVENT_CALLBACK_NESTED_TIMELINE_BEAT ? "NESTED_TIMELINE_BEAT"
            : type == FM_EVENT_CALLBACK_START_FAILED ? "START_FAILED"
            : type == FM_EVENT_CALLBACK_STARTED ? "STARTED"
            : type == FM_EVENT_CALLBACK_STARTING ? "STARTING"
            : type == FM_EVENT_CALLBACK_STOPPED ? "STOPPED"
            : type == FM_EVENT_CALLBACK_DESTROYED ? "DESTROYED"
            : type == FM_EVENT_CALLBACK_CREATED ? "CREATED" : "?";
        if (params && type == FM_EVENT_CALLBACK_TIMELINE_MARKER) {
            const FMOD_STUDIO_TIMELINE_MARKER_PROPERTIES *m = params;
            pair_log("callback", "\"path\":\"%s\",\"handle\":%u,\"cb_type\":%u,\"cb\":\"%s\",\"name\":\"%s\",\"pos\":%d", pair_jesc(p), h, (unsigned)type, tn, pair_jesc(m->name ? m->name : "?"), m->position);
        } else if (params && F == &FMOD_NATIVE_SKELETON && (type == FM_EVENT_CALLBACK_SOUND_PLAYED || type == FM_EVENT_CALLBACK_SOUND_STOPPED)) {
            const FMOD_STUDIO_SOUND_INFO *s = params;
            pair_log("callback", "\"path\":\"%s\",\"handle\":%u,\"cb_type\":%u,\"cb\":\"%s\",\"sound_name\":\"%s\",\"subsound\":%d", pair_jesc(p), h, (unsigned)type, tn, pair_jesc(s->name_or_data ? s->name_or_data : "?"), s->subsoundindex);
        } else if (params && type == FM_EVENT_CALLBACK_TIMELINE_BEAT) {
            const int *b = params;
            pair_log("callback", "\"path\":\"%s\",\"handle\":%u,\"cb_type\":%u,\"cb\":\"%s\",\"pos\":%d", pair_jesc(p), h, (unsigned)type, tn, b[2]);
        } else {
            pair_log("callback", "\"path\":\"%s\",\"handle\":%u,\"cb_type\":%u,\"cb\":\"%s\"", pair_jesc(p), h, (unsigned)type, tn);
        }
    }
    if (TRACEF) {
        const char *p = e && e->path[0] ? e->path : "?";
        if (params && type == FM_EVENT_CALLBACK_TIMELINE_BEAT) {
            const int *b = params;
            float tempo;
            memcpy(&tempo, params + 12, 4);
            tracef("cb_beat %s handle=%#x bar=%d beat=%d pos=%d tempo=%g sig=%d/%d", p, h, b[0], b[1], b[2], tempo, b[4], b[5]);
        } else if (params && type == FM_EVENT_CALLBACK_TIMELINE_MARKER) {
            const FMOD_STUDIO_TIMELINE_MARKER_PROPERTIES *m = params;
            tracef("cb_marker %s handle=%#x name=%s pos=%d", p, h, m->name ? m->name : "?", m->position);
        } else if (params && type == FM_EVENT_CALLBACK_NESTED_TIMELINE_BEAT) {
            const int *b = (const int *)((const char *)params + 16);
            float tempo;
            memcpy(&tempo, (const char *)params + 28, 4);
            tracef("cb_nested_beat %s handle=%#x bar=%d beat=%d pos=%d tempo=%g sig=%d/%d", p, h, b[0], b[1], b[2], tempo, b[4], b[5]);
        } else if (params && F == &FMOD_NATIVE_SKELETON &&
                   (type == FM_EVENT_CALLBACK_SOUND_PLAYED || type == FM_EVENT_CALLBACK_SOUND_STOPPED)) {
            /* Native-backend params are our FMOD_STUDIO_SOUND_INFO (pass 8);
             * stock FMOD's params do not match the public struct layout on
             * this build (oracle probe), so they are never dereferenced. */
            const FMOD_STUDIO_SOUND_INFO *s = params;
            tracef("cb_sound type=%#x %s handle=%#x name=%s mode=%#x subsound=%d", type, p, h,
                   s->name_or_data ? s->name_or_data : "?", s->mode, s->subsoundindex);
        } else {
            tracef("cb_type=%#x %s handle=%#x", type, p, h);
        }
    }
    if (DUAL_ON && e) {
        if (type == FM_EVENT_CALLBACK_SOUND_PLAYED) __atomic_add_fetch(&e->d_played, 1, __ATOMIC_RELAXED);
        else if (type == FM_EVENT_CALLBACK_SOUND_STOPPED) __atomic_add_fetch(&e->d_stopped, 1, __ATOMIC_RELAXED);
        else if (type == FM_EVENT_CALLBACK_START_FAILED) __atomic_add_fetch(&e->d_failed, 1, __ATOMIC_RELAXED);
        else if (type == FM_EVENT_CALLBACK_STARTED) __atomic_add_fetch(&e->d_started, 1, __ATOMIC_RELAXED);
    }
    FMOD_RESULT r = FM_OK;
    if (e && e->cb && e->mask & type) {
        CPU *c = callback_cpu();
        uint32_t sp = c->esp, gp = 0;
        if (params && type == FM_EVENT_CALLBACK_TIMELINE_MARKER) {
            const FMOD_STUDIO_TIMELINE_MARKER_PROPERTIES *m = params;
            uint32_t name = stack_copy(c, m->name, strlen(m->name) + 1);
            gp = stack_copy(c, (uint32_t[]){name, (uint32_t)m->position}, 8);
        } else if (params && type == FM_EVENT_CALLBACK_TIMELINE_BEAT) {
            gp = stack_copy(c, params, 24);  // {bar, beat, position, tempo, time signature upper, lower}
        } else if (params && type == FM_EVENT_CALLBACK_NESTED_TIMELINE_BEAT) {
            gp = stack_copy(c, params, 40);  // {event GUID, beat properties}
        } else if (params && (type == FM_EVENT_CALLBACK_SOUND_PLAYED || type == FM_EVENT_CALLBACK_SOUND_STOPPED)) {
            /* Guest FMOD_STUDIO_SOUND_INFO is 156 bytes of 4-byte fields:
             * {name_or_data, mode, exinfo[36], subsoundindex}. Pass a valid
             * zeroed guest struct (name = "" for stock FMOD, whose params
             * do not match the public layout here and which the guest
             * demonstrably ignores - it ran live receiving NULL; the native
             * backend's name/mode/subsound are marshalled field by field). */
            uint32_t buf[39] = {0};
            if (F == &FMOD_NATIVE_SKELETON) {
                const FMOD_STUDIO_SOUND_INFO *s = params;
                buf[0] = intern(s->name_or_data ? s->name_or_data : "");
                buf[1] = s->mode;
                buf[38] = (uint32_t)s->subsoundindex;
            } else {
                buf[0] = intern("");
            }
            gp = stack_copy(c, buf, sizeof buf);
        }
        r = (FMOD_RESULT)call_guest(c, e->cb, 3, (uint32_t[]){type, h, gp});
        c->esp = sp;
    }
    if (type == FM_EVENT_CALLBACK_DESTROYED) handle_retire(h, K_INSTANCE);
    return r;
}

static uint32_t SYS_CB;  // the game's system callback (one Studio system)
static FMOD_RESULT system_callback(FMOD_STUDIO_SYSTEM *sys, FMOD_STUDIO_SYSTEM_CALLBACK_TYPE type, void *data, void *user) {
    (void)user;
    uint32_t cb = __atomic_load_n(&SYS_CB, __ATOMIC_ACQUIRE);
    if (!cb) return FM_OK;
    uint32_t gdata = type == FM_SYSTEM_CALLBACK_BANK_UNLOAD ? wrap(K_BANK, data) : 0;
    return (FMOD_RESULT)call_guest(callback_cpu(), cb, 4, (uint32_t[]){wrap(K_SYSTEM, sys), type, gdata, 0});
}

#define OBJ(type, kind, n)                                                  \
    type *o = host_of(ARG(n), kind);                                        \
    if (!o) { ret_i32(c, FM_ERR_INVALID_HANDLE); return; }
#define GP(n) host_ptr(ARG(n))
#define RET(call) ret_i32(c, (uint32_t)(call))
static void out32(uint32_t p, uint32_t v) { if (p) wr32(p, v); }

HOST(fmod, getMasterChannelGroup, "?getMasterChannelGroup@System@FMOD@@QAG?AW4FMOD_RESULT@@PAPAVChannelGroup@2@@Z", 8) {
    OBJ(FMOD_SYSTEM, K_CORE, 0);
    FMOD_CHANNELGROUP *g = NULL;
    FMOD_RESULT r = F->System_GetMasterChannelGroup(o, &g);
    DUAL_PR_MASTER = g;
    if (DUAL_ON && DUAL_SH_CORE) {
        FMOD_CHANNELGROUP *shg = NULL;
        if (!DUAL_SH->System_GetMasterChannelGroup(DUAL_SH_CORE, &shg)) {
            DUAL_SH_MASTER = shg;
            dual_put(g, K_CHANNELGROUP, shg, 0);
        }
    }
    out32(ARG(1), wrap(K_CHANNELGROUP, g)), RET(r);
}
HOST(fmod, getVersion, "?getVersion@System@FMOD@@QAG?AW4FMOD_RESULT@@PAI@Z", 8) { OBJ(FMOD_SYSTEM, K_CORE, 0); RET(F->System_GetVersion(o, GP(1))); }
HOST(fmod, set3DSettings, "?set3DSettings@System@FMOD@@QAG?AW4FMOD_RESULT@@MMM@Z", 16) {
    OBJ(FMOD_SYSTEM, K_CORE, 0);
    FMOD_RESULT r = F->System_Set3DSettings(o, ARG_F32(1), ARG_F32(2), ARG_F32(3));
    pair_log("set3DSettings", "\"a\":%g,\"b\":%g,\"c\":%g,\"ret\":%d", pair_num(ARG_F32(1)), pair_num(ARG_F32(2)), pair_num(ARG_F32(3)), (int)r);
    if (DUAL_ON && DUAL_SH_CORE) DUAL_SH->System_Set3DSettings(DUAL_SH_CORE, ARG_F32(1), ARG_F32(2), ARG_F32(3));
    RET(r);
}
HOST(fmod, setDSPBufferSize, "?setDSPBufferSize@System@FMOD@@QAG?AW4FMOD_RESULT@@IH@Z", 12) {
    OBJ(FMOD_SYSTEM, K_CORE, 0);
    { FMOD_RESULT r = F->System_SetDSPBufferSize(o, ARG(1), (int32_t)ARG(2));
      if (DUAL_ON && DUAL_SH_CORE) DUAL_SH->System_SetDSPBufferSize(DUAL_SH_CORE, ARG(1), (int32_t)ARG(2));
      RET(r); }
}
HOST(fmod, setOutput, "?setOutput@System@FMOD@@QAG?AW4FMOD_RESULT@@W4FMOD_OUTPUTTYPE@@@Z", 8) {
    OBJ(FMOD_SYSTEM, K_CORE, 0);
    { FMOD_RESULT r = F->System_SetOutput(o, (FMOD_OUTPUTTYPE)ARG(1));
      if (DUAL_ON && DUAL_SH_CORE)
          DUAL_SH->System_SetOutput(DUAL_SH_CORE, DUAL_SH == &NATIVE ? (FMOD_OUTPUTTYPE)FM_OUTPUTTYPE_NOSOUND : (FMOD_OUTPUTTYPE)ARG(1));
      RET(r); }
}
HOST(fmod, setSoftwareChannels, "?setSoftwareChannels@System@FMOD@@QAG?AW4FMOD_RESULT@@H@Z", 8) {
    OBJ(FMOD_SYSTEM, K_CORE, 0);
    { FMOD_RESULT r = F->System_SetSoftwareChannels(o, (int32_t)ARG(1));
      if (DUAL_ON && DUAL_SH_CORE) DUAL_SH->System_SetSoftwareChannels(DUAL_SH_CORE, (int32_t)ARG(1));
      RET(r); }
}
HOST(fmod, cc_setVolume, "?setVolume@ChannelControl@FMOD@@QAG?AW4FMOD_RESULT@@M@Z", 8) {  // on the master channel group
    OBJ(FMOD_CHANNELGROUP, K_CHANNELGROUP, 0);
    tracef("master_setVolume val=%g", ARG_F32(1));
    pair_log("master_setVolume", "\"val\":%g", pair_num(ARG_F32(1)));
    { FMOD_RESULT r = F->ChannelGroup_SetVolume(o, ARG_F32(1));
      if (DUAL_ON) { void *shg = dual_shadow_of(o, K_CHANNELGROUP); if (shg) DUAL_SH->ChannelGroup_SetVolume(shg, ARG_F32(1)); }
      RET(r); }
}

HOST(fmodstudio, create, "?create@System@Studio@FMOD@@SG?AW4FMOD_RESULT@@PAPAV123@I@Z", 8) {
    select_backend();
    if (!F) {  // cont55 fail-closed: lifted (or any F-less) selection must never null-deref the F-table
        fprintf(stderr, "[noitaforge] audio: FMOD create refused: no backend table bound (lifted routing is main.c bind-time; F-table entry is a mixed-routing error)\n");
        out32(ARG(0), 0);
        RET(FM_ERR_INVALID_HANDLE);
        return;
    }
    FMOD_STUDIO_SYSTEM *s = NULL;
    FMOD_RESULT r = F->Studio_System_Create(&s, ARG(1));
    if (!DUAL_TRIED) dual_init();
    if (DUAL_ON && s && !r) {
        FMOD_STUDIO_SYSTEM *shs = NULL;
        FMOD_SYSTEM *shc = NULL;
        int sr = DUAL_SH->Studio_System_Create(&shs, ARG(1));
        DUAL_PR_SYS = s, DUAL_SH_SYS = shs;
        DUAL_FROZEN = 0, DUAL_SH_INITED = 0, DUAL_PR_FRAMES = DUAL_SH_FRAMES = 0, DUAL_ANCHORED = 0;
        dual_put(s, K_SYSTEM, shs, 0);
        if (!sr && shs && !DUAL_SH->Studio_System_GetCoreSystem(shs, &shc)) DUAL_SH_CORE = shc;
        dual_compare_ret("sys_create", 0, r, sr);
    }
    out32(ARG(0), wrap(K_SYSTEM, s)), RET(r);
}
HOST(fmodstudio, sys_initialize, "?initialize@System@Studio@FMOD@@QAG?AW4FMOD_RESULT@@HIIPAX@Z", 20) {
    OBJ(FMOD_STUDIO_SYSTEM, K_SYSTEM, 0);
    void *extra = GP(4);  // the WAV writer's file name, if the game chose that output
    const char *wav = getenv("NOITAFORGE_AUDIO_WAV");  // record the mix instead of playing it, to check audio without ears
    FMOD_SYSTEM *core = NULL;
    /* Cont62 FAIL-CLOSED (was fail-open): if the silent WAVWRITER output
     * cannot be selected, abort BEFORE Initialize — never fall through
     * to the game's automatic device output. No device fallback. */
    if (wav) {
        if (F->Studio_System_GetCoreSystem(o, &core) != FM_OK || F->System_SetOutput(core, FM_OUTPUTTYPE_WAVWRITER) != FM_OK) {
            fprintf(stderr, "[noitaforge] NOITAFORGE_AUDIO_WAV: WAVWRITER selection failed (GetCoreSystem/SetOutput); aborting before Initialize (fail-closed, NO device output opened)\n");
            RET(FM_ERR_INVALID_PARAM);
            return;
        }
        extra = (void *)wav;
    }
    FMOD_RESULT r = F->Studio_System_Initialize(o, (int32_t)ARG(1), ARG(2), ARG(3), extra);
    tracef("sys_initialize channels=%d flags=%#x coreflags=%#x -> %d", (int32_t)ARG(1), ARG(2), ARG(3), r);
    pair_log("sys_initialize", "\"ret\":%d", (int)r);
    if (DUAL_ON && DUAL_SH_SYS && !DUAL_SH_INITED) {
        int sr = DUAL_SH->Studio_System_Initialize(DUAL_SH_SYS, (int32_t)ARG(1), ARG(2) | FM_STUDIO_INIT_SYNCHRONOUS_UPDATE, ARG(3), NULL);
        DUAL_SH_INITED = 1;
        dual_compare_ret("sys_initialize", 0, r, sr);
    }
    RET(r);
}
HOST(fmodstudio, sys_release, "?release@System@Studio@FMOD@@QAG?AW4FMOD_RESULT@@XZ", 4) {
    OBJ(FMOD_STUDIO_SYSTEM, K_SYSTEM, 0);
    FMOD_RESULT r = F->Studio_System_Release(o);
    handle_retire(ARG(0), K_SYSTEM);
    if (DUAL_ON && DUAL_SH_SYS) {
        dual_log("dual_summary", "pr_frames=%llu sh_frames=%llu max_lag=%llu invalid=%llu frozen=%d",
                 (unsigned long long)DUAL_PR_FRAMES, (unsigned long long)DUAL_SH_FRAMES,
                 (unsigned long long)DUAL_LAG_MAX, (unsigned long long)DUAL_INVALID_WINDOWS, DUAL_FROZEN);
        DUAL_SH->Studio_System_Release(DUAL_SH_SYS);
        os_unfair_lock_lock(&DUAL_SH_LOCK);
        for (int b = 0; b < 1024; b++) {
            DualEnt *e = DUAL_MAP[b];
            while (e) { DualEnt *nx = e->next; free(e); e = nx; }
            DUAL_MAP[b] = NULL;
        }
        os_unfair_lock_unlock(&DUAL_SH_LOCK);
        DUAL_SH_SYS = NULL, DUAL_SH_CORE = NULL, DUAL_SH_MASTER = NULL, DUAL_PR_MASTER = NULL, DUAL_SH_INITED = 0;
    }
    RET(r);
}
HOST(fmodstudio, sys_update, "?update@System@Studio@FMOD@@QAG?AW4FMOD_RESULT@@XZ", 4) {
    OBJ(FMOD_STUDIO_SYSTEM, K_SYSTEM, 0);
    __atomic_add_fetch(&UPDATE_SEQ, 1, __ATOMIC_RELAXED);
    { FMOD_RESULT r = F->Studio_System_Update(o);
      if (DUAL_ON && DUAL_SH_INITED) dual_advance();
      RET(r); }
}
HOST(fmodstudio, sys_isValid, "?isValid@System@Studio@FMOD@@QBG_NXZ", 4) {
    void *o = host_of(ARG(0), K_SYSTEM);
    ret_i32(c, o && F->Studio_System_IsValid(o));
}
HOST(fmodstudio, getCoreSystem, "?getCoreSystem@System@Studio@FMOD@@QBG?AW4FMOD_RESULT@@PAPAV13@@Z", 8) {
    OBJ(FMOD_STUDIO_SYSTEM, K_SYSTEM, 0);
    FMOD_SYSTEM *core = NULL;
    FMOD_RESULT r = F->Studio_System_GetCoreSystem(o, &core);
    DUAL_PR_CORE = core;
    if (DUAL_ON && DUAL_SH_SYS) {
        FMOD_SYSTEM *shc = NULL;
        if (!DUAL_SH->Studio_System_GetCoreSystem(DUAL_SH_SYS, &shc)) {
            DUAL_SH_CORE = shc;
            dual_put(core, K_CORE, shc, 0);
        }
    }
    out32(ARG(1), wrap(K_CORE, core)), RET(r);
}
HOST(fmodstudio, getBus, "?getBus@System@Studio@FMOD@@QBG?AW4FMOD_RESULT@@PBDPAPAVBus@23@@Z", 12) {
    OBJ(FMOD_STUDIO_SYSTEM, K_SYSTEM, 0);
    const char *path = ARG_STR(1);
    uint32_t hit = 0;
    os_unfair_lock_lock(&WRAP_LOCK);
    for (int i = 0; i < NBUSCACHE; i++)
        if (BUSCACHE[i].sys == o && path && !strcmp(BUSCACHE[i].path, path)) hit = BUSCACHE[i].handle;
    os_unfair_lock_unlock(&WRAP_LOCK);
    if (hit) {
        tracef("getBus %s handle=%#x -> 0 (cached)", path, hit);
        out32(ARG(2), hit), RET(0);
        return;
    }
    FMOD_STUDIO_BUS *b = NULL;
    FMOD_RESULT r = F->Studio_System_GetBus(o, path, &b);
    uint32_t h = wrap(K_BUS, b);
    tracef("getBus %s handle=%#x -> %d", path, h, r);
    pair_log("getBus", "\"path\":\"%s\",\"handle\":%u,\"ret\":%d", pair_jesc(path), h, (int)r);
    if (DUAL_ON && DUAL_SH_SYS && b) {
        FMOD_STUDIO_BUS *shb = NULL;
        int sr = DUAL_SH->Studio_System_GetBus(DUAL_SH_SYS, path, &shb);
        dual_put(b, K_BUS, shb, 0);
        dual_compare_ret("getBus", 0, r, sr);
    }
    out32(ARG(2), h);
    if (!r && b && path && strlen(path) < sizeof BUSCACHE[0].path) {
        os_unfair_lock_lock(&WRAP_LOCK);
        if (NBUSCACHE < (int)(sizeof BUSCACHE / sizeof BUSCACHE[0])) {
            BUSCACHE[NBUSCACHE] = (BusCache){.sys = o, .handle = h};
            strcpy(BUSCACHE[NBUSCACHE].path, path);
            NBUSCACHE++;
        }
        os_unfair_lock_unlock(&WRAP_LOCK);
    }
    RET(r);
}
HOST(fmodstudio, getEvent, "?getEvent@System@Studio@FMOD@@QBG?AW4FMOD_RESULT@@PBDPAPAVEventDescription@23@@Z", 12) {
    OBJ(FMOD_STUDIO_SYSTEM, K_SYSTEM, 0);
    FMOD_STUDIO_EVENTDESCRIPTION *d = NULL;
    FMOD_RESULT r = F->Studio_System_GetEvent(o, ARG_STR(1), &d);
    tracef("getEvent %s -> %d", ARG_STR(1), r);
    if (r) pair_log("getEvent", "\"path\":\"%s\",\"ret\":%d", pair_jesc(ARG_STR(1)), (int)r);
    if (DUAL_ON && DUAL_SH_SYS) {
        FMOD_STUDIO_EVENTDESCRIPTION *shd = NULL;
        int sr = DUAL_SH->Studio_System_GetEvent(DUAL_SH_SYS, ARG_STR(1), &shd);
        dual_put(d, K_DESC, shd, 0);
        dual_compare_ret("getEvent", 0, r, sr);
        if (r != sr) { /* ret mismatch already froze; keep mapping best-effort */ }
    }
    out32(ARG(2), wrap(K_DESC, d)), RET(r);
}
HOST(fmodstudio, loadBankFile, "?loadBankFile@System@Studio@FMOD@@QAG?AW4FMOD_RESULT@@PBDIPAPAVBank@23@@Z", 16) {
    OBJ(FMOD_STUDIO_SYSTEM, K_SYSTEM, 0);
    char path[PATH_MAX];
    if (!ARG(1) || !host_path(ARG_STR(1), path, sizeof path)) { ret_i32(c, 18); return; }  // FMOD_ERR_FILE_NOTFOUND
    FMOD_STUDIO_BANK *b = NULL;
    FMOD_RESULT r = F->Studio_System_LoadBankFile(o, path, ARG(2), &b);
    tracef("loadBankFile %s flags=%#x -> %d", path, ARG(2), r);
    if (DUAL_ON && DUAL_SH_SYS) {
        FMOD_STUDIO_BANK *shb = NULL;
        int sr = DUAL_SH->Studio_System_LoadBankFile(DUAL_SH_SYS, path, ARG(2), &shb);
        dual_put(b, K_BANK, shb, 0);
        dual_compare_ret("loadBankFile", 0, r, sr);
    }
    out32(ARG(3), wrap(K_BANK, b)), RET(r);
}
HOST(fmodstudio, sys_setCallback, "?setCallback@System@Studio@FMOD@@QAG?AW4FMOD_RESULT@@P6G?AW44@PAUFMOD_STUDIO_SYSTEM@@IPAX1@ZI@Z", 12) {
    OBJ(FMOD_STUDIO_SYSTEM, K_SYSTEM, 0);
    __atomic_store_n(&SYS_CB, ARG(1), __ATOMIC_RELEASE);
    tracef("sys_setCallback cb=%#x mask=%#x", ARG(1), ARG(2));
    RET(F->Studio_System_SetCallback(o, ARG(1) ? system_callback : NULL, ARG(2)));
}
HOST(fmodstudio, setListenerAttributes, "?setListenerAttributes@System@Studio@FMOD@@QAG?AW4FMOD_RESULT@@HPBUFMOD_3D_ATTRIBUTES@@PBUFMOD_VECTOR@@@Z", 16) {
    OBJ(FMOD_STUDIO_SYSTEM, K_SYSTEM, 0);
    if (TRACEF && GP(2)) {
        const FMOD_3D_ATTRIBUTES *a = GP(2);
        tracef("setListenerAttributes idx=%d pos=%g,%g,%g", (int32_t)ARG(1), a->position.x, a->position.y, a->position.z);
    }
    if (PAIRF && GP(2)) {
        const FMOD_3D_ATTRIBUTES *a = GP(2);
        pair_log("setListenerAttributes", "\"idx\":%d,\"x\":%g,\"y\":%g,\"z\":%g", (int32_t)ARG(1), pair_num(a->position.x), pair_num(a->position.y), pair_num(a->position.z));
    }
    { FMOD_RESULT r = F->Studio_System_SetListenerAttributes(o, (int32_t)ARG(1), GP(2), GP(3));
      if (DUAL_ON && DUAL_SH_SYS) DUAL_SH->Studio_System_SetListenerAttributes(DUAL_SH_SYS, (int32_t)ARG(1), GP(2), GP(3));
      RET(r); }
}

HOST(fmodstudio, getEventCount, "?getEventCount@Bank@Studio@FMOD@@QBG?AW4FMOD_RESULT@@PAH@Z", 8) {
    OBJ(FMOD_STUDIO_BANK, K_BANK, 0);
    RET(F->Studio_Bank_GetEventCount(o, GP(1)));
}
HOST(fmodstudio, getEventList, "?getEventList@Bank@Studio@FMOD@@QBG?AW4FMOD_RESULT@@PAPAVEventDescription@23@HPAH@Z", 16) {
    OBJ(FMOD_STUDIO_BANK, K_BANK, 0);
    int cap = (int32_t)ARG(2), n = 0;
    FMOD_STUDIO_EVENTDESCRIPTION **list = calloc(cap > 0 ? cap : 1, sizeof *list);
    FMOD_RESULT r = F->Studio_Bank_GetEventList(o, ARG(1) ? list : NULL, cap, &n);
    for (int i = 0; ARG(1) && i < n && i < cap; i++) wr32(ARG(1) + 4 * i, wrap(K_DESC, list[i]));
    free(list);
    out32(ARG(3), n), RET(r);
}

HOST(fmodstudio, createInstance, "?createInstance@EventDescription@Studio@FMOD@@QBG?AW4FMOD_RESULT@@PAPAVEventInstance@23@@Z", 8) {
    OBJ(FMOD_STUDIO_EVENTDESCRIPTION, K_DESC, 0);
    FMOD_STUDIO_EVENTINSTANCE *i = NULL;
    FMOD_RESULT r = F->Studio_EventDescription_CreateInstance(o, &i);
    uint32_t h = 0;
    if (i) {
        h = handle_new(K_INSTANCE, i);
        Entry *e = entry(h, K_INSTANCE);
        if (e) {
            const char *p = desc_path(o);
            snprintf(e->path, sizeof e->path, "%s", p);
        }
        tracef("createInstance %s handle=%#x -> %d", desc_path(o), h, r);
        pair_log("createInstance", "\"path\":\"%s\",\"handle\":%u,\"ret\":%d", pair_jesc(desc_path(o)), h, (int)r);
        F->Studio_EventInstance_SetUserData(i, (void *)(uintptr_t)h);
        F->Studio_EventInstance_SetCallback(i, event_callback, FM_EVENT_CALLBACK_DESTROYED);
        if (DUAL_ON) {
            void *shd = dual_shadow_of(o, K_DESC);
            FMOD_STUDIO_EVENTINSTANCE *shi = NULL;
            int sr = FM_ERR_INVALID_HANDLE;
            DualEnt *ent = NULL;
            if (shd) {
                sr = DUAL_SH->Studio_EventDescription_CreateInstance(shd, &shi);
                ent = dual_put(i, K_INSTANCE, shi, h);
                if (shi) {
                    DUAL_SH->Studio_EventInstance_SetUserData(shi, ent);
                    DUAL_SH->Studio_EventInstance_SetCallback(shi, dual_recorder, DUAL_CB_MASK);
                }
            }
            dual_compare_ret("createInstance", ent ? ent->pair : 0, r, sr);
        }
    }
    out32(ARG(1), h), RET(r);
}
HOST(fmodstudio, getLength, "?getLength@EventDescription@Studio@FMOD@@QBG?AW4FMOD_RESULT@@PAH@Z", 8) {
    OBJ(FMOD_STUDIO_EVENTDESCRIPTION, K_DESC, 0);
    FMOD_RESULT r = F->Studio_EventDescription_GetLength(o, GP(1));
    if (TRACEF) tracef("getLength %s -> %d val=%d", desc_path(o), r, GP(1) ? *(int *)GP(1) : 0);
    RET(r);
}
HOST(fmodstudio, getMinimumDistance, "?getMinimumDistance@EventDescription@Studio@FMOD@@QBG?AW4FMOD_RESULT@@PAM@Z", 8) {
    OBJ(FMOD_STUDIO_EVENTDESCRIPTION, K_DESC, 0);
    FMOD_RESULT r = F->Studio_EventDescription_GetMinimumDistance(o, GP(1));
    if (TRACEF) tracef("getMinimumDistance %s -> %d val=%g", desc_path(o), r, GP(1) ? *(float *)GP(1) : 0);
    RET(r);
}
HOST(fmodstudio, getMaximumDistance, "?getMaximumDistance@EventDescription@Studio@FMOD@@QBG?AW4FMOD_RESULT@@PAM@Z", 8) {
    OBJ(FMOD_STUDIO_EVENTDESCRIPTION, K_DESC, 0);
    FMOD_RESULT r = F->Studio_EventDescription_GetMaximumDistance(o, GP(1));
    if (TRACEF) tracef("getMaximumDistance %s -> %d val=%g", desc_path(o), r, GP(1) ? *(float *)GP(1) : 0);
    RET(r);
}
HOST(fmodstudio, getPath, "?getPath@EventDescription@Studio@FMOD@@QBG?AW4FMOD_RESULT@@PADHPAH@Z", 16) {
    OBJ(FMOD_STUDIO_EVENTDESCRIPTION, K_DESC, 0);
    RET(F->Studio_EventDescription_GetPath(o, GP(1), (int32_t)ARG(2), GP(3)));
}
HOST(fmodstudio, getUserProperty, "?getUserProperty@EventDescription@Studio@FMOD@@QBG?AW4FMOD_RESULT@@PBDPAUFMOD_STUDIO_USER_PROPERTY@@@Z", 12) {
    OBJ(FMOD_STUDIO_EVENTDESCRIPTION, K_DESC, 0);
    FMOD_STUDIO_USER_PROPERTY p = {0};
    FMOD_RESULT r = F->Studio_EventDescription_GetUserProperty(o, ARG_STR(1), &p);
    if (TRACEF && r == FM_OK)
        tracef("getUserProperty %s name=%s type=%d val=%g/%d/%s", desc_path(o), ARG_STR(1), (int)p.type, p.floatvalue, p.intvalue, p.type == FM_USER_PROPERTY_STRING && p.stringvalue ? p.stringvalue : "?");
    if (r == FM_OK && ARG(2)) {
        uint32_t v;
        if (p.type == FM_USER_PROPERTY_STRING) v = intern(p.stringvalue);
        else memcpy(&v, &p.intvalue, 4);  // int, bool (FMOD_BOOL) or float
        wr32(ARG(2), intern(p.name)), wr32(ARG(2) + 4, (uint32_t)p.type), wr32(ARG(2) + 8, v);
    }
    RET(r);
}
HOST(fmodstudio, isSnapshot, "?isSnapshot@EventDescription@Studio@FMOD@@QBG?AW4FMOD_RESULT@@PA_N@Z", 8) {
    OBJ(FMOD_STUDIO_EVENTDESCRIPTION, K_DESC, 0);
    FMOD_BOOL b = 0;
    FMOD_RESULT r = F->Studio_EventDescription_IsSnapshot(o, &b);
    if (TRACEF) tracef("isSnapshot %s -> %d snap=%d", desc_path(o), r, b != 0);
    if (ARG(1)) wr8(ARG(1), b != 0);
    RET(r);
}
HOST(fmodstudio, loadSampleData, "?loadSampleData@EventDescription@Studio@FMOD@@QAG?AW4FMOD_RESULT@@XZ", 4) {
    OBJ(FMOD_STUDIO_EVENTDESCRIPTION, K_DESC, 0);
    { FMOD_RESULT r = F->Studio_EventDescription_LoadSampleData(o);
      if (DUAL_ON) { void *shd = dual_shadow_of(o, K_DESC); if (shd) DUAL_SH->Studio_EventDescription_LoadSampleData(shd); }
      RET(r); }
}
// Parameter descriptions: the guest struct is 32 bytes ({name, id{2},
// min, max, default, type, flags}); the host struct is 64-bit padded.
static void out_paramdesc(uint32_t gp, FMOD_STUDIO_PARAMETER_DESCRIPTION *p) {
    if (!gp) return;
    wr32(gp, intern(p->name ? p->name : ""));
    wr32(gp + 4, p->id.data1);
    wr32(gp + 8, p->id.data2);
    memcpy(P(gp + 12), &p->minimum, 4);
    memcpy(P(gp + 16), &p->maximum, 4);
    memcpy(P(gp + 20), &p->defaultvalue, 4);
    wr32(gp + 24, (uint32_t)p->type);
    wr32(gp + 28, p->flags);
}
HOST(fmodstudio, desc_paramCount, "?getParameterDescriptionCount@EventDescription@Studio@FMOD@@QBG?AW4FMOD_RESULT@@PAH@Z", 8) {
    OBJ(FMOD_STUDIO_EVENTDESCRIPTION, K_DESC, 0);
    RET(F->Studio_EventDescription_GetParameterDescriptionCount(o, GP(1)));
}
HOST(fmodstudio, desc_paramByIndex, "?getParameterDescriptionByIndex@EventDescription@Studio@FMOD@@QBG?AW4FMOD_RESULT@@HPAUFMOD_STUDIO_PARAMETER_DESCRIPTION@@@Z", 12) {
    OBJ(FMOD_STUDIO_EVENTDESCRIPTION, K_DESC, 0);
    FMOD_STUDIO_PARAMETER_DESCRIPTION p = {0};
    FMOD_RESULT r = F->Studio_EventDescription_GetParameterDescriptionByIndex(o, (int32_t)ARG(1), &p);
    if (!r) out_paramdesc(ARG(2), &p);
    RET(r);
}
HOST(fmodstudio, desc_paramByName, "?getParameterDescriptionByName@EventDescription@Studio@FMOD@@QBG?AW4FMOD_RESULT@@PBDPAUFMOD_STUDIO_PARAMETER_DESCRIPTION@@@Z", 12) {
    OBJ(FMOD_STUDIO_EVENTDESCRIPTION, K_DESC, 0);
    FMOD_STUDIO_PARAMETER_DESCRIPTION p = {0};
    FMOD_RESULT r = F->Studio_EventDescription_GetParameterDescriptionByName(o, ARG_STR(1), &p);
    if (!r) out_paramdesc(ARG(2), &p);
    RET(r);
}
HOST(fmodstudio, desc_paramByID, "?getParameterDescriptionByID@EventDescription@Studio@FMOD@@QBG?AW4FMOD_RESULT@@UFMOD_STUDIO_PARAMETER_ID@@PAUFMOD_STUDIO_PARAMETER_DESCRIPTION@@@Z", 16) {
    OBJ(FMOD_STUDIO_EVENTDESCRIPTION, K_DESC, 0);
    FMOD_STUDIO_PARAMETER_ID id = {ARG(1), ARG(2)};
    FMOD_STUDIO_PARAMETER_DESCRIPTION p = {0};
    FMOD_RESULT r = F->Studio_EventDescription_GetParameterDescriptionByID(o, id, &p);
    if (!r) out_paramdesc(ARG(3), &p);
    RET(r);
}
HOST(fmodstudio, ei_getParamByName, "?getParameterByName@EventInstance@Studio@FMOD@@QBG?AW4FMOD_RESULT@@PBDPAM1@Z", 16) {
    OBJ(FMOD_STUDIO_EVENTINSTANCE, K_INSTANCE, 0);
    RET(F->Studio_EventInstance_GetParameterByName(o, ARG_STR(1), GP(2), GP(3)));
}
HOST(fmodstudio, ei_setParamByID, "?setParameterByID@EventInstance@Studio@FMOD@@QAG?AW4FMOD_RESULT@@UFMOD_STUDIO_PARAMETER_ID@@M_N@Z", 20) {
    OBJ(FMOD_STUDIO_EVENTINSTANCE, K_INSTANCE, 0);
    FMOD_STUDIO_PARAMETER_ID id = {ARG(1), ARG(2)};
    tracef("setParameterByID %s handle=%#x id=%#x/%#x val=%g", inst_path(ARG(0)), ARG(0), id.data1, id.data2, ARG_F32(3));
    { FMOD_RESULT r = F->Studio_EventInstance_SetParameterByID(o, id, ARG_F32(3), ARG(4) & 0xff);
      pair_log("setParameterByID", "\"path\":\"%s\",\"handle\":%u,\"id1\":%u,\"id2\":%u,\"val\":%g,\"seek\":%d,\"ret\":%d", pair_jesc(inst_path(ARG(0))), ARG(0), id.data1, id.data2, pair_num(ARG_F32(3)), ARG(4) & 0xff, (int)r);
      if (DUAL_ON) { void *shi = dual_shadow_of(o, K_INSTANCE); DualEnt *de = dual_find(o, K_INSTANCE);
                     int sr = shi ? DUAL_SH->Studio_EventInstance_SetParameterByID(shi, id, ARG_F32(3), ARG(4) & 0xff) : r;
                     dual_compare_ret("setParameterByID", de ? de->pair : 0, r, sr); }
      RET(r); }
}
HOST(fmodstudio, ei_getParamByID, "?getParameterByID@EventInstance@Studio@FMOD@@QBG?AW4FMOD_RESULT@@UFMOD_STUDIO_PARAMETER_ID@@PAM1@Z", 20) {
    OBJ(FMOD_STUDIO_EVENTINSTANCE, K_INSTANCE, 0);
    FMOD_STUDIO_PARAMETER_ID id = {ARG(1), ARG(2)};
    RET(F->Studio_EventInstance_GetParameterByID(o, id, GP(3), GP(4)));
}

HOST(fmodstudio, ei_isValid, "?isValid@EventInstance@Studio@FMOD@@QBG_NXZ", 4) {
    void *o = host_of(ARG(0), K_INSTANCE);
    ret_i32(c, o && F->Studio_EventInstance_IsValid(o));
}
HOST(fmodstudio, ei_release, "?release@EventInstance@Studio@FMOD@@QAG?AW4FMOD_RESULT@@XZ", 4) {
    OBJ(FMOD_STUDIO_EVENTINSTANCE, K_INSTANCE, 0);
    tracef("release %s handle=%#x", inst_path(ARG(0)), ARG(0));
    { FMOD_RESULT r = F->Studio_EventInstance_Release(o);
      pair_log("release", "\"path\":\"%s\",\"handle\":%u,\"ret\":%d", pair_jesc(inst_path(ARG(0))), ARG(0), (int)r);
      if (DUAL_ON) { void *shi = dual_shadow_of(o, K_INSTANCE); DualEnt *de = dual_find(o, K_INSTANCE);
                     int sr = shi ? DUAL_SH->Studio_EventInstance_Release(shi) : r;
                     dual_compare_ret("release", de ? de->pair : 0, r, sr); }
      RET(r); }
}
HOST(fmodstudio, ei_getUserData, "?getUserData@EventInstance@Studio@FMOD@@QBG?AW4FMOD_RESULT@@PAPAX@Z", 8) {
    Entry *e = entry(ARG(0), K_INSTANCE);
    out32(ARG(1), e ? e->user : 0), ret_i32(c, e ? FM_OK : FM_ERR_INVALID_HANDLE);
}
HOST(fmodstudio, ei_setUserData, "?setUserData@EventInstance@Studio@FMOD@@QAG?AW4FMOD_RESULT@@PAX@Z", 8) {
    Entry *e = entry(ARG(0), K_INSTANCE);
    if (e) e->user = ARG(1);
    ret_i32(c, e ? FM_OK : FM_ERR_INVALID_HANDLE);
}
HOST(fmodstudio, getTimelinePosition, "?getTimelinePosition@EventInstance@Studio@FMOD@@QBG?AW4FMOD_RESULT@@PAH@Z", 8) {
    OBJ(FMOD_STUDIO_EVENTINSTANCE, K_INSTANCE, 0);
    FMOD_RESULT r = F->Studio_EventInstance_GetTimelinePosition(o, GP(1));
    if (TRACEF) {
        static volatile uint32_t tl_count;
        if ((__atomic_add_fetch(&tl_count, 1, __ATOMIC_RELAXED) & 63) == 0)
            tracef("getTimelinePosition %s handle=%#x -> %d val=%d", inst_path(ARG(0)), ARG(0), r, GP(1) ? *(int *)GP(1) : 0);
    }
    if (DUAL_ON && !DUAL_FROZEN) {
        static volatile uint32_t dual_tl_count;
        if ((__atomic_add_fetch(&dual_tl_count, 1, __ATOMIC_RELAXED) & 63) == 0) {
            DualEnt *de = dual_find(o, K_INSTANCE);
            uint64_t lag = 0;
            if (DUAL_ANCHORED) {
                uint64_t pd2 = DUAL_PR_FRAMES - DUAL_ANCHOR_PR, sd2 = DUAL_SH_FRAMES - DUAL_ANCHOR_SH;
                lag = pd2 > sd2 ? pd2 - sd2 : sd2 - pd2;
            }
            if (de && de->shad && lag <= 4096 && GP(1)) {
                int spos = 0;
                if (!DUAL_SH->Studio_EventInstance_GetTimelinePosition(de->shad, &spos)) {
                    int pdiff = *(int *)GP(1) - spos;
                    if (pdiff < 0) pdiff = -pdiff;
                    if (pdiff > 250) {
                        if (++de->drift_streak >= 10)
                            dual_freeze("TIMELINE_DRIFT", "pair=%u primary_pos_ms=%d shadow_pos_ms=%d lag=%llu",
                                        de->pair, *(int *)GP(1), spos, (unsigned long long)lag);
                    } else {
                        de->drift_streak = 0;
                    }
                }
            }
        }
    }
    RET(r);
}
HOST(fmodstudio, setTimelinePosition, "?setTimelinePosition@EventInstance@Studio@FMOD@@QAG?AW4FMOD_RESULT@@H@Z", 8) {
    OBJ(FMOD_STUDIO_EVENTINSTANCE, K_INSTANCE, 0);
    FMOD_RESULT r = F->Studio_EventInstance_SetTimelinePosition(o, (int32_t)ARG(1));
    tracef("setTimelinePosition %s handle=%#x -> %d pos=%d", inst_path(ARG(0)), ARG(0), r, (int32_t)ARG(1));
    pair_log("setTimelinePosition", "\"path\":\"%s\",\"handle\":%u,\"ret\":%d,\"pos\":%d", pair_jesc(inst_path(ARG(0))), ARG(0), (int)r, (int32_t)ARG(1));
    if (DUAL_ON) { void *shi = dual_shadow_of(o, K_INSTANCE); DualEnt *de = dual_find(o, K_INSTANCE);
                   int sr = shi ? DUAL_SH->Studio_EventInstance_SetTimelinePosition(shi, (int32_t)ARG(1)) : r;
                   dual_compare_ret("setTimelinePosition", de ? de->pair : 0, r, sr); }
    RET(r);
}
HOST(fmodstudio, set3DAttributes, "?set3DAttributes@EventInstance@Studio@FMOD@@QAG?AW4FMOD_RESULT@@PBUFMOD_3D_ATTRIBUTES@@@Z", 8) {
    OBJ(FMOD_STUDIO_EVENTINSTANCE, K_INSTANCE, 0);
    if (TRACEF && GP(1)) {
        const FMOD_3D_ATTRIBUTES *a = GP(1);
        tracef("set3DAttributes %s handle=%#x pos=%g,%g,%g", inst_path(ARG(0)), ARG(0), a->position.x, a->position.y, a->position.z);
    }
    { FMOD_RESULT r = F->Studio_EventInstance_Set3DAttributes(o, GP(1));
      if (PAIRF && GP(1)) { const FMOD_3D_ATTRIBUTES *a = GP(1);
        pair_log("set3DAttributes", "\"path\":\"%s\",\"handle\":%u,\"ret\":%d,\"x\":%g,\"y\":%g,\"z\":%g", pair_jesc(inst_path(ARG(0))), ARG(0), (int)r, pair_num(a->position.x), pair_num(a->position.y), pair_num(a->position.z)); }
      if (DUAL_ON) { void *shi = dual_shadow_of(o, K_INSTANCE); DualEnt *de = dual_find(o, K_INSTANCE);
                     int sr = shi ? DUAL_SH->Studio_EventInstance_Set3DAttributes(shi, GP(1)) : r;
                     dual_compare_ret("set3DAttributes", de ? de->pair : 0, r, sr); }
      RET(r); }
}
HOST(fmodstudio, ei_setCallback, "?setCallback@EventInstance@Studio@FMOD@@QAG?AW4FMOD_RESULT@@P6G?AW44@IPAUFMOD_STUDIO_EVENTINSTANCE@@PAX@ZI@Z", 12) {
    Entry *e = entry(ARG(0), K_INSTANCE);
    if (!e) { ret_i32(c, FM_ERR_INVALID_HANDLE); return; }
    e->cb = ARG(1), e->mask = ARG(1) ? ARG(2) : 0;
    tracef("ei_setCallback %s handle=%#x cb=%#x mask=%#x", inst_path(ARG(0)), ARG(0), ARG(1), ARG(2));
    pair_log("setCallback", "\"path\":\"%s\",\"handle\":%u,\"mask\":%u", pair_jesc(inst_path(ARG(0))), ARG(0), ARG(2));
    RET(F->Studio_EventInstance_SetCallback(e->host, event_callback, e->mask | FM_EVENT_CALLBACK_DESTROYED));
}
HOST(fmodstudio, setParameterByName, "?setParameterByName@EventInstance@Studio@FMOD@@QAG?AW4FMOD_RESULT@@PBDM_N@Z", 16) {
    OBJ(FMOD_STUDIO_EVENTINSTANCE, K_INSTANCE, 0);
    tracef("setParameterByName %s handle=%#x name=%s val=%g seek=%d", inst_path(ARG(0)), ARG(0), ARG_STR(1), ARG_F32(2), ARG(3) & 0xff);
    { FMOD_RESULT r = F->Studio_EventInstance_SetParameterByName(o, ARG_STR(1), ARG_F32(2), ARG(3) & 0xff);
      pair_log("setParameterByName", "\"path\":\"%s\",\"handle\":%u,\"name\":\"%s\",\"val\":%g,\"seek\":%d,\"ret\":%d", pair_jesc(inst_path(ARG(0))), ARG(0), pair_jesc(ARG_STR(1)), pair_num(ARG_F32(2)), ARG(3) & 0xff, (int)r);
      if (DUAL_ON) { void *shi = dual_shadow_of(o, K_INSTANCE); DualEnt *de = dual_find(o, K_INSTANCE);
                     int sr = shi ? DUAL_SH->Studio_EventInstance_SetParameterByName(shi, ARG_STR(1), ARG_F32(2), ARG(3) & 0xff) : r;
                     dual_compare_ret("setParameterByName", de ? de->pair : 0, r, sr); }
      RET(r); }
}
HOST(fmodstudio, ei_setPaused, "?setPaused@EventInstance@Studio@FMOD@@QAG?AW4FMOD_RESULT@@_N@Z", 8) {
    OBJ(FMOD_STUDIO_EVENTINSTANCE, K_INSTANCE, 0);
    tracef("ei_setPaused %s handle=%#x val=%d", inst_path(ARG(0)), ARG(0), ARG(1) & 0xff);
    { FMOD_RESULT r = F->Studio_EventInstance_SetPaused(o, ARG(1) & 0xff);
      pair_log("setPaused", "\"path\":\"%s\",\"handle\":%u,\"val\":%d,\"ret\":%d", pair_jesc(inst_path(ARG(0))), ARG(0), ARG(1) & 0xff, (int)r);
      if (DUAL_ON) { void *shi = dual_shadow_of(o, K_INSTANCE); DualEnt *de = dual_find(o, K_INSTANCE);
                     int sr = shi ? DUAL_SH->Studio_EventInstance_SetPaused(shi, ARG(1) & 0xff) : r;
                     dual_compare_ret("setPaused", de ? de->pair : 0, r, sr); }
      RET(r); }
}
HOST(fmodstudio, ei_setVolume, "?setVolume@EventInstance@Studio@FMOD@@QAG?AW4FMOD_RESULT@@M@Z", 8) {
    OBJ(FMOD_STUDIO_EVENTINSTANCE, K_INSTANCE, 0);
    tracef("ei_setVolume %s handle=%#x val=%g", inst_path(ARG(0)), ARG(0), ARG_F32(1));
    { FMOD_RESULT r = F->Studio_EventInstance_SetVolume(o, ARG_F32(1));
      pair_log("setVolume", "\"path\":\"%s\",\"handle\":%u,\"val\":%g,\"ret\":%d", pair_jesc(inst_path(ARG(0))), ARG(0), pair_num(ARG_F32(1)), (int)r);
      if (DUAL_ON) { void *shi = dual_shadow_of(o, K_INSTANCE); DualEnt *de = dual_find(o, K_INSTANCE);
                     int sr = shi ? DUAL_SH->Studio_EventInstance_SetVolume(shi, ARG_F32(1)) : r;
                     dual_compare_ret("setVolume", de ? de->pair : 0, r, sr); }
      RET(r); }
}
HOST(fmodstudio, ei_start, "?start@EventInstance@Studio@FMOD@@QAG?AW4FMOD_RESULT@@XZ", 4) {
    OBJ(FMOD_STUDIO_EVENTINSTANCE, K_INSTANCE, 0);
    tracef("start %s handle=%#x", inst_path(ARG(0)), ARG(0));
    { FMOD_RESULT r = F->Studio_EventInstance_Start(o);
      pair_log("start", "\"path\":\"%s\",\"handle\":%u,\"ret\":%d", pair_jesc(inst_path(ARG(0))), ARG(0), (int)r);
      if (DUAL_ON) { void *shi = dual_shadow_of(o, K_INSTANCE); DualEnt *de = dual_find(o, K_INSTANCE);
                     int sr = shi ? DUAL_SH->Studio_EventInstance_Start(shi) : r;
                     dual_compare_ret("start", de ? de->pair : 0, r, sr); }
      RET(r); }
}
HOST(fmodstudio, ei_stop, "?stop@EventInstance@Studio@FMOD@@QAG?AW4FMOD_RESULT@@W4FMOD_STUDIO_STOP_MODE@@@Z", 8) {
    OBJ(FMOD_STUDIO_EVENTINSTANCE, K_INSTANCE, 0);
    tracef("stop %s handle=%#x mode=%d", inst_path(ARG(0)), ARG(0), (int32_t)ARG(1));
    { FMOD_RESULT r = F->Studio_EventInstance_Stop(o, (FMOD_STUDIO_STOP_MODE)ARG(1));
      pair_log("stop", "\"path\":\"%s\",\"handle\":%u,\"mode\":%d,\"ret\":%d", pair_jesc(inst_path(ARG(0))), ARG(0), (int32_t)ARG(1), (int)r);
      if (DUAL_ON) { void *shi = dual_shadow_of(o, K_INSTANCE); DualEnt *de = dual_find(o, K_INSTANCE);
                     int sr = shi ? DUAL_SH->Studio_EventInstance_Stop(shi, (FMOD_STUDIO_STOP_MODE)ARG(1)) : r;
                     dual_compare_ret("stop", de ? de->pair : 0, r, sr); }
      RET(r); }
}

HOST(fmodstudio, bus_setPaused, "?setPaused@Bus@Studio@FMOD@@QAG?AW4FMOD_RESULT@@_N@Z", 8) {
    OBJ(FMOD_STUDIO_BUS, K_BUS, 0);
    tracef("bus_setPaused handle=%#x val=%d", ARG(0), ARG(1) & 0xff);
    { FMOD_RESULT r = F->Studio_Bus_SetPaused(o, ARG(1) & 0xff);
      pair_log("bus_setPaused", "\"handle\":%u,\"val\":%d,\"ret\":%d", ARG(0), ARG(1) & 0xff, (int)r);
      if (DUAL_ON) { void *shb = dual_shadow_of(o, K_BUS); DualEnt *de = dual_find(o, K_BUS);
                     int sr = shb ? DUAL_SH->Studio_Bus_SetPaused(shb, ARG(1) & 0xff) : r;
                     dual_compare_ret("bus_setPaused", de ? de->pair : 0, r, sr); }
      RET(r); }
}
HOST(fmodstudio, bus_setVolume, "?setVolume@Bus@Studio@FMOD@@QAG?AW4FMOD_RESULT@@M@Z", 8) {
    OBJ(FMOD_STUDIO_BUS, K_BUS, 0);
    tracef("bus_setVolume handle=%#x val=%g", ARG(0), ARG_F32(1));
    { FMOD_RESULT r = F->Studio_Bus_SetVolume(o, ARG_F32(1));
      pair_log("bus_setVolume", "\"handle\":%u,\"val\":%g,\"ret\":%d", ARG(0), pair_num(ARG_F32(1)), (int)r);
      if (DUAL_ON) { void *shb = dual_shadow_of(o, K_BUS); DualEnt *de = dual_find(o, K_BUS);
                     int sr = shb ? DUAL_SH->Studio_Bus_SetVolume(shb, ARG_F32(1)) : r;
                     dual_compare_ret("bus_setVolume", de ? de->pair : 0, r, sr); }
      RET(r); }
}
