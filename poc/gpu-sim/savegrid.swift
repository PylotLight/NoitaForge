// savegrid.swift — Noita save-world inventory + petri framing verifier,
// and the (future) front-end that will feed `gsim grid` real cell data.
//
// STATUS (2026-12-17): the petri BITSTREAM is not yet decoded, so this tool
// inventories and verifies but REFUSES to emit a density grid (exit 1 on
// --grid) rather than fabricate cells. Everything below is verified from
// the bytes + the lifted code in build/noita/gen; confidence labelled.
//
// SAVE RESOLUTION (house env contract, tools/noitaforge.swift env +
// tools/determinism.swift): $NOITAFORGE_SAVE, else
// ~/Library/Application Support/noitaforge/AppData/LocalLow/Nolla_Games_Noita.
// The game dir recorded in ~/Library/Application Support/noitaforge/noita is
// a stale ephemeral temp in this environment — the SAVE side is intact.
//
// VERIFIED FORMAT FACTS (petri framing, every .bin/.png_petri in save00/world):
//   [u32 payloadBytes][u32 fieldB][payload...]
//   - fieldA == filesize-8 for every file checked (18 chunks, areas,
//     entities, world_tree, world_pixel_scenes, world_sim).
//   - fieldB: chunks 262144+35 (empty) .. ~485291 (full); world_sim 987;
//     entities_0 56097; world_tree 130756. Semantics unresolved (candidates:
//     value/symbol count incl. per-cell extra records — empty chunk minimum
//     is exactly 512*512+35, growing with non-air content).
//   - Payload starts with a small u32 (chunks 38, world_sim 6, entities 3)
//     then schema-ish small ints (`18 00 00 02 20 06 ...` in every chunk).
//   - Payload contains length-prefixed material-name strings inline
//     (`03 'air'`, `04 'snow'`, `05 'grass'`, `11 'sand_static'`,
//     `16 'rock_static_intro'`...) — the chunk's material palette by name.
//     Some names appear truncated at 3 chars ('coa','woo','san','gol') —
//     bit-level string encoding detail not yet understood; the scan below
//     reports runs as found and labels them heuristic.
//
// WHAT THE LIFTED CODE PROVES (build/noita/gen, Steam build 808d2a0a... in
// build/noita/image.bin; addresses are this build's):
//   - Chunk save entry: IMPL_SaveWorldChunk (F_00740e70, also F_0073e950 /
//     thunk-to-0x73b1bc via F_009a4f50) builds "SAV/world/world_<x>_<y>.png_petri".
//   - Grid rasterizer F_007406b0 (vtable slot 8 of node class at 0xfeefdc,
//     thunk F_009a5030): per cell: material = word[material+0x34] (u16 index);
//     if temperature-slot0x20 result != slot0x14 result, store the latter in a
//     parallel array and OR 0x8000 into the material word. => chunk grid =
//     u16 material index per cell, bit15 = "has extra value in side array".
//     Grid dims loop x/y to 0x200 (512) with stride 512 (shl 9).
//   - F_00740250 L_007403b0 steps x by 32 and submits 16 parallel
//     rasterization jobs, NOT proven serialized 32-cell records. Vtable
//     0xfeefdc slot 2 is thunk F_009a5030 -> rasterizer F_007406b0.
//     The later F_00740820 jobs (vtable 0xffca80) delete cells, not encode.
//   - network_utils::CSerialLoader/Saver RTTI vtables are 0x1022890 and
//     0xff9a7c. Their 0x9b3xxx slots are this-adjusting thunks: loader slot
//     11 -> 0x44e940 reads four big-endian bytes, slot 14 -> 0x44e880
//     reads one byte, slot 6 -> 0x44eaa0 reads eight big-endian bytes;
//     bounds failures set an error flag. Saver slot 14 -> 0x44e190 appends
//     one byte. Their connection to this petri bitstream is NOT established;
//     none of these inspected primitives explains the run of 0xff bits.
//   - "Petri" in image strings is a developer name in comments, not the
//     serializer; ".png_petri" naming aside, treat format as the generic
//     engine serializer (same framing in entities/area/tree/sim files).
//
// UNRESOLVED (the blockers, in order):
//   1. Petri value/bit encoding (bit order, varint/gamma scheme, segment
//      record layout). Empirical probes tried: zlib/raw-deflate, LZ4 block,
//      zstd frames — all fail at every offset. Elias-gamma parses produce
//      garbage. The 8192-segment flag structure is strongly suggested by
//      the all-air chunk (8216 consecutive 1-bits ≈ 8192 segments + header)
//      but the rasterization-job loop does not establish a record layout.
//   2. Material index -> density mapping: needs the game's material table
//      (index order + density at material+0x15c). Steam depot is installed;
//      the separately recorded game dir points at a deleted temporary path.
// When (1) lands: decode u16 grid + bit15 side array here, map via (2),
// write the float32 density file `gsim grid W H passes in.f32 out.f32`
// consumes, and fidelity.swift's reference CA can run on the real grid.
//
// RUN (from repo root):
//   swift poc/gpu-sim/savegrid.swift             inventory + framing report
//   swift poc/gpu-sim/savegrid.swift --prefix     raw common 0xff prefix probe
//   swift poc/gpu-sim/savegrid.swift --grid      (refuses today: exit 1, no f32 written)
//   swift tools/noitaforge.swift gsimgrid        same, via dispatcher
//   swift tools/build.swift gsimgrid             build -O binary (build verb precedent)
// Artifacts: build/savegrid/report.txt
import Foundation

