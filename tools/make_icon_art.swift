// The NoitaForge icon, drawn: a dark-iron anvil with horned ends and an ember rim-light, a wand
// star crossing above, a faint alchemy triangle and a quiet starfield on forge-night. Original art,
// no game assets, no image APIs. Run: swift tools/make_icon_art.swift -> assets/icon-source.png,
// then tools/make_icon.sh derives the .icns set. Seeded RNG: identical pixels every build.
import AppKit
import Foundation

let S: CGFloat = 1024
func P(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: x, y: y) }
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(S), pixelsHigh: Int(S),
                           bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                           colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let ctx = NSGraphicsContext.current!.cgContext
let cs = CGColorSpaceCreateDeviceRGB()

// Forge-night card: vignette from a lit centre into deep violet-black.
let card = NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: S, height: S), xRadius: 224, yRadius: 224)
card.addClip()
NSGradient(colors: [NSColor(calibratedRed: 0.13, green: 0.07, blue: 0.30, alpha: 1),
                    NSColor(calibratedRed: 0.05, green: 0.03, blue: 0.14, alpha: 1)])!
    .draw(in: card, angle: -90)

var seed: UInt64 = 20261210
func rnd() -> CGFloat {
    seed = seed &* 6364136223846793005 &+ 1442695040888963407
    return CGFloat((seed >> 33) % 10000) / 10000.0
}
func radial(center: NSPoint, from: CGFloat, to: CGFloat, rgb: (CGFloat, CGFloat, CGFloat), peak: CGFloat) {
    let g = CGGradient(colorsSpace: cs,
                       colors: [CGColor(red: rgb.0, green: rgb.1, blue: rgb.2, alpha: peak),
                                CGColor(red: rgb.0, green: rgb.1, blue: rgb.2, alpha: 0)] as CFArray,
                       locations: [0, 1])!
    ctx.drawRadialGradient(g, startCenter: CGPoint(x: center.x, y: center.y), startRadius: from,
                           endCenter: CGPoint(x: center.x, y: center.y), endRadius: to, options: [])
}

// A quiet starfield: fewer, dimmer, away from the centre so the mark reads first.
for _ in 0..<60 {
    let x = rnd() * S, y = rnd() * S
    let d = hypot(x - 512, y - 500)
    if d < 330 { continue }
    let r = 1.0 + rnd() * 2.0
    NSColor(calibratedWhite: 1, alpha: 0.14 + rnd() * 0.40).setFill()
    NSBezierPath(ovalIn: NSRect(x: x, y: y, width: r, height: r)).fill()
}

// Faint alchemy triangle behind the mark: homage, not logo.
let tri = NSBezierPath()
tri.move(to: P(512, 806)); tri.line(to: P(238, 330)); tri.line(to: P(786, 330)); tri.close()
NSColor(calibratedRed: 0.85, green: 0.65, blue: 0.40, alpha: 0.10).setStroke()
tri.lineWidth = 10
tri.lineJoinStyle = .round
tri.stroke()

// Ember glow rising from under the anvil.
radial(center: P(512, 430), from: 30, to: 400, rgb: (1.0, 0.45, 0.12), peak: 0.34)

// The anvil: dark iron, horned ends, rimmed by forge-light from below.
let anvil = NSBezierPath()
let pts: [NSPoint] = [
    P(296, 540), P(352, 562), P(672, 562), P(740, 540), P(700, 506),
    P(584, 506), P(548, 456), P(548, 392), P(624, 356), P(624, 312),
    P(400, 312), P(400, 356), P(476, 392), P(476, 456), P(440, 506),
    P(324, 506),
]
anvil.move(to: pts[0])
for p in pts.dropFirst() { anvil.line(to: p) }
anvil.close()
NSGradient(colors: [NSColor(calibratedRed: 0.30, green: 0.33, blue: 0.42, alpha: 1),
                    NSColor(calibratedRed: 0.09, green: 0.10, blue: 0.14, alpha: 1)])!
    .draw(in: anvil, angle: 90)
// Rim-light: the silhouette traced in warm ember, brightest toward the forge below.
NSColor(calibratedRed: 1.0, green: 0.60, blue: 0.26, alpha: 0.65).setStroke()
anvil.lineWidth = 5
anvil.stroke()
// A cool top-light line on the plate so the iron reads as metal, not a shadow.
let plate = NSBezierPath()
plate.move(to: P(360, 556)); plate.line(to: P(664, 556))
NSColor(calibratedWhite: 0.85, alpha: 0.55).setStroke()
plate.lineWidth = 6
plate.lineCapStyle = .round
plate.stroke()

// The wand and its star: the one bright thing, upper right of the mark.
let wand = NSBezierPath()
wand.move(to: P(300, 826)); wand.line(to: P(628, 622))
wand.lineWidth = 24
wand.lineCapStyle = .round
NSColor(calibratedRed: 0.82, green: 0.66, blue: 0.47, alpha: 1).setStroke()
wand.stroke()
radial(center: P(640, 616), from: 8, to: 160, rgb: (1.0, 0.75, 0.35), peak: 0.55)
func star(center: NSPoint, outer: CGFloat, inner: CGFloat) -> NSBezierPath {
    let p = NSBezierPath()
    for i in 0..<8 {
        let r = i % 2 == 0 ? outer : inner
        let a = CGFloat(i) * .pi / 4 - .pi / 2
        let pt = NSPoint(x: center.x + cos(a) * r, y: center.y + sin(a) * r)
        i == 0 ? p.move(to: pt) : p.line(to: pt)
    }
    p.close()
    return p
}
NSColor(calibratedRed: 1.0, green: 0.88, blue: 0.64, alpha: 1).setFill()
star(center: P(640, 616), outer: 78, inner: 27).fill()

// Sparks lifting off the iron.
for _ in 0..<10 {
    let x = 420 + rnd() * 200, y = 580 + rnd() * 150
    let r = 2 + rnd() * 3.5
    NSColor(calibratedRed: 1.0, green: 0.62 + rnd() * 0.25, blue: 0.25, alpha: 0.45 + rnd() * 0.5).setFill()
    NSBezierPath(ovalIn: NSRect(x: x, y: y, width: r, height: r)).fill()
}

// Vignette last: the edges fall away so the mark holds the eye.
radial(center: P(512, 512), from: 520, to: 840, rgb: (0.02, 0.01, 0.06), peak: 0.42)

NSGraphicsContext.restoreGraphicsState()
let out = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    .appendingPathComponent("assets/icon-source.png")
try? FileManager.default.createDirectory(at: out.deletingLastPathComponent(), withIntermediateDirectories: true)
try! rep.representation(using: .png, properties: [:])!.write(to: out)
print("wrote \(out.path)")