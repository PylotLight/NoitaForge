# GPU Compute Sim — Parked Optimisation Levers

> Parked 2026-12-18 when the track closed for ratification (Slice E, `4081971`;
> review 4). This file is the forward-looking lever list only — the
> "what haven't we explored" record, captured so the line can be picked up
> without re-deriving it. The performance verdict and the full investigation
> live in `inframe-re.md` (Outcomes 1–8) and the four Astra reviews; the
> ceiling/options analysis lives in `docs/EXECUTION-MODEL.md`. Nothing here is
> committed work — every lever below is unexplored, deferred, or parked.

## Where the line stands

- **The decision:** review 4's verdict is *KEEP LIFTED* — the sim ships
  experimental and opt-in (`NOITAFORGE_SIM=gpu`), writeback parks research-only,
  the guest CPU path stays default. Ratification is the owner's word, not a test
  to run; the working default while it pends is *ratify*.
- **The measured result:** jungle, uncapped, both mods, 60 passes — work
  **13.79 → 66.86 ms** (+53.07), median of rep p95s **18.31 → 78.85**, fps
  **71.97 → 15.28**. Holding the increment fixed needs **384.8%** displacement;
  even deleting the whole baseline leaves **39.28 ms** to cut. The sum-based
  floor (verify+pred+post+gpu, excl-apply) is **29.01 ms**; liquid is
  **0.419%** of events (1,994 / 476,288).
- **The pitch vs the reality.** The 11× was the Stage-1 POC — 512² fall+receive,
  single liquid, no RNG, against a tight scalar loop (`EXECUTION-MODEL.md:53`).
  Adding the game's real mechanics halved it to 6.6× (branch-bound, not
  memory-bound); the branchless kernel bought no speed; bridging to the live grid
  wrapped ~19 ms of per-cell bridge around the kernel; and the jungle is 99.6%
  non-liquid. The 11× measured the GPU's best case; the jungle is its worst case.
  It wasn't wrong — it answered "how fast is the liquid kernel vs a scalar loop,"
  not "can the sim beat the lifted sim inside a real frame."

## The reframe: the sim found the next ceiling

The kernel ("gpu" row, encode→completion) is **~11.66 ms**. The frame increment is
**+53.07 ms**. The measured bridge rows (verify 2.06 / pred 4.61 / post 4.11 /
gpu 11.66) sum to ~23–29 ms — so **~24 ms of the increment is bridge work that is
not itemized**: projection, entry hash, transfers/readout, changed guest work,
exposed wait, replay, fallback, barrier tails. The record names the fix as a
reopen condition — *"a cheaper bridge"* (`inframe-re.md:1116`) — and the bridge is
**per-cell**: it does not shrink when the work goes liquid-only, which is exactly
why "no demonstrated batch pays." Optimising the kernel optimises the smaller
half. This is the single highest-leverage untouched area.

## The levers

### 1. The bridge — biggest, barely touched
Per-cell cost that scales with every cell touched, not with liquid work; ~24 ms of
it un-itemized. The "cheaper bridge" reopen condition points here. Attacks the
larger half of the +53.07 ms. Not started.

### 2. GPU kernel — one formulation left, and it is bounded
- `move_of`-once → **tried** (recovered the Stage-2 loss).
- Branchless (`GSIM_BL`) → **tried**; no measurable speed, it is a correctness
  mirror, not a win (`EXECUTION-MODEL.md:137-142`).
- **Move-grouped formulation → named (`EXECUTION-MODEL.md:74`), never built.** The
  only kernel card left on the page.
- Ceiling: the kernel is ~11.66 ms of a +53.07 ms increment, so even halving it
  saves ~6 ms — nowhere near the 39.28 ms to cut. The least promising direction.

### 3. CPU side — two real levers, both floor-clearing (not ceiling-breaking)
Both fit the repo's grammar today and are untried:
- **Finish the lifted-code lane** (option 1): `--slots` port, XMM-reload summaries,
  direct-IAT. **~5–8%**, has oracles (difftest/survey ratchet), precedent
  (regsum/IC/ThinLTO took dispatch 13.3%→0.5%). Catch: PROFILE.md:264 calls it
  *"a long tail of ordinary lifted code with no single subsystem left to target."*
- **Host-replace Box2D** (option 2): **9.8% of busy** (`F_009beb10`, down from
  ~31% of wall on one thread after the spin-wait fix). Medium, contained, known
  lifter pathology (double-precision scalar SSE + MEM aliasing; 85% of Box2D's
  self time lives in those functions). Catch: determinism — step order / QPC
  timers must reproduce bit-exactly.
- **Shorten the per-cell code itself** — PROFILE's own lever (*"the passes' length
  is the per-cell code's speed"*): `F_0070a520` liquid flow **14.3%**,
  `F_00709960` can-move test **9.9%**. This is the CPU-side ceiling the GPU sim
  was meant to break — and it did, only to expose the bridge.

### 4. Liquid-only batch (items 5a–c) — deferred, arithmetic says it won't close
Suppress-only bound, matched no-store arm, active-region/cadence measurement,
heavy/flood comparison (`inframe-re.md:1108-1122`). A liquid-only batch cuts mover
work **~44×**, but the per-cell bridge cost doesn't scale with it, so it still
needs 252%+ displacement. Unexplored, but the bridge — not the mover work — is the
problem.

### 5. Structural options — parked on purpose
- **Native sim rewrite** (option 4): barred as default (*"the pixel physics sim is
  the game's soul and stays lifted"*), open strategically. Multi-year, new oracle.
- **x86 JIT/emulator** (option 5): wrong motive for perf — it is the *distribution*
  door (P7.11), and it doubles the parity surface.

## The honest read

None of these is an 11× redux — that was a one-time structural win (GPU vs a
scalar loop). What remains is either **floor-clearing** (the CPU levers: ~5–8% +
9.8%, bounded, doable today without reopening the sim track) or **the bridge**
(the real prize, but per-cell and possibly not enough to close). The only true
ceiling-breakers left are the parked structural options.

## The reopen trigger

Review 4 §5: if the line reopens, **the first number worth buying is removable
liquid-job time on the same restored tick** — it bounds the entire bridge budget
(`REVIEW-Astra-4-2026-12-18.md:226-229`). Reopen conditions (`inframe-re.md:1114`):
a trace showing expensive separable liquid jobs in a target scene; a guest change
giving a safe batch boundary; or a cheaper bridge. Pricing protocol: isolated
active rectangles plus halos at actual job cadence, persistent wake and
touched-slot validation, against the same restored tick with only eligible work
suppressed — including exposed wait, replay, fallback and barrier tails.

## Related (gates reopening/promotion, not the default)

The owed list (`inframe-re.md:1682-1707`): fail-closed replay (a failing strict
trial with real coverage), the live-world denominators, real job ownership,
consumer delivery, the controlled idle pair, the live guest experiment, and
exactly-once Replace + in-world f600 coverage. These gate a *reopen*, not the
parked default.