// The glass setup app: the face of tools/first_run.sh, not a replacement for it.
// Every button shells out to the wizard with its documented flags; progress is read back from
// build/wizard_progress.tsv (the machine-readable twin the wizard writes), so a human watching
// here sees exactly what the script reports. Kept deliberately small: if the GUI dies, the CLI
// path still does everything.
import SwiftUI
import Darwin
import AppKit
import UniformTypeIdentifiers

struct Step: Identifiable { let id, title: String }

// A question the wizard asked over its stdin/stdout line protocol ("@@choice ...", "@@confirm ...",
// ...). The window answers it natively -- buttons inside this window, or a native open panel --
// instead of the wizard popping a separate osascript dialog over the glass.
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

// An optional extra the user has to download themselves (FMOD, the Steamworks dylib): the card
// explains what the file is and why it is not bundled, links the download page, and defers the
// picker until the user is ready -- a bare open panel with no story leaves the user guessing.
struct Explain: Identifiable {
    let id = UUID()
    let title, body, url, ext: String
    let skip: Bool  // false for required extras: no Skip button, the card waits
}

// The wizard's real execution order, so the checklist lights up in the sequence the user lives it:
// get the game, build the runtime, then the optional extras.
let kSteps: [Step] = [
    Step(id: "game", title: "Get your game files"),
    Step(id: "sound", title: "Sound (FMOD)"),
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
    // The raw wizard output is a debug view, not the face of the app: hidden unless asked for,
    // and shown automatically when the wizard exits non-zero (that is when it is wanted).
    // The window follows: snug around the card when hidden, wide when the log is beside it.
    @Published var showLog = false { didSet { fitWindow() } }
    // The Steam download step, owned by this window: the command to paste, a live status line,
    // and a Continue button -- set by the wizard's @@steam / @@steamstat / @@steamclosed lines.
    @Published var steamCmd: String? = nil { didSet { fitWindow() } }
    @Published var steamStat = ""
    // Live build progress from the engine's @@build lines: 0..1 plus the stage detail.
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

    // A card on screen means the wizard waits on the user, not on the build: the "working" row
    // and the progress bar would be lies, and the card needs the window's full height.
    var cardPending: Bool { question != nil || explainQ != nil || steamCmd != nil }

    // The scrolling flow's natural height, measured as it lays out: the ScrollView's ideal size
    // feeds the window's (.contentSize), and a bare maxHeight cap would instead make the cap the
    // ideal -- a giant empty window with the content stranded at the top of it.
    @Published var flowH: CGFloat = 0 { didSet { fitWindow() } }
    @Published var pinnedH: CGFloat = 0 { didSet { fitWindow() } }
    // The card's own laid-out height and the scroll region's current height: their difference IS
    // the chrome (padding, title, pinned actions) for the content on screen right now. A guessed
    // constant got it wrong by enough to scroll the step list inside a window that had room.
    @Published var cardH: CGFloat = 0 { didSet { fitWindow() } }
    @Published var regionH: CGFloat = 0 { didSet { fitWindow() } }
    var flowCap: CGFloat { (NSScreen.main?.visibleFrame.height ?? 900) - 160 }
    private var fitWork: DispatchWorkItem?

    // The window is exactly the content: the two measured regions (the scrolling flow, the pinned
    // actions) plus the card's own chrome. Anything guessed by eye became dead air at some point.
    private func fitWindow() {
        // Coalesce the burst of measurements one layout change produces.
        fitWork?.cancel()
        let work = DispatchWorkItem {
            let fixed = self.cardH - self.regionH  // chrome + pinned actions, as laid out now
            guard fixed > 0 else { return }
            let tall = (NSScreen.main?.visibleFrame.height ?? 1080) - 40
            let desired = min(self.flowH, max(120, tall - fixed))
            // +48: the container's 16pt top and bottom padding plus a matching margin under the
            // glass card -- the measured sum kept leaking the bottom margin, so the card's edge
            // touched the window's edge. The margin is what the user sees; make it explicit.
            let targetH = min(fixed + desired + 60, tall)
            let targetW: CGFloat = self.showLog ? 1000 : 380
            for w in NSApp.windows where w.isVisible {
                var f = w.frame
                guard abs(f.size.width - targetW) > 4 || abs(f.size.height - targetH) > 4 else { continue }
                f.size.width = targetW
                f.size.height = targetH
                // A window growing past the screen edge keeps its origin otherwise: pull it back
                // inside whenever the resize would push it off.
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
        // The pipeline is wherever this binary lives: Setup sits at <Contents>/MacOS/Setup and
        // the pipeline at <Contents>/Resources/pipeline. The launcher sets the env var too, but
        // a direct launch must work on any machine, not just the one that packaged it.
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

    // Logs live in the user folder like any Mac app: everything the wizard prints, plus app
    // events, is appended to ~/Library/Logs/noitaforge/setup.log so failures stay traceable
    // after the window is gone.
    static let logURL: URL = {
        let dir = (NSHomeDirectory() as NSString).appendingPathComponent("Library/Logs/noitaforge")
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return URL(fileURLWithPath: dir + "/setup.log")
    }()

    // Branding in the window: the same mark as the Dock icon. The bundle resource when packaged;
    // the repo's generated source when the binary runs straight from a build tree.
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

    // Logs you can scan: failure lines in warm colour, everything else verbatim.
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
        // natively, everything else is log text (the protocol lines themselves are not logged)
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
        // The bar shows the moment the build step starts, not when the engine's first line lands:
        // a bare "working…" with no bar for ten seconds reads as stalled.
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

    // Everything the wizard can promise is done: game files, runtime and the installed game app.
    var setupComplete: Bool {
        statuses["game"] == "done" && statuses["build"] == "done" && statuses["install"] == "done"
    }

    // The end-of-setup button: hand the game to LaunchServices. The bundle lives in
    // ~/Applications so Launchpad/Spotlight/Dock list it; if it is missing (setup died after
    // the build), say so instead of opening nothing.
    func launchGame() {
        let app = NSHomeDirectory() + "/Applications/Noita.app"
        guard FileManager.default.fileExists(atPath: app) else {
            event("Noita.app missing at \(app) — run setup once more")
            return
        }
        open("file://" + app)
        // The Forge's job ends where the game's begins: once Play hands over, close it.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { NSApplication.shared.terminate(nil) }
    }

    // emptyOnCancel: the wizard blocks on our reply, so a cancelled panel must answer with an
    // empty line (the wizard reads that as "skip") instead of hanging forever. Menu pickers
    // that merely start a run stay silent on cancel.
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

// The free-text question variant: a field the wizard reads back as one line on stdin.
// (@StateObject, not @State: this toolchain's CLT swiftc has no SwiftUI macro plugin.)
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

struct ContentView: View {
    @StateObject var s = Setup()
    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            card
            logPane
        }
        .padding(16)
        // No manual sizing: windowResizability(.contentSize) makes the window exactly the
        // content's own size, so every state (card, Advanced, log pane) fits without dead space.
        .onAppear {
            // A raw binary launched from a shell is not a registered foreground app; claim it so the
            // window is actually visible and activatable (bundled launches get this from Info.plist).
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
            makeWindowGlass()
            // the window may not exist yet at onAppear; the guard makes repeats safe
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { makeWindowGlass() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { makeWindowGlass() }
        }
    }

    // The setup card: the flow scrolls inside it (tall states never clip the window) and the
    // action buttons stay pinned at the bottom. Advanced expands into a taller window.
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
                    // Questions and the Steam card sit with the flow they answer; the action
                    // buttons below are pinned. The wizard's osascript dialogs only exist for
                    // terminal and headless runs.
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
            // The scroll region is exactly as tall as its content, so nothing inside it ever
            // clips; the cap engages only when the content exceeds the screen, and then the
            // region scrolls by design. fitWindow sums this with the measured chrome.
            .frame(height: min(s.flowH, s.flowCap))
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { s.regionH = $0 }
            // The progress lives in a reserved slot outside the scrolling flow: it never scrolls
            // away mid-build, and the window's height never jumps when a build starts or ends.
            VStack(alignment: .leading, spacing: 4) {
                if s.running && !s.cardPending {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("working…").font(.system(size: 11))
                        Spacer()
                        Text(s.elapsedString()).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                    }
                }
                if let bp = s.buildProg, s.running, s.statuses["build"] == "running", !s.cardPending {
                    ProgressView(value: bp)
                    Text(s.buildStage)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(minHeight: s.cardPending ? 0 : 46, alignment: .top)
            if !s.running {
                VStack(spacing: 6) {
                    // Once the runtime exists AND the game app is installed there is nothing to
                    // set up: the play button + banner below replace the setup button. One
                    // if/else on a model property so the two branches can never disagree.
                    // (build_setup_gui.sh compiles this file unoptimized: an -O build once
                    // dropped button literals from the binary entirely.)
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
                    // A real Button, not a DisclosureGroup: SwiftUI's disclosure label never
                    // appeared in the accessibility tree (unreachable by VoiceOver and by the
                    // synthetic-input test harness alike), and this way it is an AXButton like
                    // every other control in the window.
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
                            GlassButton(title: "FMOD dmg…", system: "speaker.wave.2", action: { s.pickFiles(["dmg"]) { s.run(["--fmod", $0]) } })
                            GlassButton(title: "Steam dylib…", system: "gamecontroller", action: { s.pickFiles(["dylib"]) { s.run(["--steam-dylib", $0]) } })
                            GlassButton(title: "Open Steam console", system: "terminal", action: { s.open("steam://open/console") })
                        }
                        .padding(.top, 4)
                    }
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { s.pinnedH = $0 }
            }
            HStack {
                // A small version tag, so a bug report can say which build it came from.
                if let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String, !v.isEmpty {
                    Text("v\(v)").font(.system(size: 10, design: .monospaced)).foregroundStyle(.tertiary)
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
        .frame(width: 340)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { s.cardH = $0 }
        .glassEffect(in: .rect(cornerRadius: 22))
    }

    // The debug log: big enough to read, scrolls, and follows the newest line.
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
                // A ScrollView's ideal width is its content's ideal width -- an unbounded
                // monospace log line would let the pane demand the window's width and center
                // the overflow, clipping the setup card off the left edge. An ideal width
                // bounds the HStack's ideal so the window never overflows.
                .frame(minWidth: 240, idealWidth: 520, maxWidth: .infinity, idealHeight: 620, maxHeight: .infinity)
                .glassEffect(in: .rect(cornerRadius: 22))
            }
        }
    }
}

// Real desktop glass: the window's content view becomes a plain container holding a behind-window
// vibrancy view, with the SwiftUI hosting view re-parented on top of it. Adding the effect view
// inside the hosting view instead would paint the material over the content (observed: grey box).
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

// Closing the setup window quits the app: it is a utility window, not a document. Without this the
// process lingers window-less after the last window closes (observed: a zombie the user had to
// leave running), and a relaunch feels broken.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    // The window remembers where the user put it: the frame is stored on move/resize/close and
    // restored on the next launch, clamped back into the visible frame (screens change).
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
        .defaultSize(width: 380, height: 480)
    }
}