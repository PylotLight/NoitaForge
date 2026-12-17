// dev.swift: native replicas of the dev-harness shell scripts
// (doctor.sh, screenshot.sh, perfab.sh, ab_vsync.sh), queue item 7.
// Verbs (for the noitaforge.swift dispatcher wiring):
//   dev doctor                       (tools/doctor.sh)
//   dev screenshot [out.png] [delay] (tools/screenshot.sh)
//   dev perfab <A> <B> [N]           (tools/perfab.sh)
//   dev ab-vsync [scene:pairs ...]   (tools/ab_vsync.sh)
// Behavior, output text and exit codes replicate the shell scripts.
// Repo root resolution: the executable's ../../tools (build/native/dev
// layout), then cwd, then $NOITAFORGE_ROOT as a fallback.
// Run from the repo root like the scripts assume (they cd to the root).
import Foundation

let args = CommandLine.arguments
var env = ProcessInfo.processInfo.environment
let fm = FileManager.default

func resolveRoot() -> String {
    let exe = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
    let up2 = exe.deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().path
    if fm.fileExists(atPath: up2 + "/tools/dev.swift") { return up2 }
    let cwd = fm.currentDirectoryPath
    if fm.fileExists(atPath: cwd + "/tools/dev.swift") { return cwd }
    if let r = env["NOITAFORGE_ROOT"], !r.isEmpty { return r }
    return up2
}
let ROOT = resolveRoot()

// env resolution replicated from the former shell contract (precedence + relative-to-root),
// with a staleness guard: a recorded or env game dir that no longer exists on disk (the
// session-temp installs die between runs) falls through to the next candidate, ending at
// the Steam depot installs (wizard.swift's STEAM_DEPOT_DIRS pattern). If nothing exists,
// the old default is returned so downstream errors surface at the familiar path.
func resolvedGameDir() -> String {
    let home = env["HOME"] ?? ""
    func norm(_ d: String) -> String { d.hasPrefix("/") ? d : ROOT + "/" + d }
    var candidates: [String] = []
    for k in ["NOITAFORGE_GAME_DIR", "NOITA_DIR"] {
        if let v = env[k], !v.isEmpty { candidates.append(norm(v)) }
    }
    let recordedPath = home + "/Library/Application Support/noitaforge/noita"
    if let s = try? String(contentsOfFile: recordedPath, encoding: .utf8) {
        candidates.append(norm(String(String.UnicodeScalarView(s.unicodeScalars.filter { $0.value != 13 && $0.value != 10 }))))
    }
    let persist = home + "/Library/Application Support/noitaforge/game"
    candidates.append(persist)
    candidates.append(home + "/Library/Application Support/Steam/Steam.AppBundle/Steam/Contents/MacOS/steamapps/content/app_881100/depot_881101")
    candidates.append(home + "/Library/Application Support/Steam/steamapps/content/app_881100/depot_881101")
    for c in candidates where fm.fileExists(atPath: c) { return c }
    FileHandle.standardError.write(Data(("noitaforge: game dir candidates all missing (\(candidates.joined(separator: " | "))); using \(persist)\n").utf8))
    return persist
}
func resolvedSaveDir() -> String {
    var s = env["NOITAFORGE_SAVE"] ?? ""
    if s.isEmpty {
        s = (env["HOME"] ?? "") + "/Library/Application Support/noitaforge/AppData/LocalLow/Nolla_Games_Noita"
    }
    if !s.hasPrefix("/") { s = ROOT + "/" + s }
    return s
}
let GAME_DIR = resolvedGameDir()
let SAVE_DIR = resolvedSaveDir()
env["NOITAFORGE_GAME_DIR"] = GAME_DIR
env["NOITAFORGE_SAVE"] = SAVE_DIR
env["NOITAFORGE_ROOT"] = ROOT
for key in ["NOITAFORGE_GAME_DIR", "NOITAFORGE_SAVE", "NOITAFORGE_ROOT"] {
    setenv(key, env[key]!, 1)
}

struct ProcResult { var status: Int32; var out: String; var err: String }

func runProc(_ exe: String, _ args: [String], cwd: String? = nil,
             extraEnv: [String: String]? = nil, capture: Bool = true) -> ProcResult {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exe)
    p.arguments = args
    if let cwd { p.currentDirectoryURL = URL(fileURLWithPath: cwd) }
    if let extraEnv {
        var e = env
        for (k, v) in extraEnv { e[k] = v }
        p.environment = e
    }
    let outPipe = Pipe(), errPipe = Pipe()
    if capture {
        p.standardOutput = outPipe
        p.standardError = errPipe
    } else {
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
    }
    try! p.run()
    p.waitUntilExit()
    var o = "", e = ""
    if capture {
        o = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        e = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    }
    return ProcResult(status: p.terminationStatus, out: o, err: e)
}

func which(_ c: String) -> Bool {
    let path = env["PATH"] ?? "/usr/bin:/bin:/usr/local/bin"
    for dir in path.split(separator: ":") {
        let cand = String(dir) + "/" + c
        if fm.isExecutableFile(atPath: cand) { return true }
    }
    return false
}

func readText(_ path: String) -> String? {
    try? String(contentsOfFile: path, encoding: .utf8)
}
func writableLogHandle(_ path: String) -> FileHandle {
    if !fm.fileExists(atPath: path) { fm.createFile(atPath: path, contents: nil) }
    return try! FileHandle(forWritingTo: URL(fileURLWithPath: path))
}
func trimTrailingNewlines(_ s: String) -> String {
    var r = s
    while r.hasSuffix("\n") || r.hasSuffix("\r") { r.removeLast() }
    return r
}
func dateStamp() -> String {
    let f = DateFormatter()
    f.dateFormat = "yyyyMMdd-HHmmss"
    f.locale = Locale(identifier: "en_US_POSIX")
    return f.string(from: Date())
}
func shellDate() -> String {
    let f = DateFormatter()
    f.dateFormat = "EEE MMM d HH:mm:ss zzz yyyy"
    f.locale = Locale(identifier: "en_US_POSIX")
    return f.string(from: Date())
}

// MARK: - doctor (tools/doctor.sh)

func doctor() -> Int32 {
    var fail = false
    func ok(_ m: String) { print("  ok   \(m)") }
    func warn(_ m: String) { print("  warn \(m)") }
    func bad(_ m: String) { print("  FAIL \(m)"); fail = true }

    print("dependencies")
    for c in ["clang", "uv", "sdl2-config"] {
        if which(c) { ok(c) } else { bad("\(c) missing (brew install sdl2 uv; xcode-select --install)") }
    }

    print("game install")
    let exePath = GAME_DIR + "/noita.exe"
    if fm.fileExists(atPath: exePath) {
        ok("NOITAFORGE_GAME_DIR=\(GAME_DIR)")
        var build = ""
        let engineBin = ROOT + "/build/engine"
        if fm.isExecutableFile(atPath: engineBin) {
            let r = runProc(engineBin, ["game-build"], cwd: ROOT)
            if r.status == 0 { build = trimTrailingNewlines(r.out) }
        } else {
            let py = "import sys; sys.path.insert(0, \"tools\"); import pe; print(pe.game_build())"
            let uv = which("uv") ? (env["PATH"] ?? "").split(separator: ":").map { String($0) + "/uv" }.first { fm.isExecutableFile(atPath: $0) } ?? "/usr/bin/uv" : "/usr/bin/uv"
            let r = runProc(uv, ["run", "python", "-c", py], cwd: ROOT)
            if r.status == 0 { build = trimTrailingNewlines(r.out) }
        }
        switch build {
        case "gog", "steam":
            ok("noita.exe sha matches the pinned \(build) build (Jan 25 2025)")
        case "":
            bad("noita.exe sha is not a supported build (engine's BUILDS table); see README Install")
        default:
            bad("game-build detection failed: \(build)")
        }
        if fm.fileExists(atPath: GAME_DIR + "/data/data.wak") {
            ok("data/data.wak present")
        } else {
            bad("data/data.wak missing (incomplete install)")
        }
    } else {
        let shown = GAME_DIR
        bad("no game install at NOITAFORGE_GAME_DIR=\(shown)/noita.exe (see README Install)")
    }

    print("saves and config")
    let configPath = SAVE_DIR + "/save_shared/config.xml"
    if fm.fileExists(atPath: configPath) {
        ok("save dir: \(SAVE_DIR)")
        let cfg = readText(configPath) ?? ""
        if cfg.contains("mods_disclaimer_accepted=\"1\"") {
            ok("mod disclaimer accepted")
        } else {
            warn("mod disclaimer not accepted (mods may not load until the game shows it once)")
        }
    } else {
        warn("no save dir yet at \(SAVE_DIR) (run the game once)")
    }

    print("app and build")
    let appBin = (env["HOME"] ?? "") + "/Applications/Noita.app/Contents/MacOS/Noita"
    if fm.isExecutableFile(atPath: appBin) {
        ok("packaged app: ~/Applications/Noita.app")
    } else {
        warn("no packaged app (noitaforge.swift app); menu-bar handle and launch-log rotation need it")
    }
    let builtBin = ROOT + "/build/noitaforge"
    if fm.isExecutableFile(atPath: builtBin) {
        var newer: String? = nil
        let binMtime = (try? fm.attributesOfItem(atPath: builtBin)[.modificationDate]) as? Date
        if let enumerator = fm.enumerator(atPath: ROOT + "/runtime") {
            for case let f as String in enumerator {
                if !f.hasSuffix(".c") { continue }
                let full = ROOT + "/runtime/" + f
                let mt = (try? fm.attributesOfItem(atPath: full)[.modificationDate]) as? Date
                if let mt, let binMtime, mt > binMtime { newer = f; break }
            }
        }
        if let newer {
            warn("build/noitaforge is stale (\(newer) is newer); run noitaforge.swift build")
        } else {
            ok("build/noitaforge is newer than every runtime/*.c")
        }
    } else {
        warn("no build/noitaforge yet (noitaforge.swift build)")
    }

    print("profiles")
    var n = 0
    if let entries = try? fm.contentsOfDirectory(atPath: ROOT + "/tools/test-profiles") {
        n = entries.filter { !$0.contains("README") }.count
    }
    if n >= 4 {
        ok("\(n) test profiles (base windowed borderless lowres uncapped)")
    } else {
        warn("test-profiles incomplete")
    }

    print()
    print(fail ? "doctor: failures above block the toolset that needs them" : "doctor: ok (warnings above are advisory)")
    return fail ? 1 : 0
}

