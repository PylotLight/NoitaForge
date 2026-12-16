import Foundation
import CryptoKit
import Darwin

// save_core.swift — the shared core of the save system, compiled into both
// the CLI (tools/save.swift -> build/native/noitaforge-save) and the setup
// app (tools/setup_gui/SetupApp.swift -> build/gui/Setup), the
// cloudfetch_core.swift precedent. Library file: declarations only, no
// top-level code, no CLI concerns (no printing of verbs; formatting helpers
// return strings, the caller prints).
//
// What lives here:
// - the save root and the house path precedence ($NOITAFORGE_SAVE, else the
//   default under ~/Library/Application Support/noitaforge; the exact
//   noitaforge_env.sh slice cloudfetch's import reimplements)
// - path safety per the import/wak precedent: standardised, symlink-resolved,
//   component-checked, never the game dir or the repo tree
// - the tolerant tree walk (lstat-based; symlinks are recorded, never
//   followed or descended) and the size/stats helpers behind list
// - the structural validator: expected slots, required files per slot
//   (world/, player.xml, world_state.xml, persistent/), truncation and
//   corruption (0-byte and XML well-formedness checks on the game's own save
//   XML), symlink findings
// - the snapshot machinery: the same ~/Library/Application Support/noitaforge/
//   snapshots directory the retired save-snapshot.sh used (and this manager
//   replaced it), the snapshot-first rule
//   (snapshot the whole save before anything is written; a failed snapshot
//   refuses the operation), and the backups root with a sha256 manifest
//   (the cloudfetch-manifest precedent: verify every byte before restoring)
//
// Integration, not duplication: steam-sync owns the live Steam Cloud sync
// (QUEUE item 2, the live validation still pending), cloudfetch's import owns
// the legacy AutoCloud fetch into the save, and the retired save-snapshot.sh
// was the whole-save snapshot tool this manager replaced. This core is the
// local integrity/backup layer around the save root they all share; see
// docs/SAVE-SYSTEM.md.

// MARK: - errors (house exit-code style: 2 usage, 1 runtime)

struct SaveUsageFault: Error { // exit 2
    let message: String
    init(_ m: String) { message = m }
}
struct SaveRuntimeFault: Error { // exit 1
    let message: String
    init(_ m: String) { message = m }
}

let saveFm = FileManager.default

func saveNonEmpty(_ s: String?) -> String? {
    guard let s = s, !s.isEmpty else { return nil }
    return s
}

// MARK: - paths (the house precedence, cloudfetch's import precedent)

// HOME first (the wak.swift precedent, so a test can point it somewhere
// else), then the directory-services home.
func saveHomeDir() -> String {
    saveNonEmpty(ProcessInfo.processInfo.environment["HOME"]) ?? NSHomeDirectory()
}

let saveCwd = saveFm.currentDirectoryPath
func saveRebaseIfRelative(_ p: String) -> String { p.hasPrefix("/") ? p : saveCwd + "/" + p }

// The wak.swift precedent: standardised, symlink-resolved, rebased.
func saveResolvedPath(_ p: String) -> String {
    let abs = saveRebaseIfRelative(p)
    let std = (abs as NSString).standardizingPath
    return (std as NSString).resolvingSymlinksInPath
}

func saveIsUnder(_ path: String, _ root: String) -> Bool {
    path == root || path.hasPrefix(root + "/")
}

// The save root resolves like the house tools: $NOITAFORGE_SAVE, else the
// default under ~/Library/Application Support/noitaforge/AppData/LocalLow.
func saveRootDir() -> String {
    let v = saveNonEmpty(ProcessInfo.processInfo.environment["NOITAFORGE_SAVE"])
        ?? saveHomeDir() + "/Library/Application Support/noitaforge/AppData/LocalLow/Nolla_Games_Noita"
    return saveRebaseIfRelative(v)
}

func saveSnapshotsRoot() -> String {
    saveHomeDir() + "/Library/Application Support/noitaforge/snapshots"
}

func saveBackupsRoot() -> String {
    saveHomeDir() + "/Library/Application Support/noitaforge/backups"
}

// The game dir resolves like noitaforge_env.sh / mod.swift / cloudfetch:
// $NOITAFORGE_GAME_DIR (or the deprecated $NOITA_DIR), else the recorded
// file, else the default install.
func saveGameDirValue() -> String {
    if let g = saveNonEmpty(ProcessInfo.processInfo.environment["NOITAFORGE_GAME_DIR"])
        ?? saveNonEmpty(ProcessInfo.processInfo.environment["NOITA_DIR"]) {
        return saveRebaseIfRelative(g)
    }
    let recorded = saveHomeDir() + "/Library/Application Support/noitaforge/noita"
    if let s = try? String(contentsOfFile: recorded, encoding: .utf8) {
        var t = ""
        for sc in s.unicodeScalars where sc != "\r" && sc != "\n" { t.unicodeScalars.append(sc) }
        if !t.isEmpty { return saveRebaseIfRelative(t) }
    }
    return saveHomeDir() + "/Library/Application Support/noitaforge/game"
}

func saveRepoRoot(upFrom path: String) -> String? {
    var cur = saveResolvedPath(path)
    while true {
        if saveFm.fileExists(atPath: cur + "/.git") { return cur }
        let parent = (cur as NSString).deletingLastPathComponent
        if parent == cur { return nil }
        cur = parent
    }
}

// A slot name is saveNN or save_shared, and nothing else. Names reach the
// filesystem from argv, so they are component-checked like the import verb
// checks fetched names.
func saveIsSlotName(_ name: String) -> Bool {
    if name == "save_shared" { return true }
    guard name.count == 6, name.hasPrefix("save") else { return false }
    return name.dropFirst(4).allSatisfy({ $0.isNumber })
}

