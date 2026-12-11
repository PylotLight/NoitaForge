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
  a slot (or the whole save, via restore-all) from a snapshot or a verified
  backup. Snapshot-first everywhere. It is what you reach for after any
  change (an import, a restore, an experiment) to check the result and to
  undo. It replaced the retired save-snapshot.sh as the whole-save tool
  (queue item 7, first migration; parity proven, appendix below).

They share one save root and one snapshots directory, and every destructive
path follows the same snapshot-first rule. The setup app (build/gui/Setup)
carries two cards for this work: the Steam Cloud card (login) and the Save
Manager card (validate/snapshot/backup/restore).

## The entry point

The native tools are wired through tools/noitaforge.sh, the single entry
point, build-if-missing like the mod verb:

```
tools/noitaforge.sh save <command>          # list|validate|snapshot|restore|restore-all|
                                            # delete-snapshot|backup|restore-backup
tools/noitaforge.sh cloudfetch <command>   # login|session|list|fetch|import
```

The `snapshot` verb keeps the retired save-snapshot.sh's four verb names,
mapped onto the manager (the contract is identical; the parity appendix
below is the proof):

```
tools/noitaforge.sh snapshot save <name>     # -> save manager's snapshot <name>
tools/noitaforge.sh snapshot restore <name> # -> save manager's restore-all --from <name>
tools/noitaforge.sh snapshot list           # -> save manager's list (slots + snapshots + backups)
tools/noitaforge.sh snapshot delete <name> # -> save manager's delete-snapshot <name>
```

The manager's other verbs (validate, backup, restore, restore-backup) pass
through the snapshot verb too, so everything lives under one binary.
`cloud` is still steam-sync.sh (live sync), `mod` is still noitaforge-mod.
The `env` verb also prints the backups dir.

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
tools/noitaforge.sh save restore-all --from before-fiddling --dry-run # whole save
tools/noitaforge.sh save restore-all --from before-fiddling

# The same whole-save verbs under the legacy snapshot verb (identical contract)
tools/noitaforge.sh snapshot save before-update
tools/noitaforge.sh snapshot restore before-update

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

- The save manager: tools/save_test.swift, 79 checks against synthetic save
  trees under a fake HOME (validation, listing, the snapshot lifecycle,
  restore, whole-save restore-all, backups and their safety refusals, CLI
  exit codes).
- cloudfetch: tools/cloudfetch_test.swift, 228 checks.
- The bench store parser: tools/bench_test.swift, 37 checks against
  synthetic record fixtures (parsing incl. the corrupt-record rules,
  listing order, the baseline file, the diff semantics incl. the strict
  threshold bar and the n/a cases, the store-dir resolution), plus a
  cross-check against the C benchrun on the same fixtures (below).
- The dispatcher wiring: tools/selftest.sh, now 28 checks (the original 12
  plus 14 covering the save and cloudfetch verbs end-to-end through
  tools/noitaforge.sh on a throwaway fixture tree; the cloudfetch checks use
  only the offline paths: usage, the local cache VDF, the missing-cache
  error, and a refused import; plus 2 retirement checks: the script is gone
  and no tool script references it).
- The retirement itself: the save-snapshot.sh vs noitaforge-save parity
  transcript below (25 matched, 0 diffed) was the deletion gate.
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

## The Bench view card (cross-branch, read-only)

The setup app also carries a Bench Runs card (after the Save Manager card).
It reads the bench store that benchrun writes (runtime/bench_store.c,
poc/system-improve branch; docs/BENCH-RUNNER.md): one text record per
perfbench run in ~/Library/Application Support/noitaforge/bench-runs/
($NOITAFORGE_BENCH_DIR overrides). The card lists the stored runs (scene,
UTC date, version, machine id, status), marks the baseline run, lets you
pick any two and shows the documented diff: per-metric percent delta,
direction-aware (fps up is good, every millisecond metric wants to go
down), verdicts at the 2.0% default threshold, with the CLI's honest
warnings when the runs cross scenes or machines. Empty states cover the
no-store-dir, no-runs and unreadable-store cases, each with the
record-a-run hint.

The card parses the store directly in Swift (tools/bench_core.swift), so
it works today on any checkout that has a store; the benchrun binary only
exists once poc/system-improve is merged. The parser mirrors bench_run_read
and bench_diff and was cross-checked against the C tool on synthetic
fixtures: list order and fields, both diff directions, the mismatch
warnings, the corrupt-file skip and the baseline file all matched (the C
reader and its own unit tests were built from the system-improve sources
into a temp dir for the comparison; that worktree was not modified).
Drift risk, noted in the file header: bench_store.c is the format's
authority; a future header version bump reads as corrupt in both readers.

Cross-branch dependencies, stated plainly:

- Recording runs (benchrun record) and the CLI live on poc/system-improve;
  this branch reads what they write. Until the merge, the store is likely
  empty and the card shows its empty states.
