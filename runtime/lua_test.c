#include <pthread.h>
#include <sched.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#include "heap.h"
#include "hle.h"  // lua_telemetry: the single-buffer contract the ring sits beside (devkit A2)
#include "host.h"
#include "lua.h"
#include "proc.h"

#include "devkit.h"  // mod/dev kit slice 1a (docs/MOD-KIT.md): registry, ring, preload units

enum { GLOBALS = -10002, REGISTRY = -10000 };
#define UPV(k) ((uint32_t)(GLOBALS - (k)))  // the guest's lua_upvalueindex(k)

#define LUA(c, name, ...)                                                                             \
    ({                                                                                                \
        static uint32_t thunk_;                                                                       \
        if (!thunk_) thunk_ = rt_thunk("lua51.dll", name);                                            \
        uint32_t args_[] = {__VA_ARGS__};                                                             \
        call_guest(c, thunk_, sizeof args_ / 4, args_);                                               \
    })

static uint32_t STRS[64];
static int NSTRS;
static uint32_t gstr(const char *s) {  // a guest copy of s (kept for the whole test)
    uint32_t g = heap_alloc(strlen(s) + 1);
    strcpy((char *)P(g), s);
    if (NSTRS < 64) STRS[NSTRS++] = g;
    return g;
}
static uint32_t dlo(double d) { uint64_t v; memcpy(&v, &d, 8); return (uint32_t)v; }
static uint32_t dhi(double d) { uint64_t v; memcpy(&v, &d, 8); return v >> 32; }

enum { G_COUNTER = 0x300000, G_NEST = 0x300010, G_WHERE = 0x300020, G_TID = 0x300030, G_ADD = 0x300040,
       G_KEEP = 0x300050 };

static void F_counter(CPU *c) {
    uint32_t L = rd32(c->esp + 4);
    int32_t n = (int32_t)LUA(c, "lua_tointeger", L, UPV(1)) + (int32_t)LUA(c, "lua_tointeger", L, UPV(2));
    LUA(c, "lua_pushinteger", L, (uint32_t)n);
    LUA(c, "lua_replace", L, UPV(1));
    LUA(c, "lua_pushinteger", L, (uint32_t)n);
    c->eax = 1;
    c->esp += 4;
}

enum { SEH_OLD = 0xfeedf00d };
static int NEST_OK[4];
static void F_nest(CPU *c) {
    uint32_t L = rd32(c->esp + 4), frame = c->esp - 8;
    uint32_t n = LUA(c, "lua_tointeger", L, 1), saved_ebx = c->ebx, saved_seh = rd32(c->fs_base);
    c->esp -= 16;  // locals, holding the SEH record
    wr32(frame, saved_seh);
    wr32(c->fs_base, frame);
    c->ebx = 0xb0000000 | n;
    if (n == 0) {
        LUA(c, "lua_pushstring", L, gstr("boom"));
        LUA(c, "lua_error", L);
    }
    LUA(c, "lua_getfield", L, GLOBALS, gstr("nest"));
    LUA(c, "lua_pushinteger", L, n - 1);
    uint32_t esp = c->esp, st = LUA(c, "lua_pcall", L, 1, 1, 0);
    NEST_OK[n] = st == 2 /* LUA_ERRRUN */ && c->ebx == (0xb0000000 | n) && rd32(c->fs_base) == frame && c->esp == esp;
    uint32_t msg = LUA(c, "lua_tolstring", L, -1, 0);
    LUA(c, "lua_pushfstring", L, gstr("%s<%d"), msg, n);
    if (n < 3) LUA(c, "lua_error", L);
    wr32(c->fs_base, saved_seh);
    c->ebx = saved_ebx;
    c->esp += 16;
    c->eax = 1;
    c->esp += 4;
}

static void F_where(CPU *c) {
    uint32_t L = rd32(c->esp + 4), ar = heap_calloc(1, 100);
    uint32_t ok = LUA(c, "lua_getstack", L, 1, ar) && LUA(c, "lua_getinfo", L, gstr("Sl"), ar);
    char buf[160];
    snprintf(buf, sizeof buf, "%u %s %s:%d", ok, (const char *)P(rd32(ar + 12)), (const char *)P(ar + 36), (int)rd32(ar + 20));
    LUA(c, "lua_pushstring", L, gstr(buf));
    heap_free(ar);
    c->eax = 1;
    c->esp += 4;
}

static void F_tid(CPU *c) {
    uint32_t L = rd32(c->esp + 4);
    LUA(c, "lua_pushinteger", L, rd32(c->fs_base + TEB_TID));
    c->eax = 1;
    c->esp += 4;
}

static void F_add(CPU *c) {
    uint32_t L = rd32(c->esp + 4);
    LUA(c, "lua_tonumber", L, 1);
    LUA(c, "lua_tonumber", L, 2);
    double s = ST(0) + ST(1);
    st_pop(c), st_pop(c);
    LUA(c, "lua_pushnumber", L, dlo(s), dhi(s));
    c->eax = 1;
    c->esp += 4;
}

