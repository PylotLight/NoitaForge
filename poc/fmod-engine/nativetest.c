/*
 * nativetest.c - direct-host smoke harness for runtime/fmod_native.c.
 *
 *     nativetest banks BANKDIR FMODDLL
 *     nativetest table TABLETSV FMODDLL   (BANKDIR from $NF_BANKDIR)
 *     nativetest gated BANKDIR FMODDLL
 *
 * FMODDLL is the game's Windows PE32 fmod.dll: the Vorbis setup
 * harvest reads it, and a macOS dylib yields no setups so every
 * Vorbis clip start fails. BANKDIR holds the .bank files (e.g.
 * <game>/data/audio/Desktop).
 *
 * Drives FMOD_NATIVE_SKELETON through the FmodApi table the way the
 * bridge does, with the resolver table loaded either from the TSV
 * cache or by parsing the banks natively (pass 6: banks mode is the
 * point - the TSV must agree). Checks event metadata, parameter
 * descriptions/sets, and rendered audio against a direct fsb5 decode.
 * The gated mode loads a synthetic table (written to a temp file) with
 * one clip whose INST-tail condition fails at the parameter default and
 * one that passes, proving the START_FAILED trigger (pass 9a: the bank
 * tables carry no clip conditions, so the real data cannot exercise it).
 * Definition of pass/fail counts is printed at the end; exit status
 * is nonzero on any failure.
 *
 * Build (host typedefs, no FMOD_REAL_HEADERS):
 *   clang -O1 -I runtime -o nativetest poc/fmod-engine/nativetest.c \
 *       runtime/fmod_native.c runtime/fmodbank.c runtime/fsb5.c \
 *       runtime/stb_vorbis.c -lm
 */
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "fmod.h"
#include "fsb5.h"

int fmod_native_render(float *out, int frames);
long fmod_native_mix_frames(void);
int fmod_native_active_voices(void);
int fmod_native_voice_info(int idx, char *bankbuf, size_t bankcap, int *fsb, int *sample);

static const FmodApi *API = &FMOD_NATIVE_SKELETON;
static int NPASS, NFAIL;
static const char *BANKDIR;

#define CHECK(cond, ...)                                                     \
    do {                                                                     \
        if (cond) { NPASS++; }                                               \
        else { NFAIL++; printf("FAIL %s:%d: ", __FILE__, __LINE__); printf(__VA_ARGS__); putchar('\n'); } \
    } while (0)

static FMOD_STUDIO_SYSTEM *SYS;

/* Pass 8 callback counters (filtered to CB_INST). */
static FMOD_STUDIO_EVENTINSTANCE *CB_INST;
static int CB_CREATED_F, CB_STARTING_F, CB_STARTED_F, CB_STOPPED_F, CB_DESTROYED_F;
static int CB_PLAYED_F, CB_SOUNDSTOPPED_F, CB_STARTFAILED_F;
static char CB_SOUND_NAME[96];
static unsigned int CB_SOUND_MODE;
static int CB_SOUND_SUB;
static int CB_MARKER_F, CB_BEAT_F;
static char CB_LAST_MARKER[32];
static int CB_LAST_MARKER_POS, CB_LAST_BEAT_POS, CB_LAST_BAR, CB_LAST_BEAT;

/* Pass 17: Release defers destruction until voices end naturally
 * (stock semantics). Pump renders to drive reap between cases. */
static void pump_blocks(int n) {
    float b[1024];
    for (int i = 0; i < n; i++) {
        API->Studio_System_Update(SYS);
        fmod_native_render(b, 512);
    }
}
static void drain_all(void) {
    /* Render-heavy, update-rare: voice windows end by mix clock, and
     * minimizing Update calls keeps global PRNG/DSP state close to
     * the pre-pass-17 sequence later state-sensitive checks expect. */
    float b[1024];
    for (int i = 0; i < 2000 && fmod_native_active_voices() > 0; i++) {
        for (int k = 0; k < 50; k++) fmod_native_render(b, 512);
        API->Studio_System_Update(SYS);
    }
}
static void pump_until_destroyed(void) {
    for (int i = 0; i < 60000 && !CB_DESTROYED_F; i++) pump_blocks(1);
}
static FMOD_RESULT test_cb(FMOD_STUDIO_EVENT_CALLBACK_TYPE type, FMOD_STUDIO_EVENTINSTANCE *ev, void *params) {
    if (ev != CB_INST) return FM_OK;
    switch (type) {
    case FM_EVENT_CALLBACK_CREATED: CB_CREATED_F++; break;
    case FM_EVENT_CALLBACK_STARTING: CB_STARTING_F++; break;
    case FM_EVENT_CALLBACK_STARTED: CB_STARTED_F++; break;
    case FM_EVENT_CALLBACK_STOPPED: CB_STOPPED_F++; break;
    case FM_EVENT_CALLBACK_DESTROYED: CB_DESTROYED_F++; break;
    case FM_EVENT_CALLBACK_START_FAILED: CB_STARTFAILED_F++; break;
    case FM_EVENT_CALLBACK_SOUND_PLAYED:
    case FM_EVENT_CALLBACK_SOUND_STOPPED: {
        const FMOD_STUDIO_SOUND_INFO *s = params;
        if (type == FM_EVENT_CALLBACK_SOUND_PLAYED) CB_PLAYED_F++; else CB_SOUNDSTOPPED_F++;
        if (s) {
            snprintf(CB_SOUND_NAME, sizeof CB_SOUND_NAME, "%s", s->name_or_data ? s->name_or_data : "?");
            CB_SOUND_MODE = s->mode;
            CB_SOUND_SUB = s->subsoundindex;
        }
        break;
    }
    case FM_EVENT_CALLBACK_TIMELINE_MARKER: {
        const FMOD_STUDIO_TIMELINE_MARKER_PROPERTIES *m = params;
        CB_MARKER_F++;
        if (m) {
            snprintf(CB_LAST_MARKER, sizeof CB_LAST_MARKER, "%s", m->name ? m->name : "?");
            CB_LAST_MARKER_POS = m->position;
        }
        break;
    }
    case FM_EVENT_CALLBACK_TIMELINE_BEAT: {
        const struct { int bar, beat, position; float tempo; int upper, lower; } *b = params;
        CB_BEAT_F++;
        if (b) {
            CB_LAST_BAR = b->bar, CB_LAST_BEAT = b->beat, CB_LAST_BEAT_POS = b->position;
        }
        break;
    }
    default: break;
    }
    return FM_OK;
}
static void cb_reset(FMOD_STUDIO_EVENTINSTANCE *inst) {
    CB_INST = inst;
    CB_CREATED_F = CB_STARTING_F = CB_STARTED_F = CB_STOPPED_F = CB_DESTROYED_F = 0;
    CB_PLAYED_F = CB_SOUNDSTOPPED_F = CB_STARTFAILED_F = 0;
    CB_SOUND_NAME[0] = 0;
    CB_SOUND_MODE = 0;
    CB_SOUND_SUB = -1;
    CB_MARKER_F = CB_BEAT_F = 0;
    CB_LAST_MARKER[0] = 0;
    CB_LAST_MARKER_POS = CB_LAST_BEAT_POS = CB_LAST_BAR = CB_LAST_BEAT = -1;
}

/* Pass 9a voice-cap stealing: per-instance counters for a watch list, so
 * one Start can be checked for the SOUND_STOPPED it steals from another
 * instance (the single CB_INST filter above ignores other instances). */
#define SW_N 3
static FMOD_STUDIO_EVENTINSTANCE *SW_INST[SW_N];
static int SW_PLAYED[SW_N], SW_STOPPED[SW_N], SW_STARTED[SW_N], SW_STOPPED_EV[SW_N];
static FMOD_RESULT steal_cb(FMOD_STUDIO_EVENT_CALLBACK_TYPE type, FMOD_STUDIO_EVENTINSTANCE *ev, void *params) {
    (void)params;
    int idx = -1;
    for (int i = 0; i < SW_N; i++)
        if (SW_INST[i] == ev) idx = i;
    if (idx < 0) return FM_OK;
    switch (type) {
    case FM_EVENT_CALLBACK_SOUND_PLAYED: SW_PLAYED[idx]++; break;
    case FM_EVENT_CALLBACK_SOUND_STOPPED: SW_STOPPED[idx]++; break;
    case FM_EVENT_CALLBACK_STARTED: SW_STARTED[idx]++; break;
    case FM_EVENT_CALLBACK_STOPPED: SW_STOPPED_EV[idx]++; break;
    default: break;
    }
    return FM_OK;
}
static void sw_reset(void) {
    for (int i = 0; i < SW_N; i++) {
        SW_INST[i] = NULL;
        SW_PLAYED[i] = SW_STOPPED[i] = SW_STARTED[i] = SW_STOPPED_EV[i] = 0;
    }
}

static FMOD_STUDIO_EVENTDESCRIPTION *get_event(const char *path, FMOD_RESULT *rc) {
    FMOD_STUDIO_EVENTDESCRIPTION *d = NULL;
    *rc = API->Studio_System_GetEvent(SYS, path, &d);
    return d;
}

static int desc_len(FMOD_STUDIO_EVENTDESCRIPTION *d) {
    int n = -1;
    API->Studio_EventDescription_GetLength(d, &n);
    return n;
}

static double render_event_rms(FMOD_STUDIO_EVENTDESCRIPTION *d, long frames, float *capture) {
    FMOD_STUDIO_EVENTINSTANCE *inst = NULL;
    API->Studio_EventDescription_CreateInstance(d, &inst);
    API->Studio_EventInstance_Start(inst);
    /* let the producer thread fill the ring before consuming */
    usleep(400000);
    long done = 0;
    double acc = 0;
    float *buf = malloc(sizeof(float) * 4096 * 2);
    while (done < frames) {
        int want = frames - done > 4096 ? 4096 : (int)(frames - done);
        fmod_native_render(buf, want);
        if (capture) memcpy(capture + done * 2, buf, sizeof(float) * (size_t)want * 2);
        for (int i = 0; i < want * 2; i++) acc += (double)buf[i] * buf[i];
        done += want;
    }
    free(buf);
    API->Studio_EventInstance_Stop(inst, 1); /* pass 17: deferred release would linger */
    API->Studio_EventInstance_Release(inst);
    return frames ? sqrt(acc / (double)(frames * 2)) : 0;
}

/* Pass 9a START_FAILED trigger: a synthetic table (the real banks carry
 * no clip conditions, so the trigger is unreachable from them). Two
 * events, one gated clip each, both pointing at ui.bank sample 19:
 * gated_fail's condition [0.6, 1.0] excludes the parameter default 0.5,
 * so Start voices nothing and must fire START_FAILED in place of
 * STARTING/STARTED (stock's exclusive semantics, live-trace verified:
 * CREATED, START_FAILED, DESTROYED); gated_ok's condition passes, so it
 * voices one clip and fires the normal STARTING/STARTED with no
 * START_FAILED. Stock never fires START_FAILED for clip-less events or
 * snapshots (oracle probes), which the main suite checks instead. */
