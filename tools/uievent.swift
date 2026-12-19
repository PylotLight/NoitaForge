import CoreGraphics
import Foundation

let a = CommandLine.arguments
guard a.count >= 2 else { print("usage: uievent click X Y | uievent scroll X Y DY | uievent key CODE"); exit(2) }
func post(_ e: CGEvent?) { if let e { e.post(tap: .cghidEventTap) } }

if a[1] == "click" {
    guard a.count >= 4 else { print("usage: uievent click X Y"); exit(2) }
    let pt = CGPoint(x: Double(a[2])!, y: Double(a[3])!)
    CGWarpMouseCursorPosition(pt)
    // A move first, so a hit-testing host's pointer state matches the target.
    post(CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left))
    post(CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: pt, mouseButton: .left))
    usleep(60_000)
    post(CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: pt, mouseButton: .left))
} else if a[1] == "key" {
    guard a.count >= 3 else { print("usage: uievent key CODE [PID]"); exit(2) }
    let code = CGKeyCode(UInt16(a[2])!)
    let src = CGEventSource(stateID: .hidSystemState)
    let down = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: true)
    let up = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false)
    if a.count >= 4, let pid = pid_t(a[3]) {
        down?.postToPid(pid); usleep(20_000); up?.postToPid(pid)   // session tap drops keys; the pid tap does not
    } else {
        down?.post(tap: .cghidEventTap); usleep(20_000); up?.post(tap: .cghidEventTap)
    }
} else if a[1] == "scroll" {
    guard a.count >= 5 else { print("usage: uievent scroll X Y DY"); exit(2) }
    let pt = CGPoint(x: Double(a[2])!, y: Double(a[3])!)
    CGWarpMouseCursorPosition(pt)
    post(CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left))
    let ev = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: Int32(a[4])!, wheel2: 0, wheel3: 0)
    post(ev)
} else if a[1] == "drag" {
    guard a.count >= 6 else { print("usage: uievent drag X1 Y1 X2 Y2"); exit(2) }
    let p1 = CGPoint(x: Double(a[2])!, y: Double(a[3])!)
    let p2 = CGPoint(x: Double(a[4])!, y: Double(a[5])!)
    CGWarpMouseCursorPosition(p1)
    post(CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: p1, mouseButton: .left))
    post(CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: p1, mouseButton: .left))
    for i in 1...24 {
        let t = Double(i) / 24.0
        let p = CGPoint(x: p1.x + (p2.x - p1.x) * t, y: p1.y + (p2.y - p1.y) * t)
        post(CGEvent(mouseEventSource: nil, mouseType: .leftMouseDragged, mouseCursorPosition: p, mouseButton: .left))
        usleep(40_000)
    }
    post(CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: p2, mouseButton: .left))
} else {
    print("unknown subcommand"); exit(2)
}