// The A5 hook test's stop flag: the worker's Lua loop calls keepgoing() until the main thread has
// finished its inspect requests, so the state is guaranteed to still be running bytecode.
static _Atomic int KEEP_GOING;
static void F_keep(CPU *c) {
    (void)rd32(c->esp + 4);  // L, unused
    c->eax = atomic_load(&KEEP_GOING) ? 1 : 0;
    c->esp += 4;
}

const FnEntry FN_TABLE[] = {{G_COUNTER, F_counter}, {G_NEST, F_nest}, {G_WHERE, F_where}, {G_TID, F_tid},
                            {G_ADD, F_add},         {G_KEEP, F_keep}};
const int FN_COUNT = 6;

static int fails;
#define CHECK(name, got, want)                                                                        \
    do {                                                                                              \
        uint64_t g_ = (got), w_ = (want);                                                             \
        printf("%-36s %s got %#llx want %#llx\n", name, g_ == w_ ? "ok  " : "FAIL", g_, w_);         \
        fails += g_ != w_;                                                                            \
    } while (0)
#define CHECK_STR(name, got, want)                                                                    \
    do {                                                                                              \
        const char *g_ = (got), *w_ = (want);                                                         \
        int ok_ = g_ && !strcmp(g_, w_);                                                              \
        printf("%-36s %s got \"%s\" want \"%s\"\n", name, ok_ ? "ok  " : "FAIL", g_ ? g_ : "(null)", w_); \
        fails += !ok_;                                                                                \
    } while (0)

static const char *run(CPU *c, uint32_t L, const char *code) {
    static char out[256];
    uint32_t st = LUA(c, "luaL_loadstring", L, gstr(code));
    if (!st) st = LUA(c, "lua_pcall", L, 0, 1, 0);
    uint32_t s = LUA(c, "lua_tolstring", L, -1, 0);
    snprintf(out, sizeof out, "%s%s", st ? "error: " : "", s ? (const char *)P(s) : "(not a string)");
    LUA(c, "lua_settop", L, -2);
    return out;
}

static void setglobal_fn(CPU *c, uint32_t L, const char *name, uint32_t fn) {
    LUA(c, "lua_pushcclosure", L, fn, 0);
    LUA(c, "lua_setfield", L, GLOBALS, gstr(name));
}

// ---- devkit (slice 1a) unit helpers: the registry, the ring, the preload ----

static uint64_t host_tid(void) {
    uint64_t t = 0;
    pthread_threadid_np(NULL, &t);
    return t;
}

typedef struct {
    int n;
    uint64_t id, seq, thread, tid0, lastid;
    lua_State *L, *lastL;
    int64_t created_us;
} reg_cap;
static int cap_states_cb(const devkit_state *s, void *ud) {
    reg_cap *r = ud;
    if (!r->n) {
        r->id = s->id, r->seq = s->seq, r->thread = s->thread, r->L = s->L, r->created_us = s->created_us;
        r->tid0 = host_tid();
    }
    r->lastL = s->L, r->lastid = s->id;
    r->n++;
    return 0;
}

typedef struct { int n; char first[DEVKIT_MSG_MAX], last[DEVKIT_MSG_MAX]; int64_t t_prev; uint64_t thread0; int bad; }
    ring_cap;
static int cap_ring_cb(const devkit_ring_entry *e, void *ud) {
    ring_cap *r = ud;
    if (!r->n) {
        strcpy(r->first, e->msg);
        r->thread0 = e->thread;
        r->t_prev = e->t_us;
    } else {
        strcpy(r->last, e->msg);
        if (e->t_us < r->t_prev) r->bad++;
        r->t_prev = e->t_us;
    }
    r->n++;
    return 0;
}

typedef struct { lua_State *want; uint64_t tid; int found, n, distinct; uint64_t seen[8]; } worker_reg;
static int worker_registry_cb(const devkit_state *s, void *ud) {
    worker_reg *w = ud;
    w->n++;
    if (s->L == w->want && s->thread == w->tid) w->found = 1;
    int known = 0;
    for (int i = 0; i < w->distinct; i++)
        if (w->seen[i] == s->thread) known = 1;
    if (!known && w->distinct < 8) w->seen[w->distinct++] = s->thread;
    return 0;
}

// NOITAFORGE_DEV unset: the devkit is inert -- no noitaforge_dev, the host globals still there.
// Forked before the first state is created: the gate is read once per process, so the child has
// to read the (unset) env itself.
static int devkit_off(CPU *c) {
    fflush(stdout);
    pid_t pid = fork();
    if (!pid) {
        unsetenv("NOITAFORGE_DEV");
        uint32_t L = LUA(c, "luaL_newstate");
        LUA(c, "luaL_openlibs", L);
        const char *r = run(c, L, "return type(noitaforge_telemetry)..'/'..type(noitaforge_dev)");
        // The A5 hook is gated too: no session, no hook, no registry handle.
        devkit_session *hs = devkit_inspect_begin((lua_State *)P(L));
        int hook_off = hs == NULL && lua_gethook((lua_State *)P(L)) == NULL;
        if (hs) devkit_inspect_end(hs);
        _exit(strcmp(r, "function/nil") || !hook_off ? 1 : 0);
    }
    int status;
    waitpid(pid, &status, 0);
    return WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
}

