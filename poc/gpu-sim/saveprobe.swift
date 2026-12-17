import Foundation

@_silgen_name("fastlz_decompress")
func fastlzDecompress(_ input: UnsafeRawPointer, _ length: Int32,
                      _ output: UnsafeMutableRawPointer, _ capacity: Int32) -> Int32

struct FormatError: Error {
    let reason: String
}

struct Cursor {
    let data: Data
    var offset = 0

    mutating func take(_ count: Int) throws -> Data {
        guard count >= 0 && count <= data.count - offset else {
            throw FormatError(reason: "short input at \(offset) for \(count) bytes")
        }
        defer { offset += count }
        return data.subdata(in: offset..<offset + count)
    }

    mutating func integer() throws -> Int {
        Int(try take(4).withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self)) })
    }
}

func decode(_ file: URL) throws -> (cells: Data, names: [String], extra: Int, tail: Int) {
    let fileData = try Data(contentsOf: file)
    guard fileData.count >= 9 else { throw FormatError(reason: "missing envelope") }
    let sizes = fileData.withUnsafeBytes { bytes in
        (Int(UInt32(littleEndian: bytes.loadUnaligned(as: UInt32.self))),
         Int(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: 4, as: UInt32.self))))
    }
    guard sizes.0 == fileData.count - 8 && sizes.0 <= Int32.max &&
          sizes.1 >= 512 * 512 + 24 && sizes.1 <= 64 * 1024 * 1024 else {
        throw FormatError(reason: "invalid envelope \(sizes)")
    }
    var plain = Data(count: sizes.1)
    let decodedSize = fileData.withUnsafeBytes { input in
        plain.withUnsafeMutableBytes { output in
            fastlzDecompress(input.baseAddress!.advanced(by: 8), Int32(sizes.0),
                             output.baseAddress!, Int32(sizes.1))
        }
    }
    guard decodedSize == sizes.1 else { throw FormatError(reason: "wrong FastLZ output size \(decodedSize)") }
    var cursor = Cursor(data: plain)
    let header = (try cursor.integer(), try cursor.integer(), try cursor.integer())
    guard header == (24, 512, 512) else { throw FormatError(reason: "unrecognized raster header \(header)") }
    let cells = try cursor.take(512 * 512)
    let paletteCount = try cursor.integer()
    guard (1...128).contains(paletteCount) else { throw FormatError(reason: "bad palette count \(paletteCount)") }
    var names: [String] = []
    for _ in 0..<paletteCount {
        let size = try cursor.integer()
        let bytes = try cursor.take(size)
        guard let name = String(data: bytes, encoding: .utf8), !name.isEmpty else {
            throw FormatError(reason: "invalid material name")
        }
        names.append(name)
    }
    let customCount = try cursor.integer()
    let flags = cells.lazy.filter { $0 & 0x80 != 0 }.count
    guard customCount == flags && cells.allSatisfy({ Int($0 & 0x7f) < names.count }) else {
        throw FormatError(reason: "raster references or sparse color count do not match")
    }
    _ = try cursor.take(customCount * 4)
    return (cells, names, customCount, plain.count - cursor.offset)
}

final class Materials: NSObject, XMLParserDelegate {
    var attributes: [String: [String: String]] = [:]

    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName: String?, attributes a: [String: String]) {
        if (elementName == "CellData" || elementName == "CellDataChild"), let name = a["name"] {
            attributes[name] = a
        }
    }

    func inherits(_ name: String, from base: String) -> Bool {
        var visited = Set<String>()
        var here: String? = name
        while let item = here, visited.insert(item).inserted {
            if item == base { return true }
            here = attributes[item]?["_parent"]
        }
        return false
    }
}

let args = CommandLine.arguments
let world = URL(fileURLWithPath: args[1])
let materials = Materials()
let xml = XMLParser(data: try Data(contentsOf: URL(fileURLWithPath: args[2])))
xml.delegate = materials
guard xml.parse() else { throw xml.parserError! }
let files = try FileManager.default.contentsOfDirectory(at: world, includingPropertiesForKeys: nil)
var best = 0
var bestCells: [Float] = []
var bestFile = ""
for file in files.filter({ $0.pathExtension == "png_petri" }).sorted(by: { $0.path < $1.path }) {
    let chunk = try decode(file)
    var counts: [String: Int] = [:]
    for byte in chunk.cells { counts[chunk.names[Int(byte & 0x7f)], default: 0] += 1 }
    let map = chunk.names.map { name -> Float in
        if name == "air" { return 0 }
        if materials.inherits(name, from: "water") { return 1 }
        if materials.inherits(name, from: "lava") { return 1.5 }
        return 3
    }
    let water = counts.filter { materials.inherits($0.key, from: "water") }.values.reduce(0, +)
    let lava = counts.filter { materials.inherits($0.key, from: "lava") }.values.reduce(0, +)
    print("\(file.lastPathComponent): names=\(chunk.names.count) sparse=\(chunk.extra) tail=\(chunk.tail) " +
          "air=\(counts["air", default: 0]) water=\(water) lava=\(lava)")
    if water + lava > best {
        best = water + lava
        bestFile = file.lastPathComponent
        bestCells = chunk.cells.map { map[Int($0 & 0x7f)] }
        print("  new candidate: \(counts.sorted { $0.key < $1.key })")
    }
}
guard !bestCells.isEmpty else { throw FormatError(reason: "no actual water or lava in chunks") }
try bestCells.withUnsafeBytes { try Data($0).write(to: URL(fileURLWithPath: args[3]), options: .atomic) }
print("selected \(bestFile) with \(best) water/lava cells")
