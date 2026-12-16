#include "kernel32.h"

#include <errno.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <time.h>
#include <unistd.h>

#include "crash.h"  // cont68: rt_crash_hook for OOM fail-closed path
#include "heap.h"
#include "hle.h"
#include "host.h"
#include "opengl32.h"
#include "proc.h"
#include "sched.h"
#include "sync.h"

enum { HEAP_ZERO_MEMORY = 0x8, HEAP_REALLOC_IN_PLACE_ONLY = 0x10 };

HOST_STDCALL(kernel32, GetProcessHeap, 0) { ret_i32(c, PROCESS_HEAP); }

HOST_STDCALL(kernel32, HeapAlloc, 12) {  // (heap, flags, bytes)
    ret_i32(c, ARG(1) & HEAP_ZERO_MEMORY ? heap_calloc(1, ARG(2)) : heap_alloc(ARG(2)));
}

HOST_STDCALL(kernel32, HeapFree, 12) {  // (heap, flags, mem)
    heap_free(ARG(2));
    ret_i32(c, 1);
}

HOST_STDCALL(kernel32, HeapReAlloc, 16) {  // (heap, flags, mem, bytes)
    uint32_t flags = ARG(1), p = ARG(2), size = ARG(3);
    if (!p) return ret_i32(c, 0);
    uint32_t old = heap_size(p);
    uint32_t q = flags & HEAP_REALLOC_IN_PLACE_ONLY ? heap_resize(p, size) : heap_realloc(p, size);
    if (q && (flags & HEAP_ZERO_MEMORY) && size > old) memset(P(q + old), 0, size - old);
    ret_i32(c, q);
}

HOST_STDCALL(kernel32, HeapSize, 12) { ret_i32(c, heap_size(ARG(2))); }  // (heap, flags, mem)

HOST_STDCALL(kernel32, GetCurrentProcessId, 0) { ret_i32(c, GUEST_PID); }
HOST_STDCALL(kernel32, GetCurrentThreadId, 0) { ret_i32(c, rd32(c->fs_base + TEB_TID)); }
HOST_STDCALL(kernel32, IsDebuggerPresent, 0) { ret_i32(c, 0); }

HOST_STDCALL(kernel32, GetLastError, 0) { ret_i32(c, rd32(c->fs_base + TEB_LAST_ERROR)); }
HOST_STDCALL(kernel32, SetLastError, 4) { wr32(c->fs_base + TEB_LAST_ERROR, ARG(0)); }

HOST_STDCALL(kernel32, EncodePointer, 4) { ret_i32(c, ARG(0)); }
HOST_STDCALL(kernel32, DecodePointer, 4) { ret_i32(c, ARG(0)); }

HOST_STDCALL(kernel32, IsProcessorFeaturePresent, 4) {
    enum { PF_COMPARE_EXCHANGE_DOUBLE = 2, PF_MMX = 3, PF_XMMI = 6, PF_RDTSC = 8, PF_XMMI64 = 10 };
    uint32_t f = ARG(0);
    ret_i32(c, f == PF_COMPARE_EXCHANGE_DOUBLE || f == PF_MMX || f == PF_XMMI || f == PF_RDTSC || f == PF_XMMI64);
}

enum { FILETIME_UNIX_EPOCH_SECS = 11644473600u };
HOST_STDCALL(kernel32, GetSystemTimeAsFileTime, 4) {
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    wr64(ARG(0), ((uint64_t)ts.tv_sec + FILETIME_UNIX_EPOCH_SECS) * 10000000 + ts.tv_nsec / 100);
}
static void wr_systemtime(uint32_t st, const struct tm *tm, uint32_t ms) {
    uint16_t v[8] = {tm->tm_year + 1900, tm->tm_mon + 1, tm->tm_wday, tm->tm_mday, tm->tm_hour, tm->tm_min,
                     tm->tm_sec, ms};
    for (int i = 0; i < 8; i++) wr16(st + 2 * i, v[i]);
}
HOST_STDCALL(kernel32, FileTimeToSystemTime, 8) {
    uint64_t ft = rd64(ARG(0));
    time_t secs = (time_t)(ft / 10000000) - FILETIME_UNIX_EPOCH_SECS;
    struct tm tm;
    if (ft >> 63 || !gmtime_r(&secs, &tm)) return ret_i32(c, 0);
    wr_systemtime(ARG(1), &tm, ft / 10000 % 1000);
    ret_i32(c, 1);
}
HOST_STDCALL(kernel32, GetLocalTime, 4) {
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    struct tm tm;
    localtime_r(&ts.tv_sec, &tm);
    wr_systemtime(ARG(0), &tm, ts.tv_nsec / 1000000);
}
HOST_STDCALL(kernel32, GetSystemTime, 4) {
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    struct tm tm;
    gmtime_r(&ts.tv_sec, &tm);
    wr_systemtime(ARG(0), &tm, ts.tv_nsec / 1000000);
}
HOST_STDCALL(kernel32, SystemTimeToTzSpecificLocalTime, 12) {
    uint32_t u = ARG(1);
    struct tm tm = {.tm_year = rd16(u) - 1900, .tm_mon = rd16(u + 2) - 1, .tm_mday = rd16(u + 6),
                    .tm_hour = rd16(u + 8), .tm_min = rd16(u + 10), .tm_sec = rd16(u + 12)};
    time_t secs = timegm(&tm);
    if (ARG(0) || !localtime_r(&secs, &tm)) return ret_i32(c, 0);
    wr_systemtime(ARG(2), &tm, rd16(u + 14));
    ret_i32(c, 1);
}
HOST_STDCALL(kernel32, QueryPerformanceCounter, 4) {
    wr64(ARG(0), clock_gettime_nsec_np(CLOCK_UPTIME_RAW));
    ret_i32(c, 1);
}
HOST_STDCALL(kernel32, QueryPerformanceFrequency, 4) {
    wr64(ARG(0), 1000000000);
    ret_i32(c, 1);
}
HOST_STDCALL(winmm, timeBeginPeriod, 4) { ret_i32(c, 0); }
HOST_STDCALL(winmm, timeGetTime, 0) {  // lift spike: wrapping monotonic ms (consistent with QPC epoch)
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    ret_i32(c, (uint32_t)(ts.tv_sec * 1000 + ts.tv_nsec / 1000000));
}

enum { CS_RECURSION = 8, CS_OWNER = 12, CS_MUTEX = 16, CS_SPIN = 20 };

void cs_init(uint32_t cs) {
    memset(P(cs), 0, 24);
    wr32(cs + 4, 0xffffffff);  // LockCount: -1 = unlocked
    wr32(cs + CS_MUTEX, sync_new());
}
static pthread_mutex_t *cs_mutex(uint32_t cs) { return &sync_get(rd32(cs + CS_MUTEX))->m; }
static void cs_acquired(CPU *c, uint32_t cs) {
    wr32(cs + CS_OWNER, rd32(c->fs_base + TEB_TID));
    wr32(cs + CS_RECURSION, rd32(cs + CS_RECURSION) + 1);
}

HOST_STDCALL(kernel32, InitializeCriticalSection, 4) { cs_init(ARG(0)); }
HOST_STDCALL(kernel32, InitializeCriticalSectionAndSpinCount, 8) { cs_init(ARG(0)); ret_i32(c, 1); }
HOST_STDCALL(kernel32, InitializeCriticalSectionEx, 12) { cs_init(ARG(0)); ret_i32(c, 1); }
HOST_STDCALL(kernel32, EnterCriticalSection, 4) {
    pthread_mutex_lock(cs_mutex(ARG(0)));
    cs_acquired(c, ARG(0));
}
HOST_STDCALL(kernel32, TryEnterCriticalSection, 4) {
    int ok = !pthread_mutex_trylock(cs_mutex(ARG(0)));
    if (ok) cs_acquired(c, ARG(0));
    ret_i32(c, ok);
}
HOST_STDCALL(kernel32, LeaveCriticalSection, 4) {
    uint32_t cs = ARG(0), n = rd32(cs + CS_RECURSION) - 1;
    wr32(cs + CS_RECURSION, n);
    if (!n) wr32(cs + CS_OWNER, 0);
    pthread_mutex_unlock(cs_mutex(cs));
}
HOST_STDCALL(kernel32, DeleteCriticalSection, 4) {
    sync_free(rd32(ARG(0) + CS_MUTEX));
    wr32(ARG(0) + CS_MUTEX, 0);
}
HOST_STDCALL(kernel32, SetCriticalSectionSpinCount, 8) {
    uint32_t old = rd32(ARG(0) + CS_SPIN);
    wr32(ARG(0) + CS_SPIN, ARG(1));
    ret_i32(c, old);
}

/* Cont66/67 TRUE SRWLock + ConditionVariable semantics. SRW state per
 * sync id: reader count (unbounded), writer owner+depth, writer-waiting
 * count, linked-list per-thread shared holders (allocated on demand;
 * counts are authoritative). Fairness: writer preference for NEW
 * readers (prevents writer starvation; deviates from Windows'
 * roughly-fair queue, documented) — already-counted threads bypass
 * the queue on recursive shared acquire (no writer-preference
 * self-deadlock). Writer recursion by the owner is TRACKED (depth++).
 * Shared->exclusive UPGRADE blocks per SDM (caller's own shared count
 * keeps readers>0: self-deadlock by design, matched cont67).
 * Storage mirrors CS: guest word = sync-pool id, lazy alloc. */
static pthread_mutex_t SRW_CV_INIT_LOCK = PTHREAD_MUTEX_INITIALIZER;
static int CV_WAITERS[1 << 16];  // indexed by sync id
/* Cont67: shared holds are COUNT-based (unbounded readers); per-thread
 * tracking is a linked-list holder set allocated on demand — correctness
 * (counts) never depends on any table capacity. */