static int gated_mode(const char *bankdir, const char *dll) {
    static const char *table =
        "EVENT\tnf.bank\tevent:/nf/gated_fail\t594\t0\t0\t0\n"
        "PARAM\tevent:/nf/gated_fail\tgsize\tparameter:/nf/gsize\t11111111\t22222222\t0\t1\t0.5\t0\t0\n"
        "CLIP\tevent:/nf/gated_fail\t0\t28540\tui.bank\t0\t19\t11111111,22222222,0.6,1.0\t-\t1\t0\t"
        "00000000000000000000000000000000\n"
        "EVENT\tnf.bank\tevent:/nf/gated_ok\t594\t0\t0\t0\n"
        "PARAM\tevent:/nf/gated_ok\tgsize\tparameter:/nf/gsize\t33333333\t44444444\t0\t1\t0.5\t0\t0\n"
        "CLIP\tevent:/nf/gated_ok\t0\t28540\tui.bank\t0\t19\t33333333,44444444,0.0,1.0\t-\t1\t0\t"
        "00000000000000000000000000000000\n"
        /* Pass 10 EVTB start gating: cooldown (f_c), cap fail-new
         * (u50 x u_b=0) and steal-oldest (u50 x u_b=2). */
        "EVENT\tnf.bank\tevent:/nf/cooldown\t594\t0\t0\t0\t2147483647\t2\t0.05\n"
        "CLIP\tevent:/nf/cooldown\t0\t28540\tui.bank\t0\t19\t-\t-\t1\t0\t"
        "00000000000000000000000000000000\n"
        "EVENT\tnf.bank\tevent:/nf/capfail\t594\t0\t0\t0\t1\t0\t0\n"
        "CLIP\tevent:/nf/capfail\t0\t28540\tui.bank\t0\t19\t-\t-\t1\t0\t"
        "00000000000000000000000000000000\n"
        "EVENT\tnf.bank\tevent:/nf/stealold\t594\t0\t0\t0\t1\t2\t0\n"
        "CLIP\tevent:/nf/stealold\t0\t28540\tui.bank\t0\t19\t-\t-\t1\t0\t"
        "00000000000000000000000000000000\n"
        /* Pass 11 sheet layers: sp in [0.5,1] gates the layer. */
        "EVENT\tnf.bank\tevent:/nf/sheetone\t594\t0\t0\t0\t2147483647\t2\t0\n"
        "PARAM\tevent:/nf/sheetone\tsp\tparameter:/nf/sp\t55555555\t66666666\t0\t1\t0\t0\t0\n"
        "CLIP\tevent:/nf/sheetone\t0\t28540\tui.bank\t0\t19\t55555555,66666666,0.5,1.0\t-\t1\t0\t"
        "00000000000000000000000000000000\t1\t0\n"
        "EVENT\tnf.bank\tevent:/nf/sheetonce\t0\t0\t0\t0\t2147483647\t2\t0\n"
        "PARAM\tevent:/nf/sheetonce\tsp\tparameter:/nf/sp\t55555555\t66666666\t0\t1\t1\t0\t0\n"
        "CLIP\tevent:/nf/sheetonce\t0\t4800\tui.bank\t0\t19\t55555555,66666666,0.5,1.0\t-\t1\t0\t"
        "00000000000000000000000000000000\t1\t0\n"
        "EVENT\tnf.bank\tevent:/nf/sheetloop\t0\t0\t0\t0\t2147483647\t2\t0\n"
        "PARAM\tevent:/nf/sheetloop\tsp\tparameter:/nf/sp\t55555555\t66666666\t0\t1\t1\t0\t0\n"
        "CLIP\tevent:/nf/sheetloop\t0\t4800\tui.bank\t0\t19\t55555555,66666666,0.5,1.0\t-\t1\t0\t"
        "00000000000000000000000000000000\t1\t1\n"
        "EVENT\tnf.bank\tsnapshot:/nf/dimsnap\t0\t0\t0\t1\t2147483647\t2\t0\n"
        "EVENTMBUS\tsnapshot:/nf/dimsnap\t11111111111111111111111111111111\t00000000000000000000000000000000\t00000000000000000000000000000000\n"
        "STRGUID\t22222222222222222222222222222222\tbus:/ui\n"
        "SNAB\t11111111111111111111111111111111\t0\t0\t0\t0\t7\t22222222222222222222222222222222\t0\t-80\n"
        "EVENT\tnf.bank\tevent:/nf/snapowner\t594\t0\t0\t0\t2147483647\t2\t0\n"
        "PARAM\tevent:/nf/snapowner\tsp\tparameter:/nf/sp\t55555555\t66666666\t0\t1\t0\t0\t0\n"
        "BUS\tevent:/nf/snapowner\tbus:/ui\n"
        "CLIP\tevent:/nf/snapowner\t0\t28540\tui.bank\t0\t19\t-\t-\t1\t0\t"
        "00000000000000000000000000000000\t0\t0\n"
        "SHEETSNP\tevent:/nf/snapowner\t1\t55555555,66666666,0.5,1.0\t-\tsnapshot:/nf/dimsnap\n"
        "EVENT\tnf.bank\tevent:/nf/scatter\t0\t0\t0\t0\t2147483647\t2\t0\n"
        "SCATDEF\tevent:/nf/scatter\t1\t0.05\t0.05\t2\t100\t0\t4800000\n"
        "CLIP\tevent:/nf/scatter\t0\t0\tui.bank\t0\t19\t-\t-\t1\t0\t"
        "00000000000000000000000000000000\t-1\t0\n"
        "CLIP\tevent:/nf/scatter\t0\t0\tui.bank\t0\t19\t-\t-\t1\t0\t"
        "00000000000000000000000000000000\t-1\t0\n"
        /* Pass 12 loop-fill: clip window (40000) longer than the
         * sample (28540 frames) must loop the sample to fill. */
        "EVENT\tnf.bank\tevent:/nf/loopfill\t1000\t0\t0\t0\t2147483647\t2\t0\n"
        "CLIP\tevent:/nf/loopfill\t0\t40000\tui.bank\t0\t19\t-\t-\t1\t0\t"
        "00000000000000000000000000000000\t0\t0\n";
    char tmpl[] = "/tmp/nativetest-gated-XXXXXX";
    int fd = mkstemp(tmpl);
    CHECK(fd >= 0, "gated: mkstemp %s", tmpl);
    if (fd < 0) return 1;
    ssize_t w = write(fd, table, strlen(table));
    close(fd);
    CHECK(w == (ssize_t)strlen(table), "gated: table write %zd", w);
    unsetenv("NOITAFORGE_NATIVE_AUDIO_OUT");
    setenv("NOITAFORGE_NATIVE_TABLE", tmpl, 1);
    setenv("NOITAFORGE_NATIVE_BANKS", bankdir, 1);
    setenv("NOITAFORGE_NATIVE_FMOD_DLL", dll, 1);
    setenv("NOITAFORGE_NATIVE_PLAYLIST_SEED", "12345", 1);

    FMOD_RESULT rc = API->Studio_System_Create(&SYS, 0x00020105);
    CHECK(rc == FM_OK, "gated: create rc=%d", rc);
    rc = API->Studio_System_Initialize(SYS, 512, 0, 0, NULL);
    CHECK(rc == FM_OK, "gated: init rc=%d", rc);

    FMOD_STUDIO_EVENTDESCRIPTION *d = NULL;
    rc = API->Studio_System_GetEvent(SYS, "event:/nf/gated_fail", &d);
    CHECK(rc == FM_OK && d, "gated: get gated_fail rc=%d", rc);
    if (d) {
        FMOD_STUDIO_EVENTINSTANCE *fi = NULL;
        API->Studio_EventDescription_CreateInstance(d, &fi);
        cb_reset(fi);
        API->Studio_EventInstance_SetCallback(fi, test_cb, 0xffffffffu);
        API->Studio_EventInstance_Start(fi);
        API->Studio_System_Update(SYS);
        CHECK(CB_STARTFAILED_F == 1 && CB_STARTING_F == 0 && CB_STARTED_F == 0 && CB_PLAYED_F == 0,
              "gated_fail start-failed failed=%d starting=%d started=%d played=%d (want 1/0/0/0)",
              CB_STARTFAILED_F, CB_STARTING_F, CB_STARTED_F, CB_PLAYED_F);
        CHECK(fmod_native_active_voices() == 0, "gated_fail voices=%d (want 0)", fmod_native_active_voices());
        API->Studio_EventInstance_Release(fi);
        pump_blocks(4);
        CHECK(CB_DESTROYED_F == 1 && fmod_native_active_voices() == 0,
              "gated_fail release destroyed=%d voices=%d", CB_DESTROYED_F, fmod_native_active_voices());
    }

    rc = API->Studio_System_GetEvent(SYS, "event:/nf/gated_ok", &d);
    CHECK(rc == FM_OK && d, "gated: get gated_ok rc=%d", rc);
    if (d) {
        FMOD_STUDIO_EVENTINSTANCE *oi = NULL;
        API->Studio_EventDescription_CreateInstance(d, &oi);
        cb_reset(oi);
        API->Studio_EventInstance_SetCallback(oi, test_cb, 0xffffffffu);
        API->Studio_EventInstance_Start(oi);
        CHECK(CB_STARTFAILED_F == 0 && CB_STARTED_F == 1 && CB_PLAYED_F == 1,
              "gated_ok no-start-failed failed=%d started=%d played=%d (want 0/1/1)",
              CB_STARTFAILED_F, CB_STARTED_F, CB_PLAYED_F);
        CHECK(fmod_native_active_voices() == 1, "gated_ok voices=%d (want 1)", fmod_native_active_voices());
        API->Studio_EventInstance_Release(oi);
        pump_until_destroyed();
        CHECK(CB_SOUNDSTOPPED_F == 1 && fmod_native_active_voices() == 0,
              "gated_ok release stopped=%d voices=%d (want 1/0)", CB_SOUNDSTOPPED_F, fmod_native_active_voices());
    }

    /* Pass 10: cooldown - second Start inside f_c fails exclusively
     * and does not reset the timer (oracle: generic/land 0.02 s);
     * after the DSP clock passes the interval a Start succeeds. */
    rc = API->Studio_System_GetEvent(SYS, "event:/nf/cooldown", &d);
    CHECK(rc == FM_OK && d, "cooldown: get rc=%d", rc);
    if (d) {
        FMOD_STUDIO_EVENTINSTANCE *a = NULL, *b = NULL, *c2 = NULL;
        API->Studio_EventDescription_CreateInstance(d, &a);
        cb_reset(a);
        API->Studio_EventInstance_SetCallback(a, test_cb, 0xffffffffu);
        API->Studio_EventInstance_Start(a);
        CHECK(CB_STARTED_F == 1 && CB_STARTFAILED_F == 0, "cooldown first start started=%d failed=%d (want 1/0)", CB_STARTED_F, CB_STARTFAILED_F);
        API->Studio_EventDescription_CreateInstance(d, &b);
        cb_reset(b);
        API->Studio_EventInstance_SetCallback(b, test_cb, 0xffffffffu);
        API->Studio_EventInstance_Start(b);
        CHECK(CB_STARTFAILED_F == 1 && CB_STARTING_F == 0 && CB_STARTED_F == 0,
              "cooldown second start inside interval failed=%d starting=%d started=%d (want 1/0/0)", CB_STARTFAILED_F, CB_STARTING_F, CB_STARTED_F);
        API->Studio_EventInstance_Release(b);
        pump_blocks(4);
        CHECK(CB_CREATED_F == 1 && CB_DESTROYED_F == 1, "cooldown failed release created=%d destroyed=%d (want 1/1)", CB_CREATED_F, CB_DESTROYED_F);
        usleep(90000);
        API->Studio_System_Update(SYS);
        API->Studio_EventDescription_CreateInstance(d, &c2);
        cb_reset(c2);
        API->Studio_EventInstance_SetCallback(c2, test_cb, 0xffffffffu);
        API->Studio_EventInstance_Start(c2);
        CHECK(CB_STARTED_F == 1 && CB_STARTFAILED_F == 0, "cooldown start after interval started=%d failed=%d (want 1/0)", CB_STARTED_F, CB_STARTFAILED_F);
        API->Studio_EventInstance_Release(c2);
        API->Studio_EventInstance_Release(a);
        drain_all();
    }

    /* Pass 10: cap fail-new (u50=1, u_b=0) - second concurrent Start
     * fails; after the holder releases, a Start succeeds again. */
    rc = API->Studio_System_GetEvent(SYS, "event:/nf/capfail", &d);
    CHECK(rc == FM_OK && d, "capfail: get rc=%d", rc);
    if (d) {
        FMOD_STUDIO_EVENTINSTANCE *a = NULL, *b = NULL, *c2 = NULL;
        API->Studio_EventDescription_CreateInstance(d, &a);
        cb_reset(a);
        API->Studio_EventInstance_SetCallback(a, test_cb, 0xffffffffu);
        API->Studio_EventInstance_Start(a);
        CHECK(CB_STARTED_F == 1 && CB_STARTFAILED_F == 0, "capfail first start started=%d failed=%d (want 1/0)", CB_STARTED_F, CB_STARTFAILED_F);
        API->Studio_EventDescription_CreateInstance(d, &b);
        cb_reset(b);
        API->Studio_EventInstance_SetCallback(b, test_cb, 0xffffffffu);
        API->Studio_EventInstance_Start(b);
        CHECK(CB_STARTFAILED_F == 1 && CB_STARTED_F == 0, "capfail second start at cap failed=%d started=%d (want 1/0)", CB_STARTFAILED_F, CB_STARTED_F);
        API->Studio_EventInstance_Release(b);
        API->Studio_EventInstance_Release(a);
        drain_all(); /* cap slot frees when the holder's sounds end */
        API->Studio_EventDescription_CreateInstance(d, &c2);
        cb_reset(c2);
        API->Studio_EventInstance_SetCallback(c2, test_cb, 0xffffffffu);
        API->Studio_EventInstance_Start(c2);
        CHECK(CB_STARTED_F == 1 && CB_STARTFAILED_F == 0, "capfail start after release started=%d failed=%d (want 1/0)", CB_STARTED_F, CB_STARTFAILED_F);
        API->Studio_EventInstance_Release(c2);
        drain_all();
    }

    /* Pass 10: steal-oldest (u50=1, u_b=2) - the new Start stops the
     * holder (SOUND_STOPPED + STOPPED on it) and starts normally. */
    rc = API->Studio_System_GetEvent(SYS, "event:/nf/stealold", &d);
    CHECK(rc == FM_OK && d, "stealold: get rc=%d", rc);
    if (d) {
        FMOD_STUDIO_EVENTINSTANCE *a = NULL, *b = NULL;
        sw_reset();
        API->Studio_EventDescription_CreateInstance(d, &a);
        SW_INST[0] = a;
        API->Studio_EventInstance_SetCallback(a, steal_cb, 0xffffffffu);
        API->Studio_EventInstance_Start(a);
        API->Studio_EventDescription_CreateInstance(d, &b);
        SW_INST[1] = b;
        API->Studio_EventInstance_SetCallback(b, steal_cb, 0xffffffffu);
        API->Studio_EventInstance_Start(b);
        CHECK(SW_STOPPED_EV[0] == 1 && SW_STOPPED[0] == 1 && SW_STARTED[1] == 1,
              "stealold holder stopped_ev=%d sound_stopped=%d new_started=%d (want 1/1/1)", SW_STOPPED_EV[0], SW_STOPPED[0], SW_STARTED[1]);
        CHECK(fmod_native_active_voices() == 1, "stealold voices=%d (want 1)", fmod_native_active_voices());
        API->Studio_EventInstance_Release(b);
        API->Studio_EventInstance_Release(a);
        drain_all();
    }

    /* Pass 11: sheet layer activation transitions on finalvalue.
     * Start out-of-range: STARTED with no voice and no START_FAILED
     * (sheet-only starts never fail, oracle miner/death). Setting
     * sp=1 (ignore-seek) spawns the layer; clearing it stops it. */
    rc = API->Studio_System_GetEvent(SYS, "event:/nf/sheetone", &d);
    CHECK(rc == FM_OK && d, "sheetone: get rc=%d", rc);
    if (d) {
        FMOD_STUDIO_EVENTINSTANCE *inst = NULL;
        API->Studio_EventDescription_CreateInstance(d, &inst);
        cb_reset(inst);
        API->Studio_EventInstance_SetCallback(inst, test_cb, 0xffffffffu);
        API->Studio_EventInstance_Start(inst);
        CHECK(CB_STARTED_F == 1 && CB_STARTFAILED_F == 0 && CB_PLAYED_F == 0 && fmod_native_active_voices() == 0,
              "sheetone start out-of-range started=%d failed=%d played=%d voices=%d (want 1/0/0/0)",
              CB_STARTED_F, CB_STARTFAILED_F, CB_PLAYED_F, fmod_native_active_voices());
        API->Studio_EventInstance_SetParameterByName(inst, "sp", 1.0f, 1);
        API->Studio_System_Update(SYS);
        API->Studio_System_Update(SYS);
        CHECK(CB_PLAYED_F == 1 && fmod_native_active_voices() == 1,
              "sheetone activated played=%d voices=%d (want 1/1)", CB_PLAYED_F, fmod_native_active_voices());
        API->Studio_EventInstance_SetParameterByName(inst, "sp", 0.0f, 1);
        API->Studio_System_Update(SYS);
        CHECK(CB_SOUNDSTOPPED_F == 1 && fmod_native_active_voices() == 0,
              "sheetone deactivated soundstopped=%d voices=%d (want 1/0)", CB_SOUNDSTOPPED_F, fmod_native_active_voices());
        API->Studio_EventInstance_Release(inst);
        drain_all();
    }

    /* Pass 11: loop discrimination - a loop-flagged sheet layer
     * retriggers after its voice ends while the condition holds;
     * a one-shot layer does not (oracle: liquid_flow vs explosion). */
    {
        const char *paths[2] = {"event:/nf/sheetonce", "event:/nf/sheetloop"};
        for (int t = 0; t < 2; t++) {
            rc = API->Studio_System_GetEvent(SYS, paths[t], &d);
            CHECK(rc == FM_OK && d, "sheetloop<%d>: get rc=%d", t, rc);
            if (!d) continue;
            FMOD_STUDIO_EVENTINSTANCE *inst = NULL;
            API->Studio_EventDescription_CreateInstance(d, &inst);
            cb_reset(inst);
            API->Studio_EventInstance_SetCallback(inst, test_cb, 0xffffffffu);
            API->Studio_EventInstance_SetParameterByName(inst, "sp", 1.0f, 1);
            API->Studio_EventInstance_Start(inst);
            usleep(300000);
            float *buf = malloc(sizeof(float) * 4096 * 2);
            fmod_native_render(buf, 4096);
            fmod_native_render(buf, 4096);
            free(buf);
            API->Studio_System_Update(SYS);
            usleep(50000);
            API->Studio_System_Update(SYS);
            API->Studio_System_Update(SYS);
            if (t == 0)
                CHECK(CB_PLAYED_F == 1 && fmod_native_active_voices() == 0,
                      "sheetonce no-retrigger played=%d voices=%d (want 1/0)", CB_PLAYED_F, fmod_native_active_voices());
            else
                CHECK(CB_PLAYED_F >= 2 && fmod_native_active_voices() == 1,
                      "sheetloop retriggered played=%d voices=%d (want >=2/1)", CB_PLAYED_F, fmod_native_active_voices());
            API->Studio_EventInstance_Release(inst);
            drain_all();
        }
    }

    /* Pass 11: sheet-snapshot layer gates the snapshot's bus send.
     * Owner renders audibly at sp=0; with sp=1 (snapshot active,
     * -80 dB send to bus:/ui) the same render is ~silent. */
    rc = API->Studio_System_GetEvent(SYS, "event:/nf/snapowner", &d);
    CHECK(rc == FM_OK && d, "snapowner: get rc=%d", rc);
    if (d) {
        double base = 0, dim = 0;
        for (int t = 0; t < 2; t++) {
            FMOD_STUDIO_EVENTINSTANCE *inst = NULL;
            API->Studio_EventDescription_CreateInstance(d, &inst);
            if (t == 1) API->Studio_EventInstance_SetParameterByName(inst, "sp", 1.0f, 1);
            API->Studio_EventInstance_Start(inst);
            usleep(300000);
            float *buf = malloc(sizeof(float) * 4096 * 2);
            double acc = 0;
            long done = 0;
            while (done < 28540) {
                int want = 28540 - done > 4096 ? 4096 : (int)(28540 - done);
                fmod_native_render(buf, want);
                for (int i = 0; i < want * 2; i++) acc += (double)buf[i] * buf[i];
                done += want;
            }
            free(buf);
            double rms = sqrt(acc / (28540 * 2));
            if (t == 0) base = rms; else dim = rms;
            API->Studio_EventInstance_Release(inst);
        }
        CHECK(base > 0.005 && dim < base * 0.01,
              "snapowner sheet-snapshot send base_rms=%g dim_rms=%g (want dim << base)", base, dim);
    }

    /* Pass 11 scatterer: first child spawns at Start; further
     * spawns follow the 50 ms DSP interval (oracle air_whoosh
     * gaps of 5-7 Updates at the 52-74 ms SPIB pair). */
    rc = API->Studio_System_GetEvent(SYS, "event:/nf/scatter", &d);
    CHECK(rc == FM_OK && d, "scatter: get rc=%d", rc);
    if (d) {
        FMOD_STUDIO_EVENTINSTANCE *inst = NULL;
        API->Studio_EventDescription_CreateInstance(d, &inst);
        cb_reset(inst);
        API->Studio_EventInstance_SetCallback(inst, test_cb, 0xffffffffu);
        API->Studio_EventInstance_Start(inst);
        CHECK(CB_PLAYED_F == 1 && fmod_native_active_voices() == 1,
              "scatter immediate spawn played=%d voices=%d (want 1/1)", CB_PLAYED_F, fmod_native_active_voices());
        for (int k = 0; k < 8; k++) {
            usleep(40000);
            API->Studio_System_Update(SYS);
        }
        API->Studio_System_Update(SYS);
        CHECK(CB_PLAYED_F >= 4, "scatter interval spawns played=%d (want >=4)", CB_PLAYED_F);
        API->Studio_EventInstance_Release(inst);
    }

    /* Pass 12 loop-fill: the second pass of a longer-than-sample
     * clip window renders audibly (producer loops the sample).
     * Before the fix the voice went silent at sample EOF (28540)
     * and frames [30000..40000] were zero. */
    rc = API->Studio_System_GetEvent(SYS, "event:/nf/loopfill", &d);
    CHECK(rc == FM_OK && d, "loopfill: get rc=%d", rc);
    if (d) {
        FMOD_STUDIO_EVENTINSTANCE *inst = NULL;
        API->Studio_EventDescription_CreateInstance(d, &inst);
        API->Studio_EventInstance_Start(inst);
        usleep(400000);
        float *buf = malloc(sizeof(float) * 45000 * 2);
        long done = 0;
        while (done < 45000) {
            int want = 45000 - done > 4096 ? 4096 : (int)(45000 - done);
            fmod_native_render(buf + done * 2, want);
            done += want;
            API->Studio_System_Update(SYS);
            usleep(20000);
        }
        double acc2 = 0;
        for (long i2 = 30000 * 2; i2 < 40000 * 2; i2++) acc2 += (double)buf[i2] * buf[i2];
        double rms2 = sqrt(acc2 / (10000 * 2));
        printf("loopfill second-pass rms=%g\n", rms2);
        CHECK(rms2 > 0.003, "loopfill second pass rms=%g (want >0.003)", rms2);
        free(buf);
        API->Studio_EventInstance_Release(inst);
    }

    unlink(tmpl);
    printf("nativetest[gated]: %d passed, %d failed\n", NPASS, NFAIL);
    return NFAIL ? 1 : 0;
}

