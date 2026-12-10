/*
 * fmod_native.c - native FMOD Studio backend (poc/audio passes 4-5).
 *
 * A resolver-backed implementation of the FmodApi table
 * (runtime/fmod.h): event metadata, parameters, the playback-callback
 * surface the stub lacks (timeline beats/markers, started/stopped,
 * timeline position advancing on Studio_System_Update), and since
 * pass 5 actual sample playback behind clips plus measurement-backed
 * parameter semantics (directional seek smoothing, automatic Distance,
 * description flags, shared globals, nested beats, timeline seek).
 *
 * Event data comes from a resolver table: NOITAFORGE_NATIVE_TABLE names a
 * TSV file produced by poc/fmod-engine/gen_native_table.py (EVENT / PARAM
 * / SEG / MARKER / USERPROP / CLIP / NESTEDCLIP lines, tab-separated,
 * generated offline from the banks). Since pass 6 the C bank parser
 * (runtime/fmodbank.c, a port of chunks.py + resolver.py + the
 * generator) can produce the same stream natively from a bank
 * directory, so the TSV is a cache: with no NOITAFORGE_NATIVE_TABLE,
 * NOITAFORGE_NATIVE_BANKS (or the directory a LoadBankFile call names)
 * populates the table by parsing the banks directly. Without any
 * table every event lookup succeeds with an empty description
 * (stub-compatible permissive mode); with one, unknown event paths
 * return FM_ERR_EVENT_NOTFOUND like stock FMOD.
 *
 * Parameter IDs are FMOD_STUDIO_PARAMETER_ID values synthesized from the
 * parameter GUID (chunks.guid_to_param_id, DLL 0x100b7c40); the table
 * carries them precomputed. SetParameterByName accepts the bare parameter
 * name, the full parameter:/path, or a leaf name. Values are clamped to
 * the PRMB range. finalvalue seeks toward value in Studio_System_Update
 * at the parameter's directional seek speeds (PRMB floats 4/5, measured
 * against the oracle in pass 5); ignoreseekspeed snaps. Automatic
 * (type-1 Distance) parameters reject sets (FM_ERR_INVALID_PARAM) and
 * their finalvalue is the clamped listener distance, seek-smoothed the
 * same way. No Noita parameter carries the GLOBAL flag (oracle flags
 * census, pass 5), but sharing is implemented for flags&4 parameters
 * keyed by parameter ID, for fidelity if bank data ever gains one.
 *
 * Sample playback: CLIP lines map timeline instruments to FSB5 samples
 * (bank file, FSB index, sample index) with INST-tail conditions. On
 * Start, a voice decodes each gated-in clip on a producer thread into a
 * bounded ring (runtime/fsb5.c) and fmod_native_render() mixes audible
 * windows into 48 kHz stereo float32. Bank files are resolved under
 * NOITAFORGE_NATIVE_BANKS (or the directory a LoadBankFile path named);
 * Vorbis setup packets are harvested from NOITAFORGE_NATIVE_FMOD_DLL.
 * Device output (AUHAL, dlopen'd AudioToolbox) runs only when
 * NOITAFORGE_NATIVE_AUDIO_OUT is set; the offline render entry point is
 * always available to harnesses. Mixer gain is instance x master x
 * named-bus (pass 6): the event's EVTB slot-3 IBSB chain resolves to
 * a bus path whose volume (0 when paused) scales the event. Playlist
 * clips pick weighted-random per Start (NOITAFORGE_NATIVE_PLAYLIST_SEED
 * pins the RNG for tests).
 *
 * Setter discipline (docs/AUDIO-POC.md pass 2 section 4): bus, channel
 * group, instance and parameter setters are plain field stores with an
 * unchanged-value early-out; no callback or re-evaluation on a no-change
 * call. The game polls bus setters every frame (~550 calls/s).
 *
 * Selected with NOITAFORGE_AUDIO=native in runtime/fmod.c. The default
 * and fmod modes are unaffected.
 */
#include <dlfcn.h>
#include <math.h>
#include <os/lock.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <time.h>

#include "fmod.h"
#include "fmodbank.h"
#include "fsb5.h"

enum { FMOD_VERSION_NATIVE = 0x00020105 };
enum { K_SYSTEM = 1, K_CORE, K_CHANNELGROUP, K_BANK, K_BUS, K_DESC, K_INSTANCE };
enum { UP_FLOAT = 2, UP_STRING = 3 };

typedef struct Param {
    char *name, *path;
    FMOD_STUDIO_PARAMETER_ID id;
    float minimum, maximum, defaultvalue;
    int type;
    unsigned int flags;
    float seek_up, seek_down; /* PRMB floats 4/5; 0 = snap (oracle-measured) */
} Param;

typedef struct ClipCond {
    unsigned int id1, id2;
    float lo, hi;
    int present;
} ClipCond;

typedef struct Clip {
    long pos, len; /* timeline samples at 48 kHz */
    char *bank;
    int fsb, sample;
    ClipCond cond[2];
    float weight;  /* playlist candidate weight (pass 6); 1 standalone */
    int group;     /* playlist group id; 0 = standalone */
} Clip;

typedef struct NestedClip {
    long pos, len;
    char *target_path;
    unsigned char guid[16]; /* raw FMOD_GUID bytes of the nested event */
    struct Seg *segs;       /* nested timeline tempo segments (NSEG lines) */
    int nsegs, capsegs;
} NestedClip;

typedef struct Seg { int upper, lower; long pos; double tempo; } Seg;
typedef struct Marker { long pos; char *name; } Marker;
typedef struct UserProp { char *name; int type; float f; char *s; } UserProp;

typedef struct EventRec {
    char *bank, *path;
    int length_ms, snapshot;
    float min_dist, max_dist;
    Param *params;
    int nparams, capparams;
    Seg *segs;
    int nsegs, capsegs;
    Marker *markers;
    int nmarkers, capmarkers;
    UserProp *props;
    int nprops, capprops;
    Clip *clips;
    int nclips, capclips;
    NestedClip *nested;
    int nnested, capnested;
    char *bus_path; /* named bus (BUS line, pass 6); NULL when none */
    void *bus_obj;  /* cached named-bus Obj once resolved (pass 6) */
} EventRec;

typedef struct TlEv {
    double pos; /* samples at 48 kHz */
    int is_beat, seq, bar, beat, upper, lower; /* is_beat: 0 marker, 1 beat, 2 nested beat */
    float tempo;
    const char *name;               /* markers only (owned by the EventRec) */
    unsigned char guid[16];         /* nested beats: target event GUID */
    double aux_pos;                 /* nested beats: position in the nested timeline (samples) */
} TlEv;

typedef struct Obj {
    struct Obj *next;     /* named-object hash chain; system: instance list head */
    int kind;
    void *user;
    FMOD_STUDIO_EVENT_CALLBACK cb;
    FMOD_STUDIO_EVENT_CALLBACK_TYPE mask;
    struct Obj *aux;      /* core system's master channel group; instance's desc */
    float volume;
    int paused;
    /* native additions */
    EventRec *rec;        /* desc: table record (NULL in permissive mode) */
    float *values;        /* instance: parameter target values parallel to rec->params */
    float *finals;        /* instance: seek-smoothed finalvalues, same layout */
    float pos3d[3];       /* instance: last Set3DAttributes position */
    void *voices;         /* instance: Voice list head (opaque, see below) */
    TlEv *events;         /* instance: precomputed beat/marker sequence */
    int nevents, next_ev;
    double pos;           /* instance: timeline position in samples */
    int playing, started;
    struct Obj *sys_next; /* instance registry link */
    char name[];
} Obj;

static os_unfair_lock LOCK = OS_UNFAIR_LOCK_INIT;
static Obj *NAMED[256];
static EventRec *RECS;
static int NRECS;
static int TABLE_STATE; /* 0 unloaded, 1 loaded (strict), -1 permissive (no env) */
static long long LAST_NS;

static long long now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (long long)ts.tv_sec * 1000000000LL + ts.tv_nsec;
}

static Obj *obj_new(int kind, const char *name) {
    Obj *o = calloc(1, sizeof *o + strlen(name) + 1);
    o->kind = kind;
    o->volume = 1.0f; /* stock FMOD default for instances, buses, channel groups */
    strcpy(o->name, name);
    return o;
}

static Obj *named(int kind, const char *name) {
    if (!name) name = "";
    uint32_t hash = kind;
    for (const char *s = name; *s; s++) hash = hash * 31 + (uint8_t)*s;
    os_unfair_lock_lock(&LOCK);
    Obj **b = &NAMED[hash % 256], *n = *b;
    while (n && (n->kind != kind || strcmp(n->name, name))) n = n->next;
    if (!n) n = obj_new(kind, name), n->next = *b, *b = n;
    os_unfair_lock_unlock(&LOCK);
    return n;
}

/* Named-bus lookup without creating (pass 6 per-event bus gains).
 * Exact match first, then case-insensitive: bank strings carry
 * "bus:/Ui" while the guest asks for "bus:/ui". */
static Obj *bus_find(const char *path) {
    if (!path) return NULL;
    uint32_t hash = K_BUS;
    for (const char *s = path; *s; s++) hash = hash * 31 + (uint8_t)*s;
    os_unfair_lock_lock(&LOCK);
    Obj *found = NULL;
    for (Obj *n = NAMED[hash % 256]; n; n = n->next)
        if (n->kind == K_BUS && !strcmp(n->name, path)) { found = n; break; }
    if (!found) {
        for (int b = 0; b < 256 && !found; b++)
            for (Obj *n = NAMED[b]; n; n = n->next)
                if (n->kind == K_BUS && !strcasecmp(n->name, path)) { found = n; break; }
    }
    os_unfair_lock_unlock(&LOCK);
    return found;
}

/* Event -> named bus gain: the volume of the bus the event routes to
 * (EVTB slot-3 IBSB chain, pass 6), 0 when that bus is paused, 1 when
 * the event has no named bus or the game has not fetched it yet. */
static float bus_gain_for(EventRec *r) {
    if (!r || !r->bus_path) return 1.0f;
    Obj *b = (Obj *)r->bus_obj;
    if (!b) {
        b = bus_find(r->bus_path);
        if (b) r->bus_obj = b;
        else return 1.0f;
    }
    return b->paused ? 0.0f : b->volume;
}

