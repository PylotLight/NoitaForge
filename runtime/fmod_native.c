/*
 * fmod_native.c - native FMOD Studio backend skeleton (poc/audio pass 4).
 *
 * A silent (no samples played yet), resolver-backed implementation of the
 * FmodApi table (runtime/fmod.h): event metadata, parameters, and the
 * playback-callback surface the stub lacks (timeline beats/markers,
 * started/stopped, timeline position advancing on Studio_System_Update).
 *
 * Event data comes from a resolver table: NOITAFORGE_NATIVE_TABLE names a
 * TSV file produced by poc/fmod-engine/gen_native_table.py (EVENT / PARAM
 * / SEG / MARKER / USERPROP lines, tab-separated, generated offline from
 * the banks). Without a table every event lookup succeeds with an empty
 * description (stub-compatible permissive mode); with one, unknown event
 * paths return FM_ERR_EVENT_NOTFOUND like stock FMOD.
 *
 * Parameter IDs are FMOD_STUDIO_PARAMETER_ID values synthesized from the
 * parameter GUID (chunks.guid_to_param_id, DLL 0x100b7c40); the table
 * carries them precomputed. SetParameterByName accepts the bare parameter
 * name, the full parameter:/path, or a leaf name. Values are clamped to
 * the PRMB range and stored per instance (stock FMOD shares global
 * parameters process-wide; that sharing is a pass-5 item). CTRL/CURV/MODB
 * automation is not evaluated yet, so GetParameter* finalvalue equals the
 * stored value.
 *
 * Setter discipline (docs/AUDIO-POC.md pass 2 section 4): bus, channel
 * group, instance and parameter setters are plain field stores with an
 * unchanged-value early-out; no callback or re-evaluation on a no-change
 * call. The game polls bus setters every frame (~550 calls/s).
 *
 * Selected with NOITAFORGE_AUDIO=native in runtime/fmod.c. The default
 * and fmod modes are unaffected.
 */
#include <os/lock.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "fmod.h"

enum { FMOD_VERSION_NATIVE = 0x00020105 };
enum { K_SYSTEM = 1, K_CORE, K_CHANNELGROUP, K_BANK, K_BUS, K_DESC, K_INSTANCE };
enum { UP_FLOAT = 2, UP_STRING = 3 };

typedef struct Param {
    char *name, *path;
    FMOD_STUDIO_PARAMETER_ID id;
    float minimum, maximum, defaultvalue;
    int type;
    unsigned int flags;
} Param;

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
} EventRec;

