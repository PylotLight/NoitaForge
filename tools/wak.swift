import Foundation
import Darwin

// wak.swift — read-only .wak archive workbench (phase B, docs/WAK-FORMAT.md):
// strict parser (invariants I1-I13 hard-fail; the census's verified NUL
// layout, I14/I15, is warning-level per the owner's gap-anomaly policy in
// docs/WAK-FORMAT.md) and the list/info/extract/stats verbs. Single-file
// top-level script like mod.swift; built with no -O by build_setup_gui.sh.
//
// The archive defaults to <game dir>/data/data.wak, resolved like mod.swift
// ($NOITAFORGE_WAK wins, then $NOITAFORGE_GAME_DIR / $NOITA_DIR / the recorded
// wizard file / the default game dir). --wak <file> overrides everything.
// Nothing here ever writes into the game install: extract refuses the game
// dir and the repo tree without --force, never overwrites an existing file,
// and never writes back into the archive itself.

let fm = FileManager.default

func eprint(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }
func die(_ s: String, _ code: Int32 = 1) -> Never { eprint(s); exit(code) }

// MARK: - usage

let USAGE_LINES: [String] = [
    "Read-only .wak archive workbench: list, inspect, extract and summarise entries",
    "in the game's data.wak without ever writing into the game install.",
    "",
    "The archive is $NOITAFORGE_WAK if set, else <game dir>/data/data.wak (game dir from",
    "$NOITAFORGE_GAME_DIR / $NOITA_DIR / the recorded wizard file / the default under",
    "~/Library/Application Support/noitaforge/game). --wak <file> overrides all of it.",
    "",
    "  noitaforge-wak [--wak <file>] <command> [args]",
    "",
    "Commands:",
    "  list [--ext <ext>] [--match <substr>]  entries as \"<size>\\t<path>\", in archive",
    "                                          order; --ext takes png or .png (exact",
    "                                          extension); --match is a case-insensitive",
    "                                          substring of the path",
    "  info <path>                             one entry: offset, size, kind. Extensions",
    "                                          lie, so the kind is decided by magic bytes",
    "                                          (PNG signature + IHDR), not the name (.plz,",
    "                                          .psd and .bmp are reported as skipped in",
    "                                          image contexts). Lookup is forgiving:",
    "                                          case-insensitive fallback, and $[a-b] range",
    "                                          refs expand (missing refs are listed)",
    "  extract <path> [--out <dir>] [--force]  write one entry's bytes under <dir>",
    "                                          (default ~/Library/Application Support/",
    "                                          noitaforge/wak-extract). Refuses the game",
    "                                          dir and the repo tree without --force,",
    "                                          never overwrites an existing file, and",
    "                                          never writes back into the archive",
    "  stats                                   counts, sizes, extensions, directories,",
    "                                          largest entry and PNG validity summary",
    "",
    "Exit codes: 0 ok, 1 runtime error (parse break, not found, refused extract),",
    "2 usage error.",
]

func usage() -> Never {
    FileHandle.standardOutput.write(Data((USAGE_LINES.joined(separator: "\n") + "\n").utf8))
    exit(2)
}

func usageDie(_ s: String) -> Never { eprint(s); exit(2) }

// MARK: - env resolution (the mod.swift slice; relative values are cwd-relative)

func nonEmpty(_ s: String?) -> String? {
    guard let s = s, !s.isEmpty else { return nil }
    return s
}

let processEnv = ProcessInfo.processInfo.environment
let homeDir: String = nonEmpty(processEnv["HOME"]) ?? NSHomeDirectory()
let cwdPath = fm.currentDirectoryPath

func recordedGameDir() -> String {
    let p = homeDir + "/Library/Application Support/noitaforge/noita"
    guard let s = try? String(contentsOfFile: p, encoding: .utf8) else { return "" }
    var r = ""
    for sc in s.unicodeScalars where sc != "\r" && sc != "\n" { r.unicodeScalars.append(sc) }
    return r
}

func rebaseIfRelative(_ p: String) -> String { p.hasPrefix("/") ? p : cwdPath + "/" + p }

var gameDirValue = nonEmpty(processEnv["NOITAFORGE_GAME_DIR"]) ?? nonEmpty(processEnv["NOITA_DIR"]) ?? recordedGameDir()
if gameDirValue.isEmpty { gameDirValue = homeDir + "/Library/Application Support/noitaforge/game" }
let GAME_DIR = rebaseIfRelative(gameDirValue)
let defaultExtractDir = homeDir + "/Library/Application Support/noitaforge/wak-extract"

