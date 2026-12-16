import Foundation

// save_test.swift — offline harness for tools/save.swift + tools/save_core.swift.
// Drives the real validator, listing, snapshot, backup and restore code
// in-process against synthetic save trees under a FAKE HOME (set at harness
// start, so the owner's real save root and snapshots are never touched:
// every root lives under NSTemporaryDirectory()). No network, no game, no
// display, no writes outside the temp area.
//
// Build (all three files are library files; the CLI's @main struct is the
// entry point, and -DSAVETEST switches it to the harness):
//   xcrun swiftc -parse-as-library -DSAVETEST tools/save_core.swift tools/save.swift tools/save_test.swift -o build/native/save_test
// (the -D flag must be glued to the name: "-D SAVETEST" is not picked up)
// Run:   build/native/save_test

var saveTestPass = 0
var saveTestFail = 0

func check(_ label: String, _ diffs: [String]) {
    if diffs.isEmpty {
        saveTestPass += 1
        print("PASS: \(label)")
    } else {
        saveTestFail += 1
        print("FAIL: \(label)")
        for d in diffs { print("      \(d)") }
    }
}

let saveTestFm = FileManager.default

// MARK: - fixtures

func saveTestWrite(_ path: String, _ contents: String) throws {
    let dir = (path as NSString).deletingLastPathComponent
    try saveTestFm.createDirectory(atPath: dir, withIntermediateDirectories: true)
    try contents.write(toFile: path, atomically: true, encoding: .utf8)
}

let GOOD_PLAYER_XML = "<player><id>1</id><name>tester</name></player>"
let GOOD_WORLD_XML = "<world><seed>42</seed></world>"

// A structurally good save: save00 with the required world/, player.xml,
// world_state.xml, persistent/ (plus the real tree's stats/), and a
// save_shared with its config.xml.
func makeGoodSave(root: String) throws {
    try saveTestWrite(root + "/save00/player.xml", GOOD_PLAYER_XML)
    try saveTestWrite(root + "/save00/world_state.xml", GOOD_WORLD_XML)
    try saveTestWrite(root + "/save00/world/area_-1.bin", "WORLD-DATA")
    try saveTestWrite(root + "/save00/persistent/flags/placeholder", "")
    try saveTestWrite(root + "/save00/stats/_stats.salakieli", "STATS")
    try saveTestWrite(root + "/save00/mod_config.xml", "<mod_config />")
    try saveTestWrite(root + "/save_shared/config.xml", "<SaveSettings sandbox=\"0\" />")
}

func saveTestRead(_ path: String) -> String? {
    try? String(contentsOfFile: path, encoding: .utf8)
}

func expectFault(_ block: () throws -> Void, _ label: String, containing: String, fault: Any.Type) {
    do {
        try block()
        check(label, ["no fault thrown; expected \(containing)"])
    } catch let e as SaveUsageFault {
        check(label, e.message.contains(containing) ? [] : ["usage fault: \(e.message)"])
    } catch let e as SaveRuntimeFault {
        check(label, e.message.contains(containing) ? [] : ["runtime fault: \(e.message)"])
    } catch {
        check(label, ["unexpected error type: \(error)"])
    }
}

// MARK: - validation

