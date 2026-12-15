# Pass 26: No Mac FMOD download needed

**Retraction:** I withdraw Pass 25's “Normal native build and playback
require no FMOD signup or Mac SDK” as a blanket fresh-setup assurance.
It conflated upstream, this integration branch, the raw runtime and the
installed app. The actual dependency map is:

| Setup | With the Mac 2.01 libraries absent |
| --- | --- |
| [paulstraw/mina4mac](https://github.com/paulstraw/mina4mac#4-set-up-sound-optional-recommended) | **Silent by default.** Its [bridge](https://github.com/paulstraw/mina4mac/blob/main/runtime/fmod.c) tries the libraries then selects `FMOD_STUB`. Upstream docs and source agree. Not run here. |
| NoitaForge `poc/integration` raw default | **Sound reaches AUHAL** in the live test below. `d1e64be` made a third backend the default. |
| This branch's setup pipeline, fresh scratch profile, installed launcher | **Sound reaches AUHAL**, no FMOD dylib mapped. A separate Homebrew SDL2 dependency remains. |
| This branch forced to `fmod`, including a saved setting | **Fails**, exit 2 in the negative control. The explicitly selected `stub` instead runs silently. |
| Mac oracle, SDK ABI tests | **Requires Mac SDK** for fresh builds and runtime libraries for execution. Native rendering, parsing and comparing frozen results do not. |

**Skip `fmodstudioapi20123mac-installer.dmg` on this branch's native
path.** At `10c0b32` I built NoitaForge and ran it into the world
with no local SDK in the build and
the FMOD loader pointed at a nonexistent directory. The game started
material sounds, updated the listener, delivered nonzero audio to AUHAL
and quit normally. No decompilation, Wine or replacement library needed.
That proves delivery to the device callback, not speaker audibility,
musical accuracy or busy-scene parity.

For this checkout with an installed game and built runtime, the direct
path is `NOITAFORGE_RAW=1 NOITAFORGE_AUDIO=native tools/noitaforge.sh run`.
The raw switch avoids selecting an older `~/Applications/Noita.app`.
For normal setup skip the optional sound card and choose Native if a
previous installation saved FMOD. The game files are still required.

## Removal experiment

I used private copy-on-write copies of the integration sources, build
caches, tools and Steam game in the approved temporary directory. No
`build/fmod_api` there; `NOITAFORGE_FMOD` pointed at an absent absolute
path for the negative control. I did not rename the shared SDK. The
positive oracle inventory and offline probes below explicitly use that
existing sibling SDK separately. This tests SDK absence from the build
and loader search path, not a factory-reset Mac. The two raw invocations
used `pgrep` exclusion, separate scratch homes and saves ending in
`Nolla_Games_Noita`, the copied game, raw launch and a bounded quit.
The failed FMOD launch never loaded stock FMOD.

Here `B` is `game/data/audio/Desktop`, `D` is `game/fmod.dll`, and
`T` is the TSV emitted by `banktest`. `nt` is `nativetest`, compiled
with local runtime headers, native engine, bank parser, FSB5 and stb.

| Case without Mac libraries | Result and observed output |
| --- | --- |
| `./build/engine build` with no module argument | **Works**, exit 0, `functions 100,214 (stubbed 0)`, 67.9 MB; regsum 6 s, lift 0 s, compile 31 s, link 46 s. Cached inputs. `otool -L` has no FMOD entry. |
| `tools/noitaforge.sh run`, audio unset | **Works**, exit 0. `audio: native backend active`, `AUHAL output running (48 kHz stereo)`. Return at 6 s, `liquid_flow` and `fire_gas` starts and PLAYED callbacks, listener position updates, mixer second 11 RMS .0649448. `[auhal] callbacks=1440 pulled=737280 nonzero=727595 skipped=0`. Guest polled quit at the scheduled 16 s. |
| Same command, `NOITAFORGE_AUDIO=fmod` | **Fails**, exit 2: `NOITAFORGE_AUDIO=fmod: dlopen(.../absent/libfmod.dylib, 0x000A): tried: ... (no such file)`. No automatic native retry. |
| `nt gated B D` | **Works**, exit 0, `39 passed, 0 failed`, loopfill RMS .0277695. Synthetic event/snapshot table but real `ui.bank` sample 19. Missing D: exit 1, **22/39**, `scatter immediate spawn played=0 voices=0`. |
| `nt banks B D` | **Runs, existing failures**, exit 1, **74/78**, rate fit, pitch, reverb and echo. Missing D: **44/78**, `decode click: Vorbis setup packet not harvested (pass fmod.dll)`. These are not Mac SDK failures. |
| `banktest B T` | **Works**, exit 0, `errors err=0`, 3,710 clips, 16 unresolved, zero nested drops. No DLL argument, no PCM decode. Parser success does not mean all instruments resolved. |
| Native `audiobench compare` with saved stock and native TSVs | **Works** without banks or DLLs at comparison time. Same matrix except path header. 2,716 rows include ten snapshot rows; ranking filters `event:` to 2,706, 1,420 pass and 104 both-silent. |
| Rebuild stock `audiobench` without SDK | **Fails**: `fatal error: 'fmod_studio.h' file not found`. Already-built stock tools also need their dynamic libraries. `tools/check.sh` conditionally skips the real-header `fmodtest`; that skip is not equivalent coverage. |
| `tools/package_app.sh --setup-app` | **Builds**, exit 0, `FMOD no` with both empty and populated test library directories. No FMOD dylibs found in either bundle. This is the installer, not a completed game launch. |
| Empty setup pipeline, wizard build and installed app | **Works on this host**, setup 118.9 s, launch exit 0. 1,416 dyld log lines, zero `libfmod` matches, 730,666 nonzero AUHAL frames. See isolation and SDL caveat below. |
| `tools/package_app.sh --no-build`, explicitly native | **Builds but defective locally**. Empty: `FMOD no`; populated: `FMOD yes`, both names in `Contents/Frameworks`. Both commands exited 0. Separate runtime layout failure below. |

`NF_BANKDIR=B nt table T D` also returned 74/78. The emitted table
matched pass 24 `group.bank.tsv` byte for byte. `gated` with **only**
`ui.bank` and D passed 39/39 on repeat; an earlier minimal-bank run
exited 1 with stdout not retained. Five further runs each with the
minimal and full bank directories passed 39/39. Substituting the
Studio DLL for D gave 44/78 in `banks`.
`DYLD_PRINT_LIBRARIES=1` on the bank and native test processes showed
zero `libfmod` loads. Native `banks` uses direct sample decode,
assertions and in-bank snapshots, not a saved stock audio file. The
gated table is constructed inside `poc/fmod-engine/nativetest.c`.

### Fresh-profile installed-app control

I ran the empty setup bundle's pipeline with **no game build or lift
caches**, a new `HOME` and `CFFIXED_USER_HOME` verified via
`NSHomeDirectory()`, a scratch `GAME_APP`, system-only PATH and the
copied game. The scratch wizard omitted only its `lsregister -f` line
to avoid registering another Noita.app. `--yes --game-dir <copy>`
reported `sound: native backend active (default); no FMOD install`,
compiled 297 units, 100,214 functions, zero stubs, and installed the
app. Its directory contained no FMOD dylibs. I launched its unmodified
`Contents/MacOS/Noita` directly, under the same process exclusion and
scratch-save rules, with no audio backend, device-output, SDK path,
bank, DLL, table or game-directory override. It used the new game
pointer. No GUI, LaunchServices or GOG install was tested.

`DYLD_PRINT_LIBRARIES=1` in the child and `lsof` at 10 s showed **no
Mac FMOD image**, including from the sibling checkout. `fire_gas`
played, second 12 RMS .0668962, `[auhal] callbacks=1440 pulled=737280
nonzero=730666 skipped=0`, exit 0. The skip counter is for unusable
output buffers, not proof of zero deadline misses.

**Hidden dependency found, but it was SDL2.** Despite a bundled copy,
`otool -L` retained `/opt/homebrew/opt/sdl2-compat/lib/libSDL2-2.0.0.dylib`.
`lsof` confirmed Homebrew SDL2 and bundled SDL3. `stepBuild` splits
`otool` lines on spaces, leaving a leading tab in the old path, and
ignores the rewrite status. A whitespace-trimmed `install_name_tool`
control on a disposable binary produced `@loader_path/libSDL2-2.0.0.dylib`.
Parse whitespace, check the resulting load command and sign afterward.
A machine missing Homebrew SDL2 could fail before audio starts. Test
that machine before claiming the entire installer is self-contained.

### Packaging is not a single path

I used two harmless compiled marker dylibs with the expected filenames,
not the proprietary binaries, in an isolated packaging copy. The
`SETUP=0` conditional in `tools/package_app.sh` checks file existence,
not backend selection. Signing a native app does not prevent copying
both. The setup bundle excludes the build tree and adds selected tools.
`tools/wizard.swift:stepInstall` can separately copy `libfmod*.dylib`
from a populated pipeline into the user's installed app under
`Resources/pipeline/build/fmod_api/lib`.

**Independent packaging failure:** on this case-insensitive volume the
local package put `noitaforge` and `NoitaForge` in `Contents/MacOS`.
Both paths resolved to the same inode, just 99,408 bytes, with no SDL
link. The launcher replaced the 67.9 MB runtime. `tools/launcher.swift`
expects `Resources/pipeline/build/noitaforge`, absent in those local
bundles. The wizard uses that separate location correctly. I inspected
the local bundles without launching them or replacing the owner's app.
Fix the local package destination and SDL install names together, and
check the actual executable and its dependencies, not just exit status.

`tools/launcher.swift` looks in Frameworks or pipeline `build/fmod_api`
(the latter check omits `lib`); the real loader defaults to
`fmod_api/lib` beside the executable. A library path does not select
FMOD. `runtime/fmod.c:select_backend` returns native by default and
only calls the misleadingly named `load_native` for explicit `fmod`.
The raw wrapper and game launcher enable `NOITAFORGE_NATIVE_AUDIO_OUT`;
direct binary execution need not open the device. The setup GUI opens
the separately installed Noita.app. A stale saved backend can still
request the failing mode.

### Call path and the 2.01 pin

* `engine/build.swift` defaults to `noita` and `msvcp120`. The module
  list in `engine/pe.swift` is not the default link list. `runtime/fmod.h`
  supplies local declarations unless `FMOD_REAL_HEADERS` is defined.
  `runtime/fmod_test.c` forces `fmod`; `tools/check.sh` gates it on
  the local SDK. `poc/fmod-engine/oracle.c` and the stock side of
  `audiobench.c` link the two libraries. The native side links neither.
* Upstream `tools/setup_fmod.sh` and this branch's
  `tools/wizard.swift:installFmod` check `000201xx`; the latter also
  checks arm64. 2.02 is outside that supported path; I did not run it.
  The opt-in bridge opens Core then Studio and resolves `FMOD_*` with
  `dlsym`; it is not the installer version check. Native `sys_getversion`
  returns the guest-compatible constant `0x00020105`, not a loaded
  library version.
* `select_backend` dispatches guest methods through `FmodApi`.
  `FMOD_NATIVE_SKELETON` is the functioning native table despite its
  legacy name and stale explicit-native “silent” log. `studio_loadbank`
  learns the directory, `table_try_bankdir` / `table_load_banks` call
  `runtime/fmodbank.c:nf_banks_load` and `nf_banks_emit_tsv` through a
  temporary stream, then `table_parse_stream` and `mod_resolve`.
  `NOITAFORGE_NATIVE_TABLE` can override this; it was unset in play.
  Lookup success alone is weak evidence because the bridge can be
  permissive without a table.
* `spawn_timeline_clips`, `sheet_update`, `scatter_update` and
  `voice_spawn_clip` select, schedule and decode bank samples locally.
  `fsb5_decoder_open` uses stb for Vorbis. `out_ensure` opens Apple's
  AudioToolbox/CoreAudio; `auhal_render` calls `fmod_native_render`.
  No Mac FMOD call is needed at any of these stages. Compatibility
  with the game's 2.01 data and API remains necessary.

### What the Windows file supplies

`runtime/main.c` exports the resolved game directory.
`runtime/fmod_native.c:fm_dll_resolved` uses an explicit override,
then the game directory, then a path inferred from the bank directory.
`runtime/fsb5.c:harvest_setups` reads the PE32 file as bytes, maps
section addresses to offsets, locates Vorbis setup headers, reconstructs
packet fragments, verifies CRC32 and caches unique packets by CRC.
Separate processes calling `fsb5_vorbis_table_count` returned **161**
for the game's `fmod.dll`, **0** for `fmodstudio.dll` and **0** for a
missing path. These are available setups, not necessarily 161 in use.
The native decoder does not execute DLL code, resolve exports or take
event data from it. FEV metadata and FSB sample streams come from banks.
No `fmodstudio.dll` is needed for this native decode path. The Mac SDK
is not a substitute for the PE file.

## Licence and alternatives

The [published FMOD EULA](https://www.fmod.com/legal) §§1.1-1.3, 2-3
and [licensing page](https://www.fmod.com/licensing/) distinguish the
Studio authoring application, SDK and Engine runtime. **A blanket ban on
all runtime redistribution is inaccurate.** The SDK exception covers
runtime libraries, not general redistribution of the installer, headers
or authoring app. The Engine grant requires an eligible integrated
product and attribution, excludes distribution as part of a game engine
or tool set, and adds conditions including registration for limited
commercial use. Other uses need separate terms. See also
[FMOD's installer answer](https://qa.fmod.com/t/21466) and
[updated SDK guidance](https://qa.fmod.com/t/17336).
NoitaForge ships a build pipeline. I found no grant specific to it, no
proof that Noita's licence transfers, and did not verify the particular
agreement accepted with this installer. Private local testing is not
redistribution; possession alone is not permission for every use.
Use only permitted local development/evaluation. The route that avoids
an FMOD redistribution dependency is native code plus owner-local game
data, with no SDK, runtime, game media or harvested packets shipped.

| Route | Actual evidence, work and decision (AI-agent hours) |
| --- | --- |
| **Native delivery + frozen numeric references** | Proven above. Zero download now. Remove fallback and verify packaging first. Native tests already work without a Mac oracle. |
| Existing local SDK | Keep outside all product builds, referenced explicitly by offline tools only. **0.5-1 h** to pin hashes/version and isolate regeneration. No new signup. Fresh clones use saved results, cannot refresh stock or exercise its ABI. Never commit or cache libraries in public CI. |
| Decompile local libraries | **Not a shortcut.** Export inventory below. If permitted, identifying a narrow DSP operation from constants and control flow might take **2-6 h**; tracing a modulation combine rule **4-10 h**; reconstructing even one scheduler path across queues **8-24 h**, still requiring validation. No reliable total or demonstrated right to reuse code. Do not port disassembly. Prefer **1-3 h per shared probe family** using input steps, channel rates, callback clocks and bus bypass comparisons. |
| Game DLLs as an offline Wine oracle | Feasible in principle, **not run**. `wine`, `wine64`, i686 MinGW and a visible Wine/CrossOver app were absent. Both PE32 DLLs export creation APIs. A 32-bit Windows harness needs the matching calling convention, both DLLs, local banks, a working x86/WoW64 host, synchronous non-real-time output and PCM-clock capture. **4-8 h** for adapter and smoke test on a provisioned host, **2-6 h** to compare repeated fixtures. No FMOD signup, but procuring missing tooling is outside this no-download run. Version, block size, codec, scheduling and RNG may change results. Do not overwrite the Mac baseline. A pre-equipped Windows machine avoids Wine. |

**Inventory, not recovered source.** `../NoitaForge/build/fmod_api/inc`
contains nine C headers. Both dylibs are universal x86_64/arm64;
`otool -L` shows Studio depends on `@rpath/libfmod.dylib`.
`nm -arch arm64 -gU` counted 1,181 core and 359 Studio definitions,
including `_FMOD_DSP_GetParameterFloat` and
`_FMOD_Studio_EventInstance_Start`. No local `t` symbols in either
slice examined (arm64 for each library); effectively stripped of local
function names, not export-free. `nm` on the Windows pair said
`no symbols`, while `objdump -p` exposed 1,093 core and 357 Studio
exports, including `FMOD_System_Create` and `FMOD_Studio_System_Create`.
`r2` and `ghidra` were not on PATH. Export wrappers show the interface,
not private graph order, state layout, automation timing or DSP law.
No decompilation was performed.

The useful one-time artifacts are observed input/output relationships:
ordered lifecycle traces, clock deltas, gain and filter transfer samples,
rate distributions and bank field interpretations validated by both
parsers. Store independently written rules for those facts, not lifted
implementations or DLL table dumps. A decompiler cannot infer missing
authoring intent or restore private types from exported names. The
existing bank parser already supplies the structures used by the sweeps.

**Version correction:** local `fmod_common.h` and a successful direct
`FMOD_System_Create` / `GetVersion` / `Release` query both give
`0x00020123` (2.01.23). Older notes calling the Mac oracle 2.01.05 are
not evidence for the installed runtime or the provenance of every saved
row. The game PE version resource is consistent with 2.01.05. Pin each
new capture to its actual binary, bank hashes and render settings.

## Sweep experiments: evidence against a graph-first rewrite

I reused the [pass 24 inputs](AUDIO-POC.md) (`astra-audio2/f.tsv`,
`pass24/group.tsv`, `group.bank.tsv`, `group.matrix`) and checked
identical `(event path, variant)` keys. The following runs are offline.
Stock spot rechecks used the existing 2.01.23 Mac SDK, synchronous
WAVWRITER, `NF_BENCH_PACE=1`; they do not replace the frozen reference.

1. **A one-condition change already helps.** I diffed the existing
   `pass24/fades.c` against this branch. It changes only the key-4
   controller test from direct clips to direct **or** non-sheet playlist
   groups. This evaluates the curve as amplitude rather than PCM rate.
   Compiling that scratch file with `audiobench.c -DBENCH_NATIVE` and
   rendering all banks took **471 s** including compilation. Passes
   1,420 → **1,433**, envelope 139 → 131, tail 57 → 55, onset 217 → 218,
   band 735 → 731. Hot 43 → 38, quiet 1 → 1, near 0, reverse 47,
   no new factor-three outlier. **25 gained, 12 lost** (11 to band,
   one to onset); two losses outside the tagged playlist cohort warn of
   render variability. Pass 24's matching scratch banks run was 75/78,
   pitch sweep 357/223 instead of 155/305. This is a candidate to
   validate, not a shipped change or proof every key-4 curve is a fade.
2. **Lowpass survives a control.** Among 514 paths whose sole type-0
   parameter name is `lowpass`, 164 have pass/band/pass in default/max/mid
   order. Split by any positive CLIP group. On the 32 without one, the
   median native/stock band statistic is **1.36 / 2.56 / 1.38**; on the
   other 132 it is **1.37 / 3.03 / 1.42**. All 164 max callback counts
   match; 163 have higher native band fraction, yet median max RMS error
   is **-1.98 / -1.72 dB** respectively. At max, shield/deactivate
   paced stock band .00202614 vs native .00523023, still .00507589
   with smaller blocks. More gain alone cannot correct this. Test the
   shared wet transfer and dry summation before modifying playlists.
3. **Callback differences cluster around wraps.** Of 2,568 both-played
   rows, 228/579 with an empty-name positive-length MARKER differ in
   count, versus 14/1,989 without one. Of 242 differences, **167** are
   stock one vs native two, including 159 loop-tagged rows. Native
   currently kills and respawns timeline clips at a wrap. Paced stock
   assassin movement reports one at all three settings; frozen native
   two. This does not prove every wrap should retain every voice.
   The bench samples stock callbacks before Stop, native after drain.
   A scratch bench sampled native both ways across 123 `movement_loop`
   variants plus gold and air (129 total): **zero differences**. Raising
   the voice cap from 64 to 256 changed **zero counts** in that set.
   This does not test simultaneous combat.
4. **Scatter count is partly a bench artifact, level is not.**
   `render_segment_native` updates every 4,096 frames (85.3 ms), not
   512. `scatter_update` emits at most once per update per scatterer and
   schedules from now. Gold's bank interval is 46-72 ms. In scratch
   harness copies I reduced the render quantum and pacing sleep (1,500
   to 200 microseconds). Same native runtime, seed 12345, isolated paths.

| Probe, default/max/mid | Native 4096, cap control | Native 512 | Native 128 | Stock |
| --- | --- | --- | --- | --- |
| Gold PLAYED | 83/83/83 | 112/112/112 | 119/120/120 | 122/120/122 paced |
| Air whoosh PLAYED | 136/136/136 | 169/171/171 | 181/181/181 | 178/384/245 frozen |

Gold default RMS was .09935 at 512 and .09967 at 128 versus .02913
paced stock. Restoring cadence alone leaves a >3x error. Air max still
needs parameter-to-interval/multiplicity investigation. `DSP_SEC` uses
the larger of wall and rendered deltas in bench mode; small-block results
are diagnostic, not a new deterministic baseline. None of this measures
lost foreground cues in a matched busy scene.

## Implementation order: deliver native, then sweep by operation

**Revision to Pass 25:** retire the old effort and predicted pass-gain
ranges. Do not commit to a second event scheduler. Keep the native
renderer and extend the current bank projection at the operation that
loses information. Introduce scoped child state only after a failing
fixture shows the flattening error. No event-name conditionals, authored
gain overrides, global EQ compensation, raised voice cap or new engine.

These are **AI-agent hours** for one focused implementation, tests,
one full sweep and review per unit on this machine. The measured build
and sweep cost about 0.16 h together using caches. Most time is coding,
isolating the first divergence and reviewing regressions. Targets are
merge tests, not promised results. A failed target means retain the
baseline and report the failing class, not lower the gate.

### Remove the installer and live-oracle dependency

| Unit / hours | Implementation and acceptance |
| --- | --- |
| A. Native product only, **2-4** | In `runtime/fmod.c` make the real loader dev-only, leave the guest ABI. Remove FMOD install/choice/copy paths in `tools/wizard.swift`, `tools/setup_gui/SetupApp.swift`, `tools/noitaforge.sh`, `tools/launcher.swift`, `tools/package_app.sh` and stale DMG/README text. Migrate saved `fmod` to native, enable output, validate bank and PE setup availability. Fix the local bundle collision. Test fresh and migrated profiles, empty and marker-filled SDK directories. Both app layouts must contain zero FMOD libraries, resolve the correct game executable and deliver nonzero AUHAL output with no mapped FMOD image. |
| B. Reference vectors, **2-4** | Add a versioned numeric fixture reader/exporter beside `poc/fmod-engine/audiobench.c` and a native lane in `tools/check.sh`. Freeze the 2,706 pre-rendered reference **measurements** and ten separate snapshot controls, not WAVs. Store path hashes plus variant, bank/build hashes, rate, clock, window, parameter settings, callback counts, onset, RMS, peak, tail, band, 100 ms envelope, repeat bounds and provenance. Mark unknown provenance explicitly. Keep paced overrides separate. Reproduce the frozen matrix and rankings exactly without loading FMOD; reject altered keys, missing rows and stale hashes. |
| C. Offline semantic controls, **3-6**, after B | In `nativetest.c` and `replay.c` add fixture-driven sequences with expected callback order, selected source IDs, PCM advance, send meters, bus steps, beat/marker frames and uncertainty. Preserve existing gates. Use fresh systems for rate, pitch and snapshot tails to remove loading04 carryover. Generate original PCM16 impulses, tones and a synthetic bank/table for asset-free CI. Require deterministic synthetic results in a clone with no SDK, game, DLL or network; separately require 39/39 and at least 74/78 on the owner-data lane. Never mark missing owner coverage as passing. |

`gated` and `banks` **already** have no live Mac oracle. Golden outputs
replace the stock side of comparisons, not native inputs. Committing
numeric test vectors (subject to distribution rights) is preferable to
redistributing game recordings, code, proprietary headers or Vorbis
tables. Commit original synthetic audio if waveform tests are needed.
Full `banks` cannot honestly run with **no game data** just by reading
expected output. For literal no-DLL testing, use generated PCM input
instead of `ui.bank` in the synthetic lane, and optionally a locally
prepared decoded PCM cache for real-bank replay (**2-4 h**, outside
the main budget). That cache still needs the owner's source once and
bypasses Vorbis validation. Removing even the installed game's PE data
from first-use decoding would require independently sourced, permitted
CRC-matching setups for every used stream. Inventory coverage and compare
decoded frame counts/PCM hashes first (**2-4 h feasibility check**);
no proven complete replacement or justified reason to ship extracted
tables. This is distinct from eliminating the Mac download.

**What loses fidelity without live FMOD:** the former plan assumed new
paced captures, DSP bypasses, sample identities, parameter ramps and
matched scene runs on demand. Before retiring access, use the permitted
local oracle once to capture those numeric controls for D-M below
(**3-6 h**, optional, separate from B/C). No live oracle is required for
routine implementation or CI. Where captures do not exist, use bank
invariants, synthetic expected signals and frozen rows; flag new
semantics as unverified against stock. These cannot discover unknown
stock behaviour, validate SDK ABI changes, reconstruct missing stems
from stereo or establish parity for new banks. Never regenerate expected
values from the implementation under test.

### Audio implementation units

Within each unit, freeze the failing cohort, implement the rule in
`runtime/fmod_native.c`, then compare all keys and held-out controls.
For new metadata extend `runtime/fmodbank.c` and
`poc/fmod-engine/gen_native_table.py` together. Use the original rank
denominators: 2,706 event variants, 2,181 stock PLAYED with RMS > .002
for levels. Each row below specifies the input replacing a live oracle.

| Unit / hours / needs | Complete operation, offline input and proposed merge test |
| --- | --- |
| D. Sample clock and scorecard **2-4**, B | In `audiobench.c` and `replay.c` record actual frames, identical pre-stop callback boundaries, independent presence, tail, envelope, onset and band flags. Keep legacy 4096 mode, add exact rendered-time mode, selectable seed/quantum and a separate drain log. Reproduce **1,420 / 44 / 47** passes/extremes/reverse from frozen files and **242** both-played count mismatches. Verify clocks on generated clicks at 128/512/4096. |
| E. Playlist fades **1-3**, D | Promote the tested key-4 rule by instrument type and binding, evaluate amplitude sample-wise without changing phase/rate, preserve sheet controls. Use saved fade and pitch vectors. Require **>=1,430 passes, <=39 extremes, >=75/78 banks**, pitch check fixed, no new extreme or silence. Explain each lost pass with repeated matched-source controls before accepting. |
| F. Lowpass and bus tone **3-6**, D | Implement ordered filter nodes from BEFB and pre/post SEFB sends, map controller units and wet/dry gain separately, keep filter state by route and channel. Validate against frozen transfer vectors or synthetic impulses plus the 32 direct controls. Require **>=24/32** and **>=90/132** held-out max rows now pass, retaining their default/mid passes. Track independent band failures, not just verdict changes. |
| G. Loop and callback lifecycle **3-6**, D | Split timeline wrap, sample loop, retrigger, release and actual voice termination. Preserve phase and PLAYED identity for continuing clips, respawn only re-entered instruments, dispatch STOPPED exactly once. Use saved loop boundaries and callbacks plus synthetic wrap fixtures. **167 one-to-two rows to <=50**, total both-played count differences **242 to <=125** on the original population, no lost PCM or silenced callback suppression. |
| H. Randomized pitch **3-6**, E | Carry WAIT candidate and MUIT group base pitch, units, modulation owners, combine mode and draw scope separately; draw at the authored lifetime, compose semitones before rate conversion, apply time scaling once. Use frozen PCM advance/rate distributions and seeded tones. Require **0/12 to >=10/12** rate fits, preserve pitch assertion, reduce **14/729** stored-pitch extremes to **<=10** with no new silence. That tag is broader than randomized clips. |
| I. Scatter cadence and level **3-6**, D/G/H | Schedule all elapsed SPIB deadlines from the prior deadline in sample frames, not `now`; retain remainder, probability, parameter-driven interval, concurrency, candidate gain, position and send owner. Compare fixed-seed counts across quanta (within one), frozen gold and air ranges (median within 10%), and per-child energy separately. **2/13 SCATDEF extremes to zero**, no new missing rows. |
| J. Ambient sends, snapshots and dynamics **4-8**, F | Execute ordered per-layer dry, pre/post, return and snapshot edges keyed by send GUID. Preserve bus pause, faders, detector state and effect tails per node. Compare stored dry/wet and attack/release vectors, isolated impulse and pause sequences. **6/10 ambient band verdicts to <=3**, keep **0/9** extremes, resolve both isolated tail checks without regressing the sequence. |
| K. Scoped event execution **4-8**, G/H, conditional | If a repeated child-state error remains, lower EVIT/EVIB, timeline and parameter-sheet edges with parent IDs, local clocks, parameter inheritance, entry/exit, priority and release scope. Store per-instance state, schedule existing voice commands, retain simple-clip path. Test saved child sequences and generated overlapping parents. **27/33 nested flags to <=18**, **89/276 nonzero-layer flags to <=70**; require the same rule on two families. Skip if earlier units clear the failure. |
| L. Music transitions **4-8**, D/G, K only for nested cases | Resolve ordered TRNB conditions, authored lead-in, seek, markers, beats and child transitions on one frame clock. Compare captured start/marker vectors separately from first audible frame. From **166 SEG onset verdicts**, halve repeatable early starts on paced fixtures, no increase in frozen SEG onset count, and cut **32 SEG reverse rows to <=20**. Marker error <=512 frames. Without paced controls label timing parity unverified. |
| M. Admission and busy mix **3-6**, G/I/J plus applicable K/L | Trace request → Start result → eligible child → voice/steal/decode → nonzero PCM → distance/pan → dry/wet → detector/master. Separate bank cooldown and instance policies from physical voices. Implement priority, virtual advancement and re-entry where losses reproduce. Replay fixed calls at 32/64/96 voices and moving listener with foreground and bed taps. Keep G's callback bound and **<=39** catalogue extremes. Require zero unexplained missing deterministic cues in three repeats and p95 contrast error <=3 dB against stored matched scenes. Without scene references, only continuity and workload invariants can pass. |

**Budget:** A-C **7-14 h**, D-M **30-61 h** including conditional K,
**37-75 h** total excluding optional capture and cache work. The first
audio decision is D-G (**9-19 h** after B), not a commitment to every
unit. These are scoped attempts, not a bound on discovering unknown
semantics. New evidence may stop an implementation. No estimate assumes
that a faster coding loop removes the need to measure.

**Non-negotiable gates:** run default build (zero stubs), banktest
(`err=0`), normalized emitter parity (29,535 baseline records, document
schema additions), gated 39/39, banks/table at least 74/78 with no new
failure identities. Accept removal of a genuine failure, not an exact
four-failure quota. Keep >=1,420 frozen passes, <=44 extremes, <=47
reverse, zero new missing/silent/near-silent or NaN rows; ratchet after
each accepted improvement. Preserve original thresholds, score all
predicates independently and list regressions by key. New paced or
fixed-clock scores supplement the historical run.

Capture busy-scene inputs early in D; a demonstrated lost action takes
priority over cosmetic improvements. At the D-G checkpoint, if no
shared rule improves a held-out cohort, stop and locate the first
divergent stage. Only measured lost ownership warrants K. Do not
replace AUHAL to fix offline PCM. Ask for listening at that checkpoint
and final acceptance only, with fixed overall level across menu, world,
combat, pause and transitions. No per-effect owner adjustments.

### Isolation and limits

Three serialized live launches in total, counting the failing forced
mode. No real saves or installed game files were used for writes. Final
`pgrep` found no running game. Before/after manifests of relative paths,
sizes, inode numbers and nanosecond mtimes matched for all 3,180 entries
in the integration build and 13 in the sibling SDK tree. Other worktrees
were not used for builds or edits. This is a metadata check, not a
bytewise audit of unrelated worktrees. The temporary app copies, game
copy, builds and new renders were removed after analysis. Only this assessment and its
ledger link are repository changes. No runtime patch is included.
