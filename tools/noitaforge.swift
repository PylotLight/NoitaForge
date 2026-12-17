// Single entry point over the toolchain scripts; the usage text is exactly what runs.
// Native Swift migration of tools/noitaforge.sh (the shell original is deleted); replicates verb
// routing, the settings resolver block, capability gates, and env derivation exactly.
import Foundation

func findRoot() -> String {
    let fm = FileManager.default
    var candidates: [String] = []
    let src = #filePath
    let toolsDir = (src as NSString).deletingLastPathComponent
    candidates.append((toolsDir as NSString).deletingLastPathComponent)
    let argv0 = CommandLine.arguments[0]
    let exeDir = (argv0 as NSString).deletingLastPathComponent
    candidates.append((exeDir as NSString).deletingLastPathComponent)
    if exeDir.hasSuffix("native") {
        candidates.append(((exeDir as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent)
    }
    candidates.append(fm.currentDirectoryPath)
    for c in candidates {
        let root = c.hasPrefix("/") ? c : fm.currentDirectoryPath + "/" + c
        if fm.fileExists(atPath: root + "/tools/noitaforge.swift") { return root }  // deletion tranche: native marker only
    }
    return fm.currentDirectoryPath
}

let ROOT = findRoot()
let TOOLS = ROOT + "/tools"
let fm = FileManager.default
let baseEnv = ProcessInfo.processInfo.environment

func eprint(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }
func die(_ msg: String) -> Never {
    eprint("noitaforge: \(msg)")
    exit(1)
}

let usageText = """
tools/noitaforge.swift <command> [args]

BUILD
  build [module ...]      compile the lift pipeline (build/engine build; default: the 4-module
                         artifact noita + msvcp120 + fmod + fmodstudio, cont81)
RUN
  run [game args]         run the game with the given arguments; through ~/Applications/Noita.app when it
                         exists (menu-bar handle "Noita"), else build/noitaforge; NOITAFORGE_RAW=1 forces the
                         raw binary
VERIFY
  test [seed]             full verification gate: tools/check.swift (default: random seed, printed)
  doctor                  dev doctor: deps, game install + pinned sha, saves, app, build freshness
  gsim [flags]            the GPU-sim test harness: poc/gpu-sim/harness.swift — CPU vs Metal
                          exactness gate, median-of-reps timings, visual artifacts under
                          build/gpu-sim/ (record: docs/EXECUTION-MODEL.md)
  gsimfid [flags]         GPU-sim fidelity measurement: poc/gpu-sim/fidelity.swift — GPU sim
                          vs lifted-rule reference drift in seedprint-gate units
                          (tolerated column), artifacts under build/gpu-sim-fidelity/
  gsimgrid [flags]        save-world parser: poc/gpu-sim/savegrid.swift — inventories
                          save00/world petri chunks + framing (grid decode pending petri RE)
BENCH
  bench <install|run|remove> <noitaforge|wine> [out]
                         dev perfbench: install/undo the benchmark mod or run one benchmark
                         against a target (SCENE= and UNCAPPED= pass through as environment)
  batch [scenes] [reps]  dev benchbatch: one big load-aware bench matrix (default
                         jungle, the heaviest resolving scene); medians with min-max,
                         span > 2x flags a row unstable; UNCAPPED / NOITAFORGE_SIM /
                         NOITAFORGE_BIN / PROFILE apply to the whole batch; the perfbench
                         and noitaforge_fps mods run every rep and the [fps] log is
                         captured as an independent source; records in
                         build/benchbatch/<stamp>/results.txt
  ab <a.bin> <b.bin> [n]  dev perfab: interleaved A/B performance comparison of two bins
  prof                  dev perfprof: bucket/thread profile of a benchmark run
                         (SCENE=, UNCAPPED=, SECS=, INTERVAL=, DELAY= env knobs)
  play                  dev playprof: sample a running game (SECS=, INTERVAL= env knobs)
MODS
  mod <command>           build/native/noitaforge-mod (install|remove|enable|disable|list|save-preset|load-preset)
STATE
  snapshot <command>      the whole-save verbs over build/native/noitaforge-save:
                         save|restore|list|delete (the legacy whole-save contract,
                         mapped onto the manager: save=snapshot, restore=restore-all,
                         delete=delete-snapshot; the manager's other verbs pass through)
  cloud <command>         steam-sync-wrapper (test|sync|pull|list|probe|prune|import|export|
                         import-cloud|achievements): sync the save dir through Steam RemoteStorage
                         (app-managed; game must be closed) — achievements lists the game's
                         achievements and their states, read-only
  save <command>          build/native/noitaforge-save (list|validate|snapshot|restore|
                         delete-snapshot|backup|restore-backup): the local save system:
                         validate the save tree, snapshot it, back a slot up (sha256-
                         manifested) and restore (docs/SAVE-SYSTEM.md)
  cloudfetch <command>    build/native/noitaforge-cloudfetch (login|session|list|fetch|import):
                         fetch the legacy Windows-era AutoCloud uploads through Steam's web
                         pages (docs/STEAM-CLOUD-FETCH.md)
  shot [out.png] [delay]  dev screenshot: grab the game window (default build/window.png)
  determinism <command>   tools/determinism.swift (install|remove|diff|run)
PACKAGE
  app [args]             tools/package.swift: wrap build/noitaforge in a Noita.app
DEPENDENCIES (the native wizard runs the whole idempotent sequence; these two verbs
                 only pre-supply the file its steps ask for)
  fmod <installer.dmg>   wizard sound step: extract the FMOD dylibs from a user-owned download
  steam <dylib path>     wizard Steam-features step (repair): replace the vendored libsteam_api.dylib
                         (third_party/steam — the app ships one) with a Steamworks SDK copy
INFO
  env                   print the resolved directories (game, save, profiles, presets, snapshots, backups)
"""

// Run a child inheriting stdout/stderr (or discarding), exit with its status.
func execChild(_ exe: String, _ args: [String], env: [String: String] = ProcessInfo.processInfo.environment, discardStdout: Bool = false, cwd: String? = nil) -> Never {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exe)
    p.arguments = args
    p.environment = env
    if let cwd { p.currentDirectoryURL = URL(fileURLWithPath: cwd) }
    if discardStdout { p.standardOutput = FileHandle.nullDevice }
    try! p.run()
    p.waitUntilExit()
    exit(p.terminationStatus)
}

func runDiscarding(_ exe: String, _ args: [String]) -> Int32 {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exe)
    p.arguments = args
    p.environment = baseEnv
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    try! p.run()
    p.waitUntilExit()
    return p.terminationStatus
}

