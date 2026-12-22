// Full verification gate against a licensed install. Usage: tools/check.swift [seed]
// Native Swift migration of tools/check.sh (kept as fallback); replicates steps,
// build/check/*.log files, output lines, and exit codes exactly.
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
        if fm.fileExists(atPath: root + "/tools/check.sh") || fm.fileExists(atPath: root + "/tools/check.swift") { return root }
    }
    return fm.currentDirectoryPath
}

let ROOT = findRoot()
let HOME = baseEnv["HOME"] ?? ""

// env-contract resolution (repo root = pwd after cd-to-root).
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

var childEnv = baseEnv
childEnv["NOITAFORGE_GAME_DIR"] = GAME_DIR
childEnv["NOITAFORGE_SAVE"] = SAVE_DIR
childEnv["NOITAFORGE_ROOT"] = ROOT

let SEED = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : String(UInt32.random(in: 0..<32768))

if !fm.fileExists(atPath: GAME_DIR + "/noita.exe") {
    print("check: no game install at \(GAME_DIR)")
    print("check: run the app's setup (the e2e steam run) first; the suite builds against a real install")
    exit(1)
}
let LOG = ROOT + "/build/check"
try! fm.createDirectory(atPath: LOG, withIntermediateDirectories: true)

func runCapture(_ exe: String, _ args: [String], env: [String: String] = childEnv) -> (rc: Int32, out: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exe)
    p.arguments = args
    p.environment = env
    p.currentDirectoryURL = URL(fileURLWithPath: ROOT)
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    try! p.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
}

func runLogged(_ name: String, _ exe: String, _ args: [String], env: [String: String] = childEnv) -> Int32 {
    let logPath = LOG + "/\(name).log"
    fm.createFile(atPath: logPath, contents: nil)
    let handle = try! FileHandle(forWritingTo: URL(fileURLWithPath: logPath))
    defer { try? handle.close() }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exe)
    p.arguments = args
    p.environment = env
    p.currentDirectoryURL = URL(fileURLWithPath: ROOT)
    p.standardOutput = handle
    p.standardError = handle
    try! p.run()
    p.waitUntilExit()
    return p.terminationStatus
}

func appendLogged(_ name: String, _ exe: String, _ args: [String], env: [String: String] = childEnv) -> Int32 {
    let logPath = LOG + "/\(name).log"
    let handle = try! FileHandle(forWritingTo: URL(fileURLWithPath: logPath))
    handle.seekToEndOfFile()
    defer { try? handle.close() }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exe)
    p.arguments = args
    p.environment = env
    p.currentDirectoryURL = URL(fileURLWithPath: ROOT)
    p.standardOutput = handle
    p.standardError = handle
    try! p.run()
    p.waitUntilExit()
    return p.terminationStatus
}

func step(_ name: String, _ exe: String, _ args: [String]) {
    let rc = runLogged(name, exe, args)
    if rc != 0 {
        print("\(name): FAILED (exit \(rc)), see \(LOG)/\(name).log")
        exit(1)
    }
}

func logText(_ name: String) -> String {
    (try? String(contentsOfFile: LOG + "/\(name).log", encoding: .utf8)) ?? ""
}
func logLines(_ name: String) -> [String] {
    var ls = logText(name).components(separatedBy: "\n")
    if ls.last == "" { ls.removeLast() }
    return ls
}
func countOkLines(_ name: String) -> Int {
    logText(name).components(separatedBy: "\n").filter { $0.contains(" ok ") }.count
}

