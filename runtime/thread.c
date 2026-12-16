#include <pthread.h>
#include <setjmp.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <time.h>

#include "hle.h"
#include "host.h"
#include "joblog.h"
#include "kernel32.h"
#include "proc.h"
#include "sched.h"

enum { CREATE_SUSPENDED = 0x4, STILL_ACTIVE = 259, WAIT_OBJECT_0 = 0, WAIT_TIMEOUT = 0x102, WAIT_FAILED = 0xffffffffu };
enum { HOST_STACK = 64 << 20 };  // recompiled code keeps its C frames on the host stack

typedef struct {
    pthread_mutex_t m;
    pthread_cond_t cv;
    int started, done;
    uint32_t suspend, exit_code, start, arg;
    uint32_t gen;  // cont65: occupant generation (written at spawn under m; __atomic reads by waiters)
    int pins;      // cont72/73: open-handle pin count, guarded by m (gate-on: reuse forbidden while >0)
    int held_pending;  // cont73: terminated+held-pending state (guarded by m; set at exit-hold, cleared by releaser)
} Thread;
static Thread THREADS[MAX_THREADS];
static __thread jmp_buf *EXIT_JMP;  // _endthreadex unwinds to the thread's entry

#ifdef LIFT_THREAD_SLOT_REUSE  // cont65/66: per-slot dead-sentinel HISTORY ring (last 4 generations retain exit codes)
#define SLOT_DEAD_RING 4
static Thread THREAD_DEAD_RING[MAX_THREADS][SLOT_DEAD_RING];
#endif

__attribute__((constructor)) static void threads_init(void) {
    for (int n = 0; n < MAX_THREADS; n++) pthread_mutex_init(&THREADS[n].m, NULL), pthread_cond_init(&THREADS[n].cv, NULL);
#ifdef LIFT_THREAD_SLOT_REUSE  // cont66: explicitly initialize sentinel mutexes/conds at table init
    for (int n = 0; n < MAX_THREADS; n++)
        for (int r = 0; r < SLOT_DEAD_RING; r++) {
            pthread_mutex_init(&THREAD_DEAD_RING[n][r].m, NULL);
            pthread_cond_init(&THREAD_DEAD_RING[n][r].cv, NULL);
            THREAD_DEAD_RING[n][r].started = 1, THREAD_DEAD_RING[n][r].done = 1;
        }
#endif
}

/* Dead-thread sentinels for stale-generation TIDs (gated reuse,
 * cont65-71): a per-slot HISTORY RING of the last SLOT_DEAD_RING
 * generations, each entry carrying that generation's exit code
 * (written by thread_mark_released before the slot is freed).
 * Waits on an exited thread's handle complete (done=1) instead of
 * aliasing the slot's new occupant. Cont67 FAIL-CLOSED: a TID whose
 * generation has been EVICTED from the ring (or never existed)
 * resolves to NULL (callers fail invalid-handle) — NEVER a borrowed
 * newest code. Synchronization (cont71): publish/read are short
 * sections under the per-entry mutex (initialized at table init,
 * cont66) — replaces the cont69-70 seqlock (proof burden dropped);
 * sections never call guest code (never callback-reachable while
 * held: publish runs only in thread exit tail after detach; reads
 * run in host ops like GetExitCodeThread). A held sentinel pointer
 * can be overwritten 4 generations later (ring reuse): holders must
 * revalidate via thread_dead_read (gev_wait rechecks gen per poll;
 * thread_of fresh-resolves). */
#ifdef LIFT_THREAD_SLOT_REUSE
/* Cont71 mutex sentinel snapshot (replaces the cont69-70 seqlock):
 * publish and read hold the same per-entry mutex in short sections
 * containing no guest calls (publish runs only in the thread exit
 * tail after TLS detach; reads run in host ops) — a (gen,code) pair
 * is therefore never torn and no memory-order proof burden remains. */
static int thread_dead_snapshot(Thread *e, uint32_t *gen_out, uint32_t *code_out) {
    pthread_mutex_lock(&e->m);
    uint32_t g = e->gen, code = e->exit_code;
    pthread_mutex_unlock(&e->m);
    *gen_out = g;
    if (code_out) *code_out = code;
    return 1;
}
static Thread *thread_dead_slot(int n, uint32_t tid) {
    uint32_t g = THREAD_GEN(tid);
    Thread *e = &THREAD_DEAD_RING[n][g & (SLOT_DEAD_RING - 1)];
    uint32_t eg = 0;
    if (!thread_dead_snapshot(e, &eg, NULL) || eg != g) return NULL;  // evicted/unknown/torn -> fail closed
    return e;
}
#endif
static Thread *thread_of(uint32_t tid) {
    int n = THREAD_SLOT(tid);
    if (n < 0 || n >= MAX_THREADS) return NULL;
#ifdef LIFT_THREAD_SLOT_REUSE
    /* Dual generation check (cont65): stale iff the TID's generation
     * disagrees with EITHER the allocator generation (bumped at
     * reserve, closes the reserve->spawn window) OR the occupant
     * generation stamped at spawn (closes resolve->use races). */
    if (THREAD_GEN(tid) != rt_thread_generation(n) ||
        THREAD_GEN(tid) != __atomic_load_n(&THREADS[n].gen, __ATOMIC_ACQUIRE))
        return thread_dead_slot(n, tid);
#endif
    int ok = __atomic_load_n(&THREADS[n].started, __ATOMIC_ACQUIRE) || rd32(TEBS_LO + TEB_SLOT * n + TEB_TID) == tid;
    return ok ? &THREADS[n] : NULL;
}

