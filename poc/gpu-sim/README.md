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

## Known issue: branchless kernel diverges on fire

As of 2026-12-17, `GSIM_BL=1` is **exact** on the fire-free single-mode world
but **diverges on every fire scene** (basin/rain/cascade/columns). In
`gsim.m`, `move_of_bl`'s `liquid` test (`0 < me < STONE`) includes fire
(density 0.25), so fire falls/drifts there; `move_of` lets fire only rise.
Mass stays conserved (still a permutation) — only fire's arrangement differs.
Run `swift poc/gpu-sim/harness.swift --bl` to see it as a failing check; the
default suite excludes it. (Engine fix belongs to `gsim.m`, not the harness.)

Background: `docs/EXECUTION-MODEL.md` (the 88% CPU-bound cell sim, determinism
answer, integration path). The harness header comment documents exactly what
each check asserts.