// MARK: - screenshot (tools/screenshot.sh)

func screenshot(_ args: [String]) -> Int32 {
    let out = args.count > 0 ? args[0] : "build/window.png"
    let delayStr = args.count > 1 ? args[1] : "0.3"
    let delay = Double(delayStr) ?? 0.0
    let buildDir = ROOT + "/build"
    try? fm.createDirectory(atPath: buildDir, withIntermediateDirectories: true)

    let clangRes = runProc("/usr/bin/clang",
        ["-O2", ROOT + "/tools/winlist.c", "-framework", "CoreGraphics",
         "-framework", "CoreFoundation", "-o", buildDir + "/winlist"], cwd: ROOT)
    if clangRes.status != 0 {
        FileHandle.standardError.write(Data(clangRes.err.utf8))
        return 1
    }

    let logHandle = writableLogHandle(buildDir + "/screenshot.log")
    let child = Process()
    // Launch via sh -c exec like the shell background job: a missing
    // launcher then fails inside the child (message in the log, pid dead)
    // instead of throwing here — same loop-break path as the script.
    child.executableURL = URL(fileURLWithPath: "/bin/sh")
    child.arguments = ["-c", "exec build/noitaforge"]
    child.standardOutput = logHandle
    child.standardError = logHandle
    child.currentDirectoryURL = URL(fileURLWithPath: ROOT)
    try! child.run()
    let pid = child.processIdentifier

    func stop() {
        child.terminate()
        for _ in 0..<5 {
            if !child.isRunning { break }
            Thread.sleep(forTimeInterval: 0.2)
        }
        if child.isRunning { Darwin.kill(pid, SIGKILL) }
        child.waitUntilExit()
        try? logHandle.close()
    }

    let winlistLog = buildDir + "/screenshot-winlist.log"
    fm.createFile(atPath: winlistLog, contents: nil)
    var win = ""
    for _ in 0..<1000 {
        let r = runProc(buildDir + "/winlist", [String(pid)], cwd: ROOT)
        let raw = trimTrailingNewlines(r.out)
        if let h = try? FileHandle(forWritingTo: URL(fileURLWithPath: winlistLog)) {
            h.seekToEndOfFile()
            try? h.write(contentsOf: Data((raw + "\n").utf8))
            try? h.close()
        }
        var best = 0.0
        var sel = ""
        for line in raw.split(separator: "\n") {
            let fields = line.split(separator: " ").map(String.init)
            guard fields.count >= 2 else { continue }
            let wh = fields[1].split(separator: "x")
            if wh.count == 2, let w = Double(wh[0]), let h = Double(wh[1]) {
                let a = w * h
                if a > best { best = a; sel = fields[0] + " " + fields[1] }
            }
        }
        win = best > 0 ? sel : ""
        if !win.isEmpty { break }
        if child.isRunning {
            Thread.sleep(forTimeInterval: 0.02)
            continue
        }
        break
    }
    if win.isEmpty {
        print("no window for pid \(pid) (launcher log: build/screenshot.log, winlist log: build/screenshot-winlist.log)")
        stop()
        return 1
    }
    Thread.sleep(forTimeInterval: delay)
    let winId = win.split(separator: " ").first.map(String.init) ?? win
    let cap = runProc("/usr/sbin/screencapture", ["-x", "-o", "-l", winId, out], cwd: ROOT)
    stop()
    if cap.status != 0 { return cap.status }
    print("window \(win): saved \(out)")
    return 0
}

// MARK: - perfab (tools/perfab.sh)

func perfabUsage() -> String {
    """
    # A/B benchmark of two noitaforge binaries over interleaved perfbench runs.
    Usage: dev perfab <A> <B> [N]
    (env resolution is native: NOITAFORGE_GAME_DIR / recorded pointer / default)
    A and B must be executable binaries.
    """
}

func perfabImpl(_ args: [String], emit: (String) -> Void, sceneOverride: String?) -> Int32 {
    func say(_ s: String) { emit(s.hasSuffix("\n") ? s : s + "\n") }
    guard args.count >= 2 else {
        say(perfabUsage())
        return 2
    }
    let A = args[0], B = args[1], N = args.count > 2 ? (Int(args[2]) ?? 3) : 3
    for b in [A, B] {
        let p = b.hasPrefix("/") ? b : ROOT + "/" + b
        _ = p
        if !fm.isExecutableFile(atPath: b.hasPrefix("/") ? b : ROOT + "/" + b) {
            // shell checks relative to repo root (it cd'd there); cwd is ROOT here
            if !fm.isExecutableFile(atPath: b) {
                say("not an executable: \(b)")
                return 1
            }
        }
    }
    let scene = sceneOverride ?? env["SCENE"] ?? "flood"
    let uncapped = (env["UNCAPPED"] ?? "").isEmpty ? "" : " uncapped"
    let outRel = "build/perfab/" + dateStamp()
    let outDir = ROOT + "/" + outRel
    try! fm.createDirectory(atPath: outDir, withIntermediateDirectories: true)
    say("A=\(A) B=\(B) n=\(N) scene=\(scene)\(uncapped) -> \(outRel)")

    func awkFields(_ line: String) -> [String] {
        line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
    }
    func runSide(_ side: String, _ bin: String, _ idx: Int) -> Bool {
        let fRel = "\(outRel)/\(side)_\(idx).txt"
        let fAbs = ROOT + "/" + fRel
        for tryNum in 1...2 {
            let st = perfbenchRunInternal(target: "noitaforge", outfile: fRel,
                                          binOverride: bin, sceneOverride: scene,
                                          quiet: true, emit: { _ in })
            let content = readText(fAbs) ?? ""
            if st == 0 && content.contains("work_ms") {
                // awk '/^PERFBENCH frame_ms/{exit !($10 < 1000)}'
                var firstFrame: String? = nil
                var valid = true
                for line in content.split(separator: "\n") {
                    if line.hasPrefix("PERFBENCH frame_ms") {
                        let fields = awkFields(String(line))
                        let v = fields.count >= 10 ? fields[9] : ""
                        if firstFrame == nil { firstFrame = v }
                        valid = (Double(v) ?? 0) < 1000
                        break
                    }
                }
                if valid {
                    let framesSrc = GAME_DIR + "/perfbench_frames.txt"
                    if fm.fileExists(atPath: framesSrc) {
                        _ = try? fm.copyItem(atPath: framesSrc,
                                             toPath: "\(outDir)/\(side)_\(idx).frames")
                    }
                    var msg = ""
                    for line in content.split(separator: "\n") {
                        let s = String(line)
                        let fields = awkFields(s)
                        func field(_ n: Int) -> String { fields.count >= n ? fields[n - 1] : "" }
                        if s.contains(" fps ") { msg += "\(field(7)) fps" }
                        if s.contains(" work_ms ") { msg += ", work \(field(4)) ms" }
                        if s.contains(" cpu_ms ") { msg += ", cpu \(field(4)) ms" }
                    }
                    say("\(side) \(idx): \(msg)")
                    return true
                }
                let allFrames = content.split(separator: "\n").compactMap { line -> String? in
                    guard line.hasPrefix("PERFBENCH frame_ms") else { return nil }
                    let f = awkFields(String(line))
                    return f.count >= 10 ? f[9] : ""
                }.joined(separator: "\n")
                say("\(side) \(idx): stalled (max frame \(allFrames) ms), retrying")
            } else {
                say("\(side) \(idx): failed (try \(tryNum))")
            }
        }
        say("giving up")
        return false
    }

    for idx in 1...max(N, 0) {
        if idx % 2 == 1 {
            if !runSide("A", A, idx) { return 1 }
            if !runSide("B", B, idx) { return 1 }
        } else {
            if !runSide("B", B, idx) { return 1 }
            if !runSide("A", A, idx) { return 1 }
        }
    }

    func fieldValues(_ side: String, _ key: String, _ fieldNum: Int) -> [Double] {
        let names = (try? fm.contentsOfDirectory(atPath: outDir)) ?? []
        let files = names.filter { $0.hasPrefix(side + "_") && $0.hasSuffix(".txt") }.sorted()
        var vals: [Double] = []
        for name in files {
            let content = readText(outDir + "/" + name) ?? ""
            for line in content.split(separator: "\n") {
                let fields = awkFields(String(line))
                if fields.count >= 2 && fields[1] == key {
                    vals.append(fields.count >= fieldNum ? (Double(fields[fieldNum - 1]) ?? 0) : 0)
                }
            }
        }
        return vals
    }
    func stats(_ vals: [Double]) -> (String, String, String) {
        let v = vals.sorted()
        guard !v.isEmpty else { return ("0.00", "0.00", "0.00") }
        let n = v.count
        let med = n % 2 == 1 ? v[(n + 1) / 2 - 1] : (v[n / 2 - 1] + v[n / 2]) / 2
        func fmt(_ x: Double) -> String { String(format: "%.2f", x) }
        return (fmt(med), fmt(v.first!), fmt(v.last!))
    }
    // printf %-10s/%24s/%8s replicated manually (String(format: %s with
    // Swift strings crashes; numeric %+.1f via String(format:) is safe).
    func padR(_ s: String, _ w: Int) -> String { s.count >= w ? s : s + String(repeating: " ", count: w - s.count) }
    func padL(_ s: String, _ w: Int) -> String { s.count >= w ? s : String(repeating: " ", count: w - s.count) + s }
    var summary = ""
    let header = padR("", 10) + " " + padL("A median (min-max)", 24) + " " + padL("B median (min-max)", 24) + " " + padL("B vs A", 8) + "\n"
    let metrics: [(String, String, Int)] = [
        ("fps", "frames", 7), ("work_ms", "work_ms", 4), ("work_p95", "work_ms", 6),
        ("cpu_ms", "cpu_ms", 4), ("cpu_p95", "cpu_ms", 6),
    ]
    for (label, key, fld) in metrics {
        let (am, alo, ahi) = stats(fieldValues("A", key, fld))
        let (bm, blo, bhi) = stats(fieldValues("B", key, fld))
        let a = Double(am) ?? 0, b = Double(bm) ?? 0
        let pct = a != 0 ? (b - a) / a * 100 : 0.0
        summary += padR(label, 10) + " " + padL(am, 8) + " (" + padL(alo, 6) + "-" + padL(ahi, 6) + ") "
            + padL(bm, 8) + " (" + padL(blo, 6) + "-" + padL(bhi, 6) + ") "
            + String(format: "%+7.1f", pct) + "%\n"
    }
    // shell: header printf goes to stdout only; rows loop is tee'd to summary.txt
    emit(header + summary)
    try? summary.write(toFile: outDir + "/summary.txt", atomically: true, encoding: .utf8)
    return 0
}

