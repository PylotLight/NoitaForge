# Save System

The local save system for NoitaForge: validate the save tree, list and
snapshot it, restore slots, and back slots up with checksums. It is the
integrity and backup layer around the save directory that the rest of the
tooling shares; it never talks to Steam and never touches the game.

The native binary is `build/native/noitaforge-save` (sources
`tools/save_core.swift` + `tools/save.swift`, built by the `gui` verb of
`tools/build.swift` with compile_pair_changed, the same wiring as the
cloudfetch CLI). The setup app carries a Save Manager card that runs the
same core (see below). Offline harness: `tools/save_test.swift`. The verbs
are reachable through the single entry point, `swift tools/noitaforge.swift
save <command>`; the legacy cloud fetch is `swift tools/noitaforge.swift
cloudfetch <command>`. The full handoff (both cloud tools plus the save
manager) is docs/CLOUD-AND-SAVE-HANDOFF.md.

## How it fits the neighbours

Complement, not duplication:

- **steam-sync** (`build/native/steam-sync-wrapper`: `tools/steam_sync.swift`
  over the C helper `tools/steam_sync.c`) owns the live Steam Cloud sync
  (ISteamRemoteStorage, appid 881100, the "nf-" namespace), plus the
  import/export verbs and the CDP `import-cloud` Windows AutoCloud import.
  Its live end-to-end validation is QUEUE item 2 and is still pending; this
  document does not claim it.
- **cloudfetch** (`tools/cloudfetch.swift`) owns the legacy AutoCloud fetch:
  `fetch` downloads the Windows-era uploads, `import` restores them into the
  save (snapshot-first, sha256-verified). The save manager is what you reach
  for AFTER an import (or any change) to check the result is sound.
- **save-snapshot.sh** is RETIRED (queue item 7, first migration, 2026-12-12).
  The save manager replaced it: it uses the SAME snapshots directory
  (~/Library/Application Support/noitaforge/snapshots) and the SAME
  snapshot-first rule, and `restore-all` reproduces the script's whole-save
  restore. The dispatcher's `snapshot` verb routes the script's four verbs
  (save/restore/list/delete) onto the manager, contract kept. The parity
  transcript (25 matched, 0 diffed, accepted differences documented) is the
  appendix in docs/CLOUD-AND-SAVE-HANDOFF.md; that is the deletion gate.

## The save root and the path rules

The save root resolves like every house tool: `$NOITAFORGE_SAVE`, else
`~/Library/Application Support/noitaforge/AppData/LocalLow/Nolla_Games_Noita`
(the precedence the Swift cores inline; noitaforge_env.sh is deleted).
Snapshots live in
`~/Library/Application Support/noitaforge/snapshots`, backups in
`~/Library/Application Support/noitaforge/backups`.

Path safety follows the cloudfetch import and wak precedents: every path is
standardised and symlink-resolved; slot and snapshot names are component-
checked (a slot is `saveNN` or `save_shared`, a snapshot name is a single
path component, no `/` or `..`); writes never go into the game dir or the
repo tree; symlinks inside a slot are refused on backup and restore (the
game never writes symlinks, and a symlink can point anywhere). The validator
reports symlinks it finds instead of refusing (it is read-only).

## Verbs

```
noitaforge-save list                              slots, snapshots and backups with sizes, file counts and mtimes
noitaforge-save validate [--slot <name>]          structural integrity of the save root (or one slot)
noitaforge-save snapshot [<name>]                  snapshot the whole save (automatic name when omitted)
noitaforge-save restore --slot <name> --from <snapshot> [--dry-run]
noitaforge-save restore-all --from <snapshot> [--dry-run]
noitaforge-save delete-snapshot <name>
noitaforge-save delete-backup <name>               delete a named backup
noitaforge-save backup --slot <name> [--to <dir>] export a slot to <dir>/<slot>-<timestamp> with a sha256 manifest
noitaforge-save restore-backup --slot <name> --from <dir> [--dry-run]
noitaforge-save wipe-slot <slot>                   snapshot the whole save first, then delete one slot directory
```

Exit codes are house style: 0 ok, 1 runtime error (and 1 for an INVALID
validation), 2 usage error. Errors are prefixed "noitaforge-save:".

Every verb is equally reachable as `swift tools/noitaforge.swift save
<command>` (the dispatcher builds the binary on demand, the mod verb's
pattern).

## Validation rules (what `validate` checks)

Read-only. The report lists findings per slot and ends with
`result: VALID` or `result: INVALID (N error(s), M warning(s))`.

- The save root must be a directory.
- Expected slots: `save00` and `save_shared`. Missing is an error.
- Every `saveNN` slot needs:
  - `world/` as a directory. Missing is an error; present but empty is a
    warning (a save from a session that never entered a world is legal).
  - `player.xml` and `world_state.xml` as regular, non-empty files that are
    well-formed XML. A 0-byte file is "empty (0 bytes): truncated or never
    written"; a truncated or malformed document is "corrupt". The XML check
    uses a real parser here on purpose: these are the game's own save files,
    which are proper XML (the non-XHTML case stays the listing pages'
    tolerant scanner, never NSXMLParser). One probe detail worth keeping: a
    truncated document makes `XMLParser.parse()` return false WITHOUT the
    parseError delegate firing, so the return value is the authority.
  - `persistent/` as a directory. Missing is an error.
- `save_shared` only needs to exist and be non-empty (empty is a warning; it
  has no world/player rules).
- Symlinks anywhere in the tree are warnings.
- Unexpected files or directories at the save root are warnings.

`--slot <name>` validates one slot only (root-level expectations do not
apply; the slot must exist).

## Snapshot and restore rules

