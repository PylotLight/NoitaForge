# Pass 28 addendum: one guest, two audio backends

**Yes. Build a developer-only shadow behind Ember's capture, not a
replacement for it.** One process removes variation in *submitted calls*.
It does not synchronize the mixers or tell us what a second guest would
have requested. Keep sequential runs for that question. Start with
stock driving the guest and native rendering silently, because a native
query or callback bug could otherwise suppress the very request we want
to study. No FMOD dependency in the product.

## Probe at `1a9d96e`

One C process, two real systems, same input, no game or catalogue run.
Core then Studio loaded with `dlopen`, all **51** `FMOD_API` symbols
resolved. Both accepted create version `0x20105`, 25 banks, lookup,
sample load, instance creation, callback registration, parameter write,
Start and Update. Stock reported 2.01.23, native 2.01.05 as expected.
Stock used real-time NOSOUND, synchronous Studio updates, 48 kHz stereo;
native rendered into memory. The comparator ran during playback.

| Observation | Stock / native |
| --- | --- |
| `event:/collision/rock`, intensity .8, poll 5 | Requested and final .8/.8, positions 53/73 ms, PLAYED 3/3, three real stock channels vs three native voices. |
| `event:/animals/assassin/movement_loop`, speed 5 | Final 5/5, initially 1/1 PLAYED. At rendered frame 153,600 the mismatch had lasted ten polls: **1/2**, positions 2,883/119 ms. Still 1/2 after both timelines wrapped (poll 400, 1,226/1,691 ms). |
| Same loop, `NOSOUND_NRT` control, two fresh processes | Both flagged at **frame 152,064**, PLAYED 1/2, SOUND_STOPPED 0/1. At 204,800 frames both runs showed 765/1,202 ms and still 1/2. |

This is a real callback difference, not an injected fault. It does **not**
prove audible duplication. Even the stepped control had positions
961/1,082 ms at poll 100. Check timeline rate, pitch and update phase
before blaming the wrap. Native's wrap block kills timeline voices and
calls `spawn_timeline_clips` again. The control supports investigating
continuation versus retrigger. Rock was a positive admission control,
not a reproduction of the missing ceiling hit.

**Rebuild locally.** Scratch only:
`/private/var/folders/3n/1hf4v54s5f15b1h4k6w642qm0000gn/T/opencode/dual28.1m2qix`.
From integration root, set `D` to that directory:

```console
API="$(cd ../NoitaForge/build/fmod_api && pwd)"
G="$HOME/Library/Application Support/noitaforge/game"
clang -O1 -Iruntime -I"$API/inc" "$D/mirror.c" runtime/fmod_native.c runtime/fmodbank.c runtime/fsb5.c runtime/stb_vorbis.c -lm -framework CoreFoundation -framework CoreAudio -o "$D/mirror"
"$D/mirror" "$API/lib" "$G/data/audio/Desktop" "$G/fmod.dll" event:/collision/rock intensity .8
"$D/mirror" "$API/lib" "$G/data/audio/Desktop" "$G/fmod.dll" event:/animals/assassin/movement_loop speed 5
```

For the control substitute `nrt.c` and output `nrt`, run with
`NOITAFORGE_NATIVE_DSPCLOCK_RENDER=1`. Temporary files are not durable.
To recreate: define `FMOD_REAL_HEADERS` only in the driver, populate a
stock `FmodApi` using `FMOD_API(X)` and `dlsym`, pair with
`FMOD_NATIVE_SKELETON`. Set native bank/DLL paths, seed 12345, no
`NOITAFORGE_NATIVE_AUDIO_OUT`. Load strings first; flush stock commands
and sample loading before the trial. Register separate atomic counters
for mask `0x6000`, use `SetParameterByName(...,1)` for immediate seek.
Start and update each. Poll stock master DSP clock every 10 ms, render
native in 512-frame blocks to its elapsed whole-block count, update both,
read position and requested/final values, flag ten consecutive unequal
PLAYED counts. NRT uses 1.5 ms pacing and one stock Update per step.
Stop, release, update, release systems. The probe tested the backend
interface, not a patched guest bridge, a stock PCM tap or async game load.

