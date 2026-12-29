import AppKit

/// One native input document for quiescent terminals in a window. A composition
/// or in-flight input operation keeps its original client; the next pane uses
/// its native private context until its own input is idle. No terminal state lives here.
final class TerminalInputCoordinator {
    weak var window: NSWindow?
    private var shared: TerminalRoutingContext?
    private var retired = false

    func acquire(for view: TerminalView) -> TerminalRoutingContext? {
        guard !retired, view.window === window, view.presentationEligible else { return nil }
        if let context = shared, !context.isRetired {
            if let previous = context.target, previous !== view,
               previous.hasMarkedText() || previous.hasPendingTextInput {
                return nil
            }
            context.bind(view)
            return context
        }
        guard let window else { return nil }
        let context = TerminalRoutingContext(view: view, window: window)
        shared = context
        return context
    }

    func retire() {
        retired = true
        shared?.retire()
        shared = nil
    }
}

/// NSTextInputContext does not retain its client. Keeping the forwarding client
/// inside the context makes a retained, obsolete native context safe after its
/// window has closed. A retired generation can never be rebound to another pane.
final class TerminalRoutingContext: NSTextInputContext {
    private let receiver: TerminalInputReceiver
    var target: TerminalView? { receiver.target }
    var isRetired: Bool { receiver.retired }

    init(view: TerminalView, window: NSWindow) {
        receiver = TerminalInputReceiver(view: view, window: window)
        super.init(client: receiver)
    }
    func bind(_ view: TerminalView) {
        guard !isRetired, receiver.target !== view else { return }
        receiver.target = view
    }
    func release(_ view: TerminalView, hadPendingInput: Bool) {
        guard receiver.target === view else { return }
        if hadPendingInput { retire() }
        else { receiver.target = nil }
    }
    func retire() {
        guard !isRetired else { return }
        let previous = receiver.target
        receiver.retired = true
        receiver.target = nil
        if let view = previous, view.hasMarkedText() {
            view.unmarkText()
            discardMarkedText()
        }
    }
}

private final class TerminalInputReceiver: NSObject, NSTextInputClient {
    weak var target: TerminalView?
    private weak var ownerWindow: NSWindow?
    var retired = false
    private var client: TerminalView? {
        guard !retired, let target, target.canReceiveTextInputCallbacks,
              target.window != nil, target.window === ownerWindow else { return nil }
        return target
    }
    init(view: TerminalView, window: NSWindow) { target = view; ownerWindow = window }
    func insertText(_ string: Any, replacementRange: NSRange) {
        client?.insertText(string, replacementRange: replacementRange)
    }
    func doCommand(by selector: Selector) { client?.doCommand(by: selector) }
    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        client?.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
    }
    func unmarkText() { client?.unmarkText() }
    func hasMarkedText() -> Bool { client?.hasMarkedText() ?? false }
    func markedRange() -> NSRange { client?.markedRange() ?? NSRange(location: NSNotFound, length: 0) }
    func selectedRange() -> NSRange { client?.selectedRange() ?? NSRange(location: NSNotFound, length: 0) }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { client?.validAttributesForMarkedText() ?? [] }
    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        guard let client else { actualRange?.pointee = NSRange(location: NSNotFound, length: 0); return nil }
        return client.attributedSubstring(forProposedRange: range, actualRange: actualRange)
    }
    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard let client else { actualRange?.pointee = NSRange(location: NSNotFound, length: 0); return .zero }
        return client.firstRect(forCharacterRange: range, actualRange: actualRange)
    }
    func characterIndex(for point: NSPoint) -> Int { client?.characterIndex(for: point) ?? NSNotFound }
    func windowLevel() -> Int { client?.window?.level.rawValue ?? NSWindow.Level.normal.rawValue }
    var documentVisibleRect: NSRect {
        guard let client, let window = client.window else { return .zero }
        return window.convertToScreen(client.convert(client.visibleRect, to: nil))
    }
}
