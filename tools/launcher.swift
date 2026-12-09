// tools/launcher.swift -- the native trampoline every bundle ships: MacOS/NoitaForge in the
// setup bundle, MacOS/Noita inside the installed game app. One binary, two bundles: it decides
// setup-vs-play, resolves the game dir (env -> pointer file -> default), keeps the display
// awake, and rotates the launch log. No bash anywhere, and no name that can resolve to itself.
import Foundation

func absoluteExecutablePath() -> String {
    var size = UInt32(0)
    _ = _NSGetExecutablePath(nil, &size)
    var buf = [Int8](repeating: 0, count: Int(size))
    guard _NSGetExecutablePath(&buf, &size) == 0 else { return CommandLine.arguments[0] }
    return URL(fileURLWithPath: String(cString: buf)).resolvingSymlinksInPath().path
}

let fm = FileManager.default
let home = NSHomeDirectory()
let exeDir = (absoluteExecutablePath() as NSString).deletingLastPathComponent  // .../Contents/MacOS
let C = ((exeDir + "/..") as NSString).standardizingPath                       // .../Contents
let BIN = C + "/Resources/pipeline/build/noitaforge"
let SETUP = C + "/MacOS/Setup"
let env = ProcessInfo.processInfo.environment

func pointer() -> String {
    (try? String(contentsOfFile: home + "/Library/Application Support/noitaforge/noita", encoding: .utf8))?
        .trimmingCharacters(in: CharacterSet(charactersIn: " \n\r\t")) ?? ""
}
var D = env["NOITAFORGE_GAME_DIR"] ?? ""
if D.isEmpty { D = (try? String(contentsOfFile: C + "/Resources/baked-game-dir", encoding: .utf8))?
    .trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }
if D.isEmpty { D = pointer() }
if D.isEmpty { D = home + "/Library/Application Support/noitaforge/game" }

// Packaging can bake defaults into the bundle as data (never a script): the install it was
// built from (baked-game-dir, read below) and env like NOITAFORGE_FPS for telemetry bundles.
if let baked = try? String(contentsOfFile: C + "/Resources/baked-env", encoding: .utf8) {
    for line in baked.split(separator: "\n") {
        let kv = line.split(separator: "=", maxSplits: 1)
        if kv.count == 2, env[String(kv[0])] == nil { setenv(String(kv[0]), String(kv[1]), 1) }
    }
}

func alert(_ title: String, _ message: String) {
    _ = Process.launchedProcess(launchPath: "/usr/bin/osascript", arguments: [
        "-e", "display alert \"\(title)\" message \"\(message)\""])
}

if fm.isExecutableFile(atPath: SETUP) {
    // The setup bundle is the control center, not a game shortcut: the window shows setup
    // status -- and the Play button once everything is done -- instead of jumping straight
    // into the game. The game itself lives in ~/Applications/Noita.app.
    setenv("NOITAFORGE_PIPELINE", C + "/Resources/pipeline", 1)
    let p = Process()
    p.executableURL = URL(fileURLWithPath: SETUP)
    do { try p.run() } catch { alert("Setup failed", "\(error.localizedDescription)"); exit(1) }
    p.waitUntilExit()
    exit(p.terminationStatus)
}
if !fm.isExecutableFile(atPath: BIN) || !fm.fileExists(atPath: D + "/noita.exe") {
    if fm.isExecutableFile(atPath: BIN) {
        alert("Noita install not found", "No noita.exe in \(D). Run the NoitaForge setup wizard.")
    } else {
        alert("Noita not built yet", "Finish the setup wizard in NoitaForge first.")
    }
    exit(1)
}

// Play. Optional extras the runtime finds by env: FMOD and Steamworks dylibs, when the bundle
// carries them (the runtime also looks relative to the binary; the env wins either way).
if fm.fileExists(atPath: C + "/Frameworks/libfmodstudio.dylib"), env["NOITAFORGE_FMOD"] == nil {
    setenv("NOITAFORGE_FMOD", C + "/Frameworks", 1)
}
if fm.fileExists(atPath: C + "/Frameworks/libsteam_api.dylib"), env["NOITAFORGE_STEAM"] == nil {
    setenv("NOITAFORGE_STEAM", C + "/Frameworks", 1)
}

let LOG = home + "/Library/Logs/noitaforge.log"
try? fm.createDirectory(atPath: home + "/Library/Logs", withIntermediateDirectories: true)
for i in stride(from: 4, through: 1, by: -1) {  // keep the last 5 launches' logs (a crash, a playtest)
    if fm.fileExists(atPath: LOG + ".\(i)") {
        try? fm.removeItem(atPath: LOG + ".\(i + 1)")
        try? fm.moveItem(atPath: LOG + ".\(i)", toPath: LOG + ".\(i + 1)")
    }
}
if fm.fileExists(atPath: LOG) {
    try? fm.removeItem(atPath: LOG + ".1")
    try? fm.moveItem(atPath: LOG, toPath: LOG + ".1")
}
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
p.arguments = ["-d", "-u", BIN] + Array(CommandLine.arguments.dropFirst())
try? Data().write(to: URL(fileURLWithPath: LOG))  // create/truncate, like the shell's >"$LOG"
if let log = FileHandle(forWritingAtPath: LOG) { p.standardOutput = log; p.standardError = log }
do { try p.run() } catch { alert("Noita failed to start", "\(error.localizedDescription)"); exit(1) }
p.waitUntilExit()
exit(p.terminationStatus)