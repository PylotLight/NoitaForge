/* Lift spike M4a: null-sink FMOD output plugin (diagnostic only).
 * MIX_DIRECT descriptor in guest memory; host-thunk callbacks;
 * one guest worker thread (own CPU/TEB via rt_thread_setup) is the
 * sole mixer reader, driven by coordinator tickets from the probe
 * thread. Produced frames are measured independently: touched
 * bytes vs sentinel prefill + DSP-clock deltas (readfrommixer
 * returns only FMOD_RESULT, never a frame count). No AUHAL, no
 * device, no audible output. See liftspike S1-REPORT continuation 9. */
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <fcntl.h>
#include <errno.h>
#include <limits.h>

#include "heap.h"
#include "hle.h"
#include "host.h"
#include <unistd.h>
#include "crash.h"
#include "kernel32.h"  // fls_thread_exit
#include "lift_auhal.h"
#include "lift_null.h"
#include "proc.h"
#include "rt.h"

enum { L_OK = 0, L_FAIL = 31, L_SPEAKERMODE_STEREO = 3, L_FORMAT_PCMFLOAT = 5 };
enum { NP_GUARD = 64, NP_SCRATCH_BYTES = 65536 };

typedef struct {
    pthread_mutex_t mu;
    pthread_cond_t cv;
    int stop, ticket_pending, worker_started, worker_joined;
    int continuous;        // cont33 game path: pace-locked pulls driven by plugin update callbacks
    int freerun;           // cont45: free-running producer (game path; ring-gated when stage live, env-gated in null mode)
    uint32_t freerun_us;   // cont45: null-mode sleep quantum per read (0 = unbounded measurement)
    uint64_t game_updates; // Studio_Update count seen by the plugin update callback
    uint64_t deadline_ns;
    uint64_t reads_done, frames_requested, touched_frames;
    uint64_t read_entries, read_exits, update_entries, update_exits;
    uint64_t active_reads, active_updates, overlaps, upd_overlaps, owner_conflicts, observed_owner;
    uint32_t peak_bits, guard_bad, worker_err, worker_rc_first, worker_rc_bad;
    uint32_t last_touched_max; uint64_t bytes_written;
    uint32_t auhal_invalid; float auhal_peak_post;
    uint64_t auhal_clock_delta; /* honest label: sum of DSP-clock deltas (clock-derived, NOT independent production) */
    uint64_t auhal_ring_published; /* ring-publication count: validated blocks whose push succeeded (NOT independent FMOD-produced proof) */
    uint64_t occ_min, occ_max;  // cont45 occupancy extremes (stage samples at publish)
    int occ_seen;               // cont46: occ_min valid only once sampled (sentinel ambiguity fix)
    uint64_t pcm_pub_checksum, pcm_pub_frames;  // cont55 worker checksum tap (worker-written under NP.mu at read completion)
    int pcm_tap_fd;            // cont61/63 env-gated WAV tap raw fd (worker-owned writer; -1 = off, default)
    uint64_t pcm_tap_frames_a; // cont63 atomic frames written (teardown snapshots via __atomic loads only)
    uint64_t pcm_tap_dropped_a;// cont63 atomic frames dropped after tap failure (bounded: drop rest + count)
    int pcm_tap_err_a;         // cont63 atomic latched tap failure (open/write/header/close/retained)
    uint32_t auhal_hi_wm;      // cont61 high-watermark occupancy target (0 = default 8192 via accessor)
    uint64_t pcm_pub_hash_frames;  // cont56 frames actually hashed (range limit)
    int64_t pcm_hash_limit;        // cont56 -1 unlimited, 0 off, >0 first-N (env NOITAFORGE_LIFT_PCM_HASH_FRAMES)
    uint64_t dsp_clock_frames, dsp_clock_mono_ns;  // cont55 latest worker DSP-clock sample (__atomic access) for sdl2 event stamps
    uint64_t dsp_clock_seq;        // cont56 seqlock around the pair above (odd = write in flight)
    uint32_t state_va, group_va, scratch_va, block_frames, request_len;
    uint32_t rate, channels, buflen, numbuf, format;
    pthread_t worker;
    uint64_t read_seq;        // == reads_done snapshot target for coordinator waits
} NullProbe;
static NullProbe NP;
static int np_inited;

/* M4b AUHAL staging state (continuation 10): ring only, no backend/device.
 * Initialized once at worker start from negotiated format + attestations;
 * with the build's LIFT_AUHAL_STAGING=0 it always refuses and stays inert. */
static LiftAuhalStage NP_AUHAL_STAGE;
static _Atomic int np_auhal_stage_ok;  // published release/acquire for trap+signal contexts
static int np_stage_ok(void) { return atomic_load_explicit(&np_auhal_stage_ok, memory_order_acquire) != 0; }
/* Cont47: stage gate predicate. CALLER MUST HOLD NP.mu (single-lock
 * evaluation — the cont46 pending-ticket branch re-locked NP.mu and
 * deadlocked deterministicly on fault/stopped/full). Returns 0 ok,
 * 1 fault/stopped, 2 missing-group/space. Missing group REJECTS. */
static int np_stage_gate_bad_locked(void) {
    if (lift_auhal_stage_faulted(&NP_AUHAL_STAGE) ||
        lift_auhal_stage_stopped(&NP_AUHAL_STAGE)) return 1;
    if (__atomic_load_n(&NP.group_va, __ATOMIC_ACQUIRE) == 0) return 2;
    uint32_t blk = NP_AUHAL_STAGE.block_frames ? NP_AUHAL_STAGE.block_frames : NP.block_frames;
    if (!blk || lift_auhal_stage_free_frames(&NP_AUHAL_STAGE) < blk) return 2;
    return 0;
}
static _Atomic int NP_AUHAL_BACKEND_OK;
static _Atomic int NP_AUHAL_INTENTIONAL_STOP;
static _Atomic(LiftAuhalBackend *) NP_AUHAL_BE; /* retained storage; set by probe, never freed */
static _Atomic int NP_WORKER_EXITED;  // cont45: bounded-join poll target (stop protocol)
static LiftAuhalBackend *np_auhal_be(void) { return atomic_load_explicit(&NP_AUHAL_BE, memory_order_acquire); }
static float NP_GAIN_BUF[LIFT_AUHAL_FRAMES_PER_BLOCK * LIFT_AUHAL_CHANNELS]; /* worker-owned */
/* Cont55 capability marker: sh/launcher lifted activation probes the binary
 * for this exact string (dirs+exe alone are insufficient). Cont56 note:
 * this is a UI hint ONLY — the authoritative identity gate is main.c's
 * pinned guest-DLL MD5 verification. Referenced by the enable log line. */
const char nf_lifted_fmod_capable_marker[] = "NOITAFORGE_LIFTED_FMOD_CAPABLE_V1";
/* Cont76 gain env port (mirrors lift-tree demo): default -24000 milli-dB
 * (-24 dB) bit-identical via the same pow() computation; env override
 * NOITAFORGE_LIFT_AUHAL_GAIN_DB_MILLI (owner-present sessions).
 * Cont78 (Terra-S3 cont76 HOLD fold-in): STRICT validation — the env var,
 * when set (including empty), must be a full-consume strtol integer in
 * [-24000, 0] milli-dB. Malformed/empty/out-of-range fails CLOSED at the
 * prepare gate (lift_game_auhal_prepare prints the offending value and
 * aborts before guest entry / device open); never a silent atoi default
 * or zero. Unset keeps the -24000 default. */
/* Cont81 production mode: soft-selected lifted-fmod (default/saved via
 * AUDIO_SOFT=lifted-fmod from sh/launcher) with NO explicit diagnostic
 * OUTPUT env. Production AUHAL (default device, uncapped) engages in
 * lift_game_auhal_prepare; gain default differs per mode (below). */
static int lift_production_mode(void) {
    const char *s = getenv("NOITAFORGE_AUDIO_SOFT");
    const char *o = getenv("NOITAFORGE_LIFT_OUTPUT");
    /* Cont85: raw-binary default derivation (main.c soft candidate with no
     * env) counts as production too — nf_audio_lifted_soft is its marker. */
    return ((s && !strcmp(s, "lifted-fmod")) || nf_audio_lifted_soft) && !(o && *o);
}
static int lift_gain_db_milli(void) {
    static int cached = -24000; static int init = 0;
    if (!init) {
        init = 1;
        cached = lift_production_mode() ? -6000 : -24000;  // cont81: production default -6 dB (owner-confirmed); diagnostic/null -24 dB
        const char *e = getenv("NOITAFORGE_LIFT_AUHAL_GAIN_DB_MILLI");
        if (e) {  // set (even empty): strict parse
            char *end = NULL;
            errno = 0;
            long v = strtol(e, &end, 10);
            if (errno == ERANGE || end == e || !end || *end != '\0' || v < -24000 || v > 0)
                cached = INT_MIN;  // invalid sentinel; gate aborts before any use
            else
                cached = (int)v;
        }
    }
    return cached;
}
static int lift_gain_valid(void) { return lift_gain_db_milli() != INT_MIN; }
static const char *lift_gain_env_value(void) { return getenv("NOITAFORGE_LIFT_AUHAL_GAIN_DB_MILLI"); }
static float lift_gain_linear(void) { return (float)pow(10.0, lift_gain_db_milli() / 20000.0); }

static void np_fnv1a64(uint64_t *h, const void *data, uint32_t bytes) {  // cont55 FULL checksum (no sampling)
    const unsigned char *bp = (const unsigned char *)data;
    for (uint32_t i = 0; i < bytes; i++) { *h ^= bp[i]; *h *= 0x100000001b3ull; }
}
/* Cont61/63 env-gated producer WAV tap (off by default): float32 WAV
 * (48kHz stereo, fmt tag 3, mirroring fmod_native.c's dump format for
 * cross-mode comparability) of the post-gain frames, sizes patched per
 * block so a killed process still leaves a readable file. Cont63: raw
 * fd + bounded write loop (partial progress credited in whole frames,
 * rest dropped+counted, error latched); the WORKER owns all writes,
 * teardown reads counters only via __atomic snapshots. Residual stall
 * risk (honest): write(2) to a regular file can still block on a
 * wedged/full filesystem (e.g. NFS hang) — bounded to one block's
 * bytes per call, retrying only on EINTR/progress, tap is env-gated
 * dev-only; no in-process timeout can preempt a blocked write(2). */
static uint32_t np_hi_wm(void) { return NP.auhal_hi_wm ? NP.auhal_hi_wm : 8192u; }
static int np_tap_fd(void) { return __atomic_load_n(&NP.pcm_tap_fd, __ATOMIC_ACQUIRE); }
static uint32_t np_tap_write_loop(const void *buf, size_t bytes) {  // returns bytes written (short on error)
    const unsigned char *p = (const unsigned char *)buf;
    size_t done = 0;
    while (done < bytes) {
        ssize_t n = write(np_tap_fd(), p + done, bytes - done);
        if (n < 0) { if (errno == EINTR) continue; break; }
        if (n == 0) break;
        done += (size_t)n;
    }
    return (uint32_t)done;
}
static void np_pcm_tap_write(const float *samples, uint32_t frames) {
    if (np_tap_fd() < 0) return;
    if (__atomic_load_n(&NP.pcm_tap_err_a, __ATOMIC_ACQUIRE)) { __atomic_fetch_add(&NP.pcm_tap_dropped_a, frames, __ATOMIC_RELAXED); return; }
    uint32_t got_bytes = np_tap_write_loop(samples, (size_t)frames * 8u);
    uint32_t got_frames = got_bytes / 8u;  // floor: a mid-frame split credits whole frames only
    __atomic_fetch_add(&NP.pcm_tap_frames_a, got_frames, __ATOMIC_RELAXED);
    if (got_bytes != (size_t)frames * 8u) {
        __atomic_fetch_add(&NP.pcm_tap_dropped_a, frames - got_frames, __ATOMIC_RELAXED);
        __atomic_store_n(&NP.pcm_tap_err_a, 1, __ATOMIC_RELEASE);
        return;
    }
    uint64_t total = __atomic_load_n(&NP.pcm_tap_frames_a, __ATOMIC_ACQUIRE);
    uint32_t riff = (uint32_t)(36 + total * 8ull), dl = (uint32_t)(total * 8ull);
    if (pwrite(np_tap_fd(), &riff, 4, 4) != 4 || pwrite(np_tap_fd(), &dl, 4, 40) != 4 ||
        lseek(np_tap_fd(), 0, SEEK_END) < 0)
        __atomic_store_n(&NP.pcm_tap_err_a, 1, __ATOMIC_RELEASE);
}
/* Cont62/63: close ONLY after a confirmed worker join (caller checks
 * wrc). Returns 0 ok (incl. tap off), -1 close failure. On unconfirmed
 * join the caller RETAINS the descriptor intentionally rather than
 * closing under a possibly-running worker, and verdicts 0x1000. */
static int ga_pcm_tap_close(void) {
    int fd = np_tap_fd();
    if (fd < 0) return __atomic_load_n(&NP.pcm_tap_err_a, __ATOMIC_ACQUIRE) ? -1 : 0;
    __atomic_store_n(&NP.pcm_tap_fd, -1, __ATOMIC_RELEASE);
    return close(fd) ? -1 : 0;
}
void lift_null_set_auhal_backend_ok(int ok) {
    atomic_store_explicit(&NP_AUHAL_BACKEND_OK, ok ? 1 : 0, memory_order_release);
}
void lift_null_set_auhal_backend(LiftAuhalBackend *be) { atomic_store_explicit(&NP_AUHAL_BE, be, memory_order_release); }
LiftAuhalStage *lift_null_auhal_stage(void) { return &NP_AUHAL_STAGE; }
void lift_null_auhal_disable(void) {
    lift_null_set_auhal_backend_ok(0);
    if (np_stage_ok()) {
        lift_auhal_stage_set_fault(&NP_AUHAL_STAGE);
        lift_auhal_stage_stop(&NP_AUHAL_STAGE);
    }
}
void lift_null_auhal_stop_stage(void) {
    atomic_store_explicit(&NP_AUHAL_INTENTIONAL_STOP, 1, memory_order_release);
    if (np_stage_ok()) lift_auhal_stage_stop(&NP_AUHAL_STAGE); /* no fault latch */
}
int lift_null_auhal_intentionally_stopped(void) {
    return atomic_load_explicit(&NP_AUHAL_INTENTIONAL_STOP, memory_order_acquire) != 0;
}
static void np_auhal_stage_try_init(void) {
    static int tried;
    if (tried) return;
    tried = 1;
    pthread_mutex_lock(&NP.mu);
    uint32_t rate = NP.rate, chans = NP.channels, buflen = NP.buflen;
    uint32_t numbuf = NP.numbuf, fmt = NP.format;
    pthread_mutex_unlock(&NP.mu);
    const char *env = getenv("NOITAFORGE_LIFT_OUTPUT");
    LiftAuhalPrerequisites p = {
        .explicit_runtime_enable = ((env && !strcmp(env, "m4b-auhal")) || lift_production_mode()) &&  // cont81: soft production counts as explicit enable
                                   atomic_load_explicit(&NP_AUHAL_BACKEND_OK, memory_order_acquire) != 0,
        .anomaly_rc31_resolved_and_accepted = 1,  // path (a): init39/init40, cont.10
        .null_proof_accepted = 1,                 // m4a_pass=1 stage-1 + combined
        .rate = rate, .channels = chans, .block_frames = buflen,
        .num_buffers = numbuf, .pcm_float = fmt == L_FORMAT_PCMFLOAT,
    };
    atomic_store_explicit(&np_auhal_stage_ok, lift_auhal_stage_init(&NP_AUHAL_STAGE, &p), memory_order_release);
    fprintf(stderr, "[lift-null] AUHAL staging init ok=%d (explicit_env=%d rate=%u chans=%u buflen=%u nbuf=%u fmt=%u; DISCONNECTED, no backend)\n",
            np_stage_ok(), p.explicit_runtime_enable, rate, chans, buflen, numbuf, fmt);
}

/* ---- ticket / overlap gate (coordinator + worker + update hooks) ---- */
static uint64_t np_now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}
/* Crash/trap teardown (REV6 tranche, Terra-S3 risk 1): chained ahead of
 * crash.c's reporter. On a guest trap during a live audio session:
 * hard-mute first (atomic), bounded arbitrated backend stop, checked
 * evidence flush, then _exit(9) — detach is never attempted from here.
 * With no live backend it falls through to the previous hook (existing
 * exit(3) honest-exit flow preserved for non-audio sessions). */
static void (*np_prev_crash_hook)(const char *what, CPU *c, uint32_t caller);
static _Atomic int np_trap_reporter_done;
static _Atomic int np_trap_counts_rc;
static _Atomic int np_trap_helper_ready;
static _Atomic int np_trap_job;  // atomic-only job flag: trap path takes NO mutex (REV-next fix)
static const char *np_trap_what_sb;
static CPU *np_trap_cpu_sb;
static uint32_t np_trap_caller_sb;
/* Pre-created reporter helper (created at np_ensure_init, never in trap
 * context): waits for a trap job, then runs the previous crash reporter
 * and the counts flush. The trap thread only signals it via atomics +
 * an atomic job flag (no mutex anywhere in trap context). */
static void *np_trap_reporter_main(void *arg) {
    (void)arg;
    for (;;) {
        while (!atomic_load_explicit(&np_trap_job, memory_order_acquire)) {
            struct timespec ts = {0, 5 * 1000 * 1000};
            nanosleep(&ts, NULL);
        }
        const char *what = np_trap_what_sb;
        CPU *c = np_trap_cpu_sb;
        uint32_t caller = np_trap_caller_sb;
        atomic_store_explicit(&np_trap_job, 0, memory_order_release);
#ifdef LIFT_AUHAL_TEST_FAKE_STALL
        { const char *bfe = getenv("LIFT_AUHAL_FAKE_BLOCK_REPORTER");
          if (bfe && !strcmp(bfe, "1")) { struct timespec ts = {5, 0}; nanosleep(&ts, NULL); } }
#endif
        if (np_prev_crash_hook) np_prev_crash_hook(what, c, caller);
        atomic_store_explicit(&np_trap_counts_rc, rt_flush_counts(), memory_order_release);
        atomic_store_explicit(&np_trap_reporter_done, 1, memory_order_release);
    }
    return NULL;
}
static int np_trap_now_ns(uint64_t *out) {
#ifdef LIFT_AUHAL_TEST_FAKE_STALL
    { const char *cfe = getenv("LIFT_AUHAL_FAKE_CLOCK_FAIL");
      if (cfe && !strcmp(cfe, "1")) return -1; }
#endif
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) return -1;
    *out = (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
    return 0;
}
/* Bounded non-blocking evidence write: fd 2 set O_NONBLOCK (best-effort,
 * flags saved/restored), deadline-checked loop, EAGAIN = dropped honestly.
 * Returns 0 ok, 1 dropped. Never blocks beyond remaining budget. */
