/*
 * Lift spike M4b backend (continuation 11): SPSC ring + macOS AUHAL HAL
 * output backend. DISCONNECTED BY DEFAULT: lift_auhal_backend_open/start are
 * called only from the probe's exact-env opt-in gate (main.c). The render
 * callback is the sole ring consumer and executes no guest code, locks,
 * allocation or logging; it only loads atomics, copies PCM preallocated at
 * open time, and zero-fills on shortage/fault. See M4B-DESIGN.md.
 */
#include "lift_auhal.h"
#include <stddef.h>
#include <string.h>
#include <time.h>
#include <pthread.h>
#include <stdlib.h>
#include <stdio.h>

#include <CoreAudio/CoreAudio.h>
#include <AudioToolbox/AudioToolbox.h>
#include <CoreFoundation/CoreFoundation.h>

/* Cont49 packed publish word layout: epoch[63:44] | cursor frames[43:0]. */
/* Cont50 layout: [epoch 63..44 | FAULT 43 | STOPPED 42 | cursor 41..0] */
#define LIFT_AUHAL_CURSOR_BITS 42
#define LIFT_AUHAL_CURSOR_MASK ((1ull << LIFT_AUHAL_CURSOR_BITS) - 1ull)
#define LIFT_AUHAL_STOPPED_BIT (1ull << 42)
#define LIFT_AUHAL_FAULT_BIT (1ull << 43)
#define LIFT_AUHAL_EPOCH_SHIFT 44
#define LIFT_AUHAL_EPOCH_MAX ((1ull << 20) - 1ull)

/* The staging ring itself is always compiled in; enablement is a RUNTIME
 * property (exact env opt-in + prerequisites), not a compile switch. With
 * no opt-in, stage_init refuses and the null path is unaffected. */
#ifndef LIFT_AUHAL_STAGING
#define LIFT_AUHAL_STAGING 1
#endif

_Static_assert((LIFT_AUHAL_CAPACITY_FRAMES & (LIFT_AUHAL_CAPACITY_FRAMES - 1)) == 0,
               "ring capacity must be a power of two");

/* ------------------------------------------------------------------ ring */
/* Cont48: the ONLY epoch bump site (grep-provable). Every fault/stop
 * transition routes through helpers that bump atomically with the flag. */
/* Cont50: THE single transition site. CAS loop flips flag bits + bumps
 * epoch atomically (one linearization point); cursor bits preserved.
 * Fault/stop state lives ONLY here in the pub word. */
/* Cont52: THE single transition site — flag bit via fetch_or, then epoch++
 * via fetch_add (two RMWs, bit-first ordering; see stage_transition body
 * for why a single combined fetch_add corrupts flags on repeats).
 * No CAS loops anywhere in transitions (grep-provable). */
static void stage_transition(LiftAuhalStage *s, uint64_t bits) {
    /* Cont52 (corrected single-RMW pair): fetch_or the flag bit FIRST, then
     * fetch_add epoch++. A single fetch_add((1<<44)|bit) is NOT idempotent:
     * re-adding a set bit carries into the next flag bit (STOPPED 42 ->
     * FAULT 43), corrupting state on the second stop transition (proven
     * by the device-loss run: FAULT bit cleared by later stop carries).
     * Bit-first ordering is safe in every interleaving: admissions either
     * see the bit (abort) or hold a pre-transition snapshot whose publish
     * CAS then fails on the changed word. No CAS loops; two RMWs total. */
    if (bits) atomic_fetch_or_explicit(&s->pub_word, bits, memory_order_acq_rel);
    atomic_fetch_add_explicit(&s->pub_word, (1ull << LIFT_AUHAL_EPOCH_SHIFT), memory_order_acq_rel);
}
void lift_auhal_stage_invalidate(LiftAuhalStage *s) { if (s) stage_transition(s, 0); }
int lift_auhal_stage_faulted(const LiftAuhalStage *s) {
    return s && (atomic_load_explicit(&s->pub_word, memory_order_acquire) & LIFT_AUHAL_FAULT_BIT) != 0;
}
int lift_auhal_stage_stopped(const LiftAuhalStage *s) {
    return s && (atomic_load_explicit(&s->pub_word, memory_order_acquire) & LIFT_AUHAL_STOPPED_BIT) != 0;
}
/* Cont52: callback fault = the same single fetch_add transition (bounded
 * by construction: one RMW, no loop) + caller's zero-fill. */
static void stage_fault_bounded(LiftAuhalStage *s) { stage_transition(s, LIFT_AUHAL_FAULT_BIT); }
uint64_t lift_auhal_stage_epoch(const LiftAuhalStage *s) {
    return s ? (atomic_load_explicit(&s->pub_word, memory_order_acquire) >> LIFT_AUHAL_EPOCH_SHIFT) : 0;
}
#ifdef LIFT_AUHAL_TEST_FAKE_STALL
/* Cont48 barrier hooks (fake builds only): pause at push phase points so
 * tests can land stop/fault mid-publish. Globals are test-visible. */
_Atomic int lift_auhal_fake_barrier_reached;
_Atomic int lift_auhal_fake_barrier_release;
static void stage_barrier(int id) {
    const char *e = getenv("LIFT_AUHAL_FAKE_BARRIER_AT");  // re-read per call (fake-only; ringtest drives ids sequentially)
    int at = e ? atoi(e) : 0;
    if (at == id) {
        atomic_store_explicit(&lift_auhal_fake_barrier_reached, id, memory_order_release);
        while (!atomic_load_explicit(&lift_auhal_fake_barrier_release, memory_order_acquire)) {
            struct timespec ts = {0, 500000}; nanosleep(&ts, NULL);
        }
    }
}
#else
static void stage_barrier(int id) { (void)id; }
#endif

int lift_auhal_stage_init(LiftAuhalStage *s, const LiftAuhalPrerequisites *p) {
    if (!s || !p) return 0;
    /* This object must be fresh and not concurrently visible. */
    memset(s, 0, sizeof *s);
    atomic_init(&s->pub_word, 0); atomic_init(&s->read_frame, 0);
    atomic_init(&s->underrun_frames, 0); atomic_init(&s->overflow_attempts, 0);
    atomic_init(&s->drained_frames, 0); atomic_init(&s->consumed_frames, 0); atomic_init(&s->enabled, 0);
    atomic_init(&s->drain_checksum, 0xcbf29ce484222325ull); atomic_init(&s->drain_checksum_frames, 0);  // cont55 FNV-1a64 basis
    atomic_init(&s->drain_max_ns, 0); atomic_init(&s->drain_max_dropped, 0);  // cont56/57
    { const char *hf = getenv("NOITAFORGE_LIFT_PCM_HASH_FRAMES");  // cont56 range limit (mirrors lift_null parse)
      if (!hf || !*hf) { s->hash_enabled = 1; s->hash_limit_frames = ~0ull; }
      else if (!strcmp(hf, "off") || !strcmp(hf, "0")) { s->hash_enabled = 0; s->hash_limit_frames = 0; }
      else { long long v = strtoll(hf, NULL, 10); s->hash_enabled = v > 0; s->hash_limit_frames = v > 0 ? (uint64_t)v : 0; } }
    if (!LIFT_AUHAL_STAGING || !p->explicit_runtime_enable ||
        !p->anomaly_rc31_resolved_and_accepted || !p->null_proof_accepted ||
        p->rate != 48000 || p->channels != LIFT_AUHAL_CHANNELS ||
        (p->block_frames != LIFT_AUHAL_FRAMES_PER_BLOCK && p->block_frames != 512 &&
         p->block_frames != 256) || p->num_buffers != 4 ||  // cont36: probe fixed 1024 / game negotiated 256; P2.3 chunk knob adds 512
        !p->pcm_float || !atomic_is_lock_free(&s->pub_word) ||
        !atomic_is_lock_free(&s->read_frame) ||
        !atomic_is_lock_free(&s->underrun_frames) ||
        !atomic_is_lock_free(&s->drained_frames) || !atomic_is_lock_free(&s->consumed_frames) ||
        !atomic_is_lock_free(&s->drain_checksum) || !atomic_is_lock_free(&s->drain_checksum_frames) || !atomic_is_lock_free(&s->drain_max_ns) || !atomic_is_lock_free(&s->drain_max_dropped) ||
        !atomic_is_lock_free(&s->enabled)) return 0;
    s->block_frames = p->block_frames;  // cont36: publish negotiated block before enabled
    atomic_store_explicit(&s->enabled, 1, memory_order_release);  // cont50: pub_word zero = epoch0/clear/cursor0 (STOPPED bit clear)
    return 1;
}

