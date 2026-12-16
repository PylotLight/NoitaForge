import Foundation

// save.swift — the noitaforge-save CLI: the local save system's verbs
// (docs/SAVE-SYSTEM.md). The shared core lives in tools/save_core.swift
// (compiled into this binary and the setup app, the cloudfetch_core.swift
// precedent); this file keeps the verbs, the argument parsing, the usage
// text and the @main entry point. Built with no -O by build_setup_gui.sh
// (compile_pair_changed, which rebuilds when either source changes).
//
// The manager complements, not duplicates, the neighbours: steam-sync owns
// the live Steam Cloud sync (QUEUE item 2, live validation pending),
// cloudfetch's import owns the legacy AutoCloud fetch into the save, and it
// replaced the retired save-snapshot.sh as the whole-save snapshot tool (this
// manager uses the same snapshots directory and the same snapshot-first rule;
// the dispatcher's snapshot verb routes the old save|restore|list|delete verbs
// here, restore-all being the whole-save restore).
//
// Exit codes are house style: 0 ok, 1 runtime error (and 1 for an INVALID
// validation), 2 usage error. Errors are prefixed "noitaforge-save:".
//
// Built for the offline harness too: with SAVETEST defined the @main entry
// point below calls into tools/save_test.swift instead of running the CLI
// (see that file's header for the build command).

let saveEprint = { (s: String) in FileHandle.standardError.write(Data((s + "\n").utf8)) }

func saveDie(_ s: String, _ code: Int32 = 1) -> Never { saveEprint(s); exit(code) }

let SAVE_USAGE_LINES: [String] = [
    "noitaforge-save: the local save system: validate the save tree, list slots and",
    "snapshots, snapshot the whole save, restore a slot from a snapshot, and back a",
    "slot up to a chosen dir (sha256-manifested) and restore it from there.",
    "See docs/SAVE-SYSTEM.md.",
    "",
    "  noitaforge-save <command> [options]",
    "",
    "Commands:",
    "  list                              slots, snapshots and backups with sizes,",
    "                                                file counts and mtimes.",
    "  validate [--slot <name>]          structural integrity of the save root (or",
    "                                                one slot): expected slots, required",
    "                                                files (world/, player.xml,",
    "                                                world_state.xml, persistent/),",
    "                                                truncation/corruption, symlinks.",
    "                                                Read-only. Exit 1 when INVALID.",
    "  snapshot [<name>]                 snapshot the whole save into the shared",
    "                                                snapshots directory;",
    "                                                an automatic name when omitted.",
    "  restore --slot <name> --from <snapshot> [--dry-run]",
    "                                    restore one slot from a named snapshot.",
    "                                                Snapshot-first: the whole save is",
    "                                                snapshotted before anything is",
    "                                                written (pre-restore-<slot>-<ts>).",
    "  restore-all --from <snapshot> [--dry-run]",
    "                                    restore the WHOLE save root from a named",
    "                                                snapshot (the retired save-snapshot.sh",
    "                                                restore contract): snapshot-first",
    "                                                (pre-restore-all-<ts>), then the save",
    "                                                root is replaced with the snapshot's",
    "                                                contents.",
    "  delete-snapshot <name>            delete a named snapshot.",
    "  delete-backup <name>              delete a named backup.",
    "  backup --slot <name> [--to <dir>] export a slot to <dir>/<slot>-<timestamp>",
    "                                                (default: the backups dir) with a",
    "                                                sha256 manifest beside it.",
    "  restore-backup --slot <name> --from <dir> [--dry-run]",
    "                                    verify a backup's manifest byte for byte, then",
    "                                                restore the slot from it",
    "                                                (snapshot-first as well).",
    "  wipe-slot <slot>                  snapshot the whole save first, then delete",
    "                                                one slot directory (saveNN or",
    "                                                save_shared).",
    "",
    "The save root resolves like the house tools: $NOITAFORGE_SAVE, else",
    "~/Library/Application Support/noitaforge/AppData/LocalLow/Nolla_Games_Noita.",
    "Snapshots live in ~/Library/Application Support/noitaforge/snapshots, backups in",
    "~/Library/Application Support/noitaforge/backups. Writes never go into the game",
    "dir or the repo tree (the import verb's refusals).",
    "",
    "Exit codes: 0 ok, 1 runtime error (also an INVALID validation), 2 usage error.",
]

