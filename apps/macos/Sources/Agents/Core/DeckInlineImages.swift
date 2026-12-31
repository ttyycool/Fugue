import AppKit
import Foundation
import ImageIO

/// An image Deck shows: a file on this Mac, a web address, or an image pasted into the
/// composer and kept in memory (`DeckPastedImages`, by id).
public enum DeckImageSource: Hashable, Sendable {
    case file(String)
    case web(URL)
    case pasted(String)
    /// An image a prompt in the conversation carried, by content hash (`DeckTurnImages`).
    case turn(String)

    public var displayName: String {
        switch self {
        case .file(let path): return (path as NSString).lastPathComponent
        case .web(let url): return url.lastPathComponent.isEmpty ? (url.host ?? url.absoluteString) : url.lastPathComponent
        case .pasted: return "粘贴的图片"
        case .turn: return "消息中的图片"
        }
    }

    /// Whether the side panel's Preview tab can show it (a file or a web address; images held
    /// in memory or in an agent's log cannot).
    public var opensInPreview: Bool {
        switch self {
        case .file, .web: return true
        case .pasted, .turn: return false
        }
    }

    /// The link a click on a shown image opens (`DeckStore.openLinkInPreview` enlarges it).
    public var lightboxURL: URL? {
        var comps = URLComponents()
        comps.scheme = DeckInlineImages.lightboxScheme
        switch self {
        case .file(let path): comps.queryItems = [URLQueryItem(name: "path", value: path)]
        case .web(let url): comps.queryItems = [URLQueryItem(name: "url", value: url.absoluteString)]
        case .pasted(let id): comps.queryItems = [URLQueryItem(name: "pasted", value: id)]
        case .turn(let hash): comps.queryItems = [URLQueryItem(name: "turn", value: hash)]
        }
        return comps.url
    }

    /// The link 复制图片 in a shown image's menu opens (`DeckStore.copyImage`): as with
    /// `lightboxURL`, wherever the image is shown, its links reach the store.
    public var copyURL: URL? {
        guard let lightboxURL, var comps = URLComponents(url: lightboxURL, resolvingAgainstBaseURL: false) else { return nil }
        comps.scheme = DeckInlineImages.copyScheme
        return comps.url
    }

    public init?(copyURL url: URL) {
        guard url.scheme?.lowercased() == DeckInlineImages.copyScheme,
              var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        comps.scheme = DeckInlineImages.lightboxScheme
        guard let lightboxURL = comps.url else { return nil }
        self.init(lightboxURL: lightboxURL)
    }

    public init?(lightboxURL url: URL) {
        guard url.scheme?.lowercased() == DeckInlineImages.lightboxScheme,
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        if let path = items.first(where: { $0.name == "path" })?.value, !path.isEmpty {
            self = .file(path)
        } else if let raw = items.first(where: { $0.name == "url" })?.value, let web = URL(string: raw) {
            self = .web(web)
        } else if let id = items.first(where: { $0.name == "pasted" })?.value, !id.isEmpty {
            self = .pasted(id)
        } else if let hash = items.first(where: { $0.name == "turn" })?.value, !hash.isEmpty {
            self = .turn(hash)
        } else {
            return nil
        }
    }
}

/// The image shown enlarged over the window.
public struct DeckLightboxItem: Identifiable, Equatable {
    public let id = UUID()
    public let source: DeckImageSource
}

/// Images a message names, shown under the paragraph that names them (the terminal shows
/// images programs send it; Deck shows what replies point at):
/// - Markdown images and links whose target is an image (`![x](shot.png)`, `[x](/tmp/a.png)`);
/// - `code` spans naming an image file (`docs/shot.png`), relative to the conversation's folder;
/// - `@path` / `@"path"` mentions, as the composer sends attachments;
/// - absolute or `~/` paths and http(s) addresses ending in an image extension, written out.
/// Files must exist on this Mac (a remote host's files are not shown) and be at most 64 MB.
public enum DeckInlineImages {
    public static let lightboxScheme = "deck-image"
    public static let copyScheme = "deck-image-copy"