func perfab(_ args: [String]) -> Int32 {
    perfabImpl(args, emit: { print($0, terminator: "") }, sceneOverride: nil)
}

// MARK: - ab-vsync (tools/ab_vsync.sh)

func abVsync(_ args: [String]) -> Int32 {
    let specsStr = args.isEmpty ? "heavy:2 jungle:2" : args.joined(separator: " ")
    let gate = env["GATE"] ?? "1"
    let gateLoad = Int(env["GATE_LOAD"] ?? "3") ?? 3
    let gateWait = Int(env["GATE_WAIT"] ?? "45") ?? 45
    let notify = env["NOTIFY"] ?? "1"

    func notice(_ title: String, _ body: String) {
        if notify != "1" { return }
        _ = runProc("/usr/bin/osascript",
                    ["-e", "display notification \"\(body)\" with title \"\(title)\" sound name \"Glass\""],
                    capture: false)
        _ = runProc("/usr/bin/say", [body], capture: false)
    }

    let buildDir = ROOT + "/build"
    try? fm.createDirectory(atPath: buildDir, withIntermediateDirectories: true)
    for s in ["late", "sdl"] {
        let f = buildDir + "/ab_" + s
        if fm.isExecutableFile(atPath: f) { continue }
        let content = "#!/bin/bash\nexec env NOITAFORGE_VSYNC=\(s) \"\(ROOT)/build/noitaforge\" \"$@\"\n"
        try! content.write(toFile: f, atomically: true, encoding: .utf8)
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: f)
    }

    let logRel = "build/ab_vsync_" + dateStamp() + ".log"
    let logAbs = ROOT + "/" + logRel
    fm.createFile(atPath: logAbs, contents: nil)
    func logAppend(_ s: String) {
        if let h = try? FileHandle(forWritingTo: URL(fileURLWithPath: logAbs)) {
            h.seekToEndOfFile()
            try? h.write(contentsOf: Data(s.utf8))
            try? h.close()
        }
    }

    if gate == "1" {
        var tries = 0
        let maxTries = gateWait * 3
        while true {
            let r = runProc("/usr/sbin/sysctl", ["-n", "vm.loadavg"])
            let first = r.out.split(separator: " ").first.map(String.init) ?? "0"
            let load = Int(Double(first) ?? 0)
            if load < gateLoad { break }
            if tries >= maxTries {
                let msg = "gate: load \(load) still >= \(gateLoad) after \(gateWait) min, giving up\n"
                print(msg, terminator: "")
                logAppend(msg)
                notice("noitaforge A/B", "Machine still busy, A/B not run.")
                return 1
            }
            tries += 1
            Thread.sleep(forTimeInterval: 20)
        }
    }

    let busyUntil = DateFormatter()
    busyUntil.dateFormat = "HH:mm"
    busyUntil.locale = Locale(identifier: "en_US_POSIX")
    let until = busyUntil.string(from: Date().addingTimeInterval(15 * 60))
    notice("noitaforge A/B", "Starting; machine busy until about \(until). Log \(logRel)")

    logAppend("== vsync A/B: A=sdl B=late, specs: \(specsStr); started \(shellDate()) ==\n")
    for spec in specsStr.split(separator: " ") {
        let scene = spec.split(separator: ":").first.map(String.init) ?? String(spec)
        let n = spec.split(separator: ":").last.map(String.init) ?? String(spec)
        logAppend("-- scene \(scene), n=\(n) ABBA pairs (A=sdl B=late) --\n")
        var chunk = ""
        let st = perfabImpl(["build/ab_sdl", "build/ab_late", n],
                            emit: { chunk += $0 }, sceneOverride: scene)
        logAppend(chunk)
        if st != 0 {
            // shell block was redirected under set -e: aborts without cat/notice
            return st
        }
    }
    logAppend("finished \(shellDate())\n")
    print(readText(logAbs) ?? "", terminator: "")
    notice("noitaforge A/B done", "Results in \(logRel)")
    return 0
}

// MARK: - profile loader (tools/noitaforge_profile.sh)

struct ProfileVars { var order: [(String, String)] = [] }

func profilesDir() -> String { ROOT + "/tools/test-profiles" }

func parseProfileFile(_ path: String) -> ProfileVars {
    var out = ProfileVars()
    guard let content = readText(path) else { return out }
    for rawLine in content.split(separator: "\n", omittingEmptySubsequences: false) {
        var line = String(rawLine).trimmingCharacters(in: .whitespaces)
        if line.hasPrefix("export ") { line = String(line.dropFirst(7)).trimmingCharacters(in: .whitespaces) }
        guard let eq = line.firstIndex(of: "=") else { continue }
        let key = String(line[line.startIndex..<eq]).trimmingCharacters(in: .whitespaces)
        guard !key.isEmpty, key.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) else { continue }
        var val = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
        if let hash = val.range(of: " #") { val = String(val[val.startIndex..<hash.lowerBound]) }
        val = val.trimmingCharacters(in: .whitespaces)
        if val.count >= 2, val.hasPrefix("\""), val.hasSuffix("\"") {
            val = String(val.dropFirst().dropLast())
        }
        out.order.append((key, val))
    }
    return out
}

/// Replicates sourcing noitaforge_profile.sh validation: exits 2 with the
/// shell loader's stderr messages on unknown profile. Returns (vars, dir).
func loadProfileOrExit(_ name: String) -> (ProfileVars, String) {
    let dir = profilesDir()
    let file = dir + "/" + name
    if !fm.fileExists(atPath: file) {
        FileHandle.standardError.write(Data("noitaforge_profile: unknown profile '\(name)'\n".utf8))
        FileHandle.standardError.write(Data("Available profiles:\n".utf8))
        let entries = (try? fm.contentsOfDirectory(atPath: dir)) ?? []
        for f in entries.sorted() where fm.fileExists(atPath: dir + "/" + f) {
            FileHandle.standardError.write(Data("\(f)\n".utf8))
        }
        exit(2)
    }
    return (parseProfileFile(file), dir)
}

func profileDict(_ vars: ProfileVars) -> [String: String] {
    var d: [String: String] = [:]
    for (k, v) in vars.order { d[k] = v }
    return d
}

/// sedReplace: first match per line (BSD sed without `g`), literal replacement.
func sedReplace(_ content: String, _ pattern: String, _ repl: String) -> String {
    guard let re = try? NSRegularExpression(pattern: pattern) else { return content }
    return content.split(separator: "\n", omittingEmptySubsequences: false).map { line0 in
        let s = String(line0)
        let r = NSRange(s.startIndex..., in: s)
        guard let m = re.firstMatch(in: s, range: r),
              let range = Range(m.range, in: s) else { return s }
        return s.replacingCharacters(in: range, with: repl)
    }.joined(separator: "\n")
}
func grepFirst(_ content: String, _ pattern: String) -> String {
    guard let re = try? NSRegularExpression(pattern: pattern) else { return "" }
    let r = NSRange(content.startIndex..., in: content)
    guard let m = re.firstMatch(in: content, range: r),
          let range = Range(m.range, in: content) else { return "" }
    return String(content[range])
}
func applyTestProfile(_ cfgPath: String, _ vars: ProfileVars) -> Bool {
    guard let orig = readText(cfgPath), !cfgPath.isEmpty else { return false }
    let d = profileDict(vars)
    var c = orig
    func numReplace(_ key: String, _ attr: String) {
        let v = d[key] ?? "0"
        if v != "0" {
            c = sedReplace(c, " \(attr)=\"[0-9]+\"", " \(attr)=\"\(v)\"")
        }
    }
    numReplace("NOITAFORGE_TEST_WIDTH", "window_w")
    numReplace("NOITAFORGE_TEST_HEIGHT", "window_h")
    numReplace("NOITAFORGE_TEST_INTERNAL_W", "internal_size_w")
    numReplace("NOITAFORGE_TEST_INTERNAL_H", "internal_size_h")
    switch d["NOITAFORGE_TEST_MODE"] ?? "fullscreen" {
    case "fullscreen":
        c = sedReplace(c, " fullscreen=\"[01]\"", " fullscreen=\"1\"")
    case "windowed", "borderless":
        c = sedReplace(c, " fullscreen=\"[01]\"", " fullscreen=\"0\"")
    default: break
    }
    if let v = d["NOITAFORGE_TEST_FRAMERATE"], !v.isEmpty {
        c = sedReplace(c, " framerate=\"[0-9]+\"", " framerate=\"\(v)\"")
    }
    if let v = d["NOITAFORGE_TEST_VSYNC"], !v.isEmpty {
        c = sedReplace(c, " vsync=\"[0-9]+\"", " vsync=\"\(v)\"")
    }
    try? c.write(toFile: cfgPath, atomically: true, encoding: .utf8)
    return true
}

func profileVerb(_ args: [String]) -> Int32 {
    let name = args.first ?? env["PROFILE"] ?? "base"
    let (vars, dir) = loadProfileOrExit(name)
    for (k, v) in vars.order { print("\(k)=\(v)") }
    print("NOITAFORGE_PROFILES_DIR=\(dir)")
    return 0
}

// MARK: - perfbench

