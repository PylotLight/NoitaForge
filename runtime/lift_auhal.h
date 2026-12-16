#pragma once
#include <stdatomic.h>
#include <stdint.h>

/* Lift spike M4b: SPSC ring + AUHAL backend (continuation 11).
 * DISCONNECTED BY DEFAULT: nothing in this module opens, starts or touches
 * a device unless the probe explicitly calls lift_auhal_backend_open/start
 * after the exact-env opt-in gate in main.c. The audio callback executes no
 * guest code, locks, allocation or logging (see M4B-DESIGN.md). */
#define LIFT_AUHAL_FRAMES_PER_BLOCK 1024u
#define LIFT_AUHAL_CHANNELS 2u
#define LIFT_AUHAL_CAPACITY_FRAMES 8192u
/* Fixed software gain applied in the worker before the ring (Astra condition):
 * -24 dB == 10^(-24/20). Deterministic, recorded in stats; never auto-raised. */
#define LIFT_AUHAL_GAIN_DB (-24.0)
#define LIFT_AUHAL_GAIN_LINEAR 0.06309573444801933
/* Hard device-session cap: 5 s at 48 kHz, counted in callback frames. */
#define LIFT_AUHAL_MAX_SESSION_FRAMES 240000ull
/* PCM validity bound (fail-closed): finite and |x| <= 1.0 pre-gain. */
#define LIFT_AUHAL_PCM_ABS_MAX 1.0f

typedef struct LiftAuhalPrerequisites {
    /* Attestations supplied by the integration call site, not self-validating
     * proofs: explicit env opt-in, accepted rc=31 resolution (M4a path (a),
     * init39/init40), accepted null proof (m4a_pass=1). */
    int explicit_runtime_enable;
    int anomaly_rc31_resolved_and_accepted;
    int null_proof_accepted;
    uint32_t rate, channels, block_frames, num_buffers, pcm_float;
} LiftAuhalPrerequisites;

typedef struct LiftAuhalStage {
    uint32_t block_frames; /* cont36: negotiated block (1024 probe / 256 game); set at init before enabled publish */
    float pcm[LIFT_AUHAL_CAPACITY_FRAMES * LIFT_AUHAL_CHANNELS];
    /* Cont50 single-word state: [epoch 63..44 | FAULT 43 | STOPPED 42 |
     * cursor 41..0]. Cursor wraps at 2^42 frames (~2.9 years @48kHz;
     * publish refuses past ~2^42-8192 with fault). Epoch increments ONLY
     * on stop/fault/invalidate transitions (bounded <<2^20/process).
     * ALL admission/publish/fault/stop semantics linearize on this word. */
    _Atomic uint64_t pub_word;
    _Atomic uint64_t read_frame;
    _Atomic uint64_t underrun_frames, overflow_attempts, drained_frames; /* drained = REQUESTED frames incl zero-fill (cont37 honesty split) */
    _Atomic uint64_t consumed_frames; /* cont37: TRUE ring frames copied (excl zero-fill/underrun) */
    /* Cont55 drained-PCM checksum tap: FULL FNV-1a64 (offset 0xcbf29ce4
     * 84222325, prime 0x100000001b3) over the raw bytes of every TRUE ring
     * frame copied by drain, in consumption order (post-gain ring bytes;
     * zero-fill excluded). Updated only by the single drain consumer. */
    _Atomic uint64_t drain_checksum, drain_checksum_frames;
    uint64_t hash_limit_frames;  // cont56 first-N cap (set at init from NOITAFORGE_LIFT_PCM_HASH_FRAMES; ~0ull = unlimited)
    int hash_enabled;            // cont56 0 = tap off (env "off"/"0")
    _Atomic uint64_t drain_max_ns;  // cont56 max copy+hash section duration (callback-cost evidence)
    _Atomic uint64_t drain_max_dropped;  // cont57 samples dropped after bounded CAS budget in callback context
    /* (epoch lives in pub_word high bits — cont49 single-word state; no separate field) */
    _Atomic int enabled;

} LiftAuhalStage;

/* Caller initializes once, before publishing to either thread;
 * external single lifecycle coordinator owns initialization and shutdown. */
int lift_auhal_stage_init(LiftAuhalStage *s, const LiftAuhalPrerequisites *p);
/* Single guest-worker producer; returns 0 without writing on overflow/stop. */
int lift_auhal_stage_push(LiftAuhalStage *s, const float *stereo, uint32_t frames);
/* Cont47 epoch-validated push: refuses (0, nothing written) if the stage
 * epoch changed since the caller's snapshot (stop/fault landed meanwhile). */
int lift_auhal_stage_push_epoch(LiftAuhalStage *s, const float *stereo, uint32_t frames, uint64_t epoch);
/* Cont48: bump stage epoch without flag change (linearizes external stop
 * signals such as lift_null_stop_tickets with in-flight publishes). */
void lift_auhal_stage_invalidate(LiftAuhalStage *s);
uint64_t lift_auhal_stage_epoch(const LiftAuhalStage *s);  // cont49 packed-word epoch snapshot
int lift_auhal_stage_faulted(const LiftAuhalStage *s);   // cont50: decode FAULT bit from pub word
int lift_auhal_stage_stopped(const LiftAuhalStage *s);   // cont50: decode STOPPED bit from pub word
/* Single host consumer; zero-fills shortages. Never executes guest code. */
void lift_auhal_stage_drain(LiftAuhalStage *s, float *stereo, uint32_t frames);
/* Prevent future pushes; coordinator must separately stop and quiesce drain,
 * join worker and callbacks before discarding the stage. */
