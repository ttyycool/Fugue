import AppKit

// The input method and renderer share a UTF-16/glyph layout, including soft wraps.
struct PreeditLayout {
    private let storage: NSTextStorage
    private let manager: NSLayoutManager
    private let container: NSTextContainer
    let origin: NSPoint
    private let lineHeight: CGFloat

    init(text: NSAttributedString, cursor: NSRect, viewport: NSRect) {
        lineHeight = cursor.height
        storage = NSTextStorage(attributedString: text)
        let paragraph = NSMutableParagraphStyle()
        paragraph.minimumLineHeight = lineHeight
        paragraph.maximumLineHeight = lineHeight
        paragraph.lineBreakMode = .byCharWrapping
        storage.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: storage.length))
        let firstParagraph = paragraph.mutableCopy() as! NSMutableParagraphStyle
        firstParagraph.firstLineHeadIndent = max(0, cursor.minX - viewport.minX)
        storage.addAttribute(.paragraphStyle, value: firstParagraph,
                             range: (storage.string as NSString).paragraphRange(for: NSRange(location: 0, length: 0)))
        manager = NSLayoutManager()
        manager.usesFontLeading = false
        container = NSTextContainer(size: NSSize(width: max(1, viewport.width), height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        storage.addLayoutManager(manager)
        manager.addTextContainer(container)
        manager.ensureLayout(for: container)
        let lines = ceil(manager.usedRect(for: container).height / lineHeight)
        let remaining = max(1, floor((viewport.maxY - cursor.minY) / lineHeight))
        // Shift only the local overlay, on whole cell rows, rather than scrolling the PTY.
        origin = NSPoint(x: viewport.minX, y: max(viewport.minY, cursor.minY - max(0, lines - remaining) * lineHeight))
    }

    func draw(selection: NSRange, selectionColor: NSColor, selectionForeground: NSColor, caretColor: NSColor) {
        let range = NSRange(location: min(selection.location, storage.length),
                            length: min(selection.length, storage.length - min(selection.location, storage.length)))
        if range.length > 0 {
            manager.addTemporaryAttribute(.backgroundColor, value: selectionColor, forCharacterRange: range)
            manager.addTemporaryAttribute(.foregroundColor, value: selectionForeground, forCharacterRange: range)
        }
        let glyphs = manager.glyphRange(for: container)
        manager.drawBackground(forGlyphRange: glyphs, at: origin)
        manager.drawGlyphs(forGlyphRange: glyphs, at: origin)
        if range.length == 0 {
            let caret = firstRect(for: range, actualRange: nil)
            caretColor.setFill()
            NSRect(x: caret.minX, y: caret.minY, width: 1.5, height: caret.height).fill()
        }
    }

    func firstRect(for range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        let location = min(storage.length, range.location)
        let length = min(range.length, storage.length - location)
        if length == 0 {
            let index = insertionIndex(location)
            actualRange?.pointee = NSRange(location: index, length: 0)
            let point: NSPoint
            if index < storage.length {
                let glyph = manager.glyphIndexForCharacter(at: index)
                let line = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
                let offset = manager.location(forGlyphAt: glyph)
                point = NSPoint(x: line.minX + offset.x, y: line.minY)
            } else if manager.extraLineFragmentTextContainer != nil {
                point = manager.extraLineFragmentRect.origin
            } else {
                let glyph = max(0, manager.numberOfGlyphs - 1)
                let line = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
                let last = manager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
                point = NSPoint(x: last.maxX, y: line.minY)
            }
            return NSRect(x: origin.x + point.x, y: origin.y + point.y, width: 0, height: lineHeight)
        }
        let glyphs = manager.glyphRange(forCharacterRange: NSRange(location: location, length: length), actualCharacterRange: nil)
        var lineGlyphs = NSRange()
        let line = manager.lineFragmentRect(forGlyphAt: glyphs.location, effectiveRange: &lineGlyphs)
        let firstLine = NSIntersectionRange(glyphs, lineGlyphs)
        actualRange?.pointee = manager.characterRange(forGlyphRange: firstLine, actualGlyphRange: nil)
        let bounds = manager.boundingRect(forGlyphRange: firstLine, in: container)
        return NSRect(x: origin.x + bounds.minX, y: origin.y + line.minY, width: bounds.width, height: lineHeight)
    }

    func characterIndex(at point: NSPoint) -> Int {
        let local = NSPoint(x: point.x - origin.x, y: point.y - origin.y)
        return insertionIndex(manager.characterIndex(for: local, in: container, fractionOfDistanceBetweenInsertionPoints: nil))
    }

    private func insertionIndex(_ index: Int) -> Int {
        guard index < storage.length else { return storage.length }
        return (storage.string as NSString).rangeOfComposedCharacterSequence(at: index).location
    }
}

/// Non-interactive transparent overlay above `TerminalMetalHostView` that renders IME marked text
/// while Metal stays active, avoiding full-viewport Metal ↔ CoreGraphics fallback flashes on each
/// CJK composition / commit cycle.
final class TerminalPreeditOverlayView: NSView {
    struct PaintState {
        let layout: PreeditLayout
        let selection: NSRange
        let selectionColor: NSColor
        let selectionForeground: NSColor
        let caretColor: NSColor
        let fontSmoothing: Bool
    }

    private var paintState: PaintState?

    override init(frame: NSRect = .zero) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = CGColor.clear
        layer?.isOpaque = false
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unsupported") }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func isAccessibilityHidden() -> Bool { true }
    override var acceptsFirstResponder: Bool { false }

    func update(_ state: PaintState?) {
        guard let state else {
            clear()
            return
        }
        paintState = state
        if isHidden { isHidden = false }
        needsDisplay = true
    }

    func clear() {
        paintState = nil
        if !isHidden { isHidden = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.clear.setFill()
        dirtyRect.fill(using: .copy)
        guard let state = paintState else { return }
        NSGraphicsContext.current?.cgContext.setShouldSmoothFonts(state.fontSmoothing)
        state.layout.draw(
            selection: state.selection,
            selectionColor: state.selectionColor,
            selectionForeground: state.selectionForeground,
            caretColor: state.caretColor
        )
    }
}
