// gensdl.swift: the SDL2 bridge generator — port of tools/gen_sdl.py. Host thunks that implement
// noita.exe's SDL2 imports by calling the host's SDL2, marshalling between the 32-bit guest and the
// 64-bit host. Declarations come from the installed SDL2 headers (preprocessed as the guest sees
// them), struct layouts from clang's record-layout dumps for both sides. Writes
// build/gen_all/sdl2_gen.c and build/gen_all/sdl2_layout.h.
import Foundation

let SDL_HLE: Set<String> = ["SDL_malloc", "SDL_free", "SDL_isspace", "SDL_wcslen", "SDL_iconv_string", "SDL_SetMainReady"]
let SDL_HAND: Set<String> = ["SDL_PollEvent", "SDL_FreeSurface", "SDL_GL_SwapWindow", "SDL_GL_SetSwapInterval",
                             "SDL_SetWindowFullscreen", "SDL_GetNumDisplayModes", "SDL_GetDisplayMode"]
let SDL_EXTRA: Set<String> = ["SDL_GetVersion", "SDL_GetTicks"]  // not imported by the game; for runtime/sdl_test.c
let SDL_OPAQUE: Set<String> = ["SDL_RWops"]
let SDL_HANDLE_TYPEDEFS: Set<String> = ["SDL_GLContext"]
let SDL_PATHS: Set<String> = ["SDL_RWFromFile\u{1}file"]  // (fn, name) pairs: Windows paths to translate
let SDL_EVENT_HAND: Set<String> = ["SDL_DropEvent", "SDL_UserEvent", "SDL_SysWMEvent", "SDL_TextEditingExtEvent"]
let SDL_WIDE: [String: String] = ["Uint64": "ARG_I64", "Sint64": "ARG_I64", "double": "ARG_F64"]
let SDL_ARGF: [String: String] = ["float": "ARG_F32"]
let SDL_PRELUDE = "#define SDL_MAIN_HANDLED\n#include <SDL.h>\n"
let SDL_GUEST_CONFIG = "#define SDL_config_h_\n#include \"SDL_platform.h\"\n#define HAVE_STDINT_H 1\n#define HAVE_STDARG_H 1\n#define HAVE_STDDEF_H 1\n"
let SDL_GUEST_ARGS = ["-target", "i686-pc-windows-msvc", "-ffreestanding", "-nostdlibinc", "-U_WIN32", "-U_MSC_VER"]

struct SdlField: Equatable { let off: Int; let type: String; let name: String }
struct SdlRecord: Equatable { var size: Int; var fields: [SdlField] }

func sdlInclude() -> String {
    let r = runProc(["sdl2-config", "--cflags"])
    guard r.code == 0 else { fail("sdl2-config failed:\n" + r.err) }
    for f in r.out.split(whereSeparator: { $0.isWhitespace }) where f.hasPrefix("-I") { return String(f.dropFirst(2)) }
    fail("sdl2-config --cflags has no -I")
}

func sdlClang(_ args: [String], _ src: String, guest: Bool) -> String {
    let work = engRoot + "/build/sdl"
    try? FileManager.default.createDirectory(atPath: work, withIntermediateDirectories: true)
    writeTextFile(work + "/probe.c", src)
    writeTextFile(work + "/guest_config.h", SDL_GUEST_CONFIG)
    var full = guest ? SDL_GUEST_ARGS + ["-include", work + "/guest_config.h"] : []
    full += ["-I", sdlInclude()] + args + [work + "/probe.c"]
    let r = runProc(["clang"] + full)
    guard r.code == 0 else { fail("clang failed:\n" + String(r.err.prefix(2000))) }
    return r.out
}

let SDL_RECSTART = try! NSRegularExpression(pattern: "^\\s*0 \\| (?:struct|union) (SDL_\\w+)$")
let SDL_FIELD = try! NSRegularExpression(pattern: "^\\s*(\\d+)(:\\S+)? \\|   (?! )(.*) (\\w+)$")
let SDL_SIZEOF = try! NSRegularExpression(pattern: "^\\s*\\| \\[sizeof=(\\d+)")