// MARK: - argv: pull --wak out wherever it appears, first other arg is the verb

var wakOverride: String? = nil
var rest: [String] = []
do {
    var i = 1
    let argv = CommandLine.arguments
    while i < argv.count {
        let a = argv[i]
        if a == "--wak" {
            guard i + 1 < argv.count, !argv[i + 1].isEmpty else {
                usageDie("usage: noitaforge-wak [--wak <file>] <command> [args]")
            }
            wakOverride = argv[i + 1]
            i += 2
        } else if a.hasPrefix("--wak=") {
            let v = String(a.dropFirst("--wak=".count))
            guard !v.isEmpty else { usageDie("usage: noitaforge-wak [--wak <file>] <command> [args]") }
            wakOverride = v
            i += 1
        } else {
            rest.append(a)
            i += 1
        }
    }
}
let WAK_PATH = rebaseIfRelative(wakOverride ?? nonEmpty(processEnv["NOITAFORGE_WAK"]) ?? GAME_DIR + "/data/data.wak")
let verb = rest.first ?? ""
let verbArgs: [String] = rest.count > 1 ? Array(rest[1...]) : []

// MARK: - parser (strict bounds, hard error naming the offending entry)

let MAX_COUNT = 1_000_000
let MAX_NAME_LEN = 4_096
let MAX_PNG_DIM = 16_384
let MAX_PNG_PIXELS: Int64 = 64_000_000

struct WakEntry {
    let index: Int
    let name: String
    let offset: Int
    let size: Int
}

struct WakArchive {
    let path: String
    let bytes: [UInt8]
    let tableEnd: Int
    let entries: [WakEntry]
    let byName: [String: WakEntry]
    let byLowerName: [String: [WakEntry]]
    let gapAnomalies: [String] // I14/I15 deviations: loud warnings, never failures
}

func invariantDie(_ tag: String, _ entryDesc: String, _ msg: String) -> Never {
    die("wak-cli: \(WAK_PATH): \(tag) violated at \(entryDesc): \(msg)")
}