func testSaveValidation(_ work: String) {
    func fresh(_ name: String) -> String { work + "/val-" + name; }

    // The good tree validates clean.
    do {
        let root = fresh("good")
        try makeGoodSave(root: root)
        let r = try saveValidate(saveRoot: root, slot: nil)
        check("validate: a good save is VALID", r.valid && r.errorCount == 0 ? [] : ["got \(r.errorCount) errors: \(r.findings)"])
        check("validate: the report says VALID", saveFormatReport(r).contains("result: VALID") ? [] : ["got \(saveFormatReport(r))"])
        // save01-style slots validate too.
        try saveTestWrite(root + "/save03/player.xml", GOOD_PLAYER_XML)
        try saveTestWrite(root + "/save03/world_state.xml", GOOD_WORLD_XML)
        try saveTestWrite(root + "/save03/world/area.bin", "X")
        try saveTestWrite(root + "/save03/persistent/f", "")
        let r2 = try saveValidate(saveRoot: root, slot: "save03")
        check("validate: --slot save03 checks just that slot", r2.valid ? [] : ["got \(r2.findings)"])
    } catch {
        check("validate: a good save is VALID", ["unexpected error: \(error)"])
    }

    // Missing world/.
    do {
        let root = fresh("missing-world")
        try makeGoodSave(root: root)
        try saveTestFm.removeItem(atPath: root + "/save00/world")
        let r = try saveValidate(saveRoot: root, slot: nil)
        check("validate: missing world/ is an error",
              !r.valid && r.findings.contains { $0.severity == .error && $0.message.contains("missing world/") } ? [] : ["got \(r.findings)"])
    } catch {
        check("validate: missing world/ is an error", ["unexpected error: \(error)"])
    }

    // Truncated player.xml (unclosed tag) and an empty one.
    do {
        let root = fresh("truncated")
        try makeGoodSave(root: root)
        try saveTestWrite(root + "/save00/player.xml", "<player><id>1</id>") // truncated mid-document
        let r = try saveValidate(saveRoot: root, slot: "save00")
        check("validate: a truncated player.xml is corrupt",
              !r.valid && r.findings.contains { $0.message.contains("player.xml") && $0.message.contains("corrupt") } ? [] : ["got \(r.findings)"])
    } catch {
        check("validate: a truncated player.xml is corrupt", ["unexpected error: \(error)"])
    }
    do {
        let root = fresh("empty-xml")
        try makeGoodSave(root: root)
        try saveTestWrite(root + "/save00/world_state.xml", "")
        let r = try saveValidate(saveRoot: root, slot: "save00")
        check("validate: a 0-byte world_state.xml is flagged as truncated",
              !r.valid && r.findings.contains { $0.message.contains("world_state.xml") && $0.message.contains("empty (0 bytes)") } ? [] : ["got \(r.findings)"])
    } catch {
        check("validate: a 0-byte world_state.xml is flagged as truncated", ["unexpected error: \(error)"])
    }

    // Missing required files.
    do {
        let root = fresh("missing-files")
        try makeGoodSave(root: root)
        try saveTestFm.removeItem(atPath: root + "/save00/world_state.xml")
        try saveTestFm.removeItem(atPath: root + "/save00/persistent")
        let r = try saveValidate(saveRoot: root, slot: nil)
        check("validate: missing world_state.xml is an error, missing persistent/ is a warning",
              r.findings.contains { $0.severity == .error && $0.message.contains("missing world_state.xml") } && r.findings.contains { $0.severity == .warning && $0.message.contains("missing persistent/") } ? [] : ["got \(r.findings)"])
    } catch {
        check("validate: missing world_state.xml is an error, missing persistent/ is a warning", ["unexpected error: \(error)"])
    }

    // Missing expected slots.
    do {
        let root = fresh("missing-slots")
        try saveTestWrite(root + "/save_shared/config.xml", "<SaveSettings />")
        let r = try saveValidate(saveRoot: root, slot: nil)
        check("validate: a missing save00 is an expected-slot error",
              !r.valid && r.findings.contains { $0.message.contains("expected slot \"save00\" is missing") } ? [] : ["got \(r.findings)"])
    } catch {
        check("validate: a missing save00 is an expected-slot error", ["unexpected error: \(error)"])
    }
    do {
        let root = fresh("no-shared")
        try makeGoodSave(root: root)
        try saveTestFm.removeItem(atPath: root + "/save_shared")
        let r = try saveValidate(saveRoot: root, slot: nil)
        check("validate: a missing save_shared is an expected-slot error",
              r.findings.contains { $0.message.contains("expected slot \"save_shared\" is missing") } ? [] : ["got \(r.findings)"])
    } catch {
        check("validate: a missing save_shared is an expected-slot error", ["unexpected error: \(error)"])
    }

    // Warnings: empty save_shared, empty world/, a symlink, a stray root file.
    do {
        let root = fresh("warnings")
        try makeGoodSave(root: root)
        try saveTestWrite(root + "/save_shared/empty-note", "") // keep it non-empty below
        try saveTestFm.removeItem(atPath: root + "/save_shared/empty-note")
        try saveTestFm.removeItem(atPath: root + "/save_shared/config.xml") // now empty
        try saveTestWrite(root + "/save01/player.xml", GOOD_PLAYER_XML)
        try saveTestWrite(root + "/save01/world_state.xml", GOOD_WORLD_XML)
        try saveTestWrite(root + "/save01/world/x.bin", "X")
        try saveTestWrite(root + "/save01/persistent/f", "")
        try saveTestFm.createSymbolicLink(atPath: root + "/save01/link.xml", withDestinationPath: root + "/save01/player.xml")
        try saveTestWrite(root + "/stray.txt", "hello")
        let r = try saveValidate(saveRoot: root, slot: nil)
        check("validate: an empty save_shared warns", r.findings.contains { $0.severity == .warning && $0.message.contains("save_shared is empty") } ? [] : ["got \(r.findings)"])
        check("validate: a symlink in a slot warns", r.findings.contains { $0.severity == .warning && $0.message.contains("symlink") } ? [] : ["got \(r.findings)"])
        check("validate: a stray file at the save root warns", r.findings.contains { $0.message.contains("unexpected file at the save root: stray.txt") } ? [] : ["got \(r.findings)"])
        check("validate: warnings alone keep the save VALID", r.valid ? [] : ["got \(r.findings)"])
    } catch {
        check("validate: warnings are collected", ["unexpected error: \(error)"])
    }

    // A save root that is not a directory.
    do {
        let root = fresh("not-a-dir")
        try saveTestWrite(root, "i am a file, not a directory")
        let r = try saveValidate(saveRoot: root, slot: nil)
        check("validate: a non-directory save root is an error",
              !r.valid && r.findings.contains { $0.message.contains("not a directory") } ? [] : ["got \(r.findings)"])
    } catch {
        check("validate: a non-directory save root is an error", ["unexpected error: \(error)"])
    }

    // Slot-name safety: bad names are usage faults, even for --slot.
    expectFault({ _ = try saveValidate(saveRoot: work + "/whatever", slot: "../etc") },
                "validate: a slot name with .. is a usage fault", containing: "slot must be saveNN or save_shared", fault: SaveUsageFault.self)
    expectFault({ _ = try saveValidate(saveRoot: work + "/whatever", slot: "save00/../save01") },
                "validate: a slot name with a separator is a usage fault", containing: "slot must be saveNN or save_shared", fault: SaveUsageFault.self)
}

