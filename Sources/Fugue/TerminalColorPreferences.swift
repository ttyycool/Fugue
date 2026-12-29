import AppKit
import FugueFoundation

struct TerminalColorPreferences: Codable, Equatable {
    var format = "fugue-terminal-colors-v1"
    var forceThemePalette = false
    var useDisplayP3 = false
    static let standard = Self()
    static let didChange = Notification.Name("FugueTerminalColorPreferencesChanged")
    var space: TerminalRenderColorSpace { useDisplayP3 ? .displayP3 : .sRGB }
    var jsonObject: [String: Any] { ["format": format, "forceThemePalette": forceThemePalette, "useDisplayP3": useDisplayP3] }
    static func load(_ defaults: UserDefaults) -> Self {
        guard let bytes = defaults.data(forKey: "terminalColors"), let value = try? JSONDecoder().decode(Self.self, from: bytes), value.format == standard.format else { return standard }
        return value
    }
}

enum TerminalRenderColorSpace: Equatable {
    case sRGB, displayP3
    var luminanceWeights: (Double, Double, Double) {
        self == .sRGB ? ColorMath.sRGBLuminanceWeights : ColorMath.displayP3LuminanceWeights
    }
    func color(_ rgb: UInt32) -> NSColor {
        let r = CGFloat((rgb >> 16) & 255) / 255, g = CGFloat((rgb >> 8) & 255) / 255, b = CGFloat(rgb & 255) / 255
        return self == .sRGB ? NSColor(srgbRed: r, green: g, blue: b, alpha: 1) : NSColor(displayP3Red: r, green: g, blue: b, alpha: 1)
    }
    func sRGBBytes(_ rgb: UInt32) -> UInt32 {
        guard self == .displayP3, let converted = color(rgb).usingColorSpace(.sRGB) else { return rgb }
        let r = UInt32((min(1, max(0, converted.redComponent)) * 255).rounded())
        let g = UInt32((min(1, max(0, converted.greenComponent)) * 255).rounded())
        let b = UInt32((min(1, max(0, converted.blueComponent)) * 255).rounded())
        return r << 16 | g << 8 | b
    }
    static func linear(_ value: UInt32) -> Double { ColorMath.sRGBToLinear(value) }
    func oklab(_ rgb: UInt32) -> (Double, Double, Double) {
        let lab = self == .displayP3 ? ColorMath.displayP3ToOklab(rgb) : ColorMath.sRGBToOklab(rgb)
        return (lab.L, lab.a, lab.b)
    }
}

final class TerminalThemePaletteMapper {
    static let cacheCapacity = 256
    private var palette: [UInt32] = []
    private var coordinates: [(Double, Double, Double)] = []
    private var space = TerminalRenderColorSpace.sRGB
    private var cache = LRUCache<UInt32, UInt32>(capacity: cacheCapacity)
    var cachedCount: Int { cache.count }

    func configure(_ colors: [UInt32], space: TerminalRenderColorSpace) {
        let colors = Array(colors.prefix(16))
        guard colors != palette || space != self.space else { return }
        palette = colors
        self.space = space
        coordinates = colors.map(space.oklab)
        cache.removeAll(keepingCapacity: true)
    }

    func nearest(_ color: UInt32) -> UInt32 {
        if let result = cache.value(for: color) { return result }
        guard !palette.isEmpty else { return color }
        let point = space.oklab(color)
        var best = 0, distance = Double.infinity
        for index in coordinates.indices {
            let p = coordinates[index]
            let a = point.0 - p.0, b = point.1 - p.1, c = point.2 - p.2
            let candidate = a * a + b * b + c * c
            if candidate < distance { best = index; distance = candidate }
        }
        let mapped = palette[best]
        cache.set(mapped, for: color)
        return mapped
    }
}
