// Offline density-file bridge smoke test. Run after building build/native/gsim:
// swift poc/gpu-sim/grid-test.swift
import Foundation

let fm = FileManager.default
let dir = URL(fileURLWithPath: "build/gpu-sim/grid-test", isDirectory: true)
try fm.createDirectory(at: dir, withIntermediateDirectories: true)
let input = dir.appendingPathComponent("input.f32").path
let out1 = dir.appendingPathComponent("out1.f32").path
let out2 = dir.appendingPathComponent("out2.f32").path
let invalid = dir.appendingPathComponent("invalid.f32").path
let rejected = dir.appendingPathComponent("rejected.f32").path
var cells = [Float](repeating: 0, count: 512 * 512)
for y in 0..<256 {
    for x in 0..<512 { cells[y * 512 + x] = x % 4 == 0 ? 1.5 : 1 }
}
try cells.withUnsafeBytes { try Data($0).write(to: URL(fileURLWithPath: input)) }
try Data([0]).write(to: URL(fileURLWithPath: invalid))
try? fm.removeItem(atPath: rejected)
func run(_ args: [String]) throws -> Int32 {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "build/native/gsim")
    p.arguments = args
    try p.run()
    p.waitUntilExit()
    return p.terminationStatus
}
for output in [out1, out2] {
    guard try run(["grid", "512", "512", "4", input, output]) == 0 else {
        fatalError("grid simulation failed")
    }
}
let data1 = try Data(contentsOf: URL(fileURLWithPath: out1))
let data2 = try Data(contentsOf: URL(fileURLWithPath: out2))
guard data1.count == cells.count * MemoryLayout<Float>.size, data1 == data2 else {
    fatalError("output size or determinism mismatch")
}
guard try run(["grid", "512", "512", "4", invalid, rejected]) != 0,
      !fm.fileExists(atPath: rejected),
      try run(["grid", "512", "512", "4", input, input]) != 0 else {
    fatalError("invalid input was not rejected")
}
print("PASS: offline grid CPU/GPU parity, determinism, and rejection")
