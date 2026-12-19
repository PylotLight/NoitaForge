import Foundation
import Security
import CryptoKit
import Darwin

// cloudfetch.swift — native Steam Cloud fetch tool for NoitaForge
// (docs/STEAM-CLOUD-FETCH.md): lists, fetches, logs in, and imports Steam
// Cloud files, because the macOS Steam client refuses to sync the legacy
// Windows-era AutoCloud uploads ("Skipping download ... to our platform"; see
// docs/DEVELOPMENT.md, Steam integration). The login machinery and the Keychain
// live in the shared tools/cloudfetch_core.swift (the wakmodel.swift
// multi-file precedent), which is compiled into both this CLI and the setup
// app's Steam Cloud card; this file keeps the verbs, the listing/VDF parsers,
// and the import verb. Built with no -O by build_setup_gui.sh
// (compile_pair_changed, which rebuilds when either source changes).
//
// The tool never stores a Steam password. `login` prompts for one (hidden at
// a TTY), uses it in memory only to encrypt it for Steam's RSA login endpoint,
// and keeps the resulting steamLoginSecure cookie in the macOS Keychain
// (service noitaforge-cloudfetch, account steamLoginSecure). `session set`
// takes a pasted cookie as the fallback. Neither path writes a password or
// cookie to disk or logs; session status never prints the value. `login --qr`
// trades the password for a scan + approve in the Steam app. The login tail
// is shared by both paths (finishSteamLogin): finalizelogin first, and when
// confirmation-confirmed sessions refuse to finalize (QR, and password +
// approve-in-app) the reference's access-token cookie chain
// (steamLoginSecure=steamid||accessToken). See docs/STEAM-CLOUD-FETCH.md.
// NOITAFORGE_CLOUDFETCH_DEBUG=1 instruments the tail (shapes only, never
// values).
//
// `import` closes the fetch -> play loop: it restores a fetched tree into the
// save root snapshot-first (save-snapshot's rule), sha256-verifies every file
// against cloudfetch-manifest.txt, refuses to overwrite an existing slot
// without --force, and never writes into the game dir or the repo tree.
//
// The listing pages are not XHTML (unquoted attributes, <br>, class= "x" with
// a space after the equals), so parsing is a tolerant regex scanner (precedent:
// the lenient fallback in the wak model layer), never NSXMLParser. The remote
// name is cell [1] verbatim; the folder column [0] ("WinAppDataLocalLow" and
// friends) is display only and never part of a name. Sizes are display-rounded
// ("8.89 MB"), so every size check carries a rounding epsilon. Dates come in
// two shapes ("6 Aug, 2020 @ 11:49pm" and "16 Oct @ 1:49pm", the latter
// without a year).
//
// Offline: list --offline, and the automatic fallback when no session is
// stored, reads the Steam client's local cloud cache
// (~/Library/Application Support/Steam/userdata/<steamid>/<appid>/remotecache.vdf)
// and lists names only: no cookie, no network. The client's API does not
// surface the legacy names at all (probed live 2026-12-12), so the VDF is a
// name record, not a retrieval path.
//
// Built for the offline harness too: with CLOUDFETCH_TEST defined the @main
// entry point below calls into tools/cloudfetch_test.swift instead of running
// the CLI (see that file's header for the build command).

// MARK: - output, errors, small helpers

let fm = FileManager.default

func eprint(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }


// HOME first (the wak.swift precedent, so a test can point it somewhere else),
// then the directory-services home.
func homeDir() -> String {
    nonEmpty(ProcessInfo.processInfo.environment["HOME"]) ?? NSHomeDirectory()
}

let cwdPath = fm.currentDirectoryPath
func rebaseIfRelative(_ p: String) -> String { p.hasPrefix("/") ? p : cwdPath + "/" + p }

func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

func regexCapture(_ pattern: String, in text: String, options: NSRegularExpression.Options = []) -> [String]? {
    guard let re = try? NSRegularExpression(pattern: pattern, options: options) else { return nil }
    let ns = text as NSString
    guard let m = re.firstMatch(in: text, options: [], range: NSMakeRange(0, ns.length)) else { return nil }
    var out: [String] = []
    for g in 1..<m.numberOfRanges {
        let r = m.range(at: g)
        out.append(r.location == NSNotFound ? "" : ns.substring(with: r))
    }
    return out
}

func matchesGroups(_ pattern: String, in text: String) -> [String] {
    guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
    let ns = text as NSString
    let results = re.matches(in: text, options: [], range: NSMakeRange(0, ns.length))
    return results.compactMap { m in
        let r = m.range(at: 1)
        return r.location == NSNotFound ? nil : ns.substring(with: r)
    }
}

// MARK: - usage

let DEFAULT_APPID = "881100" // Noita

let USAGE_LINES: [String] = [
    "noitaforge-cloudfetch: list and fetch Steam Cloud files the macOS Steam client",
    "refuses to sync (legacy Windows-era AutoCloud uploads), through Steam's web",
    "remote-storage pages. See docs/STEAM-CLOUD-FETCH.md.",
    "",
    "  noitaforge-cloudfetch <command> [options]",
    "",
    "Commands:",
    "  login [--qr] [<username>]                   interactive Steam login (no devtools, no",
    "                                                cookie pasting): hidden password prompt,",
    "                                                adaptive Steam Guard (a code when one is",
    "                                                offered; approval-only accounts just wait",
    "                                                for the Steam app), and the resulting",
    "                                                steamLoginSecure cookie straight into the",
    "                                                Keychain. --qr skips password and code",
    "                                                entirely: it shows a QR to scan with the",
    "                                                Steam mobile app (Steam Guard > Scan QR",
    "                                                Code) and approves there. The password is",
    "                                                in-memory only: never stored, never logged.",
    "  session set [--cookie <v> | --cookie-stdin]   store a pasted steamLoginSecure cookie in",
    "                                                the macOS Keychain (the login fallback).",
    "                                                Bare or --cookie-stdin reads it from",
    "                                                stdin (hidden when typed at a terminal);",
    "                                                --cookie is for scripting only: it lands",
    "                                                in your shell history. The value is never",
    "                                                logged.",
    "  session clear                                 remove the stored cookie",
    "  session status                                report whether a session is stored and",
    "                                                its approximate age; never the value",
    "  list [--appid <id>] [--filter <substr>]       the app's cloud files as \"size<TAB>",
    "        [--offline] [--include-nf]              date<TAB>name\" rows (size in bytes,",
    "        [--vdf <path>]                          display-rounded; date as yyyy-mm-dd",
    "                                                hh:mm), in listing order. --offline",
    "                                                lists names only from the Steam client's",
    "                                                local cloud cache (remotecache.vdf):",
    "                                                no cookie, no network. Without",
    "                                                --offline and without a stored session,",
    "                                                list falls back to the cache",
    "                                                automatically. --include-nf keeps the",
    "                                                nf-*/nm-files names the cache view",
    "                                                drops by default (NoitaForge's own).",
    "  fetch [--appid <id>] [--filter <substr>]      download every matching file under",
    "        [--out <dir>] [--min-delay <sec>]       <out> (default ~/Library/Application",
    "        [--dry-run]                             Support/noitaforge/cloud-import/<appid>/)",
    "                                                preserving the remote-name path. Files",
    "                                                already present at the listed size are",
    "                                                skipped (resumable). Writes",
    "                                                cloudfetch-manifest.txt (name, size,",
    "                                                date, sha256 per line) beside them.",
    "                                                --dry-run prints the plan without",
    "                                                downloading bytes.",
    "  import [--appid <id>] [--from <dir>]       restore a fetched tree into the save",
    "         [--force] [--dry-run]               root ($NOITAFORGE_SAVE, else",
    "                                                ~/Library/Application Support/noitaforge/",
    "                                                AppData/LocalLow/Nolla_Games_Noita).",
    "                                                --from defaults to the cloud-import",
    "                                                dir for --appid. Snapshots the current",
    "                                                save first, verifies every file's",
    "                                                sha256 against cloudfetch-manifest.txt,",
    "                                                and refuses to overwrite an existing",
    "                                                slot without --force. Never writes",
    "                                                into the game dir or the repo tree.",
    "",
    "--appid defaults to 881100 (Noita); --filter is a case-insensitive substring of the",
    "remote name. list also takes --vdf <path> for machines with several Steam accounts.",
    "fetch also takes --min-delay (default 3 seconds; each download after the first waits",
    "a random extra 0-2 seconds) and --dry-run.",
    "",
    "The cookie lives only in the Keychain (service noitaforge-cloudfetch, account",
    "steamLoginSecure) and in this process's memory; the login password lives in",
    "memory only, never on disk or in logs. Set NOITAFORGE_CLOUDFETCH_DEBUG=1 to",
    "instrument the login tail (token-field presence, finalize shapes, cookie-jar",
    "names; never values). Exit codes: 0 ok, 1 runtime error, 2 usage error.",
]