    /// Image kinds Deck shows (and the composer attaches as images): what ImageIO decodes, as
    /// the terminal does for inline images (PNG, JPEG, GIF, WebP, HEIC, BMP) plus TIFF.
    public static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "bmp", "tif", "tiff"]

    /// Larger files are not shown (the terminal's bound for an inline image is the same).
    public static let maxImageBytes: UInt64 = 64 * 1024 * 1024

    public static func isImagePath(_ path: String) -> Bool {
        imageExtensions.contains((path as NSString).pathExtension.lowercased())
    }

    /// At most this many images under one block of text.
    public static let maxPerBlock = 6

    /// What a text names, before it is looked up: cached, the same text is drawn many times.
    public enum Candidate: Hashable, Sendable {
        /// Absolute (`~` expanded) or relative to the conversation's folder.
        case path(String)
        case web(URL)
    }

    private static let candidateCache = DeckRenderCache<[Candidate]>(countLimit: 4000, costLimit: 8 * 1024 * 1024)

    private static let extPattern = "(?:png|jpe?g|gif|webp|heic|heif|bmp|tiff?)"
    private static let markdownLink = try! NSRegularExpression(pattern: #"(!?)\[[^\]\n]*\]\(\s*(<[^>\n]+>|[^)\s]+)(?:\s+"[^"\n]*")?\s*\)"#)
    private static let codeSpan = try! NSRegularExpression(pattern: #"`([^`\n]+)`"#)
    /// `@path` and `@"path with spaces"` at the start of a word, as the composer sends files.
    private static let mention = try! NSRegularExpression(pattern: #"(?<!\S)@(?:"([^"\n]+)"|(\S+))"#)
    private static let barePath = try! NSRegularExpression(
        pattern: #"(?<![\w/.~@])((?:~/|/)[^\s`'"()<>\[\]，。；：！？（）、]+?\."# + extPattern + #")(?![\w/])"#,
        options: [.caseInsensitive])
    private static let bareURL = try! NSRegularExpression(
        pattern: #"https?://[^\s`'"()<>\[\]，。；：！？（）、]+?\."# + extPattern + #"(?:\?[^\s`'"()<>\[\]，。；：！？（）、]*)?(?![\w/])"#,
        options: [.caseInsensitive])

    /// Cheap test before any parsing: most text names no image.
    static func mayNameImage(_ text: String) -> Bool {
        guard text.contains(".") else { return false }
        let lower = text.lowercased()
        for ext in [".png", ".jpg", ".jpeg", ".gif", ".webp", ".heic", ".heif", ".bmp", ".tif"] where lower.contains(ext) {
            return true
        }
        return text.contains("![")
    }

    public static func candidates(in text: String) -> [Candidate] {
        guard mayNameImage(text) else { return [] }
        if let cached = candidateCache.value(for: text) { return cached }
        let found = parseCandidates(text)
        candidateCache.set(found, for: text, cost: text.utf8.count + 64)
        return found
    }

    static func parseCandidates(_ text: String) -> [Candidate] {
        // Each with where it is written: shown in the order the text names them.
        var found: [(location: Int, candidate: Candidate)] = []
        func add(_ candidate: Candidate?, at location: Int) {
            guard let candidate, !found.contains(where: { $0.candidate == candidate }) else { return }
            found.append((location, candidate))
        }
        let ns = text as NSString
        let full = NSRange(location: 0, length: ns.length)
        // Spans already read (links, code), so a bare path inside them is not read twice.
        var taken: [NSRange] = []
        func isTaken(_ range: NSRange) -> Bool { taken.contains { NSIntersectionRange($0, range).length > 0 } }

        for match in markdownLink.matches(in: text, range: full) {
            taken.append(match.range)
            let isImage = ns.substring(with: match.range(at: 1)) == "!"
            var target = ns.substring(with: match.range(at: 2))
            if target.hasPrefix("<") && target.hasSuffix(">") { target = String(target.dropFirst().dropLast()) }
            add(candidate(target, markdownImage: isImage), at: match.range.location)
        }
        for match in codeSpan.matches(in: text, range: full) where !isTaken(match.range) {
            taken.append(match.range)
            let inner = ns.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespaces)
            let wholePath = (inner.hasPrefix("/") || inner.hasPrefix("~/")) && isImagePath(inner)
            if inner.contains(where: { $0.isWhitespace }) && !wholePath {
                // A command (`open /tmp/a.png`): its paths, if any.
                for word in inner.split(whereSeparator: { $0.isWhitespace }) {
                    let w = String(word)
                    if w.hasPrefix("/") || w.hasPrefix("~/") || w.hasPrefix("http") {
                        add(candidate(w, markdownImage: false), at: match.range.location)
                    }
                }
            } else {
                add(candidate(inner, markdownImage: false), at: match.range.location)
            }
        }
        for match in mention.matches(in: text, range: full) where !isTaken(match.range) {
            taken.append(match.range)
            let group = match.range(at: 1).location != NSNotFound ? 1 : 2
            add(candidate(ns.substring(with: match.range(at: group)), markdownImage: false), at: match.range.location)
        }
        for regex in [bareURL, barePath] {
            for match in regex.matches(in: text, range: full) where !isTaken(match.range) {
                taken.append(match.range)
                add(candidate(ns.substring(with: match.range), markdownImage: false), at: match.range.location)
            }
        }
        return found.sorted { $0.location < $1.location }.prefix(maxPerBlock).map(\.candidate)
    }

    /// `raw` as an image to show: a web address (any for Markdown image syntax, otherwise one
    /// ending in an image extension) or a path to an image file.
    static func candidate(_ raw: String, markdownImage: Bool) -> Candidate? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 1024 else { return nil }
        let lower = text.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            guard let url = URL(string: text), url.host != nil else { return nil }
            guard markdownImage || isImagePath(url.path) else { return nil }
            return .web(url)
        }
        if lower.hasPrefix("data:") || text.contains("://") && !lower.hasPrefix("file://") { return nil }
        var path = DeckPreviewTarget.parse(text).path
        path = path.removingPercentEncoding ?? path
        guard isImagePath(path) else { return nil }
        return .path((path as NSString).expandingTildeInPath)
    }

    /// The images to show for `text` in a conversation in `cwd`: files that exist on this Mac
    /// (`isLocal` false: the conversation's files are on another host, only web images show).
    public static func sources(in text: String, cwd: String, isLocal: Bool) -> [DeckImageSource] {
        let found = candidates(in: text)
        guard !found.isEmpty else { return [] }
        var out: [DeckImageSource] = []
        for candidate in found {
            switch candidate {
            case .web(let url):
                out.append(.web(url))
            case .path(let path):
                guard isLocal else { continue }
                let absolute: String
                if path.hasPrefix("/") {
                    absolute = (path as NSString).standardizingPath
                } else {
                    guard !cwd.isEmpty else { continue }
                    let relative = path.hasPrefix("./") ? String(path.dropFirst(2)) : path
                    absolute = ((cwd as NSString).appendingPathComponent(relative) as NSString).standardizingPath
                }
                guard DeckImageInfo.isShowableFile(absolute), !out.contains(.file(absolute)) else { continue }
                out.append(.file(absolute))
            }
        }
        return out
    }
}

