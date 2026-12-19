# NSH companion

Build the native helpers with `swift tools/build.swift gui` from the repository
root, and start the desktop host with `build/native` on `PATH`, for example:

```sh
PATH="$PWD/build/native:$PATH" NOITAFORGE_PIPELINE="$PWD" \
  NOITAFORGE_GUI_PROTOCOL=1 nsh run app
```

The desktop host must support NSH process execution. Headless tests do not run
the helpers: they stand the setup tool in for themselves (`createWizard({
dryRun: true })` plus its `feedSetup` seam, see `app/App.test.tsx`), while a
desktop-platform test (`platform: "macos"`) runs the real ones. The test host
resolves bare helper names against its own `PATH`, so put `build/native` on it
(or symlink the wizard into `~/.local/bin`) before `nsh test app`.
`NOITAFORGE_GUI_PROTOCOL=1` enables detailed import progress; NSH cannot set an
environment variable for an individual child.

Filesystem permissions currently cover the normal NoitaForge and Steam folders
under the user's home directory. Overrides such as `NOITAFORGE_SAVE` and
`NOITAFORGE_BENCH_DIR` outside these folders require a matching `fs.read` grant
in `nsh.json`. FMOD probing uses `NOITAFORGE_FMOD` or the build directory under
`NOITAFORGE_PIPELINE` or the installed Noita app.

The Setup tab uses the native wizard to check your Steam or GOG files, install
optional FMOD libraries, and build and install `~/Applications/Noita.app`.
Both Steam Cloud logins are wired: password (with the Steam Guard code and
method picks the CLI asks for) and the QR flow — the app shows cloudfetch's
scannable code, watches for the phone's approval, and refreshes the session
when the sign-in lands.
While setup runs, the build step shows its own progress bar — the engine's
percentage while the runtime compiles, a sliding light between phases — and
the wizard's step rail changes as you move between steps; it does not animate
continuously while idle.
The indeterminate build progress still animates while work is running. NSH's
available APIs in this app do not expose the macOS Reduce Motion preference;
the short layout transitions and build animation therefore cannot yet follow it.

The glass themes in four accents: violet (the default), teal, amber and rose.
About → Accent picks one and the app remembers it; every pill, glow, badge and
progress bar follows on the next frame.

Quit (in the header) and the window's close button both exit the app: it is
single-instance (`LSMultipleInstancesProhibited`) and quits with its last
window. During setup, the header Quit action, window close button, and macOS
Quit command ask for confirmation. Logout and shutdown requests are also
intercepted where the platform permits; forced termination can still interrupt
setup.

## Tests

`nsh check app` type-checks the app and `nsh test app` runs the headless suite
(navigation and tab state, quit and last-window-close, theming, the wizard's
flow and its build progress bar, the bench surface). The README's screenshots
come from the real platform: `nsh test --target macos app/App.shots.test.tsx`
redraws `assets/screenshot-*.png`.

## Standalone test build

From the repository root, run `swift tools/package.swift nsh` and then
`open build/nsh/NoitaForge.app`. This builds the NSH companion with the same
native setup pipeline as the Swift launcher, plus the companion helpers. The
packaged app builds in `~/Library/Application Support/noitaforge/nsh-setup`.
Apple Command Line Tools and your licensed copy of Noita are still required.
