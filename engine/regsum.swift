// regsum.swift: register-preservation summaries (port of tools/regsum.py). For each function it
// proves which of ebx/esi/edi/ebp the function returns unchanged and how many argument bytes it
// pops, from the lifted C's abstract ops; callers use it to skip reloads after a call. Summaries are
// solved over the call graph (Tarjan SCCs, fixpoint from "never returns").
import Foundation
import CommonCrypto
import capstone

let VCALL_MODE = ProcessInfo.processInfo.environment["NOITAFORGE_VCALL"] ?? "abi"
let REGSUM_INDIRECT: RegsumSummary = VCALL_MODE == "abi" ? .ok(preserved: Set(SAVED_REGS), popped: nil)
                                                          : .ok(preserved: [], popped: nil)
let REGSUM_UNKNOWN: RegsumSummary = .ok(preserved: [], popped: nil)
let RECOMPILED_DLLS: [String: String] = ["msvcp120.dll": "msvcp120"]
let HOST_RE = try! NSRegularExpression(pattern:
    "^\\s*HOST_CDECL\\((\\w+),\\s*(\\w+)\\)|^\\s*HOST_STDCALL\\((\\w+),\\s*(\\w+),\\s*(\\d+)\\)" +
    "|^\\s*HOST\\((\\w+),\\s*\\w+,\\s*\"([^\"]+)\",\\s*(\\d+)\\)", options: [.anchorsMatchLines])

func importKey(_ dll: String, _ name: String) -> String { "\(dll.lowercased())!\(name)" }

// {"dll!name": argbytes} for every HOST declaration in the runtime and generated bridges. A host
// function returns with esp popping its return address plus argbytes and never touches the saved
// registers. Names declared twice with different argbytes are left out.
func hostImports(root: String) -> [String: Int] {
    var out: [String: Int] = [:]
    var bad = Set<String>()
    var srcs: [String] = []
    let fm = FileManager.default
    if let items = try? fm.contentsOfDirectory(atPath: root + "/runtime") {
        srcs += items.filter { $0.hasSuffix(".c") && !$0.hasSuffix("_test.c") }.map { root + "/runtime/" + $0 }.sorted()
    }
    if let items = try? fm.contentsOfDirectory(atPath: root + "/build/gen_all") {
        srcs += items.filter { $0.hasSuffix("_gen.c") }.map { root + "/build/gen_all/" + $0 }.sorted()
    }
    for p in srcs {
        guard let text = try? String(contentsOfFile: p, encoding: .utf8) else { continue }
        let r = NSRange(text.startIndex..., in: text)
        for m in HOST_RE.matches(in: text, range: r) {
            let dll: String; let name: String; let n: Int
            if m.range(at: 1).location != NSNotFound {
                dll = String(text[Range(m.range(at: 1), in: text)!]); name = String(text[Range(m.range(at: 2), in: text)!]); n = 0
            } else if m.range(at: 3).location != NSNotFound {
                dll = String(text[Range(m.range(at: 3), in: text)!]); name = String(text[Range(m.range(at: 4), in: text)!])
                n = Int(text[Range(m.range(at: 5), in: text)!]) ?? 0
            } else {
                dll = String(text[Range(m.range(at: 6), in: text)!]); name = String(text[Range(m.range(at: 7), in: text)!])
                n = Int(text[Range(m.range(at: 8), in: text)!]) ?? 0
            }
            let key = dll.lowercased() + ".dll!" + name
            if out[key] != nil && out[key] != n { bad.insert(key) }
            out[key] = n
        }
    }
    for k in bad { out.removeValue(forKey: k) }
    return out
}

func externSummaries(_ module: String, _ dis: Dis, cache: [String: [String: RegsumSummary]]) -> [String: RegsumSummary] {
    let img = loadImage(module)
    let host = hostImports(root: engRoot)
    var out: [String: RegsumSummary] = [:]
    // The sibling's summaries and image are the same for every import of that dll: load once,
    // not once per import line.
    var sumsByModule: [String: [String: RegsumSummary]] = [:]
    var imgByModule: [String: Image] = [:]
    for (_, (dll, name)) in img.imports {
        let key = importKey(dll, name)
        if let other = RECOMPILED_DLLS[dll.lowercased()], other != module {
            // Python: sums = load(other) or {} — the sibling module's cached summaries (msvcp120 first).
            let sums: [String: RegsumSummary]
            if let c = cache[other], !c.isEmpty {
                sums = c
            } else if let s = sumsByModule[other] {
                sums = s
            } else {
                sums = regsumLoad(other, externSummaries(other, dis, cache: [:])) ?? [:]
                sumsByModule[other] = sums
            }
            let otherImg: Image
            if let oi = imgByModule[other] { otherImg = oi }
            else { let oi = loadImage(other); imgByModule[other] = oi; otherImg = oi }
            let addrs = otherImg.exports.filter { $0.value.contains(name) }.keys
            out[key] = addrs.count == 1 ? (sums[String(addrs.first ?? 0)] ?? REGSUM_UNKNOWN) : REGSUM_UNKNOWN
        } else if host[key] != nil {
            out[key] = .ok(preserved: Set(SAVED_REGS), popped: host[key])
        }
    }
    return out
}