static int np_trap_write2(const char *buf, int len, uint64_t deadline_ns, int clock_ok) {
    int flags = fcntl(2, F_GETFL, 0);
    int saved = flags;
    if (flags >= 0) fcntl(2, F_SETFL, flags | O_NONBLOCK);
    int off = 0, dropped = 0, iters = 0;
    while (off < len) {
        ssize_t w = write(2, buf + off, (size_t)(len - off));
        if (w > 0) { off += (int)w; continue; }
        if (w < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            dropped = 1;
            if (clock_ok) {
                uint64_t now;
                if (np_trap_now_ns(&now) == 0 && now >= deadline_ns) break;
            } else if (++iters > 200) break;
            struct timespec ts = {0, 1000 * 1000};
            nanosleep(&ts, NULL);
            continue;
        }
        dropped = 1;
        break;  // other write errors: stop, honest drop
    }
    if (saved >= 0) fcntl(2, F_SETFL, saved);
    return dropped && off < len;
}
static void np_trap_hook(const char *what, CPU *c, uint32_t caller) {
    LiftAuhalBackend *be_ = np_auhal_be();
    if (be_ || np_stage_ok()) {
        /* Bounded fatal-exit policy (REV11-tranche, Terra-S3): in-process
         * bound comes from the monotonic total deadline below (900 ms)
         * covering stop poll + evidence writes + reporter wait; EVERY
         * clock_gettime is checked, with iteration caps + clock_fallback
         * field if the clock fails. The previous reporter and counts
         * flush run on the PRE-CREATED helper thread (never created or
         * joined here) and are abandoned at the deadline — _exit(9)
         * proceeds regardless. The external supervisor deadline (see
         * NOITAFORGE_LIFT_SUPERVISOR_DEADLINE_S at the m4b gate) is the
         * ultimate bound for any path that still blocks (e.g. a blocked
         * reporter FILE write inside the helper): this hook claims no
         * tighter in-process guarantee than stated here. */
        uint64_t t0ns = 0;
        int clock_ok = np_trap_now_ns(&t0ns) == 0;
        int clock_fallback = clock_ok ? 0 : 1;
        uint64_t stop_deadline_ns = t0ns + 500ull * 1000 * 1000;
        uint64_t total_deadline_ns = t0ns + 900ull * 1000 * 1000;
        if (be_) lift_auhal_backend_hard_mute(be_);
        if (np_stage_ok()) lift_auhal_stage_set_fault(&NP_AUHAL_STAGE);
        if (be_) lift_auhal_backend_request_stop(be_);
        LiftAuhalBackendStats bs;
        memset(&bs, 0, sizeof bs);
        int iters = 0;
        if (be_) {
            for (;;) {
                lift_auhal_backend_stats(be_, &bs);  // lock-free snapshot
                if (bs.stop_complete || bs.start_stalled) break;
                uint64_t now;
                if (clock_ok) {
                    if (np_trap_now_ns(&now) == 0) { if (now >= stop_deadline_ns) break; }
                    else { clock_ok = 0; clock_fallback = 1; }
                }
                if (!clock_ok && ++iters > 500) break;
                struct timespec ts = {0, 1000 * 1000};
                nanosleep(&ts, NULL);
            }
            lift_auhal_backend_stats(be_, &bs);
        }
        /* Hand-formatted evidence line 1 via bounded write(2). */
        char ebuf[512];
        int ep = 0;
        const char *lit = "[lift-null] TRAP TEARDOWN hard_mute=1 stop_attempted=";
        for (const char *q = lit; *q && ep < 500; q++) ebuf[ep++] = *q;
        {
            uint32_t vals[4] = {bs.stop_attempted, bs.stop_complete,
                                bs.stop_result < 0 ? (uint32_t)-bs.stop_result : (uint32_t)bs.stop_result,
                                bs.stop_confirmed};
            char tmp[24];
            for (int vi = 0; vi < 4; vi++) {
                int tl = 0; uint32_t v = vals[vi];
                if (vi == 2 && bs.stop_result < 0) tmp[tl++] = '-';
                if (vi == 0) tmp[tl++] = (char)('0' + (v ? 1 : 0));
                else {
                    char rev[12]; int rl = 0;
                    uint32_t x = v; if (!x) rev[rl++] = '0';
                    while (x) { rev[rl++] = (char)('0' + (x % 10)); x /= 10; }
                    while (rl) tmp[tl++] = rev[--rl];
                }
                for (int qi = 0; qi < tl; qi++) ebuf[ep++] = tmp[qi];
                const char *sep = vi == 0 ? " stop_complete=" : vi == 1 ? " stop_result=" : vi == 2 ? " stopped=" : " stop_confirmed=";
                for (const char *q = sep; *q; q++) ebuf[ep++] = *q;
            }
            ebuf[ep++] = (char)('0' + (bs.stop_confirmed ? 1 : 0));
            const char *tail = " start_stalled=";
            for (const char *q = tail; *q; q++) ebuf[ep++] = *q;
            ebuf[ep++] = (char)('0' + (bs.start_stalled ? 1 : 0));
            const char *tail2 = " (no detach; bounded _exit(9))\n";
            for (const char *q = tail2; *q; q++) ebuf[ep++] = *q;
        }
        int dropped1 = np_trap_write2(ebuf, ep, total_deadline_ns, clock_ok);
        /* Signal the pre-created reporter helper via atomic job flag only
         * (fields written above happen-before the release store). */
        int helper_ready = atomic_load_explicit(&np_trap_helper_ready, memory_order_acquire) != 0;
        int rep_done = 0, crc = -99;
        if (helper_ready) {
            np_trap_what_sb = what; np_trap_cpu_sb = c; np_trap_caller_sb = caller;
            atomic_store_explicit(&np_trap_counts_rc, -99, memory_order_release);
            atomic_store_explicit(&np_trap_reporter_done, 0, memory_order_release);
            atomic_store_explicit(&np_trap_job, 1, memory_order_release);
            iters = 0;
            for (;;) {
                if (atomic_load_explicit(&np_trap_reporter_done, memory_order_acquire)) break;
                uint64_t now;
                if (clock_ok) {
                    if (np_trap_now_ns(&now) == 0) { if (now >= total_deadline_ns) break; }
                    else { clock_ok = 0; clock_fallback = 1; }
                }
                if (!clock_ok && ++iters > 900) break;
                struct timespec ts = {0, 1000 * 1000};
                nanosleep(&ts, NULL);
            }
            rep_done = atomic_load_explicit(&np_trap_reporter_done, memory_order_acquire) != 0;
            crc = atomic_load_explicit(&np_trap_counts_rc, memory_order_acquire);
        }
        /* Evidence line 2 via bounded write(2). */
        char b2[256];
        int p2 = 0;
        const char *l2 = "[lift-null] TRAP TEARDOWN2 reporter_helper_ready=";
        for (const char *q = l2; *q; q++) b2[p2++] = *q;
        b2[p2++] = (char)('0' + (helper_ready ? 1 : 0));
        const char *l3 = " reporter_done=";
        for (const char *q = l3; *q; q++) b2[p2++] = *q;
        b2[p2++] = (char)('0' + (rep_done ? 1 : 0));
        const char *l4 = " counts_rc=";
        for (const char *q = l4; *q; q++) b2[p2++] = *q;
        { char rev[12]; int rl = 0; long v = crc; int neg = v < 0; unsigned long uv = neg ? (unsigned long)-v : (unsigned long)v;
          if (!uv) rev[rl++] = '0';
          while (uv) { rev[rl++] = (char)('0' + (uv % 10)); uv /= 10; }
          if (neg) b2[p2++] = '-';
          while (rl) b2[p2++] = rev[--rl]; }
        const char *l6 = " clock_fallback=";
        for (const char *q = l6; *q; q++) b2[p2++] = *q;
        b2[p2++] = (char)('0' + (clock_fallback ? 1 : 0));
        const char *l7 = " evidence_dropped=";
        for (const char *q = l7; *q; q++) b2[p2++] = *q;
        b2[p2++] = (char)('0' + (dropped1 ? 1 : 0));
        const char *l5 = " (supervisor deadline is ultimate bound)\n";
        for (const char *q = l5; *q; q++) b2[p2++] = *q;
        (void)np_trap_write2(b2, p2, total_deadline_ns, clock_ok);
        _exit(9);
    }
    if (np_prev_crash_hook) np_prev_crash_hook(what, c, caller);
}
/* Async-signal-safe hook itself: lock-free atomic stores only (called from
 * crash.c's fatal-signal handler before re-raise). This does NOT claim the
 * surrounding crash.c handler (emit/flush/report rotation) is signal-safe —
 * that is pre-existing crash.c behavior, unchanged here. */
static void np_signal_mute(void) {
    { LiftAuhalBackend *be_ = np_auhal_be(); if (be_) lift_auhal_backend_hard_mute(be_); }
    if (np_stage_ok()) lift_auhal_stage_set_fault(&NP_AUHAL_STAGE);
}
static void np_ensure_init(void) {
    if (np_inited) return;
    pthread_mutex_init(&NP.mu, NULL);
    pthread_cond_init(&NP.cv, NULL);
    np_prev_crash_hook = rt_crash_hook;
    rt_crash_hook = np_trap_hook;
    {   /* Pre-create the reporter helper NOW (never in trap context).
         * Compile-gated create-failure injection for the fixture. */
        int fake_fail = 0;
#ifdef LIFT_AUHAL_TEST_FAKE_STALL
        { const char *ffe = getenv("LIFT_AUHAL_FAKE_FAIL_HELPER_CREATE");
          if (ffe && !strcmp(ffe, "1")) fake_fail = 1; }
#endif
        pthread_t th;
        if (!fake_fail && pthread_create(&th, NULL, np_trap_reporter_main, NULL) == 0) {
            pthread_detach(th);
            atomic_store_explicit(&np_trap_helper_ready, 1, memory_order_release);
        } else {
            fprintf(stderr, "[lift-null] trap reporter helper UNAVAILABLE (create failed/injected): trap path will report helper_ready=0 honestly\n");
        }
    }
    if (atomic_is_lock_free(&NP_AUHAL_BE) && atomic_is_lock_free(&np_auhal_stage_ok))
        rt_signal_mute_hook = np_signal_mute;
    else
        fprintf(stderr, "[lift-null] signal mute hook NOT installed: publication atomics not lock-free (signal path left unmuted, honestly)\n");
    np_inited = 1;
}
int lift_null_ticket(uint32_t timeout_ms) {
    np_ensure_init();
    pthread_mutex_lock(&NP.mu);
    if (NP.stop || NP.ticket_pending) { pthread_mutex_unlock(&NP.mu); return 0; }
    NP.ticket_pending = 1;
    NP.deadline_ns = np_now_ns() + (uint64_t)timeout_ms * 1000000ull;
    pthread_cond_broadcast(&NP.cv);
    pthread_mutex_unlock(&NP.mu);
    return 1;
}
void lift_null_stop_tickets(void) {
    np_ensure_init();
    /* Cont51: ATOMIC admission close — STOPPED bit + epoch++ in ONE pub-word
     * CAS (stage_transition) BEFORE the NP.stop mirror store. Any producer
     * admission snapshot taken either sees STOPPED (aborts) or linearizes
     * strictly before this CAS (its publish CAS then fails on epoch). */
    if (np_stage_ok()) lift_auhal_stage_stop(&NP_AUHAL_STAGE);
    pthread_mutex_lock(&NP.mu);
    NP.stop = 1;  // mirror only (never authoritative; pub word already closed admission)
    NP.ticket_pending = 0;
    pthread_cond_broadcast(&NP.cv);
    pthread_mutex_unlock(&NP.mu);
}
static int np_read_enter(uint64_t tid) {
    np_ensure_init();
    pthread_mutex_lock(&NP.mu);
    if (NP.stop || !NP.ticket_pending || np_now_ns() >= NP.deadline_ns) {
        NP.ticket_pending = 0;
        pthread_mutex_unlock(&NP.mu);
        return 0;
    }
    NP.ticket_pending = 0;
    NP.read_entries++;
    if (NP.active_reads) NP.overlaps++;
    if (NP.active_updates) NP.upd_overlaps++;
    NP.active_reads++;
    pthread_mutex_unlock(&NP.mu);
    (void)tid;
    return 1;
}
static void np_read_exit(uint64_t tid, int advanced) {
    pthread_mutex_lock(&NP.mu);
    if (!NP.active_reads) NP.owner_conflicts++;
    else { NP.active_reads--; NP.read_exits++; }
    if (advanced) {
        if (!tid) NP.owner_conflicts++;
        else if (!NP.observed_owner) NP.observed_owner = tid;
        else if (NP.observed_owner != tid) NP.owner_conflicts++;
    }
    pthread_mutex_unlock(&NP.mu);
}
void lift_null_update_enter(void) {
    np_ensure_init();
    pthread_mutex_lock(&NP.mu);
    NP.update_entries++;
    if (NP.active_reads) NP.upd_overlaps++;
    NP.active_updates++;
    pthread_mutex_unlock(&NP.mu);
}
void lift_null_update_exit(void) {
    pthread_mutex_lock(&NP.mu);
    if (!NP.active_updates) NP.owner_conflicts++;
    else { NP.active_updates--; NP.update_exits++; }
    pthread_mutex_unlock(&NP.mu);
}

