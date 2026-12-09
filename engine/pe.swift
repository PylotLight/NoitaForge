// pe.swift: the game's PE modules at their chosen guest bases (port of tools/pe.py). The engine reads
// the user's own licensed install; nothing derived ships. Sections, relocations (applied to the mapped
// image), the IAT and the export table: exactly the facts discovery and the lifter consume.
import Foundation
import CommonCrypto

let engRoot: String = {
    if let r = ProcessInfo.processInfo.environment["NOITAFORGE_ROOT"] { return r }
    if let p = ProcessInfo.processInfo.environment["NOITAFORGE_PIPELINE"] { return p }
    // <root>/build/engine in a repo or in a bundle's Resources/pipeline: the root is two levels up.
    let bin = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
    return bin.deletingLastPathComponent().deletingLastPathComponent().path
}()

func rcValue(_ key: String) -> String? {
    // the user's rc in $HOME first (the wizard writes it), then the repo-root one for dev
    let home = (NSHomeDirectory() as NSString).appendingPathComponent(".noitaforgerc")
    for path in [home, engRoot + "/.noitaforgerc"] {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { continue }
        if let v = rcLookup(text, key) { return v }
    }
    return nil
}

func rcLookup(_ text: String, _ key: String) -> String? {
    for line in text.split(separator: "\n", omittingEmptySubsequences: false).reversed() {
        guard let eq = line.firstIndex(of: "=") else { continue }
        guard String(line[line.startIndex..<eq]).trimmingCharacters(in: .whitespaces) == key else { continue }
        var v = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
        if v.count > 1, let f = v.first, (f == "'" || f == "\""), v.last == f { v = String(v.dropFirst().dropLast()) }
        return v.isEmpty ? nil : (v as NSString).expandingTildeInPath
    }
    return nil
}

func gameDir() -> String {
    let env = ProcessInfo.processInfo.environment
    let v = env["NOITAFORGE_GAME_DIR"] ?? env["NOITA_DIR"] ?? rcValue("NOITAFORGE_GAME_DIR")
    guard let v, !v.isEmpty else {
        return (NSHomeDirectory() as NSString).appendingPathComponent("Library/Application Support/noitaforge/game")
    }
    return (v as NSString).isAbsolutePath ? v : engRoot + "/" + v
}

// The module list: short name -> (file, guest load base). The one place bases are chosen; they must not
// overlap each other, the guest heap (0x20000000-0xE0000000), host thunks or difftest's areas.
let modules: [String: (file: String, base: UInt32)] = [
    "noita": ("noita.exe", 0x00400000),
    "msvcp120": ("msvcp120.dll", 0x18000000),
    "msvcr120": ("msvcp120.dll", 0x18100000),
    "lua51": ("lua51.dll", 0x18200000),
    "fmod": ("fmod.dll", 0x18300000),
    "fmodstudio": ("fmodstudio.dll", 0x18500000),
    "Galaxy": ("Galaxy.dll", 0x18700000),
    "SDL2": ("SDL2.dll", 0x19100000),
]

// Supported game builds by noita.exe SHA-256: run-time-observed data (indirect call targets, inline
// cache sites) is keyed by addresses in one build's exe, so each build has its own copies.
let builds: [String: String] = [
    "f0f5ffd1c64558663ac7cffaf689f4899732a56494c3530b806bf3357d094363": "gog",
    "808d2a0ab51ea0b46e9ad2aeb3327a4b0ce3feae04f32ba26326bf585b5779bd": "steam",
]

func sha256(_ data: Data) -> String {
    var h = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
    data.withUnsafeBytes { _ = CC_SHA256($0.baseAddress, CC_LONG(data.count), &h) }
    return h.map { String(format: "%02x", $0) }.joined()
}

func eprint(_ s: String) { FileHandle.standardError.write((s + "\n").data(using: .utf8)!) }

func die(_ msg: String) -> Never {
    FileHandle.standardError.write(("engine: " + msg + "\n").data(using: .utf8)!)
    exit(1)
}

func gameBuild() -> String {
    let path = gameDir() + "/noita.exe"
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { die("\(path) is not a supported build") }
    guard let b = builds[sha256(data)] else { die("\(path) is not a supported build (Noita, Build Jan 25 2025, GOG or Steam)") }
    return b
}

func buildData(_ name: String) -> String {
    let p = engRoot + "/tools/" + name
    let b = gameBuild()
    guard b != "gog" else { return p }
    let ns = p as NSString
    return ns.deletingPathExtension + "." + b + "." + ns.pathExtension
}

func buildDir(_ module: String) -> String { engRoot + "/build/" + module }

