import Foundation
import Security
import CoreImage
import ImageIO

// cloudfetch_core.swift — the shared core of the Steam Cloud tools, compiled
// into both the CLI (tools/cloudfetch.swift -> build/native/noitaforge-cloudfetch)
// and the setup app (tools/setup_gui/SetupApp.swift -> build/gui/Setup), the
// wakmodel.swift multi-file precedent. Library file: declarations only, no
// top-level code, no CLI concerns (no prompts, no printing of verbs).
//
// What lives here:
// - the error types the CLI maps to exit codes (UsageFault 2, RuntimeFault 1,
//   SessionExpiredFault 1)
// - the macOS Keychain credential store (service noitaforge-cloudfetch,
//   account steamLoginSecure; NOITAFORGE_CLOUDFETCH_SERVICE overrides the
//   service for tests, so the owner's entry is never touched)
// - the session status report (presence + age, never the value)
// - the interactive Steam web login flow: RSA PKCS#1 v1.5 (SecKey), the
//   steampy/scsd-pinned endpoint sequence, the adaptive Steam Guard step
//   (allowed_confirmations: code vs approval vs choice), the injectable
//   LoginHTTP transport (the offline harness mocks it), and the bounded poll
//   loop
// - the QR login flow (BeginAuthSessionViaQR -> render -> poll -> the shared
//   finalize step), pinned from node-steam-session
// - the QR renderers: the module matrix, the terminal ASCII blocks (CLI) and
//   the CGImage (app card), both from Core Image's CIQRCodeGenerator
//
// Password stance: the login password exists only in memory, encrypted before
// it travels; nothing here writes it anywhere or interpolates it into errors.
// The only thing that leaves the process is the steamLoginSecure cookie into
// the Keychain. See docs/STEAM-CLOUD-FETCH.md.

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
// The owner cancelled a running login (the app's Cancel button); surfaces
// close the sheet quietly instead of showing it as a failure.
struct LoginCancelledFault: Error {}

func nonEmpty(_ s: String?) -> String? {
    guard let s = s, !s.isEmpty else { return nil }
    return s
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
        let entry = KeychainEntry(value: value, modified: dict[kSecAttrModificationDate as String] as? Date)
        // A successful read is an explicit action (login/fetch/session):
        // refresh the non-secret marker so status paths stay prompt-free.
        writeCloudSessionMarker(homeDir: cloudKeychainHomeDir(), modified: entry.modified ?? Date(), account: nil)
        return entry
    case errSecItemNotFound:
        return nil
    default:
        throw RuntimeFault("Keychain read failed with OSStatus \(status); is the login keychain unlocked?")
    }
}

func keychainSave(_ value: String, account: String? = nil) throws {
    var q = keychainQueryBase()
    SecItemDelete(q as CFDictionary) // clear any previous value first; result ignored
    q[kSecValueData as String] = Data(value.utf8)
    if let access = keychainAccessWithTrustedApps() {
        q[kSecAttrAccess as String] = access
    }
    let status = SecItemAdd(q as CFDictionary, nil)
    guard status == errSecSuccess else {
        throw RuntimeFault("Keychain write failed with OSStatus \(status); is the login keychain unlocked?")
    }
    writeCloudSessionMarker(homeDir: cloudKeychainHomeDir(), modified: Date(), account: account)
}

func keychainDelete() -> OSStatus {
    let status = SecItemDelete(keychainQueryBase() as CFDictionary)
    if status == errSecSuccess || status == errSecItemNotFound {
        clearCloudSessionMarker(homeDir: cloudKeychainHomeDir())
    }
    return status
}

// MARK: - cloud-session marker (non-secret presence/age record)
//
// The Keychain item is the only secret store, but reading it at app
// launch prompts whenever the binary's cdhash changed (ad-hoc re-signs).
// Status paths therefore read only this marker file ({modified, account,
// service}); the Keychain is touched solely on explicit login/fetch/
// download/session actions, and every successful save/read rewrites the
// marker. The service tag keeps test-service writes from ever satisfying
// the real reader (and vice versa).

func cloudKeychainHomeDir() -> String {
    nonEmpty(ProcessInfo.processInfo.environment["HOME"]) ?? NSHomeDirectory()
}

func cloudSessionMarkerPath(homeDir: String) -> String {
    homeDir + "/Library/Application Support/noitaforge/cloud-session.json"
}

struct CloudSessionMarker {
    let modified: Date
    let account: String
}

func cloudSessionMarker(homeDir: String) -> CloudSessionMarker? {
    let path = cloudSessionMarkerPath(homeDir: homeDir)
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let ts = obj["modified"] as? TimeInterval else { return nil }
    if let svc = obj["service"] as? String, svc != keychainService() { return nil }
    return CloudSessionMarker(modified: Date(timeIntervalSince1970: ts),
                               account: obj["account"] as? String ?? "")
}

func writeCloudSessionMarker(homeDir: String, modified: Date, account: String?) {
    let acct = nonEmpty(account) ?? cloudSessionMarker(homeDir: homeDir)?.account ?? ""
    let obj: [String: Any] = ["modified": modified.timeIntervalSince1970,
                              "account": acct,
                              "service": keychainService()]
    guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
    let path = cloudSessionMarkerPath(homeDir: homeDir)
    let dir = (path as NSString).deletingLastPathComponent
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    try? data.write(to: URL(fileURLWithPath: path), options: [.atomic])
    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
}

func clearCloudSessionMarker(homeDir: String) {
    let path = cloudSessionMarkerPath(homeDir: homeDir)
    // Only clear a marker belonging to the current service.
    if let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
       let svc = obj["service"] as? String, svc != keychainService() {
        return
    }
    try? FileManager.default.removeItem(atPath: path)
}