// ---- facts: abstract ops for one instruction, from its capstone operands and lifted C ----------
func regsumInsnOps(_ lifter: FnLifter, _ ip: UnsafeMutablePointer<cs_insn>, _ lines: [String],
                   tailEnd: UInt32?) -> [RegsumOp] {
    let x = ip.pointee
    let m = fixedStr(x.mnemonic, 32)
    let detail = x.detail!.pointee.x86
    var ops: [cs_x86_op] = []
    for k in 0..<Int(detail.op_count) { ops.append(xop(detail, k)) }
    var w = Set<String>()
    for ln in lines { w.formUnion(regsumWrites(ln)) }

    func reg32(_ o: cs_x86_op) -> Bool { o.type == X86_OP_REG && GPR.contains(lifter.regName(o.reg)) }
    func target(_ o: cs_x86_op) -> String? {
        if o.type == X86_OP_IMM { return String(UInt32(truncatingIfNeeded: o.imm)) }
        if o.type == X86_OP_MEM {
            let mm = o.mem
            if mm.base == X86_REG_INVALID && mm.index == X86_REG_INVALID &&
               (mm.segment == X86_REG_INVALID || mm.segment == X86_REG_DS) {
                let slot = UInt32(truncatingIfNeeded: UInt64(bitPattern: Int64(mm.disp)) & 0xffffffff)
                if let (dll, name) = lifter.p.img.imports[slot] { return importKey(dll, name) }
            }
        }
        return nil
    }

    var out: [RegsumOp] = []
    if m.hasPrefix("ret") {
        out.append(.ret(ops.isEmpty ? 0 : UInt32(truncatingIfNeeded: ops[0].imm)))
    } else if m == "call" {
        out.append(.call(target(ops[0])))
        if lifter.p.isNoreturnCall(UInt32(truncatingIfNeeded: x.address)) { out.append(.stop) }
    } else if m == "jmp" && lifter.p.jumpTables[UInt32(truncatingIfNeeded: x.address)] == nil {
        let o = ops[0]
        if o.type == X86_OP_IMM {
            let t = UInt32(truncatingIfNeeded: o.imm)
            if lifter.p.isFunc(t) && t != lifter.start { out.append(.tail(String(t))) }
        } else {
            out.append(.tail(target(o)))
        }
    } else if ["int3", "ud2", "hlt", "int"].contains(m) {
        out.append(.stop)
    } else if m == "push" && reg32(ops[0]) && w.isSubset(of: ["esp"]) {
        out.append(.push(lifter.regName(ops[0].reg)))
    } else if m == "push" && w.isSubset(of: ["esp"]) {
        out.append(.push(nil))
    } else if m == "pop" && reg32(ops[0]) {
        out.append(.pop(lifter.regName(ops[0].reg)))
    } else if m == "leave" {
        out.append(.mov("esp", "ebp")); out.append(.pop("ebp"))
    } else if m == "mov" && reg32(ops[0]) && reg32(ops[1]) {
        out.append(.mov(lifter.regName(ops[0].reg), lifter.regName(ops[1].reg)))
    } else if ["add", "sub"].contains(m) && reg32(ops[0]) && lifter.regName(ops[0].reg) == "esp" && ops[1].type == X86_OP_IMM {
        let k = m == "add" ? Int(Int32(bitPattern: UInt32(truncatingIfNeeded: ops[1].imm)))
                           : -Int(Int32(bitPattern: UInt32(truncatingIfNeeded: ops[1].imm)))
        out.append(.addesp(((k + 0x80000000) & 0xffffffff) - 0x80000000))
    } else if m == "lea" && reg32(ops[0]) && ops[1].mem.index == X86_REG_INVALID &&
                  (ops[1].mem.segment == X86_REG_INVALID || ops[1].mem.segment == X86_REG_DS || ops[1].mem.segment == X86_REG_SS) {
        let b = ops[1].mem.base != X86_REG_INVALID ? lifter.regName(ops[1].mem.base) : nil
        let disp = Int(Int32(truncatingIfNeeded: ops[1].mem.disp))
        if let b, GPR.contains(b) { out.append(.lea(lifter.regName(ops[0].reg), b, disp)) }
        else { out.append(.kill([lifter.regName(ops[0].reg)])) }
    } else {
        // A memory operand at a known frame offset may be written (reads too; killing a slot is
        // always safe), then the registers the C assigns become unknown.
        for o in ops where o.type == X86_OP_MEM {
            let mm = o.mem
            if mm.segment != X86_REG_FS && mm.base != X86_REG_INVALID && mm.index == X86_REG_INVALID &&
               GPR.contains(lifter.regName(mm.base)) {
                let disp = Int(Int32(truncatingIfNeeded: mm.disp))
                let size = Int(o.size) != 0 ? max(Int(o.size), 4) : 16
                out.append(.stw(lifter.regName(mm.base), disp, size))
            }
        }
        if !w.isEmpty { out.append(.kill(w)) }
    }
    if let t = tailEnd { out.append(.tail(String(t))) }
    return out
}

