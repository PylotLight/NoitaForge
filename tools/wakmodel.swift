import Foundation

// wakmodel.swift — pure model layer for the .wak workbench (phase C):
// archive index (same strict I1-I13 invariants as tools/wak.swift, I14/I15
// gap anomalies collected as warnings), image-kind probing (magic before
// decode), and the sprite-definition model (docs/WAK-FORMAT.md schema
// verdict): <Sprite> root + <RectAnimation> clips + <Event> triggers,
// frame-rect math (horizontal stride, clamped to the sheet, never failing)
// and timing. No UI, no globals, no stderr — callers decide presentation.
// Compiled together with its consumer (wak_preview.swift / wak_model_test.swift).

public enum WakModelError: Error, CustomStringConvertible {
    case parse(String)
    public var description: String {
        switch self { case .parse(let s): return s }
    }
}

public struct WakFileEntry {
    public let index: Int
    public let name: String
    public let offset: Int
    public let size: Int
    public init(index: Int, name: String, offset: Int, size: Int) {
        self.index = index; self.name = name; self.offset = offset; self.size = size
    }
}

public struct WakIndex {
    public let path: String
    public let bytes: [UInt8]
    public let tableEnd: Int
    public let entries: [WakFileEntry]
    public let byName: [String: WakFileEntry]
    public let byLowerName: [String: [WakFileEntry]]
    public let gapAnomalies: [String]

    public static let maxCount = 1_000_000
    public static let maxNameLen = 4_096

    public init(path: String, bytes: [UInt8], tableEnd: Int, entries: [WakFileEntry],
                byName: [String: WakFileEntry], byLowerName: [String: [WakFileEntry]],
                gapAnomalies: [String]) {
        self.path = path; self.bytes = bytes; self.tableEnd = tableEnd
        self.entries = entries; self.byName = byName; self.byLowerName = byLowerName
        self.gapAnomalies = gapAnomalies
    }