typedef struct SharedHolder { uint32_t tid; int count; struct SharedHolder *next; } SharedHolder;
typedef struct { int readers, writer_depth, writers_waiting; uint32_t writer_tid; SharedHolder *holders; } SrwState;
static SrwState *SRW_TAB[1 << 16];  // by sync id, lazily calloc'd
static Sync *sync_word_of(uint32_t word_addr) {
    uint32_t id = rd32(word_addr);
    if (!id) {
        pthread_mutex_lock(&SRW_CV_INIT_LOCK);
        id = rd32(word_addr);
        if (!id) { id = sync_new(); wr32(word_addr, id); }
        pthread_mutex_unlock(&SRW_CV_INIT_LOCK);
    }
    return sync_get(id);
}
/* Cont68 OOM policy for void-return acquires: allocation failure must
 * NEVER return unprotected. Report via the guest trap hook (crash.c
 * note) and exit 86 (distinct fail-closed family: trap teardown uses
 * 3/4, sync-pool exhaustion 6). Audited paths: SRW state alloc,
 * shared-holder alloc (acquire + CV reacquire), sync_word_of pools
 * (sync_new exits(6) itself). */
static void nf_oom_fail(const char *where) {
    fprintf(stderr, "[kernel32] OOM in %s: fail-closed (guest trap report + exit 86; guest never continues unlocked)\n", where);
    fflush(stderr);
    if (rt_crash_hook) rt_crash_hook(where, rt_thread_cpu, 0);
    _exit(86);
}
static SrwState *srw_state_of(uint32_t srw) {
    (void)sync_word_of(srw);
    uint32_t id = rd32(srw);
    SrwState *st;
    pthread_mutex_lock(&SRW_CV_INIT_LOCK);
    st = SRW_TAB[id];
    if (!st) { st = calloc(1, sizeof *st); if (!st) { pthread_mutex_unlock(&SRW_CV_INIT_LOCK); nf_oom_fail("SRWLock state allocation"); } SRW_TAB[id] = st; }
    pthread_mutex_unlock(&SRW_CV_INIT_LOCK);
    return st;
}
static uint32_t nf_cur_tid(CPU *c) { return rd32(c->fs_base + TEB_TID); }
static SharedHolder *srw_holder_find(SrwState *st, uint32_t tid) {
    for (SharedHolder *h = st->holders; h; h = h->next) if (h->tid == tid) return h;
    return NULL;
}
static int srw_shared_count(SrwState *st, uint32_t tid) {
    SharedHolder *h = srw_holder_find(st, tid);
    return h ? h->count : 0;
}
static int srw_shared_add_n(SrwState *st, uint32_t tid, int n) {  // caller holds state mutex; OOM -> nf_oom_fail (never returns -1 in practice)
    SharedHolder *h = srw_holder_find(st, tid);
    if (h) { h->count += n; return 0; }
    h = calloc(1, sizeof *h);
    if (!h) nf_oom_fail("SRWLock shared holder allocation");
    h->tid = tid; h->count = n; h->next = st->holders; st->holders = h;
    return 0;
}
static int srw_shared_add(SrwState *st, uint32_t tid) { return srw_shared_add_n(st, tid, 1); }
static int srw_shared_take_all(SrwState *st, uint32_t tid) {  // caller holds state mutex; returns + removes caller's whole count
    SharedHolder **pp = &st->holders;
    while (*pp) {
        if ((*pp)->tid == tid) {
            int cnt = (*pp)->count;
            SharedHolder *dead = *pp;
            *pp = dead->next;
            free(dead);
            return cnt;
        }
        pp = &(*pp)->next;
    }
    return 0;
}
static void srw_shared_dec(SrwState *st, uint32_t tid) {  // caller holds state mutex; frees node at zero
    SharedHolder **pp = &st->holders;
    while (*pp) {
        if ((*pp)->tid == tid && (*pp)->count > 0) {
            if (--(*pp)->count == 0) { SharedHolder *dead = *pp; *pp = dead->next; free(dead); }
            return;
        }
        pp = &(*pp)->next;
    }
}
void nf_srw_acquire_exclusive(CPU *c, uint32_t srw) {
    Sync *s = sync_word_of(srw);
    SrwState *st = srw_state_of(srw);
    uint32_t tid = nf_cur_tid(c);
    pthread_mutex_lock(&s->m);
    if (st->writer_tid == tid && st->writer_depth > 0) { st->writer_depth++; pthread_mutex_unlock(&s->m); return; }
    /* Cont67: shared->exclusive upgrade BLOCKS per SDM (the caller's own
     * shared count keeps readers>0, so this self-deadlocks exactly as on
     * Windows — matched semantics, no refusal shortcut). */
    st->writers_waiting++;
    while (st->readers > 0 || st->writer_tid) pthread_cond_wait(&s->cv, &s->m);
    st->writers_waiting--;
    st->writer_tid = tid; st->writer_depth = 1;
    pthread_mutex_unlock(&s->m);
}
void nf_srw_acquire_shared(CPU *c, uint32_t srw) {
    Sync *s = sync_word_of(srw);
    SrwState *st = srw_state_of(srw);
    uint32_t tid = nf_cur_tid(c);
    pthread_mutex_lock(&s->m);
    /* Cont67: already-counted threads (and the exclusive owner) bypass
     * the writer queue — recursive shared acquire can never self-deadlock
     * behind a waiting writer. New readers respect writer preference. */
    if (!srw_shared_count(st, tid) && !(st->writer_tid == tid && st->writer_depth > 0)) {
        while (st->writer_tid || st->writers_waiting > 0) pthread_cond_wait(&s->cv, &s->m);
    }
    if (srw_shared_add(st, tid)) {
        fprintf(stderr, "[kernel32] SRWLock shared holder alloc failed for tid %#x (acquire refused)\n", tid);
        wr32(c->fs_base + TEB_LAST_ERROR, 8);
        pthread_mutex_unlock(&s->m);
        return;
    }
    st->readers++;
    pthread_mutex_unlock(&s->m);
}
int nf_srw_try_acquire_exclusive(CPU *c, uint32_t srw) {
    Sync *s = sync_word_of(srw);
    SrwState *st = srw_state_of(srw);
    uint32_t tid = nf_cur_tid(c);
    pthread_mutex_lock(&s->m);
    int ok = 0;
    if (st->writer_tid == tid && st->writer_depth > 0) { st->writer_depth++; ok = 1; }
    else if (!st->readers && !st->writer_tid && !srw_shared_count(st, tid)) { st->writer_tid = tid; st->writer_depth = 1; ok = 1; }
    pthread_mutex_unlock(&s->m);
    return ok;
}
int nf_srw_try_acquire_shared(CPU *c, uint32_t srw) {
    Sync *s = sync_word_of(srw);
    SrwState *st = srw_state_of(srw);
    uint32_t tid = nf_cur_tid(c);
    pthread_mutex_lock(&s->m);
    int ok = 0;
    if (srw_shared_count(st, tid) > 0 || (st->writer_tid == tid && st->writer_depth > 0) || (!st->writer_tid && !st->writers_waiting)) {
        if (!srw_shared_add(st, tid)) { st->readers++; ok = 1; }  // cont67: counted-thread bypass matches acquire path
    }
    pthread_mutex_unlock(&s->m);
    return ok;
}
void nf_srw_release_exclusive(CPU *c, uint32_t srw) {
    Sync *s = sync_word_of(srw);
    SrwState *st = srw_state_of(srw);
    uint32_t tid = nf_cur_tid(c);
    pthread_mutex_lock(&s->m);
    if (st->writer_tid != tid || !st->writer_depth) {
        fprintf(stderr, "[kernel32] SRWLock ReleaseExclusive by non-owner tid %#x refused\n", tid);
        wr32(c->fs_base + TEB_LAST_ERROR, 431);
        pthread_mutex_unlock(&s->m);
        return;
    }
    if (--st->writer_depth == 0) { st->writer_tid = 0; pthread_cond_broadcast(&s->cv); }
    pthread_mutex_unlock(&s->m);
}
void nf_srw_release_shared(CPU *c, uint32_t srw) {
    Sync *s = sync_word_of(srw);
    SrwState *st = srw_state_of(srw);
    uint32_t tid = nf_cur_tid(c);
    pthread_mutex_lock(&s->m);
    if (!srw_shared_count(st, tid)) {
        fprintf(stderr, "[kernel32] SRWLock ReleaseShared by non-holder tid %#x refused\n", tid);
        wr32(c->fs_base + TEB_LAST_ERROR, 431);
        pthread_mutex_unlock(&s->m);
        return;
    }
    srw_shared_dec(st, tid);
    if (--st->readers == 0) pthread_cond_broadcast(&s->cv);
    pthread_mutex_unlock(&s->m);
}
HOST_STDCALL(kernel32, InitializeSRWLock, 4) { (void)srw_state_of(ARG(0)); }
HOST_STDCALL(kernel32, AcquireSRWLockExclusive, 4) { nf_srw_acquire_exclusive(c, ARG(0)); }
HOST_STDCALL(kernel32, AcquireSRWLockShared, 4) { nf_srw_acquire_shared(c, ARG(0)); }
HOST_STDCALL(kernel32, ReleaseSRWLockExclusive, 4) { nf_srw_release_exclusive(c, ARG(0)); }
HOST_STDCALL(kernel32, ReleaseSRWLockShared, 4) { nf_srw_release_shared(c, ARG(0)); }
HOST_STDCALL(kernel32, TryAcquireSRWLockExclusive, 4) { ret_i32(c, nf_srw_try_acquire_exclusive(c, ARG(0))); }
HOST_STDCALL(kernel32, TryAcquireSRWLockShared, 4) { ret_i32(c, nf_srw_try_acquire_shared(c, ARG(0))); }
HOST_STDCALL(kernel32, InitializeConditionVariable, 4) { (void)sync_word_of(ARG(0)); }
void nf_cv_wake(CPU *c, uint32_t cvp, int all) {
    (void)c;
    Sync *s = sync_word_of(cvp);
    pthread_mutex_lock(&s->m);
    if (CV_WAITERS[rd32(cvp)]) { if (all) pthread_cond_broadcast(&s->cv); else pthread_cond_signal(&s->cv); }
    pthread_mutex_unlock(&s->m);
}
HOST_STDCALL(kernel32, WakeConditionVariable, 4) { nf_cv_wake(c, ARG(0), 0); ret_i32(c, 1); }
HOST_STDCALL(kernel32, WakeAllConditionVariable, 4) { nf_cv_wake(c, ARG(0), 1); ret_i32(c, 1); }
static int cv_wait_timed(Sync *s, uint32_t ms) {  // caller holds s->m; returns 0 ok, 1 timeout
    if (ms == 0xffffffffu) return pthread_cond_wait(&s->cv, &s->m) != 0;
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    ts.tv_sec += ms / 1000;
    ts.tv_nsec += (long)(ms % 1000) * 1000000L;
    while (ts.tv_nsec >= 1000000000L) { ts.tv_sec++; ts.tv_nsec -= 1000000000L; }
    return pthread_cond_timedwait(&s->cv, &s->m, &ts) == ETIMEDOUT;
}
int nf_cv_sleep_srw(CPU *c, uint32_t cvp, uint32_t srw, uint32_t ms, uint32_t flags) {
    Sync *cv = sync_word_of(cvp);
    uint32_t cvid = rd32(cvp), tid = nf_cur_tid(c);
    Sync *sl = sync_word_of(srw);
    SrwState *st = srw_state_of(srw);
    int shared_mode = (flags & 1u) != 0;  // CONDITION_VARIABLE_LOCKMODE_SHARED (actual flags arg, cont68)
    pthread_mutex_lock(&cv->m);
    pthread_mutex_lock(&sl->m);
    if (shared_mode) {
        /* Cont68: release ALL of this thread's shared counts (not one),
         * wait, reacquire the full count respecting writer state. A
         * queued writer can therefore never deadlock against counts
         * the sleeper still holds. */
        int cnt = srw_shared_count(st, tid);
        if (!cnt) {
            pthread_mutex_unlock(&sl->m);
            pthread_mutex_unlock(&cv->m);
            fprintf(stderr, "[kernel32] SleepConditionVariableSRWLock(shared) by non-shared-holder tid %#x refused (last-error 431)\n", tid);
            wr32(c->fs_base + TEB_LAST_ERROR, 431);
            return 0;
        }
        CV_WAITERS[cvid]++;
        srw_shared_take_all(st, tid);
        st->readers -= cnt;
        pthread_cond_broadcast(&sl->cv);
        pthread_mutex_unlock(&sl->m);  // SRW released while holding CV mutex: no lost wakeup
        int timeout = cv_wait_timed(cv, ms);
        pthread_mutex_unlock(&cv->m);
        pthread_mutex_lock(&sl->m);
        while (st->writer_tid || st->writers_waiting > 0) pthread_cond_wait(&sl->cv, &sl->m);
        srw_shared_add_n(st, tid, cnt);  // OOM -> nf_oom_fail inside (never returns unprotected)
        st->readers += cnt;
        pthread_mutex_unlock(&sl->m);
        pthread_mutex_lock(&cv->m);
        CV_WAITERS[cvid]--;
        pthread_mutex_unlock(&cv->m);
        if (timeout) wr32(c->fs_base + TEB_LAST_ERROR, 1460);  // ERROR_TIMEOUT
        return !timeout;
    }
    if (!(st->writer_tid == tid && st->writer_depth > 0)) {
        pthread_mutex_unlock(&sl->m);
        pthread_mutex_unlock(&cv->m);
        fprintf(stderr, "[kernel32] SleepConditionVariableSRWLock by non-exclusive-owner tid %#x refused (last-error 431)\n", tid);
        wr32(c->fs_base + TEB_LAST_ERROR, 431);
        return 0;
    }
    int saved_depth = st->writer_depth;
    CV_WAITERS[cvid]++;
    st->writer_tid = 0; st->writer_depth = 0;
    pthread_cond_broadcast(&sl->cv);
    pthread_mutex_unlock(&sl->m);  // SRW released while holding CV mutex: no lost wakeup
    int timeout = cv_wait_timed(cv, ms);
    pthread_mutex_unlock(&cv->m);
    pthread_mutex_lock(&sl->m);
    while (st->readers > 0 || st->writer_tid) pthread_cond_wait(&sl->cv, &sl->m);
    st->writer_tid = tid; st->writer_depth = saved_depth;
    pthread_mutex_unlock(&sl->m);
    pthread_mutex_lock(&cv->m);
    CV_WAITERS[cvid]--;
    pthread_mutex_unlock(&cv->m);
    if (timeout) wr32(c->fs_base + TEB_LAST_ERROR, 1460);  // ERROR_TIMEOUT
    return !timeout;
}
int nf_cv_sleep_cs(CPU *c, uint32_t cvp, uint32_t cs, uint32_t ms) {
    Sync *cv = sync_word_of(cvp);
    uint32_t cvid = rd32(cvp);
    pthread_mutex_t *lock = cs_mutex(cs);
    uint32_t rec = rd32(cs + CS_RECURSION) ? rd32(cs + CS_RECURSION) : 1;
    pthread_mutex_lock(&cv->m);
    CV_WAITERS[cvid]++;
    /* Cont66 race fix: clear owner/recursion fields BEFORE unlocking
     * the host CS mutex (still own the CS here), so no other thread
     * can observe a torn owner/recursion pair mid-handoff. */
    wr32(cs + CS_RECURSION, 0);
    wr32(cs + CS_OWNER, 0);
    for (uint32_t i = 0; i < rec; i++) pthread_mutex_unlock(lock);
    int timeout = cv_wait_timed(cv, ms);
    pthread_mutex_unlock(&cv->m);
    for (uint32_t i = 0; i < rec; i++) pthread_mutex_lock(lock);
    wr32(cs + CS_RECURSION, rec);
    wr32(cs + CS_OWNER, nf_cur_tid(c));
    pthread_mutex_lock(&cv->m);
    CV_WAITERS[cvid]--;
    pthread_mutex_unlock(&cv->m);
    if (timeout) wr32(c->fs_base + TEB_LAST_ERROR, 1460);  // ERROR_TIMEOUT
    return !timeout;
}
HOST_STDCALL(kernel32, SleepConditionVariableSRWLock, 16) { ret_i32(c, nf_cv_sleep_srw(c, ARG(0), ARG(1), ARG(2), ARG(3))); }  // cont68: flags passed through
HOST_STDCALL(kernel32, SleepConditionVariableCS, 12) { ret_i32(c, nf_cv_sleep_cs(c, ARG(0), ARG(1), ARG(2))); }

