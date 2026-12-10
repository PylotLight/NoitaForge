// devkit.c — mod/dev kit, slice 1a (docs/MOD-KIT.md A1-A4). One file, four pieces:
//   A1 state registry: every host lua_State the bridge creates (luaL_newstate) and destroys
//      (lua_close) is tracked in a lock-protected table with id, creating thread id and
//      creation sequence; devkit_states() walks it.
//   A2 telemetry ring: a lock-protected ring of {timestamp, thread id, message} beside the
//      single-buffer TELEMETRY contract in lua51.c (which sdl2.c's count_frame keeps reading
//      unchanged). Fed by the same noitaforge_telemetry calls; the [fps] line behavior is
//      untouched.
//   A3 dev preload: with NOITAFORGE_DEV=1, add_telemetry() injects a read-only noitaforge_dev
//      table into every state (both init paths) — host C closures only, nothing in the game's
//      mods dir, nothing that weakens the sandbox.
//   A4 console server: one thread owning a Unix domain socket at
//      ~/Library/Application Support/noitaforge/dev.sock, serving ring dumps and the state
//      list. It reads lock-protected host memory only, never a lua_State directly.
// Every entry point is a no-op unless NOITAFORGE_DEV=1 (read once per process, default off).
#include <errno.h>
#include <os/lock.h>
#include <pthread.h>
#include <stdarg.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

#include "lauxlib.h"
#include "lua.h"

#include "devkit.h"

static int dev_on(void) {  // the one gate, read once: NOITAFORGE_DEV set and not "0"
    static int on = -1;
    if (on < 0) {
        const char *v = getenv("NOITAFORGE_DEV");
        on = v && *v && strcmp(v, "0");
    }
    return on;
}

static uint64_t host_tid(void) {
    uint64_t tid = 0;
    if (pthread_threadid_np(NULL, &tid)) return (uint64_t)(uintptr_t)pthread_self();
    return tid;
}

static int64_t now_us(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000000 + ts.tv_nsec / 1000;
}

// ---------------------------------------------------------------- A1: state registry

static os_unfair_lock STATES_LOCK = OS_UNFAIR_LOCK_INIT;
static devkit_state STATES[DEVKIT_MAX_STATES];
static int NSTATES;
static uint64_t NEXT_SEQ;  // under STATES_LOCK; ids are never reused, so id == seq

void devkit_state_register(lua_State *L) {
    if (!dev_on() || !L) return;
    os_unfair_lock_lock(&STATES_LOCK);
    if (NSTATES >= DEVKIT_MAX_STATES) {  // never reached in practice; say so rather than drop silently
        static int warned;
        if (!warned) {
            warned = 1;
            fprintf(stderr, "devkit: state registry full (%d), new states untracked\n", DEVKIT_MAX_STATES);
        }
        os_unfair_lock_unlock(&STATES_LOCK);
        return;
    }
    devkit_state *s = &STATES[NSTATES++];
    *s = (devkit_state){.L = L, .id = NEXT_SEQ + 1, .seq = NEXT_SEQ + 1, .thread = host_tid(), .created_us = now_us()};
    NEXT_SEQ++;
    os_unfair_lock_unlock(&STATES_LOCK);
}

void devkit_state_unregister(lua_State *L) {
    if (!dev_on() || !L) return;
    os_unfair_lock_lock(&STATES_LOCK);
    for (int i = 0; i < NSTATES; i++) {
        if (STATES[i].L == L) {
            memmove(&STATES[i], &STATES[i + 1], (size_t)(NSTATES - i - 1) * sizeof *STATES);
            NSTATES--;
            break;
        }
    }
    os_unfair_lock_unlock(&STATES_LOCK);
}

uint64_t devkit_state_id(lua_State *L) {
    if (!dev_on() || !L) return 0;
    os_unfair_lock_lock(&STATES_LOCK);
    uint64_t id = 0;
    for (int i = 0; i < NSTATES; i++)
        if (STATES[i].L == L) {
            id = STATES[i].id;
            break;
        }
    os_unfair_lock_unlock(&STATES_LOCK);
    return id;
}