#define O(p) ((Obj *)(p))

/* ------------------------------------------------------------------ */
/* Resolver table (NOITAFORGE_NATIVE_TABLE, TSV)                       */
/* ------------------------------------------------------------------ */

static char *xstrdup(const char *s) {
    char *p = malloc(strlen(s) + 1);
    strcpy(p, s);
    return p;
}

static EventRec *rec_find(const char *path) {
    for (int i = 0; i < NRECS; i++)
        if (!strcmp(RECS[i].path, path)) return &RECS[i];
    return NULL;
}

static int split_tabs(char *line, char **fields, int maxf) {
    int n = 0;
    char *p = line;
    while (n < maxf) {
        fields[n++] = p;
        char *t = strchr(p, '\t');
        if (!t) break;
        *t = 0;
        p = t + 1;
    }
    return n;
}

#define GROW(arr, count, cap)                                                     \
    do {                                                                          \
        if ((count) >= (cap)) {                                                   \
            (cap) = (cap) ? (cap) * 2 : 16;                                       \
            (arr) = realloc((arr), (cap) * sizeof *(arr));                        \
        }                                                                         \
    } while (0)

static void table_parse_stream(FILE *f) {
    int cap = 0, n = 0;
    char *line = NULL;
    size_t capline = 0;
    ssize_t len;
    while ((len = getline(&line, &capline, f)) >= 0) {
        while (len > 0 && (line[len - 1] == '\n' || line[len - 1] == '\r')) line[--len] = 0;
        if (!len || line[0] == '#') continue;
        char *fld[16];
        int nf = split_tabs(line, fld, 16);
        if (nf < 2) continue;
        if (!strcmp(fld[0], "EVENT") && nf >= 7) {
            GROW(RECS, n, cap);
            EventRec *r = &RECS[n++];
            memset(r, 0, sizeof *r);
            r->bank = xstrdup(fld[1]);
            r->path = xstrdup(fld[2]);
            r->length_ms = atoi(fld[3]);
            r->min_dist = strtof(fld[4], NULL);
            r->max_dist = strtof(fld[5], NULL);
            r->snapshot = atoi(fld[6]);
            NRECS = n; /* publish now: PARAM/SEG lines below attach by path */
        } else if (!strcmp(fld[0], "PARAM") && nf >= 11) {
            EventRec *r = rec_find(fld[1]);
            if (!r) continue;
            GROW(r->params, r->nparams, r->capparams);
            Param *p = &r->params[r->nparams++];
            memset(p, 0, sizeof *p);
            p->name = xstrdup(fld[2]);
            p->path = xstrdup(fld[3]);
            p->id.data1 = (unsigned int)strtoul(fld[4], NULL, 16);
            p->id.data2 = (unsigned int)strtoul(fld[5], NULL, 16);
            p->minimum = strtof(fld[6], NULL);
            p->maximum = strtof(fld[7], NULL);
            p->defaultvalue = strtof(fld[8], NULL);
            p->type = atoi(fld[9]);
            p->flags = (unsigned int)strtoul(fld[10], NULL, 0);
            if (nf >= 13) p->seek_up = strtof(fld[11], NULL), p->seek_down = strtof(fld[12], NULL);
        } else if (!strcmp(fld[0], "SEG") && nf >= 6) {
            EventRec *r = rec_find(fld[1]);
            if (!r) continue;
            GROW(r->segs, r->nsegs, r->capsegs);
            Seg *s = &r->segs[r->nsegs++];
            s->upper = atoi(fld[2]);
            s->lower = atoi(fld[3]);
            s->pos = atol(fld[4]);
            s->tempo = strtod(fld[5], NULL);
        } else if (!strcmp(fld[0], "MARKER") && nf >= 4) {
            EventRec *r = rec_find(fld[1]);
            if (!r) continue;
            GROW(r->markers, r->nmarkers, r->capmarkers);
            Marker *m = &r->markers[r->nmarkers++];
            m->pos = atol(fld[2]);
            m->name = xstrdup(fld[3]);
        } else if (!strcmp(fld[0], "CLIP") && nf >= 9) {
            EventRec *r = rec_find(fld[1]);
            if (!r) continue;
            GROW(r->clips, r->nclips, r->capclips);
            Clip *c = &r->clips[r->nclips++];
            memset(c, 0, sizeof *c);
            c->pos = atol(fld[2]);
            c->len = atol(fld[3]);
            c->bank = xstrdup(fld[4]);
            c->fsb = atoi(fld[5]);
            c->sample = atoi(fld[6]);
            c->weight = 1.0f;
            if (nf >= 11) c->weight = strtof(fld[9], NULL), c->group = atoi(fld[10]);
            for (int k = 0; k < 2; k++) {
                const char *cs = fld[7 + k];
                if (cs[0] == '-' && !cs[1]) continue;
                unsigned int i1 = 0, i2 = 0;
                float lo = 0, hi = 0;
                if (sscanf(cs, "%x,%x,%f,%f", &i1, &i2, &lo, &hi) == 4)
                    c->cond[k].id1 = i1, c->cond[k].id2 = i2, c->cond[k].lo = lo, c->cond[k].hi = hi, c->cond[k].present = 1;
            }
        } else if (!strcmp(fld[0], "BUS") && nf >= 3) {
            EventRec *r = rec_find(fld[1]);
            if (!r) continue;
            free(r->bus_path);
            r->bus_path = xstrdup(fld[2]);
        } else if (!strcmp(fld[0], "NESTEDCLIP") && nf >= 6) {
            EventRec *r = rec_find(fld[1]);
            if (!r) continue;
            GROW(r->nested, r->nnested, r->capnested);
            NestedClip *nc = &r->nested[r->nnested++];
            memset(nc, 0, sizeof *nc);
            nc->pos = atol(fld[2]);
            nc->len = atol(fld[3]);
            nc->target_path = xstrdup(fld[4]);
            const char *gh = fld[5];
            for (int i = 0; i < 16 && gh[2 * i] && gh[2 * i + 1]; i++) {
                char byte[3] = {gh[2 * i], gh[2 * i + 1], 0};
                nc->guid[i] = (unsigned char)strtoul(byte, NULL, 16);
            }
        } else if (!strcmp(fld[0], "NSEG") && nf >= 7) {
            EventRec *r = rec_find(fld[1]);
            if (!r) continue;
            unsigned char want[16] = {0};
            for (int i = 0; i < 16 && fld[2][2 * i] && fld[2][2 * i + 1]; i++) {
                char byte[3] = {fld[2][2 * i], fld[2][2 * i + 1], 0};
                want[i] = (unsigned char)strtoul(byte, NULL, 16);
            }
            for (int i = 0; i < r->nnested; i++) {
                if (memcmp(r->nested[i].guid, want, 16)) continue;
                NestedClip *nc = &r->nested[i];
                GROW(nc->segs, nc->nsegs, nc->capsegs);
                Seg *s = &nc->segs[nc->nsegs++];
                s->upper = atoi(fld[3]);
                s->lower = atoi(fld[4]);
                s->pos = atol(fld[5]);
                s->tempo = strtod(fld[6], NULL);
                break;
            }
        } else if ((!strcmp(fld[0], "USERPROPF") || !strcmp(fld[0], "USERPROPS")) && nf >= 4) {
            EventRec *r = rec_find(fld[1]);
            if (!r) continue;
            GROW(r->props, r->nprops, r->capprops);
            UserProp *p = &r->props[r->nprops++];
            memset(p, 0, sizeof *p);
            p->name = xstrdup(fld[2]);
            if (fld[0][8] == 'F') p->type = UP_FLOAT, p->f = strtof(fld[3], NULL);
            else p->type = UP_STRING, p->s = xstrdup(fld[3]);
        }
    }
    free(line);
    NRECS = n;
}

/* Populate the table by parsing a bank directory natively (pass 6). */
static char BANK_DIR[1024];
static int table_load_banks(const char *dir) {
    if (!dir || !*dir) return 0;
    NfParseCounts counts;
    char err[160] = {0};
    NfBankDb *db = nf_banks_load(dir, &counts, err, sizeof err);
    if (!db) return 0;
    FILE *tf = tmpfile();
    if (!tf) { nf_banks_free(db); return 0; }
    nf_banks_emit_tsv(db, tf, NULL);
    nf_banks_free(db);
    rewind(tf);
    table_parse_stream(tf);
    fclose(tf);
    return NRECS > 0;
}

static int BANKDIR_TRIED;
static void table_try_bankdir(void);

static void table_load(void) {
    if (TABLE_STATE) return;
    const char *path = getenv("NOITAFORGE_NATIVE_TABLE");
    if (path && *path) {
        FILE *f = fopen(path, "r");
        if (f) {
            table_parse_stream(f);
            fclose(f);
            TABLE_STATE = 1;
            return;
        }
        /* unreadable cache: fall through to native bank parsing */
    }
    const char *dir = getenv("NOITAFORGE_NATIVE_BANKS");
    if (dir && *dir && table_load_banks(dir)) { TABLE_STATE = 1; return; }
    TABLE_STATE = -1;
}

/* Lazy retry once a LoadBankFile path reveals the bank directory. */
static void table_try_bankdir(void) {
    if (TABLE_STATE != -1 || BANKDIR_TRIED || !BANK_DIR[0]) return;
    BANKDIR_TRIED = 1;
    const char *dir = getenv("NOITAFORGE_NATIVE_BANKS");
    if (dir && *dir) return; /* env dir already failed in table_load */
    if (table_load_banks(BANK_DIR)) TABLE_STATE = 1;
}

/* ------------------------------------------------------------------ */
/* Shared (global) parameters and seek smoothing                       */
/*                                                                     */
/* Oracle-measured in pass 5 (docs/AUDIO-POC.md): finalvalue moves    */
/* toward value per update quantum at seek_up units/s rising and      */
/* seek_down falling (PRMB floats 4/5); a zero speed in a direction   */
/* snaps. Parameters with the GLOBAL flag (0x04) share one storage    */
/* slot across instances, keyed by parameter ID; no Noita parameter   */
/* carries the flag today, so this is fidelity for future banks.      */
/* Automatic (type-1) parameters reject sets and their finalvalue is  */
/* the listener distance clamped to [minimum, maximum].               */
/* ------------------------------------------------------------------ */