func parseWak() -> WakArchive {
    let data: Data
    do { data = try Data(contentsOf: URL(fileURLWithPath: WAK_PATH), options: [.mappedIfSafe]) }
    catch { die("wak-cli: cannot read \(WAK_PATH) (set --wak or $NOITAFORGE_WAK)") }
    let b = [UInt8](data)
    let fileSize = b.count

    func u32le(_ at: Int) -> UInt32 {
        UInt32(b[at]) | UInt32(b[at + 1]) << 8 | UInt32(b[at + 2]) << 16 | UInt32(b[at + 3]) << 24
    }

    guard fileSize >= 16 else {
        invariantDie("I3", "header", "file is \(fileSize) bytes, smaller than the 16-byte header")
    }
    let word0 = u32le(0), count32 = u32le(4), tableEnd32 = u32le(8), word3 = u32le(12)
    if word0 != 0 || word3 != 0 { // I1
        invariantDie("I1", "header", "header words 0 and 3 must be 0, found \(word0) and \(word3)")
    }
    guard count32 >= 1, count32 <= UInt32(MAX_COUNT) else { // I2
        invariantDie("I2", "header", "count \(count32) outside 1...\(MAX_COUNT)")
    }
    guard tableEnd32 >= 16, Int(tableEnd32) <= fileSize else { // I3
        invariantDie("I3", "header", "table_end \(tableEnd32) outside 16...\(fileSize)")
    }
    let count = Int(count32)
    let tableEnd = Int(tableEnd32)

    var entries: [WakEntry] = []
    entries.reserveCapacity(count)
    var gapAnomalies: [String] = []
    func gapWarn(_ msg: String) { // warning-level only: visible on stderr, counted in stats
        gapAnomalies.append(msg)
        eprint("wak-cli: \(WAK_PATH): warning: \(msg)")
    }
    var byName: [String: WakEntry] = [:]
    var seen: Set<String> = []
    var pos = 16
    var prevOffset = -1
    var prevEnd = -1
    var prevName = ""
    for i in 0..<count {
        let desc = "entry #\(i)"
        guard pos + 12 <= tableEnd else { // I4
            invariantDie("I4", desc, "12-byte entry header at \(pos) does not fit before table_end \(tableEnd)")
        }
        let offset = Int(u32le(pos)), size = Int(u32le(pos + 4)), nameLen = Int(u32le(pos + 8))
        guard nameLen >= 1, nameLen <= MAX_NAME_LEN else { // I5
            invariantDie("I5", desc, "name length \(nameLen) outside 1...\(MAX_NAME_LEN)")
        }
        guard pos + 12 + nameLen <= tableEnd else { // I4
            invariantDie("I4", desc, "name of \(nameLen) bytes at \(pos + 12) crosses table_end \(tableEnd)")
        }
        let rawName = Array(b[(pos + 12)..<(pos + 12 + nameLen)])
        // I6: printable ASCII (0x20...0x7E), no NUL, no backslash.
        for byte in rawName {
            guard byte >= 0x20, byte <= 0x7E, byte != 0x5C else {
                let hex = rawName.map { String(format: "%02x", $0) }.joined()
                invariantDie("I6", desc, "name is not printable ASCII without NUL/backslash (hex \(hex))")
            }
        }
        let name = String(decoding: rawName, as: UTF8.self)
        let named = "entry '\(name)' (#\(i))"
        // I7: no empty components (covers leading/trailing/double '/'), no . or ..
        for comp in name.split(separator: "/", omittingEmptySubsequences: false) {
            guard !comp.isEmpty, comp != ".", comp != ".." else {
                invariantDie("I7", named, "name has an empty, '.' or '..' path component")
            }
        }
        guard !seen.contains(name) else { // I12
            invariantDie("I12", named, "duplicate entry name")
        }
        seen.insert(name)
        guard offset >= tableEnd else { // I8
            invariantDie("I8", named, "data offset \(offset) is under the table (table_end \(tableEnd))")
        }
        guard offset <= fileSize, size <= fileSize - offset else { // I9
            invariantDie("I9", named, "offset \(offset) + size \(size) exceeds file size \(fileSize) (truncated data?)")
        }
        guard offset >= prevOffset else { // I10
            invariantDie("I10", named, "offset \(offset) goes backwards (previous entry '\(prevName)' at \(prevOffset))")
        }
        if i > 0 {
            guard offset >= prevEnd else { // I11
                invariantDie("I11", named, "data overlaps previous entry '\(prevName)' (ends at \(prevEnd))")
            }
            // I14 (census layout fact, beyond I1-I13): exactly one NUL separator
            // byte. Warning-level (owner gap-anomaly policy): padding drift must
            // not block a usable archive, but stays loud and counted.
            if offset - prevEnd != 1 || prevEnd >= fileSize || b[prevEnd] != 0 {
                let start = prevEnd < fileSize ? (b[prevEnd] == 0 ? "NUL" : "non-NUL") : "EOF"
                gapWarn("I14 gap anomaly at entry '\(name)': expected exactly one NUL separator after '\(prevName)' at \(prevEnd), found a \(offset - prevEnd)-byte gap starting \(start)")
            }
        }
        let e = WakEntry(index: i, name: name, offset: offset, size: size)
        entries.append(e)
        byName[name] = e
        prevOffset = offset
        prevEnd = offset + size
        prevName = name
        pos += 12 + nameLen
    }
    guard pos == tableEnd else { // I13
        invariantDie("I13", "entry table", "consumption ends at \(pos), table_end is \(tableEnd)")
    }
    // I15 (census layout fact): one trailing NUL at EOF. Warning-level, as I14.
    if fileSize - prevEnd != 1 || prevEnd >= fileSize || b[prevEnd] != 0 {
        gapWarn("I15 gap anomaly at entry '\(prevName)': expected exactly one trailing NUL after the last entry (ends \(prevEnd), file size \(fileSize))")
    }
    var byLower: [String: [WakEntry]] = [:]
    for e in entries { byLower[e.name.lowercased(), default: []].append(e) }
    return WakArchive(path: WAK_PATH, bytes: b, tableEnd: tableEnd, entries: entries, byName: byName, byLowerName: byLower, gapAnomalies: gapAnomalies)
}

// MARK: - entry helpers (magic before decode; extensions lie)

func entryExtension(_ e: WakEntry) -> String {
    let base = e.name.split(separator: "/").last.map(String.init) ?? e.name
    guard let dot = base.lastIndex(of: "."), dot != base.startIndex else { return "" }
    return String(base[base.index(after: dot)...])
}

