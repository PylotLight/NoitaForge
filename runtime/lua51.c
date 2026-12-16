#include <errno.h>
#include <mach-o/dyld.h>
#include <os/lock.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "lauxlib.h"
#include "lua.h"
#include "lualib.h"

#include "heap.h"
#include "hle.h"
#include "host.h"
#include "proc.h"

#include "devkit.h"
#include "rt.h"  // nf_engines status model (Pass 56 B3)  // mod/dev kit slice 1a (docs/MOD-KIT.md): registry, ring, dev preload; all no-ops unless NOITAFORGE_DEV=1

static uint32_t gp(const void *p) {
    if (!p) return 0;
    uint64_t d = (uint64_t)((const uint8_t *)p - MEM);
    if (d >> 32) {
        fprintf(stderr, "lua51: host pointer %p handed to the guest is outside guest memory\n", p);
        abort();
    }
    return (uint32_t)d;
}

static uint32_t guest_const(const char *s) {
    if (!s) return 0;
    if ((uint64_t)((const uint8_t *)s - MEM) >> 32 == 0) return (uint32_t)((const uint8_t *)s - MEM);
    static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
    static struct { const char *host; uint32_t guest; } tab[64];
    static int n;
    os_unfair_lock_lock(&lock);
    uint32_t g = 0;
    for (int i = 0; i < n && !g; i++)
        if (!strcmp(tab[i].host, s)) g = tab[i].guest;
    if (!g) {
        g = guest_strdup(s);
        if (n < 64) tab[n++] = (typeof(tab[0])){strdup(s), g};  // beyond 64 distinct strings: copies leak
    }
    os_unfair_lock_unlock(&lock);
    return g;
}

static void *guest_alloc(void *ud, void *ptr, size_t osize, size_t nsize) {
    (void)ud, (void)osize;
    if (!nsize) {
        heap_free(gp(ptr));
        return NULL;
    }
    if (nsize >= HEAP_HI - HEAP_LO) return NULL;
    uint32_t p = heap_realloc(gp(ptr), (uint32_t)nsize);
    return p ? P(p) : NULL;
}

static int panic(lua_State *L) {
    const char *msg = lua_tostring(L, -1);
    fprintf(stderr, "lua51: unprotected error in call to Lua API (%s)\n", msg ? msg : "?");
    exit(9);
}

#define LS(n) ((lua_State *)P(ARG(n)))
static inline int ix(int i) { return i < LUA_GLOBALSINDEX ? i - 1 : i; }
#define IX(n) ix((int)ARG(n))
#define INT(n) ((int)ARG(n))

typedef struct {
    CPU *c;
    uint32_t ebx, esi, edi, ebp, esp, seh;
    int st_top;
    uint16_t fpu_cw;
} Saved;
static Saved save(CPU *c) {
    return (Saved){c, c->ebx, c->esi, c->edi, c->ebp, c->esp, rd32(c->fs_base + TEB_EXCEPTION_LIST), c->st_top, c->fpu_cw};
}
static void restore(Saved *s) {
    CPU *c = s->c;
    c->ebx = s->ebx, c->esi = s->esi, c->edi = s->edi, c->ebp = s->ebp, c->esp = s->esp;
    wr32(c->fs_base + TEB_EXCEPTION_LIST, s->seh);
    c->st_top = s->st_top, c->fpu_cw = s->fpu_cw;
}

static int trampoline(lua_State *L) {
    uint32_t fn = (uint32_t)(uintptr_t)lua_touserdata(L, lua_upvalueindex(1));
    CPU *c = rt_thread_cpu;
    if (!c) { fprintf(stderr, "lua51: guest C function %#x called on a thread without a guest CPU\n", fn); abort(); }
    Saved s __attribute__((cleanup(restore))) = save(c);
    uint32_t arg = gp(L);
    return (int)call_guest(c, fn, 1, &arg);
}

enum { SB_IO, SB_OS, SB_PACKAGE, SB_DEBUG, SB_FFI, NSB };
static const struct { const char *lib, *open; } SANDBOX[NSB] = {
    {"io", "luaopen_io"}, {"os", "luaopen_os"}, {"package", "luaopen_package"}, {"debug", "luaopen_debug"}, {"ffi", "luaopen_ffi"},
};
static uint32_t SANDBOX_THUNK[NSB], OPENLIBS_THUNK;
static int sandbox_patched(uint32_t thunk) { return rd16(thunk) == 0x05c7 && rd64(thunk + 2) == 0; }  // mov [0], 0

static __attribute__((noreturn)) void sandbox_abort(const char *what) {
    fprintf(stderr, "lua51: %s called while the mod sandbox has patched it out (the original crashes here)\n", what);
    exit(10);
}

static int sandbox_guard(lua_State *L) {
    int lib = (int)(intptr_t)lua_touserdata(L, lua_upvalueindex(2));
    if (sandbox_patched(SANDBOX_THUNK[lib])) {
        char what[128];
        snprintf(what, sizeof what, "LuaJIT %s library function %s", SANDBOX[lib].lib, lua_tostring(L, lua_upvalueindex(3)));
        sandbox_abort(what);
    }
    lua_pushvalue(L, lua_upvalueindex(1));
    lua_insert(L, 1);
    lua_call(L, lua_gettop(L) - 1, LUA_MULTRET);
    return lua_gettop(L);
}

static void sandbox_wrap(lua_State *L, int t, int lib) {
    if (t < 0) t = lua_gettop(L) + t + 1;
    if (!lua_istable(L, t)) return;
    lua_pushnil(L);
    while (lua_next(L, t)) {  // key, value
        if (lua_iscfunction(L, -1) && lua_type(L, -2) == LUA_TSTRING && lua_tocfunction(L, -1) != sandbox_guard) {
            lua_pushlightuserdata(L, (void *)(intptr_t)lib);
            lua_pushvalue(L, -3);
            lua_pushcclosure(L, sandbox_guard, 3);  // key, guard(value, lib, key)
            lua_pushvalue(L, -2);
            lua_insert(L, -2);
            lua_rawset(L, t);
        } else {
            lua_pop(L, 1);
        }
    }
}

