// glsnap: capture the Noita window of a running game on an interval, for GL-vs-Metal verification shots.
// Usage: glsnap <outdir> [interval_secs] [max_secs] [title_substring]
// The window is found with CGWindowListCopyWindowInfo and grabbed with the system screencapture
// binary (CGWindowListCreateImage is gone from the current SDK); the same call screenshot.sh makes.
import CoreGraphics
import Foundation

let a = CommandLine.arguments
guard a.count >= 2 else {
    FileHandle.standardError.write("usage: glsnap <outdir> [interval_secs] [max_secs] [title]\n".data(using: .utf8)!)
    exit(2)
}
let outDir = a[1]
let interval = a.count > 2 ? Double(a[2])! : 3.0
let maxSecs = a.count > 3 ? Double(a[3])! : 120.0
let titleWant = a.count > 4 ? a[4] : "Noita - "  // the game's window title prefix; other windows may say Noita
try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

func findWindow() -> (UInt32, String)? {
    guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .optionIncludingWindow], kCGNullWindowID)
        as? [[String: Any]]
    else { return nil }
    for w in list {
        guard let name = w[kCGWindowName as String] as? String, name.hasPrefix(titleWant),
            let layer = w[kCGWindowLayer as String] as? Int, layer == 0,
            let wid = w[kCGWindowNumber as String] as? UInt32, wid != 0,
            let b = w[kCGWindowBounds as String] as? [String: Any],
            let x = b["X"] as? Double, let y = b["Y"] as? Double,
            let ww = b["Width"] as? Double, let hh = b["Height"] as? Double
        else { continue }
        return (wid, String(format: "%.0fx%.0f@%.0f,%.0f", ww, hh, x, y))
    }
    return nil
}

let t0 = Date()
var n = 0
while Date().timeIntervalSince(t0) < maxSecs {
    if let (wid, bounds) = findWindow() {
        n += 1
        let path = "\(outDir)/shot_\(String(format: "%03d", n)).png"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        p.arguments = ["-x", "-o", "-l", "\(wid)", path]
        if (try? p.run()) != nil {
            p.waitUntilExit()
            print(String(format: "t=%.1fs shot %d win %d %@", Date().timeIntervalSince(t0), n, wid, bounds))
            fflush(stdout)
        }
    }
    Thread.sleep(forTimeInterval: interval)
}
print("glsnap: \(n) shots in \(outDir)")