func entryBytes(_ a: WakArchive, _ e: WakEntry) -> ArraySlice<UInt8> {
    a.bytes[e.offset..<(e.offset + e.size)]
}

let PNG_MAGIC: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

struct PngInfo { let width: Int, height: Int, bitDepth: Int, colorType: Int }

func pngColorName(_ t: Int) -> String {
    switch t { case 0: return "gray"; case 2: return "RGB"; case 3: return "palette"; case 4: return "gray+alpha"; case 6: return "RGBA"; default: return "unknown(\(t))" }
}

// Returns (info, nil) for a decodable-bytes PNG, or (nil, reason) otherwise.
// The decode-dimension cap is applied here, before any decoder sees the bytes.
func pngProbe(_ a: WakArchive, _ e: WakEntry) -> (PngInfo?, String?) {
    let d = entryBytes(a, e)
    guard d.count >= PNG_MAGIC.count, Array(d.prefix(8)) == PNG_MAGIC else {
        if Array(d) == [0x0D, 0x0A] { return (nil, "magic mismatch: 2-byte CRLF placeholder, not a PNG") }
        let hex = d.prefix(8).map { String(format: "%02x", $0) }.joined(separator: " ")
        return (nil, "magic mismatch (first bytes \(hex)), not a PNG")
    }
    guard d.count >= 29 else { return (nil, "PNG signature present but truncated before IHDR") }
    func be32(_ at: Int) -> Int { (Int(d[d.startIndex + at]) << 24) | (Int(d[d.startIndex + at + 1]) << 16) | (Int(d[d.startIndex + at + 2]) << 8) | Int(d[d.startIndex + at + 3]) }
    guard be32(8) == 13, String(decoding: d[d.startIndex + 12..<d.startIndex + 16], as: UTF8.self) == "IHDR" else {
        return (nil, "first chunk is not a 13-byte IHDR")
    }
    let w = be32(16), h = be32(20)
    let pixels = Int64(w) * Int64(h)
    guard w >= 1, h >= 1, w <= MAX_PNG_DIM, h <= MAX_PNG_DIM, pixels <= MAX_PNG_PIXELS else {
        return (nil, "dimensions \(w)x\(h) exceed the decode cap (\(MAX_PNG_DIM) per side, \(MAX_PNG_PIXELS) pixels); decode skipped")
    }
    return (PngInfo(width: w, height: h, bitDepth: Int(d[d.startIndex + 24]), colorType: Int(d[d.startIndex + 25])), nil)
}

func kindLine(_ a: WakArchive, _ e: WakEntry) -> String {
    if e.size == 0 { return "empty entry (0 bytes); nothing to decode" }
    let ext = entryExtension(e)
    let hex4 = entryBytes(a, e).prefix(4).map { String(format: "%02x", $0) }.joined(separator: " ")
    switch ext {
    case "png":
        let (info, reason) = pngProbe(a, e)
        if let info = info {
            return "PNG image (magic verified, \(info.width)x\(info.height), \(info.bitDepth)-bit \(pngColorName(info.colorType)))"
        }
        return "PNG by extension only: \(reason ?? "undecodable"); skipped in image contexts"
    case "plz":
        return "PLZ image (unsupported encoding; skipped in image contexts; magic \(hex4))"
    case "psd":
        return "PSD image (unsupported encoding; skipped in image contexts; magic \(hex4))"
    case "bmp":
        return "BMP image (skipped in image contexts; magic \(hex4))"
    case "":
        return "data (no extension; magic \(hex4))"
    default:
        return "data (.\(ext); magic \(hex4))"
    }
}

func printInfo(_ a: WakArchive, _ e: WakEntry, requested: String?) {
    print("Path: \(e.name)")
    if let requested = requested, requested != e.name {
        print("Requested: \(requested) (resolved case-insensitively)")
    }
    print("Offset: \(e.offset)")
    print("Size: \(e.size) bytes")
    let ext = entryExtension(e)
    print("Extension: \(ext.isEmpty ? "(none)" : "." + ext)")
    print("Kind: \(kindLine(a, e))")
}

// MARK: - forgiving reference lookup (missing refs are listed, never a parse failure)

struct RangeRef { let prefix: String, suffix: String, lo: Int, hi: Int }

