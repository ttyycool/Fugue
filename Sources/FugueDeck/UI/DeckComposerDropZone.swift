import AppKit
import SwiftUI

/// Files and images dropped anywhere on the composer's box (the rounded card you type in: the
/// editor, its padding, the empty space under a short text, the quotes and chips rows, the bottom
/// row with +, the model picker, Plan and send) go to the composer, exactly as a drop on its
/// editor does: attachments, or their paths as text where the conversation takes none. The rest
/// of the chat column (the conversation, the header, the new conversation's headline) takes no
/// drops. While such a drag is over the box, a drop target in the box's rounded shape covers it.
///
/// AppKit hands a drag to the topmost view registered for one of its types and does not ask
/// `hitTest(_:)` for it (`-[NSView _hitTest:dragTypes:]`). So this view lies over the box, takes
/// no mouse events, and is registered only for files and image data: those drags come here
/// wherever they are over the box, and clicks and text drags still reach the editor and the
/// controls under it. The drag lives in the view; nothing in the store changes until the drop,
/// so the conversation's rows are not refreshed by it.
struct DeckComposerDropZone: NSViewRepresentable {
    let palette: DeckPalette
    let cornerRadius: CGFloat

    func makeNSView(context: Context) -> DeckComposerDropView {
        let view = DeckComposerDropView()
        view.cornerRadius = cornerRadius
        view.apply(palette)
        return view
    }

    func updateNSView(_ nsView: DeckComposerDropView, context: Context) {
        nsView.cornerRadius = cornerRadius
        nsView.apply(palette)
    }
}

final class DeckComposerDropView: NSView {
    static let label = "松开以添加附件"

    /// Whether a drag the composer would take is over the box (the drop target is shown).
    private(set) var isTargeted = false

    /// The box's corner radius: the target follows its rounded shape.
    var cornerRadius: CGFloat = 16 {
        didSet { if cornerRadius != oldValue { needsLayout = true } }
    }

    private let veil = CALayer()
    private let outline = CAShapeLayer()
    private let badge = NSView()
    private let icon = NSImageView()
    private let text = NSTextField(labelWithString: DeckComposerDropView.label)
    private var appliedDark: Bool?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        registerForDraggedTypes(DeckSubmitNSTextView.attachmentTypes)
        setAccessibilityElement(false)

        outline.lineWidth = 1.5
        outline.lineDashPattern = [6, 4]
        layer?.addSublayer(veil)
        layer?.addSublayer(outline)

        // A compact capsule: the box can be as short as two lines and its bottom row.
        badge.wantsLayer = true
        badge.layer?.borderWidth = 1
        badge.layer?.shadowOffset = CGSize(width: 0, height: -1)
        badge.layer?.shadowRadius = 4
        icon.image = NSImage(systemSymbolName: "paperclip", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11.5, weight: .semibold))
        text.font = .systemFont(ofSize: 12.5, weight: .medium)
        text.lineBreakMode = .byTruncatingTail
        let row = NSStackView(views: [icon, text])
        row.orientation = .horizontal
        row.spacing = 5
        row.alignment = .centerY
        row.translatesAutoresizingMaskIntoConstraints = false
        badge.addSubview(row)
        badge.translatesAutoresizingMaskIntoConstraints = false
        addSubview(badge)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: badge.leadingAnchor, constant: 11),
            row.trailingAnchor.constraint(equalTo: badge.trailingAnchor, constant: -11),
            row.topAnchor.constraint(equalTo: badge.topAnchor, constant: 5),
            row.bottomAnchor.constraint(equalTo: badge.bottomAnchor, constant: -5),
            badge.centerXAnchor.constraint(equalTo: centerXAnchor),
            badge.centerYAnchor.constraint(equalTo: centerYAnchor),
            badge.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -24),
        ])
        showTarget(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Mouse events go to the editor and the controls under it; only drags of files and images
    /// stop here.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override var isFlipped: Bool { true }

    func apply(_ palette: DeckPalette) {
        guard appliedDark != palette.isDark else { return }
        appliedDark = palette.isDark
        let accent = NSColor(palette.accent)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        veil.backgroundColor = NSColor(palette.composerBg).withAlphaComponent(palette.isDark ? 0.8 : 0.82)
            .blended(withFraction: palette.isDark ? 0.1 : 0.06, of: accent)?.cgColor
        outline.strokeColor = accent.withAlphaComponent(palette.isDark ? 0.8 : 0.7).cgColor
        outline.fillColor = accent.withAlphaComponent(palette.isDark ? 0.06 : 0.04).cgColor
        badge.layer?.backgroundColor = NSColor(palette.raisedBg).cgColor
        badge.layer?.borderColor = NSColor(palette.borderStrong).cgColor
        badge.layer?.shadowColor = NSColor.black.cgColor
        badge.layer?.shadowOpacity = palette.isDark ? 0.4 : 0.1
        CATransaction.commit()
        icon.contentTintColor = accent
        text.textColor = NSColor(palette.fg)
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.cornerRadius = cornerRadius
        veil.frame = bounds
        outline.frame = bounds
        // The dashed line lies on the box's own hairline border, along its corners.
        let inset = outline.lineWidth / 2
        let rect = bounds.insetBy(dx: inset, dy: inset)
        let radius = max(0, min(cornerRadius - inset, rect.width / 2, rect.height / 2))
        outline.path = rect.width > 0 && rect.height > 0
            ? CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil) : nil
        badge.layer?.cornerRadius = badge.bounds.height / 2
        CATransaction.commit()
    }

    private func showTarget(_ shown: Bool) {
        isTargeted = shown
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.12)
        veil.isHidden = !shown
        outline.isHidden = !shown
        CATransaction.commit()
        badge.isHidden = !shown
    }

    /// The editor the drag in progress goes to, found when it enters.
    private weak var dragEditor: DeckSubmitNSTextView?

    /// The box's editor: the one under this view. Looked up once per drag, not on every move.
    func findComposerEditor() -> DeckSubmitNSTextView? {
        guard let window, let root = window.contentView else { return nil }
        let zone = convert(bounds, to: nil)
        var found: DeckSubmitNSTextView?
        func walk(_ view: NSView) {
            guard found == nil, !view.isHidden else { return }
            if let editor = view as? DeckSubmitNSTextView, editor.isEditable,
               zone.intersects(editor.convert(editor.bounds, to: nil)) {
                found = editor
                return
            }
            view.subviews.forEach(walk)
        }
        walk(root)
        return found
    }

    private func operation(for sender: NSDraggingInfo) -> NSDragOperation {
        guard DeckSubmitNSTextView.carriesAttachments(sender.draggingPasteboard), dragEditor != nil else { return [] }
        return .copy
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        dragEditor = DeckSubmitNSTextView.carriesAttachments(sender.draggingPasteboard) ? findComposerEditor() : nil
        let op = operation(for: sender)
        showTarget(!op.isEmpty)
        return op
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        let op = operation(for: sender)
        if isTargeted == op.isEmpty { showTarget(!op.isEmpty) }
        return op
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        showTarget(false)
        dragEditor = nil
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        if isTargeted { showTarget(false) }
        dragEditor = nil
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        !operation(for: sender).isEmpty
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        showTarget(false)
        // The composer may have changed under the drag (a tab switched meanwhile).
        guard let editor = dragEditor?.window === window ? dragEditor : findComposerEditor() else { return false }
        dragEditor = nil
        return editor.takeDrop(sender.draggingPasteboard)
    }

    override func concludeDragOperation(_ sender: NSDraggingInfo?) {
        showTarget(false)
    }
}
