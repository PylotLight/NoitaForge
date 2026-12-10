# NoitaForge

**Noita, recompiled natively for Apple Silicon — and kept by one app.**

NoitaForge turns your own licensed copy of Noita into a native Mac app on your machine: it reads the
game's Windows executable, recompiles it to Apple Silicon machine code, and builds a launcher around it —
no Wine, no Rosetta, no emulator layer. Then it stays involved: saves, config, mods, presets and
snapshots are all managed from one place, so experimenting is safe and rolling back is one click.

The recompilation happens **on your machine, from your copy of the game**. Derived code and game assets
are never redistributed: nothing here ships a byte of Noita, which is why NoitaForge is free and open.

---

## What it does

- **Builds the game, natively.** A lift pipeline translates the game's x86 machine code into C and
  compiles it for ARM64 with ThinLTO — roughly 100k functions, the whole game core. ~100k functions
  compile in a few minutes cold and seconds when nothing changed.
- **Setups you without a manual.** Point the app at your game (or let it fetch it): it opens your
  logged-in Steam client and tells you exactly what to paste, or unpacks a GOG offline installer, or
  takes a folder you choose or create. Then it validates the build it got, compiles, signs and
  packages — while showing live progress.
- **Manages everything around the game.** Install/remove/enable/disable mods with per-save flags and
  named presets; snapshot and restore whole save states; tune the game folder; all with one command
  (`noitaforge mod …`, `noitaforge snapshot …`) or the same actions in the app.
- **Sound on your license.** Noita uses FMOD, whose license forbids redistributing it, so setup asks
  once for your own FMOD 2.01 installer and keeps asking until it lands: audio is part of setup,
  not an afterthought.
- **Steam, fully connected.** With your own Steamworks library in place, the Steam build talks to
  Steam for real: achievements, overlay, cloud saves — and the Workshop. Mods you subscribe to
  download through Steam itself and load in the natively compiled game.
- **Honest about what it can't do.** Nine functions in the whole game use instruction patterns the
  lifter doesn't translate; they're stubbed and counted, never guessed at. Guest `setjmp`/`longjmp`
  error paths (libpng/libjpeg-style) end the run with a logged message instead of resuming:
  resuming needs lifter-level support that doesn't exist yet, and a wrong resume crashes worse
  than the honest exit (measured: both paths of this trade were tried; the exit won).

## Install