## Intercept once, return once

* `runtime/rt.c:find_host_fn` resolves DLL plus decorated import to
  `runtime/host.h:HOST` registrations. `runtime/fmod.c` has **7 Core
  and 43 Studio handlers**. `select_backend` sets global `F` on Studio
  create. Misleading names: `load_native()` fills `NATIVE` with Mac
  FMOD; `FMOD_NATIVE_SKELETON` is our engine. `runtime/fmod.h:FMOD_API`
  is the actual 51-slot boundary, including helper calls, not every SDK
  function. Core covers version, 3D, buffers, output, software channels,
  master group and gain; Studio covers system/bank/listener, descriptions,
  instances, parameters, timeline, callbacks and buses.
* Prefer typed forwarding wrappers at this boundary, not a second
  invocation of `HOST` (it writes guest registers and memory). Generate
  coverage checks from the macro; classify each slot as mirror, compare,
  translate or primary-only. `Thread_SetAttributes` is stock process
  setup only. Override shadow output before initialization, never pass
  through a device or WAV writer pointer. Native `sys_setoutput` is a
  no-op: suppress AUHAL explicitly, including the wrapper default.
* Keep primary pointers as keys with kind, generation, Start ordinal and
  monotonic call ID. Pair system/core/master/bank/bus/description/instance
  outputs; join event lists by path, not index. Duplicate strings,
  attributes and IDs at ingress; use separate out buffers. Compare
  return codes, scalar results and normalized state, never pointer values.
  Return only primary results. Missing shadow handle = first failure,
  suppress dependent calls, never substitute primary pointers. Clear
  maps and `BUSCACHE` at teardown. Cached `getBus` hits bypass `F`; log
  the hit at the handler too.
* `wrap`, `Entry`, `SYS_CB`, `event_callback` and `system_callback`
  belong exclusively to the primary. Only it can `call_guest`. Give
  shadow its own callback recorder and user-data token. Retain tombstones
  after Release through DESTROYED and queue drain. Replace `F == ...`
  identity checks in `pair_backend_name`, trace and callback marshalling
  with explicit primary identity. Stock sound callback payload is **not**
  native `FMOD_STUDIO_SOUND_INFO`. Never cast it as such. Avoid recursive
  mirroring of bridge bookkeeping and callback queries; guest re-entry
  gets a new sequence with parent ID.
* One native system only: global tables, `INSTANCES`, `VOICES`,
  `VOICE_LOCK`, `DSP_SEC`, PRNG, routing and output state. Don't toggle
  global `F` or run two native worlds. Separate bank loads, decode caches
  and producer threads consume memory and can change scheduling. Track
  readiness separately; preload only in controlled replay. Measure RSS,
  CPU, queue delay and device deadlines against primary alone.

## Live comparison and freeze

Keep the primary synchronous. Copy commands into a bounded ordered queue
for a single shadow owner; reserve sequence at ingress, record result at
return. No cross-engine calls while holding bridge/voice locks. Never
block the mixer or callback on the shadow, file I/O or a debugger.
Render silent native explicitly against primary DSP frame deltas. For
native-primary, use silent stock NOSOUND with separate clock anchors or
NRT on the worker for controlled replay. Studio Update count is not a DSP
clock. Log both sample rates, frame counters, update IDs and wall time;
bound catch-up and invalidate dropped or backlogged windows. Native's
bench clock currently takes the larger of wall and rendered dt.

Extend `NOITAFORGE_AUDIO_PAIR` records with side, call/pair/generation,
arguments, result, DSP frame and state. Feed existing `scenediff.py`
with two projected streams plus an exact-ID join. Compare synchronous
results immediately; compare callbacks and final values at matched
clock watermarks after both sides advance. Calibrate stock jitter, start
with two blocks' grace for callbacks and persist level errors across two
windows. Separate known version/output differences, readiness, random
draws and clock drift from semantic errors. Freeze the first unexpected
divergence per instance by pinning **2 s before and 0.5 s after** in
bounded rings. Export off-thread: first unequal call, last equal state,
both timelines, affected routes, meter history and replay slice. Freeze
evidence, not the audio threads.