static int lift_auhal_stage_push_impl(LiftAuhalStage *s, const float *stereo, uint32_t frames, uint64_t epoch) {
    if (!s || !stereo || !frames || frames > LIFT_AUHAL_CAPACITY_FRAMES ||
        !atomic_load_explicit(&s->enabled, memory_order_acquire)) return 0;
    /* Cont52 admission: the FAULT/STOPPED bits below (from the same load as
     * the epoch/cursor snapshot) decide; no fold window exists. */
    uint64_t word0 = atomic_load_explicit(&s->pub_word, memory_order_acquire);
    if (word0 & (LIFT_AUHAL_FAULT_BIT | LIFT_AUHAL_STOPPED_BIT)) return 0;  // faulted/stopped: no admission
    uint64_t epoch0 = word0 >> LIFT_AUHAL_EPOCH_SHIFT;
    if (epoch0 != epoch) return 0;  // epoch changed since caller snapshot
    uint64_t w = word0 & LIFT_AUHAL_CURSOR_MASK;  // cursor snapshot (frames)
    uint64_t r = atomic_load_explicit(&s->read_frame, memory_order_acquire);
    /* Restart before 64-bit wrap, never use stale cursors. */
    if (w < r || w - r > LIFT_AUHAL_CAPACITY_FRAMES || w + frames > LIFT_AUHAL_CURSOR_MASK) {
        lift_auhal_stage_set_fault(s);
        return 0;
    }
    if (LIFT_AUHAL_CAPACITY_FRAMES - (w - r) < frames) {
        /* Overflow is a latched failure (Terra-S3 checklist), never a silent
         * drop: the callback zero-fills from the fault latch onward and the
         * coordinator terminates the witness. */
        atomic_fetch_add_explicit(&s->overflow_attempts, 1, memory_order_relaxed);
        lift_auhal_stage_set_fault(s);
        return 0;
    }
    stage_barrier(1);  // cont48: (a) before copy
    /* Phase 1: copy into ring slots BEYOND the published cursor (invisible
     * to the drain until phase-2 commits it). */
    for (uint32_t i = 0; i < frames; ++i) {
        if (i == frames / 2) stage_barrier(2);  // cont48: (b) mid-copy
        uint32_t index = (uint32_t)((w + i) & (LIFT_AUHAL_CAPACITY_FRAMES - 1));
        s->pcm[index * 2] = stereo[i * 2];
        s->pcm[index * 2 + 1] = stereo[i * 2 + 1];
    }
    stage_barrier(3);  // cont48: (c) before cursor publish
    /* Phase 2 (cont49/50): CAS commit on the packed word. Expected is the
     * EXACT admission word; any transition (epoch bump or flag flip, both
     * atomic in the same word) landing first changes the word and the CAS
     * fails -> abort discard, cursor unpublished. Bounded retries only
     * revalidate and retry the SAME desired commit (producer thread). */
    stage_barrier(4);  // cont49: (d) after validation, before commit CAS
    for (int tries = 0; tries < 64; tries++) {
        uint64_t cur = atomic_load_explicit(&s->pub_word, memory_order_acquire);
        if ((cur >> LIFT_AUHAL_EPOCH_SHIFT) != epoch0) return 0;  // linearized abort: transition landed
        if (cur & (LIFT_AUHAL_FAULT_BIT | LIFT_AUHAL_STOPPED_BIT)) return 0;
        if ((cur & LIFT_AUHAL_CURSOR_MASK) != w) return 0;  // cursor moved (single-producer invariant): discard honestly
        uint64_t desired = cur + frames;  // epoch/flags preserved, cursor+n (carry-safe: pre-checked bounds)
        if (atomic_compare_exchange_strong_explicit(&s->pub_word, &cur, desired,
                    memory_order_acq_rel, memory_order_acquire)) return 1;
    }
    return 0;  // CAS retries exhausted (bounded honest discard)
}
int lift_auhal_stage_push(LiftAuhalStage *s, const float *stereo, uint32_t frames) {
    if (!s) return 0;
    return lift_auhal_stage_push_impl(s, stereo, frames, lift_auhal_stage_epoch(s));
}
int lift_auhal_stage_push_epoch(LiftAuhalStage *s, const float *stereo, uint32_t frames, uint64_t epoch) {
    // Cont47+48: entry validation in impl + post-copy revalidation before publish.
    return lift_auhal_stage_push_impl(s, stereo, frames, epoch);
}
void lift_auhal_stage_drain(LiftAuhalStage *s, float *stereo, uint32_t frames) {
    if (!stereo) return;
    if (!s || !atomic_load_explicit(&s->enabled, memory_order_acquire)) {
        memset(stereo, 0, (size_t)frames * 2 * sizeof(float)); return;
    }
    uint64_t r = atomic_load_explicit(&s->read_frame, memory_order_relaxed);
    uint64_t w = atomic_load_explicit(&s->pub_word, memory_order_acquire) & LIFT_AUHAL_CURSOR_MASK;  // cont49 packed cursor
    if (w < r || w - r > LIFT_AUHAL_CAPACITY_FRAMES) {
        memset(stereo, 0, (size_t)frames * 2 * sizeof(float));
        stage_fault_bounded(s); return;  // cont51: drain runs in callback context — bounded only
    }
    uint32_t n = w - r < frames ? (uint32_t)(w - r) : frames;
    struct timespec dts0; uint64_t dt0_ns = clock_gettime(CLOCK_MONOTONIC, &dts0) == 0
        ? (uint64_t)dts0.tv_sec * 1000000000ull + (uint64_t)dts0.tv_nsec : 0;  // cont56 tap-cost timing
    for (uint32_t i = 0; i < n; ++i) {
        uint32_t index = (uint32_t)((r + i) & (LIFT_AUHAL_CAPACITY_FRAMES - 1));
        stereo[i * 2] = s->pcm[index * 2];
        stereo[i * 2 + 1] = s->pcm[index * 2 + 1];
    }
    if (s->hash_enabled && n) {  // cont55/56: drained-PCM checksum over true ring frames only (zero-fill excluded), first-N range-limited
        uint64_t done_f = atomic_load_explicit(&s->drain_checksum_frames, memory_order_relaxed);
        uint32_t hf = done_f < s->hash_limit_frames
            ? (uint32_t)((s->hash_limit_frames - done_f < n) ? (s->hash_limit_frames - done_f) : n) : 0;
        if (hf) {
            uint64_t h = atomic_load_explicit(&s->drain_checksum, memory_order_relaxed);
            const unsigned char *bp = (const unsigned char *)stereo;
            uint32_t nb = hf * 2 * (uint32_t)sizeof(float);
            for (uint32_t i = 0; i < nb; i++) { h ^= bp[i]; h *= 0x100000001b3ull; }
            atomic_store_explicit(&s->drain_checksum, h, memory_order_relaxed);
            atomic_fetch_add_explicit(&s->drain_checksum_frames, hf, memory_order_relaxed);
        }
    }
    if (dt0_ns) {  // cont56/57: record max copy+hash section with BOUNDED CAS budget (callback context: <=4 tries, then drop+count — an unbounded retry here could spin the realtime callback under contention)
        struct timespec dts1;
        if (!clock_gettime(CLOCK_MONOTONIC, &dts1)) {
            uint64_t dt1_ns = (uint64_t)dts1.tv_sec * 1000000000ull + (uint64_t)dts1.tv_nsec;
            uint64_t dt = dt1_ns > dt0_ns ? dt1_ns - dt0_ns : 0;
            uint64_t cur = atomic_load_explicit(&s->drain_max_ns, memory_order_relaxed);
            int landed = dt <= cur;  // already not a new max: nothing to do
            for (int t = 0; t < 4 && !landed; t++)
                landed = atomic_compare_exchange_weak_explicit(&s->drain_max_ns, &cur, dt, memory_order_relaxed, memory_order_relaxed);
            if (!landed && dt > cur) atomic_fetch_add_explicit(&s->drain_max_dropped, 1, memory_order_relaxed);  // budget exhausted: drop sample honestly
        }
    }
    if (n < frames) {
        memset(stereo + n * 2, 0, (size_t)(frames - n) * 2 * sizeof(float));
        atomic_fetch_add_explicit(&s->underrun_frames, frames - n, memory_order_relaxed);
    }
    /* Release publishes the freed space to the producer. */
    atomic_store_explicit(&s->read_frame, r + n, memory_order_release);
    atomic_fetch_add_explicit(&s->drained_frames, frames, memory_order_relaxed);  /* REQUESTED (incl zero-fill) */
    atomic_fetch_add_explicit(&s->consumed_frames, n, memory_order_relaxed);     // cont37 TRUE consumed
}

void lift_auhal_stage_stop(LiftAuhalStage *s) {
    if (s) stage_transition(s, LIFT_AUHAL_STOPPED_BIT);
}

void lift_auhal_stage_set_fault(LiftAuhalStage *s) {
    if (s) stage_transition(s, LIFT_AUHAL_FAULT_BIT);
}

uint64_t lift_auhal_stage_occupancy(const LiftAuhalStage *s) {
    if (!s || !atomic_load_explicit(&s->enabled, memory_order_acquire)) return 0;
    uint64_t w = atomic_load_explicit(&s->pub_word, memory_order_acquire) & LIFT_AUHAL_CURSOR_MASK;  // cont49 packed cursor
    uint64_t r = atomic_load_explicit(&s->read_frame, memory_order_acquire);
    return w >= r ? w - r : 0;
}

uint64_t lift_auhal_stage_free_frames(const LiftAuhalStage *s) {
    uint64_t occ = lift_auhal_stage_occupancy(s);
    return occ <= LIFT_AUHAL_CAPACITY_FRAMES ? LIFT_AUHAL_CAPACITY_FRAMES - occ : 0;
}

/* -------------------------------------------------------------- AUHAL backend */

struct LiftAuhalBackend {
    LiftAuhalStage *stage;
    AudioUnit unit; /* guarded by unit_mu for pointer reads/writes */
    pthread_mutex_t unit_mu;
    int initialized; /* AudioUnitInitialize done */
    _Atomic int started;
    AudioObjectID device_id;
    char device_name[128];
    char device_uid[128];
    /* Preallocated interleaved drain scratch (capacity frames). Allocated at
     * open (coordinator thread); touched only by the render callback. */
    float *scratch;
    _Atomic int active;    /* callback may consume ring */
    _Atomic int stopping;  /* coordinator requested stop: zero-fill */
    _Atomic uint64_t cb_calls, cb_frames, cb_zero_frames, cb_fault_frames;
    _Atomic uint64_t cb_entered, cb_exited; /* in-flight proof for quiescence */
    _Atomic int cb_active;                 /* reentry latch: 1 while a callback is inside */
    _Atomic uint64_t cb_reentries;         /* concurrent/reentrant entries refused */
    /* Independent host watchdog (REV3 blocker 1): fires the stop sequence
     * at the monotonic 5 s deadline even if the coordinator thread is
     * stalled inside a guest call. Single-claim arbitration ensures
     * exactly one thread performs be_do_stop. */
    pthread_t watchdog_thread;
    int watchdog_created, watchdog_joined;
    uint64_t deadline_ns; /* plain; written before pthread_create (session cap; 0 = uncapped production) */
    uint64_t start_deadline_ns; /* cont82: independent 10s AudioOutputUnitStart bound, always armed */
    uint64_t max_session_frames; /* cont36: callback frame budget (default LIFT_AUHAL_MAX_SESSION_FRAMES) */
    uint32_t session_cap_s;      /* cont36: watchdog deadline seconds (default 5; game diagnostic 60) */
    pthread_t fake_thread;       /* cont36 fake-ok drain thread (compile-gated fake only) */
    int fake_thread_created, fake_thread_joined;
    _Atomic int watchdog_stop_req, stop_claimed, watchdog_fired;
    _Atomic uint64_t fired_at_ns; /* cont39: monotonic firing timestamp (first-wins), classify vs deadline_ns */
    _Atomic int stop_result; /* 0 ok, -1 failed (set by claim winner) */
    _Atomic int start_done;    /* AudioOutputUnitStart returned (watchdog may act) */
    _Atomic int stop_complete; /* published AFTER stop_result by claim winner */
    _Atomic int stop_attempted; /* be_do_stop entered by the claim winner */
    /* REV5: hard_mute is set by the watchdog AT expiry (pre-start_done too):
     * the callback checks it every render and hard-zeroes without consuming
     * the ring, so output stays silent from expiry onward even if a stalled
     * Start returns late. start_stalled records that the coordinator gave
     * up waiting for Start (honest stop_unconfirmed state). */
    _Atomic int hard_mute, unit_running, start_stalled;
    _Atomic int watchdog_done; /* set by watchdog thread as its last action */
    pthread_t start_thread;
    int start_thread_created, start_thread_joined;
    int fake; /* REV6 test hook (compile-gated): no device resolved/created/started */
    OSStatus start_status; /* written by start thread before start_done release-store */
};

/* Zero up to `frames` frames in the single negotiated interleaved buffer,
 * bounded by that buffer's own mDataByteSize (64-bit math throughout). */
static void be_zero_buffer(const AudioBuffer *ab, UInt32 frames) {
    if (!ab || !ab->mData) return;
    uint64_t want = (uint64_t)frames * 8ull;
    uint64_t nbytes = ab->mDataByteSize;
    if (nbytes > want) nbytes = want;
    memset(ab->mData, 0, (size_t)nbytes);
}