// Trusted applications for the item ACL: this executable plus whichever
// siblings exist (dev tree and bundle layouts), so the Setup app and the
// cloudfetch CLI can both read the cookie without repeat prompts after a
// re-sign. Resolved at save time; the next save rewrites the ACL.
func keychainAccessWithTrustedApps() -> SecAccess? {
    let fm = FileManager.default
    var trusted: [SecTrustedApplication] = []
    func add(_ path: String) {
        let p = (path as NSString).standardizingPath
        guard fm.fileExists(atPath: p) else { return }
        var app: SecTrustedApplication?
        let ok = p.withCString { SecTrustedApplicationCreateFromPath($0, &app) } == errSecSuccess
        if ok, let app = app { trusted.append(app) }
    }
    let selfPath = Bundle.main.executablePath ?? CommandLine.arguments[0]
    let selfAbs = selfPath.hasPrefix("/") ? selfPath : fm.currentDirectoryPath + "/" + selfPath
    add(selfAbs)
    let exeDir = (selfAbs as NSString).deletingLastPathComponent
    for cand in [exeDir + "/noitaforge-cloudfetch",
                 exeDir + "/../native/noitaforge-cloudfetch",
                 exeDir + "/../Resources/pipeline/build/native/noitaforge-cloudfetch",
                 exeDir + "/Setup",
                 exeDir + "/../gui/Setup",
                 exeDir + "/../../../../MacOS/Setup"] {
        add(cand)
    }
    guard !trusted.isEmpty else { return nil }
    var access: SecAccess?
    guard SecAccessCreate("" as CFString, trusted as CFArray, &access) == errSecSuccess, let access = access else { return nil }
    return access
}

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
//      {persistence, encrypted_password, account_name, encryption_timestamp,
//      platform_type: 2 (WebBrowser: the store listing needs a web-audience
//      session; see the request-site comment)}
//      -> response.{client_id, steamid, request_id, allowed_confirmations};
//      captcha_needed / requires_twofactor flags sit alongside
//   5. Steam Guard, adaptive on allowed_confirmations (see the Steam Guard
//      section): only code guards POST .../UpdateAuthSessionWithSteamGuardCode/
//      v1 {client_id, steamid, code_type: 3 (TOTP) or 2 (email), code};
//      confirmation guards skip the POST and just poll (the approval lands
//      app-side); several guards let the user choose.
//   6. POST .../PollAuthSessionStatus/v1 {client_id, request_id}
//      -> response.refresh_token (the library polls once; this tool polls a
//      bounded loop so an app-side confirmation can land)
//   7. The shared tail (finishSteamLogin): POST
//      https://login.steampowered.com/jwt/finalizelogin (multipart, per
//      the scsd hotfix) {nonce: refresh_token, sessionid, redir}. The
//      sessionid is OURS to make (a random 24-hex string, per node-steam-
//      session's getWebCookies); harvesting one from steamcommunity.com is
//      not required and was unreliable. -> sets steamLoginSecure; the JSON
//      carries transfer_info + steamID
//   8. POST each transfer_info entry (params + steamID, per the scsd hotfix)
//   9. take steamLoginSecure out of the run's cookie jar; when the session's
//      tokens do not finalize (the approve-in-app shape), fall back to the
//      access-token chain: steamLoginSecure=encodeURIComponent(steamid||
//      accessToken), the access token from the poll or GenerateAccessTokenForApp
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

// MARK: Steam Guard (the adaptive guard step)
//
// EAuthSessionGuardType, pinned from steammessages_auth.proto and
// node-steam-session's generated enum:
let GUARD_NONE = 1
let GUARD_EMAIL_CODE = 2
let GUARD_DEVICE_CODE = 3
let GUARD_DEVICE_CONFIRMATION = 4
let GUARD_EMAIL_CONFIRMATION = 5
let GUARD_MACHINE_TOKEN = 6

struct GuardOffer {
    let type: Int
    let message: String? // the proto's associated_message (e.g. the email domain)
}

// The begin response carries allowed_confirmations (field 4 of
// CAuthentication_BeginAuthSessionViaCredentials_Response): the guard types
// this session will accept. The JSON web API may nest it under "response" or
// put it at the root; elements carry confirmation_type + associated_message,
// and Steam mixes ints and strings, so everything goes through jsonString.
func parseAllowedConfirmations(_ json: [String: Any]) -> [GuardOffer] {
    let list = (json["response"] as? [String: Any])?["allowed_confirmations"] ?? json["allowed_confirmations"]
    guard let arr = list as? [Any] else { return [] }
    var out: [GuardOffer] = []
    for item in arr {
        guard let d = item as? [String: Any],
              let t = jsonString(d["confirmation_type"]),
              let type = Int(t.trimmingCharacters(in: .whitespaces)) else { continue }
        out.append(GuardOffer(type: type, message: nonEmpty(d["associated_message"] as? String)))
    }
    return out
}

enum GuardPlan {
    case noGuard                    // nothing to do; poll right away
    case code(GuardOffer)           // one code guard (authenticator or email)
    case approval([GuardOffer])     // confirmation guards only; wait for the approval
    case choice([GuardOffer])       // several guards; the user picks one
}

// The node-steam-session classification (_processStartSessionResponse):
// MachineToken rides along with the email-code flow and None means "no
// guard", so neither is a user-facing action. Code guards need a typed code;
// confirmation guards need nothing but the poll (the approval lands in the
// Steam app). Unknown types are treated as approval-waiting: the safe
// default, and the poll timeout surfaces the drift instead of bricking the
// login. This is what unblocks accounts whose guard is app approval only:
// there is no code to type, and the old unconditional prompt hit them with
// the "empty Steam Guard code" dead end.
func classifyGuardPlan(_ offers: [GuardOffer]) -> GuardPlan {
    let actionable = offers.filter { $0.type != GUARD_MACHINE_TOKEN && $0.type != GUARD_NONE }
    if actionable.isEmpty { return .noGuard }
    let codeOffers = actionable.filter { $0.type == GUARD_DEVICE_CODE || $0.type == GUARD_EMAIL_CODE }
    let confirmOffers = actionable.filter { $0.type == GUARD_DEVICE_CONFIRMATION || $0.type == GUARD_EMAIL_CONFIRMATION }
    if codeOffers.isEmpty { return .approval(actionable) }
    if confirmOffers.isEmpty {
        return codeOffers.count == 1 ? .code(codeOffers[0]) : .choice(actionable)
    }
    // Codes and confirmations, or several of each: let the user choose.
    return .choice(actionable)
}

