import Foundation
import capstone

let GPR = ["eax", "ecx", "edx", "ebx", "esp", "ebp", "esi", "edi"]
let R8: [String: (String, Int)] = ["al": ("eax", 0), "cl": ("ecx", 0), "dl": ("edx", 0), "bl": ("ebx", 0),
                                   "ah": ("eax", 8), "ch": ("ecx", 8), "dh": ("edx", 8), "bh": ("ebx", 8)]
let R16: [String: String] = ["ax": "eax", "cx": "ecx", "dx": "edx", "bx": "ebx",
                             "sp": "esp", "bp": "ebp", "si": "esi", "di": "edi"]
let SREG: [String: String] = ["cs": "SEL_CS", "ds": "SEL_DS", "es": "SEL_DS", "ss": "SEL_DS",
                              "gs": "SEL_DS", "fs": "SEL_FS"]
let NORETURN_IMPORTS: Set<String> = [
    "?_Xlength_error@std@@YAXPBD@Z", "?_Xout_of_range@std@@YAXPBD@Z", "?_Xbad_alloc@std@@YAXXZ",
    "?_Xinvalid_argument@std@@YAXPBD@Z", "?_Xbad_function_call@std@@YAXXZ",
    "?_Throw_C_error@std@@YAXH@Z", "?_Throw_Cpp_error@std@@YAXH@Z", "?_Throw_future_error@std@@YAXABVerror_code@1@@Z",
    "?_Rethrow_future_exception@std@@YAXVexception_ptr@1@@Z", "_CxxThrowException", "_exit", "exit",
    "_amsg_exit", "?terminate@@YAXXZ", "longjmp",
]
func UT(_ s: Int) -> String { [1: "uint8_t", 2: "uint16_t", 4: "uint32_t", 8: "uint64_t"][s]! }
func STy(_ s: Int) -> String { [1: "int8_t", 2: "int16_t", 4: "int32_t", 8: "int64_t"][s]! }
func RD(_ s: Int) -> String { [1: "rd8", 2: "rd16", 4: "rd32", 8: "rd64"][s]! }
func WR(_ s: Int) -> String { [1: "wr8", 2: "wr16", 4: "wr32", 8: "wr64"][s]! }
let CC: [String: String] = [
    "o": "of", "no": "!of", "b": "cf", "ae": "!cf", "e": "zf", "ne": "!zf",
    "be": "(cf|zf)", "a": "!(cf|zf)", "s": "sf", "ns": "!sf", "p": "pf", "np": "!pf",
    "l": "(sf!=of)", "ge": "(sf==of)", "le": "(zf|(sf!=of))", "g": "(!zf&(sf==of))",
]
func hex(_ v: UInt64) -> String { "0x" + String(v, radix: 16) }
func hx8(_ v: UInt32) -> String { String(format: "%08x", v) }
func hx(_ v: UInt32) -> String { "0x" + String(v, radix: 16) }
func rstripP(_ s: String) -> String { var t = s; while t.hasSuffix("p") { t = String(t.dropLast()) }; return t }

struct LiftUnsupported: Error { let why: String }
func uns(_ w: String) throws -> Never { throw LiftUnsupported(why: w) }

enum Line {
    case code(String)
    case syncOut
    case syncIn(target: String?, addr: UInt32)
}

final class Program {
    let module: String
    let img: Image
    private let ownerDis: Dis
    var dis: Dis {
        if Thread.isMainThread { return ownerDis }
        if let d = Thread.current.threadDictionary["noitaforge.dis.\(module)"] as? Dis { return d }
        let d = Dis()
        Thread.current.threadDictionary["noitaforge.dis.\(module)"] = d
        return d
    }
    var insns: [UInt32: (size: UInt32, mn: String, op: String)] = [:]
    var jumpTables: [UInt32: (tbl: UInt32, targets: [UInt32])] = [:]
    var allStarts: Set<UInt32> = []
    var directCalls: Set<UInt32> = []
    var tLo: UInt32 = 0
    var tHi: UInt32 = 0
    var noreturnOps: Set<String> = []
    let tsoMode: String
    var ordered: Set<UInt32>?
    var icProfile = false
    var icTargets: [UInt32: [UInt32]] = [:]
    var syncOverride: String?
    let syncModeEnv: String
    var syncMode: String { syncOverride ?? syncModeEnv }
    var summaries: [String: RegsumSummary]?
    let slotMode: String

    init(_ module: String = "noita", _ dis: Dis) {
        self.module = module
        self.ownerDis = dis
        img = loadImage(module)
        let disc = loadOrDiscover(module, dis)
        insns = disc.insns
        jumpTables = disc.jumpTables
        allStarts = disc.calls
        for (_, v) in insns where v.mn == "call" && v.op.hasPrefix("0x") {
            directCalls.insert(UInt32(v.op.dropFirst(2), radix: 16) ?? 0)
        }
        (tLo, tHi) = img.section(".text")!
        for (slot, (_, name)) in img.imports where NORETURN_IMPORTS.contains(name) {
            noreturnOps.insert("dword ptr [\(hex(UInt64(slot)))]")
        }
        let env = ProcessInfo.processInfo.environment
        tsoMode = env["NOITAFORGE_TSO"] ?? "auto"
        syncModeEnv = env["NOITAFORGE_SYNC"] ?? "live"
        slotMode = env["NOITAFORGE_SLOTS"] ?? "off"
        precondition(["auto", "all", "off"].contains(tsoMode), "NOITAFORGE_TSO=\(tsoMode)")
        precondition(["full", "dirty", "live", "check"].contains(syncModeEnv), "NOITAFORGE_SYNC=\(syncModeEnv)")
        precondition(["on", "off", "check"].contains(slotMode), "NOITAFORGE_SLOTS=\(slotMode)")
    }

    func isOrdered(_ a: UInt32) -> Bool {
        if tsoMode != "auto" { return tsoMode == "all" }
        if ordered == nil { ordered = memOrderOrdered(self) }
        return ordered!.contains(a)
    }
    func isNoreturnCall(_ a: UInt32) -> Bool {
        guard let v = insns[a] else { return false }
        return v.mn == "call" && noreturnOps.contains(v.op)
    }
    func decode(_ addr: UInt32) -> UnsafeMutablePointer<cs_insn> {
        guard let ip = dis.one(img, addr) else { die("undecoded \(hx8(addr))") }
        return ip
    }
    func isFunc(_ a: UInt32) -> Bool { allStarts.contains(a) || directCalls.contains(a) }

    func functionBody(_ start: UInt32) throws -> [UInt32] {
        var body = Set<UInt32>()
        var work = [start]
        while !work.isEmpty {
            var a = work.removeLast()
            while !body.contains(a) {
                guard let v = insns[a] else { throw LiftUnsupported(why: "undecoded \(hx(a))") }
                body.insert(a)
                let (size, mn, op) = v
                let nxt = a + size
                if mn == "jmp" {
                    if let jt = jumpTables[a] { work.append(contentsOf: jt.targets) }
                    else if op.hasPrefix("0x") {
                        let t = UInt32(op.dropFirst(2), radix: 16) ?? 0
                        if !(isFunc(t) && t != start) { work.append(t) }
                    }
                    break
                }
                if mn.hasPrefix("j") || mn.hasPrefix("bnd j") || mn == "loop" || mn == "jecxz" {
                    work.append(UInt32(op.dropFirst(2), radix: 16) ?? 0)
                }
                if mn == "ret" || mn == "bnd ret" || mn == "int3" || mn == "ud2" || mn == "hlt" || mn.hasPrefix("ret") || isNoreturnCall(a) {
                    break
                }
                a = nxt
            }
        }
        return body.sorted()
    }
}

final class FnLifter {
    let p: Program
    let start: UInt32
    var lines: [Line] = []
    var labels = Set<UInt32>()
    var importSlots = Set<UInt32>()
    var xmmUsed = Set<Int>()
    var callees = Set<UInt32>()
    var bodySet = Set<UInt32>()
    var cur = cs_insn()
    var curMn = ""
    var curOp = ""
    var inRw = false
    var syncStats = [0, 0, 0, 0]

    init(_ p: Program, _ start: UInt32) {
        self.p = p
        self.start = start
    }

    func regName(_ r: x86_reg) -> String { p.dis.regName(UInt32(r.rawValue)) }

    func addr(_ mem: x86_op_mem) throws -> String {
        var parts: [String] = []
        if mem.base != X86_REG_INVALID { parts.append(regName(mem.base)) }
        if mem.index != X86_REG_INVALID {
            let idx = regName(mem.index)
            parts.append(mem.scale != 1 ? "\(idx)*\(mem.scale)" : idx)
        }
        if mem.disp != 0 || parts.isEmpty {
            parts.append("\(hex(UInt64(bitPattern: Int64(mem.disp)) & 0xffffffff))u")
        }
        var e = parts.joined(separator: "+")
        if !inRw { /* x_insns bookkeeping is slots-only; off by default */ }
        if mem.segment == X86_REG_FS {
            e = "c->fs_base+\(e)"
        } else if mem.segment != X86_REG_INVALID && mem.segment != X86_REG_DS && mem.segment != X86_REG_SS && mem.segment != X86_REG_ES {
            try uns("segment")
        }
        return "(uint32_t)(\(e))"
    }

    func rwAddr(_ o: cs_x86_op) throws -> String {
        inRw = true
        defer { inRw = false }
        return try addr(o.mem)
    }

    func rd(_ o: cs_x86_op, size: Int? = nil) throws -> String {
        let sz = size ?? Int(o.size)
        if o.type == X86_OP_REG {
            let n = regName(o.reg)
            if GPR.contains(n) { return sz == 4 ? n : "(\(UT(sz)))\(n)" }
            if let r = R16[n] { return "(uint16_t)\(r)" }
            if let (r, sh) = R8[n] { return sh != 0 ? "(uint8_t)(\(r)>>\(sh))" : "(uint8_t)\(r)" }
            if let s = SREG[n] { return "(\(UT(sz)))\(s)" }
            try uns("reg \(n)")
        }
        if o.type == X86_OP_IMM {
            let bits = 8 * sz
            let mask: UInt64 = sz == 8 ? .max : (UInt64(1) << UInt64(bits)) - 1
            let v = UInt64(bitPattern: o.imm) & mask
            return "(\(UT(sz)))\(hex(v))u"
        }
        if o.type == X86_OP_MEM {
            let a = try rwAddr(o)
            return "\(RD(sz))\(try order(o, "_acq"))(\(a))"
        }
        try uns("operand")
    }

    func order(_ o: cs_x86_op, _ suffix: String) throws -> String {
        let m = o.mem
        if (m.base == X86_REG_ESP || m.base == X86_REG_EBP) && m.segment != X86_REG_FS { return "" }
        return p.isOrdered(curAddr) ? suffix : ""
    }

    func xmm(_ o: cs_x86_op) throws -> String {
        guard o.type == X86_OP_REG else { try uns("xmm reg") }
        let n = regName(o.reg)
        guard n.hasPrefix("xmm") else { try uns(n) }
        let k = Int(n.dropFirst(3)) ?? 0
        xmmUsed.insert(k)
        return "x\(k)"
    }

    // Cont34: AVX-512 opmask registers k0-k7 (Capstone names "k0"..."k7").
    // Mask state lives directly in c->k[] (not a synced local): writes are
    // visible across calls exactly like guest volatile mask registers.
    func isKReg(_ o: cs_x86_op) -> Bool {
        guard o.type == X86_OP_REG else { return false }
        let n = regName(o.reg)
        return n.count == 2 && n.first == "k" && ("0"..."7").contains(n.last!)
    }
    func kIndex(_ o: cs_x86_op) throws -> Int {
        guard isKReg(o) else { try uns("k reg") }
        return Int(regName(o.reg).last!.asciiValue! - 48)
    }
    func kVal(_ o: cs_x86_op) throws -> String { "c->k[\(try kIndex(o))]" }
    func kWidthBytes(_ m: String) throws -> Int {
        switch m.last {
        case "b": return 1
        case "w": return 2
        case "d": return 4
        case "q": return 8
        default: try uns("k width \(m)")
        }
    }
    func kMask64(_ bytes: Int) -> String { bytes >= 8 ? "~0ull" : "0x\(String((UInt64(1) << UInt64(8 * bytes)) - 1, radix: 16))ull" }

    func emit(_ s: String) { lines.append(.code("  " + s)) }