func saveRequireSlotName(_ name: String, _ verb: String) throws {
    guard saveIsSlotName(name) else {
        throw SaveUsageFault("\(verb): slot must be saveNN or save_shared (got \"\(name)\")")
    }
}

// Snapshot/backup names are single path components (the import's component
// rule): no separators, no dots-as-components.
func saveIsPathComponentName(_ name: String) -> Bool {
    !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\\")
}

func saveRequirePathComponentName(_ name: String, _ verb: String) throws {
    guard saveIsPathComponentName(name) else {
        throw SaveUsageFault("\(verb): \"\(name)\" is not a single path component (no / or ..)")
    }
}

// The write refusals the import verb established: never the game dir, never
// the repo tree. dest is resolved by the caller.
func saveRefuseDangerousDest(_ dest: String, alsoRefuseUnder: String? = nil) throws {
    let gameDir = saveResolvedPath(saveGameDirValue())
    if saveIsUnder(dest, gameDir) {
        throw SaveRuntimeFault("refusing to write into the game directory \(gameDir)")
    }
    for anchor in [dest, saveCwd] {
        if let repo = saveRepoRoot(upFrom: anchor), saveIsUnder(dest, repo) {
            throw SaveRuntimeFault("refusing to write into the repo tree \(repo)")
        }
    }
    if let under = alsoRefuseUnder, saveIsUnder(dest, under) {
        throw SaveRuntimeFault("refusing to write inside \(under)")
    }
}

// MARK: - tree walking (tolerant, lstat-based, symlinks recorded not followed)

struct SaveTreeEntry {
    let rel: String      // path relative to the walk root, "/"-separated
    let bytes: Int
    let isDir: Bool
    let isSymlink: Bool
}

// The walk records every entry under root. Symlinks are recorded and never
// descended (the import precedent: a symlink can point anywhere, and the
// game never writes them). Entries that vanish mid-walk are skipped.
func saveWalkTree(root: String) throws -> [SaveTreeEntry] {
    var isDir: ObjCBool = false
    guard saveFm.fileExists(atPath: root, isDirectory: &isDir), isDir.boolValue else {
        throw SaveRuntimeFault("no such directory: \(root)")
    }
    var out: [SaveTreeEntry] = []
    var stack: [(abs: String, rel: String)] = []
    let names = (try? saveFm.contentsOfDirectory(atPath: root)) ?? []
    for n in names { stack.append((root + "/" + n, n)) }
    while let (abs, rel) = stack.popLast() {
        var sb = stat()
        guard lstat(abs, &sb) == 0 else { continue } // vanished mid-walk
        let kind = sb.st_mode & S_IFMT
        if kind == S_IFLNK {
            out.append(SaveTreeEntry(rel: rel, bytes: 0, isDir: false, isSymlink: true))
            continue
        }
        if kind == S_IFDIR {
            out.append(SaveTreeEntry(rel: rel, bytes: 0, isDir: true, isSymlink: false))
            let children = (try? saveFm.contentsOfDirectory(atPath: abs)) ?? []
            for c in children { stack.append((abs + "/" + c, rel + "/" + c)) }
        } else {
            out.append(SaveTreeEntry(rel: rel, bytes: Int(sb.st_size), isDir: false, isSymlink: false))
        }
    }
    return out.sorted { $0.rel < $1.rel }
}

struct SaveDirStats {
    let bytes: Int
    let files: Int
}

func saveTreeStats(root: String) -> SaveDirStats {
    let entries = (try? saveWalkTree(root: root)) ?? []
    var bytes = 0, files = 0
    for e in entries where !e.isDir && !e.isSymlink { bytes += e.bytes; files += 1 }
    return SaveDirStats(bytes: bytes, files: files)
}

func saveModified(_ path: String) -> Date? {
    (try? saveFm.attributesOfItem(atPath: path))?[.modificationDate] as? Date
}

// MARK: - listings (slots, snapshots, backups)

struct SaveSlotInfo {
    let name: String
    let path: String
    let bytes: Int
    let files: Int
    let modified: Date?
    let isSlotName: Bool
}

// Every top-level directory of the save root, sorted, each classified as a
// slot name or not. A missing root yields an empty list (list must work
// before the first save exists).
func saveListSlots(saveRoot: String) -> [SaveSlotInfo] {
    let root = saveResolvedPath(saveRoot)
    var isDir: ObjCBool = false
    guard saveFm.fileExists(atPath: root, isDirectory: &isDir), isDir.boolValue else { return [] }
    let names = (try? saveFm.contentsOfDirectory(atPath: root)) ?? []
    var out: [SaveSlotInfo] = []
    for n in names.sorted() {
        let p = root + "/" + n
        var d2: ObjCBool = false
        guard saveFm.fileExists(atPath: p, isDirectory: &d2), d2.boolValue else { continue }
        let st = saveTreeStats(root: p)
        out.append(SaveSlotInfo(name: n, path: p, bytes: st.bytes, files: st.files,
                                modified: saveModified(p), isSlotName: saveIsSlotName(n)))
    }
    return out
}

struct SaveEntryInfo {
    let name: String
    let path: String
    let bytes: Int
    let files: Int
    let modified: Date?
}

