import SwiftUI
import AppKit
import Combine

// wak_preview.swift — standalone sprite previewer window (phase C scaffold;
// folds into the setup app later, queue item 4). Sheets are decoded from
// in-memory PNG data (no temp files); .plz/.psd/.bmp sheets and fake PNGs
// show their kind reason instead (magic-before-decode, tools/wakmodel.swift).
// Archive: --wak <file>, else $NOITAFORGE_WAK, else <game dir>/data/data.wak.
// Build: xcrun swiftc -parse-as-library tools/wakmodel.swift tools/wak_preview.swift
//        -o build/native/noitaforge-wak-preview   (also wired in build_setup_gui.sh)

@MainActor
final class PreviewVM: ObservableObject {
    @Published var defs: [SpriteDef] = []
    @Published var loadError: String? = nil
    @Published var gapAnomalies: [String] = []
    @Published var archivePath: String = ""
    // All view state lives here (not @State): this toolchain's multi-file
    // swiftc cannot load the SwiftUIMacros plugin, and @State is a macro.
    @Published var selectedDefName: String? = nil
    @Published var filter: String = ""
    @Published var selectedAnimName: String? = nil
    @Published var currentFrame: Int = 0
    @Published var elapsed: Double = 0
    @Published var playing: Bool = false
    @Published var zoom: Double = 4

    private(set) var index: WakIndex? = nil
    @Published var sheetImage: NSImage? = nil
    @Published var sheetKindText: String = ""
    @Published var sheetEntryName: String? = nil
    @Published var sheetDims: (Int, Int)? = nil

    func load() {
        let path = Self.resolveWakPath()
        archivePath = path
        do {
            let idx = try WakIndex.parse(path: path)
            index = idx
            gapAnomalies = idx.gapAnomalies
            for g in idx.gapAnomalies {
                FileHandle.standardError.write(Data("wak-preview: \(path): warning: \(g)\n".utf8))
            }
            defs = idx.allSpriteDefs()
        } catch {
            loadError = "\(error)"
        }
    }

    static func resolveWakPath() -> String {
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--wak"), i + 1 < args.count { return args[i + 1] }
        if let w = ProcessInfo.processInfo.environment["NOITAFORGE_WAK"], !w.isEmpty { return w }
        if let g = ProcessInfo.processInfo.environment["NOITAFORGE_GAME_DIR"], !g.isEmpty {
            return g + "/data/data.wak"
        }
        let home = ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()
        return home + "/Library/Application Support/noitaforge/game/data/data.wak"
    }

    var def: SpriteDef? { defs.first { $0.entryName == selectedDefName } }

    var anim: RectAnimation? {
        guard let def = def else { return nil }
        if let name = selectedAnimName, let a = def.animation(named: name) { return a }
        return def.effectiveDefaultAnimation
    }

    func onDefSelected() {
        guard let d = def else { return }
        selectSheet(for: d)
        selectedAnimName = d.effectiveDefaultAnimation?.name
        currentFrame = 0
        elapsed = 0
        playing = false
    }

    func pickAnim(_ name: String) {
        selectedAnimName = name
        currentFrame = 0
        elapsed = 0
        playing = false
    }

    func tick() {
        guard playing, let a = anim, a.secondsPerFrame > 0, a.frameCount > 0 else { return }
        elapsed += 0.05
        currentFrame = a.frameIndex(atTime: elapsed)
    }

    func step(by delta: Int) {
        guard let a = anim, a.frameCount > 0 else { return }
        let n = currentFrame + delta
        currentFrame = a.loop
            ? ((n % a.frameCount) + a.frameCount) % a.frameCount
            : min(max(n, 0), a.frameCount - 1)
        elapsed = Double(currentFrame) * a.secondsPerFrame
        playing = false
    }

    func selectSheet(for def: SpriteDef) {
        sheetImage = nil
        sheetDims = nil
        sheetEntryName = nil
        guard let idx = index else { sheetKindText = "no archive loaded"; return }
        guard let entry = idx.sheetEntry(for: def) else {
            sheetKindText = "sheet reference not found in archive: \(def.filename) (missing ref)"
            return
        }
        sheetEntryName = entry.name
        switch idx.imageKind(of: entry) {
        case .png(let w, let h, let bitDepth, let colorType):
            sheetDims = (w, h)
            sheetKindText = "\(entry.name) — PNG \(w)x\(h), \(bitDepth)-bit colour type \(colorType), \(entry.size) bytes"
            sheetImage = NSImage(data: idx.data(of: entry))
            if sheetImage == nil { sheetKindText += " (NSImage refused the bytes)" }
        case .notAPNG(let reason):
            sheetKindText = "\(entry.name) — not decodable: \(reason) (\(entry.size) bytes)"
        case .unsupportedImage(let ext):
            sheetKindText = "\(entry.name) — .\(ext) sheet, unsupported encoding; skipped in image contexts (\(entry.size) bytes)"
        case .empty:
            sheetKindText = "\(entry.name) — empty entry (0 bytes)"
        case .other(let ext):
            sheetKindText = "\(entry.name) — .\(ext.isEmpty ? "(none)" : ext) data, not an image sheet (\(entry.size) bytes)"
        }
    }
}