/* ---- worker: guest thread, sole mixer reader ---- */
static uint64_t np_guest_clock(CPU *c, uint32_t group, uint32_t scratch, uint32_t parent, uint32_t *rc_out) {
    if (!group) { *rc_out = 0xffffffffu; return 0; }
    wr64(scratch, 0xeeeeeeeeeeeeeeeeull);
    wr64(parent, 0xddddddddddddddddull);
    uint32_t rc = call_guest(c, rt_export(0x18300000, "FMOD_ChannelGroup_GetDSPClock"), 3,
                             (uint32_t[]){group, scratch, parent});
    *rc_out = rc;
    return rc ? 0 : rd64(scratch);
}
static void np_dump_fields(const char *tag, uint32_t state) {
    uint32_t thiz = state ? state - 4 : 0;
    uint32_t sys = thiz ? rd32(thiz + 0x24) : 0;
    uint32_t o468 = sys ? rd32(sys + 0x468) : 0;
    uint16_t *sp = sys ? (uint16_t *)P(sys) : NULL;
    fprintf(stderr, "[lift-null] %s this=%#x this0=%#x fmt28=%#x f2ec=%#x f2f0=%#x f2f4=%#x f2f8=%#x f15c=%#x sys=%#x s11130=%#x s4b4=%#x s10558=%#x s11cb8=%#x s11cb4=%#x s10974=%#x s10978=%#x s1097c=%#x o468=%#x o468_30=%#x o468_34=%#x c11cc0=%u c11cc2=%u c11cc4=%u\n",
            tag, thiz, thiz ? rd32(thiz) : 0, thiz ? rd32(thiz + 0x28) : 0,
            thiz ? rd32(thiz + 0x2ec) : 0, thiz ? rd32(thiz + 0x2f0) : 0,
            thiz ? rd32(thiz + 0x2f4) : 0, thiz ? rd32(thiz + 0x2f8) : 0,
            thiz ? rd32(thiz + 0x15c) : 0, sys,
            sys ? rd32(sys + 0x11130) : 0, sys ? rd32(sys + 0x4b4) : 0,
            sys ? rd32(sys + 0x10558) : 0, sys ? rd32(sys + 0x11cb8) : 0,
            sys ? rd32(sys + 0x11cb4) : 0, sys ? rd32(sys + 0x10974) : 0,
            sys ? rd32(sys + 0x10978) : 0, sys ? rd32(sys + 0x1097c) : 0,
            o468, o468 ? rd32(o468 + 0x30) : 0, o468 ? rd32(o468 + 0x34) : 0,
            sp ? sp[0x11cc0 / 2] : 0, sp ? sp[0x11cc2 / 2] : 0, sp ? sp[0x11cc4 / 2] : 0);
    if (thiz) {
        static const char *pnames[] = {"getnumdrivers", "getdriverinfo", "init", "start", "stop", "close",
                                       "update", "gethandle", "getposition", "lock", "unlock", "mixer",
                                       "object3dgetinfo", "object3dalloc", "object3dfree", "object3dupdate",
                                       "openport", "closeport", "devicelistchanged"};
        uint32_t fields[4] = {rd32(thiz + 0x2ec), rd32(thiz + 0x2f0), rd32(thiz + 0x2f4), rd32(thiz + 0x2f8)};
        for (int fi = 0; fi < 4; fi++) {
            const char *match = "?";
            for (unsigned i = 0; i < sizeof pnames / sizeof pnames[0]; i++)
                if (rt_thunk("liftoutput.dll", pnames[i]) == fields[fi]) match = pnames[i];
            fprintf(stderr, "[lift-null] %s field+2%02x=%#x plugin_cb=%s\n", tag, 0xec + 4 * fi, fields[fi], match);
        }
    }
}
static void *np_worker_main(void *unused) {
    (void)unused;
    CPU c = {.fpu_cw = 0x27f};
    rt_thread_setup(&c, rt_thread_reserve());
    c.mxcsr = 0x1f80;
    uint32_t clk_scratch = heap_calloc(1, 8), clk_parent = heap_calloc(1, 8);
    if (!clk_scratch || !clk_parent) {
        /* Allocation failure: latch fault (if ring live) and exit worker —
         * coordinator ticket times out fail-closed; never dereference NULL. */
        fprintf(stderr, "[lift-null] clock scratch allocation FAILED (scratch=%#x parent=%#x)\n", clk_scratch, clk_parent);
        if (np_stage_ok()) lift_auhal_stage_set_fault(&NP_AUHAL_STAGE);
        fls_thread_exit(&c);
        return NULL;
    }
    static uint32_t eax_seed;
    static int seed_parsed;
    if (!seed_parsed) {
        const char *se = getenv("LIFT_NULL_EAX_SEED");
        eax_seed = se ? (uint32_t)strtoul(se, NULL, 0) : 0;
        seed_parsed = 1;
    }
    static int reads_logged;
    static uint64_t read_seq_local;
    static uint64_t pcm_hash = 0xcbf29ce484222325ull;  // cont55 worker-owned FNV-1a64 state (single mixer reader)
    static uint64_t pcm_frames_local;  // cont56 worker-local validated-frame count (range-limit math without cross-thread reads)
#ifdef LIFT_AUHAL_TEST_FAKE_STALL
    static uint64_t fake_trap_at;
    { const char *fte = getenv("LIFT_AUHAL_FAKE_TRAP_AT_SEQ");
      if (fte && *fte) fake_trap_at = strtoull(fte, NULL, 10); }
#endif
    rt_tls_thread_attach();  // cont66: mixer worker is guest-attached: THREAD_ATTACH before first guest entry (lifted modules only; no-op otherwise)
    for (;;) {
        pthread_mutex_lock(&NP.mu);
        while (!NP.stop && !NP.ticket_pending && !NP.continuous) pthread_cond_wait(&NP.cv, &NP.mu);
        int stop = NP.stop;
        if (!stop && NP.continuous && !NP.ticket_pending) {
            /* Cont45 free-running producer (GAME path only; probe continuous==0):
             * pull whenever the ring has room for a block (stage live), never
             * gated on guest updates. Null mode (no stage): env-gated free-run
             * with a bounded sleep quantum. Legacy update-paced synthetic
             * tickets remain the default when neither applies. */
            int can = 0;
            int stage_live = np_stage_ok();
            int stage_fault = stage_live && (lift_auhal_stage_faulted(&NP_AUHAL_STAGE) ||
                                             lift_auhal_stage_stopped(&NP_AUHAL_STAGE));
            if (NP.freerun || stage_live) {
                if (stage_fault) can = 0;  // cont45: fault/stopped -> no read, no push (idle until stop)
                else if (stage_live) {  // SPACE CHECK BEFORE GUEST READ (high/low watermark = one block)
                    uint32_t blk = NP_AUHAL_STAGE.block_frames ? NP_AUHAL_STAGE.block_frames : NP.block_frames;
                    // Cont45: also require master-group capture first — a pre-capture
                    // read sees the clock sentinel (rc=0xffffffff) and would latch
                    // the stage fault (prime gate then aborts). Capture happens in
                    // the Initialize wrapper right after guest Initialize, before
                    // prime/start, so gating here costs no prime latency.
                    can = blk && __atomic_load_n(&NP.group_va, __ATOMIC_ACQUIRE) != 0 &&
                          lift_auhal_stage_occupancy(&NP_AUHAL_STAGE) + blk <= np_hi_wm();  // cont61 watermark (default 8192 == free>=blk)
                } else can = 1;
            } else if (NP.reads_done < NP.game_updates) can = 1;
            if (!can) {  // interruptible wait (stop broadcast wakes immediately; no busy-spin)
                struct timespec wts;
                clock_gettime(CLOCK_REALTIME, &wts);
                wts.tv_nsec += 2000000;
                if (wts.tv_nsec >= 1000000000) { wts.tv_sec++; wts.tv_nsec -= 1000000000; }
                pthread_cond_timedwait(&NP.cv, &NP.mu, &wts);  // reacquires NP.mu
                pthread_mutex_unlock(&NP.mu);  // loop top re-locks (timedwait reacquired it)
                continue;
            }
            if (NP.freerun && !stage_live && NP.freerun_us) {  // bounded quantum: sleep THEN fall through to ticket (mu held)
                struct timespec wts;
                clock_gettime(CLOCK_REALTIME, &wts);
                wts.tv_nsec += (long)NP.freerun_us * 1000L;
                while (wts.tv_nsec >= 1000000000) { wts.tv_sec++; wts.tv_nsec -= 1000000000; }
                pthread_cond_timedwait(&NP.cv, &NP.mu, &wts);  // reacquires NP.mu; fall through to ticket issue
                if (NP.stop) { pthread_mutex_unlock(&NP.mu); break; }  // stop during quantum: no new read
            }
            NP.ticket_pending = 1;  // synthetic ticket for the existing gated read path
            NP.deadline_ns = np_now_ns() + 5000000000ull;
        }
        /* Cont47 boundary recheck (pending ticket): SAME gate predicate as
         * free-run, evaluated under the ALREADY-HELD NP.mu (helper above;
         * cont46 re-locked NP.mu here = deterministic deadlock). Missing
         * group rejects (2). Refused ticket is cleared; coordinator times
         * out honestly. Single unlock path: timedwait reacquires, then we
         * unlock once and continue to loop top (which re-locks). */
        if (NP.continuous && NP.ticket_pending && np_stage_ok()) {
            /* Cont63 admission: gate predicate PLUS configured watermark —
             * a ticketed read is admitted only when occupancy+block fits
             * the configured high watermark (backend active), not merely
             * raw capacity. Inactive backend (prime) bypasses watermark
             * (prime must fill to start); capacity remains the hard bound
             * in the gate predicate + publication recheck below. */
            int gate_bad = np_stage_gate_bad_locked();
            if (!gate_bad) {
                LiftAuhalBackend *be_ = np_auhal_be();
                uint32_t blk_ = NP_AUHAL_STAGE.block_frames ? NP_AUHAL_STAGE.block_frames : NP.block_frames;
                if (be_ && lift_auhal_backend_is_active(be_) && blk_ &&
                    lift_auhal_stage_occupancy(&NP_AUHAL_STAGE) + blk_ > np_hi_wm()) gate_bad = 3;
            }
            if (gate_bad) {
                NP.ticket_pending = 0;
                struct timespec wts2;
                clock_gettime(CLOCK_REALTIME, &wts2);
                wts2.tv_nsec += 2000000;
                if (wts2.tv_nsec >= 1000000000) { wts2.tv_sec++; wts2.tv_nsec -= 1000000000; }
                pthread_cond_timedwait(&NP.cv, &NP.mu, &wts2);  // reacquires NP.mu
                pthread_mutex_unlock(&NP.mu);
                continue;
            }
        }
        pthread_mutex_unlock(&NP.mu);
        if (stop) break;
        uint64_t tid = rd32(c.fs_base + TEB_TID);
        if (!np_read_enter(tid)) continue;
        uint32_t state = NP.state_va;
        uint32_t fn = state ? rd32(state + 4) : 0;  // FMOD_OUTPUT_STATE.readfrommixer (PE32 offset 4, to verify by execution)
        { uint32_t fb = rt_module_base("fmod.dll");  // validate before any call (Terra-1 #6)
          if (fn && (!fb || fn < fb || fn >= fb + 0x1000000u)) {
              fprintf(stderr, "[lift-null] readfrommixer fn %#x outside fmod module [%#x..%#x): refusing to call\n",
                      fn, fb, fb + 0x1000000u);
              fn = 0;
          } }
        uint32_t buf = NP.scratch_va + NP_GUARD;
        /* Length units probe: raw request_len passed verbatim (default =
         * block_frames). Scratch data region is NP_SCRATCH_BYTES with
         * guards at both ends; touched extent + clock delta identify units. */
        uint32_t bytes = NP_SCRATCH_BYTES;
        uint32_t req_len = NP.request_len ? NP.request_len : NP.block_frames;
        memset(P(NP.scratch_va), 0xa5, NP_GUARD);
        memset(P(buf), 0xa5, bytes);
        memset(P(buf + bytes), 0x5a, NP_GUARD);
        /* Terra-S3/Terra-1 hardening: mid-canary immediately after the
         * permitted 1024-frame PCM block (8192 B), checked after every
         * audible-session read below — an over-long guest write inside
         * the oversized scratch region is now detected at the boundary. */
        if (np_stage_ok()) memset(P(buf + 8192), 0x5a, 64);
#ifdef LIFT_AUHAL_TEST_FAKE_STALL
        { const char *sre = getenv("LIFT_NULL_FAKE_STALL_READ_MS");  // cont45/46 stop-protocol injection (seq>=10: mid-session, after prime)
          if (sre && *sre && read_seq_local >= 10) { static int stalled_once; if (!stalled_once) { stalled_once = 1; usleep((useconds_t)strtoul(sre, NULL, 10) * 1000u); } } }
#endif
        uint32_t clock_rc0 = 0, clock_rc1 = 0;
        uint64_t clock0 = np_guest_clock(&c, __atomic_load_n(&NP.group_va, __ATOMIC_ACQUIRE), clk_scratch, clk_parent, &clock_rc0);
        uint32_t rc;
        uint32_t esp_after = 0, callee_ok = 1;
        if (fn) {
            /* Manual call_guest replica: capture EAX/ESP/callee-saved BEFORE
             * wrapper restoration (Terra discrimination: stale-EAX test). */
            uint32_t sp0 = c.esp, ebx0 = c.ebx, esi0 = c.esi, edi0 = c.edi, ebp0 = c.ebp;
            uint32_t args[3] = {state, buf, req_len};
            for (int i = 2; i >= 0; i--) { c.esp -= 4; wr32(c.esp, args[i]); }
            c.esp -= 4;
            wr32(c.esp, GUEST_RET);
            c.eax = eax_seed;
            if (!reads_logged) np_dump_fields("PRE", state);
            guest_call(&c, fn);
            if (!reads_logged) np_dump_fields("POST", state);
            rc = c.eax;
#ifdef LIFT_AUHAL_TEST_FAKE_STALL
            { const char *fre_ = getenv("LIFT_NULL_FAKE_READ_RC");  // cont45: forced mixer rc failure (once)
              if (fre_ && *fre_) { static int rc_done; if (!rc_done) { rc_done = 1; rc = 31; } } }
#endif
            esp_after = c.esp;
            callee_ok = (c.ebx == ebx0 && c.esi == esi0 && c.edi == edi0 && c.ebp == ebp0);
            c.esp = sp0; c.ebx = ebx0; c.esi = esi0; c.edi = edi0; c.ebp = ebp0;
        } else rc = 31;
        uint64_t clock1 = np_guest_clock(&c, __atomic_load_n(&NP.group_va, __ATOMIC_ACQUIRE), clk_scratch, clk_parent, &clock_rc1);
#ifdef LIFT_AUHAL_TEST_FAKE_STALL
        { const char *cre = getenv("LIFT_NULL_FAKE_CLOCK_REGRESS");  // cont45: forced clock regression (once, seq>2)
          if (cre && *cre && read_seq_local > 2) { static int cre_done; if (!cre_done) { cre_done = 1; clock1 = clock0 > 0 ? clock0 - 1 : 0; } } }
#endif
        int advanced = clock1 > clock0;
        if (reads_logged < 3) {
            reads_logged++;
            uint32_t sysobj = state ? rd32(state - 4 + 0x24) : 0;
            uint32_t slotobj = sysobj ? rd32(sysobj + 0x10978) : 0;
            uint32_t slotvt = slotobj ? rd32(slotobj) : 0;
            uint32_t slot9 = slotvt ? rd32(slotvt + 0x24) : 0;
            fprintf(stderr, "[lift-null] read#%d tid=%llu state=%#x fn@+4=%#x words=%08x %08x %08x %08x %08x %08x %08x buf=%#x align32=%u req=%u seed=%#x clock_rc0=%#x clock_after_rc1=%#x rc=%#x esp_after=%#x callee_saved_ok=%u clock0=%llu clock1=%llu sys=%#x slotobj=%#x slotvt=%#x slot9=%#x sys10974=%#x sys1097c=%#x this24=%#x this28fmt=%#x (direct590=%#x)\n",
                    reads_logged, (unsigned long long)tid, state, fn,
                    rd32(state), rd32(state + 4), rd32(state + 8), rd32(state + 12),
                    rd32(state + 16), rd32(state + 20), rd32(state + 24),
                    buf, buf % 32, req_len, eax_seed, clock_rc0, clock_rc1, rc, esp_after, callee_ok,
                    (unsigned long long)clock0, (unsigned long long)clock1,
                    sysobj, slotobj, slotvt, slot9,
                    sysobj ? rd32(sysobj + 0x10974) : 0, sysobj ? rd32(sysobj + 0x1097c) : 0,
                    state ? rd32(state - 4 + 0x24) : 0, state ? rd32(state - 4 + 0x28) : 0,
                    (uint32_t)(0x18300000 + 0x9d590));
        }
#ifdef LIFT_AUHAL_TEST_FAKE_STALL
        { const char *me = getenv("LIFT_NULL_MUTE_PCM");  // qualification control: zero PCM post-read (peak must fall to 0, clock/touched unchanged)
          if (me && !strcmp(me, "1")) { uint64_t mb = (uint64_t)req_len * 8ull; if (mb > bytes) mb = bytes; memset(P(buf), 0, (size_t)mb); } }
#endif
        // guard check + full-range touched scan + peak (host-side, after guest read returns)
        int guard_ok = 1;
        for (int i = 0; i < NP_GUARD; i++)
            if (((uint8_t *)P(NP.scratch_va))[i] != 0xa5 || ((uint8_t *)P(buf + bytes))[i] != 0x5a) guard_ok = 0;
        if (np_stage_ok())
            for (int i = 0; i < 64; i++)
                if (((uint8_t *)P(buf + 8192))[i] != 0x5a) guard_ok = 0;
        uint32_t touched = 0, peak = 0, last_touched = 0;
        uint64_t written_bytes = 0;
        const uint8_t *bp = P(buf);
        /* Scan only the requested PCM extent: the region beyond req_len*8
         * (sentinel prefill + mid/end canaries) is not produced audio and
         * must not pollute touched/peak/written metrics (REV6 fix). */
        uint64_t scan64 = (uint64_t)req_len * 8ull;  // checked 64-bit multiply before clamp (no 32-bit wrap)
        uint32_t scan_bytes = scan64 > bytes ? bytes : (uint32_t)scan64;
        for (uint32_t i = 0; i < scan_bytes; i++) if (bp[i] != 0xa5) { written_bytes++; last_touched = i + 1; }
        for (uint32_t i = 0; i + 8 <= scan_bytes; i += 8) {
            int any = 0;
            for (int b = 0; b < 8; b++) if (bp[i + b] != 0xa5) any = 1;
            if (!any) continue;  // untouched sentinel frame: not produced audio (peak must not read it)
            touched++;
            float fl[2];
            memcpy(fl, bp + i, 8);
            for (int ch = 0; ch < 2; ch++) {
                uint32_t bits;
                memcpy(&bits, &fl[ch], 4);
                bits &= 0x7fffffffu;
                if (bits < 0x7f800000u && bits > peak) peak = bits;
            }
        }
        uint32_t published_this = 0;
        uint64_t pub_hash_new = pcm_hash; uint32_t pub_frames_this = 0;  // cont55 per-read checksum continuation
        uint64_t hash_frames_this = 0;  // cont56 frames hashed this read (range-limited)
        uint64_t hash_rem = NP.pcm_hash_limit < 0 ? req_len
            : (pcm_frames_local < (uint64_t)NP.pcm_hash_limit
                   ? ((uint64_t)NP.pcm_hash_limit - pcm_frames_local < req_len ? (uint64_t)NP.pcm_hash_limit - pcm_frames_local : req_len)
                   : 0);  // cont56 first-N budget for this block (limit 0 = tap off)
        /* Immediate fail-closed latch (Terra-S3 blocker 3): any mixer error
         * or guard failure while the stage is live faults the ring NOW —
         * the callback zero-fills from the next slice and the coordinator
         * polls lift_null_auhal_fault() per update to stop the device.
         * The failing block is never published. */
        uint32_t stage_block = NP_AUHAL_STAGE.block_frames ? NP_AUHAL_STAGE.block_frames : LIFT_AUHAL_FRAMES_PER_BLOCK;  // cont36 negotiated block
        if (np_stage_ok() && (rc || !guard_ok || req_len != stage_block ||
                                  clock_rc0 || clock_rc1 || clock1 < clock0)) {
            lift_auhal_stage_set_fault(&NP_AUHAL_STAGE);
            fprintf(stderr, "[lift-null] m4b-read FAULT-LATCH rc=%#x guard_ok=%d req_len=%u clock_rc0=%#x clock_rc1=%#x clock0=%llu clock1=%llu (block not published)\n",
                    rc, guard_ok, req_len, clock_rc0, clock_rc1,
                    (unsigned long long)clock0, (unsigned long long)clock1);
        }
        /* M4b hook: publish only checked (rc==0), guarded, exact-block PCM
         * that passes finite/range validation, after applying the fixed
         * -24 dB software gain. Invalid PCM latches the stage fault and is
         * never published; the callback zero-fills from the latch onward.
         * Device-paced: while the backend is active the worker waits for
         * ring space (host sleep, no guest execution) instead of bursting
         * past the consumer. Inert unless the stage initialized. */
        /* REV5 blocker 2: publication predicate includes clock success /
         * non-regression AND no already-latched fault (checked atomically
         * at publish time, after the latch block above). */
        if (np_stage_ok() && !rc && guard_ok && req_len == stage_block &&
            !clock_rc0 && !clock_rc1 && clock1 >= clock0 &&
            !lift_auhal_stage_faulted(&NP_AUHAL_STAGE)) {
#ifdef LIFT_AUHAL_TEST_FAKE_STALL
            { const char *ipe = getenv("LIFT_NULL_FAKE_INVALID_PCM");  // cont45: NaN first frame (once)
              if (ipe && *ipe) { static int ip_done; if (!ip_done) { ip_done = 1; uint32_t nanb = 0x7fc00000u; memcpy((void *)bp, &nanb, 4); } } }
#endif
            const float *srcf = (const float *)bp;
            int valid = 1;
            float peak_post = 0.0f;
            for (uint32_t si = 0; si < req_len * 2; si++) {
                float v = srcf[si];
                if (!isfinite(v) || fabsf(v) > LIFT_AUHAL_PCM_ABS_MAX) { valid = 0; break; }
                float sv = v * lift_gain_linear();  // cont76: env-gain (default == LIFT_AUHAL_GAIN_LINEAR)
                NP_GAIN_BUF[si] = sv;
                float a = fabsf(sv);
                if (a > peak_post) peak_post = a;
            }
            if (!valid) {
                pthread_mutex_lock(&NP.mu);
                NP.auhal_invalid++;
                pthread_mutex_unlock(&NP.mu);
                lift_auhal_stage_set_fault(&NP_AUHAL_STAGE);
            } else {
                if (peak_post > NP.auhal_peak_post) NP.auhal_peak_post = peak_post;
                while (lift_auhal_stage_occupancy(&NP_AUHAL_STAGE) + stage_block > np_hi_wm()) {  // cont61 watermark wait (default == free<block)
                    { LiftAuhalBackend *be_ = np_auhal_be(); if (!be_ || !lift_auhal_backend_is_active(be_)) break; }
                    pthread_mutex_lock(&NP.mu);
                    int stop_now = NP.stop;
                    pthread_mutex_unlock(&NP.mu);
                    if (stop_now) break;
                    usleep(1000);
                }
                /* Cont63 explicit capacity recheck after watermark-wait
                 * exit (incl. the inactive-backend break above, which
                 * intentionally abandons the watermark for prime):
                 * occupancy+block must fit raw capacity before any push
                 * snapshot is taken. Failure skips this publish whole. */
                if (lift_auhal_stage_free_frames(&NP_AUHAL_STAGE) < stage_block) {
                    fprintf(stderr, "[lift-null] publish skipped (capacity recheck after watermark wait: free<block)\n");
                } else {
                /* Cont47: snapshot (epoch, stop, fault, space) in ONE short
                 * NP.mu section, then epoch-validated push. Lock order:
                 * NP.mu -> stage atomics only (push takes no locks); GA_TX_MU
                 * is never held here; stage_stop/set_fault take no locks, so
                 * no inversion. Stop/fault landing after the snapshot bumps
                 * epoch -> push_epoch refuses untouched (zero writes). */
                pthread_mutex_lock(&NP.mu);
                uint64_t epoch_snap = lift_auhal_stage_epoch(&NP_AUHAL_STAGE);  // cont49 packed-word epoch
                int push_ok = !NP.stop &&
                              !lift_auhal_stage_faulted(&NP_AUHAL_STAGE) &&
                              lift_auhal_stage_free_frames(&NP_AUHAL_STAGE) >= req_len;
                pthread_mutex_unlock(&NP.mu);
                if (push_ok && lift_auhal_stage_push_epoch(&NP_AUHAL_STAGE, NP_GAIN_BUF, req_len, epoch_snap)) {
                    published_this = req_len;
                    uint32_t hf = hash_rem > req_len ? req_len : (uint32_t)hash_rem;  // cont56 range limit
                    if (hf) np_fnv1a64(&pub_hash_new, NP_GAIN_BUF, hf * 2 * (uint32_t)sizeof(float));  // cont55: post-gain buffer bytes
                    hash_frames_this = hf;
                    pub_frames_this = req_len;
                    np_pcm_tap_write(NP_GAIN_BUF, req_len);  // cont61 WAV tap (no-op when off)
                }
                else if (push_ok && lift_auhal_stage_epoch(&NP_AUHAL_STAGE) != epoch_snap)
                    fprintf(stderr, "[lift-null] publish discarded (epoch changed after snapshot; stop/fault linearized)\n");  // cont49 epoch-ordered evidence (bounded: gate stops further publishes)
                }  // cont63 capacity-recheck else
            }
        }
        /* Cont55 null-mode produced-PCM checksum (same post-gain byte stream
         * as the AUHAL publish tap, for same-session null-vs-AUHAL checksum
         * comparison): continuous game worker only, block-granular — a block
         * counts only when rc==0, guard ok, clock ok/non-regressing and every
         * sample is finite/in-range (sentinel/invalid blocks skipped whole). */
        if (!np_stage_ok() && NP.continuous && !rc && guard_ok && !clock_rc0 && !clock_rc1 && clock1 >= clock0) {
            const float *srcf = (const float *)bp;
            uint64_t h = pub_hash_new;
            int valid = 1;
            for (uint32_t si = 0; si < req_len * 2 && valid; si++) {
                float v = srcf[si];
                if (!isfinite(v) || fabsf(v) > LIFT_AUHAL_PCM_ABS_MAX) valid = 0;
                else { float gv = v * lift_gain_linear(); if (np_tap_fd() >= 0) NP_GAIN_BUF[si] = gv; if ((si >> 1) < hash_rem) np_fnv1a64(&h, &gv, (uint32_t)sizeof gv); }  // cont56 first-N hash; cont61/63 tap buffer; cont76 env-gain
            }
            if (valid) { pub_hash_new = h; pub_frames_this = req_len; hash_frames_this = hash_rem > req_len ? req_len : hash_rem; np_pcm_tap_write(NP_GAIN_BUF, req_len); }
        }
        uint64_t dsp_mono_ns = 0;  // cont55 DSP-clock sample timestamp (next predicate)
        if (!clock_rc1) { struct timespec ts_; if (!clock_gettime(CLOCK_MONOTONIC, &ts_)) dsp_mono_ns = (uint64_t)ts_.tv_sec * 1000000000ull + (uint64_t)ts_.tv_nsec; }
        /* Per-read evidence for the whole audible session (blocker 6):
         * every read's rc/clock/produced frames are recorded, not just the
         * first three, whenever the ring is live. Host-side only. */
        {
            read_seq_local++;
            if (np_stage_ok()) {
                fprintf(stderr, "[lift-null] m4b-read seq=%llu tid=%llu rc=%#x req=%u clock_rc0=%#x clock_rc1=%#x clock0=%llu clock1=%llu clock_delta=%lld ring_published=%u touched=%u written=%llu peak_bits=%#x guard_ok=%d advanced=%d\n",
                        (unsigned long long)read_seq_local, (unsigned long long)tid, rc, req_len,
                        clock_rc0, clock_rc1,
                        (unsigned long long)clock0, (unsigned long long)clock1,
                        (long long)(clock1 >= clock0 ? clock1 - clock0 : 0),
                        published_this,
                        touched, (unsigned long long)written_bytes, peak, guard_ok, advanced);
                // Sample device-side starvation alongside the producer clock, even
                // when the game exits before the final backend summary.
                if (read_seq_local % 1024 == 0)
                    fprintf(stderr, "[lift-auhal] sample ns=%llu clock=%llu drained=%llu underrun=%llu overflow=%llu\n",
                            (unsigned long long)dsp_mono_ns, (unsigned long long)clock1,
                            (unsigned long long)atomic_load(&NP_AUHAL_STAGE.drained_frames),
                            (unsigned long long)atomic_load(&NP_AUHAL_STAGE.underrun_frames),
                            (unsigned long long)atomic_load(&NP_AUHAL_STAGE.overflow_attempts));
            }
        }
        pthread_mutex_lock(&NP.mu);
        NP.frames_requested += req_len;
        pcm_hash = pub_hash_new; pcm_frames_local += pub_frames_this;
        NP.pcm_pub_checksum = pcm_hash; NP.pcm_pub_frames += pub_frames_this; NP.pcm_pub_hash_frames += hash_frames_this;  // cont55/56 (worker-owned, published under NP.mu)
        if (dsp_mono_ns) {  // cont55/56: seqlock publish of latest DSP-clock sample for sdl2 event stamps
            __atomic_fetch_add(&NP.dsp_clock_seq, 1, __ATOMIC_ACQ_REL);  // odd: write in flight
            __atomic_store_n(&NP.dsp_clock_frames, clock1, __ATOMIC_RELEASE);
            __atomic_store_n(&NP.dsp_clock_mono_ns, dsp_mono_ns, __ATOMIC_RELEASE);
            __atomic_fetch_add(&NP.dsp_clock_seq, 1, __ATOMIC_RELEASE);  // even: stable
        }
        if (!rc && clock1 > clock0) NP.auhal_clock_delta += clock1 - clock0;
        NP.auhal_ring_published += published_this;
        if (np_stage_ok()) { uint64_t occ_ = lift_auhal_stage_occupancy(&NP_AUHAL_STAGE);
            if (occ_ > NP.occ_max) NP.occ_max = occ_;
            if (!NP.occ_seen || occ_ < NP.occ_min) NP.occ_min = occ_;
            NP.occ_seen = 1; }  // cont45+46 occupancy extremes (under NP.mu); true zero samples count
        NP.touched_frames += touched;
        NP.bytes_written += written_bytes;
        if (last_touched > NP.last_touched_max) NP.last_touched_max = last_touched;
        if (!guard_ok) NP.guard_bad = 1;
        if (rc) {
            NP.worker_err = rc;
            if (!NP.worker_rc_bad) NP.worker_rc_first = rc;
            NP.worker_rc_bad++;
        }
        if (peak > NP.peak_bits) NP.peak_bits = peak;
        pthread_mutex_unlock(&NP.mu);
        /* REV5 blocker 3: clear the active-read marker BEFORE publishing
         * completion. reads_done (the coordinator's completion predicate)
         * is incremented only after np_read_exit, so a coordinator that
         * observes reads_done can never begin a Studio_Update over a
         * still-active read — zero overlap by construction. */
        np_read_exit(tid, advanced);
#ifdef LIFT_AUHAL_TEST_FAKE_STALL
        if (fake_trap_at && read_seq_local == fake_trap_at && rt_crash_hook)
            rt_crash_hook("fake trap (REV6 fixture)", &c, fn);  /* must not return (hook _exits when audio live) */
#endif
        pthread_mutex_lock(&NP.mu);
        NP.reads_done++;
        pthread_cond_broadcast(&NP.cv);
        pthread_mutex_unlock(&NP.mu);
    }
#ifdef LIFT_AUHAL_TEST_FAKE_STALL
    { const char *fle = getenv("LIFT_NULL_FAKE_FLS_STALL_MS");  // cont48: blocked-FLS join fixture (flag stays unset during stall)
      if (fle && *fle) usleep((useconds_t)strtoul(fle, NULL, 10) * 1000u); }
#endif
    rt_tls_thread_detach();  // cont66: THREAD_DETACH before FLS (same order as thread.c guest threads)
    fls_thread_exit(&c);  // mixer worker is a guest-attached thread: FLS teardown on exit (REV6 tranche)
    atomic_store_explicit(&NP_WORKER_EXITED, 1, memory_order_release);  // cont46: signal only AFTER FLS completes (bounded-join truth)
    return NULL;
}
static int np_start_worker(void) {
    atomic_store_explicit(&NP_WORKER_EXITED, 0, memory_order_release);  // cont45
    pthread_mutex_lock(&NP.mu);
    if (NP.worker_started) { pthread_mutex_unlock(&NP.mu); return 1; }
    pthread_mutex_unlock(&NP.mu);
    np_auhal_stage_try_init();
    if (pthread_create(&NP.worker, NULL, np_worker_main, NULL)) return 0;
    pthread_mutex_lock(&NP.mu);
    NP.worker_started = 1;
    pthread_mutex_unlock(&NP.mu);
    return 1;
}
static int np_join_worker(void) {
    pthread_mutex_lock(&NP.mu);
    int started = NP.worker_started;
    pthread_t w = NP.worker;
    pthread_mutex_unlock(&NP.mu);
    if (!started) return 1;
    if (pthread_equal(pthread_self(), w)) return 0;  // never self-join
    /* Cont46 bounded join EVERYWHERE (plugin stop path included): poll the
     * worker-exited flag (set only after loop exit + FLS) for up to 5s;
     * timeout -> unconfirmed, state retained, caller fails honestly. */
    {
        uint64_t dl = np_now_ns() + 5000000000ull;
        while (!atomic_load_explicit(&NP_WORKER_EXITED, memory_order_acquire)) {
            if (np_now_ns() >= dl) {
                fprintf(stderr, "[lift-null] worker join UNCONFIRMED after 5s bound (state retained)\n");
                return 0;
            }
            struct timespec ts = {0, 10000000};
            nanosleep(&ts, NULL);
        }
    }
    int jrc = pthread_join(w, NULL);
    if (jrc) {
        fprintf(stderr, "[lift-null] pthread_join FAILED rc=%d (worker_started retained=1)\n", jrc);
        return 0;
    }
    if (np_stage_ok()) lift_auhal_stage_stop(&NP_AUHAL_STAGE);
    pthread_mutex_lock(&NP.mu);
    NP.worker_started = 0;
    NP.worker_joined = 1;
    pthread_mutex_unlock(&NP.mu);
    return 1;
}
/* Cont38: public teardown step — signal stop and join the mixer worker
 * (stage stop happens inside np_join_worker after the join). */
