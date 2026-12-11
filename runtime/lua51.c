#include <dirent.h>
#include <os/lock.h>
#include <pthread.h>
#include <pwd.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#include "lauxlib.h"
#include "lua.h"
#include "lualib.h"

#include "heap.h"
#include "hle.h"
#include "host.h"
#include "proc.h"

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
// --- live Lua bridge (opt-in: NOITAFORGE_LUA_BRIDGE=1; docs/MOD-API.md) ---
// Keeping to the add_telemetry injection points, the bridge adds two globals
// (noitaforge_poll, noitaforge_log) alongside telemetry/exit — registered only
// while enabled, so bridge-off states are indistinguishable from before.
// Queue dir $NOITAFORGE_LUA_QUEUE or ~/Library/Application Support/noitaforge/lua-bridge (0700):
//   queue/<id>.lua   snippets; poll consumes the lexicographically oldest, one per call
//   results/<id>.txt "status: ok|error" line, then the payload (capped)
//   bridge.log       noitaforge_log lines + poll audit lines (rotated past 256 KiB)
//   states.txt       registry snapshot (tab-separated, rewritten on registry change/execution)
// Execution runs only on the state's owning thread, only from inside that
// state's Lua (the dev mod's OnWorldPostUpdate), and is refused (exit 10, the
// sandbox_abort guard) while any sandbox thunk is patched.

static int trace_lua(void);
#define BRIDGE_MAX_STATES 256
#define BRIDGE_RESULT_CAP 4096
#define BRIDGE_LOG_MAX (256 * 1024)
#define BRIDGE_HOOK_INTERVAL 1000
#define BRIDGE_DEFAULT_MAXINSTR 1000000

static int bridge_enabled(void) {
    static int on = -1;
    if (on < 0) {
        const char *v = getenv("NOITAFORGE_LUA_BRIDGE");
        on = v && *v && *v != '0';
    }
    return on;
}

typedef struct {
    lua_State *L;
    uint64_t seq, generation, opened, last_poll, polls;
    uint32_t guest;
    pthread_t owner;
    int sandbox_mask, sampled, active;
} BridgeState;
static BridgeState BRIDGE_REG[BRIDGE_MAX_STATES];
static uint64_t BRIDGE_SEQ, BRIDGE_GEN;
static os_unfair_lock BRIDGE_LOCK = OS_UNFAIR_LOCK_INIT;
static char BRIDGE_ENSURED[1024];

static BridgeState *bridge_find(lua_State *L) {  // caller holds BRIDGE_LOCK
    for (int i = 0; i < BRIDGE_MAX_STATES; i++)
        if (BRIDGE_REG[i].active && BRIDGE_REG[i].L == L) return &BRIDGE_REG[i];
    return NULL;
}

static char *bridge_dir(void) {  // malloc'd
    const char *q = getenv("NOITAFORGE_LUA_QUEUE");
    if (q && *q) return strdup(q);
    const char *home = getenv("HOME");
    if (!home || !*home) {
        struct passwd *pw = getpwuid(getuid());
        home = pw ? pw->pw_dir : "/tmp";
    }
    const char *suffix = "/Library/Application Support/noitaforge/lua-bridge";
    char *d = malloc(strlen(home) + strlen(suffix) + 1);
    if (d) { strcpy(d, home); strcat(d, suffix); }
    return d;
}

static void bridge_mkdir_p(const char *path) {
    char tmp[1024];
    if (strlen(path) >= sizeof tmp) return;
    strcpy(tmp, path);
    for (char *p = tmp + 1; *p; p++)
        if (*p == '/') { *p = 0; mkdir(tmp, 0700); *p = '/'; }
    mkdir(tmp, 0700);
}

static int bridge_ensure_dirs(const char *dir) {
    os_unfair_lock_lock(&BRIDGE_LOCK);
    int hit = !strcmp(BRIDGE_ENSURED, dir);
    os_unfair_lock_unlock(&BRIDGE_LOCK);
    if (hit) return 1;
    char sub[1024];
    bridge_mkdir_p(dir);
    if (snprintf(sub, sizeof sub, "%s/queue", dir) >= (int)sizeof sub) return 0;
    bridge_mkdir_p(sub);
    if (snprintf(sub, sizeof sub, "%s/results", dir) >= (int)sizeof sub) return 0;
    bridge_mkdir_p(sub);
    struct stat st;
    int ok = stat(sub, &st) == 0 && S_ISDIR(st.st_mode);
    if (ok) {
        os_unfair_lock_lock(&BRIDGE_LOCK);
        snprintf(BRIDGE_ENSURED, sizeof BRIDGE_ENSURED, "%s", dir);
        os_unfair_lock_unlock(&BRIDGE_LOCK);
    }
    return ok;
}

