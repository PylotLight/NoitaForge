<p align="center">
  <img src="assets/banner.png" alt="NoitaForge — Noita, recompiled natively for Apple Silicon">
</p>

<h1 align="center">NoitaForge</h1>

<p align="center">
  <b>Noita, recompiled natively for Apple Silicon — and kept by one app.</b><br>
  No Wine. No Rosetta. No emulator. Built on your machine, from your licensed copy.
</p>

<p align="center">
  <a href="https://github.com/PylotLight/NoitaForge/actions/workflows/lint.yml"><img src="https://img.shields.io/github/actions/workflow/status/PylotLight/NoitaForge/lint.yml?label=lint&logo=githubactions" alt="lint"></a>
  <a href="https://github.com/PylotLight/NoitaForge/releases"><img src="https://img.shields.io/github/v/release/PylotLight/NoitaForge?logo=github" alt="release"></a>
  <a href="LICENSE"><img src="https://img.shields.io/github/license/PylotLight/NoitaForge" alt="license"></a>
  <img src="https://img.shields.io/badge/macOS_14%2B-Apple_Silicon-black?logo=apple" alt="platform">
  <a href="https://github.com/PylotLight/NoitaForge/stargazers"><img src="https://img.shields.io/github/stars/PylotLight/NoitaForge?logo=github" alt="stars"></a>
</p>

NoitaForge reads the Windows build of Noita from your own licensed copy, lifts ~100k functions to C
and compiles them into a native Mac app — then keeps the whole game around it: saves, config, mods,
presets and snapshots from one window. Nothing derived from the game is ever redistributed; the
build happens on your machine, which is why this is free and open.

## What you get

| | |
| --- | --- |
| 🛠 **Native build** | x86 → ARM64 through a vendored-capstone lifter and ThinLTO: ~100k functions, minutes cold, seconds warm |
| 🧙 **Setup without a manual** | Steam, GOG or a folder you pick, with live progress; Command Line Tools is the only manual step, ever |
| 🔊 **Sound on your license** | FMOD can't be redistributed, so setup asks once for your own installer |
| ♨️ **Steam, fully connected** | achievements, overlay, cloud saves and Workshop mods through your own client |
| 💾 **Safe to experiment** | per-save mod flags, named presets, whole-save snapshots, one-click restore |
| 🧭 **Honest gaps** | nine unsupported instruction patterns are stubbed and counted, never guessed |

## How it works

1. **Point it at your copy** — a Steam console download, a GOG offline installer, or any folder with `noita.exe`.
2. **The engine lifts and compiles** — PE parse → discovery → memory-ordering audit → chunked lift to C → parallel clang + ThinLTO → link.
3. **Play** — Noita installs as `Noita.app` in `~/Applications`; NoitaForge stays as the control center.

<table>
  <tr>
    <td><img src="assets/screenshot-start.png" alt="First run: the five setup steps, nothing done yet" width="340"></td>
    <td><img src="assets/screenshot-setup.png" alt="Setup complete: one button to play" width="340"></td>
  </tr>
  <tr>
    <td align="center"><i>first run</i></td>
    <td align="center"><i>done — one button to play</i></td>
  </tr>
</table>

## Install

```sh
brew tap PylotLight/tap
brew install --cask noitaforge
```

or grab `NoitaForge-setup.dmg` from [Releases](https://github.com/PylotLight/NoitaForge/releases),
drag to Applications and right-click → Open once (ad-hoc signed while the project waits for a
developer identity). Then follow the window: one question at a time, each with the answer right
there in it.

**Requirements:** Apple Silicon · macOS 14+ · Command Line Tools (the app installs them) · your own
licensed Noita on Steam or GOG (build Jan 25 2025 — the pipeline is address-bound, so other builds
are refused, not guessed) · a few GB of disk.

## Status

Pre-1.0, and honest about it: setup → build → play is verified end to end on both Steam and GOG,
Steam integration is live on a real account, and the verification gate (full survey, three
differencing modes, eleven suites) runs on every change. The only thing the app can't do yet is
notarize itself.

## Development

From source the engine builds with `tools/build_engine.sh` and the full gate with
`tools/noitaforge.sh test`. Layout, the Python parity reference, environment variables, release
mechanics and troubleshooting: [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md).

## License

MIT. No game code or assets are here or ever will be — NoitaForge builds from a copy you own, and
nothing derived from it ships.