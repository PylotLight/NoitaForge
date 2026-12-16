import Foundation
import Darwin

// Install as pipeline/build/native/steam-sync-wrapper. The C helper continues
// to own Steam API calls; this executable only replaces the shell wrapper.
let fm = FileManager.default
var size: UInt32 = 0
_ = _NSGetExecutablePath(nil, &size)
var buffer = [CChar](repeating: 0, count: Int(size))
guard _NSGetExecutablePath(&buffer, &size) == 0 else {
    fputs("steam-sync: cannot locate executable\n", stderr); exit(1)
}
let invoked = CommandLine.arguments[0]
let executable = invoked.contains("/")
    ? (invoked.hasPrefix("/") ? invoked : fm.currentDirectoryPath + "/" + invoked)
    : String(cString: buffer)
let root = (((executable as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent
guard fm.changeCurrentDirectoryPath(root) else {
    fputs("steam-sync: cannot enter pipeline \(root)\n", stderr); exit(1)
}
var env = ProcessInfo.processInfo.environment
let home = env["HOME"] ?? NSHomeDirectory()
func nonempty(_ value: String?) -> String? { value.flatMap { $0.isEmpty ? nil : $0 } }
func absolute(_ p: String) -> String { p.hasPrefix("/") ? p : root + "/" + p }
let recorded = (try? String(contentsOfFile: home + "/Library/Application Support/noitaforge/noita", encoding: .utf8))?
    .replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "") ?? ""
let game = nonempty(env["NOITAFORGE_GAME_DIR"]) ?? nonempty(env["NOITA_DIR"])
    ?? nonempty(recorded) ?? home + "/Library/Application Support/noitaforge/game"
let save = absolute(nonempty(env["NOITAFORGE_SAVE"]) ?? home + "/Library/Application Support/noitaforge/AppData/LocalLow/Nolla_Games_Noita")
env["NOITAFORGE_GAME_DIR"] = absolute(game)
env["NOITAFORGE_SAVE"] = save
env["NOITAFORGE_ROOT"] = root

func usage() -> Never {
    print("""
    Usage:
      tools/steam-sync.sh test           prove the Steam connection + a remote round-trip
      tools/steam-sync.sh sync           pull-first merge: cloud down, local up, nothing deleted
      tools/steam-sync.sh pull           download cloud saves over the local ones (snapshots first)
      tools/steam-sync.sh list           list the cloud files NoitaForge owns
      tools/steam-sync.sh probe [names]  read-only probes; no names: the client's own cloud cache
      tools/steam-sync.sh prune --yes    delete cloud files whose local save is gone
      steam-sync-wrapper import <folder>  import Windows save00 and save_shared (snapshot first)
      steam-sync-wrapper export <folder> export to <folder>/Nolla_Games_Noita

    Requires Steam running and logged in, and the user-supplied libsteam_api.dylib
    (tools/noitaforge.sh steam <dylib> installs it). Sync only while the game is closed.
    """)
    exit(2)
}
func err(_ text: String) { fputs(text + "\n", stderr) }
struct Result { let status: Int32; let output: String }
func run(_ tool: String, _ args: [String], capture: Bool = false, quiet: Bool = false) throws -> Result {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    p.arguments = [tool] + args
    p.environment = env
    p.currentDirectoryURL = URL(fileURLWithPath: root)
    let pipe = Pipe()
    if capture { p.standardOutput = pipe }
    else if quiet { p.standardOutput = FileHandle.nullDevice }
    if quiet { p.standardError = FileHandle.nullDevice }
    try p.run()
    let data = capture ? pipe.fileHandleForReading.readDataToEndOfFile() : Data()
    p.waitUntilExit()
    return Result(status: p.terminationReason == .exit ? p.terminationStatus : 128 + p.terminationStatus,
                  output: String(decoding: data, as: UTF8.self))
}
func exitExec(_ bin: String, _ args: [String]) -> Never {
    for (key, value) in env { setenv(key, value, 1) }
    fflush(stdout); fflush(stderr)
    let strings = ([bin] + args).map { strdup($0) }
    var argv = strings + [nil]
    execv(bin, &argv)
    err("steam-sync: cannot execute \(bin): \(String(cString: strerror(errno)))")
    exit(errno == ENOENT ? 127 : 126)
}
func failure(_ message: String) -> NSError {
    NSError(domain: "steam-sync", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
}
func gameClosed() throws {
    for query in [["-x", "noitaforge"], ["-x", "NoitaForge"], ["-f", "MacOS/noitaforge"], ["-f", "MacOS/NoitaForge"], ["-f", "noita\\.exe"]] {
        if try run("pgrep", query, quiet: true).status == 0 {
            throw failure("the game is running — close it first, then sync")
        }
    }
}
// Refuse links and non-regular files so copies cannot escape the selected tree.
// Include directory entries so empty directories are verified as well.
func inventory(_ path: String) throws -> [String: Int64] {
    let attrs = try fm.attributesOfItem(atPath: path)
    guard attrs[.type] as? FileAttributeType == .typeDirectory else { throw failure("not a directory: \(path)") }
    var enumerationError: Error?
    guard let e = fm.enumerator(at: URL(fileURLWithPath: path), includingPropertiesForKeys: nil,
                                errorHandler: { _, error in enumerationError = error; return false }) else {
        throw failure("cannot enumerate \(path)")
    }
    var result: [String: Int64] = [:]
    while let url = e.nextObject() as? URL {
        let rel = String(url.path.dropFirst(URL(fileURLWithPath: path).path.count + 1))
        let a = try fm.attributesOfItem(atPath: url.path)
        switch a[.type] as? FileAttributeType {
        case .typeDirectory: result[rel + "/"] = -1
        case .typeRegular: result[rel] = (a[.size] as? NSNumber)?.int64Value ?? 0
        default: throw failure("refusing link or special file: \(path)/\(rel)")
        }
    }
    if let enumerationError { throw enumerationError }
    return result
}
func overlaps(_ a: String, _ b: String) -> Bool {
    let x = URL(fileURLWithPath: a).resolvingSymlinksInPath().standardizedFileURL.path
    let y = URL(fileURLWithPath: b).resolvingSymlinksInPath().standardizedFileURL.path
    return x == y || x.hasPrefix(y + "/") || y.hasPrefix(x + "/")
}
func reportDiff(_ before: [String: Int64], _ after: [String: Int64]) {
    let b = before.filter { $0.value >= 0 }, a = after.filter { $0.value >= 0 }
    let added = a.keys.filter { b[$0] == nil }.count
    let removed = b.keys.filter { a[$0] == nil }.count
    let changed = a.keys.filter { b[$0] != nil && b[$0] != a[$0] }.count
    print("steam-sync: \(a.count) files verified by size; added=\(added) removed=\(removed) size-changed=\(changed)")
}
func transfer(_ verb: String, _ argument: String) throws {
    try gameClosed()
    let input = absolute(argument)
    let parent = (save as NSString).deletingLastPathComponent
    if verb == "export" {
        let destination = input + "/Nolla_Games_Noita"
        guard !overlaps(save, destination) else { throw failure("source and destination overlap") }
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: input, isDirectory: &isDir), isDir.boolValue else { throw failure("export folder does not exist: \(input)") }
        guard !fm.fileExists(atPath: destination) else { throw failure("refusing to overwrite \(destination)") }
        let original = try inventory(save)
        let stage = input + "/.noitaforge-export-" + UUID().uuidString
        defer { try? fm.removeItem(atPath: stage) }
        try fm.copyItem(atPath: save, toPath: stage)
        guard try inventory(stage) == original else { throw failure("export verification failed") }
        try fm.moveItem(atPath: stage, toPath: destination)
        reportDiff([:], original)
        print("steam-sync: exported \(destination)")
        return
    }
    guard !overlaps(input, save) else { throw failure("source and save root overlap") }
    for name in ["save00", "save_shared"] { _ = try inventory(input + "/" + name) }
    var isDir: ObjCBool = false
    let hadSave = fm.fileExists(atPath: save, isDirectory: &isDir)
    if hadSave && !isDir.boolValue { throw failure("save root is not a directory: \(save)") }
    let before = hadSave ? try inventory(save) : [:]
    var snapshot = ""
    if hadSave {
        let snapRoot = home + "/Library/Application Support/noitaforge/snapshots"
        let name = "pre-windows-import-" + UUID().uuidString
        let helper = root + "/build/native/noitaforge-save"
        guard fm.isExecutableFile(atPath: helper) else { throw failure("snapshot helper missing: \(helper)") }
        print("steam-sync: snapshotting current saves first"); fflush(stdout)
        guard try run(helper, ["snapshot", name]).status == 0 else { throw failure("snapshot failed; import refused") }
        snapshot = snapRoot + "/" + name
        guard try inventory(snapshot) == before else { throw failure("snapshot verification failed; import refused") }
    }
    try fm.createDirectory(atPath: parent, withIntermediateDirectories: true)
    let stage = parent + "/.noitaforge-import-" + UUID().uuidString
    let backup = parent + "/.noitaforge-original-" + UUID().uuidString
    defer { try? fm.removeItem(atPath: stage) }
    if hadSave { try fm.copyItem(atPath: save, toPath: stage) }
    else { try fm.createDirectory(atPath: stage, withIntermediateDirectories: true) }
    for name in ["save00", "save_shared"] {
        let dest = stage + "/" + name
        if fm.fileExists(atPath: dest) { try fm.removeItem(atPath: dest) }
        let original = try inventory(input + "/" + name)
        try fm.copyItem(atPath: input + "/" + name, toPath: dest)
        guard try inventory(dest) == original else { throw failure("import verification failed for \(name); original unchanged") }
    }
    let after = try inventory(stage)
    var movedOld = false
    do {
        if hadSave { try fm.moveItem(atPath: save, toPath: backup); movedOld = true }
        #if TRANSFER_TEST
        if env["NOITAFORGE_TEST_IMPORT_FAIL_AFTER_SWAP"] == "1" { throw failure("injected import failure") }
        #endif
        try fm.moveItem(atPath: stage, toPath: save)
        guard try inventory(save) == after else { throw failure("installed copy failed verification") }
    } catch {
        if movedOld {
            do {
                if fm.fileExists(atPath: save) { try fm.moveItem(atPath: save, toPath: stage) }
                try fm.moveItem(atPath: backup, toPath: save)
            } catch {
                let rollbackError = error
                do {
                    guard !fm.fileExists(atPath: save) else { throw failure("save root still occupied") }
                    try fm.copyItem(atPath: snapshot, toPath: save)
                    guard try inventory(save) == before else { throw failure("snapshot rollback verification failed") }
                } catch {
                    throw failure("rollback failed; original retained at \(backup), snapshot at \(snapshot): \(rollbackError.localizedDescription); \(error.localizedDescription)")
                }
            }
        } else if !hadSave && fm.fileExists(atPath: save) { try? fm.moveItem(atPath: save, toPath: stage) }
        throw error
    }
    if movedOld { try? fm.removeItem(atPath: backup) }
    reportDiff(before, after)
    print("steam-sync: imported \(save)" + (snapshot.isEmpty ? " (no previous save)" : "; snapshot \(snapshot)"))
}
let args = Array(CommandLine.arguments.dropFirst())
guard let cmd = args.first else { usage() }
let source = root + "/tools/steam_sync.c"
let bin = root + "/build/native/steam-sync"
do {
    if cmd == "import" || cmd == "export" {
        guard args.count == 2 else { err("usage: steam-sync-wrapper \(cmd) <folder>"); exit(2) }
        try transfer(cmd, args[1])
        exit(0)
    }
    try fm.createDirectory(atPath: (bin as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    let hashResult = try run("shasum", ["-a", "256", source], capture: true)
    guard hashResult.status == 0, let hash = hashResult.output.split(whereSeparator: { $0.isWhitespace }).first else { exit(hashResult.status == 0 ? 1 : hashResult.status) }
    let prior = (try? String(contentsOfFile: bin + ".sha256", encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)) ?? ""
    if !fm.isExecutableFile(atPath: bin) || prior != hash {
        err("steam-sync: building steam-sync")
        let compile = try run("xcrun", ["clang", "-O2", "-Wall", "-Wextra", "-o", bin, source])
        guard compile.status == 0 else { exit(compile.status) }
        _ = try? run("codesign", ["-s", "-", "-f", bin], quiet: true)
        try (String(hash) + "\n").write(toFile: bin + ".sha256", atomically: true, encoding: .utf8)
    }
    if nonempty(env["NOITAFORGE_STEAM"]) == nil || env["NOITAFORGE_STEAM"] == "off" {
        let fallback = root + "/build/steam_api"
        if fm.fileExists(atPath: fallback + "/libsteam_api.dylib") { env["NOITAFORGE_STEAM"] = fallback }
        else {
            err("steam-sync: no libsteam_api.dylib — run 'tools/noitaforge.sh steam <path-to-dylib>' (the wizard's Steam step) first")
            exit(1)
        }
    }
    if ["sync", "pull", "prune"].contains(cmd) {
        for query in [["-x", "noitaforge"], ["-x", "NoitaForge"], ["-f", "MacOS/noitaforge"], ["-f", "MacOS/NoitaForge"], ["-f", "noita\\.exe"]] {
            if try run("pgrep", query, quiet: true).status == 0 {
                err("steam-sync: the game is running — close it first, then sync"); exit(1)
            }
        }
    }
    if cmd == "probe" && args.count == 1 {
        let base = home + "/Library/Application Support/Steam/userdata"
        let users = ((try? fm.contentsOfDirectory(atPath: base)) ?? []).sorted()
        let limitText = nonempty(env["PROBE_NAMES"]) ?? "24"
        let limit = Int(limitText) ?? 0
        let re = try NSRegularExpression(pattern: "\"Nolla_Games_Noita/[^\"]*\"")
        var names: [String] = []
        for user in users {
            let file = base + "/" + user + "/881100/remotecache.vdf"
            guard let text = try? String(contentsOfFile: file, encoding: .utf8) else { continue }
            if limit <= 0 { err("head: illegal line count -- \(limitText)"); continue }
            let range = NSRange(text.startIndex..., in: text)
            let matches = re.matches(in: text, range: range)
            for match in matches.prefix(max(0, limit)) {
                if let r = Range(match.range, in: text) { names.append(String(text[r].dropFirst().dropLast())) }
            }
        }
        if !names.isEmpty {
            err("steam-sync: probing \(names.count) name(s) from the client's cloud cache (PROBE_NAMES=N to change)")
            exitExec(bin, ["probe"] + names)
        }
        err("steam-sync: no cloud cache found for appid 881100 — probing canonical names")
    }
    var isDirectory: ObjCBool = false
    if ["sync", "pull"].contains(cmd), nonempty(env["NOITAFORGE_SKIP_SNAPSHOT"]) == nil,
       fm.fileExists(atPath: save, isDirectory: &isDirectory), isDirectory.boolValue,
       !((try? fm.contentsOfDirectory(atPath: save)) ?? []).isEmpty {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let base = "pre-cloud-\(cmd)-" + formatter.string(from: Date())
        let snap = home + "/Library/Application Support/noitaforge/snapshots"
        var name = base, i = 1
        while fm.fileExists(atPath: snap + "/" + name) { i += 1; name = "\(base)-\(i)" }
        print("steam-sync: snapshotting current saves first (undo: tools/noitaforge.sh snapshot restore \(name))")
        fflush(stdout)
        let snapshotBin = root + "/build/native/noitaforge-save"
        if !fm.isExecutableFile(atPath: snapshotBin) {
            let build = try run("swift", [root + "/tools/build.swift", "gui"], capture: true)  // cont-deletion: native build driver (was build_setup_gui.sh)
            guard build.status == 0 else { exit(build.status) }
        }
        let snapshot = try run(snapshotBin, ["snapshot", name])
        guard snapshot.status == 0 else { exit(snapshot.status) }
    }
    exitExec(bin, args)
} catch {
    err("steam-sync: \(error.localizedDescription)")
    exit(1)
}
