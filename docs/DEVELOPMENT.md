# Development

Everything the README promises works without reading this; this is for changing the code.

## Layout

| Path | What |
| --- | --- |
| `engine/` | the native pipeline in Swift: PE parsing, discovery, memory-ordering audit, register-preservation summaries, lifter, SDL2/OpenGL bridge generators, build orchestration. Built by the `engine` verb of `tools/build.swift` against vendored capstone. |
| `runtime/` | the C runtime the lifted code calls into: CPU state, filesystem HLE, SDL2 bridge, launcher |
| `tools/` | the Swift CLI (`noitaforge.swift`), setup wizard (`wizard.swift`), launcher (`launcher.swift`), packaging, DMG and tests — all native Swift; no shell scripts remain in `tools/` |
| `app/` | the macOS companion: TSX over NSH (strict, headless-tested), packaged to `build/nsh/NoitaForge.app`. Replaced the SwiftUI setup app, which was removed. See `app/README.md` |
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
reports 28/28 dispatcher parity cases, and every route is native now: the shell scripts were
deleted in the cont-deletion tranche (630929a) — `test` routes to `tools/check.swift`, `app` to
`tools/package.swift`, `cloud` to the steam-sync-wrapper, the dev verbs to `tools/dev.swift`.
End state: [TOOLING-INVENTORY.md](TOOLING-INVENTORY.md).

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
| `NOITAFORGE_STEAM` | directory to dlopen `libsteam_api.dylib` from; `off` disables the Steam bridge. Unset: the launcher points it at the bundled copy (`Contents/Frameworks`, then `Resources/pipeline/build/steam_api`); source runs fall back to `<exe-dir>/steam_api` — `build/steam_api`, which `tools/build.swift` stages from `third_party/steam` (the vendored Steamworks dylib: manifest + license grant there; P1.1, no download step) |
| `NOITAFORGE_VSYNC` | `late` (default: our own display-link pacing) or `sdl` (SDL's pacing, escape hatch) |
| `NOITAFORGE_AUDIO` | engine choice: `lifted-fmod` (USB default since cont81: the game's own FMOD, translated, to the default output device), `native`, `fmod`. Unset resolves lifted-fmod **soft**: dispatcher/launcher/binary preflight fall back to native with a logged reason when the 4-module artifact is unavailable. An explicit env value is **hard** (fail-closed). Saved settings keep their meaning. |
| `NOITAFORGE_AUDIO_MODE` / `NOITAFORGE_AUDIO_SOFT` | derived keys the resolvers re-derive on every launch (never inherited): `lifted-fmod` mode + `SOFT=lifted-fmod` marks the soft production path (default output device, uncapped, gain default −6 dB). Stale exported values are cleared and rederived. |
| `NOITAFORGE_LIFT_OUTPUT` | diagnostic lifted output only: `m4b-auhal` + `NOITAFORGE_LIFT_AUHAL_DEVICE_UID|_DEVICE_ID` + `NOITAFORGE_LIFT_SUPERVISOR_DEADLINE_S` [5,300] + optional `NOITAFORGE_LIFT_AUHAL_SESSION_CAP_S` [1,300] (default 60). Unset in production (soft path needs none of these). |
| `NOITAFORGE_LIFT_AUHAL_GAIN_DB_MILLI` | lifted gain in milli-dB, strictly validated integer in [−24000, 0]; malformed/empty/out-of-range fails closed. Default −6000 production (−24000 diagnostic/null). |
| `NOITAFORGE_GL` | graphics backend: `metal` is the default since cont81 (unset → Metal, honest GL fallback if Metal init fails); `gl` selects host OpenGL. Saved/env choices preserved. `NOITAFORGE_GL_SOURCE` reports origin (env/saved/default). |
| `NOITAFORGE_MOUSE_TRACE` | env-gated cursor/present instrumentation (window/drawable/scale, polled motion, cursor hotspot, glViewport, Metal viewport rects, fb=0 present draws). Default off. |
| `NOITAFORGE_NATIVE_AUDIO_OUT` | lifted-shadow output enable: shadow lifted-FMOD stays silent unless this is set (any value; an explicit user value is respected). The native backend renders only when it is set. |
| `NOITAFORGE_LIFT_PCM_HASH_FRAMES` | PCM checksum tap limit for offline equivalence checks: unset = full stream, `0`/`off` = off, `>0` = first N frames. |
| `NOITAFORGE_LIFT_PCM_TAP_FILE` | env-gated WAV tap output path for offline PCM comparison (off by default; opened write/create/truncate when set). |
| `NOITAFORGE_LIFT_AUHAL_HIGH_WATERMARK_FRAMES` | AUHAL high-watermark experiment knob, clamped [256, 8192]; default 8192 (capacity-bound). |

The wizard writes the game dir to `~/Library/Application Support/noitaforge/noita`, one plain line;
nothing is ever hand-edited. Setup logs live in `~/Library/Logs/noitaforge/setup.log`; the game logs
to `~/Library/Logs/noitaforge.log(.1-.5)`.

## Releasing

Tag `v*` → CI (`.github/workflows/release.yml`) packages the setup app, attaches
`NoitaForge-setup.dmg` to the GitHub release and refreshes the Homebrew tap
(`PylotLight/homebrew-tap`, cask `noitaforge`). Forcepoint DLP on dev machines intermittently
intercepts `hdiutil create`, so CI is the canonical image builder; the same workflow also runs on
`workflow_dispatch`, and every run uploads the DMG as an artifact — test the image without a tag
from **Actions → release → Run workflow**. CI compiles `tools/build.swift` for prerequisites and
`tools/package.swift` for the setup bundle and `dmg` verb; local DMG creation requires
`NOITAFORGE_ALLOW_LOCAL_DMG=1` (proven for v0.2.0 when the agent stays out of the way).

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
read-only; `achievements` lists the game's achievements and their achieved states (read-only —
the shipped P1.5 proof: `GetNumAchievements`/`GetAchievementName`/`GetAchievement` via the
dylib's exports, `RequestCurrentStats` best-effort through the interface's vtable slot 0, which
this dylib has no top-level export for). Sync only while the game is closed — the wrapper
refuses otherwise. Windows AutoCloud
files exist server-side but are platform-gated (`platformstosync2=1` in
`remotecache.vdf`): the RemoteStorage API does not surface them on macOS, and calling
`ISteamRemoteStorage_SetSyncPlatforms(name, 7)` per file currently returns false with
`FileExists` still 0 (tested 2026-12-16, see below) — so they are not yet importable
through the API on this client/dylib pair. Fixture parity covered the wrapper's usage, forwarding,
probe and game-running guard paths; the Swift dispatcher's `cloud` verb routes to this wrapper
(`steam-sync-wrapper`, built by `build.swift gui` — there is no shell wrapper left).

### Keychain prompt avoidance (marker file + stable signing identity)

Status reads never touch the Keychain. Presence/age come from a
non-secret marker at `~/Library/Application Support/noitaforge/cloud-session.json`
(`{modified, account, service}`, mode 0600), rewritten by every
successful cookie save/read in `tools/cloudfetch_core.swift` and cleared
on logout. The Setup app's Steam Cloud card reads only the marker at
launch/refresh; the actual cookie is touched only on explicit
login/fetch/download/session actions. Saves set an ACL trusting this
executable plus its Setup/cloudfetch siblings (dev and bundle layouts),
so cross-binary reads prompt at most once.

Rebuilds used to re-prompt on every launch because ad-hoc signing
changes the cdhash each build. `sign()` in `tools/build.swift` and
`tools/package.swift` now resolves a stable codesigning identity, in
order: `$NF_SIGNING_IDENTITY` → the dedicated
`Fish Apps Release Signing` identity → `Lochy Local Code Signing`
(this machine's older local identity; its private key cannot be
exported, so it is now only a fallback) → first listed codesigning
identity → a bootstrap-generated `NoitaForge Local Signing` self-signed
cert stored only under
`~/Library/Application Support/noitaforge/signing/` (0600, never in the
repo; `.gitignore` backstops `*.p12`/`signing/` in-tree) → ad-hoc with
a warning. The p12 password is used only at import time (CI secret
input / local `security import`); it is never stored by the build. If
the release identity's password is lost, regenerate a new identity and
re-upload the secrets — download users then re-prompt once (new leaf).
Repository builds on the owner's machine now sign with
`Fish Apps Release Signing` (leaf SHA-1
`3B65EC2AB9001E90DD3A0A0AEBB832A8149F7165`; verify with
`codesign -dvv` → `Authority=` plus `security find-identity -p
codesigning`), dev and bundle alike, stable across rebuilds.

Release CI signs with a dedicated stable identity so download users
prompt only once, including across updates. One-time owner setup:
generate a dedicated self-signed `Fish Apps Release Signing`
code-signing cert (or export any identity whose private key *can* be
exported — Keychain Access → right-click the certificate → Export;
the Lochy identity itself refuses export, and so does the first
`NoitaForge Release Signing` key — the family identity's pem/p12/
password are kept under `~/.certs/fish-signing-*`, so re-exports never
depend on the keychain), base64-encode the `.p12`,
then set the secrets, e.g.
`ghp secret set NF_SIGNING_P12_BASE64 --repo PylotLight/NoitaForge < signing.p12.b64`
and `ghp secret set NF_SIGNING_PASSWORD --repo PylotLight/NoitaForge`.
The same p12 feeds the other fish apps' `CSC_LINK`/`CSC_KEY_PASSWORD`
secrets (Blobfish, Rowfish, Surffish) — regenerate under `~/.certs` and
re-upload all four repos together so every app keeps one identity. The workflow imports it into an ephemeral runner keychain (partition
list set, fingerprint logged without secrets) and `sign()` resolves it
via job-level `NF_SIGNING_IDENTITY` (repo variable
`NF_SIGNING_IDENTITY` overrides the default
`Fish Apps Release Signing`; the exported cert's CN must match). With
no secrets set, CI generates an ephemeral identity per run and warns —
users may re-prompt per release until the secrets exist. The app's
bundle identifier must never change (the designated requirement
includes it); Developer ID signing with a real team remains the proper
long-term path. Residual prompts: the first login/fetch after this
upgrade (old Keychain item ACL), the first codesign use of a freshly
bootstrapped identity, and any download signed ad-hoc/ephemerally —
each is a one-time “Always Allow”.

### Windows save transfer (one-time)

On 2026-12-16, a read-only probe of the tested account found 65 NoitaForge `nf-`
files plus its manifest. The tested Windows AutoCloud names, including
`Nolla_Games_Noita/save00/player.xml` and `save_shared/config.xml`, all returned
`exists=0`. This is account-specific evidence, not proof about every Windows
account. Steam's web Remote Storage page accesses the same server storage; it
does not provide extra files for this account.

Update (2026-12-16, coordinator-verified): the Windows saves **do exist
server-side** — `remotecache.vdf` on this machine lists 798
`Nolla_Games_Noita/…` entries with `root=12` (864 total including our 66
`nf-` files; the SteamCloudFileManager app lists the same set). The earlier
`exists=0` probe results were the platform gate, not absence: the files are
Windows-platform AutoCloud uploads (`platformstosync2=1`) that macOS
RemoteStorage does not surface. The API path was implemented and proven
dead on this client/dylib pair (`SetSyncPlatforms` returns false and
`FileExists` stays 0; the `fetchmany` helper was removed), so
`steam-sync-wrapper import-cloud` instead drives Steam's own cloud page
through its CEF debug port (127.0.0.1:8080) — the same CDP strategy the
external SteamCloudFileManager app uses, implemented natively here in
the wrapper (no separate app to install or keep running). It opens one
owned background target, pages through
`remotestorageapp?appid=881100`, downloads each `WinAppDataLocalLow`
row's CDN link (default session, curl fallback with retry), and closes
its target exactly once — Steam's own pre-existing pages are never
navigated or closed. When the destination is the real save root it
snapshots the current save first (`pre-import-cloud-<uuid>` under
`~/Library/Application Support/noitaforge/snapshots/`, verified before
any write) and refuses unsafe relative paths. After fetching, it creates
an empty `persistent/` for each save slot it downloaded into that lacks
one — Steam Cloud does not sync empty folders, so unplayed Windows
slots arrive without it (the save validator treats a missing
`persistent/` as a warning, "created on first use"). Loopback CDP traffic
bypasses any system/env proxy explicitly; the CDN downloads do not go
through the loopback session. The card also shows how many Windows save
files Steam's cloud cache (`remotecache.vdf`, `root` 12 entries) currently
lists — a shared probe in `tools/steam_sync_core.swift` (798 on the tested
account; the wrapper prints the same count at import start and uses it as
the progress total) — and, during an import, a progress bar fed by
per-file `@@ progress:detail` markers the wrapper emits under
`NOITAFORGE_GUI_PROTOCOL=1`: `N / T · P% · R files/s · ETA ~… · B MB ·
<current file>`, with a rolling ~10 s smoothed rate (“measuring
speed…” until at least 5 samples). Cancel, failure, and completion all
reset the progress state cleanly.

Debug-port prerequisite (handled for you): the port exists only when
Steam was launched with `-cef-enable-debugging`. The Setup app's
"Windows Saves" card probes the port every few seconds, and its
**Prepare Steam (debug)** button launches Steam with the flag when it
is closed, or — after a consent sheet — asks Steam to quit gracefully,
relaunches it with the flag, and waits (≤30 s quit + ≤90 s launch;
never force-killed). The CLI converges on the same shared state machine
(`tools/steam_sync_core.swift`, linked into both the wrapper and the
Setup app): `import-cloud` launches a closed Steam automatically, and
with the port down while Steam runs it stops and names the exact manual
command (`open -a Steam --args -cef-enable-debugging`) unless
`--restart-steam-debug` is given, which pre-consents to one graceful
restart. A port 8080 owned by a foreign app is distinguished by the CDP
shape check (`webSocketDebuggerUrl`) and named in the error. Note the
Setup wizard's own Steam step starts Steam without the debug flag, so a
post-wizard restart prompt is expected, not a bug. There is no
auto-rollback on a partial download failure (unlike file `import`):
files already landed stay landed, and the pre-import snapshot is the
undo (`swift tools/noitaforge.swift snapshot restore <name>`). Tested end-to-end
on the owner's account (2026-12-16): after a full sweep, the expected
798 files are all present (0 missing, 0 zero-byte, every `player.xml`
well-formed) and the tree validates VALID with no warnings. Individual
sweeps see a varying handful of transient CDN 404s on small
`save00/persistent` files (4–38 across runs). Downloads run 6-at-a-time
per page batch (single owned target and page navigation unchanged).
404 verdicts: if the CDN 404s a file whose local copy already exists
(size > 0), the sweep keeps the existing copy and counts it as *kept
existing* (a warning line, and a `@@ progress:keptExisting` marker for
the GUI summary) instead of failing; files with no local copy get one
retry pass at the end of the sweep with freshly extracted URLs, and
only files still missing after that fail the import. Success therefore
means "nothing missing", reported as e.g. `imported 794 file(s); 4 kept
existing (CDN 404)`. (Downloads land via a temp file + rename, never
truncating the destination.) Measured on the final binary: a full
parallel sweep completed in ~103 s (780 downloaded + 18 kept existing,
exit 0) versus ~10 minutes sequential.

The Setup app's Save Manager card mirrors the `noitaforge-save` CLI
(validate with full findings in the card and the Setup log, snapshot,
backup/restore) plus destructive actions behind confirmations: Delete
Snapshot and Delete Backup (red styling, alert-confirmed) and Wipe
Slot… (consent sheet; refused while the game is running). Wipe
snapshots the whole save first (`pre-wipe-<slot>-…`), then deletes the
one slot directory — there is no wipe-all. CLI equivalents:
`noitaforge-save delete-backup <name>`, `noitaforge-save wipe-slot <slot>`.

For a one-time transfer, copy the Windows `Nolla_Games_Noita` directory
(containing both `save00/` and `save_shared/`) to the Mac, close the game, and
run:

```text
swift tools/build.swift gui   # builds steam-sync-wrapper + noitaforge-save (and the Setup app)
build/native/steam-sync-wrapper import /path/to/Nolla_Games_Noita
build/native/steam-sync-wrapper import-cloud   # or the cloud way, no manual copy needed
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
- The lifted FMOD runtime DLLs carry 51 honest stubs (34 fmod + 17 fmodstudio — the engine's
  live lift cache; the full 4-module build reports 110,074 functions, stubbed 51, per
  build/gen_all/table.c), each named by address + reason in the chunk sources. The game's own
  modules carry none: the six pre-fix false functions were rejected as pointer-table starts
  (build/system-improve.md, Bucket 3 + post-fix record). Counted and named, never guessed.
- Guest `setjmp`/`longjmp` error paths (libpng/libjpeg-style) end the run with a logged message
  instead of resuming: resuming needs lifter-level support that doesn't exist yet, and a wrong
  resume crashes worse than the honest exit (both paths were tried and measured; the exit won).
- Game data lives outside the `.app` by design: the runtime streams `data/` from the game folder at
  play time, and writable state (config, mods, logs) must stay out of any bundle. Bundling read-only
  data into the app is a considered opt-in, not the default.
- Letterboxing has a known 1117 asymmetry: on a 1728×1117 drawable the computed letterbox viewport
  can stretch/clip (full-height stretch + top clip); use `NOITAFORGE_MOUSE_TRACE=1` to instrument
  requested-vs-resulting viewport sizes when diagnosing it.
- Lifted audio costs more CPU than the native FMOD backend (measured ≈106% vs ≈21% of one core
  equivalent in the audio passes) — the price of translating the game's own FMOD.
- Frames are CPU-bound on both graphics backends: the lifted emulation dominates and
  supersampling via internal_size is a recorded dead end (4x pixels changes fps not at all;
  Metal GPU busy is a minority share of the frame). Measured and corrected in
  docs/METAL-POC.md (GPU-busy row + supersampling section); the jungle re-eval lane is queued
  behind display availability (docs/QUEUE.md).
- Fresh-process model: audio/graphics selection resolves at launch; changing Backends settings
  applies on next launch (quit Noita first), never mid-session.
- The slot-generation gate is off; thread-slot generations are not gated (see `runtime/proc.c`).
- TLS remains a labeled limitation: lifted-module TLS registers templates at thread init, but TLS
  support is not claimed complete.
- The AUHAL high watermark defaults to 8192 frames (capacity-bound; `NOITAFORGE_LIFT_AUHAL_HIGH_WATERMARK_FRAMES` clamps it).