func ensureBuilt(_ exe: String, _ verb: String) {
    // cont-deletion: build via Terra's Swift driver (was bash build_setup_gui.sh/build_engine.sh)
    if !fm.isExecutableFile(atPath: exe) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["swift", ROOT + "/tools/build.swift", verb]
        p.environment = baseEnv
        p.currentDirectoryURL = URL(fileURLWithPath: ROOT)
        p.standardOutput = FileHandle.nullDevice
        try! p.run()
        p.waitUntilExit()
        if p.terminationStatus != 0 { exit(p.terminationStatus) }
    }
}

// Cont55 lifted capability gate: module gen dirs + executable are NOT enough
// — the binary must carry the capability marker (pre-cont55 binaries fail
// here with an honest reason instead of a late routing failure).
func liftedFailReason() -> String? {
    if !dirExists(ROOT + "/build/fmod/gen") || !dirExists(ROOT + "/build/fmodstudio/gen") || !fm.isExecutableFile(atPath: ROOT + "/build/noitaforge") {
        return "4-module artifact missing (build/fmod/gen + build/fmodstudio/gen + build/noitaforge)"
    }
    let marker = Data("NOITAFORGE_LIFTED_FMOD_CAPABLE_V1".utf8)
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: ROOT + "/build/noitaforge")),
          data.range(of: marker) != nil else {
        return "binary lacks lifted capability marker NOITAFORGE_LIFTED_FMOD_CAPABLE_V1 (pre-cont55 binary; rebuild the 4-module artifact)"
    }
    return nil
}
func dirExists(_ p: String) -> Bool {
    var isDir: ObjCBool = false
    return fm.fileExists(atPath: p, isDirectory: &isDir) && isDir.boolValue
}

func detectHome() -> String { baseEnv["HOME"] ?? "" }
func home2(_ h: String) -> String {
    let p = h + "/Library/Application Support/noitaforge/noita"
    guard let raw = try? String(contentsOfFile: p, encoding: .utf8) else { return "" }
    return raw.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "")
}
func openExe() -> String {
    for dir in (baseEnv["PATH"] ?? "/usr/bin:/bin").split(separator: ":") {
        let cand = String(dir) + "/open"
        if fm.isExecutableFile(atPath: cand) { return cand }
    }
    return "/usr/bin/open"
}

