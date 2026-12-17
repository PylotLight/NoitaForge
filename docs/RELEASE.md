# Release: the published app

The canonical statement of the app idea, the locked decisions and the MVP definition lives in
`docs/APP-VISION.md`; this file is the release mechanics that follow from it.

Decisions locked 2026-12-09: **DMG + Homebrew cask**, **dependencies self-installed** where
possible. Signing has since landed (see “Signing” below): builds are signed with the project's
stable release identity — not Apple-notarized, so first launch is still right-click → Open (or
clear quarantine) until a Developer ID exists.

## What the app is

`swift tools/package.swift --setup-app` (CI compiles `tools/package.swift` to
`build/native/package` and runs the same verb) packages the setup app **and** ships the build
pipeline inside it (`Contents/Resources/pipeline`: tools, runtime sources, manifests, and the
prebuilt native helpers — no derived game artifacts). A clean machine then needs no repo clone:

1. First launch finds no game install or no build → the wrapper runs the native wizard
   (`Resources/pipeline/build/native/wizard`) behind the glass window; the shipped product runs
   no shell scripts at all.
2. The wizard guides: deps → your licensed Windows files (sha-checked against the engine's pinned
   builds) → Steam (your logged-in client does the download) or GOG (the app's own vendored
   innoextract unpacks it) → FMOD → build the runtime from your files → Noita installed as
   `~/Applications/Noita.app` → game dir recorded in
   `~/Library/Application Support/noitaforge/noita` (one plain line, never hand-edited).
3. Later launches exec the game as usual; the wizard skips every step whose precondition holds.

## The dependency line

- **Bundled, ships with the app:** the pipeline (our code + OSS: capstone, pefile, unicorn via
  the bundled interpreter), luajit, SDL2/SDL3 dylibs, FMOD dylibs when present, and the
  Steamworks dylib always (vendored: `third_party/steam` — P1.1; Steam needs no download
  step, `redistributable_bin` is the redistributable folder the Access Agreement names).
- **Cannot bundle, guided install:** Command Line Tools (`xcode-select --install`) — clang
  compiles the derived chunks; nothing else.
- **Cannot ship at all:** anything derived from the game — lifted C, chunk objects, the linked
  binary that contains them. The runtime is built on the user's machine from their licensed
  `noita.exe` (pinned by sha, so identical input for every user of that build, but their copy).

## Image builds on DLP-managed machines

Observed 2026-12-09: on a machine with Forcepoint DLP, `hdiutil create` was intercepted --
a disk image counts as removable media, so copying the bundle into it tripped containment
("files have been contained…"): the process hung and a partial `.dmg` was left on disk.
Re-checked 2026-12-16 for v0.2.0: local creation succeeded under
`NOITAFORGE_ALLOW_LOCAL_DMG=1` (43 MB UDZO, `hdiutil verify` VALID, attached to the release
and pinned by the cask) — the interception is intermittent, not absolute. The response:

- **CI is the canonical image builder.** `.github/workflows/release.yml` runs on a GitHub
  runner (no DLP agent), packages the setup app and attaches the DMG to the tagged release.
- **Local testing never mounts an image.** The `.app` bundle in `build/` runs directly; the
  wizard's first-run path is tested against it (bundled engine + SDL, build into the bundle).
- DMG creation is the packager's `dmg` verb (`build/native/package dmg <app> <out.dmg>`), run
  by CI. Locally the packager requires an explicit override (`NOITAFORGE_ALLOW_LOCAL_DMG=1`);
  the local route is proven (v0.2.0), CI stays the default while the agent's moods last.

## Asset setup automation (Steam/GOG): status

Upstream PR #8's manual steps (Steam console `download_depot 881100 881101`, ditto to a
permanent dir, the Steamworks dylib (now vendored: `third_party/steam`), GOG installer + innoextract) are automated by the
native wizard (`tools/wizard.swift`, shipped as `build/native/wizard`) around their edges:
depot detection plus a copy somewhere permanent,
`--steam-depot` (the user's *already logged-in Steam client* does the download: the wizard puts
`download_depot 881100 881101` on the clipboard, opens the console, and waits for the depot to
land on disk -- no steamcmd, no credentials anywhere in this app), `--gog` unpacking, and
`--steam-dylib` validation + install.

- **Credentials were removed on purpose (2026-12-09):** an earlier steamcmd route with env
  credentials was replaced by the Steam-client route above; the app never sees a Steam password.
- **Observed 2026-12-09:** the depot scan found a real depot on a dev machine and the sha gate
  rejected it -- Steam has moved past the pinned Jan 25 2025 build. The pin working as intended.
