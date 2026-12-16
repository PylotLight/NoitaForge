import Foundation
import Darwin

let fm = FileManager.default
var size: UInt32 = 0
_ = _NSGetExecutablePath(nil, &size)
var buf = [CChar](repeating: 0, count: Int(size))
guard _NSGetExecutablePath(&buf, &size) == 0 else { exit(1) }
let root = URL(fileURLWithPath: String(cString: buf)).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().path
guard fm.changeCurrentDirectoryPath(root) else { exit(1) }
let env = ProcessInfo.processInfo.environment
struct Result { let code: Int32; let text: String }
func run(_ name: String, _ args: [String], capture: Bool = false, extra: [String: String] = [:]) throws -> Result {
    let p = Process(), pipe = Pipe()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    p.arguments = [name] + args
    var e = env
    for (k, v) in extra { e[k] = v }
    p.environment = e
    p.currentDirectoryURL = URL(fileURLWithPath: root)
    if capture { p.standardOutput = pipe }
    try p.run()
    let data = capture ? pipe.fileHandleForReading.readDataToEndOfFile() : Data()
    p.waitUntilExit()
    return Result(code: p.terminationReason == .exit ? p.terminationStatus : 128 + p.terminationStatus,
                  text: String(decoding: data, as: UTF8.self))
}
func required(_ name: String, _ args: [String]) throws {
    let result = try run(name, args)
    if result.code != 0 { exit(result.code) }
}
func profiles() -> [String] {
    let names = ((try? fm.contentsOfDirectory(atPath: "build/pgo/raw")) ?? []).filter { $0.hasSuffix(".profraw") }.sorted()
    return names.isEmpty ? ["build/pgo/raw/*.profraw"] : names.map { "build/pgo/raw/" + $0 }
}
func gen() throws {
    if fm.fileExists(atPath: "build/pgo/raw") { try fm.removeItem(atPath: "build/pgo/raw") }
    try fm.createDirectory(atPath: "build/pgo/raw", withIntermediateDirectories: true)
    try required("./build/engine", ["build", "--pgo", "gen"])
}
func train() throws {
    let scenes = (env["SCENES"].flatMap { $0.isEmpty ? nil : $0 } ?? "flood heavy").split(whereSeparator: { $0.isWhitespace })
    for s in scenes {
        let seq = try run("seq", ["1", env["RUNS"].flatMap { $0.isEmpty ? nil : $0 } ?? "1"], capture: true)
        for i in seq.text.split(whereSeparator: { $0.isWhitespace }) {
            print("training: \(s) \(i)"); fflush(stdout)
            let p = Process(), grep = Process(), pipe = Pipe()
            p.executableURL = URL(fileURLWithPath: root + "/build/native/dev")
            p.arguments = ["perfbench", "run", "noitaforge", "build/pgo/train_\(s)_\(i).txt"]
            var e = env; e["SCENE"] = String(s); p.environment = e
            p.currentDirectoryURL = URL(fileURLWithPath: root); p.standardOutput = pipe
            grep.executableURL = URL(fileURLWithPath: "/usr/bin/grep"); grep.arguments = ["-E", " fps |work_ms"]; grep.standardInput = pipe
            do {
                try grep.run(); try p.run()
                try pipe.fileHandleForReading.close(); try pipe.fileHandleForWriting.close()
                p.waitUntilExit(); grep.waitUntilExit()
            } catch { fputs("\(error.localizedDescription)\n", stderr) }
        }
    }
    try required("ls", ["-l"] + profiles())
}
func merge() throws {
    let tool = try run("clang", ["-print-prog-name=llvm-profdata"], capture: true)
    if tool.code != 0 { exit(tool.code) }
    try required(tool.text.trimmingCharacters(in: .whitespacesAndNewlines), ["merge", "-o", "build/pgo/noitaforge.profdata"] + profiles())
    try required("ls", ["-l", "build/pgo/noitaforge.profdata"])
}
func order() throws { try required("uv", ["run", "tools/pgo_order.py", "build/pgo/noitaforge.profdata", "build/pgo/noitaforge.order"]) }
func use() throws { try required("./build/engine", ["build", "--pgo", "use", "--order"]) }
let verb = CommandLine.arguments.dropFirst().first ?? "all"
do {
    switch verb {
    case "all": try gen(); try train(); try merge(); try order(); try use()
    case "gen": try gen()
    case "train": try train()
    case "merge": try merge()
    case "order": try order()
    case "use": try use()
    default:
        print("""
        # Profile-guided build of build/noitaforge (IR PGO). The profile comes from the user's own game, so it lives in
        # build/pgo/ and is never committed.
        #   tools/pgo.sh [all]   gen, train, merge, order, use
        #   tools/pgo.sh gen     instrumented build (build/engine build --pgo gen); clears build/pgo/raw/
        #   tools/pgo.sh train   run the instrumented build through tools/perfbench.sh: SCENES (default "flood heavy"),
        #                        RUNS (default 1) times each; the perfbench mod must be installed
        #   tools/pgo.sh merge   llvm-profdata merge build/pgo/raw/ -> build/pgo/noitaforge.profdata
        #   tools/pgo.sh order   build/pgo/noitaforge.order from the profile (tools/pgo_order.py), hottest functions first
        #   tools/pgo.sh use     optimized build with that profile and order file (build/engine build --pgo use --order)
        # The instrumented game runs slower; perfbench still finishes. Leave the window visible, as for any perfbench run.
        set -euo pipefail
        """)
        exit(2)
    }
} catch {
    fputs("pgo: \(error.localizedDescription)\n", stderr)
    exit(1)
}
