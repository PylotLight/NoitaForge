# Execution model: the cell-sim ceiling and the GPU compute path

The strategic record for "what could move the frame's real ceiling." Written 2026-12-17 from the
option sweep, the `poc/gpu-sim` POC (two stages, measured), the seedprint gate analysis, and the
integration recon. Cross-referenced by P6.8 (the next-gen renderer) and P7.11 (cross-platform) in
IDEAS-AND-PITCHES.md — both of which were aimed at the wrong ceiling, which is why this doc exists.

## The ceiling is the simulation, not the renderer

The frame is CPU-bound, and the CPU-bound part is the falling-sand cell simulation:

- Lifted noita code is **88.1% of busy samples** after Phase 11 (PROFILE.md:167-178). The dispatch
  bucket that ate 13.3% is gone (0.5%); Box2D's spin-wait is gone (XMM-in-locals); nap20 + QoS
  landed. What remains is the per-cell work itself: liquid flow `F_0070a520` (14.3%), the neighbour
  "can it move?" test `F_00709960` (9.9%), `GridWorld::RenderTiles` `F_00722cd0` (5.9%).
- **It is not core count.** The 9 job workers run 33-49% busy each; main waits at the 4
  checkerboard-pass barriers (PROFILE.md:35-43, :98-102). PROFILE.md:123-125 names the only lever
  left: *"shorten the chunk jobs themselves, since the passes' length is the per-cell code's speed."*
- **The GPU is idle.** GPU-busy is 4.41-5.28 ms against an ~8.7 ms frame (METAL-POC.md:48), and
  supersampling is a recorded dead end precisely because adding pixels changes nothing — the frame
  is CPU-bound, so there was no GPU headroom for the *renderer* to use.

