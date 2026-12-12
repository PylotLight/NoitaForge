#pragma once
// Mod/dev kit, slices 1a+1b (docs/MOD-KIT.md A1-A5 stage 1): state registry, telemetry ring,
// dev preload, console server, read-only inspect over a host-side VM hook. Everything is
// additive and gated on NOITAFORGE_DEV=1 (read once per process, default off): with the gate off
// every entry point below is a no-op that changes nothing. Nothing here touches the game's mods
// dir, and nothing here weakens the sandbox (the sandbox patch table and its verification in
// lua51.c are untouched; the inspect hook is set from the host with lua_sethook, so the guest's
// debug library never sees it).
//
// Linkage: devkit.c joins the launcher via LUA_FILES in engine/build.swift and the luatest
// compile line in tools/check.sh. Only the launcher (runtime/main.c) starts the console server.
#include <stddef.h>
#include <stdint.h>

struct lua_State;  // opaque: this header stays includable from TUs without the LuaJIT include path (main.c)

enum { DEVKIT_RING_N = 256, DEVKIT_MSG_MAX = 256, DEVKIT_MAX_STATES = 256 };

// A1: one entry per live host lua_State. id and seq coincide because ids are never reused; the
// two fields are kept distinct per the MOD-KIT A1 contract (id = the handle clients pick by,
// seq = creation order). thread is the creating host thread's id, created_us CLOCK_MONOTONIC.
typedef struct {
    struct lua_State *L;
    uint64_t id;
    uint64_t seq;
    uint64_t thread;
    int64_t created_us;
} devkit_state;

// A2: one ring entry. The single-buffer TELEMETRY contract in lua51.c is untouched; this ring
// sits beside it and is fed by the same noitaforge_telemetry calls.
typedef struct {
    int64_t t_us;
    uint64_t thread;
    char msg[DEVKIT_MSG_MAX];
} devkit_ring_entry;

void devkit_state_register(struct lua_State *L);    // luaL_newstate intercept; no-op with the gate off
void devkit_state_unregister(struct lua_State *L);  // lua_close intercept
uint64_t devkit_state_id(struct lua_State *L);      // the id of a live state, 0 if unknown

// Walk callbacks: return non-zero to stop the walk early.
typedef int (*devkit_state_fn)(const devkit_state *s, void *ud);
typedef int (*devkit_ring_fn)(const devkit_ring_entry *e, void *ud);

int devkit_states(devkit_state_fn fn, void *ud);     // live states, creation order
int devkit_telemetry(devkit_ring_fn fn, void *ud);   // ring entries, oldest first

void devkit_telemetry_push(const char *msg);  // lua51.c telemetry() feeds the ring beside TELEMETRY

void devkit_preload(struct lua_State *L);  // A3: injects noitaforge_dev (read-only) with the gate on; no-op otherwise

// A4: the console server thread (launcher only). start is a no-op with the gate off, or when the
// socket is already owned by another process (stale sockets are replaced, live ones are not).
// stop joins the thread and removes the socket; both are safe when the server never started.
void devkit_server_start(void);
void devkit_server_stop(void);

// A5 stage 1: read-only inspect over a host-side VM hook. The console server resolves a live
// state, begins a session (which installs the count hook on that state), asks for sections, and
// ends the session; the hook itself runs on the target state's own thread and answers there.
// The hook is only installed while a session is active and removes itself when the last one
// ends, so it is never left running permanently. Payloads are heap text the caller frees.
enum { DEVKIT_INSPECT_STACK = 1, DEVKIT_INSPECT_GLOBALS = 2, DEVKIT_INSPECT_REGISTRY = 3 };
typedef struct devkit_session devkit_session;  // opaque

devkit_session *devkit_inspect_begin(struct lua_State *L);  // NULL when the gate is off, or L is unknown/closing
char *devkit_inspect_request(devkit_session *s, int what, size_t *len, const char **err);  // payload to free, or NULL
void devkit_inspect_end(devkit_session *s);
int devkit_hook_stats(struct lua_State *L, uint64_t *calls, uint64_t *max_drift);  // luatest diagnostics; 0 if no slot
