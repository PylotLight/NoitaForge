// The game-independent half of the suite: save-side round-trips on a throwaway fixture tree.
// Native Swift version of the save-side selftest (tools/selftest.sh kept as fallback until the deletion tranche); replicates its
// fixtures, commands, checks, output lines, and exit code exactly.
import Foundation

var pass = 0
var fail = 0
func ok(_ msg: String) { print("PASS: \(msg)"); pass += 1 }
func bad(_ msg: String) { print("FAIL: \(msg)"); fail += 1 }

// ROOT resolution: source-file location first (#filePath), then argv0 (build/native/selftest), then cwd.
func findRoot() -> String {
    let fm = FileManager.default
    var candidates: [String] = []
    let src = #filePath
    let toolsDir = (src as NSString).deletingLastPathComponent
    candidates.append((toolsDir as NSString).deletingLastPathComponent)
    let argv0 = CommandLine.arguments[0]
    let exeDir = (argv0 as NSString).deletingLastPathComponent
    candidates.append((exeDir as NSString).deletingLastPathComponent)
    candidates.append((exeDir as NSString).deletingLastPathComponent)
    if exeDir.hasSuffix("native") {
        let two = ((exeDir as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent
        candidates.append(two)
    }
    candidates.append(fm.currentDirectoryPath)
    for c in candidates {
        let root = c.hasPrefix("/") ? c : fm.currentDirectoryPath + "/" + c
        if fm.fileExists(atPath: root + "/tools/selftest.swift") { return root }  // deletion tranche: native marker only
    }
    return fm.currentDirectoryPath
}

let ROOT = findRoot()
let fm = FileManager.default

// Fixture tree (mktemp -d "${TMPDIR:-/tmp}/noitaforge-selftest.XXXXXX" equivalent).
let tmpBase = ProcessInfo.processInfo.environment["TMPDIR"] ?? "/tmp"
let FIX = tmpBase + "/noitaforge-selftest." + String(UUID().uuidString.prefix(8))
try! fm.createDirectory(atPath: FIX, withIntermediateDirectories: true)
func cleanup() { try? fm.removeItem(atPath: FIX) }

let HOME_DIR = FIX + "/home"
let GAME_DIR = FIX + "/game"
let SAVE_DIR = FIX + "/save"
let PRESET_DIR = FIX + "/presets"
for d in [HOME_DIR, GAME_DIR + "/mods", SAVE_DIR + "/save_shared", SAVE_DIR + "/save00", SAVE_DIR + "/save01",
          FIX + "/src/AlphaMod", FIX + "/src/BetaMod"] {
    try! fm.createDirectory(atPath: d, withIntermediateDirectories: true)
}
try! "-- alpha\n".write(toFile: FIX + "/src/AlphaMod/init.lua", atomically: true, encoding: .utf8)
try! "-- beta\n".write(toFile: FIX + "/src/BetaMod/init.lua", atomically: true, encoding: .utf8)
// Two save slots exactly as the game writes them: one mod listed, flags differing per slot.
let modConfig0 = "<Mods>\n  <Mod enabled=\"1\" name=\"Alpha\" settings_fold_open=\"0\" workshop_item_id=\"0\" >\n  </Mod>\n</Mods>\n"
let modConfig1 = "<Mods>\n  <Mod enabled=\"0\" name=\"Alpha\" settings_fold_open=\"0\" workshop_item_id=\"0\" >\n  </Mod>\n</Mods>\n"
try! modConfig0.write(toFile: SAVE_DIR + "/save00/mod_config.xml", atomically: true, encoding: .utf8)
try! modConfig1.write(toFile: SAVE_DIR + "/save01/mod_config.xml", atomically: true, encoding: .utf8)
try! "<SaveSettings sandbox=\"0\" />\n".write(toFile: SAVE_DIR + "/save_shared/config.xml", atomically: true, encoding: .utf8)

let MC = ROOT + "/build/native/noitaforge-mod"
// Dispatcher: Swift (parity-proven vs the shell original; .sh fallback removed in the deletion tranche).
func runNF(_ args: [String], capture: Bool) -> (rc: Int32, out: String) {
    return run("/usr/bin/env", ["swift", ROOT + "/tools/noitaforge.swift"] + args, capture: capture)
}
let SNAPROOT = HOME_DIR + "/Library/Application Support/noitaforge/snapshots"
let BACKROOT = HOME_DIR + "/Library/Application Support/noitaforge/backups"

var childEnv = ProcessInfo.processInfo.environment
childEnv["HOME"] = HOME_DIR
childEnv["NOITAFORGE_GAME_DIR"] = GAME_DIR
childEnv["NOITAFORGE_SAVE"] = SAVE_DIR
childEnv["NOITAFORGE_PRESET_DIR"] = PRESET_DIR

@discardableResult
func run(_ exe: String, _ args: [String], capture: Bool) -> (rc: Int32, out: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exe)
    p.arguments = args
    p.environment = childEnv
    p.currentDirectoryURL = URL(fileURLWithPath: ROOT)
    if capture {
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        try! p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    try! p.run()
    p.waitUntilExit()
    return (p.terminationStatus, "")
}

func fileContains(_ path: String, _ needle: String) -> Bool {
    guard let s = try? String(contentsOfFile: path, encoding: .utf8) else { return false }
    return s.contains(needle)
}
func dirExists(_ p: String) -> Bool { (try? fm.attributesOfItem(atPath: p)) != nil && fm.fileExists(atPath: p) && (try? fm.attributesOfItem(atPath: p)[.type] as? FileAttributeType) == .typeDirectory }
func fileExists(_ p: String) -> Bool { fm.fileExists(atPath: p) }
func sortedPrefix(_ dir: String, _ prefix: String) -> [String] {
    let names = (try? fm.contentsOfDirectory(atPath: dir)) ?? []
    return names.filter { $0.hasPrefix(prefix) }.sorted().map { dir + "/" + $0 }
}
func trimmedNL(_ s: String) -> String { s.hasSuffix("\n") ? trimmedNL(String(s.dropLast())) : s }

// Build the mod CLI if missing via the native build driver gui verb
// (was: bash tools/build_setup_gui.sh; stdout discarded, stderr inherited).
if !fm.isExecutableFile(atPath: MC) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    p.arguments = ["swift", ROOT + "/tools/build.swift", "gui"]
    p.environment = childEnv
    p.currentDirectoryURL = URL(fileURLWithPath: ROOT)
    p.standardOutput = FileHandle.nullDevice
    try! p.run()
    p.waitUntilExit()
    // shell original has no set -e here: a failed build falls through to the checks below
}

// --- noitaforge-mod --------------------------------------------------------------------------------------------
if run(MC, ["install", FIX + "/src/AlphaMod", "Alpha"], capture: false).rc == 0,
   run(MC, ["install", FIX + "/src/BetaMod"], capture: false).rc == 0,
   dirExists(GAME_DIR + "/mods/Alpha"), dirExists(GAME_DIR + "/mods/BetaMod") {
    ok("noitaforge-mod install copies mod dirs (explicit name, and name-from-dir)")
} else {
    bad("noitaforge-mod install")
}

if run(MC, ["enable", "Alpha"], capture: false).rc == 0,
   fileContains(SAVE_DIR + "/save00/mod_config.xml", "enabled=\"1\" name=\"Alpha\""),
   fileContains(SAVE_DIR + "/save01/mod_config.xml", "enabled=\"1\" name=\"Alpha\"") {
    ok("noitaforge-mod enable flips the flag in every save slot (adds when absent)")
} else {
    bad("noitaforge-mod enable")
}

if run(MC, ["disable", "Alpha"], capture: false).rc == 0,
   fileContains(SAVE_DIR + "/save00/mod_config.xml", "enabled=\"0\" name=\"Alpha\""),
   fileContains(SAVE_DIR + "/save01/mod_config.xml", "enabled=\"0\" name=\"Alpha\""),
   !fileContains(SAVE_DIR + "/save00/mod_config.xml", "enabled=\"1\" name=\"Alpha\"") {
    ok("noitaforge-mod disable clears the flag everywhere")
} else {
    bad("noitaforge-mod disable")
}

if run(MC, ["enable", "Beta"], capture: false).rc == 0,
   run(MC, ["save-preset", "p1"], capture: false).rc == 0,
   fileExists(PRESET_DIR + "/p1") {
    ok("noitaforge-mod save-preset writes the on/off set")
} else {
    bad("noitaforge-mod save-preset")
}

// move the set away from the preset, then apply the preset back
if run(MC, ["enable", "Alpha"], capture: false).rc == 0,
   run(MC, ["disable", "Beta"], capture: false).rc == 0,
   fileContains(SAVE_DIR + "/save00/mod_config.xml", "enabled=\"1\" name=\"Alpha\""),
   run(MC, ["load-preset", "p1"], capture: false).rc == 0,
   fileContains(SAVE_DIR + "/save00/mod_config.xml", "enabled=\"0\" name=\"Alpha\""),
   fileContains(SAVE_DIR + "/save00/mod_config.xml", "enabled=\"1\" name=\"Beta\""),
   fileContains(SAVE_DIR + "/save01/mod_config.xml", "enabled=\"1\" name=\"Beta\"") {
    ok("noitaforge-mod load-preset restores the saved set in every slot")
} else {
    bad("noitaforge-mod load-preset")
}

let listed = run(MC, ["list"], capture: true).out
if let a = listed.range(of: "Alpha"), let b = listed.range(of: "Beta"), a.lowerBound < b.lowerBound {
    ok("noitaforge-mod list reports installed mods and per-slot flags")
} else {
    bad("noitaforge-mod list")
}

if run(MC, ["remove", "Alpha"], capture: false).rc == 0,
   !dirExists(GAME_DIR + "/mods/Alpha"),
   !fileContains(SAVE_DIR + "/save00/mod_config.xml", "name=\"Alpha\"") {
    ok("noitaforge-mod remove drops the dir and its entry in every save slot")
} else {
    bad("noitaforge-mod remove")
}

if run(MC, ["enable", "bad name!"], capture: false).rc == 0 {
    bad("noitaforge-mod accepts an invalid mod name")
} else {
    ok("noitaforge-mod rejects invalid mod names")
}

// --- snapshot (the native save manager through the dispatcher's legacy verb mapping) ------------------------
try! "original\n".write(toFile: SAVE_DIR + "/save00/marker.txt", atomically: true, encoding: .utf8)
if runNF(["snapshot", "save", "s1"], capture: false).rc == 0,
   fileExists(SNAPROOT + "/s1/save00/marker.txt") {
    ok("noitaforge.sh snapshot save captures the whole save dir")
} else {
    bad("noitaforge.sh snapshot save")
}

try! "changed\n".write(toFile: SAVE_DIR + "/save00/marker.txt", atomically: true, encoding: .utf8)
let restoreRc = runNF(["snapshot", "restore", "s1"], capture: false).rc
let markerNow = (try? String(contentsOfFile: SAVE_DIR + "/save00/marker.txt", encoding: .utf8)) ?? ""
if restoreRc == 0, markerNow == "original\n" {
    ok("noitaforge.sh snapshot restore brings the whole save back")
} else {
    bad("noitaforge.sh snapshot restore")
}
if !sortedPrefix(SNAPROOT, "pre-restore-all-").isEmpty {
    ok("the whole-save restore is snapshot-first (pre-restore-all backup kept)")
} else {
    bad("no pre-restore-all backup")
}

let sllist = runNF(["snapshot", "list"], capture: true).out
if sllist.contains("s1"),
   runNF(["snapshot", "delete", "s1"], capture: false).rc == 0,
   !dirExists(SNAPROOT + "/s1") {
    ok("noitaforge.sh snapshot list and delete round-trip")
} else {
    bad("noitaforge.sh snapshot list/delete")
}

// --- noitaforge.sh save (the dispatcher's save verb, offline) ------------------------------------------------
// save00 gets the structure the validator requires; the mod checks above only read mod_config.xml.
try! fm.createDirectory(atPath: SAVE_DIR + "/save00/world", withIntermediateDirectories: true)
try! fm.createDirectory(atPath: SAVE_DIR + "/save00/persistent/flags", withIntermediateDirectories: true)
try! "WORLDATA\n".write(toFile: SAVE_DIR + "/save00/world/area_-1.bin", atomically: true, encoding: .utf8)
try! "<player><id>1</id></player>\n".write(toFile: SAVE_DIR + "/save00/player.xml", atomically: true, encoding: .utf8)
try! "<world><seed>42</seed></world>\n".write(toFile: SAVE_DIR + "/save00/world_state.xml", atomically: true, encoding: .utf8)
fm.createFile(atPath: SAVE_DIR + "/save00/persistent/flags/placeholder", contents: nil)

let vRes = runNF(["save", "validate", "--slot", "save00"], capture: true)
if vRes.rc == 0 && vRes.out.contains("result: VALID") {
    ok("noitaforge.sh save validate --slot passes a complete slot")
} else {
    bad("noitaforge.sh save validate --slot (rc=\(vRes.rc))")
}

// save01 is deliberately incomplete, so the whole-root validate must fail it.
let ivRes = runNF(["save", "validate"], capture: true)
if ivRes.rc == 1 && ivRes.out.contains("result: INVALID") {
    ok("noitaforge.sh save validate flags the incomplete save01 (INVALID, exit 1)")
} else {
    bad("noitaforge.sh save validate INVALID path (rc=\(ivRes.rc))")
}

let lRes = runNF(["save", "list"], capture: true)
if lRes.rc == 0 && lRes.out.contains("save root:") {
    ok("noitaforge.sh save list shows the save root")
} else {
    bad("noitaforge.sh save list (rc=\(lRes.rc))")
}

if runNF(["save", "snapshot", "st-save"], capture: false).rc == 0,
   fileExists(SNAPROOT + "/st-save/save00/player.xml") {
    ok("noitaforge.sh save snapshot captures the save under the shared snapshots dir")
} else {
    bad("noitaforge.sh save snapshot")
}

try! "<player><id\n".write(toFile: SAVE_DIR + "/save00/player.xml", atomically: true, encoding: .utf8)
let restored1 = (try? String(contentsOfFile: SAVE_DIR + "/save00/player.xml", encoding: .utf8)) ?? ""
if runNF(["save", "restore", "--slot", "save00", "--from", "st-save"], capture: false).rc == 0,
   trimmedNL((try? String(contentsOfFile: SAVE_DIR + "/save00/player.xml", encoding: .utf8)) ?? restored1) == "<player><id>1</id></player>" {
    ok("noitaforge.sh save restore brings the slot back from the snapshot")
} else {
    bad("noitaforge.sh save restore")
}

let pre = sortedPrefix(SNAPROOT, "pre-restore-save00-").first ?? ""
if !pre.isEmpty && dirExists(pre + "/save00") {
    ok("the dispatcher's save restore is snapshot-first (pre-restore snapshot kept)")
} else {
    bad("no pre-restore snapshot from the dispatcher's save restore")
}

let bakRes = runNF(["save", "backup", "--slot", "save00"], capture: true)
let bak = sortedPrefix(BACKROOT, "save00-").last ?? ""
if bakRes.rc == 0 && !bak.isEmpty && fileExists(bak + "/noitaforge-backup-manifest.txt") {
    ok("noitaforge.sh save backup writes a sha256-manifested export")
} else {
    bad("noitaforge.sh save backup (rc=\(bakRes.rc))")
}

try! "<player><name>changed</name></player>\n".write(toFile: SAVE_DIR + "/save00/player.xml", atomically: true, encoding: .utf8)
let restored2 = (try? String(contentsOfFile: SAVE_DIR + "/save00/player.xml", encoding: .utf8)) ?? ""
let rbOK = !bak.isEmpty && runNF(["save", "restore-backup", "--slot", "save00", "--from", bak], capture: false).rc == 0
let restored2After = (try? String(contentsOfFile: SAVE_DIR + "/save00/player.xml", encoding: .utf8)) ?? restored2
if rbOK && trimmedNL(restored2After) == "<player><id>1</id></player>" {
    ok("noitaforge.sh save restore-backup restores from the verified backup")
} else {
    bad("noitaforge.sh save restore-backup")
}

if runNF(["save", "delete-snapshot", "st-save"], capture: false).rc == 0,
   !dirExists(SNAPROOT + "/st-save") {
    ok("noitaforge.sh save delete-snapshot removes the snapshot")
} else {
    bad("noitaforge.sh save delete-snapshot")
}

let usageRes = runNF(["save", "restore", "--slot", "save00"], capture: false)
if usageRes.rc == 2 {
    ok("noitaforge.sh save rejects a restore without --from (usage error, exit 2)")
} else {
    bad("save restore usage error (rc=\(usageRes.rc), want 2)")
}

// --- noitaforge.sh cloudfetch (the legacy fetch through the dispatcher, offline paths only) -------------------
let cfRes = runNF(["cloudfetch"], capture: true)
if cfRes.rc == 2 && cfRes.out.contains("noitaforge-cloudfetch") {
    ok("noitaforge.sh cloudfetch with no arguments prints usage (exit 2)")
} else {
    bad("noitaforge.sh cloudfetch usage (rc=\(cfRes.rc))")
}

// A fresh fake HOME holds no Steam userdata: the offline list must say so, cleanly.
let cfListRes = runNF(["cloudfetch", "list", "--offline"], capture: true)
if cfListRes.rc == 1 && cfListRes.out.contains("no local cloud cache") {
    ok("noitaforge.sh cloudfetch list --offline reports the missing local cache")
} else {
    bad("noitaforge.sh cloudfetch list --offline nocache (rc=\(cfListRes.rc))")
}

// A fixture cache VDF, as the Steam client writes it: two legacy names plus one nf-* name.
let vdf = "\"881100\"\n{\n    \"Nolla_Games_Noita/save00/player.xml\"\n    {\n        \"size\"      \"1234\"\n    }\n    \"Nolla_Games_Noita/save00/world_state.xml\"\n    {\n        \"size\"      \"567\"\n    }\n    \"nf-own-file\"\n    {\n        \"size\"      \"9\"\n    }\n}\n"
try! vdf.write(toFile: FIX + "/remotecache.vdf", atomically: true, encoding: .utf8)
let vdfRes = runNF(["cloudfetch", "list", "--vdf", FIX + "/remotecache.vdf", "--offline"], capture: true)
let vdfRes2 = runNF(["cloudfetch", "list", "--vdf", FIX + "/remotecache.vdf", "--offline", "--include-nf"], capture: true)
if vdfRes.rc == 0 && vdfRes.out.contains("Nolla_Games_Noita/save00/player.xml")
    && !vdfRes.out.contains("nf-own-file") && vdfRes2.out.contains("nf-own-file") {
    ok("noitaforge.sh cloudfetch list --offline reads the cache VDF (nf- names kept only with --include-nf)")
} else {
    bad("noitaforge.sh cloudfetch list --offline/--include-nf (rc=\(vdfRes.rc))")
}

let impRes = runNF(["cloudfetch", "import", "--from", FIX + "/no-such-tree"], capture: true)
if impRes.rc == 1 && impRes.out.contains("not a directory") {
    ok("noitaforge.sh cloudfetch import refuses a missing fetched tree")
} else {
    bad("noitaforge.sh cloudfetch import missing-tree (rc=\(impRes.rc))")
}

// --- the retirement (the whole-save script is gone; the native manager replaced it) ---------------------------
if !fm.fileExists(atPath: ROOT + "/tools/save-snapshot.sh") {
    ok("save-snapshot.sh is retired (the native save manager replaced it)")
} else {
    bad("save-snapshot.sh still exists")
}
// The selftest files themselves name the retired script (in this very check), so they
// are excluded by the same rule the shell original used (marker now lives in selftest.swift).
var refs: [String] = []
let toolsDir = ROOT + "/tools"
for name in ((try? fm.contentsOfDirectory(atPath: toolsDir)) ?? []).sorted() where name.hasSuffix(".sh") {
    if name == "selftest.sh" || name == "selftest.swift" { continue }
    if let s = try? String(contentsOfFile: toolsDir + "/" + name, encoding: .utf8), s.contains("save-snapshot") {
        refs.append(toolsDir + "/" + name)
    }
}
if refs.isEmpty {
    ok("no tool script references save-snapshot.sh anymore")
} else {
    bad("dangling save-snapshot.sh references: \(refs.joined(separator: "\n"))")
}

print("selftest: \(pass) passed, \(fail) failed")
cleanup()
exit(fail == 0 ? 0 : 1)