HOST_STDCALL(kernel32, DisableThreadLibraryCalls, 4) { ret_i32(c, 1); }

enum { HLE_MODULES_LO = 0xE0000000u, ERROR_MOD_NOT_FOUND = 126, ERROR_PROC_NOT_FOUND = 127 };
static const char *const HLE_DLLS[] = {
    "kernel32.dll", "user32.dll", "gdi32.dll", "opengl32.dll", "shell32.dll", "shlwapi.dll", "ole32.dll",
    "winmm.dll", "wininet.dll", "ws2_32.dll", "comdlg32.dll", "msvcr120.dll",
    "SDL2.dll", "lua51.dll", "fmod.dll", "fmodstudio.dll", "Galaxy.dll", "steam_api.dll",
};
enum { NHLE_DLLS = sizeof HLE_DLLS / sizeof *HLE_DLLS };

/* Lift spike: fiber-local storage, reached by FMOD attach via the
 * api-ms-win-core-synch API-set probe. Process-wide index allocation;
 * per-guest-thread values keyed by the thread's CPU block. Callbacks are
 * invoked on FlsFree (calling thread's value) and at guest thread exit
 * (fls_thread_exit from thread.c); indices are bitmap-allocated and
 * reusable after FlsFree. */
enum { FLS_MAX = 64 };
static uint32_t FLS_VALS[MAX_THREADS][FLS_MAX];
static CPU *FLS_CPUS[MAX_THREADS];
static int NFLS_CPUS;
static uint32_t FLS_CALLBACKS[FLS_MAX];  // guest callback per index (0 = none)
static uint64_t FLS_ALLOC_MASK;          // allocated-index bitmap (reusable after FlsFree)
static pthread_mutex_t FLS_LOCK = PTHREAD_MUTEX_INITIALIZER;  // serializes all table/bitmap access
static int fls_slot_locked(CPU *c) {  // caller holds FLS_LOCK; creates slot if absent
    for (int i = 0; i < NFLS_CPUS; i++)
        if (FLS_CPUS[i] == c) return i;
    if (NFLS_CPUS >= MAX_THREADS) return -1;
    FLS_CPUS[NFLS_CPUS] = c;
    memset(FLS_VALS[NFLS_CPUS], 0, sizeof FLS_VALS[0]);
    return NFLS_CPUS++;
}
static int fls_find_slot_locked(CPU *c) {  // caller holds FLS_LOCK
    for (int i = 0; i < NFLS_CPUS; i++)
        if (FLS_CPUS[i] == c) return i;
    return -1;
}
/* Invoke one FLS callback on its owning thread's CPU (guest stdcall, 1 arg).
 * NEVER called with FLS_LOCK held (callbacks are guest code and may
 * reenter FLS APIs). */
static void fls_invoke(CPU *c, uint32_t cb, uint32_t val) {
    if (cb) call_guest(c, cb, 1, (uint32_t[]){val});
}
static int FLS_EXIT_BOUND_HIT;  // sticky: exit-cleanup pass bound exhausted (test-visible)
static int FLS_EXIT_FAILED_COUNT;  // process-level verdict counter (atomic via __atomic ops)
int fls_exit_failed_count(void) { return __atomic_load_n(&FLS_EXIT_FAILED_COUNT, __ATOMIC_ACQUIRE); }
/* Thread-exit FLS teardown (thread.c entry wrapper + mixer worker exit):
 * repeat snapshot+clear+invoke passes until this thread has no values
 * left — a callback may FlsSetValue again during invocation (recreating
 * its CPU slot), which the next pass then cleans. Bounded at 4 passes;
 * on bound exhaustion remaining values are cleared without invocation,
 * FLS_EXIT_BOUND_HIT latches, and the slot is reclaimed regardless
 * (swap-remove, so a future CPU at this address cannot alias stale
 * values). Callbacks run outside FLS_LOCK (guest code may reenter). */
