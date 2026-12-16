// Determinism check between builds: tools/seedprint is a mod that pins WORLD_SEED and logs a fingerprint of the
// start area to <game dir>/seedprint.txt. Install it into each game, start a New Game in each, leave the controls
// alone for about 15 s after spawning (the last line is "SEEDPRINT done"), quit, then diff.
// The mod needs the unrestricted Lua API (release builds drop print() output), so install turns the mod sandbox off
// (mods_sandbox_enabled="0") and remove turns it back on.
//   tools/determinism.swift install <game dir> <Nolla_Games_Noita save dir>    copy + enable the mod (game not running)
//   tools/determinism.swift remove  <game dir> <Nolla_Games_Noita save dir>    disable + delete it again
//   tools/determinism.swift diff [a b]      compare two seedprint.txt files (default: noitaforge's and the Wine build's);
//                                        FULL=1 also prints the first 60 lines of the raw diff
//   tools/determinism.swift run [binary]    unattended, noitaforge only: pause the perfbench mod, install seedprint, start a
//                                        fresh run with -gamemode 0 (no menu), wait for "SEEDPRINT done", stop the game,
//                                        restore the mods, then diff against the Wine build (default build/noitaforge)
// Defaults: the noitaforge game dir and save dir come from the env contract ($NOITAFORGE_GAME_DIR,
// $NOITAFORGE_SAVE); the Wine target's come from $WINE_PREFIX, and an explicit <game dir> <save dir>
// argument overrides either.
//
// Native Swift migration of tools/determinism.sh (kept as fallback); replicates its
// file edits, outputs, and exit codes exactly, including BSD-sed line semantics.
import Foundation

let fm = FileManager.default
let baseEnv = ProcessInfo.processInfo.environment

func findRoot() -> String {
    var candidates: [String] = []
    let src = #filePath
    let toolsDir = (src as NSString).deletingLastPathComponent
    candidates.append((toolsDir as NSString).deletingLastPathComponent)
    let argv0 = CommandLine.arguments[0]
    let exeDir = (argv0 as NSString).deletingLastPathComponent
    candidates.append((exeDir as NSString).deletingLastPathComponent)
    if exeDir.hasSuffix("native") {
        candidates.append(((exeDir as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent)
    }
    candidates.append(fm.currentDirectoryPath)
    for c in candidates {
        let root = c.hasPrefix("/") ? c : fm.currentDirectoryPath + "/" + c
        if fm.fileExists(atPath: root + "/tools/determinism.sh") || fm.fileExists(atPath: root + "/tools/determinism.swift") { return root }
    }
    return fm.currentDirectoryPath
}

let ROOT = findRoot()
let HOME = baseEnv["HOME"] ?? ""

// the env contract resolution (recorded dir file is one plain line; relative values are root-relative).
func recordedGameDir() -> String {
    let p = HOME + "/Library/Application Support/noitaforge/noita"
    guard let raw = try? String(contentsOfFile: p, encoding: .utf8) else { return "" }
    return raw.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "")
}
var GAME_DIR = baseEnv["NOITAFORGE_GAME_DIR"] ?? ""
if GAME_DIR.isEmpty { GAME_DIR = baseEnv["NOITA_DIR"] ?? "" }
if GAME_DIR.isEmpty { GAME_DIR = recordedGameDir() }
if GAME_DIR.isEmpty { GAME_DIR = HOME + "/Library/Application Support/noitaforge/game" }
if !GAME_DIR.hasPrefix("/") { GAME_DIR = ROOT + "/" + GAME_DIR }
var SAVE_DIR = baseEnv["NOITAFORGE_SAVE"] ?? ""
if SAVE_DIR.isEmpty { SAVE_DIR = HOME + "/Library/Application Support/noitaforge/AppData/LocalLow/Nolla_Games_Noita" }
if !SAVE_DIR.hasPrefix("/") { SAVE_DIR = ROOT + "/" + SAVE_DIR }

let WINE_PREFIX = HOME + "/Games/Noita/"

func eprint(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }
func die1(_ msg: String) -> Never { print(msg); exit(1) }

var GAME = ""
var SAVE = ""
func dirs(_ name: String, _ saveArg: String = "") {
    switch name {
    case "noitaforge": GAME = GAME_DIR; SAVE = SAVE_DIR
    case "wine":
        GAME = WINE_PREFIX + "/GOG Games/Noita"
        SAVE = WINE_PREFIX + "/users/Sikarugir/AppData/LocalLow/Nolla_Games_Noita"
    default:
        GAME = name; SAVE = saveArg
    }
}

func readText(_ p: String) -> String? { try? String(contentsOfFile: p, encoding: .utf8) }
func writeText(_ p: String, _ s: String) { try! s.write(toFile: p, atomically: true, encoding: .utf8) }

// BSD sed literal replacement: first match per line.
func sedFirstPerLine(_ content: String, _ from: String, _ to: String) -> String {
    content.components(separatedBy: "\n").map { line in
        if let r = line.range(of: from) { return line.replacingCharacters(in: r, with: to) }
        return line
    }.joined(separator: "\n")
}

func sedConfig(_ path: String, _ edits: [(String, String)]) {
    guard let content = readText(path) else {
        eprint("sed: \(path): No such file or directory")
        exit(1)
    }
    var out = content
    for (a, b) in edits { out = sedFirstPerLine(out, a, b) }
    writeText(path, out)
}

func setMod(_ enabled: String) {  // set_mod <0|1>: seedprint's entry in save00/mod_config.xml
    let cfg = SAVE + "/save00/mod_config.xml"
    guard let content = readText(cfg) else {
        die1("no \(cfg) (run the game once first)")
    }
    if content.contains("name=\"seedprint\"") {
        var out = content
        for old in ["0", "1"] {
            let from = "<Mod enabled=\"\(old)\" name=\"seedprint\""
            if out.contains(from) {
                out = sedFirstPerLine(out, from, "<Mod enabled=\"\(enabled)\" name=\"seedprint\"")
                break
            }
        }
        writeText(cfg, out)
    } else if enabled == "1" {
        let block = "  <Mod enabled=\"1\" name=\"seedprint\" settings_fold_open=\"0\" workshop_item_id=\"0\" >\n  </Mod>\n</Mods>"
        writeText(cfg, sedFirstPerLine(content, "</Mods>", block))
    }
}

func copyTreeDelete(_ src: String, _ dst: String) {
    try? fm.removeItem(atPath: dst)
    try! fm.createDirectory(atPath: dst, withIntermediateDirectories: true)
    for name in (try! fm.contentsOfDirectory(atPath: src)) {
        let s = src + "/" + name
        let d = dst + "/" + name
        var isDir: ObjCBool = false
        let isD = fm.fileExists(atPath: s, isDirectory: &isDir) && isDir.boolValue
        if isD {
            copyTreeDeleteFlat(s, d)
        } else {
            try! fm.copyItem(atPath: s, toPath: d)
        }
    }
}
func copyTreeDeleteFlat(_ src: String, _ dst: String) {
    try! fm.createDirectory(atPath: dst, withIntermediateDirectories: true)
    for name in (try! fm.contentsOfDirectory(atPath: src)) {
        let s = src + "/" + name
        let d = dst + "/" + name
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: s, isDirectory: &isDir) && isDir.boolValue { copyTreeDeleteFlat(s, d) }
        else { try! fm.copyItem(atPath: s, toPath: d) }
    }
}