/* AUHAL render callback: SOLE ring consumer. No guest execution, no locks,
 * no allocation, no logging, no waiting. Single-exit with in-flight
 * counters (entered/exited) so stop can prove quiescence robustly.
 * Negotiated layout is exactly one interleaved stereo float buffer; any
 * other layout is a latched fault with bounded zero-fill. The 5 s session
 * cap is CLAMPED per slice: real audio is fed only up to the remaining
 * frame budget, the rest of the slice is zero-filled, so no slice can
 * cross LIFT_AUHAL_MAX_SESSION_FRAMES. Handles arbitrary slice sizes
 * (chunked through preallocated scratch) and ring wrap. */
static OSStatus auhal_render(void *refcon,
                             AudioUnitRenderActionFlags *flags,
                             const AudioTimeStamp *ts,
                             UInt32 bus_number, UInt32 frames,
                             AudioBufferList *io_data) {
    (void)flags; (void)ts; (void)bus_number;
    LiftAuhalBackend *be = (LiftAuhalBackend *)refcon;
    if (!be || !io_data) return noErr;
    atomic_fetch_add_explicit(&be->cb_entered, 1, memory_order_relaxed);
    atomic_fetch_add_explicit(&be->cb_calls, 1, memory_order_relaxed);

    /* Strict layout validation (64-bit bounds): exactly 1 buffer, non-NULL,
     * byte size covers frames*8 without overflow. */
    int layout_ok = io_data->mNumberBuffers == 1 && io_data->mBuffers[0].mData &&
                    io_data->mBuffers[0].mNumberChannels == 2 &&
                    (uint64_t)io_data->mBuffers[0].mDataByteSize >= (uint64_t)frames * 8ull;
    uint64_t session_frames = atomic_load_explicit(&be->cb_frames, memory_order_relaxed);
    uint64_t max_frames = be->session_cap_s == 0 ? UINT64_MAX  // cont81 uncapped production (0 set only via set_session_cap(0))
                                                 : be->max_session_frames ? be->max_session_frames : LIFT_AUHAL_MAX_SESSION_FRAMES;
    uint64_t remaining = session_frames < max_frames ? max_frames - session_frames : 0;
    int fault = lift_auhal_stage_faulted(be->stage);  // cont50: decode from pub word
    int stopping = atomic_load_explicit(&be->stopping, memory_order_acquire) != 0;
    int active = atomic_load_explicit(&be->active, memory_order_acquire) != 0;
    /* REV5: hard-mute from the watchdog at deadline expiry — checked every
     * render, before any ring consumption, even if a stalled Start returns
     * late and callbacks begin after expiry. */
    int hard_mute = atomic_load_explicit(&be->hard_mute, memory_order_acquire) != 0;

    /* REV6 reentry latch (Terra-S3 risk 2): exactly one consumer may be
     * inside the ring path. A concurrent/reentrant second entry loses the
     * CAS, latches the stage fault, counts cb_reentries, zero-fills within
     * validated bounds, and returns WITHOUT touching ring or scratch and
     * WITHOUT clearing cb_active (owned by the first callback).
     * Known limitation (accepted): the winner loaded fault/active BEFORE
     * the CAS, so an in-flight winner slice may finish after a loser
     * latches the fault — silence is bounded to the current slice, not
     * instantaneous. No ring corruption is possible (single consumer). */
    {
        int exp = 0;
        if (!atomic_compare_exchange_strong_explicit(&be->cb_active, &exp, 1,
                                                     memory_order_acq_rel, memory_order_relaxed)) {
            atomic_fetch_add_explicit(&be->cb_reentries, 1, memory_order_relaxed);
            stage_fault_bounded(be->stage);
            if (layout_ok) {
                be_zero_buffer(&io_data->mBuffers[0], frames);
            } else {
                for (UInt32 b = 0; b < io_data->mNumberBuffers && b < 8; b++)
                    be_zero_buffer(&io_data->mBuffers[b], frames);
            }
            atomic_fetch_add_explicit(&be->cb_zero_frames, frames, memory_order_relaxed);
            atomic_fetch_add_explicit(&be->cb_frames, frames, memory_order_relaxed);
            atomic_fetch_add_explicit(&be->cb_exited, 1, memory_order_relaxed);
            return noErr;
        }
    }

    if (!layout_ok || fault || stopping || !active || hard_mute || remaining == 0) {
        if (!layout_ok) {
            atomic_fetch_add_explicit(&be->cb_fault_frames, frames, memory_order_relaxed);
            stage_fault_bounded(be->stage);
            /* Bounded zero-fill of whatever buffers exist, each within its
             * own byte size (covers the unexpected-layout case safely). */
            for (UInt32 b = 0; b < io_data->mNumberBuffers && b < 8; b++)
                be_zero_buffer(&io_data->mBuffers[b], frames);
        } else {
            be_zero_buffer(&io_data->mBuffers[0], frames);
        }
        atomic_fetch_add_explicit(&be->cb_zero_frames, frames, memory_order_relaxed);
        atomic_fetch_add_explicit(&be->cb_frames, frames, memory_order_relaxed);
        atomic_store_explicit(&be->cb_active, 0, memory_order_release);
        atomic_fetch_add_explicit(&be->cb_exited, 1, memory_order_relaxed);
        return noErr;
    }

    /* Clamp real-audio frames to the remaining session budget. */
    uint32_t feed = frames;
    if ((uint64_t)feed > remaining) feed = (uint32_t)remaining;
    uint32_t done = 0;
    while (done < feed) {
        uint32_t slice = feed - done;
        if (slice > LIFT_AUHAL_CAPACITY_FRAMES) slice = LIFT_AUHAL_CAPACITY_FRAMES;
        lift_auhal_stage_drain(be->stage, be->scratch, slice);
        memcpy((char *)io_data->mBuffers[0].mData + (size_t)done * 8u,
               be->scratch, (size_t)slice * 8u);
        done += slice;
    }
    if (feed < frames) {
        /* Tail of this slice is beyond the 5 s cap: silence, counted. */
        memset((char *)io_data->mBuffers[0].mData + (size_t)feed * 8u, 0,
               (size_t)(frames - feed) * 8u);
        atomic_fetch_add_explicit(&be->cb_zero_frames, frames - feed, memory_order_relaxed);
    }
    atomic_fetch_add_explicit(&be->cb_frames, frames, memory_order_relaxed);
    atomic_store_explicit(&be->cb_active, 0, memory_order_release);
    atomic_fetch_add_explicit(&be->cb_exited, 1, memory_order_relaxed);
    return noErr;
}

static int cfstring_to_buf(CFTypeRef v, char *buf, size_t bufsz) {
    if (!v || CFGetTypeID(v) != CFStringGetTypeID()) return -1;
    return CFStringGetCString((CFStringRef)v, buf, bufsz, kCFStringEncodingUTF8) ? 0 : -1;
}

static OSStatus get_string_prop(AudioObjectID obj, AudioObjectPropertySelector sel,
                                char *buf, size_t bufsz) {
    AudioObjectPropertyAddress addr = {sel, kAudioObjectPropertyScopeGlobal,
                                       kAudioObjectPropertyElementMain};
    CFStringRef str = NULL;
    UInt32 sz = sizeof(str);
    OSStatus st = AudioObjectGetPropertyData(obj, &addr, 0, NULL, &sz, &str);
    if (st != noErr || !str) return st ? st : -1;
    int rc = cfstring_to_buf(str, buf, bufsz);
    CFRelease(str);
    return rc ? -1 : noErr;
}

/* Resolve exact device (REV3 caveat a): if BOTH UID and ID are supplied
 * they must identify the SAME device; if only one is supplied it must
 * match exactly. Enumeration only (device list query); creates/opens
 * nothing. Returns 0 with *out_id set. */
static int resolve_device(const char *uid, uint32_t id, uint32_t *out_id,
                          char *name_buf, size_t name_sz,
                          char *uid_buf, size_t uid_sz, OSStatus *err_out) {
    AudioObjectPropertyAddress addr = {kAudioHardwarePropertyDevices,
                                       kAudioObjectPropertyScopeGlobal,
                                       kAudioObjectPropertyElementMain};
    UInt32 sz = 0;
    OSStatus st = AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &addr, 0, NULL, &sz);
    *err_out = st;
    if (st != noErr || sz == 0) return -1;
    AudioObjectID *list = (AudioObjectID *)malloc(sz);
    if (!list) return -1;
    st = AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, &sz, list);
    if (st != noErr) { *err_out = st; free(list); return -1; }
    uint32_t count = sz / sizeof(AudioObjectID);
    int found = -1;
    for (uint32_t i = 0; i < count && found < 0; i++) {
        int id_match = id && list[i] == id;
        int uid_match = 0;
        if (uid) {
            char u[160];
            uid_match = get_string_prop(list[i], kAudioDevicePropertyDeviceUID, u, sizeof u) == noErr &&
                        !strcmp(u, uid);
        }
        if (uid && id) { if (uid_match && id_match) found = (int)i; }
        else if (uid) { if (uid_match) found = (int)i; }
        else if (id_match) found = (int)i;
    }
    int rc = -1;
    if (found >= 0) {
        *out_id = list[found];
        if (get_string_prop(list[found], kAudioObjectPropertyName, name_buf, name_sz) != noErr)
            snprintf(name_buf, name_sz, "(name unavailable)");
        if (get_string_prop(list[found], kAudioDevicePropertyDeviceUID, uid_buf, uid_sz) != noErr)
            snprintf(uid_buf, uid_sz, "(uid unavailable)");
        rc = 0;
    }
    free(list);
    return rc;
}

/* Cont81 production entry: resolve the system DEFAULT output device
 * (kAudioObjectPropertyDefaultOutputDevice on the system object) and
 * open it by UID through the exact-selector path. Enumeration/query
 * only until backend_open itself creates the unit. */
LiftAuhalBackend *lift_auhal_backend_open_default(LiftAuhalStage *stage,
                                                  LiftAuhalBackendInfo *info_out) {
    AudioDeviceID dev = 0;
    OSStatus st = -1;
    const AudioObjectPropertyScope scopes[2] = {kAudioObjectPropertyScopeGlobal,
                                                kAudioObjectPropertyScopeOutput};
    for (int i = 0; i < 2 && (!dev || st != noErr); i++) {
        AudioObjectPropertyAddress addr = {kAudioHardwarePropertyDefaultOutputDevice,
                                           scopes[i], kAudioObjectPropertyElementMain};
        UInt32 sz = sizeof(dev);
        dev = 0;
        st = AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, &sz, &dev);
    }
    char uid[256] = "";
    if (st == noErr && dev) st = get_string_prop(dev, kAudioDevicePropertyDeviceUID, uid, sizeof uid);
    if (st != noErr || !dev || !*uid) {
        fprintf(stderr, "[lift-auhal] production default-device resolve FAILED st=%d id=%u (no default output device; fail closed)\n",
                (int)st, (unsigned)dev);
        if (info_out) { memset(info_out, 0, sizeof *info_out); info_out->open_status = st ? st : -1; }
        return NULL;
    }
    fprintf(stderr, "[lift-auhal] production default output device id=%u uid=\"%s\" (resolved internally, no selector env)\n",
            (unsigned)dev, uid);
    return lift_auhal_backend_open(stage, uid, 0, info_out);
}