func perfbenchUsageLines() -> String {
    """
    # 1800-frame benchmark scene (SCENE=jungle default), writes the fps summary to <game dir>/perfbench.txt.
    # Jungle is CPU-bound (frame time moves with the work), which makes it the resolving scene for A/B
    # benches; flood pins at display pace and only shows vsync-breaking changes. Menu-idle stays the
    # sanity scene. Jungle's per-session noise is wide (~15% cpu), so A/B cells need repeat sessions.
    Usage: dev perfbench <install|remove|run> <target> [out]
    (env + profile resolution is native; see `dev profile`)

    APP="$HOME/Applications/Noita_noitaforge.app"
    WINE_PREFIX="$APP/Contents/SharedSupport/prefix"
    ARGS=(-no_logo_splashes -gamemode 0)
    dirs() {
        case "$1" in
        noitaforge) GAME="$NOITAFORGE_GAME_DIR" SAVE="$NOITAFORGE_SAVE" ;;
        wine) GAME="$WINE_PREFIX/drive_c/GOG Games/Noita"
              SAVE="$WINE_PREFIX/drive_c/users/Sikarugir/AppData/LocalLow/Nolla_Games_Noita" ;;
        *) echo "noitaforge or wine"; exit 2 ;;
        esac
    }
    """
}

func perfbenchDirs(_ target: String) -> (game: String, save: String)? {
    let home = env["HOME"] ?? ""
    let appDir = home + "/Applications/Noita_noitaforge.app"
    let winePrefix = appDir + "/Contents/SharedSupport/prefix"
    switch target {
    case "noitaforge": return (GAME_DIR, SAVE_DIR)
    case "wine": return (winePrefix + "/drive_c/GOG Games/Noita",
                         winePrefix + "/drive_c/users/Sikarugir/AppData/LocalLow/Nolla_Games_Noita")
    default:
        print("noitaforge or wine")
        return nil
    }
}
func perfbenchSetMod(_ gameSave: String, _ on: Bool, quiet: Bool, name: String = "perfbench") -> Bool {
    let cfg = gameSave + "/save00/mod_config.xml"
    guard fm.fileExists(atPath: cfg) else {
        if !quiet { print("no \(cfg) (run the game once first)") }
        return false
    }
    var c = readText(cfg) ?? ""
    if c.contains("name=\"\(name)\"") {
        c = sedReplace(c, "<Mod enabled=\"[01]\" name=\"\(name)\"",
                       "<Mod enabled=\"\(on ? 1 : 0)\" name=\"\(name)\"")
    } else if on {
        let block = "  <Mod enabled=\"1\" name=\"\(name)\" settings_fold_open=\"0\" workshop_item_id=\"0\" >\n  </Mod>\n</Mods>"
        c = c.replacingOccurrences(of: "</Mods>", with: block)
    }
    try? c.write(toFile: cfg, atomically: true, encoding: .utf8)
    return true
}
func perfbenchSedFile(_ path: String, _ pattern: String, _ repl: String) -> Bool {
    guard let c = readText(path) else { return false }
    let nc = sedReplace(c, pattern, repl)
    try? nc.write(toFile: path, atomically: true, encoding: .utf8)
    return true
}

/// Internal perfbench `run` (same logic as the perfbench verb's run case,
/// which is kept verbatim for the verb path). `quiet` suppresses the
/// summary output entirely (perfab redirects it to /dev/null in shell);
/// otherwise `emit` receives the full stripped summary text (with
/// trailing newline handling by the caller). binOverride/sceneOverride
/// match the env knobs the shell composition used (NOITAFORGE_BIN,
/// SCENE= per ab-vsync scene).
func perfbenchRunInternal(target: String, outfile: String?, binOverride: String?,
                          sceneOverride: String?, quiet: Bool,
                          emit: (String) -> Void) -> Int32 {
    let home = env["HOME"] ?? ""
    let appDir = home + "/Applications/Noita_noitaforge.app"
    let winePrefix = appDir + "/Contents/SharedSupport/prefix"
    let profName = env["PROFILE"] ?? "base"
    let (profVars, _) = loadProfileOrExit(profName)
    func say(_ s: String) { if !quiet { emit(s.hasSuffix("\n") ? s : s + "\n") } }
    guard let (game, save) = perfbenchDirs(target) else { return 2 }
    if !fm.fileExists(atPath: game + "/mods/perfbench") {
        say("run dev perfbench install \(target) first")
        return 1
    }
    try? fm.removeItem(atPath: game + "/perfbench.txt")
    try? fm.removeItem(atPath: game + "/perfbench_frames.txt")
    try? fm.removeItem(atPath: save + "/save00/world")
    try? fm.removeItem(atPath: save + "/save00/player.xml")
    try? fm.removeItem(atPath: save + "/save00/world_state.xml")
    let scene = sceneOverride ?? env["SCENE"] ?? "jungle"
    try? (scene + "\n").write(toFile: game + "/mods/perfbench/scene.txt", atomically: true, encoding: .utf8)
    let logRel = "build/perfbench_" + target + ".log"
    let cfg = save + "/save_shared/config.xml"
    if !(env["PROFILE"] ?? "").isEmpty {
        if !applyTestProfile(cfg, profVars) { return 1 }
    }
    let cfgContent = readText(cfg) ?? ""
    let sb = grepFirst(cfgContent, "mods_sandbox_enabled=\"[01]\"")
    _ = perfbenchSedFile(cfg, "mods_sandbox_enabled=\"[01]\"", "mods_sandbox_enabled=\"0\"")
    let uncapped = !(env["UNCAPPED"] ?? "").isEmpty
    var vSaved = "", fSaved = ""
    if uncapped {
        let cc = readText(cfg) ?? ""
        vSaved = grepFirst(cc, " vsync=\"[0-9]+\"")
        fSaved = grepFirst(cc, " framerate=\"[0-9]+\"")
        _ = perfbenchSedFile(cfg, " vsync=\"[0-9]+\"", " vsync=\"0\"")
        _ = perfbenchSedFile(cfg, " framerate=\"[0-9]+\"", " framerate=\"1000\"")
    }
    func cleanup() {
        if uncapped {
            _ = perfbenchSedFile(cfg, " vsync=\"[0-9]+\"", vSaved)
            _ = perfbenchSedFile(cfg, " framerate=\"[0-9]+\"", fSaved)
        }
        _ = perfbenchSedFile(cfg, "mods_sandbox_enabled=\"[01]\"", sb)
    }
    guard perfbenchSetMod(save, true, quiet: quiet) else { return 1 }
    _ = perfbenchSetMod(save, true, quiet: quiet, name: "noitaforge_fps")
    var trapArmed = false
    func finish(_ code: Int32, _ cleanupExtra: () -> Void = {}) -> Int32 {
        if trapArmed {
            cleanupExtra(); cleanup()
            _ = perfbenchSetMod(save, false, quiet: quiet)
            _ = perfbenchSetMod(save, false, quiet: quiet, name: "noitaforge_fps")
        }
        return code
    }
    let gameArgs = ["-no_logo_splashes", "-gamemode", "0"]
    var runPid: Int32 = 0
    var stopFn: () -> Void = {}
    let bin = binOverride ?? env["NOITAFORGE_BIN"] ?? "build/noitaforge"
    if target == "noitaforge" {
        trapArmed = true
        let logAbs = ROOT + "/" + logRel
        try? fm.removeItem(atPath: logAbs)  // fresh per run: FileHandle(forWritingTo:) overwrites from 0 without truncating, and a stale tail would leak into the copied fps logs
        let logHandle = writableLogHandle(logAbs)
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
        var cargs = ["-d", "-u", bin] + gameArgs
        let extra = (env["NOITAFORGE_ARGS"] ?? "").split(separator: " ").map(String.init)
        cargs += extra
        child.arguments = cargs
        child.environment = {
            var e = env; e["NOITAFORGE_FRAMELOG"] = game + "/perfbench_frames.txt"; e["NOITAFORGE_BIN"] = bin; return e
        }()
        child.standardOutput = logHandle
        child.standardError = logHandle
        child.currentDirectoryURL = URL(fileURLWithPath: ROOT)
        try! child.run()
        let wrapPid = child.processIdentifier
        var gameSeen = false
        for _ in 0..<10 {
            let r = runProc("/usr/bin/pgrep", ["-P", "\(wrapPid)"])
            let first = r.out.split(separator: "\n").first.map(String.init) ?? ""
            if let pid = Int32(first) { runPid = pid; gameSeen = true; break }
            Thread.sleep(forTimeInterval: 0.2)
        }
        stopFn = {
            if runPid != 0 {
                Darwin.kill(runPid, SIGTERM)
                for _ in 0..<5 {
                    if Darwin.kill(runPid, 0) != 0 { break }
                    Thread.sleep(forTimeInterval: 0.2)
                }
                Darwin.kill(runPid, SIGKILL)
            }
            Darwin.kill(wrapPid, SIGTERM)
            child.waitUntilExit()
            try? logHandle.close()
            if !gameSeen {
                _ = runProc("/usr/bin/pkill", ["-f", "caffeinate -d -u .*\(bin)"])
            }
            runPid = 0
        }
    } else {
        let plist = appDir + "/Contents/Info.plist"
        let pl = runProc("/usr/bin/plutil",
                         ["-replace", "Program Flags", "-string", gameArgs.joined(separator: " "), plist])
        if pl.status != 0 { return pl.status }
        trapArmed = true
        _ = runProc("/usr/bin/open", [appDir])
        for _ in 0..<60 {
            let r = runProc("/usr/bin/pgrep", ["-f", "^C:.*noita\\.exe"])
            let first = r.out.split(separator: "\n").first.map(String.init) ?? ""
            if let pid = Int32(first) { runPid = pid; break }
            Thread.sleep(forTimeInterval: 1)
        }
        if runPid == 0 {
            say("the wrapper didn't start noita.exe")
            return finish(1) {
                _ = runProc("/usr/bin/plutil", ["-replace", "Program Flags", "-string", "", plist])
            }
        }
        let wrap = Process()
        wrap.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
        wrap.arguments = ["-d", "-u", "-w", "\(runPid)"]
        try! wrap.run()
        let wineBin = appDir + "/Contents/SharedSupport/wine/bin/wineserver"
        stopFn = {
            var e = env
            e["WINEPREFIX"] = winePrefix
            e["DYLD_FALLBACK_LIBRARY_PATH"] = appDir + "/Contents/SharedSupport/wine/lib:" + appDir + "/Contents/Frameworks:/usr/lib"
            _ = runProc(wineBin, ["-k"], extraEnv: e)
            Thread.sleep(forTimeInterval: 2)
            _ = runProc("/usr/bin/pkill", ["-f", appDir + "/Contents/MacOS/Sikarugir"])
            runPid = 0
        }
        _ = wrap
    }
    let timeoutSecs = Int(env["TIMEOUT"] ?? "120") ?? 120
    for _ in 0..<(timeoutSecs * 2) {
        let txt = readText(game + "/perfbench.txt") ?? ""
        if txt.contains("PERFBENCH done") { break }
        if runPid != 0 && Darwin.kill(runPid, 0) != 0 { break }
        Thread.sleep(forTimeInterval: 0.5)
    }
    stopFn()
    if !fm.fileExists(atPath: game + "/perfbench.txt") {
        say("no perfbench.txt (log: \(logRel))")
        if target == "wine" {
            return finish(1) {
                _ = runProc("/usr/bin/plutil", ["-replace", "Program Flags", "-string", "", appDir + "/Contents/Info.plist"])
            }
        }
        return finish(1)
    }
    if fm.fileExists(atPath: game + "/perfbench_frames.txt") {
        let frames = readText(game + "/perfbench_frames.txt") ?? ""
        var block = ""
        for (col, name) in [(2, "work_ms"), (3, "cpu_ms"), (4, "swap_ms")] {
            var on = false
            var vals: [Double] = []
            for line in frames.split(separator: "\n") {
                let s = String(line)
                if s.hasPrefix("mark start") { on = true; continue }
                if s.hasPrefix("mark end") { on = false; continue }
                if on && s.hasPrefix("f ") {
                    let f = s.split(separator: " ").map(String.init)
                    vals.append(f.count >= col ? (Double(f[col - 1]) ?? 0) : 0)
                }
            }
            if !vals.isEmpty {
                let sv = vals.sorted()
                let n = sv.count
                let med = sv[Int((Double(n + 1) / 2.0)) - 1]
                let p95idx = max(1, Int(Double(n) * 0.95 + 0.999))
                let p95 = sv[min(p95idx, n) - 1]
                block += String(format: "PERFBENCH %@ median %.2f p95 %.2f frames %d\n", name, med, p95, n)
            }
        }
        if !block.isEmpty {
            if let h = try? FileHandle(forWritingTo: URL(fileURLWithPath: game + "/perfbench.txt")) {
                h.seekToEndOfFile(); try? h.write(contentsOf: Data(block.utf8)); try? h.close()
            }
        }
    }
    let rawTxt = readText(game + "/perfbench.txt") ?? ""
    let noCR = rawTxt.filter { $0 != "\r" }
    let stripped = noCR.split(separator: "\n", omittingEmptySubsequences: false)
        .map { $0.hasPrefix("PERFBENCH ") ? String($0.dropFirst(10)) : String($0) }
        .joined(separator: "\n")
    if !quiet { emit(stripped) }
    if let outfile {
        let op = outfile.hasPrefix("/") ? outfile : ROOT + "/" + outfile
        try? noCR.write(toFile: op, atomically: true, encoding: .utf8)
    }
    let fin: Int32
    if !rawTxt.contains("PERFBENCH done") {
        say("(incomplete; log: \(logRel))")
        fin = 1
    } else if rawTxt.contains("PERFBENCH fail") {
        say("(the scene failed)")
        fin = 1
    } else { fin = 0 }
    if target == "wine" {
        return finish(fin) {
            _ = runProc("/usr/bin/plutil", ["-replace", "Program Flags", "-string", "", appDir + "/Contents/Info.plist"])
        }
    }
    return finish(fin)
}

