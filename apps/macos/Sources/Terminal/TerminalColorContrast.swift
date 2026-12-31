import Foundation
import FugueFoundation

/// Draw-time contrast correction; VT colors, replies and copied text stay raw.
final class TerminalColorContrast {
    static let capacity = 256
    static let shared = TerminalColorContrast()
    private var cache = BoundedCache<UInt64, UInt32>(capacity: capacity)
    var count: Int { cache.count }

    func foreground(_ foreground: UInt32, over background: UInt32, faint: Bool, improveContrast: Bool, space: TerminalRenderColorSpace = .sRGB) -> UInt32 {
        let value = faint ? ColorMath.midpointRGB(foreground, background) : foreground
        return improveContrast ? color(value, over: background, space: space) : value
    }

    func color(_ foreground: UInt32, over background: UInt32, space: TerminalRenderColorSpace = .sRGB) -> UInt32 {
        let key = UInt64(foreground & 0xffffff) << 24 | UInt64(background & 0xffffff) | (space == .displayP3 ? UInt64(1) << 48 : 0)
        if let existing = cache[key] { return existing }
        let adjusted = Self.adjusted(foreground, over: background, space: space)
        cache.set(adjusted, for: key)
        return adjusted
    }

    static func luminance(_ rgb: UInt32, space: TerminalRenderColorSpace = .sRGB) -> Double {
        ColorMath.relativeLuminance(rgb, weights: space.luminanceWeights)
    }

    static func ratio(_ first: UInt32, _ second: UInt32, space: TerminalRenderColorSpace = .sRGB) -> Double {
        let a = luminance(first, space: space), b = luminance(second, space: space)
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    static func adjusted(_ foreground: UInt32, over background: UInt32, space: TerminalRenderColorSpace = .sRGB) -> UInt32 {
        let original = foreground & 0xffffff
        guard ratio(original, background, space: space) < 4.5 else { return original }
        var candidates: [UInt32] = []
        for target: UInt32 in [0, 0xffffff] where ratio(target, background, space: space) >= 4.5 {
            var low = 0.0, high = 1.0
            for _ in 0..<20 {
                let middle = (low + high) / 2
                if ratio(ColorMath.lerpRGB(original, target, fraction: middle), background, space: space) < 4.5 {
                    low = middle
                } else {
                    high = middle
                }
            }
            candidates.append(ColorMath.lerpRGB(original, target, fraction: high))
        }
        func distance(_ color: UInt32) -> Int {
            let dr = Int((original >> 16) & 255) - Int((color >> 16) & 255)
            let dg = Int((original >> 8) & 255) - Int((color >> 8) & 255)
            let db = Int(original & 255) - Int(color & 255)
            return dr * dr + dg * dg + db * db
        }
        return candidates.min { distance($0) < distance($1) } ?? original
    }
}

enum PaneFadePaint {
    /// Source fill which, after the content tint, yields the measured surface.
    static func sourceSurface(_ target: UInt32, over tint: UInt32, opacity: Double) -> UInt32 {
        guard opacity.isFinite, opacity > 0, opacity < 1 else { return target }
        var result: UInt32 = 0
        for shift: UInt32 in [16, 8, 0] {
            let desired = Double((target >> shift) & 255), underlay = Double((tint >> shift) & 255)
            let source = ((desired - (1 - opacity) * underlay) / opacity).rounded()
            result |= UInt32(min(255, max(0, source))) << shift
        }
        return result
    }
}
