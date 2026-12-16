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
func sign(_ p: String) throws { try run("codesign", ["-s", "-", "-f", p]) }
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
func engine(_ args: [String]) throws {
    guard args.isEmpty || args == ["--clean"] else { throw fail("usage: build engine [--clean]") }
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
    let key = try sourceKey(sources, combined: combined)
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
    try buildIfChanged("build/gui/Setup", sources: ["tools/setup_gui/SetupApp.swift", "tools/cloudfetch_core.swift", "tools/save_core.swift", "tools/bench_core.swift", "tools/settings_resolver.swift"], combined: true, swiftFlags: ["-parse-as-library"])
    for (name, src) in [("wizard", "tools/wizard.swift"), ("Launcher", "tools/launcher.swift")] {
        try buildIfChanged("build/native/" + name, sources: [src, "tools/settings_resolver.swift"], combined: true, staged: true)
    }
    for name in ["fmodprobe", "engines_write"] {
        try buildIfChanged("build/native/" + name, sources: ["tools/" + name + ".c"], combined: false, c: true)
    }
    try buildIfChanged("build/native/noitaforge-mod", sources: ["tools/mod.swift"], combined: false)
    try buildIfChanged("build/native/noitaforge-cloudfetch", sources: ["tools/cloudfetch_core.swift", "tools/cloudfetch.swift"], combined: true, swiftFlags: ["-parse-as-library"])
    try buildIfChanged("build/native/noitaforge-save", sources: ["tools/save_core.swift", "tools/save.swift"], combined: true, swiftFlags: ["-parse-as-library"])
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
do {
    let args = Array(CommandLine.arguments.dropFirst())
    switch args.first {
    case "engine": try engine(Array(args.dropFirst()))
    case "gui": guard args.count == 1 else { throw fail("usage: build gui") }; try gui()
    case "innoextract": guard args.count == 1 else { throw fail("usage: build innoextract") }; try innoextract()
    default: throw fail("usage: build engine [--clean] | gui | innoextract")
    }
} catch {
    fputs("build: \(error.localizedDescription)\n", stderr)
    exit(1)
}