/* Cont71: sentinel publish under the per-entry mutex (single locked
 * section; factored begin/data/end steps retained for the barrier
 * fixture's mid-publish pause — the mutex is held by the CALLER
 * across the steps in thread_mark_released). */
#ifdef LIFT_THREAD_SLOT_REUSE
static void thread_dead_publish_begin(Thread *e) { pthread_mutex_lock(&e->m); }
static void thread_dead_publish_data(Thread *e, uint32_t g, uint32_t code) {
    e->exit_code = code;
    e->gen = g;
}
static void thread_dead_publish_end(Thread *e) { pthread_mutex_unlock(&e->m); }
#endif

/* Cont65-71: record the occupant's exit code into its dead-ring entry
 * under the entry mutex, then release the slot for reuse. */
static void thread_mark_released(int n, uint32_t code) {
#ifdef LIFT_THREAD_SLOT_REUSE
    uint32_t g = rt_thread_generation(n);
    Thread *e = &THREAD_DEAD_RING[n][g & (SLOT_DEAD_RING - 1)];
    thread_dead_publish_begin(e);
    thread_dead_publish_data(e, g, code);
    thread_dead_publish_end(e);
    /* Cont73 synchronized pin protocol: mark terminated+held-pending
     * INSIDE the slot lock and check pins atomically there. Exactly
     * one side (this exit path or the last unpin) observes
     * pins==0 && held_pending under the lock and performs the
     * deferred release; the other observes the transition already
     * claimed. Release/hold execution also happens UNDER t->m
     * (nesting t->m -> SLOT_LOCK, the single documented order) so a
     * pin cannot land between decision and release. No
     * held-forever state is reachable. */
    Thread *t = &THREADS[n];
    pthread_mutex_lock(&t->m);
    int hold = t->pins > 0;
    if (hold) {
        t->held_pending = 1;
        rt_slot_hold_dead(n);  // t->m -> SLOT_LOCK (brief, leaf)
        pthread_mutex_unlock(&t->m);
        return;
    }
    rt_thread_release(n);  // still under t->m: pin cannot interleave here
    pthread_mutex_unlock(&t->m);
    return;
#endif
    (void)code;  // used only under the gate (keeps -Werror clean gate-off)
    rt_thread_release(n);
}

/* Cont72/73 handle pinning (maintained in both gate states;
 * reuse-gating bites only under LIFT_THREAD_SLOT_REUSE). Protocol
 * (all under per-slot lock t->m): pin = lock -> validate
 * (thread_still_valid: allocator+occupant gen, reserved-or-done,
 * occupant state) -> pins++ -> unlock; failure = no pin, no handle.
 * Unpin = lock -> pins-- -> if pins==0 && held_pending: claim the
 * deferred release (clear held_pending) and release under t->m.
 * Lock order (single nesting direction, cont73): t->m -> SLOT_LOCK
 * (mark/unpin release paths only); SLOT_LOCK is never held while
 * taking t->m anywhere (reserve/release touch only SLOT_* state),
 * so no inversion. Forward decl for still_valid. */
static int thread_still_valid(Thread *t, uint32_t tid);
int thread_pin_tid(uint32_t tid) {
    int n = THREAD_SLOT(tid);
    if (n < 0 || n >= MAX_THREADS) return 0;
    Thread *t = &THREADS[n];
    pthread_mutex_lock(&t->m);
    int ok = thread_still_valid(t, tid);
#ifdef LIFT_THREAD_SLOT_REUSE
    if (ok && !rt_slot_reserved(n)) ok = 0;  // cont73: never pin a free (already-released) slot
#endif
    if (ok) t->pins++;
    pthread_mutex_unlock(&t->m);
    return ok;
}
void thread_unpin_tid(uint32_t tid) {
    int n = THREAD_SLOT(tid);
    if (n < 0 || n >= MAX_THREADS) return;
    Thread *t = &THREADS[n];
    pthread_mutex_lock(&t->m);
    if (t->pins > 0) t->pins--;
    if (t->pins == 0 && t->held_pending) {
        t->held_pending = 0;
        rt_slot_release_pinned_dead(n);  // cont73: under t->m (same t->m -> SLOT_LOCK order; pin cannot interleave)
    }
    pthread_mutex_unlock(&t->m);
}

#ifdef LIFT_THREAD_SLOT_REUSE
/* Cont68-71 validated sentinel read (all non-wait ops that consume a dead
 * entry's code go through here): mutex-protected snapshot; generation
 * mismatch (evicted/unknown) fails closed. A torn pair is impossible:
 * publish and read hold the same per-entry mutex. */
static int thread_dead_read(Thread *e, uint32_t want_gen, uint32_t *code_out) {
    uint32_t g = 0, code = 0;
    if (!thread_dead_snapshot(e, &g, &code) || g != want_gen) return 0;
    *code_out = code;
    return 1;
}
static int thread_is_dead_slot(const Thread *t) {
    uintptr_t p = (uintptr_t)t;
    return p >= (uintptr_t)&THREAD_DEAD_RING[0][0] &&
           p < (uintptr_t)&THREAD_DEAD_RING[MAX_THREADS - 1][SLOT_DEAD_RING - 1] + sizeof(Thread);
}
#endif

static Thread *thread_handle(CPU *c, uint32_t h) {
    uint64_t tid;
    if (h == H_CURRENT_THREAD) return thread_of(rd32(c->fs_base + TEB_TID));
    return handle_get(h, HK_THREAD, &tid) ? thread_of((uint32_t)tid) : NULL;
}