static void sandbox_wrap_extras(lua_State *L, int lib) {
    if (lib == SB_IO) {
        lua_getfield(L, LUA_REGISTRYINDEX, LUA_FILEHANDLE);
        sandbox_wrap(L, -1, lib);
        lua_pop(L, 1);
    } else if (lib == SB_PACKAGE) {
        lua_createtable(L, 0, 2);
        for (int i = 0; i < 2; i++) {
            const char *name = i ? "module" : "require";
            lua_getfield(L, LUA_GLOBALSINDEX, name);
            lua_setfield(L, -2, name);
        }
        sandbox_wrap(L, -1, lib);
        for (int i = 0; i < 2; i++) {
            const char *name = i ? "module" : "require";
            lua_getfield(L, -1, name);
            lua_setfield(L, LUA_GLOBALSINDEX, name);
        }
        lua_pop(L, 1);
    }
}

static int open_lib(lua_State *L, int lib, lua_CFunction open) {
    if (sandbox_patched(SANDBOX_THUNK[lib])) sandbox_abort(SANDBOX[lib].open);
    int n = open(L);
    if (n >= 1) sandbox_wrap(L, -1, lib);
    sandbox_wrap_extras(L, lib);
    return n;
}
static os_unfair_lock TELEMETRY_LOCK = OS_UNFAIR_LOCK_INIT;
static char TELEMETRY[256];
static int telemetry(lua_State *L) {
    const char *s = luaL_checkstring(L, 1);
    os_unfair_lock_lock(&TELEMETRY_LOCK);
    snprintf(TELEMETRY, sizeof TELEMETRY, "%s", s);
    os_unfair_lock_unlock(&TELEMETRY_LOCK);
    devkit_telemetry_push(s);  // the ring beside the single buffer (devkit A2); no-op unless NOITAFORGE_DEV=1
    return 0;
}
void lua_telemetry(char *out, size_t n) {
    os_unfair_lock_lock(&TELEMETRY_LOCK);
    snprintf(out, n, "%s", TELEMETRY);
    os_unfair_lock_unlock(&TELEMETRY_LOCK);
}
static _Atomic int EXIT_REQUESTED;
void noitaforge_raise_exit(void) { EXIT_REQUESTED = 1; }
int noitaforge_take_exit(void) {
    int was = EXIT_REQUESTED;
    if (was) EXIT_REQUESTED = 0;
    return was;
}
static int host_exit(lua_State *L) {
    int code = 0;
    if (lua_gettop(L) > 0 && lua_isnumber(L, 1)) code = (int)lua_tointeger(L, 1);
    noitaforge_raise_exit();
    return lua_pushinteger(L, code), 0;
}

/* Pass 52 (Pass 56 B3): engine status snapshot + single-writer
 * requests for the Mod Settings fallback surface. Reads come from
 * the shared status model (runtime/engine_settings.c - the same
 * source as the window title); saved values parse the settings
 * file with NFSettings last-valid-wins semantics; writes exec the
 * fixed engines_write helper only (no Lua file IO). */
static void nf_exe_dir(char *out, size_t n) {
    uint32_t sz = (uint32_t)n;
    out[0] = 0;
    if (_NSGetExecutablePath(out, &sz) == 0) {
        char *slash = strrchr(out, '/');
        if (slash) *slash = 0;
    }
}
static int nf_try_path(const char *path, char *out, size_t outn) {
    if (access(path, X_OK) == 0) { snprintf(out, outn, "%s", path); return 1; }
    return 0;
}
static int nf_find_helper(const char *envname, const char *name, char *out, size_t outn) {
    /* Absolute-only overrides (PR re-review MINOR 1): a relative helper
     * or pipeline path would resolve against the game-dir cwd. */
    const char *e = getenv(envname);
    if (e && e[0] == '/' && nf_try_path(e, out, outn)) return 1;
    const char *pipe = getenv("NOITAFORGE_PIPELINE");
    char path[4200];
    if (pipe && pipe[0] == '/') {
        snprintf(path, sizeof path, "%s/build/native/%s", pipe, name);
        if (nf_try_path(path, out, outn)) return 1;
    }
    char exe[4096];
    nf_exe_dir(exe, sizeof exe);
    /* beside the game binary (local bundle MacOS/), raw build/native/ beside
     * build/noitaforge, and the bundled pipeline layout */
    const char *rel[] = {"%s/%s", "%s/native/%s", "%s/../Resources/pipeline/build/native/%s", "%s/../Resources/%s"};
    for (size_t i = 0; i < sizeof rel / sizeof *rel; i++) {
        snprintf(path, sizeof path, rel[i], exe, name);
        if (nf_try_path(path, out, outn)) return 1;
    }
    /* No process-relative fallback (PR review H4): main.c chdirs to the
     * game dir, so a cwd-relative path would resolve inside the game
     * install. Trusted absolute locations only: explicit env override,
     * pipeline env, and exe-relative bundle/raw layouts above. */
    (void)path;
    return 0;
}
/* Bounded helper exec (PR review H4): deadline 5s (the wizard probe's
 * timeout), poll-driven drain, SIGKILL on expiry. Returns the child
 * exit status on clean exit, -1 on spawn/wait failure, -2 on timeout.
 * A waitpid failure is never treated as success. */
