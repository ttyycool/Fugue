import Compression
import CryptoKit
import Foundation
import os

/// Bundled offline static assets for the Feishu Web Terminal (xterm.js + addons + pre-gzipped HTML template).
/// Stored pre-compressed (`.gz`) inside `WebTerminalAssets/` so LAN and intranet clients load
/// immediately without reaching external CDNs, while minimizing app bundle size.
enum FeishuWebTerminalAssets {
    struct Descriptor: Sendable {
        let filename: String
        let contentType: String
        let integrity: String
        let etag: String
        /// The xterm assets never change at their URL; the palette does with every edit.
        var cacheControl = "public, max-age=31536000, immutable"
    }

    /// The command palette the page loads on first use (`clients/fugue-web/palette.js`, built by
    /// `scripts/build-web-shell.sh`). It changes with every edit, so its integrity and ETag are
    /// computed once from the bundled bytes, and browsers revalidate it on every use.
    static let paletteFilename = "fugue-palette.js"
    /// The activity sounds the page plays (`scripts/web-sounds.py`), hashed like the palette.
    static let soundsFilename = "fugue-sounds.bin"

    static let descriptors: [String: Descriptor] = {
        let list: [Descriptor] = [
            Descriptor(
                filename: "xterm.min.css",
                contentType: "text/css; charset=utf-8",
                integrity: "sha384-tStR1zLfWgsiXCF3IgfB3lBa8KmBe/lG287CL9WCeKgQYcp1bjb4/+mwN6oti4Co",
                etag: "\"xterm-css-5.5.0\""
            ),
            Descriptor(
                filename: "xterm.min.js",
                contentType: "application/javascript; charset=utf-8",
                integrity: "sha384-J4qzUjBl1FxyLsl/kQPQIOeINsmp17OHYXDOMpMxlKX53ZfYsL+aWHpgArvOuof9",
                etag: "\"xterm-js-5.5.0\""
            ),
            Descriptor(
                filename: "addon-fit.min.js",
                contentType: "application/javascript; charset=utf-8",
                integrity: "sha384-XGqKrV8Jrukp1NITJbOEHwg01tNkuXr6uB6YEj69ebpYU3v7FvoGgEg23C1Gcehk",
                etag: "\"xterm-fit-0.10.0\""
            ),
            Descriptor(
                filename: "addon-web-links.min.js",
                contentType: "application/javascript; charset=utf-8",
                integrity: "sha384-S1biLeI8L/bFduIVvCxbn/l4EtaG4nTqQjGF7qCYTbsGXGFe8KgIKXtw4+UWxprv",
                etag: "\"xterm-weblinks-0.11.0\""
            ),
            Descriptor(
                filename: "addon-unicode11.min.js",
                contentType: "application/javascript; charset=utf-8",
                integrity: "sha384-ehPNtYMGsNR0D1D+wbENM9EGGpCtHqf7ZRGzp/jbVfiutFchCdDErbpnwTF2KlOT",
                etag: "\"xterm-unicode11-0.8.0\""
            ),
            Descriptor(
                filename: "addon-webgl.min.js",
                contentType: "application/javascript; charset=utf-8",
                integrity: "sha384-suTk5GfzCaPxAJRzhqzQQvM81UskMll+stLgqXpay997ORTnMRm1IAJi143VfhXU",
                etag: "\"xterm-webgl-0.18.0\""
            ),
            Descriptor(
                filename: "addon-canvas.min.js",
                contentType: "application/javascript; charset=utf-8",
                integrity: "sha384-IveLZq8irhA8lKtR5dcxuwFbTZ7/BS8WipvgpGYiNzsIJ9aEwIFfEApSl8lzLE82",
                etag: "\"xterm-canvas-0.7.0\""
            ),
            // Loaded by the page on its first ⌘F.
            Descriptor(
                filename: "addon-search.min.js",
                contentType: "application/javascript; charset=utf-8",
                integrity: "sha384-86LmRYuuZvNbzjJ7gcFKXZcXi8YHqiuLVAz9ichptrEx0IfWHcH7XRjQWA7K1Q5c",
                etag: "\"xterm-search-0.15.0\""
            ),
        ] + [paletteDescriptor(), hashedDescriptor(soundsFilename, contentType: "application/octet-stream", tag: "sounds")].compactMap { $0 }
        return Dictionary(uniqueKeysWithValues: list.map { ($0.filename, $0) })
    }()

    private static func paletteDescriptor() -> Descriptor? {
        hashedDescriptor(paletteFilename, contentType: "application/javascript; charset=utf-8", tag: "palette")
    }

    private static func hashedDescriptor(_ filename: String, contentType: String, tag: String) -> Descriptor? {
        guard let url = FugueResources.bundle?.url(
            forResource: filename,
            withExtension: "gz",
            subdirectory: "WebTerminalAssets"
        ), let gz = try? Data(contentsOf: url), let plain = gunzip(gz) else {
            return nil
        }
        let integrity = "sha384-" + Data(SHA384.hash(data: plain)).base64EncodedString()
        let sha256 = SHA256.hash(data: plain).map { String(format: "%02x", $0) }.joined()
        return Descriptor(
            filename: filename,
            contentType: contentType,
            integrity: integrity,
            etag: "\"\(tag)-\(sha256.prefix(16))\"",
            cacheControl: "no-cache"
        )
    }

