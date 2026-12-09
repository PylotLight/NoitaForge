// The noitaforge launcher: map noita.exe and the recompiled DLLs (msvcp120.dll) from the game directory, set
// up the guest process and main thread, bind imports (to recompiled DLLs' exports, otherwise to host
// thunks), run the DLLs' entry points (DllMain) and then the exe's recompiled entry point.
//   noitaforge [args]     (game files from $NOITAFORGE_GAME_DIR, then the deprecated $NOITA_DIR, then
//                       $HOME/Games/Noita; args go to the game)
//   NOITAFORGE_TRACE=1    log every host import call to stderr
//   NOITAFORGE_TRACE=a,b  only the imports whose dll!name contains a or b (e.g. SDL_SetWindow,glViewport)
//   NOITAFORGE_COUNT_IMPORTS=<file>   write per-import call counts to <file> at exit
//   NOITAFORGE_ICPROF=<file>          write indirect-call (site, target) counts at exit or SIGTERM (--icprof builds)
//   NOITAFORGE_JOBLOG=<file>          log the job system (worker jobs, main-thread waits), see joblog.c
//   NOITAFORGE_CPUS, NOITAFORGE_QOS, NOITAFORGE_YIELD   scheduling knobs, see sched.h
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "host.h"
#include "joblog.h"
#include "msvcr120.h"
#include "proc.h"
#include "rt.h"
#include "sched.h"

enum { EXE_BASE = 0x400000, EXIT_RET = 0x0badf000 };
extern const uint32_t EXE_ENTRY;  // of the noita.exe build_all.py recompiled (table.c)

// Recompiled DLLs, in load order, at their bases from tools/pe.py MODULES.
static const struct { const char *file; uint32_t base, entry; } DLLS[] = {
    {"msvcp120.dll", 0x18000000, 0x1803b707},
};
enum { NDLLS = sizeof DLLS / sizeof *DLLS, DLL_PROCESS_ATTACH = 1 };

#ifdef NOITAFORGE_PGO_GEN
// The instrumented build (tools/build_all.py --pgo gen) writes its profile at exit, but perfbench stops the game
// with SIGTERM: write it from the handler too. Guest threads keep counting meanwhile; the profile is a sample.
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
    if ((!dir || !*dir) && getenv("HOME")) {  // ~/.noitaforgerc, the key the engine and the shell read
        char rc[4096], line[4096];
        snprintf(rc, sizeof rc, "%s/.noitaforgerc", getenv("HOME"));
        FILE *f = fopen(rc, "r");
        if (f) {
            while (fgets(line, sizeof line, f)) {
                // sizeof-1 keeps the '=' inside the compared key: comparing only the first 19
                // bytes skipped past the name but not the '=', and line+19 then started at
                // the '=' itself, so the game dir read back as "=/Users/...".
                static const char key[] = "NOITAFORGE_GAME_DIR=";
                if (strncmp(line, key, sizeof key - 1)) continue;
                char *v = line + (sizeof key - 1);
                size_t n = strlen(v);
                while (n && (v[n - 1] == '\n' || v[n - 1] == '\r')) v[--n] = 0;
                if (n) { snprintf(dir_buf, sizeof dir_buf, "%s", v); dir = dir_buf; }
                break;
            }
            fclose(f);
        }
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
    const char *icprof = getenv("NOITAFORGE_ICPROF");
    if (icprof && *icprof) {
        rt_icprof(icprof);
        signal(SIGTERM, icprof_term);
    }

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

    for (int i = 0; i < NDLLS; i++) {  // DllMain(hinstDLL, DLL_PROCESS_ATTACH, lpReserved)
        uint32_t args[] = {DLLS[i].base, DLL_PROCESS_ATTACH, 1};  // non-NULL: a static load
        if (rt_trace) fprintf(stderr, "[noitaforge] %s DllMain\n", DLLS[i].file);
        if (!call_guest(&c, DLLS[i].entry, 3, args)) {
            fprintf(stderr, "%s: DllMain failed\n", DLLS[i].file);
            return 2;
        }
    }

    // The entry point takes no arguments; it returns only if the CRT's exit path does.
    c.esp -= 4;
    wr32(c.esp, EXIT_RET);
    guest_call(&c, entry);
    fprintf(stderr, "[noitaforge] entry point returned %#x\n", c.eax);
    return (int)c.eax;
}
