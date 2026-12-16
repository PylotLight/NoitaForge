import Foundation
import capstone

func fixedStr<V>(_ v: V, _ max: Int = 160) -> String {
    var out = ""
    withUnsafeBytes(of: v) { buf in
        for i in 0..<max {
            let b = buf.load(fromByteOffset: i, as: UInt8.self)
            if b == 0 { break }
            out.unicodeScalars.append(UnicodeScalar(b))
        }
    }
    return out
}
func xop(_ d: cs_x86, _ k: Int) -> cs_x86_op {
    withUnsafeBytes(of: d.operands) { $0.load(fromByteOffset: k * MemoryLayout<cs_x86_op>.stride, as: cs_x86_op.self) }
}
func firstBytes<V>(_ v: V, _ n: Int) -> [UInt8] {
    var out = [UInt8]()
    withUnsafeBytes(of: v) { buf in
        for i in 0..<n { out.append(buf.load(fromByteOffset: i, as: UInt8.self)) }
    }
    return out
}

let junkMn: Set<String> = ["in", "out", "insb", "insw", "insd", "outsb", "outsw", "outsd", "arpl", "bound", "les", "lds",
                           "retf", "iretd", "hlt", "into", "int1", "salc", "aam", "aad", "daa", "das", "aaa", "aas",
                           "lcall", "ljmp", "cli", "sti", "pushal", "popal", "popaw", "pushaw", "xlatb", "loope", "loopne",
                           "sldt", "str", "lsl", "lar"]

func isCallMn(_ mn: String) -> Bool { mn == "call" || mn == "lcall" || mn == "bnd call" }  // capstone groups far calls with calls; bnd = MPX prefix (lift spike)
func isJumpMn(_ mn: String) -> Bool { mn == "jmp" || mn == "ljmp" || (mn.count >= 2 && mn.hasPrefix("j")) || mn.hasPrefix("bnd j") }

struct Disc {
    var insns: [UInt32: (size: UInt32, mn: String, op: String)] = [:]
    var calls: Set<UInt32> = []
    var jumpTables: [UInt32: (tbl: UInt32, targets: [UInt32])] = [:]
    var unresolved: [UInt32] = []
    var importCalls: [String: Int] = [:]
}

final class Dis {
    let h: csh
    init() {
        var hh: csh = 0
        guard cs_open(CS_ARCH_X86, CS_MODE_32, &hh) == CS_ERR_OK else { die("cs_open failed") }
        h = hh
        cs_option(h, CS_OPT_DETAIL, 3)  // CS_OPT_ON
    }
    func one(_ img: Image, _ addr: UInt32) -> UnsafeMutablePointer<cs_insn>? {
        let bytes = img.read(addr, 16)
        guard bytes.count >= 4 else { return nil }
        return bytes.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> UnsafeMutablePointer<cs_insn>? in
            var out: UnsafeMutablePointer<cs_insn>? = nil
            guard cs_disasm(h, raw.baseAddress!, bytes.count, UInt64(addr), 1, &out) > 0 else { return nil }
            return out
        }
    }
    func regName(_ id: UInt32) -> String {
        String(cString: cs_reg_name(h, id))
    }
}

