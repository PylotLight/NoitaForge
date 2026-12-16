# NoitaForge Roadmap: Toward a Single-Packaged Deployment Solution

> **Historical planning document.** Script names and plans below may be stale; the toolset
> that actually exists is the one `tools/noitaforge.swift` lists when run with no arguments.
> Forward-looking pitches live in docs/IDEAS-AND-PITCHES.md; live open items in docs/QUEUE.md.

## Current Architecture Assessment

The noitaforge project has evolved into a sophisticated performance engineering platform with:

### Strong Foundations ✅
- **Runtime HLE layer** (~9,500 lines of C): Windows API bridging (kernel32, user32, shell32, etc.)
- **Guest/host Lua bridge** with sandboxing and security controls
- **Extensive telemetry infrastructure**: per-frame timing, entity tracking, biome awareness
- **Benchmarking suite**: flood/heavy/jungle scenes, Wine comparison, A/B testing
- **Mod ecosystem**: telemetry, perfbench, determinism tools

### Pain Points 🔴
1. **Manual setup**: Clone repo → configure paths → install deps → compile → run
2. **Scattered configuration**: XML files edited by sed in multiple places
3. **No single entry point**: Users must learn 6+ separate tools
4. **Magic numbers**: Hardcoded resolutions, frame rates, paths throughout scripts

## Proposed Evolution

### Phase 1: Declarative Configuration (✅ Implemented)

**Goal**: Eliminate magic numbers by separating *what* to test from *how* to test it.

**Solution**: Named test profiles in `tools/test-profiles/`
- `base`, `windowed`, `borderless`, `lowres`, `uncapped`
- Selected via `PROFILE=name` environment variable
- Profiles declare resolution, vsync, framerate, window mode

**Files created**:
- `tools/noitaforge_profile.sh` — profile loader
- `tools/test-profiles/*` — profile definitions
- `docs/TESTING.md` — user guide

**Impact**: Removes scattered sed hacks; all configuration flows through one source.

### Phase 2: Unified Launcher (🔄 In Progress)

**Goal**: One command to rule them all.

**Vision**: `noitaforge run [scene] [profile]` does everything:
- Resolves game directory from config
- Installs/verifies the scene mod
- Applies the profile to the game config
- Starts the benchmark with correct flags
- Cleans up on exit

**Current blockers**:
- Multiple tools (perfbench, determinism, telemetry) overlap in functionality
- Each tool has slightly different argument parsing and lifecycle
- No shared library for common operations (config manipulation, process management)

**Proposed solution**: Refactor into a layered architecture:
```
noitaforge (main entry point)
├── runtime/ (existing C/HLE layer)
├── tools/lib/ (shared utilities)
│   ├── config.sh (XML manipulation)
│   ├── proc.sh (process lifecycle)
│   └── profile.sh (profile loading)
└── tools/commands/ (individual commands)
    ├── run.sh
    ├── install-mod.sh
    └── benchmark.sh
```

### Phase 3: Guided Wizard (💡 Future)

**Goal**: Zero-config experience for new users.

**Concept**: Interactive CLI that asks questions and generates configuration:
```bash
noitaforge init
? Where is your Noita installation? [/Users/you/Games/Noita]
? Which benchmark scene? [flood]
? Windowed or fullscreen? [borderless]
? 60 or 120 fps? [60]
✓ Configuration saved to ~/.noitaforge.rc
```

**Technology**: Either pure bash/zsh with `read -p`, or a thin Python/Node script wrapping the CLI.

## The "Single Packaged Mac App" Vision

The user asked: "is there anyway to improve the solution of deploying the packaged application?"

### Option A: Electron/Tauri Wrapper (Not Recommended)
- Bundle the CLI in a GUI shell
- Pros: familiar to developers, cross-platform
- Cons: bloated (100+ MB), slow startup, poor fit for terminal-centric workflow

### Option B: Native macOS App (Long-term)
- Swift/SwiftUI front-end wrapping the CLI
- Pros: native UX, App Store distribution, fast
- Cons: maintenance burden, requires macOS expertise, slow iteration

### Option C: Installer Script (Immediate)
- One `setup.sh` that does everything: detect OS, fetch deps, compile, configure
- Pros: simple, transparent, fits repo culture
- Cons: not "clickable", requires Terminal access