static char *bridge_join(const char *dir, const char *rel) {  // malloc'd "<dir>/<rel>"
    char *p = malloc(strlen(dir) + 1 + strlen(rel) + 1);
    if (p) { strcpy(p, dir); strcat(p, "/"); strcat(p, rel); }
    return p;
}

static void bridge_append_line(const char *dir, const char *line) {
    char *logp = bridge_join(dir, "bridge.log");
    if (!logp) return;
    struct stat st;
    if (stat(logp, &st) == 0 && st.st_size > BRIDGE_LOG_MAX) {
        char *old = bridge_join(dir, "bridge.log.1");
        if (old) { rename(logp, old); free(old); }
    }
    FILE *f = fopen(logp, "a");
    if (f) { fputs(line, f); fputc('\n', f); fclose(f); }
    free(logp);
}

static void bridge_audit(const char *dir, uint64_t seq, const char *id, const char *status, size_t bytes) {
    char line[512];
    snprintf(line, sizeof line, "[%llu] bridge state=%llu id=%s status=%s bytes=%zu",
             (unsigned long long)time(NULL), (unsigned long long)seq, id, status, bytes);
    bridge_append_line(dir, line);
}

static void bridge_write_states(const char *dir) {
    if (!bridge_enabled() || !dir) return;
    BridgeState copy[BRIDGE_MAX_STATES];
    int n = 0;
    uint64_t now = (uint64_t)time(NULL);
    os_unfair_lock_lock(&BRIDGE_LOCK);
    for (int i = 0; i < BRIDGE_MAX_STATES; i++)
        if (BRIDGE_REG[i].active) copy[n++] = BRIDGE_REG[i];
    os_unfair_lock_unlock(&BRIDGE_LOCK);
    for (int i = 1; i < n; i++) {  // insertion sort by seq
        BridgeState v = copy[i];
        int j = i - 1;
        while (j >= 0 && copy[j].seq > v.seq) { copy[j + 1] = copy[j]; j--; }
        copy[j + 1] = v;
    }
    char *tmp = bridge_join(dir, "states.txt.tmp");
    char *fin = bridge_join(dir, "states.txt");
    FILE *f = tmp ? fopen(tmp, "w") : NULL;
    if (!f) { free(tmp); free(fin); return; }
    fprintf(f, "# seq\tguest\towner\topened\tage_s\tsandbox\tlast_poll\tpolls\tgeneration\n");
    for (int i = 0; i < n; i++) {
        BridgeState *e = &copy[i];
        fprintf(f, "%llu\t0x%08x\t0x%llx\t%llu\t%llu\t%d\t%llu\t%llu\t%llu\n",
                (unsigned long long)e->seq, e->guest, (unsigned long long)(uintptr_t)e->owner,
                (unsigned long long)e->opened, (unsigned long long)(now >= e->opened ? now - e->opened : 0),
                e->sandbox_mask, (unsigned long long)e->last_poll, (unsigned long long)e->polls,
                (unsigned long long)e->generation);
    }
    fclose(f);
    if (fin) rename(tmp, fin);
    free(tmp);
    free(fin);
}

static void bridge_register_state(lua_State *L) {
    if (!bridge_enabled() || !L) return;
    char *dir = bridge_dir();
    if (dir) bridge_ensure_dirs(dir);
    os_unfair_lock_lock(&BRIDGE_LOCK);
    if (!bridge_find(L)) {
        BridgeState *slot = NULL;
        for (int i = 0; i < BRIDGE_MAX_STATES; i++)
            if (!BRIDGE_REG[i].active) { slot = &BRIDGE_REG[i]; break; }
        if (slot) {  // a full table of live states just goes unregistered (poll then refuses it)
            *slot = (BridgeState){0};
            slot->L = L;
            slot->seq = ++BRIDGE_SEQ;
            slot->generation = ++BRIDGE_GEN;  // monotonic: a reused guest pointer never aliases an old entry
            slot->guest = gp(L);
            slot->owner = pthread_self();
            slot->opened = (uint64_t)time(NULL);
            slot->active = 1;
        }
    }
    os_unfair_lock_unlock(&BRIDGE_LOCK);
    if (dir) { bridge_write_states(dir); free(dir); }
}

