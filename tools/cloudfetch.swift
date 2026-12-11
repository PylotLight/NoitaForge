import Foundation
import Security
import CryptoKit
import Darwin

// cloudfetch.swift — native Steam Cloud fetch tool for NoitaForge
// (docs/STEAM-CLOUD-FETCH.md): lists and fetches Steam Cloud files through
// Steam's web remote-storage pages, because the macOS Steam client refuses to
// sync the legacy Windows-era AutoCloud uploads ("Skipping download ... to our
// platform"; see docs/DEVELOPMENT.md, Steam integration). Single-file top-level
// script like wak.swift / mod.swift; built with no -O by build_setup_gui.sh.
//
// The tool never stores a Steam password. `login` prompts for one (hidden at
// a TTY), uses it in memory only to encrypt it for Steam's RSA login endpoint,
// and keeps the resulting steamLoginSecure cookie in the macOS Keychain
// (service noitaforge-cloudfetch, account steamLoginSecure). `session set`
// takes a pasted cookie as the fallback. Neither path writes a password or
// cookie to disk or logs; session status never prints the value.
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
// Built for the offline harness too: with CLOUDFETCH_TEST defined the entry
// point below calls into tools/cloudfetch_test.swift instead of running the
// CLI (see that file's header for the two-step build).

// MARK: - output, errors, small helpers

let fm = FileManager.default

func eprint(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }

struct UsageFault: Error { // exit 2
    let message: String
    init(_ m: String) { message = m }
}
struct RuntimeFault: Error { // exit 1
    let message: String
    init(_ m: String) { message = m }
}
struct SessionExpiredFault: Error { // exit 1, never retried
    let message: String
    init(_ m: String) { message = m }
}

func nonEmpty(_ s: String?) -> String? {
    guard let s = s, !s.isEmpty else { return nil }
    return s
}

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
    "  login [<username>]                           interactive Steam login (no devtools, no",
    "                                                cookie pasting): hidden password prompt,",
    "                                                Steam Guard code when asked, and the",
    "                                                resulting steamLoginSecure cookie straight",
    "                                                into the Keychain. The password is",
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
    "",
    "--appid defaults to 881100 (Noita); --filter is a case-insensitive substring of the",
    "remote name. list also takes --vdf <path> for machines with several Steam accounts.",
    "fetch also takes --min-delay (default 3 seconds; each download after the first waits",
    "a random extra 0-2 seconds) and --dry-run.",
    "",
    "The cookie lives only in the Keychain (service noitaforge-cloudfetch, account",
    "steamLoginSecure) and in this process's memory; the login password lives in",
    "memory only, never on disk or in logs. Exit codes: 0 ok, 1 runtime error,",
    "2 usage error.",
]

func printUsage() {
    FileHandle.standardOutput.write(Data((USAGE_LINES.joined(separator: "\n") + "\n").utf8))
}

func validateAppid(_ appid: String) throws {
    guard !appid.isEmpty, appid.allSatisfy({ $0.isNumber }) else {
        throw UsageFault("--appid must be digits only (got \"\(appid)\")")
    }
}

// MARK: - Keychain (Security framework generic password)

func keychainService() -> String {
    // Testable: the offline harness points this at a throwaway service so the
    // owner's stored cookie is never touched.
    nonEmpty(ProcessInfo.processInfo.environment["NOITAFORGE_CLOUDFETCH_SERVICE"]) ?? "noitaforge-cloudfetch"
}

let KEYCHAIN_ACCOUNT = "steamLoginSecure"

func keychainQueryBase() -> [String: Any] {
    [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: keychainService(),
        kSecAttrAccount as String: KEYCHAIN_ACCOUNT,
    ]
}

struct KeychainEntry {
    let value: String
    let modified: Date?
}

