// harness.swift — test harness for the GPU falling-sand engine (gsim.m).
//
// WHAT IT VALIDATES
//   The engine runs the same falling-sand liquid CA on CPU (scalar reference)
//   and on a Metal compute kernel. Because every random roll is seeded by
//   cell position + pass (hash3(x, y, pass) in gsim.m), the two must agree
//   BIT-EXACTLY — grid and wake state — at every size and configuration.
//   This harness drives the engine through its CLI (it never edits gsim.m),
//   checks exactness + mass conservation, reports the speedup, and emits
//   PPM/PNG dumps so you can SEE the liquid fall, drift and pool.
//
// RUN (from the repo root — one command builds the engine if needed, runs
// the full suite, and drops artifacts in build/gpu-sim/):
//   swift poc/gpu-sim/harness.swift
//
//   swift poc/gpu-sim/harness.swift --quick          smoke subset (fast)
//   swift poc/gpu-sim/harness.swift --size 1024 --passes 120
//   swift poc/gpu-sim/harness.swift --scene cascade  only this scene's dumps
//   swift poc/gpu-sim/harness.swift --sweep          also run `gsim sweep`
//   swift poc/gpu-sim/harness.swift --bl             also test the branchless
//                                                    kernel (GSIM_BL=1)
//   swift poc/gpu-sim/harness.swift --reps 7         repetitions per timing
//                                                    (default 3; see TIMING)
//   swift poc/gpu-sim/harness.swift --build          force engine rebuild
//   swift poc/gpu-sim/harness.swift --no-build       never rebuild; fail if
//                                                    build/native/gsim missing
//   swift poc/gpu-sim/harness.swift --out DIR        artifact dir
//                                                    (default build/gpu-sim)
//   swift poc/gpu-sim/harness.swift --help
//
//   Exit code: 0 = every check passed, 1 = a check failed, 2 = bad usage.
//   (The engine itself always exits 0 — even on DIFF — so this harness
//   parses its stdout; a missing/unparseable result line is a FAIL, which
//   is also how a missing Metal device surfaces.)
//
// TIMING (read this before quoting a speedup)
//   A single engine invocation's GPU wall-time is NOT a measurement: on
//   this machine the same binary has produced 3.46 ms and 26.26 ms for the
//   identical 512^2 sweep row back-to-back (thermal/clock scaling, external
//   load; the CPU side is stable). So every configuration is run --reps
//   times and the tables report MEDIAN cpu / gpu / speedup with the full
//   min–max in parentheses, the way tools/dev.swift's perfab lane does
//   ("a single run is noise"). CPU and GPU are paired inside each engine
//   invocation, so the per-rep speedup is a clean paired ratio and the
//   median is taken over those ratios. If the GPU min–max spans >2x the
//   row is flagged "unstable" — treat that speedup as indicative only and
//   re-run (or raise --reps) before publishing a number. Exactness is NOT
//   medianed: every single repetition must be EXACT or the row fails.
//
// CHECKS, PER CONFIGURATION (every repetition)
//   grid EXACT (maxdiff 0), wake EXACT, mass drift 0 (single/sweep modes);
//   per-material pixel counts identical before/after (dump scenes — an
//   independent, pixel-level mass-conservation check), no off-spec magenta
//   pixels; awake counts identical across reps; a repeat dump byte-identical
//   to the first (GPU run-to-run determinism); a settle row that must reach
//   0 awake cells. Speedups are reported, never gated (tiny grids are
//   dispatch-bound and legitimately slower on the GPU).
//
// ARTIFACTS (all under --out, default build/gpu-sim/, overwritten per run)
//   <scene>_before.{ppm,png}   world-gen frame (engine `world` mode)
//   <scene>_after.{ppm,png}    after SCENE_PASSES passes (engine `dump`)
//   basin_prog_<p>.ppm         basin at passes 0/30/120/600
//   contact.{ppm,png}          the four basin frames side by side,
//                              left->right = passes 0, 30, 120, 600
//   results.txt                the full report table
//
// FORMERLY KNOWN ISSUE (fixed in the engine): the branchless proposal kernel
// (GSIM_BL=1) diverged from the CPU reference on every scene containing
// FIRE (basin/rain/cascade/columns) while staying exact on the fire-free
// single-mode world. Mechanism (probe against move_of itself): fire (0.25)
// is inside (AIR, STONE), so move_of runs it through the LIQUID rules —
// fire falls into air and drifts 1-in-3 into gas; its gas-rise branch is
// unreachable. move_of_bl mirrored the fall/drift but carried an extra
// gas-rise line, so fire rose where the branchy path stays (maxdiff 1.5;
// mass still conserved — only fire's arrangement differed). move_of_bl now
// folds the live path only; --bl is a real check and passes on every
// scene. See poc/gpu-sim/README.md.
//
// Engine CLI driven here (gsim.m main):
//   gsim [W] [H] [passes]                     CPU vs GPU, exactness, timing
//   gsim sweep                                sizes 256..2048 at 60 passes
//   gsim dump  W H passes out.ppm [scene]     sim + PPM of the GPU result
//   gsim world W H out.ppm [scene]            world-gen PPM only (0 passes)
//   scenes: basin (default), rain, cascade, columns
//   env: GSIM_BL=1 selects the branchless kernel (harness strips any
//        inherited GSIM_BL except inside --bl runs: the engine treats any
//        non-NULL value, even "0", as on).
import Foundation
import AppKit