int fls_thread_exit(CPU *c) {
    int bound_hit = 0;
    for (int pass = 0; pass < 4; pass++) {
        uint32_t cbs[FLS_MAX], vals[FLS_MAX];
        int n = 0;
        pthread_mutex_lock(&FLS_LOCK);
        int s = fls_find_slot_locked(c);
        if (s < 0) { pthread_mutex_unlock(&FLS_LOCK); return bound_hit ? -1 : 0; }
        for (int i = 0; i < FLS_MAX; i++) {
            if (FLS_VALS[s][i]) { cbs[n] = FLS_CALLBACKS[i]; vals[n] = FLS_VALS[s][i]; n++; }
            FLS_VALS[s][i] = 0;
        }
        pthread_mutex_unlock(&FLS_LOCK);
        if (!n) break;
        for (int i = 0; i < n; i++) fls_invoke(c, cbs[i], vals[i]);
        if (pass == 3) {
            pthread_mutex_lock(&FLS_LOCK);
            int s2 = fls_find_slot_locked(c);
            int dirty_now = 0;
            if (s2 >= 0)
                for (int i = 0; i < FLS_MAX; i++)
                    if (FLS_VALS[s2][i]) { dirty_now = 1; FLS_EXIT_BOUND_HIT = 1; FLS_VALS[s2][i] = 0; }
            if (dirty_now) {
                bound_hit = 1;
                __atomic_add_fetch(&FLS_EXIT_FAILED_COUNT, 1, __ATOMIC_ACQ_REL);
                wr32(c->fs_base + TEB_LAST_ERROR, 87);
                fprintf(stderr, "[kernel32] FLS exit cleanup bound hit (4 passes): remaining values cleared without invocation (stale callback re-set loop); fls_exit_failed_count=%d\n", fls_exit_failed_count());
            }
            pthread_mutex_unlock(&FLS_LOCK);
        }
    }
    pthread_mutex_lock(&FLS_LOCK);
    int s = fls_find_slot_locked(c);
    if (s >= 0) {
        NFLS_CPUS--;
        if (s != NFLS_CPUS) {
            FLS_CPUS[s] = FLS_CPUS[NFLS_CPUS];
            memcpy(FLS_VALS[s], FLS_VALS[NFLS_CPUS], sizeof FLS_VALS[0]);
        }
        FLS_CPUS[NFLS_CPUS] = NULL;
        memset(FLS_VALS[NFLS_CPUS], 0, sizeof FLS_VALS[0]);
    }
    pthread_mutex_unlock(&FLS_LOCK);
    return bound_hit ? -1 : 0;
}
HOST_STDCALL(kernel32, FlsAlloc, 4) {  // (callback) -> index or FLS_OUT_OF_INDEXES (-1)
    uint32_t idx = FLS_MAX;
    pthread_mutex_lock(&FLS_LOCK);
    for (uint32_t i = 0; i < FLS_MAX; i++)
        if (!((FLS_ALLOC_MASK >> i) & 1u)) { idx = i; break; }
    if (idx < FLS_MAX) {
        FLS_ALLOC_MASK |= 1ull << idx;
        FLS_CALLBACKS[idx] = ARG(0);
    }
    pthread_mutex_unlock(&FLS_LOCK);
    ret_i32(c, idx < FLS_MAX ? (int32_t)idx : -1);
}
static int fls_idx_valid_locked(uint32_t idx) {  // caller holds FLS_LOCK
    return idx < FLS_MAX && ((FLS_ALLOC_MASK >> idx) & 1u);
}
HOST_STDCALL(kernel32, FlsGetValue, 4) {
    uint32_t v = 0;
    int valid = 0;
    pthread_mutex_lock(&FLS_LOCK);
    int s = fls_slot_locked(c);
    if (s >= 0 && fls_idx_valid_locked(ARG(0))) { v = FLS_VALS[s][ARG(0)]; valid = 1; }
    pthread_mutex_unlock(&FLS_LOCK);
    if (!valid) wr32(c->fs_base + TEB_LAST_ERROR, 87);
    ret_i32(c, (int32_t)v);
}
HOST_STDCALL(kernel32, FlsSetValue, 8) {
    int ok = 0;
    pthread_mutex_lock(&FLS_LOCK);
    int s = fls_slot_locked(c);
    if (s >= 0 && fls_idx_valid_locked(ARG(0))) { FLS_VALS[s][ARG(0)] = ARG(1); ok = 1; }
    pthread_mutex_unlock(&FLS_LOCK);
    if (!ok) wr32(c->fs_base + TEB_LAST_ERROR, 87);
    ret_i32(c, ok);
}
/* FlsFree ownership (documented choice): the callback is invoked ONLY for
 * the calling thread's value (cleared under lock BEFORE invocation, so a
 * reentrant callback observes 0). Other threads' values at this index are
 * cleared WITHOUT invocation (their callbacks are not run on a foreign
 * CPU); the index+callback are then freed for reuse. */
HOST_STDCALL(kernel32, FlsFree, 4) {
    uint32_t idx = ARG(0);
    if (idx >= FLS_MAX) { wr32(c->fs_base + TEB_LAST_ERROR, 87); return ret_i32(c, 0); }
    uint32_t cb = 0, own_val = 0;
    pthread_mutex_lock(&FLS_LOCK);
    if (!fls_idx_valid_locked(idx)) {  // unallocated: fail, no-op (no crash)
        pthread_mutex_unlock(&FLS_LOCK);
        wr32(c->fs_base + TEB_LAST_ERROR, 87);
        return ret_i32(c, 0);
    }
    int s = fls_find_slot_locked(c);
    cb = FLS_CALLBACKS[idx];
    if (s >= 0) { own_val = FLS_VALS[s][idx]; FLS_VALS[s][idx] = 0; }
    for (int t = 0; t < NFLS_CPUS; t++) FLS_VALS[t][idx] = 0;
    FLS_CALLBACKS[idx] = 0;
    FLS_ALLOC_MASK &= ~(1ull << idx);
    pthread_mutex_unlock(&FLS_LOCK);
    if (own_val) fls_invoke(c, cb, own_val);
    ret_i32(c, 1);
}

/* Lift spike: FMOD attach reads startup info (zeroed 68-byte
 * STARTUPINFO(A|W) with cb set; no std handles). */
HOST_STDCALL(kernel32, GetStartupInfoW, 4) {
    if (ARG(0)) { memset(P(ARG(0)), 0, 68); wr32(ARG(0), 68); }
    ret_i32(c, 1);
}
HOST_STDCALL(kernel32, GetStartupInfoA, 4) {
    if (ARG(0)) { memset(P(ARG(0)), 0, 68); wr32(ARG(0), 68); }
    ret_i32(c, 1);
}

/* Lift spike: S-list family (CRT/FMOD init). Header layout:
 * Next(32) | Depth(16) | Sequence(16); entry = { Next }.
 * Terra review hardening: all ops serialized under one host mutex
 * (linearizable; no guest callbacks inside, so no reentrancy risk) —
 * removes ABA and pop-reclaim races by construction. True entry
 * counts tracked host-side per header; guest Depth field saturates
 * at 0xffff (documented divergence only above 65535 entries).
 * Sequence increments on flush only (chosen behavior recorded here,
 * not claimed as exact Windows rule). Misaligned heads rejected
 * (return 0/NULL, memory untouched) instead of silently masking. */
static pthread_mutex_t SLIST_LOCK = PTHREAD_MUTEX_INITIALIZER;
/* REV9-tranche (Terra-1 finding 5): side table enlarged 64 -> 4096 and
 * exhaustion is FAIL-CLOSED: push/pop/flush on an untracked (exhausted)
 * header return 0 WITHOUT touching guest memory, instead of silently
 * writing an incorrect Depth. InitializeSListHead still zeroes the
 * guest header (Windows semantics) even if untracked — subsequent ops
 * on it then fail closed as above. Documented divergence beyond 4096
 * distinct headers in one process. */
enum { SLIST_MAX_HEADERS = 4096 };
static struct { uint32_t head, count; } SLIST_COUNTS[SLIST_MAX_HEADERS];
static int slist_slot(uint32_t head, int create) {
    for (int i = 0; i < SLIST_MAX_HEADERS; i++)
        if (SLIST_COUNTS[i].head == head) return i;
    if (!create) return -1;
    for (int i = 0; i < SLIST_MAX_HEADERS; i++)
        if (!SLIST_COUNTS[i].head) { SLIST_COUNTS[i].head = head; SLIST_COUNTS[i].count = 0; return i; }
    return -1;
}
static uint64_t slist_read(uint32_t h) { return __atomic_load_n((uint64_t *)P(h), __ATOMIC_ACQUIRE); }
static void slist_write(uint32_t h, uint64_t v) { __atomic_store_n((uint64_t *)P(h), v, __ATOMIC_RELEASE); }
static uint64_t slist_pack(uint32_t next, uint32_t count, uint32_t seq) {
    uint32_t d = count > 0xffff ? 0xffff : count;
    return (uint64_t)next | ((uint64_t)d << 32) | ((uint64_t)seq << 48);
}
HOST_STDCALL(kernel32, InitializeSListHead, 4) {
    if (ARG(0) & 7u) return;  // misaligned: documented no-op (returns void API)
    pthread_mutex_lock(&SLIST_LOCK);
    memset(P(ARG(0)), 0, 8);
    int slot = slist_slot(ARG(0), 1);
    if (slot >= 0) SLIST_COUNTS[slot].count = 0;
    pthread_mutex_unlock(&SLIST_LOCK);
    ret_i32(c, 1);
}
HOST_STDCALL(kernel32, InterlockedPushEntrySList, 8) {  // (head, entry) -> previous head entry or NULL
    uint32_t head = ARG(0), entry = ARG(1);
    if (head & 7u) return ret_i32(c, 0);
    pthread_mutex_lock(&SLIST_LOCK);
    int slot = slist_slot(head, 1);
    if (slot < 0) { pthread_mutex_unlock(&SLIST_LOCK); return ret_i32(c, 0); }  // exhausted: fail closed, memory untouched
    uint32_t count = SLIST_COUNTS[slot].count;
    uint64_t cur = slist_read(head);
    uint32_t prev = (uint32_t)cur;
    uint32_t seq = (uint32_t)(cur >> 48) & 0xffff;
    wr32(entry, prev);
    count++;
    slist_write(head, slist_pack(entry, count, seq));
    if (slot >= 0) SLIST_COUNTS[slot].count = count;
    pthread_mutex_unlock(&SLIST_LOCK);
    ret_i32(c, (int32_t)prev);
}
HOST_STDCALL(kernel32, InterlockedPopEntrySList, 4) {  // (head) -> entry or NULL
    uint32_t head = ARG(0);
    if (head & 7u) return ret_i32(c, 0);
    pthread_mutex_lock(&SLIST_LOCK);
    int slot = slist_slot(head, 1);
    if (slot < 0) { pthread_mutex_unlock(&SLIST_LOCK); return ret_i32(c, 0); }  // exhausted: fail closed, memory untouched
    uint32_t count = SLIST_COUNTS[slot].count;
    uint64_t cur = slist_read(head);
    uint32_t entry = (uint32_t)cur;
    uint32_t result = 0;
    if (entry) {
        uint32_t next = rd32(entry);  // safe: serialized, entry cannot be reclaimed mid-op
        uint32_t seq = (uint32_t)(cur >> 48) & 0xffff;
        if (count) count--;
        slist_write(head, slist_pack(next, count, seq));
        if (slot >= 0) SLIST_COUNTS[slot].count = count;
        result = entry;
    }
    pthread_mutex_unlock(&SLIST_LOCK);
    ret_i32(c, (int32_t)result);
}
HOST_STDCALL(kernel32, InterlockedFlushSList, 4) {  // (head) -> previous head entry or NULL; Next/Depth reset, Sequence++
    uint32_t head = ARG(0);
    if (head & 7u) return ret_i32(c, 0);
    pthread_mutex_lock(&SLIST_LOCK);
    int slot = slist_slot(head, 1);
    if (slot < 0) { pthread_mutex_unlock(&SLIST_LOCK); return ret_i32(c, 0); }  // exhausted: fail closed, memory untouched
    uint64_t cur = slist_read(head);
    uint32_t result = (uint32_t)cur;
    uint32_t seq = ((uint32_t)(cur >> 48) + 1) & 0xffff;
    slist_write(head, (uint64_t)seq << 48);
    if (slot >= 0) SLIST_COUNTS[slot].count = 0;
    pthread_mutex_unlock(&SLIST_LOCK);
    ret_i32(c, (int32_t)result);
}
HOST_STDCALL(kernel32, QueryDepthSList, 4) {
    if (ARG(0) & 7u) return ret_i32(c, 0);
    pthread_mutex_lock(&SLIST_LOCK);
    int slot = slist_slot(ARG(0), 0);
    uint32_t count = slot >= 0 ? SLIST_COUNTS[slot].count : 0;
    pthread_mutex_unlock(&SLIST_LOCK);
    ret_i32(c, (int32_t)(count > 0xffff ? 0xffff : count));
}

