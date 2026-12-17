#include <CommonCrypto/CommonDigest.h>
#include <dirent.h>
#include <mach-o/dyld.h>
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
#include "gsimrt.h"  // GPU sim at the frame boundary (NOITAFORGE_SIM=gpu|off, fail-closed)
#include "lift_null.h"  // cont55: lifted-fmod game-path routing (bind-time wrap; inert unless AUDIO_MODE=lifted-fmod)
#include "lifted_manifest.h"  // cont58: EMBEDDED combined manifest hash (engine-generated; placeholder only in this header's absence is a build bug)

enum { EXE_BASE = 0x400000, EXIT_RET = 0x0badf000 };
extern const uint32_t EXE_ENTRY;  // of the noita.exe build_all.py recompiled (table.c)
extern const unsigned char EXE_SHA256[32];
void steam_env_init(void);  // steam.c

/* Cont56: streaming MD5 hex (lowercase) of a file; 0 on success. */
static int md5_file_hex(const char *path, char out[33]) {
    FILE *f = fopen(path, "rb");
    if (!f) return -1;
    CC_MD5_CTX h;
    CC_MD5_Init(&h);
    unsigned char buf[1 << 16], sum[CC_MD5_DIGEST_LENGTH];
    size_t n;
    while ((n = fread(buf, 1, sizeof buf, f))) CC_MD5_Update(&h, buf, (CC_LONG)n);
    int rd_err = ferror(f);
    fclose(f);
    if (rd_err) return -1;
    CC_MD5_Final(sum, &h);
    for (int i = 0; i < CC_MD5_DIGEST_LENGTH; i++) sprintf(out + 2 * i, "%02x", sum[i]);
    out[32] = 0;
    return 0;
}

/* Cont57: streaming SHA256 hex (lowercase); 0 on success. */
static int sha256_file_hex(const char *path, char out[65]) {
    FILE *f = fopen(path, "rb");
    if (!f) return -1;
    CC_SHA256_CTX h;
    CC_SHA256_Init(&h);
    unsigned char buf[1 << 16], sum[CC_SHA256_DIGEST_LENGTH];
    size_t n;
    while ((n = fread(buf, 1, sizeof buf, f))) CC_SHA256_Update(&h, buf, (CC_LONG)n);
    int rd_err = ferror(f);
    fclose(f);
    if (rd_err) return -1;
    CC_SHA256_Final(sum, &h);
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) sprintf(out + 2 * i, "%02x", sum[i]);
    out[64] = 0;
    return 0;
}

/* Cont57: directory of the running binary (provenance sidecars live beside
 * it in the 4-module artifact layout: <exedir>/fmod/gen/provenance.txt).
 * Returns 0 on failure (caller fails closed stage=provenance-missing). */
static int exe_dir_of(char *out, size_t cap) {
    char path[4096];
    uint32_t size = sizeof path;
    if (_NSGetExecutablePath(path, &size)) return -1;
    char *slash = strrchr(path, '/');
    if (!slash) return -1;
    size_t len = (size_t)(slash - path);
    if (len + 1 > cap) return -1;
    memcpy(out, path, len);
    out[len] = 0;
    return 0;
}

/* Cont58 embedded-manifest verification (lifted mode, BEFORE mapping).
 * The engine embeds a combined SHA256 (lifted_manifest.h, compiled into
 * this binary at link) over canonical "<path>  <sha256>" lines — sorted
 * unique paths — for both guest DLLs and every generated chunk .c/.o in
 * fmod/gen and fmodstudio/gen. Runtime recomputes over PRESENT files and
 * compares to the EMBEDDED constant; the provenance sidecars are parsed
 * only as a human-readable mirror and must ALSO set-match present files
 * exactly (duplicates/omissions/extras fail stage=manifest-set, so a
 * forged sidecar consistent with present files still fails the embedded
 * comparison). Stages: provenance-missing/format, manifest-set,
 * dll-sha256, provenance-chunk, manifest-embedded. Residual TOCTOU
 * (documented in build.swift): verify-then-map is not atomic vs a
 * same-uid writer; a consistent binary+artifact swap is
 * indistinguishable by construction. */
typedef struct { char path[160]; char hash[65]; } ManifestEntry;
static int manifest_entry_cmp(const void *a, const void *b) {
    return strcmp(((const ManifestEntry *)a)->path, ((const ManifestEntry *)b)->path);
}
static int manifest_name_cmp(const void *a, const void *b) {
    return strcmp((const char *)a, (const char *)b);
}

