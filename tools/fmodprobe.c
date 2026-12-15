/* fmodprobe.c - disposable FMOD validation helper (Pass 32).
 * Loads Core then Studio from one directory with RTLD_NOW|RTLD_GLOBAL,
 * resolves the runtime API needed for a smoke test, creates and
 * releases a Studio system, and verifies the 2.01 version line.
 * Exit codes: 0 ok (prints version hex), 2 dlopen fail, 3 missing
 * symbol, 4 version mismatch, 5 create/release fail.
 * usage: fmodprobe <lib_dir> */
#include <dlfcn.h>
#include <stdio.h>
#include <string.h>

typedef unsigned int (*GetVersionFn)(void *, unsigned int *);
typedef int (*StudioCreateFn)(void **, unsigned int);
typedef int (*StudioReleaseFn)(void *);
typedef int (*GetCoreFn)(void *, void **);

int main(int argc, char **argv) {
    if (argc < 2) { fprintf(stderr, "usage: fmodprobe <lib_dir>\n"); return 2; }
    char path[4096];
    snprintf(path, sizeof path, "%s/libfmod.dylib", argv[1]);
    if (!dlopen(path, RTLD_NOW | RTLD_GLOBAL)) {
        fprintf(stderr, "dlopen core: %s\n", dlerror());
        return 2;
    }
    snprintf(path, sizeof path, "%s/libfmodstudio.dylib", argv[1]);
    if (!dlopen(path, RTLD_NOW | RTLD_GLOBAL)) {
        fprintf(stderr, "dlopen studio: %s\n", dlerror());
        return 2;
    }
    GetVersionFn getver = (GetVersionFn)dlsym(RTLD_DEFAULT, "FMOD_System_GetVersion");
    StudioCreateFn create = (StudioCreateFn)dlsym(RTLD_DEFAULT, "FMOD_Studio_System_Create");
    StudioReleaseFn release = (StudioReleaseFn)dlsym(RTLD_DEFAULT, "FMOD_Studio_System_Release");
    GetCoreFn getcore = (GetCoreFn)dlsym(RTLD_DEFAULT, "FMOD_Studio_System_GetCoreSystem");
    if (!getver || !create || !release || !getcore) {
        fprintf(stderr, "missing symbols\n");
        return 3;
    }
    void *sys = NULL;
    if (create(&sys, 0x00020105) != 0 || !sys) {
        fprintf(stderr, "studio create failed\n");
        return 5;
    }
    void *core = NULL;
    unsigned version = 0;
    int ok = getcore(sys, &core) == 0 && core && getver(core, &version) == 0;
    release(sys);
    if (!ok) {
        fprintf(stderr, "core version query failed\n");
        return 5;
    }
    printf("%08x\n", version);
    if ((version & 0xFFFFFF00u) != 0x00020100u) return 4; /* expected 2.01.x */
    return 0;
}
