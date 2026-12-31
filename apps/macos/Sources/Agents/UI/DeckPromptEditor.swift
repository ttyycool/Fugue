import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Native AppKit multi-line editor backing the floating glass composer:
/// - Sends with `Enter` or `Command+Enter` according to `sendShortcut` (respects active CJK IME composition cleanly)
/// - `Shift+Enter` or `Option+Enter` inserts a newline (and plain `Enter` inserts a newline in `commandEnter` mode)
/// - `Up/Down/Tab/Escape` delegates to composer autocomplete, prompt history, and agent interrupt
public struct DeckPromptEditor: NSViewRepresentable {
    @Binding var text: String
    @Binding var measuredHeight: CGFloat
    let placeholder: String
    let palette: DeckPalette
    let minHeight: CGFloat
    let maxHeight: CGFloat
    let focusRequestCount: Int
    let sendShortcut: DeckSendShortcut
    /// ⌘V or a drop with files or image data: true when they were attached, so nothing is
    /// pasted as text.
    let onPasteAttachments: (NSPasteboard) -> Bool

    /// Plain Return while an inline autocomplete list (`/` or `@`) is open: accepts the highlighted
    /// entry and returns true so it neither sends nor inserts a newline.
    let onAcceptCompletion: () -> Bool
    let onSubmit: () -> Void
    let onArrowUp: () -> Bool
    let onArrowDown: () -> Bool
    let onTab: () -> Bool
    let onEscape: () -> Bool

    public init(
        text: Binding<String>,
        measuredHeight: Binding<CGFloat>,
        placeholder: String,
        palette: DeckPalette,
        minHeight: CGFloat = 54,
        maxHeight: CGFloat = 208,
        focusRequestCount: Int = 0,
        sendShortcut: DeckSendShortcut = .enter,
        onPasteAttachments: @escaping (NSPasteboard) -> Bool = { _ in false },
        onAcceptCompletion: @escaping () -> Bool = { false },
        onSubmit: @escaping () -> Void,
        onArrowUp: @escaping () -> Bool = { false },
        onArrowDown: @escaping () -> Bool = { false },
        onTab: @escaping () -> Bool = { false },
        onEscape: @escaping () -> Bool = { false }
    ) {
        self._text = text
        self._measuredHeight = measuredHeight
        self.placeholder = placeholder
        self.palette = palette
        self.minHeight = minHeight
        self.maxHeight = maxHeight
        self.focusRequestCount = focusRequestCount
        self.sendShortcut = sendShortcut
        self.onPasteAttachments = onPasteAttachments
        self.onAcceptCompletion = onAcceptCompletion
        self.onSubmit = onSubmit
        self.onArrowUp = onArrowUp
        self.onArrowDown = onArrowDown
        self.onTab = onTab
        self.onEscape = onEscape
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    public func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder

        let textView = DeckSubmitNSTextView()
        textView.delegate = context.coordinator
        textView.coordinator = context.coordinator
        textView.isRichText = false
        textView.importsGraphics = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.allowsUndo = true
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 2, height: 6)
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]

        applyAppearance(to: textView)
        context.coordinator.appliedDarkAppearance = palette.isDark
        textView.string = text
        Self.applyParagraphStyle(to: textView)
        textView.placeholderText = placeholder

        scrollView.documentView = textView
        // Files and images dragged from Finder or a browser become attachments.
        textView.registerForDraggedTypes(DeckSubmitNSTextView.attachmentTypes)
        context.coordinator.textView = textView
        DispatchQueue.main.async {
            context.coordinator.recalculateHeight()
        }
        return scrollView
    }

    public func updateNSView(_ nsView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = context.coordinator.textView else { return }

        // Deck refreshes this view for many reasons while the user types. During an input method
        // composition (pinyin and the like) the uncommitted text is "marked"; replacing the string
        // or resetting the font and colours of the text storage then throws the composition
        // away. Leave the text view alone until the composition is committed.
        guard !textView.hasMarkedText() else { return }

        if textView.string != text {
            textView.string = text
            Self.applyParagraphStyle(to: textView)
            textView.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
            context.coordinator.recalculateHeight()
        }
        if textView.placeholderText != placeholder {
            textView.placeholderText = placeholder
            textView.needsDisplay = true
        }
        if context.coordinator.appliedDarkAppearance != palette.isDark {
            context.coordinator.appliedDarkAppearance = palette.isDark
            applyAppearance(to: textView)
            Self.applyParagraphStyle(to: textView)
            textView.needsDisplay = true
        }

        if context.coordinator.lastFocusCount != focusRequestCount {
            context.coordinator.lastFocusCount = focusRequestCount
            DispatchQueue.main.async {
                textView.window?.makeFirstResponder(textView)
            }
        }
    }

    /// Lines a little apart, like t3code's `leading-relaxed`.
    static let paragraphStyle: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 4
        return style
    }()

    private func applyAppearance(to textView: DeckSubmitNSTextView) {
        let fg = NSColor(palette.fg)
        let ph = NSColor(palette.fgTertiary)
        let font = NSFont.systemFont(ofSize: 13.5, weight: .regular)
        textView.font = font
        textView.textColor = fg
        textView.insertionPointColor = NSColor(palette.accent)
        textView.placeholderColor = ph
        textView.defaultParagraphStyle = Self.paragraphStyle
        textView.typingAttributes = [
            .font: font,
            .foregroundColor: fg,
            .paragraphStyle: Self.paragraphStyle
        ]
    }

    /// Text set from outside (history, a restored draft) does not take the typing attributes:
    /// give it the line spacing. Callers make sure no input-method composition is under way.
    static func applyParagraphStyle(to textView: NSTextView) {
        guard let storage = textView.textStorage, storage.length > 0 else { return }
        storage.addAttribute(.paragraphStyle, value: paragraphStyle, range: NSRange(location: 0, length: storage.length))
    }

    public final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: DeckPromptEditor
        weak var textView: DeckSubmitNSTextView?
        var lastFocusCount: Int = 0
        /// The theme the text view's font and colours were set for.
        var appliedDarkAppearance: Bool?

        init(_ parent: DeckPromptEditor) {
            self.parent = parent
            self.lastFocusCount = parent.focusRequestCount
        }

        public func textDidChange(_ notification: Notification) {
            guard let tv = textView else { return }
            let newStr = tv.string
            if parent.text != newStr {
                parent.text = newStr
            }
            tv.needsDisplay = true
            recalculateHeight()
        }

        func recalculateHeight() {
            guard let tv = textView,
                  let container = tv.textContainer,
                  let layoutManager = tv.layoutManager else { return }
            layoutManager.ensureLayout(for: container)
            let used = layoutManager.usedRect(for: container).size.height + tv.textContainerInset.height * 2
            let clamped = min(max(used, parent.minHeight), parent.maxHeight)
            if abs(parent.measuredHeight - clamped) > 0.5 {
                DispatchQueue.main.async { [weak self] in
                    self?.parent.measuredHeight = clamped
                }
            }
        }

        func isCaretOnFirstLine() -> Bool {
            guard let tv = textView else { return true }
            let sel = tv.selectedRange()
            let ns = tv.string as NSString
            let prefix = ns.substring(to: min(sel.location, ns.length))
            return !prefix.contains("\n")
        }

        func isCaretOnLastLine() -> Bool {
            guard let tv = textView else { return true }
            let sel = tv.selectedRange()
            let ns = tv.string as NSString
            let loc = min(sel.location + sel.length, ns.length)
            let suffix = ns.substring(from: loc)
            return !suffix.contains("\n")
        }
    }
}

