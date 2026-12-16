import Foundation
import Darwin

// mod_parity.swift — parity harness for the mod-cli port: drives tools/mod-cli.sh
// and the native build/native/noitaforge-mod through identical operations on twin
// fixture trees and diffs exit codes, stdout, stderr (twin roots normalised) and
// the full resulting tree states byte-for-byte, mod_config.xml files and preset
// files included. The opening sequence mirrors the mod cases in tools/selftest.sh
// (checked against that file below); later cases cover the edges selftest leaves
// implicit (refusals, usage forms, malformed presets, env-slice precedence).
//
// Usage: mod_parity [<native-binary> [<repo-root>]]
// Build: xcrun swiftc tools/mod_parity.swift -o build/native/mod_parity
// Run:   build/native/mod_parity            (from the repo root, binary built)

let fm = FileManager.default

func eprintH(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }
func dieH(_ s: String) -> Never { eprintH("mod_parity: \(s)"); exit(1) }

var passCount = 0
var failCount = 0
func check(_ label: String, _ diffs: [String]) {
    if diffs.isEmpty {
        print("PASS: \(label)")
        passCount += 1
    } else {
        print("FAIL: \(label)")
        for d in diffs { print("  \(d)") }
        failCount += 1
    }
}

// MARK: - process runner (the wizard.swift run() pattern, stdout/stderr captured separately)

struct ProcResult { let code: Int32; let out: String; let err: String }

func runProcess(_ exe: String, _ args: [String], _ env: [String: String], _ cwd: String) -> ProcResult {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exe)
    p.arguments = args
    p.environment = env
    p.currentDirectoryURL = URL(fileURLWithPath: cwd)
    let outPipe = Pipe(), errPipe = Pipe()
    p.standardOutput = outPipe
    p.standardError = errPipe
    do { try p.run() } catch { dieH("cannot run \(exe): \(error.localizedDescription)") }
    let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return ProcResult(code: p.terminationStatus,
                      out: String(data: outData, encoding: .utf8) ?? "",
                      err: String(data: errData, encoding: .utf8) ?? "")
}

func baseEnv(_ twin: String) -> [String: String] {
    var e = ProcessInfo.processInfo.environment
    for k in ["NOITAFORGE_GAME_DIR", "NOITA_DIR", "NOITAFORGE_SAVE", "NOITAFORGE_PRESET_DIR"] { e[k] = nil }
    e["HOME"] = twin + "/home"
    e["NOITAFORGE_GAME_DIR"] = twin + "/game"
    e["NOITAFORGE_SAVE"] = twin + "/save"
    e["NOITAFORGE_PRESET_DIR"] = twin + "/presets"
    return e
}

// MARK: - fixtures (the selftest.sh tree: two slots whose flags differ, Alpha listed)

func writeText(_ path: String, _ content: String) {
    let parent = (path as NSString).deletingLastPathComponent
    try! fm.createDirectory(atPath: parent, withIntermediateDirectories: true)
    try! Data(content.utf8).write(to: URL(fileURLWithPath: path))
}

func modConfig(_ flag: String) -> String {
    "<Mods>\n  <Mod enabled=\"\(flag)\" name=\"Alpha\" settings_fold_open=\"0\" workshop_item_id=\"0\" >\n  </Mod>\n</Mods>\n"
}

func makeFixture(_ root: String) {
    try! fm.createDirectory(atPath: root + "/home", withIntermediateDirectories: true)
    try! fm.createDirectory(atPath: root + "/game/mods", withIntermediateDirectories: true)
    try! fm.createDirectory(atPath: root + "/save/save_shared", withIntermediateDirectories: true)
    try! fm.createDirectory(atPath: root + "/save/save00", withIntermediateDirectories: true)
    try! fm.createDirectory(atPath: root + "/save/save01", withIntermediateDirectories: true)
    writeText(root + "/src/AlphaMod/init.lua", "-- alpha\n")
    writeText(root + "/src/AlphaMod/.hidden-alpha", "hidden alpha\n")
    writeText(root + "/src/BetaMod/init.lua", "-- beta\n")
    writeText(root + "/src/BetaMod/.beta-dotfile", "beta dot\n")
    writeText(root + "/src/GammaMod/init.lua", "-- gamma\n")
    writeText(root + "/src/GammaMod/sub/nested.txt", "nested gamma\n")
    writeText(root + "/src/GammaMod/.gamma-hidden", "gamma hidden\n")
    writeText(root + "/save/save_shared/config.xml", "<SaveSettings sandbox=\"0\" />\n")
    writeText(root + "/save/save00/mod_config.xml", modConfig("1"))
    writeText(root + "/save/save01/mod_config.xml", modConfig("0"))
}

