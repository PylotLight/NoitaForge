# Commit Summary — what actually exists

The source of truth for the toolset is `tools/noitaforge.sh` (run it with no arguments for usage);
each script's header describes its real interface. This file records what was built, what was
removed, and why, so release docs never advertise something that isn't there.

## Built and verified

- **Mod management** — `tools/mod-cli.sh`: install/remove/enable/disable/list/save-preset/
  load-preset, operating on the real on-disk format (`save*/mod_config.xml`, `enabled` then
  `name` attribute order); round-trips committed as `tools/selftest.sh` (fixtures only: no
  game install needed — CI lint runs them, check.sh starts with them).
- **Save snapshots** — `tools/save-snapshot.sh`: save/restore/list/delete, round-trip verified.
- **Unified entry point** — `tools/noitaforge.sh`: build, run, test, bench, ab, prof, play, mod,
  snapshot, shot, determinism, app, doctor, env. A thin dispatcher; nothing adds behavior of its
  own.
- **App packaging** — `tools/package_app.sh`: wraps `build/noitaforge` in `~/Applications/Noita.app`
  (CFBundleName "Noita", so the macOS menu-bar handle reads Noita when the game is focused; the
  wrapper execs caffeinate and rotates `~/Library/Logs/noitaforge.log`). `--bundle-pipeline` ships
  the pipeline inside the app so a clean machine needs no repo clone.
- **Guided first-run setup** — `tools/first_run.sh`: deps / game files / sound / build steps,
  TTY prompts or macOS dialogs, records the game dir in `~/.noitaforgerc`; the packaged wrapper
  runs it when the install or the build is missing. See docs/RELEASE.md for the release plan.
- **Glass setup window** — `tools/setup_gui/SetupApp.swift` + `tools/build_setup_gui.sh`: SwiftUI
  over the system glass material (macOS 26+), ~280 KB, no runtime dependency; shells out to the
  same wizard and tails `build/wizard_progress.tsv`; tees everything the wizard prints to
  `~/Library/Logs/noitaforge/setup.log` (the bundled wrapper tees the headless wizard there too).
  Shipped as `Contents/MacOS/Setup` in `--setup-app` bundles; the wrapper execs it on first run.
  See docs/APP-MAP.md for the lay of the land.
- **GUI self-test** — `tools/gui_smoke.sh` + `tools/uiprobe.swift` (accessibility tree) +
  `tools/uievent.swift` (synthetic mouse): launches the window, clicks a real button, verifies the
  file panel opens, dismisses it via AX, checks the log event. 5/5 on 2026-12-09. Synthetic
  *keys* do not land in this context (mouse + AX do); the smoke says so instead of pretending.
- **Benchmarking** — `tools/perfbench.sh` (flood/heavy/jungle scenes, Wine comparison, fresh-world
  runs), `tools/perfab.sh` (interleaved ABBA A/B of two binaries), `tools/ab_vsync.sh` (same for
  NOITAFORGE_VSYNC via per-side wrappers), `tools/perfprof.sh`/`perfprof.py`, `tools/playprof.sh`.
- **Verification gate** — `tools/check.sh` (survey, build, difftest incl. x87/sse, atomictest,
  importtest, hosttest, envtest, loadtest, undnametest, sdltest, luatest, gltest, fmodtest,
  launcher run; lifted-count baseline), `tools/determinism.sh`, `tools/screenshot.sh`.
- **Mods in tree** — `tools/telemetry` (host-telemetry pattern), `tools/perfbench` (scene mod),
  `tools/fps_counter` (steady on-screen counter; verified on screen and via its telemetry suffix).
- **Asset setup** — `tools/setup_fmod.sh` (user-owned FMOD dmg), `tools/setup_steam.sh` (Steam
  depot copy); game assets themselves are never redistributed (README "What you need").
- **Test profiles** — `tools/test-profiles/*` (base/windowed/borderless/lowres/uncapped) through
  `tools/noitaforge_profile.sh`.
- **Build pipeline** — the native engine (`engine/`, built by `tools/build_engine.sh` against the
  vendored capstone 5.0.7): PE parsing, discovery, the memory-ordering audit, the register-
  preservation summaries, the lifter, the SDL2/OpenGL bridge generators and the whole build
  orchestration (`engine build`: chunked lift, parallel clang, links) in Swift. No interpreter
  ships with the app; a clean machine needs only Command Line Tools. `tools/engine_parity.sh`
  diffs every stage against the Python reference (`tools/*.py`, kept in-tree) on the real install:
  byte-identical on msvcp120 and noita — discovery (3,141,519 insns), memorder (20,077 ordered),
  regsum (97,648 summaries), lift (10,602,197 lines, 97,174 functions, zero unsupported) and,
  for the orchestration, all 256 chunk files + decls.h + table.c of a full build. The Python
  tools remain the reference implementation (`tools/engine_ref.py` dumps its side).

## Removed as fabricated (commit 274a309)

`environment.sh`, `new-mod.sh`, `setup.sh`, `template-gen.sh` described directory layouts,
config paths and APIs that never existed on disk; they were deleted rather than fixed. The
matching fabrications in the old `docs/MOD-API.md` (`<LuaChunk>`, `<Asset>`,
`add_update_callback`, `OnWorldUpdate`, `EntityGetRadius`) went with them; that doc was rewritten
against the pinned builds, the binary's embedded API table and `runtime/lua51.c` (commit
6159dc7), and now includes the testing lessons (wait for a mod's output, not a fixed sleep;
paint overlays every frame; the menu-bar handle follows the launch path).

## Docs

- `docs/MOD-API.md` — the verified mod surface.
- `docs/TESTING.md` — profiles and how to run the gate; why CI cannot build here.
- `docs/VSYNC-AB.md` — vsync-pacing A/B: measured numbers and the open 120 Hz/uncapped question.
- `docs/APP-VISION.md` — the canonical app idea: locked decisions, MVP definition, slimming
  phases, feature inventory. Read it before changing the app's shape.
- `docs/ROADMAP.md`, `docs/TRACK3-TRACK4-STRATEGY.md` — historical plans, disclaimed at the top;
  the toolset that exists is the one `tools/noitaforge.sh` lists.