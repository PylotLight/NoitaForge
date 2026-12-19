# App vision — the canonical shared reference

> Why this file exists: the app idea has been stated across many sessions; this doc captures it
> plus every locked decision, so ongoing work stays on the same page without re-explaining.
> Update it in place; do not fork the truth into chat or new docs. Supersedes nothing, but
> `docs/ROADMAP.md` and `docs/TRACK3-TRACK4-STRATEGY.md` are historical and disclaimed.

## The idea, as stated

One packaged Mac app that runs all of noitaforge for the user — licensed-file setup, runtime
build, mod management, save snapshots, the in-game fps counter, benchmarks — **without a repo
clone and without a Terminal for normal play**. Audience: technical and non-technical alike.

Culture constraints that shape every choice below:

- **CLI-first, transparent**: every step the app automates is also a readable script a user can
  run and edit themselves. No opaque build processes, no mysterious binaries. A GUI comes only
  after the engine stabilizes and demand shows.
- **The legal/technical line**: game assets (`noita.exe`, `data.wak`) and anything *derived*
  from them (lifted C, chunk objects, the linked runtime that contains them) are not
  redistributable. The app uses the user's own licensed install in place, and builds the
  derived runtime on their machine from their `noita.exe` (sha-pinned builds, so identical
  input for every user of a given build — but their copy).

## Locked decisions

| date | decision |
|---|---|
| 2026-12-09 | Distribution: **DMG (GitHub Releases) primary + Homebrew cask** for tinkerers |
| 2026-12-09 | Signing: **unsigned** (Gatekeeper: right-click → Open, once) until a Developer ID exists |
| 2026-12-09 | Dependencies: **self-installed where possible** — CLT via the guided Apple dialog; brew for the rest |
| 2026-12-09 | MVP packaging: **bloated-but-complete** — ship everything the clean-machine flow needs so the PoC proves the whole path; slimming is a later phase, not a gate |
| 2026-12-09 | Distribution home: **GitHub** (releases carry the DMG; the repo carries source; cask tap later) |

## MVP definition — what "done" means for the PoC

On a clean Mac (no repo, no game install, no build tools beyond what the wizard installs):

1. Install the app: drag from the DMG (or `brew install --cask` later).
2. First launch: the wizard (`tools/wizard.swift`, bundled as a native binary via
   `package.swift --bundle-pipeline`) walks deps → licensed Windows files (Steam console copy
   or GOG offline installer, sha-checked) → optional FMOD → build the runtime from the user's
   exe → record the game dir in `~/Library/Application Support/noitaforge/noita`.
3. Play: the game launches; the menu-bar handle reads **Noita**; log rotation works.
4. The other features are reachable without a clone: mod presets (`mod-cli`), save snapshots,
   `doctor`, benchmarks (`perfbench`, `perfab`, `ab_vsync`), `shot`.
5. Update story: replace the app; the wizard rebuilds the derived runtime whenever
   `runtime/*.c` is newer than the build, so a new bundle self-heals on next launch.

Explicit MVP non-goals: notarization, auto-update, GUI beyond dialogs, cask automation,
removing Python, bundling the interpreter (that is phase 1 below — MVP may use uv/system
python when present and guide when not).

## Later phases, in rough order

1. **Bundle the interpreter**: CPython 3.13 (arm64) + capstone/pefile/unicorn inside
   `Resources/pipeline`; the wizard already prefers it when present. Removes the
   uv/system-python question entirely.
2. **Bundle SDL headers+libs** and teach the engine build a `NOITAFORGE_SDL_PREFIX`
   fallback → Homebrew sdl2 leaves the build path → **CLT is the only external dependency**.
3. **Slim the per-user build** if phase 1-2 prove fragile: prebuilt runtime objects (our code,
   shippable), frozen tooling, or both — measured against bundle size and build time.
4. **Native rewrite of the lifter: currently rejected.** It is months of work on the most
   intricate code in the repo and clang stays either way; the Python friction it causes is
   solved by shipping the interpreter, not by rewriting the analysis.
5. **Long-term architecture note**: a runtime x86 emulator/JIT would let a shipped binary
   simply *load* user assets with no local build at all. Multi-year project; parked, not planned.