#define NF_HELPER_TIMEOUT_MS 5000
static long nf_now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec * 1000L + ts.tv_nsec / 1000000L;
}
static int nf_run_helper(const char *path, const char *a1, const char *a2, char *out, size_t outn) {
    int fds[2];
    if (out && outn) out[0] = 0;
    if (pipe(fds) != 0) return -1;
    pid_t pid = fork();
    if (pid == 0) {
        dup2(fds[1], STDOUT_FILENO);
        dup2(fds[1], STDERR_FILENO);
        close(fds[0]); close(fds[1]);
        execl(path, path, a1, a2, (char *)NULL);
        _exit(127);
    }
    close(fds[1]);
    if (pid < 0) { close(fds[0]); return -1; }
    size_t got = 0;
    int timed_out = 0;
    long deadline = nf_now_ms() + NF_HELPER_TIMEOUT_MS;
    for (;;) {
        long remain = deadline - nf_now_ms();
        if (remain <= 0) { timed_out = 1; break; }
        struct pollfd pfd = {.fd = fds[0], .events = POLLIN};
        int pr = poll(&pfd, 1, (int)remain);
        if (pr < 0 && errno == EINTR) continue;
        if (pr < 0) break;
        if (pr == 0) { timed_out = 1; break; }
        if (pfd.revents & (POLLIN | POLLHUP | POLLERR)) {
            char buf[256];
            ssize_t r = read(fds[0], buf, sizeof buf);
            if (r > 0) {
                if (out && got < outn - 1) {
                    size_t take = (size_t)r < outn - 1 - got ? (size_t)r : outn - 1 - got;
                    memcpy(out + got, buf, take);
                    got += take;
                    out[got] = 0;
                }
                continue;
            }
            if (r == 0) break;             // EOF: child closed its end
            if (errno != EINTR) break;
        }
    }
    close(fds[0]);
    /* Keep the deadline running through child EXIT (PR re-review
     * MINOR 1): a child that closes stdout then stalls must not escape
     * via the EOF path into an unbounded waitpid. */
    int st = 0;
    pid_t w = 0;
    while (nf_now_ms() < deadline) {
        w = waitpid(pid, &st, WNOHANG);
        if (w == pid) break;
        if (w < 0 && errno == EINTR) continue;
        if (w < 0) return -1;              // never report success on a failed wait
        struct timespec ts = {.tv_nsec = 1000000};  // 1ms
        nanosleep(&ts, NULL);
    }
    if (w != pid) {
        timed_out = 1;
        kill(pid, SIGKILL);
        do { w = waitpid(pid, &st, 0); } while (w < 0 && errno == EINTR);
        if (w < 0) return -1;
        return -2;
    }
    if (timed_out) return -2;
    return WIFEXITED(st) ? WEXITSTATUS(st) : -1;
}
static void nf_read_saved(char *audio, char *gl) {
    audio[0] = 0; gl[0] = 0;
    const char *home = getenv("HOME");
    if (!home || !*home) return;
    char path[4200];
    snprintf(path, sizeof path, "%s/Library/Application Support/noitaforge/settings", home);
    FILE *f = fopen(path, "r");
    if (!f) return;
    char *line = NULL;
    size_t cap = 0;
    ssize_t n;
    while ((n = getline(&line, &cap, f)) >= 0) {
        while (n > 0 && (line[n - 1] == '\n' || line[n - 1] == '\r')) line[--n] = 0;
        char *p = line;
        while (*p == ' ' || *p == '\t') p++;
        if (!*p || *p == '#') continue;
        char *eq = strchr(p, '=');
        if (!eq) continue;
        char *ke = eq;
        while (ke > p && (ke[-1] == ' ' || ke[-1] == '\t')) ke--;
        size_t klen = (size_t)(ke - p);
        char *v = eq + 1;
        while (*v == ' ' || *v == '\t') v++;
        char *ve = v + strlen(v);
        while (ve > v && (ve[-1] == ' ' || ve[-1] == '\t')) *--ve = 0;
        if (klen == strlen("NOITAFORGE_AUDIO") && !strncmp(p, "NOITAFORGE_AUDIO", klen)) {
            if (!strcmp(v, "native") || !strcmp(v, "fmod")) snprintf(audio, 16, "%s", v);
        } else if (klen == strlen("NOITAFORGE_GL") && !strncmp(p, "NOITAFORGE_GL", klen)) {
            if (!strcmp(v, "gl") || !strcmp(v, "metal")) snprintf(gl, 16, "%s", v);
        }
    }
    free(line);
    fclose(f);
}
static int nf_probe_cached = -1;
static char nf_probe_reason[128];
static int nf_fmod_available(const char **reason_out) {
    if (nf_probe_cached >= 0) { if (reason_out) *reason_out = nf_probe_reason; return nf_probe_cached; }
    char helper[4200];
    int have_helper = nf_find_helper("NOITAFORGE_FMODPROBE", "fmodprobe", helper, sizeof helper);
    char exe[4096];
    nf_exe_dir(exe, sizeof exe);
    const char *pin = getenv("NOITAFORGE_FMOD");
    char dirs[4][4200];
    int ndirs = 0;
    if (pin && *pin) {
        snprintf(dirs[ndirs++], sizeof dirs[0], "%s", pin);
    } else {
        snprintf(dirs[ndirs++], sizeof dirs[0], "%s/fmod_api/lib", exe);
        snprintf(dirs[ndirs++], sizeof dirs[0], "%s/../Resources/pipeline/build/fmod_api/lib", exe);
        const char *pipe = getenv("NOITAFORGE_PIPELINE");
        if (pipe && *pipe && ndirs < 4)
            snprintf(dirs[ndirs++], sizeof dirs[0], "%s/build/fmod_api/lib", pipe);
    }
    int avail = 0;
    snprintf(nf_probe_reason, sizeof nf_probe_reason, "no candidate dirs");
    for (int i = 0; i < ndirs && !avail; i++) {
        char f1[4300], f2[4300];
        snprintf(f1, sizeof f1, "%s/libfmod.dylib", dirs[i]);
        snprintf(f2, sizeof f2, "%s/libfmodstudio.dylib", dirs[i]);
        if (access(f1, R_OK) != 0) { snprintf(nf_probe_reason, sizeof nf_probe_reason, "missing libfmod.dylib"); continue; }
        if (access(f2, R_OK) != 0) { snprintf(nf_probe_reason, sizeof nf_probe_reason, "missing libfmodstudio.dylib"); continue; }
        if (!have_helper) { snprintf(nf_probe_reason, sizeof nf_probe_reason, "probe helper unavailable"); continue; }
        char out[256];
        int rc = nf_run_helper(helper, dirs[i], NULL, out, sizeof out);
        if (rc == 0) { avail = 1; snprintf(nf_probe_reason, sizeof nf_probe_reason, "ok %s", out); }
        else if (rc == -2) snprintf(nf_probe_reason, sizeof nf_probe_reason, "probe timeout");
        else snprintf(nf_probe_reason, sizeof nf_probe_reason, "probe failed rc=%d", rc);
    }
    nf_probe_cached = avail;
    if (reason_out) *reason_out = nf_probe_reason;
    return avail;
}
/* Pure source word (PR review MEDIUM 2): the fallback REASON travels in
 * its own snapshot field; collapsing source to "fallback" would unlock
 * an env-forced row whose forced backend failed to initialise. */
static const char *nf_src_name(int ready, int src) {
    if (!ready) return "pending";
    return src == 1 ? "env" : src == 2 ? "saved" : "default";
}