    func flagsLogic(_ r: String, _ size: Int) {
        let bits = 8 * size
        emit("zf = (\(UT(size)))\(r) == 0; sf = ((uint32_t)\(r) >> \(bits - 1)) & 1; " +
             "cf = 0; of = 0; pf = parity8(\(r));")
    }
    func flagsAdd(_ a: String, _ b: String, _ r: String, _ size: Int, carryIn: String = "0") {
        let bits = 8 * size
        emit("zf = (\(UT(size)))\(r) == 0; sf = ((uint32_t)\(r) >> \(bits - 1)) & 1; pf = parity8(\(r));")
        emit("cf = ((uint64_t)(\(UT(size)))\(a) + (\(UT(size)))\(b) + \(carryIn)) >> \(bits); " +
             "of = ((~(\(a) ^ \(b)) & (\(a) ^ \(r))) >> \(bits - 1)) & 1;")
    }
    func flagsSub(_ a: String, _ b: String, _ r: String, _ size: Int, borrowIn: String = "0") {
        let bits = 8 * size
        emit("zf = (\(UT(size)))\(r) == 0; sf = ((uint32_t)\(r) >> \(bits - 1)) & 1; pf = parity8(\(r));")
        if borrowIn == "0" {
            emit("cf = (\(UT(size)))\(a) < (\(UT(size)))\(b);")
        } else {
            emit("cf = (uint64_t)(\(UT(size)))\(a) < (uint64_t)(\(UT(size)))\(b) + \(borrowIn);")
        }
        emit("of = (((\(a) ^ \(b)) & (\(a) ^ \(r))) >> \(bits - 1)) & 1;")
    }

    var curAddr: UInt32 { UInt32(truncatingIfNeeded: cur.address) }
    var curSize: UInt32 { UInt32(cur.size) }

    func syncOut() { lines.append(.syncOut) }
    func syncIn(_ target: String?) { lines.append(.syncIn(target: target, addr: curAddr)) }

    func callDirect(_ target: UInt32, retAddr: UInt32, tail: Bool = false) {
        if !tail { emit("esp -= 4; wr32(esp, \(hex(UInt64(retAddr)))u);") }
        syncOut()
        emit("F_\(hx8(target))(c);")
        if tail { emit("return;") } else { syncIn(String(target)) }
        callees.insert(target)
    }

    func callIndirect(_ targetExpr: String, retAddr: UInt32, tail: Bool = false, key: String? = nil) {
        emit("{ uint32_t t_ = \(targetExpr);")
        if !tail { emit("esp -= 4; wr32(esp, \(hex(UInt64(retAddr)))u);") }
        syncOut()
        let site = curAddr
        for t in p.icTargets[site] ?? [] {
            emit("if (t_ == \(hex(UInt64(t)))u) { " + (p.icProfile ? "guest_call_site(c, t_, \(hex(UInt64(site)))u);" : "F_\(hx8(t))(c);"))
            if !tail { syncIn(String(t)) }
            emit("} else")
            callees.insert(t)
        }
        emit("{ " + (p.icProfile ? "guest_call_site(c, t_, \(hex(UInt64(site)))u);" : "guest_call(c, t_);"))
        if !tail { syncIn(key) }
        emit("} }")
        if tail { emit("return;") }
    }

    func noteImport(_ o: cs_x86_op) -> String? {
        if o.type == X86_OP_MEM && o.mem.base == X86_REG_INVALID && o.mem.index == X86_REG_INVALID {
            let slot = UInt64(bitPattern: Int64(o.mem.disp)) & 0xffffffff
            if let (dll, name) = p.img.imports[UInt32(truncatingIfNeeded: slot)] {
                importSlots.insert(UInt32(truncatingIfNeeded: slot))
                if o.mem.segment == X86_REG_INVALID || o.mem.segment == X86_REG_DS {
                    return "\(dll.lowercased())!\(name)"
                }
            }
        }
        return nil
    }

    func goto(_ t: UInt32) throws -> String {
        guard bodySet.contains(t) else { try uns("jump outside body \(hx(t))") }
        labels.insert(t)
        return "goto L_\(hx8(t));"
    }

    func wr(_ o: cs_x86_op, _ val: String, size: Int? = nil) throws {
        let sz = size ?? Int(o.size)
        if o.type == X86_OP_REG {
            let n = regName(o.reg)
            if GPR.contains(n) {
                emit("\(n) = (uint32_t)(\(val));")
            } else if let r = R16[n] {
                emit("\(r) = (\(r) & 0xffff0000u) | (uint16_t)(\(val));")
            } else if let (r, sh) = R8[n] {
                emit("\(r) = (\(r) & ~(0xffu<<\(sh))) | ((uint32_t)(uint8_t)(\(val))<<\(sh));")
            } else {
                try uns("reg \(n)")
            }
        } else if o.type == X86_OP_MEM {
            let a = try rwAddr(o)
            let v = "(\(val))"
            emit("\(WR(sz))\(try order(o, "_rel"))(\(a), (\(UT(sz)))\(v));")
        } else {
            try uns("write operand")
        }
    }

    func wrRegNamed(_ name: String, _ size: Int, _ val: String) throws {
        let n = name
        if GPR.contains(n) && size == 4 { emit("\(n) = (uint32_t)(\(val));") }
        else if n == "ax" { emit("eax = (eax & 0xffff0000u) | (uint16_t)(\(val));") }
        else if n == "al" { emit("eax = (eax & ~0xffu) | ((uint32_t)(uint8_t)(\(val)));") }
        else if n == "cx" { emit("ecx = (ecx & 0xffff0000u) | (uint16_t)(\(val));") }
        else if n == "cl" { emit("ecx = (ecx & ~0xffu) | ((uint32_t)(uint8_t)(\(val)));") }
        else if n == "dx" { emit("edx = (edx & 0xffff0000u) | (uint16_t)(\(val));") }
        else if n == "dl" { emit("edx = (edx & ~0xffu) | ((uint32_t)(uint8_t)(\(val)));") }
        else if n == "bx" { emit("ebx = (ebx & 0xffff0000u) | (uint16_t)(\(val));") }
        else if n == "bl" { emit("ebx = (ebx & ~0xffu) | ((uint32_t)(uint8_t)(\(val)));") }
        else { try uns("reg \(n)") }
    }

