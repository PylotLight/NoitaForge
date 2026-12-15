# Pass 25: Can native audio get good enough?

**Yes, probably for Noita. Keep the mixer, decoder, bridge and AUHAL.
Change how we test them now. Move complex events incrementally from
flattened clips to a bank-derived graph.** Do not start by replacing
the sound engine or implementing all of FMOD Studio.

Confidence is high that common rules still buy real improvements, medium
that a bounded subset will satisfy the owner, low that exact replication
is economical. The owner's “pretty good, not perfect” on passes 22/23
is useful evidence that the foundation works. It is not acceptance of
pass 24. We have no matched busy-scene result identifying which cues are
missing today. Spend **3 to 5 engineer-days** finding that out before
committing to a migration. Budget **2 to 4 engineer-weeks** for a first
audible milestone and **6 to 12 total** for a credible acceptance attempt
with one engineer familiar with this code. These are planning estimates,
not a schedule or a promise of parity.

Assessment of `poc/integration` at `eaf62c2`, 2026-12-12. Evidence:
[pass history and reproduction instructions](AUDIO-POC.md), source audit,
saved renders and upstream documentation. No new listening, live run,
clean install or third-party integration trial.

## What the numbers actually say

Pass 24 took **389 to 44** factor-three errors and **1,260 to 1,420**
passes. Faders alone removed 167 net hot rows; finite wet sends took hot
168 to 75 and near-silent 5 to 0; lifetime fixes took quiet 25 to 3.
Those were shared semantics, not 345 gain presets. Conversely the last
four steps together moved 45 extremes to 44. More RMS chasing now has
poor expected return. A quieter mix can hide the very cue we need.

I joined pass 24 `group.bank.tsv`, `group.matrix`, `group.tsv` and
`astra-audio2/f.tsv` by event path and variant, checking identical render
and matrix keys. Use the pass 24 directory and `rank.py` recipe with a
fresh tag for future runs. There are 956 defaults and 875 each all-max
and all-mid, **not** 2,706 distinct effects or a usage-weighted sample.
The bench sets all game parameters together before Start, plays a bounded
window then stops and drains. It does not exercise a cast storm, moving
listener, release while playing, or a menu-to-world transition by doing so.

* Of 2,181 stock PLAYED rows above .002 RMS, none is silent or below 1%
  natively. Signed median +0.39 dB; absolute median / p90 / p95 **1.41 /
  4.40 / 6.23 dB** (nearest rank, `abs(20 log10(native/stock))`).
  116 are outside [0.5, 2], 43 above 3 and one below 1/3. SFX bus p95
  5.33 dB, music bus 14.48. The 14 still extreme against paced stock
  are **14 of the 44 rechecked**, not a paced census. Potion drink
  default +20.86 dB, gold sand mid +11.29 and heavy fast bullet create
  max -10.16 deserve probes. Ancient tracks 01 mid +34.03 became +0.03.
  Fast stock streaming can repeat buffers; random draws also differ.
* Zero missing-event or silent-native **verdicts** means at least one
  callback when stock had one. Among 2,568 rows with callbacks on both
  sides, **242 differ in count**, including **117 passes**. Native has
  fewer on 19 and more on 223. This does not establish wrong sample
  identity or 242 bugs. A missing child under a playing parent passes
  presence. Gold has 83 vs 122 stock callbacks yet is louder.
* 104 both-silent and 34 stock-no-callback/native-callback rows are
  separate from the 1,420 passes. The reverse **energy** test (stock
  below .00001, native above .002) finds 47: 30 silent-fmod, 11 tail,
  six envelope. 39 are defaults. Check unintended beds and early music
  as well as omissions: they consume headroom and mask foreground.

### Masking and exposure, not attribution

[`audiobench.c`](../poc/fmod-engine/audiobench.c) checks missing/NaN,
callback presence, tail, envelope, onset, then band, first match only.
Reapply the four audio predicates independently to the **same 2,568**
both-played rows using raw ROW RMS, tail and band plus matrix onset and
aligned correlation (rounded to three decimals, so envelope is approximate).