public final class DeckSubmitNSTextView: NSTextView {
    weak var coordinator: DeckPromptEditor.Coordinator?
    var placeholderText: String = ""
    var placeholderColor: NSColor = .placeholderTextColor
    /// Where ⌘V reads attachments from; tests give their own pasteboard.
    var pasteboardForPaste: () -> NSPasteboard = { NSPasteboard.general }

    public override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if string.isEmpty && !placeholderText.isEmpty {
            let font = self.font ?? NSFont.systemFont(ofSize: 13.5)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: placeholderColor,
                .paragraphStyle: DeckPromptEditor.paragraphStyle
            ]
            let x = textContainerInset.width + (textContainer?.lineFragmentPadding ?? 0)
            let y = textContainerInset.height
            // Wraps in a narrow window instead of running under the edge.
            let rect = NSRect(x: x, y: y, width: max(0, bounds.width - x * 2), height: max(0, bounds.height - y))
            (placeholderText as NSString).draw(
                with: rect,
                options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                attributes: attrs
            )
        }
    }

    /// ⌘V: files (copied in Finder) and images (a screenshot, an image copied in a browser)
    /// are attached instead of pasted as text; text pastes as usual.
    public override func paste(_ sender: Any?) {
        let pasteboard = pasteboardForPaste()
        if let coord = coordinator, coord.parent.onPasteAttachments(pasteboard) { return }
        if pasteboard.name == .general {
            super.paste(sender)
        } else {
            // A test's own pasteboard: `super.paste` would read the general one.
            _ = readSelection(from: pasteboard)
        }
    }

    /// ⌘V reaches `paste(_:)` only through Edit ▸ Paste, which AppKit enables by asking the
    /// first responder. A plain-text view says no to a clipboard holding only an image (a
    /// screenshot is PNG alone, an `NSImage` TIFF alone), so the key did nothing at all. It is
    /// enabled for files and image data too; whether they can be attached here is for `paste`
    /// to say (a conversation on another host shows why not).
    public override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        guard item.action == #selector(paste(_:)) else { return super.validateUserInterfaceItem(item) }
        guard isEditable else { return false }
        let pasteboard = pasteboardForPaste()
        if Self.carriesAttachments(pasteboard) { return true }
        if pasteboard.name == .general { return super.validateUserInterfaceItem(item) }
        return pasteboard.availableType(from: readablePasteboardTypes) != nil
    }

    public override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(paste(_:)) { return validateUserInterfaceItem(menuItem) }
        return super.validateMenuItem(menuItem)
    }

    public override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        if let coord = coordinator, DeckSubmitNSTextView.carriesAttachments(sender.draggingPasteboard),
           coord.parent.onPasteAttachments(sender.draggingPasteboard) {
            window?.makeFirstResponder(self)
            return true
        }
        return super.performDragOperation(sender)
    }

    /// A drop of files or images anywhere on the composer's box (`DeckComposerDropView`, which
    /// lies over this editor too): attached as a drop here is; when nothing can be attached (a
    /// conversation on another host says why) the paths go in as text, at the caret.
    func takeDrop(_ pasteboard: NSPasteboard) -> Bool {
        guard Self.carriesAttachments(pasteboard), isEditable else { return false }
        if let coord = coordinator, coord.parent.onPasteAttachments(pasteboard) {
            window?.makeFirstResponder(self)
            return true
        }
        window?.makeFirstResponder(self)
        return readSelection(from: pasteboard)
    }

    public override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        if DeckSubmitNSTextView.carriesAttachments(sender.draggingPasteboard) { return .copy }
        return super.draggingEntered(sender)
    }

    public override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        if DeckSubmitNSTextView.carriesAttachments(sender.draggingPasteboard) { return .copy }
        return super.draggingUpdated(sender)
    }

    /// What a pasteboard holding files or image data has: a file URL, or an image in any of the
    /// kinds `DeckAttachments.pastedPNG` reads.
    static let attachmentTypes: [NSPasteboard.PasteboardType] = [
        .fileURL, .png, .tiff,
        NSPasteboard.PasteboardType(UTType.jpeg.identifier), NSPasteboard.PasteboardType(UTType.heic.identifier)
    ]

    /// A paste or drag of files or image data, not of text alone.
    static func carriesAttachments(_ pasteboard: NSPasteboard) -> Bool {
        pasteboard.availableType(from: attachmentTypes) != nil
    }

    /// ⌘+Return / ⌘+Keypad Enter arrives through `performKeyEquivalent` first in AppKit; handle
    /// it here while this editor is first responder (and not composing with an IME) so it sends
    /// reliably without falling through to a system beep or double-submitting in `keyDown`.
    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard let coord = coordinator,
              window?.firstResponder === self,
              event.type == .keyDown else {
            return super.performKeyEquivalent(with: event)
        }
        let mods = event.modifierFlags.intersection([.shift, .control, .option, .command])
        if mods == .command,
           coord.parent.sendShortcut.composerReturnAction(
               keyCode: event.keyCode,
               modifiers: event.modifierFlags,
               hasMarkedText: hasMarkedText()
           ) == .submit {
            coord.parent.onSubmit()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    public override func keyDown(with event: NSEvent) {
        guard let coord = coordinator else {
            super.keyDown(with: event)
            return
        }

        // Respect active IME marked text (Pinyin / Japanese conversion)
        if hasMarkedText() {
            super.keyDown(with: event)
            return
        }

        // Only the keys a person holds: arrow keys come with `.numericPad` and `.function`, and
        // Caps Lock adds its own flag, which made Up and Down skip the `/` and `@` lists.
        let mods = event.modifierFlags.intersection([.shift, .control, .option, .command])

        switch event.keyCode {
        case 53: // Escape
            if coord.parent.onEscape() { return }

        case 48: // Tab
            if mods.isEmpty && coord.parent.onTab() { return }

        case 126: // Arrow Up
            if mods.isEmpty && (coord.parent.text.isEmpty || coord.isCaretOnFirstLine()) {
                if coord.parent.onArrowUp() { return }
            }

        case 125: // Arrow Down
            if mods.isEmpty && (coord.parent.text.isEmpty || coord.isCaretOnLastLine()) {
                if coord.parent.onArrowDown() { return }
            }

        case 36, 76: // Return / Keypad Enter
            if mods.isEmpty && coord.parent.onAcceptCompletion() {
                return
            }
            switch coord.parent.sendShortcut.composerReturnAction(
                keyCode: event.keyCode,
                modifiers: event.modifierFlags,
                hasMarkedText: false
            ) {
            case .insertNewline:
                super.insertNewline(nil)
                return
            case .submit:
                coord.parent.onSubmit()
                return
            case .passThrough:
                break
            }

        default:
            break
        }

        super.keyDown(with: event)
    }
}