/* Cont69 uniform resolve+revalidate: resolve (gen-checked inside
 * thread_of), then PIN under the slot lock and revalidate generation +
 * occupant state before use. Mismatch (reused/evicted between resolve
 * and lock) fails closed. Used by every non-wait op that mutates or
 * reads occupant state (GetExitCodeThread active path, Suspend,
 * Resume). Waits recheck per poll in gev_wait (cont67). Advisory
 * existence-only ops keep thread_handle (documented). Self-resolve in
 * ExitThread/_endthreadex is by construction the running occupant. */
static Thread *thread_resolve_checked(CPU *c, uint32_t h, uint32_t *tid_out) {
    uint64_t td;
    if (h == H_CURRENT_THREAD) td = rd32(c->fs_base + TEB_TID);
    else if (!handle_get(h, HK_THREAD, &td)) return NULL;
    if (tid_out) *tid_out = (uint32_t)td;
    return thread_of((uint32_t)td);
}
static int thread_still_valid(Thread *t, uint32_t tid) {  // caller holds t->m
    (void)tid;  // cont70: gate-off THREAD_GEN is constant 0 (keeps -Werror clean)
#ifdef LIFT_THREAD_SLOT_REUSE
    if (thread_is_dead_slot(t)) return 0;  // dead entry is never a live occupant
    /* Cont70 dual-generation validity under the slot lock: allocator
     * generation (bumped at reserve, before occupant publish) AND
     * explicit reserved state AND occupant-stamped generation must
     * all agree with the TID — an old pointer in the
     * reserve-to-spawn window fails here even before respawn. */
    int isn = THREAD_SLOT(tid);
    if (isn < 0 || isn >= MAX_THREADS) return 0;
    if (THREAD_GEN(tid) != rt_thread_generation(isn)) return 0;
    /* Reserved-state check with exited-occupant allowance (cont70
     * gate-on exit rc14 evidence): a done occupant whose slot has not
     * been reused yet remains a valid record (GetExitCodeThread on the
     * main thread during CRT teardown); the reserve-to-spawn window is
     * already closed by the allocator+occupant gen checks above. */
    if (!rt_slot_reserved(isn) && !__atomic_load_n(&t->done, __ATOMIC_ACQUIRE)) return 0;
#endif
    if (__atomic_load_n(&t->gen, __ATOMIC_ACQUIRE) != THREAD_GEN(tid)) return 0;
    /* Occupant-state check mirrors thread_of: spawn sets started, but
     * the main-thread slot (rt_thread_init) is identified by its TEB
     * tid instead — accept either (cont69 envtest-caught). */
    int n = THREAD_SLOT(tid);
    return __atomic_load_n(&t->started, __ATOMIC_ACQUIRE) ||
           (n >= 0 && n < MAX_THREADS && rd32(TEBS_LO + TEB_SLOT * n + TEB_TID) == tid);
}

/* Lift spike Stage A evidence: guest threads started and not done. */
int rt_guest_threads_live(void) {
    int n = 0;
    for (int i = 0; i < MAX_THREADS; i++)
        if (__atomic_load_n(&THREADS[i].started, __ATOMIC_ACQUIRE) &&
            !__atomic_load_n(&THREADS[i].done, __ATOMIC_ACQUIRE))
            n++;
    return n;
}

static void *thread_main(void *p) {
    int n = (int)(intptr_t)p;
    Thread *t = &THREADS[n];
    CPU c = {.fpu_cw = 0x27f};
    rt_thread_setup(&c, n);
    sched_thread_start();
    char name[32];  // shows in sample/Instruments, so profiles can tell guest threads apart (tools/perfprof.sh)
    snprintf(name, sizeof name, "guest %d %08x", n, t->start);
    pthread_setname_np(name);
    pthread_mutex_lock(&t->m);
    while (t->suspend) pthread_cond_wait(&t->cv, &t->m);
    pthread_mutex_unlock(&t->m);
    rt_tls_thread_attach();  // cont65: lifted-module TLS THREAD_ATTACH before guest entry (no-op if none registered)
    jmp_buf jb;
    EXIT_JMP = &jb;
    uint32_t code;
    if (!setjmp(jb)) code = call_guest(&c, t->start, 1, &t->arg);  // unsigned __stdcall start(void *)
    else code = t->exit_code;
    rt_tls_thread_detach();  // cont65: module TLS THREAD_DETACH before FLS callbacks (documented order)
    fls_thread_exit(&c);  // FLS callbacks for this thread's values (REV6 tranche)
    memset(P(c.fs_base + TEB_TLS_SLOTS), 0, 64 * 4);  // cont72: thread-exit TlsSlots zeroing (reused slot starts NULLs)
    pthread_mutex_lock(&t->m);
    t->exit_code = code;
    __atomic_store_n(&t->done, 1, __ATOMIC_RELEASE);  // gev_wait polls done without t->m (under GEV_LOCK)
    pthread_cond_broadcast(&t->cv);
    pthread_mutex_unlock(&t->m);
    thread_mark_released(n, code);  // cont65: dead-slot exit code preserved, then gated release after done published
    return NULL;
}

/* Lift spike primitive 27: shared spawn helper for CRT _beginthreadex
 * and kernel32 CreateThread (same guest stack/TEB/suspend machinery;
 * stack-size argument ignored: host stack is fixed HOST_STACK and the
 * guest stack size comes from rt_thread_setup). Returns handle or 0. */
