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
| 🔊 **Sound** | By default the game's own FMOD is translated and drives your output device directly (lifted-fmod, a soft selection) — setup downloads nothing for sound, and if the lifted artifact is unavailable the launch falls back to the native backend audibly, with a logged reason. The native backend and the FMOD library path remain selectable. |
| 🖥 **Graphics** | Metal by default (the translated renderer now runs on Metal); host OpenGL remains selectable, and a Metal init failure falls back to host GL honestly — every launch logs what it actually used. |
| ♨️ **Steam** | Workshop downloads and the in-game overlay work through your own client. One-time Windows AutoCloud save import (snapshot-first, see Status) and app-managed cloud sync fill the macOS gap the game's own AutoCloud leaves. |
| 💾 **Saves and mods** | Per-save mod flags, named presets, whole-save snapshots and one-click rollback (Save Manager: validate with full findings, snapshot/restore, backup/delete, snapshot-first slot wipe), plus the one-time Windows save import. |
| 🧭 **Limits** | every function the game calls is translated. The 51 stubs left in the game's bundled FMOD runtime DLLs are honest `guest_unimpl` stubs — counted and named (address + reason in the chunk sources); the game's own modules carry none. Nothing is ever guessed. |

## How it works

1. Point it at your copy: a Steam console download, a GOG offline installer, or any folder that has `noita.exe` in it.
2. The engine lifts the executable to C and compiles it: discovery, a memory-ordering audit, chunked lifting, then parallel clang with ThinLTO.
3. You play. Noita installs as its own app in `~/Applications`, and NoitaForge stays behind as the control center.

<table>
  <tr>
    <td><img src="assets/screenshot-setup.png" alt="NoitaForge Setup: setup steps and Backends defaults — Metal (Default) graphics, Lifted FMOD (Default) audio" width="340"></td>
    <td><img src="assets/screenshot-start.png" alt="Windows Saves card expanded: Steam debug ready, 798 Windows save files detected, Import Windows saves and Refresh" width="340"></td>
    <td><img src="assets/screenshot-saves.png" alt="Save Manager expanded: slots and snapshots with Validate, Snapshot, Backup, Restore, Delete Snapshot, Delete Backup and Wipe Slot" width="340"></td>
  </tr>
  <tr>
    <td align="center"><i>setup steps + Metal / lifted-FMOD defaults</i></td>
    <td align="center"><i>Windows AutoCloud import, ready</i></td>
    <td align="center"><i>Save Manager</i></td>
  </tr>
</table>

## Install

```sh
brew tap PylotLight/tap
brew install --cask noitaforge
```

Or download `NoitaForge-setup.dmg` from [Releases](https://github.com/PylotLight/NoitaForge/releases)
and drag it to Applications. Right-click → Open the first time; if Gatekeeper still refuses, clear
quarantine with `xattr -dr com.apple.quarantine /Applications/NoitaForge.app`.

Requirements: Apple Silicon on macOS 26+, Command Line Tools (the app opens Apple's installer for
those), and your own licensed Noita on Steam or GOG — the Jan 25 2025 build specifically; the
pipeline is address-bound, so other builds are refused instead of guessed at.

## Status

Pre-1.0, and it works: Setup → build → play end to end on Steam and GOG; saves, mods, cloud sync
and the one-time Windows AutoCloud import (798 files on the tested account, validates clean) are
in; Workshop downloads and the in-game overlay are verified. CI gates every push with fixture
selftests; the full licensed-install gate adds the survey, differencing modes and runtime suites.

Still pending: Steam achievements confirmed end to end, Apple notarization (Developer ID), and
the windowed-letterbox asymmetry — instrumentation is frozen and one owner run decides the fix.

## Development

The tooling is fully native Swift — there are no shell scripts left in `tools/`. From source:

```sh
swift tools/build.swift engine       # the lifting engine -> build/engine
swift tools/build.swift gui          # Setup app + native tools -> build/gui, build/native
./build/engine build                 # lift + compile + link the runtime from your game
swift tools/package.swift --setup-app  # package build/NoitaForge.app
swift tools/noitaforge.swift run     # play (dispatcher: run · test · doctor · cloud …)
swift tools/noitaforge.swift test    # full verification gate (tools/check.swift)
```

Graphics/audio defaults and their fallbacks, the full command list, and release mechanics live in
[docs/DEVELOPMENT.md](docs/DEVELOPMENT.md); known visual defects in
[docs/METAL-POC.md](docs/METAL-POC.md); testing in [docs/TESTING.md](docs/TESTING.md).

## License

MIT. No game code or assets are here, and none ever will be: NoitaForge builds from a copy you own
and nothing derived from it ships.