/* Lift spike: FMOD attach probes std handles right after startup info. */
HOST_STDCALL(kernel32, GetStdHandle, 4) { ret_i32(c, -1); }  // INVALID_HANDLE_VALUE: no console
HOST_STDCALL(kernel32, SetStdHandle, 8) { ret_i32(c, 1); }
HOST_STDCALL(kernel32, GetConsoleMode, 8) {  // (handle, *mode)
    wr32(c->fs_base + TEB_LAST_ERROR, 6);  // ERROR_INVALID_HANDLE
    ret_i32(c, 0);
}

/* Lift spike primitive 12: module handle/file-name family. */
static const struct { const char *name; uint32_t size; } GUEST_MODULES[] = {
    {"noita.exe", 0xee9000}, {"msvcp120.dll", 0x71000}, {"msvcr120.dll", 0xee000},
    {"lua51.dll", 0x5a000}, {"fmod.dll", 0x1bc000}, {"fmodstudio.dll", 0x114000},
    {"Galaxy.dll", 0x9c7000}, {"SDL2.dll", 0xfd000},
};
static uint32_t module_resolve_name(const char *name) {
    if (!name || !*name) return 0x400000;  // EXE_BASE (main.c)
    const char *slash = strrchr(name, '\\');
    if (!slash) slash = strrchr(name, '/');
    const char *base_name = slash ? slash + 1 : name;
    char dll[256];
    snprintf(dll, sizeof dll, "%s%s", base_name, strchr(base_name, '.') ? "" : ".dll");
    uint32_t b = rt_module_base(dll);
    if (b) return b;
    if (!strcasecmp(dll, "noita.exe")) return 0x400000;
    const char *hle = !strncasecmp(dll, "api-ms-win-", 11) ? "kernel32.dll" : dll;
    for (uint32_t i = 0; i < NHLE_DLLS; i++)
        if (!strcasecmp(HLE_DLLS[i], hle)) return HLE_MODULES_LO + 0x10000 * i;
    return 0;
}
static uint32_t module_resolve_addr(uint32_t addr) {
    for (unsigned i = 0; i < sizeof GUEST_MODULES / sizeof *GUEST_MODULES; i++) {
        uint32_t b = rt_module_base(GUEST_MODULES[i].name);
        if (!b) b = !strcasecmp(GUEST_MODULES[i].name, "noita.exe") ? 0x400000u : 0;
        if (b && addr >= b && addr < b + GUEST_MODULES[i].size) return b;
    }
    return 0;
}
HOST_STDCALL(kernel32, GetModuleHandleA, 4) {
    uint32_t b = module_resolve_name(ARG(0) ? ARG_STR(0) : NULL);
    if (!b) wr32(c->fs_base + TEB_LAST_ERROR, 126);
    ret_i32(c, (int32_t)b);
}
HOST_STDCALL(kernel32, GetModuleHandleW, 4) {
    char name[512];
    uint32_t b = 0;
    if (!ARG(0)) b = 0x400000;
    else if (utf16_to_utf8(ARG(0), name, sizeof name)) b = module_resolve_name(name);
    if (!b) wr32(c->fs_base + TEB_LAST_ERROR, 126);
    ret_i32(c, (int32_t)b);
}
HOST_STDCALL(kernel32, GetModuleHandleExW, 12) {  // (flags, name-or-address, *out)
    enum { FROM_ADDRESS = 4 };
    uint32_t b = 0;
    if (ARG(1) && (ARG(0) & FROM_ADDRESS)) b = module_resolve_addr(ARG(1));
    else if (ARG(1)) {
        char name[512];
        if (utf16_to_utf8(ARG(1), name, sizeof name)) b = module_resolve_name(name);
    } else b = 0x400000;
    if (!b || !ARG(2)) { wr32(c->fs_base + TEB_LAST_ERROR, 126); ret_i32(c, 0); return; }
    wr32(ARG(2), b);
    ret_i32(c, 1);
}
static int module_name_for_handle(uint32_t mod, char *out, size_t cap) {
    const char *dir = getenv("NOITAFORGE_GAME_DIR");
    if (!dir || !*dir) dir = getenv("NOITA_DIR");
    char dbuf[4096];
    if ((!dir || !*dir) && getenv("HOME")) {
        snprintf(dbuf, sizeof dbuf, "%s/Library/Application Support/noitaforge/game", getenv("HOME"));
        dir = dbuf;
    }
    const char *file = NULL;
    if (!mod || mod == 0x400000) file = "noita.exe";
    else if (mod >= HLE_MODULES_LO && (mod - HLE_MODULES_LO) % 0x10000 == 0 &&
             (mod - HLE_MODULES_LO) / 0x10000 < NHLE_DLLS)
        file = HLE_DLLS[(mod - HLE_MODULES_LO) / 0x10000];
    else
        for (unsigned i = 0; i < sizeof GUEST_MODULES / sizeof *GUEST_MODULES; i++)
            if (rt_module_base(GUEST_MODULES[i].name) == mod) { file = GUEST_MODULES[i].name; break; }
    if (!file) return 0;
    if (dir && *dir && mod < HLE_MODULES_LO) snprintf(out, cap, "%s/%s", dir, file);
    else snprintf(out, cap, "%s", file);
    return 1;
}
HOST_STDCALL(kernel32, GetModuleFileNameA, 12) {
    char path[4096];
    if (!module_name_for_handle(ARG(0), path, sizeof path)) { wr32(c->fs_base + TEB_LAST_ERROR, 126); ret_i32(c, 0); return; }
    uint32_t cap = ARG(2);
    if (!ARG(1)) { wr32(c->fs_base + TEB_LAST_ERROR, 122); ret_i32(c, 0); return; }
    size_t len = strlen(path);
    size_t n = len < cap ? len : cap;
    memcpy(P(ARG(1)), path, n);
    if (len >= cap) wr32(c->fs_base + TEB_LAST_ERROR, 122);
    ret_i32(c, (int32_t)n);
}
HOST_STDCALL(kernel32, GetModuleFileNameW, 12) {
    char path[4096];
    if (!module_name_for_handle(ARG(0), path, sizeof path)) { wr32(c->fs_base + TEB_LAST_ERROR, 126); ret_i32(c, 0); return; }
    uint32_t cap = ARG(2);
    if (!ARG(1)) { wr32(c->fs_base + TEB_LAST_ERROR, 122); ret_i32(c, 0); return; }
    size_t len = strlen(path);
    size_t n = len < cap ? len : cap;
    // narrow -> wide (ASCII paths)
    uint32_t tmp = heap_alloc(2 * (n + 1));
    for (size_t i = 0; i < n; i++) wr16(tmp + 2 * (uint32_t)i, (uint8_t)path[i]);
    wr16(tmp + 2 * (uint32_t)n, 0);
    memcpy(P(ARG(1)), P(tmp), 2 * n);
    heap_free(tmp);
    if (len >= cap) wr32(c->fs_base + TEB_LAST_ERROR, 122);
    ret_i32(c, (int32_t)n);
}

/* Lift spike primitive 13: environment block/variables (host environ
 * snapshot, guest-allocated double-NUL block freed by FreeEnvironmentStrings). */
