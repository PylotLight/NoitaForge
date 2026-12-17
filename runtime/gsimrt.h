#pragma once
/* GPU sim at the frame boundary (Slice A's in-frame read point, Slice B's
 * writeback install).
 *
 * NOITAFORGE_SIM=gpu installs it; unset/off/anything else fails closed to the
 * guest sim. The launcher links runtime/gsimrt.m beside poc/gpu-sim/gsim.m
 * (GSIM_LIB build; engine/build.swift SIM_FILES). The SDL swap path calls
 * gsimrt_frame at the boundary the streaming trace proved quiescent
 * (poc/gpu-sim/inframe-re.md Outcome 4); main.c brackets init/finish. Test
 * links that omit the module resolve the weak symbols to NULL and skip.
 *
 * The frame hook takes the guest CPU state: Slice B's writeback calls the
 * guest's own vtable slots (position setters, dirty-region merge, removed-cell
 * handoff) through call_guest, and the moved cell objects land in the live
 * grid inside the same exclusive window (Outcome 5).
 *
 * Env: NOITAFORGE_SIM (gpu|off), NOITAFORGE_SIM_PASSES (default 60),
 *      NOITAFORGE_SIM_CAP (bbox cap, chunks per side, default 10 — the
 *      trace-save world is 7x9 disconnected clusters),
 *      NOITAFORGE_SIM_ARTIFACT (density PPM of the held result; census-run*.txt
 *      tables land beside it),
 *      NOITAFORGE_SIM_WRITEBACK (on|gpu = the writeback installs; default
 *      hold-only — `gpu` alone stays the safe shadow command),
 *      NOITAFORGE_SIM_STRICTWB (the controlled no-update pair FAILS on any
 *      delta: with the pins held, delta!=0 counts strictFail instead of
 *      guestMoved — review 2 §1.5's "fail on any change"; it counts and
 *      CONTINUES, it never holds a batch — review 4 §2),
 *      NOITAFORGE_SIM_DUMP / NOITAFORGE_SIM_TRACE_CELL (diagnostics: the
 *      first writeback run's scene+log to a file; one cell's walk events),
 *      GSIMRT_ACCDBG (print the accumulator brackets whenever they move —
 *      the entry pre-vs-last and the commit post lines),
 *      GSIM_BL (the engine's branchless kernel selector). */

void gsimrt_init(void);              /* pre-loop: resolve the switch, parse materials, Metal device */
void gsimrt_frame(struct CPU *c);    /* the boundary hook: read + sim + write back when quiescent */
void gsimrt_finish(void);            /* post-loop: final artifact + summary */