/// The size an image file shows at, read from its header only (no decoding): pixels, and
/// points at its resolution, 72 dpi unless it says otherwise, as the terminal sizes iTerm2
/// images (a 144 dpi Retina screenshot shows at its real size).
public struct DeckImageInfo: Equatable, Sendable {
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let pointSize: CGSize

    private static let cache = DeckRenderCache<DeckImageInfo?>(countLimit: 2000, costLimit: 1024 * 1024)

    /// A regular file of at most 64 MB with an image extension.
    public static func isShowableFile(_ path: String) -> Bool {
        guard DeckInlineImages.isImagePath(path),
              let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              (attrs[.type] as? FileAttributeType) == .typeRegular,
              let size = (attrs[.size] as? NSNumber)?.uint64Value else { return false }
        return size > 0 && size <= DeckInlineImages.maxImageBytes
    }

    /// Nil when the file is not an image ImageIO can read.
    public static func read(path: String) -> DeckImageInfo? {
        let attrs = try? FileManager.default.attributesOfItem(atPath: path)
        let stamp = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let key = "\(path)|\(stamp)"
        if let cached = cache.value(for: key) { return cached }
        let info = readUncached(url: URL(fileURLWithPath: path))
        cache.set(info, for: key, cost: 64)
        return info
    }

