// memorder.swift: memory-ordering audit (port of tools/memorder.py). x86 keeps loads/stores in
// order; ARM64 does not. Functions that take part in lock-free synchronisation (locked
// instructions, yield/spin loops, globals touched by locked ops) get acquire loads and release
// stores so the compiled runtime cannot reorder a lock-free protocol into breaking it.
import Foundation
import capstone

let YIELD_IMPORTS: Set<String> = ["_Thrd_yield", "?_Yield@_Context@details@Concurrency@@SAXXZ", "__crtSleep", "Sleep",
                                  "SwitchToThread", "_Thrd_sleep",
                                  "?_SpinOnce@?$_SpinWait@$00@details@Concurrency@@QAE_NXZ",
                                  "?_UnderlyingYield@details@Concurrency@@YAXXZ"]
let MEMORDER_VERSION = 5

let BRACKET_RE = try! NSRegularExpression(pattern: "\\[([^\\]]*)\\]")
let HEX_RE = try! NSRegularExpression(pattern: "^0x[0-9a-f]+$")
let REG16_RE = try! NSRegularExpression(pattern: "^e[a-z]{2}$")
let MOVLEA_RE = try! NSRegularExpression(pattern: "^(?:mov \\w+, |lea \\w+, (?:\\w+ ptr )?\\[)(0x[0-9a-f]+)\\]?$")
func reFirst(_ re: NSRegularExpression, _ s: String, group: Int = 1) -> String? {
    let r = NSRange(s.startIndex..., in: s)
    guard let m = re.firstMatch(in: s, range: r), m.numberOfRanges > group,
          let rr = Range(m.range(at: group), in: s) else { return nil }
    return String(s[rr])
}
func reMatch(_ re: NSRegularExpression, _ s: String) -> Bool {
    let r = NSRange(s.startIndex..., in: s)
    return re.firstMatch(in: s, range: r) != nil
}

func memIsLocked(_ m: String, _ o: String) -> Bool {
    m.hasPrefix("lock ") || (m == "xchg" && o.contains("ptr"))
}

func memWritesMemory(_ m: String, _ o: String) -> Bool {
    if m == "push" || m == "call" || m.hasPrefix("stos") || m.hasPrefix("movs") ||
       m.hasPrefix("rep") || m.hasPrefix("lock") { return true }
    if !o.contains("ptr") { return false }
    if m == "cmp" || m == "test" || m == "push" || m.hasPrefix("j") || m.hasPrefix("cvt") ||
       m.hasPrefix("ucomi") || m.hasPrefix("comi") { return false }
    return o.components(separatedBy: ",").first?.contains("ptr") ?? false
}

func memFull(_ r: String) -> String {
    ["al": "eax", "ah": "eax", "ax": "eax", "bl": "ebx", "bh": "ebx", "bx": "ebx",
     "cl": "ecx", "ch": "ecx", "cx": "ecx", "dl": "edx", "dh": "edx", "dx": "edx",
     "si": "esi", "di": "edi", "bp": "ebp", "sp": "esp"][r] ?? r
}

func memSuccessors(_ p: Program, _ a: UInt32, _ bset: Set<UInt32>) -> [UInt32] {
    guard let (s, m, o) = p.insns[a] else { return [] }
    var out: [UInt32] = []
    if m == "jmp" {
        if let jt = p.jumpTables[a] { out = jt.targets }
        else if o.hasPrefix("0x") { out = [UInt32(o.dropFirst(2), radix: 16) ?? 0] }
    } else if m.hasPrefix("ret") || m == "int3" || m == "ud2" || m == "hlt" || p.isNoreturnCall(a) {
        out = []
    } else {
        out = [a + s]
        if (m.hasPrefix("j") || m == "loop" || m == "jecxz") && o.hasPrefix("0x") {
            out.append(UInt32(o.dropFirst(2), radix: 16) ?? 0)
        }
    }
    return out.filter { bset.contains($0) }
}

