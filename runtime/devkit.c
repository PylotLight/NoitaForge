// devkit.c — mod/dev kit, slices 1a+1b (docs/MOD-KIT.md A1-A5 stage 1). One file, five pieces:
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
//      ~/Library/Application Support/noitaforge/dev.sock, serving ring dumps, the state list
//      and the inspect requests. It reads lock-protected host memory, and touches a
//      lua_State only through lua_sethook (A5), never with arbitrary API calls.
//   A5 stage 1 inspect: a host-side LuaJIT count hook on the target state, set only while a
//      console connection is active; it answers read-only section requests (stack walk,
//      globals dump, registry peek) on the state's own thread with strict stack discipline.
// Every entry point is a no-op unless NOITAFORGE_DEV=1 (read once per process, default off).
#include <errno.h>
#include <os/lock.h>
#include <pthread.h>
#include <sched.h>
#include <stdarg.h>
#include <stdatomic.h>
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
#include "luajit.h"

#include "devkit.h"

static void slot_alloc(lua_State *L);       // A5, defined below: pool handle for one state
static void slot_unregister(lua_State *L);  // A5: drop it before lua_close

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
    // A5 slot first: devkit_states is the console's only discovery path, so no client can see L
    // before its hook slot (and registry handle) exists. A full pool just means no inspect.
    slot_alloc(L);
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
    slot_unregister(L);  // A5: remove the hook on this thread (the only fully safe place) and drop the slot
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

static void buf_grow(dev_buf *b, size_t need) {
    if (b->n + need + 1 <= b->cap) return;
    size_t cap = b->cap ? b->cap : 4096;
    while (cap < b->n + need + 1) cap *= 2;
    char *np = realloc(b->p, cap);
    if (!np) return;  // dev tool: a truncated response beats a crash
    b->p = np;
    b->cap = cap;
}

static void buf_raw(dev_buf *b, const char *p, size_t n) {
    if (!p || !n) return;
    buf_grow(b, n);
    if (b->n + n + 1 > b->cap) return;
    memcpy(b->p + b->n, p, n);
    b->n += n;
    b->p[b->n] = 0;
}