// Snapshots and backups live in fixed roots (the snapshots root is the same
// one the retired save-snapshot.sh and cloudfetch's import use). A missing
// root yields an empty list; only directories count as entries.
func saveListEntries(root: String) -> [SaveEntryInfo] {
    var isDir: ObjCBool = false
    guard saveFm.fileExists(atPath: root, isDirectory: &isDir), isDir.boolValue else { return [] }
    let names = (try? saveFm.contentsOfDirectory(atPath: root)) ?? []
    var out: [SaveEntryInfo] = []
    for n in names.sorted() {
        let p = root + "/" + n
        var d2: ObjCBool = false
        guard saveFm.fileExists(atPath: p, isDirectory: &d2), d2.boolValue else { continue }
        let st = saveTreeStats(root: p)
        out.append(SaveEntryInfo(name: n, path: p, bytes: st.bytes, files: st.files, modified: saveModified(p)))
    }
    return out
}

func saveListSnapshots() -> [SaveEntryInfo] { saveListEntries(root: saveSnapshotsRoot()) }
func saveListBackups() -> [SaveEntryInfo] { saveListEntries(root: saveBackupsRoot()) }

// MARK: - formatting (pure strings: the CLI prints them, the harness
// asserts on them, the GUI model can reuse the pieces)

func saveFormatBytes(_ n: Int) -> String {
    let d = Double(n)
    if d < 1024 { return "\(n) B" }
    if d < 1024 * 1024 { return String(format: "%.0fK", d / 1024) }
    if d < 1024 * 1024 * 1024 { return String(format: "%.1fM", d / (1024 * 1024)) }
    return String(format: "%.1fG", d / (1024 * 1024 * 1024))
}

private let saveDateFormatter: DateFormatter = {
    let df = DateFormatter()
    df.locale = Locale(identifier: "en_US_POSIX")
    df.dateFormat = "yyyy-MM-dd HH:mm"
    return df
}()

func saveFormatDate(_ d: Date?) -> String {
    guard let d = d else { return "unknown" }
    return saveDateFormatter.string(from: d)
}

private let saveTimestampFormatter: DateFormatter = {
    let df = DateFormatter()
    df.locale = Locale(identifier: "en_US_POSIX")
    df.dateFormat = "yyyyLLdd-HHmmss"
    return df
}()

func saveFormatTimestamp(_ date: Date = Date()) -> String {
    saveTimestampFormatter.string(from: date)
}

func saveFormatEntryLine(_ e: SaveEntryInfo, extra: String = "") -> String {
    let files = e.files == 1 ? "1 file" : "\(e.files) files"
    let line = "  \(e.name)\t\(saveFormatBytes(e.bytes))\t\(files)\tmodified \(saveFormatDate(e.modified))"
    return extra.isEmpty ? line : line + "\t" + extra
}

// MARK: - validation (structural integrity, read-only)
//
// Rules (docs/SAVE-SYSTEM.md is the spec):
// - the save root must be a directory
// - expected slots: save00 and save_shared (missing = error)
// - every saveNN slot needs: world/ (a non-empty directory; empty = warning),
//   player.xml, world_state.xml (regular files, non-empty, well-formed XML),
//   persistent/ (a directory; missing = WARNING — Steam Cloud does not sync
//   empty folders, so cloud-restored slots often lack it and the game
//   creates it on first use; present-but-not-a-directory stays an error)
// - save_shared only needs to exist and be non-empty (warning if empty)
// - symlinks anywhere in the tree are warnings (the game never writes them)
// - unexpected files/dirs at the save root are warnings
//
// The XML check parses the game's own save files, which are proper XML: this
// is the one place a real parser is right (the listing pages are the
// non-XHTML case that stays a tolerant scanner). Truncation shows up as an
// XML parse failure or a 0-byte file.

enum SaveSeverity {
    case error
    case warning
}

struct SaveFinding {
    let severity: SaveSeverity
    let slot: String? // nil = save-root level
    let message: String
}

struct SaveReport {
    let saveRoot: String
    let findings: [SaveFinding]
    var errorCount: Int { findings.filter { $0.severity == .error }.count }
    var warningCount: Int { findings.filter { $0.severity == .warning }.count }
    var valid: Bool { errorCount == 0 }
}

final class SaveXmlProbe: NSObject, XMLParserDelegate {
    var failure: String? = nil
    func parser(_ parser: XMLParser, parseError error: Error) {
        if failure == nil {
            let ns = error as NSError
            failure = "corrupt (XML parse failed: \(ns.localizedDescription))"
        }
    }
}

// nil = well-formed; else the problem text for the finding. parse() is the
// authority: a truncated document makes it return false WITHOUT the
// parseError delegate firing (probed), so both signals are checked.
func saveCheckXmlFile(_ path: String) -> String? {
    guard let data = saveFm.contents(atPath: path) else { return "unreadable" }
    if data.isEmpty { return "empty (0 bytes): truncated or never written" }
    let probe = SaveXmlProbe()
    let parser = XMLParser(data: data)
    parser.delegate = probe
    guard parser.parse() else {
        return probe.failure.map { "corrupt (\($0))" } ?? "corrupt (truncated or malformed XML)"
    }
    return nil
}

