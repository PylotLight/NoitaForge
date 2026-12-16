# Ideas and pitches — NoitaForge's next phase, "heading in the direction of Noita 2"

A structured brainstorm for the next phase of NoitaForge, written 2026-12-16. The owner's asks,
in order: (1) Steam integration without an account and without the dylib download dance;
(2) performance; (3) app/UI ("good foundation with good installation"); (4) a better modding
platform — the owner wants to build a **survival RPG mod** (dialogue/NPCs/crafting/melee/
discovery); (5) AI integration; (6) graphics quality; (7) multiplayer ("there's already an MP
mod") and other big swings; (8) everything else that makes Noita more interesting.

How to read it: one H2 per ask, pitch IDs (`P#.n`) referenced from the prioritisation matrix
at the end. Every pitch carries **what / why now / effort / fit / verdict** (verdicts:
`ship-now` / `next` / `someday` / `skip`). Repo claims are grounded file:line; web claims name
their source. The owner is creative-AFK on this doc, so defaults were decided, not asked —
each decision and its reasoning is noted inline.

Culture constraints carried from [APP-VISION.md](APP-VISION.md) (the canonical vision):
CLI-first/transparent (every automatable step is also a readable tool), and the legal line —
game assets and anything *derived* from them are not redistributable, while **our** code and
**original** content are (APP-VISION.md:14-23). That second clause is the hinge for the AI and
asset pitches in sections 5-6: generated content is not derived from `noita.exe`.

Grounding conventions: `docs/…`, `tools/…`, `runtime/…` paths and scratch files under
`/private/var/folders/3n/…/T/opencode/` (liftspike, qwen-steam-import) are cited as found;
web results are attributed inline (Noita wiki, partner.steamgames.com, GitHub repos, store
pages). Noita 2 status was web-checked twice (see P7.10): Nolla has unveiled a sequel in
preview coverage ("Noita 2: Elemental Chaos", toxigon PC-gaming-show preview; "officially
announced" per McQueeb's X post, ~late 2025), but the community still treats Noita as the
living game (Epilogue 2 update; threads asking "what's next" with "zero proof/confirmation").
Either way the positioning holds: **NoitaForge is the platform that keeps Noita alive and
moddable while Noita 2 arrives.**

## Contents

1. [Steam integration, zero-download](#1-steam-integration-zero-download)
2. [Performance](#2-performance)
3. [App/UI](#3-appui)
4. [Modding platform + the survival RPG mod](#4-modding-platform--the-survival-rpg-mod)
5. [AI integration](#5-ai-integration)
6. [Graphics quality](#6-graphics-quality)
7. [Multiplayer + other big swings](#7-multiplayer--other-big-swings)
8. [Prioritisation](#8-prioritisation)

---

## 1. Steam integration, zero-download

### Current state (grounded)

The Steam bridge is real and broad: `runtime/steam.c` dlopens the **user's**
`libsteam_api.dylib` (from `NOITAFORGE_STEAM`; DEVELOPMENT.md:114-120) and forwards the
interfaces the Steam build imports — user, friends, utils, RemoteStorage cloud queries, user
stats and UGC (Workshop) — with **9/9 imports bridged plus the interface vtables**
(ENGINE-SURVEY.md:195-199, `runtime/steam.c:175` thunks, `steam.c:267+`). Offline behaviour
is honest: `SteamAPI_Init` returns 0 and the game sees no Steam (`steam.c:106-124`). The
overlay is injected by the Steam client via `DYLD_INSERT_LIBRARIES`
(`gameoverlayrenderer.dylib`; DEVELOPMENT.md:116-118). App-managed cloud sync, the legacy
AutoCloud fetch and the CDP Windows-saves import all sit on top (CLOUD-AND-SAVE-HANDOFF.md).

The one friction: the dylib itself. The wizard's Steam step (wizard.swift:468-491) tells the
user to fetch it — "the public SDK mirror needs no account; or sign in at
partner.steamgames.com (free)" — and the **mirror we found is baked into that card**:
`https://github.com/rlabrecque/SteamworksSDK/tree/main/redistributable_bin/osx`
(wizard.swift:482). Validation on drop is a real contract (wizard.swift:430-466): `lipo
-archs` must include arm64 (SDK 1.52+), `nm -gU` must show `SteamAPI_Init`/`SteamAPI_InitSafe`
**and** `SteamInternal_FindOrCreateUserInterface` + `SteamAPI_ManualDispatch_GetNextCallback`,
then quarantine is cleared (Gatekeeper would refuse the dlopen otherwise). GOG builds skip the
step entirely (wizard.swift:469-471); skipping plays fully offline (wizard.swift:477,484-485).

### The mirror finding (owner ask: "take a look at the mirror we found")

`rlabrecque/SteamworksSDK` is a full GitHub mirror of the Steamworks SDK ("Mirror of
SteamworksSDK. Copyright Valve Corporation", dos2unix-normalised, kept fresh — the sibling
Steamworks.NET repo tracks SDK 1.61 as of Oct 2025). The macOS library is
`redistributable_bin/osx/libsteam_api.dylib`, **428,960 bytes (~419 KB)**, with a stable raw
download URL (`raw.githubusercontent.com/rlabrecque/SteamworksSDK/main/redistributable_bin/osx/libsteam_api.dylib`).
Two facts make this decisive:

- **Redistribution is intended.** The Steamworks SDK Access Agreement grants the licensee to
  "reproduce and distribute the part of the SDK provided inside the folder named
  `redistributable_bin`" (partner.steamgames.com/documentation/sdk_access_agreement). The
  folder name is not an accident. (Counterpoints found: npm/pub.dev packages note "Valve's
  license forbids redistributing the Steamworks SDK" — that's the *whole SDK*; the
  redistributable_bin folder is the explicit exception. NSGo ships `libsteam_api.dylib` inside
  `Contents/Frameworks` on macOS — direct bundling precedent.)
- **Steam.app itself is a dead end.** `/Applications/Steam.app` contains no
  `libsteam_api`-style dylib (find over the bundle: nothing) — the modern client doesn't ship
  a game-usable copy. So "borrow it from the user's Steam" doesn't work; the dylib must come
  from the SDK (user download, mirror, or our own vendored copy).

### Options, ranked (effort × coverage)

| ID | Option | What | Why now | Effort | Fit | Verdict |
| --- | --- | --- | --- | --- | --- | --- |
| P1.1 | **Vendor the dylib in the DMG** | package.swift ships `libsteam_api.dylib` (419 KB, sha-pinned, version-stamped) inside the bundle; the wizard step becomes a validation of the shipped copy, not a download | The ask is "zero-download Steam"; the license explicitly allows it; 419 KB is nothing; RELEASE.md:31 already says the bundle ships "FMOD/Steam dylibs **when present**" — vendoring makes it always present | S | The bundle already has a Frameworks slot for it; the wizard's validation contract (wizard.swift:432-453) is the acceptance test for the vendored copy; no derived-content tension (Valve's binary, not ours, not derived from noita.exe) | **ship-now — LANDED 2026-12-16** |
| P1.2 | First-run auto-download from the mirror | The Steam step fetches the raw mirror URL on first run (with sha check) when no dylib is present — keeps the mirror as the refresh/escape hatch and the SDK current between app releases | Makes P1.1 current without re-shipping the app; the URL + contract already exist in the wizard | S-M | One HTTP fetch + the existing `installSteam` validation; offline machines fall through to "plays fully offline" (the honest path already exists) | **next** (fallback to P1.1's pin; prefer P1.1's copy when present) |
| P1.3 | Borrow Steam.app's dylib | — | — | — | **doesn't exist** (see above) | **skip** |
| P1.4 | Dylib-free routes extended | CDP/web routes already prove Steam without the dylib: cloudfetch (web pages, CLOUD-AND-SAVE-HANDOFF.md) and `import-cloud` (CEF debug port, DEVELOPMENT.md:217-243). Extend the pattern: workshop browsing and achievements via Steam's web pages; sync writes via the wrapper | The dylib-free path de-risks machines without SDK downloads; but the **overlay and in-game Steam input need the real dylib** (client injection + the game's own imports) — so this is a complement, not a replacement | M | The CDP state machine + shared `steam_sync_core.swift` already exist; each new web surface is a new page-scrape to maintain | **someday** (complement; P1.1 removes the urgency) |
| P1.5 | Achievements end-to-end confirmation | README.md:87-88: achievements are bridged, every store logged, "none confirmed end to end yet". With a vendored dylib the test is reproducible on any machine: trigger a store, see it land | The last "unconfirmed" Steam claim; cheap once P1.1 exists | S | `SteamAPI_RunCallbacks` is already pumped (7.6K calls/session, ENGINE-SURVEY.md:198); userstats interface bridged (DEVELOPMENT.md:115-116) | **next — LANDED 2026-12-16** (probe proof: init + userstats + real achievement names/states through the bundled dylib — 7 achieved on the tested account; one-off scratch probe, not a shipped verb) |
| P1.6 | GOG/Galaxy parity work | Galaxy is a NULL stub (ENGINE-SURVEY.md:53); the GOG route is verified end to end (RELEASE.md:126-134) | Nothing broken | — | GOG users simply skip Steam | **skip** (already fine) |

### Recommendation (decided)

**P1.1 primary, P1.2 as the refresh path.** Vendor the 419 KB dylib, sha-pinned and
version-stamped, into the DMG; the wizard validates the shipped copy against the exact contract
it already enforces on user-supplied ones (arm64 + the three required symbols + quarantine),
and P1.2's mirror auto-download stays as the "refresh between releases / replace a bad copy"
escape hatch. P1.5 (achievements end-to-end) rides along. Reasoning: it is the only option
that makes *every* Steam feature (overlay included) work on a clean machine with zero account,
zero download, zero clicks — and the Access Agreement's `redistributable_bin` clause plus the
rlabrecque mirror's existence mean the legal and logistical paths are both already walked.
Decision noted for the record: vendoring was chosen over auto-download-first because offline
first-run should still get Steam, and the dylib changes rarely (SDK cadence is monthly-ish;
app cadence can carry it).

**Landed 2026-12-16 (implementation tranche).** `third_party/steam/` now vendors the dylib
(428,960 B, sha256 `a37faf19…`, Steamworks SDK **v1.65** from the rlabrecque mirror, commit
`df2baabf`; the manifest there quotes the Access Agreement grant). `tools/build.swift` stages
it into `build/steam_api/` (engine + gui verbs); the wizard's Steam step confirms the bundled
copy through the existing validation contract and only falls back to the manual pick when the
copy fails validation; `package.swift` stages it into the game bundle's `Contents/Frameworks`
(signed) and the setup bundle's `Resources/pipeline/build/steam_api` (signed); the launcher
and the steam-sync wrapper resolve the bundled copy. Acceptance proven: `cloud test` with
`NOITAFORGE_STEAM` unset, and an in-game launch logging `[steam] online (app 881100)`.

---

## 2. Performance

### Known facts (grounded)

- Frames are **CPU-bound on both backends**; supersampling via `internal_size` is a recorded
  dead end — "4x pixels changes fps not at all" (METAL-POC.md:48 + correction row; :196 metal
  work 8.3 vs gl 7.2 ms; QUEUE.md:24).
- Lifted audio costs **≈106% vs ≈21% of one core** (AUDIO-PASS-66:126;
  DEVELOPMENT.md:346); the cont65 sample attribution puts the cost in the **guest FMOD busy
  profile, not bridge spin** (AUDIO-PASS-65:54-56: "CPU interleaved native 21.0% vs lifted
  105.7% (guest FMOD busy profile, no bridge spin — `sample` attribution cont65)"). The
  liftspike logs show the output ring being read in **256-frame chunks**
  (`m4b-read … req=256 clock_delta=256`, liftspike/init289_fakeA47.log) — every read is a
  device-callback crossing, and the chunk size is the knob P2.3 pulls.
- PGO measured **-6.8% work_ms** (7.21 → 6.72) but is a **workshop tool** (PROFILE.md:287-296,
  validated 2026-12-10).
- The **jungle bench is owed** (QUEUE.md:44) and the jungle re-eval lane (GLDIET, ENCCACHE,
  heap large-span lock) is queued behind display availability (QUEUE.md:27-28).
- **bench-store wiring is pending**: `build/benchrun` exists and is built by the engine build
  (BENCH-RUNNER.md:3-14), the Setup app's Bench card reads the store, but the dispatcher's
  `bench` verb runs dev perfbench and `tools/dev.swift` has no bench_store wiring yet
  (CLOUD-AND-SAVE-HANDOFF.md, Bench section; QUEUE item 5).
- Six bench-verified CPU optimizations are hardcoded (QUEUE.md:25, e37ec47) and four more
  landed via the system-improve merge (QUEUE.md:37-40, Update 2026-12-16); the lane's own
  deferred list still holds "direct IAT import calls" and "XMM-reload summaries"
  (build/system-improve.md Bucket table).
- The letterbox discriminator is designed and instrumented (d8d1908 "Add Letterbox Viewport
  Trace Instrumentation"; LETTERBOX-1117-DESIGN.md in scratch) — **owner run pending**.
- CVDisplayLink pacing (the `late` vsync mode) runs on an API **deprecated in macOS 15**
  (runtime/sdl2.c:781 pragma; pace_tick at :794), with retry-on-failed-start already coded
  (PLAN5.md:140-158) — and cont66 recorded the failure mode for real:
  `CVDisplayLinkCreateWithActiveCGDisplays` fails with **-6661** in one session →
  pace_start() fails → the SDL-hardware-vsync fallback enables → SwapWindow blocks on the
  dead display link (liftspike/cont66.md:82-87; S1-REPORT.md:5734-5738 — proven environmental,
  not a regression).

### Pitches

| ID | Pitch | What | Why now | Effort | Fit | Verdict |
| --- | --- | --- | --- | --- | --- | --- |
| P2.1 | **Wire bench_store into the bench verb** (the measurement lane) | `dev perfbench` records every run into the bench store (`build/benchrun` format, runtime/bench_store.c) with the build-if-missing pattern; `benchrun diff` becomes the regression gate | Every perf pitch below needs provable wins; the store, the C tool, the offline harness and the Setup card already exist — only the dispatcher wiring is missing (CLOUD-AND-SAVE-HANDOFF.md names it "small and noted for whoever lands it") | S | The mod verb's build-if-missing shape is the template; benchrun_test.c guards the format; the card needs no change | **ship-now** — the keystone of this whole section |
| P2.2 | Ship the PGO decision | Make PGO a release knob: an optional `--pgo` build mode (gen/train/merge/order/use) with the trained profile cached per engine build; default off until a live-game A/B justifies it | -6.8% work_ms is measured (PROFILE.md:287-296) but workshop-only; the pipeline exists (tools/pgo.swift, dispatcher verb); the missing piece is a live-game proof run | M | PGO rides the existing clang toolchain; the bench lane (P2.1) is what proves it; decision noted: keep it a knob, not a default, until the jungle bench lands | **next** |
| P2.3 | Lifted-audio CPU mitigation | Raise the output read chunk (256 → 512/1024 frames) to cut bridge crossings per second; decouple the guest mixer pull from the device callback; measure against the ≈106% figure | The audio CPU gap is the single biggest known cost (106% vs 21%); the 256-frame read pattern is visible in the liftspike logs; the tradeoff is latency (chunk size vs callback cadence) — exactly the kind of claim the bench lane can prove | M | The lifted path is ours end to end (AUDIO-PASS-65/66); the AUHAL watermark knob already exists (DEVELOPMENT.md:87) — chunk size is the sibling knob | **next** |
| P2.4 | Lifter hot-path follow-ups | The lane's deferred items: direct IAT import calls (overlaps the landed FASTTHUNK) and XMM-reload summaries (needs a verifier first) | Both are scoped and deferred, not lost (build/system-improve.md Bucket table); import dispatch was the biggest merged win, so the family keeps paying | M-L | The engine is the engine; parity oracles (engine_parity.swift, difftest) guard it | **someday** (after P2.1 proves the harness) |
| P2.5 | Jungle re-eval lane | GLDIET, ENCCACHE, heap large-span lock experiment — the queued re-evals (QUEUE.md:27-28) | The jungle bench is owed (QUEUE.md:44); these are the candidates the 25-session A/B method already screened | M | The A/B method + bench store make re-runs honest | **next** (needs a display session — the lane's own gate) |
| P2.6 | Metal pipeline-state caching + staging item 4 | The staging wins landed (-37% menu / -59% world); METAL-POC notes item 4 "deferred on measurement" | Finish the landed work while the ledger is open | M | glmetal.m is ours; the defect ledger is the worklist | **someday** |
| P2.7 | Thread affinity / pinning | Pin the job workers / lift threads (M-series perf cores vs efficiency cores) | Cheap to try once the bench lane measures it | S-M | The build is parallel already ("lift across all cores, cold ~18 s", DEVELOPMENT.md:64) | **someday** |
| P2.8 | Audio auto-policy | A Backends "auto" mode: lifted-fmod for fidelity, native when the frame budget is CPU-starved (the 106/21 gap is the signal) | The picker exists (Backends card); the policy is the missing middle | S | settings_resolver + the soft-fallback machinery already re-derive per launch (DEVELOPMENT.md:78-79) | **someday** |
| P2.9 | Letterbox discriminator owner run | Run the designed discriminator (d8d1908 instrumentation + LETTERBOX-1117-DESIGN.md) on the owner's machine; close the 1117 asymmetry | The last open visual item; the instrumentation is committed, the design is written | S (owner run) | The trace answers "stretch vs clip" definitively (AUDIO-PASS-65's guest-side anchor finding) | **ship-now** (owner time, not dev time) |

Decision noted: the measurement lane (P2.1) precedes the PGO ship decision (P2.2) — an
unproven -6.8% on a workshop tool is exactly the kind of claim this repo's culture refuses to
guess with.

---

## 3. App/UI

### Current state (grounded)

The Setup app is a real control centre: glass window over the same wizard the CLI runs,
progress via `build/wizard_progress.tsv` (APP-MAP.md layers table), cards for Steam Cloud,
Windows Saves, Save Manager, Backends and Bench view (CLOUD-AND-SAVE-HANDOFF.md;
README.md:48-59 screenshots), dynamic buttons and an in-app progress bar. In-game: the fps
counter is done (tools/fps_counter; APP-VISION.md:88) and engine selection ships **in the
game itself** — Options → Mod Settings → NoitaForge → Engines, via a sandbox-safe Lua bridge +
single-writer helper (pr-body-pass58.md:6), plus a window-title effective-engine readout.
Diagnostics: `doctor` (deps, game sha, saves, app, build freshness). Logs: `~/Library/Logs/
noitaforge.log(.1-.5)` + `~/Library/Logs/noitaforge/setup.log` (DEVELOPMENT.md:89-91).
Machine-driven UI testing: the dev `gui-smoke` verb drives the window with synthetic input
(APP-MAP.md:70-73). The app has **no self-update** (APP-VISION.md:50 lists auto-update as an
MVP non-goal; RELEASE.md:96-97 "replace the app").

### Pitches

| ID | Pitch | What | Why now | Effort | Fit | Verdict |
| --- | --- | --- | --- | --- | --- | --- |
| P3.1 | **In-app log viewer** | A "Logs" card that tails `noitaforge.log` + `setup.log` with the backend/fallback lines highlighted — the troubleshooting stories (DEVELOPMENT.md:318-326) become readable without Finder | The honesty culture lives in the logs ("every launch logs what it actually used", README.md:37); users shouldn't need Console | S | The launcher already writes the logs; a SwiftUI tail is small; gui-smoke can drive it | **ship-now** |
| P3.2 | doctor card | Surface `doctor` in the app (one button, full report) | The verb exists and is current-state accurate; the app is where non-technical users live | S | Same pattern as the Bench card (read-only report) | **next** |
| P3.3 | Self-update flow | A GitHub-release check + DMG-swap (or Sparkle) — the app is the control centre, so it should update itself | The cask path covers brew users; DMG users have nothing; APP-VISION:50 deferred it, the app has outgrown the deferral | M | release.yml already produces the DMG + cask; a release-feed check is small | **next** |
| P3.4 | Developer ID + notarization | The real signing identity; kills the quarantine ritual for good | "The app is not notarized yet; that is on the list" (README.md:92); Developer ID "remains the proper long-term path" (DEVELOPMENT.md:193-194) | M (owner account) | The stable-identity machinery (DEVELOPMENT.md:143-197) is the dry run for it | **next** (blocked on the owner's Apple account, not on code) |
| P3.5 | Bundle the fps counter as the official HUD | Ship tools/fps_counter (per-frame paint pattern, MOD-API.md:115-130) as a bundled optional mod; extend with work_ms/cpu_ms from the bench-store fields | APP-VISION.md:11 promises it; the NOITAFORGE_FPS stderr path exists (TESTING.md:94-102) — an on-screen version is the promise kept visibly | S | The mod pipeline + per-save flags already ship it | **next** |
| P3.6 | Onboarding/error honesty surfaces | In-app explanations for "not a supported build", the quarantine ritual, the letterbox/CPU known gaps — the Troubleshooting content (DEVELOPMENT.md:316-326) inside the app | The wizard guides setup; failures currently exit with text | S-M | The wizard's glass cards already render explain-text | **next** |
| P3.7 | Save Manager UX extensions | Snapshot diff view (which files changed between two snapshots); auto-snapshot before mod toggles (the mod verb snapshots first, the Save Manager could too) | The Save Manager is the deepest card; per-save mod flags make mod toggles destructive-ish | M | save_core.swift has the manifest machinery (sha256 backup manifests, SAVE-SYSTEM.md) | **someday** |
| P3.8 | Backends discoverability | The window-title readout + Mod Settings path landed (pr-body-pass58.md:6); add a one-line hint in the launcher window + a "Backends" entry in the app's cards linking to the settings file | Users who don't know the in-game path exist; the settings file is documented (DEVELOPMENT.md:69-88) | S | Settings card is 30 lines of SwiftUI | **ship-now** (polish) |
| P3.9 | Launcher/menu-bar polish | Menu-bar handle, caffeinate behaviour, window naming | Works today (APP-VISION.md:44; DEVELOPMENT.md:117-119) | — | Fine as-is | **skip** |
| P3.10 | Mod project wizard | A "New mod…" flow in the Setup app: template scaffold + install via the existing mod pipeline | Pairs with the RPG-mod flagship (section 4); the install/flag machinery already exists (MOD-KIT.md:14-24) | S-M | mod verb + presets + per-save flags are the backend | **next** (after P4.3's template exists) |

Decision noted: P3.3 (self-update) is scoped as a release-feed check + DMG swap, not Sparkle —
Sparkle is a dependency for a pre-1.0 app whose release cadence is owner-gated anyway
(RELEASE.md:103-107).

---

## 4. Modding platform + the survival RPG mod

### The existing Lua surface (grounded)

- Every `lua_*` call crosses `runtime/lua51.c` into **host LuaJIT 2.1**, where NoitaForge
  injects its own globals into **every** Lua state — `noitaforge_telemetry` / `noitaforge_exit`
  (MOD-API.md:14-19; ENGINE-SURVEY.md:50 "lua51 (host LuaJIT)"). Mods guard with
  `if noitaforge_telemetry then … end` and stay portable (MOD-API.md:21-22).
- Game callbacks: OnModPreInit/Init/PostInit, OnWorldInitialized, OnPlayerSpawned/Died,
  OnWorldPre/PostUpdate, OnMagicNumbersAndWorldSeedInitialized, OnModSettingsChanged
  (MOD-API.md:68-70). Entity API: EntityGetWithTag/InRadius/Transform/FirstComponent,
  GameGetFrameNum, **BiomeMapGetName** (MOD-API.md:79-87). GUI overlay: GuiCreate/StartFrame/
  Text/GetScreenDimensions/Destroy with the per-frame paint rule (MOD-API.md:108-130).
- Sandbox: `io/os/package/debug/ffi` stripped unless `request_no_api_restrictions="1"` +
  sandbox off (MOD-API.md:89-101). Per-save mod flags in `mod_config.xml`, named presets,
  install/remove/enable/disable pipeline (MOD-KIT.md:14-24; README.md:39).
- Noita's own modding model is **Lua + XML as an entity-component system**: entities carry
  components (multiple, inheritable, with children), `LuaComponent` runs scripts per frame
  (`script_source_file`, `execute_every_n_frame`), polymorph/status effects and custom
  materials are data-driven, and there's precedent tooling (Component Explorer,
  modworkshop.net/mod/39637; noita.wiki.gg/wiki/Modding).
- **The live Lua bridge exists in history**: "The Opt-In Live Lua Bridge" (poc/lua tip
  c310f3b — console/REPL/hot-reload direction), lua_test 53 checks off-state (byte-identical
  proof) / 78 on-state including four safety cases; M4 (live poll test) "waits on display
  coordination" (QUEUE.md:114-116). The branch is gone but the commit is recoverable from the
  object DB. MOD-KIT.md scopes the whole kit (live bridge + wak workbench + mod CLI story).
- **The wak workbench exists in history too**: noitaforge-wak CLI (list/info/extract/stats,
  7/7 harness) + the previewer model layer (1,225 sprite defs, 3,282 live clips, 6/6 model
  tests) built on poc/wak (QUEUE.md:116-119); commits 225888f (model layer), 9eee7c8
  (preview window), 035fa8f (frame-origin clamp), 5f690c0 (harness) are reachable — but **no
  wak files are tracked on main**. Queue remainder: wak ref-audit verb, wak.swift/wakmodel.swift
  parser unification, mod-CLI game-closed refusal hardening, previewer visual pass
  (QUEUE.md:120-121).

### The key insight: the runtime is ours

On Windows/Wine, a mod's Lua is sandboxed inside the game's own process. Here, the guest
bridges into **host LuaJIT** and the bridge already injects globals into every state
(MOD-API.md:14-19) — so **any host service is one openlib path away**. The recompile turns
"what can a mod reach" from "whatever Noita's Lua exposes" into "whatever we write":

| Host service | What it unlocks | Precedent |
| --- | --- | --- |
| Scoped file I/O (journal saves, dialogue state, with sandbox ON) | Persistence without `request_no_api_restrictions` | The single-writer helper for Mod Settings (pr-body-pass58.md:6) |
| HTTP/fetch (host URLSession) | AI dialogue, web content, update feeds | The LLM bridge pitch (P5.1); cloudfetch's network code |
| JSON encode/decode | Data-driven dialogue/quest/content files | Host LuaJIT has no cjson — a small C helper or the bridge |
| Calling lifted game functions directly | Mods that poke engine internals (debugger tools, Component-Explorer-style inspectors) | The engine's F_ table + regsum infrastructure |
| WAK access from Lua | Custom sprites/animations in gameplay mods | The wak model layer (recoverable, QUEUE.md:116-119) |
| Hot reload + REPL | The mod dev loop (edit → reload → see it) | The live Lua bridge (c310f3b, recoverable) |
| Telemetry sinks beyond the fps line | Structured mod → app channels (the AI Dungeon Master reads them) | `noitaforge_telemetry` (MOD-API.md:26-32) |

### The survival RPG mod, mapped

| RPG feature | Stock Lua + XML reaches it? | How | Needs a host binding? |
| --- | --- | --- | --- |
| **Dialogue / NPCs** | Mostly yes | NPC entities + LuaComponent state machines; dialogue trees as XML/Lua tables; GUI overlay boxes via GuiText (the fps_counter per-frame paint pattern, MOD-API.md:115-130); choices mutate entities/save values | Yes for **AI-driven dialogue** (P5.1-P5.2) and for scoped saves with sandbox on |
| **Crafting** | Yes | Item recipes as XML entity definitions + polymorph/status effects (noita.wiki.gg wiki: polymorph_target, custom materials.xml); inventory checks via EntityGetWithTag; crafting-station entities with component logic | No — stock ECS covers it |
| **Melee** | Yes | Physics items + swing components (Noita's sword-like items), hit detection via EntityGetInRadius + damage components; the pixel physics makes swings feel native | No |
| **Discovery** | Mostly yes | BiomeMapGetName for the journal (MOD-API.md:86), map-marker entities, exploration tracking in Lua, journal UI via the overlay | Yes for a persistent journal across runs (scoped file I/O) and for map rendering at scale (host-side draw is optional) |
| **Progression / quests** | Yes | State machines + save values (ModSettings / per-save isolation via the save root — SAVE-SYSTEM.md's per-slot model) | Optional: structured telemetry sinks for a quest tracker UI |

Verdict on the split: **the RPG mod is ~80% stock Lua+XML** — Noita's ECS was built for it —
and the host services are what make it *better*: AI dialogue (section 5), a persistent journal
(sandbox-safe file I/O), custom art through the wak lane, and a hot-reload dev loop instead of
restart-per-save.

### Pitches

| ID | Pitch | What | Why now | Effort | Fit | Verdict |
| --- | --- | --- | --- | --- | --- | --- |
| P4.1 | **Revive the live Lua bridge** | Recover c310f3b from the object DB; land the opt-in bridge; finish M4 (live poll test) which "waits on display coordination" (QUEUE.md:114-116) | It's the dev-loop keystone for the RPG mod and every AI pitch; the safety cases (four of them) are already written and green | M | "Opt-in" + the sandbox-safe precedent (pr-body-pass58.md:6) keep the culture; lua_test's 53/78 checks are the parity story | **ship-now** |
| P4.2 | **Host services surface v1** | Scoped file I/O + HTTP + JSON as `noitaforge_*` globals on the bridge's openlib paths (the telemetry/exit pattern, MOD-API.md:14-19) | The single highest-leverage platform move: it unblocks P5.x, the journal, and mod-side networking | M | Every service is one openlib path; the bridge already injects into every state | **next** (the keystone of sections 4-5-7) |
| P4.3 | Mod template + `make-mod` verb | A scaffolded template mod (init.lua + mod.xml + a dialogue/journal skeleton) installed via the existing pipeline | The RPG mod needs a starting point; the install/flag machinery exists (MOD-KIT.md:14-24) | S | mod verb + presets; the template is the reference pattern the in-tree mods already are (MOD-API.md:159-163) | **ship-now** |
| P4.4 | Re-land the wak workbench | Cherry-pick 225888f..5f690c0; finish the queue remainder (ref-audit verb, parser unification, visual pass) | Custom art is the RPG mod's biggest visual need; the model layer + preview window exist in history | M | The previewer model layer is tested (6/6 model tests, QUEUE.md:116-119); the CLI is 7/7 | **next** |
| P4.5 | WAK access from Lua | A host service exposing sprite/animation handles to mods (after P4.4) | Gameplay mods that ship custom art | M | The model layer is the API surface already | **someday** |
| P4.6 | **The RPG kit** (flagship vertical slice) | Dialogue system + journal + crafting bench + melee companion piece, built on P4.1-P4.3 — shipped as an example mod *and* the owner's survival RPG's skeleton | The owner's stated joy; it exercises every platform pitch and proves the modding story end to end | L | The 80%-stock mapping above says it's reachable; the kit doubles as documentation | **next** (the flagship — see section 8) |
| P4.7 | Hot reload + mod REPL | Edit → reload → see it, via the live bridge (P4.1) | The dev loop for a large RPG mod is otherwise restart-per-save | M | c310f3b is the starting point; the four safety cases gate it | **next** (rides P4.1) |
| P4.8 | Component inspector | A Component-Explorer-style entity/component browser (modworkshop precedent) — as an in-game mod and/or a Setup-app card reading the entity API | Modders of an RPG mod live in the component tree | M | The entity API + lifted-function access make it cheap host-side | **someday** |
| P4.9 | Mod packaging/publishing | A curated mod index or publish flow; the Workshop bridge already downloads Workshop mods (README.md:37) | The mod scene is the game's lifeblood; NoitaForge can index it | M | Workshop queries are bridged (ENGINE-SURVEY.md:198) | **someday** |
| P4.10 | Mod-CLI game-closed hardening | The queue remainder (QUEUE.md:120-121) | Small correctness item on the install path the RPG mod uses | S | mod.swift is native + parity-proven (63/63, QUEUE.md:109-111) | **next** |

---

## 5. AI integration

### Culture check (stated explicitly)

AI-generated content is **not derived from `noita.exe`** — the legal line (APP-VISION.md:19-23)
bars derived-from-game-asset redistribution (lifted C, chunk objects, the linked runtime), not
original content. So AI-generated sprites, dialogue lines and quest text can ship **inside
mods** freely, and the no-derived rule stays intact. (Same logic as the FMOD dylib pitch:
third-party originals, not derivations.)

### Pitches

| ID | Pitch | What | Why now | Effort | Fit | Verdict |
| --- | --- | --- | --- | --- | --- | --- |
| P5.1 | **LLM bridge as a first-class host service** | `noitaforge_ai.ask(prompt, context, opts)` on the bridge: Lua → host → HTTP (URLSession), async via the callback queue (no frame blocking), response cache, offline fallback | The recompile is what makes it cheap — the host-services surface (P4.2) is the only prerequisite; this is the service every dynamic-content pitch rides | M | One openlib path + an async callback pattern; the telemetry precedent shows the injection mechanics | **next** (keystone of this section) |
| P5.2 | Dynamic NPC dialogue | The RPG mod's dialogue trees with LLM-generated lines under persona prompts, cached per (persona, context); offline = the pre-generated pool | The owner's RPG mod wants "dialogue/NPCs"; this is the wow factor and the honest demo of P5.1 | M | Dialogue data is XML/Lua tables (section 4 map); the cache keeps cost/latency bounded | **next** (rides P4.6 + P5.1) |
| P5.3 | AI Dungeon Master | A service that reads run telemetry (`noitaforge_telemetry` + save state + the bench store) and narrates/suggests — "what did this run teach you?" | The telemetry channel exists (MOD-API.md:26-32); the save tree + bench store are structured | M | Read-only consumers — zero risk to the game | **someday** |
| P5.4 | AI-generated content artifacts | Quests/items/spell parts generated as XML/Lua artifacts, human-curated before shipping | Content velocity for the RPG mod and for example content | M | Generated files are mod-shipped originals (culture check above) | **someday** |
| P5.5 | Asset generation → the wak pipeline | AI sprite/texture generation feeding the wak workbench (P4.4) and the previewer | Custom art for the RPG mod without hand-drawing every sprite | M | The model layer (1,225 sprite defs parsed) is the ingestion path | **someday** (after P4.4) |
| P5.6 | Local models (MLX) | An on-device small model for offline dialogue (Apple Silicon MLX/NPU) | Offline honesty — the app's culture prefers logged fallbacks to silent failure | M-L | The app is macOS 26+/ARM64 already; MLX is a Swift dependency | **someday** |
| P5.7 | Dev-time AI (the meta point) | Already real: this repo's history is agent-built (the commit log is the evidence) — the docs/audit/tranche culture *is* AI integration | States the obvious, worth writing down: the platform's own dev loop is AI-assisted by design | — | COMMIT_STYLE + the queue culture | **ship-now** (it's a statement, not work) |

Decision noted: the LLM bridge is designed as **host-side HTTP with caching + offline
fallback**, not an external process the app spawns — the host LuaJIT already runs in-process,
so a service is cheaper than a subprocess, and the fallback matches the app's honest-degradation
culture (DEVELOPMENT.md:321-323).

---

## 6. Graphics quality

### The honest ceiling

The guest renderer is lifted GL-era code; Metal is a **translated shim** over it (README.md:37;
METAL-POC.md). The game draws through the opengl32 bridge (every GL name the game's loader
resolves, ENGINE-SURVEY.md opengl32 section) into the FBO post-chain (METAL-POC.md "In-world
rendering reaches the FBO post-chain"). New *render paths* require the guest to call them; the
host levers that don't need the guest are **post-chain, present and windowing**. Anything below
respecting that line is reachable; anything past it is a renderer replacement (P6.8).

### Pitches

| ID | Pitch | What | Why now | Effort | Fit | Verdict |
| --- | --- | --- | --- | --- | --- | --- |
| P6.1 | **The letterbox fix** | Run the designed discriminator (d8d1908 instrumentation; LETTERBOX-1117-DESIGN.md) and close the 1117 asymmetry (top bar ~145 px at 1728×1117) | The last open visual defect; the guest-side anchor finding (AUDIO-PASS-65:92-97) says the bridge is faithful — the discriminator finishes the story | S (owner run + small fix) | The trace instrumentation is committed; the design doc scopes the discriminator | **ship-now** (= P2.9; one work item, two sections) |
| P6.2 | Host post-FX chain | Bloom/DOF/vignette as Metal compute passes between the game's FBO output and present | The post-chain is where the game's own effects live — a host pass is additive, no guest changes; the Metal shim makes compute passes cheap | M | glmetal.m + the FBO chain are ours; the defect ledger is open anyway | **next** |
| P6.3 | FSR-style upscaler/sharpener | A host sharpening/upscaling pass — distinct from the supersampling dead end (SSAA raised internal_size and changed nothing; FSR keeps internal resolution and recovers sharpness) | CPU-bound frames make low internal resolution attractive; the upscale cost is GPU-side and nearly free | M | The present path is host-side; internal_size already parameterises the trade (QUEUE.md:24) | **next** |
| P6.4 | HiDPI/Retina present handling | Retina-aware present + window scaling polish (the letterbox work overlaps) | The game renders at fixed internal resolution; windows scale — users on Retina see it | M | Windowing is the bridge's job (runtime/sdl2.c) | **next** |
| P6.5 | CVDisplayLink pacing watch | The `late` pacing runs on an API deprecated in macOS 15 (sdl2.c:781); retry-on-failed-start exists (PLAN5.md:158); cont66 recorded the -6661 create-failure → dead-link hang path (cont66.md:82-87); track the SDL migration | A future macOS could drop the API; the caveat should be a known item, not a surprise | S | The pacing machinery is documented (PLAN5.md:140-158) | **someday** (watch item) |
| P6.6 | Metal/GL quality parity audit | Burn the METAL-POC defect ledger with Metal now the **default** (settings_resolver.swift:108; README.md:112-114) | The default flipped — the ledger's priority flipped with it | M | The ledger is the worklist; the gate guards parity | **next** |
| P6.7 | Compute-shader garnish | Host-side pixel-adjacent effects (fire/smoke/aurora overlays) as compute passes | Garnish on top of the pixel sim; the sim stays the star | M-L | The post-FX chain (P6.2) is the substrate | **someday** |
| P6.8 | A true next-gen renderer | Replace the lifted GL renderer with a native one — the "Noita 2 direction" item; related to APP-VISION.md:66-67's parked emulator/JIT architecture note | The ceiling is the ceiling; this is the only way past it | XL | Multi-year; the recompile's value is that the runtime is ours to extend | **someday** |

Honesty note (for the record): the pixel physics sim is the game's soul and stays lifted —
host effects garnish it, they don't replace it. P6.2-P6.4 are the reachable quality wins;
P6.8 is the strategic one.

---

## 7. Multiplayer + other big swings

### The MP landscape (web-researched)

- **Noita Together** (github.com/Noita-Together/noita-together): lobbies up to 30 players,
  trading wands/spells/items, "everyone in different dimensions yet you can still see other
  players and somewhat interact" — semi-synced, Lua-mod based.
- **evaisa.mp** (github.com/EvaisaDev/evaisa.mp): "a multiplayer gamemode framework for Noita
  using SteamAPI — implements several of Steam's networking/matchmaking APIs and provides a
  user interface for lobbies, chat" — the SteamP2P route.
- **quant.ew + ewext** (janus-split-screen.org): a Lua mod with a **native extension (ewext)**
  talking over TCP to a proxy — true world sync (terrain, physics, enemies) for up to 250
  players. The native-extension pattern is exactly what our host bridge provides natively.
- **"The Real Multiplayer Mod"** + a 2024 Reddit build: projectiles, enemies and worlds
  synced — true-sync MP exists and works.

### What the recompile enables

- The guest's winsock is an **offline stub today**: WSAStartup fails WSASYSNOTREADY and a real
  call would exit(4) (ENGINE-SURVEY.md:133-141); the survey already lists "bind ws2_32 ordinal
  aliases to the existing fail handlers" as a small item (ENGINE-SURVEY.md:280). Bridging
  ws2_32 to host BSD sockets wakes the game's dormant online code.
- Host-service sockets (`noitaforge_net` on the P4.2 bridge) need **no guest changes at all** —
  an MP mod talks to the host, exactly like the ewext pattern.
- **SteamNetworking/lobbies** ride the dylib already dlopened (P1.1 makes it always present):
  evaisa.mp-style matchmaking is a vtable-surface extension of runtime/steam.c.
- **Determinism story**: seeded worlds + the ratcheted start set (100,214 functions, stubbed 0,
  QUEUE.md:41-43) mean per-seed deterministic simulation; MP is then entity-delta sync — the
  proxy pattern the 250-player mod proves.

### Pitches

| ID | Pitch | What | Why now | Effort | Fit | Verdict |
| --- | --- | --- | --- | --- | --- | --- |
| P7.1 | **ws2_32 bridge** | Bind the guest's winsock to host BSD sockets (start with the survey's ordinal-alias item, then real WSA calls) | Wakes dormant online code; unblocks stock and mod-side sockets; it's a surveyed, scoped job | S-M | runtime/ has the HLE pattern; the survey scoped it (ENGINE-SURVEY.md:280) | **next** |
| P7.2 | Host net service | `noitaforge_net` (connect/send/recv/poll) on the bridge — the ewext-equivalent, native | MP mods get sockets without native extensions | M | The P4.2 services surface; the telemetry precedent | **next** (rides P4.2) |
| P7.3 | Co-op survival-RPG server | The flagship MP fit: the RPG kit (P4.6) + a proxy server (quant.ew pattern) + Together-style lobby — co-op crafting/base-building in a synced world | The owner's RPG mod has an MP heart; the pieces all exist as patterns | L | Determinism + host services + the dylib all point here | **someday** (the RPG kit lands first) |
| P7.4 | SteamNetworking/lobbies via the dylib | evaisa.mp compatibility: bridge the SteamNetworkingSockets surface for lobby/matchmaking mods | MP mod authors get Steam matchmaking for free once the dylib always ships | M | runtime/steam.c's vtable-thunk machinery (steam.c:175+) is the pattern | **someday** |
| P7.5 | Achievements end-to-end | (= P1.5) | The last unconfirmed Steam claim | S | Userstats bridged (DEVELOPMENT.md:115-116) | **next — LANDED 2026-12-16** |
| P7.6 | Steam leaderboards | Userstats leaderboards: seed scores, bench-run records (the bench store is already structured), RPG-mod milestones | The stats interface is bridged; the data models exist | S-M | benchrun records + save state are the inputs | **someday** |
| P7.7 | Developer ID + notarization | (= P3.4) | The long-term signing path (DEVELOPMENT.md:193-194) | M | The stable-identity machinery is the dry run | **next** |
| P7.8 | Game Center | Local leaderboards/achievements outside Steam | Steam covers it for the target audience | S | Redundant | **skip** |
| P7.9 | Catalyst/iPad | A iPad face for the app (the game runtime streams data/ + needs the game dir — a stretch) | SwiftUI glass app exists; iPad users exist | L | The runtime's file-dependency is the blocker | **someday** |
| P7.10 | **The positioning statement** | Adopt: "NoitaForge = the platform that keeps Noita alive and moddable while Noita 2 arrives" — in README + APP-VISION | Web-checked: the sequel is unveiled in preview coverage ("Noita 2: Elemental Chaos", toxigon; "officially announced" per McQueeb, ~late 2025) but Nolla's cadence is famously slow and the community still lives in Noita (Epilogue 2 update; "zero proof/confirmation" threads) — the platform framing holds either way | S | It's the thesis this whole doc serves | **ship-now** (a statement) |
| P7.11 | Cross-platform (the long shot) | APP-VISION.md:66-67's parked note: a runtime x86 emulator/JIT would let a shipped binary load user assets with no local build — the Linux/Windows door | Multi-year, parked, not planned — but the recompile is the first step through it | XL | The lift pipeline already IS the x86→ARM story | **someday** |

---

## 8. Prioritisation

### The matrix (every pitch)

Joy = owner delight; Effort = S/M/L/XL; Fit = foundation fit (how much existing machinery it
rides). Verdicts as above.

| ID | Pitch | Joy | Effort | Fit | Verdict |
| --- | --- | --- | --- | --- | --- |
| P1.1 | Vendor libsteam_api.dylib in the DMG | H | S | H | ship-now |
| P1.2 | Mirror auto-download (refresh path) | M | S-M | H | next |
| P1.3 | Steam.app's dylib | — | — | — | skip (doesn't exist) |
| P1.4 | Dylib-free route extension (CDP/web) | M | M | M | someday |
| P1.5 | Achievements end-to-end | M | S | H | next — LANDED 2026-12-16 |
| P1.6 | GOG/Galaxy parity | — | — | — | skip (fine) |
| P2.1 | Bench-store wiring (measurement lane) | H | S | H | ship-now |
| P2.2 | Ship the PGO decision | M | M | H | next |
| P2.3 | Lifted-audio CPU mitigation (read chunk) | M | M | H | next |
| P2.4 | Lifter hot-path follow-ups | M | M-L | M | someday |
| P2.5 | Jungle re-eval lane | M | M | H | next |
| P2.6 | Metal pipeline caching + staging item 4 | M | M | M | someday |
| P2.7 | Thread affinity/pinning | L | S-M | M | someday |
| P2.8 | Audio auto-policy | M | S | H | someday |
| P2.9 | Letterbox discriminator owner run | M | S | H | ship-now |
| P3.1 | In-app log viewer | M | S | H | ship-now |
| P3.2 | doctor card | M | S | H | next |
| P3.3 | Self-update flow | H | M | H | next |
| P3.4 | Developer ID + notarization | H | M | H | next |
| P3.5 | Bundle the fps counter HUD | M | S | H | next |
| P3.6 | Onboarding/error honesty surfaces | M | S-M | H | next |
| P3.7 | Save Manager UX extensions | M | M | H | someday |
| P3.8 | Backends discoverability polish | L | S | H | ship-now |
| P3.9 | Launcher/menu-bar polish | — | — | — | skip |
| P3.10 | Mod project wizard | M | S-M | H | next |
| P4.1 | Revive the live Lua bridge | H | M | H | ship-now |
| P4.2 | Host services surface v1 (file/HTTP/JSON) | H | M | H | next |
| P4.3 | Mod template + make-mod verb | M | S | H | ship-now |
| P4.4 | Re-land the wak workbench | H | M | H | next |
| P4.5 | WAK access from Lua | M | M | M | someday |
| P4.6 | **The RPG kit (flagship vertical slice)** | **H** | L | H | **next (flagship)** |
| P4.7 | Hot reload + mod REPL | H | M | H | next |
| P4.8 | Component inspector | M | M | M | someday |
| P4.9 | Mod packaging/publishing | M | M | M | someday |
| P4.10 | Mod-CLI game-closed hardening | L | S | H | next |
| P5.1 | LLM bridge host service | H | M | H | next |
| P5.2 | Dynamic NPC dialogue | H | M | H | next |
| P5.3 | AI Dungeon Master | M | M | H | someday |
| P5.4 | AI-generated content artifacts | M | M | H | someday |
| P5.5 | Asset generation → wak pipeline | M | M | M | someday |
| P5.6 | Local models (MLX) | M | M-L | M | someday |
| P5.7 | Dev-time AI (statement) | — | — | — | ship-now (statement) |
| P6.1 | The letterbox fix | M | S | H | ship-now |
| P6.2 | Host post-FX chain | M | M | H | next |
| P6.3 | FSR-style upscaler | M | M | H | next |
| P6.4 | HiDPI/Retina present handling | M | M | H | next |
| P6.5 | CVDisplayLink pacing watch | L | S | M | someday |
| P6.6 | Metal/GL parity audit (ledger burn) | M | M | H | next |
| P6.7 | Compute-shader garnish | M | M-L | M | someday |
| P6.8 | True next-gen renderer | H | XL | M | someday |
| P7.1 | ws2_32 bridge | M | S-M | H | next |
| P7.2 | Host net service | M | M | H | next |
| P7.3 | Co-op survival-RPG server | H | L | H | someday |
| P7.4 | SteamNetworking/lobbies | M | M | H | someday |
| P7.5 | Achievements end-to-end (=P1.5) | M | S | H | next |
| P7.6 | Steam leaderboards | M | S-M | H | someday |
| P7.7 | Developer ID + notarization (=P3.4) | H | M | H | next |
| P7.8 | Game Center | — | — | — | skip |
| P7.9 | Catalyst/iPad | L | L | M | someday |
| P7.10 | The positioning statement | M | S | H | ship-now |
| P7.11 | Cross-platform long shot | M | XL | M | someday |

### The recommended next 3 tranches

**Tranche 1 — Zero-download Steam + quick wins (P1.1, P1.2, P1.5, P3.1, P3.8, P7.10).**
Vendor the 419 KB dylib with the wizard's validation contract as the acceptance test; keep the
mirror auto-download as the refresh path; confirm achievements end to end; ship the log viewer
and the Backends hint; adopt the positioning statement. Reasoning: it is the owner's ask #1,
it is small, it is license-clean, and it completes the "good installation" story (ask #3) —
after this, a clean machine gets every Steam feature with zero account, zero download, zero
clicks. The quick wins ride along at near-zero cost.

**Tranche 2 — The measurement lane + perf decisions (P2.1 → P2.2, P2.3, P2.5; P2.9 owner run).**
Wire bench_store into the bench verb first — every perf claim after that is provable instead of
remembered. Then the ship-PGO decision (the -6.8% becomes a live-game-verified knob), the
lifted-audio CPU mitigation (the 256→512/1024 read-chunk tradeoff, measured against the
≈106%/≈21% baseline), and the jungle re-eval lane when a display session exists; the letterbox
discriminator owner run closes the last visual item. Reasoning: ask #2 (performance) without
the measurement lane is opinion; with it, it's the repo's native grammar (parity-proven,
benchmarked, honestly labelled).

**Tranche 3 — The RPG-mod platform revival (P4.1, P4.2, P4.3, then the P4.6 vertical slice;
P5.1 designed alongside).**
Revive the live Lua bridge (c310f3b is recoverable, the safety cases are written), land the
host-services surface v1 (scoped file I/O, HTTP, JSON), scaffold the mod template, and build
the RPG kit's first vertical slice — dialogue + journal + crafting on stock Lua+XML, with the
host services for the journal's persistence and (next tranche) the AI dialogue. Reasoning:
this is the owner's stated joy (asks #4/#5) **and** the keystone that motivates everything
else — the services surface unblocks AI (section 5), mod-side networking (P7.2) and the MP
story (P7.3); the wak re-land (P4.4) follows as the art pipeline. The survival RPG mod is the
flagship: it is simultaneously the modding-platform proof, the AI demo, and the reason the
platform work exists.

**Cross-cutting theme (the one-line version):** the recompile made the runtime ours — every
pitch above is a way of spending that. The host-services surface (P4.2) is the hinge: file,
HTTP, JSON, sockets, WAK, AI — each is one openlib path from a mod's Lua state, and together
they turn NoitaForge from "a port" into "the platform Noita's modders (and the owner's RPG)
were always missing."