// Every engine-side step builds against a real install; say so plainly instead of letting the
// engine report a missing file as an unsupported build. (preflight above)
if !fm.isExecutableFile(atPath: ROOT + "/build/engine") {
    // cont85 census: build via Terra's build.swift engine verb (was build_engine.sh fallback).
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    p.arguments = ["swift", ROOT + "/tools/build.swift", "engine"]
    p.environment = childEnv
    p.currentDirectoryURL = URL(fileURLWithPath: ROOT)
    try! p.run()
    p.waitUntilExit()
}
let gb = runCapture(ROOT + "/build/engine", ["game-build"])
if gb.rc != 0 { exit(1) }
let GAME_BUILD = gb.out.trimmingCharacters(in: .whitespacesAndNewlines)
var BASELINE_FILE = ROOT + "/tools/lifted_baseline.txt"
if GAME_BUILD != "gog" { BASELINE_FILE = ROOT + "/tools/lifted_baseline.\(GAME_BUILD).txt" }
var status: Int32 = 0

// The game-independent half first: save-side round-trips (mod-cli, save manager) on fixtures.
step("selftest", "/usr/bin/env", ["swift", ROOT + "/tools/selftest.swift"])

// The reference lifter reads build/<module>/discover.pkl; regenerate when missing.
if !fm.fileExists(atPath: ROOT + "/build/noita/discover.pkl") {
    step("discover", "/usr/bin/env", ["uv", "run", "tools/discover.py", "noita"])
}

step("survey", "/usr/bin/env", ["uv", "run", "tools/survey.py"])
var lifted = ""
var total = ""
for line in logLines("survey") {
    if let r = line.range(of: "functions lifted ", options: .regularExpression) {
        _ = r
        // sed -E 's/^functions lifted ([0-9,]+)\/([0-9,]+).*/\1/'
        if line.hasPrefix("functions lifted ") {
            let rest = String(line.dropFirst("functions lifted ".count))
            let parts = rest.split(separator: "/", maxSplits: 1)
            if parts.count == 2 {
                lifted = parts[0].filter { $0 != "," }
                total = String(parts[1].prefix(while: { $0.isNumber || $0 == "," })).filter { $0 != "," }
            }
        }
        break
    }
}
let baselineStr = ((try? String(contentsOfFile: BASELINE_FILE, encoding: .utf8)) ?? "0").trimmingCharacters(in: .whitespacesAndNewlines)
let baseline = Int(baselineStr) ?? 0
if lifted.isEmpty {
    print("survey: could not parse lifted count")
    exit(1)
} else if Int(lifted) != nil && Int(lifted)! < baseline {
    print("survey: FAIL lifted \(lifted)/\(total), below baseline \(baseline)")
    status = 1
} else {
    if let l = Int(lifted), l > baseline {
        try! "\(lifted)\n".write(toFile: BASELINE_FILE, atomically: true, encoding: .utf8)
    }
    print("survey: ok lifted \(lifted)/\(total) (baseline \(baseline))")
}

step("build_all", ROOT + "/build/engine", ["build"])
print("build_all: ok \(logLines("build_all").first ?? "")")

for mode in ["default", "x87", "sse"] {
    let flag = mode == "default" ? [] : ["--\(mode)"]
    step("difftest_\(mode)", "/usr/bin/env", ["uv", "run", "tools/difftest.py", "--all", "--funcs", "1500", "--trials", "3", "--seed", SEED] + flag)
    let statsLine = logLines("difftest_\(mode)").first { $0.hasPrefix("{'pass_'") } ?? ""
    func dictVal(_ key: String) -> String {
        guard let r = statsLine.range(of: "'\(key)': ", options: .regularExpression),
              let r2 = statsLine[r.upperBound...].range(of: "[0-9]+", options: .regularExpression) else { return "" }
        return String(statsLine[r2])
    }
    let failStr = dictVal("fail")
    let nerrStr = dictVal("native_err")
    if statsLine.isEmpty || failStr != "0" || nerrStr != "0" {
        print("difftest \(mode) (seed \(SEED)): FAIL \(statsLine.isEmpty ? "no stats" : statsLine), see \(LOG)/difftest_\(mode).log")
        status = 1
    } else {
        print("difftest \(mode) (seed \(SEED)): ok \(statsLine)")
    }
}