    private static let cache = OSAllocatedUnfairLock(initialState: [String: Data]())
    private static let plainCache = OSAllocatedUnfairLock(initialState: [String: Data]())
    private static let programIconCache = OSAllocatedUnfairLock(initialState: [String: Data]())
    private static let templateCache = OSAllocatedUnfairLock<String?>(initialState: nil)

    /// Loads `WebTerminalAssets/index.html.gz` once, decompresses it in memory, and caches the
    /// resulting template string across all subsequent HTTP requests.
    static func templateHTML() -> String? {
        if let cached = templateCache.withLock({ $0 }) {
            return cached
        }
        let loaded: String?
        if let gzURL = FugueResources.bundle?.url(
            forResource: "index.html",
            withExtension: "gz",
            subdirectory: "WebTerminalAssets"
        ),
        let gzData = try? Data(contentsOf: gzURL),
        let decoded = gunzip(gzData),
        let html = String(data: decoded, encoding: .utf8) {
            loaded = html
        } else if let plainURL = FugueResources.bundle?.url(
            forResource: "index",
            withExtension: "html",
            subdirectory: "WebTerminalAssets"
        ),
        let html = try? String(contentsOf: plainURL, encoding: .utf8) {
            loaded = html
        } else {
            loaded = nil
        }
        guard let loaded else { return nil }
        return templateCache.withLock { store in
            if let existing = store { return existing }
            store = loaded
            return loaded
        }
    }

    /// The app's Symbols Nerd Font, which the page's `@font-face` names for the terminal's icons
    /// (Nerd Font private-use glyphs), and its license. fugue-server embeds the same font
    /// (`web_terminal_fonts.rs`, checked by WebShellServerAssetsTests).
    static let symbolsFontFilename = "symbols-nerd-font.ttf"
    static let symbolsFontLicenseFilename = "symbols-nerd-font-LICENSE"

    /// The bundled font (`SymbolFonts/SymbolsNerdFont-Regular.ttf.lzfse`) as a TTF, with its ETag.
    static let symbolsFont: (data: Data, etag: String)? = {
        guard let url = TerminalCustomGlyphs.bundledSymbolsFontURL(), let raw = try? Data(contentsOf: url),
              let data = url.pathExtension == "lzfse" ? CompressedResource.decompressLZFSE(raw) : raw else { return nil }
        let sha256 = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return (data, "\"symbols-nf-\(sha256.prefix(16))\"")
    }()

    private static func symbolsFontAsset(named filename: String) -> (descriptor: Descriptor, body: Data, isGzipped: Bool)? {
        if filename == symbolsFontFilename, let font = symbolsFont {
            return (Descriptor(filename: filename, contentType: "font/ttf", integrity: "", etag: font.etag), font.data, false)
        }
        if filename == symbolsFontLicenseFilename,
           let url = FugueResources.bundle?.url(forResource: "SymbolsNerdFont-LICENSE", withExtension: nil, subdirectory: "SymbolFonts"),
           let license = try? Data(contentsOf: url) {
            return (Descriptor(filename: filename, contentType: "text/plain; charset=utf-8", integrity: "", etag: "\"symbols-nf-license\""), license, false)
        }
        return nil
    }

    static func asset(named filename: String, preferGzip: Bool) -> (descriptor: Descriptor, body: Data, isGzipped: Bool)? {
        if let font = symbolsFontAsset(named: filename) {
            return font
        }
        if let descriptor = descriptors[filename] {
            guard let gz = gzippedData(for: filename) else { return nil }
            if preferGzip {
                return (descriptor, gz, true)
            }
            if let plain = uncompressedData(for: filename, gzipped: gz) {
                return (descriptor, plain, false)
            }
            return (descriptor, gz, true)
        }
        return programIconAsset(named: filename)
    }

