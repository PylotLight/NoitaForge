/*
 * replay.c - Tier-2 offline scene replayer (pass 13).
 *
 * Parses a bridge trace (NOITAFORGE_AUDIO_TRACE=<file> from a live
 * scripted session) and re-drives its recorded API call stream
 * against the native skeleton offline, rendering the mix via
 * fmod_native_render (NOITAFORGE_NATIVE_AUDIO_WAV dump honoured).
 * No game process, no display, no audio device.
 *
 *   replay TRACE BANKDIR FMODDLL WAVOUT
 *
 * Timing: bridge timestamps (t=sec.ms, monotonic) drive the replay
 * clock: between lines, render+Update in 512-frame blocks. This
 * reproduces call ORDER and relative timing to ~ms;
 * it does not reproduce wall-clock jitter, frame pacing of the
 * guest, or load-dependent voice stealing (native replay has its
 * own cap/steal state). Callback outputs are recorded counting
 * only (per-instance PLAYED counts printed at end for diffing
 * against the source trace's cb_sound lines).
 *
 * Limits of existing traces: bus handles only appear in getBus
 * lines from the handle-logging fix (runtime/fmod.c); older
 * traces reconstruct the bus handle->path map by first-appearance
 * order on both sides (guest fetch order is stable per frame).
 * Lines without replayable args (queries, getTimelinePosition
 * samples) are skipped. SetParameterByID carries both ID halves.
 *
 * Build:
 *   clang -O1 -I runtime -o build/native/replay poc/fmod-engine/replay.c \
 *     runtime/fmod_native.c runtime/fmodbank.c runtime/fsb5.c \
 *     runtime/stb_vorbis.c -lm
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <math.h>
#include <unistd.h>

#include "fmod.h"

int fmod_native_render(float *out, int frames);
static const FmodApi *API = &FMOD_NATIVE_SKELETON;
static FMOD_STUDIO_SYSTEM *SYS;

typedef struct { uint32_t trace_h; FMOD_STUDIO_EVENTINSTANCE *inst; int played; } InstRec;
static InstRec *INSTS; static size_t NINSTS, CAPINSTS;
typedef struct { uint32_t trace_h; char *path; FMOD_STUDIO_BUS *bus; } BusRec;
static BusRec *BUSES; static size_t NBUSES, CAPBUSES;
typedef struct { char *name; FMOD_STUDIO_EVENTDESCRIPTION *desc; } DescRec;
static DescRec *DESCS; static size_t NDESC, CAPDESC;
static FMOD_CHANNELGROUP *MCG;
static FMOD_SYSTEM *CORE;
static double CLOCK_S; /* replay clock, seconds */

static FMOD_RESULT rec_cb(FMOD_STUDIO_EVENT_CALLBACK_TYPE type, FMOD_STUDIO_EVENTINSTANCE *ev, void *params) {
    (void)params;
    if (type == FM_EVENT_CALLBACK_SOUND_PLAYED) {
        for (size_t i = 0; i < NINSTS; i++)
            if (INSTS[i].inst == ev) { INSTS[i].played++; break; }
    }
    return FM_OK;
}

static InstRec *inst_find(uint32_t h) {
    for (size_t i = 0; i < NINSTS; i++) if (INSTS[i].trace_h == h) return &INSTS[i];
    if (NINSTS == CAPINSTS) { CAPINSTS = CAPINSTS ? CAPINSTS * 2 : 64; INSTS = realloc(INSTS, CAPINSTS * sizeof *INSTS); }
    InstRec *r = &INSTS[NINSTS++];
    memset(r, 0, sizeof *r);
    r->trace_h = h;
    return r;
}

static FMOD_STUDIO_EVENTDESCRIPTION *desc_for(const char *path) {
    for (size_t i = 0; i < NDESC; i++) if (!strcmp(DESCS[i].name, path)) return DESCS[i].desc;
    FMOD_STUDIO_EVENTDESCRIPTION *d = NULL;
    if (API->Studio_System_GetEvent(SYS, path, &d) || !d) return NULL;
    if (NDESC == CAPDESC) { CAPDESC = CAPDESC ? CAPDESC * 2 : 64; DESCS = realloc(DESCS, CAPDESC * sizeof *DESCS); }
    DESCS[NDESC].name = strdup(path);
    DESCS[NDESC].desc = d;
    return DESCS[NDESC++].desc;
}