func reportTail(_ name: String, _ exe: String, _ args: [String]) {
    let rc = runLogged(name, exe, args)
    if rc == 0 {
        print("\(name): ok \(logLines(name).last ?? "")")
    } else {
        print("\(name): FAIL, see \(LOG)/\(name).log")
        status = 1
    }
}
func reportCount(_ name: String, exe: String, args: [String], needle: String, noun: String = "checks", suffix: String = "") {
    let rc = runLogged(name, exe, args)
    if rc == 0 {
        print("\(name): ok \(logText(name).components(separatedBy: "\n").filter { $0.contains(needle) }.count) \(noun)\(suffix)")
    } else {
        print("\(name): FAIL, see \(LOG)/\(name).log")
        status = 1
    }
}

reportTail("x87regtest", "/usr/bin/env", ["uv", "run", "tools/insntest.py", "--x87reg", "--seed", SEED])
reportTail("atomictest", "/usr/bin/env", ["uv", "run", "tools/atomictest.py"])
reportCount("importtest", exe: "/usr/bin/env", args: ["uv", "run", "tools/importtest.py"], needle: " ok ")

// Data-driven clang build+run steps (compile output and run output share the step log).
struct ClangStep {
    var name: String
    var sources: [String]
    var extraFlags: [String] = []
    var frameworks: [String] = []
    var runArgs: [String] = []
    var extraSuffix: String = ""
}
func clangStep(_ s: ClangStep) {
    let outBin = ROOT + "/build/\(s.name)"
    let compileArgs = ["-O2", "-ffp-contract=off", "-fno-strict-aliasing", "-Wall", "-Wextra", "-Werror"]
        + s.extraFlags + s.sources
        + s.frameworks.flatMap { ["-framework", $0] }
        + ["-o", outBin]
    var okAll = runLogged(s.name, "/usr/bin/env", ["clang"] + compileArgs) == 0
    if okAll { okAll = appendLogged(s.name, outBin, s.runArgs) == 0 }
    if okAll {
        var suffix = s.extraSuffix
        if s.name == "luatest" {
            if let jit = logLines(s.name).first(where: { $0.hasPrefix("jit: ") && $0.dropFirst(5).first?.isNumber == true }) {
                suffix = "; \(jit)"
            } else {
                suffix = "; "
            }
        }
        print("\(s.name): ok \(countOkLines(s.name)) checks\(suffix)")
    } else {
        print("\(s.name): FAIL, see \(LOG)/\(s.name).log")
        status = 1
    }
}

clangStep(ClangStep(name: "hosttest", sources: ["-I", "runtime", "runtime/host_test.c", "runtime/rt.c"]))
clangStep(ClangStep(name: "crashtest", sources: ["-I", "runtime", "runtime/crash_test.c", "runtime/crash.c", "runtime/rt.c", "runtime/proc.c", "runtime/heap.c"]))
clangStep(ClangStep(name: "heaptest", sources: ["-pthread", "-I", "runtime", "runtime/heap_test.c", "runtime/rt.c", "runtime/heap.c", "runtime/proc.c"]))

// envtest needs build/noita/image.bin (difftest writes it) and build/gen_all/gl_gen.c; the
// launcher runtime list minus main.c/glmetal.m/gltrans.c (Metal pieces stay unlinked; symbols
// resolve through tools/gl_metal_stubs.c).
let hleList = runCapture(ROOT + "/build/engine", ["runtime-list"]).out
    .components(separatedBy: "\n")
    .filter { !$0.isEmpty && $0 != "main.c" && $0 != "glmetal.m" && $0 != "gltrans.c" }
    .map { "runtime/\($0)" }
clangStep(ClangStep(name: "envtest",
                    sources: ["-I", "runtime", "runtime/env_test.c", "runtime/rt.c"] + hleList + ["build/gen_all/gl_gen.c", "tools/gl_metal_stubs.c"],
                    frameworks: ["OpenGL", "AudioToolbox", "CoreAudio", "CoreFoundation"],
                    runArgs: ["build/noita/image.bin", GAME_DIR + "/msvcp120.dll"]))