/// Record name -> (size, top-level fields) for every SDL record, as clang's layout dump says.
func sdlLayouts(guest: Bool) -> [String: SdlRecord] {
    let out = sdlClang(["-fsyntax-only", "-Xclang", "-fdump-record-layouts", "-Xclang", "-fdump-record-layouts-complete"],
                       SDL_PRELUDE, guest: guest)
    var recs: [String: SdlRecord] = [:]
    var cur: String?
    for line in out.split(separator: "\n", omittingEmptySubsequences: false) {
        let s = String(line)
        if let g = nsFirst(SDL_RECSTART, s), !g.isEmpty {
            recs[g] = SdlRecord(size: 0, fields: [])
            cur = g
        } else if cur == nil {
            continue
        } else if let g = nsGroups(SDL_FIELD, s), g.count >= 4 {
            let t = (g[2] ?? "").trimmingCharacters(in: .whitespaces) + (g[1] != nil ? " :bits" : "")
            recs[cur!]!.fields.append(SdlField(off: g[0].flatMap(Int.init) ?? 0, type: t, name: g[3] ?? ""))
        } else if let g = nsFirst(SDL_SIZEOF, s) {
            recs[cur!]!.size = Int(g) ?? 0
            cur = nil
        }
    }
    return recs
}

let SDL_EXTERN = try! NSRegularExpression(pattern: "extern ([^;{}()]*?)\\b(SDL_\\w+) ?\\(([^;{}]*?)\\) ?;")
let SDL_PARAM = try! NSRegularExpression(pattern: "(.*?[\\s*])(\\w+)$")

/// Function name -> (return type, [(type, name)]) as the guest's headers declare them.
func sdlDeclarations() -> [String: (ret: String, params: [(String, String)])] {
    let text = normWS(sdlClang(["-E", "-P"], SDL_PRELUDE, guest: true))
    var out: [String: (String, [(String, String)])] = [:]
    for m in nsMatches(SDL_EXTERN, text) {
        guard m.count >= 3, let fn = m[1], let paramsRaw = m[2] else { continue }
        var params: [(String, String)] = []
        for (k, pRaw) in paramsRaw.split(separator: ",", omittingEmptySubsequences: false).enumerated() {
            let p = String(pRaw).trimmingCharacters(in: .whitespaces)
            if p == "void" || p.isEmpty { continue }
            if p.contains("(") || p.contains("[") || p.contains("...") {
                params.append((p, "a\(k)"))  // rejected by marshalling
                continue
            }
            let pm = nsGroups(SDL_PARAM, p)
            if let pm, pm.count >= 2, let prefix = pm[0], let nm = pm[1],
               !["", "const", "unsigned", "signed"].contains(prefix.trimmingCharacters(in: .whitespaces)) {
                params.append((normStars(prefix), nm))
            } else {
                params.append((normStars(p), "a\(k)"))  // unnamed parameter
            }
        }
        out[fn] = (normStars(m[0] ?? ""), params)
    }
    return out
}

/// Pointee type of a pointer type (const dropped), or nil if not a single pointer.
func sdlBaseOf(_ t: String) -> String? {
    let parts = t.replacingOccurrences(of: "const", with: "").split(whereSeparator: { $0.isWhitespace }).map(String.init)
    guard parts.filter({ $0 == "*" }).count == 1, let last = parts.last, last == "*" else { return nil }
    return parts.dropLast().joined(separator: " ")
}

struct SdlError: Error { let why: String }

final class SdlGen {
    var g: [String: SdlRecord]
    var h: [String: SdlRecord]
    var decls: [String: (ret: String, params: [(String, String)])]
    var converters = Set<String>()

    init() {
        g = sdlLayouts(guest: true)
        h = sdlLayouts(guest: false)
        decls = sdlDeclarations()
    }

    func same(_ name: String) -> Bool { g[name] == h[name] }

