# vsync-pacing A/B: measured, and what is still open

> Status: **partially verified.** The headline claim from `upstream/vsync-pacing`
> ("+14-20% at 120 Hz, +33-43% at 60 Hz") does **not** reproduce on this machine at the 60 fps
> cap. The 120 Hz / uncapped case is untested. Rerun with `swift tools/noitaforge.swift ab` when the machine is
> free; the recipe and the data locations are below.

## What was measured (2026-12-09, MacBook Pro Mac17,8 / M5 Pro, game at the 60 fps cap)

Method: `tools/perfab.sh` with per-side wrappers pinning `NOITAFORGE_VSYNC` (A=sdl, B=late),
interleaved ABBA, medians and min-max. N=2 pairs per scene (the quick pass); the killed first
pass adds flood N=3.

| scene  | fps median A→B | B vs A | work_ms | cpu_ms (p95)      |
|--------|----------------|--------|---------|-------------------|
| flood  | 59.82 → 59.82  | ~0     | +47%    | ~0                |
| heavy  | 58.92 → 59.59  | +1.1%  | +43.4%  | +6.3% (+4.2%)     |
| jungle | 58.21 → 59.76  | +2.7%  | +35.2%  | +1.1% (−15.4%)    |

Readings, with the caveats that come with N=2:

- **The separation is clean but small.** A and B fps ranges do not overlap in heavy or jungle,
  so late is consistently at-or-above sdl at the cap -- by 1-3%, not by 33-43%.
- **Flood is a wash in fps, as expected**: it sits at the 60 cap with headroom, so pacing has
  nothing to recover. It is a negative control, not a claim scene.
- **`work_ms` goes UP under late (+43%/+35%), which is not a regression.** work_ms is the main
  thread's wall time from one swap's return to the next; late pacing keeps main working closer to
  the deadline instead of going idle early, so the window fills up. cpu_ms is flat-ish and
  jungle's cpu **p95** drops 15%, so late is not worse on jitter.
- The claim's scenes were never run as claimed in the first (killed) pass: a zsh word-splitting
  bug made `scene` "heavy 3"-style strings and the perfbench mod fell back to flood for every
  run. Fixed; `tools/ab_vsync.sh` parses specs with parameter expansion, not word splitting.

## Still open

1. **120 Hz / uncapped.** The game sat at the 60 cap in every run above, and the display refresh
   during the runs was not recorded. The +14-20% at 120 Hz half of the claim is untested here.
   To test: put the display at 120 Hz, let frames exceed 60 (a profile with a higher framerate cap
   or `UNCAPPED=1`-style settings, but NOT vsync off -- vsync off makes the pacing mode
   irrelevant), then `swift tools/noitaforge.swift ab heavy:3 jungle:3`.
2. **N.** Two pairs per side gives clean ranges but a thin median. Four pairs (the original plan)
   costs ~25 min of idle machine.
3. **Whether `late` should stay the default.** Decided: it stays. It is >= sdl on fps and
   cpu-p95 everywhere measured (2026-12-09 quick pass, disjoint ranges on heavy and jungle), and
   the hang analysis (PLAN5 Phase 18b) shows SDL's own interval-1 wait can freeze the process
   with no tick, which our paced swap cannot. The +33-43% figure stays unquotable until a
   120 Hz / uncapped run reproduces it (items 1-2 above, still open: they need the display
   changed and an idle machine).

## Recipe and data

```bash
swift tools/noitaforge.swift ab heavy:2 jungle:2   # gated on idle load, alerts before/after
GATE=0 NOTIFY=0 swift tools/noitaforge.swift ab flood:4   # headless
```

- Run logs: `build/ab_vsync_<ts>.log` (this doc's tables came from
  `build/ab_vsync_20261209-163725.log` (flood-only, mislabeled scenes) and
  `build/ab_vsync_quick_20261209-165219.log` (fixed, heavy+jungle)).
- Raw per-run summaries and frame logs: `build/perfab/<ts>/`.
- The idle gate waits on 1-min loadavg < 3 (GATE_LOAD) for up to 45 min (GATE_WAIT) and then
  gives up rather than produce garbage; `GATE=0` skips it.