reportCount("loadtest", exe: "/usr/bin/env", args: ["uv", "run", "tools/loadtest.py"], needle: " 0 differ", noun: "modules")
reportTail("undnametest", "/usr/bin/env", ["uv", "run", "tools/undnametest.py"])

func configWords(_ tool: String, _ flag: String) -> [String] {
    let out = runCapture("/usr/bin/env", [tool, flag]).out
    return out.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" }).map(String.init)
}
clangStep(ClangStep(name: "sdltest",
                    sources: ["-I", "runtime", "-I", "build/gen_all"] + configWords("sdl2-config", "--cflags")
                        + ["runtime/sdl_test.c", "runtime/rt.c", "runtime/heap.c", "runtime/hle.c", "runtime/sdl2.c", "runtime/sdl2_stdlib.c", "runtime/joblog.c", "runtime/sched.c", "runtime/proc.c", "runtime/engine_settings.c", "build/gen_all/sdl2_gen.c", "tools/gl_metal_stubs.c"]
                        + configWords("sdl2-config", "--libs"),
                    frameworks: ["OpenGL", "CoreVideo"]))
clangStep(ClangStep(name: "luatest",
                    sources: ["-fexceptions", "-I", "runtime", "-I", "third_party/luajit/src", "runtime/lua_test.c", "runtime/lua51.c", "runtime/devkit.c", "runtime/rt.c", "runtime/proc.c", "runtime/heap.c", "runtime/hle.c", "runtime/engine_settings.c", "build/luajit/src/libluajit.a"]))
clangStep(ClangStep(name: "gltest",
                    sources: ["-I", "runtime"] + configWords("sdl2-config", "--cflags")
                        + ["runtime/gl_test.c", "runtime/opengl32.c", "build/gen_all/gl_gen.c", "runtime/rt.c", "runtime/heap.c", "runtime/hle.c", "tools/gl_metal_stubs.c"]
                        + configWords("sdl2-config", "--libs"),
                    frameworks: ["OpenGL"]))
clangStep(ClangStep(name: "gltranstest",
                    sources: ["-I", "runtime", "runtime/gltrans_test.c", "runtime/gltrans.c"]))

// fmodtest needs the macOS FMOD Engine in build/fmod_api (the wizard's sound step; skipped without it).
if !fm.fileExists(atPath: ROOT + "/build/fmod_api/lib/libfmodstudio.dylib") {
    print("fmodtest: skipped (no build/fmod_api: run the setup wizard, sound step)")
} else {
    let fmodStep = ClangStep(name: "fmodtest",
                             sources: ["-DFMOD_REAL_HEADERS", "-I", "build/fmod_api/inc", "-I", "runtime", "runtime/fmod_test.c", "runtime/fmod.c", "runtime/fmod_native.c", "runtime/fmodbank.c", "runtime/fsb5.c", "runtime/stb_vorbis.c", "runtime/rt.c", "runtime/proc.c", "runtime/heap.c", "runtime/hle.c"])
    let rc0 = runLogged(fmodStep.name, "/usr/bin/env", ["clang"] + ["-O2", "-ffp-contract=off", "-fno-strict-aliasing", "-Wall", "-Wextra", "-Werror"] + fmodStep.sources + ["-o", ROOT + "/build/fmodtest"])
    var okAll = rc0 == 0
    if okAll { okAll = appendLogged(fmodStep.name, ROOT + "/build/fmodtest", []) == 0 }
    if okAll {
        let runtimeLine = logLines(fmodStep.name).first { $0.contains("FMOD runtime") }?.trimmingCharacters(in: CharacterSet(charactersIn: " ")) ?? ""
        print("fmodtest: ok \(countOkLines(fmodStep.name)) checks, \(runtimeLine)")
    } else {
        print("fmodtest: FAIL, see \(LOG)/fmodtest.log")
        status = 1
    }
}

