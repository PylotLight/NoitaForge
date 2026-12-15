#include "heap.h"

#include <os/lock.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

#include "cpu.h"
#include "crash.h"

enum {
    HDR = 16,
    PAGE = 4096,           // guest page: large blocks are rounded to this
    SMALL_MAX = 32768,     // largest small block, header included
    LARGE = 0xffff,
    LIVE = 0x48454150,     // "PAEH"
    DEAD = 0x45455246,     // "FREE"
    MAX_CLASSES = 64,
    MAX_SPANS = 1 << 16,
};

static os_unfair_lock LOCK = OS_UNFAIR_LOCK_INIT;
static uint32_t CLASS_SIZE[MAX_CLASSES], NCLASSES;
static uint32_t FREE_LIST[MAX_CLASSES];               // head block address per class, 0 = empty
static uint32_t RUN[MAX_CLASSES], RUN_END[MAX_CLASSES];  // unused tail of the class's current chunk
static uint32_t top = HEAP_LO;
typedef struct { uint32_t lo, len; } Span;
static Span SPANS[MAX_SPANS];                         // free large spans, sorted by address, never adjacent
static int NSPANS;

static void heap_fatal(const char *what, uint32_t p) {
    fprintf(stderr, "heap: %s %#x\n", what, p);
    if (rt_crash_hook) {
        char msg[128];
        snprintf(msg, sizeof msg, "heap: %s %08x", what, p);
        rt_crash_hook(msg, NULL, 0);  // no call site: the reporter falls back to the thread's CPU
    }
    exit(6);
}

static uint8_t CLASS_OF[SMALL_MAX + 1];  // bytes -> smallest class holding them

__attribute__((constructor)) static void init_classes(void) {
    for (uint32_t s = 32; s <= 128; s += 16) CLASS_SIZE[NCLASSES++] = s;
    for (uint32_t base = 128; base < SMALL_MAX; base *= 2)
        for (uint32_t k = 1; k <= 4; k++) CLASS_SIZE[NCLASSES++] = base + base / 4 * k;
    uint32_t lo = 0;  // fill each class's byte range from the class list itself
    for (uint32_t cls = 0; cls < NCLASSES; cls++) {
        for (uint32_t s = lo; s <= CLASS_SIZE[cls]; s++) CLASS_OF[s] = (uint8_t)cls;
        lo = CLASS_SIZE[cls] + 1;
    }
}

static uint32_t class_of(uint32_t bytes) {  // smallest class holding `bytes` (<= SMALL_MAX)
    return CLASS_OF[bytes];
}

static void release(uint32_t lo, uint32_t len) {
    uint32_t hp = (uint32_t)getpagesize();
    uint32_t a = (lo + hp - 1) & ~(hp - 1), b = (lo + len) & ~(hp - 1);
    if (b > a && b - a >= 4 * hp) madvise(P(a), b - a, MADV_FREE);
}

static uint32_t span_alloc(uint32_t len) {  // len: multiple of PAGE; lock held
    for (int i = 0; i < NSPANS; i++) {
        if (SPANS[i].len < len) continue;
        uint32_t a = SPANS[i].lo;
        SPANS[i].lo += len;
        SPANS[i].len -= len;
        if (!SPANS[i].len) memmove(&SPANS[i], &SPANS[i + 1], (NSPANS-- - i - 1) * sizeof(Span));
        return a;
    }
    if (HEAP_HI - top < len) return 0;
    uint32_t a = top;
    top += len;
    return a;
}

static void span_free(uint32_t lo, uint32_t len) {  // lock held
    int i = 0, hi = NSPANS;  // i = first span above lo
    while (i < hi) {
        int mid = (i + hi) / 2;
        if (SPANS[mid].lo < lo) i = mid + 1; else hi = mid;
    }
    int prev = i > 0 && SPANS[i - 1].lo + SPANS[i - 1].len == lo;
    int next = i < NSPANS && lo + len == SPANS[i].lo;
    if (prev) { i--; SPANS[i].len += len; }
    if (next) {
        if (prev) { SPANS[i].len += SPANS[i + 1].len; memmove(&SPANS[i + 1], &SPANS[i + 2], (NSPANS-- - i - 2) * sizeof(Span)); }
        else { SPANS[i].lo = lo; SPANS[i].len += len; }
    }
    if (!prev && !next) {
        if (NSPANS == MAX_SPANS) heap_fatal("too many free spans at", lo);
        memmove(&SPANS[i + 1], &SPANS[i], (NSPANS++ - i) * sizeof(Span));
        SPANS[i] = (Span){lo, len};
    }
    release(lo, len);
    if (SPANS[i].lo + SPANS[i].len == top) {  // give the top span back to the bump pointer
        top = SPANS[i].lo;
        memmove(&SPANS[i], &SPANS[i + 1], (NSPANS-- - i - 1) * sizeof(Span));
    }
}

