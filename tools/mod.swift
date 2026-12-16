import Foundation
import Darwin

// mod.swift — native port of tools/mod-cli.sh: same verbs, args, output texts
// and exit codes (the usage text below is the spec, reproduced from the sh header).
// mod_config.xml is edited with targeted line scans only — never parsed and
// reserialised — and every rewrite is atomic (temp file in the same dir + rename).
// Env resolution reimplements the tools/former env contract slice inside the tool:
// NOITAFORGE_GAME_DIR / NOITA_DIR, then the recorded ~/Library/Application
// Support/noitaforge/noita file, then the default game dir; NOITAFORGE_SAVE and
// NOITAFORGE_PRESET_DIR override the save and preset dirs.

let fm = FileManager.default

func eprint(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }
func die(_ s: String, _ code: Int32 = 1) -> Never { eprint(s); exit(code) }
func sp(_ n: Int) -> String { String(repeating: " ", count: n) }

// MARK: - usage (verbatim from mod-cli.sh lines 2-22, '#' stripped as its sed does)

let USAGE_LINES: [String] = [
    "Mod management: copy mod directories into the game, flip their enabled flag in each",
    "save slot's mod_config.xml, and keep named presets of the on/off set.",
    "",
    "The on/off flags live per save slot: <save dir>/save<N>/mod_config.xml holds one",
    "<Mod enabled=\"[01]\" name=\"...\" ...> element per mod (attribute order: enabled first,",
    "then name, as the game writes them). save_shared/config.xml has no mod list; this tool",
    "never touches the sandbox flag there.",
    "",
    "Presets are plain \"<mod name>: <0|1>\" lines under",
    "~/Library/Application Support/noitaforge/mod-presets (override with $NOITAFORGE_PRESET_DIR).",
    "",
    "  tools/mod-cli.sh <command> [args]",
    "",
    "Commands:",
    "  install <mod-src> [<mod-name>]" + sp(3) + "copy a mod directory into <game dir>/mods/<name>",
    "  remove <mod-name>" + sp(15) + "delete the mod directory and its entry in every save slot",
    "  enable <mod-name>" + sp(14) + "set its enabled flag in every save slot",
    "  disable <mod-name>" + sp(13) + "clear its enabled flag in every save slot",
    "  save-preset [preset-name]" + sp(5) + "write the current on/off set to a preset",
    "  load-preset <preset-name>" + sp(5) + "apply a preset to every save slot",
    "  list" + sp(24) + "installed mods, per-slot flags and presets",
]

func usage() -> Never {
    FileHandle.standardOutput.write(Data((USAGE_LINES.joined(separator: "\n") + "\n").utf8))
    exit(2)
}

// MARK: - env resolution (the former env contract slice; relative values are cwd-relative)

func nonEmpty(_ s: String?) -> String? {
    guard let s = s, !s.isEmpty else { return nil }
    return s
}

let processEnv = ProcessInfo.processInfo.environment
let homeDir: String = nonEmpty(processEnv["HOME"]) ?? NSHomeDirectory()
let cwdPath = fm.currentDirectoryPath // sh: _noitaforge_root="$(pwd)" at source time

func recordedGameDir() -> String { // tr -d '\r\n' on the wizard's one-line file
    let p = homeDir + "/Library/Application Support/noitaforge/noita"
    guard let s = try? String(contentsOfFile: p, encoding: .utf8) else { return "" }
    var r = ""
    for sc in s.unicodeScalars where sc != "\r" && sc != "\n" { r.unicodeScalars.append(sc) } // scalars: "\r\n" is one Character
    return r
}

func rebaseIfRelative(_ p: String) -> String { p.hasPrefix("/") ? p : cwdPath + "/" + p }

var gameDirValue = nonEmpty(processEnv["NOITAFORGE_GAME_DIR"]) ?? nonEmpty(processEnv["NOITA_DIR"]) ?? recordedGameDir()
if gameDirValue.isEmpty { gameDirValue = homeDir + "/Library/Application Support/noitaforge/game" }
let GAME_DIR = rebaseIfRelative(gameDirValue)
let SAVE_DIR = rebaseIfRelative(nonEmpty(processEnv["NOITAFORGE_SAVE"]) ?? homeDir + "/Library/Application Support/noitaforge/AppData/LocalLow/Nolla_Games_Noita")
let PRESET_DIR = nonEmpty(processEnv["NOITAFORGE_PRESET_DIR"]) ?? homeDir + "/Library/Application Support/noitaforge/mod-presets"

