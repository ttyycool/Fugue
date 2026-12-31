import AppKit
import SwiftUI

extension NSTextField {
    /// Replaces the field's text and clears any active IME marked-text composition,
    /// placing the insertion point at the end of `text`.
    func setTextClearingIME(_ text: String) {
        let editor = currentEditor() as? NSTextView
        let hadMarked = editor?.hasMarkedText() == true
        editor?.unmarkText()
        if hadMarked {
            editor?.inputContext?.discardMarkedText()
        }
        editor?.string = text
        editor?.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
        stringValue = text
    }
}

/// Shared `QueryTextField` subclass backing SwiftUI query, filter, and inline-rename fields.
final class AppKitQueryTextField: QueryTextField {
    enum InitialFocusPolicy {
        case none
        case immediateOnWindowAttach
        case asyncOnWindowAttach
        case onRequest(() -> Bool)
        case onRequestSelectingAll(() -> Bool)
    }

    var initialFocusPolicy: InitialFocusPolicy = .none
    var hasConfiguredAppearance = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { return }
        switch initialFocusPolicy {
        case .none:
            break
        case .immediateOnWindowAttach:
            if presentationEligible() {
                window.makeFirstResponder(self)
            }
        case .asyncOnWindowAttach:
            DispatchQueue.main.async { [weak self] in
                guard let self, let window = self.window else { return }
                _ = window.makeFirstResponder(self)
            }
        case .onRequest(let consume):
            if consume() {
                window.makeFirstResponder(self)
            }
        case .onRequestSelectingAll:
            claimRequestedSelectAllFocusIfNeeded()
        }
    }

    func claimRequestedSelectAllFocusIfNeeded() {
        guard case .onRequestSelectingAll(let consume) = initialFocusPolicy,
              window != nil, consume() else { return }
        _ = focusAndActivateInputContext(selectAll: true)
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window, self.presentationEligible() else { return }
            let editor = self.currentEditor() as? NSTextView
            let alreadyFocused = editor != nil && window.firstResponder === editor
            _ = self.focusAndActivateInputContext(selectAll: !alreadyFocused)
        }
    }
}

/// Configurable single-line AppKit text field bridging `QueryTextField` into SwiftUI.
/// Unifies the command palette search, sidebar filter, inline session rename, and session popup fields.
struct AppKitQueryField: NSViewRepresentable {
    enum PlaceholderStyle {
        case plain
        case foregroundAlpha(CGFloat)
        case tertiary
    }

    let text: String
    let onTextChange: (String) -> Void
    let dark: Bool
    let font: NSFont
    let placeholder: String
    var placeholderStyle: PlaceholderStyle = .plain
    let accessibilityLabel: String
    let accessibilityIdentifier: String
    var initialFocus: AppKitQueryTextField.InitialFocusPolicy = .none
    var preserveTextWhileFocused: Bool = false
    var resetTextWhenInactive: Bool = true
    var commitMarkedTextOnEndEditing: Bool = false
    var guardNewlineOnMarkedText: Bool = false
    var discardMarkedTextOnCancel: Bool = false
    var shouldRefreshAppearance: Bool = true
    var active: () -> Bool = { true }
    var register: ((NSTextField) -> Void)? = nil
    var unregister: ((NSTextField) -> Void)? = nil
    var onMove: ((Int) -> Void)? = nil
    var onSubmit: (() -> Void)? = nil
    var onAlternateSubmit: (() -> Void)? = nil
    var onCancel: (() -> Void)? = nil
    var onComplete: (() -> Bool)? = nil
    var onEndEditing: (() -> Void)? = nil

    @Environment(\.workspaceTheme) private var selectedTheme
    @Environment(\.workspaceInterface) private var interfaceAppearance

