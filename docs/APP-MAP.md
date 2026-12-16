# App map

What noitaforge is, what runs where, and how to drive it with your own hands. The vision and the
locked decisions live in `APP-VISION.md`; this is the lay of the land.

## The idea in one paragraph

Noita's macOS port is a runtime compiled *from the user's own licensed game files* — nothing
derived from those files ships in the app. So the app's job is: help you obtain/point at your
licensed copy, build the runtime locally from it (≈7 min), keep it up to date, and give you the
macOS niceties (window handling, sound, saves, mods, an fps counter). Every capability exists as
a readable native tool first; the glass window is a face over those tools, never a second engine.

## Layers

```mermaid
flowchart TD
    U[User] --> GUI["Glass setup window<br/>tools/setup_gui/SetupApp.swift"]
    U --> CLI["noitaforge.swift dispatcher<br/>run / test / doctor / mod / save / bench / cloud …"]
    GUI -->|spawns it, tails progress| W["build/native/wizard<br/>the wizard (single source of truth)"]
    CLI -->|run| W
    W --> D["deps check (Command Line Tools)"]
    W --> G["game files: detect / --game-dir / --gog / Steam-client depot / steam console"]
    W --> F["sound: lifted-fmod default (downloads nothing); --fmod dmg optional → FMOD dylibs"]
    W --> S["steam: bundled dylib (bridge always on; --steam-dylib repairs)"]
    W --> B["build/engine (native)<br/>discover → lift → compile → link (build/noitaforge)"]
    B --> R["build/noitaforge — the runtime, made from YOUR noita.exe"]
    R --> X["Noita.app wrapper launches it with your save dir"]
    W --> T["build/wizard_progress.tsv<br/>machine-readable step status"]
    T --> GUI
```

| layer | what | where |
|---|---|---|
| Glass face | setup window: step status, one-click setup, file pickers, steam login sheet, Backends / Windows Saves / Save Manager cards | `tools/setup_gui/SetupApp.swift`, built by the `gui` verb of `tools/build.swift` |
| Backends card | graphics/audio backend pickers — Metal (Default) + Lifted FMOD (Default) with honest fallbacks; host GL, native and FMOD selectable | `tools/setup_gui/SetupApp.swift` (Backends) |
| Launcher face | native trampoline: points the runtime at the install, keeps display awake, logs; runs the glass window when the build is missing | `tools/launcher.swift`, shipped as `Contents/MacOS/NoitaForge` (setup bundle) and `Contents/MacOS/Noita` (the installed game app) |
| CLI face | `noitaforge.swift`: run · test · doctor · bench · ab · prof · play · mod · snapshot · cloud · save · cloudfetch · shot · determinism · app · fmod · steam · env (the usage text is the spec) | `tools/noitaforge.swift` |
| Wizard | the wizard: deps → game → sound → steam → build → repoint SDL → sign → install Noita.app | `tools/wizard.swift` → `build/native/wizard` (the only thing both faces drive) |
| Build | the native engine: discovery, memorder audit, regsum summaries, lifter, bridge generators, compile+link; parity-checked against the Python reference (`tools/engine_parity.swift`) | `engine/`, built by the `engine` verb of `tools/build.swift` |
| Assets | your licensed copy: GOG or Steam, Jan 25 2025 build; **never redistributed** | app-managed default under `~/Library/Application Support/noitaforge/game` (recorded in `~/Library/Application Support/noitaforge/noita`) |
| Persistence | game dir, saves/mod config, backend choices, launch logs, step progress | `~/Library/Application Support/noitaforge/noita`, `~/Library/Application Support/noitaforge/settings` (graphics/audio backend, exported by the launcher), `~/Library/Application Support/noitaforge/…`, `~/Library/Logs/noitaforge.log*` + `~/Library/Logs/noitaforge/setup.log`, `build/wizard_progress.tsv` |
| Ship | setup-app bundle (pipeline + native engine + SDL, no derived binary, no interpreter), DMG via CI | `tools/package.swift --setup-app`, `.github/workflows/release.yml` |

## Automated vs. human

