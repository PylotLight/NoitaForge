import Foundation

let LAUNCHER = ["main.c", "heap.c", "proc.c", "crash.c", "msvcr120.c", "msvcr120_stdio.c", "msvcr120_string.c", "kernel32.c",
                "kernel32_file.c", "undname.c", "msvcr120_concrt.c", "sync.c", "hle.c", "msvcr120_math.c",
                "shlwapi.c", "shell32.c", "ole32.c", "lift_null.c", "lift_auhal.c", "galaxy.c", "steam.c", "wininet.c", "ws2_32.c", "user32.c", "fmod.c",
                "fmod_native.c", "fmodbank.c", "fsb5.c", "stb_vorbis.c", "opengl32.c", "glmetal.m", "gltrans.c", "thread.c", "sdl2_stdlib.c", "joblog.c", "sched.c", "engine_settings.c"]
let SDL_FILES = ["sdl2.c"]  // runtime files of the SDL2 bridge (launcher only; host SDL2's flags)
let LUA_FILES = ["lua51.c", "devkit.c"]  // the LuaJIT bridge + mod/dev kit (launcher only; LUA_CFLAGS, LUAJIT_LIB)
// GPU sim: the engine (poc/gpu-sim/gsim.m, compiled with GSIM_LIB so its CLI main
// steps aside) + the frame-boundary module (runtime/gsimrt.m). Launcher only:
// both need Metal, and only the launcher links runtime-list consumers.
let SIM_FILES = ["poc/gpu-sim/gsim.m", "runtime/gsimrt.m"]
let CHUNKS = 128

let LIFT_VERSION = 40  // cont78: x87 m80 fld/fstp (rdf80/wrf80) + frndint; cont37: KTEST ZF independent

func bprog(_ pct: Int, _ stage: String, _ detail: String) {
    FileHandle.standardOutput.write("@@build \(pct) \(stage) \(detail)\n".data(using: .utf8)!)
}