static uint32_t alloc_locked(uint32_t size) {
    if (size > HEAP_HI - HEAP_LO) return 0;
    uint32_t need = size + HDR, b, cls, blk;
    if (need <= SMALL_MAX) {
        cls = class_of(need);
        b = CLASS_SIZE[cls];
        if ((blk = FREE_LIST[cls])) {
            FREE_LIST[cls] = rd32(blk + HDR);
        } else {
            if (RUN_END[cls] - RUN[cls] < b) {
                uint32_t chunk = b <= 4096 ? 65536 : 8 * ((b + PAGE - 1) & ~(PAGE - 1));
                if (!(RUN[cls] = span_alloc(chunk))) return RUN_END[cls] = 0;
                RUN_END[cls] = RUN[cls] + chunk;
            }
            blk = RUN[cls];
            RUN[cls] += b;
        }
    } else {
        cls = LARGE;
        b = (need + PAGE - 1) & ~(PAGE - 1);
        if (!(blk = span_alloc(b))) return 0;
    }
    wr32(blk, size);
    wr32(blk + 4, cls);
    wr32(blk + 8, b);
    wr32(blk + 12, LIVE);
    return blk + HDR;
}

static uint32_t header(uint32_t p) {  // header address of live block p, or fatal
    if (p < HEAP_LO + HDR || p >= HEAP_HI || (p & 15) || rd32(p - HDR + 12) != LIVE) heap_fatal("bad pointer", p);
    return p - HDR;
}

static void free_locked(uint32_t p) {
    uint32_t h = header(p), cls = rd32(h + 4);
    wr32(h + 12, DEAD);
    if (cls == LARGE) {
        span_free(h, rd32(h + 8));
    } else {
        wr32(p, FREE_LIST[cls]);
        FREE_LIST[cls] = h;
    }
}

// Per-thread small-object caches: blocks are taken from the global lists in
// batches of 32 under LOCK and returned the same way, so the common
// alloc/free path never touches the global lock that every guest thread
// contends on. Large (span) allocations always take the global path.
// Cross-thread free is fine (the block lands in the freeing thread's cache);
// a pthread-key destructor flushes a dying thread's cache to the global
// lists. Live blocks are never in any cache, so heap_size/heap_resize see
// exactly the headers alloc wrote.
typedef struct { uint32_t head[MAX_CLASSES], n[MAX_CLASSES]; } TCache;
static __thread TCache *TC;
static pthread_key_t TC_KEY;
static pthread_once_t TC_ONCE = PTHREAD_ONCE_INIT;

static void tc_flush_locked(TCache *tc) {  // LOCK held; splice each list onto the global one
    for (uint32_t cls = 0; cls < NCLASSES; cls++) {
        if (!tc->head[cls]) continue;
        uint32_t b = tc->head[cls];
        while (rd32(b + HDR)) b = rd32(b + HDR);
        wr32(b + HDR, FREE_LIST[cls]);
        FREE_LIST[cls] = tc->head[cls];
        tc->head[cls] = 0, tc->n[cls] = 0;
    }
}

static void tc_destructor(void *p) {
    os_unfair_lock_lock(&LOCK);
    tc_flush_locked(p);
    os_unfair_lock_unlock(&LOCK);
    free(p);
}

static void tc_make_key(void) { pthread_key_create(&TC_KEY, tc_destructor); }

static TCache *tcache(void) {
    if (TC) return TC;
    pthread_once(&TC_ONCE, tc_make_key);
    TC = calloc(1, sizeof *TC);
    if (TC) pthread_setspecific(TC_KEY, TC);
    return TC;
}

