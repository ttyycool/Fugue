import AppKit
import CTerminal

enum TerminalTextRuns {
    static func groups(_ cells: [RenderCell], cursor: TCCursor) -> [[RenderCell]] {
        var result: [[RenderCell]] = [], current: [RenderCell] = []
        let cursorColumn = max(0, Int(cursor.column) - (cursor.wide_tail ? 1 : 0))
        func isolated(_ cell: RenderCell) -> Bool {
            (cursor.visible && cell.row == Int(cursor.row) && cell.column <= cursorColumn && cell.column + cell.width > cursorColumn) ||
                TerminalCustomGlyphs.isIsolatedCell(cell.text)
        }
        var lastIsolated = false
        for cell in cells where !cell.text.isEmpty {
            let cellIsolated = isolated(cell)
            let compatible = current.last.map { last in
                last.row == cell.row && last.column + last.width == cell.column &&
                last.foreground == cell.foreground && last.backgroundRGB == cell.backgroundRGB && last.fillsMaterialBackground == cell.fillsMaterialBackground &&
                last.selectionBackgroundRGB == cell.selectionBackgroundRGB && last.selectionBackgroundUsesMaterial == cell.selectionBackgroundUsesMaterial &&
                last.bold == cell.bold && last.italic == cell.italic && last.underline == cell.underline && last.strike == cell.strike &&
                last.selected == cell.selected && last.searchMatch == cell.searchMatch && last.searchActive == cell.searchActive &&
                !lastIsolated && !cellIsolated
            } ?? true
            if !compatible { result.append(current); current = [] }
            current.append(cell); lastIsolated = cellIsolated
        }
        if !current.isEmpty { result.append(current) }
        return result
    }
}