func perfbench(_ args: [String]) -> Int32 {
    let home = env["HOME"] ?? ""
    let appDir = home + "/Applications/Noita_noitaforge.app"
    let winePrefix = appDir + "/Contents/SharedSupport/prefix"
    // sourcing noitaforge_profile.sh happens before dispatch in the shell script
    let profName = env["PROFILE"] ?? "base"
    let (profVars, _) = loadProfileOrExit(profName)
    _ = profVars

    func dirs(_ target: String) -> (game: String, save: String)? {
        switch target {
        case "noitaforge": return (GAME_DIR, SAVE_DIR)
        case "wine": return (winePrefix + "/drive_c/GOG Games/Noita",
                             winePrefix + "/drive_c/users/Sikarugir/AppData/LocalLow/Nolla_Games_Noita")
        default:
            print("noitaforge or wine")
            return nil
        }
    }
    func setMod(_ gameSave: String, _ on: Bool) -> Bool {
        let cfg = gameSave + "/save00/mod_config.xml"
        guard fm.fileExists(atPath: cfg) else {
            print("no \(cfg) (run the game once first)")
            return false
        }
        var c = readText(cfg) ?? ""
        if c.contains("name=\"perfbench\"") {
            c = sedReplace(c, "<Mod enabled=\"[01]\" name=\"perfbench\"",
                           "<Mod enabled=\"\(on ? 1 : 0)\" name=\"perfbench\"")
        } else if on {
            let block = "  <Mod enabled=\"1\" name=\"perfbench\" settings_fold_open=\"0\" workshop_item_id=\"0\" >\n  </Mod>\n</Mods>"
            c = c.replacingOccurrences(of: "</Mods>", with: block)
        }
        try? c.write(toFile: cfg, atomically: true, encoding: .utf8)
        return true
    }
    func sedFile(_ path: String, _ pattern: String, _ repl: String) -> Bool {
        guard let c = readText(path) else { return false }
        let nc = sedReplace(c, pattern, repl)
        try? nc.write(toFile: path, atomically: true, encoding: .utf8)
        return true
    }

    let cmd = args.first ?? ""
    switch cmd {
    case "install":
        guard let (game, save) = dirs(args.count > 1 ? args[1] : "") else { return 2 }
        let r = runProc("/usr/bin/rsync", ["-a", "--delete", "tools/perfbench/", game + "/mods/perfbench/"], cwd: ROOT)
        print(r.out, terminator: ""); FileHandle.standardError.write(Data(r.err.utf8))
        if r.status != 0 { return r.status }
        let cfg = save + "/save_shared/config.xml"
        _ = sedFile(cfg, "mods_disclaimer_accepted=\"0\"", "mods_disclaimer_accepted=\"1\"")
        _ = sedFile(cfg, "mods_sandbox_enabled=\"1\"", "mods_sandbox_enabled=\"0\"")
        print("installed perfbench in \(game) (save \(save))")
        return 0
    case "remove":
        guard let (game, save) = dirs(args.count > 1 ? args[1] : "") else { return 2 }
        if !setMod(save, false) { return 1 }
        _ = sedFile(save + "/save_shared/config.xml", "mods_sandbox_enabled=\"0\"", "mods_sandbox_enabled=\"1\"")
        try? fm.removeItem(atPath: game + "/mods/perfbench")
        print("removed perfbench from \(game)")
        return 0
    case "run":
        let target = args.count > 1 ? args[1] : ""
        guard let (game, save) = dirs(target) else { return 2 }
        let outfile: String? = args.count > 2 ? args[2] : nil
        if !fm.fileExists(atPath: game + "/mods/perfbench") {
            print("run dev perfbench install \(target) first")
            return 1
        }
        try? fm.removeItem(atPath: game + "/perfbench.txt")
        try? fm.removeItem(atPath: game + "/perfbench_frames.txt")
        try? fm.removeItem(atPath: save + "/save00/world")
        try? fm.removeItem(atPath: save + "/save00/player.xml")
        try? fm.removeItem(atPath: save + "/save00/world_state.xml")
        let scene = env["SCENE"] ?? "jungle"
        try? (scene + "\n").write(toFile: game + "/mods/perfbench/scene.txt", atomically: true, encoding: .utf8)
        let logRel = "build/perfbench_" + target + ".log"
        let cfg = save + "/save_shared/config.xml"
        if !(env["PROFILE"] ?? "").isEmpty {
            if !applyTestProfile(cfg, profVars) { return 1 }
        }
        let cfgContent = readText(cfg) ?? ""
        let sb = grepFirst(cfgContent, "mods_sandbox_enabled=\"[01]\"")
        _ = sedFile(cfg, "mods_sandbox_enabled=\"[01]\"", "mods_sandbox_enabled=\"0\"")
        let uncapped = !(env["UNCAPPED"] ?? "").isEmpty
        var vSaved = "", fSaved = ""
        if uncapped {
            let cc = readText(cfg) ?? ""
            vSaved = grepFirst(cc, " vsync=\"[0-9]+\"")
            fSaved = grepFirst(cc, " framerate=\"[0-9]+\"")
            _ = sedFile(cfg, " vsync=\"[0-9]+\"", " vsync=\"0\"")
            _ = sedFile(cfg, " framerate=\"[0-9]+\"", " framerate=\"1000\"")
        }
        func cleanup() {
            if uncapped {
                _ = sedFile(cfg, " vsync=\"[0-9]+\"", vSaved)
                _ = sedFile(cfg, " framerate=\"[0-9]+\"", fSaved)
            }
            _ = sedFile(cfg, "mods_sandbox_enabled=\"[01]\"", sb)
        }
        guard setMod(save, true) else { return 1 }
        var trapArmed = false
        func finish(_ code: Int32, _ cleanupExtra: () -> Void = {}) -> Int32 {
            if trapArmed { cleanupExtra(); cleanup(); _ = setMod(save, false) }
            return code
        }
        let gameArgs = ["-no_logo_splashes", "-gamemode", "0"]
        var runPid: Int32 = 0
        var stopFn: () -> Void = {}
        let bin = env["NOITAFORGE_BIN"] ?? "build/noitaforge"
        if target == "noitaforge" {
            trapArmed = true
            let logAbs = ROOT + "/" + logRel
            let logHandle = writableLogHandle(logAbs)
            let child = Process()
            child.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
            var cargs = ["-d", "-u", bin] + gameArgs
            let extra = (env["NOITAFORGE_ARGS"] ?? "").split(separator: " ").map(String.init)
            cargs += extra
            child.arguments = cargs
            child.environment = {
                var e = env; e["NOITAFORGE_FRAMELOG"] = game + "/perfbench_frames.txt"; e["NOITAFORGE_BIN"] = bin; return e
            }()
            child.standardOutput = logHandle
            child.standardError = logHandle
            child.currentDirectoryURL = URL(fileURLWithPath: ROOT)
            try! child.run()
            let wrapPid = child.processIdentifier
            var gameSeen = false
            for _ in 0..<10 {
                let r = runProc("/usr/bin/pgrep", ["-P", "\(wrapPid)"])
                let first = r.out.split(separator: "\n").first.map(String.init) ?? ""
                if let pid = Int32(first) { runPid = pid; gameSeen = true; break }
                Thread.sleep(forTimeInterval: 0.2)
            }
            stopFn = {
                if runPid != 0 {
                    Darwin.kill(runPid, SIGTERM)
                    for _ in 0..<5 {
                        if Darwin.kill(runPid, 0) != 0 { break }
                        Thread.sleep(forTimeInterval: 0.2)
                    }
                    Darwin.kill(runPid, SIGKILL)
                }
                Darwin.kill(wrapPid, SIGTERM)
                child.waitUntilExit()
                try? logHandle.close()
                if !gameSeen {
                    _ = runProc("/usr/bin/pkill", ["-f", "caffeinate -d -u .*\(bin)"])
                }
                runPid = 0
            }
        } else {
            let plist = appDir + "/Contents/Info.plist"
            let pl = runProc("/usr/bin/plutil",
                             ["-replace", "Program Flags", "-string", gameArgs.joined(separator: " "), plist])
            if pl.status != 0 { return pl.status }
            trapArmed = true
            _ = runProc("/usr/bin/open", [appDir])
            for _ in 0..<60 {
                let r = runProc("/usr/bin/pgrep", ["-f", "^C:.*noita\\.exe"])
                let first = r.out.split(separator: "\n").first.map(String.init) ?? ""
                if let pid = Int32(first) { runPid = pid; break }
                Thread.sleep(forTimeInterval: 1)
            }
            if runPid == 0 {
                print("the wrapper didn't start noita.exe")
                return finish(1) {
                    _ = runProc("/usr/bin/plutil", ["-replace", "Program Flags", "-string", "", plist])
                }
            }
            let wrap = Process()
            wrap.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
            wrap.arguments = ["-d", "-u", "-w", "\(runPid)"]
            try! wrap.run()
            let wineBin = appDir + "/Contents/SharedSupport/wine/bin/wineserver"
            stopFn = {
                var e = env
                e["WINEPREFIX"] = winePrefix
                e["DYLD_FALLBACK_LIBRARY_PATH"] = appDir + "/Contents/SharedSupport/wine/lib:" + appDir + "/Contents/Frameworks:/usr/lib"
                _ = runProc(wineBin, ["-k"], extraEnv: e)
                Thread.sleep(forTimeInterval: 2)
                _ = runProc("/usr/bin/pkill", ["-f", appDir + "/Contents/MacOS/Sikarugir"])
                runPid = 0
            }
            // brew wrapper needs the same pid polling var name in finish path below
            _ = wrap
        }
        // watchdog
        let timeoutSecs = Int(env["TIMEOUT"] ?? "120") ?? 120
        for _ in 0..<(timeoutSecs * 2) {
            let txt = readText(game + "/perfbench.txt") ?? ""
            if txt.contains("PERFBENCH done") { break }
            if runPid != 0 && Darwin.kill(runPid, 0) != 0 { break }
            Thread.sleep(forTimeInterval: 0.5)
        }
        stopFn()
        if !fm.fileExists(atPath: game + "/perfbench.txt") {
            print("no perfbench.txt (log: \(logRel))")
            if target == "wine" {
                return finish(1) {
                    _ = runProc("/usr/bin/plutil", ["-replace", "Program Flags", "-string", "", appDir + "/Contents/Info.plist"])
                }
            }
            return finish(1)
        }
        if fm.fileExists(atPath: game + "/perfbench_frames.txt") {
            let frames = readText(game + "/perfbench_frames.txt") ?? ""
            var block = ""
            for (col, name) in [(2, "work_ms"), (3, "cpu_ms"), (4, "swap_ms")] {
                var on = false
                var vals: [Double] = []
                for line in frames.split(separator: "\n") {
                    let s = String(line)
                    if s.hasPrefix("mark start") { on = true; continue }
                    if s.hasPrefix("mark end") { on = false; continue }
                    if on && s.hasPrefix("f ") {
                        let f = s.split(separator: " ").map(String.init)
                        vals.append(f.count >= col ? (Double(f[col - 1]) ?? 0) : 0)
                    }
                }
                if !vals.isEmpty {
                    let sv = vals.sorted()
                    let n = sv.count
                    let med = sv[Int((Double(n + 1) / 2.0)) - 1]
                    let p95idx = max(1, Int(Double(n) * 0.95 + 0.999))
                    let p95 = sv[min(p95idx, n) - 1]
                    block += String(format: "PERFBENCH %@ median %.2f p95 %.2f frames %d\n", name, med, p95, n)
                }
            }
            if !block.isEmpty {
                if let h = try? FileHandle(forWritingTo: URL(fileURLWithPath: game + "/perfbench.txt")) {
                    h.seekToEndOfFile(); try? h.write(contentsOf: Data(block.utf8)); try? h.close()
                }
            }
        }
        let rawTxt = readText(game + "/perfbench.txt") ?? ""
        let noCR = rawTxt.filter { $0 != "\r" }
        let stripped = noCR.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.hasPrefix("PERFBENCH ") ? String($0.dropFirst(10)) : String($0) }
            .joined(separator: "\n")
        print(stripped, terminator: stripped.hasSuffix("\n") || stripped.isEmpty ? "" : "\n")
        if let outfile {
            let op = outfile.hasPrefix("/") ? outfile : ROOT + "/" + outfile
            try? noCR.write(toFile: op, atomically: true, encoding: .utf8)
        }
        let fin: Int32
        if !rawTxt.contains("PERFBENCH done") {
            print("(incomplete; log: \(logRel))")
            fin = 1
        } else if rawTxt.contains("PERFBENCH fail") {
            print("(the scene failed)")
            fin = 1
        } else { fin = 0 }
        if target == "wine" {
            return finish(fin) {
                _ = runProc("/usr/bin/plutil", ["-replace", "Program Flags", "-string", "", appDir + "/Contents/Info.plist"])
            }
        }
        return finish(fin)
    default:
        print(perfbenchUsageLines())
        return 2
    }
}