/* Trusted settings context (PR review H4 + re-review BLOCKER 1): the
 * host globals are installed in every Lua state, so neither state
 * identity nor a substring chunk label can authorize writes. The host
 * owns a lifetime-scoped authorization instead:
 *  - Registration (from the end of our settings.lua) is accepted only
 *    when the caller chunk's REAL canonical path equals the deployed
 *    mod's settings.lua (realpath on both sides; a copy under another
 *    mod dir or a renamed label canonicalizes elsewhere).
 *  - On acceptance the host captures the identity of the global
 *    ModSettingsGui function defined by that chunk (registry ref).
 *  - A write/refresh is authorized only for the dynamic extent of
 *    that exact callback: the live call stack must contain the
 *    captured function object. Unrelated callers in the same state,
 *    and foreign ModSettingsGui functions, are rejected and logged.
 *  - lua_close revokes before teardown (see the lua_close hook), so a
 *    recreated state at a reused address starts unauthorized.
 *  - Registration authority is host-owned (final re-check): only a
 *    chunk the host itself loaded via luaL_loadbuffer(x) from the
 *    deployed canonical path with byte-identical content is anchored
 *    (nf_maybe_anchor in the load wrappers, recording chunk identity).
 *    A loadstring forgery with a matching label, an evil copy, or a
 *    dofile re-execution in another state all produce a different
 *    chunk function and cannot register, whatever ModSettingsGui they
 *    define. Read-only snapshots stay available to all states. */
static lua_State *nf_trusted_state;
static int nf_gui_ref;  // LUA_REGISTRYINDEX ref to ModSettingsGui in nf_trusted_state; 0 = none

static int nf_canon(const char *path, char *out, size_t n) {
    if (!path || !*path) return 0;
    if (path[0] == '@') path++;  // Lua file-chunk convention: "@path" names a file
    char joined[4200];
    const char *full = path;
    char cwd[4096];
    if (path[0] != '/') {
        if (!getcwd(cwd, sizeof cwd)) return 0;
        if (snprintf(joined, sizeof joined, "%s/%s", cwd, path) >= (int)sizeof joined) return 0;
        full = joined;
    }
    char *rp = realpath(full, NULL);
    if (!rp) return 0;
    snprintf(out, n, "%s", rp);
    free(rp);
    return 1;
}
static void nf_frame_source(lua_State *L, int level, char *out, size_t n) {
    out[0] = 0;
    lua_Debug ar;
    if (lua_getstack(L, level, &ar) && lua_getinfo(L, "S", &ar) && ar.source)
        snprintf(out, n, "%s", ar.source);
}
static int nf_deployed_settings_canon(char *out, size_t n) {
    const char *dir = getenv("NOITAFORGE_GAME_DIR");
    char joined[4200];
    const char *base = dir;
    char cwd[4096];
    if (!base || !*base) {
        if (!getcwd(cwd, sizeof cwd)) return 0;
        base = cwd;
    }
    if (snprintf(joined, sizeof joined, "%s/mods/noitaforge_engines/settings.lua", base) >= (int)sizeof joined) return 0;
    return nf_canon(joined, out, n);
}
static int nf_caller_is_deployed_settings(lua_State *L, int level) {
    char deployed[4200], caller[4200], raw[4200];
    if (!nf_deployed_settings_canon(deployed, sizeof deployed)) return 0;
    nf_frame_source(L, level, raw, sizeof raw);
    if (!nf_canon(raw, caller, sizeof caller)) return 0;
    return !strcmp(caller, deployed);
}

/* Host-owned load anchor (PR final re-check BLOCKER 1): trust can only
 * originate from a chunk the HOST itself loaded from the deployed
 * settings.lua path with byte-identical content. The loadbuffer
 * wrappers (the game's settings loader path) record that chunk's
 * function identity; a loadstring forgery with a matching label never
 * passes through them, and a dofile of the real file from another
 * state produces a different chunk function. Registration below
 * requires the caller frame to BE the anchored chunk function. */
static lua_State *nf_anchor_state;
static int nf_anchor_ref;
static int nf_file_bytes_equal(const char *path, const void *buff, size_t size) {
    FILE *f = fopen(path, "rb");
    if (!f) return 0;
    if (fseek(f, 0, SEEK_END) != 0) { fclose(f); return 0; }
    long len = ftell(f);
    if (len < 0 || (size_t)len != size) { fclose(f); return 0; }
    if (fseek(f, 0, SEEK_SET) != 0) { fclose(f); return 0; }
    unsigned char stackbuf[8192];
    unsigned char *buf = size <= sizeof stackbuf ? stackbuf : malloc(size);
    if (!buf) { fclose(f); return 0; }
    size_t got = fread(buf, 1, size, f);
    fclose(f);
    int eq = got == size && !memcmp(buf, buff, size);
    if (buf != stackbuf) free(buf);
    return eq;
}
static void nf_maybe_anchor(lua_State *L, const char *name, const void *buff, size_t size) {
    char deployed[4200], cn[4200];
    if (!nf_deployed_settings_canon(deployed, sizeof deployed)) return;
    if (!nf_canon(name, cn, sizeof cn) || strcmp(cn, deployed)) return;
    if (!nf_file_bytes_equal(deployed, buff, size)) {
        fprintf(stderr, "[engines] deployed settings load content mismatch; not anchored\n");
        return;
    }
    if (nf_anchor_state && nf_anchor_ref)
        luaL_unref(nf_anchor_state, LUA_REGISTRYINDEX, nf_anchor_ref);
    nf_anchor_ref = luaL_ref(L, LUA_REGISTRYINDEX);  // pops the chunk function...
    lua_rawgeti(L, LUA_REGISTRYINDEX, nf_anchor_ref);  // ...push it back for the caller
    nf_anchor_state = L;
    fprintf(stderr, "[engines] anchored host-loaded settings chunk (%s)\n", cn);
}
static void nf_trust_revoke(lua_State *L) {
    if (nf_anchor_state && L == nf_anchor_state) {
        if (nf_anchor_ref) luaL_unref(L, LUA_REGISTRYINDEX, nf_anchor_ref);
        nf_anchor_ref = 0;
        nf_anchor_state = NULL;
    }
    if (nf_trusted_state && L == nf_trusted_state) {
        if (nf_gui_ref) luaL_unref(L, LUA_REGISTRYINDEX, nf_gui_ref);
        nf_gui_ref = 0;
        nf_trusted_state = NULL;
        fprintf(stderr, "[engines] trusted settings authorization revoked (state close)\n");
    }
}
static int nf_engines_trust(lua_State *L) {
    char raw[4200];
    nf_frame_source(L, 1, raw, sizeof raw);
    /* Host-owned anchor first: the calling chunk function must BE the
     * chunk the host loaded from the deployed path (recorded by the
     * loadbuffer wrappers). A forged-label loadstring chunk, an evil
     * copy, or a dofile re-execution all produce a different function
     * object and stop here, regardless of label. */
    int anchored = 0;
    if (nf_anchor_state && L == nf_anchor_state && nf_anchor_ref) {
        lua_Debug ar;
        const void *caller_fn = NULL;
        if (lua_getstack(L, 1, &ar) && lua_getinfo(L, "f", &ar)) {
            caller_fn = lua_topointer(L, -1);
            lua_pop(L, 1);
        }
        lua_rawgeti(L, LUA_REGISTRYINDEX, nf_anchor_ref);
        const void *anchor_fn = lua_topointer(L, -1);
        lua_pop(L, 1);
        anchored = caller_fn && anchor_fn && caller_fn == anchor_fn;
    }
    if (!anchored) {
        fprintf(stderr, "[engines] rejected trust registration (no host-loaded anchor; source=%s)\n", raw[0] ? raw : "?");
        lua_pushboolean(L, 0);
        return 1;
    }
    if (!nf_caller_is_deployed_settings(L, 1)) {
        fprintf(stderr, "[engines] rejected trust registration (source=%s)\n", raw[0] ? raw : "?");
        lua_pushboolean(L, 0);
        return 1;
    }
    lua_getglobal(L, "ModSettingsGui");
    if (!lua_isfunction(L, -1)) {
        lua_pop(L, 1);
        fprintf(stderr, "[engines] rejected trust registration (no ModSettingsGui global)\n");
        lua_pushboolean(L, 0);
        return 1;
    }
    /* Release the prior capture in its owning state first (closing
     * PR #1 cleanup): same-state reload/re-registration must not leak
     * the old registry ref, and only the newest callback authorizes. */
    if (nf_gui_ref && nf_gui_ref != LUA_NOREF && nf_trusted_state)
        luaL_unref(nf_trusted_state, LUA_REGISTRYINDEX, nf_gui_ref);
    nf_gui_ref = luaL_ref(L, LUA_REGISTRYINDEX);  // luaL_ref pops the function itself
    nf_trusted_state = L;
    fprintf(stderr, "[engines] trusted settings callback registered (%s)\n", raw);
    lua_pushboolean(L, 1);
    return 1;
}
/* Invocation-scoped authorization: the registered state, with the
 * captured ModSettingsGui function live on this call stack. */
