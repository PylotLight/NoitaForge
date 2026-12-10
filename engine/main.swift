// main.swift: the native engine's command line. Every subcommand is also a readable step of the
// pipeline; the Python tools/ remain the reference implementation the engine is parity-checked
// against (tools/engine_parity.sh).
//   engine discover <mod>            discovery + native cache (build/<mod>/discover.json)
//   engine dump-insns <mod>          parity dump: insns, calls, jump tables, unresolved, imports
//   engine build <mods...>           the full build (later subcommand; see tools/build_all.py)
import Foundation
import CommonCrypto

let args = CommandLine.arguments

func dumpDisc(_ disc: Disc) {
    var out = ""
    for a in disc.insns.keys.sorted() {
        let v = disc.insns[a]!
        out += "\(a) \(v.size) \(v.mn) \(v.op)\n"
    }
    out += "# calls\n"
    for a in disc.calls.sorted() { out += "\(a)\n" }
    out += "# jt\n"
    for a in disc.jumpTables.keys.sorted() {
        out += "\(a) " + disc.jumpTables[a]!.targets.map { String($0) }.joined(separator: ",") + "\n"
    }
    out += "# unres\n"
    for a in disc.unresolved { out += "\(a)\n" }
    out += "# imp\n"
    for k in disc.importCalls.keys.sorted() { out += "\(k) \(disc.importCalls[k]!)\n" }
    FileHandle.standardOutput.write(out.data(using: .utf8)!)
}

func loadOrDiscover(_ mod: String, _ dis: Dis) -> Disc {
    let cache = buildDir(mod) + "/discover.json"
    if let data = try? Data(contentsOf: URL(fileURLWithPath: cache)),
       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
       obj["mod"] as? String == mod {
        var d = Disc()
        let insns = obj["insns"] as? [String: [Any]] ?? [:]
        for (k, v) in insns {
            guard let a = UInt32(k), v.count >= 3,
                  let s = v[0] as? UInt32 ?? (v[0] as? NSNumber)?.uint32Value,
                  let mn = v[1] as? String, let op = v[2] as? String else { continue }
            _ = s
            d.insns[a] = (s, mn, op)
        }
        if let calls = obj["calls"] as? [NSNumber] { d.calls = Set(calls.map { $0.uint32Value }) }
        if let jt = obj["jumpTables"] as? [String: [Any]] {
            for (k, v) in jt {
                guard let a = UInt32(k), v.count >= 2,
                      let tbl = (v[0] as? NSNumber)?.uint32Value,
                      let ts = v[1] as? [NSNumber] else { continue }
                d.jumpTables[a] = (tbl, ts.map { $0.uint32Value })
            }
        }
        if let un = obj["unresolved"] as? [NSNumber] { d.unresolved = un.map { $0.uint32Value } }
        if let ic = obj["importCalls"] as? [String: Int] { d.importCalls = ic }
        return d
    }
    let (disc, _, _) = discover(mod, dis)
    // cache for the next run
    var obj: [String: Any] = ["mod": mod]
    obj["insns"] = Dictionary(uniqueKeysWithValues: disc.insns.map { (String($0.key), [$0.value.size, $0.value.mn, $0.value.op]) })
    obj["calls"] = disc.calls.map { NSNumber(value: $0) }
    obj["jumpTables"] = Dictionary(uniqueKeysWithValues: disc.jumpTables.map { (String($0.key), [$0.value.tbl, $0.value.targets.map { NSNumber(value: $0) }]) })
    obj["unresolved"] = disc.unresolved.map { NSNumber(value: $0) }
    obj["importCalls"] = disc.importCalls
    if let data = try? JSONSerialization.data(withJSONObject: obj) {
        try? FileManager.default.createDirectory(atPath: buildDir(mod), withIntermediateDirectories: true)
        try? data.write(to: URL(fileURLWithPath: buildDir(mod) + "/discover.json"))
    }
    return disc
}

let cmd = args.count > 1 ? args[1] : ""
let dis = Dis()

func startsOf(_ p: Program) -> [UInt32] {
    (p.allStarts.union(p.directCalls)).filter { p.tLo <= $0 && $0 < p.tHi }.sorted()
}

func summaryToJSON(_ s: RegsumSummary) -> [String: Any] {
    if s == .bottom { return ["bottom": true] }
    guard case let .ok(pres, pop) = s else { return ["bottom": true] }
    var o: [String: Any] = ["p": pres.sorted()]
    if let pop { o["pop"] = pop }
    return o
}
func summaryFromJSON(_ o: [String: Any]) -> RegsumSummary {
    if o["bottom"] as? Bool == true { return .bottom }
    let pres = Set((o["p"] as? [String]) ?? [])
    let pop = o["pop"] as? Int
    return .ok(preserved: pres, popped: pop)
}
func pyNone(_ v: Int?) -> String { v == nil ? "None" : String(v!) }