typedef struct GlobalParam {
    unsigned int id1, id2;
    float value, final, seek_up, seek_down, minimum, maximum;
    int init;
    struct GlobalParam *next;
} GlobalParam;

static GlobalParam *GLOBALS;
static float LISTENER_POS[3];
static float MASTER_VOLUME = 1.0f;

static GlobalParam *global_find(unsigned int id1, unsigned int id2, int create) {
    for (GlobalParam *g = GLOBALS; g; g = g->next)
        if (g->id1 == id1 && g->id2 == id2) return g;
    if (!create) return NULL;
    GlobalParam *g = calloc(1, sizeof *g);
    g->id1 = id1, g->id2 = id2, g->next = GLOBALS, GLOBALS = g;
    return g;
}

static int is_global(Param *p) { return (p->flags & 0x04) != 0; }
static int is_automatic(Param *p) { return p->type == 1; }

static int param_index_by_id(EventRec *r, FMOD_STUDIO_PARAMETER_ID id);

static float seek_step(float final, float target, Param *p, double dt) {
    if (final == target) return final;
    float speed = target > final ? p->seek_up : p->seek_down;
    if (speed <= 0) return target;
    double step = speed * dt;
    if (target > final) return (float)fmin(final + step, target);
    return (float)fmax(final - step, target);
}

/* ------------------------------------------------------------------ */
/* Core / system                                                       */
/* ------------------------------------------------------------------ */

static FMOD_RESULT thread_setattributes(FMOD_THREAD_TYPE t, FMOD_THREAD_AFFINITY a, FMOD_THREAD_PRIORITY p, FMOD_THREAD_STACK_SIZE s) {
    (void)t, (void)a, (void)p, (void)s;
    return FM_OK;
}
static FMOD_RESULT sys_getmastercg(FMOD_SYSTEM *s, FMOD_CHANNELGROUP **cg) { *cg = (FMOD_CHANNELGROUP *)O(s)->aux; return FM_OK; }
static FMOD_RESULT sys_getversion(FMOD_SYSTEM *s, unsigned int *v) { (void)s, *v = FMOD_VERSION_NATIVE; return FM_OK; }
static FMOD_RESULT sys_set3d(FMOD_SYSTEM *s, float d, float f, float r) { (void)s, (void)d, (void)f, (void)r; return FM_OK; }
static FMOD_RESULT sys_setdspbuffer(FMOD_SYSTEM *s, unsigned int n, int k) { (void)s, (void)n, (void)k; return FM_OK; }
static FMOD_RESULT sys_setoutput(FMOD_SYSTEM *s, FMOD_OUTPUTTYPE t) { (void)s, (void)t; return FM_OK; }
static FMOD_RESULT sys_setsoftwarechannels(FMOD_SYSTEM *s, int n) { (void)s, (void)n; return FM_OK; }
/* Setter discipline: plain store with unchanged-value early-out. */
static FMOD_RESULT cg_setvolume(FMOD_CHANNELGROUP *g, float v) {
    Obj *o = O(g);
    if (o->volume == v) return FM_OK;
    o->volume = v;
    MASTER_VOLUME = v; /* the only channel group the skeleton creates is master */
    return FM_OK;
}

static FMOD_RESULT studio_create(FMOD_STUDIO_SYSTEM **out, unsigned int version) {
    (void)version;
    table_load();
    Obj *s = obj_new(K_SYSTEM, ""), *core = obj_new(K_CORE, "");
    core->aux = obj_new(K_CHANNELGROUP, "");
    s->next = core;
    *out = (FMOD_STUDIO_SYSTEM *)s;
    return FM_OK;
}
static FMOD_RESULT studio_initialize(FMOD_STUDIO_SYSTEM *s, int n, FMOD_STUDIO_INITFLAGS sf, FMOD_INITFLAGS f, void *x) {
    (void)s, (void)n, (void)sf, (void)f, (void)x;
    LAST_NS = now_ns();
    return FM_OK;
}
static FMOD_RESULT studio_release(FMOD_STUDIO_SYSTEM *s) {
    free(O(s)->next->aux), free(O(s)->next), free(s);
    return FM_OK;
}

/* Timeline beat properties layout the bridge copies verbatim (24 bytes):
 * {bar, beat, position(ms), tempo, signature upper, signature lower}. */
typedef struct { int bar, beat, position; float tempo; int upper, lower; } BeatProps;

static void fire(Obj *inst, unsigned int type, void *params) {
    if (inst->cb && (inst->mask & type)) inst->cb(type, (FMOD_STUDIO_EVENTINSTANCE *)inst, params);
}

static int tl_ev_cmp(const void *a, const void *b) {
    const TlEv *ea = a, *eb = b;
    if (ea->pos != eb->pos) return ea->pos < eb->pos ? -1 : 1;
    /* At equal positions: markers, then nested beats, then beats (the
     * oracle's nested/beat order at equal positions varies between
     * instances; this is the deterministic skeleton choice). */
    int ra = ea->is_beat == 0 ? 0 : ea->is_beat == 2 ? 1 : 2;
    int rb = eb->is_beat == 0 ? 0 : eb->is_beat == 2 ? 1 : 2;
    if (ra != rb) return ra - rb;
    return ea->seq - eb->seq;
}

static int seg_cmp(const void *a, const void *b) {
    long pa = ((const Seg *)a)->pos, pb = ((const Seg *)b)->pos;
    return (pa > pb) - (pa < pb);
}

/* Precompute the beat/marker callback sequence for one playback of rec,
 * with beatengine.c semantics: tempo segments sorted by position reset
 * bar/beat to 1/1, beats every 48000*60/tempo samples, empty-name markers
 * never fire, markers before beats at equal positions. */
static void build_events(Obj *inst) {
    free(inst->events);
    inst->events = NULL;
    inst->nevents = 0;
    inst->next_ev = 0;
    EventRec *r = inst->rec;
    if (!r) return;
    long end = r->length_ms > 0 ? r->length_ms * 48L : 0;
    int cap = 64, n = 0;
    TlEv *evs = malloc(sizeof *evs * cap);
    Seg *segs = malloc(sizeof *segs * (r->nsegs ? r->nsegs : 1));
    memcpy(segs, r->segs, sizeof *segs * r->nsegs);
    qsort(segs, r->nsegs, sizeof *segs, seg_cmp);
    int bseq = 0;
    for (int i = 0; i < r->nsegs; i++) {
        Seg *s = &segs[i];
        if (s->tempo <= 0) continue;
        long seg_end = (i + 1 < r->nsegs) ? segs[i + 1].pos : 0;
        double spb = 48000.0 * 60.0 / s->tempo;
        int lo = s->lower > 0 ? s->lower : 4;
        for (int k = 0;; k++) {
            double p = s->pos + k * spb;
            if ((seg_end && p >= seg_end) || (end && p >= end)) break;
            GROW(evs, n, cap);
            TlEv *e = &evs[n++];
            memset(e, 0, sizeof *e);
            e->pos = p;
            e->is_beat = 1;
            e->seq = bseq++;
            e->bar = 1 + k / lo;
            e->beat = 1 + k % lo;
            e->upper = s->upper;
            e->lower = s->lower;
            e->tempo = (float)s->tempo;
        }
    }
    free(segs);
    for (int i = 0; i < r->nmarkers; i++) {
        if (!r->markers[i].name[0]) continue;
        if (end && r->markers[i].pos >= end) continue;
        GROW(evs, n, cap);
        TlEv *e = &evs[n++];
        memset(e, 0, sizeof *e);
        e->pos = r->markers[i].pos;
        e->is_beat = 0;
        e->seq = i;
        e->name = r->markers[i].name;
    }
    /* Nested beats: EVIT clips spawn a nested instance whose own tempo
     * segments fire NESTED_TIMELINE_BEAT (oracle-verified pass 5:
     * intro/00track beats at the outer clip offset, positions in the
     * nested event's timeline). Bounded to the clip window. */
    for (int ci = 0; ci < r->nnested; ci++) {
        NestedClip *nc = &r->nested[ci];
        const Seg *src = nc->segs;
        int nsrc = nc->nsegs;
        if (!nsrc) {
            EventRec *tr = rec_find(nc->target_path);
            if (!tr) continue;
            src = tr->segs, nsrc = tr->nsegs;
        }
        if (!nsrc) continue;
        Seg *tsegs = malloc(sizeof *tsegs * (size_t)nsrc);
        memcpy(tsegs, src, sizeof *tsegs * (size_t)nsrc);
        qsort(tsegs, nsrc, sizeof *tsegs, seg_cmp);
        long win_end = nc->pos + nc->len;
        if (end && win_end > end) win_end = end;
        int nseq = 100000 + ci * 100000;
        for (int i = 0; i < nsrc; i++) {
            Seg *s = &tsegs[i];
            if (s->tempo <= 0) continue;
            long seg_end = (i + 1 < nsrc) ? nc->pos + tsegs[i + 1].pos : win_end;
            if (seg_end > win_end) seg_end = win_end;
            double spb = 48000.0 * 60.0 / s->tempo;
            int lo = s->lower > 0 ? s->lower : 4;
            for (int k = 0;; k++) {
                double p = nc->pos + s->pos + k * spb;
                if (p >= seg_end) break;
                GROW(evs, n, cap);
                TlEv *e = &evs[n++];
                memset(e, 0, sizeof *e);
                e->pos = p;
                e->is_beat = 2;
                e->seq = nseq++;
                e->bar = 1 + k / lo;
                e->beat = 1 + k % lo;
                e->upper = s->upper;
                e->lower = s->lower;
                e->tempo = (float)s->tempo;
                memcpy(e->guid, nc->guid, 16);
                e->aux_pos = s->pos + k * spb;
            }
        }
        free(tsegs);
    }
    qsort(evs, n, sizeof *evs, tl_ev_cmp);
    inst->events = evs;
    inst->nevents = n;
}

