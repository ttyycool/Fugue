import AppKit
import Foundation

/// An image pasted into the composer: PNG bytes kept in memory until the prompt is delivered.
public struct DeckPastedImage: Equatable, Sendable {
    /// The chip's id, also its name (`pasted-<time>-<id>.png`), used for a temporary file.
    public let id: String
    public let png: Data

    public init(id: String, png: Data) {
        self.id = id
        self.png = png
    }
}

/// Pasted images while they are composer chips. Nothing is written to disk: a chip names its
/// image by id (`DeckContextChip.kind == .pastedImage`) and the bytes live here until the chip is
/// removed or its prompt is sent.
public final class DeckPastedImages: @unchecked Sendable {
    public static let shared = DeckPastedImages()

    private let lock = NSLock()
    private var pngs: [String: Data] = [:]

    public init() {}

    /// Keeps `png` and returns its chip.
    public func add(_ png: Data, now: Date = Date()) -> DeckContextChip {
        let name = "pasted-\(Self.stampFormatter.string(from: now))-\(UUID().uuidString.prefix(6).lowercased()).png"
        lock.lock()
        pngs[name] = png
        lock.unlock()
        return DeckContextChip(path: name, kind: .pastedImage)
    }

    /// Keeps an image again under its id (its prompt was not sent; the chip comes back).
    public func restore(_ image: DeckPastedImage) {
        lock.lock()
        pngs[image.id] = image.png
        lock.unlock()
    }

    public func png(for id: String) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return pngs[id]
    }

    /// The pasted images among `chips`, in their order (ones already forgotten are left out).
    public func images(for chips: [DeckContextChip]) -> [DeckPastedImage] {
        chips.filter { $0.kind == .pastedImage }.compactMap { chip in png(for: chip.id).map { DeckPastedImage(id: chip.id, png: $0) } }
    }

    public func remove<S: Sequence>(_ ids: S) where S.Element == String {
        lock.lock()
        for id in ids { pngs.removeValue(forKey: id) }
        lock.unlock()
    }

    public var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return pngs.count
    }

    private static let stampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f
    }()
}

/// Pasted images as temporary files, for an agent that needs a path: an App-Server turn
/// (`localImage`), or a terminal agent whose input did not take the pasted image. Each file is
/// deleted once its prompt is delivered; whatever is left (Deck quit first) goes at next launch.
public enum DeckPasteTempFiles {
    nonisolated(unsafe) public static var directoryOverride: String?

    public static var directory: String {
        directoryOverride ?? (NSTemporaryDirectory() as NSString).appendingPathComponent("FugueDeck-pasted")
    }

    /// After a terminal agent took the prompt: it reads an `@path` image when the prompt is
    /// submitted, and may look at the file again early in its turn.
    nonisolated(unsafe) public static var terminalGrace: TimeInterval = 300
    /// After an App-Server accepted the turn: it reads `localImage` files as the turn starts.
    nonisolated(unsafe) public static var appServerGrace: TimeInterval = 30

    /// Writes each image to `directory` and returns the paths, in order.
    public static func write(_ images: [DeckPastedImage]) throws -> [String] {
        guard !images.isEmpty else { return [] }
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        return try images.map { image in
            let path = (directory as NSString).appendingPathComponent(image.id)
            try image.png.write(to: URL(fileURLWithPath: path), options: .atomic)
            // The App-Server names the file in the thread after it is deleted: the conversation
            // still shows the image.
            DeckTurnImages.shared.rememberSentFile(path, data: image.png)
            return path
        }
    }

    public static func remove(_ paths: [String]) {
        for path in paths { try? FileManager.default.removeItem(atPath: path) }
    }

    /// Deletes `paths` `delay` seconds from now.
    public static func remove(_ paths: [String], after delay: TimeInterval) {
        guard !paths.isEmpty else { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) { remove(paths) }
    }

    /// Deletes the folder and everything left in it (at launch).
    public static func purge() {
        try? FileManager.default.removeItem(atPath: directory)
    }

    /// `text` with the files named first, as typed `@` mentions.
    public static func prompt(_ text: String, naming paths: [String]) -> String {
        formatDeckPromptWithChips(text: text, chips: paths.map { DeckContextChip(path: $0, kind: .image) })
    }
}

