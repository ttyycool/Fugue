import FugueSettingsUI
import Foundation

/// Search keywords for command-list rows, copied from Build 1853's string table (each command's
/// title is followed by its keyword string; when a title is shared, the keywords stand alone in
/// catalog order). "Split pane" finds Hide Pane Headers and "status" finds Change Vertical Padding
/// through these. Keys are the palette pin keys; the Windows client reads the same table
/// (`shared/resources/Tables/palette-keywords.json`).
enum PaletteKeywords {
    static func forPin(_ pin: String) -> [String] { table[pin].map { [$0] } ?? [] }

    private static let table: [String: String] = {
        let sections: [String: [String: String]] = SharedResources.table("palette-keywords") ?? [:]
        return sections.values.reduce(into: [:]) { $0.merge($1) { first, _ in first } }
    }()
}
