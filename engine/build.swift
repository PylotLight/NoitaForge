// build.swift: the build orchestration — port of tools/build_all.py's main(). Lifts every function
// of the given modules into chunked C files, compiles them in parallel with clang, and links the test
// harness (build/harness_all), the microbenchmark (build/bench) and the launcher (build/noitaforge,
// which also links the SDL2 and OpenGL bridges and LuaJIT). Per-module chunks go in build/<module>/gen/;
// the combined decls.h, FN_TABLE and runtime objects go in build/gen_all/. Functions the lifter can't
// handle become stubs that report guest_unimpl.
//
//   engine build [module ...] [--opt O2|O3] [--lto thin|off] [--sync live|dirty|full|check]
//                [--icprof] [--ic PATH|none] [--chunking roundrobin|contiguous]
//                [--pgo gen|use] [--order]
import Foundation

let LAUNCHER = ["main.c", "heap.c", "proc.c", "msvcr120.c", "msvcr120_stdio.c", "msvcr120_string.c", "kernel32.c",
                "kernel32_file.c", "undname.c", "msvcr120_concrt.c", "sync.c", "hle.c", "msvcr120_math.c",
                "shlwapi.c", "shell32.c", "galaxy.c", "steam.c", "wininet.c", "ws2_32.c", "user32.c", "fmod.c",
                "fmod_stub.c", "opengl32.c", "thread.c", "sdl2_stdlib.c", "joblog.c", "sched.c"]
let SDL_FILES = ["sdl2.c"]  // runtime files of the SDL2 bridge (launcher only; host SDL2's flags)
let LUA_FILES = ["lua51.c"]  // the LuaJIT bridge (launcher only; LUA_CFLAGS, LUAJIT_LIB)
let CHUNKS = 128

// Bump when lift output changes: the lift-chunk cache keys on it.
let LIFT_VERSION = 1

// Live build progress for the glass window: "@@build <pct> <stage> <detail>" lines on stdout.
func bprog(_ pct: Int, _ stage: String, _ detail: String) {
    FileHandle.standardOutput.write("@@build \(pct) \(stage) \(detail)\n".data(using: .utf8)!)
}

func sha8(_ s: String) -> String { String(sha256(Data(s.utf8)).prefix(8)) }
func fileSha8(_ path: String) -> String? {
    guard let d = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
    return String(sha256(d).prefix(8))
}

func comma(_ n: Int) -> String {
    let s = String(n)
    var out = ""
    for (i, c) in s.enumerated() {
        if i > 0 && (s.count - i) % 3 == 0 { out += "," }
        out += String(c)
    }
    return out
}

/// NOITAFORGE_SDL_PREFIX: a bundled SDL (include/ + lib/) so a clean machine needs no Homebrew.
func sdlConfig(_ flag: String) -> [String] {
    if let prefix = ProcessInfo.processInfo.environment["NOITAFORGE_SDL_PREFIX"] {
        if flag == "--cflags" { return ["-I", prefix + "/include", "-D_THREAD_SAFE"] }
        return ["-L", prefix + "/lib", "-lSDL2"]
    }
    let r = runProc(["sdl2-config", flag])
    guard r.code == 0 else { fail("sdl2-config \(flag) failed: \(r.err)") }
    return r.out.split(whereSeparator: { $0.isWhitespace }).map(String.init)
}

func buildLuajit() -> String {
    let src = engRoot + "/third_party/luajit"
    let build = engRoot + "/build/luajit"
    guard FileManager.default.fileExists(atPath: src + "/src/lua.h") else {
        fail("third_party/luajit is missing: git submodule update --init")
    }
    try? FileManager.default.createDirectory(atPath: build, withIntermediateDirectories: true)
    let rs = runProc(["rsync", "-a", "--exclude", ".git", src + "/", build + "/"])
    guard rs.code == 0 else { fail("rsync failed: \(rs.err)") }
    let width = ProcessInfo.processInfo.activeProcessorCount
    let mk = runProc(["make", "-C", build, "-j\(width)", "BUILDMODE=static", "amalg", "MACOSX_DEPLOYMENT_TARGET=14.0"])
    guard mk.code == 0 else { fail("luajit make failed:\n" + String(mk.err.suffix(2000))) }
    return build + "/src/libluajit.a"
}

