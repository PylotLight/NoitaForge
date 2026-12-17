// fidelity.swift — the FIDELITY measurement for the GPU compute sim
// (docs/EXECUTION-MODEL.md next step #3): how far does the GPU sim's liquid
// drift from the LIFTED sim's liquid on the same world, read in the
// seedprint gate's tolerated-column units?
//
// SCOPE ANSWER (historical synthetic baseline, investigated 2026-12-17):
//   --savegrid additionally accepts an independently decoded saved raster:
//   air=0, water=1, lava=1.5, all other cells fixed=3. It remains an offline
//   model comparison, not the live game or a comparison to lifted execution.
//   (a) Existing artifacts: NONE usable. No seedprint.txt exists anywhere
//       under $HOME or build/ (searched), so the gate's own NF-vs-Wine
//       f-line diff counts are not on disk to calibrate against. The only
//       world-ish artifact, save00/world/area_*.bin, is the game's binary
//       chunk format for a played save (format RE required; not the
//       seedprint world). build/gpu-sim/*.ppm are the GPU sim's own
//       synthetic scenes, not lifted-sim worlds.
//   (b) At the time, a quiet live launch was not attempted — the recorded
//       game dir (~/Library/Application Support/noitaforge/noita) points at
//       a deleted ephemeral temp (.../pass27/live/game) and no noita.exe
//       existed under the searched app-support paths (tools/fninfo.py
//       failed on that path). A Steam depot was subsequently identified.
//       Even with an install, seedprint's f1
//       snapshot could only feed the GPU sim coarsely: cell() categories
//       0/1/2/3 at stride 4 with no material identity (water and lava are
//       both "1", fire and air both "0", standable solids all "3"), so a
//       density grid rebuilt from f1 is a caricature, and the spawn area's
//       liquid motion over f1..f600 is unverified (probably minimal).
//   (c)+(d) CHOSEN — same synthetic worlds into both sims, rule-level:
//       The four gsim scenes (basin/rain/cascade/columns) are seeded into
//       (i) the GPU sim itself (gsim dump PPMs — the real engine, CPU==GPU
//       exactness asserted per dump line) and (ii) a Swift reference CA
//       implementing the LIFTED sim's documented rules (below), initialised
//       from the identical `gsim world` PPM. Both grids are then read
//       through seedprint's exact category mapping and determinism.swift's
//       diff metric (differing row-lines of the snapshot), at the gate's
//       frame checkpoints (f1/f60/f600 analogues). This needs no live
//       install, no GetCellPtr/Grid-object RE (the parked integration), and
//       no editing of gsim.m. It is a SUBSTITUTE for the definitive
//       real-world run, and says so: the reference is a model of the lifted
//       rules distilled from gsim.m's FIDELITY NOTES + docs/PROFILE.md, not
//       the lifted code itself. Assumptions are flagged inline and the one
//       genuinely contradictory documented fact (the %101 gate direction)
//       is run as a sensitivity variant instead of being guessed.
//
//   Calibration available offline: lifted-reference(seed A) vs
//   lifted-reference(seed B) — the pure RNG-realisation drift floor. If
//   GPU-vs-lifted drift is comparable to that floor, the divergence is
//   "different random realisation", which is what the tolerated column
//   already absorbs; if it dwarfs the floor, the RULES differ.
//
// THE LIFTED-RULE MODEL (reference CA; sources in brackets):
//   * Sequential in-place updates, 4 checkerboard parity subpasses per
//     frame, row-major inside a subpass [PROFILE.md: chunk update = 4
//     checkerboard passes/frame].
//   * Shared LCG: state = state*214013 + 2531011 (mod 2^32), roll =
//     (state>>16)&0x7fff — the Steam constants 0x343fd/0x269ec3 read off
//     F_0070b200 (review 2 §4.2; the old notes' 215069/2531299 were wrong).
//     One stream consumed in update order — the game's shared-LCG semantics.
//     The stream's consumers (traced, review 2 §4.2): the liquid eligibility
//     F_0070b200 (null/flag/class early-outs BEFORE the roll; then %101 < 75
//     rejects; then the flags/density test), the slot-21 grid paths —
//     F_0070f9e0, shared by CFireCell@grid[21] (00709fc0), CGasCell@grid[21]
//     (0070a670) and CLiquidCell@grid[21] (via 0070fb10), consumes world+4
//     with the same constants but a PER-CELL threshold byte (cell+0x11,
//     0070fa0b-0070fa11) — and the fire body's own world+4 consumption
//     (00709fe8-fc, %101 vs 35). The receiver-pool re-init (00729eb0)
//     consumes a DIFFERENT global (0x120741c, %11), not world+4.
//   * Can-move test (F_0070b200, disassembly 0070b200-0070b2c2): a NULL
//     target is accepted WITHOUT consuming a roll; two vtable early-outs
//     (the dst flag at vt+0x60, the class at vt+4 == 4) accept before the
//     roll — the RefCA carries no flag/class members, so neither fires here
//     (flagged: a member carrying either would diverge). Otherwise the roll
//     comes FIRST and %101 < 75 REJECTS (the disassembly settles the
//     direction the old notes disagreed on; gate-lt75 remains only as the
//     sensitivity variant), and only THEN the flags/density test: the mover
//     must be strictly denser (material+0x15c), with a both-bytes-set veto
//     (0070b262-0070b28f) ahead of it. The omissions (both early-outs, the
//     +58 requirement, the both-+160 veto) are EXECUTED by runCanMoveTests
//     on a full Steam-gate model — review 3 §4 — not merely documented.
//   * Flow (F_0070a520 body): try DOWN into a lighter cell; else sideways
//     drift (F_0070b5a0): 1-in-3 roll, persistent per-cell direction
//     (cell+0x18) that flips on every successful move of that cell
//     [gsim.m:63-65]. No viscosity special-cases: the same %101 gate for
//     every liquid (gsim's lava 3-in-4 fall / 1-in-5 drift is its own
//     reading of per-material threshold bytes whose values are not
//     documented; flagged).
//   * Swap (F_0070b360) moves the cell OBJECTS: density, drift direction
//     and stuck counter travel with the swapped cells; the swap wakes
//     neighbours [PROFILE.md:69; gsim.m:50-52,66-68]. Modelled as swapping
//     the per-cell arrays and zeroing neighbours' stuck counters.
//   * Settle: stuck counter (cell+0x28, cap 100) increments on a no-move
//     update; at cap the cell sleeps until woken [gsim.m:66-68].
//   * Fire (0.25) takes the liquid rules here exactly as in gsim's
//     move_of (it is inside (AIR,STONE)). In the REAL game fire is a gas
//     cell (CGasCell::Update) — so fire's arrangement here compares
//     gsim-vs-model, NOT either-vs-game. Flagged wherever it matters.
//   * No diagonal (below-left/below-right) fall attempts in EITHER model —
//     gsim doesn't do them and the documented F_0070a520 summaries don't
//     mention them. If the real flow body tries diagonals, both models miss
//     it equally and this measurement understates spread-speed drift.
//     (Check against disassembly when a game install is available again.)
//   * Out-of-bounds reads as stone (closed box — same as gsim).
//   * Materials are gsim's five densities (air/fire/water/lava/stone);
//     the real game has many more, with per-material thresholds — the
//     synthetic-world comparison is necessarily over this subset.
//
// GATE METRICS (the tolerated column, exactly as determinism.swift:220-228
// computes it): snapshot = category grid sampled stride 4 over the world
// (128x128 at 512^2 — seedprint's 128x128/4px window, here centred on the
// whole synthetic world), one line per sampled row; the metric is the
// count of differing LINES. determinism.swift prints that count and never
// fails on it, so this tool reports drift on that scale and exits 0 when
// the measurement completes (1 = infrastructure failure, 2 = bad usage).
// Per-cell differing % (window + full grid) and exact-density differing %
// are reported alongside because the line count alone saturates.
//
// TIMING DISCIPLINE (same as harness.swift): gsim cpu/gpu times are
// medians over --reps invocations with min-max; drift quantities are
// medians over --seeds LCG seeds with min-max (a single seed is one random
// realisation). Grids must be byte-identical across reps (asserted).
//
// RUN (from repo root):
//   swift poc/gpu-sim/fidelity.swift             full measurement (-O self-build in build/native/gsim-fidelity)
//   swift poc/gpu-sim/fidelity.swift --quick     256^2 basin smoke
//   swift poc/gpu-sim/fidelity.swift --savegrid build/gpu-sim/save-in.f32 --no-equilibrium
//   swift tools/noitaforge.swift gsimfid         same, via dispatcher
//   swift tools/build.swift gsimfidelity         build the -O binary only
// Artifacts: build/gpu-sim-fidelity/{results.txt, diff-*.ppm/png}
import Foundation
import AppKit

