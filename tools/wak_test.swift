import Foundation
import Darwin
import ImageIO
import CryptoKit

// wak_test.swift — offline test harness for tools/wak.swift (phase B).
// Drives build/native/noitaforge-wak against (a) the user's real data.wak,
// cross-checking docs/WAK-FORMAT.md's census (gated on the documented sha256,
// so a different game build skips the exact numbers rather than failing),
// (b) extract round-trips verified by an actual PNG decode, and (c) synthetic
// malformed waks generated here, one per parser error class. All harness scratch
// lives under build/wakcensus/verify/ (wiped at the start of each run).
//
// Usage: wak_test [<native-binary> [<repo-root>]]
// Build: xcrun swiftc tools/wak_test.swift -o build/native/wak_test
// Run:   build/native/wak_test            (from the repo root, binary built)

let fm = FileManager.default
func eprintH(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }
func dieH(_ s: String) -> Never { eprintH("wak_test: \(s)"); exit(1) }

var passCount = 0
var failCount = 0
func check(_ label: String, _ diffs: [String]) {
    if diffs.isEmpty {
        print("PASS: \(label)")
        passCount += 1
    } else {
        print("FAIL: \(label)")
        for d in diffs { print("  \(d)") }
        failCount += 1
    }
}

struct ProcResult { let code: Int32; let out: String; let err: String }

func runProc(_ exe: String, _ args: [String], env: [String: String], cwd: String) -> ProcResult {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exe)
    p.arguments = args
    p.environment = env
    p.currentDirectoryURL = URL(fileURLWithPath: cwd)
    let outPipe = Pipe(), errPipe = Pipe()
    p.standardOutput = outPipe
    p.standardError = errPipe
    do { try p.run() } catch { dieH("cannot run \(exe): \(error.localizedDescription)") }
    let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return ProcResult(code: p.terminationStatus,
                      out: String(data: outData, encoding: .utf8) ?? "",
                      err: String(data: errData, encoding: .utf8) ?? "")
}

let argv = CommandLine.arguments
let BIN = argv.count > 1 ? argv[1] : "build/native/noitaforge-wak"
let REPO = argv.count > 2 ? argv[2] : fm.currentDirectoryPath
let binAbs = BIN.hasPrefix("/") ? BIN : REPO + "/" + BIN
guard fm.isExecutableFile(atPath: binAbs) else { dieH("binary not built: \(binAbs) (run tools/build_setup_gui.sh first)") }

let SCRATCH = REPO + "/build/wakcensus/verify"
guard SCRATCH.hasSuffix("/build/wakcensus/verify") else { dieH("refusing to wipe unexpected scratch path \(SCRATCH)") }
try? fm.removeItem(atPath: SCRATCH)
do { try fm.createDirectory(atPath: SCRATCH, withIntermediateDirectories: true) }
catch { dieH("cannot create \(SCRATCH)") }

let realHome = ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()
let realWak = ProcessInfo.processInfo.environment["NOITAFORGE_WAK"]
    ?? realHome + "/Library/Application Support/noitaforge/game/data/data.wak"
let realGameDir = (realWak as NSString).deletingLastPathComponent // .../data
let realGameRoot = (realGameDir as NSString).deletingLastPathComponent // .../game

func baseEnv() -> [String: String] {
    var e = ProcessInfo.processInfo.environment
    e["NOITAFORGE_WAK"] = nil
    e["NOITAFORGE_GAME_DIR"] = realGameRoot
    return e
}

func run(_ args: [String], envOverride: [String: String] = [:]) -> ProcResult {
    var e = baseEnv()
    for (k, v) in envOverride { e[k] = v }
    return runProc(binAbs, args, env: e, cwd: REPO)
}

func runReal(_ verbArgs: [String], envOverride: [String: String] = [:]) -> ProcResult {
    run(["--wak", realWak] + verbArgs, envOverride: envOverride)
}