let fm = FileManager.default
let baseEnv = ProcessInfo.processInfo.environment

// MARK: - repo root (check.swift pattern: #filePath first, then env, then cwd)

func findRoot() -> String {
    var candidates: [String] = []
    let src = #filePath                                              // .../poc/gpu-sim/harness.swift
    let pocDir = (src as NSString).deletingLastPathComponent         // poc/gpu-sim
    let pocParent = (pocDir as NSString).deletingLastPathComponent   // poc
    candidates.append((pocParent as NSString).deletingLastPathComponent) // repo root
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

// PPM palette from gsim.m cell_rgb (kept in sync by hand; a magenta pixel
// in any dump means the engine produced an off-spec density).
let PALETTE: [UInt32: String] = [
    (14 << 16) | (14 << 8) | 22: "air",
    (252 << 16) | (196 << 8) | 64: "fire",
    (44 << 16) | (110 << 8) | 224: "water",
    (236 << 16) | (96 << 8) | 24: "lava",
    (126 << 16) | (126 << 8) | 134: "stone",
]
let BOGUS_PIXEL: UInt32 = (255 << 16) | 255

// MARK: - small helpers (dev.swift pad helpers: String(format:"%s") crashes)

func padR(_ s: String, _ w: Int) -> String {
    s.count >= w ? s : s + String(repeating: " ", count: w - s.count)
}
func fmt2(_ v: Double) -> String { String(format: "%.2f", v) }
func fmtSci(_ v: Double) -> String { String(format: "%.1e", v) }

// Median + min/max over repetitions (perfab stats() shape).
struct Timing { var med: Double; var lo: Double; var hi: Double }
func timingOf(_ vals: [Double]) -> Timing? {
    guard !vals.isEmpty else { return nil }
    let s = vals.sorted()
    let n = s.count
    let med = n % 2 == 1 ? s[(n - 1) / 2] : (s[n / 2 - 1] + s[n / 2]) / 2
    return Timing(med: med, lo: s.first!, hi: s.last!)
}
func fmtTiming(_ t: Timing?) -> String {
    guard let t else { return "-" }
    if t.lo == t.hi { return fmt2(t.med) }
    return "\(fmt2(t.med)) (\(fmt2(t.lo))-\(fmt2(t.hi)))"
}
func fmtSpeedup(_ t: Timing?) -> String {
    guard let t else { return "-" }
    if t.lo == t.hi { return fmt2(t.med) + "x" }
    return "\(fmt2(t.med))x (\(fmt2(t.lo))-\(fmt2(t.hi)))"
}
// Wide GPU (or CPU) span => the median is indicative only, not a FAIL.
func unstableNote(cpu: Timing?, gpu: Timing?) -> String {
    func span(_ t: Timing?) -> Double { guard let t, t.lo > 0 else { return 1 }; return t.hi / t.lo }
    let g = span(gpu), c = span(cpu)
    if g > 2 { return "gpu time unstable over reps (min-max spans \(fmt2(g))x) — speedup indicative only, re-run or raise --reps" }
    if c > 2 { return "cpu time unstable over reps (min-max spans \(fmt2(c))x) — speedup indicative only" }
    return ""
}

func rx(_ pattern: String, _ s: String) -> [String]? {
    guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
    let range = NSRange(s.startIndex..., in: s)
    guard let m = re.firstMatch(in: s, range: range) else { return nil }
    var out: [String] = []
    for i in 0..<m.numberOfRanges {
        guard let r = Range(m.range(at: i), in: s) else { out.append(""); continue }
        out.append(String(s[r]))
    }
    return out
}

struct ProcResult { var status: Int32; var out: String; var err: String }

func runEngine(_ args: [String], bl: Bool = false) -> ProcResult {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: ENGINE_BIN)
    p.arguments = args
    var env = baseEnv
    env.removeValue(forKey: "GSIM_BL")          // engine: any non-NULL = on
    if bl { env["GSIM_BL"] = "1" }
    p.environment = env
    p.currentDirectoryURL = URL(fileURLWithPath: ROOT)
    let outPipe = Pipe(), errPipe = Pipe()
    p.standardOutput = outPipe
    p.standardError = errPipe
    do { try p.run() } catch {
        return ProcResult(status: -1, out: "", err: "harness: cannot launch \(ENGINE_BIN): \(error)")
    }
    let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return ProcResult(status: p.terminationStatus,
                      out: String(data: outData, encoding: .utf8) ?? "",
                      err: String(data: errData, encoding: .utf8) ?? "")
}

