// settings_resolver.swift - shared launch-choice resolver (Pass 32,
// docs/AUDIO-PASS-31-SHIP-ASSESSMENT.md s4). Compiled into the Setup
// app, the wizard and the launcher. The settings file is literal
// key=value lines (NOITAFORGE_AUDIO / NOITAFORGE_GL only); it is never
// shell-evaluated and entries are never generically exported.
import Foundation

enum NFSettings {
    static let audioKey = "NOITAFORGE_AUDIO"
    static let glKey = "NOITAFORGE_GL"
    static let audioValues: Set<String> = ["native", "fmod", "lifted-fmod"]  // cont54/81: persisted choices; factory default flipped to lifted-fmod (soft, artifact-gated) after cont81 witness
    static let glValues: Set<String> = ["gl", "metal"]

    static func settingsPath(home: String) -> String {
        home + "/Library/Application Support/noitaforge/settings"
    }

    struct Parsed {
        var audio: String? = nil
        var gl: String? = nil
        var invalid: [String] = []
    }

    // Last valid duplicate wins; invalid entries are collected for the
    // log and otherwise ignored.
    static func parse(_ text: String) -> Parsed {
        var p = Parsed()
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let kv = line.split(separator: "=", maxSplits: 1)
            guard kv.count == 2 else { p.invalid.append(String(raw)); continue }
            let k = String(kv[0]).trimmingCharacters(in: .whitespaces)
            let v = String(kv[1]).trimmingCharacters(in: .whitespaces)
            if k == audioKey {
                if audioValues.contains(v) { p.audio = v } else { p.invalid.append(String(raw)) }
            } else if k == glKey {
                if glValues.contains(v) { p.gl = v } else { p.invalid.append(String(raw)) }
            }
            // unrelated keys: preserved on write, never exported by resolvers
        }
        return p
    }

    static func read(home: String) -> (parsed: Parsed, rawLines: [String]) {
        let path = settingsPath(home: home)
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else {
            return (Parsed(), [])
        }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        return (parse(text), lines)
    }

    // Preserve unrelated lines verbatim; replace/remove only the two
    // allowlisted keys; write atomically in the same directory.
    // NOTE (PR review MEDIUM 1): backend-key writes must go through the
    // locked engines_write helper (one key per call). This two-key
    // rewrite from a snapshot loses intervening in-game changes, so it
    // is retained only as a parsing/compatibility reference, not a
    // write path. Setup and in-game both exec the helper now.
    static func write(home: String, audio: String?, gl: String?) -> Bool {
        let path = settingsPath(home: home)
        let dir = (path as NSString).deletingLastPathComponent
        var lines: [String] = []
        if let text = try? String(contentsOfFile: path, encoding: .utf8) {
            lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        }
        func rewritten(_ key: String, _ value: String?) -> [String] {
            var out = lines.filter { line in
                let kv = line.split(separator: "=", maxSplits: 1)
                return !(kv.count == 2 && String(kv[0]).trimmingCharacters(in: .whitespaces) == key)
            }
            if let value { out.append("\(key)=\(value)") }
            return out
        }
        lines = rewritten(audioKey, audio)
        lines = rewritten(glKey, gl)
        let body = lines.joined(separator: "\n") + (lines.isEmpty ? "" : "\n")
        do {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let tmp = dir + "/.settings.tmp.\(UUID().uuidString)"
            try body.write(toFile: tmp, atomically: false, encoding: .utf8)
            // atomic replace via rename(2) semantics of replaceItemAt
            let dest = URL(fileURLWithPath: path)
            if FileManager.default.fileExists(atPath: path) {
                _ = try FileManager.default.replaceItemAt(dest, withItemAt: URL(fileURLWithPath: tmp))
            } else {
                try FileManager.default.moveItem(atPath: tmp, toPath: path)
            }
            return true
        } catch {
            return false
        }
    }

    enum Source: String { case environment, saved, `default` }

    // Per-key precedence: original process env > saved choice > default.
    // Explicit stub is env-only and never a valid saved value.
    static func resolveAudio(env: [String: String], saved: Parsed) -> (value: String, source: Source) {
        if let v = env[audioKey], !v.isEmpty { return (v, .environment) }
        if let v = saved.audio { return (v, .saved) }
        return ("lifted-fmod", .default)  // cont81 flip: soft default (capability-gated fallback to native in sh/launcher/binary preflight)
    }
    static func resolveGL(env: [String: String], saved: Parsed) -> (value: String, source: Source) {
        if let v = env[glKey], !v.isEmpty { return (v, .environment) }
        if let v = saved.gl { return (v, .saved) }
        return ("metal", .default)  // cont81 graphics default flip (explicit saved/env gl|metal preserved)
    }
}