// A NUL-terminated ANSI string at an RVA, as pefile's .decode() would give it.
func cstr(_ data: Data, _ rva: Int) -> String? {
    guard rva >= 0, rva + 1 <= data.count else { return nil }
    var out = ""
    var i = rva
    while i < data.count {
        let b = data[data.startIndex + i]
        if b == 0 { return out }
        out.unicodeScalars.append(UnicodeScalar(b))
        i += 1
        if out.count > 256 { return out }
    }
    return out
}

final class Image {
    let path: String
    let prefBase: UInt32
    let base: UInt32
    let entry: UInt32
    private(set) var sections: [(name: String, lo: UInt32, hi: UInt32)] = []
    private(set) var mem: Data
    private(set) var relocs: [UInt32] = []
    private(set) var imports: [UInt32: (dll: String, name: String)] = [:]
    private(set) var exports: [UInt32: [String]] = [:]
    private(set) var exportOrder: [UInt32] = []   // insertion order, like pe.py's dict
    private(set) var dirs: [(rva: UInt32, size: UInt32)] = []
    private let file: Data

    init(_ path: String, base: UInt32? = nil) {
        let f = (try? Data(contentsOf: URL(fileURLWithPath: path))) ?? Data()
        guard f.count > 0x400 else { die("cannot read \(path)") }
        self.file = f
        func u16(_ o: Int) -> UInt16 { f.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: o, as: UInt16.self) } }
        func u32(_ o: Int) -> UInt32 { f.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: o, as: UInt32.self) } }
        let e_lfanew = Int(u32(0x3C))
        guard u32(e_lfanew) == 0x00004550 else { die("not a PE: \(path)") }
        let nfopt = e_lfanew + 24                       // signature + file header -> optional header
        guard u16(nfopt) == 0x10b else { die("not PE32: \(path)") }
        let nsec = Int(u16(e_lfanew + 6))
        let optSize = Int(u16(e_lfanew + 20))
        let dd = nfopt + 96                             // data directories (PE32)
        var dirList: [(rva: UInt32, size: UInt32)] = []
        for i in 0..<16 { dirList.append((u32(dd + i * 8), u32(dd + i * 8 + 4))) }
        let pref = u32(nfopt + 28)
        let chosen = base ?? pref
        let entryVa = chosen + u32(nfopt + 16)
        let sizeImage = Int(u32(nfopt + 56))
        let secTab = nfopt + optSize

        struct Sec { var name: String; var vsize: Int; var vaddr: Int; var rawsz: Int; var rawptr: Int }
        // Data directories hold RVAs; the file stores sections at raw offsets. Convert.

        var secs: [Sec] = []
        var secList: [(name: String, lo: UInt32, hi: UInt32)] = []
        for s in 0..<nsec {
            let so = secTab + s * 40
            var name = ""
            for i in 0..<8 {
                let b = f[f.startIndex + so + i]
                if b == 0 { break }
                name.unicodeScalars.append(UnicodeScalar(b))
            }
            let vsize = Int(u32(so + 8)), vaddr = Int(u32(so + 12))
            let rawsz = Int(u32(so + 16)), rawptr = Int(u32(so + 20))
            secs.append(Sec(name: name, vsize: vsize, vaddr: vaddr, rawsz: rawsz, rawptr: rawptr))
            secList.append((name, UInt32(vaddr) + chosen, UInt32(vaddr + max(vsize, rawsz)) + chosen))
        }
        // (off() lives after the section table is parsed)
        // Directories can sit in a section's virtual-only tail (raw data shorter than the virtual
        // size); pefile maps by virtual size there, so the offset range uses vsize, the copy rawsz.
        func off(_ rva: Int) -> Int? {
            for s in secs where s.vaddr <= rva && rva < s.vaddr + max(s.vsize, s.rawsz) { return rva - s.vaddr + s.rawptr }
            return nil
        }
        // The memory-mapped image: sections at their virtual addresses, everything else zero.
        var img = Data(count: sizeImage)
        img.withUnsafeMutableBytes { dst in
            f.withUnsafeBytes { src in
                for s in secs {
                    let n = min(s.rawsz, sizeImage - s.vaddr)
                    guard n > 0, s.rawptr + n <= f.count else { continue }
                    memcpy(dst.baseAddress!.advanced(by: s.vaddr), src.baseAddress!.advanced(by: s.rawptr), n)
                }
            }
        }
        // HIGHLOW relocation sites, then the rebasing itself (delta != 0 only for the rebased DLLs).
        // Blocks sit at the directory's RVA: VirtualAddress + SizeOfBlock, then type/length entries.
        var r: [UInt32] = []
        if let arr = off(Int(dirList[5].rva)), dirList[5].rva != 0 {
            var p = arr
            while p != 0, p + 8 <= f.count {
                let va = Int(u32(p)), sz = Int(u32(p + 4))
                if sz == 0 { break }
                var e = p + 8
                while e + 2 <= p + sz, e + 2 <= f.count {
                    // one WORD per relocation: type in the high 4 bits, page offset in the low 12
                    let word = u16(e)
                    let typ = Int(word >> 12)
                    let off = Int(word & 0x0FFF)
                    if typ == 3 { r.append(UInt32(va + off) + chosen) }
                    e += 2
                }
                p += sz
                if p >= f.count { break }
            }
        }
        let relocList = r.sorted()
        let delta = (chosen - pref) & 0xFFFFFFFF
        if delta != 0 {
            img.withUnsafeMutableBytes { mb in
                for site in relocList {
                    let o = Int(site - chosen)
                    let v = mb.loadUnaligned(fromByteOffset: o, as: UInt32.self)
                    mb.storeBytes(of: (v &+ delta) & 0xFFFFFFFF, toByteOffset: o, as: UInt32.self)
                }
            }
        }
        // Imports: IAT slot VA -> (dll, symbol); ordinal imports as "#<n>".
        var imp: [UInt32: (dll: String, name: String)] = [:]
        // The descriptors are an array at the RVA data directory 1 points to, zero-terminated.
        guard let impBase = dirList[1].rva != 0 ? off(Int(dirList[1].rva)) : nil else { fatalError("unreachable") }
        var di = 0
        while true {
            let p = impBase + di * 20
            guard p + 20 <= f.count else { break }
            let origThunk = Int(u32(p)), nameRva = Int(u32(p + 12)), firstThunk = Int(u32(p + 16))
            if origThunk == 0 && nameRva == 0 && firstThunk == 0 { break }
            guard let nameOff = off(nameRva), let thunkOff = off(origThunk != 0 ? origThunk : firstThunk) else { break }
            let dll = cstr(f, nameOff) ?? "?"
            var k = 0
            while true {
                let v = u32(thunkOff + k * 4)
                if v == 0 { break }
                let name: String
                if v & 0x80000000 != 0 {
                    // pefile resolves ordinal imports through its ordlookup database; mirror it.
                    let ord = Int(v & 0xFFFF)
                    name = ordLookup(dll, ord) ?? "#" + String(ord)
                } else {
                    // hint/name table: skip the 2-byte hint, read the ANSI name
                    guard let hn = off(Int(v & 0x7FFFFFFF)) else { break }
                    name = cstr(f, hn + 2) ?? "#?"
                }
                imp[UInt32(Int(firstThunk + k * 4) + Int(chosen))] = (dll, name)  // pefile's imp.address is pref+rva; pe.py rebases by -pref_base + base
                k += 1
            }
            di += 1
        }
        // Exports: VA -> names (forwarders excluded, as in pe.py).
        var exp: [UInt32: [String]] = [:]
        if dirList[0].rva != 0, let expRva = off(Int(dirList[0].rva)) {
            let nNames = Int(u32(expRva + 24))
            guard let ordsOff = off(Int(u32(expRva + 36))), let namesOff = off(Int(u32(expRva + 32))),
                  let funcsOff = off(Int(u32(expRva + 28))) else { die("export arrays outside the file") }
            for k in 0..<nNames {
                let ord = Int(u16(ordsOff + k * 2))  // the ordinal array is words
                let funcRva = Int(u32(funcsOff + ord * 4))
                if Image.isForwarder(img, funcRva) { continue }
                guard let np = off(Int(u32(namesOff + k * 4))) else { continue }
                let va = UInt32(funcRva) + chosen
                if exp[va] == nil { exportOrder.append(va) }
                exp[va, default: []].append(cstr(f, np) ?? "?")
            }
        }
        self.path = path
        prefBase = pref
        self.base = chosen
        entry = entryVa
        sections = secList
        mem = img
        relocs = relocList
        imports = imp
        exports = exp
        dirs = dirList
    }

    // pefile marks an export a forwarder when its address points at printable text inside the image.
    private static func isForwarder(_ img: Data, _ rva: Int) -> Bool {
        guard rva >= 0, rva < img.count, img[img.startIndex + rva] >= 0x20 else { return false }
        var i = rva
        while i < img.count, img[img.startIndex + i] >= 0x20, img[img.startIndex + i] < 0x7F {
            i += 1
            if i - rva > 64 { return false }
        }
        return i - rva > 4
    }

    func section(_ name: String) -> (UInt32, UInt32)? {
        sections.first { $0.name == name }.map { ($0.lo, $0.hi) }
    }
    func read(_ va: UInt32, _ n: Int) -> Data {
        let o = Int(va - base)
        guard o >= 0, o + n <= mem.count else { return Data() }
        return mem.subdata(in: o..<(o + n))
    }
    func u32(_ va: UInt32) -> UInt32 {
        mem.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: Int(va - base), as: UInt32.self) }
    }
}

func loadImage(_ module: String = "noita") -> Image {
    let (file, base) = modules[module]!
    return Image(gameDir() + "/" + file, base: base)
}