// MARK: - listing

func testSaveListing(_ work: String) {
    do {
        let root = work + "/list-good"
        try makeGoodSave(root: root)
        // One snapshot and one backup so all three sections have content.
        _ = try saveCreateSnapshot(name: "list-snap", saveRoot: root, actionPrefix: "snapshot")
        _ = try saveCreateBackup(slot: "save00", to: nil, saveRoot: root) // default backups root, so list shows it
        let text = saveFormatList(saveRoot: root)
        check("list: the save root is shown", text.contains("save root: \(root)") ? [] : ["got \(text)"])
        check("list: slots are listed with sizes", text.contains("save00") && text.contains("save_shared") ? [] : ["got \(text)"])
        check("list: the snapshot is listed", text.contains("list-snap") ? [] : ["got \(text)"])
        check("list: the backup is listed with its manifest status", text.contains("manifest: ok") ? [] : ["got \(text)"])
        check("list: sections are present", text.contains("slots:") && text.contains("snapshots (") && text.contains("backups (") ? [] : ["got \(text)"])
    } catch {
        check("list: the listing renders", ["unexpected error: \(error)"])
    }
    do {
        let text = saveFormatList(saveRoot: work + "/list-nothing-here")
        check("list: a missing save root renders gracefully", text.contains("(no save root yet)") ? [] : ["got \(text)"])
    }
    check("bytes: formatting matches du-style units",
          saveFormatBytes(512) == "512 B" && saveFormatBytes(2048) == "2K" && saveFormatBytes(5 * 1024 * 1024) == "5.0M" && saveFormatBytes(3 * 1024 * 1024 * 1024) == "3.0G"
              ? [] : ["got \(saveFormatBytes(512)) \(saveFormatBytes(2048)) \(saveFormatBytes(5 * 1024 * 1024)) \(saveFormatBytes(3 * 1024 * 1024 * 1024))"])
}

// MARK: - snapshots

func testSaveSnapshots(_ work: String) {
    let snapRoot = saveSnapshotsRoot() // under the fake HOME
    do {
        let root = work + "/snap-good"
        try makeGoodSave(root: root)
        let dest = try saveCreateSnapshot(name: "manual-one", saveRoot: root, actionPrefix: "snapshot")
        check("snapshot: a named snapshot is created under the snapshots root",
              dest == snapRoot + "/manual-one" && saveTestFm.fileExists(atPath: dest + "/save00/player.xml") ? [] : ["got \(dest)"])
        check("snapshot: the copy holds the save's contents",
              saveTestRead(dest + "/save00/player.xml") == GOOD_PLAYER_XML ? [] : ["content mismatch"])
        // A duplicate name is refused (save-snapshot.sh's rule).
        expectFault({ _ = try saveCreateSnapshot(name: "manual-one", saveRoot: root, actionPrefix: "snapshot") },
                    "snapshot: a duplicate name is refused", containing: "already exists", fault: SaveRuntimeFault.self)
        // An automatic name works and bumps on collision.
        let auto1 = try saveCreateSnapshot(name: nil, saveRoot: root, actionPrefix: "snapshot")
        let auto2 = try saveCreateSnapshot(name: nil, saveRoot: root, actionPrefix: "snapshot")
        check("snapshot: automatic names are unique", auto1 != auto2 && saveTestFm.fileExists(atPath: auto1) && saveTestFm.fileExists(atPath: auto2) ? [] : ["got \(auto1) / \(auto2)"])
        // The listing shows it.
        let names = saveListSnapshots().map { $0.name }
        check("snapshot: the listing includes the snapshots", names.contains("manual-one") ? [] : ["got \(names)"])
        // Delete works; a missing name and a traversal name are faults.
        try saveDeleteSnapshot(name: "manual-one")
        check("snapshot: delete removes it", !saveTestFm.fileExists(atPath: snapRoot + "/manual-one") ? [] : ["still there"])
        expectFault({ try saveDeleteSnapshot(name: "no-such-snap") },
                    "snapshot: deleting a missing name is an error", containing: "does not exist", fault: SaveRuntimeFault.self)
        expectFault({ try saveDeleteSnapshot(name: "../escape") },
                    "snapshot: a traversal name is a usage fault", containing: "single path component", fault: SaveUsageFault.self)
        // Snapshotting a missing save root is an error.
        expectFault({ _ = try saveCreateSnapshot(name: nil, saveRoot: work + "/snap-nothing", actionPrefix: "snapshot") },
                    "snapshot: a missing save root is an error", containing: "does not exist", fault: SaveRuntimeFault.self)
    } catch {
        check("snapshot: the lifecycle runs", ["unexpected error: \(error)"])
    }
}

// MARK: - restore from snapshot