func linesOf(_ s: String) -> [String] {
    if s.isEmpty { return [] }
    var parts = s.components(separatedBy: "\n")
    if s.hasSuffix("\n") { parts.removeLast() }
    return parts
}

func field(_ text: String, _ prefix: String) -> String? {
    for line in linesOf(text) where line.hasPrefix(prefix) { return String(line.dropFirst(prefix.count)) }
    return nil
}

// Census gate: the exact-numbers checks apply only to the wak the census ran on.
var censusExact = false
var censusNote = ""
if let d = try? Data(contentsOf: URL(fileURLWithPath: realWak)) {
    let hex = SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined()
    censusExact = hex == "c95a0c01a55ec29267afef6bbec8a0cae0ba2b350638e2203674ed4dfb9227c3"
    censusNote = censusExact ? "census build (sha matches docs/WAK-FORMAT.md)" : "different wak build (sha \(hex.prefix(12))…); exact census numbers skipped"
} else {
    censusNote = "real wak unreadable at \(realWak)"
}
print("wak_test: binary \(binAbs)")
print("wak_test: archive \(realWak) — \(censusNote)")

// MARK: - stats + list census cross-check

do {
    var diffs: [String] = []
    let r = runReal(["stats"])
    if r.code != 0 { diffs.append("stats exit \(r.code): \(r.err)") }
    let must: [(String, String)] = censusExact ? [
        ("Entries: 14745", "entries"), ("Data bytes: 41654429", "data bytes"),
        ("Median entry: 415 bytes", "median"),
        ("Largest entry: data/biome_impl/spliced/tree_visual.png (711628 bytes)", "largest"),
        ("  .png 9030", "ext png"), ("  .xml 4325", "ext xml"), ("  .lua 1077", "ext lua"),
        ("  .plz 97", "ext plz"), ("  .bmp 6", "ext bmp"), ("  .psd 6", "ext psd"),
        ("  (none) 3", "ext none"), ("  .png~ 1", "ext png~"),
        ("  data/entities/ 3432", "dir entities"), ("  data/biome_impl/ 2232", "dir biome_impl"),
        ("  valid 9028", "png valid"), ("  fake 2", "png fake"),
        ("  fake: data/biome_impl/spliced/boss_arena/1.png", "fake 1"),
        ("  fake: data/biome_impl/spliced/boss_arena/5.png", "fake 5"),
        ("  largest: data/biome_impl/spliced/lavalake2.png 2560x2392", "largest png"),
        ("palette 17", "palette count"), ("RGBA 5688", "rgba count"), ("RGB 3321", "rgb count"),
        ("Zero-size entries: 2", "zero-size"), ("Gap anomalies: 0", "gap anomalies (Steam layout is clean)"),
    ] : []
    for (needle, what) in must where !r.out.contains(needle) {
        diffs.append("stats missing \(what) ('\(needle)')")
    }
    if !censusExact && !r.out.contains("Entries: ") { diffs.append("stats produced no Entries line") }
    check("stats census cross-check", diffs)
}

do {
    var diffs: [String] = []
    let total = runReal(["list"])
    if censusExact {
        let n = linesOf(total.out).count
        if n != 14745 { diffs.append("list lines \(n) != 14745") }
        let png = linesOf(runReal(["list", "--ext", "png"]).out).count
        if png != 9030 { diffs.append("--ext png \(png) != 9030") }
        let dotpng = linesOf(runReal(["list", "--ext", ".PNG"]).out).count
        if dotpng != 9030 { diffs.append("--ext .PNG \(dotpng) != 9030") }
        let plz = linesOf(runReal(["list", "--ext", "plz"]).out).count
        if plz != 97 { diffs.append("--ext plz \(plz) != 97 (plz entries must stay listable)") }
    }
    let m = runReal(["list", "--match", "ACIDSHOOTER"])
    let mlines = linesOf(m.out)
    if mlines.isEmpty { diffs.append("--match ACIDSHOOTER matched nothing") }
    for l in mlines where !l.lowercased().contains("acidshooter") {
        diffs.append("--match leaked a non-matching line: \(l)")
    }
    if !mlines.contains(where: { $0.hasSuffix("\tdata/enemies_gfx/acidshooter.png") }) {
        diffs.append("--match missed data/enemies_gfx/acidshooter.png")
    }
    check("list counts and --ext/--match filters", diffs)
}

