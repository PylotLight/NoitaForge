import Darwin
import Foundation

// Release packager. Build prerequisites are supplied by the Swift build driver.
let fm = FileManager.default
let root = URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true)
var env = ProcessInfo.processInfo.environment
func path(_ s: String) -> String {
    s.hasPrefix("/") ? s : root.appendingPathComponent(s).path
}
let homeEnv = env["HOME"] ?? ""
let pointer = (try? String(contentsOfFile: homeEnv + "/Library/Application Support/noitaforge/noita", encoding: .utf8))?
    .replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "") ?? ""
let gameEnv = env["NOITAFORGE_GAME_DIR"].flatMap { $0.isEmpty ? nil : $0 }
    ?? env["NOITA_DIR"].flatMap { $0.isEmpty ? nil : $0 }
    ?? (pointer.isEmpty ? homeEnv + "/Library/Application Support/noitaforge/game" : pointer)
let saveEnv = env["NOITAFORGE_SAVE"].flatMap { $0.isEmpty ? nil : $0 }
    ?? homeEnv + "/Library/Application Support/noitaforge/AppData/LocalLow/Nolla_Games_Noita"
env["NOITAFORGE_GAME_DIR"] = path(gameEnv)
env["NOITAFORGE_SAVE"] = path(saveEnv)
env["NOITAFORGE_ROOT"] = root.path
func exists(_ p: String) -> Bool { fm.fileExists(atPath: p) }
func mkdir(_ p: String) throws { try fm.createDirectory(atPath: p, withIntermediateDirectories: true) }
func remove(_ p: String) throws { if exists(p) { try fm.removeItem(atPath: p) } }
func copy(_ source: String, _ dest: String, resolve: Bool = false) throws {
    try mkdir((dest as NSString).deletingLastPathComponent)
    let s = resolve ? URL(fileURLWithPath: source).resolvingSymlinksInPath().path : source
    try fm.copyItem(atPath: s, toPath: dest)
}
func run(_ tool: String, _ args: [String], capture: Bool = false,
         environment: [String: String]? = nil, allowFailure: Bool = false) throws -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    p.arguments = [tool] + args
    p.currentDirectoryURL = root
    p.environment = environment ?? env
    let pipe = Pipe()
    if capture { p.standardOutput = pipe }
    if allowFailure { p.standardError = FileHandle.nullDevice }
    try p.run()
    let data = capture ? pipe.fileHandleForReading.readDataToEndOfFile() : Data()
    p.waitUntilExit()
    if p.terminationStatus != 0 && !allowFailure {
        throw NSError(domain: "package", code: Int(p.terminationStatus),
                      userInfo: [NSLocalizedDescriptionKey: "\(tool) failed (status \(p.terminationStatus))"])
    }
    return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
}
func write(_ p: String, _ s: String) throws {
    try mkdir((p as NSString).deletingLastPathComponent)
    try s.write(toFile: p, atomically: true, encoding: .utf8)
}
func executable(_ p: String) -> Bool { fm.isExecutableFile(atPath: p) }
func writable(_ p: String) throws {
    let attrs = try fm.attributesOfItem(atPath: p)
    let mode = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0o644
    try fm.setAttributes([.posixPermissions: mode | 0o200], ofItemAtPath: p)
}
// Stable signing identity — same resolution order as tools/build.swift:
// $NF_SIGNING_IDENTITY (CI) -> "Fish Apps Release Signing" ->
// "Lochy Local Code Signing" (local fallback) -> first listed
// codesigning identity -> bootstrap "NoitaForge Local Signing" under
// ~/Library/Application Support/noitaforge/signing/ (0600, never the repo)
// -> ad-hoc with one warning line. Ad-hoc re-signs change the cdhash every
// build, which makes macOS re-prompt for Keychain access on every launch.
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
    let envId = env["NF_SIGNING_IDENTITY"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if !envId.isEmpty, ids.contains(envId) { nfSignCache = envId; return envId }
    if ids.contains(NF_RELEASE_IDENTITY) { nfSignCache = NF_RELEASE_IDENTITY; return NF_RELEASE_IDENTITY }
    if ids.contains(NF_PREFERRED_IDENTITY) { nfSignCache = NF_PREFERRED_IDENTITY; return NF_PREFERRED_IDENTITY }
    if let first = ids.first { nfSignCache = first; return first }
    nfBootstrapSigning(homeDir: homeEnv)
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
        do { _ = try run("codesign", ["-s", id, "-f", p]); return }
        catch {
            print("warning: codesign -s \(id) failed for \(p); falling back to ad-hoc signing")
            nfSignCache = "-"
        }
    }
    _ = try run("codesign", ["-s", "-", "-f", p])
}
func patchDylib(_ source: String, _ dest: String, _ id: String) throws {
    try copy(source, dest, resolve: true)
    try writable(dest)
    _ = try run("codesign", ["--remove-signature", dest], allowFailure: true)
    _ = try run("install_name_tool", ["-id", id, dest])
    try sign(dest)
}
func ensureBuildDriver() throws {
    let driver = path("build/native/build")
    let source = path("tools/build.swift")
    let sourceDate = (try? fm.attributesOfItem(atPath: source)[.modificationDate] as? Date) ?? .distantFuture
    let driverDate = (try? fm.attributesOfItem(atPath: driver)[.modificationDate] as? Date) ?? .distantPast
    if !executable(driver) || sourceDate > driverDate {
        try mkdir(path("build/native"))
        _ = try run("xcrun", ["swiftc", "-O", source, "-o", driver])
    }
}
func bootstrap(_ verb: String) throws {
    try ensureBuildDriver()
    _ = try run(path("build/native/build"), [verb])
}
func ensureGUI() throws {
    if ["Launcher", "wizard", "fmodprobe", "engines_write", "steam-sync-wrapper", "noitaforge-save"].contains(where: { !executable(path("build/native/" + $0)) }) {
        try bootstrap("gui")
    }
}
func ensureEngine() throws {
    if !executable(path("build/engine")) { try bootstrap("engine") }
}
func treeCopy(_ src: String, _ dst: String, excluding: Bool) throws {
    let name = (src as NSString).lastPathComponent
    if excluding && (["build", ".git", "__pycache__", "capstone"].contains(name)
        || name.hasSuffix(".pkl") || name.hasSuffix(".profraw")) { return }
    let attrs = try fm.attributesOfItem(atPath: src)
    if attrs[.type] as? FileAttributeType != .typeDirectory {
        try copy(src, dst)
        return
    }
    try mkdir(dst)
    for item in try fm.contentsOfDirectory(atPath: src).sorted() {
        try treeCopy(src + "/" + item, dst + "/" + item, excluding: excluding)
    }
    if let mode = attrs[.posixPermissions] { try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: dst) }
}
func sha(_ p: String) throws -> String {
    guard exists(p) else { throw NSError(domain: "package", code: 1, userInfo: [NSLocalizedDescriptionKey: "missing \(p)"]) }
    return try run("shasum", ["-a", "256", p], capture: true).components(separatedBy: .whitespaces).first ?? ""
}
func fail(_ message: String) -> NSError {
    NSError(domain: "package", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
}
func installMod(_ name: String, _ src: String, _ save: String, preserveDisabled: Bool) throws {
    let dest = src + "/mods/" + name
    // rsync --delete semantics: this is the project's managed mod directory.
    try remove(dest)
    let source = name == "noitaforge_telemetry" ? "tools/telemetry" : "tools/" + name
    try treeCopy(path(source), dest, excluding: false)
    guard exists(save) else { print("\(name): installed but no save at \(save); enable after first launch"); return }
    var xml = try String(contentsOfFile: save, encoding: .utf8)
    if preserveDisabled && xml.contains("enabled=\"0\" name=\"\(name)\"") {
        print("\(name): left disabled as set in save"); return
    }
    if xml.contains("name=\"\(name)\"") {
        for n in ["0", "1"] {
            xml = xml.replacingOccurrences(of: "<Mod enabled=\"\(n)\" name=\"\(name)\"",
                                          with: "<Mod enabled=\"1\" name=\"\(name)\"")
        }
    } else {
        xml = xml.replacingOccurrences(of: "</Mods>", with: "  <Mod enabled=\"1\" name=\"\(name)\" settings_fold_open=\"0\" workshop_item_id=\"0\" >\n  </Mod>\n</Mods>")
    }
    try xml.write(toFile: save, atomically: true, encoding: .utf8)
}
func package(_ args: [String], output: String? = nil) throws {
    var build = true, bundle = false, setup = false, fps = false, telemetry = false
    var positional: [String] = []
    for arg in args {
        switch arg {
        case "--no-build": build = false
        case "--bundle-pipeline": bundle = true
        case "--setup-app": setup = true; bundle = true
        case "--fps": fps = true
        case "--telemetry": fps = true; telemetry = true
        default:
            if arg.hasPrefix("-") { throw fail("unknown option \(arg)") }
            positional.append(arg)
        }
    }
    guard positional.count <= 1 else { throw fail("usage: package [options] [install dir]") }
    let home = env["HOME"] ?? ""
    let support = home + "/Library/Application Support/noitaforge"
    let configured = env["NOITAFORGE_GAME_DIR"]!
    var src = path(positional.first ?? configured)
    let app = path(output ?? env["NOITAFORGE_APP"].flatMap { $0.isEmpty ? nil : $0 } ?? "build/NoitaForge.app")
    var gameBuild = "", exeHash = ""
    if !setup {
        exeHash = try sha(src + "/noita.exe")
        switch exeHash {
        case "f0f5ffd1c64558663ac7cffaf689f4899732a56494c3530b806bf3357d094363": gameBuild = "GOG"
        case "808d2a0ab51ea0b46e9ad2aeb3327a4b0ce3feae04f32ba26326bf585b5779bd": gameBuild = "Steam"
        default: throw fail("\(src)/noita.exe is not a supported build")
        }
        guard try sha(src + "/msvcp120.dll") == "87c42ca155473e4e71857d03497c8cbc28fa8ff7f2c8d72e8a1f39b71078f608",
              exists(src + "/data/data.wak") else { throw fail("unsupported or incomplete install at \(src)") }
        src = URL(fileURLWithPath: src).resolvingSymlinksInPath().path
    }
    if exists(app) {
        let plistPath = app + "/Contents/Info.plist"
        let dict = NSDictionary(contentsOfFile: plistPath)
        guard dict?["NoitaForgeGameDir"] != nil || dict?["NoitamacGameDir"] != nil else {
            throw fail("refusing to overwrite \(app): not made by this packager")
        }
    }
    if build && !setup {
        let stamp = path("build/noita/exe.sha256")
        let old = (try? String(contentsOfFile: stamp, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)) ?? ""
        if old != exeHash { try remove(path("build/noita")) }
        try write(stamp, exeHash + "\n")
        try bootstrap("engine")
        var e = env; e["NOITAFORGE_GAME_DIR"] = src
        let buildArgs = (env["NOITAFORGE_BUILD_ARGS"] ?? "").split(whereSeparator: { $0.isWhitespace }).map(String.init)
        _ = try run(path("build/engine"), ["build"] + buildArgs, environment: e)
    }
    if !setup && !executable(path("build/noitaforge")) { throw fail("build/noitaforge is missing (run without --no-build)") }
    try ensureGUI()
    let temp = app + ".tmp." + UUID().uuidString
    defer { try? remove(temp) }
    let c = temp + "/Contents", resources = c + "/Resources", frameworks = c + "/Frameworks"
    try mkdir(c + "/MacOS"); try mkdir(frameworks); try mkdir(resources)
    var sdl = ""
    if setup {
        let prefix = try run("brew", ["--prefix", "sdl2"], capture: true)
        let libs = try fm.contentsOfDirectory(atPath: prefix + "/lib").filter { $0.hasPrefix("libSDL2") && $0.hasSuffix(".dylib") }.sorted()
        guard let first = libs.first else { throw fail("SDL2 dylib not found") }
        sdl = prefix + "/lib/" + first
        let flags = try run("sdl2-config", ["--cflags"], capture: true)
        guard let include = flags.split(whereSeparator: { $0.isWhitespace }).first(where: { $0.hasPrefix("-I") }) else { throw fail("SDL include not found") }
        let includeDir = URL(fileURLWithPath: String(include.dropFirst(2))).resolvingSymlinksInPath().path
        try treeCopy(includeDir, resources + "/pipeline/sdl/include", excluding: false)
        try copy(sdl, resources + "/pipeline/sdl/lib/libSDL2.dylib", resolve: true)
    } else {
        try copy(path("build/noitaforge"), c + "/MacOS/noitaforge-game")
        let lines = try run("otool", ["-L", path("build/noitaforge")], capture: true).components(separatedBy: .newlines)
        guard let line = lines.first(where: { $0.contains("libSDL2") }), let lib = line.split(whereSeparator: { $0.isWhitespace }).first else { throw fail("SDL2 dependency not found") }
        sdl = String(lib)
    }
    let sdlName = (sdl as NSString).lastPathComponent
    try patchDylib(sdl, frameworks + "/" + sdlName, "@executable_path/../Frameworks/" + sdlName)
    if !setup { _ = try run("install_name_tool", ["-change", sdl, "@executable_path/../Frameworks/" + sdlName, c + "/MacOS/noitaforge-game"]) }
    let strings = try run("strings", [sdl], capture: true)
    if strings.contains("@loader_path/libSDL3.dylib") {
        var sdl3 = (sdl as NSString).deletingLastPathComponent + "/libSDL3.dylib"
        if !exists(sdl3) { sdl3 = try run("brew", ["--prefix", "sdl3"], capture: true) + "/lib/libSDL3.dylib" }
        guard exists(sdl3) else { throw fail("SDL2 requires SDL3, but SDL3 was not found") }
        try patchDylib(sdl3, frameworks + "/libSDL3.dylib", "@loader_path/libSDL3.dylib")
    }
    if !setup && gameBuild == "Steam" && exists(path("build/steam_api/libsteam_api.dylib")) {
        try copy(path("build/steam_api/libsteam_api.dylib"), frameworks + "/libsteam_api.dylib")
    }
    if !setup {
        let candidates = ((try? fm.contentsOfDirectory(atPath: src)) ?? []).filter { $0.hasPrefix("goggame-") && $0.hasSuffix(".ico") }.sorted().map { src + "/" + $0 }
            + (((try? fm.contentsOfDirectory(atPath: src + "/app")) ?? []).filter { $0.hasPrefix("goggame-") && $0.hasSuffix(".ico") }.sorted().map { src + "/app/" + $0 })
            + [src + "/data/icon.bmp"]
        if let icon = candidates.first(where: exists) {
            _ = try run("sips", ["-z", "256", "256", "-s", "format", "icns", icon, "--out", resources + "/Noita.icns"], allowFailure: true)
        }
    }
    try copy(path("build/native/Launcher"), c + "/MacOS/NoitaForge")
    if !setup && !bundle {
        for name in ["fmodprobe", "engines_write"] { try copy(path("build/native/" + name), c + "/MacOS/" + name) }
    }
    if !setup { try write(resources + "/baked-game-dir", src) }
    if fps { try write(resources + "/baked-env", "NOITAFORGE_FPS=1\n") }
    for (source, dest) in [("assets/NoitaForge.icns", "NoitaForge.icns"), ("assets/icon-source.png", "AppIcon.png")] {
        if exists(path(source)) { try copy(path(source), resources + "/" + dest) }
    }
    if bundle {
        let pipeline = resources + "/pipeline"
        for item in ["tools", "runtime", "docs", "engine", "pyproject.toml", "uv.lock", "third_party"] {
            try treeCopy(path(item), pipeline + "/" + item, excluding: true)
        }
        for file in try fm.contentsOfDirectory(atPath: pipeline + "/tools") where file.hasSuffix(".sh") {
            let p = pipeline + "/tools/" + file
            let a = try fm.attributesOfItem(atPath: p)
            let mode = (a[.posixPermissions] as? NSNumber)?.intValue ?? 0o644
            try fm.setAttributes([.posixPermissions: mode | 0o111], ofItemAtPath: p)
        }
        try ensureBuildDriver()
        try ensureEngine()
        if !exists(path("build/capstone/lib/libcapstone.a")) { try bootstrap("engine") }
        try copy(path("build/engine"), pipeline + "/build/engine")
        try copy(path("build/capstone/lib/libcapstone.a"), pipeline + "/build/capstone/lib/libcapstone.a")
        try treeCopy(path("third_party/capstone/include/capstone"), pipeline + "/third_party/capstone/include/capstone", excluding: false)
        for name in ["build", "wizard", "Launcher", "fmodprobe", "engines_write", "steam-sync-wrapper", "noitaforge-save"] {
            try copy(path("build/native/" + name), pipeline + "/build/native/" + name)
        }
        // P1.1: the vendored Steamworks dylib rides the pipeline too (the
        // launcher's second-choice NOITAFORGE_STEAM target), signed like
        // every other bundled binary.
        if exists(path("build/steam_api/libsteam_api.dylib")) {
            try mkdir(pipeline + "/build/steam_api")
            try copy(path("build/steam_api/libsteam_api.dylib"), pipeline + "/build/steam_api/libsteam_api.dylib")
            try sign(pipeline + "/build/steam_api/libsteam_api.dylib")
        }
        if !executable(path("build/native/innoextract")) { try bootstrap("innoextract") }
        for name in ["innoextract", "libzstd.1.dylib"] {
            try copy(path("build/native/" + name), pipeline + "/build/native/" + name, resolve: true)
        }
    }
    if setup {
        // The SwiftUI Setup app was replaced by the NSH companion (app/) and
        // removed; the setup-app bundle now ships the native helpers and the
        // headless wizard only. The NSH face is packaged by `package nsh`.
        do { try bootstrap("gui") } catch { print("warning: native build failed: \(error)") }
    }
    let tag0 = try run("git", ["describe", "--tags", "--abbrev=0"], capture: true, allowFailure: true)
    let tag = tag0.isEmpty ? "0" : (tag0.hasPrefix("v") ? String(tag0.dropFirst()) : tag0)
    let commit = try run("git", ["rev-parse", "--short", "HEAD"], capture: true)
    let plist: [String: Any] = ["CFBundleExecutable": "NoitaForge", "CFBundleIdentifier": "local.noitaforge.NoitaForge",
        "CFBundleName": "NoitaForge", "CFBundleIconFile": "NoitaForge", "CFBundleDisplayName": "NoitaForge",
        "CFBundlePackageType": "APPL", "CFBundleShortVersionString": tag, "CFBundleVersion": commit,
        "LSMinimumSystemVersion": "26.0", "LSApplicationCategoryType": "public.app-category.games",
        "NSHighResolutionCapable": true, "NoitaForgeGameDir": setup ? "" : src]
    let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    try plistData.write(to: URL(fileURLWithPath: c + "/Info.plist"))
    for name in try fm.contentsOfDirectory(atPath: frameworks).filter({ $0.hasSuffix(".dylib") }).sorted() { try sign(frameworks + "/" + name) }
    if !setup { try sign(c + "/MacOS/noitaforge-game") }
    try sign(temp)
    try remove(app)
    try fm.moveItem(atPath: temp, toPath: app)
    print("\(app): game \(src) (\(gameBuild)), FMOD no")
    let save = support + "/AppData/LocalLow/Nolla_Games_Noita/save00/mod_config.xml"
    if telemetry { try installMod("noitaforge_telemetry", src, save, preserveDisabled: false) }
    if !setup { try installMod("noitaforge_engines", src, save, preserveDisabled: true) }
    let xml = (try? String(contentsOfFile: save, encoding: .utf8)) ?? ""
    for m in ["perfbench", "seedprint"] where exists(src + "/mods/" + m) && xml.contains("<Mod enabled=\"1\" name=\"\(m)\"") {
        print("warning: \(m) mod is enabled")
    }
}
func packageNSH() throws {
    let out = path("build/nsh")
    let dest = out + "/NoitaForge.app"
    let id = "local.noitaforge.NoitaForgeCompanion"
    if exists(dest), NSDictionary(contentsOfFile: dest + "/Contents/Info.plist")?["CFBundleIdentifier"] as? String != id {
        throw fail("refusing to overwrite \(dest): not an NSH NoitaForge bundle")
    }

    let stage = out + "/.package." + UUID().uuidString
    try mkdir(stage)
    defer { try? remove(stage) }
    let native = stage + "/native.app"
    try bootstrap("gui")
    try package(["--setup-app"], output: native)
    _ = try run("nsh", ["package", "app", "--target", "macos", "--icon", "assets/icon-source.png", "--out", stage])

    let app = stage + "/NoitaForge.app"
    let contents = app + "/Contents"
    let infoURL = URL(fileURLWithPath: contents + "/Info.plist")
    let infoData = try Data(contentsOf: infoURL)
    guard var info = try PropertyListSerialization.propertyList(from: infoData, options: [], format: nil) as? [String: Any] else {
        throw fail("the NSH bundle has invalid application metadata")
    }
    info["LSMultipleInstancesProhibited"] = true
    try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: infoURL)

    // `nsh package` writes app.json from the package header (name, id,
    // version) and drops the manifest's other engine-read keys; the engine
    // reads `application` (quitMode: closing the last window quits) and
    // `window` from it, so carry them over before signing.
    let manifest = try JSONSerialization.jsonObject(
        with: Data(contentsOf: URL(fileURLWithPath: path("app/nsh.json")))
    ) as? [String: Any]
    let appJSON = app + "/Contents/Resources/nsh/app.json"
    var packaged = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: appJSON))) as? [String: Any] ?? [:]
    for key in ["window", "application", "schemes", "links", "fileTypes", "dataDir", "logDir", "appearance", "activationPolicy", "icon"] {
        if let value = manifest?[key] { packaged[key] = value }
    }
    try JSONSerialization.data(withJSONObject: packaged, options: [.sortedKeys]).write(to: URL(fileURLWithPath: appJSON))

    let launcher = contents + "/MacOS/NoitaForge"
    let runner = launcher + ".bin"
    try fm.moveItem(atPath: launcher, toPath: runner)
    _ = try run("xcrun", ["swiftc", "tools/nsh_launcher.swift", "-o", launcher])
    for helper in ["wizard", "noitaforge-save", "noitaforge-cloudfetch", "engines_write", "fmodprobe", "steam-sync-wrapper"] {
        try copy(path("build/native/" + helper), contents + "/MacOS/" + helper)
    }
    try copy(native + "/Contents/Resources/pipeline", contents + "/Resources/pipeline")
    try copy(native + "/Contents/Frameworks", contents + "/Frameworks")
    try sign(runner)
    try sign(app)
    _ = try run("codesign", ["--verify", "--deep", "--strict", app])

    if exists(dest) {
        guard renameatx_np(AT_FDCWD, app, AT_FDCWD, dest, UInt32(RENAME_SWAP)) == 0 else {
            throw fail("could not replace \(dest): \(String(cString: strerror(errno)))")
        }
    } else {
        try fm.moveItem(atPath: app, toPath: dest)
    }
    print(dest)
}

