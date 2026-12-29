import CTerminal
import Foundation
import FugueCodingAgents

/// Stateless ANSI/SGR full-buffer and viewport snapshot exporter for web terminals and Track B capture.
enum TerminalSGRSnapshotExporter {
    private final class SnapshotCollector {
        var cells: [SnapshotCell] = []
    }

    struct SGRStyle: Equatable {
        var foreground: UInt32 = 0
        var background: UInt32 = 0
        var foregroundSource: Int16 = -1
        var backgroundSource: Int16 = -1
        var bold = false
        var faint = false
        var italic = false
        var underline = false
        var inverse = false
        var invisible = false
        var strike = false

        static let defaultStyle = Self()

        var escapeSequence: String {
            if self == .defaultStyle {
                return "\u{1B}[m"
            }
            var codes: [String] = ["0"]
            if bold { codes.append("1") }
            if faint { codes.append("2") }
            if italic { codes.append("3") }
            if underline { codes.append("4") }
            if inverse { codes.append("7") }
            if invisible { codes.append("8") }
            if strike { codes.append("9") }

            if foregroundSource == -2 {
                codes.append("38;2;\((foreground >> 16) & 0xFF);\((foreground >> 8) & 0xFF);\(foreground & 0xFF)")
            } else if (0...7).contains(foregroundSource) {
                codes.append("\(30 + Int(foregroundSource))")
            } else if (8...15).contains(foregroundSource) {
                codes.append("\(90 + Int(foregroundSource) - 8)")
            } else if foregroundSource >= 16 {
                codes.append("38;5;\(foregroundSource)")
            }

            if backgroundSource == -2 {
                codes.append("48;2;\((background >> 16) & 0xFF);\((background >> 8) & 0xFF);\(background & 0xFF)")
            } else if (0...7).contains(backgroundSource) {
                codes.append("\(40 + Int(backgroundSource))")
            } else if (8...15).contains(backgroundSource) {
                codes.append("\(100 + Int(backgroundSource) - 8)")
            } else if backgroundSource >= 16 {
                codes.append("48;5;\(backgroundSource)")
            }

            return "\u{1B}[\(codes.joined(separator: ";"))m"
        }
    }

    struct SnapshotCell {
        var column: Int
        var row: Int
        var width: Int
        var text: String
        var foreground: UInt32
        var background: UInt32
        var foregroundSource: Int16
        var backgroundSource: Int16
        var bold: Bool
        var faint: Bool
        var italic: Bool
        var underline: Bool
        var inverse: Bool
        var invisible: Bool
        var strike: Bool

        var hasVisualContent: Bool {
            !text.isEmpty || backgroundSource != -1 || inverse || underline || strike
        }

        var sgrStyle: SGRStyle {
            SGRStyle(
                foreground: foregroundSource == -1 ? 0 : foreground,
                background: backgroundSource == -1 ? 0 : background,
                foregroundSource: foregroundSource,
                backgroundSource: backgroundSource,
                bold: bold,
                faint: faint,
                italic: italic,
                underline: underline,
                inverse: inverse,
                invisible: invisible,
                strike: strike
            )
        }
    }

    static func decodeOwnedBuffer(_ bytes: UnsafeMutablePointer<CChar>, count: Int) -> String {
        defer { tc_buffer_free(bytes, count) }
        return String(
            decoding: UnsafeBufferPointer(
                start: UnsafeRawPointer(bytes).assumingMemoryBound(to: UInt8.self),
                count: count
            ),
            as: UTF8.self
        )
    }

    static func viewportCursorSnapshot(engine: OpaquePointer) -> TerminalViewportCursorSnapshot? {
        tc_terminal_lock(engine)
        defer { tc_terminal_unlock(engine) }
        var cursor = TCCursor()
        guard tc_terminal_cursor(engine, &cursor) else { return nil }
        var scrollbar = TCScrollbar()
        let isBottom: Bool
        if tc_terminal_scrollbar(engine, &scrollbar), scrollbar.total > scrollbar.visible {
            isBottom = scrollbar.offset + scrollbar.visible >= scrollbar.total
        } else {
            isBottom = true
        }
        var count = 0
        guard let bytes = tc_terminal_viewport_text(engine, &count) else { return nil }
        let text = decodeOwnedBuffer(bytes, count: count)
        let lines = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
        return TerminalViewportCursorSnapshot(
            viewportLines: lines,
            cursorRow: Int(cursor.row),
            cursorColumn: Int(cursor.column),
            cursorVisible: cursor.visible,
            isScrolledToBottom: isBottom
        )
    }

