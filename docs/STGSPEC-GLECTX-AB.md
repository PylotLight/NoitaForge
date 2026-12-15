# GLECTX + MTL_STGSPEC live A/B (cpubench3) — report (2026-12-11)

> Status: **both flags DROP.** Neither produced a reproducible fps/cpu/stg_ms delta on
> either scene; the jungle scene's within-cell noise band (cpu 10.1-13.8 ms across
> identical-config sessions) swamps any effect at the expected physical size. The flags
> stay default-off; nothing was hardcoded. Raw data and runners: `build/cpubench3/`
> (untracked by design: `build/` is gitignored); parsed table: `matrix3.csv`.

Branch `poc/metal` @ 415c29d. The pre-existing binary PREDATED HEAD (built 21:11:16,
committed 21:11:38), so it was rebuilt (`./build/engine build`, lift cache hit, new
binary 21:31:55; all three flag strings present). `tools/check.sh` run ONCE before any
game run, never in parallel: exit 0, all suites green (survey 97174/97174, difftest
3 modes 0 fail / 0 native_err, hosttest 16, envtest 275, sdltest 67, gltest 44,
luatest 84, launcher exit 0; the two `bundle:` WARNINGs are the known repack-drift
notes). Power/energy SKIPPED by task decision: powermetrics works but is not
flag-resolvable on this machine (build/cpubench/REPORT.md 5.3: inert flags "win" 2-5.7%
on power).

## 1. Method

Cells `(GLECTX, STGSPEC)` = (0,0), (1,0), (0,1), (1,1). Both flags are any-set
(`getenv(...) != NULL`), so OFF cells leave the variable UNSET. Metal backend
(`NOITAFORGE_GL=metal`) throughout: STGSPEC is Metal-only, and GLECTX caches
`gl_backend_current`, which on Metal answers via `gl_metal_current` per generated GL
thunk (runtime/opengl32.c:32-49).

Scene protocol per build/cpubench/REPORT.md, adapted: windowed 1280x720 via
internal_size, fullscreen=0 (never fullscreen-at-native), UNCAPPED=1 (vsync 0,
framerate 1000, restored after), `NOITAFORGE_PTIME=1` for the per-60-present
`enc_ms/stg_ms/idx_ms` lines. Sessions per cell: **jungle 4** (the resolving scene:
mob waves + fire + TNT + streaming; 360-frame warmup + 1800 measured frames via
`tools/perfbench.sh SCENE=jungle`) and **menu idle 2** (bare launch on a save with
save_shared but no world, so the game sits on the menu; 60 s wall; `NOITAFORGE_FPS=1`
1 s spans + `NOITAFORGE_FRAMELOG` per-frame lines). Order per cell: jungle r1, menu r1,
jungle r2, menu r2, then jungle r3+r4 as a noise-tightening add-on. 25 game sessions
total (16 jungle + 8 menu + 1 STGVERIFY), all rc=0, zero suspects, strict
`pgrep -x noitaforge` / `pgrep -f noitaforge` gate clean before AND after every run,
scratch saves with basename `Nolla_Games_Noita` (asserted), window frontmost ONCE at
birth, caffeinate-wrapped, TERM-then-KILL on stop, one `screencapture -l <id>` per menu
session as render evidence (all four cells' menus clean: logo, upright stack, stars,
no dialog).

Invocations (runners in `build/cpubench3/`):

```
# jungle cell (run_cell3.sh wrapping tools/perfbench.sh):
UNCAPPED=1 TIMEOUT=240 SCENE=jungle NOITAFORGE_GL=metal NOITAFORGE_PTIME=1 \
NOITAFORGE_SAVE=build/cpubench3/Nolla_Games_Noita NOITAFORGE_BIN=build/noitaforge \
[NOITAFORGE_GLECTX=1] [NOITAFORGE_MTL_STGSPEC=1] tools/perfbench.sh run noitaforge

# menu session (run_menu3.sh):
caffeinate -d -u env NOITAFORGE_GL=metal NOITAFORGE_SAVE=build/cpubench3/menu_save/Nolla_Games_Noita \
  NOITAFORGE_PTIME=1 NOITAFORGE_FPS=1 NOITAFORGE_FRAMELOG=<framelog> \
  [NOITAFORGE_GLECTX=1] [NOITAFORGE_MTL_STGSPEC=1] build/noitaforge   # 60 s, TERM->KILL

# STGVERIFY pass (run_stgverify3.sh): jungle, NOITAFORGE_STGVERIFY=1 + STGSPEC=1, NO PTIME
# (stg_verify self-skips under PTIME: runtime/glmetal.m:750).
```