static int lifted_manifest_ok(const char *exedir, const char *game_dir) {
    static const char *mods[2] = {"fmod", "fmodstudio"};
    static const char *dlls[2] = {"fmod.dll", "fmodstudio.dll"};
    static ManifestEntry present[4096], side[4096];  // cont78: cap raised 600->4096 (hashed chunk .o variants accumulate across cache-hit rebuilds; exact-set/hash gates unchanged)
    int npresent = 0, nside = 0;
    char dll_actual[2][65];
    memset(dll_actual, 0, sizeof dll_actual);

    /* Actual DLL SHA256s (for the sidecar-header check + embedded recompute). */
    for (int mi = 0; mi < 2; mi++) {
        char path[4096];
        snprintf(path, sizeof path, "%s/%s", game_dir, dlls[mi]);
        if (sha256_file_hex(path, dll_actual[mi])) dll_actual[mi][0] = 0;
    }

    /* Parse both sidecars (mirror). Duplicate names fail the set gate. */
    for (int mi = 0; mi < 2; mi++) {
        char sidecar[4096], gen[4096], dll_sha[65] = "";
        snprintf(gen, sizeof gen, "%s/%s/gen", exedir, mods[mi]);
        snprintf(sidecar, sizeof sidecar, "%s/provenance.txt", gen);
        FILE *f = fopen(sidecar, "r");
        if (!f) {
            fprintf(stderr, "[noitaforge] RESULT output=none audio=fail-closed reason=provenance-mismatch stage=provenance-missing module=%s file=%s (sidecar unreadable; aborted before mapping/binding, rc=4)\n", mods[mi], sidecar);
            return 0;
        }
        int mod_entries = 0;
        char line[1024];
        while (fgets(line, sizeof line, f)) {
            if (line[0] == '#') {
                const char *v = strstr(line, "dll_sha256=");
                if (v) { snprintf(dll_sha, sizeof dll_sha, "%s", v + 11); dll_sha[strcspn(dll_sha, " \t\r\n")] = 0; }
                continue;
            }
            char *sp = strchr(line, ' ');
            if (!sp) continue;
            *sp = 0;
            char *nm = sp + 1;
            while (*nm == ' ' || *nm == '\t') nm++;
            char rel[160];
            snprintf(rel, sizeof rel, "%s/gen/", mods[mi]);
            size_t rl = strlen(rel);
            snprintf(rel + rl, sizeof rel - rl, "%s", nm);
            rel[strcspn(rel, " \t\r\n")] = 0;
            if (nside >= 4096) { fclose(f); fprintf(stderr, "[noitaforge] RESULT output=none audio=fail-closed reason=provenance-mismatch stage=provenance-format module=%s (sidecar over capacity; rc=4)\n", mods[mi]); return 0; }
            for (int i = 0; i < nside; i++)
                if (!strcmp(side[i].path, rel)) {
                    fclose(f);
                    fprintf(stderr, "[noitaforge] RESULT output=none audio=fail-closed reason=provenance-mismatch stage=manifest-set module=%s file=%s (duplicate sidecar entry; rc=4)\n", mods[mi], rel);
                    return 0;
                }
            snprintf(side[nside].path, sizeof side[0].path, "%s", rel);
            snprintf(side[nside].hash, sizeof side[0].hash, "%s", line);
            nside++; mod_entries++;
        }
        fclose(f);
        if (!dll_sha[0] || !mod_entries) {
            fprintf(stderr, "[noitaforge] RESULT output=none audio=fail-closed reason=provenance-mismatch stage=provenance-format module=%s file=%s (no dll_sha256 header or no chunk entries; rc=4)\n", mods[mi], sidecar);
            return 0;
        }
        if (strcmp(dll_sha, dll_actual[mi])) {
            fprintf(stderr, "[noitaforge] RESULT output=none audio=fail-closed reason=provenance-mismatch stage=dll-sha256 module=%s file=%s actual=%s expected=%s (rc=4)\n",
                    mods[mi], dlls[mi], dll_actual[mi][0] ? dll_actual[mi] : "unreadable", dll_sha);
            return 0;
        }
    }

    /* Enumerate present chunk files (exact set) + their hashes. */
    for (int mi = 0; mi < 2; mi++) {
        char gen[4096];
        snprintf(gen, sizeof gen, "%s/%s/gen", exedir, mods[mi]);
        DIR *d = opendir(gen);
        if (!d) {
            fprintf(stderr, "[noitaforge] RESULT output=none audio=fail-closed reason=provenance-mismatch stage=provenance-missing module=%s file=%s (gen dir unreadable; rc=4)\n", mods[mi], gen);
            return 0;
        }
        char (*names)[128] = NULL;
        int nn = 0, cap = 0;
        struct dirent *de;
        while ((de = readdir(d)) != NULL) {
            const char *nm = de->d_name;
            size_t L = strlen(nm);
            if (strncmp(nm, "chunk", 5) || L <= 2 || (strcmp(nm + L - 2, ".c") && strcmp(nm + L - 2, ".o"))) continue;
            if (nn == cap) { cap = cap ? cap * 2 : 64; names = realloc(names, (size_t)cap * sizeof *names); if (!names) { closedir(d); fprintf(stderr, "[noitaforge] RESULT output=none audio=fail-closed reason=provenance-mismatch stage=provenance-format module=%s (out of memory; rc=4)\n", mods[mi]); return 0; } }
            snprintf(names[nn], sizeof names[0], "%s", nm);
            nn++;
        }
        closedir(d);
        qsort(names, (size_t)nn, sizeof names[0], manifest_name_cmp);
        for (int i = 0; i < nn; i++) {
            if (npresent >= 4096) { free(names); fprintf(stderr, "[noitaforge] RESULT output=none audio=fail-closed reason=provenance-mismatch stage=provenance-format module=%s (too many chunk files; rc=4)\n", mods[mi]); return 0; }
            char path[4096], got[65] = "";
            snprintf(path, sizeof path, "%s/%s", gen, names[i]);
            if (sha256_file_hex(path, got)) got[0] = 0;
            snprintf(present[npresent].path, sizeof present[0].path, "%s/gen/%s", mods[mi], names[i]);
            snprintf(present[npresent].hash, sizeof present[0].hash, "%s", got);
            npresent++;
        }
        free(names);
    }

    /* Exact unique set equality: sidecar names (sorted) == present names (sorted). */
    qsort(present, (size_t)npresent, sizeof present[0], manifest_entry_cmp);
    qsort(side, (size_t)nside, sizeof side[0], manifest_entry_cmp);
    if (npresent != nside) {
        fprintf(stderr, "[noitaforge] RESULT output=none audio=fail-closed reason=provenance-mismatch stage=manifest-set listed=%d present=%d (exact set equality required; rc=4)\n", nside, npresent);
        return 0;
    }
    for (int i = 0; i < npresent; i++)
        if (strcmp(present[i].path, side[i].path)) {
            fprintf(stderr, "[noitaforge] RESULT output=none audio=fail-closed reason=provenance-mismatch stage=manifest-set file=%s sidecar=%s (exact set equality required; rc=4)\n", present[i].path, side[i].path);
            return 0;
        }

    /* Sidecar hashes must match present files (diagnosis; embedded below is authoritative). */
    for (int i = 0; i < npresent; i++)
        if (strcmp(present[i].hash, side[i].hash)) {
            fprintf(stderr, "[noitaforge] RESULT output=none audio=fail-closed reason=provenance-mismatch stage=provenance-chunk file=%s actual=%s expected=%s (rc=4)\n",
                    present[i].path, present[i].hash[0] ? present[i].hash : "unreadable", side[i].hash);
            return 0;
        }

    /* Embedded binding: canonical "<path>  <sha256>\n" lines, sorted unique
     * paths incl. both DLLs, vs the compile-time embedded constant. */
    if (!dll_actual[0][0] || !dll_actual[1][0]) {
        fprintf(stderr, "[noitaforge] RESULT output=none audio=fail-closed reason=provenance-mismatch stage=manifest-embedded file=dll (guest DLL unreadable; rc=4)\n");
        return 0;
    }
    {
        static ManifestEntry all[4098];  // cont78: was [602] (600 cap + 2 DLLs); overflowed BSS at 770 files, corrupting heap statics
        int nall = 0;
        snprintf(all[nall].path, sizeof all[0].path, "%s", dlls[0]); snprintf(all[nall].hash, sizeof all[0].hash, "%s", dll_actual[0]); nall++;
        snprintf(all[nall].path, sizeof all[0].path, "%s", dlls[1]); snprintf(all[nall].hash, sizeof all[0].hash, "%s", dll_actual[1]); nall++;
        for (int i = 0; i < npresent; i++) { all[nall] = present[i]; nall++; }
        qsort(all, (size_t)nall, sizeof all[0], manifest_entry_cmp);
        CC_SHA256_CTX h;
        CC_SHA256_Init(&h);
        for (int i = 0; i < nall; i++) {
            char ln[256];
            int L = snprintf(ln, sizeof ln, "%s  %s\n", all[i].path, all[i].hash);
            CC_SHA256_Update(&h, ln, (CC_LONG)L);
        }
        unsigned char sum[CC_SHA256_DIGEST_LENGTH];
        CC_SHA256_Final(sum, &h);
        char got[65];
        for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) sprintf(got + 2 * i, "%02x", sum[i]);
        got[64] = 0;
        if (strcmp(got, NF_LIFTED_MANIFEST_SHA256)) {
            fprintf(stderr, "[noitaforge] RESULT output=none audio=fail-closed reason=provenance-mismatch stage=manifest-embedded actual=%s expected=%s stamp=%s (embedded binding mismatch; rc=4)\n",
                    got, NF_LIFTED_MANIFEST_SHA256, NF_LIFTED_MANIFEST_STAMP);
            return 0;
        }
        fprintf(stderr, "[noitaforge] lifted manifest ok files=%d manifest=%s stamp=%s (embedded binding verified)\n", nall, got, NF_LIFTED_MANIFEST_STAMP);
    }
    return 1;
}

