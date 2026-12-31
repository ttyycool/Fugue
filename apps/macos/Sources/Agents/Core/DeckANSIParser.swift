import Foundation
import SwiftUI

public enum DeckANSIColor: Equatable, Sendable {
    case `default`
    case ansi16(Int)   // 0..15 (standard + bright)
    case palette256(Int)
    case rgb(UInt8, UInt8, UInt8)
}

public struct DeckANSIStyle: Equatable, Sendable {
    public var foreground: DeckANSIColor = .default
    public var background: DeckANSIColor = .default
    public var bold: Bool = false
    public var dim: Bool = false
    public var italic: Bool = false
    public var underline: Bool = false
    public var inverse: Bool = false

    public init() {}
}

public struct DeckANSIRun: Equatable, Sendable {
    public let text: String
    public let style: DeckANSIStyle

    public init(text: String, style: DeckANSIStyle) {
        self.text = text
        self.style = style
    }
}

/// Pure ANSI SGR parser that preserves true 16/256/24-bit colors and text attributes
/// while cleanly stripping cursor/OSC/DCS control sequences.
public enum DeckANSIParser {
    private static let nonSGRControlRegex = try! NSRegularExpression(
        pattern: "\\x1B\\][^\\x07\\x1B]*(?:\\x07|\\x1B\\\\)|\\x1B[P^_X][\\s\\S]*?(?:\\x1B\\\\|\\x07)|\\x1B[()#%+\\-./*][0-9A-Za-z]|\\x1B[@-Z\\\\\\-_78=>]"
    )

    public static func parseRuns(_ raw: String, maxCharacters: Int = 28_000) -> [DeckANSIRun] {
        let tail = raw.count > maxCharacters ? String(raw.suffix(maxCharacters)) : raw
        var cleaned = tail
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "")
        let range = NSRange(cleaned.startIndex..<cleaned.endIndex, in: cleaned)
        cleaned = nonSGRControlRegex.stringByReplacingMatches(in: cleaned, options: [], range: range, withTemplate: "")

        var runs: [DeckANSIRun] = []
        var style = DeckANSIStyle()
        var buffer = ""

        func flush() {
            if !buffer.isEmpty {
                runs.append(DeckANSIRun(text: buffer, style: style))
                buffer.removeAll(keepingCapacity: true)
            }
        }

        let scalars = Array(cleaned.unicodeScalars)
        let n = scalars.count
        var i = 0