static uint32_t spawn_guest_thread(uint32_t start, uint32_t arg, uint32_t flags, uint32_t tid_out_va) {
    int n = rt_thread_reserve();
    Thread *t = &THREADS[n];
    pthread_mutex_lock(&t->m);  // reset reused-slot state before publishing (done/exit_code stale otherwise)
    t->start = start, t->arg = arg, t->suspend = flags & CREATE_SUSPENDED ? 1 : 0;
    t->done = 0; t->exit_code = 0;
    __atomic_store_n(&t->gen, rt_thread_generation(n), __ATOMIC_RELEASE);  // cont65 occupant generation stamp
    __atomic_store_n(&t->started, 1, __ATOMIC_RELEASE);
    pthread_mutex_unlock(&t->m);
    uint32_t h = handle_new(HK_THREAD, THREAD_TID(n));
    int pinned = h ? thread_pin_tid(THREAD_TID(n)) : 0;  // cont72/74: the returned handle owns one pin
    pthread_attr_t a;
    pthread_attr_init(&a);
    pthread_attr_setstacksize(&a, HOST_STACK);
    pthread_attr_setdetachstate(&a, PTHREAD_CREATE_DETACHED);
    pthread_t pt;
    if (!h || !pinned || pthread_create(&pt, &a, thread_main, (void *)(intptr_t)n)) {
        /* Cont74 spawn pin check: pin refusal aborts the spawn fail-closed
         * (no half-spawned thread); slot released cleanly below. */
        pthread_attr_destroy(&a);
        if (h) { if (pinned) thread_unpin_tid(THREAD_TID(n)); handle_close(h); }  // drop spawn pin + orphan handle
        thread_mark_released(n, 0);  // gated: return slot on spawn failure (no-op when gate off)
        return 0;
    }
    pthread_attr_destroy(&a);
    if (joblog_on) joblog_thread(n, t->start);
    if (tid_out_va) wr32(tid_out_va, THREAD_TID(n));
    return h;
}

/* Cont71/72/75 TlsAlloc/TlsFree/TlsGetValue/TlsSetValue (previously missing:
 * guest TLS callbacks exercising them died unimplemented). Slots live
 * in the TEB TlsSlots array (TEB_TLS_SLOTS, 64 entries); allocation is
 * a process bitmap. FREE SEMANTICS LIMITATION (cont75, Terra
 * cont74 adjudication): chosen semantics = documented MSDN direction
 * (index released for reuse; slot memory not freed by TlsFree; other
 * threads retain stale values until overwritten or thread-exit
 * zeroing) — a compatibility limitation, NOT a Windows-exact proof.
 * Per-thread values on a reallocated index follow our stale-retention
 * implementation; residual risk is confined to guest code depending
 * on undocumented slot-clearing/allocation-order behavior. Census:
 * 0 Tls* calls in exercised lifted sessions (inert today). */
static uint8_t TLS_USED[64];
static pthread_mutex_t TLS_LOCK = PTHREAD_MUTEX_INITIALIZER;
/* Cont72 OpenThread: opens (pins) a thread object by guest TID.
 * Fails closed (NULL + ERROR_INVALID_PARAMETER) for unknown/evicted
 * TIDs; a terminated-but-not-reused occupant (incl. dead-ring entry)
 * opens successfully and pins the slot against reuse. */
HOST_STDCALL(kernel32, OpenThread, 12) {  // (desiredAccess, inheritHandle, tid)
    /* Cont73 synchronized pin protocol: validate+pin under the slot
     * lock FIRST; only then create the handle. Pin failure = no handle
     * (never a handle on a reused generation). */
    uint32_t tid = ARG(2);
    if (!thread_pin_tid(tid)) { wr32(c->fs_base + TEB_LAST_ERROR, 87); ret_i32(c, 0); return; }
    uint32_t h = handle_new(HK_THREAD, tid);
    if (!h) { thread_unpin_tid(tid); wr32(c->fs_base + TEB_LAST_ERROR, 8); ret_i32(c, 0); return; }
    ret_i32(c, h);
}

HOST_STDCALL(kernel32, TlsAlloc, 0) {
    pthread_mutex_lock(&TLS_LOCK);
    int idx = -1;
    for (int i = 0; i < 64; i++) if (!TLS_USED[i]) { TLS_USED[i] = 1; idx = i; break; }
    pthread_mutex_unlock(&TLS_LOCK);
    if (idx < 0) { wr32(c->fs_base + TEB_LAST_ERROR, 8); ret_i32(c, 0xffffffffu); return; }  // TLS_OUT_OF_INDEXES
    ret_i32(c, (uint32_t)idx);
}
/* Cont74 TLS contract (MSDN TlsFree): "Releases a TLS index, making it
 * available for reuse by the system. ... TlsFree does not free memory
 * blocks whose addresses have been stored in the TLS slots of threads"
 * (slots retain stale values until overwritten or thread exit — our
 * exit tail zeroes them); freeing is expected only during
 * DLL_PROCESS_DETACH in well-behaved modules. Our bitmap-only release
 * matches that documented direction (tls72 fixture asserts it).
 * Cont75 LIMITATION STATEMENT (Terra cont74 adjudication): the above
 * is a compatibility limitation, NOT Windows-exact proof — per-thread
 * values on a reallocated index follow our stale-retention impl;
 * leftover risk is confined to guest code that calls Tls* APIs and
 * depends on undocumented slot-clearing/allocation-order behavior.
 * Exercised-path census (cont73 lifted session): TlsAlloc/Get/Set/
 * Free = 0 hits, so the choice is inert today. */