func guardOfferLabel(_ o: GuardOffer) -> String {
    switch o.type {
    case GUARD_DEVICE_CODE: return "authenticator code (the 5-character code in the Steam app)"
    case GUARD_EMAIL_CODE:
        return "email code" + (o.message.map { " (Steam mentions \($0))" } ?? "")
    case GUARD_DEVICE_CONFIRMATION: return "approve the sign-in in the Steam mobile app"
    case GUARD_EMAIL_CONFIRMATION: return "approve the sign-in via the email Steam sent"
    default: return "wait for the approval (guard type \(o.type))"
    }
}

func approvalInstruction(_ offers: [GuardOffer]) -> String {
    let viaEmail = offers.contains { $0.type == GUARD_EMAIL_CONFIRMATION }
    var msg = viaEmail
        ? "Steam Guard wants an approval, not a code: confirm the sign-in in the email Steam sent you; nothing to type here"
        : "Steam Guard wants an approval, not a code: open the Steam mobile app and approve the sign-in request; nothing to type here"
    for o in offers where o.type == GUARD_DEVICE_CONFIRMATION || o.type == GUARD_EMAIL_CONFIRMATION {
        if let m = o.message, !m.isEmpty { msg += " (Steam says: \(m))"; break }
    }
    return msg
}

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
    // Debug hook: the NAMES in the jar (never the values), for the tail
    // instrumentation. Optional so existing constructions keep working.
    var cookieNames: (() -> [String])? = nil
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
        cookie: { name in t.cookie(name) },
        cookieNames: { (t.storage.cookies ?? []).map { $0.name }.sorted() }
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
    // Optional surface hooks, all defaulted so existing call sites keep
    // working. chooseGuardType picks among several guard offers (an index
    // into the array); showQR renders a QR challenge URL (the app draws it,
    // the CLI prints ASCII blocks); cancelled lets the surface abort a
    // bounded poll (the app's Cancel button).
    var chooseGuardType: (([GuardOffer]) throws -> Int)? = nil
    var showQR: ((String) -> Void)? = nil
    var cancelled: () -> Bool = { false }
    // Debug hook: the login tail instrumentation (token-field presence,
    // finalize request/response shapes, cookie-jar names). Shapes and
    // presence only, never values. The CLI wires it to stderr behind
    // NOITAFORGE_CLOUDFETCH_DEBUG; the app leaves it a no-op.
    var debug: (String) -> Void = { _ in }
}

struct LoginOutcome {
    let username: String
    let cookie: String
}

let STEAM_API = "https://api.steampowered.com/IAuthenticationService"

