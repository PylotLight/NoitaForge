# Tooling inventory: tools/*.sh

Inventory for queue item 7 (native tooling migration, docs/QUEUE.md), under the
standing directive: no new sh scripts, Swift for user-facing tools and
harnesses, C for runtime pieces. Evidence-based from each script's header and
repo-wide filename references. This document proposes order only; no script
changes here.

Counts: **25 scripts**: 5 user-facing entry points, 16 build+dev harness,
4 packaging+release. Plus one retirement: save-snapshot.sh (the 26th),
replaced by the native save manager (queue item 7, first migration; parity
proven before deletion, see docs/CLOUD-AND-SAVE-HANDOFF.md).

## User-facing entry points (5)

| Script | Purpose | Callers / references | Risk notes |
| --- | --- | --- | --- |
| noitaforge.sh (165) | Single entry point over the toolchain; 19 verbs (below); fmod/steam exec the native wizard, mod/snapshot/save/cloudfetch exec their native binaries | README, docs (APP-MAP, APP-VISION, DEVELOPMENT, ROADMAP, TESTING, QUEUE, TRACK3-4), .github/workflows/lint.yml; dispatches to 12 scripts | Verb contract must stay identical; the usage text is the spec |
| doctor.sh (63) | Read-only install diagnostics: deps, game install + pinned sha, saves, packaged app, build freshness | noitaforge.sh (doctor verb), docs/APP-VISION | Low: changes no state |
| mod.swift (466) → build/native/noitaforge-mod | Mod management (native; the retired mod-cli.sh): copy mod dirs into the game, flip per-slot mod_config.xml enabled flags (attribute order preserved), named presets | noitaforge.sh (mod verb execs the binary), selftest.sh, docs (APP-VISION, ROADMAP, QUEUE, TRACK3-4) | Medium: XML fidelity; parity was proven 63/63 byte-for-byte vs the retired sh (tools/mod_parity.swift) before deletion |
| save-snapshot.sh (RETIRED) | Retired 2026-12-12, the first queue-item-7 migration: whole-save snapshot/restore under ~/Library/Application Support/noitaforge/snapshots/, replaced by build/native/noitaforge-save. The dispatcher's snapshot verb routes its four verbs onto the manager (save=snapshot, restore=restore-all, delete=delete-snapshot, list=list) | selftest.sh (retirement checks), steam-sync.sh (pull snapshots, now via the manager), docs (SAVE-SYSTEM, CLOUD-AND-SAVE-HANDOFF, QUEUE item 7) | Deletion gated on a side-by-side parity transcript (25 matched, 0 diffed; accepted differences documented): docs/CLOUD-AND-SAVE-HANDOFF.md appendix |
| screenshot.sh (32) | Run the launcher, wait for its window, screencapture -l; kills the launcher on every exit path | noitaforge.sh (shot verb), glsnap.swift, winlist.c, docs (MOD-API, PLAN, PLAN2, QUEUE) | Low: window-wait + cleanup must be reproduced exactly |
| steam-sync.sh (116) | Thin wrapper over build/native/steam-sync (tools/steam_sync.c): env/build guards, refuses while the game runs, passes verbs through | noitaforge.sh (cloud verb), docs (DEVELOPMENT, ROADMAP, QUEUE), steam_sync.c | Low: the engine is already native; migrate the wrapper logic into the binary |

## Build + dev harness (16)

| Script | Purpose | Callers / references | Risk notes |
| --- | --- | --- | --- |
| build_engine.sh (36) | Compile vendored capstone + engine/ Swift into build/engine, ad-hoc signed | noitaforge.sh (build verb), check.sh, engine_parity.sh, package_app.sh, wizard.swift, README, docs | Low: already builds Swift sources |
| build_setup_gui.sh (25) | sha-gated incremental compile of SetupApp.swift → build/gui/Setup, wizard.swift → build/native/wizard, launcher.swift → build/native/Launcher; codesign; no -O on purpose | noitaforge.sh (fmod/steam), package_app.sh, steam-sync.sh, wizard.swift, docs | Medium: keep the incremental cache and the no -O lesson |