// MARK: - perfprof / playprof

func uvPath() -> String {
    if let p = (env["PATH"] ?? "").split(separator: ":").map(String.init).first(where: { fm.isExecutableFile(atPath: $0 + "/uv") }) {
        return p + "/uv"
    }
    return "/usr/bin/uv"
}
func runPerfprofPy(_ samplePath: String, _ reportPath: String) -> Int32 {
    let r = runProc(uvPath(), ["run", "tools/perfprof.py", samplePath], cwd: ROOT)
    print(r.out, terminator: "")
    if !r.err.isEmpty { FileHandle.standardError.write(Data(r.err.utf8)) }
    try? r.out.write(toFile: reportPath, atomically: true, encoding: .utf8)
    return r.status
}
func samplePath() -> String {
    if let p = (env["PATH"] ?? "").split(separator: ":").map(String.init).first(where: { fm.isExecutableFile(atPath: $0 + "/sample") }) {
        return p + "/sample"
    }
    return "/usr/bin/sample"
}

func perfprof(_ args: [String]) -> Int32 {
    let delay = env["DELAY"] ?? "5"
    let secs = env["SECS"] ?? "20"
    let interval = env["INTERVAL"] ?? "5"
    let outRel = "build/perfprof/" + dateStamp()
    let outDir = ROOT + "/" + outRel
    try! fm.createDirectory(atPath: outDir, withIntermediateDirectories: true)
    let framesPath = GAME_DIR + "/perfbench_frames.txt"
    try? fm.removeItem(atPath: framesPath)
    let benchOut = writableLogHandle(outDir + "/perfbench.out")
    // Internal perfbench run on a background thread (was: spawn shell perfbench).
    final class BenchBox { var result: Int32 = -1; var done = false; let sem = DispatchSemaphore(value: 0) }
    let box = BenchBox()
    DispatchQueue.global().async {
        box.result = perfbenchRunInternal(target: "noitaforge", outfile: outRel + "/bench.txt",
                                          binOverride: nil, sceneOverride: nil, quiet: false,
                                          emit: { chunk in
                                              try? benchOut.write(contentsOf: Data(chunk.utf8))
                                          })
        box.done = true
        box.sem.signal()
    }
    var started = false
    for _ in 0..<240 {
        if (readText(framesPath) ?? "").contains("\nmark start") || (readText(framesPath) ?? "").hasPrefix("mark start") {
            started = true; break
        }
        if box.done {
            print(readText(outDir + "/perfbench.out") ?? "", terminator: "")
            return 1
        }
        Thread.sleep(forTimeInterval: 0.5)
    }
    if !started {
        print("no start mark in \(framesPath)")
        return 1
    }
    Thread.sleep(forTimeInterval: Double(delay) ?? 0)
    let bin = env["NOITAFORGE_BIN"] ?? "build/noitaforge"
    let pr2 = runProc("/usr/bin/pgrep", ["-nf", "^\(bin)( |$)"])
    guard pr2.status == 0, let pid = Int32(trimTrailingNewlines(pr2.out)) else {
        print("\(bin) isn't running")
        return 1
    }
    let unc = (env["UNCAPPED"] ?? "").isEmpty ? "" : ", uncapped"
    print("sampling pid \(pid) for \(secs) s every \(interval) ms (scene \(env["SCENE"] ?? "flood")\(unc)) -> \(outRel)")
    _ = runProc(samplePath(), ["\(pid)", secs, interval, "-mayDie", "-file", outDir + "/sample.txt"], capture: false)
    box.sem.wait()
    if box.result != 0 {
        print(readText(outDir + "/perfbench.out") ?? "", terminator: "")
        print("perfbench failed; the sample is still in \(outRel)")
    }
    try? benchOut.close()
    let benchTxt = readText(outDir + "/bench.txt") ?? ""
    for line in benchTxt.split(separator: "\n") {
        if line.hasPrefix("PERFBENCH ") {
            let rest = String(line.dropFirst(10))
            if rest.hasPrefix("frames") || rest.hasPrefix("work_ms") || rest.hasPrefix("cpu_ms") || rest.hasPrefix("fps_per") {
                print(rest)
            }
        }
    }
    return runPerfprofPy(outRel + "/sample.txt", outDir + "/report.txt")
}