func discover(_ mod: String, _ dis: Dis) -> (Disc, Image, (UInt32, UInt32)) {
    let img = loadImage(mod)
    let (tLo, tHi) = img.section(".text")!
    let relocSiteSet = Set(img.relocs)

    var textPtrs: [(site: UInt32, v: UInt32)] = []
    var textPtrSet: [UInt32: UInt32] = [:]
    for site in img.relocs {
        let v = img.u32(site)
        if v >= tLo && v < tHi { textPtrs.append((site, v)); textPtrSet[site] = v }
    }
    let ptrTargets = Set(textPtrSet.values)

    var merged = false
    for d in img.dirs.prefix(11) where d.size != 0 {
        let va = img.base + d.rva
        if va >= tLo && va < tHi { merged = true; break }
    }

    var disc = Disc()
    let dbg = ProcessInfo.processInfo.environment["ENGINE_DBG"] != nil

    // Four consecutive in-.text dwords: a pointer table embedded in .text, not code.
    // Immediate operands in real code routinely hold addresses of data (vtables merged into
    // .text, handler tables), and decoding table bytes passes the straight-line test below.
    // Genuine starts essentially never begin with four pointer-valued dwords: measured over
    // both modules, genuine starts run at most 2, table fakes at 16+. Mirrors tools/discover.py.
    func tableShape(_ a: UInt32) -> Bool {
        guard a + 16 <= tHi else { return false }
        for k in 0..<4 {
            let v = img.u32(a + 4 * UInt32(k))
            if !(v >= tLo && v < tHi) { return false }
        }
        return true
    }

    // A junk mnemonic (or an undecodable byte) within the first few instructions, following
    // unconditional jmp, which is how thunks and table bytes alike start. Catches data regions
    // that are not pointer tables but decode as junk almost immediately; genuine starts in
    // both modules measure clean here. Mirrors tools/discover.py.
    func junkNear(_ a0: UInt32) -> Bool {
        var addr = a0
        var seen = Set<UInt32>()
        for _ in 0..<8 {
            guard addr >= tLo && addr < tHi && !seen.contains(addr) else { return false }
            seen.insert(addr)
            guard let ip = dis.one(img, addr) else { return true }
            let mn = fixedStr(ip.pointee.mnemonic, 32)
            let op = fixedStr(ip.pointee.op_str, 160)
            let firstTwo = Array(firstBytes(ip.pointee.bytes, min(2, Int(ip.pointee.size))))
            let bad = junkMn.contains(mn) || firstTwo == [0, 0] ||
                ((mn == "push" || mn == "pop") && (op == "cs" || op == "ds" || op == "es" || op == "ss"))
            if bad { cs_free(ip, 1); return true }
            let sz = UInt32(ip.pointee.size)
            if mn == "jmp" {
                let detail = ip.pointee.detail!.pointee.x86
                let isImm = Int(detail.op_count) > 0 && xop(detail, 0).type == X86_OP_IMM
                let tgt = isImm ? UInt32(truncatingIfNeeded: xop(detail, 0).imm) : 0
                cs_free(ip, 1)
                if isImm { addr = tgt; continue }
                return false
            }
            cs_free(ip, 1)
            if mn == "ret" || mn == "retf" { return false }
            addr += sz
        }
        return false
    }

    func plausible(_ addr0: UInt32) -> Bool {
        if merged && (tableShape(addr0) || junkNear(addr0)) { return false }
        var addr = addr0
        for _ in 0..<64 {
            guard addr >= tLo, addr < tHi else { return false }
            guard let ip = dis.one(img, addr) else { return false }
            let mn = fixedStr(ip.pointee.mnemonic, 32)
            let op = fixedStr(ip.pointee.op_str, 160)
            let firstTwo = Array(firstBytes(ip.pointee.bytes, min(2, Int(ip.pointee.size))))
            let bad = junkMn.contains(mn) || firstTwo == [0, 0] ||
                ((mn == "push" || mn == "pop") && (op == "cs" || op == "ds" || op == "es" || op == "ss"))
            let ends = mn == "ret" || mn == "jmp" || disc.insns[addr] != nil
            let sz = UInt32(ip.pointee.size)
            cs_free(ip, 1)
            if bad { return false }
            if ends { return true }
            addr += sz
        }
        return true
    }

    var seeds: [UInt32] = []
    for site in img.relocs {
        if site >= tLo && site < tHi { continue }   // pe.py: seeds are the in-text targets of
        let v = img.u32(site)                         // pointers that live outside .text
        if v >= tLo && v < tHi { seeds.append(v) }
    }
    for va in img.exportOrder where va >= tLo && va < tHi { seeds.append(va) }
    seeds = seeds.filter { plausible($0) }
    if dbg { eprint("dbg relocs \(img.relocs.count) textPtrs \(textPtrs.count)") }
    if dbg { eprint("dbg entry \(img.entry) tLo \(tLo) tHi \(tHi) merged \(merged) seeds \(seeds.count)") }
    var work: [UInt32] = [img.entry] + seeds
    disc.calls.insert(img.entry)
    disc.calls.formUnion(seeds)
    var seenStarts = Set<UInt32>()

    var dbgStarts = 0
    func decodeFrom(_ addr0: UInt32) {
        var addr = addr0
        if dbg, dbgStarts < 4 { dbgStarts += 1; eprint("dbg start \(addr0) first decode nil? \(dis.one(img, addr0) == nil)") }
        while addr >= tLo && addr < tHi && disc.insns[addr] == nil {
            guard let ip = dis.one(img, addr) else { return }
            let mn = fixedStr(ip.pointee.mnemonic, 32)
            let op = fixedStr(ip.pointee.op_str, 160)
            let size = UInt32(ip.pointee.size)
            disc.insns[addr] = (size, mn, op)
            let detail = ip.pointee.detail!.pointee.x86
            let nops = Int(detail.op_count)
            let isCall = isCallMn(mn), isJump = isJumpMn(mn)
            let nxt = addr + size
            if !isCall && !isJump {
                for k in 0..<nops {
                    let o = xop(detail, k)
                    if o.type == X86_OP_IMM {
                        let v = UInt32(truncatingIfNeeded: o.imm)
                        var hasReloc = false
                        var p = Int(addr) + 1
                        while p < Int(nxt) { if relocSiteSet.contains(UInt32(p)) { hasReloc = true; break }; p += 1 }
                        if v >= tLo && v < tHi && hasReloc && plausible(v) {
                            disc.calls.insert(v)
                            work.append(v)
                        }
                    }
                }
            }
            var stop = false
            if isCall || isJump {
                let o = xop(detail, 0)
                if o.type == X86_OP_IMM {
                    let tgt = UInt32(truncatingIfNeeded: o.imm)
                    if isCall { disc.calls.insert(tgt) }
                    work.append(tgt)
                } else if o.type == X86_OP_MEM {
                    if o.mem.base == X86_REG_INVALID && o.mem.index == X86_REG_INVALID {
                        let slot = UInt32(truncatingIfNeeded: o.mem.disp)
                        if let (dll, name) = img.imports[slot] {
                            disc.importCalls["\(dll)!\(name)", default: 0] += 1
                        }
                    } else if mn == "jmp" && o.mem.index != X86_REG_INVALID && o.mem.scale == 4 && o.mem.base == X86_REG_INVALID {
                        var tbl = UInt32(truncatingIfNeeded: o.mem.disp)
                        var tgts: [UInt32] = []
                        while relocSiteSet.contains(tbl) {
                            let v = img.u32(tbl)
                            if !(v >= tLo && v < tHi) { break }
                            tgts.append(v)
                            tbl += 4
                            if ptrTargets.contains(tbl) { break }
                        }
                        disc.jumpTables[addr] = (tbl, tgts)
                        work.append(contentsOf: tgts)
                    } else if mn == "jmp" {
                        disc.unresolved.append(addr)
                    }
                } else if mn == "jmp" {
                    disc.unresolved.append(addr)
                }
                if mn == "jmp" { stop = true }
            }
            cs_free(ip, 1)
            if stop { return }
            if ["ret", "retf", "iretd", "hlt", "ud2", "int3"].contains(mn) { return }
            addr = nxt
        }
    }

    var pass = 0
    while !work.isEmpty {
        while !work.isEmpty {
            let a = work.removeLast()
            if seenStarts.contains(a) { continue }
            seenStarts.insert(a)
            decodeFrom(a)
        }
        pass += 1
        if dbg { eprint("dbg pass \(pass) insns \(disc.insns.count) calls \(disc.calls.count) work \(work.count)") }
        if merged {
            var cov = Set<UInt32>()
            for (a, v) in disc.insns { for k in 0..<Int(v.size) { cov.insert(a + UInt32(k)) } }
            var nw: [UInt32] = []
            for e in textPtrs where e.site >= tLo && e.site < tHi {
                if cov.contains(e.site) { continue }
                if seenStarts.contains(e.v) || cov.contains(e.v) { continue }
                if plausible(e.v) { nw.append(e.v) }
            }
            disc.calls.formUnion(nw)
            work.append(contentsOf: nw)
        }
    }
    disc.unresolved.sort()
    return (disc, img, (tLo, tHi))
}