extern char **environ;
static uint32_t env_block_wide(void) {
    size_t total = 2;
    for (char **e = environ; e && *e; e++) total += 2 * (strlen(*e) + 1);
    uint32_t block = heap_alloc((uint32_t)total);
    uint32_t at = block;
    for (char **e = environ; e && *e; e++) {
        utf8_to_utf16(*e, at, (uint32_t)strlen(*e) + 1);
        at += 2 * (uint32_t)strlen(*e) + 2;
    }
    wr16(at, 0);
    return block;
}
static uint32_t env_block_narrow(void) {
    size_t total = 2;
    for (char **e = environ; e && *e; e++) total += strlen(*e) + 1;
    uint32_t block = heap_alloc((uint32_t)total);
    uint32_t at = block;
    for (char **e = environ; e && *e; e++) {
        strcpy((char *)P(at), *e);
        at += (uint32_t)strlen(*e) + 1;
    }
    wr8(at, 0);
    return block;
}
HOST_STDCALL(kernel32, Sleep, 4) {  // lift spike #30: guest sleep (INFINITE blocks)
    uint32_t ms = ARG(0);
    if (ms == 0xffffffffu) { for (;;) pause(); }
    if (ms) usleep((useconds_t)ms * 1000);
}
HOST_STDCALL(kernel32, GetCurrentPackageId, 8) {  // (UINT32 *len, PWSTR buf): no AppContainer package in this process
    if (ARG(0)) wr32(ARG(0), 0);
    return ret_i32(c, (uint32_t)0x80073cf2u);  // APPMODEL_ERROR_NO_PACKAGE
}
HOST_STDCALL(kernel32, GetEnvironmentStringsW, 0) { ret_i32(c, (int32_t)env_block_wide()); }
HOST_STDCALL(kernel32, GetEnvironmentStrings, 0) { ret_i32(c, (int32_t)env_block_narrow()); }
HOST_STDCALL(kernel32, FreeEnvironmentStringsW, 4) { heap_free(ARG(0)); ret_i32(c, 1); }
HOST_STDCALL(kernel32, FreeEnvironmentStringsA, 4) { heap_free(ARG(0)); ret_i32(c, 1); }
HOST_STDCALL(kernel32, GetEnvironmentVariableW, 12) {  // (name, buf, cap) -> length excl NUL
    char name[1024];
    if (!ARG(0) || !utf16_to_utf8(ARG(0), name, sizeof name)) { wr32(c->fs_base + TEB_LAST_ERROR, 87); ret_i32(c, 0); return; }
    const char *v = getenv(name);
    if (!v) { wr32(c->fs_base + TEB_LAST_ERROR, 203); ret_i32(c, 0); return; }
    uint32_t tmp = heap_alloc(2 * (uint32_t)strlen(v) + 2);
    uint32_t need = utf8_to_utf16(v, tmp, (uint32_t)strlen(v) + 1) - 1;
    uint32_t cap = ARG(2);
    if (ARG(1) && cap) {
        uint32_t n = need < cap ? need : cap - 1;
        memcpy(P(ARG(1)), P(tmp), 2 * n);
        wr16(ARG(1) + 2 * n, 0);
    }
    heap_free(tmp);
    ret_i32(c, (int32_t)need);
}
HOST_STDCALL(kernel32, GetEnvironmentVariableA, 12) {
    const char *name = ARG_STR(0);
    if (!name) { wr32(c->fs_base + TEB_LAST_ERROR, 87); ret_i32(c, 0); return; }
    const char *v = getenv(name);
    if (!v) { wr32(c->fs_base + TEB_LAST_ERROR, 203); ret_i32(c, 0); return; }
    uint32_t need = (uint32_t)strlen(v), cap = ARG(2);
    if (ARG(1) && cap) {
        uint32_t n = need < cap ? need : cap - 1;
        memcpy(P(ARG(1)), v, n);
        wr8(ARG(1) + n, 0);
    }
    ret_i32(c, (int32_t)need);
}
HOST_STDCALL(kernel32, SetEnvironmentVariableW, 8) {
    char name[1024], val[4096];
    if (!ARG(0) || !utf16_to_utf8(ARG(0), name, sizeof name) || !*name) { wr32(c->fs_base + TEB_LAST_ERROR, 87); ret_i32(c, 0); return; }
    if (!ARG(1)) { unsetenv(name); ret_i32(c, 1); return; }
    if (!utf16_to_utf8(ARG(1), val, sizeof val)) { wr32(c->fs_base + TEB_LAST_ERROR, 87); ret_i32(c, 0); return; }
    ret_i32(c, !setenv(name, val, 1));
}
HOST_STDCALL(kernel32, SetEnvironmentVariableA, 8) {
    const char *name = ARG_STR(0);
    if (!name || !*name) { wr32(c->fs_base + TEB_LAST_ERROR, 87); ret_i32(c, 0); return; }
    if (!ARG(1)) { unsetenv(name); ret_i32(c, 1); return; }
    ret_i32(c, !setenv(name, ARG_STR(1), 1));
}

static int cwd_win(char *out, size_t n) {
    char host[4096];
    return getcwd(host, sizeof host) && win_path(host, out, n);
}
HOST_STDCALL(kernel32, GetCurrentDirectoryW, 8) {  // (buffer length in wchars, buffer)
    char w[4096];
    if (!cwd_win(w, sizeof w)) return ret_i32(c, 0);
    ret_i32(c, utf8_to_utf16(w, ARG(1), ARG(0)));
}
HOST_STDCALL(kernel32, GetCurrentDirectoryA, 8) {
    char w[4096];
    if (!cwd_win(w, sizeof w)) return ret_i32(c, 0);
    uint32_t n = strlen(w);
    if (n + 1 > ARG(0)) return ret_i32(c, n + 1);
    memcpy(ARG_PTR(1), w, n + 1);
    ret_i32(c, n);
}

enum { MAX_HANDLES = 4096 };
static struct { enum HandleKind kind; uint64_t data; } HANDLES[MAX_HANDLES];
static pthread_mutex_t HANDLES_LOCK = PTHREAD_MUTEX_INITIALIZER;

/* Cont74: locked internals (caller holds HANDLES_LOCK) so lookup+pin
 * can be one critical section. Lock order: HANDLES_LOCK -> slot lock
 * (t->m, inside thread_pin_tid) is the ONLY nesting direction; no
 * path takes HANDLES_LOCK while holding a slot lock. */
static uint32_t handle_new_locked(enum HandleKind kind, uint64_t data) {
    uint32_t h = 0;
    for (uint32_t i = 0; i < MAX_HANDLES && !h; i++)
        if (HANDLES[i].kind == HK_FREE) HANDLES[i].kind = kind, HANDLES[i].data = data, h = 4 * (i + 1);
    return h;
}
uint32_t handle_new(enum HandleKind kind, uint64_t data) {
    pthread_mutex_lock(&HANDLES_LOCK);
    uint32_t h = handle_new_locked(kind, data);
    pthread_mutex_unlock(&HANDLES_LOCK);
    return h;
}

int handle_get(uint32_t h, enum HandleKind kind, uint64_t *data) {
    uint32_t i = h / 4 - 1;
    if (h % 4 || i >= MAX_HANDLES) return 0;
    pthread_mutex_lock(&HANDLES_LOCK);
    int ok = HANDLES[i].kind == kind;
    if (ok && data) *data = HANDLES[i].data;
    pthread_mutex_unlock(&HANDLES_LOCK);
    return ok;
}

HOST_STDCALL(kernel32, GetCurrentProcess, 0) { ret_i32(c, H_CURRENT_PROCESS); }
HOST_STDCALL(kernel32, GetCurrentThread, 0) { ret_i32(c, H_CURRENT_THREAD); }

int handle_close(uint32_t h) {
    uint32_t i = h / 4 - 1;
    pthread_mutex_lock(&HANDLES_LOCK);
    int ok = h % 4 == 0 && i < MAX_HANDLES && HANDLES[i].kind != HK_FREE;
    if (ok) HANDLES[i].kind = HK_FREE;
    pthread_mutex_unlock(&HANDLES_LOCK);
    return ok;
}

HOST_STDCALL(kernel32, CloseHandle, 4) {
    /* Cont74 atomic close: capture kind/data AND remove the entry in
     * ONE table-lock section, THEN unpin the slot (slot lock taken
     * only after table lock released — table->slot order preserved,
     * no nesting). Exactly one closer wins a given entry. */
    uint32_t h = ARG(0);
    if (h == H_CURRENT_PROCESS || h == H_CURRENT_THREAD) return ret_i32(c, 1);
    uint32_t i = h / 4 - 1;
    enum HandleKind kind = HK_FREE;
    uint64_t data = 0;
    int ok = 0;
    if (h % 4 == 0 && i < MAX_HANDLES) {
        pthread_mutex_lock(&HANDLES_LOCK);
        kind = HANDLES[i].kind;
        data = HANDLES[i].data;
        if (kind != HK_FREE) { HANDLES[i].kind = HK_FREE; ok = 1; }
        pthread_mutex_unlock(&HANDLES_LOCK);
    }
    if (ok && kind == HK_FILE) close((int)(uintptr_t)data);  // file handles own their fd
    if (ok && kind == HK_THREAD) thread_unpin_tid((uint32_t)data);  // cont72/74: last unpin may complete deferred release
    ret_i32(c, ok);
}

HOST_STDCALL(kernel32, DuplicateHandle, 28) {
    /* Cont74 atomic lookup+pin: source entry lookup AND slot pin
     * happen in ONE table-lock section (nesting table -> slot is the
     * single documented order); a concurrent CloseHandle either
     * already removed the entry (lookup fails / pin refused) or runs
     * strictly after (removing only the SOURCE entry; the dup's pin
     * keeps the slot). */
    uint32_t src = ARG(1), out = ARG(3);
    uint64_t data = 0;
    enum HandleKind kind = HK_FREE;
    int pin_refused = 0;
    uint32_t h = 0;
    pthread_mutex_lock(&HANDLES_LOCK);
    if (src == H_CURRENT_THREAD) { data = rd32(c->fs_base + TEB_TID); kind = HK_THREAD; }
    else if (src == H_CURRENT_PROCESS) { data = GUEST_PID; kind = HK_PROCESS; }
    else {
        uint32_t i = src / 4 - 1;
        if (src % 4 == 0 && i < MAX_HANDLES && HANDLES[i].kind != HK_FREE) {
            kind = HANDLES[i].kind;
            data = HANDLES[i].data;
        }
    }
    if (kind == HK_THREAD) {
        /* Cont75 pin_ok tracking: unpin ONLY if this call actually took
         * the pin. (Cont74 bug: the !h cleanup also unpinned after a
         * REFUSED pin, decrementing someone else's pin -> premature
         * slot release.) */
        int pin_ok = thread_pin_tid((uint32_t)data);
        if (!pin_ok) pin_refused = 1;  // validated pin under table lock
        else {
            h = handle_new_locked(kind, data);
            if (!h) thread_unpin_tid((uint32_t)data);  // creation failed after pin: drop OUR pin only
        }
    } else if (kind != HK_FREE) {
        h = handle_new_locked(kind, data);
    }
    pthread_mutex_unlock(&HANDLES_LOCK);
    if (pin_refused) {
        if (out) wr32(out, 0);
        wr32(c->fs_base + TEB_LAST_ERROR, 87);
        return ret_i32(c, 0);
    }
    if (out) wr32(out, h);
    ret_i32(c, h != 0);
}

