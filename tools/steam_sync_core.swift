// steam_sync_core.swift: shared Steam CEF debug-port state machine for
// the steam-sync wrapper CLI (tools/steam_sync.swift) and the Setup app's
// Windows Saves card (tools/setup_gui/SetupApp.swift) — the
// cloudfetch_core/save_core precedent. Library file only (no top-level
// code): compile it together with steam_sync.swift (wrapper) or
// SetupApp.swift (app) as listed in tools/build.swift gui().
//
// The port is Steam's own CEF debugging endpoint (127.0.0.1:8080, opened
// only when Steam was launched with -cef-enable-debugging). Probe is a
// shape check (JSON with webSocketDebuggerUrl), so a foreign app owning
// 8080 is distinguished from "Steam not started with the flag".
import Foundation

enum SteamDebugError: Error {
    case message(String)
}

extension SteamDebugError: LocalizedError {
    var errorDescription: String? {
        switch self { case .message(let m): return m }
    }
}

enum SteamDebugProbe {
    case ready
    case noAnswer
    case foreign
}

/// Loopback CDP traffic must bypass any system/env proxy (upstream uses
/// reqwest `.proxy(None)`; a proxying 127.0.0.1:8080 would break the probe).
func steamDebugSession() -> URLSession {
    let c = URLSessionConfiguration.ephemeral
    c.connectionProxyDictionary = ["AutoDetectEnable": false,
                                    "HTTPEnable": false,
                                    "HTTPSEnable": false,
                                    "SOCKSEnable": false,
                                    "FTPEnable": false]
    return URLSession(configuration: c)
}

private let steamDebugSharedSession = steamDebugSession()

func steamDebugProbe(timeout: TimeInterval = 2) -> SteamDebugProbe {
    guard let url = URL(string: "http://127.0.0.1:8080/json/version") else { return .noAnswer }
    var req = URLRequest(url: url)
    req.timeoutInterval = timeout
    let sem = DispatchSemaphore(value: 0)
    var result: SteamDebugProbe = .noAnswer
    steamDebugSharedSession.dataTask(with: req) { data, resp, _ in
        defer { sem.signal() }
        guard let data, let resp = resp as? HTTPURLResponse else { return }
        if resp.statusCode == 200,
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           (obj["webSocketDebuggerUrl"] as? String) != nil {
            result = .ready
        } else {
            result = .foreign
        }
    }.resume()
    _ = sem.wait(timeout: .now() + timeout + 1)
    return result
}

func steamDebugPortReady() -> Bool { steamDebugProbe() == .ready }

func steamAppRunning() -> Bool {
    func pgrep(_ args: [String]) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }
    return pgrep(["-x", "steam_osx"]) || pgrep(["-f", "/Applications/Steam.app"])
}

private func steamRunQuiet(_ exe: String, _ args: [String]) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exe)
    p.arguments = args
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    try? p.run()
    p.waitUntilExit()
}

func launchSteamDebug() {
    steamRunQuiet("/usr/bin/open", ["-a", "Steam", "--args", "-cef-enable-debugging"])
}

func waitForSteamDebugPort(seconds: Int) -> Bool {
    let deadline = Date().addingTimeInterval(TimeInterval(seconds))
    while Date() < deadline {
        if steamDebugProbe(timeout: 1) == .ready { return true }
        Thread.sleep(forTimeInterval: 1)
    }
    return steamDebugPortReady()
}

func waitForSteamGone(seconds: Int) -> Bool {
    let deadline = Date().addingTimeInterval(TimeInterval(seconds))
    while Date() < deadline {
        if !steamAppRunning() { return true }
        Thread.sleep(forTimeInterval: 0.5)
    }
    return !steamAppRunning()
}

/// Idempotent: returns immediately when the port already answers CDP shape.
/// Never force-kills Steam: the restart path asks it to quit gracefully
/// (osascript) and aborts honestly if it does not close within 30 s.
func ensureSteamDebugPort(allowRestart: Bool, log: (String) -> Void) throws {
    switch steamDebugProbe() {
    case .ready:
        return
    case .foreign:
        throw SteamDebugError.message("port 8080 answers but is not Steam's CDP — another app owns it; close that app, then re-run")
    case .noAnswer:
        break
    }
    if !steamAppRunning() {
        log("launching Steam with -cef-enable-debugging...")
        launchSteamDebug()
        if waitForSteamDebugPort(seconds: 90) { return }
        throw SteamDebugError.message("Steam debug port did not come up within 90s after launch — start Steam manually with: open -a Steam --args -cef-enable-debugging")
    }
    guard allowRestart else {
        throw SteamDebugError.message("cannot reach Steam CEF debug port at http://127.0.0.1:8080/json/list — restart Steam with -cef-enable-debugging (open -a Steam --args -cef-enable-debugging) first, or re-run with --restart-steam-debug")
    }
    log("Steam will quit and reopen with -cef-enable-debugging (in-progress downloads/sessions may interrupt)...")
    steamRunQuiet("/usr/bin/osascript", ["-e", "tell application \"Steam\" to quit"])
    if !waitForSteamGone(seconds: 30) {
        throw SteamDebugError.message("Steam did not quit within 30s — quit it manually, then re-run (import-cloud --restart-steam-debug)")
    }
    log("relaunching Steam with -cef-enable-debugging...")
    launchSteamDebug()
    if waitForSteamDebugPort(seconds: 90) { return }
    throw SteamDebugError.message("Steam debug port did not come up within 90s after relaunch — another app may own port 8080, or Steam is still updating. Launch manually with: open -a Steam --args -cef-enable-debugging")
}

