# Audio Pass 66 — Steam saves import, Save Manager operations, Keychain + stable signing (completion record)

Status: shipped in the current uncommitted tree (2026-12-16), owner-approved
full migration to the dedicated release signing identity. Evidence below is
from live runs on the owner's account/machine this session; durable
references are `docs/DEVELOPMENT.md` (Steam transfer, Save Manager, Keychain
sections) and `docs/RELEASE.md` (signing/CI).

## The problem and the dead end (evidence)

- The account's `remotecache.vdf` lists **864 cloud files**: 798 Windows
  AutoCloud entries (`Nolla_Games_Noita/…`, `root=12`) plus 66 of
  NoitaForge's own `nf-` app-managed files.
- The RemoteStorage **API cannot surface the Windows files on macOS**:
  `ISteamRemoteStorage_SetSyncPlatforms(name, 7)` returns false and
  `FileExists` stays 0 (probed live; the earlier `fetchmany` helper was
  implemented, proven dead on this client/dylib pair, and removed). The
  files exist server-side — they are platform-gated
  (`platformstosync2=1`), not absent.

## What shipped

### CDP Windows import (`steam-sync-wrapper import-cloud`)

- Drives Steam's own `remotestorageapp?appid=881100` page through the CEF
  debug port (127.0.0.1:8080) — the same strategy the external
  SteamCloudFileManager app uses, implemented natively in Swift (shared
  `tools/steam_sync_core.swift` + `tools/steam_sync.swift`); no separate app.
- **One owned background/minimized target** for the whole sweep, created
  via browser `Target.createTarget` (single `/json/new` fallback), closed
  exactly once (defer). Pre-existing Steam pages are never navigated or
  closed (reuse-scan logs their presence and leaves them).
- Snapshot-first when writing the real save root
  (`pre-import-cloud-<uuid>`, verified before any write; earliest
  pre-import rollback `E8C230CB-A6CC-429C-B3DD-8A96C9AC76A5` retained),
  unsafe relative paths refused, downloads land via temp file + rename
  (a failed attempt can never truncate a good local copy).
- Creates missing empty `persistent/` per downloaded slot afterwards
  (Steam Cloud does not sync empty folders).
- **Parallel downloads:** bounded concurrency 6 per page batch — full
  sweep measured **~103 s** vs ~10 min sequential (780 downloaded +
  18 kept existing, exit 0; one owned target throughout).
- **404 verdicts:** CDN 404 + local copy (size > 0) → *kept existing*
  (warning, `@@ progress:keptExisting` marker, not a failure); no local
  copy → one end-of-sweep retry pass with freshly extracted URLs;
  success means nothing missing. Per-run transient 404 counts vary
  (4–38 observed across sweeps).
- **Debug-port handling:** shared state machine — port ready = no-op;
  Steam closed → launch with `-cef-enable-debugging` (≤90 s); running
  without the port → graceful `osascript` quit (≤30 s) + relaunch only
  with `--restart-steam-debug` (CLI) or the GUI consent sheet; never
  force-killed, never `--force-quit` in the shipped UI. Foreign owners
  of port 8080 are distinguished by CDP shape check.
- **Detected count + progress:** shared vdf probe counts 798 root-12
  entries (GUI card line + wrapper start line; progress total, never a
  gate). GUI progress is a rolling ~10 s smoothed rate
  (`N / T · P% · R files/s · ETA ~… · B MB · file`, “measuring speed…”
  until ≥5 samples), reset cleanly on done/fail/cancel.

### Save Manager operations

- Validate now surfaces **full findings** in the GUI card and Setup log
  (was summary-only). Missing `persistent/` is a **warning** (cloud
  restores legitimately lack empty folders; created on first use) —
  present-but-not-a-directory stays an error; `world/` semantics unchanged.
- Delete Snapshot / Delete Backup (alert-confirmed, destructive styling)
  and Wipe Slot… (consent sheet, whole-save snapshot first, refused
  while the game runs). No wipe-all. CLI: `delete-backup`, `wipe-slot`.
- Verification: `save_test` 90/0 (fake-HOME fixtures), seeded
  missing-persistent fixture validates VALID-with-warning,
  `selftest` 28/28, real tree VALID (0 errors, 0 warnings) after import.

### Keychain prompt avoidance + stable signing

- **Marker file** (`cloud-session.json`, 0600, service-tagged): status
  reads (Setup launch/refresh) never touch the Keychain; the cookie is
  touched only on explicit login/fetch/download/session actions, which
  rewrite the marker. Saves set a trusted-apps ACL (self + Setup/
  cloudfetch siblings, dev and bundle layouts).
- **Signing identity:** `sign()` in `tools/build.swift`/`package.swift`
  resolves `$NF_SIGNING_IDENTITY` → `NoitaForge Release Signing` →
  `Lochy Local Code Signing` (local-only fallback; private key cannot be
  exported) → first listed identity → bootstrap-generated
  `NoitaForge Local Signing` under
  `~/Library/Application Support/noitaforge/signing/` (0600, never in
  repo) → ad-hoc warning. Owner migrated fully to the dedicated
  identity: leaf SHA-1 `5B75C113A01CB43E753A80F9654A3EF743EB7587`,
  verified identical across forced rebuilds and in the repackaged
  bundle (Setup md5 dev ≡ bundle). CI imports the same cert from
  `NF_SIGNING_P12_BASE64`/`NF_SIGNING_PASSWORD` secrets into an
  ephemeral runner keychain (fingerprint logged, no secrets printed);
  absent secrets → ephemeral identity + warning. Bundle ID must never
  change (designated requirement); Developer ID remains the long-term path.

## Verification (this session)

- Import: `verify_saves.py` **798/798 present, 0 missing, 0 zero-byte**;
  all `player.xml` well-formed; parallel full run exit 0 in ~103 s.
- Transforms: `save_test` 90/0, `cloudfetch_test` 217/0, `selftest` 28/28.
- GUI: accordion (one card expanded at a time, auto-expand on import),
  window capped to `visibleFrame − 8` with pinned actions always
  visible, dynamic Steam Cloud / Windows Saves buttons, `Noita Setup`
  title case. Launch smokes prompt-free via the marker path.
- Signing: two forced rebuilds + repackage all show
  `Authority=NoitaForge Release Signing` with the same leaf; CI import
  logic dry-run against a throwaway p12 in a temp keychain
  (import → fingerprint match → sign → verify OK).

## Limitations / residuals

- CDN transient 404s are server-side and vary per sweep; kept-existing
  covers files already local, missing-after-retry still fails honestly.
- A hard-killed import (SIGKILL/Cancel) can leak its owned CDP tab
  (two observed, left for the owner to close; a cancelled run also
  leaves the tree partially overwritten — snapshot is the undo).
- Self-signed release identity is not Apple-trusted/notarized:
  downloads are untrusted until Developer ID signing; imported certs may
  sit as `CSSMERR_TP_NOT_TRUSTED` (codesign-by-name works regardless).
- First login/fetch after the marker/ACL upgrade, first codesign use of
  a fresh bootstrap identity, and any ad-hoc/ephemeral-signed download
  can still prompt once (“Always Allow” then sticks).
- gui-smoke's synthetic-click step is environment-limited (untrusted
  synthetic input in agent sessions; it aims at the first wide AX
  button) — launches/window/AX checks pass; click-through is manual.
- Earlier known gaps stand (letterbox 1117 asymmetry, lifted-audio CPU
  ≈106% vs native-FMOD ≈21%, fresh-process backend selection,
  slot-generation gate off, TLS labeled limitation, AUHAL watermark
  default 8192).
