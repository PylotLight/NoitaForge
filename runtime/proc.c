#include "proc.h"

#include <stdio.h>
#include <stdlib.h>
#include <pthread.h>
#include <sys/mman.h>

#include "heap.h"
#include "host.h"  // cont65: call_guest for module TLS callbacks

static uint32_t TLS_START, TLS_LEN, TLS_ZERO;  // static TLS template: raw data range and zero fill
static int NTHREADS;
__thread CPU *rt_thread_cpu;

void rt_process_init(uint32_t exe_base) {
    wr8(PEB_ADDR + PEB_BEING_DEBUGGED, 0);
    wr32(PEB_ADDR + PEB_IMAGE_BASE, exe_base);
    wr32(PEB_ADDR + PEB_PROCESS_HEAP, PROCESS_HEAP);
    wr32(PEB_ADDR + PEB_OS_MAJOR, 6);     // Windows 7 SP1
    wr32(PEB_ADDR + PEB_OS_MINOR, 1);
    wr16(PEB_ADDR + PEB_OS_BUILD, 7601);
    wr32(PEB_ADDR + PEB_OS_PLATFORM, 2);  // VER_PLATFORM_WIN32_NT

    uint32_t nt = exe_base + rd32(exe_base + 0x3c);
    uint32_t tls = rd32(nt + 24 + 96 + 8 * 9);  // optional header data directory 9: TLS
    if (tls) {
        tls += exe_base;
        TLS_START = rd32(tls);  // IMAGE_TLS_DIRECTORY32 holds VAs
        TLS_LEN = rd32(tls + 4) - TLS_START;
        TLS_ZERO = rd32(tls + 16);
        wr32(rd32(tls + 8), 0);  // *AddressOfIndex: the exe's TLS index is 0
    }
}

/* Cont65 lifted-only module TLS descriptors (exe keeps index 0 above;
 * modules register in main.c BEFORE rt_thread_init so the main thread's
 * template copies happen in rt_thread_setup like every guest thread). */
#define MAX_MODULE_TLS 8
static struct { uint32_t base, start, len, zero, callbacks; int index; } MOD_TLS[MAX_MODULE_TLS];
static int N_MOD_TLS;

void rt_register_module_tls(uint32_t base) {
    uint32_t nt = base + rd32(base + 0x3c);
    uint32_t tls = rd32(nt + 24 + 96 + 8 * 9);  // data directory 9 (TLS), RVA
    if (!tls) return;  // module without TLS: nothing to register
    if (N_MOD_TLS >= MAX_MODULE_TLS) { fprintf(stderr, "too many TLS modules\n"); exit(2); }
    tls += base;
    typeof(MOD_TLS[0]) *d = &MOD_TLS[N_MOD_TLS];
    d->base = base;
    d->start = rd32(tls);
    d->len = rd32(tls + 4) - d->start;
    d->callbacks = rd32(tls + 12);
    d->zero = rd32(tls + 16);
    d->index = 1 + N_MOD_TLS;  // exe occupies slot 0
    uint32_t idx_addr = rd32(tls + 8);
    if (idx_addr) wr32(idx_addr, (uint32_t)d->index);  // *AddressOfIndex
    N_MOD_TLS++;
}

static void rt_tls_run_callbacks(uint32_t cb_addr, uint32_t base, uint32_t reason) {
    if (!cb_addr) return;
    CPU *c = rt_thread_cpu;
    if (!c) return;
    for (uint32_t i = 0; ; i++) {
        uint32_t fn = rd32(cb_addr + 4 * i);
        if (!fn) break;
        call_guest(c, fn, 3, (uint32_t[]){base, reason, 0});
    }
}

void rt_tls_module_attach(uint32_t base) {
    for (int i = 0; i < N_MOD_TLS; i++)
        if (MOD_TLS[i].base == base) rt_tls_run_callbacks(MOD_TLS[i].callbacks, base, 1);  // DLL_PROCESS_ATTACH
}
void rt_tls_thread_attach(void) {
    for (int i = 0; i < N_MOD_TLS; i++) rt_tls_run_callbacks(MOD_TLS[i].callbacks, MOD_TLS[i].base, 2);  // DLL_THREAD_ATTACH
}
void rt_tls_thread_detach(void) {
    for (int i = 0; i < N_MOD_TLS; i++) rt_tls_run_callbacks(MOD_TLS[i].callbacks, MOD_TLS[i].base, 3);  // DLL_THREAD_DETACH
}