// MARK: - small helpers

func isValidName(_ s: String) -> Bool { // exactly [A-Za-z0-9._-]; empty passes, as the sh case pattern does
    for c in s {
        guard let a = c.asciiValue else { return false }
        let ok = (a >= 48 && a <= 57) || (a >= 65 && a <= 90) || (a >= 97 && a <= 122) || c == "." || c == "_" || c == "-"
        if !ok { return false }
    }
    return true
}

func bashBasename(_ p: String) -> String { // basename(1) semantics for the argv shapes install accepts
    var s = p
    while s.count > 1 && s.hasSuffix("/") { s.removeLast() }
    if !s.isEmpty && s.allSatisfy({ $0 == "/" }) { return "/" }
    if let idx = s.lastIndex(of: "/") { return String(s[s.index(after: idx)...]) }
    return s
}

func records(_ content: String) -> [String] { // lines the way sed/awk see them (no pseudo-line after a trailing \n)
    if content.isEmpty { return [] }
    var parts = content.components(separatedBy: "\n")
    if content.hasSuffix("\n") { parts.removeLast() }
    return parts
}

func readString(_ path: String) -> String {
    do { return try String(contentsOfFile: path, encoding: .utf8) }
    catch { die("mod-cli: cannot read \(path)") }
}

func writeAtomically(_ path: String, _ content: String) { // temp in the same dir + rename, like the sh tmp.$$ pattern
    let tmp = path + ".tmp." + String(ProcessInfo.processInfo.processIdentifier)
    do {
        try Data(content.utf8).write(to: URL(fileURLWithPath: tmp))
        if let attrs = try? fm.attributesOfItem(atPath: path), let perms = attrs[.posixPermissions] {
            try? fm.setAttributes([.posixPermissions: perms], ofItemAtPath: tmp)
        }
    } catch { die("mod-cli: cannot write \(path)") }
    if Darwin.rename(tmp, path) != 0 {
        try? fm.removeItem(atPath: tmp)
        die("mod-cli: cannot write \(path)")
    }
}

func regularFile(_ p: String) -> Bool {
    guard let attrs = try? fm.attributesOfItem(atPath: p), let t = attrs[.type] as? FileAttributeType else { return false }
    return t == .typeRegular
}

func pathIsDirectory(_ p: String) -> Bool {
    guard let attrs = try? fm.attributesOfItem(atPath: p), let t = attrs[.type] as? FileAttributeType else { return false }
    return t == .typeDirectory
}

func dirEntries(_ dir: String) -> [String] { // sorted, as the sh globs expand
    ((try? fm.contentsOfDirectory(atPath: dir)) ?? []).sorted()
}

func regex(_ pattern: String) -> NSRegularExpression { try! NSRegularExpression(pattern: pattern) }

func escapeRegexLiteral(_ s: String) -> String {
    var r = ""
    for c in s {
        switch c {
        case "\\", ".", "^", "$", "|", "?", "*", "+", "(", ")", "[", "]", "{", "}": r.append("\\")
        default: break
        }
        r.append(c)
    }
    return r
}

func firstMatch(_ re: NSRegularExpression, _ line: String) -> NSTextCheckingResult? {
    let ns = line as NSString
    return re.firstMatch(in: line, options: [], range: NSRange(location: 0, length: ns.length))
}

// MARK: - mod_config.xml state (targeted scans; attribute order enabled-then-name, as the game writes it)

func slotEntriesWithConfig() -> [String] { // save*/ dirs that have a mod_config.xml, glob order
    dirEntries(SAVE_DIR).filter { $0.hasPrefix("save") && regularFile(SAVE_DIR + "/" + $0 + "/mod_config.xml") }
}

func slotConfigPaths() -> [String] { slotEntriesWithConfig().map { SAVE_DIR + "/" + $0 + "/mod_config.xml" } }

func requireConfigs() {
    if slotConfigPaths().isEmpty {
        die("mod-cli: no save with a mod_config.xml found (launch the game once, or set $NOITAFORGE_SAVE)")
    }
}