void lift_auhal_stage_stop(LiftAuhalStage *s);
/* Latch the fail-closed fault (callback zero-fills from then on). */
void lift_auhal_stage_set_fault(LiftAuhalStage *s);
/* Ring occupancy / free frames (lock-free cursor loads; coordinator/worker). */
uint64_t lift_auhal_stage_occupancy(const LiftAuhalStage *s);
uint64_t lift_auhal_stage_free_frames(const LiftAuhalStage *s);

/* ---- AUHAL backend (macOS HAL output unit; disconnected until open+start) ---- */
typedef struct LiftAuhalBackend LiftAuhalBackend;
typedef struct {
    uint32_t device_id;
    char device_name[128];
    char device_uid[128];
    uint32_t rate, channels; /* negotiated/read-back stream format */
    int32_t open_status;     /* last OSStatus from open/start path */
} LiftAuhalBackendInfo;

/* Resolve the EXACT requested device (UID string if non-NULL/non-empty, else
 * numeric AudioObjectID), create the HAL output instance, set CurrentDevice,
 * EnableIO, 48kHz/stereo/float stream format (read-back verified), register
 * the render callback and AudioUnitInitialize. Does NOT start the unit.
 * Returns NULL on any failure (nothing started; instance disposed). */
/* Cont81 production: resolve the system DEFAULT output device and open
 * it by UID. Used only by the soft production path (lift_null.c);
 * diagnostic/probe callers keep the explicit-selector backend_open. */
LiftAuhalBackend *lift_auhal_backend_open_default(LiftAuhalStage *stage,
                                                  LiftAuhalBackendInfo *info_out);
LiftAuhalBackend *lift_auhal_backend_open(LiftAuhalStage *stage,
                                          const char *device_uid_or_null,
                                          uint32_t device_id_or_zero,
                                          LiftAuhalBackendInfo *info_out);
/* Cont36/81: configure the hard session cap BEFORE start (diagnostic
 * 1..300 s; 0 = UNCAPPED production, cont81 — no watchdog deadline, no
 * callback frame budget). Returns 0 ok, -1 invalid/already-started.
 * Default (probe) is 5 s. */
int lift_auhal_backend_set_session_cap(LiftAuhalBackend *be, uint32_t seconds);
/* Start rendering. Idempotent-ish: second call returns -1. */
int lift_auhal_backend_start(LiftAuhalBackend *be);
/* Stop rendering, verify quiescence (cb_calls stable after Stop), then
 * uninitialize+dispose. Idempotent. Returns 0 on clean stop; -1 if
 * quiescence verification failed, in which case the unit is RETAINED
 * (not disposed) and the caller must not detach unsafely. */
int lift_auhal_backend_stop(LiftAuhalBackend *be);
int lift_auhal_backend_is_active(LiftAuhalBackend *be);
/* Async-signal-safe hard mute (single atomic store; callable from the
 * fatal-signal handler and the guest-trap hook). */
void lift_auhal_backend_hard_mute(LiftAuhalBackend *be);
/* Trap-context stop request (atomic stores only): hard-mute + ask the
 * watchdog/coordinator arbitration to run the stop sequence. Never
 * blocks, joins or locks; completion is observed via stop_complete. */
void lift_auhal_backend_request_stop(LiftAuhalBackend *be);
typedef struct {
    uint64_t cb_calls, cb_frames, cb_zero_filled_frames, cb_fault_frames;
    uint64_t cb_entered, cb_exited, cb_reentries;
    uint64_t drained, underrun, overflow;
    uint32_t fault, active, stopping, watchdog_fired, hard_mute, start_stalled, stop_complete;
    /* REV7: confirmed stop is ONLY complete && result==0. The raw fields are
     * retained separately so a failed attempt is never reported as stopped. */
    uint32_t stop_attempted, stop_confirmed;
    int32_t stop_result; /* raw claim-winner result: 0 ok, -1 failed */
    uint32_t fake;           /* cont36: 1=fake-stall test backend, 2=fake-ok drained test backend, 0=real */
    uint32_t session_cap_s;  /* cont36: configured hard session cap in seconds (probe default 5) */
    uint64_t ring_consumed;  /* cont37: true ring frames consumed (excl zero-fill); `drained` above remains REQUESTED */
    uint64_t pcm_drain_checksum; /* cont55/56: FNV-1a64 over consumed frames hashed (post-gain ring bytes; first-N if limited) */
    uint64_t pcm_drain_frames;   /* cont55/56: frames hashed (== ring_consumed at quiesce only when unlimited) */
    uint64_t pcm_drain_max_ns;   /* cont56: max drain copy+hash section ns (tap on/off cost evidence) */
    uint64_t pcm_drain_max_dropped;  /* cont57: max samples dropped (bounded CAS budget exhausted in callback) */
    uint64_t fired_at_ns;    /* cont39: watchdog firing timestamp (0 = never fired) */
    uint64_t deadline_ns;    /* cont39: pre-Start sampled monotonic deadline */
} LiftAuhalBackendStats;
void lift_auhal_backend_stats(LiftAuhalBackend *be, LiftAuhalBackendStats *out);
