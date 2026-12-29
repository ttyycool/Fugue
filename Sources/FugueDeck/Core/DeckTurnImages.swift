import CryptoKit
import Foundation
import ImageIO

/// An image the user's prompt carried (pasted into the agent's terminal or Deck's composer), as
/// the conversation's model keeps it: its content hash and size only. The bytes stay where they
/// are (the agent's log, a file, a remote host, Deck's memory for a prompt it just sent) and are
/// read through `DeckTurnImages` when the image is drawn, so a transcript stays small and cheap
/// to compare however many screenshots it holds.
public struct DeckTurnImage: Codable, Equatable, Hashable, Sendable, Identifiable {
    /// The first 16 hex digits of the SHA-256 of the image's bytes.
    public var hash: String
    public var mediaType: String
    /// Pixels; 0 when not known (the row then shows a fixed-size placeholder).
    public var width: Int
    public var height: Int
    /// The image's size in bytes, 0 when not known.
    public var bytes: Int

    public var id: String { hash }

    private enum CodingKeys: String, CodingKey {
        case hash
        case mediaType = "media_type"
        case width, height, bytes
    }

    public init(hash: String, mediaType: String, width: Int, height: Int, bytes: Int) {
        self.hash = hash
        self.mediaType = mediaType
        self.width = width
        self.height = height
        self.bytes = bytes
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hash = try c.decode(String.self, forKey: .hash)
        mediaType = try c.decodeIfPresent(String.self, forKey: .mediaType) ?? "image/png"
        width = try c.decodeIfPresent(Int.self, forKey: .width) ?? 0
        height = try c.decodeIfPresent(Int.self, forKey: .height) ?? 0
        bytes = try c.decodeIfPresent(Int.self, forKey: .bytes) ?? 0
    }

    public var pixelSize: CGSize? {
        width > 0 && height > 0 ? CGSize(width: width, height: height) : nil
    }
}

/// Where the bytes of the conversation's prompt images are, by content hash, and the reads that
/// find them. Every lookup is remembered: a transcript read again (each time the agent writes to
/// its log) names the same images and costs a dictionary lookup, not a decode.
///
/// Nothing is written to disk. Images Deck itself sent are kept in memory (bounded) until Deck
/// quits; the agent's log keeps its own copy.
public final class DeckTurnImages: @unchecked Sendable {
    public static let shared = DeckTurnImages()

    enum Location {
        /// Base64 text at `offset` in an agent's log (Claude Code's `image` blocks, Codex's data
        /// URLs), `length` bytes long.
        case logRange(path: String, offset: Int, length: Int)
        case memory(Data)
        case file(String)
        /// The `part`th image of a message in a Cursor chat's `store.db` (blob `blobID`).
        case cursorStore(path: String, blobID: String, part: Int)
        /// Fetched from the host that runs the agent (`block.turn_image`).
        case remote(@Sendable (String) async throws -> Data)
    }

    /// The marker the log reader leaves in place of a long base64 payload it cut out of a line:
    /// where the payload is in the file, so the image can be read when it is shown.
    public enum LogMarker {
        static let prefix = "@deck-image:"

        public static func make(offset: Int, length: Int) -> String { "\(prefix)\(offset):\(length)" }

        public static func parse(_ text: String) -> (offset: Int, length: Int)? {
            guard text.hasPrefix(prefix) else { return nil }
            let parts = text.dropFirst(prefix.count).split(separator: ":")
            guard parts.count == 2, let offset = Int(parts[0]), let length = Int(parts[1]), offset >= 0, length > 0 else { return nil }
            return (offset, length)
        }
    }

    /// At most this much image data is kept in memory (sent images, small inline ones, data URLs
    /// an App-Server sent); the oldest go first.
    static let memoryLimit = 128 * 1024 * 1024
    /// Lookups remembered per kind before the oldest half is dropped.
    static let lookupLimit = 4000
    /// Larger images are not read (the terminal's bound for an inline image).
    static let maxImageBytes = 64 * 1024 * 1024

    private let lock = NSLock()
    private var locations: [String: Location] = [:]
    private var metas: [String: DeckTurnImage] = [:]
    /// Lookups by where the image was found: `path|offset|length`, a data URL's fingerprint, a file's identity.
    private var lookups: [String: DeckTurnImage] = [:]
    private var lookupOrder: [String] = []
    private var memoryOrder: [String] = []
    private var memoryBytes = 0
    /// Temporary files Deck wrote for a prompt's pasted images (an App-Server `localImage`),
    /// by path: the server names them in the thread after they are deleted.
    private var sentFiles: [String: String] = [:]
    /// An image whose decoded pixels can be shown while this one is still decoding: the image
    /// Deck sent, for the agent's own copy of it that replaced the prompt's bubble.
    private var standIns: [String: String] = [:]