func testSaveRestore(_ work: String) {
    do {
        let root = work + "/restore-good"
        try makeGoodSave(root: root)
        _ = try saveCreateSnapshot(name: "base", saveRoot: root, actionPrefix: "snapshot")
        // Modify the slot after the snapshot, then restore it.
        try saveTestWrite(root + "/save00/player.xml", "<player><name>changed</name></player>")
        try saveTestWrite(root + "/save00/world/new_area.bin", "NEW")
        let outcome = try saveRestoreFromSnapshot(slot: "save00", snapshotName: "base", saveRoot: root, dryRun: false)
        check("restore: the slot is back to the snapshot's state",
              saveTestRead(root + "/save00/player.xml") == GOOD_PLAYER_XML ? [] : ["got \(saveTestRead(root + "/save00/player.xml") ?? "nil")"])
        check("restore: files added after the snapshot are gone",
              !saveTestFm.fileExists(atPath: root + "/save00/world/new_area.bin") ? [] : ["still there"])
        check("restore: the pre-restore snapshot protects the previous state",
              outcome.preSnapshot != nil && saveTestFm.fileExists(atPath: outcome.preSnapshot! + "/save00/player.xml") ? [] : ["got \(outcome.preSnapshot ?? "nil")"])
        let prePlayer = saveTestFm.contents(atPath: (outcome.preSnapshot ?? "") + "/save00/player.xml").flatMap { String(data: $0, encoding: .utf8) }
        check("restore: the pre-restore snapshot holds the CHANGED player.xml",
              prePlayer == "<player><name>changed</name></player>" ? [] : ["got \(prePlayer ?? "nil")"])
        check("restore: the outcome points at the slot",
              outcome.slotPath == saveResolvedPath(root) + "/save00" ? [] : ["got \(outcome.slotPath)"])
        // The restored slot validates.
        let r = try saveValidate(saveRoot: root, slot: "save00")
        check("restore: the restored slot is VALID", r.valid ? [] : ["got \(r.findings)"])
    } catch {
        check("restore: the happy path runs", ["unexpected error: \(error)"])
    }

    // A snapshot that holds no such slot.
    do {
        let root = work + "/restore-no-slot"
        try makeGoodSave(root: root)
        // A hand-made snapshot dir with only save_shared.
        let snapRoot = saveSnapshotsRoot()
        try saveTestWrite(snapRoot + "/shared-only/save_shared/config.xml", "<SaveSettings />")
        expectFault({ _ = try saveRestoreFromSnapshot(slot: "save00", snapshotName: "shared-only", saveRoot: root, dryRun: false) },
                    "restore: a snapshot without the slot is an error", containing: "holds no slot", fault: SaveRuntimeFault.self)
    } catch {
        check("restore: a snapshot without the slot is an error", ["unexpected error: \(error)"])
    }

    // Dry run writes nothing.
    do {
        let root = work + "/restore-dry"
        try makeGoodSave(root: root)
        _ = try saveCreateSnapshot(name: "base-dry", saveRoot: root, actionPrefix: "snapshot")
        try saveTestWrite(root + "/save00/player.xml", "<player><name>changed</name></player>")
        let snapsBefore = saveListSnapshots().count
        _ = try saveRestoreFromSnapshot(slot: "save00", snapshotName: "base-dry", saveRoot: root, dryRun: true)
        check("restore: a dry run changes nothing",
              saveTestRead(root + "/save00/player.xml") == "<player><name>changed</name></player>" && saveListSnapshots().count == snapsBefore
                  ? [] : ["the dry run wrote something"])
    } catch {
        check("restore: a dry run changes nothing", ["unexpected error: \(error)"])
    }

    // Name safety.
    do {
        let root = work + "/restore-names"
        try makeGoodSave(root: root)
        _ = try saveCreateSnapshot(name: "base-names", saveRoot: root, actionPrefix: "snapshot")
        expectFault({ _ = try saveRestoreFromSnapshot(slot: "../escape", snapshotName: "base-names", saveRoot: root, dryRun: false) },
                    "restore: a traversal slot name is a usage fault", containing: "slot must be saveNN or save_shared", fault: SaveUsageFault.self)
        expectFault({ _ = try saveRestoreFromSnapshot(slot: "save00", snapshotName: "a/b", saveRoot: root, dryRun: false) },
                    "restore: a traversal snapshot name is a usage fault", containing: "single path component", fault: SaveUsageFault.self)
        expectFault({ _ = try saveRestoreFromSnapshot(slot: "save00", snapshotName: "no-such", saveRoot: root, dryRun: false) },
                    "restore: a missing snapshot is an error", containing: "does not exist", fault: SaveRuntimeFault.self)
    } catch {
        check("restore: the name safety faults fire", ["unexpected error: \(error)"])
    }

    // A symlink inside the snapshot's slot is refused (import precedent).
    do {
        let root = work + "/restore-symlink"
        try makeGoodSave(root: root)
        let snapRoot = saveSnapshotsRoot()
        let snapSlot = snapRoot + "/link-snap/save00"
        try saveTestWrite(snapSlot + "/player.xml", GOOD_PLAYER_XML)
        try saveTestFm.createSymbolicLink(atPath: snapSlot + "/evil.xml", withDestinationPath: "/etc/passwd")
        expectFault({ _ = try saveRestoreFromSnapshot(slot: "save00", snapshotName: "link-snap", saveRoot: root, dryRun: false) },
                    "restore: a symlink in the source slot is refused", containing: "symlink", fault: SaveRuntimeFault.self)
    } catch {
        check("restore: a symlink in the source slot is refused", ["unexpected error: \(error)"])
    }

    // Restoring into a save root that does not exist yet: no snapshot needed.
    do {
        let root = work + "/restore-fresh-root"
        let srcRoot = work + "/restore-fresh-src"
        try makeGoodSave(root: srcRoot)
        let snapRoot = saveSnapshotsRoot()
        try saveTestWrite(snapRoot + "/fresh-snap/save00/player.xml", GOOD_PLAYER_XML)
        try saveTestWrite(snapRoot + "/fresh-snap/save00/world/x.bin", "X")
        let outcome = try saveRestoreFromSnapshot(slot: "save00", snapshotName: "fresh-snap", saveRoot: root, dryRun: false)
        check("restore: a fresh save root is created, no snapshot needed",
              outcome.preSnapshot == nil && saveTestRead(root + "/save00/player.xml") == GOOD_PLAYER_XML ? [] : ["got pre=\(outcome.preSnapshot ?? "nil"), player=\(saveTestRead(root + "/save00/player.xml") ?? "nil")"])
    } catch {
        check("restore: a fresh save root is created", ["unexpected error: \(error)"])
    }
}