func parseRangeRef(_ s: String) -> RangeRef? {
    guard let open = s.range(of: "$[") else { return nil }
    guard let closeRange = s.range(of: "]", range: open.upperBound..<s.endIndex),
          let dash = s.range(of: "-", range: open.upperBound..<closeRange.lowerBound) else { return nil }
    guard let lo = Int(s[open.upperBound..<dash.lowerBound]),
          let hiV = Int(s[s.index(after: dash.lowerBound)..<closeRange.lowerBound]),
          lo <= hiV, hiV - lo <= 10_000 else { return nil }
    return RangeRef(prefix: String(s[..<open.lowerBound]),
                    suffix: String(s[closeRange.upperBound...]),
                    lo: lo, hi: hiV)
}

// Exact, then unique case-insensitive. Returns (entry, requestedWasDifferent) or nil.
func lookupSingle(_ a: WakArchive, _ requested: String) -> WakEntry? {
    if let e = a.byName[requested] { return e }
    let ci = a.byLowerName[requested.lowercased()] ?? []
    return ci.count == 1 ? ci[0] : nil
}

func ambiguousCI(_ a: WakArchive, _ requested: String) -> [WakEntry] {
    a.byName[requested] == nil ? (a.byLowerName[requested.lowercased()] ?? []) : []
}

// MARK: - verbs

func cmdList(_ a: WakArchive, _ args: [String]) {
    var extFilter: String? = nil
    var matchFilter: String? = nil
    var i = 0
    while i < args.count {
        let arg = args[i]
        func value(_ inline: String?) -> String {
            if let inline = inline { return inline }
            guard i + 1 < args.count else { usageDie("usage: wak-cli list [--ext <ext>] [--match <substr>]") }
            i += 1
            return args[i]
        }
        if arg == "--ext" { extFilter = value(nil) }
        else if arg.hasPrefix("--ext=") { extFilter = value(String(arg.dropFirst("--ext=".count))) }
        else if arg == "--match" { matchFilter = value(nil) }
        else if arg.hasPrefix("--match=") { matchFilter = value(String(arg.dropFirst("--match=".count))) }
        else { usageDie("usage: wak-cli list [--ext <ext>] [--match <substr>]") }
        i += 1
    }
    var extNorm: String? = extFilter.map { $0.hasPrefix(".") ? String($0.dropFirst()).lowercased() : $0.lowercased() }
    if let e = extNorm, e.isEmpty { extNorm = "" }
    let matchLower = matchFilter?.lowercased()
    for e in a.entries {
        if let extNorm = extNorm, entryExtension(e) != extNorm { continue }
        if let m = matchLower, !e.name.lowercased().contains(m) { continue }
        print("\(e.size)\t\(e.name)")
    }
}

func cmdInfo(_ a: WakArchive, _ args: [String]) {
    guard args.count == 1, !args[0].isEmpty else { usageDie("usage: wak-cli info <path>") }
    let requested = args[0]
    if let e = a.byName[requested] {
        printInfo(a, e, requested: nil)
        return
    }
    if let range = parseRangeRef(requested) {
        var found: [(WakEntry, String)] = []
        var missing: [String] = []
        for n in range.lo...range.hi {
            let cand = range.prefix + String(n) + range.suffix
            if let e = lookupSingle(a, cand) { found.append((e, cand)) } else { missing.append(cand) }
        }
        for (e, cand) in found {
            printInfo(a, e, requested: cand)
            print("")
        }
        if !missing.isEmpty {
            print("Missing refs (\(missing.count)):")
            for m in missing { print("  \(m)") }
        }
        if found.isEmpty { die("wak-cli: not found: \(requested) (range ref resolved to nothing; missing refs listed above)") }
        return
    }
    let ci = ambiguousCI(a, requested)
    if ci.count == 1 {
        printInfo(a, ci[0], requested: requested)
        return
    }
    if ci.count > 1 {
        eprint("wak-cli: ambiguous reference: \(requested) matches \(ci.count) entries case-insensitively:")
        for e in ci { eprint("  \(e.name)") }
        exit(1)
    }
    die("wak-cli: not found: \(requested) (missing reference; no case-insensitive match)")
}

func resolvedPath(_ p: String) -> String {
    let abs = rebaseIfRelative(p)
    let std = (abs as NSString).standardizingPath
    return (std as NSString).resolvingSymlinksInPath
}

func isUnder(_ path: String, _ root: String) -> Bool {
    path == root || path.hasPrefix(root + "/")
}