func doInstall(gameArg: String, saveArg: String, quiet: Bool = false) {
    dirs(gameArg, saveArg)
    copyTreeDelete(ROOT + "/tools/seedprint", GAME + "/mods/seedprint")
    setMod("1")
    sedConfig(SAVE + "/save_shared/config.xml", [
        ("mods_disclaimer_accepted=\"0\"", "mods_disclaimer_accepted=\"1\""),
        ("mods_sandbox_enabled=\"1\"", "mods_sandbox_enabled=\"0\""),
    ])
    try? fm.removeItem(atPath: GAME + "/seedprint.txt")
    if !quiet { print("installed and enabled seedprint in \(GAME) (save \(SAVE))") }
}

func doRemove(gameArg: String, saveArg: String, quiet: Bool = false) {
    dirs(gameArg, saveArg)
    setMod("0")
    sedConfig(SAVE + "/save_shared/config.xml", [
        ("mods_sandbox_enabled=\"0\"", "mods_sandbox_enabled=\"1\""),
    ])
    try? fm.removeItem(atPath: GAME + "/mods/seedprint")
    if !quiet { print("removed seedprint from \(GAME)") }
}

func transformSeedprint(_ path: String) -> String {
    guard let content = readText(path) else {
        eprint("sed: \(path): No such file or directory")
        exit(1)
    }
    var lines = content.components(separatedBy: "\n")
    // Drop the trailing empty component from a final newline. (Not hasSuffix("\n"):
    // CRLF is a single grapheme cluster, so that check misses CRLF-terminated files.)
    if lines.last == "" { lines.removeLast() }
    let mapped = lines.map { line -> String in
        var l = line
        if l.hasSuffix("\r") { l = String(l.dropLast()) }
        if l.hasPrefix("SEEDPRINT ") { l = String(l.dropFirst("SEEDPRINT ".count)) }
        return l
    }
    return mapped.isEmpty ? "" : mapped.joined(separator: "\n") + "\n"
}