func saveValidate(saveRoot: String, slot: String?) throws -> SaveReport {
    let root = saveResolvedPath(saveRoot)
    if let slot = slot { try saveRequireSlotName(slot, "validate") }
    var isDir: ObjCBool = false
    guard saveFm.fileExists(atPath: root, isDirectory: &isDir), isDir.boolValue else {
        return SaveReport(saveRoot: root,
                          findings: [SaveFinding(severity: .error, slot: nil,
                                                 message: "the save root is not a directory: \(root)")])
    }
    var findings: [SaveFinding] = []
    let topNames = (try? saveFm.contentsOfDirectory(atPath: root)) ?? []
    var topDirs: [String] = []
    for n in topNames {
        var d2: ObjCBool = false
        if saveFm.fileExists(atPath: root + "/" + n, isDirectory: &d2), d2.boolValue { topDirs.append(n) }
    }

    if let slot = slot {
        // Single-slot mode: the slot must exist; root-level expectations do
        // not apply (validating one slot of a half-built root is normal).
        guard topDirs.contains(slot) else {
            return SaveReport(saveRoot: root,
                              findings: [SaveFinding(severity: .error, slot: slot,
                                                     message: "slot \"\(slot)\" does not exist under the save root")])
        }
        findings.append(contentsOf: saveValidateSlot(saveRoot: root, slot: slot))
        return SaveReport(saveRoot: root, findings: findings)
    }

    for expected in ["save00", "save_shared"] where !topDirs.contains(expected) {
        findings.append(SaveFinding(severity: .error, slot: nil, message: "expected slot \"\(expected)\" is missing"))
    }
    for n in topNames.sorted() {
        var d2: ObjCBool = false
        if saveFm.fileExists(atPath: root + "/" + n, isDirectory: &d2), d2.boolValue {
            if !saveIsSlotName(n) {
                findings.append(SaveFinding(severity: .warning, slot: nil, message: "unexpected directory at the save root: \(n)/"))
            }
        } else {
            findings.append(SaveFinding(severity: .warning, slot: nil, message: "unexpected file at the save root: \(n)"))
        }
    }
    for s in topDirs.filter(saveIsSlotName).sorted() {
        findings.append(contentsOf: saveValidateSlot(saveRoot: root, slot: s))
    }
    return SaveReport(saveRoot: root, findings: findings)
}

func saveValidateSlot(saveRoot: String, slot: String) -> [SaveFinding] {
    var out: [SaveFinding] = []
    let slotDir = saveRoot + "/" + slot
    func err(_ m: String) { out.append(SaveFinding(severity: .error, slot: slot, message: m)) }
    func warn(_ m: String) { out.append(SaveFinding(severity: .warning, slot: slot, message: m)) }

    if slot == "save_shared" {
        // Shared data: existence and non-emptiness only (no world/player rules).
        let entries = (try? saveWalkTree(root: slotDir)) ?? []
        if entries.isEmpty { warn("save_shared is empty") }
        for e in entries where e.isSymlink {
            warn("symlink in the save tree: \(slot)/\(e.rel) (the game never writes symlinks)")
        }
        return out
    }

    // world/ directory (empty = warning: a save from a session that never
    // entered a world is legal; missing is not)
    var worldIsDir: ObjCBool = false
    if !saveFm.fileExists(atPath: slotDir + "/world", isDirectory: &worldIsDir) || !worldIsDir.boolValue {
        err("missing world/ directory")
    } else {
        let worldEntries = (try? saveWalkTree(root: slotDir + "/world")) ?? []
        if worldEntries.isEmpty { warn("world/ is empty (no world data yet)") }
    }
    // The two required XML files: regular, non-empty, well-formed.
    for name in ["player.xml", "world_state.xml"] {
        let p = slotDir + "/" + name
        var fileIsDir: ObjCBool = false
        if !saveFm.fileExists(atPath: p, isDirectory: &fileIsDir) {
            err("missing \(name)")
        } else if fileIsDir.boolValue {
            err("\(name) is a directory, expected a file")
        } else if let problem = saveCheckXmlFile(p) {
            err("\(name) is \(problem)")
        }
    }
    // persistent/ directory: missing is only a warning — Steam Cloud does
    // not sync empty folders, so unplayed/cloud-restored slots legitimately
    // arrive without it and the game creates it on first use. Present but
    // not a directory is real corruption and stays an error.
    var persistentIsDir: ObjCBool = false
    if !saveFm.fileExists(atPath: slotDir + "/persistent", isDirectory: &persistentIsDir) {
        warn("missing persistent/ directory (Steam Cloud does not sync empty folders; created on first use)")
    } else if !persistentIsDir.boolValue {
        err("persistent/ is not a directory")
    }
    // Symlinks anywhere in the slot.
    for e in (try? saveWalkTree(root: slotDir)) ?? [] where e.isSymlink {
        warn("symlink in the save tree: \(slot)/\(e.rel) (the game never writes symlinks)")
    }
    return out
}

func saveFormatReport(_ r: SaveReport) -> String {
    var lines = ["save root: \(r.saveRoot)"]
    // One line per slot with findings, then the findings themselves.
    let slotsWithFindings = Array(Set(r.findings.compactMap { $0.slot })).sorted()
    for s in slotsWithFindings {
        let e = r.findings.filter { $0.severity == .error && $0.slot == s }.count
        let w = r.findings.filter { $0.severity == .warning && $0.slot == s }.count
        if e == 0 && w == 0 {
            lines.append("\(s): OK")
        } else {
            lines.append("\(s): \(e) error(s), \(w) warning(s)")
        }
    }
    if !r.findings.isEmpty {
        lines.append("findings:")
        for f in r.findings {
            let where_ = f.slot.map { "\($0): " } ?? ""
            let sev = f.severity == .error ? "error" : "warning"
            lines.append("  \(sev)\t\(where_)\(f.message)")
        }
    }
    lines.append("result: \(r.valid ? "VALID" : "INVALID") (\(r.errorCount) error(s), \(r.warningCount) warning(s))")
    return lines.joined(separator: "\n")
}