    init(
        query: Binding<String>,
        dark: Bool,
        font: NSFont,
        placeholder: String,
        placeholderStyle: PlaceholderStyle = .plain,
        accessibilityLabel: String,
        accessibilityIdentifier: String,
        initialFocus: AppKitQueryTextField.InitialFocusPolicy = .none,
        preserveTextWhileFocused: Bool = false,
        resetTextWhenInactive: Bool = true,
        commitMarkedTextOnEndEditing: Bool = false,
        guardNewlineOnMarkedText: Bool = false,
        discardMarkedTextOnCancel: Bool = false,
        shouldRefreshAppearance: Bool = true,
        active: @escaping () -> Bool = { true },
        register: ((NSTextField) -> Void)? = nil,
        unregister: ((NSTextField) -> Void)? = nil,
        onMove: ((Int) -> Void)? = nil,
        onSubmit: (() -> Void)? = nil,
        onAlternateSubmit: (() -> Void)? = nil,
        onCancel: (() -> Void)? = nil,
        onComplete: (() -> Bool)? = nil,
        onEndEditing: (() -> Void)? = nil
    ) {
        self.text = query.wrappedValue
        self.onTextChange = { query.wrappedValue = $0 }
        self.dark = dark
        self.font = font
        self.placeholder = placeholder
        self.placeholderStyle = placeholderStyle
        self.accessibilityLabel = accessibilityLabel
        self.accessibilityIdentifier = accessibilityIdentifier
        self.initialFocus = initialFocus
        self.preserveTextWhileFocused = preserveTextWhileFocused
        self.resetTextWhenInactive = resetTextWhenInactive
        self.commitMarkedTextOnEndEditing = commitMarkedTextOnEndEditing
        self.guardNewlineOnMarkedText = guardNewlineOnMarkedText
        self.discardMarkedTextOnCancel = discardMarkedTextOnCancel
        self.shouldRefreshAppearance = shouldRefreshAppearance
        self.active = active
        self.register = register
        self.unregister = unregister
        self.onMove = onMove
        self.onSubmit = onSubmit
        self.onAlternateSubmit = onAlternateSubmit
        self.onCancel = onCancel
        self.onComplete = onComplete
        self.onEndEditing = onEndEditing
    }