static void *second_thread(void *p) {
    uint32_t *out = p;
    CPU c = {.fpu_cw = 0x27f};
    rt_thread_init(&c);
    uint32_t L = LUA(&c, "luaL_newstate");
    setglobal_fn(&c, L, "tid", G_TID);
    out[0] = (uint32_t)atoi(run(&c, L, "return tid()"));
    out[1] = rd32(c.fs_base + TEB_TID);
    // devkit A1: the worker-thread state is registered beside the main one, with its own tid
    worker_reg w = {(lua_State *)P(L), host_tid(), 0, 0, 0, {0}};
    devkit_states(worker_registry_cb, &w);
    out[2] = (uint32_t)w.found;
    out[3] = (uint32_t)w.distinct;
    LUA(&c, "lua_close", L);
    return NULL;
}

// devkit A5: a worker state that keeps running bytecode (a guest call per loop iteration) while
// the main thread inspects it over the hook. The hook itself runs on this thread.
typedef struct {
    lua_State *L;
    CPU c;
    _Atomic int ready, go;
    int rc, progress, hook_after;
} hook_run;

static void *hook_thread(void *p) {
    hook_run *h = p;
    rt_thread_init(&h->c);
    uint32_t L = LUA(&h->c, "luaL_newstate");
    LUA(&h->c, "luaL_openlibs", L);
    setglobal_fn(&h->c, L, "keepgoing", G_KEEP);
    h->L = (lua_State *)P(L);
    atomic_store(&h->ready, 1);
    while (!atomic_load(&h->go)) sched_yield();
    uint32_t st = LUA(&h->c, "luaL_loadstring", L, gstr(
        "jit.off() local n = 0 while keepgoing() do n = n + 1 "
        "if n % 40 == 0 then pcall(function() error('boom') end) end end return n"));
    if (!st) st = LUA(&h->c, "lua_pcall", L, 0, 1, 0);
    h->rc = (int)st;
    h->progress = (int)LUA(&h->c, "lua_tointeger", L, -1);
    LUA(&h->c, "lua_settop", L, 0);
    // The session is over by now; a little more bytecode lets the hook reach an idle boundary
    // and remove itself before we look.
    run(&h->c, L, "jit.off() local x = 0 for i = 1, 10000 do x = x + i end return x");
    h->hook_after = lua_gethook(h->L) != NULL;
    LUA(&h->c, "lua_close", L);
    return NULL;
}

static const uint8_t PATCH[10] = {0xc7, 0x05, 0, 0, 0, 0, 0, 0, 0, 0};  // mov dword ptr [0], 0

static int sandboxed(CPU *c, const char *thunk, const char *code, int patch_before_openlibs) {
    fflush(stdout);
    pid_t pid = fork();
    if (!pid) {
        uint32_t L = LUA(c, "luaL_newstate");
        if (patch_before_openlibs) memcpy(P(rt_thunk("lua51.dll", thunk)), PATCH, 10);
        LUA(c, "luaL_openlibs", L);
        memcpy(P(rt_thunk("lua51.dll", thunk)), PATCH, 10);
        const char *r = run(c, L, code);
        _exit(strcmp(r, "ok") ? 1 : 0);
    }
    int status;
    waitpid(pid, &status, 0);
    return WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
}

// Load a settings file the way the game does: luaL_loadbuffer + call.
// Only this host load path can anchor trust (final re-check BLOCKER 1);
// dofile/loadstring chunks never register, whatever their label.
static int load_settings_file(CPU *c, uint32_t L, const char *path) {
    FILE *f = fopen(path, "rb");
    if (!f) return -1;
    static char content[16384];
    size_t n = fread(content, 1, sizeof content - 1, f);
    fclose(f);
    content[n] = 0;
    uint32_t st = LUA(c, "luaL_loadbuffer", L, gstr(content), (uint32_t)n, gstr(path));
    if (st) return (int)st;
    LUA(c, "lua_call", L, 0, 0);
    return 0;
}

