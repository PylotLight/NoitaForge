# Pass 27: Prove the missing hit before spending more on native audio

**Decision for Ember: fund one 8-14 AI-agent-hour detection sprint.**
Keep native only if an unattended comparison finds real in-game
differences and a shared correction survives a held-out scene. Do not
start with a mixer rewrite, another solo sweep or a request for the owner
to list sounds. In parallel, ask Firelight about runtime-only distribution
for this exact product. That answer could change the engineering decision.

Report at `6a29ebe`. Reused [Pass 24 in the ledger](AUDIO-POC.md),
[Pass 25](AUDIO-PASS-25.md), [Pass 26](AUDIO-PASS-26.md) and the retained
`pass24/group.report.tsv`, `group.matrix` and `group.bank.tsv`. Read the
installed Steam game's `data.wak` and bank strings, and checked the
published FMOD terms. No new render, live run or claimed listening result.
All estimates below are AI-agent hours, excluding external approvals.

## 1. Can native work?

**Delivery is proven; acceptable gameplay is unproven.** The installed
native app delivered 730,666 nonzero AUHAL frames with no Mac FMOD image.
Pass 24 cut factor-three level errors from 389 to 44 using shared rules.
But a successful callback can mean one child played out of four. Among
2,568 both-played rows, 242 differ in callback count, **117 of them
passes**. A short cue can disappear under a bed while whole-window RMS
barely moves. A guest that never requests a sound cannot fail a test that
itself calls Start. Neither another overall pass percentage nor more
manual playtesting solves that.

### Acceptance contract, fixed before implementation

* **Catalogue floor on every change:** exact same 2,706 event/variant
  keys and reference, >=1,420 passes, <=44 factor-three errors (43 loud,
  one quiet baseline), <=47 reverse energy mismatches, no new missing,
  silent, near-silent or nonfinite rows. On 2,181 stock PLAYED rows with
  RMS >.002 use signed `20 log10(native/stock)`. Reverse means stock
  <.00001, native >.002 over all keys. Preserve the frozen run separately
  from paced repeats: 14 of 44 extremes survived recheck, not 14 of a
  fully paced census. Report each lost pass and overlapping predicates:
  735 first-verdict band failures conceal 930 independent band failures.
* **Release targets:** >=1,550 frozen passes, absolute dB p95 <=6
  (6.23 baseline), <=10 repeatable factor-three misses after rechecking
  old and new extremes, no unexplained foreground reverse cases. These
  are proposed gates, not forecasts. Never improve them by excluding
  unstable keys or changing the reference.
* **Gameplay veto:** three aligned repeats per scene, complete action
  coverage, zero unexplained missing/extra deterministic foreground cues
  or stuck beds, p95 onset difference <=50 ms, p95 foreground-to-bed
  contrast error <=3 dB, no repeatable foreground deficit >6 dB, no
  device dropouts. A stock-unstable action is unresolved, not a pass.
* **Ear veto:** after automation passes, one short blind, playback-level
  matched comparison of four clips (impact, busy combat, transition,
  pause/resume), then normal-volume play. Require 4/4 actions audible
  and zero repeatable distracting misses, jumps or masking complaints.
  Do not normalize each cue. Objective tests triage; they cannot certify
  the owner's perception.

## 2. Replace solo testing as the primary detector

### Coverage audit: zero missing named paths, unknown action coverage

I compared unique `EVENT` paths in `pass24/group.bank.tsv` (25 shipped
banks) with `ROW` paths in `astra-audio2/f.tsv` and `pass24/group.tsv`.
Group by path, test any variant's PLAYED count and RMS independently.
`audiobench.c` enumerates per-bank descriptions, deduplicates paths
and calls Start directly.

| Coverage | Stock | Native |
| --- | ---: | ---: |
| Named paths represented / 966 | 966 | 966 |
| Ordinary paths / 956 (2,706 variants) | 956 | 956 |
| Ordinary paths with any PLAYED | 944 | 949 |
| Ordinary paths ever above .002 RMS | 919 | 932 |
| Snapshot paths represented / producing standalone PLAYED | 10 / 0 | 10 / 0 |