/* ------------------------------------------------------------------ */
/* Sample playback voices (pass 5)                                     */
/*                                                                     */
/* Each CLIP of a started instance becomes a Voice: a producer thread */
/* decodes the FSB5 sample (runtime/fsb5.c) into a 2-second ring      */
/* buffer; fmod_native_render() mixes the clip's audible window       */
/* [mix0+pos, mix0+pos+len) at 48 kHz stereo. The render clock (mix    */
/* frames) advances only inside render(), driven by the AUHAL         */
/* callback when device output is enabled or by offline harnesses.    */
/* Voices whose instance is paused/stopped/released stop consuming.   */
/* ------------------------------------------------------------------ */

typedef struct Voice {
    struct Voice *next;  /* global active list */
    struct Voice *inext; /* owning instance's list */
    Obj *inst;           /* NULLed under VOICE_LOCK when the instance dies */
    long start_pos, len; /* timeline window, samples */
    long mix0;           /* MIX_FRAMES at creation */
    int channels;
    Fsb5Decoder *dec;
    pthread_t th;
    int started;
    float *ring;
    long ring_cap; /* frames */
    long ring_write, ring_read;
    int eof, stop, dead;
    pthread_mutex_t lock;
    pthread_cond_t cond;
    /* resync (backward seek, pass 6): the producer reopens the decoder
     * and discards resync_skip frames; ring counters restart at 0,
     * which then corresponds to src frame src_base. */
    char *bankname;
    int fsb, sample;
    char *dllpath;
    long src_base;
    long resync_skip;
    unsigned resync_gen;
    int resync_pending;
} Voice;

static Voice *VOICES;
static pthread_mutex_t VOICE_LOCK = PTHREAD_MUTEX_INITIALIZER;
static long MIX_FRAMES;
static long RENDERED_FRAMES; /* frames actually handed out by the device callback */
static int OUT_STATE;        /* 0 unprobed, 1 device on, -1 failed/disabled */

typedef struct BankEnt {
    char *base;
    Fsb5Bank *bank;
    struct BankEnt *next;
} BankEnt;

static BankEnt *BANKS;
static os_unfair_lock BANK_LOCK = OS_UNFAIR_LOCK_INIT;

static Fsb5Bank *bank_lookup(const char *basename) {
    os_unfair_lock_lock(&BANK_LOCK);
    for (BankEnt *e = BANKS; e; e = e->next)
        if (!strcmp(e->base, basename)) {
            Fsb5Bank *b = e->bank;
            os_unfair_lock_unlock(&BANK_LOCK);
            return b;
        }
    os_unfair_lock_unlock(&BANK_LOCK);
    char path[2048];
    const char *dir = getenv("NOITAFORGE_NATIVE_BANKS");
    if (!dir || !*dir) dir = BANK_DIR;
    if (dir && *dir) snprintf(path, sizeof path, "%s/%s", dir, basename);
    else snprintf(path, sizeof path, "%s", basename);
    char err[128] = {0};
    Fsb5Bank *b = fsb5_open(path, err, sizeof err);
    if (!b) return NULL;
    os_unfair_lock_lock(&BANK_LOCK);
    BankEnt *e = malloc(sizeof *e);
    e->base = xstrdup(basename), e->bank = b, e->next = BANKS, BANKS = e;
    os_unfair_lock_unlock(&BANK_LOCK);
    return b;
}

static void *voice_producer(void *arg) {
    Voice *v = arg;
    float buf[2048 * 2];
    for (;;) {
        /* Backward-seek resync: reopen + skip (pass 6 voice hardening). */
        pthread_mutex_lock(&v->lock);
        int do_resync = v->resync_pending && !v->stop;
        unsigned gen = v->resync_gen;
        long skip = v->resync_skip;
        if (do_resync) v->resync_pending = 0;
        pthread_mutex_unlock(&v->lock);
        if (do_resync) {
            if (v->dec) fsb5_decoder_close(v->dec);
            v->dec = NULL;
            Fsb5Bank *b = v->bankname ? bank_lookup(v->bankname) : NULL;
            char err[128] = {0};
            if (b) v->dec = fsb5_decoder_open(b, v->fsb, v->sample, v->dllpath, err, sizeof err);
            if (!v->dec) {
                pthread_mutex_lock(&v->lock);
                v->eof = 1;
                pthread_cond_broadcast(&v->cond);
                pthread_mutex_unlock(&v->lock);
                /* wait for a backward-seek resync or stop */
                pthread_mutex_lock(&v->lock);
                while (!v->stop && !v->resync_pending) {
                    struct timespec ts;
                    clock_gettime(CLOCK_REALTIME, &ts);
                    ts.tv_nsec += 20000000L;
                    if (ts.tv_nsec >= 1000000000L) ts.tv_sec++, ts.tv_nsec -= 1000000000L;
                    pthread_cond_timedwait(&v->cond, &v->lock, &ts);
                }
                int stopped = v->stop;
                pthread_mutex_unlock(&v->lock);
                if (stopped) break;
                continue;
            }
            long left = skip;
            int bad = 0, stopped = 0;
            while (left > 0) {
                int want = left > 2048 ? 2048 : (int)left;
                int r = fsb5_decoder_read(v->dec, buf, want);
                if (r <= 0) { bad = 1; break; }
                left -= r;
                pthread_mutex_lock(&v->lock);
                stopped = v->stop;
                pthread_mutex_unlock(&v->lock);
                if (stopped) break;
            }
            pthread_mutex_lock(&v->lock);
            unsigned g2 = v->resync_gen;
            stopped = v->stop;
            if (bad) v->eof = 1;
            pthread_cond_broadcast(&v->cond);
            pthread_mutex_unlock(&v->lock);
            if (stopped) break;
            if (bad) {
                /* decoder exhausted mid-skip: idle-wait like EOF */
                pthread_mutex_lock(&v->lock);
                while (!v->stop && !v->resync_pending) {
                    struct timespec ts;
                    clock_gettime(CLOCK_REALTIME, &ts);
                    ts.tv_nsec += 20000000L;
                    if (ts.tv_nsec >= 1000000000L) ts.tv_sec++, ts.tv_nsec -= 1000000000L;
                    pthread_cond_timedwait(&v->cond, &v->lock, &ts);
                }
                stopped = v->stop;
                pthread_mutex_unlock(&v->lock);
                if (stopped) break;
                continue;
            }
            if (g2 != gen) continue; /* a newer seek landed mid-skip */
            continue;
        }
        pthread_mutex_lock(&v->lock);
        int stop = v->stop;
        pthread_mutex_unlock(&v->lock);
        if (stop) break;
        int r = fsb5_decoder_read(v->dec, buf, 2048);
        if (r <= 0) {
            pthread_mutex_lock(&v->lock);
            v->eof = 1;
            pthread_cond_broadcast(&v->cond);
            pthread_mutex_unlock(&v->lock);
            /* Idle at EOF until a backward seek resyncs or we stop:
             * the thread must survive EOF for resync to work. */
            pthread_mutex_lock(&v->lock);
            while (!v->stop && !v->resync_pending) {
                struct timespec ts;
                clock_gettime(CLOCK_REALTIME, &ts);
                ts.tv_nsec += 20000000L;
                if (ts.tv_nsec >= 1000000000L) ts.tv_sec++, ts.tv_nsec -= 1000000000L;
                pthread_cond_timedwait(&v->cond, &v->lock, &ts);
            }
            int stopped = v->stop;
            pthread_mutex_unlock(&v->lock);
            if (stopped) break;
            continue;
        }
        pthread_mutex_lock(&v->lock);
        while (!v->stop && !v->resync_pending && v->ring_write - v->ring_read + r > v->ring_cap) {
            struct timespec ts;
            clock_gettime(CLOCK_REALTIME, &ts);
            ts.tv_nsec += 20000000L;
            if (ts.tv_nsec >= 1000000000L) ts.tv_sec++, ts.tv_nsec -= 1000000000L;
            pthread_cond_timedwait(&v->cond, &v->lock, &ts);
        }
        if (!v->stop && !v->resync_pending) {
            for (int i = 0; i < r * v->channels; i++)
                v->ring[(v->ring_write * v->channels + i) % (v->ring_cap * v->channels)] = buf[i];
            v->ring_write += r;
            pthread_cond_broadcast(&v->cond);
        }
        int stop2 = v->stop;
        pthread_mutex_unlock(&v->lock);
        if (stop2) break;
    }
    return NULL;
}

static void voices_kill_instance(Obj *inst, int detach) {
    pthread_mutex_lock(&VOICE_LOCK);
    for (Voice *v = (Voice *)inst->voices; v; v = v->inext) {
        pthread_mutex_lock(&v->lock);
        v->dead = 1, v->stop = 1;
        pthread_cond_broadcast(&v->cond);
        pthread_mutex_unlock(&v->lock);
        if (detach) v->inst = NULL;
    }
    if (detach) inst->voices = NULL;
    pthread_mutex_unlock(&VOICE_LOCK);
}

/* Weighted-random playlist picks (stock FMOD picks per spawn). */
static uint32_t PRNG_STATE;
static float prng_float(void) {
    if (!PRNG_STATE) {
        const char *seed = getenv("NOITAFORGE_NATIVE_PLAYLIST_SEED");
        PRNG_STATE = seed ? (uint32_t)strtoul(seed, NULL, 0) : (uint32_t)(now_ns() ^ (now_ns() >> 32));
        if (!PRNG_STATE) PRNG_STATE = 0x9e3779b9u;
    }
    uint32_t x = PRNG_STATE;
    x ^= x << 13, x ^= x >> 17, x ^= x << 5;
    PRNG_STATE = x;
    return (float)(x >> 8) / 16777216.0f;
}

/* Mark one chosen clip index per playlist group in chosen[]. */
static void playlist_pick(EventRec *r, char *chosen) {
    for (int i = 0; i < r->nclips; i++) {
        if (r->clips[i].group <= 0 || chosen[i] == 2) continue;
        int g = r->clips[i].group;
        double total = 0;
        for (int j = i; j < r->nclips; j++)
            if (r->clips[j].group == g && r->clips[j].weight > 0) total += r->clips[j].weight;
        double pick = total > 0 ? prng_float() * total : 0;
        int sel = -1;
        for (int j = i; j < r->nclips; j++) {
            if (r->clips[j].group != g) continue;
            chosen[j] = 2; /* decided */
            if (sel < 0) {
                double w = r->clips[j].weight > 0 ? r->clips[j].weight : 0;
                if (pick < w) sel = j;
                else pick -= w;
            }
        }
        if (sel < 0) sel = i; /* all-zero weights: first candidate */
        chosen[sel] = 1;
    }
}