static void bridge_unregister_state(lua_State *L) {
    if (!bridge_enabled() || !L) return;
    os_unfair_lock_lock(&BRIDGE_LOCK);
    BridgeState *e = bridge_find(L);
    if (e) e->active = 0;  // tombstone: seq/generation are never reused
    os_unfair_lock_unlock(&BRIDGE_LOCK);
    char *dir = bridge_dir();
    if (dir) { bridge_write_states(dir); free(dir); }
}

static void bridge_sample_sandbox(lua_State *L) {  // once per state, at its open-libs/open_base moment
    if (!bridge_enabled()) return;
    int changed = 0;
    os_unfair_lock_lock(&BRIDGE_LOCK);
    BridgeState *e = bridge_find(L);
    if (e && !e->sampled) {
        int mask = 0;
        for (int i = 0; i < NSB; i++)
            if (sandbox_patched(SANDBOX_THUNK[i])) mask |= 1 << i;
        e->sandbox_mask = mask;
        e->sampled = 1;
        changed = 1;
    }
    os_unfair_lock_unlock(&BRIDGE_LOCK);
    if (changed) {
        char *dir = bridge_dir();
        if (dir) { bridge_write_states(dir); free(dir); }
    }
}

typedef struct { char *p; size_t len, cap; int truncated; } BridgeBuf;
static void bridge_buf_add(BridgeBuf *b, const char *s, size_t n) {
    size_t room = BRIDGE_RESULT_CAP > b->len ? BRIDGE_RESULT_CAP - b->len : 0;
    if (n > room) { b->truncated = 1; n = room; }
    if (b->len + n > b->cap) {
        b->cap = (b->len + n) * 2 + 128;
        b->p = realloc(b->p, b->cap);
    }
    if (b->p && n) memcpy(b->p + b->len, s, n);
    b->len += n;
}

static void bridge_add_value(BridgeBuf *b, lua_State *L, int idx) {  // no luaL_tolstring in LuaJIT 2.1: tolstring, else the global
    size_t len;
    const char *s = lua_tolstring(L, idx, &len);
    if (s) { bridge_buf_add(b, s, len); return; }
    lua_getfield(L, LUA_GLOBALSINDEX, "tostring");
    if (lua_isfunction(L, -1)) {
        lua_pushvalue(L, idx);
        if (lua_pcall(L, 1, 1, 0) == 0) {
            s = lua_tolstring(L, -1, &len);
            if (s) bridge_buf_add(b, s, len);
            else bridge_buf_add(b, "<unprintable>", 13);
            lua_pop(L, 1);
            return;
        }
    }
    lua_pop(L, 1);
    bridge_buf_add(b, "<unprintable>", 13);
}

static __thread long BRIDGE_LEFT;
static void bridge_hook(lua_State *L, lua_Debug *ar) {
    (void)ar;
    if (--BRIDGE_LEFT <= 0) luaL_error(L, "bridge snippet timeout: instruction budget exhausted");
}
static long bridge_maxinstr(void) {
    static long cached = -1;
    if (cached < 0) {
        const char *v = getenv("NOITAFORGE_LUA_BRIDGE_MAXINSTR");
        long n = v ? atol(v) : 0;
        cached = n > 0 ? n : BRIDGE_DEFAULT_MAXINSTR;
    }
    return cached;
}

// luaJIT_setmode: declared locally because luajit.h is generated into build/luajit/src, which neither
// build line (check.sh luatest, the engine launcher build) puts on the include path. Values are
// LUAJIT_MODE_ENGINE(0) | LUAJIT_MODE_OFF(0x0000) / LUAJIT_MODE_ON(0x0100) from that header.
int luaJIT_setmode(lua_State *L, int idx, int mode);
#define BRIDGE_JIT_OFF 0x0000
#define BRIDGE_JIT_ON 0x0100