func saveFormatList(saveRoot: String) -> String {
    let root = saveResolvedPath(saveRoot)
    var lines = ["save root: \(root)"]
    var isDir: ObjCBool = false
    let rootExists = saveFm.fileExists(atPath: root, isDirectory: &isDir) && isDir.boolValue
    if !rootExists {
        lines.append("  (no save root yet)")
    } else {
        let slots = saveListSlots(saveRoot: root)
        lines.append("slots:")
        if slots.isEmpty {
            lines.append("  (none)")
        }
        for s in slots {
            let files = s.files == 1 ? "1 file" : "\(s.files) files"
            let mark = s.isSlotName ? "" : "  (not a slot name)"
            lines.append("  \(s.name)\t\(saveFormatBytes(s.bytes))\t\(files)\tmodified \(saveFormatDate(s.modified))\(mark)")
        }
    }
    let snapRoot = saveSnapshotsRoot()
    let snaps = saveListSnapshots()
    lines.append("snapshots (\(snapRoot)):")
    if snaps.isEmpty {
        lines.append("  (none)")
    }
    for e in snaps { lines.append(saveFormatEntryLine(e)) }
    let backRoot = saveBackupsRoot()
    let backs = saveListBackups()
    lines.append("backups (\(backRoot)):")
    if backs.isEmpty {
        lines.append("  (none)")
    }
    for e in backs {
        let manifest = saveFm.fileExists(atPath: e.path + "/" + SAVE_BACKUP_MANIFEST) ? "manifest: ok" : "manifest: MISSING"
        lines.append(saveFormatEntryLine(e, extra: manifest))
    }
    return lines.joined(separator: "\n")
}

// MARK: - snapshots (the shared snapshots directory and rules)

let SAVE_BACKUP_MANIFEST = "noitaforge-backup-manifest.txt"

// name nil -> an automatic "<actionPrefix>-<timestamp>" (collisions bump -2,
// -3, ...); a given name must be a single path component and must not exist
// (the retired save-snapshot.sh's rule). Copies the whole save root; a failed copy
// refuses the caller (snapshot first, or nothing).
func saveCreateSnapshot(name: String?, saveRoot: String, actionPrefix: String) throws -> String {
    let root = saveResolvedPath(saveRoot)
    var isDir: ObjCBool = false
    guard saveFm.fileExists(atPath: root, isDirectory: &isDir), isDir.boolValue else {
        throw SaveRuntimeFault("the save root does not exist: \(root); nothing to snapshot")
    }
    let snapRoot = saveSnapshotsRoot()
    let given = name != nil
    var base = name ?? (actionPrefix + "-" + saveFormatTimestamp())
    if given { try saveRequirePathComponentName(base, "snapshot") }
    var dest = snapRoot + "/" + base
    var n = 2
    while saveFm.fileExists(atPath: dest) {
        if given {
            throw SaveRuntimeFault("snapshot \"\(base)\" already exists (delete it first or choose another name)")
        }
        base = (name ?? (actionPrefix + "-" + saveFormatTimestamp())) + "-\(n)"
        dest = snapRoot + "/" + base
        n += 1
    }
    do {
        try saveFm.createDirectory(atPath: snapRoot, withIntermediateDirectories: true)
        try saveFm.copyItem(atPath: root, toPath: dest)
    } catch {
        throw SaveRuntimeFault("the snapshot failed (\(error)); refusing to continue (save-snapshot's rule: snapshot first, or nothing)")
    }
    return dest
}

func saveDeleteSnapshot(name: String) throws {
    try saveRequirePathComponentName(name, "delete-snapshot")
    let snapRoot = saveResolvedPath(saveSnapshotsRoot())
    let dest = snapRoot + "/" + name
    var isDir: ObjCBool = false
    guard saveFm.fileExists(atPath: dest, isDirectory: &isDir), isDir.boolValue else {
        throw SaveRuntimeFault("snapshot \"\(name)\" does not exist")
    }
    // Never delete through a symlink out of the snapshots root (import precedent).
    guard saveIsUnder(saveResolvedPath(dest), snapRoot) else {
        throw SaveRuntimeFault("refusing to delete a snapshot that resolves outside the snapshots root: \(name)")
    }
    try saveFm.removeItem(atPath: dest)
}

func saveDeleteBackup(name: String) throws {
    try saveRequirePathComponentName(name, "delete-backup")
    let backupsRoot = saveResolvedPath(saveBackupsRoot())
    let dest = backupsRoot + "/" + name
    var isDir: ObjCBool = false
    guard saveFm.fileExists(atPath: dest, isDirectory: &isDir), isDir.boolValue else {
        throw SaveRuntimeFault("backup \"\(name)\" does not exist")
    }
    // Never delete through a symlink out of the backups root (the import
    // precedent saveDeleteSnapshot follows).
    guard saveIsUnder(saveResolvedPath(dest), backupsRoot) else {
        throw SaveRuntimeFault("refusing to delete a backup that resolves outside the backups root: \(name)")
    }
    try saveFm.removeItem(atPath: dest)
}

// Wipe one slot directory: whole-root snapshot first (the house rule —
// snapshot first, or nothing; a failed snapshot refuses the wipe), then
// remove the slot. Returns the snapshot NAME (last path component of the
// snapshot destination) so callers can point at the undo.
func saveWipeSlot(slot: String, saveRoot: String) throws -> String {
    try saveRequireSlotName(slot, "wipe-slot")
    let root = saveResolvedPath(saveRoot)
    var isDir: ObjCBool = false
    guard saveFm.fileExists(atPath: root, isDirectory: &isDir), isDir.boolValue else {
        throw SaveRuntimeFault("the save root does not exist: \(root)")
    }
    let slotDir = root + "/" + slot
    guard saveFm.fileExists(atPath: slotDir, isDirectory: &isDir), isDir.boolValue else {
        throw SaveRuntimeFault("slot \"\(slot)\" does not exist under \(root)")
    }
    // Refuse a symlinked slot directory (removal would act on the link's
    // target tree, not on a slot we own).
    guard (try? saveFm.destinationOfSymbolicLink(atPath: slotDir)) == nil else {
        throw SaveRuntimeFault("refusing to wipe a symlinked slot directory: \(slot)")
    }
    guard saveIsUnder(saveResolvedPath(slotDir), root) else {
        throw SaveRuntimeFault("refusing to wipe a slot that resolves outside the save root: \(slot)")
    }
    let dest = try saveCreateSnapshot(name: nil, saveRoot: root, actionPrefix: "pre-wipe-" + slot)
    try saveFm.removeItem(atPath: slotDir)
    return (dest as NSString).lastPathComponent
}

