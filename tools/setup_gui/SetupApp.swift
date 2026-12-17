import SwiftUI
import Darwin
import AppKit
import UniformTypeIdentifiers

struct Step: Identifiable { let id, title: String }

enum WizQ {
    case text(String)
    case confirm(String)
    case choice(String, [String])
    var prompt: String {
        switch self {
        case .text(let q), .confirm(let q), .choice(let q, _): return q
        }
    }
}

struct Explain: Identifiable {
    let id = UUID()
    let title, body, url, ext: String
    let skip: Bool  // false for required extras: no Skip button, the card waits
}

let kSteps: [Step] = [
    Step(id: "game", title: "Get your game files"),
    Step(id: "steam", title: "Steam features"),
    Step(id: "build", title: "Build the runtime"),
    Step(id: "install", title: "Add Noita to Applications"),
]

@MainActor
final class Setup: ObservableObject {
    @Published var statuses: [String: String] = [:]
    @Published var log = ""
    @Published var running = false { didSet { fitWindow() } }
    @Published var question: WizQ? = nil { didSet { fitWindow() } }
    @Published var explainQ: Explain? = nil { didSet { fitWindow() } }
    @Published var showLog = false { didSet { fitWindow() } }
    @Published var steamCmd: String? = nil { didSet { fitWindow() } }
    @Published var steamStat = ""
    @Published var buildProg: Double? = nil
    @Published var buildStage = ""
    @Published var runStart: Date? = nil

    func elapsedString() -> String {  // m:ss (or h:mm:ss) since the wizard started
        guard let s = runStart else { return "" }
        let secs = Int(Date().timeIntervalSince(s))
        return secs < 3600 ? String(format: "%d:%02d", secs / 60, secs % 60)
                           : String(format: "%d:%02d:%02d", secs / 3600, (secs / 60) % 60, secs % 60)
    }

    @Published var advOpen = false { didSet { fitWindow() } }

    var cardPending: Bool { question != nil || explainQ != nil || steamCmd != nil }

    @Published var flowH: CGFloat = 0 { didSet { fitWindow() } }
    @Published var pinnedH: CGFloat = 0 { didSet { fitWindow() } }
    @Published var cardH: CGFloat = 0 { didSet { fitWindow() } }
    @Published var regionH: CGFloat = 0 { didSet { fitWindow() } }
    var flowCap: CGFloat { (NSScreen.main?.visibleFrame.height ?? 900) - 160 }
    private var fitWork: DispatchWorkItem?

    private func fitWindow() {
        fitWork?.cancel()
        let work = DispatchWorkItem {
            let fixed = self.cardH - self.regionH  // chrome + pinned actions, as laid out now
            guard fixed > 0 else { return }
            let tall = (NSScreen.main?.visibleFrame.height ?? 1080) - 40
            let desired = min(self.flowH, max(120, tall - fixed))
            let targetH = min(fixed + desired + 60, tall)
            let targetW: CGFloat = self.showLog ? 1120 : 500
            for w in NSApp.windows where w.isVisible {
                var f = w.frame
                guard abs(f.size.width - targetW) > 4 || abs(f.size.height - targetH) > 4 else { continue }
                f.size.width = targetW
                f.size.height = targetH
                // Hard cap against the screen the window is on: never taller
                // than its visible frame (8pt margin). Overflow is absorbed
                // by the ScrollView region (desired shrinks as pinned grows),
                // so the pinned bottom actions always stay visible.
                let screen = NSScreen.screens.first { $0.frame.contains(CGPoint(x: f.midX, y: f.midY)) } ?? NSScreen.main
                if let vf = screen?.visibleFrame {
                    let maxH = max(120, vf.height - 8)
                    if f.size.height > maxH { f.size.height = maxH }
                    if f.maxX > vf.maxX { f.origin.x = vf.maxX - f.size.width }
                    if f.minX < vf.minX { f.origin.x = vf.minX }
                    if f.maxY > vf.maxY { f.origin.y = vf.maxY - f.size.height }
                    if f.minY < vf.minY { f.origin.y = vf.minY }
                }
                w.setFrame(f, display: true, animate: true)
            }
        }
        fitWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: work)
    }

    let pipeline: String
    private var proc: Process?
    private var timer: Timer?
    private var wstdin: FileHandle?
    private var buf = ""

    init() {
        let env = ProcessInfo.processInfo.environment
        var size = UInt32(0)
        _ = _NSGetExecutablePath(nil, &size)
        var buf = [Int8](repeating: 0, count: Int(size))
        let exe = _NSGetExecutablePath(&buf, &size) == 0
            ? URL(fileURLWithPath: String(cString: buf)).resolvingSymlinksInPath().path
            : CommandLine.arguments[0]
        let exeDir = (exe as NSString).deletingLastPathComponent
        pipeline = env["NOITAFORGE_PIPELINE"] ??
            ((exeDir + "/../Resources/pipeline") as NSString).standardizingPath
        event("setup app launched; pipeline \(pipeline)")
        poll()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.poll() }
        }
    }

    static let logURL: URL = {
        let dir = (NSHomeDirectory() as NSString).appendingPathComponent("Library/Logs/noitaforge")
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return URL(fileURLWithPath: dir + "/setup.log")
    }()

    static let appIcon: NSImage? = {
        if let u = Bundle.main.url(forResource: "AppIcon", withExtension: "png"),
           let i = NSImage(contentsOf: u) { return i }
        let repo = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return NSImage(contentsOf: repo.appendingPathComponent("assets/icon-source.png"))
    }()

    static func stamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f.string(from: Date())
    }

    static func append(_ s: String) {  // bounded at 2 MB, the spirit of launch.log rotation
        let url = logURL
        if let sz = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int, sz > 2_000_000 {
            try? FileManager.default.removeItem(at: url)
        }
        if !FileManager.default.fileExists(atPath: url.path) {
            try? "".write(to: url, atomically: true, encoding: .utf8)
        }
        guard let h = try? FileHandle(forWritingTo: url) else { return }
        h.seekToEndOfFile()
        if let d = s.data(using: .utf8) { h.write(d) }
        try? h.close()
    }

    func attributedLog() -> AttributedString {
        let bad = #"failed|error|has no |no such|cannot|not permitted|abort"#
        var md = ""
        for line in log.components(separatedBy: "\n") {
            var esc = line.replacingOccurrences(of: "\\", with: "\\\\")
            for ch in ["*", "_", "#", "["] { esc = esc.replacingOccurrences(of: ch, with: "\\" + ch) }
            md += line.range(of: bad, options: .regularExpression) != nil ? "**" + esc + "**" : esc
            md += "\n"
        }
        return (try? AttributedString(markdown: md)) ?? AttributedString(log)
    }

    func feed(_ s: String) {  // wizard output: shown and persisted verbatim
        log += s
        if log.count > 200_000 { log = String(log.suffix(100_000)) }
        Self.append(s)
    }

    func event(_ s: String) { feed("[\(Self.stamp())] \(s)\n") }

    func consume(_ chunk: String) {  // wizard output in lines: "@@" lines are questions to answer
        buf += chunk
        while let nl = buf.firstIndex(of: "\n") {
            let line = String(buf[buf.startIndex..<nl])
            buf.removeSubrange(buf.startIndex...nl)
            if line.hasPrefix("@@") { handle(line) } else { feed(line + "\n") }
        }
    }

    func handle(_ line: String) {
        let body = line.dropFirst(2)
        guard let sp = body.firstIndex(of: " ") else { return }
        let kind = String(body[..<sp])
        let payload = String(body[body.index(after: sp)...])
        switch kind {
        case "choice":
            let parts = payload.components(separatedBy: "||")
            guard parts.count > 1 else { return }
            question = .choice(parts[0], Array(parts.dropFirst()))
        case "confirm":
            question = .confirm(payload.replacingOccurrences(of: "\\n", with: "\n"))
        case "text":
            question = .text(payload)
        case "steam":
            steamCmd = payload
            steamStat = "waiting for the download to start..."
        case "steamstat":
            steamStat = payload
        case "steamclosed":
            steamCmd = nil
        case "build":
            let parts = payload.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard parts.count == 3, let pct = Double(parts[0]) else { return }
            buildProg = pct / 100.0
            buildStage = "\(parts[1]) · \(parts[2])"
        case "explain":
            let parts = payload.components(separatedBy: "||")
            guard parts.count >= 4 else { return }
            explainQ = Explain(title: parts[0], body: parts[1], url: parts[2], ext: parts[3],
                               skip: parts.count < 5 || parts[4] == "skip")
        case "pickdir":
            event("choosing: \(payload)")
            pickDirectories(message: payload, emptyOnCancel: true) { [weak self] in self?.answer($0) }
        case "pickfile":
            event("choosing: \(payload)")
            pickFiles([], message: payload, emptyOnCancel: true) { [weak self] in self?.answer($0) }
        default:
            break
        }
    }

    func answer(_ s: String) {  // one line back to the wizard's stdin
        question = nil
        explainQ = nil
        guard let w = wstdin, let d = (s + "\n").data(using: .utf8) else { return }
        w.write(d)
    }

    func poll() {  // tail of the wizard's machine-readable progress
        let tsv = pipeline + "/build/wizard_progress.tsv"
        guard let text = try? String(contentsOfFile: tsv, encoding: .utf8) else { return }
        var s: [String: String] = [:]
        for line in text.split(separator: "\n") {
            let f = line.split(separator: "\t")
            if f.count >= 3 { s[f[1].description] = f[2].description }
        }
        statuses = s
        if s["build"] == "running", buildProg == nil { buildProg = 0; buildStage = "starting…" }
    }

    func run(_ args: [String]) {
        guard !running else { return }
        let script = pipeline + "/build/native/wizard"
        guard FileManager.default.isExecutableFile(atPath: script) else {
            event("run aborted: no wizard at \(script)")
            return
        }
        running = true
        runStart = Date()
        buildProg = nil
        buildStage = ""
        event("run: first_run.sh \(args.joined(separator: " "))")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: script)
        p.arguments = args
        var e = ProcessInfo.processInfo.environment
        e["NOITAFORGE_PIPELINE"] = pipeline
        e["NOITAFORGE_GUI_PROTOCOL"] = "1"  // the window answers the wizard's questions natively
        p.environment = e
        let pipe = Pipe()
        let inPipe = Pipe()
        p.standardOutput = pipe; p.standardError = pipe; p.standardInput = inPipe
        wstdin = inPipe.fileHandleForWriting
        buf = ""
        pipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            guard !d.isEmpty, let s = String(data: d, encoding: .utf8) else { return }
            Task { @MainActor in self.consume(s) }
        }
        p.terminationHandler = { [weak self] t in
            Task { @MainActor in
                self?.running = false
                self?.runStart = nil
                self?.question = nil
                self?.explainQ = nil
                self?.steamCmd = nil
                if t.terminationStatus != 0 { self?.showLog = true }  // a failure wants its raw output
                self?.event("wizard exit \(t.terminationStatus)")
                self?.poll()
            }
        }
        proc = p
        do { try p.run() } catch { event("spawn failed: \(error)"); running = false }
    }

    func open(_ url: String) {
        event("open \(url)")
        if let u = URL(string: url) { NSWorkspace.shared.open(u) }
    }

    var setupComplete: Bool {
        statuses["game"] == "done" && statuses["build"] == "done" && statuses["install"] == "done"
    }

    func launchGame() {
        // The installed product bundle is NoitaForge.app; the wizard's install
        // name is Noita.app (and GAME_APP overrides both — wizard.swift's
        // contract). Try them in that order, then the bundle this Setup is
        // running from, so the Play button works whichever install is present.
        let home = NSHomeDirectory()
        var candidates: [String] = []
        if let ga = ProcessInfo.processInfo.environment["GAME_APP"], !ga.isEmpty { candidates.append(ga) }
        candidates.append(home + "/Applications/Noita.app")
        candidates.append(home + "/Applications/NoitaForge.app")
        let own = Bundle.main.bundleURL.path
        if own.hasSuffix(".app"), !candidates.contains(own) { candidates.append(own) }
        guard let app = candidates.first(where: { FileManager.default.fileExists(atPath: $0) }) else {
            event("no game app found (\(candidates.joined(separator: ", "))) — run setup once more")
            return
        }
        // Pass 32: forward only ORIGINAL process overrides (audio/gl/fmod
        // keys present in this process's env). Saved settings are NOT
        // promoted here; the installed Launcher re-reads them fresh and
        // re-resolves immediately before launching the game.
        let orig = ProcessInfo.processInfo.environment
        let overrideKeys = ["NOITAFORGE_AUDIO", "NOITAFORGE_GL", "NOITAFORGE_FMOD"]
            .filter { orig[$0] != nil }
        let url = URL(fileURLWithPath: app)
        if overrideKeys.isEmpty {
            open("file://" + app)
        } else {
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.environment = orig   // full original env; overrides ride along
            NSWorkspace.shared.openApplication(at: url, configuration: cfg) { _, err in
                if let e = err { self.event("launch failed: \(e.localizedDescription)") }
            }
            event("launch Noita.app forwarding overrides: \(overrideKeys.joined(separator: ","))")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { NSApplication.shared.terminate(nil) }
    }

    func pickDirectories(message: String = "", emptyOnCancel: Bool = false, _ done: @escaping (String) -> Void) {
        let p = NSOpenPanel()
        p.canChooseDirectories = true; p.canChooseFiles = false; p.allowsMultipleSelection = false; p.canCreateDirectories = true
        p.prompt = "Choose"; if !message.isEmpty { p.message = message }
        if p.runModal() == .OK, let u = p.url { event("picked dir: \(u.path)"); done(u.path) }
        else if emptyOnCancel { event("picker cancelled"); done("") }
    }
    func pickFiles(_ exts: [String], message: String = "", emptyOnCancel: Bool = false, _ done: @escaping (String) -> Void) {
        let p = NSOpenPanel()
        p.canChooseDirectories = false; p.canChooseFiles = true; p.allowsMultipleSelection = false
        if !exts.isEmpty { p.allowedContentTypes = exts.compactMap { UTType(filenameExtension: $0) } }
        p.prompt = "Choose"; if !message.isEmpty { p.message = message }
        if p.runModal() == .OK, let u = p.url { event("picked file: \(u.path)"); done(u.path) }
        else if emptyOnCancel { event("picker cancelled"); done("") }
    }
}

