# Pass 57: Mod Settings engines surface (B3 fallback complete)

`poc/engine-settings` at `e9ad9c9` plus this lane's commits. Implements the
[Pass 55](AUDIO-PASS-55-DIAGNOSIS-AND-IN-GAME-SETTINGS.md#3-visible-and-selectable-inside-noita)
tier 2 fallback and the [Pass 56](AUDIO-PASS-56-NATIVE-TABS-AND-AUDIO-PROBES.md)
section 1.4/1.5 single-writer contract: Options > Mod Settings > NoitaForge >
Engines after the native-tab route proved NO-GO at cap. Handoff from Ember-A
(b3-handoff.tar.gz, base e9ad9c9) applied and finished; not rebuilt from spec.

## What shipped

| Piece | Contract |
|---|---|
| `tools/noitaforge_engines/` (mod.xml, init.lua, settings.lua) | Audio and Graphics rows via custom ui_fn, plus a reset row. Effective (post-resolver, from the host snapshot) vs Saved (settings file) always shown distinctly. FMOD row disabled with probe reason when unavailable; env overrides lock the row. "Saved. Quit and relaunch Noita. Applies next launch; quit Noita first." No hot swap. |
| `runtime/lua51.c` bindings | `noitaforge_engines([refresh])` returns the shared engine_settings snapshot (same source as the window title) plus saved values parsed with NFSettings last-valid-wins semantics and a cached FMOD probe. `noitaforge_request_engine(key, value)` validates the four combinations (plus `default` = remove key), revalidates the FMOD probe on FMOD selection, then execs only the fixed helper. Lua never writes files. Snapshot logs to stderr on change only (`[engines] ...`). |
| `tools/engines_write.c` (built by build_setup_gui.sh beside fmodprobe) | Single writer. Allowlist `NOITAFORGE_AUDIO=native\|fmod`, `NOITAFORGE_GL=gl\|metal`, or `default` (remove key). Preserves unrelated lines verbatim, removes prior lines for the written key (re-read is last-valid-wins), flock on `<settings>.lock`, tmp file + fsync + atomic rename in the same directory, parent dirs created. Exit 2 validation, 3 io. |
| Origin conveyance (main.c, fmod.c, launcher.swift, noitaforge.sh) | Resolvers collapse saved/default/env into the backend env vars; they now also convey the origin privately (`NOITAFORGE_GL_SOURCE`, `NOITAFORGE_AUDIO_SOFT=native\|fallback`) so the status model distinguishes saved from environment. Without this, saved Metal read as env-locked in both UI and title. The sdl2 title gate also required `published` in its timed check, or the readout never appeared without FPS/framelog on (packaged default). |
| `tools/package_app.sh` | Ships engines_write+fmodprobe in bundled pipelines and beside the game binary in local bundles (exe-dir lookup). Installs the mod into the game mods dir and enables it in that install's save, local bundles only (setup-app bundles have no install on the packaging machine; the mod rides in the bundled pipeline tools/). |

Registration note: the mod only appears in the Mod Settings list when
settings.lua mirrors the bundled example mod's exact shape (plain dofile,
global mod_settings table, mod_settings_version, scoped real settings with
values lists, example ModSettingsUpdate/GetCount/Gui tail order). Narrower
variants loaded and ran (snapshot fired) but never registered in live bisect
(local table, all-not_setting rows, reordered tail, missing title row,
missing values/scope each failed alone). The engine rows are therefore real
registered settings (defaults native/gl, RESTART scope) whose ui_fn ignores
the stored ModSetting values; the settings file via engines_write remains
the only launch truth. Listed as an observed contract, mechanism in game
C++ not established.

## Live acceptance matrix (this worktree, cloned game, scratch HOME)

Cloned Steam install into scratch, fmod.dll md5 `1008e387...` identical
before/after every launch. Selections made by real mouse clicks (CGEvent)
in Options > Mod Settings; relaunches via tools/noitaforge.sh run (raw
resolver) unless noted. FMOD pin: coordinator path
(NoitaForge/build/fmod_api/lib) did not exist on this machine; used
noitaforge-engine/build/fmod_api/lib (fmodprobe ok, 00020123) read-only.