// MARK: - engine build (missing/stale/--build -> the documented clang line)

func ensureEngine(force: Bool, noBuild: Bool) -> Bool {
    let srcDate = (try? fm.attributesOfItem(atPath: ENGINE_SRC)[.modificationDate]) as? Date
    let binDate = (try? fm.attributesOfItem(atPath: ENGINE_BIN)[.modificationDate]) as? Date
    let stale = binDate == nil || (srcDate != nil && binDate != nil && srcDate! > binDate!)
    if !stale && !force { return true }
    if noBuild {
        print("harness: \(ENGINE_BIN) is \(binDate == nil ? "missing" : "stale") and --no-build was given")
        print("harness: build it with: clang -O2 -fobjc-arc -framework Metal -framework Foundation -o build/native/gsim poc/gpu-sim/gsim.m")
        print("harness: (or: swift tools/build.swift gsim)")
        return false
    }
    try? fm.createDirectory(atPath: (ENGINE_BIN as NSString).deletingLastPathComponent,
                            withIntermediateDirectories: true)
    print("harness: building engine -> build/native/gsim")
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    p.arguments = ["clang", "-O2", "-fobjc-arc", "-framework", "Metal", "-framework", "Foundation",
                   "-o", ENGINE_BIN, ENGINE_SRC]
    p.currentDirectoryURL = URL(fileURLWithPath: ROOT)
    p.environment = baseEnv
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    do { try p.run() } catch {
        print("harness: cannot run clang: \(error)")
        return false
    }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    if p.terminationStatus != 0 {
        print("harness: engine build FAILED (exit \(p.terminationStatus))")
        let txt = String(data: data, encoding: .utf8) ?? ""
        if !txt.isEmpty { print(txt) }
        return false
    }
    return true
}

// MARK: - result rows (timings are medians over reps; exactness is per-rep)

struct Row {
    var label: String
    var cpuT: Timing? = nil
    var gpuT: Timing? = nil
    var spT: Timing? = nil
    var grid: String = "?"
    var wake: String = "?"
    var maxdiff: Double? = nil
    var massDrift: Double? = nil
    var awake: String = "-"
    var ok: Bool = false
    var note: String = ""
}

var failures = 0
var checks = 0

func printTable(title: String, rows: [Row]) -> String {
    var s = "\n\(title)\n"
    s += "  " + padR("config", 24) + padR("cpu med (min-max) ms", 27) + padR("gpu med (min-max) ms", 27)
        + padR("speedup med (min-max)", 27) + padR("grid/wake", 12) + "awake\n"
    for r in rows {
        s += "  " + padR(r.label, 24) + padR(fmtTiming(r.cpuT), 27) + padR(fmtTiming(r.gpuT), 27)
            + padR(fmtSpeedup(r.spT), 27) + padR(r.grid + "/" + r.wake, 12) + r.awake
            + (r.ok ? "" : "  <-- FAIL") + "\n"
        if !r.note.isEmpty { s += "      " + r.note + "\n" }
    }
    print(s, terminator: "")
    return s
}

// MARK: - engine output parsing
// Engine exit codes are always 0 (single/sweep), so stdout IS the verdict.

struct SingleResult {
    var cpu: Double?, gpu: Double?, grid: String, maxdiff: Double
    var massDrift: Double?, awake: String, wake: String
}

