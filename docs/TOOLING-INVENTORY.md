# Tooling inventory and native migration

Inventory for queue item 7 (native tooling migration, docs/QUEUE.md), under the
standing directive: no new sh scripts, Swift for user-facing tools and
harnesses, C for runtime pieces. Evidence-based from each script's header and
repo-wide filename references. The original script census and proposed order are retained below
as historical migration records; the current status is summarized first.

## Current migration status

- **Zero shell scripts remain in `tools/`** (verified 2026-12-16): every former `.sh` has a
  native Swift equivalent — dispatcher `tools/noitaforge.swift`, gate `tools/check.swift`,
  selftest `tools/selftest.swift`, build driver `tools/build.swift`, packager
  `tools/package.swift`, tap updater `tools/update_tap.swift`, dev verbs `tools/dev.swift`
  (doctor/screenshot/perfab/ab-vsync/profile/perfbench/perfprof/playprof/gui-smoke), save
  manager `tools/save.swift`, mod `tools/mod.swift`, cloud fetch `tools/cloudfetch.swift`,
  steam sync `tools/steam_sync.swift`, PGO `tools/pgo.swift`, determinism
  `tools/determinism.swift`. The census tables below are the historical record.
- **Dispatcher:** `tools/noitaforge.swift` is the Swift entry point and every route is native
  (`test` → `check.swift`, `cloud` → `steam-sync-wrapper`, `doctor`/`gui-smoke` → dev verbs,
  `run` execs the built game); no route shells out to a script any more.
