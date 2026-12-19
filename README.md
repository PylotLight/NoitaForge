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
| 🛠 **Native build** | Around 100k functions lifted from x86 to ARM64 and compiled with ThinLTO — minutes the first time, seconds afterwards. |
| 🧙 **Setup without a manual** | Point it at Steam, GOG or a folder and the wizard walks you through it. Command Line Tools is the only thing you install by hand. |
| 🔊 **Sound** | The game's own FMOD, translated, driving your audio device directly — no downloads for sound. A missing lifted artifact falls back to native audibly, with a logged reason. |
| 🖥 **Graphics** | Metal by default, with an honest logged fallback to host OpenGL if init fails. Every launch records what it actually used. |
| ♨️ **Steam** | Workshop, the overlay and cloud saves through your own client — the Steamworks runtime ships inside the app, no SDK download. Your Windows AutoCloud saves import once; NoitaForge's own sync fills the macOS gap. |
| 💾 **Saves and mods** | Per-save mod flags, named presets, snapshots with one-click rollback, and a Save Manager (validate findings, backup/delete, snapshot-first slot wipe). |
| 🎨 **Themed glass** | Liquid Glass in four accents — violet, teal, amber, rose — picked in About and remembered; every pill, glow and progress bar follows. |
| 🧭 **Limits** | Every function the game calls is translated; the 51 stubs left in the bundled FMOD DLLs are counted and named, never guessed. |

## How it works

1. Point it at your copy: a Steam console download, a GOG offline installer, or any folder that has `noita.exe` in it.
2. The engine lifts the executable to C and compiles it: discovery, a memory-ordering audit, chunked lifting, then parallel clang with ThinLTO.
3. You play. Noita installs as its own app in `~/Applications`, and NoitaForge stays behind as the control center.

<table>
  <tr>
    <td><img src="assets/screenshot-setup.png?v=3" alt="Backends: Metal (Default) graphics and Lifted FMOD (Default) audio pills over the glass, with Reset to defaults" width="340"></td>
    <td><img src="assets/screenshot-start.png?v=3" alt="Steam saves card: import your Windows saves from Steam Cloud through the Steam client in debug mode, with the optional Steam Cloud account below" width="340"></td>
    <td><img src="assets/screenshot-saves.png?v=3" alt="Save Manager: local slots with Snapshot, Validate, Backup, Restore, Delete Snapshot, Delete Backup and Wipe Slot" width="340"></td>
  </tr>
  <tr>
    <td align="center"><i>Backends</i></td>
    <td align="center"><i>Windows AutoCloud import</i></td>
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
in; Workshop downloads and the in-game overlay are verified, and the Steamworks dylib ships with
the app (no SDK download step — `third_party/steam`).

Still pending: Apple notarization (Developer ID). Steam achievements are confirmed end to end —
`noitaforge cloud achievements` lists them, real names + states through the bundled dylib.

The macOS companion is a native NSH app under `app/`: the setup wizard,
Save Manager, Backends and Bench as one glassy native window, headless-tested
and packaged with `swift tools/package.swift nsh` → `build/nsh/NoitaForge.app`.
It replaced the earlier SwiftUI setup app, which has been removed.

## Development

The tooling is fully native Swift — there are no shell scripts left in `tools/`. From source:

```sh
swift tools/build.swift engine       # the lifting engine -> build/engine
swift tools/build.swift gui          # native helpers (wizard, save, cloud, sync) -> build/native
./build/engine build                 # lift + compile + link the runtime from your game
swift tools/package.swift --setup-app  # package build/NoitaForge.app
swift tools/noitaforge.swift run     # play (dispatcher: run · test · doctor · cloud …)
swift tools/noitaforge.swift test    # full verification gate (tools/check.swift)

swift tools/package.swift nsh        # the NSH companion -> build/nsh/NoitaForge.app
nsh check app && nsh test app        # its type check and headless suite
swift tools/dev.swift gui-smoke      # accessibility smoke of the NSH companion
```

The companion's own docs — helpers on `PATH`, theming, its tests and README
screenshots — live in [app/README.md](app/README.md). Graphics/audio defaults and their fallbacks, the full command list, and release mechanics live in
[docs/DEVELOPMENT.md](docs/DEVELOPMENT.md); known visual defects in
[docs/METAL-POC.md](docs/METAL-POC.md); testing in [docs/TESTING.md](docs/TESTING.md).

## License

MIT. No game code or assets are here, and none ever will be: NoitaForge builds from a copy you own
and nothing derived from it ships.