    public static func parse(path: String) throws -> WakIndex {
        let data: Data
        do { data = try Data(contentsOf: URL(fileURLWithPath: path), options: [.mappedIfSafe]) }
        catch { throw WakModelError.parse("cannot read \(path)") }
        let b = [UInt8](data)
        let fileSize = b.count
        func fail(_ tag: String, _ entryDesc: String, _ msg: String) -> WakModelError {
            .parse("\(path): \(tag) violated at \(entryDesc): \(msg)")
        }
        func u32le(_ at: Int) -> UInt32 {
            UInt32(b[at]) | UInt32(b[at + 1]) << 8 | UInt32(b[at + 2]) << 16 | UInt32(b[at + 3]) << 24
        }
        guard fileSize >= 16 else { throw fail("I3", "header", "file is \(fileSize) bytes, smaller than the 16-byte header") }
        let word0 = u32le(0), count32 = u32le(4), tableEnd32 = u32le(8), word3 = u32le(12)
        guard word0 == 0, word3 == 0 else {
            throw fail("I1", "header", "header words 0 and 3 must be 0, found \(word0) and \(word3)")
        }
        guard count32 >= 1, count32 <= UInt32(maxCount) else {
            throw fail("I2", "header", "count \(count32) outside 1...\(maxCount)")
        }
        guard tableEnd32 >= 16, Int(tableEnd32) <= fileSize else {
            throw fail("I3", "header", "table_end \(tableEnd32) outside 16...\(fileSize)")
        }
        let count = Int(count32)
        let tableEnd = Int(tableEnd32)
        var entries: [WakFileEntry] = []
        entries.reserveCapacity(count)
        var byName: [String: WakFileEntry] = [:]
        var seen: Set<String> = []
        var gapAnomalies: [String] = []
        var pos = 16
        var prevOffset = -1
        var prevEnd = -1
        var prevName = ""
        for i in 0..<count {
            let desc = "entry #\(i)"
            guard pos + 12 <= tableEnd else {
                throw fail("I4", desc, "12-byte entry header at \(pos) does not fit before table_end \(tableEnd)")
            }
            let offset = Int(u32le(pos)), size = Int(u32le(pos + 4)), nameLen = Int(u32le(pos + 8))
            guard nameLen >= 1, nameLen <= maxNameLen else {
                throw fail("I5", desc, "name length \(nameLen) outside 1...\(maxNameLen)")
            }
            guard pos + 12 + nameLen <= tableEnd else {
                throw fail("I4", desc, "name of \(nameLen) bytes at \(pos + 12) crosses table_end \(tableEnd)")
            }
            let rawName = Array(b[(pos + 12)..<(pos + 12 + nameLen)])
            for byte in rawName {
                guard byte >= 0x20, byte <= 0x7E, byte != 0x5C else {
                    let hex = rawName.map { String(format: "%02x", $0) }.joined()
                    throw fail("I6", desc, "name is not printable ASCII without NUL/backslash (hex \(hex))")
                }
            }
            let name = String(decoding: rawName, as: UTF8.self)
            let named = "entry '\(name)' (#\(i))"
            for comp in name.split(separator: "/", omittingEmptySubsequences: false) {
                guard !comp.isEmpty, comp != ".", comp != ".." else {
                    throw fail("I7", named, "name has an empty, '.' or '..' path component")
                }
            }
            guard !seen.contains(name) else { throw fail("I12", named, "duplicate entry name") }
            seen.insert(name)
            guard offset >= tableEnd else {
                throw fail("I8", named, "data offset \(offset) is under the table (table_end \(tableEnd))")
            }
            guard offset <= fileSize, size <= fileSize - offset else {
                throw fail("I9", named, "offset \(offset) + size \(size) exceeds file size \(fileSize) (truncated data?)")
            }
            guard offset >= prevOffset else {
                throw fail("I10", named, "offset \(offset) goes backwards (previous entry '\(prevName)' at \(prevOffset))")
            }
            if i > 0 {
                guard offset >= prevEnd else {
                    throw fail("I11", named, "data overlaps previous entry '\(prevName)' (ends at \(prevEnd))")
                }
                if offset - prevEnd != 1 || prevEnd >= fileSize || b[prevEnd] != 0 {
                    let start = prevEnd < fileSize ? (b[prevEnd] == 0 ? "NUL" : "non-NUL") : "EOF"
                    gapAnomalies.append("I14 gap anomaly at entry '\(name)': expected exactly one NUL separator after '\(prevName)' at \(prevEnd), found a \(offset - prevEnd)-byte gap starting \(start)")
                }
            }
            let e = WakFileEntry(index: i, name: name, offset: offset, size: size)
            entries.append(e)
            byName[name] = e
            prevOffset = offset
            prevEnd = offset + size
            prevName = name
            pos += 12 + nameLen
        }
        guard pos == tableEnd else {
            throw fail("I13", "entry table", "consumption ends at \(pos), table_end is \(tableEnd)")
        }
        if fileSize - prevEnd != 1 || prevEnd >= fileSize || b[prevEnd] != 0 {
            gapAnomalies.append("I15 gap anomaly at entry '\(prevName)': expected exactly one trailing NUL after the last entry (ends \(prevEnd), file size \(fileSize))")
        }
        var byLower: [String: [WakFileEntry]] = [:]
        for e in entries { byLower[e.name.lowercased(), default: []].append(e) }
        return WakIndex(path: path, bytes: b, tableEnd: tableEnd, entries: entries,
                        byName: byName, byLowerName: byLower, gapAnomalies: gapAnomalies)
    }

    public func data(of e: WakFileEntry) -> Data {
        Data(bytes[e.offset..<(e.offset + e.size)])
    }

    // Forgiving single lookup: exact, else unique case-insensitive (phase-B rule).
    public func entry(named requested: String) -> WakFileEntry? {
        if let e = byName[requested] { return e }
        let ci = byLowerName[requested.lowercased()] ?? []
        return ci.count == 1 ? ci[0] : nil
    }
}