**Recommendation**: Start with Option C (improved installer), evolve toward Option B if demand grows.

## Implementation Plan

### Immediate (Next 2 weeks)
1. ✅ Create profile system (done)
2. 📝 Refactor `tools/perfbench.sh` to use the new profile loader
3. 📝 Create `tools/noitaforge.sh` main entry point with subcommands
4. 📝 Write installer script (`tools/setup.sh`)

### Short-term (Next month)
1. Extract shared utilities into `tools/lib/`
2. Add `noitaforge doctor` diagnostic command
3. Add `noitaforge config show/set/list` subcommands
4. Deprecate scattered scripts in favor of the unified CLI

### Long-term (Quarter+)
1. Evaluate demand for GUI wrapper
2. If interest: build native macOS front-end
3. Explore mod marketplace integration

## Conclusion

The infrastructure is solid; the ergonomics need work. The profile system removes the worst pain (magic numbers), but a unified CLI would make the project approachable for newcomers.

**Key insight**: The repo's strength is its transparency (every line of C/Lua/bash visible and editable). Any solution must preserve that—no opaque binaries, no mysterious build processes.

## Investigation items (later)

### Steam cloud saves on macOS (investigated 2026-12-10, parked)

Noita's Steam cloud config (developer-side, in Steamworks) defines a Windows sync path and no
macOS path, so the client's AutoCloud never syncs the native install's saves. Verified on a real
machine: probe files placed at the plausible macOS sync roots were never uploaded, the client
skips the Windows-tagged remote files on macOS, and the client keeps no readable copy of the app's
cloud config on disk, so the configured path cannot be discovered locally. No Steam API points
AutoCloud at a different directory.

The only API that syncs regardless of config is ISteamRemoteStorage, but Noita saves with ordinary
file I/O; bridging saves onto RemoteStorage would mean re-implementing the game's save semantics on
top of it, a save-corruption-grade risk for a cosmetic win. Parked as a bridge of the game's own
save I/O; whole-save snapshots remain the product's answer. Revisited 2026-12-10 as an
app-managed RemoteStorage sync — see "Scope: the next stage" item 5, which avoids the corruption
risk by leaving the game's save logic untouched.

## Scope: the next stage (scoped 2026-12-10)

v0.1.0 shipped: setup, native build, play, the Steam bridge (Workshop, overlay), snapshots,
presets, and the gate. Everything below builds on what is already in the tree; nothing here
needs a rewrite. Ordered by what should ship first.

### 1. Save manager

The honest answer to "no cloud saves" is that the app owns save state outright. The mechanics
existed as scripts (tools/save-snapshot.sh took whole-directory snapshots into
~/Library/Application Support/noitaforge/snapshots; tools/mod-cli.sh flipped per-save mod
flags); both are now native (build/native/noitaforge-save and build/native/noitaforge-mod).
What was missing is the surface:

- Snapshot list in the app: name, time, size, one-click restore, delete, and a diff view
  (which files changed between two snapshots).
- Automatic snapshots before anything risky (mod set changes, engine rebuilds, config edits),
  with rotation: keep the last N per trigger.
- Export/import: zip the save directory out and back in. This is the cross-machine story, and
  it doubles as "share this run".
- Restore only while the game is closed: the game rewrites config.xml on exit, so a restore
  that races a running game is how saves get corrupted.

Effort: small. UI plus two triggers; the mechanics are tested.

### 2. Dev mode

The game is installed and working, so the machine can point at itself. Every primitive here
already runs from a terminal; dev mode is the app's hand on it, available once the game is
built.

- Benchmarks: pick a scene (flood, heavy, jungle via tools/perfbench.sh), run unattended
  against an isolated save dir (a failed run must never touch real saves: NOITAFORGE_SAVE to
  scratch, and a failed run rewrites mod_config.xml), show fps summary and frame-time
  percentiles, keep a run history so engine changes are visible across builds.
- Demo scenes: NOITAFORGE_CLICKS already scripts input; a gallery of scripted runs (fixed
  seed, N seconds, screenshot at the end) doubles as the README and video pipeline.
- Observation toggles: fps overlay mod, telemetry lines, vsync A/B, determinism check
  (tools/determinism.sh runs seedprint twice and diffs the fingerprints).
- Build panel: function count, stub count, lift version, build hash. The "about this build"
  view for the engine.