- **Build:** `tools/build.swift` provides `engine`, `gui`, `innoextract`, `gsim` and
  `gsimfidelity` (the GPU-sim engine and its fidelity reference; their test harnesses are
  `poc/gpu-sim/harness.swift` and `poc/gpu-sim/fidelity.swift`, run directly or via the
  dispatcher's `gsim`/`gsimfid` verbs — each auto-builds its binary when stale).
  Removed-output builds, signatures and GUI SHA-stamp/cache behavior were checked
  against the existing outputs.
  The engine test reused vendored Capstone build files.
- **Release:** CI compiles `tools/package.swift` and `tools/update_tap.swift`. An earlier
  shell/Swift setup comparison found matching 864-entry trees and valid signatures; the bundle
  subsequently gained build-driver fallback inputs. DMG creation is CI-only on DLP-managed
  machines and was not locally verified.
- **Selftest and gate:** CI runs `swift tools/selftest.swift`; `tools/check.swift` is the
  gate (parity-proven cont85) and the dispatcher's `test` route runs it.
- **Steam:** `tools/steam_sync.swift` wraps the native C helper and has fixture parity for
  usage, forwarding, probes and the game-closed guard. Its file import/export paths were tested
  on fixtures; the dispatcher's `cloud` route runs the native steam-sync-wrapper binary, which
  also implements the CDP `import-cloud` Windows AutoCloud import (parallel downloads,
  kept-existing 404 semantics, debug-port handling via shared
  `tools/steam_sync_core.swift`) — see docs/AUDIO-PASS-66-STEAM-SAVES-AND-SIGNING.md.
- **Bench and dev:** `tools/dev.swift` implements native dev verbs, including `perfbench`;
  PGO training invokes the compiled dev binary. Routing and environment dry checks passed;
  these do not establish live-game PGO training parity.
- **Oracle and PGO:** `tools/engine_parity.swift` matched the shell oracle's scratch `msvcp120`
  output and exit status, including existing lift differences. `tools/pgo.swift` matched dry
  usage and missing-profile paths; training and PGO builds were not run. The Python reference
  remains in use.
- **Environment:** `noitaforge_env.sh` deleted in the cont-deletion tranche; its resolution
  logic lives inline in the Swift tools (determinism/check/noitaforge dispatchers). Root
  markers are the native .swift files.

## Historical shell census

The original census counted **25 scripts**: 5 user-facing entry points, 16 build+dev harness,
4 packaging+release. Plus one retirement: save-snapshot.sh (the 26th),
replaced by the native save manager (queue item 7, first migration; parity
proven before deletion, see docs/CLOUD-AND-SAVE-HANDOFF.md).

## User-facing entry points (5)

| Script | Purpose | Callers / references | Risk notes |
| --- | --- | --- | --- |
| noitaforge.swift (dispatcher; was noitaforge.sh, deleted cont-deletion) | Single entry point over the toolchain; 21 verbs (below); fmod/steam exec the native wizard, mod/snapshot/save/cloudfetch exec their native binaries | README, docs (APP-MAP, APP-VISION, DEVELOPMENT, ROADMAP, TESTING, QUEUE, TRACK3-4), .github/workflows/lint.yml; dispatches to 12 scripts | Verb contract must stay identical; the usage text is the spec |
| dev doctor (was doctor.sh, deleted) | Read-only install diagnostics: deps, game install + pinned sha, saves, packaged app, build freshness | noitaforge.sh (doctor verb), docs/APP-VISION | Low: changes no state |
| mod.swift (466) → build/native/noitaforge-mod | Mod management (native; the retired mod-cli.sh): copy mod dirs into the game, flip per-slot mod_config.xml enabled flags (attribute order preserved), named presets | noitaforge.sh (mod verb execs the binary), selftest.sh, docs (APP-VISION, ROADMAP, QUEUE, TRACK3-4) | Medium: XML fidelity; parity was proven 63/63 byte-for-byte vs the retired sh (tools/mod_parity.swift) before deletion |
| save-snapshot.sh (RETIRED) | Retired 2026-12-12, the first queue-item-7 migration: whole-save snapshot/restore under ~/Library/Application Support/noitaforge/snapshots/, replaced by build/native/noitaforge-save. The dispatcher's snapshot verb routes its four verbs onto the manager (save=snapshot, restore=restore-all, delete=delete-snapshot, list=list) | selftest.sh (retirement checks), steam-sync.sh (pull snapshots, now via the manager), docs (SAVE-SYSTEM, CLOUD-AND-SAVE-HANDOFF, QUEUE item 7) | Deletion gated on a side-by-side parity transcript (25 matched, 0 diffed; accepted differences documented): docs/CLOUD-AND-SAVE-HANDOFF.md appendix |
| dev screenshot (was screenshot.sh, deleted) | Run the launcher, wait for its window, screencapture -l; kills the launcher on every exit path | noitaforge.sh (shot verb), glsnap.swift, winlist.c, docs (MOD-API, PLAN, PLAN2, QUEUE) | Low: window-wait + cleanup must be reproduced exactly |
| steam-sync-wrapper (was steam-sync.sh, deleted) | Thin wrapper over build/native/steam-sync (tools/steam_sync.c): env/build guards, refuses while the game runs, passes verbs through | noitaforge.sh (cloud verb), docs (DEVELOPMENT, ROADMAP, QUEUE), steam_sync.c | Low: the engine is already native; migrate the wrapper logic into the binary |

## Build + dev harness (16)

| Script | Purpose | Callers / references | Risk notes |
| --- | --- | --- | --- |
| build.swift engine (was build_engine.sh, deleted) | Compile vendored capstone + engine/ Swift into build/engine, ad-hoc signed | noitaforge.sh (build verb), check.sh, engine_parity.sh, package_app.sh, wizard.swift, README, docs | Low: already builds Swift sources |
| build.swift gui (was build_setup_gui.sh, deleted) | sha-gated incremental compile of SetupApp.swift → build/gui/Setup, wizard.swift → build/native/wizard, launcher.swift → build/native/Launcher; codesign; no -O on purpose | noitaforge.sh (fmod/steam), package_app.sh, steam-sync.sh, wizard.swift, docs | Medium: keep the incremental cache and the no -O lesson |

Beyond the sh inventory: the native save manager (build/native/noitaforge-save,
sources tools/save_core.swift + tools/save.swift, offline harness
tools/save_test.swift) is built by the `gui` verb of `tools/build.swift`
and shares tools/save_core.swift with the setup app's Save Manager card; see
docs/SAVE-SYSTEM.md. Both native CLIs (noitaforge-save, noitaforge-cloudfetch)
are reachable through the noitaforge.swift entry point (the save/cloudfetch
verbs, build-if-missing like mod), and the snapshot verb routes the retired
save-snapshot.sh's four verbs onto the manager; the cloud-and-save handoff is
docs/CLOUD-AND-SAVE-HANDOFF.md. The setup app's Bench view card shares
tools/bench_core.swift (a read-only parser of the bench store that benchrun
writes — merged with poc/system-improve; cross-checked against the C reader,
offline harness tools/bench_test.swift); the bench verb's store-record
wiring is still pending.
| build.swift innoextract (was build_innoextract.sh, deleted) | Compile vendored innoextract into build/native/innoextract (static boost) | package_app.sh, wizard.swift | Low: one-shot build |
| check.swift (was check.sh, deleted) | Full verification gate against a licensed install (tools/check.sh [seed]) | noitaforge.sh (test verb), docs (TESTING, APP-MAP, DEVELOPMENT, PLAN*, QUEUE), runtime/README | High: largest gate, most-referenced harness; migrate last of the harnesses |
| selftest.swift (was selftest.sh, deleted) | Game-independent half of the suite: save-side round-trips plus the save/cloudfetch entry-point verbs plus the save-snapshot.sh retirement checks, all offline, on a throwaway fixture tree | check.sh, .github/workflows/lint.yml, docs (APP-MAP, DEVELOPMENT) | Medium: it is the parity oracle for the mod/snapshot migrations; 28 checks |
| perfbench.sh (166) | 1800-frame benchmark scene; install/undo the bench mod; fps summary in <game dir>/perfbench.txt | noitaforge.sh (bench verb), ab_vsync, perfab, perfprof, pgo, determinism, mod-cli, package_app, screenshot, many docs | High: drives the live game; queue item 5 rebuilds this natively on runtime/bench.c |
| dev perfab (was perfab.sh, deleted) | Interleaved A/B benchmark of two binaries over perfbench runs | noitaforge.sh (ab verb), ab_vsync.sh, docs (PROFILE, VSYNC-AB, PLAN3/5) | Medium |
| dev ab-vsync (was ab_vsync.sh, deleted) | A/B of NOITAFORGE_VSYNC modes (late vs sdl) on top of perfab, with load gates | docs (VSYNC-AB, APP-VISION), perfab.sh | Medium: env-var pinning wrappers |
| dev perfprof (was perfprof.sh, deleted) | Sample a perfbench scene (macOS sample + tools/perfprof.py bucket summary) | noitaforge.sh (prof verb), playprof.sh, runtime/thread.c, docs (PROFILE, PLAN3-5) | Medium |
| dev playprof (was playprof.sh, deleted) | Sample the running game while it is slow; summarize via perfprof.py | noitaforge.sh (play verb), package_app.sh (build freshness), docs/PLAN5 | Low-medium |
| pgo binary (was pgo.sh, deleted) | IR PGO pipeline (gen/train/merge/order/use); profile comes from the user's game, never committed | engine/build.swift, tools/build_all.py, docs (PROFILE, PLAN3, QUEUE) | Medium: clang toolchain steps |
| engine_parity.swift (was engine_parity.sh, deleted) | Prove the native engine matches the Python reference byte-for-byte (dump diffs) | docs (APP-MAP, DEVELOPMENT, RELEASE), engine_ref.py | Medium: diff-based, stable outputs |
| determinism.swift (was determinism.sh, deleted) | Seed determinism: install/remove the seedprint mod per game, diff fingerprints | check.sh, noitaforge.sh (determinism verb), package_app.sh, seedprint/init.lua, docs (ROADMAP, PLAN2/3, TRACK3-4) | Medium: flips the mod sandbox flag in the game dir |
| dev gui-smoke (was gui_smoke.sh, deleted) | Drive the setup window with synthetic input; proves button→wizard wiring | docs (APP-MAP, RELEASE) | Medium: needs Accessibility trust; reports partial results honestly |
| (deleted) noitaforge_env.sh — resolution inlined in Swift tools | Sourced env contract: game-dir resolution (env → recorded file → app-managed default), exports NOITAFORGE_GAME_DIR/SAVE/ROOT | sourced by 10 scripts; runtime/main.c and tools/pe.py mirror the precedence; docs/TRACK3-4 | High leverage: contract duplicated in C and Python; migrate last, with the last consumer |
| dev profile (was noitaforge_profile.sh, deleted) | Sourced test-profile loader (PROFILE= selects tools/test-profiles/) | perfbench.sh, noitaforge_env.sh (sourced first), docs (ROADMAP, TRACK3-4) | Low: data-file driven |

## Packaging + release (4)

| Script | Purpose | Callers / references | Risk notes |
| --- | --- | --- | --- |
| package_app.sh (236) | Legacy bundle packager; `tools/package.swift` is the current CI path | The dispatcher's app verb execs `tools/package.swift` directly; historical docs | Swift setup-bundle tree/signature comparison passed; local-game paths need broader coverage |
| make_dmg.sh (42) | Legacy DMG packager; `tools/package.swift` provides the CI `dmg` verb | Historical docs | DLP blocks local image creation; CI is canonical |
| update_tap.sh (39) | Legacy tap updater; CI compiles `tools/update_tap.swift` on tag pushes | Historical docs | Swift dry-run parity; token and network writes remain CI-controlled |
| make_icon.sh (15) | Full macOS icon set + .icns from assets/icon-source.png (iconutil) | package_app.sh | Low |

## Historical noitaforge.sh verbs

From its dispatch logic (tools/noitaforge.sh): build, run, test, doctor, bench,
ab, prof, play, mod, snapshot, cloud, save, cloudfetch, shot, determinism, app,
fmod, steam, env (19 total). fmod and steam exec build/native/wizard; mod,
snapshot, save and cloudfetch exec their native binaries (built on demand via
build_setup_gui.sh); the rest dispatch to the scripts inventoried above. The
snapshot verb keeps the retired save-snapshot.sh's four verb names, mapped onto
the manager (save=snapshot, restore=restore-all, delete=delete-snapshot,
list=list). run launches build/noitaforge, or ~/Applications/Noita.app when it
exists (NOITAFORGE_RAW=1 forces the raw bin).

## Native precedent

- Swift: tools/launcher.swift, tools/wizard.swift, tools/setup_gui/SetupApp.swift,
  tools/uievent.swift, tools/uiprobe.swift, tools/make_icon_art.swift,
  tools/glsnap.swift, tools/cloudfetch_core.swift + cloudfetch.swift,
  tools/save_core.swift + save.swift, and engine/*.swift (the engine itself).
- C: tools/steam_sync.c, the native engine behind steam-sync.sh.
- Prebuilt binaries: build/native/{Launcher, wizard, steam-sync, innoextract,
  noitaforge-cloudfetch, noitaforge-save}, build/gui/Setup.
- Pattern already set: the sh layer is often a thin wrapper (steam-sync.sh over
  build/native/steam-sync; noitaforge.sh fmod/steam over build/native/wizard).

## Original proposed migration order

Parity rules throughout (queue item 7): behavior identical, proven by running
both and diffing outputs; the script is deleted only when its replacement is
proven; the user-facing entry point stays equally ergonomic (one native command,
same verbs); docs and README references update as scripts go away.

Phase 1, user-facing entry points:

1. steam-sync.sh (wrapper over an existing native binary; lowest risk)
2. screenshot.sh
3. doctor.sh
4. save-snapshot.sh (DONE 2026-12-12: retired; the native save manager
   replaces it and the noitaforge.sh snapshot verb routes its four verbs onto
   the manager; parity proven by transcript before deletion, see
   docs/CLOUD-AND-SAVE-HANDOFF.md)
5. mod.swift (mod-cli.sh retired after proven parity)
6. noitaforge.sh itself: a native dispatcher over the migrated binaries, keeping
   all 19 verb names and the usage contract; verbs still backed by sh (test,
   bench, ...) keep dispatching to them until phase 2 retires each target.

Phase 2, build + dev harness and packaging:

1. build_engine.sh, build_setup_gui.sh, build_innoextract.sh (pure compile steps)
2. selftest.sh early: it is the parity oracle the later migrations diff against
3. perfbench.sh (align with queue item 5's native bench runner), perfab.sh,
   ab_vsync.sh, perfprof.sh, playprof.sh, pgo.sh
4. engine_parity.sh, determinism.sh, gui_smoke.sh
5. check.sh last of the harnesses: it is the gate; migrate once its parts are native
6. package_app.sh, make_icon.sh, make_dmg.sh, update_tap.sh (CI-facing; keep
   release.yml and update_tap's token behavior intact)
7. noitaforge_env.sh and noitaforge_profile.sh last: the shared contract;
   runtime/main.c and pe.py already mirror the resolution, so the native
   replacement has two existing reference implementations.