func sha8(_ s: String) -> String { String(sha256(Data(s.utf8)).prefix(8)) }
func fileSha8(_ path: String) -> String? {
    guard let d = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
    return String(sha256(d).prefix(8))
}
func fileSha(_ path: String) -> String? {
    guard let d = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
    return sha256(d)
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
    if modArgs.isEmpty { modArgs = ["noita", "msvcp120", "fmod", "fmodstudio"] }  // cont81: default build is the 4-module artifact (wizard/sh pass no modules)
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

    let icPath = icArg.map { $0.hasPrefix("/") ? $0 : root + "/" + $0 } ?? buildData("icache_sites.txt")
    var ic: [UInt32: [UInt32]] = [:]
    if icArg != "none" && FileManager.default.fileExists(atPath: icPath) {
        ic = loadIc(icPath, starts: startSet)
    }

    writeTextFile(genDir + "/decls.h", starts.map { "void F_\(hx8($0))(CPU *restrict c);" }.joined(separator: "\n"))

    _ = genSdl()
    _ = genGl()

    var sums: [String: [String: RegsumSummary]] = [:]
    let modNames = startsByMod.map(\.0)
    for (i, m) in (modNames.filter({ $0 == "msvcp120" }) + modNames.filter({ $0 != "msvcp120" })).enumerated() {
        sums[m] = sync == "live" || sync == "check" ? regsumFor(m, Dis()) : [:]
        bprog(5 + 10 * i, "regsum", m)
    }
    let tsum = Date()

    var failed = 0
    var syncStats = [0, 0, 0, 0]
    var chunkSrcs: [String] = []
    for (m, ms) in startsByMod {
        let mgen = buildDir(m) + "/gen"
        try? FileManager.default.createDirectory(atPath: mgen, withIntermediateDirectories: true)
        let fm = FileManager.default
        let startsKey = sha8(ms.map { String(format: "%08x", $0) }.joined())
        let icHash8 = (icArg == "none" || !fm.fileExists(atPath: icPath)) ? "noic" : (fileSha8(icPath) ?? "noic")
        // Cont59 cache-key binding: the guest DLL's SHA256 is part of the key,
        // so chunks lifted from a different DLL build can never satisfy the
        // cache under this build's manifest (old-format keys simply miss).
        let dllSha = fileSha(gameDir() + "/" + modules[m]!.file) ?? "missing"
        let keyBody = "\(LIFT_VERSION) \(startsKey) \(chunking) \(sync) \(icHash8) dllsha=\(dllSha)"
        let keyFile = buildDir(m) + "/lift.key"
        let oldKey = (try? String(contentsOfFile: keyFile, encoding: .utf8)) ?? ""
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

    var table = ["#include \"rt.h\"", "#include \"decls.h\"",
                 "const FnEntry FN_TABLE[] = {" + starts.map { "{\(hex(UInt64($0)))u,F_\(hx8($0))}" }.joined(separator: ",") + "};",
                 "const int FN_COUNT = \(starts.count);"]
    let icFns = Array(Set(ic.values.flatMap { $0 })).sorted()
    table += ["const uint32_t IC_TARGETS[] = {" + (icFns.map { "\(hex(UInt64($0)))u" } + ["0"]).joined(separator: ",") + "};",
              "const int IC_TARGET_COUNT = \(icFns.count);"]
    table += ["const uint32_t EXE_ENTRY = \(hex(UInt64(loadImage("noita").entry)))u;"]
    // main.c refuses to run an exe this build wasn't recompiled from (a Steam update moves every address)
    guard let exeSha = fileSha(gameDir() + "/noita.exe") else { die("can't hash \(gameDir() + "/noita.exe")") }
    table += ["const unsigned char EXE_SHA256[32] = {"
              + stride(from: 0, to: exeSha.count, by: 2).map { "0x" + String(exeSha.dropFirst($0).prefix(2)) }
                  .joined(separator: ", ") + "};"]
    writeTextFile(genDir + "/table.c", table.joined(separator: "\n"))

    if !FileManager.default.fileExists(atPath: genDir + "/decls.h") {
        writeTextFile(genDir + "/decls.h", starts.map { "void F_\(hx8($0))(CPU *restrict c);" }.joined(separator: "\n"))
    }
    let luaSrc = engRoot + "/third_party/luajit"
    let luaCFlags = ["-I", luaSrc + "/src", "-fexceptions"]
    var srcs = chunkSrcs
    srcs += [genDir + "/table.c", genDir + "/sdl2_gen.c", genDir + "/gl_gen.c"]
    srcs += (["rt.c"] + (noHarness ? [] : ["harness.c", "bench.c", "bench_store.c", "benchrun.c", "tsangate.c"])).map { root + "/runtime/" + $0 }
    srcs += LAUNCHER.map { root + "/runtime/" + $0 }
    srcs += SDL_FILES.map { root + "/runtime/" + $0 }
    srcs += LUA_FILES.map { root + "/runtime/" + $0 }
    srcs += SIM_FILES.map { root + "/" + $0 }

    func stemOf(_ p: String) -> String { ((p as NSString).lastPathComponent as NSString).deletingPathExtension }
    // Flint S2: content-only object keys go stale on header-only edits (the rm build/gen_all/*.o
    // workaround class). The key now carries a dep key too: sha8 over sorted (path, content) pairs
    // of the transitive #include "..." closure, restricted to headers resolving inside the repo
    // (the including file's own dir, runtime/, build/gen_all/, and third_party/luajit/src for the
    // Lua bridge, mirroring the compile's -I set). A header edit re-keys exactly its includers.
    // One-time cost after this change: every object name changes, so the next build recompiles
    // everything once; the cache works again from there.
    var depKeyCache: [String: String] = [:]
    var headerHashCache: [String: String] = [:]
    func quotedIncludes(of path: String) -> [String] {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return [] }
        var out: [String] = []
        for raw in text.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("#") else { continue }
            var rest = line.dropFirst().trimmingCharacters(in: .whitespaces)
            guard rest.hasPrefix("include") else { continue }
            rest = String(rest.dropFirst("include".count).drop(while: { $0 == " " || $0 == "\t" }))
            guard rest.hasPrefix("\"") else { continue }
            let name = rest.dropFirst()
            if let end = name.firstIndex(of: "\"") { out.append(String(name[name.startIndex..<end])) }
        }
        return out
    }
    func resolveHeader(_ name: String, from src: String) -> String? {
        var dirs = [(src as NSString).deletingLastPathComponent, root + "/runtime", genDir]
        if LUA_FILES.contains((src as NSString).lastPathComponent) { dirs.append(root + "/third_party/luajit/src") }
        for d in dirs {
            let p = d + "/" + name
            if FileManager.default.fileExists(atPath: p) { return p }
        }
        return nil
    }
    func headerHash(_ path: String) -> String {
        if let h = headerHashCache[path] { return h }
        let h = fileSha8(path) ?? "?"
        headerHashCache[path] = h
        return h
    }
    func depKey(_ src: String) -> String {
        if let k = depKeyCache[src] { return k }
        var seen: Set<String> = [src]
        var stack = [src]
        while let cur = stack.popLast() {
            for inc in quotedIncludes(of: cur) {
                guard let h = resolveHeader(inc, from: cur), !seen.contains(h) else { continue }
                seen.insert(h)
                stack.append(h)
            }
        }
        var parts: [String] = []
        for h in seen.sorted() where h != src {
            parts.append(h)
            parts.append(headerHash(h))
        }
        let k = sha8(parts.joined(separator: "\n"))
        depKeyCache[src] = k
        return k
    }
    func objOf(_ src: String, flagsKey: String) -> String {
        let name = (src as NSString).lastPathComponent
        let dir = (src as NSString).deletingLastPathComponent
        let base = name.hasPrefix("chunk") ? dir : genDir
        return base + "/" + stemOf(src) + "." + (fileSha8(src) ?? "x") + "." + depKey(src) + "." + flagsKey + ".o"
    }
    func flagsKeyFor(_ s: String) -> String {
        let stem = stemOf(s)
        let sdl = stem.hasPrefix("sdl2") && stem != "sdl2_stdlib" ? sdlConfig("--cflags") : []
        let lua = LUA_FILES.contains((s as NSString).lastPathComponent) ? luaCFlags : []
        // REV6 test hook: env-gated fake-stall define for lift_auhal.c + lift_null.c (fake trap trigger).
        let fakeStall = ((stem == "lift_auhal" || stem == "lift_null") &&
                         ProcessInfo.processInfo.environment["LIFT_AUHAL_TEST_FAKE_STALL"] == "1")
            ? ["-DLIFT_AUHAL_TEST_FAKE_STALL=1"] : []
        // Slot generation gate (default off = identical monotonic behavior).
        // Cont65: crash.c also decodes THREAD_SLOT (TID decoder) — it must
        // carry the same define or gate-on builds mix TID encodings.
        let slotReuse = ((stem == "proc" || stem == "thread" || stem == "joblog" || stem == "crash") &&
                         ProcessInfo.processInfo.environment["LIFT_THREAD_SLOT_REUSE"] == "1")
            ? ["-DLIFT_THREAD_SLOT_REUSE=1"] : []
        // The GPU-sim engine compiles into the launcher without its CLI main.
        let gsimLib = stem == "gsim" ? ["-DGSIM_LIB=1"] : []
        return sha8("-\(opt) " + ltoFlags.joined(separator: " ") + " " + pgoFlags.joined(separator: " ") +
                    " " + sdl.joined(separator: " ") + " " + lua.joined(separator: " ") + " " + fakeStall.joined(separator: " ") + " " + slotReuse.joined(separator: " ") +
                    " " + gsimLib.joined(separator: " "))
    }
    // Cont58 embedded-manifest phase 1: placeholder header so main.c
    // compiles in the pool below; the real combined hash is written
    // post-pool and main.o recompiled against it (see phase 2 at t2).
    writeTextFile(genDir + "/lifted_manifest.h",
        "#pragma once\n#define NF_LIFTED_MANIFEST_SHA256 \"pending-cont58\"\n#define NF_LIFTED_MANIFEST_STAMP \"engine-lift39-cont58\"\n")
    var jobs: [[String]] = []
    var cachedObjs = 0
    for s in srcs {
        var extra: [String] = []
        if pgo == "gen" || pgo == "use" { extra += pgoFlags }
        extra += ltoFlags
        let stem = stemOf(s)
        let sdl = stem.hasPrefix("sdl2") && stem != "sdl2_stdlib" ? sdlConfig("--cflags") : []
        let lua = LUA_FILES.contains((s as NSString).lastPathComponent) ? luaCFlags : []
        let fakeStall = ((stem == "lift_auhal" || stem == "lift_null") &&
                         ProcessInfo.processInfo.environment["LIFT_AUHAL_TEST_FAKE_STALL"] == "1")
            ? ["-DLIFT_AUHAL_TEST_FAKE_STALL=1"] : []
        let slotReuse = ((stem == "proc" || stem == "thread" || stem == "joblog" || stem == "crash") &&  // cont65: keep flagsKey == job flags
                         ProcessInfo.processInfo.environment["LIFT_THREAD_SLOT_REUSE"] == "1")
            ? ["-DLIFT_THREAD_SLOT_REUSE=1"] : []
        let gsimLib = stem == "gsim" ? ["-DGSIM_LIB=1"] : []  // keep flagsKey == job flags
        let obj = objOf(s, flagsKey: flagsKeyFor(s))
        if FileManager.default.fileExists(atPath: obj) { cachedObjs += 1; continue }
        jobs.append(["clang", "-c", "-\(opt)", "-ffp-contract=off", "-fno-strict-aliasing", "-w"]
            + sdl + lua + fakeStall + slotReuse + gsimLib + extra + ["-I", root + "/runtime", "-I", genDir, s, "-o", obj])
    }
    bprog(60, "compile", "\(jobs.count) objects" + (cachedObjs > 0 ? ", \(cachedObjs) cached" : ""))
    runPool(jobs, width: ProcessInfo.processInfo.activeProcessorCount) { done, total in
        bprog(60 + 30 * done / max(total, 1), "compile", "\(done)/\(total)")
    }
    let t2 = Date()

    // Cont58 embedded-manifest phase 2: combined SHA256 over canonical
    // "<path>  <sha256>" lines (sorted unique paths) covering both guest
    // DLLs and every generated chunk .c/.o. The header is rewritten with
    // the real hash and main.o recompiled against it (memoized depkeys
    // bypassed) so the LINKED binary embeds the binding; runtime lifted
    // mode recomputes over present files and compares to this constant
    // (the provenance sidecar is a human-readable mirror only).
    do {
        var entries: [(String, String)] = []
        for m in ["fmod", "fmodstudio"] where modArgs.contains(m) {
            let dllName = m == "fmod" ? "fmod.dll" : "fmodstudio.dll"
            if let h = fileSha(gameDir() + "/" + dllName) { entries.append((dllName, h)) }
            let g = buildDir(m) + "/gen"
            for n in ((try? FileManager.default.contentsOfDirectory(atPath: g)) ?? [])
                .filter({ $0.hasPrefix("chunk") && ($0.hasSuffix(".c") || $0.hasSuffix(".o")) }) {
                if let h = fileSha(g + "/" + n) { entries.append(("\(m)/gen/\(n)", h)) }
            }
        }
        entries.sort { $0.0 < $1.0 }
        let canonical = entries.map { "\($0.0)  \($0.1)\n" }.joined()
        let manifestHash = sha256(Data(canonical.utf8))
        writeTextFile(genDir + "/lifted_manifest.h",
            "#pragma once\n#define NF_LIFTED_MANIFEST_SHA256 \"\(manifestHash)\"\n#define NF_LIFTED_MANIFEST_STAMP \"engine-lift39-cont58\"\n")
        bprog(91, "manifest", "embedded sha256 \(manifestHash.prefix(12)) over \(entries.count) files")
        headerHashCache.removeValue(forKey: genDir + "/lifted_manifest.h")
        depKeyCache.removeValue(forKey: root + "/runtime/main.c")
        let mainSrc = root + "/runtime/main.c"
        let mainObj = objOf(mainSrc, flagsKey: flagsKeyFor(mainSrc))
        if !FileManager.default.fileExists(atPath: mainObj) {
            var extra: [String] = []
            if pgo == "gen" || pgo == "use" { extra += pgoFlags }
            extra += ltoFlags
            let r = runProc(["clang", "-c", "-\(opt)", "-ffp-contract=off", "-fno-strict-aliasing", "-w"]
                + extra + ["-I", root + "/runtime", "-I", genDir, mainSrc, "-o", mainObj])
            guard r.code == 0 else { fail("manifest: main.c recompile failed:\n" + String(r.err.suffix(2000))) }
        }
    }

    bprog(90, "luajit", "building")
    let luaLib = buildLuajit()
    let launcherNames = LAUNCHER + SDL_FILES + LUA_FILES + SIM_FILES + ["sdl2_gen.c", "gl_gen.c"]
    let onlyStems = Set(["harness", "bench", "benchrun", "bench_store", "tsangate"] + launcherNames.map { stemOf($0) })
    let common = srcs.filter { !onlyStems.contains(stemOf($0)) }.map { objOf($0, flagsKey: flagsKeyFor($0)) }
    var link = ["clang"] + Array(pgoFlags.prefix(1))
    if lto != "off" {
        try? FileManager.default.createDirectory(atPath: ltoCache, withIntermediateDirectories: true)
        link += ltoFlags + ["-Wl,-cache_path_lto,\(ltoCache)"]
    }
    if order { link += ["-Wl,-order_file,\(pOrder)"] }
    let exe = root + "/build/harness_all"
    let bench = root + "/build/bench"
    let benchrun = root + "/build/benchrun"
    let tsangate = root + "/build/tsangate"
    let launcher = root + "/build/noitaforge"
    let objByStem = Dictionary(srcs.map { (stemOf($0), objOf($0, flagsKey: flagsKeyFor($0))) }, uniquingKeysWith: { $1 })
    if !noHarness {
        bprog(92, "link", "harness_all")
        let r1 = runProc(link + common + [objByStem["harness"]!, "-o", exe])
        guard r1.code == 0 else { fail("link harness_all failed:\n" + String(r1.err.suffix(2000))) }
        bprog(95, "link", "bench")
        let r2 = runProc(link + common + [objByStem["bench"]!, "-o", bench])
        guard r2.code == 0 else { fail("link bench failed:\n" + String(r2.err.suffix(2000))) }
        bprog(96, "link", "benchrun")
        let r4 = runProc(link + common + [objByStem["benchrun"]!, objByStem["bench_store"]!, "-o", benchrun])
        guard r4.code == 0 else { fail("link benchrun failed:\n" + String(r4.err.suffix(2000))) }
        bprog(97, "link", "tsangate")
        let r5 = runProc(link + [objByStem["tsangate"]!, "-o", tsangate])
        guard r5.code == 0 else { fail("link tsangate failed:\n" + String(r5.err.suffix(2000))) }
    }
    bprog(98, "link", "noitaforge")
    let launcherObjs = launcherNames.map { objByStem[stemOf($0)]! }
    let r3 = runProc(link + common + launcherObjs + [luaLib] + sdlConfig("--libs")
        + ["-framework", "OpenGL", "-framework", "CoreVideo", "-framework", "Metal", "-framework", "QuartzCore",
           "-framework", "AppKit", "-framework", "AudioToolbox", "-framework", "CoreAudio", "-framework", "CoreFoundation", "-o", launcher])
    guard r3.code == 0 else { fail("link noitaforge failed:\n" + String(r3.err.suffix(2000))) }
    for target in [launcher, exe, bench, benchrun, tsangate] where FileManager.default.fileExists(atPath: target) {
        let sg = runProc(["codesign", "-s", "-", "-f", target])
        guard sg.code == 0 else { fail("codesign \(target) failed:\n" + String(sg.err.suffix(500))) }
    }
    // Cont57 build-time provenance for lifted guest modules: per-file SHA256
    // of every generated chunk source+object in build/<mod>/gen plus the
    // source guest DLL SHA256. main.c verifies this sidecar (and the pinned
    // DLL MD5s) at lifted startup, before mapping. Residual TOCTOU: checks
    // then map reads are not atomic vs a same-uid writer swapping artifact
    // files mid-window, and a consistent binary+gen swap is indistinguishable
    // by construction — this binds linked-code inputs to the shipped DLLs
    // against accident/corruption/drift, it is not a signature.
    for m in modArgs where m == "fmod" || m == "fmodstudio" {
        let gen = buildDir(m) + "/gen"
        let dllName = m == "fmod" ? "fmod.dll" : "fmodstudio.dll"
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: gen)) ?? [])
            .filter { $0.hasPrefix("chunk") && ($0.hasSuffix(".c") || $0.hasSuffix(".o")) }.sorted()
        var lines = ["# module=\(m)", "# dll_sha256=\(fileSha(gameDir() + "/" + dllName) ?? "missing")",
                     "# lift_version=\(LIFT_VERSION)"]
        for n in names { if let h = fileSha(gen + "/" + n) { lines.append("\(h)  \(n)") } }
        writeTextFile(gen + "/provenance.txt", lines.joined(separator: "\n") + "\n")
        bprog(99, "provenance", "\(m): \(names.count) files")
    }
    let t3 = Date()

    // devkit: the Swift console client (MOD-KIT.md A4), a target beside the launcher. Recompile
    // only on source change, the build_setup_gui.sh policy for the wizard (no -O on purpose --
    // a swiftc literal-pooling bug once dropped GUI button literals; the client has no hot path).
    let devkitSrc = root + "/tools/devkit.swift"
    let devkit = root + "/build/devkit"
    if FileManager.default.fileExists(atPath: devkitSrc) {
        let devkitSha = fileSha8(devkitSrc) ?? "?"
        let stamp = devkit + ".sha256"
        let stamped = ((try? String(contentsOfFile: stamp, encoding: .utf8)) ?? "").trimmingCharacters(
            in: .whitespacesAndNewlines)
        if !FileManager.default.fileExists(atPath: devkit) || stamped != devkitSha {
            bprog(99, "devkit", "compiling")
            let r = runProc(["xcrun", "swiftc", devkitSrc, "-o", devkit])
            guard r.code == 0 else { fail("swiftc devkit failed:\n" + String(r.err.suffix(2000))) }
            let sg = runProc(["codesign", "-s", "-", "-f", devkit])
            guard sg.code == 0 else { fail("codesign devkit failed:\n" + String(sg.err.suffix(500))) }
            try? devkitSha.write(toFile: stamp, atomically: true, encoding: .utf8)
        }
    }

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