func regsumCachePath(_ mod: String) -> String { buildDir(mod) + "/regsum.json" }

func discoverMtime(_ mod: String) -> Double {
    let p = buildDir(mod) + "/discover.json"
    if let d = try? FileManager.default.attributesOfItem(atPath: p)[.modificationDate] as? Date {
        return d.timeIntervalSince1970
    }
    return 0
}

func regsumKey(_ mod: String, _ extern: [String: RegsumSummary]) -> String {
    var h = [UInt8](repeating: 0, count: 32)
    let bin = (try? Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[0]))) ?? Data()
    bin.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
        if let base = raw.baseAddress { _ = CC_SHA256(base, CC_LONG(bin.count), &h) }
    }
    let enginePart = h.map { String(format: "%02x", $0) }.joined()
    var ext = ""
    for k in extern.keys.sorted() {
        let s = summaryToJSON(extern[k]!)
        ext += k + "=" + String(describing: s["p"] ?? s["bottom"] ?? "") + ";"
    }
    return enginePart + "-" + String(discoverMtime(mod)) + "-" + VCALL_MODE + "-" + ext
}

func regsumLoad(_ mod: String, _ extern: [String: RegsumSummary]) -> [String: RegsumSummary]? {
    let path = regsumCachePath(mod)
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
          let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let haveKey = obj["key"] as? String,
          haveKey == regsumKey(mod, extern),
          let sums = obj["summaries"] as? [String: [String: Any]] else { return nil }
    var out: [String: RegsumSummary] = [:]
    for (k, v) in sums { out[k] = summaryFromJSON(v) }
    return out
}

func regsumSave(_ mod: String, _ extern: [String: RegsumSummary], _ sums: [String: RegsumSummary]) {
    var obj: [String: Any] = ["key": regsumKey(mod, extern)]
    obj["summaries"] = Dictionary(uniqueKeysWithValues: sums.map { ($0.key, summaryToJSON($0.value)) })
    if let data = try? JSONSerialization.data(withJSONObject: obj) {
        try? FileManager.default.createDirectory(atPath: buildDir(mod), withIntermediateDirectories: true)
        try? data.write(to: URL(fileURLWithPath: regsumCachePath(mod)))
    }
}

// Facts for every liftable start (sync "full", like build_all's pool initializer), then the solve.
func computeRegsum(_ mod: String, _ dis: Dis) -> [String: RegsumSummary] {
    let extern = externSummaries(mod, dis, cache: [:])
    let prog = Program(mod, dis)
    prog.syncOverride = "full"
    // Warm the memory-ordering cache on the calling thread first: the lifts below run across all
    // cores and isOrdered would otherwise lazily fill it from several at once.
    _ = prog.isOrdered(prog.tLo)
    let starts = startsOf(prog)
    var facts = [UInt32: RegsumFacts](minimumCapacity: starts.count)
    // Each lift reads only its own body and writes only its own facts, so the pass runs across
    // all cores (workers decode through their own capstone handle); the solve is the only
    // sequential step left.
    let lock = NSLock()
    DispatchQueue.concurrentPerform(iterations: starts.count) { i in
        let lf = FnLifter(prog, starts[i])
        if let (_, f) = try? lf.lift(facts: true), let f {
            lock.lock(); facts[starts[i]] = f; lock.unlock()
        }
    }
    return regsumSolve(facts, extern)
}

func regsumFor(_ mod: String, _ dis: Dis) -> [String: RegsumSummary] {
    let extern = externSummaries(mod, dis, cache: [:])
    if let s = regsumLoad(mod, extern) { return s }
    let s = computeRegsum(mod, dis)
    regsumSave(mod, extern, s)
    return s
}

