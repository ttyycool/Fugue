import AppKit
import SwiftUI

/// A private text document for the transient picker. Initial focus establishes
/// a caret at zero synchronously, before any user key can be delivered.
struct ThemePickerHexField: NSViewRepresentable {
    @Binding var text: String
    let label: String
    let cancel: () -> Void
    func makeNSView(context: Context) -> ThemePickerHexView { ThemePickerHexView() }
    func updateNSView(_ view: ThemePickerHexView, context: Context) {
        view.configure(text: text, label: label, change: { text = $0 }, cancel: cancel)
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ThemePickerHexView, context: Context) -> CGSize? {
        CGSize(width: 65, height: 22)
    }
    static func dismantleNSView(_ view: ThemePickerHexView, coordinator: ()) { view.retire() }
}

final class ThemePickerHexView: NSView, NSTextViewDelegate {
    let editor = ThemePickerHexTextView()
    private let scroll = NSScrollView()
    private let ring = CALayer()
    private var change: ((String) -> Void)?, cancel: (() -> Void)?
    private var lastPublishedText = ""
    private var keyObserver: NSObjectProtocol?
    private var retired = false, initialSelectionApplied = false
    override var isFlipped: Bool { true }
    fileprivate var presentationEligible: Bool { !retired && window != nil && !isHiddenOrHasHiddenAncestor }
    override func hitTest(_ point: NSPoint) -> NSView? { presentationEligible ? super.hitTest(point) : nil }
    override func isAccessibilityHidden() -> Bool { !presentationEligible || super.isAccessibilityHidden() }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 5
        layer?.borderWidth = 1
        ring.cornerRadius = 8
        ring.borderWidth = 3
        ring.isHidden = true
        layer?.addSublayer(ring)
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = false
        scroll.hasHorizontalScroller = false
        editor.owner = self
        editor.delegate = self
        editor.isRichText = false
        editor.importsGraphics = false
        editor.isEditable = true
        editor.isSelectable = true
        editor.allowsUndo = true
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.isContinuousSpellCheckingEnabled = false
        editor.smartInsertDeleteEnabled = false
        editor.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        editor.drawsBackground = false
        editor.textColor = .labelColor
        editor.insertionPointColor = .labelColor
        editor.textContainerInset = .zero
        editor.textContainer?.lineFragmentPadding = 0
        editor.textContainer?.maximumNumberOfLines = 1
        editor.textContainer?.lineBreakMode = .byClipping
        editor.textContainer?.widthTracksTextView = false
        editor.textContainer?.containerSize = NSSize(width: 1_000_000, height: 13)
        editor.isHorizontallyResizable = true
        editor.isVerticallyResizable = false
        editor.maxSize = NSSize(width: 1_000_000, height: 13)
        editor.setAccessibilityIdentifier("fugue-theme-picker-hex")
        scroll.documentView = editor
        addSubview(scroll)
        paint()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is unsupported") }
    deinit { if let keyObserver { NotificationCenter.default.removeObserver(keyObserver) } }
    func configure(text: String, label: String, change: @escaping (String) -> Void, cancel: @escaping () -> Void) {
        guard !retired else { return }
        self.change = change
        self.cancel = cancel
        editor.setAccessibilityLabel("Hex value for " + label)
        if !editor.hasMarkedText(), editor.string != text {
            let selected = editor.selectedRange()
            editor.string = text
            let length = (text as NSString).length
            let location = min(length, selected.location)
            editor.setSelectedRange(NSRange(location: location, length: min(selected.length, length - location)))
        }
        lastPublishedText = text
        paint()
    }
    private func paint() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.textBackgroundColor.cgColor
            layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.45).cgColor
            ring.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.55).cgColor
        }
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        paint()
    }
    override func layout() {
        super.layout()
        scroll.frame = NSRect(x: 5, y: (bounds.height - 13) / 2, width: max(0, bounds.width - 10), height: 13)
        editor.minSize = NSSize(width: scroll.contentSize.width, height: 13)
        if editor.frame.width < scroll.contentSize.width || editor.frame.height != 13 {
            editor.setFrameSize(NSSize(width: max(editor.frame.width, scroll.contentSize.width), height: 13))
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ring.frame = bounds.insetBy(dx: -3, dy: -3)
        CATransaction.commit()
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let keyObserver {
            NotificationCenter.default.removeObserver(keyObserver)
            self.keyObserver = nil
        }
        guard !retired, let window else { return }
        keyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main
        ) { [weak self] _ in self?.focusInitially() }
        focusInitially()
    }
    private func focusInitially() {
        guard !retired, !initialSelectionApplied, window?.isKeyWindow == true, !isHiddenOrHasHiddenAncestor else {
            return
        }
        window?.makeFirstResponder(editor)
    }
    fileprivate func didFocus() {
        guard !retired else { return }
        if !initialSelectionApplied {
            initialSelectionApplied = true
            editor.setSelectedRange(NSRange(location: 0, length: 0))
        }
        ring.isHidden = false
    }
    fileprivate func didResign() { ring.isHidden = true }
    fileprivate var inputAdmitted: Bool {
        !retired && NSApp.isActive && window?.isKeyWindow == true && window?.firstResponder === editor
            && !isHiddenOrHasHiddenAncestor
    }
    func textDidChange(_ notification: Notification) {
        guard inputAdmitted, notification.object as? NSTextView === editor, !editor.hasMarkedText() else { return }
        publishCurrentText()
    }
    fileprivate func publishCurrentText() {
        guard inputAdmitted, editor.string != lastPublishedText else { return }
        lastPublishedText = editor.string
        change?(editor.string)
    }
    func undoManager(for view: NSTextView) -> UndoManager? { !retired && view === editor ? editor.undoManager : nil }
    func textView(_ textView: NSTextView, doCommandBy command: Selector) -> Bool {
        guard inputAdmitted, textView === editor else { return false }
        switch command {
        case #selector(NSResponder.cancelOperation(_:)):
            cancel?()
            return true
        case #selector(NSResponder.insertNewline(_:)): return true
        case #selector(NSResponder.insertTab(_:)):
            window?.selectNextKeyView(nil)
            return true
        case #selector(NSResponder.insertBacktab(_:)):
            window?.selectPreviousKeyView(nil)
            return true
        default: return false
        }
    }
    func retire() {
        guard !retired else { return }
        retired = true
        change = nil
        cancel = nil
        editor.delegate = nil
        editor.undoManager?.removeAllActions()
        if let keyObserver {
            NotificationCenter.default.removeObserver(keyObserver)
            self.keyObserver = nil
        }
        if window?.firstResponder === editor { window?.makeFirstResponder(nil) }
        editor.owner = nil
        ring.isHidden = true
    }
}

