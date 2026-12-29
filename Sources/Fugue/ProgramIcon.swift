import AppKit
import FugueCodingAgents
import FugueFoundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

struct ProgramIconDefinition: Decodable, Equatable {
    struct GradientLayer: Decodable, Equatable {
        /// Degrees: 0 runs left to right, 90 bottom to top.
        let angle: CGFloat
        /// `[location, "#rrggbbaa"]` pairs.
        let stops: [[Stop]]
        enum Stop: Decodable, Equatable {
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
                      let rgba = UInt32(text.dropFirst(), radix: 16), text.count == 9 else { return nil }
                colors.append(NSColor(srgbRed: CGFloat(rgba >> 24 & 0xff) / 255, green: CGFloat(rgba >> 16 & 0xff) / 255,
                                      blue: CGFloat(rgba >> 8 & 0xff) / 255, alpha: CGFloat(rgba & 0xff) / 255))
                locations.append(location)
            }
            return colors.count >= 2 ? locations.withUnsafeBufferPointer { NSGradient(colors: colors, atLocations: $0.baseAddress, colorSpace: .sRGB) } : nil
        }
    }
    let id, assetName, file: String
    let aliases: [String]
    let tileRole, tileRendering, headerRendering: String
    /// The title Build 1853 shows for every alias of this glyph ("Claude Code" for `claude`).
    var displayName: String? = nil
    /// Paint a few template glyphs (Gemini, Antigravity) with gradients instead of one colour.
    var foregroundGradient: [GradientLayer]? = nil
}

struct ProgramIconCatalog: Decodable {
    struct Role: Decodable {
        let top, middle, bottom, foreground: String
        func color(_ text: String) -> NSColor { NSColor(rgb: UInt32(text.dropFirst(), radix: 16) ?? 0) }
    }
    let format: String
    let glyphs: [ProgramIconDefinition]
    let tileRoles: [String: Role]
    /// Titles for programs without a glyph of their own (`java` shows "Java" on the terminal tile).
    var displayNames: [String: String]? = nil
    /// Extra process names for an existing glyph id (`agy` → `antigravity`); only Fugue's catalog uses it.
    var aliases: [String: String]? = nil
    /// Build 1853's catalog, kept byte-for-byte as exported.
    static let shared: ProgramIconCatalog? = load("catalog")
    /// Programs Fugue recognises beyond Build 1853: Antigravity's `agy` command and TRAE's CLI.
    static let fugue: ProgramIconCatalog? = load("fugue-catalog")
    private static func load(_ name: String) -> ProgramIconCatalog? {
        guard let data = CompressedResource.data(forResource: name, withExtension: "json", subdirectory: "ProgramGlyphs"),
              let value = try? JSONDecoder().decode(Self.self, from: data),
              value.format == "fugue-program-glyphs-v1" else { return nil }
        return value
    }
    /// Every glyph, the first; look one up by id here rather than in `shared`.
    static let glyphs: [ProgramIconDefinition] = (shared?.glyphs ?? []) + (fugue?.glyphs ?? [])
    private static let aliases: [String: ProgramIconDefinition] = {
        var result = Dictionary(glyphs.flatMap { value in value.aliases.map { ($0, value) } }, uniquingKeysWith: { first, _ in first })
        for (name, id) in fugue?.aliases ?? [:] where result[name] == nil {
            if let definition = glyphs.first(where: { $0.id == id }) { result[name] = definition }
        }
        return result
    }()
    private static let definitionsByID: [String: ProgramIconDefinition] = Dictionary(
        glyphs.map { ($0.id, $0) },
        uniquingKeysWith: { first, _ in first }
    )
    static func definition(id: String) -> ProgramIconDefinition? {
        definitionsByID[id]
    }
    static func tileRole(_ name: String) -> Role? { shared?.tileRoles[name] ?? fugue?.tileRoles[name] }
    static func normalized(_ process: String) -> String {
        CodingAgent.normalizedProgramName(process)
    }
    /// Build 1853 recognises a program only by the names it was probed with; anything
    /// else (including names that merely equal a glyph id, like `placeholder`) gets the
    /// terminal tile.
    static func definition(for process: String) -> ProgramIconDefinition? {
        aliases[normalized(process)] ?? aliases["terminal"]
    }
    static func recognizes(_ process: String) -> Bool {
        let name = normalized(process)
        guard !name.isEmpty else { return false }
        return (aliases[name].map { $0.id != "terminal" } ?? false) || shared?.displayNames?[name] != nil
    }
    /// The name a pane shows for its foreground program: the product name for a
    /// recognised program ("Claude Code", "Kubernetes"), otherwise the process name.
    static func displayName(for process: String) -> String {
        let name = normalized(process)
        if let title = shared?.displayNames?[name] { return title }
        if let definition = aliases[name], definition.id != "terminal", let title = definition.displayName { return title }
        return process
    }
    /// A program started through a link keeps the link's name only in argv[0]: Claude
    /// Code's native build runs as `~/.local/share/claude/versions/2.1.319` but is
    /// launched as `claude`, and the catalog displays it as Claude Code. The process name wins
    /// when the catalog recognises it; otherwise a recognised command name does.
    static func programName(process: String, command: String) -> String {
        // Cursor's CLI runs as `exec -a "$0" node index.js`: the kernel names it `node`, and argv[0]
        // is whatever it was launched as, `cursor-agent` or its newer name `agent`.
        if normalized(process) == "node", ["cursor-agent", "agent"].contains(normalized(command)) { return "cursor-agent" }
        guard !command.isEmpty, command != process, !recognizes(process), recognizes(command) else { return process }
        return command
    }
    /// The same, then the file the process runs when neither name is one Fugue knows. Claude Code's
    /// native installer keeps every release as `…/claude/versions/2.1.325`; a launcher that execs that
    /// file by its path (a sandbox wrapper running `sandbox-exec -f profile …/versions/2.1.325`) leaves
    /// the version number as both the process name and argv[0]. `executablePath` runs only in that case.
    static func programName(process: String, command: String, executablePath: () -> String?) -> String {
        let name = programName(process: process, command: command)
        let key = normalized(name)
        guard !key.isEmpty, aliases[key] == nil, shared?.displayNames?[key] == nil,
              let path = executablePath(), let installed = installedProgramName(executablePath: path) else { return name }
        return installed
    }
    /// The program a versioned install names by where it lives: `…/claude/versions/<version>` is `claude`.
    static func installedProgramName(executablePath path: String) -> String? {
        let parts = path.lowercased().split(separator: "/")
        guard parts.count >= 3, parts[parts.count - 2] == "versions", parts[parts.count - 3] == "claude" else { return nil }
        return "claude"
    }
    static let imageCacheLimit = 256
    private static let images = LockedLRUCache<String, NSImage>(capacity: imageCacheLimit)
    static var cachedImageCount: Int { images.count }
    static func clearCache() {
        images.removeAll(keepingCapacity: false)
    }
    private static func storeImage(_ image: NSImage, forKey key: String) {
        images.set(image, for: key)
    }
    private struct GlyphPack {
        let payload: Data
        let entries: [String: Range<Int>]
    }