/* Cont56/57 DLL identity + provenance gate (lifted mode only, BEFORE
 * mapping/binding): (a) pinned MD5s of the exact guest FMOD builds,
 * (b) build-time provenance sidecars binding generated chunk code to
 * those DLLs. Any mismatch fails closed rc=4 naming the stage and the
 * actual hash. (The binary capability marker stays a UI hint in the
 * launch resolvers; identity here is authoritative.) */
static int lifted_dll_identity_ok(const char *dir) {
    static const struct { const char *file, *md5, *mod; } want[] = {
        {"fmod.dll", "1008e387f52b506a59d4fd3eec375323", "fmod"},
        {"fmodstudio.dll", "e1f7bf986c30bfc542b1f33664323191", "fmodstudio"},
    };
    for (size_t i = 0; i < sizeof want / sizeof *want; i++) {
        char path[4096], got[33] = "";
        snprintf(path, sizeof path, "%s/%s", dir, want[i].file);
        if (md5_file_hex(path, got) || strcmp(got, want[i].md5)) {
            fprintf(stderr, "[noitaforge] RESULT output=none audio=fail-closed reason=dll-identity-mismatch stage=dll-md5 file=%s md5=%s expected=%s (lifted mode only; aborted before mapping/binding, rc=4)\n",
                    want[i].file, got[0] ? got : "unreadable", want[i].md5);
            return 0;
        }
        fprintf(stderr, "[noitaforge] lifted DLL identity ok %s md5=%s\n", want[i].file, got);
    }
    char exedir[4096];
    if (exe_dir_of(exedir, sizeof exedir)) {
        fprintf(stderr, "[noitaforge] RESULT output=none audio=fail-closed reason=provenance-mismatch stage=provenance-missing module=- file=exe-dir (cannot locate artifact sidecars; rc=4)\n");
        return 0;
    }
    if (!lifted_manifest_ok(exedir, dir)) return 0;  // cont58: embedded-manifest binding (sidecar = mirror only)
    return 1;
}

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

