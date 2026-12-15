/*
 * dualprobe.c - developer-only dual-path mirror driver (Pass 29,
 * docs/AUDIO-PASS-28-DUALPATH.md). NOT shipped in any product build:
 * it dlopens the sibling-checkout Mac FMOD 2.01.23 runtime (dev
 * oracle only, same status as oracle.c/audiobench stock mode) and
 * drives one event instance through stock FMOD and the native
 * skeleton simultaneously in one process, comparing return codes,
 * parameter finals, timeline positions, SOUND_PLAYED/STOPPED counts
 * and rendered energy at a shared DSP-frame watermark.
 *
 * Prerequisites (dev machine only): FMOD 2.01.x Mac SDK headers/libs
 * from the sibling NoitaForge checkout, game banks + fmod.dll.
 *
 * Build (from integration root):
 *   API="$(cd ../NoitaForge/build/fmod_api && pwd)"
 *   G="$HOME/Library/Application Support/noitaforge/game"
 *   clang -O1 -Iruntime -I"$API/inc" poc/fmod-engine/dualprobe.c \
 *     runtime/fmod_native.c runtime/fmodbank.c runtime/fsb5.c \
 *     runtime/stb_vorbis.c -lm -framework CoreFoundation \
 *     -framework CoreAudio -o dualprobe
 *
 * Run:
 *   ./dualprobe "$API/lib" "$G/data/audio/Desktop" "$G/fmod.dll" \
 *     event:/collision/rock intensity .8
 *   ./dualprobe "$API/lib" "$G/data/audio/Desktop" "$G/fmod.dll" \
 *     event:/animals/assassin/movement_loop speed 5
 * Set NOITAFORGE_DUAL_NRT=1 (plus NOITAFORGE_NATIVE_DSPCLOCK_RENDER=1)
 * for the deterministic NOSOUND_NRT stepped control.
 *
 * Pass 33 extensions (boundary/pressure contract, AUDIO-PASS-31 s2):
 *   NOITAFORGE_DUAL_DIST=<px> listener at origin, event placed at
 *     x=<px> via Set3DAttributes on both sides (Tier B distance cells).
 *   NOITAFORGE_DUAL_BURST=<n> start n-1 extra instances of the same
 *     event/param per side alongside the target (Tier D contention).
 *   NOITAFORGE_DUAL_PLANT_STOP=1 never start the native shadow
 *     instance (planted missing-emission negative control: detector
 *     must report CALLBACK_COUNT_DIVERGENCE and LEVEL reverse
 *     silence). Stopping after Start is too late: PLAYED fires
 *     during Start/Update on both sides (checkpoint finding).
 *   NOITAFORGE_DUAL_STEPS=<n> override the poll-step count.
 *   NOITAFORGE_DUAL_NOPARAM=1 skip Set/GetParameterByName entirely
 *     (param-less events; pass 37 driver completion).
 *   NOITAFORGE_DUAL_SNAP=<snapshot:/path> also create/start a
 *     snapshot instance on both sides mid-trace (step 25..100),
 *     stop it after (Tier C snapshot cells over a bed/source).
 *
 * Exit codes: 0 = MATCH (no sustained PLAYED divergence),
 * 10 = CLASS CALLBACK_COUNT_DIVERGENCE sustained >=10 polls,
 * other nonzero = harness/setup failure.
 *
 * Audibility tap (NRT mode): NOITAFORGE_DUAL_WAV=<path> routes the
 * stock side through WAVWRITER_NRT and compares whole-render RMS
 * against the native rendered power, printing a LEVEL line and, for
 * |delta| > 3 dB, CLASS LEVEL_DIVERGENCE (exit still reflects the
 * callback class). NOITAFORGE_DUAL_PLANT_DB=<db> attenuates only the
 * native shadow instance by that many dB after Start: the planted
 * check proves level detection fires while PLAYED counts stay equal.
 */
#define FMOD_REAL_HEADERS
#include "fmod.h"

#include <dlfcn.h>
#include <glob.h>
#include <math.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

extern int fmod_native_render(float *, int);
extern int fmod_native_active_voices(void);