static int nf_is_trusted(lua_State *L) {
    if (!nf_trusted_state || L != nf_trusted_state || !nf_gui_ref) return 0;
    lua_rawgeti(L, LUA_REGISTRYINDEX, nf_gui_ref);
    const void *want = lua_topointer(L, -1);
    lua_pop(L, 1);
    if (!want) return 0;
    for (int level = 1; level < 64; level++) {
        lua_Debug ar;
        if (!lua_getstack(L, level, &ar)) break;
        if (lua_getinfo(L, "f", &ar)) {
            const void *fn = lua_topointer(L, -1);
            lua_pop(L, 1);
            if (fn == want) return 1;
        }
    }
    return 0;
}

static int nf_engines_snapshot(lua_State *L) {
    if (lua_gettop(L) >= 1 && lua_toboolean(L, 1)) {  // explicit re-check from the UI
        if (nf_is_trusted(L)) nf_probe_cached = -1;
        else fprintf(stderr, "[engines] rejected untrusted probe refresh from state %p\n", (void *)L);
    }
    const NfEnginesStatus *st = nf_engines_read();
    char saved_audio[16], saved_gl[16];
    nf_read_saved(saved_audio, saved_gl);
    const char *reason = NULL;
    int favail = nf_fmod_available(&reason);
    lua_createtable(L, 0, 12);
    lua_pushstring(L, !st->audio_ready ? "unknown" : st->audio == 3 ? "lifted-fmod" : st->audio == 2 ? "fmod" : st->audio == 1 ? "native" : "unknown");  // cont55 id3; cont85-stub-removal: id0 fallthrough is unknown, never a silent backend
    lua_setfield(L, -2, "audio_effective");
    lua_pushstring(L, nf_src_name(st->audio_ready, st->audio_source));
    lua_setfield(L, -2, "audio_source");
    lua_pushstring(L, st->audio_ready ? st->audio_fallback : "");
    lua_setfield(L, -2, "audio_fallback");
    lua_pushstring(L, saved_audio);
    lua_setfield(L, -2, "audio_saved");
    lua_pushstring(L, !st->gfx_ready ? "unknown" : st->gfx_metal ? "metal" : "gl");
    lua_setfield(L, -2, "gfx_effective");
    lua_pushstring(L, nf_src_name(st->gfx_ready, st->gfx_source));
    lua_setfield(L, -2, "gfx_source");
    lua_pushstring(L, st->gfx_ready ? st->gfx_fallback : "");
    lua_setfield(L, -2, "gfx_fallback");
    lua_pushstring(L, saved_gl);
    lua_setfield(L, -2, "gfx_saved");
    lua_pushstring(L, nf_engines_pending_audio());
    lua_setfield(L, -2, "audio_pending");
    lua_pushstring(L, nf_engines_pending_gfx());
    lua_setfield(L, -2, "gfx_pending");
    lua_pushboolean(L, favail);
    lua_setfield(L, -2, "fmod_available");
    lua_pushstring(L, reason ? reason : "");
    lua_setfield(L, -2, "fmod_reason");
    {   /* the settings GUI calls this per frame: log only on change */
        static char last[256];
        char now[256];
        snprintf(now, sizeof now, "audio=%s(%s) gfx=%s(%s) saved_audio=%s saved_gl=%s fmod_available=%d (%s)",
                 !st->audio_ready ? "unknown" : st->audio == 3 ? "lifted-fmod" : st->audio == 2 ? "fmod" : st->audio == 1 ? "native" : "unknown",  // cont55 id3; cont85-stub-removal
                 nf_src_name(st->audio_ready, st->audio_source),
                 !st->gfx_ready ? "unknown" : st->gfx_metal ? "metal" : "gl",
                 nf_src_name(st->gfx_ready, st->gfx_source),
                 saved_audio[0] ? saved_audio : "-", saved_gl[0] ? saved_gl : "-",
                 favail, reason ? reason : "");
        if (strcmp(now, last)) {
            snprintf(last, sizeof last, "%s", now);
            fprintf(stderr, "[engines] %s\n", now);
        }
    }
    return 1;
}
static int nf_request_engine(lua_State *L) {
    if (!nf_is_trusted(L)) {
        fprintf(stderr, "[engines] rejected untrusted engine request from state %p\n", (void *)L);
        lua_pushboolean(L, 0); lua_pushstring(L, "untrusted settings context"); return 2;
    }
    const char *key = luaL_checkstring(L, 1);
    const char *value = luaL_checkstring(L, 2);
    int is_audio = !strcmp(key, "audio");
    if (!is_audio && strcmp(key, "graphics")) {
        lua_pushboolean(L, 0); lua_pushstring(L, "bad key"); return 2;
    }
    int valid = !strcmp(value, "default") ||
        (is_audio && (!strcmp(value, "native") || !strcmp(value, "fmod") || !strcmp(value, "lifted-fmod"))) ||  // cont81
        (!is_audio && (!strcmp(value, "gl") || !strcmp(value, "metal")));
    if (!valid) { lua_pushboolean(L, 0); lua_pushstring(L, "bad value"); return 2; }
    if (is_audio && !strcmp(value, "fmod")) {
        nf_probe_cached = -1;  // revalidate on selection, never trust a stale probe
        const char *reason = NULL;
        if (!nf_fmod_available(&reason)) {
            fprintf(stderr, "[engines] FMOD selection refused: %s\n", reason ? reason : "no candidate dirs");
            lua_pushboolean(L, 0);
            lua_pushfstring(L, "FMOD unavailable: %s", reason ? reason : "no candidate dirs");
            return 2;
        }
    }
    char helper[4200];
    if (!nf_find_helper("NOITAFORGE_ENGINES_WRITE", "engines_write", helper, sizeof helper)) {
        fprintf(stderr, "[engines] writer helper unavailable for %s=%s\n", key, value);
        lua_pushboolean(L, 0); lua_pushstring(L, "writer helper unavailable"); return 2;
    }
    char out[256];
    int rc = nf_run_helper(helper, key, value, out, sizeof out);
    if (rc != 0) {
        fprintf(stderr, "[engines] writer failed %s=%s rc=%d (%s)\n", key, value, rc, out);
        lua_pushboolean(L, 0);
        lua_pushfstring(L, rc == -2 ? "writer timeout" : "writer failed rc=%d %s", rc, out);
        return 2;
    }
    nf_engines_request(key, value);
    fprintf(stderr, "[engines] request %s=%s saved (%s)\n", key, value, out);
    lua_pushboolean(L, 1);
    lua_pushstring(L, "saved");
    return 2;
}