HOST_STDCALL(kernel32, GetSystemInfo, 4) {
    uint32_t si = ARG(0);
    uint32_t n = sched_ncpu();
    memset(P(si), 0, 36);
    wr32(si + 4, 0x1000);                                     // dwPageSize
    wr32(si + 8, 0x10000);                                    // lpMinimumApplicationAddress
    wr32(si + 12, 0xfffeffff);                                // lpMaximumApplicationAddress (large address aware)
    wr32(si + 16, n == 32 ? 0xffffffff : (1u << n) - 1);      // dwActiveProcessorMask
    wr32(si + 20, n);                                         // dwNumberOfProcessors
    wr32(si + 24, 586);                                       // dwProcessorType: PROCESSOR_INTEL_PENTIUM
    wr32(si + 28, 0x10000);                                   // dwAllocationGranularity
    wr16(si + 32, 6);                                         // wProcessorLevel
}

HOST_STDCALL(kernel32, GetVersionExA, 4) {
    uint32_t vi = ARG(0), size = rd32(vi);
    if (size != 148 && size != 156) return ret_i32(c, 0);
    memset(P(vi + 4), 0, size - 4);
    wr32(vi + 4, rd32(PEB_ADDR + PEB_OS_MAJOR));
    wr32(vi + 8, rd32(PEB_ADDR + PEB_OS_MINOR));
    wr32(vi + 12, rd16(PEB_ADDR + PEB_OS_BUILD));
    wr32(vi + 16, rd32(PEB_ADDR + PEB_OS_PLATFORM));
    strcpy((char *)P(vi + 20), "Service Pack 1");
    if (size == 156) wr16(vi + 148, 1), wr8(vi + 154, 1);     // wServicePackMajor, wProductType: workstation
    ret_i32(c, 1);
}


static uint32_t load_library_resolve(const char *name) {  // lift spike: shared by A/W/ExW
    const char *slash = strrchr(name, '\\');
    if (!slash) slash = strrchr(name, '/');
    const char *base_name = slash ? slash + 1 : name;
    char dll[256];
    snprintf(dll, sizeof dll, "%s%s", base_name, strchr(base_name, '.') ? "" : ".dll");
    uint32_t base = rt_module_base(dll);
    const char *hle = dll;
    if (!base && !strncasecmp(dll, "api-ms-win-", 11)) hle = "kernel32.dll";  // API-set probe: forward to kernel32 thunks
    for (uint32_t i = 0; i < NHLE_DLLS && !base; i++)
        if (!strcasecmp(HLE_DLLS[i], hle)) base = HLE_MODULES_LO + 0x10000 * i;
    return base;
}

HOST_STDCALL(kernel32, LoadLibraryA, 4) {
    uint32_t base = load_library_resolve(ARG_STR(0));
    if (!base) wr32(c->fs_base + TEB_LAST_ERROR, ERROR_MOD_NOT_FOUND);
    ret_i32(c, base);
}

HOST_STDCALL(kernel32, LoadLibraryW, 4) {
    char name[512];
    uint32_t base = (ARG(0) && utf16_to_utf8(ARG(0), name, sizeof name)) ? load_library_resolve(name) : 0;
    if (!base) wr32(c->fs_base + TEB_LAST_ERROR, ERROR_MOD_NOT_FOUND);
    ret_i32(c, base);
}

HOST_STDCALL(kernel32, LoadLibraryExW, 12) {
    char name[512];
    uint32_t base = (ARG(0) && utf16_to_utf8(ARG(0), name, sizeof name)) ? load_library_resolve(name) : 0;
    if (!base) wr32(c->fs_base + TEB_LAST_ERROR, ERROR_MOD_NOT_FOUND);
    ret_i32(c, base);
}

HOST_STDCALL(kernel32, FreeLibrary, 4) { ret_i32(c, 1); }  // modules stay loaded

HOST_STDCALL(kernel32, GetProcAddress, 8) {
    uint32_t mod = ARG(0), sym = ARG(1);
    char name[512];
    if (sym < 0x10000) snprintf(name, sizeof name, "#%u", sym);
    else snprintf(name, sizeof name, "%s", (const char *)P(sym));
    uint32_t i = (mod - HLE_MODULES_LO) / 0x10000, f;
    if (mod >= HLE_MODULES_LO && i < NHLE_DLLS && mod % 0x10000 == 0)
        f = !strcmp(HLE_DLLS[i], "opengl32.dll") ? gl_proc_address(name) : rt_thunk(HLE_DLLS[i], name);
    else f = mod ? rt_export(mod, name) : 0;
    if (!f) wr32(c->fs_base + TEB_LAST_ERROR, ERROR_PROC_NOT_FOUND);
    ret_i32(c, f);
}

enum { MEM_COMMIT = 0x1000, MEM_RESERVE = 0x2000, MEM_DECOMMIT = 0x4000, MEM_RELEASE = 0x8000 };
enum { PAGE_READWRITE = 0x04, PAGE_EXECUTE_READ = 0x20, ERROR_INVALID_ADDRESS = 487 };
enum { MAX_REGIONS = 4096 };
static struct { uint32_t base, size; } REGIONS[MAX_REGIONS];
static pthread_mutex_t REGIONS_LOCK = PTHREAD_MUTEX_INITIALIZER;

static int region_of(uint32_t a) {  // lock held; -1 if none
    for (int i = 0; i < MAX_REGIONS; i++)
        if (REGIONS[i].size && a - REGIONS[i].base < REGIONS[i].size) return i;
    return -1;
}

HOST_STDCALL(kernel32, VirtualAlloc, 16) {  // (address, size, allocation type, protection)
    uint32_t addr = ARG(0), size = (ARG(1) + 0xfff) & ~0xfffu, r = 0;
    pthread_mutex_lock(&REGIONS_LOCK);
    if (addr) {  // committing (part of) a region reserved earlier
        int i = region_of(addr);
        if (i >= 0 && addr - REGIONS[i].base + size <= REGIONS[i].size) r = addr & ~0xfffu;
    } else if (size && (r = heap_aligned_alloc(size, 0x10000))) {
        int i = 0;
        while (i < MAX_REGIONS && REGIONS[i].size) i++;
        if (i == MAX_REGIONS) heap_aligned_free(r), r = 0;
        else memset(P(r), 0, size), REGIONS[i].base = r, REGIONS[i].size = size;
    }
    pthread_mutex_unlock(&REGIONS_LOCK);
    if (!r) wr32(c->fs_base + TEB_LAST_ERROR, ERROR_INVALID_ADDRESS);
    ret_i32(c, r);
}

HOST_STDCALL(kernel32, VirtualFree, 12) {  // (address, size, free type)
    uint32_t addr = ARG(0), type = ARG(2);
    pthread_mutex_lock(&REGIONS_LOCK);
    int i = region_of(addr), ok = i >= 0 && (type == MEM_DECOMMIT || (type == MEM_RELEASE && REGIONS[i].base == addr));
    if (ok && type == MEM_RELEASE) heap_aligned_free(addr), REGIONS[i].size = 0;
    pthread_mutex_unlock(&REGIONS_LOCK);
    if (!ok) wr32(c->fs_base + TEB_LAST_ERROR, ERROR_INVALID_ADDRESS);
    ret_i32(c, ok);
}

static int in_image_code(uint32_t a) { return rt_lookup(a) != NULL; }
HOST_STDCALL(kernel32, VirtualProtect, 16) {
    uint32_t addr = ARG(0), old = ARG(3);
    int code = in_image_code(addr) || (addr >= THUNK_BASE);
    if (old) wr32(old, code ? PAGE_EXECUTE_READ : PAGE_READWRITE);
    if (rt_trace && code) fprintf(stderr, "[noitaforge] VirtualProtect(%#x, %#x) on code: patches won't take effect\n", addr, ARG(1));
    ret_i32(c, 1);
}

HOST_STDCALL(kernel32, FlushInstructionCache, 12) { ret_i32(c, 1); }

HOST_STDCALL(kernel32, MultiByteToWideChar, 24) {
    enum { ERROR_INSUFFICIENT_BUFFER = 122, ERROR_INVALID_PARAMETER = 87 };
    int32_t len = (int32_t)ARG(3);
    uint32_t dst = ARG(4), cap = ARG(5);
    if (!ARG(2) || len < -1 || len > 65536) return wr32(c->fs_base + TEB_LAST_ERROR, ERROR_INVALID_PARAMETER), ret_i32(c, 0);
    const char *src = ARG_STR(2);
    size_t n = len < 0 ? strlen(src) + 1 : (size_t)len;
    char s[65537];
    memcpy(s, src, n);
    s[n] = 0;
    int nul = n && !s[n - 1];
    uint32_t units = utf8_to_utf16(s, 0, 0) - 1 + nul;  // the text before any NUL, plus the NUL if it was in range
    if (!cap) return ret_i32(c, units);
    if (units > cap) return wr32(c->fs_base + TEB_LAST_ERROR, ERROR_INSUFFICIENT_BUFFER), ret_i32(c, 0);
    uint32_t tmp = heap_alloc(2 * (units + 1));
    utf8_to_utf16(s, tmp, units + 1);
    memcpy(P(dst), P(tmp), 2 * units);
    heap_free(tmp);
    ret_i32(c, units);
}

/* Lift spike primitive 7: codepage cluster (CRT locale init in FMOD
 * attach). Honest subset: ACP=1252 latin1 mapping, OEM=437,
 * UTF-8 (65001) via the existing utf16 helpers. */
