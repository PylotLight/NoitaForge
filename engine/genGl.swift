// genGl.swift: the OpenGL bridge generator — port of tools/gen_gl.py (+ glsurvey.header_names).
// __stdcall host thunks for opengl32.dll that call the host's legacy 2.1 OpenGL, marshalling arguments
// from the 32-bit guest stack. Which names: every GL command named in noita.exe that the macOS legacy
// headers declare. Signatures come from third_party/khronos/gl.xml. Writes build/gen_all/gl_gen.c.
import Foundation

let GL_HAND: Set<String> = ["glGetString", "glShaderSource", "glMapBuffer", "glUnmapBuffer", "glGetBufferPointerv",
                            "glDeleteSync", "glMultiDrawElements", "glMultiDrawElementsBaseVertex"]
let GL_INT: Set<String> = ["GLenum", "GLint", "GLuint", "GLsizei", "GLboolean", "GLbitfield", "GLbyte", "GLubyte",
                           "GLshort", "GLushort", "GLchar", "GLhalf", "GLclampx", "GLfixed"]
let GL_WIDE: [String: String] = ["GLdouble": "ARG_F64", "GLclampd": "ARG_F64", "GLint64": "ARG_I64", "GLuint64": "ARG_I64"]
let GL_FLOAT: Set<String> = ["GLfloat", "GLclampf"]
let GL_PTRSIZED: Set<String> = ["GLintptr", "GLsizeiptr"]
// The pointer argument (by name) that is a buffer offset while the binding is non-zero.
let GL_ARRAY: Set<String> = Set(["Vertex", "Color", "TexCoord", "Normal", "SecondaryColor", "FogCoord", "EdgeFlag",
                                 "Index", "VertexAttrib", "VertexAttribI"].map { "gl\($0)Pointer" })
    .union(["glInterleavedArrays"])
let GL_UNPACK: Set<String> = Set(["", "Compressed"].flatMap { c in
    ["", "Sub"].flatMap { s in [1, 2, 3].map { "gl\(c)Tex\(s)Image\($0)D" } }
}).union(["glDrawPixels", "glBitmap", "glPolygonStipple", "glPixelMapfv", "glPixelMapuiv", "glPixelMapusv"])
let GL_PACK: Set<String> = ["glReadPixels", "glGetTexImage", "glGetCompressedTexImage", "glGetPolygonStipple",
                            "glGetPixelMapfv", "glGetPixelMapuiv", "glGetPixelMapusv"]
let GL_POINTER_PARAMS: Set<String> = ["pointer", "indices", "pixels", "data", "img", "bitmap", "mask", "values"]

let GL_DRAWELEMENTS = try! NSRegularExpression(pattern: "^glDraw(Range)?Elements\\w*$")
let GL_HEADER_FN = try! NSRegularExpression(pattern: "\\b(gl[A-Z]\\w*)\\s*\\(")

func glBinding(_ name: String) -> String? {
    if GL_ARRAY.contains(name) { return "GL_ARRAY_BUFFER_BINDING" }
    if nsGroups(GL_DRAWELEMENTS, name) != nil { return "GL_ELEMENT_ARRAY_BUFFER_BINDING" }
    if GL_UNPACK.contains(name) { return "GL_PIXEL_UNPACK_BUFFER_BINDING" }
    if GL_PACK.contains(name) { return "GL_PIXEL_PACK_BUFFER_BINDING" }
    return nil
}

// ---- gl.xml ------------------------------------------------------------------------
func xmlFindChild(_ e: XMLElement, _ name: String) -> XMLElement? {
    for c in e.children ?? [] {
        if let c = c as? XMLElement, c.name == name { return c }
    }
    return nil
}

func xmlFindDeep(_ e: XMLElement, _ name: String) -> XMLElement? {
    if let f = xmlFindChild(e, name) { return f }
    for c in e.children ?? [] {
        if let c = c as? XMLElement, let f = xmlFindDeep(c, name) { return f }
    }
    return nil
}