struct BackendChoice: View {
    let title: String
    let value: String
    let key: String
    @Binding var sel: String
    let enabled: Bool
    @Binding var writeFailed: Bool
    var onUnavailableTap: (() -> Void)? = nil
    var body: some View {
        Button {
            if !enabled {
                onUnavailableTap?()
                return
            }
            let prev = sel
            sel = value
            writeFailed = !Backends.write(key, value)
            if writeFailed { sel = prev }
        } label: {
            Text(title)
                .font(.system(size: 11, weight: sel == value ? .medium : .regular))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.vertical, 4)
                .padding(.horizontal, 10)
                .background(sel == value ? Color.accentColor.opacity(0.85) : Color.white.opacity(0.08),
                            in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .foregroundStyle(sel == value ? Color.white : (enabled ? Color.secondary : Color.secondary.opacity(0.75)))
        .disabled(!enabled && onUnavailableTap == nil)
        .help(writeFailed ? "Could not save the choice - reverted" : "")
    }
}

struct StepRow: View {
    let step: Step
    let status: String
    var body: some View {
        HStack(spacing: 10) {
            icon
            Text(step.title).font(.system(size: 13, weight: .medium))
            Spacer()
        }
        .padding(.vertical, 4)
    }
    @ViewBuilder var icon: some View {
        switch status {
        case "running": ProgressView().controlSize(.small)
        case "done": Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case "failed": Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
        default: Image(systemName: "circle").foregroundStyle(.secondary)
        }
    }
}

struct GlassButton: View {
    let title: String
    let system: String
    let action: () -> Void
    var primary = false
    var destructive = false
    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: system)
                Text(title)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 5)
        }
        .buttonStyle(.glassProminent)
        .tint(primary ? Color.accentColor : (destructive ? Color.red : Color.clear))
    }
}

final class TextAskModel: ObservableObject { @Published var val = "" }
struct TextAsk: View {
    let prompt: String
    let onSubmit: (String) -> Void
    @StateObject var m = TextAskModel()
    var body: some View {
        VStack(spacing: 6) {
            TextField("answer", text: $m.val, onCommit: { onSubmit(m.val) })
                .textFieldStyle(.roundedBorder)
            GlassButton(title: "Send", system: "paperplane", action: { onSubmit(m.val) })
        }
    }
}

let nfSettingsURL = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support/noitaforge/settings")

enum Backends {
    // Pass 32 validated persistence; PR review MEDIUM 1: writes go through
    // the SAME locked single-writer helper the in-game surface uses
    // (tools/engines_write.c, flock read-modify-write), one key per call,
    // so a Setup write can never clobber an intervening in-game change to
    // the other key from a stale snapshot. No unlocked fallback: if the
    // helper is missing or fails, the write fails closed (writeFailed UI).
    static func read() -> NFSettings.Parsed {
        NFSettings.read(home: NSHomeDirectory()).parsed
    }
    static func enginesWriteHelper() -> String? {
        var size = UInt32(0)
        _ = _NSGetExecutablePath(nil, &size)
        var buf = [Int8](repeating: 0, count: Int(size))
        let exePath = _NSGetExecutablePath(&buf, &size) == 0
            ? URL(fileURLWithPath: String(cString: buf)).resolvingSymlinksInPath().path
            : CommandLine.arguments[0]
        let exeDir = (exePath as NSString).deletingLastPathComponent
        let contentsDir = ((exeDir + "/..") as NSString).standardizingPath
        var candidates = [exeDir + "/engines_write",
                          exeDir + "/../native/engines_write",
                          contentsDir + "/Resources/pipeline/build/native/engines_write"]
        if let pipe = ProcessInfo.processInfo.environment["NOITAFORGE_PIPELINE"] {
            candidates.append(pipe + "/build/native/engines_write")
        }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }
    // steam-sync-wrapper (tools/steam_sync.swift + steam_sync_core.swift,
    // built by build.swift gui and bundled into pipeline/build/native by
    // package.swift). Candidate chain mirrors enginesWriteHelper above:
    // explicit pipeline env (gui-smoke), dev build tree, bundled pipeline,
    // then the repo the app was compiled from.
    static func steamSyncWrapper() -> String? {
        var size = UInt32(0)
        _ = _NSGetExecutablePath(nil, &size)
        var buf = [Int8](repeating: 0, count: Int(size))
        let exePath = _NSGetExecutablePath(&buf, &size) == 0
            ? URL(fileURLWithPath: String(cString: buf)).resolvingSymlinksInPath().path
            : CommandLine.arguments[0]
        let exeDir = (exePath as NSString).deletingLastPathComponent
        let contentsDir = ((exeDir + "/..") as NSString).standardizingPath
        var candidates: [String] = []
        if let pipe = ProcessInfo.processInfo.environment["NOITAFORGE_PIPELINE"] {
            candidates.append(pipe + "/build/native/steam-sync-wrapper")
        }
        candidates.append(contentsOf: [exeDir + "/../native/steam-sync-wrapper",
                                        exeDir + "/steam-sync-wrapper",
                                        contentsDir + "/Resources/pipeline/build/native/steam-sync-wrapper"])
        let repo = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().path
        candidates.append(repo + "/build/native/steam-sync-wrapper")
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }
    @discardableResult
    static func writeOne(_ argKey: String, _ value: String) -> Bool {
        guard let helper = enginesWriteHelper() else { return false }
        return FMODProbe.runTimeout(helper, [argKey, value], seconds: 5).code == 0
    }
    @discardableResult
    static func write(_ key: String, _ value: String) -> Bool {
        writeOne(key == NFSettings.audioKey ? "audio" : "graphics", value)
    }
    @discardableResult
    static func reset() -> Bool {
        let a = writeOne("audio", "default")
        let g = writeOne("graphics", "default")
        return a && g
    }
    static func probeFMOD() -> (ok: Bool, reason: String, dir: String?) {
        var size = UInt32(0)
        _ = _NSGetExecutablePath(nil, &size)
        var buf = [Int8](repeating: 0, count: Int(size))
        let exePath = _NSGetExecutablePath(&buf, &size) == 0
            ? URL(fileURLWithPath: String(cString: buf)).resolvingSymlinksInPath().path
            : CommandLine.arguments[0]
        let exeDir = (exePath as NSString).deletingLastPathComponent
        let contents = (exeDir + "/..") as NSString
        let contentsDir = contents.standardizingPath
        let helperCandidates = [exeDir + "/fmodprobe",
                                exeDir + "/../native/fmodprobe",
                                contentsDir + "/Resources/pipeline/build/native/fmodprobe"]
        let helper = helperCandidates.first { FileManager.default.isExecutableFile(atPath: $0) }
        let env = ProcessInfo.processInfo.environment
        let cands = FMODProbe.candidates(explicitDir: env["NOITAFORGE_FMOD"], binDir: exeDir,
                                         contentsDir: contentsDir, pipelineEnv: env["NOITAFORGE_PIPELINE"])
        let v = FMODProbe.firstValid(candidates: cands, helperPath: helper)
        return (v.dir != nil, v.reason, v.dir)
    }
    // The native audio backend merged into the shipped runtime; the launcher
    // passes NOITAFORGE_AUDIO through either way.
    static let nativeAudioInBuild = true
}

final class BackendsModel: ObservableObject {
    @Published var gl = "metal"  // cont81 graphics default flip
    @Published var audio = "lifted-fmod"  // cont81 runtime default: unset resolves lifted-fmod (soft, artifact-gated)
    @Published var savedAudio: String? = nil
    @Published var savedGL: String? = nil
    @Published var fmodOK = false
    @Published var fmodReason = "not checked"
    @Published var fmodDir: String? = nil
    @Published var envAudio: String? = nil
    @Published var envGL: String? = nil
    @Published var writeFailed = false
    @Published var pendingFMODSelect = false

    var audioLabel: String {
        switch audio {
        case "lifted-fmod": return "Lifted FMOD"
        case "fmod": return "FMOD Dylib"
        case "native": return "Native"
        default: return audio
        }
    }

    var glLabel: String {
        gl == "metal" ? "Metal" : "OpenGL"
    }

    func refresh() {
        let env = ProcessInfo.processInfo.environment
        envAudio = env[NFSettings.audioKey]
        envGL = env[NFSettings.glKey]
        let saved = Backends.read()
        savedAudio = saved.audio
        savedGL = saved.gl
        gl = saved.gl ?? "metal"  // cont81 factory default
        audio = saved.audio ?? "lifted-fmod"  // cont81 factory default
        let probe = Backends.probeFMOD()
        fmodOK = probe.ok
        fmodReason = probe.reason
        fmodDir = probe.dir
    }
}

// Steam Cloud card state. The login runs the SAME flows as the CLI
// (tools/cloudfetch_core.swift, compiled into this app too): the password
// flow (username + hidden password + adaptive Steam Guard, code when one is
// offered) and the QR flow (BeginAuthSessionViaQR: scan + approve in the
// Steam app, no password, no code); both end with the steamLoginSecure
// cookie into the Keychain. The password lives in memory only; only the
// cookie is ever stored. Status reads come from the Keychain (presence +
// age, never the value).
enum CloudLoginMode { case password, qr }