struct ContentView: View {
    @StateObject private var vm = PreviewVM()
    private let ticker = Timer.publish(every: 0.05, on: .main, in: .common).autoconnect()

    private var filteredDefs: [SpriteDef] {
        guard !vm.filter.isEmpty else { return vm.defs }
        let f = vm.filter.lowercased()
        return vm.defs.filter { $0.entryName.lowercased().contains(f) || $0.filename.lowercased().contains(f) }
    }

    private var def: SpriteDef? { vm.def }
    private var anim: RectAnimation? { vm.anim }

    private var currentRect: FrameRect? {
        guard let anim = anim, let dims = vm.sheetDims else { return nil }
        return anim.frameRect(at: vm.currentFrame, sheetWidth: dims.0, sheetHeight: dims.1)
    }

    var body: some View {
        Group {
            if let err = vm.loadError {
                VStack(spacing: 8) {
                    Text("Cannot open archive").font(.headline)
                    Text(vm.archivePath).font(.system(.body, design: .monospaced))
                    Text(err).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HSplitView {
                    VStack(spacing: 0) {
                        TextField("Filter sprites…", text: $vm.filter)
                            .textFieldStyle(.roundedBorder)
                            .padding(8)
                        List(filteredDefs, id: \.entryName, selection: $vm.selectedDefName) { d in
                            VStack(alignment: .leading, spacing: 1) {
                                Text((d.entryName as NSString).lastPathComponent).lineLimit(1)
                                Text(d.filename).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        .onChange(of: vm.selectedDefName) { _, _ in vm.onDefSelected() }
                        if !vm.gapAnomalies.isEmpty {
                            Text("\(vm.gapAnomalies.count) gap anomaly warning(s) — see stderr")
                                .font(.caption).foregroundStyle(.orange).padding(6)
                        }
                    }
                    .frame(minWidth: 220, idealWidth: 300)
                    detailPane
                        .frame(minWidth: 480)
                }
            }
        }
        .onAppear { vm.load() }
        .onReceive(ticker) { _ in
            vm.tick()
        }
    }

    private var detailPane: some View {
        VStack(spacing: 0) {
            sheetPane
            Divider()
            controlsPane
            Divider()
            eventsPane
        }
    }

    @ViewBuilder
    private var sheetPane: some View {
        if let def = def, let image = vm.sheetImage, let dims = vm.sheetDims {
            ScrollView([.horizontal, .vertical]) {
                ZStack(alignment: .topLeading) {
                    checkerboard(width: dims.0, height: dims.1)
                    Image(nsImage: image)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: CGFloat(dims.0) * vm.zoom, height: CGFloat(dims.1) * vm.zoom)
                    if let r = currentRect, r.width > 0, r.height > 0 {
                        Rectangle()
                            .stroke(Color.red, lineWidth: max(1, vm.zoom / 4))
                            .frame(width: CGFloat(r.width) * vm.zoom, height: CGFloat(r.height) * vm.zoom)
                            .offset(x: CGFloat(r.x) * vm.zoom, y: CGFloat(r.y) * vm.zoom)
                    }
                    anchorMarker(def: def, dims: dims)
                }
                .frame(width: CGFloat(dims.0) * vm.zoom, height: CGFloat(dims.1) * vm.zoom)
            }
            Text(vm.sheetKindText).font(.caption).foregroundStyle(.secondary)
                .padding(.horizontal, 8).padding(.vertical, 4)
        } else {
            VStack(spacing: 6) {
                checkerboard(width: 320, height: 200)
                    .overlay {
                        Text(vm.sheetKindText.isEmpty ? "Select a sprite definition" : vm.sheetKindText)
                            .multilineTextAlignment(.center)
                            .padding(8)
                    }
                    .frame(width: 320, height: 200)
                    .clipped()
            }
            .padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private func checkerboard(width: Int, height: Int) -> some View {
        let tile: CGFloat = max(8, 8 * vm.zoom)
        Canvas { ctx, _ in
            let w = CGFloat(width) * vm.zoom, h = CGFloat(height) * vm.zoom
            var y: CGFloat = 0
            var row = 0
            while y < h {
                var x: CGFloat = (row % 2 == 0) ? 0 : tile
                while x < w {
                    ctx.fill(Path(CGRect(x: x, y: y, width: tile, height: tile)),
                             with: .color(Color.gray.opacity(0.35)))
                    x += tile * 2
                }
                y += tile
                row += 1
            }
        }
        .background(Color.white)
        .frame(width: CGFloat(width) * vm.zoom, height: CGFloat(height) * vm.zoom)
    }

    @ViewBuilder
    private func anchorMarker(def: SpriteDef, dims: (Int, Int)) -> some View {
        let ax = min(max(CGFloat(def.offsetX) * vm.zoom, 0), CGFloat(dims.0) * vm.zoom)
        let ay = min(max(CGFloat(def.offsetY) * vm.zoom, 0), CGFloat(dims.1) * vm.zoom)
        ZStack {
            Rectangle().fill(Color.yellow).frame(width: max(1, vm.zoom / 2), height: 9)
            Rectangle().fill(Color.yellow).frame(width: 9, height: max(1, vm.zoom / 2))
        }
        .offset(x: ax - 4.5, y: ay - 4.5)
        .help("Sprite offset_x/offset_y (\(def.offsetX), \(def.offsetY)) — anchor inference, verify visually")
    }

    private var controlsPane: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let def = def {
                HStack(spacing: 8) {
                    Text(def.entryName).font(.system(.body, design: .monospaced)).lineLimit(1)
                    Spacer()
                    Text("\(vm.defs.count) sprite defs").font(.caption).foregroundStyle(.secondary)
                }
                if !def.animations.isEmpty {
                    HStack(spacing: 8) {
                        Picker("Animation", selection: Binding(
                            get: { anim?.name ?? "" },
                            set: { vm.pickAnim($0) }
                        )) {
                            ForEach(def.animations, id: \.name) { a in
                                Text(a.name + (a.name == def.defaultAnimation ? " ★" : "")).tag(a.name)
                            }
                        }
                        .pickerStyle(.menu)
                        .frame(maxWidth: 260)
                        if let a = anim {
                            Text("frame \(a.frameCount == 0 ? 0 : vm.currentFrame + 1)/\(a.frameCount)")
                                .font(.caption).monospacedDigit()
                            Text("\(String(format: "%.2f", a.secondsPerFrame))s/frame\(a.loop ? " · loops" : " · once")")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    HStack(spacing: 10) {
                        Button("⏮") { vm.step(by: -1) }.help("Previous frame")
                        Button(vm.playing ? "⏸" : "▶") {
                            if let a = anim, a.secondsPerFrame > 0 {
                                if !vm.playing { vm.elapsed = Double(vm.currentFrame) * a.secondsPerFrame }
                                vm.playing.toggle()
                            }
                        }
                        .help("Play / pause at frame_wait")
                        Button("⏭") { vm.step(by: 1) }.help("Next frame")
                        Divider().frame(height: 16)
                        Text("Zoom ×\(Int(vm.zoom))").font(.caption)
                        Slider(value: $vm.zoom, in: 1...24, step: 1).frame(width: 140)
                        if let a = anim, let dims = vm.sheetDims {
                            Text("columns from sheet: \(a.derivedColumns(sheetWidth: dims.0)) (frames_per_row: \(a.framesPerRow))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if let r = currentRect {
                        Text("frame rect: x\(r.x) y\(r.y) \(r.width)x\(r.height)\(r.clamped ? " (clamped to sheet)" : "")")
                            .font(.caption).foregroundStyle(r.clamped ? .orange : .secondary)
                    }
                } else {
                    Text("No RectAnimation clips in this definition.").foregroundStyle(.secondary)
                }
            } else {
                Text("Select a sprite definition").foregroundStyle(.secondary)
            }
        }
        .padding(10)
    }

    private var eventsPane: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let a = anim, !a.events.isEmpty {
                Text("Events").font(.caption).bold()
                ForEach(Array(a.events.enumerated()), id: \.offset) { _, ev in
                    let here = ev.frame == vm.currentFrame
                    Text("frame \(ev.frame): \(ev.name)\(ev.probability.map { " (p=\($0))" } ?? "")\(ev.onFinished.map { " → \($0)" } ?? "")")
                        .font(.caption).monospaced()
                        .foregroundStyle(here ? .red : .secondary)
                        .bold(here)
                }
            } else if anim != nil {
                Text("No Event triggers in this clip.").font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
    }

}

@main
struct WakPreviewApp: App {
    var body: some Scene {
        WindowGroup("Wak Sprite Preview") {
            ContentView()
        }
        .windowResizability(.contentMinSize)
    }
}