func repoRoot(upFrom path: String) -> String? {
    var cur = resolvedPath(path)
    while true {
        if fm.fileExists(atPath: cur + "/.git") { return cur }
        let parent = (cur as NSString).deletingLastPathComponent
        if parent == cur { return nil }
        cur = parent
    }
}

func cmdExtract(_ a: WakArchive, _ args: [String]) {
    var outDir: String? = nil
    var force = false
    var positional: [String] = []
    var i = 0
    while i < args.count {
        let arg = args[i]
        if arg == "--force" { force = true }
        else if arg == "--out" {
            guard i + 1 < args.count else { usageDie("usage: wak-cli extract <path> [--out <dir>] [--force]") }
            i += 1
            outDir = args[i]
        } else if arg.hasPrefix("--out=") { outDir = String(arg.dropFirst("--out=".count)) }
        else if arg.hasPrefix("--") { usageDie("usage: wak-cli extract <path> [--out <dir>] [--force]") }
        else { positional.append(arg) }
        i += 1
    }
    guard positional.count == 1, !positional[0].isEmpty else {
        usageDie("usage: wak-cli extract <path> [--out <dir>] [--force]")
    }
    let requested = positional[0]

    // Single-entry resolution: exact, else unique case-insensitive. A range
    // ref extracts only when it resolves to exactly one entry.
    var entry: WakEntry? = a.byName[requested]
    var viaCI = false
    if entry == nil, let range = parseRangeRef(requested) {
        var found: [WakEntry] = []
        var missing: [String] = []
        for n in range.lo...range.hi {
            let cand = range.prefix + String(n) + range.suffix
            if let e = lookupSingle(a, cand) { found.append(e) } else { missing.append(cand) }
        }
        guard found.count == 1 else {
            eprint("wak-cli: range ref \(requested) resolves to \(found.count) entries (extract takes a single path):")
            for e in found { eprint("  \(e.name)") }
            if !missing.isEmpty { eprint("  missing: \(missing.joined(separator: ", "))") }
            exit(1)
        }
        entry = found[0]
    } else if entry == nil {
        let ci = ambiguousCI(a, requested)
        if ci.count > 1 {
            eprint("wak-cli: ambiguous reference: \(requested) matches \(ci.count) entries case-insensitively:")
            for e in ci { eprint("  \(e.name)") }
            exit(1)
        }
        entry = ci.first
        viaCI = entry != nil
    }
    guard let e = entry else {
        die("wak-cli: not found: \(requested) (missing reference; no case-insensitive match)")
    }

    // Path safety, defense in depth (the parser already enforced I6/I7).
    for comp in e.name.split(separator: "/", omittingEmptySubsequences: false) {
        guard !comp.isEmpty, comp != ".", comp != "..", !comp.contains("\\") else {
            die("wak-cli: refusing to extract entry with unsafe name: \(e.name)")
        }
    }

    let out = resolvedPath(outDir ?? defaultExtractDir)
    if !force {
        let archiveDir = (resolvedPath(a.path) as NSString).deletingLastPathComponent
        var reasons: [String] = []
        if isUnder(out, resolvedPath(GAME_DIR)) { reasons.append("the game directory \(GAME_DIR)") }
        if isUnder(out, archiveDir) { reasons.append("the archive's directory \(archiveDir)") }
        if let repo = repoRoot(upFrom: cwdPath), isUnder(out, repo) { reasons.append("the repo tree \(repo)") }
        if let repo = repoRoot(upFrom: out), isUnder(out, repo), !reasons.contains("the repo tree \(repo)") { reasons.append("the repo tree \(repo)") }
        if !reasons.isEmpty {
            die("wak-cli: refusing to extract into \(reasons.joined(separator: " and ")) without --force (out: \(out))")
        }
    }
    let dest = out + "/" + e.name
    guard isUnder(dest, out) else { die("wak-cli: refusing to extract outside the output dir: \(dest)") }
    if dest == resolvedPath(a.path) {
        die("wak-cli: refusing to write back into the archive itself: \(dest)")
    }
    if fm.fileExists(atPath: dest) {
        die("wak-cli: destination already exists: \(dest) (refusing to overwrite)")
    }
    let parent = (dest as NSString).deletingLastPathComponent
    do { try fm.createDirectory(atPath: parent, withIntermediateDirectories: true) }
    catch { die("wak-cli: cannot create \(parent)") }
    do {
        try Data(entryBytes(a, e)).write(to: URL(fileURLWithPath: dest), options: [.withoutOverwriting])
    } catch {
        die("wak-cli: cannot write \(dest) (already exists or unwritable)")
    }
    if viaCI {
        print("Resolved (case-insensitively): \(requested) -> \(e.name)")
    }
    print("Extracted: \(e.name) -> \(dest) (\(e.size) bytes)")
}