int devkit_states(devkit_state_fn fn, void *ud) {
    if (!dev_on() || !fn) return 0;
    // Snapshot under the lock, then walk the copy: callbacks may allocate Lua memory (the
    // noitaforge_dev closures build tables), and a GC finalizer that re-enters the devkit must
    // never deadlock on the non-recursive lock. The callback must still not retain the entry.
    devkit_state snap[DEVKIT_MAX_STATES];
    int n;
    os_unfair_lock_lock(&STATES_LOCK);
    n = NSTATES;
    memcpy(snap, STATES, (size_t)n * sizeof *snap);
    os_unfair_lock_unlock(&STATES_LOCK);
    for (int i = 0; i < n; i++)
        if (fn(&snap[i], ud)) break;
    return n;
}

// ---------------------------------------------------------------- A2: telemetry ring

static os_unfair_lock RING_LOCK = OS_UNFAIR_LOCK_INIT;
static devkit_ring_entry RING[DEVKIT_RING_N];
static int RING_N, RING_HEAD;  // under RING_LOCK; RING_HEAD is the next write slot

void devkit_telemetry_push(const char *msg) {
    if (!dev_on() || !msg) return;
    os_unfair_lock_lock(&RING_LOCK);
    devkit_ring_entry *e = &RING[RING_HEAD];
    e->t_us = now_us();
    e->thread = host_tid();
    snprintf(e->msg, sizeof e->msg, "%s", msg);
    RING_HEAD = (RING_HEAD + 1) % DEVKIT_RING_N;
    if (RING_N < DEVKIT_RING_N) RING_N++;
    os_unfair_lock_unlock(&RING_LOCK);
}

int devkit_telemetry(devkit_ring_fn fn, void *ud) {
    if (!dev_on() || !fn) return 0;
    // Same snapshot rule as devkit_states: the ring is 256 * ~280 bytes, so heap-copy it rather
    // than hold the lock across a callback that may allocate Lua memory.
    devkit_ring_entry *snap = malloc(DEVKIT_RING_N * sizeof *snap);
    if (!snap) return 0;
    int n;
    os_unfair_lock_lock(&RING_LOCK);
    n = RING_N;
    int first = (RING_HEAD - RING_N + DEVKIT_RING_N) % DEVKIT_RING_N;  // oldest entry
    for (int i = 0; i < n; i++) snap[i] = RING[(first + i) % DEVKIT_RING_N];
    os_unfair_lock_unlock(&RING_LOCK);
    for (int i = 0; i < n; i++)
        if (fn(&snap[i], ud)) break;
    free(snap);
    return n;
}

// ---------------------------------------------------------------- A3: dev preload

// The visible table is a proxy: reads are served by a C __index closure holding the payload as an
// upvalue (so getmetatable cannot reach or mutate the payload), every write hits __newindex.
// __newindex silently drops the write: this table exists in EVERY game state, and a Lua error raised
// from a metamethod longjmps through whatever C++ frames the write came from (observed live as
// skipped destructors -> MSVCR120 _purecall / a call to a bogus guest address). A dev-injected
// global must never raise into game code; read-only means "the write has no effect", not "the game
// crashes". The luatest cases pin the no-op.
static int dev_nowrite(lua_State *L) {
    (void)L;
    return 0;
}
static int dev_index(lua_State *L) {
    lua_pushvalue(L, lua_upvalueindex(1));  // payload
    lua_pushvalue(L, 2);                    // key
    lua_rawget(L, -2);
    return 1;
}

typedef struct {
    lua_State *L;
    int result;  // stack index of the result table
    int i;
} dev_states_ud;

static int fill_states_cb(const devkit_state *s, void *ud) {
    dev_states_ud *u = ud;
    lua_State *L = u->L;
    lua_createtable(L, 0, 5);
    lua_pushinteger(L, (lua_Integer)s->id);
    lua_setfield(L, -2, "id");
    lua_pushinteger(L, (lua_Integer)s->seq);
    lua_setfield(L, -2, "seq");
    lua_pushinteger(L, (lua_Integer)s->thread);
    lua_setfield(L, -2, "thread");
    lua_pushinteger(L, (lua_Integer)(now_us() - s->created_us));
    lua_setfield(L, -2, "age_us");
    lua_pushboolean(L, s->L == L);
    lua_setfield(L, -2, "current");
    lua_rawseti(L, u->result, ++u->i);
    return 0;
}

static int dev_states(lua_State *L) {
    int base = lua_gettop(L);
    lua_createtable(L, 0, 0);
    dev_states_ud u = {L, base + 1, 0};
    devkit_states(fill_states_cb, &u);
    return 1;
}