LiftAuhalBackend *lift_auhal_backend_open(LiftAuhalStage *stage,
                                          const char *device_uid_or_null,
                                          uint32_t device_id_or_zero,
                                          LiftAuhalBackendInfo *info_out) {
    memset(info_out ? (void *)info_out : &(LiftAuhalBackendInfo){0}, 0,
           info_out ? sizeof *info_out : 0);
    LiftAuhalBackendInfo local_info;
    memset(&local_info, 0, sizeof local_info);
    if (!info_out) info_out = &local_info;
    if (!stage) { info_out->open_status = -1; return NULL; }
    if (!device_uid_or_null || !*device_uid_or_null) device_uid_or_null = NULL;
    if (!device_uid_or_null && !device_id_or_zero) {
        fprintf(stderr, "[lift-auhal] open REFUSED: no explicit device selector (UID/ID required; no default-device fallback)\n");
        info_out->open_status = -1;
        return NULL;
    }
    LiftAuhalBackend *be = (LiftAuhalBackend *)calloc(1, sizeof *be);
    if (!be) { info_out->open_status = -1; return NULL; }
    be->stage = stage;
    be->max_session_frames = LIFT_AUHAL_MAX_SESSION_FRAMES;  // cont36 default = probe 5 s cap
    be->session_cap_s = 5;
    atomic_init(&be->active, 0); atomic_init(&be->stopping, 0);
    atomic_init(&be->cb_calls, 0); atomic_init(&be->cb_frames, 0);
    atomic_init(&be->cb_zero_frames, 0); atomic_init(&be->cb_fault_frames, 0);
    atomic_init(&be->cb_entered, 0); atomic_init(&be->cb_exited, 0);
    atomic_init(&be->cb_active, 0); atomic_init(&be->cb_reentries, 0);
    atomic_init(&be->watchdog_stop_req, 0); atomic_init(&be->stop_claimed, 0);
    atomic_init(&be->fired_at_ns, 0);
    atomic_init(&be->watchdog_fired, 0); atomic_init(&be->stop_result, 0);
    atomic_init(&be->start_done, 0); atomic_init(&be->stop_complete, 0);
    atomic_init(&be->hard_mute, 0); atomic_init(&be->unit_running, 0); atomic_init(&be->start_stalled, 0);
    atomic_init(&be->watchdog_done, 0);
    atomic_init(&be->stop_attempted, 0);
    atomic_init(&be->started, 0);
    pthread_mutex_init(&be->unit_mu, NULL); /* coordinator/watchdog only; never held by callback */
    if (!atomic_is_lock_free(&be->active) || !atomic_is_lock_free(&be->stopping) ||
        !atomic_is_lock_free(&be->cb_calls) || !atomic_is_lock_free(&be->cb_frames) ||
        !atomic_is_lock_free(&be->cb_zero_frames) || !atomic_is_lock_free(&be->cb_fault_frames) ||
        !atomic_is_lock_free(&be->cb_entered) || !atomic_is_lock_free(&be->cb_exited) ||
        !atomic_is_lock_free(&be->cb_active) || !atomic_is_lock_free(&be->cb_reentries) ||
        !atomic_is_lock_free(&be->watchdog_stop_req) || !atomic_is_lock_free(&be->stop_claimed) ||
        !atomic_is_lock_free(&be->watchdog_fired) || !atomic_is_lock_free(&be->stop_result) ||
        !atomic_is_lock_free(&be->start_done) || !atomic_is_lock_free(&be->stop_complete) ||
        !atomic_is_lock_free(&be->hard_mute) || !atomic_is_lock_free(&be->unit_running) ||
        !atomic_is_lock_free(&be->watchdog_done) ||
        !atomic_is_lock_free(&be->start_stalled) || !atomic_is_lock_free(&be->stop_attempted) ||
        !atomic_is_lock_free(&be->started)) {
        fprintf(stderr, "[lift-auhal] backend atomics NOT lock-free (fail closed, before any device query beyond selector check)\n");
        free(be); info_out->open_status = -1; return NULL;
    }
    be->scratch = (float *)calloc(LIFT_AUHAL_CAPACITY_FRAMES * 2, sizeof(float));
    if (!be->scratch) { free(be); info_out->open_status = -1; return NULL; }

#ifdef LIFT_AUHAL_TEST_FAKE_STALL
    /* REV6 test hook (compile-time gated, shipped builds never define it;
     * runtime env additionally required): fake backend whose Start thread
     * sleeps instead of starting. NO device is resolved, created or
     * started — exercises the stalled-Start bounded-abort path only. */
    { const char *fe = getenv("LIFT_AUHAL_FAKE_STALL_START");
      if (fe && !strcmp(fe, "1")) {
          be->fake = 1;
          be->initialized = 1;
          be->unit = NULL;
          snprintf(be->device_name, sizeof be->device_name, "(fake-stall test device)");
          snprintf(be->device_uid, sizeof be->device_uid, "(fake)");
          info_out->device_id = 0;
          snprintf(info_out->device_name, sizeof info_out->device_name, "%s", be->device_name);
          snprintf(info_out->device_uid, sizeof info_out->device_uid, "%s", be->device_uid);
          info_out->rate = 48000; info_out->channels = 2;
          info_out->open_status = noErr;
          fprintf(stderr, "[lift-auhal] OPEN ok (FAKE-STALL TEST BUILD: no device resolved/created/started)\n");
          return be;
      } }
    /* Cont36 fake-ok test backend (same compile gate): Start succeeds and a
     * drain thread feeds the REAL render callback synthetic buffers, so
     * game-path AUHAL selection/teardown can be proven with NO device. */
    { const char *fe = getenv("LIFT_AUHAL_FAKE_OK");
      if (fe && !strcmp(fe, "1")) {
          be->fake = 2;
          be->initialized = 1;
          be->unit = NULL;
          snprintf(be->device_name, sizeof be->device_name, "(fake-ok test device)");
          snprintf(be->device_uid, sizeof be->device_uid, "(fake-ok)");
          info_out->device_id = 0;
          snprintf(info_out->device_name, sizeof info_out->device_name, "%s", be->device_name);
          snprintf(info_out->device_uid, sizeof info_out->device_uid, "%s", be->device_uid);
          info_out->rate = 48000; info_out->channels = 2;
          info_out->open_status = noErr;
          fprintf(stderr, "[lift-auhal] OPEN ok (FAKE-OK TEST BUILD: no device resolved/created/started)\n");
          return be;
      } }
#endif

    OSStatus st;
    st = resolve_device(device_uid_or_null, device_id_or_zero, (uint32_t *)&be->device_id,
                        be->device_name, sizeof be->device_name,
                        be->device_uid, sizeof be->device_uid, &st);
    if (st != 0) {
        fprintf(stderr, "[lift-auhal] device resolve FAILED (uid=%s id=%u): no such audio device; nothing opened\n",
                device_uid_or_null ? device_uid_or_null : "(id)", device_id_or_zero);
        info_out->open_status = st;
        free(be->scratch); free(be);
        return NULL;
    }
    fprintf(stderr, "[lift-auhal] resolved device id=%u name=\"%s\" uid=\"%s\" (enumeration only; unit not yet created)\n",
            (unsigned)be->device_id, be->device_name, be->device_uid);

    AudioComponentDescription desc;
    memset(&desc, 0, sizeof desc);
    desc.componentType = kAudioUnitType_Output;
    desc.componentSubType = kAudioUnitSubType_HALOutput;
    desc.componentManufacturer = kAudioUnitManufacturer_Apple;
    AudioComponent comp = AudioComponentFindNext(NULL, &desc);
    if (!comp) {
        fprintf(stderr, "[lift-auhal] HALOutput component not found\n");
        info_out->open_status = -1; free(be->scratch); free(be); return NULL;
    }
    st = AudioComponentInstanceNew(comp, &be->unit);
    if (st != noErr) {
        fprintf(stderr, "[lift-auhal] AudioComponentInstanceNew failed %#x\n", (unsigned)st);
        info_out->open_status = st; free(be->scratch); free(be); return NULL;
    }
    /* From here, rollback in reverse order: Uninitialize (if done) -> Dispose. */
    int fail = 0;
    AudioObjectID dev = be->device_id;
    st = AudioUnitSetProperty(be->unit, kAudioOutputUnitProperty_CurrentDevice,
                              kAudioUnitScope_Global, 0, &dev, sizeof dev);
    if (st != noErr) { fprintf(stderr, "[lift-auhal] SetProperty CurrentDevice failed %#x\n", (unsigned)st); fail = 1; }
    /* REV9 exact HALOutput configuration (attempt-1 root cause: EnableIO on
     * Input element 0 = kAudioUnitErr_InvalidElement -10877):
     *   - disable the INPUT element: EnableIO=0, Input scope, element 1
     *   - enable the OUTPUT element: EnableIO=1, Output scope, element 0
     * Both checked + read back; failure of either fails closed.
     * (StreamFormat/render callback stay on Input scope element 0 below,
     * which is the correct client side for HALOutput.) */
    UInt32 io_zero = 0, io_one = 1, io_back = 0xdeadbeefu;
    UInt32 io_sz = sizeof io_back;
    if (!fail) {
        st = AudioUnitSetProperty(be->unit, kAudioOutputUnitProperty_EnableIO,
                                  kAudioUnitScope_Input, 1, &io_zero, sizeof io_zero);
        fprintf(stderr, "[lift-auhal] EnableIO(input,el=1)=0 st=%#x\n", (unsigned)st);
        if (st != noErr) { fail = 1; }
    }
    if (!fail) {
        st = AudioUnitSetProperty(be->unit, kAudioOutputUnitProperty_EnableIO,
                                  kAudioUnitScope_Output, 0, &io_one, sizeof io_one);
        fprintf(stderr, "[lift-auhal] EnableIO(output,el=0)=1 st=%#x\n", (unsigned)st);
        if (st != noErr) { fail = 1; }
    }
    if (!fail) {
        io_back = 0xdeadbeefu; io_sz = sizeof io_back;
        OSStatus st2 = AudioUnitGetProperty(be->unit, kAudioOutputUnitProperty_EnableIO,
                                            kAudioUnitScope_Output, 0, &io_back, &io_sz);
        fprintf(stderr, "[lift-auhal] EnableIO read-back(output,el=0) st=%#x value=%u (expect 1)\n",
                (unsigned)st2, io_back);
        if (st2 != noErr || io_back != 1) fail = 1;
    }
    if (!fail) {
        io_back = 0xdeadbeefu; io_sz = sizeof io_back;
        OSStatus st2 = AudioUnitGetProperty(be->unit, kAudioOutputUnitProperty_EnableIO,
                                            kAudioUnitScope_Input, 1, &io_back, &io_sz);
        fprintf(stderr, "[lift-auhal] EnableIO read-back(input,el=1) st=%#x value=%u (expect 0)\n",
                (unsigned)st2, io_back);
        if (st2 != noErr || io_back != 0) fail = 1;
    }
    AudioStreamBasicDescription fmt;
    memset(&fmt, 0, sizeof fmt);
    fmt.mSampleRate = 48000.0;
    fmt.mFormatID = kAudioFormatLinearPCM;
    fmt.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
    fmt.mBytesPerPacket = 4 * 2;
    fmt.mFramesPerPacket = 1;
    fmt.mBytesPerFrame = 4 * 2;
    fmt.mChannelsPerFrame = 2;
    fmt.mBitsPerChannel = 32;
    if (!fail) {
        st = AudioUnitSetProperty(be->unit, kAudioUnitProperty_StreamFormat,
                                  kAudioUnitScope_Input, 0, &fmt, sizeof fmt);
        if (st != noErr) { fprintf(stderr, "[lift-auhal] SetProperty StreamFormat(48kHz float stereo) failed %#x\n", (unsigned)st); fail = 1; }
    }
    if (!fail) {
        AudioStreamBasicDescription back;
        UInt32 bsz = sizeof back;
        st = AudioUnitGetProperty(be->unit, kAudioUnitProperty_StreamFormat,
                                  kAudioUnitScope_Input, 0, &back, &bsz);
        /* Full ASBD contract (Terra-S3 blocker 4): rate, format, float+
         * packed flags with non-interleaved CLEAR, interleaved float32
         * geometry: bytesPerFrame == channels*4, framesPerPacket == 1,
         * bytesPerPacket == framesPerPacket*bytesPerFrame. */
        if (st != noErr || back.mSampleRate != 48000.0 || back.mChannelsPerFrame != 2 ||
            back.mFormatID != kAudioFormatLinearPCM ||
            !(back.mFormatFlags & kAudioFormatFlagIsFloat) ||
            !(back.mFormatFlags & kAudioFormatFlagIsPacked) ||
            (back.mFormatFlags & kAudioFormatFlagIsNonInterleaved) ||
            back.mBitsPerChannel != 32 || back.mFramesPerPacket != 1 ||
            back.mBytesPerFrame != 8 || back.mBytesPerPacket != 8) {
            fprintf(stderr, "[lift-auhal] stream format read-back MISMATCH st=%#x rate=%.1f ch=%u flags=%#x bits=%u fpp=%u bpf=%u bpp=%u (fail closed)\n",
                    (unsigned)st, back.mSampleRate, (unsigned)back.mChannelsPerFrame,
                    (unsigned)back.mFormatFlags, (unsigned)back.mBitsPerChannel,
                    (unsigned)back.mFramesPerPacket, (unsigned)back.mBytesPerFrame,
                    (unsigned)back.mBytesPerPacket);
            fail = 1;
        } else {
            info_out->rate = 48000; info_out->channels = 2;
        }
    }
    AURenderCallbackStruct cb;
    memset(&cb, 0, sizeof cb);
    cb.inputProc = auhal_render;
    cb.inputProcRefCon = be;
    if (!fail) {
        st = AudioUnitSetProperty(be->unit, kAudioUnitProperty_SetRenderCallback,
                                  kAudioUnitScope_Input, 0, &cb, sizeof cb);
        if (st != noErr) { fprintf(stderr, "[lift-auhal] SetRenderCallback failed %#x\n", (unsigned)st); fail = 1; }
    }
    if (!fail) {
        st = AudioUnitInitialize(be->unit);
        if (st != noErr) { fprintf(stderr, "[lift-auhal] AudioUnitInitialize failed %#x\n", (unsigned)st); fail = 1; }
        else be->initialized = 1;
    }
    if (fail) {
        /* Reverse-order rollback with checked results; never started.
         * REV3 blocker 5: if Uninitialize/Dispose FAILS and the render
         * callback may already be registered, do NOT free be/scratch that
         * a callback could touch — retain them intentionally (leaked
         * until process exit) and fail closed with a distinct status. */
        OSStatus rst = noErr, dst = noErr;
        int retain = 0;
        if (be->initialized) {
            rst = AudioUnitUninitialize(be->unit);
            fprintf(stderr, "[lift-auhal] rollback Uninitialize st=%#x\n", (unsigned)rst);
            if (rst != noErr) retain = 1;
        }
        if (!retain) {
            dst = AudioComponentInstanceDispose(be->unit);
            fprintf(stderr, "[lift-auhal] open FAILED -> rollback Dispose st=%#x (never started, st=%#x)\n",
                    (unsigned)dst, (unsigned)st);
            if (dst != noErr) retain = 1;
        }
        if (retain) {
            fprintf(stderr, "[lift-auhal] FATAL rollback retained state (uninit=%#x dispose=%#x): be+scratch intentionally NOT freed (callback may be registered)\n",
                    (unsigned)rst, (unsigned)dst);
            info_out->open_status = rst != noErr ? rst : dst;
            return NULL; /* leaked by design; witness process exits */
        }
        fprintf(stderr, "[lift-auhal] open FAILED -> rolled back cleanly (never started, st=%#x)\n", (unsigned)st);
        info_out->open_status = st ? st : -1;
        free(be->scratch); free(be);
        return NULL;
    }
    info_out->device_id = (uint32_t)be->device_id;
    snprintf(info_out->device_name, sizeof info_out->device_name, "%s", be->device_name);
    snprintf(info_out->device_uid, sizeof info_out->device_uid, "%s", be->device_uid);
    info_out->open_status = noErr;
    fprintf(stderr, "[lift-auhal] OPEN ok device id=%u name=\"%s\" uid=\"%s\" format=48000Hz stereo float32 initialized=1 started=0 (callback registered, device NOT started)\n",
            (unsigned)be->device_id, be->device_name, be->device_uid);
    return be;
}