@MainActor
final class SteamCloudModel: ObservableObject {
    @Published var statusText = "checking..."
    @Published var hasSession = false
    @Published var showLogin = false
    @Published var busy = false
    @Published var sheetMessage = ""
    @Published var sheetError = ""
    @Published var username = ""
    @Published var password = ""
    @Published var guardCode = ""
    // The account name detected from the Steam client's local loginusers.vdf
    // (MostRecent user); it prefills the username field and is shown under
    // the status line. Never anything else is prefilled, and a missing Steam
    // install just leaves it empty.
    @Published var detectedAccount = ""
    // The inline "session expired - log in again" affordance: any action of
    // ours that fails auth (401/403) calls noteCloudAuthFailure(); the card
    // then offers re-login until the next successful one.
    @Published var cloudAuthFailed = false
    // QR login mode: the sheet switches between the password flow and the QR
    // flow (BeginAuthSessionViaQR: scan + approve in the Steam app, no
    // password, no code).
    @Published var loginMode: CloudLoginMode = .password
    @Published var qrImage: NSImage? = nil
    @Published var qrStatus = ""
    // The adaptive guard step can offer several guard methods; the login flow
    // blocks on a semaphore until the owner picks one in the sheet.
    @Published var guardOffers: [GuardOffer] = []
    var guardChoiceIndex = 0
    var guardSemaphore: DispatchSemaphore? = nil
    // Cancel flag: the bounded polls check it between tries (the app's Cancel
    // button; the CLI has no cancel, Ctrl-C kills the process).
    private let cancelLock = NSLock()
    private var cancelRequested = false

    init() {
        let pre = loginusersMostRecentAccount(homeDir: NSHomeDirectory()) ?? ""
        detectedAccount = pre
        username = pre // prefilled, still editable
        refreshStatus()
    }

    func refreshSession() {
        refreshStatus()
        Setup.append("[\(Setup.stamp())] steam cloud: session status refreshed (\(statusText))\n")
    }

    func refreshStatus() {
        // Marker-only (non-secret presence/age record): never touches the
        // Keychain, so launch/refresh can never block on a prompt after a
        // re-sign. The marker is rewritten by the next explicit
        // login/fetch/session action that reads or saves the cookie.
        if let marker = cloudSessionMarker(homeDir: NSHomeDirectory()) {
            hasSession = true
            statusText = "session stored (\(ageString(marker.modified)))"
            if !marker.account.isEmpty { detectedAccount = marker.account }
        } else {
            hasSession = false
            statusText = "no session stored (or not checked yet)"
        }
    }

    func noteCloudAuthFailure() {
        cloudAuthFailed = true
        Setup.append("[\(Setup.stamp())] steam cloud: an action failed auth; the card offers re-login\n")
    }

    private func requestCancel() {
        cancelLock.lock(); cancelRequested = true; cancelLock.unlock()
        guardSemaphore?.signal() // unblock a pending guard choice too
    }

    private func isCancelled() -> Bool {
        cancelLock.lock(); defer { cancelLock.unlock() }
        return cancelRequested
    }

    private func resetCancel() {
        cancelLock.lock(); cancelRequested = false; cancelLock.unlock()
    }

    func cancelLogin() {
        if busy {
            requestCancel() // the flow exits at its next check and closes the sheet
            return
        }
        showLogin = false
        sheetError = ""
        sheetMessage = ""
        password = ""
        guardCode = ""
        qrImage = nil
        qrStatus = ""
        guardOffers = []
    }

    func chooseGuard(_ index: Int) {
        guard let sem = guardSemaphore else { return }
        guardChoiceIndex = index
        guardSemaphore = nil
        sem.signal()
    }

    // Blocks the login thread until the owner picks a guard method in the
    // sheet (or cancels). The semaphore is published before the offers, so
    // the first tap always has something to signal.
    private func awaitGuardChoice(_ offers: [GuardOffer]) throws -> Int {
        let sem = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            self.guardSemaphore = sem
            self.guardChoiceIndex = 0
            self.guardOffers = offers
            self.sheetMessage += "Steam offers several Steam Guard methods; pick one below\n"
        }
        sem.wait()
        DispatchQueue.main.async {
            self.guardSemaphore = nil
            self.guardOffers = []
        }
        if isCancelled() { throw LoginCancelledFault() }
        return guardChoiceIndex
    }

    private func makeLoginDeps(u: String, p: String, g: String) -> LoginDeps {
        LoginDeps(
            http: realLoginHTTP(),
            readUsername: { u },
            readPassword: { p },
            readGuardCode: { g },
            say: { [weak self] msg in
                DispatchQueue.main.async { self?.sheetMessage += msg + "\n" }
            },
            sleep: { Thread.sleep(forTimeInterval: $0) },
            chooseGuardType: { [weak self] offers in
                guard let self = self else { throw RuntimeFault("the login sheet went away") }
                return try self.awaitGuardChoice(offers)
            },
            cancelled: { [weak self] in self?.isCancelled() ?? false }
        )
    }

    func startLogin() {
        guard !busy else { return }
        let u = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !u.isEmpty, !password.isEmpty else {
            sheetError = "username and password are required"
            return
        }
        let g = guardCode.trimmingCharacters(in: .whitespacesAndNewlines)
        let p = password // snapshot on the main thread; the flow runs off it
        busy = true
        resetCancel()
        sheetError = ""
        sheetMessage = "starting the Steam login...\n"
        Setup.append("[\(Setup.stamp())] steam cloud: login started for \(u)\n")
        let deps = makeLoginDeps(u: u, p: p, g: g)
        // The flow is synchronous (network + bounded poll waits), so it runs
        // off the main thread; every UI touch comes back through main.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result: Result<String, Error>
            do {
                result = .success(try runLoginFlow(usernameArg: u, deps: deps).cookie)
            } catch {
                result = .failure(error)
            }
            DispatchQueue.main.async { self?.finishLogin(result) }
        }
    }

    func startQRLogin() {
        guard !busy else { return }
        busy = true
        resetCancel()
        qrImage = nil
        qrStatus = "starting the QR login..."
        sheetError = ""
        sheetMessage = ""
        Setup.append("[\(Setup.stamp())] steam cloud: QR login started\n")
        let deps = LoginDeps(
            http: realLoginHTTP(),
            readUsername: { throw UsageFault("login: the QR flow needs no username") },
            readPassword: { throw UsageFault("login: the QR flow needs no password") },
            readGuardCode: { throw UsageFault("login: the QR flow needs no guard code") },
            say: { [weak self] msg in
                DispatchQueue.main.async {
                    self?.sheetMessage += msg + "\n"
                    self?.qrStatus = msg
                }
            },
            sleep: { Thread.sleep(forTimeInterval: $0) },
            showQR: { [weak self] url in
                let img = qrCGImage(url).flatMap { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
                DispatchQueue.main.async {
                    self?.qrImage = img
                    self?.qrStatus = img == nil
                        ? "could not render the QR; see the messages above"
                        : "scan with the Steam app (Steam Guard > Scan QR Code), then approve there"
                }
            },
            cancelled: { [weak self] in self?.isCancelled() ?? false }
        )
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result: Result<String, Error>
            do {
                result = .success(try runQRLoginFlow(deps: deps).cookie)
            } catch {
                result = .failure(error)
            }
            DispatchQueue.main.async { self?.finishLogin(result) }
        }
    }

    private func finishLogin(_ result: Result<String, Error>) {
        busy = false
        switch result {
        case .success(let cookie):
            do {
                try keychainSave(cookie, account: username.isEmpty ? nil : username)
                password = ""      // never keep it in UI state
                guardCode = ""
                qrImage = nil
                qrStatus = ""
                guardOffers = []
                showLogin = false
                sheetError = ""
                sheetMessage = ""
                cloudAuthFailed = false
                refreshStatus()
                Setup.append("[\(Setup.stamp())] steam cloud: login succeeded; session stored in the Keychain\n")
            } catch let e as RuntimeFault {
                sheetError = e.message
                Setup.append("[\(Setup.stamp())] steam cloud: login succeeded but the Keychain write failed: \(e.message)\n")
            } catch {
                sheetError = "\(error)"
            }
        case .failure(let error):
            if error is LoginCancelledFault {
                // the owner cancelled; not a failure
                showLogin = false
                sheetError = ""
                sheetMessage = ""
                password = ""
                guardCode = ""
                qrImage = nil
                qrStatus = ""
                guardOffers = []
                Setup.append("[\(Setup.stamp())] steam cloud: login cancelled\n")
                return
            }
            let msg: String
            if let rf = error as? RuntimeFault { msg = rf.message }
            else if let uf = error as? UsageFault { msg = uf.message }
            else { msg = "\(error)" }
            sheetError = msg
            Setup.append("[\(Setup.stamp())] steam cloud: login failed: \(msg)\n")
            if msg.contains("session expired") { noteCloudAuthFailure() }
        }
    }
}

// Windows Saves card state: Steam's CEF debug port (127.0.0.1:8080) +
// the one-time Windows AutoCloud import. The debug state machine is the
// shared core (tools/steam_sync_core.swift, compiled into this app AND
// the steam-sync-wrapper CLI); the import itself is the wrapper
// subprocess (import-cloud), streamed verbatim into the Setup log.
// Steam is never force-quit: the restart path is consent-gated (sheet)
// and asks Steam to quit gracefully, aborting honestly after 30 s.
enum SteamDebugState: Equatable {
    case unknown        // first probe not finished yet
    case probing        // a probe is in flight (initial only; later probes keep last state)
    case portReady      // 8080 answers CDP shape (webSocketDebuggerUrl present)
    case steamClosed    // no Steam process
    case runningNoPort  // Steam up, port not answering (needs launch-flagged restart)
    case portTaken      // 8080 answers but is not CDP (foreign app owns it)
    case failed(String) // honest terminal message (timeout, quit timeout, ...)
    var label: String {
        switch self {
        case .unknown, .probing: return "checking"
        case .portReady: return "debug ready"
        case .steamClosed: return "Steam not running"
        case .runningNoPort: return "needs debug restart"
        case .portTaken: return "port 8080 taken"
        case .failed: return "prepare failed"
        }
    }
    var canImport: Bool { self == .portReady }
}

@MainActor
final class SteamImportModel: ObservableObject {
    @Published var state: SteamDebugState = .unknown
    @Published var debugText = "checking Steam's debug port…"
    @Published var debugBusy = false        // ensure/launch/restart in flight
    @Published var showDebugSheet = false
    @Published var sheetModeRestart = true  // true = restart copy, false = start copy
    @Published var sheetProgress = ""
    @Published var importBusy = false
    @Published var importProgress = ""
    @Published var importResult = ""
    @Published var lastImportFailed = false
    @Published var detectedText = ""
    @Published var importFetched = 0
    @Published var importTotal = 0
    @Published var importBytes: Int64 = 0
    @Published var importCurrentFile = ""
    @Published var importKeptExisting = 0
    @Published var importRateFilesPerSec: Double? = nil
    @Published var importRateBytesPerSec: Double? = nil
    private var importStart: Date? = nil
    private var progressSamples: [(time: Date, fetched: Int, bytes: Int64)] = []
    private static func etaText(_ secs: Int) -> String {
        if secs < 60 { return "\(secs)s" }
        let m = secs / 60, s = secs % 60
        if m < 60 { return String(format: "%dm%02ds", m, s) }
        return "\(m / 60)h\(m % 60)m"
    }
    var progressSummary: String {
        let pct = importTotal > 0 ? importFetched * 100 / importTotal : 0
        var s = "\(importFetched) / \(importTotal) · \(pct)%"
        if let r = importRateFilesPerSec {
            s += " · \(r >= 1 ? String(format: "%.1f", r) : String(format: "%.2f", r)) files/s"
            if importTotal > importFetched {
                s += " · ETA ~\(Self.etaText(Int((Double(importTotal - importFetched) / r).rounded())))"
            }
        } else {
            s += " · measuring speed…"
        }
        s += " · \(String(format: "%.1f", Double(importBytes) / 1048576.0)) MB"
        if importKeptExisting > 0 { s += " · \(importKeptExisting) kept existing (CDN 404)" }
        if !importCurrentFile.isEmpty {
            s += " · \((importCurrentFile as NSString).lastPathComponent)"
        }
        return s
    }
    var onImportFinished: (() -> Void)?     // ContentView wires svm.refresh()
    var onOutput: ((String) -> Void)?       // ContentView wires Setup.feed (the log pane)
    private var importProc: Process?
    private var probeTimer: Timer?
    private var probing = false
    private var restartConsented = false    // memoized until the state leaves runningNoPort
    private var importBuf = ""
    private var importFilesSeen = 0