int lift_null_worker_stop_join(void) {
    lift_null_stop_tickets();  // wakes space-waiting producer (condvar broadcast); no new reads after stop
    return np_join_worker() ? 0 : -1;  // cont46: bounded poll inside np_join_worker (5s, unconfirmed-retain)
}

/* ---- FMOD output plugin callbacks (host thunks called from guest) ---- */
HOST_STDCALL(liftoutput, getnumdrivers, 8) {
    if (!ARG(1)) return ret_i32(c, L_FAIL);
    wr32(ARG(1), 1);
    ret_i32(c, L_OK);
}
HOST_STDCALL(liftoutput, getdriverinfo, 32) {
    uint32_t name = ARG(2), len = ARG(3);
    if (ARG(1) || !name || (int32_t)len < 23 || !ARG(4) || !ARG(5) || !ARG(6) || !ARG(7))
        return ret_i32(c, L_FAIL);
    memcpy(P(name), "NoitaForge null direct", 23);
    memset(P(ARG(4)), 0, 16);  // synthetic identity GUID (documented, not a hardware GUID)
    wr32(ARG(5), 48000);
    wr32(ARG(6), L_SPEAKERMODE_STEREO);
    wr32(ARG(7), 2);
    ret_i32(c, L_OK);
}
HOST_STDCALL(liftoutput, init, 40) {  // (state, driver, flags, *rate, *mode, *chans, *fmt, dspbuflen, dspnumbuf, extra) — buflen/numbuf BY VALUE (Terra ABI correction)
    np_ensure_init();
    if (!ARG(0) || !ARG(3) || !ARG(4) || !ARG(5) || !ARG(6))
        return ret_i32(c, L_FAIL);
    uint32_t prop_len = ARG(7), prop_num = ARG(8);
    wr32(ARG(3), 48000);
    wr32(ARG(4), L_SPEAKERMODE_STEREO);
    wr32(ARG(5), 2);
    wr32(ARG(6), L_FORMAT_PCMFLOAT);
    uint32_t buflen = (prop_len >= 256 && prop_len <= 16384) ? prop_len : 1024;
    uint32_t numbuf = (prop_num >= 1 && prop_num <= 32) ? prop_num : 4;
    pthread_mutex_lock(&NP.mu);
    NP.state_va = ARG(0);
    NP.rate = 48000; NP.channels = 2; NP.format = L_FORMAT_PCMFLOAT;
    NP.buflen = buflen; NP.numbuf = numbuf; NP.block_frames = buflen;
    /* P2.3 chunk knob: the guest negotiates dspbuflen (256 in practice) and the
     * worker pulls one block per device-paced read, so the chunk size sets the
     * guest-mixer crossings per second (256 frames = ~188/s at 48 kHz). The
     * stage, gain buffer and scratch already support up to 1024; this raises
     * the negotiated block coherently — buflen feeds the stage block_frames and
     * request_len feeds the read, so req_len == stage_block still holds.
     * Unset keeps the guest's own size. The guest must still FILL the larger
     * block: the m4b-read touched census validates it, since a short fill would
     * publish silent tail frames and stretch the audio. */
    { const char *bf = getenv("NOITAFORGE_LIFT_AUHAL_BLOCK_FRAMES");
      if (bf && *bf) {
          uint32_t v = (uint32_t)strtoul(bf, NULL, 10);
          if (v == 256 || v == 512 || v == 1024) {
              NP.buflen = v; NP.block_frames = v; NP.request_len = v;
              fprintf(stderr, "[lift-null] P2.3 block override: %u frames (env NOITAFORGE_LIFT_AUHAL_BLOCK_FRAMES; guest negotiated %u)\n", v, buflen);
          }
      } }
    pthread_mutex_unlock(&NP.mu);
    NP.scratch_va = heap_calloc(1, NP_SCRATCH_BYTES + 2 * NP_GUARD);
    if (!NP.scratch_va) return ret_i32(c, L_FAIL);
    ret_i32(c, L_OK);
}
HOST_STDCALL(liftoutput, start, 4) {
    if (ARG(0) != NP.state_va) return ret_i32(c, L_FAIL);
    int ok = np_start_worker();
    ret_i32(c, ok ? L_OK : L_FAIL);
}
HOST_STDCALL(liftoutput, stop, 4) {
    if (ARG(0) != NP.state_va) return ret_i32(c, L_FAIL);
    lift_null_stop_tickets();
    int ok = np_join_worker();
    ret_i32(c, ok ? L_OK : L_FAIL);
}
HOST_STDCALL(liftoutput, close, 4) {
    if (ARG(0) != NP.state_va) return ret_i32(c, L_FAIL);
    pthread_mutex_lock(&NP.mu);
    int busy = NP.worker_started;
    pthread_mutex_unlock(&NP.mu);
    if (busy) return ret_i32(c, L_FAIL);
    ret_i32(c, L_OK);
}
HOST_STDCALL(liftoutput, update, 4) {
    if (ARG(0) != NP.state_va) return ret_i32(c, L_FAIL);
    if (NP.continuous) {  // cont46: full-boundary bracketing lives in the Studio_Update wrapper (below); no double-count here  // game path: pace evidence (synthetic tickets cont33-44; free-run cont45 — see worker gate)
        static uint64_t pace_t0_ns;
        pthread_mutex_lock(&NP.mu);
        NP.game_updates++;
        uint64_t gu = NP.game_updates, rd = NP.reads_done, cd = NP.auhal_clock_delta;
        uint64_t tf = NP.touched_frames;
        uint32_t pk = NP.peak_bits;
        uint64_t ov = NP.overlaps + NP.upd_overlaps + NP.owner_conflicts;
        pthread_mutex_unlock(&NP.mu);
        pthread_cond_broadcast(&NP.cv);
        if (!pace_t0_ns) pace_t0_ns = np_now_ns();
        if (gu % 600 == 0) {
            uint64_t occ = np_stage_ok() ? lift_auhal_stage_occupancy(&NP_AUHAL_STAGE) : 0;
            fprintf(stderr, "[lift-ga] pace updates=%llu reads_done=%llu clock_delta=%llu touched=%llu peak=%#x wall_ms=%llu occ=%llu overlaps=%llu freerun=%d\n",
                    (unsigned long long)gu, (unsigned long long)rd, (unsigned long long)cd,
                    (unsigned long long)tf, pk,
                    (unsigned long long)((np_now_ns() - pace_t0_ns) / 1000000ull),
                    (unsigned long long)occ, (unsigned long long)ov, NP.freerun || np_stage_ok());
        }
    }
    ret_i32(c, L_OK);
}
HOST_STDCALL(liftoutput, gethandle, 8) { if (ARG(1)) wr32(ARG(1), 0); ret_i32(c, L_FAIL); }
HOST_STDCALL(liftoutput, getposition, 8) { if (ARG(1)) wr32(ARG(1), 0); ret_i32(c, L_FAIL); }
HOST_STDCALL(liftoutput, lock, 28) { ret_i32(c, L_FAIL); }
HOST_STDCALL(liftoutput, unlock, 20) { ret_i32(c, L_FAIL); }  // (state, ptr1, ptr2, len1, len2) — Terra ABI correction
HOST_STDCALL(liftoutput, mixer, 4) { ret_i32(c, L_FAIL); }
HOST_STDCALL(liftoutput, object3dgetinfo, 8) {  // (state, int *maxhardwareobjects): 0 = software 3D, no hw objects.
    // Root cause of rc=31 anomaly (init37/38 PRE/POST + static trace): core 0x9da90 calls this
    // first when all four object3d callbacks are registered, and aborts with our return value.
    // Returning L_FAIL(31) made every readfrommixer return FMOD_ERR_INVALID_PARAM after 0x9d8a0
    // had already copied the ring buffer (PCM/clock observed, da90 mixing never ran).
    if (!ARG(0) || !ARG(1)) return ret_i32(c, L_FAIL);
    wr32(ARG(1), 0);
    ret_i32(c, L_OK);
}
HOST_STDCALL(liftoutput, object3dalloc, 8) { if (ARG(1)) wr32(ARG(1), 0); ret_i32(c, L_FAIL); }
HOST_STDCALL(liftoutput, object3dfree, 8) { ret_i32(c, L_FAIL); }
HOST_STDCALL(liftoutput, object3dupdate, 12) { ret_i32(c, L_FAIL); }  // (state, object, *info) — Terra ABI correction
HOST_STDCALL(liftoutput, openport, 32) { ret_i32(c, L_FAIL); }
HOST_STDCALL(liftoutput, closeport, 8) { ret_i32(c, L_FAIL); }
HOST_STDCALL(liftoutput, devicelistchanged, 4) { ret_i32(c, L_FAIL); }

/* ---- coordinator API used by the probe (main.c) ---- */
/* Cont36: pthread_once init — the old lazy static raced when two host
 * threads entered selection concurrently (fixture-proven -O2 trap). */