Effort: small to medium. Orchestration and UI; nothing new under the hood.

### 3. Modding workbench

The largest of the three and the one with real design decisions. What exists: the Lua bridge
injects host globals into every state (docs/MOD-API.md is the contract), the sandbox is
enforced and its patch table verified, presets flip per-save flags, and three in-tree mods
(telemetry, perfbench, fps_counter) prove the pattern. Three layers, in shipping order:

1. Mod manager: list installed mods from their mod.xml metadata, toggle per save, apply
   presets, snapshot-rollback around changes. Most of this is layer 1 of the save manager.
2. Host API growth: each new host global is C in the Lua bridge plus a MOD-API.md entry.
   Candidates, all sandbox-safe by construction: a log sink (print is dropped in release),
   frame-time counters read from the SDL bridge, explicit snapshot and restore calls, file
   helpers scoped to the save directory.
3. Injector dev hooks: a dev-mode preload that injects into every Lua state without
   installing a mod into the game directory, so experiments are throwaway. Reload lands on
   the next world load; in-place reload stays an overlay-mod concern.

Deliberately out: anything re-implementing the game's save semantics (the RemoteStorage
route stays parked) and anything that weakens the sandbox default.

Effort: medium to large. Start with the manager (which is mostly save manager work), then
pick host globals by what the first real modder asks for.

### 4. Engine: finish the stub story

Forensics on 2026-12-10 over the nine stubbed functions: three were real instruction gaps
(cbw, lock bts, lock btr, all inside the bundled msvcp120.dll) and are now lifted; the other
six are data inside the bundled msvcp120.dll that discovery mistook for function starts. All
six are dead: none is ever a call, jump or jump-table target, so none is entered. Four are
pointer-table bytes (their dwords are themselves .text pointers), one is a vftable (exported as
`??_7...6B@`; its entries are already discovered separately), and one is a pushed garbage-data
address. The game module itself lifts every function it discovers with zero stubs.

Deep pass on 2026-12-10 over the proposed "drop pointer targets no decoded code edge
references" fix: unsafe as stated. 2,294 of the 3,043 msvcp120 starts are not targeted by any
call/jmp, and 1,633 of those are also not exports; those are legitimate data-referenced
functions (callbacks, vtable entries reached by indirect call), so a blanket drop would remove
them and break the build. No simple rule separates the six artifacts from the legitimate ones
either: the "first dword is a .text pointer" test catches only four of the six with three false
positives, and misses the vftable and the garbage push entirely.

So the last six stubs are not worth a risky discovery change: they are harmless dead code in a
bundled DLL and the game is unaffected. Leaving them is the honest default. If zero-stub ever
matters, the clean routes are a real code/data separation for merged .rdata-in-.text modules (a
larger, gate-backed effort), or the narrow safe win of skipping vftable-named exports as function
starts, which removes the one vftable stub because its entries are already starts. Neither is
urgent.

### 5. Steam save sync via ISteamRemoteStorage (implemented 2026-12-10)

Revives the parked cloud-saves investigation above with a safer framing. What was parked was
routing the GAME's own save file I/O through RemoteStorage — that re-implements Noita's save
semantics and carries save-corruption risk. What was queued instead is app-managed: NoitaForge
syncs its own snapshots / an explicit save directory through RemoteStorage (FileWrite, FileRead,
FileDelete, GetFileSize, SetSyncPlatforms, the write-stream methods), extending the save manager's
export/import story. The game's save logic is never touched.