func xmlText(_ e: XMLElement) -> String {
    var s = ""
    for n in e.children ?? [] {
        if n.name == nil { s += n.stringValue ?? "" }        // text node
        else if let el = n as? XMLElement { s += xmlText(el) }
    }
    return s
}

/// Everything before the last occurrence of `s` (Python's rsplit(s, 1)[0]).
func rsplitOnce(_ text: String, _ s: String) -> String {
    guard let r = text.range(of: s, options: .backwards) else { return text }
    return String(text[text.startIndex..<r.lowerBound])
}

/// name -> (return type, [(type, param name)]) from gl.xml.
func glCommands() -> [String: (ret: String, params: [(String, String)])] {
    let path = engRoot + "/third_party/khronos/gl.xml"
    guard let data = FileManager.default.contents(atPath: path),
          let xml = try? XMLDocument(data: data, options: XMLNode.Options(rawValue: 0)),
          let root = xml.rootElement(),
          let commands = xmlFindDeep(root, "commands") else { fail("cannot parse \(path)") }
    var out: [String: (String, [(String, String)])] = [:]
    for c in commands.children ?? [] {
        guard let c = c as? XMLElement, c.name == "command",
              let proto = xmlFindChild(c, "proto"),
              let nameEl = xmlFindChild(proto, "name") else { continue }
        let name = xmlText(nameEl)
        guard !name.isEmpty else { continue }
        let ret = normWS(rsplitOnce(xmlText(proto), name))
        var params: [(String, String)] = []
        for p in c.children ?? [] {
            guard let p = p as? XMLElement, p.name == "param",
                  let nameEl = xmlFindChild(p, "name") else { continue }
            let pn = xmlText(nameEl)
            guard !pn.isEmpty else { continue }
            let t = normStars(rsplitOnce(xmlText(p), pn))
            params.append((t, pn))
        }
        out[name] = (ret, params)
    }
    return out
}