static int bridge_jit_on(lua_State *L) {  // best-effort jit.status() query; defaults to the library default (on)
    int base = lua_gettop(L), on = 1;
    lua_getfield(L, LUA_GLOBALSINDEX, "jit");
    if (lua_istable(L, -1)) {
        lua_getfield(L, -1, "status");
        if (lua_isfunction(L, -1) && lua_pcall(L, 0, 1, 0) == 0) on = lua_toboolean(L, -1);
    }
    lua_settop(L, base);
    return on;
}

static int bridge_poll_inner(lua_State *L) {  // 1 iff a snippet was executed (result written); sandbox refusal never returns
    if (!bridge_enabled()) return 0;
    char *dir = bridge_dir();
    if (!dir || !bridge_ensure_dirs(dir)) { free(dir); return 0; }
    int executed = 0;
    char *qdir = bridge_join(dir, "queue");
    char *pick = NULL;
    DIR *d = qdir ? opendir(qdir) : NULL;
    if (d) {
        struct dirent *e;
        while ((e = readdir(d))) {
            size_t len = strlen(e->d_name);
            if (len > 4 && !strcmp(e->d_name + len - 4, ".lua") && (!pick || strcmp(e->d_name, pick) < 0)) {
                free(pick);
                pick = strdup(e->d_name);
            }
        }
        closedir(d);
    }
    if (!pick) goto out;
    pick[strlen(pick) - 4] = 0;  // the snippet id
    uint64_t seq = 0;
    pthread_t owner = NULL;
    int known = 0;
    os_unfair_lock_lock(&BRIDGE_LOCK);
    BridgeState *entry = bridge_find(L);
    if (entry) { seq = entry->seq; owner = entry->owner; known = 1; }
    os_unfair_lock_unlock(&BRIDGE_LOCK);
    int patched = 0;
    for (int i = 0; i < NSB; i++)
        if (sandbox_patched(SANDBOX_THUNK[i])) patched |= 1 << i;
    if (patched) {
        bridge_audit(dir, seq, pick, "refused-sandbox", 0);
        sandbox_abort("noitaforge_poll in a sandbox-patched state");  // exit 10, the guard semantics
    }
    if (!known || !pthread_equal(owner, pthread_self()) || !rt_thread_cpu) {
        bridge_audit(dir, seq, pick, known ? "refused-not-owner" : "refused-unknown-state", 0);
        goto out;
    }
    {
        char *qpath = NULL;
        size_t qn = strlen(qdir) + 1 + (strlen(pick) + 4) + 1;
        qpath = malloc(qn);
        if (qpath) { strcpy(qpath, qdir); strcat(qpath, "/"); strcat(qpath, pick); strcat(qpath, ".lua"); }
        FILE *f = qpath ? fopen(qpath, "rb") : NULL;
        char *buf = NULL;
        size_t len = 0, cap = 0;
        if (f) {
            char chunk[8192];
            size_t r;
            while ((r = fread(chunk, 1, sizeof chunk, f)) > 0) {
                if (len + r > cap) { cap = (len + r) * 2 + 8192; buf = realloc(buf, cap); }
                memcpy(buf + len, chunk, r);
                len += r;
            }
            fclose(f);
        }
        if (qpath) unlink(qpath);  // consume on read: a snippet runs at most once
        free(qpath);
        if (!buf) buf = calloc(1, 1);  // an empty snippet still loadbuffers
        if (trace_lua())
            fprintf(stderr, "[lua] %p bridge state=%llu queue/%s.lua (%zu bytes)\n", (void *)L,
                    (unsigned long long)seq, pick, len);
        CPU *c = rt_thread_cpu;
        int base = lua_gettop(L);
        int jit_on = bridge_jit_on(L);
        BRIDGE_LEFT = bridge_maxinstr() / BRIDGE_HOOK_INTERVAL;
        if (BRIDGE_LEFT < 1) BRIDGE_LEFT = 1;
        lua_sethook(L, bridge_hook, LUA_MASKCOUNT, BRIDGE_HOOK_INTERVAL);
        if (jit_on) luaJIT_setmode(L, 0, BRIDGE_JIT_OFF);  // count hooks fire only in the interpreter
        Saved s = save(c);
        char chunkname[600];
        snprintf(chunkname, sizeof chunkname, "=bridge/%s", pick);
        int r = luaL_loadbuffer(L, buf, len, chunkname);
        if (!r) r = lua_pcall(L, 0, LUA_MULTRET, 0);
        if (r) restore(&s);  // the HOST(lua_pcall) discipline; LUA_YIELD lands here too, and is never resumed
        lua_sethook(L, NULL, 0, 0);
        if (jit_on) luaJIT_setmode(L, 0, BRIDGE_JIT_ON);
        BridgeBuf out = {0};
        if (!r) {
            int top = lua_gettop(L);
            for (int i = base + 1; i <= top; i++) {
                if (i > base + 1) bridge_buf_add(&out, "\t", 1);
                bridge_add_value(&out, L, i);
            }
        } else {
            if (r == LUA_YIELD) bridge_buf_add(&out, "yielded across the bridge boundary (never resumed): ", 55);
            bridge_add_value(&out, L, lua_gettop(L));
        }
        lua_settop(L, base);
        char *rtmp = NULL, *rdest = NULL;
        {
            char rel[768];
            snprintf(rel, sizeof rel, "results/%s.txt.tmp.%ld", pick, (long)getpid());
            rtmp = bridge_join(dir, rel);
            snprintf(rel, sizeof rel, "results/%s.txt", pick);
            rdest = bridge_join(dir, rel);
        }
        FILE *rf = rtmp ? fopen(rtmp, "w") : NULL;
        if (rf) {
            fprintf(rf, "status: %s\n", r ? "error" : "ok");
            if (out.len) fwrite(out.p, 1, out.len, rf);
            if (out.truncated) fputs("\n[truncated]", rf);
            fputc('\n', rf);
            fclose(rf);
            if (rdest) rename(rtmp, rdest);
        }
        free(rtmp);
        free(rdest);
        free(out.p);
        free(buf);
        bridge_audit(dir, seq, pick, r ? "error" : "ok", len);
        if (trace_lua())
            fprintf(stderr, "[lua] %p bridge state=%llu =bridge/%s %s\n", (void *)L,
                    (unsigned long long)seq, pick, r ? "error" : "ok");
        uint64_t now = (uint64_t)time(NULL);
        os_unfair_lock_lock(&BRIDGE_LOCK);
        entry = bridge_find(L);
        if (entry) { entry->last_poll = now; entry->polls++; }
        os_unfair_lock_unlock(&BRIDGE_LOCK);
        bridge_write_states(dir);
        executed = 1;
    }
out:
    free(pick);
    free(qdir);
    free(dir);
    return executed;
}