    func liftInsn(_ i: UnsafeMutablePointer<cs_insn>) throws {
        let x = i.pointee
        var m = fixedStr(x.mnemonic, 32)
        let detail = x.detail!.pointee.x86
        let nops = Int(detail.op_count)
        var ops: [cs_x86_op] = []
        for k in 0..<nops { ops.append(xop(detail, k)) }
        var prefix = ""
        if m.hasPrefix("rep ") || m.hasPrefix("repz ") || m.hasPrefix("repne ") {
            let sp = m.firstIndex(of: " ")!
            prefix = String(m[m.startIndex..<sp])
            m = String(m[m.index(after: sp)...])
        }
        if m.hasPrefix("bnd ") { m = String(m.dropFirst(4)) }  // MPX prefix: plain insn semantics (lift spike)
        if m.hasPrefix("lock ") {
            try liftLocked(String(m.dropFirst(5)), ops)
            return
        }
        if m == "xchg" && ops.contains(where: { $0.type == X86_OP_MEM }) {
            try liftLocked(m, ops)  // xchg with memory is implicitly locked
            return
        }
        if m == "nop" || m == "wait" { return }
        if ["prefetcht0", "prefetcht1", "prefetcht2", "prefetchnta"].contains(m) { return }  // lift spike #35: prefetch hints are NOPs architecturally
        if m == "mov" {
            try wr(ops[0], try rd(ops[1], size: Int(ops[0].size)))
        } else if m == "movzx" || m == "movsx" {
            var src = try rd(ops[1])
            if m == "movsx" { src = "(int32_t)(\(STy(Int(ops[1].size))))\(src)" }
            try wr(ops[0], src)
        } else if m == "lea" {
            try wr(ops[0], try addr(ops[1].mem))
        } else if m == "push" {
            let v = ops[0].type != X86_OP_IMM ? try rd(ops[0], size: 4) : "\(hex(UInt64(bitPattern: ops[0].imm) & 0xffffffff))u"
            emit("{ uint32_t v_ = \(v); esp -= 4; wr32(esp, v_); }")
        } else if m == "pop" {
            emit("{ uint32_t v_ = rd32(esp); esp += 4;")
            try wr(ops[0], "v_")
            emit("}")
        } else if ["add", "sub", "adc", "sbb", "cmp"].contains(m) {
            let sz = Int(ops[0].size)
            emit("{ \(UT(sz)) a_ = \(try rd(ops[0])), b_ = \(try rd(ops[1], size: sz));")
            if m == "add" || m == "adc" {
                let cin = m == "adc" ? "cf" : "0"
                emit("\(UT(sz)) r_ = a_ + b_ + \(cin);")
                flagsAdd("a_", "b_", "r_", sz, carryIn: cin)
            } else {
                let bin = m == "sbb" ? "cf" : "0"
                emit("\(UT(sz)) r_ = a_ - b_ - \(bin);")
                flagsSub("a_", "b_", "r_", sz, borrowIn: bin)
            }
            if m != "cmp" { try wr(ops[0], "r_") }
            emit("}")
        } else if ["and", "or", "xor", "test"].contains(m) {
            let sz = Int(ops[0].size)
            let op = ["and": "&", "test": "&", "or": "|", "xor": "^"][m]!
            if m == "xor" && ops[0].type == X86_OP_REG && ops[1].type == X86_OP_REG && ops[0].reg == ops[1].reg {
                emit("{ \(UT(sz)) r_ = 0;")
            } else {
                emit("{ \(UT(sz)) r_ = \(try rd(ops[0])) \(op) \(try rd(ops[1], size: sz));")
            }
            flagsLogic("r_", sz)
            if m != "test" { try wr(ops[0], "r_") }
            emit("}")
        } else if m == "inc" || m == "dec" {
            let sz = Int(ops[0].size)
            emit("{ \(UT(sz)) a_ = \(try rd(ops[0])), b_ = 1, r_ = a_ \(m == "inc" ? "+" : "-") 1; uint8_t scf_ = cf;")
            if m == "inc" { flagsAdd("a_", "b_", "r_", sz) } else { flagsSub("a_", "b_", "r_", sz) }
            emit("cf = scf_;")
            try wr(ops[0], "r_")
            emit("}")
        } else if m == "neg" {
            let sz = Int(ops[0].size)
            emit("{ \(UT(sz)) a_ = 0, b_ = \(try rd(ops[0])), r_ = a_ - b_;")
            flagsSub("a_", "b_", "r_", sz)
            try wr(ops[0], "r_")
            emit("}")
        } else if m == "not" {
            try wr(ops[0], "~\(try rd(ops[0]))")
        } else if ["shl", "sal", "shr", "sar", "rol", "ror"].contains(m) {
            let sz = Int(ops[0].size)
            let bits = 8 * sz
            let cnt = ops.count > 1 ? try rd(ops[1], size: 1) : "1"
            emit("{ unsigned n_ = (\(cnt)) & 31; if (n_) { \(UT(sz)) a_ = \(try rd(ops[0])), r_;")
            if m == "shl" || m == "sal" {
                emit("r_ = (\(UT(sz)))((uint32_t)a_ << n_); cf = n_ <= \(bits) ? ((uint64_t)a_ >> (\(bits) - n_)) & 1 : 0;" +
                     " of = ((r_ >> \(bits - 1)) & 1) ^ cf;")
            } else if m == "shr" {
                emit("r_ = (\(UT(sz)))((uint32_t)a_ >> n_); cf = ((uint64_t)a_ >> (n_ - 1)) & 1; of = (a_ >> \(bits - 1)) & 1;")
            } else if m == "sar" {
                emit("r_ = (\(UT(sz)))((\(STy(sz)))a_ >> (n_ > \(bits - 1) ? \(bits - 1) : n_)); " +
                     "cf = ((int64_t)(\(STy(sz)))a_ >> (n_ - 1)) & 1; of = 0;")
            } else if m == "rol" {
                emit("unsigned k_ = n_ % \(bits); r_ = (\(UT(sz)))((a_ << k_) | (a_ >> ((\(bits) - k_) % \(bits)))); cf = r_ & 1; of = ((r_ >> \(bits - 1)) & 1) ^ cf;")
            } else {
                emit("unsigned k_ = n_ % \(bits); r_ = (\(UT(sz)))((a_ >> k_) | (a_ << ((\(bits) - k_) % \(bits)))); cf = (r_ >> \(bits - 1)) & 1; of = cf ^ ((r_ >> \(bits - 2)) & 1);")
            }
            if ["shl", "sal", "shr", "sar"].contains(m) {
                emit("zf = r_ == 0; sf = (r_ >> \(bits - 1)) & 1; pf = parity8(r_);")
            }
            try wr(ops[0], "r_")
            emit("} }")
        } else if m == "rcl" || m == "rcr" {
            let sz = Int(ops[0].size)
            let bits = 8 * sz
            let cnt = ops.count > 1 ? try rd(ops[1], size: 1) : "1"
            emit("{ unsigned k_ = ((\(cnt)) & 31) % \(bits + 1); if (k_) { uint64_t a_ = \(try rd(ops[0])), " +
                 "t_ = ((uint64_t)cf << \(bits)) | a_, w_ = (1ull << \(bits + 1)) - 1;")
            if m == "rcl" {
                emit("t_ = ((t_ << k_) | (t_ >> (\(bits + 1) - k_))) & w_; cf = (t_ >> \(bits)) & 1; of = ((t_ >> \(bits - 1)) & 1) ^ cf;")
            } else {
                emit("of = ((a_ >> \(bits - 1)) & 1) ^ cf; t_ = ((t_ >> k_) | (t_ << (\(bits + 1) - k_))) & w_; cf = (t_ >> \(bits)) & 1;")
            }
            try wr(ops[0], "(\(UT(sz)))t_")
            emit("} }")
        } else if m == "shld" || m == "shrd" {
            emit("{ unsigned n_ = (\(try rd(ops[2], size: 1))) & 31; if (n_) { uint32_t a_ = \(try rd(ops[0])), b_ = \(try rd(ops[1])), r_;")
            if m == "shld" {
                emit("r_ = (a_ << n_) | (b_ >> (32 - n_)); cf = (a_ >> (32 - n_)) & 1;")
            } else {
                emit("r_ = (a_ >> n_) | (b_ << (32 - n_)); cf = (a_ >> (n_ - 1)) & 1;")
            }
            emit("zf = r_ == 0; sf = r_ >> 31; pf = parity8(r_); of = 0;")
            try wr(ops[0], "r_")
            emit("} }")
        } else if m == "imul" {
            if ops.count == 1 {
                let sz = Int(ops[0].size)
                if sz == 1 {
                    emit("{ int32_t r_ = (int32_t)(int8_t)eax * (int8_t)\(try rd(ops[0])); eax = (eax & 0xffff0000u) | (uint16_t)r_; cf = of = r_ != (int8_t)r_; }")
                } else if sz == 2 {
                    emit("{ int32_t r_ = (int32_t)(int16_t)eax * (int16_t)\(try rd(ops[0])); eax = (eax & 0xffff0000u) | (uint16_t)r_;" +
                         " edx = (edx & 0xffff0000u) | (uint16_t)((uint32_t)r_ >> 16); cf = of = r_ != (int16_t)r_; }")
                } else {
                    emit("{ int64_t r_ = (int64_t)(int32_t)eax * (int32_t)\(try rd(ops[0])); eax = (uint32_t)r_; edx = (uint32_t)(r_ >> 32); cf = of = r_ != (int32_t)r_; }")
                }
            } else {
                let a = ops.count == 2 ? ops[0] : ops[1]
                let b = ops.count == 2 ? ops[1] : ops[2]
                let sz = Int(ops[0].size)
                emit("{ int64_t r_ = (int64_t)(\(STy(sz)))\(try rd(a, size: sz)) * (\(STy(sz)))\(try rd(b, size: sz)); cf = of = r_ != (\(STy(sz)))r_;")
                try wr(ops[0], "r_")
                emit("}")
            }
        } else if m == "mul" {
            guard ops[0].size == 4 else { try uns("mul r/m8/16") }
            emit("{ uint64_t r_ = (uint64_t)eax * \(try rd(ops[0])); eax = (uint32_t)r_; edx = (uint32_t)(r_ >> 32); cf = of = edx != 0; }")
        } else if m == "div" || m == "idiv" {
            guard ops[0].size == 4 else { try uns("div r/m8/16") }
            if m == "div" {
                emit("{ uint64_t n_ = ((uint64_t)edx << 32) | eax; uint32_t d_ = \(try rd(ops[0])); eax = (uint32_t)(n_ / d_); edx = (uint32_t)(n_ % d_); }")
            } else {
                emit("{ int64_t n_ = (int64_t)(((uint64_t)edx << 32) | eax); int32_t d_ = (int32_t)\(try rd(ops[0])); eax = (uint32_t)(int32_t)(n_ / d_); edx = (uint32_t)(int32_t)(n_ % d_); }")
            }
        } else if m == "cdq" {
            emit("edx = (uint32_t)((int32_t)eax >> 31);")
        } else if m == "cwde" {
            emit("eax = (uint32_t)(int32_t)(int16_t)eax;")
        } else if m == "cbw" {
            emit("eax = (eax & 0xffff0000u) | (uint16_t)(int16_t)(int8_t)eax;")
        } else if m == "xchg" {
            let sz = Int(ops[0].size)
            emit("{ \(UT(sz)) a_ = \(try rd(ops[0])), b_ = \(try rd(ops[1]));")
            try wr(ops[0], "b_")
            try wr(ops[1], "a_")
            emit("}")
        } else if m == "xadd" {
            let sz = Int(ops[0].size)
            emit("{ \(UT(sz)) a_ = \(try rd(ops[0])), b_ = \(try rd(ops[1])), r_ = a_ + b_;")
            flagsAdd("a_", "b_", "r_", sz)
            try wr(ops[1], "a_")
            try wr(ops[0], "r_")
            emit("}")
        } else if m == "cmpxchg" {
            let sz = Int(ops[0].size)
            emit("{ \(UT(sz)) a_ = (\(UT(sz)))eax, b_ = \(try rd(ops[0])), r_ = a_ - b_;")
            flagsSub("a_", "b_", "r_", sz)
            emit("if (zf) {")
            try wr(ops[0], try rd(ops[1]))
            emit("} else {")
            try wrRegNamed([4: "eax", 2: "ax", 1: "al"][sz] ?? "eax", sz, "b_")
            emit("} }")
        } else if m == "cmpxchg8b" {
            let a = try addr(ops[0].mem)
            emit("{ uint64_t m_ = rd64(\(a)); zf = m_ == (((uint64_t)edx << 32) | eax);")
            emit("if (zf) wr64(\(a), ((uint64_t)ecx << 32) | ebx); else { eax = (uint32_t)m_; edx = (uint32_t)(m_ >> 32); } }")
        } else if m == "xgetbv" {
            emit("eax = 3u; edx = 0;")  // lift spike: XCR0 = x87+SSE, matching cpuid_fixed (no OSXSAVE/AVX advertised)
        } else if m == "cpuid" {
            emit("cpuid_fixed(eax, &eax, &ebx, &ecx, &edx);")
        } else if m == "bswap" {
            try wr(ops[0], "__builtin_bswap32(\(try rd(ops[0])))")
        } else if m == "bsr" || m == "bsf" {
            emit("{ uint32_t s_ = \(try rd(ops[1])); zf = s_ == 0; if (s_) {")
            try wr(ops[0], m == "bsr" ? "31 - __builtin_clz(s_)" : "__builtin_ctz(s_)")
            emit("} }")
        } else if m == "bts" {
            guard ops[0].type == X86_OP_REG else { try uns("bts mem") }
            emit("{ unsigned b_ = \(try rd(ops[1], size: 1)) & 31; uint32_t v_ = \(try rd(ops[0])); cf = (v_ >> b_) & 1;")
            try wr(ops[0], "v_ | (1u << b_)")
            emit("}")
        } else if m.hasPrefix("set") {
            guard let c = CC[String(m.dropFirst(3))] else { try uns(m) }
            try wr(ops[0], c)
        } else if m.hasPrefix("cmov") {
            guard let c = CC[String(m.dropFirst(4))] else { try uns(m) }
            emit("if (\(c)) {")
            try wr(ops[0], try rd(ops[1]))
            emit("}")
        } else if m == "pushfd" {
            emit("{ uint32_t v_ = cf | 2 | (pf<<2) | (zf<<6) | (sf<<7) | 0x200 | (of<<11); esp -= 4; wr32(esp, v_); }")
        } else if m == "lahf" {
            emit("eax = (eax & ~0xff00u) | ((uint32_t)((sf<<7)|(zf<<6)|(pf<<2)|2|cf) << 8);")
        } else if m == "sahf" {
            emit("{ uint32_t h_ = eax >> 8; sf = (h_>>7)&1; zf = (h_>>6)&1; pf = (h_>>2)&1; cf = h_&1; }")
        } else if m == "leave" {
            emit("esp = ebp; ebp = rd32(esp); esp += 4;")
        } else if m == "std" {
            emit("df = 1;")
        } else if m == "cld" {
            emit("df = 0;")
        } else if ["movsd", "stosd", "stosb", "stosw", "movsb", "movsw"].contains(m) && fixedStr(x.op_str, 160).contains("es:[edi]") {
            try stringOp(m, prefix: prefix)
        } else if m == "jmp" {
            try liftJmp(ops)
        } else if m.hasPrefix("j"), m.count > 1, let c = CC[String(m.dropFirst())] {
            let t = UInt64(bitPattern: ops[0].imm) & 0xffffffff
            emit("if (\(c)) \(try goto(UInt32(truncatingIfNeeded: t)))")
        } else if m == "jecxz" {
            let t = UInt64(bitPattern: ops[0].imm) & 0xffffffff
            emit("if (ecx == 0) \(try goto(UInt32(truncatingIfNeeded: t)))")
        } else if m == "call" {
            try liftCall(ops)
        } else if m == "ret" {
            let n = ops.isEmpty ? 0 : UInt32(truncatingIfNeeded: ops[0].imm)
            emit("esp += \(4 + n);")
            syncOut()
            emit("return;")
        } else if ["int3", "ud2", "hlt", "int"].contains(m) {
            emit("guest_unimpl(c, \(hex(UInt64(x.address)))u, \"\(m)\");")
        } else if ["bt", "bts", "btr", "btc"].contains(m) {  // lift spike primitive: bit test/set/reset/complement, CF = selected bit
            let idx = ops.count > 1 ? try rd(ops[1], size: 1) : "0"
            if ops[0].type == X86_OP_MEM {
                let ea = try addr(ops[0].mem)
                emit("{ int32_t bi_ = (int32_t)(\(idx)); uint32_t ba_ = (\(ea)) + (uint32_t)(bi_ >> 3); unsigned bb_ = (unsigned)bi_ & 7; uint8_t old_ = rd8(ba_); cf = (old_ >> bb_) & 1;")
                if m == "bts" { emit("wr8(ba_, (uint8_t)(old_ | (1u << bb_))); }") }
                else if m == "btr" { emit("wr8(ba_, (uint8_t)(old_ & ~(1u << bb_))); }") }
                else if m == "btc" { emit("wr8(ba_, (uint8_t)(old_ ^ (1u << bb_))); }") }
                else { emit("}") }
            } else {
                let sz = Int(ops[0].size)
                emit("{ \(UT(sz)) a_ = \(try rd(ops[0])); unsigned bit_ = (unsigned)(\(idx)) & \(8 * sz - 1); cf = (a_ >> bit_) & 1;")
                if m == "bt" { emit("}") }
                else {
                    let expr = m == "bts" ? "(a_ | (\(UT(sz)))(1u << bit_))" : m == "btr" ? "(a_ & ~(\(UT(sz)))(1u << bit_))" : "(a_ ^ (\(UT(sz)))(1u << bit_))"
                    emit("\(UT(sz)) r_ = \(expr);")
                    try wr(ops[0], "r_")
                    emit("}")
                }
            }
        } else if m.hasPrefix("f") && m != "fs" {
            try liftX87(m, ops)
        } else {
            try liftSse(m, ops)
        }
    }

    func liftLocked(_ m: String, _ ops: [cs_x86_op]) throws {
        let mem = ops[0].type == X86_OP_MEM ? ops[0] : ops[1]
        let sz = Int(mem.size)
        let a = try addr(mem.mem)
        let n = 8 * sz
        if m == "xchg" {
            let reg = mem.type == X86_OP_MEM ? ops[1] : ops[0]
            try wr(reg, "lk_xchg\(n)(\(a), \(try rd(reg)))")
        } else if m == "xadd" {
            emit("{ \(UT(sz)) b_ = \(try rd(ops[1])), a_ = lk_add\(n)(\(a), b_), r_ = a_ + b_;")
            flagsAdd("a_", "b_", "r_", sz)
            try wr(ops[1], "a_")
            emit("}")
        } else if m == "cmpxchg" {
            emit("{ \(UT(sz)) a_ = (\(UT(sz)))eax, b_ = lk_cas\(n)(\(a), a_, \(try rd(ops[1]))), r_ = a_ - b_;")
            flagsSub("a_", "b_", "r_", sz)
            emit("if (!zf) {")
            try wrRegNamed([4: "eax", 2: "ax", 1: "al"][sz] ?? "eax", sz, "b_")
            emit("} }")
        } else if m == "cmpxchg8b" {
            emit("{ uint64_t e_ = ((uint64_t)edx << 32) | eax, m_ = lk_cas64(\(a), e_, ((uint64_t)ecx << 32) | ebx);" +
                 " zf = m_ == e_; eax = (uint32_t)m_; edx = (uint32_t)(m_ >> 32); }")
        } else if ["add", "sub", "inc", "dec", "and", "or", "xor"].contains(m) {
            let b = ["inc", "dec"].contains(m) ? "1" : try rd(ops[1], size: sz)
            let fn = ["inc": "add", "dec": "sub"][m] ?? m
            let op = ["add": "+", "sub": "-", "and": "&", "or": "|", "xor": "^"][fn]!
            emit("{ \(UT(sz)) b_ = \(b), a_ = lk_\(fn)\(n)(\(a), b_), r_ = a_ \(op) b_; uint8_t scf_ = cf;")
            if ["and", "or", "xor"].contains(fn) {
                flagsLogic("r_", sz)
            } else if fn == "add" {
                flagsAdd("a_", "b_", "r_", sz)
            } else {
                flagsSub("a_", "b_", "r_", sz)
            }
            if ["inc", "dec"].contains(m) { emit("cf = scf_;") }
            emit("}")
        } else if m == "bts" || m == "btr" {
            guard let bit = ops.first(where: { $0.type != X86_OP_MEM }) else { try uns("lock \(m)") }
            emit("{ unsigned idx_ = (\(try rd(bit))) & \(n - 1); \(UT(sz)) old_, new_;")
            emit("do { old_ = rd\(n)(\(a)); new_ = old_ \(m == "bts" ? "|" : "& ~")(1u << idx_); } while (lk_cas\(n)(\(a), old_, new_) != old_);")
            emit("cf = (old_ >> idx_) & 1; }")
        } else {
            try uns("lock \(m)")
        }
    }