static uint64_t be_now_ns(void);
static void be_mark_watchdog_fired(LiftAuhalBackend *be);  // cont39 fwd (definition at watchdog)
static void *be_watchdog_main(void *arg);
static int be_do_stop(LiftAuhalBackend *be);

/* Start control thread (REV5 blocker 1): runs AudioOutputUnitStart off the
 * coordinator thread so a stalled Start can never block the coordinator
 * past the deadline. On late return after expiry it refuses activation
 * (started/active never set) and self-stops under the single-claim
 * arbitration; the callback hard-mutes from expiry regardless. */
#ifdef LIFT_AUHAL_TEST_FAKE_STALL
static void *be_fake_drain_main(void *arg);  // cont36 fake-ok drain (defined below start)
#endif
static void *be_start_main(void *arg) {
    LiftAuhalBackend *be = (LiftAuhalBackend *)arg;
#ifdef LIFT_AUHAL_TEST_FAKE_STALL
    if (be->fake == 2) {
        /* Fake-ok: publish started/active, spawn the drain thread, return.
         * The coordinator's bounded wait sees start_done + status noErr. */
        be->start_status = noErr;
        atomic_store_explicit(&be->unit_running, 1, memory_order_release);
        atomic_store_explicit(&be->started, 1, memory_order_release);
        atomic_store_explicit(&be->active, 1, memory_order_release);
        int crc = pthread_create(&be->fake_thread, NULL, be_fake_drain_main, be);
        if (crc) { be->start_status = -1; atomic_store_explicit(&be->start_done, 1, memory_order_release); return NULL; }
        be->fake_thread_created = 1; be->fake_thread_joined = 0;
        atomic_store_explicit(&be->start_done, 1, memory_order_release);
        return NULL;
    }
    if (be->fake) {
        /* Simulate a Start that never returns (60 s sleep ≫ deadline). */
        for (int i = 0; i < 600; i++) {
            struct timespec ts = {0, 100 * 1000 * 1000};
            nanosleep(&ts, NULL);
        }
        be->start_status = -1;
        atomic_store_explicit(&be->start_done, 1, memory_order_release);
        return NULL;
    }
#endif
    pthread_mutex_lock(&be->unit_mu);
    AudioUnit unit = be->unit;
    pthread_mutex_unlock(&be->unit_mu);
    OSStatus st = unit ? AudioOutputUnitStart(unit) : -1;
    be->start_status = st; /* plain store, published by start_done release below */
    if (st == noErr) {
        atomic_store_explicit(&be->unit_running, 1, memory_order_release);
        if (atomic_load_explicit(&be->hard_mute, memory_order_acquire) ||
            atomic_load_explicit(&be->watchdog_fired, memory_order_acquire)) {
            /* Deadline expired while Start was in flight: NEVER enable
             * output (started/active stay 0; callback hard-mutes if it
             * fires at all). Cont84 ordering fix: run the late-Start
             * self-stop cleanup FIRST and publish start_done ONLY after
             * it completes — joiners/watchdog claimants must never treat
             * Start as finished while cleanup is still disposing. */
            int expected = 0;
            if (atomic_compare_exchange_strong_explicit(&be->stop_claimed, &expected, 1,
                                                        memory_order_acq_rel, memory_order_relaxed)) {
                int rc = be_do_stop(be);
                atomic_store_explicit(&be->stop_result, rc, memory_order_release);
                atomic_store_explicit(&be->stop_complete, 1, memory_order_release);
            }
            atomic_store_explicit(&be->start_done, 1, memory_order_release);
            return NULL;
        }
        atomic_store_explicit(&be->started, 1, memory_order_release);
        atomic_store_explicit(&be->active, 1, memory_order_release);
    }
    atomic_store_explicit(&be->start_done, 1, memory_order_release);
    return NULL;
}

/* Cont36: set the hard session cap before start (watchdog deadline +
 * callback frame budget derive from it). Probe never calls this (5 s). */
int lift_auhal_backend_set_session_cap(LiftAuhalBackend *be, uint32_t seconds) {
    if (!be || seconds > 300) return -1;  // cont81: 0 = uncapped production (diagnostic callers pass 1..300)
    if (atomic_load_explicit(&be->started, memory_order_acquire)) return -1;
    be->session_cap_s = seconds;
    be->max_session_frames = seconds ? (uint64_t)seconds * 48000ull : 0;
    return 0;
}

/* Cont36 fake-ok drain thread (compile-gated builds only): feeds the REAL
 * render callback 1024-frame synthetic slices at ~48 kHz pacing until
 * stopping/hard-mute/stop-request. No device exists; the render callback
 * still executes its full layout/cap/fault logic against be->scratch. */