func printSaveUsage() {
    FileHandle.standardOutput.write(Data((SAVE_USAGE_LINES.joined(separator: "\n") + "\n").utf8))
}

// MARK: - argument parsing (the cloudfetch verb style: small, strict)

struct ValidateOpts { var slot: String? }
struct RestoreOpts { var slot: String?; var from: String?; var dryRun = false }
struct RestoreAllOpts { var from: String?; var dryRun = false }
struct BackupOpts { var slot: String?; var to: String? }

func parseValidateArgs(_ args: [String]) throws -> ValidateOpts {
    var opts = ValidateOpts()
    var i = 0
    while i < args.count {
        switch args[i] {
        case "--slot":
            guard i + 1 < args.count else { throw SaveUsageFault("validate: --slot needs a value") }
            opts.slot = args[i + 1]; i += 2
        default:
            throw SaveUsageFault("validate: unknown option \"\(args[i])\" (run noitaforge-save with no arguments for usage)")
        }
    }
    return opts
}

func parseRestoreArgs(_ args: [String], _ verb: String) throws -> RestoreOpts {
    var opts = RestoreOpts()
    var i = 0
    while i < args.count {
        switch args[i] {
        case "--slot":
            guard i + 1 < args.count else { throw SaveUsageFault("\(verb): --slot needs a value") }
            opts.slot = args[i + 1]; i += 2
        case "--from":
            guard i + 1 < args.count else { throw SaveUsageFault("\(verb): --from needs a value") }
            opts.from = args[i + 1]; i += 2
        case "--dry-run":
            opts.dryRun = true; i += 1
        default:
            throw SaveUsageFault("\(verb): unknown option \"\(args[i])\" (run noitaforge-save with no arguments for usage)")
        }
    }
    guard let slot = opts.slot, !slot.isEmpty else { throw SaveUsageFault("\(verb): --slot is required") }
    guard let from = opts.from, !from.isEmpty else { throw SaveUsageFault("\(verb): --from is required") }
    opts.slot = slot; opts.from = from
    return opts
}

func parseRestoreAllArgs(_ args: [String]) throws -> RestoreAllOpts {
    var opts = RestoreAllOpts()
    var i = 0
    while i < args.count {
        switch args[i] {
        case "--from":
            guard i + 1 < args.count else { throw SaveUsageFault("restore-all: --from needs a value") }
            opts.from = args[i + 1]; i += 2
        case "--dry-run":
            opts.dryRun = true; i += 1
        default:
            throw SaveUsageFault("restore-all: unknown option \"\(args[i])\" (run noitaforge-save with no arguments for usage)")
        }
    }
    guard let from = opts.from, !from.isEmpty else { throw SaveUsageFault("restore-all: --from is required") }
    return opts
}

func parseBackupArgs(_ args: [String]) throws -> BackupOpts {
    var opts = BackupOpts()
    var i = 0
    while i < args.count {
        switch args[i] {
        case "--slot":
            guard i + 1 < args.count else { throw SaveUsageFault("backup: --slot needs a value") }
            opts.slot = args[i + 1]; i += 2
        case "--to":
            guard i + 1 < args.count else { throw SaveUsageFault("backup: --to needs a value") }
            opts.to = args[i + 1]; i += 2
        default:
            throw SaveUsageFault("backup: unknown option \"\(args[i])\" (run noitaforge-save with no arguments for usage)")
        }
    }
    guard let slot = opts.slot, !slot.isEmpty else { throw SaveUsageFault("backup: --slot is required") }
    opts.slot = slot
    return opts
}