    func stringOp(_ m: String, prefix: String) throws {
        let sz = ["b": 1, "w": 2, "d": 4][String(m.last!)]!
        let step = "df ? -\(sz) : \(sz)"  // lift spike: DF-aware (std/cld); ABI leaves DF=0 across calls
        let body = m.hasPrefix("movs")
            ? "\(WR(sz))(edi, \(RD(sz))(esi)); esi += \(step); edi += \(step);"
            : "\(WR(sz))(edi, (\(UT(sz)))eax); edi += \(step);"
        if prefix == "rep" {
            emit("while (ecx) { \(body) ecx--; }")
        } else if !prefix.isEmpty {
            try uns("\(prefix) \(m)")
        } else {
            emit(body)
        }
    }

    func liftJmp(_ ops: [cs_x86_op]) throws {
        let op = ops[0]
        if op.type == X86_OP_IMM {
            let t = UInt64(bitPattern: op.imm) & 0xffffffff
            let ta = UInt32(truncatingIfNeeded: t)
            if p.isFunc(ta) && ta != start {
                callDirect(ta, retAddr: 0, tail: true)
            } else {
                emit(try goto(ta))
            }
        } else if p.jumpTables[curAddr] != nil {
            let tgts = p.jumpTables[curAddr]!.targets
            let idx = regName(op.mem.index)
            emit("switch (\(idx)) {")
            for (k, t) in tgts.enumerated() { emit("case \(k): \(try goto(t))") }
            emit("default: guest_unimpl(c, \(hex(UInt64(cur.address)))u, \"switch index\"); return; }")
        } else {
            _ = noteImport(op)
            callIndirect(try rd(op, size: 4), retAddr: 0, tail: true)
        }
    }

    func liftCall(_ ops: [cs_x86_op]) throws {
        let op = ops[0]
        let ret = curAddr + curSize
        if op.type == X86_OP_IMM {
            callDirect(UInt32(truncatingIfNeeded: op.imm), retAddr: ret)
        } else {
            let key = noteImport(op)
            callIndirect(try rd(op, size: 4), retAddr: ret, key: key)
        }
    }

    func stIndex(_ o: cs_x86_op) throws -> Int {
        let n = regName(o.reg)
        guard n.hasPrefix("st("), n.hasSuffix(")"), let d = Int(n.dropFirst(3).dropLast()) else {
            try uns("x87 reg \(n)")
        }
        return d
    }

    func fmem(_ o: cs_x86_op) throws -> String {
        let a = try addr(o.mem)
        if o.size == 10 { return "rdf80(\(a))" }  // cont78: x87 m80 load (fld/fadd/... m80)
        return o.size == 4 ? "(double)rdf32(\(a))" : "rdf64(\(a))"
    }
    func fimem(_ o: cs_x86_op) throws -> String {
        let a = try addr(o.mem)
        switch o.size {
        case 2: return "(double)(int16_t)rd16(\(a))"
        case 4: return "(double)(int32_t)rd32(\(a))"
        default: return "(double)(int64_t)rd64(\(a))"
        }
    }

    func liftX87(_ m: String, _ ops: [cs_x86_op]) throws {
        let isst: (cs_x86_op) -> Bool = { $0.type == X86_OP_REG }
        let arith = ["add": "a_ + b_", "sub": "a_ - b_", "subr": "b_ - a_",
                     "mul": "a_ * b_", "div": "a_ / b_", "divr": "b_ / a_"]
        if m == "fld" || m == "fild" {
            if isst(ops[0]) {
                emit("st_push(c, ST(\(try stIndex(ops[0]))));")
            } else {
                emit("st_push(c, \(m == "fld" ? try fmem(ops[0]) : try fimem(ops[0])));")  // cont78: fld m80 via rdf80 in fmem
            }
        } else if m == "fldz" || m == "fld1" {
            emit("st_push(c, \(m == "fldz" ? "0.0" : "1.0"));")
        } else if m == "fst" || m == "fstp" {
            if isst(ops[0]) {
                emit("ST(\(try stIndex(ops[0]))) = ST(0);")
            } else if ops[0].size == 4 {
                emit("wrf32(\(try addr(ops[0].mem)), (float)ST(0));")
            } else if ops[0].size == 8 {
                emit("wrf64(\(try addr(ops[0].mem)), ST(0));")
            } else if ops[0].size == 10 {
                emit("wrf80(\(try addr(ops[0].mem)), ST(0));")  // cont78: fstp/fst m80 spill (trap site 0x185ed640)
            } else {
                try uns("fstp store size \(ops[0].size)")
            }
            if m == "fstp" { emit("st_pop(c);") }
        } else if m == "fist" || m == "fistp" || m == "fisttp" {
            let sz = Int(ops[0].size)
            let v = m == "fisttp" ? "__builtin_trunc(ST(0))" : "fpu_round(c, ST(0))"
            emit("\(WR(sz))(\(try addr(ops[0].mem)), (\(UT(sz)))fist64(\(v), \(sz * 8)));")
            if m != "fist" { emit("st_pop(c);") }
        } else if ["fadd", "fsub", "fsubr", "fmul", "fdiv", "fdivr"].contains(rstripP(m)) ||
                      ["fiadd", "fisub", "fisubr", "fimul", "fidiv", "fidivr"].contains(m) {
            let pop = (m.hasSuffix("p") && !["fsubr", "fdivr"].contains(m)) ||
                      ["faddp", "fsubp", "fsubrp", "fmulp", "fdivp", "fdivrp"].contains(m)
            var base = m.hasPrefix("fi") ? String(m.dropFirst(2)) : String(m.dropFirst())
            if pop { base = String(base.dropLast()) }
            guard let expr = arith[base] else { try uns(m) }
            if ops.count == 1 && !isst(ops[0]) {
                let src = m.hasPrefix("fi") ? try fimem(ops[0]) : try fmem(ops[0])
                emit("{ double a_ = ST(0), b_ = \(src); ST(0) = \(expr); }")
            } else {
                var d = 0, s2 = 0
                if ops.count == 1 {
                    if pop { d = try stIndex(ops[0]); s2 = 0 } else { d = 0; s2 = try stIndex(ops[0]) }
                } else if !ops.isEmpty {
                    d = try stIndex(ops[0]); s2 = try stIndex(ops[1])
                } else { d = 1; s2 = 0 }
                emit("{ double a_ = ST(\(d)), b_ = ST(\(s2)); ST(\(d)) = \(expr); }")
                if pop { emit("st_pop(c);") }
            }
        } else if m == "fchs" || m == "fabs" || m == "fsqrt" {
            let f = ["fchs": "-ST(0)", "fabs": "__builtin_fabs(ST(0))", "fsqrt": "__builtin_sqrt(ST(0))"][m]!
            emit("ST(0) = \(f);")
        } else if m == "frndint" {  // cont78: same-function sibling of the fstp-m80 trap site; rounds per guest CW RC bits (fpu_round)
            emit("ST(0) = fpu_round(c, ST(0));")
        } else if m == "fxsave" {  // lift spike #33 (M1, function-scoped): see fxsave_store in cpu.h; fxrstor intentionally unimplemented
            emit("fxsave_store(c, \(try addr(ops[0].mem)));")
        } else if m == "fpatan" {  // lift spike #25: ST(1) = atan2(ST(1), ST(0)), pop once
            emit("{ double y_ = ST(1), x_ = ST(0); st_pop(c); ST(0) = atan2(y_, x_); }")
        } else if m == "fxch" {
            let k = ops.isEmpty ? 1 : try stIndex(ops[ops.count - 1])
            emit("{ double t_ = ST(0); ST(0) = ST(\(k)); ST(\(k)) = t_; }")
        } else if ["fcomi", "fucomi", "fcomip", "fucomip"].contains(m) {
            let k = try stIndex(ops.count > 1 ? ops[1] : ops[0])
            emit("{ double a_ = ST(0), b_ = ST(\(k)); int un_ = a_ != a_ || b_ != b_; zf = un_ || a_ == b_; pf = un_; cf = un_ || a_ < b_; of = sf = 0; }")
            if m.hasSuffix("p") { emit("st_pop(c);") }
        } else if ["fcom", "fcomp", "fcompp", "fucom", "fucomp", "fucompp", "ficom", "ficomp"].contains(m) {
            let src: String
            if !ops.isEmpty && !isst(ops[ops.count - 1]) {
                src = m.hasPrefix("fi") ? try fimem(ops[0]) : try fmem(ops[0])
            } else {
                src = "ST(\(ops.isEmpty ? 1 : try stIndex(ops[ops.count - 1])))"
            }
            emit("c->fpu_sw = fcom_bits(ST(0), \(src));")
            let pops = m.hasSuffix("pp") ? 2 : (m.hasSuffix("p") ? 1 : 0)
            emit(Array(repeating: "st_pop(c);", count: pops).joined())
        } else if m == "fnstsw" {
            try wr(ops[0], "(uint16_t)(c->fpu_sw | ((c->st_top & 7) << 11))", size: 2)
        } else if m == "fnstcw" {
            emit("wr16(\(try addr(ops[0].mem)), c->fpu_cw);")
        } else if m == "fldcw" {
            emit("c->fpu_cw = rd16(\(try addr(ops[0].mem)));")
        } else if m.hasPrefix("fcmov") {
            let cc = ["fcmovb": "cf", "fcmovnb": "!cf", "fcmove": "zf", "fcmovne": "!zf", "fcmovbe": "(cf|zf)",
                      "fcmovnbe": "!(cf|zf)", "fcmovu": "pf", "fcmovnu": "!pf"][m]!
            emit("if (\(cc)) ST(0) = ST(\(try stIndex(ops[1])));")
        } else {
            try uns(m)
        }
    }
}