**Shipped** as `build/native/steam-sync-wrapper` (verb `swift tools/noitaforge.swift cloud`):
the Swift wrapper (tools/steam_sync.swift) over the C helper (tools/steam_sync.c) dlopens the
user's libsteam_api.dylib, SteamAPI_Init for appid 881100 via the SteamAppId/SteamGameId env
vars (proven sufficient; steam_appid.txt beside the binary works too), and mirrors the save
directory. Commands: `test` (connection + round-trip proof), `sync` (pull-first merge:
downloads before uploads, nothing deleted), `pull` (manifest restore, snapshotted first),
`list`, `probe` (read-only name probes), `prune --yes`, plus `import`/`export` and
`import-cloud` (the one-time Windows AutoCloud import over the client's CEF debug port).
Sync/restore only while the game is closed — the wrapper enforces it. Remote names are
`nf-<percent-encoded rel path>`, so Noita's own AutoCloud files can never collide.

Findings from the live client (2026-12-10), each settling the open questions raised when this
item was queued:
- Pull-first safety: `sync` plans from local + the cloud manifest, runs the download phase before
  any upload, and never deletes; blind overwrite does not exist. `pull` snapshots first.
- Auth: standalone (non-game) init works from the app while the game is closed — the env-var
  appid is the proven path; no steam_appid.txt needed beside the helper.
- Granularity: the whole save directory, mirrored per file (incremental: size+timestamp compare
  skips unchanged files). Quota: GetQuota segfaults in the client's implementation and GetQuota64
  is not exported by the dylib, so quota exhaustion is handled by failing writes being reported,
  not pre-checked. FileWriteStreamOpen is flaky (garbage handles right after init); uploads
  prefer the stable FileWrite path, the stream retries and backs it up.
- AutoCloud: the two never clobber each other — different name namespaces, and the client's
  platform gating keeps them apart entirely. The pull test doubles as the answer: the user's
  existing saves (798 files, `Nolla_Games_Noita/...` names, cloud change number 166) are real
  server-side data from a Windows-era upload, but they are platform-gated to Windows — the client
  logs "Skipping download ... to our platform" — and FileExists/FileRead from the helper return
  empty for those exact names. No macOS-side path retrieves them; a Windows machine must copy
  them over once (NoitaForge's sync then carries them from there). RemoteStorage has no
  enumerate-files API that works here (GetFileNameAndSize never returns a name), so discovery is
  point probes (`probe`), and every sync publishes an `nm-files` manifest (rel/size/timestamp)
  that pull/list/prune read.

Bridge state: runtime/steam.c already obtains ISteamRemoteStorage and steam_gen.h knows the full
vtable, but only the three cloud-enabled toggles are implemented as HOST handlers; the file methods
are not wired — and this feature deliberately does not need them: the game is untouched.

### Ordering

1 and 2 first: repackaging, low risk, immediate daily value. Then 3, layer by layer.
Notarization slots in whenever a developer identity exists; it gates nothing above.

Current work order (2026-12-10): FMOD-replacement POC complete (poc/fmod-engine, FINDINGS.md);
Steam save sync (item 5) implemented and committed, live validation queued. A Metal rendering
backend is running now; the hard-audio phase follows. The live queue with per-item status is
docs/QUEUE.md, kept current as agents finish.

Tooling direction (2026-12-10): all new tooling is native; no new sh scripts. User-facing tools
are Swift (the app, launcher, wizard and setup GUI already are), runtime pieces are C, and
harnesses get written natively instead of wrapped in bash. The goal is zero sh scripts in the
repo; docs/QUEUE.md item 7 is the migration pass that retires the legacy ones with parity checks.

The hard-audio phase (after Metal) is the full native FMOD-compatible event engine: EVIS /
parameter-sheet resolution (the 162-byte polymorphic INST blobs), parameters, timelines, music beats,
snapshots, nested events, and FMOD's reverb / low-pass DSP. The POC scoped it at 3–6+ months,
dominated by reverse-engineering undocumented FMOD serialization; music-beat sync is the
highest-risk correctness item.

Phase strategy (decided 2026-12-10): attack the hardest, least-understood pieces first, not the
easy sample-player. Open the phase with EVIS / parameter-sheet resolution and music-beat sync, so
the biggest unknowns get answered early and we learn how far native parity can actually go. The
sample-player fallback (2–4 weeks, no event graph) stays on the shelf until the hard pieces prove
intractable. The POC's hybrid recommendation still applies: land incrementally behind
NOITAFORGE_AUDIO=native, growing the resolved-event subset by tracing real sessions (the HOST()
handlers in runtime/fmod.c already log every FMOD call). Full format spec and repro commands:
poc/fmod-engine/FINDINGS.md.

External advice (2026-12-10, a reviewer who read FINDINGS.md) proposed a shortcut and it is
rejected: lifting the game's own x86 fmod.dll / fmodstudio.dll into the recompiler and tapping
FMOD's software mixer output into AVAudioSourceNode. That would skip the event-graph RE entirely,
but the native audio work exists precisely to move away from FMOD; a lifted 32-bit FMOD in the
guest arena is the same black box with new plumbing (Win32 imports, TLS, critical sections,
device-enumeration stubs). Do not revisit unless the native engine fails outright.

The same advice's pure-native playbook stands as the phase's force multipliers:
1. Read the deserializers, do not hex-diff. The game folder ships fmodstudio.dll, the exact
   v2.01.05 parser for bank format 0x87. Its EVIT / EVIB / PMLB / TLNS / BEFB chunk readers are
   separated by MSVC RTTI and vtables, so exact field offsets come out of Ghidra in days instead
   of months.
2. Trace before implementing. Instrument the HOST() handlers across real sessions (biomes,
   combat, underwater, music transitions) and dump every event path, parameter range, and
   snapshot / bus / callback actually used. Noita likely exercises a small slice of FMOD's full
   instrument set across the 1,053 strings.bank entries.
3. Build an audio test gate. An oracle against the user's FMOD for Mac dylibs dumps ground truth
   for every strings.bank entry (lengths, distance model, parameter sweeps); the native resolver
   diffs its resolved graph against that JSON, the same way the CPU gate diffs lifted code.
4. Do not RE the DSP. Mirror Noita's bus tree with AVAudioMixerNodes, AVAudioUnitEQ for
   bus:/lowpass, AVAudioUnitReverb for the reverb buses. Not bit-identical to FMOD's reverb, but
   native, cheap, and covers underwater and muffled states.

Review #2 (2026-12-10, a reviewer who read fmod.c/.h, events.py and nfplay.m at 739f731): partly
right, partly not. Kept, after checking each claim against the code:

- The bridge is the clean boundary it claims: every FMOD pointer is virtualized behind
  generation-tagged uint32 handles (the Entry / handle_new table in fmod.c), callbacks route
  through trampolines, and the 43-entry FMOD_API table in fmod.h is the whole contract. A native
  backend slots behind the same HOST dispatch with no fmod.h change. (The reviewer's variable
  names, g_handles / g_handle_kinds, do not exist; the mechanism does.)
- Production audio architecture: two permanent AVAudioSourceNodes (SFX and music) at a fixed
  48 kHz stereo float32, a C voice pool of 64 to 128 voices doing fractional phase-accumulator
  pitch, interpolation and pan, with AVAudioUnitEQ / AVAudioUnitReverb on a static graph. Never
  add or remove engine nodes per sound; graph reconfiguration stalls and clicks.
- Trace-first diagnostics, corrected to the real surface: log SetCallback masks, GetUserProperty
  names, SetParameterByName keys and value ranges, and the EventDescription queries (GetLength,
  GetMinimumDistance, GetMaximumDistance, IsSnapshot) across one real session, bounding the RE
  target before deep work starts. Their order of attack (trace, then RE, then promote the POC
  player behind the dispatch) is compatible with hardest-first; the trace is the bounded first
  step.
- fmodstudio.dll deserializer reading: the EVIT (0x54495645), EVIB (0x42495645), INST
  (0x54534E49) and BEFB (0x42464542) constants are right. PMLB is 0x424C4D50; the review's
  0x424D4C50 decodes to "PLMB", transposed bytes. Do not grep for the wrong one.

Refuted, do not act on as written:

- The review's FMOD Core surface is invented. System_CreateDSPByType, ChannelGroup_AddDSP,
  DSP_SetParameterFloat, DSP_SetBypass, Channel_SetFrequency, Channel_SetVolume,
  Channel_SetPosition, Channel_GetCurrentSound, System_CreateSound, System_PlaySound,
  EventInstance_GetChannelGroup and Bus_GetChannelGroup appear nowhere in runtime/fmod.c or
  fmod.h. The actual Core surface is eight functions: Thread_SetAttributes,
  System_GetMasterChannelGroup, System_GetVersion, System_Set3DSettings, System_SetDSPBufferSize,
  System_SetOutput, System_SetSoftwareChannels, ChannelGroup_SetVolume. There is no DSP-creation
  call site to log, and the "loose mod audio via System_CreateSound" theory has no basis in the
  bridge.
- nfplay.m does not decode inside the render block. ogg_load decodes the whole file into memory
  before the engine starts, AVAudioConverter pre-converts it, and the render block is a memcpy
  from the converted buffer with an atomic position counter. There is no kMaxFrames or g_scratch
  in the file, so the described overflow path does not exist. Keeping decode off the audio
  thread remains correct production guidance and was already recorded.