    init(
        text: String,
        onTextChange: @escaping (String) -> Void,
        dark: Bool,
        font: NSFont,
        placeholder: String,
        placeholderStyle: PlaceholderStyle = .plain,
        accessibilityLabel: String,
        accessibilityIdentifier: String,
        initialFocus: AppKitQueryTextField.InitialFocusPolicy = .none,
        preserveTextWhileFocused: Bool = false,
        resetTextWhenInactive: Bool = true,
        commitMarkedTextOnEndEditing: Bool = false,
        guardNewlineOnMarkedText: Bool = false,
        discardMarkedTextOnCancel: Bool = false,
        shouldRefreshAppearance: Bool = true,
        active: @escaping () -> Bool = { true },
        register: ((NSTextField) -> Void)? = nil,
        unregister: ((NSTextField) -> Void)? = nil,
        onMove: ((Int) -> Void)? = nil,
        onSubmit: (() -> Void)? = nil,
        onAlternateSubmit: (() -> Void)? = nil,
        onCancel: (() -> Void)? = nil,
        onComplete: (() -> Bool)? = nil,
        onEndEditing: (() -> Void)? = nil
    ) {
        self.text = text
        self.onTextChange = onTextChange
        self.dark = dark
        self.font = font
        self.placeholder = placeholder
        self.placeholderStyle = placeholderStyle
        self.accessibilityLabel = accessibilityLabel
        self.accessibilityIdentifier = accessibilityIdentifier
        self.initialFocus = initialFocus
        self.preserveTextWhileFocused = preserveTextWhileFocused
        self.resetTextWhenInactive = resetTextWhenInactive
        self.commitMarkedTextOnEndEditing = commitMarkedTextOnEndEditing
        self.guardNewlineOnMarkedText = guardNewlineOnMarkedText
        self.discardMarkedTextOnCancel = discardMarkedTextOnCancel
        self.shouldRefreshAppearance = shouldRefreshAppearance
        self.active = active
        self.register = register
        self.unregister = unregister
        self.onMove = onMove
        self.onSubmit = onSubmit
        self.onAlternateSubmit = onAlternateSubmit
        self.onCancel = onCancel
        self.onComplete = onComplete
        self.onEndEditing = onEndEditing
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> AppKitQueryTextField {
        let field = AppKitQueryTextField()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = font
        field.cell?.wraps = false
        field.cell?.isScrollable = true
        field.maximumNumberOfLines = 1
        field.setAccessibilityLabel(accessibilityLabel)
        field.setAccessibilityIdentifier(accessibilityIdentifier)
        field.delegate = context.coordinator
        field.presentationEligible = active
        field.initialFocusPolicy = initialFocus
        applyAppearance(to: field)
        if !text.isEmpty {
            field.stringValue = text
        }
        register?(field)
        return field
    }

    func updateNSView(_ field: AppKitQueryTextField, context: Context) {
        context.coordinator.parent = self
        field.presentationEligible = active
        field.initialFocusPolicy = initialFocus
        register?(field)

        if shouldRefreshAppearance || !field.hasConfiguredAppearance {
            applyAppearance(to: field)
        }

        let editor = field.currentEditor() as? NSTextView
        let isEditorFocused = editor != nil && field.window?.firstResponder === editor
        if (!preserveTextWhileFocused || !isEditorFocused),
           editor?.hasMarkedText() != true,
           field.stringValue != text {
            field.stringValue = text
        }
        field.claimRequestedSelectAllFocusIfNeeded()
    }

    static func dismantleNSView(_ field: AppKitQueryTextField, coordinator: Coordinator) {
        coordinator.parent.unregister?(field)
    }

    private func applyAppearance(to field: AppKitQueryTextField) {
        let colors = TerminalTheme(dark: dark, theme: selectedTheme, interface: interfaceAppearance).colors
        field.textColor = NSColor(rgb: colors.foreground)
        switch placeholderStyle {
        case .plain:
            if field.placeholderString != placeholder {
                field.placeholderString = placeholder
            }
        case .foregroundAlpha(let alpha):
            field.placeholderAttributedString = NSAttributedString(
                string: placeholder,
                attributes: [
                    .font: font,
                    .foregroundColor: NSColor(rgb: colors.foreground).withAlphaComponent(alpha)
                ]
            )
        case .tertiary:
            field.placeholderAttributedString = NSAttributedString(
                string: placeholder,
                attributes: [
                    .font: font,
                    .foregroundColor: NSColor(rgb: colors.tertiary)
                ]
            )
        }
        field.hasConfiguredAppearance = true
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: AppKitQueryField
        init(_ parent: AppKitQueryField) { self.parent = parent }

        func controlTextDidChange(_ notification: Notification) {
            guard parent.active() else {
                if parent.resetTextWhenInactive {
                    (notification.object as? NSTextField)?.stringValue = parent.text
                }
                return
            }
            if let field = notification.object as? NSTextField,
               (field.currentEditor() as? NSTextView)?.hasMarkedText() != true {
                parent.onTextChange(field.stringValue)
            }
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            if parent.commitMarkedTextOnEndEditing, let field = notification.object as? NSTextField {
                if let editor = field.currentEditor() as? NSTextView, editor.hasMarkedText() {
                    editor.unmarkText()
                }
                parent.onTextChange(field.stringValue)
            }
            parent.onEndEditing?()
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard parent.active() else { return false }
            switch NSStringFromSelector(commandSelector) {
            case "moveDown:":
                guard let onMove = parent.onMove else { return false }
                onMove(1)
                return true
            case "moveUp:":
                guard let onMove = parent.onMove else { return false }
                onMove(-1)
                return true
            case "insertNewline:":
                if parent.guardNewlineOnMarkedText, textView.hasMarkedText() {
                    return false
                }
                if let onAlternate = parent.onAlternateSubmit,
                   NSApp.currentEvent?.modifierFlags.contains(.command) == true {
                    onAlternate()
                    return true
                }
                guard let onSubmit = parent.onSubmit else { return false }
                onSubmit()
                return true
            case "cancelOperation:":
                if parent.discardMarkedTextOnCancel, textView.hasMarkedText() {
                    textView.inputContext?.discardMarkedText()
                    textView.setMarkedText(
                        "",
                        selectedRange: NSRange(location: 0, length: 0),
                        replacementRange: NSRange(location: NSNotFound, length: 0)
                    )
                    return true
                }
                guard let onCancel = parent.onCancel else { return false }
                onCancel()
                return true
            case "insertTab:":
                return parent.onComplete?() ?? false
            default:
                return false
            }
        }
    }
}