static void add_telemetry(lua_State *L) {
    lua_pushcfunction(L, telemetry);
    lua_setfield(L, LUA_GLOBALSINDEX, "noitaforge_telemetry");
    lua_pushcfunction(L, host_exit);
    lua_setfield(L, LUA_GLOBALSINDEX, "noitaforge_exit");
    lua_pushcfunction(L, nf_engines_snapshot);
    lua_setfield(L, LUA_GLOBALSINDEX, "noitaforge_engines");
    lua_pushcfunction(L, nf_request_engine);
    lua_setfield(L, LUA_GLOBALSINDEX, "noitaforge_request_engine");
    lua_pushcfunction(L, nf_engines_trust);
    lua_setfield(L, LUA_GLOBALSINDEX, "noitaforge_engines_trust");
    devkit_preload(L);  // NOITAFORGE_DEV=1: the noitaforge_dev table (devkit A3), on both init paths
}
static int open_base(lua_State *L) {
    int r = luaopen_base(L);
    add_telemetry(L);
    return r;
}
static int open_io(lua_State *L) { return open_lib(L, SB_IO, luaopen_io); }
static int open_os(lua_State *L) { return open_lib(L, SB_OS, luaopen_os); }
static int open_package(lua_State *L) { return open_lib(L, SB_PACKAGE, luaopen_package); }
static int open_debug(lua_State *L) { return open_lib(L, SB_DEBUG, luaopen_debug); }
static int open_ffi(lua_State *L) { return open_lib(L, SB_FFI, luaopen_ffi); }

static const struct { const char *name; lua_CFunction fn; } OPENERS[] = {
    {"luaopen_base", open_base}, {"luaopen_table", luaopen_table}, {"luaopen_string", luaopen_string},
    {"luaopen_math", luaopen_math}, {"luaopen_bit", luaopen_bit}, {"luaopen_jit", luaopen_jit},
    {"luaopen_io", open_io}, {"luaopen_os", open_os}, {"luaopen_package", open_package},
    {"luaopen_debug", open_debug}, {"luaopen_ffi", open_ffi},
};
enum { NOPENERS = sizeof OPENERS / sizeof *OPENERS };
static uint32_t OPENER_THUNK[NOPENERS];

static pthread_once_t THUNKS_ONCE = PTHREAD_ONCE_INIT;
static void thunks_init(void) {
    for (int i = 0; i < NOPENERS; i++) OPENER_THUNK[i] = rt_thunk("lua51.dll", OPENERS[i].name);
    for (int i = 0; i < NSB; i++) SANDBOX_THUNK[i] = rt_thunk("lua51.dll", SANDBOX[i].open);
    OPENLIBS_THUNK = rt_thunk("lua51.dll", "luaL_openlibs");
}

HOST_CDECL(lua51, luaL_newstate) {
    pthread_once(&THUNKS_ONCE, thunks_init);
    lua_State *L = lua_newstate(guest_alloc, NULL);
    if (L) lua_atpanic(L, panic);
    devkit_state_register(L);  // devkit A1: the state registry (no-op unless NOITAFORGE_DEV=1)
    ret_i32(c, gp(L));
}
HOST_CDECL(lua51, lua_close) {
    lua_State *L = LS(0);
    nf_trust_revoke(L);  // authorization dies with the state, before teardown (re-review BLOCKER 1)
    devkit_state_unregister(L);  // devkit A1: drop it from the registry before it goes away
    lua_close(L);
}
HOST_CDECL(lua51, luaL_openlibs) {
    pthread_once(&THUNKS_ONCE, thunks_init);
    if (sandbox_patched(OPENLIBS_THUNK)) sandbox_abort("luaL_openlibs");
    for (int i = 0; i < NSB; i++)
        if (sandbox_patched(SANDBOX_THUNK[i])) sandbox_abort(SANDBOX[i].open);  // luaL_openlibs would open it
    lua_State *L = LS(0);
    luaL_openlibs(L);
    add_telemetry(L);
    for (int i = 0; i < NSB; i++) {
        lua_getfield(L, LUA_GLOBALSINDEX, SANDBOX[i].lib);
        sandbox_wrap(L, -1, i);
        lua_pop(L, 1);
        sandbox_wrap_extras(L, i);
    }
    lua_getfield(L, LUA_GLOBALSINDEX, "package");  // the ffi loader, for require("ffi")
    lua_getfield(L, -1, "preload");
    if (lua_istable(L, -1)) {
        lua_pushcfunction(L, open_ffi);
        lua_setfield(L, -2, "ffi");
    }
    lua_pop(L, 2);
}
#define OPENER(lib, fn)                                                                               \
    HOST_CDECL(lua51, luaopen_##lib) {                                                                \
        pthread_once(&THUNKS_ONCE, thunks_init);                                                      \
        ret_i32(c, fn(LS(0)));                                                                        \
    }
