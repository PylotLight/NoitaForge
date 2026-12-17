# GPU sim review — Astra, 2026-12-17

**Keep the lifted sim as default. Finish the live-grid experiment, then prove
replacement before the owner's call.** Slice A reads the right grid. Slice B
can show that guest objects survive a GPU-directed move. Neither shortens a
single guest chunk job. There is a missing step between items 4 and 5 of
[EXECUTION-MODEL](../../docs/EXECUTION-MODEL.md#next-steps-in-order).

Basis: committed record through `4a66948` (Slice A install `2af94c0`), the
recorded runs, and a static check against the Steam image (`808d2a0a…`) and
its generated C. Draft B observations below refer to the uncommitted
`rt_writeback`/sparse-list version seen during review, not a B test result.

## 1. Which ceiling?

The right target is to **shorten the critical path through the chunk jobs**.
The headline overstates how much of it is available.

- [PROFILE:161–185](../../docs/PROFILE.md#after-phase-11-plan3-phase-12-re-profile)
  says **“lifted noita code” 88.1%**, across busy threads in **heavy**. Liquid
  flow and the neighbour test are 14.3% and 9.9% self time. Even RenderTiles
  is in the 88.1%. None of these is a fraction of frame wall time. Workers
  wait on a condition variable; main polled the barriers and now naps
  (`PROFILE:35–41,149–153`).
- The sharper evidence is [PROFILE:267–285](../../docs/PROFILE.md#jungle-job-system-plan4-phase-16):
  chunk barrier **0.80 ms in jungle vs 12.6 ms in heavy**, ~1 vs 30 jobs
  per pass. Main also does inline work. These are historical measurements,
  not a budget to subtract from today's Steam bench. Re-profile both scenes
  on the current build. Jungle is the owner's regression test; heavy is
  where the hypothesis should pay.
- The scalar-vs-Metal speedup is for two implementations of the same dense
  model. It is no lower bound on beating parallel, selectively scheduled
  guest jobs plus the object bridge. `rt_ca_of` moves water/lava/fire
  families and freezes the rest, including oil. Count the **eligible share
  of the slowest jobs**, not just resident cells or final awake bits.

Keep “runs on the live game's cell grid inside a real frame” as the
**integration** done-when. Make the next milestone one real update in which
the guest relinquishes a measured subset, the GPU owns it exactly once,
and every consumer sees the result on time. A different rule set on Metal
is still a gameplay rewrite for that subset; the fidelity bar in
[IDEAS-AND-PITCHES:357](../../docs/IDEAS-AND-PITCHES.md#6-graphics-quality) applies.

## 2. What the +13.6–18.3 ms buys

[Outcome 4](inframe-re.md#bench-owner-contract-jungle-uncapped-both-mods-noitaforge_fps1)
measured 15.81 → 34.09 and 20.43 → 33.99 ms work; 63.43 → 29.72 and
47.70 → 29.63 fps. The independent 16.47 ms base supports the scale.
**That is the cost of enabling shadow mode.** It includes the guest update,
a resident-box walk, 60 dense passes, a synchronous Metal wait and readout.
There is no writeback and no avoided CPU work. `gsimrt_frame` precedes the
swap timer (`runtime/sdl2.c`); `cpu_ms` measures the main thread. The
module's `total` starts *after* projection, and `gpu` times through
`waitUntilCompleted`. Neither is the whole bridge or isolated GPU busy time.

Holding that extra cost fixed, the GPU path would have to displace roughly
**66–116%** of the corresponding baseline work just to break even, before
writing anything back. One window is impossible even if the entire old
frame disappeared. That's a reason to change the schedule now, not an
estimate of replacement speed. Four checkerboard **job groups** do not
establish four whole-grid sweeps, much less 60. [README:98–102](README.md)
calls `f` and `4f` “separate calibrations”.

### Add a replacement arm

| Arm | Who advances the selected movement? | What it answers |
| --- | --- | --- |
| Guest | Lifted code only | Baseline and live oracle |
| A / B | Guest, then GPU held / committed | Shadow cost / extra-update correctness and cost |
| Suppress only | Neither, for one matched update on a disposable state | Optimistic removable time, including changed barrier tails |
| Replace | GPU only for accepted work; guest once elsewhere | Net frame win, including all bridge, replay, sync and fallback costs |

Suppress-only is diagnostic. Restore the same starting state for each
sample; a frozen world quickly changes subsequent workload. Compare
**replace vs guest** directly. Do not subtract two independent medians
to predict that result.

Feasible to instrument: the lifter emits the calls. `rt_hook` misses direct
and inline-cache hits ([Steam recon:53–59](steam-grid-re.md)). In the local
Steam lift, `F_0072a150` has **two** direct `F_0070c6e0` paths (return VAs
`0072a5eb`, `0072a6a5`). Both immediately pass the cell to `F_00863fd0`,
which reads material and virtual state. Later eligibility calls also see
earlier moves. A pass-end commit may already be late.

Instrument the `00726340` submission/join path and the three movement
bodies under `0070c6e0` via a build-specific lifter guard. Cover inline,
worker and indirect paths. Start with an isolated, supported region and
its read halo. Decide ownership before submission; preserve reactions,
other materials, terrain work, job counts and the guest ABI. Prove the
first dependent read gets the committed state. Count bypasses, commits,
duplicate updates and fallback by tick/region. If the only safe split
requires a GPU round trip per cell, stop: there is no batch to accelerate.

Run interleaved guest/replace pairs in one quiet batch, same build, seed,
save, mods, uncapped jungle **and heavy**, flood as a liquid control.
Report median/range, p95 frame work, fps, inline time, barrier tails,
projection, GPU queue/wait, replay and coverage inside the measured marks.
Include skips in the product number (one A rep ran 1,799/2,802 swaps).
Require a repeatable win beyond session noise and no material jungle/tail
regression. First try active rectangles plus halos at measured cadence;
if even the bridge exceeds removable time, keep this experimental.

## 3. Writeback: necessary contract, incomplete proof

[Steam recon:123–152](steam-grid-re.md#writeback-synchronization-and-data-contract)
already says “Running after the guest update in addition to it
double-simulates” and “A replay already partly committed cannot safely fall
back without rollback.” Enforce both. The 104/104 matches and idle pair
4102/4103 establish a useful **read** point. They don't prove exclusive
access through guest callbacks, or that dirty bounds and accumulators
still have a consumer at present.

**Block live writes on these draft findings.** The draft enables writes
with `gpu` unless `NOITAFORGE_SIM_WRITEBACK=off`. Require explicit opt-in
instead; existing shadow commands should remain safe to run.

1. **Same grid, different receiver.** `gsimrt_frame` passes the singleton's
   main world to `rt_writeback`. Reading the pinned Steam vtables gives:

   | Receiver vtable | grid `+0c` | dirty `+14` | removal `+48` |
   | --- | --- | --- | --- |
   | `010013bc` main | `004ad900` | `00718bb0` | `0071f750` |
   | `01017b24` threaded | `007222b0` | `0072b080` | `0072b320` |

   The second row matches the observed move context. Capture the actual
   `0070cc00` world argument per job and trace its merge/reset. Don't
   assume `+08/+128` writes on main reach those aggregates. Also,
   `0070b110` writes **AL** over a material pointer in EAX; `0070cc00`
   tests **AL** twice. The draft tests full `r25`/`r25b`: a false byte can
   select the true accumulator. Compare both branches against guest moves.
   Restrict movers by vtable: fire's `+54` is `00709fc0`, not liquid
   `0070c6e0`. A CA density is not permission to write liquid `+21/+24`.
2. **Reject incomplete logs before the first store.** The draft drops hole
   events and continues. A later move can now refer to the wrong object
   or a null mover. Mask missing chunks separately from empty slots;
   reject the entire dependent batch on a missing halo, overflow or
   unsupported setter. The sparse mutual check reads `mv[j]` instead of
   `mv[p*n+j]`. Its 24-bit index fits 4096², not the default cap of
   5120². Bound or widen it. Compare sparse replay to the dense log
   pass-by-pass, including cross-chunk chains and equal-density identities.
   In `[lava, water, air]`, swapping 0→1 then 1→2 moves **lava twice**.
   The final densities cannot certify whose counter should change.
3. **Validate the transaction, not just pointers.** Pin build, world and
   chunk generations, origin, slot bases, identities, coordinates,
   materials, flags and eligibility through replay; exclude concurrent
   readers, unloads and re-entrant mutation. A recreated cell can reuse
   an address. Preflight the whole sequence; initially admit only proven
   setter outcomes. A false displaced setter changes the remaining log
   and calls `+48`; restoring slots alone cannot undo that. Verify live
   identities, coordinates and side effects immediately, then compare
   across swaps only on a proven idle interval with identical extent and
   generation. The draft hashes prediction and observation with different
   initial values. A normal tick can legitimately create/destroy cells.

**The census needs a wider sample.** Keep the two-pass ordering as a
working map, not an identity oracle. Beyond ids 203/319, the clean bench
log `build/benchbatch/20261217-222910/jungle_1.fps.log:12906–12908`
reports `density-match 1516223/1856990` and **`id=255 n=338298 live=10
xml=gem_box2d_yellow_sun/8`**. This doesn't disprove reverse registration;
it disproves “only two exceptions” across scenes. Verify live id↔name,
class and flags for each admitted family, including children and mods.
Unknown builds or mappings stay lifted.

## 4. Fidelity and the first useful play-test

The 19/19 and 24/24 checks establish agreement with our scalar CA. The
Swift oracle is a model. [README:111–121](README.md) reports f60 **0.11%
vs 0.10%** and f600 **0.11% vs 0.07%** on the water-only projection;
the latter ranges don't overlap. Synthetic settled drift reaches 1.5–2.7%.
Stride-4 categories collapse water/lava and fire/air. Even a perfect
category match can miss the disputed swap entirely.

Read the live mass number narrowly too. In `build/gpu-sim/inframe-live-gpu-final.log`
the input and result sums match at each milestone; the reported 0.022%
is the spread **between different guest inputs**. Run 4800 logs 641 awake.
Neither a weighted sum nor an awake count measures preserved identities.

There is a cheap correction available now. `fidelity.swift:400–414` uses
`215069, 2531299` and tests density before rolling. Steam `0070b200`
accepts null without a roll; on the RNG path it uses `0x343fd, 0x269ec3`
(214013, 2531011), rejects `%101 < 75`, then checks flags and density.
Skipping calls also changes `world+4` for later guest consumers. Trace
those consumers. The runtime restarts local `hash3(x,y,pass)` at pass 0
and resets wake on every run. Test stationary cells and moving bbox
origins; use stable world coordinates and simulation time, and reconcile
wake state with guest edits. Equal CPU/GPU hashes don't solve either issue.
Also remove the Metal kernels' non-atomic `smAny |= 1u` race and audit
the alias between plain `WkPrev` reads and atomic `WkN` writes to the
same packed word before claiming determinism by construction.

Run the [planned live interface probe](steam-grid-re.md#live-lavawater-rule-gap-experiment-plan-not-run)
before default consideration. Use a supported horizontal lava/water pair,
water/water and water/air controls; the breached Crypt fixture already
exists for offline rehearsal. Capture pre-update state, actual `0070b200`
attempts/rolls and `0070cc00` swaps, shadow the same interval, and report
swaps per opportunity, material/identity errors, flow distance and settling
time against repeated guest runs. Zero opportunities is inconclusive.
Require an in-world seedprint run through f600 with nonzero replacement
coverage: Outcome 4 says the green launcher gate **“never enters the
world”** (`runs=0`), and snapshot differences are report-only.

- **A:** `NOITAFORGE_SIM=gpu` shows ordinary guest physics at lower fps.
  The GPU picture is a held PPM. No gameplay sign-off is possible.
- **B:** after safety checks, explicitly opt into writing on a scratch
  save. Expect possible extra flow or sudden settling on a subsequent
  draw; the current frame was already rendered. Verify a controlled
  breach, pause/inventory (zero moves), resume, streaming over a seam,
  save/reload and quit. Gate on an actual update, never swap count.
  This is the first visible integration smoke test.
- **Replacement:** repeat at matched ticks and normal pacing with mixed
  liquids, fire, digging and reactions. This is the owner's gameplay
  comparison. Keep shadow mode separately selectable.

## 5. Parked work

FastLZ already solved the raster question (QUEUE update 6 supersedes 5);
reuse the 18 fixtures. Leave branchless as a mirror. Wine is an optional
external comparison (`tools/dev.swift` points at GOG), not the same-build
Steam control. Keep P6.8 parked: moving work to Metal **spends** GPU time.
[METAL-POC:48](../../docs/METAL-POC.md) measured 4.41–5.28 ms busy in
~8.7 ms on flood. Reopen only on a combined render/compute timeline
showing spare time at the target frame rate.

## Verdict: ON TRACK WITH CORRECTIONS

1. **Make B fail closed before mutation.** Prove receiver, byte returns,
   identity-safe complete logs and update ownership on a scratch world.
2. **Insert the replacement milestone.** Measure removable work, then
   guest vs exactly-once GPU replacement in heavy and jungle.
3. **Use the live guest as oracle.** Run the interface probe and in-world
   gate, then the matched play-test before deciding defaults.