| Predicate | First verdict | Independent |
| --- | ---: | ---: |
| Native tail > .01 and > 3x stock | 57 | 57 |
| Ratio outside [.33,3], or corr < .5 and outside [.5,2] | 139 | 185 |
| Both onsets known, absolute difference > 250 ms | 217 | 258 |
| Band ratio with 1e-9 offsets outside [.5,2] | 735 | 930 |

213 rows trip multiple tests. Tail only checks excess, not truncated
decays. Onset uses first sample above -50 dBFS, not trigger time; missing
onsets can escape. Band is left-channel first-difference energy divided
by energy, not a calibrated EQ measurement. Different notes, pitch,
channel balance or missing layers can all change it. Of 217 onset
verdicts, 139 used to be tail and only two used to pass. Do not call
55 to 217 a timing regression without comparing the underlying deltas.

Below, tag an event if **any** emitted record qualifies, then count its
variants. `Flag` excludes pass and both-silent (1,182 overall). B/O/E/T
are exclusive band/onset/envelope/tail; remaining flags are silent-fmod.
`Extreme` uses the stricter pass 24 level population. Cohorts overlap;
metadata need not fire. These are search populations, not recoverable
pass counts. Even the tags can miss structure already lost in emission.

| Bank-table tag | Rows | Flag | B / O / E / T | Extreme / eligible |
| --- | ---: | ---: | --- | ---: |
| BUS game_sfx | 2356 | 916 | 726 / 48 / 109 / 25 | 19 / 1911 |
| BUS music | 240 | 221 | 0 / 155 / 14 / 27 | 22 / 191 |
| SEG tempo | 282 | 252 | 1 / 166 / 28 / 31 | 23 / 215 |
| CLIP group positive (playlist) | 1796 | 677 | 603 / 2 / 47 / 17 | 14 / 1479 |
| CLIP nonzero stored semitones | 840 | 370 | 316 / 7 / 35 / 12 | 14 / 729 |
| CLIP nonzero layer, including scatter | 276 | 89 | 54 / 10 / 16 / 7 | 5 / 166 |
| NESTEDCLIP (top-level record) | 33 | 27 | 9 / 8 / 4 / 6 | 7 / 24 |
| SCATDEF | 15 | 10 | 4 / 1 / 1 / 4 | 2 / 13 |
| SHEETSNP | 16 | 6 | 2 / 4 / 0 / 0 | 0 / 12 |
| EVENT positive max distance | 2358 | 913 | 722 / 49 / 109 / 25 | 19 / 1913 |
| EVENT cooldown or finite non-unlimited instance limit | 2230 | 978 | 639 / 175 / 86 / 44 | 32 / 1829 |

Two better experiments than working down a list of 1,182:

1. **Separate filtering from random selection.** 382 of 391 max band
   verdicts have higher native difference energy fraction. 388 mention
   `lowpass`, but that parameter is common. Restrict to the 514 paths
   whose only type-0 PARAM name is `lowpass`: 123 default, 115 mid,
   **294 max** band verdicts. **164** pass both default and mid but fail
   band at max, including **32 without a playlist group**. Start with
   those 32. Match source, offset and rate; sweep only lowpass, tap dry
   and wet separately, compare impulse/transfer curves and summed output.
   Then validate on the other 132 and unrelated buses. This is a strong
   shared lead, not proof of a particular filter slope.
2. **Separate clock, content and reference.** 154 of 155 music-bus onset
   verdicts are earlier natively; 31 of 47 reverse energy rows are on
   that bus. Recheck paced, preloaded stock with repeated runs, compare
   first decoded frame, selected start track, scheduled sample, marker
   clock and first audible frame separately. Split late stock decoding
   from wrong lead-in, threshold crossing and transition policy. The 44
   paced level rechecks do not validate the timing population.

## Where the architecture helps and hurts