// Deliberate divergences from mod-cli.sh, sanctioned by build/modkit-scope.md §1
// (unreachable on game-written configs; candidates for the post-parity hardening):
// sh's set_flag branch tests presence with grep 'name="X"' (any attribute order),
// then seds enabled-first; the port uses the single <Mod enabled name> definition.
// Sh also interpolates X unescaped into its grep/sed/awk patterns ('.' wildcards
// there); the port escapes it, so names always match literally.

// get_flag: sed 's:.*<Mod[ws]+enabled="([01])"[ws]+name="NAME".*:\1:p' | head -1
func getFlag(_ content: String, _ name: String) -> String {
    let re = regex(".*<Mod\\s+enabled=\"([01])\"\\s+name=\"\(escapeRegexLiteral(name))\"")
    for line in records(content) {
        if let m = firstMatch(re, line) { return (line as NSString).substring(with: m.range(at: 1)) }
    }
    return ""
}

// config names: sed -nE 's:.*[ws]name="([^"]+)".*:\1:p' per line, in file order
func configNames(_ content: String) -> [String] {
    let re = regex(".*\\sname=\"([^\"]+)\"")
    var out: [String] = []
    for line in records(content) {
        if let m = firstMatch(re, line) { out.append((line as NSString).substring(with: m.range(at: 1))) }
    }
    return out
}

// set_flag's per-file pass: rewrite only the enabled digit of the first matching
// <Mod ... name="NAME"> on each line; when absent and enabling, insert the exact
// element string in place of </Mods> (first occurrence per line, as the sh sed does).
func applySetFlag(_ content: String, _ flag: String, _ name: String) -> (newContent: String, matched: Bool) {
    let reDigit = regex("<Mod\\s+enabled=\"([01])\"\\s+name=\"\(escapeRegexLiteral(name))\"")
    let parts = content.components(separatedBy: "\n")
    var matched = false
    var out: [String] = []
    out.reserveCapacity(parts.count)
    for line in parts {
        if let m = firstMatch(reDigit, line) {
            matched = true
            out.append((line as NSString).replacingCharacters(in: m.range(at: 1), with: flag))
        } else {
            out.append(line)
        }
    }
    if matched { return (out.joined(separator: "\n"), true) }
    if flag != "1" { return (content, false) }
    let insert = "  <Mod enabled=\"1\" name=\"\(name)\" settings_fold_open=\"0\" workshop_item_id=\"0\" >\n  </Mod>\n</Mods>"
    var out2: [String] = []
    out2.reserveCapacity(parts.count)
    for line in parts {
        let ns = line as NSString
        let r = ns.range(of: "</Mods>")
        if r.location != NSNotFound {
            out2.append(ns.replacingCharacters(in: r, with: insert))
        } else {
            out2.append(line)
        }
    }
    return (out2.joined(separator: "\n"), false)
}

var setFlagChanges = 0

func setFlag(_ flag: String, _ name: String) {
    guard isValidName(name) else { die("mod-cli: invalid mod name: '\(name)'") }
    let cfgs = slotConfigPaths()
    guard !cfgs.isEmpty else { die("mod-cli: no slot configs were found; nothing changed") }
    var changes = 0
    for cfg in cfgs {
        let content = readString(cfg)
        let r = applySetFlag(content, flag, name)
        if r.matched || flag == "1" { changes += 1 } // the sh counts the enable-insert attempt per config too
        if r.newContent != content { writeAtomically(cfg, r.newContent) }
    }
    setFlagChanges = changes
}

// remove's awk pass, state machine and all: drop the opening <Mod ... name="NAME">-only
// line, then the next line iff it ends the pair (</Mod> plus optional whitespace).
func removeElement(_ content: String, _ name: String) -> String {
    let openRe = regex("^\\s*<Mod\\s[^>]*name=\"\(escapeRegexLiteral(name))\"[^>]*>\\s*$")
    let closeRe = regex("</Mod>\\s*$")
    var skip = false
    var out: [String] = []
    for line in records(content) {
        if firstMatch(openRe, line) != nil { skip = true; continue }
        if skip && firstMatch(closeRe, line) != nil { skip = false; continue }
        skip = false
        out.append(line)
    }
    return out.map { "\($0)\n" }.joined() // awk prints every kept record with a newline
}