// Cont85 wiring: dev94 verbs live in tools/dev.swift (Ember-D logic; routing only here).
// Binary at build/native/dev when the build pattern has produced it; otherwise the
// swift interpreter on the source (dev.swift roots itself from cwd).
func devVerb(_ verb: String, _ args: [String]) -> Never {
    let bin = ROOT + "/build/native/dev"
    if !fm.isExecutableFile(atPath: bin) { ensureBuilt(bin, "gui") }
    if fm.isExecutableFile(atPath: bin) { execChild(bin, [verb] + args) }
    execChild("/usr/bin/env", ["swift", ROOT + "/tools/dev.swift", verb] + args, cwd: ROOT)
}
func nativeBinary(_ name: String, _ args: [String]) -> Never {
    let bin = ROOT + "/build/native/" + name
    if !fm.isExecutableFile(atPath: bin) { ensureBuilt(bin, "gui") }
    if !fm.isExecutableFile(atPath: bin) {
        die("\(name) binary missing (build/native/\(name)); rebuild via tools/build.swift gui")
    }
    execChild(bin, args)
}

let allArgs = Array(CommandLine.arguments.dropFirst())
guard let cmd = allArgs.first else {
    print(usageText)
    exit(2)
}
let rest = Array(allArgs.dropFirst())