func printUsage() {
    FileHandle.standardOutput.write(Data((USAGE_LINES.joined(separator: "\n") + "\n").utf8))
}

func validateAppid(_ appid: String) throws {
    guard !appid.isEmpty, appid.allSatisfy({ $0.isNumber }) else {
        throw UsageFault("--appid must be digits only (got \"\(appid)\")")
    }
}


// (The Keychain machinery and the session status report live in
// tools/cloudfetch_core.swift, shared with the setup app.)

// MARK: - session verbs

func normalizeCookie(_ raw: String) -> String {
    var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if s.hasPrefix("steamLoginSecure=") {
        s = String(s.dropFirst("steamLoginSecure=".count)).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return s
}

// (The hidden-prompt reader is readSecretLine, defined in the login section;
// session set and the login password share it.)


func sessionSet(_ args: [String]) throws {
    var cookieArg: String? = nil
    var useStdin = false
    var i = 0
    while i < args.count {
        switch args[i] {
        case "--cookie":
            guard i + 1 < args.count else { throw UsageFault("session set: --cookie needs a value") }
            cookieArg = args[i + 1]
            i += 2
        case "--cookie-stdin":
            useStdin = true
            i += 1
        default:
            throw UsageFault("session set: unknown option \"\(args[i])\"")
        }
    }
    guard cookieArg == nil || !useStdin else {
        throw UsageFault("session set: --cookie and --cookie-stdin are mutually exclusive")
    }
    let raw: String
    if let c = cookieArg {
        eprint("cloudfetch: warning: --cookie puts the cookie in your shell history; prefer session set with no arguments (hidden prompt) or --cookie-stdin")
        raw = c
    } else {
        guard let line = readSecretLine(prompt: "steamLoginSecure cookie") else {
            throw UsageFault("session set: no cookie read from stdin")
        }
        raw = line
    }
    let cookie = normalizeCookie(raw)
    guard !cookie.isEmpty else { throw UsageFault("session set: empty cookie") }
    if !cookie.contains("::") {
        eprint("cloudfetch: warning: the value has no \"::\", the usual steamLoginSecure separator; check you copied the right cookie")
    }
    try keychainSave(cookie)
    eprint("cloudfetch: session stored in the Keychain (service \"\(keychainService())\", account \"\(KEYCHAIN_ACCOUNT)\")")
}

func sessionClear() throws {
    let status = keychainDelete()
    switch status {
    case errSecSuccess:
        eprint("cloudfetch: session removed from the Keychain")
    case errSecItemNotFound:
        eprint("cloudfetch: no session stored; nothing to clear")
    default:
        throw RuntimeFault("Keychain delete failed with OSStatus \(status)")
    }
}

func runSession(_ args: [String]) throws {
    guard let sub = args.first else {
        throw UsageFault("session: missing subcommand (set, clear, status)")
    }
    switch sub {
    case "set": try sessionSet(Array(args.dropFirst()))
    case "clear": try sessionClear()
    case "status": print(sessionStatusText())
    default: throw UsageFault("session: unknown subcommand \"\(sub)\" (set, clear, status)")
    }
}


// (The login flow itself lives in tools/cloudfetch_core.swift, shared with
// the setup app; this file keeps the terminal prompts and the verb.)

// MARK: login prompts and the verb

func readSecretLine(prompt: String) -> String? {
    guard isatty(STDIN_FILENO) != 0 else {
        return readLine(strippingNewline: true)
    }
    var old = termios()
    guard tcgetattr(STDIN_FILENO, &old) == 0 else {
        return readLine(strippingNewline: true)
    }
    var t = old
    t.c_lflag &= ~UInt(ECHO)
    tcsetattr(STDIN_FILENO, TCSAFLUSH, &t)
    FileHandle.standardError.write(Data((prompt + ": ").utf8))
    let line = readLine(strippingNewline: true)
    tcsetattr(STDIN_FILENO, TCSAFLUSH, &old)
    FileHandle.standardError.write(Data("\n".utf8))
    return line
}

func readVisibleLine(prompt: String) -> String? {
    FileHandle.standardError.write(Data((prompt + ": ").utf8))
    return readLine(strippingNewline: true)
}

// NOITAFORGE_CLOUDFETCH_DEBUG=1 turns on the login tail instrumentation:
// poll token-field presence, the finalizelogin request/response shapes, the
// transfer_info POSTs (URLs + statuses), and the cookie-jar names after the
// exchange. Shapes and presence only, never values.
let CLOUDFETCH_DEBUG_ENABLED: Bool = {
    let v = ProcessInfo.processInfo.environment["NOITAFORGE_CLOUDFETCH_DEBUG"] ?? ""
    return !v.isEmpty && v != "0"
}()

func realLoginDeps() -> LoginDeps {
    LoginDeps(
        http: realLoginHTTP(),
        readUsername: {
            // Prefill from the Steam client's local loginusers.vdf (MostRecent
            // user); Enter accepts the default, anything typed overrides it.
            let prefill = loginusersMostRecentAccount(homeDir: homeDir())
            return try promptSteamUsername(prefill: prefill, read: { readVisibleLine(prompt: $0) })
        },
        readPassword: {
            guard let line = readSecretLine(prompt: "Steam password") else {
                throw UsageFault("login: no password read from stdin")
            }
            return line
        },
        readGuardCode: {
            guard let line = readVisibleLine(prompt: "Steam Guard code (5 characters from the Steam app)") else {
                throw UsageFault("login: no Steam Guard code read from stdin")
            }
            return line
        },
        say: { eprint("cloudfetch: \($0)") },
        sleep: { Thread.sleep(forTimeInterval: $0) },
        chooseGuardType: { offers in
            // Several guard methods offered: a numbered prompt.
            eprint("cloudfetch: Steam offers several Steam Guard methods; pick one:")
            for (i, o) in offers.enumerated() {
                eprint("cloudfetch:   \(i + 1). \(guardOfferLabel(o))")
            }
            guard let line = readVisibleLine(prompt: "guard method [1-\(offers.count)]") else {
                throw UsageFault("login: no guard choice read from stdin")
            }
            let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let n = Int(t), n >= 1, n <= offers.count else {
                throw UsageFault("login: the guard choice must be a number between 1 and \(offers.count)")
            }
            return n - 1
        },
        showQR: { url in
            // The QR itself goes to stdout (scannable from the terminal),
            // always under a "scan THIS code" header so the latest render is
            // unmistakable; the challenge URL on stderr doubles as the
            // fallback when the render fails. The request_id is never
            // printed (the proto says it must not be rendered or displayed).
            print("Steam sign-in QR; scan THIS code (the latest one shown):")
            if let ascii = qrASCIIRender(url) {
                print(ascii)
            } else {
                eprint("cloudfetch: could not render the QR; the challenge URL follows")
            }
            // The app card's crisp render: a base64 PNG on one line, from the
            // same matrix as the ASCII block above (the terminal keeps that).
            if let img = qrCGImage(url, scale: 6, quietZone: 2),
               let png = qrPNGData(img)
            {
                print("cloudfetch: QR PNG \(png.base64EncodedString())")
            }
            eprint("cloudfetch: QR challenge: \(url)")
        },
        debug: { msg in
            if CLOUDFETCH_DEBUG_ENABLED { eprint("cloudfetch-debug: \(msg)") }
        }
    )
}

func cmdLogin(_ args: [String]) throws {
    var username: String? = nil
    var qr = false
    for a in args {
        if a == "--qr" { qr = true; continue }
        if a.hasPrefix("--") {
            throw UsageFault("login: unknown option \"\(a)\" (the password is never an option: it comes from a prompt)")
        }
        guard username == nil else { throw UsageFault("login: takes at most one username") }
        username = a
    }
    let outcome: LoginOutcome
    if qr {
        // The QR flow needs no username, password or guard code: the phone's
        // authenticator vouches and tells us who is signing in.
        guard username == nil else {
            throw UsageFault("login --qr does not take a username: the Steam app tells us who is signing in")
        }
        outcome = try runQRLoginFlow(deps: realLoginDeps())
    } else {
        outcome = try runLoginFlow(usernameArg: username, deps: realLoginDeps())
    }
    try keychainSave(outcome.cookie, account: outcome.username.isEmpty ? nil : outcome.username)
    let who = outcome.username.isEmpty ? "" : " for \(outcome.username)"
    eprint("cloudfetch: login succeeded\(who); the session is stored in the Keychain (service \"\(keychainService())\", account \"\(KEYCHAIN_ACCOUNT)\")")
    print(sessionStatusText()) // presence + cookie age, never the value
}

// MARK: - tolerant HTML scanning

func decodeEntities(_ s: String) -> String {
    // Single pass, so "&amp;lt;" decodes to "&lt;" and not to "<".
    let chars = Array(s)
    var out = ""
    var i = 0
    while i < chars.count {
        if chars[i] != "&" {
            out.append(chars[i])
            i += 1
            continue
        }
        var j = i + 1
        var found = false
        while j < chars.count, j - i <= 12 {
            if chars[j] == ";" { found = true; break }
            if chars[j] == "&" { break }
            j += 1
        }
        guard found else {
            out.append(chars[i])
            i += 1
            continue
        }
        let entity = String(chars[(i + 1)..<j])
        i = j + 1
        switch entity {
        case "amp": out.append("&")
        case "lt": out.append("<")
        case "gt": out.append(">")
        case "quot": out.append("\"")
        case "apos": out.append("'")
        case "nbsp": out.append(" ")
        default:
            var appended = false
            if entity.hasPrefix("#x") || entity.hasPrefix("#X"),
               let sc = UInt32(entity.dropFirst(2), radix: 16), let uni = Unicode.Scalar(sc) {
                out.append(Character(uni))
                appended = true
            } else if entity.hasPrefix("#"),
                      let sc = UInt32(entity.dropFirst(), radix: 10), let uni = Unicode.Scalar(sc) {
                out.append(Character(uni))
                appended = true
            }
            if !appended {
                out.append("&"); out.append(entity); out.append(";")
            }
        }
    }
    return out
}

func stripTags(_ s: String) -> String {
    guard let re = try? NSRegularExpression(pattern: #"<[^>]*>"#) else { return s }
    return re.stringByReplacingMatches(in: s, options: [], range: NSMakeRange(0, (s as NSString).length), withTemplate: "")
}

// Cell text: tags removed, entities decoded, outer whitespace trimmed. Inner
// whitespace is kept verbatim: the remote name is the cell as-is.
func cellText(_ html: String) -> String {
    decodeEntities(stripTags(html)).trimmingCharacters(in: .whitespacesAndNewlines)
}

func firstHref(in html: String) -> String? {
    guard let caps = regexCapture(#"<a\b[^>]*?\bhref\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))"#, in: html) else { return nil }
    for c in caps where !c.isEmpty { return decodeEntities(c) }
    return nil
}

// The pagination anchor: text "next >>" (literal or entity-encoded), anywhere
// on the page. The "previous" anchor must not match.
func parseNextHref(_ html: String) -> String? {
    guard let re = try? NSRegularExpression(pattern: #"<a\b([^>]*)>([\s\S]*?)</a>"#, options: [.caseInsensitive]) else { return nil }
    let ns = html as NSString
    for m in re.matches(in: html, options: [], range: NSMakeRange(0, ns.length)) {
        let attrs = ns.substring(with: m.range(at: 1))
        let inner = ns.substring(with: m.range(at: 2))
        let text = decodeEntities(stripTags(inner)).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard text == "next >>" || text == "next>>" else { continue }
        guard let caps = regexCapture(#"\bhref\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))"#, in: attrs) else { continue }
        for c in caps where !c.isEmpty { return decodeEntities(c) }
    }
    return nil
}

struct ListingRow {
    let folder: String
    let name: String
    let sizeText: String
    let dateText: String
    let downloadURL: String
}

struct ListingPage {
    let tableFound: Bool
    let rows: [ListingRow]
    let nextHref: String?
}

// One remotestorageapp page. Rows live in <table class= "accountTable"> with
// five <td> cells: [0] folder (display only), [1] the full remote name,
// [2] size, [3] date, [4] the Download anchor. Rows without five cells or
// without a download anchor are skipped (that is what keeps the parent
// page's "Show Files" rows out).
func parseListingPage(_ html: String) -> ListingPage {
    guard html.range(of: "accountTable", options: [.caseInsensitive]) != nil else {
        return ListingPage(tableFound: false, rows: [], nextHref: nil)
    }
    let ns = html as NSString
    guard let marker = html.range(of: "accountTable", options: [.caseInsensitive]) else {
        return ListingPage(tableFound: false, rows: [], nextHref: nil)
    }
    let regionStart = html.distance(from: html.startIndex, to: marker.lowerBound)
    var regionEnd = ns.length
    if let close = html.range(of: "</table>", range: marker.lowerBound..<html.endIndex) {
        regionEnd = html.distance(from: html.startIndex, to: close.lowerBound)
    }
    let region = ns.substring(with: NSRange(location: regionStart, length: regionEnd - regionStart))

    var rows: [ListingRow] = []
    for rowHTML in matchesGroups(#"<tr\b[^>]*>([\s\S]*?)</tr>"#, in: region) {
        if rowHTML.range(of: "<th", options: String.CompareOptions.caseInsensitive) != nil { continue }
        let cells = matchesGroups(#"<td\b[^>]*>([\s\S]*?)</td>"#, in: rowHTML)
        guard cells.count >= 5 else { continue }
        guard let href = firstHref(in: cells[4]) else { continue }
        rows.append(ListingRow(folder: cellText(cells[0]),
                               name: cellText(cells[1]),
                               sizeText: cellText(cells[2]),
                               dateText: cellText(cells[3]),
                               downloadURL: href))
    }
    return ListingPage(tableFound: true, rows: rows, nextHref: parseNextHref(html))
}

// MARK: - sizes and dates

// "108 B" / "1.33 KB" / "8.89 MB" / "803.87 KB". The listing rounds KB and
// up, so a decimal size carries an epsilon: half of one display unit. Byte
// counts are exact (epsilon 0).
func parseSize(_ text: String) -> (bytes: Int, epsilon: Int)? {
    let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let caps = regexCapture(#"^([\d,]+(?:\.\d+)?)\s*(B|KB|MB|GB)$"#, in: t, options: [.caseInsensitive]) else { return nil }
    let numStr = caps[0].replacingOccurrences(of: ",", with: "")
    guard let value = Double(numStr) else { return nil }
    let mult: Double
    switch caps[1].uppercased() {
    case "B": mult = 1
    case "KB": mult = 1024
    case "MB": mult = 1024 * 1024
    default: mult = 1024.0 * 1024.0 * 1024.0
    }
    let decimals = numStr.contains(".") ? (numStr.split(separator: ".").last?.count ?? 0) : 0
    let bytes = Int((value * mult).rounded())
    let epsilon = decimals == 0 ? 0 : Int(ceil(mult * pow(10.0, -Double(decimals)) / 2.0))
    return (bytes, epsilon)
}

let MONTH_NAMES = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]

func monthNumber(_ s: String) -> Int? {
    let p = s.lowercased()
    for (i, m) in MONTH_NAMES.enumerated() where p.hasPrefix(m) { return i + 1 }
    return nil
}

// Both date shapes, normalized to "yyyy-MM-dd HH:mm":
//   "6 Aug, 2020 @ 11:49pm"  (year given)
//   "16 Oct @ 1:49pm"        (year omitted; the site means the current year)
// A year-less date that lands in the future rolls back one year (the same
// rule the reference tool applies, for uploads late in a year). Month-first
// order is tolerated too. Returns nil when nothing sensible parses; callers
// fall back to the raw text.
func parseDateNorm(_ text: String, now: Date = Date()) -> String? {
    let tokens = text.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\r" || $0 == "\n" })
        .map { String($0).replacingOccurrences(of: ",", with: "") }
        .filter { !$0.isEmpty }
    guard let atIdx = tokens.firstIndex(of: "@") else { return nil }
    guard atIdx > 0, atIdx + 1 < tokens.count else { return nil }
    let datePart = Array(tokens[0..<atIdx])
    let timePart = tokens[atIdx + 1]

    guard let tm = regexCapture(#"^(\d{1,2}):(\d{2})\s*(am|pm)$"#, in: timePart, options: [.caseInsensitive]) else { return nil }
    guard var hh = Int(tm[0]), let mm = Int(tm[1]) else { return nil }
    let mer = tm[2].lowercased()
    if mer == "am" { if hh == 12 { hh = 0 } } else { if hh != 12 { hh += 12 } }
    guard (0...23).contains(hh), (0...59).contains(mm) else { return nil }

    var dayS: String, monthS: String, yearS: String?
    if datePart.count == 3 {
        if datePart[0].first?.isNumber == true {
            dayS = datePart[0]; monthS = datePart[1]; yearS = datePart[2]
        } else {
            monthS = datePart[0]; dayS = datePart[1]; yearS = datePart[2]
        }
    } else if datePart.count == 2 {
        if datePart[0].first?.isNumber == true {
            dayS = datePart[0]; monthS = datePart[1]
        } else {
            monthS = datePart[0]; dayS = datePart[1]
        }
    } else {
        return nil
    }
    guard let day = Int(dayS), let month = monthNumber(monthS) else { return nil }
    guard (1...31).contains(day), (1...12).contains(month) else { return nil }

    let calendar = Calendar.current
    func makeDate(year y: Int) -> Date? {
        var c = DateComponents()
        c.year = y; c.month = month; c.day = day; c.hour = hh; c.minute = mm
        return calendar.date(from: c)
    }
    // Calendar normalizes impossible dates instead of refusing them (Feb 31
    // becomes Mar 2), so a candidate only counts when it round-trips to the
    // exact year/month/day we asked for.
    func isRealDate(_ y: Int, _ d: Date) -> Bool {
        let c = calendar.dateComponents([.year, .month, .day], from: d)
        return c.year == y && c.month == month && c.day == day
    }
    var year: Int?
    var date: Date?
    if let ys = yearS {
        guard let y = Int(ys), (1990...2200).contains(y) else { return nil }
        guard let d = makeDate(year: y), isRealDate(y, d) else { return nil }
        year = y
        date = d
    } else {
        // No year on the page: the site means the current year. A date that
        // lands in the future is the previous year's (late-in-year uploads),
        // and an impossible date in this year (Feb 29 in a non-leap year)
        // falls through to the previous year too.
        let y0 = calendar.component(.year, from: now)
        for y in [y0, y0 - 1] {
            guard let d = makeDate(year: y), isRealDate(y, d) else { continue }
            if d > now, y == y0 { continue }
            year = y
            date = d
            break
        }
    }
    guard let y = year, date != nil else { return nil }
    return String(format: "%04d-%02d-%02d %02d:%02d", y, month, day, hh, mm)
}

// MARK: - HTTP (URLSession + a fresh in-memory cookie storage)

// The cookie is injected through a dedicated HTTPCookieStorage instance that
// is never persisted to disk. Both hosts that matter get it: the store page
// and the CDN the Download links point at.
func cookieStorage(_ cookie: String) -> HTTPCookieStorage {
    let storage = HTTPCookieStorage()
    for domain in ["store.steampowered.com", "cdn.steamusercontent.com"] {
        let props: [HTTPCookiePropertyKey: Any] = [
            .domain: domain,
            .path: "/",
            .name: "steamLoginSecure",
            .value: cookie,
            .secure: true,
        ]
        if let c = HTTPCookie(properties: props) { storage.setCookie(c) }
    }
    return storage
}

func httpGet(_ urlStr: String, cookie: String, what: String) throws -> (Int, Data) {
    guard let url = URL(string: urlStr) else { throw RuntimeFault("bad URL: \(urlStr)") }
    let cfg = URLSessionConfiguration.ephemeral
    cfg.httpCookieStorage = cookieStorage(cookie)
    cfg.timeoutIntervalForRequest = 60
    cfg.timeoutIntervalForResource = 120
    let session = URLSession(configuration: cfg)
    defer { session.finishTasksAndInvalidate() }
    var req = URLRequest(url: url)
    req.setValue("noitaforge-cloudfetch/1.0", forHTTPHeaderField: "User-Agent")
    req.setValue("text/html,application/xhtml+xml,*/*;q=0.8", forHTTPHeaderField: "Accept")

    let sem = DispatchSemaphore(value: 0)
    var result: Result<(Int, Data), Error>? = nil
    let task = session.dataTask(with: req) { data, resp, err in
        if let err = err {
            result = .failure(RuntimeFault("\(what) failed: \(err.localizedDescription)"))
        } else if let http = resp as? HTTPURLResponse, let data = data {
            result = .success((http.statusCode, data))
        } else {
            result = .failure(RuntimeFault("\(what): no HTTP response"))
        }
        sem.signal()
    }
    task.resume()
    guard sem.wait(timeout: .now() + .seconds(180)) == .success else {
        throw RuntimeFault("\(what): timed out after 180s")
    }
    guard let result = result else {
        throw RuntimeFault("\(what): the request produced no result")
    }
    return try result.get()
}

func absolutize(_ href: String, against base: String) -> String {
    if href.hasPrefix("https://") || href.hasPrefix("http://") { return href }
    guard let baseURL = URL(string: base) else { return href }
    guard let resolved = URL(string: href, relativeTo: baseURL)?.absoluteURL else { return href }
    return resolved.absoluteString
}

// Force the English page layout so the month names parse.
func ensureLanguage(_ url: String) -> String {
    if url.contains("l=english") { return url }
    return url + (url.contains("?") ? "&" : "?") + "l=english"
}

// MARK: - the listing crawl

struct CloudFile {
    let name: String        // the remote name, cell [1] verbatim
    let folder: String      // folder column, display only
    let sizeText: String    // raw, e.g. "8.89 MB"
    let sizeBytes: Int?     // display-rounded byte estimate
    let sizeEpsilon: Int    // rounding tolerance for that estimate
    let dateText: String    // raw date cell
    let dateNorm: String    // "yyyy-MM-dd HH:mm", or the raw text as fallback
    let downloadURL: String
}

func listingFault(status: Int) -> Error {
    if status == 401 || status == 403 {
        return SessionExpiredFault("HTTP \(status) fetching the listing: session expired, re-run session set")
    }
    return RuntimeFault("HTTP \(status) fetching the listing")
}

// Crawl every page of the app's listing. Primary path for list/fetch when a
// session exists. Stops on a missing "next" anchor, a repeated page URL, or
// the 1000-page safety cap.
func crawlListing(appid: String, cookie: String) throws -> (files: [CloudFile], pages: Int) {
    var url = "https://store.steampowered.com/account/remotestorageapp?appid=\(appid)&l=english"
    var seenURLs = Set<String>()
    var files: [CloudFile] = []
    var seenNames = Set<String>()
    var pages = 0
    while !seenURLs.contains(url) {
        guard pages < 1000 else {
            throw RuntimeFault("the listing passed 1000 pages; stopping (the pagination looks stuck)")
        }
        seenURLs.insert(url)
        let (status, body) = try httpGet(url, cookie: cookie, what: "listing page")
        guard status == 200 else { throw listingFault(status: status) }
        let text = String(decoding: body, as: UTF8.self)
        let page = parseListingPage(text)
        guard page.tableFound else {
            throw RuntimeFault("no account table in the listing response; the session may have expired, re-run session set")
        }
        pages += 1
        for row in page.rows {
            guard !seenNames.contains(row.name) else { continue }
            seenNames.insert(row.name)
            let size = parseSize(row.sizeText)
            files.append(CloudFile(name: row.name,
                                   folder: row.folder,
                                   sizeText: row.sizeText,
                                   sizeBytes: size?.bytes,
                                   sizeEpsilon: size?.epsilon ?? 0,
                                   dateText: row.dateText,
                                   dateNorm: parseDateNorm(row.dateText) ?? row.dateText,
                                   downloadURL: row.downloadURL))
        }
        guard let next = page.nextHref else { break }
        url = ensureLanguage(absolutize(next, against: url))
    }
    return (files, pages)
}

// MARK: - the offline cloud cache (remotecache.vdf)

// The Steam client keeps a local record of every cloud name it knows for an
// app, per account: userdata/<steamid>/<appid>/remotecache.vdf. Quoted keys
// that open a block are the file entries; the metadata keys inside those
// blocks are scalar-valued and never match. Tolerant about whitespace, CRLF,
// escapes and unquoted scalars; anything unparseable is skipped. The appid's
// own wrapper key is excluded (depth 0 + equals the appid).
func vdfCloudNames(_ text: String, appid: String) -> [String] {
    let chars = Array(text)
    let n = chars.count
    var i = 0
    var depth = 0
    var names: [String] = []
    var seen = Set<String>()

    func isSpace(_ c: Character) -> Bool { c == " " || c == "\t" || c == "\r" || c == "\n" }

    while i < n {
        let c = chars[i]
        if isSpace(c) { i += 1; continue }
        if c == "{" { depth += 1; i += 1; continue }
        if c == "}" { depth = max(0, depth - 1); i += 1; continue }
        if c == "\"" {
            i += 1
            var s = ""
            while i < n {
                let d = chars[i]
                if d == "\\" {
                    if i + 1 < n {
                        switch chars[i + 1] {
                        case "\"": s.append("\"")
                        case "\\": s.append("\\")
                        case "n": s.append("\n")
                        case "t": s.append("\t")
                        default: s.append(chars[i + 1])
                        }
                        i += 2
                    } else {
                        i += 1
                    }
                } else if d == "\"" {
                    i += 1
                    break
                } else {
                    s.append(d)
                    i += 1
                }
            }
            // Does this quoted string open a block?
            var j = i
            while j < n, isSpace(chars[j]) { j += 1 }
            if j < n, chars[j] == "{", depth == 1 || (depth == 0 && s != appid) {
                if seen.insert(s).inserted { names.append(s) }
            }
            continue
        }
        // Bare token (unquoted scalar): skip it.
        while i < n, !isSpace(chars[i]), chars[i] != "{", chars[i] != "}" { i += 1 }
    }
    return names
}

func remotecacheCandidates(appid: String) -> [String] {
    let root = homeDir() + "/Library/Application Support/Steam/userdata"
    guard let entries = try? fm.contentsOfDirectory(atPath: root) else { return [] }
    var out: [String] = []
    for e in entries.sorted() {
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: root + "/" + e, isDirectory: &isDir), isDir.boolValue else { continue }
        let vdf = root + "/" + e + "/\(appid)/remotecache.vdf"
        if fm.fileExists(atPath: vdf) { out.append(vdf) }
    }
    return out
}

// Names from the local cloud cache. nf-* and nm-files are NoitaForge's own
// sync names and are dropped unless includeNF is set. filter is the same
// case-insensitive substring the web path uses.
func offlineNames(appid: String, vdfPath: String?, includeNF: Bool, filter: String?) throws -> [String] {
    let path: String
    if let v = vdfPath {
        guard fm.fileExists(atPath: v) else { throw RuntimeFault("--vdf file not found: \(v)") }
        path = v
    } else {
        let cands = remotecacheCandidates(appid: appid)
        guard !cands.isEmpty else {
            throw RuntimeFault("no local cloud cache found (looked under ~/Library/Application Support/Steam/userdata/<steamid>/\(appid)/remotecache.vdf); start the Steam client once, or pass --vdf <path>")
        }
        guard cands.count == 1 else {
            throw RuntimeFault("several local cloud caches found; pass --vdf <path>:\n  " + cands.joined(separator: "\n  "))
        }
        path = cands[0]
    }
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else {
        throw RuntimeFault("cannot read \(path)")
    }
    var names = vdfCloudNames(text, appid: appid)
    if !includeNF {
        names = names.filter { !$0.hasPrefix("nf-") && !$0.hasPrefix("nm-files") }
    }
    if let f = filter {
        names = names.filter { $0.range(of: f, options: .caseInsensitive) != nil }
    }
    return names
}

// Best-effort sanity note during fetch: the page listing versus the client's
// local cache. Never fatal; silently skipped when no cache is reachable.
func crossCheckNote(pageNames: [String], appid: String) {
    let pageLegacy = Set(pageNames.filter { !$0.hasPrefix("nf-") && !$0.hasPrefix("nm-files") })
    guard let cache = try? offlineNames(appid: appid, vdfPath: nil, includeNF: false, filter: nil),
          !cache.isEmpty else { return }
    let cacheSet = Set(cache)
    let onlyOnPage = pageLegacy.subtracting(cacheSet).count
    let onlyInCache = cacheSet.subtracting(pageLegacy).count
    if onlyOnPage == 0, onlyInCache == 0 {
        eprint("cloudfetch: cross-check vs the local cloud cache: the names agree")
    } else {
        eprint("cloudfetch: cross-check vs the local cloud cache: \(onlyOnPage) listed names not in the cache, \(onlyInCache) cache names not in the page listing")
    }
}

// MARK: - list

struct ListOpts {
    var appid = DEFAULT_APPID
    var filter: String?
    var offline = false
    var includeNF = false
    var vdf: String?
}

func parseListArgs(_ args: [String]) throws -> ListOpts {
    var opts = ListOpts()
    var i = 0
    while i < args.count {
        switch args[i] {
        case "--appid":
            guard i + 1 < args.count else { throw UsageFault("list: --appid needs a value") }
            opts.appid = args[i + 1]; i += 2
        case "--filter":
            guard i + 1 < args.count else { throw UsageFault("list: --filter needs a value") }
            opts.filter = args[i + 1]; i += 2
        case "--offline":
            opts.offline = true; i += 1
        case "--include-nf":
            opts.includeNF = true; i += 1
        case "--vdf":
            guard i + 1 < args.count else { throw UsageFault("list: --vdf needs a value") }
            opts.vdf = args[i + 1]; i += 2
        default:
            throw UsageFault("list: unknown option \"\(args[i])\" (try noitaforge-cloudfetch with no arguments for usage)")
        }
    }
    try validateAppid(opts.appid)
    return opts
}

func runList(_ opts: ListOpts) throws {
    if opts.offline {
        eprint("cloudfetch: listing from the client's local cloud cache, names only - no sizes/dates/links")
        let names = try offlineNames(appid: opts.appid, vdfPath: opts.vdf, includeNF: opts.includeNF, filter: opts.filter)
        eprint("cloudfetch: \(names.count) names from the cache")
        if !names.isEmpty { print(names.joined(separator: "\n")) }
        return
    }
    if let cookie = try keychainCopy()?.value {
        let (all, pages) = try crawlListing(appid: opts.appid, cookie: cookie)
        var files = all
        if let f = opts.filter {
            files = files.filter { $0.name.range(of: f, options: .caseInsensitive) != nil }
        }
        let rows = files.map { f in
            "\(f.sizeBytes.map { String($0) } ?? "-")\t\(f.dateNorm)\t\(f.name)"
        }
        eprint("cloudfetch: \(files.count) files over \(pages) pages for appid \(opts.appid)")
        if !rows.isEmpty { print(rows.joined(separator: "\n")) }
        return
    }
    // No session: fall back to the client's local cache instead of failing.
    eprint("cloudfetch: no session in Keychain; falling back to the client's local cloud cache (names only - no sizes/dates/links)")
    let names = try offlineNames(appid: opts.appid, vdfPath: opts.vdf, includeNF: opts.includeNF, filter: opts.filter)
    eprint("cloudfetch: \(names.count) names from the cache")
    if !names.isEmpty { print(names.joined(separator: "\n")) }
}

// MARK: - fetch

struct FetchOpts {
    var appid = DEFAULT_APPID
    var filter: String?
    var out: String?
    var minDelay: Double = 3.0
    var dryRun = false
}

func parseFetchArgs(_ args: [String]) throws -> FetchOpts {
    var opts = FetchOpts()
    var i = 0
    while i < args.count {
        switch args[i] {
        case "--appid":
            guard i + 1 < args.count else { throw UsageFault("fetch: --appid needs a value") }
            opts.appid = args[i + 1]; i += 2
        case "--filter":
            guard i + 1 < args.count else { throw UsageFault("fetch: --filter needs a value") }
            opts.filter = args[i + 1]; i += 2
        case "--out":
            guard i + 1 < args.count else { throw UsageFault("fetch: --out needs a value") }
            opts.out = args[i + 1]; i += 2
        case "--min-delay":
            guard i + 1 < args.count else { throw UsageFault("fetch: --min-delay needs a value") }
            guard let d = Double(args[i + 1]), d >= 0 else {
                throw UsageFault("fetch: --min-delay needs a number of seconds >= 0")
            }
            opts.minDelay = d; i += 2
        case "--dry-run":
            opts.dryRun = true; i += 1
        default:
            throw UsageFault("fetch: unknown option \"\(args[i])\" (try noitaforge-cloudfetch with no arguments for usage)")
        }
    }
    try validateAppid(opts.appid)
    return opts
}

// The remote name is the full path ("Nolla_Games_Noita/save00/player.xml")
// and is kept verbatim under the output dir. Names that try to escape it
// (absolute paths, ".." components, trailing slashes, empties) are refused.
func localPathFor(outDir: String, name: String) throws -> String {
    guard !name.isEmpty else { throw RuntimeFault("empty remote name") }
    guard !name.hasPrefix("/") else { throw RuntimeFault("refusing an absolute remote name: \(name)") }
    guard !name.hasSuffix("/") else { throw RuntimeFault("refusing a remote name ending in /: \(name)") }
    for comp in name.split(separator: "/", omittingEmptySubsequences: false) {
        guard comp != ".." else { throw RuntimeFault("refusing a remote name that escapes the output dir: \(name)") }
    }
    return (outDir as NSString).appendingPathComponent(name)
}

func withRetries<T>(_ attempts: Int, _ body: () throws -> T) throws -> T {
    var lastError: Error = RuntimeFault("unknown failure")
    for attempt in 0..<attempts {
        do { return try body() }
        catch let e as SessionExpiredFault { throw e } // auth failures are never retried
        catch {
            lastError = error
            if attempt + 1 < attempts {
                Thread.sleep(forTimeInterval: TimeInterval(1 << attempt)) // 1s, 2s backoff
            }
        }
    }
    throw lastError
}

func downloadVerified(_ f: CloudFile, cookie: String) throws -> Data {
    try withRetries(3) {
        let (status, data) = try httpGet(f.downloadURL, cookie: cookie, what: "download of \(f.name)")
        if status == 401 || status == 403 {
            throw SessionExpiredFault("HTTP \(status) downloading \(f.name): session expired, re-run session set")
        }
        guard status == 200 else { throw RuntimeFault("HTTP \(status) downloading \(f.name)") }
        if let want = f.sizeBytes, abs(data.count - want) > f.sizeEpsilon {
            throw RuntimeFault("\(f.name): got \(data.count) bytes, the listing says \(f.sizeText)")
        }
        return data
    }
}

struct FetchPlan {
    let file: CloudFile
    let dest: String
    let skip: Bool
    let localSize: Int?
}

func manifestLine(_ f: CloudFile, bytes: Int, sha: String) -> String {
    "\(f.name)\t\(bytes)\t\(f.dateNorm)\t\(sha)\n"
}

func runFetch(_ opts: FetchOpts) throws {
    guard let cookie = try keychainCopy()?.value else {
        throw RuntimeFault("no session in Keychain; run: noitaforge-cloudfetch session set")
    }
    let (all, pages) = try crawlListing(appid: opts.appid, cookie: cookie)
    var files = all
    if let f = opts.filter {
        files = files.filter { $0.name.range(of: f, options: .caseInsensitive) != nil }
    }
    eprint("cloudfetch: listed \(all.count) files over \(pages) pages for appid \(opts.appid)")
    if opts.filter != nil {
        eprint("cloudfetch: \(files.count) match the filter")
    }
    crossCheckNote(pageNames: all.map { $0.name }, appid: opts.appid)

    let outDir: String
    if let o = opts.out { outDir = rebaseIfRelative(o) }
    else { outDir = homeDir() + "/Library/Application Support/noitaforge/cloud-import/\(opts.appid)" }

    // Plan everything first (also what --dry-run prints); nothing is written.
    var plans: [FetchPlan] = []
    for f in files {
        let dest = try localPathFor(outDir: outDir, name: f.name)
        var skip = false
        var localSize: Int? = nil
        if let attrs = try? fm.attributesOfItem(atPath: dest), let size = attrs[.size] as? Int {
            localSize = size
            if let want = f.sizeBytes {
                skip = abs(size - want) <= f.sizeEpsilon
            } else {
                // Size unreadable from the listing: keeping the local file beats
                // re-downloading on every run; say so once, loudly.
                skip = true
                eprint("cloudfetch: warning: \(f.name): the listing size is unreadable; keeping the existing local file")
            }
        }
        plans.append(FetchPlan(file: f, dest: dest, skip: skip, localSize: localSize))
    }

    if opts.dryRun {
        var wouldFetch = 0
        for p in plans {
            if p.skip {
                print("[skip] \(p.file.name) (already present)")
            } else {
                wouldFetch += 1
                print("[fetch] \(p.file.name) (\(p.file.sizeText)) -> \(p.dest)")
            }
        }
        eprint("cloudfetch: dry run: \(wouldFetch) to fetch, \(plans.count - wouldFetch) already present; nothing written")
        return
    }

    guard !plans.isEmpty else {
        eprint("cloudfetch: nothing to fetch")
        return
    }

    try fm.createDirectory(atPath: outDir, withIntermediateDirectories: true)
    let manifestURL = URL(fileURLWithPath: outDir + "/cloudfetch-manifest.txt")
    try "".write(to: manifestURL, atomically: true, encoding: .utf8)
    let manifestHandle = try FileHandle(forWritingTo: manifestURL)
    defer { try? manifestHandle.close() }

    var fetched = 0, skipped = 0, failed = 0, totalBytes = 0
    var downloadsStarted = 0
    for p in plans {
        if p.skip {
            skipped += 1
            let data = (try? Data(contentsOf: URL(fileURLWithPath: p.dest))) ?? Data()
            manifestHandle.write(Data(manifestLine(p.file, bytes: p.localSize ?? data.count, sha: sha256Hex(data)).utf8))
            print("skip \(p.file.name) (already present)")
            continue
        }
        // Rate limit: a random pause between downloads, default 3s plus 0-2s
        // jitter (the reference tool's 3-5s band). The first download goes
        // straight out; retries carry their own backoff.
        if downloadsStarted > 0, opts.minDelay > 0 {
            Thread.sleep(forTimeInterval: Double.random(in: opts.minDelay...(opts.minDelay + 2.0)))
        }
        downloadsStarted += 1
        do {
            let data = try downloadVerified(p.file, cookie: cookie)
            try fm.createDirectory(atPath: (p.dest as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            let partPath = p.dest + ".part"
            try data.write(to: URL(fileURLWithPath: partPath))
            if fm.fileExists(atPath: p.dest) { try fm.removeItem(atPath: p.dest) }
            try fm.moveItem(atPath: partPath, toPath: p.dest)
            manifestHandle.write(Data(manifestLine(p.file, bytes: data.count, sha: sha256Hex(data)).utf8))
            fetched += 1
            totalBytes += data.count
            print("fetch \(p.file.name) (\(data.count) bytes)")
        } catch let e as SessionExpiredFault {
            eprint("cloudfetch: \(e.message)")
            throw e // abort: every remaining file would fail the same way
        } catch {
            failed += 1
            eprint("cloudfetch: failed \(p.file.name): \(error)")
        }
    }
    eprint("cloudfetch: fetched \(fetched), skipped \(skipped), failed \(failed); \(totalBytes) bytes downloaded")
    eprint("cloudfetch: manifest: \(manifestURL.path)")
    if failed > 0 {
        throw RuntimeFault("\(failed) file(s) failed; see the errors above")
    }
}

// MARK: - import (restore a fetched cloud tree into the save root)
//
// Closes the fetch -> play loop: takes the tree fetch downloaded (the
// cloud-import dir with Nolla_Games_Noita/... plus cloudfetch-manifest.txt)
// and restores it into the save root, the house-precedent rules:
//
// - snapshot first (save-snapshot's rule): the whole current save is copied
//   into ~/Library/Application Support/noitaforge/snapshots before anything
//   is written, and a failed snapshot refuses the import
// - verify before copying: every fetched file is sha256-checked against its
//   cloudfetch-manifest.txt line; any failure refuses the whole import
// - refuse to overwrite an existing slot without --force
// - path safety per the wak precedent: component checks, no symlinks in the
//   fetched tree, every destination re-checked to be under the save root
// - never write into the game dir or the repo tree (absolute refusals)
//
// The save root resolves like the house tools: $NOITAFORGE_SAVE, else the
// default under ~/Library/Application Support/noitaforge/AppData/LocalLow.

func saveRootDir() -> String {
    let v = nonEmpty(ProcessInfo.processInfo.environment["NOITAFORGE_SAVE"])
        ?? homeDir() + "/Library/Application Support/noitaforge/AppData/LocalLow/Nolla_Games_Noita"
    return rebaseIfRelative(v)
}

// The wak.swift precedent: standardised, symlink-resolved, rebased.
func resolvedPath(_ p: String) -> String {
    let abs = rebaseIfRelative(p)
    let std = (abs as NSString).standardizingPath
    return (std as NSString).resolvingSymlinksInPath
}

func isUnder(_ path: String, _ root: String) -> Bool {
    path == root || path.hasPrefix(root + "/")
}

// The game dir resolves like mod.swift / wak.swift:
// $NOITAFORGE_GAME_DIR (or the deprecated $NOITA_DIR), else the wizard's
// recorded file, else the default install.
func gameDirValue() -> String {
    if let g = nonEmpty(ProcessInfo.processInfo.environment["NOITAFORGE_GAME_DIR"])
        ?? nonEmpty(ProcessInfo.processInfo.environment["NOITA_DIR"]) {
        return rebaseIfRelative(g)
    }
    let recorded = homeDir() + "/Library/Application Support/noitaforge/noita"
    if let s = try? String(contentsOfFile: recorded, encoding: .utf8) {
        var t = ""
        for sc in s.unicodeScalars where sc != "\r" && sc != "\n" { t.unicodeScalars.append(sc) }
        if !t.isEmpty { return rebaseIfRelative(t) }
    }
    return homeDir() + "/Library/Application Support/noitaforge/game"
}

func repoRoot(upFrom path: String) -> String? {
    var cur = resolvedPath(path)
    while true {
        if fm.fileExists(atPath: cur + "/.git") { return cur }
        let parent = (cur as NSString).deletingLastPathComponent
        if parent == cur { return nil }
        cur = parent
    }
}

struct ImportOpts {
    var appid = DEFAULT_APPID
    var from: String?
    var force = false
    var dryRun = false
}

func parseImportArgs(_ args: [String]) throws -> ImportOpts {
    var opts = ImportOpts()
    var i = 0
    while i < args.count {
        switch args[i] {
        case "--appid":
            guard i + 1 < args.count else { throw UsageFault("import: --appid needs a value") }
            opts.appid = args[i + 1]; i += 2
        case "--from":
            guard i + 1 < args.count else { throw UsageFault("import: --from needs a value") }
            opts.from = args[i + 1]; i += 2
        case "--force":
            opts.force = true; i += 1
        case "--dry-run":
            opts.dryRun = true; i += 1
        default:
            throw UsageFault("import: unknown option \"\(args[i])\" (try noitaforge-cloudfetch with no arguments for usage)")
        }
    }
    try validateAppid(opts.appid)
    return opts
}

struct ImportFile {
    let rel: String   // "Nolla_Games_Noita/save00/player.xml", verbatim
    let path: String  // absolute path inside the fetched tree
    let size: Int
}

// Walk the fetched tree. Symlinks are refused outright (a fetched tree from
// this tool has none; anything else is an escape attempt). The top level must
// be the Nolla_Games_Noita directory plus the manifest.
func walkFetchedTree(fromDir: String) throws -> [ImportFile] {
    var isDir: ObjCBool = false
    guard fm.fileExists(atPath: fromDir, isDirectory: &isDir), isDir.boolValue else {
        throw RuntimeFault("--from is not a directory: \(fromDir)")
    }
    let root = resolvedPath(fromDir)
    guard let top = try? fm.contentsOfDirectory(atPath: fromDir) else {
        throw RuntimeFault("cannot read the fetched tree at \(fromDir)")
    }
    var files: [ImportFile] = []
    func walk(_ dir: String, _ relPrefix: String) throws {
        let entries = (try? fm.contentsOfDirectory(atPath: dir)) ?? []
        for e in entries.sorted() {
            let full = dir + "/" + e
            let rel = relPrefix + e
            var isD: ObjCBool = false
            guard fm.fileExists(atPath: full, isDirectory: &isD) else { continue }
            // Symlinks anywhere in the tree are refused.
            if (try? fm.destinationOfSymbolicLink(atPath: full)) != nil {
                throw RuntimeFault("refusing a symlink in the fetched tree: \(rel)")
            }
            if isD.boolValue {
                guard isUnder(resolvedPath(full), root) else {
                    throw RuntimeFault("refusing a directory that escapes the fetched tree: \(rel)")
                }
                try walk(full, rel + "/")
            } else {
                guard let attrs = try? fm.attributesOfItem(atPath: full), let size = attrs[.size] as? Int else { continue }
                // Component safety per the wak precedent.
                for comp in rel.split(separator: "/", omittingEmptySubsequences: false) {
                    guard !comp.isEmpty, comp != ".", comp != "..", !comp.contains("\\") else {
                        throw RuntimeFault("refusing an unsafe path in the fetched tree: \(rel)")
                    }
                }
                files.append(ImportFile(rel: rel, path: resolvedPath(full), size: size))
            }
        }
    }
    for e in top.sorted() {
        let full = fromDir + "/" + e
        var isD: ObjCBool = false
        guard fm.fileExists(atPath: full, isDirectory: &isD) else { continue }
        if e == "cloudfetch-manifest.txt" { continue } // the manifest is not save data
        guard e == "Nolla_Games_Noita", isD.boolValue else {
            throw RuntimeFault("unexpected top-level entry \"\(e)\" in \(fromDir); expected Nolla_Games_Noita/ (and cloudfetch-manifest.txt)")
        }
        try walk(full, e + "/")
    }
    return files
}

struct ManifestEntry { let name: String; let bytes: Int; let date: String; let sha: String }

func readImportManifest(fromDir: String) throws -> [String: ManifestEntry] {
    let path = fromDir + "/cloudfetch-manifest.txt"
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else {
        throw RuntimeFault("no cloudfetch-manifest.txt under \(fromDir); the fetched bytes cannot be verified, refusing to import (fetch with this tool first)")
    }
    var map: [String: ManifestEntry] = [:]
    for line in text.split(separator: "\n") {
        let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        guard f.count >= 4 else { continue }
        map[f[0]] = ManifestEntry(name: f[0], bytes: Int(f[1]) ?? -1, date: f[2], sha: f[3])
    }
    guard !map.isEmpty else {
        throw RuntimeFault("cloudfetch-manifest.txt under \(fromDir) is empty; refusing to import")
    }
    return map
}

// "Nolla_Games_Noita/save00/player.xml" -> slot "save00"; a file directly
// under Nolla_Games_Noita/ has no slot (nil).
func slotOf(rel: String) -> String? {
    guard let rest = rel.range(of: "Nolla_Games_Noita/") else { return nil }
    let comps = rel[rest.upperBound...].split(separator: "/", omittingEmptySubsequences: false)
    guard comps.count >= 2 else { return nil }
    let first = String(comps[0])
    guard first.hasPrefix("save"), first.dropFirst(4).allSatisfy({ $0.isNumber }), !first.dropFirst(4).isEmpty else { return nil }
    return first
}

struct ImportItem {
    let file: ImportFile
    let dest: String
    let slot: String?
}

func createImportSnapshot(saveRoot: String) throws -> String? {
    var isDir: ObjCBool = false
    guard fm.fileExists(atPath: saveRoot, isDirectory: &isDir), isDir.boolValue else {
        return nil // no existing save: nothing to protect
    }
    let snapRoot = homeDir() + "/Library/Application Support/noitaforge/snapshots"
    let df = DateFormatter()
    df.locale = Locale(identifier: "en_US_POSIX")
    df.dateFormat = "yyyyLLdd-HHmmss"
    var name = "pre-import-" + df.string(from: Date())
    var dest = snapRoot + "/" + name
    var n = 2
    while fm.fileExists(atPath: dest) {
        name = "pre-import-" + df.string(from: Date()) + "-\(n)"
        dest = snapRoot + "/" + name
        n += 1
    }
    do {
        try fm.createDirectory(atPath: snapRoot, withIntermediateDirectories: true)
        try fm.copyItem(atPath: saveRoot, toPath: dest)
    } catch {
        throw RuntimeFault("the save snapshot failed (\(error)); refusing to import (save-snapshot's rule: snapshot first, or nothing)")
    }
    return dest
}

func runImport(_ opts: ImportOpts) throws {
    let fromDir = resolvedPath(opts.from ?? homeDir() + "/Library/Application Support/noitaforge/cloud-import/\(opts.appid)")
    let saveRoot = resolvedPath(saveRootDir())

    // Absolute refusals: the game dir and the repo tree (the wak precedent).
    let gameDir = resolvedPath(gameDirValue())
    if isUnder(saveRoot, gameDir) {
        throw RuntimeFault("refusing to import into the game directory \(gameDir) (save root: \(saveRoot))")
    }
    if let repo = repoRoot(upFrom: cwdPath), isUnder(saveRoot, repo) {
        throw RuntimeFault("refusing to import into the repo tree \(repo) (save root: \(saveRoot))")
    }
    if let repo = repoRoot(upFrom: saveRoot), isUnder(saveRoot, repo) {
        throw RuntimeFault("refusing to import into the repo tree \(repo) (save root: \(saveRoot))")
    }
    if saveRoot == fromDir {
        throw RuntimeFault("the save root and the fetched tree are the same path: \(saveRoot)")
    }

    let files = try walkFetchedTree(fromDir: fromDir)
    guard !files.isEmpty else {
        throw RuntimeFault("the fetched tree at \(fromDir) holds no files")
    }
    let manifest = try readImportManifest(fromDir: fromDir)

    // Map to destinations and group by slot.
    var items: [ImportItem] = []
    var unverified: [String] = []
    for f in files {
        guard let relTail = f.rel.range(of: "Nolla_Games_Noita/") else {
            throw RuntimeFault("internal: unexpected remote name shape: \(f.rel)")
        }
        let rel = String(f.rel[relTail.upperBound...]) // save00/player.xml
        let dest = saveRoot + "/" + rel
        guard isUnder(dest, saveRoot) else {
            throw RuntimeFault("refusing a destination outside the save root: \(dest)")
        }
        items.append(ImportItem(file: f, dest: dest, slot: slotOf(rel: f.rel)))
        // Verify the fetched bytes against the manifest before anything else.
        guard let entry = manifest[f.rel] else {
            unverified.append("\(f.rel): no manifest entry")
            continue
        }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: f.path)) else {
            unverified.append("\(f.rel): cannot be read")
            continue
        }
        let sha = sha256Hex(data)
        if sha != entry.sha {
            unverified.append("\(f.rel): sha256 mismatch (manifest \(entry.sha), fetched \(sha))")
        }
    }
    if !unverified.isEmpty {
        throw RuntimeFault("verification failed, refusing to import:\n  " + unverified.joined(separator: "\n  "))
    }

    // Which target slots (or root files) already exist in the save?
    var existingSlots: [String] = []
    var existingFiles: [String] = []
    for it in items {
        if let slot = it.slot {
            let slotDir = saveRoot + "/" + slot
            var isD: ObjCBool = false
            if fm.fileExists(atPath: slotDir, isDirectory: &isD), isD.boolValue, !existingSlots.contains(slot) {
                existingSlots.append(slot)
            }
        } else if fm.fileExists(atPath: it.dest) {
            existingFiles.append(it.file.rel)
        }
    }

    if opts.dryRun {
        eprint("cloudfetch: dry run: \(items.count) file(s) from \(fromDir) into \(saveRoot)")
        if fm.fileExists(atPath: saveRoot) {
            eprint("cloudfetch: dry run: a snapshot of the current save would be taken first (snapshots/pre-import-<timestamp>)")
        } else {
            eprint("cloudfetch: dry run: no existing save at \(saveRoot), no snapshot needed")
        }
        for it in items {
            let note = it.slot != nil && existingSlots.contains(it.slot!) ? " [slot \(it.slot!) exists: would be overwritten]" : ""
            print("[import] \(it.file.rel) (\(it.file.size) bytes) -> \(it.dest)\(note)")
        }
        if !existingSlots.isEmpty || !existingFiles.isEmpty {
            eprint("cloudfetch: dry run: existing save content found; --force would be required")
        }
        return
    }

    // Overwrite decisions: an existing slot (or an existing root file) needs
    // --force; without it the whole import is refused (nothing is written).
    if !existingSlots.isEmpty || !existingFiles.isEmpty {
        guard opts.force else {
            var reasons: [String] = []
            if !existingSlots.isEmpty { reasons.append("slot(s) " + existingSlots.joined(separator: ", ") + " already exist in the save") }
            if !existingFiles.isEmpty { reasons.append("file(s) " + existingFiles.joined(separator: ", ") + " already exist in the save") }
            throw RuntimeFault("refusing to overwrite: \(reasons.joined(separator: " and ")); re-run with --force (a snapshot of the current save is taken first)")
        }
    }

    // Snapshot first (save-snapshot's rule), then copy.
    let snapshot = try createImportSnapshot(saveRoot: saveRoot)
    var imported = 0
    for it in items {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: it.file.path)) else {
            throw RuntimeFault("cannot re-read \(it.file.rel) after verification")
        }
        let parent = (it.dest as NSString).deletingLastPathComponent
        try fm.createDirectory(atPath: parent, withIntermediateDirectories: true)
        try data.write(to: URL(fileURLWithPath: it.dest))
        imported += 1
        print("import \(it.file.rel) -> \(it.dest)")
    }
    eprint("cloudfetch: imported \(imported) file(s) into \(saveRoot)")
    if let snapshot = snapshot {
        eprint("cloudfetch: snapshot of the previous save: \(snapshot)")
    } else {
        eprint("cloudfetch: no previous save existed; no snapshot taken")
    }
}

// MARK: - dispatch

func runCLI(_ argv: [String]) -> Int32 {
    let args = Array(argv.dropFirst())
    guard let verb = args.first else {
        printUsage()
        return 2
    }
    let rest = Array(args.dropFirst())
    do {
        switch verb {
        case "session": try runSession(rest)
        case "login": try cmdLogin(rest)
        case "list": try runList(parseListArgs(rest))
        case "fetch": try runFetch(parseFetchArgs(rest))
        case "import": try runImport(parseImportArgs(rest))
        default:
            throw UsageFault("unknown command \"\(verb)\"; run noitaforge-cloudfetch with no arguments for usage")
        }
        return 0
    } catch let e as UsageFault {
        eprint("cloudfetch: \(e.message)")
        return 2
    } catch let e as SessionExpiredFault {
        eprint("cloudfetch: \(e.message)")
        return 1
    } catch let e as RuntimeFault {
        eprint("cloudfetch: \(e.message)")
        return 1
    } catch {
        eprint("cloudfetch: \(error)")
        return 1
    }
}

@main
struct CloudFetchMain {
    static func main() {
        // A pipe (the companion app, CI) fully buffers stdout; the login
        // flows stream prompts, QR codes and status through it as they
        // happen. Line buffering keeps a pipe as live as a terminal.
        setvbuf(stdout, nil, _IOLBF, 0)
#if CLOUDFETCH_TEST
        runCloudFetchTestHarness(CommandLine.arguments)
#else
        exit(runCLI(CommandLine.arguments))
#endif
    }
}