static int bridge_poll_fn(lua_State *L) {
    lua_pushboolean(L, bridge_poll_inner(L));
    return 1;
}

static int bridge_log_fn(lua_State *L) {
    if (!bridge_enabled()) return 0;
    const char *s = luaL_checkstring(L, 1);
    char *dir = bridge_dir();
    if (dir) {
        if (bridge_ensure_dirs(dir)) bridge_append_line(dir, s);
        free(dir);
    }
    return 0;
}

static void bridge_add_globals(lua_State *L) {
    if (!bridge_enabled()) return;
    lua_pushcfunction(L, bridge_poll_fn);
    lua_setfield(L, LUA_GLOBALSINDEX, "noitaforge_poll");
    lua_pushcfunction(L, bridge_log_fn);
    lua_setfield(L, LUA_GLOBALSINDEX, "noitaforge_log");
    bridge_sample_sandbox(L);
}

static void add_telemetry(lua_State *L) {
    lua_pushcfunction(L, telemetry);
    lua_setfield(L, LUA_GLOBALSINDEX, "noitaforge_telemetry");
    lua_pushcfunction(L, host_exit);
    lua_setfield(L, LUA_GLOBALSINDEX, "noitaforge_exit");
    bridge_add_globals(L);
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
    if (L) bridge_register_state(L);
    ret_i32(c, gp(L));
}
HOST_CDECL(lua51, lua_close) {
    lua_State *L = LS(0);
    bridge_unregister_state(L);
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
    ret_i32(c, traced_load(LS(0), luaL_loadbufferx(LS(0), ARG_STR(1), ARG(2), ARG_STR(3), ARG_STR(4)), ARG_STR(3), ARG(2)));
}
HOST_CDECL(lua51, luaL_loadbuffer) {
    ret_i32(c, traced_load(LS(0), luaL_loadbuffer(LS(0), ARG_STR(1), ARG(2), ARG_STR(3)), ARG_STR(3), ARG(2)));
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