// MARK: - the verbs

func cmdList() throws {
    print(saveFormatList(saveRoot: saveRootDir()))
}

func cmdValidate(_ opts: ValidateOpts) throws -> Bool {
    let report = try saveValidate(saveRoot: saveRootDir(), slot: opts.slot)
    print(saveFormatReport(report))
    return report.valid
}

func cmdSnapshot(_ args: [String]) throws {
    guard args.count <= 1 else {
        throw SaveUsageFault("snapshot: takes at most one name (run noitaforge-save with no arguments for usage)")
    }
    let name = args.first
    let dest = try saveCreateSnapshot(name: name, saveRoot: saveRootDir(), actionPrefix: "snapshot")
    saveEprint("noitaforge-save: snapshot stored at \(dest)")
}

func cmdRestore(_ opts: RestoreOpts) throws {
    guard let slot = opts.slot, let from = opts.from else {
        throw SaveUsageFault("restore: --slot and --from are required") // parse enforces; belt and braces
    }
    if opts.dryRun {
        // The same shape cloudfetch's import dry-run prints: the plan, no writes.
        print("dry run: would snapshot the whole save first (snapshots/pre-restore-\(slot)-<timestamp>),")
        print("dry run: then replace \(saveRootDir())/\(slot) from snapshot \"\(from)\".")
        print("dry run: nothing was written.")
        return
    }
    let outcome = try saveRestoreFromSnapshot(slot: slot, snapshotName: from,
                                              saveRoot: saveRootDir(), dryRun: false)
    if let pre = outcome.preSnapshot {
        saveEprint("noitaforge-save: the previous save is protected at \(pre)")
    }
    saveEprint("noitaforge-save: slot \(slot) restored from snapshot \"\(from)\" at \(outcome.slotPath)")
    // Validate what was restored, so the owner sees the state immediately.
    let report = try saveValidate(saveRoot: saveRootDir(), slot: slot)
    saveEprint("noitaforge-save: post-restore validation: \(report.valid ? "VALID" : "INVALID (\(report.errorCount) error(s), \(report.warningCount) warning(s))")")
}

func cmdRestoreAll(_ opts: RestoreAllOpts) throws {
    guard let from = opts.from else {
        throw SaveUsageFault("restore-all: --from is required") // parse enforces; belt and braces
    }
    if opts.dryRun {
        print("dry run: would snapshot the whole save first (snapshots/pre-restore-all-<timestamp>),")
        print("dry run: then replace \(saveRootDir()) with snapshot \"\(from)\"'s contents.")
        print("dry run: nothing was written.")
        return
    }
    let outcome = try saveRestoreAll(snapshotName: from, saveRoot: saveRootDir(), dryRun: false)
    if let pre = outcome.preSnapshot {
        saveEprint("noitaforge-save: the previous save is protected at \(pre)")
    }
    saveEprint("noitaforge-save: the whole save was restored from snapshot \"\(from)\" at \(outcome.saveRoot)")
    // Validate what was restored, so the owner sees the state immediately.
    let report = try saveValidate(saveRoot: saveRootDir(), slot: nil)
    saveEprint("noitaforge-save: post-restore validation: \(report.valid ? "VALID" : "INVALID (\(report.errorCount) error(s), \(report.warningCount) warning(s))")")
}

func cmdDeleteBackup(_ args: [String]) throws {
    guard args.count == 1 else {
        throw SaveUsageFault("delete-backup: takes exactly one name (run noitaforge-save with no arguments for usage)")
    }
    try saveDeleteBackup(name: args[0])
    saveEprint("noitaforge-save: backup deleted: \(args[0])")
}

func cmdWipeSlot(_ args: [String]) throws {
    guard args.count == 1 else {
        throw SaveUsageFault("wipe-slot: takes exactly one slot name (run noitaforge-save with no arguments for usage)")
    }
    let snapshot = try saveWipeSlot(slot: args[0], saveRoot: saveRootDir())
    saveEprint("noitaforge-save: slot wiped: \(args[0]) (previous save protected at snapshot \(snapshot))")
}