static pthread_once_t NP_DESC_ONCE = PTHREAD_ONCE_INIT;
static uint32_t NP_DESC;
static void np_descriptor_init(void) {
    static const char *names[] = {"getnumdrivers", "getdriverinfo", "init", "start", "stop", "close",
                                  "update", "gethandle", "getposition", "lock", "unlock", "mixer",
                                  "object3dgetinfo", "object3dalloc", "object3dfree", "object3dupdate",
                                  "openport", "closeport", "devicelistchanged"};
    uint32_t name = heap_alloc(24);
    uint32_t desc = heap_calloc(1, 92);
    if (!desc || !name) return;  // NP_DESC stays 0: callers fail closed
    memcpy(P(name), "NoitaForge null direct", 23);
    wr32(desc + 0, 4);       // FMOD_OUTPUT_PLUGIN_VERSION (.23 header; .05 acceptance witnessed by RegisterOutput rc)
    wr32(desc + 4, name);
    wr32(desc + 8, 1);       // plugin version
    wr32(desc + 12, 0);      // FMOD_OUTPUT_METHOD_MIX_DIRECT
    for (unsigned i = 0; i < sizeof names / sizeof names[0]; i++) {
        uint32_t thunk = rt_thunk("liftoutput.dll", names[i]);
        if (!thunk) return;  // partial descriptor never published (cont36)
        wr32(desc + 16 + 4 * i, thunk);
    }
    NP_DESC = desc;
}
uint32_t lift_null_descriptor(void) {
    np_ensure_init();
    pthread_once(&NP_DESC_ONCE, np_descriptor_init);
    return NP_DESC;
}
/* ---- cont.33: game-path lifted-audio routing (bind-time IAT wrap) ----
 * When NOITAFORGE_AUDIO_MODE=lifted-fmod, rt_bind_imports routes the GAME
 * exe's FMOD setup imports through these host wrappers (importer-aware,
 * decided before mapping; only the game importer base 0x400000).
 * The game imports C++ MANGLED names (verified by pefile scan of
 * noita.exe): Studio::System::create (static), getCoreSystem (const
 * thiscall), initialize, FMOD::System::setOutput — invoked stdcall-style
 * with explicit this as first stack arg (see NOTE below).
 * Studio->Core guest calls otherwise go guest->guest (lifted exports);
 * guest FMOD objects never enter the host HLE F-table bridge. The null
 * plugin is pre-registered and selected before the game's Initialize:
 * a game setOutput is redirected to RegisterOutput+SetOutputByPlugin
 * (C exports, as in the probe), and if the game never selects a plugin
 * itself, Studio initialize is preceded by the same selection using
 * the captured core pointer. Default (mode unset): hook never
 * installed, binding bit-identical. */
enum { GA_CREATE, GA_GETCORE, GA_SETOUT, GA_INIT, GA_REGOUT, GA_SETPLUGIN, GA_RELEASE, GA_UPDATE, GA_N };
static uint32_t GA_TARGET[GA_N];
/* Cont37: NO shared GA scratch slots — every wrapper call allocates its
 * own readback scratch and frees it after readback (transaction
 * isolation under concurrent wrapper entry; GA_MU guards tables only). */
void lift_null_set_group(uint32_t group_va);  // defined below (probe path setter, reused for the game DSP clock)
/* Per-core selection state (cont34, Terra-S3 fail-closed): a core counts
 * as selected only after SetOutputByPlugin(core, our_handle) succeeded
 * for THAT core. Selection failure aborts before guest Initialize; a
 * later game setOutput re-applies this core's plugin selection or
 * returns the error — the built-in guest output is never forwarded.
 * Cont35: all GA_* tables/scratch below were touched ONLY on the guest
 * main thread. Cont36 (Terra-S3): that was comment-only — GA_MU now
 * ENFORCES it: short locked sections guard every table/scratch access
 * below (never held across call_guest, so guest reentry cannot
 * deadlock; bind-time GA_TARGET writes happen before guest threads
 * exist). NP.group_va remains the only other cross-thread publish
 * (atomics). Wrappers may now be entered from any host thread. */
#define GA_MAX_CORES 8
static struct { uint32_t core, handle; } GA_SEL[GA_MAX_CORES];
static int GA_SEL_N;
static struct { uint32_t studio, core; } GA_MAP[GA_MAX_CORES];
static int GA_MAP_N;
/* Cont38: per-core generation counters — a select/reapply transaction
 * records gen before its guest calls and revalidates after; a release/
 * recreate (ga_forget) or a competing mark bumps gen, so a transaction
 * that raced an invalidation fails closed instead of reviving state. */
static struct { uint32_t core, gen; } GA_GEN[GA_MAX_CORES];
static int GA_GEN_N;
/* Cont40: live-core tombstones. A core present with live==0 was
 * released/recreated (ga_forget) and must fail closed BEFORE any guest
 * call on it. Absent = never seen = allowed (fresh core captured via
 * getCoreSystem marks live=1 in ga_remember_core). Dead STUDIO VAs are
 * tombstoned on release success and cleared on Create success (VA reuse). */
static pthread_mutex_t GA_MU = PTHREAD_MUTEX_INITIALIZER;  // cont36: enforced (short sections, never across call_guest)
static struct { uint32_t core; int live; } GA_LIVE[GA_MAX_CORES];
static int GA_LIVE_N;
static uint32_t GA_DEAD_STUDIO[GA_MAX_CORES];
static int GA_DEAD_N;
/* Cont41 validated-liveness policy: ONLY cores recorded live at capture
 * (ga_remember_core) are usable. Absent/unknown cores fail closed —
 * never treated as live. */
static int ga_live_ok(uint32_t core) {
    pthread_mutex_lock(&GA_MU);
    int ok = 0;  // absent -> NOT live
    for (int i = 0; i < GA_LIVE_N; i++) if (GA_LIVE[i].core == core) { ok = GA_LIVE[i].live; break; }
    pthread_mutex_unlock(&GA_MU);
    return ok;
}
static void ga_set_live_locked(uint32_t core, int live) {  // GA_MU held
    for (int i = 0; i < GA_LIVE_N; i++) if (GA_LIVE[i].core == core) { GA_LIVE[i].live = live; return; }
    if (GA_LIVE_N < GA_MAX_CORES) { GA_LIVE[GA_LIVE_N].core = core; GA_LIVE[GA_LIVE_N].live = live; GA_LIVE_N++; }
}
static int ga_studio_is_dead(uint32_t studio) {
    pthread_mutex_lock(&GA_MU);
    int dead = 0;
    for (int i = 0; i < GA_DEAD_N; i++) if (GA_DEAD_STUDIO[i] == studio) { dead = 1; break; }
    pthread_mutex_unlock(&GA_MU);
    return dead;
}
static int ga_mark_studio_dead_locked(uint32_t studio) {  // GA_MU held; 0 ok, -1 exhausted (cont41 explicit)
    if (!studio) return 0;
    for (int i = 0; i < GA_DEAD_N; i++) if (GA_DEAD_STUDIO[i] == studio) return 0;
    if (GA_DEAD_N >= GA_MAX_CORES) return -1;
    GA_DEAD_STUDIO[GA_DEAD_N++] = studio;
    return 0;
}
static int ga_studio_dead_reservable(uint32_t studio) {  // cont41: pre-check before guest release call
    pthread_mutex_lock(&GA_MU);
    int present = 0;
    for (int i = 0; i < GA_DEAD_N; i++) if (GA_DEAD_STUDIO[i] == studio) { present = 1; break; }
    int ok = present || GA_DEAD_N < GA_MAX_CORES;
    pthread_mutex_unlock(&GA_MU);
    return ok;
}
/* Cont42 audit: studios that already completed guest Initialize.
 * A second Initialize on the same studio fails closed BEFORE any
 * guest call (double-Initialize must not re-enter FMOD setup).
 * Cleared on (re)Create of the same VA and on release. */
static uint32_t GA_INITDONE[GA_MAX_CORES];
static int GA_INITDONE_N;
static int ga_initdone_check_locked(uint32_t studio, int *present) {  // GA_MU held; 0 ok (present set), -1 exhausted
    for (int i = 0; i < GA_INITDONE_N; i++) if (GA_INITDONE[i] == studio) { *present = 1; return 0; }
    *present = 0;
    return GA_INITDONE_N < GA_MAX_CORES ? 0 : -1;
}
static void ga_initdone_mark_locked(uint32_t studio) {  // GA_MU held
    for (int i = 0; i < GA_INITDONE_N; i++) if (GA_INITDONE[i] == studio) return;
    if (GA_INITDONE_N < GA_MAX_CORES) GA_INITDONE[GA_INITDONE_N++] = studio;
}
static void ga_initdone_clear_locked(uint32_t studio) {  // GA_MU held
    for (int i = 0; i < GA_INITDONE_N; i++) if (GA_INITDONE[i] == studio) {
        memmove(&GA_INITDONE[i], &GA_INITDONE[i + 1], (GA_INITDONE_N - i - 1) * sizeof GA_INITDONE[0]); GA_INITDONE_N--; break;
    }
}
/* Cont43: validated LIVE studio registry. Create success and capture
 * (ga_remember_core) register a studio; release success removes it.
 * Release/Initialize/GetCore on a studio absent here (unknown OR
 * already released) fail closed BEFORE any guest call. */
static uint32_t GA_LIVE_STUDIO[GA_MAX_CORES];
static int GA_LIVE_STUDIO_N;
static int ga_studio_registered_locked(uint32_t studio) {  // GA_MU held
    for (int i = 0; i < GA_LIVE_STUDIO_N; i++) if (GA_LIVE_STUDIO[i] == studio) return 1;
    return 0;
}
static int ga_register_studio_locked(uint32_t studio) {  // GA_MU held; 0 ok, -1 exhausted
    if (!studio || ga_studio_registered_locked(studio)) return 0;
    if (GA_LIVE_STUDIO_N >= GA_MAX_CORES) return -1;
    GA_LIVE_STUDIO[GA_LIVE_STUDIO_N++] = studio;
    return 0;
}
static void ga_unregister_studio_locked(uint32_t studio) {  // GA_MU held
    for (int i = 0; i < GA_LIVE_STUDIO_N; i++) if (GA_LIVE_STUDIO[i] == studio) {
        memmove(&GA_LIVE_STUDIO[i], &GA_LIVE_STUDIO[i + 1], (GA_LIVE_STUDIO_N - i - 1) * sizeof GA_LIVE_STUDIO[0]); GA_LIVE_STUDIO_N--; break;
    }
}
static int ga_studio_is_registered(uint32_t studio) {
    pthread_mutex_lock(&GA_MU);
    int r = ga_studio_registered_locked(studio);
    pthread_mutex_unlock(&GA_MU);
    return r;
}
static void ga_clear_studio_dead(uint32_t studio) {
    pthread_mutex_lock(&GA_MU);
    for (int i = 0; i < GA_DEAD_N; i++) if (GA_DEAD_STUDIO[i] == studio) {
        memmove(&GA_DEAD_STUDIO[i], &GA_DEAD_STUDIO[i + 1], (GA_DEAD_N - i - 1) * sizeof GA_DEAD_STUDIO[0]); GA_DEAD_N--; break;
    }
    pthread_mutex_unlock(&GA_MU);
}
static uint32_t ga_gen_locked(uint32_t core) {
    for (int i = 0; i < GA_GEN_N; i++) if (GA_GEN[i].core == core) return GA_GEN[i].gen;
    return 0;
}
static int ga_gen_bump_locked(uint32_t core) {  // 0 ok, -1 table full (new core)
    for (int i = 0; i < GA_GEN_N; i++) if (GA_GEN[i].core == core) { GA_GEN[i].gen++; return 0; }
    if (GA_GEN_N >= GA_MAX_CORES) return -1;
    GA_GEN[GA_GEN_N].core = core; GA_GEN[GA_GEN_N].gen = 1; GA_GEN_N++;
    return 0;
}
static uint32_t ga_gen_of(uint32_t core) {
    pthread_mutex_lock(&GA_MU);
    uint32_t g = ga_gen_locked(core);
    pthread_mutex_unlock(&GA_MU);
    return g;
}
static uint32_t ga_core_for_studio_locked(uint32_t studio) {
    for (int i = 0; i < GA_MAP_N; i++) if (GA_MAP[i].studio == studio) return GA_MAP[i].core;
    return 0;
}
static uint32_t ga_selected_handle(uint32_t core) {
    pthread_mutex_lock(&GA_MU);
    uint32_t h = 0;
    for (int i = 0; i < GA_SEL_N; i++) if (GA_SEL[i].core == core) { h = GA_SEL[i].handle; break; }
    pthread_mutex_unlock(&GA_MU);
    return h;
}
/* Cont38 checked mark: succeeds only if gen still equals gen_before
 * (no release/recreate/competing mark raced the guest calls). */
static int ga_mark_selected_checked(uint32_t core, uint32_t handle, uint32_t gen_before) {
    pthread_mutex_lock(&GA_MU);
    int ok = 0;
    if (ga_gen_locked(core) == gen_before) {
        for (int i = 0; i < GA_SEL_N; i++) if (GA_SEL[i].core == core) { GA_SEL[i].handle = handle; ok = 1; break; }
        if (!ok && GA_SEL_N < GA_MAX_CORES) { GA_SEL[GA_SEL_N].core = core; GA_SEL[GA_SEL_N].handle = handle; GA_SEL_N++; ok = 1; }
        if (ok && ga_gen_bump_locked(core)) ok = 0;  // contention bookkeeping failed: do not claim success
    }
    pthread_mutex_unlock(&GA_MU);
    return ok;
}
static uint32_t ga_core_for_studio(uint32_t studio) {
    pthread_mutex_lock(&GA_MU);
    uint32_t c = ga_core_for_studio_locked(studio);
    pthread_mutex_unlock(&GA_MU);
    return c;
}
/* Cont41: returns 0 recorded, -1 exhausted (map or live table full).
 * Callers must fail closed on -1 — never silently stop recording. */
/* Cont43: ATOMIC remember/remap. ALL capacities (map slot, live-core
 * slot, live-studio slot) are pre-checked BEFORE any mutation; on
 * failure the state is byte-identical (old mapping/selection intact).
 * On a remap the OLD core is tombstoned AND its GA_SEL handle removed
 * in the same locked section, so a later recapture of the same VA can
 * never reuse the stale handle (reapply selects fresh or fails). */
static int ga_remember_core(uint32_t studio, uint32_t core) {
    if (!studio || !core) return -1;
    pthread_mutex_lock(&GA_MU);
    int found = 0, livefound = 0;
    uint32_t oldcore = 0;
    for (int i = 0; i < GA_MAP_N; i++) if (GA_MAP[i].studio == studio) { found = 1; oldcore = GA_MAP[i].core; break; }
    for (int i = 0; i < GA_LIVE_N; i++) if (GA_LIVE[i].core == core) { livefound = 1; break; }
    int regfound = ga_studio_registered_locked(studio);
    int ok = (found || GA_MAP_N < GA_MAX_CORES) && (livefound || GA_LIVE_N < GA_MAX_CORES) &&
             (regfound || GA_LIVE_STUDIO_N < GA_MAX_CORES);
    if (!ok) {  // pre-check failed: NO mutation (byte-identical state)
        pthread_mutex_unlock(&GA_MU);
        fprintf(stderr, "[lift-ga] remember EXHAUSTED studio=%#x core=%#x (table full; state untouched, fail closed)\n", studio, core);
        return -1;
    }
    if (found && oldcore != core) {  // remap: invalidate old core completely
        (void)ga_gen_bump_locked(oldcore);
        ga_set_live_locked(oldcore, 0);
        for (int i = 0; i < GA_SEL_N; i++) if (GA_SEL[i].core == oldcore) {
            memmove(&GA_SEL[i], &GA_SEL[i + 1], (GA_SEL_N - i - 1) * sizeof GA_SEL[0]); GA_SEL_N--; break;
        }
        fprintf(stderr, "[lift-ga] core REMAP studio=%#x old=%#x tombstoned+handle cleared -> new=%#x\n", studio, oldcore, core);
    }
    if (!found) { GA_MAP[GA_MAP_N].studio = studio; GA_MAP[GA_MAP_N].core = core; GA_MAP_N++; }
    // (found slot updated by fixup scan below)
    // fixup: write into the found slot (search again; GA_MU still held)
    for (int i = 0; i < GA_MAP_N; i++) if (GA_MAP[i].studio == studio) { GA_MAP[i].core = core; break; }
    ga_set_live_locked(core, 1);  // captured core is live
    (void)ga_register_studio_locked(studio);  // capacity pre-checked above
    pthread_mutex_unlock(&GA_MU);
    return 0;
}
/* Cont35: invalidate selection state on studio release/recreate so a
 * recycled studio/core VA can never alias a stale "selected" entry. */
/* Cont39/41: selection TRANSACTION lock. Held across each select/reapply
 * guest-call sequence (and, cont40+, across guest Initialize); the
 * release wrapper and public ga_forget take the same lock, so release
 * serializes after any in-flight transaction. Gen is revalidated BEFORE
 * each guest call as well. Same-thread reentry is detected via the
 * owner atomic and fails closed (never deadlocks). */
static pthread_mutex_t GA_TX_MU = PTHREAD_MUTEX_INITIALIZER;
static _Atomic pthread_t GA_TX_OWNER;
static _Atomic int GA_TX_HELD;
static int ga_tx_begin(void) {  // 0 ok, -1 same-thread reentry
    pthread_t self = pthread_self();
    if (atomic_load_explicit(&GA_TX_HELD, memory_order_seq_cst) &&
        atomic_load_explicit(&GA_TX_OWNER, memory_order_seq_cst) == self) return -1;
    pthread_mutex_lock(&GA_TX_MU);
    atomic_store_explicit(&GA_TX_OWNER, self, memory_order_seq_cst);
    atomic_store_explicit(&GA_TX_HELD, 1, memory_order_seq_cst);
    return 0;
}
static void ga_tx_end(void) {
    atomic_store_explicit(&GA_TX_HELD, 0, memory_order_seq_cst);
    atomic_store_explicit(&GA_TX_OWNER, (pthread_t)0, memory_order_seq_cst);
    pthread_mutex_unlock(&GA_TX_MU);
}
static int ga_forget_locked(uint32_t studio, uint32_t core) {  // TX held by caller; 0 ok, -1 gen bookkeeping failed
    pthread_mutex_lock(&GA_MU);
    if (!core && studio) core = ga_core_for_studio_locked(studio);
    if (studio) for (int i = 0; i < GA_MAP_N; i++) if (GA_MAP[i].studio == studio) {
        memmove(&GA_MAP[i], &GA_MAP[i + 1], (GA_MAP_N - i - 1) * sizeof GA_MAP[0]); GA_MAP_N--; break;
    }
    if (core) for (int i = 0; i < GA_SEL_N; i++) if (GA_SEL[i].core == core) {
        memmove(&GA_SEL[i], &GA_SEL[i + 1], (GA_SEL_N - i - 1) * sizeof GA_SEL[0]); GA_SEL_N--; break;
    }
    int rc = 0;
    if (core) {  // cont38+40+41: invalidate transactions + tombstone (absent-live also fails closed)
        if (ga_gen_bump_locked(core)) rc = -1;
        ga_set_live_locked(core, 0);
    }
    if (studio) ga_unregister_studio_locked(studio);  // cont43: released studio leaves the live registry
    pthread_mutex_unlock(&GA_MU);
    return rc;
}
__attribute__((unused)) static int ga_forget(uint32_t studio, uint32_t core) {  // cont56: probe-path helper, no game-path caller (kept for lift-tree parity)
    if (ga_tx_begin()) {  // cont39: same-thread reentry — fail closed honestly, do not deadlock/forget mid-transaction
        fprintf(stderr, "[lift-ga] ga_forget REENTRY on same thread (fail-closed, state untouched)\n");
        return -1;
    }
    int rc = ga_forget_locked(studio, core);
    ga_tx_end();
    return rc;
}
/* Validate a wrapped/export target before any call_guest: must be a
 * nonzero pointer inside the lifted fmod core or fmodstudio module
 * window (2 MiB each; module SizeOfImage is below that). */