// ---- the abstract interpretation ---------------------------------------------------------------
enum RegVal: Equatable { case e(String); case s(Int); case lost; case ra }
struct AbsState: Equatable {
    var regs: [String: RegVal?]
    var slots: [Int: RegVal]
}

func absEntry() -> AbsState {
    var r: [String: RegVal?] = [:]
    for g in GPR { r[g] = .e(g) }
    r["esp"] = .s(0)
    return AbsState(regs: r, slots: [0: .ra])
}

func absJoin(_ a: AbsState?, _ b: AbsState) -> AbsState {
    guard let a else { return b }
    var regs: [String: RegVal?] = [:]
    for g in GPR {
        let ra = a.regs[g] ?? nil
        let rb = b.regs[g] ?? nil
        regs[g] = ra == rb ? ra : nil
    }
    if (regs["esp"] ?? nil) == nil {
        let ea = a.regs["esp"] ?? nil, eb = b.regs["esp"] ?? nil
        if ea == .lost || eb == .lost { if ea != nil && eb != nil { regs["esp"] = .lost } }
    }
    var slots: [Int: RegVal] = [:]
    for (k, v) in a.slots { if b.slots[k] == v { slots[k] = v } }
    return AbsState(regs: regs, slots: slots)
}

func killRange(_ slots: inout [Int: RegVal], _ lo: Int, _ size: Int) {
    for k in slots.keys where k < lo + size && lo < k + 4 { slots.removeValue(forKey: k) }
}

func combineSummaries(_ s: RegsumSummary?, _ t: RegsumSummary) -> RegsumSummary {
    guard let s else { return t }
    if s == .bottom { return t }
    if t == .bottom { return s }
    guard case let .ok(ps, pn) = s, case let .ok(pt, tn) = t else { return .bottom }
    return .ok(preserved: ps.intersection(pt), popped: pn == tn ? pn : nil)
}

// {insn: the esp offset it must start at for a later ret to find the return address}, by walking back
// from the returns. Where esp is lost going forward (a vcall popped an unknown amount), this recovers it:
// if esp were anything else there, the original program couldn't return. None where unknown/inconsistent.
func regsumRequired(_ insns: [UInt32: ([RegsumOp], Set<UInt32>)],
                    _ summaries: [String: RegsumSummary]) -> [UInt32: Int?] {
    let anySentinel = Int.min   // ANY: no requirement (no return reachable)
    var step: [UInt32: (Int, Int?)] = [:]   // (kind, value): 0=term 1=stop 2=break 3=delta
    for (a, (ops, _)) in insns {
        var d = 0
        var kind = 3
        var val: Int? = nil
        opsLoop: for op in ops {
            switch op {
            case .push: d -= 4
            case .pop(let r):
                d += 4
                if r == "esp" { kind = 2; break opsLoop }
            case .addesp(let k): d += k
            case .lea(let dst, let base, let disp):
                if dst == "esp" {
                    if base != "esp" { kind = 2; break opsLoop }
                    d += disp
                }
            case .mov(let dst, _):
                if dst == "esp" { kind = 2; break opsLoop }
            case .kill(let set):
                if set.contains("esp") { kind = 2; break opsLoop }
            case .stw: break
            case .call(let key):
                let s = key != nil ? (summaries[key!] ?? REGSUM_UNKNOWN) : REGSUM_UNKNOWN
                if s == .bottom { kind = 1; break opsLoop }
                guard case let .ok(_, n) = s else { kind = 2; break opsLoop }
                if n == nil { kind = 2; break opsLoop }
                d += n ?? 0
            case .ret, .tail:
                kind = 0; val = -d; break opsLoop
            case .stop:
                kind = 1; break opsLoop
            }
        }
        step[a] = (kind, kind == 3 ? d : val)
    }
    var req: [UInt32: Int?] = [:]
    for a in insns.keys { req[a] = anySentinel }
    var preds: [UInt32: [UInt32]] = [:]
    for (a, (_, succs)) in insns { for b in succs { preds[b, default: []].append(a) } }
    var work = Array(insns.keys)
    while !work.isEmpty {
        let a = work.removeLast()
        let (kind, val0) = step[a]!
        let v: Int?
        switch kind {
        case 0: v = val0
        case 1: v = anySentinel
        case 2: v = nil
        default:
            var v2: Int? = anySentinel
            let d = step[a]!.1 ?? 0
            for b in insns[a]!.1 {
                let r0: Int? = req[b] ?? nil
                if r0 == anySentinel { continue }
                let r: Int? = r0 == nil ? nil : r0! - d
                if v2 == anySentinel { v2 = r }
                else if v2 != r { v2 = nil }
                if v2 == nil { break }
            }
            v = v2
        }
        if v != req[a] {
            req[a] = v
            work.append(contentsOf: preds[a] ?? [])
        }
    }
    return req
}