func resetFixture(_ root: String) {
    for sub in ["game", "save", "presets", "home"] { try? fm.removeItem(atPath: root + "/" + sub) }
    makeFixture(root)
}

// MARK: - tree snapshots and diffs

func isDirH(_ p: String) -> Bool {
    guard let attrs = try? fm.attributesOfItem(atPath: p), let t = attrs[.type] as? FileAttributeType else { return false }
    return t == .typeDirectory
}

struct SnapEntry { let rel: String; let kind: String; let data: Data }

func snapshot(_ root: String) -> [SnapEntry] {
    var out: [SnapEntry] = []
    func walk(_ rel: String) {
        let abs = rel.isEmpty ? root : root + "/" + rel
        let names = ((try? fm.contentsOfDirectory(atPath: abs)) ?? []).sorted()
        for name in names {
            let r = rel.isEmpty ? name : rel + "/" + name
            let p = root + "/" + r
            if let target = try? fm.destinationOfSymbolicLink(atPath: p) {
                out.append(SnapEntry(rel: r, kind: "link", data: Data(target.replacingOccurrences(of: root, with: "<FIX>").utf8)))
                continue
            }
            if isDirH(p) {
                out.append(SnapEntry(rel: r, kind: "dir", data: Data()))
                walk(r)
            } else {
                var data = (try? Data(contentsOf: URL(fileURLWithPath: p))) ?? Data()
                if let text = String(data: data, encoding: .utf8) { // twin roots legitimately differ inside e.g. recorded-path files
                    data = Data(text.replacingOccurrences(of: root, with: "<FIX>").utf8)
                }
                out.append(SnapEntry(rel: r, kind: "file", data: data))
            }
        }
    }
    walk("")
    return out
}

func snapDiffs(_ a: [SnapEntry], _ b: [SnapEntry]) -> [String] { // a = sh tree, b = native tree
    var diffs: [String] = []
    let mapA = [String: SnapEntry](uniqueKeysWithValues: a.map { ($0.rel, $0) })
    let mapB = [String: SnapEntry](uniqueKeysWithValues: b.map { ($0.rel, $0) })
    for e in a {
        guard let o = mapB[e.rel] else { diffs.append("only in sh tree: \(e.rel) (\(e.kind))"); continue }
        if e.kind != o.kind {
            diffs.append("\(e.rel): kind differs (sh=\(e.kind) native=\(o.kind))")
        } else if e.data != o.data {
            diffs.append("\(e.rel): bytes differ (sh \(e.data.count)B, native \(o.data.count)B)\n--- sh:\n\(String(data: e.data, encoding: .utf8) ?? "<binary>")\n--- native:\n\(String(data: o.data, encoding: .utf8) ?? "<binary>")")
        }
    }
    for e in b where mapA[e.rel] == nil { diffs.append("only in native tree: \(e.rel) (\(e.kind))") }
    return diffs
}

// MARK: - case drivers

func norm(_ s: String, _ root: String) -> String { s.replacingOccurrences(of: root, with: "<FIX>") }

let argv = CommandLine.arguments
let repoRoot = argv.count > 2 ? argv[2] : fm.currentDirectoryPath
let nativeBin = argv.count > 1 ? argv[1] : repoRoot + "/build/native/noitaforge-mod"
let shTool = repoRoot + "/tools/mod-cli.sh"

guard fm.isExecutableFile(atPath: shTool) else {
    dieH("shell tool missing/not executable: \(shTool) (run from the repo root, or pass <repo-root> as arg 2)")
}
guard fm.isExecutableFile(atPath: nativeBin) else {
    eprintH("mod_parity: native binary missing/not executable: \(nativeBin)")
    eprintH("build it with: xcrun swiftc tools/mod.swift -o build/native/noitaforge-mod && codesign -s - -f build/native/noitaforge-mod")
    exit(2)
}

let baseRoot = fm.temporaryDirectory.path + "/noitaforge-mod-parity-" + UUID().uuidString
let twinA = baseRoot + "/sh"
let twinB = baseRoot + "/native"
try! fm.createDirectory(atPath: baseRoot, withIntermediateDirectories: true)

func runCaseEnv(_ label: String, _ builder: (String) -> [String], _ mutate: (inout [String: String], String) -> Void) {
    var envA = baseEnv(twinA); mutate(&envA, twinA)
    var envB = baseEnv(twinB); mutate(&envB, twinB)
    let ra = runProcess(shTool, builder(twinA), envA, twinA)
    let rb = runProcess(nativeBin, builder(twinB), envB, twinB)
    var diffs: [String] = []
    if ra.code != rb.code { diffs.append("exit code differs: sh=\(ra.code) native=\(rb.code)") }
    let oa = norm(ra.out, twinA), ob = norm(rb.out, twinB)
    if oa != ob { diffs.append("stdout differs:\n--- sh:\n\(oa)\n--- native:\n\(ob)") }
    let ea = norm(ra.err, twinA), eb = norm(rb.err, twinB)
    if ea != eb { diffs.append("stderr differs:\n--- sh:\n\(ea)\n--- native:\n\(eb)") }
    diffs += snapDiffs(snapshot(twinA), snapshot(twinB))
    check(label, diffs)
}

