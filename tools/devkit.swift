// devkit: the console client of the NoitaForge mod/dev kit (docs/MOD-KIT.md A4, A5 stage 1).
// Usage:
//   devkit states
//   devkit telemetry
//   devkit inspect [--state <id>] [--wait <seconds>] [--hold <seconds>]
// Talks to the devkit server thread inside a running game launched with NOITAFORGE_DEV=1, over
// the Unix domain socket at ~/Library/Application Support/noitaforge/dev.sock. Plain
// request/response: request lines in, one status line ("OK <nbytes>" or "ERR <reason>") and then
// exactly nbytes of payload back. `inspect` holds one connection for its three sections; the
// server installs the host VM hook for the life of that connection and the hook removes itself
// when it closes. --wait retries a section that found no bytecode boundary yet (the hook only
// fires while the state runs) and --hold keeps the connection (and so the hook) alive for N
// seconds, which is how hook overhead is measured; hold sends keepalives because the server's
// read timeout is 2 s.
// Everything here is read-only: the client never sends code, and the server never runs any.
// Built as build/devkit by engine/build.swift, beside the launcher.
import Foundation

let sockPath = "\(NSHomeDirectory())/Library/Application Support/noitaforge/dev.sock"

func fail(_ msg: String, code: Int32 = 1) -> Never {
    FileHandle.standardError.write(("devkit: " + msg + "\n").data(using: .utf8)!)
    exit(code)
}

let usage = """
usage: devkit states
       devkit telemetry
       devkit inspect [--state <id>] [--wait <seconds>] [--hold <seconds>]
"""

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
    // One request/response exchange on this connection.
    func request(_ verb: String) -> (status: String, payload: String) {
        sendAll(fd, verb + "\n")
        guard let status = readLine() else { fail("the server closed without a status line") }
        if status.hasPrefix("ERR ") { return (status, "") }
        guard status.hasPrefix("OK ") else { fail("unexpected status line: \(status)", code: 2) }
        guard let n = Int(status.dropFirst(3)) else { fail("bad status line: \(status)", code: 2) }
        return (status, readN(n))
    }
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

func pad(_ s: String, _ w: Int) -> String { String(s.padding(toLength: w, withPad: " ", startingAt: 0)) }

func tabs(_ line: String) -> [String] {
    line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
}

let args = CommandLine.arguments
guard args.count >= 2 else { fail(usage, code: 2) }

if args[1] == "states" || args[1] == "telemetry" {
    guard args.count == 2 else { fail(usage, code: 2) }
    let fd = connectDevkit()
    defer { close(fd) }
    let (status, payload) = Conn(fd).request(args[1])
    guard !status.hasPrefix("ERR ") else { fail(String(status.dropFirst(4)), code: 2) }
    let lines = payload.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
    guard let header = lines.first else { fail("empty payload from the server", code: 2) }
    let entries = Array(lines.dropFirst())
    if args[1] == "states" {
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
    exit(0)
}

guard args[1] == "inspect" else { fail(usage, code: 2) }
var state: UInt64?
var wait = 0.0
var hold = 0.0
var i = 2
while i < args.count {
    switch args[i] {
    case "--state":
        guard i + 1 < args.count, let v = UInt64(args[i + 1]) else { fail("--state needs a numeric id", code: 2) }
        state = v
        i += 2
    case "--wait":
        guard i + 1 < args.count, let v = Double(args[i + 1]), v >= 0 else { fail("--wait needs seconds", code: 2) }
        wait = v
        i += 2
    case "--hold":
        guard i + 1 < args.count, let v = Double(args[i + 1]), v >= 0 else { fail("--hold needs seconds", code: 2) }
        hold = v
        i += 2
    default:
        fail("unknown option \(args[i])", code: 2)
    }
}

let fd = connectDevkit()
let conn = Conn(fd)
defer { close(fd) }
let stateArg = state.map { " \($0)" } ?? ""

func section(_ head: String, _ lines: [String], _ truncated: Bool) -> (state: String, count: String) {
    let h = head.split(separator: " ").map(String.init)
    let id = h.count > 1 ? h[1] : "?"
    let count = h.count > 2 ? h[2] : "?"
    return (id, count + (truncated ? "+" : ""))
}

for name in ["stack", "globals", "registry"] {
    let deadline = Date().addingTimeInterval(wait)
    var status = "", payload = ""
    while true {  // one console session: a retry reuses the installed hook
        (status, payload) = conn.request("inspect \(name)\(stateArg)")
        if !status.hasPrefix("ERR ") { break }
        let retryable = status.contains("no hook fired") || status.contains("no such live state")
        if !retryable || Date() >= deadline { break }
    }
    if status.hasPrefix("ERR ") {
        print("\(name): \(status.dropFirst(4))")
        continue
    }
    let lines = payload.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
    guard let head = lines.first else { continue }
    let entries = Array(lines.dropFirst())
    let (id, count) = section(head, entries, head.contains("(truncated)"))
    switch name {
    case "stack":
        print("state \(id) stack (\(count) frames):")
        for line in entries {
            let f = tabs(line)
            let level = f.count > 0 ? f[0] : "?"
            let what = f.count > 1 ? f[1] : "?"
            let source = f.count > 2 ? f[2] : "?"
            let lineNo = f.count > 3 ? f[3] : "?"
            let fn = f.count > 4 ? f[4] : "-"
            print("  #\(pad(level, 3))\(pad(what, 6))\(source):\(lineNo)\(fn != "-" ? "  [\(fn)]" : "")")
        }
    case "globals":
        print("state \(id) globals (\(count)):")
        for line in entries {
            let f = tabs(line)
            print("  \(pad(f.count > 0 ? f[0] : "?", 26))\(pad(f.count > 1 ? f[1] : "?", 10))\(f.count > 2 ? f[2] : "")")
        }
    default:
        print("state \(id) registry (\(count)):")
        for line in entries {
            let f = tabs(line)
            print("  \(pad(f.count > 0 ? f[0] : "?", 26))\(pad(f.count > 1 ? f[1] : "?", 10))\(f.count > 2 ? f[2] : "")")
        }
    }
}

if hold > 0 {
    FileHandle.standardError.write("devkit: holding the inspect session \(hold)s (hook stays installed)\n"
        .data(using: .utf8)!)
    var left = hold
    while left > 0 {
        Thread.sleep(forTimeInterval: min(1, left))
        left -= 1
        sendAll(fd, "\n")  // keepalive: the server's read timeout is 2 s
    }
}
