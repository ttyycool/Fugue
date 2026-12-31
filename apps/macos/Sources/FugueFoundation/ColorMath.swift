import Foundation
import simd

/// Shared sRGB / Display P3 linearization, luminance, Oklab conversion, and RGB blending helpers.
public enum ColorMath {
    public static let sRGBLuminanceWeights: (Double, Double, Double) = (0.2126, 0.7152, 0.0722)
    public static let displayP3LuminanceWeights: (Double, Double, Double) = (0.2289745641, 0.6917385218, 0.0792869141)

    /// Exact sRGB 8-bit channel -> linear-light lookup table (avoids repeated `pow` on hot paths).
    public static let sRGBByteToLinearLUT: [Double] = (0..<256).map { byte in
        let c = Double(byte) / 255.0
        return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
    }

    @inline(__always)
    public static func sRGBToLinear(_ byte: UInt32) -> Double {
        sRGBByteToLinearLUT[Int(byte & 255)]
    }

    @inline(__always)
    public static func sRGBToLinear(_ value: Double) -> Double {
        value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
    }

    @inline(__always)
    public static func sRGBToLinear(_ value: Float) -> Float {
        value < 0.04045 ? value / 12.92 : powf((value + 0.055) / 1.055, 2.4)
    }

    @inline(__always)
    public static func sRGBToLinear(_ color: SIMD3<Float>) -> SIMD3<Float> {
        SIMD3<Float>(sRGBToLinear(color.x), sRGBToLinear(color.y), sRGBToLinear(color.z))
    }

    @inline(__always)
    public static func linearToSRGB(_ value: Double) -> Double {
        let clamped = min(1.0, max(0.0, value))
        return clamped <= 0.0031308 ? 12.92 * clamped : 1.055 * pow(clamped, 1.0 / 2.4) - 0.055
    }

    @inline(__always)
    public static func linearToSRGBByte(_ value: Double) -> UInt32 {
        UInt32((min(1.0, max(0.0, linearToSRGB(value))) * 255.0).rounded())
    }

    @inline(__always)
    public static func relativeLuminance(_ rgb: UInt32, weights: (Double, Double, Double) = sRGBLuminanceWeights) -> Double {
        sRGBToLinear((rgb >> 16) & 255) * weights.0
            + sRGBToLinear((rgb >> 8) & 255) * weights.1
            + sRGBToLinear(rgb & 255) * weights.2
    }

    @inline(__always)
    public static func perceptualLuma(red: Double, green: Double, blue: Double) -> Double {
        sRGBLuminanceWeights.0 * red + sRGBLuminanceWeights.1 * green + sRGBLuminanceWeights.2 * blue
    }

    @inline(__always)
    public static func linearDisplayP3ToLinearSRGB(r: Double, g: Double, b: Double) -> (r: Double, g: Double, b: Double) {
        (
            1.224745 * r - 0.224904 * g,
            -0.042058 * r + 1.042081 * g,
            -0.019642 * r - 0.078655 * g + 1.098537 * b
        )
    }

    @inline(__always)
    public static func linearSRGBToOklab(r: Double, g: Double, b: Double) -> (L: Double, a: Double, b: Double) {
        let l = cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b)
        let m = cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b)
        let s = cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b)
        return (
            0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
            1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
            0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s
        )
    }

    @inline(__always)
    public static func oklabToLinearSRGB(L: Double, a: Double, b: Double) -> (r: Double, g: Double, b: Double) {
        let ll = L + 0.3963377774 * a + 0.2158037573 * b
        let mm = L - 0.1055613458 * a - 0.0638541728 * b
        let ss = L - 0.0894841775 * a - 1.2914855480 * b
        let l = ll * ll * ll, m = mm * mm * mm, s = ss * ss * ss
        return (
            4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
            -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
            -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s
        )
    }

    @inline(__always)
    public static func sRGBToOklab(_ rgb: UInt32) -> (L: Double, a: Double, b: Double) {
        linearSRGBToOklab(
            r: sRGBToLinear((rgb >> 16) & 255),
            g: sRGBToLinear((rgb >> 8) & 255),
            b: sRGBToLinear(rgb & 255)
        )
    }

    @inline(__always)
    public static func displayP3ToOklab(_ rgb: UInt32) -> (L: Double, a: Double, b: Double) {
        let converted = linearDisplayP3ToLinearSRGB(
            r: sRGBToLinear((rgb >> 16) & 255),
            g: sRGBToLinear((rgb >> 8) & 255),
            b: sRGBToLinear(rgb & 255)
        )
        return linearSRGBToOklab(r: converted.r, g: converted.g, b: converted.b)
    }

    @inline(__always)
    public static func lerpRGB(_ from: UInt32, _ to: UInt32, fraction: Double) -> UInt32 {
        let rA = Double((from >> 16) & 255), rB = Double((to >> 16) & 255)
        let gA = Double((from >> 8) & 255), gB = Double((to >> 8) & 255)
        let bA = Double(from & 255), bB = Double(to & 255)
        let r = UInt32((rA + (rB - rA) * fraction).rounded())
        let g = UInt32((gA + (gB - gA) * fraction).rounded())
        let b = UInt32((bA + (bB - bA) * fraction).rounded())
        return (r << 16) | (g << 8) | b
    }

    @inline(__always)
    public static func midpointRGB(_ first: UInt32, _ second: UInt32) -> UInt32 {
        let r = (((first >> 16) & 255) + ((second >> 16) & 255) + 1) / 2
        let g = (((first >> 8) & 255) + ((second >> 8) & 255) + 1) / 2
        let b = ((first & 255) + (second & 255) + 1) / 2
        return (r << 16) | (g << 8) | b
    }
}
