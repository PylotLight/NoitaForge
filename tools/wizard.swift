import Foundation
import Darwin
import AppKit
import UniformTypeIdentifiers

// The companion needs file paths, including for installers too large to read
// into its UI process. Use a native panel and return only the chosen path.
if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--pick" {
    let kind = CommandLine.arguments[2]
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let panel = NSOpenPanel()
    panel.canChooseDirectories = kind == "folder"
    panel.canChooseFiles = !panel.canChooseDirectories
    switch kind {
    case "folder": panel.message = "Choose the Noita folder containing noita.exe."
    case "gog":
        panel.message = "Choose Noita’s GOG offline installer."
        panel.allowedContentTypes = [UTType(filenameExtension: "exe"), .zip].compactMap { $0 }
    case "fmod":
        panel.message = "Choose the FMOD Studio API 2.01.x Mac installer."
        if let dmg = UTType(filenameExtension: "dmg") { panel.allowedContentTypes = [dmg] }
    default: exit(2)
    }
    app.activate()
    if panel.runModal() == .OK, let url = panel.url { print(url.path) }
    exit(0)
}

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
let HOME = envAll["HOME"] ?? NSHomeDirectory()
let GUIDED = CommandLine.arguments.dropFirst().contains("--guided")
let support = HOME + "/Library/Application Support/noitaforge"
let bundledContents = GUIDED ? envAll["NOITAFORGE_SETUP_CONTENTS"] : nil
let PIPE = bundledContents == nil
    ? (envAll["NOITAFORGE_PIPELINE"].map { ($0 as NSString).standardizingPath } ?? rootGuess)
    : support + "/nsh-setup/pipeline"
let ROOT = bundledContents != nil || FileManager.default.fileExists(atPath: PIPE + "/runtime") ? PIPE : rootGuess
let NI = (envAll["NOITAFORGE_NONINTERACTIVE"] ?? "0") == "1"
let PROTOCOL = GUIDED || (envAll["NOITAFORGE_GUI_PROTOCOL"] ?? "0") == "1"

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

var GAME_ARG = "", FMOD_ARG = "", GOG_ARG = "", STEAM_DYLIB = ""
var STEAM_DEPOT = false, YES = false
var PINNED_BUILD = ""  // gog|steam, from the engine's game-build check in stepGame
var GAME_DIR = ""      // the resolved install, for the engine and the post-build signing block

// Honor an inherited $HOME (tests/sandboxed first-install runs); normal
// launches inherit the login home, so this changes nothing for users.
let GAME_PERSIST = HOME + "/Library/Application Support/noitaforge/game"
let recordedEnvironmentGame = (try? String(contentsOfFile: HOME + "/Library/Application Support/noitaforge/noita", encoding: .utf8))?
    .replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "") ?? ""
let environmentGame = envAll["NOITAFORGE_GAME_DIR"].flatMap { $0.isEmpty ? nil : $0 }
    ?? envAll["NOITA_DIR"].flatMap { $0.isEmpty ? nil : $0 }
    ?? (recordedEnvironmentGame.isEmpty ? GAME_PERSIST : recordedEnvironmentGame)
let environmentSave = envAll["NOITAFORGE_SAVE"].flatMap { $0.isEmpty ? nil : $0 }
    ?? HOME + "/Library/Application Support/noitaforge/AppData/LocalLow/Nolla_Games_Noita"
setenv("NOITAFORGE_GAME_DIR", environmentGame.hasPrefix("/") ? environmentGame : ROOT + "/" + environmentGame, 1)
setenv("NOITAFORGE_SAVE", environmentSave.hasPrefix("/") ? environmentSave : ROOT + "/" + environmentSave, 1)
setenv("NOITAFORGE_ROOT", ROOT, 1)
let STEAM_DEPOT_DIRS = [
    HOME + "/Library/Application Support/Steam/Steam.AppBundle/Steam/Contents/MacOS/steamapps/content/app_881100/depot_881101",
    HOME + "/Library/Application Support/Steam/steamapps/content/app_881100/depot_881101"]

func steamInstalled() -> Bool {
    NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.valvesoftware.steam") != nil
        || fileExists("/Applications/Steam.app/Contents/MacOS/steam_osx")
        || fileExists(HOME + "/Applications/Steam.app/Contents/MacOS/steam_osx")
}

let steamCommand = "download_depot 881100 881101"

func openSteamConsole() -> Bool {
    let clipboard = NSPasteboard.general
    clipboard.clearContents()
    clipboard.setString(steamCommand, forType: .string)
    return NSWorkspace.shared.open(URL(string: "steam://open/console")!)
}

func completedSteamDepot() -> String? {
    let log = HOME + "/Library/Application Support/Steam/logs/console_log.txt"
    guard let handle = FileHandle(forReadingAtPath: log) else { return nil }
    defer { try? handle.close() }
    do {
        let tailSize: UInt64 = 256 * 1024
        let size = try handle.seekToEnd()
        try handle.seek(toOffset: size > tailSize ? size - tailSize : 0)
        let tail = try handle.read(upToCount: Int(tailSize)) ?? Data()
        for line in String(decoding: tail, as: UTF8.self).split(whereSeparator: \.isNewline).reversed() {
            // Steam can leave a previously downloaded directory in place during
            // a new download. A newer start supersedes the older completion.
            if line.contains("Downloading depot 881101 (") { return nil }
            guard line.contains("Depot download complete :"),
                  let path = line.split(separator: "\"").dropFirst().first else { continue }
            let dir = String(path).replacingOccurrences(of: "\\", with: "/")
            guard STEAM_DEPOT_DIRS.contains(dir) else { continue }
            return ["noita.exe", "msvcp120.dll", "data/data.wak"].allSatisfy { fileExists(dir + "/" + $0) }
                ? dir : nil
        }
    } catch {
        return nil
    }
    return nil
}

func availableSteamDepot() -> String? {
    if GUIDED { return completedSteamDepot() }
    return STEAM_DEPOT_DIRS.first { fileExists($0 + "/noita.exe") }
}