| Case | UI (effective / saved) | Title + log effective | Verdict |
|---|---|---|---|
| Select in-game: Switch to FMOD, Switch to Metal from defaults | Native(default)/default, OpenGL(default)/default, buttons change saved live | request lines `audio=fmod`, `graphics=metal`; settings file written by helper only | Pass |
| Relaunch saved FMOD+Metal | FMOD (saved choice) / Saved: FMOD; Metal (saved choice) / Saved: Metal | `A:FMOD(saved) G:METAL(saved)`; launch lines effective=fmod/metal source=saved | Pass |
| In-game Reset saved engines | rows returned to Saved: default after relaunch | `A:NATIVE(default) G:GL(default)`; launch lines default | Pass |
| Probe absent (pin /nonexistent), saved FMOD | Native (fallback) / Saved: FMOD; FMOD unavailable reason on own line; Re-check + Switch to Native visible | `A:NATIVE(fallback) G:GL(default)`; launcher "FMOD unavailable... Using Native (source=saved)"; clean exit rc=0, game at menu audible-native path | Pass |
| In-game recovery: Switch to Native (fallback state) | Saved becomes Native next frame | helper writes NOITAFORGE_AUDIO=native | Pass |
| Env override (env fmod+gl over saved native+metal) | FMOD (environment override) / Saved: Native, locked; OpenGL (environment override) / Saved: Metal, locked; no switch buttons | `A:FMOD(env) G:GL(env)`; launch lines source=environment | Pass |
| Packaged bundle (local, --no-build) | launcher resolves real saved fmod+metal: FMOD probe fails in bundle context | `A:NATIVE(fallback) G:METAL(saved)` without FPS env; bundle log launch lines match; zero libfmod* in artifact, engines_write+fmodprobe beside game binary | Pass |

Every launch exited rc=0; no process left running. Helper CLI tested
separately: fresh-profile parent creation, unrelated/comment/short lines
preserved, bogus/duplicate target lines removed, reset removes key,
bad key/value exit 2.

## Gates (this worktree, stock game as source; see harness notes)

- `./build/engine build`: functions 100214 (stubbed 0).
- `nativetest gated`: 39 passed, 0 failed.
- `nativetest banks`: 78 passed, 0 failed.
- `banktest err=0` (30247-line TSV).
- Runtime files bench-linked to audio (fmod_native.c, fmodbank.c, fsb5.c,
  stb_vorbis.c) untouched, so catalogue parity is by construction.

## Harness notes for the coordinator

- During gates, banktest was first invoked with the game fmod.dll as its
  OUTFILE argument (its signature is BANKDIR OUTFILE), truncating the stock
  install's fmod.dll to TSV. Restored byte-identical from the Steam depot
  copy (md5 `1008e387f52b506a59d4fd3eec375323`, PE32, 1544704 bytes) and
  re-verified before any further launch; clone md5 matched throughout.
  Re-running banktest correctly then gave err=0. No other file was touched.
- Bundle test used a HOME override; the Swift launcher reads settings via
  NSHomeDirectory (real home) while the runtime maps save/AppData from
  $HOME, so bundle-smoke saved values came from the real user settings
  file. That mismatch is a test-harness artifact of overriding HOME, noted
  here so the bundle evidence above is not misread.
- Known cosmetic limits: very long labels clip at the scroll panel edge in
  the locked/unavailable branches (reason now on its own line; tail of the
  locked text can still clip). Probe runs synchronously in the snapshot
  binding (cached per launch, revalidated on FMOD selection and on
  explicit Re-check); no async probe thread.
- Graphics cursor/clipping (parked) untouched; Metal rendering shifts
  content up on screen while input coordinates stay in the GL layout.
  Matrix clicks under Metal needed the GL-layout coordinates.

## PR review fixes (Astra PR #1, on poc/engine-settings rebased to 4ab53fd)

- **H2 linker:** `tools/check.sh` sdltest and luatest link lists now include
  `runtime/engine_settings.c`. Exact compile lines rerun to scratch:
  sdltest rc=0 (87 ok), luatest rc=0 (84 ok + jit lines).
