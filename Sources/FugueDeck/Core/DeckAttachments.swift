import AppKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Files the user adds to a prompt by pasting (⌘V), dropping or picking them: what the
/// pasteboard holds becomes composer chips. A file (copied in Finder, dropped, picked) is named
/// in the prompt by its own path, `@path` (`@"path"` with spaces); it is never copied. Image data
/// (a screenshot, a browser's Copy Image) is kept in memory only (`DeckPastedImages`) and goes to
/// the agent the way a person would give it: pasted into its terminal through the clipboard
/// (`DeckImagePaste`), or, for an agent that needs a path, as a temporary file deleted once the
/// prompt is delivered (`DeckPasteTempFiles`). Nothing pasted is kept on disk.
public enum DeckAttachments {
    /// Where pasted images used to be saved, before they were kept in memory. Deck deletes this
    /// folder (only this one) at launch; see `removeLegacyStore()`.
    nonisolated(unsafe) public static var legacyDirectoryOverride: String?

    public static var legacyDirectory: String {
        if let legacyDirectoryOverride { return legacyDirectoryOverride }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?.path
            ?? (NSHomeDirectory() + "/Library/Application Support")
        return base + "/FugueDeck/Attachments"
    }

    /// Deletes the folder earlier versions saved pasted images in, if it is there. Returns
    /// whether it removed one.
    @discardableResult
    public static func removeLegacyStore() -> Bool {
        let dir = legacyDirectory
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue else { return false }
        return (try? FileManager.default.removeItem(atPath: dir)) != nil
    }

    /// The chips for what `pasteboard` holds, or nil when it holds nothing to attach (plain text
    /// is pasted as text). Files (copied in Finder) come first: Finder also puts the file's icon
    /// on the pasteboard as an image. Otherwise image data (a screenshot, an image copied in a
    /// browser) is kept in memory as a PNG, unless the pasteboard also holds text.
    public static func chips(from pasteboard: NSPasteboard) -> [DeckContextChip]? {
        let urls = (pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        if !urls.isEmpty {
            return urls.map { chip(forFile: $0.path) }
        }
        // Text copied from Word, Pages or Notes can carry a picture of itself: text wins over
        // an image unless it is only the image's address (a browser's "Copy Image").
        if let text = pasteboard.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !text.isEmpty, DeckPreviewTarget.webURL(text) == nil {
            return nil
        }
        if let png = pastedPNG(from: pasteboard) {
            return [DeckPastedImages.shared.add(png)]
        }
        return nil
    }

    public static func chip(forFile path: String) -> DeckContextChip {
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue {
            return DeckContextChip(path: path.hasSuffix("/") ? path : path + "/", kind: .file)
        }
        return DeckContextChip(path: path, kind: DeckInlineImages.isImagePath(path) ? .image : .file)
    }

    /// The pasteboard's image as PNG; nil when it has none. PNG is kept as it is, other kinds
    /// (TIFF from most apps, JPEG, HEIC) are converted.
    static func pastedPNG(from pasteboard: NSPasteboard) -> Data? {
        let types = pasteboard.types ?? []
        if types.contains(.png), let png = pasteboard.data(forType: .png), !png.isEmpty {
            return png
        }
        let others: [NSPasteboard.PasteboardType] = [.tiff, NSPasteboard.PasteboardType(UTType.jpeg.identifier),
                                                     NSPasteboard.PasteboardType(UTType.heic.identifier)]
        for type in others where types.contains(type) {
            if let data = pasteboard.data(forType: type), let rep = NSBitmapImageRep(data: data),
               let encoded = rep.representation(using: .png, properties: [:]), !encoded.isEmpty {
                return encoded
            }
        }
        return nil
    }

    // MARK: - App-server inputs

    /// The images a prompt names with `@path` / `@"path"` (absolute or `~/`, existing files):
    /// what the app-server's `localImage` inputs carry next to the text.
    public static func mentionedImagePaths(in prompt: String) -> [String] {
        var out: [String] = []
        for raw in mentionTokens(in: prompt) {
            let path = (raw as NSString).expandingTildeInPath
            guard path.hasPrefix("/"), DeckInlineImages.isImagePath(path), !out.contains(path) else { continue }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue else { continue }
            out.append(path)
        }
        return out
    }

    /// `turn/start` and `turn/steer` input: the text, then each image it names, then `images`
    /// (pasted images, written to temporary files for the turn). No text item for an empty text.
    public static func appServerInputs(for text: String, images: [String] = []) -> [[String: Any]] {
        var inputs: [[String: Any]] = text.isEmpty && !images.isEmpty ? [] : [["type": "text", "text": text]]
        for path in mentionedImagePaths(in: text) + images where !inputs.contains(where: { ($0["path"] as? String) == path }) {
            inputs.append(["type": "localImage", "path": path])
        }
        return inputs
    }

    /// `@word` and `@"quoted words"` where the `@` starts a word.
    static func mentionTokens(in text: String) -> [String] {
        var tokens: [String] = []
        let chars = Array(text)
        var i = 0
        while i < chars.count {
            let atWordStart = i == 0 || chars[i - 1].isWhitespace
            guard chars[i] == "@", atWordStart, i + 1 < chars.count else { i += 1; continue }
            if chars[i + 1] == "\"" {
                var j = i + 2
                while j < chars.count, chars[j] != "\"", !chars[j].isNewline { j += 1 }
                if j < chars.count, chars[j] == "\"" {
                    tokens.append(String(chars[(i + 2)..<j]))
                    i = j + 1
                    continue
                }
                i += 1
                continue
            }
            var j = i + 1
            while j < chars.count, !chars[j].isWhitespace { j += 1 }
            tokens.append(String(chars[(i + 1)..<j]))
            i = j
        }
        return tokens
    }
    /// At most this many images under one block of text.
    public static let maxPerBlock = 6
}