- The post-merge wiring is small and noted for whoever lands it: a
  noitaforge.sh bench verb execs build/benchrun with the build-if-missing
  pattern (the mod verb's shape). The card needs no change; the store
  format is stable by design.
- The card is compile-verified only; the visual check is the owner's, same
  standard as the Save Manager card (dev builds only, never repackage or
  install).

## Consistency (verified across the tools)

Checked on this branch across noitaforge-save, cloudfetch import,
steam-sync and the retired save-snapshot.sh:

- Save root: one resolution everywhere. $NOITAFORGE_SAVE, else
  ~/Library/Application Support/noitaforge/AppData/LocalLow/Nolla_Games_Noita.
  The sh tools get it from tools/noitaforge_env.sh; the Swift cores
  (save_core, cloudfetch, mod) reimplement the same precedence;
  steam_sync.c consumes the variable the wrapper exports (it refuses to run
  without it). One legitimate wrinkle: a RELATIVE $NOITAFORGE_SAVE is
  rebased against the repo root by the sh tools and against the current
  directory by the Swift ones. Every real caller sets an absolute path, so
  it never bites; noted here for honesty.
- Snapshots directory: identical everywhere (
  ~/Library/Application Support/noitaforge/snapshots), so one `list` view
  covers everything and a snapshot made by any tool is restorable by any.
  The retired script wrote there and so does the manager (the parity
  transcript below diffs the two tools' snapshot trees byte for byte).
- Snapshot-first: every destructive path snapshots first and refuses when
  the snapshot fails: steam-sync pull/sync (pre-cloud-<cmd>-<ts>, via the
  manager, skippable with NOITAFORGE_SKIP_SNAPSHOT=1), the manager's
  whole-save restore (pre-restore-all-<ts>), cloudfetch import
  (pre-import-<ts>), the manager's per-slot restore/restore-backup
  (pre-<action>-<slot>-<ts>). The names are prefixed per tool, so they
  cannot collide.
- Path safety: every local write path is now native and hardened: the
  cloudfetch import and the save manager refuse the game dir and the repo
  tree as write destinations, component-check every name, and refuse
  symlinks on write paths. The retired save-snapshot.sh predated that rule
  and took names as given; with it gone, no sh tool writes the save tree
  (steam-sync.sh's only write is the pre-pull snapshot, now made by the
  manager).
- Scope, both native now: the manager restores the WHOLE save
  (restore-all, the retired script's contract) or ONE slot (restore
  --slot). Both are snapshot-first.

## Parity appendix: the save-snapshot.sh retirement (2026-12-12)

The queue item 7 gate: run BOTH tools through the same operations on
paired throwaway fixture saves (fake HOME / NOITAFORGE_SAVE, never the
real one) and diff the observable state: exit codes, the snapshots dir
contents (every dir and file, shasummed), and the save dir after each op.
Result: **25 matched, 0 diffed.** The script was deleted only after this
passed. The operations and verdicts (the full transcript is reproducible
from the harness pattern: paired fixtures, one op run on each side, `diff`
of sorted find+shasum manifests):

- op0 no arguments / unknown verb: both exit 2 (usage). MATCH.
- op1 save s1 / snapshot s1: both exit 0; the two snapshot trees are
  identical (dirs + per-file sha256); the save dirs are untouched and
  identical. MATCH.
- op2 duplicate save: both exit 1 (refused); the snapshot is unchanged.
  MATCH.
- op3 extra args to save: the sh tool ignored them (exit 0), the native
  refuses (exit 2). ACCEPTED DIFFERENCE: the native is stricter; nothing
  depends on the lax shape.
- op4 restore (sh `restore s1` vs native `restore-all --from s1`): both
  exit 0; the final save roots are identical (including a stray top-level
  file added after the snapshot being gone, which only a whole-save
  restore removes); each side's pre-restore backup holds the mutated
  state. The backup name shapes differ (s1.pre-restore.<ts> vs
  pre-restore-all-<ts>): ACCEPTED DIFFERENCE, both live in the shared
  snapshots dir and both are restorable by either tool.
- op5 restore from a missing snapshot: both exit 1; the saves are
  untouched. MATCH.
- op6 list: both exit 0 and both list the snapshot. The output shapes
  differ (sh: `1. name (du -sh)`; native: name/bytes/files/mtime plus
  slots and backups sections): ACCEPTED DIFFERENCE, the native list is a
  superset of what the sh list showed.
- op7 delete + delete again: both exit 0 then exit 1; the snapshot is
  gone. MATCH.
- op8 delete with no name: the sh tool crashes on its unbound variable
  (exit 1, nothing changed); the native refuses with a usage error
  (exit 2, nothing changed). ACCEPTED DIFFERENCE: both safe, the native's
  refusal is deliberate.
- op9 restore when the save root does not exist: both exit 0; both
  recreate the save root from the snapshot, identically; neither takes a
  pre-restore backup (there was nothing to protect). MATCH.
- op10 save when the save root does not exist: both exit 1 (refused);
  wording only differs (the native names the missing root, the sh tool
  shows cp's raw error). ACCEPTED DIFFERENCE: wording only.

Accepted differences, summarized: stricter argument checking (op3),
backup/usage wording and shapes (op4, op6, op10), and the deliberate
no-name refusal (op8). No observable operation the sh tool performed is
missing from the manager, and the manager's snapshot-first rule is the
same one the script followed.