- **H3 wizard install:** `stepInstall` now copies fmodprobe+engines_write
  into the installed app (pipeline BUILD/native and MacOS/) and dies with
  the build_setup_gui hint if missing, and deploys the engines mod into
  the game with opt-out preserved (explicitly disabled stays disabled;
  absent save gets a first-install mod_config.xml, not a silent skip).
  package_app's local path likewise preserves disabled and reports a
  missing save loudly instead of skipping. Fresh-HOME matrix (setup-app
  bundle, NI wizard, pristine clone, no FMOD pin/pipeline env at launch):
  installed app launches standalone, rows present, FMOD row disabled with
  "missing libfmod.dylib" reason, Switch to Metal saves via the installed
  helper and relaunch shows G:METAL(saved); disabled-mod launch shows no
  settings and a wizard rerun leaves it disabled (log + file verified).
  Wizard and launcher now honor an inherited $HOME (normal launches
  unaffected), which is what makes the fresh-HOME test isolable.
- **H4 trusted context:** writes and probe-refresh require the exact
  lua_State that registered from this mod's settings.lua chunk (host
  debug-API source check; registration itself rejected from other
  chunks). Other mods' calls are rejected and logged. Verified live with
  a scratch probe mod: request, registration, and refresh all rejected
  ("untrusted settings context"), settings file unchanged, snapshot
  reads unaffected. The cwd-relative `build/native` helper fallback is
  removed (exe-relative and pipeline locations only). Helper exec is
  bounded at 5s with poll drain, SIGKILL on expiry, and waitpid failure
  is never success; verified with a hanging fake writer (bounded
  `writer failed rc=-2`, settings intact, menu responsive).
- **MEDIUM 1 shared lock:** Setup backend writes now exec the same
  engines_write helper (one key per call, 5s bounded) instead of the
  two-key NFSettings.write snapshot rewrite; helper unavailable fails
  closed into the existing writeFailed UI. engines_write hardened: only
  ENOENT means empty (other open/read errors abort before replacing,
  original untouched verified), truncated paths rejected up front and
  per-buffer, exclusive O_EXCL temp with retry suffixes. Parallel
  different-key writes (20 rounds) both survive. Pending state is
  per-key in engine_settings.c and `default` clears its slot after the
  helper removes the key.
- **MEDIUM 2 probe/status consistency:** noitaforge.sh candidate dirs are
  a quoted bash array; the architecture-only acceptance branch is gone,
  so a missing probe helper fails closed with "probe helper unavailable"
  everywhere (raw script, launcher/shared probe, in-game snapshot).
  Status readiness is per-backend (UNKNOWN(pending) in title/snapshot
  until each selector resolves, never a guessed STUB), and source is
  preserved separately from fallback reason: snapshot `*_source` is pure
  origin, `*_fallback` carries the reason, title shows the source word.
  A failed forced-Metal request therefore keeps source=env and the row
  stays locked; saved-FMOD fallback reads source=saved with the reason
  in the fallback field (verified in the bundle smoke:
  `A:NATIVE(fallback)` pre-fix title became source-word title with the
  fallback reason in log/snapshot).

Remaining: synchronous probe in the snapshot binding stays (cached,
revalidated on selection/refresh, now bounded); pause-menu Mod Settings
not separately exercised (same settings state as main menu by game
construction); Setup GUI (SwiftUI) write path compile-verified via
build_setup_gui but not GUI-driven in this unit (CLI wizard + in-game
paths exercised live); pipeline luajit.h generation fragility noted
above is pre-existing packaging behavior, unchanged.

## Re-review fixes (Astra follow-up on f9c8462)

- **BLOCKER 1 trust lifetime:** authorization is now host-owned and
  invocation-scoped. Registration (end of settings.lua) requires the
  caller chunk's real canonical path to equal the deployed mod's
  settings.lua (realpath both sides, substring matching gone) and
  captures the ModSettingsGui function identity as a registry ref.
  Writes/refresh are authorized only when that exact function is live
  on the call stack in the registered state. `lua_close` revokes
  (unref + clear) before teardown. Evidence: luatest lifecycle test
  (direct reject, register, same-state direct reject, in-callback
  authorized, close revoke, fresh-state reject, evil-copy canonical
  reject, evil-callback reject) passes; live logs show our registration,
  trustprobe direct/registration rejections, evil-copy registration
  rejection, and an evil-copy GUI click rejected from its own state.
  Main-menu authorized write and pause-menu authorized write (reset
  executed from pause Mod Settings) both verified live. Settings states
  persist for the process in this build (no close/recreate observed;
  revoke fires on lua_close, unit-tested). Residual: an exact-label
  loadstring forgery defining its own ModSettingsGui in the same state
  can register that function; canonical+identity cannot prove file
  provenance beyond the label (documented in lua51.c).