// Launcher supervision: cap, TERM, a moment, KILL, reap (display-sleep stall discipline from shell).
do {
    var lenv = childEnv
    lenv["NOITAFORGE_CLICKS"] = "20:639,352;25:445,250;50:quit"
    let logPath = LOG + "/launcher.log"
    fm.createFile(atPath: logPath, contents: nil)
    let handle = try! FileHandle(forWritingTo: URL(fileURLWithPath: logPath))
    let p = Process()
    p.executableURL = URL(fileURLWithPath: ROOT + "/build/noitaforge")
    p.environment = lenv
    p.currentDirectoryURL = URL(fileURLWithPath: ROOT)
    p.standardOutput = handle
    p.standardError = handle
    try! p.run()
    let pid = p.processIdentifier
    func alive(_ q: Int32) -> Bool { kill(q, 0) == 0 }
    for _ in 0..<160 { if !alive(pid) { break }; Thread.sleep(forTimeInterval: 0.5) }
    kill(pid, SIGTERM)
    for _ in 0..<5 { if !alive(pid) { break }; Thread.sleep(forTimeInterval: 0.2) }
    kill(pid, SIGKILL)
    try? handle.close()
    p.waitUntilExit()
    let rc: Int32 = p.terminationReason == .uncaughtSignal ? 128 + p.terminationStatus : p.terminationStatus
    let lines = logText("launcher").components(separatedBy: "\n").filter { !$0.isEmpty }
    let stopLine = lines.first { $0.hasPrefix("unimplemented") || $0.hasPrefix("unimpl") || $0.hasPrefix("no function") || $0.hasPrefix("guest") } ?? (lines.last ?? "")
    print("launcher: exit \(rc), \(stopLine)")
    if logText("launcher").contains("[input] guest polled press") {
        print("launcher: ok scripted click delivered to the game loop")
    } else {
        print("launcher: FAIL no scripted click reached the game loop, see \(LOG)/launcher.log")
        status = 1
    }
}

// Bundle integrity: the shipped product runs no shell scripts.
let APP = ROOT + "/build/NoitaForge.app"
if dirIsDir(APP) {
    var bad = ""
    let macDir = APP + "/Contents/MacOS"
    let entries = ((try? fm.contentsOfDirectory(atPath: macDir)) ?? []).sorted()
    for b in entries {
        if b != "NoitaForge" && b != "Setup" { bad += " \(b)" }
        let f = runCapture("/usr/bin/file", [macDir + "/" + b]).out
        if !f.contains("Mach-O") { bad += " non-native:\(b)" }
    }
    for n in ["wizard", "Launcher", "innoextract", "libzstd.1.dylib"] {
        if !fm.fileExists(atPath: APP + "/Contents/Resources/pipeline/build/native/\(n)") { bad += " missing:\(n)" }
    }
    if !bad.isEmpty {
        print("bundle: FAIL (\(bad) )")
        status = 1
    } else {
        print("bundle: ok (native only: \(entries.map { $0 + " " }.joined()))")
        if fm.fileExists(atPath: ROOT + "/build/engine"),
           !filesEqual(ROOT + "/build/engine", APP + "/Contents/Resources/pipeline/build/engine") {
            print("bundle: WARNING the bundled engine differs from build/engine -- repack to sync")
        }
        let dr = runCapture("/usr/bin/diff", ["-rq", ROOT + "/runtime", APP + "/Contents/Resources/pipeline/runtime"])
        if dr.rc != 0 {
            print("bundle: WARNING the bundled runtime sources differ from runtime/ -- repack to sync")
        }
    }
}

exit(status)

func dirIsDir(_ p: String) -> Bool {
    var isDir: ObjCBool = false
    return fm.fileExists(atPath: p, isDirectory: &isDir) && isDir.boolValue
}
func filesEqual(_ a: String, _ b: String) -> Bool {
    guard let da = try? Data(contentsOf: URL(fileURLWithPath: a)),
          let db = try? Data(contentsOf: URL(fileURLWithPath: b)) else { return false }
    return da == db
}
