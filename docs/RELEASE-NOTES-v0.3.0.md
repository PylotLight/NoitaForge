# Release notes — v0.3.0: the companion app, redesigned

The macOS companion is rebuilt on NSH: one Liquid Glass window, four surfaces,
the setup wizard inline with a real Steam handoff, and a theming system — all
driven by the same native Swift tools the command line uses, with no shell
scripts in the shipped product. The engine line keeps improving underneath it.

## The companion app

- **Rebuilt on NSH.** A single window with a segmented rail — Setup, Save
  Manager, Backends, Bench — in the app's Liquid Glass language over a luminous
  backdrop. Packaged by `swift tools/package.swift nsh` behind a Swift
  launcher; file picking is `NSOpenPanel`, setup is the native wizard, and the
  whole product runs no shell scripts.
- **Setup without leaving the app.** The wizard's steps run inline: your
  licensed game from Steam's console download, a GOG installer, or any folder;
  the Steam handoff copies `download_depot 881100 881101` to the clipboard,
  opens Steam's console, and *watches the download* — bringing the window back
  with "Ready for the next step." when the depot lands. The optional FMOD
  installer is picked in place and selects itself once installed.
- **A build step that shows its work.** "Build and install" grew its own
  progress bar: the engine's percentage while the runtime compiles, a sliding
  light between the verify, build and install phases. The wizard's step rail
  glows and sweeps as you progress, so setup reads as moving.
- **One Save Manager, two tabs.** Local slots (snapshot, validate, backup,
  restore, snapshot-first wipe) under "Local saves", and the one-time Windows
  AutoCloud import under "Steam" — both sections stay mounted across tab
  switches, so in-flight imports and shared signals survive. The Steam Cloud
  account sits flat in the Steam tab, not nested inside its own panel.
- **Backends, de-nested.** The wizard's Backends step sits flat on its step
  card; the standalone tab keeps its own panel. Metal and lifted-FMOD remain
  the defaults, with honest fallbacks.
- **Theming.** About → Accent offers violet (the default), teal, amber and
  rose. The choice persists, and every pill, glow, badge and progress bar
  follows on the next frame.
- **Reads better.** Body copy up a size on a brighter tone; badges, eyebrows
  and pill actions lifted out of the background grey.
- **Quit means quit.** The header's Quit and the window's close button both
  exit the app (last-window-closed quit mode); one instance at a time,
  enforced by the bundle. The packaged app also got the capabilities it needs
  to take input at all — buttons, tabs and the rail answer presses now.

## Engine and tools, since v0.2.1

- **An audio block knob.** `NOITAFORGE_LIFT_AUHAL_BLOCK_FRAMES` (256 / 512 /
  1024) is wired and the AUHAL stage accepts 512 beside its existing sizes;
  measured on the live game, it trades guest-mixer crossings against guest CPU.
- **UI probe presses glass controls**, so headless tests reach real buttons.
- **Signing** moves to the Fish Apps family identity.

## Also published here: the v0.2.x line

The v0.2.0 and v0.2.1 tags shipped without a release page; this release
announces them too: the vendored Steamworks dylib (Steam with zero downloads),
`noitaforge cloud achievements` (real names and states through the bundled
dylib), and the DMG + cask mechanics with CI as the canonical image builder.

## Tests and docs

Thirty-one headless tests cover navigation, tab state, quit and
last-window-close, theming, the wizard's flow and its progress bar, and the
bench surface;
`nsh test --target macos` re-takes the README's screenshots from the real
window. The README's shots are refreshed, and `app/README.md` documents helper
resolution on `PATH`, theming, the tests and the standalone build.

## Update

```sh
brew upgrade --cask noitaforge
```

Or download `NoitaForge-setup.dmg` from Releases and drag it to Applications;
right-click → Open the first time.

Full changes: v0.2.1..v0.3.0