- **BLOCKER 2 wizard save preservation:** installEnginesMod creates
  mod_config.xml only on confirmed absence via O_EXCL (a file appearing
  between check and create aborts untouched); existing files are read
  as data then strictly decoded, and any read/decode failure leaves
  bytes untouched with a loud report; existing-file writes are checked
  atomic writes with no success claim on failure. Four disposable-save
  cases verified via the real wizard: absent (created enabled),
  disabled entry (preserved), invalid UTF-8 (md5 unchanged, error
  reported), read-only dir insert failure (md5 unchanged, error
  reported, no false enabled claim).
- **MINOR 1 helper deadline:** nf_run_helper keeps the 5s deadline
  through child exit (WNOHANG reap loop, SIGKILL + checked reap on
  expiry); relative helper/pipeline env overrides are rejected before
  access. Closed-output hanging fake writer verified live: bounded
  rc=-2, settings intact, menu responsive.
- **MINOR 2 retests:** pause-menu round trip driven live (above). The
  Setup GUI Backends panel was not GUI-driven: in this environment the
  Setup window sits on an inactive Space behind the frontmost app and
  synthetic clicks reach the frontmost app instead (frontmost
  activation did not hold); substitutes are the compile-verified Swift
  write path, the CLI wizard fresh-install matrix, in-game writes
  through the same helper, and the offline concurrency tests.

## Final re-check fixes (Astra follow-up on 005ab04)

- **H4 registration authority (host-owned anchor):** registration is no
  longer callback-self-asserted. The bridge's luaL_loadbuffer(x)
  wrappers record an anchor only when the host loads a chunk whose
  canonical name equals the deployed settings.lua path AND whose bytes
  equal the deployed file on disk; the anchor is that chunk function's
  registry identity. `noitaforge_engines_trust` (still called at the end
  of the deployed settings.lua) now requires the calling frame to BE
  the anchored chunk function, in the anchored state, in addition to
  the canonical-path check and the ModSettingsGui capture. A forged
  exact-label loadstring chunk, an evil copy in another mod dir, a
  dofile re-execution elsewhere, and direct calls from any other chunk
  all fail registration; authorization at write time is unchanged
  (captured ModSettingsGui identity live on the stack, lua_close
  revokes anchor and capture before teardown). Evidence: luatest trust
  lifecycle extended with the forgery case (85 ok: anchored, registered,
  direct rejected, in-callback authorized, revoke on close, fresh-state
  rejected, evil-copy rejected, forged-label registration and callback
  rejected); live logs show the anchor record, our registration,
  trustprobe and evil-copy registration rejections, evil-copy GUI
  rejection, and legitimate main-menu and pause-menu writes both
  succeeding under the anchored design. Residual trust boundary,
  stated precisely: any code executing inside the host-loaded deployed
  chunk (i.e. the deployed file itself, or code it chooses to call) is
  inside the boundary; a mod that can get the host loader to
  loadbuffer the deployed path with deployed bytes in a state it
  controls could register that state's ModSettingsGui, but that load
  is the game's own settings loading of our file, so the resulting
  callback is our deployed UI. The sandbox settings state also lacks
  loadstring in this build, closing the live forgery vector outright;
  the luatest forgery case covers the mechanism where loadstring
  exists.
- Wizard, helper-deadline and banktest items from the previous round
  stand as documented; no wizard changes were needed for this fix, so
  the four-case save matrix was not rerun (wizard binary unchanged
  since the verified matrix).
- Closing cleanup: same-state re-registration now unrefs the prior
  ModSettingsGui registry ref before capturing the new one (no ref leak
  on reload; luatest reload case asserts the old callback no longer
  authorizes while the new one does).