let fm = FileManager.default
let baseEnv = ProcessInfo.processInfo.environment

func findRoot() -> String {
    var candidates: [String] = []
    let src = #filePath
    let pocDir = (src as NSString).deletingLastPathComponent
    let pocParent = (pocDir as NSString).deletingLastPathComponent
    candidates.append((pocParent as NSString).deletingLastPathComponent)
    if let r = baseEnv["GSIM_ROOT"], !r.isEmpty { candidates.insert(r, at: 0) }
    candidates.append(fm.currentDirectoryPath)
    for c in candidates {
        var root = c.hasPrefix("/") ? c : fm.currentDirectoryPath + "/" + c
        while root.hasSuffix("/") && root.count > 1 { root.removeLast() }
        if fm.fileExists(atPath: root + "/poc/gpu-sim/gsim.m") { return root }
    }
    return fm.currentDirectoryPath
}

let ROOT = findRoot()
let HOME = baseEnv["HOME"] ?? ""

func padR(_ s: String, _ w: Int) -> String { s.count >= w ? s : s + String(repeating: " ", count: w - s.count) }
func u32le(_ b: [UInt8], _ off: Int) -> UInt32 {
    UInt32(b[off]) | UInt32(b[off + 1]) << 8 | UInt32(b[off + 2]) << 16 | UInt32(b[off + 3]) << 24
}

// MARK: - args

let USAGE = """
usage: savegrid.swift [--save00 DIR] [--out DIR] [--grid] [--prefix]
  (default)   inventory save00/world + verify petri framing on every file
  --save00    override save slot dir (default: $NOITAFORGE_SAVE/save00 or the
              owner's played save under ~/Library/Application Support/noitaforge)
  --out DIR   report dir (default build/savegrid)
  --prefix    report the raw repeated-byte prefix; NOT a decoded cell grid
  --grid      emit a density .f32 for `gsim grid` — REFUSES (exit 1) until the
              petri bitstream is decoded; see header RE notes. Never fabricates.
"""

var optSave00 = ""
var optOut = ""
var optGrid = false
var optPrefix = false
do {
    let a = Array(CommandLine.arguments.dropFirst())
    var i = 0
    while i < a.count {
        switch a[i] {
        case "--help", "-h": print(USAGE); exit(0)
        case "--grid": optGrid = true
        case "--prefix": optPrefix = true
        case "--save00":
            i += 1; guard i < a.count else { print(USAGE); exit(2) }
            optSave00 = a[i]
        case "--out":
            i += 1; guard i < a.count else { print(USAGE); exit(2) }
            optOut = a[i]
        default:
            FileHandle.standardError.write(Data("savegrid: unknown argument \(a[i])\n\(USAGE)\n".utf8)); exit(2)
        }
        i += 1
    }
}

let SAVE_ROOT = baseEnv["NOITAFORGE_SAVE"].flatMap { $0.isEmpty ? nil : $0 }
    ?? (HOME + "/Library/Application Support/noitaforge/AppData/LocalLow/Nolla_Games_Noita")
let SAVE00 = !optSave00.isEmpty ? optSave00 : SAVE_ROOT + "/save00"
let WORLD = SAVE00 + "/world"
let OUT_DIR = optOut.isEmpty ? ROOT + "/build/savegrid"
                             : (optOut.hasPrefix("/") ? optOut : fm.currentDirectoryPath + "/" + optOut)

guard fm.fileExists(atPath: WORLD) else {
    print("savegrid: no world dir at \(WORLD)")
    print("savegrid: resolved save root = \(SAVE_ROOT) (env NOITAFORGE_SAVE or house default)")
    exit(1)
}
try? fm.createDirectory(atPath: OUT_DIR, withIntermediateDirectories: true)

var report = "savegrid — petri framing inventory of \(WORLD)\n"
report += "framing: [u32 payloadBytes == filesize-8][u32 fieldB][payload]; fieldB semantics unresolved\n\n"
print("savegrid — inventorying \(WORLD)")

let names = ((try? fm.contentsOfDirectory(atPath: WORLD)) ?? []).sorted()
var chunks: [(name: String, x: Int, y: Int, size: Int)] = []
var framingOk = 0, framingBad = 0
var totalBytes = 0