    /// Exports scrollback history (when in normal screen) plus a full-color SGR ANSI rendering
    /// of the live viewport and cursor state for seeding newly connected xterm.js web terminals.
    static func exportWebTerminalInitialSnapshot(
        engine: OpaquePointer,
        columns: UInt16,
        rows: UInt16,
        captureTail: (Int) -> String
    ) -> String {
        tc_terminal_lock(engine)
        defer { tc_terminal_unlock(engine) }
        let totalCols = max(1, Int(columns))
        let totalRows = max(1, Int(rows))
        let inAltScreen = tc_terminal_alternate_screen(engine)

        let collector = SnapshotCollector()
        collector.cells.reserveCapacity(totalCols * totalRows)
        var cursor = TCCursor()
        tc_terminal_render(engine, Unmanaged.passUnretained(collector).toOpaque(), { context, cellPtr in
            guard let context, let cellPtr else { return }
            let box = Unmanaged<SnapshotCollector>.fromOpaque(context).takeUnretainedValue()
            let c = cellPtr.pointee
            var text = ""
            if !c.invisible, c.width > 0, let points = c.codepoints, c.length > 0,
               (c.length != 1 || points[0] != 32) {
                for cp in UnsafeBufferPointer(start: points, count: c.length) {
                    if let scalar = Unicode.Scalar(cp) {
                        text.unicodeScalars.append(scalar)
                    }
                }
            }
            box.cells.append(SnapshotCell(
                column: Int(c.column),
                row: Int(c.row),
                width: Int(c.width),
                text: text,
                foreground: c.foreground,
                background: c.background,
                foregroundSource: c.foreground_source,
                backgroundSource: c.background_source,
                bold: c.bold,
                faint: c.faint,
                italic: c.italic,
                underline: c.underline,
                inverse: c.inverse,
                invisible: c.invisible,
                strike: c.strike
            ))
        }, &cursor)
        let hasCursor = tc_terminal_cursor(engine, &cursor)

        var grid = Array(repeating: SnapshotCell?.none, count: totalRows * totalCols)
        for item in collector.cells {
            guard item.row >= 0, item.row < totalRows, item.column >= 0, item.column < totalCols else { continue }
            grid[item.row * totalCols + item.column] = item
        }

        var renderedRows: [String] = []
        renderedRows.reserveCapacity(totalRows)

        for r in 0..<totalRows {
            let rowBase = r * totalCols
            var lastCol = -1
            for c in stride(from: totalCols - 1, through: 0, by: -1) {
                if let cell = grid[rowBase + c], cell.hasVisualContent {
                    lastCol = c
                    break
                }
            }
            guard lastCol >= 0 else {
                renderedRows.append("")
                continue
            }

            var line = ""
            var pen = SGRStyle.defaultStyle
            var c = 0
            while c <= lastCol {
                guard let cell = grid[rowBase + c] else {
                    if pen != .defaultStyle {
                        line.append("\u{1B}[m")
                        pen = .defaultStyle
                    }
                    line.append(" ")
                    c += 1
                    continue
                }
                if cell.width == 0 {
                    c += 1
                    continue
                }
                let nextPen = cell.sgrStyle
                if nextPen != pen {
                    line.append(nextPen.escapeSequence)
                    pen = nextPen
                }
                line.append(cell.text.isEmpty ? " " : cell.text)
                c += 1
            }
            if pen != .defaultStyle {
                line.append("\u{1B}[m")
            }
            renderedRows.append(line)
        }

        var out = ""
        if inAltScreen {
            out.append("\u{1B}[?1049h\u{1B}[2J\u{1B}[H")
        } else {
            var scrollbar = TCScrollbar()
            var prependedHistory = false
            if tc_terminal_scrollbar(engine, &scrollbar), scrollbar.total > scrollbar.visible {
                let fullRaw = captureTail(1600 + max(24, Int(scrollbar.visible)))
                    .replacingOccurrences(of: "\r\n", with: "\n")
                    .replacingOccurrences(of: "\r", with: "\n")
                var vpCount = 0
                var vpLen = 0
                if let vpBytes = tc_terminal_viewport_text(engine, &vpLen) {
                    let vpStr = decodeOwnedBuffer(vpBytes, count: vpLen)
                        .replacingOccurrences(of: "\r\n", with: "\n")
                        .replacingOccurrences(of: "\r", with: "\n")
                    vpCount = vpStr.isEmpty ? 0 : vpStr.components(separatedBy: "\n").count
                }
                let fullLines = fullRaw.isEmpty ? [] : fullRaw.components(separatedBy: "\n")
                if fullLines.count > vpCount {
                    let historyLines = fullLines.dropLast(vpCount).suffix(1500)
                    if !historyLines.isEmpty {
                        out.append("\u{1B}[2J\u{1B}[H")
                        out.append(historyLines.joined(separator: "\r\n"))
                        out.append("\r\n")
                        prependedHistory = true
                    }
                }
            }
            if !prependedHistory {
                out.append("\u{1B}[2J\u{1B}[H")
            }
        }

        out.append(renderedRows.joined(separator: "\r\n"))
        if hasCursor {
            let cRow = max(1, min(totalRows, Int(cursor.row) + 1))
            let cCol = max(1, min(totalCols, Int(cursor.column) + 1))
            out.append("\u{1B}[\(cRow);\(cCol)H")
            out.append(cursor.visible ? "\u{1B}[?25h" : "\u{1B}[?25l")
        }
        return out
    }
}