/// tools/icache.py's inline-cache sites: "site target [target...]" hex lines; targets that aren't
/// recompiled functions (import thunks) are dropped.
func loadIc(_ path: String, starts: Set<UInt32>) -> [UInt32: [UInt32]] {
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return [:] }
    var ic: [UInt32: [UInt32]] = [:]
    for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
        let words = String(line).split(separator: "#")[0].split(separator: " ").map(String.init)
        guard !words.isEmpty else { continue }
        let nums = words.compactMap { (w: String) -> UInt32? in
            var s = Substring(w)
            if s.hasPrefix("0x") || s.hasPrefix("0X") { s = s.dropFirst(2) }
            return UInt32(s, radix: 16)
        }
        guard nums.count >= 1 else { continue }
        let site = nums[0]
        let ts = nums.dropFirst().filter { starts.contains($0) }
        if !ts.isEmpty { ic[site] = Array(ts) }
    }
    return ic
}

/// A bounded process pool: run jobs `width` at a time; fail with the first errors on nonzero exit.
func runPool(_ jobs: [[String]], width: Int, onDone: ((Int, Int) -> Void)? = nil) {
    let group = DispatchGroup()
    let sem = DispatchSemaphore(value: max(1, width))
    let lock = NSLock()
    var idx = 0
    var done = 0
    var errors: [String] = []
    while true {
        lock.lock()
        guard idx < jobs.count else { lock.unlock(); break }
        let job = jobs[idx]
        idx += 1
        lock.unlock()
        sem.wait()
        group.enter()
        DispatchQueue.global().async {
            defer {
                sem.signal()
                if let onDone { lock.lock(); done += 1; let d = done; lock.unlock(); onDone(d, jobs.count) }
                group.leave()
            }
            let r = runProc(job)
            if r.code != 0 {
                lock.lock()
                errors.append(job.joined(separator: " ") + "\n" + String(r.err.suffix(2000)))
                lock.unlock()
            }
        }
    }
    group.wait()
    if !errors.isEmpty { fail("command failed (\(errors.count)):\n" + errors.prefix(3).joined(separator: "\n")) }
}