// MARK: - info verdicts (magic before decode) and forgiving refs

do {
    var diffs: [String] = []
    let pal = runReal(["info", "data/enemies_gfx/goblin_bomb.png"])
    if !pal.out.contains("176x240") || !pal.out.contains("palette") || !pal.out.contains("magic verified") {
        diffs.append("palette PNG verdict wrong:\n\(pal.out)")
    }
    let fake = runReal(["info", "data/biome_impl/spliced/boss_arena/1.png"])
    if !fake.out.contains("CRLF") || !fake.out.contains("skipped") {
        diffs.append("fake PNG verdict wrong:\n\(fake.out)")
    }
    let plz = runReal(["info", "data/biome_impl/spliced/moon/0_visual.plz"])
    if !plz.out.contains("PLZ") || !plz.out.contains("skipped in image contexts") {
        diffs.append("plz verdict wrong:\n\(plz.out)")
    }
    let zero = runReal(["info", "data/scripts/empty.lua"])
    if !zero.out.contains("empty entry") { diffs.append("zero-size verdict wrong:\n\(zero.out)") }
    let ci = runReal(["info", "data/entities/animals/boss_limbs/eyeA.xml"])
    if ci.code != 0 || !ci.out.contains("Path: data/entities/animals/boss_limbs/eyea.xml") {
        diffs.append("case-insensitive eyeA -> eyea failed (exit \(ci.code)):\n\(ci.out)\(ci.err)")
    }
    let range = runReal(["info", "data/vegetation/bush_growth_$[1-8].xml"])
    if range.code != 0 || !range.out.contains("bush_growth_8.xml") || range.out.contains("Missing refs") {
        diffs.append("range ref expansion failed (exit \(range.code)):\n\(range.out)\(range.err)")
    }
    let miss = runReal(["info", "data/nope/missing.png"])
    if miss.code != 1 || !miss.err.contains("missing reference") || miss.err.contains("violated") {
        diffs.append("plain missing ref should be exit 1 listing, not a parse error (exit \(miss.code), err: \(miss.err))")
    }
    check("info magic verdicts + forgiving lookup", diffs)
}

// MARK: - usage / exit codes

do {
    var diffs: [String] = []
    let noargs = run([])
    if noargs.code != 2 || !noargs.out.contains("Commands:") { diffs.append("no-args exit \(noargs.code), want 2 + usage on stdout") }
    let unk = run(["frobnicate"])
    if unk.code != 2 || !unk.err.contains("unknown command") { diffs.append("unknown verb exit \(unk.code), want 2 + stderr") }
    let infoNoArg = runReal(["info"])
    if infoNoArg.code != 2 || !infoNoArg.err.contains("usage: wak-cli info") { diffs.append("info without path exit \(infoNoArg.code), want 2 + usage") }
    let listBad = runReal(["list", "--bogus"])
    if listBad.code != 2 { diffs.append("list --bogus exit \(listBad.code), want 2") }
    let extNoVal = runReal(["extract", "data/x.png", "--out"])
    if extNoVal.code != 2 { diffs.append("extract --out without value exit \(extNoVal.code), want 2") }
    let nowak = run(["--wak", SCRATCH + "/nope.wak", "stats"])
    if nowak.code != 1 || !nowak.err.contains("cannot read") { diffs.append("missing archive exit \(nowak.code), want 1 + cannot read") }
    check("usage text and exit codes (0/1/2 house style)", diffs)
}