func regsumAnalyze(_ fn: RegsumFacts, _ summaries: [String: RegsumSummary], limit: Int = 200) -> RegsumSummary {
    let insns = fn.insns
    let req = regsumRequired(insns, summaries)
    var stateIn: [UInt32: AbsState] = [fn.entry: absEntry()]
    var work = [fn.entry]
    var visits: [UInt32: Int] = [:]
    var result: RegsumSummary = .bottom
    let anySentinel = Int.min
    while !work.isEmpty {
        let a = work.removeLast()
        visits[a, default: 0] += 1
        if visits[a]! > limit { return REGSUM_UNKNOWN }
        let st = stateIn[a]!
        var regs = st.regs
        var slots = st.slots
        if regs["esp"] == .lost, let r = req[a] ?? nil, r != anySentinel { regs["esp"] = .s(r) }
        let (ops, succs) = insns[a]!
        var live = true
        forOp: for op in ops {
            // esp only counts as a frame when it is ("S", k); LOST stays in regs but not in the local.
            var esp: RegVal? = regs["esp"] ?? nil
            if let e = esp {
                if case .s = e {} else {
                    esp = nil
                    if regs["esp"] != .lost { regs["esp"] = nil }
                }
            }
            switch op {
            case .push(let r):
                if let e = esp, case let .s(k) = e {
                    let nk = k - 4
                    killRange(&slots, nk, 4)
                    var v: RegVal? = r != nil ? regs[r!] ?? nil : nil
                    if r == "esp" { v = esp }
                    if let v { slots[nk] = v }
                    regs["esp"] = .s(nk)
                }
            case .pop(let r):
                var v: RegVal? = nil
                if let e = esp, case let .s(k) = e { v = slots[k] }
                if let e = esp, case let .s(k) = e { regs["esp"] = .s(k + 4) }
                regs[r] = v
            case .mov(let d, let s):
                regs[d] = regs[s] ?? nil
            case .addesp(let k):
                if let e = esp, case let .s(sk) = e { regs["esp"] = .s(sk + k) }
            case .lea(let d, let base, let disp):
                if let b = base {
                    let v = regs[b] ?? nil
                    if !(d == "esp" && b == "esp" && v == .lost) {
                        if let v, case let .s(vk) = v { regs[d] = .s(vk + disp) } else { regs[d] = nil }
                    }
                }
            case .kill(let set):
                for r in set { regs[r] = nil }
            case .stw(let b, let disp, let size):
                if let v = regs[b] ?? nil, case let .s(vk) = v { killRange(&slots, vk + disp, size) }
            case .call(let key):
                let s: RegsumSummary = key != nil ? (summaries[key!] ?? REGSUM_UNKNOWN) : REGSUM_INDIRECT
                if s == .bottom { live = false; break forOp }
                guard case let .ok(pres, n) = s else { live = false; break forOp }
                if let e = esp, case let .s(ek) = e {
                    killRange(&slots, ek - 4, 4)
                    if let n { killRange(&slots, ek, n) }
                }
                // Only a call whose target isn't known (a vcall) loses esp recoverably: a known callee
                // whose pops the analysis couldn't prove may be a stack-moving helper like __SEH_prolog4.
                if n == nil {
                    regs["esp"] = (key == nil && (esp != nil || regs["esp"] == .lost)) ? .lost : nil
                } else if let n, let e = esp, case let .s(ek) = e {
                    regs["esp"] = .s(ek + n)
                }
                for r in ["eax", "ecx", "edx"] { regs[r] = nil }
                for r in SAVED_REGS where !pres.contains(r) { regs[r] = nil }
            case .ret(let n):
                let kept = Set(SAVED_REGS.filter { (regs[$0] ?? nil) == .e($0) })
                let ok = esp == .s(0) && slots[0] == .ra
                result = combineSummaries(result, .ok(preserved: kept, popped: ok ? Int(n) : nil))
                live = false
                break forOp
            case .tail(let key):
                let kept = Set(SAVED_REGS.filter { (regs[$0] ?? nil) == .e($0) })
                let ok = esp == .s(0) && slots[0] == .ra
                if key == nil {
                    var ipres = Set<String>()
                    if case let .ok(ip, _) = REGSUM_INDIRECT { ipres = ip }
                    result = combineSummaries(result, .ok(preserved: kept.intersection(ipres), popped: nil))
                } else {
                    let s = summaries[key!] ?? REGSUM_UNKNOWN
                    if s == .bottom {
                        result = combineSummaries(result, .bottom)  // identity: an unproven tail adds nothing
                    } else if case let .ok(pt, pn) = s {
                        result = combineSummaries(result, .ok(preserved: kept.intersection(pt), popped: ok ? pn : nil))
                    }
                }
                live = false
                break forOp
            case .stop:
                live = false
                break forOp
            }
        }
        if !live { continue }
        let newSt = AbsState(regs: regs, slots: slots)
        for b in succs {
            let oldSt = stateIn[b]
            let joined = absJoin(oldSt, newSt)
            if oldSt == nil || joined != oldSt {
                stateIn[b] = joined
                work.append(b)
            }
        }
    }
    return result
}

