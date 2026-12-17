# Work queue

The running order for autonomous work. One agent at a time; the next fires when the current one
reports. Statuses here update as work lands. Deeper scope lives in docs/ROADMAP.md; this file is
what to pick up next. If a session is lost, start from this file.

Updated 2026-12-17.

Standing directive: no new sh scripts. All new tooling is native: Swift for user-facing tools and
harnesses, C for runtime pieces. Legacy scripts are retired by queued item 7, and any item below
that introduces tooling builds it natively from the start. Commit style: short subjects under 72
chars, one logical change per commit, from this commit onward; the full standard lands with queued
item 8.

## Running

### Metal rendering backend
Measure the game's real GL surface first, then choose: a targeted GL-to-Metal shim (preferred if
the surface is small) or ANGLE. Host GL stays as a tested fallback behind an env switch. Verified
by screenshots against the real game plus the gate.

Status 2026-12-11: the targeted shim lives on poc/metal (gate green, pushed); the visual smoke
test PASSed (menu and world textures, seams, geometry clean on the hardcoded binary).
Supersampling via internal_size is a recorded dead end; the frame is CPU-bound, not GPU-bound.
Six bench-verified CPU optimizations are hardcoded (e37ec47). GLECTX and MTL_STGSPEC were DROPPED
on the 25-session jungle A/B (noise-floor nulls; 41cc533, docs/STGSPEC-GLECTX-AB.md). The merge
decision into main is pending with the owner; the jungle re-eval lane (GLDIET, ENCCACHE, heap
large-span lock experiment) is queued behind display availability. Host GL stays as the tested
fallback behind NOITAFORGE_GL=gl; backend choice persists in settings and the launcher exports it.
Full ledger: docs/METAL-POC.md.

Status 2026-12-16: merged into main — the branch is gone and runtime/glmetal.m (+ glmetal.h,
glmetal_viewport.h) is tracked on main. Metal is now the default graphics backend (unset
NOITAFORGE_GL → Metal with an honest logged fallback to host GL; the launcher exports the
resolved choice and the Backends card labels it "Metal (Default)"). Host GL stays as the tested
fallback behind NOITAFORGE_GL=gl.

### System improvements (offline lane, poc/system-improve)
Error/crash handling, offline-verifiable perf ports, and a lift-stub audit,
all verified without launching the game (compile + unit tests + envtest).
Landed on the branch, awaiting owner review: bounded crash-report rotation
(count/byte caps, oldest-first; new crashtest), stdio bad-FILE EBADF instead
of exit(6), the four shared bench-verified CPU optimizations from poc/metal
that main never received (import-thunk fast path, heap thread caches +
O(1) class lookup with a new heaptest, __RTDynamicCast cache, buffered
fgetc), and Python-lifter cbw/lock-bts parity. Update 2026-12-12: the
discovery false-start fix has since landed too (pointer-table and junk-decode
candidates rejected in both discoverers; ratcheted start set, parity clean,
100,214 functions, stubbed 0; seven genuine functions recovered). Files
claims no fps wins: the jungle bench is still owed.
Full findings: build/system-improve.md.
Update 2026-12-16: merged into main — the branch is gone; runtime/bench_store.c + benchrun.c and
the four bench-verified CPU optimizations (import-thunk fast path, heap thread caches,
__RTDynamicCast cache, buffered fgetc) are tracked on main. The jungle bench is still owed.

### GPU compute sim (execution-model option 3)
The frame's real ceiling is the CPU falling-sand sim, not the renderer: 88.1% of busy samples,
9 workers spinning at pass barriers, GPU idle (docs/EXECUTION-MODEL.md). The GPU compute sim is
the structural ceiling-breaker inside the runtime-is-ours thesis: a Metal compute kernel running
the same liquid CA as a CPU scalar reference, on a position-seeded RNG so CPU≡GPU is bit-exact by
construction. Full record: docs/EXECUTION-MODEL.md.

Status 2026-12-17: MVP landed on synthetic worlds — engine (a0ade70: full liquid semantics,
mass-conserving cascade, settle/wake, exactness everywhere, ~an order of magnitude at Noita's
512² chunk scale) + native test harness (a60ab6e: 19/19 checks, median-of-3 timing, visual
artifacts; `swift poc/gpu-sim/harness.swift`, and `noitaforge.swift gsim` from c408797). The
branchless kernel's fire divergence is fixed (eefc619: `move_of_bl` folded onto the live path —
its rise line mirrored dead code; `--bl` 24/24; interleaved A/B is a wash, so branchless stays a
correctness mirror, not the default).