typedef struct {
    lua_State *L;
    int result;
    int i;
} dev_telemetry_ud;

static int fill_telemetry_cb(const devkit_ring_entry *e, void *ud) {
    dev_telemetry_ud *u = ud;
    lua_State *L = u->L;
    lua_createtable(L, 0, 3);
    lua_pushinteger(L, (lua_Integer)e->t_us);
    lua_setfield(L, -2, "t_us");
    lua_pushinteger(L, (lua_Integer)e->thread);
    lua_setfield(L, -2, "thread");
    lua_pushstring(L, e->msg);
    lua_setfield(L, -2, "msg");
    lua_rawseti(L, u->result, ++u->i);
    return 0;
}

static int dev_telemetry(lua_State *L) {
    int base = lua_gettop(L);
    lua_createtable(L, 0, 0);
    dev_telemetry_ud u = {L, base + 1, 0};
    devkit_telemetry(fill_telemetry_cb, &u);
    return 1;
}

static int dev_stack(lua_State *L) {  // the calling state's own call stack: same thread, own state
    int base = lua_gettop(L);
    lua_createtable(L, 0, 0);
    lua_Debug ar;
    for (int level = 0; level <= 64 && lua_getstack(L, level, &ar); level++) {
        lua_getinfo(L, "nSl", &ar);
        lua_createtable(L, 0, 4);
        lua_pushinteger(L, level);
        lua_setfield(L, -2, "level");
        lua_pushstring(L, ar.source ? ar.source : "?");
        lua_setfield(L, -2, "source");
        lua_pushinteger(L, ar.currentline);
        lua_setfield(L, -2, "line");
        if (ar.name) {
            lua_pushstring(L, ar.name);
            lua_setfield(L, -2, "name");
        }
        lua_rawseti(L, base + 1, level + 1);
    }
    return 1;
}

static int dev_globals(lua_State *L) {  // name -> typename of the calling state's globals
    int base = lua_gettop(L);
    lua_createtable(L, 0, 0);
    lua_pushnil(L);
    while (lua_next(L, LUA_GLOBALSINDEX)) {  // key, value
        if (lua_type(L, -2) == LUA_TSTRING) {
            const char *tn = lua_typename(L, lua_type(L, -1));  // the value is on top
            lua_pushvalue(L, -2);                               // the key again...
            lua_pushstring(L, tn);                              // ...with the typename above it:
            lua_settable(L, base + 1);                          // settable wants key below value
        }
        lua_pop(L, 1);  // value; the key stays on top for the next lua_next
    }
    return 1;
}

void devkit_preload(lua_State *L) {
    if (!dev_on() || !L) return;
    int base = lua_gettop(L);
    lua_createtable(L, 0, 4);  // payload
    lua_pushcfunction(L, dev_states);
    lua_setfield(L, -2, "states");
    lua_pushcfunction(L, dev_telemetry);
    lua_setfield(L, -2, "telemetry");
    lua_pushcfunction(L, dev_stack);
    lua_setfield(L, -2, "stack");
    lua_pushcfunction(L, dev_globals);
    lua_setfield(L, -2, "globals");
    lua_createtable(L, 0, 2);  // metatable: reads via the payload upvalue, writes dropped
    lua_pushcfunction(L, dev_nowrite);
    lua_setfield(L, -2, "__newindex");
    lua_pushvalue(L, base + 1);  // the payload is only reachable as the closure's upvalue...
    lua_pushcclosure(L, dev_index, 1);
    lua_setfield(L, -2, "__index");  // ...never as a field a mod could rawset through getmetatable
    lua_createtable(L, 0, 0);  // the visible proxy
    lua_pushvalue(L, -2);
    lua_setmetatable(L, -2);
    lua_setfield(L, LUA_GLOBALSINDEX, "noitaforge_dev");  // consumes the proxy
    lua_pop(L, 2);  // the payload and the metatable are reachable through the global; drop the copies
}

// ---------------------------------------------------------------- A4: console server
// Plain request/response: one request line ("states\n" / "telemetry\n") per connection, one
// status line ("OK <nbytes>\n" or "ERR <reason>\n") and then exactly nbytes of payload back.
// Payloads are line-based text built from lock-protected host memory only.