    static func readUncached(url: URL) -> DeckImageInfo? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options) else { return nil }
        return info(from: source)
    }

    static func info(from source: CGImageSource) -> DeckImageInfo? {
        guard CGImageSourceGetCount(source) > 0,
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, [kCGImageSourceShouldCache: false] as CFDictionary) as? [CFString: Any],
              var width = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              var height = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0 else { return nil }
        // EXIF orientations 5-8 turn the image a quarter.
        if let orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue, orientation >= 5 {
            swap(&width, &height)
        }
        let dpi = (props[kCGImagePropertyDPIWidth] as? NSNumber)?.doubleValue ?? 72
        let scale = dpi > 0 ? 72 / dpi : 1
        return DeckImageInfo(pixelWidth: width, pixelHeight: height,
                             pointSize: CGSize(width: Double(width) * scale, height: Double(height) * scale))
    }

    /// The size to show `natural` at within `maxSize`: scaled down to fit, never up.
    public static func fitted(_ natural: CGSize, in maxSize: CGSize) -> CGSize {
        guard natural.width > 0, natural.height > 0 else { return maxSize }
        let scale = min(1, maxSize.width / natural.width, maxSize.height / natural.height)
        return CGSize(width: (natural.width * scale).rounded(), height: (natural.height * scale).rounded())
    }
}

/// Decodes images off the main thread, at the size they show at, and keeps the results.
public final class DeckImageLoader: @unchecked Sendable {
    public static let shared = DeckImageLoader()

    /// The web images Deck fetches are this size at most.
    static let maxWebBytes = 20 * 1024 * 1024
    /// Larger images are shown from a smaller decode (the terminal stops at 400 megapixels).
    static let maxDecodedPixels = 400_000_000

