import Foundation

let args = CommandLine.arguments
let wak = try Data(contentsOf: URL(fileURLWithPath: args[1]), options: .mappedIfSafe)
let directory = wak.withUnsafeBytes { bytes in
    func read(_ offset: Int) -> Int {
        Int(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
    }
    var cursor = 16
    var result: [String: Range<Int>] = [:]
    for _ in 0..<read(4) {
        let start = read(cursor)
        let length = read(cursor + 4)
        let pathLength = read(cursor + 8)
        cursor += 12
        precondition(cursor + pathLength <= read(8) && start + length <= bytes.count)
        let path = String(decoding: bytes[cursor..<cursor + pathLength], as: UTF8.self)
        result[path] = start..<start + length
        cursor += pathLength
    }
    return result
}
if args.count == 2 {
    for path in directory.keys.sorted() { print(path) }
} else {
    guard let entry = directory[args[2]] else { fatalError("Missing WAK entry \(args[2])") }
    try wak[entry].write(to: URL(fileURLWithPath: args[3]))
}