HOST_STDCALL(kernel32, TlsFree, 4) {
    uint32_t idx = ARG(0);
    if (idx >= 64) { wr32(c->fs_base + TEB_LAST_ERROR, 87); ret_i32(c, 0); return; }
    pthread_mutex_lock(&TLS_LOCK);
    TLS_USED[idx] = 0;
    pthread_mutex_unlock(&TLS_LOCK);
    ret_i32(c, 1);
}
HOST_STDCALL(kernel32, TlsGetValue, 4) {
    /* Cont72/76: TlsGetValue CLEARS last-error on entry (MSDN-documented
     * behavior, even on success); invalid index then sets ERROR_INVALID_PARAMETER. */
    wr32(c->fs_base + TEB_LAST_ERROR, 0);
    uint32_t idx = ARG(0);
    if (idx >= 64) { wr32(c->fs_base + TEB_LAST_ERROR, 87); ret_i32(c, 0); return; }
    ret_i32(c, rd32(c->fs_base + TEB_TLS_SLOTS + 4 * idx));
}
HOST_STDCALL(kernel32, TlsSetValue, 8) {
    uint32_t idx = ARG(0);
    if (idx >= 64) { wr32(c->fs_base + TEB_LAST_ERROR, 87); ret_i32(c, 0); return; }
    wr32(c->fs_base + TEB_TLS_SLOTS + 4 * idx, ARG(1));
    ret_i32(c, 1);
}

HOST_CDECL(msvcr120, _beginthreadex) {
    uint32_t h = spawn_guest_thread(ARG(2), ARG(3), ARG(4), ARG(5));
    if (!h) {
        fprintf(stderr, "_beginthreadex: can't create a host thread\n");
        exit(6);
    }
    ret_i32(c, h);
}

HOST_STDCALL(kernel32, CreateThread, 24) {  // (security, stack_size, start, param, flags, *tid)
    uint32_t h = spawn_guest_thread(ARG(2), ARG(3), ARG(4), ARG(5));
    if (!h) wr32(c->fs_base + TEB_LAST_ERROR, 8);  // ERROR_NOT_ENOUGH_MEMORY
    return ret_i32(c, h);
}

HOST_STDCALL(kernel32, ExitThread, 4) {  // (exit_code)
    Thread *t = thread_of(rd32(c->fs_base + TEB_TID));
    if (!t || !EXIT_JMP) { fprintf(stderr, "ExitThread on the main thread\n"); exit(ARG(0)); }
    t->exit_code = ARG(0);
    longjmp(*EXIT_JMP, 1);
}

HOST_STDCALL(kernel32, FreeLibraryAndExitThread, 8) {  // (module, exit_code): modules never unload, then exit
    Thread *t = thread_of(rd32(c->fs_base + TEB_TID));
    if (!t || !EXIT_JMP) { fprintf(stderr, "FreeLibraryAndExitThread on the main thread\n"); exit(ARG(1)); }
    t->exit_code = ARG(1);
    longjmp(*EXIT_JMP, 1);
}

HOST_STDCALL(kernel32, SuspendThread, 4) {  // returns previous suspend count
    uint32_t tid = 0;
    Thread *t = thread_resolve_checked(c, ARG(0), &tid);
    if (!t) return ret_i32(c, 0xffffffff);
    pthread_mutex_lock(&t->m);
    if (!thread_still_valid(t, tid) || __atomic_load_n(&t->done, __ATOMIC_ACQUIRE)) { pthread_mutex_unlock(&t->m); return ret_i32(c, 0xffffffff); }  // cont69/70 fail closed (incl. terminated)
    uint32_t prev = t->suspend++;
    pthread_mutex_unlock(&t->m);
    return ret_i32(c, prev);
}

/* Lift spike primitive 28: advisory thread APIs (recorded, not applied
 * to host scheduling; FMOD mixer priority is advisory only).
 * Cont70: advisory ops FAIL CLOSED on stale generation too (uniform
 * resolve+pin+revalidate; no success-for-changed-handle compromise).
 * The sole exception is self-resolve by construction (ExitThread/
 * _endthreadex via own TEB, and H_CURRENT_THREAD resolves here). */
static int thread_advisory_valid(CPU *c, uint32_t h) {
    uint32_t tid = 0;
    Thread *t = thread_resolve_checked(c, h, &tid);
    if (!t) return 0;
    pthread_mutex_lock(&t->m);
    int ok = thread_still_valid(t, tid);
    pthread_mutex_unlock(&t->m);
    return ok;
}
HOST_STDCALL(kernel32, SetThreadPriority, 8) {  // (handle, priority)
    if (!thread_advisory_valid(c, ARG(0))) return ret_i32(c, 0);
    return ret_i32(c, 1);
}
HOST_STDCALL(kernel32, GetThreadPriority, 4) {
    if (!thread_advisory_valid(c, ARG(0))) return ret_i32(c, 0x7fffffffu);
    return ret_i32(c, 0);  // THREAD_PRIORITY_NORMAL
}
HOST_STDCALL(kernel32, SetThreadAffinityMask, 8) {  // (handle, mask): accepted, not applied (host affinity unmanaged)
    if (!thread_advisory_valid(c, ARG(0))) return ret_i32(c, 0);
    return ret_i32(c, ARG(1) ? ARG(1) : 1);
}

HOST_CDECL(msvcr120, _endthreadex) {
    Thread *t = thread_of(rd32(c->fs_base + TEB_TID));
    if (!t || !EXIT_JMP) { fprintf(stderr, "_endthreadex on the main thread\n"); exit(ARG(0)); }
    t->exit_code = ARG(0);
    longjmp(*EXIT_JMP, 1);
}