let fm = FileManager.default
let baseEnv = ProcessInfo.processInfo.environment

func findRoot() -> String {
    var candidates: [String] = []
    let src = #filePath
    let pocDir = (src as NSString).deletingLastPathComponent
    let pocParent = (pocDir as NSString).deletingLastPathComponent
    candidates.append((pocParent as NSString).deletingLastPathComponent)
    if let r = baseEnv["GSIM_ROOT"], !r.isEmpty { candidates.insert(r, at: 0) }
    if let r = baseEnv["NOITAFORGE_ROOT"], !r.isEmpty { candidates.append(r) }
    candidates.append(fm.currentDirectoryPath)
    for c in candidates {
        var root = c.hasPrefix("/") ? c : fm.currentDirectoryPath + "/" + c
        while root.hasSuffix("/") && root.count > 1 { root.removeLast() }
        if fm.fileExists(atPath: root + "/poc/gpu-sim/gsim.m") { return root }
    }
    return fm.currentDirectoryPath
}

let ROOT = findRoot()
let ENGINE_SRC = ROOT + "/poc/gpu-sim/gsim.m"
let ENGINE_BIN = ROOT + "/build/native/gsim"
let SELF_SRC = ROOT + "/poc/gpu-sim/fidelity.swift"
let SELF_BIN = ROOT + "/build/native/gsim-fidelity"

// MARK: - self-build (-O) so the reference CA runs at native speed
// (house pattern: build.swift's buildIfChanged compiles tools/*.swift -O;
// here the script compiles itself once, then re-execs — same trick as
// harness.swift ensuring the gsim engine binary).

func selfBuildWanted(_ args: [String]) -> (compile: Bool, noBuild: Bool) {
    var compile = false, noBuild = false
    for a in args {
        if a == "--build" { compile = true }
        if a == "--no-build" { noBuild = true }
    }
    return (compile, noBuild)
}

func maybeSelfBuild(_ args: [String]) {
    if baseEnv["GSIMFID_COMPILED"] == "1" { return }
    let (force, noBuild) = selfBuildWanted(args)
    if noBuild { return }
    let srcDate = (try? fm.attributesOfItem(atPath: SELF_SRC)[.modificationDate]) as? Date
    let binDate = (try? fm.attributesOfItem(atPath: SELF_BIN)[.modificationDate]) as? Date
    let stale = binDate == nil || (srcDate != nil && binDate != nil && srcDate! > binDate!)
    if stale || force {
        try? fm.createDirectory(atPath: (SELF_BIN as NSString).deletingLastPathComponent,
                                withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["xcrun", "swiftc", "-O", "-o", SELF_BIN, SELF_SRC]
        p.currentDirectoryURL = URL(fileURLWithPath: ROOT)
        p.environment = baseEnv
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do {
            try p.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            if p.terminationStatus != 0 {
                print("fidelity: self-build FAILED (exit \(p.terminationStatus)); continuing interpreted (slow)")
                let txt = String(data: data, encoding: .utf8) ?? ""
                if !txt.isEmpty { print(txt) }
                return
            }
            print("fidelity: built \(SELF_BIN) (-O)")
        } catch {
            print("fidelity: cannot run swiftc (\(error)); continuing interpreted (slow)")
            return
        }
    }
    guard fm.isExecutableFile(atPath: SELF_BIN) else { return }
    var env = baseEnv
    env["GSIMFID_COMPILED"] = "1"
    let p = Process()
    p.executableURL = URL(fileURLWithPath: SELF_BIN)
    p.arguments = args
    p.environment = env
    p.currentDirectoryURL = URL(fileURLWithPath: ROOT)
    do { try p.run() } catch {
        print("fidelity: cannot exec compiled self (\(error)); continuing in-script")
        return
    }
    p.waitUntilExit()
    exit(p.terminationStatus == 0 ? 0 : (p.terminationStatus > 0 ? p.terminationStatus : 1))
}

// MARK: - helpers (harness.swift patterns)

func padR(_ s: String, _ w: Int) -> String { s.count >= w ? s : s + String(repeating: " ", count: w - s.count) }
func fmt2(_ v: Double) -> String { String(format: "%.2f", v) }
func fmtPct(_ v: Double) -> String { String(format: "%.2f%%", v) }

struct Timing { var med: Double; var lo: Double; var hi: Double }
func timingOf(_ vals: [Double]) -> Timing? {
    guard !vals.isEmpty else { return nil }
    let s = vals.sorted(); let n = s.count
    let med = n % 2 == 1 ? s[(n - 1) / 2] : (s[n / 2 - 1] + s[n / 2]) / 2
    return Timing(med: med, lo: s.first!, hi: s.last!)
}
func fmtTiming(_ t: Timing?) -> String {
    guard let t else { return "-" }
    if t.lo == t.hi { return fmt2(t.med) }
    return "\(fmt2(t.med)) (\(fmt2(t.lo))-\(fmt2(t.hi)))"
}
func fmtMedMinMax(_ vals: [Double]) -> String {
    guard let t = timingOf(vals) else { return "-" }
    if t.lo == t.hi { return fmt2(t.med) }
    return "\(fmt2(t.med)) (\(fmt2(t.lo))-\(fmt2(t.hi)))"
}

func rx(_ pattern: String, _ s: String) -> [String]? {
    guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
    guard let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) else { return nil }
    var out: [String] = []
    for i in 0..<m.numberOfRanges {
        guard let r = Range(m.range(at: i), in: s) else { out.append(""); continue }
        out.append(String(s[r]))
    }
    return out
}