func dmg(_ args: [String]) throws {
    guard (1...2).contains(args.count) else { throw fail("usage: package dmg <path-to-.app> [out.dmg]") }
    guard env["GITHUB_ACTIONS"] == "true" || env["NOITAFORGE_ALLOW_LOCAL_DMG"] == "1" else {
        throw fail("local DMG creation needs NOITAFORGE_ALLOW_LOCAL_DMG=1 (Forcepoint DLP intermittently intercepts hdiutil; CI builds by default)")
    }
    let app = path(args[0]), out = path(args.count == 2 ? args[1] : "build/NoitaForge-setup.dmg")
    guard exists(app) else { throw fail("no app bundle at \(app)") }
    let stage = fm.temporaryDirectory.appendingPathComponent("noitaforge-dmg-" + UUID().uuidString).path
    try mkdir(stage)
    defer { try? remove(stage) }
    try copy(app, stage + "/" + (app as NSString).lastPathComponent)
    try write(stage + "/READ ME FIRST.txt", """
    Noita via noitaforge -- first run
    ===============================

    This app is NOT signed with an Apple Developer ID. The first time you open it:
    right-click (or control-click) the app in Finder and choose "Open", then "Open"
    again in the dialog. macOS only asks this once.

    What happens on first run
    -------------------------
    A setup wizard walks you through it one step at a time:

      1. game files   YOUR licensed copy of Noita's Windows files: a Steam console
                      copy (download_app_depots 881100, depot_881101) or a GOG
                      offline installer unpacked with innoextract. The app never
                      ships game files; it builds the runtime from your copy.
      2. sound        FMOD, a one-time download from fmod.com (free account).
                      Its licence blocks us from bundling it.
      3. steam        included: the Steamworks runtime dylib ships with the
                      app — no download step. Achievements and the in-game
                      overlay need a logged-in Steam client; skipping plays
                      fully offline.
      4. build        lifts and compiles the runtime from your files (a few minutes).
      5. install      Noita lands in your Applications folder as its own app, with
                      the game's own icon.

    After that it is just a game: launch it normally. Mod presets, save snapshots
    and the fps counter live in the bundled CLI (Contents/Resources/pipeline/tools/
    noitaforge.swift); everything the wizard runs is a readable tool.
    """ + "\n")
    _ = try run("hdiutil", ["create", "-volname", "Noita (noitaforge)", "-srcfolder", stage, "-ov", "-format", "UDZO", out])
    print(out)
}
do {
    let args = Array(CommandLine.arguments.dropFirst())
    switch args.first {
    case "dmg": try dmg(Array(args.dropFirst()))
    case "nsh":
        guard args.count == 1 else { throw fail("usage: swift tools/package.swift nsh") }
        try packageNSH()
    default: try package(args)
    }
} catch {
    fputs("package: \(error.localizedDescription)\n", stderr)
    exit(1)
}
