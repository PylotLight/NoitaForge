// The NoitaForge icon, drawn: an anvil under a wand-star on a starry forge-night, original art.
// Run: swift tools/make_icon_art.swift  ->  assets/icon-source.png (1024x1024), then
// tools/make_icon.sh derives the whole .icns set from it. No game assets, no image APIs.
import AppKit
import Foundation

let S: CGFloat = 1024
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(S), pixelsHigh: Int(S),
                           bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                           colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

// The night-sky card: rounded square, indigo falling into deeper violet.
let card = NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: S, height: S), xRadius: 224, yRadius: 224)
card.addClip()
NSGradient(colors: [NSColor(calibratedRed: 0.16, green: 0.09, blue: 0.36, alpha: 1),
                    NSColor(calibratedRed: 0.07, green: 0.04, blue: 0.19, alpha: 1)])!
    .draw(in: card, angle: -90)

// Stars, deterministic: the same icon every build.
var seed: UInt64 = 20261210
func rnd() -> CGFloat {
    seed = seed &* 6364136223846793005 &+ 1442695040888963407
    return CGFloat((seed >> 33) % 10000) / 10000.0
}
for _ in 0..<90 {
    let x = rnd() * S, y = 260 + rnd() * 740
    let r = 1.2 + rnd() * 2.4
    NSColor(calibratedWhite: 1, alpha: 0.20 + rnd() * 0.65).setFill()
    NSBezierPath(ovalIn: NSRect(x: x, y: y, width: r, height: r)).fill()
}

// Ember glow rising from the forge.
func P(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: x, y: y) }
let ctx = NSGraphicsContext.current!.cgContext
let cs = CGColorSpaceCreateDeviceRGB()
func radial(center: NSPoint, from: CGFloat, to: CGFloat, rgb: (CGFloat, CGFloat, CGFloat), peak: CGFloat) {
    let g = CGGradient(colorsSpace: cs,
                       colors: [CGColor(red: rgb.0, green: rgb.1, blue: rgb.2, alpha: peak),
                                CGColor(red: rgb.0, green: rgb.1, blue: rgb.2, alpha: 0)] as CFArray,
                       locations: [0, 1])!
    ctx.drawRadialGradient(g, startCenter: CGPoint(x: center.x, y: center.y), startRadius: from,
                           endCenter: CGPoint(x: center.x, y: center.y), endRadius: to, options: [])
}
radial(center: P(512, 470), from: 40, to: 380, rgb: (1.0, 0.52, 0.14), peak: 0.42)

// The anvil: light iron against the dark, plate over waist over base.
let anvil = NSBezierPath()
let pts: [NSPoint] = [
    P(352, 560), P(672, 560), P(672, 512), P(584, 512), P(548, 462), P(548, 392),
    P(624, 356), P(624, 312), P(400, 312), P(400, 356), P(476, 392), P(476, 462),
    P(440, 512), P(352, 512),
]
anvil.move(to: pts[0])
for p in pts.dropFirst() { anvil.line(to: p) }
anvil.close()
NSGradient(colors: [NSColor(calibratedWhite: 0.96, alpha: 1), NSColor(calibratedWhite: 0.62, alpha: 1)])!
    .draw(in: anvil, angle: 90)
NSColor(calibratedWhite: 1, alpha: 0.85).setStroke()
anvil.lineWidth = 3
anvil.stroke()

// The wand: a bright rod crossing above, with a four-point star at its tip.
let wand = NSBezierPath()
wand.move(to: NSPoint(x: 316, y: 806))
wand.line(to: NSPoint(x: 636, y: 606))
wand.lineWidth = 26
wand.lineCapStyle = .round
NSColor(calibratedRed: 0.85, green: 0.70, blue: 0.52, alpha: 1).setStroke()
wand.stroke()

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
radial(center: P(636, 606), from: 10, to: 150, rgb: (1.0, 0.75, 0.35), peak: 0.55)
let starPath = star(center: NSPoint(x: 636, y: 606), outer: 74, inner: 26)
NSColor(calibratedRed: 1.0, green: 0.87, blue: 0.62, alpha: 1).setFill()
starPath.fill()

// Embers: a few sparks lifting off the anvil.
for _ in 0..<14 {
    let x = 400 + rnd() * 240, y = 580 + rnd() * 180
    let r = 2 + rnd() * 4
    NSColor(calibratedRed: 1.0, green: 0.62 + rnd() * 0.25, blue: 0.25, alpha: 0.5 + rnd() * 0.5).setFill()
    NSBezierPath(ovalIn: NSRect(x: x, y: y, width: r, height: r)).fill()
}

NSGraphicsContext.restoreGraphicsState()
let out = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    .appendingPathComponent("assets/icon-source.png")
try? FileManager.default.createDirectory(at: out.deletingLastPathComponent(), withIntermediateDirectories: true)
try! rep.representation(using: .png, properties: [:])!.write(to: out)
print("wrote \(out.path)")