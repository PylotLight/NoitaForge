# Development

Everything the README promises works without reading this; this is for changing the code.

## Layout

| Path | What |
| --- | --- |
| `engine/` | the native pipeline in Swift: PE parsing, discovery, memory-ordering audit, register-preservation summaries, lifter, SDL2/OpenGL bridge generators, build orchestration. Built by the `engine` verb of `tools/build.swift` against vendored capstone. |
| `runtime/` | the C runtime the lifted code calls into: CPU state, filesystem HLE, SDL2 bridge, launcher |
| `tools/` | the Swift CLI (`noitaforge.swift`), setup wizard (`wizard.swift`), glass setup app (`setup_gui/`), launcher (`launcher.swift`), packaging, DMG, tests, and retained shell compatibility scripts |
| `third_party/` | luajit (built at build time), capstone (submodule), Khronos gl.xml |

## Build & verify

```sh
mkdir -p build/native
xcrun swiftc -O tools/build.swift -o build/native/build
build/native/build engine          # build the engine (needs swiftc from Command Line Tools)
./build/engine build              # lift + compile + link the runtime from your game (cached)
./build/engine build msvcp120     # one module
swift tools/selftest.swift        # save-side fixture round-trips; no game needed (CI runs it)
xcrun swiftc -O tools/noitaforge.swift -o build/native/noitaforge
build/native/noitaforge test      # full gate; delegates to tools/check.swift (parity-proven cont85)
xcrun swiftc -O tools/engine_parity.swift -o build/native/engine-parity
build/native/engine-parity        # native vs Python reference on the real install
```

The Python tools under `tools/*.py` are kept in-tree as the **parity reference** for the engine:
`tools/engine_ref.py` dumps discovery, the memory-ordering audit, regsum summaries and every lifted
function, and the harness diffs both sides on your install. A scratch `msvcp120` comparison matched
the shell oracle's output and exit status: instruction, memory-order and register dumps matched,
while lift differences remain. The oracle reports those differences; wrapper parity does not mean
that the implementations are byte-identical.

The Swift build driver's removed-output checks and an earlier setup packager bundle-tree/signature
comparison passed against their shell counterparts. The bundle subsequently gained build-driver
fallback inputs, so that tree comparison predates the current bundle layout. The coordinator
reports 28/28 dispatcher parity cases, but
the current Swift dispatcher intentionally still invokes shell targets for several verbs. The
shell scripts are retained pending the deletion tranche; see [TOOLING-INVENTORY.md](TOOLING-INVENTORY.md).

The full gate lifts from your licensed `noita.exe`, so it can't run in public CI; run it against the
Steam install with:

```sh
NOITAFORGE_GAME_DIR="$HOME/Library/Application Support/noitaforge/game-steam-backup" swift tools/check.swift
```

`check.swift` is the native full gate (wiring + gate parity complete cont85); the dispatcher's `test` verb routes to it.

For benchmark tooling, compile `tools/dev.swift` to `build/native/dev` and use
`build/native/dev perfbench <install|remove|run> <target> [out]`. The native dev verbs use their
internal benchmark runner; `tools/pgo.swift` invokes the compiled dev binary for training.
PGO routing was checked with fixture helpers, not a live training run.

## How the build works