Update 2026-12-17 (later): the owner re-prioritized — the **full-game MVP** (the GPU sim on the
LIVE cell grid inside real frames) is the target, superseding the same-day park of the
integration. Done-when: the sim runs on the real grid in a real frame, gated, with a measured
frame effect. Qwen is on the integration hook (live-grid read/writeback behind an env switch,
one batched quiet launch, bench-measured); Ember is on the fidelity measurement (same-world
drift vs the lifted sim, gate's tolerated column) in parallel.

Update 2026-12-17 (later 2): the fidelity measurement landed (61080f4, Ember): at f60 the GPU
sim's drift vs a lifted-rule reference model sits at the pure RNG-realisation floor in every
scene; the settled-state gap traces to one rule difference (lava swapping sideways into water,
which gsim's gas-only drift forbids). Reported, not gated (the gate's tolerated column has no
numeric threshold). The reference is a model — Terra's live-grid hook replaces it with the real
lifted rules. The integration track is Terra's now (Qwen's runs stopped); Terra replaces Qwen
on engine + integration per the owner.

Update 2026-12-17 (later 3): rotation reshuffled after Terra's hook wall (no safe in-frame read
point; rt_hook misses the inline-cache direct calls). Sol (gpt-6.2-sol) takes slice A — the
in-frame read point on a three-outcome fallback ladder (crack it / batched capture mode /
documented substitute). Terra takes slice B's offline RE, landed (8c8d107): a faithful
writeback needs ordered move identities, validated exclusive access and preservation of the
guest path's side effects — final densities or a permutation alone are not enough; a cascade is
a sequence of move calls, removal happens only when a position setter returns false, and the
world notification is a bounding-rectangle expansion, not a per-neighbour wake. Sync contract +
the live lava/water measurement plan are documented; open RE: accumulator consumers, the
complete sync guarantee. Ember keeps the real-save grid tranche (area_*.bin).

Update 2026-12-17 (later 4): the save-grid tranche landed partially (Ember, 9c974d2):
area_*.bin is NOT the cell grid — the real grid lives in world_<x>_<y>.png_petri (a u16
material-id grid + sparse extra array, full material identity per the lifted rasterizer
F_007406b0). savegrid.swift inventories the save, verifies the petri framing on 58/58 files and
extracts material palettes, and refuses --grid until the bitstream is decoded (no fabricated
grids). Blockers in order: the petri bitstream primitives (the 0x9b3xxx serializer cluster) +
the 32-cell segment layout, then the material index->density table. The round-trip and
fidelity-on-real-grid wait on it.