OPENER(base, open_base)
OPENER(table, luaopen_table)
OPENER(string, luaopen_string)
OPENER(math, luaopen_math)
OPENER(bit, luaopen_bit)
OPENER(jit, luaopen_jit)
OPENER(io, open_io)
OPENER(os, open_os)
OPENER(package, open_package)
OPENER(debug, open_debug)
OPENER(ffi, open_ffi)

HOST_CDECL(lua51, lua_pushcclosure) {
    pthread_once(&THUNKS_ONCE, thunks_init);
    lua_State *L = LS(0);
    uint32_t fn = ARG(1);
    int n = INT(2);
    if (fn >= THUNK_BASE) {
        for (int i = 0; i < NOPENERS; i++)
            if (OPENER_THUNK[i] == fn) {
                lua_pushcclosure(L, OPENERS[i].fn, n);
                return;
            }
        fprintf(stderr, "lua51: lua_pushcclosure of thunk %#x, which has no host lua_CFunction\n", fn);
        exit(4);
    }
    lua_pushlightuserdata(L, (void *)(uintptr_t)fn);
    lua_insert(L, -n - 1);
    lua_pushcclosure(L, trampoline, n + 1);
}
static int trace_lua(void) {
    static int t = -1;
    if (t < 0) t = getenv("NOITAFORGE_TRACE_LUA") && *getenv("NOITAFORGE_TRACE_LUA") != '0';
    return t;
}
static int traced_load(lua_State *L, int r, const char *name, size_t size) {
    if (trace_lua())
        fprintf(stderr, "[lua] %p load %.100s (%zu bytes)%s%s\n", (void *)L, name ? name : "?", size, r ? ": " : "",
                r ? lua_tostring(L, -1) : "");
    return r;
}

HOST_CDECL(lua51, lua_call) { lua_call(LS(0), INT(1), INT(2)); }
HOST_CDECL(lua51, lua_pcall) {
    Saved s = save(c);
    lua_State *L = LS(0);
    int r = lua_pcall(L, INT(1), INT(2), IX(3));
    if (r) restore(&s);
    if (r && trace_lua()) {
        const char *msg = lua_tostring(L, -1);
        fprintf(stderr, "[lua] %p pcall error %d: %s\n", (void *)L, r, msg ? msg : "(not a string)");
    }
    ret_i32(c, r);
}
HOST_CDECL(lua51, lua_error) { lua_error(LS(0)); }
HOST_CDECL(lua51, luaL_loadstring) {
    const char *s = ARG_STR(1);
    ret_i32(c, traced_load(LS(0), luaL_loadstring(LS(0), s), s, strlen(s)));
}
HOST_CDECL(lua51, luaL_loadbufferx) {  // (L, buff, size, name, mode)
    lua_State *L = LS(0);
    const char *buff = ARG_STR(1);
    size_t size = ARG(2);
    int r = luaL_loadbufferx(L, buff, size, ARG_STR(3), ARG_STR(4));
    if (!r) nf_maybe_anchor(L, ARG_STR(3), buff, size);
    ret_i32(c, traced_load(L, r, ARG_STR(3), size));
}
HOST_CDECL(lua51, luaL_loadbuffer) {
    lua_State *L = LS(0);
    const char *buff = ARG_STR(1);
    size_t size = ARG(2);
    int r = luaL_loadbuffer(L, buff, size, ARG_STR(3));
    if (!r) nf_maybe_anchor(L, ARG_STR(3), buff, size);
    ret_i32(c, traced_load(L, r, ARG_STR(3), size));
}

HOST_CDECL(lua51, lua_gettop) { ret_i32(c, lua_gettop(LS(0))); }
HOST_CDECL(lua51, lua_settop) { lua_settop(LS(0), IX(1)); }
HOST_CDECL(lua51, lua_pushvalue) { lua_pushvalue(LS(0), IX(1)); }
HOST_CDECL(lua51, lua_remove) { lua_remove(LS(0), IX(1)); }
HOST_CDECL(lua51, lua_insert) { lua_insert(LS(0), IX(1)); }
HOST_CDECL(lua51, lua_replace) { lua_replace(LS(0), IX(1)); }
HOST_CDECL(lua51, lua_checkstack) { ret_i32(c, lua_checkstack(LS(0), INT(1))); }
HOST_CDECL(lua51, luaL_checkstack) { luaL_checkstack(LS(0), INT(1), ARG_STR(2)); }
HOST_CDECL(lua51, lua_concat) { lua_concat(LS(0), INT(1)); }

HOST_CDECL(lua51, lua_type) { ret_i32(c, lua_type(LS(0), IX(1))); }
HOST_CDECL(lua51, lua_typename) { ret_i32(c, guest_const(lua_typename(LS(0), INT(1)))); }
HOST_CDECL(lua51, lua_isstring) { ret_i32(c, lua_isstring(LS(0), IX(1))); }
HOST_CDECL(lua51, lua_isnumber) { ret_i32(c, lua_isnumber(LS(0), IX(1))); }
HOST_CDECL(lua51, lua_toboolean) { ret_i32(c, lua_toboolean(LS(0), IX(1))); }
HOST_CDECL(lua51, lua_tonumber) { ret_f64(c, lua_tonumber(LS(0), IX(1))); }
HOST_CDECL(lua51, lua_tointeger) {
    double n = lua_tonumber(LS(0), IX(1)) + 6755399441055744.0;
    uint64_t bits;
    memcpy(&bits, &n, 8);
    ret_i32(c, (uint32_t)bits);
}
HOST_CDECL(lua51, lua_tolstring) {  // (L, idx, size_t *len)
    size_t len = 0;
    const char *s = lua_tolstring(LS(0), IX(1), &len);
    if (ARG(2)) wr32(ARG(2), s ? (uint32_t)len : 0);
    ret_i32(c, gp(s));
}
HOST_CDECL(lua51, lua_objlen) { ret_i32(c, (uint32_t)lua_objlen(LS(0), IX(1))); }
HOST_CDECL(lua51, lua_rawequal) { ret_i32(c, lua_rawequal(LS(0), IX(1), IX(2))); }
HOST_CDECL(lua51, lua_topointer) {
    lua_State *L = LS(0);
    int i = IX(1);
    const void *p = lua_topointer(L, i);
    ret_i32(c, lua_type(L, i) == LUA_TLIGHTUSERDATA ? (uint32_t)(uintptr_t)p : gp(p));
}
HOST_CDECL(lua51, lua_touserdata) {
    lua_State *L = LS(0);
    int i = IX(1);
    void *p = lua_touserdata(L, i);
    ret_i32(c, lua_type(L, i) == LUA_TLIGHTUSERDATA ? (uint32_t)(uintptr_t)p : gp(p));
}