let args = Array(CommandLine.arguments.dropFirst())
let standaloneFMOD = args.first == "--install-fmod"
if standaloneFMOD && args.count != 2 { die("--install-fmod needs a disk image path") }
if args == ["--steam-status"] {
    if completedSteamDepot() != nil { print("downloaded") }
    else if steamInstalled() { print("installed") }
    else { print("missing") }
    exit(0)
}
if args == ["--watch-steam-download"] {
    let deadline = Date().addingTimeInterval(30 * 60)
    while completedSteamDepot() == nil {
        guard Date() < deadline else { die("Still waiting for Steam. Check the Steam console and try again.") }
        Thread.sleep(forTimeInterval: 2)
    }
    exit(0)
}
if args == ["--open-steam-console"] {
    guard steamInstalled() else { die("Steam is not installed.") }
    guard openSteamConsole() else { die("Could not open the Steam console. Open Steam and try again.") }
    exit(0)
}
if args == ["--reset-workshop"] {
    let fm = FileManager.default
    let acf = HOME + "/Library/Application Support/Steam/steamapps/workshop/appworkshop_881100.acf"
    guard fm.fileExists(atPath: acf) else {
        print("No workshop manifest to reset.")
        exit(0)
    }
    func steamRunning() -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        p.arguments = ["-f", "MacOS/steam_osx"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }
    if steamRunning() {
        let q = run(["/usr/bin/osascript", "-e", "tell application \"Steam\" to quit"])
        guard q.code == 0 else {
            die("could not ask Steam to quit: \(q.err.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        var waited = 0
        while steamRunning() && waited < 60 {
            Thread.sleep(forTimeInterval: 0.5)
            waited += 1
        }
        guard !steamRunning() else {
            die("Steam did not quit within 30 seconds. Quit Steam, then try again.")
        }
    }
    let backups = support + "/backups"
    do {
        try fm.createDirectory(atPath: backups, withIntermediateDirectories: true)
        let stamp = Int(Date().timeIntervalSince1970)
        var backup = backups + "/appworkshop_881100-\(stamp).acf"
        var suffix = 1
        while fm.fileExists(atPath: backup) {
            backup = backups + "/appworkshop_881100-\(stamp)-\(suffix).acf"
            suffix += 1
        }
        try fm.moveItem(atPath: acf, toPath: backup)
        _ = run(["/usr/bin/open", "-a", "Steam"])
        print("backup: \(backup)")
        exit(0)
    } catch {
        die("could not reset the workshop manifest: \(error.localizedDescription)")
    }
}

var i = standaloneFMOD ? args.count : 0
while i < args.count {
    switch args[i] {
    case "--game-dir": i += 1; if i == args.count { die("--game-dir needs a path") }; GAME_ARG = args[i]
    case "--fmod": i += 1; if i == args.count { die("--fmod needs a path") }; FMOD_ARG = args[i]
    case "--gog": i += 1; if i == args.count { die("--gog needs a path") }; GOG_ARG = args[i]
    case "--steam-dylib": i += 1; if i == args.count { die("--steam-dylib needs a path") }; STEAM_DYLIB = args[i]
    case "--steam-depot": STEAM_DEPOT = true
    case "--guided": break
    case "-y", "--yes": YES = true
    default: die("unknown argument: \(args[i])")
    }
    i += 1
}

func steamDownload() -> String? {
    guard steamInstalled() else { say("no Steam install found on this machine"); return nil }
    if run(["/usr/bin/pgrep", "-f", "MacOS/steam_osx"]).code != 0 {
        say("starting Steam (a first launch takes a moment)...")
        _ = run(["/usr/bin/open", "-a", "Steam"])
        Thread.sleep(forTimeInterval: 12)
    }
    if !openSteamConsole() {
        say("could not open steam://open/console")
    }
    var waited = 0
    var last = ""
    if PROTOCOL {
        protocolOut("steam", steamCommand)
        protocolOut("steamstat", "waiting for the download to start...")
    } else {
        say("Steam's console is open (the CONSOLE tab of the Steam window). The command")
        say("'download_depot 881100 881101' is on the clipboard: paste it there (Cmd+V, Enter).")
        say("From now on this step only watches the download -- no further input from you needed.")
    }
    while waited < 1800 {
        if let d = availableSteamDepot() {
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

func resolveGameDir() -> String {
    environmentGame.hasPrefix("/") ? environmentGame : ROOT + "/" + environmentGame
}

func stepGame() {
    var GAME = GAME_ARG.isEmpty ? resolveGameDir() : GAME_ARG
    if GUIDED && STEAM_DEPOT { GAME = "" }
    var DEPOT = false
    progress("game", "running")
    if !GOG_ARG.isEmpty {
        guard let inno = innoextract() else { die("innoextract missing: run swift tools/build.swift innoextract") }
        guard fileExists(GOG_ARG) else { die("no file at \(GOG_ARG)") }
        let target = GUIDED ? support + "/game-gog" : (GAME_ARG.isEmpty ? GAME_PERSIST : GAME_ARG)
        say("unpacking \(GOG_ARG) into \(target)")
        if run([inno, "-e", "-d", target, "-g", GOG_ARG], capture: false).code != 0 { die("innoextract failed") }
        GAME = target
    }
    if GUIDED && !GAME_ARG.isEmpty && !fileExists(GAME + "/noita.exe") {
        die("No noita.exe in \(GAME). Go back and choose the folder containing noita.exe.")
    }
    if (GAME.isEmpty || !fileExists(GAME + "/noita.exe")) && GOG_ARG.isEmpty {
        var route = ""
        if STEAM_DEPOT { route = "steam" } else {
            say("no Noita install found yet. The app uses YOUR licensed copy; nothing is redistributed.")
            if NI { die("set NOITAFORGE_GAME_DIR, or pass --game-dir DIR / --gog INSTALLER / --steam-depot (see README)") }
            route = choice("How should NoitaForge get Noita for you? Steam: your logged-in client does the download (you paste one command). GOG: you hand over an offline installer from gog.com.", ["Steam", "GOG"]).lowercased()
        }
        switch route {
        case "steam":
            if let d = availableSteamDepot() {
                say("Steam depot copy already on disk at \(d)")
                if GUIDED || NI || YES || confirm("You chose Steam, and Steam has already finished a Noita download on this Mac. The finished files are here:\n\(d)\nUse them as your game folder?\n(Copies and verifies them first. No downloads a fresh copy.)") {
                    GAME = d
                    DEPOT = true
                }
            }
            if GAME.isEmpty || !fileExists(GAME + "/noita.exe") {
                guard steamInstalled() else { die("Steam does not appear to be installed on this Mac: install it from steam.com, or re-run and pick another route") }
                guard let d = steamDownload() else { die("Steam download did not complete; re-run with --steam-depot when ready") }
                GAME = d; DEPOT = true
            }
        case "gog":
            guard let inno = innoextract() else { die("innoextract missing: run swift tools/build.swift innoextract") }
            let pick = pickFile("Choose Noita's GOG offline installer (.exe or .zip)")
            guard fileExists(pick) else { die("no file at '\(pick)'") }
            if run([inno, "-e", "-d", GAME_PERSIST, "-g", pick], capture: false).code != 0 { die("innoextract failed") }
            GAME = GAME_PERSIST
        default:
            die("setup stopped: no game source chosen (re-run this app when you are ready)")
        }
    }
    let depotTarget = GUIDED ? support + "/game-steam" : GAME_PERSIST
    if DEPOT && (GUIDED || !fileExists(depotTarget + "/noita.exe")) {
        say("copying the depot to \(depotTarget) (Steam may clean its download caches)")
        if run(["/usr/bin/ditto", GAME, depotTarget]).code != 0 { die("ditto failed") }
        GAME = depotTarget
    }
    progress("game", "done")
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
    if !GUIDED { recordGameDir() }
}

func recordGameDir() {
    do {
        try FileManager.default.createDirectory(atPath: support, withIntermediateDirectories: true)
        try (GAME_DIR + "\n").write(toFile: support + "/noita", atomically: true, encoding: .utf8)
        say("game dir recorded in ~/Library/Application Support/noitaforge/noita")
    } catch {
        say("could not record the game folder: \(error.localizedDescription)")
    }
}
func installFmod(_ dmg: String, root: String = ROOT) -> Bool {
    guard fileExists(dmg) else {
        say("no FMOD installer at \(dmg) (download the FMOD Engine for Mac from fmod.com)")
        return false
    }
    let fh = FileHandle(forReadingAtPath: dmg)
    guard fh != nil, (try? fh?.read(upToCount: 1)) != nil else {
        say("cannot read \(dmg): macOS hides protected folders (~/Downloads, ~/Desktop, ~/Documents)")
        say("from apps without access. Grant it under System Settings > Privacy & Security >")
        say("Files and Folders, or move the dmg somewhere else and pick it again.")
        return false
    }
    let DST = root + "/build/fmod_api"
    let STAGE = DST + ".tmp." + UUID().uuidString
    defer { try? FileManager.default.removeItem(atPath: STAGE) }
    // The ignore check only means something in a dev checkout, where FMOD's proprietary
    // dylibs must stay uncommittable; an installed app has no repo to ignore them in.
    let inRepo = run(["/usr/bin/git", "rev-parse", "--is-inside-work-tree"], cwd: root).code == 0
    if inRepo && run(["/usr/bin/git", "check-ignore", "-q", DST], cwd: root).code != 0 {
        say("refusing: \(DST) is inside the repo but not gitignored")
        return false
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
    try? FileManager.default.createDirectory(atPath: STAGE + "/lib", withIntermediateDirectories: true)
    try? FileManager.default.createDirectory(atPath: STAGE + "/inc", withIntermediateDirectories: true)
    for (src, dst) in [(api + "/core/lib/libfmod.dylib", STAGE + "/lib/libfmod.dylib"),
                       (api + "/studio/lib/libfmodstudio.dylib", STAGE + "/lib/libfmodstudio.dylib")] {
        try? FileManager.default.removeItem(atPath: dst)
        guard (try? FileManager.default.copyItem(atPath: src, toPath: dst)) != nil else {
            say("copy failed: \(src)")
            return false
        }
    }
    for inc in [api + "/core/inc", api + "/studio/inc"] {
        guard let files = try? FileManager.default.contentsOfDirectory(atPath: inc) else { continue }
        for f in files where f.hasSuffix(".h") {
            try? FileManager.default.removeItem(atPath: STAGE + "/inc/" + f)
            try? FileManager.default.copyItem(atPath: inc + "/" + f, toPath: STAGE + "/inc/" + f)
        }
    }
    let hdr = (try? String(contentsOfFile: STAGE + "/inc/fmod_common.h", encoding: .utf8)) ?? ""
    var version = ""
    // the header pads the value with spaces and trails a comment; take the hex token, not a fixed prefix
    for line in hdr.split(separator: "\n") where line.hasPrefix("#define FMOD_VERSION") {
        let toks = line.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard let v = toks.first(where: { $0.hasPrefix("0x") }) else { continue }
        version = String(v.dropFirst(2).prefix { $0.isHexDigit })
    }
    guard version.count == 8, version.hasPrefix("000201") else {
        say("FMOD_VERSION 0x\(version): expected 2.01.x (0x000201xx)")
        return false
    }
    for lib in ["libfmod.dylib", "libfmodstudio.dylib"] {
        let arch = run(["/usr/bin/lipo", "-archs", STAGE + "/lib/" + lib]).out
        guard arch.split(whereSeparator: { $0.isWhitespace }).contains("arm64") else { say("\(lib) has no arm64 slice"); return false }
    }
    // pass 32: validate the staged pair (dlopen smoke) before replacing a working pair
    let pv = FMODProbe.validate(dir: STAGE + "/lib", helperPath: exeDir + "/fmodprobe")
    guard pv.ok else { say("FMOD validation failed: \(pv.reason)"); return false }
    let moved = fileExists(DST) ? renameatx_np(AT_FDCWD, STAGE, AT_FDCWD, DST, UInt32(RENAME_SWAP))
                                : rename(STAGE, DST)
    guard moved == 0 else {
        say("FMOD install swap failed: \(String(cString: strerror(errno)))")
        return false
    }
    say("FMOD 0x\(version): \(dmg) -> \(DST) (validated)")
    return true
}

func stepSound() {
    if !FMOD_ARG.isEmpty {
        guard fileExists(FMOD_ARG) else { die("no file at \(FMOD_ARG)") }
        guard installFmod(FMOD_ARG) else { die("setup_fmod failed") }
        progress("sound", "done"); return
    }
    let audioRes = NFSettings.resolveAudio(env: envAll, saved: NFSettings.read(home: HOME).parsed)
    if audioRes.value != "fmod" {
        say("sound: \(audioRes.value) backend active (\(audioRes.source.rawValue)); skipping FMOD dylib setup")
        progress("sound", "done"); return
    }
    // pass 32: presence is not validity - probe the pair (files, arch, dlopen smoke)
    let probe = FMODProbe.validate(dir: ROOT + "/build/fmod_api/lib", helperPath: exeDir + "/fmodprobe")
    if probe.ok {
        say("sound: FMOD \(probe.reason); FMOD dylib ready")
        progress("sound", "done"); return
    }
    if fileExists(ROOT + "/build/fmod_api/lib/libfmodstudio.dylib") {
        say("sound: existing FMOD pair invalid (\(probe.reason)); reinstalling if you provide the dmg")
    }
    if YES || NI || GUIDED {
        say("sound: FMOD dylib not installed; falling back to native (pick the FMOD dmg under Advanced for FMOD)")
        progress("sound", "done"); return
    }
    var dmg = ""
    while true {
        dmg = explain("Add the optional FMOD fallback?",
                      "The game already plays sound through the native backend, so this step is optional and closing the card continues without FMOD. FMOD is only the fallback library path (NOITAFORGE_AUDIO=fmod); its licence blocks bundling, so it is a one-time download of yours. Three steps: 1) open the download page and sign in (free account); 2) download the Mac installer for FMOD Studio API 2.01.x (fmodstudioapi20123mac-installer.dmg); 3) choose that file here.",
                      "https://www.fmod.com/download", "dmg", true)
        if dmg == "__closed__" {
            say("sound: FMOD fallback skipped; the native backend is active (default)")
            progress("sound", "done"); return
        }
        if dmg.isEmpty { say("choose the FMOD installer, or close the card to continue without it"); continue }
        if fileExists(dmg) { break }
        say("no file at \(dmg); choose the FMOD installer, or close the card to continue without it")
    }
    if installFmod(dmg) { progress("sound", "done") } else {
        say("FMOD install failed; the native backend still plays sound")
        progress("sound", "done")
    }
}

// The P1.1 validation contract: an arm64 slice + the SteamAPI symbols the
// bridge and the cloud helper dlsym. Shared by the manual install (the
// repair path) and the bundled-copy confirmation in stepSteam.
func steamDylibFault(_ src: String) -> String? {
    guard fileExists(src) else { return "no file at \(src)" }
    let arch = run(["/usr/bin/lipo", "-archs", src]).out.trimmingCharacters(in: .whitespacesAndNewlines)
    guard arch.split(separator: " ").contains("arm64") else {
        return "\(src) has no arm64 code (\(arch)): use the dylib from Steamworks SDK 1.52 or later"
    }
    let syms = run(["/usr/bin/nm", "-gU", "-arch", "arm64", src]).out
    let lines = syms.split(separator: "\n").map(String.init)
    // macOS C symbols carry a leading underscore in nm output
    func has(_ s: String) -> Bool {
        lines.contains { line in
            let last = line.split(separator: " ").last.map(String.init) ?? ""
            return last == s || last == "_" + s
        }
    }
    guard has("SteamAPI_Init") || has("SteamAPI_InitSafe") else {
        return "\(src) has neither SteamAPI_Init nor SteamAPI_InitSafe: not a Steamworks SDK mac library"
    }
    for s in ["SteamInternal_FindOrCreateUserInterface", "SteamAPI_ManualDispatch_GetNextCallback"] where !has(s) {
        return "\(src) has no \(s): not a Steamworks SDK redistributable mac library?"
    }
    return nil
}

func installSteam(_ src: String) -> Bool {
    if let fault = steamDylibFault(src) { say(fault); return false }
    let dst = ROOT + "/build/steam_api"
    try? FileManager.default.createDirectory(atPath: dst, withIntermediateDirectories: true)
    try? FileManager.default.removeItem(atPath: dst + "/libsteam_api.dylib")
    guard (try? FileManager.default.copyItem(atPath: src, toPath: dst + "/libsteam_api.dylib")) != nil else {
        say("copy failed: \(src)")
        return false
    }
    // The SDK is the user's own download, so the copy carries macOS's quarantine flag, and Gatekeeper
    // would refuse to dlopen it ("Apple could not verify ..."). Clearing it marks the copy as trusted.
    _ = run(["/usr/bin/xattr", "-d", "com.apple.quarantine", dst + "/libsteam_api.dylib"])
    let arch = run(["/usr/bin/lipo", "-archs", src]).out.trimmingCharacters(in: .whitespacesAndNewlines)
    say("libsteam_api (\(arch)): \(src) -> build/steam_api")
    return true
}

// P1.1: place the vendored copy (third_party/steam) when no build has staged
// one yet, so stepSteam's confirmation works even before the first build.
func stageVendoredSteamDylib() {
    let dst = ROOT + "/build/steam_api"
    let vendored = ROOT + "/third_party/steam/libsteam_api.dylib"
    guard fileExists(vendored), !fileExists(dst + "/libsteam_api.dylib") else { return }
    try? FileManager.default.createDirectory(atPath: dst, withIntermediateDirectories: true)
    if (try? FileManager.default.copyItem(atPath: vendored, toPath: dst + "/libsteam_api.dylib")) != nil {
        _ = run(["/usr/bin/xattr", "-d", "com.apple.quarantine", dst + "/libsteam_api.dylib"])
    }
}

func stepSteam() {
    guard PINNED_BUILD == "steam" else { say("steam: GOG build (not needed)"); progress("steam", "done"); return }
    let staged = ROOT + "/build/steam_api/libsteam_api.dylib"
    stageVendoredSteamDylib()
    // P1.1: the app vendors the Steamworks dylib (third_party/steam — the
    // redistributable_bin copy, manifest + license grant there). The bundled
    // copy passes through the same validation contract as a user-supplied
    // one; only a missing or failing copy reaches the manual repair card.
    if fileExists(staged) {
        if let fault = steamDylibFault(staged) {
            say("steam: the bundled dylib failed validation (\(fault)) — pick a replacement")
        } else {
            say("steam: bundled Steamworks dylib confirmed — no download needed")
            progress("steam", "done")
            return
        }
    }
    if !STEAM_DYLIB.isEmpty {
        guard installSteam(STEAM_DYLIB) else { die("setup_steam failed") }
        progress("steam", "done"); return
    }
    if YES || NI || GUIDED {
        say("steam: offline (silent stub); pass --steam-dylib or pick the dylib under Advanced later for Steam features")
        progress("steam", "skipped"); return
    }
    let dy = explain("Set up Steam features now?",
                     "Optional: achievements, the overlay and cloud saves. The Steamworks runtime dylib normally ships with the app (third_party/steam) and this step only confirms it — no download needed. If the bundled copy is missing or stale, take a replacement from the public SDK mirror (no account) or partner.steamgames.com (free): the Mac library is libsteam_api.dylib under redistributable_bin/osx. Choose it here to repair. Skipping plays fully offline.",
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
func stepBuild() {
    if PROTOCOL { protocolOut("phase", "build") }
    let bin = ROOT + "/build/noitaforge"
    let shaNow = run(["/usr/bin/shasum", "-a", "256", GAME_DIR + "/noita.exe"]).out
        .split(separator: " ").first.map(String.init) ?? ""
    let keyFile = ROOT + "/build/noita/exe.sha256"
    let recSha = (try? String(contentsOfFile: keyFile, encoding: .utf8))?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if FileManager.default.isExecutableFile(atPath: bin) {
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
            if NI { die("run: swift tools/noitaforge.swift build") }
            progress("build", "running")
            let r = run([ENGINE, "build", "--no-harness"], extraEnv: ["NOITAFORGE_GAME_DIR": GAME_DIR], capture: false)
            if r.code != 0 { progress("build", "failed"); die("build failed") }
        }
    } else {
        if NI { die("run: swift tools/noitaforge.swift build") }
        say("building the runtime from your files (a few minutes; the window stays responsive).")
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

    let setupContents = bundledContents ?? ((PIPE + "/../..") as NSString).standardizingPath
    if fileExists(setupContents + "/Info.plist") {
        let C = setupContents
        var sdlLines: [String] = []
        for raw in run(["/usr/bin/otool", "-L", bin]).out.split(separator: "\n") {
            let first = raw.split(whereSeparator: { $0 == " " || $0 == "\t" }).first.map(String.init) ?? ""
            if first.contains("libSDL") { sdlLines.append(first) }
        }
        for l in sdlLines {
            let b = (l as NSString).lastPathComponent
            let ch = run(["/usr/bin/install_name_tool", "-change", l, "@loader_path/" + b, bin])
            if ch.code != 0 { die("install_name_tool -change \(l) failed") }
            if fileExists(C + "/Frameworks/" + b) {
                try? FileManager.default.removeItem(atPath: ROOT + "/build/" + b)
                try? FileManager.default.copyItem(atPath: C + "/Frameworks/" + b, toPath: ROOT + "/build/" + b)
            }
        }
        // verify the rewrite took: no absolute-path libSDL may remain (a
        // Homebrew reference would break the app on machines without it)
        for raw in run(["/usr/bin/otool", "-L", bin]).out.split(separator: "\n") {
            let first = raw.split(whereSeparator: { $0 == " " || $0 == "\t" }).first.map(String.init) ?? ""
            if first.hasPrefix("/") && first.contains("libSDL") {
                die("SDL rewrite unverified: \(first) still in \(bin)")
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
func innoextract() -> String? {
    let bundled = ROOT + "/build/native/innoextract"
    if FileManager.default.isExecutableFile(atPath: bundled) { return bundled }
    return which("innoextract")
}

func firstMatch(_ dir: String, prefix: String, suffix: String) -> String? {
    guard let files = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return nil }
    return files.first { $0.hasPrefix(prefix) && $0.hasSuffix(suffix) }.map { dir + "/" + $0 }
}

// the tag pattern of the working committed icns: every size covered, duplicates tolerated by the reader
let ICNS_TAGS: [(String, Int)] = [("ic04", 16), ("ic05", 32), ("ic07", 128), ("ic08", 256),
                                  ("ic09", 512), ("ic10", 1024), ("ic11", 32), ("ic12", 64),
                                  ("ic13", 256), ("ic14", 512)]

// iconutil's icns writer rejects valid iconsets on current macOS, so the container is written
// directly: ten PNG blocks under their type tags
func makeIcns(_ src: String, _ out: String) -> Bool {
    let tmp = NSTemporaryDirectory() + "noita-icns-" + UUID().uuidString
    guard (try? FileManager.default.createDirectory(atPath: tmp, withIntermediateDirectories: true)) != nil else { return false }
    defer { try? FileManager.default.removeItem(atPath: tmp) }
    guard let img = NSImage(contentsOfFile: src), let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return false }
    let side = max(cg.width, cg.height)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side,
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    // wide logos (the Steam wordmark) are letterboxed onto black, the game's own icon background
    NSColor.black.setFill()
    NSRect(x: 0, y: 0, width: side, height: side).fill()
    let scale = min(Double(side) / Double(cg.width), Double(side) / Double(cg.height))
    let dw = Double(cg.width) * scale, dh = Double(cg.height) * scale
    NSImage(cgImage: cg, size: NSSize(width: dw, height: dh))
        .draw(in: NSRect(x: (Double(side) - dw) / 2, y: (Double(side) - dh) / 2, width: dw, height: dh))
    NSGraphicsContext.restoreGraphicsState()
    guard let flat = rep.representation(using: .png, properties: [:]),
          (try? flat.write(to: URL(fileURLWithPath: tmp + "/src.png"))) != nil else { return false }
    var body = Data()
    for (tag, size) in ICNS_TAGS {
        let p = tmp + "/\(tag).png"
        guard run(["/usr/bin/sips", "-z", String(size), String(size), tmp + "/src.png", "--out", p]).code == 0,
              let d = FileManager.default.contents(atPath: p) else { return false }
        var entry = Data(tag.utf8)
        var len = UInt32(8 + d.count).bigEndian
        entry.append(Data(bytes: &len, count: 4))
        entry.append(d)
        body.append(entry)
    }
    var head = Data("icns".utf8)
    var total = UInt32(8 + body.count).bigEndian
    head.append(Data(bytes: &total, count: 4))
    head.append(body)
    return (try? head.write(to: URL(fileURLWithPath: out))) != nil
}

// Deploy the NoitaForge Engines mod into the game install (PR review H3).
// Opt-out preserved: an explicitly disabled entry stays disabled. A
// missing save (fresh install, game never launched) gets a first-install
// mod_config.xml in the game's own shape instead of a silent skip.
func installEnginesMod(gameDir: String) {
    let srcCandidates = [PIPE + "/tools/noitaforge_engines", ROOT + "/tools/noitaforge_engines"]
    guard let src = srcCandidates.first(where: { fileExists($0 + "/settings.lua") }) else {
        say("engines mod: sources not found next to the wizard; skipping (title readout still works)")
        return
    }
    let dst = gameDir + "/mods/noitaforge_engines"
    try? FileManager.default.createDirectory(atPath: gameDir + "/mods", withIntermediateDirectories: true)
    try? FileManager.default.removeItem(atPath: dst)
    guard (try? FileManager.default.copyItem(atPath: src, toPath: dst)) != nil else {
        say("engines mod: copy to \(dst) failed")
        return
    }
    let saveDir = HOME + "/Library/Application Support/noitaforge/AppData/LocalLow/Nolla_Games_Noita/save00"
    let save = saveDir + "/mod_config.xml"
    let entry = "  <Mod enabled=\"1\" name=\"noitaforge_engines\" settings_fold_open=\"0\" workshop_item_id=\"0\" >\n  </Mod>\n"
    // PR re-review BLOCKER 2: an existing save is NEVER overwritten on a
    // read/decode failure. Creation happens only on confirmed absence,
    // via O_EXCL so a file appearing between check and create aborts
    // untouched. Writes are checked before any success claim.
    if FileManager.default.fileExists(atPath: save) {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: save)),
              let text = String(data: data, encoding: .utf8) else {
            say("engines mod: installed at \(dst); existing mod_config.xml could not be read as UTF-8 - left UNTOUCHED (enable it in the Mods menu)")
            return
        }
        if text.contains("name=\"noitaforge_engines\"") {
            if text.contains("enabled=\"0\" name=\"noitaforge_engines\"") {
                say("engines mod: installed at \(dst); left DISABLED as you set it (enable in the Mods menu)")
            } else {
                say("engines mod: installed at \(dst), enabled in your save")
            }
            return
        }
        if text.contains("</Mods>") {
            let out = text.replacingOccurrences(of: "</Mods>", with: entry + "</Mods>")
            do {
                try out.write(toFile: save, atomically: true, encoding: .utf8)
                say("engines mod: installed at \(dst) and enabled in your save")
            } catch {
                say("engines mod: installed at \(dst); enabling in your save FAILED (\(error.localizedDescription)) - original untouched, enable it in the Mods menu")
            }
        } else {
            say("engines mod: installed at \(dst); mod_config.xml has no </Mods> (left untouched - enable it in the Mods menu)")
        }
        return
    }
    let fresh = "<Mods>\n  <Mod enabled=\"0\" name=\"example\" settings_fold_open=\"0\" workshop_item_id=\"0\" >\n  </Mod>\n" + entry + "</Mods>\n"
    try? FileManager.default.createDirectory(atPath: saveDir, withIntermediateDirectories: true)
    let fd = open(save, O_WRONLY | O_CREAT | O_EXCL, 0o644)
    guard fd >= 0 else {
        say("engines mod: installed at \(dst); mod_config.xml appeared or cannot be created exclusively (errno \(errno)) - left untouched (enable it in the Mods menu)")
        return
    }
    let ok = fresh.data(using: .utf8).map { d in
        d.withUnsafeBytes { buf in write(fd, buf.baseAddress, d.count) == d.count }
    } ?? false
    let closed = close(fd) == 0
    if ok && closed {
        say("engines mod: installed at \(dst); first-install save created with it enabled")
    } else {
        try? FileManager.default.removeItem(atPath: save)  // remove our partial creation, restore absence
        say("engines mod: installed at \(dst); save creation failed - left untouched (enable it in the Mods menu after first launch)")
    }
}

func stepInstall() {
    if PROTOCOL { protocolOut("phase", "install") }
    say("installing Noita.app into ~/Applications")
    progress("install", "running")
    let app = envAll["GAME_APP"] ?? (HOME + "/Applications/Noita.app")
    // A killed install can leave its staging bundle beside the destination;
    // sweep those first, so nothing older than this run outlives the
    // install (the failure path below removes this run's own).
    let destDir = (app as NSString).deletingLastPathComponent
    let stalePrefix = (app as NSString).lastPathComponent + ".tmp."
    for entry in (try? FileManager.default.contentsOfDirectory(atPath: destDir)) ?? []
    where entry.hasPrefix(stalePrefix) {
        try? FileManager.default.removeItem(atPath: destDir + "/" + entry)
    }
    // Assemble beside the destination so a failed install leaves the previous app intact.
    let stagedApp = app + ".tmp." + UUID().uuidString
    let C = stagedApp + "/Contents"
    let BUILD = C + "/Resources/pipeline/build"
    let launcher = ROOT + "/build/native/Launcher"
    func installFailed(_ message: String) -> Never {
        try? FileManager.default.removeItem(atPath: stagedApp)
        progress("install", "failed")
        die(message)
    }
    guard FileManager.default.isExecutableFile(atPath: launcher) else {
        installFailed("no native launcher at \(launcher): run swift tools/build.swift gui")
    }
    let bin = PIPE + "/build/noitaforge"
    guard FileManager.default.isExecutableFile(atPath: bin) else {
        installFailed("no built runtime at \(bin) -- run the setup wizard first")
    }
    try? FileManager.default.createDirectory(atPath: C + "/MacOS", withIntermediateDirectories: true)
    try? FileManager.default.createDirectory(atPath: BUILD, withIntermediateDirectories: true)
    try? FileManager.default.removeItem(atPath: BUILD + "/noitaforge")
    guard (try? FileManager.default.copyItem(atPath: bin, toPath: BUILD + "/noitaforge")) != nil else {
        installFailed("copy of the runtime failed")
    }
    // The built-in Lifted FMOD backend verifies these chunks and their
    // provenance against the manifest embedded in the installed runtime.
    for module in ["fmod", "fmodstudio"] {
        let generated = "/\(module)/gen"
        let source = PIPE + "/build" + generated
        if !fileExists(source + "/provenance.txt") { continue }
        do {
            try FileManager.default.createDirectory(atPath: BUILD + "/" + module, withIntermediateDirectories: true)
            try FileManager.default.copyItem(atPath: source, toPath: BUILD + generated)
        } catch { installFailed("could not copy the \(module) runtime artifacts: \(error.localizedDescription)") }
    }
    for f in (try? FileManager.default.contentsOfDirectory(atPath: PIPE + "/build")) ?? []
        where (f.hasPrefix("libSDL2-") && f.hasSuffix(".dylib")) || f == "libSDL3.dylib" {
        do { try FileManager.default.copyItem(atPath: PIPE + "/build/" + f, toPath: BUILD + "/" + f) }
        catch { installFailed("could not copy \(f): \(error.localizedDescription)") }
    }
    if FileManager.default.fileExists(atPath: PIPE + "/build/fmod_api/lib") {
        try? FileManager.default.createDirectory(atPath: BUILD + "/fmod_api/lib", withIntermediateDirectories: true)
        for f in (try? FileManager.default.contentsOfDirectory(atPath: PIPE + "/build/fmod_api/lib")) ?? []
            where f.hasPrefix("libfmod") && f.hasSuffix(".dylib") {
            do { try FileManager.default.copyItem(atPath: PIPE + "/build/fmod_api/lib/" + f, toPath: BUILD + "/fmod_api/lib/" + f) }
            catch { installFailed("could not copy \(f): \(error.localizedDescription)") }
        }
    }
    let selectFMOD = GUIDED && !FMOD_ARG.isEmpty
    if selectFMOD && !["libfmod.dylib", "libfmodstudio.dylib"].allSatisfy({ fileExists(BUILD + "/fmod_api/lib/" + $0) }) {
        installFailed("the FMOD installer did not provide both required dylibs")
    }
    if FileManager.default.fileExists(atPath: PIPE + "/build/steam_api/libsteam_api.dylib") {
        try? FileManager.default.createDirectory(atPath: BUILD + "/steam_api", withIntermediateDirectories: true)
        try? FileManager.default.removeItem(atPath: BUILD + "/steam_api/libsteam_api.dylib")
        try? FileManager.default.copyItem(atPath: PIPE + "/build/steam_api/libsteam_api.dylib", toPath: BUILD + "/steam_api/libsteam_api.dylib")
    }
    let signing = run(["/usr/bin/codesign", "-s", "-", "-f", BUILD + "/noitaforge"])
    if signing.code != 0 { installFailed("could not sign the runtime: \(signing.err)") }

    // PR review H3: the installed app must carry the engine-settings
    // helpers itself. The game binary (pipeline/build/noitaforge) finds
    // them at exeDir/native/ (BUILD/native here); the launcher and Setup
    // look beside the MacOS executables first. Fresh installs previously
    // shipped neither, so valid saved FMOD probed unavailable and the
    // Mod Settings writes had no writer.
    for h in ["fmodprobe", "engines_write"] {
        let srcs = [PIPE + "/build/native/" + h, ROOT + "/build/native/" + h]
        guard let src = srcs.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            installFailed("no \(h) at \(srcs[0]): run swift tools/build.swift gui")
        }
        try? FileManager.default.createDirectory(atPath: BUILD + "/native", withIntermediateDirectories: true)
        for dstDir in [BUILD + "/native", C + "/MacOS"] {
            try? FileManager.default.removeItem(atPath: dstDir + "/" + h)
            guard (try? FileManager.default.copyItem(atPath: src, toPath: dstDir + "/" + h)) != nil else {
                installFailed("copy of \(h) failed")
            }
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dstDir + "/" + h)
            _ = run(["/usr/bin/codesign", "-s", "-", "-f", dstDir + "/" + h])
        }
    }

    let D = GAME_DIR.isEmpty ? resolveGameDir() : GAME_DIR
    var iconDone = false
    // the Steam client caches the store wordmark locally; sharper than the 65px icon.bmp in the depot
    let steamLogo = PINNED_BUILD == "steam"
        ? HOME + "/Library/Application Support/Steam/appcache/librarycache/881100/logo.png" : ""
    for icon in [firstMatch(D, prefix: "goggame-", suffix: ".ico"),
                 firstMatch(D + "/app", prefix: "goggame-", suffix: ".ico"),
                 fileExists(steamLogo) ? steamLogo : nil,
                 D + "/data/icon.bmp"].compactMap({ $0 }) {
        iconDone = makeIcns(icon, C + "/Resources/Noita.icns")
        break
    }
    if !iconDone {
        let setupResources = (bundledContents ?? PIPE + "/../..") + "/Resources"
        for tryPath in [setupResources + "/NoitaForge.icns", setupResources + "/AppIcon.icns", ROOT + "/assets/NoitaForge.icns"] {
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
        <key>LSMinimumSystemVersion</key><string>26.0</string>
        <key>NSHighResolutionCapable</key><true/>
    </dict>
    </plist>

    """
    do {
        try plist.write(toFile: C + "/Info.plist", atomically: true, encoding: .utf8)
        if GUIDED { try (D + "\n").write(toFile: C + "/Resources/baked-game-dir", atomically: true, encoding: .utf8) }
    } catch { installFailed("could not write Noita.app metadata: \(error.localizedDescription)") }
    try? FileManager.default.removeItem(atPath: C + "/MacOS/Noita")
    guard (try? FileManager.default.copyItem(atPath: launcher, toPath: C + "/MacOS/Noita")) != nil else {
        installFailed("copy of the launcher failed")
    }
    try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: C + "/MacOS/Noita")
    let replacing = fileExists(app)
    let moved = replacing ? renameatx_np(AT_FDCWD, stagedApp, AT_FDCWD, app, UInt32(RENAME_SWAP)) : rename(stagedApp, app)
    guard moved == 0 else { installFailed("could not place Noita.app in Applications") }
    if replacing { try? FileManager.default.removeItem(atPath: stagedApp) }
    if selectFMOD {
        let settings = run([app + "/Contents/MacOS/engines_write", "audio", "fmod"])
        if settings.code != 0 { say("FMOD was installed, but the audio setting could not be saved. Select FMOD Dylib in Backends.") }
    }
    if GUIDED { recordGameDir() }
    installEnginesMod(gameDir: D)
    _ = run(["/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister", "-f", app])
    progress("install", "done")
    say("Noita.app installed at \(app)")
}

let needsSetupLock = GUIDED || standaloneFMOD
if needsSetupLock {
    do { try FileManager.default.createDirectory(atPath: support, withIntermediateDirectories: true) }
    catch { die("Could not create the setup folder: \(error.localizedDescription)") }
}
// Keep the lock open until the process exits, including when setup is cancelled.
let setupLock = needsSetupLock ? open(support + "/nsh-setup.lock", O_CREAT | O_RDWR, 0o600) : -1
if needsSetupLock && (setupLock < 0 || flock(setupLock, LOCK_EX | LOCK_NB) != 0) {
    die("Another NoitaForge setup is already running or the setup folder isn't writable.")
}
if standaloneFMOD {
    // Noita's launcher looks for build/fmod_api/lib in the installed game's
    // pipeline. The companion's signed resources and guided workspace are not
    // that pipeline, and adding FMOD needs neither the engine nor a rebuild.
    let gamePipeline = HOME + "/Applications/Noita.app/Contents/Resources/pipeline"
    guard FileManager.default.isExecutableFile(atPath: gamePipeline + "/build/noitaforge") else {
        die("Install Noita.app with guided setup before adding FMOD.")
    }
    guard installFmod(args[1], root: gamePipeline) else { die("setup_fmod failed") }
    exit(0)
}
if let contents = bundledContents {
    say("Preparing the local build workspace…")
    // ditto carries com.apple.quarantine onto the staged copy of a
    // quarantined bundle (Homebrew install) — --noextattr does not stop it —
    // and Gatekeeper then blocks the bare engine binary on first run. The
    // staged workspace is a build area, not a bundle, so clear every
    // attribute from it once the copy lands.
    guard run(["/usr/bin/ditto", "--noextattr", contents + "/Resources/pipeline", PIPE], capture: false).code == 0 else {
        die("Could not prepare the build workspace in Application Support.")
    }
    // ditto preserves read-only permissions (e.g. vendored dylibs), and
    // xattr refuses to clear attributes on a file you can't write. Make the
    // workspace owner-writable first so the clear is complete.
    _ = run(["/bin/chmod", "-R", "u+w", PIPE], capture: false)
    _ = run(["/usr/bin/xattr", "-cr", PIPE], capture: false)
}
try? "".write(toFile: ROOT + "/build/wizard_progress.tsv", atomically: true, encoding: .utf8)
guard which("clang") != nil, run(["/usr/bin/xcrun", "--find", "clang"]).code == 0 else {
    say("clang missing: Command Line Tools are the one thing this app cannot bundle.")
    if NI { die("run: xcode-select --install") }
    say("opening the Apple installer dialog; finish it, then re-run this app.")
    _ = run(["/usr/bin/xcode-select", "--install"], capture: true)
    if GUIDED { die("Finish installing Apple's Command Line Tools, then click Build and install again.") }
    _ = run(["/usr/bin/osascript", "-e", "display dialog \"Finish the Command Line Tools installer Apple just opened, then open Noita again.\" buttons {\"OK\"}"])
    exit(1)
}
var ENGINE = ""
if FileManager.default.isExecutableFile(atPath: PIPE + "/build/engine") { ENGINE = PIPE + "/build/engine" }
else if FileManager.default.isExecutableFile(atPath: ROOT + "/build/engine") { ENGINE = ROOT + "/build/engine" }
else if FileManager.default.isExecutableFile(atPath: ROOT + "/build/native/build") {
    say("building the engine (one time)...")
    let r = run([ROOT + "/build/native/build", "engine"], cwd: ROOT, capture: false)
    if r.code != 0 { die("engine build failed (needs Xcode's swiftc)") }
    if FileManager.default.isExecutableFile(atPath: ROOT + "/build/engine") { ENGINE = ROOT + "/build/engine" }
}
guard !ENGINE.isEmpty else { die("no engine: run the native build driver, or re-package the app") }
if fileExists(PIPE + "/sdl/include") { setenv("NOITAFORGE_SDL_PREFIX", PIPE + "/sdl", 1) }
say("deps ok (clang; engine: \(ENGINE))")
if PROTOCOL { protocolOut("phase", "prepare") }

stepGame()
stepSound()
stepSteam()
stepBuild()
stepInstall()
say("setup complete; Noita is in your Applications folder.")