HOST_STDCALL(kernel32, ResumeThread, 4) {  // returns the previous suspend count
    uint32_t tid = 0;
    Thread *t = thread_resolve_checked(c, ARG(0), &tid);
    if (!t) return ret_i32(c, 0xffffffff);
    pthread_mutex_lock(&t->m);
    if (!thread_still_valid(t, tid) || __atomic_load_n(&t->done, __ATOMIC_ACQUIRE)) { pthread_mutex_unlock(&t->m); return ret_i32(c, 0xffffffff); }  // cont69/70 fail closed (incl. terminated)
    uint32_t prev = t->suspend;
    if (prev && !--t->suspend) pthread_cond_broadcast(&t->cv);
    pthread_mutex_unlock(&t->m);
    ret_i32(c, prev);
}

HOST_STDCALL(kernel32, GetExitCodeThread, 8) {  // (handle, &code)
    uint32_t tid = 0;
    Thread *t = thread_resolve_checked(c, ARG(0), &tid);
    if (!t) return ret_i32(c, 0);
#ifdef LIFT_THREAD_SLOT_REUSE  // cont68-71: dead-sentinel reads go through the validated snapshot helper
    if (thread_is_dead_slot(t)) {
        uint32_t code = 0;
        if (!thread_dead_read(t, THREAD_GEN(tid), &code)) { return ret_i32(c, 0); }  // torn/evicted: fail closed
        wr32(ARG(1), code);
        return ret_i32(c, 1);
    }
#endif
    pthread_mutex_lock(&t->m);
    if (!thread_still_valid(t, tid)) { pthread_mutex_unlock(&t->m); return ret_i32(c, 0); }  // cont69 fail closed on reuse race
    wr32(ARG(1), t->done ? t->exit_code : STILL_ACTIVE);
    pthread_mutex_unlock(&t->m);
    ret_i32(c, 1);
}

typedef struct { int signalled, manual; } GuestEvent;
typedef struct { int count, max; } GuestSemaphore;  // lift spike: guarded by GEV_LOCK
typedef struct {
    char path[4096];  // host path of the watched directory
    long long seen;   // last directory mtime (ns) consumed by a watcher
    int pending;      // a change happened since FindNext last consumed it
} DirWatch;

static pthread_mutex_t GEV_LOCK = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t GEV_COND;
__attribute__((constructor)) static void gev_init(void) { pthread_cond_init(&GEV_COND, NULL); }

enum { GEV_ERR_PATH_NOT_FOUND = 3, GEV_ERR_INVALID_HANDLE = 6, GEV_ERR_NOT_ENOUGH_MEMORY = 8,
       GEV_ERR_INVALID_PARAMETER = 87, GEV_ERR_TOO_MANY_POSTS = 298 };
static void set_err(CPU *c, uint32_t e) { wr32(c->fs_base + TEB_LAST_ERROR, e); }

static int path_w(uint32_t ws, char *host, size_t n) {
    char win[4096];
    return ws && utf16_to_utf8(ws, win, sizeof win) && host_path(win, host, n);
}

static struct timespec gev_deadline(uint32_t ms) {
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    ts.tv_sec += ms / 1000, ts.tv_nsec += (long)(ms % 1000) * 1000000;
    if (ts.tv_nsec >= 1000000000) ts.tv_sec++, ts.tv_nsec -= 1000000000;
    return ts;
}

static void gev_slice(void) {  // caller holds GEV_LOCK: wake at most every 20 ms
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    ts.tv_nsec += 20000000;
    if (ts.tv_nsec >= 1000000000) ts.tv_sec++, ts.tv_nsec -= 1000000000;
    pthread_cond_timedwait(&GEV_COND, &GEV_LOCK, &ts);
}

static int gev_notify_changed(DirWatch *w) {  // caller holds GEV_LOCK: refresh pending from the fs
    struct stat st;
    if (!stat(w->path, &st)) {
        long long m = (long long)st.st_mtimespec.tv_sec * 1000000000LL + st.st_mtimespec.tv_nsec;
        if (m != w->seen) w->seen = m, w->pending = 1;
    }
    return w->pending;
}

static uint32_t gev_wait(CPU *c, const uint32_t *hs, uint32_t n, int all, uint32_t ms) {
    uint32_t out = WAIT_TIMEOUT;
    int failed = 0, timed = ms != 0xffffffffu;
    struct timespec end = timed ? gev_deadline(ms) : (struct timespec){0, 0};
    pthread_mutex_lock(&GEV_LOCK);
    for (;;) {
        int hit = -1, complete = 1;
        for (uint32_t i = 0; i < n; i++) {
            uint32_t h = hs[i];
            uint64_t d;
            int s = 0;
            if (handle_get(h, HK_EVENT, &d)) s = ((GuestEvent *)(uintptr_t)d)->signalled;
            else if (handle_get(h, HK_SEMAPHORE, &d)) s = ((GuestSemaphore *)(uintptr_t)d)->count > 0;
            else if (handle_get(h, HK_NOTIFY, &d)) s = gev_notify_changed((DirWatch *)(uintptr_t)d);
            else {
                Thread *th = thread_handle(c, h);
                if (!th) { failed = 1; break; }
                s = __atomic_load_n(&th->done, __ATOMIC_ACQUIRE);
#ifdef LIFT_THREAD_SLOT_REUSE  // cont65 generation-checked wait: occupant changed since resolve -> treat as exited
                { uint64_t td2;
                  if (handle_get(h, HK_THREAD, &td2) && THREAD_GEN((uint32_t)td2) != __atomic_load_n(&th->gen, __ATOMIC_ACQUIRE)) s = 1; }
#endif
            }
            if (s && !all) { hit = (int)i; break; }
            if (!s) complete = 0;
        }
        if (failed) { out = WAIT_FAILED; break; }
        if ((all && complete) || (!all && hit >= 0)) {
            for (uint32_t i = 0; i < n; i++) {
                uint64_t d;
                if (handle_get(hs[i], HK_EVENT, &d) && (all || (int)i == hit)) {
                    GuestEvent *e = (GuestEvent *)(uintptr_t)d;
                    if (e->signalled && !e->manual) e->signalled = 0;  // consume ONLY the winning event (wait-any) — Terra-1 finding 2
                } else if (handle_get(hs[i], HK_SEMAPHORE, &d) && (all || (int)i == hit)) {
                    GuestSemaphore *s = (GuestSemaphore *)(uintptr_t)d;
                    if (s->count > 0) s->count--;  // consume winning semaphore(s) under GEV_LOCK
                }
            }
            out = all ? WAIT_OBJECT_0 : (uint32_t)(WAIT_OBJECT_0 + hit);
            break;
        }
        if (timed) {
            struct timespec now;
            clock_gettime(CLOCK_REALTIME, &now);
            if (now.tv_sec > end.tv_sec || (now.tv_sec == end.tv_sec && now.tv_nsec >= end.tv_nsec)) break;
        }
        gev_slice();
    }
    pthread_mutex_unlock(&GEV_LOCK);
    if (failed) set_err(c, GEV_ERR_INVALID_HANDLE);
    return out;
}

