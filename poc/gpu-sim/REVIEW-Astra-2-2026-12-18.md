# GPU sim review 2 — Astra, 2026-12-18

**Close item 4 as a live integration demonstration. Keep writes experimental.
Start item 5 by finding a safe batch and pricing it, before building Replace.**
The result does land on live objects. The bar in [review 1, verdict 1](REVIEW-Astra-2026-12-17.md#verdict-on-track-with-corrections)
was higher: fail closed **before mutation** and prove update ownership. B
doesn't clear it. The biggest miss is treating a pooled job receiver as a
world singleton. The biggest opportunity is to stop doing work for fire
that a liquid-only replacement could never displace.

Basis: `94bc769`, [Outcome 5](inframe-re.md#outcome-5-the-result-lands--the-writeback-is-installed-proven-measured),
[EXECUTION-MODEL items 4–6](../../docs/EXECUTION-MODEL.md#next-steps-in-order)
and [QUEUE update 9](../../docs/QUEUE.md#L150-L165). I checked the installed
code, Steam `808d2a0a…` image, saved logs, census and images, reran `checkdump`
and independently walked its input. No new game launch or timed rep. Paths
under `build/` are local evidence.

## 1. The six corrections

1. **Opt-in — resolved at the runtime switch.** `gsimrt.m:1436–1467` requires
   both `NOITAFORGE_SIM=gpu` and `NOITAFORGE_SIM_WRITEBACK=on|gpu`. Missing,
   misspelled or `off` writes hold (`off` gets a misleading “unknown”
   warning). `gpu` alone is safe again. Two small leaks in the experiment
   controls: the GUI bench inherits an exported writeback variable when
   selecting `gpu` (`SetupApp.swift:1535–1546`), and `dev.swift:1520–1522`
   records both arms as `knobs=[1 gpu]`. Clear it for a shadow preset and
   record the effective mode, passes and cap. Opt-in doesn't enforce a
   scratch save, a running world tick or one commit per tick.

2. **Receiver — right class, wrong proof of ownership.** The trace really
   finds `2b1d2610 → 34432310 → 2def5010` (`inframe-live-wb-final3.log:1591–1618`).
   Rechecking vtable `01017b24` and `[[receiver+45c]+8]` is useful. But
   “the `0070cc00` world argument is captured by construction” is false.
   `rt_find_tworld` returns at the **first** match, then `S.twLogged` caches
   one receiver for every chunk and run (`gsimrt.m:561–632,1409–1429`).
   “Two hits” is a prefix of a scan, not a uniqueness count.

   The Steam code gives a more useful test than another scan:

   - `0072956b–007295cc` allocates `0x598` bytes and calls `00729900` **or**
     pops a receiver from the `01207c90/94` pool and calls `00729eb0`.
     `007295d5–00729603` sets region fields; `007297d5` stores the pointer
     in a map node. `0072996d` installs the vtable; the scan's `00729c5c`
     immediate is in teardown (`00729c60` clears `+45c`).
   - `FullUpdate` takes `this` in EDI and passes it at `0072a5df/0072a699`.
     At entry `0072a15e–61` calls `0047da20(this+8)`: **15 records, stride
     `0x48`, zeroing the four fields at both `+08` and `+128`** (records
     0 and 4). `0072b080` expands `+480..48c`; `0072a73d–cf` folds those
     bounds into `+570..57c`; the driver reads the latter per receiver
     at `007284a4–cb`. B writes at present, after that path.

   So a real store can miss this tick's merge, be cleared next update or
   affect another region. Trace `(tick, job, bounds, this, grid)` through
   `0070cc00`, dirty/aggregate consumption and reset. Commit in the owning
   context. This also retires a crash risk: `rt_plausible` fixes the observed
   stack-field case, but the fallback scan still does `g ? rd32(g+8) : 0`
   and `if (g && rd32(g+8) …)` without it (`:621–626`); the proof even
   dereferences `g=574`. Skipping stack **scan addresses** doesn't validate
   the pointers found there.

3. **AL and layout — byte fix resolved; branch evidence and gas aren't.**
   `:1009–1038` matches the `test al,al` sites at `0070cc57/8f/ca` and
   the two liquid accumulator layouts. Fire `010096e0` has `+54=00709fc0`;
   it no longer gets liquid `+21/+24` writes. But the Steam RTTI row for
   **CGasCell `01007bcc` is `+4c=0070ab80, +54=0070a670`**, as
   [Steam recon](steam-grid-re.md#L17) said. Outcome 5 and `:519–531`
   require fire's `00709fc0` for gas. Real gas would reject the batch.
   Keep it excluded unless needed. `unsupported=0` doesn't exercise it.
   The three setters return true; `removals=0` is expected. No per-branch
   counts or comparison of live accumulator deltas against guest moves
   establish that both paths ran. Fire setter safety doesn't establish
   fire movement semantics.

4. **Log — concrete bugs fixed; “any incompleteness” still too strong.**
   The u64 stride, 40-bit key, `rec = mv + p*n`, stone holes and wholesale
   rejection on detected overflow, holes, unknown setter and material drift
   are real. `gsim_gpu_create` still caps area at `16,777,216` (`gsim.m:1358`);
   a 5120² key fits, that sim doesn't. `gsimrt.m:871–892` trusts the sparse
   source, direction and uniqueness, skips an out-of-range destination and
   never requires `rec[i] == m` or accounts for omitted entries. Reject bad
   geometry, duplicates, null movers and missing records before stores.
   `NOITAFORGE_SIM_DUMP` also writes `dc/dl` before checking for absent
   sparse buffers (`:762–775,857–865`; e.g. passes >1024). See the negative
   controls below.

5. **Transaction — partial; generation and postconditions still open.**
   Phase A rereads chunk pointers, bases and slots and walks expected
   materials. Phase B checks slots and coordinates **before** each swap
   (`:993–1005`), not after its callbacks. Bad initial coordinates first
   touched late can leave a committed prefix. Same address, material and
   coordinates can describe a new object. Neither flags/eligibility nor a
   generation token is pinned. Liquid `0070cdb7` can call through `+3c`;
   pending zero at entry and matching pointers don't exclude re-entry.
   A false displaced setter changes the sequence but replay continues.
   Preflight all first touches, restrict callbacks to proven cases, verify
   both objects and effects on return, and stop the trial on an unexpected
   outcome. Never rerun the guest over a partial commit.

   Hash bases now agree. Across swaps the key is origin, extent and chunk
   **count** (`:1345–1364`), not world/table/chunk generation; skips can
   intervene. `PASS` tests pointer delta zero. There is no independent
   idle signal or failure on nonzero delta. The five quiet lines are
   reported from an overwritten log; the final proof and three finished
   bench logs show no such PASS. Preserve a controlled no-update pair
   with unchanged generations and fail on any change. `snapshot v1` prints
   `S.predSum` (the **after** hash), not the initial checksum or an exe ID.

6. **Census — wider sample resolved; admission on paper only.**
   `build/gpu-sim/census-run1.txt:45,67–68` has `255 418466 10
   gem_box2d_yellow_sun 8`, **also** `450 1538 6 sand_static_bright 10`
   and `463 1819 8 spark_red 1`. Those three sum to the entire 421,823
   mismatch, not just gem/box2d. Fire and water densities match; names
   come from XML, not a second live lookup. No `lava` row in the surviving
   censuses. `:1275–1287` selects `S.dens[id]` before the diagnostic
   comparison; a wrong in-range id still moves. `main.c:431` checks the
   exe against its lift, not this layout against a Steam allowlist. Bind
   writes to the supported image and positive live id/name, class and flag
   checks including children/mods. Unknowns stay guest-owned.

**Verdict 1 remains open.** The switch fails closed. The transaction and
update boundary don't. Don't widen live writes on the strength of these runs.

## 2. What EXACT buys

`build/gpu-sim/inframe-live-wb-final3.log:24048` confirms **1,826 runs /
2,147 swaps, 112,848,026 events and as many applied**, zero listed failures.
That means the accepted lists ran through the apply loop without a detected
failure. `wbEvents` and `wbApplied` accrue together **after** the mid-fail
return (`:1044–1084`); even a committed prefix would be absent from both.
Count produced, rejected, committed and verified separately. `midFails=0`
matters. Equality alone doesn't prove completeness, identity or side effects.

`wb reproject: EXACT` is a useful **live density** check at four milestones.
Run 1 checks 10 × 512² = **2,621,440** resident slots, prints the **4,194,304**
box area, skips holes and never compares live pointers to `S.replay`
(`:1097–1119`). The apparent mass jump `4049436.8 → 8768028.8` is exactly
six stone holes × 512² × 3; compare like masks. White in the PPM means
`snap != replay` (predicted net change). The held image is rewritten at
exit, the overlay only at milestones. The surviving pair differs at 19,635
pixels, **11,645 outside white**. Save one tick's input, prediction and
independently reread result together.

I reproduced `checkdump`'s 60 EXACT passes on `live-scene.bin`. The dump
matches the earlier debug capture (`wb-dbg19.log:1562–1609`, whose runtime
rejected the batch), not final3's 31,585-event first run. Two further checks:

- **Positive:** sorted raw sparse `(index,direction)` against every nonzero
  dense byte per pass: 183,764 records, 3,407 mutual duplicates, 180,357
  exchanges. Tagging each initial slot uniquely, simultaneous partner/chain-
  head assignment and raster swaps agreed after every pass, including 96
  exchanges across 512 boundaries. These are slot tags, not guest pointers.
  **170,404 (94.5%)** replay movers were density 0.25, **46,747** exchanges
  were 0.25↔0.25, **zero lava**. The equal-density case here is fire/fire,
  not water/water (`move_of` requires `side < WATER`).
- **Negative:** in memory only, replaced sparse pass-0 `2738940→2738939`
  with a duplicate of `2693886→2693887` (disjoint fire/fire pairs).
  **All three EXACT lines, rc=0**, despite a different permutation.
  Separately zeroing pass 0's sparse count printed `DIFF (dense 4880 events,
  sparse 0)` **and returned 0**. `gsim.m:895–940` compares counts and float
  tables; `:1595–1600,1674–1678` only prints sparse failure. Make both
  controls fail, compare records and tags, and gate live post-store identities.
  The 19/19 and 24/24 harness checks don't check these log verdicts
  (`harness.swift:332ff`). Exact samples don't prove the `smAny` race or
  packed `WkPrev/WkN` alias benign; remove both before relying on determinism.

## 3. Price the batch, not another full-box run

The jungle records `build/benchbatch/20261218-{031915,032144}` support
15.28 → 53.73 ms work, 63.40 → 18.82 fps. Median of the three per-rep
work p95s: **22.99 → 65.10 ms**. Holding the observed increment fixed now
requires **38.45 / 15.28 = 252%** displacement, versus A's 66–116%.
Even deleting the entire baseline leaves a 23.17 ms deficit; cut **over
60%** of the increment just to fit that impossible budget. Real removable
time is smaller. This rules out transplanting B unchanged, not replacement.
The ~19.6–19.7 ms over A is cross-window, with different logs, hole policy
and subsequent world state. The residual isn't measured guest feedback.

All eight post-startup milestones in `032144/jungle_*.fps.log`, 2048²:

| Timed span | Median ms (range) | Scale vs +38.45 |
| --- | ---: | ---: |
| `wb` | 10.99 (9.46–12.73) | 29% |
| ↳ apply, including replay reset | 1.68 (1.22–2.21) | 4% |
| ↳ post, prediction copy/hash | 3.93 (3.90–3.97) | 10% |
| `gpu`, encode through synchronous completion | 12.84 (9.41–18.83) | 33% |

Scale only, **not** an additive frame breakdown. These are milestone samples,
not paired perfbench marks. `wb` omits projection, snapshot and next-run
delta/hash. `gpu` includes queue/wait, excludes input copy, wake reset and
readout (`gsim.m:1418–1496`). `total` starts after projection and ends before
writeback. Main-thread CPU rose 27.70 ms; the remaining 10.75 ms difference
of medians isn't a GPU timer. The 1,786/2,835 rep includes startup; don't
apply that ratio to the 1,800 measured frames. Keep `TIMEOUT=600` for margin:
the scored intervals took 95–97 s; `024544/jungle_1.txt` stops advancing
at +1260 despite 5,514 frame samples. A stalled run needs a progress check.

## 4. Item 5, play-test, then item 6

1. **Measure ownership first.** Instrument `00726340`, `0072a150`, all three
   liquid bodies, `0070b200/0070cc00` across inline, cached and worker paths.
   Start with one isolated verified water region plus read halo; leave fire,
   reactions and unsupported work lifted. Measure eligible critical-path time
   and suppress only that work for one restored tick. Trace the first dependent
   read: both `+54` calls feed `00863fd0` immediately (`0072a5f1/0072a6ab`).
   If correct batching needs a round trip per cell, stop.
2. **Run the live probe with those hooks, before choosing rules.** Supported
   horizontal lava/water, water/water and water/air controls; record opportunities,
   attempts, flags, rolls, swaps, identities and settling over repeated matched
   ticks. Zero opportunities is inconclusive. Fix `fidelity.swift:400–414`
   now: Steam accepts null and two early-out cases without rolling, otherwise
   uses `214013,2531011`, rejects `%101 < 75`, then tests flags/density.
   Trace subsequent `world+4` consumers, including fire (`00709fe8–fc`).
   Correcting Swift doesn't preserve the stream when guest calls disappear.
   Use stable world coordinates, tick and persistent wake reconciled with edits.
3. **Time a no-store B on the same accepted work.** Same mask, logging and
   preflight; separately time projection, CPU encode, Metal start/end, exposed
   wait, readout, validation, apply, diagnostics, inline work and barrier tails
   inside bench marks. Use active rectangles at measured cadence. Move full
   hashes, wake unpack and dense proof logs off the hot path once equivalent
   checks exist (240 MiB dense writes per 2048² × 60). Keep safety checks.
   Stop if the cheapest safe bridge already costs the removable time.
4. **Play-test in two stages.** Shadow shows guest physics slower; inspect the
   held PPM. For B, after the ownership fixes, use `NOITAFORGE_SIM=gpu`
   plus `NOITAFORGE_SIM_WRITEBACK=on` on a disposable copy. Add a
   **one-shot on the next real update** and a
   tick/region/owner/verified-moves readout. Breach a marked pool at a seam,
   compare the next draw against the same save held, pause/inventory (zero
   commits without updates), resume, stream out/back, save/reload and quit.
   Extra settling is expected; today's swap hook can run while paused. This
   is the visible smoke test. Reserve gameplay judgment for exactly-once
   Replace at normal pacing and matched ticks, mixed fluids, fire and digging.
5. **Gate Replace and decide.** `build/check/launcher.log:12554` says
   `runs=0 swaps=2980` even with `wb=1`. Require an in-world f600 seedprint,
   nonzero accepted coverage, no double/missed updates or invariant failures,
   and explicit guest-relative fidelity tolerances. Compare Guest vs Replace
   directly, interleaved same-build/save/mods, uncapped heavy and jungle,
   flood control. Include skips/fallback, coverage and p95. Require a repeatable
   win beyond noise without material jungle/tail loss. Otherwise keep lifted
   default. P6.8 stays parked pending a combined render/compute timeline.

## Verdict: ON TRACK WITH CORRECTIONS

1. Replace the receiver scan with tick/region ownership and prove effects
   reach their consumers before reset.
2. Make the identity and failure gates real: negative controls, verified
   families, whole-batch preflight and live postconditions.
3. Price a liquid-only batch against suppress-only while running the live
   probe. Build and play-test Replace only if that budget closes.