// MARK: - whole-save restore (restore-all: the retired save-snapshot.sh's contract)

func testSaveRestoreAll(_ work: String) {
    do {
        let root = work + "/restore-all-good"
        try makeGoodSave(root: root)
        _ = try saveCreateSnapshot(name: "all-base", saveRoot: root, actionPrefix: "snapshot")
        // Change the save after the snapshot: a slot file, a stray top-level
        // file (only a whole-save restore brings those back), and an added
        // slot that the snapshot never saw.
        try saveTestWrite(root + "/save00/player.xml", "<player><name>changed</name></player>")
        try saveTestWrite(root + "/stray-note.txt", "added after the snapshot")
        try saveTestWrite(root + "/save02/player.xml", GOOD_PLAYER_XML)
        let outcome = try saveRestoreAll(snapshotName: "all-base", saveRoot: root, dryRun: false)
        check("restore-all: the whole save root matches the snapshot again",
              saveTestRead(root + "/save00/player.xml") == GOOD_PLAYER_XML
                  && !saveTestFm.fileExists(atPath: root + "/stray-note.txt")
                  && !saveTestFm.fileExists(atPath: root + "/save02")
                  && saveTestRead(root + "/save_shared/config.xml") == "<SaveSettings sandbox=\"0\" />"
                  ? [] : ["the restored root diverged from the snapshot"])
        check("restore-all: the pre-restore-all snapshot holds the changed state",
              outcome.preSnapshot != nil
                  && saveTestRead(outcome.preSnapshot! + "/save00/player.xml") == "<player><name>changed</name></player>"
                  && saveTestRead(outcome.preSnapshot! + "/stray-note.txt") == "added after the snapshot"
                  ? [] : ["the pre-restore-all snapshot diverged"])
        // No stage/retired leftovers beside the save root.
        let parent = (root as NSString).deletingLastPathComponent
        let leftovers = ((try? saveTestFm.contentsOfDirectory(atPath: parent)) ?? [])
            .filter { $0.contains("restore-all-stage") || $0.contains("restore-all-retired") }
        check("restore-all: no stage or retired leftovers", leftovers.isEmpty ? [] : ["leftovers: \(leftovers)"])
    } catch {
        check("restore-all: the happy path runs", ["unexpected error: \(error)"])
    }
    do {
        // Dry run writes nothing.
        let root = work + "/restore-all-dry"
        try makeGoodSave(root: root)
        _ = try saveCreateSnapshot(name: "all-dry", saveRoot: root, actionPrefix: "snapshot")
        try saveTestWrite(root + "/save00/player.xml", "<player><name>changed</name></player>")
        let snapsBefore = saveListSnapshots().count
        _ = try saveRestoreAll(snapshotName: "all-dry", saveRoot: root, dryRun: true)
        check("restore-all: a dry run changes nothing",
              saveTestRead(root + "/save00/player.xml") == "<player><name>changed</name></player>"
                  && saveListSnapshots().count == snapsBefore
                  ? [] : ["the dry run wrote something"])
    } catch {
        check("restore-all: a dry run changes nothing", ["unexpected error: \(error)"])
    }
    do {
        // Error paths: missing snapshot, traversal name, symlink in the snapshot.
        let root = work + "/restore-all-errors"
        try makeGoodSave(root: root)
        expectFault({ _ = try saveRestoreAll(snapshotName: "no-such-all", saveRoot: root, dryRun: false) },
                    "restore-all: a missing snapshot is an error", containing: "does not exist", fault: SaveRuntimeFault.self)
        expectFault({ _ = try saveRestoreAll(snapshotName: "../escape", saveRoot: root, dryRun: false) },
                    "restore-all: a traversal name is a usage fault", containing: "single path component", fault: SaveUsageFault.self)
        let snapRoot = saveSnapshotsRoot()
        try saveTestWrite(snapRoot + "/all-link/save00/player.xml", GOOD_PLAYER_XML)
        try saveTestFm.createSymbolicLink(atPath: snapRoot + "/all-link/evil", withDestinationPath: "/etc/passwd")
        expectFault({ _ = try saveRestoreAll(snapshotName: "all-link", saveRoot: root, dryRun: false) },
                    "restore-all: a symlink in the snapshot is refused", containing: "symlink", fault: SaveRuntimeFault.self)
        // The refusals changed nothing.
        check("restore-all: the refusals changed nothing",
              saveTestRead(root + "/save00/player.xml") == GOOD_PLAYER_XML ? [] : ["the slot changed"])
    } catch {
        check("restore-all: the error paths fire", ["unexpected error: \(error)"])
    }
    do {
        // No save root yet: no pre-snapshot, the root is created from the snapshot.
        let root = work + "/restore-all-fresh"
        let snapRoot = saveSnapshotsRoot()
        try saveTestWrite(snapRoot + "/all-fresh/save00/player.xml", GOOD_PLAYER_XML)
        try saveTestWrite(snapRoot + "/all-fresh/save_shared/config.xml", "<SaveSettings />")
        let outcome = try saveRestoreAll(snapshotName: "all-fresh", saveRoot: root, dryRun: false)
        check("restore-all: a missing save root is created, no snapshot needed",
              outcome.preSnapshot == nil && saveTestRead(root + "/save00/player.xml") == GOOD_PLAYER_XML
                  && saveTestRead(root + "/save_shared/config.xml") == "<SaveSettings />"
                  ? [] : ["got pre=\(outcome.preSnapshot ?? "nil")"])
    } catch {
        check("restore-all: a missing save root is created", ["unexpected error: \(error)"])
    }
    // A save root under the game dir is refused (the shared root refusal).
    let badRoot = saveGameDirValue() + "/sneaky-save"
    expectFault({ _ = try saveRestoreAll(snapshotName: "all-base", saveRoot: badRoot, dryRun: false) },
                "restore-all: a save root inside the game dir is refused", containing: "game directory", fault: SaveRuntimeFault.self)
}