// MARK: - extract: round-trip + real decode, refusals, never-overwrite

func decodeDims(_ path: String) -> (Int, Int)? {
    guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
          CGImageSourceGetCount(src) > 0,
          let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
          let w = props[kCGImagePropertyPixelWidth] as? Int,
          let h = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
    return (w, h)
}

do {
    var diffs: [String] = []
    let outDir = SCRATCH + "/out"
    // Repo-tree refusal without --force.
    let refused = runReal(["extract", "data/enemies_gfx/goblin_bomb.png", "--out", outDir])
    if refused.code != 1 || !refused.err.contains("refusing to extract") || !refused.err.contains("repo tree") {
        diffs.append("repo extract without --force: exit \(refused.code), err: \(refused.err)")
    }
    if fm.fileExists(atPath: outDir + "/data/enemies_gfx/goblin_bomb.png") {
        diffs.append("refused repo extract wrote a file anyway")
    }
    // Game-dir refusal without --force (fake game root inside scratch).
    let fakeGame = SCRATCH + "/fake-game"
    try? fm.createDirectory(atPath: fakeGame, withIntermediateDirectories: true)
    let grefused = runReal(["extract", "data/enemies_gfx/goblin_bomb.png", "--out", fakeGame + "/zz"],
                           envOverride: ["NOITAFORGE_GAME_DIR": fakeGame])
    if grefused.code != 1 || !grefused.err.contains("game directory") {
        diffs.append("game-dir extract without --force: exit \(grefused.code), err: \(grefused.err)")
    }
    // Successful forced extracts.
    let samples: [(String, Int?)] = [
        ("data/enemies_gfx/goblin_bomb.png", 2190),          // palette PNG
        ("data/biome_impl/spliced/lavalake2.png", 84672),    // largest sheet
        ("data/enemies_gfx/acidshooter.png", 703),           // ordinary sprite
        ("data/biome_impl/spliced/boss_arena/1.png", 2),     // fake PNG (CRLF)
    ]
    for (path, wantSize) in samples {
        let r = runReal(["extract", path, "--out", outDir, "--force"])
        if r.code != 0 { diffs.append("extract \(path) exit \(r.code): \(r.err)"); continue }
        let dest = outDir + "/" + path
        guard let attrs = try? fm.attributesOfItem(atPath: dest),
              let sz = attrs[.size] as? Int else { diffs.append("extracted file missing: \(dest)"); continue }
        if let wantSize = wantSize, sz != wantSize { diffs.append("\(path) extracted size \(sz) != \(wantSize)") }
    }
    // Real decodes.
    if let d = decodeDims(outDir + "/data/enemies_gfx/goblin_bomb.png"), d == (176, 240) {} else {
        diffs.append("goblin_bomb.png did not decode to 176x240")
    }
    if let d = decodeDims(outDir + "/data/biome_impl/spliced/lavalake2.png"), d == (2560, 2392) {} else {
        diffs.append("lavalake2.png did not decode to 2560x2392")
    }
    if decodeDims(outDir + "/data/enemies_gfx/acidshooter.png") == nil {
        diffs.append("acidshooter.png did not decode")
    }
    let fakeDest = outDir + "/data/biome_impl/spliced/boss_arena/1.png"
    let fakeBytes = (try? Data(contentsOf: URL(fileURLWithPath: fakeDest))) ?? Data()
    if [UInt8](fakeBytes) != [0x0D, 0x0A] { diffs.append("fake PNG bytes are not the 2-byte CRLF placeholder") }
    if decodeDims(fakeDest) != nil { diffs.append("fake PNG unexpectedly decoded") }
    // Never overwrite, even with --force.
    let again = runReal(["extract", "data/enemies_gfx/goblin_bomb.png", "--out", outDir, "--force"])
    if again.code != 1 || !again.err.contains("already exists") {
        diffs.append("overwrite attempt: exit \(again.code), err: \(again.err)")
    }
    // Default out dir (fake HOME inside scratch; real game dir pinned via env).
    let fakeHome = SCRATCH + "/home"
    let def = runReal(["extract", "data/enemies_gfx/acidshooter.png"],
                      envOverride: ["HOME": fakeHome, "NOITAFORGE_GAME_DIR": realGameRoot])
    if def.code != 1 || !def.err.contains("repo tree") {
        diffs.append("default-out under a repo HOME should refuse without --force: exit \(def.code), err: \(def.err)")
    }
    let defForced = runReal(["extract", "data/enemies_gfx/acidshooter.png", "--force"],
                            envOverride: ["HOME": fakeHome, "NOITAFORGE_GAME_DIR": realGameRoot])
    let defDest = fakeHome + "/Library/Application Support/noitaforge/wak-extract/data/enemies_gfx/acidshooter.png"
    if defForced.code != 0 || !fm.fileExists(atPath: defDest) {
        diffs.append("default-out extract failed (exit \(defForced.code), err: \(defForced.err)); want \(defDest)")
    }
    check("extract round-trip (decode-verified) + refusals + no-overwrite", diffs)
}

