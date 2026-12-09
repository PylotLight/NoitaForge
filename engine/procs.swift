// procs.swift: small process/file helpers for the engine's build-time code generators and the build
// orchestration (clang invocations, sdl2-config, xcrun, make, rsync). Mirrors the subprocess calls the
// Python pipeline makes; errors exit like sys.exit does (message on stderr, status 1).
import Foundation

struct ProcRun: Equatable {
    let code: Int32
    let out: String
    let err: String
}

@discardableResult
func runProc(_ args: [String], cwd: String? = nil) -> ProcRun {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    p.arguments = args
    if let cwd { p.currentDirectoryURL = URL(fileURLWithPath: cwd) }
    let outPipe = Pipe(), errPipe = Pipe()
    p.standardOutput = outPipe
    p.standardError = errPipe
    do { try p.run() } catch {
        fail("could not run \(args.joined(separator: " ")): \(error.localizedDescription)")
    }
    let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return ProcRun(code: p.terminationStatus,
                   out: String(decoding: outData, as: UTF8.self),
                   err: String(decoding: errData, as: UTF8.self))
}

func fail(_ msg: String) -> Never {
    FileHandle.standardError.write((msg + "\n").data(using: .utf8)!)
    exit(1)
}

func readTextFile(_ path: String) -> String {
    guard let data = FileManager.default.contents(atPath: path) else { fail("cannot read \(path)") }
    return String(decoding: data, as: UTF8.self)
}

func writeTextFile(_ path: String, _ text: String) {
    let dir = (path as NSString).deletingLastPathComponent
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    do { try text.write(toFile: path, atomically: true, encoding: .utf8) }
    catch { fail("cannot write \(path): \(error.localizedDescription)") }
}

/// " ".join(s.split()) — collapse every whitespace run to a single space.
func normWS(_ s: String) -> String { s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ") }

/// t.replace("*", " * ") then collapse — the bridge generators' type formatting.
func normStars(_ s: String) -> String { normWS(s.replacingOccurrences(of: "*", with: " * ")) }

/// All capture groups of the first match (nil groups as nil), or nil if no match.
func nsGroups(_ re: NSRegularExpression, _ s: String) -> [String?]? {
    let r = NSRange(s.startIndex..., in: s)
    guard let m = re.firstMatch(in: s, range: r) else { return nil }
    var out: [String?] = []
    for g in 1..<m.numberOfRanges {
        if let rr = Range(m.range(at: g), in: s) { out.append(String(s[rr])) } else { out.append(nil) }
    }
    return out
}

func nsFirst(_ re: NSRegularExpression, _ s: String) -> String? { nsGroups(re, s)?.first ?? nil }

func nsMatches(_ re: NSRegularExpression, _ s: String) -> [[String?]] {
    let r = NSRange(s.startIndex..., in: s)
    return re.matches(in: s, range: r).map { m in
        (1..<m.numberOfRanges).map { g -> String? in
            guard let rr = Range(m.range(at: g), in: s) else { return nil }
            return String(s[rr])
        }
    }
}