func cmdDeleteSnapshot(_ args: [String]) throws {
    guard args.count == 1 else {
        throw SaveUsageFault("delete-snapshot: takes exactly one name (run noitaforge-save with no arguments for usage)")
    }
    try saveDeleteSnapshot(name: args[0])
    saveEprint("noitaforge-save: snapshot \"\(args[0])\" deleted")
}

func cmdBackup(_ opts: BackupOpts) throws {
    guard let slot = opts.slot else { throw SaveUsageFault("backup: --slot is required") }
    let dest = try saveCreateBackup(slot: slot, to: opts.to, saveRoot: saveRootDir())
    saveEprint("noitaforge-save: slot \(slot) backed up to \(dest)")
    saveEprint("noitaforge-save: restore it with: noitaforge-save restore-backup --slot \(slot) --from \(dest)")
}

func cmdRestoreBackup(_ opts: RestoreOpts) throws {
    guard let slot = opts.slot, let from = opts.from else {
        throw SaveUsageFault("restore-backup: --slot and --from are required")
    }
    if opts.dryRun {
        print("dry run: would verify the backup manifest byte for byte, then snapshot the")
        print("dry run: whole save (snapshots/pre-restore-backup-\(slot)-<timestamp>) and replace")
        print("dry run: \(slot) from \(from). Nothing was written.")
        return
    }
    let outcome = try saveRestoreFromBackup(slot: slot, backupDir: from,
                                            saveRoot: saveRootDir(), dryRun: false)
    if let pre = outcome.preSnapshot {
        saveEprint("noitaforge-save: the previous save is protected at \(pre)")
    }
    saveEprint("noitaforge-save: slot \(slot) restored from backup \(from) at \(outcome.slotPath)")
    let report = try saveValidate(saveRoot: saveRootDir(), slot: slot)
    saveEprint("noitaforge-save: post-restore validation: \(report.valid ? "VALID" : "INVALID (\(report.errorCount) error(s), \(report.warningCount) warning(s))")")
}

// MARK: - dispatch

func runSaveCLI(_ args: [String]) -> Int32 {
    guard let verb = args.first else {
        printSaveUsage()
        return 2
    }
    let rest = Array(args.dropFirst())
    do {
        switch verb {
        case "list": try cmdList()
        case "validate": return try cmdValidate(parseValidateArgs(rest)) ? 0 : 1
        case "snapshot": try cmdSnapshot(rest)
        case "restore": try cmdRestore(parseRestoreArgs(rest, "restore"))
        case "restore-all": try cmdRestoreAll(parseRestoreAllArgs(rest))
        case "delete-snapshot": try cmdDeleteSnapshot(rest)
        case "delete-backup": try cmdDeleteBackup(rest)
        case "backup": try cmdBackup(parseBackupArgs(rest))
        case "restore-backup": try cmdRestoreBackup(parseRestoreArgs(rest, "restore-backup"))
        case "wipe-slot": try cmdWipeSlot(rest)
        case "help", "--help", "-h":
            printSaveUsage()
        default:
            throw SaveUsageFault("unknown command \"\(verb)\"; run noitaforge-save with no arguments for usage")
        }
        return 0
    } catch let e as SaveUsageFault {
        saveEprint("noitaforge-save: \(e.message)")
        return 2
    } catch let e as SaveRuntimeFault {
        saveEprint("noitaforge-save: \(e.message)")
        return 1
    } catch {
        saveEprint("noitaforge-save: \(error)")
        return 1
    }
}

@main
struct SaveMain {
    static func main() {
#if SAVETEST
        runSaveTestHarness(CommandLine.arguments)
#else
        exit(runSaveCLI(Array(CommandLine.arguments.dropFirst())))
#endif
    }
}