// Tarjan's SCCs, iterative, callees before callers.
func tarjanSCCs(_ nodes: [UInt32], _ edges: [UInt32: Set<UInt32>]) -> [[UInt32]] {
    var index: [UInt32: Int] = [:]
    var low: [UInt32: Int] = [:]
    var onStack = Set<UInt32>()
    var stack: [UInt32] = []
    var out: [[UInt32]] = []
    var n = 0
    for root in nodes {
        if index[root] != nil { continue }
        var it: [(UInt32, Int)] = [(root, 0)]
        index[root] = n; low[root] = n; n += 1
        stack.append(root); onStack.insert(root)
        while !it.isEmpty {
            let (v, ci) = it[it.count - 1]
            let children = Array(edges[v] ?? []).sorted()
            var descended = false
            var ci2 = ci
            while ci2 < children.count {
                let w = children[ci2]
                if index[w] == nil {
                    index[w] = n; low[w] = n; n += 1
                    stack.append(w); onStack.insert(w)
                    it[it.count - 1] = (v, ci2 + 1)
                    it.append((w, 0))
                    descended = true
                    break
                }
                if onStack.contains(w) { low[v] = min(low[v]!, index[w]!) }
                ci2 += 1
            }
            if descended { continue }
            it.removeLast()
            if !it.isEmpty { let (pv, _) = it[it.count - 1]; low[pv] = min(low[pv]!, low[v]!) }
            if low[v] == index[v] {
                var scc: [UInt32] = []
                while true {
                    let w = stack.removeLast()
                    onStack.remove(w)
                    scc.append(w)
                    if w == v { break }
                }
                out.append(scc)
            }
        }
    }
    return out
}

func regsumSolve(_ facts: [UInt32: RegsumFacts], _ extern: [String: RegsumSummary]) -> [String: RegsumSummary] {
    var callees: [UInt32: Set<UInt32>] = [:]
    for (a, f) in facts {
        var s = Set<UInt32>()
        for (_, (ops, _)) in f.insns {
            for op in ops {
                if case .call(let key) = op, let key, key.allSatisfy({ $0.isNumber }) { s.insert(UInt32(key) ?? 0) }
                if case .tail(let key) = op, let key, key.allSatisfy({ $0.isNumber }) { s.insert(UInt32(key) ?? 0) }
            }
        }
        callees[a] = s.filter { facts[$0] != nil }
    }
    var summaries = extern
    for scc in tarjanSCCs(Array(facts.keys), callees) {
        for a in scc { summaries[String(a)] = .bottom }
        var changed = true
        while changed {
            changed = false
            for a in scc {
                let s = regsumAnalyze(facts[a]!, summaries)
                if s != summaries[String(a)] { summaries[String(a)] = s; changed = true }
            }
            if scc.count == 1 && !(callees[scc[0]] ?? []).contains(scc[0]) { break }
        }
    }
    return summaries
}