    /// Serves Retina PNG program icon tiles (`icon-<glyphID>-<d|l>.png`) directly from
    /// `ProgramIconCatalog` so the Web Terminal sidebar matches Fugue's native macOS tiles.
    private static func programIconAsset(named filename: String) -> (descriptor: Descriptor, body: Data, isGzipped: Bool)? {
        // The pane header's glyph (`hdr-<glyphID>.svg`, a mask the page tints): fugue-server sends
        // an SVG; this server the same pixels as a PNG, which a mask takes alike.
        if filename.hasPrefix("hdr-"), filename.hasSuffix(".svg") {
            let glyphID = String(filename.dropFirst("hdr-".count).dropLast(".svg".count))
            guard !glyphID.isEmpty, glyphID.allSatisfy({ $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "_" || $0 == "-") }) else { return nil }
            let id = ProgramIconCatalog.definition(id: glyphID) != nil ? glyphID : "terminal"
            let cacheKey = "hdr-" + id
            let cached = programIconCache.withLock { $0[cacheKey] }
            guard let png = cached ?? ProgramIconCatalog.headerPNG(id: id) else { return nil }
            if cached == nil { programIconCache.withLock { $0[cacheKey] = png } }
            return (Descriptor(filename: filename, contentType: "image/png", integrity: "", etag: "\"\(cacheKey)-v1\""), png, false)
        }
        guard filename.hasPrefix("icon-"), filename.hasSuffix(".png") else { return nil }
        let stem = filename.dropFirst("icon-".count).dropLast(".png".count)
        guard stem.count >= 3 else { return nil }
        let dark: Bool
        let glyphID: String
        if stem.hasSuffix("-d") {
            dark = true
            glyphID = String(stem.dropLast(2))
        } else if stem.hasSuffix("-l") {
            dark = false
            glyphID = String(stem.dropLast(2))
        } else {
            return nil
        }
        guard !glyphID.isEmpty,
              glyphID.allSatisfy({ $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "_" || $0 == "-") }),
              ProgramIconCatalog.definition(id: glyphID) != nil else {
            return nil
        }
        let cacheKey = "\(glyphID)-\(dark ? "d" : "l")"
        let pngData: Data
        if let cached = programIconCache.withLock({ $0[cacheKey] }) {
            pngData = cached
        } else {
            guard let rendered = ProgramIconCatalog.tilePNG(id: glyphID, side: 20, scale: 2, dark: dark) else {
                return nil
            }
            pngData = programIconCache.withLock { store in
                if let existing = store[cacheKey] { return existing }
                store[cacheKey] = rendered
                return rendered
            }
        }
        let descriptor = Descriptor(
            filename: filename,
            contentType: "image/png",
            integrity: "",
            etag: "\"icon-\(cacheKey)-v1\""
        )
        return (descriptor, pngData, false)
    }

    private static func gzippedData(for filename: String) -> Data? {
        if let cached = cache.withLock({ $0[filename] }) {
            return cached
        }
        guard let url = FugueResources.bundle?.url(
            forResource: filename,
            withExtension: "gz",
            subdirectory: "WebTerminalAssets"
        ), let data = try? Data(contentsOf: url) else {
            return nil
        }
        return cache.withLock { store in
            if let existing = store[filename] { return existing }
            store[filename] = data
            return data
        }
    }

    private static func uncompressedData(for filename: String, gzipped: Data) -> Data? {
        if let cached = plainCache.withLock({ $0[filename] }) {
            return cached
        }
        guard let decoded = gunzip(gzipped) else { return nil }
        return plainCache.withLock { store in
            if let existing = store[filename] { return existing }
            store[filename] = decoded
            return decoded
        }
    }

    /// Minimal RFC 1952 gzip decoder backed by Apple's `Compression` framework (raw deflate).
    static func gunzip(_ data: Data) -> Data? {
        let bytes = [UInt8](data)
        guard bytes.count >= 18, bytes[0] == 0x1F, bytes[1] == 0x8B, bytes[2] == 0x08 else {
            return nil
        }
        let flags = bytes[3]
        var offset = 10
        if (flags & 0x04) != 0 { // FEXTRA
            guard offset + 2 <= bytes.count else { return nil }
            let xlen = Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8)
            offset += 2 + xlen
        }
        if (flags & 0x08) != 0 { // FNAME
            while offset < bytes.count && bytes[offset] != 0 { offset += 1 }
            offset += 1
        }
        if (flags & 0x10) != 0 { // FCOMMENT
            while offset < bytes.count && bytes[offset] != 0 { offset += 1 }
            offset += 1
        }
        if (flags & 0x02) != 0 { // FHCRC
            offset += 2
        }
        let payloadEnd = bytes.count - 8
        guard offset < payloadEnd else { return nil }

        // Last 4 bytes store original size mod 2^32 (little-endian); cap at 16 MiB for safety.
        let isize = Int(bytes[bytes.count - 4])
            | (Int(bytes[bytes.count - 3]) << 8)
            | (Int(bytes[bytes.count - 2]) << 16)
            | (Int(bytes[bytes.count - 1]) << 24)
        let capacity = max(min(isize > 0 ? isize + 64 : bytes.count * 8, 16 * 1024 * 1024), 4096)
        var destination = [UInt8](repeating: 0, count: capacity)

        let decodedSize: Int = bytes.withUnsafeBufferPointer { srcBuf in
            guard let srcBase = srcBuf.baseAddress else { return 0 }
            return destination.withUnsafeMutableBufferPointer { dstBuf in
                guard let dstBase = dstBuf.baseAddress else { return 0 }
                return compression_decode_buffer(
                    dstBase,
                    dstBuf.count,
                    srcBase.advanced(by: offset),
                    payloadEnd - offset,
                    nil,
                    COMPRESSION_ZLIB
                )
            }
        }
        guard decodedSize > 0 else { return nil }
        return Data(destination.prefix(decodedSize))
    }
}