HOST_CDECL(lua51, lua_pushnil) { lua_pushnil(LS(0)); }
HOST_CDECL(lua51, lua_pushnumber) { lua_pushnumber(LS(0), ARG_F64(1)); }
HOST_CDECL(lua51, lua_pushinteger) { lua_pushinteger(LS(0), (int32_t)ARG(1)); }
HOST_CDECL(lua51, lua_pushboolean) { lua_pushboolean(LS(0), INT(1)); }
HOST_CDECL(lua51, lua_pushstring) { lua_pushstring(LS(0), ARG_STR(1)); }
HOST_CDECL(lua51, lua_pushlstring) { lua_pushlstring(LS(0), ARG_STR(1), ARG(2)); }
HOST_CDECL(lua51, lua_pushlightuserdata) { lua_pushlightuserdata(LS(0), (void *)(uintptr_t)ARG(1)); }
HOST_CDECL(lua51, lua_newuserdata) { ret_i32(c, gp(lua_newuserdata(LS(0), ARG(1)))); }

HOST_CDECL(lua51, lua_pushfstring) {
    lua_State *L = LS(0);
    const char *f = ARG_STR(1);
    uint32_t va = ARG_ADDR(2);
    luaL_Buffer b;
    luaL_buffinit(L, &b);
    for (; *f; f++) {
        char tmp[64];
        if (*f != '%') { luaL_addchar(&b, *f); continue; }
        switch (*++f) {
        case 's': { uint32_t s = rd32(va); va += 4; luaL_addstring(&b, s ? (const char *)P(s) : "(null)"); break; }
        case 'd': snprintf(tmp, sizeof tmp, "%d", (int32_t)rd32(va)), va += 4, luaL_addstring(&b, tmp); break;
        case 'c': luaL_addchar(&b, (char)rd32(va)), va += 4; break;
        case 'f': snprintf(tmp, sizeof tmp, LUA_NUMBER_FMT, rdf64(va)), va += 8, luaL_addstring(&b, tmp); break;
        case 'p': snprintf(tmp, sizeof tmp, "%08X", rd32(va)), va += 4, luaL_addstring(&b, tmp); break;  // MSVC %p
        case '%': luaL_addchar(&b, '%'); break;
        case 0: f--; break;
        default: luaL_addchar(&b, '%'), luaL_addchar(&b, *f); break;
        }
    }
    luaL_pushresult(&b);
    ret_i32(c, gp(lua_tostring(L, -1)));
}

HOST_CDECL(lua51, lua_createtable) { lua_createtable(LS(0), INT(1), INT(2)); }
HOST_CDECL(lua51, lua_getfield) { lua_getfield(LS(0), IX(1), ARG_STR(2)); }
HOST_CDECL(lua51, lua_setfield) { lua_setfield(LS(0), IX(1), ARG_STR(2)); }
HOST_CDECL(lua51, lua_gettable) { lua_gettable(LS(0), IX(1)); }
HOST_CDECL(lua51, lua_settable) { lua_settable(LS(0), IX(1)); }
HOST_CDECL(lua51, lua_rawget) { lua_rawget(LS(0), IX(1)); }
HOST_CDECL(lua51, lua_rawset) { lua_rawset(LS(0), IX(1)); }
HOST_CDECL(lua51, lua_rawgeti) { lua_rawgeti(LS(0), IX(1), INT(2)); }
HOST_CDECL(lua51, lua_rawseti) { lua_rawseti(LS(0), IX(1), INT(2)); }
HOST_CDECL(lua51, lua_next) { ret_i32(c, lua_next(LS(0), IX(1))); }
HOST_CDECL(lua51, lua_getmetatable) { ret_i32(c, lua_getmetatable(LS(0), IX(1))); }
HOST_CDECL(lua51, lua_setmetatable) { ret_i32(c, lua_setmetatable(LS(0), IX(1))); }
HOST_CDECL(lua51, luaL_ref) { ret_i32(c, luaL_ref(LS(0), IX(1))); }
HOST_CDECL(lua51, luaL_unref) { luaL_unref(LS(0), IX(1), INT(2)); }

enum { AR_EVENT = 0, AR_NAME = 4, AR_NAMEWHAT = 8, AR_WHAT = 12, AR_SOURCE = 16, AR_CURRENTLINE = 20, AR_NUPS = 24,
       AR_LINEDEFINED = 28, AR_LASTLINEDEFINED = 32, AR_SHORT_SRC = 36, AR_I_CI = 96 };
_Static_assert(LUA_IDSIZE == AR_I_CI - AR_SHORT_SRC, "lua_Debug layout");

HOST_CDECL(lua51, lua_getstack) {  // (L, level, ar)
    lua_Debug ar;
    int r = lua_getstack(LS(0), INT(1), &ar);
    if (r) wr32(ARG(2) + AR_I_CI, (uint32_t)ar.i_ci);
    ret_i32(c, r);
}
HOST_CDECL(lua51, lua_getinfo) {  // (L, what, ar): writes only the fields `what` asks for
    uint32_t g = ARG(2);
    const char *what = ARG_STR(1);
    lua_Debug ar = {.event = (int)rd32(g + AR_EVENT), .i_ci = (int)rd32(g + AR_I_CI)};
    int r = lua_getinfo(LS(0), what, &ar);
    if (strchr(what, 'n')) wr32(g + AR_NAME, guest_const(ar.name)), wr32(g + AR_NAMEWHAT, guest_const(ar.namewhat));
    if (strchr(what, 'S')) {
        wr32(g + AR_WHAT, guest_const(ar.what));
        wr32(g + AR_SOURCE, guest_const(ar.source));
        wr32(g + AR_LINEDEFINED, (uint32_t)ar.linedefined);
        wr32(g + AR_LASTLINEDEFINED, (uint32_t)ar.lastlinedefined);
        memcpy(P(g + AR_SHORT_SRC), ar.short_src, LUA_IDSIZE);
    }
    if (strchr(what, 'l')) wr32(g + AR_CURRENTLINE, (uint32_t)ar.currentline);
    if (strchr(what, 'u')) wr32(g + AR_NUPS, (uint32_t)ar.nups);
    ret_i32(c, r);
}