    private static let glyphPack: GlyphPack? = {
        guard let raw = CompressedResource.data(forResource: "glyphs", withExtension: "pack", subdirectory: "ProgramGlyphs"),
              raw.count >= 8 else { return nil }
        let magic = raw.prefix(4)
        guard magic == Data("FGPG".utf8) else { return nil }
        func readUInt16(_ offset: Int) -> Int {
            Int(raw[offset]) | (Int(raw[offset + 1]) << 8)
        }
        func readUInt32(_ offset: Int) -> Int {
            Int(raw[offset])
                | (Int(raw[offset + 1]) << 8)
                | (Int(raw[offset + 2]) << 16)
                | (Int(raw[offset + 3]) << 24)
        }
        guard readUInt16(4) == 1 else { return nil }
        let count = readUInt16(6)
        var cursor = 8
        var entries: [String: Range<Int>] = [:]
        entries.reserveCapacity(count)
        for _ in 0..<count {
            guard cursor + 2 <= raw.count else { return nil }
            let nameLen = readUInt16(cursor)
            cursor += 2
            guard cursor + nameLen + 8 <= raw.count else { return nil }
            guard let name = String(data: raw[cursor..<(cursor + nameLen)], encoding: .utf8) else { return nil }
            cursor += nameLen
            let offset = readUInt32(cursor)
            let length = readUInt32(cursor + 4)
            cursor += 8
            guard offset >= 0, length > 0, offset + length <= raw.count else { return nil }
            entries[name] = offset..<(offset + length)
        }
        return GlyphPack(payload: raw, entries: entries)
    }()

    static func glyphData(for file: String) -> Data? {
        if let pack = glyphPack, let range = pack.entries[file] {
            return pack.payload.subdata(in: range)
        }
        guard let url = FugueResources.bundle?.url(forResource: file, withExtension: nil, subdirectory: "ProgramGlyphs") else {
            return nil
        }
        return try? Data(contentsOf: url)
    }