enum FMODProbe {
    // Candidate library dirs in spec order. An explicit NOITAFORGE_FMOD
    // pins exactly one dir (no silent substitution).
    static func candidates(explicitDir: String?, binDir: String, contentsDir: String,
                           pipelineEnv: String?) -> [String] {
        if let d = explicitDir, !d.isEmpty {
            return [canonical(d)]
        }
        var out: [String] = []
        out.append(canonical(binDir + "/fmod_api/lib"))
        out.append(canonical(contentsDir + "/Resources/pipeline/build/fmod_api/lib"))
        if let p = pipelineEnv, !p.isEmpty {
            out.append(canonical(p + "/build/fmod_api/lib"))
        }
        // Raw dev-checkout launcher (build/native/Launcher): repo build dir.
        out.append(canonical(binDir + "/../fmod_api/lib"))
        var seen = Set<String>()
        return out.filter { seen.insert($0).inserted }
    }

    static func canonical(_ p: String) -> String {
        ((p as NSString).standardizingPath as NSString).resolvingSymlinksInPath
    }

    // Validate one dir: both dylibs readable, arm64 in both, and the
    // disposable helper must load Core-then-Studio, verify the 2.01
    // version line and smoke create/release. Returns (ok, reason).
    static func validate(dir: String, helperPath: String?) -> (ok: Bool, reason: String) {
        let fm = FileManager.default
        for lib in ["libfmod.dylib", "libfmodstudio.dylib"] {
            let f = dir + "/" + lib
            guard fm.fileExists(atPath: f) else { return (false, "missing \(lib)") }
            guard fm.isReadableFile(atPath: f) else { return (false, "unreadable \(lib)") }
            let archs = runText("/usr/bin/lipo", ["-archs", f])
            guard archs.split(whereSeparator: { $0.isWhitespace }).contains("arm64") else {
                return (false, "\(lib) has no arm64 slice")
            }
        }
        guard let helper = helperPath, fm.isExecutableFile(atPath: helper) else {
            return (false, "probe helper unavailable")
        }
        let r = runTimeout(helper, [dir], seconds: 5)
        switch r.code {
        case 0: return (true, "ok \(r.out.trimmingCharacters(in: .whitespacesAndNewlines))")
        case 2: return (false, "dlopen failed in \(dir)")
        case 3: return (false, "missing FMOD symbols in \(dir)")
        case 4: return (false, "version mismatch in \(dir) (\(r.out.trimmingCharacters(in: .whitespacesAndNewlines)))")
        case 5: return (false, "smoke create/release failed in \(dir)")
        default: return (false, "probe crashed/timeout (exit \(r.code)) in \(dir)")
        }
    }

    static func firstValid(candidates: [String], helperPath: String?) -> (dir: String?, reason: String) {
        var lastReason = "no candidate dirs"
        for d in candidates {
            let v = validate(dir: d, helperPath: helperPath)
            if v.ok { return (d, v.reason) }
            lastReason = v.reason
        }
        return (nil, lastReason)
    }

    static func runText(_ path: String, _ args: [String]) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        try? p.run()
        p.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return String(data: data, encoding: .utf8) ?? ""
    }

    static func runTimeout(_ path: String, _ args: [String], seconds: Int) -> (code: Int32, out: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return (-1, "\(error)") }
        let sem = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            p.waitUntilExit()
            sem.signal()
        }
        if sem.wait(timeout: .now() + .seconds(seconds)) == .timedOut {
            p.terminate()
            return (-9, "timeout")
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }
}
