import Foundation
import FugueFoundation

/// Transient OKLCH editing coordinates. Only the resulting opaque sRGB value
/// enters a theme draft; requested hue/chroma survive gamut mapping and gray.
struct ThemePickerColor: Sendable, Equatable {
    enum Mapping: Sendable, Equatable { case adjustLightness, reduceChroma }
    static let maximumChroma = 0.37
    var lightness: Double
    var chroma: Double
    var hue: Double
    var mapping: Mapping = .reduceChroma

    init(rgb: UInt32) {
        let lab = ColorMath.sRGBToOklab(rgb)
        lightness = lab.L
        chroma = hypot(lab.a, lab.b)
        hue = chroma < 1e-7 ? 0 : (atan2(lab.b, lab.a) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)
    }
    init(lightness: Double, chroma: Double, hue: Double, mapping: Mapping = .reduceChroma) {
        self.lightness = lightness; self.chroma = chroma; self.hue = hue; self.mapping = mapping
    }
    struct LinearRGB: Sendable {
        let r, g, b: Double
        var inGamut: Bool { r >= -1e-9 && r <= 1 + 1e-9 && g >= -1e-9 && g <= 1 + 1e-9 && b >= -1e-9 && b <= 1 + 1e-9 }
        var bytes: UInt32 {
            (ColorMath.linearToSRGBByte(r) << 16)
                | (ColorMath.linearToSRGBByte(g) << 8)
                | ColorMath.linearToSRGBByte(b)
        }
    }
    static func linear(lightness L: Double, chroma C: Double, hue: Double) -> LinearRGB {
        let a = C * cos(hue * .pi / 180), b = C * sin(hue * .pi / 180)
        return linear(lightness: L, a: a, b: b)
    }
    static func linear(lightness L: Double, a: Double, b: Double) -> LinearRGB {
        let rgb = ColorMath.oklabToLinearSRGB(L: L, a: a, b: b)
        return LinearRGB(r: rgb.r, g: rgb.g, b: rgb.b)
    }
    static func maximumChroma(lightness: Double, hue: Double) -> Double {
        var low = 0.0, high = 0.5
        for _ in 0..<24 {
            let mid = (low + high) / 2
            if linear(lightness: lightness, chroma: mid, hue: hue).inGamut { low = mid } else { high = mid }
        }
        return low
    }
    static func cusp(hue: Double) -> (lightness: Double, chroma: Double) {
        var left = 0.0, right = 1.0
        for _ in 0..<28 {
            let a = (2 * left + right) / 3, b = (left + 2 * right) / 3
            if maximumChroma(lightness: a, hue: hue) < maximumChroma(lightness: b, hue: hue) { left = a } else { right = b }
        }
        let lightness = (left + right) / 2
        return (lightness, maximumChroma(lightness: lightness, hue: hue))
    }
    var rgb: UInt32 { rgb(cusp: nil) }
    func rgb(cusp knownCusp: (lightness: Double, chroma: Double)?) -> UInt32 {
        let L = min(1, max(0, lightness)), C = min(Self.maximumChroma, max(0, chroma))
        let direct = Self.linear(lightness: L, chroma: C, hue: hue)
        if direct.inGamut { return direct.bytes }
        if mapping == .reduceChroma {
            return Self.linear(lightness: L, chroma: Self.maximumChroma(lightness: L, hue: hue), hue: hue).bytes
        }
        // Chroma and hue edits may move lightness to keep as much chroma as
        // sRGB can display. The cusp bounds the possible lightness interval.
        let peak = knownCusp ?? Self.cusp(hue: hue), cusp = peak.lightness
        let fitted = min(C, peak.chroma)
        var lo = 0.0, hi = cusp
        for _ in 0..<24 {
            let mid = (lo + hi) / 2
            if Self.linear(lightness: mid, chroma: fitted, hue: hue).inGamut { hi = mid } else { lo = mid }
        }
        let minimum = hi
        lo = cusp; hi = 1
        for _ in 0..<24 {
            let mid = (lo + hi) / 2
            if Self.linear(lightness: mid, chroma: fitted, hue: hue).inGamut { lo = mid } else { hi = mid }
        }
        return Self.linear(lightness: min(lo, max(minimum, L)), chroma: fitted, hue: hue).bytes
    }
    mutating func setPlane(x: Double, y: Double) {
        let radius = min(1, hypot(x, y))
        if radius > 1e-9 { hue = (atan2(-y, x) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360) }
        chroma = radius * Self.maximumChroma; mapping = .adjustLightness
    }
}