// ---- noita.exe's GL name table -------------------------------------------------------
/// GL command names in noita.exe (its GL loader's name table: NUL-separated "gl..." strings).
func glGameNames() -> Set<String> {
    let path = gameDir() + "/noita.exe"
    guard let data = FileManager.default.contents(atPath: path) else { fail("cannot read \(path)") }
    let b = [UInt8](data)
    let n = b.count
    func isWord(_ c: UInt8) -> Bool {
        (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || (c >= 48 && c <= 57) || c == 95
    }
    var names = Set<String>()
    var i = 0
    while i < n {
        guard b[i] == 0 else { i += 1; continue }
        let start = i + 1
        var j = start
        while j < n && isWord(b[j]) { j += 1 }
        if j > start && j < n && b[j] == 0 {
            let tok = String(decoding: b[start..<j], as: UTF8.self)
            if tok.hasPrefix("gl"), tok.count > 2 {
                let u = tok[tok.index(tok.startIndex, offsetBy: 2)]
                if u >= "A" && u <= "Z" { names.insert(tok) }
            }
        }
        i = j
    }
    return names
}

/// GL function names the macOS legacy headers declare.
func glHeaderNames(_ headers: [String]) -> Set<String> {
    let r = runProc(["xcrun", "--show-sdk-path"])
    guard r.code == 0 else { fail("xcrun --show-sdk-path failed: \(r.err)") }
    let sdk = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
    var names = Set<String>()
    for h in headers {
        let path = sdk + "/System/Library/Frameworks/OpenGL.framework/Headers/" + h
        let text = readTextFile(path)
        for m in nsMatches(GL_HEADER_FN, text) {
            if let g = m.first ?? nil, !g.isEmpty { names.insert(g) }
        }
    }
    return names
}

// ---- the thunks ---------------------------------------------------------------------
struct GlError: Error { let why: String }

func glThunk(_ name: String, _ ret: String, _ params: [(String, String)]) throws -> String {
    var args: [String] = [], pre: [String] = [], post: [String] = []
    var slot = 0
    let bind = glBinding(name)
    for (t, pn) in params {
        let a = "ARG(\(slot))"
        slot += 1
        if GL_INT.contains(t) {
            args.append("(\(t))\(a)")
        } else if GL_FLOAT.contains(t) {
            args.append("ARG_F32(\(slot - 1))")
        } else if let w = GL_WIDE[t] {
            args.append("(\(t))\(w)(\(slot - 1))")
            slot += 1
        } else if GL_PTRSIZED.contains(t) {
            args.append("(\(t))(int32_t)\(a)")
        } else if t == "GLsync" {
            args.append("gl_sync_host(\(a))")
        } else if t == "void * *" {
            pre.append("void *p\(slot - 1) = NULL;")
            args.append("&p\(slot - 1)")
            post.append("if (\(a)) wr32(\(a), gl_guest_ptr(p\(slot - 1)));")
        } else if t.filter({ $0 == "*" }).count == 1 && t.hasSuffix("*")
                    && (GL_INT.contains(t.replacingOccurrences(of: "const", with: "").replacingOccurrences(of: "*", with: "").trimmingCharacters(in: .whitespaces))
                        || GL_FLOAT.contains(t.replacingOccurrences(of: "const", with: "").replacingOccurrences(of: "*", with: "").trimmingCharacters(in: .whitespaces))
                        || GL_WIDE[t.replacingOccurrences(of: "const", with: "").replacingOccurrences(of: "*", with: "").trimmingCharacters(in: .whitespaces)] != nil
                        || t.replacingOccurrences(of: "const", with: "").replacingOccurrences(of: "*", with: "").trimmingCharacters(in: .whitespaces) == "void") {
            if let bind, GL_POINTER_PARAMS.contains(pn) {
                args.append("gl_buf_ptr(\(bind), \(a))")
            } else {
                args.append("ARG_PTR(\(slot - 1))")
            }
        } else {
            throw GlError(why: "parameter \(pn): \(t)")
        }
    }
    let call = "\(name)(\(args.joined(separator: ", ")))"
    var body: [String]
    if ret == "void" {
        body = pre + ["\(call);"] + post
    } else if GL_INT.contains(ret) {
        body = pre + ["ret_i32(c, (uint32_t)\(call));"] + post
    } else if ret == "GLsync" {
        body = ["ret_i32(c, gl_sync_guest(\(call)));"]
    } else {
        throw GlError(why: "returns \(ret)")
    }
    let zero = ret == "void" ? "" : " ret_i32(c, 0);"
    return "HOST_STDCALL(opengl32, \(name), \(4 * slot)) {\(zero) if (GL_CTX) { \(body.joined(separator: " ")) } }"
}

/// Write gl_gen.c; returns (game names, bridged names, generated count).
@discardableResult
func genGl() -> (Set<String>, [String], Int) {
    let cmds = glCommands()
    let names = glGameNames()
    let unknown = names.filter { cmds[$0] == nil }.sorted()
    if !unknown.isEmpty { fail("not in gl.xml: \(unknown)") }
    let hdr = glHeaderNames(["gl.h", "glext.h"])
    let bridged = names.intersection(hdr).sorted()
    var out: [String] = []
    var errors: [String] = []
    for n in bridged {
        if GL_HAND.contains(n) { continue }
        guard let (ret, params) = cmds[n] else { continue }
        do { out.append(try glThunk(n, ret, params)) }
        catch { errors.append("\(n): \((error as? GlError)?.why ?? "\(error)")") }
    }
    if !errors.isEmpty { fail("can't marshal:\n  " + errors.joined(separator: "\n  ")) }
    let genDir = engRoot + "/build/gen_all"
    var lines = [
        "// Generated by engine gen-gl (port of tools/gen_gl.py) from gl.xml: __stdcall host",
        "// thunks for opengl32.dll.",
        "#include \"opengl32.h\"", "",
    ]
    lines += out
    lines += [""]
    writeTextFile(genDir + "/gl_gen.c", lines.joined(separator: "\n"))
    return (names, bridged, out.count)
}

func genGlMain() {
    let (names, bridged, n) = genGl()
    print("opengl32: \(names.count) GL names in noita.exe, \(bridged.count) in the legacy headers: \(n) generated, "
        + "\(GL_HAND.count) hand-written; wrote \(engRoot)/build/gen_all/gl_gen.c")
}