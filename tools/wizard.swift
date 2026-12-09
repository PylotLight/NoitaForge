// tools/wizard.swift -- the native first-run wizard: the brain behind the glass window.
// It speaks exactly the line protocol the SwiftUI window always spoke ("@@" lines on stdout,
// one answer line on stdin) and writes the same build/wizard_progress.tsv, so replacing
// tools/first_run.sh with this binary changed the window's spawn path and nothing else.
// External macOS tools (hdiutil, innoextract, nm, lipo, codesign, sips, lsregister,
// caffeinate, ditto) are Process calls: system tools, not our scripts.
import Foundation
import Darwin
import AppKit

// ---------- paths (mirror the shell wizard this replaces) ----------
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
func run(_ args: [String], cwd: String? = nil, extraEnv: [String: String]? = nil, capture: Bool = true, stdin: String? = nil) -> ProcResult {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: args[0])
    p.arguments = Array(args.dropFirst())
    if let cwd { p.currentDirectoryURL = URL(fileURLWithPath: cwd) }
    if let extraEnv {
        var e = ProcessInfo.processInfo.environment
        for (k, v) in extraEnv { e[k] = v }
        p.environment = e
    }
    var inPipe: Pipe?
    if stdin != nil { inPipe = Pipe(); p.standardInput = inPipe }
    let out = Pipe(), err = Pipe()
    if capture { p.standardOutput = out; p.standardError = err }
    do { try p.run() } catch { die("spawn \(args[0]) failed: \(error.localizedDescription)") }
    if let stdin, let inPipe {
        inPipe.fileHandleForWriting.write(stdin.data(using: .utf8) ?? Data())
        inPipe.fileHandleForWriting.closeFile()
    }
    var o = Data(), e = Data()
    if capture {
        o = out.fileHandleForReading.readDataToEndOfFile()
        e = err.fileHandleForReading.readDataToEndOfFile()
    }
    p.waitUntilExit()
    return ProcResult(code: p.terminationStatus, out: String(data: o, encoding: .utf8) ?? "", err: String(data: e, encoding: .utf8) ?? "")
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
// In GUI mode a background thread pumps stdin into a mailbox, so the steam watcher can both
// wait on its 5-second tick and wake on the window's Continue button (the shell's read -t 5).
final class AnswerBox {
    private let c = NSCondition()
    private var line: String?
    private var closed = false
    func feed(_ s: String) { c.lock(); line = s; c.signal(); c.unlock() }
    func close() { c.lock(); closed = true; c.signal(); c.unlock() }
    func next(timeout: TimeInterval? = nil) -> String? {
        c.lock(); defer { c.unlock() }
        let deadline = timeout.map { Date().addingTimeInterval($0) }
        while line == nil && !closed {
            if let d = deadline { c.wait(until: d) } else { c.wait() }
        }
        if let l = line { line = nil; return l }
        if closed { return "__closed__" }
        return nil
    }
}
let answers = AnswerBox()
if PROTOCOL {
    Thread {
        while let l = readLine(strippingNewline: true) { answers.feed(l) }
        answers.close()
    }.start()
}
func readAnswer() -> String {  // one line on stdin; __closed__ when the window closed
    if PROTOCOL { return answers.next() ?? "__closed__" }
    return readLine(strippingNewline: true) ?? ""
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
var PINNED_BUILD = ""  // gog|steam, from the engine's game-build check in stepGame
var GAME_DIR = ""      // the resolved install, for the engine and the post-build signing block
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

// ---------- game acquisition (port of first_run.sh's helpers + step 2) ----------
let HOME = NSHomeDirectory()
let GAME_PERSIST = HOME + "/Library/Application Support/noitaforge/game"
let STEAM_DEPOT_DIRS = [
    HOME + "/Library/Application Support/Steam/Steam.AppBundle/Steam/Contents/MacOS/steamapps/content/app_881100/depot_881101",
    HOME + "/Library/Application Support/Steam/steamapps/content/app_881100/depot_881101"]

func steamInstalled() -> Bool {
    fileExists("/Applications/Steam.app") || fileExists(HOME + "/Library/Application Support/Steam")
}

// The user's logged-in Steam client does the download through its console: no steamcmd, no
// password anywhere in this app. Opens Steam ready, hands the paste command to the glass
// window (copy button, live status, Continue), then only watches until noita.exe lands.
func steamDownload() -> String? {
    guard steamInstalled() else { say("no Steam install found on this machine"); return nil }
    if run(["/usr/bin/pgrep", "-f", "MacOS/steam_osx"]).code != 0 {
        say("starting Steam (a first launch takes a moment)...")
        _ = run(["/usr/bin/open", "-a", "Steam"])
        Thread.sleep(forTimeInterval: 12)
    }
    let cmd = "download_depot 881100 881101"
    _ = run(["/usr/bin/pbcopy"], stdin: cmd)
    if NSWorkspace.shared.open(URL(string: "steam://open/console")!) == false {
        say("could not open steam://open/console")
    }
    var waited = 0
    var last = ""
    if PROTOCOL {
        protocolOut("steam", cmd)
        protocolOut("steamstat", "waiting for the download to start...")
    } else {
        say("Steam's console is open (the CONSOLE tab of the Steam window). The command")
        say("'download_depot 881100 881101' is on the clipboard: paste it there (Cmd+V, Enter).")
        say("From now on this step only watches the download -- no further input from you needed.")
    }
    while waited < 1800 {
        for d in STEAM_DEPOT_DIRS where fileExists(d + "/noita.exe") {
            say("depot downloaded: \(d)")
            if PROTOCOL { protocolOut("steamclosed", "") }
            return d
        }
        var sig = "watching the download..."
        let du = run(["/usr/bin/du", "-sm"] + STEAM_DEPOT_DIRS)
        var total = 0
        for line in du.out.split(separator: "\n") {
            if let n = line.split(separator: " ").first.flatMap({ Int($0) }) { total += n }
        }
        if total > 0 { sig = "download in progress: \(total) MB so far" }
        if PROTOCOL && sig != last { protocolOut("steamstat", sig); last = sig }
        if PROTOCOL {
            if answers.next(timeout: 5) == "done" {
                protocolOut("steamstat", "continue pressed: no depot on disk yet -- still watching")
            }
        } else {
            Thread.sleep(forTimeInterval: 5)
        }
        waited += 5
    }
    if PROTOCOL { protocolOut("steamclosed", "") }
    say("gave up watching after 30 min. The download may still be running in Steam: let it finish")
    say("and re-run this app -- it finds a finished depot copy on disk and carries on.")
    return nil
}

// The game dir, the way tools/noitaforge_env.sh resolves it: env (with alias) -> the one-line
// pointer file -> nothing (the engine's default is the wizard's last resort, not a found install).
func resolveGameDir() -> String {
    for k in ["NOITAFORGE_GAME_DIR", "NOITA_DIR"] {
        if let e = envAll[k], !e.isEmpty { return e }
    }
    if let p = try? String(contentsOfFile: HOME + "/Library/Application Support/noitaforge/noita", encoding: .utf8) {
        let t = p.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { return t }
    }
    return ""
}

func stepGame() {
    var GAME = GAME_ARG.isEmpty ? resolveGameDir() : GAME_ARG
    var DEPOT = false
    progress("game", "running")
    // A GOG offline installer given up front: unpack it (the download itself needs your
    // gog.com account, so it stays with you) instead of asking for a folder afterwards.
    if !GOG_ARG.isEmpty {
        guard let inno = innoextract() else { die("innoextract missing: run tools/build_innoextract.sh") }
        guard fileExists(GOG_ARG) else { die("no file at \(GOG_ARG)") }
        let target = GAME_ARG.isEmpty ? GAME_PERSIST : GAME_ARG
        say("unpacking \(GOG_ARG) into \(target)")
        // Output streams: innoextract names every file it extracts, and the window's log pane is
        // where a multi-minute unpack should be visible (and capture would hold it all in RAM).
        // -d is innoextract's output directory; -e is its extract action (the shell era passed the
        // target as a second installer and always failed -- the GOG route had never run).
        if run([inno, "-e", "-d", target, "-g", GOG_ARG], capture: false).code != 0 { die("innoextract failed") }
        GAME = target
    }
    if (GAME.isEmpty || !fileExists(GAME + "/noita.exe")) && GOG_ARG.isEmpty {
        // Context first: how should the game arrive? Only the Steam route can make use of a
        // download already in Steam's content cache, so the depot question lives under it.
        var route = ""
        if STEAM_DEPOT { route = "steam" } else {
            say("no Noita install found yet. The app uses YOUR licensed copy; nothing is redistributed.")
            if NI { die("set NOITAFORGE_GAME_DIR, or pass --game-dir DIR / --gog INSTALLER / --steam-depot (see README)") }
            route = choice("How should NoitaForge get Noita for you? Steam: your logged-in client does the download (you paste one command). GOG: you hand over an offline installer from gog.com.", ["Steam", "GOG"]).lowercased()
        }
        switch route {
        case "steam":
            guard steamInstalled() else { die("Steam does not appear to be installed on this Mac: install it from steam.com, or re-run and pick another route") }
            for d in STEAM_DEPOT_DIRS where fileExists(d + "/noita.exe") {
                say("Steam depot copy already on disk at \(d)")
                if NI || YES || confirm("You chose Steam, and Steam has already finished a Noita download on this Mac. The finished files are here:\n\(d)\nUse them as your game folder?\n(Copies and verifies them first. No downloads a fresh copy.)") { GAME = d; DEPOT = true }
                break
            }
            if GAME.isEmpty || !fileExists(GAME + "/noita.exe") {
                guard let d = steamDownload() else { die("Steam download did not complete; re-run with --steam-depot when ready") }
                GAME = d; DEPOT = true
            }
        case "gog":
            guard let inno = innoextract() else { die("innoextract missing: run tools/build_innoextract.sh") }
            let pick = pickFile("Choose Noita's GOG offline installer (.exe or .zip)")
            guard fileExists(pick) else { die("no file at '\(pick)'") }
            if run([inno, "-e", "-d", GAME_PERSIST, "-g", pick], capture: false).code != 0 { die("innoextract failed") }
            GAME = GAME_PERSIST
        default:
            die("setup stopped: no game source chosen (re-run this app when you are ready)")
        }
    }
    // Depots are download caches Steam/steamcmd may clean: move the chosen one somewhere permanent.
    if DEPOT && !fileExists(GAME_PERSIST + "/noita.exe") {
        say("copying the depot to \(GAME_PERSIST) (Steam may clean its download caches)")
        if run(["/usr/bin/ditto", GAME, GAME_PERSIST]).code != 0 { die("ditto failed") }
        GAME = GAME_PERSIST
    }
    progress("game", "done")
    // Pass the game dir explicitly: the engine resolves env -> pointer -> default on its own,
    // and with no pointer on a fresh machine it would look at the default dir and reject a
    // perfectly good build.
    let r = run([ENGINE, "game-build"], extraEnv: ["NOITAFORGE_GAME_DIR": GAME])
    let build = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
    guard build == "gog" || build == "steam" else {
        say("this noita.exe is not one of the two verified builds (Noita, Build Jan 25 2025, GOG or Steam).")
        say("fix: Steam -> Library -> Noita -> Properties -> Installed Files -> Verify integrity")
        say("(and leave any beta branch); GOG -> download the current offline installer from gog.com.")
        die("\(GAME)/noita.exe is not a supported build (Noita, Build Jan 25 2025, GOG or Steam)")
    }
    PINNED_BUILD = build
    GAME_DIR = GAME
    say("game: \(GAME) (supported \(build) build, Jan 25 2025)")
    try? FileManager.default.createDirectory(atPath: HOME + "/Library/Application Support/noitaforge", withIntermediateDirectories: true)
    try? (GAME + "\n").write(toFile: HOME + "/Library/Application Support/noitaforge/noita", atomically: true, encoding: .utf8)
    say("game dir recorded in ~/Library/Application Support/noitaforge/noita")
}
// ---------- sound (port of setup_fmod.sh) ----------
func installFmod(_ dmg: String) -> Bool {
    guard fileExists(dmg) else {
        say("no FMOD installer at \(dmg) (download the FMOD Engine for Mac from fmod.com)")
        return false
    }
    // macOS hides protected folders (~/Downloads, ~/Desktop, ~/Documents) from apps without
    // access; say so plainly instead of failing with a bare read error.
    let fh = FileHandle(forReadingAtPath: dmg)
    guard fh != nil, (try? fh?.read(upToCount: 1)) != nil else {
        say("cannot read \(dmg): macOS hides protected folders (~/Downloads, ~/Desktop, ~/Documents)")
        say("from apps without access. Grant it under System Settings > Privacy & Security >")
        say("Files and Folders, or move the dmg somewhere else and pick it again.")
        return false
    }
    let DST = ROOT + "/build/fmod_api"
    if DST.hasPrefix(ROOT + "/") {
        // inside a repo the destination must be gitignored (never commit FMOD)
        if run(["/usr/bin/git", "check-ignore", "-q", DST], cwd: ROOT).code != 0 {
            say("refusing: \(DST) is inside the repo but not gitignored")
            return false
        }
    }
    let mnt = NSTemporaryDirectory() + "fmod.XXXXXX" + String(UUID().uuidString.prefix(6))
    try? FileManager.default.createDirectory(atPath: mnt, withIntermediateDirectories: true)
    defer {
        _ = run(["/usr/bin/hdiutil", "detach", "-quiet", mnt])
        try? FileManager.default.removeItem(atPath: mnt)
    }
    let at = run(["/usr/bin/hdiutil", "attach", "-readonly", "-nobrowse", "-noverify", "-mountpoint", mnt, dmg])
    guard at.code == 0 else {
        say("hdiutil could not mount \(dmg):")
        say(at.out.trimmingCharacters(in: .whitespacesAndNewlines) + at.err)
        return false
    }
    let api = mnt + "/FMOD Programmers API/api"
    guard FileManager.default.fileExists(atPath: api) else {
        say("\(dmg) has no 'FMOD Programmers API/api'")
        return false
    }
    try? FileManager.default.createDirectory(atPath: DST + "/lib", withIntermediateDirectories: true)
    try? FileManager.default.createDirectory(atPath: DST + "/inc", withIntermediateDirectories: true)
    for (src, dst) in [(api + "/core/lib/libfmod.dylib", DST + "/lib/libfmod.dylib"),
                       (api + "/studio/lib/libfmodstudio.dylib", DST + "/lib/libfmodstudio.dylib")] {
        try? FileManager.default.removeItem(atPath: dst)
        guard (try? FileManager.default.copyItem(atPath: src, toPath: dst)) != nil else {
            say("copy failed: \(src)")
            return false
        }
    }
    for inc in [api + "/core/inc", api + "/studio/inc"] {
        guard let files = try? FileManager.default.contentsOfDirectory(atPath: inc) else { continue }
        for f in files where f.hasSuffix(".h") {
            try? FileManager.default.removeItem(atPath: DST + "/inc/" + f)
            try? FileManager.default.copyItem(atPath: inc + "/" + f, toPath: DST + "/inc/" + f)
        }
    }
    let hdr = (try? String(contentsOfFile: DST + "/inc/fmod_common.h", encoding: .utf8)) ?? ""
    var version = ""
    for line in hdr.split(separator: "\n") where line.hasPrefix("#define FMOD_VERSION 0x") {
        version = String(line.dropFirst("#define FMOD_VERSION 0x".count)).trimmingCharacters(in: .whitespaces)
    }
    guard version.count == 6, version.hasPrefix("000201") else {
        say("FMOD_VERSION 0x\(version): expected 2.01.x (0x000201xx)")
        return false
    }
    for lib in ["libfmod.dylib", "libfmodstudio.dylib"] {
        let arch = run(["/usr/bin/lipo", "-archs", DST + "/lib/" + lib]).out
        guard arch.split(separator: " ").contains("arm64") else { say("\(lib) has no arm64 slice"); return false }
    }
    say("FMOD 0x\(version): \(dmg) -> \(DST)")
    return true
}

func stepSound() {
    if fileExists(ROOT + "/build/fmod_api/lib/libfmodstudio.dylib") {
        say("sound: FMOD dylibs present"); progress("sound", "done"); return
    }
    say("sound is required: FMOD's licence blocks bundling, so the Mac installer is a one-time download of yours (fmod.com, free account, FMOD Studio API 2.01.x).")
    if !FMOD_ARG.isEmpty {
        guard fileExists(FMOD_ARG) else { die("no file at \(FMOD_ARG)") }
        guard installFmod(FMOD_ARG) else { die("setup_fmod failed") }
        progress("sound", "done"); return
    }
    if YES || NI {
        say("sound: skipped (silent stub; pick the FMOD dmg under Advanced later for audio)")
        progress("sound", "skipped"); return
    }
    // Audio always: no skip. The card repeats until a real installer is chosen; closing the
    // window stays the only way out.
    var dmg = ""
    while true {
        dmg = explain("Set up sound now?",
                      "Required: Noita's audio runs through FMOD Studio, and its licence blocks us from bundling the Mac libraries. Nothing has been downloaded for this step yet. Three steps: 1) open the download page and sign in (free account); 2) download the Mac installer for FMOD Studio API 2.01.x (fmodstudioapi20123mac-installer.dmg); 3) choose that file here. The game plays silent until you do.",
                      "https://www.fmod.com/download", "dmg", true)
        if dmg == "__closed__" { die("window closed during the sound step") }
        if dmg.isEmpty { say("sound is required: choose the FMOD installer when the card is ready"); continue }
        if fileExists(dmg) { break }
        say("no file at \(dmg); choose the FMOD installer")
    }
    if installFmod(dmg) { progress("sound", "done") } else { progress("sound", "failed") }
}

// ---------- Steam features (port of setup_steam.sh) ----------
func installSteam(_ src: String) -> Bool {
    guard fileExists(src) else { say("no file at \(src)"); return false }
    let arch = run(["/usr/bin/lipo", "-archs", src]).out
    guard arch.split(separator: " ").contains("arm64") else {
        say("\(src) has no arm64 code (\(arch)): use the dylib from Steamworks SDK 1.52 or later")
        return false
    }
    let syms = run(["/usr/bin/nm", "-gU", "-arch", "arm64", src]).out
    let lines = syms.split(separator: "\n").map(String.init)
    func has(_ s: String) -> Bool { lines.contains { $0.hasSuffix(" " + s) } }
    guard has("SteamAPI_Init") || has("SteamAPI_InitSafe") else {
        say("\(src) has neither SteamAPI_Init nor SteamAPI_InitSafe: not a Steamworks SDK mac library")
        return false
    }
    for s in ["SteamInternal_FindOrCreateUserInterface", "SteamAPI_ManualDispatch_GetNextCallback"] where !has(s) {
        say("\(src) has no \(s): not a Steamworks SDK redistributable mac library?")
        return false
    }
    let dst = ROOT + "/build/steam_api"
    try? FileManager.default.createDirectory(atPath: dst, withIntermediateDirectories: true)
    try? FileManager.default.removeItem(atPath: dst + "/libsteam_api.dylib")
    guard (try? FileManager.default.copyItem(atPath: src, toPath: dst + "/libsteam_api.dylib")) != nil else {
        say("copy failed: \(src)")
        return false
    }
    say("libsteam_api (\(arch)): \(src) -> build/steam_api")
    return true
}

func stepSteam() {
    guard PINNED_BUILD == "steam", !fileExists(ROOT + "/build/steam_api/libsteam_api.dylib") else {
        say("steam: dylib present, or GOG build (not needed)"); progress("steam", "done"); return
    }
    if !STEAM_DYLIB.isEmpty {
        guard installSteam(STEAM_DYLIB) else { die("setup_steam failed") }
        progress("steam", "done"); return
    }
    if YES || NI {
        say("steam: offline (silent stub); pass --steam-dylib or pick the dylib under Advanced later for Steam features")
        progress("steam", "skipped"); return
    }
    let dy = explain("Set up Steam features now?",
                     "Optional: achievements, the overlay and cloud saves. You need one file, libsteam_api.dylib. 1) Open the download page -- the public SDK mirror needs no account; or sign in at partner.steamgames.com (free) and download the Steamworks SDK. 2) The Mac library is libsteam_api.dylib under redistributable_bin/osx -- inside the SDK zip that is sdk/redistributable_bin/osx. 3) Choose it here. Skipping plays fully offline.",
                     "https://github.com/rlabrecque/SteamworksSDK/tree/main/redistributable_bin/osx", "dylib", false)
    if dy.isEmpty {
        say("steam: offline (add Steam features later from the Steam dylib button under Advanced)")
        progress("steam", "skipped")
    } else if fileExists(dy) {
        if installSteam(dy) { progress("steam", "done") } else { progress("steam", "failed") }
    } else {
        die("no file at \(dy)")
    }
}
// ---------- build (last): lift + compile + link the derived core from the user's exe ----------
func stepBuild() {
    let bin = ROOT + "/build/noitaforge"
    // The runtime is lifted from a specific noita.exe: switching installs (Steam -> GOG) changes
    // the exe, and a binary built from the old one must not pass as up to date.
    let shaNow = run(["/usr/bin/shasum", "-a", "256", GAME_DIR + "/noita.exe"]).out
        .split(separator: " ").first.map(String.init) ?? ""
    let keyFile = ROOT + "/build/noita/exe.sha256"
    let recSha = (try? String(contentsOfFile: keyFile, encoding: .utf8))?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if FileManager.default.isExecutableFile(atPath: bin) {
        // stale when any runtime source is newer than the binary
        let binDate = (try? FileManager.default.attributesOfItem(atPath: bin)[.modificationDate]) as? Date
        var stale: String? = nil
        if let en = FileManager.default.enumerator(atPath: ROOT + "/runtime") {
            for case let f as String in en where f.hasSuffix(".c") {
                let p = ROOT + "/runtime/" + f
                if let d = (try? FileManager.default.attributesOfItem(atPath: p)[.modificationDate]) as? Date,
                   let bd = binDate, d > bd { stale = p; break }
            }
        }
        if stale == nil && !recSha.isEmpty && recSha != shaNow {
            say("build: noita.exe changed since the last build; rebuilding from it")
            stale = "exe sha"
        }
        if stale == nil && recSha.isEmpty && !shaNow.isEmpty {
            try? FileManager.default.createDirectory(atPath: ROOT + "/build/noita", withIntermediateDirectories: true)
            try? (shaNow + "\n").write(toFile: keyFile, atomically: true, encoding: .utf8)
        }
        if stale == nil {
            say("build: up to date")
        } else {
            say("build: stale (\(stale!)), rebuilding")
            if NI { die("run: tools/noitaforge.sh build") }
            progress("build", "running")
            let r = run([ENGINE, "build", "--no-harness"], extraEnv: ["NOITAFORGE_GAME_DIR": GAME_DIR], capture: false)
            if r.code != 0 { progress("build", "failed"); die("build failed") }
        }
    } else {
        if NI { die("run: tools/noitaforge.sh build") }
        say("building the runtime from your files (a few minutes; the window stays responsive).")
        // The engine's analysis caches are per noita.exe: drop them when the exe changes.
        let sha = shaNow
        let old = recSha
        if old != sha {
            try? FileManager.default.removeItem(atPath: ROOT + "/build/noita")
            try? FileManager.default.createDirectory(atPath: ROOT + "/build/noita", withIntermediateDirectories: true)
            try? (sha + "\n").write(toFile: keyFile, atomically: true, encoding: .utf8)
        }
        progress("build", "running")
        let r = run([ENGINE, "build", "--no-harness"], extraEnv: ["NOITAFORGE_GAME_DIR": GAME_DIR], capture: false)
        if r.code != 0 { progress("build", "failed"); die("build failed") }
    }
    progress("build", "done")

    // Inside an app bundle: repoint the built binary's SDL paths at the bundle's Frameworks and
    // ad-hoc sign it (Apple silicon refuses to run it otherwise); sdl2-compat dlopens SDL3 by
    // @loader_path, so that dylib sits next to the binary.
    if fileExists(PIPE + "/../../Info.plist") {
        let C = ((PIPE + "/../..") as NSString).standardizingPath
        var sdlLines: [String] = []
        for raw in run(["/usr/bin/otool", "-L", bin]).out.split(separator: "\n") {
            let first = raw.split(separator: " ").first.map(String.init) ?? ""
            if first.contains("libSDL") { sdlLines.append(first) }
        }
        for l in sdlLines {
            let b = (l as NSString).lastPathComponent
            _ = run(["/usr/bin/install_name_tool", "-change", l, "@loader_path/" + b, bin])
            if fileExists(C + "/Frameworks/" + b) {
                try? FileManager.default.removeItem(atPath: ROOT + "/build/" + b)
                try? FileManager.default.copyItem(atPath: C + "/Frameworks/" + b, toPath: ROOT + "/build/" + b)
            }
        }
        if fileExists(C + "/Frameworks/libSDL3.dylib") {
            try? FileManager.default.removeItem(atPath: ROOT + "/build/libSDL3.dylib")
            try? FileManager.default.copyItem(atPath: C + "/Frameworks/libSDL3.dylib", toPath: ROOT + "/build/libSDL3.dylib")
        }
        let sg = run(["/usr/bin/codesign", "-s", "-", "-f", bin])
        if sg.code != 0 { die("codesign \(bin) failed") }
    }
}
// ---------- install: the game as its own app in ~/Applications ----------
// The app's own Inno Setup unpacker: the vendored, compiled binary when the bundle carries it,
// else a system one. Nothing about the GOG route is installed by hand.
func innoextract() -> String? {
    let bundled = ROOT + "/build/native/innoextract"
    if FileManager.default.isExecutableFile(atPath: bundled) { return bundled }
    return which("innoextract")
}

func firstMatch(_ dir: String, prefix: String, suffix: String) -> String? {
    guard let files = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return nil }
    return files.first { $0.hasPrefix(prefix) && $0.hasSuffix(suffix) }.map { dir + "/" + $0 }
}