typedef struct TlEv {
    double pos; /* samples at 48 kHz */
    int is_beat, seq, bar, beat, upper, lower;
    float tempo;
    const char *name; /* markers only (owned by the EventRec) */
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
    float *values;        /* instance: parameter values parallel to rec->params */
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

static void table_load(void) {
    if (TABLE_STATE) return;
    const char *path = getenv("NOITAFORGE_NATIVE_TABLE");
    if (!path || !*path) { TABLE_STATE = -1; return; }
    FILE *f = fopen(path, "r");
    if (!f) { TABLE_STATE = -1; return; }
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
    fclose(f);
    NRECS = n;
    TABLE_STATE = 1;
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
    if (ea->is_beat != eb->is_beat) return ea->is_beat - eb->is_beat; /* markers first */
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
    qsort(evs, n, sizeof *evs, tl_ev_cmp);
    inst->events = evs;
    inst->nevents = n;
}

/* Process-wide instance registry: desc_createinstance has no system
 * handle, so Update walks this list instead of a per-system chain. */
static Obj *INSTANCES;

static FMOD_RESULT studio_update(FMOD_STUDIO_SYSTEM *s) {
    (void)s;
    long long now = now_ns();
    double dt = (now - LAST_NS) / 1e9;
    LAST_NS = now;
    for (Obj *inst = INSTANCES; inst; inst = inst->sys_next) {
        if (!inst->playing || inst->paused) continue;
        inst->pos += dt * 48000.0;
        while (inst->next_ev < inst->nevents && inst->events[inst->next_ev].pos <= inst->pos) {
            TlEv *e = &inst->events[inst->next_ev++];
            if (e->is_beat) {
                BeatProps bp = {e->bar, e->beat, (int)(e->pos * 1000.0 / 48000.0), e->tempo, e->upper, e->lower};
                fire(inst, FM_EVENT_CALLBACK_TIMELINE_BEAT, &bp);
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
    EventRec *r = p ? rec_find(p) : NULL;
    if (!r && TABLE_STATE == 1) { *d = NULL; return FM_ERR_EVENT_NOTFOUND; }
    Obj *desc = named(K_DESC, p);
    desc->rec = r;
    *d = (FMOD_STUDIO_EVENTDESCRIPTION *)desc;
    return FM_OK;
}
static FMOD_RESULT studio_loadbank(FMOD_STUDIO_SYSTEM *s, const char *p, FMOD_STUDIO_LOAD_BANK_FLAGS f, FMOD_STUDIO_BANK **b) {
    (void)s, (void)f, *b = (FMOD_STUDIO_BANK *)named(K_BANK, p);
    return FM_OK;
}
static FMOD_RESULT studio_setcallback(FMOD_STUDIO_SYSTEM *s, FMOD_STUDIO_SYSTEM_CALLBACK cb, FMOD_STUDIO_SYSTEM_CALLBACK_TYPE m) {
    (void)s, (void)cb, (void)m;
    return FM_OK;
}
static FMOD_RESULT studio_setlistener(FMOD_STUDIO_SYSTEM *s, int i, const FMOD_3D_ATTRIBUTES *a, const FMOD_VECTOR *v) {
    (void)s, (void)i, (void)a, (void)v;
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
        for (int k = 0; k < i->rec->nparams; k++) i->values[k] = i->rec->params[k].defaultvalue;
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
    fire(o, FM_EVENT_CALLBACK_DESTROYED, NULL);
    {
        Obj **link = &INSTANCES;
        while (*link && *link != o) link = &(*link)->sys_next;
        if (*link) *link = o->sys_next;
    }
    free(o->values);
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
static FMOD_RESULT ei_set3dattributes(FMOD_STUDIO_EVENTINSTANCE *i, FMOD_3D_ATTRIBUTES *a) { (void)i, (void)a; return FM_OK; }
static FMOD_RESULT ei_setcallback(FMOD_STUDIO_EVENTINSTANCE *i, FMOD_STUDIO_EVENT_CALLBACK cb, FMOD_STUDIO_EVENT_CALLBACK_TYPE m) {
    O(i)->cb = cb, O(i)->mask = m;
    return FM_OK;
}

static FMOD_RESULT param_set(Obj *inst, int idx, float v) {
    Param *p = &inst->rec->params[idx];
    if (v < p->minimum) v = p->minimum;
    if (v > p->maximum) v = p->maximum;
    if (inst->values[idx] == v) return FM_OK; /* unchanged-value early-out */
    inst->values[idx] = v;
    return FM_OK;
}

static FMOD_RESULT ei_setparameterbyname(FMOD_STUDIO_EVENTINSTANCE *i, const char *n, float v, FMOD_BOOL s) {
    (void)s;
    Obj *o = O(i);
    if (!o->values) return FM_ERR_EVENT_NOTFOUND;
    int idx = param_index_by_name(o->rec, n);
    if (idx < 0) return FM_ERR_EVENT_NOTFOUND;
    return param_set(o, idx, v);
}
static FMOD_RESULT ei_getparameterbyname(FMOD_STUDIO_EVENTINSTANCE *i, const char *n, float *v, float *fv) {
    Obj *o = O(i);
    if (!o->values) return FM_ERR_EVENT_NOTFOUND;
    int idx = param_index_by_name(o->rec, n);
    if (idx < 0) return FM_ERR_EVENT_NOTFOUND;
    if (v) *v = o->values[idx];
    if (fv) *fv = o->values[idx];
    return FM_OK;
}
static FMOD_RESULT ei_setparameterbyid(FMOD_STUDIO_EVENTINSTANCE *i, FMOD_STUDIO_PARAMETER_ID id, float v, FMOD_BOOL s) {
    (void)s;
    Obj *o = O(i);
    if (!o->values) return FM_ERR_EVENT_NOTFOUND;
    int idx = param_index_by_id(o->rec, id);
    if (idx < 0) return FM_ERR_EVENT_NOTFOUND;
    return param_set(o, idx, v);
}
static FMOD_RESULT ei_getparameterbyid(FMOD_STUDIO_EVENTINSTANCE *i, FMOD_STUDIO_PARAMETER_ID id, float *v, float *fv) {
    Obj *o = O(i);
    if (!o->values) return FM_ERR_EVENT_NOTFOUND;
    int idx = param_index_by_id(o->rec, id);
    if (idx < 0) return FM_ERR_EVENT_NOTFOUND;
    if (v) *v = o->values[idx];
    if (fv) *fv = o->values[idx];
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
    fire(o, FM_EVENT_CALLBACK_STARTING, NULL);
    fire(o, FM_EVENT_CALLBACK_STARTED, NULL);
    o->started = 1;
    return FM_OK;
}
static FMOD_RESULT ei_stop(FMOD_STUDIO_EVENTINSTANCE *i, FMOD_STUDIO_STOP_MODE m) {
    (void)m;
    Obj *o = O(i);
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
