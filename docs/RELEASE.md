# Release: the published app

The canonical statement of the app idea, the locked decisions and the MVP definition lives in
`docs/APP-VISION.md`; this file is the release mechanics that follow from it.

Decisions locked 2026-12-09: **DMG + Homebrew cask**, **unsigned** (right-click → Open until a
Developer ID exists), **dependencies self-installed** where possible.

## What the app is

`tools/package_app.sh --bundle-pipeline` wraps `build/mina4mac` in `Noita.app` **and** ships the
build pipeline inside it (`Contents/Resources/pipeline`: tools, runtime sources, luajit,
manifests — no derived artifacts). A clean machine then needs no repo clone:

1. First launch finds no game install or no build → the wrapper runs `tools/first_run.sh`.
2. The wizard guides: deps → your licensed Windows files (sha-checked against `tools/pe.py`
   BUILDS) → optional FMOD → build the runtime from your files → game dir recorded in
   `~/.mina4macrc` (no hand-edited config, ever).
3. Later launches exec the game as usual; the wizard skips every step whose precondition holds.

## The dependency line

- **Bundled, ships with the app:** the pipeline (our code + OSS: capstone, pefile, unicorn via
  the bundled interpreter), luajit, SDL2/SDL3 dylibs, FMOD/Steam dylibs when present.
- **Cannot bundle, guided install:** Command Line Tools (`xcode-select --install`) — clang
  compiles the derived chunks; nothing else.
- **Cannot ship at all:** anything derived from the game — lifted C, chunk objects, the linked
  binary that contains them. The runtime is built on the user's machine from their licensed
  `noita.exe` (pinned by sha, so identical input for every user of that build, but their copy).

## Image builds on DLP-managed machines

Observed 2026-12-09: on a machine with Forcepoint DLP, `hdiutil create` was intercepted --
a disk image counts as removable media, so copying the bundle into it tripped containment
("files have been contained…"): the process hung and a partial `.dmg` was left on disk.
The response is not to fight the agent:

- **CI is the canonical image builder.** `.github/workflows/release.yml` runs on a GitHub
  runner (no DLP agent), packages the setup app and attaches the DMG to the tagged release.
- **Local testing never mounts an image.** The `.app` bundle in `build/` runs directly; the
  wizard's first-run path is tested against it (bundled venv + SDL, build into the bundle).
- `tools/make_dmg.sh` remains for machines without a DLP agent (and for CI's convenience);
  its header carries the warning.

## Remaining release steps (not done yet)

1. **Bundle the interpreter:** a CPython 3.13 (arm64) with capstone/pefile/unicorn inside
   `Resources/pipeline`, so even `uv`/system python is optional; the wizard already prefers it.
2. **Bundle SDL headers+libs** and teach `tools/build_all.py` a `MINA4MAC_SDL_PREFIX` fallback,
   dropping Homebrew sdl2 from the build path (then CLT is truly the only external dep).
3. **`tools/make_dmg.sh`:** stage app + a first-run README, `hdiutil create`.
4. **Cask formula** for the tap repo, url/sha256 pointing at the DMG release.
5. **Signing:** unsigned for now (Gatekeeper: right-click → Open, once). Revisit with a
   Developer ID + notarization when there is an account for it.
6. **Updates:** replace the app; the wizard rebuilds the runtime when `runtime/*.c` is newer
   than the build, so a new app bundle self-heals the derived part on next launch.

## Verification status

- Wizard: both paths verified noninteractive (empty dir guides and exits 1; configured machine
  reports complete and exits 0). Interactive dialog paths are written but not exercised here —
  they need a GUI session without a TTY.
- Bundled app: repacked and smoke-tested (launches to a window; pipeline present; wrapper
  syntax ok). The wrapper's wizard path on a genuinely clean machine is untested: it needs a
  machine without the install, which this one is not.