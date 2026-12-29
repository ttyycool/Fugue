import AppKit
import XCTest
@testable import Fugue

final class PaneHeaderActionTests: XCTestCase {
    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        _ = NSApp.setActivationPolicy(.prohibited)
    }
    private func configuration(_ pane: UUID, commands: [PaneHeaderCommand]) -> PaneHeader {
        PaneHeader(paneID: pane, paneStyle: .comfortable, title: "fixture", path: "/tmp", exited: nil,
            symbol: "terminal", foreground: .labelColor, secondary: .secondaryLabelColor,
            opacity: 1, showsActions: true, status: nil, commands: commands, eligible: { true }, focus: {})
    }
    private func button(_ header: PaneHeaderView, _ label: String) throws -> NSButton {
        try XCTUnwrap(header.subviews.compactMap { $0 as? NSButton }.first { $0.accessibilityLabel() == label && !$0.isHidden })
    }
    private func dispatchQueuedAction(_ button: NSButton) throws {
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(button.action), to: try XCTUnwrap(button.target), from: button))
    }

    func testQueuedSplitCannotTurnIntoRestoreAfterHeaderReconfiguration() throws {
        let header = PaneHeaderView(), pane = UUID()
        var splits = 0, restores = 0
        header.configure(configuration(pane, commands: [
            PaneHeaderCommand(id: .splitRight, symbol: "rectangle.split.2x1", label: "Split right", enabled: true, action: { splits += 1 }),
            PaneHeaderCommand(id: .closePane, symbol: "xmark", label: "Close pane", enabled: true, action: {})
        ]))
        let oldSplit = try button(header, "Split right")
        header.configure(configuration(pane, commands: [
            PaneHeaderCommand(id: .restorePane, symbol: "arrow.down.right.and.arrow.up.left", label: "Restore pane", enabled: true, action: { restores += 1 }),
            PaneHeaderCommand(id: .closePane, symbol: "xmark", label: "Close pane", enabled: true, action: {})
        ]))
        try dispatchQueuedAction(oldSplit)
        XCTAssertEqual(splits, 0)
        XCTAssertEqual(restores, 0, "A delayed split callback must not execute the new occupant of its slot")
        try dispatchQueuedAction(try button(header, "Restore pane"))
        XCTAssertEqual(restores, 1)
    }

    func testHiddenThenRestoredHeaderRejectsButtonsFromPreviousPresentation() throws {
        let header = PaneHeaderView(), pane = UUID()
        var calls = 0
        var config = configuration(pane, commands: [PaneHeaderCommand(id: .closePane, symbol: "xmark", label: "Close pane", enabled: true, action: { calls += 1 })])
        header.configure(config)
        let oldClose = try button(header, "Close pane")
        config.visible = false; config.presentationRevision += 1
        header.configure(config)
        XCTAssertTrue(header.isHidden)
        try dispatchQueuedAction(oldClose)
        XCTAssertEqual(calls, 0)
        config.visible = true; config.presentationRevision += 1
        header.configure(config)
        try dispatchQueuedAction(oldClose)
        XCTAssertEqual(calls, 0)
        try dispatchQueuedAction(try button(header, "Close pane"))
        XCTAssertEqual(calls, 1)
    }

    func testQueuedActionCannotFollowAHeaderIntoAnotherPaneOwner() throws {
        let header = PaneHeaderView()
        var firstCalls = 0, secondCalls = 0
        header.configure(configuration(UUID(), commands: [
            PaneHeaderCommand(id: .closePane, symbol: "xmark", label: "Close pane", enabled: true, action: { firstCalls += 1 })
        ]))
        let oldClose = try button(header, "Close pane")
        header.configure(configuration(UUID(), commands: [
            PaneHeaderCommand(id: .closePane, symbol: "xmark", label: "Close pane", enabled: true, action: { secondCalls += 1 })
        ]))
        try dispatchQueuedAction(oldClose)
        XCTAssertEqual(firstCalls, 0)
        XCTAssertEqual(secondCalls, 0, "A retained old native button cannot close a new pane")
        try dispatchQueuedAction(try button(header, "Close pane"))
        XCTAssertEqual(secondCalls, 1)
    }

    func testRetiredPresentationCannotDispatchAfterSamePaneIsConfiguredAgain() throws {
        let header = PaneHeaderView(), pane = UUID()
        var calls = 0
        let config = configuration(pane, commands: [PaneHeaderCommand(id: .closePane, symbol: "xmark", label: "Close pane", enabled: true, action: { calls += 1 })])
        header.configure(config)
        let old = try button(header, "Close pane")
        header.retirePresentation()
        try dispatchQueuedAction(old)
        XCTAssertEqual(calls, 0)
        XCTAssertFalse(old.acceptsFirstResponder)
        header.configure(config)
        try dispatchQueuedAction(old)
        XCTAssertEqual(calls, 0)
        try dispatchQueuedAction(try button(header, "Close pane"))
        XCTAssertEqual(calls, 1)
    }

    func testLiveAdmissionRejectsActionsFocusAndAXBeforeViewReconfiguration() throws {
        let header = PaneHeaderView()
        var calls = 0, focusedAndNotModal = true, commandStillCurrent = true
        var config = configuration(UUID(), commands: [PaneHeaderCommand(id: .floatPane, symbol: "rectangle.on.rectangle", label: "Float pane", enabled: true, action: { calls += 1 }, admitted: { commandStillCurrent })])
        config.commandsAdmitted = { focusedAndNotModal }
        header.configure(config)
        let control = try button(header, "Float pane")
        commandStillCurrent = false
        try dispatchQueuedAction(control)
        XCTAssertEqual(calls, 0)
        XCTAssertFalse(control.acceptsFirstResponder)
        XCTAssertTrue(control.isAccessibilityHidden())
        XCTAssertNil(control.hitTest(.zero))
        commandStillCurrent = true; focusedAndNotModal = false
        try dispatchQueuedAction(control)
        XCTAssertEqual(calls, 0)
        XCTAssertFalse(control.canBecomeKeyView)
        focusedAndNotModal = true
        try dispatchQueuedAction(control)
        XCTAssertEqual(calls, 1)
    }

    func testDisabledPaneHeaderButtonsUseReducedOpacityForVisualDistinction() throws {
        let header = PaneHeaderView(), pane = UUID()
        header.configure(configuration(pane, commands: [
            PaneHeaderCommand(id: .splitRight, symbol: "rectangle.split.2x1", label: "Split right", enabled: true, action: {}),
            PaneHeaderCommand(id: .floatPane, symbol: "rectangle.on.rectangle", label: "Float pane", enabled: false, action: {}),
            PaneHeaderCommand(id: .zoomPane, symbol: "arrow.up.left.and.arrow.down.right", label: "Zoom pane", enabled: false, action: {}),
            PaneHeaderCommand(id: .closePane, symbol: "xmark", label: "Close pane", enabled: false, action: {})
        ]))
        let splitButton = try button(header, "Split right")
        let floatButton = try button(header, "Float pane")
        let zoomButton = try button(header, "Zoom pane")
        let closeButton = try button(header, "Close pane")
        // Build 1758: actions use the secondary color at 48%; a disabled action
        // keeps under a fifth of that, while the hover wash stays full strength.
        func alpha(_ button: NSButton) -> CGFloat { button.contentTintColor?.alphaComponent ?? -1 }
        XCTAssertEqual(alpha(splitButton), PaneHeaderButton.idleTintAlpha, accuracy: 0.001)
        for disabled in [floatButton, zoomButton, closeButton] {
            XCTAssertEqual(alpha(disabled), PaneHeaderButton.idleTintAlpha * PaneHeaderButton.disabledOpacity, accuracy: 0.001)
            XCTAssertEqual(disabled.alphaValue, 1.0, accuracy: 0.001)
        }
        XCTAssertLessThan(PaneHeaderButton.disabledOpacity, 0.5)
        let enter = NSEvent.enterExitEvent(with: .mouseEntered, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil)!
        let exit = NSEvent.enterExitEvent(with: .mouseExited, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil)!
        splitButton.mouseEntered(with: enter)
        XCTAssertEqual(alpha(splitButton), PaneHeaderButton.hoverTintAlpha, accuracy: 0.001)
        splitButton.mouseExited(with: exit)
        XCTAssertEqual(alpha(splitButton), PaneHeaderButton.idleTintAlpha, accuracy: 0.001)

        header.configure(configuration(pane, commands: [
            PaneHeaderCommand(id: .splitRight, symbol: "rectangle.split.2x1", label: "Split right", enabled: true, action: {}),
            PaneHeaderCommand(id: .closePane, symbol: "xmark", label: "Close pane", enabled: true, action: {})
        ]))
        XCTAssertEqual(try button(header, "Close pane").contentTintColor?.alphaComponent ?? -1, PaneHeaderButton.idleTintAlpha, accuracy: 0.001)
    }

    func testUnfocusedHoverRevealsActionButtonsAtFullAlphaWhileKeepingTitleDimmed() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 80), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let header = PaneHeaderView(frame: NSRect(x: 0, y: 0, width: 480, height: 36))
        window.contentView?.addSubview(header)

        let commands = [
            PaneHeaderCommand(id: .splitRight, symbol: "rectangle.split.2x1", label: "Split Right", enabled: true, action: {}),
            PaneHeaderCommand(id: .closePane, symbol: "xmark", label: "Close Pane", enabled: true, action: {})
        ]
        header.configure(PaneHeader(
            paneID: UUID(), paneStyle: .comfortable, title: "zsh", path: "~/repos", exited: nil,
            symbol: "terminal", foreground: .labelColor, secondary: .secondaryLabelColor,
            opacity: 0.6, showsActions: false, revealsActionsOnHover: true, status: nil,
            commands: commands, eligible: { true }, focus: {}
        ))
        header.layoutSubtreeIfNeeded()

        let buttons = header.subviews.compactMap { $0 as? PaneHeaderButton }
        XCTAssertEqual(buttons.count, 2)
        XCTAssertTrue(buttons.allSatisfy(\.isHidden))
        XCTAssertEqual(header.alphaValue, 0.6, accuracy: 0.001)
        let titleField = try XCTUnwrap(header.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue == "zsh" })
        XCTAssertEqual(titleField.alphaValue, 1.0, accuracy: 0.001)

        let insidePoint = header.convert(NSPoint(x: 240, y: 18), to: nil)
        let enter = try XCTUnwrap(NSEvent.enterExitEvent(with: .mouseEntered, location: insidePoint, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil))
        header.mouseEntered(with: enter)
        XCTAssertTrue(header.headerHovered)
        XCTAssertEqual(header.alphaValue, 1.0, accuracy: 0.001)
        XCTAssertEqual(titleField.alphaValue, 0.6, accuracy: 0.001)
        for btn in buttons {
            XCTAssertFalse(btn.isHidden)
            XCTAssertEqual(btn.alphaValue, 1.0, accuracy: 0.001)
            XCTAssertEqual(btn.contentTintColor?.alphaComponent ?? -1, PaneHeaderButton.idleTintAlpha, accuracy: 0.001)
        }

        let exit = try XCTUnwrap(NSEvent.enterExitEvent(with: .mouseExited, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil))
        header.mouseExited(with: exit)
        XCTAssertFalse(header.headerHovered)
        XCTAssertEqual(header.alphaValue, 0.6, accuracy: 0.001)
        XCTAssertEqual(titleField.alphaValue, 1.0, accuracy: 0.001)
        XCTAssertTrue(buttons.allSatisfy(\.isHidden))
    }

    func testChromeAnimationPreservesLeadingInsetAcrossPresentationRevisionBump() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let root = try XCTUnwrap(window.contentView)
        let pane = UUID()
        var closeCalls = 0
        let header = PaneHeaderView(frame: NSRect(x: 8, y: root.bounds.height - 8 - PaneGeometry.headerHeight, width: 1264, height: PaneGeometry.headerHeight))
        root.addSubview(header)

        let spring = WorkspaceAnimationStyle.snappy.spring(chrome: true, reduceMotion: false)
        var config = configuration(pane, commands: [
            PaneHeaderCommand(id: .closePane, symbol: "xmark", label: "Close pane", enabled: true, action: { closeCalls += 1 })
        ])
        config.tabStyle = .left
        config.chrome = PaneHeaderChromeInsets(leading: 116, trailing: 0)
        config.chromeSpring = spring
        config.presentationRevision = 1
        header.configure(config)
        header.layoutSubtreeIfNeeded()
        let staleClose = try button(header, "Close pane")
        XCTAssertEqual(header.presentedChrome.leading, 116, accuracy: 0.01)
        XCTAssertGreaterThanOrEqual(root.convert(NSPoint(x: header.iconSlotMinX, y: 0), from: header).x, 130)

        // Sidebar reveal bumps presentationRevision and targets chrome.leading = 0 while frame.minX is still 8.
        config.chrome = PaneHeaderChromeInsets(leading: 0, trailing: 0)
        config.presentationRevision = 2
        header.configure(config)
        header.layoutSubtreeIfNeeded()
        XCTAssertEqual(header.presentedChrome.leading, 116, accuracy: 1.0, "Chrome inset must animate rather than snap to 0 on revision bump")
        XCTAssertGreaterThanOrEqual(root.convert(NSPoint(x: header.iconSlotMinX, y: 0), from: header).x, 130)
        // Stale buttons from the previous presentationRevision must still be rejected.
        try dispatchQueuedAction(staleClose)
        XCTAssertEqual(closeCalls, 0)

        // Even after the spring settles, a docked titlebar-band header still clears traffic lights until its frame slides right.
        RunLoop.main.run(until: Date().addingTimeInterval(0.45))
        header.layoutSubtreeIfNeeded()
        XCTAssertEqual(header.presentedChrome.leading, 0, accuracy: 0.01)
        XCTAssertGreaterThanOrEqual(root.convert(NSPoint(x: header.iconSlotMinX, y: 0), from: header).x, 130)

        // Once the sidebar has opened and moved the header to x = 240, leading chrome settles cleanly to 0.
        header.frame = NSRect(x: 240, y: root.bounds.height - 8 - PaneGeometry.headerHeight, width: 1032, height: PaneGeometry.headerHeight)
        header.needsLayout = true
        header.layoutSubtreeIfNeeded()
        XCTAssertEqual(header.iconSlotMinX, PaneStyleGeometry(style: .comfortable, floating: false, tabStyle: .left).headerLeading, accuracy: 0.01)
    }
}