// MARK: - image kinds (magic before decode; the decode-dimension cap lives here)

public enum ImageKind: Equatable {
    case png(width: Int, height: Int, bitDepth: Int, colorType: Int)
    case notAPNG(reason: String)          // .png by extension only (fake, truncated, over cap)
    case unsupportedImage(ext: String)     // .plz / .psd / .bmp: skipped in image contexts
    case empty
    case other(ext: String)

    public var isDecodablePNG: Bool {
        if case .png = self { return true }
        return false
    }
}

public func wakExtension(of name: String) -> String {
    let base = name.split(separator: "/").last.map(String.init) ?? name
    guard let dot = base.lastIndex(of: "."), dot != base.startIndex else { return "" }
    return String(base[base.index(after: dot)...])
}

public let wakMaxPNGDimension = 16_384
public let wakMaxPNGPixels: Int64 = 64_000_000

public extension WakIndex {
    func imageKind(of e: WakFileEntry) -> ImageKind {
        if e.size == 0 { return .empty }
        let ext = wakExtension(of: e.name)
        let slice = bytes[e.offset..<(e.offset + e.size)]
        switch ext {
        case "png":
            let magic: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
            guard slice.count >= 8, Array(slice.prefix(8)) == magic else {
                if Array(slice) == [0x0D, 0x0A] { return .notAPNG(reason: "magic mismatch: 2-byte CRLF placeholder, not a PNG") }
                return .notAPNG(reason: "magic mismatch, not a PNG")
            }
            guard slice.count >= 29 else { return .notAPNG(reason: "PNG signature present but truncated before IHDR") }
            func be32(_ at: Int) -> Int {
                (Int(slice[slice.startIndex + at]) << 24) | (Int(slice[slice.startIndex + at + 1]) << 16)
                    | (Int(slice[slice.startIndex + at + 2]) << 8) | Int(slice[slice.startIndex + at + 3])
            }
            guard be32(8) == 13, String(decoding: slice[slice.startIndex + 12..<slice.startIndex + 16], as: UTF8.self) == "IHDR" else {
                return .notAPNG(reason: "first chunk is not a 13-byte IHDR")
            }
            let w = be32(16), h = be32(20)
            guard w >= 1, h >= 1, w <= wakMaxPNGDimension, h <= wakMaxPNGDimension,
                  Int64(w) * Int64(h) <= wakMaxPNGPixels else {
                return .notAPNG(reason: "dimensions \(w)x\(h) exceed the decode cap (\(wakMaxPNGDimension) per side, \(wakMaxPNGPixels) pixels); decode skipped")
            }
            return .png(width: w, height: h,
                        bitDepth: Int(slice[slice.startIndex + 24]),
                        colorType: Int(slice[slice.startIndex + 25]))
        case "plz", "psd", "bmp":
            return .unsupportedImage(ext: ext)
        default:
            return .other(ext: ext)
        }
    }
}

// MARK: - sprite-definition model (census schema verdict)

public struct SpriteEvent: Equatable {
    public let frame: Int
    public let name: String
    public let probability: Double?
    public let onFinished: String?
    public init(frame: Int, name: String, probability: Double?, onFinished: String?) {
        self.frame = frame; self.name = name; self.probability = probability; self.onFinished = onFinished
    }
}

public struct FrameRect: Equatable {
    public let x: Int
    public let y: Int
    public let width: Int
    public let height: Int
    public let clamped: Bool
    public init(x: Int, y: Int, width: Int, height: Int, clamped: Bool) {
        self.x = x; self.y = y; self.width = width; self.height = height; self.clamped = clamped
    }
}

public struct RectAnimation {
    public let name: String
    public let posX: Int
    public let posY: Int
    public let frameCount: Int
    public let frameWidth: Int
    public let frameHeight: Int
    public let framesPerRow: Int // recorded, deliberately not used for layout (census: unreliable)
    public let secondsPerFrame: Double // the file's frame_wait attribute
    public let loop: Bool // absent attribute defaults to true (census phase-C inference)
    public let nextAnimation: String?
    public let shrinkByOnePixel: Bool
    public let events: [SpriteEvent]