// The finalize step's sessionid is ours to make: node-steam-session's
// getWebCookies generates randomBytes(12) hex and posts it with the refresh
// token; harvesting a sessionid cookie from steamcommunity.com is not
// required, and requiring it is what broke the owner's credentials login
// ("no sessionid cookie came back from steamcommunity.com").
func generateSessionId() -> String {
    var bytes = [UInt8](repeating: 0, count: 12)
    if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess {
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
    return (0..<12).map { _ in UInt8.random(in: 0...255) }.map { String(format: "%02x", $0) }.joined()
}

// The steamid from a Steam JWT's sub claim (node-steam-session's decodeJwt:
// base64url payload, "sub" is the steamid). Used by the QR access-token
// cookie chain, where the steamid is not otherwise known.
func jwtSub(_ jwt: String) -> String? {
    let parts = jwt.split(separator: ".")
    guard parts.count == 3 else { return nil }
    var b64 = String(parts[1])
        .replacingOccurrences(of: "-", with: "+")
        .replacingOccurrences(of: "_", with: "/")
    let rem = b64.count % 4
    if rem > 0 { b64 += String(repeating: "=", count: 4 - rem) }
    guard let data = Data(base64Encoded: b64),
          let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let sub = jsonString(obj["sub"]), !sub.isEmpty else { return nil }
    return sub
}

// JS encodeURIComponent semantics (node-steam-session percent-encodes the
// mobile-style cookie value): alphanumerics plus -_.!~*'() stay literal.
func jsEncodeURIComponent(_ s: String) -> String {
    var allowed = CharacterSet.alphanumerics
    allowed.insert(charactersIn: "-_.!~*'()")
    return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
}

// GenerateAccessTokenForApp: the access token for a refresh token (the
// endpoint node-steam-session's refreshAccessToken uses). Needed only when a
// poll confirms a session without an access token beside the refresh one.
func generateAccessTokenForApp(http: LoginHTTP, refreshToken: String) throws -> String? {
    guard let sub = jwtSub(refreshToken) else { return nil }
    let reply = try http.perform("POST", "\(STEAM_API)/GenerateAccessTokenForApp/v1", [
        "refresh_token": refreshToken,
        "steamid": sub,
        "renewal_type": "0", // ETokenRenewalType.None
    ], .urlEncoded)
    guard reply.status == 200, let json = parseJSON(reply.body) else { return nil }
    if let resp = json["response"] as? [String: Any],
       let t = jsonString(resp["access_token"]), !t.isEmpty { return t }
    if let t = jsonString(json["access_token"]), !t.isEmpty { return t }
    return nil
}

// The login tail shared by the credentials and QR flows. Attempt 1 is the
// finalizelogin web-cookie exchange (the scsd hotfix shape); when it yields
// no cookie (the shape approve-in-app-confirmed sessions produce, QR
// sessions included), attempt 2 is the reference's access-token chain
// (node-steam-session's getWebCookies MobileApp branch): the access token IS
// the web cookie, steamLoginSecure = encodeURIComponent(steamid||accessToken),
// the steamid decoded from the token's JWT sub claim. The owner's live runs
// proved attempt 1 fails for confirmation-confirmed sessions started EITHER
// way (password + approve-in-app, and QR), so both flows run this tail.
func finishSteamLogin(deps: LoginDeps, refreshToken: String, accessToken: String?) throws -> String {
    do {
        return try finalizeSteamLogin(http: deps.http, debug: deps.debug, refreshToken: refreshToken)
    } catch {
        deps.debug("tail: finalizelogin did not yield a cookie (\(error)); trying the access-token chain")
    }
    var at = accessToken
    if at == nil || at!.isEmpty {
        at = try generateAccessTokenForApp(http: deps.http, refreshToken: refreshToken)
        deps.debug("tail: access token generated via GenerateAccessTokenForApp: \(at != nil ? "yes" : "no")")
    }
    guard let token = at, !token.isEmpty else {
        throw RuntimeFault("the login finalized neither via finalizelogin nor via the access-token chain (no access token came back); \(LOGIN_DRIFT)")
    }
    guard let steamID = jwtSub(token) ?? jwtSub(refreshToken) else {
        throw RuntimeFault("could not read the steamid from the login session's tokens; \(LOGIN_DRIFT)")
    }
    deps.say("Steam did not issue a web cookie through finalizelogin; the session is stored via the access-token cookie chain")
    deps.say("note: the store listing rejects this cookie shape (settled by the owner's live run); if list/fetch report a session error, use a code-guard login or paste a cookie with session set")
    deps.debug("tail: cookie built from the access-token chain (steamid \(steamID), token redacted)")
    return jsEncodeURIComponent("\(steamID)||\(token)")
}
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

    // 6. BeginAuthSessionViaCredentials. platform_type 2 (WebBrowser) is
    // sent explicitly: the store listing needs a WebBrowser-audience web
    // session, and the only production-proven path for a confirmation-
    // guarded login to end in a web cookie is node-steam-session's WebBrowser
    // getWebCookies (finalizelogin + the settoken transfers). steampy omits
    // the field, but its proven path is TOTP-only; with an approve-in-app
    // guard the untyped session produced no cookie through settoken (the
    // owner's live run), so the platform is declared now.
    let beginReply = try deps.http.perform("POST", "\(STEAM_API)/BeginAuthSessionViaCredentials/v1", [
        "persistence": "1",
        "encrypted_password": encryptedPassword,
        "account_name": username,
        "encryption_timestamp": rsaStamp,
        "platform_type": "2",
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

    // 7. Steam Guard, adaptive on allowed_confirmations (pinned from
    // node-steam-session's _processStartSessionResponse): only code guards
    // prompt for a code; confirmation guards need nothing but the poll below
    // (the approval lands in the Steam app); several guards let the user
    // choose. When Steam omits allowed_confirmations (drift), the old
    // behaviour is the fallback: requires_twofactor means "prompt for the
    // TOTP code", absent means prompt too (the reference tool guards
    // unconditionally).
    var requiresGuard = true
    if let v = beginJSON["requires_twofactor"] { requiresGuard = jsonTruthy(v) }
    let offers = parseAllowedConfirmations(beginJSON)
    let plan: GuardPlan
    if offers.isEmpty {
        plan = requiresGuard ? .code(GuardOffer(type: GUARD_DEVICE_CODE, message: nil)) : .noGuard
    } else {
        plan = classifyGuardPlan(offers)
    }
    switch plan {
    case .noGuard:
        deps.say("no Steam Guard challenge this time; waiting for Steam to finalize")
    case .code(let offer):
        try submitSteamGuardCode(offer, clientID: clientID, steamID: steamID, deps: deps)
        deps.say("if your Steam app is asking you to confirm a login, approve it now; waiting for Steam to finalize")
    case .approval(let list):
        deps.say(approvalInstruction(list))
    case .choice(let list):
        let idx = try chooseGuardOffer(list, deps: deps)
        let offer = list[idx]
        if offer.type == GUARD_DEVICE_CODE || offer.type == GUARD_EMAIL_CODE {
            try submitSteamGuardCode(offer, clientID: clientID, steamID: steamID, deps: deps)
            deps.say("if your Steam app is asking you to confirm a login, approve it now; waiting for Steam to finalize")
        } else {
            deps.say(approvalInstruction([offer]))
        }
    }

    // 8. Poll for the tokens. The library polls once; this tool polls a
    // bounded loop so an app-side confirmation can land. The access token is
    // kept beside the refresh one: the tail's fallback needs it.
    var refreshToken: String? = nil
    var accessToken: String? = nil
    for _ in 0..<max(1, deps.pollTries) {
        if deps.cancelled() { throw LoginCancelledFault() }
        let pollReply = try deps.http.perform("POST", "\(STEAM_API)/PollAuthSessionStatus/v1", [
            "client_id": clientID,
            "request_id": requestID,
        ], .urlEncoded)
        if pollReply.status == 200,
           let pJSON = parseJSON(pollReply.body),
           let pResp = pJSON["response"] as? [String: Any],
           let token = pResp["refresh_token"] as? String, !token.isEmpty {
            refreshToken = token
            accessToken = nonEmpty(pResp["access_token"] as? String)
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

    // 9-11. The shared tail: finalizelogin first, and when the session's
    // tokens do not finalize (the approve-in-app shape), the reference's
    // access-token cookie chain.
    let cookie = try finishSteamLogin(deps: deps, refreshToken: refreshToken, accessToken: accessToken)
    return LoginOutcome(username: username, cookie: cookie)
}

// The guard code submission both the direct and the choice paths share.
func submitSteamGuardCode(_ offer: GuardOffer, clientID: String, steamID: String, deps: LoginDeps) throws {
    if offer.type == GUARD_EMAIL_CODE {
        deps.say("Steam sent a code to your email" + (offer.message.map { " (Steam mentions \($0))" } ?? "") + "; enter it below")
    } else {
        deps.say("Steam Guard: open the Steam mobile app and read the 5-character code under Steam Guard")
    }
    let code = try deps.readGuardCode().trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    guard !code.isEmpty else { throw UsageFault("login: empty Steam Guard code") }
    let guardReply = try deps.http.perform("POST", "\(STEAM_API)/UpdateAuthSessionWithSteamGuardCode/v1", [
        "client_id": clientID,
        "steamid": steamID,
        "code_type": "\(offer.type)", // 3 = mobile authenticator (TOTP), 2 = email code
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
}

func chooseGuardOffer(_ offers: [GuardOffer], deps: LoginDeps) throws -> Int {
    if let chooser = deps.chooseGuardType {
        let idx = try chooser(offers)
        guard idx >= 0 && idx < offers.count else {
            throw UsageFault("login: the guard choice \(idx) is out of range (0...\(offers.count - 1))")
        }
        return idx
    }
    // No chooser wired (a surface that forgot): prefer a code offer, else the
    // first one. Deterministic, and both real surfaces wire a chooser.
    if let i = offers.firstIndex(where: { $0.type == GUARD_DEVICE_CODE || $0.type == GUARD_EMAIL_CODE }) { return i }
    return 0
}

// The login tail shared by the credentials and QR flows: the refresh token
// goes to login.steampowered.com/jwt/finalizelogin (multipart, per the scsd
// hotfix and node-steam-session's getWebCookies), the transfer redirects run,
// and steamLoginSecure comes out of the cookie jar. The sessionid is ours to
// make (a random 24-hex-char string, per node-steam-session); harvesting one
// from steamcommunity.com is not required and was unreliable.
func finalizeSteamLogin(http: LoginHTTP, debug: @escaping (String) -> Void, refreshToken: String) throws -> String {
    let sessionID = generateSessionId()
    let redir = "https://steamcommunity.com/login/home/?goto="
    // Instrumentation: shapes and presence only, never values (the nonce IS
    // the refresh token; the sessionid is a random nonce).
    debug("finalize: POST https://login.steampowered.com/jwt/finalizelogin form_keys=[nonce, redir, sessionid] sessionid_len=\(sessionID.count)")
    let finalReply = try http.perform("POST", "https://login.steampowered.com/jwt/finalizelogin", [
        "nonce": refreshToken,
        "sessionid": sessionID,
        "redir": redir,
    ], .multipart)
    // Body SHAPE only (keys + length), never the values: the transfer_info
    // params are credential-like (they set the web cookie), and Valve's own
    // error messages are sanitised before they surface.
    guard finalReply.status == 200, let finalJSON = parseJSON(finalReply.body) else {
        debug("finalize: HTTP \(finalReply.status), body was not JSON (len \(finalReply.body.count)); \(LOGIN_DRIFT)")
        throw RuntimeFault("HTTP \(finalReply.status) from jwt/finalizelogin; \(LOGIN_DRIFT)")
    }
    debug("finalize: HTTP 200 body_keys=\(finalJSON.keys.sorted().joined(separator: ",")) body_len=\(finalReply.body.count)")
    guard let transferInfo = finalJSON["transfer_info"] as? [[String: Any]],
          let finalSteamID = finalJSON["steamID"] as? String else {
        throw RuntimeFault("finalizelogin returned no transfer_info; \(LOGIN_DRIFT)")
    }
    debug("finalize: transfer_info=\(transferInfo.count) entries, steamID present")

    // The transfer redirects (best effort; the library never checks them).
    // These settoken POSTs are what should set the web steamLoginSecure
    // cookie per domain, so they are logged (URL + status, never the params:
    // they carry the transfer nonce + auth).
    debug("tail: \(transferInfo.count) transfer_info entr\(transferInfo.count == 1 ? "y" : "ies") to POST")
    for entry in transferInfo {
        guard let url = entry["url"] as? String, let params = entry["params"] as? [String: Any] else { continue }
        var fields: [String: String] = [:]
        for (k, v) in params { fields[k] = jsonString(v) ?? "\(v)" }
        fields["steamID"] = finalSteamID // the scsd hotfix adds this
        let transferReply = try? http.perform("POST", url, fields, .multipart)
        debug("tail: transfer POST \(url) -> \(transferReply.map { "HTTP \($0.status)" } ?? "HTTP error")")
    }

    let jarNames = http.cookieNames?().joined(separator: ",") ?? "(unknown)"
    debug("finalize: cookie jar names after the exchange: [\(jarNames)]")
    guard let cookie = http.cookie("steamLoginSecure"), !cookie.isEmpty else {
        throw RuntimeFault("the login completed but no steamLoginSecure cookie came back; \(LOGIN_DRIFT)")
    }
    return cookie
}

// MARK: the QR login flow
//
// Pinned from node-steam-session (startWithQR, the login-with-qr example,
// getWebCookies and the steammessages_auth protos); the same internal
// IAuthenticationService family the credentials flow already uses:
//
//   1. POST IAuthenticationService/BeginAuthSessionViaQR/v1
//      -> response.{client_id, challenge_url, request_id, interval,
//         allowed_confirmations, version}. The challenge_url is the QR
//         payload ("URL based on client ID, which will be rendered as QR
//         code"); the request_id "must not be rendered in QR" and is not.
//   2. We render the challenge URL (CLI: ASCII blocks, app: CIQRCodeGenerator)
//      and the owner scans it with the Steam mobile app (Steam Guard >
//      Scan QR Code) and approves there. The phone side calls
//      UpdateAuthSessionWithMobileConfirmation; nothing for us to do.
//   3. POST IAuthenticationService/PollAuthSessionStatus/v1 {client_id,
//      request_id} until response.refresh_token arrives, at the response's
//      own `interval`. The poll can carry new_client_id/new_challenge_url
//      (a stale challenge: re-render and keep polling with the new client
//      id), had_remote_interaction (the app has scanned: say so),
//      account_name, and access_token beside the refresh token.
//   4. The tail (finishSteamLogin, shared with the credentials flow). The
//      reference pairs QR with the MobileApp platform and converts the
//      session to web cookies via getWebCookies' access-token branch:
//      steamLoginSecure = encodeURIComponent(steamid||accessToken), the
//      access token IS the cookie. It never finalizelogs a QR session.
//      The owner's live runs proved the finalizelogin exchange yields no
//      cookie for confirmation-confirmed sessions started EITHER way (QR,
//      and password + approve-in-app). The tail therefore tries
//      finalizelogin first (kept in case Steam ever issues web-audience
//      tokens) and falls back to the documented access-token chain, which
//      is the expected winner. Whether the store endpoints accept that
//      cookie shape is unverifiable offline and documented as such in
//      docs/STEAM-CLOUD-FETCH.md.
//
// No password, no guard code: the phone's authenticator vouches. The account
// needs the Steam Guard Mobile Authenticator active. Security note (docs):
// the QR is generated by this tool from a real auth session; the owner should
// only approve a QR this tool just displayed (his own login attempt from his
// own Mac).

func runQRLoginFlow(deps: LoginDeps) throws -> LoginOutcome {
    // Seed the community cookies like the credentials flow does (the same jar
    // the finalize/transfer step works with); the QR session itself is
    // anonymous until the phone approves it.
    _ = try deps.http.perform("GET", "https://steamcommunity.com/", nil, .urlEncoded)

    let beginReply = try deps.http.perform("POST", "\(STEAM_API)/BeginAuthSessionViaQR/v1", [
        "platform_type": "2", // EAuthTokenPlatformType.WebBrowser (kept: proven live)
        "device_friendly_name": "NoitaForge",
    ], .urlEncoded)
    guard beginReply.status == 200, let beginJSON = parseJSON(beginReply.body),
          let resp = beginJSON["response"] as? [String: Any] else {
        throw RuntimeFault("HTTP \(beginReply.status) from BeginAuthSessionViaQR; \(LOGIN_DRIFT)")
    }
    guard let clientID = jsonString(resp["client_id"]), !clientID.isEmpty,
          let requestID = jsonString(resp["request_id"]), !requestID.isEmpty,
          let challengeURL = resp["challenge_url"] as? String, !challengeURL.isEmpty else {
        throw RuntimeFault("BeginAuthSessionViaQR returned no session; \(LOGIN_DRIFT)")
    }
    deps.debug("qr begin: client_id present, challenge_url present, request_id present, allowed_confirmations=\(parseAllowedConfirmations(beginJSON).count)")

    deps.showQR?(challengeURL)
    deps.say("scan THIS code with the Steam mobile app (Steam Guard > Scan QR Code); always scan the LATEST code displayed")
    deps.say("security: only approve a QR this tool just showed you; it is your own login attempt from this Mac")

    // Poll at the response's own interval when it gives a sane one (Steam's
    // challenges expire; polling at the rate Steam asks for keeps the
    // displayed QR current). Numbers or numeric strings both work.
    var pollInterval = deps.pollInterval
    if let ivAny = resp["interval"], let iv = Double(jsonString(ivAny) ?? ""), iv >= 0.5, iv <= 60 {
        pollInterval = iv
    }

    var refreshToken: String? = nil
    var accessToken: String? = nil
    var accountName: String? = nil
    var scanned = false
    var currentClientID = clientID
    var confirmed = false
    var rotations = 0
    var pollNumber = 0
    for _ in 0..<max(1, deps.pollTries) {
        if deps.cancelled() { throw LoginCancelledFault() }
        pollNumber += 1
        let pollReply = try deps.http.perform("POST", "\(STEAM_API)/PollAuthSessionStatus/v1", [
            "client_id": currentClientID,
            "request_id": requestID,
        ], .urlEncoded)
        if pollReply.status == 200, let pJSON = parseJSON(pollReply.body),
           let pResp = pJSON["response"] as? [String: Any] {
            // Instrumentation: field presence only, never values.
            func presence(_ key: String) -> String { pResp[key] != nil ? "present" : "absent" }
            deps.debug("qr poll #\(pollNumber): refresh_token=\(presence("refresh_token")) access_token=\(presence("access_token")) had_remote_interaction=\(jsonTruthy(pResp["had_remote_interaction"])) account_name=\(presence("account_name")) new_client_id=\(presence("new_client_id")) new_challenge_url=\(presence("new_challenge_url"))")
            // A stale challenge: Steam hands out a new client id + URL; re-render.
            if let newURL = pResp["new_challenge_url"] as? String, !newURL.isEmpty {
                if let newID = jsonString(pResp["new_client_id"]), !newID.isEmpty { currentClientID = newID }
                rotations += 1
                deps.showQR?(newURL)
                if rotations == 1 {
                    deps.say("Steam rotated the challenge; a NEW code is displayed now. Always scan the LATEST code shown (it can refresh again while you get ready; each refresh gets one short notice)")
                } else {
                    deps.say("(challenge rotated again, x\(rotations); scan the latest code)")
                }
            }
            if jsonTruthy(pResp["had_remote_interaction"]), !scanned {
                scanned = true
                deps.say("the Steam app scanned the code; approve the login in the app now")
            }
            if let token = pResp["refresh_token"] as? String, !token.isEmpty {
                refreshToken = token
                accessToken = nonEmpty(pResp["access_token"] as? String)
                accountName = nonEmpty(pResp["account_name"] as? String)
                confirmed = true
                break
            }
        }
        if pollReply.status == 401 || pollReply.status == 403 {
            throw RuntimeFault("the QR login poll was rejected (HTTP \(pollReply.status)); \(LOGIN_DRIFT)")
        }
        deps.sleep(pollInterval)
    }
    guard confirmed, let refreshToken = refreshToken else {
        throw RuntimeFault("timed out waiting for the QR approval; re-run login --qr (the QR needs the Steam Guard Mobile Authenticator active)")
    }
    deps.debug("qr confirmed after \(pollNumber) poll(s), \(rotations) rotation(s); access_token from poll: \(accessToken != nil ? "present" : "absent")")

    // The shared tail: finalizelogin first, then the reference's
    // access-token cookie chain (QR sessions do not finalize; the same tail
    // now serves the credentials flow, see finishSteamLogin).
    let cookie = try finishSteamLogin(deps: deps, refreshToken: refreshToken, accessToken: accessToken)
    return LoginOutcome(username: accountName ?? "", cookie: cookie)
}

// MARK: QR rendering (the login --qr code)
//
// Core Image's CIQRCodeGenerator does the encoding; everything here is
// rendering. The generator's output bitmap is thresholded and collapsed to
// true modules by run-length analysis, so it does not matter whether the
// filter emits one pixel per module or several, with or without a baked-in
// quiet zone.

func qrModuleMatrix(_ text: String, correctionLevel: String = "M") -> [[Bool]]? {
    guard let data = text.data(using: .utf8), !data.isEmpty else { return nil }
    let filter = CIFilter(name: "CIQRCodeGenerator")
    filter?.setValue(data, forKey: "inputMessage")
    filter?.setValue(correctionLevel, forKey: "inputCorrectionLevel")
    guard let out = filter?.outputImage else { return nil }
    // createCGImage at the natural size (no scaling, so no interpolation
    // artifacts) and read the pixels straight from the data provider: CGImage
    // bitmap data is top-down, so no context/flip games are needed.
    let ciContext = CIContext(options: nil)
    guard let cg = ciContext.createCGImage(out, from: CGRect(origin: .zero, size: out.extent.size)),
          let provider = cg.dataProvider, let cfdata = provider.data,
          let ptr = CFDataGetBytePtr(cfdata) else { return nil }
    let w = cg.width, h = cg.height
    guard w > 0, h > 0, w <= 1024, h <= 1024 else { return nil }
    let bpr = cg.bytesPerRow
    let bpp = cg.bitsPerPixel / 8
    guard bpp >= 1 else { return nil }
    var grid = [[Bool]](repeating: [Bool](repeating: false, count: w), count: h)
    for y in 0..<h {
        for x in 0..<w {
            let base = y * bpr + x * bpp
            let lum: Int
            if bpp >= 3 { lum = (Int(ptr[base]) + Int(ptr[base + 1]) + Int(ptr[base + 2])) / 3 }
            else { lum = Int(ptr[base]) }
            grid[y][x] = lum < 128 // a dark module
        }
    }
    // Collapse to modules: the smallest run of equal pixels in any row is one
    // module (every run in a QR code is a multiple of the module size).
    var m = Int.max
    for row in grid {
        var cur = row[0], len = 1
        for c in row.dropFirst() {
            if c == cur { len += 1 } else { m = min(m, len); cur = c; len = 1 }
        }
        m = min(m, len)
    }
    if m <= 1 || m == Int.max { return grid } // already at module scale (or degenerate)
    let cellsY = grid.count / m
    let cellsX = grid[0].count / m
    guard cellsY > 0, cellsX > 0 else { return nil }
    var mod = [[Bool]](repeating: [Bool](repeating: false, count: cellsX), count: cellsY)
    for r in 0..<cellsY {
        for c in 0..<cellsX {
            mod[r][c] = grid[r * m + m / 2][c * m + m / 2]
        }
    }
    return mod
}

// The terminal QR: half-block rows (the qrencode -t UTF8 trick), one char per
// module column, two module rows per text row, with a four-module quiet zone.
func qrASCIIRender(_ text: String, correctionLevel: String = "M", quietZone: Int = 4) -> String? {
    guard let mod = qrModuleMatrix(text, correctionLevel: correctionLevel),
          let first = mod.first, !first.isEmpty else { return nil }
    let width = first.count
    var padded: [[Bool]] = []
    let padRow = [Bool](repeating: false, count: width + 2 * quietZone)
    for _ in 0..<quietZone { padded.append(padRow) }
    for row in mod {
        padded.append([Bool](repeating: false, count: quietZone) + row + [Bool](repeating: false, count: quietZone))
    }
    for _ in 0..<quietZone { padded.append(padRow) }
    var out = ""
    var y = 0
    while y < padded.count {
        let top = padded[y]
        let bottom = y + 1 < padded.count ? padded[y + 1] : [Bool](repeating: false, count: top.count)
        for x in 0..<top.count {
            switch (top[x], bottom[x]) {
            case (true, true): out.append("█")
            case (true, false): out.append("▀")
            case (false, true): out.append("▄")
            case (false, false): out.append(" ")
            }
        }
        out.append("\n")
        y += 2
    }
    return out
}

// The app card's QR: a crisp nearest-neighbour CGImage drawn straight from the
// module matrix (the CLI renders the same matrix as ASCII instead).
func qrCGImage(_ text: String, scale: Int = 8, quietZone: Int = 4, correctionLevel: String = "H") -> CGImage? {
    guard let mod = qrModuleMatrix(text, correctionLevel: correctionLevel),
          let first = mod.first, !first.isEmpty else { return nil }
    let n = mod.count
    let width = first.count
    guard scale > 0 else { return nil }
    let side = (n + 2 * quietZone) * scale
    guard side <= 8192 else { return nil }
    var bytes = [UInt8](repeating: 255, count: side * side) // white canvas
    let cs = CGColorSpaceCreateDeviceGray()
    guard let ctx = CGContext(data: &bytes, width: side, height: side, bitsPerComponent: 8,
                              bytesPerRow: side, space: cs, bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
    ctx.setFillColor(gray: 0, alpha: 1)
    for r in 0..<n {
        for c in 0..<width where mod[r][c] {
            let x = (c + quietZone) * scale
            let yTop = (r + quietZone) * scale       // from the top of the matrix
            ctx.fill(CGRect(x: x, y: side - yTop - scale, width: scale, height: scale))
        }
    }
    return ctx.makeImage()
}

/// The PNG bytes of a QR image — the app card's `data:` URL payload, so the
/// sheet shows the crisp nearest-neighbour render instead of the terminal's
/// half-block ASCII.
func qrPNGData(_ image: CGImage) -> Data? {
    let data = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else { return nil }
    return data as Data
}

// MARK: username prefill (the Steam client's local loginusers.vdf)
//
// The web-session login cannot be replaced by anything client-side (the
// legacy saves are web-endpoint-only and the client API cannot issue the
// cookie), but the USERNAME can be prefilled from the running/installed
// Steam client's local state: ~/Library/Application Support/Steam/config/
// loginusers.vdf. Nothing else is prefilled (password and Steam Guard code
// stay manual, deliberately) and the username is never written anywhere
// persistent beyond what login already does. Steam missing or no user found
// leaves the prefill empty; this must never fail a login.

struct VDFBlock {
    let path: [String] // the quoted keys that opened this block, outermost first
    var pairs: [(key: String, value: String)] // direct scalar children
}

// Tolerant Valve KeyValues scan (house precedent: the lenient scanners, not a
// strict parser). Blocks are tracked by the quoted keys that open them; scalar
// pairs land on the innermost open block. Unparseable bits are skipped.
func vdfBlocks(_ text: String) -> [VDFBlock] {
    let chars = Array(text)
    let n = chars.count
    var i = 0
    var open: [VDFBlock] = []
    var finished: [VDFBlock] = []
    var lastKey: String? = nil

    func isSpace(_ c: Character) -> Bool { c == " " || c == "\t" || c == "\r" || c == "\n" }
    func readQuoted() -> String {
        // chars[i] is the opening quote on entry; returns the unescaped content.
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
        return s
    }

    while i < n {
        let c = chars[i]
        if isSpace(c) { i += 1; continue }
        if c == "{" {
            var path = open.last?.path ?? []
            if let k = lastKey { path.append(k); lastKey = nil }
            open.append(VDFBlock(path: path, pairs: []))
            i += 1
            continue
        }
        if c == "}" {
            if !open.isEmpty { finished.append(open.removeLast()) }
            lastKey = nil
            i += 1
            continue
        }
        if c == "\"" {
            let s = readQuoted()
            var j = i
            while j < n, isSpace(chars[j]) { j += 1 }
            if j < n, chars[j] == "{" {
                lastKey = s // a block key; the brace opens it
                i = j
                continue
            }
            if j < n, chars[j] == "\"" {
                // "key" "value": record the pair on the innermost open block.
                i = j // advance to the value's opening quote
                let value = readQuoted()
                if !open.isEmpty { open[open.count - 1].pairs.append((s, value)) }
                lastKey = nil
                continue
            }
            // A quoted string followed by a bare token: tolerate it as key+value.
            if j < n, chars[j] != "}" {
                var bare = ""
                while j < n, !isSpace(chars[j]), chars[j] != "}", chars[j] != "{" {
                    bare.append(chars[j])
                    j += 1
                }
                if !bare.isEmpty {
                    if !open.isEmpty { open[open.count - 1].pairs.append((s, bare)) }
                    i = j
                    lastKey = nil
                    continue
                }
            }
            lastKey = s // a key whose value is elsewhere (or absent); tolerate
            continue
        }
        // Bare token at a value position: skip it.
        while i < n, !isSpace(chars[i]), chars[i] != "{", chars[i] != "}" { i += 1 }
    }
    return finished + open
}

// The account name to prefill: an explicit MostRecent "1" wins; failing that,
// the largest timestamp is the best guess of the most recent user (the
// owner's own file has a single user and no MostRecent key at all).
func steamAccountFromLoginUsers(_ text: String) -> String? {
    let blocks = vdfBlocks(text)
    func value(of block: VDFBlock, _ key: String) -> String? {
        block.pairs.first { $0.key.caseInsensitiveCompare(key) == .orderedSame }?.value
    }
    let users = blocks.filter { value(of: $0, "AccountName") != nil }
    guard !users.isEmpty else { return nil }
    if let m = users.first(where: { value(of: $0, "MostRecent")?.trimmingCharacters(in: .whitespaces) == "1" }),
       let name = value(of: m, "AccountName"), !name.isEmpty {
        return name
    }
    func ts(of b: VDFBlock) -> Int {
        guard let t = value(of: b, "timestamp")?.trimmingCharacters(in: .whitespaces), let n = Int(t) else { return Int.min }
        return n
    }
    let ranked = users.compactMap { b -> (Int, String)? in
        guard let name = value(of: b, "AccountName"), !name.isEmpty else { return nil }
        return (ts(of: b), name)
    }
    return ranked.max { $0.0 < $1.0 }?.1
}

func loginusersMostRecentAccount(homeDir: String) -> String? {
    let path = homeDir + "/Library/Application Support/Steam/config/loginusers.vdf"
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
    return steamAccountFromLoginUsers(text)
}

// The prompt/resolve pair both surfaces share: Enter on an empty line keeps
// the prefill; anything typed overrides it.
func resolveUsernameInput(_ typed: String, prefill: String?) -> String {
    let t = typed.trimmingCharacters(in: .whitespacesAndNewlines)
    return t.isEmpty ? (prefill ?? "") : t
}

// read(prompt) is the surface's line reader (the CLI's visible prompt; the
// harness scripts it). nil from the reader is EOF.
func promptSteamUsername(prefill: String?, read: (String) -> String?) throws -> String {
    let promptText = prefill.map { "Steam username [\($0)]" } ?? "Steam username"
    guard let line = read(promptText) else {
        throw UsageFault("login: no username read from stdin")
    }
    return resolveUsernameInput(line, prefill: prefill)
}