switch cmd {
case "discover":
    let mod = args.count > 2 ? args[2] : "noita"
    let t0 = Date()
    _ = loadOrDiscover(mod, dis)
    FileHandle.standardOutput.write("decode time \(Date().timeIntervalSince(t0))s\n".data(using: .utf8)!)
case "dump-insns":
    let mod = args.count > 2 ? args[2] : "noita"
    dumpDisc(loadOrDiscover(mod, dis))
case "dump-memorder":
    let mod = args.count > 2 ? args[2] : "noita"
    let prog = Program(mod, dis)
    let ordered = memOrderOrdered(prog)
    var out = ""
    for a in ordered.sorted() { out += "\(a)\n" }
    FileHandle.standardOutput.write(out.data(using: .utf8)!)
case "dump-regsum":
    let mod = args.count > 2 ? args[2] : "noita"
    let extern = externSummaries(mod, dis, cache: [:])
    let sums = regsumFor(mod, dis)
    var out = ""
    for k in extern.keys.sorted() {
        if extern[k] == .bottom { out += "E \(k) BOTTOM\n"; continue }
        guard case let .ok(pres, pop) = extern[k]! else { continue }
        out += "E \(k) \(pres.sorted().joined(separator: ",")) \(pyNone(pop))\n"
    }
    for a in sums.keys.sorted(by: { (Int($0) ?? -1) < (Int($1) ?? -1) }) {
        guard let n = UInt32(a) else { continue }
        _ = n
        switch sums[a]! {
        case .bottom: out += "\(a) BOTTOM\n"
        case .ok(let pres, let pop): out += "\(a) \(pres.sorted().joined(separator: ",")) \(pyNone(pop))\n"
        }
    }
    FileHandle.standardOutput.write(out.data(using: .utf8)!)
case "dump-lift":
    let mod = args.count > 2 ? args[2] : "noita"
    let sums = regsumFor(mod, dis)
    let prog = Program(mod, dis)
    prog.summaries = sums
    var out = ""
    for a in startsOf(prog) {
        let lf = FnLifter(prog, a)
        out += "@ \(hx8(a))\n"
        do {
            out += (try lf.lift()).0 + "\n"
        } catch {
            out += "UNSUPPORTED \((error as? LiftUnsupported)?.why ?? error.localizedDescription)\n"
        }
    }
    FileHandle.standardOutput.write(out.data(using: .utf8)!)
case "dump-req":
    // dump-req <mod> <addr> : required() esp offsets for one function's facts (parity debug)
    let mod = args.count > 2 ? args[2] : "noita"
    let a = UInt32(args.count > 3 ? args[3] : "0", radix: 16) ?? 0
    let extern = externSummaries(mod, dis, cache: [:])
    let prog = Program(mod, dis)
    prog.syncOverride = "full"
    let lf = FnLifter(prog, a)
    guard let (_, f) = (try? lf.lift(facts: true)), let f else { exit(1) }
    let req = regsumRequired(f.insns, extern)
    var out = ""
    for addr in f.insns.keys.sorted() {
        let r = req[addr] ?? nil
        let rs: String
        if r == Int.min { rs = "ANY" } else if let r { rs = String(r) } else { rs = "None" }
        out += "\(hx8(addr)) \(rs)\n"
    }
    FileHandle.standardOutput.write(out.data(using: .utf8)!)
case "build":
    engineBuild(Array(args.dropFirst(2)))
case "game-build":
    print(gameBuild())
case "runtime-list":
    for f in LAUNCHER { print(f) }
case "gen-sdl":
    genSdlMain()
case "gen-gl":
    genGlMain()
case "dump-facts":
    // dump-facts <mod> <addr>... : the abstract ops the facts pass produced, in Python-tuple form
    let mod = args.count > 2 ? args[2] : "noita"
    let prog = Program(mod, dis)
    prog.syncOverride = "full"
    var out = ""
    for addrArg in args.dropFirst(3) {
        let a = UInt32(addrArg, radix: 16) ?? 0
        let lf = FnLifter(prog, a)
        guard let (_, f) = (try? lf.lift(facts: true)), let f else {
            out += "@ \(hx8(a)) LIFT-FAILED\n"
            continue
        }
        out += "@ \(hx8(a))\n"
        for addr in f.insns.keys.sorted() {
            let (ops, succs) = f.insns[addr]!
            for op in ops {
                switch op {
                case .ret(let n): out += "\(hx8(addr)) ret \(n)\n"
                case .call(let key): out += "\(hx8(addr)) call \(key ?? "None")\n"
                case .stop: out += "\(hx8(addr)) stop\n"
                case .tail(let key): out += "\(hx8(addr)) tail \(key ?? "None")\n"
                case .push(let r): out += "\(hx8(addr)) push \(r ?? "None")\n"
                case .pop(let r): out += "\(hx8(addr)) pop \(r)\n"
                case .mov(let d, let s): out += "\(hx8(addr)) mov \(d) \(s)\n"
                case .addesp(let k): out += "\(hx8(addr)) addesp \(k)\n"
                case .lea(let d, let b, let disp): out += "\(hx8(addr)) lea \(d) \(b ?? "None") \(disp)\n"
                case .kill(let set): out += "\(hx8(addr)) kill \(set.sorted().joined(separator: ","))\n"
                case .stw(let b, let disp, let size): out += "\(hx8(addr)) stw \(b) \(disp) \(size)\n"
                }
            }
            out += "\(hx8(addr)) succs \(succs.sorted().map { hx8($0) }.joined(separator: ","))\n"
        }
    }
    FileHandle.standardOutput.write(out.data(using: .utf8)!)
default:
    FileHandle.standardError.write("usage: engine discover|dump-insns|dump-memorder|dump-regsum|dump-lift|dump-facts|dump-req <module> [args]  |  engine gen-sdl|gen-gl\n".data(using: .utf8)!)
    exit(2)
}