    private let cache = NSCache<NSString, NSImage>()
    /// The latest decode of each prompt image, at whatever size: what a row shows at once when
    /// it is built again (scrolled back into view, or the agent's copy of an image Deck sent
    /// replacing the prompt's bubble), before its own decode arrives.
    /// Not an NSCache: the system empties those under memory pressure, and a bubble then blinked
    /// at the handover; this one only lets the oldest go past its bound.
    private let turnLatest = DeckImageLRU(costLimit: 64 * 1024 * 1024)
    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        return URLSession(configuration: config)
    }()

    init() {
        cache.totalCostLimit = 256 * 1024 * 1024
    }

    /// The image as already decoded, without waiting: for `maxPixel` exactly, or for a prompt
    /// image any decode of it (or of the image it stands in for). Nil when nothing is decoded yet.
    public func cachedImage(_ source: DeckImageSource, maxPixel: Int) -> NSImage? {
        if let exact = cache.object(forKey: "\(source)|\(maxPixel)" as NSString) { return exact }
        guard case .turn(let hash) = source else { return nil }
        if let latest = turnLatest.image(for: hash) { return latest }
        if let standIn = DeckTurnImages.shared.standIn(for: hash) {
            return turnLatest.image(for: standIn)
        }
        return nil
    }

    /// The image, decoded with its longer side at most `maxPixel` pixels; nil when it cannot be
    /// read or is too large.
    public func image(_ source: DeckImageSource, maxPixel: Int) async -> NSImage? {
        let key = "\(source)|\(maxPixel)" as NSString
        if let cached = cache.object(forKey: key) { return cached }
        let decoded: CGImage?
        switch source {
        case .file(let path):
            decoded = await Task.detached(priority: .userInitiated) {
                guard DeckImageInfo.isShowableFile(path),
                      let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) else { return nil }
                return Self.decode(src, maxPixel: maxPixel)
            }.value
        case .web(let url):
            guard let data = await fetch(url) else { return nil }
            decoded = await Task.detached(priority: .userInitiated) {
                guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
                return Self.decode(src, maxPixel: maxPixel)
            }.value
        case .pasted(let id):
            // Not cached: the bytes are in memory already, and go when the chip does.
            guard let data = DeckPastedImages.shared.png(for: id) else { return nil }
            let cg = await Task.detached(priority: .userInitiated) {
                guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil as CGImage? }
                return Self.decode(src, maxPixel: maxPixel)
            }.value
            return cg.map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
        case .turn(let hash):
            guard let data = await DeckTurnImages.shared.data(for: hash) else { return nil }
            decoded = await Task.detached(priority: .userInitiated) {
                guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
                return Self.decode(src, maxPixel: maxPixel)
            }.value
        }
        guard let decoded else { return nil }
        let image = NSImage(cgImage: decoded, size: NSSize(width: decoded.width, height: decoded.height))
        cache.setObject(image, forKey: key, cost: decoded.width * decoded.height * 4)
        if case .turn(let hash) = source {
            turnLatest.set(image, for: hash, cost: decoded.width * decoded.height * 4)
        }
        return image
    }

    /// The image's own bytes, as they are in its file, on the web or in the agent's log; nil when
    /// they cannot be read.
    public func originalData(_ source: DeckImageSource) async -> Data? {
        switch source {
        case .file(let path):
            return await Task.detached(priority: .userInitiated) {
                guard DeckImageInfo.isShowableFile(path) else { return nil }
                return try? Data(contentsOf: URL(fileURLWithPath: path))
            }.value
        case .web(let url): return await fetch(url)
        case .pasted(let id): return DeckPastedImages.shared.png(for: id)
        case .turn(let hash): return await DeckTurnImages.shared.data(for: hash)
        }
    }

    /// The header of a web image already fetched, for its size.
    public func webInfo(_ url: URL) async -> DeckImageInfo? {
        guard let data = await fetch(url), let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return DeckImageInfo.info(from: src)
    }

    private func fetch(_ url: URL) async -> Data? {
        guard let (data, response) = try? await session.data(from: url),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              data.count <= Self.maxWebBytes else { return nil }
        return data
    }

    static func decode(_ source: CGImageSource, maxPixel: Int) -> CGImage? {
        guard let info = DeckImageInfo.info(from: source) else { return nil }
        let pixels = info.pixelWidth * info.pixelHeight
        guard pixels <= maxDecodedPixels else { return nil }
        let longest = max(info.pixelWidth, info.pixelHeight)
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: min(longest, maxPixel),
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

/// Decoded images by key, the least recently used going first past `costLimit` bytes.
final class DeckImageLRU: @unchecked Sendable {
    private let lock = NSLock()
    private let costLimit: Int
    private var entries: [String: (image: NSImage, cost: Int)] = [:]
    private var order: [String] = []
    private var total = 0

    init(costLimit: Int) {
        self.costLimit = costLimit
    }

    func image(for key: String) -> NSImage? {
        lock.withLock { entries[key]?.image }
    }

    func set(_ image: NSImage, for key: String, cost: Int) {
        lock.withLock {
            if let old = entries[key] {
                total -= old.cost
                order.removeAll { $0 == key }
            }
            entries[key] = (image, cost)
            order.append(key)
            total += cost
            while total > costLimit, order.count > 1 {
                let oldest = order.removeFirst()
                total -= entries.removeValue(forKey: oldest)?.cost ?? 0
            }
        }
    }
}