// MARK: - synthetic waks: one good, one per malformed class

func u32leBytes(_ v: UInt32) -> [UInt8] {
    [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)]
}

func buildWak(entries: [(name: String, data: [UInt8])], gapAfterFirst: Int = 1) -> [UInt8] {
    var table: [UInt8] = []
    var body: [UInt8] = []
    var cursor = 16
    for e in entries { cursor += 12 + e.name.utf8.count }
    var offset = cursor
    for (idx, e) in entries.enumerated() {
        table += u32leBytes(UInt32(offset)) + u32leBytes(UInt32(e.data.count)) + u32leBytes(UInt32(e.name.utf8.count))
        table += [UInt8](e.name.utf8)
        body += e.data
        let gap = idx == 0 ? gapAfterFirst : 1
        body += [UInt8](repeating: 0, count: gap)
        offset += e.data.count + gap
    }
    return u32leBytes(0) + u32leBytes(UInt32(entries.count)) + u32leBytes(UInt32(cursor)) + u32leBytes(0) + table + body
}

func putU32(_ bytes: inout [UInt8], at: Int, _ v: UInt32) {
    let b = u32leBytes(v)
    for i in 0..<4 { bytes[at + i] = b[i] }
}

func writeWak(_ name: String, _ bytes: [UInt8]) -> String {
    let p = SCRATCH + "/synthetic/" + name
    try? fm.createDirectory(atPath: (p as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    do { try Data(bytes).write(to: URL(fileURLWithPath: p)) } catch { dieH("cannot write synthetic wak \(p)") }
    return p
}

let good = [("data/a.txt", [UInt8]("hello".utf8)), ("data/b.txt", [UInt8]("world!".utf8))]

do {
    var diffs: [String] = []
    let p = writeWak("good.wak", buildWak(entries: good))
    let s = run(["--wak", p, "stats"])
    if s.code != 0 || !s.out.contains("Entries: 2") { diffs.append("synthetic good wak stats failed (exit \(s.code)):\n\(s.out)\(s.err)") }
    let ex = run(["--wak", p, "extract", "data/a.txt", "--out", SCRATCH + "/synthetic-out", "--force"])
    let got = (try? String(contentsOfFile: SCRATCH + "/synthetic-out/data/a.txt", encoding: .utf8)) ?? "<missing>"
    if ex.code != 0 || got != "hello" { diffs.append("synthetic extract failed (exit \(ex.code)): \(ex.err), contents '\(got)'") }
    // A range ref whose expansions all miss lists them and exits 1 (no parse error).
    let rng2 = run(["--wak", p, "info", "data/$[1-3]"])
    if rng2.code != 1 || !rng2.err.contains("not found") {
        diffs.append("all-missing range ref: exit \(rng2.code), err: \(rng2.err)")
    }
    check("synthetic good wak parse/stats/extract", diffs)
}

do {
    var diffs: [String] = []
    func expectError(_ label: String, _ path: String, tag: String, naming: String? = nil) {
        let r = run(["--wak", path, "stats"])
        if r.code != 1 { diffs.append("\(label): exit \(r.code), want 1 (\(r.err))"); return }
        if !r.err.contains(tag) { diffs.append("\(label): stderr lacks \(tag): \(r.err)") }
        if let naming = naming, !r.err.contains(naming) { diffs.append("\(label): stderr does not name '\(naming)': \(r.err)") }
    }

    var b1 = buildWak(entries: good); putU32(&b1, at: 0, 7)
    expectError("bad header word", writeWak("bad-header.wak", b1), tag: "I1")

    var b2 = buildWak(entries: good); putU32(&b2, at: 8, UInt32(b2.count + 100))
    expectError("table_end out of bounds", writeWak("table-end.wak", b2), tag: "I3")

    var b3 = buildWak(entries: good)
    let e1OffField = 16 + 12 + good[0].0.utf8.count // entry #2 offset field
    let e0Off = 16 + (12 + good[0].0.utf8.count) + (12 + good[1].0.utf8.count)
    putU32(&b3, at: e1OffField, UInt32(e0Off + 1)) // inside entry #1's data
    expectError("overlapping entries", writeWak("overlap.wak", b3), tag: "I11", naming: "data/b.txt")

    expectError("name with ..", writeWak("dotdot.wak", buildWak(entries: [("data/../evil.txt", [1, 2, 3])])),
              tag: "I7", naming: "data/../evil.txt")

    expectError("duplicate names", writeWak("dup.wak", buildWak(entries: [("data/a.txt", [1]), ("data/a.txt", [2])])),
              tag: "I12", naming: "data/a.txt")

    var b6 = buildWak(entries: good)
    putU32(&b6, at: 16 + 4, UInt32(10_000)) // entry #1 declared size runs past EOF
    expectError("truncated data", writeWak("truncated.wak", b6), tag: "I9", naming: "data/a.txt")

    // Bonus (owner gap-anomaly policy): the census layout fact (single NUL
    // separators, I14) is warning-level now — a 2-byte gap parses fine, warns
    // on stderr naming the entry, and is counted in stats.
    let gapWak = writeWak("gap.wak", buildWak(entries: good, gapAfterFirst: 2))
    let gapRun = run(["--wak", gapWak, "stats"])
    if gapRun.code != 0 { diffs.append("gap-anomaly wak: exit \(gapRun.code), want 0 (\(gapRun.err))") }
    if !gapRun.err.contains("I14") || !gapRun.err.contains("data/b.txt") {
        diffs.append("gap-anomaly wak: stderr lacks I14 warning naming data/b.txt: \(gapRun.err)")
    }
    if !gapRun.out.contains("Gap anomalies: 1") {
        diffs.append("gap-anomaly wak: stats lacks 'Gap anomalies: 1':\n\(gapRun.out)")
    }

    // Extract must refuse to write back into the archive itself: an archive
    // named demo.wak holding one entry also named demo.wak, --out its parent.
    let selfPath = SCRATCH + "/synthetic/demo.wak"
    _ = writeWak("demo.wak", buildWak(entries: [("demo.wak", [9, 9, 9])]))
    let selfRef = run(["--wak", selfPath, "extract", "demo.wak", "--out", SCRATCH + "/synthetic", "--force"])
    if selfRef.code != 1 || !selfRef.err.contains("archive itself") {
        diffs.append("archive-self extract: exit \(selfRef.code), err: \(selfRef.err)")
    }
    check("synthetic malformed waks (named hard errors)", diffs)
}

print("wak_test: \(passCount) passed, \(failCount) failed (scratch: \(SCRATCH))")
exit(failCount == 0 ? 0 : 1)
