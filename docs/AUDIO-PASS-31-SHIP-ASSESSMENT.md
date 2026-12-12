# Pass 31: Native audio ship assessment

2026-12-13 · `poc/integration` at `c450c9a` · Decision for Ember

**Do not ship native-only as a finished replacement now.** Continue native.
Implement safe backend selection next, then spend the next detection budget
on identical-call boundary and pressure replay. Offer a native-default preview
with owner-supplied FMOD as the escape hatch. If stock fidelity is mandatory
for everyone, pursue written embedding permission before promising it.

Basis: coordinator-verified [Passes 28-30](AUDIO-POC.md#pass-30-2026-12-13-pocintegration-remaining-ranked-units),
the [coverage audit](AUDIO-PASS-27.md) and [mirror record](AUDIO-PASS-28-DUALPATH.md).
This is a desk assessment. Thresholds, costs and risk weights below are proposals,
not new measurements. All effort figures are AI-agent hours.

## 1. What could we honestly certify?

“Zero known defects” is a statement about an issue register at a particular
revision. In principle these lanes can support **zero unresolved release
blockers on named banks, builds and tested scenarios** after triage. They
cannot certify arbitrary FMOD Studio behavior. Today even the narrower claim
fails. Publish the manifest, exception list and supported scope with any verdict.

| Lane | What it can establish | What escapes |
|---|---|---|
| Catalogue | Both sides enumerate 956 events and 10 snapshots; 2,706 ranked variants catch broad tone, gain and lifecycle changes | Enumeration is not excitation. Snapshots need a source. Distance zero hid 744 wrong 3D curves. PLAYED can coexist with silent PCM. |
| Sequential scenes | Whether gameplay requests a sound at all, including feedback from backend queries and callbacks, and what reaches the device | Simulation drift changes contacts, timing and even the actions compared. |
| Simultaneous mirror | First differing result on the same guest calls, with primary-only guest callbacks | Cannot see a call omitted by the primary, alternate guest history or actual shadow device output. Invalid clock windows are holes. |
| Identical-call probes | Isolate causal boundaries and measure audible output without a playthrough | Current `dualprobe.c` drives one event and one parameter; whole-render RMS can hide a buried attack. Equal schedules do not synchronize random draws. |

The input is a **history**: bank/version and load order × nested conditions
and parameter trajectories × source/listener motion × update phase × prior
playlist draws and timeline state × concurrent voices, priorities and release
tails × bus/snapshot/compressor history × guest feedback × device scheduling.
Even finite float values permit unbounded call sequences. Unknown authored
combinations can be sampled further; unbounded histories and unobserved
perceptual effects cannot be eliminated by counting paths.

* **Measured:** ambient sheet beds dominate (`ambience` var1 5.8× stock RMS,
  temple +4.23 dB); wet/dry residuals around ±2-3 dB. These can mask cues.
* **Unresolved:** busy virtualization versus stealing, assassin timeline
  (about 120 ms before pitch correction, not remeasured), music transition
  timing and modb1 fit quality. No basis to label all four audible bugs.
* **Close and retain as controls:** restored sheet children and lifetime,
  explosion MATCH at seven sizes and live mid-size playback; healthy blob
  death. Far rock silence at/above 350 px is stock behavior. Menu picks vary
  within stock. The 140 ms limb cooldown agrees outside a roughly 12 ms
  update race. None warrants another event-specific gain patch.

## 2. Buy boundary coverage, not a Cartesian product

For event `e`, count `D_e × C_e × product(grid sizes of relevant parameters)`
before repeats, phases, durations or snapshot contexts. As a sizing example
only, 956 events with three five-point controls, five distances and four
loads give **2,390,000 paired cells**, 7,170,000 at three repeats. A fourth
control multiplies that by five. Even unordered distinct event pairs alone
number 456,490. The real count needs a bank-derived manifest. A grid still
skips a thin sheet interval unless it knows the edges.

Budget **24-48** for a sharded general grid driver, manifests, reset checks,
storage and first triage, excluding fixes and unlimited reruns. Measure a
stratified 100-cell pilot first: paired jobs × measured seconds/job ÷ workers
gives ideal elapsed seconds before retries. Record cold starts and long loops
separately. Stream metrics, retain short PCM only for anomalies and controls.
Do not commit to a full sweep on guessed throughput.

### Minimum useful contract: 3,576 base cells plus bank-derived edges

| Tier | Exact schedule | Paired cells |
|---|---|---:|
| A: reachability | Every ordinary event at listener origin, authored defaults then one stock-exciting witness from catalogue or solved conditions. For unconditional duplicates use a pause/resume/stop lifecycle instead. | 956 × 2 = 1,912 |
| B: distance | For each of 794 spatial events reuse A's witness at 87.5% of the min-to-max interval and just beyond max. Compare to stock, never assume every curve goes silent. | 1,588 |
| C: snapshots | Each snapshot on a calibrated affected dry source and a sustained bed; baseline, engage, release in one trace. | 10 × 2 = 20 |
| D: contention | Eight sentinels (rock, explosion, gold, limb_attach, assassin loop, temple bed, blob death, music transition) × 32/64/96 background voices × bed-heavy or transient-heavy mix. Inject target, release pressure, observe recovery. | 48 |
| E: named controls | Explosion size 0/5/20/45/60/100/200 plus one limb burst at 0/50/100/137.5/140/150/300/600 ms. | 8 |

Count calls within a trace as observations, not new cells.

Add three cells per distinct reachable `(event, conditioned branch, control,
threshold)` including automatic Distance: predecessor, exact and successor
in the valid domain, using discrete neighbors or representable floats.
Hold ancestors and other predicates at a satisfying witness. Add one interior
witness for each still-unhit reachable leaf and one crossing trace per
automated control (both directions while playing). Include cap+1 and
cooldown ± one update bursts per distinct admission policy. Emit planned,
unique, executed, invalid, unreachable-with-proof and unresolved counts by
path; deduplicate identical schedules and record aliases. Freeze the resulting
denominator before scoring. No stock excitation means unresolved unless
silence is independently established. Never let a parser omission on both
sides count as coverage: reconcile against stock bank enumeration.

**Driver and verdict.** Extend `poc/fmod-engine/dualprobe.c` with the burst
schedule, not 3,576 shell invocations of its current CLI. Pin bank, DLL,
runtime and build hashes, sample rate (48 kHz), update quantum, listener,
bus state, ordered calls and logical IDs. Run both mixers offline at integer
sample targets with recorder callbacks, aligned PCM windows and clean resets
(verify shuffled order against cold runs). Log actual active load, admission,
PLAYED/STOPPED, timeline and first differing call. Verify pressure really
persists. Include attack, steady state, two wraps where applicable, release
and tail; timeout or lag over one update invalidates the observation. Run
three repeats of deterministic cells; rephase races by ± one quantum.

* Require identical deterministic return/admission, audible presence, child
  and terminal semantics on all repeats. No stuck/leaked voices. Compare
  onset and timeline at fixed checkpoints within 50 ms, no accumulating
  drift; inside a boundary race require overlapping stock/native transition
  brackets within one update. Recheck assassin explicitly.
* Per active window require absolute RMS level error ≤3 dB, including
  snapshot deltas and foreground-to-bed contrast. Use isolated taps or a
  verified repeatable bed-only control; total mix power cannot clear D.
  Flag reverse silence using Pass 27 thresholds (quiet <0.00001, audible
  >0.002); investigate intermediate levels against stock noise and callbacks.
  Preserve independent band flags. No unexplained one-sided audible cue.
* Random cells: fixed inputs, seed where supported, independent draws
  otherwise. Start with 20 trials per side and a second stock cohort.
  Require median level within 3 dB, onset within 50 ms and differences in
  hit rate and median child count no larger than stock split differences
  plus 5 percentage points and one child respectively. Escalate unstable
  controls, rare branches or borderline results to 100; unresolved stays
  open. Never waive a consistently absent stock-audible layer as RNG.
  Verify planted dropped-child and -6 dB controls fail and clean controls pass.

**Risk retired:** no measured fraction of unknown defects exists. For
planning, assign 100 residual risk points to call-local behavior (50),
state/load interactions (25), guest divergence (15) and device/perception
(10). If this matrix detects 80%, 40%, 0%, 0% respectively, it exposes
**50/100** versus **25/100** for a few live scenes assuming 10%, 20%, 60%,
60%. These are explicit priors, overlapping, not probabilities or additive.
Only fixing and rerunning retires exposed risk. If 20 points shift from
local to guest, the estimates become 34 and 35. Replace assumptions with
per-lane recovery of held-out historical faults and planted mutations.
Keep live checks. Skip arbitrary pair products, permutations of random
seeds, exhaustive motion, mods, device matrices and node-by-node DSP parity.
Expand only around a reproduced class or an uncovered high-impact branch.

## 3. Native-only release scorecard

All rows required on one candidate with diagnostics off for ordinary gates.
Missing evidence blocks release. Keep Pass 27's quality limits; raise the
catalogue regression floor from 1,550 to 1,900 given 1,905 ±5. A count
protects shared gains but cannot compensate for a lost foreground cue.

| Gate | Current score and gap |
|---|---|
| Frozen 2,706 keys, ≥1,900 passes, no unexplained foreground regression | **Count pass** by 5 (1,441 → 1,905); 801 non-passes need classification, not 801 proven defects. Band verdicts 724 → 253. Report overlapping predicates and lost keys. |
| Absolute dB p95 ≤6 on mutually audible keys; ≤10 repeatable factor-three extremes; zero unexplained foreground reverse or masked cues | **Open / known level failure.** 44 → 38 raw extremes; recheck union of old and new with paced repeats, at least 28 of current 38 must clear. Current p95 and repeatable count unknown. Temple exceeds 3 dB by 1.23 dB. |
| Replay: 100% accounted, zero invalid/unresolved required cells, zero reproducible out-of-contract divergences | **Blocked.** Selected matches only; full 3,576-slot base and generated edge manifest unscored. All 48 pressure schedules owed. |
| Live: hall, busy and held-out biome/music transition including pause/resume; three matched action runs per backend per scene | **Open.** Hall stock/stock 61 vs stock/native 76 post-fix; busy 302 vs 371 pre-fix. Differences of 15 and 69 rows are leads, not defect counts. No complete post-fix three-scene set. |
| `nativetest gated` 39/39; `banktest` err=0; `banks` 78/78 | **Pass, pass, fail** on reported gates; two checks short in modb1 (4/12 correlation, one range outlier). Pitch and both tails genuinely pass. Isolate envelope/bleed; validate a replacement rate oracle against stock and planted wrong rates before changing any test. |
| Owner blind A/B plus normal play | **Open**, 0/4 documented post-fix acceptances. Earlier “pretty good” preceded the explosion fix. |

For live scoring reject mismatched world/contact/action fingerprints; require
100% scripted action coverage. Compare per-action class rates against the
maximum stock/stock pair spread across repeats. Replay every excess and
every foreground anomaly even below that floor. Require zero unexplained
excesses, missing/extra deterministic cues, stuck beds or device dropouts;
p95 onset error ≤50 ms, p95 contrast error ≤3 dB, no repeatable foreground
deficit >6 dB. Stock instability means reacquire or isolate, never subtract
302 rows. Then blind-randomize impact, combat, transition and pause/resume
pairs at matched playback gain (preserve internal balance). Require 4/4
actions audible, zero repeatable distracting jumps, masking or omissions
including normal play. Owner judges the result, not the fault inventory.

## 4. Ember's next change: persistent launch choices

**Extend Setup → Backends.** `tools/setup_gui/SetupApp.swift` already has
`Backends`, `BackendsModel` and `BackendChoice`; FMOD is always enabled.
Keep this panel accessible after install. Show saved and effective choices,
override source, “Applies next launch; quit Noita first”, and Reset to defaults.
An in-game mod loads too late for backend initialization. No new knobs:
game volume stays in game; library location, device output, stub, tracing
and dual remain environment-only.

Use `~/Library/Application Support/noitaforge/settings`, UTF-8, one literal
`key=value` per line, no shell evaluation:

```text
NOITAFORGE_AUDIO=native
NOITAFORGE_GL=gl
```

Accept only `native|fmod` and `gl|metal` respectively. Both require restart,
neither requires rebuilding. Label OpenGL stable and Metal experimental.
Last valid duplicate wins; ignore and log invalid entries. Create parent,
preserve unrelated entries, atomically replace on selection, surface write
errors and revert UI on failure. Reset removes both keys. Do not generically
export arbitrary file entries. Keep other supported preferences separately
allowlisted.

### Resolution and load contract

1. Share one resolver between Setup, wizard, launcher and a raw-run helper.
   Capture **original process environment > saved choice > native/gl** per
   key. Explicit `stub` remains dev-only. Exclude backend keys from the
   generic settings and baked-env loops in `tools/launcher.swift`; its
   immutable `env` snapshot predates `setenv`, and baked values can overwrite
   saved values. Do not promote settings to inherited overrides when spawning
   Setup. Resolve again immediately before launching the actual game.
2. Probe the **target game's** paths. Explicit `NOITAFORGE_FMOD` pins one
   library directory; no silent substitution if invalid. Otherwise try
   `dirname(realpath(BIN))/fmod_api/lib` (including local `Contents/MacOS`
   layout), target `Contents/Resources/pipeline/build/fmod_api/lib`, then
   the applicable wizard pipeline `$NOITAFORGE_PIPELINE/build/fmod_api/lib`
   or raw checkout `build/fmod_api/lib`. Deduplicate canonical paths. Pass
   the exact validated directory to the child. Never combine directories.
3. Factor `tools/wizard.swift` `installFmod` checks into the shared probe.
   Replace `stepSound`'s Studio-file-only shortcut. Require readable
   `libfmod.dylib` and `libfmodstudio.dylib`, arm64 on **both** (`lipo
   -archs` or equivalent Mach-O check). Validate wizard `inc/fmod_common.h`
   `FMOD_VERSION` as eight hex digits `000201xx` on import. Installed copies
   can lack headers: in a disposable arm64 helper load core then Studio
   with `RTLD_NOW|RTLD_GLOBAL`, resolve the runtime API list, query actual
   core version via `FMOD_System_GetVersion` on a temporary system, verify
   Studio's 2.01 line via library version metadata or matching wizard
   install manifest bound to both file hashes, and smoke-create/release
   Studio with the supported ABI. Reject mismatch, unverifiable versions,
   missing dependencies/symbols, timeout or crash. No device needed.
   Stage and validate before replacing a working pair.
4. Probe on panel open, after wizard Sound import and before a requested
   FMOD launch. Disable FMOD with specific reason and “Open Setup → Sound”
   (`tools/noitaforge.sh fmod <installer.dmg>` for dev). Stale preference:
   display “FMOD unavailable: [reason]. Using Native”, keep saved intent
   visible, log source/path/reason/effective backend to game log or raw
   stderr, and launch audible native. Never select FMOD just because present.
5. **Close the race in `runtime/fmod.c`.** For saved FMOD use a private
   soft-request flag with `NOITAFORGE_AUDIO` unset, checked before the
   current unset-default branch. Reserve hard `NOITAFORGE_AUDIO=fmod` for
   explicit process overrides. Revalidate pair identity at load, populate
   a temporary API table and publish only on complete success. On soft
   failure select `FMOD_NATIVE_SKELETON`, log and return before `exit(2)`
   or stub. Set `NOITAFORGE_NATIVE_AUDIO_OUT=1` unless explicitly overridden
   for native **and soft requests** so late fallback opens AUHAL. Correct
   misleading “silent” native log. Never switch tables after guest handles
   escape. Clear private flags when resolving explicit overrides.
6. Pass a resolved child environment to `Process` preserving Steam/overlay
   edits. Setup `launchGame()` currently opens a URL; `tools/noitaforge.sh
   run` uses `open` for installed and bypasses settings for raw. Forward
   original overrides explicitly via `NSWorkspace.OpenConfiguration.environment`
   and `open --env` (or invoke the launcher directly); let the installed
   launcher read fresh settings. Raw `NOITAFORGE_RAW=1` uses the same
   resolver/helper before executing `build/noitaforge`, replacing the
   current output-only logic. Keep direct bench binaries environment-only.

**Acceptance:** on a temporary profile test absent file, all four pairs
with valid local libraries, relaunch UI and Finder/Setup/script installed
and raw paths, opposite one-key overrides, reset, malformed values and
unwritable file. Check persisted bytes, effective backend logs, first
rendered frame and native AUHAL pulls or stock playback. Test missing
half, wrong arch/version, broken dependency, explicit bad directory and
removal between probe and load. Saved FMOD must give warning, native sound
and no exit(2); restore and retry without rebuild. Check distributed
artifacts contain zero FMOD dylibs. Owner-local wizard installs are separate.

### Switching while playing

Audio A/B is feasible as a **dev monitor**, not a live engine swap. Today's
stock shadow uses NOSOUND; native shadow disables AUHAL and is scratch-driven.
A mute bit alone cannot make either audible. Keep both rendering, primary
callbacks only; tap both final stereo streams into one device clock with
aligned ring buffers, or run two live outputs and measure/compensate drift.
Remove shadow catch-up when device-driven. Apply complementary 10-20 ms
post-mix ramps independent of guest master gain; don't mute upstream and
change virtualization. Invalidate drift/underrun windows, measure CPU and
dropouts against single-engine runs. Independent PRNG, latency and primary
history remain. Budget **6-12** extra; prefer recorded blind pairs first.

Graphics selection binds at load in `runtime/glmetal.m`. A live switch
would require draining frames, recreating context/layer, dispatch, textures,
buffers, programs and render targets, restoring guest-visible state and
rollback. **16-32+** for a prototype with little audio decision value.
Restart both selectors.

## 5. Ranked routes and stop rules

| Rank today | Route | Remaining AI-agent hours and decision |
|---|---|---|
| 1 | Native default, optional owner-supplied FMOD | **4-8** for settings including negative-path and packaging checks. Best immediate preview: no signup for native, local stock escape for equipped users. New fallback users need their own account/download. Hold the option if detection or audible fallback fails. This does not clear native's gates. |
| 2 | Authorized stock embed | **6-12** after written clearance for the exact pipeline, binaries and distribution terms, including packaging, notices and launch regression checks. Moves to first for universal stock fidelity if cleared. No clearance or incompatible terms: stop. Stock removes reimplementation risk, not guest or device risk. |
| 3 | Native-only final | **20-40** for one bounded qualification attempt after settings, **24-48** including them. No guaranteed completion estimate. Promote only when every gate above passes. |

**One sequence:** settings **4-8** → pressure replay first, then remaining
matrix and controls **8-16** → fix the largest reproduced shared classes
(beds, virtualization if confirmed, timing, modb1 oracle) **8-16** →
frozen rerank, calibrated scenes and blind-pair preparation **4-8**.
At the replay checkpoint require recovery of planted faults and previously
broken sheets/rolloff on negative controls. If controls fail, repair the
detector before expanding. After one correction budget require at least one
shared class closed on held-out cells without new foreground regressions.
Otherwise stop broad tuning. Any red gate keeps the preview label; prefer
authorized stock if available, otherwise retain the local option and publish
the residuals. If the owner requires exact stock behavior without a local
install, hold release pending permission.

Keep public bundles native-only in contents. The [standard terms](https://www.fmod.com/legal)
do not establish permission for this engine/toolset pipeline. Native's use
of setup data from the game-owned Windows DLL is distinct from distributing
the Mac runtime. No clearance is assumed.