func playprof(_ args: [String]) -> Int32 {
    let secs = env["SECS"] ?? "20"
    let interval = env["INTERVAL"] ?? "5"
    let logPath = (env["HOME"] ?? "") + "/Library/Logs/noitaforge.log"
    let pr = runProc("/usr/bin/pgrep", ["-n", "-x", "noitaforge"])
    guard pr.status == 0, let pid = Int32(trimTrailingNewlines(pr.out)) else {
        print("noitaforge isn't running")
        return 1
    }
    let outRel = "build/playprof/" + dateStamp()
    let outDir = ROOT + "/" + outRel
    try! fm.createDirectory(atPath: outDir, withIntermediateDirectories: true)
    let logText = readText(logPath) ?? ""
    let before = logText.isEmpty ? 0 : logText.split(separator: "\n", omittingEmptySubsequences: false).count - (logText.hasSuffix("\n") ? 1 : 0)
    let commR = runProc("/bin/ps", ["-o", "comm=", "-p", "\(pid)"])
    print("sampling pid \(pid) (\(trimTrailingNewlines(commR.out))) for \(secs) s every \(interval) ms -> \(outRel)")
    _ = runProc(samplePath(), ["\(pid)", secs, interval, "-mayDie", "-file", outDir + "/sample.txt"], capture: false)
    var fpsLines: [String] = []
    if fm.fileExists(atPath: logPath) {
        let all = (readText(logPath) ?? "").split(separator: "\n").map(String.init)
        if before < all.count {
            fpsLines = Array(all[before...]).filter { $0.hasPrefix("[fps]") }
        }
    }
    try? fpsLines.joined(separator: "\n").write(toFile: outDir + "/fps.txt", atomically: true, encoding: .utf8)
    if !fpsLines.isEmpty {
        print("fps while sampling (the sampling slows the game a little):")
        for l in fpsLines { print(l) }
    }
    return runPerfprofPy(outRel + "/sample.txt", outDir + "/report.txt")
}

// MARK: - gui-smoke (tools/gui_smoke.sh)

func guiSmoke(_ args: [String]) -> Int32 {
    var pass = 0, fail = 0
    func ok(_ m: String) { print("PASS: \(m)"); pass += 1 }
    func bad(_ m: String) { print("FAIL: \(m)"); fail += 1 }
    let pipeline = env["NOITAFORGE_PIPELINE"] ?? ROOT
    let buildDir = ROOT + "/build"
    try? fm.createDirectory(atPath: buildDir, withIntermediateDirectories: true)
    for h in ["uiprobe", "uievent"] {
        if !fm.isExecutableFile(atPath: buildDir + "/" + h) {
            let r = runProc("/usr/bin/xcrun", ["swiftc", "-O", ROOT + "/tools/\(h).swift", "-o", buildDir + "/" + h], cwd: ROOT)
            if r.status != 0 {
                print("cannot build \(h)")
                return 1
            }
        }
    }
    _ = runProc("/usr/bin/pkill", ["-f", "build/gui/Setup"])
    Thread.sleep(forTimeInterval: 0.5)
    let logDir = (env["HOME"] ?? "") + "/Library/Logs/noitaforge"
    try? fm.createDirectory(atPath: logDir, withIntermediateDirectories: true)
    let setupLog = logDir + "/setup.log"
    if !fm.fileExists(atPath: setupLog) { fm.createFile(atPath: setupLog, contents: nil) }
    let beforeText = readText(setupLog) ?? ""
    let before = beforeText.isEmpty ? 0 : beforeText.split(separator: "\n", omittingEmptySubsequences: false).count - (beforeText.hasSuffix("\n") ? 1 : 0)
    // The window-server race is real: a WindowGroup instance can exit cleanly
    // within its first seconds (roughly a coin flip on this machine) before the
    // glass hooks settle. One relaunch is honest; two dead launches is failure.
    var g: pid_t = 0
    for attempt in 1...2 {
        let setup = Process()
        setup.executableURL = URL(fileURLWithPath: buildDir + "/gui/Setup")
        setup.arguments = []
        setup.environment = {
            var e = env; e["NOITAFORGE_NONINTERACTIVE"] = "1"; e["NOITAFORGE_PIPELINE"] = pipeline; return e
        }()
        setup.standardOutput = FileHandle.nullDevice
        setup.standardError = FileHandle.nullDevice
        setup.currentDirectoryURL = URL(fileURLWithPath: ROOT)
        do { try setup.run() } catch {
            bad("setup window died on launch")
            return 1
        }
        g = setup.processIdentifier
        Thread.sleep(forTimeInterval: 4)
        if Darwin.kill(g, 0) == 0 { break }
        if attempt == 1 { print("(instance exited clean in its first seconds; relaunching)") }
    }
    if Darwin.kill(g, 0) != 0 {
        bad("setup window died on launch (2 attempts)")
        return 1
    }
    ok("setup window process alive")
    let probeR = runProc(buildDir + "/uiprobe", ["\(g)"], cwd: ROOT)
    let probe = probeR.out
    for line in probe.split(separator: "\n").prefix(3) { print(line) }
    let trusted = probe.split(separator: "\n").contains { $0.contains("AXIsProcessTrusted: true") }
    var cx = "", cy = ""
    var primary = "" // "set" | "play" — which primary button the tree presents
    if trusted {
        // Aim by LABEL, not by "first wide button": the tree has grown config
        // rows and cards since that heuristic existed, and the primary itself
        // flips between "Set up Noita" (setup pending) and "Play Noita"
        // (setup complete). The old heuristic survives only as a fallback.
        func wideCenter(_ line: Substring) -> (Int, Int, Int)? {
            guard let fr = line.range(of: "frame=") else { return nil }
            let rest = String(line[fr.upperBound...]).split(separator: " ").map(String.init)
            guard rest.count >= 4, let bx = Int(rest[0]), let by = Int(rest[1]),
                  let bw = Int(rest[2]), let bh = Int(rest[3]) else { return nil }
            return (bx + bw / 2, by + bh / 2, bw)
        }
        func buttonLabel(_ line: Substring) -> String {
            guard let q1 = line.firstIndex(of: "\"") else { return "" }
            let after = line.index(after: q1)
            guard let q2 = line[after...].firstIndex(of: "\"") else { return "" }
            return String(line[after..<q2])
        }
        var aimed = false
        for line in probe.split(separator: "\n") where line.contains("AXButton") {
            let label = buttonLabel(line)
            guard primary.isEmpty, label == "Set up Noita" || label == "Play Noita",
                  let c = wideCenter(line) else { continue }
            primary = label == "Set up Noita" ? "set" : "play"
            cx = "\(c.0)"; cy = "\(c.1)"; aimed = true
        }
        if !aimed {
            for line in probe.split(separator: "\n") {
                guard line.contains("AXButton"), let c = wideCenter(line), c.2 >= 50 else { continue }
                cx = "\(c.0)"; cy = "\(c.1)"; aimed = true
                break
            }
        }
        if aimed {
            ok("AX tree reachable: button frames read, aiming at the primary button (\(primary.isEmpty ? "first wide" : primary))")
        } else {
            bad("AX trusted but no wide buttons in tree")
        }
    } else {
        var wx: String? = nil, wy: String? = nil
        for line in probe.split(separator: "\n") where line.hasPrefix("winbounds") {
            let f = line.split(separator: " ").map(String.init)
            if f.count >= 3 { wx = f[1]; wy = f[2] }
            break
        }
        if let wx, let wy {
            cx = "\((Int(wx) ?? 0) + 186)"; cy = "\((Int(wy) ?? 0) + 293)"
            bad("AX tree closed to this shell (grant Accessibility to host, then rerun): using estimated coords")
        } else {
            bad("no window bounds at all: cannot aim")
            return 1
        }
    }
    if cx.isEmpty {
        bad("no click target")
        return 1
    }
    _ = runProc(buildDir + "/uievent", ["click", cx, cy], cwd: ROOT)
    // The click's product depends on which primary the tree presented:
    // "Set up Noita" runs the wizard to its non-interactive exit; "Play Noita"
    // opens Noita.app (and the setup app then terminates itself by design), so
    // the launch event is the expected proof there.
    let want: [String] = primary == "play"
        ? ["open file://", "launch Noita", "no game app found"]
        : ["wizard exit"]
    var hit = ""
    for _ in 0..<30 {
        Thread.sleep(forTimeInterval: 1)
        let all = (readText(setupLog) ?? "").split(separator: "\n").map(String.init)
        if before < all.count, let h = all[before...].first(where: { l in want.contains(where: { l.contains($0) }) }) {
            hit = h; break
        }
    }
    if !hit.isEmpty {
        ok("click on '\(primary == "play" ? "Play Noita" : "Set up Noita")' produced its expected event: \(hit)")
        if primary == "play" {
            // the play path really opens the game (the app binary execs the
            // pipeline's noitaforge); give it a moment to spawn, then don't
            // leave its window behind
            Thread.sleep(forTimeInterval: 2)
            _ = runProc("/usr/bin/pkill", ["-f", "NoitaForge\\.app|pipeline/build/noitaforge"], cwd: ROOT)
        }
    } else {
        bad("click landed but no expected event within 30s (want \(want.joined(separator: " | "))): synthetic input likely not trusted")
    }
    let tailLines = Array(((readText(setupLog) ?? "").split(separator: "\n").map(String.init)).dropFirst(before))
    if tailLines.contains(where: { $0.contains("setup app launched") }) {
        ok("launch event appended to ~/Library/Logs/noitaforge/setup.log")
    } else {
        bad("no launch event appended to the user-folder log")
    }
    Darwin.kill(g, SIGTERM)
    print("gui_smoke: \(pass) passed, \(fail) failed")
    return fail == 0 ? 0 : 1
}

// MARK: - benchbatch (one big load-aware bench matrix)