// Engines trust lifecycle (PR re-review BLOCKER 1): canonical-source
// registration, invocation-scoped authorization, close revocation.
// Forked: the trusted-state globals are process-wide, like devkit_off.
static int engines_trust(CPU *c) {
    fflush(stdout);
    pid_t pid = fork();
    if (!pid) {
        int bad = 0;
        char tmpl[] = "/tmp/nftrustXXXXXX";
        if (!mkdtemp(tmpl)) _exit(2);
        char dir[512], path[700], code[900];
        const char *settings =
            "function ModSettingsGui(gui, in_main_menu)\n"
            "    local ok, msg = noitaforge_request_engine(\"audio\", \"fmod\")\n"
            "    return tostring(ok) .. \"/\" .. tostring(msg)\n"
            "end\n"
            "engines_trust_ok = noitaforge_engines_trust()\n";
        const char *mods[2] = {"noitaforge_engines", "evileng"};
        for (int i = 0; i < 2; i++) {
            snprintf(dir, sizeof dir, "%s/mods/%s", tmpl, mods[i]);
            mkdir(tmpl, 0755);
            char mdir[600];
            snprintf(mdir, sizeof mdir, "%s/mods", tmpl);
            mkdir(mdir, 0755);
            mkdir(dir, 0755);
            snprintf(path, sizeof path, "%s/settings.lua", dir);
            FILE *f = fopen(path, "w");
            if (!f) _exit(2);
            fputs(settings, f);
            fclose(f);
        }
        setenv("NOITAFORGE_GAME_DIR", tmpl, 1);
        setenv("HOME", tmpl, 1);
        unsetenv("NOITAFORGE_ENGINES_WRITE");
        unsetenv("NOITAFORGE_FMODPROBE");
        unsetenv("NOITAFORGE_PIPELINE");
        unsetenv("NOITAFORGE_FMOD");
        uint32_t L = LUA(c, "luaL_newstate");
        LUA(c, "luaL_openlibs", L);
        // direct call before any registration: rejected
        if (strcmp(run(c, L, "local ok, msg = noitaforge_request_engine(\"audio\", \"fmod\") "
                             "return tostring(ok) .. \"/\" .. tostring(msg)"),
                   "false/untrusted settings context"))
            bad = 1;
        // register from the deployed settings chunk, host-loaded via loadbuffer
        snprintf(path, sizeof path, "%s/mods/noitaforge_engines/settings.lua", tmpl);
        if (load_settings_file(c, L, path)) bad = 1;
        if (strcmp(run(c, L, "return tostring(engines_trust_ok)"), "true")) bad = 1;
        // same-state unrelated caller: still rejected (invocation-scoped)
        if (strcmp(run(c, L, "local ok, msg = noitaforge_request_engine(\"audio\", \"fmod\") "
                             "return tostring(ok) .. \"/\" .. tostring(msg)"),
                   "false/untrusted settings context"))
            bad = 1;
        // inside the registered ModSettingsGui: authorized (passes the
        // trust gate; outcome depends on helper availability in this env)
        const char *r = run(c, L, "old_gui = ModSettingsGui return ModSettingsGui(nil)");
        if (!strcmp(r, "false/untrusted settings context")) bad = 1;
        // same-state reload re-registers: prior ref released, the old
        // callback function no longer authorizes, the new one does
        if (load_settings_file(c, L, path)) bad = 1;
        if (strcmp(run(c, L, "return tostring(engines_trust_ok)"), "true")) bad = 1;
        if (strcmp(run(c, L, "return old_gui(nil)"), "false/untrusted settings context")) bad = 1;
        r = run(c, L, "return ModSettingsGui(nil)");
        if (!strcmp(r, "false/untrusted settings context")) bad = 1;
        // close revokes before teardown; a fresh state starts unauthorized
        LUA(c, "lua_close", L);
        uint32_t L2 = LUA(c, "luaL_newstate");
        LUA(c, "luaL_openlibs", L2);
        if (strcmp(run(c, L2, "local ok, msg = noitaforge_request_engine(\"audio\", \"fmod\") "
                              "return tostring(ok) .. \"/\" .. tostring(msg)"),
                   "false/untrusted settings context"))
            bad = 1;
        // evil copy in another mod dir: canonical mismatch at registration
        snprintf(path, sizeof path, "%s/mods/evileng/settings.lua", tmpl);
        if (load_settings_file(c, L2, path)) bad = 1;
        if (strcmp(run(c, L2, "return tostring(engines_trust_ok)"), "false")) bad = 1;
        if (strcmp(run(c, L2, "return ModSettingsGui(nil)"), "false/untrusted settings context")) bad = 1;
        // forged exact deployed label via loadstring: label canonicalizes
        // to the deployed path, but the chunk was never host-loaded, so
        // registration must reject and its callback must not authorize.
        snprintf(code, sizeof code,
                 "local f = loadstring(\"function ModSettingsGui(g) "
                 "local ok, msg = noitaforge_request_engine('audio', 'fmod') "
                 "return tostring(ok) .. '/' .. tostring(msg) end "
                 "return noitaforge_engines_trust()\", \"@%s/mods/noitaforge_engines/settings.lua\") "
                 "return tostring(f())", tmpl);
        if (strcmp(run(c, L2, code), "false")) bad = 1;
        if (strcmp(run(c, L2, "return ModSettingsGui(nil)"), "false/untrusted settings context")) bad = 1;
        if (strcmp(run(c, L2, "local ok, msg = noitaforge_request_engine(\"audio\", \"fmod\") "
                              "return tostring(ok) .. \"/\" .. tostring(msg)"),
                   "false/untrusted settings context"))
            bad = 1;
        LUA(c, "lua_close", L2);
        char cmd[700];
        snprintf(cmd, sizeof cmd, "rm -rf %s", tmpl);
        if (system(cmd)) bad = 1;
        _exit(bad ? 1 : 0);
    }
    int status;
    waitpid(pid, &status, 0);
    return WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
}