// Natural-loop-like cycles: for every back edge a -> t (t <= a), the instructions on some path
// t -> ... -> a.
func memLoops(_ p: Program, _ body: [UInt32]) -> [(UInt32, [UInt32])] {
    let bset = Set(body)
    var succ: [UInt32: [UInt32]] = [:]
    for a in body { succ[a] = memSuccessors(p, a, bset) }
    var pred: [UInt32: [UInt32]] = [:]
    for (a, ss) in succ { for t in ss { pred[t, default: []].append(a) } }
    var out: [(UInt32, [UInt32])] = []
    for a in body {
        for t in succ[a] ?? [] where t <= a {
            var fwd = Set<UInt32>([t])
            var work = [t]
            while !work.isEmpty {
                for y in succ[work.removeLast()] ?? [] where !fwd.contains(y) { fwd.insert(y); work.append(y) }
            }
            if !fwd.contains(a) { continue }
            var back = Set<UInt32>([a, t])
            work = [a]
            while !work.isEmpty {
                for y in pred[work.removeLast()] ?? [] where !back.contains(y) && fwd.contains(y) {
                    back.insert(y); work.append(y)
                }
            }
            out.append((t, back.sorted()))
        }
    }
    return out
}

func regsAccess(_ dis: Dis, _ ip: UnsafeMutablePointer<cs_insn>) -> (read: [UInt16], write: [UInt16]) {
    let rr = UnsafeMutablePointer<UInt16>.allocate(capacity: 64)
    let rw = UnsafeMutablePointer<UInt16>.allocate(capacity: 64)
    rr.initialize(repeating: 0, count: 64); rw.initialize(repeating: 0, count: 64)
    var rc: UInt8 = 0; var wc: UInt8 = 0
    _ = cs_regs_access(dis.h, ip, rr, &rc, rw, &wc)
    let read = Array(UnsafeBufferPointer(start: rr, count: Int(rc)))
    let write = Array(UnsafeBufferPointer(start: rw, count: Int(wc)))
    rr.deallocate(); rw.deallocate()
    return (read, write)
}

func memSpinLoop(_ p: Program, _ dis: Dis, _ header: UInt32, _ region: [UInt32]) -> Bool {
    // No stores, no calls, no register carried from one iteration to the next, and a non-stack
    // load: every iteration is identical, so only another thread's store can end it.
    for x in region {
        let (_, m, o) = p.insns[x]!
        if memWritesMemory(m, o) { return false }
    }
    var allWrites = Set<String>()
    for x in region {
        guard let ip = dis.one(p.img, x) else { continue }
        let acc = regsAccess(dis, ip)
        for r in acc.write { allWrites.insert(memFull(p.dis.regName(UInt32(r)))) }
        cs_free(ip, 1)
    }
    let order = region.filter { $0 >= header } + region.filter { $0 < header }
    var written = Set<String>()
    var load = false
    for x in order {
        guard let ip = dis.one(p.img, x) else { continue }
        let mn = fixedStr(ip.pointee.mnemonic, 32)
        let op = fixedStr(ip.pointee.op_str, 160)
        let d = ip.pointee.detail!.pointee.x86
        let acc = regsAccess(dis, ip)
        var r = Set(acc.read.map { memFull(p.dis.regName(UInt32($0))) })
        var wset = Set(acc.write.map { memFull(p.dis.regName(UInt32($0))) })
        r.remove("eflags"); wset.remove("eflags")
        let parts = op.components(separatedBy: ", ")
        if mn.hasPrefix("xor") && Int(d.op_count) == 2 && parts.first == parts.last { r = [] }
        if !r.subtracting(written).intersection(allWrites).isEmpty { cs_free(ip, 1); return false }
        written.formUnion(wset)
        for k in 0..<Int(d.op_count) {
            let o = xop(d, k)
            if o.type == X86_OP_MEM && !mn.hasPrefix("lea") {
                let regs = Set([o.mem.base, o.mem.index]
                    .filter { $0 != X86_REG_INVALID }
                    .map { p.dis.regName(UInt32($0.rawValue)) })
                if regs.isDisjoint(with: ["esp", "ebp"]) && o.mem.segment != X86_REG_FS { load = true }
            }
        }
        cs_free(ip, 1)
    }
    return load
}