switch cmd {
case "build":
    ensureBuilt(ROOT + "/build/engine", "engine")
    let p = Process()
    p.executableURL = URL(fileURLWithPath: ROOT + "/build/engine")
    p.arguments = ["build"] + rest
    p.environment = baseEnv
    p.currentDirectoryURL = URL(fileURLWithPath: ROOT)
    try! p.run()
    p.waitUntilExit()
    exit(p.terminationStatus)

case "run":
    if !fm.isExecutableFile(atPath: ROOT + "/build/noitaforge") {
        die("nothing built yet: run 'tools/noitaforge.swift build' first")
    }
    let home = baseEnv["HOME"] ?? ""
    let app = home + "/Applications/Noita.app"
    let rawSet = baseEnv["NOITAFORGE_RAW"] != nil && !(baseEnv["NOITAFORGE_RAW"] ?? "").isEmpty
    if dirExists(app) && !rawSet {
        eprint("noitaforge: launching \(app) (menu-bar handle \"Noita\"); NOITAFORGE_RAW=1 runs build/noitaforge directly")
        // pass 32: forward explicit overrides; the installed launcher itself reads saved
        // settings fresh at launch. Cont55: private derived keys (AUDIO_MODE/AUDIO_SOFT/
        // NATIVE_AUDIO_OUT) are NEVER forwarded — the launcher resolver clears+rederives.
        var openArgs: [String] = []
        for kv in ["NOITAFORGE_AUDIO", "NOITAFORGE_GL", "NOITAFORGE_FMOD", "NOITAFORGE_GAME_DIR"] {
            if let v = baseEnv[kv], !v.isEmpty { openArgs += ["--env", "\(kv)=\(v)"] }
        }
        execChild(openExe(), openArgs + [app, "--args"] + rest)
    }
    // Pass 32 raw settings resolver: original env > saved settings > defaults.
    // Literal key=value parse, no evaluation.
    // Cont55: capture this-launch explicit intent, then CLEAR inherited private
    // derived keys — AUDIO_MODE/AUDIO_SOFT are rederived below on EVERY path.
    var env = baseEnv
    let explicitNativeOut = env["NOITAFORGE_NATIVE_AUDIO_OUT"] != nil
    env.removeValue(forKey: "NOITAFORGE_AUDIO_MODE")
    env.removeValue(forKey: "NOITAFORGE_AUDIO_SOFT")
    let settingsPath = home + "/Library/Application Support/noitaforge/settings"
    var savedAudio = ""
    var savedGL = ""
    if let content = try? String(contentsOfFile: settingsPath, encoding: .utf8) {
        let trimSet = CharacterSet(charactersIn: " \t")
        for rawLine in content.components(separatedBy: "\n") {
            var k = rawLine
            var v = ""
            if let eq = rawLine.firstIndex(of: "=") {
                k = String(rawLine[..<eq])
                v = String(rawLine[rawLine.index(after: eq)...])
            }
            v = v.replacingOccurrences(of: "\r", with: "")
            v = v.trimmingCharacters(in: trimSet)
            k = k.trimmingCharacters(in: trimSet)
            switch k {
            case "NOITAFORGE_AUDIO":
                if ["native", "fmod", "lifted-fmod"].contains(v) { savedAudio = v }
                else { eprint("noitaforge: ignoring invalid saved NOITAFORGE_AUDIO=\(v)") }
            case "NOITAFORGE_GL":
                if ["gl", "metal"].contains(v) { savedGL = v }
                else { eprint("noitaforge: ignoring invalid saved NOITAFORGE_GL=\(v)") }
            default:
                break
            }
        }
    }
    var effAudio = env["NOITAFORGE_AUDIO"] ?? ""
    var audioSrc = "default"
    if !(env["NOITAFORGE_AUDIO"] ?? "").isEmpty { audioSrc = "environment" }
    if (env["NOITAFORGE_AUDIO"] ?? "").isEmpty && !savedAudio.isEmpty {
        audioSrc = "saved"
        if savedAudio == "fmod" {
            // probe candidate dirs in order; explicit pin means no substitution.
            var dirs: [String] = []
            if let pin = env["NOITAFORGE_FMOD"], !pin.isEmpty {
                dirs = [pin]
            } else {
                dirs = [ROOT + "/build/fmod_api/lib"]
                if let pipe = env["NOITAFORGE_PIPELINE"], !pipe.isEmpty { dirs.append(pipe + "/build/fmod_api/lib") }
            }
            let probePath = ROOT + "/build/native/fmodprobe"
            let probe = fm.isExecutableFile(atPath: probePath) ? probePath : ""
            effAudio = "native"
            var reason = "no valid FMOD dir"
            if probe.isEmpty {
                // fail closed: without the 2.01.x smoke probe there is no acceptance path.
                reason = "probe helper unavailable"
            } else {
                for d in dirs {
                    if runDiscarding(probe, [d]) == 0 { effAudio = "fmod"; env["NOITAFORGE_FMOD"] = d; break }
                    reason = "probe failed in \(d)"
                }
            }
            if effAudio == "fmod" {
                env["NOITAFORGE_AUDIO_SOFT"] = "fmod"
                eprint("[noitaforge] launch audio: effective=fmod source=saved path=\(env["NOITAFORGE_FMOD"] ?? "")")
            } else {
                env["NOITAFORGE_AUDIO_SOFT"] = "fallback"  // title/Mod Settings read the fallback, not "default"
                eprint("[noitaforge] launch audio: FMOD unavailable: \(reason). Using Native (source=saved)")
            }
        } else if savedAudio == "lifted-fmod" {
            // cont54/55: lifted-fmod needs the verified 4-module artifact; NEVER the Mac-dylib FMODProbe path.
            if let failReason = liftedFailReason() {
                effAudio = "native"
                env["NOITAFORGE_AUDIO_SOFT"] = "fallback"
                eprint("[noitaforge] launch audio: lifted-fmod unavailable: \(failReason). Using Native (source=saved)")
            } else {
                effAudio = "lifted-fmod"
                env["NOITAFORGE_AUDIO_SOFT"] = "lifted-fmod"
                env["NOITAFORGE_AUDIO_MODE"] = "lifted-fmod"
                eprint("[noitaforge] launch audio: effective=lifted-fmod source=saved artifact=\(ROOT)/build")
            }
        } else {
            effAudio = "native"
            env["NOITAFORGE_AUDIO_SOFT"] = "native"  // saved native, distinct from the default in the status model
            eprint("[noitaforge] launch audio: effective=native source=saved")
        }
    }
    // cont81 factory default (no env, no saved): lifted-fmod SOFT, artifact-gated.
    if audioSrc == "default" && effAudio.isEmpty {
        if let failReason = liftedFailReason() {
            effAudio = "native"
            env["NOITAFORGE_AUDIO_SOFT"] = "fallback"
            eprint("[noitaforge] launch audio: lifted-fmod unavailable: \(failReason). Using Native (source=default)")
        } else {
            effAudio = "lifted-fmod"
            env["NOITAFORGE_AUDIO_SOFT"] = "lifted-fmod"
            env["NOITAFORGE_AUDIO_MODE"] = "lifted-fmod"
        }
    }
    if effAudio.isEmpty { effAudio = "native" }
    // cont54/55 hard lifted (env-selected): verified capability required, fail closed honestly.
    if audioSrc == "environment" && effAudio == "lifted-fmod" {
        if let failReason = liftedFailReason() {
            die("lifted-fmod requested via NOITAFORGE_AUDIO but \(failReason); rebuild the 4-module artifact first (fail-closed, no fallback)")
        }
        env["NOITAFORGE_AUDIO_MODE"] = "lifted-fmod"
    }
    if effAudio != "lifted-fmod" { env.removeValue(forKey: "NOITAFORGE_AUDIO_MODE") }  // stale private mode never authorizes
    if audioSrc == "environment" {
        eprint("[noitaforge] launch audio: effective=\(effAudio) source=environment")
    } else if audioSrc == "default" {
        eprint("[noitaforge] launch audio: effective=\(effAudio) source=default")
    }
    var effGL = env["NOITAFORGE_GL"] ?? ""
    if effGL.isEmpty { effGL = savedGL }
    var glSrc = "default"
    if !(env["NOITAFORGE_GL"] ?? "").isEmpty { glSrc = "environment" }
    if (env["NOITAFORGE_GL"] ?? "").isEmpty && !savedGL.isEmpty { glSrc = "saved" }
    if effGL.isEmpty { effGL = "metal" }  // cont81 graphics default flip
    if !effGL.isEmpty { env["NOITAFORGE_GL"] = effGL }
    env["NOITAFORGE_GL_SOURCE"] = glSrc  // private origin for the shared engine status model
    eprint("[noitaforge] launch gl: effective=\(effGL.isEmpty ? "metal" : effGL) source=\(glSrc)")
    // cont54/55 NATIVE_AUDIO_OUT policy: a lifted run never auto-enables it, and a
    // non-explicit (inherited/derived) value is UNSET for lifted. Only a value
    // explicitly present in THIS launch's environment is honored in lifted mode.
    if effAudio == "lifted-fmod" && !explicitNativeOut {
        env.removeValue(forKey: "NOITAFORGE_NATIVE_AUDIO_OUT")
    }
    // native out only for effective native or Mac-FMOD soft fallback.
    if (env["NOITAFORGE_NATIVE_AUDIO_OUT"] ?? "").isEmpty,
       effAudio == "native" || env["NOITAFORGE_AUDIO_SOFT"] == "fallback" || env["NOITAFORGE_AUDIO_SOFT"] == "fmod" {
        env["NOITAFORGE_NATIVE_AUDIO_OUT"] = "1"
    }
    execChild(ROOT + "/build/noitaforge", rest, env: env)

case "test": execChild("/usr/bin/env", ["swift", ROOT + "/tools/check.swift"] + rest, cwd: ROOT)  // cont-deletion: native check driver
case "doctor": devVerb("doctor", rest)
case "bench": devVerb("perfbench", rest)  // cont85: pgo training path rides this internal routing too
case "batch": devVerb("benchbatch", rest)  // one-big-batch load-aware bench matrix
case "ab": devVerb("perfab", rest)
case "prof": devVerb("perfprof", rest)
case "profile": devVerb("profile", rest)
case "vsync": devVerb("ab-vsync", rest)
case "gui-smoke": devVerb("gui-smoke", rest)
case "play": devVerb("playprof", rest)
case "cloud": nativeBinary("steam-sync-wrapper", rest)  // cont85: incl. import/export verbs
case "shot": devVerb("screenshot", rest)
case "determinism": execChild("/usr/bin/env", ["swift", ROOT + "/tools/determinism.swift"] + rest, cwd: ROOT)  // cont85
case "gsim": execChild("/usr/bin/env", ["swift", ROOT + "/poc/gpu-sim/harness.swift"] + rest, cwd: ROOT)  // GPU-sim MVP test suite
case "gsimfid":  // fidelity measurement (script self-builds the -O binary when run interpreted)
    if fm.isExecutableFile(atPath: ROOT + "/build/native/gsim-fidelity") {
        execChild(ROOT + "/build/native/gsim-fidelity", rest, cwd: ROOT)
    }
    execChild("/usr/bin/env", ["swift", ROOT + "/poc/gpu-sim/fidelity.swift"] + rest, cwd: ROOT)
case "gsimgrid":  // save-world petri parser front-end (poc/gpu-sim/savegrid.swift)
    if fm.isExecutableFile(atPath: ROOT + "/build/native/gsim-grid") {
        execChild(ROOT + "/build/native/gsim-grid", rest, cwd: ROOT)
    }
    execChild("/usr/bin/env", ["swift", ROOT + "/poc/gpu-sim/savegrid.swift"] + rest, cwd: ROOT)
case "app": execChild("/usr/bin/env", ["swift", ROOT + "/tools/package.swift"] + rest, cwd: ROOT)  // cont-deletion: native packager
case "engine-parity": nativeBinary("engine-parity", rest)  // cont85 new verb
case "pgo": nativeBinary("pgo", rest)  // cont85 new verb

case "mod":
    ensureBuilt(ROOT + "/build/native/noitaforge-mod", "gui")
    execChild(ROOT + "/build/native/noitaforge-mod", rest)

case "snapshot":
    // Legacy whole-save verbs over the native save manager: save=snapshot,
    // delete=delete-snapshot, restore=restore-all, list=list; else passthrough.
    ensureBuilt(ROOT + "/build/native/noitaforge-save", "gui")
    let sub = rest.first ?? ""
    let subArgs = Array(rest.dropFirst())
    switch sub {
    case "save": execChild(ROOT + "/build/native/noitaforge-save", ["snapshot"] + subArgs)
    case "delete": execChild(ROOT + "/build/native/noitaforge-save", ["delete-snapshot"] + subArgs)
    case "restore":
        guard let first = subArgs.first else { die("snapshot restore: a snapshot name is required") }
        execChild(ROOT + "/build/native/noitaforge-save", ["restore-all", "--from", first] + Array(subArgs.dropFirst()))
    default:
        execChild(ROOT + "/build/native/noitaforge-save", (sub.isEmpty ? [] : [sub]) + subArgs)
    }

case "save":
    ensureBuilt(ROOT + "/build/native/noitaforge-save", "gui")
    execChild(ROOT + "/build/native/noitaforge-save", rest)

case "cloudfetch":
    ensureBuilt(ROOT + "/build/native/noitaforge-cloudfetch", "gui")
    execChild(ROOT + "/build/native/noitaforge-cloudfetch", rest)

case "fmod":
    ensureBuilt(ROOT + "/build/native/wizard", "gui")
    guard let dmg = rest.first else {
        eprint("\(CommandLine.arguments[0]): line 308: 1: usage: noitaforge.swift fmod <installer.dmg>")
        exit(1)
    }
    execChild(ROOT + "/build/native/wizard", ["--fmod", dmg])

case "steam":
    ensureBuilt(ROOT + "/build/native/wizard", "gui")
    guard let dylib = rest.first else {
        eprint("\(CommandLine.arguments[0]): line 312: 1: usage: noitaforge.swift steam <dylib>")
        exit(1)
    }
    execChild(ROOT + "/build/native/wizard", ["--steam-dylib", dylib])

case "env":
    // env-contract resolution (repo root = pwd at source time).
    let pwd = fm.currentDirectoryPath
    var gameDir = baseEnv["NOITAFORGE_GAME_DIR"] ?? ""
    if gameDir.isEmpty { gameDir = baseEnv["NOITA_DIR"] ?? "" }  // cont85: empty GAME_DIR falls through (env.sh :- semantics)
    if gameDir.isEmpty {
        let recorded = home2(detectHome())
        gameDir = recorded
    }
    if gameDir.isEmpty { gameDir = detectHome() + "/Library/Application Support/noitaforge/game" }
    if !gameDir.hasPrefix("/") { gameDir = pwd + "/" + gameDir }
    var saveDir = baseEnv["NOITAFORGE_SAVE"] ?? ""
    if saveDir.isEmpty { saveDir = detectHome() + "/Library/Application Support/noitaforge/AppData/LocalLow/Nolla_Games_Noita" }
    if !saveDir.hasPrefix("/") { saveDir = pwd + "/" + saveDir }
    print("game dir       = \(gameDir)")
    print("save dir       = \(saveDir)")
    print("repo root      = \(pwd)")
    print("test profiles  = \(ROOT)/tools/test-profiles (PROFILE= selects; see tools/test-profiles/)")
    print("mod presets    = \(baseEnv["NOITAFORGE_PRESET_DIR"] ?? (detectHome() + "/Library/Application Support/noitaforge/mod-presets")) (override with NOITAFORGE_PRESET_DIR)")
    print("snapshots      = \(detectHome())/Library/Application Support/noitaforge/snapshots")
    print("backups        = \(detectHome())/Library/Application Support/noitaforge/backups")

default:
    die("unknown command: '\(cmd)' (try 'tools/noitaforge.swift' with no arguments)")
}