The guest calls the C bridge in [`fmod.c`](../runtime/fmod.c). Native
[`table_load_banks`](../runtime/fmod_native.c) loads the C bank database,
emits TSV through a temporary file, frees the database, reparses records
and resolves modulation. A supplied table is a cache alternative.
[`emit_clips`](../runtime/fmodbank.c) recursively collects playlist
candidates, folds seeded conditions, offsets, gains and routes, and
retains selected nesting metadata. This is already data-driven. The
problem is **what survives**, not text versus binary or C versus C++.
29,535 matching C/Python records prove agreement about that projection,
not equivalence to Studio.

`spawn_timeline_clips` chooses groups at start; `sheet_update` evaluates
smoothed finals and retriggers layers. Clips carry two condition slots;
unknown sheet parameters can pass. Nested recursion has cycle/depth
guards. These are limits to instrument, not evidence that every bank hits
them. A child with its own time origin, parameter binding, random state,
release envelope or send owner cannot always be reconstructed from a
parent clip. Pass 22 lost enclosing routes and used the wrong scatter
owner; pass 24 recovered parent gain and snapshot send identity. Adding
one more scalar is cheap until it needs its own lifetime.

There are **two different admission decisions**. Per-description cooldown,
max instances and stealing happen at Start. Separately, `voice_spawn_clip`
allocates decoded voices, normally capped at 64 producer threads, stealing
the oldest finite voice, protecting loops/fill beds and skipping if none
can be stolen. That is not a virtual voice advancing silently by priority.
One accepted event may lose its attack or child. Conversely an unwanted
loop can survive, raise the detector and duck everything else. The broad
distance and limit cohorts above tell us almost nothing about actual
losses under load. There is no defensible lost-trigger percentage yet.

`fmod_native_render` mixes 48 kHz stereo for both offline and AUHAL.
It uses linear min/max distance, per-clip and instance gains, selected
sends, bus-specific buffers, linked SFX power smoothing and a separate
master chain. `resolve_lowpass_send` selects a route/controller and a
one-pole coefficient. Static bus EQ/spatial processing is incomplete;
snapshot reverb approximates delays and damping. A correct solo RMS can
hide a wrong dry/wet split, compressor attack or pan. One/two fire-gas
probes (.118/.126 vs .123/.130 stock) support linked compression, not
equivalence with ten unrelated transients and a moving listener. The
render path takes list and voice locks; producer starvation, contention
and device changes need real-time counters. Offline success cannot clear
them. A device swap cannot fix the errors already in offline PCM.

For a reported missing cue, find the **first divergence**: guest request
and lookup, Start result/START_FAILED, final parameters and eligible node,
chosen sample and scheduled frame, allocation/steal/decode, PLAYED and
actual nonzero frames, dry/post-distance, wet/bus/master, device pull.
Compare matched inputs. No request means examine guest state, queries
and callbacks feeding it; no admitted start may be correct stock gating.
Audible solo but buried in context means inspect masking and side effects,
not a missing file. Pass 23 had the same 16 starts before listener update
but a muted return made the difference. Earlier release bugs lost UI
despite successful starts. Neither warrants forcing every Start to play.

### Likely returns by work class

Estimates below are engineering judgement for tested shared slices after
instrumentation, not additive forecasts. Pass ranges are plausible **net
new exclusive passes** if the hypothesis holds, discounted for overlap,
randomness and masking; zero or regressions are possible throughout.
There is no measured conversion from rows to perceived quality.

| Shared work | Engineer-days | Possible pass gain | Expected ear value and confidence |
| --- | ---: | ---: | --- |
| Lowpass send, filter topology, bus EQ and channel law | 4-10 | 50-200 | High if common dull/bright imbalance; medium confidence from paired sweep candidates |
| Music start regions, nested clock, transition and tail rules | 5-12 | 0-120 | High at loading/biome changes, little combat benefit; low until paced repeats |
| Playlist candidate/group rate, fades, offsets, selection history | 4-10 | 10-80 | Medium for repeated attacks and pitch; low for exact random matches |
| Child binding, sheet entry/exit, scatter, snapshots and release | 7-15 | 5-50 | Potentially high for missing layers and stuck beds; medium, small direct cohorts |
| Admission, priority, virtual time, stream readiness and callback order | 5-15 | 0-20 | Potentially highest under churn; low evidence on current build |
| Distance/pan, return order, dynamics, pause and snapshot DSP | 5-12 | 0-50 | High if foreground disappears in sums; medium for routing, low for exact DSP |
| Device/decode scheduling if counters warrant it | 3-10 | About 0 | High only for proven dropouts; low evidence today |