The snapshot-first rule (the retired save-snapshot.sh's rule, cloudfetch
import's precedent): before ANY write, the whole save root is copied into
`snapshots/pre-<action>-<slot>-<timestamp>`. A failed snapshot refuses the
operation. There is no save to protect when the save root does not exist
yet, and then no snapshot is taken.

- `snapshot [<name>]`: copies the whole save root into the snapshots
  directory. A given name must not exist (the retired script's rule); an
  omitted name is automatic and bumps `-2`, `-3` on collision.
- `restore --slot --from`: restores one slot from a named snapshot (the
  snapshot holds the whole save, so the slot lives at `<snapshot>/<slot>`).
  The replacement is staged inside the save root and the old slot is retired
  rather than deleted first, so a failed move puts the old slot back. After
  the restore the slot is validated and the result printed.
- `restore-all --from`: restores the WHOLE save root from a named snapshot
  (the retired save-snapshot.sh's restore contract). Snapshot-first
  (`pre-restore-all-<timestamp>`), then the snapshot is staged beside the
  save root, the old root is retired rather than deleted first, and the
  stage is moved into place; a failed move puts the old root back. After
  the restore the whole root is validated and the result printed.
- `backup --slot [--to]`: copies the slot to `<dir>/<slot>-<timestamp>`
  (default dir: the backups root) and writes
  `noitaforge-backup-manifest.txt` beside the contents: one line per file,
  `relpath<TAB>bytes<TAB>sha256`, the cloudfetch-manifest precedent.
- `restore-backup --slot --from`: verifies the backup's manifest byte for
  byte FIRST (present, right size, right sha256, and no manifest path
  escaping the backup dir), then restores snapshot-first, leaving the
  manifest out of the slot. Any verification failure refuses the restore and
  changes nothing.
- `delete-snapshot <name>`: removes a named snapshot (it never deletes
  through a symlink out of the snapshots root).
- `delete-backup <name>`: removes a named backup (contents + manifest);
  a missing name is an error and the name is component-checked.
- `wipe-slot <slot>`: snapshots the whole save first
  (`pre-wipe-<slot>-<timestamp>`), then deletes the one slot directory —
  there is no wipe-all. Refuses a symlinked slot and one that resolves
  outside the save root.

`--dry-run` on the restore verbs prints the plan and writes nothing.

## The setup app card

The Save Manager card in `tools/setup_gui` (build/gui/Setup) matches the
other cards' styling: a status line (slot/snapshot/backup counts), the first
slots with sizes and mtimes, the snapshot names, slot and snapshot pickers,
and the buttons: Validate (full findings in the card and the Setup log),
Snapshot, Backup, Restore — plus the destructive actions behind
confirmations: Delete Snapshot and Delete Backup (red styling,
alert-confirmed) and Wipe Slot… (consent sheet; refused while the game is
running; it snapshots the whole save first — `pre-wipe-<slot>-…` — then
deletes the one slot directory). They run the same core functions as the
CLI (tools/save_core.swift is compiled into the app, the cloudfetch_core
precedent), off the main thread, with results in the card and the setup
log. Restore and wipe from the card are snapshot-first like the CLI verbs.
The remaining full verb set (per-slot validate, --to dirs, dry runs) stays
in the CLI.

Dev builds only: do not repackage or install the app anywhere. To launch the
dev build from the repo root:

```
swift tools/build.swift gui             # builds build/gui/Setup (+ the CLI tools)
NOITAFORGE_PIPELINE="$PWD" build/gui/Setup
```

## What is offline-verified vs pending-live

Offline-verified (this branch): everything in the CLI and the core, by
`tools/save_test.swift` (90 checks against synthetic save trees under a fake
HOME: validation good/missing-world/truncated/empty/missing-slots/symlinks,
listing, the snapshot lifecycle, restore incl. dry-run and symlink refusal,
whole-save restore-all incl. its error paths and refusals, backup incl. the
manifest and its safety refusals, restore-backup incl. the tamper refusal,
the delete-backup/wipe-slot lifecycle, and the CLI dispatch exit codes).
The retirement of save-snapshot.sh was
gated on the side-by-side parity transcript (25 matched, 0 diffed) in
docs/CLOUD-AND-SAVE-HANDOFF.md. The `gui` verb of tools/build.swift builds
the binary and the app clean.

Pending-live / owner:

- The GUI card is compile-verified only; the visual check is the owner's
  (launch the dev build as above).
- Live save sync validation (a real game session -> save -> cloud -> fresh
  machine restore) is QUEUE item 2 and remains deferred; this system does
  not claim it.
- Running the verbs against the owner's real save root: the validator is
  read-only and safe, and the first real `snapshot`/`backup` is the owner's
  call. Nothing in this branch was run against the real save during
  development (all tests use synthetic trees).

## Owner commands to try it

Through the single entry point (the binary at build/native/noitaforge-save
also works directly):

```
swift tools/build.swift gui
swift tools/noitaforge.swift save list                  # slots, snapshots, backups
swift tools/noitaforge.swift save validate              # integrity of the whole save root
swift tools/noitaforge.swift save snapshot before-fiddling
swift tools/noitaforge.swift save backup --slot save00  # sha256-manifested export
```

Restore only if you mean it (it is snapshot-first, so it is recoverable):

```
swift tools/noitaforge.swift save restore --slot save00 --from before-fiddling --dry-run
swift tools/noitaforge.swift save restore --slot save00 --from before-fiddling
```

The retired script's whole-save verbs work the same as before, under the
snapshot verb (and the manager's own restore-all does the same thing):

```
swift tools/noitaforge.swift snapshot save before-update
swift tools/noitaforge.swift snapshot list
swift tools/noitaforge.swift snapshot restore before-update
swift tools/noitaforge.swift snapshot delete before-update
```