`engine build` runs: per-module discovery → memory-ordering audit → register-preservation summaries
(msvcp120 first; noita's externs read its cache) → chunked lift (128 round-robin chunks) →
`decls.h`/`table.c`/bridge generators → parallel clang (`-O2`, ThinLTO) → luajit → three links
(harness, bench, launcher). Lift chunks cache on (starts, params, `LIFT_VERSION`); objects cache on
source content **and** compile flags; register-preservation summaries cache per engine build and
lift across all cores (cold ~18 s, was 68 s); a warm build is link-only. `@@build <pct> <stage> <detail>`
lines on stdout drive the glass app's progress bar.

## Environment & state

| Name | Meaning |
| --- | --- |
| `NOITAFORGE_GAME_DIR` | the folder with `noita.exe` (env → `~/Library/Application Support/noitaforge/noita` → app-managed default under `~/Library/Application Support/noitaforge/game`) |
| `NOITAFORGE_SAVE` | the game's save root — the dir holding `save00` (last component must be `Nolla_Games_Noita`, the name the guest appends to LocalLow); the runtime honours it, so benchmark runs can stay off your playthrough |
| `NOITAFORGE_NONINTERACTIVE=1` | print the exact commands for anything unsatisfied; never dialog |
| `NOITAFORGE_PIPELINE` | which tree the wizard builds in (the bundle sets it) |
| `NOITAFORGE_FMOD` | directory to dlopen the FMOD dylibs from (the bundle's Frameworks; the runtime also looks beside the binary) |
| `NOITAFORGE_STEAM` | directory to dlopen `libsteam_api.dylib` from; `off` disables the Steam bridge |
| `NOITAFORGE_VSYNC` | `late` (default: our own display-link pacing) or `sdl` (SDL's pacing, escape hatch) |
| `NOITAFORGE_AUDIO` | engine choice: `lifted-fmod` (USB default since cont81: the game's own FMOD, translated, to the default output device), `native`, `fmod`. Unset resolves lifted-fmod **soft**: sh/launcher/binary preflight fall back to native with a logged reason when the 4-module artifact is unavailable. An explicit env value is **hard** (fail-closed). Saved settings keep their meaning. |
| `NOITAFORGE_AUDIO_MODE` / `NOITAFORGE_AUDIO_SOFT` | derived keys the resolvers re-derive on every launch (never inherited): `lifted-fmod` mode + `SOFT=lifted-fmod` marks the soft production path (default output device, uncapped, gain default −6 dB). Stale exported values are cleared and rederived. |
| `NOITAFORGE_LIFT_OUTPUT` | diagnostic lifted output only: `m4b-auhal` + `NOITAFORGE_LIFT_AUHAL_DEVICE_UID|_DEVICE_ID` + `NOITAFORGE_LIFT_SUPERVISOR_DEADLINE_S` [5,300] + optional `NOITAFORGE_LIFT_AUHAL_SESSION_CAP_S` [1,300] (default 60). Unset in production (soft path needs none of these). |
| `NOITAFORGE_LIFT_AUHAL_GAIN_DB_MILLI` | lifted gain in milli-dB, strictly validated integer in [−24000, 0]; malformed/empty/out-of-range fails closed. Default −6000 production (−24000 diagnostic/null). |
| `NOITAFORGE_GL` | graphics backend: `metal` is the default since cont81 (unset → Metal, honest GL fallback if Metal init fails); `gl` selects host OpenGL. Saved/env choices preserved. `NOITAFORGE_GL_SOURCE` reports origin (env/saved/default). |
| `NOITAFORGE_MOUSE_TRACE` | env-gated cursor/present instrumentation (window/drawable/scale, polled motion, cursor hotspot, glViewport, Metal viewport rects, fb=0 present draws). Default off. |

The wizard writes the game dir to `~/Library/Application Support/noitaforge/noita`, one plain line;
nothing is ever hand-edited. Setup logs live in `~/Library/Logs/noitaforge/setup.log`; the game logs
to `~/Library/Logs/noitaforge.log(.1-.5)`.

## Releasing

Tag `v*` → CI (`.github/workflows/release.yml`) packages the setup app, attaches
`NoitaForge-setup.dmg` to the GitHub release and refreshes the Homebrew tap
(`PylotLight/homebrew-tap`, cask `noitaforge`). Local `hdiutil create` is blocked by Forcepoint DLP
on dev machines, so CI is the canonical image builder; the same workflow also runs on
`workflow_dispatch`, and every run uploads the DMG as an artifact — test the image without a tag
from **Actions → release → Run workflow**. CI compiles `tools/build.swift` for prerequisites and
`tools/package.swift` for the setup bundle and `dmg` verb; the packager refuses local DMG creation
unless explicitly overridden with `NOITAFORGE_ALLOW_LOCAL_DMG=1`.

The tap cask is generated by the compiled `tools/update_tap.swift` tool, which CI runs on tag pushes when the
`HOMEBREW_TAP_TOKEN` secret is set (a token with access to the tap repo); without the secret it
prints the version/sha and leaves the tap alone. Use its `--dry-run` option to inspect the cask
without a network write.

The release runner needs a macOS 26 SDK: the setup window uses `.glassEffect`, which macOS 15's
SDK predates. Hence `runs-on: macos-26`.

## Steam integration

The bridge (runtime/steam.c) dlopens the user's libsteam_api.dylib and forwards the interfaces the
Steam build imports: user, friends, utils, remote-storage cloud queries, user stats (every
achievement store is logged) and UGC (Workshop). The overlay is injected by the Steam client, so
the launcher sets DYLD_INSERT_LIBRARIES to the client's gameoverlayrenderer.dylib for Steam builds
(NOITAFORGE_OVERLAY=off opts out) and keeps caffeinate beside the game rather than wrapping it:
caffeinate drops DYLD_* variables. The game's own AutoCloud does not work on macOS — its Steam
cloud config defines no macOS sync path, so the client never syncs the native install's saves.

App-managed cloud sync fills that gap (`tools/steam_sync.swift`, compiled as
`build/native/steam-sync-wrapper`):
a standalone native helper (tools/steam_sync.c) dlopens the same user-supplied dylib, initializes
Steamworks for appid 881100 on its own (the SteamAppId/SteamGameId env vars carry the appid; no
steam_appid.txt needed), and mirrors the save directory through ISteamRemoteStorage. The game and
runtime/steam.c are never involved. Remote files are named `nf-<percent-encoded save-relative
path>`; a reserved `nm-files` manifest (rel/size/timestamp per line) is published with every sync,
because this dylib/client pair cannot enumerate the cloud by name (GetFileNameAndSize never
returns a name) and GetQuota segfaults in the client — so quota is handled by failing writes and
`list` reflects the manifest. `sync` is a pull-first merge (downloads before uploads, nothing
deleted); `pull` restores from the manifest (snapshotted first, like save-snapshot's restore);
`prune --yes` deletes cloud files whose local save is gone; `probe` point-probes names
read-only. Sync only while the game is closed — the wrapper refuses otherwise. Windows AutoCloud
names are not visible through the tested macOS RemoteStorage API; see the account-specific
probe and manual transfer procedure below. Fixture parity covered the wrapper's usage, forwarding,
probe and game-running guard paths; the Swift dispatcher's `cloud` verb still routes to the retained
`steam-sync.sh` until dispatcher wiring is migrated.

### Windows save transfer (one-time)

On 2026-12-16, a read-only probe of the tested account found 65 NoitaForge `nf-`
files plus its manifest. The tested Windows AutoCloud names, including
`Nolla_Games_Noita/save00/player.xml` and `save_shared/config.xml`, all returned
`exists=0`. This is account-specific evidence, not proof about every Windows
account. Steam's web Remote Storage page accesses the same server storage; it
does not provide extra files for this account.

For a one-time transfer, copy the Windows `Nolla_Games_Noita` directory
(containing both `save00/` and `save_shared/`) to the Mac, close the game, and
run:

```text
xcrun swiftc -O tools/steam_sync.swift -o build/native/steam-sync-wrapper
build/native/steam-sync-wrapper import /path/to/Nolla_Games_Noita
```

Import snapshots the current Mac save root, stages both directories, verifies
file counts and sizes, then replaces those directories. The snapshot is retained;
the tool attempts rollback if installation fails. The existing native
`build/native/noitaforge-save` snapshot helper must be built first (for example,
with `build/native/build gui`). To transfer the other way:

```text
build/native/steam-sync-wrapper export /path/to/destination-folder
```

Export creates `Nolla_Games_Noita` inside that folder and refuses to overwrite
an existing one. Both commands require the game to be closed. After the one-time
file transfer, use NoitaForge's app-managed cloud sync for subsequent Mac saves;
it does not automatically synchronize the Windows game's AutoCloud namespace.

## Troubleshooting

- **"not a supported build"** — your `noita.exe` isn't one of the two verified builds. On Steam:
  Properties → Installed Files → Verify integrity (and leave beta branches). On GOG: download the
  current offline installer. The pipeline is address-bound; a different binary is refused, not guessed.
- **No sound** — there is no silent backend (stub removed cont85): every launch logs its actual
  backend (`lifted-fmod`, native, or an honest fallback line) in `~/Library/Logs/noitaforge.log`;
  an invalid `NOITAFORGE_AUDIO` value warns and falls back audibly, never silently.
- **The build felt slow the first time** — it compiles ~400 MB of generated C. Later builds reuse
  cached analysis and objects and are close to instant.
- **Logs** — `~/Library/Logs/noitaforge.log` for the game, `~/Library/Logs/noitaforge/` for setup.

## Known gaps

- `--slots` is not ported to the engine yet (Python reference only).
- Nine unsupported functions are stubbed (counted, never guessed).
- Guest `setjmp`/`longjmp` error paths (libpng/libjpeg-style) end the run with a logged message
  instead of resuming: resuming needs lifter-level support that doesn't exist yet, and a wrong
  resume crashes worse than the honest exit (both paths were tried and measured; the exit won).
- Game data lives outside the `.app` by design: the runtime streams `data/` from the game folder at
  play time, and writable state (config, mods, logs) must stay out of any bundle. Bundling read-only
  data into the app is a considered opt-in, not the default.
