# GPU sim review 4 — Astra, 2026-12-18

**Ratify KEEP LIFTED now. Close the track with writeback parked.** Slice D
clears the bar for declining promotion. It doesn't clear the bar for another
live write. The owner has a decision to record, not a test to run. An ask
timing out isn't assent.

At `763a124` I checked [review 3](REVIEW-Astra-3-2026-12-18.md) against
[Outcome 7](inframe-re.md#L1049-L1384), [items 4–6](../../docs/EXECUTION-MODEL.md#L200-L384)
and [QUEUE](../../docs/QUEUE.md#L215-L226). I read the changes, checked the
Steam instructions, reran the probes and dump controls, tested altered inputs
and Swift code in memory, and recomputed the bench from the saved reps. No
new game launch, rebuild or timed batch. Log names below are relative to
`build/gpu-sim/` unless specified.

| Review 3 action | Result |
|---|---|
| 1. Separate the measured stop from the unpriced alternative | **Resolved.** The corrected frame arithmetic holds. The new component sum doesn't. |
| 2. Gate further writes on ownership, delivery and complete preflight | **Still open.** Better diagnostics; the same scan still selects the receiver. The proof and bench actually wrote through it. |
| 3. Repair the probe and controls; require guest evidence for promotion | **Partial.** Lifetime, direction bytes and raw fixture counts fixed. Rates, equal-density control and two claimed gate tests still need correction. The guest prerequisite is recorded correctly. |

## 1. Ownership — the coordinate correction holds; the inference doesn't

I get **256/256** shifted origins across final7 and the three `063842`
inventories. `gsimrt.m:631–642` tests that relation once, at insertion.
It agrees with `007295d5–00729603`. It tests **none** of the four words
used by the new containment test.

There is independent evidence for those words: Steam `00726b49–79` writes
`+550..55c` with upper ends formed using size minus one; `0072a166–92`
copies them to `+560..56c` at FullUpdate. Signed inclusive bounds are a
reasonable geometric hypothesis. They aren't a job token. `00729b75–98`
and `0072a05c–7a` also zero those fields. The new test counts `(0,0,0,0)`
as owning pixel `(0,0)`; **63/64** final7 rows start like that. The guest's
chunk sampling loop skips equal endpoints (`00726b94–b6`). Don't infer
active membership from a successful range comparison.

`gsimrt.m:1302–1320` rereads bounds at frozen addresses, without checking
the other receivers' lifetime, current grid, assignment or generation.
`063842/jungle_1.fps.log:11790–11799` already has **all 337 single and
426 multiple hits by run 600**. Neither count rises over the remaining
90,458,652 events. Reps 2 and 3 also reach their final counts by 600.
That's destination overlap with a capped sample. It doesn't establish
Outcome 7's “because … the commit happens between active windows”, or even
that the one hit, when unique, was the receiver used.

“At least 64” and chosen-only revalidation are honest. “The scan stays a
diagnostic” (QUEUE:221) isn't. `if (!chosen)` still selects it at
`:749–752`; final7:1540 says **`wb memscan: receiver 2b18f610 [COMMIT]`**.
Grid equality proves shared storage. Retire this authority before any more
write trials. Record actual `this`/world at `0072a150`/`0070cc00`, tick,
source, job, join and reuse; reject unassigned work.

**Brackets: corrected on paper, appropriately.** Dirty containment after
the fact, fold non-containment or emptiness, and equal ACC endpoints are
the observations. None witnesses delivery. Keep the fold/read and nonzero
ACC-through-consumer-before-reset traces in §7. Label the 60/5,409 and
`+42` examples as Slice C. D rep 1 has 27/1,771 and `accMoved=6`.

## 2. Transaction — a counted write is still a write

**Offline controls.** Clean `checkdump`: rc=0, 180,357 exchanges, three
“failed as required”. Zeroing pass 0 now returns **6** (DIFF plus skipped
controls); bit 4 is fixed for sparse dumps. My original fire/fire
substitution, entry 44 replaced by 51, returns **2**, DIFF 4,880/4,880.
Keep *that* case. `gsim.m:1720–1736` replaces **entry 0** (fire→air)
with 44 (fire→fire). Losing the unequal exchange changes density. A
density-only checker could still pass this negative-control suite. Both
the omitted and duplicated exchanges must be disjoint and density-neutral.

**Dense coverage: real improvement, still bypassable.** `gsimrt.m:1069–1124`
counts nonzero dense bytes even for an empty list. Count equality, unique
valid sources and matching directions would suffice. Direction, row-edge
and explicit null checks landed. But line 1100 does
`int i = (int) (e & 0xFFFFFFFFFFull)` **before** line 1105's bounds check.
Sort and duplicate detection use 40 bits; lookup uses 32.

I fed `live-scene.bin` through `/dev/stdin`, changing only pass-0 sparse
entry **58** (`2747128→2747127`) to **entry 76 plus `1<<32`** (source
`2777832` with bit 32 set). Result: **rc=0, EXACT 180357/180357**, all
controls green. Both are the skipped halves of mutual pairs. One dense
source is missing; the other appears twice after narrowing. The permutation
survives. By inspection the runtime count, raw-key duplicate, `rec[i]`
and mutual checks all admit this case too. That's a completeness failure,
not evidence of a bad live permutation. Validate the wide key first in
both paths. The CLI still checks `j`, not `i`, before `rec[i]`
(`gsim.m:1005–1016`); share the validator.

**Prefix: accounting fixed, failure containment not fixed.** The initial
resident pointer scan and read-only replay are real. Initial coordinates
are still first checked in phase B (`:1322–1332`), possibly after earlier
stores. `:1334–1401` writes, runs callbacks, swaps the *expected* pointers
(including modeled removal), increments `applied`, then checks. A failed
postcheck now counts once committed and zero verified. Two distinct cases:

- Right slots, wrong coordinates: the pointer prediction can match exactly
  while the object is wrong.
- A callback changed `aj` to something other than `M`: the check catches
  it, but the saved prediction still says `M`. It cannot represent the
  observed state, let alone callback, dirty or accumulator effects.

`:1436–1452` marks that prediction valid, holds the tail and returns.
No rollback, no disabling the next write. Even `removals` accrues only
after that return (`:1475`); bbox and attribution include a failed
**pre**-store event (`:1297–1321`). `produced` still starts after rejection
(`:1266`). Preflight first touches, exclude unproven side effects, count
rejected input separately, and on a partial failure stop the trial,
invalidate prediction and capture actual state. A zero `midFails` run
doesn't exercise this path.

**Binding and idle: visibility improved.** `unbound=50571126` is a count
of mover **and displaced** lookups (`:1177–1222`), not that many distinct
events or IDs. A missing vtable binding still faces the zero-initialized
flag check. Missing `idFlag` alone skips it without `bindSkip`. First-wins
isn't a positive build/material allowlist. The moving object's CA label
now follows it correctly (`:825–830,1384`); that's an XML-derived mapping,
not a read of its physical density.

`predDrops=6/7/7` confirms the adjacency check. Final7:24905 reports
3,553,317 produced/committed/verified, `covFails=0`, `idle pass=0`,
**`strictFail=2584`**. Strict also just counts and continues (`:1837–1849`).
The current `build/check/launcher.log:12563` is `runs=0 swaps=2981`, not
the older 2,983. Neither supplies a controlled no-update comparison.

## 3. Pricing — keep the stop, correct the sum

`build/benchbatch/20261218-{063641,063842}/jungle_?.txt` confirms work
**13.79 → 66.86 ms**, median of rep p95s **18.31 → 78.85**, fps **71.97
→ 15.28**. Holding +53.07 fixed requires **384.8%** displacement; even
removing 13.79 leaves **39.28 ms** to cut. The +8.82 change in increment
is cross-window. No isolated scan timer or matched gates-off arm here
establishes 7–12 ms of scan cost.

I paired `run #N gpu=` with `wb run #N` in each `063842/*.fps.log`.
The five reported component medians reproduce. **18.45 ms excluding
apply is below every observed sum.** Rep 1 #600 alone gives
`2.10 + 10.58 + 4.13 + 11.55 = 28.36`.

| Per-row sums, then median (ms) | All 10 | Exclude three run-1 rows |
|---|---:|---:|
| verify + pred + post + gpu | 30.525 | 29.01 |
| verify + post + gpu | 17.965 | 17.78 |

The seven later sums span **28.36–31.64** including pred. Compare 29.01
with C's 23.25 on the same sampling convention. These aren't replacement
floors. Later D samples contain **1,994 / 476,288 = 0.419%** liquid;
474,294 is the fire count, not the denominator. No avoided guest time was
measured. Suppress-only, matched no-store, active rectangles plus halos at
actual cadence, and heavy/jungle/flood remain deferred. The reopen criteria
in Outcome 7 §0 are sufficient.

## 4. Fidelity — fixture reproduced; two tests never reach their branches

**Lifetime fixed.** I got rc=0 on `gsim probe 128 128` with 2, 3 and
1,200 passes: “per-pass direction bytes EXACT; final wake EXACT; final
grid EXACT”. Dedicated scratch and final `src`/`wk` are correct. I also
reproduced last move 110 and all 1,525 into air. Seven L→W rolls, all at
p0, discriminate the two side tests. That's agreement about this CA.
It doesn't select a guest rule. The old “shimmering forever” explanation
still survives in `gsim.m:26,188–190` despite the sensitivity replay.

**The output rates still mix populations.** `:1940–1960` counts horizontal
adjacencies with *either* end awake. `:1973–2000,2100–2118` credits both
axes. `probe-interface.txt:39`'s **0.4401** is `(1359 down + 115 side) /
3349 horizontal`. Lava's **0.2589** is `(40 + 11) / 197`. Even horizontal
adjacency can mean only air is awake, or the mover must try falling.
In an independent tally, counting each in-range side of an awake mover
that reached drift, before the random choice:

| Directed side | Candidate sides | Roll selected that side | Executed sideways |
|---|---:|---:|---:|
| W→air | 1,659 | 284 | 115 |
| L→air | 121 | 14 | 11 |
| L→W | 48 | 7 | 0 |

Keep falls separate (1,359/1,359 water, 40/54 lava). `earlyOut` counts
air/stone here — 13,312 at p0 — not Steam eligibility early-outs. Preserve
the raw matrix; drop the mixed rates. Live directed opportunities, rolls,
identity swaps, stream consumption and matched-tick flux are still owed.

**Swift model right for stable getters; “8/8” overstates coverage.**
Steam calls `+58` twice on the non-veto path (`0070b262`, `0070b28f`).
The Boolean simplification, early accepts, LCG, threshold, veto and strict
density comparison in `SteamGateModel` match that scalar reading. This is
a separate model, not the scene `RefCA` or a guest differential test.

At seed `123456789` the first two consumed rolls mod 101 are **28 and 7**.
Both `canMove(3)` and `(4)` reject *before* `+58` or both-`+160`. I ran
the extracted Swift tests via stdin with **both checks deleted**: all eight
labels printed, **zero failures**. Lines 585 and 587 also assert the same
`gateOK`. Reset each case to a known passing roll (state `563814604`
draws 84 next), flip one input at a time, include equality and check the
exact next state. The exit-on-failure hook is real.

**Wrong scene.** `fidelity-sliced.log:50–61` basin ge75 line medians
(1×/4× passes) are **13/22, 62/65, 84/87** at f1/60/600; f600 seed-pair
distance **29** (lt75 **33**). The quoted 54/35 belongs to **columns**
(`:123–150`), with ge75 f600 medians **88/88**, range 87–88. Both exceed
that seed-pair comparison. One seed pair isn't a general noise bound.

## 5. Record and closure

The supersede table corrects the direction of the decision. It needs a
pointer **at Outcome 6's heading** and the old status blocks. In particular:

- Keep **252%** only for B (15.28 → 53.73); `053638/053841` is **C**,
  326.6%, not “review 2's window”. Add the missing displacement row.
  Retire **97.7/2.3** as representative, not as historical sample counts.
  The three explicit retractions are warranted. Replace 18.45 in both
  table rows, EXECUTION-MODEL and QUEUE. Correct §4's parenthesis:
  **170,404** fire movers, **46,747** fire/fire, out of 180,357.
- Point `inframe-re.md:757–764,817–843,869–878,882–907,938–945,1007–1011`
  to the limits above. “Transaction clears”, “zero lava opportunities”,
  “mixes via vertical exchange”, causal settling, and “no batch closes”
  don't survive. Neither does P6.8 as the Replace gate. Mark the old
  “live” probe and pre-call write test in items 5–6 as superseded.
- §7 keeps the major research debts. Add **fail-closed replay** explicitly:
  wide validation, first-touch coordinates, binding, callback/removal
  policy, partial-failure stop and a failing strict trial with real coverage.
  Include the new control and denominator gaps. These gate reopening or
  promotion, not preservation of the default.

**Nothing between here and ratification.** Unset/off selects guest;
`gpu` alone holds; writes require the second opt-in (`gsimrt.m:1925–1956`).
No product-page entry, packaging change, shadow sign-off or write-enabled
play-test is due. No further measurement changes this call. If a reopening
trigger appears, the first number worth buying is removable liquid-job time
on the same restored tick: it bounds the entire bridge budget. It isn't
a reason to keep this tranche open.

## Verdict: ON TRACK WITH CORRECTIONS

1. Record the owner's ratification when given. Keep lifted default and park live writes.
2. Correct the timing sum, drift scene and historical pointers; replace the blind controls and mixed-axis rates.
3. Before another live write, require real job authority, witnessed delivery and fail-closed replay. Price replacement only on a reopening trigger.
