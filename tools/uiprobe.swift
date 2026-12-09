// uiprobe <pid>: can this process drive the GUI? Prints AX trust, and if trusted walks the
// target app's accessibility tree printing buttons and static text with their frames.
// Used by tools/gui_smoke.sh to click real buttons instead of guessing coordinates.
import ApplicationServices
import CoreGraphics
import Foundation

print("AXIsProcessTrusted: \(AXIsProcessTrusted())")
guard CommandLine.arguments.count > 1, let pid = pid_t(CommandLine.arguments[1]) else {
    print("usage: uiprobe <pid>"); exit(2)
}

// Window bounds without AX trust (CGWindowList): lets the smoke test aim even when the
// accessibility tree is closed to us.
if let wl = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .optionIncludingWindow], kCGNullWindowID)
        as? [[String: Any]] {
    for w in wl where (w[kCGWindowOwnerPID as String] as? Int) == Int(pid) {
        if let b = w[kCGWindowBounds as String] as? [String: Any],
           let x = b["X"] as? Double, let y = b["Y"] as? Double,
           let ww = b["Width"] as? Double, let hh = b["Height"] as? Double {
            print("winbounds \(Int(x)) \(Int(y)) \(Int(ww)) \(Int(hh))")
        }
    }
}

func attr(_ el: AXUIElement, _ name: CFString) -> AnyObject? {
    var v: AnyObject?
    return AXUIElementCopyAttributeValue(el, name, &v) == .success ? v : nil
}

func frame(_ el: AXUIElement) -> String {
    var pos = CGPoint.zero; var size = CGSize.zero
    var p: AnyObject?; var s: AnyObject?
    if AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &p) == .success,
       let pv = p, CFGetTypeID(pv) == AXValueGetTypeID() {
        AXValueGetValue(pv as! AXValue, .cgPoint, &pos)
    }
    if AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &s) == .success,
       let sv = s, CFGetTypeID(sv) == AXValueGetTypeID() {
        AXValueGetValue(sv as! AXValue, .cgSize, &size)
    }
    return "\(Int(pos.x)) \(Int(pos.y)) \(Int(size.width)) \(Int(size.height))"
}

func walk(_ els: [AXUIElement], depth: Int) {
    for e in els {
        let role = attr(e, kAXRoleAttribute as CFString) as? String ?? "?"
        let title = attr(e, kAXTitleAttribute as CFString) as? String ?? ""
        if role.contains("Button") || role.contains("StaticText") || role.contains("Window") {
            print("\(String(repeating: "  ", count: depth))\(role) \"\(title)\" frame=\(frame(e))")
        }
        if let kids = attr(e, kAXChildrenAttribute as CFString) as? [AXUIElement], depth < 8 {
            walk(kids, depth: depth + 1)
        }
    }
}

// press a button by title, depth-first: the open panel's Cancel button is the reliable dismiss
func pressTitle(_ els: [AXUIElement], _ want: String) -> Bool {
    for e in els {
        let role = attr(e, kAXRoleAttribute as CFString) as? String ?? ""
        let title = attr(e, kAXTitleAttribute as CFString) as? String ?? ""
        if role.contains("Button") && title == want {
            return AXUIElementPerformAction(e, kAXPressAction as CFString) == .success
        }
        if let kids = attr(e, kAXChildrenAttribute as CFString) as? [AXUIElement], pressTitle(kids, want) {
            return true
        }
    }
    return false
}

let app = AXUIElementCreateApplication(pid)
guard let wl = attr(app, kAXWindowsAttribute as CFString) as? [AXUIElement], !wl.isEmpty else {
    print("no AX window tree (untrusted?): winbounds above are all the smoke test gets"); exit(0)
}

// "uiprobe <pid> cancel": dismiss a modal (open panel) via its window's cancel action.
// Synthetic keyboard events do not land in this context; AX actions do.
if CommandLine.arguments.count > 2 && CommandLine.arguments[2] == "press" && CommandLine.arguments.count > 3 {
    let want = CommandLine.arguments[3]
    for w in wl {
        if let kids = attr(w, kAXChildrenAttribute as CFString) as? [AXUIElement], pressTitle(kids, want) {
            print("pressed \"\(want)\""); exit(0)
        }
    }
    print("no button titled \"\(want)\""); exit(1)
}
if CommandLine.arguments.count > 2 && CommandLine.arguments[2] == "cancel" {
    for w in wl {
        let title = attr(w, kAXTitleAttribute as CFString) as? String ?? ""
        if title == "Noita setup" { continue }
        if AXUIElementPerformAction(w, kAXCancelAction as CFString) == .success {
            print("cancel action sent to window \"\(title)\""); exit(0)
        }
    }
    for w in wl {
        if let kids = attr(w, kAXChildrenAttribute as CFString) as? [AXUIElement], pressTitle(kids, "Cancel") {
            print("pressed Cancel in window \"\(attr(w, kAXTitleAttribute as CFString) as? String ?? "?")\""); exit(0)
        }
    }
    print("no cancellable window found"); exit(1)
}
for w in wl {
    print("window \"\(attr(w, kAXTitleAttribute as CFString) as? String ?? "?")\" frame=\(frame(w))")
    if let kids = attr(w, kAXChildrenAttribute as CFString) as? [AXUIElement] { walk(kids, depth: 1) }
}
