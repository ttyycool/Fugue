import AppKit
import CoreText
import Foundation
import ImageIO
import XCTest
@testable import Fugue

/// What fugue-server ships for its Web Shell page so the page looks like the app on a server the
/// app never attached to: the app's theme catalog (`web-themes.json`), and its program icons
/// (`program-icons.json`: which glyph each program name shows, and the name it shows when the app
/// renames it; `program-icons.pack`: each glyph's
/// tile, light and dark, as `ProgramIconCatalog.tilePNG` draws it for the app's own web page).
/// It also ships the app's Symbols Nerd Font (`symbols-nerd-font.ttf.gz`, with its license), which
/// the page draws the terminal's icons with, as the app's font cascade does.
/// Run with FUGUE_WRITE_SERVER_WEB_ASSETS=1 to write them again after the catalogs change.
final class WebShellServerAssetsTests: XCTestCase {
    private static let assets: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("server/crates/fugue-feishu/assets")
    private var writing: Bool { ProcessInfo.processInfo.environment["FUGUE_WRITE_SERVER_WEB_ASSETS"] == "1" }

    static func themesJSON() throws -> Data {
        try JSONSerialization.data(withJSONObject: FeishuWebTerminalHTMLTemplate.themesPayload(), options: [.sortedKeys])
    }

    /// Every name the app recognises, normalised, with the glyph it shows; names showing the terminal
    /// tile are left out (the server falls back to it).
    static func iconAliases() -> [String: String] {
        var result: [String: String] = [:]
        var names = Set<String>()
        for glyph in ProgramIconCatalog.glyphs { names.formUnion(glyph.aliases) }
        names.formUnion(ProgramIconCatalog.fugue?.aliases?.keys.map { $0 } ?? [])
        for name in names {
            guard let id = ProgramIconCatalog.definition(for: name)?.id, id != "terminal" else { continue }
            result[ProgramIconCatalog.normalized(name)] = id
        }
        return result
    }

    /// The name a pane shows for each program the app recognises (`ProgramIconCatalog.displayName`:
    /// "Claude Code" for `claude`, "Java" for `java`), by normalised name; a program it does not
    /// rename (its process name is what it shows) is left out.
    static func displayNames() -> [String: String] {
        var names = Set<String>(ProgramIconCatalog.glyphs.flatMap(\.aliases))
        names.formUnion(ProgramIconCatalog.fugue?.aliases?.keys.map { $0 } ?? [])
        names.formUnion(ProgramIconCatalog.shared?.displayNames?.keys.map { $0 } ?? [])
        var result: [String: String] = [:]
        for name in names {
            let shown = ProgramIconCatalog.displayName(for: name)
            if shown != name { result[ProgramIconCatalog.normalized(name)] = shown }
        }
        return result
    }