    public init(name: String, posX: Int, posY: Int, frameCount: Int, frameWidth: Int, frameHeight: Int,
                framesPerRow: Int, secondsPerFrame: Double, loop: Bool, nextAnimation: String?,
                shrinkByOnePixel: Bool, events: [SpriteEvent]) {
        self.name = name; self.posX = posX; self.posY = posY
        self.frameCount = frameCount; self.frameWidth = frameWidth; self.frameHeight = frameHeight
        self.framesPerRow = framesPerRow; self.secondsPerFrame = secondsPerFrame
        self.loop = loop; self.nextAnimation = nextAnimation
        self.shrinkByOnePixel = shrinkByOnePixel; self.events = events
    }

    public var framesPerSecond: Double { secondsPerFrame > 0 ? 1.0 / secondsPerFrame : 0 }

    // Census-verified layout: frames advance horizontally from (pos_x, pos_y)
    // with stride frame_width; frames_per_row never wraps. Rects are clamped
    // to the sheet (11% of clips overflow by 1-2 px, the engine tolerates);
    // a frame wholly outside collapses to a zero-size rect at the edge.
    // shrink_by_one_pixel="1" narrows the drawn width by one pixel (inferred
    // engine behaviour; stride stays frame_width).
    public func frameRect(at index: Int, sheetWidth: Int, sheetHeight: Int) -> FrameRect? {
        guard index >= 0, index < frameCount, frameWidth > 0, frameHeight > 0, sheetWidth > 0, sheetHeight > 0 else { return nil }
        let rawW = max(0, frameWidth - (shrinkByOnePixel ? 1 : 0))
        let rawX = posX + index * frameWidth
        let rawY = posY
        let x0 = min(max(rawX, 0), sheetWidth), x1 = min(rawX + rawW, sheetWidth)
        let y0 = min(max(rawY, 0), sheetHeight), y1 = min(rawY + frameHeight, sheetHeight)
        let clamped = x0 != rawX || x1 != rawX + rawW || y0 != rawY || y1 != rawY + frameHeight
        return FrameRect(x: x0, y: y0, width: max(0, x1 - x0), height: max(0, y1 - y0), clamped: clamped)
    }

    // How many stride slots start inside a sheet row of this width (info only).
    public func derivedColumns(sheetWidth: Int) -> Int {
        guard frameWidth > 0, sheetWidth > posX else { return 0 }
        return (sheetWidth - posX + frameWidth - 1) / frameWidth
    }

    // Timing: frame_wait seconds per frame; loop wraps, non-loop holds the
    // last frame. Non-positive wait or frame count pins to frame 0.
    public func frameIndex(atTime t: Double) -> Int {
        guard frameCount > 0, secondsPerFrame > 0 else { return 0 }
        let step = Int(max(0, t) / secondsPerFrame)
        return loop ? step % frameCount : min(step, frameCount - 1)
    }

    public func events(atFrame frame: Int) -> [SpriteEvent] {
        events.filter { $0.frame == frame }
    }
}

public struct SpriteDef {
    public let entryName: String
    public let filename: String // sheet reference (one hop; census: never another sprite def)
    public let offsetX: Double
    public let offsetY: Double
    public let defaultAnimation: String?
    public let animations: [RectAnimation]
    public let rawAttributes: [String: String]

    public init(entryName: String, filename: String, offsetX: Double, offsetY: Double,
                defaultAnimation: String?, animations: [RectAnimation], rawAttributes: [String: String]) {
        self.entryName = entryName; self.filename = filename
        self.offsetX = offsetX; self.offsetY = offsetY
        self.defaultAnimation = defaultAnimation; self.animations = animations
        self.rawAttributes = rawAttributes
    }

    public func animation(named name: String) -> RectAnimation? {
        animations.first { $0.name == name }
    }

    public var effectiveDefaultAnimation: RectAnimation? {
        if let d = defaultAnimation, let a = animation(named: d) { return a }
        return animations.first
    }

