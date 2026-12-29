import AppKit
import Compression
import SwiftUI

/// The Fugue terminal's tab icon tile, drawn the same way here: the same catalog and glyphs
/// (`Resources/ProgramGlyphs`, kept byte-identical to `Sources/Fugue/ProgramGlyphs` by a test)
/// and the same tile drawing as `ProgramIconCatalog.tile` (Build 1853's program tiles), with the
/// standard shell colours.
enum DeckProgramTile {
    struct Definition: Decodable {
        struct GradientLayer: Decodable {
            let angle: CGFloat
            let stops: [[Stop]]
            enum Stop: Decodable {
                case location(CGFloat), color(String)
                init(from decoder: Decoder) throws {
                    let value = try decoder.singleValueContainer()
                    if let number = try? value.decode(Double.self) { self = .location(CGFloat(number)) } else { self = .color(try value.decode(String.self)) }
                }
            }
            var gradient: NSGradient? {
                var colors: [NSColor] = [], locations: [CGFloat] = []
                for stop in stops {
                    guard stop.count == 2, case .location(let location) = stop[0], case .color(let text) = stop[1],
                          text.count == 9, let rgba = UInt32(text.dropFirst(), radix: 16) else { return nil }
                    colors.append(NSColor(srgbRed: CGFloat(rgba >> 24 & 0xff) / 255, green: CGFloat(rgba >> 16 & 0xff) / 255,
                                          blue: CGFloat(rgba >> 8 & 0xff) / 255, alpha: CGFloat(rgba & 0xff) / 255))
                    locations.append(location)
                }
                return colors.count >= 2 ? locations.withUnsafeBufferPointer { NSGradient(colors: colors, atLocations: $0.baseAddress, colorSpace: .sRGB) } : nil
            }
        }
        let id, file: String
        let aliases: [String]
        let tileRole, tileRendering: String
        var foregroundGradient: [GradientLayer]? = nil
    }

    struct Role: Decodable {
        let top, middle, bottom, foreground: String
        func color(_ text: String) -> NSColor { DeckProgramTile.color(hex: text) }
    }

    struct Catalog: Decodable {
        let format: String
        let glyphs: [Definition]
        let tileRoles: [String: Role]
        var aliases: [String: String]? = nil
    }

    private static let catalogs: [Catalog] = ["catalog", "fugue-catalog"].compactMap { name in
        guard let data = resource(name + ".json"),
              let value = try? JSONDecoder().decode(Catalog.self, from: data),
              value.format == "fugue-program-glyphs-v1" else { return nil }
        return value
    }

    private static let definitionsByAlias: [String: Definition] = {
        let glyphs = catalogs.flatMap(\.glyphs)
        var result = Dictionary(glyphs.flatMap { g in g.aliases.map { ($0, g) } }, uniquingKeysWith: { first, _ in first })
        for (name, id) in catalogs.compactMap(\.aliases).flatMap({ $0 }) where result[name] == nil {
            if let definition = glyphs.first(where: { $0.id == id }) { result[name] = definition }
        }
        return result
    }()

    private static func role(_ name: String) -> Role? {
        catalogs.lazy.compactMap { $0.tileRoles[name] }.first
    }