// MARK: - detected Windows-save count (remotecache.vdf)

/// Count of Windows AutoCloud entries in Steam's cloud cache: entries in
/// `userdata/*/881100/remotecache.vdf` whose key starts with
/// `Nolla_Games_Noita/` and whose block declares `"root" "12"`. Returns
/// nil when no readable cache exists yet. This is the same enumeration
/// the import sweep + external verifiers use; it may lag the web page
/// listing slightly, so callers use it for progress totals, never as a
/// pass/fail gate.
func steamDetectedWindowsSaveCount() -> Int? {
    let fm = FileManager.default
    let base = NSHomeDirectory() + "/Library/Application Support/Steam/userdata"
    let users = ((try? fm.contentsOfDirectory(atPath: base)) ?? []).sorted()
    for user in users {
        let path = base + "/" + user + "/881100/remotecache.vdf"
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { continue }
        return steamParseDetectedCount(text)
    }
    return nil
}

private func steamParseDetectedCount(_ text: String) -> Int {
    guard let keyRe = try? NSRegularExpression(pattern: #"^\s*"((?:[^"\\]|\\.)*)"\s*(\{?)\s*$"#),
          let kvRe = try? NSRegularExpression(pattern: #"^\s*"((?:[^"\\]|\\.)*)"\s+"((?:[^"\\]|\\.)*)"\s*$"#) else { return 0 }
    func delta(_ line: String) -> Int {
        var d = 0, inQuotes = false, escaped = false
        for ch in line {
            if escaped { escaped = false; continue }
            if inQuotes {
                if ch == "\\" { escaped = true } else if ch == "\"" { inQuotes = false }
            } else if ch == "\"" { inQuotes = true }
            else if ch == "{" { d += 1 } else if ch == "}" { d -= 1 }
        }
        return d
    }
    func group(_ m: NSTextCheckingResult, _ idx: Int, in line: String) -> String? {
        guard m.range(at: idx).location != NSNotFound, let r = Range(m.range(at: idx), in: line) else { return nil }
        return String(line[r])
    }
    // Depth-tracked scan: the app block ("881100") is depth 1, each file
    // entry sits at depth 1 with its block at depth 2. NOTE: an unmatched
    // optional regex group reports a zero-length range (not NSNotFound),
    // so "{"-on-same-line is tested by captured text, never by range.
    let lines = text.components(separatedBy: "\n")
    var seen = Set<String>()
    var count = 0
    var depth = 0
    var pendingKey: String? = nil   // entry key at depth 1, awaiting its "{"
    var entryKey: String? = nil     // entry whose block we are inside (depth 2)
    var entryIsRoot12 = false
    for line in lines {
        let range = NSRange(line.startIndex..., in: line)
        if depth == 1, entryKey == nil, let m = keyRe.firstMatch(in: line, range: range),
           let k = group(m, 1, in: line) {
            pendingKey = k
            if group(m, 2, in: line) == "{" {
                entryKey = k; entryIsRoot12 = false; pendingKey = nil
                depth += delta(line)
            }
            continue
        }
        if depth == 1, entryKey == nil, pendingKey != nil,
           line.trimmingCharacters(in: .whitespaces) == "{" {
            entryKey = pendingKey; entryIsRoot12 = false; pendingKey = nil
            depth += delta(line)
            continue
        }
        if depth >= 2, let cur = entryKey {
            if let km = kvRe.firstMatch(in: line, range: range),
               group(km, 1, in: line) == "root", group(km, 2, in: line) == "12" {
                entryIsRoot12 = true
            }
            depth += delta(line)
            if depth == 1 {
                if entryIsRoot12, cur.hasPrefix("Nolla_Games_Noita/"), !seen.contains(cur) {
                    seen.insert(cur); count += 1
                }
                entryKey = nil; entryIsRoot12 = false
            }
            continue
        }
        depth += delta(line)
        if depth == 0 { pendingKey = nil }
    }
    return count
}