func runCase(_ label: String, _ builder: (String) -> [String]) {
    runCaseEnv(label, builder) { _, _ in }
}

func editBoth(_ label: String, _ edit: (String) -> Void) {
    edit(twinA)
    edit(twinB)
    check(label, snapDiffs(snapshot(twinA), snapshot(twinB)))
}

// MARK: - preflight: the selftest oracle this harness mirrors must still say what we mirror

guard let selftestText = try? String(contentsOfFile: repoRoot + "/tools/selftest.swift", encoding: .utf8) else {
    dieH("cannot read \(repoRoot)/tools/selftest.swift")
}
var markerDiffs: [String] = []
for m in ["noitaforge-mod install copies mod dirs", "noitaforge-mod enable flips the flag",
          "noitaforge-mod disable clears the flag", "noitaforge-mod save-preset writes",
          "noitaforge-mod load-preset restores", "noitaforge-mod list reports",
          "noitaforge-mod remove drops the dir", "noitaforge-mod rejects invalid mod names"] {
    if !selftestText.contains(m) { markerDiffs.append("selftest.swift no longer contains oracle marker: '\(m)'") }
}
check("selftest mod-case oracle markers present", markerDiffs)

makeFixture(twinA)
makeFixture(twinB)
check("initial twin fixtures identical", snapDiffs(snapshot(twinA), snapshot(twinB)))

// MARK: - the selftest.sh mod sequence

runCase("install explicit name (src/AlphaMod -> Alpha)") { t in ["install", t + "/src/AlphaMod", "Alpha"] }
runCase("install dir-derived name (-> BetaMod)") { t in ["install", t + "/src/BetaMod"] }
runCase("enable flips flag in every slot (Alpha)") { _ in ["enable", "Alpha"] }
runCase("disable clears flag everywhere (Alpha)") { _ in ["disable", "Alpha"] }
runCase("enable absent mod inserts element (Beta)") { _ in ["enable", "Beta"] }
runCase("save-preset p1") { _ in ["save-preset", "p1"] }
runCase("move away from preset: enable Alpha") { _ in ["enable", "Alpha"] }
runCase("move away from preset: disable Beta") { _ in ["disable", "Beta"] }
runCase("load-preset p1 restores the set") { _ in ["load-preset", "p1"] }
runCase("list output (exact)") { _ in ["list"] }
runCase("remove drops dir and entries (Alpha)") { _ in ["remove", "Alpha"] }
runCase("invalid mod name rejected (enable)") { _ in ["enable", "bad name!"] }

// MARK: - edges beyond selftest

runCase("install refuses existing destination") { t in ["install", t + "/src/BetaMod"] }
runCase("install invalid explicit name") { t in ["install", t + "/src/BetaMod", "bad name"] }
runCase("install missing src is a usage error") { t in ["install", t + "/src/NoSuchMod"] }
runCase("install a file as src is a usage error") { t in ["install", t + "/src/BetaMod/init.lua", "FileMod"] }
runCase("enable with no name is a usage error") { _ in ["enable"] }
runCase("disable absent mod is an honest no-op") { _ in ["disable", "GhostMod"] }
runCase("enable absent mod inserts everywhere (GhostMod)") { _ in ["enable", "GhostMod"] }
runCase("list with a config-only mod") { _ in ["list"] }
runCase("remove config-only mod (GhostMod)") { _ in ["remove", "GhostMod"] }
runCase("remove again: directory already absent") { _ in ["remove", "GhostMod"] }
runCase("save-preset default name") { _ in ["save-preset"] }
runCase("save-preset default again refuses") { _ in ["save-preset"] }
runCase("save-preset invalid name") { _ in ["save-preset", "bad preset!"] }
runCase("load-preset missing file") { _ in ["load-preset", "nope"] }
runCase("load-preset with no name is a usage error") { _ in ["load-preset"] }
runCase("remove with no name is a usage error") { _ in ["remove"] }
runCase("remove invalid name (configs present)") { _ in ["remove", "bad name!"] }