func keychainCopy() throws -> KeychainEntry? {
    var q = keychainQueryBase()
    q[kSecReturnData as String] = true
    q[kSecReturnAttributes as String] = true
    q[kSecMatchLimit as String] = kSecMatchLimitOne
    var item: CFTypeRef?
    let status = SecItemCopyMatching(q as CFDictionary, &item)
    switch status {
    case errSecSuccess:
        guard let dict = item as? [String: Any],
              let data = dict[kSecValueData as String] as? Data,
              let value = String(data: data, encoding: .utf8) else {
            throw RuntimeFault("the Keychain entry is unreadable (OSStatus \(status))")
        }
        return KeychainEntry(value: value, modified: dict[kSecAttrModificationDate as String] as? Date)
    case errSecItemNotFound:
        return nil
    default:
        throw RuntimeFault("Keychain read failed with OSStatus \(status); is the login keychain unlocked?")
    }
}

func keychainSave(_ value: String) throws {
    var q = keychainQueryBase()
    SecItemDelete(q as CFDictionary) // clear any previous value first; result ignored
    q[kSecValueData as String] = Data(value.utf8)
    let status = SecItemAdd(q as CFDictionary, nil)
    guard status == errSecSuccess else {
        throw RuntimeFault("Keychain write failed with OSStatus \(status); is the login keychain unlocked?")
    }
}

func keychainDelete() -> OSStatus {
    SecItemDelete(keychainQueryBase() as CFDictionary)
}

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

func ageString(_ then: Date, now: Date = Date()) -> String {
    let secs = now.timeIntervalSince(then)
    if secs < 0 { return "in the future (clock skew?)" }
    if secs < 90 { return "just now" }
    if secs < 90 * 60 { return "\(Int(secs / 60)) minutes ago" }
    if secs < 36 * 3600 { return "\(Int(secs / 3600)) hours ago" }
    return "\(Int(secs / 86400)) days ago"
}

// Returns the report text; the dispatcher prints it. Pure apart from the
// Keychain read, so the offline harness can assert on it directly.
func sessionStatusText() -> String {
    let svc = keychainService()
    do {
        guard let entry = try keychainCopy() else {
            return "no session (service \"\(svc)\", account \"\(KEYCHAIN_ACCOUNT)\"); run: noitaforge-cloudfetch session set"
        }
        var lines = ["session present (service \"\(svc)\", account \"\(KEYCHAIN_ACCOUNT)\")"]
        if let mod = entry.modified {
            let df = DateFormatter()
            df.locale = Locale(identifier: "en_US_POSIX")
            df.dateFormat = "yyyy-MM-dd HH:mm"
            lines.append("  updated: \(df.string(from: mod)) (\(ageString(mod)))")
        } else {
            lines.append("  updated: unknown")
        }
        return lines.joined(separator: "\n")
    } catch let e as RuntimeFault {
        return "session unknown: \(e.message)"
    } catch {
        return "session unknown: \(error)"
    }
}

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

// MARK: - login (the interactive Steam web login flow)
//
// The flow pinned from the reference stack scsd relies on (bukson/steampy 1.2.0
// LoginExecutor plus scsd's 2025-02-14 auth.py overrides), read-only:
//
//   1. GET https://steamcommunity.com/                       (seed cookies)
//   2. GET api IAuthenticationService/GetPasswordRSAPublicKey/v1?account_name=X
//      -> response.{publickey_mod, publickey_exp, timestamp}; Steam may answer
//      200 with an empty response, so this retries up to 5 times (scsd hotfix)
//   3. RSA PKCS#1 v1.5 encrypt the password with that key, base64 it
//   4. POST api IAuthenticationService/BeginAuthSessionViaCredentials/v1
//      {persistence, encrypted_password, account_name, encryption_timestamp}
//      -> response.{client_id, steamid, request_id}; captcha_needed /
//      requires_twofactor flags sit alongside
//   5. Steam Guard: POST .../UpdateAuthSessionWithSteamGuardCode/v1
//      {client_id, steamid, code_type: 3 (mobile authenticator), code}
//   6. POST .../PollAuthSessionStatus/v1 {client_id, request_id}
//      -> response.refresh_token (the library polls once; this tool polls a
//      bounded loop so an app-side confirmation can land)
//   7. POST https://login.steampowered.com/jwt/finalizelogin (multipart, per
//      the scsd hotfix) {nonce: refresh_token, sessionid, redir}
//      -> sets steamLoginSecure; the JSON carries transfer_info + steamID
//   8. POST each transfer_info entry (params + steamID, per the scsd hotfix)
//   9. take steamLoginSecure out of the run's cookie jar
//
// Password stance: the password exists only in this process's memory, between
// the hidden prompt and the RSA step. It is never written anywhere, never
// logged, and never interpolated into an error message; the only thing that
// leaves the process is the resulting steamLoginSecure cookie into the
// Keychain. The Steam Guard code is prompted visibly (single-use, 30-second
// rotation, typo feedback matters) and is likewise never logged.
//
// Valve changes this flow over the years (the reference tool itself carries
// two 2025 hotfixes). Every step here checks the response shape it expects;
// anything else raises the drift error below, which always points at the
// cookie-paste fallback so login can never brick the tool.