static int ga_in_modules(uint32_t fn) {
    uint32_t fb = rt_module_base("fmod.dll");
    if (fb && fn >= fb && fn < fb + 0x200000u) return 1;
    uint32_t sb = rt_module_base("fmodstudio.dll");
    if (sb && fn >= sb && fn < sb + 0x200000u) return 1;
    return 0;
}
static int ga_valid_target(int idx) { return ga_in_modules(GA_TARGET[idx]); }
/* Cont40: locked variants assume GA TX held (by public wrapper or the
 * Initialize wrapper). Live tombstone is checked FIRST, before the gen
 * snapshot and before ANY guest call. */
static int ga_select_locked(CPU *c, uint32_t core) {
    if (!core) return 31;
    if (!ga_live_ok(core)) {
        fprintf(stderr, "[lift-ga] select FAIL-CLOSED: core %#x is tombstoned (released/stale)\n", core);
        return 31;
    }
    uint32_t desc = lift_null_descriptor();
    if (!desc) return 31;
    uint32_t fn_reg = rt_export(0x18300000, "FMOD_System_RegisterOutput");
    uint32_t fn_set = rt_export(0x18300000, "FMOD_System_SetOutputByPlugin");
    if (!ga_in_modules(fn_reg) || !ga_in_modules(fn_set)) return 31;
    int out_rc = 31;
    uint32_t gen_before = ga_gen_of(core);
    uint32_t hslot = heap_calloc(1, 4);  // per-call scratch (zeroed: no stale-handle false pass)
    if (!hslot) return out_rc;
    if (ga_gen_of(core) != gen_before) { heap_free(hslot); return out_rc; }  // revalidate BEFORE RegisterOutput
    uint32_t rc = call_guest(c, fn_reg, 3, (uint32_t[]){core, desc, hslot});
    uint32_t handle = rd32(hslot);
    heap_free(hslot);
    fprintf(stderr, "[lift-ga] RegisterOutput(null) rc=%#x handle=%#x\n", rc, handle);
    if (rc) return (int)rc;
    if (!handle) return out_rc;  // zero handle readback: fail closed, do not select
    if (ga_gen_of(core) != gen_before) {  // revalidate BEFORE SetOutputByPlugin
        fprintf(stderr, "[lift-ga] selection GEN-MISMATCH pre-SetOutputByPlugin core=%#x (fail closed, no guest call)\n", core);
        return out_rc;
    }
    rc = call_guest(c, fn_set, 2, (uint32_t[]){core, handle});
    fprintf(stderr, "[lift-ga] SetOutputByPlugin(null) rc=%#x handle=%#x\n", rc, handle);
    if (rc) return (int)rc;
    if (!ga_mark_selected_checked(core, handle, gen_before)) {
        fprintf(stderr, "[lift-ga] selection GEN-MISMATCH core=%#x (release/recreate/competing mark raced; fail closed)\n", core);
        return out_rc;
    }
    return 0;
}
__attribute__((unused)) static int ga_select_null_plugin(CPU *c, uint32_t core) {  // cont56: probe-path helper, no game-path caller
    if (ga_tx_begin()) {  // cont39: same-thread reentry during a transaction fails closed
        fprintf(stderr, "[lift-ga] select REENTRY on same thread core=%#x (fail closed)\n", core);
        return 31;
    }
    int rc = ga_select_locked(c, core);
    ga_tx_end();
    return rc;
}
static int ga_reapply_locked(CPU *c, uint32_t core) {
    if (!core || !ga_live_ok(core)) return 31;  // cont40: tombstone checked before any guest call
    uint32_t handle = ga_selected_handle(core);
    if (!handle) return ga_select_locked(c, core);
    uint32_t gen_before = ga_gen_of(core);
    uint32_t fn_set = rt_export(0x18300000, "FMOD_System_SetOutputByPlugin");
    if (!ga_in_modules(fn_set)) return 31;
    if (ga_gen_of(core) != gen_before || ga_selected_handle(core) != handle) return 31;  // revalidate BEFORE guest call
    uint32_t rc = call_guest(c, fn_set, 2, (uint32_t[]){core, handle});
    if (rc) { fprintf(stderr, "[lift-ga] re-apply SetOutputByPlugin FAILED rc=%#x core=%#x handle=%#x\n", rc, core, handle); return (int)rc; }
    if (ga_gen_of(core) != gen_before || ga_selected_handle(core) != handle) {
        fprintf(stderr, "[lift-ga] re-apply GEN-MISMATCH core=%#x (state changed during guest call; fail closed)\n", core);
        return 31;
    }
    return 0;
}
static int ga_reapply_null_plugin(CPU *c, uint32_t core) {
    if (ga_tx_begin()) {  // cont39 reentry: fail closed
        fprintf(stderr, "[lift-ga] re-apply REENTRY on same thread core=%#x (fail closed)\n", core);
        return 31;
    }
    int rc = ga_reapply_locked(c, core);
    ga_tx_end();
    return rc;
}
/* ---- Cont36: gated AUHAL selection for the GAME path (prepared, held) ----
 * Opt-in composition (cleanest reuse of probe semantics, documented):
 * NOITAFORGE_AUDIO_MODE=lifted-fmod (routing, cont33) AND
 * NOITAFORGE_LIFT_OUTPUT=m4b-auhal (stage/backend gate, probe M4b) AND
 * an explicit device selector (NOITAFORGE_LIFT_AUHAL_DEVICE_UID or
 * _DEVICE_ID) AND NOITAFORGE_LIFT_SUPERVISOR_DEADLINE_S in [5,300]
 * (alarm() armed, mirroring the probe gate). Optional
 * NOITAFORGE_LIFT_AUHAL_SESSION_CAP_S in [1,300], default 60 (game
 * diagnostic hard cap; probe stays 5). Ordering: prepare() opens the
 * backend on the HOST main thread BEFORE rt_bind_imports/DllMain/guest
 * entry (stage attestation ready long before the plugin start callback
 * initializes the stage during guest Initialize); the device STARTS
 * inside the Initialize wrapper only after guest Initialize succeeds.
 * ANY failure aborts fail-closed with a RESULT verdict naming the
 * output that actually ran — never a silent null/HLE fallback. With
 * NOITAFORGE_LIFT_OUTPUT unset the path is exactly cont33-35 null. */
static LiftAuhalBackend *GA_BE;
static int GA_AUHAL_REQ;
static int GA_LIFTED_ENABLED;  // cont55: lift_game_audio_enable() ran (null RESULT gate; 0 = default-off no-op)
static uint32_t GA_AUHAL_CAP_S;
static uint64_t GA_START_NS;  // cont38: monotonic session start (watchdog classification)
static void ga_auhal_atexit(void);  // cont36: verdict on CRT-exit path (guest quit bypasses post-entry)
int lift_game_auhal_prepare(void) {
    if (!lift_gain_valid()) {  // cont78: fail-closed gain gate (covers null + AUHAL lifted paths; called only when lifted_active)
        fprintf(stderr, "[lift-ga] RESULT output=none auhal=fail-closed stage=gain reason=invalid-gain value='%s' (NOITAFORGE_LIFT_AUHAL_GAIN_DB_MILLI must be an integer milli-dB in [-24000, 0]; no device opened/started, guest entry aborted)\n",
                lift_gain_env_value());
        return -1;
    }
    /* Cont81 production AUHAL (soft path): default output device resolved
     * internally, NO supervisor/session-cap requirements (uncapped),
     * gain default -6000 milli-dB (env override still validated above).
     * Fail-closed with honest verdict naming the device stage; the
     * explicit diagnostic contract below (OUTPUT=m4b-auhal + UID +
     * supervisor + cap) is unchanged. */
    if (lift_production_mode()) {
        LiftAuhalBackendInfo info;
        memset(&info, 0, sizeof info);
        LiftAuhalBackend *be = lift_auhal_backend_open_default(lift_null_auhal_stage(), &info);
        if (!be) {
            fprintf(stderr, "[lift-ga] RESULT output=none auhal=fail-closed stage=open-device open_status=%#x output=device (production default-device open failed; no fallback to null/HLE; guest entry aborted)\n",
                    (unsigned)info.open_status);
            return -1;
        }
        if (lift_auhal_backend_set_session_cap(be, 0)) {  // uncapped production
            fprintf(stderr, "[lift-ga] RESULT output=none auhal=fail-closed stage=cap output=device (production uncapped configure failed; guest entry aborted)\n");
            return -1;
        }
        lift_null_set_auhal_backend_ok(1);
        lift_null_set_auhal_backend(be);
        GA_BE = be; GA_AUHAL_REQ = 1; GA_AUHAL_CAP_S = 0;
        atexit(ga_auhal_atexit);
        fprintf(stderr, "[lift-ga] AUHAL backend OPEN (not started) device_id=%u name=\"%s\" uid=\"%s\" format=48000/2/float32 gain_db=%.3f session_cap_s=0 mode=production-default-device output=device (uncapped; starts after guest Initialize)\n",
                info.device_id, info.device_name, info.device_uid, lift_gain_db_milli() / 1000.0);
        return 1;
    }
    const char *out = getenv("NOITAFORGE_LIFT_OUTPUT");
    if (!out) return 0;  // null path unchanged
    if (strcmp(out, "m4b-auhal")) {
        fprintf(stderr, "[lift-ga] RESULT output=none auhal=fail-closed reason=unknown-output value=%s (no fallback; guest entry aborted)\n", out);
        return -1;
    }
    const char *uid = getenv("NOITAFORGE_LIFT_AUHAL_DEVICE_UID");
    const char *id_env = getenv("NOITAFORGE_LIFT_AUHAL_DEVICE_ID");
    uint32_t devid = id_env ? (uint32_t)strtoul(id_env, NULL, 0) : 0;
    int sel_ok = (uid && *uid) || devid != 0;
    const char *sup_env = getenv("NOITAFORGE_LIFT_SUPERVISOR_DEADLINE_S");
    long sup_s = sup_env ? strtol(sup_env, NULL, 10) : 0;
    int sup_ok = sup_env && *sup_env && sup_s >= 5 && sup_s <= 300;
    const char *cap_env = getenv("NOITAFORGE_LIFT_AUHAL_SESSION_CAP_S");
    long cap_s = 60;
    int cap_ok = 1;
    if (cap_env && *cap_env) { cap_s = strtol(cap_env, NULL, 10); cap_ok = cap_s >= 1 && cap_s <= 300; }
    if (!sel_ok || !sup_ok || !cap_ok) {
        fprintf(stderr, "[lift-ga] RESULT output=none auhal=fail-closed stage=gate sel_ok=%d sup_ok=%d cap_ok=%d (need DEVICE_UID/ID + SUPERVISOR_DEADLINE_S in [5,300] + SESSION_CAP_S in [1,300] default 60; NO device queried, NO fallback)\n",
                sel_ok, sup_ok, cap_ok);
        return -1;
    }
    alarm((unsigned)sup_s);  // supervisor-enforced process bound (mirrors probe M4b gate)
    LiftAuhalBackendInfo info;
    memset(&info, 0, sizeof info);
    LiftAuhalBackend *be = lift_auhal_backend_open(lift_null_auhal_stage(),
                                                  (uid && *uid) ? uid : NULL, devid, &info);
    if (!be) {
        fprintf(stderr, "[lift-ga] RESULT output=none auhal=fail-closed stage=open open_status=%#x (no fallback to null/HLE; guest entry aborted)\n",
                (unsigned)info.open_status);
        return -1;
    }
    if (lift_auhal_backend_set_session_cap(be, (uint32_t)cap_s)) {
        fprintf(stderr, "[lift-ga] RESULT output=none auhal=fail-closed stage=cap cap_s=%ld\n", cap_s);
        return -1;
    }
    lift_null_set_auhal_backend_ok(1);
    lift_null_set_auhal_backend(be);
    GA_BE = be; GA_AUHAL_REQ = 1; GA_AUHAL_CAP_S = (uint32_t)cap_s;
    atexit(ga_auhal_atexit);  // guest quit exits via CRT exit() inside guest code, bypassing post-entry finish
    fprintf(stderr, "[lift-ga] AUHAL backend OPEN (not started) device_id=%u name=\"%s\" uid=\"%s\" format=48000/2/float32 gain_db=%.3f session_cap_s=%ld supervisor_alarm_s=%ld (starts after guest Initialize)\n",
            info.device_id, info.device_name, info.device_uid, lift_gain_db_milli() / 1000.0, cap_s, sup_s);
    return 1;
}
/* Cont37 Terra-S3: bounded abort (probe-style) — hard mute, disable,
 * honest RESULT fields, CHECKED evidence flush, counts flush, _exit(4)
 * with NO further guest work. Never returns. */
static void ga_auhal_bounded_abort(const char *stage) {
    if (GA_BE) lift_auhal_backend_hard_mute(GA_BE);
    lift_null_auhal_disable();
    LiftAuhalBackendStats bs;
    memset(&bs, 0, sizeof bs);
    if (GA_BE) lift_auhal_backend_stats(GA_BE, &bs);
    fprintf(stderr, "[lift-ga] RESULT output=auhal-failed auhal=fail-closed stage=%s start_stalled=%u watchdog_fired=%u hard_mute=%u stop_confirmed=%u cb_frames=%llu drained_req=%llu ring_consumed=%llu fault=%u (bounded abort, NO further guest work)\n",
            stage, bs.start_stalled, bs.watchdog_fired, bs.hard_mute, bs.stop_confirmed,
            (unsigned long long)bs.cb_frames, (unsigned long long)bs.drained,
            (unsigned long long)bs.ring_consumed, bs.fault);
    int frc = fflush(stderr);
    int ferr = ferror(stderr) ? 1 : 0;
    int crc = rt_flush_counts();
    fprintf(stderr, "[lift-ga] abort evidence flush fflush_rc=%d stderr_error=%d counts_rc=%d (state retained; bounded _exit(4))\n", frc, ferr, crc);
    fflush(stderr);
    _exit(4);
}
static int ga_auhal_start_if_requested(void) {
    if (!GA_AUHAL_REQ || !GA_BE) return 0;
    /* Cont37: stage-valid + fault-clear + PRIME read before start. */
    if (!np_stage_ok() || lift_null_auhal_fault()) {
        fprintf(stderr, "[lift-ga] AUHAL start REFUSED: stage_ok=%d fault=%u (prime gate)\n",
                np_stage_ok(), lift_null_auhal_fault());
        ga_auhal_bounded_abort("stage-gate");
        return -1;  // unreachable (abort _exits)
    }
    if (!lift_null_coordinator_read_ms(3000) || lift_null_auhal_fault()) {
        fprintf(stderr, "[lift-ga] AUHAL start REFUSED: prime read failed fault=%u\n", lift_null_auhal_fault());
        ga_auhal_bounded_abort("prime");
        return -1;
    }
    int rc = lift_auhal_backend_start(GA_BE);
    if (rc) ga_auhal_bounded_abort("start");  // stalled/failed start: bounded abort, no guest return
    GA_START_NS = np_now_ns();
    fprintf(stderr, "[lift-ga] AUHAL backend STARTED session_cap_s=%u gain_db=%.3f cap_enforced=watchdog-deadline+callback-frame-budget\n", GA_AUHAL_CAP_S, lift_gain_db_milli() / 1000.0);
    nf_audio_lifted_endpoint_ready();  // cont56 AUHAL endpoint: backend started -> status id3 ready
    return 0;
}
/* NOTE on calling convention (disasm-verified at noita.exe call sites
 * 0x47a6ed/0x47a807/0x47a838): these FMOD C++ methods are invoked
 * STDCALL-style with explicit `this` as the FIRST STACK ARGUMENT (the
 * mangled exports are stdcall thunks over the C API), ECX unused.
 * Wrappers therefore forward as plain stdcall with ARG(0)=this.
 * Cont34: the cont33 scalar-fallback forcing (writing FMOD's feature
 * global at wrapper boundaries) is REMOVED — it raced FMOD's own
 * detection writers in-flight. The lifter now implements the EVEX
 * opmask path (>=6) directly, which is the durable fix. */