- The two account-bound downloads stay human by design (Steam's authenticated session, a gog.com
  login); everything on either side of them is scripted.
- **Logs:** the setup app tees everything the wizard prints to `~/Library/Logs/noitaforge/setup.log`
  (bounded, user folder like any Mac app); the bundled wrapper tees the headless wizard there too;
  game launches keep logging to `~/Library/Logs/noitaforge.log(.1-.5)`.

## Remaining release steps (not done yet)

1. ~~Bundle the interpreter~~ **Done differently: the build pipeline is native now** — `engine build`
   (Swift, vendored capstone) replaces `tools/build_all.py` and the venv entirely; the bundle ships
   `Resources/pipeline/build/engine`, and Command Line Tools are the only external dep. The Python
   tools stay in-tree as the parity reference (`tools/engine_parity.swift` is the native oracle driver).
2. **Bundle SDL headers+libs** — done for the setup app (`NOITAFORGE_SDL_PREFIX`, which the engine's
   `sdlConfig` honours), dropping Homebrew sdl2 from the build path.
3. **DMG:** the packager's `dmg` verb stages app + first-run README and runs `hdiutil create`;
   CI is the default, local creation proven with the override (v0.2.0, above).
4. **Cask formula** — the shared tap `PylotLight/homebrew-tap` (`brew tap PylotLight/tap`, then
   `brew install --cask noitaforge`); `Casks/noitaforge.rb` is regenerated on tagged releases by
   the compiled `tools/update_tap.swift` tool (CI, when the `HOMEBREW_TAP_TOKEN` secret is set).
   The DMG can be built without a tag: the release workflow also runs on `workflow_dispatch`, and
   every run uploads the image as an artifact.
5. **Signing:** builds sign with the stable `Fish Apps Release Signing` identity (leaf SHA-1
   `3B65EC2AB9001E90DD3A0A0AEBB832A8149F7165`) so download users prompt only once, including
   across updates. CI imports it from the `NF_SIGNING_P12_BASE64` + `NF_SIGNING_PASSWORD` secrets
   into an ephemeral runner keychain (fingerprint logged, secrets never printed); without the
   secrets it generates an ephemeral identity and warns. One-time owner setup and the full
   resolution order live in `docs/DEVELOPMENT.md` (“Keychain prompt avoidance”). Developer ID +
   notarization remains the proper long-term path; until then first launch is right-click → Open.
6. **Updates:** replace the app; the wizard rebuilds the runtime when `runtime/*.c` is newer
   than the build, so a new app bundle self-heals the derived part on next launch.

## Tagging policy

Updated 2026-12-16, replacing the earlier never-re-tag convention:

- Releases are tagged only on the user's go — patch tags normally, minor bumps when a
  release carries major feature work (v0.2.0, on the owner's call for the graphics/audio
  engine replacement). CI regenerates the cask on tag pushes (compiled
  `tools/update_tap.swift`).
- **v0.2.0 tagged 2026-12-16**: the owner's GUI/Steam review passed (the cont81 defaults
  below were heard and approved; the Windows saves import, Save Manager ops and the Setup
  GUI were exercised live), and the owner bumped the number — the graphics/audio engine
  replacement since v0.1.1 makes it a minor release, not a patch. v0.1.2 was tagged and
  re-cut as v0.2.0 before any publish, so the number stayed monotonic. The tagged CI run
  builds and attaches the DMG; review artifacts come from `workflow_dispatch` CI runs.
- **v0.2.1 tagged 2026-12-16**: the zero-download Steam release — the vendored
  Steamworks dylib ships in the bundle (the wizard's Steam step confirms it, the
  manual pick is repair-only), `noitaforge cloud achievements` lists the game's
  achievements through it, and the README/docs sweep lands. DMG route: the tag's
  CI run; if it starves or the packager's image write hangs on Forcepoint
  containment, the local `NOITAFORGE_ALLOW_LOCAL_DMG=1` retry lands it.
