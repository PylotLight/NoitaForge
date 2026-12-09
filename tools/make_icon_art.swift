// The NoitaForge icon, drawn: one orange anvil on clean Noita-purple. No wand, no stars, no
// triangle -- the mark is the forge and nothing else. Run: swift tools/make_icon_art.swift ->
// assets/icon-source.png, then tools/make_icon.sh derives the .icns set. Reproducible by design.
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

// The card: Noita-purple, a hair of depth so it is not paper-flat, nothing else.
let card = NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: S, height: S), xRadius: 224, yRadius: 224)
card.addClip()
let sky = CGGradient(colorsSpace: cs,
                     colors: [CGColor(red: 0.22, green: 0.12, blue: 0.42, alpha: 1),
                              CGColor(red: 0.13, green: 0.07, blue: 0.28, alpha: 1)] as CFArray,
                     locations: [0, 1])!
ctx.drawRadialGradient(sky, startCenter: CGPoint(x: 512, y: 640), startRadius: 0,
                       endCenter: CGPoint(x: 512, y: 512), endRadius: 1000, options: [])

// The mark: a horned anvil in forge-orange, the only thing on the card.
let anvil = NSBezierPath()
let pts: [NSPoint] = [
    P(288, 552), P(348, 576), P(676, 576), P(736, 552), P(696, 514),
    P(584, 514), P(548, 462), P(548, 396), P(624, 358), P(624, 312),
    P(400, 312), P(400, 358), P(476, 396), P(476, 462), P(440, 514),
    P(328, 514),
]
// Scale the mark up: at 16 px the silhouette still has to read.
let grown = pts.map { P(512 + ($0.x - 512) * 1.25, 452 + ($0.y - 452) * 1.25) }
anvil.move(to: grown[0])
for q in grown.dropFirst() { anvil.line(to: q) }
anvil.close()
anvil.lineJoinStyle = .round
NSGradient(colors: [NSColor(calibratedRed: 1.00, green: 0.62, blue: 0.22, alpha: 1),
                    NSColor(calibratedRed: 0.90, green: 0.42, blue: 0.10, alpha: 1)])!
    .draw(in: anvil, angle: 90)

NSGraphicsContext.restoreGraphicsState()
let out = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    .appendingPathComponent("assets/icon-source.png")
try? FileManager.default.createDirectory(at: out.deletingLastPathComponent(), withIntermediateDirectories: true)
try! rep.representation(using: .png, properties: [:])!.write(to: out)
print("wrote \(out.path)")