6. **GUI layer: native NSH glass app** (supersedes the SwiftUI face, which superseded the
   GPUIX candidate on 2026-12-09). The shipped face is `app/` — TSX over NSH, packaged to
   `build/nsh/NoitaForge.app`. The earlier SwiftUI app (`tools/setup_gui/SetupApp.swift`) was
   fully ported, validated and removed for v0.3.0; NSH reproduces the system glass
   (`.glassEffect`, behind-window vibrancy, hidden unified title bar) and is headless-tested.
   It shells out to the *same* wizard the CLI runs and speaks its machine-readable `@@`
   protocol, so CLI-first culture survives the GUI. GPUIX (github.com/remorses/gpuix,
   Apache-2.0, React/Solid over Zed's GPUI) remains the cross-platform candidate if a non-macOS
   face is ever wanted; it was set aside because this app is macOS-only and NSH is already the
   app's runtime host. An earlier note in this project's history called GPUIX fabricated; that
   note was wrong and is corrected here (repo: remorses/gpuix, ~3.1k stars).

## Feature inventory (exists today)

| feature | tool | state |
|---|---|---|
| Asset setup | `tools/wizard.swift` (`--steam-depot`, `--gog`, `--steam-dylib`), README paths | done |
| Runtime build | `engine build` (Swift), wizard step 4, staleness self-heal | done |
| Mod management | `noitaforge-mod` (build/native; install/remove/enable/disable/presets) | done |
| Save snapshots | `noitaforge-save` (replaced the retired `save-snapshot.sh`; queue item 7) | done |
| On-screen fps counter | `tools/fps_counter` (verified on screen); `NOITAFORGE_FPS` built-in | done |
| Benchmarks / A-B | dev verbs `bench`, `ab`, `prof`, `play` (`tools/dev.swift`) | done |
| Diagnostics | `noitaforge.swift doctor` (dev verb) | done |
| Packaging | `package.swift --bundle-pipeline`, wizard wrapper hook | done |
| DMG / cask / signing | `package.swift dmg`, cask formula, `Fish Apps Release Signing` identity | done — notarization pending |
| Docs | `MOD-API`, `TESTING`, `RELEASE`, `IDEAS-AND-PITCHES`, `VSYNC-AB`, this doc | done |

## Open questions / watch items

- ~~The wrapper's wizard path and the interactive dialog paths are untested~~ — both tested
  2026-12-09: the bundle's first-run path ran end to end (glass window → synthetic click →
  cold build inside the bundle → relaunch → game window), and the TTY-less dialog paths
  (osascript Yes/No dialogs, folder picker) were driven and dismissed via the accessibility
  tree. Still open: one genuinely clean machine (no install, no repo) and a real Steam-client
  depot download (needs a logged-in Steam; this machine's Steam serves a newer build than the
  pin, which the sha gate correctly rejects).
- Unsigned Gatekeeper flow needs a first-run README inside the DMG (right-click → Open).
- The 120 Hz / uncapped vsync claim is still open (`docs/VSYNC-AB.md`).
- Steam API save-sync feasibility: raised early, never investigated — candidate for later.

## Changelog

- 2026-12-09: created. Captures the app idea, the locked decisions table, the MVP definition,
  the slimming phases, and the feature inventory from the ongoing sessions.
- 2026-12-09: corrected — GPUIX is real (remorses/gpuix); the earlier "fabricated framework"
  note was wrong. GPUIX named as the GUI layer for the wizard/companion, after the MVP PoC.
- 2026-12-09: GUI layer decided — native SwiftUI glass app (`tools/setup_gui`), GPUIX kept on
  record as the cross-platform candidate only. First build verified on screen: glass panels, live
  wizard status, bundled into Noita.app and launched via LaunchServices from a fresh bundle.
- 2026-12-19: GUI layer replaced — the whole companion ported to NSH under `app/` (TSX, strict,
  headless-tested) and packaged to `build/nsh/NoitaForge.app`; the SwiftUI app was validated on a
  feature branch and removed. Glass/vibrancy, the unified title bar and the wizard's `@@` protocol
  all carry over. See app/README.md.