import Foundation

let fm = FileManager.default
let root = fm.currentDirectoryPath
var childEnv = ProcessInfo.processInfo.environment
let home = childEnv["HOME"] ?? ""
let recorded = (try? String(contentsOfFile: home + "/Library/Application Support/noitaforge/noita", encoding: .utf8))?
    .replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "") ?? ""
let game = childEnv["NOITAFORGE_GAME_DIR"].flatMap { $0.isEmpty ? nil : $0 }
    ?? childEnv["NOITA_DIR"].flatMap { $0.isEmpty ? nil : $0 }
    ?? (recorded.isEmpty ? home + "/Library/Application Support/noitaforge/game" : recorded)
let save = childEnv["NOITAFORGE_SAVE"].flatMap { $0.isEmpty ? nil : $0 }
    ?? home + "/Library/Application Support/noitaforge/AppData/LocalLow/Nolla_Games_Noita"
childEnv["NOITAFORGE_GAME_DIR"] = game.hasPrefix("/") ? game : root + "/" + game
childEnv["NOITAFORGE_SAVE"] = save.hasPrefix("/") ? save : root + "/" + save
childEnv["NOITAFORGE_ROOT"] = root
func fail(_ message: String) -> NSError {
    NSError(domain: "noitaforge-build", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
}
@discardableResult
func run(_ tool: String, _ args: [String], capture: Bool = false, input: Data? = nil) throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = [tool] + args
    process.currentDirectoryURL = URL(fileURLWithPath: root)
    process.environment = childEnv
    let output = Pipe()
    if capture { process.standardOutput = output }
    let incoming = Pipe()
    if input != nil { process.standardInput = incoming }
    try process.run()
    if let data = input {
        incoming.fileHandleForWriting.write(data)
        try incoming.fileHandleForWriting.close()
    }
    let data = capture ? output.fileHandleForReading.readDataToEndOfFile() : Data()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { throw fail("\(tool) failed (status \(process.terminationStatus))") }
    return String(decoding: data, as: UTF8.self)
}
func mkdir(_ p: String) throws { try fm.createDirectory(atPath: p, withIntermediateDirectories: true) }
func write(_ p: String, _ text: String) throws {
    try text.write(toFile: p, atomically: true, encoding: .utf8)
}
// Stable signing identity (ad-hoc re-signs change the cdhash every build,
// which makes macOS re-prompt for Keychain access on every launch).
// Resolution order: $NF_SIGNING_IDENTITY (CI) -> the dedicated
// "Fish Apps Release Signing" -> the owner's existing local
// "Lochy Local Code Signing" -> first listed codesigning identity ->
// bootstrap-generate "NoitaForge Local Signing" under
// ~/Library/Application Support/noitaforge/signing/ (0600, never the repo;
// ephemeral per machine/runner) -> ad-hoc with one warning line.
let NF_RELEASE_IDENTITY = "Fish Apps Release Signing"
let NF_PREFERRED_IDENTITY = "Lochy Local Code Signing"
let NF_BOOTSTRAP_IDENTITY = "NoitaForge Local Signing"
var nfSignCache: String? = nil
func nfCodeSigningIdentities() -> [String] {
    // Non-verbose listing on purpose: codesign -s <name> works with an
    // imported-but-untrusted identity too (-v would hide CI-imported certs
    // whose trust settings didn't take on the ephemeral runner).
    let out = (try? run("security", ["find-identity", "-p", "codesigning"], capture: true)) ?? ""
    var names: [String] = []
    var rest = out[out.startIndex...]
    while let q1 = rest.firstIndex(of: "\""), let q2 = rest[rest.index(after: q1)...].firstIndex(of: "\"") {
        names.append(String(rest[rest.index(after: q1)..<q2]))
        rest = rest[rest.index(after: q2)...]
    }
    return names
}
func nfBootstrapSigning(homeDir: String) {
    let dir = homeDir + "/Library/Application Support/noitaforge/signing"
    let p12 = dir + "/identity.p12"
    let pwFile = dir + "/password.txt"
    if !fm.fileExists(atPath: p12) {
        try? mkdir(dir)
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir)
        let pw = UUID().uuidString.replacingOccurrences(of: "-", with: "") + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        try? write(pwFile, pw + "\n")
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: pwFile)
        let cnf = dir + "/signing.cnf"
        try? write(cnf, "[req]\ndistinguished_name=dn\nprompt=no\nx509_extensions=v3\n[dn]\nCN=NoitaForge Local Signing\n[v3]\nextendedKeyUsage=codeSigning\nkeyUsage=digitalSignature\nbasicConstraints=critical,CA:false\n")
        _ = try? run("openssl", ["req", "-x509", "-newkey", "rsa:2048", "-keyout", dir + "/key.pem", "-out", dir + "/cert.pem", "-days", "3650", "-nodes", "-config", cnf])
        // -legacy: OpenSSL 3+/4 default PKCS#12 (PBKDF2/AES) is rejected by
        // macOS Security's importer; traditional PBE imports everywhere.
        // Fall back to the plain export where -legacy is unknown (LibreSSL).
        _ = try? run("openssl", ["pkcs12", "-export", "-inkey", dir + "/key.pem", "-in", dir + "/cert.pem", "-name", NF_BOOTSTRAP_IDENTITY, "-out", p12, "-passout", "file:" + pwFile, "-legacy"])
        if !fm.fileExists(atPath: p12) {
            _ = try? run("openssl", ["pkcs12", "-export", "-inkey", dir + "/key.pem", "-in", dir + "/cert.pem", "-name", NF_BOOTSTRAP_IDENTITY, "-out", p12, "-passout", "file:" + pwFile])
        }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: p12)
        try? fm.removeItem(atPath: dir + "/key.pem")
        print("note: generated ephemeral signing identity \(NF_BOOTSTRAP_IDENTITY) under \(dir) (0600, never in the repo); on CI set NF_SIGNING_P12_BASE64/NF_SIGNING_PASSWORD for a stable release identity, otherwise users may re-prompt per release")
    }
    guard let pwRaw = try? String(contentsOfFile: pwFile, encoding: .utf8) else { return }
    let pw = pwRaw.trimmingCharacters(in: .whitespacesAndNewlines)
    _ = try? run("security", ["import", p12, "-k", "login.keychain-db", "-T", "/usr/bin/codesign", "-P", pw])
    let cert = dir + "/cert.pem"
    if fm.fileExists(atPath: cert) {
        // add-trusted-cert wants DER (it rejects PEM on current macOS).
        let der = dir + "/cert.der"
        _ = try? run("openssl", ["x509", "-in", cert, "-outform", "DER", "-out", der])
        if fm.fileExists(atPath: der) {
            _ = try? run("security", ["add-trusted-cert", "-r", "trustRoot", "-k", "login.keychain-db", der])
            try? fm.removeItem(atPath: der)
        }
    }
}
func nfSigningIdentity() -> String {
    if let c = nfSignCache { return c }
    let ids = nfCodeSigningIdentities()
    let envId = childEnv["NF_SIGNING_IDENTITY"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if !envId.isEmpty, ids.contains(envId) { nfSignCache = envId; return envId }
    if ids.contains(NF_RELEASE_IDENTITY) { nfSignCache = NF_RELEASE_IDENTITY; return NF_RELEASE_IDENTITY }
    if ids.contains(NF_PREFERRED_IDENTITY) { nfSignCache = NF_PREFERRED_IDENTITY; return NF_PREFERRED_IDENTITY }
    if let first = ids.first { nfSignCache = first; return first }
    nfBootstrapSigning(homeDir: home)
    let ids2 = nfCodeSigningIdentities()
    if !envId.isEmpty, ids2.contains(envId) { nfSignCache = envId; return envId }
    if ids2.contains(NF_RELEASE_IDENTITY) { nfSignCache = NF_RELEASE_IDENTITY; return NF_RELEASE_IDENTITY }
    if ids2.contains(NF_BOOTSTRAP_IDENTITY) { nfSignCache = NF_BOOTSTRAP_IDENTITY; return NF_BOOTSTRAP_IDENTITY }
    if let first = ids2.first { nfSignCache = first; return first }
    print("warning: no stable signing identity available; falling back to ad-hoc signing (macOS may re-prompt for Keychain access after every rebuild)")
    nfSignCache = "-"
    return "-"
}
func sign(_ p: String) throws {
    let id = nfSigningIdentity()
    if id != "-" {
        do { try run("codesign", ["-s", id, "-f", p]); return }
        catch {
            print("warning: codesign -s \(id) failed for \(p); falling back to ad-hoc signing")
            nfSignCache = "-"
        }
    }
    try run("codesign", ["-s", "-", "-f", p])
}
func firstFile(_ directory: String, name: String, executable: Bool = false) -> String? {
    guard let e = fm.enumerator(atPath: directory) else { return nil }
    for case let entry as String in e {
        let p = directory + "/" + entry
        if (entry as NSString).lastPathComponent == name {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: p, isDirectory: &isDir), !isDir.boolValue,
               !executable || fm.isExecutableFile(atPath: p) { return p }
        }
    }
    return nil
}
func copyReplace(_ src: String, _ dst: String, resolve: Bool = false) throws {
    let source = resolve ? URL(fileURLWithPath: src).resolvingSymlinksInPath().path : src
    let temp = dst + ".tmp." + UUID().uuidString
    defer { try? fm.removeItem(atPath: temp) }
    try fm.copyItem(atPath: source, toPath: temp)
    if fm.fileExists(atPath: dst) { try fm.removeItem(atPath: dst) }
    try fm.moveItem(atPath: temp, toPath: dst)
}
func writable(_ p: String) throws {
    let mode = (try fm.attributesOfItem(atPath: p)[.posixPermissions] as? NSNumber)?.intValue ?? 0o644
    try fm.setAttributes([.posixPermissions: mode | 0o200], ofItemAtPath: p)
}
func cpus() throws -> String { try run("sysctl", ["-n", "hw.ncpu"], capture: true).trimmingCharacters(in: .whitespacesAndNewlines) }
// P1.1 (docs/IDEAS-AND-PITCHES.md): the app vendors the Steamworks dylib
// (third_party/steam, manifest there). Stage it into build/steam_api so the
// game bridge's exe-relative fallback, the steam-sync wrapper and the
// packager all find it with no download step. Copies when missing or
// different; quarantine is cleared (the vendored copy may have arrived via
// curl). Absent vendored copy = stay offline exactly as before (graceful).
func stageSteamAPI() throws {
    let src = root + "/third_party/steam/libsteam_api.dylib"
    guard fm.fileExists(atPath: src) else { return }
    let dst = root + "/build/steam_api/libsteam_api.dylib"
    let srcKey = try sourceKey([src], combined: false)
    let stamp = dst + ".vendored-sha256"
    let prior = (try? String(contentsOfFile: stamp, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)) ?? ""
    if fm.fileExists(atPath: dst), prior == srcKey { return }
    try mkdir(root + "/build/steam_api")
    try copyReplace(src, dst)
    _ = try? run("xattr", ["-d", "com.apple.quarantine", dst])
    try write(stamp, srcKey + "\n")
    print("staged build/steam_api/libsteam_api.dylib (vendored: third_party/steam)")
}
func engine(_ args: [String]) throws {
    guard args.isEmpty || args == ["--clean"] else { throw fail("usage: build engine [--clean]") }
    try stageSteamAPI()
    let cap = root + "/third_party/capstone", cb = root + "/build/capstone"
    if args == ["--clean"], fm.fileExists(atPath: cb) { try fm.removeItem(atPath: cb) }
    try mkdir(cb)
    if !fm.fileExists(atPath: cb + "/lib/libcapstone.a") {
        let common = ["-C", cap, "-j" + (try cpus()), "LIBARCHS=arm64"]
        do { try run("make", common + ["STATICLIB=ON"]) }
        catch { try run("make", common) }
        guard let archive = firstFile(cap, name: "libcapstone.a") ?? firstFile(cb, name: "libcapstone.a") else { throw fail("capstone archive not built") }
        try mkdir(cb + "/lib")
        try copyReplace(archive, cb + "/lib/libcapstone.a")
    }
    try write(cb + "/capstone.module.map", "module capstone {\n    header \"\(cap)/include/capstone/capstone.h\"\n    export *\n}\n")
    let files = ["ordlookup", "pe", "discover", "memorder", "procs", "gensdl", "genGl", "build", "lift", "regsum", "main"].map { "engine/\($0).swift" }
    try run("xcrun", ["swiftc", "-O", "-swift-version", "5"] + files +
            ["-Xcc", "-fmodule-map-file=" + cb + "/capstone.module.map",
             "-I", cap + "/include", "-L", cb + "/lib", "-lcapstone", "-o", "build/engine"])
    try sign("build/engine")
    print("build/engine")
}
// Match the scripts exactly: one source uses its hash; multiple sources use
// sha256 of shasum's complete output including names and newlines.
func sourceKey(_ sources: [String], combined: Bool) throws -> String {
    let output = try run("shasum", ["-a", "256"] + sources, capture: true)
    let result = combined ? try run("shasum", ["-a", "256"], capture: true, input: Data(output.utf8)) : output
    return result.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? ""
}
func buildIfChanged(_ output: String, sources: [String], combined: Bool,
                    staged: Bool = false, swiftFlags: [String] = [], c: Bool = false) throws {
    // The resolved signing identity is part of the cache key: swapping the
    // identity (e.g. Lochy -> Fish Apps Release Signing, or an ad-hoc
    // fallback) must re-sign every cached binary, not just rebuild changed
    // sources.
    let key = try sourceKey(sources, combined: combined) + "|id=" + nfSigningIdentity()
    let stamp = output + ".sha256"
    let prior = (try? String(contentsOfFile: stamp, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)) ?? ""
    if fm.isExecutableFile(atPath: output), prior == key { print("cached \(output)"); return }
    try mkdir((output as NSString).deletingLastPathComponent)
    var actual = sources
    var stage: String?
    defer { if let stage { try? fm.removeItem(atPath: stage) } }
    if staged {
        let dir = fm.temporaryDirectory.appendingPathComponent("noitaforge-build-" + UUID().uuidString).path
        try mkdir(dir); stage = dir
        actual = try sources.enumerated().map { index, source in
            let dest = dir + "/" + (index == 0 ? "main.swift" : (source as NSString).lastPathComponent)
            try fm.copyItem(atPath: source, toPath: dest)
            return dest
        }
    }
    if c { try run("clang", ["-O1"] + actual + ["-o", output]) }
    else { try run("xcrun", ["swiftc"] + swiftFlags + actual + ["-o", output]) }
    try sign(output)
    try write(stamp, key + "\n")
    print("built \(output)")
}
func gui() throws {
    try mkdir("build/gui"); try mkdir("build/native")
    try stageSteamAPI()
    try buildIfChanged("build/gui/Setup", sources: ["tools/setup_gui/SetupApp.swift", "tools/cloudfetch_core.swift", "tools/save_core.swift", "tools/bench_core.swift", "tools/settings_resolver.swift", "tools/steam_sync_core.swift"], combined: true, swiftFlags: ["-parse-as-library"])
    for (name, src) in [("wizard", "tools/wizard.swift"), ("Launcher", "tools/launcher.swift")] {
        try buildIfChanged("build/native/" + name, sources: [src, "tools/settings_resolver.swift"], combined: true, staged: true)
    }
    for name in ["fmodprobe", "engines_write"] {
        try buildIfChanged("build/native/" + name, sources: ["tools/" + name + ".c"], combined: false, c: true)
    }
    try buildIfChanged("build/native/noitaforge-mod", sources: ["tools/mod.swift"], combined: false)
    try buildIfChanged("build/native/noitaforge-cloudfetch", sources: ["tools/cloudfetch_core.swift", "tools/cloudfetch.swift"], combined: true, swiftFlags: ["-parse-as-library"])
    try buildIfChanged("build/native/noitaforge-save", sources: ["tools/save_core.swift", "tools/save.swift"], combined: true, swiftFlags: ["-parse-as-library"])
    // Top-level script: staged renames steam_sync.swift to main.swift so the
    // shared core can link beside it. -O matches the former manual command.
    try buildIfChanged("build/native/steam-sync-wrapper", sources: ["tools/steam_sync.swift", "tools/steam_sync_core.swift"], combined: true, staged: true, swiftFlags: ["-O"])
}
func innoextract() throws {
    let boost = try run("brew", ["--prefix", "boost"], capture: true).trimmingCharacters(in: .whitespacesAndNewlines)
    let xz = try run("brew", ["--prefix", "xz"], capture: true).trimmingCharacters(in: .whitespacesAndNewlines)
    let zstd = try run("brew", ["--prefix", "zstd"], capture: true).trimmingCharacters(in: .whitespacesAndNewlines)
    try mkdir("build/native")
    let dir = fm.temporaryDirectory.appendingPathComponent("noitaforge-inno-" + UUID().uuidString).path
    try mkdir(dir)
    defer { try? fm.removeItem(atPath: dir) }
    try run("cmake", ["-S", "third_party/innoextract", "-B", dir, "-DCMAKE_BUILD_TYPE=Release",
                      "-DCMAKE_PREFIX_PATH=\(boost);\(xz);\(zstd)", "-DCMAKE_EXE_LINKER_FLAGS=-L\(zstd)/lib",
                      "-DBoost_USE_STATIC_LIBS=ON", "-DLZMA_USE_STATIC_LIBS=ON"])
    try run("cmake", ["--build", dir, "-j" + (try cpus())])
    guard let binary = firstFile(dir, name: "innoextract", executable: true) else { throw fail("no innoextract binary produced") }
    let out = "build/native/innoextract"
    try copyReplace(binary, out)
    let deps = try run("otool", ["-L", out], capture: true).components(separatedBy: .newlines)
    for line in deps where line.contains("libzstd") {
        guard let dep = line.split(whereSeparator: { $0.isWhitespace }).first else { continue }
        let source = String(dep), name = (source as NSString).lastPathComponent
        try run("install_name_tool", ["-change", source, "@loader_path/" + name, out])
        let dest = "build/native/" + name
        try copyReplace(source, dest, resolve: true)
        try writable(dest)
        try sign(dest)
    }
    try sign(out)
    print(try run(out, ["--version"], capture: true).components(separatedBy: .newlines).first ?? out)
}
func gsim() throws {
    // GPU falling-sand engine (poc/gpu-sim/gsim.m). Dev/POC binary run
    // locally only, so no codesign (sign() would resolve a stable identity
    // for a throwaway binary). Test it with: swift poc/gpu-sim/harness.swift
    try mkdir("build/native")
    try run("clang", ["-O2", "-fobjc-arc", "-framework", "Metal", "-framework", "Foundation",
                      "-o", "build/native/gsim", "poc/gpu-sim/gsim.m"])
    print("build/native/gsim")
}
func gsimfidelity() throws {
    // Fidelity measurement (poc/gpu-sim/fidelity.swift): GPU sim vs
    // lifted-rule reference drift in seedprint-gate units. Swift tool like
    // gsim's harness; -O binary because the reference CA is a hot loop (the
    // script self-builds this when run interpreted). No codesign, like gsim.
    // Run it with: swift poc/gpu-sim/fidelity.swift [--quick]
    try mkdir("build/native")
    try run("xcrun", ["swiftc", "-O", "-o", "build/native/gsim-fidelity", "poc/gpu-sim/fidelity.swift"])
    print("build/native/gsim-fidelity")
}
func gsimgrid() throws {
    // Save-world parser front-end (poc/gpu-sim/savegrid.swift): inventories
    // save00/world petri chunks and verifies framing; grid decode pending
    // petri RE (see its header). Same no-codesign dev-binary pattern as gsim.
    try mkdir("build/native")
    try run("xcrun", ["swiftc", "-O", "-o", "build/native/gsim-grid", "poc/gpu-sim/savegrid.swift"])
    print("build/native/gsim-grid")
}
do {
    let args = Array(CommandLine.arguments.dropFirst())
    switch args.first {
    case "engine": try engine(Array(args.dropFirst()))
    case "gui": guard args.count == 1 else { throw fail("usage: build gui") }; try gui()
    case "innoextract": guard args.count == 1 else { throw fail("usage: build innoextract") }; try innoextract()
    case "gsim": guard args.count == 1 else { throw fail("usage: build gsim") }; try gsim()
    case "gsimfidelity": guard args.count == 1 else { throw fail("usage: build gsimfidelity") }; try gsimfidelity()
    case "gsimgrid": guard args.count == 1 else { throw fail("usage: build gsimgrid") }; try gsimgrid()
    default: throw fail("usage: build engine [--clean] | gui | innoextract | gsim | gsimfidelity | gsimgrid")
    }
} catch {
    fputs("build: \(error.localizedDescription)\n", stderr)
    exit(1)
}