static void buf_add(dev_buf *b, const char *fmt, ...) {
    char tmp[512];
    va_list ap;
    va_start(ap, fmt);
    int w = vsnprintf(tmp, sizeof tmp, fmt, ap);
    va_end(ap);
    if (w < 0) return;
    if ((size_t)w < sizeof tmp) {
        buf_raw(b, tmp, (size_t)w);
        return;
    }
    // Longer than the scratch buffer: grow once, then format straight into the destination.
    buf_grow(b, (size_t)w);
    if (b->n + (size_t)w + 1 > b->cap) return;
    va_start(ap, fmt);
    vsnprintf(b->p + b->n, (size_t)w + 1, fmt, ap);
    va_end(ap);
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

static void send_err(int fd, const char *msg) {
    char buf[256];
    int n = snprintf(buf, sizeof buf, "ERR %s\n", msg);
    send_all(fd, buf, (size_t)n);
}

static void send_ok(int fd, const char *payload, size_t len) {
    char hdr[64];
    int hn = snprintf(hdr, sizeof hdr, "OK %zu\n", len);
    send_all(fd, hdr, (size_t)hn);
    if (len) send_all(fd, payload, len);
}

// One request line at a time out of a stream: an empty line is a keepalive (the Swift client
// holds an inspect session open with them while measuring hook overhead), and the unread
// remainder of the buffer survives between lines.
static int read_line(int fd, char *line, size_t cap, char *in, size_t inc, size_t *used) {
    for (;;) {
        char *nl = memchr(in, '\n', *used);
        if (nl) {
            size_t raw = (size_t)(nl - in), len = raw;
            if (len >= cap) len = cap - 1;
            memcpy(line, in, len);
            line[len] = 0;
            if (len && line[len - 1] == '\r') line[len - 1] = 0;
            memmove(in, nl + 1, *used - raw - 1);
            *used -= raw + 1;
            return 1;
        }
        if (*used >= inc - 1) {  // overlong line: hand it over truncated and drop the rest
            memcpy(line, in, cap - 1);
            line[cap - 1] = 0;
            *used = 0;
            return 1;
        }
        ssize_t r = recv(fd, in + *used, inc - 1 - *used, 0);
        if (r <= 0) return 0;
        *used += (size_t)r;
    }
}

typedef struct {
    uint64_t want;
    lua_State *L;
} state_pick;

static int pick_state_cb(const devkit_state *s, void *ud) {
    state_pick *p = ud;
    if (!p->L && (!p->want || s->id == p->want)) p->L = s->L;
    return p->want && p->L ? 1 : 0;  // no id: stop at the first entry, the oldest live state
}

static void serve_conn(int fd) {    struct timeval tv = {.tv_sec = 2};  // a silent or slow client can never wedge stop()'s join
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);
    char in[4096], req[4096];
    size_t used = 0;
    devkit_session *sess = NULL;
    lua_State *sess_L = NULL;
    while (read_line(fd, req, sizeof req, in, sizeof in, &used)) {
        if (!req[0]) continue;  // keepalive
        if (!strcmp(req, "states") || !strcmp(req, "telemetry")) {
            size_t len = 0;
            char *payload = command_payload(req, &len);
            send_ok(fd, payload, len);
            free(payload);
            continue;
        }
        if (!strncmp(req, "inspect ", 8)) {
            char sec[32] = {0};
            unsigned long long id = 0;
            int nf = sscanf(req + 8, "%31s %llu", sec, &id);
            int what = !strcmp(sec, "stack") ? DEVKIT_INSPECT_STACK
                     : !strcmp(sec, "globals") ? DEVKIT_INSPECT_GLOBALS
                     : !strcmp(sec, "registry") ? DEVKIT_INSPECT_REGISTRY
                     : 0;
            if (nf < 1 || !what) {
                send_err(fd, "inspect needs stack|globals|registry [state-id]");
                continue;
            }
            state_pick pick = {.want = nf >= 2 ? id : 0};
            devkit_states(pick_state_cb, &pick);
            if (!pick.L) {
                send_err(fd, "no such live state");
                continue;
            }
            if (!sess || sess_L != pick.L) {  // one session (and one installed hook) per connection
                if (sess) devkit_inspect_end(sess);
                sess = devkit_inspect_begin(pick.L);
                sess_L = sess ? pick.L : NULL;
                if (!sess) {
                    send_err(fd, "cannot attach (no hook slot or state closing)");
                    continue;
                }
            }
            size_t len = 0;
            const char *err = "?";
            char *payload = devkit_inspect_request(sess, what, &len, &err);
            if (!payload) {
                send_err(fd, err);
                continue;
            }
            send_ok(fd, payload, len);
            free(payload);
            continue;
        }
        send_err(fd, "unknown command");
    }
    if (sess) devkit_inspect_end(sess);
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

// ---------------------------------------------------------------- A5 stage 1: inspect hook
// The console server never calls arbitrary Lua API on a running state. It sets one host-side
// count hook (lua_sethook) on the target, parks the request in a lock-protected slot, and the
// hook itself - running on the state's own thread at a bytecode boundary - answers it:
//   stack     lua_getstack/lua_getinfo walk (level 0 is the running function: LuaJIT calls the
//             hook without pushing a frame),
//   globals   lua_next over LUA_GLOBALSINDEX,
//   registry  lua_next over LUA_REGISTRYINDEX (the hook's own slot key is hidden).
// Only reads: no luaL_loadstring/lua_pcall, no guest code, no debug library involvement. Value
// previews never force conversions (lua_tostring only on actual strings). The stack is restored
// to the exact top the hook saw (max_drift records any mistake), and no devkit lock is held
// across a Lua call: the request is claimed under the slot mutex, the section is built outside
// it, and the response is published under it after. The hook removes itself when the last
// console session ends, so it is never left installed permanently.

enum { DEVKIT_HOOK_COUNT = 1000 };  // bytecode instructions between hook calls

typedef struct devkit_slot {
    _Atomic int used, dead, hook, session;  // hook: 0 absent, 1 installed, 2 transitioning
    _Atomic int jit_paused;                // this session turned the state's JIT off; end restores it
    struct lua_State *L;                   // valid until dead
    pthread_mutex_t mu;                    // request/response handoff
    pthread_cond_t cv;
    int req;                               // DEVKIT_INSPECT_*, under mu; 0 = none
    uint64_t req_id, req_state_id, served_id;
    char *resp;                            // under mu: hook -> server
    size_t resp_len;
    _Atomic uint64_t calls, max_drift;      // diagnostics for luatest
} devkit_slot;

struct devkit_session {
    devkit_slot *slot;
    uint64_t id;
};

static pthread_mutex_t INSPECT_LOCK = PTHREAD_MUTEX_INITIALIZER;
static devkit_slot SLOTS[DEVKIT_MAX_STATES];
static int SLOT_FREE[DEVKIT_MAX_STATES];
static int NSLOT_FREE = -1;  // -1: pool not initialized yet, under INSPECT_LOCK
static char DEV_SLOT_KEY;   // registry key (its address is the light userdata)

static void slots_init_locked(void) {
    if (NSLOT_FREE >= 0) return;
    for (int i = 0; i < DEVKIT_MAX_STATES; i++) SLOT_FREE[i] = DEVKIT_MAX_STATES - 1 - i;
    NSLOT_FREE = DEVKIT_MAX_STATES;
}

static void slot_release_locked(devkit_slot *s) {
    if (!atomic_exchange(&s->used, 0)) return;
    pthread_mutex_destroy(&s->mu);  // only released with no session and no waiter (see end/unregister)
    pthread_cond_destroy(&s->cv);
    free(s->resp);
    s->resp = NULL, s->resp_len = 0;
    s->L = NULL;
    SLOT_FREE[NSLOT_FREE++] = (int)(s - SLOTS);
}

static void slot_alloc(lua_State *L) {
    devkit_slot *s = NULL;
    pthread_mutex_lock(&INSPECT_LOCK);
    slots_init_locked();
    if (NSLOT_FREE > 0) {
        s = &SLOTS[SLOT_FREE[--NSLOT_FREE]];
        s->L = L;
        atomic_store(&s->used, 1), atomic_store(&s->dead, 0), atomic_store(&s->hook, 0);
        atomic_store(&s->session, 0), atomic_store(&s->calls, 0), atomic_store(&s->max_drift, 0);
        atomic_store(&s->jit_paused, 0);
        s->req = 0, s->req_id = 0, s->req_state_id = 0, s->served_id = 0;
        s->resp = NULL, s->resp_len = 0;
        pthread_mutex_init(&s->mu, NULL);
        pthread_cond_init(&s->cv, NULL);
    }
    pthread_mutex_unlock(&INSPECT_LOCK);
    if (!s) return;
    // Registry handle for the hook. Deliberately outside INSPECT_LOCK: this allocates in the
    // state and must not run a GC finalizer under a devkit lock.
    lua_pushlightuserdata(L, &DEV_SLOT_KEY);
    lua_pushlightuserdata(L, s);
    lua_rawset(L, LUA_REGISTRYINDEX);
}

static void slot_unregister(lua_State *L) {
    devkit_slot *s = NULL;
    pthread_mutex_lock(&INSPECT_LOCK);
    for (int i = 0; i < DEVKIT_MAX_STATES; i++)
        if (atomic_load(&SLOTS[i].used) && SLOTS[i].L == L) {
            s = &SLOTS[i];
            break;
        }
    if (s) atomic_store(&s->dead, 1);
    pthread_mutex_unlock(&INSPECT_LOCK);
    if (!s) return;
    pthread_mutex_lock(&s->mu);  // wake a server waiting on a request that will never be answered
    pthread_cond_broadcast(&s->cv);
    pthread_mutex_unlock(&s->mu);
    // This runs on the state's own thread (the lua_close intercept), so hook removal here is
    // fully thread-correct, unlike the install from the server thread.
    if (atomic_load(&s->hook)) lua_sethook(L, NULL, 0, 0);
    atomic_store(&s->hook, 0);
    lua_pushlightuserdata(L, &DEV_SLOT_KEY);
    lua_pushnil(L);
    lua_rawset(L, LUA_REGISTRYINDEX);  // outside the lock: rawset can allocate and run finalizers
    pthread_mutex_lock(&INSPECT_LOCK);
    if (atomic_load(&s->session) == 0) slot_release_locked(s);
    pthread_mutex_unlock(&INSPECT_LOCK);
}

static devkit_slot *hook_slot(lua_State *L) {  // the hook's only lookup: registry, no allocation
    lua_pushlightuserdata(L, &DEV_SLOT_KEY);
    lua_rawget(L, LUA_REGISTRYINDEX);
    devkit_slot *s = (devkit_slot *)lua_touserdata(L, -1);
    lua_pop(L, 1);
    return s;
}

static void put_escaped(dev_buf *b, const char *s, size_t max) {
    size_t i = 0;
    if (!s) return;
    for (; s[i] && i < max; i++) {
        unsigned char ch = (unsigned char)s[i];
        if (ch == '\n' || ch == '\r' || ch == '\t') ch = ' ';
        else if (ch < 32 || ch == 127) ch = '.';
        buf_add(b, "%c", ch);
    }
    if (s[i]) buf_add(b, "...");
}

static void put_entry(dev_buf *b, lua_State *L, int idx, const char *key) {
    int t = lua_type(L, idx);
    buf_add(b, "%s\t%s", key, lua_typename(L, t));
    switch (t) {
    case LUA_TSTRING:
        buf_add(b, "\t");
        put_escaped(b, lua_tostring(L, idx), 72);
        break;
    case LUA_TNUMBER: buf_add(b, "\t%.14g", lua_tonumber(L, idx)); break;
    case LUA_TBOOLEAN: buf_add(b, "\t%s", lua_toboolean(L, idx) ? "true" : "false"); break;
    default: break;
    }
    buf_add(b, "\n");
}

static void put_stack(lua_State *L, dev_buf *b, uint64_t id) {
    lua_Debug ar;
    int n = 0;
    while (n < 128 && lua_getstack(L, n, &ar)) n++;
    buf_add(b, "stack %llu %d\n", (unsigned long long)id, n);
    for (int lv = 0; lv < n && lua_getstack(L, lv, &ar); lv++) {
        if (!lua_getinfo(L, "nSl", &ar)) break;
        buf_add(b, "%d\t", lv);
        put_escaped(b, ar.what ? ar.what : "?", 16);
        buf_add(b, "\t");
        put_escaped(b, ar.source ? ar.source : "?", 160);
        buf_add(b, "\t%d\t", ar.currentline);
        put_escaped(b, ar.name ? ar.name : "-", 64);
        buf_add(b, "\n");
    }
}

static void put_globals(lua_State *L, dev_buf *b, uint64_t id) {
    dev_buf e = {0};
    int n = 0;
    lua_pushnil(L);
    while (lua_next(L, LUA_GLOBALSINDEX)) {
        if (lua_type(L, -2) == LUA_TSTRING) {
            put_entry(&e, L, -1, lua_tostring(L, -2));
            n++;
        }
        lua_pop(L, 1);  // value; the key stays for the next lua_next
    }
    buf_add(b, "globals %llu %d\n", (unsigned long long)id, n);
    buf_raw(b, e.p, e.n);
    free(e.p);
}

static void put_registry(lua_State *L, dev_buf *b, uint64_t id) {
    enum { CAP = 512 };
    dev_buf e = {0};
    int n = 0, more = 0;
    lua_pushnil(L);
    while (lua_next(L, LUA_REGISTRYINDEX)) {
        if (lua_type(L, -2) == LUA_TLIGHTUSERDATA && lua_touserdata(L, -2) == &DEV_SLOT_KEY) {
            lua_pop(L, 1);  // the hook's own handle: not registry content a user asked for
            continue;
        }
        if (n >= CAP) {
            more = 1;
            lua_pop(L, 2);  // value and key: leave the stack exactly as lua_next found it
            break;
        }
        char key[160];
        int kt = lua_type(L, -2);
        if (kt == LUA_TSTRING) snprintf(key, sizeof key, "%s", lua_tostring(L, -2));
        else if (kt == LUA_TNUMBER) snprintf(key, sizeof key, "#%lld", (long long)lua_tointeger(L, -2));
        else if (kt == LUA_TLIGHTUSERDATA) snprintf(key, sizeof key, "<lightuserdata %p>", lua_touserdata(L, -2));
        else snprintf(key, sizeof key, "<%s>", lua_typename(L, kt));
        put_entry(&e, L, -1, key);
        n++;
        lua_pop(L, 1);
    }
    buf_add(b, "registry %llu %d%s\n", (unsigned long long)id, n, more ? " (truncated)" : "");
    buf_raw(b, e.p, e.n);
    free(e.p);
}

static void devkit_hook(lua_State *L, lua_Debug *ar) {
    (void)ar;
    int top = lua_gettop(L);
    devkit_slot *s = hook_slot(L);
    if (!s) {
        lua_sethook(L, NULL, 0, 0);
        lua_settop(L, top);
        return;
    }
    atomic_fetch_add_explicit(&s->calls, 1, memory_order_relaxed);

    int what = 0;
    uint64_t id = 0, sid = 0;
    pthread_mutex_lock(&s->mu);
    what = s->req;
    if (what) {
        id = s->req_id, sid = s->req_state_id, s->req = 0;
    } else if (atomic_load(&s->session) == 0 && atomic_load(&s->hook) == 1) {
        atomic_store(&s->hook, 2);
        lua_sethook(L, NULL, 0, 0);  // own thread: the removal is fully thread-correct
        atomic_store(&s->hook, 0);
    }
    pthread_mutex_unlock(&s->mu);

    if (!what) {
        lua_settop(L, top);
        return;
    }
    dev_buf out = {0};
    switch (what) {
    case DEVKIT_INSPECT_STACK: put_stack(L, &out, sid); break;
    case DEVKIT_INSPECT_GLOBALS: put_globals(L, &out, sid); break;
    case DEVKIT_INSPECT_REGISTRY: put_registry(L, &out, sid); break;
    }
    int drift = lua_gettop(L) - top;
    uint64_t prev = atomic_load(&s->max_drift);
    while ((uint64_t)drift > prev && !atomic_compare_exchange_weak(&s->max_drift, &prev, (uint64_t)drift)) {}
    lua_settop(L, top);  // strict discipline: the state is exactly as the hook found it

    pthread_mutex_lock(&s->mu);
    free(s->resp);
    s->resp = out.p;
    s->resp_len = out.n;
    s->served_id = id;
    pthread_cond_broadcast(&s->cv);
    pthread_mutex_unlock(&s->mu);
}

devkit_session *devkit_inspect_begin(lua_State *L) {
    if (!dev_on() || !L) return NULL;
    devkit_session *sess = malloc(sizeof *sess);
    if (!sess) return NULL;
    uint64_t id = devkit_state_id(L);  // before INSPECT_LOCK: no lock nesting with STATES_LOCK
    pthread_mutex_lock(&INSPECT_LOCK);
    devkit_slot *s = NULL;
    for (int i = 0; i < DEVKIT_MAX_STATES; i++)
        if (atomic_load(&SLOTS[i].used) && SLOTS[i].L == L && !atomic_load(&SLOTS[i].dead)) {
            s = &SLOTS[i];
            break;
        }
    if (!s) {
        pthread_mutex_unlock(&INSPECT_LOCK);
        free(sess);
        return NULL;
    }
    atomic_fetch_add(&s->session, 1);
    pthread_mutex_lock(&s->mu);
    while (atomic_load(&s->hook) == 2) {  // the hook is removing itself right now: let it finish
        pthread_mutex_unlock(&s->mu);
        sched_yield();
        pthread_mutex_lock(&s->mu);
    }
    if (atomic_load(&s->hook) == 0) {
        // Cross-thread by necessity (the state is running and we don't own it); LuaJIT's
        // lua_sethook is explicitly documented as callable asynchronously, and the hook checks
        // its slot flags before doing anything.
        lua_sethook(L, devkit_hook, LUA_MASKCOUNT, DEVKIT_HOOK_COUNT);
        atomic_store(&s->hook, 1);
    }
    // Count hooks are not called inside compiled traces, and a hot game state can stay in
    // traces for a long time. Pause the JIT for the session so whatever the state executes is
    // interpreted and the hook fires at the next 1000-instruction boundary; end() restores it.
    if (!atomic_load(&s->jit_paused)) {
        luaJIT_setmode(L, 0, LUAJIT_MODE_ENGINE | LUAJIT_MODE_OFF);
        atomic_store(&s->jit_paused, 1);
    }
    pthread_mutex_unlock(&s->mu);
    pthread_mutex_unlock(&INSPECT_LOCK);
    sess->slot = s;
    sess->id = id;
    return sess;
}

char *devkit_inspect_request(devkit_session *sess, int what, size_t *len, const char **err) {
    static const char *fallback = "?";
    if (err) *err = fallback;
    if (len) *len = 0;
    if (!sess) return NULL;
    devkit_slot *s = sess->slot;
    if (atomic_load(&s->dead)) {
        if (err) *err = "state is closing";
        return NULL;
    }
    pthread_mutex_lock(&s->mu);
    if (s->req) {
        pthread_mutex_unlock(&s->mu);
        if (err) *err = "inspect already pending";
        return NULL;
    }
    s->req = what;
    s->req_state_id = sess->id;
    uint64_t id = ++s->req_id;
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    ts.tv_sec += 2;
    int timedout = 0;
    while (s->served_id != id && !atomic_load(&s->dead)) {
        if (pthread_cond_timedwait(&s->cv, &s->mu, &ts) == ETIMEDOUT) {
            timedout = 1;
            break;
        }
    }
    int ok = s->served_id == id;
    char *resp = s->resp;
    size_t n = s->resp_len;
    if (ok) {
        s->resp = NULL, s->resp_len = 0;
    } else {
        if (s->req == what) s->req = 0;  // nobody claimed it yet
        if (s->served_id == id) {        // ...or the answer landed just as we gave up
            free(s->resp);
            s->resp = NULL, s->resp_len = 0;
        }
    }
    pthread_mutex_unlock(&s->mu);
    if (!ok) {
        if (err) *err = atomic_load(&s->dead) ? "state closed"
                        : timedout ? "no hook fired within 2s (state idle, busy, or in compiled code)"
                                   : "inspect failed";
        return NULL;
    }
    if (len) *len = n;
    return resp;
}

void devkit_inspect_end(devkit_session *sess) {
    if (!sess) return;
    devkit_slot *s = sess->slot;
    free(sess);
    pthread_mutex_lock(&INSPECT_LOCK);
    if (atomic_fetch_sub(&s->session, 1) == 1) {
        if (!atomic_load(&s->dead) && atomic_load(&s->jit_paused)) {
            luaJIT_setmode(s->L, 0, LUAJIT_MODE_ENGINE | LUAJIT_MODE_ON);  // the last session restores the JIT
            atomic_store(&s->jit_paused, 0);
        }
        if (atomic_load(&s->dead)) slot_release_locked(s);
    }
    // Otherwise the hook stays until it next runs and sees session == 0, then removes itself.
    pthread_mutex_unlock(&INSPECT_LOCK);
}

int devkit_hook_stats(lua_State *L, uint64_t *calls, uint64_t *max_drift) {
    if (!dev_on() || !L) return 0;
    pthread_mutex_lock(&INSPECT_LOCK);
    devkit_slot *s = NULL;
    for (int i = 0; i < DEVKIT_MAX_STATES; i++)
        if (atomic_load(&SLOTS[i].used) && SLOTS[i].L == L) {
            s = &SLOTS[i];
            break;
        }
    if (s && calls) *calls = atomic_load(&s->calls);
    if (s && max_drift) *max_drift = atomic_load(&s->max_drift);
    pthread_mutex_unlock(&INSPECT_LOCK);
    return s != NULL;
}