    init() {
        refresh()
        probeTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tickProbe() }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    private func tickProbe() {
        guard !debugBusy, !importBusy else { return }
        refresh()
    }

    func refresh() {
        guard !probing, !debugBusy, !importBusy else { return }
        probing = true
        if state == .unknown { state = .probing }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let probe = steamDebugProbe()
            let running = steamAppRunning()
            let detected = steamDetectedWindowsSaveCount()
            DispatchQueue.main.async { self?.applyProbe(probe, running: running, detected: detected) }
        }
    }

    private func applyProbe(_ probe: SteamDebugProbe, running: Bool, detected: Int?) {
        probing = false
        if let detected {
            detectedText = "\(detected) Windows save files detected"
        } else {
            detectedText = "Steam cloud cache not found — detected count unavailable"
        }
        switch probe {
        case .ready:
            state = .portReady
            debugText = "Steam debug ready — port 8080 is answering CDP (127.0.0.1:8080)."
            restartConsented = false
        case .foreign:
            state = .portTaken
            debugText = "Port 8080 answers but isn't Steam's CDP — another app owns it. Close that app, then Refresh."
        case .noAnswer:
            if running {
                state = .runningNoPort
                debugText = "Steam is running without the debug port — the port only opens at launch, so Steam must restart with -cef-enable-debugging. Prepare asks first; NoitaForge never force-quits Steam."
            } else {
                state = .steamClosed
                debugText = "Steam isn't running — Prepare starts it with debugging."
                restartConsented = false
            }
        }
    }

    func prepare() {
        guard !debugBusy, !importBusy else { return }
        switch state {
        case .portReady, .portTaken, .unknown, .probing, .failed:
            refresh()   // idempotent re-check / retry
        case .steamClosed:
            sheetModeRestart = false
            sheetProgress = ""
            showDebugSheet = true
        case .runningNoPort:
            if restartConsented {
                runEnsure(restart: true)
            } else {
                sheetModeRestart = true
                sheetProgress = ""
                showDebugSheet = true
            }
        }
    }

    func confirmSheet() {
        guard !debugBusy else { return }
        if sheetModeRestart { restartConsented = true }
        runEnsure(restart: sheetModeRestart)
    }

    func dismissSheet() {
        // Closing the sheet never cancels Steam itself once the quit/launch
        // has begun; the background ensure keeps running and the card
        // re-probes when it lands.
        showDebugSheet = false
    }

    func runEnsure(restart: Bool) {
        guard !debugBusy else { return }
        debugBusy = true
        sheetProgress = restart ? "asking Steam to quit… (up to 30 s)" : "starting Steam with -cef-enable-debugging… (up to 90 s)"
        Setup.append("[\(Setup.stamp())] steam import: prepare requested (mode=\(restart ? "restart" : "start"))\n")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var failure: String? = nil
            do {
                try ensureSteamDebugPort(allowRestart: restart) { msg in
                    DispatchQueue.main.async {
                        self?.sheetProgress = msg
                        self?.debugText = msg
                        Setup.append("[\(Setup.stamp())] steam import: \(msg)\n")
                    }
                }
            } catch {
                failure = error.localizedDescription
            }
            DispatchQueue.main.async { self?.finishEnsure(failure: failure, restart: restart) }
        }
    }

    private func finishEnsure(failure: String?, restart: Bool) {
        debugBusy = false
        showDebugSheet = false
        sheetProgress = ""
        if let failure {
            state = .failed(failure)
            debugText = failure
            restartConsented = false
            Setup.append("[\(Setup.stamp())] steam import: prepare failed: \(failure)\n")
        } else {
            Setup.append("[\(Setup.stamp())] steam import: debug port ready\n")
            refresh()
        }
    }

    func startImport() {
        guard !importBusy, !debugBusy, state.canImport else { return }
        guard let wrapper = Backends.steamSyncWrapper() else {
            importResult = "steam-sync-wrapper missing — build it with: swift tools/build.swift gui"
            lastImportFailed = true
            Setup.append("[\(Setup.stamp())] steam import: wrapper missing; import unavailable\n")
            return
        }
        importBusy = true
        importResult = ""
        importProgress = "importing…"
        importFilesSeen = 0
        importFetched = 0
        importTotal = 0
        importBytes = 0
        importCurrentFile = ""
        importKeptExisting = 0
        importRateFilesPerSec = nil
        importRateBytesPerSec = nil
        progressSamples = []
        importStart = Date()
        importBuf = ""
        lastImportFailed = false
        Setup.append("[\(Setup.stamp())] steam import: started (\(wrapper) import-cloud)\n")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: wrapper)
        var runArgs = ["import-cloud"]
        if restartConsented { runArgs.append("--restart-steam-debug") }
        p.arguments = runArgs
        var e = ProcessInfo.processInfo.environment
        e["NOITAFORGE_GUI_PROTOCOL"] = "1"  // @@ markers for importProgress; human lines stay in the log
        p.environment = e
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            guard !d.isEmpty, let s = String(data: d, encoding: .utf8) else { return }
            Task { @MainActor in self?.consumeImport(s) }
        }
        p.terminationHandler = { [weak self] proc in
            let status = proc.terminationStatus
            let reason = proc.terminationReason
            Task { @MainActor in self?.finishImport(status: status, reason: reason) }
        }
        importProc = p
        do { try p.run() } catch {
            importBusy = false
            importProc = nil
            lastImportFailed = true
            importResult = "could not start the import: \(error.localizedDescription)"
            Setup.append("[\(Setup.stamp())] steam import: spawn failed: \(error.localizedDescription)\n")
        }
    }

    func cancelImport() {
        guard importBusy else { return }
        importResult = "import cancelled"
        Setup.append("[\(Setup.stamp())] steam import: cancel requested\n")
        importProc?.terminate()   // SIGTERM, same semantics as Ctrl-C on the CLI
    }

    private func consumeImport(_ chunk: String) {
        importBuf += chunk
        while let nl = importBuf.firstIndex(of: "\n") {
            let line = String(importBuf[importBuf.startIndex..<nl])
            importBuf.removeSubrange(importBuf.startIndex...nl)
            if let onOutput { onOutput(line + "\n") } else { Setup.append(line + "\n") }
            handleImportLine(line)
        }
    }

    private func handleImportLine(_ line: String) {
        if line.hasPrefix("@@ progress:keptExisting") {
            let n = line.dropFirst("@@ progress:keptExisting".count).trimmingCharacters(in: .whitespaces)
            importKeptExisting = Int(n) ?? importKeptExisting
        } else if line.hasPrefix("@@ progress:detail") {
            // @@ progress:detail fetched=N total=T bytes=B file=<name>
            let body = String(line.dropFirst("@@ progress:detail".count))
            var fileName = ""
            if let fr = body.range(of: "file=") { fileName = String(body[fr.upperBound...]) }
            for tok in body.split(separator: " ") {
                if tok.hasPrefix("fetched=") { importFetched = Int(tok.dropFirst("fetched=".count)) ?? importFetched }
                else if tok.hasPrefix("total=") { importTotal = Int(tok.dropFirst("total=".count)) ?? importTotal }
                else if tok.hasPrefix("bytes=") { importBytes = Int64(tok.dropFirst("bytes=".count)) ?? importBytes }
            }
            importCurrentFile = fileName.hasPrefix("Nolla_Games_Noita/")
                ? String(fileName.dropFirst("Nolla_Games_Noita/".count)) : fileName
            // Rolling rate over the last ~10 s of (time, fetched, bytes)
            // samples, EMA-smoothed; ETA = remaining files / rate. Until
            // >=5 samples spanning >=1 s exist the card shows
            // "measuring speed…" instead of a whole-run average.
            let now = Date()
            progressSamples.append((now, importFetched, importBytes))
            progressSamples.removeAll { $0.time < now.addingTimeInterval(-30) }
            if progressSamples.count >= 5, importFetched >= 5,
               let base = progressSamples.first(where: { $0.time >= now.addingTimeInterval(-10) }) {
                let dt = now.timeIntervalSince(base.time)
                let df = Double(importFetched - base.fetched)
                if dt >= 1.0, df > 0 {
                    let instF = df / dt
                    let instB = Double(importBytes - base.bytes) / dt
                    if let rf = importRateFilesPerSec {
                        importRateFilesPerSec = rf * 0.65 + instF * 0.35
                        importRateBytesPerSec = (importRateBytesPerSec ?? instB) * 0.65 + instB * 0.35
                    } else {
                        importRateFilesPerSec = instF
                        importRateBytesPerSec = instB
                    }
                }
            }
            importProgress = ""
        } else if line.hasPrefix("@@ progress:page") {
            let n = line.dropFirst("@@ progress:page".count).trimmingCharacters(in: .whitespaces)
            importProgress = "page \(n) · \(importFilesSeen) file(s) downloaded"
        } else if line.hasPrefix("@@ progress:files") {
            let n = line.dropFirst("@@ progress:files".count).trimmingCharacters(in: .whitespaces)
            importFilesSeen = Int(n) ?? importFilesSeen
        } else if line.hasPrefix("@@ state:snapshot") {
            importProgress = "snapshot taken — importing…"
        } else if line.hasPrefix("@@ done:imported") {
            let rest = line.dropFirst("@@ done:imported".count).trimmingCharacters(in: .whitespaces)
            let parts = rest.split(separator: " ")
            let n = parts.first.map(String.init) ?? "?"
            var msg = "imported \(n) file(s)"
            for p in parts where p.hasPrefix("keptExisting=") {
                if let k = Int(p.dropFirst("keptExisting=".count)), k > 0 {
                    importKeptExisting = k
                    msg += "; \(k) kept existing (CDN 404)"
                }
            }
            importResult = msg
        } else if line.contains("steam-sync: page ") {
            importProgress = String(line.dropFirst("steam-sync: ".count))
        } else if line.contains("download(s) failed") {
            importResult = line
        }
    }

    private func finishImport(status: Int32, reason: Process.TerminationReason) {
        if !importBuf.isEmpty {
            let tail = importBuf
            importBuf = ""
            if let onOutput { onOutput(tail) } else { Setup.append(tail) }
            handleImportLine(tail)
        }
        (importProc?.standardOutput as? Pipe)?.fileHandleForReading.readabilityHandler = nil
        importProc = nil
        importBusy = false
        importProgress = ""
        // Clean progress reset on every terminal path (done/fail/cancel):
        // no stale bar or ETA survives into the next state.
        importFetched = 0
        importTotal = 0
        importBytes = 0
        importCurrentFile = ""
        importKeptExisting = 0
        importRateFilesPerSec = nil
        importRateBytesPerSec = nil
        progressSamples = []
        importStart = nil
        if reason == .exit && status == 0 {
            lastImportFailed = false
            if importResult.isEmpty { importResult = "import finished" }
            Setup.append("[\(Setup.stamp())] steam import: finished (\(importResult))\n")
        } else {
            lastImportFailed = true
            if importResult.isEmpty || importResult == "import cancelled" {
                importResult = importResult == "import cancelled"
                    ? "import cancelled — any snapshot taken is listed under Save Manager"
                    : "import failed (exit \(status)) — see the log; any snapshot taken is listed under Save Manager"
            }
            Setup.append("[\(Setup.stamp())] steam import: failed (exit \(status))\n")
        }
        onImportFinished?()
        refresh()
    }
}