int main(void) {
    rt_init();
    CPU c = {.fpu_cw = 0x27f};
    rt_thread_init(&c);

    // devkit A3 gate: default off. Forked before the first state exists: the gate is read once
    // per process, so the child reads the (unset) env itself.
    CHECK("devkit: off by default", devkit_off(&c), 0);
    setenv("NOITAFORGE_DEV", "1", 1);

    uint32_t L = LUA(&c, "luaL_newstate");
    CHECK("newstate: L in the guest heap", L >= HEAP_LO && L < HEAP_HI, 1);
    LUA(&c, "luaL_openlibs", L);
    CHECK_STR("openlibs: all libraries",
              run(&c, L, "return type(print)..type(table.insert)..type(string.format)..type(math.sin)..type(io.open)"
                         "..type(os.time)..type(require)..type(debug.traceback)..type(bit.band)..type(jit.status)"
                         "..type(require('ffi').new)..type(package.loaded.string)"),
              "functionfunctionfunctionfunctionfunctionfunctionfunctionfunctionfunctionfunctionfunctiontable");
    CHECK_STR("openlibs: io and os work", run(&c, L, "io.write('') return type(os.time())"), "number");
    CHECK_STR("openlibs: jit on", run(&c, L, "return tostring(jit.status()) .. ' ' .. jit.arch"), "true arm64");

    // devkit A1: the registry tracks this state with id, creating thread and creation sequence
    reg_cap rc = {0};
    devkit_states(cap_states_cb, &rc);
    CHECK("registry: newstate registers the state",
          rc.n == 1 && rc.L == (lua_State *)P(L) && rc.id == 1 && rc.seq == 1 && rc.thread == rc.tid0 &&
              rc.created_us > 0,
          1);

    uint32_t L2 = LUA(&c, "luaL_newstate");
    static const char *LIBS[][2] = {{"", "luaopen_base"}, {"table", "luaopen_table"}, {"string", "luaopen_string"},
                                    {"math", "luaopen_math"}, {"bit", "luaopen_bit"}, {"jit", "luaopen_jit"}};
    for (int i = 0; i < 6; i++) {
        LUA(&c, "lua_pushcclosure", L2, rt_thunk("lua51.dll", LIBS[i][1]), 0);
        LUA(&c, "lua_pushstring", L2, gstr(LIBS[i][0]));
        LUA(&c, "lua_call", L2, 1, 0);
    }
    CHECK_STR("luaopen_* thunks via lua_call",
              run(&c, L2, "return type(print)..type(table.insert)..type(string.format)..type(math.sin)..type(bit.bxor)"
                          "..type(jit.on)..type(io)..type(os)"),
              "functionfunctionfunctionfunctionfunctionfunctionnilnil");
    // devkit A3 on the second init path: the luaopen_base opener injects the dev table too
    CHECK_STR("preload: luaopen_base path injects noitaforge_dev", run(&c, L2, "return type(noitaforge_dev)"),
              "table");
    reg_cap rc2 = {0};
    CHECK("registry: two live states, distinct ids",
          devkit_states(cap_states_cb, &rc2) == 2 && rc2.lastL == (lua_State *)P(L2) && rc2.lastid == rc.id + 1, 1);
    LUA(&c, "lua_close", L2);
    reg_cap rc2b = {0};
    CHECK("registry: close unregisters", devkit_states(cap_states_cb, &rc2b) == 1 && rc2b.lastL == (lua_State *)P(L),
          1);

    LUA(&c, "lua_pushinteger", L, 10);
    LUA(&c, "lua_pushinteger", L, 5);
    LUA(&c, "lua_pushcclosure", L, G_COUNTER, 2);
    LUA(&c, "lua_setfield", L, GLOBALS, gstr("counter"));
    CHECK_STR("closure: upvalues", run(&c, L, "counter(); counter(); return counter()"), "25");
    CHECK("closure: stack balanced", LUA(&c, "lua_gettop", L), 0);

    setglobal_fn(&c, L, "nest", G_NEST);
    uint32_t esp = c.esp;
    c.ebx = 0x1234;
    CHECK_STR("errors: nested lua_pcall", run(&c, L, "return nest(3)"), "boom<1<2<3");
    CHECK("errors: level 1 state restored", NEST_OK[1], 1);
    CHECK("errors: level 2 state restored", NEST_OK[2], 1);
    CHECK("errors: level 3 state restored", NEST_OK[3], 1);
    CHECK("errors: outer ebx/esp/SEH", c.ebx == 0x1234 && c.esp == esp && rd32(c.fs_base) == 0xffffffff, 1);
    CHECK_STR("errors: Lua pcall of guest code", run(&c, L, "local ok, e = pcall(nest, 0) return tostring(ok) .. e"), "falseboom");
    CHECK("errors: ebx/esp/SEH after Lua pcall", c.ebx == 0x1234 && c.esp == esp && rd32(c.fs_base) == 0xffffffff, 1);
    CHECK_STR("errors: Lua error in lua_pcall", run(&c, L, "error('x', 0)"), "error: x");

    uint32_t u = LUA(&c, "lua_newuserdata", L, 16);
    CHECK("userdata: in the guest heap", u >= HEAP_LO && u < HEAP_HI, 1);
    wr32(u, 0x12345678);
    CHECK("userdata: touserdata", LUA(&c, "lua_touserdata", L, -1), u);
    CHECK("userdata: topointer", LUA(&c, "lua_topointer", L, -1), u);
    LUA(&c, "lua_setfield", L, GLOBALS, gstr("ud"));
    LUA(&c, "luaL_loadstring", L, gstr("return ud"));
    LUA(&c, "lua_pcall", L, 0, 1, 0);
    CHECK("userdata: through Lua", LUA(&c, "lua_touserdata", L, -1) == u && rd32(u) == 0x12345678, 1);
    LUA(&c, "lua_settop", L, 0);
    LUA(&c, "lua_pushlightuserdata", L, 0x1234);
    CHECK("light userdata: type", LUA(&c, "lua_type", L, -1), 2);
    CHECK("light userdata: touserdata", LUA(&c, "lua_touserdata", L, -1), 0x1234);
    CHECK("light userdata: topointer", LUA(&c, "lua_topointer", L, -1), 0x1234);
    LUA(&c, "lua_settop", L, 0);

    LUA(&c, "lua_createtable", L, 0, 0);
    uint32_t t = LUA(&c, "lua_topointer", L, -1);
    uint32_t ref = LUA(&c, "luaL_ref", L, REGISTRY);
    CHECK("luaL_ref: stack popped", LUA(&c, "lua_gettop", L), 0);
    LUA(&c, "lua_rawgeti", L, REGISTRY, ref);
    CHECK("luaL_ref: rawgeti gives it back", LUA(&c, "lua_topointer", L, -1) == t && t >= HEAP_LO, 1);
    LUA(&c, "luaL_unref", L, REGISTRY, ref);
    LUA(&c, "lua_settop", L, 0);

    LUA(&c, "lua_pushnumber", L, dlo(2.5), dhi(2.5));
    int top = c.st_top;
    LUA(&c, "lua_tonumber", L, -1);
    CHECK("tonumber: pushed st0", c.st_top, (top - 1) & 7);
    CHECK("tonumber: value", c.st[c.st_top] == 2.5, 1);
    st_pop(&c);
    static const struct { double v; uint32_t want; } TOINT[] = {
        {3.9, 4}, {-3.9, 0xfffffffc}, {2.5, 2}, {3.5, 4}, {4285371212.0, 0xff6d934c}, {1e10, 0x540be400}};
    for (int i = 0; i < 6; i++) {
        LUA(&c, "lua_pushnumber", L, dlo(TOINT[i].v), dhi(TOINT[i].v));
        CHECK("tointeger", LUA(&c, "lua_tointeger", L, -1), TOINT[i].want);
    }
    LUA(&c, "lua_pushstring", L, gstr("42"));
    CHECK("tointeger: string", LUA(&c, "lua_tointeger", L, -1), 42);
    setglobal_fn(&c, L, "add", G_ADD);
    CHECK_STR("guest add via st0", run(&c, L, "return add(1.25, 2)"), "3.25");
    LUA(&c, "lua_settop", L, 0);

    LUA(&c, "lua_pushlstring", L, gstr("abcdef"), 3);
    uint32_t len = heap_alloc(4), s = LUA(&c, "lua_tolstring", L, -1, len);
    CHECK_STR("tolstring", (const char *)P(s), "abc");
    CHECK("tolstring: len", rd32(len), 3);
    CHECK("tolstring: in guest memory", s >= HEAP_LO && s < HEAP_HI, 1);
    CHECK_STR("typename", (const char *)P(LUA(&c, "lua_typename", L, 3)), "number");
    s = LUA(&c, "lua_pushfstring", L, gstr("%s:%d %f %c%%"), gstr("src"), 42, dlo(0.5), dhi(0.5), 'x');
    CHECK_STR("pushfstring", (const char *)P(s), "src:42 0.5 x%");
    setglobal_fn(&c, L, "where", G_WHERE);
    uint32_t chunk = gstr("local x = 1\n\nlocal r = where() return r");
    LUA(&c, "luaL_loadbufferx", L, chunk, (uint32_t)strlen((char *)P(chunk)), gstr("=test"), 0);
    LUA(&c, "lua_pcall", L, 0, 1, 0);
    CHECK_STR("getstack/getinfo", (const char *)P(LUA(&c, "lua_tolstring", L, -1, 0)), "1 main test:3");
    LUA(&c, "lua_settop", L, 0);

    struct timespec t0, t1;
    clock_gettime(CLOCK_MONOTONIC, &t0);
    CHECK_STR("jit: hot loop", run(&c, L, "local s = 0 for i = 1, 1e8 do s = s + i % 7 end return s"), "299999997");
    clock_gettime(CLOCK_MONOTONIC, &t1);
    double ns = ((t1.tv_sec - t0.tv_sec) * 1e9 + (t1.tv_nsec - t0.tv_nsec)) / 1e8;
    CHECK_STR("jit: traces compiled", run(&c, L, "return tostring(require('jit.util').traceinfo(1) ~= nil)"), "true");
    CHECK("jit: < 5 ns per iteration", ns < 5, 1);
    printf("jit: %.2f ns per loop iteration\n", ns);
    clock_gettime(CLOCK_MONOTONIC, &t0);
    CHECK_STR("jit: hot loop calling guest code", run(&c, L, "local s = 0 for i = 1, 1e6 do s = add(s, 1) end return s"), "1000000");
    clock_gettime(CLOCK_MONOTONIC, &t1);
    printf("guest call: %.1f ns per call\n", ((t1.tv_sec - t0.tv_sec) * 1e9 + (t1.tv_nsec - t0.tv_nsec)) / 1e6);

    // devkit A2: the ring beside the single buffer. The buffer sdl2.c's count_frame reads
    // (lua_telemetry) keeps its exact contract: latest message, 256 bytes, same lock.
    run(&c, L, "noitaforge_telemetry('single-buffer-check')");
    char tel[256];
    lua_telemetry(tel, sizeof tel);
    CHECK_STR("telemetry: single buffer still serves count_frame", tel, "single-buffer-check");
    run(&c, L, "noitaforge_telemetry('ring-a')");
    run(&c, L, "noitaforge_telemetry('ring-b')");
    ring_cap rg = {0};
    int ring_n = devkit_telemetry(cap_ring_cb, &rg);
    CHECK("ring: pushes land in order, timestamps monotone, writer tid recorded",
          ring_n == 3 && !strcmp(rg.first, "single-buffer-check") && !strcmp(rg.last, "ring-b") && !rg.bad &&
              rg.thread0 == host_tid(),
          1);
    run(&c, L, "for i = 1, 260 do noitaforge_telemetry('m' .. i) end");
    ring_cap rg2 = {0};
    int ring_n2 = devkit_telemetry(cap_ring_cb, &rg2);
    CHECK("ring: wraps at 256, dropping the oldest",
          ring_n2 == 256 && !strcmp(rg2.first, "m5") && !strcmp(rg2.last, "m260") && !rg2.bad, 1);

    // devkit A3: the preload -- host C closures only, read-only, on every state
    CHECK_STR("preload: noitaforge_dev on the openlibs path", run(&c, L, "return type(noitaforge_dev)"), "table");
    CHECK_STR("preload: the four entry points",
              run(&c, L,
                  "return type(noitaforge_dev.states)..type(noitaforge_dev.telemetry).."
                  "type(noitaforge_dev.stack)..type(noitaforge_dev.globals)"),
              "functionfunctionfunctionfunction");
    // Writes are silently dropped, not errors: a metamethod error raised inside game C++ frames
    // longjmps over destructors (live: MSVCR120 _purecall, a call to a bogus guest address).
    CHECK_STR("preload: writing a new key is ignored",
              run(&c, L, "noitaforge_dev.injected = 1 return tostring(noitaforge_dev.injected)"), "nil");
    CHECK_STR("preload: overwriting a key is ignored",
              run(&c, L, "noitaforge_dev.states = nil return type(noitaforge_dev.states)"), "function");
    CHECK_STR("preload: the payload is not reachable through getmetatable",
              run(&c, L, "local mt = getmetatable(noitaforge_dev) return type(mt) .. '/' .. type(mt and mt.__index)"),
              "table/function");
    CHECK_STR("preload: states() lists the live states",
              run(&c, L,
                  "local n, cur = 0, 0 for _, s in ipairs(noitaforge_dev.states()) do n = n + 1 "
                  "if s.current then cur = cur + 1 end end return tostring(n) .. '/' .. tostring(cur)"),
              "1/1");
    CHECK_STR("preload: telemetry() mirrors the ring",
              run(&c, L, "local t = noitaforge_dev.telemetry() return #t .. '/' .. t[#t].msg"), "256/m260");
    CHECK_STR("preload: stack() walks the calling state",
              run(&c, L,
                  "local s = noitaforge_dev.stack() return tostring(#s >= 2 and s[1].level == 0 "
                  "and s[#s].source ~= nil)"),
              "true");
    CHECK_STR("preload: globals() maps name to typename",
              run(&c, L,
                  "local g = noitaforge_dev.globals() return tostring(g.table) .. "
                  "'/' .. tostring(g.noitaforge_telemetry) .. '/' .. tostring(g.no_such_global)"),
              "table/function/nil");

    // devkit A5 stage 1: the inspect hook. On the main state the hook is installed, left in place
    // by end(), and removes itself at the next bytecode boundary once the session is over.
    {
        lua_State *HL = (lua_State *)P(L);
        devkit_session *sess = devkit_inspect_begin(HL);
        CHECK("hook: begin installs a count hook", sess != NULL && lua_gethook(HL) != NULL, 1);
        devkit_inspect_end(sess);
        CHECK("hook: end leaves it for the next bytecode boundary", lua_gethook(HL) != NULL, 1);
        run(&c, L, "jit.off() local x = 0 for i = 1, 5000 do x = x + i end return x");
        CHECK("hook: removes itself once the session is over", lua_gethook(HL) == NULL, 1);
        run(&c, L, "jit.on()");
        uint64_t hcalls = 0, hdrift = 0;
        devkit_hook_stats(HL, &hcalls, &hdrift);
        CHECK("hook: fired on the main state, stack balanced", hcalls > 0 && hdrift == 0, 1);
    }

    // ...and on a live worker state: the requests are answered by the hook on that state's own
    // thread while a nested-pcall loop keeps running.
    {
        hook_run h = {0};
        pthread_t th;
        pthread_create(&th, NULL, hook_thread, &h);
        while (!atomic_load(&h.ready)) sched_yield();
        devkit_session *sess = devkit_inspect_begin(h.L);  // state idle: install on its own thread
        CHECK("hook: session attaches to a worker state", sess != NULL, 1);
        KEEP_GOING = 1;
        atomic_store(&h.go, 1);
        size_t len = 0;
        const char *err = "?";
        char *st = sess ? devkit_inspect_request(sess, DEVKIT_INSPECT_STACK, &len, &err) : NULL;
        int frames = 0;
        if (st) sscanf(st, "stack %*u %d", &frames);
        // One frame is the normal shape here: the host state is entered straight from the HLE
        // lua_pcall, and LuaJIT's stack walk does not show the bottom C frame.
        CHECK("hook: stack walk answers from the worker", st && frames >= 1 && strchr(st, '\t') != NULL, 1);
        char *gl = sess ? devkit_inspect_request(sess, DEVKIT_INSPECT_GLOBALS, &len, &err) : NULL;
        CHECK("hook: globals dump", gl && strstr(gl, "print\tfunction") != NULL, 1);
        char *rg = sess ? devkit_inspect_request(sess, DEVKIT_INSPECT_REGISTRY, &len, &err) : NULL;
        CHECK("hook: registry peek", rg && strstr(rg, "_LOADED") != NULL, 1);
        uint64_t hcalls = 0, hdrift = 0;
        devkit_hook_stats(h.L, &hcalls, &hdrift);
        CHECK("hook: fired on the worker, stack balanced under nested pcall", hcalls > 0 && hdrift == 0, 1);
        devkit_inspect_end(sess);
        KEEP_GOING = 0;
        pthread_join(th, NULL);
        CHECK("hook: inspected chunk finished cleanly", h.rc == 0 && h.progress > 0, 1);
        CHECK("hook: removed itself after the session", h.hook_after, 0);
        free(st);
        free(gl);
        free(rg);
    }

    // Overhead probe (a number, not a pass/fail check): the same interpreted workload with and
    // without an inspect session. The session pauses the JIT, so both measured runs are pure
    // bytecode; the difference is the count hook's cost plus the dispatch change.
    {
        struct timespec a0, a1, b0, b1;
        run(&c, L, "jit.off() local s = 0 for i = 1, 20000000 do s = s + i % 7 end return s");
        clock_gettime(CLOCK_MONOTONIC, &a0);
        run(&c, L, "local s = 0 for i = 1, 20000000 do s = s + i % 7 end return s");
        clock_gettime(CLOCK_MONOTONIC, &a1);
        devkit_session *os = devkit_inspect_begin((lua_State *)P(L));
        clock_gettime(CLOCK_MONOTONIC, &b0);
        run(&c, L, "local s = 0 for i = 1, 20000000 do s = s + i % 7 end return s");
        clock_gettime(CLOCK_MONOTONIC, &b1);
        devkit_inspect_end(os);
        run(&c, L, "jit.on()");
        double base = (double)(a1.tv_sec - a0.tv_sec) * 1e3 + (double)(a1.tv_nsec - a0.tv_nsec) / 1e6;
        double held = (double)(b1.tv_sec - b0.tv_sec) * 1e3 + (double)(b1.tv_nsec - b0.tv_nsec) / 1e6;
        printf("hook overhead: %.1f ms interpreted without hook, %.1f ms with a session (%.2fx)\n", base, held,
               base > 0 ? held / base : 0);
    }

    pthread_t th;
    uint32_t out[4];
    pthread_create(&th, NULL, second_thread, out);
    pthread_join(th, NULL);
    CHECK("thread: guest code on its own CPU", out[0] == out[1] && out[0] != rd32(c.fs_base + TEB_TID), 1);
    CHECK("registry: worker-thread state registered with its own tid", out[2], 1);
    CHECK("registry: main and worker threads both tracked", out[3] >= 2, 1);

    CHECK("sandbox: unpatched os.time", sandboxed(&c, "luaL_openlibs", "os.time() return 'ok'", 0), 0);
    CHECK("sandbox: os.time while patched", sandboxed(&c, "luaopen_os", "os.time() return 'ok'", 0), 10);
    CHECK("sandbox: file method while patched", sandboxed(&c, "luaopen_io", "io.stdout:write('') return 'ok'", 0), 10);
    CHECK("sandbox: require while patched", sandboxed(&c, "luaopen_package", "require('string') return 'ok'", 0), 10);
    CHECK("sandbox: other libs unaffected", sandboxed(&c, "luaopen_os", "string.format('') io.write('') return 'ok'", 0), 0);
    CHECK("sandbox: luaL_openlibs while patched", sandboxed(&c, "luaL_openlibs", "return 'ok'", 1), 10);
    CHECK("sandbox: dev table present with unpatched libs",
          sandboxed(&c, "luaL_openlibs", "if type(noitaforge_dev) ~= 'table' then return 'nodev' end return 'ok'", 0),
          0);
    CHECK("sandbox: dev table survives a patched lib",
          sandboxed(&c, "luaopen_os",
                   "if type(noitaforge_dev) ~= 'table' then return 'nodev' end os.time() return 'ok'", 0),
          10);

    CHECK("engines trust: canonical + invocation scope + close revoke", engines_trust(&c), 0);

    LUA(&c, "lua_close", L);
    reg_cap rc3 = {0};
    CHECK("registry: empty after the last close", devkit_states(cap_states_cb, &rc3), 0);
    printf("%s\n", fails ? "FAILED" : "all ok");
    return fails != 0;
}