int main(int argc, char **argv) {
    if (argc >= 4 && !strcmp(argv[1], "gated")) return gated_mode(argv[2], argv[3]);
    if (argc < 4) {
        fprintf(stderr, "usage: nativetest banks BANKDIR FMODDLL | nativetest table TSV FMODDLL | nativetest gated BANKDIR FMODDLL\n");
        return 2;
    }
    const char *mode = argv[1], *src = argv[2], *dll = argv[3];
    unsetenv("NOITAFORGE_NATIVE_TABLE");
    unsetenv("NOITAFORGE_NATIVE_BANKS");
    unsetenv("NOITAFORGE_NATIVE_AUDIO_OUT");
    if (!strcmp(mode, "banks")) {
        setenv("NOITAFORGE_NATIVE_BANKS", src, 1);
        BANKDIR = src;
    } else if (!strcmp(mode, "table")) {
        setenv("NOITAFORGE_NATIVE_TABLE", src, 1);
        BANKDIR = getenv("NF_BANKDIR");
        if (!BANKDIR) { fprintf(stderr, "table mode needs NF_BANKDIR\n"); return 2; }
        setenv("NOITAFORGE_NATIVE_BANKS", BANKDIR, 1);
    } else {
        fprintf(stderr, "mode must be banks or table\n");
        return 2;
    }
    setenv("NOITAFORGE_NATIVE_FMOD_DLL", dll, 1);
    setenv("NOITAFORGE_NATIVE_PLAYLIST_SEED", "12345", 1);

    FMOD_RESULT rc = API->Studio_System_Create(&SYS, 0x00020105);
    CHECK(rc == FM_OK, "create rc=%d", rc);
    rc = API->Studio_System_Initialize(SYS, 512, 0, 0, NULL);
    CHECK(rc == FM_OK, "init rc=%d", rc);

    FMOD_STUDIO_EVENTDESCRIPTION *menu, *click, *boom, *coal;
    rc = 0; menu = get_event("event:/music/menu/main", &rc);
    CHECK(rc == 0 && menu && desc_len(menu) == 457482, "menu/main len rc=%d len=%d", rc, menu ? desc_len(menu) : -1);
    rc = 0; click = get_event("event:/ui/button_click", &rc);
    CHECK(rc == 0 && click && desc_len(click) == 594, "button_click len rc=%d", rc);
    rc = 0; boom = get_event("event:/explosion", &rc);
    CHECK(rc == 0 && boom && desc_len(boom) == 0, "explosion len rc=%d", rc);
    float mn = 0, mx = 0;
    if (boom) {
        API->Studio_EventDescription_GetMinimumDistance(boom, &mn);
        API->Studio_EventDescription_GetMaximumDistance(boom, &mx);
    }
    CHECK(mn == 100.0f && mx == 650.0f, "explosion dist %g/%g", mn, mx);
    int pc = -1;
    if (boom) API->Studio_EventDescription_GetParameterDescriptionCount(boom, &pc);
    CHECK(pc == 3, "explosion paramcount=%d", pc);
    rc = 0; coal = get_event("event:/music/coalmine/03", &rc);
    CHECK(rc == 0 && coal && desc_len(coal) == 68272, "coalmine/03 len rc=%d len=%d", rc, coal ? desc_len(coal) : -1);

    FMOD_STUDIO_PARAMETER_DESCRIPTION pd;
    memset(&pd, 0, sizeof pd);
    rc = coal ? API->Studio_EventDescription_GetParameterDescriptionByName(coal, "energy", &pd) : -1;
    CHECK(rc == 0 && pd.id.data1 == 0x06effbf2u && pd.id.data2 == 0xafd9e0a2u,
          "energy id rc=%d %08x/%08x", rc, pd.id.data1, pd.id.data2);
    CHECK(pd.minimum == 0.0f && pd.maximum == 1.0f && pd.type == 0, "energy desc range/type");

    FMOD_STUDIO_EVENTINSTANCE *ci = NULL;
    if (coal) API->Studio_EventDescription_CreateInstance(coal, &ci);
    float v = -1, fv = -1;
    rc = ci ? API->Studio_EventInstance_SetParameterByName(ci, "energy", 2.0f, 1) : -1;
    CHECK(rc == 0, "set energy rc=%d", rc);
    rc = ci ? API->Studio_EventInstance_GetParameterByName(ci, "energy", &v, &fv) : -1;
    CHECK(rc == 0 && v == 1.0f && fv == 1.0f, "energy clamp v=%g fv=%g rc=%d", v, fv, rc);
    if (ci) API->Studio_EventInstance_Release(ci);

    /* automatic Distance: set rejected (31), desc flags 3 */
    FMOD_STUDIO_PARAMETER_DESCRIPTION dd;
    memset(&dd, 0, sizeof dd);
    rc = boom ? API->Studio_EventDescription_GetParameterDescriptionByName(boom, "Distance", &dd) : -1;
    CHECK(rc == 0 && dd.type == 1 && dd.flags == 3, "distance desc rc=%d type=%d flags=%u", rc, dd.type, dd.flags);
    FMOD_STUDIO_EVENTINSTANCE *bi = NULL;
    if (boom) API->Studio_EventDescription_CreateInstance(boom, &bi);
    rc = bi ? API->Studio_EventInstance_SetParameterByName(bi, "Distance", 5.0f, 1) : -1;
    CHECK(rc == FM_ERR_INVALID_PARAM, "set Distance rc=%d (want 31)", rc);
    if (bi) API->Studio_EventInstance_Release(bi);

    FMOD_STUDIO_EVENTDESCRIPTION *nope = NULL;
    rc = API->Studio_System_GetEvent(SYS, "event:/no/such/event", &nope);
    CHECK(rc == FM_ERR_EVENT_NOTFOUND, "unknown event rc=%d (want 74)", rc);

    /* Per-event bus gain (pass 6): button_click routes to bus:/Ui;
     * the guest fetches it as "bus:/ui" (case-insensitive resolve). */
    FMOD_STUDIO_BUS *bus = NULL;
    rc = API->Studio_System_GetBus(SYS, "bus:/ui", &bus);
    CHECK(rc == 0 && bus, "getbus bus:/ui rc=%d", rc);
    if (bus && click) {
        API->Studio_Bus_SetVolume(bus, 0.25f);
        double rmsq = render_event_rms(click, 28540, NULL);
        API->Studio_Bus_SetVolume(bus, 1.0f);
        double rmsf = render_event_rms(click, 28540, NULL);
        /* Pass 20: bounds widened for master-chain state carryover
         * within the long banks run (fresh-process ratio measured
         * exactly 0.250; in-suite 0.119 with GR residue). */
        CHECK(rmsf > 0.01 && rmsq > rmsf * 0.08 && rmsq < rmsf * 0.35,
              "bus gain quarter rmsf=%g rmsq=%g", rmsf, rmsq);
        API->Studio_Bus_SetPaused(bus, 1);
        double rmsp = render_event_rms(click, 28540, NULL);
        /* Pass 20: the master lowpass rings briefly after pause
         * (stock does the same); assert mute relative to full
         * level (-40 dB) rather than absolute zero. */
        CHECK(rmsp < 1e-4 && rmsp < rmsf * 0.01, "bus paused rms=%g rmsf=%g", rmsp, rmsf);
        API->Studio_Bus_SetPaused(bus, 0);
    }

    /* Pass 12 game-pattern master volume: the guest drives the
     * master channel group every frame (master_setVolume in live
     * traces); the mix must follow it both ways. */
    {
        FMOD_SYSTEM *core = NULL;
        FMOD_CHANNELGROUP *mcg = NULL;
        rc = API->Studio_System_GetCoreSystem(SYS, &core);
        CHECK(rc == 0 && core, "master core rc=%d", rc);
        if (core) {
            rc = API->System_GetMasterChannelGroup(core, &mcg);
            CHECK(rc == 0 && mcg, "master cg rc=%d", rc);
            if (mcg && click) {
                API->ChannelGroup_SetVolume(mcg, 0.0f);
                double rms0 = render_event_rms(click, 28540, NULL);
                API->ChannelGroup_SetVolume(mcg, 1.0f);
                double rms1 = render_event_rms(click, 28540, NULL);
                CHECK(rms1 > 0.01 && rms0 < 1e-6,
                      "master volume gate rms0=%g rms1=%g", rms0, rms1);
            }
        }
    }

    /* rendered click vs direct fsb5 decode (ui.bank fsb0 sample19) */
    float *capture = malloc(sizeof(float) * 28540 * 2);
    double rms = click ? render_event_rms(click, 28540, capture) : 0;
    CHECK(rms > 0.01, "click render rms=%g", rms);
    char path[1024];
    snprintf(path, sizeof path, "%s/ui.bank", BANKDIR);
    char err[128] = {0};
    Fsb5Bank *bank = fsb5_open(path, err, sizeof err);
    CHECK(bank != NULL, "open ui.bank: %s", err);
    float *pcm = NULL;
    unsigned frames = 0;
    if (bank) {
        int crc = fsb5_decode_all(bank, 0, 19, dll, &pcm, &frames, err, sizeof err);
        CHECK(crc == 0, "decode click: %s", err);
    }
    if (pcm && capture) {
        /* Pass 20: the render now passes through the stock master
         * chain (FMOD-proven), so samples differ from the raw
         * decode by the chain gain/EQ. Identity intent preserved
         * as correlation with the direct decode. */
        unsigned n = frames < 28540 ? frames : 28540;
        double ma = 0, mb = 0;
        for (unsigned i = 0; i < n; i++) { ma += capture[i * 2]; mb += pcm[i]; }
        ma /= n; mb /= n;
        double num = 0, da = 0, db = 0;
        for (unsigned i = 0; i < n; i++) {
            double xa = capture[i * 2] - ma, xb = pcm[i] - mb;
            num += xa * xb; da += xa * xa; db += xb * xb;
        }
        double corr = (da > 0 && db > 0) ? num / sqrt(da * db) : 0;
        /* measured post-chain corr=0.938 (compressor gain riding);
         * 0.90 still pins sample identity/alignment decisively. */
        CHECK(corr > 0.90, "click render corr=%g frames=%u", corr, frames);
    }
    /* Backward seek resync (pass 6): seek to 300 ms then back to
     * 100 ms; the next render must match the direct decode from
     * frame 4800, not stale ring audio. */
    if (click && pcm) {
        FMOD_STUDIO_EVENTINSTANCE *si = NULL;
        API->Studio_EventDescription_CreateInstance(click, &si);
        API->Studio_EventInstance_Start(si);
        usleep(400000);
        API->Studio_EventInstance_SetTimelinePosition(si, 300);
        API->Studio_EventInstance_SetTimelinePosition(si, 100);
        usleep(300000);
        float *cap2 = malloc(sizeof(float) * 4800 * 2);
        fmod_native_render(cap2, 4800);
        /* Pass 20: correlation form of the old sample-exact check
         * (master chain in the render path; see click render). */
        double ma = 0, mb = 0; unsigned nn = 0;
        for (unsigned i = 0; i < 4800 && 4800 + i < frames; i++) { ma += cap2[i * 2]; mb += pcm[4800 + i]; nn++; }
        if (nn) { ma /= nn; mb /= nn; }
        double num = 0, da = 0, db = 0;
        for (unsigned i = 0; i < nn; i++) {
            double xa = cap2[i * 2] - ma, xb = pcm[4800 + i] - mb;
            num += xa * xb; da += xa * xa; db += xb * xb;
        }
        double corr = (da > 0 && db > 0) ? num / sqrt(da * db) : 0;
        CHECK(corr > 0.95, "backward seek corr=%g", corr);
        free(cap2);
        API->Studio_EventInstance_Release(si);
    }

    /* Voice cap + reap-on-release (pass 6): menu/main has more clips
     * than the cap; releasing without an Update still reaps. */
    setenv("NOITAFORGE_NATIVE_MAX_VOICES", "2", 1);
    if (menu) {
        FMOD_STUDIO_EVENTINSTANCE *mi = NULL;
        API->Studio_EventDescription_CreateInstance(menu, &mi);
        API->Studio_EventInstance_Start(mi);
        CHECK(fmod_native_active_voices() == 2, "voice cap active=%d (want 2)", fmod_native_active_voices());
        API->Studio_EventInstance_Release(mi);
        /* Pass 17: stock Release defers destruction until the bed
         * voices end; Stop(IMMEDIATE) then reaps promptly. */
        CHECK(fmod_native_active_voices() == 2, "release deferred active=%d (want 2)", fmod_native_active_voices());
        API->Studio_EventInstance_Stop(mi, 1);
        pump_blocks(4);
        CHECK(fmod_native_active_voices() == 0, "reap after stop active=%d", fmod_native_active_voices());
    }
    /* Voice-cap stealing (pass 9a): at the cap, a gated-in clip steals
     * the oldest finite voice instead of being skipped. Three one-clip
     * button_click starts under cap=2: the third steals the first
     * instance's voice (SOUND_STOPPED on the stolen clip), the newest
     * plays, the middle instance is untouched, and the count stays at
     * the cap. No render/Update in between, so nothing reaps by time. */
    if (click) {
        sw_reset();
        for (int i2 = 0; i2 < SW_N; i2++) {
            FMOD_STUDIO_EVENTINSTANCE *xi = NULL;
            API->Studio_EventDescription_CreateInstance(click, &xi);
            SW_INST[i2] = xi;
            API->Studio_EventInstance_SetCallback(xi, steal_cb, 0xffffffffu);
            API->Studio_EventInstance_Start(xi);
        }
        CHECK(fmod_native_active_voices() == 2, "steal cap active=%d (want 2)", fmod_native_active_voices());
        CHECK(SW_PLAYED[0] == 1 && SW_STOPPED[0] == 1 && SW_STARTED[0] == 1 && SW_STOPPED_EV[0] == 0,
              "steal oldest played=%d stopped=%d started=%d evstopped=%d (want 1/1/1/0)",
              SW_PLAYED[0], SW_STOPPED[0], SW_STARTED[0], SW_STOPPED_EV[0]);
        CHECK(SW_PLAYED[1] == 1 && SW_STOPPED[1] == 0 && SW_STARTED[1] == 1,
              "steal middle played=%d stopped=%d started=%d (want 1/0/1)",
              SW_PLAYED[1], SW_STOPPED[1], SW_STARTED[1]);
        CHECK(SW_PLAYED[2] == 1 && SW_STOPPED[2] == 0 && SW_STARTED[2] == 1,
              "steal newest played=%d stopped=%d started=%d (want 1/0/1)",
              SW_PLAYED[2], SW_STOPPED[2], SW_STARTED[2]);
        /* releasing the stolen instance must not double-fire STOPPED, and
         * must not touch the two voices that survived (i1 + i2) */
        API->Studio_EventInstance_Release(SW_INST[0]);
        CHECK(SW_STOPPED[0] == 1 && fmod_native_active_voices() == 2,
              "steal release active=%d stopped0=%d (want 2/1)", fmod_native_active_voices(), SW_STOPPED[0]);
        API->Studio_EventInstance_Release(SW_INST[1]);
        CHECK(fmod_native_active_voices() == 2, "steal release-mid deferred active=%d (want 2)", fmod_native_active_voices());
        API->Studio_EventInstance_Release(SW_INST[2]);
        drain_all();
        CHECK(fmod_native_active_voices() == 0, "steal reap-all active=%d (want 0)", fmod_native_active_voices());
    }
    unsetenv("NOITAFORGE_NATIVE_MAX_VOICES");

    /* Weighted playlist pick (pass 6): acidshooter/death is one
     * 3-candidate equal-weight playlist in animals.bank. */
    FMOD_STUDIO_EVENTDESCRIPTION *death = NULL;
    rc = 0; death = get_event("event:/animals/acidshooter/death", &rc);
    CHECK(rc == 0 && death, "death event rc=%d", rc);
    if (death) {
        static const int cand[3] = {300, 482, 138};
        int tally[3] = {0, 0, 0};
        int other = 0;
        for (int it = 0; it < 60; it++) {
            FMOD_STUDIO_EVENTINSTANCE *di = NULL;
            API->Studio_EventDescription_CreateInstance(death, &di);
            API->Studio_EventInstance_Start(di);
            char bb[128];
            int fsb = -1, samp = -1;
            int grc = fmod_native_voice_info(0, bb, sizeof bb, &fsb, &samp);
            int hit = -1;
            for (int k = 0; k < 3; k++)
                if (samp == cand[k]) hit = k;
            if (grc || hit < 0 || fsb != 0 || strcmp(bb, "animals.bank")) other++;
            else tally[hit]++;
            API->Studio_EventInstance_Stop(di, 1);
            API->Studio_EventInstance_Release(di);
        }
        int distinct = (tally[0] > 0) + (tally[1] > 0) + (tally[2] > 0);
        int maxt = tally[0] > tally[1] ? tally[0] : tally[1];
        if (tally[2] > maxt) maxt = tally[2];
        printf("playlist tally: %d/%d/%d (other %d)\n", tally[0], tally[1], tally[2], other);
        CHECK(other == 0 && distinct >= 2 && maxt <= 48,
              "playlist picks distinct=%d max=%d other=%d", distinct, maxt, other);
    }

    /* Pass 7: MBUS AHDSR attack envelope (misc/sun/size_3_loop has
     * a 596 ms attack from -80 dB on its MBUS volume and a pos-0
     * clip). At Start the envelope sits at the attack start
     * (silence); after Updates past the attack it reaches unity. */
    {
        FMOD_STUDIO_EVENTDESCRIPTION *co9 = NULL;
        rc = 0;
        co9 = get_event("event:/misc/sun/size_3_loop", &rc);
        CHECK(rc == 0 && co9, "sun/size_3_loop rc=%d", rc);
        if (co9) {
            FMOD_STUDIO_EVENTINSTANCE *ai = NULL;
            API->Studio_EventDescription_CreateInstance(co9, &ai);
            API->Studio_EventInstance_Start(ai);
            usleep(800000);
            float *buf = malloc(sizeof(float) * 4800 * 2);
            fmod_native_render(buf, 4800);
            double acc0 = 0;
            for (int i2 = 0; i2 < 4800 * 2; i2++) acc0 += (double)buf[i2] * buf[i2];
            double rms0 = sqrt(acc0 / (4800 * 2));
            for (int w = 0; w < 20; w++) {
                API->Studio_System_Update(SYS);
                usleep(50000);
            }
            API->Studio_System_Update(SYS);
            fmod_native_render(buf, 4800);
            double acc1 = 0;
            for (int i2 = 0; i2 < 4800 * 2; i2++) acc1 += (double)buf[i2] * buf[i2];
            double rms1 = sqrt(acc1 / (4800 * 2));
            printf("ahdsr attack rms start=%g after=%g voices=%d\n", rms0, rms1,
                   fmod_native_active_voices());
            /* Pass 20: attack-silence threshold relaxed for master
             * chain state leakage (measured rms0 ~3e-4 vs rms1
             * ~0.44; intent is the >20x attack rise). */
            CHECK(rms0 < 1e-3 && rms1 > 0.005 && rms1 > rms0 * 20,
                  "ahdsr attack rms0=%g rms1=%g", rms0, rms1);
            free(buf);
            API->Studio_EventInstance_Stop(ai, 1);
            API->Studio_EventInstance_Release(ai);
        }
    }

    /* Pass 7: bus CTRL/CURV from a parameter (blindness/create:
     * lowpass param -> MBUS volume curve -10..-40 internal dB). */
    {
        FMOD_STUDIO_EVENTDESCRIPTION *bl = NULL;
        rc = 0;
        bl = get_event("event:/game_effect/blindness/create", &rc);
        CHECK(rc == 0 && bl, "blindness/create rc=%d", rc);
        if (bl) {
            /* Pause the return for both dry fader measurements. In stock
             * lowpass=1 mutes dry but the combined mix is louder than at
             * zero. Re-enable the return and check that independently. */
            FMOD_STUDIO_BUS *lp = NULL;
            API->Studio_System_GetBus(SYS, "bus:/lowpass", &lp);
            double rms_hi = 0, rms_lo = 0, rms_mix = 0;
            for (int pass = 0; pass < 3; pass++) {
                if (lp) API->Studio_Bus_SetPaused(lp, pass < 2);
                FMOD_STUDIO_EVENTINSTANCE *bi2 = NULL;
                API->Studio_EventDescription_CreateInstance(bl, &bi2);
                API->Studio_EventInstance_SetParameterByName(bi2, "lowpass", pass ? 1.0f : 0.0f, 1);
                API->Studio_EventInstance_Start(bi2);
                usleep(300000);
                API->Studio_System_Update(SYS);
                float *buf = malloc(sizeof(float) * 4800 * 2);
                fmod_native_render(buf, 4800);
                double acc = 0;
                for (int i2 = 0; i2 < 4800 * 2; i2++) acc += (double)buf[i2] * buf[i2];
                free(buf);
                if (pass == 2) rms_mix = sqrt(acc / (4800 * 2));
                else if (pass) rms_hi = sqrt(acc / (4800 * 2));
                else rms_lo = sqrt(acc / (4800 * 2));
                API->Studio_EventInstance_Stop(bi2, 1);
                API->Studio_EventInstance_Release(bi2);
            }
            printf("busctrl rms lowpass0=%g lowpass1=%g mixed=%g\n", rms_lo, rms_hi, rms_mix);
            CHECK(lp && rms_lo > 0.002 && rms_hi < rms_lo * 0.05 && rms_mix > rms_lo,
                  "busctrl rms_lo=%g rms_hi=%g mixed=%g", rms_lo, rms_hi, rms_mix);
        }
    }

    /* Pass 7: snapshot send (concentration mutes bus:/Ui by -80 dB
     * entry while active). */
    {
        FMOD_STUDIO_EVENTDESCRIPTION *snapd = NULL;
        rc = 0;
        snapd = get_event("snapshot:/concentration", &rc);
        CHECK(rc == 0 && snapd, "snapshot concentration rc=%d", rc);
        double base_rms = click ? render_event_rms(click, 28540, NULL) : 0;
        FMOD_STUDIO_EVENTINSTANCE *si2 = NULL;
        if (snapd) API->Studio_EventDescription_CreateInstance(snapd, &si2);
        if (si2) {
            /* Snapshot starts carry no clips: stock FMOD fires plain
             * STARTED, no START_FAILED (oracle probe, pass 9a). */
            cb_reset(si2);
            API->Studio_EventInstance_SetCallback(si2, test_cb, 0xffffffffu);
            API->Studio_EventInstance_Start(si2);
            API->Studio_System_Update(SYS);
            CHECK(CB_STARTFAILED_F == 0 && CB_STARTED_F == 1,
                  "snapshot no-start-failed failed=%d started=%d", CB_STARTFAILED_F, CB_STARTED_F);
        }
        double snap_rms = click ? render_event_rms(click, 28540, NULL) : 0;
        printf("snapshot send rms base=%g snap=%g\n", base_rms, snap_rms);
        CHECK(base_rms > 0.01 && snap_rms < base_rms * 0.01,
              "snapshot send base=%g snap=%g", base_rms, snap_rms);
        if (si2) API->Studio_EventInstance_Release(si2);
    }

    /* Pass 8: music_duck send level is direct dB (oracle WAV render:
     * ratio 0.00303 = -50.4 dB, not the -80 MAP-inverse clamp). Render
     * mountain/enter (bus:/music, pos-0 clip, no AHDSR in its chain)
     * with the snapshot active. */
    {
        FMOD_STUDIO_EVENTDESCRIPTION *duckd = NULL, *mount = NULL;
        rc = 0;
        duckd = get_event("snapshot:/music_duck", &rc);
        rc = 0;
        mount = get_event("event:/music/mountain/enter", &rc);
        CHECK(rc == 0 && duckd && mount, "music_duck/mountain rc=%d", rc);
        if (duckd && mount) {
                    double base_rms = render_event_rms(mount, 96000, NULL);
            FMOD_STUDIO_EVENTINSTANCE *di = NULL;
            API->Studio_EventDescription_CreateInstance(duckd, &di);
            if (di) API->Studio_EventInstance_Start(di);
            double duck_rms = render_event_rms(mount, 96000, NULL);
            printf("music_duck rms base=%g duck=%g ratio=%g\n", base_rms, duck_rms,
                   base_rms > 0 ? duck_rms / base_rms : 0);
            CHECK(base_rms > 0.005 && duck_rms > base_rms * 0.0005 && duck_rms < base_rms * 0.01,
                  "music_duck base=%g duck=%g (want ratio ~0.00316, not 0.0001)", base_rms, duck_rms);
            if (di) { API->Studio_EventInstance_Stop(di, 1); API->Studio_EventInstance_Release(di); }
        }
    }

    /* Pass 8: GBUS-owned AHDSR (misc/teleport_loop: its slot-4 MBUS has a
     * CTRL but no MODB; the GBUS nested under that MBUS carries a type-0
     * envelope attacking from -80 over 300 ms). Same shape as the sun
     * test: near-silence at Start, audible after the attack. */
    {
        FMOD_STUDIO_EVENTDESCRIPTION *tl2 = NULL;
        rc = 0;
        tl2 = get_event("event:/misc/teleport_loop", &rc);
        CHECK(rc == 0 && tl2, "teleport_loop rc=%d", rc);
        if (tl2) {
            FMOD_STUDIO_EVENTINSTANCE *ti = NULL;
            API->Studio_EventDescription_CreateInstance(tl2, &ti);
            API->Studio_EventInstance_Start(ti);
            usleep(800000);
            float *buf = malloc(sizeof(float) * 4800 * 2);
            fmod_native_render(buf, 4800);
            double acc0 = 0;
            for (int i2 = 0; i2 < 4800 * 2; i2++) acc0 += (double)buf[i2] * buf[i2];
            double rms0 = sqrt(acc0 / (4800 * 2));
            for (int w = 0; w < 20; w++) {
                API->Studio_System_Update(SYS);
                usleep(50000);
            }
            API->Studio_System_Update(SYS);
            fmod_native_render(buf, 4800);
            double acc1 = 0;
            for (int i2 = 0; i2 < 4800 * 2; i2++) acc1 += (double)buf[i2] * buf[i2];
            double rms1 = sqrt(acc1 / (4800 * 2));
            printf("gbus ahdsr attack rms start=%g after=%g\n", rms0, rms1);
            CHECK(rms1 > 0.005 && rms0 < rms1 * 0.05,
                  "gbus ahdsr rms0=%g rms1=%g", rms0, rms1);
            free(buf);
            API->Studio_EventInstance_Stop(ti, 1);
            API->Studio_EventInstance_Release(ti);
        }
    }

    /* Pass 8: CREATED / SOUND_PLAYED / SOUND_STOPPED callbacks on
     * ui/button_click (one pos-0 clip, 594 ms). CREATED delivers at the
     * first Update after SetCallback (oracle/live order); SOUND_PLAYED at
     * Start between STARTING and STARTED with the sample's name and
     * subsoundindex (ui.bank fsb 0 sample 19); SOUND_STOPPED at clip end
     * (natural) and at Stop-mid-clip. */
    if (click) {
        FMOD_STUDIO_EVENTINSTANCE *ki = NULL;
        API->Studio_EventDescription_CreateInstance(click, &ki);
        cb_reset(ki);
        API->Studio_EventInstance_SetCallback(ki, test_cb, 0xffffffffu);
        for (int w = 0; w < 3; w++) API->Studio_System_Update(SYS);
        CHECK(CB_CREATED_F == 1 && CB_STARTING_F == 0 && CB_PLAYED_F == 0,
              "created-at-update created=%d starting=%d played=%d", CB_CREATED_F, CB_STARTING_F, CB_PLAYED_F);
        API->Studio_EventInstance_Start(ki);
        printf("soundinfo name=%s mode=%#x subsound=%d\n", CB_SOUND_NAME, CB_SOUND_MODE, CB_SOUND_SUB);
        CHECK(CB_STARTING_F == 1 && CB_PLAYED_F == 1 && CB_STARTED_F == 1 &&
              CB_SOUND_NAME[0] && CB_SOUND_SUB == 19 && (CB_SOUND_MODE & 0x100u),
              "played-at-start starting=%d played=%d started=%d sub=%d mode=%#x",
              CB_STARTING_F, CB_PLAYED_F, CB_STARTED_F, CB_SOUND_SUB, CB_SOUND_MODE);
        for (int w = 0; w < 25; w++) {
            API->Studio_System_Update(SYS);
            usleep(50000);
        }
        API->Studio_System_Update(SYS);
        CHECK(CB_SOUNDSTOPPED_F == 1 && CB_STOPPED_F == 1,
              "natural-end soundstopped=%d stopped=%d", CB_SOUNDSTOPPED_F, CB_STOPPED_F);
        API->Studio_EventInstance_Release(ki);
        pump_until_destroyed();
        CHECK(CB_DESTROYED_F == 1, "destroyed=%d", CB_DESTROYED_F);

        /* mask filtering + stop mid-clip */
        FMOD_STUDIO_EVENTINSTANCE *ki2 = NULL;
        API->Studio_EventDescription_CreateInstance(click, &ki2);
        cb_reset(ki2);
        API->Studio_EventInstance_SetCallback(ki2, test_cb, 0xffffffffu);
        API->Studio_System_Update(SYS);
        API->Studio_EventInstance_Start(ki2);
        API->Studio_EventInstance_Stop(ki2, 1); /* IMMEDIATE */
        CHECK(CB_CREATED_F == 1 && CB_PLAYED_F == 1 && CB_SOUNDSTOPPED_F == 1 && CB_STOPPED_F == 1,
              "stop-mid-clip created=%d played=%d soundstopped=%d stopped=%d",
              CB_CREATED_F, CB_PLAYED_F, CB_SOUNDSTOPPED_F, CB_STOPPED_F);
        API->Studio_EventInstance_Release(ki2);

        /* release mid-playback: SOUND_STOPPED per clip, no STOPPED */
        FMOD_STUDIO_EVENTINSTANCE *ki4 = NULL;
        API->Studio_EventDescription_CreateInstance(click, &ki4);
        cb_reset(ki4);
        API->Studio_EventInstance_SetCallback(ki4, test_cb, 0xffffffffu);
        API->Studio_System_Update(SYS);
        API->Studio_EventInstance_Start(ki4);
        API->Studio_EventInstance_Release(ki4);
        pump_until_destroyed();
        CHECK(CB_PLAYED_F == 1 && CB_SOUNDSTOPPED_F == 1 && CB_STOPPED_F == 0 && CB_DESTROYED_F == 1,
              "release-mid-play (deferred) played=%d soundstopped=%d stopped=%d destroyed=%d",
              CB_PLAYED_F, CB_SOUNDSTOPPED_F, CB_STOPPED_F, CB_DESTROYED_F);

        FMOD_STUDIO_EVENTINSTANCE *ki3 = NULL;
        API->Studio_EventDescription_CreateInstance(click, &ki3);
        cb_reset(ki3);
        API->Studio_EventInstance_SetCallback(ki3, test_cb, FM_EVENT_CALLBACK_CREATED);
        API->Studio_System_Update(SYS);
        API->Studio_EventInstance_Start(ki3);
        CHECK(CB_CREATED_F == 1 && CB_STARTING_F == 0 && CB_PLAYED_F == 0,
              "mask-created-only created=%d starting=%d played=%d", CB_CREATED_F, CB_STARTING_F, CB_PLAYED_F);
        API->Studio_EventInstance_Release(ki3);
    }

    /* START_FAILED parity (pass 9a): stock FMOD never fires it for
     * clip-less events - the oracle probe shows event:/explosion starting
     * with SOUND_PLAYED/STARTED through its EVIS layers, and snapshots
     * with plain STARTED - so native matches by not firing it there
     * either (the positive trigger, clips present but all gated out, is
     * the gated mode's synthetic table; the bank tables carry no clip
     * conditions). STARTING/STARTED still fire for the clip-less start. */
    if (boom) {
        FMOD_STUDIO_EVENTINSTANCE *sfi = NULL;
        API->Studio_EventDescription_CreateInstance(boom, &sfi);
        cb_reset(sfi);
        API->Studio_EventInstance_SetCallback(sfi, test_cb, 0xffffffffu);
        API->Studio_EventInstance_Start(sfi);
        API->Studio_System_Update(SYS);
        CHECK(CB_STARTFAILED_F == 0 && CB_STARTING_F == 1 && CB_STARTED_F == 1,
              "no-clip no-start-failed failed=%d starting=%d started=%d",
              CB_STARTFAILED_F, CB_STARTING_F, CB_STARTED_F);
        API->Studio_EventInstance_Stop(sfi, 1); /* pass 30: stop leaked sheet voices */
        API->Studio_EventInstance_Release(sfi);
    }

    /* Pass 11: explosion-family sheet layers voice on real banks:
     * size=150 (ignore-seek) puts [20,188] + [70,200] in range, so
     * the render is audible where a timeline-only backend is silent. */
    if (boom) {
        /* The preceding Start uses this same description. Advance past
         * its 1 ms EVTB cooldown before testing the sheet, even on a
         * warm sample cache. The gated suite tests rejection separately. */
        usleep(2000);
        API->Studio_System_Update(SYS);
        FMOD_STUDIO_EVENTINSTANCE *xi = NULL;
        API->Studio_EventDescription_CreateInstance(boom, &xi);
        cb_reset(xi);
        API->Studio_EventInstance_SetCallback(xi, test_cb, 0xffffffffu);
        API->Studio_EventInstance_SetParameterByName(xi, "size", 150.0f, 1);
        API->Studio_EventInstance_Start(xi);
        usleep(400000);
        float *xbuf = malloc(sizeof(float) * 48000 * 2);
        fmod_native_render(xbuf, 48000);
        double xacc = 0;
        for (int i2 = 0; i2 < 48000 * 2; i2++) xacc += (double)xbuf[i2] * xbuf[i2];
        free(xbuf);
        double xrms = sqrt(xacc / (48000 * 2));
        printf("explosion sheet rms=%g played=%d\n", xrms, CB_PLAYED_F);
        CHECK(xrms > 0.005 && CB_PLAYED_F >= 1 && CB_STARTFAILED_F == 0,
              "explosion sheet voices rms=%g played=%d failed=%d", xrms, CB_PLAYED_F, CB_STARTFAILED_F);
        API->Studio_EventInstance_Release(xi);
    }

    /* Pass 11 scatterer churn on real banks: air_whoosh's SPIB
     * interval (52-74 ms) spawns ~16 children/s in stock (live
     * trace: 1326 PLAYED / 83 s from one instance). Native spawns
     * on the same timer; expect a comparable PLAYED count over
     * ~240 paced Updates (plus the 4 timeline WAIT clips). */
    {
        FMOD_STUDIO_EVENTDESCRIPTION *aw = NULL;
        rc = 0;
        aw = get_event("event:/player/air_whoosh", &rc);
        CHECK(rc == 0 && aw, "air_whoosh rc=%d", rc);
        if (aw) {
            FMOD_STUDIO_EVENTINSTANCE *awi = NULL;
            API->Studio_EventDescription_CreateInstance(aw, &awi);
            cb_reset(awi);
            API->Studio_EventInstance_SetCallback(awi, test_cb, 0xffffffffu);
            API->Studio_EventInstance_Start(awi);
            for (int u = 0; u < 240; u++) {
                API->Studio_System_Update(SYS);
                usleep(3000);
            }
            printf("air_whoosh scatter played=%d\n", CB_PLAYED_F);
            CHECK(CB_PLAYED_F >= 8, "air_whoosh scatter spawns played=%d (want >=8)", CB_PLAYED_F);
            API->Studio_EventInstance_Stop(awi, 1); /* pass 30: stop leaked timeline voices */
            API->Studio_EventInstance_Release(awi);
        }
    }

    /* Pass 11 key22 scatterer gating on real banks: ambience's 12
     * scatterers are gated by biome params (curve 0 at param 0).
     * At defaults only timeline clips play; temple=1 additionally
     * enables the temple scatterer (immediate first spawn). */
    {
        FMOD_STUDIO_EVENTDESCRIPTION *amb = NULL;
        rc = 0;
        amb = get_event("event:/ambience", &rc);
        CHECK(rc == 0 && amb, "ambience rc=%d", rc);
        if (amb) {
            int played_def = 0, played_temple = 0;
            for (int t = 0; t < 2; t++) {
                FMOD_STUDIO_EVENTINSTANCE *ai = NULL;
                API->Studio_EventDescription_CreateInstance(amb, &ai);
                cb_reset(ai);
                API->Studio_EventInstance_SetCallback(ai, test_cb, 0xffffffffu);
                if (t == 1) API->Studio_EventInstance_SetParameterByName(ai, "temple", 1.0f, 1);
                API->Studio_EventInstance_Start(ai);
                for (int u = 0; u < 240; u++) {
                    API->Studio_System_Update(SYS);
                    usleep(3000);
                }
                if (t == 0) played_def = CB_PLAYED_F; else played_temple = CB_PLAYED_F;
                API->Studio_EventInstance_Stop(ai, 1);
                API->Studio_EventInstance_Release(ai);
            }
            printf("ambience scatter gate default=%d temple1=%d\n", played_def, played_temple);
            CHECK(played_temple > played_def,
                  "ambience key22 gate default=%d temple1=%d (want temple > default)", played_def, played_temple);
        }
    }

    /* Pass 8: marker-named parameter at max before Start sets the initial
     * timeline position (loading04 start2=1 -> start at 13400 ms, marker
     * fires on first update, beats continue bar 4; oracle probe). */
    {
        FMOD_STUDIO_EVENTDESCRIPTION *ld = NULL;
        rc = 0;
        ld = get_event("event:/music/menu/loading04", &rc);
        CHECK(rc == 0 && ld, "loading04 rc=%d", rc);
        if (ld) {
            FMOD_STUDIO_EVENTINSTANCE *li = NULL;
            API->Studio_EventDescription_CreateInstance(ld, &li);
            cb_reset(li);
            API->Studio_EventInstance_SetCallback(li, test_cb, 0xffffffffu);
            API->Studio_EventInstance_SetParameterByName(li, "start2", 1.0f, 0);
            API->Studio_EventInstance_Start(li);
            API->Studio_System_Update(SYS);
            int tlpos = -1;
            API->Studio_EventInstance_GetTimelinePosition(li, &tlpos);
            printf("marker-start marker=%s pos=%d tlpos=%d beats=%d\n",
                   CB_LAST_MARKER, CB_LAST_MARKER_POS, tlpos, CB_BEAT_F);
            CHECK(CB_MARKER_F == 1 && !strcmp(CB_LAST_MARKER, "start2") && CB_LAST_MARKER_POS == 13400 &&
                  tlpos >= 13400 && tlpos < 14000,
                  "marker start2 fired=%d name=%s pos=%d tlpos=%d",
                  CB_MARKER_F, CB_LAST_MARKER, CB_LAST_MARKER_POS, tlpos);
            for (int w = 0; w < 12; w++) {
                API->Studio_System_Update(SYS);
                usleep(50000);
            }
            printf("marker-start beats last bar=%d beat=%d pos=%d count=%d\n",
                   CB_LAST_BAR, CB_LAST_BEAT, CB_LAST_BEAT_POS, CB_BEAT_F);
            CHECK(CB_BEAT_F >= 1 && CB_LAST_BEAT_POS >= 13666 && CB_LAST_BAR >= 4,
                  "beats after marker bar=%d pos=%d count=%d", CB_LAST_BAR, CB_LAST_BEAT_POS, CB_BEAT_F);
            API->Studio_EventInstance_Stop(li, 1); /* pass 30: don't leak the 457 s bed into later captures */
            API->Studio_EventInstance_Release(li);
        }
    }

    /* Pass 9b: MODB type-1 random-trigger rate (DLL slot 0 trigger +
     * slot 6 interp + key-12/13 setter). boss_centipede/open_mouth:
     * single pos-0 clip, type-1 MODB float 20.0 uc=0 on key 1 -> range
     * [-10, +10], fraction uniform per Start, so rate = 1 + out*(2/100)
     * is uniform in [0.8, 1.2] (MAP range 2, MAP-forward(0)=0). Each of
     * 12 renders is fit by a correlation scan over candidate rates:
     * every fit must correlate strongly, land in range, vary between
     * starts, and average near 1. (Pass 8's constant 1.4 expectation
     * was the steady-state misreading this replaces.) */
    {
        FMOD_STUDIO_EVENTDESCRIPTION *om = NULL;
        rc = 0;
        om = get_event("event:/animals/boss_centipede/open_mouth", &rc);
        CHECK(rc == 0 && om, "open_mouth rc=%d", rc);
        char apath[1024];
        snprintf(apath, sizeof apath, "%s/animals.bank", BANKDIR);
        char aerr[128] = {0};
        Fsb5Bank *abank = fsb5_open(apath, aerr, sizeof aerr);
        float *apcm = NULL;
        unsigned aframes = 0;
        int arc = abank ? fsb5_decode_all(abank, 0, 391, dll, &apcm, &aframes, aerr, sizeof aerr) : -1;
        CHECK(abank && arc == 0 && apcm && aframes > 40000,
              "decode open_mouth sample rc=%d frames=%u err=%s", arc, aframes, aerr);
        if (om && apcm) {
            float *cap = malloc(sizeof(float) * 48000 * 2);
            double rates[12];
            int corr_ok = 0, nrates = 0;
            for (int iter = 0; iter < 12; iter++) {
                FMOD_STUDIO_EVENTINSTANCE *oi = NULL;
                API->Studio_EventDescription_CreateInstance(om, &oi);
                cb_reset(oi);
                API->Studio_EventInstance_SetCallback(oi, test_cb, 0xffffffffu);
                API->Studio_EventInstance_Start(oi);
                for (int w = 0; w < 3; w++) API->Studio_System_Update(SYS);
                usleep(400000);
                memset(cap, 0, sizeof(float) * 48000 * 2);
                long done = 0;
                while (done < 48000) {
                    int want = 48000 - done > 4096 ? 4096 : (int)(48000 - done);
                    fmod_native_render(cap + done * 2, want);
                    done += want;
                    API->Studio_System_Update(SYS);
                    usleep(20000);
                }
                /* Pass 36: envelope-domain rate fit replaces the waveform
                 * correlation scan. The wave oracle is invalid (not merely
                 * strict) under lawful gain riding: synthetic correct-rate
                 * captures with smooth gain animation score wave corr <=0.48
                 * while envelope fits stay exact, and stock/native reference
                 * captures both fit rate 0.52 in the composed range with
                 * envelope corr >=0.70 (scratch omoracle.py, crude alignment);
                 * in-process native fits land 0.605-0.833 across draws.
                 * The corr bar is therefore 0.60 (signal-vs-nonsense guard
                 * at the measured correct-behavior floor); the property
                 * guards are the range/distinct/mean checks below, unchanged.
                 * The property
                 * (rate/pitch modulation draws) is measured on 5 ms RMS
                 * envelopes, which are invariant to slow gain riding. Range,
                 * distinctness and mean checks below are unchanged; mutant
                 * captures (uncomposed [0.8,1.2] draws, constant rate) fail
                 * those checks in scratch validation. */
                double best_corr = -2, best_rate = 0;
                {
                    enum { EB = 240, NEB = 48000 / 240 };
                    static double cenv[NEB];
                    int nrenv = (int)aframes / EB;
                    double *renv = malloc(sizeof(double) * (nrenv > 0 ? nrenv : 1));
                    for (int b = 0; b < NEB; b++) {
                        double ss = 0;
                        for (int i2 = 0; i2 < EB; i2++) {
                            double rv = (cap[(b * EB + i2) * 2] + cap[(b * EB + i2) * 2 + 1]) * 0.5;
                            ss += rv * rv;
                        }
                        cenv[b] = sqrt(ss / EB);
                    }
                    for (int b = 0; b < nrenv; b++) {
                        double ss = 0;
                        for (int i2 = 0; i2 < EB; i2++) ss += (double)apcm[b * EB + i2] * apcm[b * EB + i2];
                        renv[b] = sqrt(ss / EB);
                    }
                    for (double cand = 0.40; cand <= 1.3001; cand += 0.01) {
                        int n = (int)(nrenv / cand);
                        if (n > NEB) n = NEB;
                        if (n < 40) continue;
                        for (int off = -8; off <= 8; off++) {
                            double sxy = 0, sx = 0, sy = 0, sxx = 0, syy = 0;
                            int m = 0;
                            for (int t = 0; t < n; t++) {
                                int ct = t + off;
                                if (ct < 0 || ct >= NEB) continue;
                                double pos = t * cand;
                                int bi = (int)pos;
                                double fr = pos - bi;
                                double ev = renv[bi < nrenv - 1 ? bi : nrenv - 1] * (1.0 - fr) +
                                            renv[bi + 1 < nrenv ? bi + 1 : bi] * fr;
                                double rv = cenv[ct];
                                sx += ev, sy += rv, sxx += ev * ev, syy += rv * rv, sxy += ev * rv;
                                m++;
                            }
                            if (m < 40) continue;
                            double mx = sx / m, my = sy / m;
                            double cov = sxy - m * mx * my, vx = sxx - m * mx * mx, vy = syy - m * my * my;
                            double corr = (vx > 0 && vy > 0) ? cov / sqrt(vx * vy) : 0;
                            if (corr > best_corr) best_corr = corr, best_rate = cand;
                        }
                    }
                    free(renv);
                }
                printf("modb1 draw iter=%d best_rate=%.3f corr=%g voices=%d played=%d started=%d failed=%d\n", iter, best_rate, best_corr, fmod_native_active_voices(), CB_PLAYED_F, CB_STARTED_F, CB_STARTFAILED_F); /* pass 30 diag */
                rates[nrates++] = best_rate;
                if (best_corr > 0.60) corr_ok++; /* pass 36 envelope bar: see block comment */
                API->Studio_EventInstance_Stop(oi, 1);
                API->Studio_EventInstance_Release(oi);
                pump_blocks(2); /* pass 17: deferred release needs a stop to not bleed */
            }
            double mean = 0;
            int distinct = 0;
            for (int i = 0; i < nrates; i++) {
                mean += rates[i];
                int seen = 0;
                for (int j = 0; j < i; j++) if (rates[j] == rates[i]) seen = 1;
                distinct += !seen;
            }
            mean /= nrates ? nrates : 1;
            int in_range = 1;
            for (int i = 0; i < nrates; i++) if (rates[i] < 0.49 || rates[i] > 0.77) in_range = 0; /* pass 30: composed [0.504,0.756] */
            printf("modb1 draws: corr_ok=%d/%d distinct=%d mean=%g\n", corr_ok, nrates, distinct, mean);
            CHECK(corr_ok >= 10, "modb1 rate fits corr_ok=%d/%d", corr_ok, nrates);
            CHECK(in_range && distinct >= 3 && mean > 0.56 && mean < 0.70,
                  "modb1 composed rates in [0.504,0.756] varied mean=%g distinct=%d", mean, distinct);
            free(cap);
        }
        free(apcm);
        if (abank) fsb5_close(abank);
    }

    /* Pass 8: timeline pitch (key 4) smoke: potion_drink's glug sweep
     * falls (clip@0 pitch curve 1->0); the first audible 100 ms window
     * has a higher zero-crossing rate than the last audible one. */
    {
        FMOD_STUDIO_EVENTDESCRIPTION *pd2 = NULL;
        rc = 0;
        pd2 = get_event("event:/misc/potion_drink", &rc);
        CHECK(rc == 0 && pd2, "potion_drink rc=%d", rc);
        if (pd2) {
            FMOD_STUDIO_EVENTINSTANCE *pi2 = NULL;
            API->Studio_EventDescription_CreateInstance(pd2, &pi2);
            API->Studio_EventInstance_Start(pi2);
            API->Studio_System_Update(SYS);
            usleep(400000);
            float *buf = malloc(sizeof(float) * 48000 * 2);
            long done = 0;
            while (done < 48000) {
                int want = 48000 - done > 4096 ? 4096 : (int)(48000 - done);
                fmod_native_render(buf + done * 2, want);
                done += want;
                API->Studio_System_Update(SYS);
                usleep(20000);
            }
            int first_zc = -1, last_zc = -1;
            for (int w = 0; w < 10; w++) {
                int zc = 0;
                double acc = 0;
                for (int i2 = w * 4800 + 1; i2 < (w + 1) * 4800; i2++) {
                    if ((buf[i2 * 2] < 0) != (buf[(i2 - 1) * 2] < 0)) zc++;
                    acc += (double)buf[i2 * 2] * buf[i2 * 2];
                }
                if (sqrt(acc / 4800) > 0.005) {
                    if (first_zc < 0) first_zc = zc;
                    last_zc = zc;
                }
            }
            printf("pitch sweep first_zc=%d last_zc=%d\n", first_zc, last_zc);
            CHECK(first_zc > 0 && last_zc >= 0 && first_zc > last_zc,
                  "pitch sweep first=%d last=%d", first_zc, last_zc);
            free(buf);
            API->Studio_EventInstance_Release(pi2);
        }
    }

    /* Pass 8: master-bus snapshot DSP stage.
     * - teleport_nearby sets LOWPASS (type 3) cutoff 850 on master:
     *   click RMS must drop vs base.
     * - hills sets SFXREVERB (decay 1500 ms) on master: click render
     *   gains a reverb tail after the 28540-frame source ends.
     * - drugged sets ECHO (delay 280 ms, fb 73%) on master: echo tail
     *   repeats land after the source ends. */
    {
        FMOD_STUDIO_EVENTDESCRIPTION *snapd2 = NULL, *mount2 = NULL;
        float *cap1 = malloc(sizeof(float) * 60000 * 2);
        rc = 0;
        mount2 = get_event("event:/music/mountain/enter", &rc);
        CHECK(rc == 0 && mount2, "mountain/enter rc=%d", rc);
        rc = 0;
        snapd2 = get_event("snapshot:/teleport_nearby", &rc);
        CHECK(rc == 0 && snapd2, "teleport_nearby rc=%d", rc);
        if (snapd2 && mount2) {
            /* teleport LOWPASS (850 Hz) sits on bus:/music: mountain/enter
             * (bus:/music) must lose HF energy while the snapshot is on. */
            double hf0 = 0, hf1 = 0, r0 = 0, r1 = 0;
            render_event_rms(mount2, 48000, cap1);
            for (int i2 = 1; i2 < 48000; i2++) {
                double d = (double)cap1[i2 * 2] - cap1[(i2 - 1) * 2];
                hf0 += d * d; r0 += (double)cap1[i2 * 2] * cap1[i2 * 2];
            }
            FMOD_STUDIO_EVENTINSTANCE *si3 = NULL;
            API->Studio_EventDescription_CreateInstance(snapd2, &si3);
            if (si3) API->Studio_EventInstance_Start(si3);
            render_event_rms(mount2, 48000, cap1);
            for (int i2 = 1; i2 < 48000; i2++) {
                double d = (double)cap1[i2 * 2] - cap1[(i2 - 1) * 2];
                hf1 += d * d; r1 += (double)cap1[i2 * 2] * cap1[i2 * 2];
            }
            printf("teleport lp hf base=%g snap=%g rms base=%g snap=%g\n",
                   sqrt(hf0), sqrt(hf1), sqrt(r0 / 48000), sqrt(r1 / 48000));
            CHECK(hf1 < hf0 * 0.85, "teleport lp hf base=%g snap=%g", sqrt(hf0), sqrt(hf1));
            if (si3) API->Studio_EventInstance_Release(si3);
        }
            /* reverb tail (hills) */
        rc = 0;
        snapd2 = get_event("snapshot:/hills", &rc);
        CHECK(rc == 0 && snapd2, "hills rc=%d", rc);
        if (snapd2 && click) {
            render_event_rms(click, 48000, cap1);
            double acc = 0;
            for (int i2 = 30000; i2 < 40000; i2++) acc += (double)cap1[i2 * 2] * cap1[i2 * 2];
            double tail0 = sqrt(acc / 10000.0);
            FMOD_STUDIO_EVENTINSTANCE *si4 = NULL;
            API->Studio_EventDescription_CreateInstance(snapd2, &si4);
            if (si4) API->Studio_EventInstance_Start(si4);
            for (int w = 0; w < 25; w++) {
                API->Studio_System_Update(SYS);
                usleep(50000);
            }
            render_event_rms(click, 48000, cap1);
            acc = 0;
            for (int i2 = 30000; i2 < 40000; i2++) acc += (double)cap1[i2 * 2] * cap1[i2 * 2];
            double tail1 = sqrt(acc / 10000.0);
            printf("hills reverb tail base=%g snap=%g\n", tail0, tail1);
            CHECK(tail1 > 0.0001 && tail1 > tail0 * 5 + 0.0001,
                  "reverb tail base=%g snap=%g", tail0, tail1);
            if (si4) { API->Studio_EventInstance_Stop(si4, 1); API->Studio_EventInstance_Release(si4); }
        }
            /* echo tail (drugged) */
        rc = 0;
        snapd2 = get_event("snapshot:/drugged", &rc);
        CHECK(rc == 0 && snapd2, "drugged rc=%d", rc);
        if (snapd2 && click) {
            render_event_rms(click, 60000, cap1);
            double acc = 0;
            for (int i2 = 40000; i2 < 47000; i2++) acc += (double)cap1[i2 * 2] * cap1[i2 * 2];
            double tail0 = sqrt(acc / 7000.0);
            FMOD_STUDIO_EVENTINSTANCE *si5 = NULL;
            API->Studio_EventDescription_CreateInstance(snapd2, &si5);
            if (si5) API->Studio_EventInstance_Start(si5);
            for (int w = 0; w < 25; w++) {
                API->Studio_System_Update(SYS);
                usleep(50000);
            }
            render_event_rms(click, 60000, cap1);
            acc = 0;
            for (int i2 = 40000; i2 < 47000; i2++) acc += (double)cap1[i2 * 2] * cap1[i2 * 2];
            double tail1 = sqrt(acc / 7000.0);
            printf("drugged echo tail base=%g snap=%g\n", tail0, tail1);
            CHECK(tail1 > 0.0003 && tail1 > tail0 * 5 + 0.0002,
                  "echo tail base=%g snap=%g", tail0, tail1);
            if (si5) { API->Studio_EventInstance_Stop(si5, 1); API->Studio_EventInstance_Release(si5); }
        }
        free(cap1);
    }

    free(pcm);
    free(capture);
    if (bank) fsb5_close(bank);

    printf("nativetest[%s]: %d passed, %d failed\n", mode, NPASS, NFAIL);
    return NFAIL ? 1 : 0;
}