#define CHECK(x)                                                       \
    do {                                                               \
        int r = (x);                                                   \
        if (r) { fprintf(stderr, "%s:%d rc=%d\n", #x, __LINE__, r); exit(1); } \
    } while (0)
#define EXTRA(x)                                                       \
    __typeof__(&FMOD_##x) xname_##x =                                  \
        (__typeof__(&FMOD_##x))dlsym(RTLD_DEFAULT, "FMOD_" #x);        \
    if (!xname_##x) return 8

static _Atomic int played[2], stopped[2];

#define CB(i)                                                          \
    static FMOD_RESULT cb##i(FMOD_STUDIO_EVENT_CALLBACK_TYPE t,        \
                             FMOD_STUDIO_EVENTINSTANCE *e, void *p) {  \
        (void)e; (void)p;                                              \
        if (t == 0x2000) played[i]++;                                  \
        if (t == 0x4000) stopped[i]++;                                 \
        return 0;                                                      \
    }
CB(0) CB(1)

int main(int argc, char **argv) {
    if (argc < 7) {
        fprintf(stderr, "usage: dualprobe <fmod_lib_dir> <bankdir> <fmod.dll> <event:/path> <param> <value>\n");
        return 2;
    }
    const char *noparam_env = getenv("NOITAFORGE_DUAL_NOPARAM");
    int noparam = noparam_env && *noparam_env && strcmp(noparam_env, "0");
    const char *dist_env = getenv("NOITAFORGE_DUAL_DIST");
    float dist_px = dist_env && *dist_env ? (float)atof(dist_env) : -1.0f;
    const char *burst_env = getenv("NOITAFORGE_DUAL_BURST");
    int burst_n = burst_env && *burst_env ? atoi(burst_env) : 1;
    if (burst_n < 1) burst_n = 1;
    FMOD_STUDIO_EVENTINSTANCE **burst[2] = {NULL, NULL};
    const char *nrt = getenv("NOITAFORGE_DUAL_NRT");
    int is_nrt = nrt && *nrt && strcmp(nrt, "0");
    char path[2048];
    FmodApi stock = {0};
    int syms = 0;
    for (int i = 0; i < 2; i++) {
        snprintf(path, sizeof path, "%s/libfmod%s.dylib", argv[1], i ? "studio" : "");
        if (!dlopen(path, RTLD_NOW | RTLD_GLOBAL)) { puts(dlerror()); return 2; }
    }
#define LOAD(ret, n, args)                                             \
    if (!(*(void **)&stock.n = dlsym(RTLD_DEFAULT, "FMOD_" #n))) return 3; \
    syms++;
    FMOD_API(LOAD)
#undef LOAD
    EXTRA(Studio_EventInstance_GetChannelGroup);
    EXTRA(ChannelGroup_GetNumDSPs);
    EXTRA(ChannelGroup_GetDSP);
    EXTRA(DSP_GetType);
    EXTRA(DSP_GetNumParameters);
    EXTRA(DSP_GetParameterFloat);
    EXTRA(ChannelGroup_GetDSPClock);
    EXTRA(System_GetChannelsPlaying);
    EXTRA(Studio_System_FlushSampleLoading);
    EXTRA(Studio_System_FlushCommands);
    EXTRA(System_GetSoftwareFormat);
    EXTRA(System_SetSoftwareFormat);

    const FmodApi *a[2] = {&stock, &FMOD_NATIVE_SKELETON};
    FMOD_STUDIO_SYSTEM *s[2];
    FMOD_SYSTEM *c[2];
    FMOD_STUDIO_EVENTDESCRIPTION *d[2];
    FMOD_STUDIO_EVENTINSTANCE *e[2];
    FMOD_STUDIO_EVENTINSTANCE *snap_inst[2] = {NULL, NULL};
    const char *snap_path = getenv("NOITAFORGE_DUAL_SNAP");
    FMOD_CHANNELGROUP *master = NULL;

    setenv("NOITAFORGE_NATIVE_BANKS", argv[2], 1);
    setenv("NOITAFORGE_NATIVE_FMOD_DLL", argv[3], 1);
    unsetenv("NOITAFORGE_NATIVE_AUDIO_OUT"); /* native renders silently into memory */
    setenv("NOITAFORGE_NATIVE_PLAYLIST_SEED", "12345", 1);

    snprintf(path, sizeof path, "%s/*.bank", argv[2]);
    glob_t g = {0};
    glob(path, 0, 0, &g);
    printf("syms=%d banks=%zu mode=%s\n", syms, g.gl_pathc, is_nrt ? "nrt" : "realtime");

    for (int i = 0; i < 2; i++) {
        CHECK(a[i]->Studio_System_Create(s + i, 0x20105));
        CHECK(a[i]->Studio_System_GetCoreSystem(s[i], c + i));
        unsigned v;
        CHECK(a[i]->System_GetVersion(c[i], &v));
        printf("side%d version=%x ", i, v);
        const char *wavp = getenv("NOITAFORGE_DUAL_WAV");
        FMOD_OUTPUTTYPE out_type = is_nrt ? FMOD_OUTPUTTYPE_NOSOUND_NRT : FMOD_OUTPUTTYPE_NOSOUND;
        if (!i && is_nrt && wavp && *wavp) out_type = FMOD_OUTPUTTYPE_WAVWRITER_NRT;
        CHECK(a[i]->System_SetOutput(c[i], out_type));
        CHECK(a[i]->System_SetDSPBufferSize(c[i], 512, 4));
        if (!i) CHECK(xname_System_SetSoftwareFormat(c[i], 48000, FMOD_SPEAKERMODE_STEREO, 0));
        void *extra = NULL;
        if (!i && is_nrt && wavp && *wavp) extra = (void *)wavp;
        CHECK(a[i]->Studio_System_Initialize(s[i], 512, FMOD_STUDIO_INIT_SYNCHRONOUS_UPDATE, 0, extra));
        if (!i) {
            int rate;
            CHECK(xname_System_GetSoftwareFormat(c[i], &rate, NULL, NULL));
            printf("rate=%d ", rate);
        }
        /* strings bank first, then the rest (both engines) */
        for (int first = 1; first >= 0; first--)
            for (size_t j = 0; j < g.gl_pathc; j++) {
                if (!!strstr(g.gl_pathv[j], ".strings.") != first) continue;
                FMOD_STUDIO_BANK *b = NULL;
                CHECK(a[i]->Studio_System_LoadBankFile(s[i], g.gl_pathv[j], 0, &b));
            }
        CHECK(a[i]->Studio_System_GetEvent(s[i], argv[4], d + i));
        CHECK(a[i]->Studio_EventDescription_LoadSampleData(d[i]));
        CHECK(a[i]->Studio_EventDescription_CreateInstance(d[i], e + i));
        CHECK(a[i]->Studio_EventInstance_SetCallback(e[i], i ? cb1 : cb0, 0x6000));
        if (!noparam) CHECK(a[i]->Studio_EventInstance_SetParameterByName(e[i], argv[5], atof(argv[6]), 1));
        if (dist_px >= 0) {
            FMOD_3D_ATTRIBUTES la, pa;
            memset(&la, 0, sizeof la); memset(&pa, 0, sizeof pa);
            la.forward.z = 1; la.up.y = 1;
            pa.position.x = dist_px; pa.forward.z = 1; pa.up.y = 1;
            CHECK(a[i]->Studio_System_SetListenerAttributes(s[i], 0, &la, NULL));
            CHECK(a[i]->Studio_EventInstance_Set3DAttributes(e[i], &pa));
        }
        if (burst_n > 1) {
            burst[i] = calloc(burst_n - 1, sizeof(FMOD_STUDIO_EVENTINSTANCE *));
            for (int k = 0; k < burst_n - 1; k++) {
                CHECK(a[i]->Studio_EventDescription_CreateInstance(d[i], &burst[i][k]));
                CHECK(a[i]->Studio_EventInstance_SetCallback(burst[i][k], i ? cb1 : cb0, 0x6000));
                if (!noparam) CHECK(a[i]->Studio_EventInstance_SetParameterByName(burst[i][k], argv[5], atof(argv[6]), 1));
                if (dist_px >= 0) {
                    FMOD_3D_ATTRIBUTES pa;
                    memset(&pa, 0, sizeof pa);
                    pa.position.x = dist_px; pa.forward.z = 1; pa.up.y = 1;
                    CHECK(a[i]->Studio_EventInstance_Set3DAttributes(burst[i][k], &pa));
                }
            }
        }
        if (snap_path && *snap_path) {
            FMOD_STUDIO_EVENTDESCRIPTION *sd = NULL;
            CHECK(a[i]->Studio_System_GetEvent(s[i], snap_path, &sd));
            CHECK(a[i]->Studio_EventDescription_LoadSampleData(sd));
            CHECK(a[i]->Studio_EventDescription_CreateInstance(sd, &snap_inst[i]));
            CHECK(a[i]->Studio_EventInstance_SetCallback(snap_inst[i], i ? cb1 : cb0, 0x6000));
        }
        puts("ready");
    }
    CHECK(xname_Studio_System_FlushCommands(s[0]));
    CHECK(xname_Studio_System_FlushSampleLoading(s[0]));
    CHECK(stock.System_GetMasterChannelGroup(c[0], &master));

    unsigned long long start = 0, now = 0;
    CHECK(xname_ChannelGroup_GetDSPClock(master, &start, NULL));
    long frames = 0;
    int mismatch = 0, sustained = 0, div_step = -1;
    long div_frame = -1, div_pos0 = 0, div_pos1 = 0;
    int max_pos_delta = 0;
    double power = 0;
    float buf[1024];

    { const char *ps = getenv("NOITAFORGE_DUAL_PLANT_STOP");
      if (ps && *ps && strcmp(ps, "0")) printf("planted native never-start (missing-emission control)\n"); }
    for (int i = 0; i < 2; i++) {
        const char *ps = getenv("NOITAFORGE_DUAL_PLANT_STOP");
        if (i == 1 && ps && *ps && strcmp(ps, "0")) continue; /* planted: native shadow stays silent */
        CHECK(a[i]->Studio_EventInstance_Start(e[i]));
        for (int k = 0; k + 1 < burst_n; k++) CHECK(a[i]->Studio_EventInstance_Start(burst[i][k]));
        CHECK(a[i]->Studio_System_Update(s[i]));
    }
    if (burst_n > 1) printf("burst=%d instances per side\n", burst_n);
    /* (plant-stop now handled by never-starting the native shadow) */
    const char *plant = getenv("NOITAFORGE_DUAL_PLANT_DB");
    if (plant && *plant) {
        double db = atof(plant);
        float g = (float)pow(10.0, db / 20.0);
        CHECK(a[1]->Studio_EventInstance_SetVolume(e[1], g));
        printf("planted native attenuation %g dB (gain %g)\n", db, g);
    }
    int steps = strstr(argv[4], "rock") ? 20 : 400;
    { const char *st = getenv("NOITAFORGE_DUAL_STEPS");
      if (st && *st) steps = atoi(st); }
    for (int step = 1; step <= steps; step++) {
        usleep(is_nrt ? 1500 : 10000);
        CHECK(xname_ChannelGroup_GetDSPClock(master, &now, NULL));
        /* explicit mixer-clock alignment: render native only up to the
         * stock DSP watermark (whole 512-frame blocks); the residual
         * sub-block lag is bounded drift, reported via positions */
        while (frames + 512 <= (long)(now - start)) {
            fmod_native_render(buf, 512);
            frames += 512;
            for (int j = 0; j < 1024; j++) power += (double)buf[j] * buf[j];
        }
        if (snap_path && *snap_path && step == 25) {
            for (int i = 0; i < 2; i++) CHECK(a[i]->Studio_EventInstance_Start(snap_inst[i]));
            printf("snapshot engaged %s\n", snap_path);
        }
        if (snap_path && *snap_path && step == 100) {
            for (int i = 0; i < 2; i++) CHECK(a[i]->Studio_EventInstance_Stop(snap_inst[i], FMOD_STUDIO_STOP_ALLOWFADEOUT));
            printf("snapshot released\n");
        }
        int pos[2];
        float val[2], fin[2];
        for (int i = 0; i < 2; i++) {
            CHECK(a[i]->Studio_System_Update(s[i]));
            CHECK(a[i]->Studio_EventInstance_GetTimelinePosition(e[i], pos + i));
            if (!noparam) CHECK(a[i]->Studio_EventInstance_GetParameterByName(e[i], argv[5], val + i, fin + i));
            else val[i] = fin[i] = 0;
        }
        int pd = abs(pos[0] - pos[1]);
        if (step > 5 && pd > max_pos_delta) max_pos_delta = pd;
        if (step == 5 || step == 100 || step == 300 || step == 400)
            printf("step=%d frames=%ld pos=%d/%d value=%g/%g final=%g/%g played=%d/%d stopped=%d/%d\n",
                   step, frames, pos[0], pos[1], val[0], val[1], fin[0], fin[1],
                   played[0], played[1], stopped[0], stopped[1]);
        if (played[0] != played[1]) {
            if (++mismatch == 10) {
                sustained = 1;
                div_step = step; div_frame = frames; div_pos0 = pos[0]; div_pos1 = pos[1];
                printf("DIFF sustained 10 polls frame=%ld pos=%d/%d played=%d/%d stopped=%d/%d\n",
                       frames, pos[0], pos[1], played[0], played[1], stopped[0], stopped[1]);
            }
        } else {
            mismatch = 0;
        }
        if (step == 5) {
            FMOD_CHANNELGROUP *cg = NULL;
            int real = 0, total = 0, n = 0;
            CHECK(xname_System_GetChannelsPlaying(c[0], &total, &real));
            printf("stock channels=%d real=%d native voices=%d\n", total, real, fmod_native_active_voices());
            int rc = xname_Studio_EventInstance_GetChannelGroup(e[0], &cg);
            if (rc) {
                printf("no group rc=%d\n", rc);
            } else {
                unsigned long long t = clock_gettime_nsec_np(CLOCK_MONOTONIC);
                int reads = 0;
                for (int k = 0; k < 100; k++) {
                    CHECK(xname_ChannelGroup_GetNumDSPs(cg, &n));
                    for (int j = 0; j < n; j++) {
                        FMOD_DSP *x = NULL;
                        FMOD_DSP_TYPE type;
                        int count;
                        CHECK(xname_ChannelGroup_GetDSP(cg, j, &x));
                        CHECK(xname_DSP_GetType(x, &type));
                        CHECK(xname_DSP_GetNumParameters(x, &count));
                        float z;
                        if (count && !xname_DSP_GetParameterFloat(x, 0, &z, NULL, 0)) {
                            reads++;
                            if (!k) printf("type=%d p0=%g ", type, z);
                        }
                    }
                }
                printf("nodes=%d float reads=%d us/walk=%.1f\n", n, reads,
                       (double)(clock_gettime_nsec_np(CLOCK_MONOTONIC) - t) / 1e5);
            }
        }
    }
    printf("native energy=%g\n", power);
    {   /* audibility: stock WAV RMS vs native rendered RMS */
        const char *wavp = getenv("NOITAFORGE_DUAL_WAV");
        if (is_nrt && wavp && *wavp && frames > 0) {
            FILE *wf = fopen(wavp, "rb");
            if (wf) {
                /* FMOD 2.01 WAVWRITER: 68-byte header, 48 kHz stereo PCM16 */
                unsigned char hdr[68];
                if (fread(hdr, 1, sizeof hdr, wf) == sizeof hdr) {
                    double ss = 0;
                    long n = 0;
                    int16_t v;
                    while (fread(&v, 2, 1, wf) == 1) { double x = v / 32768.0; ss += x * x; n++; }
                    double stock_rms = n ? sqrt(ss / n) : 0;
                    double native_rms = sqrt(power / (double)(frames * 2));
                    /* reverse silence is a divergence, not 0 dB (checkpoint fix) */
                    double delta_db = (stock_rms > 0 && native_rms > 0) ? 20.0 * log10(native_rms / stock_rms)
                                      : (stock_rms > 0 && native_rms == 0) ? -99.0
                                      : (native_rms > 0 && stock_rms == 0) ? 99.0 : 0;
                    printf("LEVEL stock_rms=%.6g native_rms=%.6g delta_db=%+.2f samples=%ld\n",
                           stock_rms, native_rms, delta_db, n);
                    if (fabs(delta_db) > 3.0)
                        printf("CLASS LEVEL_DIVERGENCE delta_db=%+.2f (threshold 3 dB)\n", delta_db);
                }
                fclose(wf);
            }
        }
    }
    if (sustained) {
        printf("CLASS CALLBACK_COUNT_DIVERGENCE first_sustained_step=%d frame=%ld pos=%ld/%ld played=%d/%d max_pos_delta_ms=%d\n",
               div_step, div_frame, div_pos0, div_pos1, played[0], played[1], max_pos_delta);
    } else {
        printf("CLASS MATCH played=%d/%d stopped=%d/%d max_pos_delta_ms=%d (residual clock/rate drift, see positions)\n",
               played[0], played[1], stopped[0], stopped[1], max_pos_delta);
    }
    for (int i = 0; i < 2; i++) {
        if (snap_inst[i]) {
            CHECK(a[i]->Studio_EventInstance_Stop(snap_inst[i], FMOD_STUDIO_STOP_IMMEDIATE));
            CHECK(a[i]->Studio_EventInstance_Release(snap_inst[i]));
        }
        for (int k = 0; k + 1 < burst_n; k++) {
            CHECK(a[i]->Studio_EventInstance_Stop(burst[i][k], FMOD_STUDIO_STOP_IMMEDIATE));
            CHECK(a[i]->Studio_EventInstance_Release(burst[i][k]));
        }
        CHECK(a[i]->Studio_EventInstance_Stop(e[i], FMOD_STUDIO_STOP_IMMEDIATE));
        CHECK(a[i]->Studio_EventInstance_Release(e[i]));
        CHECK(a[i]->Studio_System_Update(s[i]));
        CHECK(a[i]->Studio_System_Release(s[i]));
    }
    return sustained ? 10 : 0;
}