let LOGIN_DRIFT = "login flow drifted; use 'session set' with a pasted cookie"

// MARK: RSA (PKCS#1 v1.5, matching python-rsa's encrypt used by steampy)

func errDesc(_ e: Unmanaged<CFError>?) -> String {
    if let e = e {
        let err: CFError = e.takeRetainedValue()
        return "\(err)"
    }
    return "unknown error"
}

// Steam serves the modulus and exponent as hex strings.
func hexToBytes(_ hex: String) -> Data? {
    var s = hex.trimmingCharacters(in: .whitespacesAndNewlines)
    if s.isEmpty { return nil }
    if s.count % 2 == 1 { s = "0" + s }
    var data = Data()
    var i = s.startIndex
    while i < s.endIndex {
        let j = s.index(i, offsetBy: 2)
        guard let b = UInt8(s[i..<j], radix: 16) else { return nil }
        data.append(b)
        i = j
    }
    return data.isEmpty ? nil : data
}

func derLength(_ n: Int) -> Data {
    if n < 0x80 { return Data([UInt8(n)]) }
    var bytes: [UInt8] = []
    var v = n
    while v > 0 { bytes.insert(UInt8(v & 0xFF), at: 0); v >>= 8 }
    var out = Data([UInt8(0x80 | bytes.count)])
    out.append(contentsOf: bytes)
    return out
}

func derInteger(_ bytes: Data) -> Data {
    var b = bytes
    while b.count > 1, b.first == 0 { b = b.dropFirst() } // strip redundant zeros
    var content = Data()
    if let first = b.first, first & 0x80 != 0 { content.append(0x00) } // positive INTEGER
    content.append(contentsOf: b)
    var out = Data([0x02])
    out.append(derLength(content.count))
    out.append(content)
    return out
}

// DER SubjectPublicKeyInfo for an RSA public key (validated byte-for-byte
// against Apple's own key export in the development probes).
func rsaPublicKeySPKIData(modulus: Data, exponent: Data) -> Data {
    let algo = Data([0x30, 0x0D, 0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01, 0x05, 0x00])
    let modInt = derInteger(modulus)
    let expInt = derInteger(exponent)
    var rsaKeyContent = Data()
    rsaKeyContent.append(modInt)
    rsaKeyContent.append(expInt)
    var rsaKey = Data([0x30])
    rsaKey.append(derLength(rsaKeyContent.count))
    rsaKey.append(rsaKeyContent)
    var bitString = Data([0x00]) // zero unused bits
    bitString.append(rsaKey)
    let bitLen = derLength(bitString.count)
    var spki = Data([0x30])
    spki.append(derLength(algo.count + 1 + bitLen.count + bitString.count))
    spki.append(algo)
    spki.append(Data([0x03]))
    spki.append(bitLen)
    spki.append(bitString)
    return spki
}

func rsaEncryptPKCS1(spkData: Data, sizeBits: Int, message: Data) throws -> Data {
    var err: Unmanaged<CFError>?
    let attrs = [
        kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
        kSecAttrKeyClass as String: kSecAttrKeyClassPublic,
        kSecAttrKeySizeInBits as String: sizeBits,
    ] as CFDictionary
    guard let key = SecKeyCreateWithData(spkData as CFData, attrs, &err) else {
        throw RuntimeFault("could not import Steam's RSA key (\(errDesc(err))); \(LOGIN_DRIFT)")
    }
    guard let cipher = SecKeyCreateEncryptedData(key, SecKeyAlgorithm.rsaEncryptionPKCS1, message as CFData, &err) else {
        throw RuntimeFault("could not encrypt the password with Steam's RSA key (\(errDesc(err))); \(LOGIN_DRIFT)")
    }
    return cipher as Data
}