// MARK: - backups (export a slot to a chosen dir, sha256 manifest)

// The manifest is the cloudfetch-manifest precedent: one line per file,
// "relpath\tbytes\tsha256", sorted; restore-backup verifies every byte
// before anything is replaced.
func saveCreateBackup(slot: String, to: String?, saveRoot: String) throws -> String {
    try saveRequireSlotName(slot, "backup")
    let root = saveResolvedPath(saveRoot)
    let slotDir = root + "/" + slot
    var isDir: ObjCBool = false
    guard saveFm.fileExists(atPath: slotDir, isDirectory: &isDir), isDir.boolValue else {
        throw SaveRuntimeFault("slot \"\(slot)\" does not exist under \(root)")
    }
    let parent = saveResolvedPath(to ?? saveBackupsRoot())
    try saveRefuseDangerousDest(parent, alsoRefuseUnder: root)
    // The slot must not contain symlinks (import precedent: never copy
    // through one).
    let entries = try saveWalkTree(root: slotDir)
    if let link = entries.first(where: { $0.isSymlink }) {
        throw SaveRuntimeFault("refusing to back up \"\(slot)\": it contains a symlink (\(slot)/\(link.rel)); the game never writes symlinks - clean the save first")
    }
    var base = slot + "-" + saveFormatTimestamp()
    var dest = parent + "/" + base
    var n = 2
    while saveFm.fileExists(atPath: dest) {
        base = slot + "-" + saveFormatTimestamp() + "-\(n)"
        dest = parent + "/" + base
        n += 1
    }
    do {
        try saveFm.createDirectory(atPath: parent, withIntermediateDirectories: true)
        try saveFm.copyItem(atPath: slotDir, toPath: dest)
    } catch {
        throw SaveRuntimeFault("the backup copy failed (\(error))")
    }
    var lines: [String] = []
    for e in entries where !e.isDir {
        guard let data = saveFm.contents(atPath: dest + "/" + e.rel) else {
            throw SaveRuntimeFault("the backup copy lost \(e.rel); refusing to leave a partial backup")
        }
        lines.append("\(e.rel)\t\(data.count)\t\(SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())")
    }
    try (lines.joined(separator: "\n") + "\n").write(toFile: dest + "/" + SAVE_BACKUP_MANIFEST,
                                                      atomically: true, encoding: .utf8)
    return dest
}

// Verify every file a backup manifest lists: present, right size, right
// sha256, and a path that cannot escape the backup dir. Any failure refuses
// the restore (the import verb's verify-before-copying rule).
func saveVerifyBackupManifest(dir: String) throws {
    let root = saveResolvedPath(dir)
    guard let text = try? String(contentsOfFile: root + "/" + SAVE_BACKUP_MANIFEST, encoding: .utf8) else {
        throw SaveRuntimeFault("the backup manifest is unreadable: \(root)/\(SAVE_BACKUP_MANIFEST)")
    }
    var failures: [String] = []
    var count = 0
    for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
        let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
        guard parts.count == 3 else {
            failures.append("malformed manifest line: \(line.prefix(80))")
            continue
        }
        let rel = String(parts[0])
        let sizeText = String(parts[1])
        let wantSha = String(parts[2])
        guard !rel.isEmpty, !rel.contains(".."), !rel.contains("/") || saveIsUnder(saveResolvedPath(root + "/" + rel), root) else {
            failures.append("\(rel.prefix(80)): manifest path escapes the backup dir")
            continue
        }
        let p = root + "/" + rel
        guard let data = saveFm.contents(atPath: p) else {
            failures.append("\(rel): missing")
            continue
        }
        guard let size = Int(sizeText) else {
            failures.append("\(rel): malformed size")
            continue
        }
        if data.count != size {
            failures.append("\(rel): size \(data.count) != \(size)")
            continue
        }
        let got = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        if got != wantSha {
            failures.append("\(rel): sha256 mismatch")
            continue
        }
        count += 1
    }
    guard count > 0 else {
        throw SaveRuntimeFault("the backup manifest lists no files; refusing to restore it")
    }
    guard failures.isEmpty else {
        throw SaveRuntimeFault("the backup failed verification (\(failures.count) problem(s), refusing to restore):\n  "
            + failures.prefix(10).joined(separator: "\n  "))
    }
}

// MARK: - slot replacement (restore + restore-backup share this core)
//
// The snapshot-first rule (save-snapshot's rule, cloudfetch import's
// precedent): the whole save is snapshotted before anything is written; a
// failed snapshot refuses the operation. The replacement is staged inside
// the save root and the old slot is retired rather than deleted first, so a
// failed move puts the old slot back; the pre-operation snapshot holds the
// previous state regardless.

struct SaveRestoreOutcome {
    let preSnapshot: String? // nil = there was no save to protect
    let slotPath: String
}