// Save Manager card state: the local save system's integrity layer
// (tools/save_core.swift, compiled into this app too, the cloudfetch_core
// precedent). Lists slots, snapshots and backups; validate/snapshot/backup/
// restore run the same code paths as the noitaforge-save CLI. Restore is
// snapshot-first (the whole save is snapshotted before anything is written),
// so the card's destructive action stays protected. The live Steam sync
// stays steam-sync/cloudfetch; this card is the local layer only.
@MainActor
final class SaveManagerModel: ObservableObject {
    @Published var statusText = "checking..."
    @Published var slots: [SaveSlotInfo] = []
    @Published var snapshots: [SaveEntryInfo] = []
    @Published var backups: [SaveEntryInfo] = []
    @Published var result = ""
    @Published var busy = false
    @Published var chosenSlot = ""
    @Published var chosenSnapshot = ""
    @Published var chosenBackup = ""
    @Published var showDeleteSnapshotConfirm = false
    @Published var showDeleteBackupConfirm = false
    @Published var showWipeSheet = false

    init() { refresh() }

    func refresh() {
        let root = saveResolvedPath(saveRootDir())
        slots = saveListSlots(saveRoot: root)
        snapshots = saveListSnapshots()
        backups = saveListBackups()
        let slotCount = slots.filter { $0.isSlotName }.count
        statusText = slots.isEmpty
            ? "no save root yet (\(root))"
            : "\(slotCount) slot(s), \(snapshots.count) snapshot(s), \(backups.count) backup(s)"
        // Keep the pickers valid.
        if !slots.contains(where: { $0.name == chosenSlot }) {
            chosenSlot = slots.first(where: { $0.isSlotName })?.name ?? slots.first?.name ?? ""
        }
        if !snapshots.contains(where: { $0.name == chosenSnapshot }) {
            chosenSnapshot = snapshots.last?.name ?? "" // newest (sorted) last
        }
        if !backups.contains(where: { $0.name == chosenBackup }) {
            chosenBackup = backups.last?.name ?? ""
        }
    }

    private func run(_ label: String, _ work: @escaping () throws -> String) {
        guard !busy else { return }
        busy = true
        result = ""
        Setup.append("[\(Setup.stamp())] save manager: \(label) started\n")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let outcome: Result<String, Error>
            do { outcome = .success(try work()) } catch { outcome = .failure(error) }
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.busy = false
                switch outcome {
                case .success(let msg):
                    self.result = msg
                    Setup.append("[\(Setup.stamp())] save manager: \(label): \(msg)\n")
                case .failure(let error):
                    let msg: String
                    if let rf = error as? SaveRuntimeFault { msg = rf.message }
                    else if let uf = error as? SaveUsageFault { msg = uf.message }
                    else { msg = "\(error)" }
                    self.result = msg
                    Setup.append("[\(Setup.stamp())] save manager: \(label) failed: \(msg)\n")
                }
                self.refresh()
            }
        }
    }

    func validate() {
        run("validate") {
            // Full report (findings included), same text the CLI prints:
            // run() puts it in both the card result and the Setup log.
            let r = try saveValidate(saveRoot: saveRootDir(), slot: nil)
            return saveFormatReport(r)
        }
    }

    func snapshotNow() {
        run("snapshot") {
            let dest = try saveCreateSnapshot(name: nil, saveRoot: saveRootDir(), actionPrefix: "gui")
            return "snapshot stored: \((dest as NSString).lastPathComponent)"
        }
    }

    func backupChosen() {
        guard !chosenSlot.isEmpty else { result = "no slot to back up"; return }
        let slot = chosenSlot
        run("backup \(slot)") {
            let dest = try saveCreateBackup(slot: slot, to: nil, saveRoot: saveRootDir())
            return "slot \(slot) backed up: \((dest as NSString).lastPathComponent)"
        }
    }

    func restoreChosen() {
        guard !chosenSlot.isEmpty, !chosenSnapshot.isEmpty else {
            result = "pick a slot and a snapshot first"
            return
        }
        let slot = chosenSlot, snap = chosenSnapshot
        run("restore \(slot)") {
            let outcome = try saveRestoreFromSnapshot(slot: slot, snapshotName: snap, saveRoot: saveRootDir(), dryRun: false)
            let pre = outcome.preSnapshot.map { " (previous save protected at \(($0 as NSString).lastPathComponent))" } ?? ""
            return "slot \(slot) restored from \"\(snap)\"\(pre)"
        }
    }

    func deleteChosenSnapshot() {
        guard !chosenSnapshot.isEmpty else { return }
        let name = chosenSnapshot
        run("delete snapshot") {
            try saveDeleteSnapshot(name: name)
            return "snapshot deleted: \(name)"
        }
    }

    func deleteChosenBackup() {
        guard !chosenBackup.isEmpty else { return }
        let name = chosenBackup
        run("delete backup") {
            try saveDeleteBackup(name: name)
            return "backup deleted: \(name)"
        }
    }

    // The steam-sync game-closed pattern: never wipe under a running game.
    private func gameIsRunning() -> Bool {
        for q in [["-x", "noitaforge"], ["-x", "NoitaForge"], ["-f", "MacOS/noitaforge"],
                  ["-f", "MacOS/NoitaForge"], ["-f", "noita\\.exe"]] {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
            p.arguments = q
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            guard (try? p.run()) != nil else { continue }
            p.waitUntilExit()
            if p.terminationStatus == 0 { return true }
        }
        return false
    }

    func wipeChosenSlot() {
        guard !busy, !chosenSlot.isEmpty else { return }
        if gameIsRunning() {
            result = "the game is running — close it first, then wipe a slot"
            Setup.append("[\(Setup.stamp())] save manager: wipe refused (game running)\n")
            return
        }
        showWipeSheet = true
    }

    func confirmWipeSlot() {
        showWipeSheet = false
        guard !chosenSlot.isEmpty else { return }
        let slot = chosenSlot
        run("wipe slot \(slot)") {
            let snapshot = try saveWipeSlot(slot: slot, saveRoot: saveRootDir())
            return "slot \(slot) wiped; previous save protected at snapshot \(snapshot)"
        }
    }

    func cancelWipe() { showWipeSheet = false }
}

func benchVerdictColor(_ verdict: String) -> Color {
    verdict == "REGRESSION" ? .red : (verdict == "improvement" ? .green : .secondary)
}

// Bench view card state: the read-only bench store layer (tools/bench_core.swift,
// compiled into this app too, the cloudfetch_core/save_core precedent). The
// store is written by benchrun (runtime/bench_store.c, poc/system-improve
// branch; docs/BENCH-RUNNER.md): one text record per perfbench run. This card
// only reads it: list the stored runs, pick any two, and show the documented
// diff (per-metric % delta, direction-aware: fps up good, every ms metric down
// good, verdicts at the 2.0% default threshold), highlighting the baseline run.
// All filesystem work here is small read-only text parsing, so refresh runs
// on the main thread like the other models' refresh; there are no writes.
@MainActor
final class BenchModel: ObservableObject {
    @Published var statusText = "checking..."
    @Published var storeDir = ""
    @Published var runs: [BenchRunRecord] = []
    @Published var corruptCount = 0
    @Published var baselineID: String?
    @Published var baselineMissing = false
    @Published var chosenA = "" // the base of the comparison (older)
    @Published var chosenB = "" // the compared run (newer)
    @Published var diff: BenchDiff?
    @Published var diffLabels = ""
    @Published var result = ""

    init() { refresh() }

    func refresh() {
        guard let dir = benchStoreDir() else {
            storeDir = ""
            statusText = "bench store unresolvable (set NOITAFORGE_BENCH_DIR or HOME)"
            runs = []; corruptCount = 0; baselineID = nil; baselineMissing = false
            diff = nil; diffLabels = ""; result = ""
            return
        }
        storeDir = dir
        let listing = benchListStore(dir: dir)
        runs = listing.runs
        corruptCount = listing.corruptFiles.count
        baselineID = listing.baselineID
        baselineMissing = listing.baselineMissing
        statusText = statusText(for: listing)
        // Keep the pickers valid: the base defaults to the baseline run (or the
        // oldest), the compared run to the newest.
        if !runs.contains(where: { $0.id == chosenA }) {
            chosenA = listing.baselineID.flatMap { id in runs.first { $0.id == id }?.id } ?? runs.last?.id ?? ""
        }
        if !runs.contains(where: { $0.id == chosenB }) {
            chosenB = runs.first?.id ?? ""
        }
        diff = nil
        diffLabels = ""
        result = ""
    }

    private func statusText(for l: BenchStoreListing) -> String {
        if !l.dirExists {
            return "no bench store yet (\(l.storeDir)); record a run with: benchrun record <perfbench.txt>"
        }
        if l.runs.isEmpty {
            return l.corruptFiles.isEmpty
                ? "the store holds no runs yet; record one with: benchrun record <perfbench.txt>"
                : "no readable runs (\(l.corruptFiles.count) corrupt file(s) skipped)"
        }
        var s = "\(l.runs.count) run(s)"
        if let b = l.baselineID { s += l.baselineMissing ? ", baseline \(b) is missing from the store" : ", baseline \(b)" }
        if !l.corruptFiles.isEmpty { s += ", \(l.corruptFiles.count) corrupt file(s) skipped" }
        return s
    }

    func compare() {
        guard !chosenA.isEmpty, !chosenB.isEmpty else { result = "pick two runs first"; return }
        guard let a = runs.first(where: { $0.id == chosenA }),
              let b = runs.first(where: { $0.id == chosenB }) else {
            result = "one of the picked runs is gone; refresh"
            diff = nil
            return
        }
        let d = benchDiff(a: a, b: b)
        diff = d
        diffLabels = "A \(a.id) (\(a.date), \(a.scene), \(a.version)) vs B \(b.id) (\(b.date), \(b.scene), \(b.version))"
        result = benchFormatDiffSummary(d)
        Setup.append("[\(Setup.stamp())] bench: compared \(chosenA) vs \(chosenB): \(result)\n")
    }
}

// Bench view custom runs: the remote control for `noitaforge batch` (dev
// benchbatch). One big batch with owner-chosen knobs — scenes, reps, cap mode
// (UNCAPPED), the sim switch (default/off/gpu -> NOITAFORGE_SIM), and optional
// bin override / profile. The load-aware discipline (medians with min-max, span
// > 2x flags a row unstable, both bench mods per rep, per-rep fps logs) lives in
// the verb; this card only drives it and streams the output. Records land in
// build/benchbatch/<stamp>/ under the pipeline root.
@MainActor
final class BenchRunModel: ObservableObject {
    @Published var scenes = "jungle"
    @Published var reps = "3"
    @Published var capMode = "uncapped" // uncapped | capped -> UNCAPPED=1
    @Published var simSwitch = "default" // default | off | gpu -> NOITAFORGE_SIM
    @Published var binOverride = ""
    @Published var profile = ""
    @Published var running = false
    @Published var log = ""
    @Published var recordDir = ""

    private var proc: Process?
    private var buf = ""
    private var lines: [String] = []

