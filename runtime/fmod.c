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

typedef struct { void *host; uint32_t handle, user, cb, mask, next_free; char path[160]; } Entry;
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
static const char *load_native(void) {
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
    if (!(*(void **)&NATIVE.name = dlsym(RTLD_DEFAULT, "FMOD_" #name))) {                              \
        snprintf(err, sizeof err, "%s has no FMOD_%s", dir, #name);                                    \
        return err;                                                                                    \
    }
    FMOD_API(FMOD_API_SYM)
#undef FMOD_API_SYM
    return NULL;
}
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
static void select_backend(void) {
    if (F) return;
    trace_open();
    pair_open();
    const char *mode = getenv("NOITAFORGE_AUDIO");
    if (mode && strcmp(mode, "stub") && strcmp(mode, "fmod") && strcmp(mode, "native")) {
        fprintf(stderr, "[noitaforge] NOITAFORGE_AUDIO=%s: expected fmod, stub or native\n", mode);
        mode = NULL;
    }
    if (mode && !strcmp(mode, "stub")) { F = &FMOD_STUB; return; }
    if (mode && !strcmp(mode, "native")) {
        F = &FMOD_NATIVE_SKELETON;
        fprintf(stderr, "[noitaforge] audio: native skeleton backend active (silent, resolver table%s)\n",
                getenv("NOITAFORGE_NATIVE_TABLE") ? "" : " absent: permissive");
        return;
    }
    if (!mode) {
        /* Default backend (pass 10): the native skeleton replaces
         * FMOD out of the box; NOITAFORGE_AUDIO=fmod stays opt-in. */
        F = &FMOD_NATIVE_SKELETON;
        fprintf(stderr, "[noitaforge] audio: native backend active (default; NOITAFORGE_AUDIO=fmod for FMOD)%s\n",
                getenv("NOITAFORGE_NATIVE_TABLE") ? "" : " (resolver table absent: permissive unless banks load)");
        return;
    }
    const char *err = load_native();
    if (!err) {
        F = &NATIVE;
        fprintf(stderr, "[noitaforge] audio: native FMOD backend active%s\n",
                getenv("NOITAFORGE_FMOD") ? " ($NOITAFORGE_FMOD)" : "");
        for (int t = FM_THREAD_TYPE_STUDIO_UPDATE; t <= FM_THREAD_TYPE_STUDIO_LOAD_SAMPLE; t++)
            F->Thread_SetAttributes(t, FM_THREAD_AFFINITY_GROUP_DEFAULT, FM_THREAD_PRIORITY_DEFAULT, HOST_STACK);
        return;
    }
    if (mode) { fprintf(stderr, "[noitaforge] NOITAFORGE_AUDIO=fmod: %s\n", err); exit(2); }
    fprintf(stderr, "[noitaforge] no FMOD (%s; run the setup wizard's sound step): audio is silent\n", err);
    F = &FMOD_STUB;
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
    out32(ARG(1), wrap(K_CHANNELGROUP, g)), RET(r);
}
HOST(fmod, getVersion, "?getVersion@System@FMOD@@QAG?AW4FMOD_RESULT@@PAI@Z", 8) { OBJ(FMOD_SYSTEM, K_CORE, 0); RET(F->System_GetVersion(o, GP(1))); }
HOST(fmod, set3DSettings, "?set3DSettings@System@FMOD@@QAG?AW4FMOD_RESULT@@MMM@Z", 16) {
    OBJ(FMOD_SYSTEM, K_CORE, 0);
    FMOD_RESULT r = F->System_Set3DSettings(o, ARG_F32(1), ARG_F32(2), ARG_F32(3));
    pair_log("set3DSettings", "\"a\":%g,\"b\":%g,\"c\":%g,\"ret\":%d", pair_num(ARG_F32(1)), pair_num(ARG_F32(2)), pair_num(ARG_F32(3)), (int)r);
    RET(r);
}
HOST(fmod, setDSPBufferSize, "?setDSPBufferSize@System@FMOD@@QAG?AW4FMOD_RESULT@@IH@Z", 12) {
    OBJ(FMOD_SYSTEM, K_CORE, 0);
    RET(F->System_SetDSPBufferSize(o, ARG(1), (int32_t)ARG(2)));
}
HOST(fmod, setOutput, "?setOutput@System@FMOD@@QAG?AW4FMOD_RESULT@@W4FMOD_OUTPUTTYPE@@@Z", 8) {
    OBJ(FMOD_SYSTEM, K_CORE, 0);
    RET(F->System_SetOutput(o, (FMOD_OUTPUTTYPE)ARG(1)));
}
HOST(fmod, setSoftwareChannels, "?setSoftwareChannels@System@FMOD@@QAG?AW4FMOD_RESULT@@H@Z", 8) {
    OBJ(FMOD_SYSTEM, K_CORE, 0);
    RET(F->System_SetSoftwareChannels(o, (int32_t)ARG(1)));
}
HOST(fmod, cc_setVolume, "?setVolume@ChannelControl@FMOD@@QAG?AW4FMOD_RESULT@@M@Z", 8) {  // on the master channel group
    OBJ(FMOD_CHANNELGROUP, K_CHANNELGROUP, 0);
    tracef("master_setVolume val=%g", ARG_F32(1));
    pair_log("master_setVolume", "\"val\":%g", pair_num(ARG_F32(1)));
    RET(F->ChannelGroup_SetVolume(o, ARG_F32(1)));
}

HOST(fmodstudio, create, "?create@System@Studio@FMOD@@SG?AW4FMOD_RESULT@@PAPAV123@I@Z", 8) {
    select_backend();
    FMOD_STUDIO_SYSTEM *s = NULL;
    FMOD_RESULT r = F->Studio_System_Create(&s, ARG(1));
    out32(ARG(0), wrap(K_SYSTEM, s)), RET(r);
}
HOST(fmodstudio, sys_initialize, "?initialize@System@Studio@FMOD@@QAG?AW4FMOD_RESULT@@HIIPAX@Z", 20) {
    OBJ(FMOD_STUDIO_SYSTEM, K_SYSTEM, 0);
    void *extra = GP(4);  // the WAV writer's file name, if the game chose that output
    const char *wav = getenv("NOITAFORGE_AUDIO_WAV");  // record the mix instead of playing it, to check audio without ears
    FMOD_SYSTEM *core = NULL;
    if (wav && F->Studio_System_GetCoreSystem(o, &core) == FM_OK && F->System_SetOutput(core, FM_OUTPUTTYPE_WAVWRITER) == FM_OK)
        extra = (void *)wav;
    FMOD_RESULT r = F->Studio_System_Initialize(o, (int32_t)ARG(1), ARG(2), ARG(3), extra);
    tracef("sys_initialize channels=%d flags=%#x coreflags=%#x -> %d", (int32_t)ARG(1), ARG(2), ARG(3), r);
    pair_log("sys_initialize", "\"ret\":%d", (int)r);
    RET(r);
}
HOST(fmodstudio, sys_release, "?release@System@Studio@FMOD@@QAG?AW4FMOD_RESULT@@XZ", 4) {
    OBJ(FMOD_STUDIO_SYSTEM, K_SYSTEM, 0);
    FMOD_RESULT r = F->Studio_System_Release(o);
    handle_retire(ARG(0), K_SYSTEM);
    RET(r);
}
HOST(fmodstudio, sys_update, "?update@System@Studio@FMOD@@QAG?AW4FMOD_RESULT@@XZ", 4) {
    OBJ(FMOD_STUDIO_SYSTEM, K_SYSTEM, 0);
    __atomic_add_fetch(&UPDATE_SEQ, 1, __ATOMIC_RELAXED);
    RET(F->Studio_System_Update(o));
}
HOST(fmodstudio, sys_isValid, "?isValid@System@Studio@FMOD@@QBG_NXZ", 4) {
    void *o = host_of(ARG(0), K_SYSTEM);
    ret_i32(c, o && F->Studio_System_IsValid(o));
}
HOST(fmodstudio, getCoreSystem, "?getCoreSystem@System@Studio@FMOD@@QBG?AW4FMOD_RESULT@@PAPAV13@@Z", 8) {
    OBJ(FMOD_STUDIO_SYSTEM, K_SYSTEM, 0);
    FMOD_SYSTEM *core = NULL;
    FMOD_RESULT r = F->Studio_System_GetCoreSystem(o, &core);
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
    out32(ARG(2), wrap(K_DESC, d)), RET(r);
}
HOST(fmodstudio, loadBankFile, "?loadBankFile@System@Studio@FMOD@@QAG?AW4FMOD_RESULT@@PBDIPAPAVBank@23@@Z", 16) {
    OBJ(FMOD_STUDIO_SYSTEM, K_SYSTEM, 0);
    char path[PATH_MAX];
    if (!ARG(1) || !host_path(ARG_STR(1), path, sizeof path)) { ret_i32(c, 18); return; }  // FMOD_ERR_FILE_NOTFOUND
    FMOD_STUDIO_BANK *b = NULL;
    FMOD_RESULT r = F->Studio_System_LoadBankFile(o, path, ARG(2), &b);
    tracef("loadBankFile %s flags=%#x -> %d", path, ARG(2), r);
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
    RET(F->Studio_System_SetListenerAttributes(o, (int32_t)ARG(1), GP(2), GP(3)));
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
    RET(F->Studio_EventDescription_LoadSampleData(o));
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
      pair_log("setParameterByID", "\"path\":\"%s\",\"handle\":%u,\"id1\":%u,\"id2\":%u,\"val\":%g,\"seek\":%d,\"ret\":%d", pair_jesc(inst_path(ARG(0))), ARG(0), id.data1, id.data2, pair_num(ARG_F32(3)), ARG(4) & 0xff, (int)r); RET(r); }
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
      pair_log("release", "\"path\":\"%s\",\"handle\":%u,\"ret\":%d", pair_jesc(inst_path(ARG(0))), ARG(0), (int)r); RET(r); }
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
    RET(r);
}
HOST(fmodstudio, setTimelinePosition, "?setTimelinePosition@EventInstance@Studio@FMOD@@QAG?AW4FMOD_RESULT@@H@Z", 8) {
    OBJ(FMOD_STUDIO_EVENTINSTANCE, K_INSTANCE, 0);
    FMOD_RESULT r = F->Studio_EventInstance_SetTimelinePosition(o, (int32_t)ARG(1));
    tracef("setTimelinePosition %s handle=%#x -> %d pos=%d", inst_path(ARG(0)), ARG(0), r, (int32_t)ARG(1));
    pair_log("setTimelinePosition", "\"path\":\"%s\",\"handle\":%u,\"ret\":%d,\"pos\":%d", pair_jesc(inst_path(ARG(0))), ARG(0), (int)r, (int32_t)ARG(1));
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
      pair_log("setParameterByName", "\"path\":\"%s\",\"handle\":%u,\"name\":\"%s\",\"val\":%g,\"seek\":%d,\"ret\":%d", pair_jesc(inst_path(ARG(0))), ARG(0), pair_jesc(ARG_STR(1)), pair_num(ARG_F32(2)), ARG(3) & 0xff, (int)r); RET(r); }
}
HOST(fmodstudio, ei_setPaused, "?setPaused@EventInstance@Studio@FMOD@@QAG?AW4FMOD_RESULT@@_N@Z", 8) {
    OBJ(FMOD_STUDIO_EVENTINSTANCE, K_INSTANCE, 0);
    tracef("ei_setPaused %s handle=%#x val=%d", inst_path(ARG(0)), ARG(0), ARG(1) & 0xff);
    { FMOD_RESULT r = F->Studio_EventInstance_SetPaused(o, ARG(1) & 0xff);
      pair_log("setPaused", "\"path\":\"%s\",\"handle\":%u,\"val\":%d,\"ret\":%d", pair_jesc(inst_path(ARG(0))), ARG(0), ARG(1) & 0xff, (int)r); RET(r); }
}
HOST(fmodstudio, ei_setVolume, "?setVolume@EventInstance@Studio@FMOD@@QAG?AW4FMOD_RESULT@@M@Z", 8) {
    OBJ(FMOD_STUDIO_EVENTINSTANCE, K_INSTANCE, 0);
    tracef("ei_setVolume %s handle=%#x val=%g", inst_path(ARG(0)), ARG(0), ARG_F32(1));
    { FMOD_RESULT r = F->Studio_EventInstance_SetVolume(o, ARG_F32(1));
      pair_log("setVolume", "\"path\":\"%s\",\"handle\":%u,\"val\":%g,\"ret\":%d", pair_jesc(inst_path(ARG(0))), ARG(0), pair_num(ARG_F32(1)), (int)r); RET(r); }
}
HOST(fmodstudio, ei_start, "?start@EventInstance@Studio@FMOD@@QAG?AW4FMOD_RESULT@@XZ", 4) {
    OBJ(FMOD_STUDIO_EVENTINSTANCE, K_INSTANCE, 0);
    tracef("start %s handle=%#x", inst_path(ARG(0)), ARG(0));
    { FMOD_RESULT r = F->Studio_EventInstance_Start(o);
      pair_log("start", "\"path\":\"%s\",\"handle\":%u,\"ret\":%d", pair_jesc(inst_path(ARG(0))), ARG(0), (int)r); RET(r); }
}
HOST(fmodstudio, ei_stop, "?stop@EventInstance@Studio@FMOD@@QAG?AW4FMOD_RESULT@@W4FMOD_STUDIO_STOP_MODE@@@Z", 8) {
    OBJ(FMOD_STUDIO_EVENTINSTANCE, K_INSTANCE, 0);
    tracef("stop %s handle=%#x mode=%d", inst_path(ARG(0)), ARG(0), (int32_t)ARG(1));
    { FMOD_RESULT r = F->Studio_EventInstance_Stop(o, (FMOD_STUDIO_STOP_MODE)ARG(1));
      pair_log("stop", "\"path\":\"%s\",\"handle\":%u,\"mode\":%d,\"ret\":%d", pair_jesc(inst_path(ARG(0))), ARG(0), (int32_t)ARG(1), (int)r); RET(r); }
}