static int LISTEN_FD = -1;
static pthread_t SERVER_TH;
static _Atomic int SERVER_STOP;
static _Atomic int CONN_FD = -1;  // the connection being served, so stop() can unblock it
static char SOCK_PATH[4096];

typedef struct {
    char *p;
    size_t n, cap;
} dev_buf;

static void buf_add(dev_buf *b, const char *fmt, ...) {
    char tmp[512];
    va_list ap;
    va_start(ap, fmt);
    int w = vsnprintf(tmp, sizeof tmp, fmt, ap);
    va_end(ap);
    if (w < 0) return;
    if (b->n + (size_t)w + 1 > b->cap) {
        size_t cap = b->cap ? b->cap : 4096;
        while (cap < b->n + (size_t)w + 1) cap *= 2;
        char *np = realloc(b->p, cap);
        if (!np) return;  // dev tool: a truncated response beats a crash
        b->p = np;
        b->cap = cap;
    }
    memcpy(b->p + b->n, tmp, (size_t)w + 1);
    b->n += (size_t)w;
}

static int count_states_cb(const devkit_state *s, void *ud) {
    (void)s;
    int *n = ud;
    (*n)++;
    return 0;
}

static int count_ring_cb(const devkit_ring_entry *e, void *ud) {
    (void)e;
    int *n = ud;
    (*n)++;
    return 0;
}

static int states_fmt_cb(const devkit_state *s, void *ud) {
    dev_buf *b = ud;
    buf_add(b, "id=%llu seq=%llu thread=%llu age_us=%lld ptr=0x%llx\n", (unsigned long long)s->id,
           (unsigned long long)s->seq, (unsigned long long)s->thread, (long long)(now_us() - s->created_us),
           (unsigned long long)(uintptr_t)s->L);
    return 0;
}

static int telemetry_fmt_cb(const devkit_ring_entry *e, void *ud) {
    dev_buf *b = ud;
    char msg[DEVKIT_MSG_MAX];  // framing is line-based: keep newlines out of the payload
    for (size_t i = 0; e->msg[i]; i++) msg[i] = e->msg[i] == '\n' || e->msg[i] == '\r' ? ' ' : e->msg[i];
    msg[strnlen(e->msg, sizeof msg)] = 0;
    buf_add(b, "t_us=%lld thread=%llu msg=%s\n", (long long)e->t_us, (unsigned long long)e->thread, msg);
    return 0;
}

static char *command_payload(const char *cmd, size_t *len) {
    dev_buf entries = {0}, out = {0};
    if (!strcmp(cmd, "states")) {
        int n = 0;
        devkit_states(count_states_cb, &n);  // count first: the header leads
        devkit_states(states_fmt_cb, &entries);
        buf_add(&out, "states %d\n", n);
    } else if (!strcmp(cmd, "telemetry")) {
        int n = 0;
        devkit_telemetry(count_ring_cb, &n);
        devkit_telemetry(telemetry_fmt_cb, &entries);
        buf_add(&out, "telemetry %d\n", n);
    } else {
        return NULL;
    }
    buf_add(&out, "%.*s", (int)entries.n, entries.p ? entries.p : "");
    free(entries.p);
    *len = out.n;
    return out.p;
}

static void send_all(int fd, const char *p, size_t n) {
    while (n) {
        ssize_t w = send(fd, p, n, 0);
        if (w <= 0) {
            if (w < 0 && errno == EINTR) continue;
            return;
        }
        p += (size_t)w;
        n -= (size_t)w;
    }
}

static void serve_conn(int fd) {
    struct timeval tv = {.tv_sec = 2};  // a silent or slow client can never wedge stop()'s join
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);
    char req[4096];
    size_t n = 0;
    for (;;) {  // one request line per connection
        ssize_t r = recv(fd, req + n, sizeof req - 1 - n, 0);
        if (r <= 0 || n == sizeof req - 1) break;
        n += (size_t)r;
        req[n] = 0;
        if (memchr(req, '\n', n)) break;
    }
    req[n] = 0;
    while (n && (req[n - 1] == '\n' || req[n - 1] == '\r')) req[--n] = 0;
    if (!n) return;
    if (!strcmp(req, "states") || !strcmp(req, "telemetry")) {
        size_t len = 0;
        char *payload = command_payload(req, &len);
        char hdr[64];
        int hn = snprintf(hdr, sizeof hdr, "OK %zu\n", len);
        send_all(fd, hdr, (size_t)hn);
        if (len) send_all(fd, payload, len);
        free(payload);
    } else {
        send_all(fd, "ERR unknown command\n", 19);
    }
}