1. **Get the app.** Download `NoitaForge-setup.dmg` from the releases page, drag it to Applications.
   (From source? See [Development](#development-technical) at the bottom.)
2. **Open it.** First launch opens the setup window. If Apple's Command Line Tools aren't installed,
   the app opens Apple's own installer for them and waits — that dialog is the only thing it can't
   bundle, and it's the only thing you install by hand, ever.
3. **Follow the window.** Get your game files → build the runtime → optional extras, in that order.
   One question at a time, each with the answer right there in the window. At the end, **Play Noita**
   starts the game — and Noita itself is installed as `Noita.app` in `~/Applications`, so Launchpad,
   Spotlight and the Dock find it too.

`NoitaForge` stays the control center: its window shows setup status and, once
everything is done, a **Play Noita** button -- double-clicking it never jumps
straight into the game. The game itself is `Noita.app` in `~/Applications`, so
Launchpad and Spotlight find it too.

**Requirements:** an Apple Silicon Mac, macOS 14 or newer, Command Line Tools (the app handles
installing them), your own licensed copy of Noita on Steam or GOG (Build Jan 25 2025 — the only builds
the pipeline is verified against), and a few GB of disk for the build.

First launch on a downloaded app needs a right-click → Open once (the builds are ad-hoc signed, not
notarized, while the project is young).

## Getting your game files

The app uses **your** copy; it never downloads a pirate copy or ships game data:

- **Steam:** the app opens Steam's console with the download command on your clipboard. Paste it,
  press Enter, and the app watches the download land, moves it into a permanent app-managed folder
  (Steam's download cache is not permanent) and continues.
- **GOG:** point the app at your offline installer (`setup_noita_….exe`) and it unpacks it for you.
- **Already installed** (a wrapper, a copy you keep elsewhere): choose or create the folder. The game
  runs from wherever it lives; the app just needs the folder that contains `noita.exe`.

## Managing saves, config and mods

- **Mods:** `noitaforge mod install <folder>`, `enable`, `disable`, `remove`, `list`, plus named
  presets (`save-preset` / `load-preset`) for the sets you rotate through. Flags live per save slot,
  exactly where the game puts them, so the game and the tool agree.
- **Snapshots:** `noitaforge snapshot save <name>` captures the entire save directory; `restore`
  brings it back (and backs up what it replaces first). Try a mod setup, hate it, roll back.
- **Steam Workshop:** subscribe in Steam and the content downloads through Steam into the native
  game — no folder juggling. Locally installed mods keep their per-save flags and presets.
- **The app** offers the same actions as buttons, asking only when it needs something from you.

## Troubleshooting

- **"not a supported build"** — your `noita.exe` isn't one of the two verified builds. On Steam:
  Properties → Installed Files → Verify integrity (and leave beta branches). On GOG: download the
  current offline installer. The pipeline is address-bound; a different binary is refused, not guessed.
- **No sound** — FMOD is optional and user-supplied; see above.
- **The build felt slow the first time** — it compiles ~400 MB of generated C. Later builds reuse
  cached analysis and objects and are close to instant.
- **Logs** — `~/Library/Logs/noitaforge.log` for the game, `~/Library/Logs/noitaforge/` for setup.

## Project status

Pre-1.0: the setup → build → play path is verified end to end on both Steam and GOG builds, and
Steam integration is verified live on a real account: achievements, overlay and Workshop content
downloading through Steam into the native game. The verification suite (below) runs on every change. Unsigned and ad-hoc signed while the project waits
for a developer identity. The GitHub repo is `NoitaForge` (renamed 2026-12-10); the release
tag (`v*` → CI's DMG) is cut when the maintainer says so.

---

## Development (technical)

Everything above works without reading this section; this is for changing the code.

### Layout

| Path | What |
| --- | --- |
| `engine/` | the native pipeline in Swift: PE parsing, discovery, memory-ordering audit, register-preservation summaries, lifter, SDL2/OpenGL bridge generators, build orchestration. Built by `tools/build_engine.sh` against vendored capstone 5.0.7. |
| `runtime/` | the C runtime the lifted code calls into: CPU state, filesystem HLE, SDL2 bridge, launcher |
| `tools/` | the CLI (`noitaforge.sh`), native setup wizard (`wizard.swift`), glass setup app (`setup_gui/`), native launcher (`launcher.swift`), packaging, DMG, tests |
| `third_party/` | luajit (built at build time), capstone (submodule), Khronos gl.xml |

### Build & verify

```sh
bash tools/build_engine.sh        # build the engine (needs swiftc from Command Line Tools)
./build/engine build              # lift + compile + link the runtime from your game (cached)
./build/engine build msvcp120     # one module
bash tools/selftest.sh            # save-side round-trips on fixtures; no game needed (CI runs it)
tools/noitaforge.sh test          # the full gate: survey, difftest x3 modes, reg/atomic/import/load/env tests
tools/engine_parity.sh            # native vs the Python reference, byte for byte, on the real install
```

The Python tools under `tools/*.py` are kept in-tree as the **parity reference** for the engine:
`tools/engine_ref.py` dumps discovery, the memory-ordering audit, regsum summaries and every lifted
function, and the harness diffs both sides on your install. The engine must stay byte-identical to
them; when it isn't, the Python side is the ground truth.

### How the build works

`engine build` runs: per-module discovery → memory-ordering audit → register-preservation summaries
(msvcp120 first; noita's externs read its cache) → chunked lift (128 round-robin chunks) →
`decls.h`/`table.c`/bridge generators → parallel clang (`-O2`, ThinLTO) → luajit → three links
(harness, bench, launcher). Lift chunks cache on (starts, params, `LIFT_VERSION`); objects cache on
source content **and** compile flags; register-preservation summaries cache per engine build and
lift across all cores (cold ~18 s, was 68 s); a warm build is link-only. `@@build <pct> <stage> <detail>`
lines on stdout drive the glass app's progress bar.

### Environment & state

| Name | Meaning |
| --- | --- |
| `NOITAFORGE_GAME_DIR` | the folder with `noita.exe` (env → `~/Library/Application Support/noitaforge/noita` → app-managed default under `~/Library/Application Support/noitaforge/game`) |
| `NOITAFORGE_SAVE` | the game's save root -- the dir holding `save00` (last component must be `Nolla_Games_Noita`, the name the guest appends to LocalLow); the runtime honours it, so benchmark runs can stay off your playthrough |
| `NOITAFORGE_NONINTERACTIVE=1` | print the exact commands for anything unsatisfied; never dialog |
| `NOITAFORGE_PIPELINE` | which tree the wizard builds in (the bundle sets it) |
| `NOITAFORGE_FMOD` | directory to dlopen the FMOD dylibs from (the bundle's Frameworks; the runtime also looks beside the binary) |
| `NOITAFORGE_STEAM` | directory to dlopen `libsteam_api.dylib` from; `off` disables the Steam bridge |
| `NOITAFORGE_VSYNC` | `late` (default: our own display-link pacing) or `sdl` (SDL's pacing, escape hatch) |

The wizard writes the game dir to `~/Library/Application Support/noitaforge/noita`, one plain line; nothing is ever hand-edited. Setup logs live in
`~/Library/Logs/noitaforge/setup.log`; the game logs to `~/Library/Logs/noitaforge.log(.1-.5)`.

### Releasing

Tag `v*` → CI (`.github/workflows/release.yml`) packages the setup app and attaches
`NoitaForge-setup.dmg` to the GitHub release (your Forcepoint DLP blocks local `hdiutil create`, so
CI is the canonical image builder). Homebrew cask comes later, by design.

### Known gaps

- `--slots` is not ported to the engine yet (Python reference only).
- Nine unsupported functions are stubbed (counted, never guessed).
- Game data lives outside the `.app` by design: the runtime streams `data/` from the game folder at
  play time, and writable state (config, mods, logs) must stay out of any bundle. Bundling read-only
  data into the app is a considered opt-in, not the default.