// MARK: - backup + restore-backup

func testSaveBackup(_ work: String) {
    do {
        let root = work + "/backup-good"
        try makeGoodSave(root: root)
        let dest = try saveCreateBackup(slot: "save00", to: work + "/backup-out", saveRoot: root)
        check("backup: the backup dir is created with the slot's contents",
              saveTestRead(dest + "/player.xml") == GOOD_PLAYER_XML && saveTestFm.fileExists(atPath: dest + "/world/area_-1.bin") ? [] : ["got \(dest)"])
        check("backup: the manifest sits beside the contents",
              saveTestFm.fileExists(atPath: dest + "/" + SAVE_BACKUP_MANIFEST) ? [] : ["no manifest"])
        // The manifest verifies.
        try saveVerifyBackupManifest(dir: dest)
        check("backup: the manifest verifies byte for byte", [])
        // The manifest lists the files with sizes and sha256.
        let manifest = saveTestRead(dest + "/" + SAVE_BACKUP_MANIFEST) ?? ""
        let lines = manifest.split(separator: "\n", omittingEmptySubsequences: true)
        check("backup: the manifest has one line per file (relpath, bytes, sha256)",
              lines.count >= 4 && lines.allSatisfy { $0.split(separator: "\t").count == 3 } ? [] : ["got \(lines.count) lines"])
        // The default backup root works too.
        let defaultDest = try saveCreateBackup(slot: "save_shared", to: nil, saveRoot: root)
        check("backup: the default dir is the backups root",
              saveIsUnder(defaultDest, saveBackupsRoot()) ? [] : ["got \(defaultDest)"])
    } catch {
        check("backup: the happy path runs", ["unexpected error: \(error)"])
    }

    // Safety refusals for --to.
    do {
        let root = work + "/backup-safety"
        try makeGoodSave(root: root)
        expectFault({ _ = try saveCreateBackup(slot: "save00", to: root + "/inside-save", saveRoot: root) },
                    "backup: --to inside the save root is refused", containing: "refusing to write inside", fault: SaveRuntimeFault.self)
        let gameDir = saveGameDirValue() // default: fakeHome/noitaforge/game
        try saveTestFm.createDirectory(atPath: gameDir, withIntermediateDirectories: true)
        expectFault({ _ = try saveCreateBackup(slot: "save00", to: gameDir + "/loot", saveRoot: root) },
                    "backup: --to inside the game dir is refused", containing: "game directory", fault: SaveRuntimeFault.self)
        // A fake repo tree is refused too.
        let fakeRepo = work + "/fake-repo"
        try saveTestFm.createDirectory(atPath: fakeRepo + "/.git", withIntermediateDirectories: true)
        expectFault({ _ = try saveCreateBackup(slot: "save00", to: fakeRepo + "/loot", saveRoot: root) },
                    "backup: --to inside a repo tree is refused", containing: "repo tree", fault: SaveRuntimeFault.self)
        // A missing slot is an error.
        expectFault({ _ = try saveCreateBackup(slot: "save09", to: work + "/backup-out2", saveRoot: root) },
                    "backup: a missing slot is an error", containing: "does not exist", fault: SaveRuntimeFault.self)
        // A slot with a symlink is refused.
        try saveTestFm.createSymbolicLink(atPath: root + "/save00/evil.xml", withDestinationPath: "/etc/passwd")
        expectFault({ _ = try saveCreateBackup(slot: "save00", to: work + "/backup-out3", saveRoot: root) },
                    "backup: a symlink in the slot is refused", containing: "symlink", fault: SaveRuntimeFault.self)
    } catch {
        check("backup: the safety refusals fire", ["unexpected error: \(error)"])
    }

    // restore-backup: happy path, tamper refusal, missing manifest.
    do {
        let root = work + "/backup-restore"
        try makeGoodSave(root: root)
        let dest = try saveCreateBackup(slot: "save00", to: work + "/backup-restore-out", saveRoot: root)
        try saveTestWrite(root + "/save00/player.xml", "<player><name>changed</name></player>")
        let outcome = try saveRestoreFromBackup(slot: "save00", backupDir: dest, saveRoot: root, dryRun: false)
        check("restore-backup: the slot is restored from the backup",
              saveTestRead(root + "/save00/player.xml") == GOOD_PLAYER_XML ? [] : ["got \(saveTestRead(root + "/save00/player.xml") ?? "nil")"])
        check("restore-backup: the manifest is not copied into the slot",
              !saveTestFm.fileExists(atPath: root + "/save00/" + SAVE_BACKUP_MANIFEST) ? [] : ["the manifest leaked into the slot"])
        check("restore-backup: the pre-restore-backup snapshot protects the previous state",
              outcome.preSnapshot != nil ? [] : ["no pre-snapshot"])
    } catch {
        check("restore-backup: the happy path runs", ["unexpected error: \(error)"])
    }
    do {
        let root = work + "/backup-tamper"
        try makeGoodSave(root: root)
        let dest = try saveCreateBackup(slot: "save00", to: work + "/backup-tamper-out", saveRoot: root)
        // Tamper with a backed-up file after the manifest was written, keeping
        // the byte count identical so the sha256 check (not the size check) fires.
        try saveTestWrite(dest + "/player.xml", "<player><id>1</id><name>TAMPER</name></player>")
        let playerBefore = saveTestRead(root + "/save00/player.xml")
        expectFault({ _ = try saveRestoreFromBackup(slot: "save00", backupDir: dest, saveRoot: root, dryRun: false) },
                    "restore-backup: a tampered backup is refused", containing: "sha256 mismatch", fault: SaveRuntimeFault.self)
        check("restore-backup: a refused restore changes nothing",
              saveTestRead(root + "/save00/player.xml") == playerBefore ? [] : ["the slot changed"])
        // A missing manifest is refused.
        let noManifest = work + "/backup-no-manifest"
        try saveTestWrite(noManifest + "/player.xml", GOOD_PLAYER_XML)
        expectFault({ _ = try saveRestoreFromBackup(slot: "save00", backupDir: noManifest, saveRoot: root, dryRun: false) },
                    "restore-backup: a dir without a manifest is refused", containing: "not a noitaforge-save backup", fault: SaveRuntimeFault.self)
    } catch {
        check("restore-backup: the tamper refusal fires", ["unexpected error: \(error)"])
    }
    // Dry run writes nothing.
    do {
        let root = work + "/backup-restore-dry"
        try makeGoodSave(root: root)
        let dest = try saveCreateBackup(slot: "save00", to: work + "/backup-restore-dry-out", saveRoot: root)
        try saveTestWrite(root + "/save00/player.xml", "<player><name>changed</name></player>")
        let snapsBefore = saveListSnapshots().count
        _ = try saveRestoreFromBackup(slot: "save00", backupDir: dest, saveRoot: root, dryRun: true)
        check("restore-backup: a dry run changes nothing",
              saveTestRead(root + "/save00/player.xml") == "<player><name>changed</name></player>" && saveListSnapshots().count == snapsBefore
                  ? [] : ["the dry run wrote something"])
    } catch {
        check("restore-backup: a dry run changes nothing", ["unexpected error: \(error)"])
    }
}