/* Voice cap (pass 6): producer threads are the scarce resource.
 * NOITAFORGE_NATIVE_MAX_VOICES, default 64. */
static int voice_cap(void) {
    const char *e = getenv("NOITAFORGE_NATIVE_MAX_VOICES");
    int cap = e ? atoi(e) : 64;
    return cap > 0 ? cap : 64;
}

static int voice_count_locked(void) {
    int n = 0;
    for (Voice *v = VOICES; v; v = v->next)
        if (!v->dead) n++;
    return n;
}

static void voices_reap(void);

static void voices_start(Obj *inst) {
    EventRec *r = inst->rec;
    if (!r || !r->nclips) return;
    /* Restarting an instance replaces its previous voices. */
    voices_kill_instance(inst, 0);
    voices_reap();
    char *chosen = calloc(r->nclips, 1);
    for (int i = 0; i < r->nclips; i++)
        if (r->clips[i].group <= 0) chosen[i] = 1;
    playlist_pick(r, chosen);
    const char *dll = getenv("NOITAFORGE_NATIVE_FMOD_DLL");
    pthread_mutex_lock(&VOICE_LOCK);
    long m0 = MIX_FRAMES;
    pthread_mutex_unlock(&VOICE_LOCK);
    for (int i = 0; i < r->nclips; i++) {
        if (chosen[i] != 1) continue;
        Clip *c = &r->clips[i];
        int pass = 1;
        for (int k = 0; k < 2 && pass; k++) {
            if (!c->cond[k].present) continue;
            FMOD_STUDIO_PARAMETER_ID id = {c->cond[k].id1, c->cond[k].id2};
            int idx = param_index_by_id(r, id);
            if (idx >= 0 && inst->values) {
                float val = inst->values[idx];
                if (val < c->cond[k].lo || val > c->cond[k].hi) pass = 0;
            }
            /* Unknown parameter on this event: gate passes (v1). */
        }
        if (!pass) continue;
        {
            pthread_mutex_lock(&VOICE_LOCK);
            int atcap = voice_count_locked() >= voice_cap();
            pthread_mutex_unlock(&VOICE_LOCK);
            if (atcap) continue;
        }
        Fsb5Bank *bank = bank_lookup(c->bank);
        if (!bank) continue;
        Fsb5SampleInfo info;
        if (fsb5_sample_info(bank, c->fsb, c->sample, &info)) continue;
        if (!info.frames || info.channels < 1 || info.channels > 2) continue;
        char err[128] = {0};
        Fsb5Decoder *dec = fsb5_decoder_open(bank, c->fsb, c->sample, dll, err, sizeof err);
        if (!dec) continue;
        Voice *v = calloc(1, sizeof *v);
        v->inst = inst;
        v->start_pos = c->pos;
        v->len = c->len > 0 ? c->len : (long)info.frames;
        v->mix0 = m0;
        v->channels = info.channels;
        v->dec = dec;
        v->bankname = xstrdup(c->bank);
        v->fsb = c->fsb;
        v->sample = c->sample;
        v->dllpath = dll ? xstrdup(dll) : NULL;
        v->ring_cap = 48000L * 2;
        v->ring = malloc(sizeof(float) * (size_t)v->ring_cap * (size_t)info.channels);
        pthread_mutex_init(&v->lock, NULL);
        pthread_cond_init(&v->cond, NULL);
        if (pthread_create(&v->th, NULL, voice_producer, v)) {
            fsb5_decoder_close(dec), free(v->ring), free(v->bankname), free(v->dllpath), free(v);
            continue;
        }
        v->started = 1;
        pthread_mutex_lock(&VOICE_LOCK);
        v->next = VOICES, VOICES = v;
        v->inext = (Voice *)inst->voices, inst->voices = v;
        pthread_mutex_unlock(&VOICE_LOCK);
    }
    free(chosen);
}

static void voices_reap(void) {
    Voice *dead = NULL;
    pthread_mutex_lock(&VOICE_LOCK);
    long mf = MIX_FRAMES;
    Voice **link = &VOICES;
    while (*link) {
        Voice *v = *link;
        int finished = v->dead;
        if (!finished) {
            pthread_mutex_lock(&v->lock);
            finished = v->eof && (mf >= v->mix0 + v->start_pos + v->len);
            pthread_mutex_unlock(&v->lock);
        }
        if (finished) {
            *link = v->next;
            v->next = dead, dead = v;
            if (v->inst) {
                Voice **il = (Voice **)&v->inst->voices;
                while (*il && *il != v) il = &(*il)->inext;
                if (*il) *il = v->inext;
            }
        } else link = &v->next;
    }
    pthread_mutex_unlock(&VOICE_LOCK);
    while (dead) {
        Voice *v = dead;
        dead = v->next;
        pthread_mutex_lock(&v->lock);
        v->stop = 1;
        pthread_cond_broadcast(&v->cond);
        pthread_mutex_unlock(&v->lock);
        if (v->started) pthread_join(v->th, NULL);
        fsb5_decoder_close(v->dec);
        free(v->ring);
        free(v->bankname);
        free(v->dllpath);
        pthread_mutex_destroy(&v->lock);
        pthread_cond_destroy(&v->cond);
        free(v);
    }
}

/*
 * Mix frames of 48 kHz stereo float32 into out (zeroed first). Offline
 * harnesses call this directly; the AUHAL callback calls it from the
 * render thread. Returns frames mixed.
 */
int fmod_native_render(float *out, int frames) {
    if (!out || frames <= 0) return 0;
    memset(out, 0, sizeof(float) * (size_t)frames * 2);
    pthread_mutex_lock(&VOICE_LOCK);
    long g0 = MIX_FRAMES;
    for (Voice *v = VOICES; v; v = v->next) {
        Obj *inst = v->inst;
        if (v->dead || !inst || !inst->playing || inst->paused) continue;
        float gain = inst->volume * MASTER_VOLUME * bus_gain_for(inst->rec);
        long win0 = v->mix0 + v->start_pos;
        long src0 = g0 - win0;
        long need_from = src0 < 0 ? 0 : src0;
        long need_to = src0 + frames > v->len ? v->len : src0 + frames;
        if (need_to <= need_from) continue;
        long off = need_from - src0;
        pthread_mutex_lock(&v->lock);
        long ring_from = need_from - v->src_base;
        if (ring_from < 0) ring_from = 0;
        if (v->ring_read < ring_from) v->ring_read = ring_from;
        long avail = v->ring_write - v->ring_read;
        long take = avail < need_to - need_from ? avail : need_to - need_from;
        if (take < 0) take = 0;
        float *dst = out + off * 2;
        long capch = v->ring_cap * v->channels;
        for (long i = 0; i < take; i++) {
            const float *s = v->ring + ((v->ring_read + i) * v->channels) % capch;
            if (v->channels == 1) {
                dst[i * 2] += s[0] * gain;
                dst[i * 2 + 1] += s[0] * gain;
            } else {
                dst[i * 2] += s[0] * gain;
                dst[i * 2 + 1] += s[1] * gain;
            }
        }
        v->ring_read += take;
        pthread_cond_broadcast(&v->cond);
        pthread_mutex_unlock(&v->lock);
    }
    MIX_FRAMES += frames;
    pthread_mutex_unlock(&VOICE_LOCK);
    return frames;
}

long fmod_native_mix_frames(void) {
    pthread_mutex_lock(&VOICE_LOCK);
    long m = MIX_FRAMES;
    pthread_mutex_unlock(&VOICE_LOCK);
    return m;
}

/* Harness introspection (pass 6): live voice count and per-voice
 * sample identity (list order, newest first). */
int fmod_native_active_voices(void) {
    pthread_mutex_lock(&VOICE_LOCK);
    int n = voice_count_locked();
    pthread_mutex_unlock(&VOICE_LOCK);
    return n;
}

int fmod_native_voice_info(int idx, char *bankbuf, size_t bankcap, int *fsb, int *sample) {
    pthread_mutex_lock(&VOICE_LOCK);
    Voice *v = VOICES;
    while (v && idx-- > 0) v = v->next;
    int ok = v && !v->dead;
    if (ok) {
        if (bankbuf && bankcap) snprintf(bankbuf, bankcap, "%s", v->bankname ? v->bankname : "");
        if (fsb) *fsb = v->fsb;
        if (sample) *sample = v->sample;
    }
    pthread_mutex_unlock(&VOICE_LOCK);
    return ok ? 0 : -1;
}

/* ------------------------------------------------------------------ */
/* AUHAL device output (dlopen'd AudioToolbox; env-gated)              */
/* ------------------------------------------------------------------ */

#include <AudioUnit/AudioUnit.h>

typedef AudioComponent (*AUNextFn)(AudioComponent, AudioComponentDescription *);
typedef OSStatus (*AUCompNewFn)(AudioComponent, AudioUnit *);
typedef OSStatus (*AUSetPropFn)(AudioUnit, AudioUnitPropertyID, AudioUnitScope, AudioUnitElement, const void *, UInt32);
typedef OSStatus (*AUGetPropFn)(AudioUnit, AudioUnitPropertyID, AudioUnitScope, AudioUnitElement, void *, UInt32 *);
typedef OSStatus (*AUInitFn)(AudioUnit);
typedef OSStatus (*AUStartFn)(AudioUnit);

static OSStatus auhal_render(void *ref, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *ts,
                             UInt32 bus, UInt32 frames, AudioBufferList *io) {
    (void)ref, (void)flags, (void)ts, (void)bus;
    if (io && io->mNumberBuffers >= 1 && io->mBuffers[0].mData && io->mBuffers[0].mDataByteSize >= frames * 8)
        fmod_native_render((float *)io->mBuffers[0].mData, (int)frames);
    __sync_fetch_and_add(&RENDERED_FRAMES, frames);
    return noErr;
}