    /// C expression for parameter `name` of type t at stack slot `slot`; returns (expr, slots used).
    func arg(_ fn: String, _ t: String, _ name: String, _ slot: Int,
             pre: inout [String], post: inout [String]) throws -> (String, Int) {
        let base = sdlBaseOf(t)
        let a = "ARG(\(slot))"
        if let w = SDL_WIDE[t] { return ("(\(t))\(w)(\(slot))", 2) }
        if let f = SDL_ARGF[t] { return ("\(f)(\(slot))", 1) }
        if SDL_HANDLE_TYPEDEFS.contains(t) { return ("(\(t))sdl_host(\(a))", 1) }
        guard let base else {
            if g[t] != nil || t.hasPrefix("struct ") { throw SdlError(why: "struct by value: \(t)") }
            if t.contains("*") || t.contains("[") || t.contains("(") { throw SdlError(why: "unsupported type: \(t)") }
            return ("(\(t))\(a)", 1)
        }
        if base == "char" {
            if SDL_PATHS.contains("\(fn)\u{1}\(name)") {
                pre.append("char p\(slot)[4096];")
                pre.append("if (\(a) && !host_path(ARG_STR(\(slot)), p\(slot), sizeof p\(slot))) return ret_i32(c, 0);")
                return ("(\(a) ? p\(slot) : NULL)", 1)
            }
            return ("ARG_STR(\(slot))", 1)
        }
        if base == "SDL_Surface" {
            post.append("sdl_surface_sync(s\(slot));")
            pre.append("SDL_Surface *s\(slot) = sdl_surface_host(\(a));")
            return ("s\(slot)", 1)
        }
        if SDL_OPAQUE.contains(base) || (base.hasPrefix("SDL_") && g[base] == nil) {
            return ("(\(base) *)sdl_host(\(a))", 1)
        }
        if g[base] != nil && !same(base) {
            if base == "SDL_Event" { throw SdlError(why: "SDL_Event (hand-written)") }
            converters.insert(base)
            pre.append("\(base) v\(slot);")
            pre.append("if (\(a)) g2h_\(base)(\(a), &v\(slot));")
            if !t.contains("const") { post.append("if (\(a)) h2g_\(base)(&v\(slot), \(a));") }
            return ("(\(a) ? &v\(slot) : NULL)", 1)
        }
        return ("ARG_PTR(\(slot))", 1)  // scalars, void, identical structs: guest memory as is
    }

    /// Statement returning `r` of type t to the guest.
    func ret(_ t: String) throws -> String? {
        let base = sdlBaseOf(t)
        if t == "void" { return nil }
        if t == "float" || t == "double" { return "ret_f64(c, r);" }
        if SDL_WIDE[t] != nil { return "ret_i64(c, (uint64_t)r);" }
        if SDL_HANDLE_TYPEDEFS.contains(t) { return "ret_i32(c, sdl_handle(r));" }
        guard let base else {
            if g[t] != nil || t.contains("*") { throw SdlError(why: "unsupported return: \(t)") }
            return "ret_i32(c, (uint32_t)(int32_t)r);"
        }
        if base == "char" { return "static uint32_t buf; ret_i32(c, sdl_guest_str(&buf, r));" }
        if base == "SDL_Surface" { return "ret_i32(c, sdl_surface_guest(r));" }
        if SDL_OPAQUE.contains(base) || (base.hasPrefix("SDL_") && g[base] == nil) {
            return "ret_i32(c, sdl_handle(r));"
        }
        throw SdlError(why: "unsupported return: \(t)")
    }

    func thunk(_ fn: String) throws -> [String] {
        guard let d = decls[fn] else { throw SdlError(why: "\(fn) not declared") }
        let (rt, params) = d
        var pre: [String] = [], post: [String] = [], args: [String] = []
        var slot = 0
        for (t, name) in params {
            let (e, n) = try arg(fn, t, name, slot, pre: &pre, post: &post)
            args.append(e)
            slot += n
        }
        let call = "\(fn)(\(args.joined(separator: ", ")))"
        let r = try ret(rt)
        var body = pre
        body.append(r != nil ? "\(rt) r = \(call);" : "\(call);")
        body += post
        if let r { body.append(r) }
        let sig = params.map { "\($0.0) \($0.1)" }.joined(separator: ", ")
        return ["HOST_CDECL(SDL2, \(fn)) {  // \(rt) \(fn)(\(sig))"]
            + body.map { "    \($0)" } + ["}"]
    }