editBoth("write edge preset (comment, blank, stray spaces, bad line)") { t in
    writeText(t + "/presets/edge1", "# comment\n\nAlpha : 1\nBogusLine\nBeta: 0\n")
}
runCase("load-preset applies lines until the bad one") { _ in ["load-preset", "edge1"] }
editBoth("write preset with invalid flag") { t in
    writeText(t + "/presets/edge2", "Beta: 2\n")
}
runCase("load-preset invalid flag") { _ in ["load-preset", "edge2"] }
editBoth("write preset with invalid mod name") { t in
    writeText(t + "/presets/edge3", "bad!name: 1\n")
}
runCase("load-preset invalid mod name") { _ in ["load-preset", "edge3"] }

runCase("install trailing-slash src, dir-derived name (GammaMod)") { t in ["install", t + "/src/GammaMod/"] }
runCase("enable dotted name inserts (My.Mod)") { _ in ["enable", "My.Mod"] }
runCase("list with dotted name") { _ in ["list"] }
runCase("remove dotted name (My.Mod)") { _ in ["remove", "My.Mod"] }

runCase("unknown command: stderr line plus usage") { _ in ["frobnicate"] }
runCase("--help prints usage, exit 2") { _ in ["--help"] }
runCase("no arguments prints usage, exit 2") { _ in [] }

// MARK: - no-configs corner (fresh fixtures, then delete the slot configs)

editBoth("reset fixtures") { t in resetFixture(t) }
runCase("save-preset unions config-only names (Alpha)") { _ in ["save-preset", "pconf"] }
runCase("list with nothing installed") { _ in ["list"] }
editBoth("delete slot configs and pconf preset") { t in
    try? fm.removeItem(atPath: t + "/save/save00/mod_config.xml")
    try? fm.removeItem(atPath: t + "/save/save01/mod_config.xml")
    try? fm.removeItem(atPath: t + "/presets/pconf")
}
runCase("save-preset with nothing to record") { _ in ["save-preset", "empty"] }
runCase("enable with no slot configs") { _ in ["enable", "Alpha"] }
runCase("list with no mods, configs or presets") { _ in ["list"] }
editBoth("write preset pX into configless trees") { t in
    writeText(t + "/presets/pX", "Alpha: 1\n")
}
runCase("load-preset existing file but no configs") { _ in ["load-preset", "pX"] }
runCase("load-preset missing file checked before configs") { _ in ["load-preset", "nope"] }

// MARK: - env-slice precedence (HOME-pointed recorded file vs env vars)

editBoth("record the game dir in the wizard file") { t in
    writeText(t + "/home/Library/Application Support/noitaforge/noita", t + "/game\n")
}
runCaseEnv("recorded game dir used when env unset", { _ in ["list"] }) { env, _ in
    env["NOITAFORGE_GAME_DIR"] = nil
}
editBoth("point the recorded file at a bogus dir") { t in
    writeText(t + "/home/Library/Application Support/noitaforge/noita", t + "/recorded-bogus\n")
}
runCaseEnv("env game dir beats the recorded file", { _ in ["list"] }) { env, t in
    env["NOITAFORGE_GAME_DIR"] = t + "/game"
}
runCaseEnv("NOITA_DIR fallback beats the recorded file", { _ in ["list"] }) { env, t in
    env["NOITAFORGE_GAME_DIR"] = nil
    env["NOITA_DIR"] = t + "/game"
}
editBoth("rewrite the recorded file with CR/LF junk inside the path") { t in
    writeText(t + "/home/Library/Application Support/noitaforge/noita", t + "/ga\rme\r\n\r\n")
}
runCaseEnv("recorded file: every CR/LF deleted (tr -d mirror)", { _ in ["list"] }) { env, _ in
    env["NOITAFORGE_GAME_DIR"] = nil
}

// MARK: - default paths (no env vars, no recorded file; HOME alone decides)

editBoth("plant a mod under the default HOME game/save/preset dirs, clear the recorded file") { t in
    try? fm.removeItem(atPath: t + "/home/Library/Application Support/noitaforge/noita")
    writeText(t + "/home/Library/Application Support/noitaforge/game/mods/DefaultMod/init.lua", "-- default\n")
    writeText(t + "/home/Library/Application Support/noitaforge/AppData/LocalLow/Nolla_Games_Noita/save00/mod_config.xml", modConfig("1"))
    writeText(t + "/home/Library/Application Support/noitaforge/mod-presets/defaultpreset", "DefaultMod: 1\n")
}
runCaseEnv("default game/save/preset dirs with no env and no recorded file", { _ in ["list"] }) { env, _ in
    env["NOITAFORGE_GAME_DIR"] = nil
    env["NOITAFORGE_SAVE"] = nil
    env["NOITAFORGE_PRESET_DIR"] = nil
}

// MARK: - verdict

print("mod_parity: \(passCount) passed, \(failCount) failed")
if failCount == 0 {
    try? fm.removeItem(atPath: baseRoot)
    exit(0)
}
print("fixtures kept for inspection: \(baseRoot)")
exit(1)