/// Giving pasted images to an agent in a terminal the way a person does: the image goes on the
/// clipboard, the agent's paste key reads it, and its input shows a placeholder for it. Every
/// agent Deck starts takes Ctrl+V that way (checked live, Dec 2026): Claude Code, Codex 0.174 and
/// TRAE show `[Image #1]`, Antigravity
/// `📎 1 media attached`. The clipboard is the user's again as soon as the images are in.
public enum DeckImagePaste {
    /// How the images of a prompt reach its agent.
    public enum Route: Equatable, Sendable {
        /// Pasted into the agent's terminal input through the clipboard.
        case clipboard
        /// Written to temporary files the prompt (or the App-Server turn) names.
        case tempFile
    }

    /// Ctrl+V, as the terminal sends it.
    public static let pasteKey = "\u{16}"

    /// Agents whose terminal input takes a pasted image with Ctrl+V. Cursor's agent is not one
    /// Deck has checked, under either of its names ("Grok Build" is Cursor's CLI).
    public static func pastesImages(agentName: String) -> Bool {
        let name = agentName.lowercased()
        guard DeckAgentPreset.infer(fromAgentName: name) != .cursor else { return false }
        return ["claude", "codex", "trae", "antigravity", "agy"].contains { name.contains($0) }
    }

    /// The route for a terminal tab's agent. A terminal on another host has no route: its
    /// agent's paste key reads that host's clipboard, and a path on this Mac means nothing there.
    public static func route(agentName: String, isLocal: Bool) -> Route? {
        guard isLocal else { return nil }
        return pastesImages(agentName: agentName) ? .clipboard : .tempFile
    }

    /// The image placeholders a screen shows: how many there are, the highest number among
    /// them, and Antigravity's count of attached media.
    public struct Markers: Equatable, Sendable {
        public var count = 0
        public var highest = 0
        public var media = 0

        /// Whether `self` shows an image more than `before` (a new placeholder in the input).
        public func showsMore(than before: Markers) -> Bool {
            count > before.count || highest > before.highest || media > before.media
        }
    }

    private static let placeholder = try! NSRegularExpression(pattern: #"\[Image #?(\d+)\]"#, options: [.caseInsensitive])
    private static let mediaAttached = try! NSRegularExpression(pattern: #"(\d+) media attached"#)

    public static func markers(in screen: String) -> Markers {
        var out = Markers()
        let range = NSRange(screen.startIndex..., in: screen)
        for match in placeholder.matches(in: screen, range: range) {
            out.count += 1
            if let r = Range(match.range(at: 1), in: screen), let n = Int(screen[r]) { out.highest = max(out.highest, n) }
        }
        for match in mediaAttached.matches(in: screen, range: range) {
            if let r = Range(match.range(at: 1), in: screen), let n = Int(screen[r]) { out.media = max(out.media, n) }
        }
        return out
    }

    /// Pastes `images` into the agent's input one by one: each goes on the clipboard, Ctrl+V goes
    /// to the terminal (`raw`), and the next waits until `screen` shows a new placeholder. The
    /// clipboard's earlier contents (every item and type) come back afterwards. Returns the
    /// images that did not show within `timeout` each (they and the ones after them were not
    /// pasted, and need another way).
    @MainActor
    public static func paste(
        _ images: [DeckPastedImage],
        pasteboard: NSPasteboard = .general,
        timeout: TimeInterval = 5,
        pollNanoseconds: UInt64 = 120_000_000,
        raw: @Sendable (String) async throws -> Void,
        screen: @Sendable () async -> String
    ) async -> [DeckPastedImage] {
        guard !images.isEmpty else { return [] }
        let loan = await DeckClipboardLoan.lend(pasteboard)
        defer { loan.giveBack() }
        for (index, image) in images.enumerated() {
            let before = markers(in: await screen())
            loan.put(png: image.png)
            do {
                try await raw(pasteKey)
            } catch {
                return Array(images[index...])
            }
            let deadline = Date().addingTimeInterval(timeout)
            var shown = false
            while Date() < deadline {
                try? await Task.sleep(nanoseconds: pollNanoseconds)
                if markers(in: await screen()).showsMore(than: before) {
                    shown = true
                    break
                }
            }
            if !shown { return Array(images[index...]) }
        }
        return []
    }
}
