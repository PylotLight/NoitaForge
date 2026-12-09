// tools/wizard.swift -- the native first-run wizard: the brain behind the glass window.
// It speaks exactly the line protocol the SwiftUI window always spoke ("@@" lines on stdout,
// one answer line on stdin) and writes the same build/wizard_progress.tsv, so replacing
// tools/first_run.sh with this binary changed the window's spawn path and nothing else.
// External macOS tools (hdiutil, innoextract, nm, lipo, codesign, sips, lsregister,
// caffeinate, ditto) are Process calls: system tools, not our scripts.
import Foundation
import Darwin

// ---------- paths (mirror tools/first_run.sh) ----------
func absoluteExecutablePath() -> String {
    var size = UInt32(0)
    _ = _NSGetExecutablePath(nil, &size)
    var buf = [Int8](repeating: 0, count: Int(size))
    guard _NSGetExecutablePath(&buf, &size) == 0 else { return CommandLine.arguments[0] }
    return URL(fileURLWithPath: String(cString: buf)).resolvingSymlinksInPath().path
}

let envAll = ProcessInfo.processInfo.environment
let exeDir = (absoluteExecutablePath() as NSString).deletingLastPathComponent
let rootGuess = ((exeDir + "/../..") as NSString).standardizingPath
let PIPE = envAll["NOITAFORGE_PIPELINE"].map { ($0 as NSString).standardizingPath } ?? rootGuess
let ROOT = FileManager.default.fileExists(atPath: PIPE + "/runtime") ? PIPE : rootGuess
let NI = (envAll["NOITAFORGE_NONINTERACTIVE"] ?? "0") == "1"
let PROTOCOL = (envAll["NOITAFORGE_GUI_PROTOCOL"] ?? "0") == "1"

// ---------- say / die / progress: the shell's voice, verbatim ----------
func say(_ s: String) { print("first-run: \(s)"); fflush(stdout) }
func die(_ s: String) -> Never { FileHandle.standardError.write(("first-run: \(s)\n").data(using: .utf8)!); exit(1) }
func progress(_ step: String, _ status: String) {
    try? FileManager.default.createDirectory(atPath: ROOT + "/build", withIntermediateDirectories: true)
    let line = "\(Int(Date().timeIntervalSince1970))\t\(step)\t\(status)\n"
    if let h = FileHandle(forWritingAtPath: ROOT + "/build/wizard_progress.tsv") {
        h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close()
    } else {
        try? line.data(using: .utf8)!.write(to: URL(fileURLWithPath: ROOT + "/build/wizard_progress.tsv"))
    }
}
// This run owns the progress file: truncate at start, like the shell.
try? "".write(toFile: ROOT + "/build/wizard_progress.tsv", atomically: true, encoding: .utf8)

// ---------- process helpers ----------
struct ProcResult { let code: Int32; let out: String; let err: String }
func run(_ args: [String], cwd: String? = nil, extraEnv: [String: String]? = nil, capture: Bool = true) -> ProcResult {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: args[0])
    p.arguments = Array(args.dropFirst())
    if let cwd { p.currentDirectoryURL = URL(fileURLWithPath: cwd) }
    if let extraEnv {
        var e = ProcessInfo.processInfo.environment
        for (k, v) in extraEnv { e[k] = v }
        p.environment = e
    }
    guard capture else {
        do { try p.run() } catch { die("spawn \(args[0]) failed: \(error.localizedDescription)") }
        p.waitUntilExit()
        return ProcResult(code: p.terminationStatus, out: "", err: "")
    }
    let out = Pipe(), err = Pipe()
    p.standardOutput = out; p.standardError = err
    do { try p.run() } catch { die("spawn \(args[0]) failed: \(error.localizedDescription)") }
    let o = out.fileHandleForReading.readDataToEndOfFile()
    let e = err.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return ProcResult(code: p.terminationStatus,
                      out: String(data: o, encoding: .utf8) ?? "",
                      err: String(data: e, encoding: .utf8) ?? "")
}
func which(_ name: String) -> String? {
    for dir in ["/usr/bin", "/bin", "/usr/sbin", "/sbin", "/usr/local/bin", "/opt/homebrew/bin"] {
        let p = dir + "/" + name
        if FileManager.default.isExecutableFile(atPath: p) { return p }
    }
    return nil
}
func fileExists(_ p: String) -> Bool { FileManager.default.fileExists(atPath: p) }