func scanNames(_ bytes: [UInt8]) -> [String] {
    // Heuristic: maximal [a-z_]{3,} runs (material names are lowercase/_).
    // Some runs are truncated by the bit encoding ('coa','woo','san') —
    // reported as found; treat as lower-bound palette evidence, not exact.
    var out: [String] = []
    var seen = Set<String>()
    var run: [UInt8] = []
    func flush() {
        if run.count >= 3 {
            let s = String(bytes: run, encoding: .ascii) ?? ""
            if !s.isEmpty && !seen.contains(s) { seen.insert(s); out.append(s) }
        }
        run.removeAll(keepingCapacity: true)
    }
    for b in bytes {
        if (b >= 97 && b <= 122) || b == 95 { run.append(b) } else { flush() }
    }
    flush()
    return out
}

for name in names {
    let path = WORLD + "/" + name
    let size = ((try? fm.attributesOfItem(atPath: path)[.size]) as? NSNumber)?.intValue ?? 0
    totalBytes += size
    var kind = "other"
    var coord = ""
    if name.hasSuffix(".png_petri") {
        kind = "chunk"
        let base = String(name.dropLast(".png_petri".count))          // world_<x>_<y>
        let parts = base.split(separator: "_")
        if parts.count == 3, let x = Int(parts[1]), let y = Int(parts[2]) {
            chunks.append((name, x, y, size)); coord = " @(\(x),\(y)) 512x512"
        }
    } else if name.hasPrefix("area_") { kind = "area" }
    else if name.hasPrefix("entities_") { kind = "entities" }
    else if name == "world_tree.bin" { kind = "world-tree" }
    else if name == "world_pixel_scenes.bin" { kind = "pixel-scenes" }
    else if name == "world_sim.bin" { kind = "sim-state" }

    var frameNote = ""
    var matNames: [String] = []
    if let data = try? Data(contentsOf: URL(fileURLWithPath: path)), data.count >= 12 {
        let b = [UInt8](data.prefix(min(data.count, 1 << 20)))
        let fa = u32le(b, 0), fb = u32le(b, 4)
        let ok = Int(fa) == data.count - 8
        if ok { framingOk += 1 } else { framingBad += 1 }
        frameNote = "frameA=\(fa) \(ok ? "OK" : "MISMATCH") fieldB=\(fb) payloadU32=\(u32le(b, 8))"
        if kind == "chunk" { matNames = scanNames(b) }
    }
    report += padR(name, 44) + padR(kind, 14) + padR(String(size), 9) + coord + (frameNote.isEmpty ? "" : "  " + frameNote) + "\n"
    if !matNames.isEmpty {
        report += "    names(heuristic scan): " + matNames.joined(separator: ", ") + "\n"
    }
    if optPrefix && kind == "chunk",
       let data = try? Data(contentsOf: URL(fileURLWithPath: path)), data.count > 21 {
        let b = [UInt8](data)
        // Shared empirical prefix only; no bit-to-cell mapping is asserted.
        let prefix: [UInt8] = [0x26, 0, 0, 0, 0x18, 0, 0, 2, 0x20, 6, 0x40, 3, 0xe0]
        if Array(b[8..<21]) == prefix {
            var end = 21
            while end < b.count && b[end] == 0xff { end += 1 }
            let suffix = end < b.count ? String(format: "%02x", b[end]) : "EOF"
            report += "    raw-prefix: bytes 8..<21 match; 0xff bytes 21..<\(end) (\(end-21)); next=\(suffix); cell meaning unverified\n"
        } else {
            report += "    raw-prefix: unrecognized header; no inference\n"
        }
    }
}

report += """

summary: \(names.count) files, \(totalBytes) bytes; chunks \(chunks.count) (512x512 each, coords above);
framing verified \(framingOk) ok / \(framingBad) mismatch.
chunk coords span x \(chunks.map{$0.x}.min() ?? 0)...\(chunks.map{$0.x}.max() ?? 0), y \(chunks.map{$0.y}.min() ?? 0)...\(chunks.map{$0.y}.max() ?? 0) (file-name grid).
area_*.bin (28B mostly) = per-area headers/entity refs — NOT the cell grid.
entities_*.bin = serialized entities (same petri framing, strings inline).
The cell grid lives ONLY in world_<x>_<y>.png_petri (u16 material + bit15
extra array per lifted rasterizer F_007406b0), petri-bitstream-encoded.

GRID STATUS: not decoded. Some network_utils CSerialLoader/Saver primitives
are byte-oriented thunks; their connection to the petri bitstream is unproven.
zlib/LZ4/zstd probes all fail. No .f32 is written. See header for findings and the
index->density blocker (material table not yet located in the Steam install).
"""

print(report)
try? report.write(toFile: OUT_DIR + "/report.txt", atomically: true, encoding: .utf8)

if optGrid {
    print("savegrid: --grid REFUSED: petri bitstream not decoded (see header). No .f32 written.")
    print("savegrid: next steps: RE CSerialLoader readBits/varint primitives (0x9b3xxx),")
    print("savegrid: segment record layout (32-cell segments, F_00740250), material table (index->density).")
    exit(1)
}
print("savegrid: inventory complete (report: \(OUT_DIR)/report.txt) — grid decode: see header blockers")
exit(framingBad == 0 ? 0 : 1)
