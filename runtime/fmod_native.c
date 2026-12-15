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
 * The default backend since pass 10 (runtime/fmod.c selects it when
 * NOITAFORGE_AUDIO is unset); NOITAFORGE_AUDIO=native forces it and
 * NOITAFORGE_AUDIO=fmod opts back into the real FMOD Engine.
 */
#include <dlfcn.h>
#include <math.h>
#include <os/lock.h>
#include <stdarg.h>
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
    int layer;     /* pass 11: 0 = timeline clip, >0 = sheet layer id */
    int sheet_loop; /* pass 11: retrigger on natural end while cond holds */
    unsigned char sheet_master[16]; /* nested event's own MBUS */
    float sp_min, sp_max; int sp_rolloff, has_sp; /* pass 50: sheet-master MBUS PAN */
    void *sheet_env; /* AhdsrDef, if the child has a volume envelope */
    float clip_gain_lin; /* pass 13: INST f80 dB, linear */
    long source_frame;    /* PCM offset within the selected WAIT */
    float base_rate;      /* static pitch in semitones, converted once */
    float busgain_lin;   /* pass 20: GBUS pair_a chain sum, linear */
    unsigned char iguid[16]; /* instrument GUID (pass 7 PROP owner key) */
    void *ctrls;             /* ClipCtrlDef list (pass 7, opaque here) */
    int nctrls;
    void *mdr1;              /* ClipModb1Def list (pass 8, opaque here) */
    int nmdr1;
    unsigned char (*chain)[16]; /* pass 17: GBUS-chain busctrl GUIDs (CLIPBUS) */
    int nchain, capchain;
    void *busctrls;          /* BusCtrlDef[] resolved from chain (pass 17) */
    int nbusctrls;
    unsigned char (*sheetgain)[16]; /* pass 37: sheet window curve ctrl GUIDs */
    int nsheetgain, capsheetgain;
    void *sheetgains;        /* BusCtrlDef[] resolved from sheetgain */
    int nsheetgains;
} Clip;

typedef struct NestedClip {
    long pos, len;
    char *target_path;
    unsigned char guid[16]; /* raw FMOD_GUID bytes of the nested event */
    struct Seg *segs;       /* nested timeline tempo segments (NSEG lines) */
    int nsegs, capsegs;
} NestedClip;

typedef struct Seg { int upper, lower; long pos; double tempo; } Seg;
typedef struct Marker { long pos; char *name; long aux; int priority; float lo, hi; } Marker;
typedef struct UserProp { char *name; int type; float f; char *s; } UserProp;

/* Pass 11 SPIB scatterer (SCATDEF): spawns a weighted-random child
 * clip (layer == -idx) every uniform[minint,maxint] seconds while
 * the parent position is inside [pos, pos+len); each expiry is
 * gated by prob percent (SPIB gate5e). maxconc (SPIB u_a) is
 * carried but unenforced (oracle timing contradicts a hard cap:
 * air_whoosh runs ~5 concurrent children at u_a=2). */
typedef struct {
    int idx;
    float minint, maxint, prob;
    int maxconc;
    long pos, len;
    unsigned char spib[16]; /* SPIB guid (key22 PROP owner) */
    void *k22_curv;         /* resolved key22 CURV (pass 11) */
    int k22_param;          /* resolved driver param index, -1 none */
} ScatterDef;

/* Pass 11 PMLB sheet-snapshot layer (SHEETSNP): active while ALL
 * present conds hold on the owner instance's finalvalues. */
typedef struct {
    int layer;
    ClipCond cond[2];
    char *snap_path;
    struct EventRec *snap_rec; /* resolved lazily by path */
} SheetSnapDef;

typedef struct EventRec {
    char *bank, *path;
    int length_ms, snapshot;
    long loop_begin, loop_len; /* pass 19: timeline loop region (0 = none) */
    float min_dist, max_dist;
    SheetSnapDef *sheet_snaps; /* pass 11 */
    int nsheet_snaps, capsheet_snaps;
    ScatterDef *scats; /* pass 11 */
    int nscats, capscats;
    int ntimeline;    /* pass 11: layer==0 clip count (post-parse) */
    int playlist_shot; /* coincident timeline MUITs, no loop or other layers */
    int nsheet_total; /* pass 11: layer clips + sheet_snaps */
    /* EVTB start gating (oracle-pinned, pass 10): max_instances (u50)
     * caps concurrent playing instances of this description;
     * steal_mode (u_b) picks fail-new (0), unlimited (1), steal oldest
     * (2) or steal quietest (3) at the cap; cooldown (f_c) is the
     * minimum DSP-clock seconds between successful Starts. A blocked
     * Start fires START_FAILED exclusively (stock semantics). */
    int max_instances;
    int steal_mode;
    float cooldown;
    int rolloff; /* pass 28: PAN 3D rolloff type (EVENT fld 11; 1=linear default) */
    float bus_gain_lin; /* pass 13: MBUS+GBUS pair_a chain, linear */
    double last_start_dsp; /* DSP_SEC of the last accepted Start */
    int has_last_start;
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
    float route_gain; /* named output route, before guest volume */
    unsigned char route_send[16]; /* SEFB, distinct from its return bus */
    /* Pass 7 modulator graph (resolved at table load, see mod_resolve). */
    unsigned char mbus_guid[16];  /* EVTB slot 4 */
    unsigned char (*pre_fx)[16];  /* MBUS a1, before the event fader */
    int npre_fx;
    float send_level, send_alpha;
    void *send_ctrl;             /* CtrlDef on the lowpass SEFB */
    unsigned char snab_guid[16];  /* EVTB slot 1 (snapshots) */
    void *ahdsr;                  /* AhdsrDef[] on the MBUS (key 0) */
    int nahdsr;
    void *snap_ahdsr;             /* AhdsrDef[] on the SNAB (key 3) */
    int nsnap_ahdsr;
    void *busctrls;               /* BusCtrlDef[] on the MBUS */
    int nbusctrls;
    void *sends;                  /* SnapSendDef[] (snapshot sends) */
    int nsends;
    void *lps;                    /* SnapLpDef[] (snapshot lowpass) */
    int nlps;
    void *fxs;                    /* SnapFxDef[] (pass 8 snapshot DSP) */
    int nfxs;
} EventRec;

/* ------------------------------------------------------------------ */
/* Modulator graph records (pass 7; docs/AUDIO-POC.md pass 7)          */
/* ------------------------------------------------------------------ */

typedef struct { float x, y; } MapKnotR;
typedef struct { unsigned char guid[16]; MapKnotR *knots; int nknots, cap; } MapRecR;
typedef struct { unsigned int id1, id2; float def; float seekup, seekdn; } ParamDefaultR;
static ParamDefaultR *PARAM_DEFAULTS;
static int NPARAM_DEFAULTS;
typedef struct { unsigned int w0; float y, tan; unsigned int w3; } CurvKnotR;
typedef struct { unsigned char guid[16]; CurvKnotR *knots; int nknots, cap; } CurvRecR;
typedef struct { unsigned char guid[16], target[16], curve[16]; unsigned int prop; } CtrlRecR;
typedef struct {
    unsigned char g1[16], g2[16];
    unsigned int ua, type, uc;
    float floats[11];
    int nfloats;
} ModbRecR;
typedef struct {
    unsigned char owner[16], map[16];
    unsigned int key, h1, h2;
    unsigned char (*ctrl)[16]; int nctrl, capctrl;
    unsigned char (*modb)[16]; int nmodb, capmodb;
} PropRecR;
typedef struct { unsigned char guid[16], target[16]; float f; unsigned int flag; } SefbRecR;
typedef struct { unsigned int key; unsigned char guid[16]; unsigned int u; float f; } SnapEntR;
typedef struct {
    unsigned char guid[16];
    unsigned int ua, ub, flag;
    float f;
    SnapEntR *ents; int nents, cap;
} SnabRecR;
typedef struct { unsigned char guid[16]; unsigned char param[16]; } CtroRecR;
typedef struct { unsigned char guid[16]; char *path; } StrGuidR;
typedef struct { unsigned char guid[16]; unsigned int type; char *bus_path; float vals[24]; int nvals; } BefbBusR;
/* Pass 19: static master-bus (bus:/) effect chain in bank order
 * (MCHAIN records). Stock applies it after every voice; native
 * previously skipped it entirely (static chains unimplemented). */
typedef struct { unsigned int type; float vals[24]; int nvals; } MasterFxR;
static MasterFxR *MASTERFX; static int NMASTERFX;
typedef struct { unsigned char gbus[16], nested[16]; } GbusNestR; /* GBUS own -> parent (pass 8) */

static MapRecR *MAPS; static int NMAPS;
static CurvRecR *CURVS; static int NCURVS;
static CtrlRecR *CTRLS; static int NCTRLS;
static ModbRecR *MODBS; static int NMODBS;
static PropRecR *PROPS; static int NPROPS;
static SefbRecR *SEFBS; static int NSEFBS;
static SnabRecR *SNABS; static int NSNABS;
static CtroRecR *CTROS; static int NCTROS;
static StrGuidR *STRGUIDS; static int NSTRGUIDS;
static BefbBusR *BEFBBUS; static int NBEFBBUS;
/* The game_sfx group sends its post-compressor sum to ambience+reverb.
 * Event lowpass sends enter the return separately. */
typedef struct {
    float threshold2, exponent, attack, release, makeup;
} CompSettings;
typedef struct { float power, envelope; } CompState;
static CompSettings SFX_COMP;
static CompState SFX_STATE;
static GbusNestR *GBUSNESTS; static int NGBUSNESTS;
static int MOD_RESOLVED;

/* AHDSR definition (MODB type 0 resolved through its PROP entry). */
typedef struct {
    float A, B, C, D;          /* segment endpoint values (post-MAP if uc) */
    float tA, tB, tC, tD;      /* attack/hold/decay/release times, seconds */
    float cv[3];               /* curve values (attack/decay/release) */
    unsigned int key, combine, mode;
    MapRecR *map;
    float scale;               /* mode-0 contribution scale (range*0.01) */
    int is_snap;               /* SNAP-owned (key 3) vs MBUS-owned (key 0) */
} AhdsrDef;

/* CTRL/CURV controller definition (resolved input source). */
typedef struct {
    unsigned int key, combine, mode;
    MapRecR *map;
    CurvRecR *curv;
    int param_idx;             /* >=0: parameter finalvalue input; -1: timeline samples */
    unsigned int gid1, gid2;   /* pass 38: CTRO param id when param_idx == -2 (global fallback) */
} CtrlDef;
typedef CtrlDef BusCtrlDef;
typedef CtrlDef ClipCtrlDef;

/* MODB type-1 (interpolation) definition on an instrument property.
 * Only key 1 (rate) is applied. Evaluation is stock's random-trigger
 * model (pass 9b, DLL slot 0 0x100119c0 + slot 6 0x10010aa0/0x10011460
 * + setter 0x100109b0): at trigger, the range is built from the file
 * float (uc=0: [-f/2, +f/2]; uc=1: [MAPfwd(-f), MAPfwd(0)]), the
 * fraction is a uniform draw in [0,1), and the output interpolates
 * the range (linear, or geometric when the property key is 6 - the
 * ctor's mode gate; no key-6 clip modulator is applied today). */
typedef struct {
    float value;
    unsigned int key, combine, mode, uc;
    MapRecR *map;
} ClipModb1Def;

/* Snapshot sends resolved per snapshot event. */
typedef struct { char *bus_path; float gain; SefbRecR *send; } SnapSendDef;
typedef struct { char *bus_path; float cutoff; } SnapLpDef;
/* Snapshot DSP effect (pass 8): BEFB base params (PMEF) overlaid with the
 * snapshot's u>=1000 parameter entries (index = u-1000). */
typedef struct {
    unsigned char guid[16];
    unsigned int type;
    char *bus_path;
    float params[24];
    int nparams;
} SnapFxDef;

/* MAP evaluation (DLL 0x100b73c0 forward by y, 0x100b7460 inverse by x,
 * 0x100b7380 range). Knots are {x,y} pairs; outside range clamps. */
static float map_fwd(MapRecR *m, float y) {
    if (!m || !m->nknots) return 0.0f;
    if (y < m->knots[0].y) return m->knots[0].x;
    for (int i = 0; i + 1 < m->nknots; i++) {
        float y0 = m->knots[i].y, y1 = m->knots[i + 1].y;
        if (y >= y0 && y < y1) {
            float d = y1 - y0;
            if (d == 0) return m->knots[i + 1].x;
            float f = (y - y0) / d;
            return m->knots[i].x + f * (m->knots[i + 1].x - m->knots[i].x);
        }
    }
    return m->knots[m->nknots - 1].x;
}
static float map_inv(MapRecR *m, float x) {
    if (!m || !m->nknots) return -3.4028234663852886e+38f;
    if (x < m->knots[0].x) return m->knots[0].y;
    for (int i = 0; i + 1 < m->nknots; i++) {
        float x0 = m->knots[i].x, x1 = m->knots[i + 1].x;
        if (x >= x0 && x < x1) {
            float d = x1 - x0;
            if (d == 0) return m->knots[i + 1].y;
            float f = (x - x0) / d;
            return m->knots[i].y + f * (m->knots[i + 1].y - m->knots[i].y);
        }
    }
    return m->knots[m->nknots - 1].y;
}
static float map_range(MapRecR *m) {
    if (!m || !m->nknots) return 0.0f;
    return fabsf(m->knots[m->nknots - 1].x - m->knots[0].x);
}
static float db2lin(float db) { return powf(10.0f, db / 20.0f); }

/* Exponential curve shaping (DLL 0x100b6530 setter + 0x100b66e0 eval):
 * a = 6.95219755*v for |v| >= 0.00578 else 0; shaped(f) =
 * (exp(a*f)-1)/(exp(a)-1), identity when a == 0. */
static float curve_shape(float f, float v) {
    float a = fabsf(v) >= 0.00578f ? 6.952197551727295f * v : 0.0f;
    if (a == 0.0f) return f;
    return (expf(a * f) - 1.0f) / (expf(a) - 1.0f);
}

/* CURV evaluation (DLL 0x100b61b0 float-x / 0x100b6360 int-x):
 * segment shaping by the segment-start knot's type word (w3):
 * 0 = exponential via its tangent, 1 = sine/smoothstep blend (the
 * DLL's sin branch approximated by the cubic smoothstep blend it
 * uses for negative tangents; only 5 bank knots carry w3==1),
 * 2 = cosine variant (no bank knots; linear fallback),
 * 3 = step (hold). Outside the knot range clamps to the end values. */
static float curv_shape(float f, CurvKnotR *k) {
    if (k->w3 == 3) return 0.0f;
    if (k->w3 == 1) {
        float sm = f * f * (3.0f - 2.0f * f);
        float s = f + k->tan * (f - sm);
        return s < 0 ? 0 : s > 1 ? 1 : s;
    }
    if (k->w3 == 2) return f;
    return curve_shape(f, k->tan);
}
static float curv_eval_f(CurvRecR *c, float x) {
    if (!c || !c->nknots) return 0.0f;
    float x0;
    memcpy(&x0, &c->knots[0].w0, 4);
    if (x < x0) return c->knots[0].y;
    int i = 0;
    for (int k = 0; k < c->nknots; k++) {
        float xk;
        memcpy(&xk, &c->knots[k].w0, 4);
        if (xk <= x) i = k;
        else break;
    }
    if (i + 1 >= c->nknots || c->knots[i].w3 == 3) return c->knots[i].y;
    float xa, xb;
    memcpy(&xa, &c->knots[i].w0, 4);
    memcpy(&xb, &c->knots[i + 1].w0, 4);
    float f = xb != xa ? (x - xa) / (xb - xa) : 0.0f;
    float s = curv_shape(f, &c->knots[i]);
    return c->knots[i].y + (c->knots[i + 1].y - c->knots[i].y) * s;
}
static float curv_eval_t(CurvRecR *c, long pos) {
    if (!c || !c->nknots) return 0.0f;
    if (pos < 0) pos = 0;
    if ((unsigned long)pos < c->knots[0].w0) return c->knots[0].y;
    int i = 0;
    for (int k = 0; k < c->nknots; k++) {
        if (c->knots[k].w0 <= (unsigned int)pos) i = k;
        else break;
    }
    if (i + 1 >= c->nknots || c->knots[i].w3 == 3) return c->knots[i].y;
    double xa = c->knots[i].w0, xb = c->knots[i + 1].w0;
    float f = xb != xa ? (float)((pos - xa) / (xb - xa)) : 0.0f;
    float s = curv_shape(f, &c->knots[i]);
    return c->knots[i].y + (c->knots[i + 1].y - c->knots[i].y) * s;
}

typedef struct TlEv {
    double pos; /* samples at 48 kHz */
    int is_beat, seq, bar, beat, upper, lower; /* is_beat: 0 marker, 1 beat, 2 nested beat */
    float tempo;
    const char *name;               /* markers only (owned by the EventRec) */
    unsigned char guid[16];         /* nested beats: target event GUID */
    double aux_pos;                 /* nested beats: position in the nested timeline (samples) */
} TlEv;

/* Per-instance AHDSR state (DLL 0x10010c60/0x1000fca0 field layout):
 * phase 0 = attack/hold/decay/sustain cascade, 3 = release, 4 = done. */
typedef struct {
    AhdsrDef *def;
    int phase;
    int seg_state;
    double seg_start;
    double rel_start;
    float rel_from;
    float cur;
} AhdsrState;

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
    float auto_final[8];  /* pass 41: seek-smoothed automatic-param finals by AUTO_IDS slot */
    int auto_init;
    void *voices;         /* instance: Voice list head (opaque, see below) */
    TlEv *events;         /* instance: precomputed beat/marker sequence */
    int nevents, next_ev;
    double pos;           /* instance: timeline position in samples */
    long playlist_end;    /* selected one-shot can outlast GetLength */
    int playing, started;
    int voiced_ever;       /* pass 30: any voice spawned this Start */
    int created_pending;  /* CREATED not yet delivered (fires at the first
                             Update after a callback is set; pass 8) */
    /* pass 7 modulator runtime state */
    double mod_clock;         /* seconds since Start (trigger base) */
    AhdsrState *ahdsr_states; /* MBUS AHDSRs, parallel to rec->ahdsr */
    AhdsrState *sheet_envs;   /* child master envelopes by clip */
    AhdsrState *snap_states;  /* SNAP AHDSRs, parallel to rec->snap_ahdsr */
    float ahdsr_gain;         /* cached product, updated in Update */
    float busctrl_gain;       /* cached bus-controller gain */
    float send_gain;          /* pre-fader lowpass send */
    float snap_env;           /* cached snapshot envelope factor */
    float *clip_gains;        /* per-clip parameter-curve gains */
    float *clip_pitch;        /* per-clip pitch factors (pass 8, key 4) */
    float *clip_rate;         /* per-clip rate factors (pass 8, key 1) */
    float *modb1_out;         /* per-instance drawn MODB type-1 outputs,
                                 flattened over clips (pass 9b) */
    unsigned char *sheet_on;  /* pass 11: per-clip sheet-active flags */
    void *sheet_snap_st;      /* pass 11: SheetSnapState[] parallel to
                                 rec->sheet_snaps */
    void *scat_st;            /* pass 11: ScatterState[] parallel to rec->scats */
    int releasing;            /* stop-with-fadeout in progress */
    int released;             /* pass 17: Release called; destroy deferred
                                 until voices end naturally (stock semantics) */
    long start_seq;           /* Start order stamp (steal-oldest victim) */
    int sf_fired;             /* START_FAILED fired for the current Start */
    struct Obj *sys_next; /* instance registry link */
    char name[];
} Obj;

/* Pass 11 per-instance sheet-snapshot state. The hidden Obj carries
 * only the snapshot envelope (snap_env) the send registry reads. */
typedef struct {
    int active;
    Obj *hidden;
    AhdsrState *states; /* parallel to hidden->rec->snap_ahdsr */
} SheetSnapState;

typedef struct { double next_spawn; } ScatterState;

static os_unfair_lock LOCK = OS_UNFAIR_LOCK_INIT;
static Obj *NAMED[256];
static EventRec *RECS;
static int NRECS;
static int TABLE_STATE; /* 0 unloaded, 1 loaded (strict), -1 permissive (no env) */
static long long LAST_NS;
static double DSP_SEC;      /* accumulated Update dt; the Start-cooldown clock */
static long START_SEQ;      /* monotonic Start stamp for steal-oldest */

static long long now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (long long)ts.tv_sec * 1000000000LL + ts.tv_nsec;
}