Stop at an accepted milestone. The high ends together exceed the initial
budget. A genuinely unique undocumented instrument, custom DSP or damaged
asset could take half a day to several days **each** to investigate.
No count of such cases is established. Use an event as a failing fixture,
require a named bank property and a held-out sibling for shared changes,
and defer isolated cosmetic differences. Never build a path-to-gain list.

## Alternatives and what they actually replace

All viable options below use the owner's installed banks locally, require
**no FMOD account** and keep the guest ABI and frozen comparison data.
None of the reviewed open-source APIs documents an interchangeable
Studio 2.01 FEV event executor. Reading FSB samples is a much smaller
problem. Estimates are total focused engineer-weeks to a comparable
acceptance attempt, including adapter and validation, not time to first
sound. No option guarantees exact random, timing or DSP behaviour.

| Path | Keep / replace | Cost, portability and decision |
| --- | --- | --- |
| Continue systematic completion in place | Keep TSV, scheduler, decoder, mixer and AUHAL. Add measured rules and bus stages. | 3-6 weeks to a useful plateau. Lowest risk, all gates intact. Best if remaining misses are filter/clock constants. Repeated exceptions for child state and ownership are the stop signal. |
| **Hybrid: compile a Noita subset into executable nodes** | Keep parser, simple clip fast path, bridge, decode, voice/mix/output and offline render. Replace lossy lowering and complex scheduling in slices. | **6-12 weeks**, medium risk. Same PCM and catalogue gate; add node/trace expectations. Avoid two permanent schedulers. Best fit for recurring semantic loss. |
| General Studio bank interpreter | Keep chunk readers, ABI, decoder, reference tests and possibly output. Replace projection, event VM, timeline, modulation and bus semantics for arbitrary graphs. | 3-6+ months for serious coverage, open-ended across versions/plugins. Reuse PCM comparator, rebuild structural tests. No authoritative spec or completion bound. Only justified by a broader compatibility product. |
| Open-source core plus our semantics | Keep bridge, bank knowledge and event work. Replace some or all voice allocation, resampling, mixing, DSP and optionally device. | 8-16+ weeks including semantic work. Need memory renderer, time/callback shim, bus taps and macOS packaging. Loses calibrated behaviour. Consider only after proving a core bottleneck. |
| Translate to another event middleware | Retain importer and guest compatibility, translate to its assets/events, supply missing Studio rules. | 12-24+ weeks. Two semantic models, tooling and format drift. Catalogue portable only through an offline adapter. Worse than compiling directly to our own nodes. |
| Local offline baking of static clips | Keep runtime for dynamic events, use native decode/cache only. | 1-3 weeks for a narrow cache experiment, no standalone path to parity. Loses parameter motion, random variation and shared dynamics if flattened. Stock-rendered asset packs or a user-side SDK conversion step are out. |

### Open-source reality check

Upstream sources checked for this assessment; feature and licence review,
not build benchmarks. Review pinned versions, optional codecs, data and
notices separately before shipping with this MIT project.

