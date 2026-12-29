import AppKit
import CTerminal
import Metal

/// Premultiplied RGBA8 pixels of one Kitty graphics image, copied out of the terminal.
struct TerminalInlineImagePixels {
    let width: Int
    let height: Int
    let generation: UInt64
    let data: Data

    func makeCGImage() -> CGImage? {
        guard width > 0, height > 0, data.count >= width * height * 4,
              let provider = CGDataProvider(data: data as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: space,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

/// One image rectangle to draw, in view points, already ordered for drawing.
struct TerminalInlineImageDraw {
    var imageID: UInt32
    var layer: UInt8
    var rect: NSRect
    /// The part of the image to draw, in image pixels.
    var source: CGRect
}

/// The Kitty graphics placements and pixels of one pane. The render coordinator refreshes it
/// under the terminal lock right after each render update; the Metal and CoreGraphics paths
/// then draw from it without touching the terminal again.
final class TerminalInlineImages {
    enum Layer {
        static let belowBackground: UInt8 = 0
        static let belowText: UInt8 = 1
        static let aboveText: UInt8 = 2
    }

    private(set) var placements: [TCImagePlacement] = []
    private(set) var pixels: [UInt32: TerminalInlineImagePixels] = [:]
    /// Changes whenever the placements or any pixels change.
    private(set) var revision: UInt64 = 0
    private var listToken: UInt64?
    private var missing: Set<UInt32> = []
    private var scratch = [TCImagePlacement](repeating: TCImagePlacement(), count: 16)
    private var cgImages: [UInt32: (generation: UInt64, image: CGImage)] = [:]

    var isEmpty: Bool { placements.isEmpty }

    /// Advances playing animations. Call with the terminal locked, before
    /// `tc_terminal_render_begin`. Returns the seconds until the next frame is due.
    static func tickAnimations(_ engine: OpaquePointer) -> TimeInterval? {
        var delay: UInt64 = 0
        guard tc_terminal_image_animation_tick(engine, &delay) else { return nil }
        return Double(delay) / 1000
    }

    /// True when the last render update found placements that differ from the ones held here.
    /// Call with the terminal locked, after `tc_terminal_render_begin` or `tc_terminal_peek_dirty_rows`.
    func hasChanges(_ engine: OpaquePointer) -> Bool {
        tc_terminal_image_list_token(engine) != listToken || !missing.isEmpty
    }

    /// Reads the placements of the last render update and copies the pixels of images whose
    /// generation changed. Call with the terminal locked, right after `tc_terminal_render_begin`.
    @discardableResult
    func refresh(_ engine: OpaquePointer) -> Bool {
        let token = tc_terminal_image_list_token(engine)
        if token == listToken {
            guard !missing.isEmpty else { return false }
            // Pixels that were still loading may have arrived without a new list.
            var fetched = false
            for id in missing {
                if let image = Self.copyPixels(engine, id) {
                    pixels[id] = image
                    missing.remove(id)
                    fetched = true
                }
            }
            if fetched { revision &+= 1 }
            return fetched
        }
        listToken = token
        var count = tc_terminal_image_placements(engine, &scratch, scratch.count)
        if count > scratch.count {
            scratch = [TCImagePlacement](repeating: TCImagePlacement(), count: count)
            count = tc_terminal_image_placements(engine, &scratch, scratch.count)
        }
        count = min(count, scratch.count)
        // Draw order: layer, then z; equal keys keep the library's order.
        placements = scratch[0..<count].enumerated()
            .sorted { lhs, rhs in
                let l = lhs.element, r = rhs.element
                if l.layer != r.layer { return l.layer < r.layer }
                if l.z != r.z { return l.z < r.z }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
        var live = Set<UInt32>()
        missing.removeAll()
        for placement in placements {
            let id = placement.image_id
            guard live.insert(id).inserted else { continue }
            if pixels[id]?.generation == placement.image_generation { continue }
            if let image = Self.copyPixels(engine, id) {
                pixels[id] = image
            } else {
                pixels[id] = nil
                missing.insert(id)
            }
        }
        pixels = pixels.filter { live.contains($0.key) }
        cgImages = cgImages.filter { live.contains($0.key) }
        revision &+= 1
        return true
    }

    func reset() {
        guard listToken != nil || !placements.isEmpty || !pixels.isEmpty else { return }
        placements = []
        pixels = [:]
        cgImages = [:]
        missing = []
        listToken = nil
        revision &+= 1
    }

    /// Rectangles to draw, in view points. The terminal measures images in its own cell pixels
    /// (`cellPixels`); they are mapped through cell units so images stay aligned with the text
    /// grid even when a cell is a fractional number of backing pixels wide.
    func draws(
        cellPixels: (width: UInt32, height: UInt32),
        cellSize: NSSize,
        origin: NSPoint,
        historyScrollFraction: CGFloat
    ) -> [TerminalInlineImageDraw] {
        guard !placements.isEmpty, cellPixels.width > 0, cellPixels.height > 0 else { return [] }
        let cw = CGFloat(cellPixels.width), ch = CGFloat(cellPixels.height)
        var result: [TerminalInlineImageDraw] = []
        result.reserveCapacity(placements.count)
        for p in placements {
            guard let image = pixels[p.image_id] else { continue }
            let columns = CGFloat(p.viewport_column) + CGFloat(p.offset_x) / cw
            let rows = CGFloat(p.viewport_row) - historyScrollFraction + CGFloat(p.offset_y) / ch
            let rect = NSRect(
                x: origin.x + columns * cellSize.width,
                y: origin.y + rows * cellSize.height,
                width: CGFloat(p.pixel_width) / cw * cellSize.width,
                height: CGFloat(p.pixel_height) / ch * cellSize.height)
            var source = CGRect(x: CGFloat(p.source_x), y: CGFloat(p.source_y),
                                width: CGFloat(p.source_width), height: CGFloat(p.source_height))
            source = source.intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
            guard rect.width > 0, rect.height > 0, !source.isNull, source.width > 0, source.height > 0 else { continue }
            result.append(TerminalInlineImageDraw(imageID: p.image_id, layer: p.layer, rect: rect, source: source))
        }
        return result
    }

    /// The CoreGraphics image for `id`, built once per generation.
    func cgImage(for id: UInt32) -> CGImage? {
        guard let image = pixels[id] else { return nil }
        if let cached = cgImages[id], cached.generation == image.generation { return cached.image }
        guard let made = image.makeCGImage() else { return nil }
        cgImages[id] = (image.generation, made)
        return made
    }

    /// Draws the rectangles of one layer into a flipped CoreGraphics context, clipped to `clip`.
    func drawCG(_ draws: [TerminalInlineImageDraw], layer: UInt8, clip: NSRect, dirty: NSRect, context: CGContext) {
        for draw in draws where draw.layer == layer {
            let visible = draw.rect.intersection(clip).intersection(dirty)
            guard !visible.isNull, !visible.isEmpty, var image = cgImage(for: draw.imageID) else { continue }
            if draw.source != CGRect(x: 0, y: 0, width: image.width, height: image.height) {
                guard let cropped = image.cropping(to: draw.source.integral) else { continue }
                image = cropped
            }
            context.saveGState()
            context.clip(to: visible)
            context.interpolationQuality = .medium
            // The view is flipped: undo it so the image's first row lands at the top.
            context.translateBy(x: draw.rect.minX, y: draw.rect.maxY)
            context.scaleBy(x: 1, y: -1)
            context.draw(image, in: CGRect(origin: .zero, size: draw.rect.size))
            context.restoreGState()
        }
    }

    private static func copyPixels(_ engine: OpaquePointer, _ id: UInt32) -> TerminalInlineImagePixels? {
        var width: UInt32 = 0, height: UInt32 = 0, generation: UInt64 = 0
        guard let raw = tc_terminal_image_rgba(engine, id, &width, &height, &generation) else { return nil }
        let count = Int(width) * Int(height) * 4
        let data = Data(bytesNoCopy: raw, count: count, deallocator: .custom { pointer, _ in tc_image_free(pointer) })
        return TerminalInlineImagePixels(width: Int(width), height: Int(height), generation: generation, data: data)
    }
}

/// GPU textures for one pane's images, keyed by image ID and replaced when the image's
/// generation changes (new pixels or a new animation frame).
final class TerminalInlineImageTextures {
    private var textures: [UInt32: (generation: UInt64, texture: MTLTexture)] = [:]

    var count: Int { textures.count }

    func texture(for id: UInt32, pixels: TerminalInlineImagePixels, device: MTLDevice) -> MTLTexture? {
        if let cached = textures[id], cached.generation == pixels.generation { return cached.texture }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm, width: pixels.width, height: pixels.height, mipmapped: false)
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        guard pixels.width <= 16384, pixels.height <= 16384,
              let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        pixels.data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            texture.replace(region: MTLRegionMake2D(0, 0, pixels.width, pixels.height), mipmapLevel: 0,
                            withBytes: base, bytesPerRow: pixels.width * 4)
        }
        // A fresh texture per generation: frames still in flight keep sampling the old one.
        textures[id] = (pixels.generation, texture)
        return texture
    }

    func retain(only ids: Set<UInt32>) {
        guard textures.keys.contains(where: { !ids.contains($0) }) else { return }
        textures = textures.filter { ids.contains($0.key) }
    }

    func removeAll() { textures.removeAll() }
}