static FMOD_STUDIO_BUS *bus_for_handle(uint32_t h) {
    for (size_t i = 0; i < NBUSES; i++) if (BUSES[i].trace_h == h) return BUSES[i].bus;
    return NULL;
}
static void bus_register(uint32_t h, const char *path) {
    FMOD_STUDIO_BUS *b = NULL;
    if (API->Studio_System_GetBus(SYS, path, &b) || !b) return;
    if (NBUSES == CAPBUSES) { CAPBUSES = CAPBUSES ? CAPBUSES * 2 : 16; BUSES = realloc(BUSES, CAPBUSES * sizeof *BUSES); }
    BUSES[NBUSES].trace_h = h;
    BUSES[NBUSES].path = strdup(path);
    BUSES[NBUSES].bus = b;
    NBUSES++;
}

static void advance_to(double target_s) {
    /* Pace blocks to ~realtime so producer threads decode ahead of
     * the render clock (fast-forward replay starves short voices). */
    float tmp[1024];
    while (CLOCK_S < target_s) {
        fmod_native_render(tmp, 512);
        (void)API->Studio_System_Update(SYS);
        CLOCK_S += 512.0 / 48000.0;
        usleep(9000);
    }
}

int main(int argc, char **argv) {
    if (argc < 5) {
        fprintf(stderr, "usage: replay TRACE BANKDIR FMODDLL WAVOUT\n");
        return 2;
    }
    const char *trace_path = argv[1];
    const char *bankdir = argv[2];
    const char *dll = argv[3];
    const char *wavout = argv[4];
    setenv("NOITAFORGE_NATIVE_BANKS", bankdir, 1);
    if (dll && strcmp(dll, "-")) setenv("NOITAFORGE_NATIVE_FMOD_DLL", dll, 1);
    setenv("NOITAFORGE_NATIVE_AUDIO_WAV", wavout, 1);
    unsetenv("NOITAFORGE_NATIVE_AUDIO_OUT");

    FILE *tf = fopen(trace_path, "r");
    if (!tf) { perror(trace_path); return 1; }

    FMOD_RESULT rc = API->Studio_System_Create(&SYS, 0x00020105);
    if (rc) { fprintf(stderr, "create %d\n", rc); return 1; }
    (void)API->Studio_System_GetCoreSystem(SYS, &CORE);
    if (CORE) (void)API->System_GetMasterChannelGroup(CORE, &MCG);
    rc = API->Studio_System_Initialize(SYS, 512, 0, 0, NULL);
    if (rc) { fprintf(stderr, "init %d\n", rc); return 1; }

    char *line = NULL; size_t capline = 0;
    ssize_t len;
    double t0 = -1;
    /* legacy bus-handle reconstruction state */
    char **legacy_paths = NULL; size_t nlp = 0, caplp = 0;
    uint32_t *legacy_handles = NULL; size_t nlh = 0, caplh = 0;
    while ((len = getline(&line, &capline, tf)) >= 0) {
        /* timestamp */
        double t = 0;
        char *sp = NULL;
        {
            char *eq = strchr(line, '=');
            if (!eq) continue;
            t = strtod(eq + 1, &sp);
            if (t0 < 0) t0 = t;
        }
        double rel = t - t0;
        if (rel > CLOCK_S) advance_to(rel);
        /* dispatch on line kind (second token) */
        char kind[64] = {0};
        if (sscanf(strchr(line, ' ') + 1, "%63s", kind) != 1) continue;
        if (!strcmp(kind, "loadBankFile")) {
            char p[1024];
            if (sscanf(strchr(line, ' ') + 1, "%*s %1023s", p) == 1) {
                const char *base = strrchr(p, '/');
                base = base ? base + 1 : p;
                char full[4096];
                snprintf(full, sizeof full, "%s/%s", bankdir, base);
                FMOD_STUDIO_BANK *bank = NULL;
                (void)API->Studio_System_LoadBankFile(SYS, full, 0, &bank);
            }
        } else if (!strcmp(kind, "getBus")) {
            char pth[256] = {0};
            unsigned int h = 0;
            const char *hp = strstr(line, "handle=");
            if (hp && sscanf(hp, "handle=%x", &h) == 1 && sscanf(strchr(line, ' ') + 1, "%*s %255s", pth) == 1) {
                bus_register(h, pth);
            } else if (hp) {
                /* shouldn't happen */
            } else {
                /* legacy: collect paths in order */
                if (sscanf(strchr(line, ' ') + 1, "%*s %255s", pth) == 1) {
                    int dup = 0;
                    for (size_t i = 0; i < nlp; i++) if (!strcmp(legacy_paths[i], pth)) dup = 1;
                    if (!dup) {
                        if (nlp == caplp) { caplp = caplp ? caplp * 2 : 16; legacy_paths = realloc(legacy_paths, caplp * sizeof *legacy_paths); }
                        legacy_paths[nlp++] = strdup(pth);
                    }
                }
            }
        } else if (!strcmp(kind, "bus_setVolume") || !strcmp(kind, "bus_setPaused")) {
            unsigned int h = 0; double v = 0;
            const char *hp = strstr(line, "handle=");
            const char *vp = strstr(line, "val=");
            if (hp) sscanf(hp, "handle=%x", &h);
            if (vp) sscanf(vp, "val=%lf", &v);
            FMOD_STUDIO_BUS *b = bus_for_handle(h);
            if (!b && h) {
                /* legacy heuristic: map by first-appearance order */
                size_t idx = nlh;
                int seen = 0;
                for (size_t i = 0; i < nlh; i++) if (legacy_handles[i] == h) seen = 1;
                if (!seen) {
                    if (nlh == caplh) { caplh = caplh ? caplh * 2 : 16; legacy_handles = realloc(legacy_handles, caplh * sizeof *legacy_handles); }
                    legacy_handles[nlh++] = h;
                    idx = nlh - 1;
                    if (idx < nlp) bus_register(h, legacy_paths[idx]);
                    b = bus_for_handle(h);
                }
            }
            if (b) {
                if (!strcmp(kind, "bus_setVolume"))
                    (void)API->Studio_Bus_SetVolume(b, (float)v);
                else
                    (void)API->Studio_Bus_SetPaused(b, (FMOD_BOOL)(int)v);
            }
        } else if (!strcmp(kind, "master_setVolume")) {
            double v = 1;
            const char *vp = strstr(line, "val=");
            if (vp) sscanf(vp, "val=%lf", &v);
            if (MCG) (void)API->ChannelGroup_SetVolume(MCG, (float)v);
        } else if (!strcmp(kind, "createInstance")) {
            char pth[512] = {0}; unsigned int h = 0;
            const char *hp = strstr(line, "handle=");
            if (hp) sscanf(hp, "handle=%x", &h);
            /* path is the token after createInstance */
            {
                const char *a = strstr(line, "createInstance ");
                if (a) sscanf(a + 15, "%511s", pth);
            }
            FMOD_STUDIO_EVENTDESCRIPTION *d = desc_for(pth);
            InstRec *ir = inst_find(h);
            if (d && !ir->inst)
                (void)API->Studio_EventDescription_CreateInstance(d, &ir->inst);
        } else if (!strcmp(kind, "ei_setCallback")) {
            unsigned int h = 0;
            const char *hp = strstr(line, "handle=");
            if (hp) sscanf(hp, "handle=%x", &h);
            InstRec *ir = inst_find(h);
            if (ir->inst) (void)API->Studio_EventInstance_SetCallback(ir->inst, rec_cb, 0xffffffffu);
        } else if (!strcmp(kind, "set3DAttributes")) {
            unsigned int h = 0; double x = 0, y = 0, z = 0;
            const char *hp = strstr(line, "handle=");
            const char *pp = strstr(line, "pos=");
            if (hp) sscanf(hp, "handle=%x", &h);
            if (pp) sscanf(pp, "pos=%lf,%lf,%lf", &x, &y, &z);
            InstRec *ir = inst_find(h);
            if (ir->inst) {
                FMOD_3D_ATTRIBUTES a;
                memset(&a, 0, sizeof a);
                a.position.x = (float)x; a.position.y = (float)y; a.position.z = (float)z;
                a.forward.z = 1; a.up.y = 1;
                (void)API->Studio_EventInstance_Set3DAttributes(ir->inst, &a);
            }
        } else if (!strcmp(kind, "ei_setVolume")) {
            unsigned int h = 0; double v = 1;
            const char *hp = strstr(line, "handle="); const char *vp = strstr(line, "val=");
            if (hp) sscanf(hp, "handle=%x", &h);
            if (vp) sscanf(vp, "val=%lf", &v);
            InstRec *ir = inst_find(h);
            if (ir->inst) (void)API->Studio_EventInstance_SetVolume(ir->inst, (float)v);
        } else if (!strcmp(kind, "setParameterByName")) {
            unsigned int h = 0; char nm[256] = {0}; double v = 0; int seek = 0;
            const char *hp = strstr(line, "handle=");
            const char *np = strstr(line, "name=");
            const char *vp = strstr(line, "val=");
            const char *sp2 = strstr(line, "seek=");
            if (hp) sscanf(hp, "handle=%x", &h);
            if (np) sscanf(np, "name=%255s", nm);
            if (vp) sscanf(vp, "val=%lf", &v);
            if (sp2) sscanf(sp2, "seek=%d", &seek);
            InstRec *ir = inst_find(h);
            if (ir->inst) (void)API->Studio_EventInstance_SetParameterByName(ir->inst, nm, (float)v, (FMOD_BOOL)seek);
        } else if (!strcmp(kind, "setParameterByID")) {
            unsigned int h = 0, i1 = 0, i2 = 0; double v = 0;
            const char *hp = strstr(line, "handle=");
            const char *ip = strstr(line, "id=");
            const char *vp = strstr(line, "val=");
            if (hp) sscanf(hp, "handle=%x", &h);
            if (ip) sscanf(ip, "id=%x/%x", &i1, &i2);
            if (vp) sscanf(vp, "val=%lf", &v);
            InstRec *ir = inst_find(h);
            if (ir->inst) {
                FMOD_STUDIO_PARAMETER_ID id = {i1, i2};
                (void)API->Studio_EventInstance_SetParameterByID(ir->inst, id, (float)v, 0);
            }
        } else if (!strcmp(kind, "setListenerAttributes")) {
            double x = 0, y = 0, z = 0;
            const char *pp = strstr(line, "pos=");
            if (pp) sscanf(pp, "pos=%lf,%lf,%lf", &x, &y, &z);
            FMOD_3D_ATTRIBUTES a;
            memset(&a, 0, sizeof a);
            a.position.x = (float)x; a.position.y = (float)y; a.position.z = (float)z;
            a.forward.z = 1; a.up.y = 1;
            (void)API->Studio_System_SetListenerAttributes(SYS, 0, &a, NULL);
        } else if (!strcmp(kind, "setTimelinePosition")) {
            unsigned int h = 0; int pos = 0;
            const char *hp = strstr(line, "handle=");
            const char *qp = strstr(line, "pos=");
            if (hp) sscanf(hp, "handle=%x", &h);
            if (qp) sscanf(qp, "pos=%d", &pos);
            InstRec *ir = inst_find(h);
            if (ir->inst) (void)API->Studio_EventInstance_SetTimelinePosition(ir->inst, pos);
        } else if (!strcmp(kind, "start")) {
            unsigned int h = 0;
            const char *hp = strstr(line, "handle=");
            if (hp) sscanf(hp, "handle=%x", &h);
            InstRec *ir = inst_find(h);
            if (ir->inst) (void)API->Studio_EventInstance_Start(ir->inst);
        } else if (!strcmp(kind, "stop")) {
            unsigned int h = 0, mode = 1;
            const char *hp = strstr(line, "handle=");
            const char *mp = strstr(line, "mode=");
            if (hp) sscanf(hp, "handle=%x", &h);
            if (mp) sscanf(mp, "mode=%u", &mode);
            InstRec *ir = inst_find(h);
            if (ir->inst) (void)API->Studio_EventInstance_Stop(ir->inst, (FMOD_STUDIO_STOP_MODE)mode);
        } else if (!strcmp(kind, "release")) {
            unsigned int h = 0;
            const char *hp = strstr(line, "handle=");
            if (hp) sscanf(hp, "handle=%x", &h);
            InstRec *ir = inst_find(h);
            if (ir->inst) { (void)API->Studio_EventInstance_Release(ir->inst); ir->inst = NULL; }
        }
        /* all other lines (queries, callbacks, getEvent, ...) ignored */
    }
    /* tail: 2 s of render so final sounds/ring flush are captured */
    advance_to(CLOCK_S + 2.0);
    fprintf(stderr, "replay: %zu instances, played counts:\n", NINSTS);
    for (size_t i = 0; i < NINSTS; i++)
        fprintf(stderr, "  handle=%#x played=%d\n", INSTS[i].trace_h, INSTS[i].played);
    (void)API->Studio_System_Release(SYS);
    fclose(tf);
    return 0;
}
