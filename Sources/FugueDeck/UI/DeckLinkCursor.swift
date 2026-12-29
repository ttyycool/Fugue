import AppKit
import SwiftUI

/// The pointing hand over the links inside a `Text` (a web address, a file path in `code`).
/// SwiftUI draws them in the text's own view and keeps its arrow or I-beam over them, so nothing
/// said where a click would open something. The text is laid out again with TextKit at the
/// view's width to find the character under the pointer; a text without links costs nothing.
///
/// The cursor is set, not asked for with `pointerStyle(.link)`: the row under the pointer has
/// its text selectable, and the selection's text view sets the I-beam over the whole text,
/// which won over the pointer style (seen live: the I-beam over a link). So on every move over
/// a link the hand is set, and again once the move is handled, after the text view's I-beam.
///
/// The link under the pointer is also what a right-click opens the menu of (`DeckLinkHover`,
/// `DeckLinkContextMenu`).
struct DeckLinkCursorModifier: ViewModifier {
    let layout: DeckLinkLayout?

    @Environment(\.lineSpacing) private var lineSpacing
    @Environment(\.deckTextSelectable) private var selectable
    /// A conversation's message text, which always selects (and shows the I-beam).
    @Environment(\.deckMessageSelectionScope) private var selectionScope
    @State private var overLink = false
    /// The link under the pointer, for its right-click menu. Not state: nothing draws it.
    @State private var hovered = DeckHoveredLink()
    @State private var width: CGFloat = 0

    func body(content: Content) -> some View {
        if let layout {
            content
                .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { width = $0 }
                .onContinuousHover(coordinateSpace: .local) { phase in
                    let link: URL?
                    switch phase {
                    case .active(let point):
                        link = layout.link(at: point, width: width, lineSpacing: lineSpacing)
                    case .ended:
                        link = nil
                    }
                    let now = link != nil
                    hovered.update(link)
                    if now {
                        Self.showHand()
                    } else if overLink {
                        // Off the link: what the text shows elsewhere, until AppKit next sets it.
                        ((selectable || selectionScope != nil) && phase != .ended ? NSCursor.iBeam : NSCursor.arrow).set()
                    }
                    if now != overLink { overLink = now }
                }
                .onDisappear {
                    if overLink { NSCursor.arrow.set() }
                    hovered.update(nil)
                }
        } else {
            content
        }
    }

    static func showHand() {
        NSCursor.pointingHand.set()
        DispatchQueue.main.async { NSCursor.pointingHand.set() }
    }
}

/// The link one text has under the pointer, told to `DeckLinkHover` when it changes.
@MainActor
final class DeckHoveredLink {
    private var url: URL?

    func update(_ link: URL?) {
        if let link {
            // Every move: where the pointer is matters for the right-click that follows.
            DeckLinkHover.enter(link)
        } else if let url {
            DeckLinkHover.leave(url)
        }
        url = link
    }
}

/// The text of a `Text` with AppKit fonts, for finding which character is where. Fonts follow
/// what `DeckMarkdownView` gives each run: monospaced for `code`, semibold for strong text.
final class DeckLinkLayout {
    private let storage: NSTextStorage
    private let manager = NSLayoutManager()
    private let container = NSTextContainer()
    private let linkRanges: [(range: NSRange, url: URL)]
    private var laidOut: (width: CGFloat, lineSpacing: CGFloat)?

    /// Nil when the text has no links, so the view adds nothing.
    init?(_ attributed: AttributedString, fontSize: CGFloat, weight: NSFont.Weight) {
        var ranges: [(range: NSRange, url: URL)] = []
        let result = NSMutableAttributedString()
        for run in attributed.runs {
            let text = String(attributed[run.range].characters)
            let intent = run.inlinePresentationIntent ?? []
            let font: NSFont = intent.contains(.code)
                ? .monospacedSystemFont(ofSize: max(11.5, fontSize - 1.3), weight: .regular)
                : .systemFont(ofSize: fontSize, weight: intent.contains(.stronglyEmphasized) ? .semibold : weight)
            let start = result.length
            result.append(NSAttributedString(string: text, attributes: [.font: font]))
            if let url = run.link {
                ranges.append((NSRange(location: start, length: result.length - start), url))
            }
        }
        guard !ranges.isEmpty else { return nil }
        linkRanges = ranges
        storage = NSTextStorage(attributedString: result)
        container.lineFragmentPadding = 0
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
    }

    /// The link under `point` (in the text view's own coordinates), if any.
    func link(at point: CGPoint, width: CGFloat, lineSpacing: CGFloat) -> URL? {
        guard width > 0 else { return nil }
        if laidOut?.width != width || laidOut?.lineSpacing != lineSpacing {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = lineSpacing
            storage.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: storage.length))
            container.size = NSSize(width: width, height: .greatestFiniteMagnitude)
            manager.ensureLayout(for: container)
            laidOut = (width, lineSpacing)
        }
        var fraction: CGFloat = 0
        let glyph = manager.glyphIndex(for: point, in: container, fractionOfDistanceThroughGlyph: &fraction)
        guard glyph < manager.numberOfGlyphs else { return nil }
        // The nearest glyph is returned even far from it: the point must be on the glyph itself.
        let rect = manager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
        guard rect.insetBy(dx: -1, dy: -1).contains(point) else { return nil }
        let index = manager.characterIndexForGlyph(at: glyph)
        return linkRanges.first { NSLocationInRange(index, $0.range) }?.url
    }
}

/// The arrow over controls next to a text view: the text view sets the I-beam when the pointer
/// enters it and nothing sets it back when the pointer moves on to SwiftUI buttons below it
/// (seen live: the I-beam over the composer's `+`, model picker and stop button). So every move
/// over the controls sets the arrow, and again after AppKit's own cursor update.
struct DeckArrowCursorModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                if case .active = phase {
                    NSCursor.arrow.set()
                    DispatchQueue.main.async { NSCursor.arrow.set() }
                }
            }
    }
}

extension View {
    /// Keeps the arrow over these controls, whatever cursor a neighbouring text view left.
    func deckArrowCursor() -> some View {
        modifier(DeckArrowCursorModifier())
    }

    /// The pointing hand over the links of the attributed string this `Text` shows.
    func deckLinkCursor(_ layout: DeckLinkLayout?) -> some View {
        modifier(DeckLinkCursorModifier(layout: layout))
    }
}

