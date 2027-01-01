import AppKit
import CTerminal

/// Narrow host interface implemented by `TerminalView` for `TerminalInputController`.
protocol TerminalInputHost: AnyObject {
    var pane: TerminalPane { get }
    var inputSelfView: TerminalView { get }
    var inputBounds: NSRect { get }
    var inputWindow: NSWindow? { get }
    var inputPresentationEligible: Bool { get }
    var inputCanReceiveTextInputCallbacks: Bool { get }
    var inputIsHiddenOrHasHiddenAncestor: Bool { get }
    var inputApplicationActive: Bool { get }
    var inputPreferences: TerminalInputPreferences { get }
    var inputSelectionPreferences: TerminalSelectionPreferences { get }
    var inputTypography: TerminalTypography { get }
    var inputColorPreferences: TerminalColorPreferences { get }
    var inputDelegatesDefaultBackground: Bool { get }
    var inputFont: NSFont { get }
    var inputThemeColors: WorkspaceThemeRoles { get }
    var inputRenderTheme: TerminalRenderTheme { get }
    var inputBackingScale: CGFloat { get }
    var inputCellWidth: CGFloat { get }
    var inputCellHeight: CGFloat { get }
    var inputHorizontalInset: CGFloat { get }
    var inputTopInset: CGFloat { get }
    var inputBottomInset: CGFloat { get }
    var inputHistoryScrollerHidden: Bool { get }
    var inputHistoryScrollerFrame: NSRect { get }
    func inputConvertFromWindow(_ point: NSPoint) -> NSPoint
    func inputConvertToWindow(_ rect: NSRect) -> NSRect
    func inputCellRect(_ column: Int, _ row: Int) -> NSRect
    func inputCoordinate(_ point: NSPoint) -> (Int, Int)
    func inputSetToolTip(_ text: String?)
    func inputSetNeedsDisplayFull()
    func inputHandlePreeditChanged()
    func inputInvalidateCharacterCoordinates()
    func inputDiscardMarkedText()
    func inputInterpretKeyEvents(_ events: [NSEvent])
    func inputFocusOnPointerDown()
    func inputUpdateHistoryHover(with event: NSEvent)
    func inputUpdateHistoryHover(at point: NSPoint)
    func inputRefreshHistoryScroller()
    func inputRestartCursorBlink()
    func inputReconcileCursorBlinkTimer()
    func inputStartCopyShine()
    func inputReceivesPointerHover(at windowPoint: NSPoint) -> Bool
    func inputScrollToBeginningOfDocument()
    func inputScrollToEndOfDocument()
    func inputScrollPageUp()
    func inputScrollPageDown()
    func inputCopy()
    func inputPaste()
    func inputSuperRightMouseDown(with event: NSEvent)
    func inputSuperQuickLook(with event: NSEvent)
}

/// Owns keyboard, keyDown/keyUp, IME marked-text, mouse, selection-drag, link hover/click,
/// drag-and-drop, paste, trackpad gesture, and scroll-wheel state and handling for a `TerminalView`.
final class TerminalInputController {
    struct MenuLink {
        let point: NSPoint
        let target: TerminalLink
    }

    private struct LinkPress {
        let event: NSEvent
        let target: TerminalLink
    }

    private struct PendingDrop {
        var sequence: Int
        var boardName: NSPasteboard.Name
        var changeCount = -1
        var text: String?
    }

    private struct LinkCacheKey: Equatable {
        let column: Int
        let row: Int
        let generation: UInt64
        let scrollOffset: UInt64
        let overscan: Bool
        let renderHeld: Bool
    }

    weak var host: TerminalInputHost?

    let pasteboard: NSPasteboard
    let openURL: (URL) -> Bool
    let revealInFinder: (URL) -> Void
    let applicationForURL: (URL) -> URL?
    let keyboardLayout: () -> String?

    private var linkPress: LinkPress?
    private var pendingDrop: PendingDrop?
    private let paneDropDestination = PaneDropDestination()

    private(set) var marked = NSAttributedString(string: "")
    private(set) var markedSelection = NSRange(location: 0, length: 0)
    private var pendingEvent: NSEvent?
    private var pendingEventComposing = false
    private var inputContextActivityDepth = 0
    var hasPendingTextInput: Bool { pendingEvent != nil || inputContextActivityDepth > 0 }

    private var encodedKeys: Set<UInt16> = []
    private var remappedKeys: [UInt16: TerminalKeyBinding] = [:]

    private var pinchGesture = TerminalPinchGesture()
    private var sidebarGesture = TerminalSidebarGesture()
    #if DEBUG
    private(set) var debugScrollReceipts = 0
    private(set) var debugLastScrollReceipt: [String: Any] = [:]
    private(set) var debugTrackpadEvents = 0
    private(set) var debugLastTrackpadEvent: [String: Any] = [:]
    #endif

    private var scrollRemainder: CGFloat = 0
    private var smoothScroll = TerminalSmoothScroll()
    var historyScrollFraction: CGFloat { smoothScroll.fraction }
    var canSmoothHistoryScroll: Bool {
        guard let host else { return false }
        return host.inputPreferences.smoothScrolling
            && !host.pane.searchOpen
            && !tc_terminal_mouse_tracking(host.pane.engine)
            && !tc_terminal_alternate_scroll(host.pane.engine)
    }
    private var scrollMode = 0

    private var selectingMouse = false
    private var leftMouseActive = false
    private var reportingRightMouse = false
    private var reportingMiddleMouse = false
    private var middleClickPastePending = false
    private var reportedMousePresses: [Int32: NSEvent] = [:]
    private var selectionDragEvent: NSEvent?
    private var selectionScrollTimer: Timer?

    private var linkCache: (key: LinkCacheKey, target: TerminalLink?)?
    private(set) var linkReadCountForTesting = 0