func cmdStats(_ a: WakArchive) {
    let totalBytes = a.entries.reduce(0) { $0 + $1.size }
    let sortedSizes = a.entries.map { $0.size }.sorted()
    let median: Double = {
        guard !sortedSizes.isEmpty else { return 0 }
        let mid = sortedSizes.count / 2
        return sortedSizes.count % 2 == 1 ? Double(sortedSizes[mid]) : Double(sortedSizes[mid - 1] + sortedSizes[mid]) / 2
    }()
    func fmtNum(_ v: Double) -> String {
        v == v.rounded() ? String(Int(v)) : String(format: "%.1f", v)
    }
    var extCounts: [String: Int] = [:]
    var dirCounts: [String: Int] = [:]
    for e in a.entries {
        extCounts[entryExtension(e), default: 0] += 1
        let comps = e.name.split(separator: "/").map(String.init)
        let key = comps.count >= 2 ? comps[0] + "/" + comps[1] : comps[0]
        dirCounts[key, default: 0] += 1
    }
    let largest = a.entries.max(by: { $0.size < $1.size })
    let zeros = a.entries.filter { $0.size == 0 }

    var pngValid = 0
    var pngFake: [WakEntry] = []
    var colorCounts: [Int: Int] = [:]
    var largestPNG: (WakEntry, PngInfo)? = nil
    var largestPixels: Int64 = -1
    for e in a.entries where entryExtension(e) == "png" {
        let (info, _) = pngProbe(a, e)
        if let info = info {
            pngValid += 1
            colorCounts[info.colorType, default: 0] += 1
            let px = Int64(info.width) * Int64(info.height)
            if px > largestPixels { largestPixels = px; largestPNG = (e, info) }
        } else {
            pngFake.append(e)
        }
    }

    print("Archive: \(a.path)")
    print("File size: \(a.bytes.count) bytes")
    print("Entries: \(a.entries.count)")
    print("Table end: \(a.tableEnd) bytes")
    print("Data bytes: \(totalBytes)")
    print("Median entry: \(fmtNum(median)) bytes")
    print("Mean entry: \(fmtNum(fmMean(totalBytes: totalBytes, count: a.entries.count))) bytes")
    if let l = largest { print("Largest entry: \(l.name) (\(l.size) bytes)") }
    print("Zero-size entries: \(zeros.count)")
    for z in zeros { print("  \(z.name)") }
    print("Gap anomalies: \(a.gapAnomalies.count)")
    for g in a.gapAnomalies { print("  \(g)") }
    print("Extensions:")
    for (ext, c) in extCounts.sorted(by: { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }) {
        print("  \(ext.isEmpty ? "(none)" : "." + ext) \(c)")
    }
    print("Directories:")
    for (d, c) in dirCounts.sorted(by: { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }) {
        print("  \(d)/ \(c)")
    }
    print("PNG:")
    print("  valid \(pngValid)")
    print("  fake \(pngFake.count)")
    for f in pngFake { print("  fake: \(f.name)") }
    if let (e, info) = largestPNG {
        print("  largest: \(e.name) \(info.width)x\(info.height)")
    }
    if !colorCounts.isEmpty {
        let parts = colorCounts.sorted(by: { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key })
            .map { "\(pngColorName($0.key)) \($0.value)" }
        print("  colour types: \(parts.joined(separator: ", "))")
    }
}

func fmMean(totalBytes: Int, count: Int) -> Double {
    count == 0 ? 0 : Double(totalBytes) / Double(count)
}

// MARK: - dispatch

switch verb {
case "":
    usage()
case "-h", "--help":
    // usage() exits 2 by house style (the mod CLI treats help as usage).
    usage()
case "list":
    cmdList(parseWak(), verbArgs)
case "info":
    cmdInfo(parseWak(), verbArgs)
case "extract":
    cmdExtract(parseWak(), verbArgs)
case "stats":
    cmdStats(parseWak())
default:
    eprint("wak-cli: unknown command: '\(verb)'")
    usage()
}
