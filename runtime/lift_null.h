#pragma once
#include <stdint.h>
#include "lift_auhal.h"

/* Lift spike M4a: null-sink FMOD output plugin (diagnostic only).
 * Guest descriptor + host-thunk callbacks in lift_null.c; one guest
 * worker thread is the sole mixer reader, coordinator-ticketed. */

typedef struct {
    uint64_t reads_done, frames_requested, touched_frames;
    uint64_t read_entries, read_exits, update_entries, update_exits;
    uint64_t overlaps, upd_overlaps, owner_conflicts, observed_owner;
    uint32_t peak_bits, guard_bad, worker_err, worker_alive;
    uint32_t worker_rc_first, worker_rc_bad;
    uint32_t last_touched_max;
    uint64_t bytes_written;
    uint32_t rate, channels, buflen, numbuf, format;
    /* M4b AUHAL staging (continuation 10): zero unless the staged ring was
     * initialized; no device is opened by staging. */
    uint32_t auhal_enabled, auhal_fault;
    uint64_t auhal_drained, auhal_underrun, auhal_overflow;
    uint32_t auhal_peak_post_bits, auhal_invalid;
    int32_t auhal_gain_db_milli; /* configured fixed gain: -24000 == -24 dB */
    uint64_t auhal_clock_delta; /* clock-derived delta sum (rc==0 reads); NOT an independent production measure */
    uint64_t auhal_ring_published; /* ring-publication count of validated+pushed frames (not FMOD-produced proof) */
    uint64_t occ_min, occ_max; /* cont45: stage occupancy extremes sampled at publish */
    uint32_t occ_seen;         /* cont46: occ_min/max valid only when nonzero (true zero samples count) */
    /* Cont55 produced-PCM checksum tap: FULL FNV-1a64 (same constants as the
     * stage drain tap) over post-gain stereo float32 frames — AUHAL: frames
     * actually published to the ring; null: validated produced blocks
     * (rc==0, guard ok, clock ok/non-regressing, finite/range, block-granular).
     * Same-session null-vs-AUHAL comparison target (deterministic scripted
     * session); steady-state AUHAL drain checksum prefixes this stream
     * (tail buffered at stop excluded from drain). */
    uint64_t pcm_pub_checksum, pcm_pub_frames;
    uint64_t pcm_tap_frames;  // cont61: frames written by env-gated WAV tap (0 = tap off)
    uint64_t pcm_tap_dropped; // cont62: tap frames dropped (write errors; producer never stalls)
    uint32_t pcm_tap_err;     // cont62: tap write/header/flush/close/open failure latched (verdict bit 0x1000)
    /* Cont56/59 range-limited protocol v3: pcm_pub_hash_frames = frames
     * actually hashed (<= pcm_hash_limit; -1 unlimited/full, 0 tap off,
     * >0 first-N). Equality claims REQUIRE: matched producer mode +
     * actual fire mono times (actual_* fields) with sampled DSP offsets
     * within tolerance + controlled initial state (fixed seed/script;
     * cont57 update-paced null reproduced its checksum identically
     * twice) + exact frame counts both sides. Cross-mode evidence stays
     * consistency-only (pacing transients legitimately diverge).
     * Drain checksum prefixes pub stream in AUHAL steady state; buffered
     * tail at stop is excluded from drain. */
    uint64_t pcm_pub_hash_frames;
    int64_t pcm_hash_limit;
} LiftNullStats;

uint32_t lift_null_descriptor(void);
void lift_game_audio_enable(void);  // cont.33: AUDIO_MODE=lifted-fmod: bind-time FMOD wrap + continuous worker
/* Cont36 game-path AUHAL gate (disconnected preparation; device opens
 * only on the explicit m4b-auhal opt-in, never by default):
 * prepare: 1=armed (opened, not started), 0=null path unchanged,
 * -1=fail-closed abort (NO fallback to null/HLE; verdict printed). */
int lift_game_auhal_prepare(void);
int lift_game_auhal_finish(void);   /* post-entry stop + RESULT verdict; 0 ok/null, -1 stop failed */
void lift_null_set_group(uint32_t group_va);
void lift_null_set_request_len(uint32_t raw_len);
/* M4b: probe-side AUHAL backend gate. Stage initializes only if backend_ok
 * was set (backend_open succeeded) AND env opt-in is exact. backend pointer
 * (retained storage, never freed by stop) lets the worker poll is_active
 * for backpressure without UAF. */
void lift_null_set_auhal_backend_ok(int ok);
void lift_null_set_auhal_backend(LiftAuhalBackend *be);
void lift_null_auhal_disable(void); /* fail-closed: backend_ok=0 + stage stop+FAULT latch */
/* Intentional (normal/deadline) stop: stage_stop WITHOUT fault latch, and
 * sets the intentional-stop flag so post-stop cleanup issues no mixer
 * reads and never misreads the stop as a worker failure (REV4 blocker 3). */
void lift_null_auhal_stop_stage(void);
int lift_null_worker_stop_join(void); /* cont38: stop tickets + join mixer worker (0 ok); teardown before detach/verdict */
int lift_null_auhal_intentionally_stopped(void);
LiftAuhalStage *lift_null_auhal_stage(void);
int lift_null_coordinator_read(void);
int lift_null_coordinator_read_ms(uint32_t timeout_ms);
int lift_null_auhal_fault(void); /* 1 once the stage fault latch is set */
void lift_null_update_enter(void);
void lift_null_update_exit(void);
void lift_null_stats(LiftNullStats *out);
/* Cont55/56: latest COMPLETED worker DSP-clock sample (master-group
 * clock1 of the last successful read) + its CLOCK_MONOTONIC timestamp,
 * seqlock-protected (writer bumps seq odd/even around the pair; readers
 * retry until stable). For scripted-input event-start correlation in
 * sdl2.c — SAMPLED correlation honestly: the stamp is the newest sample
 * completed before the push, staleness bounded by worker read cadence,
 * not a simultaneous read. Returns 1 when a stable sample exists. */
int lift_null_dsp_clock_snapshot(uint64_t *dsp_frames, uint64_t *mono_ns);