Metrics: jungle fps / frame_ms / work_ms / cpu_ms / swap_ms = perfbench.txt medians over
the 1800 measured frames; menu fps/work/cpu = `[fps]` 1 s spans (first 5 dropped as
warmup) + FRAMELOG medians (first 10 frames dropped); stg_ms/enc_ms/idx_ms = medians of
the ptime lines in both scenes.

## 2. Results

Jungle, median over 4 sessions per cell, [min-max] = within-cell range (the noise band):

| cell | n | fps | cpu_ms | stg_ms | work_ms | swap_ms |
|---|---|---|---|---|---|---|
| GLECTX=0 STGSPEC=0 | 4 | 66.12 [60.71-78.85] | 12.06 [10.56-13.77] | 0.08 [0.07-0.09] | 14.41 [12.73-16.23] | 0.04 |
| GLECTX=1 STGSPEC=0 | 4 | 73.79 [63.23-81.00] | 11.38 [10.11-13.00] | 0.06 [0.06-0.08] | 13.52 [12.15-15.46] | 0.04 |
| GLECTX=0 STGSPEC=1 | 4 | 68.53 [58.43-80.36] | 11.58 [10.26-13.07] | 0.07 [0.07-0.08] | 13.87 [12.32-15.49] | 0.04 |
| GLECTX=1 STGSPEC=1 | 4 | 68.28 [62.14-70.29] | 12.28 [11.70-13.21] | 0.10 [0.06-0.12] | 14.62 [13.95-15.64] | 0.05 |

Menu idle, median over 2 sessions per cell:

| cell | n | fps | cpu_ms | stg_ms | work_ms |
|---|---|---|---|---|---|
| GLECTX=0 STGSPEC=0 | 2 | 120.00 | 0.70 [0.61-0.79] | 0.05 [0.04-0.06] | 8.29 |
| GLECTX=1 STGSPEC=0 | 2 | 120.00 | 0.90 [0.89-0.90] | 0.065 [0.06-0.07] | 8.29 |
| GLECTX=0 STGSPEC=1 | 2 | 120.00 | 0.75 [0.62-0.88] | 0.06 [0.05-0.07] | 8.29 |
| GLECTX=1 STGSPEC=1 | 2 | 120.00 | 0.73 [0.57-0.89] | 0.055 [0.05-0.06] | 8.29 |

Menu fps pins at 120.00 in every arm (display-paced) and menu work pins at 8.29 ms
(frame-interval wall at the pacing), so neither discriminates; menu cpu (0.57-0.90 ms
across identical-config sessions) and stg_ms (0.04-0.07) are the only menu signals and
both are noise-dominated.

Deltas vs the all-off cell, jungle medians:

| comparison | fps | cpu_ms | stg_ms |
|---|---|---|---|
| GLECTX alone (1,0 vs 0,0) | +11.6% | -5.6% | -25% |
| GLECTX on top of STGSPEC (1,1 vs 0,1) | -0.4% | +6.0% | +43% |
| STGSPEC alone (0,1 vs 0,0) | +3.6% | -4.0% | -12.5% |
| STGSPEC on top of GLECTX (1,1 vs 1,0) | -7.5% | +7.9% | +67% |

Every cpu/stg delta flips sign between the two independent comparisons of the same
flag, and every magnitude sits inside the within-cell range of a single cell (jungle cpu
ranges alone span 10.11-13.77 ms). The menu deltas flip sign the same way (GLECTX cpu
+29% then -3%; STGSPEC cpu +7% then -19%).