func runDiffTool(_ a: String, _ b: String) -> (rc: Int32, out: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/diff")
    p.arguments = [a, b]
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    try! p.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
}

func doDiff(_ aArg: String?, _ bArg: String?) {
    dirs("noitaforge")
    let aPath = aArg ?? (GAME + "/seedprint.txt")
    dirs("wine")
    let bPath = bArg ?? (GAME + "/seedprint.txt")
    let ta = transformSeedprint(aPath)
    let tb = transformSeedprint(bPath)
    let tmpA = NSTemporaryDirectory() + "determinism-a." + UUID().uuidString
    let tmpB = NSTemporaryDirectory() + "determinism-b." + UUID().uuidString
    defer { try? fm.removeItem(atPath: tmpA); try? fm.removeItem(atPath: tmpB) }
    writeText(tmpA, ta)
    writeText(tmpB, tb)
    func countNL(_ s: String) -> Int { s.filter { $0 == "\n" }.count }
    print(String(format: "%8d vs %8d lines", countNL(ta), countNL(tb)))  // wc -l field padding, as shell
    // seed, RNG and libm don't depend on the world and must match (libm: 2 known last-bit values vs Wine).
    for k in ["seed", "procedural", "random", "libm"] {
        let ga = ta.components(separatedBy: "\n").filter { $0.hasPrefix(k + " ") }
        let gb = tb.components(separatedBy: "\n").filter { $0.hasPrefix(k + " ") }
        if ga == gb { print("\(k): identical") } else { print("\(k): DIFFERS") }
    }
    for k in ["f1", "f60", "f600"] {
        let ga = ta.components(separatedBy: "\n").filter { $0.hasPrefix(k + " ") }
        let gb = tb.components(separatedBy: "\n").filter { $0.hasPrefix(k + " ") }
        writeText(tmpA, ga.joined(separator: "\n") + (ga.isEmpty ? "" : "\n"))
        writeText(tmpB, gb.joined(separator: "\n") + (gb.isEmpty ? "" : "\n"))
        let d = runDiffTool(tmpA, tmpB).out
        let n = d.components(separatedBy: "\n").filter { $0.hasPrefix("<") }.count
        print("\(k): \(n) of \(ga.count) lines differ")
    }
    if let full = baseEnv["FULL"], !full.isEmpty {
        writeText(tmpA, ta)
        writeText(tmpB, tb)
        var rawLines = runDiffTool(tmpA, tmpB).out.components(separatedBy: "\n")
        if rawLines.last == "" { rawLines.removeLast() }
        for line in rawLines.prefix(60) { print(line) }
    }
}

func processExists(_ pid: Int32) -> Bool { kill(pid, 0) == 0 }

func doRun(_ binArg: String?) {
    let bin = binArg ?? "build/noitaforge"
    dirs("noitaforge")
    let cfg = SAVE + "/save00/mod_config.xml"
    var pb = false
    if let c = readText(cfg), c.contains("<Mod enabled=\"1\" name=\"perfbench\"") { pb = true }
    // sb=$(grep -oE 'mods_sandbox_enabled="[01]"' config) — assignment failure exits (set -e).
    let sharedCfg = SAVE + "/save_shared/config.xml"
    guard let shared = readText(sharedCfg) else {
        eprint("grep: \(sharedCfg): No such file or directory")
        exit(1)
    }
    guard let r = shared.range(of: "mods_sandbox_enabled=\"[01]\"", options: .regularExpression) else {
        exit(1)
    }
    let sb = String(shared[r])
    if let c = readText(cfg) {
        writeText(cfg, sedFirstPerLine(c, "<Mod enabled=\"1\" name=\"perfbench\"", "<Mod enabled=\"0\" name=\"perfbench\""))
    } else {
        eprint("sed: \(cfg): No such file or directory")
        exit(1)
    }
    doInstall(gameArg: "noitaforge", saveArg: "", quiet: true)  // shell: "$0" install noitaforge >/dev/null
    try? fm.removeItem(atPath: SAVE + "/save00/world")
    try? fm.removeItem(atPath: SAVE + "/save00/player.xml")
    try? fm.removeItem(atPath: SAVE + "/save00/world_state.xml")
    // The game is caffeinate's child; take the game's own pid and stop it first, wrapper last.
    let logPath = ROOT + "/build/determinism_run.log"
    if !fm.fileExists(atPath: logPath) { fm.createFile(atPath: logPath, contents: nil) }
    let logHandle = try! FileHandle(forWritingTo: URL(fileURLWithPath: logPath))
    let wrap = Process()
    wrap.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
    wrap.arguments = ["-d", "-u", bin, "-no_logo_splashes", "-gamemode", "0"]
    wrap.standardOutput = logHandle
    wrap.standardError = logHandle
    wrap.currentDirectoryURL = URL(fileURLWithPath: ROOT)
    try! wrap.run()
    let wrapPid = wrap.processIdentifier
    var runPid: Int32 = 0
    for _ in 0..<10 {
        let found = pgrepChildren(wrapPid)
        if found > 0 { runPid = found; break }
        Thread.sleep(forTimeInterval: 0.2)
    }
    func stopGame() {
        if runPid > 0 {
            kill(runPid, SIGTERM)
            for _ in 0..<5 {
                if !processExists(runPid) { break }
                Thread.sleep(forTimeInterval: 0.2)
            }
            kill(runPid, SIGKILL)
            runPid = 0
        }
        kill(wrapPid, SIGTERM)
        wrap.waitUntilExit()
    }
    func restoreMods() {
        doRemove(gameArg: "noitaforge", saveArg: "", quiet: true)  // shell: "$0" remove noitaforge >/dev/null
        if var c = readText(sharedCfg) {
            for old in ["0", "1"] {
                let pat = "mods_sandbox_enabled=\"\(old)\""
                if c.contains(pat) { c = sedFirstPerLine(c, pat, sb); break }
            }
            writeText(sharedCfg, c)
        }
        if pb, let c = readText(cfg) {
            writeText(cfg, sedFirstPerLine(c, "<Mod enabled=\"0\" name=\"perfbench\"", "<Mod enabled=\"1\" name=\"perfbench\""))
        }
    }
    var succeeded = false
    var exitCode: Int32 = 0
    let seedprintPath = GAME + "/seedprint.txt"
    for _ in 0..<240 {
        if let s = readText(seedprintPath), s.contains("SEEDPRINT done") { succeeded = true; break }
        if runPid > 0 && !processExists(runPid) { break }
        if runPid == 0 { break }
        Thread.sleep(forTimeInterval: 0.5)
    }
    if !succeeded, let s = readText(seedprintPath), s.contains("SEEDPRINT done") { succeeded = true }
    if succeeded {
        doDiff(nil, nil)
    } else {
        print("no SEEDPRINT done (log: build/determinism_run.log)")
        exitCode = 1
    }
    stopGame()
    restoreMods()
    exit(exitCode)
}