static void *server_thread(void *arg) {
    (void)arg;
    for (;;) {
        int conn = accept(LISTEN_FD, NULL, NULL);
        if (conn < 0) break;  // stopped (shutdown + close) or an error: retire
        if (SERVER_STOP) {
            close(conn);
            break;
        }
        CONN_FD = conn;
        serve_conn(conn);
        CONN_FD = -1;
        close(conn);
    }
    return NULL;
}

static int mkdirs(const char *path) {  // the noitaforge Application Support dir, components and all
    char tmp[4096];
    snprintf(tmp, sizeof tmp, "%s", path);
    for (char *p = tmp + 1; *p; p++) {
        if (*p != '/') continue;
        *p = 0;
        if (mkdir(tmp, 0755) && errno != EEXIST) return -1;
        *p = '/';
    }
    return mkdir(tmp, 0755) && errno != EEXIST ? -1 : 0;
}

void devkit_server_start(void) {
    if (!dev_on()) return;
    const char *home = getenv("HOME");
    snprintf(SOCK_PATH, sizeof SOCK_PATH, "%s/Library/Application Support/noitaforge/dev.sock", home ? home : "");
    struct sockaddr_un addr;
    memset(&addr, 0, sizeof addr);
    addr.sun_family = AF_UNIX;
    if (strlen(SOCK_PATH) >= sizeof addr.sun_path) {  // bind would silently use a truncated path while
        fprintf(stderr, "devkit: socket path too long (%zu >= %zu); console disabled\n", strlen(SOCK_PATH),
                sizeof addr.sun_path);  // unlink() keeps using the full one: never bind a name we can't remove
        return;
    }
    snprintf(addr.sun_path, sizeof addr.sun_path, "%s", SOCK_PATH);
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) {
        fprintf(stderr, "devkit: socket() failed (%s); console disabled\n", strerror(errno));
        return;
    }
    // Stale sockets handled by probing: a live owner accepts, a leftover file does not connect.
    if (connect(fd, (struct sockaddr *)&addr, sizeof addr) == 0) {
        close(fd);
        fprintf(stderr, "devkit: %s is already owned by a running process; console disabled\n", SOCK_PATH);
        return;
    }
    close(fd);
    char dir[4096];
    snprintf(dir, sizeof dir, "%s", SOCK_PATH);
    char *slash = strrchr(dir, '/');
    if (slash) {
        *slash = 0;
        if (mkdirs(dir)) {
            fprintf(stderr, "devkit: cannot create %s; console disabled\n", dir);
            return;
        }
    }
    unlink(SOCK_PATH);  // stale: replace it
    fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0 || bind(fd, (struct sockaddr *)&addr, sizeof addr) || listen(fd, 4)) {
        fprintf(stderr, "devkit: cannot bind %s (%s); console disabled\n", SOCK_PATH, strerror(errno));
        if (fd >= 0) close(fd);
        return;
    }
    LISTEN_FD = fd;
    SERVER_STOP = 0;
    if (pthread_create(&SERVER_TH, NULL, server_thread, NULL)) {
        LISTEN_FD = -1;
        close(fd);
        unlink(SOCK_PATH);
        fprintf(stderr, "devkit: cannot start the console thread; console disabled\n");
        return;
    }
    fprintf(stderr, "devkit: console on %s\n", SOCK_PATH);
    // The game usually exits through the guest CRT exit() HLE (msvcr120.c calls the host exit()),
    // not main's return path, so atexit is what removes dev.sock on that clean exit; main.c's
    // explicit stop covers the return path and the DllMain failure path.
    atexit(devkit_server_stop);
}

void devkit_server_stop(void) {
    int fd = LISTEN_FD;
    if (fd < 0) return;
    LISTEN_FD = -1;
    SERVER_STOP = 1;
    shutdown(fd, SHUT_RDWR);  // unblock accept(), then close it
    close(fd);
    int conn = CONN_FD;  // unblock a serve_conn stuck on a request; the timeouts bound the race
    if (conn >= 0) shutdown(conn, SHUT_RDWR);
    pthread_join(SERVER_TH, NULL);
    unlink(SOCK_PATH);
}