func parseSingle(_ out: String) -> SingleResult? {
    // " 512x512  passes=60  cpu    33.04 ms  gpu     4.22 ms  speedup  7.83x  match=EXACT maxdiff=0.0e+00"
    guard let m = rx(#"(\d+)x\s*(\d+)\s+passes=(\d+)\s+cpu\s+([\d.]+)\s+ms\s+gpu\s+([\d.]+)\s+ms\s+speedup\s+([\w.]+)x\s+match=(\w+)\s+maxdiff=([0-9eE+.-]+)"#, out),
          m.count == 9 else { return nil }
    var mass: Double? = nil, awake = "-", wake = "?"
    if let m2 = rx(#"mass drift\s+([0-9eE+.-]+)\s*\|\s*awake\s+(\d+)/(\d+).*?wake\s+(\w+)"#, out), m2.count == 5 {
        mass = Double(m2[1]); awake = "\(m2[2])/\(m2[3])"; wake = m2[4]
    }
    return SingleResult(cpu: Double(m[4]), gpu: Double(m[5]), grid: m[7],
                        maxdiff: Double(m[8]) ?? -1, massDrift: mass, awake: awake, wake: wake)
}

func parseSweep(_ out: String) -> [SingleResult] {
    // "   256x256   cpu    15.76 ms   gpu     2.97 ms   speedup  5.31x   match EXACT (maxdiff 0.0e+00)"
    // followed by the mass/awake line. One result per size line, in order.
    var results: [SingleResult] = []
    let lines = out.components(separatedBy: "\n")
    var i = 0
    while i < lines.count {
        if let m = rx(#"(\d+)x\s*(\d+)\s+cpu\s+([\d.]+)\s+ms\s+gpu\s+([\d.]+)\s+ms\s+speedup\s+([\w.]+)x\s+match\s+(\w+)\s+\(maxdiff\s+([0-9eE+.-]+)\)"#, lines[i]),
           m.count == 8 {
            var mass: Double? = nil, awake = "-", wake = "?"
            if i + 1 < lines.count,
               let m2 = rx(#"mass drift\s+([0-9eE+.-]+)\s*\|\s*awake\s+(\d+)/(\d+).*?wake\s+(\w+)"#, lines[i + 1]),
               m2.count == 5 {
                mass = Double(m2[1]); awake = "\(m2[2])/\(m2[3])"; wake = m2[4]
            }
            results.append(SingleResult(cpu: Double(m[3]), gpu: Double(m[4]), grid: m[6],
                                        maxdiff: Double(m[7]) ?? -1, massDrift: mass,
                                        awake: awake, wake: wake))
        }
        i += 1
    }
    return results
}

struct DumpResult {
    var cpu: Double?, gpu: Double?, grid: String, maxdiff: Double, wake: String, awake: Int
}

func parseDump(_ out: String) -> DumpResult? {
    // "dump: 512x512 passes=120 scene=basin  cpu 102.23 ms  gpu 2.38 ms  match EXACT (maxdiff 0.0e+00, wake EXACT)  awake 3414 -> path"
    guard let m = rx(#"dump:\s+\d+x\d+\s+passes=\d+\s+scene=\w+\s+cpu\s+([\d.]+)\s+ms\s+gpu\s+([\d.]+)\s+ms\s+match\s+(\w+)\s+\(maxdiff\s+([0-9eE+.-]+),\s*wake\s+(\w+)\)\s+awake\s+(\d+)"#, out),
          m.count == 7 else { return nil }
    return DumpResult(cpu: Double(m[1]), gpu: Double(m[2]), grid: m[3],
                      maxdiff: Double(m[4]) ?? -1, wake: m[5], awake: Int(m[6]) ?? -1)
}

func exactWhy(_ r: SingleResult) -> String {
    var why: [String] = []
    if r.grid != "EXACT" { why.append("grid \(r.grid)") }
    if r.wake != "EXACT" { why.append("wake \(r.wake)") }
    if r.maxdiff != 0 { why.append("maxdiff \(fmtSci(r.maxdiff))") }
    if let md = r.massDrift, md != 0 { why.append("mass drift \(fmtSci(md))") }
    return why.joined(separator: ", ")
}

// Fold per-rep results into one row: exactness must hold on EVERY rep;
// timings become medians (+min-max); awake must agree across reps.
func foldSingles(label: String, _ reps: [SingleResult], failNote: String = "") -> Row {
    var row = Row(label: label)
    row.grid = reps.first?.grid ?? "?"
    row.wake = reps.first?.wake ?? "?"
    row.maxdiff = reps.first?.maxdiff
    row.massDrift = reps.first?.massDrift
    row.awake = reps.first?.awake ?? "-"
    var notes: [String] = []
    if !failNote.isEmpty { notes.append(failNote) }
    for (idx, r) in reps.enumerated() {
        let why = exactWhy(r)
        if !why.isEmpty { notes.append("rep \(idx + 1): \(why)") }
        if r.awake != row.awake { notes.append("rep \(idx + 1): awake \(r.awake) != \(row.awake) (run-to-run nondeterminism)") }
    }
    row.ok = notes.isEmpty
    row.cpuT = timingOf(reps.compactMap { $0.cpu })
    row.gpuT = timingOf(reps.compactMap { $0.gpu })
    row.spT = timingOf(reps.compactMap { r -> Double? in
        guard let c = r.cpu, let g = r.gpu, g > 0 else { return nil }
        return c / g
    })
    var allNotes = notes
    let un = unstableNote(cpu: row.cpuT, gpu: row.gpuT)
    if !un.isEmpty { allNotes.append(un) }
    row.note = allNotes.joined(separator: "; ")
    return row
}

// MARK: - PPM I/O + pixel checks + PNG

struct PPM { var w: Int; var h: Int; var raster: [UInt8] } // RGB, row-major

func loadPPM(_ path: String) -> PPM? {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
    let bytes = [UInt8](data)
    var idx = 0
    func token() -> String? {
        while idx < bytes.count {
            let b = bytes[idx]
            if b == 35 { // '#': comment to end of line
                while idx < bytes.count && bytes[idx] != 10 { idx += 1 }
            } else if b == 32 || b == 9 || b == 10 || b == 13 {
                idx += 1
            } else { break }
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
    if idx < bytes.count { idx += 1 } // single whitespace after maxval
    let need = w * h * 3
    guard bytes.count - idx >= need else { return nil }
    return PPM(w: w, h: h, raster: Array(bytes[idx..<(idx + need)]))
}

func writePPM(_ path: String, _ img: PPM) -> Bool {
    var out = Data("P6\n\(img.w) \(img.h)\n255\n".utf8)
    out.append(contentsOf: img.raster)
    return (try? out.write(to: URL(fileURLWithPath: path))) != nil
}

func pixelCounts(_ img: PPM) -> [UInt32: Int] {
    var counts: [UInt32: Int] = [:]
    var i = 0
    while i + 2 < img.raster.count {
        let key = (UInt32(img.raster[i]) << 16) | (UInt32(img.raster[i + 1]) << 8) | UInt32(img.raster[i + 2])
        counts[key, default: 0] += 1
        i += 3
    }
    return counts
}

// Returns (ok, note): per-material counts equal, no bogus/magenta pixels.
func massPixelsOk(before: PPM, after: PPM) -> (Bool, String) {
    let cb = pixelCounts(before), ca = pixelCounts(after)
    var notes: [String] = []
    let bogus = (cb[BOGUS_PIXEL] ?? 0) + (ca[BOGUS_PIXEL] ?? 0)
    if bogus > 0 { notes.append("\(bogus) off-spec (magenta) pixels") }
    for (key, name) in PALETTE.sorted(by: { $0.value < $1.value }) {
        let b = cb[key] ?? 0, a = ca[key] ?? 0
        if a != b { notes.append("\(name) \(b)->\(a)") }
    }
    let unknown = cb.keys.filter { PALETTE[$0] == nil && $0 != BOGUS_PIXEL }.count
        + ca.keys.filter { PALETTE[$0] == nil && $0 != BOGUS_PIXEL }.count
    if unknown > 0 { notes.append("\(unknown) unknown colours") }
    return (notes.isEmpty, notes.joined(separator: ", "))
}

func writePNG(ppmPath: String, pngPath: String) -> Bool {
    guard let img = loadPPM(ppmPath) else { return false }
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil,
                                     pixelsWide: img.w, pixelsHigh: img.h,
                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                     isPlanar: false, colorSpaceName: .deviceRGB,
                                     bytesPerRow: img.w * 4, bitsPerPixel: 32),
          let bmp = rep.bitmapData else { return false }
    var s = 0, d = 0
    while s + 2 < img.raster.count {
        bmp[d] = img.raster[s]; bmp[d + 1] = img.raster[s + 1]; bmp[d + 2] = img.raster[s + 2]
        bmp[d + 3] = 255
        s += 3; d += 4
    }
    guard let png = rep.representation(using: .png, properties: [:]) else { return false }
    return (try? png.write(to: URL(fileURLWithPath: pngPath))) != nil
}

// Side-by-side contact sheet (same-size tiles, dark separators).
func contactSheet(_ tiles: [PPM], sep: Int = 6) -> PPM? {
    guard let first = tiles.first, tiles.allSatisfy({ $0.w == first.w && $0.h == first.h }) else { return nil }
    let w = tiles.count * first.w + (tiles.count - 1) * sep
    var raster = [UInt8](repeating: 0, count: w * first.h * 3)
    for (t, tile) in tiles.enumerated() {
        let x0 = t * (first.w + sep)
        for y in 0..<first.h {
            let dstRow = (y * w + x0) * 3
            let srcRow = y * first.w * 3
            raster.replaceSubrange(dstRow..<(dstRow + first.w * 3),
                                   with: tile.raster[srcRow..<(srcRow + first.w * 3)])
        }
    }
    // separators: dim blue-grey so tiles read as separate frames
    for t in 0..<(tiles.count - 1) {
        let x0 = (t + 1) * first.w + t * sep
        for y in 0..<first.h {
            for dx in 0..<sep {
                let o = (y * w + x0 + dx) * 3
                raster[o] = 24; raster[o + 1] = 24; raster[o + 2] = 34
            }
        }
    }
    return PPM(w: w, h: first.h, raster: raster)
}

// MARK: - argument parsing

let USAGE = """
usage: harness.swift [--quick] [--bl] [--sweep] [--reps N] [--build|--no-build]
                     [--size N] [--passes N] [--scene NAME]... [--out DIR]
  (no flags)        full suite: size/pass matrix + all 4 scene dumps +
                    basin progression + settle + pixel mass checks
  --quick           smoke subset: 256/512 single rows + basin dump only
  --size N          ad-hoc single run at NxN (with --passes; skips scenes)
  --passes N        passes for --size (default 60)
  --scene NAME      restrict scene dumps to NAME (repeatable; basin|rain|
                    cascade|columns)
  --sweep           also run the engine's own `gsim sweep` (256..2048 @60)
  --bl              also test the branchless kernel GSIM_BL=1 (exact on
                    all scenes: fire takes the liquid path, as move_of does)
  --reps N          engine invocations per configuration for timing
                    medians (default 3). A single run is noise: GPU
                    wall-times swing several-fold run-to-run on this
                    machine, so tables report median (min-max).
  --build           force a clang rebuild of build/native/gsim first
  --no-build        never rebuild; fail if the binary is missing/stale
  --out DIR         artifact directory (default build/gpu-sim)
  --help            this text
artifacts land in the --out dir; exit 0 = all checks passed.
"""

var optQuick = false, optBL = false, optSweep = false
var optBuild = false, optNoBuild = false
var optSize: Int? = nil, optPasses: Int? = nil
var optReps = 3
var optScenes: [String] = []
var optOut = "" // resolved after ROOT

do {
    let a = Array(CommandLine.arguments.dropFirst())
    var i = 0
    while i < a.count {
        let arg = a[i]
        switch arg {
        case "--help", "-h":
            print(USAGE); exit(0)
        case "--quick": optQuick = true
        case "--bl": optBL = true
        case "--sweep": optSweep = true
        case "--build": optBuild = true
        case "--no-build": optNoBuild = true
        case "--size":
            i += 1; guard i < a.count, let v = Int(a[i]), v > 0 else { print(USAGE); exit(2) }
            optSize = v
        case "--passes":
            i += 1; guard i < a.count, let v = Int(a[i]), v >= 0 else { print(USAGE); exit(2) }
            optPasses = v
        case "--reps":
            i += 1; guard i < a.count, let v = Int(a[i]), v >= 1, v <= 21 else {
                FileHandle.standardError.write(Data("harness: --reps wants 1...21\n".utf8)); exit(2)
            }
            optReps = v
        case "--scene":
            i += 1; guard i < a.count else { print(USAGE); exit(2) }
            optScenes.append(a[i])
        case "--out":
            i += 1; guard i < a.count else { print(USAGE); exit(2) }
            optOut = a[i]
        default:
            FileHandle.standardError.write(Data("harness: unknown argument \(arg)\n\(USAGE)\n".utf8))
            exit(2)
        }
        i += 1
    }
}
if optBuild && optNoBuild {
    FileHandle.standardError.write(Data("harness: --build and --no-build conflict\n".utf8)); exit(2)
}
let ALL_SCENES = ["basin", "rain", "cascade", "columns"]
for s in optScenes where !ALL_SCENES.contains(s) {
    FileHandle.standardError.write(Data("harness: unknown scene '\(s)' (want basin|rain|cascade|columns)\n".utf8))
    exit(2)
}
let SCENES = optQuick ? (optScenes.isEmpty ? ["basin"] : optScenes)
                      : (optScenes.isEmpty ? ALL_SCENES : optScenes)
let OUT_DIR = optOut.isEmpty ? ROOT + "/build/gpu-sim"
                             : (optOut.hasPrefix("/") ? optOut : fm.currentDirectoryPath + "/" + optOut)
let SCENE_W = 512, SCENE_H = 512
let SCENE_PASSES = optQuick ? 60 : 120
let PROG_PASSES = optQuick ? [0, 30, 120] : [0, 30, 120, 600]
let REPS = optReps

// MARK: - run sections

guard fm.fileExists(atPath: ENGINE_SRC) else {
    print("harness: engine source not found at \(ENGINE_SRC) (repo root resolved to \(ROOT))")
    exit(1)
}
guard ensureEngine(force: optBuild, noBuild: optNoBuild) else { exit(1) }
try? fm.createDirectory(atPath: OUT_DIR, withIntermediateDirectories: true)

print("gsim harness — engine build/native/gsim (CPU scalar vs Metal compute)")
print("determinism key: hash3(x, y, pass) position-seeded rolls => CPU and GPU must match bit-exactly")
print("timing: median of \(REPS) engine invocation(s) per row, min-max in parentheses (single runs are noise)")
var report = "gsim harness report\nengine: build/native/gsim (poc/gpu-sim/gsim.m)\ntimings: median of \(REPS) reps (min-max shown)\n"

// --- A. single-size matrix (engine stage-2 world: water column + lava pool
//        on a stone floor; no fire) via `gsim W H passes` ---
func singleRow(_ W: Int, _ H: Int, _ passes: Int, bl: Bool = false) -> Row {
    let label = "\(W)x\(H) p\(passes)" + (bl ? " [BL]" : "")
    var results: [SingleResult] = []
    var failNote = ""
    for rep in 1...REPS {
        let r = runEngine([String(W), String(H), String(passes)], bl: bl)
        if r.status == 0, let s = parseSingle(r.out) {
            results.append(s)
        } else {
            var note = "rep \(rep): no parseable result (exit \(r.status))"
            let e = r.err.trimmingCharacters(in: .whitespacesAndNewlines)
            if !e.isEmpty { note += "; stderr: " + e }
            if failNote.isEmpty { failNote = note }
        }
    }
    if results.isEmpty {
        return Row(label: label, note: failNote.isEmpty ? "no reps ran" : failNote)
    }
    return foldSingles(label: label, results, failNote: failNote)
}

var rowsA: [Row] = []
if let n = optSize {
    rowsA = [singleRow(n, n, optPasses ?? 60, bl: optBL)]
} else if optQuick {
    rowsA = [singleRow(256, 256, 60), singleRow(512, 512, 60)]
} else {
    rowsA = [
        singleRow(512, 512, 0),          // degenerate: no passes at all
        singleRow(512, 512, 1),          // first passes (triple-skip inactive)
        singleRow(512, 512, 3),
        singleRow(65, 129, 37),          // tiny + odd (below one 16x16 tile in x)
        singleRow(257, 193, 60),         // odd sizes: ragged tile edges / halo
        singleRow(256, 256, 60),
        singleRow(512, 512, 60),         // Noita chunk scale
        singleRow(1023, 513, 60),        // large odd x odd
        singleRow(1024, 1024, 60),
        singleRow(2048, 2048, 60),
    ]
    // Settle row: long run must come fully to rest (awake 0/0) on every rep —
    // the mass-conserving cascade + wake bits coming to sleep is an engine
    // invariant (gsim.m header). 256^2 keeps the CPU reference fast.
    var settle = singleRow(256, 256, 2000)
    settle.label += " [settle]"
    if settle.ok && settle.awake != "0/0" {
        settle.ok = false
        settle.note = (settle.note.isEmpty ? "" : settle.note + "; ")
            + "did not settle: awake \(settle.awake) after 2000 passes"
    }
    rowsA.append(settle)
    if optBL {
        rowsA.append(singleRow(512, 512, 60, bl: true)) // fire-free: BL is exact here
    }
}
for r in rowsA { checks += 1; if !r.ok { failures += 1 } }
report += printTable(title: "A. size/pass matrix (gsim W H passes; stage-2 world, no fire)",
                     rows: rowsA)

// --- B. engine sweep (opt-in; the canonical 256..2048 @60 table) ---
if optSweep {
    let sizes = [256, 512, 1024, 2048]
    var perSize: [[SingleResult]] = sizes.map { _ in [] }
    var failNotes: [String] = []
    for rep in 1...REPS {
        let r = runEngine(["sweep"])
        let parsed = parseSweep(r.out)
        if r.status == 0 && parsed.count == 4 {
            for idx in 0..<4 { perSize[idx].append(parsed[idx]) }
        } else {
            failNotes.append("rep \(rep): sweep unparseable (exit \(r.status), parsed \(parsed.count)/4 rows)")
        }
    }
    var rowsB: [Row] = []
    for idx in 0..<4 {
        let label = "\(sizes[idx])^2 p60 [sweep]"
        if perSize[idx].isEmpty {
            rowsB.append(Row(label: label, note: failNotes.first ?? "no reps parsed"))
        } else {
            var row = foldSingles(label: label, perSize[idx],
                                  failNote: failNotes.isEmpty ? "" : failNotes.joined(separator: "; "))
            row.massDrift = perSize[idx].first?.massDrift
            rowsB.append(row)
        }
    }
    for row in rowsB { checks += 1; if !row.ok { failures += 1 } }
    report += printTable(title: "B. engine sweep (gsim sweep)", rows: rowsB)
}

// --- C. scene dumps: exactness + pixel-level mass conservation + PNGs ---
// Skipped in --size ad-hoc mode (single-row only).
func dumpScene(_ scene: String, _ passes: Int, _ outPath: String, bl: Bool = false) -> Row {
    let label = "\(scene) p\(passes)" + (bl ? " [BL]" : "")
    var results: [SingleResult] = []
    var failNote = ""
    for rep in 1...REPS {
        let r = runEngine(["dump", String(SCENE_W), String(SCENE_H), String(passes), outPath, scene], bl: bl)
        if r.status == 0, let d = parseDump(r.out) {
            // Shim into SingleResult (dump has no mass-drift line; the pixel
            // check below covers mass independently).
            results.append(SingleResult(cpu: d.cpu, gpu: d.gpu, grid: d.grid, maxdiff: d.maxdiff,
                                        massDrift: nil, awake: "\(d.awake)", wake: d.wake))
        } else {
            var note = "rep \(rep): no parseable dump result (exit \(r.status))"
            let e = r.err.trimmingCharacters(in: .whitespacesAndNewlines)
            if !e.isEmpty { note += "; stderr: " + e }
            if failNote.isEmpty { failNote = note }
        }
    }
    if results.isEmpty {
        return Row(label: label, massDrift: nil, note: failNote.isEmpty ? "no reps ran" : failNote)
    }
    var row = foldSingles(label: label, results, failNote: failNote)
    row.massDrift = nil
    return row
}

func worldScene(_ scene: String, _ outPath: String) -> Bool {
    let r = runEngine(["world", String(SCENE_W), String(SCENE_H), outPath, scene])
    return r.status == 0 && fm.fileExists(atPath: outPath)
}

var progTiles: [PPM] = []
if optSize == nil {
    var rowsC: [Row] = []
    for scene in SCENES {
        let beforePPM = OUT_DIR + "/\(scene)_before.ppm"
        let afterPPM = OUT_DIR + "/\(scene)_after.ppm"
        guard worldScene(scene, beforePPM) else {
            rowsC.append(Row(label: "\(scene) world", note: "world-gen failed"))
            continue
        }
        var row = dumpScene(scene, SCENE_PASSES, afterPPM)
        // Pixel-level checks (independent of the engine's own compare).
        if let b = loadPPM(beforePPM), let a = loadPPM(afterPPM) {
            let (mok, mnote) = massPixelsOk(before: b, after: a)
            if !mok {
                row.ok = false
                row.note = (row.note.isEmpty ? "" : row.note + "; ") + "pixel mass: " + mnote
            }
        } else {
            row.ok = false
            row.note = (row.note.isEmpty ? "" : row.note + "; ") + "PPM unreadable"
        }
        rowsC.append(row)
        _ = writePNG(ppmPath: beforePPM, pngPath: OUT_DIR + "/\(scene)_before.png")
        _ = writePNG(ppmPath: afterPPM, pngPath: OUT_DIR + "/\(scene)_after.png")
    }
    // Basin progression frames (also exactness-checked) -> contact sheet.
    var progPaths: [String] = []
    for p in PROG_PASSES {
        let path = OUT_DIR + "/basin_prog_\(p).ppm"
        if p == 0 {
            if worldScene("basin", path) { progPaths.append(path) }
        } else {
            rowsC.append(dumpScene("basin", p, path))
            progPaths.append(path)
        }
    }
    // Run-to-run determinism: same dump again must be byte-identical to the
    // progression frame (which was itself just medianed over REPS dumps).
    let repPass = PROG_PASSES.contains(SCENE_PASSES) ? SCENE_PASSES : PROG_PASSES.last!
    let again = OUT_DIR + "/basin_prog_\(repPass)_repeat.ppm"
    var repRow = dumpScene("basin", repPass, again)
    repRow.label = "basin p\(repPass) repeat"
    let orig = OUT_DIR + "/basin_prog_\(repPass).ppm"
    if let d1 = try? Data(contentsOf: URL(fileURLWithPath: orig)),
       let d2 = try? Data(contentsOf: URL(fileURLWithPath: again)) {
        if d1 != d2 {
            repRow.ok = false
            repRow.note = (repRow.note.isEmpty ? "" : repRow.note + "; ")
                + "repeat dump bytes differ (GPU run-to-run nondeterminism)"
        }
        try? fm.removeItem(atPath: again)
    } else {
        repRow.ok = false
        repRow.note = (repRow.note.isEmpty ? "" : repRow.note + "; ") + "repeat dump unreadable"
    }
    rowsC.append(repRow)

    for t in progPaths {
        if let img = loadPPM(t) { progTiles.append(img) }
    }
    if progTiles.count == progPaths.count, let sheet = contactSheet(progTiles) {
        let sheetPPM = OUT_DIR + "/contact.ppm"
        if writePPM(sheetPPM, sheet) {
            _ = writePNG(ppmPath: sheetPPM, pngPath: OUT_DIR + "/contact.png")
        }
    }
    for r in rowsC { checks += 1; if !r.ok { failures += 1 } }
    report += printTable(title: "C. scene dumps (gsim dump/world; pixel mass = per-material counts before==after)",
                         rows: rowsC)
}

// --- D. branchless kernel (opt-in; known fire divergence, see header) ---
if optBL && optSize == nil {
    var rowsD: [Row] = []
    for scene in SCENES {
        rowsD.append(dumpScene(scene, SCENE_PASSES, OUT_DIR + "/\(scene)_bl.ppm", bl: true))
    }
    for row in rowsD { checks += 1; if !row.ok { failures += 1 } }
    report += printTable(title: "branchless kernel GSIM_BL=1 (exact on every scene — fire takes the liquid path, as move_of does)",
                         rows: rowsD)
}

// MARK: - summary

let passed = checks - failures
let verdict = failures == 0 ? "PASS" : "FAIL"
let contactNote: String
if optSize != nil {
    contactNote = "  (ad-hoc --size run: no dumps written; any artifacts already in this dir are from an earlier full run)\n"
} else if fm.fileExists(atPath: OUT_DIR + "/contact.png") {
    contactNote = "  contact.png   basin progression, left->right passes \(PROG_PASSES.map(String.init).joined(separator: ", "))\n"
} else {
    contactNote = "  contact sheet NOT produced (a progression dump failed — see tables)\n"
}
let summary = """

\(verdict): \(passed)/\(checks) checks passed\(failures == 0 ? "" : " (\(failures) FAILED — see tables above)")
timings are medians of \(REPS) engine invocation(s) per row (min-max shown); exactness required on every rep.
artifacts: \(OUT_DIR)/
\(contactNote)  <scene>_before.png / <scene>_after.png   (ppm alongside each)
  results.txt   this report
"""
print(summary)
report += summary
if failures == 0 && !optBL {
    print("(branchless kernel GSIM_BL=1 not tested — pass --bl; exact on all scenes since the move_of_bl fire fix)")
}
try? report.write(toFile: OUT_DIR + "/results.txt", atomically: true, encoding: .utf8)
exit(failures == 0 ? 0 : 1)