/* Cont55: msvcp120 always (default-off identical to integration HEAD);
 * fmod/fmodstudio guest modules map/bind/DllMain ONLY in lifted mode
 * (selected BEFORE mapping/binding below — late selection in fmod.c
 * would be too late: registered guest DLLs bypass the HLE bridge). */
static const struct { const char *file; uint32_t base, entry; } DLLS[] = {
    {"msvcp120.dll", 0x18000000, 0x1803b707},
    {"fmod.dll", 0x18300000, 0x183f55de},
    {"fmodstudio.dll", 0x18500000, 0x185d4e4d},
};
enum { NDLLS_ALL = sizeof DLLS / sizeof *DLLS, DLL_PROCESS_ATTACH = 1 };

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
    /* Cont56 single resolved-mode derivation, BEFORE any mapping/binding:
     * lifted iff AUDIO_MODE or AUDIO (direct) selects lifted-fmod. Both
     * set and disagreeing on lifted-ness is a fail-closed conflict
     * (rc=4, pre-mapping). The result is published in
     * nf_audio_lifted_resolved — the ONLY selection input main.c and
     * fmod.c status both consume from here on. */
    {
        const char *am = getenv("NOITAFORGE_AUDIO");
        const char *amode = getenv("NOITAFORGE_AUDIO_MODE");
        int audio_set = am && *am, mode_set = amode && *amode;
        int audio_lifted = audio_set && !strcmp(am, "lifted-fmod");
        int mode_lifted = mode_set && !strcmp(amode, "lifted-fmod");
        if (audio_set && mode_set && audio_lifted != mode_lifted) {
            fprintf(stderr, "[noitaforge] RESULT output=none audio=fail-closed reason=selection-conflict NOITAFORGE_AUDIO=%s NOITAFORGE_AUDIO_MODE=%s (conflicting lifted selection; aborted before mapping/binding, rc=4)\n",
                    am, amode);
            return 4;
        }
        nf_audio_lifted_resolved = (audio_lifted || mode_lifted) ? 1 : 0;
        { const char *soft = getenv("NOITAFORGE_AUDIO_SOFT");  // cont81: soft = default/saved selection conveyed by sh/launcher
          int soft_set = soft && *soft;
          if (!audio_set && !mode_set && !soft_set) {
              /* Cont85 raw-binary default: NO selection env at all is a SOFT
               * lifted candidate — the capability preflight below decides
               * lifted vs audible native fallback (cont81/82 machinery).
               * Explicit AUDIO=native/fmod and SOFT=native stay native. */
              nf_audio_lifted_resolved = 1;
              nf_audio_lifted_soft = 1;
          } else {
              nf_audio_lifted_soft = (nf_audio_lifted_resolved && soft && !strcmp(soft, "lifted-fmod")) ? 1 : 0;
          } }
        if (nf_audio_lifted_resolved)
            fprintf(stderr, "[noitaforge] lifted-fmod resolved pre-mapping (AUDIO=%s AUDIO_MODE=%s soft=%d; single derivation consumed by main+fmod.c status)\n",
                    audio_set ? am : "-", mode_set ? amode : "-", nf_audio_lifted_soft);
    }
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
    /* Cont81 graphics default flip: unset NOITAFORGE_GL resolves METAL
     * (explicit gl|metal env/saved choices preserved exactly above;
     * resolvers convey saved/default via GL+GL_SOURCE). Metal init
     * failure still falls back to host GL honestly (gfx_fallback). */
    int want_metal = !glmode || !*glmode || !strcmp(glmode, "metal");
    if (want_metal) {
        gl_backend_metal = 1;
        if (!gl_metal_init()) {
            fprintf(stderr, "[noitaforge] NOITAFORGE_GL=metal failed; falling back to host GL\n");
            gl_backend_metal = 0;
            gfx_fallback = 1;
        }
        fprintf(stderr, "[noitaforge] GL backend: metal=%d (asked '%s')\n", gl_backend_metal,
                glmode && *glmode ? glmode : "default-metal");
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

    /* Cont55/56: lifted gate from the single pre-mapping derivation at
     * main() entry (conflicts already died there). Pinned guest-DLL
     * identity verified here, still BEFORE any rt_map_pe call. */
    int lifted_active = nf_audio_lifted_resolved;
    int ndlls = lifted_active ? NDLLS_ALL : 1;  // default-off: msvcp120 only, exactly as HEAD
    if (lifted_active && !lifted_dll_identity_ok(dir)) {
        if (!nf_audio_lifted_soft) return 4;  // hard env selection: fail closed as today
        /* Cont81 SOFT path: artifact missing/stale/incompatible -> audible
         * native-HLE fallback in THIS fresh process, decided pre-mapping
         * (never switch inside an initialized guest). The identity check
         * above already printed its fail-closed RESULT diagnostics. */
        /* Cont82/84 audible fallback: derive native device-out BEFORE any
         * backend selection runs (fmod_native out_ensure reads the env at
         * first use), and mark the status source honestly end-to-end.
         * Cont84: report the ACTUAL effective value after derivation —
         * an explicit user 0/empty is preserved and logged as
         * intentional-silent (NOT derived=1); setenv failure is checked. */
        {
            const char *nao_pre = getenv("NOITAFORGE_NATIVE_AUDIO_OUT");
            int nao_rc = setenv("NOITAFORGE_NATIVE_AUDIO_OUT", "1", 0);  // respect an explicit user value if present
            const char *nao_eff = getenv("NOITAFORGE_NATIVE_AUDIO_OUT");
            int nao_rc2 = setenv("NOITAFORGE_AUDIO_SOFT", "lifted-fallback", 1);
            const char *nao_word = nao_rc == 0 && nao_eff && !strcmp(nao_eff, "1") && !nao_pre ? "derived=1"
                                   : nao_pre && (!strcmp(nao_pre, "0") || !*nao_pre) ? "explicit-silent"
                                   : nao_rc != 0 ? "setenv-failed" : "explicit-preserved";
            fprintf(stderr, "[noitaforge] RESULT output=native audio=fallback reason=lifted-artifact-unavailable source=native-fallback soft=1 native_audio_out=%s effective='%s' setenv_rc=%d soft_setenv_rc=%d (soft production path: native-HLE fallback in same process, pre-mapping; no guest entry yet)\n",
                    nao_word, nao_eff ? nao_eff : "(unset)", nao_rc, nao_rc2);
        }
        lifted_active = 0;
        nf_audio_lifted_resolved = 0;
        ndlls = 1;
    }

    sched_init();
    rt_init();
    uint32_t entry = rt_map_pe(path, EXE_BASE);
    if (entry != EXE_ENTRY) {  // the recompiled code is for one specific build of the game
        fprintf(stderr, "%s: entry point %#x, expected %#x (a different noita.exe build?)\n", path, entry, EXE_ENTRY);
        return 2;
    }
    for (int i = 0; i < ndlls; i++) {
        char dll[4096];
        snprintf(dll, sizeof dll, "%s/%s", dir, DLLS[i].file);
        if (rt_map_pe(dll, DLLS[i].base) != DLLS[i].entry) {
            fprintf(stderr, "%s: unexpected entry point (a different build?)\n", dll);
            return 2;
        }
        rt_register_module(DLLS[i].file, DLLS[i].base);
        if (lifted_active && i >= 1) rt_register_module_tls(DLLS[i].base);  // cont65: lifted-only module TLS (before rt_thread_init copies templates)
    }
    rt_process_init(EXE_BASE);
    CPU c = {.fpu_cw = 0x27f};  // Windows default: 53-bit precision, round-to-nearest, all masked
    rt_thread_init(&c);
    if (lifted_active) {
        lift_game_audio_enable();  // importer-aware wrap decided BEFORE binding below
        /* Gated AUHAL preparation (opened here, before bind/DllMain/guest
         * entry; STARTED only after guest Initialize). Fail-closed abort
         * with RESULT verdict, NO fallback. Null path when
         * NOITAFORGE_LIFT_OUTPUT unset. */
        if (lift_game_auhal_prepare() < 0) return 4;
    }
    int slots = rt_bind_imports(EXE_BASE);
    for (int i = 0; i < ndlls; i++) slots += rt_bind_imports(DLLS[i].base);
    joblog_init(EXE_BASE);
    crt_init(argc, argv);
    if (chdir(dir)) { perror(dir); return 2; }  // the game finds data/ etc. relative to its own directory
    if (rt_trace) fprintf(stderr, "[noitaforge] mapped %s, bound %d import slots, entry %#x\n", path, slots, entry);
    gsimrt_init();  // GPU sim switch: after chdir (data/materials.xml), before the guest entry
    devkit_server_start();  // devkit A4: the console thread; no-op unless NOITAFORGE_DEV=1

    for (int i = 0; i < ndlls; i++) {  // DllMain(hinstDLL, DLL_PROCESS_ATTACH, lpReserved)
        if (lifted_active && i >= 1) rt_tls_module_attach(DLLS[i].base);  // cont65: TLS callbacks PROCESS_ATTACH before this module's DllMain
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
    gsimrt_finish();  // final artifact + summary (no-op unless NOITAFORGE_SIM=gpu)
    if (lift_game_auhal_finish() < 0) return 4;  // cont55: lifted verdict/teardown fail-closed (no-op when not lifted)
    return (int)c.eax;
}
