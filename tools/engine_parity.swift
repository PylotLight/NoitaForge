import Foundation
import Darwin

let fm = FileManager.default
var sz: UInt32 = 0
_ = _NSGetExecutablePath(nil, &sz)
var buf = [CChar](repeating: 0, count: Int(sz))
guard _NSGetExecutablePath(&buf, &sz) == 0 else { fputs("parity: cannot locate executable\n", stderr); exit(1) }
let root = URL(fileURLWithPath: String(cString: buf)).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().path
guard fm.changeCurrentDirectoryPath(root) else { fputs("parity: cannot enter project\n", stderr); exit(1) }
let modules = CommandLine.arguments.count > 1 ? Array(CommandLine.arguments.dropFirst()) : ["msvcp120", "noita"]
func err(_ s: String) { fputs(s + "\n", stderr) }
@discardableResult
func run(_ command: String, _ args: [String], stdout: FileHandle? = nil, stderr: FileHandle? = nil, input: String? = nil) throws -> Int32 {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    p.arguments = [command] + args
    p.currentDirectoryURL = URL(fileURLWithPath: root)
    if let stdout { p.standardOutput = stdout }
    if let stderr { p.standardError = stderr }
    let pipe = Pipe()
    if input != nil { p.standardInput = pipe }
    try p.run()
    if let input {
        pipe.fileHandleForWriting.write(Data(input.utf8))
        try pipe.fileHandleForWriting.close()
    }
    p.waitUntilExit()
    return p.terminationReason == .exit ? p.terminationStatus : 128 + p.terminationStatus
}
func outputFile(_ p: String) throws -> FileHandle {
    fm.createFile(atPath: p, contents: nil)
    let h = try FileHandle(forWritingTo: URL(fileURLWithPath: p))
    try h.truncate(atOffset: 0)
    return h
}
func fileSize(_ p: String) -> UInt64 {
    ((try? fm.attributesOfItem(atPath: p)[.size]) as? NSNumber)?.uint64Value ?? 0
}
func lineCount(_ path: String) throws -> Int {
    let f = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
    defer { try? f.close() }
    var n = 0
    while true {
        let data = try f.read(upToCount: 1024 * 1024) ?? Data()
        if data.isEmpty { break }
        n += data.reduce(0) { $0 + ($1 == 10 ? 1 : 0) }
    }
    return n
}
let freshness = """
import sys
sys.path.insert(0, "tools")
from pe import build_dir
import regsum
mod = sys.argv[1]
p = build_dir(mod)
if not (p / "discover.pkl").exists():
    sys.exit("stale:discover")
if regsum.load(mod) is None:
    sys.exit("stale:regsum")
""" + "\n"
do {
    if try run("which", ["uv"], stdout: FileHandle.nullDevice, stderr: FileHandle.nullDevice) != 0 {
        err("parity: no uv — cannot run the Python reference"); exit(2)
    }
    let driver = root + "/build/native/build"
    if !fm.isExecutableFile(atPath: driver) {
        try fm.createDirectory(atPath: root + "/build/native", withIntermediateDirectories: true)
        if try run("xcrun", ["swiftc", "-O", "tools/build.swift", "-o", driver]) != 0 { exit(1) }
    }
    if try run(driver, ["engine"], stdout: FileHandle.nullDevice) != 0 { exit(1) }
    let du = Process(), duPipe = Pipe()
    du.executableURL = URL(fileURLWithPath: "/usr/bin/du"); du.arguments = ["-h", "build/engine"]
    du.currentDirectoryURL = URL(fileURLWithPath: root); du.standardOutput = duPipe
    try du.run()
    let duText = String(decoding: duPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    du.waitUntilExit()
    print("build/engine (\(duText.split(whereSeparator: { $0.isWhitespace }).first ?? ""))"); fflush(stdout)
    try fm.createDirectory(atPath: "build/parity", withIntermediateDirectories: true)
    var failed = false
    for mod in modules {
        print("== \(mod): reference freshness"); fflush(stdout)
        if try run("uv", ["run", "-", mod], input: freshness) != 0 {
            print("   reference caches stale — regenerating (this lifts the whole module)"); fflush(stdout)
            if try run("uv", ["run", "tools/discover.py", mod]) != 0 { print("   discover failed"); failed = true; continue }
            if try run("uv", ["run", "tools/regsum.py", mod]) != 0 { print("   regsum failed"); failed = true; continue }
        } else { print("   fresh") }
        for name in ["discover.json", "memorder.json", "regsum.json"] {
            let p = "build/\(mod)/\(name)"
            if fm.fileExists(atPath: p) { try fm.removeItem(atPath: p) }
        }
        for step in ["insns", "memorder", "regsum", "lift"] {
            print("== \(mod): \(step)"); fflush(stdout)
            let dump = root + "/build/parity/\(mod)_\(step)_native.txt"
            let ref = root + "/build/parity/\(mod)_\(step)_ref.txt"
            let h = try outputFile(dump), eh = try outputFile(dump + ".err")
            let status = try run("./build/engine", ["dump-" + step, mod], stdout: h, stderr: eh)
            try h.close(); try eh.close()
            if status != 0 {
                print("   ENGINE FAILED"); fflush(stdout)
                _ = try run("cat", [dump + ".err"]); failed = true; continue
            }
            let rh = try outputFile(ref)
            _ = try run("uv", ["run", "tools/engine_ref.py", step, mod], stdout: rh)
            try rh.close()
            if fileSize(ref) == 0 && fileSize(dump) == 0 {
                print("   both empty??"); failed = true
            } else if fileSize(ref) == 0 {
                print("   REFERENCE DUMP EMPTY — engine_ref.py failed under 'uv run'; this is NOT a parity verdict"); failed = true
            } else if try run("diff", ["-q", dump, ref], stdout: FileHandle.nullDevice, stderr: FileHandle.nullDevice) == 0 {
                print("   IDENTICAL (\(try lineCount(dump)) lines)")
            } else {
                print("   DIFFERS — first differences:"); fflush(stdout)
                let p = Process(), head = Process(), pipe = Pipe()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/diff"); p.arguments = [dump, ref]; p.standardOutput = pipe
                head.executableURL = URL(fileURLWithPath: "/usr/bin/head"); head.arguments = ["-20"]; head.standardInput = pipe
                try head.run(); try p.run()
                try pipe.fileHandleForReading.close(); try pipe.fileHandleForWriting.close()
                head.waitUntilExit(); p.waitUntilExit()
                failed = true
            }
            try fm.removeItem(atPath: dump + ".err")
        }
    }
    if failed { err("parity: FAILURES (see above; dumps in build/parity/)"); exit(1) }
    print("parity: ALL MATCH on \(modules.joined(separator: " "))")
} catch {
    err("parity: \(error.localizedDescription)")
    exit(1)
}
