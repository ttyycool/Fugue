import AppKit
import ImageIO
import SwiftUI

/// An attached image in the composer: a thumbnail with a remove button; a click enlarges it.
/// The chip takes the image's shape (a wide screenshot gets a wide chip, within limits) and its
/// thumbnail is made for the screen it is on, one image pixel per screen pixel.
struct DeckAttachmentImageChip: View {
    let chip: DeckContextChip
    let palette: DeckPalette
    let onOpen: () -> Void
    let onRemove: () -> Void

    @Environment(\.displayScale) private var displayScale
    @State private var thumbnail: DeckChipThumbnail?
    @State private var failed = false

    /// A pasted image has no file: it is "粘贴的图片".
    private var label: String { chip.kind == .pastedImage ? "粘贴的图片" : chip.fileName }

    private var source: DeckImageSource { chip.kind == .pastedImage ? .pasted(chip.id) : .file(chip.path) }

    var body: some View {
        let size = thumbnail?.pointSize ?? CGSize(width: DeckChipThumbnail.height, height: DeckChipThumbnail.height)
        Button(action: onOpen) {
            ZStack {
                RoundedRectangle(cornerRadius: 8).fill(palette.codeBg)
                if let thumbnail {
                    Image(decorative: thumbnail.image, scale: thumbnail.scale)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: size.width, height: size.height)
                } else {
                    Image(systemName: failed ? "photo.badge.exclamationmark" : "photo")
                        .font(.system(size: 15))
                        .foregroundStyle(palette.fgTertiary)
                }
            }
            .frame(width: size.width, height: size.height)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(palette.border, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .deckLinkPointer()
        .accessibilityLabel("图片 \(label)，点击放大")
        .overlay(alignment: .topTrailing) {
            Button(action: onRemove) {
                Image(systemName: "xmark")
                    .font(.system(size: 7.5, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 16, height: 16)
                    .background(Circle().fill(Color.black.opacity(0.62)))
                    .overlay(Circle().stroke(Color.white.opacity(0.7), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .offset(x: 5, y: -5)
            .accessibilityLabel("移除 \(label)")
        }
        .padding(.top, 5)
        .padding(.trailing, 5)
        .deckHelp(label)
        .task(id: "\(chip.id)|\(displayScale)") {
            let made = await DeckChipThumbnail.make(source, scale: displayScale)
            thumbnail = made
            failed = made == nil
        }
    }
}

/// A composer chip's picture: the image scaled down once, with ImageIO's filtering, to exactly
/// the chip's size in screen pixels, then cropped to the chip (aspect fill). Shown as it is, so
/// nothing scales it again on screen.
struct DeckChipThumbnail: @unchecked Sendable {
    let image: CGImage
    /// Screen pixels per point it was made for.
    let scale: CGFloat
    /// The chip's size in points.
    let pointSize: CGSize

    /// The chip's height in points; its width follows the image, between `minWidth` and `maxWidth`.
    static let height: CGFloat = 56
    static let minWidth: CGFloat = 42
    static let maxWidth: CGFloat = 112

    private final class Box {
        let value: DeckChipThumbnail
        init(_ value: DeckChipThumbnail) { self.value = value }
    }

    nonisolated(unsafe) private static let cache: NSCache<NSString, Box> = {
        let cache = NSCache<NSString, Box>()
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()

    /// The chip's size in points for an image of `pixelWidth` × `pixelHeight`.
    static func chipSize(pixelWidth: Int, pixelHeight: Int) -> CGSize {
        guard pixelWidth > 0, pixelHeight > 0 else { return CGSize(width: height, height: height) }
        let width = (height * CGFloat(pixelWidth) / CGFloat(pixelHeight)).rounded()
        return CGSize(width: min(maxWidth, max(minWidth, width)), height: height)
    }

    /// The thumbnail of `source` for a screen of `scale`, made off the main thread and kept.
    static func make(_ source: DeckImageSource, scale: CGFloat) async -> DeckChipThumbnail? {
        let scale = max(1, scale)
        let key = "\(source)|\(scale)" as NSString
        if let cached = cache.object(forKey: key) { return cached.value }
        let made: DeckChipThumbnail? = await Task.detached(priority: .userInitiated) {
            let imageSource: CGImageSource?
            switch source {
            case .file(let path):
                imageSource = DeckImageInfo.isShowableFile(path)
                    ? CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) : nil
            case .pasted(let id):
                imageSource = DeckPastedImages.shared.png(for: id).flatMap { CGImageSourceCreateWithData($0 as CFData, nil) }
            case .web, .turn:
                // Chips are only files and pasted images.
                imageSource = nil
            }
            return imageSource.flatMap { render($0, scale: scale) }
        }.value
        if let made {
            cache.setObject(Box(made), forKey: key, cost: made.image.width * made.image.height * 4)
        }
        return made
    }

    /// The thumbnail of `source` for a screen of `scale` pixels per point.
    static func render(_ source: CGImageSource, scale: CGFloat) -> DeckChipThumbnail? {
        guard let info = DeckImageInfo.info(from: source) else { return nil }
        let points = chipSize(pixelWidth: info.pixelWidth, pixelHeight: info.pixelHeight)
        let target = (width: Int((points.width * scale).rounded()), height: Int((points.height * scale).rounded()))
        let longest = max(info.pixelWidth, info.pixelHeight)
        // Scaled so the image covers the chip; one pixel more against ImageIO's rounding.
        let fill = max(CGFloat(target.width) / CGFloat(info.pixelWidth), CGFloat(target.height) / CGFloat(info.pixelHeight))
        let maxPixel = min(longest, Int((CGFloat(longest) * fill).rounded(.up)) + 1)
        guard let scaled = DeckImageLoader.decode(source, maxPixel: maxPixel) else { return nil }

        let image: CGImage?
        if scaled.width >= target.width, scaled.height >= target.height {
            // Cut the middle out as it is: no second scaling.
            image = scaled.cropping(to: CGRect(x: (scaled.width - target.width) / 2, y: (scaled.height - target.height) / 2,
                                               width: target.width, height: target.height))
        } else {
            // An image smaller than the chip: drawn up to cover it.
            image = drawFilled(scaled, width: target.width, height: target.height)
        }
        guard let image else { return nil }
        return DeckChipThumbnail(image: image, scale: scale, pointSize: points)
    }

    private static func drawFilled(_ image: CGImage, width: Int, height: Int) -> CGImage? {
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        let fill = max(CGFloat(width) / CGFloat(image.width), CGFloat(height) / CGFloat(image.height))
        let drawn = CGSize(width: CGFloat(image.width) * fill, height: CGFloat(image.height) * fill)
        context.draw(image, in: CGRect(x: (CGFloat(width) - drawn.width) / 2, y: (CGFloat(height) - drawn.height) / 2,
                                       width: drawn.width, height: drawn.height))
        return context.makeImage()
    }
}