Everything after you *possess* the files is scripted: sha-validation, depot detection and copy to
a permanent dir, `--steam-depot` (your logged-in Steam client does the download: clipboard +
console + wait, no credentials in this app), `--gog` unpacking via innoextract, `--fmod`
extraction, the optional Steamworks dylib validation, the whole build, and the SDL repoint +
codesign. Two things stay human by design — the account-bound downloads: a Steam depot pull needs
an authenticated session, a GOG installer needs a gog.com login. The wizard guides those two and
automates both sides of them.

## Test it fresh, by hand

1. **Glass window from the repo** (fastest look):
   `swift tools/build.swift gui && NOITAFORGE_PIPELINE=$PWD build/gui/Setup`
   Steps light up from the real `build/wizard_progress.tsv`; buttons run the real wizard.
2. **Bundled first-run** (what a user gets): `swift tools/package.swift --setup-app` then
   `open build/NoitaForge.app`. A freshly packed bundle has no runtime build, so the wrapper execs the
   glass window; finish setup there, open the app again, and it launches the game.
3. **CLI guidance path** (no install on disk): 
   `NOITAFORGE_NONINTERACTIVE=1 NOITAFORGE_GAME_DIR=/tmp/empty build/native/wizard`
   prints the exact commands for what is missing and exits 1 — the same guidance the window shows.
4. **Cold build, end to end** (≈7 min): in the glass window press *Set up Noita*, or
   `NOITAFORGE_PIPELINE=$PWD build/native/wizard --game-dir "$GAME" --yes`.
5. **Clean machine**: tag `v*` → CI builds the DMG (your Forcepoint DLP blocks local `hdiutil`);
   install on a Mac without the repo or the game and repeat step 2.

Machine-driven instead of by hand: the dev `gui-smoke` verb (tools/dev.swift,
via `swift tools/noitaforge.swift gui-smoke`) launches the window and drives it with
synthetic input (`tools/uievent.swift`) plus the accessibility tree (`tools/uiprobe.swift`) —
click the primary button, wait for the wizard's exit event in the user-folder log, check the
launch event — no human in the loop.

## Verified vs. open (2026-12-09)

- Verified: cold-build simulation inside the bundle (100,216 functions, 9 stubbed); SDL repointed
  to `@loader_path` with dylibs beside the binary, signed, launches to a window; glass window
  renders (system glass, live status), activates from a shell launch and from LaunchServices on a
  fresh bundle; **the whole first-run path end to end**: fresh bundle → glass window → synthetic
  click on the primary button → cold build inside the bundle → `wizard exit 0` in
  `~/Library/Logs/noitaforge/setup.log` → relaunch → game title screen from the bundle-built binary;
  the TTY-less dialog paths (osascript dialogs, folder picker) driven and dismissed via the
  accessibility tree; steam-depot sha gate rejected a wrong-build depot found on disk; GUI self-test
  (synthetic click on the primary button runs the wizard to its
  non-interactive exit, log events land) passes — then `tools/gui_smoke.sh`, now the dev
  `gui-smoke` verb; mod-cli install/enable/disable/remove cycle
  leaves no ghosts; save-side round-trips committed as `tools/selftest.swift` (28 checks, fixtures only —
  also run by CI and as check.swift's first step).
- Wizard questions are native glass cards over a stdin/stdout line protocol
  (`@@choice/@@confirm/@@text` render as in-window buttons/fields, `@@pickdir/@@pickfile`
  open an NSOpenPanel; answers go back one line on stdin; protocol lines print to a saved
  fd so `$(pick_dir)` captures never swallow them): the whole chain driven end to end with
  synthetic input — choice card → open panel → go-to-folder → Open → wizard continues to
  the build gate — plus the gui-smoke drive and the selftest suite passing.
- Wizard UX simplified (2026-12-09): one linear flow (game → build → optional extras), ONE
  question per decision (the old flow opened the Steam console and a folder picker at once), GUI
  = one primary button + a collapsed *Advanced* disclosure; the steam step now watches the
  download (start detection + size progress, resumable 30-min cap) instead of a silent 10-min wait.
- Open: the Steam-client depot download end to end (needs a logged-in Steam that owns the game;
  this machine's Steam serves a newer build than the pin, which the gate correctly rejects);
  one genuinely clean machine; 120 Hz/uncapped vsync A/B (`VSYNC-AB.md`).