Update 2026-12-17 (later 5): the petri bitstream stays undecoded after two bites (Ember's
provider limit, then Terra's run; ae0cb41): savegrid --grid fails closed and the new --prefix
probe reports reproducible raw-byte evidence (the all-air and snow candidates share a 0xff run
from byte 21, spanning 1,027 and 997 bytes) without assigning cells to it. Two leads corrected:
the 32-cell loop dispatches rasterization jobs, not serialized records (later jobs delete
cells), and several 0x9b3xxx serializer entries are adjusting thunks to byte-oriented readers.
Petri is parked as an optional RE; the real-grid validation now rides on slice A — batch
capture dumps the LIVE grid (real Noita data) to a file, which fidelity's real-grid mode will
consume, so the parked bitstream no longer gates anything.

Update 2026-12-17 (later 6): slice A outcome 3 landed (sol, 14b3031): FastLZ is the petri
codec (Noita Wiki + NoitaMapViewer; zlib/LZ4/zstd all failed); all 18 save chunks decode, and
the populated chunk world_1024_512 ran 60 offline passes with CPU≡GPU bit-exact and all 8,248
water-family cells conserved (offline medians: cpu 30.11 / metal 2.37 / wall 165.53 ms).
Sources promoted to poc/gpu-sim/ (vendored MIT FastLZ, saveprobe.swift, wakextract.swift) so a
clean clone reproduces the round-trip. Still open for the full-game MVP: the runtime switch
install, the in-frame read point (streaming-at-present unproven; the candidate root chain
lacks live identity proof), frame-effect numbers from one batched quiet launch, and slice B's
ordered move log. Terra takes fidelity's real-grid mode over the save chunk's grid.

Update 2026-12-17 (later 7): fidelity's real-grid mode landed (Terra): on the decoded saved
raster the GPU-vs-reference drift sits AT the RNG-realisation floor — 0.11% of window cells
(5-6 differing lines per 128) at f60 and f600 against floors of 0.10% / 0.07% — LOWER than the
synthetic basin's 0.43% / 0.92%, and same-order with the floor means realisation, not rules.
The chunk has no lava, so the rule gap stays undetermined on real data; the offline-projection
caveat stands. Sol takes the in-frame read-point proof (streaming trace + candidate-root live
identity + idle-swap checksum), then the switch install + one batched quiet launch + the
frame-effect numbers.

Update 2026-12-17 (later 8): slice A landed as an INSTALL (Qwen, 2af94c0): the in-frame read
point is established — top of host SDL_GL_SwapWindow gated on streaming-pending == 0, failing
closed; the candidate root chain matches 104/104 with zero mismatches across ~6840 sampled
swaps; two consecutive idle swaps agree on checksum. runtime/gsimrt.m/h + NOITAFORGE_SIM=
gpu|off (fail-closed) are installed; one batched quiet launch ran 5657 GPU runs / 5961 swaps
with mass drift ≤0.022% and up to 630 awake cells at 2048². The census refuted document order:
the live id space is two-pass (CellData document order, then CellDataChild REVERSE document
order) — the writeback mapping rides on it. Bench (jungle, uncapped, both mods): +13.6–18.3 ms
work/frame, uncapped fps halves; a separate one-big-batch baseline cross-checked it (work
16.47 ms median). The bench contract got tooling everywhere meanwhile: the batch matrix verb
(d68c13e, b4f011b), the app's Bench view custom runs (2a133af), gui-smoke aimed at the real
primary (8262175), Play Noita finding the installed app (e7f5564), and the game-dir pointer
repaired to the Steam depot (b3eefc6). Slice B (writeback: versioned snapshot + ordered
per-pass move log, exclusive-access window, checksum extended to the writeback) is in flight.

Update 2026-12-17 (later 9): Astra's review landed (poc/gpu-sim/REVIEW-Astra-2026-12-17.md):
ON TRACK WITH CORRECTIONS. The 88.1% ceiling figure covers all lifted code (RenderTiles
included); the target is the chunk-jobs critical path, and a REPLACEMENT MILESTONE is inserted
between integration and the default-path call (EXECUTION-MODEL item 5: four arms — Guest /
shadow A-B / Suppress-only / Replace — interleaved, heavy + jungle; the shadow cost alone would
need 66–116% displaced baseline work to break even, so replace must win directly). Slice B's
draft took six binding corrections (fail-closed opt-in writes; the threaded-world receiver
vtable 01017b24, not main; AL byte-return semantics; reject incomplete logs wholesale + the
sparse-index width bug; transaction/generation validation; the bench-log id=255 census exception
disproves "only two exceptions" across scenes). Fidelity corrections queue behind B (Steam
0070b200's RNG constants differ from the Swift reference's; the 0.022% mass figure is spread
between guest inputs, not identity preservation; the smAny/WkPrev kernel races). P6.8 stays
parked — Metal work spends GPU time; reopen only on a combined timeline showing spare capacity.
The play-test shape is defined: shadow mode signs off no gameplay; opt-in write on a scratch
save is the first visible integration smoke; the replacement arm is the owner's gameplay
comparison.

Update 2026-12-18: Slice B landed (bcabd60, a9cc4c1, 94bc769): the writeback is installed,
proven (1826 runs / 112.8M events, applied=all, reproject EXACT, per-pass checkdump
kernel==replay at all 60 passes; the wb artifact verified distinct from the hold-only one —
the world's own change) and measured (jungle uncapped, both mods: base 15.28 ms work / 63.40
fps vs gpu+wb 53.73 ms / 18.82 — +38.45 ms work/frame, ~+20 ms over the hold-only arm).
Astra's SECOND review (poc/gpu-sim/REVIEW-Astra-2-2026-12-18.md): ON TRACK WITH CORRECTIONS
— item 4 closes as a live integration demonstration and writes stay experimental, but the
transaction-safety bar is open: the threaded receiver is pooled per job (first-match scan +
cached receiver ≠ ownership), a corrupted equal-density replay passed every EXACT check, and
break-even now needs 252% baseline displacement. The tranche in flight: tick/region receiver
ownership, real identity/failure gates (negative controls that fail; separate
produced/rejected/committed/verified counts), and pricing a LIQUID-ONLY batch against
suppress-only (94.5% of replay movers were fire/fire at 0.25, zero lava) with the live
lava/water probe and the fidelity RNG-constants fix. Item 5 is reshaped: price the batch
first, build Replace only if the budget closes; the play test runs in two stages (shadow,
then opt-in write on a disposable save).

Update 2026-12-18 (later): Slice C landed (3c57235, e4bb70c, 88094db, 1063d53, b28f9d1) —
review 2's correction tranche is done. The transaction clears the bar: ownership inventory
(all 64 receivers; grid-match operative, the region rule has no data), consumer brackets
(dirty 3108/3108; ACC only inside the commit window), negative controls that fail,
separated produced/committed/verified counts (8,710,070 ×3), resident-mask reprojection
with live pointers, strict idle (strictFail=3107). The interface probe settles at pass
111 with water|water and water|air controls; the fidelity reference now matches Steam's
0070b200 (214013/2531011, %101<75, canMove's true order). The pricing verdict: 97.7% of
jungle movers are fire, zero lava; a liquid-only batch cuts mover work ~44× but per-cell
costs don't scale — 252%+ displacement still needed (13.55 → 57.80 ms work/frame). NO
BATCH CLOSES THE BUDGET: writeback stays experimental, the lifted default stays, Replace
is not built. Astra review 3 is in flight; then the two-stage play test (shadow, then
opt-in write on a disposable save) and the owner's ratification of the default path. The
in-world f600 seedprint gate is still owed.

Update 2026-12-18 (late): Astra review 3 (poc/gpu-sim/REVIEW-Astra-3-2026-12-18.md) —
ON TRACK WITH CORRECTIONS — takes the decision: KEEP LIFTED DEFAULT, park the present-time
writeback, don't send the owner into a write-enabled play-test to decide it. Corrections:
the attribution test misreads the receiver fields (+540/+544 indices, +548/+54c shifted
origins — not widths) so ownership stays open; the brackets prove local state, not
delivery; the pricing floor is a 23.25 ms median excluding apply (326.6% displacement;
0.394% liquid across the nine post-window milestones) — items 5(a–c) are deferred, not
falsified, and the full-box stop records separately from the unpriced replacement
hypothesis; the probe overclaims (pools drain at the edges without mixing; every move
goes into air; only 7 of 815 rolls identify the rule) and has a buffer-lifetime
regression (probe 128 128 2 rc=1). Slice D is the correction tranche: probe buffer +
direction-byte comparison + pair accounting, attribution coordinate recomputation,
corrected record numbers, control hardening (equal-density fixture, pre-mutation
completeness, mutations-before-verification), and the drift rerun for the corrected
fidelity model. The owner's ratification of the default path goes to them in parallel.

Update 2026-12-18 (Slice D): the correction tranche landed (42b8d3b, fae24c6, 2504414,
763a124) — the probe's buffer lifetime fixed (rc=0 on 2/3/1200) and its fixture reproduces
Astra's independent replay exactly (1,525 moves, last at 110, 7 discriminating); the gates
hardened (three controls fail as required, dense coverage before mutation, mutations counted
before verification, predSwaps tested, census skips counted, idle pair owed); attribution
recomputed with the corrected coordinates (jungle owned=337/multi=426 of 123M — thin; grid
equality operative — and the scan IS the commit authority, final7 logs it at [COMMIT]; Slice E
revalidates the inventory per run and records the owed real authority); pricing corrected
into the record (326.6%/384.8%, 0.394% liquid, three claims retracted, new bench floor
18.45 ms excl-apply — corrected to 29.01 sum-based by review 4, update 14); the canMove gate executed 8/8 — Slice E rebuilds it to 13 mutation-proven tests. Outcome 7 carries an 11-row supersede
table and the owed list. The decision stands: KEEP LIFTED, writeback research-only. The
owner's ratification is pending (the ask timed out; working default: ratify). Astra review 4
is in flight.

Update 2026-12-18 (review 4): Astra's fourth review (poc/gpu-sim/REVIEW-Astra-4-2026-12-18.md)
— ON TRACK WITH CORRECTIONS — CLOSES THE TRACK: "Ratify KEEP LIFTED now. Close the track with
writeback parked ... Nothing between here and ratification. The owner has a decision to record,
not a test to run. An ask timing out isn't assent." The corrections are Slice E: the timing sum
(18.45 excl-apply was a median-of-components — the sum-based floor is 29.01, vs C's 23.25 on the
same convention), the drift scene (54/35 and 88/88 belong to columns; basin ge75 f600 is
84/87, the basin seed-pair distance 29), the historical pointers (252% only for B; C 326.6%; D 384.8%; 97.7/2.3
retired as representative; 474,294 is the fire count, not the denominator), the blind control
(replaced with the disjoint density-neutral pair), the mixed-axis rates (dropped; raw matrix
preserved), the 40-bit wide-key hole (validate before narrowing; share the validator with the
CLI), the Swift tests that never reach their branches (reset to a known passing roll, flip one
input at a time), and the ownership claims (the scan still selects — final7 logs it at
[COMMIT]; all 337/426 attribution hits are by run 600). Outcome 8 records the dispositions.
The ratification awaits the owner's word; the working default remains ratify.

Update 2026-12-18 (Slice E): the last correctness tranche landed (c694242, a2450c4, 1fcba2d,
4081971) — Outcome 8 records a disposition for every review-4 finding: the blind control
replaced (disjoint density-neutral pair, all three fail as required), the wide-key hole closed
(shared validator, both paths; Astra's 1<<32 feed now fails rc=2), failed prefixes contained
(rejected counted, prediction invalidated on mid-fail, verified-only bbox), inventory
revalidated per run (attrStale=0; degenerate rect no longer owns (0,0)), the scan's authority
claim corrected (it IS the commit authority; real job authority owed), pricing sum-based (29.01
vs C's 23.25, same convention; scan cost UNESTABLISHED), probe rates replaced by the
candidate/roll/executed stratification (Astra's tally reproduced), the canMove suite rebuilt to
13 mutation-proven tests, drift scene attribution fixed. Gates: checkdump rc=0 (3 controls),
harness 19/19 + 24/24 --bl, probe rc=0, fidelity 13/13, proof run final8 (2,065,098 events,
all gates zero). The track closes: only the owner's ratification is outstanding (working
default: ratify). The product is repackaged and installed (~/Applications/NoitaForge.app,
07:44). gui-smoke currently fails on the LOCK SCREEN — every app's AX tree empties there
(Finder included), so it re-runs green on unlock; not a regression.

## Queued, in order

### 1. Hard audio phase, hardest bits first
EVIS / parameter-sheet resolution, music-beat sync, a trace corpus from live sessions, and reading
fmodstudio.dll's chunk deserializers for exact field offsets. The playbook and the review #2
corrections are in ROADMAP's hard-audio section. Live game tests as needed: audio has to sound in
the real game, not just in nfplay. Multi-session by nature (the POC scoped the full engine at
3-6+ months); each run reports what it achieved. Inputs: poc/fmod-engine/FINDINGS.md,
docs/ROADMAP.md.
Status 2026-12-11: done through pass 11 and merged into main (poc/audio2 fast-forward at 83413c2).
The native backend is the shipped default (NOITAFORGE_AUDIO unset = native, =fmod opt-in fallback)
and was live-verified against the FMOD oracle (menu beats 92/92 identical, scatterer children,
key22-gated ambience, cast pair). Remaining gaps: static bus chains,
per-voice send routing, per-bus summing stage, SPIB u_a/gate39 semantics.

Status 2026-12-11 (later): the owner ear-test found a silence bug: 991 of 2764 timeline clips are
loop beds (window longer than sample) and the voice producer idled at sample EOF, so every bed
died after its first pass. Fixed on poc/audio3 (3521866 producer loop-fill, 44554d5 native mix
WAV dump, regression gates 39/39, pre-fix binary fails exactly the new gate). The owner's
re-listen then reported broad fidelity gaps (spurious reverb tails, sounds not playing correctly,
"too many to list"), so this item reopens as an automated fidelity bench: an FMOD-oracle
full-coverage event matrix (offline, headless, rerunnable, nice'd) plus record/replay of the
game-driven call stream, with defect-catalogue-driven fixes, each gated by measurement. Live runs
are halted while the owner uses the machine; any future capture is one batched quiet launch on
the owner's go-ahead.

Status 2026-12-12: the automated bench landed (poc/fmod-engine/audiobench.c, one scenario driver,
two links, no window/device/input): all 966 events x up to 3 param variants (2716 rows), verdicts
pass/missing/silent/tail/envelope/band/nan, tolerances calibrated on an FMOD-vs-FMOD noise floor.
The offline trace replayer (replay.c) re-drives recorded streams against the native skeleton
headlessly; proven on the owner's smoke trace. Catalogue measured, four defect classes fixed on
poc/audio3: NaN blowup (9 ambience sheet layers shared one snapshot:/cave feedback state -> loop
gain > 1 -> process-wide mix poisoning = the owner's in-world total silence, menu unaffected; fixed
with per-registration DSP state, snapshot dedupe, feedback clamp, output sanitizer), -80 dB
contributions dropped instead of muted, nested sheet-only targets, bench DSP clock, MBUS pair +
f80 clip gains. silent-native 219 -> 1, nan 6 -> 0. Remaining, labelled: envelope/band
gain-staging residuals (static bus chains, seeded-param ctrls on flattened clips, resampling HF
rolloff) and tail rows = snapshot reverb scope (master stage feeds returns from the full mix; fix
direction per-voice SEFB send routing) = the owner's "reverb on other things". Loop regions moot:
zero LOOP chunks in all 2,164 samples. Open: one live crash after liquid_flow STOPPED (guest-
callback side; replays clean offline). Tier-2 seeding needs one batched FMOD capture (~5-10 min,
window once, quiet) on the owner's go-ahead; after it, no further live runs needed.

Status 2026-12-16: the audio default flipped (a180431, cont81): `NOITAFORGE_AUDIO` unset now
resolves **lifted-fmod (soft)** — the game's own FMOD, translated, to the default output
device — with an audible native fallback in the same launch when the 4-module artifact is
unavailable (logged reason); explicit env/saved values stay fail-closed. The native backend is
no longer the default (it remains selectable). Records: docs/AUDIO-PASS-65-LIFTED-FMOD.md,
docs/AUDIO-PASS-66-STEAM-SAVES-AND-SIGNING.md, docs/RELEASE.md "Defaults changed".

### 2. Steam save sync: live end-to-end validation, then docs
Snapshot the saves first. Then the live test: start a game session, save and exit, push with
`swift tools/noitaforge.swift cloud sync`, confirm the cloud holds the save, simulate a fresh machine by
pulling into an empty dir, confirm a byte-identical restore. Update the docs to confirm the
validated flow. Also write the Windows save transfer note: Mac and Windows AutoCloud storage are
separate and platform-gated, so pre-existing Windows saves need a one-time transfer (log into the
same account on a Windows machine, let AutoCloud download, copy the save dir over, then NoitaForge
sync carries them from there). Inputs: ROADMAP item 5, docs/DEVELOPMENT.md.
Status 2026-12-11: the Windows save transfer note has landed (docs/DEVELOPMENT.md, "Windows save
transfer (one-time)" subsection under Steam integration); live end-to-end validation is still
queued and remains this item's core.
Status 2026-12-16: the Windows saves transfer also landed as a native CDP path —
`cloud import-cloud` drives Steam's own cloud page (798 files on the tested account,
snapshot-first, ~103 s parallel sweep; docs/DEVELOPMENT.md "Windows save transfer",
docs/AUDIO-PASS-66-STEAM-SAVES-AND-SIGNING.md). Live end-to-end validation of the
app-managed sync is still this item's core.

### 3. Mod / dev kit
Fold the roadmap's dev-mode ideas into one kit: a live Lua bridge (console, REPL/hot-reload,
telemetry into the running lua_State), a .wak asset workbench with a sprite/animation previewer,
and whatever the mod CLI story still needs. Scope against ROADMAP before building.
Status 2026-12-11: scope done (build/modkit-scope.md in the main worktree, untracked). Ranking:
the native mod-cli port first (parity-oracled, unblocks the kit), then the live Lua bridge MVP
(guest-driven poll, file queue, behind NOITAFORGE_LUA_BRIDGE), then the .wak workbench (census
gate first, read-only). M1 (mod CLI) landed on poc/modkit and merged into main: parity 63/63
against the sh oracle (it caught a real CRLF grapheme bug in the port), sh tool retired,
selftest 12/12 native-driven. M2/M3 (Lua bridge host tests, then the runtime behind
NOITAFORGE_LUA_BRIDGE) start on poc/lua.

Status 2026-12-11 (later): M2/M3 landed on poc/lua (pushed c310f3b): lua_test 53 checks off-state
(byte-identical proof) / 78 on-state including all four safety cases; M4 (live poll test) waits
on display coordination. The .wak workbench built on poc/wak: census (all 13 invariants hold,
14,745 files, NUL-separator layout facts), native CLI noitaforge-wak (list/info/extract/stats,
7/7 harness, gap anomalies warn not fail per owner decision), and the previewer model layer
(1,225 sprite defs, 3,282 live clips, 6/6 model tests, two real bugs caught) with a six-item
visual checklist pending. Remaining in this item: wak ref-audit verb, wak.swift/wakmodel.swift
parser unification, mod-CLI game-closed refusal hardening, previewer visual pass.

### 4. GUI app expansion
Grow the setup/management app around the new tools as they land: cloud sync controls, save
manager, audio backend switch, later a bench view. Native SwiftUI, matching the existing app.
Status 2026-12-11: the audio backend switch landed (Backends card in the setup window; the native
option unlocked with the audio merge, FMOD made an optional setup step). Cloud sync controls,
save manager and the bench view remain.
Status 2026-12-16: the Backends card now carries the cont81 defaults (Metal, lifted-fmod —
"Metal (Default)" / "Lifted FMOD (Default)"); the Save Manager card grew Delete Snapshot,
Delete Backup and Wipe Slot behind confirmations plus full validate findings; the Windows Saves
import card and the Bench view card have landed (docs/SAVE-SYSTEM.md,
docs/CLOUD-AND-SAVE-HANDOFF.md, docs/AUDIO-PASS-66-STEAM-SAVES-AND-SIGNING.md).

### 5. Perf bench runner with stored evals
Build on runtime/bench.c: run benchmarks, store every run (version, date, machine), and diff
across runs so regressions are visible and reviewable. Results stay outside the repo.
Status 2026-12-12 (poc/system-improve): the store and diff tool is built and offline-tested
(`build/benchrun`, logic in runtime/bench_store.c, unit tests in runtime/benchrun_test.c).
Records are one text file per run under ~/Library/Application Support/noitaforge/bench-runs/
(never in the repo; record refuses in-tree stores), stamped with version/date/machine, and
`benchrun diff` surfaces per-metric regressions against a threshold, with a marked baseline.
perfbench.sh/perfab.sh are not rewired yet (that wiring needs a live session to parity-prove);
see docs/BENCH-RUNNER.md for the format, the diff semantics, and the intended wiring. Note:
runtime/bench.c turned out to be a microbenchmark over a lifted image, so records ingest the
perfbench scene runs instead, which are what A/B decisions actually use.

### 6. Engine native upgrades: survey
Audit the remaining HLE surface in runtime/ (kernel32, user32, ws2_32, wininet and friends) for
native replacement candidates, plus the parked ideas (host-memory offload, symbolicated crash
diagnostics). Rank by value and risk; report with a recommendation per item; implement only what
the survey justifies.
Status 2026-12-11: survey done (build/hle-survey.md, untracked). Nothing structural to implement:
every import the measured sessions call is answered by a real implementation, and symbolicated
crash diagnostics already merged. The one implement-now item landed (the six stale libm entries
dropped from the envtest gap ledger). The 62 zero-call unregistered imports stay deferred until
the crash reporter names one; host-memory offload and the kernel32 watchdog cluster stay parked.

### 7. Native tooling migration: retire the sh scripts
The standing directive (no new sh scripts) applies to everything above; this item retires what
already exists. Inventory tools/*.sh, migrate user-facing entry points first (the noitaforge.sh
CLI and its verbs, mod-cli.sh, save-snapshot.sh, screenshot.sh, steam-sync.sh), then the build
and dev harnesses (check.sh, perfbench.sh, perfprof.sh, pgo.sh, build_*.sh, package_app.sh,
make_dmg.sh and the rest). Swift precedent exists (launcher.swift, wizard.swift, setup_gui).
Rules: each migration keeps behavior identical, proven by running both and diffing outputs; the
script is deleted only when its replacement is proven; the user-facing entry point stays equally
ergonomic (one native command, same verbs); docs and README references update as scripts go away.
Status 2026-12-11: the inventory deliverable exists (docs/TOOLING-INVENTORY.md: all 26 scripts,
categories, references, proposed migration order). Interim fix landed: tools/screenshot.sh
window-capture selection hardened to pid + largest area (title filtering breaks under Screen
Recording redaction; build/glmeasure/drive.sh likewise). Migrations themselves not started.
Status 2026-12-12: first migration done: save-snapshot.sh retired. The native save manager
(build/native/noitaforge-save) reproduces its whole-save contract: the dispatcher's snapshot verb
routes save/restore/list/delete onto snapshot / restore-all / list / delete-snapshot. Parity was
proven by running both tools on paired fixture saves and diffing exit codes and filesystem state
(25 matched, 0 diffed; the accepted differences are documented in docs/CLOUD-AND-SAVE-HANDOFF.md)
before the deletion. The save manager itself also grew validate, sha256-manifested backups and
per-slot restore, and the setup app carries a Save Manager card (docs/SAVE-SYSTEM.md).
Status 2026-12-16: DONE — the shell layer is fully deleted (630929a "Remove Shell Scripts, Go
Fully Native"): zero .sh files remain in tools/ and every dispatcher route is native (test →
check.swift, app → package.swift, cloud → steam-sync-wrapper, doctor/bench/ab/prof/play/shot/
gui-smoke → dev.swift). End state: docs/TOOLING-INVENTORY.md "Current migration status".

### 8. Commit style guide, then history cleanup (unblocked)
The current history is the problem: 252 commits, 185 subjects over 72 chars, 126 over 100, worst
1,023 chars. Deliverables, in order:
1. docs/COMMIT_STYLE.md, modeled on the LibreChat history the user pointed at
   (github.com/LibreChat-AI/LibreChat): emoji + type prefix (feat, fix, test, docs, chore,
   refactor, perf, build), one title-case sentence as the subject, hard cap around 72 chars, no
   paragraph subjects; optional body wrapped at 72 chars, bullets for lists; one logical change
   per commit. No PR numbers; we have no PR workflow.
2. Enforcement: every commit from here on follows it, including every dispatched agent (add it to
   the brief template).
3. History cleanup, unblocked 2026-12-10: the user relaxed the never-re-tag rule (re-tagging is
   fine when cleanup or a bug fix needs it), and the unused tags are already gone (v0.1, v0.1.2,
   v0.1.3 were local-only and never pushed; deleted). v0.1.0 and v0.1.1 stay: they carry the
   published releases, and the cask pins the v0.1.1 DMG sha, which a git rewrite cannot change.
   Protocol: back up first (push a history-backup branch), dry-run the rewrite on a mirror clone,
   default to a message-only rewrite (same commits, same order, subjects per the guide; squashes
   only if clearly safe and reported), re-point the two release tags, force-push, then verify the
   release pages, DMG assets, and cask still resolve.
   Status 2026-12-11: deliverable 1 is drafted, uncommitted (docs/COMMIT_STYLE.md exists);
   deliverable 2's enforcement line is live in agent briefs. History cleanup (deliverable 3)
   stays later, after the Metal branch settles.

## Done recently
- GPU-sim Slice A landed (2026-12-17): the in-frame read point is ESTABLISHED and the
  runtime switch INSTALLED — the sim runs on the live 512² grid every quiescent frame
  (root identity 104/104 across ~6840 sampled swaps; idle-swap checksum equality;
  5657 GPU runs / 5961 swaps in one batched quiet launch, mass drift ≤0.022%);
  NOITAFORGE_SIM=gpu|off fails closed; jungle uncapped bench (both mods): +13.6–18.3 ms
  work/frame, uncapped fps halves (2af94c0). Slice B (writeback onto the cell objects)
  is the tranche in flight.
- The bench line got the owner's contract everywhere: one-big-batch matrix verb
  (jungle default, medians + min–max, span>2x unstable flags, perfbench+fps mods per rep,
  d68c13e/b4f011b), the app's Bench view custom runs (2a133af), a jungle baseline batch
  cross-checking the agent's numbers (work 16.47 ms median), and gui-smoke fixed to aim
  at the real primary button and accept its real product (8262175) — Play Noita now finds
  the installed app (e7f5564). The recorded game-dir pointer was a dead temp; resolution
  falls through to the Steam depot (b3eefc6).
- GPU compute-sim MVP landed: engine (full liquid CA, mass-conserving, CPU≡GPU bit-exact) +
  native test harness (19/19, medians, visual artifacts) — a0ade70, a60ab6e; records in
  docs/EXECUTION-MODEL.md + poc/gpu-sim/README.md, pitch cross-refs in 1075359.
- Shell scripts deleted; the tooling is fully native Swift (630929a, 2026-12-16).
- cont81 defaults shipped: Metal graphics + lifted-fmod audio (a180431; owner hearing passed —
  docs/RELEASE.md "Defaults changed").
- Windows saves import (CDP), Save Manager delete/wipe + full validate findings, Keychain
  session marker + stable release signing (docs/AUDIO-PASS-66-STEAM-SAVES-AND-SIGNING.md,
  2026-12-16).
- Steam save sync implemented and committed (12fd249); live validation is queued item 2.
- FMOD replacement POC complete and committed (dbe1df2).
- v0.1.1 released (tag at d19d460).