    // Parse XML data as a sprite definition; nil when it has no <Sprite> root
    // (the common case when scanning every .xml in the archive).
    public static func parse(entryName: String, data: Data) -> SpriteDef? {
        final class Collector: NSObject, XMLParserDelegate {
            var spriteAttrs: [String: String]? = nil
            var anims: [RectAnimation] = []
            var currentEvents: [SpriteEvent] = []
            var inAnim = false

            func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                        qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
                switch elementName {
                case "Sprite" where spriteAttrs == nil:
                    spriteAttrs = attributeDict
                case "RectAnimation" where spriteAttrs != nil && !inAnim:
                    inAnim = true
                    currentEvents = []
                    func intAttr(_ k: String) -> Int {
                        guard let v = attributeDict[k] else { return 0 }
                        return Int(v) ?? Int(Double(v) ?? 0)
                    }
                    let loopAttr = attributeDict["loop"]
                    anims.append(RectAnimation(
                        name: attributeDict["name"] ?? "",
                        posX: intAttr("pos_x"), posY: intAttr("pos_y"),
                        frameCount: intAttr("frame_count"),
                        frameWidth: intAttr("frame_width"), frameHeight: intAttr("frame_height"),
                        framesPerRow: intAttr("frames_per_row"),
                        secondsPerFrame: Double(attributeDict["frame_wait"] ?? "") ?? 0,
                        loop: loopAttr == nil ? true : loopAttr == "1",
                        nextAnimation: attributeDict["next_animation"],
                        shrinkByOnePixel: attributeDict["shrink_by_one_pixel"] == "1",
                        events: []))
                case "Event" where inAnim:
                    currentEvents.append(SpriteEvent(
                        frame: Int(attributeDict["frame"] ?? "") ?? 0,
                        name: attributeDict["name"] ?? "",
                        probability: Double(attributeDict["probability"] ?? ""),
                        onFinished: attributeDict["on_finished"]))
                default:
                    break
                }
            }

            func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
                if elementName == "RectAnimation", inAnim {
                    inAnim = false
                    let a = anims[anims.count - 1]
                    anims[anims.count - 1] = RectAnimation(
                        name: a.name, posX: a.posX, posY: a.posY, frameCount: a.frameCount,
                        frameWidth: a.frameWidth, frameHeight: a.frameHeight,
                        framesPerRow: a.framesPerRow, secondsPerFrame: a.secondsPerFrame,
                        loop: a.loop, nextAnimation: a.nextAnimation,
                        shrinkByOnePixel: a.shrinkByOnePixel, events: currentEvents)
                    currentEvents = []
                }
            }
        }
        let collector = Collector()
        let parser = XMLParser(data: data)
        parser.delegate = collector
        // The game tolerates XML that libxml2 rejects (5 of 1,225 shipped defs);
        // fall back to a tolerant tag scanner (the census's own method) so a
        // malformed def still previews instead of vanishing from the list.
        guard parser.parse(), let attrs = collector.spriteAttrs else {
            return regexParse(entryName: entryName, data: data)
        }
        func dbl(_ k: String) -> Double { Double(attrs[k] ?? "") ?? 0 }
        return SpriteDef(entryName: entryName,
                         filename: attrs["filename"] ?? "",
                         offsetX: dbl("offset_x"), offsetY: dbl("offset_y"),
                         defaultAnimation: attrs["default_animation"],
                         animations: collector.anims,
                         rawAttributes: attrs)
    }

    // Tolerant fallback scanner for defs XMLParser rejects: walks
    // Sprite/RectAnimation/Event tags in document order with the shipped
    // attribute vocabulary. nil when there is no <Sprite> tag at all.
    static func regexParse(entryName: String, data: Data) -> SpriteDef? {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        func attrs(of tag: String) -> [String: String] {
            var out: [String: String] = [:]
            let re = try! NSRegularExpression(pattern: #"([\w][\w-]*)\s*=\s*"([^"]*)""#)
            for m in re.matches(in: tag, range: NSRange(tag.startIndex..., in: tag)) {
                out[(tag as NSString).substring(with: m.range(at: 1))] = (tag as NSString).substring(with: m.range(at: 2))
            }
            return out
        }
        let tagRe = try! NSRegularExpression(pattern: #"<(/?)(Sprite|RectAnimation|Event)\b[^>]*>"#)
        var spriteAttrs: [String: String]? = nil
        var anims: [RectAnimation] = []
        var currentEvents: [SpriteEvent] = []
        var inAnim = false
        let ns = text as NSString
        for m in tagRe.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let closing = ns.substring(with: m.range(at: 1)) == "/"
            let tag = ns.substring(with: m.range(at: 2))
            let whole = ns.substring(with: m.range)
            let selfClosing = whole.hasSuffix("/>")
            if closing {
                if tag == "RectAnimation", inAnim {
                    inAnim = false
                    let a = anims[anims.count - 1]
                    anims[anims.count - 1] = RectAnimation(
                        name: a.name, posX: a.posX, posY: a.posY, frameCount: a.frameCount,
                        frameWidth: a.frameWidth, frameHeight: a.frameHeight,
                        framesPerRow: a.framesPerRow, secondsPerFrame: a.secondsPerFrame,
                        loop: a.loop, nextAnimation: a.nextAnimation,
                        shrinkByOnePixel: a.shrinkByOnePixel, events: currentEvents)
                    currentEvents = []
                }
                continue
            }
            let at = attrs(of: whole)
            switch tag {
            case "Sprite" where spriteAttrs == nil:
                spriteAttrs = at
            case "RectAnimation" where spriteAttrs != nil && !inAnim:
                func intAttr(_ k: String) -> Int {
                    guard let v = at[k] else { return 0 }
                    return Int(v) ?? Int(Double(v) ?? 0)
                }
                anims.append(RectAnimation(
                    name: at["name"] ?? "",
                    posX: intAttr("pos_x"), posY: intAttr("pos_y"),
                    frameCount: intAttr("frame_count"),
                    frameWidth: intAttr("frame_width"), frameHeight: intAttr("frame_height"),
                    framesPerRow: intAttr("frames_per_row"),
                    secondsPerFrame: Double(at["frame_wait"] ?? "") ?? 0,
                    loop: at["loop"] == nil ? true : at["loop"] == "1",
                    nextAnimation: at["next_animation"],
                    shrinkByOnePixel: at["shrink_by_one_pixel"] == "1",
                    events: []))
                inAnim = !selfClosing
                currentEvents = []
            case "Event" where inAnim:
                currentEvents.append(SpriteEvent(
                    frame: Int(at["frame"] ?? "") ?? 0,
                    name: at["name"] ?? "",
                    probability: Double(at["probability"] ?? ""),
                    onFinished: at["on_finished"]))
            default:
                break
            }
        }
        guard let attrs = spriteAttrs else { return nil }
        func dbl(_ k: String) -> Double { Double(attrs[k] ?? "") ?? 0 }
        return SpriteDef(entryName: entryName,
                         filename: attrs["filename"] ?? "",
                         offsetX: dbl("offset_x"), offsetY: dbl("offset_y"),
                         defaultAnimation: attrs["default_animation"],
                         animations: anims,
                         rawAttributes: attrs)
    }
}

public extension WakIndex {
    // Every sprite-definition XML in the archive, sorted by entry name.
    func allSpriteDefs() -> [SpriteDef] {
        var out: [SpriteDef] = []
        for e in entries where wakExtension(of: e.name) == "xml" {
            if let d = SpriteDef.parse(entryName: e.name, data: data(of: e)) { out.append(d) }
        }
        return out.sorted { $0.entryName < $1.entryName }
    }

    // One-hop sheet resolution (forgiving lookup; may be missing/plz/fake).
    func sheetEntry(for def: SpriteDef) -> WakFileEntry? {
        entry(named: def.filename)
    }
}