static int cp_valid(uint32_t cp) {
    switch (cp) {
    case 0: case 437: case 850: case 852: case 866: case 932: case 936: case 949: case 950:
    case 1250: case 1251: case 1252: case 1253: case 1254: case 1255: case 1256: case 1257: case 1258:
    case 28591: case 65001:
        return 1;
    default:
        return 0;
    }
}
static int cp_dbcs(uint32_t cp) { return cp == 932 || cp == 936 || cp == 949 || cp == 950; }
static void cp_fill(uint32_t info, uint32_t cp, int ex) {
    memset(P(info), 0, ex ? 24 : 20);
    wr32(info, cp == 65001 ? 4 : cp_dbcs(cp) ? 2 : 1);  // MaxCharSize
    wr16(info + 4, 0x3f);                                // DefaultChar '?'
    if (ex) wr16(info + 20, 0xfffd);                    // UnicodeDefaultChar
}
HOST_STDCALL(kernel32, GetACP, 0) { ret_i32(c, 1252); }
HOST_STDCALL(kernel32, GetOEMCP, 0) { ret_i32(c, 437); }
HOST_STDCALL(kernel32, GetConsoleCP, 0) { ret_i32(c, 437); }
HOST_STDCALL(kernel32, IsValidCodePage, 4) { ret_i32(c, cp_valid(ARG(0))); }
HOST_STDCALL(kernel32, GetCPInfo, 8) {
    if (!ARG(1) || !cp_valid(ARG(0))) { wr32(c->fs_base + TEB_LAST_ERROR, 1112); ret_i32(c, 0); return; }
    cp_fill(ARG(1), ARG(0), 0);
    ret_i32(c, 1);
}
HOST_STDCALL(kernel32, GetCPInfoExA, 12) {  // (CodePage, dwFlags, *CPINFOEX) — order corrected REV9-tranche: no pinned binary imports/strings GetCPInfoEx (verified pefile scan of fmod/fmodstudio/msvcp120/msvcr120/noita.exe), so handler is unreachable in current runs; indices now follow the documented Windows signature (was info/codepage swapped).
    if (!ARG(2) || !cp_valid(ARG(0))) { wr32(c->fs_base + TEB_LAST_ERROR, 1112); ret_i32(c, 0); return; }
    cp_fill(ARG(2), ARG(0), 1);
    ret_i32(c, 1);
}
HOST_STDCALL(kernel32, GetCPInfoExW, 12) {  // (CodePage, dwFlags, *CPINFOEX) — see GetCPInfoExA note
    if (!ARG(2) || !cp_valid(ARG(0))) { wr32(c->fs_base + TEB_LAST_ERROR, 1112); ret_i32(c, 0); return; }
    cp_fill(ARG(2), ARG(0), 1);
    ret_i32(c, 1);
}
HOST_STDCALL(kernel32, GetStringTypeW, 16) {  // (type, src, len, *out) CT_CTYPE1 ASCII subset
    if (!ARG(1) || !ARG(3)) { wr32(c->fs_base + TEB_LAST_ERROR, 87); ret_i32(c, 0); return; }
    int32_t len = (int32_t)ARG(2);
    uint32_t src = ARG(1);
    if (len < 0) { len = 0; while (rd16(src + 2 * len)) len++; }
    for (int32_t i = 0; i < len; i++) {
        uint32_t ch = rd16(src + 2 * (uint32_t)i), f = 0;
        if (ch >= 'A' && ch <= 'Z') f = 0x1 | ((ch >= 'A' && ch <= 'F') || (ch >= 'a' && ch <= 'f') ? 0x80 : 0);
        else if (ch >= 'a' && ch <= 'z') f = 0x2 | ((ch >= 'a' && ch <= 'f' && ch <= 'f') ? 0x80 : 0);
        else if (ch >= '0' && ch <= '9') f = 0x4 | 0x80;
        else if (ch == ' ' || ch == '\t') f = 0x8 | 0x40;
        else if (ch == '\n' || ch == '\r' || ch == '\v' || ch == '\f') f = 0x8;
        else if (ch < 0x20 || ch == 0x7f) f = 0x20;
        else if (ch < 0x80) f = 0x10;
        wr16(ARG(3) + 2 * (uint32_t)i, (uint16_t)f);
    }
    ret_i32(c, 1);
}
/* Lift spike (codepage cluster cont.): locale case mapping, ASCII subset. */
static uint32_t lc_map_wide(CPU *c, uint32_t flags, uint32_t src, int32_t len, uint32_t dst, uint32_t cap) {
    enum { ERROR_INSUFFICIENT_BUFFER = 122, ERROR_INVALID_PARAMETER = 87 };
    if (!src || len < -1 || len > 65536) return wr32(c->fs_base + TEB_LAST_ERROR, ERROR_INVALID_PARAMETER), 0;
    uint32_t n = len < 0 ? 0 : (uint32_t)len;
    if (len < 0) while (rd16(src + 2 * n)) n++;
    if (dst && n > cap) return wr32(c->fs_base + TEB_LAST_ERROR, ERROR_INSUFFICIENT_BUFFER), 0;
    for (uint32_t i = 0; i < n; i++) {
        uint32_t ch = rd16(src + 2 * i);
        if (flags & 0x100) { if (ch >= 'A' && ch <= 'Z') ch += 32; }       // LCMAP_LOWERCASE
        else if (flags & 0x200) { if (ch >= 'a' && ch <= 'z') ch -= 32; }  // LCMAP_UPPERCASE
        if (dst) wr16(dst + 2 * i, (uint16_t)ch);
    }
    return n;
}
HOST_STDCALL(kernel32, LCMapStringW, 20) { ret_i32(c, (int32_t)lc_map_wide(c, ARG(1), ARG(2), (int32_t)ARG(3), ARG(4), ARG(5))); }
HOST_STDCALL(kernel32, LCMapStringEx, 32) { ret_i32(c, (int32_t)lc_map_wide(c, ARG(1), ARG(2), (int32_t)ARG(3), ARG(4), ARG(5))); }
HOST_STDCALL(kernel32, LCMapStringA, 20) {
    enum { ERROR_INSUFFICIENT_BUFFER = 122, ERROR_INVALID_PARAMETER = 87 };
    uint32_t flags = ARG(1), src = ARG(2), dst = ARG(4), cap = ARG(5);
    int32_t len = (int32_t)ARG(3);
    if (!src || len < -1 || len > 65536) return wr32(c->fs_base + TEB_LAST_ERROR, ERROR_INVALID_PARAMETER), ret_i32(c, 0);
    uint32_t n = len < 0 ? (uint32_t)strlen((const char *)P(src)) + 1 : (uint32_t)len;
    if (dst && n > cap) return wr32(c->fs_base + TEB_LAST_ERROR, ERROR_INSUFFICIENT_BUFFER), ret_i32(c, 0);
    for (uint32_t i = 0; i < n; i++) {
        uint32_t ch = rd8(src + i);
        if (flags & 0x100) { if (ch >= 'A' && ch <= 'Z') ch += 32; }
        else if (flags & 0x200) { if (ch >= 'a' && ch <= 'z') ch -= 32; }
        if (dst) wr8(dst + i, (uint8_t)ch);
    }
    ret_i32(c, (int32_t)n);
}

HOST_STDCALL(kernel32, WideCharToMultiByte, 32) {  // (cp, flags, src, len, dst, cap, defchar, *used)
    enum { ERROR_INSUFFICIENT_BUFFER = 122, ERROR_INVALID_PARAMETER = 87 };
    uint32_t cp = ARG(0);
    int32_t len = (int32_t)ARG(3);
    uint32_t dst = ARG(4), cap = ARG(5);
    if (!ARG(2) || len < -1 || len > 32768 || !cp_valid(cp)) return wr32(c->fs_base + TEB_LAST_ERROR, ERROR_INVALID_PARAMETER), ret_i32(c, 0);
    uint32_t src = ARG(2);
    int32_t n = len;
    if (n < 0) { n = 0; while (rd16(src + 2 * (uint32_t)n)) n++; n++; }
    int usedef = 0;
    if (cp == 65001) {
        char *tmp = malloc(3 * (size_t)n + 4);
        if (!tmp) return wr32(c->fs_base + TEB_LAST_ERROR, ERROR_INSUFFICIENT_BUFFER), ret_i32(c, 0);
        // utf16_to_utf8 takes a whole NUL-terminated string; convert a private copy
        uint32_t wtmp = heap_alloc(2 * ((uint32_t)n + 1));
        for (int32_t i = 0; i < n; i++) wr16(wtmp + 2 * (uint32_t)i, rd16(src + 2 * (uint32_t)i));
        wr16(wtmp + 2 * (uint32_t)n, 0);
        int32_t m = utf16_to_utf8(wtmp, tmp, 3 * n + 3);
        heap_free(wtmp);
        if (m < 0) { free(tmp); return wr32(c->fs_base + TEB_LAST_ERROR, ERROR_INVALID_PARAMETER), ret_i32(c, 0); }
        if (len >= 0 && n > 0 && rd16(src + 2 * (uint32_t)(n - 1)) == 0) m--;  // drop utf8 NUL if src len excludes? (n counted incl NUL only when len<0 handled by loop incl terminator)
        if (dst && (uint32_t)m > cap) { free(tmp); return wr32(c->fs_base + TEB_LAST_ERROR, ERROR_INSUFFICIENT_BUFFER), ret_i32(c, 0); }
        if (dst) memcpy(P(dst), tmp, (size_t)m);
        free(tmp);
        ret_i32(c, m);
        return;
    }
    // 1252/ACP latin1 subset (other single-byte CPs share the byte<->U+00xx map)
    char defch = ARG(6) ? (char)rd8(ARG(6)) : '?';
    uint32_t units = (uint32_t)n;
    if (dst && units > cap) return wr32(c->fs_base + TEB_LAST_ERROR, ERROR_INSUFFICIENT_BUFFER), ret_i32(c, 0);
    for (int32_t i = 0; i < n; i++) {
        uint32_t ch = rd16(src + 2 * (uint32_t)i);
        uint8_t b = ch <= 0xff ? (uint8_t)ch : (uint8_t)defch;
        if (ch > 0xff) usedef = 1;
        if (dst) wr8(dst + (uint32_t)i, b);
    }
    if (ARG(7)) wr32(ARG(7), usedef);
    ret_i32(c, units);
}

HOST_STDCALL(kernel32, CreateProcessW, 40) {
    char app[4096] = "", cmd[4096] = "";
    if (ARG(0)) utf16_to_utf8(ARG(0), app, sizeof app);
    if (ARG(1)) utf16_to_utf8(ARG(1), cmd, sizeof cmd);
    fprintf(stderr, "CreateProcessW(%s, %s): not supported\n", app, cmd);
    wr32(c->fs_base + TEB_LAST_ERROR, 2);  // ERROR_FILE_NOT_FOUND
    ret_i32(c, 0);
}
