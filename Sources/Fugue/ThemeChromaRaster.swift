import CoreGraphics
import Foundation

/// Pure color-plane image production, shared by native drawing and offline probes.
enum ThemeChromaRaster {
    static func image(lightness: Double) -> CGImage? {
        let size = 368
        let radius = Double(size) / 2
        let maximum = ThemePickerColor.maximumChroma
        let boundary = (0...720).map { ThemePickerColor.maximumChroma(lightness: lightness, hue: Double($0) / 2) }
        func lab(_ x: Double, _ y: Double) -> (Double, Double) {
            ((x - radius) / radius * maximum, (radius - y) / radius * maximum)
        }
        func pixel(_ x: Double, _ y: Double) -> (Double, Double, Double, Double) {
            let (a, b) = lab(x, y)
            let c = ThemePickerColor.linear(lightness: lightness, a: a, b: b)
            let hue = (atan2(b, a) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)
            let index = hue * 2
            let low = min(719, Int(index))
            let fraction = index - Double(low)
            let limit = boundary[low] * (1 - fraction) + boundary[low + 1] * fraction
            let rgb = c.inGamut ? c.bytes : ThemePickerColor.linear(lightness: lightness, chroma: limit, hue: hue).bytes
            let alpha = c.inGamut ? 255.0 : 77.0
            return (
                Double((rgb >> 16) & 255) * alpha / 255, Double((rgb >> 8) & 255) * alpha / 255,
                Double(rgb & 255) * alpha / 255, alpha
            )
        }
        var bytes = [UInt8](repeating: 0, count: size * size * 4)
        for y in 0..<size {
            for x in 0..<size {
                let a = (Double(x) + 0.5 - radius) / radius * maximum
                let b = (radius - Double(y) - 0.5) / radius * maximum
                guard hypot(a, b) <= maximum else { continue }
                let result = pixel(Double(x) + 0.5, Double(y) + 0.5)
                let offset = (y * size + x) * 4
                bytes[offset] = UInt8(result.0.rounded())
                bytes[offset + 1] = UInt8(result.1.rounded())
                bytes[offset + 2] = UInt8(result.2.rounded())
                bytes[offset + 3] = UInt8(result.3.rounded())
            }
        }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
            let space = CGColorSpace(name: CGColorSpace.sRGB)
        else { return nil }
        return CGImage(
            width: size, height: size, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: size * 4, space: space,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: provider,
            decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}