struct ProcResult { var status: Int32; var out: String; var err: String }
func runEngine(_ args: [String]) -> ProcResult {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: ENGINE_BIN)
    p.arguments = args
    var env = baseEnv
    env.removeValue(forKey: "GSIM_BL")
    env.removeValue(forKey: "GSIMFID_COMPILED")
    p.environment = env
    p.currentDirectoryURL = URL(fileURLWithPath: ROOT)
    let outPipe = Pipe(), errPipe = Pipe()
    p.standardOutput = outPipe; p.standardError = errPipe
    do { try p.run() } catch {
        return ProcResult(status: -1, out: "", err: "fidelity: cannot launch \(ENGINE_BIN): \(error)")
    }
    let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return ProcResult(status: p.terminationStatus,
                      out: String(data: outData, encoding: .utf8) ?? "",
                      err: String(data: errData, encoding: .utf8) ?? "")
}

func ensureEngine(force: Bool, noBuild: Bool) -> Bool {
    let srcDate = (try? fm.attributesOfItem(atPath: ENGINE_SRC)[.modificationDate]) as? Date
    let binDate = (try? fm.attributesOfItem(atPath: ENGINE_BIN)[.modificationDate]) as? Date
    let stale = binDate == nil || (srcDate != nil && binDate != nil && srcDate! > binDate!)
    if !stale && !force { return true }
    if noBuild {
        print("fidelity: \(ENGINE_BIN) is \(binDate == nil ? "missing" : "stale") and --no-build was given")
        print("fidelity: swift tools/build.swift gsim")
        return false
    }
    try? fm.createDirectory(atPath: (ENGINE_BIN as NSString).deletingLastPathComponent,
                            withIntermediateDirectories: true)
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    p.arguments = ["clang", "-O2", "-fobjc-arc", "-framework", "Metal", "-framework", "Foundation",
                   "-o", ENGINE_BIN, ENGINE_SRC]
    p.currentDirectoryURL = URL(fileURLWithPath: ROOT)
    p.environment = baseEnv
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    do { try p.run() } catch { print("fidelity: cannot run clang: \(error)"); return false }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    if p.terminationStatus != 0 {
        print("fidelity: engine build FAILED (exit \(p.terminationStatus))")
        let txt = String(data: data, encoding: .utf8) ?? ""
        if !txt.isEmpty { print(txt) }
        return false
    }
    return true
}

// MARK: - PPM + densities + seedprint categories

struct PPM { var w: Int; var h: Int; var raster: [UInt8] }

func loadPPM(_ path: String) -> PPM? {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
    let bytes = [UInt8](data)
    var idx = 0
    func token() -> String? {
        while idx < bytes.count {
            let b = bytes[idx]
            if b == 35 {
                while idx < bytes.count && bytes[idx] != 10 { idx += 1 }
            } else if b == 32 || b == 9 || b == 10 || b == 13 { idx += 1 } else { break }
        }
        var s: [UInt8] = []
        while idx < bytes.count {
            let b = bytes[idx]
            if b == 32 || b == 9 || b == 10 || b == 13 || b == 35 { break }
            s.append(b); idx += 1
        }
        return s.isEmpty ? nil : String(bytes: s, encoding: .ascii)
    }
    guard token() == "P6", let ws = token(), let hs = token(), let ms = token(),
          let w = Int(ws), let h = Int(hs), ms == "255", w > 0, h > 0 else { return nil }
    if idx < bytes.count { idx += 1 }
    let need = w * h * 3
    guard bytes.count - idx >= need else { return nil }
    return PPM(w: w, h: h, raster: Array(bytes[idx..<(idx + need)]))
}

func writePPM(_ path: String, _ img: PPM) -> Bool {
    var out = Data("P6\n\(img.w) \(img.h)\n255\n".utf8)
    out.append(contentsOf: img.raster)
    return (try? out.write(to: URL(fileURLWithPath: path))) != nil
}

func writePNG(ppmPath: String, pngPath: String) -> Bool {
    guard let img = loadPPM(ppmPath) else { return false }
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: img.w, pixelsHigh: img.h,
                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                     colorSpaceName: .deviceRGB, bytesPerRow: img.w * 4, bitsPerPixel: 32),
          let bmp = rep.bitmapData else { return false }
    var s = 0, d = 0
    while s + 2 < img.raster.count {
        bmp[d] = img.raster[s]; bmp[d + 1] = img.raster[s + 1]; bmp[d + 2] = img.raster[s + 2]; bmp[d + 3] = 255
        s += 3; d += 4
    }
    guard let png = rep.representation(using: .png, properties: [:]) else { return false }
    return (try? png.write(to: URL(fileURLWithPath: pngPath))) != nil
}

// gsim palette (gsim.m cell_rgb) -> density. Off-spec magenta = engine bug.
func densityOfPPM(_ img: PPM) -> [Float]? {
    var out = [Float](repeating: -1, count: img.w * img.h)
    var i = 0
    let table: [UInt32: Float] = [
        (14 << 16) | (14 << 8) | 22: 0.0,
        (252 << 16) | (196 << 8) | 64: 0.25,
        (44 << 16) | (110 << 8) | 224: 1.0,
        (236 << 16) | (96 << 8) | 24: 1.5,
        (126 << 16) | (126 << 8) | 134: 3.0,
    ]
    var p = 0
    while p + 2 < img.raster.count {
        let key = (UInt32(img.raster[p]) << 16) | (UInt32(img.raster[p + 1]) << 8) | UInt32(img.raster[p + 2])
        guard let d = table[key] else { return nil }
        out[i] = d; i += 1; p += 3
    }
    return out
}

// seedprint cell() categories for the synthetic material set:
// air/fire -> 0, water/lava -> 1 (liquid-ish), stone -> 3 (standable).
// Category 2 (other non-standable) has no member in this set.
func category(_ d: Float) -> UInt8 {
    if d <= 0.25 { return 0 }
    if d < 3.0 { return 1 }
    return 3
}
func categories(_ g: [Float]) -> [UInt8] { g.map(category) }

// MARK: - the lifted-rule reference CA (see header for sources/assumptions)

enum Gate { case lt75, ge75
    var label: String { self == .lt75 ? "lt75(74%)" : "ge75(26%)" }
}

struct RefCA {
    var W: Int, H: Int
    var grid: [Float]
    var dir: [Int8]        // persistent per-cell-object drift direction (+1/-1), travels on swap
    var stuck: [UInt16]    // per-cell-object stuck counter, cap 100, travels on swap
    var lcg: UInt32
    var gate: Gate
    var initialCounts: [Float: Int] = [:]

    init(grid: [Float], W: Int, H: Int, seed: UInt32, gate: Gate) {
        self.W = W; self.H = H; self.grid = grid; self.lcg = seed; self.gate = gate
        dir = [Int8](repeating: 1, count: W * H)
        stuck = [UInt16](repeating: 0, count: W * H)
        for y in 0..<H { for x in 0..<W { dir[y * W + x] = (x + y) % 2 == 0 ? 1 : -1 } }
        for d in grid { initialCounts[d, default: 0] += 1 }
    }