### What is visible

Resolve extra getters separately from the shipping ABI. At poll 5 the
probe obtained the stock instance ChannelGroup, walked **four** DSPs
for rock and **three** for movement, and read type 7 parameter 0 = 0.
100 warm top-group walks averaged about **0.1 microseconds per walk**
in the final runs. That tiny loop read one float successfully per walk;
it excludes discovery, recursion, meters, logging and contention. It is
not a live-scene cost estimate.

| Stock public API, SDK 2.01.23 | Native comparison |
| --- | --- |
| EventInstance GetParameterByID, GetTimelinePosition, Get3DAttributes, GetVolume/GetPitch including final values, GetPlaybackState, IsVirtual | `Obj` target/finals, position, play/release, clip gains and rates; distinguish event pitch from channel rate. |
| GetChannelGroup, recursively GetGroup/GetChannel, Channel GetCurrentSound, PCM position, frequency, pitch, volume, audibility, virtual state; System GetChannelsPlaying | `Voice` bank/sample, clip owner, source position, loop, spawn/steal reason, actual rendered frames. Count totals separately from instance attribution. |
| Group GetDSP, DSP GetType/GetParameterInfo and typed float/int/bool reads, bypass, inputs and connection mix, enabled DSP meters; bus volume and group where available | Per-clip controllers, distance, dry/send gain, lowpass coefficient, snapshot/return, `mix_sfx` and master reduction. Add bounded native taps where no getter exists. |

Sample active foreground state at 10 Hz plus lifecycle edges, cache
topology on creation/change, walk only suspect routes at 2 Hz. Start
with eight watched instances and a 0.5 ms per-update inspection budget;
defer the rest and report coverage. Match by pair → source → route →
effect role/ordinal, normalize dB, semitones and Hz. Compare sends by
destination **and** owner. Preserve unmatched nodes, not fictitious
one-to-one matches. Groups may not exist yet, be virtual or expire
mid-walk. Revalidate, never force bus locks or flush every update.
Internal scheduler decisions, random seeds, exact detector history and
private graph memory are not generally exposed. No raw memory scraping.

## Apply, listen, decide

1. **Observe first.** No state transfer in the reference lane. For a
   frozen defect replay, override one native stage at a time: observed
   final parameter trajectory, then source choice/offset/rate, then
   route gain. Bypass the corresponding native calculation exactly once.
   If matched source commands close the error, investigate selection or
   scheduling; if not, compare decoded PCM and downstream taps. Never
   copy opaque objects or feed corrections back to the guest. A closing
   override is a diagnostic, not a shippable rule.
2. **Optional listening.** One audible device owner. For instant A/B,
   copy stock post-master PCM through a dev DSP tap into a preallocated
   ring, align to native blocks and switch in a single monitor sink with
   a short crossfade. For split ears downmix each to mono with headroom,
   stock left/native right, allow swap. This destroys stereo cues; use
   full stereo A/B for quality. Do not mute upstream buses or sum two
   device outputs. Without taps select the audible primary at launch.

| Order / AI-agent hours | Exit criterion |
| --- | --- |
| Keep sequential paired capture, 0 extra | Independent guest requests expose feedback-dependent omissions; retain this release check. |
| 1. Narrow shadow, 3-5 | Mirror lookup, create, setters, start, update, stop/release and supporting handles. Rock 3/3 in the probe control; detect loop 1/2 after both wraps. Zero duplicate guest callbacks. |
| 2. Freeze and diff, 2-4 | Exact first bad call for injected dropped Start, changed parameter and stolen child. No false mismatch on identical traces; no dropped records or new device skips. |
| 3. Focused graph and attack taps, 3-6 | Identify first unequal source, gain or return at matched contact. Flag a planted 6 dB attenuation despite equal PLAYED counts. |
| 4. Conditional complete dispatch, 3-6 | All 51 slots classified and tested, no unpaired live handles, bounded queue and <5% p95 game-frame overhead in capture mode. |
| Optional controlled apply / monitor, 2-4 / 3-6 | Reversible single-stage override / aligned switching without underruns. |

