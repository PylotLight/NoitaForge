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
    Step(id: "steam", title: "Steam features — optional (dylib)"),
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
                let vf = NSScreen.main?.visibleFrame
                if let vf {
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
        let app = NSHomeDirectory() + "/Applications/Noita.app"
        guard FileManager.default.fileExists(atPath: app) else {
            event("Noita.app missing at \(app) — run setup once more")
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
        .tint(primary ? .accentColor : .clear)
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

    func refreshStatus() {
        do {
            if let entry = try keychainCopy() {
                hasSession = true
                if let mod = entry.modified {
                    statusText = "session stored (\(ageString(mod)))"
                } else {
                    statusText = "session stored"
                }
            } else {
                hasSession = false
                statusText = "no session stored"
            }
        } catch let e as RuntimeFault {
            hasSession = false
            statusText = "session unknown: \(e.message)"
        } catch {
            hasSession = false
            statusText = "session unknown: \(error)"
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
                try keychainSave(cookie)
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
            let r = try saveValidate(saveRoot: saveRootDir(), slot: nil)
            return r.valid
                ? "VALID (\(r.warningCount) warning(s))"
                : "INVALID: \(r.errorCount) error(s), \(r.warningCount) warning(s); the CLI's validate lists the findings"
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

final class CollapseState: ObservableObject {
    @Published var expanded = false
}

struct CollapsibleCard<Content: View>: View {
    let title: String
    let summary: String
    let active: Bool
    @StateObject private var state = CollapseState()
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) { state.expanded.toggle() }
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
                    Image(systemName: state.expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if state.expanded {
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
            makeWindowGlass()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { makeWindowGlass() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { makeWindowGlass() }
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
                Text("NoitaForge setup").font(.system(size: 17, weight: .semibold))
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
                GlassButton(title: "Log in to Steam", system: "person.crop.circle.badge.key",
                            action: { scm.showLogin = true })
                Text("Stores only your Steam session cookie in the macOS Keychain for cloudfetch.")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 4)
            .sheet(isPresented: $scm.showLogin) {
                SteamLoginSheet(scm: scm)
            }
            CollapsibleCard(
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
                Text("Restore automatically snapshots your current save first.")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 4)
            CollapsibleCard(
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
                            GlassButton(title: "Steam dylib…", system: "gamecontroller", action: { s.pickFiles(["dylib"]) { s.run(["--steam-dylib", $0]) } })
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
            guard let w = NSApp.windows.first(where: { $0.title == "Noita setup" }) else { return }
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
        WindowGroup("Noita setup") {
            ContentView()
                .containerBackground(for: .window) { Color.clear }  // let the desktop blur through
        }
        .defaultSize(width: 500, height: 620)
    }
}