static uint32_t create_event(CPU *c, uint32_t manual, uint32_t initial) {
    GuestEvent *e = calloc(1, sizeof *e);
    uint32_t h = 0;
    if (e) {
        e->manual = manual != 0;
        e->signalled = initial != 0;
        h = handle_new(HK_EVENT, (uint64_t)(uintptr_t)e);
    }
    if (!h) { free(e); set_err(c, GEV_ERR_NOT_ENOUGH_MEMORY); }
    return h;
}

HOST_STDCALL(kernel32, CreateEventW, 16) {  // (security, manual_reset, initial_state, name): the name is
    return ret_i32(c, create_event(c, ARG(1), ARG(2)));  // ignored -- one process, nothing external to look up
}
HOST_STDCALL(kernel32, CreateEventA, 16) { return ret_i32(c, create_event(c, ARG(1), ARG(2))); }

HOST_STDCALL(kernel32, SetEvent, 4) {
    uint64_t d;
    if (!handle_get(ARG(0), HK_EVENT, &d)) return set_err(c, GEV_ERR_INVALID_HANDLE), ret_i32(c, 0);
    GuestEvent *e = (GuestEvent *)(uintptr_t)d;
    pthread_mutex_lock(&GEV_LOCK);
    e->signalled = 1;
    pthread_cond_broadcast(&GEV_COND);
    pthread_mutex_unlock(&GEV_LOCK);
    return ret_i32(c, 1);
}

HOST_STDCALL(kernel32, ResetEvent, 4) {
    uint64_t d;
    if (!handle_get(ARG(0), HK_EVENT, &d)) return set_err(c, GEV_ERR_INVALID_HANDLE), ret_i32(c, 0);
    GuestEvent *e = (GuestEvent *)(uintptr_t)d;
    pthread_mutex_lock(&GEV_LOCK);
    e->signalled = 0;
    pthread_mutex_unlock(&GEV_LOCK);
    return ret_i32(c, 1);
}

HOST_STDCALL(kernel32, PulseEvent, 4) {  // signal, wake current waiters, reset: a pulse in the act
    uint64_t d;
    if (!handle_get(ARG(0), HK_EVENT, &d)) return set_err(c, GEV_ERR_INVALID_HANDLE), ret_i32(c, 0);
    GuestEvent *e = (GuestEvent *)(uintptr_t)d;
    pthread_mutex_lock(&GEV_LOCK);
    e->signalled = 1;
    pthread_cond_broadcast(&GEV_COND);
    e->signalled = 0;
    pthread_mutex_unlock(&GEV_LOCK);
    return ret_i32(c, 1);
}

/* Lift spike primitive 26: counting semaphores (FMOD mixer/output sync). */
static uint32_t create_semaphore(CPU *c, int32_t initial, int32_t maximum) {
    if (maximum < 1 || initial < 0 || initial > maximum)
        return set_err(c, GEV_ERR_INVALID_PARAMETER), 0;
    GuestSemaphore *s = calloc(1, sizeof *s);
    uint32_t h = 0;
    if (s) {
        s->count = initial;
        s->max = maximum;
        h = handle_new(HK_SEMAPHORE, (uint64_t)(uintptr_t)s);
    }
    if (!h) { free(s); set_err(c, GEV_ERR_NOT_ENOUGH_MEMORY); }
    return h;
}
HOST_STDCALL(kernel32, CreateSemaphoreA, 16) { return ret_i32(c, create_semaphore(c, (int32_t)ARG(1), (int32_t)ARG(2))); }
HOST_STDCALL(kernel32, CreateSemaphoreW, 16) { return ret_i32(c, create_semaphore(c, (int32_t)ARG(1), (int32_t)ARG(2))); }