**Recommendation: spend 5-9 hours on 1-2 only initially.** Sequential
capture is cheaper to maintain and essential for requests that never
reach the bridge. Shadow wins on exact call identity amid overlapping
hits, transient parameter changes and pre-steal state; it costs a second
mixer and continuing wrapper maintenance. For the [Pass 27](AUDIO-PASS-27.md)
`rock_static_intro_breakable` hall contact, use stock-primary, require
actual conversion and contact, follow every emitted path, then repeat
under load. If stock requests rock and native loses a child or the attack,
freeze that pair. If only native-driven gameplay omits the request,
compare independent runs back to the preceding query/callback. If both
admit it but it is buried, fund step 3. If shadow perturbs the scene or
cannot narrow the first divergence beyond Ember's sequential report,
stop at offline mirrored replay. No SDK or diagnostic tap in releases.

## Implementation status (Pass 29, Ember, 2026-12-12)

Implemented on poc/integration in the order above. All dual paths are
developer-only and env-gated; shipped bundles stay native-only with no
FMOD dependency (the stock libraries are dlopen'd dev-only in the
bridge mirror and in the standalone driver).

**1. Committed mirror driver** (`poc/fmod-engine/dualprobe.c`,
88a6edb, 5ed9a9e): Astra's probe ported as a durable harness with a
classification line and exit codes (0 MATCH, 10 sustained
CALLBACK_COUNT divergence). Rebuild/run instructions are in the file
header. It drives stock 2.01.23 (NOSOUND or NOSOUND_NRT) and the
native skeleton in one process, 51 symbols, strings-first bank load,
per-side callback counters, parameter finals and timeline positions
polled against the stock DSP-clock watermark (native rendered in
512-frame blocks to the watermark; residual sub-block drift is
measured, not assumed away).

- Rock control (`event:/collision/rock`, intensity .8): MATCH,
  PLAYED 3/3 both modes, channels 3/3.
- Assassin (`event:/animals/assassin/movement_loop`, speed 5):
  Astra's sustained PLAYED 1/2 divergence is **resolved by the
  Pass 28 loop-retention fix** (56146c1): MATCH 1/1 in both realtime
  and NRT modes. Residual timeline drift remains (positions differ
  by ~120-140 ms at matched rendered frames pre-wrap; native phase
  runs ahead), reported as max_pos_delta and not classified as a
  callback divergence.
- Audibility tap (NRT + NOITAFORGE_DUAL_WAV): stock WAVWRITER_NRT
  RMS vs native rendered RMS on the same instance. Rock unplanted:
  -2.46 dB (inside the 3 dB threshold). Planted native attenuation
  NOITAFORGE_DUAL_PLANT_DB=-6: **CLASS LEVEL_DIVERGENCE -7.82 dB**
  while PLAYED stays MATCH 3/3 - level detection beyond callbacks,
  per order row 3.

**2. Bridge mirror shim** (`runtime/fmod.c`, NOITAFORGE_AUDIO_DUAL=1,
38b4cc8): the guest's calls are forwarded to a shadow engine under
handle maps (primary host ptr -> shadow host ptr per kind, pair ids,
tombstones on shadow DESTROYED). Primary alone talks to the guest;
shadow instances carry a recorder callback (wide mask, own counters,
user-data token) and never call guest code. Mirrored subset: system
create/initialize/release, core output/buffer/3D/software channels,
getEvent, loadBankFile, getBus, bus volume/pause, listener, master
volume, createInstance, loadSampleData, parameter/volume/pause/3D/
timeline setters, start/stop/release and sampled
getTimelinePosition reads. Return-code mismatches freeze
immediately (RET_MISMATCH); PLAYED one-sided missing/extra sustained
10 watermark polls freezes (PLAYED_MISSING_OR_EXTRA); timeline
drift >250 ms sustained 10 freezes (TIMELINE_DRIFT). Randomized
scatter/sheet count differences are recorded as max_played_delta
stats, not divergences (different PRNG streams legitimately draw
different child counts).