HOST_STDCALL(liftgameaudio, FMOD_Studio_System_Create, 8) {  // static: (studio**, flags); TRANSACTIONAL under TX (cont41)
    if (!ARG(0) || !ga_valid_target(GA_CREATE)) return ret_i32(c, 31);
    if (ga_tx_begin()) {  // reentry during a transaction: fail closed BEFORE any guest call
        fprintf(stderr, "[lift-ga] create REENTRY on same thread (fail closed, no guest call)\n");
        return ret_i32(c, 31);
    }
    uint32_t rc = call_guest(c, GA_TARGET[GA_CREATE], 2, (uint32_t[]){ARG(0), ARG(1)});
    fprintf(stderr, "[lift-ga] Studio::System::create -> guest rc=%#x\n", rc);
    if (!rc) {
        uint32_t nstudio = rd32(ARG(0));
        if (ga_forget_locked(nstudio, 0)) {  // invalidation failure must fail closed (no tombstone clear)
            fprintf(stderr, "[lift-ga] create FAIL-CLOSED: forget/recreate invalidation failed studio=%#x\n", nstudio);
            ga_tx_end();
            return ret_i32(c, 31);
        }
        ga_clear_studio_dead(nstudio);  // recreated VA starts untombstoned (only after successful forget)
        pthread_mutex_lock(&GA_MU);
        int reg_rc = ga_register_studio_locked(nstudio);  // cont43: validated live registry (Create registers on success)
        pthread_mutex_unlock(&GA_MU);
        if (reg_rc) {
            fprintf(stderr, "[lift-ga] create FAIL-CLOSED: live-studio registry exhausted studio=%#x\n", nstudio);
            ga_tx_end();
            return ret_i32(c, 31);
        }
        pthread_mutex_lock(&GA_MU); ga_initdone_clear_locked(nstudio); pthread_mutex_unlock(&GA_MU);  // cont42: fresh VA may Initialize once
    }
    ga_tx_end();
    ret_i32(c, rc);
}
HOST_STDCALL(liftgameaudio, FMOD_Studio_System_Release, 4) {  // (studio): TX-serialized forward, then invalidate (cont39)
    if (!ga_valid_target(GA_RELEASE)) return ret_i32(c, 31);
    uint32_t studio = ARG(0);
    if (!studio) return ret_i32(c, 31);  // cont42 audit: null studio never reaches guest
    if (ga_tx_begin()) {  // same-thread reentry mid-transaction: fail closed, NO guest call on a dying generation
        fprintf(stderr, "[lift-ga] release REENTRY on same thread studio=%#x (fail closed, no guest call)\n", studio);
        return ret_i32(c, 31);
    }
    if (ga_studio_is_dead(studio)) {  // cont42: duplicate release rejected BEFORE guest call (no double-free into guest)
        fprintf(stderr, "[lift-ga] release FAIL-CLOSED: studio %#x already released (duplicate; no guest call)\n", studio);
        ga_tx_end();
        return ret_i32(c, 31);
    }
    if (!ga_studio_is_registered(studio)) {  // cont43: unknown studio (never Create/capture-registered) rejected pre-call
        fprintf(stderr, "[lift-ga] release FAIL-CLOSED: studio %#x not in live registry (unknown; no guest call)\n", studio);
        ga_tx_end();
        return ret_i32(c, 31);
    }
    if (!ga_studio_dead_reservable(studio)) {  // cont41: tombstone table exhausted -> fail closed BEFORE guest call
        fprintf(stderr, "[lift-ga] release FAIL-CLOSED: studio tombstone table exhausted studio=%#x (no guest call)\n", studio);
        ga_tx_end();
        return ret_i32(c, 31);
    }
    uint32_t rc = call_guest(c, GA_TARGET[GA_RELEASE], 1, (uint32_t[]){studio});
    if (!rc) {
        ga_forget_locked(studio, 0);
        pthread_mutex_lock(&GA_MU); (void)ga_mark_studio_dead_locked(studio); ga_initdone_clear_locked(studio); pthread_mutex_unlock(&GA_MU);  // cont40+42 tombstones
        __atomic_store_n(&NP.group_va, 0, __ATOMIC_RELEASE);
        fprintf(stderr, "[lift-ga] Studio::System::release rc=0 (selection state invalidated)\n");
    } else {
        fprintf(stderr, "[lift-ga] Studio::System::release -> guest rc=%#x\n", rc);
    }
    ga_tx_end();
    ret_i32(c, rc);
}
HOST_STDCALL(liftgameaudio, FMOD_Studio_System_GetCoreSystem, 8) {  // (studio, core**): TX-held, tombstone-checked (cont40)
    if (!ARG(1) || !ARG(0) || !ga_valid_target(GA_GETCORE)) return ret_i32(c, 31);  // cont42 audit: null studio never reaches guest
    if (ga_tx_begin()) {
        fprintf(stderr, "[lift-ga] getCoreSystem REENTRY on same thread (fail closed, no guest call)\n");
        return ret_i32(c, 31);
    }
    if (ga_studio_is_dead(ARG(0))) {
        fprintf(stderr, "[lift-ga] getCoreSystem FAIL-CLOSED: studio %#x tombstoned (released)\n", ARG(0));
        ga_tx_end();
        return ret_i32(c, 31);
    }
    if (!ga_studio_is_registered(ARG(0))) {  // cont43 uniform registry check (Create-registered studios pass)
        fprintf(stderr, "[lift-ga] getCoreSystem FAIL-CLOSED: studio %#x not in live registry (unknown; no guest call)\n", ARG(0));
        ga_tx_end();
        return ret_i32(c, 31);
    }
    uint32_t rc = call_guest(c, GA_TARGET[GA_GETCORE], 2, (uint32_t[]){ARG(0), ARG(1)});
    uint32_t core = rc ? 0 : rd32(ARG(1));
    if (!rc && core && ga_remember_core(ARG(0), core)) {  // cont41: exhaustion fails closed (never silently stop recording)
        fprintf(stderr, "[lift-ga] getCoreSystem FAIL-CLOSED: lifecycle table exhausted studio=%#x core=%#x\n", ARG(0), core);
        ga_tx_end();
        return ret_i32(c, 31);
    }
    ga_tx_end();
    fprintf(stderr, "[lift-ga] getCoreSystem -> guest rc=%#x core=%#x (studio=%#x out=%#x)\n", rc, core, ARG(0), ARG(1));
    ret_i32(c, rc);
}
/* Cont47 overlap contract evidence (vendored FMOD 2.01 headers,
 * fmod_api/inc): FMOD_INIT_THREAD_UNSAFE (fmod_common.h:97) is an OPT-OUT
 * flag — thread-safe operation is the default contract, and the game's
 * Initialize flags (0x00020105) do not set it. Distinct thread types
 * FMOD_THREAD_PRIORITY_MIXER vs _STUDIO_UPDATE (fmod_common.h:198,206)
 * confirm mixer/Studio_Update concurrency by design. Empirical: zero
 * guard/rc corruption across millions of overlapped frames (cont45/46
 * runs). Classification: upd_overlaps REPORTED not failed; read-read
 * overlaps + owner_conflicts remain verdict failures. */
HOST_STDCALL(liftgameaudio, FMOD_Studio_System_Update, 4) {  // (studio): full-boundary overlap bracket (cont46; NO TX — per-frame, must not serialize with selection)
    if (!ARG(0) || !ga_valid_target(GA_UPDATE)) return ret_i32(c, 31);
    lift_null_update_enter();
    uint32_t rc = call_guest(c, GA_TARGET[GA_UPDATE], 1, (uint32_t[]){ARG(0)});
    lift_null_update_exit();
    ret_i32(c, rc);
}
HOST_STDCALL(liftgameaudio, FMOD_System_SetOutput, 8) {  // (core, type): NEVER forwards the built-in output
    uint32_t core = ARG(0);
    if (!core) return ret_i32(c, 31);
    int rc = ga_reapply_null_plugin(c, core);
    fprintf(stderr, "[lift-ga] setOutput(type=%u) REDIRECTED to null plugin (re-apply) rc=%d core=%#x\n",
            ARG(1), rc, core);
    return ret_i32(c, (uint32_t)rc);
}
HOST_STDCALL(liftgameaudio, FMOD_System_RegisterOutput, 12) {  // TX-held + live check (cont40 audit)
    if (!ga_valid_target(GA_REGOUT)) return ret_i32(c, 31);
    if (ga_tx_begin()) return ret_i32(c, 31);  // reentry: fail closed, no guest call
    if (!ARG(0) || !ga_live_ok(ARG(0))) { ga_tx_end(); return ret_i32(c, 31); }
    uint32_t rc = call_guest(c, GA_TARGET[GA_REGOUT], 3, (uint32_t[]){ARG(0), ARG(1), ARG(2)});
    ga_tx_end();
    fprintf(stderr, "[lift-ga] RegisterOutput(game) -> guest rc=%#x handle=%#x\n", rc, ARG(2) ? rd32(ARG(2)) : 0);
    ret_i32(c, rc);
}
HOST_STDCALL(liftgameaudio, FMOD_System_SetOutputByPlugin, 8) {  // NEVER forwards an arbitrary game handle (cont35 Terra-S3)
    uint32_t core = ARG(0);
    if (!core) return ret_i32(c, 31);
    int rc = ga_reapply_null_plugin(c, core);  // overrides with OUR handle (selects first if needed)
    fprintf(stderr, "[lift-ga] SetOutputByPlugin(game handle=%#x) OVERRIDDEN to null plugin rc=%d core=%#x\n",
            ARG(1), rc, core);
    return ret_i32(c, (uint32_t)rc);
}
HOST_STDCALL(liftgameaudio, FMOD_Studio_System_Initialize, 20) {  // (studio, maxch, studioflags, initflags, extra)
    /* Cont40: GA TX lock is HELD across the internal getCoreSystem (if
     * needed), the plugin selection, the guest Initialize call, and the
     * master-group capture. A concurrent release therefore serializes
     * either strictly before this wrapper (studio tombstone check below
     * fails closed before ANY guest call) or strictly after it (no
     * Initialize/select guest call can land on a released generation).
     * Same-thread reentry fails closed via ga_tx_begin detection.
     * The host AUHAL start runs AFTER tx_end (no core guest call). */
    uint32_t studio = ARG(0);
    if (!studio) return ret_i32(c, 31);
    if (ga_tx_begin()) {
        fprintf(stderr, "[lift-ga] Initialize REENTRY on same thread studio=%#x (fail closed, no guest call)\n", studio);
        return ret_i32(c, 31);
    }
    uint32_t rc = 31;
    if (ga_studio_is_dead(studio)) {
        fprintf(stderr, "[lift-ga] Initialize FAIL-CLOSED: studio %#x tombstoned (released; no guest call)\n", studio);
        goto init_out;
    }
    if (!ga_studio_is_registered(studio)) {  // cont43 uniform registry check
        fprintf(stderr, "[lift-ga] Initialize FAIL-CLOSED: studio %#x not in live registry (unknown; no guest call)\n", studio);
        goto init_out;
    }
    {  // cont42 audit: double-Initialize / init-table exhaustion fail closed BEFORE any guest call
        pthread_mutex_lock(&GA_MU);
        int present = 0;
        int chk = ga_initdone_check_locked(studio, &present);
        pthread_mutex_unlock(&GA_MU);
        if (chk) {
            fprintf(stderr, "[lift-ga] Initialize FAIL-CLOSED: init-tracking table exhausted studio=%#x (no guest call)\n", studio);
            goto init_out;
        }
        if (present) {
            fprintf(stderr, "[lift-ga] Initialize FAIL-CLOSED: studio %#x already initialized (double-Initialize rejected; no guest call)\n", studio);
            goto init_out;
        }
    }
    uint32_t core = ga_core_for_studio(studio);
    if (!core) {
        if (!ga_valid_target(GA_GETCORE)) {
            fprintf(stderr, "[lift-ga] Initialize FAIL-CLOSED: invalid getCoreSystem target\n");
            goto init_out;
        }
        uint32_t cslot = heap_calloc(1, 4);  // per-call scratch
        if (!cslot) goto init_out;
        uint32_t grc = call_guest(c, GA_TARGET[GA_GETCORE], 2, (uint32_t[]){studio, cslot});
        if (grc) {
            heap_free(cslot);
            fprintf(stderr, "[lift-ga] Initialize FAIL-CLOSED: getCoreSystem rc=%#x\n", grc);
            rc = grc;
            goto init_out;
        }
        core = rd32(cslot);
        heap_free(cslot);
        if (!core) {
            fprintf(stderr, "[lift-ga] Initialize FAIL-CLOSED: null core\n");
            goto init_out;
        }
        if (ga_remember_core(studio, core)) {
            fprintf(stderr, "[lift-ga] Initialize FAIL-CLOSED: lifecycle table exhausted studio=%#x core=%#x\n", studio, core);
            goto init_out;
        }
    }
    int src = ga_reapply_locked(c, core);
    if (src) {
        fprintf(stderr, "[lift-ga] Initialize FAIL-CLOSED: null plugin selection rc=%d core=%#x (guest Initialize NOT called)\n", src, core);
        rc = (uint32_t)src;
        goto init_out;
    }
    if (!ga_valid_target(GA_INIT)) {
        fprintf(stderr, "[lift-ga] Initialize FAIL-CLOSED: invalid initialize target\n");
        goto init_out;
    }
    rc = call_guest(c, GA_TARGET[GA_INIT], 5,
                    (uint32_t[]){ARG(0), ARG(1), ARG(2), ARG(3), ARG(4)});
    fprintf(stderr, "[lift-ga] Studio::System::initialize -> guest rc=%#x\n", rc);
    if (!rc) { pthread_mutex_lock(&GA_MU); ga_initdone_mark_locked(studio); pthread_mutex_unlock(&GA_MU); }  // cont42: mark before capture/start
    if (!rc) nf_audio_lifted_initialized();  // cont56: Initialize rc0 alone = NOT ready (endpoint pending)
    if (!rc && !GA_AUHAL_REQ) nf_audio_lifted_endpoint_ready();  // cont56 null endpoint: plugin bound at Initialize success
    if (!rc) {  // capture the master group so worker DSP-clock reads are real on the game path
        uint32_t fn_grp = rt_export(0x18300000, "FMOD_System_GetMasterChannelGroup");
        uint32_t gslot = heap_calloc(1, 4);  // per-call scratch
        if (gslot && ga_in_modules(fn_grp)) {
            uint32_t grc = call_guest(c, fn_grp, 2, (uint32_t[]){core, gslot});
            uint32_t grp = grc ? 0 : rd32(gslot);
            heap_free(gslot);
            if (grp) {
                lift_null_set_group(grp);
                fprintf(stderr, "[lift-ga] master group %#x captured for DSP clock (grc=%#x)\n", grp, grc);
            } else {
                fprintf(stderr, "[lift-ga] master group capture failed grc=%#x (DSP clock stays sentinel)\n", grc);
            }
        } else if (gslot) heap_free(gslot);
    }
    /* Cont41: TX is HELD until the AUHAL Start decision completes
     * (prime + backend_start bounded wait inside ga_auhal_start_*), so a
     * release after priming but before Start serializes strictly after
     * the start decision — the backend never starts against a session
     * released underneath it. Stalled-start abort _exits from inside. */
    if (!rc && ga_auhal_start_if_requested()) rc = 31;
init_out:
    ga_tx_end();
    ret_i32(c, rc);
}
static uint32_t lift_game_audio_intercept(uint32_t importer_base, const char *dll,
                                          const char *name, uint32_t resolved) {
    (void)dll;
    if (importer_base != 0x400000u) return 0;  // game exe only; HLE/native routing untouched otherwise
    int idx = -1;
    /* C++ mangled names as imported by noita.exe (pefile-verified): */
    if (!strcmp(name, "?create@System@Studio@FMOD@@SG?AW4FMOD_RESULT@@PAPAV123@I@Z")) idx = GA_CREATE;
    else if (!strcmp(name, "?getCoreSystem@System@Studio@FMOD@@QBG?AW4FMOD_RESULT@@PAPAV13@@Z")) idx = GA_GETCORE;
    else if (!strcmp(name, "?setOutput@System@FMOD@@QAG?AW4FMOD_RESULT@@W4FMOD_OUTPUTTYPE@@@Z")) idx = GA_SETOUT;
    else if (!strcmp(name, "?initialize@System@Studio@FMOD@@QAG?AW4FMOD_RESULT@@HIIPAX@Z")) idx = GA_INIT;
    else if (!strcmp(name, "?release@System@Studio@FMOD@@QAG?AW4FMOD_RESULT@@XZ")) idx = GA_RELEASE;
    else if (!strcmp(name, "?update@System@Studio@FMOD@@QAG?AW4FMOD_RESULT@@XZ")) idx = GA_UPDATE;
    /* C-name fallbacks (in case a future game build imports the C API): */
    else if (!strcmp(name, "FMOD_Studio_System_Create")) idx = GA_CREATE;
    else if (!strcmp(name, "FMOD_Studio_System_GetCoreSystem")) idx = GA_GETCORE;
    else if (!strcmp(name, "FMOD_System_SetOutput")) idx = GA_SETOUT;
    else if (!strcmp(name, "FMOD_Studio_System_Initialize")) idx = GA_INIT;
    else if (!strcmp(name, "FMOD_System_RegisterOutput")) idx = GA_REGOUT;
    else if (!strcmp(name, "FMOD_System_SetOutputByPlugin")) idx = GA_SETPLUGIN;
    else if (!strcmp(name, "FMOD_Studio_System_Release")) idx = GA_RELEASE;
    else if (!strcmp(name, "FMOD_Studio_System_Update")) idx = GA_UPDATE;
    if (idx < 0) return 0;
    GA_TARGET[idx] = resolved;
    fprintf(stderr, "[lift-ga] intercept %s -> wrapper (guest target %#x)\n", name, resolved);
    static const char *ga_wrap_names[GA_N] = {"FMOD_Studio_System_Create",
        "FMOD_Studio_System_GetCoreSystem", "FMOD_System_SetOutput",
        "FMOD_Studio_System_Initialize", "FMOD_System_RegisterOutput",
        "FMOD_System_SetOutputByPlugin", "FMOD_Studio_System_Release",
        "FMOD_Studio_System_Update"};
    return rt_thunk("liftgameaudio.dll", ga_wrap_names[idx]);
}
void lift_game_audio_enable(void) {
    NP.continuous = 1;  // worker pace-locks pulls to plugin update callbacks (legacy default)
    { const char *fr = getenv("NOITAFORGE_LIFT_FREERUN");  // cont45 env-gated free-run (null mode measurement)
      NP.freerun = fr && !strcmp(fr, "1");
      const char *fu = getenv("NOITAFORGE_LIFT_FREERUN_US");
      long q = fu ? strtol(fu, NULL, 10) : (NP.freerun ? 5000 : 0);  // cont45 measured: unbounded=141k reads/s@273%CPU; default quantum bounds null clock to ~48k/s
      NP.freerun_us = (uint32_t)(q < 0 ? 0 : q > 20000 ? 20000 : q); }
    { const char *hf = getenv("NOITAFORGE_LIFT_PCM_HASH_FRAMES");  // cont56 range-limited checksum protocol
      NP.pcm_hash_limit = !hf || !*hf ? -1 : (!strcmp(hf, "off") || !strcmp(hf, "0")) ? 0
                        : (int64_t)strtoll(hf, NULL, 10) > 0 ? (int64_t)strtoll(hf, NULL, 10) : 0;
      fprintf(stderr, "[lift-ga] PCM checksum tap limit=%lld (frames; -1=full, 0=off, >0=first-N; env NOITAFORGE_LIFT_PCM_HASH_FRAMES)\n",
              (long long)NP.pcm_hash_limit); }
    { const char *wm = getenv("NOITAFORGE_LIFT_AUHAL_HIGH_WATERMARK_FRAMES");  // cont61 experiment knob (default unchanged)
      long v = wm ? strtol(wm, NULL, 10) : 8192;
      NP.auhal_hi_wm = (uint32_t)(v < 256 ? 256 : v > 8192 ? 8192 : v);
      fprintf(stderr, "[lift-ga] AUHAL high watermark=%u frames (env NOITAFORGE_LIFT_AUHAL_HIGH_WATERMARK_FRAMES; default 8192 = capacity-bound)\n", NP.auhal_hi_wm); }
    __atomic_store_n(&NP.pcm_tap_fd, -1, __ATOMIC_RELEASE);  // cont63: fd default-off (NP is zero-init; 0 would be stdin)
    { const char *tf = getenv("NOITAFORGE_LIFT_PCM_TAP_FILE");  // cont61/63 env-gated WAV tap raw fd (off by default)
      if (tf && *tf) {
          int fd = open(tf, O_WRONLY | O_CREAT | O_TRUNC, 0644);
          __atomic_store_n(&NP.pcm_tap_fd, fd, __ATOMIC_RELEASE);
          if (fd >= 0) {
              unsigned char hdr[44] = {0};
              memcpy(hdr, "RIFF", 4); memcpy(hdr + 8, "WAVE", 4); memcpy(hdr + 12, "fmt ", 4);
              uint32_t v32; uint16_t v16;
              v32 = 16; memcpy(hdr + 16, &v32, 4);
              v16 = 3; memcpy(hdr + 20, &v16, 2);
              v16 = 2; memcpy(hdr + 22, &v16, 2);
              v32 = 48000; memcpy(hdr + 24, &v32, 4);
              v32 = 48000 * 2 * 4; memcpy(hdr + 28, &v32, 4);
              v16 = 2 * 4; memcpy(hdr + 32, &v16, 2);
              v16 = 32; memcpy(hdr + 34, &v16, 2);
              memcpy(hdr + 36, "data", 4);
              if (np_tap_write_loop(hdr, 44) != 44) __atomic_store_n(&NP.pcm_tap_err_a, 1, __ATOMIC_RELEASE);  // cont63 checked header write
              fprintf(stderr, "[lift-ga] PCM WAV tap ON file=%s format=float32-wav-48k-stereo postgain (env NOITAFORGE_LIFT_PCM_TAP_FILE)\n", tf);
          } else { __atomic_store_n(&NP.pcm_tap_err_a, 1, __ATOMIC_RELEASE); fprintf(stderr, "[lift-ga] PCM WAV tap open FAILED file=%s (tap error latched -> verdict 0x1000)\n", tf); }  // cont62/63
      } }
    rt_import_wrap_hook = lift_game_audio_intercept;
    GA_LIFTED_ENABLED = 1;
    atexit(ga_auhal_atexit);  // cont55: guest CRT-exit path still prints the null RESULT + joins worker (once-guarded in finish)
    fprintf(stderr, "[lift-ga] lifted-fmod game routing ENABLED capability=%s (null plugin, continuous worker (update-paced synthetic tickets by default; free-running when AUHAL stage live or NOITAFORGE_LIFT_FREERUN=1), not produced-frame proof; default off otherwise)\n",
            nf_lifted_fmod_capable_marker);
}