        while i < n {
            let s = scalars[i]
            if s.value == 0x1B && i + 1 < n && scalars[i + 1] == "[" {
                var j = i + 2
                var params = ""
                while j < n {
                    let v = scalars[j].value
                    if v >= 0x40 && v <= 0x7E {
                        break
                    }
                    params.unicodeScalars.append(scalars[j])
                    j += 1
                }
                if j < n {
                    let finalScalar = scalars[j]
                    if finalScalar == "m" {
                        flush()
                        applySGR(params, to: &style)
                    }
                    // Strip non-`m` CSI sequences (cursor motion, erase, modes)
                    i = j + 1
                    continue
                }
            }
            if s.value >= 0x20 || s == "\n" || s == "\t" {
                buffer.unicodeScalars.append(s)
            }
            i += 1
        }
        flush()
        return runs
    }

    public static func attributedString(
        from raw: String,
        defaultForeground: Color,
        defaultBackground: Color,
        isDark: Bool,
        maxCharacters: Int = 28_000
    ) -> AttributedString {
        let runs = parseRuns(raw, maxCharacters: maxCharacters)
        var result = AttributedString()
        for run in runs {
            var part = AttributedString(run.text)
            let resolvedFg: Color = {
                if run.style.inverse {
                    return color(for: run.style.background, fallback: defaultBackground, isDark: isDark)
                }
                let base = color(for: run.style.foreground, fallback: defaultForeground, isDark: isDark)
                return run.style.dim ? base.opacity(0.6) : base
            }()
            part.foregroundColor = resolvedFg

            if run.style.inverse {
                part.backgroundColor = color(for: run.style.foreground, fallback: defaultForeground, isDark: isDark)
            } else if run.style.background != .default {
                part.backgroundColor = color(for: run.style.background, fallback: .clear, isDark: isDark).opacity(0.85)
            }

            if run.style.bold && run.style.italic {
                part.font = .system(size: 12, weight: .semibold, design: .monospaced).italic()
            } else if run.style.bold {
                part.font = .system(size: 12, weight: .semibold, design: .monospaced)
            } else if run.style.italic {
                part.font = .system(size: 12, design: .monospaced).italic()
            }
            if run.style.underline {
                part.underlineStyle = .single
            }
            result.append(part)
        }
        return result
    }

    private static func applySGR(_ paramString: String, to style: inout DeckANSIStyle) {
        if paramString.isEmpty {
            style = DeckANSIStyle()
            return
        }
        let separator: Character = paramString.contains(";") ? ";" : (paramString.contains(":") ? ":" : ";")
        let codes = paramString.split(separator: separator, omittingEmptySubsequences: false)
            .map { Int($0) ?? 0 }

        var idx = 0
        while idx < codes.count {
            let code = codes[idx]
            switch code {
            case 0: style = DeckANSIStyle()
            case 1: style.bold = true
            case 2: style.dim = true
            case 3: style.italic = true
            case 4: style.underline = true
            case 7: style.inverse = true
            case 22:
                style.bold = false
                style.dim = false
            case 23: style.italic = false
            case 24: style.underline = false
            case 27: style.inverse = false
            case 30...37: style.foreground = .ansi16(code - 30)
            case 39: style.foreground = .default
            case 40...47: style.background = .ansi16(code - 40)
            case 49: style.background = .default
            case 90...97: style.foreground = .ansi16(code - 90 + 8)
            case 100...107: style.background = .ansi16(code - 100 + 8)
            case 38, 48:
                let isFg = (code == 38)
                if idx + 1 < codes.count {
                    if codes[idx + 1] == 5, idx + 2 < codes.count {
                        let c = DeckANSIColor.palette256(max(0, min(255, codes[idx + 2])))
                        if isFg { style.foreground = c } else { style.background = c }
                        idx += 2
                    } else if codes[idx + 1] == 2, idx + 4 < codes.count {
                        let r = UInt8(max(0, min(255, codes[idx + 2])))
                        let g = UInt8(max(0, min(255, codes[idx + 3])))
                        let b = UInt8(max(0, min(255, codes[idx + 4])))
                        let c = DeckANSIColor.rgb(r, g, b)
                        if isFg { style.foreground = c } else { style.background = c }
                        idx += 4
                    }
                }
            default:
                break
            }
            idx += 1
        }
    }

    private static func color(for ansi: DeckANSIColor, fallback: Color, isDark: Bool) -> Color {
        switch ansi {
        case .default:
            return fallback
        case .ansi16(let idx):
            return palette16Color(idx, isDark: isDark)
        case .palette256(let idx):
            if idx < 16 { return palette16Color(idx, isDark: isDark) }
            if idx < 232 {
                let n = idx - 16
                let r = n / 36
                let g = (n % 36) / 6
                let b = n % 6
                let map: [Double] = [0, 95, 135, 175, 215, 255]
                return Color(red: map[r] / 255.0, green: map[g] / 255.0, blue: map[b] / 255.0)
            }
            let gray = Double(8 + (idx - 232) * 10) / 255.0
            return Color(red: gray, green: gray, blue: gray)
        case .rgb(let r, let g, let b):
            return Color(red: Double(r) / 255.0, green: Double(g) / 255.0, blue: Double(b) / 255.0)
        }
    }

    private static func palette16Color(_ index: Int, isDark: Bool) -> Color {
        let darkTable: [(Double, Double, Double)] = [
            (0.15, 0.16, 0.19), (0.94, 0.35, 0.35), (0.29, 0.80, 0.49), (0.94, 0.74, 0.25),
            (0.39, 0.64, 0.98), (0.76, 0.51, 0.98), (0.22, 0.78, 0.85), (0.85, 0.87, 0.90),
            (0.45, 0.48, 0.54), (0.98, 0.48, 0.48), (0.43, 0.90, 0.62), (0.98, 0.84, 0.42),
            (0.55, 0.76, 1.00), (0.86, 0.65, 1.00), (0.40, 0.89, 0.94), (0.98, 0.98, 0.99)
        ]
        let lightTable: [(Double, Double, Double)] = [
            (0.12, 0.13, 0.16), (0.80, 0.17, 0.17), (0.09, 0.58, 0.26), (0.68, 0.45, 0.02),
            (0.14, 0.39, 0.85), (0.55, 0.22, 0.82), (0.04, 0.52, 0.62), (0.40, 0.43, 0.49),
            (0.46, 0.49, 0.55), (0.88, 0.25, 0.25), (0.12, 0.68, 0.32), (0.78, 0.53, 0.04),
            (0.20, 0.47, 0.94), (0.65, 0.30, 0.90), (0.06, 0.62, 0.72), (0.07, 0.08, 0.10)
        ]
        let table = isDark ? darkTable : lightTable
        let rgb = table[max(0, min(15, index))]
        return Color(red: rgb.0, green: rgb.1, blue: rgb.2)
    }
}