static void out_ensure(void) {
    if (OUT_STATE) return;
    OUT_STATE = -1;
    const char *env = getenv("NOITAFORGE_NATIVE_AUDIO_OUT");
    if (!env || !*env || !strcmp(env, "0")) return;
    void *h = dlopen("/System/Library/Frameworks/AudioToolbox.framework/AudioToolbox", RTLD_LAZY);
    if (!h) { fprintf(stderr, "[noitaforge-native] AudioToolbox dlopen failed\n"); return; }
    AUNextFn find_next = (AUNextFn)dlsym(h, "AudioComponentFindNext");
    AUCompNewFn comp_new = (AUCompNewFn)dlsym(h, "AudioComponentInstanceNew");
    AUSetPropFn set_prop = (AUSetPropFn)dlsym(h, "AudioUnitSetProperty");
    AUGetPropFn get_prop = (AUGetPropFn)dlsym(h, "AudioUnitGetProperty");
    AUInitFn init_fn = (AUInitFn)dlsym(h, "AudioUnitInitialize");
    AUStartFn start_fn = (AUStartFn)dlsym(h, "AudioOutputUnitStart");
    if (!find_next || !comp_new || !set_prop || !get_prop || !init_fn || !start_fn) {
        fprintf(stderr, "[noitaforge-native] AudioUnit symbols missing\n");
        return;
    }
    AudioComponentDescription desc;
    memset(&desc, 0, sizeof desc);
    desc.componentType = kAudioUnitType_Output;
    desc.componentSubType = kAudioUnitSubType_HALOutput;
    desc.componentManufacturer = kAudioUnitManufacturer_Apple;
    AudioComponent comp = find_next(NULL, &desc);
    if (!comp) { fprintf(stderr, "[noitaforge-native] no AUHAL component\n"); return; }
    AudioUnit au = NULL;
    if (comp_new(comp, &au) || !au) { fprintf(stderr, "[noitaforge-native] AUHAL create failed\n"); return; }
    UInt32 enable = 1;
    set_prop(au, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &enable, sizeof enable);
    AudioStreamBasicDescription fmt;
    memset(&fmt, 0, sizeof fmt);
    fmt.mSampleRate = 48000.0;
    fmt.mFormatID = kAudioFormatLinearPCM;
    fmt.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
    fmt.mBytesPerPacket = 8;
    fmt.mFramesPerPacket = 1;
    fmt.mBytesPerFrame = 8;
    fmt.mChannelsPerFrame = 2;
    fmt.mBitsPerChannel = 32;
    UInt32 fsz = sizeof fmt;
    if (get_prop(au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, &fmt, &fsz) == noErr)
        fprintf(stderr, "[noitaforge-native] device format %.0f Hz %u ch\n", fmt.mSampleRate, (unsigned)fmt.mChannelsPerFrame);
    OSStatus r = set_prop(au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, &fmt, sizeof fmt);
    if (r) { fprintf(stderr, "[noitaforge-native] AUHAL set 48k format failed (%d)\n", (int)r); return; }
    r = set_prop(au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &fmt, sizeof fmt);
    if (r) { fprintf(stderr, "[noitaforge-native] AUHAL set input format failed (%d)\n", (int)r); return; }
    AURenderCallbackStruct cb = {auhal_render, NULL};
    r = set_prop(au, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cb, sizeof cb);
    if (r) { fprintf(stderr, "[noitaforge-native] AUHAL render callback failed (%d)\n", (int)r); return; }
    r = init_fn(au);
    if (r) { fprintf(stderr, "[noitaforge-native] AUHAL init failed (%d)\n", (int)r); return; }
    r = start_fn(au);
    if (r) { fprintf(stderr, "[noitaforge-native] AUHAL start failed (%d)\n", (int)r); return; }
    OUT_STATE = 1;
    fprintf(stderr, "[noitaforge-native] AUHAL output running (48 kHz stereo)\n");
}

long fmod_native_device_frames(void) { return RENDERED_FRAMES; }

/* Process-wide instance registry: desc_createinstance has no system
 * handle, so Update walks this list instead of a per-system chain. */
static Obj *INSTANCES;

static FMOD_RESULT studio_update(FMOD_STUDIO_SYSTEM *s) {
    (void)s;
    long long now = now_ns();
    double dt = LAST_NS ? (now - LAST_NS) / 1e9 : 0.0;
    if (dt < 0) dt = 0;
    if (dt > 0.5) dt = 0.5;
    LAST_NS = now;
    for (Obj *inst = INSTANCES; inst; inst = inst->sys_next) {
        /* Seek smoothing + automatic parameters (oracle-measured). */
        if (inst->rec && inst->values && inst->finals) {
            for (int k = 0; k < inst->rec->nparams; k++) {
                Param *p = &inst->rec->params[k];
                if (is_global(p)) {
                    GlobalParam *g = global_find(p->id.data1, p->id.data2, 0);
                    if (g) inst->finals[k] = g->final;
                    continue;
                }
                if (is_automatic(p)) {
                    double dx = inst->pos3d[0] - LISTENER_POS[0];
                    double dy = inst->pos3d[1] - LISTENER_POS[1];
                    double dz = inst->pos3d[2] - LISTENER_POS[2];
                    float target = (float)sqrt(dx * dx + dy * dy + dz * dz);
                    if (target < p->minimum) target = p->minimum;
                    if (target > p->maximum) target = p->maximum;
                    inst->finals[k] = seek_step(inst->finals[k], target, p, dt);
                } else {
                    inst->finals[k] = seek_step(inst->finals[k], inst->values[k], p, dt);
                }
            }
        }
        if (!inst->playing || inst->paused) continue;
        inst->pos += dt * 48000.0;
        while (inst->next_ev < inst->nevents && inst->events[inst->next_ev].pos <= inst->pos) {
            TlEv *e = &inst->events[inst->next_ev++];
            if (e->is_beat == 1) {
                BeatProps bp = {e->bar, e->beat, (int)(e->pos * 1000.0 / 48000.0), e->tempo, e->upper, e->lower};
                fire(inst, FM_EVENT_CALLBACK_TIMELINE_BEAT, &bp);
            } else if (e->is_beat == 2) {
                struct { unsigned char guid[16]; BeatProps bp; } np;
                memcpy(np.guid, e->guid, 16);
                np.bp.bar = e->bar, np.bp.beat = e->beat;
                /* Position within the nested event's own timeline. */
                np.bp.position = (int)(e->aux_pos * 1000.0 / 48000.0);
                np.bp.tempo = e->tempo, np.bp.upper = e->upper, np.bp.lower = e->lower;
                fire(inst, FM_EVENT_CALLBACK_NESTED_TIMELINE_BEAT, &np);
            } else {
                FMOD_STUDIO_TIMELINE_MARKER_PROPERTIES mp = {e->name, (int)(e->pos * 1000.0 / 48000.0)};
                fire(inst, FM_EVENT_CALLBACK_TIMELINE_MARKER, &mp);
            }
        }
        EventRec *r = inst->rec;
        if (r && r->length_ms > 0 && inst->pos >= r->length_ms * 48.0) {
            inst->pos = r->length_ms * 48.0;
            inst->playing = 0;
            fire(inst, FM_EVENT_CALLBACK_STOPPED, NULL);
        }
    }
    for (GlobalParam *g = GLOBALS; g; g = g->next) {
        Param tmp;
        memset(&tmp, 0, sizeof tmp);
        tmp.seek_up = g->seek_up, tmp.seek_down = g->seek_down;
        g->final = seek_step(g->final, g->value, &tmp, dt);
    }
    voices_reap();
    return FM_OK;
}
static FMOD_BOOL studio_isvalid(FMOD_STUDIO_SYSTEM *s) { return s != NULL; }
static FMOD_RESULT studio_getcore(FMOD_STUDIO_SYSTEM *s, FMOD_SYSTEM **core) { *core = (FMOD_SYSTEM *)O(s)->next; return FM_OK; }
static FMOD_RESULT studio_getbus(FMOD_STUDIO_SYSTEM *s, const char *p, FMOD_STUDIO_BUS **b) {
    (void)s, *b = (FMOD_STUDIO_BUS *)named(K_BUS, p);
    return FM_OK;
}
static FMOD_RESULT studio_getevent(FMOD_STUDIO_SYSTEM *s, const char *p, FMOD_STUDIO_EVENTDESCRIPTION **d) {
    (void)s;
    table_load();
    table_try_bankdir();
    EventRec *r = p ? rec_find(p) : NULL;
    if (!r && TABLE_STATE == 1) { *d = NULL; return FM_ERR_EVENT_NOTFOUND; }
    Obj *desc = named(K_DESC, p);
    desc->rec = r;
    *d = (FMOD_STUDIO_EVENTDESCRIPTION *)desc;
    return FM_OK;
}
static FMOD_RESULT studio_loadbank(FMOD_STUDIO_SYSTEM *s, const char *p, FMOD_STUDIO_LOAD_BANK_FLAGS f, FMOD_STUDIO_BANK **b) {
    (void)s, (void)f, *b = (FMOD_STUDIO_BANK *)named(K_BANK, p);
    /* Remember the bank directory for clip sample lookup (the guest
     * passes Desktop bank files by relative path; the host-side
     * bridge resolves the game dir, and NOITAFORGE_NATIVE_BANKS wins
     * in bank_lookup when set). */
    if (p) {
        const char *slash = strrchr(p, '/');
        if (slash && slash != p) {
            size_t n = (size_t)(slash - p);
            if (n < sizeof BANK_DIR) memcpy(BANK_DIR, p, n), BANK_DIR[n] = 0;
        }
        table_try_bankdir();
    }
    return FM_OK;
}
static FMOD_RESULT studio_setcallback(FMOD_STUDIO_SYSTEM *s, FMOD_STUDIO_SYSTEM_CALLBACK cb, FMOD_STUDIO_SYSTEM_CALLBACK_TYPE m) {
    (void)s, (void)cb, (void)m;
    return FM_OK;
}
static FMOD_RESULT studio_setlistener(FMOD_STUDIO_SYSTEM *s, int i, const FMOD_3D_ATTRIBUTES *a, const FMOD_VECTOR *v) {
    (void)s, (void)i, (void)v;
    if (a) LISTENER_POS[0] = a->position.x, LISTENER_POS[1] = a->position.y, LISTENER_POS[2] = a->position.z;
    return FM_OK;
}

static const char *base_name(const char *path) {
    const char *b = path;
    for (const char *p = path; *p; p++)
        if (*p == '/' || *p == '\\') b = p + 1;
    return b;
}