    mutating func roll() -> UInt32 {
        lcg = lcg &* 214013 &+ 2531011   // Steam F_0070b200: 0x343fd / 0x269ec3
        return (lcg >> 16) & 0x7fff
    }
    // F_0070b200 (review 2 §4.2; disassembly 0070b200-0070b2c2): a NULL
    // target is accepted WITHOUT consuming a roll; then the two vtable
    // early-outs (dst flag vt+0x60, class vt+4 == 4) would accept before the
    // roll — the RefCA carries no flag/class members, so neither fires here
    // (flagged in the header; runCanMoveTests EXECUTES both, plus the +58
    // requirement and the both-+160 veto, on the full Steam-gate model).
    // Otherwise: the roll FIRST, %101 < 75 REJECTS, and only then the
    // flags/density test (mover strictly denser).
    mutating func canMove(from: Int, toX: Int, toY: Int) -> Bool {
        guard toX >= 0, toX < W, toY >= 0, toY < H else { return false }
        let t = toY * W + toX
        if grid[t] == 0 { return true }   // null target: accepted, no roll
        let r = roll() % 101
        let pass: Bool
        switch gate {
        case .lt75: pass = r < 75     // sensitivity: the old PROFILE reading
        case .ge75: pass = r >= 75    // Steam: %101 < 75 rejects
        }
        if !pass { return false }
        return grid[t] < grid[from]
    }
    mutating func wake(_ x: Int, _ y: Int) {
        guard x >= 0, x < W, y >= 0, y < H else { return }
        stuck[y * W + x] = 0
    }
    mutating func wakeNeighbours(_ x: Int, _ y: Int) {
        wake(x - 1, y); wake(x + 1, y); wake(x, y - 1); wake(x, y + 1)
    }
    // F_0070b360: cell objects move — density, direction, stuck travel.
    mutating func swapCells(_ ax: Int, _ ay: Int, _ bx: Int, _ by: Int) {
        let a = ay * W + ax, b = by * W + bx
        grid.swapAt(a, b); dir.swapAt(a, b); stuck.swapAt(a, b)
        stuck[a] = 0; stuck[b] = 0
        wakeNeighbours(ax, ay); wakeNeighbours(bx, by)
    }
    mutating func updateCell(_ x: Int, _ y: Int) {
        let i = y * W + x
        let me = grid[i]
        guard me > 0, me < 3.0 else { return }          // air/stone: no liquid update
        if stuck[i] >= 100 { return }                    // asleep until woken
        var movedTo: (Int, Int)? = nil
        if canMove(from: i, toX: x, toY: y + 1) {
            swapCells(x, y, x, y + 1); movedTo = (x, y + 1)
        } else if roll() % 3 == 0 {                      // F_0070b5a0 1-in-3
            let d = Int(dir[i])
            let nx = x + d
            if canMove(from: i, toX: nx, toY: y) {
                swapCells(x, y, nx, y); movedTo = (nx, y)
            }
        }
        if let (tx, ty) = movedTo {
            // persistent direction flips on every successful move [gsim.m:63-65]
            dir[ty * W + tx] = -dir[ty * W + tx]
        } else {
            stuck[i] = min(100, stuck[i] + 1)
        }
    }
    mutating func frame() {
        let parities = [(0, 0), (1, 0), (0, 1), (1, 1)]
        for (px, py) in parities {
            var y = py
            while y < H {
                var x = px
                while x < W { updateCell(x, y); x += 2 }
                y += 2
            }
        }
    }
    func awakeCount() -> Int {
        var c = 0
        for i in 0..<(W * H) where grid[i] > 0 && grid[i] < 3.0 && stuck[i] < 100 { c += 1 }
        return c
    }
    func massOk() -> Bool {
        var counts: [Float: Int] = [:]
        for d in grid { counts[d, default: 0] += 1 }
        return counts == initialCounts
    }
}

// MARK: - the F_0070b200 gate, EXECUTED (review 3 §4, corrected review 4 §4)
//
// The scene-driven RefCA carries densities only: the two vtable early-outs
// (gas +60, fire class 4), the +58 requirement and the both-+160 veto are
// documented, not executed there. runCanMoveTests runs them — a small model
// of the full Steam gate (the 0070b200-b2c2 disassembly, re-read
// 2026-12-18) with per-cell members, asserting every branch. Review 4 §4:
// SteamGateModel is a SEPARATE model — not the RefCA scene, not a guest
// differential test; it executes the gate's branch structure, nothing else.
// Each case resets to a KNOWN PASSING roll (state 563814604 draws 84 next),
// flips ONE input at a time, includes the equality case and checks the EXACT
// next state — so deleting a check makes a test fail (the old suite's seed
// 123456789 drew 28/7: the +58 and veto cases never reached their branches).
//   0070b20a  null target        -> accepted, NO roll
//   0070b212  dst vt+0x60 true   -> accepted, NO roll   (gas)
//   0070b223  dst vt+4 == 4      -> accepted, NO roll   (fire)
//   0070b233  the roll FIRST; %101 < 75 REJECTS
//   0070b262  dst vt+0x58 false  -> rejected
//   0070b26f  mover +0x160 AND dst +0x160 -> vetoed
//   0070b29c  mover density > dst density -> accepted, else rejected
// The gate's .lt75 variant stays the sensitivity reading only.

struct SteamGateModel {
    var lcg: UInt32
    var isNull: [Bool]      // the target slot is null
    var flag60: [Bool]      // dst vt+0x60() — gas: true -> accept, no roll
    var classId: [Int]      // dst vt+4() — fire: == 4 -> accept, no roll
    var flag58: [Bool]      // dst vt+0x58() — required before veto/density
    var moverVeto: [UInt8]  // mover material +0x160
    var dstVeto: [UInt8]    // dst material +0x160
    var moverDens: [Float]  // mover material +0x15c
    var dstDens: [Float]    // dst material +0x15c

    mutating func roll() -> UInt32 {
        lcg = lcg &* 214013 &+ 2531011   // Steam F_0070b200 constants
        return (lcg >> 16) & 0x7fff
    }
    mutating func canMove(_ k: Int) -> Bool {
        if isNull[k] { return true }                          // 0070b20a
        if flag60[k] { return true }                          // 0070b212-21d
        if classId[k] == 4 { return true }                    // 0070b223-22d
        let r = roll() % 101                                  // 0070b233-253
        if r < 75 { return false }                            // 0070b255-25f
        if !flag58[k] { return false }                        // 0070b262-26d, 28f-29a
        if moverVeto[k] != 0 && dstVeto[k] != 0 { return false } // 0070b26f-28d
        return moverDens[k] > dstDens[k]                      // 0070b29c-2bb
    }
}