func memAnalyse(_ p: Program, _ dis: Dis) -> (Set<UInt32>, Set<String>) {
    let imports = p.img.imports
    let yieldOps = Set(imports.filter { YIELD_IMPORTS.contains($0.value.name) }.keys.map { "dword ptr [\(hex(UInt64($0)))]" })
    let starts = (p.allStarts.union(p.directCalls)).sorted()
    var ordered = Set<UInt32>()
    var lockedGlobals = Set<UInt32>()
    let addrs = p.insns.keys.sorted()
    var index: [UInt32: Int] = [:]
    for (k, a) in addrs.enumerated() { index[a] = k }
    for a in addrs {
        let (_, m, o) = p.insns[a]!
        if !memIsLocked(m, o) { continue }
        if let inner = reFirst(BRACKET_RE, o) {
            if reMatch(HEX_RE, inner) {
                lockedGlobals.insert(UInt32(inner.dropFirst(2), radix: 16) ?? 0)
            } else if reMatch(REG16_RE, inner) {
                // `mov ecx, <global>; xchg [ecx], eax`
                let i = index[a] ?? 0
                let lo = max(0, i - 6)
                var b = i - 1
                while b >= lo {
                    let (_, bm, bo) = p.insns[addrs[b]]!
                    let dst = bo.components(separatedBy: ", ").first ?? ""
                    if dst == inner {
                        if let g = reFirst(MOVLEA_RE, "\(bm) \(bo)") {
                            let v = UInt32(g.dropFirst(2), radix: 16) ?? 0
                            if v >= p.img.base { lockedGlobals.insert(v) }
                        }
                        break
                    }
                    b -= 1
                }
            }
        }
    }
    for f in starts {
        guard let body = try? p.functionBody(f) else { continue }
        var hasLocked = false
        for a in body {
            let (_, m, o) = p.insns[a]!
            if memIsLocked(m, o) { hasLocked = true }
            if let inner = reFirst(BRACKET_RE, o), reMatch(HEX_RE, inner) {
                if lockedGlobals.contains(UInt32(inner.dropFirst(2), radix: 16) ?? 0) { ordered.insert(a) }
            }
        }
        if hasLocked { ordered.formUnion(body) }
        let bodySet = Set(body)
        var yieldCalls = yieldOps
        for a in body {
            let (_, m, o) = p.insns[a]!
            if m == "mov" && yieldOps.contains(o.components(separatedBy: ", ").last ?? "") {
                yieldCalls.insert(o.components(separatedBy: ",").first ?? "")
            }
        }
        for (header, region) in memLoops(p, body) {
            let hasYield = region.contains { x in
                let (_, m, o) = p.insns[x]!
                return m == "call" && yieldCalls.contains(o)
            }
            if hasYield {
                ordered.formUnion(region)
            } else if memSpinLoop(p, dis, header, region) {
                ordered.formUnion(region)
            }
            _ = bodySet
        }
    }
    return (ordered, [])
}

// (reasons, ordered) with the native cache build/<module>/memorder.json keyed by discover mtime.
func memOrderOrdered(_ p: Program) -> Set<UInt32> {
    let cachePath = buildDir(p.module) + "/memorder.json"
    let stamp = discoverMtime(p.module)
    if let data = try? Data(contentsOf: URL(fileURLWithPath: cachePath)),
       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
       obj["stamp"] as? Double == stamp, obj["version"] as? Int == MEMORDER_VERSION,
       let arr = obj["ordered"] as? [NSNumber] {
        return Set(arr.map { $0.uint32Value })
    }
    let (ordered, _) = memAnalyse(p, p.dis)
    let obj: [String: Any] = ["stamp": stamp, "version": MEMORDER_VERSION,
                              "ordered": ordered.map { NSNumber(value: $0) }]
    if let data = try? JSONSerialization.data(withJSONObject: obj) {
        try? FileManager.default.createDirectory(atPath: buildDir(p.module), withIntermediateDirectories: true)
        try? data.write(to: URL(fileURLWithPath: cachePath))
    }
    return ordered
}
