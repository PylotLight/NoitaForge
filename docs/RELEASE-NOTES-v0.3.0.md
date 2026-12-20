# v0.3.0 — the companion app, redesigned

The companion is rebuilt on NSH: one Liquid Glass window, four surfaces,
the setup wizard inline, and a theming system — on the same native Swift
tools as the command line, with no shell scripts in the shipped product.

- **Setup, inline.** Steam handoff copies `download_depot 881100 881101`,
  opens the console, and watches the download; FMOD is picked in place.
  "Build and install" shows live progress.
- **Save Manager, two tabs.** Local saves (snapshot, validate, backup,
  restore, wipe) and Steam (one-time Windows AutoCloud import, cloud
  account flat in the tab). Both sections stay mounted across switches.
- **Backends, de-nested.** Metal and lifted FMOD remain the defaults, with
  honest fallbacks.
- **Theming.** Violet (default), teal, amber, rose — picked in About,
  remembered, and every pill, glow and progress bar follows.
- **Quit means quit.** Header Quit and the window's close button both
  exit; one instance at a time.

Since v0.2.1: an AUHAL block-size knob (256 / 512 / 1024), UI-probe presses
on glass controls, and signing moved to the Fish Apps family identity.

Also published here: the v0.2.x line — vendored Steamworks dylib (Steam
with zero downloads), `noitaforge cloud achievements`, and DMG + cask
mechanics with CI as the canonical image builder.

31 headless tests cover navigation, tabs, quit, theming, the wizard flow,
and Bench; the README screenshots are re-taken from the real window.

```sh
brew upgrade --cask noitaforge
```

Or download `NoitaForge-setup.dmg` from Releases and drag it to
Applications; right-click → Open the first time.

Full changes: v0.2.1..v0.3.0
