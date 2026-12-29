import AppKit

/// Narrow host interface implemented by `TerminalView` for `TerminalAccessibilityAdapter`.
protocol TerminalAccessibilityHost: AnyObject {
    var accessibleTitle: String { get }
    var accessibleViewportText: String { get }
    var accessibleSelectedText: String? { get }
    var accessibleGridColumns: Int { get }
    var accessibleHorizontalInset: CGFloat { get }
    var accessibleTopInset: CGFloat { get }
    var accessibleCellWidth: CGFloat { get }
    var accessibleCellHeight: CGFloat { get }
    var accessibleViewBounds: NSRect { get }
    var accessibleFallbackFrame: NSRect { get }
    func convertAccessibleRectToScreen(_ viewRect: NSRect) -> NSRect
    func postAccessibilityValueChangedNotification()
}

/// Computes `NSAccessibility` text-area values, line/character ranges, screen frames,
/// and rate-limited VoiceOver change notifications for a `TerminalView`.
final class TerminalAccessibilityAdapter {
    weak var host: TerminalAccessibilityHost?

    private var lastNotifyUptime: TimeInterval = 0
    private let notifyMinInterval: TimeInterval
    private let clock: () -> TimeInterval
    private let isVoiceOverEnabled: () -> Bool

    init(
        notifyMinInterval: TimeInterval = 0.4,
        clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        isVoiceOverEnabled: @escaping () -> Bool = { NSWorkspace.shared.isVoiceOverEnabled }
    ) {
        self.notifyMinInterval = notifyMinInterval
        self.clock = clock
        self.isVoiceOverEnabled = isVoiceOverEnabled
    }

    func role() -> NSAccessibility.Role { .textArea }

    func label() -> String? {
        guard let host else { return nil }
        return L(format: "Terminal, %@", host.accessibleTitle)
    }

    func value() -> Any? {
        host?.accessibleViewportText ?? ""
    }

    func selectedText() -> String? {
        host?.accessibleSelectedText
    }

    func numberOfCharacters() -> Int {
        guard let host else { return 0 }
        return (host.accessibleViewportText as NSString).length
    }

    func visibleCharacterRange() -> NSRange {
        NSRange(location: 0, length: numberOfCharacters())
    }

    func line(for index: Int) -> Int {
        guard let host else { return 0 }
        return Self.line(for: index, in: host.accessibleViewportText as NSString)
    }

    func range(forLine line: Int) -> NSRange {
        guard let host else { return NSRange(location: NSNotFound, length: 0) }
        return Self.range(forLine: line, in: host.accessibleViewportText as NSString)
    }

    func string(for range: NSRange) -> String? {
        guard let host else { return nil }
        return Self.string(for: range, in: host.accessibleViewportText as NSString)
    }

    func frame(for range: NSRange) -> NSRect {
        guard let host else { return .zero }
        let text = host.accessibleViewportText as NSString
        guard range.location != NSNotFound, range.location >= 0, range.location <= text.length else {
            return host.accessibleFallbackFrame
        }
        let startLine = Self.line(for: range.location, in: text)
        let endOffset = min(text.length, range.location + max(range.length, 1))
        let endLine = Self.line(for: max(range.location, endOffset - 1), in: text)
        let lineRange = Self.range(forLine: startLine, in: text)
        let startCol = lineRange.location != NSNotFound ? max(0, range.location - lineRange.location) : 0
        let colCount = startLine == endLine ? max(1, range.length) : max(1, host.accessibleGridColumns - startCol)
        let rowCount = max(1, endLine - startLine + 1)
        let bounds = host.accessibleViewBounds
        let viewRect = NSRect(
            x: host.accessibleHorizontalInset + CGFloat(startCol) * host.accessibleCellWidth,
            y: host.accessibleTopInset + CGFloat(startLine) * host.accessibleCellHeight,
            width: CGFloat(colCount) * host.accessibleCellWidth,
            height: CGFloat(rowCount) * host.accessibleCellHeight
        ).intersection(bounds)
        return host.convertAccessibleRectToScreen(viewRect.isNull ? bounds : viewRect)
    }

    @discardableResult
    func postValueChangedIfNeeded() -> Bool {
        guard isVoiceOverEnabled() else { return false }
        let now = clock()
        guard now - lastNotifyUptime >= notifyMinInterval else { return false }
        lastNotifyUptime = now
        host?.postAccessibilityValueChangedNotification()
        return true
    }

    // MARK: - Pure Range Helpers

    static func line(for index: Int, in text: NSString) -> Int {
        guard index >= 0, index <= text.length else { return 0 }
        var line = 0
        var offset = 0
        while offset < index {
            if text.character(at: offset) == 0x0A { line += 1 }
            offset += 1
        }
        return line
    }

    static func range(forLine line: Int, in text: NSString) -> NSRange {
        guard line >= 0 else { return NSRange(location: NSNotFound, length: 0) }
        var currentLine = 0
        var lineStart = 0
        let total = text.length
        while currentLine < line && lineStart < total {
            let nl = text.range(of: "\n", options: [], range: NSRange(location: lineStart, length: total - lineStart))
            if nl.location == NSNotFound { return NSRange(location: NSNotFound, length: 0) }
            lineStart = nl.location + 1
            currentLine += 1
        }
        if currentLine != line { return NSRange(location: NSNotFound, length: 0) }
        let remaining = total - lineStart
        if remaining <= 0 { return NSRange(location: lineStart, length: 0) }
        let nl = text.range(of: "\n", options: [], range: NSRange(location: lineStart, length: remaining))
        if nl.location == NSNotFound {
            return NSRange(location: lineStart, length: remaining)
        }
        return NSRange(location: lineStart, length: (nl.location - lineStart) + 1)
    }

    static func string(for range: NSRange, in text: NSString) -> String? {
        guard range.location != NSNotFound, range.location >= 0, range.length >= 0,
              range.location + range.length <= text.length else {
            return nil
        }
        return text.substring(with: range)
    }
}
