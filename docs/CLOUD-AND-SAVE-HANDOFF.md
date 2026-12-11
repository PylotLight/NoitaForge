# Cloud And Save: The Handoff

The map of the cloud and save work: what exists, how the pieces relate, the
exact commands, and what is still pending-live. The deep references are
docs/SAVE-SYSTEM.md (the save manager) and docs/STEAM-CLOUD-FETCH.md (the
legacy fetch); this page is the overview.

## The three pieces and how they relate

- **steam-sync** (`tools/noitaforge.sh cloud ...`, over tools/steam-sync.sh
  and build/native/steam-sync) is the LIVE Steam Cloud sync: app-managed,
  the "nf-*" namespaced files, appid 881100, sync only while the game is
  closed. Pull and sync snapshot the save first. Its live end-to-end
  validation is QUEUE item 2 and needs the game.
- **cloudfetch** (`tools/noitaforge.sh cloudfetch ...`, over
  build/native/noitaforge-cloudfetch) is the LEGACY Windows-era AutoCloud
  fetch. The macOS Steam client refuses to serve those uploads through the
  RemoteStorage API, so this tool lists, downloads and imports them through
  Steam's web pages. It needs a Steam login session (the owner's live
  action; see below). Import is snapshot-first and verifies every file's
  sha256 before touching the save.
- **The save manager** (`tools/noitaforge.sh save ...`, over
  build/native/noitaforge-save) is the LOCAL layer: validate the save tree,
  snapshot the whole save, back a slot up (sha256-manifested), and restore
  a slot from a snapshot or a verified backup. Snapshot-first everywhere.
  It is what you reach for after any change (an import, a restore, an
  experiment) to check the result and to undo.

They share one save root and one snapshots directory, and every destructive
path follows the same snapshot-first rule. The setup app (build/gui/Setup)
carries two cards for this work: the Steam Cloud card (login) and the Save
Manager card (validate/snapshot/backup/restore).

## The entry point

Both native tools are wired through tools/noitaforge.sh, the single entry
point, build-if-missing like the mod verb:

```
tools/noitaforge.sh save <command>          # list|validate|snapshot|restore|
                                            # delete-snapshot|backup|restore-backup
tools/noitaforge.sh cloudfetch <command>   # login|session|list|fetch|import
```

The legacy verbs are unchanged: `snapshot` is still save-snapshot.sh
(whole-save), `cloud` is still steam-sync.sh (live sync), `mod` is still
noitaforge-mod. The `env` verb now also prints the backups dir.

## The commands the owner runs

```
# Save manager (local layer)
tools/noitaforge.sh save list                    # slots, snapshots, backups
tools/noitaforge.sh save validate                 # integrity of the whole save root
tools/noitaforge.sh save validate --slot save00   # one slot
tools/noitaforge.sh save snapshot before-fiddling # manual whole-save snapshot
tools/noitaforge.sh save backup --slot save00     # sha256-manifested export
tools/noitaforge.sh save restore --slot save00 --from before-fiddling --dry-run
tools/noitaforge.sh save restore --slot save00 --from before-fiddling

# Legacy cloud fetch (needs a session; list works offline from the client's cache)
tools/noitaforge.sh cloudfetch login              # the owner's live Steam login
tools/noitaforge.sh cloudfetch session status
tools/noitaforge.sh cloudfetch list               # cloud files (falls back to the local cache)
tools/noitaforge.sh cloudfetch list --offline     # names only, no network at all
tools/noitaforge.sh cloudfetch fetch --dry-run    # the download plan
tools/noitaforge.sh cloudfetch import --dry-run   # the restore plan (snapshot-first)

# Live cloud sync (game must be closed; live validation is QUEUE item 2)
tools/noitaforge.sh cloud test
tools/noitaforge.sh cloud sync
```

## Offline-verified vs pending-live

Offline-verified on this branch (no game, no display, no Steam):

- The save manager: tools/save_test.swift, 68 checks against synthetic save
  trees under a fake HOME (validation, listing, the snapshot lifecycle,
  restore, backups and their safety refusals, CLI exit codes).
- cloudfetch: tools/cloudfetch_test.swift, 228 checks.
- The dispatcher wiring: tools/selftest.sh, now 26 checks (the original 12
  plus 14 covering the save and cloudfetch verbs end-to-end through
  tools/noitaforge.sh on a throwaway fixture tree; the cloudfetch checks use
  only the offline paths: usage, the local cache VDF, the missing-cache
  error, and a refused import).
- Both binaries build through tools/build_setup_gui.sh, clean.

Pending-live (the owner's machine, the owner's time):

- Live save sync validation: QUEUE item 2. It needs the game (a session, a
  save, `cloud sync`, then a fresh-machine pull), so it stays deferred.
- The Steam login web-cookie path: `cloudfetch login` needs a live Steam
  session (password, Steam Guard). Everything around it (offline listing,
  import mechanics) is tested; the login itself is the owner's action.
- The GUI cards (Steam Cloud + Save Manager) are compile-verified only and
  need a visual check: `bash tools/build_setup_gui.sh` then
  `NOITAFORGE_PIPELINE="$PWD" build/gui/Setup`. Dev builds only; never
  repackage or install.
- The first real save-manager runs against the real save root. `save
  validate` is read-only and safe; `snapshot`, `backup` and the restores
  touch the real save, so the first run is the owner's call. Nothing on
  this branch ran against the real save during development.

## Consistency (verified across the tools)

Checked on this branch across noitaforge-save, cloudfetch import,
steam-sync and save-snapshot.sh:

- Save root: one resolution everywhere. $NOITAFORGE_SAVE, else
  ~/Library/Application Support/noitaforge/AppData/LocalLow/Nolla_Games_Noita.
  The sh tools get it from tools/noitaforge_env.sh; the Swift cores
  (save_core, cloudfetch, mod) reimplement the same precedence;
  steam_sync.c consumes the variable the wrapper exports (it refuses to run
  without it). One legitimate wrinkle: a RELATIVE $NOITAFORGE_SAVE is
  rebased against the repo root by the sh tools and against the current
  directory by the Swift ones. Every real caller sets an absolute path, so
  it never bites; noted here for honesty.
- Snapshots directory: identical across all four (
  ~/Library/Application Support/noitaforge/snapshots), so one `list` view
  covers everything and a snapshot made by any tool is restorable by any.
- Snapshot-first: every destructive path snapshots first and refuses when
  the snapshot fails: steam-sync pull/sync (pre-cloud-<cmd>-<ts>, via
  save-snapshot.sh, skippable with NOITAFORGE_SKIP_SNAPSHOT=1),
  save-snapshot.sh restore (<name>.pre-restore.<ts>), cloudfetch import
  (pre-import-<ts>), the save manager's restore/restore-backup
  (pre-<action>-<slot>-<ts>). The names are prefixed per tool, so they
  cannot collide.
- Path safety: the native tools (cloudfetch import, save manager) refuse
  the game dir and the repo tree as write destinations, component-check
  every name, and refuse symlinks on write paths. The legacy sh tools
  predate that rule and take names as given (save-snapshot.sh's `delete`
  would follow a `..`); they are trusted-local-use tools, and the native
  manager is the hardened path. Nothing was changed there; it is a known,
  documented difference.
- Scope difference, by design: save-snapshot.sh's restore replaces the
  WHOLE save dir; the save manager's restore replaces ONE slot. Both are
  snapshot-first; the manager is the finer tool, the sh one the blunt one.