/// Typed AppKit undo/redo selectors backed by `@objc(undo:)` / `@objc(redo:)`,
/// avoiding stringly-typed `Selector(("undo:"))` compiler warnings.
enum NativeEditingSelectors {
    static let undo = #selector(ThemePickerHexTextView.performPrivateUndo(_:))
    static let redo = #selector(ThemePickerHexTextView.performPrivateRedo(_:))
}

final class ThemePickerHexTextView: NSTextView {
    fileprivate weak var owner: ThemePickerHexView?
    private let localUndo = UndoManager()
    override var undoManager: UndoManager? { localUndo }
    @objc(undo:) func performPrivateUndo(_ sender: Any?) {
        guard owner?.inputAdmitted == true, localUndo.canUndo else { return }
        breakUndoCoalescing()
        localUndo.undo()
        owner?.publishCurrentText()
    }
    @objc(redo:) func performPrivateRedo(_ sender: Any?) {
        guard owner?.inputAdmitted == true, localUndo.canRedo else { return }
        breakUndoCoalescing()
        localUndo.redo()
        owner?.publishCurrentText()
    }
    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == NativeEditingSelectors.undo { return owner?.inputAdmitted == true && localUndo.canUndo }
        if item.action == NativeEditingSelectors.redo { return owner?.inputAdmitted == true && localUndo.canRedo }
        return super.validateUserInterfaceItem(item)
    }
    override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == NativeEditingSelectors.undo || menuItem.action == NativeEditingSelectors.redo {
            return validateUserInterfaceItem(menuItem)
        }
        return super.validateMenuItem(menuItem)
    }
    override var acceptsFirstResponder: Bool { owner?.presentationEligible == true && super.acceptsFirstResponder }
    override var canBecomeKeyView: Bool { owner?.presentationEligible == true && super.canBecomeKeyView }
    override func isAccessibilityHidden() -> Bool {
        owner?.presentationEligible != true || super.isAccessibilityHidden()
    }
    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { owner?.didFocus() }
        return accepted
    }
    override func resignFirstResponder() -> Bool {
        let accepted = super.resignFirstResponder()
        if accepted { owner?.didResign() }
        return accepted
    }
}