// ---------- the protocol, line by line ----------
var stdinBuf = ""
func readAnswer() -> String {  // one line on stdin; "" when the window closed
    if let line = readLine(strippingNewline: true) { return line }
    return "__closed__"
}
func protocolOut(_ kind: String, _ payload: String) {
    print("@@\(kind) \(payload)"); fflush(stdout)
}
func ask(_ q: String) -> String {
    if PROTOCOL { protocolOut("text", q); return readAnswer() }
    print("first-run: \(q) ", terminator: ""); fflush(stdout)
    return readLine(strippingNewline: true) ?? ""
}
func confirm(_ q: String) -> Bool {  // newlines travel as \n: the protocol is line-based
    if PROTOCOL {
        protocolOut("confirm", q.replacingOccurrences(of: "\n", with: "\\n"))
        return readAnswer().lowercased().hasPrefix("y")
    }
    print("first-run: \(q) [y/N] ", terminator: ""); fflush(stdout)
    return (readLine(strippingNewline: true) ?? "").lowercased().hasPrefix("y")
}
func pickDir(_ q: String) -> String {
    if PROTOCOL { protocolOut("pickdir", q); return readAnswer() }
    return ask(q)
}
func pickFile(_ q: String) -> String {
    if PROTOCOL { protocolOut("pickfile", q); return readAnswer() }
    return ask(q)
}
func explain(_ title: String, _ body: String, _ url: String, _ ext: String, _ keep: Bool) -> String {
    if PROTOCOL {
        protocolOut("explain", "\(title)||\(body)||\(url)||\(ext)||\(keep ? "keep" : "skip")")
        return readAnswer()
    }
    say(title); say(body); say("Download page: \(url)")
    print("first-run: path to the \(ext), or Enter when done ", terminator: ""); fflush(stdout)
    return readLine(strippingNewline: true) ?? ""
}
func choice(_ prompt: String, _ opts: [String]) -> String {
    if PROTOCOL { protocolOut("choice", ([prompt] + opts).joined(separator: "||")); return readAnswer() }
    say(prompt)
    for (i, o) in opts.enumerated() { say("  [\(i + 1)] \(o)") }
    say("  [0] Cancel")
    print("first-run: choice [0-\(opts.count)] ", terminator: ""); fflush(stdout)
    guard let r = readLine(strippingNewline: true), let n = Int(r), n >= 1, n <= opts.count else { return "" }
    return opts[n - 1]
}

// ---------- arguments ----------
var GAME_ARG = "", FMOD_ARG = "", GOG_ARG = "", STEAM_DYLIB = ""
var STEAM_DEPOT = false, YES = false
var args = Array(CommandLine.arguments.dropFirst())
var i = 0
while i < args.count {
    switch args[i] {
    case "--game-dir": i += 1; if i == args.count { die("--game-dir needs a path") }; GAME_ARG = args[i]
    case "--fmod": i += 1; if i == args.count { die("--fmod needs a path") }; FMOD_ARG = args[i]
    case "--gog": i += 1; if i == args.count { die("--gog needs a path") }; GOG_ARG = args[i]
    case "--steam-dylib": i += 1; if i == args.count { die("--steam-dylib needs a path") }; STEAM_DYLIB = args[i]
    case "--steam-depot": STEAM_DEPOT = true
    case "-y", "--yes": YES = true
    default: die("unknown argument: \(args[i])")
    }
    i += 1
}

// ---------- steps (ported below, in the shell's order) ----------
func stepGame() { die("port pending: game") }
func stepSound() { die("port pending: sound") }
func stepSteam() { die("port pending: steam") }
func stepBuild() { die("port pending: build") }
func stepInstall() { die("port pending: install") }

// ---------- 1. deps ----------
guard which("clang") != nil else {
    say("clang missing: Command Line Tools are the one thing this app cannot bundle.")
    if NI { die("run: xcode-select --install") }
    say("opening the Apple installer dialog; finish it, then re-run this app.")
    _ = run(["/usr/bin/xcode-select", "--install"], capture: true)
    _ = run(["/usr/bin/osascript", "-e", "display dialog \"Finish the Command Line Tools installer Apple just opened, then open Noita again.\" buttons {\"OK\"}"])
    exit(1)
}
var ENGINE = ""
if FileManager.default.isExecutableFile(atPath: PIPE + "/build/engine") { ENGINE = PIPE + "/build/engine" }
else if FileManager.default.isExecutableFile(atPath: ROOT + "/build/engine") { ENGINE = ROOT + "/build/engine" }
else if fileExists(ROOT + "/tools/build_engine.sh") {
    say("building the engine (one time)...")
    let r = run(["/bin/bash", ROOT + "/tools/build_engine.sh"])
    if r.code != 0 { die("engine build failed (needs Xcode's swiftc)") }
    ENGINE = ROOT + "/build/engine"
}
guard !ENGINE.isEmpty else { die("no engine: run tools/build_engine.sh, or re-package the app") }
if fileExists(PIPE + "/sdl/include") { setenv("NOITAFORGE_SDL_PREFIX", PIPE + "/sdl", 1) }
say("deps ok (clang; engine: \(ENGINE))")

stepGame()
stepSound()
stepSteam()
stepBuild()
stepInstall()
say("setup complete; Noita is in your Applications folder.")