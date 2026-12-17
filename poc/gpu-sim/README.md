# GPU falling-sand sim — engine + test harness

`gsim.m` is the engine: a Metal compute kernel running the falling-sand liquid
CA, with a CPU scalar reference of the identical rule. Every random roll is
position-seeded (`hash3(x, y, pass)`), so CPU and GPU outputs must match
**bit-exactly**. `harness.swift` is the native test runner that verifies this
across sizes/scenes, reports the speedup, and emits viewable dumps.

## Run it (from the repo root)

```sh
swift poc/gpu-sim/harness.swift            # full suite + artifacts (builds engine if stale)
swift poc/gpu-sim/harness.swift --quick    # smoke subset
swift poc/gpu-sim/harness.swift --help     # all flags (--size/--scene/--sweep/--bl/--out/…)
swift tools/noitaforge.swift gsim          # same harness through the dispatcher
```

Exit 0 = every exactness/mass check passed; 1 = something diverged. Artifacts
land in `build/gpu-sim/`: `contact.png` (basin at passes 0/30/120/600,
left→right), `<scene>_before/after.png` (+ `.ppm`), `results.txt`. Open
`contact.png` to see the liquid fall, drift and pool, and the lava/fire
arrangements separate.

Building the engine alone (the harness does this automatically when
`build/native/gsim` is missing or older than `gsim.m`):

```sh
swift tools/build.swift gsim
# equivalent to:
clang -O2 -fobjc-arc -framework Metal -framework Foundation \
      -o build/native/gsim poc/gpu-sim/gsim.m
```

## Engine CLI (what the harness drives)

| command | meaning |
| --- | --- |
| `gsim [W] [H] [passes]` | CPU vs GPU on the stage-2 world; exactness + timing (default 512 512 60) |
| `gsim sweep` | sizes 256…2048 at 60 passes |
| `gsim dump W H passes out.ppm [scene]` | simulate, write PPM of the GPU result |
| `gsim world W H out.ppm [scene]` | world-gen PPM only |

Scenes: `basin` (default), `rain`, `cascade`, `columns`.
Env: `GSIM_BL=1` selects the branchless proposal kernel.

Note: the engine exits 0 even when CPU≠GPU — the `match EXACT/DIFF` line is
the verdict, which is why the harness parses stdout.

Timing discipline: a single GPU wall-time is noise on this machine (the same
512² row has measured 3.46 ms and 26.26 ms back-to-back; CPU times are
stable). Every row therefore runs `--reps` (default 3) engine invocations and
reports **median cpu/gpu/speedup with min–max**, perfab-style; a row whose GPU
span exceeds 2× is flagged "unstable — indicative only". Exactness is never
medianed: every rep must be EXACT. Raise `--reps` before quoting a speedup.

## Fixed: branchless kernel on fire scenes