#ifdef LIFT_AUHAL_TEST_FAKE_STALL
static void *be_fake_drain_main(void *arg) {
    LiftAuhalBackend *be = (LiftAuhalBackend *)arg;
    float *buf = be->scratch;
    const char *dle = getenv("LIFT_AUHAL_FAKE_DEVICE_LOSS");  // cont37 negative control
    int device_loss = dle && !strcmp(dle, "1");
    int loss_iters = 0;
    const char *ewe = getenv("LIFT_AUHAL_FAKE_EARLY_WATCHDOG");  // cont39: simulated premature watchdog fire (~1s)
    int early_wd = ewe && !strcmp(ewe, "1");
    int early_iters = 0;
    { const char *cse = getenv("LIFT_AUHAL_FAKE_CONSUMER_STALL_MS");  // cont45: consumer stall (full-ring backpressure control)
      if (cse && *cse) { long ms = strtol(cse, NULL, 10);
          for (long t = 0; t < ms && !atomic_load_explicit(&be->stopping, memory_order_acquire); t += 100) {
              struct timespec ts = {0, 100 * 1000 * 1000}; nanosleep(&ts, NULL);
          }
          fprintf(stderr, "[lift-auhal] FAKE CONSUMER STALL ended (test hook)\n"); } }
    while (!atomic_load_explicit(&be->stopping, memory_order_acquire) &&
           !atomic_load_explicit(&be->watchdog_stop_req, memory_order_acquire) &&
           !atomic_load_explicit(&be->hard_mute, memory_order_acquire)) {
        AudioBuffer ab; memset(&ab, 0, sizeof ab);
        ab.mNumberChannels = 2; ab.mDataByteSize = LIFT_AUHAL_FRAMES_PER_BLOCK * 8u; ab.mData = buf;
        AudioBufferList abl; memset(&abl, 0, sizeof abl);
        abl.mNumberBuffers = 1; abl.mBuffers[0] = ab;
        AudioUnitRenderActionFlags fl = 0;
        auhal_render(be, &fl, NULL, 0, LIFT_AUHAL_FRAMES_PER_BLOCK, &abl);
        if (device_loss && ++loss_iters > 100) {  // ~2.1 s in: simulated device loss latches stage fault
            lift_auhal_stage_set_fault(be->stage);
            fprintf(stderr, "[lift-auhal] FAKE DEVICE LOSS engaged (test hook)\n");
            break;
        }
        if (early_wd && ++early_iters == 48) {  // ~1 s in, long before cap deadline: premature watchdog fire
            be_mark_watchdog_fired(be);
            atomic_store_explicit(&be->hard_mute, 1, memory_order_release);
            fprintf(stderr, "[lift-auhal] FAKE EARLY WATCHDOG fired (test hook, deadline_ns=%llu)\n",
                    (unsigned long long)be->deadline_ns);
        }
        /* Cont46: absolute-time 48 kHz pacing (1024 frames per 21.333ms),
         * deadline-accumulated so sleep overshoot does not compound —
         * the cont45 33k slope was relative-sleep drift, now fixed. */
        {
            static struct timespec next_dl;
            if (!next_dl.tv_sec) clock_gettime(CLOCK_MONOTONIC, &next_dl);
            next_dl.tv_nsec += 21333333;  // 1024 frames @48kHz = 21.333ms (0.333ms accumulated drift accepted in fake pace)
            while (next_dl.tv_nsec >= 1000000000) { next_dl.tv_sec++; next_dl.tv_nsec -= 1000000000; }
            struct timespec now;
            clock_gettime(CLOCK_MONOTONIC, &now);
            long long rem_ns = (long long)(next_dl.tv_sec - now.tv_sec) * 1000000000ll + (next_dl.tv_nsec - now.tv_nsec);
            if (rem_ns > 0) { struct timespec rel = { (time_t)(rem_ns / 1000000000ll), (long)(rem_ns % 1000000000ll) }; nanosleep(&rel, NULL); }
        }
    }
    return NULL;
}
#endif

int lift_auhal_backend_start(LiftAuhalBackend *be) {
    if (!be) return -1;
    pthread_mutex_lock(&be->unit_mu);
    int have_unit = be->unit != NULL;
    pthread_mutex_unlock(&be->unit_mu);
    if ((!have_unit && !be->fake) || !be->initialized ||
        atomic_load_explicit(&be->started, memory_order_relaxed)) return -1;
    /* REV4/5: sample the deadline and ARM THE WATCHDOG *BEFORE* Start, and
     * run Start itself on a control thread. The coordinator waits only
     * until the deadline (bounded): on expiry it records the honest
     * start_stalled state and returns -1 without joining the blocked
     * thread; the watchdog hard-mutes at expiry and the start thread
     * self-stops if Start ever returns. */
    be->deadline_ns = be->session_cap_s ? be_now_ns() + (uint64_t)be->session_cap_s * 1000000000ull : 0;  // cont81: 0 = uncapped (watchdog guards check deadline_ns!=0)
    be->start_deadline_ns = be_now_ns() + 10ull * 1000000000ull;  // cont82: independent bounded Start (10s) in ALL modes; no session cap reintroduced
    atomic_store_explicit(&be->watchdog_stop_req, 0, memory_order_release);
    atomic_store_explicit(&be->watchdog_done, 0, memory_order_release);
    atomic_store_explicit(&be->stop_claimed, 0, memory_order_release);
    atomic_store_explicit(&be->watchdog_fired, 0, memory_order_release);
    atomic_store_explicit(&be->stop_result, 0, memory_order_release);
    atomic_store_explicit(&be->stop_complete, 0, memory_order_release);
    atomic_store_explicit(&be->stop_attempted, 0, memory_order_release);
    atomic_store_explicit(&be->start_done, 0, memory_order_release);
    atomic_store_explicit(&be->hard_mute, 0, memory_order_release);
    atomic_store_explicit(&be->unit_running, 0, memory_order_release);
    atomic_store_explicit(&be->start_stalled, 0, memory_order_release);
    be->start_status = -1;
    int crc = pthread_create(&be->watchdog_thread, NULL, be_watchdog_main, be);
    if (crc) {
        fprintf(stderr, "[lift-auhal] watchdog pthread_create FAILED rc=%d BEFORE Start: refusing to start unit fail-closed\n", crc);
        return -1;
    }
    be->watchdog_created = 1;
    be->watchdog_joined = 0;
    int fake_start_create_fail = 0;
#ifdef LIFT_AUHAL_TEST_FAKE_STALL
    { const char *ffe = getenv("LIFT_AUHAL_FAKE_FAIL_START_CREATE");
      if (ffe && !strcmp(ffe, "1")) fake_start_create_fail = 1; }
#endif
    crc = fake_start_create_fail ? -1 : pthread_create(&be->start_thread, NULL, be_start_main, be);
    if (crc) {
        fprintf(stderr, "[lift-auhal] start-thread pthread_create FAILED rc=%d BEFORE Start: refusing to start unit fail-closed\n", crc);
        /* No Start thread exists, so no Start is in flight: publish
         * start_done OURSELVES before requesting watchdog stop, so the
         * watchdog's stop_req claim path can proceed and exit — joining
         * it without this publish would wait forever (REV-next fix). */
        atomic_store_explicit(&be->start_done, 1, memory_order_release);
        atomic_store_explicit(&be->watchdog_stop_req, 1, memory_order_release);
        /* Bounded join (REV-next fix): poll watchdog_done with a 2 s
         * monotonic deadline instead of an unbounded pthread_join — if
         * cleanup itself blocks, return unconfirmed promptly and retain
         * state (watchdog_joined stays 0; a later backend_stop joins). */
        {
            uint64_t dl = be_now_ns() + 2ull * 1000000000ull;
            while (!atomic_load_explicit(&be->watchdog_done, memory_order_acquire) &&
                   be_now_ns() < dl) {
                struct timespec ts = {0, 1 * 1000 * 1000};
                nanosleep(&ts, NULL);
            }
            if (atomic_load_explicit(&be->watchdog_done, memory_order_acquire)) {
                int jrc = pthread_join(be->watchdog_thread, NULL);
                be->watchdog_joined = 1;
                if (jrc) fprintf(stderr, "[lift-auhal] watchdog join after start-thread failure FAILED rc=%d\n", jrc);
            } else {
                fprintf(stderr, "[lift-auhal] watchdog join UNCONFIRMED after 2s bound on create-fail path (cleanup may be blocked; state retained)\n");
            }
        }
        return -1;
    }
    be->start_thread_created = 1;
    be->start_thread_joined = 0;
    /* Bounded wait for Start (cont82: independent 10s start deadline in
     * ALL modes — uncapped production must not hang forever inside a
     * stalled AudioOutputUnitStart; session cap remains separate). */
    while (!atomic_load_explicit(&be->start_done, memory_order_acquire)) {
        if (be_now_ns() >= be->start_deadline_ns) {
            atomic_store_explicit(&be->hard_mute, 1, memory_order_release);
            be_mark_watchdog_fired(be);
            atomic_store_explicit(&be->start_stalled, 1, memory_order_release);
            fprintf(stderr, "[lift-auhal] START STALLED past 10s start deadline (start_deadline_ns=%llu session_deadline_ns=%llu): output hard-muted, stop UNCONFIRMED, start thread intentionally NOT joined (bounded abort; state retained)\n",
                    (unsigned long long)be->start_deadline_ns, (unsigned long long)be->deadline_ns);
            return -1;
        }
        struct timespec ts = {0, 1 * 1000 * 1000};
        nanosleep(&ts, NULL);
    }
    int jrc = pthread_join(be->start_thread, NULL);
    be->start_thread_joined = 1;
    if (jrc) {
        fprintf(stderr, "[lift-auhal] start-thread pthread_join FAILED rc=%d (fail-closed)\n", jrc);
        return -1;
    }
    if (be->start_status != noErr) {
        fprintf(stderr, "[lift-auhal] AudioOutputUnitStart FAILED %#x (arbitrated stop/dispose follows)\n", (unsigned)be->start_status);
        (void)lift_auhal_backend_stop(be);
        return -1;
    }
    if (atomic_load_explicit(&be->watchdog_fired, memory_order_acquire) ||
        atomic_load_explicit(&be->hard_mute, memory_order_acquire)) {
        fprintf(stderr, "[lift-auhal] deadline expired during Start: activation refused, arbitrated stop follows (output was never enabled)\n");
        (void)lift_auhal_backend_stop(be);
        return -1;
    }
    fprintf(stderr, "[lift-auhal] START ok (watchdog+start threads pre-armed, deadline sampled pre-Start; sole consumer = render callback; sole producer = guest worker)\n");
    return 0;
}

/* Public stop (coordinator thread): request watchdog exit, claim-or-join
 * arbitration so exactly one thread runs be_do_stop, join the watchdog,
 * then read the published result ONLY after stop_complete. REV4 blocker 2:
 * join failure is a failure (state retained); be->unit is only read under
 * unit_mu (never raced against watchdog disposal); stop_result is never
 * read while the claim winner may still be stopping (join + complete
 * gate first). Idempotent; safe before start (dispose path). */
/* Cont85: detached stop-helper for the never-started backend (no
 * watchdog/control thread exists to claim cleanup). Coordinator claims
 * the single stop slot, helper runs be_do_stop off-coordinator and
 * publishes stop_result/stop_complete; coordinator polls bounded. */
static void *be_stop_helper_main(void *arg) {
    LiftAuhalBackend *be = (LiftAuhalBackend *)arg;
    int rc = be_do_stop(be);
    atomic_store_explicit(&be->stop_result, rc, memory_order_release);
    atomic_store_explicit(&be->stop_complete, 1, memory_order_release);
    return NULL;
}