    /// A glyph as `ProgramIconCatalog.drawTile` paints it on a `side`-point tile: its rect on the
    /// tile (top-left origin, points) and the glyph alone, tinted, as a PNG at `scale`.
    static func glyph(_ definition: ProgramIconDefinition, side: CGFloat = 20, scale: CGFloat = 3) -> (rect: CGRect, png: Data)? {
        guard let glyph = ProgramIconCatalog.glyph(definition), let role = ProgramIconCatalog.tileRole(definition.tileRole) else { return nil }
        let factor = min(side * 0.5 / glyph.size.width, side * 10 / 24 / glyph.size.height)
        let size = CGSize(width: glyph.size.width * factor, height: glyph.size.height * factor)
        let rect = CGRect(x: side / 2 - size.width / 2, y: side / 2 - size.height / 2, width: size.width, height: size.height)
        let width = max(1, Int((size.width * scale).rounded(.up))), height = max(1, Int((size.height * scale).rounded(.up)))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return nil }
        context.scaleBy(x: CGFloat(width) / size.width, y: CGFloat(height) / size.height)
        let box = NSRect(origin: .zero, size: size)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        glyph.draw(in: box, from: .zero, operation: .sourceOver, fraction: 1)
        if definition.tileRendering == "template" {
            role.color(role.foreground).setFill(); box.fill(using: .sourceIn)
            if let layers = definition.foregroundGradient {
                NSGraphicsContext.current?.compositingOperation = .sourceAtop
                for layer in layers { layer.gradient?.draw(in: box, angle: layer.angle) }
            }
        }
        context.endTransparencyLayer()
        NSGraphicsContext.restoreGraphicsState()
        guard let image = context.makeImage() else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output as CFMutableData, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return (rect, output as Data)
    }

    /// `FGPI`, a little-endian UInt16 count, then per glyph its id (UInt16 length, UTF-8), offset
    /// and length (UInt32 each, from the start of the pack), then the PNGs.
    static func pack(_ entries: [(String, Data)]) -> Data {
        var header = Data("FGPI".utf8)
        func u16(_ v: Int, _ d: inout Data) { d.append(UInt8(v & 0xff)); d.append(UInt8(v >> 8 & 0xff)) }
        func u32(_ v: Int, _ d: inout Data) { for s in [0, 8, 16, 24] { d.append(UInt8(v >> s & 0xff)) } }
        u16(entries.count, &header)
        var offset = header.count + entries.reduce(0) { $0 + 2 + $1.0.utf8.count + 8 }
        var index = Data(), body = Data()
        for (name, png) in entries {
            u16(name.utf8.count, &index); index.append(Data(name.utf8))
            u32(offset, &index); u32(png.count, &index)
            body.append(png); offset += png.count
        }
        return header + index + body
    }

    static func unpack(_ data: Data) -> [(String, Data)] {
        let bytes = [UInt8](data)
        guard bytes.count >= 6, Data(bytes[0..<4]) == Data("FGPI".utf8) else { return [] }
        func u16(_ i: Int) -> Int { Int(bytes[i]) | Int(bytes[i + 1]) << 8 }
        func u32(_ i: Int) -> Int { u16(i) | u16(i + 2) << 16 }
        var at = 6, out: [(String, Data)] = []
        for _ in 0..<u16(4) {
            let length = u16(at); at += 2
            let name = String(decoding: bytes[at..<at + length], as: UTF8.self); at += length
            let offset = u32(at), size = u32(at + 4); at += 8
            guard offset + size <= bytes.count else { return out }
            out.append((name, Data(bytes[offset..<offset + size])))
        }
        return out
    }

    struct PixelSize: Equatable { let width, height: Int }
    static func pixelSize(_ blob: Data) -> PixelSize? {
        guard let source = CGImageSourceCreateWithData(blob as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        return PixelSize(width: image.width, height: image.height)
    }

    /// The catalog file (aliases, and per glyph its tile colours, bottom to top, its glyph rect and
    /// its pane header size) and the glyph pack.
    static func programIcons() -> (json: Data, pack: Data)? {
        let aliases = iconAliases()
        var tiles: [String: Any] = [:], entries: [(String, Data)] = []
        for id in ["terminal"] + Set(aliases.values).sorted() {
            guard let definition = ProgramIconCatalog.definition(id: id), let role = ProgramIconCatalog.tileRole(definition.tileRole),
                  let (rect, png) = glyph(definition) else { continue }
            func r(_ v: CGFloat) -> Double { (Double(v) * 1000).rounded() / 1000 }
            var tile: [String: Any] = ["c": [role.bottom, role.middle, role.top], "r": [r(rect.minX), r(rect.minY), r(rect.width), r(rect.height)]]
            // The pane header's glyph (`PaneHeaderView`: 14 × 14 pt, scaled proportionally down),
            // and `l` when the header tints its luminance (`headerImage`, headerRendering).
            if let size = ProgramIconCatalog.glyph(definition)?.size, size.width > 0, size.height > 0 {
                let scale = min(1, 14 / size.width, 14 / size.height)
                tile["h"] = [r(size.width * scale), r(size.height * scale)]
            }
            if definition.headerRendering == "luminance" { tile["l"] = 1 }
            tiles[id] = tile
            entries.append((id, png))
        }
        guard let json = try? JSONSerialization.data(withJSONObject: ["aliases": aliases, "names": displayNames(), "tiles": tiles],
                                                     options: [.sortedKeys]) else { return nil }
        return (json, pack(entries))
    }

    func testTheServerShipsTheAppsThemeCatalog() throws {
        let expected = try Self.themesJSON()
        let file = Self.assets.appendingPathComponent("web-themes.json")
        if writing { try FileManager.default.createDirectory(at: Self.assets, withIntermediateDirectories: true); try expected.write(to: file) }
        let shipped = try Data(contentsOf: file)
        let a = try JSONSerialization.jsonObject(with: shipped) as? [[String: Any]]
        let b = try JSONSerialization.jsonObject(with: expected) as? [[String: Any]]
        XCTAssertEqual(a?.count, b?.count)
        XCTAssertGreaterThan(b?.count ?? 0, 10)
        XCTAssertEqual(shipped, expected, "server/crates/fugue-feishu/assets/web-themes.json is out of date: run this test with FUGUE_WRITE_SERVER_WEB_ASSETS=1")
    }

    func testTheServerShipsTheAppsProgramIcons() throws {
        let (json, pack) = try XCTUnwrap(Self.programIcons())
        let namesFile = Self.assets.appendingPathComponent("program-icons.json")
        let packFile = Self.assets.appendingPathComponent("program-icons.pack")
        if writing {
            try FileManager.default.createDirectory(at: Self.assets, withIntermediateDirectories: true)
            try json.write(to: namesFile)
            try pack.write(to: packFile)
        }
        let stale = "is out of date: run this test with FUGUE_WRITE_SERVER_WEB_ASSETS=1, then scripts/web-program-icons.py"
        XCTAssertEqual(try Data(contentsOf: namesFile), json, "program-icons.json " + stale)
        // The pack's glyphs are re-encoded (lossless WebP, scripts/web-program-icons.py): the same
        // glyphs at the same pixel sizes, in any image format ImageIO reads.
        let expected = Dictionary(uniqueKeysWithValues: Self.unpack(pack).map { ($0.0, Self.pixelSize($0.1)) })
        let shipped = Self.unpack(try Data(contentsOf: packFile))
        XCTAssertEqual(shipped.map(\.0).sorted(), expected.keys.sorted(), "program-icons.pack " + stale)
        for (id, blob) in shipped {
            XCTAssertNotNil(Self.pixelSize(blob), "\(id) does not decode")
            XCTAssertEqual(Self.pixelSize(blob), expected[id] ?? nil, "\(id) " + stale)
        }
        // The programs the audit names show their own glyph, as in the app.
        let aliases = Self.iconAliases()
        for (name, id) in ["codex": "codex", "claude": "claude", "agy": "antigravity", "gemini": "gemini", "cursor-agent": "cursor", "python3.12": "python"] {
            XCTAssertEqual(aliases[ProgramIconCatalog.normalized(name)] ?? ProgramIconCatalog.definition(for: name)?.id, id, name)
        }
        XCTAssertNil(aliases["bash"], "a shell shows the terminal tile")
        // The names the app shows for them (tab titles, sidebar rows, pane headers).
        let names = Self.displayNames()
        for (name, shown) in ["claude": "Claude Code", "codex": "Codex", "traex": "TRAE", "agy": "Antigravity", "cursor-agent": "Cursor",
                              "python3.12": "Python", "java": "Java", "brew": "Homebrew"] {
            XCTAssertEqual(names[ProgramIconCatalog.normalized(name)], shown, name)
            XCTAssertEqual(ProgramIconCatalog.displayName(for: name), shown, name)
        }
        XCTAssertNil(names["sleep"], "a program the app does not know shows its own name")
        XCTAssertNil(names["zsh"], "a shell shows its own name")
    }

    /// The page's terminal icons (a powerline prompt's folder and branch) come from the app's own
    /// Symbols Nerd Font: fugue-server embeds it gzipped, the app's server serves it from the
    /// bundle, and the page's `@font-face` names it for every code point the font has.
    func testTheServerShipsTheAppsSymbolsFont() throws {
        let font = try XCTUnwrap(FeishuWebTerminalAssets.symbolsFont?.data, "the app's bundled Symbols Nerd Font")
        let appLicense = try Data(contentsOf: XCTUnwrap(FugueResources.bundle?.url(forResource: "SymbolsNerdFont-LICENSE", withExtension: nil, subdirectory: "SymbolFonts")))
        let gzFile = Self.assets.appendingPathComponent("symbols-nerd-font.ttf.gz")
        let licenseFile = Self.assets.appendingPathComponent("symbols-nerd-font-LICENSE")
        if writing {
            // gzip -9 -n: the same font always gives the same bytes.
            let gzip = Process(), input = Pipe(), output = Pipe()
            gzip.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
            gzip.arguments = ["-9", "-n", "-c"]
            gzip.standardInput = input
            gzip.standardOutput = output
            try gzip.run()
            let writer = input.fileHandleForWriting
            DispatchQueue.global().async { writer.write(font); try? writer.close() }
            let gz = output.fileHandleForReading.readDataToEndOfFile()
            gzip.waitUntilExit()
            XCTAssertEqual(gzip.terminationStatus, 0)
            try gz.write(to: gzFile)
            try appLicense.write(to: licenseFile)
        }
        let stale = "is out of date: run this test with FUGUE_WRITE_SERVER_WEB_ASSETS=1"
        let shipped = try XCTUnwrap(FeishuWebTerminalAssets.gunzip(try Data(contentsOf: gzFile)), "symbols-nerd-font.ttf.gz does not decompress")
        XCTAssertTrue(shipped == font, "symbols-nerd-font.ttf.gz " + stale)
        XCTAssertEqual(try Data(contentsOf: licenseFile), appLicense, "symbols-nerd-font-LICENSE " + stale)

        // The font the app draws with: SymbolsNF, holding the prompt's folder and branch icons.
        let descriptor = try XCTUnwrap((CTFontManagerCreateFontDescriptorsFromData(font as CFData) as? [CTFontDescriptor])?.first)
        let ctFont = CTFontCreateWithFontDescriptor(descriptor, 12, nil)
        XCTAssertEqual(CTFontCopyPostScriptName(ctFont) as String, "SymbolsNF")
        XCTAssertEqual(TerminalCustomGlyphs.bundledSymbolsFont(size: 12).map { CTFontCopyPostScriptName($0 as CTFont) as String }, "SymbolsNF")

        // The page's @font-face: the served font, after the terminal's font, for the private-use code
        // points the app draws from it (`TerminalCustomGlyphs.isPUA`), and no others: the app draws the
        // font's few other symbols (⏻ ☰ ⭘) from the system's cascade unless the user names fallbacks.
        let page = try XCTUnwrap(FeishuWebTerminalAssets.templateHTML())
        XCTAssertTrue(page.contains("@font-face{font-family:SymbolsNF;src:url(__ASSET_BASE__/\(FeishuWebTerminalAssets.symbolsFontFilename))"), "the page names the font")
        XCTAssertTrue(page.contains("_WB_DESKTOP_FONT_FAMILY='Menlo,SymbolsNF,"), "the desktop layout's terminals draw with it after Menlo")
        XCTAssertTrue(page.contains("'JetBrains Mono','Fira Code',SymbolsNF,monospace"), "the phone's terminals draw with it")
        let declared = try XCTUnwrap(page.range(of: #"unicode-range:([^;}]+)"#, options: .regularExpression).map { String(page[$0].dropFirst("unicode-range:".count)) })
        let ranges: [ClosedRange<UInt32>] = declared.split(separator: ",").compactMap { part in
            let bounds = part.trimmingCharacters(in: .whitespaces).dropFirst(2).split(separator: "-").compactMap { UInt32($0, radix: 16) }
            guard let low = bounds.first else { return nil }
            return low...(bounds.count > 1 ? bounds[1] : low)
        }
        let characters = CTFontCopyCharacterSet(ctFont)
        var mapped = 0, outside: [String] = []
        for scalar in UInt32(0x20)...UInt32(0x10FFFF) where CFCharacterSetIsLongCharacterMember(characters, scalar) {
            guard let unicode = UnicodeScalar(scalar), TerminalCustomGlyphs.isPUA(unicode) else { continue }
            mapped += 1
            if !ranges.contains(where: { $0.contains(scalar) }) { outside.append(String(scalar, radix: 16)) }
        }
        XCTAssertGreaterThan(mapped, 10000)
        XCTAssertEqual(outside.prefix(20), [], "private-use code points of the font the page's unicode-range leaves out")
        for range in ranges {
            for scalar in [range.lowerBound, range.upperBound] {
                XCTAssertTrue(UnicodeScalar(scalar).map(TerminalCustomGlyphs.isPUA) ?? false, "U+\(String(scalar, radix: 16)) is not private use")
            }
        }

        // The app's own web server serves the same font and license.
        let served = try XCTUnwrap(FeishuWebTerminalAssets.asset(named: FeishuWebTerminalAssets.symbolsFontFilename, preferGzip: true))
        XCTAssertEqual(served.descriptor.contentType, "font/ttf")
        XCTAssertTrue(served.body == font)
        XCTAssertEqual(FeishuWebTerminalAssets.asset(named: FeishuWebTerminalAssets.symbolsFontLicenseFilename, preferGzip: true)?.body, appLicense)
    }
}