| Candidate and primary sources | What it buys and what it costs here |
| --- | --- |
| [miniaudio](https://github.com/mackron/miniaudio/blob/master/README.md), [API](https://github.com/mackron/miniaudio/blob/master/miniaudio.h) | MIT-0 or public domain. C resource manager, resampling, groups, spatialization, filters and node graph. Best small core experiment: feed decoded PCM, pull `ma_engine_read_pcm_frames` without a device into bench/AUHAL, or use Core Audio backend. Still supply exact routing, compression, snapshots, time and callbacks. |
| [SDL3_mixer](https://github.com/libsdl-org/SDL_mixer/blob/main/README.md), [API](https://github.com/libsdl-org/SDL_mixer/blob/main/include/SDL3_mixer/SDL_mixer.h) | zlib. Tracks, mixing, positional audio and processing hooks; `MIX_CreateMixer`/`MIX_Generate` support memory output. Device mode could replace AUHAL. Existing SDL2-compatible linkage is not the SDL3_mixer API or a bundled mixer. Extra dependency, custom graph and DSP remain. |
| [OpenAL Soft](https://github.com/kcat/openal-soft), [licence](https://github.com/kcat/openal-soft/blob/master/COPYING), [backends](https://github.com/kcat/openal-soft/tree/master/alc/backends) | LGPL library, separate HRTF data terms. Source/listener spatialization, attenuation, streaming, EFX sends/reverb, CoreAudio and loopback. Use loopback for deterministic pulls, not Apple's system OpenAL as an assumed equivalent. Source limits, effect order and spatial law differ. Packaging must address LGPL replacement/relink and notices. |
| [PortAudio](https://github.com/PortAudio/portaudio), [licence](https://github.com/PortAudio/portaudio/blob/master/LICENSE.txt) | Permissive MIT-style with notice. Core Audio stream/callback I/O, no event system, voice mixer or Studio DSP. Keep offline renderer, replace only AUHAL. Near-zero expected catalogue gain. |
| [Amplitude](https://github.com/AmplitudeAudio/sdk), [licence](https://github.com/AmplitudeAudio/sdk/blob/main/LICENSE) | Apache-2.0. Real game middleware with its own banks, events, attenuation, priority, effects, buses and ducking. Closest conceptual alternative, not a compatible bank reader. Verify macOS driver, offline clock and embeddable output before considering migration; would need translation and callback equivalence. |
| [vgmstream FSB5](https://github.com/vgmstream/vgmstream/blob/master/src/meta/fsb5.c), [terms](https://github.com/vgmstream/vgmstream/blob/master/COPYING) | Permissive ISC-style core, separate dependencies. Useful decoder cross-check including custom Vorbis, no Studio scheduler or output replacement. Verify setup-table coverage and provenance before assuming it removes the game DLL dependency. |

For any core trial, keep one device owner, one 48 kHz sample clock and
the same stereo float block interface. Run identical scripted starts,
tails, callbacks and offline renders through both. An engine that only
plays to hardware or hides timing and routing is a poor fit even if it
sounds attractive in a demo. Existing `audiobench` metrics/compare and
stock rows travel; `nativetest` internals, producer counters and emitter
parity do not automatically validate a new implementation.

## Account, build and distribution audit

**No Mac FMOD SDK or signup is needed for normal native build or play.
The current tree is native-default, not yet a native-only release.**

* `engine/build.swift` builds the bridge, stub, native, bank, FSB5 and
  stb Vorbis sources with local declarations. Default translated modules
  are `noita` and `msvcp120`; `engine/pe.swift` listing both FMOD DLLs
  does not mean they are translated by default. This checkout has no
  `build/fmod_api`; `otool -L build/noitaforge` shows no FMOD dependency.
  That alone cannot exclude dynamic loads.
* `runtime/fmod.c:select_backend` returns native when unset or `native`.
  Only explicit `NOITAFORGE_AUDIO=fmod` reaches the confusingly named
  `load_native`, which opens both Mac dylibs from `NOITAFORGE_FMOD` or
  executable-relative `fmod_api/lib`, exiting 2 on failure. A search
  path alone does not switch backend. The launcher and `tools/noitaforge.sh`
  enable `NOITAFORGE_NATIVE_AUDIO_OUT` for normal native play; direct
  binary invocation without it can be silent. AUHAL uses Apple frameworks.
* Native still needs the game's banks and **game-owned Windows `fmod.dll`
  as data** for FSB5 Vorbis setup packets. `runtime/main.c` exports the
  resolved game directory. `fm_dll_resolved` checks an explicit
  `NOITAFORGE_NATIVE_FMOD_DLL`, game directory, then inferred bank parent.
  `runtime/fsb5.c` reads PE data and checks CRCs; missing setup fails
  Vorbis decode. This is not executing FMOD, not a Mac SDK, and not a
  bank-only install. No corresponding `fmodstudio.dll` dependency found
  for native decoding. Preserve the original install; diagnose missing
  data before play. Do not ship DLLs, banks, harvested packets or renders.
* `tools/check.sh` skips the real-header test without the SDK. Native
  bench, banktest and nativetest need no SDK. Recreating stock rows with
  `audiobench.c` or `oracle.c` does need the existing local Mac headers
  and libraries (sibling `NoitaForge/build/fmod_api`), offline only.
  Without them, replay frozen measurements and label new stock comparisons
  unavailable. Keep versioned metric manifests and input hashes locally;
  the temporary directory is not durable CI storage.
* `tools/wizard.swift:stepSound` skips installation for yes/noninteractive
  defaults but still offers a sign-in/download in interactive mode and
  accepts `--fmod`. It also copies existing pipeline libraries into a
  local build. `tools/setup_gui/SetupApp.swift` defaults native but offers
  a persisted FMOD choice and installer. `tools/launcher.swift` supplies
  search paths. `tools/make_dmg.sh` still describes a required download.
  `tools/package_app.sh:118` excludes the dylib copy for `--setup-app`
  **but copies both for SETUP=0 if present**.

Release task, estimated 1-3 days: compile the real bridge out of shipping
builds, remove installer/selector/copy paths and stale instructions,
migrate old settings to native. Fail packaging if either flavour contains
proprietary audio libraries or derived data, including on an SDK-equipped
developer machine. Test fresh and upgraded installs with no SDK, no
network for audio, no table override, real owner data, device output and
missing-data diagnostics. Check bundle contents, linked and loaded images.
Keep the existing oracle separate from all shipped targets.

## First three steps and decision gates

1. **Build a matched scorecard (days 1-2).** Freeze the pass 24 inputs,
   settings, clocks, seeds, bank hashes and full per-key transitions.
   Preserve the exclusive comparator and add independent flags, signed
   dB percentiles, early/late and missing onsets, both tail directions,
   callback counts and source identity. Pace stock offline for suspect
   music and reverse rows; repeat stock against itself and native against
   itself before assigning blame. Start with five repeats per suspect,
   expand stochastic families to 20+ draws. Compare distributions and
   same-sample subsets, not assumed identical RNG sequences. Keep the
   frozen headline even when the reference proves noisy.
2. **Find the first missing or buried cue (days 2-5).** Start from pass
   13/17/23 traces and [`replay.c`](../poc/fmod-engine/replay.c). It drives
   native in 512-frame blocks, guesses older bus bindings and cannot
   reproduce guest feedback or real-time contention. Record explicit
   handles, ordered calls, arguments including seek flags, responses and
   clock anchors; replay one command stream into native and the existing
   offline oracle. Compare guest traces separately for divergent requests.
   Cover menu/load, motion and material ramps, pause/resume, casts over
   fire/liquid, impacts/pickups and music transitions. Sweep concurrency
   below/at/above 64, listener distance and rapid Start/Release. Log the
   divergence chain above, queue depth, underruns, steals and block times.
   Use bounded counters offloaded from the audio thread. If a historical
   trace is incomplete, label it and add a deterministic synthetic fixture.
3. **Ship one shared slice behind a comparison switch (weeks 2-4).**
   Prioritize a reproduced lost foreground cue over catalogue points.
   Otherwise run the 32-path lowpass experiment and paced music control.
   Fix a demonstrated shared transfer function in place. Where ownership
   is lost, compile a typed subgraph before TSV emission: immutable IDs,
   parent/child edges, conditions and parameter bindings, ordered sends,
   playlist candidates and track regions. Keep per-instance clocks,
   selection history, envelope and release state separate. Emit scheduled
   voice and bus commands to the same renderer. Shadow decisions first,
   never mix both paths together. Compare a nested, a sheet and a simple
   control family, then migrate by node type, not event name. Retire the
   old path for each proven class. Preserve diagnostic table export.

### Proposed acceptance contract

These are prospective targets, not measured results. Lock the scene set,
held-out families and stock variability bounds before tuning. Report
unstable cases separately with counts and reasons; do not delete rows.

* **Every change:** default build, zero stubs, gated 39/39, banktest zero
  errors, normalized emitter parity while both emitters exist. Keep the
  original banks 74/78 identities visible; no new failures. Isolate rate,
  pitch, reverb and echo in fresh systems alongside the old sequence
  because released loading04 contaminates it. Accept a real improvement
  only with an explained gate update, never a swapped failure or muted
  variant. Require no NaNs, missing events, new stock-audible silences or
  unexplained reverse cases. Diff passes lost as well as gained.
* **Catalogue milestone:** retain at least 1,420 frozen passes, no more
  than 44 raw extremes or 47 reverse rows, and aim for p95 absolute error
  <= 6 dB on the fixed 2,181. Recheck all old and new extremes. Target
  <= 10 repeatable factor-three misses and zero unexplained foreground
  reversals on paced controls. Halve reproducible independent failures
  in the targeted class on held-out paths with no new systematic timing
  or tone bias. A high aggregate pass rate alone is not a ship gate.
* **Scene milestone:** on three repeat runs per fixture, zero unexplained
  missing or extra deterministic foreground cues, correct start/fail,
  pause, stop and release order, no lost beds or stuck voices. Target
  p95 onset error <= 50 ms for matched short cues, beat/marker error
  <= one 512-frame block after clock alignment, and p95 absolute error
  <= 3 dB in foreground-to-bed contrast over matched active 100 ms
  windows. Use pre/post bus taps and paired cue-on/off renders where
  available; subtraction through a compressor measures interaction,
  not an isolated stem. For random layers compare counts and energy
  against stock repeat ranges. If stock itself misses a tolerance,
  document the noise floor and revisit the target before claiming parity.
* **Device and ear milestone:** on target Mac hardware require a 20-minute
  busy native run with no underruns, nonfinite samples, sustained clipping,
  unbounded growth or device loss, p99 render time below 75% of the actual
  block deadline. Verify device switch and pause recovery. Only then ask
  for a short level-matched, blind A/B of representative scenes at the
  first meaningful milestone and again at release, plus normal-volume
  play. Match overall playback level once, never normalize each cue.
  Ask whether actions are audible, beds mask them, anything jumps out,
  or music/pause feels broken. A repeatable distracting miss blocks
  acceptance even if the catalogue improves. No per-sound owner tuning.

### When to stop or pivot

* At day five, if no common missing-cue mechanism reproduces, improve
  trace coverage before rewriting anything. If the problem is entirely
  downstream of correct PCM, isolate AUHAL/device handling. If the graph
  is unnecessary for the measured fixes, stay with the simple path.
* At week four require either a reproducible scene defect closed on a
  held-out scene or at least a 25% reduction in a predeclared stable
  failure cohort with no guardrail regression. Otherwise stop adding
  rules and inspect the first divergent layer. Two families requiring
  the same lost child state justify the graph; persistent deadline or
  voice losses with correct commands justify a time-boxed miniaudio
  versus native worker-pool trial, not a new bank parser.
* At 6-12 weeks, ship if the contract and owner agree, even with noisy
  residual band rows. If two successive slices improve neither scene
  contrast nor cue coverage and key semantics remain unknowable, stop
  and re-scope fidelity explicitly before funding a general interpreter.
  Do not raise the cap blindly, retune the master to a solo median,
  chase exact random draws, bake proprietary output, or make signup
  the escape hatch.