`GSIM_BL=1` was exact on the fire-free single-mode world but diverged on
every fire scene (maxdiff 1.5). The mechanism (measured with a probe against
`move_of` itself): fire (0.25) is inside `(AIR, STONE)`, so the branchy path
runs it through the LIQUID rules — it falls into air and drifts 1-in-3 into
gas; `move_of`'s gas-rise branch is unreachable. `move_of_bl` mirrored the
fall/drift but carried an extra gas-rise line, so fire rose where the
branchy path stays. Fix: `move_of_bl` now folds the live path only (no rise,
no dead `gas`/`up` reads) — exact on all four fire scenes; `--bl` is a real
check and passes. (The "fire rises" wording in older docs described the dead
branch; `gsim.m`'s header now states the live rule.)

Background: `docs/EXECUTION-MODEL.md` (the 88% CPU-bound cell sim, determinism
answer, integration path). The harness header comment documents exactly what
each check asserts.

## Fidelity measurement (`fidelity.swift`)

EXECUTION-MODEL next-step #3, offline form: the GPU sim and a Swift
lifted-rule reference CA (rules distilled from `gsim.m`'s FIDELITY NOTES +
`docs/PROFILE.md` — a model of the lifted rules, not the lifted code) run
the same synthetic worlds or a projected saved raster; drift is read in the seedprint gate's units
(stride-4 category window, differing row-lines — the tolerated column,
reported by `determinism.swift`, never failed on). The contradictory
`rand()%101` gate direction in the two sources is run as both variants.

```sh
swift poc/gpu-sim/fidelity.swift            # 512^2, 4 scenes, frames 1/60/600
swift poc/gpu-sim/fidelity.swift --quick    # 256^2 basin smoke
swift poc/gpu-sim/fidelity.swift --savegrid build/gpu-sim/save-in.f32 --out build/gpu-sim-fidelity/savegrid
swift tools/noitaforge.swift gsimfid        # same, via dispatcher
swift tools/build.swift gsimfidelity        # build the -O binary only
```

The save-grid input is a square native-endian float32 raster of the selected
`--size` (512 by default), with only `0` air, `1` water, `1.5` lava and `3`
fixed. Construct it using the tracked save probe as described in
[`inframe-re.md`](inframe-re.md). The tool invokes `gsim grid` three times per
pass count, checks byte-identical outputs and fixed cells, and compares them
to three reference seeds; RNG-floor ranges use all three seed pairs. The
reference also freezes density-3 cells and checks mass and fixed positions.
The GPU pass counts `f` and `4f` are separate calibrations, not a demonstrated
equivalence to a real game frame. `--savegrid` skips the synthetic equilibrium
run. Artifacts are written to `--out` (`results.txt`, raw outputs, diff images).
This is an offline density projection, not live game execution or a comparison
against the lifted game.

Synthetic artifacts default to `build/gpu-sim-fidelity/` (`results.txt`, diff PPM/PNGs).
Headline (2026-12-17 run): at f60, GPU-vs-reference drift is at the
reference's own seed-vs-seed RNG floor for basin/rain/cascade; settled
(basin equilibrium) category drift is ~1.5-2.7% of window cells, driven by
the drift-into-liquid rule difference at lava/water interfaces. The
definitive live-game fidelity still needs a direct comparison with the game.

On the decoded `world_1024_512` water-only projection, f60 versus p60
gave 0.11% (0.09–0.12%) sampled-category drift and 6 (6–7)/128 differing
lines under the ge75 model; the three reference seed pairs gave 0.10%
(0.10–0.13%) and 5/128 lines. At f600/p600 the corresponding figures were
0.11% (0.11–0.12%) and 5 (5–6) lines versus 0.07% (0.06–0.07%) and
4 (3–4) lines. These are of comparable magnitude, not proof that RNG is
the only source of drift. The chunk has no lava, so it cannot exercise
the lava/water interface rule difference. For context, a new 512² synthetic
basin run at f60/p60 measured 0.43% (0.42–0.43%) and 55 (53–55) lines,
against 0.51% and 54 lines for its single seed-pair floor; the worlds and
floor sampling differ, so this is context rather than a controlled ratio.

## Save-world parser front-end (`savegrid.swift`)

Inventories the owner's `save00/world/` petri files and verifies framing
(`[u32 payloadBytes == filesize-8][u32 fieldB][payload]` — 58/58 files OK).
The cell grid lives in `world_<x>_<y>.png_petri` (512×512, u16 material
index + bit15 extra array per the lifted rasterizer) in the engine's
custom petri bitstream, which is **not yet decoded** — `--grid` refuses
(exit 1) rather than fabricate cells. Findings + identified lifted
functions are documented in the `savegrid.swift` header.

```sh
swift poc/gpu-sim/savegrid.swift            # inventory + framing report
swift tools/noitaforge.swift gsimgrid       # same, via dispatcher
swift tools/build.swift gsimgrid            # build the -O binary only
```