func benchbatchUsage() -> String {
    """
    # One-big-batch bench matrix: every scene x rep inside a SINGLE invocation, so the
    # local model's inference load is a constant across rows instead of a per-row
    # surprise. Per scene: medians with min-max over reps; a metric whose min-max span
    # exceeds 2x is flagged unstable (the harness/perfab discipline — a single run is
    # noise). Env knobs apply to the WHOLE batch: UNCAPPED=1 (vsync off, framerate 1000),
    # NOITAFORGE_SIM=off|gpu (+ NOITAFORGE_SIM_WRITEBACK=on|gpu for the writeback arm,
    # NOITAFORGE_SIM_PASSES, NOITAFORGE_SIM_CAP — all recorded in the header),
    # NOITAFORGE_BIN, PROFILE=.
    # Mods: perfbench + noitaforge_fps — both installed and enabled per run; with
    # NOITAFORGE_FPS=1 each rep's [fps] log lines are captured as an independent fps
    # source beside the perfbench metrics.
    # Records land in build/benchbatch/<stamp>/results.txt (+ one txt and one fps log
    # per run).
    Usage: dev benchbatch [scene,scene,...] [reps]
    (default scene: jungle — the heaviest and the resolving one; default reps: 3;
    installs the perfbench mod if missing)
    """
}

func benchbatch(_ args: [String]) -> Int32 {
    func say(_ s: String) { print(s, terminator: "") }
    guard args.count <= 2 else { say(benchbatchUsage()); return 2 }
    let scenes = (args.count >= 1 && !args[0].isEmpty)
        ? args[0].split(separator: ",").map(String.init)
        : ["jungle"]
    let reps = args.count >= 2 ? (Int(args[1]) ?? 3) : 3
    guard reps > 0, !scenes.isEmpty else { say(benchbatchUsage()); return 2 }
    /* The effective sim mode, writeback, passes and cap: the gpu arm and the
     * gpu+wb arm differ only in the writeback, and the record must tell them
     * apart (review 2 §1.1: both were recorded as "1 gpu"). Defaults match
     * gsimrt_init (passes 60, cap 10). */
    let simMode = (env["NOITAFORGE_SIM"] ?? "").isEmpty ? "off" : env["NOITAFORGE_SIM"]!
    let simWB = (env["NOITAFORGE_SIM_WRITEBACK"] ?? "").isEmpty ? "-" : env["NOITAFORGE_SIM_WRITEBACK"]!
    let simPasses = (env["NOITAFORGE_SIM_PASSES"] ?? "").isEmpty ? "60" : env["NOITAFORGE_SIM_PASSES"]!
    let simCap = (env["NOITAFORGE_SIM_CAP"] ?? "").isEmpty ? "10" : env["NOITAFORGE_SIM_CAP"]!
    let knobs = [env["UNCAPPED"] ?? "",
                 "sim=\(simMode) wb=\(simWB) passes=\(simPasses) cap=\(simCap)",
                 env["NOITAFORGE_BIN"] ?? "", env["PROFILE"] ?? ""]
        .filter { !$0.isEmpty }.joined(separator: " ")
    let outRel = "build/benchbatch/" + dateStamp()
    let outDir = ROOT + "/" + outRel
    try! fm.createDirectory(atPath: outDir, withIntermediateDirectories: true)
    say("benchbatch: scenes=\(scenes.joined(separator: ",")) reps=\(reps) "
        + "knobs=[\(knobs.isEmpty ? "default" : knobs)] -> \(outRel)")
    say("(one batch, one process: inference load is constant across rows; "
        + "span > 2x flags a row unstable)")

    if !fm.fileExists(atPath: GAME_DIR + "/mods/perfbench") {
        say("installing the perfbench mod first")
        let rc = perfbench(["install", "noitaforge"])
        if rc != 0 { return rc }
    }
    if !fm.fileExists(atPath: GAME_DIR + "/mods/noitaforge_fps") {
        say("installing the fps mod first")
        let r = runProc("/usr/bin/rsync",
                        ["-a", "--delete", "tools/fps_counter/", GAME_DIR + "/mods/noitaforge_fps/"],
                        cwd: ROOT)
        if r.status != 0 { return r.status }
    }
    // Both mods are enabled per run by perfbenchRunInternal; NOITAFORGE_FPS=1 makes the
    // engine's [fps] stderr lines land in the run log, so each rep's fps log is captured
    // as an independent fps source beside the perfbench metrics.
    env["NOITAFORGE_FPS"] = "1"

    func awkFields(_ line: String) -> [String] {
        line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
    }
    // Metric keys/fields mirror perfabImpl: fps(7), work_ms(4), cpu_ms(4).
    func metric(_ content: String, _ key: String, _ fieldNum: Int) -> Double? {
        for line in content.split(separator: "\n") {
            let s = String(line)
            guard s.contains(" \(key) ") else { continue }
            let f = awkFields(s)
            if f.count >= fieldNum { return Double(f[fieldNum - 1]) }
        }
        return nil
    }
    func padR(_ s: String, _ w: Int) -> String { s.count >= w ? s : s + String(repeating: " ", count: w - s.count) }
    func padL(_ s: String, _ w: Int) -> String { s.count >= w ? s : String(repeating: " ", count: w - s.count) + s }
    func fmt(_ x: Double) -> String { String(format: "%.2f", x) }

    var report = "benchbatch — \(scenes.joined(separator: ",")) x \(reps) reps, "
        + "knobs=[\(knobs.isEmpty ? "default" : knobs)], mods=perfbench+noitaforge_fps\n"
    for scene in scenes {
        var fps: [Double] = [], work: [Double] = [], cpu: [Double] = []
        var fpsLogFrame: [Double] = [], fpsLogWorst: [Double] = []
        for rep in 1...reps {
            let fRel = "\(outRel)/\(scene)_\(rep).txt"
            let st = perfbenchRunInternal(target: "noitaforge", outfile: fRel,
                                          binOverride: env["NOITAFORGE_BIN"],
                                          sceneOverride: scene,
                                          quiet: true, emit: { _ in })
            let content = readText(ROOT + "/" + fRel) ?? ""
            guard st == 0, content.contains("work_ms") else {
                report += "\(scene) rep \(rep): FAILED (rc=\(st))\n"
                say("\(scene) rep \(rep): failed (rc=\(st))")
                continue
            }
            let f = metric(content, "fps", 7) ?? 0
            let w = metric(content, "work_ms", 4) ?? 0
            let c = metric(content, "cpu_ms", 4) ?? 0
            fps.append(f); work.append(w); cpu.append(c)
            // The fps mod + NOITAFORGE_FPS log: capture this rep's [fps] lines as an
            // independent source (last line of the run wins — it is the settled rate).
            let logAbs = ROOT + "/build/perfbench_noitaforge.log"
            if fm.fileExists(atPath: logAbs) {
                _ = try? fm.copyItem(atPath: logAbs,
                                     toPath: ROOT + "/" + outRel + "/\(scene)_\(rep).fps.log")
            }
            let fpsLog = readText(ROOT + "/" + outRel + "/\(scene)_\(rep).fps.log") ?? ""
            for line in fpsLog.split(separator: "\n") where String(line).hasPrefix("[fps] ") {
                let t = awkFields(String(line))
                // "[fps] N fps, frame avg X ms, worst Y ms, main work Z ms, cpu W ms[, ...]"
                // -> frame avg is field 5, worst field 8 (both line shapes carry them there).
                guard t.count >= 9 else { continue }
                if let fa = Double(t[5]) { fpsLogFrame.append(fa) }
                if let wo = Double(t[8]) { fpsLogWorst.append(wo) }
            }
            say("\(scene) rep \(rep): fps \(fmt(f))  work \(fmt(w)) ms  cpu \(fmt(c)) ms")
        }
        report += "\n=== \(scene) ===\n"
        for (label, vals) in [("fps", fps), ("work_ms", work), ("cpu_ms", cpu),
                              ("fps_log_frame_ms", fpsLogFrame), ("fps_log_worst_ms", fpsLogWorst)] {
            let v = vals.sorted()
            guard let lo = v.first, let hi = v.last, !v.isEmpty else {
                report += padR(label, 8) + "  no valid runs\n"
                continue
            }
            let n = v.count
            let med = n % 2 == 1 ? v[(n + 1) / 2 - 1] : (v[n / 2 - 1] + v[n / 2]) / 2
            let span = lo > 0 ? hi / lo : 0
            let flag = span > 2.0
                ? "   UNSTABLE (span \(fmt(span))x — indicative only; load or thermal)"
                : ""
            report += padR(label, 8) + "  " + padL(fmt(med), 8)
                + " (" + padL(fmt(lo), 6) + "-" + padL(fmt(hi), 6) + ")" + flag + "\n"
        }
    }
    try? report.write(toFile: outDir + "/results.txt", atomically: true, encoding: .utf8)
    say("\n" + report)
    say("records: \(outRel)/results.txt")
    return 0
}

// MARK: - dispatch

let verb = args.count > 1 ? args[1] : ""
let rest = Array(args.dropFirst(2))
switch verb {
case "doctor":
    exit(doctor())
case "screenshot":
    exit(screenshot(rest))
case "perfab":
    exit(perfab(rest))
case "ab-vsync":
    exit(abVsync(rest))
case "profile":
    exit(profileVerb(rest))
case "perfbench":
    exit(perfbench(rest))
case "benchbatch":
    exit(benchbatch(rest))
case "perfprof":
    exit(perfprof(rest))
case "playprof":
    exit(playprof(rest))
case "gui-smoke":
    exit(guiSmoke(rest))
default:
    FileHandle.standardError.write(Data("""
    usage: dev <verb> [args]
      doctor                       save-side/environment diagnostics
      screenshot [out.png] [delay] capture the game window
      perfab <A> <B> [N]           interleaved A/B perfbench runs
      ab-vsync [scene:pairs ...]   vsync A/B around perfab
      profile [name]               prints resolved profile vars
      perfbench <install|remove|run> <target> [out]  1800-frame benchmark scene
      benchbatch [scenes] [reps]  one big load-aware bench matrix (default jungle,
                                  the heaviest resolving scene); medians with min-max,
                                  span > 2x flags a row unstable; UNCAPPED /
                                  NOITAFORGE_SIM / NOITAFORGE_BIN / PROFILE apply to
                                  the whole batch; records in build/benchbatch/
      perfprof                     sample a run (env DELAY/SECS/INTERVAL/SCENE)
      playprof                     sample gameplay (env SECS/INTERVAL)
      gui-smoke                    accessibility smoke test
    """.utf8))
    exit(2)
}