Clock alignment is explicit: native-primary uses
fmod_native_mix_frames(), stock sides use the master DSP clock
(dlsym'd FMOD_ChannelGroup_GetDSPClock); each side is anchored at
the first update where both clocks are live (origins differ by the
load phase, ~1.4 s in live runs), lag is measured on anchored
deltas, callback comparison only runs at watermarks with lag
<=4096 frames, and catch-up rendering is bounded (32,768 frames per
update for a native shadow; excess counts invalid windows). Stock
shadow is forced NOSOUND before initialize (guest output choices,
including WAV writer pointers, are never forwarded); native shadow
has NOITAFORGE_NATIVE_AUDIO_OUT unset at dual init so it renders
silently into a scratch buffer. Zero behavior change with the env
unset (gated/banks/banktest identical).

Live evidence (scratch hall/busy scenes, pgrep-gated):

- hall, native primary + stock shadow: clean. Anchor pr=1024
  sh=67072, max anchored lag 256 frames, 0 invalid windows, no
  freeze, max_played_delta=11 (ambience scatter draws).
- busy, native primary + stock shadow: **FREEZE
  PLAYED_MISSING_OR_EXTRA pair=312
  event:/animals/lukki/limb_attach primary_played=1
  shadow_played=0 shadow_failed=1 anchored_lag=0** - stock shadow
  START_FAILED the mirrored start where native admitted and played.
  First divergence pinned to the exact pair/call in one process;
  adjudicating gate-vs-lifetime needs identical-call replay (the
  shadow stock mixer's instance lifetimes differ from native's).
- hall, stock primary + native shadow: anchor pr=768 sh=512,
  max_lag spike 39,168 during load (bounded catch-up, 4 invalid
  windows), then **FREEZE PLAYED_MISSING_OR_EXTRA pair=474
  event:/explosion primary_played=2 shadow_played=0** - the same
  native explosion NO_CHILD class the sequential detector found,
  now reproduced simultaneously with identical calls. Native shadow
  stayed silent (no AUHAL device opened).

**3. DSP graph walk**: dualprobe already walks the stock instance
ChannelGroup at step 5 (rock 4 nodes, assassin 3 nodes, type-7
parameter reads ~0.1 us/walk warm). A node-by-node live graph diff
(order row 4 in the table above) is not implemented; the level tap
covers the audibility half. Remaining: per-route DSP/source diff in
the bridge at 10 Hz sampling with the budget rules above.

**Open items**: identical-call replay adjudication for the
limb_attach freeze; native explosion sheet-child PLAYED loss
(fix target: sheet spawn crossing semantics for sheet-only parents);
timeline rate drift (~12% fast in the driver harness, ~120 ms at
1 s) - likely the randomized pitch/rate composition unit; invalid
window accounting during load-phase lag spikes.

## Open-item closures (Pass 30)

- **Limb_attach freeze adjudicated**: identical-call burst probe
  (scratch `burstprobe.c`, starts at DSP-frame targets 0/2400/4800/
  6600/6720/7200/14400/28800) shows both engines implement the same
  140 ms cooldown; disagreement only inside a ~12 ms clock-boundary
  window (native DSP_SEC lags rendered frames by one update step).
  No semantics fix warranted.
- **Explosion sheet-child PLAYED loss fixed** (915916e): see Pass 30
  in the ledger. Dualprobe explosion counts now MATCH stock at
  sizes 0/5/20/45/60/100/200.
- **Timeline rate drift**: pitch composition landed (09208a0);
  assassin dualprobe position drift was not re-measured after it -
  remains an open measurement, likely the same composition family.
- **Invalid windows**: bounded catch-up (32,768 frames/update) with
  anchored clocks; load-phase lag spikes counted, not hidden.