- **Next release carries the GPU compute sim** (on the owner's go): the experimental
  Metal sim of the live cell grid — `NOITAFORGE_SIM=gpu` runs it in real frames,
  writeback behind a second opt-in — plus the bench tooling (`noitaforge batch`, the
  Setup app's Bench view). The product page carries it as measured, not promised:
  +53 ms work/frame on the jungle uncapped, so the guest CPU path stays default.
- Re-tagging is allowed when cleanup or a bug fix needs it. Keep version numbers monotonic and,
  before reusing a number that has a published release, check the release assets and the cask.
- 2026-12-10 cleanup: v0.1, v0.1.2 and v0.1.3 were unused (no releases, and never pushed to
  origin) and were deleted locally. v0.1.0 and v0.1.1 remain, each with a published release and
  DMG asset; the cask pins the v0.1.1 DMG sha. (2026-12-16 update: v0.1.2 was tagged, then
  re-cut as v0.2.0 before publish — the next release is free to use v0.2.1.)

## Verification status

- **Cold-build simulation passed end to end** (2026-12-09): the bundle's own wizard with
  `--yes` ran discover → lift → compile → link inside `Resources/pipeline` (100,216 functions,
  9 stubbed, ~7 min), then the flags/noninteractive path reported up-to-date and exited 0.
  Each earlier simulation failure was a real clean-machine bug, now fixed: missing discover
  prerequisites, missing Khronos `gl.xml`, SDL header layout, `-lSDL2` naming.
- Post-build repointing verified: the bundle-built binary loads SDL via `@loader_path` with the
  dylibs beside it, ad-hoc signed, and launches to a window.
- Wizard noninteractive paths verified (empty dir guides and exits 1; configured machine
  completes; `NOITAFORGE_NONINTERACTIVE=1` with no build refuses and prints the exact command,
  by design).
- **GOG route verified end to end** (2026-12-10): window picker → vendored
  innoextract → pinned gog check → rebuild from the GOG exe → launch to the mods
  menu; the Steam install stays on disk as a backup dir for restores and A/Bs.
  The first GOG run exposed a real gap the Steam route masked: the GOG exe treats
  `FindFirstChangeNotificationW` failing as fatal, and once it succeeded the game's
  mod watcher waited on the handle with `WaitForMultipleObjects`, which did not
  exist. The runtime now implements the full event/wait set (CreateEvent/Set/Reset/
  Pulse, WSO/WMO over event, change-notification and thread handles) and the
  directory watcher; GOG passes the perfbench benchmark (1800 frames) too.
- **Audio verified on both routes** (2026-12-10): the native FMOD backend loads and
  the mix is real sound (recorded via `NOITAFORGE_AUDIO_WAV`, peak ~21% full scale).
  The runtime now logs `audio: native FMOD backend active` on success, so a silent
  report is diagnosable from the log alone; the dev tree carries `build/fmod_api`.
- **2026-12-10:** the whole product is native (wizard, launcher, installer in Swift; the shell is
  workshop-only); the verification gate is green after the port; the snowcave benchmark scenes hold
  a flat 60 fps (PLAN5 Phase 19); PGO measured at -6.8% work_ms on a dev build (PROFILE.md) and
  stays workshop-only; the guest setjmp/longjmp error path still exits loudly by design (README's
  honesty section) after a measured attempt to resume it crashed worse.
- **First-run path verified end to end** (2026-12-09): a freshly packed bundle (no runtime
  inside) opened via LaunchServices showed the glass window; a synthetic click on *Run full
  setup* ran the cold build inside `Resources/pipeline` (100,216 functions, 9 stubbed, ~4 min);
  `wizard exit 0` and the wizard's words landed in `~/Library/Logs/noitaforge/setup.log`;
  relaunching the app went straight to the game title screen from the bundle-built binary.
- TTY-less dialog paths verified (2026-12-09): osascript Yes/No dialogs and the folder picker
  render without a TTY and were answered/dismissed through the accessibility tree; the cancel
  path exits 1 with a clear message.
- GUI self-test `tools/gui_smoke.sh` passes 5/5 on an unlocked session (2026-12-10: it cannot run at
  the login window -- locked sessions neither realize app windows nor accept synthetic input); mod-cli install/enable/disable/remove leaves
  no ghosts in save configs; doctor and the CI lint replica are green.
- **Still untested:** the wrapper's wizard path on a genuinely clean machine (needs a machine
  without the install) and a real Steam-client depot download (needs a logged-in Steam; this
  machine's Steam serves a newer build than the pin, which the sha gate correctly rejects).
  A tagged CI release plus one clean-machine run closes the first; the second needs your Steam.
## Defaults changed (cont81, adopted)

- Audio default is **lifted-fmod (soft)**: the game's own FMOD
  drives the default output device; missing/stale 4-module artifact
  falls back to native audibly in the same launch, logged. Explicit
  env selection stays fail-closed.
- Graphics default is **Metal** (unset `NOITAFORGE_GL`); saved/env
  `gl` preserved; Metal init failure falls back to host GL honestly.
- Owner hearing on the cont81 witness passed and the defaults shipped
  in current builds. The owner's GUI/Steam review passed; v0.2.0 is
  tagged 2026-12-16 (minor bump on the owner's call — the engine
  replacement since v0.1.1).