// The write refusals every save-root write shares (import precedent): the
// game dir and the repo tree are never destinations.
func saveRefuseDangerousSaveRoot(_ root: String) throws {
    let gameDir = saveResolvedPath(saveGameDirValue())
    if saveIsUnder(root, gameDir) {
        throw SaveRuntimeFault("refusing to write into the game directory \(gameDir) (save root: \(root))")
    }
    for anchor in [root, saveCwd] {
        if let repo = saveRepoRoot(upFrom: anchor), saveIsUnder(root, repo) {
            throw SaveRuntimeFault("refusing to write into the repo tree \(repo) (save root: \(root))")
        }
    }
}

func saveReplaceSlot(slot: String, sourceDir: String, saveRoot: String, action: String,
                     excludeNames: Set<String> = []) throws -> SaveRestoreOutcome {
    try saveRequireSlotName(slot, action)
    let root = saveResolvedPath(saveRoot)
    // Absolute refusals (import precedent): the game dir and the repo tree.
    try saveRefuseDangerousSaveRoot(root)
    let src = saveResolvedPath(sourceDir)
    var srcIsDir: ObjCBool = false
    guard saveFm.fileExists(atPath: src, isDirectory: &srcIsDir), srcIsDir.boolValue else {
        throw SaveRuntimeFault("no such directory: \(src)")
    }
    var srcIsLink = false
    var lsb = stat()
    if lstat(src, &lsb) == 0 { srcIsLink = (lsb.st_mode & S_IFMT) == S_IFLNK }
    if srcIsLink {
        throw SaveRuntimeFault("refusing: \(sourceDir) is itself a symlink")
    }
    let entries = try saveWalkTree(root: src)
    if let link = entries.first(where: { $0.isSymlink }) {
        throw SaveRuntimeFault("refusing: \(sourceDir) contains a symlink (\(link.rel)); the game never writes symlinks")
    }

    // Snapshot first (nothing to protect when there is no save root yet).
    var preSnapshot: String? = nil
    var rootIsDir: ObjCBool = false
    if saveFm.fileExists(atPath: root, isDirectory: &rootIsDir), rootIsDir.boolValue {
        preSnapshot = try saveCreateSnapshot(name: nil, saveRoot: root, actionPrefix: "pre-" + action + "-" + slot)
    } else {
        try saveFm.createDirectory(atPath: root, withIntermediateDirectories: true)
    }

    // Stage inside the save root (same volume, so the swap is a move), then
    // retire the old slot and move the stage into place.
    let stage = root + "/.save-stage-" + saveFormatTimestamp()
    var stageFinal = stage
    var n = 2
    while saveFm.fileExists(atPath: stageFinal) {
        stageFinal = root + "/.save-stage-" + saveFormatTimestamp() + "-\(n)"
        n += 1
    }
    let slotPath = root + "/" + slot
    let retired = root + "/." + slot + ".retired-" + saveFormatTimestamp()
    do {
        try saveFm.copyItem(atPath: src, toPath: stageFinal)
        for ex in excludeNames { try? saveFm.removeItem(atPath: stageFinal + "/" + ex) }
        var slotExists: ObjCBool = false
        let hadOld = saveFm.fileExists(atPath: slotPath, isDirectory: &slotExists)
        if hadOld { try saveFm.moveItem(atPath: slotPath, toPath: retired) }
        do {
            try saveFm.moveItem(atPath: stageFinal, toPath: slotPath)
        } catch {
            if hadOld { try? saveFm.moveItem(atPath: retired, toPath: slotPath) } // put the old slot back
            try? saveFm.removeItem(atPath: stageFinal)
            throw SaveRuntimeFault("the slot replacement failed (\(error)); the pre-\(action)-\(slot) snapshot holds the previous state")
        }
        if hadOld { try? saveFm.removeItem(atPath: retired) }
    } catch let e as SaveRuntimeFault {
        throw e
    } catch {
        try? saveFm.removeItem(atPath: stageFinal)
        if saveFm.fileExists(atPath: retired) { try? saveFm.moveItem(atPath: retired, toPath: slotPath) }
        throw SaveRuntimeFault("the slot replacement failed (\(error)); the pre-\(action)-\(slot) snapshot holds the previous state")
    }
    return SaveRestoreOutcome(preSnapshot: preSnapshot, slotPath: slotPath)
}

// Restore one slot from a named snapshot (the snapshot holds the whole save,
// so the slot lives at <snapshot>/<slot>).
func saveRestoreFromSnapshot(slot: String, snapshotName: String, saveRoot: String,
                             dryRun: Bool) throws -> SaveRestoreOutcome {
    try saveRequireSlotName(slot, "restore")
    try saveRequirePathComponentName(snapshotName, "restore")
    let snapRoot = saveResolvedPath(saveSnapshotsRoot())
    let snapDir = snapRoot + "/" + snapshotName
    var snapIsDir: ObjCBool = false
    guard saveFm.fileExists(atPath: snapDir, isDirectory: &snapIsDir), snapIsDir.boolValue else {
        throw SaveRuntimeFault("snapshot \"\(snapshotName)\" does not exist")
    }
    let srcSlot = snapDir + "/" + slot
    var srcIsDir2: ObjCBool = false
    guard saveFm.fileExists(atPath: srcSlot, isDirectory: &srcIsDir2), srcIsDir2.boolValue else {
        throw SaveRuntimeFault("snapshot \"\(snapshotName)\" holds no slot \"\(slot)\"")
    }
    guard saveIsUnder(saveResolvedPath(srcSlot), snapDir) else {
        throw SaveRuntimeFault("refusing: the snapshot's slot \"\(slot)\" resolves outside the snapshot")
    }
    if dryRun {
        return SaveRestoreOutcome(preSnapshot: nil, slotPath: saveResolvedPath(saveRoot) + "/" + slot)
    }
    return try saveReplaceSlot(slot: slot, sourceDir: srcSlot, saveRoot: saveRoot, action: "restore")
}