func runCanMoveTests() -> Int {
    var fails = 0
    func check(_ name: String, _ ok: Bool) {
        print("  canMove test: \(name)\(ok ? "" : "  FAIL")")
        if !ok { fails += 1 }
    }
    // Review 4 §4: the old suite ran at seed 123456789, whose first two
    // consumed rolls mod 101 are 28 and 7 — canMove(3) (+58) and canMove(4)
    // (both-+160) were rejected by the %101 < 75 gate BEFORE those branches,
    // and deleting BOTH flag checks still printed all eight labels with zero
    // failures (lines 585/587 of the old suite also asserted the same
    // gateOK twice). Every case now resets to a KNOWN PASSING roll — state
    // 563814604 draws 84 next (84 >= 75: the gate passes) — flips ONE input
    // at a time, includes the EQUALITY case, and checks the EXACT next
    // state: the roll is consumed exactly once on the gate path and never
    // on an early-out. PROOF the branches are reached: delete the +58 check
    // and test 4 fails; delete the both-veto check and test 5 fails; make
    // the density test >= and the equality test fails.
    let passState: UInt32 = 563814604
    let nextState = passState &* 214013 &+ 2531011
    let nextRoll = ((nextState >> 16) & 0x7fff) % 101
    check("the known-passing state draws \(nextRoll) (>= 75: the gate passes)",
          nextRoll >= 75)
    func model(_ isNull: Bool, _ flag60: Bool, _ classId: Int, _ flag58: Bool,
               _ mv: UInt8, _ dv: UInt8, _ md: Float, _ dd: Float) -> SteamGateModel {
        return SteamGateModel(lcg: passState, isNull: [isNull], flag60: [flag60],
                              classId: [classId], flag58: [flag58],
                              moverVeto: [mv], dstVeto: [dv],
                              moverDens: [md], dstDens: [dd])
    }
    var m = model(true, false, 0, true, 0, 0, 1.5, 1.0)
    check("null target accepted, NO roll consumed (0070b20a)",
          m.canMove(0) && m.lcg == passState)
    m = model(false, true, 0, true, 0, 0, 1.5, 1.0)
    check("gas (+60) accepted, NO roll consumed (0070b212)",
          m.canMove(0) && m.lcg == passState)
    m = model(false, false, 4, true, 0, 0, 1.5, 1.0)
    check("fire (class 4) accepted, NO roll consumed (0070b223)",
          m.canMove(0) && m.lcg == passState)
    m = model(false, false, 0, false, 0, 0, 1.5, 1.0)
    check("+58 false rejects ON A PASSING ROLL (0070b262) — the old roll 28 "
          + "rejected before this branch",
          !m.canMove(0) && m.lcg == nextState)
    m = model(false, false, 0, true, 1, 1, 1.5, 1.0)
    check("both-+160 veto rejects ON A PASSING ROLL (0070b26f) — the old roll "
          + "7 rejected before this branch",
          !m.canMove(0) && m.lcg == nextState)
    m = model(false, false, 0, true, 1, 0, 1.5, 1.0)
    check("one-sided veto (mover) passes the veto, denser mover accepted",
          m.canMove(0) && m.lcg == nextState)
    m = model(false, false, 0, true, 0, 1, 1.5, 1.0)
    check("one-sided veto (dst) passes the veto, denser mover accepted",
          m.canMove(0) && m.lcg == nextState)
    m = model(false, false, 0, true, 0, 0, 1.0, 1.0)
    check("EQUAL densities reject (the density test is strict >, 0070b29c)",
          !m.canMove(0) && m.lcg == nextState)
    m = model(false, false, 0, true, 0, 0, 0.5, 1.0)
    check("lighter mover rejected", !m.canMove(0) && m.lcg == nextState)
    m = model(false, false, 0, true, 0, 0, 1.5, 1.0)
    check("full gate pass: denser mover accepted, roll consumed exactly once",
          m.canMove(0) && m.lcg == nextState)
    // the gate branch across many LCG values (kept from review 3): a
    // one-sided-veto, denser cell must equal (r >= 75); a lighter mover must
    // never be accepted on a gate pass.
    var lcg = passState
    var gateOK = true, densOK = true
    for _ in 0..<200 {
        let next = lcg &* 214013 &+ 2531011
        let r = ((next >> 16) & 0x7fff) % 101
        var g5 = model(false, false, 0, true, 1, 0, 1.5, 1.0); g5.lcg = lcg
        if g5.canMove(0) != (r >= 75) { gateOK = false }
        var g7 = model(false, false, 0, true, 0, 0, 0.5, 1.0); g7.lcg = lcg
        if g7.canMove(0) && r >= 75 { densOK = false }
        lcg = next
    }
    check("%101 < 75 gate across 200 LCG values (one-sided veto, denser)", gateOK)
    check("lighter mover never accepted even on a gate pass", densOK)
    return fails
}

// MARK: - drift metrics (gate units + per-cell)

struct Drift {
    var winCellPct: Double       // category diff % inside stride-4 window
    var winLines: Int            // differing sampled rows (gate metric)
    var winRows: Int             // sampled rows total
    var fullCatPct: Double       // category diff % full grid
    var exactPct: Double         // exact-density diff % full grid
}

func drift(_ a: [Float], _ b: [Float], W: Int, H: Int) -> Drift {
    let ca = categories(a), cb = categories(b)
    let n = W * H
    var chunkDiff = 0, exactDiff = 0
    for i in 0..<n {
        if ca[i] != cb[i] { chunkDiff += 1 }
        if a[i] != b[i] { exactDiff += 1 }
    }
    let step = 4
    let rows = H / step, cols = W / step
    var winDiff = 0, winLines = 0
    for j in 0..<rows {
        var lineDiff = false
        for i in 0..<cols {
            let idx = (j * step) * W + i * step
            if ca[idx] != cb[idx] { winDiff += 1; lineDiff = true }
        }
        if lineDiff { winLines += 1 }
    }
    let winTotal = max(1, rows * cols)
    return Drift(winCellPct: 100.0 * Double(winDiff) / Double(winTotal),
                 winLines: winLines, winRows: rows,
                 fullCatPct: 100.0 * Double(chunkDiff) / Double(n),
                 exactPct: 100.0 * Double(exactDiff) / Double(n))
}

// MARK: - arguments

let USAGE = """
usage: fidelity.swift [--quick] [--size N] [--scenes a,b,c] [--frames 1,60,600]
                      [--seeds N] [--gate lt75|ge75|both] [--reps N]
                      [--savegrid PATH] [--out DIR] [--no-equilibrium] [--build|--no-build]
  (no flags)     512^2, all 4 scenes, frames 1/60/600, 3 seeds, both gates
  --quick        256^2 basin only (smoke)
  --size N       world size NxN (default 512; window = N/4 sampled rows)
  --scenes LIST  comma list of basin|rain|cascade|columns
  --frames LIST  gate checkpoints in frames (default 1,60,600 = f1/f60/f600)
  --seeds N      LCG seeds for the reference (default 3; median+min-max)
  --gate V       lt75 | ge75 | both (default both; see header: sources disagree)
  --reps N       gsim invocations per dump for timing medians (default 3)
  --savegrid P   measure square native-f32 projection from P instead of scenes
                 (only 0 air, 1 water, 1.5 lava, 3 fixed; size via --size)
  --no-equilibrium  skip the long-run settled comparison (basin)
  exit: 0 = measurement completed (drift is reported, never gated);
        1 = infrastructure failure; 2 = bad usage.
"""

maybeSelfBuild(Array(CommandLine.arguments.dropFirst()))