Beyond the sh inventory: the native save manager (build/native/noitaforge-save,
sources tools/save_core.swift + tools/save.swift, offline harness
tools/save_test.swift) is built by build_setup_gui.sh via compile_pair_changed
and shares tools/save_core.swift with the setup app's Save Manager card; see
docs/SAVE-SYSTEM.md. Both native CLIs (noitaforge-save, noitaforge-cloudfetch)
are reachable through the noitaforge.sh entry point (the save/cloudfetch
verbs, build-if-missing like mod), and the snapshot verb routes the retired
save-snapshot.sh's four verbs onto the manager; the cloud-and-save handoff is
docs/CLOUD-AND-SAVE-HANDOFF.md. The setup app's Bench view card shares
tools/bench_core.swift (a read-only parser of the bench store that benchrun
writes on poc/system-improve; cross-checked against the C reader, offline
harness tools/bench_test.swift); the CLI wiring lands with that merge.
| build_innoextract.sh (33) | Compile vendored innoextract into build/native/innoextract (static boost) | package_app.sh, wizard.swift | Low: one-shot build |
| check.sh (210) | Full verification gate against a licensed install (tools/check.sh [seed]) | noitaforge.sh (test verb), docs (TESTING, APP-MAP, DEVELOPMENT, PLAN*, QUEUE), runtime/README | High: largest gate, most-referenced harness; migrate last of the harnesses |
| selftest.sh (291) | Game-independent half of the suite: save-side round-trips plus the save/cloudfetch entry-point verbs plus the save-snapshot.sh retirement checks, all offline, on a throwaway fixture tree | check.sh, .github/workflows/lint.yml, docs (APP-MAP, DEVELOPMENT) | Medium: it is the parity oracle for the mod/snapshot migrations; 28 checks |
| perfbench.sh (166) | 1800-frame benchmark scene; install/undo the bench mod; fps summary in <game dir>/perfbench.txt | noitaforge.sh (bench verb), ab_vsync, perfab, perfprof, pgo, determinism, mod-cli, package_app, screenshot, many docs | High: drives the live game; queue item 5 rebuilds this natively on runtime/bench.c |
| perfab.sh (45) | Interleaved A/B benchmark of two binaries over perfbench runs | noitaforge.sh (ab verb), ab_vsync.sh, docs (PROFILE, VSYNC-AB, PLAN3/5) | Medium |
| ab_vsync.sh (64) | A/B of NOITAFORGE_VSYNC modes (late vs sdl) on top of perfab, with load gates | docs (VSYNC-AB, APP-VISION), perfab.sh | Medium: env-var pinning wrappers |
| perfprof.sh (34) | Sample a perfbench scene (macOS sample + tools/perfprof.py bucket summary) | noitaforge.sh (prof verb), playprof.sh, runtime/thread.c, docs (PROFILE, PLAN3-5) | Medium |
| playprof.sh (21) | Sample the running game while it is slow; summarize via perfprof.py | noitaforge.sh (play verb), package_app.sh (build freshness), docs/PLAN5 | Low-medium |
| pgo.sh (41) | IR PGO pipeline (gen/train/merge/order/use); profile comes from the user's game, never committed | engine/build.swift, tools/build_all.py, docs (PROFILE, PLAN3, QUEUE) | Medium: clang toolchain steps |
| engine_parity.sh (101) | Prove the native engine matches the Python reference byte-for-byte (dump diffs) | docs (APP-MAP, DEVELOPMENT, RELEASE), engine_ref.py | Medium: diff-based, stable outputs |
| determinism.sh (119) | Seed determinism: install/remove the seedprint mod per game, diff fingerprints | check.sh, noitaforge.sh (determinism verb), package_app.sh, seedprint/init.lua, docs (ROADMAP, PLAN2/3, TRACK3-4) | Medium: flips the mod sandbox flag in the game dir |
| gui_smoke.sh (83) | Drive the setup window with synthetic input; proves button→wizard wiring | docs (APP-MAP, RELEASE) | Medium: needs Accessibility trust; reports partial results honestly |
| noitaforge_env.sh (21) | Sourced env contract: game-dir resolution (env → recorded file → app-managed default), exports NOITAFORGE_GAME_DIR/SAVE/ROOT | sourced by 10 scripts; runtime/main.c and tools/pe.py mirror the precedence; docs/TRACK3-4 | High leverage: contract duplicated in C and Python; migrate last, with the last consumer |
| noitaforge_profile.sh (84) | Sourced test-profile loader (PROFILE= selects tools/test-profiles/) | perfbench.sh, noitaforge_env.sh (sourced first), docs (ROADMAP, TRACK3-4) | Low: data-file driven |

## Packaging + release (4)

| Script | Purpose | Callers / references | Risk notes |
| --- | --- | --- | --- |
| package_app.sh (236) | Build the runtime from a licensed install and wrap it in NoitaForge.app (bundle runs the install in place); flags --no-build/--fps/--telemetry/--bundle-pipeline/--setup-app | .github/workflows/release.yml, noitaforge.sh (app verb), build_all.py, docs (RELEASE, APP-MAP, APP-VISION, PLAN2-5, QUEUE, TRACK3-4) | High: biggest packaging surface, CI + docs references |
| make_dmg.sh (42) | Stage app + first-run README into a DMG (the release artifact); hdiutil blocked on DLP machines, CI is canonical | .github/workflows/release.yml, package_app.sh, docs (RELEASE, APP-VISION, QUEUE) | Low-medium: CI-dependent |
| update_tap.sh (39) | Point the Homebrew tap at a fresh DMG; CI runs it on tag pushes with HOMEBREW_TAP_TOKEN; dry-run without the token | .github/workflows/release.yml, docs (RELEASE, DEVELOPMENT) | Low: CI-facing |
| make_icon.sh (15) | Full macOS icon set + .icns from assets/icon-source.png (iconutil) | package_app.sh | Low |

## noitaforge.sh verbs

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

## Proposed migration order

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