func stepInstall() {
    say("installing Noita.app into ~/Applications")
    progress("install", "running")
    let app = envAll["GAME_APP"] ?? (HOME + "/Applications/Noita.app")
    let C = app + "/Contents"
    let BUILD = C + "/Resources/pipeline/build"
    let launcher = ROOT + "/build/native/Launcher"
    guard FileManager.default.isExecutableFile(atPath: launcher) else {
        progress("install", "failed"); die("no native launcher at \(launcher): run tools/build_setup_gui.sh")
    }
    let bin = PIPE + "/build/noitaforge"
    guard FileManager.default.isExecutableFile(atPath: bin) else {
        progress("install", "failed"); die("no built runtime at \(bin) -- run the setup wizard first")
    }
    try? FileManager.default.removeItem(atPath: app)
    try? FileManager.default.createDirectory(atPath: C + "/MacOS", withIntermediateDirectories: true)
    try? FileManager.default.createDirectory(atPath: BUILD, withIntermediateDirectories: true)
    try? FileManager.default.removeItem(atPath: BUILD + "/noitaforge")
    guard (try? FileManager.default.copyItem(atPath: bin, toPath: BUILD + "/noitaforge")) != nil else {
        progress("install", "failed"); die("copy of the runtime failed")
    }
    // The runtime, and the dylibs it loads at @loader_path (next to it).
    for f in (try? FileManager.default.contentsOfDirectory(atPath: PIPE + "/build")) ?? []
        where (f.hasPrefix("libSDL2-") && f.hasSuffix(".dylib")) || f == "libSDL3.dylib" {
        try? FileManager.default.removeItem(atPath: BUILD + "/" + f)
        try? FileManager.default.copyItem(atPath: PIPE + "/build/" + f, toPath: BUILD + "/" + f)
    }
    // FMOD and Steamworks are optional; the runtime finds them relative to the binary
    // (<exe dir>/fmod_api/lib, <exe dir>/steam_api), so mirror that layout when present.
    if FileManager.default.fileExists(atPath: PIPE + "/build/fmod_api/lib") {
        try? FileManager.default.createDirectory(atPath: BUILD + "/fmod_api/lib", withIntermediateDirectories: true)
        for f in (try? FileManager.default.contentsOfDirectory(atPath: PIPE + "/build/fmod_api/lib")) ?? []
            where f.hasPrefix("libfmod") && f.hasSuffix(".dylib") {
            try? FileManager.default.removeItem(atPath: BUILD + "/fmod_api/lib/" + f)
            try? FileManager.default.copyItem(atPath: PIPE + "/build/fmod_api/lib/" + f, toPath: BUILD + "/fmod_api/lib/" + f)
        }
    }
    if FileManager.default.fileExists(atPath: PIPE + "/build/steam_api/libsteam_api.dylib") {
        try? FileManager.default.createDirectory(atPath: BUILD + "/steam_api", withIntermediateDirectories: true)
        try? FileManager.default.removeItem(atPath: BUILD + "/steam_api/libsteam_api.dylib")
        try? FileManager.default.copyItem(atPath: PIPE + "/build/steam_api/libsteam_api.dylib", toPath: BUILD + "/steam_api/libsteam_api.dylib")
    }
    _ = run(["/usr/bin/codesign", "-s", "-", "-f", BUILD + "/noitaforge"])

    // The icon: the game's own app icon, taken from the install's assets when one is there (the
    // same sources the distributable bundle uses); with no game icon in the install, the
    // NoitaForge mark.
    let D = GAME_DIR.isEmpty ? resolveGameDir() : GAME_DIR
    var iconDone = false
    for icon in [firstMatch(D, prefix: "goggame-", suffix: ".ico"),
                 firstMatch(D + "/app", prefix: "goggame-", suffix: ".ico"),
                 D + "/data/icon.bmp"].compactMap({ $0 }) {
        if run(["/usr/bin/sips", "-z", "256", "256", "-s", "format", "icns", icon,
                "--out", C + "/Resources/Noita.icns"]).code == 0 { iconDone = true }
        break
    }
    if !iconDone {
        for tryPath in [PIPE + "/../../Resources/NoitaForge.icns", ROOT + "/assets/NoitaForge.icns"] {
            if FileManager.default.fileExists(atPath: tryPath) {
                try? FileManager.default.removeItem(atPath: C + "/Resources/Noita.icns")
                try? FileManager.default.copyItem(atPath: tryPath, toPath: C + "/Resources/Noita.icns")
                break
            }
        }
    }

    let ver = run(["/usr/bin/git", "rev-parse", "--short", "HEAD"], cwd: rootGuess).out
        .trimmingCharacters(in: .whitespacesAndNewlines)
    let version = ver.isEmpty ? "dev" : ver
    let plist = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
        <key>CFBundleExecutable</key><string>Noita</string>
        <key>CFBundleIdentifier</key><string>local.noitaforge.Noita</string>
        <key>CFBundleName</key><string>Noita</string>
        <key>CFBundleIconFile</key><string>Noita</string>
        <key>CFBundleDisplayName</key><string>Noita</string>
        <key>CFBundlePackageType</key><string>APPL</string>
        <key>CFBundleShortVersionString</key><string>\(version)</string>
        <key>CFBundleVersion</key><string>1</string>
        <key>LSMinimumSystemVersion</key><string>14.0</string>
        <key>NSHighResolutionCapable</key><true/>
    </dict>
    </plist>

    """
    try? plist.write(toFile: C + "/Info.plist", atomically: true, encoding: .utf8)
    // The game's executable is the same native launcher the setup bundle ships: no bash, and no
    // name that can resolve to the launcher itself.
    try? FileManager.default.removeItem(atPath: C + "/MacOS/Noita")
    guard (try? FileManager.default.copyItem(atPath: launcher, toPath: C + "/MacOS/Noita")) != nil else {
        progress("install", "failed"); die("copy of the launcher failed")
    }
    try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: C + "/MacOS/Noita")
    // Let LaunchServices see it now, so Launchpad/Spotlight list it without a login restart.
    _ = run(["/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister", "-f", app])
    progress("install", "done")
    say("Noita.app installed at \(app)")
}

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