func modDirNames() -> [String] { // "mods"/*/ — directories only, dot-dirs excluded by the glob
    let dir = GAME_DIR + "/mods"
    return dirEntries(dir).filter { !$0.hasPrefix(".") && pathIsDirectory(dir + "/" + $0) }
}

func wordSplit(_ s: String) -> [String] { // sh: for name in $names (IFS whitespace splitting)
    s.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" }).map { String($0) }
}

// the union of installed dirs and config-named mods, first-seen order (list and save-preset share it)
func collectUnionNames() -> [String] {
    var names = ""
    func addName(_ n: String) {
        if !(" " + names + " ").contains(" " + n + " ") { names += " " + n }
    }
    for m in modDirNames() { addName(m) }
    for cfg in slotConfigPaths() {
        for n in configNames(readString(cfg)) where !n.isEmpty { addName(n) }
    }
    return wordSplit(names)
}

func padTo28(_ s: String) -> String { s.count >= 28 ? s : s + sp(28 - s.count) } // printf '%-28s'

// MARK: - commands

func cmdList() {
    let dir = GAME_DIR + "/mods"
    print("Mods under \(dir):")
    var found = false
    for name in collectUnionNames() {
        found = true
        var states = ""
        for slot in slotEntriesWithConfig() {
            let flag = getFlag(readString(SAVE_DIR + "/" + slot + "/mod_config.xml"), name)
            states += " \(slot)=\(flag.isEmpty ? "-" : flag)"
        }
        let suffix = states.isEmpty ? "" : " (\(states) )"
        print("  \(padTo28(name))\(suffix)")
    }
    if !found { print("  (none)") }
    print("")
    print("Presets:")
    var foundP = false
    for p in dirEntries(PRESET_DIR) where !p.hasPrefix(".") && regularFile(PRESET_DIR + "/" + p) {
        foundP = true
        print("  \(p)")
    }
    if !foundP { print("  (none)") }
}

func isDotEntry(_ name: String) -> Bool { // the sh glob .[!.]*
    let a = Array(name)
    return a.count >= 2 && a[0] == "." && a[1] != "."
}

func cmdInstall(_ args: [String]) {
    let src = args.count > 0 ? args[0] : ""
    let nameArg = args.count > 1 ? args[1] : ""
    guard !src.isEmpty && pathIsDirectory(src) else {
        eprint("usage: mod-cli install <mod-src> [<mod-name>]")
        exit(2)
    }
    let name = nameArg.isEmpty ? bashBasename(src) : nameArg
    guard isValidName(name) else { die("mod-cli: invalid module name: '\(name)'") }
    let dst = GAME_DIR + "/mods/" + name
    guard !fm.fileExists(atPath: dst) else {
        die("mod-cli: destination already exists: \(dst) (remove it first)")
    }
    do { try fm.createDirectory(atPath: dst, withIntermediateDirectories: true) }
    catch { die("mod-cli: cannot create \(dst)") }
    let all = dirEntries(src)
    let entries = all.filter { !$0.hasPrefix(".") } + all.filter { isDotEntry($0) } // "$src"/* then "$src"/.[!.]*
    for entry in entries {
        let from = src + "/" + entry
        guard fm.fileExists(atPath: from) else { continue } // [ -e ] skips dangling links, as in sh
        do { try fm.copyItem(atPath: from, toPath: dst + "/" + entry) }
        catch { die("mod-cli: cannot copy \(from) to \(dst)/\(entry)") }
    }
    print("Installed module: '\(name)' (copied from \(src); flag untouched, use 'enable' to turn it on)")
}

func cmdRemove(_ args: [String]) {
    let name = args.count > 0 ? args[0] : ""
    guard !name.isEmpty else {
        eprint("usage: mod-cli remove <mod-name>")
        exit(2)
    }
    requireConfigs()
    setFlag("0", name)
    for cfg in slotConfigPaths() {
        let content = readString(cfg)
        let stripped = removeElement(content, name)
        if stripped != content { writeAtomically(cfg, stripped) }
    }
    let dst = GAME_DIR + "/mods/" + name
    var removed = false
    if fm.fileExists(atPath: dst) {
        do { try fm.removeItem(atPath: dst); removed = true }
        catch { die("mod-cli: cannot remove \(dst)") }
    }
    if removed {
        print("Removed module: '\(name)' (deleted \(dst))")
    } else {
        print("Removed module: '\(name)' (directory already absent)")
    }
    if setFlagChanges > 0 {
        print("  (disabled its flag in \(setFlagChanges) save slot config(s))")
    }
}