// MARK: JSON helpers (Steam mixes bools, ints and strings in its flags)

func parseJSON(_ text: String) -> [String: Any]? {
    guard let data = text.data(using: .utf8) else { return nil }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
}

func jsonTruthy(_ v: Any?) -> Bool {
    if let b = v as? Bool { return b }
    if let n = v as? NSNumber { return n.intValue != 0 }
    if let s = v as? String {
        let t = s.lowercased()
        return !s.isEmpty && t != "0" && t != "false"
    }
    return false
}

func jsonString(_ v: Any?) -> String? {
    if let s = v as? String { return s }
    if let n = v as? NSNumber { return n.stringValue }
    return nil
}

// Steam error messages go into our errors; keep them one line and bounded.
// They can never contain the password (it was never sent in the clear), but
// sanitising is cheap and the stance is "nothing sensitive ever leaves".
func sanitizeSteamMessage(_ s: String) -> String {
    let spaced = s.replacingOccurrences(of: "\n", with: " ")
        .replacingOccurrences(of: "\r", with: " ")
        .replacingOccurrences(of: "\t", with: " ")
    let collapsed = spaced.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    return String(collapsed.prefix(200))
}

// MARK: login transport (injectable so the offline harness can mock it)

struct LoginReply {
    let status: Int
    let body: String
}

enum LoginBodyEncoding { case urlEncoded, multipart }

struct LoginHTTP {
    let perform: (_ method: String, _ url: String, _ form: [String: String]?, _ encoding: LoginBodyEncoding) throws -> LoginReply
    let cookie: (_ name: String) -> String?
}

func formURLEncoded(_ form: [String: String]) -> String {
    form.keys.sorted().map { k in
        let v = form[k] ?? ""
        let ek = k.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? k
        let ev = v.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        return "\(ek)=\(ev)"
    }.joined(separator: "&")
}

// requests renders (None, value) file fields like this; the scsd hotfix posts
// finalizelogin and the transfer redirects this way.
func multipartBody(_ form: [String: String]) -> (String, String) {
    let boundary = "--------------------------cloudfetch\(UInt32.random(in: 0...UInt32.max))"
    var body = ""
    for k in form.keys.sorted() {
        body += "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(k)\"\r\n\r\n\(form[k] ?? "")\r\n"
    }
    body += "--\(boundary)--\r\n"
    return ("multipart/form-data; boundary=\(boundary)", body)
}

// One URLSession for the whole login run, with a dedicated in-memory cookie
// storage that is never persisted. Referer/Origin are set on every request the
// way the reference library does for its API calls.
final class LoginTransport {
    let storage = HTTPCookieStorage()
    let session: URLSession