// MARK: - delete-backup + wipe-slot (fixture trees only, fake HOME)

func testSaveDeleteWipe(_ work: String) {
    do {
        let root = work + "/wipe-good"
        try makeGoodSave(root: root)
        // A second, complete slot to wipe.
        try saveTestWrite(root + "/save01/player.xml", GOOD_PLAYER_XML)
        try saveTestWrite(root + "/save01/world_state.xml", GOOD_WORLD_XML)
        try saveTestWrite(root + "/save01/world/area_-1.bin", "WORLD-DATA")
        try saveTestWrite(root + "/save01/persistent/flags/placeholder", "")

        // delete-backup lifecycle (default backups root under the fake HOME).
        let backupDest = try saveCreateBackup(slot: "save01", to: nil, saveRoot: root)
        let backupName = (backupDest as NSString).lastPathComponent
        check("delete-backup: the backup is listed before deletion",
              saveListBackups().map { $0.name }.contains(backupName) ? [] : ["got \(saveListBackups().map { $0.name })"])
        try saveDeleteBackup(name: backupName)
        check("delete-backup: deletion removes the backup dir and its listing",
              !saveTestFm.fileExists(atPath: backupDest) && !saveListBackups().map { $0.name }.contains(backupName) ? [] : ["still there"])
        expectFault({ try saveDeleteBackup(name: "no-such-backup") },
                    "delete-backup: deleting a missing name is an error", containing: "does not exist", fault: SaveRuntimeFault.self)
        expectFault({ try saveDeleteBackup(name: "../escape") },
                    "delete-backup: a traversal name is a usage fault", containing: "single path component", fault: SaveUsageFault.self)
        // A sentinel outside the backups root survives a traversal attempt.
        let sentinel = saveHomeDir() + "/escape-sentinel.txt"
        try saveTestWrite(sentinel, "keep me")
        expectFault({ try saveDeleteBackup(name: "../escape-sentinel.txt") },
                    "delete-backup: traversal never reaches outside files", containing: "single path component", fault: SaveUsageFault.self)
        check("delete-backup: the outside sentinel is intact",
              saveTestRead(sentinel) == "keep me" ? [] : ["sentinel was touched"])

        // wipe-slot: snapshot first (whole root), then the slot dir goes;
        // other slots and the snapshot contents stay intact.
        let snapName = try saveWipeSlot(slot: "save01", saveRoot: root)
        let snapDest = saveSnapshotsRoot() + "/" + snapName
        check("wipe-slot: returns the snapshot name and the snapshot holds the wiped slot",
              snapName.hasPrefix("pre-wipe-save01") && saveTestRead(snapDest + "/save01/player.xml") == GOOD_PLAYER_XML ? [] : ["got \(snapName)"])
        check("wipe-slot: the slot dir is removed, other slots intact",
              !saveTestFm.fileExists(atPath: root + "/save01") && saveTestRead(root + "/save00/player.xml") == GOOD_PLAYER_XML && saveTestFm.fileExists(atPath: root + "/save_shared/config.xml") ? [] : ["tree damaged"])
        expectFault({ _ = try saveWipeSlot(slot: "bogus", saveRoot: root) },
                    "wipe-slot: an invalid slot name is a usage fault", containing: "saveNN", fault: SaveUsageFault.self)
        expectFault({ _ = try saveWipeSlot(slot: "save02", saveRoot: root) },
                    "wipe-slot: a missing slot is a runtime fault", containing: "does not exist", fault: SaveRuntimeFault.self)
        check("wipe-slot: refused wipes leave the tree intact",
              saveTestRead(root + "/save00/player.xml") == GOOD_PLAYER_XML ? [] : ["tree damaged"])
    } catch {
        check("delete-backup/wipe-slot: the lifecycle runs", ["unexpected error: \(error)"])
    }
}