    static func glyph(_ definition: ProgramIconDefinition) -> NSImage? {
        if let image = images.value(for: definition.id) { return image }
        guard let data = glyphData(for: definition.file),
              let image = NSImage(data: data) else { return nil }
        storeImage(image, forKey: definition.id)
        return image
    }
    static func headerImage(for process: String) -> NSImage? {
        definition(for: process).flatMap { headerImage(definition: $0) }
    }
    static func headerImage(definition: ProgramIconDefinition) -> NSImage? {
        guard let original = glyph(definition) else { return nil }
        let key = "header:" + definition.id
        if let image = images.value(for: key) { return image }
        let image: NSImage
        if definition.headerRendering == "luminance",
           let rasterized = luminanceMaskImage(from: original) {
            image = rasterized
        } else {
            image = original.copy() as! NSImage
        }
        image.isTemplate = true
        storeImage(image, forKey: key)
        return image
    }
    private static func luminanceMaskImage(from original: NSImage) -> NSImage? {
        // Preserve internal shading when the native header applies its foreground tint.
        // Rasterize once into an sRGB premultiplied RGBA CGContext and transform bytes directly
        // instead of per-pixel ObjC `colorAt(x:y:)`/`setColor(_:atX:y:)` calls.
        let rep = original.representations.first
        let pixelWidth = max(1, rep.map { $0.pixelsWide > 0 ? $0.pixelsWide : Int((original.size.width * 2).rounded()) } ?? Int((original.size.width * 2).rounded()))
        let pixelHeight = max(1, rep.map { $0.pixelsHigh > 0 ? $0.pixelsHigh : Int((original.size.height * 2).rounded()) } ?? Int((original.size.height * 2).rounded()))
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: pixelWidth,
                height: pixelHeight,
                bitsPerComponent: 8,
                bytesPerRow: pixelWidth * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
              ) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        original.draw(in: NSRect(x: 0, y: 0, width: CGFloat(pixelWidth), height: CGFloat(pixelHeight)), from: .zero, operation: .sourceOver, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        guard let storage = ctx.data else { return nil }
        let bytes = storage.assumingMemoryBound(to: UInt8.self)
        // Premultiplied channels satisfy `L(R*A, G*A, B*A) = A * L(R, G, B)`, so setting
        // RGBA = (outAlpha, outAlpha, outAlpha, outAlpha) yields premultiplied white at alpha = A * luminance.
        let pixelCount = pixelWidth * pixelHeight
        for pixel in 0..<pixelCount {
            let offset = pixel * 4
            let luma = ColorMath.perceptualLuma(
                red: Double(bytes[offset]),
                green: Double(bytes[offset + 1]),
                blue: Double(bytes[offset + 2])
            )
            let alpha = UInt8(min(255, max(0, luma.rounded())))
            bytes[offset] = alpha
            bytes[offset + 1] = alpha
            bytes[offset + 2] = alpha
            bytes[offset + 3] = alpha
        }
        guard let cgImage = ctx.makeImage() else { return nil }
        return NSImage(cgImage: cgImage, size: original.size)
    }
    private static func monochrome(_ source: NSImage) -> NSImage {
        // AppKit cacheDisplay does not apply SwiftUI's compositing filters.
        // Keep the grayscale pixels in the image, at the requested backing
        // resolution, so native display and diagnostic capture draw the same art.
        let representations = LockedLRUCache<String, CGImage>(capacity: 8)
        return NSImage(size: source.size, flipped: false) { (bounds: NSRect) -> Bool in
            guard let destination = NSGraphicsContext.current?.cgContext else { return false }
            let transform = destination.ctm
            let width = max(1, Int(ceil(bounds.width * hypot(transform.a, transform.b))))
            let height = max(1, Int(ceil(bounds.height * hypot(transform.c, transform.d))))
            let key = "\(width)x\(height)"
            let image: CGImage
            if let cached = representations.value(for: key) { image = cached }
            else {
                guard let rgb = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                    bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(cgContext: rgb, flipped: false)
                source.draw(in: NSRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)), from: .zero, operation: .sourceOver, fraction: 1)
                NSGraphicsContext.restoreGraphicsState()
                guard let storage = rgb.data else { return false }
                let bytes = storage.assumingMemoryBound(to: UInt8.self)
                // Work on premultiplied channels; a linear combination retains
                // premultiplication and leaves alpha exactly as originally drawn.
                for pixel in 0..<(width * height) {
                    let offset = pixel * 4
                    let luma = ColorMath.perceptualLuma(
                        red: Double(bytes[offset]),
                        green: Double(bytes[offset + 1]),
                        blue: Double(bytes[offset + 2])
                    )
                    let value = UInt8(min(255, max(0, luma.rounded())))
                    bytes[offset] = value; bytes[offset + 1] = value; bytes[offset + 2] = value
                }
                guard let converted = rgb.makeImage() else { return false }
                representations.set(converted, for: key); image = converted
            }
            destination.draw(image, in: bounds)
            return true
        }
    }
    static func tile(
        for process: String,
        side: CGFloat,
        dark: Bool,
        colored: Bool = true,
        shellIconTheme: ShellIconTheme? = nil,
        shellIconPalette: ShellIconTheme.Palette? = nil
    ) -> NSImage? {
        guard let definition = definition(for: process), let glyph = glyph(definition),
              let role = tileRole(definition.tileRole) else { return nil }
        let resolvedShellTheme = shellIconTheme ?? ShellIconTheme.current
        let shellColors = definition.id == "terminal"
            ? resolvedShellTheme.tileColors(dark: dark, palette: shellIconPalette)
            : nil
        let key = "tile:\(definition.id):\(side):\(dark):\(colored)" + (shellColors.map { ":\(resolvedShellTheme.rawValue):\($0.middle):\($0.foreground)" } ?? "")
        if let image = images.value(for: key) { return image }
        if !colored {
            guard let source = tile(
                for: process,
                side: side,
                dark: dark,
                colored: true,
                shellIconTheme: resolvedShellTheme,
                shellIconPalette: shellIconPalette
            ) else { return nil }
            let image = monochrome(source); storeImage(image, forKey: key); return image
        }
        let representations = LockedLRUCache<String, CGImage>(capacity: 8)
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { bounds in
            guard let destination = NSGraphicsContext.current?.cgContext else { return false }
            let transform = destination.ctm
            let width = max(1, Int(ceil(bounds.width * hypot(transform.a, transform.b))))
            let height = max(1, Int(ceil(bounds.height * hypot(transform.c, transform.d))))
            let repKey = "\(width)x\(height)"
            let raster: CGImage
            if let cached = representations.value(for: repKey) {
                raster = cached
            } else {
                guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
                      let rgb = CGContext(
                          data: nil,
                          width: width,
                          height: height,
                          bitsPerComponent: 8,
                          bytesPerRow: width * 4,
                          space: colorSpace,
                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
                      ) else { return false }
                let drawBounds = NSRect(origin: .zero, size: bounds.size)
                rgb.scaleBy(
                    x: CGFloat(width) / max(1, drawBounds.width),
                    y: CGFloat(height) / max(1, drawBounds.height)
                )
                Self.drawTile(
                    definition: definition,
                    glyph: glyph,
                    role: role,
                    side: side,
                    dark: dark,
                    shellColors: shellColors,
                    in: rgb,
                    bounds: drawBounds
                )
                guard let created = rgb.makeImage() else { return false }
                representations.set(created, for: repKey)
                raster = created
            }
            destination.draw(raster, in: bounds)
            return true
        }
        storeImage(image, forKey: key)
        return image
    }

    /// The pane header's glyph as the header draws it (`headerImage`, 14 × 14 pt, scaled
    /// proportionally down and centred), as a Retina PNG whose alpha a web page uses as a mask.
    static func headerPNG(id: String, scale: CGFloat = 2) -> Data? {
        guard let definition = definition(id: id), let image = headerImage(definition: definition) else { return nil }
        let side: CGFloat = 14
        let pixels = Int(side * scale)
        guard image.size.width > 0, image.size.height > 0, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: pixels * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return nil }
        context.scaleBy(x: scale, y: scale)
        let factor = min(1, side / image.size.width, side / image.size.height)
        let size = NSSize(width: image.size.width * factor, height: image.size.height * factor)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        image.draw(in: NSRect(x: (side - size.width) / 2, y: (side - size.height) / 2, width: size.width, height: size.height),
                   from: .zero, operation: .sourceOver, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        guard let cgImage = context.makeImage() else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output as CFMutableData, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, cgImage, nil)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }

    /// Renders a Retina PNG of the native program icon tile for web surfaces (`/_assets/icon-<id>-<d|l>.png`).
    static func tilePNG(
        id: String,
        side: CGFloat = 20,
        scale: CGFloat = 2,
        dark: Bool
    ) -> Data? {
        guard let definition = definition(id: id),
              let glyph = glyph(definition),
              let role = tileRole(definition.tileRole) else { return nil }
        let pixelSide = max(1, Int((side * scale).rounded()))
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let rgb = CGContext(
                  data: nil,
                  width: pixelSide,
                  height: pixelSide,
                  bitsPerComponent: 8,
                  bytesPerRow: pixelSide * 4,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
              ) else { return nil }
        let drawBounds = NSRect(x: 0, y: 0, width: side, height: side)
        rgb.scaleBy(
            x: CGFloat(pixelSide) / max(1, drawBounds.width),
            y: CGFloat(pixelSide) / max(1, drawBounds.height)
        )
        drawTile(
            definition: definition,
            glyph: glyph,
            role: role,
            side: side,
            dark: dark,
            shellColors: nil,
            in: rgb,
            bounds: drawBounds
        )
        guard let cgImage = rgb.makeImage() else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output as CFMutableData,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else { return nil }
        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    private static func drawTile(
        definition: ProgramIconDefinition,
        glyph: NSImage,
        role: Role,
        side: CGFloat,
        dark: Bool,
        shellColors: (top: NSColor, middle: NSColor, bottom: NSColor, foreground: NSColor)?,
        in rgb: CGContext,
        bounds drawBounds: NSRect
    ) {
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: rgb, flipped: false)
        let scale = side / 22
        let outer = drawBounds.insetBy(dx: 0.5 * scale, dy: 2.5 * scale)
        let radius = 5 * scale
        let shape = NSBezierPath(roundedRect: outer, xRadius: radius, yRadius: radius)
        NSGraphicsContext.saveGraphicsState()
        rgb.setShadow(offset: CGSize(width: 0, height: -0.4 * scale), blur: 0.8 * scale, color: NSColor.black.withAlphaComponent(dark ? 0.35 : 0.14).cgColor)
        (dark ? NSColor(rgb: 0x1a1e21) : .white).setFill(); shape.fill()
        NSGraphicsContext.restoreGraphicsState()
        (dark ? NSColor.black.withAlphaComponent(0.55) : NSColor(rgb: 0xc7c8cb)).setStroke()
        shape.lineWidth = 0.65 * scale; shape.stroke()
        let inset: CGFloat = (dark ? 0.6 : 0.9) * scale
        let inner = outer.insetBy(dx: inset, dy: inset)
        let face = NSBezierPath(roundedRect: inner, xRadius: 4 * scale, yRadius: 4 * scale)
        NSGraphicsContext.saveGraphicsState(); face.addClip()
        let gradient = NSGradient(colors: shellColors.map { [$0.bottom, $0.middle, $0.top] } ?? [role.color(role.bottom), role.color(role.middle), role.color(role.top)], atLocations: [0, 0.55, 1], colorSpace: .sRGB)!
        gradient.draw(in: inner, angle: 90)
        let shine = NSGradient(starting: NSColor.white.withAlphaComponent(0), ending: NSColor.white.withAlphaComponent(dark ? 0.1 : 0.2))!
        shine.draw(in: NSRect(x: inner.minX, y: inner.midY, width: inner.width, height: inner.height / 2), angle: 90)
        NSGraphicsContext.restoreGraphicsState()
        NSColor.white.withAlphaComponent(dark ? 0.2 : 0.75).setStroke(); face.lineWidth = 0.6 * scale; face.stroke()
        // Build 1853 fits each glyph in a 12 × 10 pt box on its 24 pt tile canvas
        // (square marks come out 10 pt, wide ones 12 pt across).
        let factor = min(side * 0.5 / glyph.size.width, side * 10 / 24 / glyph.size.height)
        let size = NSSize(width: glyph.size.width * factor, height: glyph.size.height * factor)
        let rect = NSRect(x: drawBounds.midX - size.width / 2, y: drawBounds.midY - size.height / 2, width: size.width, height: size.height)
        NSGraphicsContext.saveGraphicsState()
        rgb.beginTransparencyLayer(auxiliaryInfo: nil)
        glyph.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
        if definition.tileRendering == "template" {
            (shellColors?.foreground ?? role.color(role.foreground)).setFill(); rect.fill(using: .sourceIn)
            if let layers = definition.foregroundGradient {
                // Each layer tints the glyph only (source-atop keeps its alpha).
                NSGraphicsContext.current?.compositingOperation = .sourceAtop
                for layer in layers { layer.gradient?.draw(in: rect, angle: layer.angle) }
            }
        }
        rgb.endTransparencyLayer()
        NSGraphicsContext.restoreGraphicsState()
        NSGraphicsContext.restoreGraphicsState()
    }
}