    /// How many images were decoded to learn their hash and size (tests: a transcript read
    /// again must not add to it).
    public private(set) var decodeCount = 0

    public init() {}

    // MARK: Finding images

    /// The image whose base64 text is at `offset` in the log at `path`.
    public func image(inLog path: String, offset: Int, length: Int, mediaType: String? = nil) -> DeckTurnImage? {
        let key = "log|\(path)|\(offset)|\(length)"
        if let found = lookup(key) { return found }
        guard length > 0, length <= Self.maxImageBytes * 4 / 3 + 4,
              let text = Self.read(path: path, offset: offset, length: length),
              let data = Data(base64Encoded: text) else { return nil }
        guard let meta = describe(data, mediaType: mediaType) else { return nil }
        store(meta, at: .logRange(path: path, offset: offset, length: length), lookupKey: key)
        return meta
    }

    /// An image inline in a record: base64 (a short one the reader kept), or the marker the
    /// reader left for a long one (`LogMarker`) in the log at `logPath`.
    public func image(base64 payload: String, mediaType: String?, logPath: String?) -> DeckTurnImage? {
        if let marker = LogMarker.parse(payload) {
            guard let logPath else { return nil }
            return image(inLog: logPath, offset: marker.offset, length: marker.length, mediaType: mediaType)
        }
        let key = "b64|" + Self.fingerprint(payload)
        if let found = lookup(key) { return found }
        guard let data = Data(base64Encoded: payload), let meta = describe(data, mediaType: mediaType) else { return nil }
        store(meta, at: .memory(data), lookupKey: key)
        return meta
    }

    /// A `data:image/…;base64,…` URL (Codex's `input_image`, an App-Server's `image` input).
    public func image(dataURL: String, logPath: String? = nil) -> DeckTurnImage? {
        guard dataURL.hasPrefix("data:"), let comma = dataURL.firstIndex(of: ",") else { return nil }
        let header = dataURL[dataURL.index(dataURL.startIndex, offsetBy: 5)..<comma]
        guard header.hasSuffix(";base64") else { return nil }
        let mediaType = String(header.dropLast(7))
        return image(base64: String(dataURL[dataURL.index(after: comma)...]),
                     mediaType: mediaType.isEmpty ? nil : mediaType, logPath: logPath)
    }

    /// An image file on this Mac (Antigravity's uploaded media, Codex's clipboard files), or a
    /// temporary file Deck wrote for a prompt it sent, also after it was deleted.
    public func image(file path: String, mediaType: String? = nil) -> DeckTurnImage? {
        lock.lock()
        let sent = sentFiles[path].flatMap { metas[$0] }
        lock.unlock()
        var st = stat()
        guard stat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size > 0,
              Int(st.st_size) <= Self.maxImageBytes else { return sent }
        let key = "file|\(path)|\(st.st_ino)|\(st.st_size)|\(st.st_mtimespec.tv_sec).\(st.st_mtimespec.tv_nsec)"
        if let found = lookup(key) { return found }
        guard let data = FileManager.default.contents(atPath: path), let meta = describe(data, mediaType: mediaType) else { return sent }
        store(meta, at: .file(path), lookupKey: key)
        return meta
    }

    /// An image a Cursor chat's message carried: found again in the chat's store when shown.
    /// Blobs are named by their content, so a lookup by blob never goes stale, and `bytes` (the
    /// image's bytes, decoded from the message) runs only the first time.
    public func image(cursorStore path: String, blobID: String, part: Int,
                      bytes: () -> (data: Data, mediaType: String?)?) -> DeckTurnImage? {
        let key = "cursor|\(path)|\(blobID)|\(part)"
        if let found = lookup(key) { return found }
        guard let (data, mediaType) = bytes(), let meta = describe(data, mediaType: mediaType) else { return nil }
        store(meta, at: .cursorStore(path: path, blobID: blobID, part: part), lookupKey: key)
        return meta
    }

    /// Image bytes Deck has in memory (a prompt it is sending), kept so the bubble shows them.
    @discardableResult
    public func image(data: Data, mediaType: String? = nil) -> DeckTurnImage? {
        guard let meta = describe(data, mediaType: mediaType) else { return nil }
        store(meta, at: .memory(data), lookupKey: nil)
        return meta
    }

    /// A temporary file Deck wrote for a sent prompt's pasted image: the App-Server names it in
    /// the thread, also once it is deleted.
    public func rememberSentFile(_ path: String, data: Data) {
        guard let meta = image(data: data) else { return }
        lock.lock()
        sentFiles[path] = meta.hash
        lock.unlock()
    }

