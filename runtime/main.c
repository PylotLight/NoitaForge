#include <CommonCrypto/CommonDigest.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "crash.h"
#include "host.h"
#include "glmetal.h"
#include "joblog.h"
#include "msvcr120.h"
#include "proc.h"
#include "rt.h"
#include "sched.h"
#include "opengl32.h"

#include "devkit.h"  // mod/dev kit slice 1a: the console server (no-op unless NOITAFORGE_DEV=1)

enum { EXE_BASE = 0x400000, EXIT_RET = 0x0badf000 };
extern const uint32_t EXE_ENTRY;  // of the noita.exe build_all.py recompiled (table.c)
extern const unsigned char EXE_SHA256[32];
void steam_env_init(void);  // steam.c

// The recompiled code is for one exact noita.exe: the entry point alone can't tell two builds apart.
static int exe_matches(const char *path) {
    FILE *f = fopen(path, "rb");
    if (!f) return 0;
    CC_SHA256_CTX h;
    CC_SHA256_Init(&h);
    unsigned char buf[1 << 16], sum[CC_SHA256_DIGEST_LENGTH];
    size_t n;
    while ((n = fread(buf, 1, sizeof buf, f))) CC_SHA256_Update(&h, buf, (CC_LONG)n);
    fclose(f);
    CC_SHA256_Final(sum, &h);
    return !memcmp(sum, EXE_SHA256, sizeof sum);
}

static const struct { const char *file; uint32_t base, entry; } DLLS[] = {
    {"msvcp120.dll", 0x18000000, 0x1803b707},
};
enum { NDLLS = sizeof DLLS / sizeof *DLLS, DLL_PROCESS_ATTACH = 1 };

#ifdef NOITAFORGE_PGO_GEN
int __llvm_profile_write_file(void);
static void pgo_term(int sig) {
    (void)sig;
    __llvm_profile_write_file();
    _exit(0);
}
#endif

static void icprof_term(int sig) {  // perfbench stops the game with SIGTERM
    (void)sig;
    rt_icprof_write();
    _exit(0);
}