// MARK: - CLI dispatch (the runSaveCLI surface, offline)

func testSaveCLI(_ work: String) {
    // list/validate/help/usage-error exit codes, no writes.
    check("cli: no arguments prints usage with exit 2", runSaveCLI([]) == 2 ? [] : ["wrong exit"])
    check("cli: an unknown command is a usage error", runSaveCLI(["frobnicate"]) == 2 ? [] : ["wrong exit"])
    check("cli: help exits 0", runSaveCLI(["help"]) == 0 ? [] : ["wrong exit"])
    // validate on a missing root: INVALID, exit 1.
    check("cli: validate on a missing root exits 1 (INVALID)",
          runSaveCLI(["validate"]) == 1 ? [] : ["wrong exit"])
    // backup without --slot is a usage error.
    check("cli: backup without --slot is a usage error", runSaveCLI(["backup"]) == 2 ? [] : ["wrong exit"])
    // restore without --from is a usage error.
    check("cli: restore without --from is a usage error", runSaveCLI(["restore", "--slot", "save00"]) == 2 ? [] : ["wrong exit"])
    // restore-all without --from is a usage error.
    check("cli: restore-all without --from is a usage error", runSaveCLI(["restore-all"]) == 2 ? [] : ["wrong exit"])
}

// MARK: - entry point (called from save.swift's SAVETEST branch)

func runSaveTestHarness(_ args: [String]) {
    // A fake HOME so the owner's real save root, snapshots and backups are
    // never touched: every root below lives under NSTemporaryDirectory().
    let fakeHome = NSTemporaryDirectory() + "nf-save-test-\(ProcessInfo.processInfo.processIdentifier)"
    try? saveTestFm.createDirectory(atPath: fakeHome, withIntermediateDirectories: true)
    setenv("HOME", fakeHome, 1)
    unsetenv("NOITAFORGE_SAVE")
    unsetenv("NOITAFORGE_GAME_DIR")
    unsetenv("NOITA_DIR")
    let work = fakeHome + "/work"
    try? saveTestFm.createDirectory(atPath: work, withIntermediateDirectories: true)

    testSaveValidation(work)
    testSaveListing(work)
    testSaveSnapshots(work)
    testSaveRestore(work)
    testSaveRestoreAll(work)
    testSaveBackup(work)
    testSaveDeleteWipe(work)
    testSaveCLI(work)

    print("save_test: \(saveTestPass) passed, \(saveTestFail) failed")
    exit(saveTestFail == 0 ? 0 : 1)
}