    /// Images a remote host's transcript names: their bytes are fetched from it when shown.
    public func registerRemote(_ images: [DeckTurnImage], fetch: @escaping @Sendable (String) async throws -> Data) {
        guard !images.isEmpty else { return }
        lock.lock()
        for image in images {
            if metas[image.hash] == nil { metas[image.hash] = image }
            switch locations[image.hash] {
            case .some(.remote), .none: locations[image.hash] = .remote(fetch)
            default: break
            }
        }
        lock.unlock()
    }

    public func meta(for hash: String) -> DeckTurnImage? {
        lock.lock()
        defer { lock.unlock() }
        return metas[hash]
    }

    /// `hash` is the agent's copy of the image `standIn` Deck sent: until it is decoded, the
    /// one already on screen is shown in its place.
    public func setStandIn(_ standIn: String, for hash: String) {
        guard standIn != hash else { return }
        lock.lock()
        standIns[hash] = standIn
        lock.unlock()
    }

    public func standIn(for hash: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return standIns[hash]
    }

    // MARK: Reading the bytes

    /// The image's bytes, read from where it is (off the main thread for the log and the host).
    public func data(for hash: String) async -> Data? {
        let location = lock.withLock { locations[hash] }
        switch location {
        case .memory(let data):
            touchMemory(hash)
            return data
        case .file(let path):
            return await Task.detached(priority: .userInitiated) {
                guard let data = FileManager.default.contents(atPath: path), Self.hash(of: data) == hash else { return nil }
                return data
            }.value
        case .logRange(let path, let offset, let length):
            return await Task.detached(priority: .userInitiated) {
                // The log was replaced (another conversation at the same path): not this image.
                guard let text = Self.read(path: path, offset: offset, length: length),
                      let data = Data(base64Encoded: text), Self.hash(of: data) == hash else { return nil }
                return data
            }.value
        case .cursorStore(let path, let blobID, let part):
            return await Task.detached(priority: .userInitiated) {
                guard let data = DeckLocalTrackAReader.cursorImageData(store: path, blobID: blobID, part: part),
                      Self.hash(of: data) == hash else { return nil }
                return data
            }.value
        case .remote(let fetch):
            guard let data = try? await fetch(hash), Self.hash(of: data) == hash else { return nil }
            return data
        case nil:
            return nil
        }
    }

    /// Whether the image's bytes may still be read: false once the log or file they are in is
    /// gone. A look at the file only; a remote host is not asked.
    public func mayHaveData(for hash: String) -> Bool {
        switch lock.withLock({ locations[hash] }) {
        case .memory, .remote: return true
        case .file(let path), .logRange(let path, _, _), .cursorStore(let path, _, _):
            return FileManager.default.fileExists(atPath: path)
        case nil: return false
        }
    }

    // MARK: Helpers

    public static func hash(of data: Data) -> String {
        SHA256.hash(data: data).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// What the bytes are, read from their header. Nil when ImageIO cannot read them as an image.
    func describe(_ data: Data, mediaType: String?) -> DeckTurnImage? {
        guard !data.isEmpty, data.count <= Self.maxImageBytes,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let info = DeckImageInfo.info(from: source) else { return nil }
        lock.lock()
        decodeCount += 1
        lock.unlock()
        let type = Self.sniffMediaType(data) ?? mediaType ?? "image/png"
        return DeckTurnImage(hash: Self.hash(of: data), mediaType: type,
                             width: info.pixelWidth, height: info.pixelHeight, bytes: data.count)
    }

    static func sniffMediaType(_ data: Data) -> String? {
        let head = [UInt8](data.prefix(12))
        guard head.count >= 4 else { return nil }
        if head.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "image/png" }
        if head.starts(with: [0xFF, 0xD8, 0xFF]) { return "image/jpeg" }
        if head.starts(with: [0x47, 0x49, 0x46, 0x38]) { return "image/gif" }
        if head.count >= 12, head.starts(with: [0x52, 0x49, 0x46, 0x46]), Array(head[8..<12]) == [0x57, 0x45, 0x42, 0x50] { return "image/webp" }
        return nil
    }

    /// A long base64 text by its length and ends: hashing all of it again on every read of an
    /// App-Server thread would cost what decoding it does.
    static func fingerprint(_ payload: String) -> String {
        let utf8 = payload.utf8
        guard utf8.count > 256 else { return payload }
        return "\(utf8.count)|\(String(decoding: utf8.prefix(96), as: UTF8.self))|\(String(decoding: utf8.suffix(96), as: UTF8.self))"
    }