    /// The terminal's rule (`CodingAgent.normalizedProgramName`): the command's file name, lowercased.
    /// Cut out of the string, as there: `URL(fileURLWithPath:)` resolves a relative name against the
    /// working directory, a getcwd system call.
    static func normalized(_ process: String) -> String {
        let first = process.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { $0.isWhitespace }).first ?? ""
        var name = first.split(separator: "/").last.map { $0.lowercased() } ?? ""
        while name.hasPrefix("-") { name.removeFirst() }
        if name.hasPrefix("python"), name.dropFirst(6).allSatisfy({ $0.isNumber || $0 == "." }) { return "python" }
        return name
    }

    static func definition(for process: String) -> Definition? {
        definitionsByAlias[normalized(process)] ?? definitionsByAlias["terminal"]
    }

    /// Whether the catalog has a tile of its own for the program (not the generic terminal).
    static func hasOwnTile(_ process: String) -> Bool {
        definitionsByAlias[normalized(process)] != nil
    }

    /// The program whose tile a terminal row shows. A recognised agent's tile wins: fugue-server
    /// reports the raw process name, which for an agent is often a runtime or a version
    /// (Claude Code's process is named "2.1.340", others run as "node"), while Fugue's own list
    /// reports none. With the Terminal app closed Deck reads the server, and those names drew the
    /// plain terminal tile on every agent row. Otherwise the program's own tile, else the agent
    /// name or program as given (the generic tile).
    static func tileProgram(programName: String, agentName: String?) -> String {
        if let agentName, !agentName.isEmpty {
            let agent = program(forAgentName: agentName)
            if hasOwnTile(agent) { return agent }
        }
        if !programName.isEmpty { return programName }
        return agentName.map { program(forAgentName: $0) } ?? ""
    }

    /// The program Deck shows for an agent it knows only by name (a Codex or TRAE conversation
    /// with no terminal of its own).
    static func program(forAgentName name: String) -> String {
        switch name.lowercased() {
        case let n where n.contains("claude"): return "claude"
        case let n where n.contains("codex"): return "codex"
        case let n where n.contains("trae"): return "traex"
        case let n where n.contains("antigravity") || n == "agy": return "agy"
        // Cursor's CLI calls itself "Grok Build".
        case let n where n.contains("cursor") || n.contains("grok build") || n.contains("grok-build"): return "cursor-agent"
        case "grok": return "grok"
        case let n where n.contains("gemini"): return "gemini"
        default: return name
        }
    }

    // MARK: - Resources

    /// Through `DeckResources`, never `Bundle.module`: in a packaged app SwiftPM's accessor
    /// only knows the build machine's path, and stops the process on any other Mac.
    private static let bundleDirectory: URL? = DeckResources.bundle?.url(forResource: "ProgramGlyphs", withExtension: nil)

    /// A catalog or the glyph pack: `name.lzfse` decoded, or `name` as is.
    static func resource(_ name: String) -> Data? {
        guard let dir = bundleDirectory else { return nil }
        if let compressed = try? Data(contentsOf: dir.appendingPathComponent(name + ".lzfse")) {
            return decompressLZFSE(compressed)
        }
        return try? Data(contentsOf: dir.appendingPathComponent(name))
    }

    private static let glyphPack: (payload: Data, entries: [String: Range<Int>])? = {
        guard let raw = resource("glyphs.pack"), raw.count >= 8, raw.prefix(4) == Data("FGPG".utf8) else { return nil }
        let bytes = [UInt8](raw)
        func u16(_ o: Int) -> Int { Int(bytes[o]) | Int(bytes[o + 1]) << 8 }
        func u32(_ o: Int) -> Int { Int(bytes[o]) | Int(bytes[o + 1]) << 8 | Int(bytes[o + 2]) << 16 | Int(bytes[o + 3]) << 24 }
        guard u16(4) == 1 else { return nil }
        var cursor = 8
        var entries: [String: Range<Int>] = [:]
        for _ in 0..<u16(6) {
            guard cursor + 2 <= bytes.count else { return nil }
            let nameLength = u16(cursor); cursor += 2
            guard cursor + nameLength + 8 <= bytes.count,
                  let name = String(bytes: bytes[cursor..<(cursor + nameLength)], encoding: .utf8) else { return nil }
            cursor += nameLength
            let offset = u32(cursor), length = u32(cursor + 4); cursor += 8
            guard length > 0, offset + length <= bytes.count else { return nil }
            entries[name] = offset..<(offset + length)
        }
        return (raw, entries)
    }()

    private static let cache = NSCache<NSString, NSImage>()

    private static func glyph(_ definition: Definition) -> NSImage? {
        let key = "glyph:\(definition.id)" as NSString
        if let image = cache.object(forKey: key) { return image }
        guard let pack = glyphPack, let range = pack.entries[definition.file],
              let image = NSImage(data: pack.payload.subdata(in: range)) else { return nil }
        cache.setObject(image, forKey: key)
        return image
    }

    // MARK: - Tile

    /// The terminal's tile for `process` at `side` points.
    static func tile(for process: String, side: CGFloat, dark: Bool) -> NSImage? {
        guard let definition = definition(for: process), let glyph = glyph(definition),
              let role = role(definition.tileRole) else { return nil }
        let key = "tile:\(definition.id):\(side):\(dark)" as NSString
        if let image = cache.object(forKey: key) { return image }
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { bounds in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            drawTile(definition: definition, glyph: glyph, role: role, side: side, dark: dark, in: context, bounds: bounds)
            return true
        }
        cache.setObject(image, forKey: key)
        return image
    }

    /// Where `DeckProgramTileView` draws in its `side`-point frame (the artwork is drawn at
    /// side + 2, centred): the tile's rounded rect, its corner radius, and the box its glyph is
    /// fitted in. The sidebar's new tab draws its tile with these, so it lines up with the rest.
    static func layout(side: CGFloat) -> (tile: CGSize, cornerRadius: CGFloat, glyphBox: CGSize) {
        let canvas = side + 2
        let scale = canvas / 22
        return (CGSize(width: canvas - 1 * scale, height: canvas - 5 * scale), 5 * scale,
                CGSize(width: canvas * 0.5, height: canvas * 10 / 24))
    }

    /// `ProgramIconCatalog.drawTile`, with the standard shell colours.
    private static func drawTile(definition: Definition, glyph: NSImage, role: Role, side: CGFloat, dark: Bool,
                                 in rgb: CGContext, bounds drawBounds: NSRect) {
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: rgb, flipped: false)
        let scale = side / 22
        let outer = drawBounds.insetBy(dx: 0.5 * scale, dy: 2.5 * scale)
        let shape = NSBezierPath(roundedRect: outer, xRadius: 5 * scale, yRadius: 5 * scale)
        NSGraphicsContext.saveGraphicsState()
        rgb.setShadow(offset: CGSize(width: 0, height: -0.4 * scale), blur: 0.8 * scale,
                      color: NSColor.black.withAlphaComponent(dark ? 0.35 : 0.14).cgColor)
        (dark ? color(hex: "#1a1e21") : .white).setFill(); shape.fill()
        NSGraphicsContext.restoreGraphicsState()
        (dark ? NSColor.black.withAlphaComponent(0.55) : color(hex: "#c7c8cb")).setStroke()
        shape.lineWidth = 0.65 * scale; shape.stroke()
        let inset: CGFloat = (dark ? 0.6 : 0.9) * scale
        let inner = outer.insetBy(dx: inset, dy: inset)
        let face = NSBezierPath(roundedRect: inner, xRadius: 4 * scale, yRadius: 4 * scale)
        NSGraphicsContext.saveGraphicsState(); face.addClip()
        NSGradient(colors: [role.color(role.bottom), role.color(role.middle), role.color(role.top)],
                   atLocations: [0, 0.55, 1], colorSpace: .sRGB)?.draw(in: inner, angle: 90)
        NSGradient(starting: NSColor.white.withAlphaComponent(0), ending: NSColor.white.withAlphaComponent(dark ? 0.1 : 0.2))?
            .draw(in: NSRect(x: inner.minX, y: inner.midY, width: inner.width, height: inner.height / 2), angle: 90)
        NSGraphicsContext.restoreGraphicsState()
        NSColor.white.withAlphaComponent(dark ? 0.2 : 0.75).setStroke(); face.lineWidth = 0.6 * scale; face.stroke()
        // Build 1853 fits each glyph in a 12 × 10 pt box on its 24 pt tile canvas.
        let factor = min(side * 0.5 / glyph.size.width, side * 10 / 24 / glyph.size.height)
        let size = NSSize(width: glyph.size.width * factor, height: glyph.size.height * factor)
        let rect = NSRect(x: drawBounds.midX - size.width / 2, y: drawBounds.midY - size.height / 2, width: size.width, height: size.height)
        NSGraphicsContext.saveGraphicsState()
        rgb.beginTransparencyLayer(auxiliaryInfo: nil)
        glyph.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
        if definition.tileRendering == "template" {
            role.color(role.foreground).setFill(); rect.fill(using: .sourceIn)
            if let layers = definition.foregroundGradient {
                NSGraphicsContext.current?.compositingOperation = .sourceAtop
                for layer in layers { layer.gradient?.draw(in: rect, angle: layer.angle) }
            }
        }
        rgb.endTransparencyLayer()
        NSGraphicsContext.restoreGraphicsState()
        NSGraphicsContext.restoreGraphicsState()
    }

    static func color(hex text: String) -> NSColor {
        let rgb = UInt32(text.dropFirst(), radix: 16) ?? 0
        return NSColor(srgbRed: CGFloat(rgb >> 16 & 0xff) / 255, green: CGFloat(rgb >> 8 & 0xff) / 255,
                       blue: CGFloat(rgb & 0xff) / 255, alpha: 1)
    }

    static func decompressLZFSE(_ compressed: Data, maxBytes: Int = 16 << 20) -> Data? {
        guard !compressed.isEmpty else { return nil }
        var stream = compression_stream(dst_ptr: UnsafeMutablePointer<UInt8>(bitPattern: 1)!, dst_size: 0,
                                        src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!, src_size: 0, state: nil)
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_LZFSE) == COMPRESSION_STATUS_OK else { return nil }
        defer { compression_stream_destroy(&stream) }
        let chunk = 64 * 1024
        var output = Data()
        var scratch = [UInt8](repeating: 0, count: chunk)
        return compressed.withUnsafeBytes { raw -> Data? in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            stream.src_ptr = base
            stream.src_size = raw.count
            while true {
                let status = scratch.withUnsafeMutableBufferPointer { dst -> compression_status in
                    stream.dst_ptr = dst.baseAddress!
                    stream.dst_size = dst.count
                    return compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                }
                let produced = chunk - stream.dst_size
                if produced > 0 {
                    if output.count + produced > maxBytes { return nil }
                    output.append(contentsOf: scratch.prefix(produced))
                }
                switch status {
                case COMPRESSION_STATUS_END: return output
                case COMPRESSION_STATUS_OK: if produced == 0 && stream.src_size == 0 { return nil }
                default: return nil
                }
            }
        }
    }
}

/// A tab's icon as the Fugue terminal draws it.
struct DeckProgramTileView: View {
    let program: String
    let side: CGFloat
    let palette: DeckPalette

    var body: some View {
        if let image = DeckProgramTile.tile(for: program, side: side + 2, dark: palette.isDark) {
            // The artwork has a one-point rim outside the nominal tile, as in the terminal.
            Image(nsImage: image).frame(width: side, height: side)
        } else {
            Image(systemName: "terminal").frame(width: side, height: side)
        }
    }
}
