# GPU sim review 3 — Astra, 2026-12-18

**Take the “keep lifted” decision now. Park the present-time writeback.
Don't send the owner into a write-enabled play-test to decide it.** Slice C
fixes the two offline failures and makes the live edits much easier to
inspect. It still commits to the first receiver sharing a grid. It measured
an extra 60-pass update, not the cheapest safe replacement. “No demonstrated
batch pays” is defensible; “no batch closes the budget” isn't.

Basis: `b28f9d1`, [review 2 §4](REVIEW-Astra-2-2026-12-18.md#L197-L248),
[Outcome 6](inframe-re.md#L757-L1047), [EXECUTION-MODEL items 4–6](../../docs/EXECUTION-MODEL.md#L200-L263)
and [QUEUE update 10](../../docs/QUEUE.md#L167-L182). I checked the Steam
`808d2a0a…` image, code, proof and bench logs, reran the original controls
in memory, replayed the interface fixture independently and ran a short
Metal probe. No new game launch or timed rep. Log paths below are under
`build/gpu-sim/` unless specified.

## 1. Ownership — still open, and the attribution test is wrong

The `g=574` dereference is fixed. The inventory establishes multiplicity.
It doesn't change who gets the writes:

- `gsimrt.m:618–635,733–744` stops **keeping** receivers at 64. `kept`
  counts successful insertions/lookups, not all grid matches. “449 vtable
  hits, 64 with our grid (inventory 64/64)” establishes **at least** 64.
  `if (!chosen) chosen = p` still wins. `S.twLogged` takes the inventory
  once (`:1802–1823`); `:1233–1245` tests those frozen fields for the rest
  of the process. Only the selected receiver's vtable and table are
  revalidated. “CURRENT BOUNDS” isn't current.
- **`+540/+544` are indices; `+548/+54c` are their shifted origins, not
  widths.** Steam `007295d5–00729603` stores the first pair, shifts the
  same values by CL and stores the second. All 256 logged rows (final5
  and the three jungle reps) satisfy `(c,d) = 64 × (a,b)`. Jungle rep 1
  line 2059 says `region=(8,7,512,448) bounds=(512,448,575,511)`. The test
  constructs `[8,520) × [7,455)`. The chosen final5 row is `(-2,-8,-128,-512)`
  signed: both intervals are empty. **63/64** final5 bounds are all zero.
  In jungle rep 1 the projection moves from y=−1024 to y=5120 by run 600;
  attribution is still using run 1.

`owned=0` can't disprove job ownership. Even correct destination rectangles
wouldn't identify which job advanced a mover across a seam. Grid equality
proves shared storage, precisely why a wrong receiver can pass every slot
test. If reopened, capture the actual `this` at `0072a150` and world argument
at `0070cc00`, keyed by tick, job and source, through submission/join and
reuse. Reject an unassigned batch. Retire the full-memory scan from commit
selection rather than tuning its cap.

### The brackets prove local state, not delivery

- **Dirty:** `3108 landed, 0 missed` means the chosen `+480..48c` contains
  the destination bbox after each nonempty commit (`:1329–1351`). It could
  already contain it. The first jungle rep has 1,822 runs and 1,822 landed,
  not 1,822 of 1,825.
- **Fold:** `:950–958` says `not` when a nonempty rect **doesn't contain**
  the previous bbox. Outcome 6 reverses that implication. Jungle totals:
  **60 covers, 5,409 not**. Final5: 3,109 empty observations. Empty is also
  consistent with *never folded*. Nothing samples `0072a73d–cf` folding
  these edits or `007284a4–cb` reading them. Present comes after that path.
- **ACC:** `accMoved=0` means equal endpoints, not “nothing touches” the
  groups. Reads are invisible; reset and reuse can be too. `accdbg2.log`
  shows **0→0, 14→14, 49→49** at the three printed brackets. `:934–948`
  selects on a change from the previous **entry** and labels it `S.runs+1`
  after the increment. Jungle rep 1:2126 does show count `+42` inside
  commit. Neither log isolates the setter's optional `+3c` callback or
  proves a consumer saw either group before `0047da20(this+8)` cleared it.
  Trace a known nonzero contribution through the actual read and reset,
  including the first dependent `00863fd0` calls at `0072a5f1/0072a6ab`.

## 2. Identity and failure gates — offline fixed, live partial

**Reproduced.** Clean `checkdump live-scene.bin`: rc=0, 180,357 exchanges,
60 exact passes. Replacing sparse `2738940→2738939` with `2693886→2693887`
now gives **rc=2, DIFF 4880/4880**. Zeroing pass 0's count gives **rc=2,
DIFF 4880/0**. The per-pass tags work. Keep the first case as a fixture:
the built-in duplicate picks entries 0/1, both fire→air on this dump, so
it doesn't specifically exercise equal densities. `gsim.m:1785–1789` also
lets a skipped or allocation-failed control escape bit 4.

**Real improvements.** The three distinct Metal wake buffers and atomic
`smAny` remove the cited races. The runtime area cap fits 5120². Gas
`+54=0070a670` is fixed; the classifier admits it, though zero gas movers
doesn't test a displaced gas object. The GUI clears inherited writeback;
the two bench headers distinguish these runs (requested env/defaults, not
runtime degradation). Snapshot v2 prints the initial and predicted hashes
and image prefix. Resident-pointer readback is genuinely stronger. Final5
`:1690–1693` is **0/1,835,008** (seven chunks, four moves, same initial and
final hash); **0/2,621,440** is jungle rep 1:2129. Later final5 samples
match 3,145,728 slots with changed hashes.

**What still bites:**

1. `inframe-live-wb-final5.log:25446` confirms **8,710,070** three times,
   zero listed replay rejects and `midFails=0`. But `produced` is counted
   **after** rejection. `entriesSeen = deduped + emitted` accounts only
   for the sparse list supplied (`gsimrt.m:1048–1076,1174–1200`). Supply
   zero counts with nonzero dense records and it closes `0 = 0 + 0`.
   The new milestone check compares live slots with that same replay;
   it replaced the GPU density comparison. Both can agree on an omitted
   move. Require independent dense coverage before mutation. Check the
   full source index **before** narrowing/indexing `rec[i]`, direction
   1–4 and row boundaries. Explicitly reject null movers: `:1081–1106`
   logs then probes; the zero-key memo can return stale values.
2. Post-callback slot/coordinate checks are real. But `verified++` and
   `applied++` both follow `postOK` (`:1294–1323`). A failed postcheck
   already wrote the slots; that event is in neither count nor the saved
   prefix prediction. Initial coordinates still get checked in phase B,
   potentially after other stores. Unexpected removal is accepted, and a
   mid-fail holds only the tail. Preflight all first touches, exclude
   unproven callbacks, count mutations before verification and stop the
   trial on any partial failure. Pointer readback and dirty misses are
   diagnostics, not hard gates.
3. Census binding detects some **drift**, not correct initial identity.
   Registration is first-wins on milestones (`:1583,1615–1632`); a new
   id with no registered vtable and flag zero passes `:1125–1157`. Missing
   binding allocations can skip checks. `census-run1.txt` even has water,
   oil and radioactive liquid all `0100bb90 0`. XML names and the printed
   exe prefix aren't a positive layout/material allowlist.
4. `strictFail=3107, idle pass=0` is **no controlled idle pair**. `predSwaps`
   is written, never tested; matching table/receiver addresses and extent
   don't pin chunk generations or exclude a guest update. `:1723–1757`
   increments a counter and continues. `build/check/launcher.log:12561`
   says `runs=0 swaps=2983` under strict. Require an independently witnessed
   no-update interval, stable generations, nonzero coverage and failing
   status on an unexpected delta. Normal play is a separate control.

## 3. Pricing — stop this implementation; the general test wasn't run

`build/benchbatch/20261218-{053638,053841}`: jungle work **13.55 → 57.80
ms**, median of rep p95s **18.27 → 69.63**, fps **70.77 → 17.64**.
Holding +44.25 fixed requires **326.6%** displacement. Even deleting the
entire baseline leaves 30.70 ms to cut (69.4% of the increment). B's 252%
was a different window. The increment grew 5.80 ms; the enabled frame
grew 4.07 ms. Neither isolates telemetry cost.

The published 19,461 liquid / 840,849 fire adds up, but **16,137 liquid
events are the three run-1 samples**, before the jungle window. The nine
later milestones give **3,324 / 844,173 = 0.394% liquid**. Neither mix is
time-weighted guest work. `famLava/Water` read the *original* `S.field[i]`
after earlier passes moved objects (`:1309–1317`); final5 run 1 even has
four liquid movers but only two water labels. Count the moving material.
No sampled lava is not an exhaustive opportunity census. And review 2's
94.5% meant **fire movers**, not fire/fire (46,747 of 180,357).

From those nine 2048² rows in `053841/jungle_*.fps.log`:

| Span | Median ms (range) | What scales |
| --- | ---: | --- |
| verify | 2.06 (1.94–2.29) | snapshot copy, table and resident slots; projection is earlier |
| pred | 4.61 (2.78–7.40) | material copy **plus** per-pass sorts and per-event preflight |
| apply | 5.82 (3.67–8.16) | replay reset **plus** 64 receiver tests per event, calls and checks |
| post | 4.11 (3.90–4.25) | prediction copy/hash |
| gpu | 11.66 (11.47–13.85) | encode through completion; dense passes, wake/activity, appends and wait |

The per-row sum **excluding apply** has median **23.25 ms**, not 10–15.
Even dropping *all* pred and apply leaves **18.05 ms** at this schedule.
These are samples, not a replacement lower bound. They omit projection,
entry hash, transfers/readout and changed guest work. “Only apply scales,”
“at most 6.5 ms” and “44× less mover work” don't follow. Removing fire also
changes proposals and wake; filtering the old log isn't a liquid-only run.

**Item 5(a–c) is deferred, not passed or falsified.** No measured
suppress-only bound, no matched no-store arm, no active-region/cadence
measurement, no current heavy or flood comparison. Don't build Replace on
spec. Reopen if a trace shows expensive, separable liquid jobs in a target
scene, a guest change gives a safe batch boundary, or a cheaper bridge
becomes available. Price isolated active rectangles plus halos at actual
job cadence, persistent wake and touched-slot validation, against the
same restored tick with only eligible work suppressed. Include exposed
wait, replay, fallback and barrier tails. Stop if there's no margin or
the first dependent read forces per-cell synchronization. P6.8's combined
render/compute timeline is a separate question, not the Replace gate.

## 4. Fidelity — correct scalar subset, wrong interface inference

`fidelity.swift:414–436` now gets the null proxy, wrapping `214013/2531011`,
high 15 bits, `.ge75` reject-below-75 and **roll before density** right.
Steam `0070b212–22d` also accepts gas (`+60` true) and fire (`+04` returns
4) without rolling; `0070b262–2bb` requires `+58`, applies the both-`+160`
veto and compares live densities. Swift documents omissions, doesn't
execute those tests. `.lt75` is sensitivity only. The `world+4` sites are
real, including `0070f9f1` and `00709fe8`; a single model stream doesn't
trace per-receiver consumption after suppression. Rerun old drift comparisons
before quoting them for the corrected model.

**The crafted pools drain at the outside edges. They don't mix.** I replayed
the 128² fixture using the published hash, wake and claim order, tallying
directed targets before each pass. This reproduces 1,525 moves and last
move at 110. Of 815 successful drift rolls at p0:

| Targeted pair | W→W | L→L | W→L | L→W | W→air | L→air |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Count | 497 | 292 | 9 | **7** | 6 | 4 |

Only **7**, not 805, distinguish gas-only from strictly-lighter drift.
All accepted moves were into air: water 1,359 down / 115 sideways, lava
40 / 11. `gsim.m:1944–1949` divides **all** swaps by each pair denominator;
`0.0265` is not a lava/water swap rate. Sleeping pairs keep contributing
to 57,600 adjacencies. In a sensitivity replay changing only lava's side
test to admit water, I got 12 lateral and 65 downward L→W exchanges and
**still** last move at 110. Settling time alone can't identify the rule.

There's a probe regression too. `gsim probe 128 128 2` returned **1**:
“per-pass swap counts EXACT; final grid DIFF”. After the swap `src` is
final. `:1892–1899` copies the penultimate grid over it for even counts
(hidden by the long zero tail); odd counts free `aC` via `dst` before
comparison and free it again at `:1954`. Retain the scratch allocation
separately. Compare direction bytes, not just `!!mv` occupancy.

The [live experiment](steam-grid-re.md#L154-L175) remains open: instrument
guest attempts, early-outs, rolls, flags and actual identity swaps per
eligible directed opportunity on supported pairs and controls. Match ticks
and measure interface flux, not whole-scene movement. This is a prerequisite
to promotion, not to declining it.

## 5. Owner decision and play-test

Shadow inspection is optional now: guest movement at lower fps, held PPM.
Keep writes research-only. A disposable save limits persistence; it doesn't
give the swap hook a real update token. A breach today tests double stepping
and can keep moving cells on paused swaps. It can't decide gameplay parity.

If reopened, **first** prove ownership and fail-closed replay, then arm one
commit on the next real tick with tick/job/receiver/verified counts. Compare
the marked seam breach with the same held save on the next draw; require
zero commits without updates through pause/inventory, resume once, stream
out/back, save/reload and quit. Reserve gameplay judgment for exactly-once
Replace, nonzero in-world f600 coverage, guest-relative tolerances and a
direct heavy/jungle win without tail regression. No further tranche is
needed to keep today's default.

## Verdict: ON TRACK WITH CORRECTIONS

1. Keep lifted default. Record the full-box stop and the unpriced replacement
   hypothesis separately.
2. Gate further live writes on real job ownership, consumer delivery and
   pre-mutation completeness. Drop the cached receiver as authority.
3. Fix the probe's buffer lifetime and pair accounting; keep the exact
   negative controls. Require live guest evidence before reopening promotion.