P6.8 (replace the lifted GL renderer) was aimed at the draw path, which is 1-16% of the frame
depending on scene (GL bridge + driver 0.7%; Render `F_006b3ae0` 14.3% of *main's* busy in jungle).
The renderer replacement was never worth the XL for that share. The simulation is the ceiling, so
the question this doc answers is: **which execution model could move the 88%?**

## The five options, assessed

| # | Option | Verdict | Why |
| --- | --- | --- | --- |
| 1 | **Finish the lifted-code lane** — `--slots` port, XMM-reload summaries, direct-IAT (PROFILE.md:265, system-improve.md B2) | floor-clearing, not a ceiling-break | Scoped, has oracles (difftest/survey ratchet), precedent (regsum/IC/ThinLTO took dispatch 13.3%→0.5%). But PROFILE.md:264 calls it *"a long tail of ordinary lifted code with no single subsystem left to target."* Real, bounded, ~5-8%. |
| 2 | **Host-replace Box2D** | medium, contained | The one big lifted third-party lib with a clean contract (`b2World::Step`), a measured cost (9.8% of busy post-fix, single-threaded in jungle, PROFILE.md:222-225), and a known lifter pathology (double-precision scalar SSE + MEM aliasing). Catch: determinism — its step order/QPC timers are lifted behaviour a host port must reproduce bit-exactly. |
| 3 | **GPU compute sim** | **the structural ceiling-breaker** | The only option that attacks the per-cell ceiling without leaving the "runtime is ours" thesis. Guest memory is already host memory (zero-copy, ENGINE-SURVEY.md:251-270); the GPU is idle; the game's own 4 checkerboard passes are a natural kernel decomposition. **Proven viable — see below.** |
| 4 | **Native sim rewrite** | barred as default, open strategically | *"the pixel physics sim is the game's soul and stays lifted"* (IDEAS-AND-PITCHES.md:351), and the revealed preference backs it (lifted FMOD *became* the default over the native engine, QUEUE.md:99-104). Multi-year; needs a new oracle; trades away "any noita.exe lifts." |
| 5 | **Runtime x86 JIT/emulator** | wrong motive for perf | The parked note's payload is *distribution* — "a shipped binary simply load[s] user assets with no local build" (APP-VISION.md:66-67) + the cross-platform door (P7.11). For frame speed, APP-VISION item 4's logic applies: clang+ThinLTO already ships excellent code; a JIT must beat the product's own toolchain and doubles the parity surface. |

The strategic read: options 1-2 fit the repo's grammar (parity-proven, bench-laned) today; option 3
is the only structural ceiling-breaker inside the thesis; options 4-5 are the multi-year doors the
docs park deliberately. **Option 3 is the one to prove.**

## The POC: a Metal compute sim, measured

`poc/gpu-sim/gsim.m` runs the falling-sand liquid CA **both** ways — a CPU scalar loop and a Metal
compute kernel — over the same grid, ping-ponged for N passes, compared for identical output and
timed. Two stages, both measured on this machine:

**Stage 1 (fall + receive, single liquid, no RNG):**

| grid | CPU scalar | Metal compute | speedup | output |
| --- | --- | --- | --- | --- |
| 256² | 3.79 ms | 0.92 ms | 4.1× | EXACT |
| 512² (Noita's chunk scale) | 14.81 ms | 1.35 ms | **11.0×** | EXACT |
| 1024² | 59.45 ms | 2.91 ms | 20.4× | EXACT |
| 2048² | 243.88 ms | 10.31 ms | 23.7× | EXACT |

**Stage 2 (added the game's real mechanics — the 1-in-3 LCG sideways drift via a position-seeded
hash, plus a second denser material, lava, so the density cascade is exercised):**

| grid | CPU scalar | Metal compute | speedup | output |
| --- | --- | --- | --- | --- |
| 512² | 18.16 ms | 2.75 ms | **6.6×** | EXACT |
| 2048² | 242.80 ms | 17.23 ms | 14.1× | EXACT |

Two honest readings:

- **The CPU reference is a tight scalar loop** — *faster* than the lifted sim, which carries vcall
  dispatch, register sync and the MEM-aliasing overhead. So the GPU's edge over the **real** sim is
  ≥ the measured number; the POC is a lower bound.
- **The speedup is branch-bound, not memory-bound.** Stage 2 cut the speedup roughly in half because
  the CA's data-dependent branches (fall/drift/stay, drift direction) serialise within a GPU warp,
  and the neighbour-check rule recomputes `move_of` per neighbour. The GPU's share of the frame more
  than doubled (1.35→2.75 ms at 512²) while the CPU's rose 23%. Both costs are optimisable
  (compute `move_of` once into a side buffer; a branchless or move-grouped formulation), so **6.6×
  is a conservative floor, not a ceiling.**

## Determinism — answered, and it was never the pass/fail risk

The game consumes a **shared LCG** in cell-update order; a GPU has no equivalent order. Two answers:

1. **The gate doesn't test the sim's RNG.** `tools/seedprint/init.lua` splits its fingerprint into
   `seed`/`procedural`/`random`/`libm` (the "must match" set — world seed, procedural RNG, **Lua's**
   RNG, libm; *"engine and Lua arithmetic that doesn't depend on the world"*, lines 15-31) and
   `f1`/`f60`/`f600` (coarse terrain+entity snapshots, lines 41-60). `determinism.swift:214-228`
   *reports* the f-snapshot diff count rather than failing on it. The liquid sim feeds only the
   tolerated snapshots, never the hard set. So the sim's RNG divergence cannot fail the gate.
2. **A position-seeded RNG is order-independent — proven.** The POC's drift roll is `hash3(x, y,
   pass)` (a cell's randomness depends only on its position and pass, never execution order), so
   **CPU and GPU match bit-exactly (maxdiff 0) at every size.** Reproducibility is satisfied; the
   shared-LCG order has a clean parallel equivalent.

What remains is *fidelity*, not pass/fail: how far the GPU sim's liquid drifts from the lifted
sim's in the f-snapshots. That is a measured question for the tranche, not a blocker.

## The integration path (real cell data) — the next tranche

The POC runs on a synthetic density grid. The game's real grid is an OO structure, and bridging the
two is the integration work:

- **The grid** is `Grid::GetCellPtr(x, y)` over a **512×512 chunk table of cell pointers**; a
  missing chunk yields a shared empty cell (PROFILE.md:67). A cell is an `ICell`/`CLiquidCell`/
  `CGasCell` object — vtable, material pointer, flags — with the material's **density at +0x15c**
  (PROFILE.md:64). A swap (`F_0070b360`) *moves the pointers, updates the cell's x/y, wakes the
  neighbour* (PROFILE.md:69).
- **Read path**: walk the chunk table, deref each cell pointer → material → density, build a dense
  W×H array. The guest data is already host memory (one 4 GiB mmap, zero-copy), so this is a
  straight read, no marshalling.
- **The impedance mismatch**: the game's cells are objects with flags/wake-bits/material refs; the
  GPU sim wants a dense density grid. The writeback must map density changes back to cell objects —
  either driving the game's own swap/wake path or updating materials in place. This is the hard,
  RE-heavy part (the Grid object's address, the table layout, the swap calling convention).
- **Feasibility**: tractable but a real tranche — it is *not* a POC-shaped job. The MVP therefore
  ships the engine + harness on synthetic worlds, with the live-game data path as the documented
  next step.

## The MVP and the decision

**Decision: option 3 is proven viable and is the bet to take.** The two things that could have
killed it are answered — it is *feasible* (the optimised engine clears a CPU scalar reference
tighter than the lifted sim by roughly an order of magnitude at Noita's own 512² scale, growing with
grid size) and *deterministic* (position-seeded RNG, exact CPU/GPU parity, gate-safe). The
divergence claw-back and the full semantics (mass-conserving cascade, settle/wake, multi-material)
have landed; what remains is bridging the live cell grid.

The MVP (`poc/gpu-sim/`) is built and testable:

- **Engine** (`gsim.m`, ~980 lines): the full liquid CA — fall, 1-in-N gas drift (fire included:
  its 0.25 sits inside `(AIR, STONE)`, so fire takes the liquid rules and the rise branch in
  `move_of` is unreachable dead code), wake-settle, and a mass-conserving cascade — on a
  position-seeded RNG, with the `move_of`-once optimisation and a `dump`/`world` PPM visibility
  path over four scenes (basin/rain/cascade/columns). CPU≡GPU is bit-exact (grid AND wake) with
  mass drift exactly 0 at every size, and the liquid comes to rest (a 256²×2000-pass run reaches
  awake 0/0). The `move_of`-once + divergence work recovered the stage-2 loss: harness medians of
  3 reps run 14.7× at 512², 30.8× at 1024², 21.6× at 2048² (scenes 10-19×) — the GPU wall-time is
  still noisy enough (thermal/clock, not code) that the harness flags several rows indicative-only,
  so the robust claim is "about an order of magnitude at Noita's chunk scale, growing with size,
  exactness everywhere." The branchless kernel (`GSIM_BL=1`) was fixed in the same tranche: it had
  carried a gas-rise line the branchy path never executes (the rise branch is dead code), so fire
  rose where branchy stays; folding `move_of_bl` onto the live path makes it bit-exact on every
  scene (`--bl` 24/24). An interleaved 5-rep A/B shows no consistent BL-vs-default winner within
  machine noise — branchless is a correctness mirror and measurement knob, not a speed win, and
  the default path stays default.
- **Harness** (`harness.swift` + a `gsim` build verb): median-of-3 timing with min–max, an exactness
  gate on every rep (grid + wake + mass), pixel-level mass conservation, run-to-run determinism, and
  visual artifacts (`build/gpu-sim/contact.png`, per-scene before/after, `results.txt`). 19/19
  checks pass (24/24 with `--bl`, the branchless kernel); `swift poc/gpu-sim/harness.swift` runs
  the whole suite, and `swift tools/noitaforge.swift gsim` is the same suite through the
  dispatcher.
- **Integration**: documented above; the live-game data path is the tranche after the MVP.

This upgrades the Metal solution from render-only to render **+ compute** — the first time a Metal
path in this repo does simulation rather than presentation, and the first structural attack on the
88% ceiling that keeps the "runtime is ours" thesis intact.

## Next steps, in order

1. ~~Land the MVP engine + harness; measure the optimised speedup~~ — done; the divergence
   claw-back landed and the harness medians it (see the MVP section).
2. ~~The branchless kernel's fire divergence (`GSIM_BL`)~~ — done (eefc619): `move_of_bl` now
   folds the live path (its rise line mirrored dead code); `--bl` is 24/24. The interleaved A/B
   says branchless buys no measurable speed, so it stays a correctness mirror, not the default.
3. ~~The fidelity question~~ — measured (Ember, 2026-12-17, 61080f4): the four gsim scenes
   seeded into BOTH the GPU engine and a new Swift lifted-rule reference CA
   (`poc/gpu-sim/fidelity.swift`, `swift tools/noitaforge.swift gsimfid`). At f60 the
   GPU-vs-reference drift sits AT the pure RNG-realisation floor in every scene — different
   random realisation, not different rules. By f600 it is ~2× the floor (≤1.4% of window cells
   for basin/cascade), and the settled-state gap (~1.5-2.7%, concentrated at the lava/water
   interfaces) traces to one documented rule difference: gsim drifts only into gas while the
   lifted density-only can-move lets lava swap sideways into water. The gate's tolerated column
   has no numeric threshold (determinism.swift prints differing-line counts and never fails),
   so drift is reported, not gated. Caveat: the reference is a MODEL of the lifted rules
   distilled from the disassembly notes — item 4's live-grid hook is what replaces it with the
   real lifted code.
4. The integration tranche — now the **critical path to the full-game MVP** (owner 2026-12-17:
   "still waiting to get full game mvp here"; the same-day park is superseded): the live
   cell-grid read/writeback (the impedance mismatch above), gated by the determinism
   fingerprint. Done-when for the full-game MVP: the GPU sim runs on the live game's cell
   grid inside a real frame — read the real 512² chunk grid into the density buffer, run
   passes, write density back onto the cell objects — verified in one batched quiet launch,
   gated, with a measured frame-time effect on the real bench. Qwen owns the hook; the
   fidelity question (item 3) runs beside it and answers whether the rules approximate well
   enough for item 6 (the owner's call).

   **Status 2026-12-17: Slice A (read + run + hold) landed; Slice B (writeback) in
   flight.** The in-frame read point is ESTABLISHED, not refuted: the read point is the
   top of host SDL_GL_SwapWindow gated on streaming-pending == 0, failing closed
   everywhere else; the candidate root chain ([[0122374c]+10]+500) matches 104/104 with
   zero mismatches across ~6840 sampled swaps, and two consecutive idle swaps agree on
   checksum (quiescence proven at the boundary). The switch is installed:
   runtime/gsimrt.m/h + NOITAFORGE_SIM=gpu|off (fail-closed), weak hooks, atexit finish
   (2af94c0). One batched quiet launch: 5657 GPU runs / 5961 swaps, mass conserved,
   drift ≤0.022%, up to 630 awake cells at 2048², 12.5MB held artifact. Bench (jungle,
   uncapped, both mods): the sim adds +13.6–18.3 ms work/frame and halves uncapped fps;
   the independent [fps] source agrees. The census refuted document order — the live id
   space is two-pass (CellData document order, then CellDataChild REVERSE document
   order), which Slice B's writeback mapping rides on. Slice B: versioned snapshot +
   ordered per-pass move log, exclusive-access window, idle-swap checksum extended to
   the writeback, densities landing on the cell objects per steam-grid-re.md's contract.

   **Astra review 2 (2026-12-18, poc/gpu-sim/REVIEW-Astra-2-2026-12-18.md): item 4
   closes as a LIVE INTEGRATION DEMONSTRATION; writes stay experimental.** Slice B
   (bcabd60, a9cc4c1, 94bc769) clears the integration milestone — the result lands on
   live objects (1826 runs / 112.8M events, applied=all, reproject EXACT, the wb
   artifact verified distinct from the hold-only one) — but not review 1's
   transaction-safety bar: the threaded receiver is POOLED per job (a first-match scan
   plus a cached receiver is not ownership), a deliberately corrupted equal-density
   replay still passed every EXACT check, and the measured overhead (+38.45 ms
   work/frame; ~+20 ms over the hold-only arm) would need **252%** baseline
   displacement to break even. The corrections are the tranche in flight: tick/region
   receiver ownership with effects proven to reach their consumers before reset; real
   identity and failure gates (negative controls that fail, separate
   produced/rejected/committed/verified counts, resident-mask reprojection, live
   post-store identities); and pricing a LIQUID-ONLY batch against suppress-only —
   94.5% of replay movers were fire/fire at density 0.25 and zero were lava — before
   the full Replace arm is built.

   **Slice C landed (2026-12-18, 3c57235 → b28f9d1): the transaction clears the
   bar; priced, probed, kept experimental.** The ownership inventory replaces
   first-match (all 64 vtable-01017b24 receivers inventoried; grid-match stays
   operative because the tick/region rule has no data — owned=0, and the record
   says so); consumer brackets prove effects land before observation (dirty
   3108/3108; ACC moves only inside the commit window, accMoved=0 × 3108); both
   negative controls now fail; produced/committed/verified separated and equal
   (8,710,070 ×3) with every reject reason zero; reprojection runs against the
   resident mask with live-pointer comparison (EXACT 0/2,621,440); strict idle
   catches every change (strictFail=3107). The interface probe — crafted lava|water
   with water|water and water|air controls — settles at pass 111 with the
   gas-only rejections stratified. And the pricing verdict (Outcome 6): jungle
   movers are 97.7% fire / 2.3% liquid / zero lava; a liquid-only batch cuts
   mover work ~44×, but the bridge's verify/pred/post/GPU costs are per-cell not
   per-mover, and the bench still needs 252%+ displacement (13.55 → 57.80 ms
   work/frame). No batch closes the budget — the stop condition is taken and
   writeback stays EXPERIMENTAL, opt-in.

   **Astra review 3 (2026-12-18, poc/gpu-sim/REVIEW-Astra-3-2026-12-18.md):
   ownership still open; offline gates fixed, live gates partial.** The
   attribution test misreads the receiver fields — +540/+544 are indices and
   +548/+54c their shifted origins, not widths (all 256 logged rows satisfy
   (c,d) = 64 × (a,b); the chosen final5 row gives two empty intervals; 63/64
   final5 bounds are zero) — so owned=0 can't disprove job ownership, and the
   brackets prove local state, not delivery (the dirty rect could already
   contain the bbox; an empty fold is consistent with never-folded; ACC equal
   endpoints hide reads and resets). The offline gates reproduce (both negative
   controls fail: rc=2, DIFF 4880/4880 and 4880/0), but live: produced counts
   after rejection with no independent dense coverage, verified and applied
   both follow postOK so a failed postcheck's write is in neither count, the
   census binding detects drift not initial identity, and strict idle has no
   controlled pair (runs=0 under strict). The decision: writes stay
   research-only; further live writes gate on real job ownership (this at
   0072a150 + the world argument at 0070cc00, keyed by tick/job/source,
   through submission/join and reuse), consumer delivery, and pre-mutation
   completeness — the cached receiver is not authority, and the full-memory
   scan retires from commit selection.

   **Slice D landed (2026-12-18, 42b8d3b → 763a124): the record corrected,
   the decision held.** The attribution coordinate reading is fixed
   (+540/+544 indices; +548/+54c ×64 shifted origins — the runtime checks
   the relation: 64 ok, 0 bad; bounds re-read live per event). Jungle now
   has data — owned=337, multi=426 of 123M — thin, so grid equality stays
   operative and the full-memory scan remains a diagnostic; it retires from
   commit selection on a reopening tranche, not now. The pre-mutation
   completeness gate landed (independent dense coverage before any store,
   full source-index/direction/row-boundary checks, explicit null-mover
   rejects, mutations counted before verification, predSwaps tested); the
   equal-density control joins the checkdump fixtures — all three fail as
   required. Consumer delivery and the controlled idle pair stay owed.

   **Review 4 corrects the inference (2026-12-18): the scan still selects.**
   The coordinate correction holds (256/256 shifted origins across final7
   and the three inventories) — but the relation test runs once at
   insertion and tests none of the four words the containment test uses;
   the test counts (0,0,0,0) as owning pixel (0,0) and 63/64 rows start
   that way, so active membership can't be inferred from a range
   comparison. All 337 single + 426 multiple attribution hits are by run
   600 and don't rise over the remaining 90.4M events — destination
   overlap with a capped sample. And "the scan stays a diagnostic" was
   wrong: first-match still selects, and final7 logs the memscan receiver
   at [COMMIT]. The authority retires before any more write trials; Slice
   E corrects the record.
5. The replacement milestone (Astra's review, 2026-12-17 —
   poc/gpu-sim/REVIEW-Astra-2026-12-17.md): Slice B proves the guest objects survive a
   GPU-directed move; neither B nor A shortens a single guest chunk job. The missing step
   between integration and the default-path call is measuring REPLACEMENT: instrument the
   chunk-job submission/join path (00726340) and the movement bodies under 0070c6e0 (build-
   specific lifter guard; rt_hook misses inline-cache direct calls), then run four arms —
   Guest (baseline + live oracle), A/B (shadow: guest then GPU held/committed), Suppress-only
   (diagnostic bound on removable time, same starting state per sample), Replace (GPU only for
   accepted work; the guest once elsewhere) — interleaved, one quiet batch, uncapped, in heavy
   AND jungle (flood as the liquid control). The shadow cost is already measured (+13.6–18.3
   ms/frame: guest update + resident-box walk + 60 dense passes + synchronous Metal wait +
   readout, no writeback, no avoided work); holding that fixed, the GPU path would have to
   displace ~66–116% of the corresponding baseline work just to break even, so the replace arm
   must show the net win DIRECTLY — do not subtract two independent medians. Re-profile both
   scenes on the current build first: the 88.1% figure covers all lifted code including
   RenderTiles, and the sharper evidence is the chunk barrier (0.80 ms jungle vs 12.6 ms heavy).
   Gate: a repeatable win beyond session noise with no material jungle/tail regression, skips
   counted in the product number. If the only safe split needs a GPU round trip per cell, stop:
   there is no batch to accelerate.

   **Review 2 reshapes this (2026-12-18): price the batch FIRST, build second.**
   The 252% break-even rules out transplanting B unchanged, not replacement — 94.5%
   of the replay movers were fire/fire at density 0.25 and zero were lava, and a
   liquid-only batch never does that work. The order now: (a) measure ownership —
   instrument 00726340 / 0072a150 / the three liquid bodies / 0070b200+0070cc00
   across inline, cached and worker paths, on one isolated verified water region
   plus its read halo; if safe batching needs a round trip per cell, stop;
   (b) price a liquid-only batch against suppress-only while running the live
   lava/water probe with those hooks (fidelity's RNG constants fixed to Steam's
   214013/2531011 with the %101<75 reject, null accepted without a roll);
   (c) time a no-store B on the same accepted work with bench-marked breakdowns
   (projection, encode, Metal start/end + exposed wait, readout, apply, barrier
   tails) and active rectangles at measured cadence — if the cheapest safe bridge
   already costs the removable time, keep this experimental; (d) play-test in two
   stages — shadow (guest physics slower, held PPM inspected), then opt-in write
   on a disposable save with a one-shot on the next real update and a
   tick/region/owner/verified-moves readout (breach a marked pool at a seam,
   pause/inventory, resume, stream out/back, save/reload, quit); (e) only then
   exactly-once Replace at matched ticks with the in-world f600 seedprint gate and
   nonzero accepted coverage. Build and play-test Replace only if the budget
   closes; otherwise the lifted default stays.

   **The gate resolved (2026-12-18): the budget does not close.** Outcome 6's
   pricing is the answer — a liquid-only batch cuts the mover work ~44×, but the
   per-cell bridge costs don't scale with it and 252%+ displacement is still
   needed. Per this item's own stop condition, Replace is NOT built and the
   lifted default stays: the compute sim ships experimental, opt-in. What this
   item still owes the play test: stage (d), the two-stage inspection (shadow,
   then opt-in write on a disposable save) before the owner's call; the
   exactly-once seedprint arm of (e) is moot unless a future scene mix reopens
   the budget.

   **Review 3 revises the gate (2026-12-18): stop this implementation; the
   general test wasn't run.** The corrected arithmetic — holding the +44.25 ms
   increment fixed needs 326.6% displacement (median of rep p95s 18.27 →
   69.63; fps 70.77 → 17.64), and even deleting the entire baseline leaves
   30.70 ms to cut. The mix: 16,137 of the liquid events were run-1 samples
   before the jungle window; the nine later milestones give 0.394% liquid
   (3,324 of 844,173), and the fam telemetry read original field labels after
   earlier passes moved objects. The floor: per-row medians verify 2.06 /
   pred 4.61 / apply 5.82 / post 4.11 / gpu 11.66 — the sum excluding apply
   is a 23.25 ms median, not 10–15; dropping all pred and apply still leaves
   18.05 ms, and the samples omit projection, entry hash, transfers/readout
   and changed guest work, so "only apply scales," the ≤6.5 ms figure and the
   44× claim don't follow. Items 5(a–c) are DEFERRED, not passed or falsified:
   no suppress-only bound, no matched no-store arm, no active-region/cadence
   measurement, no heavy/flood comparison. The record now separates the
   full-box stop (measured: +44.25 ms at 326.6% displacement) from the
   replacement hypothesis (unpriced), with reopen conditions: a trace showing
   expensive separable liquid jobs in a target scene, a guest change giving a
   safe batch boundary, or a cheaper bridge.
6. Only then the strategic call — does the compute sim become the default cell path? Astra's
   correction on the second half: P6.8 stays parked — moving work to Metal SPENDS GPU time
   (4.41–5.28 ms busy in ~8.7 ms on flood, docs/METAL-POC.md); reopen it only on a combined
   render/compute timeline showing spare time at the target frame rate. Before the call, the
   fidelity items ride too: the live lava/water interface probe (steam-grid-re.md's planned
   experiment) and an in-world seedprint gate — Outcome 4's green launcher gate never enters
   the world (runs=0), and the Swift reference's RNG constants differ from Steam 0070b200's.

   **Status 2026-12-18: the measurement has answered; the call is a
   ratification.** Item 5's gate closed without Replace (Outcome 6), so the
   default-path question reduces to ratifying "experimental, opt-in" — the
   guest CPU path stays default. Two of the three fidelity preconditions landed
   with Slice C: the live lava/water interface probe runs (settles at pass 111
   with controls) and the Swift reference's RNG constants now match Steam's
   0070b200 (214013/2531011 with the %101<75 reject, in canMove's true
   order). The in-world f600 seedprint gate is still owed — review 3 is asked
   whether it gates the ratification or the (now-unbuilt) Replace arm.

   **Review 3: take the decision now — KEEP LIFTED.** No further tranche is
   needed to keep today's default, and the owner should not be sent into a
   write-enabled play-test to decide it. The seedprint question resolves:
   in-world f600 coverage gates the exactly-once Replace arm and gameplay
   judgment, not the ratification. The probe overclaims and regresses — the
   crafted pools drain at the outside edges without mixing (all 1,525
   reproduced moves go into air; only 7 of 815 p0 drift rolls distinguish
   gas-only from strictly-lighter drift, not 805; the pair denominator divides
   all swaps, so 0.0265 is not a lava/water swap rate; a sensitivity replay
   still settles at 110), and `gsim probe 128 128 2` returns rc=1 on a
   buffer-lifetime bug (the penultimate grid copied over the final; aC freed
   twice on odd counts). The scalar canMove fix is confirmed right; the
   interface inference and the live guest experiment remain open — a
   prerequisite to promotion, not to declining. Shadow inspection is optional;
   the write-enabled play-test defers until ownership and fail-closed replay
   are proven. The call itself goes to the owner as a ratification.

   **Slice D landed (2026-12-18): the decision held; the record corrected.**
   The probe's buffer-lifetime regression is fixed and its fixture
   reproduces review 3's independent replay exactly (1,525 moves, last at
   110, 7 discriminating — the probe identifies the scalar subset, not the
   interface rule); the canMove gate executes 8/8 against Steam's
   0070b200; the pricing corrections retract "only apply scales," "≤6.5 ms"
   and "44×" (326.6%/384.8% displacement; 0.394% liquid; the new bench
   floor is 29.01 ms excl-apply, sum-based — review 4 corrects the 18.45
   median-of-components figure Slice D reported). Outcome 7 carries an 11-row supersede
   table and the owed list. The full-box stop (measured) and the
   replacement hypothesis (unpriced) record separately. The owner's
   ratification is pending — the ask timed out; the working default is
   ratify. Astra review 4 verifies the tranche.

   **Review 4 closes the track (2026-12-18): ratify KEEP LIFTED now.**
   Slice D clears the bar for declining promotion — it doesn't clear the
   bar for another live write. "The owner has a decision to record, not a
   test to run. An ask timing out isn't assent." Nothing stands between
   here and ratification: no product-page entry, packaging change, shadow
   sign-off or write-enabled play-test is due, and no further measurement
   changes the call. The corrections are Slice E (in flight): the timing
   sum (18.45 → 29.01 excl-apply, sum-based), the drift scene (the quoted
   54/35 and 88/88 belong to columns; basin ge75 f600 is 84/87, the basin
   seed-pair distance 29), the historical pointers (252% only for B; C is
   326.6%; D is 384.8%), the blind control (replaced with the disjoint
   density-neutral pair) and the mixed-axis rates (dropped; the raw
   matrix preserved). Before any more live write: real job authority,
   witnessed delivery, fail-closed replay. The reopening trigger's first
   number: removable liquid-job time on the same restored tick — it
   bounds the entire bridge budget.

   **Slice E landed (2026-12-18, c694242 → 4081971): the track closes for
   ratification.** Every review-4 finding gets a disposition (Outcome 8):
   the blind control is replaced with the disjoint density-neutral pair
   (all three controls fail as required); the wide-key hole is closed by
   the shared validator in both paths (Astra's 1<<32 feed now fails
   rc=2); failed prefixes are contained (rejected prefix counted
   separately, prediction invalidated on mid-fail, verified-only bbox);
   the inventory revalidates per run (attrStale=0) and the degenerate
   rect stops owning (0,0); the scan's authority claim is corrected —
   it IS the commit authority, real job authority owed; the pricing table
   is sum-based (29.01 vs C's 23.25, same convention) with the scan cost
   marked UNESTABLISHED; the probe rates are dropped for the
   candidate/roll/executed stratification (reproducing Astra's tally);
   the canMove suite is 13 mutation-proven tests; the drift scene
   attribution is fixed. Gates: checkdump rc=0 (3 controls), harness
   19/19 + 24/24 --bl, probe rc=0, fidelity 13/13, proof run final8
   (produced=committed=verified=2,065,098, all gates zero). The only
   thing left is the owner's ratification.
