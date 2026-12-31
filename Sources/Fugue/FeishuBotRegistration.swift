import AppKit
import CoreImage
import Foundation
import FugueFoundation
import os

// MARK: - QR Code Generator (CoreImage CIQRCodeGenerator)

enum FeishuQRCodeGenerator {
    private struct CacheKey: Hashable {
        let text: String
        let dimension: Double
    }

    private final class ImageCache: @unchecked Sendable {
        private let cache = OSAllocatedUnfairLock(initialState: BoundedCache<CacheKey, NSImage>(capacity: 8))

        func image(for key: CacheKey) -> NSImage? {
            cache.withLock { $0[key] }
        }

        func store(_ image: NSImage, for key: CacheKey) {
            cache.withLock { $0.set(image, for: key) }
        }

        func clear() {
            cache.withLock { $0.removeAll() }
        }
    }

    private static let cache = ImageCache()

    static func clearCache() {
        cache.clear()
    }

    static func generateImage(from string: String, dimension: CGFloat = 176) -> NSImage? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let key = CacheKey(text: trimmed, dimension: Double(dimension))
        if let cached = cache.image(for: key) {
            return cached
        }
        guard let data = trimmed.data(using: .utf8),
              let filter = CIFilter(name: "CIQRCodeGenerator") else {
            return nil
        }
        filter.setValue(data, forKey: "inputMessage")
        // Longer confirmation URLs carrying compressed `addons` stay larger and easier to scan at level L.
        filter.setValue(data.count > 260 ? "L" : "M", forKey: "inputCorrectionLevel")
        guard let outputImage = filter.outputImage else { return nil }

        let extent = outputImage.extent.integral
        guard extent.width > 0, extent.height > 0 else { return nil }

        let scaleX = dimension / extent.width
        let scaleY = dimension / extent.height
        let transformed = outputImage.transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))

        let rep = NSCIImageRep(ciImage: transformed)
        let nsImage = NSImage(size: NSSize(width: dimension, height: dimension))
        nsImage.addRepresentation(rep)
        cache.store(nsImage, for: key)
        return nsImage
    }

    /// Renders a compact Unicode half-block QR code for terminal output (`fugue web qr`).
    static func generateTerminalString(from string: String) -> String? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = trimmed.data(using: .utf8),
              let filter = CIFilter(name: "CIQRCodeGenerator") else {
            return nil
        }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("L", forKey: "inputCorrectionLevel")
        guard let outputImage = filter.outputImage else { return nil }
        let extent = outputImage.extent.integral
        let width = Int(extent.width)
        let height = Int(extent.height)
        guard width > 0, height > 0, width <= 256, height <= 256 else { return nil }

        let context = CIContext(options: [.useSoftwareRenderer: true])
        var pixels = [UInt8](repeating: 255, count: width * height)
        context.render(
            outputImage,
            toBitmap: &pixels,
            rowBytes: width,
            bounds: extent,
            format: .L8,
            colorSpace: CGColorSpaceCreateDeviceGray()
        )

        let border = 1
        let totalW = width + border * 2
        let totalH = height + border * 2
        func isDark(x: Int, y: Int) -> Bool {
            let sx = x - border
            let sy = y - border
            guard sx >= 0, sx < width, sy >= 0, sy < height else { return false }
            // CIImage origin is bottom-left; flip vertically for top-to-bottom terminal rows.
            let bitmapY = (height - 1) - sy
            return pixels[bitmapY * width + sx] < 128
        }

        var lines: [String] = []
        var y = 0
        while y < totalH {
            var line = ""
            line.reserveCapacity(totalW)
            for x in 0..<totalW {
                let top = isDark(x: x, y: y)
                let bottom = (y + 1 < totalH) ? isDark(x: x, y: y + 1) : false
                switch (top, bottom) {
                case (true, true): line.append("█")
                case (true, false): line.append("▀")
                case (false, true): line.append("▄")
                case (false, false): line.append(" ")
                }
            }
            lines.append(line)
            y += 2
        }
        return lines.joined(separator: "\n")
    }
}

// MARK: - Chats and Bots

/// A bot that is a member of a group chat.
struct FeishuChatBot: Codable, Equatable, Sendable {
    /// The open ID this app sees for the bot, which is what its @mentions carry.
    var openID: String
    var name: String
}

struct FeishuDiscoveredChat: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var name: String
    var chatMode: String? = nil

    init(id: String, name: String, chatMode: String? = nil) {
        self.id = id
        self.name = name
        self.chatMode = chatMode
    }

    var displayLabel: String {
        name.isEmpty ? id : "\(name) (\(id))"
    }
}
