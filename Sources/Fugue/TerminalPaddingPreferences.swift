import AppKit

enum TerminalPaddingColor: String, Codable, CaseIterable {
    case background, extend, extendAlways
    var label: String { switch self { case .background: return "Background"; case .extend: return "Extend"; case .extendAlways: return "Extend Always" } }
    func edges(cells: [RenderCell], rows: Int, background: UInt32) -> TerminalPaddingEdges {
        switch self {
        case .background: return .init()
        case .extendAlways: return .init(horizontal: true, top: true, bottom: true)
        case .extend:
            // One pass over the cells instead of filtering a copy per edge row.
            let edgeRows = [0, rows - 1]
            var present = [false, false], blocked = [false, false]
            for cell in cells {
                guard let slot = edgeRows.firstIndex(of: cell.row), !blocked[slot] else { continue }
                present[slot] = true
                if cell.backgroundRGB == background || cell.text.unicodeScalars.contains(where: { scalar in
                    switch scalar.value {
                    case 0xe0b0...0xe0c8, 0xe0ca, 0xe0cc...0xe0d2, 0xe0d4: return true
                    default: return false
                    }
                }) { blocked[slot] = true }
            }
            func eligible(_ row: Int) -> Bool {
                guard let slot = edgeRows.firstIndex(of: row) else { return false }
                return present[slot] && !blocked[slot]
            }
            return .init(horizontal: true, top: eligible(0), bottom: eligible(rows - 1))
        }
    }
}
struct TerminalPaddingEdges: Equatable {
    var horizontal = false, top = false, bottom = false
    func rectangle(cell: NSRect, column: Int, row: Int, columns: Int, rows: Int, grid: NSRect, bounds: NSRect) -> NSRect {
        let left = horizontal && column == 0 ? bounds.minX : cell.minX
        let right = horizontal && column == columns - 1 ? bounds.maxX : cell.maxX
        let upper = top && row == 0 ? bounds.minY : max(grid.minY, cell.minY)
        let lower = bottom && row == rows - 1 ? bounds.maxY : min(grid.maxY, cell.maxY)
        return NSRect(x: left, y: upper, width: max(0, right - left), height: max(0, lower - upper))
    }
}
struct TerminalPaddingPreferences: Codable, Equatable {
    var format = "fugue-terminal-padding-v1"
    var color = TerminalPaddingColor.extend
    /// Settings › Pane Behavior › Padding: points beside and above/below the text. Build 1853
    /// defaults Y to 6 (1758: 0); `Workspace.terminalPaddingY` is unset in the installed app.
    var horizontal: Double = 10
    var vertical: Double = 6
    /// Build 1853's palette and Settings accept 0–48 pt.
    static let range: ClosedRange<Double> = 0...48
    static let standard = Self()
    static let didChange = Notification.Name("FugueTerminalPaddingPreferencesChanged")
    var horizontalInset: CGFloat { CGFloat(Self.range.clamp(horizontal)) }
    /// Y = 0 keeps the measured two-point grid inset; larger values set it directly.
    var verticalInset: CGFloat { max(TerminalMetrics.verticalInset, CGFloat(Self.range.clamp(vertical))) }
    init() {}
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        format = try values.decode(String.self, forKey: .format)
        color = try values.decode(TerminalPaddingColor.self, forKey: .color)
        horizontal = Self.range.clamp(try values.decodeIfPresent(Double.self, forKey: .horizontal) ?? 10)
        vertical = Self.range.clamp(try values.decodeIfPresent(Double.self, forKey: .vertical) ?? 6)
    }
    var jsonObject: [String: Any] { ["format": format, "color": color.rawValue, "horizontal": horizontal, "vertical": vertical] }
    static func load(_ defaults: UserDefaults) -> Self {
        guard let bytes = defaults.data(forKey: "terminalPadding"),
              let value = try? JSONDecoder().decode(Self.self, from: bytes), value.format == standard.format else { return standard }
        return value
    }
}

extension ClosedRange where Bound == Double {
    func clamp(_ value: Double) -> Double { value.isFinite ? Swift.min(upperBound, Swift.max(lowerBound, value.rounded())) : lowerBound }
}