extension FnLifter {
    func liftSse(_ m: String, _ ops: [cs_x86_op]) throws {
        func X(_ o: cs_x86_op) throws -> String { try xmm(o) }
        let isx: (cs_x86_op) -> Bool = { o in
            guard o.type == X86_OP_REG else { return false }
            return self.regName(o.reg).hasPrefix("xmm")
        }
        func src32f(_ o: cs_x86_op) throws -> String {
            isx(o) ? try X(o) + ".f32[0]" : "rdf32(\(try addr(o.mem)))"
        }
        func src64f(_ o: cs_x86_op) throws -> String {
            isx(o) ? try X(o) + ".f64[0]" : "rdf64(\(try addr(o.mem)))"
        }
        func src128(_ o: cs_x86_op) throws -> String {
            isx(o) ? try X(o) : "(*(Xmm *)P(\(try addr(o.mem))))"
        }
        func lanes(_ n: Int, _ f: String, _ expr: String) throws {
            emit("{ Xmm a_ = \(try X(ops[0])), b_ = \(try src128(ops[1]));" +
                 " for (int k_ = 0; k_ < \(n); k_++) \(try X(ops[0])).\(f)[k_] = \(expr); }")
        }
        func shiftCount(_ o: cs_x86_op) throws -> String {
            if o.type == X86_OP_IMM { return "\(UInt64(bitPattern: o.imm) & 0xff)ull" }
            return isx(o) ? try X(o) + ".u64[0]" : "rd64(\(try addr(o.mem)))"
        }
        let cmpPred = ["eq": "a_ == b_", "lt": "a_ < b_", "le": "a_ <= b_", "unord": "(a_ != a_ || b_ != b_)",
                       "neq": "!(a_ == b_)", "nlt": "!(a_ < b_)", "nle": "!(a_ <= b_)", "ord": "!(a_ != a_ || b_ != b_)"]
        let cmpMatch = reFirst2(CMP_RE, m)
        if let (g1, g2) = cmpMatch {
            let pred = cmpPred[g1]
            let ss = g2 == "ss"
            if pred != nil {
                let a = try X(ops[0]) + (ss ? ".f32[0]" : ".f64[0]")
                let b = try ss ? src32f(ops[1]) : src64f(ops[1])
                let d = try X(ops[0]) + (ss ? ".u32[0]" : ".u64[0]")
                emit("{ __typeof__(\(a)) a_ = \(a), b_ = \(b); \(d) = (\(pred!)) ? ~(__typeof__(\(d)))0 : 0; }")
                return
            }
        }
        if m.hasPrefix("cmp") && (m.hasSuffix("ps") || m.hasSuffix("pd")) {  // lift spike: packed compares (all-ones lane masks)
            let predName = String(m.dropFirst(3).dropLast(2))
            if let pred = cmpPred[predName] {
                let ps = m.hasSuffix("ps")
                let f = ps ? "f32" : "f64"
                let lanePred = pred.replacingOccurrences(of: "a_", with: "a_.\(f)[k_]")
                    .replacingOccurrences(of: "b_", with: "b_.\(f)[k_]")
                let mask = ps ? "0xffffffffu" : "~0ull"
                try lanes(ps ? 4 : 2, ps ? "u32" : "u64", "(\(lanePred)) ? \(mask) : 0")
                return
            }
        }
        // Cont34: AVX-512 opmask moves/logic (kmovb/w/d/q, kand/kor/kxor/
        // kandn/knot, kortest/ktest flags, kshiftl/r). Width = mnemonic suffix;
        // values masked to width. No such logic forms occur in the FMOD insn
        // inventories (only kmovb), but they are cheap and probe-verified.
        func kBase(_ mm: String) -> String? {
            for b in ["kortest", "kshiftl", "kshiftr", "kandn", "ktest", "kand", "kor", "kxor", "knot"] {
                if mm.hasPrefix(b) && mm.count == b.count + 1 { return b }
            }
            return nil
        }
        if m.hasPrefix("kmov") {
            let bytes = try kWidthBytes(m)
            let mask = kMask64(bytes)
            if isKReg(ops[0]) {
                let v: String
                if isKReg(ops[1]) { v = "(\(try kVal(ops[1]))) & \(mask)" }
                else { v = "(uint64_t)(\(try rd(ops[1], size: bytes)))" }
                emit("\(try kVal(ops[0])) = \(v);")
            } else {
                guard isKReg(ops[1]) else { try uns("kmov src") }
                let v = "(\(UT(bytes)))(\(try kVal(ops[1])))"
                let dsz = ops[0].type == X86_OP_MEM ? bytes : Int(ops[0].size)
                try wr(ops[0], v, size: dsz)
            }
            return
        }
        if let kb = kBase(m) {
            let bytes = try kWidthBytes(m)
            let mask = kMask64(bytes)
            if ["kand", "kandn", "kor", "kxor"].contains(kb) {
                guard ops.count == 3, isKReg(ops[0]), isKReg(ops[1]), isKReg(ops[2]) else { try uns("\(m) operands") }
                let a1 = try kVal(ops[1]), b2 = try kVal(ops[2])
                let expr: String
                switch kb {
                case "kand": expr = "(\(a1) & \(b2))"
                case "kandn": expr = "(~\(a1) & \(b2))"  // cont35 Terra-S3: KANDN dst,src1,src2 = ~src1 & src2 (clang-scalarization verified)
                case "kor": expr = "(\(a1) | \(b2))"
                default: expr = "(\(a1) ^ \(b2))"
                }
                emit("\(try kVal(ops[0])) = \(expr) & \(mask);")
            } else if kb == "knot" {
                guard ops.count == 2, isKReg(ops[0]), isKReg(ops[1]) else { try uns("\(m) operands") }
                emit("\(try kVal(ops[0])) = ~\(try kVal(ops[1])) & \(mask);")
            } else if kb == "kortest" || kb == "ktest" {
                guard ops.count == 2, isKReg(ops[0]), isKReg(ops[1]) else { try uns("\(m) operands") }
                // Cont37 Terra-S3 exact flags (felixcloutier/SDM): KTEST is the
                // subset test CF=1 iff (src2 & ~src1)==0 with ZF INDEPENDENT
                // (ZF=1 iff (src1&src2)==0; cont36's ZF=NOT CF superseded).
                // KORTEST CF=1 iff (src1|src2)==all-ones(width), ZF iff ==0.
                // OF/SF/PF cleared. Semantics live in cpu.h helpers (unit-tested).
                let fn = kb == "ktest" ? "ktest_flags" : "kortest_flags"
                emit("{ uint32_t cf_, zf_; \(fn)(\(try kVal(ops[0])), \(try kVal(ops[1])), \(mask), &cf_, &zf_); cf = cf_; zf = zf_; of = 0; sf = 0; pf = 0; }")
            } else {
                guard ops.count == 3, isKReg(ops[0]), isKReg(ops[1]), ops[2].type == X86_OP_IMM else { try uns("\(m) operands") }
                let n = UInt64(bitPattern: ops[2].imm) & 0xff
                let bits = UInt64(bytes * 8)
                let shiftOp = kb == "kshiftl" ? "<<" : ">>"
                emit("\(try kVal(ops[0])) = (\(n) >= \(bits) ? 0ull : ((\(try kVal(ops[1])) & \(mask)) \(shiftOp) \(n))) & \(mask);")
            }
            return
        }
        let packedInt: [String: (Int, String, String)] = [
            "paddb": (16, "b", "a_.b[k_] + b_.b[k_]"),
            "paddw": (8, "u16", "a_.u16[k_] + b_.u16[k_]"),
            "paddd": (4, "u32", "a_.u32[k_] + b_.u32[k_]"),
            "paddq": (2, "u64", "a_.u64[k_] + b_.u64[k_]"),
            "psubw": (8, "u16", "a_.u16[k_] - b_.u16[k_]"),
            "psubd": (4, "u32", "a_.u32[k_] - b_.u32[k_]"),
            "psubq": (2, "u64", "a_.u64[k_] - b_.u64[k_]"),
            "pcmpgtd": (4, "u32", "a_.i32[k_] > b_.i32[k_] ? 0xffffffffu : 0"),
            "pcmpeqd": (4, "u32", "a_.u32[k_] == b_.u32[k_] ? 0xffffffffu : 0"),  // lift spike #34 cont.
            "pcmpeqw": (8, "u16", "a_.u16[k_] == b_.u16[k_] ? 0xffffu : 0"),
            "pcmpeqb": (16, "b", "a_.b[k_] == b_.b[k_] ? 0xffu : 0"),
            "pcmpgtw": (8, "i16", "a_.i16[k_] > b_.i16[k_] ? 0xffffu : 0"),
            "pcmpgtb": (16, "i8", "a_.i8[k_] > b_.i8[k_] ? 0xffu : 0"),
            "pabsd": (4, "u32", "b_.i32[k_] < 0 ? -b_.u32[k_] : b_.u32[k_]"),
            "pmulhw": (8, "u16", "(uint16_t)(((int32_t)a_.i16[k_] * b_.i16[k_]) >> 16)"),
            "pmulld": (4, "u32", "a_.u32[k_] * b_.u32[k_]"),  // lift spike
            "pmuludq": (2, "u64", "(uint64_t)a_.u32[2 * k_] * b_.u32[2 * k_]"),  // lift spike
            "pmaddwd": (4, "u32", "(uint32_t)((int32_t)a_.i16[2*k_] * b_.i16[2*k_]) + (uint32_t)((int32_t)a_.i16[2*k_+1] * b_.i16[2*k_+1])"),
            "psubb": (16, "b", "a_.b[k_] - b_.b[k_]"),  // lift spike #34: packed-int completion (bank-parse path)
            "pmaxsw": (8, "i16", "a_.i16[k_] > b_.i16[k_] ? a_.i16[k_] : b_.i16[k_]"),
            "pminsw": (8, "i16", "a_.i16[k_] < b_.i16[k_] ? a_.i16[k_] : b_.i16[k_]"),
            "pmaxub": (16, "b", "a_.b[k_] > b_.b[k_] ? a_.b[k_] : b_.b[k_]"),
            "pminub": (16, "b", "a_.b[k_] < b_.b[k_] ? a_.b[k_] : b_.b[k_]"),
            "packsswb": (16, "i8", "sat8(k_ < 8 ? a_.i16[k_] : b_.i16[k_ - 8])"),
            "pmulhuw": (8, "u16", "(uint16_t)(((uint32_t)a_.u16[k_] * b_.u16[k_]) >> 16)"),
            "pavgw": (8, "u16", "(a_.u16[k_] + b_.u16[k_] + 1) >> 1"),
            "pavgb": (16, "b", "(a_.b[k_] + b_.b[k_] + 1) >> 1"),
            "punpcklbw": (16, "b", "k_ & 1 ? b_.b[k_ / 2] : a_.b[k_ / 2]"),
            "punpckhbw": (16, "b", "k_ & 1 ? b_.b[8 + k_ / 2] : a_.b[8 + k_ / 2]"),
            "punpcklwd": (8, "u16", "k_ & 1 ? b_.u16[k_ / 2] : a_.u16[k_ / 2]"),
            "punpckhwd": (8, "u16", "k_ & 1 ? b_.u16[4 + k_ / 2] : a_.u16[4 + k_ / 2]"),
            "punpckldq": (4, "u32", "k_ & 1 ? b_.u32[k_ / 2] : a_.u32[k_ / 2]"),
            "punpckhdq": (4, "u32", "k_ & 1 ? b_.u32[2 + k_ / 2] : a_.u32[2 + k_ / 2]"),
            "packssdw": (8, "i16", "sat16(k_ < 4 ? a_.i32[k_] : b_.i32[k_ - 4])"),
            "packuswb": (16, "b", "usat8(k_ < 8 ? a_.i16[k_] : b_.i16[k_ - 8])"),
        ]
        let shifts: [String: (Int, String, String, Int)] = [
            "psllw": (8, "u16", "<<", 16), "psrlw": (8, "u16", ">>", 16), "psraw": (8, "i16", ">>", 16),
            "psrad": (4, "i32", ">>", 32), "psllq": (2, "u64", "<<", 64), "psrlq": (2, "u64", ">>", 64),
            "pslld": (4, "u32", "<<", 32), "psrld": (4, "u32", ">>", 32),  // lift spike
        ]
        if let v = packedInt[m] { try lanes(v.0, v.1, v.2); return }
        if let v = shifts[m] {
            let n = v.0, f = v.1, o = v.2, bits = v.3
            let val = f.hasPrefix("i")
                ? try X(ops[0]) + ".\(f)[k_] >> (n_ > \(bits - 1) ? \(bits - 1) : n_)"
                : "n_ > \(bits - 1) ? 0 : \(try X(ops[0])).\(f)[k_] \(o) n_"
            emit("{ uint64_t n_ = \(try shiftCount(ops[1])); for (int k_ = 0; k_ < \(n); k_++) \(try X(ops[0])).\(f)[k_] = \(val); }")
            return
        }
        if ["vcvttps2qq", "vcvttps2uqq", "vcvttpd2qq", "vcvttpd2uqq"].contains(m) {  // cont34: EVEX truncating float->i64/u64, xmm dest (2 lanes); masked forms merge or zero per EVEX.{z}
            if Int(ops[0].size) != 16 { try uns("ymm/zmm EVEX dest not modeled") }
            if curOp.contains("sae") || curOp.contains("1to") { try uns("EVEX SAE/broadcast form") }
            var maskOp: cs_x86_op? = nil
            var srcOp = ops[1]
            if ops.count == 3 { maskOp = ops[1]; srcOp = ops[2] }
            else if ops.count != 2 { try uns("vcvtqq operands") }
            let unsignedCvt = m.contains("2uqq")
            let fromPD = m.contains("pd2")
            let zeroing = maskOp?.avx_zero_opmask ?? false
            let dst = try X(ops[0])
            emit("{ Xmm s_ = {0}, d_ = \(zeroing || maskOp == nil ? "{0}" : dst);")
            // Cont35 Terra-S3: masked-off memory lanes must NOT be dereferenced.
            // Register sources snapshot freely; memory sources load per-lane
            // inside the mask guard (address arithmetic alone is safe).
            func convExpr(_ srcLane: String) -> String {
                if unsignedCvt { return fromPD ? "cvt_d_u_mx((double)(\(srcLane)), &c->mxcsr, 1, 1)" : "cvt_f32_u_mx(\(srcLane), &c->mxcsr, 1, 1)" }
                return fromPD ? "cvt_f64_i64_mx(\(srcLane), &c->mxcsr, 1)" : "cvt_f32_i64_mx(\(srcLane), &c->mxcsr, 1)"
            }
            if isx(srcOp) {
                emit("s_ = \(try src128(srcOp));")
                for lane in 0..<2 {
                    let srcLane = fromPD ? "s_.f64[\(lane)]" : "s_.f32[\(lane)]"
                    let conv = convExpr(srcLane)
                    if let mo = maskOp {
                        emit("if ((c->k[\(try kIndex(mo))] >> \(lane)) & 1) d_.u64[\(lane)] = \(conv);")
                    } else {
                        emit("d_.u64[\(lane)] = \(conv);")
                    }
                }
            } else {
                let a = try addr(srcOp.mem)
                for lane in 0..<2 {
                    let load: String
                    if fromPD {
                        load = lane == 0 ? "rdf64(\(a))" : "rdf64((\(a)) + 8)"
                    } else {
                        load = lane == 0 ? "f32_from_bits(rd32(\(a)))" : "f32_from_bits(rd32((\(a)) + 4))"
                    }
                    let conv = convExpr(load)
                    if let mo = maskOp {
                        emit("if ((c->k[\(try kIndex(mo))] >> \(lane)) & 1) d_.u64[\(lane)] = \(conv);")
                    } else {
                        emit("d_.u64[\(lane)] = \(conv);")
                    }
                }
            }
            emit("\(dst) = d_; }")
        } else if m == "vcvtuqq2pd" {  // lift spike #37: 128-bit unsigned qword -> double lanes, RC-honoring helper
            if ops.count != 2 || ops.contains(where: { $0.avx_zero_opmask }) { try uns("masked/extra-operand EVEX form (A6 guard)") }
            emit("{ Xmm s_ = \(try src128(ops[1]));")
            for k in 0..<2 { emit("\(try X(ops[0])).f64[\(k)] = cvt_u64_f64_mx(s_.u64[\(k)], &c->mxcsr);") }
            emit("}")
        } else if m == "vcvtqq2pd" {  // lift spike #32 (Terra-2 fence): 128-bit signed qword -> double lanes, RC-honoring helper
            if ops.count != 2 || ops.contains(where: { $0.avx_zero_opmask }) { try uns("masked/extra-operand EVEX form (A6 guard)") }
            emit("{ Xmm s_ = \(try src128(ops[1]));")
            for k in 0..<2 { emit("\(try X(ops[0])).f64[\(k)] = cvt_i64_f64_mx((int64_t)s_.u64[\(k)], &c->mxcsr);") }
            emit("}")
        } else if ["cvtps2dq", "cvttps2dq", "cvtpd2dq", "cvttpd2dq", "cvtps2pd", "cvtpd2ps", "cvtdq2ps", "cvtdq2pd"].contains(m) {  // lift spike: packed conversions, MXCSR-correct (Pass 63 WP7)
            let trunc = m.hasPrefix("cvtt")
            if m == "cvtps2pd" || m == "cvtdq2pd" {
                // 64-bit source only (reg low lane or m64): never a blanket src128 load
                let s0 = isx(ops[1]) ? "\(try X(ops[1])).u64[0]" : "rd64(\(try addr(ops[1].mem)))"
                emit("{ Xmm s_; s_.u64[0] = \(s0);")
                if m == "cvtps2pd" {
                    for k in 0..<2 {
                        emit("\(try X(ops[0])).f64[\(k)] = cvt_f32_f64_mx(s_.f32[\(k)], &c->mxcsr);")
                    }
                } else {
                    for k in 0..<2 { emit("\(try X(ops[0])).f64[\(k)] = (double)s_.i32[\(k)];") }
                }
                emit("}")
            } else {
                emit("{ Xmm s_ = \(try src128(ops[1]));")
                if m == "cvtps2dq" || m == "cvttps2dq" {
                    for k in 0..<4 { emit("\(try X(ops[0])).u32[\(k)] = cvt_f32_i32_mx(s_.f32[\(k)], &c->mxcsr, \(trunc ? 1 : 0));") }
                } else if m == "cvtpd2dq" || m == "cvttpd2dq" {
                    for k in 0..<2 { emit("\(try X(ops[0])).u32[\(k)] = cvt_f64_i32_mx(s_.f64[\(k)], &c->mxcsr, \(trunc ? 1 : 0));") }
                    emit("\(try X(ops[0])).u32[2] = 0; \(try X(ops[0])).u32[3] = 0;")
                } else if m == "cvtpd2ps" {
                    for k in 0..<2 { emit("\(try X(ops[0])).u32[\(k)] = cvt_f64_f32_mx(s_.f64[\(k)], &c->mxcsr);") }
                    emit("\(try X(ops[0])).u64[1] = 0;")
                } else if m == "cvtdq2ps" {
                    for k in 0..<4 { emit("\(try X(ops[0])).u32[\(k)] = cvt_i32_f32_mx(s_.i32[\(k)], &c->mxcsr);") }
                }
                emit("}")
            }

        } else if m == "blendvps" || m == "blendvpd" || m == "pblendvb" {  // lift spike: variable blend, control = sign bits (implicit xmm0 or explicit ops[2])
            let ctrl: String
            if ops.count > 2 { ctrl = try X(ops[2]) } else { xmmUsed.insert(0); ctrl = "x0" }
            if m == "pblendvb" {
                emit("{ Xmm s_ = \(try src128(ops[1])), c_ = \(ctrl);" +
                     " for (int k_ = 0; k_ < 16; k_++) if (c_.b[k_] < 0) \(try X(ops[0])).b[k_] = s_.b[k_]; }")
            } else {
                let ps = m == "blendvps"
                let f = ps ? "f32" : "f64"
                let uf = ps ? "u32" : "u64"
                let sh = ps ? 31 : 63
                emit("{ Xmm s_ = \(try src128(ops[1])), c_ = \(ctrl);" +
                     " for (int k_ = 0; k_ < \(ps ? 4 : 2); k_++) if ((c_.\(uf)[k_] >> \(sh)) & 1) \(try X(ops[0]) + "." + f)[k_] = s_.\(f)[k_]; }")
            }
        } else if m == "pmovmskb" || m == "pmovmskdb" || m == "pmovmskqw" {  // lift spike #34 cont.: packed sign-bit movemask to GPR
            let (n, f, sh): (Int, String, Int) = m == "pmovmskb" ? (16, "b", 7) : m == "pmovmskdb" ? (4, "u32", 31) : (2, "u64", 63)
            var expr = "0u"
            for k in 0..<n { expr = "\(expr) | (((\(try X(ops[1])).\(f)[\(k)] >> \(sh)) & 1u) << \(k))" }
            try wr(ops[0], expr)
        } else if ["movhlps", "movlhps", "movlps", "movhps"].contains(m) {  // lift spike #36 (WP7): partial-lane moves, other lane preserved
            if (m == "movhlps" || m == "movlhps") && isx(ops[1]) {
                if m == "movhlps" { emit("\(try X(ops[0])).f64[1] = \(try X(ops[1])).f64[0];") }
                else { emit("\(try X(ops[0])).f64[0] = \(try X(ops[1])).f64[1];") }
            } else if isx(ops[0]) {
                let lane = m == "movhps" ? 1 : 0
                emit("\(try X(ops[0])).f64[\(lane)] = rd64(\(try addr(ops[1].mem)));")
            } else {
                let lane = m == "movhps" ? 1 : 0
                emit("wr64(\(try addr(ops[0].mem)), \(try X(ops[1])).f64[\(lane)]);")
            }
        } else if m == "movmskps" || m == "movmskpd" {  // lift spike: sign-bit movemask
            let n = m == "movmskps" ? 4 : 2
            let f = m == "movmskps" ? "u32" : "u64"
            var expr = "0u"
            for k in 0..<n { expr = "(\(expr)) | ((\(try X(ops[1])).\(f)[\(k)] >> \(m == "movmskps" ? 31 : 63)) & 1u) << \(k)" }
            try wr(ops[0], expr)
        } else if m == "pextrw" {  // lift spike: extract word (reg or mem16 destination)
            let idx = ops.count > 2 ? try rd(ops[2], size: 1) : "0"
            let v = "(\(try X(ops[1])).u16[(\(idx)) & 7])"
            if ops[0].type == X86_OP_MEM { emit("wr16(\(try addr(ops[0].mem)), (uint16_t)\(v));") }
            else { try wr(ops[0], v, size: 2) }
        } else if m == "pinsrw" {  // lift spike: insert word from reg/mem16
            let idx = ops.count > 2 ? try rd(ops[2], size: 1) : "0"
            let sv = ops[1].type == X86_OP_MEM ? "rd16(\(try addr(ops[1].mem)))" : try rd(ops[1], size: 2)
            emit("\(try X(ops[0])).u16[(\(idx)) & 7] = (uint16_t)(\(sv));")
        } else if m == "pextrd" || m == "pextrq" || m == "vpextrd" || m == "vpextrq" {  // lift spike: extract dword/qword (reg zero-extended or mem); cont34: VEX forms reached after EVEX converts
            let idx = ops.count > 2 ? try rd(ops[2], size: 1) : "0"
            let isD = m.hasSuffix("rd")
            let lane = isD ? "(\(idx) & 3)" : "(\(idx) & 1)"
            let f = isD ? "u32" : "u64"
            let v = "(\(try X(ops[1])).\(f)[\(lane)])"
            if ops[0].type == X86_OP_MEM { emit("wr\(isD ? 32 : 64)(\(try addr(ops[0].mem)), \(v));") }
            else { try wr(ops[0], v, size: isD ? 4 : 8) }
        } else if m == "pinsrd" || m == "pinsrq" {  // lift spike: insert dword/qword
            let idx = ops.count > 2 ? try rd(ops[2], size: 1) : "0"
            let lane = m == "pinsrd" ? "(\(idx) & 3)" : "(\(idx) & 1)"
            let f = m == "pinsrd" ? "u32" : "u64"
            let sv = ops[1].type == X86_OP_MEM
                ? (m == "pinsrd" ? "rd32(\(try addr(ops[1].mem)))" : "rd64(\(try addr(ops[1].mem)))")
                : try rd(ops[1], size: m == "pinsrd" ? 4 : 8)
            emit("\(try X(ops[0])).\(f)[\(lane)] = \(sv);")
        } else if m == "palignr" {  // lift spike: SSSE3 byte align (dst:src concat, shift right imm bytes)
            let imm = UInt64(bitPattern: ops[2].imm) & 0xff
            emit("{ Xmm a_ = \(try X(ops[0])), b_ = \(try src128(ops[1]));" +
                 " for (int k_ = 0; k_ < 16; k_++) { unsigned s_ = (unsigned)k_ + \(imm)u;" +
                 " \(try X(ops[0])).b[k_] = s_ < 16 ? a_.b[s_] : s_ < 32 ? b_.b[s_ - 16] : 0; } }")
        } else if m == "pshufb" {  // lift spike: SSSE3 byte shuffle (index high bit -> zero)
            emit("{ Xmm a_ = \(try X(ops[0])), b_ = \(try src128(ops[1]));" +
                 " for (int k_ = 0; k_ < 16; k_++) \(try X(ops[0])).b[k_] = (b_.b[k_] & 0x80) ? 0 : a_.b[b_.b[k_] & 15]; }")
        } else if m == "movss" {
            if isx(ops[0]) && isx(ops[1]) {
                emit("\(try X(ops[0])).f32[0] = \(try X(ops[1])).f32[0];")
            } else if isx(ops[0]) {
                emit("\(try X(ops[0])).u64[1] = 0; \(try X(ops[0])).u32[1] = 0; \(try X(ops[0])).f32[0] = rdf32(\(try addr(ops[1].mem)));")
            } else {
                emit("wrf32(\(try addr(ops[0].mem)), \(try X(ops[1])).f32[0]);")
            }
        } else if m == "movsd" {
            if isx(ops[0]) && isx(ops[1]) {
                emit("\(try X(ops[0])).f64[0] = \(try X(ops[1])).f64[0];")
            } else if isx(ops[0]) {
                emit("\(try X(ops[0])).u64[1] = 0; \(try X(ops[0])).u64[0] = rd64(\(try addr(ops[1].mem)));")
            } else {
                emit("wr64(\(try addr(ops[0].mem)), \(try X(ops[1])).u64[0]);")
            }
        } else if ["movaps", "movups", "movdqu", "movdqa", "movapd", "movupd"].contains(m) {
            if isx(ops[0]) {
                emit("{ Xmm t_; memcpy(&t_, &\(try src128(ops[1])), 16); \(try X(ops[0])) = t_; }")
            } else {
                emit("memcpy(P(\(try addr(ops[0].mem))), &\(try X(ops[1])), 16);")
            }
        } else if m == "vpinsrd" {  // lift spike #31 (Terra fence): dst = src1 with dword lane[imm&3] = src2 (zero-extended); snapshot src1 for dst==src1 aliasing
            let lane = UInt64(bitPattern: ops[3].imm) & 3
            emit("{ Xmm a_ = \(try X(ops[1])); \(try X(ops[0])) = a_; \(try X(ops[0])).u32[\(lane)] = \(try rd(ops[2], size: 4)); }")
        } else if m == "vmovd" || m == "vmovq" {  // lift spike #29: VEX movd/movq (zero-extend into xmm low lane)
            let sz = m == "vmovd" ? 4 : 8
            let f = m == "vmovd" ? "u32" : "u64"
            if isx(ops[0]) {
                let s = isx(ops[1]) ? try X(ops[1]) + ".u64[0]" : try rd(ops[1], size: sz)
                emit("\(try X(ops[0])).u64[1] = 0; \(try X(ops[0])).\(f)[0] = (\(UT(sz)))(\(s));")
            } else {
                try wr(ops[0], try X(ops[1]) + ".u64[0]", size: sz)
            }
        } else if m == "movd" {
            if isx(ops[0]) {
                emit("\(try X(ops[0])).u64[1] = 0; \(try X(ops[0])).u64[0] = \(try rd(ops[1], size: 4));")
            } else {
                try wr(ops[0], try X(ops[1]) + ".u32[0]", size: 4)
            }
        } else if m == "movq" {
            if isx(ops[0]) {
                let s = isx(ops[1]) ? try X(ops[1]) + ".u64[0]" : "rd64(\(try addr(ops[1].mem)))"
                emit("\(try X(ops[0])).u64[0] = \(s); \(try X(ops[0])).u64[1] = 0;")
            } else {
                emit("wr64(\(try addr(ops[0].mem)), \(try X(ops[1])).u64[0]);")
            }
        } else if ["minss", "maxss", "minsd", "maxsd"].contains(m) {  // lift spike (Pass 63 WP7 + A4): MXCSR-aware helper — DAZ flush, SNaN IE, src2 wins unordered/equal incl signed zeros
            let ss = m.hasSuffix("ss")
            let a = try X(ops[0]) + (ss ? ".f32[0]" : ".f64[0]")
            let b = ss ? try src32f(ops[1]) : try src64f(ops[1])
            let fn = m == "minss" ? "mx_minss" : m == "maxss" ? "mx_maxss" : m == "minsd" ? "mx_minsd" : "mx_maxsd"
            emit("\(a) = \(fn)(\(a), \(b), &c->mxcsr);")
        } else if ["sqrtss", "sqrtsd"].contains(m) {  // lift spike + A4: MXCSR-aware helper — DAZ/FTZ, SNaN IE, indefinite QNaN on negative
            let ss = m.hasSuffix("ss")
            let b = ss ? try src32f(ops[1]) : try src64f(ops[1])
            let a = try X(ops[0]) + (ss ? ".f32[0]" : ".f64[0]")
            emit("\(a) = \(ss ? "mx_sqrtss" : "mx_sqrtsd")(\(b), &c->mxcsr);")
        } else if ["sqrtps", "sqrtpd"].contains(m) {  // lift spike + A4: packed MXCSR-aware sqrt per lane
            let ps = m.hasSuffix("ps")
            let n = ps ? 4 : 2
            let f = ps ? "f32" : "f64"
            emit("{ Xmm s_ = \(try src128(ops[1])); for (int k_ = 0; k_ < \(n); k_++) { \(try X(ops[0]) + "." + f)[k_] = \(ps ? "mx_sqrtss" : "mx_sqrtsd")(s_.\(f)[k_], &c->mxcsr); } }")
        } else if ["addss", "subss", "mulss", "divss"].contains(m) {
            let o = ["add": "+", "sub": "-", "mul": "*", "div": "/"][String(m.prefix(3))]!
            emit("\(try X(ops[0])).f32[0] = \(try X(ops[0])).f32[0] \(o) \(try src32f(ops[1]));")
        } else if ["addsd", "subsd", "mulsd", "divsd"].contains(m) {
            let o = ["add": "+", "sub": "-", "mul": "*", "div": "/"][String(m.prefix(3))]!
            emit("\(try X(ops[0])).f64[0] = \(try X(ops[0])).f64[0] \(o) \(try src64f(ops[1]));")
        } else if ["addps", "addpd", "subps", "subpd", "mulps", "mulpd", "divps", "divpd", "minps", "minpd", "maxps", "maxpd"].contains(m) {  // lift spike: packed FP arith (NaN -> src2 for min/max)
            let n = m.hasSuffix("ps") ? 4 : 2
            let f = n == 4 ? "f32" : "f64"
            let expr: String
            if m.hasPrefix("min") { expr = "a_.\(f)[k_] < b_.\(f)[k_] ? a_.\(f)[k_] : b_.\(f)[k_]" }
            else if m.hasPrefix("max") { expr = "a_.\(f)[k_] > b_.\(f)[k_] ? a_.\(f)[k_] : b_.\(f)[k_]" }
            else {
                let o = ["add": "+", "sub": "-", "mul": "*", "div": "/"][String(m.prefix(3))]!
                expr = "a_.\(f)[k_] \(o) b_.\(f)[k_]"
            }
            try lanes(n, f, expr)
        } else if ["mulps", "subps", "mulpd", "subpd", "maxps"].contains(m) {
            let n = m.hasSuffix("ps") ? 4 : 2
            let f = n == 4 ? "f32" : "f64"
            emit("{ Xmm s_ = \(try src128(ops[1]));")
            for k in 0..<n {
                let d = try X(ops[0]) + ".\(f)[\(k)]"
                if m.hasPrefix("max") {
                    emit("\(d) = \(d) > s_.\(f)[\(k)] ? \(d) : s_.\(f)[\(k)];")
                } else {
                    emit("\(d) = \(d) \(m.hasPrefix("mul") ? "*" : "-") s_.\(f)[\(k)];")
                }
            }
            emit("}")
        } else if ["xorps", "xorpd", "andps", "andpd", "andnps", "andnpd", "orps", "orpd", "pxor", "pand", "por", "pandn"].contains(m) {  // lift spike: +andps/andnps/andnpd/orpd
            let o = ["xorps": "^", "xorpd": "^", "pxor": "^", "andps": "&", "andpd": "&", "andnps": "&", "andnpd": "&", "pand": "&", "pandn": "&",
                     "orps": "|", "orpd": "|", "por": "|"][m]!
            if isx(ops[1]) && ops[0].reg == ops[1].reg && o == "^" {
                emit("\(try X(ops[0])).u64[0] = 0; \(try X(ops[0])).u64[1] = 0;")
            } else {
                emit("{ Xmm s_ = \(try src128(ops[1]));")
                for k in 0..<2 {
                    let d = try X(ops[0]) + ".u64[\(k)]"
                    emit("\(d) = \(m == "pandn" || m.hasPrefix("andn") ? "~" + d : d) \(o) s_.u64[\(k)];")
                }
                emit("}")
            }
        } else if ["comiss", "ucomiss", "comisd", "ucomisd"].contains(m) {
            let a: String
            let b: String
            if m.hasSuffix("ss") { a = try X(ops[0]) + ".f32[0]"; b = try src32f(ops[1]) }
            else { a = try X(ops[0]) + ".f64[0]"; b = try src64f(ops[1]) }
            emit("{ __typeof__(\(a)) a_ = \(a), b_ = \(b); int un_ = a_ != a_ || b_ != b_;" +
                 " zf = un_ || a_ == b_; pf = un_; cf = un_ || a_ < b_; of = 0; sf = 0; }")
        } else if ["vcvttss2usi", "vcvttsd2usi", "vcvtss2usi", "vcvtsd2usi"].contains(m) {  // lift spike #35: EVEX scalar unsigned converts (no mask operands in reached forms)
            if ops.count != 2 || ops.contains(where: { $0.avx_zero_opmask }) { try uns("masked/extra-operand EVEX form (A6 guard)") }
            let trunc = m.hasPrefix("vcvtt")
            let src = m.contains("sd2usi") ? try src64f(ops[1]) : try src32f(ops[1])
            let bits64 = Int(ops[0].size) == 8 ? 1 : 0
            // Cont35 Terra-S3: ss (f32) sources flush DAZ in f32 precision first.
            let conv = m.contains("sd2usi")
                ? "cvt_d_u_mx((double)(\(src)), &c->mxcsr, \(trunc ? 1 : 0), \(bits64))"
                : "cvt_f32_u_mx(\(src), &c->mxcsr, \(trunc ? 1 : 0), \(bits64))"
            try wr(ops[0], conv, size: Int(ops[0].size))
        } else if m == "cmc" || m == "clc" || m == "stc" {  // lift spike: carry-flag ops
            emit(m == "cmc" ? "cf = !cf;" : m == "clc" ? "cf = 0;" : "cf = 1;")
        } else if m == "stmxcsr" {  // lift spike (Pass 63 WP7): guest MXCSR state
            emit("wr32(\(try addr(ops[0].mem)), c->mxcsr);")
        } else if m == "ldmxcsr" {
            emit("{ uint32_t v_ = rd32(\(try addr(ops[0].mem))); if (v_ & 0xffff0000u) guest_unimpl(c, \(hex(UInt64(curAddr)))u, \"ldmxcsr reserved bits\"); else c->mxcsr = v_; }")
        } else if m == "cvttss2si" {
            try wr(ops[0], "cvt_f32_i32_mx(\(try src32f(ops[1])), &c->mxcsr, 1)")
        } else if m == "cvttsd2si" {
            try wr(ops[0], "cvt_f64_i32_mx(\(try src64f(ops[1])), &c->mxcsr, 1)")
        } else if m == "cvtss2si" {
            try wr(ops[0], "cvt_f32_i32_mx(\(try src32f(ops[1])), &c->mxcsr, 0)")
        } else if m == "cvtsd2si" {
            try wr(ops[0], "cvt_f64_i32_mx(\(try src64f(ops[1])), &c->mxcsr, 0)")
        } else if m == "cvtss2sd" {
            let s = try src32f(ops[1])
            emit("\(try X(ops[0])).f64[0] = cvt_f32_f64_mx(\(s), &c->mxcsr);")
        } else if m == "cvtsd2ss" {
            emit("\(try X(ops[0])).u32[0] = cvt_f64_f32_mx(\(try src64f(ops[1])), &c->mxcsr);")
        } else if m == "cvtsi2ss" {
            emit("\(try X(ops[0])).u32[0] = cvt_i32_f32_mx((int32_t)(\(try rd(ops[1], size: 4))), &c->mxcsr);")
        } else if m == "cvtsi2sd" {
            emit("\(try X(ops[0])).f64[0] = (double)(int32_t)\(try rd(ops[1], size: 4));")
        } else if m == "cvtdq2ps" {
            emit("{ Xmm s_ = \(try src128(ops[1])); for (int k_ = 0; k_ < 4; k_++) \(try X(ops[0])).f32[k_] = (float)(int32_t)s_.u32[k_]; }")
        } else if m == "cvtdq2pd" {
            let s = isx(ops[1]) ? try X(ops[1]) : "(*(Xmm *)P(\(try addr(ops[1].mem))))"
            emit("{ int32_t a_ = (int32_t)\(s).u32[0], b_ = (int32_t)\(s).u32[1]; \(try X(ops[0])).f64[0] = a_; \(try X(ops[0])).f64[1] = b_; }")
        } else if m == "cvtps2pd" {
            let s = isx(ops[1]) ? try X(ops[1]) : "(*(Xmm *)P(\(try addr(ops[1].mem))))"
            emit("{ float a_ = \(s).f32[0], b_ = \(s).f32[1]; \(try X(ops[0])).f64[0] = a_; \(try X(ops[0])).f64[1] = b_; }")
        } else if m == "cvtpd2ps" {
            emit("{ Xmm s_ = \(try src128(ops[1])); \(try X(ops[0])).f32[0] = (float)s_.f64[0]; \(try X(ops[0])).f32[1] = (float)s_.f64[1]; \(try X(ops[0])).u64[1] = 0; }")
        } else if ["unpcklps", "unpcklpd", "unpckhpd", "unpckhps"].contains(m) {
            emit("{ Xmm a_ = \(try X(ops[0])), b_ = \(try src128(ops[1]));")
            if m == "unpcklps" {
                emit("\(try X(ops[0])).u32[0] = a_.u32[0]; \(try X(ops[0])).u32[1] = b_.u32[0]; \(try X(ops[0])).u32[2] = a_.u32[1]; \(try X(ops[0])).u32[3] = b_.u32[1]; }")
            } else if m == "unpckhps" {
                emit("\(try X(ops[0])).u32[0] = a_.u32[2]; \(try X(ops[0])).u32[1] = b_.u32[2]; \(try X(ops[0])).u32[2] = a_.u32[3]; \(try X(ops[0])).u32[3] = b_.u32[3]; }")
            } else if m == "unpcklpd" {
                emit("\(try X(ops[0])).u64[0] = a_.u64[0]; \(try X(ops[0])).u64[1] = b_.u64[0]; }")
            } else {
                emit("\(try X(ops[0])).u64[0] = a_.u64[1]; \(try X(ops[0])).u64[1] = b_.u64[1]; }")
            }
        } else if m == "shufps" {
            let imm = UInt64(bitPattern: ops[2].imm)
            emit("{ Xmm a_ = \(try X(ops[0])), b_ = \(try src128(ops[1]));")
            emit("\(try X(ops[0])).u32[0] = a_.u32[\(imm & 3)]; \(try X(ops[0])).u32[1] = a_.u32[\((imm >> 2) & 3)]; " +
                 "\(try X(ops[0])).u32[2] = b_.u32[\((imm >> 4) & 3)]; \(try X(ops[0])).u32[3] = b_.u32[\((imm >> 6) & 3)]; }")
        } else if m == "psrldq" {
            let n = UInt64(bitPattern: ops[1].imm)
            emit("{ Xmm a_ = \(try X(ops[0])), r_ = {0}; for (int k_ = 0; k_ + \(n) < 16; k_++) r_.b[k_] = a_.b[k_ + \(n)]; \(try X(ops[0])) = r_; }")
        } else if ["punpcklbw", "punpcklwd", "punpckldq", "punpcklqdq", "punpckhbw", "punpckhwd", "punpckhdq", "punpckhqdq"].contains(m) {
            let esz = ["bw": 1, "wd": 2, "dq": 4, "qdq": 8][String(m.dropFirst(7))]!
            emit("\(try X(ops[0])) = xmm_unpack(\(try X(ops[0])), \(try src128(ops[1])), \(esz), \(m[m.index(m.startIndex, offsetBy: 6)] == "h" ? 1 : 0));")
        } else if m == "pmovsxbd" {
            let s = isx(ops[1]) ? try X(ops[1]) + ".u32[0]" : "rd32(\(try addr(ops[1].mem)))"
            emit("{ uint32_t s_ = \(s); for (int k_ = 0; k_ < 4; k_++) \(try X(ops[0])).u32[k_] = (uint32_t)(int32_t)(int8_t)(s_ >> (8 * k_)); }")
        } else if m == "pshufd" {
            let imm = UInt64(bitPattern: ops[2].imm)
            let dst = try X(ops[0])
            var parts = "{ Xmm s_ = \(try src128(ops[1]));"
            for k in 0..<4 { parts += " \(dst).u32[\(k)] = s_.u32[\((imm >> (2 * k)) & 3)];" }
            emit(parts + " }")
        } else if m == "pslldq" {
            let n = UInt64(bitPattern: ops[1].imm)
            emit("{ Xmm a_ = \(try X(ops[0])), r_ = {0}; for (int k_ = \(n); k_ < 16; k_++) r_.b[k_] = a_.b[k_ - \(n)]; \(try X(ops[0])) = r_; }")
        } else if m == "pinsrw" {
            emit("\(try X(ops[0])).u16[\(UInt64(bitPattern: ops[2].imm) & 7)] = \(try rd(ops[1], size: 2));")
        } else if m == "movlpd" {
            if isx(ops[0]) {
                emit("\(try X(ops[0])).u64[0] = rd64(\(try addr(ops[1].mem)));")
            } else {
                emit("wr64(\(try addr(ops[0].mem)), \(try X(ops[1])).u64[0]);")
            }
        } else {
            try uns(m)
        }
    }
}