var optQuick = false, optBuild = false, optNoBuild = false, optNoEqui = false
var optSize = 512, optSeeds = 3, optReps = 3
var optScenes = ["basin", "rain", "cascade", "columns"]
var optFrames = [1, 60, 600]
var optGate = "both"
var optOut = ""
var optSavegrid: String? = nil
do {
    let a = Array(CommandLine.arguments.dropFirst())
    var i = 0
    while i < a.count {
        switch a[i] {
        case "--help", "-h": print(USAGE); exit(0)
        case "--quick": optQuick = true
        case "--build": optBuild = true
        case "--no-build": optNoBuild = true
        case "--no-equilibrium": optNoEqui = true
        case "--size":
            i += 1; guard i < a.count, let v = Int(a[i]), v >= 16, v % 4 == 0 else { print(USAGE); exit(2) }
            optSize = v
        case "--seeds":
            i += 1; guard i < a.count, let v = Int(a[i]), v >= 1, v <= 9 else { print(USAGE); exit(2) }
            optSeeds = v
        case "--reps":
            i += 1; guard i < a.count, let v = Int(a[i]), v >= 1, v <= 9 else { print(USAGE); exit(2) }
            optReps = v
        case "--scenes":
            i += 1; guard i < a.count else { print(USAGE); exit(2) }
            optScenes = a[i].split(separator: ",").map(String.init)
        case "--frames":
            i += 1; guard i < a.count else { print(USAGE); exit(2) }
            let vs = a[i].split(separator: ",").compactMap { Int($0) }
            guard !vs.isEmpty, vs.allSatisfy({ $0 >= 0 }) else { print(USAGE); exit(2) }
            optFrames = vs.sorted()
        case "--gate":
            i += 1; guard i < a.count, ["lt75", "ge75", "both"].contains(a[i]) else { print(USAGE); exit(2) }
            optGate = a[i]
        case "--out":
            i += 1; guard i < a.count else { print(USAGE); exit(2) }
            optOut = a[i]
        case "--savegrid":
            i += 1; guard i < a.count else { print(USAGE); exit(2) }
            optSavegrid = (a[i] as NSString).isAbsolutePath ? a[i] : fm.currentDirectoryPath + "/" + a[i]
        default:
            FileHandle.standardError.write(Data("fidelity: unknown argument \(a[i])\n\(USAGE)\n".utf8)); exit(2)
        }
        i += 1
    }
}
if optBuild && optNoBuild { FileHandle.standardError.write(Data("fidelity: --build and --no-build conflict\n".utf8)); exit(2) }
for s in optScenes where !["basin", "rain", "cascade", "columns"].contains(s) {
    FileHandle.standardError.write(Data("fidelity: unknown scene '\(s)'\n".utf8)); exit(2)
}
if optQuick { optSize = 256; optScenes = ["basin"] }
if optSavegrid != nil { optScenes = ["savegrid"]; optNoEqui = true }
let GATES: [Gate] = optGate == "both" ? [.lt75, .ge75] : (optGate == "lt75" ? [.lt75] : [.ge75])
let OUT_DIR = optOut.isEmpty ? ROOT + "/build/gpu-sim-fidelity"
                             : (optOut.hasPrefix("/") ? optOut : fm.currentDirectoryPath + "/" + optOut)
let SAVE_SNAPSHOT = OUT_DIR + "/source-savegrid.f32"
let SIZE = optSize
let EQUI_FRAME = 2400
let ALL_SEEDS: [UInt32] = [123456789, 42, 987654321, 7, 20261217, 55555, 31337, 271828, 999999937]
let SEEDS: [UInt32] = Array(ALL_SEEDS.prefix(optSeeds))

// The F_0070b200 gate, EXECUTED (review 3 §4): the documented omissions —
// the gas/fire early-outs, the +58 requirement, the both-+160 veto — pass
// their tests before any drift comparison is quoted. A failure is an
// infrastructure failure (exit 1).
print("fidelity: the F_0070b200 gate, executed (review 3 §4)")
let gateFails = runCanMoveTests()
if gateFails > 0 {
    FileHandle.standardError.write(Data("fidelity: \(gateFails) gate test(s) FAILED\n".utf8))
    exit(1)
}

func perSeedCount(_ snaps: [Int: [[Float]]], _ frames: [Int]) -> Int {
    frames.compactMap { snaps[$0]?.count }.max() ?? 0
}
func gateTag(_ g: Gate) -> String { g == .lt75 ? "lt75" : "ge75" }

guard fm.fileExists(atPath: ENGINE_SRC) else {
    print("fidelity: engine source not found at \(ENGINE_SRC) (repo root resolved to \(ROOT))"); exit(1)
}
guard ensureEngine(force: optBuild, noBuild: optNoBuild) else { exit(1) }
try? fm.createDirectory(atPath: OUT_DIR, withIntermediateDirectories: true)

// MARK: - gsim drivers

func parseDumpLine(_ out: String) -> (cpu: Double, gpu: Double, match: String, awake: Int)? {
    guard let m = rx(#"dump:\s+\d+x\d+\s+passes=\d+\s+scene=\w+\s+cpu\s+([\d.]+)\s+ms\s+gpu\s+([\d.]+)\s+ms\s+match\s+(\w+)\s+\(maxdiff\s+([0-9eE+.-]+),\s*wake\s+(\w+)\)\s+awake\s+(\d+)"#, out),
          m.count == 7 else { return nil }
    return (Double(m[1]) ?? -1, Double(m[2]) ?? -1, m[3], Int(m[6]) ?? -1)
}

func gsimWorld(_ scene: String, _ path: String) -> [Float]? {
    if let input = optSavegrid {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: input)),
              data.count == SIZE * SIZE * MemoryLayout<Float>.size else {
            print("fidelity: savegrid input must contain exactly \(SIZE * SIZE * 4) bytes")
            return nil
        }
        let g: [Float] = data.withUnsafeBytes { raw in
            (0..<(SIZE * SIZE)).map { raw.loadUnaligned(fromByteOffset: $0 * 4, as: Float.self) }
        }
        guard g.allSatisfy({ $0 == 0 || $0 == 1 || $0 == 1.5 || $0 == 3 }) else {
            print("fidelity: savegrid must use projection densities 0, 1, 1.5, 3")
            return nil
        }
        guard URL(fileURLWithPath: input).standardizedFileURL != URL(fileURLWithPath: SAVE_SNAPSHOT).standardizedFileURL else {
            print("fidelity: input must differ from the output snapshot path"); return nil
        }
        do { try data.write(to: URL(fileURLWithPath: SAVE_SNAPSHOT), options: .atomic) }
        catch { print("fidelity: cannot write input snapshot: \(error)"); return nil }
        return g
    }
    let r = runEngine(["world", String(SIZE), String(SIZE), path, scene])
    guard r.status == 0, let img = loadPPM(path), img.w == SIZE, img.h == SIZE,
          let g = densityOfPPM(img) else { return nil }
    return g
}