    func converter(_ name: String) throws -> [String] {
        guard let gr = g[name], let hr = h[name] else { throw SdlError(why: "\(name) not a record") }
        guard gr.fields.map(\.name) == hr.fields.map(\.name) else { throw SdlError(why: name) }
        var g2h: [String] = [], h2g: [String] = []
        for f in gr.fields {
            if f.type.contains(":bits") || (f.type.contains("[") && f.type.contains("*")) {
                throw SdlError(why: "\(name).\(f.name): unsupported field \(f.type)")
            }
            if sdlBaseOf(f.type) != nil {
                g2h.append("    h->\(f.name) = sdl_host_or_null(rd32(g + \(f.off)));")
                h2g.append("    wr32(g + \(f.off), sdl_handle(h->\(f.name)));")
            } else {
                g2h.append("    memcpy(&h->\(f.name), P(g + \(f.off)), sizeof h->\(f.name));")
                h2g.append("    memcpy(P(g + \(f.off)), &h->\(f.name), sizeof h->\(f.name));")
            }
        }
        return ["static void g2h_\(name)(uint32_t g, \(name) *h) {"] + g2h + ["}"]
            + ["static void h2g_\(name)(const \(name) *h, uint32_t g) {"] + h2g + ["}"]
    }

    /// The SDL_Event members whose layout differs must be exactly the ones runtime/sdl2.c converts.
    func checkEvent() {
        guard let ev = g["SDL_Event"], let hev = h["SDL_Event"] else { fail("SDL_Event not found") }
        var members = Set<String>()
        for f in ev.fields {
            var t = f.type
            if t.hasPrefix("struct ") { t = String(t.dropFirst("struct ".count)) }
            if let w = t.split(whereSeparator: { $0.isWhitespace }).first { members.insert(String(w)) }
        }
        let differ = Set(members.filter { g[$0] != nil && !same($0) })
        if differ != SDL_EVENT_HAND {
            fail("SDL_Event members with differing layouts changed: \(differ.symmetricDifference(SDL_EVENT_HAND).sorted())")
        }
        if ev.size != hev.size { fail("SDL_Event size differs") }
    }
}

/// Write sdl2_gen.c and sdl2_layout.h; returns (bridged count, sorted imports).
@discardableResult
func genSdl() -> (Int, [String]) {
    let gen = SdlGen()
    gen.checkEvent()
    let img = loadImage("noita")
    var impSet = Set<String>()
    for (_, (dll, name)) in img.imports where dll.uppercased() == "SDL2.DLL" { impSet.insert(name) }
    let imports = impSet.sorted()
    let todo = impSet.subtracting(SDL_HLE).subtracting(SDL_HAND).union(SDL_EXTRA).sorted()
    let missing = todo.filter { gen.decls[$0] == nil }
    if !missing.isEmpty { fail("not declared in the SDL2 headers: \(missing)") }
    var thunks: [String] = []
    var errors: [String] = []
    for fn in todo {
        do { thunks += try gen.thunk(fn) } catch { errors.append("\(fn): \((error as? SdlError)?.why ?? "\(error)")") }
    }
    if !errors.isEmpty { fail("can't marshal:\n  " + errors.joined(separator: "\n  ")) }
    let conv = gen.converters.sorted().flatMap { (try? gen.converter($0)) ?? [] }
    let genDir = engRoot + "/build/gen_all"
    var srcLines = [
        "// Generated by engine gen-sdl (port of tools/gen_sdl.py) from the SDL2 headers: host thunks",
        "// for the game's SDL2 imports.",
        "#include <string.h>", "#include \"hle.h\"", "#include \"sdl2.h\"", "",
    ]
    srcLines += conv
    srcLines += [""]
    srcLines += thunks
    srcLines += [""]
    writeTextFile(genDir + "/sdl2_gen.c", srcLines.joined(separator: "\n"))
    var lay = ["// Generated by engine gen-sdl: guest (i686 MSVC) layouts of the SDL2 structs.", "#pragma once"]
    for (name, rec) in gen.g.sorted(by: { $0.key < $1.key }) {
        lay.append("#define G_\(name)_SIZE \(rec.size)")
        lay += rec.fields.map { "#define G_\(name)_\($0.name) \($0.off)" }
    }
    writeTextFile(genDir + "/sdl2_layout.h", lay.joined(separator: "\n") + "\n")
    return (todo.count, imports)
}

func genSdlMain() {
    let (n, imports) = genSdl()
    print("SDL2: \(imports.count) imports: \(n) bridged (\(SDL_EXTRA.count) extra for tests), "
        + "\(SDL_HAND.count) hand-written, \(SDL_HLE.count) HLE; wrote \(engRoot)/build/gen_all/sdl2_gen.c")
}