enum RegsumSummary: Equatable {
    case bottom
    case ok(preserved: Set<String>, popped: Int?)
}
let REGSUM_BOTTOM: RegsumSummary = .bottom
let SAVED_REGS: [String] = ["ebx", "esi", "edi", "ebp"]

enum RegsumOp: Equatable {
    case ret(UInt32)
    case call(String?)
    case stop
    case tail(String?)
    case push(String?)
    case pop(String)
    case mov(String, String)
    case addesp(Int)
    case lea(String, String?, Int)
    case kill(Set<String>)
    case stw(String, Int, Int)
}

struct RegsumFacts {
    var entry: UInt32
    var insns: [UInt32: (ops: [RegsumOp], succs: Set<UInt32>)]
}

let CMP_RE = try! NSRegularExpression(pattern: "^cmp(\\w+?)(ss|sd)$")
let GOTO_RE = try! NSRegularExpression(pattern: "goto L_([0-9a-f]{8});")
let LABEL_RE = try! NSRegularExpression(pattern: "^L_([0-9a-f]{8}): ;")
let XMM_WRITE_RE = try! NSRegularExpression(pattern: "\\bx([0-7])(?:\\.\\w+\\[[^\\]]*\\])?\\s*=(?!=)")
let WRITE_RE = try! NSRegularExpression(pattern:
    "\\b(eax|ecx|edx|ebx|esp|ebp|esi|edi)\\s*(?:[-+*/%&|^]|<<|>>)?=(?!=)|\\b(eax|ecx|edx|ebx|esp|ebp|esi|edi)\\s*(?:\\+\\+|--)|(?:\\+\\+|--)\\s*\\b(eax|ecx|edx|ebx|esp|ebp|esi|edi)\\b|[(,]\\s*&\\s*\\b(eax|ecx|edx|ebx|esp|ebp|esi|edi)\\b")