static Obj *obj_new(int kind, const char *name) {
    Obj *o = calloc(1, sizeof *o + strlen(name) + 1);
    o->kind = kind;
    o->volume = 1.0f; /* stock FMOD default for instances, buses, channel groups */
    o->ahdsr_gain = o->busctrl_gain = o->snap_env = 1.0f;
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

static float snap_send_gain(const EventRec *r);

/* game_sfx and ambient reach the master through the ambience+reverb
 * return. The guest holds it at zero through loading, then fades it in.
 * Publish the fader to the render thread without a second bus lookup. */
static _Atomic float WORLD_RETURN_VOLUME = 1.0f;
static _Atomic int LOWPASS_RETURN_PAUSED;

/* Event -> named bus gain: the volume of the bus the event routes to
 * (EVTB slot-3 IBSB chain, pass 6), 0 when that bus is paused, 1 when
 * the event has no named bus or the game has not fetched it yet. */
static float bus_gain_for(EventRec *r) {
    if (!r || !r->bus_path) return 1.0f;
    Obj *b = (Obj *)r->bus_obj;
    float g;
    if (!b) {
        b = bus_find(r->bus_path);
        if (b) r->bus_obj = b;
    }
    g = b ? (b->paused ? 0.0f : b->volume) : 1.0f;
    if ((!strcmp(r->bus_path, "bus:/game_sfx") && !SFX_COMP.threshold2) ||
        !strcmp(r->bus_path, "bus:/ambient"))
        g *= WORLD_RETURN_VOLUME;
    /* Pass 7: active snapshot sends to this bus (dB gains x envelope). */
    return g * r->route_gain * snap_send_gain(r);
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

static void parse_guid_hex(const char *hex, unsigned char out[16]) {
    memset(out, 0, 16);
    if (!hex) return;
    for (int i = 0; i < 16 && hex[2 * i] && hex[2 * i + 1]; i++) {
        char byte[3] = {hex[2 * i], hex[2 * i + 1], 0};
        out[i] = (unsigned char)strtoul(byte, NULL, 16);
    }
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

/* Pass 30: registry of automatic (type-1) parameter IDs seen in any
 * event's PARAM records. Sheet/candidate conditions may reference the
 * shared Distance parameter (be527d13...) that is not declared on the
 * host event; stock evaluates those against the live listener
 * distance, native previously passed them unconditionally. */
static float LISTENER_POS[3]; /* tentative; defined with storage below passes */
static unsigned int AUTO_IDS[64][2];
static int N_AUTO_IDS;
static void auto_param_note(unsigned int id1, unsigned int id2) {
    for (int i = 0; i < N_AUTO_IDS; i++)
        if (AUTO_IDS[i][0] == id1 && AUTO_IDS[i][1] == id2) return;
    if (N_AUTO_IDS < 64) AUTO_IDS[N_AUTO_IDS][0] = id1, AUTO_IDS[N_AUTO_IDS][1] = id2, N_AUTO_IDS++;
}
static int auto_param_known(unsigned int id1, unsigned int id2) {
    for (int i = 0; i < N_AUTO_IDS; i++)
        if (AUTO_IDS[i][0] == id1 && AUTO_IDS[i][1] == id2) return 1;
    return 0;
}

static int auto_param_slot(unsigned int id1, unsigned int id2) {
    for (int i = 0; i < N_AUTO_IDS; i++)
        if (AUTO_IDS[i][0] == id1 && AUTO_IDS[i][1] == id2) return i;
    return -1;
}

/* Pass 41: seek-smoothed automatic-param final for an instance.
 * Stock automatic params (Distance) seek from their bank default
 * toward the listener distance per update (seekup/seekdn from the
 * param record), so cond/busctrl evaluation at spawn sees the
 * smoothed value, not the instant distance. Falls back to instant
 * distance when no slot/default is available. */
static float auto_param_instant(Obj *inst) {
    double dx = inst->pos3d[0] - LISTENER_POS[0], dy = inst->pos3d[1] - LISTENER_POS[1], dz = inst->pos3d[2] - LISTENER_POS[2];
    return (float)sqrt(dx * dx + dy * dy + dz * dz);
}
static void auto_params_init(Obj *inst) {
    if (inst->auto_init) return;
    inst->auto_init = 1;
    int n = N_AUTO_IDS < 8 ? N_AUTO_IDS : 8;
    for (int i = 0; i < n; i++) {
        float d = 0.0f;
        for (int k = 0; k < NPARAM_DEFAULTS; k++)
            if (PARAM_DEFAULTS[k].id1 == AUTO_IDS[i][0] && PARAM_DEFAULTS[k].id2 == AUTO_IDS[i][1]) { d = PARAM_DEFAULTS[k].def; break; }
        inst->auto_final[i] = d;
    }
}
static float auto_param_final(Obj *inst, unsigned int id1, unsigned int id2) {
    if (!inst) return 0.0f;
    int slot = auto_param_slot(id1, id2);
    if (slot < 0 || slot >= 8) return auto_param_instant(inst);
    auto_params_init(inst);
    return inst->auto_final[slot];
}
static void auto_params_step(Obj *inst, double dt) {
    auto_params_init(inst);
    float target = auto_param_instant(inst);
    int n = N_AUTO_IDS < 8 ? N_AUTO_IDS : 8;
    for (int i = 0; i < n; i++) {
        float up = 0.0f, dn = 0.0f;
        for (int k = 0; k < NPARAM_DEFAULTS; k++)
            if (PARAM_DEFAULTS[k].id1 == AUTO_IDS[i][0] && PARAM_DEFAULTS[k].id2 == AUTO_IDS[i][1]) {
                up = PARAM_DEFAULTS[k].seekup; dn = PARAM_DEFAULTS[k].seekdn; break;
            }
        float cur = inst->auto_final[i];
        float nc = cur;
        if (target > cur) nc = (up > 0.0f && cur + up * (float)dt < target) ? cur + up * (float)dt : target;
        else if (target < cur) nc = (dn > 0.0f && cur - dn * (float)dt > target) ? cur - dn * (float)dt : target;
        inst->auto_final[i] = nc;
    }
}
static void table_parse_stream(FILE *f) {
    int cap = 0, n = 0;
    EventRec *last_rec = NULL; /* pass 17: CLIPBUS attaches to last CLIP */
    char *line = NULL;
    size_t capline = 0;
    ssize_t len;
    while ((len = getline(&line, &capline, f)) >= 0) {
        while (len > 0 && (line[len - 1] == '\n' || line[len - 1] == '\r')) line[--len] = 0;
        if (!len || line[0] == '#') continue;
        char *fld[96];
        int nf = split_tabs(line, fld, 96);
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
            /* Pass 10 trailing fields; absent in pre-pass-10 tables. */
            r->max_instances = 2147483647;
            r->steal_mode = 2;
            r->cooldown = 0.0f;
            r->bus_gain_lin = 1.0f;
            if (nf >= 10) {
                r->max_instances = (int)strtol(fld[7], NULL, 0);
                r->steal_mode = atoi(fld[8]);
                r->cooldown = strtof(fld[9], NULL);
                if (r->max_instances <= 0) r->max_instances = 2147483647;
            }
            if (nf >= 11) r->bus_gain_lin = db2lin(strtof(fld[10], NULL));
            r->rolloff = nf >= 12 ? atoi(fld[11]) : 1; /* pass 28 */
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
            if (p->type == 1) auto_param_note(p->id.data1, p->id.data2); /* pass 30 registry */
            { /* pass 38: first-wins global default registry (by param id) */
                int seen_def = 0;
                for (int di = 0; di < NPARAM_DEFAULTS; di++)
                    if (PARAM_DEFAULTS[di].id1 == p->id.data1 && PARAM_DEFAULTS[di].id2 == p->id.data2) seen_def = 1;
                if (!seen_def) {
                    PARAM_DEFAULTS = realloc(PARAM_DEFAULTS, (NPARAM_DEFAULTS + 1) * sizeof *PARAM_DEFAULTS);
                    PARAM_DEFAULTS[NPARAM_DEFAULTS].id1 = p->id.data1;
                    PARAM_DEFAULTS[NPARAM_DEFAULTS].id2 = p->id.data2;
                    PARAM_DEFAULTS[NPARAM_DEFAULTS].def = p->defaultvalue;
                    PARAM_DEFAULTS[NPARAM_DEFAULTS].seekup = nf >= 13 ? strtof(fld[11], NULL) : 0.0f;
                    PARAM_DEFAULTS[NPARAM_DEFAULTS].seekdn = nf >= 13 ? strtof(fld[12], NULL) : 0.0f;
                    NPARAM_DEFAULTS++;
                }
            }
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
            m->aux = nf >= 5 ? atol(fld[4]) : 0;
            m->priority = nf >= 8 ? atoi(fld[5]) : 0;
            m->lo = nf >= 8 ? strtof(fld[6], NULL) : 0;
            m->hi = nf >= 8 ? strtof(fld[7], NULL) : 0;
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
            /* Pass 11: sheet layer id + retrigger flag (absent = 0). */
            c->clip_gain_lin = 1.0f;
            c->busgain_lin = 1.0f; /* pass 20: GBUS pair sum resolved later */
            if (nf >= 13) c->layer = atoi(fld[12]);
            if (nf >= 14) c->sheet_loop = atoi(fld[13]);
            if (nf >= 15) c->clip_gain_lin = db2lin(strtof(fld[14], NULL));
            c->source_frame = nf >= 16 ? atol(fld[15]) : 0;
            c->base_rate = nf >= 17 ? exp2f(strtof(fld[16], NULL) / 12.0f) : 1.0f;
            if (nf >= 12) parse_guid_hex(fld[11], c->iguid);
            last_rec = r;
            for (int k = 0; k < 2; k++) {
                const char *cs = fld[7 + k];
                if (cs[0] == '-' && !cs[1]) continue;
                unsigned int i1 = 0, i2 = 0;
                float lo = 0, hi = 0;
                if (sscanf(cs, "%x,%x,%f,%f", &i1, &i2, &lo, &hi) == 4)
                    c->cond[k].id1 = i1, c->cond[k].id2 = i2, c->cond[k].lo = lo, c->cond[k].hi = hi, c->cond[k].present = 1;
            }
        } else if (!strcmp(fld[0], "CLIPBUS") && nf >= 2 && last_rec && last_rec->nclips > 0) {
            /* Pass 17: per-clip GBUS-chain busctrl GUIDs, attached to
             * the immediately preceding CLIP. */
            Clip *c = &last_rec->clips[last_rec->nclips - 1];
            char *p = fld[1];
            while (p && *p) {
                char *comma = strchr(p, ',');
                char tmp[33];
                size_t tl = comma ? (size_t)(comma - p) : strlen(p);
                if (tl > 32) tl = 32;
                memcpy(tmp, p, tl), tmp[tl] = 0;
                GROW(c->chain, c->nchain, c->capchain);
                parse_guid_hex(tmp, c->chain[c->nchain++]);
                p = comma ? comma + 1 : NULL;
            }
        } else if (!strcmp(fld[0], "CLIPPAIR") && nf >= 2 && last_rec && last_rec->nclips > 0) {
            /* Pass 20: per-clip GBUS pair_a chain sum (dB), attached
             * to the immediately preceding CLIP like CLIPBUS. */
            Clip *c = &last_rec->clips[last_rec->nclips - 1];
            c->busgain_lin = db2lin(strtof(fld[1], NULL));
        } else if (!strcmp(fld[0], "SHEETGAIN") && nf >= 2 && last_rec && last_rec->nclips > 0) {
            /* Pass 37: sheet-layer window curve ctrl GUID for preceding CLIP. */
            Clip *c = &last_rec->clips[last_rec->nclips - 1];
            GROW(c->sheetgain, c->nsheetgain, c->capsheetgain);
            parse_guid_hex(fld[1], c->sheetgain[c->nsheetgain++]);
        } else if (!strcmp(fld[0], "BUS") && nf >= 3) {
            EventRec *r = rec_find(fld[1]);
            if (!r) continue;
            free(r->bus_path);
            r->bus_path = xstrdup(fld[2]);
            r->route_gain = nf >= 4 ? db2lin(strtof(fld[3], NULL)) : 1.0f;
            if (nf >= 5) parse_guid_hex(fld[4], r->route_send);
        } else if (!strcmp(fld[0], "SHEETMASTER") && nf >= 4) {
            EventRec *r = rec_find(fld[1]);
            int layer = atoi(fld[2]);
            if (!r || layer <= 0) continue;
            for (int i = 0; i < r->nclips; i++)
                if (r->clips[i].layer == layer) {
                    parse_guid_hex(fld[3], r->clips[i].sheet_master);
                    /* Pass 50: trailing sheet-master PAN (min max rolloff). */
                    if (nf >= 7) {
                        r->clips[i].sp_min = strtof(fld[4], NULL);
                        r->clips[i].sp_max = strtof(fld[5], NULL);
                        r->clips[i].sp_rolloff = atoi(fld[6]);
                        r->clips[i].has_sp = 1;
                    }
                }
        } else if (!strcmp(fld[0], "SHEETSNP") && nf >= 6) {
            /* Pass 11: SHEETSNP eventpath layer cond1 cond2 snappath */
            EventRec *r = rec_find(fld[1]);
            if (!r) continue;
            GROW(r->sheet_snaps, r->nsheet_snaps, r->capsheet_snaps);
            SheetSnapDef *sd = &r->sheet_snaps[r->nsheet_snaps++];
            memset(sd, 0, sizeof *sd);
            sd->layer = atoi(fld[2]);
            sd->snap_path = xstrdup(fld[5]);
            for (int k = 0; k < 2; k++) {
                const char *cs = fld[3 + k];
                if (cs[0] == '-' && !cs[1]) continue;
                unsigned int i1 = 0, i2 = 0;
                float lo = 0, hi = 0;
                if (sscanf(cs, "%x,%x,%f,%f", &i1, &i2, &lo, &hi) == 4)
                    sd->cond[k].id1 = i1, sd->cond[k].id2 = i2, sd->cond[k].lo = lo, sd->cond[k].hi = hi, sd->cond[k].present = 1;
            }
        } else if (!strcmp(fld[0], "SCATDEF") && nf >= 9) {
            /* Pass 11: SCATDEF eventpath idx minint maxint maxconc prob pos len */
            EventRec *r = rec_find(fld[1]);
            if (!r) continue;
            GROW(r->scats, r->nscats, r->capscats);
            ScatterDef *sd = &r->scats[r->nscats++];
            memset(sd, 0, sizeof *sd);
            sd->idx = atoi(fld[2]);
            sd->minint = strtof(fld[3], NULL);
            sd->maxint = strtof(fld[4], NULL);
            sd->maxconc = atoi(fld[5]);
            sd->prob = strtof(fld[6], NULL);
            sd->pos = atol(fld[7]);
            sd->len = atol(fld[8]);
            if (nf >= 10) parse_guid_hex(fld[9], sd->spib);
            sd->k22_param = -1;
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
        } else if (!strcmp(fld[0], "EVENTMBUS") && nf >= 5) {
            EventRec *r = rec_find(fld[1]);
            if (!r) continue;
            parse_guid_hex(fld[2], r->snab_guid);
            parse_guid_hex(fld[4], r->mbus_guid);
            if (nf > 5) {
                r->pre_fx = calloc((size_t)(nf - 5), sizeof *r->pre_fx);
                if (r->pre_fx)
                    for (int k = 5; k < nf; k++) parse_guid_hex(fld[k], r->pre_fx[r->npre_fx++]);
            }
        } else if (!strcmp(fld[0], "MODB") && nf >= 7) {
            static int capmodb = 0;
            if (NMODBS >= capmodb) { capmodb = capmodb ? capmodb * 2 : 256; MODBS = realloc(MODBS, capmodb * sizeof *MODBS); }
            ModbRecR *m = &MODBS[NMODBS++];
            memset(m, 0, sizeof *m);
            parse_guid_hex(fld[1], m->g1);
            parse_guid_hex(fld[2], m->g2);
            m->ua = (unsigned int)strtoul(fld[3], NULL, 0);
            m->type = (unsigned int)strtoul(fld[4], NULL, 0);
            m->uc = (unsigned int)strtoul(fld[5], NULL, 0);
            m->nfloats = 0;
            for (int k = 6; k < nf && m->nfloats < 11; k++)
                m->floats[m->nfloats++] = strtof(fld[k], NULL);
        } else if (!strcmp(fld[0], "PROP") && nf >= 8) {
            static int capprop = 0;
            if (NPROPS >= capprop) { capprop = capprop ? capprop * 2 : 256; PROPS = realloc(PROPS, capprop * sizeof *PROPS); }
            PropRecR *p = &PROPS[NPROPS++];
            memset(p, 0, sizeof *p);
            parse_guid_hex(fld[1], p->owner);
            p->key = (unsigned int)strtoul(fld[2], NULL, 0);
            p->h1 = (unsigned int)strtoul(fld[3], NULL, 0);
            p->h2 = (unsigned int)strtoul(fld[4], NULL, 0);
            parse_guid_hex(fld[5], p->map);
            {
                const char *lists[2] = {fld[6], fld[7]};
                unsigned char (*arrs[2])[16] = {p->ctrl, p->modb};
                int *counts[2] = {&p->nctrl, &p->nmodb};
                int *caps2[2] = {&p->capctrl, &p->capmodb};
                for (int li = 0; li < 2; li++) {
                    if (!strcmp(lists[li], "-") || !lists[li][0]) continue;
                    char *copy = xstrdup(lists[li]);
                    for (char *tok = strtok(copy, ","); tok; tok = strtok(NULL, ",")) {
                        if (*counts[li] >= *caps2[li]) {
                            *caps2[li] = *caps2[li] ? *caps2[li] * 2 : 4;
                            arrs[li] = realloc(arrs[li], *caps2[li] * sizeof *arrs[li]);
                        }
                        parse_guid_hex(tok, arrs[li][*counts[li]]);
                        (*counts[li])++;
                    }
                    free(copy);
                }
                p->ctrl = arrs[0];
                p->modb = arrs[1];
            }
        } else if (!strcmp(fld[0], "CTRL") && nf >= 5) {
            static int capctrl = 0;
            if (NCTRLS >= capctrl) { capctrl = capctrl ? capctrl * 2 : 256; CTRLS = realloc(CTRLS, capctrl * sizeof *CTRLS); }
            CtrlRecR *c = &CTRLS[NCTRLS++];
            memset(c, 0, sizeof *c);
            parse_guid_hex(fld[1], c->guid);
            parse_guid_hex(fld[2], c->target);
            parse_guid_hex(fld[3], c->curve);
            c->prop = (unsigned int)strtoul(fld[4], NULL, 0);
        } else if (!strcmp(fld[0], "CURV") && nf >= 2) {
            static int capcurv = 0;
            if (NCURVS >= capcurv) { capcurv = capcurv ? capcurv * 2 : 256; CURVS = realloc(CURVS, capcurv * sizeof *CURVS); }
            CurvRecR *c = &CURVS[NCURVS++];
            memset(c, 0, sizeof *c);
            parse_guid_hex(fld[1], c->guid);
            for (int k = 2; k + 3 < nf; k += 4) {
                CurvKnotR kn;
                kn.w0 = (unsigned int)strtoul(fld[k], NULL, 16);
                kn.y = strtof(fld[k + 1], NULL);
                kn.tan = strtof(fld[k + 2], NULL);
                kn.w3 = (unsigned int)strtoul(fld[k + 3], NULL, 0);
                GROW(c->knots, c->nknots, c->cap);
                c->knots[c->nknots++] = kn;
            }
        } else if (!strcmp(fld[0], "MAP") && nf >= 4) {
            static int capmap = 0;
            if (NMAPS >= capmap) { capmap = capmap ? capmap * 2 : 64; MAPS = realloc(MAPS, capmap * sizeof *MAPS); }
            MapRecR *m = &MAPS[NMAPS++];
            memset(m, 0, sizeof *m);
            parse_guid_hex(fld[1], m->guid);
            for (int k = 2; k + 1 < nf; k += 2) {
                MapKnotR kn;
                kn.x = strtof(fld[k], NULL);
                kn.y = strtof(fld[k + 1], NULL);
                GROW(m->knots, m->nknots, m->cap);
                m->knots[m->nknots++] = kn;
            }
        } else if (!strcmp(fld[0], "SEFB") && nf >= 5) {
            static int capsefb = 0;
            if (NSEFBS >= capsefb) { capsefb = capsefb ? capsefb * 2 : 128; SEFBS = realloc(SEFBS, capsefb * sizeof *SEFBS); }
            SefbRecR *s = &SEFBS[NSEFBS++];
            memset(s, 0, sizeof *s);
            parse_guid_hex(fld[1], s->guid);
            parse_guid_hex(fld[2], s->target);
            s->f = strtof(fld[3], NULL);
            s->flag = (unsigned int)strtoul(fld[4], NULL, 0);
        } else if (!strcmp(fld[0], "SNAB") && nf >= 6) {
            static int capsnab = 0;
            if (NSNABS >= capsnab) { capsnab = capsnab ? capsnab * 2 : 32; SNABS = realloc(SNABS, capsnab * sizeof *SNABS); }
            SnabRecR *s = &SNABS[NSNABS++];
            memset(s, 0, sizeof *s);
            parse_guid_hex(fld[1], s->guid);
            s->ua = (unsigned int)strtoul(fld[2], NULL, 0);
            s->flag = (unsigned int)strtoul(fld[3], NULL, 0);
            s->ub = (unsigned int)strtoul(fld[4], NULL, 0);
            s->f = strtof(fld[5], NULL);
            for (int k = 6; k + 3 < nf; k += 4) {
                SnapEntR e;
                memset(&e, 0, sizeof e);
                e.key = (unsigned int)strtoul(fld[k], NULL, 0);
                parse_guid_hex(fld[k + 1], e.guid);
                e.u = (unsigned int)strtoul(fld[k + 2], NULL, 0);
                e.f = strtof(fld[k + 3], NULL);
                GROW(s->ents, s->nents, s->cap);
                s->ents[s->nents++] = e;
            }
        } else if (!strcmp(fld[0], "CTRO") && nf >= 4) {
            static int capctro = 0;
            if (NCTROS >= capctro) { capctro = capctro ? capctro * 2 : 256; CTROS = realloc(CTROS, capctro * sizeof *CTROS); }
            CtroRecR *c = &CTROS[NCTROS++];
            memset(c, 0, sizeof *c);
            parse_guid_hex(fld[3], c->guid);   /* curve guid */
            parse_guid_hex(fld[2], c->param); /* parameter guid */
        } else if (!strcmp(fld[0], "STRGUID") && nf >= 3) {
            static int capstr = 0;
            if (NSTRGUIDS >= capstr) { capstr = capstr ? capstr * 2 : 32; STRGUIDS = realloc(STRGUIDS, capstr * sizeof *STRGUIDS); }
            StrGuidR *s = &STRGUIDS[NSTRGUIDS++];
            memset(s, 0, sizeof *s);
            parse_guid_hex(fld[1], s->guid);
            s->path = xstrdup(fld[2]);
        } else if (!strcmp(fld[0], "BEFBUS") && nf >= 4) {
            static int capbefb = 0;
            if (NBEFBBUS >= capbefb) { capbefb = capbefb ? capbefb * 2 : 64; BEFBBUS = realloc(BEFBBUS, capbefb * sizeof *BEFBBUS); }
            BefbBusR *b = &BEFBBUS[NBEFBBUS++];
            memset(b, 0, sizeof *b);
            parse_guid_hex(fld[1], b->guid);
            b->type = (unsigned int)strtoul(fld[2], NULL, 0);
            b->bus_path = xstrdup(fld[3]);
            for (int vi = 4; vi < nf && b->nvals < 24; vi++) b->vals[b->nvals++] = strtof(fld[vi], NULL);
        } else if (!strcmp(fld[0], "MCHAIN") && nf >= 3) {
            /* MCHAIN seq type vals... (bank order; append order = seq) */
            static int capmc = 0;
            if (NMASTERFX >= capmc) { capmc = capmc ? capmc * 2 : 16; MASTERFX = realloc(MASTERFX, capmc * sizeof *MASTERFX); }
            MasterFxR *m = &MASTERFX[NMASTERFX++];
            memset(m, 0, sizeof *m);
            m->type = (unsigned int)strtoul(fld[2], NULL, 0);
            for (int vi = 3; vi < nf && m->nvals < 24; vi++) m->vals[m->nvals++] = strtof(fld[vi], NULL);
        } else if (!strcmp(fld[0], "GBUSNEST") && nf >= 3) {
            static int capgn = 0;
            if (NGBUSNESTS >= capgn) { capgn = capgn ? capgn * 2 : 256; GBUSNESTS = realloc(GBUSNESTS, capgn * sizeof *GBUSNESTS); }
            GbusNestR *g = &GBUSNESTS[NGBUSNESTS++];
            memset(g, 0, sizeof *g);
            parse_guid_hex(fld[1], g->gbus);
            parse_guid_hex(fld[2], g->nested);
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

static void mod_resolve(void);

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
    if (NRECS > 0) mod_resolve();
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
            mod_resolve();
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

static int param_index_by_id(EventRec *r, FMOD_STUDIO_PARAMETER_ID id);

/* ------------------------------------------------------------------ */
/* Modulator resolution (pass 7): PROP attachment -> per-event defs    */
/* ------------------------------------------------------------------ */

static MapRecR *map_by_guid(const unsigned char g[16]) {
    for (int i = 0; i < NMAPS; i++)
        if (!memcmp(MAPS[i].guid, g, 16)) return &MAPS[i];
    return NULL;
}
static CurvRecR *curv_by_guid(const unsigned char g[16]) {
    for (int i = 0; i < NCURVS; i++)
        if (!memcmp(CURVS[i].guid, g, 16)) return &CURVS[i];
    return NULL;
}
static ModbRecR *modb_by_g1(const unsigned char g[16]) {
    for (int i = 0; i < NMODBS; i++)
        if (!memcmp(MODBS[i].g1, g, 16)) return &MODBS[i];
    return NULL;
}
static CtrlRecR *ctrl_by_guid(const unsigned char g[16]) {
    for (int i = 0; i < NCTRLS; i++)
        if (!memcmp(CTRLS[i].guid, g, 16)) return &CTRLS[i];
    return NULL;
}
static SefbRecR *sefb_by_guid(const unsigned char g[16]) {
    for (int i = 0; i < NSEFBS; i++)
        if (!memcmp(SEFBS[i].guid, g, 16)) return &SEFBS[i];
    return NULL;
}
static SnabRecR *snab_by_guid(const unsigned char g[16]) {
    for (int i = 0; i < NSNABS; i++)
        if (!memcmp(SNABS[i].guid, g, 16)) return &SNABS[i];
    return NULL;
}
static BefbBusR *befb_by_guid(const unsigned char g[16]) {
    for (int i = 0; i < NBEFBBUS; i++)
        if (!memcmp(BEFBBUS[i].guid, g, 16)) return &BEFBBUS[i];
    return NULL;
}
static const char *strguid_path(const unsigned char g[16]) {
    for (int i = 0; i < NSTRGUIDS; i++)
        if (!memcmp(STRGUIDS[i].guid, g, 16)) return STRGUIDS[i].path;
    return NULL;
}
static MapRecR *VOLMAP; /* canonical volume MAP (key-0 dispatcher map) */

static void ahdsr_build(AhdsrDef *d, ModbRecR *m, PropRecR *p, int is_snap) {
    memset(d, 0, sizeof *d);
    d->A = m->floats[0];
    d->B = m->floats[1];
    d->C = m->floats[2];
    d->D = m->nfloats > 10 ? m->floats[10] : 0.0f;
    d->tA = m->floats[3] * 0.001f;
    d->tB = m->floats[4] * 0.001f;
    d->tC = m->floats[5] * 0.001f;
    d->tD = m->floats[6] * 0.001f;
    d->cv[0] = m->floats[7];
    d->cv[1] = m->floats[8];
    d->cv[2] = m->floats[9];
    d->key = p->key;
    d->combine = p->h1;
    d->mode = p->h2;
    d->map = map_by_guid(p->map);
    d->is_snap = is_snap;
    d->scale = d->map ? map_range(d->map) * 0.01f : 1.0f;
    if (m->uc == 1 && d->map) {
        d->A = map_fwd(d->map, d->A);
        d->B = map_fwd(d->map, d->B);
        d->C = map_fwd(d->map, d->C);
        d->D = map_fwd(d->map, d->D);
    }
}

static int param_index_by_guid(EventRec *r, const unsigned char pg[16]) {
    unsigned int i1, i2;
    nf_guid_to_param_id(pg, &i1, &i2);
    FMOD_STUDIO_PARAMETER_ID id = {i1, i2};
    return param_index_by_id(r, id);
}

/* Controller input parameter via CTRO linkage (curve guid -> param). */
static int ctrl_param_index(EventRec *r, CurvRecR *curv) {
    if (!curv) return -1;
    for (int i = 0; i < NCTROS; i++)
        if (!memcmp(CTROS[i].guid, curv->guid, 16))
            return param_index_by_guid(r, CTROS[i].param);
    return -1;
}

/* Pass 30: FMOD LOWPASS_SIMPLE measured law (stock probe, tone
 * bursts at fc 500/1500/4000): two cascaded RC one-poles,
 * a = 2*pi*fc / (2*pi*fc + fs), response matching within 0.3% at
 * fc=4000 and 2.6% at gain floors. The previous single exponential
 * pole (1-exp(-2*pi*fc/fs)) left the 163/164 max-lowpass catalogue
 * rows with excess HF (median band ratio 2.84). */
static float lp_simple_alpha(float fc) {
    double w = 2.0 * 3.141592653589793 * (double)fc;
    return (float)(w / (w + 48000.0));
}
/* The lowpass crossfade is two independent curves: the MBUS dry
 * fader and a pre-fader send. The return has one Lowpass Simple.
 * Resolve by GUID, not by the event parameter's display name. */
static void resolve_lowpass_send(EventRec *r) {
    for (int i = 0; i < r->npre_fx; i++) {
        SefbRecR *sf = sefb_by_guid(r->pre_fx[i]);
        const char *path = sf ? strguid_path(sf->target) : NULL;
        if (!path || strcmp(path, "bus:/lowpass")) continue;
        for (int k = 0; k < NBEFBBUS; k++) {
            BefbBusR *fx = &BEFBBUS[k];
            if (fx->type == 20 && fx->nvals && !strcmp(path, fx->bus_path)) {
                r->send_alpha = lp_simple_alpha(fx->vals[0]);
                break;
            }
        }
        if (r->send_alpha <= 0) return;
        r->send_level = sf->f <= -80 ? 0 : db2lin(sf->f);
        for (int j = 0; j < NPROPS; j++) {
            PropRecR *p = &PROPS[j];
            if (p->key || p->nctrl != 1 || memcmp(p->owner, sf->guid, 16)) continue;
            CtrlRecR *c = ctrl_by_guid(p->ctrl[0]);
            CurvRecR *cv = c ? curv_by_guid(c->curve) : NULL;
            int idx = ctrl_param_index(r, cv);
            if (idx < 0) continue;
            CtrlDef *d = calloc(1, sizeof *d);
            if (!d) return;
            d->param_idx = idx;
            d->curv = cv;
            d->map = map_by_guid(p->map);
            r->send_ctrl = d;
            break;
        }
        return;
    }
}

static int guid_seen(unsigned char (*seen)[16], int n, const unsigned char g[16]) {
    for (int i = 0; i < n; i++)
        if (!memcmp(seen[i], g, 16)) return 1;
    return 0;
}

/* Pass 8: an event's bus-side PROP entries live on its slot-4 MBUS and on
 * GBUSes nested under that MBUS (per-event group buses; the 10 GBUS-owned
 * type-0 AHDSRs belong to loop events this way - teleport_loop et al.). */
static int owner_is_event_bus(const unsigned char owner[16], EventRec *r) {
    if (!memcmp(owner, r->mbus_guid, 16)) return 1;
    for (int i = 0; i < NGBUSNESTS; i++)
        if (!memcmp(GBUSNESTS[i].gbus, owner, 16) && !memcmp(GBUSNESTS[i].nested, r->mbus_guid, 16)) return 1;
    return 0;
}

static CompSettings comp_settings(const float *p) {
    return (CompSettings){
        .threshold2 = db2lin(2 * p[0]),
        .exponent = 0.5f * (1 / p[1] - 1),
        .attack = -expm1f(-3.14159265f / (48 * p[2])),
        .release = -expm1f(-3.14159265f / (48 * p[3])),
        .makeup = db2lin(p[4])
    };
}

static void mod_resolve(void) {
    if (MOD_RESOLVED || !NRECS) return;
    MOD_RESOLVED = 1;
    for (int i = 0; i < NBEFBBUS; i++) {
        BefbBusR *fx = &BEFBBUS[i];
        if (fx->type != 18 || fx->nvals < 7 || strcmp(fx->bus_path, "bus:/game_sfx")) continue;
        const float *p = fx->vals;
        if (p[1] <= 1 || p[2] <= 0 || p[3] <= 0 || p[5] || !p[6]) continue;
        SFX_COMP = comp_settings(p);
        break;
    }
    /* Pass 11: per-record timeline/sheet clip counts. */
    for (int ri = 0; ri < NRECS; ri++) {
        EventRec *r = &RECS[ri];
        int tl = 0, sh = r->nsheet_snaps;
        for (int ci = 0; ci < r->nclips; ci++)
            if (r->clips[ci].layer > 0) sh++;
            else if (r->clips[ci].layer == 0) tl++;
            /* layer<0: scatterer candidates, counted separately */
        r->ntimeline = tl;
        /* Full-span snapshot instruments on audible timelines have the
         * owner's lifetime. Reuse the hidden snapshot registration and
         * teardown used by unconditional parameter-sheet layers. Short
         * snapshot-only timelines need separate scheduling. */
        for (int j = 0; tl && j < r->nnested; j++) {
            NestedClip *nc = &r->nested[j];
            if (nc->pos || (nc->len + 24L) / 48 < r->length_ms ||
                strncmp(nc->target_path, "snapshot:/", 10)) continue;
            GROW(r->sheet_snaps, r->nsheet_snaps, r->capsheet_snaps);
            SheetSnapDef *sd = &r->sheet_snaps[r->nsheet_snaps++];
            memset(sd, 0, sizeof *sd);
            sd->snap_path = nc->target_path;
            sh++;
        }
        r->nsheet_total = sh;
        /* Pass 19: timeline loop region = empty-name marker with aux>0. */
        for (int mi = 0; mi < r->nmarkers; mi++)
            if (!r->markers[mi].name[0] && r->markers[mi].aux > 0) {
                r->loop_begin = r->markers[mi].pos;
                r->loop_len = r->markers[mi].aux;
                break;
            }
        r->playlist_shot = tl && tl == r->nclips && !sh && !r->loop_len;
        for (int ci = 0; ci < tl && r->playlist_shot; ci++)
            if (r->clips[ci].pos != r->clips[0].pos || !r->clips[ci].group)
                r->playlist_shot = 0;
    }
    /* Pass 11: resolve each scatterer's key22 spawn-rate controller
     * (SPIB PROP key 22 -> CTRL -> CURV -> CTRO parameter). The
     * ambience scatterers' curves map their biome parameter
     * 0 -> 0, ~1 -> 1 (oracle: defaults gate all 12 off). */
    for (int ri = 0; ri < NRECS; ri++) {
        EventRec *r = &RECS[ri];
        for (int si = 0; si < r->nscats; si++) {
            ScatterDef *sd = &r->scats[si];
            for (int pi = 0; pi < NPROPS && !sd->k22_curv; pi++) {
                PropRecR *p = &PROPS[pi];
                if (p->key != 22 || memcmp(p->owner, sd->spib, 16)) continue;
                for (int ci = 0; ci < p->nctrl; ci++) {
                    CtrlRecR *c = ctrl_by_guid(p->ctrl[ci]);
                    if (!c) continue;
                    CurvRecR *cv = curv_by_guid(c->curve);
                    if (!cv) continue;
                    sd->k22_curv = cv;
                    sd->k22_param = ctrl_param_index(r, cv);
                    break;
                }
            }
        }
    }
    for (int i = 0; i < NPROPS && !VOLMAP; i++)
        if (PROPS[i].key == 0) VOLMAP = map_by_guid(PROPS[i].map);
    for (int ri = 0; ri < NRECS; ri++) {
        EventRec *r = &RECS[ri];
        int zero_mb = 1, zero_sn = 1;
        for (int k = 0; k < 16; k++) zero_mb &= !r->mbus_guid[k], zero_sn &= !r->snab_guid[k];
        unsigned char (*seen)[16] = NULL;
        int nseen = 0, capseen = 0;
        /* MBUS/GBUS-owned AHDSRs + bus controllers (pass 8: GBUS owners
         * nested under the slot-4 MBUS resolve here too) */
        if (!zero_mb) {
            /* Pre-fader routing is independent of the timeline lifetime. */
            resolve_lowpass_send(r);
            for (int pi = 0; pi < NPROPS; pi++) {
                PropRecR *p = &PROPS[pi];
                if (!owner_is_event_bus(p->owner, r)) continue;
                for (int mi = 0; mi < p->nmodb; mi++) {
                    ModbRecR *m = modb_by_g1(p->modb[mi]);
                    if (!m || m->type != 0 || m->ua != p->key) continue;
                    if (guid_seen(seen, nseen, m->g1)) continue;
                    if (nseen >= capseen) { capseen = capseen ? capseen * 2 : 8; seen = realloc(seen, capseen * sizeof *seen); }
                    memcpy(seen[nseen++], m->g1, 16);
                    r->ahdsr = realloc(r->ahdsr, (r->nahdsr + 1) * sizeof(AhdsrDef));
                    ahdsr_build(&((AhdsrDef *)r->ahdsr)[r->nahdsr++], m, p, 0);
                }
                /* Pass 17: only MBUS-owned key-0 ctrls are event-global;
                 * GBUS-owned ctrls attach per-clip via CLIPBUS chains. */
                for (int ci = 0; !memcmp(p->owner, r->mbus_guid, 16) && ci < p->nctrl; ci++) {
                    CtrlRecR *c = ctrl_by_guid(p->ctrl[ci]);
                    if (!c) continue;
                    CurvRecR *cv = curv_by_guid(c->curve);
                    if (!cv) continue;
                    if (guid_seen(seen, nseen, c->guid)) continue;
                    if (nseen >= capseen) { capseen = capseen ? capseen * 2 : 8; seen = realloc(seen, capseen * sizeof *seen); }
                    memcpy(seen[nseen++], c->guid, 16);
                    r->busctrls = realloc(r->busctrls, (r->nbusctrls + 1) * sizeof(BusCtrlDef));
                    BusCtrlDef *d = &((BusCtrlDef *)r->busctrls)[r->nbusctrls++];
                    memset(d, 0, sizeof *d);
                    d->key = p->key;
                    d->combine = p->h1;
                    d->mode = p->h2;
                    d->map = map_by_guid(p->map);
                    d->curv = cv;
                    d->param_idx = ctrl_param_index(r, cv);
                }
            }
        }
        free(seen);
        seen = NULL, nseen = capseen = 0;
        /* SNAP-owned AHDSRs (snapshot gain envelope) */
        if (!zero_sn) {
            for (int pi = 0; pi < NPROPS; pi++) {
                PropRecR *p = &PROPS[pi];
                if (memcmp(p->owner, r->snab_guid, 16)) continue;
                for (int mi = 0; mi < p->nmodb; mi++) {
                    ModbRecR *m = modb_by_g1(p->modb[mi]);
                    if (!m || m->type != 0 || m->ua != p->key) continue;
                    if (guid_seen(seen, nseen, m->g1)) continue;
                    if (nseen >= capseen) { capseen = capseen ? capseen * 2 : 8; seen = realloc(seen, capseen * sizeof *seen); }
                    memcpy(seen[nseen++], m->g1, 16);
                    r->snap_ahdsr = realloc(r->snap_ahdsr, (r->nsnap_ahdsr + 1) * sizeof(AhdsrDef));
                    ahdsr_build(&((AhdsrDef *)r->snap_ahdsr)[r->nsnap_ahdsr++], m, p, 1);
                }
            }
        }
        free(seen);
        /* Snapshot sends (u==0 bus sends, u==1000 lowpass params) */
        if (r->snapshot && !zero_sn) {
            SnabRecR *sn = snab_by_guid(r->snab_guid);
            if (sn) {
                for (int ei = 0; ei < sn->nents; ei++) {
                    SnapEntR *e = &sn->ents[ei];
                    if (e->u == 0) {
                        const char *bp = strguid_path(e->guid);
                        SefbRecR *sf = bp ? NULL : sefb_by_guid(e->guid);
                        if (!bp && sf) bp = strguid_path(sf->target);
                        if (!bp) continue;
                        r->sends = realloc(r->sends, (r->nsends + 1) * sizeof(SnapSendDef));
                        SnapSendDef *sd = &((SnapSendDef *)r->sends)[r->nsends++];
                        sd->bus_path = xstrdup(bp);
                        sd->send = sf;
                        /* entry.f is a direct dB send level (oracle:
                         * music_duck -50 renders at -50.4 dB, not the
                         * -80 MAP-inverse clamp - pass 8). All bank send
                         * values lie in [-80, 0]. */
                        sd->gain = db2lin(e->f < -80.0f ? -80.0f : (e->f > 0.0f ? 0.0f : e->f));
                    } else if (e->u >= 1000) {
                        BefbBusR *bb = befb_by_guid(e->guid);
                        if (!bb) {
                            SefbRecR *sf = sefb_by_guid(e->guid);
                            if (sf) bb = befb_by_guid(sf->target);
                        }
                        if (!bb) continue;
                        if (bb->type == 20 || bb->type == 3) {
                            /* LOWPASS_SIMPLE / LOWPASS param 0 = cutoff.
                             * (Disk type 3 is LOWPASS per the header enum
                             * and the 2-param PMEF census; type 2 bodies
                             * do not occur in the banks - pass 8.) */
                            if (e->u != 1000) continue;
                            r->lps = realloc(r->lps, (r->nlps + 1) * sizeof(SnapLpDef));
                            SnapLpDef *ld = &((SnapLpDef *)r->lps)[r->nlps++];
                            ld->bus_path = xstrdup(bb->bus_path);
                            ld->cutoff = e->f;
                        } else {
                            /* Pass 8: other DSP types resolve to a
                             * SnapFxDef (BEFB base params overlaid). */
                            SnapFxDef *found = NULL;
                            SnapFxDef *fxs = (SnapFxDef *)r->fxs;
                            for (int fi = 0; fi < r->nfxs; fi++)
                                if (!memcmp(fxs[fi].guid, bb->guid, 16)) found = &fxs[fi];
                            if (!found) {
                                r->fxs = realloc(r->fxs, (r->nfxs + 1) * sizeof(SnapFxDef));
                                found = &((SnapFxDef *)r->fxs)[r->nfxs++];
                                memset(found, 0, sizeof *found);
                                memcpy(found->guid, bb->guid, 16);
                                found->type = bb->type;
                                found->bus_path = xstrdup(bb->bus_path);
                                found->nparams = bb->nvals;
                                for (int vi = 0; vi < bb->nvals; vi++) found->params[vi] = bb->vals[vi];
                            }
                            int pi2 = (int)e->u - 1000;
                            if (pi2 >= 0 && pi2 < 24) {
                                found->params[pi2] = e->f;
                                if (pi2 + 1 > found->nparams) found->nparams = pi2 + 1;
                            }
                        }
                    }
                }
            }
        }
        /* Per-clip controllers (instrument PROP entries) */
        for (int ci = 0; ci < r->nclips; ci++) {
            Clip *cl = &r->clips[ci];
            int zero_ig = 1;
            for (int k = 0; k < 16; k++) zero_ig &= !cl->iguid[k];
            if (zero_ig) continue;
            unsigned char (*seen2)[16] = NULL;
            int n2 = 0, cap2 = 0;
            for (int pi = 0; pi < NPROPS; pi++) {
                PropRecR *p = &PROPS[pi];
                if (cl->layer > 0 && !cl->group && !cl->sheet_env && p->key == 0 &&
                    p->nmodb == 1 && !memcmp(p->owner, cl->sheet_master, 16)) {
                    ModbRecR *m = modb_by_g1(p->modb[0]);
                    if (m && !m->type && !m->ua) {
                        cl->sheet_env = malloc(sizeof(AhdsrDef));
                        if (cl->sheet_env) ahdsr_build(cl->sheet_env, m, p, 0);
                    }
                }
                if (memcmp(p->owner, cl->iguid, 16)) continue;
                for (int ki = 0; ki < p->nctrl; ki++) {
                    CtrlRecR *c = ctrl_by_guid(p->ctrl[ki]);
                    if (!c) continue;
                    CurvRecR *cv = curv_by_guid(c->curve);
                    if (!cv) continue;
                    if (guid_seen(seen2, n2, c->guid)) continue;
                    if (n2 >= cap2) { cap2 = cap2 ? cap2 * 2 : 8; seen2 = realloc(seen2, cap2 * sizeof *seen2); }
                    memcpy(seen2[n2++], c->guid, 16);
                    cl->ctrls = realloc(cl->ctrls, (cl->nctrls + 1) * sizeof(ClipCtrlDef));
                    ClipCtrlDef *d = &((ClipCtrlDef *)cl->ctrls)[cl->nctrls++];
                    memset(d, 0, sizeof *d);
                    d->key = p->key;
                    d->combine = p->h1;
                    d->mode = p->h2;
                    d->map = map_by_guid(p->map);
                    d->curv = cv;
                    d->param_idx = ctrl_param_index(r, cv);
                    /* Pass 38: global-param curves (CTRO-bound, not local)
                     * evaluate at the global value in the cg loop. */
                    if (d->param_idx < 0)
                        for (int k = 0; k < NCTROS; k++)
                            if (!memcmp(CTROS[k].guid, cv->guid, 16)) { d->param_idx = -2; nf_guid_to_param_id(CTROS[k].param, &d->gid1, &d->gid2); break; }
                }
                /* Pass 8: MODB type-1 rate modulators on this instrument. */
                if (p->key == 1) {
                    for (int ki = 0; ki < p->nmodb; ki++) {
                        ModbRecR *m = modb_by_g1(p->modb[ki]);
                        if (!m || m->type != 1 || m->ua != p->key) continue;
                        if (guid_seen(seen2, n2, m->g1)) continue;
                        if (n2 >= cap2) { cap2 = cap2 ? cap2 * 2 : 8; seen2 = realloc(seen2, cap2 * sizeof *seen2); }
                        memcpy(seen2[n2++], m->g1, 16);
                        cl->mdr1 = realloc(cl->mdr1, (cl->nmdr1 + 1) * sizeof(ClipModb1Def));
                        ClipModb1Def *md = &((ClipModb1Def *)cl->mdr1)[cl->nmdr1++];
                        memset(md, 0, sizeof *md);
                        md->value = m->nfloats ? m->floats[0] : 0.0f;
                        md->uc = m->uc;
                        md->key = p->key;
                        md->combine = p->h1;
                        md->mode = p->h2;
                        md->map = map_by_guid(p->map);
                    }
                }
            }
            /* Pass 43: sheet-master rate modulators. The sheet instrument's
             * key1 type-1 MODB (owner = master MBUS) draws the nested
             * instance rate in stock (explosion layer6: sample77 renders
             * at rate ~0.72, corr 0.884 vs native 1.0). Attach it to sheet
             * clips of that master (deduped via seen2 against own mods). */
            if (cl->layer > 0) {
                for (int pi = 0; pi < NPROPS; pi++) {
                    PropRecR *p = &PROPS[pi];
                    if (p->key != 1) continue;
                    for (int ki = 0; ki < p->nmodb; ki++) {
                        ModbRecR *m = modb_by_g1(p->modb[ki]);
                        if (!m || m->type != 1 || m->ua != 1) continue;
                        if (memcmp(m->g2, cl->sheet_master, 16)) continue;
                        if (guid_seen(seen2, n2, m->g1)) continue;
                        if (n2 >= cap2) { cap2 = cap2 ? cap2 * 2 : 8; seen2 = realloc(seen2, cap2 * sizeof *seen2); }
                        memcpy(seen2[n2++], m->g1, 16);
                        cl->mdr1 = realloc(cl->mdr1, (cl->nmdr1 + 1) * sizeof(ClipModb1Def));
                        ClipModb1Def *md = &((ClipModb1Def *)cl->mdr1)[cl->nmdr1++];
                        memset(md, 0, sizeof *md);
                        md->value = m->nfloats ? m->floats[0] : 0.0f;
                        md->uc = m->uc;
                        md->key = p->key;
                        md->combine = p->h1;
                        md->mode = p->h2;
                        md->map = map_by_guid(p->map);
                    }
                }
            }
            /* Pass 17: per-clip GBUS-chain bus controllers (CLIPBUS). */
            for (int gi = 0; gi < cl->nchain; gi++) {
                CtrlRecR *c = ctrl_by_guid(cl->chain[gi]);
                if (!c) continue;
                CurvRecR *cv = curv_by_guid(c->curve);
                if (!cv) continue;
                if (guid_seen(seen2, n2, c->guid)) continue;
                if (n2 >= cap2) { cap2 = cap2 ? cap2 * 2 : 8; seen2 = realloc(seen2, cap2 * sizeof *seen2); }
                memcpy(seen2[n2++], c->guid, 16);
                PropRecR *gp = NULL;
                for (int pi2 = 0; pi2 < NPROPS; pi2++)
                    if (!memcmp(PROPS[pi2].owner, c->target, 16) && PROPS[pi2].key == 0) { gp = &PROPS[pi2]; break; }
                cl->busctrls = realloc(cl->busctrls, (cl->nbusctrls + 1) * sizeof(BusCtrlDef));
                BusCtrlDef *d = &((BusCtrlDef *)cl->busctrls)[cl->nbusctrls++];
                memset(d, 0, sizeof *d);
                d->key = 0;
                d->combine = gp ? gp->h1 : 2;
                d->mode = gp ? gp->h2 : 1;
                d->map = gp ? map_by_guid(gp->map) : NULL;
                d->curv = cv;
                d->param_idx = ctrl_param_index(r, cv);
                /* A parameter belonging to a different event is not
                 * a timeline. Its static fallback is in CLIPPAIR. */
                if (d->param_idx < 0)
                    for (int k = 0; k < NCTROS; k++)
                        if (!memcmp(CTROS[k].guid, cv->guid, 16)) { d->param_idx = -2; nf_guid_to_param_id(CTROS[k].param, &d->gid1, &d->gid2); break; }
            }
            /* Pass 37: resolve SHEETGAIN window curves (linear multipliers
             * over the sheet parameter, applied in the cg product below). */
            for (int gi = 0; gi < cl->nsheetgain; gi++) {
                CtrlRecR *c = ctrl_by_guid(cl->sheetgain[gi]);
                if (!c) continue;
                CurvRecR *cv = curv_by_guid(c->curve);
                if (!cv) continue;
                cl->sheetgains = realloc(cl->sheetgains, (cl->nsheetgains + 1) * sizeof(BusCtrlDef));
                BusCtrlDef *d = &((BusCtrlDef *)cl->sheetgains)[cl->nsheetgains++];
                memset(d, 0, sizeof *d);
                d->key = 0;
                d->curv = cv;
                d->param_idx = ctrl_param_index(r, cv);
            }
            free(seen2);
        }
    }
}

/* AHDSR envelope evaluation (DLL 0x10010c60 slot-6 body +
 * 0x1000fca0 segment cascade + 0x10011620/0x10011a50 triggers). */
static float ahdsr_cascade(AhdsrState *s, double t) {
    AhdsrDef *d = s->def;
    for (;;) {
        double rem = t - s->seg_start;
        if (s->seg_state == 0) {
            if (rem < d->tA) {
                float f = d->tA > 0 ? (float)(rem / d->tA) : 1.0f;
                return d->A + (d->B - d->A) * curve_shape(f, d->cv[0]);
            }
            s->seg_start += d->tA;
            s->seg_state = 1;
        } else if (s->seg_state == 1) {
            if (rem < d->tB) return d->B;
            s->seg_start += d->tB;
            s->seg_state = 2;
        } else if (s->seg_state == 2) {
            if (rem < d->tC) {
                float f = d->tC > 0 ? (float)(rem / d->tC) : 1.0f;
                return d->B + (d->C - d->B) * curve_shape(f, d->cv[1]);
            }
            s->seg_start += d->tC;
            s->seg_state = 3;
        } else {
            return d->C;
        }
    }
}
static float ahdsr_value(AhdsrState *s, double t) {
    if (s->phase == 3) {
        double el = t - s->rel_start;
        AhdsrDef *d = s->def;
        if (d->tD <= 0 || el >= d->tD) { s->cur = d->D; s->phase = 4; }
        else {
            float f = (float)(el / d->tD);
            s->cur = s->rel_from + (d->D - s->rel_from) * curve_shape(f, d->cv[2]);
        }
    } else if (s->phase == 0) {
        s->cur = ahdsr_cascade(s, t);
    }
    return s->cur;
}
static void ahdsr_trigger(AhdsrState *s, AhdsrDef *d, double t) {
    memset(s, 0, sizeof *s);
    s->def = d;
    s->phase = 0;
    s->seg_state = 0;
    s->seg_start = t;
    s->cur = ahdsr_cascade(s, t);
}
static void ahdsr_release(AhdsrState *s, double t) {
    s->rel_from = ahdsr_value(s, t);
    s->phase = 3;
    s->rel_start = t;
}
/* Dispatcher contribution of one modulator value (pass 7 pin):
 * mode 1 (relative): inverse-MAP the value to dB, subtract the
 * inverse-MAP of 0, convert to linear gain. Mode 0 (absolute,
 * multiply combine): value scaled by MAP range/100. */
static float ahdsr_contrib(AhdsrDef *d, float v) {
    if (d->mode == 1) {
        float db = d->map ? map_inv(d->map, v) : v;
        float db0 = d->map ? map_inv(d->map, 0.0f) : 0.0f;
        return db2lin(db - db0);
    }
    return v * d->scale;
}
static float ctrl_contrib_db(CtrlDef *d, float v, int drop80) {
    float db = d->map ? map_inv(d->map, v) : v;
    float db0 = d->map ? map_inv(d->map, 0.0f) : 0.0f;
    /* Retain the pass 13 MBUS fallback only without a resolved return.
     * With a send, -42 maps to a muted dry fader: the audible signal
     * at that endpoint comes from the independent pre-fader path. */
    if (drop80 && db - db0 <= -80.0f) return 0.0f;
    return db - db0;
}

/* Active snapshot registry (sends apply while registered). */
typedef struct SnapActive {
    EventRec *rec;
    Obj *inst;
    struct SnapActive *next;
    void **fx_states; /* pass 13: per-registration DSP state pool */
    int nfx_states;
} SnapActive;
static void snap_active_dispose(SnapActive *s);
static SnapActive *SNAPS;
static pthread_mutex_t VOICE_LOCK = PTHREAD_MUTEX_INITIALIZER;
static void snap_register(Obj *inst) {
    if (!inst->rec || !inst->rec->snapshot) return;
    /* The render thread walks SNAPS under VOICE_LOCK (mx_master_stage,
     * snap_send_gain, snap_lp_cutoff), so the writers must take the same
     * lock: a free here racing a render walk is a use-after-free (garbage
     * gains, silenced output, or worse). No caller holds a voice lock at
     * these call sites: sheet_update drops VOICE_LOCK before its snapshot
     * section, and ei_start/ei_stop/ei_release run unlocked on the guest
     * thread. */
    pthread_mutex_lock(&VOICE_LOCK);
    /* Pass 16: re-Start must not stack duplicate registrations for
     * the same instance (master-stage FX would apply N times). */
    {
        SnapActive **link = &SNAPS;
        while (*link) {
            if ((*link)->inst == inst) {
                SnapActive *dead = *link;
                *link = dead->next;
                snap_active_dispose(dead);
                free(dead);
            } else {
                link = &(*link)->next;
            }
        }
    }
    if (getenv("NOITAFORGE_NATIVE_DEBUG_SNAP"))
        fprintf(stderr, "[snap] register %s env=%.4g sends=%d lps=%d fxs=%d\n",
                inst->name, (double)inst->snap_env,
                inst->rec->nsends, inst->rec->nlps, inst->rec->nfxs);
    SnapActive *s = malloc(sizeof *s);
    s->rec = inst->rec;
    s->inst = inst;
    s->fx_states = NULL;
    s->nfx_states = 0;
    s->next = SNAPS;
    SNAPS = s;
    pthread_mutex_unlock(&VOICE_LOCK);
}
static void snap_unregister(Obj *inst) {
    pthread_mutex_lock(&VOICE_LOCK);
    SnapActive **link = &SNAPS;
    while (*link) {
        if ((*link)->inst == inst) {
            if (getenv("NOITAFORGE_NATIVE_DEBUG_SNAP"))
                fprintf(stderr, "[snap] unregister %s\n", inst->name);
            SnapActive *dead = *link;
            *link = dead->next;
            snap_active_dispose(dead);
            free(dead);
            pthread_mutex_unlock(&VOICE_LOCK);
            return;
        }
        link = &(*link)->next;
    }
    pthread_mutex_unlock(&VOICE_LOCK);
}
static float snap_send_gain(const EventRec *r) {
    const char *bus_path = r->bus_path;
    if (!bus_path) return 1.0f;
    float g = 1.0f;
    for (SnapActive *s = SNAPS; s; s = s->next) {
        float env = s->inst ? s->inst->snap_env : 1.0f;
        if (env < 0.0f) env = 0.0f;
        if (env > 1.0f) env = 1.0f;
        SnapSendDef *sends = (SnapSendDef *)s->rec->sends;
        for (int i = 0; i < s->rec->nsends; i++)
            if (sends[i].send ? !memcmp(sends[i].send->guid, r->route_send, 16) :
                                !strcmp(sends[i].bus_path, bus_path))
                /* Pass 15: snapshot sends are bus-volume OVERRIDES
                 * blended by the snapshot envelope: dry stays unity
                 * at env=0, full override at env=1. The previous
                 * gain*env form zeroed every bus a registered-but-
                 * inactive snapshot pointed at (owner listen:
                 * fx_underwater/drugged registered at intensity~0
                 * ducked the whole world mix by ~140 dB for 9 s). */
                g *= (1.0f - env) + sends[i].gain * env;
    }
    if (g < 0.99f && getenv("NOITAFORGE_NATIVE_DEBUG_SNAP")) {
        static unsigned long long snap_dbg_calls;
        if ((__sync_fetch_and_add(&snap_dbg_calls, 1) % 200000) == 0)
            fprintf(stderr, "[snap] send_gain %s factor=%.6g\n", bus_path, (double)g);
    }
    return g;
}
static float snap_lp_cutoff(const char *bus_path) {
    if (!bus_path) return 0.0f;
    float best = 0.0f;
    for (SnapActive *s = SNAPS; s; s = s->next) {
        if (s->inst && s->inst->snap_env <= 0.01f) continue;
        SnapLpDef *lps = (SnapLpDef *)s->rec->lps;
        for (int i = 0; i < s->rec->nlps; i++)
            if ((!strcmp(lps[i].bus_path, bus_path) || !strcmp(lps[i].bus_path, "bus:/")) &&
                lps[i].cutoff > 0 && (!best || lps[i].cutoff < best))
                best = lps[i].cutoff;
    }
    if (best > 0.0f && getenv("NOITAFORGE_NATIVE_DEBUG_SNAP")) {
        static unsigned long long snap_dbg_calls;
        if ((__sync_fetch_and_add(&snap_dbg_calls, 1) % 200000) == 0)
            fprintf(stderr, "[snap] lp_cutoff %s fc=%.6g\n", bus_path, (double)best);
    }
    return best;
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
/* Condition parameter lookup (pass 30): event-local param by ID first
 * (values or seek-smoothed finals); else shared automatic Distance
 * (listener distance) for registered type-1 IDs; else unknown. */
static int cond_param_value(Obj *inst, EventRec *r, unsigned int id1, unsigned int id2, int use_finals, float *out) {
    FMOD_STUDIO_PARAMETER_ID id = {id1, id2};
    int idx = param_index_by_id(r, id);
    if (idx >= 0 && inst->values) {
        *out = (use_finals && inst->finals) ? inst->finals[idx] : inst->values[idx];
        return 1;
    }
    if (auto_param_known(id1, id2)) {
        /* Pass 41: seek-smoothed automatic final (stock behaviour). */
        *out = auto_param_final(inst, id1, id2);
        return 1;
    }
    return 0;
}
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

/* Pass 38: value of a global (non-event-local) parameter by id: live
 * global final if the guest set it, else the bank PRMB default. */
static float global_param_final(unsigned int id1, unsigned int id2) {
    GlobalParam *g = global_find(id1, id2, 0);
    if (g) return g->final;
    for (int i = 0; i < NPARAM_DEFAULTS; i++)
        if (PARAM_DEFAULTS[i].id1 == id1 && PARAM_DEFAULTS[i].id2 == id2) return PARAM_DEFAULTS[i].def;
    return 0.0f;
}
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

/* Pass 28 paired-capture admission log (env NOITAFORGE_AUDIO_PAIR,
 * stderr lines prefixed [pair-native]; off = one getenv check, no
 * output). The bridge JSONL in runtime/fmod.c proves liveness at the
 * API boundary; these lines explain native-only admission decisions
 * (gate block, no-child start, voice spawn failure, 3D attenuation). */
static int pair_native_on(void) {
    static int on = -1;
    if (on < 0) on = getenv("NOITAFORGE_AUDIO_PAIR") != NULL;
    return on;
}
static void pair_nativef(const char *fmt, ...) {
    if (!pair_native_on()) return;
    va_list ap;
    va_start(ap, fmt);
    fputs("[pair-native] ", stderr);
    vfprintf(stderr, fmt, ap);
    va_end(ap);
    fputc('\n', stderr);
}
static int GATE_REASON; /* 1 cooldown, 2 cap mode 0: last start_gate block */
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
    int virtual;          /* pass 37: admitted over cap, silent until promoted */
    int promoting;        /* pass 60: reap-claimed promotion in flight (publish flag) */
    int demoted;          /* pass 46 v3: was real, demoted (state kept, seeks on re-promotion) */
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
    int clip_idx;        /* index into rec->clips (pass 7 clip gains) */
    int played_fired, stopped_fired; /* SOUND_PLAYED/STOPPED delivered (pass 8) */
    double src_pos;          /* fractional source frame (pass 8 resampling) */
    int src_init;
    float last_rate;         /* last render consumption factor */
    char *sound_name;      /* FSB sample name for FMOD_STUDIO_SOUND_INFO */
    int loop;              /* sample carries a loop chunk */
    long src_frames;       /* decoded sample length, frames (pass 12) */
    int loop_fill;         /* clip window longer than sample: producer
                              loops the sample to fill it (pass 12) */
    float lp[2];         /* snapshot lowpass state (pass 7) */
    float lp2[2];        /* pass 30: snapshot LP second cascade pole */
    float send_lp[2];    /* linear return pole 1, distributed over contributing voices */
    float send_lp2[2];   /* pass 30: cascaded second pole (LOWPASS_SIMPLE law) */
    int lp_init;
} Voice;

static Voice *VOICES;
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
            /* Pass 12 loop-fill: a clip window longer than its sample
             * loops the sample to fill (stock behaviour for the 991
             * loop-bed clips; previously the producer idled at EOF
             * and the bed went silent after one pass). The ring write
             * position is monotonic, so the restart appends after the
             * previous pass. Stops looping once the mix clock passes
             * the window end (reap then owns the voice lifetime). */
            int do_loop = 0;
            if (v->loop_fill) {
                pthread_mutex_lock(&v->lock);
                int idle = v->stop || v->resync_pending;
                pthread_mutex_unlock(&v->lock);
                if (!idle) {
                    pthread_mutex_lock(&VOICE_LOCK);
                    long mf2 = MIX_FRAMES;
                    pthread_mutex_unlock(&VOICE_LOCK);
                    do_loop = mf2 < v->mix0 + v->start_pos + v->len;
                }
            }
            if (getenv("NOITAFORGE_NATIVE_DEBUG_PROD"))
                fprintf(stderr, "[prod] eof bank=%s fsb=%d sample=%d loop_fill=%d do_loop=%d len=%ld src_frames=%ld err0\n",
                        v->bankname ? v->bankname : "?", v->fsb, v->sample, v->loop_fill, do_loop, v->len, v->src_frames);
            if (do_loop) {
                if (v->dec) fsb5_decoder_close(v->dec);
                v->dec = NULL;
                Fsb5Bank *b = v->bankname ? bank_lookup(v->bankname) : NULL;
                char err[128] = {0};
                if (b) v->dec = fsb5_decoder_open(b, v->fsb, v->sample, v->dllpath, err, sizeof err);
                if (getenv("NOITAFORGE_NATIVE_DEBUG_PROD"))
                    fprintf(stderr, "[prod] reopen dec=%p err=%s\n", (void *)v->dec, err);
                if (v->dec) {
                    pthread_mutex_lock(&v->lock);
                    v->eof = 0;
                    pthread_mutex_unlock(&v->lock);
                    continue;
                }
                /* reopen failed: fall through to EOF idle */
            }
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

/* MODB type-1 trigger draw (pass 9b): build the range from the file
 * float per the DLL setter (0x100109b0 keys 12/13), draw the fraction
 * uniform in [0,1) (stock: owner xorshift128 at holder+0x2d0 scaled by
 * 2^-31 in slot 0; here the shared seeded PRNG - same distribution,
 * different sequence), and interpolate (slot 6: linear, or geometric
 * for key 6 where both ends are positive - stock logf of a negative
 * end is NaN, guarded to linear here). */
static float sheet_prng_float(void);
static float modb1_draw(ClipModb1Def *md, int sheet_stream) {
    float lo, hi;
    if (md->uc == 1) {
        lo = md->map ? map_fwd(md->map, -md->value) : -md->value;
        hi = md->map ? map_fwd(md->map, 0.0f) : 0.0f;
    } else {
        lo = -0.5f * md->value;
        hi = 0.5f * md->value;
    }
    /* Pass 11: sheet clips draw from the isolated sheet stream so
     * their ei_start draws never perturb timeline draw sequences. */
    float frac = sheet_stream ? sheet_prng_float() : prng_float();
    if (md->key == 6 && lo > 0.0f && hi > 0.0f)
        return expf(logf(lo) + (logf(hi) - logf(lo)) * frac);
    return lo + (hi - lo) * frac;
}

/* Pass 11 sheet PRNG (isolated stream; see sheet_group_pick). */
static uint32_t SHEET_PRNG_STATE;
static float sheet_prng_float(void) {
    if (!SHEET_PRNG_STATE) {
        const char *seed = getenv("NOITAFORGE_NATIVE_PLAYLIST_SEED");
        SHEET_PRNG_STATE = seed ? (uint32_t)strtoul(seed, NULL, 0) ^ 0x51ab3f9cu
                                : (uint32_t)(now_ns() ^ (now_ns() >> 32));
        if (!SHEET_PRNG_STATE) SHEET_PRNG_STATE = 0x9e3779b9u;
    }
    uint32_t x = SHEET_PRNG_STATE;
    x ^= x << 13, x ^= x >> 17, x ^= x << 5;
    SHEET_PRNG_STATE = x;
    return (float)(x >> 8) / 16777216.0f;
}

/* Pass 52: stock playlist picks never repeat the previous candidate
 * (adjacent-equal fraction exactly 0 over 600 drew pairs in the
 * drawprobeN identical-call lane, vs iid-native 0.19-0.28): exclude
 * the last pick per (event, group) - system-level state, matching
 * stock cross-instance behavior in sequential-start probes. */
typedef struct { EventRec *r; int group; int last; } LastPickR;
static LastPickR LASTPICKS[1024];
static int NLASTPICKS;
static int lastpick_get(EventRec *r, int g) {
    for (int i = 0; i < NLASTPICKS; i++)
        if (LASTPICKS[i].r == r && LASTPICKS[i].group == g) return LASTPICKS[i].last;
    return -1;
}
static void lastpick_set(EventRec *r, int g, int idx) {
    for (int i = 0; i < NLASTPICKS; i++)
        if (LASTPICKS[i].r == r && LASTPICKS[i].group == g) { LASTPICKS[i].last = idx; return; }
    if (NLASTPICKS < 1024) {
        LASTPICKS[NLASTPICKS].r = r, LASTPICKS[NLASTPICKS].group = g, LASTPICKS[NLASTPICKS].last = idx;
        NLASTPICKS++;
    } else {
        /* PR #1 review: ring-evict oldest slot instead of silently
         * dropping history for late groups (which re-enabled repeats). */
        static int evict = 0;
        int slot = evict++ % 1024;
        LASTPICKS[slot].r = r, LASTPICKS[slot].group = g, LASTPICKS[slot].last = idx;
    }
}

/* Mark one chosen clip index per playlist group in chosen[].
 * PR #1 review fix: ONE draw per group over the full layer-0 pool
 * (the previous loop reprocessed a winner with a shrinking pool,
 * starving earlier candidates). Last-pick history is NOT written
 * here: callers record it only for groups that actually spawn. */
static void playlist_pick(EventRec *r, char *chosen) {
    for (int i = 0; i < r->nclips; i++) {
        if (r->clips[i].layer != 0) continue; /* pass 11: sheet/scatter picks isolated */
        if (r->clips[i].group <= 0 || chosen[i] == 2 || chosen[i] == 3) continue;
        int g = r->clips[i].group;
        int last = lastpick_get(r, g);
        int ncand = 0;
        for (int j = 0; j < r->nclips; j++)
            if (r->clips[j].layer == 0 && r->clips[j].group == g && r->clips[j].weight > 0) ncand++;
        double total = 0;
        for (int j = 0; j < r->nclips; j++)
            if (r->clips[j].layer == 0 && r->clips[j].group == g && r->clips[j].weight > 0 && !(ncand > 1 && j == last)) total += r->clips[j].weight;
        double pick = total > 0 ? prng_float() * total : 0;
        int sel = -1;
        for (int j = 0; j < r->nclips; j++) {
            if (r->clips[j].layer != 0 || r->clips[j].group != g) continue;
            chosen[j] = 2; /* decided */
            if (sel < 0) {
                double w = (r->clips[j].weight > 0 && !(ncand > 1 && j == last)) ? r->clips[j].weight : 0;
                if (pick < w) sel = j;
                else pick -= w;
            }
        }
        if (sel < 0) {
            /* all-zero weights (or only the excluded candidate has weight):
             * first candidate that is not the last pick, else first. */
            sel = i;
            if (ncand > 1 && sel == last) {
                for (int j = 0; j < r->nclips; j++)
                    if (r->clips[j].layer == 0 && r->clips[j].group == g && j != last) { sel = j; break; }
            }
        }
        chosen[sel] = 3; /* decided-winner sentinel (outer loop must not reprocess) */
    }
    for (int i = 0; i < r->nclips; i++)
        if (chosen[i] == 3) chosen[i] = 1;
}

/* Voice cap (pass 6): producer threads are the scarce resource.
 * NOITAFORGE_NATIVE_MAX_VOICES, default 64. At the cap, pass 9a steals
 * the oldest finite (non-looping) voice for a gated-in clip instead of
 * skipping the clip: SOUND_STOPPED fires on the stolen clip and the slot
 * goes to the new one (stock FMOD keeps playing under load - the pass-8
 * cast trace had native PLAYED/STOPPED 353/214 vs FMOD's 1789/1742 with
 * the skip policy). Only looping voices are never stolen; if every live
 * voice loops, the clip is skipped as before. */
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

/* Real (producer-backed) voices only: virtual voices do not consume the
 * scarce producer-thread slots the cap protects. */
static int voice_real_count_locked(void) {
    int n = 0;
    for (Voice *v = VOICES; v; v = v->next)
        if (!v->dead && (!v->virtual || v->promoting)) n++; /* pass 60: claimed promotion holds its cap slot */
    return n;
}

/* The oldest live stealable voice: the VOICES list is newest-first, so
 * the last match scanning from the head is the oldest. A voice is stealable
 * only when it is neither a looping-sample voice nor a loop_fill bed. No
 * sample in Noita's banks carries an FSB5 LOOP chunk (0/2164, loopscan
 * probe), so v->loop alone protects nothing; the continuous ambience/music
 * beds are the loop_fill flag (clip window > sample frames, producer loops
 * it). Beds are the oldest voices, so without this they were stolen FIRST
 * under churn and vanished mid-session. NULL when every live voice is a
 * bed/loop: the caller skips the clip, as before pass 9a. VOICE_LOCK held. */
static Voice *voice_oldest_finite_locked(void) {
    Voice *victim = NULL;
    for (Voice *v = VOICES; v; v = v->next)
        if (!v->dead && !v->loop && !v->loop_fill) victim = v;
    return victim;
}

/* Stop and free one unlinked voice (reap and cap-steal paths). The voice
 * must already be off both lists; the producer is joined here. */
static void voice_destroy(Voice *v) {
    pthread_mutex_lock(&v->lock);
    v->stop = 1;
    pthread_cond_broadcast(&v->cond);
    pthread_mutex_unlock(&v->lock);
    if (v->started) pthread_join(v->th, NULL);
    fsb5_decoder_close(v->dec);
    free(v->ring);
    free(v->bankname);
    free(v->sound_name);
    free(v->dllpath);
    pthread_mutex_destroy(&v->lock);
    pthread_cond_destroy(&v->cond);
    free(v);
}

static void voices_reap(void);

/* Per-clip sound callbacks (pass 8). Stock FMOD fires SOUND_PLAYED when a
 * clip's sound starts on the timeline and SOUND_STOPPED when it ends (clip
 * end, instance stop, release mid-playback - oracle-verified pass 8 - or
 * restart replacing the voices), always before STOPPED/DESTROYED. The
 * parameters are an
 * FMOD_STUDIO_SOUND_INFO: sample name, CREATESAMPLE mode (LOOP_NORMAL when
 * the sample loops), subsoundindex = the sample's index in its FSB. The
 * exinfo blob stays zeroed: oracle probes (docs/AUDIO-POC.md pass 8) show
 * stock FMOD's own params do not match the public struct layout on this
 * build, and the guest demonstrably ignores the fields (it ran live with
 * the bridge passing NULL). Flags are marked before firing so a callback
 * that re-enters Stop/Start cannot double-fire. */
static Voice *voice_for_clip(Obj *inst, int ci) {
    for (Voice *v = (Voice *)inst->voices; v; v = v->inext)
        if (v->clip_idx == ci) return v;
    return NULL;
}

static void fire_sound(Obj *inst, Voice *v, unsigned int type) {
    FMOD_STUDIO_SOUND_INFO si;
    memset(&si, 0, sizeof si);
    si.name_or_data = v->sound_name ? v->sound_name : "";
    si.mode = 0x100u | (v->loop ? 0x2u : 0); /* CREATESAMPLE | LOOP_NORMAL */
    si.subsoundindex = v->sample;
    fire(inst, type, &si);
}

static void fire_sound_played_crossed(Obj *inst) {
    if (!inst->rec) return;
    for (int ci = 0; ci < inst->rec->nclips; ci++) {
        Voice *v = voice_for_clip(inst, ci);
        if (v && !v->played_fired && inst->pos >= (double)v->start_pos) {
            if (inst->pos >= (double)(v->start_pos + v->len) && !v->src_init) {
                /* Window already passed without rendering (forward
                 * seek / marker start): the clip never sounds, no
                 * callbacks (pass 8). Pass 20: if the voice did
                 * render samples (coarse Update steps can jump over
                 * short windows), stock fires PLAYED+STOPPED - the
                 * src_init test distinguishes seek-skip from a
                 * sounded-but-straddled window. */
                v->played_fired = v->stopped_fired = 1;
                continue;
            }
            v->played_fired = 1;
            fire_sound(inst, v, FM_EVENT_CALLBACK_SOUND_PLAYED);
        }
    }
}

static void fire_sound_stopped_ended(Obj *inst) {
    if (!inst->rec) return;
    for (int ci = 0; ci < inst->rec->nclips; ci++) {
        Voice *v = voice_for_clip(inst, ci);
        if (v && v->played_fired && !v->stopped_fired && inst->pos >= (double)(v->start_pos + v->len)) {
            v->stopped_fired = 1;
            fire_sound(inst, v, FM_EVENT_CALLBACK_SOUND_STOPPED);
        }
    }
}

static void voices_fire_stopped_pending(Obj *inst) {
    if (!inst->rec) return;
    for (int ci = 0; ci < inst->rec->nclips; ci++) {
        Voice *v = voice_for_clip(inst, ci);
        if (v && v->played_fired && !v->stopped_fired) {
            v->stopped_fired = 1;
            fire_sound(inst, v, FM_EVENT_CALLBACK_SOUND_STOPPED);
        }
    }
}

/* Spawn one voice for clip i (pass 11: shared by timeline Starts and
 * sheet-layer spawns). start_pos/mix0 place the render window:
 * timeline clips pass (clip->pos, batch MIX_FRAMES); sheet spawns
 * pass (current instance pos, MIX_FRAMES - pos) so the sample starts
 * at the spawn instant. Returns 1 when a voice was created. */
/* Pass 18: Vorbis setup harvest needs the game's PE fmod.dll. The
 * explicit env wins; fall back to $NOITAFORGE_GAME_DIR/fmod.dll, then
 * the bank dir's game root (<game>/data/audio/Desktop -> <game>).
 * Without any of these, Vorbis voices fail to spawn silently while
 * PCM voices (menu/ambience beds) still decode - the owner-exact-env
 * regression (his config sets GAME_DIR but not the DLL env). */
static const char *fm_dll_resolved(void) {
    static char buf[1024];
    static int logged;  // announce once: a missing dll must be visible, not silent
    const char *e = getenv("NOITAFORGE_NATIVE_FMOD_DLL");
    if (e && *e) {
        if (!logged) { logged = 1; fprintf(stderr, "[noitaforge-native] fmod.dll=%s (env)\n", e); }
        return e;
    }
    const char *g = getenv("NOITAFORGE_GAME_DIR");
    if (g && *g) {
        snprintf(buf, sizeof buf, "%s/fmod.dll", g);
        FILE *f = fopen(buf, "rb");
        if (f) {
            fclose(f);
            if (!logged) { logged = 1; fprintf(stderr, "[noitaforge-native] fmod.dll=%s (game dir)\n", buf); }
            return buf;
        }
    }
    if (BANK_DIR[0]) {
        const char *suf = "/data/audio/Desktop";
        size_t bl = strlen(BANK_DIR), sl = strlen(suf);
        if (bl > sl && !strcmp(BANK_DIR + bl - sl, suf)) {
            snprintf(buf, sizeof buf, "%.*s/fmod.dll", (int)(bl - sl), BANK_DIR);
            FILE *f = fopen(buf, "rb");
            if (f) {
                fclose(f);
                if (!logged) { logged = 1; fprintf(stderr, "[noitaforge-native] fmod.dll=%s (bank dir)\n", buf); }
                return buf;
            }
        }
    }
    if (!logged) {
        logged = 1;
        fprintf(stderr, "[noitaforge-native] fmod.dll unresolved: Vorbis voices will not decode "
                        "(set NOITAFORGE_GAME_DIR or NOITAFORGE_NATIVE_FMOD_DLL)\n");
    }
    return e;
}

static int voice_spawn_clip(Obj *inst, int i, long start_pos, long mix0) {
    EventRec *r = inst->rec;
    Clip *c = &r->clips[i];
    const char *dll = fm_dll_resolved();
    Fsb5Bank *bank = bank_lookup(c->bank);
    if (!bank) { pair_nativef("op=voice_fail reason=bank path=%s clip=%d sample=%d bank=%s", r->path ? r->path : "?", i, c->sample, c->bank); return 0; }
    Fsb5SampleInfo info;
    if (fsb5_sample_info(bank, c->fsb, c->sample, &info)) { pair_nativef("op=voice_fail reason=sample_info path=%s clip=%d sample=%d", r->path ? r->path : "?", i, c->sample); return 0; }
    if (!info.frames || info.channels < 1 || info.channels > 2) { pair_nativef("op=voice_fail reason=empty_sample path=%s clip=%d sample=%d frames=%u ch=%d", r->path ? r->path : "?", i, c->sample, info.frames, info.channels); return 0; }
    if (c->source_frame < 0 || c->source_frame >= (long)info.frames) { pair_nativef("op=voice_fail reason=source_range path=%s clip=%d sample=%d src=%ld frames=%u", r->path ? r->path : "?", i, c->sample, c->source_frame, info.frames); return 0; }
    char err[128] = {0};
    Fsb5Decoder *dec = fsb5_decoder_open(bank, c->fsb, c->sample, dll, err, sizeof err);
    if (!dec) { pair_nativef("op=voice_fail reason=decode path=%s clip=%d sample=%d err=%s", r->path ? r->path : "?", i, c->sample, err); return 0; }
    /* Cap stealing (pass 9a): only once the new voice is known to be
     * creatable, so a clip whose sample fails to load never steals. */
    int virt = 0;
    {
        pthread_mutex_lock(&VOICE_LOCK);
        if (voice_real_count_locked() >= voice_cap()) {
            Voice *victim = voice_oldest_finite_locked();
            if (!victim) {
                /* Pass 37 virtualization (stock rule measured: ambience
                 * burst32 shows stock 192 channels / 36 real, PLAYED
                 * firing for virtuals). A looping bed clip that cannot
                 * steal a slot is admitted as a virtual voice: no
                 * producer thread, silent, promoted when a real slot
                 * frees (voices_reap). Finite clips keep skip/steal. */
                int cand_bed = (!r->playlist_shot && c->len > (long)info.frames - c->source_frame) ||
                               (info.loop_end > info.loop_begin && info.loop_end > 0);
                if (!cand_bed) {
                    pthread_mutex_unlock(&VOICE_LOCK);
                    pair_nativef("op=voice_fail reason=cap_all_beds path=%s clip=%d sample=%d", r->path ? r->path : "?", i, c->sample);
                    fsb5_decoder_close(dec);
                    return 0; /* every live voice loops: skip, as before */
                }
                /* Pass 46 v3 rotation (measured stock rule): demote a
                 * real bed from the instance holding the most real
                 * voices (fair share; stock distributes 62-64 real
                 * across all live bed instances age-proportionally).
                 * The demoted voice keeps decoder/ring/src_pos state
                 * and advances silently; re-promotion resync-seeks. */
                {
                    /* Pass 46 v3 victim rule: quietest real bed first
                     * (gain product cg x clip_gain x busgain). Off-biome
                     * beds (gain ~0) demote before audible beds, matching
                     * stock's spread of real channels across instances. */
                    Voice *dbest = NULL;
                    float bgaing = 0.0f;
                    for (Voice *v2 = VOICES; v2; v2 = v2->next) {
                        if (v2->dead || v2->virtual) continue;
                        if (!(v2->loop_fill || v2->loop)) continue;
                        float g = 1.0f;
                        Obj *oi = v2->inst;
                        if (oi && oi->rec && v2->clip_idx >= 0 && v2->clip_idx < oi->rec->nclips) {
                            Clip *cc = &oi->rec->clips[v2->clip_idx];
                            g = cc->clip_gain_lin * cc->busgain_lin;
                            if (oi->clip_gains) g *= oi->clip_gains[v2->clip_idx];
                        }
                        if (!dbest || g <= bgaing) { dbest = v2; bgaing = g; }
                    }
                    if (dbest) {
                        dbest->virtual = 1;
                        dbest->demoted = 1;
                        dbest->promoting = 1; /* pass 60: transition claim held across the join below (reap must not claim mid-demote) */
                        pthread_mutex_lock(&dbest->lock);
                        dbest->stop = 1;
                        pthread_cond_broadcast(&dbest->cond);
                        pthread_mutex_unlock(&dbest->lock);
                        pthread_mutex_unlock(&VOICE_LOCK);
                        if (dbest->started) pthread_join(dbest->th, NULL);
                        /* Pass 61: finalize the demotion transition under
                         * the same locks render/reap read it with
                         * (VOICE_LOCK outer, voice lock inner). */
                        pthread_mutex_lock(&VOICE_LOCK);
                        pthread_mutex_lock(&dbest->lock);
                        dbest->started = 0;
                        dbest->stop = 0;
                        dbest->promoting = 0;
                        pthread_mutex_unlock(&dbest->lock);
                        pthread_mutex_unlock(&VOICE_LOCK);
                        goto capdone;
                    }
                }
                virt = 1;
                pthread_mutex_unlock(&VOICE_LOCK);
                goto capdone;
            }
            Voice **link = &VOICES;
            while (*link && *link != victim) link = &(*link)->next;
            if (*link) *link = victim->next;
            if (victim->inst) {
                Voice **il = (Voice **)&victim->inst->voices;
                while (*il && *il != victim) il = &(*il)->inext;
                if (*il) *il = victim->inext;
            }
            victim->next = NULL, victim->inext = NULL;
            pthread_mutex_lock(&victim->lock);
            victim->dead = 1, victim->stop = 1;
            pthread_cond_broadcast(&victim->cond);
            pthread_mutex_unlock(&victim->lock);
            Obj *vinst = victim->inst;
            int fire_stop = vinst && victim->played_fired && !victim->stopped_fired;
            if (fire_stop) victim->stopped_fired = 1; /* mark before firing */
            pthread_mutex_unlock(&VOICE_LOCK);
            if (fire_stop) fire_sound(vinst, victim, FM_EVENT_CALLBACK_SOUND_STOPPED);
            voice_destroy(victim);
        } else {
            pthread_mutex_unlock(&VOICE_LOCK);
        }
    }
capdone:;
    Voice *v = calloc(1, sizeof *v);
    v->inst = inst;
    v->clip_idx = i;
    v->start_pos = start_pos;
    v->len = c->len > 0 ? c->len : (long)info.frames;
    /* A playlist region triggers the selected sample. Parallel MUITs
     * have independent tails: stock spore_pod/create advances both
     * channels beyond their 1632 and 1440 frame trigger regions. */
    if (r->playlist_shot) v->len = (long)info.frames;
    v->mix0 = mix0;
    v->channels = info.channels;
    v->dec = dec;
    v->bankname = xstrdup(c->bank);
    v->sound_name = xstrdup(info.name[0] ? info.name : "");
    v->loop = info.loop_end > info.loop_begin && info.loop_end > 0;
    v->src_frames = (long)info.frames;
    /* Pass 12: clips whose timeline window exceeds the sample loop
     * the sample to fill (991 timeline clips game-wide are loop beds
     * with len >> frames; stock loops them, native idled at EOF). */
    /* The first pass starts at the authored offset. For example,
     * digger_loop plays the last 4800 frames, then wraps to PCM 0. */
    /* A long MUIT trigger is not a loop bed. In player/damage the
     * short layer stops while the parallel one continues. */
    v->loop_fill = !r->playlist_shot && c->len > (long)info.frames - c->source_frame;
    v->fsb = c->fsb;
    v->sample = c->sample;
    v->dllpath = dll ? xstrdup(dll) : NULL;
    pthread_mutex_init(&v->lock, NULL);
    pthread_cond_init(&v->cond, NULL);
    if (virt) {
        v->virtual = 1;
        goto linked;
    }
    v->ring_cap = 48000L * 2;
    v->ring = malloc(sizeof(float) * (size_t)v->ring_cap * (size_t)info.channels);
    /* Pass 15: synchronous first-fill. A clip whose mix window ends
     * inside the first render blocks after spawn (short one-shots at
     * small timeline positions) was lost whenever the async producer
     * thread had not decoded yet: the mixer underrun-breaks and the
     * window passes forever (bench: 51 events played-but-silent).
     * Decode one producer quantum here, before the thread starts and
     * before the voice is linked; the producer continues from the
     * decoder position this leaves behind. */
    if (c->source_frame > 48000) {
        /* Long music trims must not decode seconds on the game thread. */
        v->resync_pending = 1;
        v->resync_skip = c->source_frame;
    } else {
        float prebuf[2048 * 2];
        for (long left = c->source_frame; left > 0;) {
            int got = fsb5_decoder_read(dec, prebuf, left > 2048 ? 2048 : (int)left);
            if (got <= 0) break;
            left -= got;
        }
        int r0 = fsb5_decoder_read(dec, prebuf, 2048);
        if (r0 > 0) {
            for (int i2 = 0; i2 < r0 * v->channels; i2++)
                v->ring[i2] = prebuf[i2];
            v->ring_write = r0;
        } else {
            v->eof = 1;
        }
    }
    if (pthread_create(&v->th, NULL, voice_producer, v)) {
        fsb5_decoder_close(dec), free(v->ring), free(v->bankname), free(v->sound_name), free(v->dllpath), free(v);
        return 0;
    }
    v->started = 1;
linked:
    if (r->playlist_shot && inst->playlist_end < start_pos + v->len)
        inst->playlist_end = start_pos + v->len;
    pthread_mutex_lock(&VOICE_LOCK);
    v->next = VOICES, VOICES = v;
    v->inext = (Voice *)inst->voices, inst->voices = v;
    pthread_mutex_unlock(&VOICE_LOCK);
    inst->voiced_ever = 1; /* pass 30 */
    return 1;
}

/* Voices one Start. Returns the number of voices created (0 when the
 * record has no clips or every gated-in clip failed to voice). */
static int voices_start(Obj *inst) {
    EventRec *r = inst->rec;
    if (!r || !r->nclips) return 0;
    /* Restarting an instance replaces its previous voices; their sounds
     * stop first (pass 8). */
    if (inst->started) voices_fire_stopped_pending(inst);
    voices_kill_instance(inst, 0);
    voices_reap();
    char *chosen = calloc(r->nclips, 1);
    for (int i = 0; i < r->nclips; i++)
        if (r->clips[i].group <= 0) chosen[i] = 1;
    playlist_pick(r, chosen);
    pthread_mutex_lock(&VOICE_LOCK);
    long m0 = MIX_FRAMES;
    pthread_mutex_unlock(&VOICE_LOCK);
    int voiced = 0;
    for (int i = 0; i < r->nclips; i++) {
        if (r->clips[i].layer != 0) continue; /* pass 11: sheet/scatter-managed */
        if (chosen[i] != 1) continue;
        Clip *c = &r->clips[i];
        int pass = 1;
        for (int k = 0; k < 2 && pass; k++) {
            if (!c->cond[k].present) continue;
            float val;
            if (cond_param_value(inst, r, c->cond[k].id1, c->cond[k].id2, 0, &val) &&
                (val < c->cond[k].lo || val > c->cond[k].hi)) pass = 0;
            /* Unknown parameter on this event: gate passes (v1). */
        }
        if (!pass) continue;
        {
            int sunk = voice_spawn_clip(inst, i, c->pos, m0);
            voiced += sunk;
            if (sunk && c->group > 0) lastpick_set(r, c->group, i);
        }
    }
    free(chosen);
    return voiced;
}

/* Pass 19: respawn timeline (layer-0) clips at a loop-region wrap.
 * Previous iteration's layer-0 voices are killed by the caller;
 * sheet/scatter voices are untouched. mix0 aligns windows to the
 * wrapped playhead. */
static void spawn_timeline_clips(Obj *inst, EventRec *r) {
    char *chosen = calloc(r->nclips, 1);
    for (int i = 0; i < r->nclips; i++)
        if (r->clips[i].group <= 0) chosen[i] = 1;
    playlist_pick(r, chosen);
    pthread_mutex_lock(&VOICE_LOCK);
    long m0 = MIX_FRAMES - (long)inst->pos;
    pthread_mutex_unlock(&VOICE_LOCK);
    for (int i = 0; i < r->nclips; i++) {
        if (r->clips[i].layer != 0 || chosen[i] != 1) continue;
        /* Pass 28: a retained continuous voice (loop wrap) owns its
         * clip/group site; do not spawn a second voice beside it. */
        if (voice_for_clip(inst, i)) continue;
        if (r->clips[i].group > 0) {
            int group_live = 0;
            for (int j = 0; j < r->nclips; j++)
                if (r->clips[j].group == r->clips[i].group && voice_for_clip(inst, j)) { group_live = 1; break; }
            if (group_live) continue;
        }
        Clip *c = &r->clips[i];
        int pass = 1;
        for (int k = 0; k < 2 && pass; k++) {
            if (!c->cond[k].present) continue;
            float val;
            if (cond_param_value(inst, r, c->cond[k].id1, c->cond[k].id2, 0, &val) &&
                (val < c->cond[k].lo || val > c->cond[k].hi)) pass = 0;
        }
        if (!pass) continue;
        if (voice_spawn_clip(inst, i, c->pos, m0) && c->group > 0)
            lastpick_set(r, c->group, i);
    }
    free(chosen);
}

/* Pass 11: PMLB parameter-sheet layers. Stock evaluates each sheet
 * instrument's INST-tail condition continuously on the owner's
 * parameter finalvalues: entering the range spawns the layer's
 * sound(s), leaving stops them; loop-flagged layers (generator:
 * flattened target timeline carries a TRNB track - liquid_flow)
 * retrigger on natural end while the condition holds, one-shot
 * layers (explosion family, collision/glass) play once per entry.
 * Sheet-only parents (no timeline clips) STOP themselves once no
 * voice lives and no loop layer is pending (oracle: explosion and
 * miner/death stop; liquid_flow loops forever). Conditions read
 * finals (seek-smoothed), matching the oracle sweep behaviour. */
static int conds_pass_finals(Obj *inst, ClipCond conds[2]) {
    EventRec *r = inst->rec;
    for (int k = 0; k < 2; k++) {
        if (!conds[k].present) continue;
        float v;
        if (cond_param_value(inst, r, conds[k].id1, conds[k].id2, 1, &v) &&
            (v < conds[k].lo || v > conds[k].hi)) return 0;
        /* Unknown parameter on this event: gate passes (v1). */
    }
    return 1;
}

static void voice_kill_clip(Obj *inst, int idx) {
    Voice *v = voice_for_clip(inst, idx);
    if (!v) return;
    pthread_mutex_lock(&VOICE_LOCK);
    Voice **link = &VOICES;
    while (*link && *link != v) link = &(*link)->next;
    if (*link) *link = v->next;
    Voice **il = (Voice **)&inst->voices;
    while (*il && *il != v) il = &(*il)->inext;
    if (*il) *il = v->inext;
    v->next = NULL, v->inext = NULL;
    pthread_mutex_lock(&v->lock);
    v->dead = 1, v->stop = 1;
    pthread_cond_broadcast(&v->cond);
    pthread_mutex_unlock(&v->lock);
    int fire_stop = v->played_fired && !v->stopped_fired;
    if (fire_stop) v->stopped_fired = 1; /* mark before firing */
    pthread_mutex_unlock(&VOICE_LOCK);
    if (fire_stop) fire_sound(inst, v, FM_EVENT_CALLBACK_SOUND_STOPPED);
    voice_destroy(v);
}

static void sheet_snap_deactivate(SheetSnapState *st) {
    if (!st->active) return;
    snap_unregister(st->hidden);
    free(st->states);
    free(st->hidden);
    st->states = NULL, st->hidden = NULL, st->active = 0;
}

static void sheet_detach_all(Obj *inst) {
    EventRec *r = inst->rec;
    if (!r) return;
    if (inst->sheet_on && r->nclips > 0)
        memset(inst->sheet_on, 0, (size_t)r->nclips);
    SheetSnapState *sts = (SheetSnapState *)inst->sheet_snap_st;
    if (sts)
        for (int i = 0; i < r->nsheet_snaps; i++)
            sheet_snap_deactivate(&sts[i]);
}

static int sheet_group_pick(Obj *inst, int gid) {
    EventRec *r = inst->rec;
    int last = lastpick_get(r, gid);
    int ncand = 0;
    double total = 0;
    for (int j = 0; j < r->nclips; j++) {
        Clip *c = &r->clips[j];
        if (c->layer <= 0 || c->group != gid) continue;
        if (!conds_pass_finals(inst, c->cond)) continue;
        if (c->weight > 0) ncand++;
    }
    for (int j = 0; j < r->nclips; j++) {
        Clip *c = &r->clips[j];
        if (c->layer <= 0 || c->group != gid) continue;
        if (!conds_pass_finals(inst, c->cond)) continue;
        if (c->weight > 0 && !(ncand > 1 && j == last)) total += c->weight;
    }
    if (total <= 0) {
        for (int j = 0; j < r->nclips; j++) {
            Clip *c = &r->clips[j];
            if (c->layer > 0 && c->group == gid && conds_pass_finals(inst, c->cond) &&
                !(ncand > 1 && j == last))
                return j;
        }
        for (int j = 0; j < r->nclips; j++) {
            Clip *c = &r->clips[j];
            if (c->layer > 0 && c->group == gid && conds_pass_finals(inst, c->cond))
                return j;
        }
        return -1;
    }
    double pick = sheet_prng_float() * total;
    for (int j = 0; j < r->nclips; j++) {
        Clip *c = &r->clips[j];
        if (c->layer <= 0 || c->group != gid) continue;
        if (!conds_pass_finals(inst, c->cond)) continue;
        double w = (c->weight > 0 && !(ncand > 1 && j == last)) ? c->weight : 0;
        if (pick < w) return j;
        pick -= w;
    }
    return -1;
}

static void sheet_update(Obj *inst, int from_update) {
    EventRec *r = inst->rec;
    if (!r || !inst->playing || !r->nsheet_total) return;
    if (r->nclips > 0 && !inst->sheet_on) return;
    if (r->nsheet_snaps > 0 && !inst->sheet_snap_st) return;
    pthread_mutex_lock(&VOICE_LOCK);
    long mf = MIX_FRAMES;
    pthread_mutex_unlock(&VOICE_LOCK);
    long spos = (long)inst->pos;
    /* Standalone (non-playlist) sheet clips. */
    for (int i = 0; i < r->nclips; i++) {
        Clip *c = &r->clips[i];
        if (c->layer <= 0 || c->group > 0) continue;
        int in = conds_pass_finals(inst, c->cond);
        if (in && !inst->sheet_on[i]) {
            /* The child master starts with the layer, and keeps running
             * across sample retriggers and parent timeline wraps. */
            if (c->sheet_env && inst->sheet_envs) {
                AhdsrState *s = &inst->sheet_envs[i];
                ahdsr_trigger(s, c->sheet_env, inst->mod_clock);
                inst->clip_gains[i] *= ahdsr_contrib(s->def, s->cur);
            }
            /* Only mark the layer on when a voice actually spawned: a failed
             * spawn (cap full of beds, sample load failure) left sheet_on=1
             * with no voice and, for non-loop layers, no respawn path, so the
             * layer stayed silent until the condition toggled. Retry next
             * update instead. */
            if (voice_spawn_clip(inst, i, spos, mf - spos))
                inst->sheet_on[i] = 1;
        } else if (in && inst->sheet_on[i] && c->sheet_loop && !voice_for_clip(inst, i)) {
            voice_spawn_clip(inst, i, spos, mf - spos); /* retrigger */
        } else if (!in && inst->sheet_on[i]) {
            voice_kill_clip(inst, i);
            inst->sheet_on[i] = 0;
        }
    }
    /* Playlist sheet groups: one active candidate per group site. */
    for (int i = 0; i < r->nclips; i++) {
        Clip *c = &r->clips[i];
        if (c->layer <= 0 || c->group <= 0) continue;
        int first = 1;
        for (int j = 0; j < i; j++)
            if (r->clips[j].layer > 0 && r->clips[j].group == c->group) { first = 0; break; }
        if (!first) continue;
        int gid = c->group, active = -1;
        for (int j = 0; j < r->nclips; j++)
            if (r->clips[j].layer > 0 && r->clips[j].group == gid && inst->sheet_on[j]) active = j;
        if (active >= 0 && !conds_pass_finals(inst, r->clips[active].cond)) {
            voice_kill_clip(inst, active);
            inst->sheet_on[active] = 0;
            active = -1;
        }
        if (active >= 0 && r->clips[active].sheet_loop &&
            conds_pass_finals(inst, r->clips[active].cond) &&
            !voice_for_clip(inst, active))
            voice_spawn_clip(inst, active, spos, mf - spos);
        if (active < 0) {
            int pick = sheet_group_pick(inst, gid);
            if (pick >= 0) {
                if (voice_spawn_clip(inst, pick, spos, mf - spos)) {
                    inst->sheet_on[pick] = 1;
                    lastpick_set(r, gid, pick);
                }
            }
        }
    }
    /* Snapshot sheet layers. Pass 13: layers targeting the SAME
     * snapshot on this owner share ONE registration (stock snapshot
     * activation is per-snapshot, not per-sheet-instrument: the
     * ambience event has 9 cave sheets; registering cave 9x chained
     * 9 series reverbs on the mix and blew up). The leader slot (first
     * layer for the rec) owns the registration; group active = OR of
     * member conditions. */
    SheetSnapState *sts = (SheetSnapState *)inst->sheet_snap_st;
    for (int si = 0; si < r->nsheet_snaps; si++) {
        SheetSnapDef *sd = &r->sheet_snaps[si];
        if (!sd->snap_rec) sd->snap_rec = rec_find(sd->snap_path);
        if (!sd->snap_rec) continue;
        SheetSnapState *st = &sts[si];
        int leader = 1;
        for (int j = 0; j < si; j++)
            if (r->sheet_snaps[j].snap_rec == sd->snap_rec) { leader = 0; break; }
        if (!leader) {
            if (st->active) sheet_snap_deactivate(st);
            continue;
        }
        int in = conds_pass_finals(inst, sd->cond);
        for (int j = si + 1; j < r->nsheet_snaps && !in; j++)
            if (r->sheet_snaps[j].snap_rec == sd->snap_rec)
                in = conds_pass_finals(inst, r->sheet_snaps[j].cond);
        if (in && !st->active) {
            Obj *hid = obj_new(K_INSTANCE, sd->snap_path);
            hid->rec = sd->snap_rec;
            hid->snap_env = 1.0f;
            if (sd->snap_rec->nsnap_ahdsr) {
                AhdsrDef *defs = (AhdsrDef *)sd->snap_rec->snap_ahdsr;
                st->states = calloc(sd->snap_rec->nsnap_ahdsr, sizeof(AhdsrState));
                float e = 1.0f;
                for (int k = 0; k < sd->snap_rec->nsnap_ahdsr; k++) {
                    ahdsr_trigger(&st->states[k], &defs[k], inst->mod_clock);
                    e *= ahdsr_contrib(&defs[k], st->states[k].cur);
                }
                hid->snap_env = e;
            }
            st->hidden = hid;
            st->active = 1;
            snap_register(hid);
        } else if (!in && st->active) {
            sheet_snap_deactivate(st);
        }
        if (st->active && sd->snap_rec->nsnap_ahdsr && st->states) {
            AhdsrDef *defs = (AhdsrDef *)sd->snap_rec->snap_ahdsr;
            float e = 1.0f;
            for (int k = 0; k < sd->snap_rec->nsnap_ahdsr; k++) {
                float v = ahdsr_value(&st->states[k], inst->mod_clock);
                e *= ahdsr_contrib(&defs[k], v);
            }
            st->hidden->snap_env = e;
        }
    }
    /* Sheet-only parents stop themselves when idle (oracle pass 11):
     * no live voice and no loop layer pending retrigger. */
    if (from_update && r->ntimeline == 0 && inst->started && inst->voiced_ever && !inst->releasing) {
        /* pass 30: never-voiced sheet-only parents stay alive (stock
         * keeps them while conditions can still enter via seek-smoothed
         * finals such as Distance; instant auto-stop was the native
         * explosion-at-size-45 silence) */
        int live = inst->voices != NULL;
        int pending = 0;
        if (!live) {
            for (int i = 0; i < r->nclips && !pending; i++) {
                Clip *c = &r->clips[i];
                if (c->layer <= 0 || !c->sheet_loop) continue;
                if (c->group > 0 && !inst->sheet_on[i]) continue;
                if (conds_pass_finals(inst, c->cond)) pending = 1;
            }
            for (int si = 0; si < r->nsheet_snaps && !pending; si++)
                if (sts && sts[si].active) pending = 1;
        }
        if (!live && !pending) {
            inst->playing = 0;
            voices_fire_stopped_pending(inst);
            voices_kill_instance(inst, 0);
            sheet_detach_all(inst);
            snap_unregister(inst);
            fire(inst, FM_EVENT_CALLBACK_STOPPED, NULL);
        }
    }
}

/* Pass 11 scatterer spawning (oracle-pinned timing, pass 11):
 * first child spawns at Start; subsequent spawns every
 * uniform[minint,maxint] DSP seconds, each expiry gated by prob
 * percent. This is the air_whoosh churn mechanism (interval
 * 0.052-0.074 s ~ 16 spawns/s) and the menu/main + ambience
 * one-shot layers. Picks use the isolated sheet PRNG stream. */
static void scatter_update(Obj *inst, int initial) {
    EventRec *r = inst->rec;
    if (!r || !inst->playing || !r->nscats || !inst->scat_st) return;
    ScatterState *sts = (ScatterState *)inst->scat_st;
    pthread_mutex_lock(&VOICE_LOCK);
    long mf = MIX_FRAMES;
    pthread_mutex_unlock(&VOICE_LOCK);
    long spos = (long)inst->pos;
    for (int si = 0; si < r->nscats; si++) {
        ScatterDef *sd = &r->scats[si];
        if (inst->pos < (double)sd->pos || inst->pos >= (double)(sd->pos + sd->len)) {
            sts[si].next_spawn = DSP_SEC; /* ready when window re-enters */
            continue;
        }
        if (!initial && DSP_SEC < sts[si].next_spawn) continue;
        /* Pass 28 scatter cadence: deadlines accumulate from the prior
         * deadline (not from now), with catch-up when a coarse Update
         * (bench 4096-frame blocks = 85 ms) spans several expiries of a
         * 46-72 ms scatterer. Each expiry draws its own probability
         * gate and interval; a long stall resyncs instead of bursting. */
        for (int expiry = 0; expiry < 16; expiry++) {
        /* Key22 spawn-rate factor (pass 11): curve(driver finalvalue)
         * clamped [0,1] scales the probability; absent = 1. */
        float factor = 1.0f;
        if (sd->k22_curv && sd->k22_param >= 0 && inst->finals) {
            factor = curv_eval_f((CurvRecR *)sd->k22_curv, inst->finals[sd->k22_param]);
            if (factor < 0.0f) factor = 0.0f;
            if (factor > 1.0f) factor = 1.0f;
        }
        float peff = sd->prob * factor;
        if (initial && sd->k22_curv && factor <= 0.0f) {
            /* gated off at Start (e.g. ambience biome param = 0) */
        } else if (!initial && peff < 100.0f && sheet_prng_float() * 100.0f >= peff) {
            /* probability gate closed this expiry */
        } else {
            int scat_last = lastpick_get(r, -sd->idx);
            int scat_ncand = 0;
            for (int j = 0; j < r->nclips; j++)
                if (r->clips[j].layer == -sd->idx && r->clips[j].weight > 0) scat_ncand++;
            double total = 0;
            for (int j = 0; j < r->nclips; j++) {
                Clip *c = &r->clips[j];
                if (c->layer == -sd->idx && c->weight > 0 && !(scat_ncand > 1 && j == scat_last)) total += c->weight;
            }
            int pick = -1;
            if (total > 0) {
                double want = sheet_prng_float() * total;
                for (int j = 0; j < r->nclips; j++) {
                    Clip *c = &r->clips[j];
                    if (c->layer != -sd->idx || c->weight <= 0) continue;
                    if (scat_ncand > 1 && j == scat_last) continue;
                    if (want < c->weight) { pick = j; break; }
                    want -= c->weight;
                }
            }
            if (pick < 0)
                for (int j = 0; j < r->nclips; j++)
                    if (r->clips[j].layer == -sd->idx && !(scat_ncand > 1 && j == scat_last)) { pick = j; break; }
            if (pick < 0)
                for (int j = 0; j < r->nclips; j++)
                    if (r->clips[j].layer == -sd->idx) { pick = j; break; }
            if (pick >= 0 && voice_spawn_clip(inst, pick, spos, mf - spos))
                lastpick_set(r, -sd->idx, pick);
        }
        double span = sd->maxint > sd->minint ? (double)(sd->maxint - sd->minint) : 0.0;
        double iv = (double)sd->minint + span * sheet_prng_float();
        if (initial) sts[si].next_spawn = DSP_SEC + iv;
        else sts[si].next_spawn += iv;
        if (initial || DSP_SEC < sts[si].next_spawn) break;
        if (sts[si].next_spawn <= DSP_SEC - 1.0) { sts[si].next_spawn = DSP_SEC + iv; break; }
        }
    }
}

/* Pass 37: start a claimed virtual voice's producer (ring + prefill +
 * thread), mirroring the spawn-time first-fill.
 * Pass 60: returns 1 on published success, 0 on failure (virtual stays
 * set; reap clears the promoting claim and retries next reap). The
 * voice is claimed via v->promoting (reap-set under VOICE_LOCK) and
 * stays virtual during seek/prime: render skips a claimed voice
 * entirely (no consumption, no advance; pass 61) instead of reading
 * stale ring audio or the unpublished prime. src_base is rebased
 * to the frozen src_pos under the voice lock so ring slot 0 is the
 * just-primed frame (the backward-seek rebase at ei_setpos). virtual
 * clears only after the ring is primed and the producer exists. */
static int voice_promote(Voice *v) {
    if (v->demoted) {
        /* Pass 46 v3: reopen decoder and seek to the silently-advanced
         * source position (loop beds wrap), reset ring, restart producer.
         * On failure stay virtual/demoted for the next reap retry. */
        Obj *inst2 = v->inst;
        if (!inst2 || !inst2->rec || v->clip_idx < 0 || v->clip_idx >= inst2->rec->nclips) return 0;
        Clip *c = &inst2->rec->clips[v->clip_idx];
        pthread_mutex_lock(&v->lock);
        long spos0 = (long)floor(v->src_pos);
        v->src_base = spos0;
        v->ring_read = 0;
        v->ring_write = 0;
        v->eof = 0;
        pthread_mutex_unlock(&v->lock);
        if (v->dec) { fsb5_decoder_close(v->dec); v->dec = NULL; }
        Fsb5Bank *b = v->bankname ? bank_lookup(v->bankname) : NULL;
        char err2[128] = {0};
        if (b) v->dec = fsb5_decoder_open(b, v->fsb, v->sample, v->dllpath, err2, sizeof err2);
        if (!v->dec) return 0;
        long skip = c->source_frame + spos0;
        if (v->loop_fill && v->src_frames > 0) skip = c->source_frame + (spos0 % v->src_frames);
        float prebuf[2048 * 2];
        int bad = 0;
        for (long left = skip; left > 0;) {
            int got = fsb5_decoder_read(v->dec, prebuf, left > 2048 ? 2048 : (int)left);
            if (got <= 0) { bad = 1; break; }
            left -= got;
        }
        if (bad) return 0;
        int r0 = fsb5_decoder_read(v->dec, prebuf, 2048);
        pthread_mutex_lock(&v->lock);
        if (r0 > 0) {
            for (int i2 = 0; i2 < r0 * v->channels; i2++)
                v->ring[i2] = prebuf[i2];
            v->ring_write = r0;
        } else {
            v->eof = 1;
        }
        pthread_mutex_unlock(&v->lock);
        if (pthread_create(&v->th, NULL, voice_producer, v)) {
            pthread_mutex_lock(&v->lock);
            v->ring_write = 0;
            pthread_mutex_unlock(&v->lock);
            return 0;
        }
        pthread_mutex_lock(&VOICE_LOCK);
        pthread_mutex_lock(&v->lock);
        v->started = 1;
        v->demoted = 0;
        v->virtual = 0; /* publish only now: primed + producer running */
        pthread_mutex_unlock(&v->lock);
        pthread_mutex_unlock(&VOICE_LOCK);
        return 1;
    }
    Obj *inst = v->inst;
    if (!inst || !inst->rec || v->clip_idx < 0 || v->clip_idx >= inst->rec->nclips) return 0;
    Clip *c = &inst->rec->clips[v->clip_idx];
    if (!v->ring) {
        v->ring_cap = 48000L * 2;
        v->ring = malloc(sizeof(float) * (size_t)v->ring_cap * (size_t)v->channels);
        if (!v->ring) return 0; /* virtual stays set: retry next reap */
    }
    /* Fresh decoder per attempt so a failed first attempt retries
     * cleanly (position never depends on the spawn-time decoder). */
    if (v->dec) { fsb5_decoder_close(v->dec); v->dec = NULL; }
    { Fsb5Bank *b = v->bankname ? bank_lookup(v->bankname) : NULL;
      char err3[128] = {0};
      if (b) v->dec = fsb5_decoder_open(b, v->fsb, v->sample, v->dllpath, err3, sizeof err3); }
    if (!v->dec) return 0;
    Fsb5Decoder *dec = v->dec;
    /* Freeze + rebase like the demoted path: the prime starts at the
     * silently-advanced position, so resumed content is unchanged
     * but the underrun stall against the old ring origin is gone. */
    pthread_mutex_lock(&v->lock);
    long spos1 = v->src_init ? (long)floor(v->src_pos) : 0;
    v->src_base = spos1;
    v->ring_read = 0;
    v->ring_write = 0;
    v->eof = 0;
    pthread_mutex_unlock(&v->lock);
    long skip1 = c->source_frame + spos1;
    if (v->loop_fill && v->src_frames > 0) skip1 = c->source_frame + (spos1 % v->src_frames);
    if (c->source_frame > 48000) {
        pthread_mutex_lock(&v->lock);
        v->resync_pending = 1;
        v->resync_skip = skip1;
        pthread_mutex_unlock(&v->lock);
    } else {
        float prebuf[2048 * 2];
        for (long left = skip1; left > 0;) {
            int got = fsb5_decoder_read(dec, prebuf, left > 2048 ? 2048 : (int)left);
            if (got <= 0) break;
            left -= got;
        }
        int r0 = fsb5_decoder_read(dec, prebuf, 2048);
        pthread_mutex_lock(&v->lock);
        if (r0 > 0) {
            for (int i2 = 0; i2 < r0 * v->channels; i2++)
                v->ring[i2] = prebuf[i2];
            v->ring_write = r0;
        } else {
            v->eof = 1;
        }
        pthread_mutex_unlock(&v->lock);
    }
    if (pthread_create(&v->th, NULL, voice_producer, v)) {
        pthread_mutex_lock(&v->lock);
        v->ring_write = 0;
        v->resync_pending = 0;
        pthread_mutex_unlock(&v->lock);
        return 0; /* virtual stays set: retry next reap */
    }
    pthread_mutex_lock(&VOICE_LOCK);
    pthread_mutex_lock(&v->lock);
    v->started = 1;
    v->virtual = 0; /* publish only now: primed + producer running */
    pthread_mutex_unlock(&v->lock);
    pthread_mutex_unlock(&VOICE_LOCK);
    return 1;
}

static void voices_reap(void) {
    Voice *dead = NULL;
    pthread_mutex_lock(&VOICE_LOCK);
    long mf = MIX_FRAMES;
    Voice **link = &VOICES;
    while (*link) {
        Voice *v = *link;
        int finished = v->dead && !v->promoting; /* pass 60: never destroy mid-promotion */
        if (!finished && v->virtual && !v->promoting) {
            /* Pass 37: a virtual voice ends with its timeline window
             * (PLAYED/STOPPED already fire by instance position). */
            if (v->inst && v->inst->pos >= (double)(v->start_pos + v->len)) finished = 1;
        }
        if (!finished && !v->promoting) {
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
        voice_destroy(v);
    }
    /* Pass 37: promote oldest virtual voices into freed real slots.
     * Pass 60: claim via promoting (virtual stays set until the voice
     * is primed and its producer runs; see voice_promote). */
    for (;;) {
        Voice *cand = NULL;
        pthread_mutex_lock(&VOICE_LOCK);
        if (voice_real_count_locked() >= voice_cap()) { pthread_mutex_unlock(&VOICE_LOCK); break; }
        for (Voice *v = VOICES; v; v = v->next)
            if (!v->dead && v->virtual && !v->promoting) cand = v; /* list is newest-first: last match is oldest */
        if (!cand) { pthread_mutex_unlock(&VOICE_LOCK); break; }
        cand->promoting = 1; /* claim under lock; promotion runs unlocked */
        pthread_mutex_unlock(&VOICE_LOCK);
        int ok = voice_promote(cand);
        pthread_mutex_lock(&VOICE_LOCK);
        cand->promoting = 0;
        pthread_mutex_unlock(&VOICE_LOCK);
        if (!ok) break; /* promote failed: retry next reap (no spin) */
    }
}

/* ------------------------------------------------------------------ */
/* Master-bus snapshot DSP stage (pass 8)                              */
/*                                                                     */
/* Snapshot u>=1000 entries in the banks target master-bus effects     */
/* (SFXREVERB on hills/snowcave/vault/cave, ECHO/FLANGE/CHORUS on      */
/* drugged, MULTIBAND_EQ on cave). The mixer sums voices directly, so  */
/* these apply as a stage on the summed mix per render block, with     */
/* persistent state. Wet paths scale by the owning snapshot's          */
/* envelope (snap_env); EQ gains apply unscaled. This is the           */
/* snapshot-driven half of the bus effect chains; the static master   */
/* chain (bus:/) applies in mx_static_master below; per-bus static     */
/* chains (PAN aside from min/max, bus EQ) remain unimplemented.       */
/* (see docs/AUDIO-POC.md pass 8). Approximations: reverb early/late   */
/* delays and HF shelf params are ignored (Schroeder combs only);      */
/* flange depth <1 reads as depth*10 ms.                              */
/* ------------------------------------------------------------------ */

enum { MX_REVERB = 19, MX_ECHO = 6, MX_FLANGE = 8, MX_CHORUS = 14, MX_MBEQ = 36 };

/* Pass 13: DSP state is PER-EFFECT (SnapFxDef.state), never shared:
 * the previous process-global REV/RAP/ECHO/EQST state let chained
 * snapshot reverbs fight over one feedback buffer set, resonant
 * blowup to Inf/NaN in ~2 s at ambience-max, and the poisoned
 * state then NaN'd every subsequent mix in the process. */
typedef struct { float buf[2][4][2048]; int idx[4]; float fs[2][4]; float apbuf[2][2][1024]; int apidx[2]; } RevState;
typedef struct { float *buf; long cap, idx; } EchoState;
typedef struct { float x1, x2, y1, y2; } BqState;
typedef struct { BqState bq[5][2][4]; } EqState;
typedef struct { float *buf; long cap, idx; double phase; } ModDlyState;
static ModDlyState FLNG, CHOR;

static float rev_allpass(RevState *st, int ch, int ap, float in, float fb) {
    long ix = st->apidx[ap];
    float out = -in + st->apbuf[ch][ap][ix];
    st->apbuf[ch][ap][ix] = in + out * fb;
    return out;
}
static void mx_reverb(RevState *st, float *out, int frames, float *p, float env, int parallel) {
    static const int combd[4] = {1215, 1293, 1391, 1476}; /* 44.1k primes scaled */
    float decay_s = p[0] > 10.0f ? p[0] * 0.001f : 2.0f;
    float damp = 0.5f - 0.004f * p[6]; /* density % -> comb damping */
    if (damp < 0.05f) damp = 0.05f;
    if (damp > 0.9f) damp = 0.9f;
    float wet = db2lin(p[11]) * env, dry = db2lin(p[12]);
    for (int i = 0; i < frames; i++) {
        int base = st->idx[0];
        for (int ch = 0; ch < 2; ch++) {
            float in = out[i * 2 + ch];
            float w = 0;
            for (int c = 0; c < 4; c++) {
                /* exponent 2.0 (not 3.0): the per-pass damping filter
                 * eats roughly another third of the decay (measured
                 * pass 8: RT60 ~0.84 s at exponent 3.0 for 1.5 s nominal) */
                float fb = powf(10.0f, -2.0f * (combd[c] / 48000.0f) / decay_s);
                if (!(fb < 0.92f)) fb = 0.92f; /* stability margin; also catches inf/nan decay */
                int rd = (base - combd[c]) & 2047;
                float co = st->buf[ch][c][rd];
                float f = co * (1.0f - damp) + st->fs[ch][c] * damp;
                st->fs[ch][c] = f;
                st->buf[ch][c][base] = in + f * fb;
                w += co;
            }
            w *= 0.25f;
            w = rev_allpass(st, ch, 0, w, 0.5f);
            w = rev_allpass(st, ch, 1, w, 0.5f);
            out[i * 2 + ch] = parallel ? in + w * wet : in * dry + w * wet;
        }
        st->idx[0] = (base + 1) & 2047;
        st->apidx[0] = (st->apidx[0] + 1) & 1023;
        st->apidx[1] = st->apidx[0];
    }
}
static void mx_echo(EchoState *st, float *out, int frames, float *p, float env, int parallel) {
    if (!st->buf) { st->cap = 96000; st->buf = calloc((size_t)st->cap * 2, sizeof(float)); }
    long dframes = (long)(p[0] * 48.0f);
    if (dframes < 1) dframes = 1;
    if (dframes > st->cap) dframes = st->cap;
    float fb = fabsf(p[1]) > 1.0f ? p[1] * 0.01f : p[1];
    if (fb > 0.95f) fb = 0.95f;
    if (fb < -0.95f) fb = -0.95f;
    float dry = db2lin(p[2]), wet = db2lin(p[3]) * env;
    for (int i = 0; i < frames; i++) {
        long rd = (st->idx - dframes) % st->cap;
        if (rd < 0) rd += st->cap;
        for (int ch = 0; ch < 2; ch++) {
            float in = out[i * 2 + ch];
            float d = st->buf[rd * 2 + ch];
            st->buf[st->idx * 2 + ch] = in + d * fb;
            out[i * 2 + ch] = parallel ? in + d * wet : in * dry + d * wet;
        }
        st->idx = (st->idx + 1) % st->cap;
    }
}
static void mx_moddly(ModDlyState *s, float *out, int frames, float mixfrac, float depth_ms, float rate_hz, float env, int parallel) {
    if (!s->buf) { s->cap = 24000; s->buf = calloc((size_t)s->cap * 2, sizeof(float)); }
    float wet = mixfrac * env;
    double phinc = 2.0 * 3.141592653589793 * rate_hz / 48000.0;
    for (int i = 0; i < frames; i++) {
        double depth = depth_ms * 48.0;
        double d = 240.0 + depth * (0.5 + 0.5 * sin(s->phase)); /* base 5ms */
        long di = (long)d;
        if (di < 1) di = 1;
        if (di > s->cap - 1) di = s->cap - 1;
        long rd = (s->idx - di) % s->cap;
        if (rd < 0) rd += s->cap;
        for (int ch = 0; ch < 2; ch++) {
            float in = out[i * 2 + ch];
            float dv = s->buf[rd * 2 + ch];
            s->buf[s->idx * 2 + ch] = in;
            out[i * 2 + ch] = parallel ? in + dv * wet : in * (1.0f - wet) + dv * wet;
        }
        s->idx = (s->idx + 1) % s->cap;
        s->phase += phinc;
        if (s->phase > 6.283185307179586) s->phase -= 6.283185307179586;
    }
}
static void biquad(float *out1, BqState *s, float x, float b0, float b1, float b2, float a1, float a2) {
    float y = b0 * x + b1 * s->x1 + b2 * s->x2 - a1 * s->y1 - a2 * s->y2;
    s->x2 = s->x1; s->x1 = x;
    s->y2 = s->y1; s->y1 = y;
    *out1 = y;
}
static void mx_mbeq(EqState *eq, float *out, int frames, float *p) {
    for (int i = 0; i < frames; i++) {
        for (int ch = 0; ch < 2; ch++) {
            float x = out[i * 2 + ch];
            for (int band = 0; band < 5; band++) {
                float ft = p[band * 4], fq = p[band * 4 + 1], qq = p[band * 4 + 2], gn = p[band * 4 + 3];
                if (ft < 0.5f || fq < 20.0f) continue;
                float w0 = 2.0f * 3.141592653589793f * fq / 48000.0f;
                float cw = cosf(w0), sw = sinf(w0);
                float alpha = sw / (2.0f * (qq > 0.01f ? qq : 0.01f));
                float A = powf(10.0f, gn / 40.0f);
                float b0 = 1, b1 = 0, b2 = 0, a0 = 1, a1 = 0, a2 = 0;
                int stages = 1;
                int t = (int)(ft + 0.5f);
                if (t == 1 || t == 2 || t == 3) { /* lowpass 12/24/48 */
                    b0 = (1 - cw) * 0.5f; b1 = 1 - cw; b2 = (1 - cw) * 0.5f;
                    a0 = 1 + cw; a1 = -2 * cw; a2 = 1 - cw;
                    stages = t == 1 ? 1 : (t == 2 ? 2 : 4);
                } else if (t == 4 || t == 5 || t == 6) { /* highpass */
                    b0 = (1 + cw) * 0.5f; b1 = -(1 + cw); b2 = (1 + cw) * 0.5f;
                    a0 = 1 + cw; a1 = -2 * cw; a2 = 1 - cw;
                    stages = t == 4 ? 1 : (t == 5 ? 2 : 4);
                } else if (t == 7) { /* lowshelf */
                    float sq = 2 * sqrtf(A) * alpha;
                    b0 = A * ((A + 1) - (A - 1) * cw + sq);
                    b1 = 2 * A * ((A - 1) - (A + 1) * cw);
                    b2 = A * ((A + 1) - (A - 1) * cw - sq);
                    a0 = (A + 1) + (A - 1) * cw + sq;
                    a1 = -2 * ((A - 1) + (A + 1) * cw);
                    a2 = (A + 1) + (A - 1) * cw - sq;
                } else if (t == 8) { /* highshelf */
                    float sq = 2 * sqrtf(A) * alpha;
                    b0 = A * ((A + 1) + (A - 1) * cw + sq);
                    b1 = -2 * A * ((A - 1) + (A + 1) * cw);
                    b2 = A * ((A + 1) + (A - 1) * cw - sq);
                    a0 = (A + 1) - (A - 1) * cw + sq;
                    a1 = 2 * ((A - 1) - (A + 1) * cw);
                    a2 = (A + 1) - (A - 1) * cw - sq;
                } else if (t == 9) { /* peaking */
                    b0 = 1 + alpha * A; b1 = -2 * cw; b2 = 1 - alpha * A;
                    a0 = 1 + alpha / A; a1 = -2 * cw; a2 = 1 - alpha / A;
                } else if (t == 10) { /* bandpass */
                    b0 = alpha; b1 = 0; b2 = -alpha; a0 = 1 + alpha; a1 = -2 * cw; a2 = 1 - alpha;
                } else if (t == 11) { /* notch */
                    b0 = 1; b1 = -2 * cw; b2 = 1; a0 = 1 + alpha; a1 = -2 * cw; a2 = 1 - alpha;
                } else if (t == 12) { /* allpass */
                    b0 = 1 - alpha; b1 = -2 * cw; b2 = 1 + alpha;
                    a0 = 1 + alpha; a1 = -2 * cw; a2 = 1 - alpha;
                } else {
                    continue;
                }
                if (a0 == 0.0f || !isfinite(a0)) continue;
                for (int st = 0; st < stages; st++)
                    biquad(&x, &eq->bq[band][ch][st], x, b0 / a0, b1 / a0, b2 / a0, a1 / a0, a2 / a0);
            }
            out[i * 2 + ch] = x;
        }
    }
}

static void mx_master_stage(float *out, int frames, int reverb_pass) {
    for (SnapActive *s = SNAPS; s; s = s->next) {
        if (!s->inst) continue;
        SnapFxDef *fxs = (SnapFxDef *)s->rec->fxs;
        float env = s->inst->snap_env;
        for (int i = 0; i < s->rec->nfxs; i++) {
            SnapFxDef *fx = &fxs[i];
            if (!fx->bus_path) continue;
            /* Mix the ambient return after the world reverb returns.
             * It does not feed them back; individual ambient GBUS sends
             * are not modelled yet. */
            int parallel = strcmp(fx->bus_path, "bus:/") != 0;
            if ((parallel && fx->type == MX_REVERB) != reverb_pass) continue;
            float *p = fx->params;
            /* Pass 13: state lives in the per-registration pool, never
             * on the shared SnapFxDef (duplicate registrations of the
             * same snapshot must not share feedback buffers). */
            void **state_slot = NULL;
            if (s->rec->nfxs > 0) {
                if (!s->fx_states) {
                    s->fx_states = calloc((size_t)s->rec->nfxs, sizeof(void *));
                    s->nfx_states = s->rec->nfxs;
                }
                if (i < s->nfx_states) state_slot = &s->fx_states[i];
            }
            if (fx->type == MX_REVERB && fx->nparams > 12) {
                if (state_slot && !*state_slot) *state_slot = calloc(1, sizeof(RevState));
                if (state_slot) mx_reverb((RevState *)*state_slot, out, frames, p, env, parallel);
            }
            else if (fx->type == MX_ECHO && fx->nparams > 3) {
                if (state_slot && !*state_slot) *state_slot = calloc(1, sizeof(EchoState));
                if (state_slot) mx_echo((EchoState *)*state_slot, out, frames, p, env, parallel);
            }
            else if (fx->type == MX_FLANGE && fx->nparams > 2)
                mx_moddly(&FLNG, out, frames, p[0] * 0.01f, p[1] < 1.0f ? p[1] * 10.0f : p[1], p[2], env, parallel);
            else if (fx->type == MX_CHORUS && fx->nparams > 2)
                mx_moddly(&CHOR, out, frames, p[0] * 0.01f, p[2], p[1], env, parallel);
            else if (fx->type == MX_MBEQ && fx->nparams > 19 && !parallel) {
                if (state_slot && !*state_slot) *state_slot = calloc(1, sizeof(EqState));
                if (state_slot) mx_mbeq((EqState *)*state_slot, out, frames, p);
            }
            /* other types: resolved but not applied (documented scope) */
        }
    }
}

/* Two stages of power smoothing approximate the delayed attack and
 * release measured with stock steps. The master detects each channel
 * independently; the linked SFX group supplies summed stereo power. */
static float comp_gain(CompState *s, const CompSettings *c, float x) {
    if (!isfinite(x)) return 0;
    s->power += (x - s->power) * (x > s->power ? c->attack : c->release);
    s->envelope += (s->power - s->envelope) * (s->power > s->envelope ? c->attack : c->release);
    if (s->power < 1e-30f) s->power = 0;
    if (s->envelope < 1e-30f) s->envelope = 0;
    if (s->envelope <= c->threshold2) return c->makeup;
    return c->makeup * powf(s->envelope / c->threshold2, c->exponent);
}

/* Active master chain: 17 kHz lowpass, +10 dB, -5 dB compressor,
 * +8 dB, -1.3 dB limiter. The -14 dB compressor is bypassed. */
enum { MX2_FADER = 7, MX2_LIMITER = 11, MX2_COMPRESSOR = 18, MX2_LOWPASS_SIMPLE = 20 };
typedef struct { float lp[16][2]; float lp2[16][2]; CompState comp[16][2]; float lim_gain[16][2]; } MasterState; /* pass 30: lp2 second cascade pole */
static MasterState MAST;
static void mx_static_master(float *out, int frames) {
    for (int fi = 0; fi < NMASTERFX; fi++) {
        MasterFxR *fx = &MASTERFX[fi];
        float *p = fx->vals;
        int slot = fi < 16 ? fi : 15;
        if (fx->type == MX2_LOWPASS_SIMPLE && fx->nvals >= 1) {
            float a = lp_simple_alpha(p[0]);
            if (a < 0.0f) a = 0.0f;
            if (a > 1.0f) a = 1.0f;
            for (int i = 0; i < frames; i++)
                for (int ch = 0; ch < 2; ch++) {
                    float x = out[i * 2 + ch];
                    float y = MAST.lp[slot][ch] + a * (x - MAST.lp[slot][ch]);
                    MAST.lp[slot][ch] = y;
                    float y2 = MAST.lp2[slot][ch] + a * (y - MAST.lp2[slot][ch]);
                    MAST.lp2[slot][ch] = y2;
                    out[i * 2 + ch] = y2;
                }
        } else if (fx->type == MX2_FADER && fx->nvals >= 1) {
            float g = db2lin(p[0]); /* gain, dB */
            for (long i = 0; i < (long)frames * 2; i++) out[i] *= g;
        } else if (fx->type == MX2_COMPRESSOR && fx->nvals >= 5) {
            if (p[1] <= 1 || p[2] <= 0 || p[3] <= 0) continue;
            CompSettings c = comp_settings(p);
            for (int i = 0; i < frames; i++)
                for (int ch = 0; ch < 2; ch++) {
                    float x = out[i * 2 + ch];
                    out[i * 2 + ch] = x * comp_gain(&MAST.comp[slot][ch], &c, x * x);
                }
        } else if (fx->type == MX2_LIMITER && fx->nvals >= 3) {
            float rel_a = (float)exp(-1.0 / ((p[0] * 0.001) * 48000.0));
            float ceil_lin = db2lin(p[1]);
            float pregain = db2lin(p[2]); /* maximizer gain (0 = none) */
            int linked = fx->nvals >= 4 && p[3] > 0.5f;
            for (int i = 0; i < frames; i++) {
                float pk0 = fabsf(out[i * 2]) * pregain;
                float pk1 = fabsf(out[i * 2 + 1]) * pregain;
                float pk = linked ? (pk0 > pk1 ? pk0 : pk1) : 0.0f;
                for (int ch = 0; ch < 2; ch++) {
                    float pkh = linked ? pk : (ch ? pk1 : pk0);
                    float want = 1.0f;
                    if (pkh > ceil_lin && pkh > 0.0f) want = ceil_lin / pkh;
                    float g = MAST.lim_gain[slot][ch];
                    if (want < g) g = want; /* instant attack */
                    else g += (1.0f - rel_a) * (want - g);
                    if (!(g > 0.0f) || !isfinite(g)) g = 1.0f;
                    MAST.lim_gain[slot][ch] = g;
                    out[i * 2 + ch] *= pregain * g;
                }
            }
        }
        /* other master types (loudness meter etc.): no audio effect */
    }
}

static void snap_active_dispose(SnapActive *s) {
    if (!s || !s->fx_states) return;
    SnapFxDef *fxs = (SnapFxDef *)s->rec->fxs;
    for (int i = 0; i < s->nfx_states && i < s->rec->nfxs; i++) {
        void *st = s->fx_states[i];
        if (!st) continue;
        if (fxs && fxs[i].type == MX_ECHO) free(((EchoState *)st)->buf);
        free(st);
    }
    free(s->fx_states);
    s->fx_states = NULL;
    s->nfx_states = 0;
}

static void wav_dump(const float *out, int frames);

/* Pass 16 gain telemetry (NOITAFORGE_NATIVE_DEBUG_GAIN=1): per-second
 * minima of the voice gain chain, to identify which factor collapses
 * during live-only silence that offline repro cannot reproduce. */
static int GAIN_DEBUG_ON = -1;
static long GAIN_LAST_SEC = -1;
static float GAIN_MIN_TOT = 1e30f, GAIN_MIN_BUSCTRL = 1e30f, GAIN_MIN_BUSF = 1e30f, GAIN_MIN_SNAPF = 1e30f;
static int GAIN_VOICES, GAIN_LP_TINY;
static char GAIN_MIN_SNAPBUS[64];
static struct { EventRec *rec; float minbus; int voices; double sumabs; } GAIN_EV[256];
static double LVL_ACC;
static float LVL_PEAK;
static long LVL_LAST_SEC = -1;
static int GAIN_EV_N;

/* Linked detector: stock's opposite-polarity step and equal dual-mono
 * step have the same reduction. Two smoothed power stages approximate
 * the measured attack and release, including the delayed onset. */
enum { SFX_FRAMES = 48000 };
static float SFX_BUFFER[SFX_FRAMES * 2]; /* protected by VOICE_LOCK */
static float AMBIENT_BUFFER[SFX_FRAMES * 2];
static void mix_sfx(float *out, int frames, float volume) {
    for (int i = 0; i < frames * 2; i += 2) {
        float l = SFX_BUFFER[i], r = SFX_BUFFER[i + 1];
        float x = l * l + r * r;
        if (!isfinite(x)) continue;
        float gain = volume * comp_gain(&SFX_STATE, &SFX_COMP, x);
        out[i] += gain * l;
        out[i + 1] += gain * r;
    }
}

/*
 * Mix frames of 48 kHz stereo float32 into out (zeroed first). Offline
 * harnesses call this directly; the AUHAL callback calls it from the
 * render thread. Returns frames mixed.
 */
static float rolloff_gain(float mind, float maxd, int rolloff, double d); /* pass 28, def. near inst_gain_estimate */
int fmod_native_render(float *out, int frames) {
    if (!out || frames <= 0) return 0;
    if (frames > SFX_FRAMES) {
        for (int done = 0; done < frames; ) {
            int n = frames - done > SFX_FRAMES ? SFX_FRAMES : frames - done;
            fmod_native_render(out + 2L * done, n);
            done += n;
        }
        return frames;
    }
    memset(out, 0, sizeof(float) * (size_t)frames * 2);
    pthread_mutex_lock(&VOICE_LOCK);
    int compress = SFX_COMP.threshold2 > 0;
    float sfx_volume = MASTER_VOLUME * WORLD_RETURN_VOLUME;
    int lowpass_paused = LOWPASS_RETURN_PAUSED;
    int have_ambient = 0;
    if (compress) memset(SFX_BUFFER, 0, sizeof(float) * (size_t)frames * 2);
    long g0 = MIX_FRAMES;
    for (Voice *v = VOICES; v; v = v->next) {
        Obj *inst = v->inst;
        if (v->dead || !inst || (!inst->playing && !inst->releasing) || inst->paused) continue; /* pass 37: virtuals silent; pass 46: advance below */
        float busf = bus_gain_for(inst->rec);
        const char *path = inst->rec ? inst->rec->bus_path : NULL;
        int ambient = path && !strcmp(path, "bus:/ambient");
        /* Center mono inputs at equal power and preserve stereo beds. */
        if (v->channels == 1 && path && (ambient || !strcmp(path, "bus:/Ui"))) busf *= 0.70710678f;
        int sfx = compress && path && !strcmp(path, "bus:/game_sfx");
        float gain = inst->volume * (sfx ? 1 : MASTER_VOLUME) * busf * inst->ahdsr_gain;
        if (inst->clip_gains && inst->rec && v->clip_idx >= 0 && v->clip_idx < inst->rec->nclips)
            gain *= inst->clip_gains[v->clip_idx];
        if (inst->rec && v->clip_idx >= 0 && v->clip_idx < inst->rec->nclips)
            gain *= inst->rec->clips[v->clip_idx].clip_gain_lin;
        if (inst->rec && v->clip_idx >= 0 && v->clip_idx < inst->rec->nclips)
            gain *= inst->rec->clips[v->clip_idx].busgain_lin; /* pass 20: GBUS pair chain */
        /* Pass 19: 3D distance attenuation. Pass 28: the rolloff curve
         * is per-event (PAN type): stock probes show the old linear
         * assumption was up to +12 dB hot at mid distances for the 486
         * inverse-tapered events (collision/rock family) while the
         * isolated bench at the origin cannot see any curve. */
        {
            int has_sp = inst->rec && v->clip_idx >= 0 && v->clip_idx < inst->rec->nclips &&
                         inst->rec->clips[v->clip_idx].has_sp;
            if (inst->rec && (inst->rec->max_dist > 0.0f || has_sp)) {
                double dx = inst->pos3d[0] - LISTENER_POS[0];
                double dy = inst->pos3d[1] - LISTENER_POS[1];
                double dz = inst->pos3d[2] - LISTENER_POS[2];
                double d = sqrt(dx * dx + dy * dy + dz * dz);
                gain *= rolloff_gain(inst->rec->min_dist, inst->rec->max_dist, inst->rec->rolloff, d);
                /* Pass 50: sheet-master MBUS PAN stage (subgroup rolloff). */
                if (has_sp) {
                    Clip *spc = &inst->rec->clips[v->clip_idx];
                    gain *= rolloff_gain(spc->sp_min, spc->sp_max, spc->sp_rolloff, d);
                }
            }
        }
        float send = lowpass_paused ? 0 : gain * inst->send_gain;
        /* Pass 37: mono game_sfx dry feeds are NOT equal-power attenuated.
         * Stock duplication is equal-gain (dualprobe witnesses: explosion
         * sizes 5/8 improve -5.07->-2.26 / -7.43->-4.42 dB with the factor
         * removed, stereo sizes unchanged; solo-layer unit). The ambient/Ui
         * busf factor above (3422) is a separate measured path, untouched. */
        float alpha = inst->rec ? inst->rec->send_alpha : 0.0f;
        gain *= (inst->rec ? inst->rec->bus_gain_lin : 1.0f) * inst->busctrl_gain;
        int gain_ei = -1;
        if (GAIN_DEBUG_ON != 0) {
            if (GAIN_DEBUG_ON < 0) GAIN_DEBUG_ON = getenv("NOITAFORGE_NATIVE_DEBUG_GAIN") ? 1 : 0;
            if (GAIN_DEBUG_ON) {
                GAIN_VOICES++;
                if (gain < GAIN_MIN_TOT) GAIN_MIN_TOT = gain;
                if (inst->busctrl_gain < GAIN_MIN_BUSCTRL) GAIN_MIN_BUSCTRL = inst->busctrl_gain;
                if (busf < GAIN_MIN_BUSF) GAIN_MIN_BUSF = busf;
                if (inst->rec && inst->rec->bus_path) {
                    float sf = snap_send_gain(inst->rec);
                    if (sf < GAIN_MIN_SNAPF) {
                        GAIN_MIN_SNAPF = sf;
                        snprintf(GAIN_MIN_SNAPBUS, sizeof GAIN_MIN_SNAPBUS, "%s", inst->rec->bus_path);
                    }
                }
                if (inst->rec) {
                    int ei = -1;
                    for (int k = 0; k < GAIN_EV_N; k++)
                        if (GAIN_EV[k].rec == inst->rec) { ei = k; break; }
                    if (ei < 0 && GAIN_EV_N < 256) {
                        ei = GAIN_EV_N++;
                        GAIN_EV[ei].rec = inst->rec;
                        GAIN_EV[ei].minbus = 1e30f;
                        GAIN_EV[ei].voices = 0;
                        GAIN_EV[ei].sumabs = 0;
                    }
                    if (ei >= 0) {
                        GAIN_EV[ei].voices++;
                        gain_ei = ei;
                        if (inst->busctrl_gain < GAIN_EV[ei].minbus) GAIN_EV[ei].minbus = inst->busctrl_gain;
                    }
                }
            }
        }
        long win0 = v->mix0 + v->start_pos;
        long src0 = g0 - win0;
        long need_from = src0 < 0 ? 0 : src0;
        long need_to = src0 + frames > v->len ? v->len : src0 + frames;
        /* Pass 19: window skip must key on source position, not the
         * mix clock. When the producer lags (load, or offline fast
         * renders), spos freezes on underrun while g0 advances; the
         * g0-based skip then discards the voice forever even though
         * unplayed samples remain (mountain/enter sustain died at
         * ~2.2 s this way). Late audio plays at block start instead. */
        if (v->src_init && v->src_pos >= (double)v->len) continue;
        if (!v->src_init && need_to <= need_from) continue;
        if (need_to <= need_from && src0 + frames <= 0) continue; /* window entirely in a future block */
        /* On direct WAITs a random rate draw modulates the authored
         * pitch, it does not replace it. Key-4 timeline fades change
         * amplitude independently of PCM advance. */
        ClipCtrlDef *fades = NULL;
        int nfade_ctrls = 0;
        float rate_f = 1.0f;
        if (inst->rec && v->clip_idx >= 0 && v->clip_idx < inst->rec->nclips) {
            Clip *cl = &inst->rec->clips[v->clip_idx];
            ClipCtrlDef *cds = (ClipCtrlDef *)cl->ctrls;
            int direct = !cl->layer && !cl->group;
            float pitch_tl = 1.0f, rate_add_tl = 0.0f;
            long tpos = v->start_pos + need_from;
            BusCtrlDef *bus = cl->busctrls;
            for (int k = 0; k < cl->nbusctrls; k++) {
                if (bus[k].param_idx != -1) continue;
                float level = ctrl_contrib_db(&bus[k], curv_eval_t(bus[k].curv, tpos), 0);
                float factor = level <= -80 ? 0 : db2lin(level);
                gain *= factor;
                send *= factor;
            }
            for (int ci2 = 0; ci2 < cl->nctrls; ci2++) {
                if (cds[ci2].param_idx >= 0) continue;
                float cvv = curv_eval_t(cds[ci2].curv, tpos);
                if (cds[ci2].key == 0) {
                    float factor = db2lin(ctrl_contrib_db(&cds[ci2], cvv, 0));
                    gain *= factor;
                    send *= factor;
                } else if (cds[ci2].key == 4) {
                    if (direct || (!cl->layer && cl->group)) { /* pass 28: playlist fades */
                        fades = cds;
                        nfade_ctrls = cl->nctrls;
                    } else pitch_tl *= cvv;
                } else if (cds[ci2].key == 1) {
                    rate_add_tl += cvv - (cds[ci2].map ? map_fwd(cds[ci2].map, 0.0f) : 0.0f);
                }
            }
            float pitch_p = (inst->clip_pitch && v->clip_idx < inst->rec->nclips) ? inst->clip_pitch[v->clip_idx] : 1.0f;
            float rate_p = (inst->clip_rate && v->clip_idx < inst->rec->nclips) ? inst->clip_rate[v->clip_idx] : 1.0f;
            /* Pass 30: WAIT/MUIT base pitch composes multiplicatively
             * with modulator draws for timeline clips (stock envelope
             * fits on open_mouth: base -8 st x draw[0.8,1.2] centered
             * ~0.63, not draw alone). Sheet layers keep their own path. */
            rate_f = (!cl->layer ? cl->base_rate : 1.0f) * pitch_p * pitch_tl * (rate_p + rate_add_tl);
            if (rate_f < 0.05f) rate_f = 0.05f;
            if (rate_f > 20.0f) rate_f = 20.0f;
        }
        if (send == 0) v->send_lp[0] = v->send_lp[1] = v->send_lp2[0] = v->send_lp2[1] = 0;
        float lp_fc = inst->rec ? snap_lp_cutoff(inst->rec->bus_path) : 0.0f;
        float lp_alpha = lp_fc > 0 ? lp_simple_alpha(lp_fc) : 0.0f; /* pass 30 measured law */
        if (GAIN_DEBUG_ON == 1 && lp_alpha > 0.0f && lp_alpha < 1e-3f) GAIN_LP_TINY++;
        long off = need_from - src0;
        pthread_mutex_lock(&v->lock);
        if (ambient && !have_ambient) {
            memset(AMBIENT_BUFFER, 0, sizeof(float) * (size_t)frames * 2);
            have_ambient = 1;
        }
        /* Pass 61: a claimed transitioning voice (promoting, or being
         * demoted under the claim) is frozen entirely - no ring reads,
         * no position advance - until its transition publishes. The
         * ring may still hold stale audio (demote-join) or a fresh
         * prime (promote, pre-thread); neither may be consumed. */
        if (v->virtual && v->promoting) {
            pthread_mutex_unlock(&v->lock);
            continue;
        }
        float *dst = (sfx ? SFX_BUFFER : ambient ? AMBIENT_BUFFER : out) + off * 2;
        long capch = v->ring_cap * v->channels;
        /* Pass 8 resampling: fractional source position with linear
         * interpolation. rate_f==1 reproduces the pass-5 1:1 copy. */
        if (!v->src_init) { v->src_pos = (double)need_from; v->src_init = 1; }
        v->last_rate = rate_f;
        double spos = v->src_pos;
        long out_n = need_to - need_from;
        if (out_n <= 0) out_n = frames; /* behind: play late audio this block */
        if (v->src_pos + (double)out_n > (double)v->len) out_n = (long)((double)v->len - v->src_pos);
        if (out_n < 0) out_n = 0;
        if (v->virtual) { /* pass 46 v3: silent advance at group gain 0 (claimed voices already skipped above, pass 61) */
            v->src_pos = spos + (double)out_n * rate_f;
            pthread_mutex_unlock(&v->lock);
            continue;
        }
        for (long i = 0; i < out_n; i++) {
            long base = (long)floor(spos);
            long idx = base - v->src_base;
            if (idx < 0) { spos += rate_f; continue; }
            if (idx >= v->ring_write) break; /* underrun/EOF: retry next block */
            double frac = spos - (double)base;
            const float *s0p = v->ring + (idx * v->channels) % capch;
            float smp0 = s0p[0], smp1 = v->channels == 2 ? s0p[1] : s0p[0];
            if (frac > 0 && idx + 1 < v->ring_write) {
                const float *s1p = v->ring + ((idx + 1) * v->channels) % capch;
                smp0 += (float)((s1p[0] - smp0) * frac);
                if (v->channels == 2) smp1 += (float)((s1p[1] - smp1) * frac);
            }
            for (int k = 0; k < nfade_ctrls; k++) {
                if (fades[k].key != 4 || fades[k].param_idx >= 0) continue;
                float fade = curv_eval_t(fades[k].curv, v->start_pos + need_from + i);
                smp0 *= fade;
                smp1 *= fade;
            }
            float x0 = smp0 * gain, x1 = smp1 * gain;
            if (send > 0) {
                v->send_lp[0] += alpha * (smp0 * send - v->send_lp[0]);
                v->send_lp[1] += alpha * (smp1 * send - v->send_lp[1]);
                v->send_lp2[0] += alpha * (v->send_lp[0] - v->send_lp2[0]);
                v->send_lp2[1] += alpha * (v->send_lp[1] - v->send_lp2[1]);
                if (sfx) {
                    /* Pass 30: the lowpass return feeds bus:/game_sfx in
                     * stock (pausing game_sfx silences the wet signal in
                     * the oracle), so wet enters the pre-compressor sum
                     * like dry instead of bypassing comp+makeup. */
                    SFX_BUFFER[(off + i) * 2] += v->send_lp2[0];
                    SFX_BUFFER[(off + i) * 2 + 1] += v->send_lp2[v->channels == 1 ? 0 : 1];
                } else {
                    x0 += v->send_lp2[0];
                    x1 += v->send_lp2[1];
                }
            }
            if (v->channels == 1) {
                if (GAIN_DEBUG_ON == 1 && gain_ei >= 0) GAIN_EV[gain_ei].sumabs += fabsf(x0);
                if (lp_alpha > 0) {
                    if (!v->lp_init) { v->lp[0] = v->lp[1] = x0; v->lp2[0] = v->lp2[1] = x0; v->lp_init = 1; }
                    v->lp[0] += lp_alpha * (x0 - v->lp[0]);
                    v->lp[1] = v->lp[0];
                    v->lp2[0] += lp_alpha * (v->lp[0] - v->lp2[0]);
                    v->lp2[1] = v->lp2[0];
                    dst[i * 2] += v->lp2[0];
                    dst[i * 2 + 1] += v->lp2[1];
                } else {
                    v->lp_init = 0;
                    dst[i * 2] += x0;
                    dst[i * 2 + 1] += x0;
                }
            } else {
                if (GAIN_DEBUG_ON == 1 && gain_ei >= 0) GAIN_EV[gain_ei].sumabs += fabsf(x0) + fabsf(x1);
                if (lp_alpha > 0) {
                    if (!v->lp_init) { v->lp[0] = x0; v->lp[1] = x1; v->lp2[0] = x0; v->lp2[1] = x1; v->lp_init = 1; }
                    v->lp[0] += lp_alpha * (x0 - v->lp[0]);
                    v->lp[1] += lp_alpha * (x1 - v->lp[1]);
                    v->lp2[0] += lp_alpha * (v->lp[0] - v->lp2[0]);
                    v->lp2[1] += lp_alpha * (v->lp[1] - v->lp2[1]);
                    dst[i * 2] += v->lp2[0];
                    dst[i * 2 + 1] += v->lp2[1];
                } else {
                    v->lp_init = 0;
                    dst[i * 2] += x0;
                    dst[i * 2 + 1] += x1;
                }
            }
            spos += rate_f;
        }
        v->src_pos = spos;
        long rr = (long)floor(spos) - v->src_base;
        if (rr > v->ring_read) v->ring_read = rr < v->ring_write ? rr : v->ring_write;
        pthread_cond_broadcast(&v->cond);
        pthread_mutex_unlock(&v->lock);
    }
    if (GAIN_DEBUG_ON == 1) {
        long sec = (g0 + frames) / 48000;
        if (sec != GAIN_LAST_SEC) {
            GAIN_LAST_SEC = sec;
            int nsnaps = 0;
            for (SnapActive *sa = SNAPS; sa; sa = sa->next) nsnaps++;
            fprintf(stderr, "[gain] sec=%ld voices=%d min_total=%.6g min_busctrl=%.6g min_busf=%.6g min_snapf=%.6g(%s) lp_tiny=%d master=%.4g snaps=%d\n",
                    sec, GAIN_VOICES, (double)GAIN_MIN_TOT, (double)GAIN_MIN_BUSCTRL,
                    (double)GAIN_MIN_BUSF, (double)GAIN_MIN_SNAPF, GAIN_MIN_SNAPBUS,
                    GAIN_LP_TINY, (double)MASTER_VOLUME, nsnaps);
            for (int k = 0; k < GAIN_EV_N; k++)
                if (GAIN_EV[k].voices > 0)
                    fprintf(stderr, "[gain-ev] sec=%ld %s voices=%d min_busctrl=%.6g lvl=%.6g\n",
                            sec, GAIN_EV[k].rec->path ? GAIN_EV[k].rec->path : "?",
                            GAIN_EV[k].voices, (double)GAIN_EV[k].minbus,
                            GAIN_EV[k].voices ? GAIN_EV[k].sumabs / ((double)GAIN_EV[k].voices * 512.0) : 0.0);
            GAIN_EV_N = 0;
            GAIN_MIN_TOT = GAIN_MIN_BUSCTRL = GAIN_MIN_BUSF = GAIN_MIN_SNAPF = 1e30f;
            GAIN_VOICES = GAIN_LP_TINY = 0;
            GAIN_MIN_SNAPBUS[0] = 0;
        }
    }
    if (compress) mix_sfx(out, frames, sfx_volume * 1.77827941f); /* +5 dB return */
    mx_master_stage(out, frames, 1);
    if (have_ambient)
        for (int i = 0; i < frames * 2; i++) out[i] += AMBIENT_BUFFER[i];
    mx_master_stage(out, frames, 0);
    mx_static_master(out, frames); /* pass 19: bank master chain (bus:/) */
    /* Pass 13 defense in depth: never let a non-finite sample reach
     * the device/dump (a NaN mix is total silence in FMOD terms and
     * poisons downstream state). */
    for (long i = 0; i < (long)frames * 2; i++) {
        if (!isfinite(out[i])) out[i] = 0.0f;
        if (GAIN_DEBUG_ON == 1) {
            LVL_ACC += (double)out[i] * out[i];
            float a = fabsf(out[i]);
            if (a > LVL_PEAK) LVL_PEAK = a;
        }
    }
    if (GAIN_DEBUG_ON == 1) {
        long sec = (MIX_FRAMES + frames) / 48000;
        if (sec != LVL_LAST_SEC) {
            LVL_LAST_SEC = sec;
            fprintf(stderr, "[level] sec=%ld rms=%.6g peak=%.6g\n", sec,
                    sqrt(LVL_ACC / (48000.0 * 2.0)), (double)LVL_PEAK);
            LVL_ACC = 0;
            LVL_PEAK = 0;
        }
    }
    MIX_FRAMES += frames;
    pthread_mutex_unlock(&VOICE_LOCK);
    wav_dump(out, frames);
    return frames;
}

/* NOITAFORGE_NATIVE_AUDIO_WAV=<path>: dump the mixed output as a
 * float32 WAV (owner audibility gate, audio3): trace callbacks prove
 * events started, this proves they SOUNDED. Header sizes are patched
 * after every block so a killed process still leaves a readable file. */
static pthread_mutex_t WAV_LOCK = PTHREAD_MUTEX_INITIALIZER;
static FILE *WAVF;
static uint64_t WAV_FRAMES;
static void wav_dump(const float *out, int frames) {
    const char *path = getenv("NOITAFORGE_NATIVE_AUDIO_WAV");
    if (!path || !*path) return;
    pthread_mutex_lock(&WAV_LOCK);
    if (!WAVF) {
        WAVF = fopen(path, WAV_FRAMES ? "r+b" : "wb"); /* pass 18: reopen appends after fd death */
        if (!WAVF) { pthread_mutex_unlock(&WAV_LOCK); return; }
        unsigned char hdr[44] = {0};
        memcpy(hdr, "RIFF", 4);
        memcpy(hdr + 8, "WAVE", 4);
        memcpy(hdr + 12, "fmt ", 4);
        uint32_t v32;
        uint16_t v16;
        v32 = 16; memcpy(hdr + 16, &v32, 4);
        v16 = 3; memcpy(hdr + 20, &v16, 2);   /* IEEE float */
        v16 = 2; memcpy(hdr + 22, &v16, 2);   /* channels */
        v32 = 48000; memcpy(hdr + 24, &v32, 4);
        v32 = 48000 * 2 * 4; memcpy(hdr + 28, &v32, 4);
        v16 = 2 * 4; memcpy(hdr + 32, &v16, 2);
        v16 = 32; memcpy(hdr + 34, &v16, 2);
        memcpy(hdr + 36, "data", 4);
        fwrite(hdr, 1, 44, WAVF);
    }
    fseek(WAVF, 0, SEEK_END);
    if (fwrite(out, sizeof(float), (size_t)frames * 2, WAVF) != (size_t)frames * 2 ||
        fflush(WAVF) != 0 || ferror(WAVF)) {
        /* Pass 18: the fd can die under us in a live session (guest
         * file-API translations closing host descriptors killed both
         * writers in the pass-17 listen). Drop and reopen next block
         * instead of losing the rest of the recording silently. */
        fclose(WAVF);
        WAVF = NULL;
        fprintf(stderr, "[noitaforge-native] wav dump write failed, will reopen\n");
        pthread_mutex_unlock(&WAV_LOCK);
        return;
    }
    WAV_FRAMES += (uint64_t)frames;
    uint32_t bytes = (uint32_t)(WAV_FRAMES * 2 * 4);
    uint32_t riff = bytes + 36;
    fseek(WAVF, 4, SEEK_SET); fwrite(&riff, 4, 1, WAVF);
    fseek(WAVF, 40, SEEK_SET); fwrite(&bytes, 4, 1, WAVF);
    fflush(WAVF);
    pthread_mutex_unlock(&WAV_LOCK);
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
#include <CoreAudio/CoreAudio.h> /* integration crisis diag: AudioDeviceID et al. */

typedef AudioComponent (*AUNextFn)(AudioComponent, AudioComponentDescription *);
typedef OSStatus (*AUCompNewFn)(AudioComponent, AudioUnit *);
typedef OSStatus (*AUSetPropFn)(AudioUnit, AudioUnitPropertyID, AudioUnitScope, AudioUnitElement, const void *, UInt32);
typedef OSStatus (*AUGetPropFn)(AudioUnit, AudioUnitPropertyID, AudioUnitScope, AudioUnitElement, void *, UInt32 *);
typedef OSStatus (*AUInitFn)(AudioUnit);
typedef OSStatus (*AUStartFn)(AudioUnit);

/* Integration crisis diagnostics (owner-reported total silence with
 * healthy AUHAL pull counters): log which device the unit bound,
 * the system default output device, and that device's volume, so a
 * live run localizes routing/volume/format faults immediately. */
typedef OSStatus (*AOGetPropFn)(AudioObjectID, const AudioObjectPropertyAddress *, UInt32, const void *, UInt32 *, void *);
typedef OSStatus (*AOAddListenerFn)(AudioObjectID, const AudioObjectPropertyAddress *, AudioObjectPropertyListenerProc, void *);
/* Integration crisis fix: HALOutput binds its device at creation
 * and does NOT follow later system-default changes (switching the
 * default after launch left the unit on a silent virtual device
 * while every pull counter stayed healthy). Bind explicitly to
 * the current default at creation, then follow default changes
 * live via a CoreAudio property listener. */
static AudioUnit AUH_UNIT;
static AUSetPropFn AUH_SETPROP;
static AOGetPropFn AUH_AOGET;
static void *AUH_CORE;
static void *auhal_core(void) {
    if (!AUH_CORE) AUH_CORE = dlopen("/System/Library/Frameworks/CoreAudio.framework/CoreAudio", RTLD_LAZY);
    return AUH_CORE;
}
static AOGetPropFn auhal_ao_get(void) {
    if (!AUH_AOGET && auhal_core()) AUH_AOGET = (AOGetPropFn)dlsym(AUH_CORE, "AudioObjectGetPropertyData");
    return AUH_AOGET;
}
static AudioDeviceID auhal_default_output_id(void) {
    AOGetPropFn ao_get = auhal_ao_get();
    AudioDeviceID def = 0;
    if (ao_get) {
        AudioObjectPropertyAddress da = {kAudioHardwarePropertyDefaultOutputDevice,
                                         kAudioObjectPropertyScopeGlobal, 0};
        UInt32 ds = sizeof def;
        ao_get(kAudioObjectSystemObject, &da, 0, NULL, &ds, &def);
    }
    return def;
}
static OSStatus auhal_default_changed(AudioObjectID obj, UInt32 naddr,
                                      const AudioObjectPropertyAddress *addrs, void *refcon) {
    (void)obj; (void)naddr; (void)addrs; (void)refcon;
    AudioDeviceID def = auhal_default_output_id();
    if (def && AUH_UNIT && AUH_SETPROP) {
        OSStatus r = AUH_SETPROP(AUH_UNIT, kAudioOutputUnitProperty_CurrentDevice,
                                 kAudioUnitScope_Global, 0, &def, sizeof def);
        fprintf(stderr, "[auhal-diag] default output changed -> id=%u (rebind rc=%d)\n", def, (int)r);
    }
    return noErr;
}
static void auhal_log_device(AUGetPropFn get_prop, AudioUnit au) {
    void *ch = dlopen("/System/Library/Frameworks/CoreAudio.framework/CoreAudio", RTLD_LAZY);
    AOGetPropFn ao_get = ch ? (AOGetPropFn)dlsym(ch, "AudioObjectGetPropertyData") : NULL;
    AudioDeviceID dev = 0, def = 0;
    UInt32 dsz = sizeof dev;
    OSStatus r1 = get_prop ? get_prop(au, kAudioOutputUnitProperty_CurrentDevice,
                                      kAudioUnitScope_Global, 0, &dev, &dsz) : -1;
    float vol = -1.0f;
    char name[128] = "?", defname[128] = "?";
    if (ao_get) {
        AudioObjectPropertyAddress da = {kAudioHardwarePropertyDefaultOutputDevice,
                                         kAudioObjectPropertyScopeGlobal, 0};
        UInt32 ds = sizeof def;
        ao_get(kAudioObjectSystemObject, &da, 0, NULL, &ds, &def);
        AudioObjectPropertyAddress na = {kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal, 0};
        CFStringRef cf = NULL; UInt32 ns = sizeof cf;
        if (dev && ao_get(dev, &na, 0, NULL, &ns, &cf) == noErr && cf) {
            CFStringGetCString(cf, name, sizeof name, kCFStringEncodingUTF8); CFRelease(cf); cf = NULL;
        }
        ns = sizeof cf;
        if (def && ao_get(def, &na, 0, NULL, &ns, &cf) == noErr && cf) {
            CFStringGetCString(cf, defname, sizeof defname, kCFStringEncodingUTF8); CFRelease(cf);
        }
        AudioObjectPropertyAddress va = {kAudioDevicePropertyVolumeScalar,
                                         kAudioObjectPropertyScopeOutput, 0};
        UInt32 vs = sizeof vol;
        if (dev) ao_get(dev, &va, 0, NULL, &vs, &vol);
    }
    fprintf(stderr, "[auhal-diag] device id=%u name=%s (rc=%d) system-default id=%u name=%s volume=%.3f match=%d\n",
            dev, name, (int)r1, def, defname, vol, dev == def);
}

/* Pass 14 device-path counters (NOITAFORGE_NATIVE_AUDIO_DEBUG=1):
 * the mixer WAV dump proves the mix; these prove the device pull. */
static unsigned long long AU_CB_COUNT, AU_FRAMES_PULLED, AU_FRAMES_NONZERO, AU_FRAMES_SKIPPED;
static OSStatus auhal_render(void *ref, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *ts,
                             UInt32 bus, UInt32 frames, AudioBufferList *io) {
    (void)ref, (void)flags, (void)ts, (void)bus;
    unsigned long long cb = __sync_fetch_and_add(&AU_CB_COUNT, 1) + 1;
    if (io && io->mNumberBuffers >= 1 && io->mBuffers[0].mData && io->mBuffers[0].mDataByteSize >= frames * 8) {
        float *dst = (float *)io->mBuffers[0].mData;
        fmod_native_render(dst, (int)frames);
        if (getenv("NOITAFORGE_NATIVE_AUDIO_DEBUG")) {
            __sync_fetch_and_add(&AU_FRAMES_PULLED, frames);
            unsigned nz = 0;
            for (UInt32 i = 0; i < frames; i++)
                if (dst[i * 2] != 0.0f || dst[i * 2 + 1] != 0.0f) nz++;
            __sync_fetch_and_add(&AU_FRAMES_NONZERO, nz);
            if ((cb % 480) == 0)
                fprintf(stderr, "[auhal] callbacks=%llu pulled=%llu nonzero=%llu skipped=%llu\n",
                        cb, AU_FRAMES_PULLED, AU_FRAMES_NONZERO, AU_FRAMES_SKIPPED);
        }
    } else {
        __sync_fetch_and_add(&AU_FRAMES_SKIPPED, frames);
    }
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
    /* Always the system default output device, never a pinned one: bind
     * explicitly at creation (HALOutput's implicit bind happens there, but
     * the explicit set makes the captured default authoritative and immune
     * to stale unit state). The property listener below keeps following the
     * default for the session's lifetime. */
    AudioDeviceID def = auhal_default_output_id();
    if (def) {
        OSStatus dr = set_prop(au, kAudioOutputUnitProperty_CurrentDevice,
                               kAudioUnitScope_Global, 0, &def, sizeof def);
        fprintf(stderr, "[noitaforge-native] AUHAL bind default id=%u rc=%d\n", def, (int)dr);
    }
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
    AUH_UNIT = au;
    AUH_SETPROP = set_prop;
    if (auhal_core()) {
        AOAddListenerFn add_listener = (AOAddListenerFn)dlsym(AUH_CORE, "AudioObjectAddPropertyListener");
        if (add_listener) {
            AudioObjectPropertyAddress da = {kAudioHardwarePropertyDefaultOutputDevice,
                                             kAudioObjectPropertyScopeGlobal, 0};
            OSStatus lr = add_listener(kAudioObjectSystemObject, &da, auhal_default_changed, NULL);
            fprintf(stderr, "[auhal-diag] default-device listener rc=%d\n", (int)lr);
        }
    }
    auhal_log_device(get_prop, au);
    fprintf(stderr, "[noitaforge-native] AUHAL output running (48 kHz stereo)\n");
}

long fmod_native_device_frames(void) { return RENDERED_FRAMES; }

/* Process-wide instance registry: desc_createinstance has no system
 * handle, so Update walks this list instead of a per-system chain. */
static Obj *INSTANCES;

static void param_get(Obj *inst, int idx, float *v, float *fv);

/* Per-instance modulator update (pass 7): advance the modulator
 * clock, evaluate AHDSR envelopes and CTRL/CURV bus controllers,
 * cache gains for the mixer, and finish fade-out releases. */
static void inst_mod_update(Obj *inst, double dt) {
    EventRec *r = inst->rec;
    if (!r) return;
    if (inst->paused || (!inst->playing && !inst->releasing)) return;
    auto_params_step(inst, dt); /* pass 41: seek-smoothed automatic finals */
    inst->mod_clock += dt;
    double t = inst->mod_clock;
    float g = 1.0f;
    int rel_done = 1;
    AhdsrDef *defs = (AhdsrDef *)r->ahdsr;
    for (int i = 0; i < r->nahdsr; i++) {
        float v = ahdsr_value(&inst->ahdsr_states[i], t);
        g *= ahdsr_contrib(&defs[i], v);
        if (inst->ahdsr_states[i].phase != 4) rel_done = 0;
    }
    inst->ahdsr_gain = g;
    AhdsrDef *sdefs = (AhdsrDef *)r->snap_ahdsr;
    float sg = 1.0f;
    for (int i = 0; i < r->nsnap_ahdsr; i++) {
        float v = ahdsr_value(&inst->snap_states[i], t);
        sg *= ahdsr_contrib(&sdefs[i], v);
        if (inst->snap_states[i].phase != 4) rel_done = 0;
    }
    inst->snap_env = sg;
    BusCtrlDef *bcds = (BusCtrlDef *)r->busctrls;
    float db = 0.0f;
    for (int i = 0; i < r->nbusctrls; i++) {
        if (bcds[i].key != 0) continue; /* key-0 volume controllers only */
        float v;
        float fv_dbg = -999.0f;
        if (bcds[i].param_idx >= 0) {
            float fv = 0;
            param_get(inst, bcds[i].param_idx, NULL, &fv);
            fv_dbg = fv;
            v = curv_eval_f(bcds[i].curv, fv);
        } else {
            v = curv_eval_t(bcds[i].curv, (long)inst->pos);
        }
        float contrib = ctrl_contrib_db(&bcds[i], v, !r->send_ctrl);
        if (getenv("NOITAFORGE_NATIVE_DEBUG_CTRL") && inst->rec && inst->rec->path &&
            strstr(inst->rec->path, "ambience")) {
            static int dbg_seen;
            if (dbg_seen < 40) {
                dbg_seen++;
                fprintf(stderr, "[ctrl] %s i=%d pidx=%d fv=%.6g pos=%ld v=%.6g contrib=%.6g\n",
                        inst->rec->path, i, bcds[i].param_idx, (double)fv_dbg, (long)inst->pos,
                        (double)v, (double)contrib);
            }
        }
        db += contrib;
    }
    inst->busctrl_gain = db <= -80 ? 0 : db2lin(db);
    inst->send_gain = r->send_level;
    if (r->send_ctrl) {
        CtrlDef *d = r->send_ctrl;
        float fv = 0;
        param_get(inst, d->param_idx, NULL, &fv);
        float level = ctrl_contrib_db(d, curv_eval_f(d->curv, fv), 0);
        inst->send_gain = level <= -80 ? 0 : db2lin(level);
    }
    if (inst->clip_gains) {
        for (int ci = 0; ci < r->nclips; ci++) {
            Clip *cl = &r->clips[ci];
            ClipCtrlDef *cds = (ClipCtrlDef *)cl->ctrls;
            float cg = 1.0f;
            for (int k = 0; k < cl->nctrls; k++) {
                if (cds[k].key != 0 || cds[k].param_idx == -1) continue;
                float fv = 0;
                if (cds[k].param_idx >= 0) param_get(inst, cds[k].param_idx, NULL, &fv);
                else if (cds[k].param_idx == -2) {
                    if (auto_param_known(cds[k].gid1, cds[k].gid2)) fv = auto_param_final(inst, cds[k].gid1, cds[k].gid2);
                    else fv = global_param_final(cds[k].gid1, cds[k].gid2);
                }
                else continue; /* -1: timeline-input, handled in fade path */
                cg *= db2lin(ctrl_contrib_db(&cds[k], curv_eval_f(cds[k].curv, fv), 0));
            }
            {
                ClipCtrlDef *bcds2 = (ClipCtrlDef *)cl->busctrls;
                for (int k = 0; k < cl->nbusctrls; k++) {
                    if (bcds2[k].param_idx == -1) continue;
                    float fv = 0;
                    if (bcds2[k].param_idx >= 0) param_get(inst, bcds2[k].param_idx, NULL, &fv);
                    else if (bcds2[k].param_idx == -2) {
                        if (auto_param_known(bcds2[k].gid1, bcds2[k].gid2)) fv = auto_param_final(inst, bcds2[k].gid1, bcds2[k].gid2);
                        else fv = global_param_final(bcds2[k].gid1, bcds2[k].gid2);
                    }
                    else continue;
                    float level = ctrl_contrib_db(&bcds2[k], curv_eval_f(bcds2[k].curv, fv), 0);
                    cg *= level <= -80 ? 0 : db2lin(level);
                }
            }
            /* Pass 37: sheet-layer window curves multiply linearly (stock
             * master volumes follow these curves exactly; measured). */
            {
                BusCtrlDef *sgd = (BusCtrlDef *)cl->sheetgains;
                for (int k = 0; k < cl->nsheetgains; k++) {
                    if (sgd[k].param_idx < 0) continue;
                    float fv = 0;
                    param_get(inst, sgd[k].param_idx, NULL, &fv);
                    float w = curv_eval_f(sgd[k].curv, fv);
                    cg *= w > 0.0f ? w : 0.0f;
                }
            }
            if (cl->sheet_env && inst->sheet_envs && inst->sheet_on && inst->sheet_on[ci]) {
                AhdsrState *s = &inst->sheet_envs[ci];
                if (s->def) cg *= ahdsr_contrib(s->def, ahdsr_value(s, t));
            }
            inst->clip_gains[ci] = cg;
        }
    }
    /* Pass 8: per-clip pitch (key 4, multiply) and rate (key 1,
     * add-relative) from parameter-input controllers plus MODB type-1
     * rate modulators, dispatcher mode-0 semantics: controller values
     * raw (add-relative subtracts MAP-forward(0)); modulator values
     * scale by MAP range/100. Timeline-input controllers apply per
     * render block in fmod_native_render. The type-1 value is the
     * per-Start draw (pass 9b), not the file float. */
    if (inst->clip_pitch && inst->clip_rate) {
        int mdb1_idx = 0;
        for (int ci = 0; ci < r->nclips; ci++) {
            Clip *cl = &r->clips[ci];
            ClipCtrlDef *cds = (ClipCtrlDef *)cl->ctrls;
            float pitch = 1.0f, rate = 1.0f;
            for (int k = 0; k < cl->nctrls; k++) {
                if (cds[k].param_idx < 0 || cds[k].key != 1) continue;
                float fv = 0;
                param_get(inst, cds[k].param_idx, NULL, &fv);
                float v = curv_eval_f(cds[k].curv, fv);
                float mf0 = cds[k].map ? map_fwd(cds[k].map, 0.0f) : 0.0f;
                rate += v - mf0;
            }
            /* pitch: multiply combine over key-4 controller values */
            pitch = 1.0f;
            for (int k = 0; k < cl->nctrls; k++) {
                if (cds[k].param_idx < 0 || cds[k].key != 4) continue;
                float fv = 0;
                param_get(inst, cds[k].param_idx, NULL, &fv);
                pitch *= curv_eval_f(cds[k].curv, fv);
            }
            ClipModb1Def *mds = (ClipModb1Def *)cl->mdr1;
            for (int k = 0; k < cl->nmdr1; k++) {
                float scale = mds[k].map ? map_range(mds[k].map) * 0.01f : 1.0f;
                float mf0 = mds[k].map ? map_fwd(mds[k].map, 0.0f) : 0.0f;
                float out = inst->modb1_out ? inst->modb1_out[mdb1_idx] : mds[k].value;
                rate += out * scale - mf0;
                mdb1_idx++;
            }
            if (pitch < 0.05f) pitch = 0.05f;
            if (pitch > 20.0f) pitch = 20.0f;
            if (rate < 0.05f) rate = 0.05f;
            if (rate > 20.0f) rate = 20.0f;
            inst->clip_pitch[ci] = pitch;
            inst->clip_rate[ci] = rate;
        }
    }
    if (inst->releasing && rel_done) {
        inst->releasing = 0;
        inst->playing = 0;
        voices_fire_stopped_pending(inst);
        voices_kill_instance(inst, 0);
        voices_reap();
        sheet_detach_all(inst);
        snap_unregister(inst);
        fire(inst, FM_EVENT_CALLBACK_STOPPED, NULL);
    }
}

static void instance_destroy(Obj *o); /* pass 17 deferred release reap */
static int instance_voices_done(Obj *o);

static FMOD_RESULT studio_update(FMOD_STUDIO_SYSTEM *s) {
    (void)s;
    long long now = now_ns();
    double dt = LAST_NS ? (now - LAST_NS) / 1e9 : 0.0;
    if (dt < 0) dt = 0;
    if (dt > 0.5) dt = 0.5;
    LAST_NS = now;
    /* Pass 13 bench mode: offline harnesses render far faster than
     * realtime, so wall dt would freeze DSP-time semantics
     * (cooldowns, seek smoothing, scatterer timers). With the knob
     * set, dt follows rendered mix frames instead (the FMOD NRT
     * model). Live runs never set it (wall == mix rate there). */
    if (getenv("NOITAFORGE_NATIVE_DSPCLOCK_RENDER")) {
        pthread_mutex_lock(&VOICE_LOCK);
        long mf = MIX_FRAMES;
        pthread_mutex_unlock(&VOICE_LOCK);
        static long last_mf;
        double rdt = (double)(mf - last_mf) / 48000.0;
        last_mf = mf;
        if (rdt > dt) dt = rdt;
    }
    DSP_SEC += dt;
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
        inst_mod_update(inst, dt);
        if (inst->created_pending && inst->cb) {
            inst->created_pending = 0;
            fire(inst, FM_EVENT_CALLBACK_CREATED, NULL);
        }
        if (!inst->playing || inst->paused) continue;
        if (!inst->releasing) inst->pos += dt * 48000.0;
        /* Pass 19: timeline loop region wrap (stock FMOD loops the
         * region; beats/markers refire, timeline clips respawn). */
        if (!inst->releasing && inst->rec && inst->rec->loop_len > 0 &&
            inst->pos >= (double)(inst->rec->loop_begin + inst->rec->loop_len)) {
            EventRec *lr = inst->rec;
            inst->pos -= (double)lr->loop_len;
            inst->next_ev = 0;
            while (inst->next_ev < inst->nevents && inst->events[inst->next_ev].pos < (double)lr->loop_begin) inst->next_ev++;
            /* Pass 28 loop lifecycle: voices whose clip entered at or
             * before the loop point survive the wrap with a single
             * PLAYED identity - stock does not retrigger continuous
             * beds (exact-fill sample loops dominate the 1->2 callback
             * diffs). Sample-loop voices keep phase; consumed windows
             * restart the sample (backward-seek pattern); still-sounding
             * windows just shift. True re-entry (clip starts inside the
             * region) still kills+respawns. */
            for (int ci = 0; ci < lr->nclips; ci++) {
                if (lr->clips[ci].layer != 0) continue;
                Voice *v = voice_for_clip(inst, ci);
                if (v && lr->clips[ci].pos <= lr->loop_begin) {
                    int consumed = !(v->loop_fill || v->loop) &&
                        (!v->src_init || v->src_pos >= (double)v->len - 8192.0);
                    pthread_mutex_lock(&VOICE_LOCK);
                    pthread_mutex_lock(&v->lock);
                    v->mix0 += lr->loop_len;
                    v->len += lr->loop_len;
                    if (consumed) {
                        v->src_base = 0;
                        v->src_pos = 0;
                        v->src_init = 1;
                        v->resync_skip = lr->clips[ci].source_frame;
                        v->resync_pending = 1;
                        v->resync_gen++;
                        v->ring_write = 0;
                        v->ring_read = 0;
                        v->eof = 0;
                        pthread_cond_broadcast(&v->cond);
                    }
                    pthread_mutex_unlock(&v->lock);
                    pthread_mutex_unlock(&VOICE_LOCK);
                } else {
                    voice_kill_clip(inst, ci);
                }
            }
            spawn_timeline_clips(inst, lr);
        }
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
        fire_sound_played_crossed(inst);
        fire_sound_stopped_ended(inst);
        sheet_update(inst, 1); /* pass 11 sheet transitions + auto-stop */
        scatter_update(inst, 0); /* pass 11 scatterer spawns */
        EventRec *r = inst->rec;
        /* Pass 38: sheet voices outlive a short event timeline in stock
         * (glass_potion: 5 ms length, 374 ms sheet clip - native stopped
         * the instance and silenced the still-sounding voice). Defer the
         * timeline-end stop while any voice window extends past the
         * render clock, mirroring the playlist_end exemption. */
        int voices_live = 0;
        if (r && inst->playing && r->length_ms > 0 && inst->pos >= r->length_ms * 48.0 &&
            inst->pos >= inst->playlist_end) {
            for (Voice *v = inst->voices; v; v = v->inext)
                if (!v->dead && inst->pos < (double)(v->start_pos + v->len)) voices_live = 1;
        }
        if (r && inst->playing && r->length_ms > 0 && inst->pos >= r->length_ms * 48.0 &&
            inst->pos >= inst->playlist_end && !voices_live) {
            voices_fire_stopped_pending(inst);
            inst->pos = r->length_ms * 48.0;
            inst->playing = 0;
            sheet_detach_all(inst);
            snap_unregister(inst);
            fire(inst, FM_EVENT_CALLBACK_STOPPED, NULL);
        }
    }
    for (GlobalParam *g = GLOBALS; g; g = g->next) {
        Param tmp;
        memset(&tmp, 0, sizeof tmp);
        tmp.seek_up = g->seek_up, tmp.seek_down = g->seek_down;
        g->final = seek_step(g->final, g->value, &tmp, dt);
    }
    /* Pass 17: destroy released instances whose voice windows have
     * all passed (separate pass: destruction frees the Obj). */
    {
        Obj *inst = INSTANCES;
        while (inst) {
            Obj *next = inst->sys_next;
            if (inst->released && instance_voices_done(inst)) instance_destroy(inst);
            inst = next;
        }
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
    i->created_pending = 1; /* CREATED delivers at the first Update once a callback is set */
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
/* Pass 17: deferred destruction for released instances. Stock FMOD
 * Release does NOT halt audio: sounds play to their natural end and
 * the instance is destroyed (DESTROYED) once the last voice ends.
 * The skeleton previously killed voices and freed the instance in
 * ei_release itself, which silenced the guest's standard
 * start+release same-frame one-shot pattern entirely (owner listen:
 * median start->release 0 ms on every family). Destruction now runs
 * from the studio_update reap pass when all voice windows passed. */
static int instance_voices_done(Obj *o) {
    pthread_mutex_lock(&VOICE_LOCK);
    long mf = MIX_FRAMES;
    int done = 1;
    for (Voice *v = (Voice *)o->voices; v; v = v->inext)
        if (mf < v->mix0 + v->start_pos + v->len) { done = 0; break; }
    pthread_mutex_unlock(&VOICE_LOCK);
    return done;
}

static void instance_destroy(Obj *o) {
    voices_fire_stopped_pending(o);
    /* Pass 10: a START_FAILED instance released before its first
     * Update still owes the guest its CREATED (stock sequence for a
     * failed start is CREATED, START_FAILED, DESTROYED; counts, not
     * order, are what native's synchronous model can match here). */
    if (o->created_pending && o->sf_fired && o->cb) {
        o->created_pending = 0;
        fire(o, FM_EVENT_CALLBACK_CREATED, NULL);
    }
    voices_kill_instance(o, 1);
    voices_reap(); /* join producer threads now, not at next Update */
    fire(o, FM_EVENT_CALLBACK_DESTROYED, NULL);
    {
        Obj **link = &INSTANCES;
        while (*link && *link != o) link = &(*link)->sys_next;
        if (*link) *link = o->sys_next;
    }
    free(o->ahdsr_states);
    free(o->snap_states);
    free(o->clip_gains);
    free(o->clip_pitch);
    free(o->clip_rate);
    free(o->modb1_out);
    free(o->values);
    free(o->finals);
    free(o->events);
    free(o);
}

static FMOD_RESULT ei_release(FMOD_STUDIO_EVENTINSTANCE *i) {
    Obj *o = O(i);
    if (o->released) return FM_OK;
    o->released = 1;
    /* Stop new sheet/scatter/snapshot spawning; sounding voices keep
     * playing to their natural ends (mixer state freed only at
     * destruction, in instance_destroy). */
    sheet_detach_all(o);
    free(o->sheet_on); o->sheet_on = NULL;
    free(o->sheet_envs);
    free(o->sheet_snap_st); o->sheet_snap_st = NULL;
    free(o->scat_st); o->scat_st = NULL;
    snap_unregister(o);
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
        if (delta >= 0) {
            /* Forward seek (pass 8): advance the fractional source
             * position by the timeline delta at the last render rate. */
            pthread_mutex_lock(&v->lock);
            v->src_pos += delta * (v->last_rate > 0 ? v->last_rate : 1.0f);
            v->src_init = 1;
            pthread_mutex_unlock(&v->lock);
        }
        if (delta < 0) {
            /* Backward seek: the ring holds stale audio ahead of the
             * new position. Restart it from the clip sample at the
             * seek point (producer reopens + skips; pass 6). */
            long nsrc = (long)newpos - v->start_pos;
            long skip = nsrc < 0 ? 0 : nsrc > v->len ? v->len : nsrc;
            pthread_mutex_lock(&v->lock);
            v->src_base = skip;
            v->src_pos = (double)skip;
            v->src_init = 1;
            v->resync_skip = skip + o->rec->clips[v->clip_idx].source_frame;
            if (v->loop_fill && v->src_frames > 0) v->resync_skip %= v->src_frames;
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
/* Pass 10: EVTB start gating. Stock FMOD enforces, per event
 * description, a cooldown (EVTB f_c: minimum seconds between
 * successful Starts, DSP clock) and a concurrent-instance cap
 * (EVTB u50) with a stealing mode (EVTB u_b: 0 = new Start fails,
 * 1 = unlimited, 2 = steal oldest, 3 = steal quietest). Oracle
 * probes (docs/AUDIO-POC.md pass 10) pinned every mode: burst
 * starts of generic/land succeed once (f_c=0.02), spaced starts
 * alternate exactly at the 20 ms boundary, zombie/jump (f_c=1.4)
 * needs 200 spaced Updates between starts, and cap victims follow
 * start order (mode 2) or effective gain volume x distance
 * attenuation (mode 3, oldest on ties). A blocked Start fires
 * START_FAILED exclusively and does not touch the cooldown timer
 * or steal. Restarting an already-playing instance skips the gate
 * (stock RESTARTED path; unprobed, kept from the pass-8 model). */
static void stop_instance_immediate(Obj *o) {
    voices_fire_stopped_pending(o);
    voices_kill_instance(o, 0);
    sheet_detach_all(o);
    snap_unregister(o);
    if (o->playing) o->playing = 0;
    o->releasing = 0;
    if (o->started) fire(o, FM_EVENT_CALLBACK_STOPPED, NULL);
}

/* Pass 28: per-event PAN 3D rolloff gain. Stock curves measured with
 * WAVWRITER_NRT probes (docs/AUDIO-POC.md Pass 28): type 0 linear-squared
 * (1-x)^2 and type 1 linear are exact; type 2 inverse is min/d with the
 * distance clamped at max (no zeroing); type 3 inverse-tapered is min/d
 * with a quadratic taper over the last quarter of the normalized range
 * (fitted onset x=0.75, power 2: <=18% residual on the clean collision
 * family). Type 4 (custom) has no events in the shipped banks (census:
 * tapered 486, squared 243, linear 50, inverse 15, custom 0); linear is
 * the fallback. System_Set3DSettings distancefactor does not affect
 * Studio events (probe: factor 0.01..100 identical), so none is applied. */
static float rolloff_gain(float mind, float maxd, int rolloff, double d) {
    if (maxd <= 0.0f || d <= (double)mind) return 1.0f;
    if (rolloff == 2) { /* inverse: distance clamped at max, never zeroed */
        double dc = d > (double)maxd ? (double)maxd : d;
        return mind > 0.0f ? (float)((double)mind / dc) : 1.0f;
    }
    if (d >= (double)maxd) return 0.0f;
    double x = (d - (double)mind) / ((double)maxd - (double)mind);
    if (rolloff == 0) return (float)((1.0 - x) * (1.0 - x)); /* linear-squared */
    if (rolloff == 3 && mind > 0.0f) { /* inverse-tapered */
        double taper = x <= 0.75 ? 1.0 : ((1.0 - x) / 0.25) * ((1.0 - x) / 0.25);
        return (float)((double)mind / d * taper);
    }
    return (float)(1.0 - x); /* linear (and custom fallback) */
}
static float inst_gain_estimate(Obj *o) {
    EventRec *r = o->rec;
    float att = 1.0f;
    if (r && r->max_dist > 0.0f) {
        double dx = o->pos3d[0] - LISTENER_POS[0];
        double dy = o->pos3d[1] - LISTENER_POS[1];
        double dz = o->pos3d[2] - LISTENER_POS[2];
        double d = sqrt(dx * dx + dy * dy + dz * dz);
        att = rolloff_gain(r->min_dist, r->max_dist, r->rolloff, d);
    }
    return o->volume * att;
}

/* Returns 1 when the Start is blocked (START_FAILED fired here). */
static int start_gate(Obj *o, int was_playing) {
    EventRec *r = o->rec;
    if (!r || was_playing) return 0;
    if (r->cooldown > 0.0f && r->has_last_start &&
        DSP_SEC - r->last_start_dsp < (double)r->cooldown) {
        GATE_REASON = 1;
        return 1;
    }
    if (r->max_instances < 2147483647 && r->steal_mode != 1) {
        for (;;) {
            int count = 0;
            Obj *victim = NULL;
            float vgain = 0.0f;
            for (Obj *it = INSTANCES; it; it = it->sys_next) {
                if (it == o || it->rec != r || !it->playing) continue;
                count++;
                if (!victim) { victim = it; vgain = inst_gain_estimate(it); continue; }
                if (r->steal_mode == 3) {
                    float g = inst_gain_estimate(it);
                    if (g < vgain || (g == vgain && it->start_seq < victim->start_seq))
                        victim = it, vgain = g;
                } else if (it->start_seq < victim->start_seq) {
                    victim = it;
                }
            }
            if (count < r->max_instances || !victim) break;
            if (r->steal_mode == 0) { GATE_REASON = 2; return 1; }
            stop_instance_immediate(victim);
            if (r->steal_mode != 2 && r->steal_mode != 3) break;
        }
    }
    r->last_start_dsp = DSP_SEC;
    r->has_last_start = 1;
    return 0;
}

static FMOD_RESULT ei_start(FMOD_STUDIO_EVENTINSTANCE *i) {
    Obj *o = O(i);
    o->voiced_ever = 0; /* pass 30: per-Start auto-stop gate */
    build_events(o);
    o->pos = 0;
    o->playlist_end = 0;
    /* First matching TRNB in track order before Start sets the initial
     * timeline position (oracle probe pass 8: start2=1 -> start at the
     * start2 marker, marker fires on the first update; post-start sets
     * do not seek). Resync the callback cursor so events before the
     * marker are skipped but the marker itself still fires. */
    {
        EventRec *r0 = o->rec;
        long initpos = 0;
        int priority = 0;
        if (r0 && o->values) {
            for (int k = 0; k < r0->nmarkers; k++) {
                Marker *m = &r0->markers[k];
                if (!m->name[0] || (priority && (!m->priority || m->priority >= priority))) continue;
                int idx = param_index_by_name(r0, m->name);
                if (idx < 0) continue;
                if (m->priority) {
                    if (o->values[idx] < m->lo || o->values[idx] > m->hi) continue;
                    priority = m->priority;
                } else if (o->values[idx] < r0->params[idx].maximum ||
                           r0->params[idx].maximum <= r0->params[idx].minimum) continue;
                initpos = m->pos;
            }
        }
        if (initpos > 0) {
            o->pos = (double)initpos;
            o->next_ev = 0;
            while (o->next_ev < o->nevents && o->events[o->next_ev].pos < o->pos) o->next_ev++;
        }
    }
    /* Pass 10 cooldown/cap gate: a blocked Start is START_FAILED
     * exclusive (no STARTING/STARTED, no voices, no snapshot). */
    {
        int was_playing = o->playing;
        GATE_REASON = 0;
        if (start_gate(o, was_playing)) {
            pair_nativef("op=start_blocked reason=%s path=%s max_inst=%d steal=%d cooldown=%g", GATE_REASON == 1 ? "cooldown" : GATE_REASON == 2 ? "cap" : "gate", o->rec && o->rec->path ? o->rec->path : "?", o->rec ? o->rec->max_instances : -1, o->rec ? o->rec->steal_mode : -1, o->rec ? (double)o->rec->cooldown : 0.0);
            o->playing = 0;
            o->sf_fired = 1;
            fire(o, FM_EVENT_CALLBACK_START_FAILED, NULL);
            return FM_OK;
        }
        o->sf_fired = 0;
        o->start_seq = ++START_SEQ;
    }
    o->playing = 1;
    o->releasing = 0;
    o->mod_clock = 0;
    o->ahdsr_gain = o->busctrl_gain = o->snap_env = 1.0f;
    EventRec *r = o->rec;
    if (r && r->nahdsr) {
        free(o->ahdsr_states);
        o->ahdsr_states = calloc(r->nahdsr, sizeof(AhdsrState));
        AhdsrDef *defs = (AhdsrDef *)r->ahdsr;
        for (int k = 0; k < r->nahdsr; k++)
            ahdsr_trigger(&o->ahdsr_states[k], &defs[k], 0.0);
        o->ahdsr_gain = 1.0f;
        for (int k = 0; k < r->nahdsr; k++)
            o->ahdsr_gain *= ahdsr_contrib(&defs[k], o->ahdsr_states[k].cur);
    }
    if (r && r->nsnap_ahdsr) {
        free(o->snap_states);
        o->snap_states = calloc(r->nsnap_ahdsr, sizeof(AhdsrState));
        AhdsrDef *defs = (AhdsrDef *)r->snap_ahdsr;
        for (int k = 0; k < r->nsnap_ahdsr; k++)
            ahdsr_trigger(&o->snap_states[k], &defs[k], 0.0);
        o->snap_env = 1.0f;
        for (int k = 0; k < r->nsnap_ahdsr; k++)
            o->snap_env *= ahdsr_contrib(&defs[k], o->snap_states[k].cur);
    }
    if (r && r->nclips) {
        free(o->sheet_envs);
        o->sheet_envs = NULL;
        for (int k = 0; k < r->nclips; k++)
            if (r->clips[k].sheet_env) {
                o->sheet_envs = calloc(r->nclips, sizeof(AhdsrState));
                break;
            }
        free(o->clip_gains);
        free(o->clip_pitch);
        free(o->clip_rate);
        o->clip_gains = malloc(sizeof(float) * r->nclips);
        o->clip_pitch = malloc(sizeof(float) * r->nclips);
        o->clip_rate = malloc(sizeof(float) * r->nclips);
        for (int k = 0; k < r->nclips; k++)
            o->clip_gains[k] = o->clip_pitch[k] = o->clip_rate[k] = 1.0f;
        /* MODB type-1 trigger (pass 9b): one draw per clip modulator,
         * flattened in clip order; redrawn on every Start. */
        free(o->modb1_out);
        o->modb1_out = NULL;
        int nmdb1 = 0;
        for (int k = 0; k < r->nclips; k++) nmdb1 += r->clips[k].nmdr1;
        if (nmdb1) {
            o->modb1_out = malloc(sizeof(float) * nmdb1);
            int mi = 0;
            for (int k = 0; k < r->nclips; k++) {
                ClipModb1Def *mds = (ClipModb1Def *)r->clips[k].mdr1;
                for (int j = 0; j < r->clips[k].nmdr1; j++) o->modb1_out[mi++] = modb1_draw(&mds[j], r->clips[k].layer != 0);
            }
        }
    }
    /* Pass 20: initial-finalvalue semantics. Stock FMOD evaluates
     * param-driven gains from the values set before Start (seek
     * smoothing applies to changes while playing); native finals
     * still held defaults, so the first render block(s) played at
     * unity clip/busctrl gains (ambience var0 burst: bench native
     * renders 4096-frame blocks before the first Update). Snap
     * finals to values and evaluate gains once at Start. */
    if (o->rec && o->values && o->finals)
        for (int k = 0; k < o->rec->nparams; k++) o->finals[k] = o->values[k];
    inst_mod_update(o, 0.0);
    /* Pass 11: fresh sheet-layer state per Start (previous hidden
     * snapshot registrations are detached first). */
    if (r && r->nsheet_total) {
        sheet_detach_all(o);
        free(o->sheet_on);
        free(o->sheet_snap_st);
        o->sheet_on = calloc(r->nclips > 0 ? (size_t)r->nclips : 1, 1);
        o->sheet_snap_st = r->nsheet_snaps > 0
            ? calloc((size_t)r->nsheet_snaps, sizeof(SheetSnapState)) : NULL;
    }
    if (r && r->nscats) {
        free(o->scat_st);
        o->scat_st = calloc((size_t)r->nscats, sizeof(ScatterState));
        ScatterState *sts = (ScatterState *)o->scat_st;
        for (int i = 0; i < r->nscats; i++) sts[i].next_spawn = DSP_SEC;
    }
    snap_register(o);
    out_ensure();
    int nclips = r ? r->ntimeline : 0;
    int voiced = voices_start(o);
    if (o->pos > 0) {
        /* Marker start: shift voice windows so the render clock lines up
         * with the initial timeline position (pass 8). */
        pthread_mutex_lock(&VOICE_LOCK);
        for (Voice *v = (Voice *)o->voices; v; v = v->inext) v->mix0 -= (long)o->pos;
        pthread_mutex_unlock(&VOICE_LOCK);
    }
    /* Pass 11: initial sheet evaluation (layers already in range at
     * the finals values spawn now; later transitions run in Update).
     * After the marker shift so sheet windows stay aligned. */
    sheet_update(o, 0);
    scatter_update(o, 1);
    /* START_FAILED (pass 9a): stock FMOD fires it when a Start has
     * instruments to voice but none could sound - all conditions failing
     * at the current parameter values - and it REPLACES STARTING/
     * STARTED (live-trace arithmetic: 966 created = 562 STARTING + 404
     * START_FAILED, and a failed instance's full sequence is CREATED,
     * START_FAILED, DESTROYED; the pass-8 cast trace splits the same
     * way, 236 = 233 + 3). Oracle probes against 2.01.05 show it does
     * NOT fire for clip-less events (event:/explosion starts with
     * SOUND_PLAYED/STARTED through its EVIS layers) or snapshots (plain
     * STARTED), and a scan of all 956 named events at default parameters
     * fired it nowhere - so the trigger is condition failure, not clip
     * absence, and clip-less starts keep the normal path. (Pass 10:
     * the live START_FAILED set turned out to be the EVTB cooldown/
     * cap gate in start_gate above, not clip conditions - timeline
     * clips carry no INST-tail conditions in Noita's banks at all;
     * the tail-bearing instruments are PMLB parameter-sheet layers
     * (pass 11: spawned by sheet_update, excluded from this trigger
     * via ntimeline - sheet-only starts never START_FAILED, oracle
     * miner/death probe). This clip-condition trigger remains for
     * synthetic/EVIT-nested conditions.) Deviation from the brief: the brief's
     * "(or no clips)" half and "after the create/started checks"
     * ordering are contradicted by the probes above; the stock-verified
     * exclusive semantics are implemented instead. */
    if (pair_native_on() && r && r->max_dist > 0.0f) {
        double dx = o->pos3d[0] - LISTENER_POS[0], dy = o->pos3d[1] - LISTENER_POS[1], dz = o->pos3d[2] - LISTENER_POS[2];
        double d = sqrt(dx * dx + dy * dy + dz * dz);
        float att = rolloff_gain(r->min_dist, r->max_dist, r->rolloff, d);
        pair_nativef("op=start_3d path=%s dist=%g att=%g min=%g max=%g pos=%g,%g,%g listener=%g,%g,%g voiced=%d", r->path ? r->path : "?", d, (double)att, (double)r->min_dist, (double)r->max_dist, (double)o->pos3d[0], (double)o->pos3d[1], (double)o->pos3d[2], (double)LISTENER_POS[0], (double)LISTENER_POS[1], (double)LISTENER_POS[2], voiced);
    }
    if (nclips > 0 && voiced == 0) {
        int sheet_pass = 0;
        if (r) for (int k = 0; k < r->nclips; k++) if (conds_pass_finals(o, r->clips[k].cond)) sheet_pass++;
        pair_nativef("op=start_no_child path=%s nclips=%d ntimeline=%d sheet_pass=%d", r ? (r->path ? r->path : "?") : "?", r ? r->nclips : 0, nclips, sheet_pass);
        o->playing = 0;
        o->sf_fired = 1;
        fire(o, FM_EVENT_CALLBACK_START_FAILED, NULL);
        return FM_OK;
    }
    fire(o, FM_EVENT_CALLBACK_STARTING, NULL);
    fire_sound_played_crossed(o); /* pos-0 clips; oracle order (pass 8) */
    fire(o, FM_EVENT_CALLBACK_STARTED, NULL);
    o->started = 1;
    return FM_OK;
}
static FMOD_RESULT ei_stop(FMOD_STUDIO_EVENTINSTANCE *i, FMOD_STUDIO_STOP_MODE m) {
    Obj *o = O(i);
    /* Pass 7: ALLOWFADEOUT (mode 0) with AHDSR defs enters the
     * release segment; voices drain in Update until it completes. */
    if (m == 0 && o->playing && !o->releasing && o->rec &&
        (o->rec->nahdsr || o->rec->nsnap_ahdsr)) {
        o->releasing = 1;
        for (int k = 0; k < o->rec->nahdsr; k++)
            ahdsr_release(&o->ahdsr_states[k], o->mod_clock);
        for (int k = 0; k < o->rec->nsnap_ahdsr; k++)
            ahdsr_release(&o->snap_states[k], o->mod_clock);
        return FM_OK;
    }
    voices_fire_stopped_pending(o);
    voices_kill_instance(o, 0);
    sheet_detach_all(o);
    snap_unregister(o);
    if (o->playing) o->playing = 0;
    o->releasing = 0;
    if (o->started) fire(o, FM_EVENT_CALLBACK_STOPPED, NULL);
    return FM_OK;
}

static FMOD_RESULT bus_setpaused(FMOD_STUDIO_BUS *b, FMOD_BOOL p) {
    Obj *o = O(b);
    if (o->paused == (int)p) return FM_OK;
    o->paused = p;
    if (!strcasecmp(o->name, "bus:/lowpass")) LOWPASS_RETURN_PAUSED = p;
    return FM_OK;
}
static FMOD_RESULT bus_setvolume(FMOD_STUDIO_BUS *b, float v) {
    Obj *o = O(b);
    if (o->volume == v) return FM_OK;
    o->volume = v;
    if (!strcasecmp(o->name, "bus:/ambience+reverb")) WORLD_RETURN_VOLUME = v;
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
