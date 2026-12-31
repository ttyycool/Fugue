import AppKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// An image as 复制图片 puts it on the clipboard: the original, never the smaller decode on
/// screen. One item holds the image's file (Finder, and apps that paste files; a GIF stays
/// animated), its bytes in their own format, and a TIFF for apps that read only that.
struct DeckImageCopy: Sendable {
    let data: Data
    let type: UTType
    let file: URL
    let pixels: Int

    /// Where images that are not files on this Mac (from the web, pasted, in an agent's log) are
    /// written when copied, for the clipboard's file.
    nonisolated(unsafe) static var directoryOverride: String?

    static var directory: String {
        directoryOverride ?? (NSTemporaryDirectory() as NSString).appendingPathComponent("FugueDeck-copied")
    }

    /// Larger images get no TIFF: uncompressed, it would take over 400 MB.
    static let maxTIFFPixels = 100_000_000

    /// Whether `source` can likely be copied, without reading it: false when its file is gone or
    /// is no image. A web image counts as there.
    static func isAvailable(_ source: DeckImageSource) -> Bool {
        switch source {
        case .file(let path): return DeckImageInfo.isShowableFile(path) && DeckImageInfo.read(path: path) != nil
        case .web: return true
        case .pasted(let id): return DeckPastedImages.shared.png(for: id) != nil
        case .turn(let hash): return DeckTurnImages.shared.mayHaveData(for: hash)
        }
    }

    /// Reads the original off the main thread; nil when it is gone or is no image.
    static func load(_ source: DeckImageSource) async -> DeckImageCopy? {
        guard let data = await DeckImageLoader.shared.originalData(source) else { return nil }
        return await Task.detached(priority: .userInitiated) {
            guard let image = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
                  let info = DeckImageInfo.info(from: image),
                  let type = (CGImageSourceGetType(image) as String?).flatMap({ UTType($0) }) else { return nil }
            let file: URL
            if case .file(let path) = source {
                file = URL(fileURLWithPath: path)
            } else {
                guard let written = try? write(data, type: type) else { return nil }
                file = written
            }
            return DeckImageCopy(data: data, type: type, file: file, pixels: info.pixelWidth * info.pixelHeight)
        }.value
    }

    private static func write(_ data: Data, type: UTType) throws -> URL {
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let name = "image-\(DeckTurnImages.hash(of: data)).\(type.preferredFilenameExtension ?? "png")"
        let url = URL(fileURLWithPath: directory).appendingPathComponent(name)
        try data.write(to: url, options: .atomic)
        return url
    }

    /// Deletes copied images' files a day after they were written (at launch): until then the
    /// clipboard, or a prompt they were pasted into, may still name them.
    static func purgeOldFiles(now: Date = Date()) {
        let folder = URL(fileURLWithPath: directory)
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for file in files {
            guard let written = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  now.timeIntervalSince(written) > 24 * 3600 else { continue }
            try? FileManager.default.removeItem(at: file)
        }
    }

    /// Replaces what `pasteboard` holds.
    @MainActor
    @discardableResult
    func put(on pasteboard: NSPasteboard) -> Bool {
        let item = NSPasteboardItem()
        item.setString(file.absoluteString, forType: .fileURL)
        item.setData(data, forType: NSPasteboard.PasteboardType(type.identifier))
        if type != .tiff, pixels <= Self.maxTIFFPixels {
            item.setDataProvider(DeckImageTIFFProvider(data: data), forTypes: [.tiff])
        }
        pasteboard.clearContents()
        return pasteboard.writeObjects([item])
    }
}

/// Makes the TIFF only when an app asks for it: decoding a large image takes a moment, and most
/// apps take the file or the original bytes.
private final class DeckImageTIFFProvider: NSObject, NSPasteboardItemDataProvider {
    private let data: Data

    init(data: Data) { self.data = data }

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        guard type == .tiff, let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = DeckImageLoader.decode(source, maxPixel: .max) else { return }
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, UTType.tiff.identifier as CFString, 1, nil) else { return }
        // The resolution goes along: a Retina screenshot pastes at its real size.
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        let resolution = properties.filter { $0.key == kCGImagePropertyDPIWidth || $0.key == kCGImagePropertyDPIHeight }
        CGImageDestinationAddImage(destination, image, resolution as CFDictionary)
        if CGImageDestinationFinalize(destination) { item.setData(out as Data, forType: .tiff) }
    }
}

extension DeckStore {
    /// 复制图片, from an image's menu or ⌘C over the enlarged image. The clipboard changes only
    /// once the original has been read: an image that is gone leaves it as it was, and so does
    /// anything copied elsewhere while it was being read.
    public func copyImage(_ source: DeckImageSource) {
        let pasteboard = linkPasteboard()
        let before = pasteboard.changeCount
        imageCopy?.cancel()
        imageCopy = Task { [weak self] in
            let copy = await DeckImageCopy.load(source)
            guard let self, !Task.isCancelled else { return }
            guard let copy else {
                self.showToast("无法复制：原图已删除或读不出来", warning: true)
                return
            }
            guard pasteboard.changeCount == before else { return }
            if copy.put(on: pasteboard) {
                self.showToast("已复制图片")
            } else {
                self.showToast("复制图片失败", warning: true)
            }
        }
    }
}