// Returns (grid, cpuTiming, gpuTiming, awakeMedian) or nil on failure.
// Reps write distinct temp PPMs; grid bytes must agree across reps.
func gsimDump(_ scene: String, _ passes: Int, _ tag: String) -> ([Float], Timing?, Timing?, Int)? {
    if optSavegrid != nil {
        var first: Data? = nil
        var cpu: [Double] = [], gpu: [Double] = []
        for rep in 0..<optReps {
            let output = OUT_DIR + "/grid_\(tag)_\(rep).f32"
            let r = runEngine(["grid", String(SIZE), String(SIZE), String(passes), SAVE_SNAPSHOT, output])
            guard r.status == 0,
                  let m = rx(#"cpu\s+([\d.]+)\s+ms\s+gpu\s+([\d.]+)\s+ms\s+grid\+wake EXACT"#, r.out),
                  let ct = Double(m[1]), let gt = Double(m[2]),
                  let data = try? Data(contentsOf: URL(fileURLWithPath: output)),
                  data.count == SIZE * SIZE * 4 else {
                print("fidelity: grid failed p\(passes) rep \(rep): \(r.out) \(r.err)")
                return nil
            }
            if let prior = first, prior != data {
                print("fidelity: grid output nondeterministic p\(passes)"); return nil
            }
            first = data; cpu.append(ct); gpu.append(gt)
        }
        guard let data = first else { return nil }
        let g: [Float] = data.withUnsafeBytes { raw in
            (0..<(SIZE * SIZE)).map { raw.loadUnaligned(fromByteOffset: $0 * 4, as: Float.self) }
        }
        return (g, timingOf(cpu), timingOf(gpu), -1)
    }
    var grid: [Float]? = nil
    var cpus: [Double] = [], gpus: [Double] = [], awakes: [Int] = []
    var refBytes: Data? = nil
    for rep in 1...optReps {
        let path = OUT_DIR + "/tmp_\(tag)_r\(rep).ppm"
        let r = runEngine(["dump", String(SIZE), String(SIZE), String(passes), path, scene])
        guard r.status == 0, let d = parseDumpLine(r.out), d.match == "EXACT" else {
            print("fidelity: gsim dump failed (\(scene) p\(passes) rep \(rep)): exit \(r.status) \(r.out.isEmpty ? "no output" : "match!=EXACT/unparseable")")
            if !r.err.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { print(r.err) }
            return nil
        }
        guard let img = loadPPM(path), let g = densityOfPPM(img) else {
            print("fidelity: dump PPM unreadable/off-spec (\(scene) p\(passes))"); return nil
        }
        if let ref = refBytes {
            let bytes = try? Data(contentsOf: URL(fileURLWithPath: path))
            if bytes != ref { print("fidelity: dump nondeterministic across reps (\(scene) p\(passes))"); return nil }
        } else {
            refBytes = try? Data(contentsOf: URL(fileURLWithPath: path))
            grid = g
            try? fm.copyItem(atPath: path, toPath: OUT_DIR + "/gsim_\(tag).ppm")
        }
        cpus.append(d.cpu); gpus.append(d.gpu); awakes.append(d.awake)
        try? fm.removeItem(atPath: path)
    }
    let awakeMed = awakes.sorted()[awakes.count / 2]
    return (grid!, timingOf(cpus), timingOf(gpus), awakeMed)
}

func diffPPM(_ scene: String, _ tag: String, ref: [Float], gsim: [Float]) {
    var raster = [UInt8](repeating: 0, count: SIZE * SIZE * 3)
    let cr: [UInt8] = [30, 30, 44]
    for i in 0..<(SIZE * SIZE) {
        let o = i * 3
        if ref[i] != gsim[i] {
            raster[o] = 255; raster[o + 1] = 40; raster[o + 2] = 40
        } else {
            let c = category(ref[i])
            let v: UInt8 = c == 0 ? 26 : c == 1 ? 60 : 130
            raster[o] = cr[0] + v / 4; raster[o + 1] = cr[1] + v / 4; raster[o + 2] = cr[2] + v / 2
        }
    }
    let ppm = OUT_DIR + "/diff_\(scene)_\(tag).ppm"
    _ = writePPM(ppm, PPM(w: SIZE, h: SIZE, raster: raster))
    _ = writePNG(ppmPath: ppm, pngPath: OUT_DIR + "/diff_\(scene)_\(tag).png")
}

// MARK: - measure

var report = """
fidelity measurement — GPU sim vs lifted-rule reference on identical \(optSavegrid == nil ? "synthetic worlds" : "projected save raster")
(read the header of poc/gpu-sim/fidelity.swift for scope, model sources and assumptions;
 the reference is a MODEL of the lifted rules, not the lifted code)
size \(SIZE)^2, scenes \(optScenes.joined(separator: ",")), gates \(GATES.map{$0.label}.joined(separator: ",")), seeds \(SEEDS.count), frames \(optFrames)
gate units: window = stride-4 category samples (seedprint cell(): air/fire=0, liquid=1, stone=3);
'lines' = differing sampled rows of \(SIZE/4) (determinism.swift tolerated column; reported, never failed)

"""
print("fidelity — GPU sim (gsim) vs lifted-rule reference (Swift model), same \(optSavegrid == nil ? "synthetic worlds" : "projected save raster")")
print("gate units: seedprint categories, stride-4 window, differing row-lines (reported, not gated)")
print("timings/drifts: medians over reps/seeds with min-max (single runs are noise)")

var infraFail = false

for scene in optScenes {
    let tagBase = "\(scene)_\(SIZE)"
    guard let initial = gsimWorld(scene, OUT_DIR + "/world_\(tagBase).ppm") else {
        print("fidelity: world-gen failed for \(scene)"); infraFail = true; continue
    }
    print("scene \(scene): world + gsim dumps…")
    // gsim grids at needed passes: F and 4F per checkpoint (+equilibrium,
    // basin only — the settled-shape question needs one scene, not four)
    let doEqui = !optNoEqui && scene == "basin"
    var passSet = Set<Int>()
    for f in optFrames { passSet.insert(f); passSet.insert(4 * f) }
    if doEqui { passSet.insert(EQUI_FRAME); passSet.insert(4 * EQUI_FRAME) }
    var gsimGrids: [Int: [Float]] = [:]
    var gsimTimes: [Int: (Timing?, Timing?) ] = [:]
    var gsimAwake: [Int: Int] = [:]
    for p in passSet.sorted() where p > 0 || optFrames.contains(0) {
        if p == 0 { gsimGrids[0] = initial; continue }
        guard let (g, ct, gt, aw) = gsimDump(scene, p, "\(tagBase)_p\(p)") else { infraFail = true; break }
        if optSavegrid != nil && zip(initial, g).contains(where: { pair in (pair.0 == 3) != (pair.1 == 3) }) {
            print("fidelity: GPU changed a fixed cell at p\(p)"); infraFail = true; break
        }
        if optSavegrid != nil && [Float(0), 1, 1.5, 3].contains(where: { d in
            initial.filter { $0 == d }.count != g.filter { $0 == d }.count
        }) {
            print("fidelity: GPU changed material counts at p\(p)"); infraFail = true; break
        }
        gsimGrids[p] = g; gsimTimes[p] = (ct, gt); gsimAwake[p] = aw
    }
    if infraFail { continue }

    report += "\n=== scene \(scene) (\(SIZE)^2) ===\n"
    report += "initial liquid/fire cells: " + ["water(1.0)", "lava(1.5)", "fire(0.25)"].map { name -> String in
        let d: Float = name.hasPrefix("water") ? 1.0 : name.hasPrefix("lava") ? 1.5 : 0.25
        return "\(name)=\(initial.filter{$0==d}.count)"
    }.joined(separator: ", ") + "\n"

    for gate in GATES {
        // reference runs per seed, snapshots at checkpoints (+equilibrium
        // only seed 0 to bound runtime; flagged in the table)
        var snaps: [Int: [[Float]]] = [:]   // frame -> per-seed grids
        var massesOk = true
        var awakeAt: [Int: [Int]] = [:]
        let seedList = SEEDS
        print("  gate \(gate.label): reference runs (\(seedList.count) seeds)…")
        for seed in seedList {
            var ca = RefCA(grid: initial, W: SIZE, H: SIZE, seed: seed, gate: gate)
            let maxF = doEqui ? max(EQUI_FRAME, optFrames.max() ?? 0) : (optFrames.max() ?? 0)
            let want = Set(optFrames + (doEqui ? [EQUI_FRAME] : []))
            var f = 0
            var frozen: [Float]? = nil
            while f < maxF {
                if f == 0 {
                    if want.contains(0) { snaps[0, default: []].append(ca.grid); awakeAt[0, default: []].append(ca.awakeCount()) }
                }
                ca.frame(); f += 1
                if want.contains(f) || (f == maxF && want.contains(maxF)) {
                    snaps[f, default: []].append(ca.grid); awakeAt[f, default: []].append(ca.awakeCount())
                }
                if ca.awakeCount() == 0 {
                    frozen = ca.grid
                    for wf in want where wf > f {
                        snaps[wf, default: []].append(frozen!)
                        awakeAt[wf, default: []].append(0)
                    }
                    break
                }
            }
            if !ca.massOk() || (optSavegrid != nil &&
                zip(initial, ca.grid).contains(where: { pair in (pair.0 == 3) != (pair.1 == 3) })) { massesOk = false }
        }
        if !massesOk { infraFail = true }
        report += "\n-- gate \(gate.label) (reference mass conserved: \(massesOk ? "yes" : "NO — BUG")) --\n"
        report += "  " + padR("frame", 8) + padR("gsim passes", 13) + padR("win cells% med(min-max)", 30)
            + padR("LINES med(min-max)", 24) + padR("full cat%", 13) + padR("exact%", 10) + "ref awake med | gsim cpu/gpu med ms\n"
        for f in optFrames {
            guard let perSeed = snaps[f], let g1 = gsimGrids[f], let g4 = gsimGrids[4 * f] else { continue }
            let pairs: [(Int, [Float])] = f == 0 ? [(0, g1)] : [(f, g1), (4 * f, g4)]
            for (p, gg) in pairs {
                let ds = perSeed.map { drift($0, gg, W: SIZE, H: SIZE) }
                let winLine = padR(fmtMedMinMax(ds.map{Double($0.winLines)}), 24)
                let aw = awakeAt[f] ?? []
                let awMed = aw.isEmpty ? "-" : String(aw.sorted()[aw.count/2])
                let t = gsimTimes[p]
                report += "  " + padR(String(f), 8) + padR(String(p), 13)
                    + padR(fmtMedMinMax(ds.map{$0.winCellPct}), 30) + winLine
                    + padR(fmtMedMinMax(ds.map{$0.fullCatPct}), 13) + padR(fmtMedMinMax(ds.map{$0.exactPct}), 10)
                    + "\(awMed) | cpu \(fmtTiming(t?.0)) gpu \(fmtTiming(t?.1)) (gsim awake \(optSavegrid == nil ? String(gsimAwake[p] ?? -1) : "not reported"))\n"
                if f == 60 {
                    diffPPM(scene, "f60p\(p)_\(gateTag(gate))", ref: perSeed[0], gsim: gg)
                }
            }
        }
        // RNG floor: reference(seed0) vs reference(seed1), same gate/frame
        if perSeedCount(snaps, optFrames) >= 2 {
            report += optSavegrid != nil
                ? "  RNG floor (all reference seed pairs, same gate — realisation drift):\n"
                : "  RNG floor (ref seed0 vs seed1, same gate — pure realisation drift):\n"
            for f in optFrames {
                guard let perSeed = snaps[f], perSeed.count >= 2 else { continue }
                if optSavegrid != nil {
                    var ds: [Drift] = []
                    for i in 0..<(perSeed.count - 1) {
                        for j in (i + 1)..<perSeed.count {
                            ds.append(drift(perSeed[i], perSeed[j], W: SIZE, H: SIZE))
                        }
                    }
                    report += "    f\(f): win cells \(fmtMedMinMax(ds.map{$0.winCellPct})), LINES \(fmtMedMinMax(ds.map{Double($0.winLines)}))/\(SIZE/4), full cat \(fmtMedMinMax(ds.map{$0.fullCatPct})), exact \(fmtMedMinMax(ds.map{$0.exactPct})) (all seed pairs)\n"
                } else {
                    let d = drift(perSeed[0], perSeed[1], W: SIZE, H: SIZE)
                    report += "    f\(f): win cells \(fmtPct(d.winCellPct)), LINES \(d.winLines)/\(d.winRows), full cat \(fmtPct(d.fullCatPct)), exact \(fmtPct(d.exactPct))\n"
                }
            }
        }
        if doEqui, let perSeed = snaps[EQUI_FRAME], let gg = gsimGrids[EQUI_FRAME], let gg4 = gsimGrids[4 * EQUI_FRAME] {
            for p in [EQUI_FRAME, 4 * EQUI_FRAME] {
                let ggg = p == EQUI_FRAME ? gg : gg4
                let ds = perSeed.map { drift($0, ggg, W: SIZE, H: SIZE) }
                report += "  EQUILIBRIUM ref f\(EQUI_FRAME) (seeds \(perSeed.count)) vs gsim p\(p): win cells \(fmtMedMinMax(ds.map{$0.winCellPct})), LINES \(fmtMedMinMax(ds.map{Double($0.winLines)}))/\(SIZE/4), full cat \(fmtMedMinMax(ds.map{$0.fullCatPct}))\n"
                if p == 4 * EQUI_FRAME { diffPPM(scene, "equi_\(gateTag(gate))", ref: perSeed[0], gsim: ggg) }
            }
        }
    }
}

report += """

VALIDATION AGAINST THE GATE
- determinism.swift's f-column prints differing-line counts and never fails
  on them (tools/determinism.swift:220-228): there is NO numeric threshold
  to pass. The LINES columns above are on that exact scale.
- The gate's own NF-vs-Wine baseline counts are NOT on disk in this
  environment (no seedprint.txt found), so cross-implementation tolerated
  drift cannot be quoted from artifacts — rerun tools/determinism.swift
  run/diff on an install to get it.
- Offline calibration shipped here: the RNG-floor rows (reference seed vs
  seed). Similar magnitudes are consistent with RNG-realisation variation,
  but do not prove it is the sole cause; rule and time-scale differences
  may also contribute.
- Definitive answer still needs the parked tranche: live Grid read
  (GetCellPtr chunk walk -> density field) feeding the GPU sim, or a
  density-capable in-game extraction (seedprint's Raytrace categories lose
  material identity), compared at f1/f60/f600.

artifacts: \(OUT_DIR)/
"""
print(report)
try? report.write(toFile: OUT_DIR + "/results.txt", atomically: true, encoding: .utf8)
if infraFail {
    print("fidelity: completed WITH infrastructure failures (see above) — exit 1")
    exit(1)
}
print("fidelity: measurement completed (drift reported, not gated) — exit 0")
exit(0)