void lift_null_set_group(uint32_t group_va) { __atomic_store_n(&NP.group_va, group_va, __ATOMIC_RELEASE); }  // cont35: atomic publish (worker reads concurrently)

/* Cont36 game-path AUHAL finish: stop the backend after the guest entry
 * returns and print the honest RESULT verdict (which output actually
 * ran, confirmed-stop fields, cap enforcement). Null path: no-op. */
/* Cont59: sdl2-owned event maxima (dwell + fire sample age), weak so
 * test links without sdl2.c resolve via tools/gl_metal_stubs.c. */
__attribute__((weak)) uint64_t nf_input_max_dwell_ms(void);
__attribute__((weak)) uint64_t nf_input_max_sample_age_ms(void);
static uint64_t ga_input_max_dwell_ms(void) { return nf_input_max_dwell_ms ? nf_input_max_dwell_ms() : 0; }
static uint64_t ga_input_max_sample_age_ms(void) { return nf_input_max_sample_age_ms ? nf_input_max_sample_age_ms() : 0; }

/* Cont58: age of the newest completed DSP-clock sample at verdict time
 * (ms; -1 = no sample ever). The sampled-vs-actual distinction in sdl2
 * event logs pairs with this: verdict ages are sampled, event actual
 * stamps are pre-push captures. */
static long long ga_dsp_sample_age_ms(void) {
    uint64_t f = 0, t = 0;
    if (!lift_null_dsp_clock_snapshot(&f, &t)) return -1;
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts)) return -1;
    uint64_t now = (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
    return now >= t ? (long long)((now - t) / 1000000ull) : -1;
}
static _Atomic int GA_FINISHED;
static void ga_auhal_atexit(void) { if (lift_game_auhal_finish() < 0) _Exit(4); }  // cont37: propagate finish failure to exit code
int lift_game_auhal_finish(void) {
    if (!GA_AUHAL_REQ || !GA_BE) {
        /* Cont55 null-lifted RESULT (default-off: GA_LIFTED_ENABLED==0 keeps
         * this a silent no-op, integration behavior identical). */
        if (!GA_LIFTED_ENABLED) return 0;
        if (atomic_exchange_explicit(&GA_FINISHED, 1, memory_order_acq_rel)) return 0;
        int wrc = lift_null_worker_stop_join();
        int tap_rc = wrc ? -1 : ga_pcm_tap_close();  // cont62: unconfirmed join -> RETAIN fd (never close under running worker)
        if (wrc) __atomic_store_n(&NP.pcm_tap_err_a, 1, __ATOMIC_RELEASE);  // cont63 retained tap = latched failure
        LiftNullStats ns;
        lift_null_stats(&ns);
        unsigned reasons = 0;
        if (wrc) reasons |= 0x002;
        if (tap_rc || ns.pcm_tap_err) reasons |= 0x1000;  // cont62 tap failure/retention
        if (ns.guard_bad) reasons |= 0x020;
        if (ns.worker_rc_bad) reasons |= 0x040;
        if (ns.overlaps || ns.owner_conflicts) reasons |= 0x800;
        int crc = rt_flush_counts();
        if (crc) reasons |= 0x200;
        fprintf(stderr, "[lift-ga] RESULT output=null-lifted verdict=%s reasons=%#x worker_join_rc=%d guard_bad=%u worker_rc_bad=%llu overlaps=%llu upd_overlaps=%llu pcm_pub_checksum=%#llx pcm_pub_frames=%llu pcm_pub_hash_frames=%llu pcm_hash_limit=%lld dsp_sample_age_ms=%lld input_max_dwell_ms=%llu input_max_sample_age_ms=%llu pcm_tap_frames=%llu pcm_tap_dropped=%llu pcm_tap_err=%u gain_db=%.3f checksum=full-postgain-fnv1a64 counts_rc=%d (null output ran; no device opened)\n",
                reasons ? "fail" : "pass", reasons, wrc, ns.guard_bad,
                (unsigned long long)ns.worker_rc_bad,
                (unsigned long long)ns.overlaps, (unsigned long long)ns.upd_overlaps,
                (unsigned long long)ns.pcm_pub_checksum, (unsigned long long)ns.pcm_pub_frames,
                (unsigned long long)ns.pcm_pub_hash_frames, (long long)ns.pcm_hash_limit, ga_dsp_sample_age_ms(),
                (unsigned long long)ga_input_max_dwell_ms(), (unsigned long long)ga_input_max_sample_age_ms(),
                (unsigned long long)ns.pcm_tap_frames, (unsigned long long)ns.pcm_tap_dropped, ns.pcm_tap_err, lift_gain_db_milli() / 1000.0, crc);  // cont76 effective gain
        int frc = fflush(stderr);
        int ferr = ferror(stderr) ? 1 : 0;
        if (frc || ferr) reasons |= 0x400;
        return reasons ? -1 : 0;
    }
    if (atomic_exchange_explicit(&GA_FINISHED, 1, memory_order_acq_rel)) return 0;  // once (atexit vs post-entry)
    /* Cont38 teardown order (documented in verdict): backend-stop
     * (callback quiesce) > worker-join (+stage-stop inside join) >
     * counts-flush > verdict print. No detach happens after this on
     * the game path (process exit is the teardown). */
    int rc = lift_auhal_backend_stop(GA_BE);
    int wrc = lift_null_worker_stop_join();
    int tap_rc = wrc ? -1 : ga_pcm_tap_close();  // cont62: retained on unconfirmed join
    if (wrc) __atomic_store_n(&NP.pcm_tap_err_a, 1, __ATOMIC_RELEASE);  // cont63
    LiftAuhalBackendStats bs;
    lift_auhal_backend_stats(GA_BE, &bs);
    LiftNullStats ns;
    lift_null_stats(&ns);
    /* Cont39 watchdog classification from FIRING time (not finish time):
     * fired_at_ns (first-wins, set by the watchdog itself) vs the
     * pre-Start sampled deadline_ns. Early = unexpected (fail);
     * at-cap (within 1s tolerance before deadline) = honest cap-stop. */
    uint32_t wd_class = 0;  // 0 none, 1 at-cap, 2 unexpected
    if (bs.watchdog_fired) {
        if (!bs.fired_at_ns || bs.deadline_ns == 0 || bs.fired_at_ns + 1000000000ull < bs.deadline_ns) wd_class = 2;
        else wd_class = 1;
    }
    unsigned reasons = 0;  // cont38 verdict completeness: ANY latched fault fails
    if (rc) reasons |= 0x001;                    // stop failed/unconfirmed path
    if (wrc) reasons |= 0x002;                   // worker join failed
    if (bs.fault) reasons |= 0x004;              // stage fault latched (incl device-loss fake)
    if (bs.overflow) reasons |= 0x008;           // ring overflow attempts
    if (ns.auhal_invalid) reasons |= 0x010;      // invalid PCM blocks rejected
    if (ns.guard_bad) reasons |= 0x020;          // scratch guard/canary violations
    if (ns.worker_rc_bad) reasons |= 0x040;      // mixer read rc failures
    if (wd_class == 2) reasons |= 0x080;         // unexpected (early) watchdog firing
    if (ns.overlaps || ns.owner_conflicts) reasons |= 0x800;  // cont45 sole-reader violation (upd_overlaps = expected FMOD mixer/API concurrency under free-run, reported not failed)
    if (tap_rc || ns.pcm_tap_err) reasons |= 0x1000;  // cont62 tap failure/retention
    if (!bs.stop_confirmed) reasons |= 0x100;    // stop not confirmed clean
    int crc = rt_flush_counts();                 // cont38: CHECKED counts flush
    if (crc) reasons |= 0x200;
    /* Cont39: stderr flush snapshot BEFORE the verdict print so the
     * printed reasons can attest flush state; the verdict itself is
     * flushed after (checked). A second flush failure can then only
     * be reflected in the exit code, honestly. */
    int frc0 = fflush(stderr);
    int ferr0 = ferror(stderr) ? 1 : 0;
    if (frc0 || ferr0) reasons |= 0x400;
    fprintf(stderr, "[lift-ga] RESULT output=%s verdict=%s reasons=%#x stopped=%u stop_confirmed=%u watchdog_fired=%u watchdog_class=%s fired_at_ns=%llu deadline_ns=%llu hard_mute=%u cb_frames=%llu drained_req=%llu ring_consumed=%llu underrun=%llu overflow=%llu invalid=%llu guard_bad=%u worker_rc_bad=%llu fault=%u overlaps=%llu upd_overlaps=%llu occ_min=%llu occ_max=%llu occ_valid=%u pub_word=%#llx pcm_pub_checksum=%#llx pcm_pub_frames=%llu pcm_pub_hash_frames=%llu pcm_hash_limit=%lld pcm_drain_checksum=%#llx pcm_drain_frames=%llu pcm_drain_max_ns=%llu pcm_drain_max_dropped=%llu pcm_tail_buffered=%llu dsp_sample_age_ms=%lld input_max_dwell_ms=%llu input_max_sample_age_ms=%llu pcm_tap_frames=%llu pcm_tap_dropped=%llu pcm_tap_err=%u checksum=full-postgain-fnv1a64 session_cap_s=%u gain_db=%.3f counts_rc=%d fflush_rc=%d stderr_error=%d supervisor=external-timeout+alarm cap_enforced=watchdog-deadline+callback-frame-budget overlap_assumption=pinned-fmod-threadsafe-default teardown=backend-stop>worker-join+stage-stop>counts-flush>stderr-flush>verdict\n",
            bs.fake ? "fake-auhal" : "auhal",
            reasons ? "fail" : "pass", reasons,
            rc == 0 ? 1u : 0u, bs.stop_confirmed, bs.watchdog_fired,
            wd_class == 1 ? "at-cap" : wd_class == 2 ? "unexpected" : "none",
            (unsigned long long)bs.fired_at_ns, (unsigned long long)bs.deadline_ns,
            bs.hard_mute,
            (unsigned long long)bs.cb_frames, (unsigned long long)bs.drained,
            (unsigned long long)bs.ring_consumed,
            (unsigned long long)bs.underrun, (unsigned long long)bs.overflow,
            (unsigned long long)ns.auhal_invalid, ns.guard_bad,
            (unsigned long long)ns.worker_rc_bad,
            bs.fault, (unsigned long long)ns.overlaps, (unsigned long long)ns.upd_overlaps,
            (unsigned long long)ns.occ_min, (unsigned long long)ns.occ_max, ns.occ_seen,
            (unsigned long long)atomic_load_explicit(&NP_AUHAL_STAGE.pub_word, memory_order_acquire),  // cont52 diagnostic word
            (unsigned long long)ns.pcm_pub_checksum, (unsigned long long)ns.pcm_pub_frames,  // cont55 produced tap
            (unsigned long long)ns.pcm_pub_hash_frames, (long long)ns.pcm_hash_limit,  // cont56 range limit
            (unsigned long long)bs.pcm_drain_checksum, (unsigned long long)bs.pcm_drain_frames,  // cont55/56 drained tap (hashed consumed frames)
            (unsigned long long)bs.pcm_drain_max_ns, (unsigned long long)bs.pcm_drain_max_dropped,  // cont56/57 callback-path drain max + bounded-CAS drops
            (unsigned long long)(ns.auhal_ring_published > bs.ring_consumed ? ns.auhal_ring_published - bs.ring_consumed : 0),  // cont56 buffered tail EXCLUDED from drain checksum
            ga_dsp_sample_age_ms(),  // cont58 verdict-time DSP sample age
            (unsigned long long)ga_input_max_dwell_ms(), (unsigned long long)ga_input_max_sample_age_ms(),  // cont59 event maxima
            (unsigned long long)ns.pcm_tap_frames, (unsigned long long)ns.pcm_tap_dropped, ns.pcm_tap_err,  // cont61/62
            bs.session_cap_s, lift_gain_db_milli() / 1000.0, crc, frc0, ferr0);  // cont76 effective gain
    int frc = fflush(stderr);  // verdict's own flush (checked): failure -> exit code only
    int ferr = ferror(stderr) ? 1 : 0;
    if (frc || ferr) reasons |= 0x400;
    if (reasons) lift_null_auhal_disable();
    return reasons ? -1 : 0;
}
void lift_null_set_request_len(uint32_t raw_len) { NP.request_len = raw_len; }
/* Issue one ticket and wait for the worker read to complete. Returns 1 on completion. */
int lift_null_coordinator_read_ms(uint32_t timeout_ms) {
    np_ensure_init();
    if (!timeout_ms) timeout_ms = 1;
    uint64_t before;
    pthread_mutex_lock(&NP.mu);
    before = NP.reads_done;
    pthread_mutex_unlock(&NP.mu);
    if (!lift_null_ticket(timeout_ms)) return 0;
    for (uint32_t i = 0; i < timeout_ms; i++) {
        pthread_mutex_lock(&NP.mu);
        uint64_t done = NP.reads_done;
        pthread_mutex_unlock(&NP.mu);
        if (done > before) return 1;
        usleep(1000);
    }
    return 0;
}
int lift_null_coordinator_read(void) { return lift_null_coordinator_read_ms(5000); }
int lift_null_auhal_fault(void) {
    if (!np_stage_ok()) return 0;
    return lift_auhal_stage_faulted(&NP_AUHAL_STAGE) != 0;
}
void lift_null_stats(LiftNullStats *out) {
    np_ensure_init();
    pthread_mutex_lock(&NP.mu);
    memset(out, 0, sizeof *out);
    out->reads_done = NP.reads_done;
    out->frames_requested = NP.frames_requested;
    out->touched_frames = NP.touched_frames;
    out->read_entries = NP.read_entries;
    out->read_exits = NP.read_exits;
    out->update_entries = NP.update_entries;
    out->update_exits = NP.update_exits;
    out->overlaps = NP.overlaps;
    out->upd_overlaps = NP.upd_overlaps;
    out->owner_conflicts = NP.owner_conflicts;
    out->observed_owner = NP.observed_owner;
    out->peak_bits = NP.peak_bits;
    out->guard_bad = NP.guard_bad;
    out->worker_err = NP.worker_err;
    out->worker_rc_first = NP.worker_rc_first;
    out->worker_rc_bad = NP.worker_rc_bad;
    out->last_touched_max = NP.last_touched_max;
    out->bytes_written = NP.bytes_written;
    out->rate = NP.rate; out->channels = NP.channels;
    out->buflen = NP.buflen; out->numbuf = NP.numbuf; out->format = NP.format;
    out->pcm_pub_checksum = NP.pcm_pub_checksum; out->pcm_pub_frames = NP.pcm_pub_frames;  // cont55 under NP.mu
    out->pcm_pub_hash_frames = NP.pcm_pub_hash_frames; out->pcm_hash_limit = NP.pcm_hash_limit;  // cont56
    out->pcm_tap_frames = __atomic_load_n(&NP.pcm_tap_frames_a, __ATOMIC_ACQUIRE);  // cont63 atomic snapshot (worker-owned)
    out->pcm_tap_dropped = __atomic_load_n(&NP.pcm_tap_dropped_a, __ATOMIC_ACQUIRE);
    out->pcm_tap_err = __atomic_load_n(&NP.pcm_tap_err_a, __ATOMIC_ACQUIRE) ? 1u : 0u;  // cont62/63
    pthread_mutex_unlock(&NP.mu);
    out->auhal_enabled = np_stage_ok() ? 1 : 0;
    if (np_stage_ok()) {
        out->auhal_fault = lift_auhal_stage_faulted(&NP_AUHAL_STAGE) ? 1 : 0;
        out->auhal_drained = atomic_load(&NP_AUHAL_STAGE.drained_frames);
        out->auhal_underrun = atomic_load(&NP_AUHAL_STAGE.underrun_frames);
        out->auhal_overflow = atomic_load(&NP_AUHAL_STAGE.overflow_attempts);
    } else {
        out->auhal_fault = 0;
        out->auhal_drained = out->auhal_underrun = out->auhal_overflow = 0;
    }
    out->auhal_invalid = NP.auhal_invalid;
    { float pp = NP.auhal_peak_post; uint32_t bits; memcpy(&bits, &pp, 4); out->auhal_peak_post_bits = bits; }
    out->auhal_gain_db_milli = lift_gain_db_milli();  // cont76: effective configured gain (default -24000)
    out->auhal_clock_delta = NP.auhal_clock_delta;
    out->auhal_ring_published = NP.auhal_ring_published;
    out->occ_min = NP.occ_min; out->occ_max = NP.occ_max; out->occ_seen = NP.occ_seen ? 1u : 0u;  // cont45+46
    out->worker_alive = NP.worker_started ? 1 : 0;
}
int lift_null_dsp_clock_snapshot(uint64_t *dsp_frames, uint64_t *mono_ns) {  // cont55/56 seqlock reader
    for (int tries = 0; tries < 16; tries++) {
        uint64_t s0 = __atomic_load_n(&NP.dsp_clock_seq, __ATOMIC_ACQUIRE);
        if (s0 & 1) continue;  // write in flight: retry until stable
        uint64_t f = __atomic_load_n(&NP.dsp_clock_frames, __ATOMIC_ACQUIRE);
        uint64_t t = __atomic_load_n(&NP.dsp_clock_mono_ns, __ATOMIC_ACQUIRE);
        uint64_t s1 = __atomic_load_n(&NP.dsp_clock_seq, __ATOMIC_ACQUIRE);
        if (s0 != s1) continue;  // changed under us: retry
        if (!t) return 0;
        if (dsp_frames) *dsp_frames = f;
        if (mono_ns) *mono_ns = t;
        return 1;
    }
    return 0;  // never stable within bound: caller stamps nothing (honest absence)
}