func pgrepChildren(_ pid: Int32) -> Int32 {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
    p.arguments = ["-P", String(pid)]
    let pipe = Pipe()
    p.standardOutput = pipe
    try! p.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    let s = (String(data: data, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    return Int32(s.split(separator: "\n").first ?? "") ?? 0
}

let usageLines = """
# Determinism check between builds: tools/seedprint is a mod that pins WORLD_SEED and logs a fingerprint of the
# start area to <game dir>/seedprint.txt. Install it into each game, start a New Game in each, leave the controls
# alone for about 15 s after spawning (the last line is "SEEDPRINT done"), quit, then diff.
# The mod needs the unrestricted Lua API (release builds drop print() output), so install turns the mod sandbox off
# (mods_sandbox_enabled="0") and remove turns it back on.
#   tools/determinism.sh install <game dir> <Nolla_Games_Noita save dir>    copy + enable the mod (game not running)
#   tools/determinism.sh remove  <game dir> <Nolla_Games_Noita save dir>    disable + delete it again
#   tools/determinism.sh diff [a b]      compare two seedprint.txt files (default: noitaforge's and the Wine build's);
#                                        FULL=1 also prints the first 60 lines of the raw diff
#   tools/determinism.sh run [binary]    unattended, noitaforge only: pause the perfbench mod, install seedprint, start a
#                                        fresh run with -gamemode 0 (no menu), wait for "SEEDPRINT done", stop the game,
#                                        restore the mods, then diff against the Wine build (default build/noitaforge)
# Defaults: the noitaforge game dir and save dir come from the env contract ($NOITAFORGE_GAME_DIR,
# $NOITAFORGE_SAVE); the Wine target's come from $WINE_PREFIX, and an explicit <game dir> <save dir>
"""

let argv = Array(CommandLine.arguments.dropFirst())
let cmd = argv.first ?? ""
switch cmd {
case "install":
    guard let g = argv.dropFirst().first else { eprint("\(CommandLine.arguments[0]): line 44: 2: game dir"); exit(1) }
    doInstall(gameArg: g, saveArg: argv.count > 2 ? argv[2] : "")
case "remove":
    guard let g = argv.dropFirst().first else { eprint("\(CommandLine.arguments[0]): line 52: 2: game dir"); exit(1) }
    doRemove(gameArg: g, saveArg: argv.count > 2 ? argv[2] : "")
case "diff":
    doDiff(argv.count > 1 ? argv[1] : nil, argv.count > 2 ? argv[2] : nil)
case "run":
    doRun(argv.count > 1 ? argv[1] : nil)
default:
    print(usageLines)
    exit(2)
}
