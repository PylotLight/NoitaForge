// uievent click <x> <y> | uievent key <keycode>: post synthetic input so tools/gui_smoke.sh can
// drive the GUI itself. Same trust story as uiprobe: recent macOS gates synthetic events for
// processes without Accessibility permission; gui_smoke.sh reports what it can and cannot do.
import CoreGraphics
import Foundation

let a = CommandLine.arguments
guard a.count >= 2 else { print("usage: uievent click X Y | uievent key CODE"); exit(2) }
func post(_ e: CGEvent?) { if let e { e.post(tap: .cghidEventTap) } }

if a[1] == "click" {
    guard a.count >= 4 else { print("usage: uievent click X Y"); exit(2) }
    let pt = CGPoint(x: Double(a[2])!, y: Double(a[3])!)
    CGWarpMouseCursorPosition(pt)
    post(CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: pt, mouseButton: .left))
    post(CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: pt, mouseButton: .left))
} else if a[1] == "key" {
    guard a.count >= 3 else { print("usage: uievent key CODE [PID]"); exit(2) }
    let code = CGKeyCode(UInt16(a[2])!)
    // a stateful source: synthetic keys with a nil source are dropped by some key windows
    let src = CGEventSource(stateID: .hidSystemState)
    let down = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: true)
    let up = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false)
    if a.count >= 4, let pid = pid_t(a[3]) {
        down?.postToPid(pid); usleep(20_000); up?.postToPid(pid)   // session tap drops keys; the pid tap does not
    } else {
        down?.post(tap: .cghidEventTap); usleep(20_000); up?.post(tap: .cghidEventTap)
    }
} else {
    print("unknown subcommand"); exit(2)
}