**Zero named paths absent from either render.** A row does not prove a
successful start. Seven paths never produced PLAYED on either side:
`fx/fx_drugged`, `fx/fx_underwater`, `music/desert/enter`,
`music/winter/enter`, `music/wizardcave/00`, `music_reverb` and
`player_projectiles/epilogue/temporary_solid/movement_loop`. Five more
never produced it on stock only: `animals/miner/_voc_stomp`,
`animals/shotgunner/_voc_jump`, `music/oneshot/02`,
`projectiles/bullet_smg_enemy/destroy`, `projectiles/minigun/destroy`.
Investigate rather than assuming missing samples. Test snapshots against
a running carrier. Count unresolved instruments, unnamed children and
failed lookups separately. These counts establish no coverage of the
gameplay actions, parameter trajectories or concurrent states that
cause those paths to play.

### First acceptance case: `rock_static_intro_breakable`

The [owner's material lead](https://noita.wiki.gg/wiki/Rock_(Material))
matches the local WAK. In `data/materials.xml` the breakable material
is a child of **`ice_static`**, not `rock_static_intro`. It overrides
`audio_physics_material_wall` and `_solid` to `rock`, has crackability
100 and converts to `rock_static_box2d`, also rock/rock. The moving body
has `solid_break_to_type="rock_static_intro_breakable"`. Neither declares
its own `audio_physics_material_event="rock"`; ordinary `rock_static_intro`
does. I decoded the non-visual biome PNGs in memory and found its
`wang_color=ff0a3355` RGB in `data/biome_impl/mountain/hall.png`
(2,131 pixels, first at image x198 y268) and `coalmine/shrine02.png`
and `shrine02_alt.png` (496 each, first x96 y34). Use the hall first,
shrine as holdout. These are map-local, not world coordinates.

The executable contains `collision/` and `materials/ice_cracked`.
No dedicated stalactite path appeared in the named banks or the modding
project's metadata. `tools_modding/noita-fmod-project/READ_ME_FIRST.txt`
identifies 2.01.05. `materials.bank` contains `rock_barely_*`,
`rock_small_*`, `rock_medium_*`, `rock_large_*`, bass and add samples.
The leading **impact** candidate is `event:/collision/rock` on game_sfx.
For **fracture**, also watch `event:/materials/ice_cracked` (default
envelope with two callbacks but zero RMS on both sides, max band, mid
pass). Inheritance alone does not prove it fires. Only a stock contact
trace can confirm the exact set. There is no basis yet to blame loops.

| Rock setting | Stock / native RMS | PLAYED stock/native | Onset ms stock/native | Verdict |
| --- | --- | --- | --- | --- |
| Default | .00145356 / .00259404 | 3/3 | 44/0 | pass |
| All max | .0419738 / .0349383 | 3/3 | 42/0 | pass |
| All mid | .0265952 / .0242750 | 4/4 | 42/0 | pass |

Default is **ineligible for the ranked loudness test**. Max and mid are
-1.59 and -0.79 dB. The event has min/max distance 20/350, max instances
4, mode 3 (quietest), and overlapping intensity ranges 0-.28, .22-.52,
.47-.75, .73-1 plus size branches around .21 and .62. Three simultaneous
parameter presets do not cover crossing those boundaries, five impacts
in a burst, or immediate Release. Adjacent candidates are
`collision/brick_break` (pass/band/envelope, mid .01107 vs .06082,
too **loud**), `collision/chain_break`, `collision/metalchain` and
`collision/ice` (each pass/band/pass). Don't infer an ice or chain hit
without a matching contact. `player/land_rock` is not a substitute.

**Reproduction:** pin a world, locate the breakable formation by material
ID and record contact position, tick, body/material and velocity change.
Detach it near a stationary listener. Require evidence of conversion,
fall and contact. Repeat over fire/liquid and casts. Drop one then five
`physics_stone_01.xml` props (`rock_box2d`, a different material) as
stress controls only. Distinguish break,
fall and ground contact with separate action IDs. Discover all stock
events around each action rather than filtering for `rock`. If stock
never emits a cue there, report `uncovered` or `stock silent`; a proxy
success does not close the owner's case. The action diff catches absent
requests at contact; lifecycle catches rejection or lost child; mix taps
catch a playing but inaudible impact within its attack window.

### What Ember builds first

1. **Scene contract.** Reuse `tools/seedprint`'s `WORLD_SEED` and world
   fingerprint, `tools/perfbench/init.lua`'s scripted spawning pattern
   and `runtime/sdl2.c`'s `NOITAFORGE_KEYS`/`NOITAFORGE_CLICKS` for menu
   actions. Drive world actions by simulation tick, not seconds since
   launch. Log `scene, seed, tick, action_id, entity, x,y, contact,
   listener, world_hash`. Use identical reset saves, game/bank hashes,
   settings, listener path and input schedule. Only run on scratch game
   copies and scratch saves ending `Nolla_Games_Noita`; pgrep-gate and
   serialize. Never run the mod installer against the real game tree.
   Include quiet/busy impacts, movement loops, cast storm, pickups,
   pause/release and a biome transition. Reject unmatched world/action
   fingerprints or missing contacts before comparing sound.
2. **Two comparisons, different questions.** Compare independent live
   guest streams to detect missing requests, divergent queries or
   callbacks feeding gameplay. Use existing stock traces first. New
   stock-mode game captures require an explicitly permitted private
   development run; never ship this dependency. If stock is restricted
   to offline use, run native game capture plus identical-command stock
   replay and mark the independent stock-guest lane **unverified**.
   Extend `poc/fmod-engine/replay.c` from native-only to two offline
   adapters using `audiobench.c`'s stock clock. Replay the same ordered
   calls through both, preserving actual Update boundaries, not guessed
   bus handles. This removes world drift but cannot recover a missing
   guest request or reproduce device contention. Save numeric references
   locally so subsequent checks need no live oracle.
3. **Trace schema.** Extend `runtime/fmod.c`'s `NOITAFORGE_AUDIO_TRACE`,
   `tracef`, `ei_start`, stop/release, parameter, 3D, bus and callback
   hooks. Record monotonic sequence, tick, update, host timestamp, DSP
   frame, backend, event path, handle generation, Start ordinal, parent,
   request **and return code**, callback mask, START_FAILED, PLAYED,
   STOPPED, release/destruction, sample/subsound and timeline position.
   Include by-ID/name values, seek flag, smoothed finals, listener,
   instance gain, bus path/fader/pause, snapshots and master changes.
   Retain identity after Release until completion. A successful API
   return is not an admission callback. Preserve the guest callback
   mask; observe internally without delivering extra guest callbacks.
   Use bounded per-thread queues and off-thread serialization. Any lost
   records invalidate that segment.
4. **Explain admission.** In `runtime/fmod_native.c` annotate `ei_start`,
   `spawn_timeline_clips`, `sheet_update`, `scatter_update`,
   `voice_spawn_clip`, `voice_oldest_finite_locked`, wrap and reap.
   Record eligible/rejected node, sample, deadline, cooldown, instance
   count/limit, victim, distance, cap occupancy, loop protection,
   decode/prefill failure, first/last nonzero frame and underruns.
   Separate description limits from the 64-producer cap (oldest finite
   stolen, beds protected, can skip if all protected). On stock use
   observable callbacks, sample/channel state, virtual state and DSP
   meters where available. Label hidden decisions unknown. Test 32/64/96
   simultaneous voices and the four-instance boundary separately.
   Raising 64 to 256 changed **zero** counts on 129 isolated controls;
   it did not rule out busy-scene stealing.
5. **Automated join.** Add `poc/fmod-engine/scenediff.py`. Partition by
   scene/action and path. Map clocks at shared action markers. Match
   repeated starts one-to-one in order, minimizing tick/time difference
   with position and parameter tie-breakers within ±100 ms. Report
   ambiguous matches; never pair by raw handle, sample name or wall
   clock alone. Follow each paired instance through its callbacks even
   after the action ends. Compare sample multisets and order by loop
   iteration; use identical pre-stop windows and separate drain results.
   For mismatches outside the join window report a late-candidate link.
   For random choices compare count, onset and energy distributions
   over repeated runs, not exact draws. Measure stock-vs-stock first.
   Compare request order, Stop mode, Release, parameter and gain
   trajectories at matching ticks and resolved bus even if counts match.
   Flag a crossed condition edge, missing write, wrong route or >3 dB
   level difference over two attack blocks. Score both hot and buried
   cues. Join the union of paths, never an owner-supplied watchlist.
6. **Detect buried cues.** In `fmod_native_render` accumulate 10 ms
   stereo energy, peak and coarse band energy per instance before and
   after attenuation, dry and sends, plus bus return, compressor reduction
   and master output. Capture equivalent stock event-group pre-fader and
   post-fader DSP taps where available. For flagged actions replay
   identical commands solo, full and with only that cue muted after
   selection but before sends/dynamics. Preserve scheduling and verify
   the other choices match. Measure the first 100 ms and following
   400 ms. For each backend compute contrast
   `20 log10((RMS(full - muted)+eps)/(RMS(muted)+eps))` on sample-aligned
   stereo blocks and attack bands; compare native minus stock. This is
   marginal mix effect including ducking, **not** an isolated stem.
   Never subtract different backends or unmatched random runs. If
   paired replay is unstable, use tap-to-bed ratios and flag uncertainty.
   A normal solo attack with >6 dB lost contrast in context is a burial
   candidate. Low solo too points upstream. Keep the absolute floor and
   relative timing separate; quiet references must not disappear.
7. **Output and self-test.** Emit JSONL evidence and a severity-ranked
   TSV grouped by first divergence and shared bank owner. Include
   coverage denominators, unmatched actions, repeats and links to trace
   offsets. Classify `NO_REQUEST`, `LOOKUP`, `REJECTED`, `NO_CHILD`,
   `STOLEN`, `NO_PCM`, `LATE`, `LOW_SOLO`, `BURIED`, `EXTRA`, `STUCK`,
   `UNKNOWN`. Example format only, **not measured results**:

```text
scene/action  path             S/N starts  S/N played  solo dB  contrast delta  first divergence
drop/05       collision/rock   1/0         3/0         NA       NA              NO_REQUEST
crowd/12      collision/rock   1/1         3/3         -0.8     -9.1            BURIED
```

Inject deleted requests, rejected starts, lost children, duplicate wraps,
late attacks, isolated attenuation and mix-only attenuation into copies
of known-good fixtures. Require 7/7 correct classifications, zero flags
on identical input and no false missing cue after handle renumbering.
This is the detector's test, not proof of an actual game fix.

### One automated sweep

Add `scenediff.py sweep`. Capture once, replay often. Version paired
gameplay action ledgers, numeric taps, command streams, bank/build
hashes, listener settings and seeds. Generate quiet, burst and crowded
cases from material conversion pairs, condition edges, instance limits
and observed co-occurrences. Prioritize unvisited families. Promote new
trajectories and divergent action windows into replay fixtures. Require
the hall impact as one member of a generic conversion/contact class.

Run existing gates → inventory and seeded catalogue → compare paired
guest streams → replay stock commands through current native → score
lifecycle, PCM and contrast → publish `coverage.tsv`, `regressions.tsv`
and fail on a gate breach or missing required coverage. Track per path:
described, requested, admitted, PLAYED, audible solo, seen in game,
stressed, passed. Freeze stock distributions; native seeding does not
seed FMOD. Group by action/path/first failure; rank missing foreground
first, then repeatability, absolute contrast error and frequency. Include
actual values, threshold and replay key. No owner triage to generate it.

**Offline limit:** replay cannot expose a new guest omission on a changed
build. Refresh scripted native capture on bridge/game changes and at
milestones against matched stock actions; refresh stock for new content.
Mark stale coverage incomplete. Require the detector to flag absent,
buried or wrong-level stock-confirmed impacts without listening. Unvisited
actions, spatial perception, timbre, fatigue and device-specific glitches
remain risks. Listening is a final check, not the discovery queue.

## 3. Creative alternatives and the licence decision

| Route | AI-agent hours | Benefit and failure mode |
| --- | ---: | --- |
| Paired action diff plus identical-call replay | 8-14 first slice | Locates the broken stage without owner enumeration. Requires trustworthy action alignment. |
| Bank-generated boundary and concurrency tests | 3-6 | Enumerate each condition edge ± one representable step, nearest overlapping combinations, release and cap bursts. Finds holes between presets, not absent game calls. |
| Mine existing traces for a weighted regression corpus | 2-4 | Rank by reproducible misses × action frequency × contrast loss. Reserve rare foreground actions separately. Historical coverage is incomplete. |
| Compare recordings of matched scenes using onset and spectral fingerprints | 3-6 | Independent check for missing attacks even if both bridges log success. Unreliable attribution under random content; use as a trigger for taps. |
| Local Windows oracle on a provisioned Windows/Wine host | 6-14 | Game-owned PE32 pair, no Mac SDK signup; different timing/version and tooling. Reference only, not native delivery. |
| Replace mixer with miniaudio or another core | 6-12 for a prototype only | Could isolate proven device/worker problems. Still needs Noita event and routing semantics. No evidence it fixes missing requests. |

### Can we embed the two Mac dylibs?

**Not cleared for this public pipeline under the standard terms.**
The [FMOD EULA §§1.1-1.4, 2, 3](https://www.fmod.com/legal) permits
eligible integrated runtime distribution. It is not a blanket DLL ban.
Studio authoring software cannot be redistributed; the SDK file ban
excepts Engine runtime libraries, not the installer or general headers.
Both standard Engine grants exclude distribution as part of a **game
engine or tool set**. NoitaForge distributes a recompilation pipeline.
Do not assume Noita's own licence, a local download or MIT project status
covers this product.

* Personal, educational or qualifying non-commercial use: integrated
  application only, no monetisation, sponsorship or promotion for the
  non-commercial route, commercial enterprise restrictions and required
  credits. No project registration condition stated for that grant.
* Limited commercial: **both** project budget below US$600,000 and annual
  developer gross revenue/funding below US$200,000, integrated game only,
  no intended commercial exploitation by another business/institution,
  project registered in the developer profile and attribution. The credit
  must include “FMOD” and “Firelight Technologies Pty Ltd.”
* [Published game pricing](https://www.fmod.com/licensing/): Indie free
  if eligible or $2,000/title, Basic $6,000, Premium $18,000. Follow
  applicable logo/credit terms. These prices are **not** a tool licence.
  Other use requires separate terms; custom price unknown. See also
  [FMOD on installer distribution](https://qa.fmod.com/t/21466).

| Delivery choice | Practical conclusion | AI-agent hours |
| --- | --- | ---: |
| Embed downloaded 2.01.23 Core + Studio runtime in the public app | Technically feasible, **do not ship without clearance**. No end-user account if authorized. Runtime exception alone does not clear the pipeline. | 2-5 after permission |
| mina4mac-style private extraction at installation | Project ships no FMOD files, avoiding project redistribution. User obtains the compatible installer and makes a local copy under applicable terms. Fresh users need FMOD login/download. Fails the constraint as required setup. | 1-3 to harden existing path |
| Native default plus optional owner-supplied runtime | No signup for native users. New fallback users still need an account/download unless already equipped. No public FMOD payload. Conflicts with a strictly native-only release; keep dev-only under current policy. | 2-4 |
| Written Firelight authorization or custom agreement | Send architecture and distribution diagram to `sales@fmod.com`, ask specifically about open-source toolchain, local game build, two signed Mac runtime files, version, credits and fees. Only proceed on explicit coverage. No user signup needed if authorized. | 0.5-1 inquiry plus integration above |
| Native-only release | Cleanest FMOD redistribution boundary. No Mac SDK or signup; use owner's game banks and Windows `fmod.dll` as local Vorbis setup data only. | 2-4 cleanup |

For any authorized runtime route pin tested **2.01.23** universal
`libfmod.dylib` and `libfmodstudio.dylib`, load Core first, verify
`@rpath`, signatures, architecture, runtime version and guest callbacks.
Game API is 2.01.05. `tools/wizard.swift:installFmod` rejects non-2.01
headers; upstream explicitly excludes 2.02+. Do not swap in 2.02/2.03
or newer: unsupported ABI/version checks and changed behaviour are risks,
not a tested claim that every newer library fails to read these banks.
Changing delivery policy requires a separate owner decision.

## 4. Execution order and stop rules

Every accepted runtime change: default build zero stubs, `nativetest
gated` 39/39, `banks` 74/78 known four (rate, pitch, reverb, echo),
`banktest` zero errors and C/Python emitter parity. No swapped/new
failures. If a genuine fix removes one, document the isolated proof and
explicitly revise the expected baseline before landing. Keep legacy
catalogue and scene gates above. Hours below are scoped attempts, not
promised pass gains. Start with rows 1-3; prioritize the first proven
gameplay divergence over the remaining order.

| Order / AI-agent hours | Change and evidence | Acceptance |
| --- | --- | --- |
| 1 / 2-3 | Scene markers and paired bridge records in `runtime/fmod.c`, seedprint/perfbench fixtures. Quiet and crowded breakable hall contacts, shrine holdout. | Three aligned repeats, zero dropped records, all contacts accounted for. |
| 2 / 3-5 | `replay.c`, `scenediff.py`, native admission reasons and attack taps. Implement join, first divergence and synthetic faults above. | 7/7 injected faults, clean control, named real discrepancies or explicit uncovered cases. |
| 3 / 3-6 | Reproduce the top real discrepancy under identical calls. Fix the shared rule at its first divergence; verify held-out case. | At least one real missing/extra/buried class eliminated across three repeats with no new foreground loss. No claim from synthetic faults alone. |
| 4 / 2-4 | `audiobench.c` exact sample clock and pre-stop counts, `scatter_update` accumulate deadlines from prior deadline, preserve remainder and parameter-driven intervals. 4096 frames is 85.3 ms vs gold's 46-72 ms. | Keep legacy baseline. Gold 83 → within 10% of stock 122; <=1 count difference across 128/512/4096 at fixed seed. Check air separately; cadence alone did not fix level. |
| 5 / 3-6 | Wrap logic around `spawn_timeline_clips`: distinguish continuous sample from true re-entry; retain phase and single PLAYED identity. 228/242 differences on loop markers, 167 one-to-two overall. | One-to-two <=50, total <=125 on original paired population. No suppressed callbacks or lost PCM. |
| 6 / 1-3 | Key-4 timeline playlist fades in `fmod_native_render`, amplitude not rate. Pass 26 scratch gained 25, lost 12 (11 band, one onset; two losses outside playlist cohort). **Causes not yet established.** Recover lost keys from paired matrices or reproduce candidate, compare same-source phase, gain, attack, repeat variance. | Explain all 12 before merge; >=1,430 passes, <=39 extremes, pitch check genuinely fixed. Don't waive unexplained losses. |
| 7 / 3-6 | `resolve_lowpass_send` and bus filtering: BEFB order, SEFB send tap, state per route/channel. 163/164 max rows brighter with matched counts. | Recover >=24/32 non-playlist and >=90/132 playlist controls at max; preserve their default/mid passes. |
| 8 / 3-6 | `fmodbank.c:emit_clips`, `gen_native_table.py`, native modulation: carry group/candidate pitch, combine units and draw lifetime separately. | Rate fits 0/12 → >=10/12, stored-pitch extremes 14/729 → <=10, retain fade fix. |
| 9 / 3-6 | After cadence and pitch, resolve scatter candidate gain, position, send owner and concurrency. Gold remained >3x hot at 128 frames. | SCATDEF extremes 2/13 → 0; no new attack losses. |
| 10 / 4-8 | `snap_send_gain`, `mix_sfx`, `fmod_native_render`: per-layer ambient returns, snapshot identity, attack/release and tails. Isolate loading04 carryover in tests. | Ambient band 6/10 → <=3, retain zero extremes, both isolated tail checks pass. |
| 11 / 3-6 conditional | If admission differs, separate description gates from physical voice availability; virtual advance/resume only where demonstrated. If PCM exists, fix distance or bus masking instead. | Zero missing foreground starts at 32/64/96 vs matched stock and p95 contrast <=3 dB. |
| 12 / 4-8 conditional each | Only for proven lost ownership: scoped child clocks/bindings in bank lowering and sheet execution. Only for stable music timing misses: TRNB selection, lead-in, markers and seeks. | Nested flags 27/33 → <=18 on two families; halve repeatable early music starts and keep markers within 512 frames. |
| 13 / 2-4 release | `tools/package_app.sh`, `wizard.swift`, `launcher.swift`, setup GUI, CLI and bridge: strip fallback/copies from product, migrate saved settings, separate launcher/runtime paths. Trim all `otool` whitespace before SDL2 rewrite and verify `@loader_path` before signing. | Empty and marker-filled SDK directories both ship zero FMOD files. No case-only binary collision or Homebrew link. Fresh profile on Mac without Homebrew: nonzero AUHAL frames and zero FMOD mappings. |

**Kill criteria.** Stop native fidelity work after 14 hours if the
detector cannot distinguish seeded faults from controls, cannot obtain
matched real actions, or produces no actionable real discrepancy. That
is a failure of the current validation strategy, not proof native is
impossible. If detection works but two shared correction attempts fail
on held-out scenes, or a repeatable missing foreground cue survives
green gates and the ear check, stop tuning. Prefer an explicitly
authorized runtime if available. Otherwise present the real tradeoff:
user-supplied fallback requires relaxing the signup constraint, or defer
release. Never silently bundle the SDK.

**First sprint: make the rock hit a red test, then a green one.**
Spend 8-14 hours on rows 1-3 only. Deliver the paired contact trace,
automatically ranked discrepancy TSV, one reproducible failing fixture
and the same report after a shared correction on a second scene.
If the rock is not reproduced, leave that acceptance case open even if
another real defect is fixed. A higher solo score cannot close it.
