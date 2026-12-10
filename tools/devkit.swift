// devkit: the console client of the NoitaForge mod/dev kit (docs/MOD-KIT.md A4, slice 1a).
// Usage: devkit states | devkit telemetry
// Talks to the devkit server thread inside a running game launched with NOITAFORGE_DEV=1, over
// the Unix domain socket at ~/Library/Application Support/noitaforge/dev.sock. Plain
// request/response: one request line per connection ("states\n" / "telemetry\n"), one status
// line ("OK <nbytes>" or "ERR <reason>") and then exactly nbytes of payload back. Both verbs
// are read-only; they show lock-protected host memory the server holds, never a live lua_State.
// Line editing and history belong to the interactive `devkit console` verb, which lands with
// the read-only inspect tier (slice 1b); this client ships the two slice-1a verbs.
// Built as build/devkit by engine/build.swift, beside the launcher.
import Foundation

let sockPath = "\(NSHomeDirectory())/Library/Application Support/noitaforge/dev.sock"

func fail(_ msg: String, code: Int32 = 1) -> Never {
    FileHandle.standardError.write(("devkit: " + msg + "\n").data(using: .utf8)!)
    exit(code)
}

let args = CommandLine.arguments
guard args.count == 2, args[1] == "states" || args[1] == "telemetry" else {
    fail("usage: devkit states | devkit telemetry", code: 2)
}

// Darwin's sockaddr_un: sun_len (1 byte), sun_family (2 bytes), sun_path[104]; Swift imports
// sun_path as an opaque tuple, so the path goes in through the struct's raw storage.
func unixAddress(_ path: String) -> sockaddr_un {
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8)
    guard bytes.count < 104 else { fail("socket path too long: \(path)") }
    withUnsafeMutablePointer(to: &addr) { p in
        let raw = p.withMemoryRebound(to: UInt8.self, capacity: MemoryLayout<sockaddr_un>.size) { $0 }
        let pathOffset = MemoryLayout<sockaddr_un>.size - 104
        raw[0] = UInt8(pathOffset + bytes.count + 1)  // sun_len
        for (i, b) in bytes.enumerated() { raw[pathOffset + i] = b }
        raw[pathOffset + bytes.count] = 0
    }
    return addr
}

func connectDevkit() -> Int32 {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { fail("socket(): \(String(cString: strerror(errno)))") }
    let addr = unixAddress(sockPath)
    let rc = withUnsafePointer(to: addr) { p in
        p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard rc == 0 else {
        close(fd)
        fail("cannot connect to \(sockPath) (\(String(cString: strerror(errno)))); is the game running with NOITAFORGE_DEV=1?")
    }
    return fd
}

func sendAll(_ fd: Int32, _ s: String) {
    var bytes = Array(s.utf8)
    while !bytes.isEmpty {
        let n = bytes.withUnsafeBufferPointer { send(fd, $0.baseAddress, $0.count, 0) }
        guard n > 0 else { fail("send failed: \(String(cString: strerror(errno)))") }
        bytes.removeFirst(n)
    }
}

// One connection's stream: one buffer shared by the status line and the payload read, so a recv
// that returns both in one chunk cannot lose the payload's head (the first cut of this client
// discarded the over-read and parsed payload tails as headers).
final class Conn {
    let fd: Int32
    var buf: [UInt8] = []
    init(_ fd: Int32) { self.fd = fd }
    func readLine() -> String? {
        while true {
            if let i = buf.firstIndex(of: 0x0A) {
                let line = Array(buf[..<i])
                buf.removeFirst(i + 1)
                return String(decoding: line, as: UTF8.self)
            }
            var tmp = [UInt8](repeating: 0, count: 256)
            let n = recv(fd, &tmp, tmp.count, 0)
            guard n > 0 else { return buf.isEmpty ? nil : String(decoding: buf, as: UTF8.self) }
            buf.append(contentsOf: tmp[0..<n])
        }
    }
    func readN(_ n: Int) -> String {
        while buf.count < n {
            var tmp = [UInt8](repeating: 0, count: 4096)
            let r = recv(fd, &tmp, min(tmp.count, n - buf.count), 0)
            guard r > 0 else { break }
            buf.append(contentsOf: tmp[0..<r])
        }
        let out = Array(buf.prefix(n))
        buf.removeFirst(min(n, buf.count))
        return String(decoding: out, as: UTF8.self)
    }
}

func request(_ verb: String) -> String {
    let fd = connectDevkit()
    defer { close(fd) }
    sendAll(fd, verb + "\n")
    let conn = Conn(fd)
    guard let status = conn.readLine() else { fail("the server closed without a status line") }
    guard status.hasPrefix("OK ") else {
        fail(status.hasPrefix("ERR ") ? String(status.dropFirst(4)) : "unexpected status line: \(status)", code: 2)
    }
    guard let n = Int(status.dropFirst(3)) else { fail("bad status line: \(status)", code: 2) }
    return conn.readN(n)
}

func fields(_ line: String) -> [String: String] {
    var out: [String: String] = [:]
    for part in line.split(separator: " ", omittingEmptySubsequences: true) {
        if let eq = part.firstIndex(of: "=") {
            out[String(part[..<eq])] = String(part[part.index(after: eq)...])
        }
    }
    return out
}

let payload = request(args[1])
let lines = payload.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
guard let header = lines.first else { fail("empty payload from the server", code: 2) }

func pad(_ s: String, _ w: Int) -> String { String(s.padding(toLength: w, withPad: " ", startingAt: 0)) }

if args[1] == "states" {
    let entries = Array(lines.dropFirst())
    guard header.hasPrefix("states ") else { fail("unexpected header: \(header)", code: 2) }
    print("live lua states (\(header.dropFirst(7))):")
    if entries.isEmpty {
        print("  (none)")
    } else {
        print("  \(pad("ID", 5))\(pad("SEQ", 5))\(pad("THREAD", 14))AGE     STATE")
        for line in entries {
            let f = fields(line)
            let age = (Double(f["age_us"] ?? "0") ?? 0) / 1e6
            print("  \(pad(f["id"] ?? "?", 5))\(pad(f["seq"] ?? "?", 5))\(pad(f["thread"] ?? "?", 14))"
                + "\(String(format: "%-7.1f", age))s \(f["ptr"] ?? "?")")
        }
    }
} else {
    let entries = Array(lines.dropFirst())
    guard header.hasPrefix("telemetry ") else { fail("unexpected header: \(header)", code: 2) }
    print("telemetry ring (\(header.dropFirst(10)) entries, oldest first):")
    if entries.isEmpty {
        print("  (empty: the ring fills from noitaforge_telemetry calls)")
    } else {
        var t0: Double?
        for line in entries {
            guard let r = line.range(of: "msg=") else { fail("unparsable ring line: \(line)", code: 2) }
            let f = fields(String(line[..<r.lowerBound]))  // "t_us=... thread=... "
            let t = (Double(f["t_us"] ?? "0") ?? 0) / 1e6
            if t0 == nil { t0 = t }
            print("  T+\(String(format: "%7.3f", t - (t0 ?? 0)))s  [\(f["thread"] ?? "?")]  \(line[r.upperBound...])")
        }
    }
}