// Restore one slot from a backup dir (manifest-verified first).
func saveRestoreFromBackup(slot: String, backupDir: String, saveRoot: String,
                           dryRun: Bool) throws -> SaveRestoreOutcome {
    try saveRequireSlotName(slot, "restore-backup")
    let dir = saveResolvedPath(backupDir)
    var isDir: ObjCBool = false
    guard saveFm.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue else {
        throw SaveRuntimeFault("no such backup dir: \(dir)")
    }
    guard saveFm.fileExists(atPath: dir + "/" + SAVE_BACKUP_MANIFEST) else {
        throw SaveRuntimeFault("no \(SAVE_BACKUP_MANIFEST) in \(dir): not a noitaforge-save backup (or it was tampered with)")
    }
    try saveVerifyBackupManifest(dir: dir) // verify every byte before copying (import precedent)
    if dryRun {
        return SaveRestoreOutcome(preSnapshot: nil, slotPath: saveResolvedPath(saveRoot) + "/" + slot)
    }
    return try saveReplaceSlot(slot: slot, sourceDir: dir, saveRoot: saveRoot,
                               action: "restore-backup", excludeNames: [SAVE_BACKUP_MANIFEST])
}

// MARK: - whole-save restore (the retired save-snapshot.sh's restore contract)
//
// save-snapshot.sh's `restore <name>` replaced the ENTIRE save dir from a
// snapshot (rm -rf + cp -r), after backing the current state up. The native
// manager restores one slot at a time; this is the whole-save counterpart, so
// the dispatcher's `snapshot restore <name>` verb keeps its exact contract.
// Snapshot-first like every other write here: the current save root is
// copied to snapshots/pre-restore-all-<ts> before anything is replaced, and
// a failed snapshot refuses the operation.

struct SaveRestoreAllOutcome {
    let preSnapshot: String? // nil = there was no save root to protect
    let saveRoot: String
}

func saveRestoreAll(snapshotName: String, saveRoot: String, dryRun: Bool) throws -> SaveRestoreAllOutcome {
    try saveRequirePathComponentName(snapshotName, "restore-all")
    let root = saveResolvedPath(saveRoot)
    // Absolute refusals (import precedent): the game dir and the repo tree.
    try saveRefuseDangerousSaveRoot(root)
    let snapRoot = saveResolvedPath(saveSnapshotsRoot())
    let snapDir = snapRoot + "/" + snapshotName
    var snapIsDir: ObjCBool = false
    guard saveFm.fileExists(atPath: snapDir, isDirectory: &snapIsDir), snapIsDir.boolValue else {
        throw SaveRuntimeFault("snapshot \"\(snapshotName)\" does not exist")
    }
    // The snapshot must not contain symlinks (import precedent: never copy
    // through one; the game never writes them).
    let entries = try saveWalkTree(root: snapDir)
    if let link = entries.first(where: { $0.isSymlink }) {
        throw SaveRuntimeFault("refusing: the snapshot \"\(snapshotName)\" contains a symlink (\(link.rel)); the game never writes symlinks")
    }
    if dryRun {
        return SaveRestoreAllOutcome(preSnapshot: nil, saveRoot: root)
    }
    // Snapshot first (nothing to protect when there is no save root yet).
    var preSnapshot: String? = nil
    var rootIsDir: ObjCBool = false
    if saveFm.fileExists(atPath: root, isDirectory: &rootIsDir), rootIsDir.boolValue {
        preSnapshot = try saveCreateSnapshot(name: nil, saveRoot: root, actionPrefix: "pre-restore-all")
    }
    // Stage the snapshot beside the save root (same volume, so the swap is a
    // move), retire the old root rather than deleting it first, then move the
    // stage into place. A failed final move puts the old root back.
    let parent = (root as NSString).deletingLastPathComponent
    let leaf = (root as NSString).lastPathComponent
    let base = leaf + "-restore-all-stage-" + saveFormatTimestamp()
    var stage = parent + "/" + base
    var n = 2
    while saveFm.fileExists(atPath: stage) {
        stage = parent + "/" + base + "-\(n)"
        n += 1
    }
    let retired = parent + "/." + leaf + ".restore-all-retired-" + saveFormatTimestamp()
    do {
        try saveFm.copyItem(atPath: snapDir, toPath: stage)
        var hadOld: ObjCBool = false
        let existed = saveFm.fileExists(atPath: root, isDirectory: &hadOld)
        if existed && hadOld.boolValue { try saveFm.moveItem(atPath: root, toPath: retired) }
        do {
            try saveFm.moveItem(atPath: stage, toPath: root)
        } catch {
            if existed && hadOld.boolValue { try? saveFm.moveItem(atPath: retired, toPath: root) }
            try? saveFm.removeItem(atPath: stage)
            throw SaveRuntimeFault("the whole-save restore failed (\(error)); the pre-restore-all snapshot holds the previous state")
        }
        if existed && hadOld.boolValue { try? saveFm.removeItem(atPath: retired) }
    } catch let e as SaveRuntimeFault {
        throw e
    } catch {
        try? saveFm.removeItem(atPath: stage)
        if saveFm.fileExists(atPath: retired) { try? saveFm.moveItem(atPath: retired, toPath: root) }
        throw SaveRuntimeFault("the whole-save restore failed (\(error)); the pre-restore-all snapshot holds the previous state")
    }
    return SaveRestoreAllOutcome(preSnapshot: preSnapshot, saveRoot: root)
}