/* Cont82: bounded thread join — poll the thread's done flag for up to
 * 5s before joining; on timeout the join is UNCONFIRMED (state
 * retained, caller fails honestly) instead of blocking forever. */
static int be_join_bounded(pthread_t th, _Atomic int *done, const char *what) {
    uint64_t dl = be_now_ns() + 5ull * 1000000000ull;
    while (!atomic_load_explicit(done, memory_order_acquire) && be_now_ns() < dl) {
        struct timespec ts = {0, 2 * 1000 * 1000};
        nanosleep(&ts, NULL);
    }
    if (!atomic_load_explicit(done, memory_order_acquire)) {
        fprintf(stderr, "[lift-auhal] %s join UNCONFIRMED after 5s bound (state retained)\n", what);
        return -1;
    }
    return pthread_join(th, NULL);
}

int lift_auhal_backend_stop(LiftAuhalBackend *be) {
    if (!be) return 0;
    /* REV5 stalled-Start guard: while the start thread is still inside
     * AudioOutputUnitStart (start_done==0) NO thread may stop/dispose the
     * unit. Do not claim, do not set watchdog_stop_req (watchdog must stay
     * armed to catch the late return and self-stop it). Honest result:
     * -1 stop_unconfirmed; caller records start_stalled and skips detach;
     * process exit is bounded. If Start later returns, the start thread /
     * watchdog claim and stop it under arbitration (hard-muted meanwhile). */
    if (be->start_thread_created &&
        !atomic_load_explicit(&be->start_done, memory_order_acquire)) {
        atomic_store_explicit(&be->start_stalled, 1, memory_order_release);
        fprintf(stderr, "[lift-auhal] stop UNCONFIRMED: Start still in flight (start_stalled; unit+state retained, watchdog stays armed)\n");
        return -1;
    }
    atomic_store_explicit(&be->watchdog_stop_req, 1, memory_order_release);
    pthread_mutex_lock(&be->unit_mu);
    int have_unit = be->unit != NULL;
    pthread_mutex_unlock(&be->unit_mu);
    if (!have_unit && !be->watchdog_created) return 0;
    if (atomic_load_explicit(&be->stop_complete, memory_order_acquire)) {
        /* A previous claim already finished the stop sequence. */
        if (be->start_thread_created && !be->start_thread_joined) {
            int jrc2 = be_join_bounded(be->start_thread, &be->start_done, "start-thread");  // cont82 bounded
            if (jrc2) { fprintf(stderr, "[lift-auhal] start-thread bounded join FAILED rc=%d (retained)\n", jrc2); return -1; }
            be->start_thread_joined = 1;
        }
        if (be->watchdog_created && !be->watchdog_joined) {
            int jrc = be_join_bounded(be->watchdog_thread, &be->watchdog_done, "watchdog");  // cont82 bounded
            if (jrc) { fprintf(stderr, "[lift-auhal] watchdog bounded join FAILED rc=%d (retained)\n", jrc); return -1; }
            be->watchdog_joined = 1;
        }
        return atomic_load_explicit(&be->stop_result, memory_order_acquire) ? -1 : 0;
    }
    /* Cont84 bounded stop EXECUTION: the coordinator never runs
     * be_do_stop inline (AudioOutputUnitStop/Uninit/Dispose can block).
     * The watchdog thread claims and runs it (stop_req path above,
     * gated on start_done); the coordinator polls stop_complete with a
     * bounded 10s deadline (start_deadline pattern). Timeout =>
     * UNCONFIRMED retained, honest -1, state kept for later joins. */
    if (!be->watchdog_created) {
        /* Cont85: backend opened but never started — no control thread
         * exists. be_do_stop can still block in Uninit/Dispose, so it
         * must NOT run inline here either: coordinator claims the stop
         * slot, a detached helper thread executes be_do_stop off the
         * coordinator, coordinator polls stop_complete <=10s. Timeout
         * => UNCONFIRMED retained (helper detached; process-exit paths
         * bound the lifetime via _exit in abort/finish callers). */
        int expected = 0;
        if (!atomic_compare_exchange_strong_explicit(&be->stop_claimed, &expected, 1,
                                                     memory_order_acq_rel, memory_order_relaxed)) {
            if (!atomic_load_explicit(&be->stop_complete, memory_order_acquire)) return -1;
            return atomic_load_explicit(&be->stop_result, memory_order_acquire) ? -1 : 0;
        }
        pthread_t helper;
        pthread_attr_t attr;
        int arc = pthread_attr_init(&attr);
        if (arc) {
            fprintf(stderr, "[lift-auhal] stop-helper pthread_attr_init FAILED rc=%d (never-started cleanup UNCONFIRMED; state retained)\n", arc);
            return -1;
        }
        arc = pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
        if (arc) {
            pthread_attr_destroy(&attr);
            fprintf(stderr, "[lift-auhal] stop-helper detach setup FAILED rc=%d (never-started cleanup UNCONFIRMED; state retained)\n", arc);
            return -1;
        }
        int crc = pthread_create(&helper, &attr, be_stop_helper_main, be);
        pthread_attr_destroy(&attr);
        if (crc) {
            fprintf(stderr, "[lift-auhal] stop-helper pthread_create FAILED rc=%d (never-started cleanup UNCONFIRMED; state retained)\n", crc);
            return -1;
        }
        uint64_t stop_dl = be_now_ns() + 10ull * 1000000000ull;
        while (!atomic_load_explicit(&be->stop_complete, memory_order_acquire) && be_now_ns() < stop_dl) {
            struct timespec ts = {0, 2 * 1000 * 1000};
            nanosleep(&ts, NULL);
        }
        if (!atomic_load_explicit(&be->stop_complete, memory_order_acquire)) {
            fprintf(stderr, "[lift-auhal] never-started stop UNCONFIRMED after 10s bound (helper still running; state retained)\n");
            return -1;
        }
        return atomic_load_explicit(&be->stop_result, memory_order_acquire) ? -1 : 0;
    }
    {
        uint64_t stop_dl = be_now_ns() + 10ull * 1000000000ull;
        while (!atomic_load_explicit(&be->stop_complete, memory_order_acquire) && be_now_ns() < stop_dl) {
            struct timespec ts = {0, 2 * 1000 * 1000};
            nanosleep(&ts, NULL);
        }
    }
    if (!atomic_load_explicit(&be->stop_complete, memory_order_acquire)) {
        fprintf(stderr, "[lift-auhal] stop UNCONFIRMED after 10s bound (watchdog stop still running or blocked; state retained, joins deferred)\n");
        return -1;
    }
    if (be->watchdog_created && !be->watchdog_joined) {
        int jrc = be_join_bounded(be->watchdog_thread, &be->watchdog_done, "watchdog");  // cont82 bounded
        if (jrc) {
            fprintf(stderr, "[lift-auhal] watchdog bounded join FAILED rc=%d (stop NOT acknowledged; state retained)\n", jrc);
            return -1;
        }
        be->watchdog_joined = 1;
    }
    if (be->start_thread_created && !be->start_thread_joined) {
        int jrc = be_join_bounded(be->start_thread, &be->start_done, "start-thread");  // cont82 bounded (start_done now publishes after late-Start cleanup)
        if (jrc) {
            fprintf(stderr, "[lift-auhal] start-thread bounded join FAILED rc=%d (stop NOT acknowledged; state retained)\n", jrc);
            return -1;
        }
        be->start_thread_joined = 1;
    }
    return atomic_load_explicit(&be->stop_result, memory_order_acquire) ? -1 : 0;
}

static uint64_t be_now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}

static int be_do_stop(LiftAuhalBackend *be); /* fwd: used by watchdog */

/* Cont39: record firing time FIRST-WINS (classification uses the first
 * expiry pass timestamp vs the pre-Start deadline, never finish time). */
static void be_mark_watchdog_fired(LiftAuhalBackend *be) {
    uint64_t now = be_now_ns();
    uint64_t exp = 0;
    atomic_compare_exchange_strong_explicit(&be->fired_at_ns, &exp, now,
                                            memory_order_acq_rel, memory_order_relaxed);
    atomic_store_explicit(&be->watchdog_fired, 1, memory_order_release);
}

/* Watchdog: independent host thread (REV3 blocker 1). Polls the monotonic
 * deadline every 2 ms; on expiry claims the single stop slot and runs the
 * full stop sequence even if the coordinator thread is stalled inside a
 * guest call. Exits when stop is requested by anyone. */
static void *be_watchdog_main(void *arg) {
    LiftAuhalBackend *be = (LiftAuhalBackend *)arg;
    for (;;) {
        if (atomic_load_explicit(&be->watchdog_stop_req, memory_order_acquire)) {
            /* Stop requested (coordinator or trap hook): claim and run the
             * stop sequence HERE so a trapping thread never has to join or
             * block. Gated on start_done exactly like the expiry path.
             * REV9-tranche: while Start is still in flight the watchdog
             * must NOT exit without a stop attempt — it stays armed
             * (hard_mute already set by the requester) and claims as soon
             * as start_done publishes; the start thread's late-return
             * path self-stops under the same claim. */
            if (atomic_load_explicit(&be->start_done, memory_order_acquire)) {
                int expected = 0;
                if (atomic_compare_exchange_strong_explicit(&be->stop_claimed, &expected, 1,
                                                            memory_order_acq_rel, memory_order_relaxed)) {
                    int rc = be_do_stop(be);
                    atomic_store_explicit(&be->stop_result, rc, memory_order_release);
                    atomic_store_explicit(&be->stop_complete, 1, memory_order_release);
                }
                break;
            }
            struct timespec tsr = {0, 2 * 1000 * 1000};
            nanosleep(&tsr, NULL);
            continue;
        }
        uint64_t wd_now = be_now_ns();
        int wd_expired = (be->deadline_ns && wd_now >= be->deadline_ns) ||
                         (!atomic_load_explicit(&be->start_done, memory_order_acquire) &&
                          be->start_deadline_ns && wd_now >= be->start_deadline_ns);  // cont82: session expiry OR stalled-Start expiry; uncapped session never expires
        if (wd_expired) {
            /* REV5: hard-mute FIRST, every expiry pass, before any claim
             * gating — from expiry onward the callback hard-zeroes and
             * never consumes/publishes, even if Start returns late. */
            atomic_store_explicit(&be->hard_mute, 1, memory_order_release);
            be_mark_watchdog_fired(be);
            if (!atomic_load_explicit(&be->start_done, memory_order_acquire)) {
                /* Start still in flight on the coordinator thread: latch
                 * fired and keep polling; claim only once Start returned,
                 * so we never dispose concurrently with a live Start. */
                struct timespec ts0 = {0, 2 * 1000 * 1000};
                nanosleep(&ts0, NULL);
                continue;
            }
            int expected = 0;
            if (atomic_compare_exchange_strong_explicit(&be->stop_claimed, &expected, 1,
                                                        memory_order_acq_rel, memory_order_relaxed)) {
                fprintf(stderr, "[lift-auhal] WATCHDOG deadline reached: stopping device independently (coordinator may be stalled)\n");
                int rc = be_do_stop(be);
                atomic_store_explicit(&be->stop_result, rc, memory_order_release);
                atomic_store_explicit(&be->stop_complete, 1, memory_order_release);
            }
            break;
        }
        struct timespec ts = {0, 2 * 1000 * 1000};
        nanosleep(&ts, NULL);
    }
    atomic_store_explicit(&be->watchdog_done, 1, memory_order_release);
    return NULL;
}

