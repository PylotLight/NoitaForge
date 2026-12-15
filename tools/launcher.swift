import Foundation

func absoluteExecutablePath() -> String {
    var size = UInt32(0)
    _ = _NSGetExecutablePath(nil, &size)
    var buf = [Int8](repeating: 0, count: Int(size))
    guard _NSGetExecutablePath(&buf, &size) == 0 else { return CommandLine.arguments[0] }
    return URL(fileURLWithPath: String(cString: buf)).resolvingSymlinksInPath().path
}

let fm = FileManager.default
let home = ProcessInfo.processInfo.environment["HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? NSHomeDirectory()  // honor inherited $HOME (tests); normal launches unchanged
let exeDir = (absoluteExecutablePath() as NSString).deletingLastPathComponent  // .../Contents/MacOS
let C = ((exeDir + "/..") as NSString).standardizingPath                       // .../Contents
var BIN = C + "/Resources/pipeline/build/noitaforge"
if !fm.isExecutableFile(atPath: BIN), fm.isExecutableFile(atPath: exeDir + "/noitaforge-game") {
    BIN = exeDir + "/noitaforge-game"  // local bundle: game binary beside the launcher
}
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

// Pass 32: backend keys are resolved (validated) below, never exported
// generically from settings or baked env (baked values must not
// overwrite saved choices - the old loops checked only the original
// env snapshot, so baked won over settings).
let backendKeys: Set<String> = [NFSettings.audioKey, NFSettings.glKey]
if let settings = try? String(contentsOfFile: home + "/Library/Application Support/noitaforge/settings", encoding: .utf8) {
    for line in settings.split(separator: "\n") {
        let kv = line.split(separator: "=", maxSplits: 1)
        if kv.count == 2, env[String(kv[0])] == nil, !backendKeys.contains(String(kv[0])) { setenv(String(kv[0]), String(kv[1]), 1) }
    }
}
if let baked = try? String(contentsOfFile: C + "/Resources/baked-env", encoding: .utf8) {
    for line in baked.split(separator: "\n") {
        let kv = line.split(separator: "=", maxSplits: 1)
        if kv.count == 2, env[String(kv[0])] == nil, !backendKeys.contains(String(kv[0])) { setenv(String(kv[0]), String(kv[1]), 1) }
    }
}

func alert(_ title: String, _ message: String) {
    _ = Process.launchedProcess(launchPath: "/usr/bin/osascript", arguments: [
        "-e", "display alert \"\(title)\" message \"\(message)\""])
}

if fm.isExecutableFile(atPath: SETUP) {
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

// Bundles are native-only: the launcher never selects a bundled FMOD
// runtime. The stock-FMOD A/B comparison runs via the raw dev binary
// with NOITAFORGE_FMOD set explicitly by the user (runtime/fmod.c).
// Pass 32 launch resolution: original env > saved settings > defaults,
// re-resolved immediately before launch (Setup may have just run).
let savedSettings = NFSettings.read(home: home)
for bad in savedSettings.parsed.invalid {
    FileHandle.standardError.write(("[noitaforge] ignoring invalid settings line: \(bad)\n").data(using: .utf8)!)
}
let audioRes = NFSettings.resolveAudio(env: env, saved: savedSettings.parsed)
let glRes = NFSettings.resolveGL(env: env, saved: savedSettings.parsed)
var launchLog: [String] = []
var effectiveAudio = audioRes.value
var softRequest = false
if audioRes.value == "fmod" && audioRes.source == .saved {
    softRequest = true
    let helperCandidates = [exeDir + "/fmodprobe", C + "/Resources/pipeline/build/native/fmodprobe"]
    let helper = helperCandidates.first { fm.isExecutableFile(atPath: $0) }
    let binDir = (BIN as NSString).deletingLastPathComponent
    let cands = FMODProbe.candidates(explicitDir: env["NOITAFORGE_FMOD"], binDir: binDir,
                                     contentsDir: C, pipelineEnv: env["NOITAFORGE_PIPELINE"])
    let probe = FMODProbe.firstValid(candidates: cands, helperPath: helper)
    if let dir = probe.dir {
        setenv("NOITAFORGE_AUDIO_SOFT", "fmod", 1)
        setenv("NOITAFORGE_FMOD", dir, 1)
        unsetenv("NOITAFORGE_AUDIO")
        launchLog.append("[noitaforge] launch audio: effective=fmod source=saved path=\(dir)")
    } else {
        effectiveAudio = "native"
        unsetenv("NOITAFORGE_AUDIO")
        setenv("NOITAFORGE_AUDIO_SOFT", "fallback", 1)  // title/Mod Settings read the fallback, not "default"
        launchLog.append("[noitaforge] launch audio: FMOD unavailable: \(probe.reason). Using Native (source=saved)")
        FileHandle.standardError.write(("[noitaforge] saved FMOD unavailable (\(probe.reason)): using native backend\n").data(using: .utf8)!)
    }
} else {
    if audioRes.source == .saved && audioRes.value == "native" {
        setenv("NOITAFORGE_AUDIO_SOFT", "native", 1)  // saved native, distinct from the default in the status model
    }
    launchLog.append("[noitaforge] launch audio: effective=\(audioRes.value) source=\(audioRes.source.rawValue)")
}
if glRes.source != .environment {
    setenv("NOITAFORGE_GL", glRes.value, 1)
}
setenv("NOITAFORGE_GL_SOURCE", glRes.source.rawValue, 1)  // private origin for the shared engine status model
launchLog.append("[noitaforge] launch gl: effective=\(glRes.value) source=\(glRes.source.rawValue)")
// the native backend mixes by default but only opens the audio device when asked; the
// packaged game asks for it whenever native is effective or a soft FMOD
// request may fall back to it (pass 32), unless explicitly overridden
if env["NOITAFORGE_NATIVE_AUDIO_OUT"] == nil && (effectiveAudio == "native" || softRequest) {
    setenv("NOITAFORGE_NATIVE_AUDIO_OUT", "1", 1)
}
if fm.fileExists(atPath: C + "/Frameworks/libsteam_api.dylib"), env["NOITAFORGE_STEAM"] == nil {
    setenv("NOITAFORGE_STEAM", C + "/Frameworks", 1)
} else if fm.fileExists(atPath: C + "/Resources/pipeline/build/steam_api/libsteam_api.dylib"),
          env["NOITAFORGE_STEAM"] == nil {
    setenv("NOITAFORGE_STEAM", C + "/Resources/pipeline/build/steam_api", 1)
}
// the client only injects its overlay into games it launched; NOITAFORGE_OVERLAY=off opts out
if fm.fileExists(atPath: D + "/steam_appid.txt"), env["DYLD_INSERT_LIBRARIES"] == nil, env["NOITAFORGE_OVERLAY"] != "off" {
    let ovl = home + "/Library/Application Support/Steam/Steam.AppBundle/Steam/Contents/MacOS/gameoverlayrenderer.dylib"
    if fm.isExecutableFile(atPath: ovl) { setenv("DYLD_INSERT_LIBRARIES", ovl, 0) }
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
p.executableURL = URL(fileURLWithPath: BIN)
p.arguments = Array(CommandLine.arguments.dropFirst())
try? Data().write(to: URL(fileURLWithPath: LOG))  // create/truncate, like the shell's >"$LOG"
if let log = FileHandle(forWritingAtPath: LOG) {
    p.standardOutput = log; p.standardError = log
    // emit resolution lines through the child's own handle (seek to end
    // first so the game appends after them instead of overwriting)
    log.seekToEndOfFile()
    for line in launchLog {
        log.write((line + "\n").data(using: .utf8)!)
    }
}
do { try p.run() } catch { alert("Noita failed to start", "\(error.localizedDescription)"); exit(1) }
// the display assertion rides beside the game: wrapping it in caffeinate would drop DYLD_* on the way in
let cp = Process()
cp.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
cp.arguments = ["-d", "-u", "-w", String(p.processIdentifier)]
try? cp.run()
p.waitUntilExit()
exit(p.terminationStatus)