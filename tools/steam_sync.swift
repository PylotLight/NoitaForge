import Foundation
import Darwin

// Install as pipeline/build/native/steam-sync-wrapper. The C helper continues
// to own Steam API calls; this executable only replaces the shell wrapper.
let fm = FileManager.default
var size: UInt32 = 0
_ = _NSGetExecutablePath(nil, &size)
var buffer = [CChar](repeating: 0, count: Int(size))
guard _NSGetExecutablePath(&buffer, &size) == 0 else {
    fputs("steam-sync: cannot locate executable\n", stderr); exit(1)
}
let invoked = CommandLine.arguments[0]
let executable = invoked.contains("/")
    ? (invoked.hasPrefix("/") ? invoked : fm.currentDirectoryPath + "/" + invoked)
    : String(cString: buffer)
var env = ProcessInfo.processInfo.environment
let executableRoot = (((executable as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent
// The NSH launcher puts the wrapper beside its runner on PATH. Its
// snapshot helper and native pipeline still live under Resources/pipeline.
let root = env["NOITAFORGE_SETUP_CONTENTS"].map { $0 + "/Resources/pipeline" } ?? executableRoot
guard fm.changeCurrentDirectoryPath(root) else {
    fputs("steam-sync: cannot enter pipeline \(root)\n", stderr); exit(1)
}
let home = env["HOME"] ?? NSHomeDirectory()
func nonempty(_ value: String?) -> String? { value.flatMap { $0.isEmpty ? nil : $0 } }
func absolute(_ p: String) -> String { p.hasPrefix("/") ? p : root + "/" + p }
let recorded = (try? String(contentsOfFile: home + "/Library/Application Support/noitaforge/noita", encoding: .utf8))?
    .replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "") ?? ""
let game = nonempty(env["NOITAFORGE_GAME_DIR"]) ?? nonempty(env["NOITA_DIR"])
    ?? nonempty(recorded) ?? home + "/Library/Application Support/noitaforge/game"
let save = absolute(nonempty(env["NOITAFORGE_SAVE"]) ?? home + "/Library/Application Support/noitaforge/AppData/LocalLow/Nolla_Games_Noita")
env["NOITAFORGE_GAME_DIR"] = absolute(game)
env["NOITAFORGE_SAVE"] = save
env["NOITAFORGE_ROOT"] = root

func usage() -> Never {
    print("""
    Usage:
      steam-sync-wrapper test           prove the Steam connection + a remote round-trip
      steam-sync-wrapper sync           pull-first merge: cloud down, local up, nothing deleted
      steam-sync-wrapper pull           download cloud saves over the local ones (snapshots first)
      steam-sync-wrapper list           list the cloud files NoitaForge owns
      steam-sync-wrapper probe [names]  read-only probes; no names: the client's own cloud cache
      steam-sync-wrapper achievements   the game's achievements + achieved states (read-only)
      steam-sync-wrapper prune --yes    delete cloud files whose local save is gone
      steam-sync-wrapper import <folder>  import Windows save00 and save_shared (snapshot first)
      steam-sync-wrapper export <folder> export to <folder>/Nolla_Games_Noita
      steam-sync-wrapper import-cloud [--limit N] [--dest DIR] [--restart-steam-debug]
                                        import Windows AutoCloud saves via Steam's cloud page (snapshot first when dest is the real save root)
                                        Needs Steam's CEF debug port (127.0.0.1:8080): launches Steam with
                                        -cef-enable-debugging when it is closed; --restart-steam-debug consents
                                        to one graceful quit+relaunch when Steam runs without the port.

    Requires Steam running and logged in. The app vendors the Steamworks dylib
    (third_party/steam — the wizard's Steam step confirms it; 'noitaforge.swift
    steam <dylib>' repairs a bad copy). Sync only while the game is closed.
    """)
    exit(2)
}
func err(_ text: String) { fputs(text + "\n", stderr) }
struct Result { let status: Int32; let output: String }
func run(_ tool: String, _ args: [String], capture: Bool = false, quiet: Bool = false) throws -> Result {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    p.arguments = [tool] + args
    p.environment = env
    p.currentDirectoryURL = URL(fileURLWithPath: root)
    let pipe = Pipe()
    if capture { p.standardOutput = pipe }
    else if quiet { p.standardOutput = FileHandle.nullDevice }
    if quiet { p.standardError = FileHandle.nullDevice }
    try p.run()
    let data = capture ? pipe.fileHandleForReading.readDataToEndOfFile() : Data()
    p.waitUntilExit()
    return Result(status: p.terminationReason == .exit ? p.terminationStatus : 128 + p.terminationStatus,
                  output: String(decoding: data, as: UTF8.self))
}
func exitExec(_ bin: String, _ args: [String]) -> Never {
    for (key, value) in env { setenv(key, value, 1) }
    fflush(stdout); fflush(stderr)
    let strings = ([bin] + args).map { strdup($0) }
    var argv = strings + [nil]
    execv(bin, &argv)
    err("steam-sync: cannot execute \(bin): \(String(cString: strerror(errno)))")
    exit(errno == ENOENT ? 127 : 126)
}
func failure(_ message: String) -> NSError {
    NSError(domain: "steam-sync", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
}
func gameClosed() throws {
    for query in [["-x", "noitaforge"], ["-x", "NoitaForge"], ["-f", "MacOS/noitaforge"], ["-f", "MacOS/NoitaForge"], ["-f", "noita\\.exe"]] {
        if try run("pgrep", query, quiet: true).status == 0 {
            throw failure("the game is running — close it first, then sync")
        }
    }
}
// Refuse links and non-regular files so copies cannot escape the selected tree.
// Include directory entries so empty directories are verified as well.
func inventory(_ path: String) throws -> [String: Int64] {
    let attrs = try fm.attributesOfItem(atPath: path)
    guard attrs[.type] as? FileAttributeType == .typeDirectory else { throw failure("not a directory: \(path)") }
    var enumerationError: Error?
    guard let e = fm.enumerator(at: URL(fileURLWithPath: path), includingPropertiesForKeys: nil,
                                errorHandler: { _, error in enumerationError = error; return false }) else {
        throw failure("cannot enumerate \(path)")
    }
    var result: [String: Int64] = [:]
    while let url = e.nextObject() as? URL {
        let rel = String(url.path.dropFirst(URL(fileURLWithPath: path).path.count + 1))
        let a = try fm.attributesOfItem(atPath: url.path)
        switch a[.type] as? FileAttributeType {
        case .typeDirectory: result[rel + "/"] = -1
        case .typeRegular: result[rel] = (a[.size] as? NSNumber)?.int64Value ?? 0
        default: throw failure("refusing link or special file: \(path)/\(rel)")
        }
    }
    if let enumerationError { throw enumerationError }
    return result
}
func overlaps(_ a: String, _ b: String) -> Bool {
    let x = URL(fileURLWithPath: a).resolvingSymlinksInPath().standardizedFileURL.path
    let y = URL(fileURLWithPath: b).resolvingSymlinksInPath().standardizedFileURL.path
    return x == y || x.hasPrefix(y + "/") || y.hasPrefix(x + "/")
}
func reportDiff(_ before: [String: Int64], _ after: [String: Int64]) {
    let b = before.filter { $0.value >= 0 }, a = after.filter { $0.value >= 0 }
    let added = a.keys.filter { b[$0] == nil }.count
    let removed = b.keys.filter { a[$0] == nil }.count
    let changed = a.keys.filter { b[$0] != nil && b[$0] != a[$0] }.count
    print("steam-sync: \(a.count) files verified by size; added=\(added) removed=\(removed) size-changed=\(changed)")
}
func transfer(_ verb: String, _ argument: String) throws {
    try gameClosed()
    let input = absolute(argument)
    let parent = (save as NSString).deletingLastPathComponent
    if verb == "export" {
        let destination = input + "/Nolla_Games_Noita"
        guard !overlaps(save, destination) else { throw failure("source and destination overlap") }
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: input, isDirectory: &isDir), isDir.boolValue else { throw failure("export folder does not exist: \(input)") }
        guard !fm.fileExists(atPath: destination) else { throw failure("refusing to overwrite \(destination)") }
        let original = try inventory(save)
        let stage = input + "/.noitaforge-export-" + UUID().uuidString
        defer { try? fm.removeItem(atPath: stage) }
        try fm.copyItem(atPath: save, toPath: stage)
        guard try inventory(stage) == original else { throw failure("export verification failed") }
        try fm.moveItem(atPath: stage, toPath: destination)
        reportDiff([:], original)
        print("steam-sync: exported \(destination)")
        return
    }
    guard !overlaps(input, save) else { throw failure("source and save root overlap") }
    for name in ["save00", "save_shared"] { _ = try inventory(input + "/" + name) }
    var isDir: ObjCBool = false
    let hadSave = fm.fileExists(atPath: save, isDirectory: &isDir)
    if hadSave && !isDir.boolValue { throw failure("save root is not a directory: \(save)") }
    let before = hadSave ? try inventory(save) : [:]
    var snapshot = ""
    if hadSave {
        let snapRoot = home + "/Library/Application Support/noitaforge/snapshots"
        let name = "pre-windows-import-" + UUID().uuidString
        let helper = root + "/build/native/noitaforge-save"
        guard fm.isExecutableFile(atPath: helper) else { throw failure("snapshot helper missing: \(helper)") }
        print("steam-sync: snapshotting current saves first"); fflush(stdout)
        guard try run(helper, ["snapshot", name]).status == 0 else { throw failure("snapshot failed; import refused") }
        snapshot = snapRoot + "/" + name
        guard try inventory(snapshot) == before else { throw failure("snapshot verification failed; import refused") }
    }
    try fm.createDirectory(atPath: parent, withIntermediateDirectories: true)
    let stage = parent + "/.noitaforge-import-" + UUID().uuidString
    let backup = parent + "/.noitaforge-original-" + UUID().uuidString
    defer { try? fm.removeItem(atPath: stage) }
    if hadSave { try fm.copyItem(atPath: save, toPath: stage) }
    else { try fm.createDirectory(atPath: stage, withIntermediateDirectories: true) }
    for name in ["save00", "save_shared"] {
        let dest = stage + "/" + name
        if fm.fileExists(atPath: dest) { try fm.removeItem(atPath: dest) }
        let original = try inventory(input + "/" + name)
        try fm.copyItem(atPath: input + "/" + name, toPath: dest)
        guard try inventory(dest) == original else { throw failure("import verification failed for \(name); original unchanged") }
    }
    let after = try inventory(stage)
    var movedOld = false
    do {
        if hadSave { try fm.moveItem(atPath: save, toPath: backup); movedOld = true }
        #if TRANSFER_TEST
        if env["NOITAFORGE_TEST_IMPORT_FAIL_AFTER_SWAP"] == "1" { throw failure("injected import failure") }
        #endif
        try fm.moveItem(atPath: stage, toPath: save)
        guard try inventory(save) == after else { throw failure("installed copy failed verification") }
    } catch {
        if movedOld {
            do {
                if fm.fileExists(atPath: save) { try fm.moveItem(atPath: save, toPath: stage) }
                try fm.moveItem(atPath: backup, toPath: save)
            } catch {
                let rollbackError = error
                do {
                    guard !fm.fileExists(atPath: save) else { throw failure("save root still occupied") }
                    try fm.copyItem(atPath: snapshot, toPath: save)
                    guard try inventory(save) == before else { throw failure("snapshot rollback verification failed") }
                } catch {
                    throw failure("rollback failed; original retained at \(backup), snapshot at \(snapshot): \(rollbackError.localizedDescription); \(error.localizedDescription)")
                }
            }
        } else if !hadSave && fm.fileExists(atPath: save) { try? fm.moveItem(atPath: save, toPath: stage) }
        throw error
    }
    if movedOld { try? fm.removeItem(atPath: backup) }
    reportDiff(before, after)
    print("steam-sync: imported \(save)" + (snapshot.isEmpty ? " (no previous save)" : "; snapshot \(snapshot)"))
}
// CDP helpers for import-cloud (Steam CEF debug port, 127.0.0.1:8080).
/// Loopback CDP session: explicitly no proxies (upstream `.proxy(None)`).
let cdpSession: URLSession = {
    let c = URLSessionConfiguration.ephemeral
    c.connectionProxyDictionary = ["AutoDetectEnable": false, "HTTPEnable": false,
                                    "HTTPSEnable": false, "SOCKSEnable": false, "FTPEnable": false]
    return URLSession(configuration: c)
}()

func httpSync(_ url: URL, method: String = "GET", timeout: TimeInterval = 30) -> (Int, Data)? {
    var req = URLRequest(url: url)
    req.httpMethod = method
    req.timeoutInterval = timeout
    let sem = DispatchSemaphore(value: 0)
    var outData: Data? = nil
    var outCode = -1
    let t = cdpSession.dataTask(with: req) { d, r, _ in
        outData = d
        outCode = (r as? HTTPURLResponse)?.statusCode ?? -1
        sem.signal()
    }
    t.resume()
    if sem.wait(timeout: .now() + timeout) == .timedOut { return nil }
    guard outCode == 200, let outData else { return nil }
    return (outCode, outData)
}
func cdpListTargets() -> [[String: Any]]? {
    guard let (_, data) = httpSync(URL(string: "http://127.0.0.1:8080/json/list")!),
          let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return nil }
    return arr
}
final class CDPSocket {
    let task: URLSessionWebSocketTask
    let lock = NSLock()
    var buffer: [String] = []
    var nextId = 1
    init(url: URL) {
        task = cdpSession.webSocketTask(with: url)
        task.resume()
        receiveLoop()
    }
    func receiveLoop() {
        task.receive { result in
            guard case .success(let msg) = result else { return }
            let s: String
            switch msg {
            case .string(let str): s = str
            case .data(let d): s = String(data: d, encoding: .utf8) ?? ""
            @unknown default: s = ""
            }
            self.lock.lock(); self.buffer.append(s); self.lock.unlock()
            self.receiveLoop()
        }
    }
    func evaluate(_ expr: String, timeout: TimeInterval) throws -> String {
        let id = nextId; nextId += 1
        let payload: [String: Any] = ["id": id, "method": "Runtime.evaluate",
                                      "params": ["expression": expr, "returnByValue": true, "awaitPromise": true]]
        let data = try JSONSerialization.data(withJSONObject: payload)
        let sem = DispatchSemaphore(value: 0)
        task.send(.string(String(data: data, encoding: .utf8)!)) { _ in sem.signal() }
        _ = sem.wait(timeout: .now() + 10)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            lock.lock(); let msgs = buffer; buffer.removeAll(); lock.unlock()
            for m in msgs {
                guard let obj = try? JSONSerialization.jsonObject(with: Data(m.utf8)) as? [String: Any],
                      let rid = obj["id"] as? Int, rid == id else { continue }
                guard let result = obj["result"] as? [String: Any] else { continue }
                if let exc = result["exceptionDetails"] as? [String: Any] {
                    throw failure("CDP evaluate failed: \((exc["text"] as? String) ?? "unknown")")
                }
                if let r = result["result"] as? [String: Any], let v = r["value"] as? String { return v }
                return ""
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        throw failure("CDP Runtime.evaluate timed out")
    }
    func rpc(_ method: String, _ params: [String: Any], timeout: TimeInterval = 15) throws -> [String: Any] {
        let id = nextId; nextId += 1
        let payload: [String: Any] = ["id": id, "method": method, "params": params]
        let data = try JSONSerialization.data(withJSONObject: payload)
        let sem = DispatchSemaphore(value: 0)
        task.send(.string(String(data: data, encoding: .utf8)!)) { _ in sem.signal() }
        _ = sem.wait(timeout: .now() + 10)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            lock.lock(); let msgs = buffer; buffer.removeAll(); lock.unlock()
            for m in msgs {
                guard let obj = try? JSONSerialization.jsonObject(with: Data(m.utf8)) as? [String: Any],
                      let rid = obj["id"] as? Int, rid == id else { continue }
                if let errObj = obj["error"] as? [String: Any] {
                    throw failure("CDP \(method) failed: \((errObj["message"] as? String) ?? "unknown error")")
                }
                if let result = obj["result"] as? [String: Any] { return result }
                return [:]
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        throw failure("CDP \(method) timed out")
    }
    func close() { task.cancel(with: .goingAway, reason: nil) }
}
func isSafeRel(_ name: String) -> Bool {
    if name.isEmpty || name.hasPrefix("/") { return false }
    for comp in name.split(separator: "/", omittingEmptySubsequences: false) {
        if comp.isEmpty || comp == ".." { return false }
    }
    return true
}
func downloadCloudFile(urlStr: String, destPath: String) throws {
    guard let url = URL(string: urlStr) else { throw failure("bad download URL \(urlStr)") }
    let parent = (destPath as NSString).deletingLastPathComponent
    try fm.createDirectory(atPath: parent, withIntermediateDirectories: true)
    // Download to a temp sibling and rename over the destination only on
    // success: a failed attempt (e.g. curl -o on an HTTP error, which may
    // truncate its output) must never clobber a good file already there —
    // reruns are idempotent overwrites and rely on that.
    let tmpPath = parent + "/.noitaforge-download-" + UUID().uuidString
    defer { try? fm.removeItem(atPath: tmpPath) }
    func installTmp() throws {
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: destPath, isDirectory: &isDir) {
            guard !isDir.boolValue else { throw failure("destination is a directory: \(destPath)") }
            try fm.removeItem(atPath: destPath)
        }
        try fm.moveItem(atPath: tmpPath, toPath: destPath)
    }
    var lastErr = "no attempt"
    // URLSession then curl, twice (CDN tokens occasionally 404 transiently
    // under load — observed 35/798 in the first full sweep).
    for attempt in 0..<2 {
        var req = URLRequest(url: url)
        req.timeoutInterval = 120
        let sem = DispatchSemaphore(value: 0)
        var data: Data? = nil
        var code = -1
        var urlErr: Error? = nil
        let t = URLSession.shared.dataTask(with: req) { d, r, e in
            data = d; urlErr = e; code = (r as? HTTPURLResponse)?.statusCode ?? -1; sem.signal()
        }
        t.resume()
        _ = sem.wait(timeout: .now() + 130)
        if code == 200, let data {
            try data.write(to: URL(fileURLWithPath: tmpPath))
            try installTmp()
            return
        }
        lastErr = urlErr?.localizedDescription ?? "HTTP \(code)"
        let r = try run("/usr/bin/curl", ["-fsSL", "-o", tmpPath, urlStr])
        if r.status == 0 {
            try installTmp()
            return
        }
        lastErr += "; curl exit \(r.status)"
        if attempt == 0 { Thread.sleep(forTimeInterval: 1.0) }
    }
    throw failure("download failed (\(lastErr))")
}
struct CloudRow { var folder: String; var name: String; var url: String }

func importCloud(_ rest: [String]) throws {
    var limit: Int? = nil
    var destArg: String? = nil
    var restartDebug = false
    let guiProtocol = env["NOITAFORGE_GUI_PROTOCOL"] == "1"
    func marker(_ s: String) {
        if guiProtocol { print("@@ \(s)"); fflush(stdout) }
    }
    var i = 0
    while i < rest.count {
        switch rest[i] {
        case "--limit":
            guard i + 1 < rest.count, let n = Int(rest[i + 1]), n > 0 else {
                err("usage: steam-sync-wrapper import-cloud [--limit N] [--dest DIR] [--restart-steam-debug]"); exit(2)
            }
            limit = n; i += 2
        case "--dest":
            guard i + 1 < rest.count else {
                err("usage: steam-sync-wrapper import-cloud [--limit N] [--dest DIR] [--restart-steam-debug]"); exit(2)
            }
            destArg = rest[i + 1]; i += 2
        case "--restart-steam-debug":
            restartDebug = true; i += 1
        default:
            err("usage: steam-sync-wrapper import-cloud [--limit N] [--dest DIR] [--restart-steam-debug]"); exit(2)
        }
    }
    try gameClosed()
    // Names already carry the "Nolla_Games_Noita/" prefix, so the default
    // dest is the save root's parent (LocalLow): files land at
    // <dest>/Nolla_Games_Noita/... matching the existing save layout.
    let saveParent = (save as NSString).deletingLastPathComponent
    let dest = absolute(destArg ?? saveParent)
    let isRealSaveDest = URL(fileURLWithPath: dest).resolvingSymlinksInPath().standardizedFileURL.path
        == URL(fileURLWithPath: saveParent).resolvingSymlinksInPath().standardizedFileURL.path
    // Detected-count line (shared vdf probe): used as the progress total
    // for @@ progress:detail markers. Never a gate — the sweep's own
    // page walk + end verification stay authoritative.
    let detectedCount = steamDetectedWindowsSaveCount()
    if let detectedCount {
        print("steam-sync: detected \(detectedCount) Windows save file(s) in Steam's cloud cache")
    } else {
        print("steam-sync: no Steam cloud cache (remotecache.vdf) found — detected count unknown, progress total estimated from pages as they arrive")
    }
    fflush(stdout)
    var progressTotal = detectedCount ?? 0
    var downloadedBytes: Int64 = 0
    // Steam CEF debug port must be reachable before any snapshot/write.
    // Shared state machine (tools/steam_sync_core.swift): ready = no-op;
    // Steam closed = launch with -cef-enable-debugging; Steam running
    // without the port = graceful restart only with --restart-steam-debug.
    // Never force-kills Steam. Throws naming port 8080 on any failure.
    try ensureSteamDebugPort(allowRestart: restartDebug) { msg in
        print("steam-sync: \(msg)"); fflush(stdout)
    }
    // Reuse-first scan (Qwen delta): never navigate/close a pre-existing
    // Steam page; our sweep always uses its own single owned target below.
    if let targets = cdpListTargets(),
       let existing = targets.first(where: { (($0["url"] as? String) ?? "").contains("remotestorageapp") }),
       let eid = existing["id"] as? String {
        print("steam-sync: existing remotestorage page \(eid.prefix(8)) present — leaving it untouched, using owned sweep target")
        fflush(stdout)
    }
    func pageURL(_ index: Int) -> String {
        "https://store.steampowered.com/account/remotestorageapp/?appid=881100&index=\(index)"
    }
    // ONE owned target for the whole sweep (never per-page windows, never
    // touching pre-existing Steam targets): prefer browser-level
    // Target.createTarget background:true via /json/version; fall back to a
    // single foreground HTTP /json/new target. Caller closes exactly once.
    func openSweepTarget() throws -> (tid: String, mode: String, pageSock: CDPSocket, browserSock: CDPSocket?) {
        let firstURL = pageURL(0)
        if let (code, data) = httpSync(URL(string: "http://127.0.0.1:8080/json/version")!),
           code == 200,
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let browserWS = obj["webSocketDebuggerUrl"] as? String,
           let browserURL = URL(string: browserWS) {
            let browser = CDPSocket(url: browserURL)
            if let res = try? browser.rpc("Target.createTarget", ["url": firstURL, "background": true], timeout: 15),
               let tid = res["targetId"] as? String {
                var modeStr = "background"
                if let wi = try? browser.rpc("Browser.getWindowForTarget", ["targetId": tid], timeout: 5),
                   let wid = wi["windowId"] as? Int {
                    if (try? browser.rpc("Browser.setWindowBounds",
                                          ["windowId": wid, "bounds": ["windowState": "minimized"]], timeout: 5)) != nil {
                        modeStr = "background-minimized"
                    }
                }
                let deadline = Date().addingTimeInterval(10)
                while Date() < deadline {
                    if let targets = cdpListTargets(),
                       let t = targets.first(where: { $0["id"] as? String == tid }),
                       let ws = t["webSocketDebuggerUrl"] as? String, let wsURL = URL(string: ws) {
                        return (tid, modeStr, CDPSocket(url: wsURL), browser)
                    }
                    Thread.sleep(forTimeInterval: 0.25)
                }
                _ = try? browser.rpc("Target.closeTarget", ["targetId": tid], timeout: 5)
            }
            browser.close()
        }
        var cs = CharacterSet.alphanumerics
        cs.insert(charactersIn: "-._~")
        let enc = firstURL.addingPercentEncoding(withAllowedCharacters: cs) ?? firstURL
        guard let res = httpSync(URL(string: "http://127.0.0.1:8080/json/new?" + enc)!, method: "PUT"),
              let obj = try? JSONSerialization.jsonObject(with: res.1) as? [String: Any],
              let tid = obj["id"] as? String,
              let wsStr = obj["webSocketDebuggerUrl"] as? String, let wsURL = URL(string: wsStr) else {
            throw failure("CDP target creation failed (browser createTarget and /json/new both refused)")
        }
        return (tid, "foreground", CDPSocket(url: wsURL), nil)
    }
    func pollRows(sock: CDPSocket, prevSig: String?) throws -> (rows: [CloudRow], sig: String) {
        let expr = #"JSON.stringify(Array.from(document.querySelectorAll('.accountTable tr')).map(tr => { const td = tr.querySelectorAll('td'); if (!td.length) return null; const a = tr.querySelector('a[href*="steamusercontent"]'); return {folder: (td[0] ? td[0].innerText.trim() : ''), name: (td[1] ? td[1].innerText.trim() : ''), size: (td[2] ? td[2].innerText.trim() : ''), url: a ? a.href : ''}; }).filter(Boolean))"#
        let deadline = Date().addingTimeInterval(30)
        var sawEmptyAfterComplete = false
        while Date() < deadline {
            if let path = try? sock.evaluate("location.pathname", timeout: 5), path.contains("/login") {
                throw failure("Steam is showing a login page — log in to Steam first, then re-run import-cloud")
            }
            if let s = try? sock.evaluate(expr, timeout: 10),
               let data = s.data(using: .utf8),
               let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                if !arr.isEmpty {
                    let rows = arr.map { CloudRow(folder: $0["folder"] as? String ?? "",
                                                   name: $0["name"] as? String ?? "",
                                                   url: $0["url"] as? String ?? "") }
                    let sig = (rows.first?.name ?? "") + "|" + (rows.first?.url ?? "")
                    if prevSig == nil || sig != prevSig { return (rows, sig) }
                } else if (try? sock.evaluate("document.readyState", timeout: 5)) == "complete" {
                    sawEmptyAfterComplete = true
                }
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
        if sawEmptyAfterComplete { return ([], "") }
        throw failure("timed out waiting for remotestorage rows")
    }
    var snapshot = ""
    var isDir: ObjCBool = false
    if isRealSaveDest, fm.fileExists(atPath: save, isDirectory: &isDir), isDir.boolValue {
        let before = try inventory(save)
        let snapRoot = home + "/Library/Application Support/noitaforge/snapshots"
        let name = "pre-import-cloud-" + UUID().uuidString
        let helper = root + "/build/native/noitaforge-save"
        if !fm.isExecutableFile(atPath: helper) {
            // Same on-demand build as the sync/pull snapshot path below:
            // tools/ ships in the bundle, so this also covers a bundle that
            // missed the prebuilt helper.
            err("steam-sync: building the snapshot helper (build.swift gui)")
            let build = try run("swift", [root + "/tools/build.swift", "gui"], capture: true)
            guard build.status == 0, fm.isExecutableFile(atPath: helper) else {
                throw failure("snapshot helper missing and could not be built: \(helper)")
            }
        }
        print("steam-sync: snapshotting current saves first"); fflush(stdout)
        guard try run(helper, ["snapshot", name]).status == 0 else { throw failure("snapshot failed; import refused") }
        snapshot = snapRoot + "/" + name
        guard try inventory(snapshot) == before else { throw failure("snapshot verification failed; import refused") }
        marker("state:snapshot \(snapshot)")
    }
    let sweep = try openSweepTarget()
    print("steam-sync: CDP owned target \(sweep.tid.prefix(8)) created (\(sweep.mode))")
    fflush(stdout)
    var sweepClosed = false
    defer {
        if !sweepClosed {
            sweepClosed = true
            sweep.pageSock.close()
            if let b = sweep.browserSock {
                _ = try? b.rpc("Target.closeTarget", ["targetId": sweep.tid], timeout: 5)
                b.close()
            }
            _ = httpSync(URL(string: "http://127.0.0.1:8080/json/close/\(sweep.tid)")!, method: "PUT", timeout: 10)
            print("steam-sync: CDP owned target \(sweep.tid.prefix(8)) closed")
            fflush(stdout)
        }
    }
    var fetched = 0
    var failures: [String] = []   // true failures only: unsafe paths + non-404 download errors
    var seen = Set<String>()
    var totalKept = 0
    var reachedEnd = false
    var downloadedNames: [String] = []
    var keptExistingCount = 0     // CDN-404 downloads satisfied by a local copy (size > 0)
    var keptExistingNames: [String] = []
    var missingNames: [String] = [] // CDN-404 with no local copy: one retry pass at the end
    var pageIndexByName: [String: Int] = [:]
    var pageIndex = 0
    var pageNo = 0
    var prevSig: String? = nil

    func isCDN404(_ error: Error) -> Bool {
        let d = error.localizedDescription
        return d.contains("HTTP 404") || d.contains("curl exit 22")
    }
    func existingFileSize(_ path: String) -> Int64? {
        guard let a = try? fm.attributesOfItem(atPath: path),
              (a[.type] as? FileAttributeType) == .typeRegular else { return nil }
        let sz = (a[.size] as? NSNumber)?.int64Value ?? 0
        return sz > 0 ? sz : nil
    }
    // Bounded-concurrency batch download (6 in flight): counters and
    // @@ markers serialize on one lock; downloadCloudFile is thread-safe
    // (unique temp sibling per file, one curl process per attempt).
    // 404 verdicts: local copy present (size > 0) -> keptExisting; no
    // local copy -> missingNames for the end-of-sweep retry pass.
    func runBatch(_ jobs: [(name: String, url: String)]) {
        let group = DispatchGroup()
        let sem = DispatchSemaphore(value: 6)
        let lock = NSLock()
        for job in jobs {
            sem.wait()
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { sem.signal(); group.leave() }
                let destPath = dest + "/" + job.name
                do {
                    try downloadCloudFile(urlStr: job.url, destPath: destPath)
                    let size = ((try? fm.attributesOfItem(atPath: destPath))?[.size] as? NSNumber)?.int64Value ?? 0
                    lock.lock()
                    fetched += 1
                    downloadedBytes += size
                    downloadedNames.append(job.name)
                    marker("progress:detail fetched=\(fetched) total=\(progressTotal) bytes=\(downloadedBytes) file=\(job.name)")
                    lock.unlock()
                } catch {
                    lock.lock()
                    if isCDN404(error), let sz = existingFileSize(destPath) {
                        keptExistingCount += 1
                        keptExistingNames.append(job.name)
                        marker("progress:keptExisting \(keptExistingCount)")
                        err("steam-sync: kept existing \(job.name) (CDN 404; local copy \(sz) bytes)")
                    } else if isCDN404(error) {
                        missingNames.append(job.name)
                    } else {
                        failures.append("\(job.name): \(error.localizedDescription)")
                    }
                    lock.unlock()
                }
            }
        }
        group.wait()
    }
    // Keep the real importer sequential until Steam CDN URL lifetime and
    // cancellation across navigation are established. The same orchestration
    // is tested offline with synthetic page and batch boundaries.
    try steamPageBatches(prefetch: false, load: { index in
        if index > 0 {
            _ = try sweep.pageSock.rpc("Page.navigate", ["url": pageURL(index)], timeout: 15)
        }
        return try pollRows(sock: sweep.pageSock, prevSig: prevSig)
    }, prepare: { index, page in
        pageIndex = index
        pageNo += 1
        let (rows, sig) = page
        if !sig.isEmpty { prevSig = sig }
        let keptRows = rows.filter { $0.folder == "WinAppDataLocalLow" && $0.name.hasPrefix("Nolla_Games_Noita/") && !$0.url.isEmpty }
        print("steam-sync: page \(pageNo) (index=\(pageIndex)): \(rows.count) row(s), \(keptRows.count) Windows save(s)")
        fflush(stdout)
        marker("progress:page \(pageNo)")
        if detectedCount == nil { progressTotal = max(progressTotal, pageIndex + rows.count) }
        // Queue this page's batch first (so --limit still stops at exactly
        // N accounted files: fetched + keptExisting), then run it at
        // bounded concurrency.
        var jobs: [(name: String, url: String)] = []
        for row in keptRows {
            if let limit, fetched + keptExistingCount + jobs.count >= limit { break }
            if seen.contains(row.name) { continue }
            seen.insert(row.name)
            totalKept += 1
            guard isSafeRel(row.name) else {
                failures.append("\(row.name): unsafe path")
                continue
            }
            pageIndexByName[row.name] = pageIndex
            jobs.append((row.name, row.url))
        }
        return (rows.count >= 50, {
            runBatch(jobs)
            marker("progress:files \(fetched)")
            if let limit, fetched + keptExistingCount >= limit { return false }
            if rows.count < 50 { reachedEnd = true; return false }
            return true
        })
    })
    // One retry pass for CDN-404 files that had no local copy: re-extract
    // their pages once (fresh CDN URLs), then download again. The sweep
    // target is still open (closed by the defer at scope exit). Only as
    // many missing files as are still needed to reach the expected count
    // are retried (in --limit runs a 404 surplus past the limit is not a
    // failure once the limit is accounted; in a full run every missing
    // file is needed).
    let expectedPreRetry = reachedEnd ? totalKept : (limit ?? totalKept)
    let neededCount = expectedPreRetry - (fetched + keptExistingCount)
    if !missingNames.isEmpty && neededCount > 0 {
        let retryNames = Array(missingNames.prefix(neededCount))
        print("steam-sync: retrying \(retryNames.count) missing file(s) with freshly extracted URLs")
        fflush(stdout)
        var stillMissing: [String] = []
        let byPage = Dictionary(grouping: retryNames, by: { pageIndexByName[$0] ?? 0 })
        for page in byPage.keys.sorted() {
            let names = byPage[page] ?? []
            _ = try sweep.pageSock.rpc("Page.navigate", ["url": pageURL(page)], timeout: 15)
            let (rows2, _) = try pollRows(sock: sweep.pageSock, prevSig: page == pageIndex ? "__retry__" : prevSig)
            let fresh = Dictionary(uniqueKeysWithValues: rows2.filter { names.contains($0.name) }.map { ($0.name, $0.url) })
            for name in names {
                guard let url = fresh[name], !url.isEmpty else { stillMissing.append(name); continue }
                let destPath = dest + "/" + name
                do {
                    try downloadCloudFile(urlStr: url, destPath: destPath)
                    fetched += 1
                    downloadedNames.append(name)
                    let size = ((try? fm.attributesOfItem(atPath: destPath))?[.size] as? NSNumber)?.int64Value ?? 0
                    downloadedBytes += size
                    marker("progress:detail fetched=\(fetched) total=\(progressTotal) bytes=\(downloadedBytes) file=\(name)")
                } catch {
                    if isCDN404(error), let sz = existingFileSize(destPath) {
                        keptExistingCount += 1
                        keptExistingNames.append(name)
                        marker("progress:keptExisting \(keptExistingCount)")
                        err("steam-sync: kept existing \(name) (CDN 404 on retry; local copy \(sz) bytes)")
                    } else {
                        stillMissing.append(name)
                    }
                }
            }
        }
        missingNames = stillMissing
    } else if !missingNames.isEmpty {
        // Limit already accounted by later rows: surplus 404s past the
        // limit are not failures (sequential --limit semantics).
        missingNames = []
    }
    // Steam Cloud does not sync empty folders, so slots that were never
    // played on Windows land without persistent/ (the save validator
    // warns on that and the game creates it on first use). Mirror the
    // Windows local layout now for every slot we actually downloaded into.
    var filledSlots = Set<String>()
    for n in downloadedNames + keptExistingNames {
        let comps = n.split(separator: "/")
        if comps.count >= 2, comps[1].hasPrefix("save"),
           comps[1].dropFirst(4).allSatisfy({ $0.isNumber }) {
            filledSlots.insert(String(comps[1]))
        }
    }
    for slot in filledSlots.sorted() {
        let pdir = dest + "/Nolla_Games_Noita/" + slot + "/persistent"
        var isDir: ObjCBool = false
        if !fm.fileExists(atPath: pdir, isDirectory: &isDir) {
            do {
                try fm.createDirectory(atPath: pdir, withIntermediateDirectories: true)
                print("steam-sync: created missing persistent/ for \(slot) (Steam Cloud does not sync empty folders)")
                fflush(stdout)
            } catch {
                err("steam-sync: could not create persistent/ for \(slot): \(error.localizedDescription)")
            }
        }
    }
    if !failures.isEmpty {
        throw failure("import-cloud: \(failures.count) download(s) failed, first: \(failures.prefix(3).joined(separator: "; "))")
    }
    if !missingNames.isEmpty {
        throw failure("import-cloud: \(missingNames.count) file(s) still missing after retry (CDN 404, no local copy), first: \(missingNames.prefix(3).joined(separator: "; "))")
    }
    let expected = reachedEnd ? totalKept : (limit ?? totalKept)
    guard fetched + keptExistingCount == expected else {
        throw failure("verification failed: fetched \(fetched) + kept existing \(keptExistingCount) of \(expected) expected file(s)")
    }
    var present = 0
    for n in downloadedNames + keptExistingNames where fm.fileExists(atPath: dest + "/" + n) { present += 1 }
    guard present == fetched + keptExistingCount else {
        throw failure("verification failed: \(present) of \(fetched + keptExistingCount) accounted files present under \(dest)")
    }
    marker("done:imported \(fetched) keptExisting=\(keptExistingCount)")
    print("steam-sync: imported \(fetched) file(s) into \(dest)" + (keptExistingCount > 0 ? "; \(keptExistingCount) kept existing (CDN 404)" : "") + (snapshot.isEmpty ? "" : "; snapshot \(snapshot)"))
}

let args = Array(CommandLine.arguments.dropFirst())
guard let cmd = args.first else { usage() }
let source = root + "/tools/steam_sync.c"
let bin = root + "/build/native/steam-sync"
do {
    if cmd == "import" || cmd == "export" {
        guard args.count == 2 else { err("usage: steam-sync-wrapper \(cmd) <folder>"); exit(2) }
        try transfer(cmd, args[1])
        exit(0)
    }
    // import-cloud is CDP-only: handle it BEFORE the C-helper build and the
    // libsteam_api.dylib guard below (neither is needed on this path).
    if cmd == "import-cloud" {
        try importCloud(Array(args.dropFirst()))
        exit(0)
    }
    try fm.createDirectory(atPath: (bin as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    let hashResult = try run("shasum", ["-a", "256", source], capture: true)
    guard hashResult.status == 0, let hash = hashResult.output.split(whereSeparator: { $0.isWhitespace }).first else { exit(hashResult.status == 0 ? 1 : hashResult.status) }
    let prior = (try? String(contentsOfFile: bin + ".sha256", encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)) ?? ""
    if !fm.isExecutableFile(atPath: bin) || prior != hash {
        err("steam-sync: building steam-sync")
        let compile = try run("xcrun", ["clang", "-O2", "-Wall", "-Wextra", "-o", bin, source])
        guard compile.status == 0 else { exit(compile.status) }
        _ = try? run("codesign", ["-s", "-", "-f", bin], quiet: true)
        try (String(hash) + "\n").write(toFile: bin + ".sha256", atomically: true, encoding: .utf8)
    }
    if nonempty(env["NOITAFORGE_STEAM"]) == nil || env["NOITAFORGE_STEAM"] == "off" {
        // P1.1 discovery order: the repo/pipeline build tree first, then an
        // app bundle's Contents/Frameworks (the launcher sets
        // NOITAFORGE_STEAM for game launches; the wrapper must find the
        // bundled copy too when run from the Setup app).
        var candidates = [root + "/build/steam_api"]
        var up = (executable as NSString).deletingLastPathComponent
        for _ in 0..<6 {
            let parent = (up as NSString).deletingLastPathComponent
            if parent == up { break }
            up = parent
            if fm.fileExists(atPath: up + "/Contents/Frameworks/libsteam_api.dylib") {
                candidates.append(up + "/Contents/Frameworks")
                break
            }
        }
        if let dir = candidates.first(where: { fm.fileExists(atPath: $0 + "/libsteam_api.dylib") }) {
            env["NOITAFORGE_STEAM"] = dir
        } else {
            err("steam-sync: no libsteam_api.dylib — the app vendors one (third_party/steam); run the wizard's Steam step or 'noitaforge.swift steam <path-to-dylib>' to place a copy")
            exit(1)
        }
    }
    if ["sync", "pull", "prune"].contains(cmd) {
        for query in [["-x", "noitaforge"], ["-x", "NoitaForge"], ["-f", "MacOS/noitaforge"], ["-f", "MacOS/NoitaForge"], ["-f", "noita\\.exe"]] {
            if try run("pgrep", query, quiet: true).status == 0 {
                err("steam-sync: the game is running — close it first, then sync"); exit(1)
            }
        }
    }
    if cmd == "probe" && args.count == 1 {
        let base = home + "/Library/Application Support/Steam/userdata"
        let users = ((try? fm.contentsOfDirectory(atPath: base)) ?? []).sorted()
        let limitText = nonempty(env["PROBE_NAMES"]) ?? "24"
        let limit = Int(limitText) ?? 0
        let re = try NSRegularExpression(pattern: "\"Nolla_Games_Noita/[^\"]*\"")
        var names: [String] = []
        for user in users {
            let file = base + "/" + user + "/881100/remotecache.vdf"
            guard let text = try? String(contentsOfFile: file, encoding: .utf8) else { continue }
            if limit <= 0 { err("head: illegal line count -- \(limitText)"); continue }
            let range = NSRange(text.startIndex..., in: text)
            let matches = re.matches(in: text, range: range)
            for match in matches.prefix(max(0, limit)) {
                if let r = Range(match.range, in: text) { names.append(String(text[r].dropFirst().dropLast())) }
            }
        }
        if !names.isEmpty {
            err("steam-sync: probing \(names.count) name(s) from the client's cloud cache (PROBE_NAMES=N to change)")
            exitExec(bin, ["probe"] + names)
        }
        err("steam-sync: no cloud cache found for appid 881100 — probing canonical names")
    }
    var isDirectory: ObjCBool = false
    if ["sync", "pull"].contains(cmd), nonempty(env["NOITAFORGE_SKIP_SNAPSHOT"]) == nil,
       fm.fileExists(atPath: save, isDirectory: &isDirectory), isDirectory.boolValue,
       !((try? fm.contentsOfDirectory(atPath: save)) ?? []).isEmpty {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let base = "pre-cloud-\(cmd)-" + formatter.string(from: Date())
        let snap = home + "/Library/Application Support/noitaforge/snapshots"
        var name = base, i = 1
        while fm.fileExists(atPath: snap + "/" + name) { i += 1; name = "\(base)-\(i)" }
        print("steam-sync: snapshotting current saves first (undo: noitaforge.swift snapshot restore \(name))")
        fflush(stdout)
        let snapshotBin = root + "/build/native/noitaforge-save"
        if !fm.isExecutableFile(atPath: snapshotBin) {
            let build = try run("swift", [root + "/tools/build.swift", "gui"], capture: true)  // cont-deletion: native build driver (was build_setup_gui.sh)
            guard build.status == 0 else { exit(build.status) }
        }
        let snapshot = try run(snapshotBin, ["snapshot", name])
        guard snapshot.status == 0 else { exit(snapshot.status) }
    }
    exitExec(bin, args)
} catch {
    err("steam-sync: \(error.localizedDescription)")
    exit(1)
}