    func run(pipeline: String) {
        guard !running else { return }
        let script = pipeline + "/tools/noitaforge.swift"
        guard FileManager.default.fileExists(atPath: script) else {
            log = "no dispatcher at \(script)\n"
            return
        }
        let sc = scenes.trimmingCharacters(in: .whitespaces)
        let rp = reps.trimmingCharacters(in: .whitespaces)
        let sceneArg = sc.isEmpty ? "jungle" : sc
        let repArg = rp.isEmpty ? "3" : rp
        running = true
        lines = []; log = ""; recordDir = ""; buf = ""
        Setup.append("[\(Setup.stamp())] bench: custom run \(sceneArg) x \(repArg), cap=\(capMode), sim=\(simSwitch)\n")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["swift", script, "batch", sceneArg, repArg]
        var e = ProcessInfo.processInfo.environment
        e["UNCAPPED"] = capMode == "uncapped" ? "1" : ""
        switch simSwitch {
        case "off": e["NOITAFORGE_SIM"] = "off"
        case "gpu": e["NOITAFORGE_SIM"] = "gpu"
        default: e.removeValue(forKey: "NOITAFORGE_SIM")
        }
        /* The GUI's gpu preset IS the shadow arm: an exported writeback
         * variable must not leak into it (review 2 §1.1) — the wb arm is
         * launched from dev benchbatch with the variable set explicitly. */
        e.removeValue(forKey: "NOITAFORGE_SIM_WRITEBACK")
        let bo = binOverride.trimmingCharacters(in: .whitespaces)
        let pr = profile.trimmingCharacters(in: .whitespaces)
        if bo.isEmpty { e.removeValue(forKey: "NOITAFORGE_BIN") } else { e["NOITAFORGE_BIN"] = bo }
        if pr.isEmpty { e.removeValue(forKey: "PROFILE") } else { e["PROFILE"] = pr }
        p.environment = e
        p.currentDirectoryURL = URL(fileURLWithPath: pipeline)
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            guard !d.isEmpty, let s = String(data: d, encoding: .utf8) else { return }
            Task { @MainActor in self.consume(s) }
        }
        p.terminationHandler = { [weak self] t in
            Task { @MainActor in
                guard let self else { return }
                self.running = false
                self.flushBuf()
                if t.terminationStatus != 0 { self.lines.append("(exit \(t.terminationStatus))"); self.relog() }
                Setup.append("[\(Setup.stamp())] bench: custom run exit \(t.terminationStatus)\n")
            }
        }
        proc = p
        do { try p.run() } catch { log = "spawn failed: \(error)\n"; running = false }
    }

    private func consume(_ s: String) {
        buf += s
        while let nl = buf.firstIndex(of: "\n") {
            let line = String(buf[buf.startIndex..<nl])
            buf.removeSubrange(buf.startIndex...nl)
            appendLine(line)
        }
    }
    private func flushBuf() {
        guard !buf.isEmpty else { return }
        appendLine(buf)
        buf = ""
    }
    private func appendLine(_ line: String) {
        lines.append(line)
        if lines.count > 400 { lines.removeFirst(lines.count - 400) }
        // The batch names its record directory twice (the header line and the
        // closing "records:" line); grab either shape, first hit wins.
        if recordDir.isEmpty, let r = Self.recordDir(in: line) { recordDir = r }
        relog()
    }
    private func relog() { log = lines.joined(separator: "\n") }

    static func recordDir(in line: String) -> String? {
        let marker = "build/benchbatch/"
        guard let r = line.range(of: marker) else { return nil }
        var i = r.upperBound
        let end = line.index(r.upperBound, offsetBy: 20, limitedBy: line.endIndex) ?? line.endIndex
        while i < end, line[i].isNumber || line[i] == "-" { i = line.index(after: i) }
        let stamp = String(line[r.upperBound..<i])
        return stamp.isEmpty ? nil : marker + stamp
    }
}

struct SteamLoginSheet: View {
    @ObservedObject var scm: SteamCloudModel
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Log in to Steam").font(.system(size: 15, weight: .semibold))
            Picker("", selection: $scm.loginMode) {
                Text("Password").tag(CloudLoginMode.password)
                Text("Scan QR code").tag(CloudLoginMode.qr)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .disabled(scm.busy)
            if scm.loginMode == .password {
                Text("The same login the CLI runs (noitaforge-cloudfetch login). The password is encrypted in memory for Steam's login endpoint and never stored; only the resulting session cookie goes into the Keychain. Steam Guard adapts to your account: if it offers a code, paste it below; if it wants an approval, just approve the sign-in in the Steam app.")
                    .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                TextField("Steam username", text: $scm.username)
                    .textFieldStyle(.roundedBorder)
                SecureField("Steam password", text: $scm.password)
                    .textFieldStyle(.roundedBorder)
                TextField("Steam Guard code (if asked)", text: $scm.guardCode)
                    .textFieldStyle(.roundedBorder)
            } else {
                Text("QR login: no password, no code. Start the QR login, scan the code with the Steam mobile app (Steam Guard > Scan QR Code) and approve the sign-in there. Needs the Steam Guard Mobile Authenticator active. Only approve a QR this window just showed you - it is your own login attempt from this Mac.")
                    .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let img = scm.qrImage {
                    Image(nsImage: img)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: 240, height: 240)
                        .padding(8)
                        .background(Color.white)
                        .cornerRadius(6)
                } else {
                    Text(scm.busy ? "waiting for the QR..." : "press \"Start QR login\" to show the code")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
                Text(scm.qrStatus)
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !scm.guardOffers.isEmpty {
                Text("Steam offers several Steam Guard methods; pick one:")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                ForEach(Array(scm.guardOffers.enumerated()), id: \.offset) { idx, offer in
                    GlassButton(title: guardOfferLabel(offer), system: "checkmark",
                                action: { scm.chooseGuard(idx) })
                }
            }
            if !scm.sheetMessage.isEmpty {
                Text(scm.sheetMessage)
                    .font(.system(size: 10)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            if !scm.sheetError.isEmpty {
                Text(scm.sheetError)
                    .font(.system(size: 11)).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            HStack(spacing: 6) {
                if scm.busy { ProgressView().controlSize(.small) }
                if scm.loginMode == .password {
                    GlassButton(title: scm.busy ? "Working..." : "Log in", system: "key",
                                action: { scm.startLogin() }, primary: true)
                } else {
                    GlassButton(title: scm.busy ? "Waiting..." : "Start QR login", system: "qrcode",
                                action: { scm.startQRLogin() }, primary: true)
                }
                GlassButton(title: "Cancel", system: "xmark", action: { scm.cancelLogin() })
            }
        }
        .padding(16)
        .frame(width: 460)
    }
}

struct SteamDebugSheet: View {
    @ObservedObject var model: SteamImportModel
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if model.sheetModeRestart {
                Text("Restart Steam with debugging?").font(.system(size: 15, weight: .semibold))
                Text("NoitaForge reads Steam's cloud save pages through Steam's built-in browser (the CEF debug port, 127.0.0.1:8080). Steam is running, but it wasn't started with -cef-enable-debugging, and the port only opens at launch. Pressing Restart asks Steam to quit gracefully, relaunches it with debugging, and waits until it answers (up to ~2 minutes). Nothing is deleted; anything Steam is downloading continues after the relaunch. NoitaForge never force-quits Steam — if it doesn't close by itself within 30 s, quit it manually and press Prepare again.")
                    .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Start Steam with debugging?").font(.system(size: 15, weight: .semibold))
                Text("Steam isn't running. NoitaForge will start it with -cef-enable-debugging and wait until the debug port answers (a first launch or an update can take up to 90 s).")
                    .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if model.debugBusy {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(model.sheetProgress.isEmpty ? "working…" : model.sheetProgress)
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text("Steam is already closing or starting — closing this sheet doesn't stop it; the card re-checks when it finishes.")
                    .font(.system(size: 10)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 6) {
                GlassButton(title: model.debugBusy ? "Working..." : (model.sheetModeRestart ? "Restart Steam" : "Start Steam"),
                            system: "bolt.circle", action: { model.confirmSheet() }, primary: true)
                    .disabled(model.debugBusy)
                GlassButton(title: "Not now", system: "xmark", action: { model.dismissSheet() })
            }
        }
        .padding(16)
        .frame(width: 460)
    }
}

struct WipeSlotSheet: View {
    @ObservedObject var svm: SaveManagerModel
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Wipe slot \(svm.chosenSlot)?").font(.system(size: 15, weight: .semibold))
            Text("This permanently deletes the \(svm.chosenSlot) directory. A snapshot of the whole save is taken first (pre-wipe-\(svm.chosenSlot)-…), so the deletion can be undone afterwards from Snapshots. Close the game first — wiping is refused while it runs.")
                .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                GlassButton(title: "Wipe Slot", system: "exclamationmark.triangle",
                            action: { svm.confirmWipeSlot() }, destructive: true)
                GlassButton(title: "Cancel", system: "xmark", action: { svm.cancelWipe() })
            }
        }
        .padding(16)
        .frame(width: 460)
    }
}

// Accordion: one shared expanded-card binding owned by ContentView, so
// at most one card is open at a time (expanding every card used to blow
// the window height up; the pinned section does not scroll). Held in an
// ObservableObject because this toolchain's swiftc cannot load the
// SwiftUIMacros plugin behind @State (StateObject wrappers are plain).
final class AccordionState: ObservableObject {
    @Published var expandedID: String? = nil
}
struct CollapsibleCard<Content: View>: View {
    let id: String
    @Binding var expandedCardID: String?
    let title: String
    let summary: String
    let active: Bool
    @ViewBuilder let content: () -> Content

    private var isExpanded: Bool { expandedCardID == id }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) { expandedCardID = isExpanded ? nil : id }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: active ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 11))
                        .foregroundStyle(active ? Color.green : Color.secondary)
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.primary)
                    Text(summary)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                content()
                    .padding(.top, 2)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
    }
}

