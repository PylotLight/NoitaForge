import Foundation
import Darwin
import CryptoKit

// wak_model_test.swift — offline model tests for tools/wakmodel.swift
// (phase C; no display, no app launch). Drives the model against the user's
// real data.wak: the census sprite chains (acidshooter), the overflowing
// wizard_dark clip, palette/fake/plz kinds, loop-default and timing rules.
// Exact census numbers are gated on the documented sha256 (as in wak_test).
//
// Usage: wak_model_test [<wak-path>]
// Build: xcrun swiftc tools/wakmodel.swift tools/wak_model_test.swift -o build/native/wak_model_test
// Run:   build/native/wak_model_test     (from the repo root)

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

@main
struct WakModelTestMain {
    static func main() {
    let argv = CommandLine.arguments
    let home = ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()
    let wakPath = argv.count > 1 ? argv[1]
        : (ProcessInfo.processInfo.environment["NOITAFORGE_WAK"]
            ?? home + "/Library/Application Support/noitaforge/game/data/data.wak")

    var censusExact = false
    if let d = try? Data(contentsOf: URL(fileURLWithPath: wakPath)) {
        let hex = SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined()
        censusExact = hex == "c95a0c01a55ec29267afef6bbec8a0cae0ba2b350638e2203674ed4dfb9227c3"
    }
    print("wak_model_test: \(wakPath) — \(censusExact ? "census build (sha matches docs/WAK-FORMAT.md)" : "sha differs; exact census numbers skipped")")

    let index: WakIndex
    do {
        index = try WakIndex.parse(path: wakPath)
    } catch {
        print("FAIL: archive parse: \(error)")
        exit(1)
    }

    func entry(_ name: String) -> WakFileEntry? { index.entry(named: name) }
    func defNamed(_ name: String) -> SpriteDef? {
        guard let e = entry(name) else { return nil }
        return SpriteDef.parse(entryName: e.name, data: index.data(of: e))
    }

    // MARK: - index + census sprite counts

    do {
        var diffs: [String] = []
        if censusExact {
            if index.entries.count != 14745 { diffs.append("entries \(index.entries.count) != 14745") }
            if !index.gapAnomalies.isEmpty { diffs.append("Steam wak should have 0 gap anomalies, got \(index.gapAnomalies.count)") }
            let defs = index.allSpriteDefs()
            if defs.count != 1225 { diffs.append("sprite defs \(defs.count) != 1225") }
            let anims = defs.reduce(0) { $0 + $1.animations.count }
            // Census counted 3,286 <RectAnimation> tags by regex; 4 of them are
            // commented-out clips in scavenger_glue{,_emissive}.xml, which a real
            // XML parser (correctly) never sees. 3,282 is the live-clip count.
            if anims != 3282 { diffs.append("rect animations \(anims) != 3282 live clips (3286 census tags minus 4 commented-out)") }
        }
        check("index + sprite-def census counts (1225 defs, 3282 live clips)", diffs)
    }

    // MARK: - acidshooter chain (entity -> sprite def -> sheet), events, timing

    do {
        var diffs: [String] = []
        guard let def = defNamed("data/enemies_gfx/acidshooter.xml") else {
            check("acidshooter sprite-def parse", ["def entry missing or unparseable"])
            // remaining groups still run; guard each
            print("wak_model_test: \(passCount) passed, \(failCount + 1) failed")
            exit(1)
        }
        if def.filename != "data/enemies_gfx/acidshooter.png" { diffs.append("filename '\(def.filename)'") }
        if def.offsetX != 8 || def.offsetY != 12 { diffs.append("offsets (\(def.offsetX),\(def.offsetY)) != (8,12)") }
        if def.defaultAnimation != "stand" { diffs.append("default_animation '\(def.defaultAnimation ?? "nil")' != stand") }
        if def.effectiveDefaultAnimation?.name != "stand" { diffs.append("effectiveDefaultAnimation != stand") }
        guard let stand = def.animation(named: "stand"), let attack = def.animation(named: "attack") else {
            diffs.append("stand/attack clips missing (have \(def.animations.map { $0.name }))")
            check("acidshooter sprite-def parse", diffs)
            print("wak_model_test: \(passCount) passed, \(failCount) failed")
            exit(failCount == 0 ? 0 : 1)
        }
        if stand.posX != 0 || stand.posY != 0 || stand.frameCount != 4 || stand.frameWidth != 16 || stand.frameHeight != 24 {
            diffs.append("stand geometry wrong: pos(\(stand.posX),\(stand.posY)) count\(stand.frameCount) \(stand.frameWidth)x\(stand.frameHeight)")
        }
        if stand.secondsPerFrame != 0.23 { diffs.append("stand frame_wait \(stand.secondsPerFrame) != 0.23") }
        if !stand.loop { diffs.append("stand loop should be true") }
        if attack.posY != 24 || attack.loop { diffs.append("attack posY \(attack.posY) loop \(attack.loop), want 24/false") }
        if attack.secondsPerFrame != 0.07 { diffs.append("attack frame_wait \(attack.secondsPerFrame) != 0.07") }
        let evs = attack.events(atFrame: 2)
        if evs.count != 1 || evs.first?.name != "bite" {
            diffs.append("attack events at frame 2: \(evs), want one 'bite'")
        }
        // Sheet one hop + geometry.
        guard let sheet = index.sheetEntry(for: def) else {
            diffs.append("sheet entry not found for \(def.filename)")
            check("acidshooter sprite-def parse", diffs)
            print("wak_model_test: \(passCount) passed, \(failCount) failed")
            exit(failCount == 0 ? 0 : 1)
        }
        let kind = index.imageKind(of: sheet)
        guard case .png(let w, let h, _, _) = kind, w == 64, h == 48 else {
            diffs.append("acidshooter.png kind \(kind), want PNG 64x48")
            check("acidshooter sprite-def parse", diffs)
            print("wak_model_test: \(passCount) passed, \(failCount) failed")
            exit(failCount == 0 ? 0 : 1)
        }
        for i in 0..<4 {
            guard let r = stand.frameRect(at: i, sheetWidth: w, sheetHeight: h) else {
                diffs.append("stand frame \(i) rect nil"); continue
            }
            if r.x != i * 16 || r.y != 0 || r.width != 16 || r.height != 24 || r.clamped {
                diffs.append("stand frame \(i) rect \(r), want x=\(i * 16) 16x24 unclamped")
            }
        }
        if stand.frameRect(at: 4, sheetWidth: w, sheetHeight: h) != nil {
            diffs.append("stand frame 4 (past frame_count) should be nil")
        }
        check("acidshooter sprite-def parse + frame rects", diffs)
    }

    do {
        var diffs: [String] = []
        guard let def = defNamed("data/enemies_gfx/acidshooter.xml"),
              let stand = def.animation(named: "stand"),
              let attack = def.animation(named: "attack") else {
            check("timing math (frame_wait, loop, hold)", ["acidshooter clips missing"])
            // fallthrough to synthetic checks below still meaningful; record failure already
            print("wak_model_test: \(passCount) passed, \(failCount) failed")
            exit(1)
        }
        if stand.frameIndex(atTime: 0) != 0 { diffs.append("stand t=0 -> \(stand.frameIndex(atTime: 0)) != 0") }
        if stand.frameIndex(atTime: 0.24) != 1 { diffs.append("stand t=0.24 -> \(stand.frameIndex(atTime: 0.24)) != 1") }
        if stand.frameIndex(atTime: 1.2) != 1 { diffs.append("stand t=1.2 (step 5, loop 4) -> \(stand.frameIndex(atTime: 1.2)) != 1") }
        if attack.frameIndex(atTime: 0.15) != 2 { diffs.append("attack t=0.15 -> \(attack.frameIndex(atTime: 0.15)) != 2") }
        if attack.frameIndex(atTime: 10) != 3 { diffs.append("attack t=10 (non-loop hold) -> \(attack.frameIndex(atTime: 10)) != 3") }
        if attack.frameIndex(atTime: -1) != 0 { diffs.append("attack t=-1 -> \(attack.frameIndex(atTime: -1)) != 0") }
        let frozen = RectAnimation(name: "frozen", posX: 0, posY: 0, frameCount: 4, frameWidth: 16, frameHeight: 16,
                                   framesPerRow: 1, secondsPerFrame: 0, loop: true, nextAnimation: nil,
                                   shrinkByOnePixel: false, events: [])
        if frozen.frameIndex(atTime: 5) != 0 { diffs.append("zero frame_wait should pin frame 0") }
        if abs(stand.framesPerSecond - 1.0 / 0.23) > 1e-9 { diffs.append("stand fps \(stand.framesPerSecond)") }
        check("timing math (frame_wait, loop wrap, non-loop hold)", diffs)
    }

    // MARK: - loop default when absent (walleye 'stand' omits loop in the file)

    do {
        var diffs: [String] = []
        guard let def = defNamed("data/buildings_gfx/walleye.xml"),
              let stand = def.animation(named: "stand") else {
            check("loop defaults true when absent", ["walleye stand clip missing"])
            print("wak_model_test: \(passCount) passed, \(failCount) failed")
            exit(failCount == 0 ? 0 : 1)
        }
        if !stand.loop { diffs.append("walleye stand has no loop attribute but parsed loop=false") }
        check("loop defaults true when absent", diffs)
    }

    // MARK: - clamp behaviour on the overflowing wizard_dark clip (census worst case, +18px)

    do {
        var diffs: [String] = []
        guard let def = defNamed("data/enemies_gfx/wizard_dark.xml"),
              let clip = def.animation(named: "attack_ranged"),
              let sheet = index.sheetEntry(for: def),
              case .png(let sw, let sh, _, _) = index.imageKind(of: sheet) else {
            check("wizard_dark clamp (real overflowing clip)", ["wizard_dark def/clip/sheet/kind missing"])
            print("wak_model_test: \(passCount) passed, \(failCount) failed")
            exit(failCount == 0 ? 0 : 1)
        }
        if sw != 101 || sh != 120 { diffs.append("wizard_dark.png \(sw)x\(sh) != 101x120") }
        if !clip.shrinkByOnePixel { diffs.append("wizard attack_ranged should carry shrink_by_one_pixel=1") }
        // Frame 5: x=85, drawn width 16 (17-1 shrink) -> right edge exactly 101, unclamped.
        if let r5 = clip.frameRect(at: 5, sheetWidth: sw, sheetHeight: sh) {
            if r5.x != 85 || r5.width != 16 || r5.clamped { diffs.append("frame 5 rect \(r5), want x85 w16 unclamped") }
        } else { diffs.append("frame 5 rect nil") }
        // Frame 6: x=102 starts past the 101-wide sheet -> zero-size clamped at the edge.
        if let r6 = clip.frameRect(at: 6, sheetWidth: sw, sheetHeight: sh) {
            if r6.x != 101 || r6.width != 0 || !r6.clamped { diffs.append("frame 6 rect \(r6), want x101 w0 clamped") }
        } else { diffs.append("frame 6 rect nil (must clamp, never fail)") }
        // Every frame rect stays inside the sheet, whatever the overflow.
        for i in 0..<clip.frameCount {
            guard let r = clip.frameRect(at: i, sheetWidth: sw, sheetHeight: sh) else {
                diffs.append("frame \(i) nil"); continue
            }
            if r.x < 0 || r.y < 0 || r.x + r.width > sw || r.y + r.height > sh {
                diffs.append("frame \(i) escapes sheet: \(r) in \(sw)x\(sh)")
            }
        }
        if clip.derivedColumns(sheetWidth: sw) != 6 {
            diffs.append("derivedColumns \(clip.derivedColumns(sheetWidth: sw)) != 6 for 101px sheet / 17px frames")
        }
        // Synthetic partial-overflow unit (no archive dependency).
        let partial = RectAnimation(name: "p", posX: 97, posY: 0, frameCount: 1, frameWidth: 16, frameHeight: 10,
                                    framesPerRow: 1, secondsPerFrame: 0.1, loop: true, nextAnimation: nil,
                                    shrinkByOnePixel: false, events: [])
        if let r = partial.frameRect(at: 0, sheetWidth: 100, sheetHeight: 50) {
            if r.width != 3 || !r.clamped { diffs.append("synthetic partial rect \(r), want w3 clamped") }
        } else { diffs.append("synthetic partial rect nil") }
        check("clamp behaviour (wizard_dark +18px overflow, synthetic partial)", diffs)
    }

    // MARK: - image kinds: palette, fake PNG, plz/psd/bmp skips

    do {
        var diffs: [String] = []
        func kindOf(_ name: String) -> ImageKind? {
            guard let e = entry(name) else { return nil }
            return index.imageKind(of: e)
        }
        if kindOf("data/enemies_gfx/goblin_bomb.png") != .png(width: 176, height: 240, bitDepth: 8, colorType: 3) {
            diffs.append("goblin_bomb.png kind \(String(describing: kindOf("data/enemies_gfx/goblin_bomb.png"))), want palette PNG 176x240")
        }
        let fake = kindOf("data/biome_impl/spliced/boss_arena/1.png")
        guard case .notAPNG(let reason)? = fake, reason.contains("CRLF") else {
            diffs.append("boss_arena/1.png kind \(String(describing: fake)), want notAPNG(CRLF)")
            check("image kinds (palette / fake / plz / psd)", diffs)
            print("wak_model_test: \(passCount) passed, \(failCount) failed")
            exit(failCount == 0 ? 0 : 1)
        }
        if kindOf("data/biome_impl/spliced/moon/0_visual.plz") != .unsupportedImage(ext: "plz") {
            diffs.append("0_visual.plz kind \(String(describing: kindOf("data/biome_impl/spliced/moon/0_visual.plz"))), want unsupportedImage(plz)")
        }
        if kindOf("data/biome_impl/static_tile/temples.psd") != .unsupportedImage(ext: "psd") {
            diffs.append("temples.psd kind \(String(describing: kindOf("data/biome_impl/static_tile/temples.psd"))), want unsupportedImage(psd)")
        }
        if kindOf("data/scripts/empty.lua") != .empty {
            diffs.append("empty.lua kind \(String(describing: kindOf("data/scripts/empty.lua"))), want empty")
        }
        // Forgiving one-hop sheet lookup: case-insensitive fallback works at model level too.
        let manual = SpriteDef(entryName: "synthetic", filename: "DATA/Enemies_Gfx/AcidShooter.PNG",
                               offsetX: 0, offsetY: 0, defaultAnimation: nil, animations: [], rawAttributes: [:])
        if index.sheetEntry(for: manual)?.name != "data/enemies_gfx/acidshooter.png" {
            diffs.append("case-insensitive sheet lookup failed")
        }
        check("image kinds (palette / fake / plz / psd) + forgiving sheet lookup", diffs)
    }

    print("wak_model_test: \(passCount) passed, \(failCount) failed")
    exit(failCount == 0 ? 0 : 1)
    }
}