    init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpCookieStorage = storage
        cfg.timeoutIntervalForRequest = 60
        cfg.timeoutIntervalForResource = 120
        session = URLSession(configuration: cfg)
    }

    deinit { session.finishTasksAndInvalidate() }

    func perform(_ method: String, _ urlStr: String, _ form: [String: String]?, _ encoding: LoginBodyEncoding) throws -> LoginReply {
        guard let url = URL(string: urlStr) else { throw RuntimeFault("bad URL: \(urlStr)") }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("noitaforge-cloudfetch/1.0", forHTTPHeaderField: "User-Agent")
        req.setValue("https://steamcommunity.com/", forHTTPHeaderField: "Referer")
        req.setValue("https://steamcommunity.com", forHTTPHeaderField: "Origin")
        if let form = form, !form.isEmpty {
            switch encoding {
            case .urlEncoded:
                req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
                req.httpBody = Data(formURLEncoded(form).utf8)
            case .multipart:
                let (contentType, body) = multipartBody(form)
                req.setValue(contentType, forHTTPHeaderField: "Content-Type")
                req.httpBody = Data(body.utf8)
            }
        }
        let sem = DispatchSemaphore(value: 0)
        var result: Result<(Int, Data), Error>? = nil
        let task = session.dataTask(with: req) { data, resp, err in
            if let err = err {
                result = .failure(RuntimeFault("the login request to \(urlStr) failed: \(err.localizedDescription)"))
            } else if let http = resp as? HTTPURLResponse, let data = data {
                result = .success((http.statusCode, data))
            } else {
                result = .failure(RuntimeFault("the login request to \(urlStr) produced no response"))
            }
            sem.signal()
        }
        task.resume()
        guard sem.wait(timeout: .now() + .seconds(180)) == .success else {
            throw RuntimeFault("the login request to \(urlStr) timed out")
        }
        guard let result = result else { throw RuntimeFault("the login request to \(urlStr) produced no result") }
        let (status, data) = try result.get()
        return LoginReply(status: status, body: String(decoding: data, as: UTF8.self))
    }

    func cookie(_ name: String) -> String? {
        let cookies = storage.cookies ?? []
        if let c = cookies.first(where: { $0.name == name && $0.domain.contains("steampowered.com") }) { return c.value }
        return cookies.first(where: { $0.name == name })?.value
    }
}

func realLoginHTTP() -> LoginHTTP {
    let t = LoginTransport()
    return LoginHTTP(
        perform: { method, url, form, encoding in try t.perform(method, url, form, encoding) },
        cookie: { name in t.cookie(name) }
    )
}

// MARK: the flow itself

struct LoginDeps {
    var http: LoginHTTP
    var readUsername: () throws -> String
    var readPassword: () throws -> String
    var readGuardCode: () throws -> String
    var say: (String) -> Void
    var sleep: (Double) -> Void
    var pollInterval: Double = 2.0
    var pollTries: Int = 30
}

struct LoginOutcome {
    let username: String
    let cookie: String
}

let STEAM_API = "https://api.steampowered.com/IAuthenticationService"

