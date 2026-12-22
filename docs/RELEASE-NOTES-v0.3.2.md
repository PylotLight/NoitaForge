# v0.3.2 — Crash fix, Metal rendering and offline Workshop mods

- Fixed a crash during numeric conversions when the game called `_except1` with a masked floating-point exception.
- Fixed a white screen with Apotheosis and other shader issues on Metal.
- Installed Steam Workshop mods now load when Steam is closed.
- Setup can detect missing Workshop files. With your confirmation, it backs up the stale manifest and restarts Steam to download your subscriptions again.

Crash reports now include per-thread import and guest stack details when available. Audio logs also record output underruns and overflows. We're still investigating audio degradation during longer sessions.

Upgrade with Homebrew or download `NoitaForge-setup.dmg`. Open the updated NoitaForge app and run **Build and install** to update the game runtime.

```sh
brew upgrade --cask noitaforge
```

[Full changes](https://github.com/PylotLight/NoitaForge/compare/v0.3.1...v0.3.2)
