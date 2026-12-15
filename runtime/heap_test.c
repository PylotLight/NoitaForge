#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "heap.h"
#include "rt.h"

// heap.c's tables (rt.c needs them; this test never calls guest code).
const FnEntry FN_TABLE[] = {{0, NULL}};
const int FN_COUNT = 0;

static int fails;
#define CHECK(name, got, want)                                                                  \
    do {                                                                                        \
        long long g_ = (long long)(got), w_ = (long long)(want);                                \
        printf("%-36s %s got %lld want %lld\n", name, g_ == w_ ? "ok  " : "FAIL", g_, w_);       \
        fails += g_ != w_;                                                                      \
    } while (0)

static int pattern_ok(uint32_t p, uint32_t n, uint8_t v) {
    const uint8_t *b = P(p);
    for (uint32_t i = 0; i < n; i++)
        if (b[i] != v) return 0;
    return 1;
}

// alloc(size) must give a live block of exactly size whose full extent is
// writable without clobbering the block allocated after it (class too small
// would show up here), across every size class boundary.
static void sweep(void) {
    static const uint32_t edges[] = {0, 1, 15, 16, 17, 31, 32, 33, 47, 48, 49, 63, 64, 65, 79, 80, 81,
                                     95, 96, 97, 111, 112, 113, 127, 128, 129, 159, 160, 161, 191, 192,
                                     193, 223, 224, 225, 255, 256, 257, 511, 512, 513, 1023, 1024, 1025,
                                     2047, 2048, 2049, 4095, 4096, 4097, 8191, 8192, 8193, 16383, 16384,
                                     16385, 32751, 32752, 32753, 32767, 32768, 40000, 100000};
    int bad = 0;
    for (size_t i = 0; i < sizeof edges / sizeof *edges; i++) {
        uint32_t n = edges[i], a = heap_alloc(n), b = heap_alloc(n ? n : 16);
        if (!a || !heap_owns(a) || heap_size(a) != n) bad++;
        if (n) memset(P(a), 0xa5, n);
        if (b) memset(P(b), 0x3c, n ? n : 16);
        if (n && !pattern_ok(a, n, 0xa5)) bad++;
        heap_free(a);
        heap_free(b);
    }
    for (uint32_t n = 0; n <= 2048; n++) {  // dense small sweep, class step 16
        uint32_t a = heap_alloc(n), b = heap_alloc(16);
        if (!a || heap_size(a) != n) bad++;
        if (n) memset(P(a), 0x5a, n);
        memset(P(b), 0xc3, 16);
        if (n && !pattern_ok(a, n, 0x5a)) bad++;
        if (!pattern_ok(b, 16, 0xc3)) bad++;
        heap_free(a);
        heap_free(b);
    }
    CHECK("size sweep (edges + 0..2048)", bad, 0);
}

static void basics(void) {
    uint32_t p = heap_alloc(100);
    memset(P(p), 0x11, 100);
    uint32_t q = heap_realloc(p, 5000);
    CHECK("realloc grows + copies", q != 0 && pattern_ok(q, 100, 0x11) && heap_size(q) == 5000, 1);
    CHECK("realloc shrinks in place", heap_realloc(q, 4000), q);
    CHECK("resize fits", heap_resize(q, 4984), q);
    CHECK("resize too big fails", heap_resize(q, 60000), 0);
    heap_free(q);
    uint32_t big = heap_alloc(1 << 20), big2 = heap_alloc(1 << 20);
    memset(P(big), 0x77, 1 << 20), memset(P(big2), 0x88, 1 << 20);
    heap_free(big), heap_free(big2);
    uint32_t again = heap_alloc(1 << 20);
    CHECK("large spans coalesce", again, big);
    heap_free(again);
    heap_free(0);  // no-op, must not fault
    CHECK("free(0) no-op", 1, 1);
}

#define NTHREADS 8
#define ITERS 20000
static uint32_t HANDOFF[NTHREADS][64];  // pointers freed by the next thread
static int thread_bad[NTHREADS];

static void *worker(void *arg) {
    int id = (int)(intptr_t)arg, prev = (id + NTHREADS - 1) % NTHREADS;
    uint32_t mine[64];
    for (int it = 0; it < ITERS; it++) {
        uint32_t n = (uint32_t)((it * 2654435761u >> 8) % 60000);
        uint32_t p = heap_alloc(n);
        if (!p || heap_size(p) != n || !heap_owns(p)) thread_bad[id]++;
        if (p && n) {
            memset(P(p), (uint8_t)id, n < 4096 ? n : 4096);
            if (P(p)[0] != (uint8_t)id) thread_bad[id]++;
        }
        if (it % 4096 == 0 && p) {  // hand some blocks to another thread to free
            uint32_t slot = (uint32_t)(it / 4096 % 64);
            mine[slot] = p;
            __atomic_store_n(&HANDOFF[id][slot], p, __ATOMIC_RELEASE);
            continue;
        }
        if (it % 8192 == 8191) {  // free the previous thread's handed-off blocks
            for (int k = 0; k < 64; k++)
                if (HANDOFF[prev][k]) heap_free(HANDOFF[prev][k]), HANDOFF[prev][k] = 0;
        }
        if (p) heap_free(p);
    }
    // Exit with a populated per-thread cache (the destructor flush path) and a
    // few deliberately leaked small blocks.
    for (int k = 0; k < 100; k++) {
        uint32_t p = heap_alloc(48);
        if (k < 95) heap_free(p);
    }
    (void)mine;
    return NULL;
}

static void threaded(void) {
    pthread_t th[NTHREADS];
    for (int i = 0; i < NTHREADS; i++)
        if (pthread_create(&th[i], NULL, worker, (void *)(intptr_t)i)) { perror("pthread_create"); exit(2); }
    for (int i = 0; i < NTHREADS; i++) pthread_join(th[i], NULL);
    int bad = 0;
    for (int i = 0; i < NTHREADS; i++) bad += thread_bad[i];
    CHECK("8 threads x 20k alloc/free + handoff", bad, 0);
    for (int i = 0; i < NTHREADS; i++)
        for (int k = 0; k < 64; k++)
            if (HANDOFF[i][k]) heap_free(HANDOFF[i][k]);
    uint32_t p = heap_alloc(48);  // after thread-exit flushes, small allocs still work
    CHECK("alloc after thread exits", p && heap_owns(p) && heap_size(p) == 48, 1);
    if (p) memset(P(p), 0x42, 48), heap_free(p);
}

int main(void) {
    rt_init();  // maps guest MEM at its fixed host address
    sweep();
    basics();
    threaded();
    printf("heaptest: %s (%d failed)\n", fails ? "FAIL" : "ok", fails);
    return fails != 0;
}