func runLoginFlow(usernameArg: String?, deps: LoginDeps) throws -> LoginOutcome {
    // 1. username: argv if given, else a visible prompt (not a secret)
    var username = (usernameArg ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    if username.isEmpty {
        username = try deps.readUsername().trimmingCharacters(in: .whitespacesAndNewlines)
    }
    guard !username.isEmpty else { throw UsageFault("login: empty username") }

    // 2. password: hidden prompt at a TTY, piped read otherwise. In-memory only.
    let password = try deps.readPassword()
    guard !password.isEmpty else { throw UsageFault("login: empty password") }

    // 3. seed the community cookies
    _ = try deps.http.perform("GET", "https://steamcommunity.com/", nil, .urlEncoded)

    // 4. RSA public key (scsd hotfix: Steam may answer 200 with an empty
    // response, so retry up to 5 times)
    var rsaMod: String? = nil
    var rsaExp: String? = nil
    var rsaStamp: String? = nil
    for _ in 0..<5 {
        let acct = username.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? username
        let reply = try deps.http.perform("GET", "\(STEAM_API)/GetPasswordRSAPublicKey/v1?account_name=\(acct)", nil, .urlEncoded)
        if reply.status == 200,
           let json = parseJSON(reply.body),
           let resp = json["response"] as? [String: Any],
           let mod = jsonString(resp["publickey_mod"]),
           let exp = jsonString(resp["publickey_exp"]),
           let stamp = jsonString(resp["timestamp"]),
           !mod.isEmpty, !exp.isEmpty {
            rsaMod = mod; rsaExp = exp; rsaStamp = stamp
            break
        }
    }
    guard let rsaMod = rsaMod, let rsaExp = rsaExp, let rsaStamp = rsaStamp else {
        throw RuntimeFault("could not obtain the RSA key from Steam after 5 tries; \(LOGIN_DRIFT)")
    }

    // 5. encrypt the password (PKCS#1 v1.5, like python-rsa's encrypt)
    guard let modBytes = hexToBytes(rsaMod), let expBytes = hexToBytes(rsaExp) else {
        throw RuntimeFault("Steam returned an unusable RSA key; \(LOGIN_DRIFT)")
    }
    let sizeBits = (modBytes.count - 1) * 8 + (8 - modBytes.first!.leadingZeroBitCount)
    let spki = rsaPublicKeySPKIData(modulus: modBytes, exponent: expBytes)
    let encryptedPassword = try rsaEncryptPKCS1(spkData: spki, sizeBits: sizeBits, message: Data(password.utf8)).base64EncodedString()
    // From here on the password is gone; only its ciphertext travels.

    // 6. BeginAuthSessionViaCredentials
    let beginReply = try deps.http.perform("POST", "\(STEAM_API)/BeginAuthSessionViaCredentials/v1", [
        "persistence": "1",
        "encrypted_password": encryptedPassword,
        "account_name": username,
        "encryption_timestamp": rsaStamp,
    ], .urlEncoded)
    let beginJSON = parseJSON(beginReply.body)
    if beginReply.status == 401 || beginReply.status == 403 {
        let msg = (beginJSON?["message"] as? String).map(sanitizeSteamMessage)
        throw RuntimeFault("login failed: \(msg ?? "Steam rejected the credentials") (HTTP \(beginReply.status))")
    }
    guard let beginJSON = beginJSON else {
        throw RuntimeFault("HTTP \(beginReply.status) from BeginAuthSessionViaCredentials was not JSON; \(LOGIN_DRIFT)")
    }
    if jsonTruthy(beginJSON["captcha_needed"]) {
        throw RuntimeFault("Steam asked for a captcha during login; this tool cannot solve captchas; use 'session set' with a pasted cookie")
    }
    if let success = beginJSON["success"], !jsonTruthy(success) {
        let msg = (beginJSON["message"] as? String).map(sanitizeSteamMessage)
        throw RuntimeFault("login failed: \(msg ?? "Steam rejected the credentials")")
    }
    guard let resp = beginJSON["response"] as? [String: Any], !resp.isEmpty,
          let clientID = resp["client_id"] as? String,
          let steamID = resp["steamid"] as? String,
          let requestID = resp["request_id"] as? String else {
        throw RuntimeFault("BeginAuthSessionViaCredentials returned no session; \(LOGIN_DRIFT)")
    }

    // 7. Steam Guard: the mobile authenticator code (code_type 3). The flag is
    // absent on some responses; the reference tool guards unconditionally, so
    // an absent flag means "prompt for the code".
    var requiresGuard = true
    if let v = beginJSON["requires_twofactor"] { requiresGuard = jsonTruthy(v) }
    if requiresGuard {
        deps.say("Steam Guard: open the Steam mobile app and read the 5-character code under Steam Guard")
        let code = try deps.readGuardCode().trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !code.isEmpty else { throw UsageFault("login: empty Steam Guard code") }
        let guardReply = try deps.http.perform("POST", "\(STEAM_API)/UpdateAuthSessionWithSteamGuardCode/v1", [
            "client_id": clientID,
            "steamid": steamID,
            "code_type": "3",
            "code": code,
        ], .urlEncoded)
        guard guardReply.status == 200, let gJSON = parseJSON(guardReply.body) else {
            if guardReply.status >= 400 && guardReply.status < 500 {
                throw RuntimeFault("Steam Guard code rejected (HTTP \(guardReply.status)); re-run login with a fresh code")
            }
            throw RuntimeFault("HTTP \(guardReply.status) from UpdateAuthSessionWithSteamGuardCode; \(LOGIN_DRIFT)")
        }
        if let success = gJSON["success"], !jsonTruthy(success) {
            let msg = (gJSON["message"] as? String).map(sanitizeSteamMessage)
            throw RuntimeFault("Steam Guard code rejected (\(msg ?? "Steam turned the code down")); re-run login with a fresh code")
        }
        deps.say("if your Steam app is asking you to confirm a login, approve it now; waiting for Steam to finalize")
    } else {
        deps.say("no Steam Guard challenge this time; waiting for Steam to finalize")
    }

    // 8. Poll for the refresh token. The library polls once; this tool polls a
    // bounded loop so an app-side confirmation can land.
    var refreshToken: String? = nil
    for _ in 0..<max(1, deps.pollTries) {
        let pollReply = try deps.http.perform("POST", "\(STEAM_API)/PollAuthSessionStatus/v1", [
            "client_id": clientID,
            "request_id": requestID,
        ], .urlEncoded)
        if pollReply.status == 200,
           let pJSON = parseJSON(pollReply.body),
           let pResp = pJSON["response"] as? [String: Any],
           let token = pResp["refresh_token"] as? String, !token.isEmpty {
            refreshToken = token
            break
        }
        if pollReply.status == 401 || pollReply.status == 403 {
            throw RuntimeFault("the login poll was rejected (HTTP \(pollReply.status)); \(LOGIN_DRIFT)")
        }
        deps.sleep(deps.pollInterval)
    }
    guard let refreshToken = refreshToken else {
        throw RuntimeFault("timed out waiting for Steam to confirm the login; re-run login")
    }

    // 9. Finalize (multipart, per the scsd hotfix)
    guard let sessionID = deps.http.cookie("sessionid"), !sessionID.isEmpty else {
        throw RuntimeFault("no sessionid cookie came back from steamcommunity.com; \(LOGIN_DRIFT)")
    }
    let redir = "https://steamcommunity.com/login/home/?goto="
    let finalReply = try deps.http.perform("POST", "https://login.steampowered.com/jwt/finalizelogin", [
        "nonce": refreshToken,
        "sessionid": sessionID,
        "redir": redir,
    ], .multipart)
    guard finalReply.status == 200, let finalJSON = parseJSON(finalReply.body) else {
        throw RuntimeFault("HTTP \(finalReply.status) from jwt/finalizelogin; \(LOGIN_DRIFT)")
    }
    guard let transferInfo = finalJSON["transfer_info"] as? [[String: Any]],
          let finalSteamID = finalJSON["steamID"] as? String else {
        throw RuntimeFault("finalizelogin returned no transfer_info; \(LOGIN_DRIFT)")
    }

    // 10. The transfer redirects (best effort; the library never checks them)
    for entry in transferInfo {
        guard let url = entry["url"] as? String, let params = entry["params"] as? [String: Any] else { continue }
        var fields: [String: String] = [:]
        for (k, v) in params { fields[k] = jsonString(v) ?? "\(v)" }
        fields["steamID"] = finalSteamID // the scsd hotfix adds this
        _ = try? deps.http.perform("POST", url, fields, .multipart)
    }

    // 11. Capture the cookie
    guard let cookie = deps.http.cookie("steamLoginSecure"), !cookie.isEmpty else {
        throw RuntimeFault("the login completed but no steamLoginSecure cookie came back; \(LOGIN_DRIFT)")
    }
    return LoginOutcome(username: username, cookie: cookie)
}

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

func realLoginDeps() -> LoginDeps {
    LoginDeps(
        http: realLoginHTTP(),
        readUsername: {
            guard let line = readVisibleLine(prompt: "Steam username") else {
                throw UsageFault("login: no username read from stdin")
            }
            return line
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
        sleep: { Thread.sleep(forTimeInterval: $0) }
    )
}

func cmdLogin(_ args: [String]) throws {
    var username: String? = nil
    for a in args {
        if a.hasPrefix("--") {
            throw UsageFault("login: unknown option \"\(a)\" (the password is never an option: it comes from a prompt)")
        }
        guard username == nil else { throw UsageFault("login: takes at most one username") }
        username = a
    }
    let outcome = try runLoginFlow(usernameArg: username, deps: realLoginDeps())
    try keychainSave(outcome.cookie)
    eprint("cloudfetch: login succeeded for \(outcome.username); the session is stored in the Keychain (service \"\(keychainService())\", account \"\(KEYCHAIN_ACCOUNT)\")")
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

#if CLOUDFETCH_TEST
runCloudFetchTestHarness(CommandLine.arguments)
#else
exit(runCLI(CommandLine.arguments))
#endif