HOST_STDCALL(kernel32, ReleaseSemaphore, 12) {  // (handle, release_count, *prev_count)
    uint64_t d;
    if (!handle_get(ARG(0), HK_SEMAPHORE, &d)) return set_err(c, GEV_ERR_INVALID_HANDLE), ret_i32(c, 0);
    GuestSemaphore *s = (GuestSemaphore *)(uintptr_t)d;
    int32_t release = (int32_t)ARG(1);
    pthread_mutex_lock(&GEV_LOCK);
    if (release < 1 || release > s->max - s->count) {  // overflow-safe (count<=max invariant)
        pthread_mutex_unlock(&GEV_LOCK);
        return set_err(c, release < 1 ? GEV_ERR_INVALID_PARAMETER : GEV_ERR_TOO_MANY_POSTS), ret_i32(c, 0);
    }
    int32_t prev = s->count;
    s->count += release;
    pthread_cond_broadcast(&GEV_COND);
    pthread_mutex_unlock(&GEV_LOCK);
    if (ARG(2)) wr32(ARG(2), (uint32_t)prev);
    return ret_i32(c, 1);
}

HOST_STDCALL(kernel32, FindFirstChangeNotificationW, 12) {  // (path, watchSubtree, filter)
    char path[4096];
    struct stat st;
    if (!path_w(ARG(0), path, sizeof path) || stat(path, &st) || !S_ISDIR(st.st_mode))
        return set_err(c, GEV_ERR_PATH_NOT_FOUND), ret_i32(c, 0xffffffffu);
    DirWatch *w = calloc(1, sizeof *w);
    if (!w) return set_err(c, GEV_ERR_NOT_ENOUGH_MEMORY), ret_i32(c, 0xffffffffu);
    snprintf(w->path, sizeof w->path, "%s", path);
    w->seen = (long long)st.st_mtimespec.tv_sec * 1000000000LL + st.st_mtimespec.tv_nsec;
    uint32_t h = handle_new(HK_NOTIFY, (uint64_t)(uintptr_t)w);
    if (!h) { free(w); return set_err(c, GEV_ERR_NOT_ENOUGH_MEMORY), ret_i32(c, 0xffffffffu); }
    return ret_i32(c, h);
}

HOST_STDCALL(kernel32, FindNextChangeNotificationW, 4) {  // blocks until the directory changed
    uint32_t h = ARG(0);
    uint64_t d;
    if (!handle_get(h, HK_NOTIFY, &d)) return set_err(c, GEV_ERR_INVALID_HANDLE), ret_i32(c, 0);
    DirWatch *w = (DirWatch *)(uintptr_t)d;
    for (;;) {
        pthread_mutex_lock(&GEV_LOCK);
        if (gev_notify_changed(w)) {  // WMO may have spotted it first; either way, consume it here
            w->pending = 0;
            pthread_mutex_unlock(&GEV_LOCK);
            return ret_i32(c, 1);
        }
        int live = handle_get(h, HK_NOTIFY, &d);  // closed while we waited, as a shutdown may do
        gev_slice();
        pthread_mutex_unlock(&GEV_LOCK);
        if (!live) return set_err(c, GEV_ERR_INVALID_HANDLE), ret_i32(c, 0);
    }
}

HOST_STDCALL(kernel32, FindCloseChangeNotificationW, 4) {
    uint64_t d;
    if (!handle_get(ARG(0), HK_NOTIFY, &d)) return set_err(c, GEV_ERR_INVALID_HANDLE), ret_i32(c, 0);
    handle_close(ARG(0));  // the DirWatch stays allocated for any waiter blocked on it
    return ret_i32(c, 1);
}

// noita.exe imports the no-suffix legacy alias, not the W name (the PE import table says so);
// rt.c matches import names exactly, so the W registration above is unreachable from it and the
// watch loop's resume call would exit(4) as "unimplemented import". Bind the alias to the same
// handler. runtime/env_test.c calls both names so the pair cannot drift apart silently.
__attribute__((constructor)) static void find_next_change_notification_alias(void) {
    rt_register_import("kernel32.dll", "FindNextChangeNotification", hostcall_kernel32_FindNextChangeNotificationW);
}

HOST_STDCALL(kernel32, WaitForMultipleObjects, 16) {  // (count, handles[], wait_all, ms)
    uint32_t n = ARG(0), arr = ARG(1), all = ARG(2), ms = ARG(3);
    if (!n || n > 4096 || !arr) return set_err(c, GEV_ERR_INVALID_HANDLE), ret_i32(c, WAIT_FAILED);
    uint32_t hs[4096];
    for (uint32_t i = 0; i < n; i++) hs[i] = rd32(arr + 4 * i);
    return ret_i32(c, gev_wait(c, hs, n, all != 0, ms));
}

HOST_STDCALL(kernel32, WaitForSingleObject, 8) {
    uint32_t h = ARG(0);
    uint64_t d;
    if (handle_get(h, HK_EVENT, &d) || handle_get(h, HK_SEMAPHORE, &d) || handle_get(h, HK_NOTIFY, &d) || thread_handle(c, h)) {
        uint32_t hs[1] = { h };
        return ret_i32(c, gev_wait(c, hs, 1, 0, ARG(1)));
    }
    set_err(c, GEV_ERR_INVALID_HANDLE);
    return ret_i32(c, WAIT_FAILED);
}

HOST_STDCALL(kernel32, WaitForSingleObjectEx, 12) {  // alertable flag ignored (no APCs modeled)
    uint32_t h = ARG(0);
    uint64_t d;
    if (handle_get(h, HK_EVENT, &d) || handle_get(h, HK_SEMAPHORE, &d) || handle_get(h, HK_NOTIFY, &d) || thread_handle(c, h)) {
        uint32_t hs[1] = { h };
        return ret_i32(c, gev_wait(c, hs, 1, 0, ARG(1)));
    }
    set_err(c, GEV_ERR_INVALID_HANDLE);
    return ret_i32(c, WAIT_FAILED);
}