func cmdSetVerb(_ args: [String], flag: String, label: String, usageLine: String) {
    let name = args.count > 0 ? args[0] : ""
    guard !name.isEmpty else {
        eprint(usageLine)
        exit(2)
    }
    requireConfigs()
    setFlag(flag, name)
    if setFlagChanges > 0 {
        print("\(label) module: '\(name)' (updated \(setFlagChanges) save slot config(s))")
    } else {
        print("\(label) module: '\(name)' (not listed in any save slot config; nothing changed)")
    }
}

func cmdSavePreset(_ args: [String]) {
    let preset = (args.count > 0 && !args[0].isEmpty) ? args[0] : "default" // ${1:-default}
    guard isValidName(preset) else { die("mod-cli: invalid preset name: '\(preset)'") }
    do { try fm.createDirectory(atPath: PRESET_DIR, withIntermediateDirectories: true) }
    catch { die("mod-cli: cannot create \(PRESET_DIR)") }
    let file = PRESET_DIR + "/" + preset
    guard !fm.fileExists(atPath: file) else {
        die("mod-cli: preset already exists: \(file) (remove it first)")
    }
    let mods = collectUnionNames()
    guard !mods.isEmpty else {
        die("mod-cli: no mods to record (nothing installed, nothing listed in configs)")
    }
    let cfgs = slotConfigPaths()
    var lines: [String] = []
    for mod in mods {
        var flag = ""
        for cfg in cfgs {
            flag = getFlag(readString(cfg), mod)
            if !flag.isEmpty { break }
        }
        lines.append("\(mod): \(flag.isEmpty ? "0" : flag)")
    }
    writeAtomically(file, lines.map { "\($0)\n" }.joined())
    print("Saved preset: '\(preset)' (\(lines.count) module flags recorded)")
}

func cmdLoadPreset(_ args: [String]) {
    let preset = args.count > 0 ? args[0] : ""
    guard !preset.isEmpty else {
        eprint("usage: mod-cli load-preset <preset-name>")
        exit(2)
    }
    let file = PRESET_DIR + "/" + preset
    guard regularFile(file) else { die("mod-cli: preset does not exist: \(file)") }
    requireConfigs()
    let content = readString(file)
    var entries = 0
    var updated = 0
    for raw in records(content) {
        var line = ""
        for c in raw where c != " " && c != "\t" && c != "\r" && c != "\n" && c != "\u{0B}" && c != "\u{0C}" {
            line.append(c) // ${line//[[:space:]]/}
        }
        if line.isEmpty || line.hasPrefix("#") { continue }
        guard let colon = line.firstIndex(of: ":") else {
            die("mod-cli: unreadable preset line: '\(line)'")
        }
        let name = String(line[..<colon])
        let flag = String(line[line.index(after: colon)...])
        guard flag == "0" || flag == "1" else {
            die("mod-cli: invalid flag in preset: '\(flag)' (expected 0 or 1)")
        }
        setFlag(flag, name) // applied per line, as in sh: a later bad line leaves earlier ones in place
        entries += 1
        updated += setFlagChanges
    }
    print("Loaded preset: '\(preset)' (\(entries) entries, \(updated) config file updates)")
}

// MARK: - dispatch (extra args past a verb's own are ignored, as in sh)

let argv = CommandLine.arguments
let verb = argv.count > 1 ? argv[1] : ""
var verbArgs: [String] = []
if argv.count > 2 { verbArgs = Array(argv[2...]) }

switch verb {
case "install": cmdInstall(verbArgs)
case "remove": cmdRemove(verbArgs)
case "enable": cmdSetVerb(verbArgs, flag: "1", label: "Enabled", usageLine: "usage: mod-cli enable <mod-name>")
case "disable": cmdSetVerb(verbArgs, flag: "0", label: "Disabled", usageLine: "usage: mod-cli disable <mod-name>")
case "save-preset": cmdSavePreset(verbArgs)
case "load-preset": cmdLoadPreset(verbArgs)
case "list": cmdList()
case "-h", "--help", "": usage()
default:
    eprint("mod-cli: unknown command: '\(verb)'")
    usage()
}