static FMOD_RESULT bank_geteventcount(FMOD_STUDIO_BANK *b, int *n) {
    const char *bn = base_name(O(b)->name);
    int c = 0;
    for (int i = 0; i < NRECS; i++)
        if (!strcmp(RECS[i].bank, bn)) c++;
    *n = c;
    return FM_OK;
}
static FMOD_RESULT bank_geteventlist(FMOD_STUDIO_BANK *b, FMOD_STUDIO_EVENTDESCRIPTION **a, int cap, int *n) {
    const char *bn = base_name(O(b)->name);
    int c = 0;
    for (int i = 0; i < NRECS && (!a || c < cap); i++) {
        if (strcmp(RECS[i].bank, bn)) continue;
        Obj *desc = named(K_DESC, RECS[i].path);
        desc->rec = &RECS[i];
        if (a) a[c] = (FMOD_STUDIO_EVENTDESCRIPTION *)desc;
        c++;
    }
    if (n) *n = c;
    return FM_OK;
}

/* ------------------------------------------------------------------ */
/* Parameters                                                          */
/* ------------------------------------------------------------------ */

static int param_index_by_name(EventRec *r, const char *name) {
    if (!r || !name || !r->nparams) return -1;
    const char *leaf = strrchr(name, '/');
    const char *bare = name;
    if (!strncmp(name, "parameter:/", 11)) bare = name + 11;
    for (int i = 0; i < r->nparams; i++)
        if (!strcmp(r->params[i].name, name)) return i;
    for (int i = 0; i < r->nparams; i++)
        if (!strcmp(r->params[i].path, name)) return i;
    for (int i = 0; i < r->nparams; i++)
        if (!strcmp(r->params[i].name, bare)) return i;
    if (leaf) {
        for (int i = 0; i < r->nparams; i++) {
            const char *pp = r->params[i].path;
            const char *pl = strrchr(pp, '/');
            if (pl && !strcmp(pl + 1, leaf + 1)) return i;
            if (!strcmp(r->params[i].name, leaf + 1)) return i;
        }
    }
    return -1;
}

static int param_index_by_id(EventRec *r, FMOD_STUDIO_PARAMETER_ID id) {
    if (!r) return -1;
    for (int i = 0; i < r->nparams; i++)
        if (r->params[i].id.data1 == id.data1 && r->params[i].id.data2 == id.data2) return i;
    return -1;
}

static void param_fill(Param *p, FMOD_STUDIO_PARAMETER_DESCRIPTION *out) {
    memset(out, 0, sizeof *out);
    out->name = p->name;
    out->id = p->id;
    out->minimum = p->minimum;
    out->maximum = p->maximum;
    out->defaultvalue = p->defaultvalue;
    out->type = p->type;
    out->flags = p->flags;
}

static FMOD_RESULT desc_getparamcount(FMOD_STUDIO_EVENTDESCRIPTION *d, int *n) {
    EventRec *r = O(d)->rec;
    *n = r ? r->nparams : 0;
    return FM_OK;
}
static FMOD_RESULT desc_getparambyindex(FMOD_STUDIO_EVENTDESCRIPTION *d, int i, FMOD_STUDIO_PARAMETER_DESCRIPTION *p) {
    EventRec *r = O(d)->rec;
    if (!r || i < 0 || i >= r->nparams) return FM_ERR_EVENT_NOTFOUND;
    param_fill(&r->params[i], p);
    return FM_OK;
}
static FMOD_RESULT desc_getparambyname(FMOD_STUDIO_EVENTDESCRIPTION *d, const char *n, FMOD_STUDIO_PARAMETER_DESCRIPTION *p) {
    EventRec *r = O(d)->rec;
    int i = param_index_by_name(r, n);
    if (i < 0) return FM_ERR_EVENT_NOTFOUND;
    param_fill(&r->params[i], p);
    return FM_OK;
}
static FMOD_RESULT desc_getparambyid(FMOD_STUDIO_EVENTDESCRIPTION *d, FMOD_STUDIO_PARAMETER_ID id,
                                     FMOD_STUDIO_PARAMETER_DESCRIPTION *p) {
    EventRec *r = O(d)->rec;
    int i = param_index_by_id(r, id);
    if (i < 0) return FM_ERR_EVENT_NOTFOUND;
    param_fill(&r->params[i], p);
    return FM_OK;
}

/* ------------------------------------------------------------------ */
/* Description                                                         */
/* ------------------------------------------------------------------ */

static FMOD_RESULT desc_createinstance(FMOD_STUDIO_EVENTDESCRIPTION *d, FMOD_STUDIO_EVENTINSTANCE **out) {
    Obj *i = obj_new(K_INSTANCE, "");
    i->aux = O(d);
    i->rec = O(d)->rec;
    i->sys_next = INSTANCES;
    INSTANCES = i;
    if (i->rec && i->rec->nparams > 0) {
        i->values = malloc(sizeof(float) * i->rec->nparams);
        i->finals = malloc(sizeof(float) * i->rec->nparams);
        for (int k = 0; k < i->rec->nparams; k++) {
            Param *p = &i->rec->params[k];
            i->values[k] = p->defaultvalue;
            i->finals[k] = p->defaultvalue;
            if (is_global(p)) {
                GlobalParam *g = global_find(p->id.data1, p->id.data2, 1);
                if (!g->init)
                    g->init = 1, g->value = g->final = p->defaultvalue, g->seek_up = p->seek_up,
                    g->seek_down = p->seek_down, g->minimum = p->minimum, g->maximum = p->maximum;
                i->values[k] = g->value, i->finals[k] = g->final;
            }
        }
    }
    *out = (FMOD_STUDIO_EVENTINSTANCE *)i;
    return FM_OK;
}
static FMOD_RESULT desc_getlength(FMOD_STUDIO_EVENTDESCRIPTION *d, int *n) {
    EventRec *r = O(d)->rec;
    *n = r ? r->length_ms : 0;
    return FM_OK;
}
static FMOD_RESULT desc_getmindistance(FMOD_STUDIO_EVENTDESCRIPTION *d, float *v) {
    EventRec *r = O(d)->rec;
    *v = r ? r->min_dist : 0.0f;
    return FM_OK;
}
static FMOD_RESULT desc_getmaxdistance(FMOD_STUDIO_EVENTDESCRIPTION *d, float *v) {
    EventRec *r = O(d)->rec;
    *v = r ? r->max_dist : 0.0f;
    return FM_OK;
}
static FMOD_RESULT desc_getpath(FMOD_STUDIO_EVENTDESCRIPTION *d, char *buf, int size, int *retrieved) {
    const char *path = O(d)->name;
    int n = (int)strlen(path) + 1;
    if (buf && size > 0) {
        int k = n < size ? n : size;
        memcpy(buf, path, k - 1);
        buf[k - 1] = 0;
    }
    if (retrieved) *retrieved = n;
    return FM_OK;
}
static FMOD_RESULT desc_getuserproperty(FMOD_STUDIO_EVENTDESCRIPTION *d, const char *name, FMOD_STUDIO_USER_PROPERTY *p) {
    EventRec *r = O(d)->rec;
    if (r) {
        for (int i = 0; i < r->nprops; i++) {
            if (!strcmp(r->props[i].name, name)) {
                memset(p, 0, sizeof *p);
                p->name = r->props[i].name;
                p->type = r->props[i].type;
                if (p->type == UP_FLOAT) p->floatvalue = r->props[i].f;
                else p->stringvalue = r->props[i].s;
                return FM_OK;
            }
        }
    }
    return FM_ERR_EVENT_NOTFOUND;
}
static FMOD_RESULT desc_issnapshot(FMOD_STUDIO_EVENTDESCRIPTION *d, FMOD_BOOL *v) {
    EventRec *r = O(d)->rec;
    if (r) *v = r->snapshot;
    else *v = !strncmp(O(d)->name, "snapshot:/", 10);
    return FM_OK;
}
static FMOD_RESULT desc_loadsampledata(FMOD_STUDIO_EVENTDESCRIPTION *d) { (void)d; return FM_OK; }

/* ------------------------------------------------------------------ */
/* Instance                                                            */
/* ------------------------------------------------------------------ */

static FMOD_BOOL ei_isvalid(FMOD_STUDIO_EVENTINSTANCE *i) { return i != NULL; }
static FMOD_RESULT ei_release(FMOD_STUDIO_EVENTINSTANCE *i) {
    Obj *o = O(i);
    voices_kill_instance(o, 1);
    voices_reap(); /* join producer threads now, not at next Update */
    fire(o, FM_EVENT_CALLBACK_DESTROYED, NULL);
    {
        Obj **link = &INSTANCES;
        while (*link && *link != o) link = &(*link)->sys_next;
        if (*link) *link = o->sys_next;
    }
    free(o->values);
    free(o->finals);
    free(o->events);
    free(o);
    return FM_OK;
}
static FMOD_RESULT ei_getuserdata(FMOD_STUDIO_EVENTINSTANCE *i, void **u) { *u = O(i)->user; return FM_OK; }
static FMOD_RESULT ei_setuserdata(FMOD_STUDIO_EVENTINSTANCE *i, void *u) { O(i)->user = u; return FM_OK; }
static FMOD_RESULT ei_gettimelineposition(FMOD_STUDIO_EVENTINSTANCE *i, int *p) {
    *p = (int)(O(i)->pos * 1000.0 / 48000.0);
    return FM_OK;
}
static FMOD_RESULT ei_settimelineposition(FMOD_STUDIO_EVENTINSTANCE *i, int p) {
    Obj *o = O(i);
    double newpos = (double)p * 48.0;
    double delta = newpos - o->pos;
    o->pos = newpos;
    /* Resync the callback cursor in both directions. */
    o->next_ev = 0;
    while (o->next_ev < o->nevents && o->events[o->next_ev].pos < o->pos) o->next_ev++;
    /* Shift voice windows by the seek delta in mix-frame space. */
    pthread_mutex_lock(&VOICE_LOCK);
    for (Voice *v = (Voice *)o->voices; v; v = v->inext) {
        v->mix0 -= (long)delta;
        if (delta < 0) {
            /* Backward seek: the ring holds stale audio ahead of the
             * new position. Restart it from the clip sample at the
             * seek point (producer reopens + skips; pass 6). */
            long nsrc = (long)newpos - v->start_pos;
            long skip = nsrc < 0 ? 0 : nsrc > v->len ? v->len : nsrc;
            pthread_mutex_lock(&v->lock);
            v->src_base = skip;
            v->resync_skip = skip;
            v->resync_pending = 1;
            v->resync_gen++;
            v->ring_write = 0;
            v->ring_read = 0;
            v->eof = 0;
            pthread_cond_broadcast(&v->cond);
            pthread_mutex_unlock(&v->lock);
        }
    }
    pthread_mutex_unlock(&VOICE_LOCK);
    return FM_OK;
}
static FMOD_RESULT ei_set3dattributes(FMOD_STUDIO_EVENTINSTANCE *i, FMOD_3D_ATTRIBUTES *a) {
    if (a) {
        Obj *o = O(i);
        o->pos3d[0] = a->position.x, o->pos3d[1] = a->position.y, o->pos3d[2] = a->position.z;
    }
    return FM_OK;
}
static FMOD_RESULT ei_setcallback(FMOD_STUDIO_EVENTINSTANCE *i, FMOD_STUDIO_EVENT_CALLBACK cb, FMOD_STUDIO_EVENT_CALLBACK_TYPE m) {
    O(i)->cb = cb, O(i)->mask = m;
    return FM_OK;
}