/* The one stop sequence (claim winner only): latch fault+stopping so the
 * callback zero-fills, AudioOutputUnitStop, quiescence proof, then
 * Uninitialize + Dispose with propagated statuses. be->started is
 * cleared ONLY after verified quiescence. */
static int be_do_stop(LiftAuhalBackend *be) {
    if (!be) return 0;
#ifdef LIFT_AUHAL_TEST_FAKE_STALL
    { const char *bce = getenv("LIFT_AUHAL_FAKE_BLOCK_CLEANUP");  // cont84: value = block seconds ("1" = legacy 5s)
      if (bce && *bce) { long bs = strtol(bce, NULL, 10); if (bs <= 0) bs = 5; if (bs > 120) bs = 120;
                         struct timespec ts = {bs, 0}; nanosleep(&ts, NULL); } }
    { const char *fse = getenv("LIFT_AUHAL_FAKE_FAIL_STOP");  // cont37 negative control: stop always fails (retained)
      if (fse && !strcmp(fse, "1")) { fprintf(stderr, "[lift-auhal] FAKE FAIL-STOP engaged (test hook)\n"); return -1; } }
#endif
    pthread_mutex_lock(&be->unit_mu);
    AudioUnit unit = be->unit;
    pthread_mutex_unlock(&be->unit_mu);
#ifdef LIFT_AUHAL_TEST_FAKE_STALL
    if (be->fake == 2) {  // cont36 fake-ok: no unit; stop the drain thread and clear state
        atomic_store_explicit(&be->stop_attempted, 1, memory_order_release);
        atomic_store_explicit(&be->stopping, 1, memory_order_release);
        atomic_store_explicit(&be->active, 0, memory_order_release);
        if (be->fake_thread_created && !be->fake_thread_joined) {
            int jrc = pthread_join(be->fake_thread, NULL);
            be->fake_thread_joined = 1;
            if (jrc) { fprintf(stderr, "[lift-auhal] fake drain join FAILED rc=%d\n", jrc); return -1; }
        }
        atomic_store_explicit(&be->started, 0, memory_order_release);
        atomic_store_explicit(&be->unit_running, 0, memory_order_release);
        fprintf(stderr, "[lift-auhal] fake-ok stop complete (drain thread joined, no device)\n");
        return 0;
    }
#endif
    if (!unit) return 0;
    atomic_store_explicit(&be->stop_attempted, 1, memory_order_release);
    /* REV4 blocker 3: an intentional stop is NOT a stage fault. The
     * callback zero-fills via stopping/active below; the stage fault
     * latch is reserved for actual errors (invalid PCM, overflow,
     * mixer/guard/clock failures) so cleanup polls don't misfire. */
    /* Quiescence (Terra-S3 blocker 2): latch stopping (callback zero-fills),
     * AudioOutputUnitStop with propagated status, then prove NO callback is
     * in flight: entered==exited AND cb_calls stable across a coordinator
     * wait (outside any lock; the callback needs none). Only then
     * Uninitialize + Dispose, each with propagated status. On ANY failure
     * the unit and be->started are RETAINED (a later stop call re-runs the
     * whole check), and -1 is returned so the caller fails closed and
     * skips reverse detach. */
    atomic_store_explicit(&be->stopping, 1, memory_order_release);
    atomic_store_explicit(&be->active, 0, memory_order_release);
    OSStatus st = noErr;
    if (atomic_load_explicit(&be->started, memory_order_acquire) ||
        atomic_load_explicit(&be->unit_running, memory_order_acquire)) {
        st = AudioOutputUnitStop(unit);
        fprintf(stderr, "[lift-auhal] AudioOutputUnitStop st=%#x\n", (unsigned)st);
        if (st != noErr) {
            fprintf(stderr, "[lift-auhal] stop FAILED at AudioOutputUnitStop (started retained, unit retained)\n");
            return -1;
        }
        uint64_t c1 = atomic_load_explicit(&be->cb_calls, memory_order_relaxed);
        struct timespec ts = {0, 50 * 1000 * 1000};
        nanosleep(&ts, NULL);
        uint64_t c2 = atomic_load_explicit(&be->cb_calls, memory_order_relaxed);
        uint64_t en = atomic_load_explicit(&be->cb_entered, memory_order_relaxed);
        uint64_t ex = atomic_load_explicit(&be->cb_exited, memory_order_relaxed);
        int quiesced = c1 == c2 && en == ex;
        fprintf(stderr, "[lift-auhal] quiescence cb_calls %llu -> %llu entered=%llu exited=%llu (%s)\n",
                (unsigned long long)c1, (unsigned long long)c2,
                (unsigned long long)en, (unsigned long long)ex,
                quiesced ? "QUIESCED" : "NOT QUIESCED (started+unit retained; caller must not detach)");
        if (!quiesced) return -1; /* be->started deliberately NOT cleared */
        atomic_store_explicit(&be->started, 0, memory_order_release);
        atomic_store_explicit(&be->unit_running, 0, memory_order_release);
    }
    if (be->initialized) {
        OSStatus ust = AudioUnitUninitialize(unit);
        fprintf(stderr, "[lift-auhal] AudioUnitUninitialize st=%#x\n", (unsigned)ust);
        if (ust != noErr) {
            fprintf(stderr, "[lift-auhal] stop FAILED at Uninitialize (initialized retained, unit retained)\n");
            return -1;
        }
        be->initialized = 0;
    }
    OSStatus dst = AudioComponentInstanceDispose(unit);
    fprintf(stderr, "[lift-auhal] AudioComponentInstanceDispose st=%#x (backend closed)\n", (unsigned)dst);
    if (dst != noErr) {
        fprintf(stderr, "[lift-auhal] stop FAILED at Dispose (unit pointer retained)\n");
        return -1;
    }
    pthread_mutex_lock(&be->unit_mu);
    be->unit = NULL;
    pthread_mutex_unlock(&be->unit_mu);
    /* be + scratch are intentionally NOT freed: the worker may still hold the
     * pointer (is_active polls the retained atomics). One backend per
     * witness process; storage is reclaimed at process exit. This removes
     * any callback/worker use-after-free window (M4B-DESIGN.md). */
    return 0;
}

void lift_auhal_backend_hard_mute(LiftAuhalBackend *be) {
    if (be) atomic_store_explicit(&be->hard_mute, 1, memory_order_release);
}

void lift_auhal_backend_request_stop(LiftAuhalBackend *be) {
    if (!be) return;
    atomic_store_explicit(&be->hard_mute, 1, memory_order_release);
    atomic_store_explicit(&be->watchdog_stop_req, 1, memory_order_release);
}

int lift_auhal_backend_is_active(LiftAuhalBackend *be) {
    return be && atomic_load_explicit(&be->active, memory_order_acquire) != 0;
}

void lift_auhal_backend_stats(LiftAuhalBackend *be, LiftAuhalBackendStats *out) {
    memset(out, 0, sizeof *out);
    if (!be) return;
    out->cb_calls = atomic_load_explicit(&be->cb_calls, memory_order_relaxed);
    out->cb_reentries = atomic_load_explicit(&be->cb_reentries, memory_order_relaxed);
    out->cb_entered = atomic_load_explicit(&be->cb_entered, memory_order_relaxed);
    out->cb_exited = atomic_load_explicit(&be->cb_exited, memory_order_relaxed);
    out->cb_frames = atomic_load_explicit(&be->cb_frames, memory_order_relaxed);
    out->cb_zero_filled_frames = atomic_load_explicit(&be->cb_zero_frames, memory_order_relaxed);
    out->cb_fault_frames = atomic_load_explicit(&be->cb_fault_frames, memory_order_relaxed);
    out->watchdog_fired = atomic_load_explicit(&be->watchdog_fired, memory_order_relaxed) != 0;
    out->hard_mute = atomic_load_explicit(&be->hard_mute, memory_order_relaxed) != 0;
    out->start_stalled = atomic_load_explicit(&be->start_stalled, memory_order_relaxed) != 0;
    /* REV7/8 consistent snapshot, REV9-tranche lock-free: acquire-load
     * stop_complete FIRST, then stop_result. The winner stores result
     * (release) before publishing complete (release) without holding
     * unit_mu — the load ORDER (not the mutex) synchronizes the pair:
     * observing complete==1 happens-after the result store, so the
     * result load sees the winner's final value (never the initial 0
     * after a failed stop). If completion reads false, confirmation is
     * false regardless of the raw result field. No mutex is taken here
     * so this snapshot is safe from trap context (the trap hook polls
     * it while another thread may hold unit_mu). */
    out->stop_complete = atomic_load_explicit(&be->stop_complete, memory_order_acquire) != 0;
    out->stop_attempted = atomic_load_explicit(&be->stop_attempted, memory_order_acquire) != 0;
    out->stop_result = atomic_load_explicit(&be->stop_result, memory_order_acquire);
    out->stop_confirmed = out->stop_complete && out->stop_result == 0;
    out->active = atomic_load_explicit(&be->active, memory_order_relaxed) != 0;
    out->stopping = atomic_load_explicit(&be->stopping, memory_order_relaxed) != 0;
    out->fake = (uint32_t)be->fake;              // cont36 honest verdict field
    out->session_cap_s = be->session_cap_s;      // cont36 configured cap
    out->fired_at_ns = atomic_load_explicit(&be->fired_at_ns, memory_order_relaxed);  // cont39
    out->deadline_ns = be->deadline_ns;                                            // cont39 pre-Start sampled
    if (be->stage) {
        out->drained = atomic_load_explicit(&be->stage->drained_frames, memory_order_relaxed);  /* REQUESTED incl zero-fill */
        out->ring_consumed = atomic_load_explicit(&be->stage->consumed_frames, memory_order_relaxed);  // cont37 TRUE consumed
        out->pcm_drain_checksum = atomic_load_explicit(&be->stage->drain_checksum, memory_order_relaxed);  // cont55
        out->pcm_drain_frames = atomic_load_explicit(&be->stage->drain_checksum_frames, memory_order_relaxed);  // cont55/56 hashed frames
        out->pcm_drain_max_ns = atomic_load_explicit(&be->stage->drain_max_ns, memory_order_relaxed);  // cont56
        out->pcm_drain_max_dropped = atomic_load_explicit(&be->stage->drain_max_dropped, memory_order_relaxed);  // cont57
        out->underrun = atomic_load_explicit(&be->stage->underrun_frames, memory_order_relaxed);
        out->overflow = atomic_load_explicit(&be->stage->overflow_attempts, memory_order_relaxed);
        out->fault = lift_auhal_stage_faulted(be->stage);  // cont50
    }
}