HOST(fmodstudio, bus_setPaused, "?setPaused@Bus@Studio@FMOD@@QAG?AW4FMOD_RESULT@@_N@Z", 8) {
    OBJ(FMOD_STUDIO_BUS, K_BUS, 0);
    tracef("bus_setPaused handle=%#x val=%d", ARG(0), ARG(1) & 0xff);
    { FMOD_RESULT r = F->Studio_Bus_SetPaused(o, ARG(1) & 0xff);
      pair_log("bus_setPaused", "\"handle\":%u,\"val\":%d,\"ret\":%d", ARG(0), ARG(1) & 0xff, (int)r); RET(r); }
}
HOST(fmodstudio, bus_setVolume, "?setVolume@Bus@Studio@FMOD@@QAG?AW4FMOD_RESULT@@M@Z", 8) {
    OBJ(FMOD_STUDIO_BUS, K_BUS, 0);
    tracef("bus_setVolume handle=%#x val=%g", ARG(0), ARG_F32(1));
    { FMOD_RESULT r = F->Studio_Bus_SetVolume(o, ARG_F32(1));
      pair_log("bus_setVolume", "\"handle\":%u,\"val\":%g,\"ret\":%d", ARG(0), pair_num(ARG_F32(1)), (int)r); RET(r); }
}