static FMOD_RESULT param_set(Obj *inst, int idx, float v, int ignore_seek) {
    Param *p = &inst->rec->params[idx];
    if (is_automatic(p)) return FM_ERR_INVALID_PARAM; /* oracle: set Distance -> 31 */
    if (v < p->minimum) v = p->minimum;
    if (v > p->maximum) v = p->maximum;
    if (is_global(p)) {
        GlobalParam *g = global_find(p->id.data1, p->id.data2, 1);
        if (!g->init)
            g->init = 1, g->value = g->final = p->defaultvalue, g->seek_up = p->seek_up,
            g->seek_down = p->seek_down, g->minimum = p->minimum, g->maximum = p->maximum;
        if (g->value == v && (ignore_seek || g->final == v)) {
            inst->values[idx] = g->value, inst->finals[idx] = g->final;
            return FM_OK; /* unchanged-value early-out */
        }
        g->value = v;
        if (ignore_seek) g->final = v;
        inst->values[idx] = v, inst->finals[idx] = g->final;
        return FM_OK;
    }
    if (inst->values[idx] == v && (ignore_seek || inst->finals[idx] == v)) return FM_OK;
    inst->values[idx] = v;
    if (ignore_seek) inst->finals[idx] = v;
    return FM_OK;
}

static void param_get(Obj *inst, int idx, float *v, float *fv) {
    Param *p = &inst->rec->params[idx];
    if (is_global(p)) {
        GlobalParam *g = global_find(p->id.data1, p->id.data2, 0);
        if (g) {
            if (v) *v = g->value;
            if (fv) *fv = g->final;
            return;
        }
    }
    if (v) *v = inst->values[idx];
    if (fv) *fv = inst->finals[idx];
}

static FMOD_RESULT ei_setparameterbyname(FMOD_STUDIO_EVENTINSTANCE *i, const char *n, float v, FMOD_BOOL s) {
    Obj *o = O(i);
    if (!o->values) return FM_ERR_EVENT_NOTFOUND;
    int idx = param_index_by_name(o->rec, n);
    if (idx < 0) return FM_ERR_EVENT_NOTFOUND;
    return param_set(o, idx, v, s != 0);
}
static FMOD_RESULT ei_getparameterbyname(FMOD_STUDIO_EVENTINSTANCE *i, const char *n, float *v, float *fv) {
    Obj *o = O(i);
    if (!o->values) return FM_ERR_EVENT_NOTFOUND;
    int idx = param_index_by_name(o->rec, n);
    if (idx < 0) return FM_ERR_EVENT_NOTFOUND;
    param_get(o, idx, v, fv);
    return FM_OK;
}
static FMOD_RESULT ei_setparameterbyid(FMOD_STUDIO_EVENTINSTANCE *i, FMOD_STUDIO_PARAMETER_ID id, float v, FMOD_BOOL s) {
    Obj *o = O(i);
    if (!o->values) return FM_ERR_EVENT_NOTFOUND;
    int idx = param_index_by_id(o->rec, id);
    if (idx < 0) return FM_ERR_EVENT_NOTFOUND;
    return param_set(o, idx, v, s != 0);
}
static FMOD_RESULT ei_getparameterbyid(FMOD_STUDIO_EVENTINSTANCE *i, FMOD_STUDIO_PARAMETER_ID id, float *v, float *fv) {
    Obj *o = O(i);
    if (!o->values) return FM_ERR_EVENT_NOTFOUND;
    int idx = param_index_by_id(o->rec, id);
    if (idx < 0) return FM_ERR_EVENT_NOTFOUND;
    param_get(o, idx, v, fv);
    return FM_OK;
}
static FMOD_RESULT ei_setpaused(FMOD_STUDIO_EVENTINSTANCE *i, FMOD_BOOL p) {
    Obj *o = O(i);
    if (o->paused == (int)p) return FM_OK;
    o->paused = p;
    return FM_OK;
}
static FMOD_RESULT ei_setvolume(FMOD_STUDIO_EVENTINSTANCE *i, float v) {
    Obj *o = O(i);
    if (o->volume == v) return FM_OK;
    o->volume = v;
    return FM_OK;
}
static FMOD_RESULT ei_start(FMOD_STUDIO_EVENTINSTANCE *i) {
    Obj *o = O(i);
    build_events(o);
    o->pos = 0;
    o->playing = 1;
    out_ensure();
    voices_start(o);
    fire(o, FM_EVENT_CALLBACK_STARTING, NULL);
    fire(o, FM_EVENT_CALLBACK_STARTED, NULL);
    o->started = 1;
    return FM_OK;
}
static FMOD_RESULT ei_stop(FMOD_STUDIO_EVENTINSTANCE *i, FMOD_STUDIO_STOP_MODE m) {
    (void)m;
    Obj *o = O(i);
    voices_kill_instance(o, 0);
    if (o->playing) o->playing = 0;
    if (o->started) fire(o, FM_EVENT_CALLBACK_STOPPED, NULL);
    return FM_OK;
}

static FMOD_RESULT bus_setpaused(FMOD_STUDIO_BUS *b, FMOD_BOOL p) {
    Obj *o = O(b);
    if (o->paused == (int)p) return FM_OK;
    o->paused = p;
    return FM_OK;
}
static FMOD_RESULT bus_setvolume(FMOD_STUDIO_BUS *b, float v) {
    Obj *o = O(b);
    if (o->volume == v) return FM_OK;
    o->volume = v;
    return FM_OK;
}

const FmodApi FMOD_NATIVE_SKELETON = {
    .Thread_SetAttributes = thread_setattributes,
    .System_GetMasterChannelGroup = sys_getmastercg,
    .System_GetVersion = sys_getversion,
    .System_Set3DSettings = sys_set3d,
    .System_SetDSPBufferSize = sys_setdspbuffer,
    .System_SetOutput = sys_setoutput,
    .System_SetSoftwareChannels = sys_setsoftwarechannels,
    .ChannelGroup_SetVolume = cg_setvolume,
    .Studio_System_Create = studio_create,
    .Studio_System_Initialize = studio_initialize,
    .Studio_System_Release = studio_release,
    .Studio_System_Update = studio_update,
    .Studio_System_IsValid = studio_isvalid,
    .Studio_System_GetCoreSystem = studio_getcore,
    .Studio_System_GetBus = studio_getbus,
    .Studio_System_GetEvent = studio_getevent,
    .Studio_System_LoadBankFile = studio_loadbank,
    .Studio_System_SetCallback = studio_setcallback,
    .Studio_System_SetListenerAttributes = studio_setlistener,
    .Studio_Bank_GetEventCount = bank_geteventcount,
    .Studio_Bank_GetEventList = bank_geteventlist,
    .Studio_EventDescription_CreateInstance = desc_createinstance,
    .Studio_EventDescription_GetLength = desc_getlength,
    .Studio_EventDescription_GetMinimumDistance = desc_getmindistance,
    .Studio_EventDescription_GetMaximumDistance = desc_getmaxdistance,
    .Studio_EventDescription_GetPath = desc_getpath,
    .Studio_EventDescription_GetUserProperty = desc_getuserproperty,
    .Studio_EventDescription_IsSnapshot = desc_issnapshot,
    .Studio_EventDescription_LoadSampleData = desc_loadsampledata,
    .Studio_EventDescription_GetParameterDescriptionCount = desc_getparamcount,
    .Studio_EventDescription_GetParameterDescriptionByIndex = desc_getparambyindex,
    .Studio_EventDescription_GetParameterDescriptionByName = desc_getparambyname,
    .Studio_EventDescription_GetParameterDescriptionByID = desc_getparambyid,
    .Studio_EventInstance_IsValid = ei_isvalid,
    .Studio_EventInstance_Release = ei_release,
    .Studio_EventInstance_GetUserData = ei_getuserdata,
    .Studio_EventInstance_SetUserData = ei_setuserdata,
    .Studio_EventInstance_GetTimelinePosition = ei_gettimelineposition,
    .Studio_EventInstance_SetTimelinePosition = ei_settimelineposition,
    .Studio_EventInstance_Set3DAttributes = ei_set3dattributes,
    .Studio_EventInstance_SetCallback = ei_setcallback,
    .Studio_EventInstance_GetParameterByName = ei_getparameterbyname,
    .Studio_EventInstance_SetParameterByID = ei_setparameterbyid,
    .Studio_EventInstance_GetParameterByID = ei_getparameterbyid,
    .Studio_EventInstance_SetParameterByName = ei_setparameterbyname,
    .Studio_EventInstance_SetPaused = ei_setpaused,
    .Studio_EventInstance_SetVolume = ei_setvolume,
    .Studio_EventInstance_Start = ei_start,
    .Studio_EventInstance_Stop = ei_stop,
    .Studio_Bus_SetPaused = bus_setpaused,
    .Studio_Bus_SetVolume = bus_setvolume,
};