int main(int argc, char **argv) {
#ifdef NOITAFORGE_PGO_GEN
    signal(SIGTERM, pgo_term);
#endif
    const char *dir = getenv("NOITAFORGE_GAME_DIR");  // the same resolution as pe.py and tools/noitaforge_env.sh
    if (!dir || !*dir) dir = getenv("NOITA_DIR");   // the deprecated alias
    char dir_buf[4096];
    if ((!dir || !*dir) && getenv("HOME")) {  // ~/Library/Application Support/noitaforge/noita: one line, the plain path
        char rc[4096];
        snprintf(rc, sizeof rc, "%s/Library/Application Support/noitaforge/noita", getenv("HOME"));
        FILE *f = fopen(rc, "r");
        if (f && fgets(dir_buf, sizeof dir_buf, f)) {
            size_t n = strlen(dir_buf);
            while (n && (dir_buf[n - 1] == '\n' || dir_buf[n - 1] == '\r')) dir_buf[--n] = 0;
            if (n) dir = dir_buf;
        }
        if (f) fclose(f);
    }
    if (!dir || !*dir) {  // the app-managed default install
        snprintf(dir_buf, sizeof dir_buf, "%s/Library/Application Support/noitaforge/game",
                 getenv("HOME") ? getenv("HOME") : "");
        dir = dir_buf;
    }
    char path[4096];
    snprintf(path, sizeof path, "%s/noita.exe", dir);
    const char *trace = getenv("NOITAFORGE_TRACE");
    rt_trace = trace && *trace && strcmp(trace, "0");
    if (rt_trace && strcmp(trace, "1")) rt_trace_filter = trace;
    const char *counts = getenv("NOITAFORGE_COUNT_IMPORTS");
    if (counts && *counts) rt_count_imports(counts);
    const char *glmode = getenv("NOITAFORGE_GL");
    /* Source for the shared status model: the launch resolvers (launcher /
     * raw-run script) collapse saved/default/env into NOITAFORGE_GL and
     * convey the origin privately, so the title and the Mod Settings rows
     * can tell a saved Metal from an environment-forced one. Raw dev runs
     * set no origin: a present GL value is the environment override. */
    const char *glorigin = getenv("NOITAFORGE_GL_SOURCE");
    int gfx_src = glorigin && !strcmp(glorigin, "saved") ? 2
                  : glorigin && !strcmp(glorigin, "environment") ? 1
                  : glorigin && !strcmp(glorigin, "default") ? 0
                  : glmode && *glmode ? 1 : 0;
    int gfx_fallback = 0;
    if (glmode && !strcmp(glmode, "metal")) {
        gl_backend_metal = 1;
        if (!gl_metal_init()) {
            fprintf(stderr, "[noitaforge] NOITAFORGE_GL=metal failed; falling back to host GL\n");
            gl_backend_metal = 0;
            gfx_fallback = 1;
        }
        fprintf(stderr, "[noitaforge] GL backend: metal=%d (asked '%s')\n", gl_backend_metal, glmode);
    }
    nf_engines_publish_graphics(gl_backend_metal, gfx_src, gfx_fallback ? "metal init failed" : "");
    const char *survey = getenv("NOITAFORGE_GLSURVEY");
    if (survey && *survey) rt_gl_survey(survey);
    const char *icprof = getenv("NOITAFORGE_ICPROF");
    if (icprof && *icprof) {
        rt_icprof(icprof);
        signal(SIGTERM, icprof_term);
    }
    crash_init();  // guest-fault and honest-exit reports in ~/Library/Logs/noitaforge

    if (!exe_matches(path)) {
        fprintf(stderr, "%s isn't the noita.exe this binary was recompiled from (rebuild for this game folder)\n", path);
        return 2;
    }
    // Export the resolved game dir so runtime pieces that read it back see the same
    // install the engine is using (the native audio backend resolves fmod.dll from it;
    // without it Vorbis voices fail to decode and only PCM beds sound). setenv rides
    // here because it isn't thread-safe and no guest thread exists yet.
    setenv("NOITAFORGE_GAME_DIR", dir, 1);
    steam_env_init();  // before any guest thread: setenv isn't thread-safe

    sched_init();
    rt_init();
    uint32_t entry = rt_map_pe(path, EXE_BASE);
    if (entry != EXE_ENTRY) {  // the recompiled code is for one specific build of the game
        fprintf(stderr, "%s: entry point %#x, expected %#x (a different noita.exe build?)\n", path, entry, EXE_ENTRY);
        return 2;
    }
    for (int i = 0; i < NDLLS; i++) {
        char dll[4096];
        snprintf(dll, sizeof dll, "%s/%s", dir, DLLS[i].file);
        if (rt_map_pe(dll, DLLS[i].base) != DLLS[i].entry) {
            fprintf(stderr, "%s: unexpected entry point (a different build?)\n", dll);
            return 2;
        }
        rt_register_module(DLLS[i].file, DLLS[i].base);
    }
    rt_process_init(EXE_BASE);
    CPU c = {.fpu_cw = 0x27f};  // Windows default: 53-bit precision, round-to-nearest, all masked
    rt_thread_init(&c);
    int slots = rt_bind_imports(EXE_BASE);
    for (int i = 0; i < NDLLS; i++) slots += rt_bind_imports(DLLS[i].base);
    joblog_init(EXE_BASE);
    crt_init(argc, argv);
    if (chdir(dir)) { perror(dir); return 2; }  // the game finds data/ etc. relative to its own directory
    if (rt_trace) fprintf(stderr, "[noitaforge] mapped %s, bound %d import slots, entry %#x\n", path, slots, entry);
    devkit_server_start();  // devkit A4: the console thread; no-op unless NOITAFORGE_DEV=1

    for (int i = 0; i < NDLLS; i++) {  // DllMain(hinstDLL, DLL_PROCESS_ATTACH, lpReserved)
        uint32_t args[] = {DLLS[i].base, DLL_PROCESS_ATTACH, 1};  // non-NULL: a static load
        if (rt_trace) fprintf(stderr, "[noitaforge] %s DllMain\n", DLLS[i].file);
        if (!call_guest(&c, DLLS[i].entry, 3, args)) {
            fprintf(stderr, "%s: DllMain failed\n", DLLS[i].file);
            devkit_server_stop();
            return 2;
        }
    }

    c.esp -= 4;
    wr32(c.esp, EXIT_RET);
    guest_call(&c, entry);
    devkit_server_stop();  // clean exit: the server thread joins and dev.sock goes away with it
    fprintf(stderr, "[noitaforge] entry point returned %#x\n", c.eax);
    return (int)c.eax;
}