func regsumWrites(_ line: String) -> Set<String> {
    var out = Set<String>()
    let r = NSRange(line.startIndex..., in: line)
    for m in WRITE_RE.matches(in: line, range: r) {
        for g in 1..<m.numberOfRanges {
            if let rr = Range(m.range(at: g), in: line) { out.insert(String(line[rr])) }
        }
    }
    return out
}
func xmmWrites(_ line: String) -> Set<String> {
    var out = Set<String>()
    let r = NSRange(line.startIndex..., in: line)
    for m in XMM_WRITE_RE.matches(in: line, range: r) {
        if let rr = Range(m.range(at: 1), in: line) { out.insert("x" + String(line[rr])) }
    }
    return out
}
func reFirst2(_ re: NSRegularExpression, _ s: String) -> (String, String)? {
    let r = NSRange(s.startIndex..., in: s)
    guard let m = re.firstMatch(in: s, range: r), m.numberOfRanges >= 3,
          let r1 = Range(m.range(at: 1), in: s), let r2 = Range(m.range(at: 2), in: s) else { return nil }
    return (String(s[r1]), String(s[r2]))
}
func gotoTargets(_ line: String) -> [UInt32] {
    var out = [UInt32]()
    let r = NSRange(line.startIndex..., in: line)
    for m in GOTO_RE.matches(in: line, range: r) {
        if let rr = Range(m.range(at: 1), in: line) { out.append(UInt32(String(line[rr]), radix: 16) ?? 0) }
    }
    return out
}

