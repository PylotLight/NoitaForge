#pragma once
/* GPU sim at the frame boundary (Slice A's in-frame read point).
 *
 * NOITAFORGE_SIM=gpu installs it; unset/off/anything else fails closed to the
 * guest sim. The launcher links runtime/gsimrt.m beside poc/gpu-sim/gsim.m
 * (GSIM_LIB build; engine/build.swift SIM_FILES). The SDL swap path calls
 * gsimrt_frame at the boundary the streaming trace proved quiescent
 * (poc/gpu-sim/inframe-re.md Outcome 4); main.c brackets init/finish. Test
 * links that omit the module resolve the weak symbols to NULL and skip.
 *
 * Env: NOITAFORGE_SIM (gpu|off), NOITAFORGE_SIM_PASSES (default 60),
 *      NOITAFORGE_SIM_CAP (bbox cap, chunks per side, default 10 — the
 *      trace-save world is 7x9 disconnected clusters),
 *      NOITAFORGE_SIM_ARTIFACT (density PPM of the held result; census-run*.txt
 *      tables land beside it),
 *      GSIM_BL (the engine's branchless kernel selector). */

void gsimrt_init(void);    /* pre-loop: resolve the switch, parse materials, Metal device */
void gsimrt_frame(void);   /* the boundary hook: read + sim + hold when quiescent, else skip */
void gsimrt_finish(void);  /* post-loop: final artifact + summary */