struct ContentView: View {
    @StateObject var s = Setup()
    @StateObject var bm = BackendsModel()
    @StateObject var scm = SteamCloudModel()
    @StateObject var svm = SaveManagerModel()
    @StateObject var bvm = BenchModel()
    @StateObject var brm = BenchRunModel()
    @StateObject var sim = SteamImportModel()
    @StateObject var accordion = AccordionState()
    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            card
            logPane
        }
        .padding(16)
        .onAppear {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
            bm.refresh()
            sim.onOutput = { s.feed($0) }
            sim.onImportFinished = { svm.refresh() }
            sim.refresh()
            makeWindowGlass()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { makeWindowGlass() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { makeWindowGlass() }
        }
        .onChange(of: sim.importBusy) { _, busy in
            if busy { withAnimation(.easeInOut(duration: 0.15)) { accordion.expandedID = "windows-saves" } }
        }
        .onChange(of: s.running) { _, isRunning in
            if !isRunning {
                bm.refresh()
                if bm.pendingFMODSelect {
                    bm.pendingFMODSelect = false
                    if bm.fmodOK {
                        let prev = bm.audio
                        bm.audio = "fmod"
                        bm.writeFailed = !Backends.write(NFSettings.audioKey, "fmod")
                        if bm.writeFailed { bm.audio = prev }
                    }
                }
            }
        }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                if let icon = Setup.appIcon {
                    Image(nsImage: icon)
                        .resizable().interpolation(.high)
                        .frame(width: 34, height: 34)
                }
                Text("NoitaForge Setup").font(.system(size: 17, weight: .semibold))
            }
            Divider().padding(.vertical, 5)
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(kSteps) { step in
                        StepRow(step: step, status: s.statuses[step.id] ?? "")
                    }
                    if let cmd = s.steamCmd {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Download Noita through Steam").font(.system(size: 13, weight: .semibold))
                            Text("Steam's console is open (the CONSOLE tab). Paste the command below into it (Cmd+V, Enter) and let it download. This window watches the download and continues by itself once it lands -- or press Continue when you are sure it has finished.")
                                .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            HStack(spacing: 6) {
                                Text(cmd).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                                    .padding(6).frame(maxWidth: .infinity, alignment: .leading)
                                    .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                                Button {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(cmd, forType: .string)
                                } label: {
                                    Label("Copy", systemImage: "doc.on.doc").font(.system(size: 11))
                                }
                                .buttonStyle(.plain).foregroundStyle(.secondary)
                            }
                            Text(s.steamStat).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            GlassButton(title: "I'm done — continue", system: "checkmark.circle", action: { s.answer("done") })
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    } else if let ex = s.explainQ {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(ex.title).font(.system(size: 13, weight: .semibold))
                                .fixedSize(horizontal: false, vertical: true)
                            Text(ex.body).font(.system(size: 11)).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            GlassButton(title: "Open the download page", system: "globe",
                                        action: { s.open(ex.url) })
                            GlassButton(title: "Choose the downloaded file…", system: "doc.badge.plus",
                                        action: { s.pickFiles([ex.ext], message: ex.title, emptyOnCancel: true) { p in s.answer(p) } },
                                        primary: true)
                            if ex.skip {
                                GlassButton(title: "Skip for now", system: "xmark.circle",
                                            action: { s.answer("") })
                            }
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    } else if let q = s.question {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(q.prompt).font(.system(size: 13, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
                            switch q {
                            case .choice(_, let opts):
                                ForEach(opts, id: \.self) { o in
                                    GlassButton(title: o, system: "arrow.right.circle", action: { s.answer(o) })
                                }
                            case .confirm:
                                HStack(spacing: 6) {
                                    GlassButton(title: "Yes", system: "checkmark", action: { s.answer("y") })
                                    GlassButton(title: "No", system: "xmark", action: { s.answer("n") })
                                }
                            case .text(let prompt):
                                TextAsk(prompt: prompt, onSubmit: { s.answer($0) })
                            }
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { s.flowH = $0 }
            }
            .frame(minHeight: 80, maxHeight: min(s.flowH, s.flowCap))
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { s.regionH = $0 }
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text("Backends").font(.system(size: 13, weight: .semibold))
                    Spacer()
                    if bm.fmodOK || bm.savedAudio == "fmod" || bm.audio == "fmod" {
                        Button("Re-check FMOD") { bm.refresh() }
                            .font(.system(size: 10)).buttonStyle(.plain).foregroundStyle(Color.secondary)
                    }
                    Button("Reset to defaults") {
                        if Backends.reset() { bm.refresh() }
                    }
                    .font(.system(size: 10)).buttonStyle(.plain).foregroundStyle(Color.secondary)
                }
                HStack(spacing: 8) {
                    Text("Graphics").font(.system(size: 11)).foregroundStyle(.secondary).frame(width: 56, alignment: .leading)
                    BackendChoice(title: "Metal (Default)", value: "metal", key: "NOITAFORGE_GL", sel: $bm.gl, enabled: true, writeFailed: $bm.writeFailed)
                    BackendChoice(title: "OpenGL (Stable)", value: "gl", key: "NOITAFORGE_GL", sel: $bm.gl, enabled: true, writeFailed: $bm.writeFailed)
                    Spacer(minLength: 0)
                }
                HStack(spacing: 8) {
                    Text("Audio").font(.system(size: 11)).foregroundStyle(.secondary).frame(width: 56, alignment: .leading)
                    BackendChoice(title: "Lifted FMOD (Default)", value: "lifted-fmod", key: "NOITAFORGE_AUDIO", sel: $bm.audio, enabled: true, writeFailed: $bm.writeFailed)  // cont81 choice; soft-falls back to Native if the 4-module artifact is unavailable
                    BackendChoice(title: "Native", value: "native", key: "NOITAFORGE_AUDIO", sel: $bm.audio, enabled: Backends.nativeAudioInBuild, writeFailed: $bm.writeFailed)
                    BackendChoice(title: "FMOD Dylib", value: "fmod", key: "NOITAFORGE_AUDIO", sel: $bm.audio, enabled: bm.fmodOK, writeFailed: $bm.writeFailed) {
                        s.pickFiles(["dmg"], message: "Choose the FMOD Studio API 2.01.x macOS .dmg installer") { dmg in
                            bm.pendingFMODSelect = true
                            s.run(["--fmod", dmg])
                        }
                    }
                    .help(bm.fmodOK ? "Use installed macOS FMOD 2.01.x dylibs" : "Click to install macOS FMOD 2.01.x dylibs from a .dmg")
                    Spacer(minLength: 0)
                }
                if let ea = bm.envAudio {
                    Text("Audio effective: \(ea) (environment override)")
                        .font(.system(size: 10)).foregroundStyle(Color.orange)
                        .fixedSize(horizontal: false, vertical: true)
                } else if bm.savedAudio == "fmod" && !bm.fmodOK {
                    Text("FMOD dylib unavailable (\(bm.fmodReason)). Falling back to Native.")
                        .font(.system(size: 10)).foregroundStyle(Color.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("Install a macOS 2.01.x FMOD pair via Advanced > FMOD macOS dmg…")
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if bm.fmodOK, let d = bm.fmodDir {
                    Text("Optional FMOD dylib ready: \(d)")
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                if let eg = bm.envGL {
                    Text("Graphics effective: \(eg) (environment override)")
                        .font(.system(size: 10)).foregroundStyle(Color.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text("Applies on next launch (quit Noita first) · \(bm.glLabel) / \(bm.audioLabel)\(bm.savedGL == nil && bm.savedAudio == nil ? " (defaults)" : "")")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
            .padding(.top, 6)
            CollapsibleCard(
                id: "steam-cloud", expandedCardID: $accordion.expandedID,
                title: "Steam Cloud",
                summary: scm.hasSession ? (scm.detectedAccount.isEmpty ? "session stored" : scm.detectedAccount) : "not signed in",
                active: scm.hasSession
            ) {
                Text(scm.statusText)
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if !scm.detectedAccount.isEmpty {
                    Text("Detected Steam account: \(scm.detectedAccount)")
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if scm.cloudAuthFailed {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 11)).foregroundStyle(.orange)
                            Text("Session expired — log in again")
                                .font(.system(size: 11)).foregroundStyle(.secondary)
                        }
                        GlassButton(title: "Log in again", system: "person.crop.circle.badge.questionmark",
                                    action: { scm.showLogin = true })
                    }
                }
                if scm.hasSession && !scm.cloudAuthFailed {
                    GlassButton(title: "Refresh", system: "arrow.clockwise",
                                action: { scm.refreshSession() })
                } else if !scm.cloudAuthFailed {
                    GlassButton(title: "Log in to Steam", system: "person.crop.circle.badge.key",
                                action: { scm.showLogin = true })
                }
                // cloudAuthFailed: the warning block's "Log in again" above
                // is the single login affordance (deduped).
                Text("macOS may ask once to allow Keychain access for the cloud session — Always Allow stops repeat prompts.")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("Stores only your Steam session cookie in the macOS Keychain for cloudfetch.")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 4)
            .sheet(isPresented: $scm.showLogin) {
                SteamLoginSheet(scm: scm)
            }
            CollapsibleCard(
                id: "windows-saves", expandedCardID: $accordion.expandedID,
                title: "Windows Saves",
                summary: sim.importBusy ? (sim.importTotal > 0 ? "\((sim.importFetched + sim.importKeptExisting) * 100 / sim.importTotal)% · importing" : "importing…") : sim.state.label,
                active: sim.state == .portReady
            ) {
                Text(sim.debugText)
                    .font(.system(size: 11)).foregroundStyle(sim.state == .portTaken || sim.lastImportFailed ? Color.orange : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if !sim.detectedText.isEmpty {
                    Text(sim.detectedText)
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if sim.importBusy && sim.importTotal > 0 {
                    ProgressView(value: Double(sim.importFetched), total: Double(sim.importTotal))
                    Text(sim.progressSummary)
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .lineLimit(1).truncationMode(.tail)
                }
                if !sim.importProgress.isEmpty {
                    Text(sim.importProgress)
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !sim.importResult.isEmpty && !sim.importBusy {
                    Text(sim.importResult)
                        .font(.system(size: 10)).foregroundStyle(sim.lastImportFailed ? Color.orange : Color.secondary)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
                HStack(spacing: 6) {
                    if sim.debugBusy { ProgressView().controlSize(.small) }
                    // State-dynamic bar (owner feedback): irrelevant buttons are
                    // hidden entirely, not shown disabled — space matters.
                    // Ready: Import (primary) + Refresh/Cancel, no Prepare.
                    // Not ready: only Prepare (primary), no Import/Refresh.
                    if sim.importBusy || sim.state == .portReady {
                        GlassButton(title: sim.importBusy ? "Importing..." : "Import Windows saves",
                                    system: "square.and.arrow.down",
                                    action: { sim.startImport() }, primary: true)
                            .disabled(sim.importBusy || sim.debugBusy)
                        if sim.importBusy {
                            GlassButton(title: "Cancel", system: "xmark", action: { sim.cancelImport() })
                        } else {
                            GlassButton(title: "Refresh", system: "arrow.clockwise", action: { sim.refresh() })
                                .disabled(sim.debugBusy)
                        }
                    } else {
                        GlassButton(title: sim.debugBusy ? "Working..." : (sim.state == .steamClosed ? "Start Steam (debug)" : sim.state == .runningNoPort ? "Restart Steam (debug)" : "Prepare Steam (debug)"),
                                    system: "bolt.circle", action: { sim.prepare() }, primary: true)
                            .disabled(sim.debugBusy)
                    }
                }
                Text(sim.importBusy || sim.state == .portReady
                     ? "Snapshots the current save first, then imports the Windows AutoCloud saves. NoitaForge never force-quits Steam."
                     : "Prepare Steam to enable import. NoitaForge never force-quits it.")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 4)
            .sheet(isPresented: $sim.showDebugSheet) {
                SteamDebugSheet(model: sim)
            }
            CollapsibleCard(
                id: "save-manager", expandedCardID: $accordion.expandedID,
                title: "Save Manager",
                summary: svm.slots.isEmpty ? "no saves" : "\(svm.slots.count) slot(s), \(svm.snapshots.count) snapshot(s)",
                active: !svm.slots.isEmpty
            ) {
                Text(svm.statusText)
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(Array(svm.slots.prefix(5).enumerated()), id: \.offset) { _, s in
                    Text("\(s.name)  \(saveFormatBytes(s.bytes))  \(saveFormatDate(s.modified))")
                        .font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if svm.slots.count > 5 {
                    Text("+\(svm.slots.count - 5) more")
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                }
                if !svm.snapshots.isEmpty {
                    Text("Snapshots: \(svm.snapshots.map { $0.name }.joined(separator: ", "))")
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true).lineLimit(2)
                }
                if !svm.slots.isEmpty {
                    Picker("Slot", selection: $svm.chosenSlot) {
                        ForEach(svm.slots.map { $0.name }, id: \.self) { Text($0).tag($0) }
                    }
                }
                if !svm.snapshots.isEmpty {
                    Picker("Snapshot", selection: $svm.chosenSnapshot) {
                        ForEach(svm.snapshots.map { $0.name }, id: \.self) { Text($0).tag($0) }
                    }
                }
                if !svm.backups.isEmpty {
                    Picker("Backup", selection: $svm.chosenBackup) {
                        ForEach(svm.backups.map { $0.name }, id: \.self) { Text($0).tag($0) }
                    }
                }
                if !svm.result.isEmpty {
                    Text(svm.result)
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
                HStack(spacing: 6) {
                    if svm.busy { ProgressView().controlSize(.small) }
                    GlassButton(title: "Validate", system: "checkmark.shield", action: { svm.validate() })
                    GlassButton(title: "Snapshot", system: "camera", action: { svm.snapshotNow() })
                }
                HStack(spacing: 6) {
                    GlassButton(title: "Backup", system: "arrow.down.doc", action: { svm.backupChosen() })
                    GlassButton(title: "Restore", system: "arrow.up.doc", action: { svm.restoreChosen() })
                }
                HStack(spacing: 6) {
                    GlassButton(title: "Delete Snapshot", system: "trash",
                                action: { svm.showDeleteSnapshotConfirm = true }, destructive: true)
                        .disabled(svm.busy || svm.chosenSnapshot.isEmpty)
                    GlassButton(title: "Delete Backup", system: "trash",
                                action: { svm.showDeleteBackupConfirm = true }, destructive: true)
                        .disabled(svm.busy || svm.chosenBackup.isEmpty)
                }
                GlassButton(title: "Wipe Slot…", system: "exclamationmark.triangle",
                            action: { svm.wipeChosenSlot() }, destructive: true)
                    .disabled(svm.busy || svm.chosenSlot.isEmpty)
                Text("Restore and Wipe automatically snapshot your current save first.")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 4)
            .alert("Delete snapshot \(svm.chosenSnapshot)?", isPresented: $svm.showDeleteSnapshotConfirm) {
                Button("Delete", role: .destructive) { svm.deleteChosenSnapshot() }
                Button("Cancel", role: .cancel) { }
            } message: {
                Text("This permanently deletes the snapshot. Your saves are not affected.")
            }
            .alert("Delete backup \(svm.chosenBackup)?", isPresented: $svm.showDeleteBackupConfirm) {
                Button("Delete", role: .destructive) { svm.deleteChosenBackup() }
                Button("Cancel", role: .cancel) { }
            } message: {
                Text("This permanently deletes the backup. Your saves are not affected.")
            }
            .sheet(isPresented: $svm.showWipeSheet) {
                WipeSlotSheet(svm: svm)
            }
            CollapsibleCard(
                id: "bench-runs", expandedCardID: $accordion.expandedID,
                title: "Bench Runs",
                summary: bvm.runs.isEmpty ? "none recorded" : "\(bvm.runs.count) run(s)",
                active: !bvm.runs.isEmpty
            ) {
                Text(bvm.statusText)
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(Array(bvm.runs.prefix(5).enumerated()), id: \.offset) { _, r in
                    Text("\(r.scene)  \(r.date)  \(r.version)  \(r.machineID)  \(r.status)\(bvm.baselineID == r.id ? "  [baseline]" : "")")
                        .font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if bvm.runs.count > 5 {
                    Text("+\(bvm.runs.count - 5) more")
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                }
                if !bvm.runs.isEmpty {
                    Picker("Base", selection: $bvm.chosenA) {
                        ForEach(bvm.runs.map { $0.id }, id: \.self) { id in
                            Text(bvm.baselineID == id ? "\(id) (baseline)" : id).tag(id)
                        }
                    }
                    Picker("Compare", selection: $bvm.chosenB) {
                        ForEach(bvm.runs.map { $0.id }, id: \.self) { Text($0).tag($0) }
                    }
                }
                if let d = bvm.diff {
                    if !bvm.diffLabels.isEmpty {
                        Text(bvm.diffLabels)
                            .font(.system(size: 10)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if d.sceneMismatch {
                        Text("Warning: runs cross scenes; deltas are not like-for-like")
                            .font(.system(size: 10)).foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if d.machineMismatch {
                        Text("Warning: different machines; treat deltas with care")
                            .font(.system(size: 10)).foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    ForEach(Array(d.rows.enumerated()), id: \.offset) { _, row in
                        HStack(spacing: 6) {
                            Text(row.metric)
                                .font(.system(size: 10)).foregroundStyle(.secondary)
                            Text("\(benchFormatMetric(row.a)) -> \(benchFormatMetric(row.b))")
                                .font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                            Text(benchFormatPct(row.pct))
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(benchVerdictColor(row.verdict))
                            Text(row.verdict)
                                .font(.system(size: 10))
                                .foregroundStyle(benchVerdictColor(row.verdict))
                        }
                    }
                    if !bvm.result.isEmpty {
                        Text(bvm.result)
                            .font(.system(size: 10)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    }
                }
                HStack(spacing: 6) {
                    GlassButton(title: "Compare", system: "chart.bar.xaxis", action: { bvm.compare() })
                    GlassButton(title: "Refresh", system: "arrow.clockwise", action: { bvm.refresh() })
                }
                // Custom runs: drive `noitaforge batch` (dev benchbatch) with
                // owner-chosen knobs — the card is the remote, the verb owns the
                // discipline (one batch, medians + min-max, unstable flags).
                VStack(alignment: .leading, spacing: 6) {
                    Text("Custom run (one big batch)")
                        .font(.system(size: 11, weight: .semibold))
                    HStack(spacing: 6) {
                        TextField("scenes", text: $brm.scenes)
                            .textFieldStyle(.roundedBorder)
                        TextField("reps", text: $brm.reps)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 60)
                    }
                    .font(.system(size: 10))
                    HStack(spacing: 6) {
                        Picker("cap", selection: $brm.capMode) {
                            Text("uncapped").tag("uncapped")
                            Text("capped").tag("capped")
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        Picker("sim", selection: $brm.simSwitch) {
                            Text("sim: default").tag("default")
                            Text("off").tag("off")
                            Text("gpu").tag("gpu")
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                    }
                    HStack(spacing: 6) {
                        TextField("bin override (optional)", text: $brm.binOverride)
                            .textFieldStyle(.roundedBorder)
                        TextField("profile (optional)", text: $brm.profile)
                            .textFieldStyle(.roundedBorder)
                    }
                    .font(.system(size: 10))
                    if brm.running {
                        HStack(spacing: 6) {
                            ProgressView()
                            Text("running — one batch, one process; medians with min–max, span > 2x flags a row unstable")
                                .font(.system(size: 10)).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    } else {
                        GlassButton(title: "Run batch", system: "gauge.with.dots.needle.bottom.50percent", action: { brm.run(pipeline: s.pipeline) })
                    }
                    if !brm.log.isEmpty {
                        ScrollView {
                            Text(brm.log)
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                        }
                        .frame(maxHeight: 160)
                    }
                    if !brm.recordDir.isEmpty {
                        Text("records: \(brm.recordDir)/results.txt")
                            .font(.system(size: 10)).foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
                .padding(.top, 4)
            }
            .padding(.top, 4)
            VStack(alignment: .leading, spacing: 4) {
                if let bp = s.buildProg, s.running, s.statuses["build"] == "running", !s.cardPending {
                    ProgressView(value: bp)
                    Text(s.buildStage)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(minHeight: s.cardPending ? 0 : 28, alignment: .top)
            if !s.running {
                VStack(spacing: 6) {
                    if s.setupComplete {
                        GlassButton(title: "Play Noita", system: "play.fill", action: { s.launchGame() }, primary: true)
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: "checkmark.seal.fill").foregroundStyle(.green)
                            Text("Setup complete — Noita is in your Applications folder")
                                .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.vertical, 2)
                    } else {
                        GlassButton(title: "Set up Noita", system: "sparkles", action: { s.run([]) }, primary: true)
                    }
                    Button(action: { s.advOpen.toggle() }) {
                        HStack(spacing: 4) {
                            Image(systemName: s.advOpen ? "chevron.down" : "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                            Text("Advanced").font(.system(size: 11, weight: .medium))
                            Spacer()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .padding(.top, 2)
                    if s.advOpen {
                        VStack(spacing: 6) {
                            GlassButton(title: "Download via Steam", system: "arrow.down.circle", action: { s.run(["--steam-depot"]) })
                            GlassButton(title: "Choose or create a game folder…", system: "folder", action: { s.pickDirectories { s.run(["--game-dir", $0]) } })
                            GlassButton(title: "GOG installer…", system: "shippingbox", action: { s.pickFiles(["exe", "zip"]) { s.run(["--gog", $0]) } })
                            GlassButton(title: "FMOD macOS dmg (optional)…", system: "speaker.wave.2", action: { s.pickFiles(["dmg"]) { s.run(["--fmod", $0]) } })
                            GlassButton(title: "Replace Steam dylib…", system: "gamecontroller", action: { s.pickFiles(["dylib"]) { s.run(["--steam-dylib", $0]) } })
                            GlassButton(title: "Open Steam console", system: "terminal", action: { s.open("steam://open/console") })
                        }
                        .padding(.top, 4)
                    }
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { s.pinnedH = $0 }
            }
            HStack(spacing: 8) {
                if let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String, !v.isEmpty {
                    let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
                    Text(build.isEmpty || build == "1" || build == v ? "v\(v)" : "v\(v) · \(build)")
                        .font(.system(size: 10, design: .monospaced)).foregroundStyle(.tertiary)
                }
                if s.running && !s.elapsedString().isEmpty {
                    Text(s.elapsedString()).font(.system(size: 10, design: .monospaced)).foregroundStyle(.tertiary)
                }
                Spacer()
                Button(action: { s.showLog.toggle() }) {
                    Label(s.showLog ? "Hide logs" : "Logs", systemImage: s.showLog ? "chevron.down.square" : "chevron.up.square")
                        .font(.system(size: 11))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Debug view: the wizard's raw output")
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 22)   // clear the traffic lights, which float over the glass; matched to the bottom's air
        .padding(.bottom, 34)
        .frame(width: 460)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { s.cardH = $0 }
        .glassEffect(in: .rect(cornerRadius: 22))
    }

    private var logPane: some View {
        Group {
            if s.showLog {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("output").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                        Spacer()
                        Button(action: {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(s.log, forType: .string)
                        }) {
                            Image(systemName: "doc.on.doc").font(.system(size: 11))
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .help("Copy the whole log")
                        Button(action: { s.showLog = false }) {
                            Image(systemName: "chevron.down.square").font(.system(size: 11))
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .help("Hide the debug output")
                    }
                    ScrollViewReader { proxy in
                        ScrollView {
                            Text(s.attributedLog())
                                .font(.system(size: 13, design: .monospaced))
                                .lineSpacing(4)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Color.clear.frame(height: 1).id("end")
                        }
                        .onChange(of: s.log.count) { proxy.scrollTo("end", anchor: .bottom) }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .padding(14)
                .frame(minWidth: 240, idealWidth: 520, maxWidth: .infinity, idealHeight: 620, maxHeight: .infinity)
                .glassEffect(in: .rect(cornerRadius: 22))
            }
        }
    }
}

func makeWindowGlass() {
    DispatchQueue.main.async {
        guard let w = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil }) else { return }
        guard let host = w.contentView else { return }
        guard !host.subviews.contains(where: { $0 is NSVisualEffectView }) else { return }  // already reparented
        w.isOpaque = false
        w.backgroundColor = .clear
        w.titleVisibility = .hidden
        w.titlebarAppearsTransparent = true
        let container = NSView(frame: host.bounds)
        container.autoresizingMask = [.width, .height]
        w.contentView = container
        let effect = NSVisualEffectView(frame: container.bounds)
        effect.autoresizingMask = [.width, .height]
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        container.addSubview(effect)
        host.autoresizingMask = [.width, .height]
        container.addSubview(host)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    static let frameKey = "NoitaForgeSetupFrame"
    func applicationDidFinishLaunching(_ note: Notification) {
        DispatchQueue.main.async {
            guard let w = NSApp.windows.first(where: { $0.title == "Noita Setup" }) else { return }
            if let s = UserDefaults.standard.string(forKey: AppDelegate.frameKey) {
                let r = NSRectFromString(s)
                let vis = NSScreen.main?.visibleFrame ?? w.screen?.visibleFrame ?? w.frame
                let rr = r.intersection(vis)  // a saved frame from a different screen still lands on-screen
                if r.width > 100, r.height > 100, rr.width > 100, rr.height > 100 {
                    w.setFrame(r == rr ? r : rr, display: true)
                }
            }
            for name in [NSWindow.didMoveNotification, NSWindow.didEndLiveResizeNotification, NSWindow.willCloseNotification] {
                NotificationCenter.default.addObserver(forName: name, object: w, queue: .main) { _ in
                    UserDefaults.standard.set(NSStringFromRect(w.frame), forKey: AppDelegate.frameKey)
                }
            }
        }
    }
}

@main
struct SetupApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    var body: some Scene {
        WindowGroup("Noita Setup") {
            ContentView()
                .containerBackground(for: .window) { Color.clear }  // let the desktop blur through
        }
        .defaultSize(width: 500, height: 620)
    }
}