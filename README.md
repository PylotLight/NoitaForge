<p align="center">
  <img src="assets/banner.png?v=2" alt="NoitaForge: Noita, recompiled natively for Apple Silicon">
</p>

<h1 align="center">NoitaForge</h1>

<p align="center">
  <b>Native Apple Silicon Noita, compiled on your Mac from the copy you own.</b><br>
  No Wine, no Rosetta, no emulation layer.
</p>

<p align="center">
  <a href="https://store.steampowered.com/app/881100/"><img src="https://img.shields.io/badge/Noita_on-Steam-171a21?logo=steam&logoColor=white" alt="Noita on Steam"></a>
  <a href="https://www.gog.com/en/game/noita"><img src="assets/gog-badge.png" alt="Noita on GOG" height="20"></a>
</p>

<p align="center">
  <a href="https://github.com/PylotLight/NoitaForge/actions/workflows/lint.yml"><img src="https://img.shields.io/github/actions/workflow/status/PylotLight/NoitaForge/lint.yml?label=lint&logo=githubactions" alt="lint"></a>
  <a href="https://github.com/PylotLight/NoitaForge/releases"><img src="https://img.shields.io/github/v/release/PylotLight/NoitaForge?logo=github" alt="release"></a>
  <a href="LICENSE"><img src="https://img.shields.io/github/license/PylotLight/NoitaForge" alt="license"></a>
  <img src="https://img.shields.io/badge/macOS_26%2B-Apple_Silicon-black?logo=apple" alt="platform">
  <a href="https://github.com/PylotLight/NoitaForge/stargazers"><img src="https://img.shields.io/github/stars/PylotLight/NoitaForge?logo=github" alt="stars"></a>
</p>

Noita is a Windows game. NoitaForge takes the Windows build out of a copy you licensed, recompiles
it to ARM64 machine code on your machine, and wraps the result in an app that also looks after your
saves, mods and settings. Nothing derived from the game ships anywhere: the build happens locally,
from your files, which is why this project is free and open.

## What you get

| | |
| --- | --- |
| 🛠 **Native build** | around 100k functions lifted from x86 to ARM64 and compiled with ThinLTO. A few minutes the first time, seconds afterwards. |
| 🧙 **Setup without a manual** | point it at Steam, GOG or a folder and it walks you through one step at a time. Command Line Tools is the only thing you ever install by hand. |
| 🔊 **Sound** | By default the game's own FMOD is translated and drives your output device directly (lifted-fmod) — setup downloads nothing for sound. The native backend and the FMOD library path remain selectable in Settings. |
| ♨️ **Steam** | Workshop downloads and the in-game overlay work through your own client. Cloud saves: see Status. |
| 💾 **Saves and mods** | per-save mod flags, named presets, whole-save snapshots and one-click rollback. |
| 🧭 **Limits** | every function the game calls is translated. The six stubs left in a bundled runtime DLL have no callers; counted and named. Nothing is ever guessed. |

## How it works

1. Point it at your copy: a Steam console download, a GOG offline installer, or any folder that has `noita.exe` in it.
2. The engine lifts the executable to C and compiles it: discovery, a memory-ordering audit, chunked lifting, then parallel clang with ThinLTO.
3. You play. Noita installs as its own app in `~/Applications`, and NoitaForge stays behind as the control center.

<table>
  <tr>
    <td><img src="assets/screenshot-start.png" alt="First run: the five setup steps, nothing done yet" width="340"></td>
    <td><img src="assets/screenshot-setup.png" alt="Setup complete: one button to play" width="340"></td>
  </tr>
  <tr>
    <td align="center"><i>first run</i></td>
    <td align="center"><i>done: one button to play</i></td>
  </tr>
</table>

## Install

```sh
brew tap PylotLight/tap
brew install --cask noitaforge
```

or download `NoitaForge-setup.dmg` from [Releases](https://github.com/PylotLight/NoitaForge/releases),
drag it to Applications, and right-click → Open the first time. The builds are ad-hoc signed while
the project waits for a developer identity. If Gatekeeper still refuses to open it, clear the
quarantine flag and it launches like any other app:

```sh
xattr -dr com.apple.quarantine /Applications/NoitaForge.app
```

Requirements: an Apple Silicon Mac on macOS 26 or newer, Command Line Tools (the app opens Apple's
installer for those), and your own licensed Noita on Steam or GOG. Only the Jan 25 2025 build is
supported: the pipeline is address-bound, so other builds are refused instead of guessed at.

## Status

Pre-1.0. Setup → build → play works end to end on both Steam and GOG. CI runs fixture selftests;
the full licensed-install gate includes the survey, differencing modes and runtime suites.
On the Steam side: Workshop
mod downloads and the in-game overlay are verified working; achievements are bridged and every
store is logged, but none confirmed end to end yet. The game's own Steam AutoCloud configuration
has no macOS sync path; NoitaForge also provides an app-managed cloud sync with its own namespace.
The app is not notarized yet; that is on the list.

## Development

From source, compile `tools/build.swift` and run its `engine` verb to build the engine. The Swift
dispatcher is `tools/noitaforge.swift`; its `test` verb currently still routes to the retained
shell gate. A native `tools/check.swift` gate is in progress. Layout, commands, parity status and
release mechanics live in [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md).

### Metal backend (experimental POC)

An experimental Metal rendering backend lives on the `poc/metal` branch. The setup app's Backends
card picks it (or set `NOITAFORGE_GL=metal` / the `~/Library/Application Support/noitaforge/settings`
file): `metal` for the experimental backend, `gl` for the tested host path; the default stays host
GL. Audio has the parallel picker; the native option unlocks when the native backend merges,
until then FMOD stays the library path. The POC is work in progress with known visual defects; the
current status and the full defect ledger are in [docs/METAL-POC.md](docs/METAL-POC.md).

## License

MIT. No game code or assets are here, and none ever will be: NoitaForge builds from a copy you own
and nothing derived from it ships.