func engineBuild(_ args: [String]) {
    // ---- arguments (mirrors build_all.py's argparse) ----
    var modArgs: [String] = []
    var opt = "O2"
    var lto = "thin"
    var sync = "live"
    var icprof = false
    var icArg: String? = nil
    var chunking = "roundrobin"
    var slots = ProcessInfo.processInfo.environment["NOITAFORGE_SLOTS"] ?? "off"
    var pgo: String? = nil
    var order = false
    var noHarness = false
    var i = 0
    while i < args.count {
        let a = args[i]
        func value() -> String {
            guard i + 1 < args.count else { fail("build: \(a) needs a value") }
            i += 1
            return args[i]
        }
        switch a {
        case "--opt": opt = value(); guard ["O2", "O3"].contains(opt) else { fail("build: --opt must be O2 or O3") }
        case "--lto": lto = value(); guard ["thin", "off"].contains(lto) else { fail("build: --lto must be thin or off") }
        case "--sync":
            sync = value()
            guard ["live", "dirty", "full", "check"].contains(sync) else { fail("build: --sync must be live|dirty|full|check") }
        case "--icprof": icprof = true
        case "--ic": icArg = value()
        case "--chunking":
            chunking = value()
            guard ["roundrobin", "contiguous"].contains(chunking) else { fail("build: --chunking must be roundrobin|contiguous") }
        case "--slots":
            slots = value()
            guard ["on", "off", "check"].contains(slots) else { fail("build: --slots must be on|off|check") }
        case "--pgo":
            pgo = value()
            guard ["gen", "use"].contains(pgo!) else { fail("build: --pgo must be gen or use") }
        case "--order": order = true
        case "--no-harness": noHarness = true  // product builds ship the launcher only; harness/bench are dev tools
        default:
            if a.hasPrefix("-") { fail("build: unknown argument: \(a)") }
            modArgs.append(a)
        }
        i += 1
    }
    if modArgs.isEmpty { modArgs = ["noita", "msvcp120"] }
    for m in modArgs where modules[m] == nil { fail("build: unknown module: \(m)") }
    guard slots == "off" else { fail("build: --slots \(slots) is not ported to the engine yet (Python: tools/build_all.py)") }

    let root = engRoot
    let genDir = root + "/build/gen_all"
    let pgoRaw = root + "/build/pgo/raw"
    let pData = root + "/build/pgo/noitaforge.profdata"
    let pOrder = root + "/build/pgo/noitaforge.order"
    let ltoCache = root + "/build/lto_cache"
    var pgoFlags: [String] = []
    if pgo == "gen" { pgoFlags = ["-fprofile-generate=\(pgoRaw)", "-DNOITAFORGE_PGO_GEN"] }
    if pgo == "use" {
        guard FileManager.default.fileExists(atPath: pData) else { fail("no \(pData): make one with tools/pgo.sh") }
        pgoFlags = ["-fprofile-use=\(pData)"]
    }
    let ltoFlags: [String] = lto != "off" ? ["-flto=\(lto)"] : []
    if order && !FileManager.default.fileExists(atPath: pOrder) { fail("no \(pOrder): make one with tools/pgo.sh order") }
    try? FileManager.default.createDirectory(atPath: genDir, withIntermediateDirectories: true)

    // ---- per-module programs, memorder audit, starts ----
    let t0 = Date()
    var startsByMod: [(String, [UInt32])] = []
    var progs: [String: Program] = [:]
    for m in modArgs {
        let prog = Program(m, Dis())
        _ = prog.isOrdered(prog.tLo)  // run the memory-ordering analysis (or load its cache) before lifting
        startsByMod.append((m, startsOf(prog)))
        progs[m] = prog
    }
    var starts: [UInt32] = []
    for (_, s) in startsByMod { starts += s }
    starts.sort()
    guard Set(starts).count == starts.count else { fail("build: modules overlap") }
    let startSet = Set(starts)

    // ---- inline caches ----
    let icPath = icArg.map { $0.hasPrefix("/") ? $0 : root + "/" + $0 } ?? buildData("icache_sites.txt")
    var ic: [UInt32: [UInt32]] = [:]
    if icArg != "none" && FileManager.default.fileExists(atPath: icPath) {
        ic = loadIc(icPath, starts: startSet)
    }

    writeTextFile(genDir + "/decls.h", starts.map { "void F_\(hx8($0))(CPU *restrict c);" }.joined(separator: "\n"))

    // ---- the bridges' HOST declarations give regsum the imports' stack pops ----
    _ = genSdl()
    _ = genGl()

    // ---- register-preservation summaries (msvcp120 first: noita's use its exports') ----
    var sums: [String: [String: RegsumSummary]] = [:]
    let modNames = startsByMod.map(\.0)
    for (i, m) in (modNames.filter({ $0 == "msvcp120" }) + modNames.filter({ $0 != "msvcp120" })).enumerated() {
        sums[m] = sync == "live" || sync == "check" ? regsumFor(m, Dis()) : [:]
        bprog(5 + 10 * i, "regsum", m)
    }
    let tsum = Date()

    // ---- lift the chunks ----
    var failed = 0
    var syncStats = [0, 0, 0, 0]
    var chunkSrcs: [String] = []
    for (m, ms) in startsByMod {
        let mgen = buildDir(m) + "/gen"
        try? FileManager.default.createDirectory(atPath: mgen, withIntermediateDirectories: true)
        let fm = FileManager.default
        // lift-chunk cache: same starts, same parameters, same engine lift logic -> reuse the
        // chunks on disk instead of re-lifting (this is what makes repeat builds quick)
        let startsKey = sha8(ms.map { String(format: "%08x", $0) }.joined())
        let icHash8 = (icArg == "none" || !fm.fileExists(atPath: icPath)) ? "noic" : (fileSha8(icPath) ?? "noic")
        let keyBody = "\(LIFT_VERSION) \(startsKey) \(chunking) \(sync) \(icHash8)"
        let keyFile = buildDir(m) + "/lift.key"
        let oldKey = (try? String(contentsOfFile: keyFile)) ?? ""
        let keyLines = oldKey.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let chunksOnDisk = (0..<CHUNKS).allSatisfy { fm.fileExists(atPath: mgen + "/chunk" + String(format: "%03d", $0) + ".c") }
        if keyLines.first == keyBody && chunksOnDisk {
            let nums = (keyLines.count > 1 ? keyLines[1] : "").split(separator: " ").compactMap { Int($0) }
            if nums.count == 5 {
                for j in 0..<4 { syncStats[j] += nums[j] }
                failed += nums[4]
            }
            bprog(60, "lift", "\(m) cached")
            chunkSrcs += (0..<CHUNKS).map { mgen + "/chunk" + String(format: "%03d", $0) + ".c" }
            continue
        }
        let statsBefore = syncStats
        let failedBefore = failed
        if let olds = try? fm.contentsOfDirectory(atPath: mgen) {
            for old in olds where old.hasPrefix("chunk") { try? fm.removeItem(atPath: mgen + "/" + old) }
        }
        var chunks: [[UInt32]] = Array(repeating: [], count: CHUNKS)
        if chunking == "contiguous" {
            for k in 0..<CHUNKS {
                let lo = k * ms.count / CHUNKS, hi = (k + 1) * ms.count / CHUNKS
                chunks[k] = lo < hi ? Array(ms[lo..<hi]) : []
            }
        } else {
            for k in 0..<CHUNKS { chunks[k] = Array(ms.enumerated().filter({ $0.offset % CHUNKS == k }).map(\.element)) }
        }
        let prog = progs[m]!
        prog.icProfile = icprof
        prog.icTargets = ic
        prog.syncOverride = sync
        prog.summaries = sums[m]
        for (k, addrs) in chunks.enumerated() {
            var out = ["#include \"cpu.h\"", "#include \"decls.h\""]
            for a in addrs {
                let lf = FnLifter(prog, a)
                do {
                    out.append(try lf.lift().0)
                    for j in 0..<4 { syncStats[j] += lf.syncStats[j] }
                } catch {
                    failed += 1
                    let msg = String(((error as? LiftUnsupported)?.why ?? "\(error)")
                        .replacingOccurrences(of: "\"", with: "'").prefix(80))
                    out.append("void F_\(hx8(a))(CPU *restrict c) { guest_unimpl(c, \(hex(UInt64(a)))u, \"\(msg)\"); }")
                }
            }
            let cname = "\(mgen)/chunk\(String(format: "%03d", k)).c"
            writeTextFile(cname, out.joined(separator: "\n"))
            chunkSrcs.append(cname)
            bprog(20 + 40 * (modNames.firstIndex(of: m)! * CHUNKS + k + 1) / (modNames.count * CHUNKS),
                  "lift", "\(m) chunk \(k + 1)/\(CHUNKS)")
        }
        let delta = (0..<4).map { syncStats[$0] - statsBefore[$0] } + [failed - failedBefore]
        writeTextFile(keyFile, keyBody + "\n" + delta.map(String.init).joined(separator: " "))
    }
    let t1 = Date()

    // ---- FN_TABLE ----
    var table = ["#include \"rt.h\"", "#include \"decls.h\"",
                 "const FnEntry FN_TABLE[] = {" + starts.map { "{\(hex(UInt64($0)))u,F_\(hx8($0))}" }.joined(separator: ",") + "};",
                 "const int FN_COUNT = \(starts.count);"]
    let icFns = Array(Set(ic.values.flatMap { $0 })).sorted()
    table += ["const uint32_t IC_TARGETS[] = {" + (icFns.map { "\(hex(UInt64($0)))u" } + ["0"]).joined(separator: ",") + "};",
              "const int IC_TARGET_COUNT = \(icFns.count);"]
    table += ["const uint32_t EXE_ENTRY = \(hex(UInt64(loadImage("noita").entry)))u;"]
    writeTextFile(genDir + "/table.c", table.joined(separator: "\n"))

    // ---- compile everything in parallel ----
    // Defensive: compile must never start without the header, whatever state the caches or a
    // concurrent process left it in -- rewrite it here if it is missing at this point.
    if !FileManager.default.fileExists(atPath: genDir + "/decls.h") {
        writeTextFile(genDir + "/decls.h", starts.map { "void F_\(hx8($0))(CPU *restrict c);" }.joined(separator: "\n"))
    }
    let luaSrc = engRoot + "/third_party/luajit"
    let luaCFlags = ["-I", luaSrc + "/src", "-fexceptions"]
    var srcs = chunkSrcs
    srcs += [genDir + "/table.c", genDir + "/sdl2_gen.c", genDir + "/gl_gen.c"]
    srcs += (["rt.c"] + (noHarness ? [] : ["harness.c", "bench.c"])).map { root + "/runtime/" + $0 }
    srcs += LAUNCHER.map { root + "/runtime/" + $0 }
    srcs += SDL_FILES.map { root + "/runtime/" + $0 }
    srcs += LUA_FILES.map { root + "/runtime/" + $0 }

    func stemOf(_ p: String) -> String { ((p as NSString).lastPathComponent as NSString).deletingPathExtension }
    func objOf(_ src: String, flagsKey: String) -> String {
        let name = (src as NSString).lastPathComponent
        let dir = (src as NSString).deletingLastPathComponent
        let base = name.hasPrefix("chunk") ? dir : genDir
        // object cache keyed on source content AND the compile flags: same input under different
        // flags is a different object, and reusing the wrong one links a broken binary
        return base + "/" + stemOf(src) + "." + (fileSha8(src) ?? "x") + "." + flagsKey + ".o"
    }
    func flagsKeyFor(_ s: String) -> String {
        let stem = stemOf(s)
        let sdl = stem.hasPrefix("sdl2") && stem != "sdl2_stdlib" ? sdlConfig("--cflags") : []
        let lua = LUA_FILES.contains((s as NSString).lastPathComponent) ? luaCFlags : []
        return sha8("-\(opt) " + ltoFlags.joined(separator: " ") + " " + pgoFlags.joined(separator: " ") +
                    " " + sdl.joined(separator: " ") + " " + lua.joined(separator: " "))
    }
    var jobs: [[String]] = []
    var cachedObjs = 0
    for s in srcs {
        var extra: [String] = []
        if pgo == "gen" || pgo == "use" { extra += pgoFlags }
        extra += ltoFlags
        let stem = stemOf(s)
        let sdl = stem.hasPrefix("sdl2") && stem != "sdl2_stdlib" ? sdlConfig("--cflags") : []
        let lua = LUA_FILES.contains((s as NSString).lastPathComponent) ? luaCFlags : []
        let obj = objOf(s, flagsKey: flagsKeyFor(s))
        if FileManager.default.fileExists(atPath: obj) { cachedObjs += 1; continue }
        jobs.append(["clang", "-c", "-\(opt)", "-ffp-contract=off", "-fno-strict-aliasing", "-w"]
            + sdl + lua + extra + ["-I", root + "/runtime", "-I", genDir, s, "-o", obj])
    }
    bprog(60, "compile", "\(jobs.count) objects" + (cachedObjs > 0 ? ", \(cachedObjs) cached" : ""))
    runPool(jobs, width: ProcessInfo.processInfo.activeProcessorCount) { done, total in
        bprog(60 + 30 * done / max(total, 1), "compile", "\(done)/\(total)")
    }
    let objs = srcs.map { objOf($0, flagsKey: flagsKeyFor($0)) }
    let t2 = Date()

    // ---- link ----
    bprog(90, "luajit", "building")
    let luaLib = buildLuajit()
    let launcherNames = LAUNCHER + SDL_FILES + LUA_FILES + ["sdl2_gen.c", "gl_gen.c"]
    let onlyStems = Set(["harness", "bench"] + launcherNames.map { stemOf($0) })
    // Filter by the SOURCE stem, not the object path: hashed object names carry two dots
    // (stem.srcsha.flagskey.o), so stemOf(obj) never equals a plain stem and every launcher
    // object would land in both common and launcherObjs -- 60 duplicate symbols at link.
    let common = srcs.filter { !onlyStems.contains(stemOf($0)) }.map { objOf($0, flagsKey: flagsKeyFor($0)) }
    var link = ["clang"] + Array(pgoFlags.prefix(1))
    if lto != "off" {
        try? FileManager.default.createDirectory(atPath: ltoCache, withIntermediateDirectories: true)
        link += ltoFlags + ["-Wl,-cache_path_lto,\(ltoCache)"]
    }
    if order { link += ["-Wl,-order_file,\(pOrder)"] }
    let exe = root + "/build/harness_all"
    let bench = root + "/build/bench"
    let launcher = root + "/build/noitaforge"
    let objByStem = Dictionary(srcs.map { (stemOf($0), objOf($0, flagsKey: flagsKeyFor($0))) }, uniquingKeysWith: { $1 })
    if !noHarness {
        bprog(92, "link", "harness_all")
        let r1 = runProc(link + common + [objByStem["harness"]!, "-o", exe])
        guard r1.code == 0 else { fail("link harness_all failed:\n" + String(r1.err.suffix(2000))) }
        bprog(95, "link", "bench")
        let r2 = runProc(link + common + [objByStem["bench"]!, "-o", bench])
        guard r2.code == 0 else { fail("link bench failed:\n" + String(r2.err.suffix(2000))) }
    }
    bprog(98, "link", "noitaforge")
    let launcherObjs = launcherNames.map { objByStem[stemOf($0)]! }
    let r3 = runProc(link + common + launcherObjs + [luaLib] + sdlConfig("--libs")
        + ["-framework", "OpenGL", "-framework", "CoreVideo", "-o", launcher])
    guard r3.code == 0 else { fail("link noitaforge failed:\n" + String(r3.err.suffix(2000))) }
    // Apple Silicon refuses to run an unsigned arm64 binary: anything leaving the linker is
    // unrunnable until signed, so sign here -- not only in the bundle's post-build wrapper.
    for target in [launcher, exe, bench] where FileManager.default.fileExists(atPath: target) {
        let sg = runProc(["codesign", "-s", "-", "-f", target])
        guard sg.code == 0 else { fail("codesign \(target) failed:\n" + String(sg.err.suffix(500))) }
    }
    let t3 = Date()

    // ---- the summary line (same shape as build_all.py's) ----
    let srcBytes = chunkSrcs.reduce(0) { $0 + ((try? FileManager.default.attributesOfItem(atPath: $1)[.size] as? Int) ?? 0) }
    let exeSize = (try? FileManager.default.attributesOfItem(atPath: launcher)[.size] as? Int)
        ?? (try? FileManager.default.attributesOfItem(atPath: exe)[.size] as? Int) ?? 0
    let tso = progs[modArgs.last ?? "noita"]?.tsoMode ?? "?"
    let icDesc = icprof ? "icprof" : "inline caches \(ic.count) sites"
    let storesPer = Double(syncStats[1]) / Double(max(syncStats[0], 1))
    let reloadsPer = Double(syncStats[3]) / Double(max(syncStats[2], 1))
    print("functions \(comma(starts.count)) (stubbed \(comma(failed))); NOITAFORGE_TSO=\(tso); pgo \(pgo ?? "off")\(order ? ", order file" : ""); -\(opt)\(lto != "off" ? ", lto " + lto : ""); \(chunking) chunks; "
        + "\(icDesc); sync \(sync) (NOITAFORGE_VCALL=\(VCALL_MODE)): "
        + String(format: "%.2f", storesPer) + " stores/call site, "
        + String(format: "%.2f", reloadsPer) + " reloads/return (of 8); slots \(slots) (0 accesses)")
    print(String(format: "regsum %.0fs, lift %.0fs, compile %.0fs, link %.0fs; C source %.0f MB; binary %.1f MB",
                 tsum.timeIntervalSince(t0), t1.timeIntervalSince(tsum), t2.timeIntervalSince(t1),
                 t3.timeIntervalSince(t2), Double(srcBytes) / 1e6, Double(exeSize) / 1e6))
}