    static func read(path: String, offset: Int, length: Int) -> Data? {
        guard let fh = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? fh.close() }
        guard (try? fh.seek(toOffset: UInt64(offset))) != nil,
              let data = try? fh.read(upToCount: length), data.count == length else { return nil }
        return data
    }

    private func lookup(_ key: String) -> DeckTurnImage? {
        lock.lock()
        defer { lock.unlock() }
        guard let found = lookups[key] else { return nil }
        // A remembered image whose bytes were let go (memory bound): found again from scratch.
        if locations[found.hash] == nil { return nil }
        return found
    }

    private func store(_ meta: DeckTurnImage, at location: Location, lookupKey: String?) {
        lock.lock()
        defer { lock.unlock() }
        metas[meta.hash] = meta
        if let lookupKey {
            if lookups[lookupKey] == nil { lookupOrder.append(lookupKey) }
            lookups[lookupKey] = meta
            if lookupOrder.count > Self.lookupLimit {
                let dropped = lookupOrder.prefix(lookupOrder.count / 2)
                for key in dropped { lookups.removeValue(forKey: key) }
                lookupOrder.removeFirst(dropped.count)
            }
        }
        switch (locations[meta.hash], location) {
        case (.some(.memory), _):
            // Already in memory: the fastest place to read it from.
            return
        case (_, .memory(let data)):
            locations[meta.hash] = location
            memoryOrder.append(meta.hash)
            memoryBytes += data.count
            while memoryBytes > Self.memoryLimit, memoryOrder.count > 1 {
                let oldest = memoryOrder.removeFirst()
                if case .memory(let gone)? = locations[oldest] {
                    memoryBytes -= gone.count
                    locations.removeValue(forKey: oldest)
                }
            }
        default:
            locations[meta.hash] = location
        }
    }

    private func touchMemory(_ hash: String) {
        lock.withLock {
            if let index = memoryOrder.firstIndex(of: hash), index < memoryOrder.count - 1 {
                memoryOrder.remove(at: index)
                memoryOrder.append(hash)
            }
        }
    }

    // MARK: Text of a prompt with images

    private static let placeholder = try! NSRegularExpression(pattern: #"\[Image #?\d+\]|\[图片\]"#, options: [.caseInsensitive])

    /// How many image placeholders (`[Image #1]`) a prompt's text has.
    public static func placeholderCount(in text: String) -> Int {
        guard text.contains("[") else { return 0 }
        return placeholder.numberOfMatches(in: text, range: NSRange(location: 0, length: (text as NSString).length))
    }

    /// The prompt's text as its bubble shows it above its images: the agents' placeholders for
    /// the images (`[Image #1]`) left out, as the images themselves are shown. With several
    /// images, a placeholder inside a sentence stays as `[图N]`, N its image's place among the
    /// thumbnails (which are numbered), so "compare [Image #1] with [Image #2]" still says which
    /// is which.
    public static func displayText(_ text: String, imageCount: Int) -> String {
        guard imageCount > 0, text.contains("[") else { return text }
        let ns = text as NSString
        let matches = placeholder.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }
        // The agents number images across the session ("[Image #3]" can be a message's first):
        // in the bubble they are numbered in the order the message names them.
        var ordinals: [String: Int] = [:]
        for match in matches {
            let token = ns.substring(with: match.range)
            if ordinals[token] == nil { ordinals[token] = ordinals.count + 1 }
        }
        var out = ""
        var cursor = 0
        for (index, match) in matches.enumerated() {
            out += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            cursor = match.range.location + match.range.length
            let before = out.trimmingCharacters(in: .whitespacesAndNewlines)
            let after = ns.substring(from: cursor)
            let afterIsOnlyPlaceholders = placeholder.stringByReplacingMatches(
                in: after, range: NSRange(location: 0, length: (after as NSString).length), withTemplate: ""
            ).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if imageCount > 1, !before.isEmpty, !afterIsOnlyPlaceholders {
                let token = ns.substring(with: match.range)
                out += "[图\(ordinals[token] ?? index + 1)]"
            } else if cursor < ns.length, ns.character(at: cursor) == 0x20 {
                // The space the placeholder stood before goes with it.
                cursor += 1
            } else if out.hasSuffix(" ") {
                out.removeLast()
            }
        }
        out += ns.substring(from: cursor)
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// A server's `block.turn_image` reply: `{hash, media_type, data}`, the bytes as base64.
enum DeckTurnImageReply {
    static func bytes(from reply: Data) throws -> Data {
        guard let obj = try JSONSerialization.jsonObject(with: reply) as? [String: Any],
              let text = obj["data"] as? String, let data = Data(base64Encoded: text) else {
            throw DeckTerminalError.invalidResponse("turn_image 没有返回图片")
        }
        return data
    }
}