static uint32_t heap_alloc_cached(uint32_t size) {
    if (size > HEAP_HI - HEAP_LO || size + HDR > SMALL_MAX) {
        os_unfair_lock_lock(&LOCK);
        uint32_t p = alloc_locked(size);
        os_unfair_lock_unlock(&LOCK);
        return p;
    }
    TCache *tc = tcache();
    if (!tc) {
        os_unfair_lock_lock(&LOCK);
        uint32_t p = alloc_locked(size);
        os_unfair_lock_unlock(&LOCK);
        return p;
    }
    uint32_t cls = class_of(size + HDR);
    if (!tc->head[cls]) {
        os_unfair_lock_lock(&LOCK);
        for (int k = 0; k < 32; k++) {
            uint32_t p = alloc_locked(CLASS_SIZE[cls] - HDR);
            if (!p) break;
            uint32_t h = p - HDR;
            wr32(h + 12, DEAD);
            wr32(p, tc->head[cls]);
            tc->head[cls] = h, tc->n[cls]++;
        }
        os_unfair_lock_unlock(&LOCK);
        if (!tc->head[cls]) return 0;
    }
    uint32_t h = tc->head[cls];
    tc->head[cls] = rd32(h + HDR), tc->n[cls]--;
    wr32(h, size);
    wr32(h + 4, cls);
    wr32(h + 8, CLASS_SIZE[cls]);
    wr32(h + 12, LIVE);
    return h + HDR;
}

static void heap_free_cached(uint32_t p) {
    uint32_t h = header(p), cls = rd32(h + 4);
    TCache *tc = cls == LARGE ? NULL : tcache();
    if (!tc) {
        os_unfair_lock_lock(&LOCK);
        free_locked(p);
        os_unfair_lock_unlock(&LOCK);
        return;
    }
    // Claim the block with a CAS on the LIVE word: header() checked it unlocked, and two
    // threads freeing the same pointer concurrently must not both link it into their caches
    // (the pre-cache code serialized this under LOCK and fatalled on the second free).
    uint32_t live = LIVE;
    if (!__atomic_compare_exchange_n((uint32_t *)P(h + 12), &live, DEAD, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE))
        heap_fatal("bad pointer", p);
    wr32(p, tc->head[cls]);
    tc->head[cls] = h, tc->n[cls]++;
    if (tc->n[cls] >= 128) {
        os_unfair_lock_lock(&LOCK);
        tc_flush_locked(tc);
        os_unfair_lock_unlock(&LOCK);
    }
}

uint32_t heap_alloc(uint32_t size) { return heap_alloc_cached(size); }

uint32_t heap_calloc(uint32_t n, uint32_t size) {
    uint32_t total;
    if (__builtin_mul_overflow(n, size, &total)) return 0;
    uint32_t p = heap_alloc(total);
    if (p) memset(P(p), 0, total);
    return p;
}

void heap_free(uint32_t p) {
    if (!p) return;
    heap_free_cached(p);
}

uint32_t heap_size(uint32_t p) {
    return rd32(header(p));
}

int heap_owns(uint32_t p) {
    return p >= HEAP_LO + HDR && p < HEAP_HI && !(p & 15) && rd32(p - HDR + 12) == LIVE;
}

uint32_t heap_resize(uint32_t p, uint32_t size) {
    uint32_t h = header(p);
    if (size > HEAP_HI - HEAP_LO || size + HDR > rd32(h + 8)) return 0;
    wr32(h, size);
    return p;
}

uint32_t heap_realloc(uint32_t p, uint32_t size) {
    if (!p) return heap_alloc(size);
    uint32_t h = header(p), b = rd32(h + 8), old = rd32(h);
    if (size <= HEAP_HI - HEAP_LO && size + HDR <= b && (size + HDR) * 2 > b) {  // fits, not wasteful
        wr32(h, size);
        return p;
    }
    uint32_t q = heap_alloc(size);
    if (!q) return 0;
    memcpy(P(q), P(p), old < size ? old : size);
    heap_free(p);
    return q;
}

uint32_t heap_aligned_alloc(uint32_t size, uint32_t align) {
    if (align & (align - 1)) return 0;
    if (align < 4) align = 4;
    uint32_t extra = align - 1 + 4, total;
    if (__builtin_add_overflow(size, extra, &total)) return 0;
    uint32_t p = heap_alloc(total);
    if (!p) return 0;
    uint32_t r = (p + extra) & ~(align - 1);
    wr32(r - 4, p);
    return r;
}

void heap_aligned_free(uint32_t p) {
    if (p) heap_free(rd32((p & ~3u) - 4));
}
