import Foundation
import Security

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
//   steampy/scsd-pinned endpoint sequence, the injectable LoginHTTP transport
//   (the offline harness mocks it), and the bounded poll loop.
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