    init(
        pasteboard: NSPasteboard = .general,
        openURL: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) },
        revealInFinder: @escaping (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) },
        applicationForURL: @escaping (URL) -> URL? = { NSWorkspace.shared.urlForApplication(toOpen: $0) },
        keyboardLayout: @escaping () -> String? = TerminalKeyboardLayout.currentID
    ) {
        self.pasteboard = pasteboard
        self.openURL = openURL
        self.revealInFinder = revealInFinder
        self.applicationForURL = applicationForURL
        self.keyboardLayout = keyboardLayout
    }

    deinit {
        selectionScrollTimer?.invalidate()
    }

    // MARK: - Gesture & Lifecycle Reset

    func cancelTrackpadGestures() {
        pinchGesture.reset()
        sidebarGesture.reset()
    }

    func clearHeldKeys() {
        encodedKeys.removeAll()
        remappedKeys.removeAll()
    }

    func resetSmoothScrollOnly() {
        smoothScroll.reset()
    }

    func resetHistoryScroll() {
        smoothScroll.reset()
        scrollRemainder = 0
        scrollMode = 0
        host?.inputSetNeedsDisplayFull()
    }

    var isLeftMouseActive: Bool { leftMouseActive }
    var hasActiveSelectionOrLinkPress: Bool { selectingMouse || linkPress != nil }

    func endLeftMouseGesture() {
        guard let host else { return }
        linkPress = nil
        stopSelectionAutoscroll()
        if selectingMouse { tc_terminal_selection_cancel(host.pane.engine) }
        releaseReportedMouseButton(1)
        leftMouseActive = false
        selectingMouse = false
    }

    func cancelMouseGestures() {
        host?.inputSetToolTip(nil)
        pendingDrop = nil
        paneDropDestination.leave()
        endLeftMouseGesture()
        releaseReportedMouseButton(2)
        releaseReportedMouseButton(3)
        reportingRightMouse = false
        reportingMiddleMouse = false
        middleClickPastePending = false
    }

    func stopSelectionAutoscroll() {
        selectionScrollTimer?.invalidate()
        selectionScrollTimer = nil
        selectionDragEvent = nil
    }

    // MARK: - Links & Hover

    func pointerCursor(at point: NSPoint, modifiers: NSEvent.ModifierFlags) -> NSCursor {
        pointerCursor(at: point, modifiers: modifiers, resolvedLink: nil)
    }

    private func pointerCursor(at point: NSPoint, modifiers: NSEvent.ModifierFlags, resolvedLink: TerminalLink??) -> NSCursor {
        guard let host else { return .iBeam }
        if !host.inputHistoryScrollerHidden, host.inputHistoryScrollerFrame.contains(point) { return .arrow }
        if linkModifiers(modifiers), !hasMarkedText() {
            let target = resolvedLink ?? link(at: point)
            if target != nil { return .pointingHand }
        }
        return tc_terminal_mouse_tracking(host.pane.engine) && !modifiers.contains(.shift) ? .arrow : .iBeam
    }

    private func linkModifiers(_ modifiers: NSEvent.ModifierFlags) -> Bool {
        modifiers.intersection([.command, .control, .option, .shift]) == .command
    }

    func link(at point: NSPoint) -> TerminalLink? {
        guard let host else { return nil }
        let bounds = host.inputBounds
        let horizontalInset = host.inputHorizontalInset
        let topInset = host.inputTopInset
        let bottomInset = host.inputBottomInset
        let cellWidth = host.inputCellWidth
        let cellHeight = host.inputCellHeight
        let columns = max(0, Int((bounds.width - 2 * horizontalInset) / cellWidth))
        let rows = max(0, Int((bounds.height - topInset - bottomInset) / cellHeight))
        guard point.x >= horizontalInset, point.y >= topInset,
              point.x < horizontalInset + CGFloat(columns) * cellWidth,
              point.y < topInset + CGFloat(rows) * cellHeight,
              host.inputHistoryScrollerHidden || !host.inputHistoryScrollerFrame.contains(point) else { return nil }
        if let bar = host.pane.searchBar, bar.window === host.inputWindow, !bar.isHidden,
           bar.bounds.contains(bar.convert(point, from: host.inputSelfView)) { return nil }
        let cell = host.inputCoordinate(point)
        let overscan = historyScrollFraction > 0
        tc_terminal_lock(host.pane.engine)
        defer { tc_terminal_unlock(host.pane.engine) }
        let renderHeld = tc_terminal_render_held(host.pane.engine)
        var scrollbar = TCScrollbar()
        let scrollOffset = tc_terminal_scrollbar(host.pane.engine, &scrollbar) ? scrollbar.offset : 0
        let key = LinkCacheKey(
            column: cell.0,
            row: cell.1,
            generation: host.pane.terminalGeneration,
            scrollOffset: scrollOffset,
            overscan: overscan,
            renderHeld: renderHeld
        )
        if let cached = linkCache, cached.key == key {
            return cached.target
        }
        linkReadCountForTesting += 1
        let target = TerminalLink.read(host.pane.engine, column: cell.0, row: cell.1, overscan: overscan)
        linkCache = (key, target)
        return target
    }

    var canUseLink: Bool {
        guard let host, let window = host.inputWindow, host.inputPresentationEligible, !host.inputIsHiddenOrHasHiddenAncestor,
              window.attachedSheet == nil, NSApp.modalWindow == nil else { return false }
        if let model = (window as? WorkspaceWindow)?.model {
            return !model.isClosed && !model.showSettings && !model.showPalette &&
                model.currentTab?.paneIDs.contains(host.pane.id) == true
        }
        return true
    }

    func updateLinkHover(at point: NSPoint, modifiers: NSEvent.ModifierFlags) {
        guard let host else { return }
        let target: TerminalLink?
        if linkModifiers(modifiers) && !hasMarkedText() {
            target = link(at: point)
            host.inputSetToolTip(target.map { "\($0.address)\nCommand-click to open" })
        } else {
            target = nil
            host.inputSetToolTip(nil)
        }
        pointerCursor(at: point, modifiers: modifiers, resolvedLink: .some(target)).set()
    }

    // MARK: - Pointer & Selection Events

    func cursorUpdate(with event: NSEvent) {
        guard let host else { return }
        host.inputUpdateHistoryHover(with: event)
        guard host.inputReceivesPointerHover(at: event.locationInWindow) else {
            host.inputSetToolTip(nil)
            if NSEvent.pressedMouseButtons == 0 {
                TerminalView.resetChromeCursorIfNeeded(in: host.inputWindow, at: event.locationInWindow, modifiers: event.modifierFlags)
            }
            return
        }
        updateLinkHover(at: host.inputConvertFromWindow(event.locationInWindow), modifiers: event.modifierFlags)
    }

    func flagsChanged(with event: NSEvent) {
        guard let host, let window = host.inputWindow else { return }
        let windowPoint = window.convertPoint(fromScreen: NSEvent.mouseLocation)
        guard host.inputReceivesPointerHover(at: windowPoint) else {
            host.inputSetToolTip(nil)
            if NSEvent.pressedMouseButtons == 0 {
                TerminalView.resetChromeCursorIfNeeded(in: window, at: windowPoint, modifiers: event.modifierFlags)
            }
            return
        }
        updateLinkHover(at: host.inputConvertFromWindow(windowPoint), modifiers: event.modifierFlags)
    }

    func mouseDown(with event: NSEvent) {
        guard let host, host.inputPresentationEligible else { return }
        host.pane.markDesktopInteraction()
        endLeftMouseGesture()
        host.inputFocusOnPointerDown()
        host.pane.acknowledge()
        if linkModifiers(event.modifierFlags), canUseLink, !hasMarkedText(),
           let target = link(at: host.inputConvertFromWindow(event.locationInWindow)) {
            linkPress = LinkPress(event: event, target: target)
            return
        }
        leftMouseActive = true
        selectingMouse = !tc_terminal_mouse_tracking(host.pane.engine) || event.modifierFlags.contains(.shift)
        if selectingMouse { sendSelection(event, kind: 0) }
        else { tc_terminal_selection_clear(host.pane.engine); sendMouse(event, action: 0, button: 1) }
        host.inputSetNeedsDisplayFull()
    }

    func mouseDragged(with event: NSEvent) {
        guard let host else { return }
        if let press = linkPress {
            guard hypot(event.locationInWindow.x - press.event.locationInWindow.x,
                        event.locationInWindow.y - press.event.locationInWindow.y) > 4 else { return }
            linkPress = nil
            leftMouseActive = true
            selectingMouse = true
            sendSelection(press.event, kind: 0)
        }
        guard leftMouseActive else { return }
        if selectingMouse { extendSelection(with: event) }
        else { sendMouse(event, action: 2, button: 1) }
        host.inputSetNeedsDisplayFull()
    }

    func mouseUp(with event: NSEvent) {
        guard let host else { return }
        if let press = linkPress {
            linkPress = nil
            guard canUseLink, !hasMarkedText(), linkModifiers(event.modifierFlags),
                  hypot(event.locationInWindow.x - press.event.locationInWindow.x,
                        event.locationInWindow.y - press.event.locationInWindow.y) <= 4,
                  link(at: host.inputConvertFromWindow(event.locationInWindow)) == press.target else { return }
            if press.target.needsApplicationApproval {
                let target = press.target
                guard let model = (host.inputWindow as? WorkspaceWindow)?.model,
                      let application = applicationForURL(target.url) else { return }
                let point = host.inputConvertFromWindow(event.locationInWindow)
                model.applicationLinks.request(ApplicationLinkRequest(
                    paneID: host.pane.id,
                    target: target,
                    application: application,
                    validate: { [weak self] in
                        guard let self else { return false }
                        return self.canUseLink && !self.hasMarkedText() && self.link(at: point) == target &&
                            self.applicationForURL(target.url)?.standardizedFileURL == application.standardizedFileURL
                    },
                    open: { [weak self] in _ = self?.openURL(target.url) }
                ))
            } else {
                _ = openURL(press.target.url)
            }
            return
        }
        guard leftMouseActive else { return }
        stopSelectionAutoscroll()
        if selectingMouse { sendSelection(event, kind: 1) }
        else { sendMouse(event, action: 1, button: 1) }
        if selectingMouse, host.inputSelectionPreferences.copyOnSelection, host.inputPresentationEligible {
            host.inputCopy()
        }
        leftMouseActive = false
        selectingMouse = false
        host.inputSetNeedsDisplayFull()
        if !host.inputReceivesPointerHover(at: event.locationInWindow) {
            TerminalView.resetChromeCursorIfNeeded(in: host.inputWindow, at: event.locationInWindow)
        }
    }

    private func extendSelection(with event: NSEvent, autoscrollTick: Bool = false) {
        guard let host else { return }
        let point = host.inputConvertFromWindow(event.locationInWindow)
        let topInset = host.inputTopInset
        let bottomInset = host.inputBottomInset
        let cellHeight = host.inputCellHeight
        let rows = max(1, Int((host.inputBounds.height - topInset - bottomInset) / cellHeight))
        let bottom = topInset + CGFloat(rows) * cellHeight
        let distance = point.y < topInset ? point.y - topInset : point.y > bottom ? point.y - bottom : 0
        let delta = distance == 0 ? 0 : (distance < 0 ? -1 : 1) * min(8, 1 + Int(abs(distance) / cellHeight))
        // Mouse events update the endpoint, not the scroll clock: dense input must not accelerate history.
        if delta != 0, autoscrollTick || selectionScrollTimer == nil {
            tc_terminal_scroll(host.pane.engine, Int32(delta))
            host.pane.noteCompressionActivityIfNeeded(forceReschedule: true)
        }
        sendSelection(event, kind: 2)
        host.inputSetNeedsDisplayFull()
        guard delta != 0, host.inputWindow != nil else { stopSelectionAutoscroll(); return }
        selectionDragEvent = event
        guard selectionScrollTimer == nil else { return }
        let timer = Timer(timeInterval: 0.04, repeats: true) { [weak self] _ in
            guard let self, self.selectingMouse, let event = self.selectionDragEvent else { return }
            self.extendSelection(with: event, autoscrollTick: true)
        }
        selectionScrollTimer = timer
        // Selection must keep scrolling while AppKit is in mouse-tracking mode.
        RunLoop.main.add(timer, forMode: .common)
    }

    private func releaseReportedMouseButton(_ button: Int32) {
        guard let event = reportedMousePresses[button] else { return }
        sendMouse(event, action: 1, button: button)
    }

    func rightMouseDown(with event: NSEvent) {
        guard let host, host.inputPresentationEligible else { return }
        if selectingMouse || linkPress != nil { endLeftMouseGesture() }
        releaseReportedMouseButton(2)
        host.inputFocusOnPointerDown()
        host.pane.acknowledge()
        reportingRightMouse = tc_terminal_mouse_tracking(host.pane.engine) && !event.modifierFlags.contains(.shift)
        if reportingRightMouse { sendMouse(event, action: 0, button: 2) }
        else { host.inputSuperRightMouseDown(with: event) }
    }

    func rightMouseDragged(with event: NSEvent) {
        if reportingRightMouse { sendMouse(event, action: 2, button: 2) }
    }

    func rightMouseUp(with event: NSEvent) {
        if reportingRightMouse { sendMouse(event, action: 1, button: 2) }
        reportingRightMouse = false
    }

    func otherMouseDown(with event: NSEvent) {
        guard let host, host.inputPresentationEligible else { return }
        releaseReportedMouseButton(3)
        host.inputFocusOnPointerDown()
        reportingMiddleMouse = tc_terminal_mouse_tracking(host.pane.engine)
        if reportingMiddleMouse {
            middleClickPastePending = false
            sendMouse(event, action: 0, button: 3)
        } else if event.buttonNumber == 2 {
            middleClickPastePending = host.inputBounds.contains(host.inputConvertFromWindow(event.locationInWindow))
        }
    }

    func otherMouseDragged(with event: NSEvent) {
        if reportingMiddleMouse { sendMouse(event, action: 2, button: 3) }
    }

    func otherMouseUp(with event: NSEvent) {
        guard let host else { return }
        let shouldPaste = !reportingMiddleMouse && middleClickPastePending && event.buttonNumber == 2
        middleClickPastePending = false
        if reportingMiddleMouse { sendMouse(event, action: 1, button: 3) }
        reportingMiddleMouse = false
        if shouldPaste,
           host.inputBounds.contains(host.inputConvertFromWindow(event.locationInWindow)),
           ((host.inputWindow as? WorkspaceWindow)?.model.pastesOnMiddleClick ?? true) {
            host.inputPaste()
        }
    }

    func lookupWord(at localPoint: NSPoint) -> String? {
        guard let host else { return nil }
        if let selected = selectionText()?.trimmingCharacters(in: .whitespacesAndNewlines), !selected.isEmpty {
            return selected
        }
        guard host.inputBounds.contains(localPoint) else { return nil }
        let (col, row) = host.inputCoordinate(localPoint)
        let lines = host.pane.viewportText().components(separatedBy: "\n")
        guard row >= 0, row < lines.count else { return nil }
        let chars = Array(lines[row])
        guard col >= 0, col < chars.count else { return nil }
        func isWordChar(_ ch: Character) -> Bool {
            ch.isLetter || ch.isNumber || ch == "_" || ch == "-"
        }
        guard isWordChar(chars[col]) else { return nil }
        var start = col
        while start > 0 && isWordChar(chars[start - 1]) { start -= 1 }
        var end = col
        while end + 1 < chars.count && isWordChar(chars[end + 1]) { end += 1 }
        let token = String(chars[start...end])
        return token.isEmpty ? nil : token
    }

    func quickLook(with event: NSEvent) {
        guard let host, host.inputPresentationEligible else { return }
        let local = host.inputConvertFromWindow(event.locationInWindow)
        guard let word = lookupWord(at: local) else {
            host.inputSuperQuickLook(with: event)
            return
        }
        host.inputSelfView.showDefinition(for: NSAttributedString(string: word), at: local)
    }

    func mouseMoved(with event: NSEvent) {
        guard let host, host.inputPresentationEligible else { return }
        host.inputUpdateHistoryHover(with: event)
        guard host.inputReceivesPointerHover(at: event.locationInWindow) else {
            host.inputSetToolTip(nil)
            if NSEvent.pressedMouseButtons == 0 {
                TerminalView.resetChromeCursorIfNeeded(in: host.inputWindow, at: event.locationInWindow, modifiers: event.modifierFlags)
            }
            return
        }
        let local = host.inputConvertFromWindow(event.locationInWindow)
        _ = handlePointerHoverForFocus(at: local)
        updateLinkHover(at: local, modifiers: event.modifierFlags)
        if !event.modifierFlags.contains(.shift) { sendMouse(event, action: 2, button: 0) }
    }

    func mouseEntered(with event: NSEvent) {
        guard let host, host.inputPresentationEligible else { return }
        host.inputUpdateHistoryHover(with: event)
        guard host.inputReceivesPointerHover(at: event.locationInWindow) else {
            host.inputSetToolTip(nil)
            return
        }
        updateLinkHover(at: host.inputConvertFromWindow(event.locationInWindow), modifiers: event.modifierFlags)
    }

    @discardableResult
    func handlePointerHoverForFocus(at localPoint: NSPoint, requireActiveKeyWindow: Bool = true) -> Bool {
        guard let host,
              host.inputPresentationEligible,
              !host.inputIsHiddenOrHasHiddenAncestor,
              host.inputBounds.contains(localPoint),
              !leftMouseActive,
              !selectingMouse,
              !reportingRightMouse,
              !reportingMiddleMouse,
              pendingDrop == nil,
              NSEvent.pressedMouseButtons == 0,
              let workspaceWindow = host.inputWindow as? WorkspaceWindow else { return false }
        if requireActiveKeyWindow {
            guard host.inputApplicationActive || NSApp.isActive, workspaceWindow.isKeyWindow else { return false }
        }
        guard workspaceWindow.attachedSheet == nil, NSApp.modalWindow == nil else { return false }
        if let bar = host.pane.searchBar, bar.window === workspaceWindow, !bar.isHidden,
           bar.bounds.contains(bar.convert(localPoint, from: host.inputSelfView)) {
            return false
        }
        let model = workspaceWindow.model
        guard model.canAcceptFocusFollowsMouse(for: host.pane.id) else { return false }
        return workspaceWindow.makeFirstResponder(host.inputSelfView)
    }

    // MARK: - Mouse & Selection Encoding

    private func modifiers(_ event: NSEvent) -> UInt8 {
        var result: UInt8 = 0
        if event.modifierFlags.contains(.shift) { result |= 1 }
        if event.modifierFlags.contains(.control) { result |= 2 }
        if event.modifierFlags.contains(.option) { result |= 4 }
        if event.modifierFlags.contains(.command) { result |= 8 }
        if event.modifierFlags.contains(.capsLock) { result |= 16 }
        return result
    }

    private func sendMouse(_ event: NSEvent, action: Int32, button: Int32) {
        guard let host else { return }
        if action == 2, (1...3).contains(button), reportedMousePresses[button] == nil { return }
        if action == 1 {
            guard reportedMousePresses.removeValue(forKey: button) != nil else { return }
        }
        let point = host.inputConvertFromWindow(event.locationInWindow)
        let bounds = host.inputBounds
        let horizontalInset = host.inputHorizontalInset
        let topInset = host.inputTopInset
        let bottomInset = host.inputBottomInset
        let cellWidth = host.inputCellWidth
        let cellHeight = host.inputCellHeight
        let backingScale = host.inputBackingScale
        let columns = max(1, Int((bounds.width - 2 * horizontalInset) / cellWidth))
        let rows = max(1, Int((bounds.height - topInset - bottomInset) / cellHeight))
        // A grid taller than the view starts above it (negative inset): measure from the grid's top.
        let above = max(0, -topInset)
        var input = TCMouseEvent(
            action: action,
            button: button,
            modifiers: modifiers(event),
            any_button_pressed: !reportedMousePresses.isEmpty || (button > 0 && button < 4 && action != 1),
            x: Float(point.x * backingScale),
            y: Float((point.y + above) * backingScale),
            screen_width: UInt32(clamping: Int(bounds.width * backingScale)),
            screen_height: UInt32(clamping: Int((bounds.height + above) * backingScale)),
            cell_width: UInt32(cellWidth * backingScale),
            cell_height: UInt32(cellHeight * backingScale),
            padding_top: UInt32(clamping: Int((topInset + above) * backingScale)),
            padding_bottom: UInt32(clamping: Int((bounds.height - topInset - CGFloat(rows) * cellHeight) * backingScale)),
            padding_right: UInt32(clamping: Int((bounds.width - horizontalInset - CGFloat(columns) * cellWidth) * backingScale)),
            padding_left: UInt32(horizontalInset * backingScale)
        )
        var output = [CChar](repeating: 0, count: 128)
        let count = tc_terminal_mouse(host.pane.engine, &input, &output, output.count)
        if action == 0, (1...3).contains(button), count > 0, host.pane.acceptsInput {
            reportedMousePresses[button] = event
        } else if action == 2, reportedMousePresses[button] != nil {
            reportedMousePresses[button] = event
        }
        host.pane.send(Data(bytes: output, count: count))
    }

    private func sendSelection(_ event: NSEvent, kind: Int32) {
        guard let host else { return }
        let point = host.inputConvertFromWindow(event.locationInWindow)
        let position = host.inputCoordinate(point)
        let bounds = host.inputBounds
        let horizontalInset = host.inputHorizontalInset
        let cellWidth = host.inputCellWidth
        let cellHeight = host.inputCellHeight
        let backingScale = host.inputBackingScale
        var input = TCSelectionEvent(
            kind: kind,
            column: UInt16(clamping: position.0),
            row: UInt16(clamping: position.1),
            clicks: UInt8(clamping: event.clickCount),
            rectangle: event.modifierFlags.contains(.option),
            x: Double(point.x * backingScale),
            y: Double((point.y + historyScrollFraction * cellHeight) * backingScale),
            columns: UInt32(clamping: max(1, Int((bounds.width - 2 * horizontalInset) / cellWidth))),
            cell_width: UInt32(clamping: max(1, Int(cellWidth * backingScale))),
            padding_left: UInt32(horizontalInset * backingScale),
            screen_height: UInt32(clamping: max(1, Int((bounds.height + historyScrollFraction * cellHeight) * backingScale)))
        )
        tc_terminal_selection_mouse(host.pane.engine, &input)
    }

    // MARK: - Trackpad Gestures & Scroll Wheel

    func magnify(with event: NSEvent) {
        guard let host else { return }
        #if DEBUG
        debugTrackpadEvents += 1
        debugLastTrackpadEvent = ["kind": "pinch", "phase": event.phase.rawValue, "delta": event.magnification.isFinite ? event.magnification : 0, "finite": event.magnification.isFinite]
        #endif
        guard host.inputPresentationEligible, let model = (host.inputWindow as? WorkspaceWindow)?.model,
              model.acceptsTrackpadGesture(from: host.pane) else { cancelTrackpadGestures(); return }
        if let expand = pinchGesture.update(delta: event.magnification, phase: event.phase) {
            model.pinchPane(host.pane, expand: expand)
        }
    }

    private func handleSidebarScroll(_ event: NSEvent, host: TerminalInputHost) -> Bool {
        guard host.inputPresentationEligible, let model = (host.inputWindow as? WorkspaceWindow)?.model,
              model.acceptsTrackpadGesture(from: host.pane), model.tabStyle.isSidebar,
              event.hasPreciseScrollingDeltas, event.momentumPhase.isEmpty, !event.phase.isEmpty,
              model.sidebarSwipeMode.admits(modifiers: event.modifierFlags) else {
            sidebarGesture.reset()
            return false
        }
        let result = sidebarGesture.update(x: event.scrollingDeltaX, y: event.scrollingDeltaY, phase: event.phase)
        #if DEBUG
        if result.consumed {
            debugTrackpadEvents += 1
            debugLastTrackpadEvent = ["kind": "sidebar", "phase": event.phase.rawValue, "deltaX": event.scrollingDeltaX, "deltaY": event.scrollingDeltaY]
        }
        #endif
        if let direction = result.direction { model.swipeSidebar(from: host.pane, direction: direction) }
        return result.consumed
    }

    func scrollWheel(with event: NSEvent) {
        guard let host else { return }
        #if DEBUG
        if event.type == .scrollWheel {
            debugScrollReceipts += 1
            debugLastScrollReceipt = [
                "x": event.scrollingDeltaX.isFinite ? event.scrollingDeltaX : 0,
                "y": event.scrollingDeltaY.isFinite ? event.scrollingDeltaY : 0,
                "phase": event.phase.rawValue, "momentum": event.momentumPhase.rawValue,
                "precise": event.hasPreciseScrollingDeltas, "modifiers": event.modifierFlags.rawValue,
                "eligible": host.inputPresentationEligible
            ]
        }
        #endif
        guard host.inputPresentationEligible, event.scrollingDeltaY.isFinite else { return }
        if handleSidebarScroll(event, host: host) { return }
        host.pane.markDesktopInteraction()
        let mode = event.modifierFlags.contains(.shift) ? 0 : tc_terminal_mouse_tracking(host.pane.engine) ? 1 :
            tc_terminal_alternate_scroll(host.pane.engine) ? 2 : 0
        if mode != scrollMode { smoothScroll.reset(); scrollRemainder = 0; scrollMode = mode }
        let cellHeight = host.inputCellHeight
        if mode == 0, event.hasPreciseScrollingDeltas, canSmoothHistoryScroll {
            var state = TCScrollbar()
            if tc_terminal_scrollbar(host.pane.engine, &state), state.total > state.visible {
                let row = smoothScroll.advance(offset: state.offset, maximum: state.total - state.visible,
                                               delta: -event.scrollingDeltaY / cellHeight)
                tc_terminal_scroll_to_row(host.pane.engine, row)
            } else {
                smoothScroll.reset()
            }
        } else {
            smoothScroll.reset()
            scrollRemainder -= event.scrollingDeltaY / (event.hasPreciseScrollingDeltas ? cellHeight : 1)
            let delta = Int(scrollRemainder)
            scrollRemainder -= CGFloat(delta)
            if mode == 1 {
                for _ in 0..<min(abs(delta), 100) { sendMouse(event, action: 0, button: delta < 0 ? 4 : 5) }
            } else if mode == 2 {
                for _ in 0..<min(abs(delta), 100) { sendKeyCode(delta < 0 ? 126 : 125, modifiers: 0, text: "") }
            } else {
                tc_terminal_scroll(host.pane.engine, Int32(clamping: delta))
            }
        }
        if mode == 0 {
            host.pane.noteCompressionActivityIfNeeded(forceReschedule: true)
        }
        host.inputReconcileCursorBlinkTimer()
        host.inputSetNeedsDisplayFull()
        if hasMarkedText() { host.inputInvalidateCharacterCoordinates() }
        host.inputRefreshHistoryScroller()
    }

    // MARK: - Selection, Copy & Paste

    func selectionText() -> String? {
        guard let host else { return nil }
        var count = 0
        guard let bytes = tc_terminal_selection_text(host.pane.engine, &count) else { return nil }
        return TerminalSGRSnapshotExporter.decodeOwnedBuffer(bytes, count: count)
    }

    func copySelection() {
        guard let text = selectionText(), !text.isEmpty else { return }
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        host?.inputStartCopyShine()
    }

    func selectAll() {
        guard let host else { return }
        if selectingMouse || linkPress != nil { endLeftMouseGesture() }
        tc_terminal_selection_all(host.pane.engine)
        host.inputSetNeedsDisplayFull()
    }

    static func encodedPasteBytes(for text: String, engine: OpaquePointer?) -> [UInt8] {
        guard let engine, !text.isEmpty else { return [] }
        let utf8Count = text.utf8.count
        var output = [CChar](repeating: 0, count: utf8Count + 12)
        let count = text.withCString { tc_terminal_paste(engine, $0, utf8Count, &output, output.count) }
        guard count > 0 else { return [] }
        return output.prefix(count).map { UInt8(bitPattern: $0) }
    }

    /// Encodes text for programmatic delivery into a terminal pane (Feishu bridge, Agent Relay).
    ///
    /// Multi-scalar, multiline, or escape-containing text is encoded via `encodedPasteBytes` so
    /// TUIs that negotiated DEC mode 2004 (Codex, Claude Code, Agy, interactive zsh) receive it
    /// as an atomic bracketed paste instead of a rapid raw keystroke burst. Without bracketed
    /// paste, Codex's `PasteBurst` and Agy's `absorbUnbracketedPasteNewline` treat the burst as an
    /// unbracketed paste and convert the deferred `Enter` into a literal newline instead of
    /// submitting the prompt. Single printable scalars (e.g. `"y"`, `"1"`) stay raw so single-key
    /// confirmation prompts matching `KeyCode::Char` still react.
    static func encodedDeliveryBytes(for text: String, engine: OpaquePointer?) -> [UInt8] {
        guard !text.isEmpty else { return [] }
        if !isSingleKey(text) {
            let encoded = encodedPasteBytes(for: text, engine: engine)
            if !encoded.isEmpty {
                return encoded
            }
        }
        return Array(text.utf8)
    }

    /// A single printable character (`y`, `1`, `好`): a key for a single-key menu, delivered raw
    /// (`encodedDeliveryBytes`) and with its Enter typed after it, never as a prompt.
    static func isSingleKey(_ text: String) -> Bool {
        text.unicodeScalars.count == 1 && !text.contains("\n") && !text.contains("\r") && !text.contains("\u{1b}")
    }

    static func isUnsafePaste(text: String, encodedBytes: [UInt8]) -> Bool {
        guard !text.isEmpty else { return false }
        if text.contains("\u{1b}[201~") { return true }
        guard text.contains("\n") || text.contains("\r") else { return false }
        let bracketPrefix = Array("\u{1b}[200~".utf8)
        return !encodedBytes.starts(with: bracketPrefix)
    }

    static func makeUnsafePasteAlert(for text: String) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L("Paste Unsafe Text?")
        alert.informativeText = L("This paste could run commands before you can review them. Paste it anyway?")
        alert.addButton(withTitle: L("Paste"))
        alert.addButton(withTitle: L("Cancel"))
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 340, height: 110))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let preview = NSTextView(frame: NSRect(x: 0, y: 0, width: 330, height: 110))
        preview.isEditable = false
        preview.isSelectable = true
        preview.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        preview.string = String(text.prefix(4096))
        scroll.documentView = preview
        alert.accessoryView = scroll
        return alert
    }

    /// Shows the unsafe-paste sheet and answers through `reply`. False when no sheet can be shown
    /// (a hidden window, another sheet, a background fixture); the text is then sent without asking.
    /// Tests substitute their own.
    static var presentUnsafePasteConfirmation: (NSWindow, String, @escaping (Bool) -> Void) -> Bool = { window, text, reply in
        guard window.isVisible, window.alphaValue > 0, NSApp.activationPolicy() == .regular,
              window.attachedSheet == nil else { return false }
        makeUnsafePasteAlert(for: text).beginSheetModal(for: window) { reply($0 == .alertFirstButtonReturn) }
        return true
    }
    /// Tells the user a paste was not delivered; tests substitute a counter.
    static var reportRefusedPaste: () -> Void = { NSSound.beep() }

    func pasteFromPasteboard() {
        guard let host, let text = pasteboard.string(forType: .string), !text.isEmpty else { pasteRemotePicture(); return }
        host.pane.markDesktopInteraction()
        confirmAndSendPastedText(text)
    }

    /// Sends pasted or dropped text, asking first when it could run before the user reviews it.
    /// False when nothing was sent and no confirmation is pending.
    @discardableResult
    private func confirmAndSendPastedText(_ text: String) -> Bool {
        guard let host else { return false }
        let encoded = Self.encodedPasteBytes(for: text, engine: host.pane.engine)
        let warnEnabled = (host.inputWindow as? WorkspaceWindow)?.model.confirmUnsafePaste ?? true
        if warnEnabled,
           Self.isUnsafePaste(text: text, encodedBytes: encoded),
           let window = host.inputWindow,
           Self.presentUnsafePasteConfirmation(window, text, { [weak self] paste in
               if paste { self?.sendPastedText(text) }
           }) {
            return true
        }
        return sendPastedText(text, preencoded: encoded)
    }

    @discardableResult
    func sendPastedText(_ text: String, preencoded: [UInt8]? = nil) -> Bool {
        guard let host, host.inputPresentationEligible, host.pane.acceptsInput, !text.isEmpty else { return false }
        let encoded = preencoded ?? Self.encodedPasteBytes(for: text, engine: host.pane.engine)
        guard !encoded.isEmpty else { return false }
        // A paste that does not fit the pending-input queue is refused whole and keeps the composition.
        guard host.pane.send(Data(encoded)) else { Self.reportRefusedPaste(); return false }
        clearComposition()
        returnToBottom()
        return true
    }

    // MARK: - Drag and Drop

    private func canReceiveDrop(_ sender: NSDraggingInfo, host: TerminalInputHost) -> Bool {
        guard host.pane.acceptsInput, host.inputPresentationEligible, !host.inputIsHiddenOrHasHiddenAncestor,
              let window = host.inputWindow, sender.draggingDestinationWindow === window,
              window.attachedSheet == nil, NSApp.modalWindow == nil else { return false }
        if let bar = host.pane.searchBar, bar.window === window,
           bar.bounds.contains(bar.convert(sender.draggingLocation, from: nil)) { return false }
        return host.inputBounds.contains(host.inputConvertFromWindow(sender.draggingLocation))
    }

    private func currentDropText(_ sender: NSDraggingInfo, host: TerminalInputHost) -> String? {
        let board = sender.draggingPasteboard
        guard var pending = pendingDrop, pending.sequence == sender.draggingSequenceNumber,
              pending.boardName == board.name, canReceiveDrop(sender, host: host),
              sender.draggingSourceOperationMask.contains(.copy) else { return nil }
        if pending.changeCount != board.changeCount {
            pending.changeCount = board.changeCount
            pending.text = TerminalDropPayload.read(from: board)
            pendingDrop = pending
        }
        return pending.text
    }

    func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        pendingDrop = nil
        guard let host, host.inputPresentationEligible else { return [] }
        if PaneDropDestination.containsPane(sender) { return paneDropDestination.update(sender, view: host.inputSelfView, pane: host.pane.id) }
        guard canReceiveDrop(sender, host: host) else { return [] }
        pendingDrop = PendingDrop(sequence: sender.draggingSequenceNumber, boardName: sender.draggingPasteboard.name)
        return currentDropText(sender, host: host) == nil ? [] : .copy
    }

    func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard let host, host.inputPresentationEligible else { return [] }
        if PaneDropDestination.containsPane(sender) { return paneDropDestination.update(sender, view: host.inputSelfView, pane: host.pane.id) }
        return currentDropText(sender, host: host) == nil ? [] : .copy
    }

    func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let host, host.inputPresentationEligible else { return false }
        if PaneDropDestination.containsPane(sender) { return paneDropDestination.prepare(sender, view: host.inputSelfView, pane: host.pane.id) }
        return currentDropText(sender, host: host) != nil
    }

    func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let host, host.inputPresentationEligible else { return false }
        if PaneDropDestination.containsPane(sender) { return paneDropDestination.perform(sender, view: host.inputSelfView, pane: host.pane.id) }
        guard let text = currentDropText(sender, host: host), let window = host.inputWindow else { return false }
        pendingDrop = nil
        guard window.makeFirstResponder(host.inputSelfView), host.pane.acceptsInput else { return false }
        cancelMouseGestures()
        return confirmAndSendPastedText(text)
    }

    func draggingExited(_ sender: NSDraggingInfo?) {
        paneDropDestination.leave(sender)
        if sender == nil || sender?.draggingSequenceNumber == pendingDrop?.sequence { pendingDrop = nil }
    }

    func draggingEnded(_ sender: NSDraggingInfo) {
        paneDropDestination.leave(sender)
        if sender.draggingSequenceNumber == pendingDrop?.sequence { pendingDrop = nil }
    }

    // MARK: - Keyboard & IME Composition

    private func returnToBottom() {
        guard let host else { return }
        resetHistoryScroll()
        if selectingMouse || linkPress != nil { endLeftMouseGesture() }
        else { stopSelectionAutoscroll() }
        tc_terminal_selection_clear(host.pane.engine)
        tc_terminal_bottom(host.pane.engine)
        host.pane.noteCompressionActivityIfNeeded(forceReschedule: true)
        host.inputRestartCursorBlink()
    }

    func keyDown(with event: NSEvent) {
        guard let host, host.inputPresentationEligible else { return }
        host.pane.markDesktopInteraction()
        let shortcutModifiers = event.modifierFlags.intersection([.command, .shift, .control, .option])
        if !hasMarkedText() {
            if shortcutModifiers == .command {
                if event.keyCode == 126 || event.keyCode == 115 { host.inputScrollToBeginningOfDocument(); return }
                if event.keyCode == 125 || event.keyCode == 119 { host.inputScrollToEndOfDocument(); return }
            } else if shortcutModifiers == .shift {
                if event.keyCode == 116 { host.inputScrollPageUp(); return }
                if event.keyCode == 121 { host.inputScrollPageDown(); return }
            }
        }
        host.pane.acknowledge(fromKeyboard: true)
        returnToBottom()
        if !hasMarkedText(), event.isARepeat, let held = remappedKeys[event.keyCode] {
            sendKeyCode(held.code, modifiers: held.modifiers, text: held.text, unshifted: held.unshifted, action: 2, logicalAlt: held.logicalAlt)
            return
        }
        if !hasMarkedText(), let binding = TerminalKeyBinding.shellEditing(for: event) {
            if sendKeyCode(binding.code, modifiers: binding.modifiers, text: binding.text,
                           unshifted: binding.unshifted, action: event.isARepeat ? 2 : 1, logicalAlt: binding.logicalAlt) > 0 {
                encodedKeys.insert(event.keyCode)
                remappedKeys[event.keyCode] = binding
            }
            return
        }
        let special: Set<UInt16> = [36, 48, 51, 53, 71, 76, 115, 116, 117, 119, 121, 123, 124, 125, 126,
                                    122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107, 113, 106, 64, 79, 80, 90]
        if !hasMarkedText(), event.modifierFlags.contains(.option),
           host.inputPreferences.optionKey.sendsAlt(flags: event.modifierFlags, layout: host.inputPreferences.optionKey == .automatic ? keyboardLayout() : nil) {
            let textFlags = event.modifierFlags.intersection([.shift, .capsLock])
            let text = event.characters(byApplyingModifiers: textFlags) ?? event.charactersIgnoringModifiers ?? ""
            let base = event.characters(byApplyingModifiers: [])?.unicodeScalars
            let binding = TerminalKeyBinding(code: event.keyCode, modifiers: modifiers(event), text: text,
                                             unshifted: base?.count == 1 ? base?.first?.value ?? 0 : 0)
            if sendKeyCode(binding.code, modifiers: binding.modifiers, text: binding.text, unshifted: binding.unshifted,
                           action: event.isARepeat ? 2 : 1, logicalAlt: true) > 0 {
                encodedKeys.insert(event.keyCode)
                remappedKeys[event.keyCode] = binding
            }
            return
        }
        // The agents' own key for a picture on the clipboard.
        if !hasMarkedText(), shortcutModifiers == .control, !event.isARepeat, event.charactersIgnoringModifiers == "v",
           canPasteRemotePicture, MainActor.assumeIsolated({ AgentForeground.isRemoteAgent(host.pane) }), pasteRemotePicture() { return }
        if !hasMarkedText() && (event.modifierFlags.contains(.control) || special.contains(event.keyCode)) {
            sendKey(event, text: event.charactersIgnoringModifiers ?? "")
            return
        }
        withTextInputEvent(event) { host.inputInterpretKeyEvents([event]) }
    }

    func withTextInputEvent(_ event: NSEvent, perform body: () -> Void) {
        let previous = pendingEvent
        let previousComposing = pendingEventComposing
        pendingEvent = event
        pendingEventComposing = hasMarkedText()
        defer {
            pendingEvent = previous
            pendingEventComposing = previousComposing
        }
        withInputContextActivity(body)
    }

    func withInputContextActivity(_ body: () -> Void) {
        inputContextActivityDepth += 1
        defer { inputContextActivityDepth -= 1 }
        body()
    }

    @discardableResult
    func clearComposition() -> Bool {
        let composing = hasMarkedText()
        withInputContextActivity {
            unmarkText()
            if composing { host?.inputDiscardMarkedText() }
        }
        return composing
    }

    private func sendKey(_ event: NSEvent, text: String) {
        let unshifted = event.characters(byApplyingModifiers: [])?.unicodeScalars
        let codepoint = unshifted?.count == 1 ? unshifted?.first?.value ?? 0 : 0
        if sendKeyCode(event.keyCode, modifiers: modifiers(event), text: text,
                       unshifted: codepoint, action: event.isARepeat ? 2 : 1) > 0 {
            encodedKeys.insert(event.keyCode)
            if event.modifierFlags.contains(.option) {
                remappedKeys[event.keyCode] = TerminalKeyBinding(code: event.keyCode, modifiers: modifiers(event), text: text, unshifted: codepoint, logicalAlt: false)
            } else {
                remappedKeys.removeValue(forKey: event.keyCode)
            }
        }
    }

    func keyUp(with event: NSEvent) {
        let encoded = encodedKeys.remove(event.keyCode) != nil
        let binding = remappedKeys.removeValue(forKey: event.keyCode)
        guard encoded, !hasMarkedText() else { return }
        if let binding {
            sendKeyCode(binding.code, modifiers: binding.modifiers, text: "", unshifted: binding.unshifted, action: 0,
                        logicalAlt: binding.logicalAlt)
            return
        }
        let unshifted = event.characters(byApplyingModifiers: [])?.unicodeScalars
        let codepoint = unshifted?.count == 1 ? unshifted?.first?.value ?? 0 : 0
        sendKeyCode(event.keyCode, modifiers: modifiers(event), text: "", unshifted: codepoint, action: 0)
    }

    @discardableResult
    private func sendKeyCode(_ code: UInt16, modifiers: UInt8, text: String,
                             unshifted: UInt32 = 0, action: UInt8 = 1, logicalAlt: Bool = false) -> Int {
        guard let host, host.inputCanReceiveTextInputCallbacks else { return 0 }
        let validText = text.unicodeScalars.allSatisfy { $0.value >= 32 && $0.value != 127 && !(0xf700...0xf8ff).contains($0.value) }
        var bytes = [CChar](repeating: 0, count: 1024)
        let count = text.withCString { pointer in
            var input = TCKeyEvent(mac_keycode: code, modifiers: modifiers, action: action,
                                   unshifted_codepoint: unshifted, text: validText ? pointer : nil,
                                   text_length: validText ? text.utf8.count : 0, logical_alt: logicalAlt)
            return tc_terminal_key_event(host.pane.engine, &input, &bytes, bytes.count)
        }
        host.pane.send(Data(bytes: bytes, count: count))
        return count
    }

    func insertText(_ string: Any, replacementRange: NSRange) {
        guard let host, host.inputCanReceiveTextInputCallbacks else { return }
        host.pane.markDesktopInteraction()
        let text = (string as? NSAttributedString)?.string ?? (string as? String ?? "")
        let composing = marked.length > 0 || pendingEventComposing
        unmarkText()
        if let event = pendingEvent, !composing,
           text.utf8.count == 1 || (event.modifierFlags.contains(.option) && text.count == 1) {
            sendKey(event, text: text)
        } else {
            host.pane.send(Data(text.utf8))
        }
        returnToBottom()
    }

    func doCommand(by selector: Selector) {
        guard let host, host.inputCanReceiveTextInputCallbacks else { return }
        if NSStringFromSelector(selector) == "cancelOperation:", hasMarkedText() {
            clearComposition()
            return
        }
        if let event = pendingEvent { sendKey(event, text: event.charactersIgnoringModifiers ?? "") }
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        guard let host, host.inputCanReceiveTextInputCallbacks else { return }
        if pendingEvent != nil { pendingEventComposing = true }
        let text = (string as? NSAttributedString)?.string ?? (string as? String ?? "")
        marked = NSAttributedString(string: text, attributes: markedAttributes(host: host))
        let location = selectedRange.location == NSNotFound ? marked.length : min(selectedRange.location, marked.length)
        markedSelection = NSRange(location: location, length: min(selectedRange.length, marked.length - location))
        host.inputReconcileCursorBlinkTimer()
        host.inputHandlePreeditChanged()
        host.inputInvalidateCharacterCoordinates()
    }

    private func markedAttributes(host: TerminalInputHost) -> [NSAttributedString.Key: Any] {
        let space = host.inputColorPreferences.space
        let renderTheme = host.inputRenderTheme
        let themeColors = host.inputThemeColors
        let fg = space.color(renderTheme.role("foreground", fallback: themeColors.foreground, space: space))
        let bg: NSColor = host.inputDelegatesDefaultBackground
            ? .clear
            : space.color(renderTheme.role("background", fallback: themeColors.background, space: space))
        return [
            .font: host.inputFont,
            .ligature: host.inputTypography.ligatures ? 1 : 0,
            .foregroundColor: fg,
            .backgroundColor: bg,
            .underlineStyle: NSUnderlineStyle.single.rawValue
        ]
    }

    func refreshMarkedStyle() {
        guard let host, hasMarkedText() else { return }
        marked = NSAttributedString(string: marked.string, attributes: markedAttributes(host: host))
        host.inputHandlePreeditChanged()
        host.inputInvalidateCharacterCoordinates()
    }

    func compositionLayout() -> PreeditLayout? {
        guard let host else { return nil }
        var current = TCCursor()
        guard hasMarkedText(), tc_terminal_cursor(host.pane.engine, &current) else { return nil }
        let bounds = host.inputBounds
        return PreeditLayout(
            text: marked,
            cursor: host.inputCellRect(Int(current.column), Int(current.row)),
            viewport: NSRect(
                x: host.inputHorizontalInset,
                y: host.inputTopInset,
                width: max(0, bounds.width - host.inputHorizontalInset * 2),
                height: max(0, bounds.height - host.inputTopInset - host.inputBottomInset)
            )
        )
    }

    func unmarkText() {
        let composing = hasMarkedText()
        if composing, pendingEvent != nil { pendingEventComposing = true }
        marked = NSAttributedString(string: "")
        markedSelection = NSRange(location: 0, length: 0)
        if composing { host?.inputRestartCursorBlink() }
        else { host?.inputHandlePreeditChanged() }
    }

    func hasMarkedText() -> Bool { marked.length > 0 }
    func markedRange() -> NSRange { hasMarkedText() ? NSRange(location: 0, length: marked.length) : NSRange(location: NSNotFound, length: 0) }
    func selectedRange() -> NSRange { markedSelection }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [.font, .foregroundColor, .backgroundColor, .underlineStyle] }

    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        actualRange?.pointee = NSRange(location: NSNotFound, length: 0)
        guard hasMarkedText(), range.location < marked.length, range.length > 0 else { return nil }
        let valid = NSRange(location: range.location, length: min(range.length, marked.length - range.location))
        actualRange?.pointee = valid
        return marked.attributedSubstring(from: valid)
    }

    func characterIndex(for point: NSPoint) -> Int {
        guard let host, let window = host.inputWindow, let layout = compositionLayout() else { return 0 }
        let local = host.inputConvertFromWindow(window.convertFromScreen(NSRect(origin: point, size: .zero)).origin)
        return layout.characterIndex(at: local)
    }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        actualRange?.pointee = NSRange(location: 0, length: 0)
        guard let host, let window = host.inputWindow else { return .zero }
        let rect: NSRect
        if let layout = compositionLayout() {
            rect = layout.firstRect(for: range.location == NSNotFound ? markedSelection : range, actualRange: actualRange)
        } else {
            var current = TCCursor()
            guard tc_terminal_cursor(host.pane.engine, &current) else { return .zero }
            let cell = host.inputCellRect(Int(current.column), Int(current.row))
            rect = NSRect(x: cell.minX, y: cell.minY, width: 0, height: cell.height)
        }
        return window.convertToScreen(host.inputConvertToWindow(rect))
    }
}