/* Slot generation state (gate-gated reuse; all zero/no-op when off). */
static uint32_t SLOT_GEN[MAX_THREADS];
#ifdef LIFT_THREAD_SLOT_REUSE  // cont56: -Werror clean when gate off (unused otherwise)
static uint8_t SLOT_INUSE[MAX_THREADS];
static uint8_t SLOT_PINDEAD[MAX_THREADS];  // cont72: release deferred while handle pins outstanding
static uint8_t SLOT_RESERVED[MAX_THREADS];  // cont70: explicit reserved state (set at reserve, cleared at release)
static int SLOT_FREE_STACK[MAX_THREADS];
static int SLOT_FREE_N;
static pthread_mutex_t SLOT_LOCK = PTHREAD_MUTEX_INITIALIZER;
#endif
uint32_t rt_thread_generation(int n) {
    if (n < 0 || n >= MAX_THREADS) return 0;
    return __atomic_load_n(&SLOT_GEN[n], __ATOMIC_ACQUIRE);
}
void rt_slot_hold_dead(int n) {  // cont72: slot stays reserved-dead (not on free stack) until last unpin
    (void)n;  // gate-off: body empty (keeps -Werror clean)
#ifdef LIFT_THREAD_SLOT_REUSE
    if (n < 0 || n >= MAX_THREADS) return;
    pthread_mutex_lock(&SLOT_LOCK);
    if (SLOT_INUSE[n]) { SLOT_INUSE[n] = 0; SLOT_PINDEAD[n] = 1; }
    pthread_mutex_unlock(&SLOT_LOCK);
#endif
}
void rt_slot_release_pinned_dead(int n) {  // cont72: complete the deferred release exactly once
    (void)n;
#ifdef LIFT_THREAD_SLOT_REUSE
    if (n < 0 || n >= MAX_THREADS) return;
    pthread_mutex_lock(&SLOT_LOCK);
    if (SLOT_PINDEAD[n] && !SLOT_INUSE[n]) {
        SLOT_PINDEAD[n] = 0;
        __atomic_store_n(&SLOT_RESERVED[n], 0, __ATOMIC_RELEASE);
        SLOT_FREE_STACK[SLOT_FREE_N++] = n;
    }
    pthread_mutex_unlock(&SLOT_LOCK);
#endif
}
/* Cont71: reserved is _Atomic-accessed (acq_rel ops); still_valid
 * snapshots (allocator gen, reserved, occupant gen) without SLOT_LOCK.
 * Lock order audit: SLOT_LOCK is a leaf (never held while taking any
 * Thread mutex — reserve/release touch only SLOT_* state); the
 * sentinel-mutex -> SLOT_LOCK nesting in thread_mark_released is the
 * only nesting and always in that order; t->m holders never take
 * SLOT_LOCK or sentinel mutexes. Torn snapshots can false-negative
 * (fail-closed) during transitions, never false-positive: validity
 * needs all three fields equal to the TID's generation at one
 * instant, which only holds during actual occupancy. */