## 3. Noise floor, and why that decides it

- Identical-config jungle sessions span cpu 10.11-13.77 ms (27% of the median) and fps
  58.43-81.00; the spread is per-run scene nondeterminism (mob AI, fire spread, TNT,
  streaming), not drift: run order does not explain it (r1-slow in two cells, r2-slow in
  one, flat in one).
- The expected physical effects are far below that floor: GLECTX replaces one
  `gl_metal_current()` call per generated GL thunk with an atomic load (tens of ns per
  call); STGSPEC reshapes a loop whose entire measured cost is the stg_ms column
  (0.04-0.12 ms/frame here; build/cpu-opt-flags.md already noted the staging ceiling as
  "tiny" post-hoist). Even a 50% cut of stg_ms is <1% of a 12-15 ms jungle frame.
- Precedent for the reading rule: a prior 106-vs-118 fps gap on this machine turned out
  to be noise; small deltas are treated as inconclusive unless they reproduce across
  sessions. Nothing here reproduces.

## 4. STGVERIFY

One jungle run with `NOITAFORGE_STGVERIFY=1` + `NOITAFORGE_MTL_STGSPEC=1` and PTIME off:
7,680 draws dual-path byte-compared (the probe self-skips at 8,000), 15 `stgverify ok`
lines, **zero `stgverify MISMATCH` lines**, rc=0, gate clean. The specialized staging
loop is byte-exact against the legacy per-vertex path on live draws, matching the
10,085-case differential harness in build/cpu-opt-flags.md. Correctness is proven;
speed is not measurably different (section 2).

## 5. Verdicts

- **NOITAFORGE_GLECTX: DROP.** No reproducible delta on any metric in any scene across
  4 jungle + 2 menu sessions per arm; sign flips between the two comparisons; expected
  effect size is below this rig's noise floor. The cached flag also carries a semantic
  caveat (process-wide "a context lives", not per-thread current-ness), so hardcoding it
  would buy risk with no measured win. Precedent: GLDIET/MTL_ENCCACHE were dropped as
  neutral (e65d051).
- **NOITAFORGE_MTL_STGSPEC: DROP.** Byte-exactness proven (STGVERIFY + differential
  harness), but the thing it optimizes is already tiny (stg_ms 0.04-0.12 ms/frame) and
  no frame-level delta reproduces. Not a hardcode candidate.
- Neither flag is hardcoded; both stay default-off with their runtime switches. No code,
  lifter or build-time file was touched by this pass.

## 6. Anomalies

1. The menu runner aborted once (g0s0_menu_r2, rc=3, pre-launch): the first menu session
   left a `save00/` scaffold behind (the game writes mod config, stats and an EMPTY
   `world/` marker dir at boot; no world_state.xml/player.xml, so no auto-resume risk),
   tripping the strict "no save00" assertion. Fixed by removing a world-less scaffold at
   session start (a live profile still aborts); all sessions then started from the
   identical state. No game data lost.
2. Jungle is much heavier than the flood scene of build/cpubench (cpu ~10-14 ms and
   ~58-81 fps here vs flood ~4 ms and ~120 fps). Uniform across arms; it gives the
   CPU-side flags more resolution than flood had but with a much wider noise band.
3. The first driver run fail-fasted on anomaly 1; the rerun resumed via the runners'
   skip logic and no session was double-counted.
4. Gate `bundle:` WARNINGs (bundled engine/runtime differ from build/) are the known
   repack-drift notes, not failures.

## 7. Data locations

- Per session: `build/cpubench3/<cell>/<cell>_<scene>_r<N>.{perfbench.txt,gamelog.txt,
  framelog.txt(menu),gate.log,suspects.log,rc,wall_s,menu.png(menu)}`; STGVERIFY in
  `build/cpubench3/stgverify/`.
- Parsed: `build/cpubench3/matrix3.csv`; driver logs `driver.log` (both passes); gate
  `gate.log`; runners/parse `run_cell3.sh`, `run_menu3.sh`, `run_stgverify3.sh`,
  `driver3.sh`, `driver3b.sh`, `parse3.py`.