extension FnLifter {
    func prologue() -> [String] {
        var out = ["  uint32_t eax=c->eax, ecx=c->ecx, edx=c->edx, ebx=c->ebx, esp=c->esp, ebp=c->ebp, esi=c->esi, edi=c->edi;",
                   "  uint8_t cf=0, zf=0, sf=0, of=0, pf=0, df=0; (void)cf; (void)zf; (void)sf; (void)of; (void)pf; (void)df;"]
        if !xmmUsed.isEmpty {
            out.append("  Xmm " + xmmUsed.sorted().map { "x\($0)=c->xmm[\($0)]" }.joined(separator: ", ") + ";")
        }
        return out
    }

    func finishSyncs(ranges: [UInt32: (Int, Int)], succs: [UInt32: Set<UInt32>], modeOverride: String? = nil) {
        let mode = modeOverride ?? p.syncMode
        var dirtyAt: [Int: Set<String>] = [:]
        if mode != "full" {
            var dirtyIn: [UInt32: Set<String>] = [start: []]
            var work = [start]
            while !work.isEmpty {
                let a = work.removeLast()
                var d = dirtyIn[a] ?? []
                let (lo, hi) = ranges[a]!
                for k in lo..<hi {
                    switch lines[k] {
                    case .code(let ln):
                        let code = ln.components(separatedBy: "//").first ?? ln
                        d.formUnion(regsumWrites(code))
                        d.formUnion(xmmWrites(code))
                    case .syncOut:
                        dirtyAt[k, default: []].formUnion(d)
                    case .syncIn:
                        d = []
                    }
                }
                for b in succs[a] ?? [] {
                    let old = dirtyIn[b]
                    let new = old == nil ? d : old!.union(d)
                    if new != old { dirtyIn[b] = new; work.append(b) }
                }
            }
        }
        let summaries: [String: RegsumSummary] = (mode == "live" || mode == "check") ? (p.summaries ?? [:]) : [:]
        let indirect: RegsumSummary? = summaries.isEmpty ? nil : .ok(preserved: Set(SAVED_REGS), popped: nil)
        syncStats = [0, 0, 0, 0]
        for k in lines.indices {
            switch lines[k] {
            case .code: continue
            case .syncOut:
                let d = dirtyAt[k]
                let regs = mode == "full" ? GPR : GPR.filter { d?.contains($0) ?? true }
                let xs = xmmUsed.sorted().filter { mode == "full" || d?.contains("x\($0)") ?? true }
                syncStats[0] += 1
                syncStats[1] += regs.count
                var code = p.icProfile ? ["sync_count(0, \(regs.count));"] : []
                code += regs.map { "c->\($0)=\($0);" }
                code += xs.map { "c->xmm[\($0)]=x\($0);" }
                lines[k] = .code(code.isEmpty ? "  ;" : "  " + code.joined(separator: " "))
            case .syncIn(let target, let addr):
                let s: RegsumSummary? = target != nil ? summaries[target!] : indirect
                var code: [String] = []
                var regs: [String]
                if let s, case let .ok(pres, n) = s {
                    regs = GPR.filter { !pres.contains($0) && ($0 != "esp" || n == nil) }
                    if let n { code.append("esp += \(4 + n)u;") }
                    if mode == "check" {
                        code += GPR.filter { !regs.contains($0) }.map {
                            "if (c->\($0) != \($0)) sync_fail(\(hex(UInt64(addr)))u, \"\($0)\", c->\($0), \($0));"
                        }
                        regs = GPR
                    }
                } else {
                    regs = GPR
                }
                syncStats[2] += 1
                syncStats[3] += regs.count
                var all = p.icProfile ? ["sync_count(1, \(regs.count));"] : []
                all += code
                all += regs.map { "\($0)=c->\($0);" }
                all += xmmUsed.sorted().map { "x\($0)=c->xmm[\($0)];" }
                lines[k] = .code("  " + all.joined(separator: " "))
            }
        }
    }

    func lift(facts: Bool = false) throws -> (String, RegsumFacts?) {
        let body = try p.functionBody(start)
        bodySet = Set(body)
        callees = []
        var first: [UInt32: Int] = [:]
        var falls: [UInt32: UInt32?] = [:]
        var prevFallsTo: UInt32?
        for a in body {
            let ip = p.decode(a)
            cur = ip.pointee
            let x = ip.pointee
            curMn = fixedStr(x.mnemonic, 32)
            if curMn.hasPrefix("bnd ") { curMn = String(curMn.dropFirst(4)) }  // lift spike
            curOp = fixedStr(x.op_str, 160)
            if let pf = prevFallsTo, pf != a { emit(try goto(pf)) }
            first[a] = lines.count
            lines.append(.code("L_\(hx8(a)): ;  // \(curMn) \(curOp)"))
            do {
                try liftInsn(ip)
            } catch let e as LiftUnsupported {
                cs_free(ip, 1)
                throw LiftUnsupported(why: "\(hx(a)) \(curMn) \(curOp): \(e.why)")
            }
            cs_free(ip, 1)
            let ends = curMn == "jmp" || curMn == "ret" || curMn == "int3" || curMn == "ud2" ||
                       curMn == "hlt" || curMn.hasPrefix("ret")
            var isEnd = ends
            if p.isNoreturnCall(a) {
                emit("guest_unimpl(c, \(hex(UInt64(a)))u, \"noreturn import returned\"); return;")
                isEnd = true
            }
            let nxt = isEnd ? nil : a + UInt32(x.size)
            falls[a] = nxt
            prevFallsTo = nxt
        }
        var tailEnd: UInt32?
        if let pf = prevFallsTo {
            if p.isFunc(pf) {
                callDirect(pf, retAddr: 0, tail: true)
                tailEnd = pf
            } else {
                throw LiftUnsupported(why: "falls off end at \(hx(pf))")
            }
        }
        var ranges: [UInt32: (Int, Int)] = [:]
        for (k, a) in body.enumerated() {
            ranges[a] = (first[a]!, k + 1 < body.count ? first[body[k + 1]]! : lines.count)
        }
        var succs: [UInt32: Set<UInt32>] = [:]
        for a in body {
            let (lo, hi) = ranges[a]!
            var ss = Set<UInt32>()
            for k in lo..<hi {
                if case .code(let ln) = lines[k] { ss.formUnion(gotoTargets(ln)) }
            }
            if let f = falls[a] ?? nil, bodySet.contains(f) { ss.insert(f) }
            succs[a] = ss
        }
        var fnFacts: RegsumFacts?
        if facts {
            var insns: [UInt32: ([RegsumOp], Set<UInt32>)] = [:]
            for a in body {
                let (lo, hi) = ranges[a]!
                var codeLines: [String] = []
                for k in lo..<hi { if case .code(let ln) = lines[k] { codeLines.append(ln) } }
                let ip = p.decode(a)
                let ops = regsumInsnOps(self, ip, codeLines, tailEnd: a == body[body.count - 1] ? tailEnd : nil)
                cs_free(ip, 1)
                insns[a] = (ops, succs[a] ?? [])
            }
            fnFacts = RegsumFacts(entry: start, insns: insns)
        }
        finishSyncs(ranges: ranges, succs: succs)
        labels.insert(start)
        var text: [String] = []
        for ln in lines {
            if case .code(let s) = ln, let m = LABEL_RE.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) {
                let a = UInt32(String(s[Range(m.range(at: 1), in: s)!]), radix: 16) ?? 0
                if !labels.contains(a) {
                    let rest = s.components(separatedBy: "// ").last ?? ""
                    text.append("  /* " + rest + " */")
                    continue
                }
            }
            switch ln {
            case .code(let s): text.append(s)
            default: text.append("  ;")  // markers are all resolved by finishSyncs
            }
        }
        var out = ["void F_\(hx8(start))(CPU *restrict c) {"]
        out += prologue()
        if body[0] != start { out.append("  goto L_\(hx8(start));") }
        out += text
        out.append("}")
        return (out.joined(separator: "\n"), fnFacts)
    }
}