int rt_slot_reserved(int n) {  // cont71 accessor for thread_still_valid (1 = no reserved-state concept gate-off)
    if (n < 0 || n >= MAX_THREADS) return 0;
#ifdef LIFT_THREAD_SLOT_REUSE
    return __atomic_load_n(&SLOT_RESERVED[n], __ATOMIC_ACQUIRE);
#else
    return 1;
#endif
}
void rt_thread_release(int n) {
#ifdef LIFT_THREAD_SLOT_REUSE
    if (n < 0 || n >= MAX_THREADS) return;
    pthread_mutex_lock(&SLOT_LOCK);
    if (SLOT_INUSE[n]) {
        SLOT_INUSE[n] = 0;
        __atomic_store_n(&SLOT_RESERVED[n], 0, __ATOMIC_RELEASE);  // cont71: atomic reserved (readers snapshot without SLOT_LOCK)
        SLOT_FREE_STACK[SLOT_FREE_N++] = n;
    }
    pthread_mutex_unlock(&SLOT_LOCK);
#else
    (void)n;  // gate off: monotonic allocation, slots never reused (identical legacy behavior)
#endif
}
int rt_thread_reserve(void) {
#ifdef LIFT_THREAD_SLOT_REUSE
    pthread_mutex_lock(&SLOT_LOCK);
    int n;
    if (SLOT_FREE_N > 0) {
        n = SLOT_FREE_STACK[--SLOT_FREE_N];
        /* Cont65 wrap policy: generation lives in TID bits >=12 (20 bits
         * before 32-bit wrap aliases generation 0). Fail closed at the
         * bound instead of ever aliasing a stale TID to a new occupant. */
        if (__atomic_load_n(&SLOT_GEN[n], __ATOMIC_ACQUIRE) >= ((1u << 20) - 1)) {
            fprintf(stderr, "thread slot generation wrap bound reached for slot %d (fail-closed)\n", n);
            exit(2);
        }
        __atomic_add_fetch(&SLOT_GEN[n], 1, __ATOMIC_ACQ_REL);  // new generation: stale TIDs no longer resolve here
    } else {
        n = NTHREADS;
        if (n >= MAX_THREADS) {
            pthread_mutex_unlock(&SLOT_LOCK);
            fprintf(stderr, "too many guest threads\n");
            exit(2);
        }
        NTHREADS++;
        __atomic_store_n(&SLOT_GEN[n], 0, __ATOMIC_RELEASE);
    }
    SLOT_INUSE[n] = 1;  // cont71: gen bump happened above; stamp reserved (RELEASE) BEFORE occupant publish (spawn)
    __atomic_store_n(&SLOT_RESERVED[n], 1, __ATOMIC_RELEASE);
    pthread_mutex_unlock(&SLOT_LOCK);
    return n;
#else
    int n = __atomic_fetch_add(&NTHREADS, 1, __ATOMIC_RELAXED);
    if (n >= MAX_THREADS) { fprintf(stderr, "too many guest threads\n"); exit(2); }
    return n;
#endif
}

uint32_t rt_thread_init(CPU *c) { return rt_thread_setup(c, rt_thread_reserve()); }

uint32_t rt_thread_setup(CPU *c, int n) {
    uint32_t guard = STACKS_LO + STACK_SLOT * n, lo = guard + STACK_GUARD, hi = lo + STACK_SIZE;
    if (mprotect(P(guard), STACK_GUARD, PROT_NONE)) { perror("mprotect"); exit(2); }

    uint32_t teb = TEBS_LO + TEB_SLOT * n, tls_array = teb + 0x1000;
    wr32(teb + TEB_EXCEPTION_LIST, 0xffffffff);
    wr32(teb + TEB_STACK_BASE, hi);
    wr32(teb + TEB_STACK_LIMIT, lo);
    wr32(teb + TEB_SELF, teb);
    wr32(teb + TEB_PID, GUEST_PID);
    wr32(teb + TEB_TID, THREAD_TID(n));
    wr32(teb + TEB_TLS_POINTER, tls_array);
    wr32(teb + TEB_PEB, PEB_ADDR);
    if (TLS_LEN + TLS_ZERO) {
        uint32_t block = heap_calloc(1, TLS_LEN + TLS_ZERO);
        if (!block) { fprintf(stderr, "out of guest heap for TLS\n"); exit(2); }
        memcpy(P(block), P(TLS_START), TLS_LEN);
        wr32(tls_array, block);
    }
    for (int i = 0; i < N_MOD_TLS; i++) {  // cont65: per-module template copies at this thread's indexes
        typeof(MOD_TLS[0]) *d = &MOD_TLS[i];
        if (!d->len && !d->zero) continue;
        uint32_t block = heap_calloc(1, d->len + d->zero);
        if (!block) { fprintf(stderr, "out of guest heap for module TLS\n"); exit(2); }
        memcpy(P(block), P(d->start), d->len);
        wr32(tls_array + 4 * (uint32_t)d->index, block);
    }
    c->esp = hi;
    c->fs_base = teb;
    memset(c->k, 0, sizeof c->k);  // opmask registers reset to zero per guest thread (cont34)
    c->mxcsr = 0x1f80;  // guest MXCSR reset value (lift spike)
    rt_thread_cpu = c;
    return teb;
}
