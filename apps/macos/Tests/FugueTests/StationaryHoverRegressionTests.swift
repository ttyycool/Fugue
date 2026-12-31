import AppKit
import Combine
import XCTest
@testable import Fugue
import FugueTestDefaults

final class StationaryHoverRegressionTests: XCTestCase {
    private var savedInitialDelay: TimeInterval = 0
    private var savedWarmDelay: TimeInterval = 0
    private var savedWarmWindow: TimeInterval = 0
    private var savedFadeDuration: TimeInterval = 0
    private var savedCardDelay: TimeInterval = 0

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        savedInitialDelay = ShortcutToolTipController.initialDelay
        savedWarmDelay = ShortcutToolTipController.warmDelay
        savedWarmWindow = ShortcutToolTipController.warmWindow
        savedFadeDuration = ShortcutToolTipController.fadeDuration
        savedCardDelay = TabHoverCardController.hoverDelay
        ShortcutToolTipController.shared.dismiss()
        PaneHeaderButton.appIsActive = { true }
    }

    override func tearDown() {
        ShortcutToolTipController.shared.dismiss()
        ShortcutToolTipController.initialDelay = savedInitialDelay
        ShortcutToolTipController.warmDelay = savedWarmDelay
        ShortcutToolTipController.warmWindow = savedWarmWindow
        ShortcutToolTipController.fadeDuration = savedFadeDuration
        TabHoverCardController.hoverDelay = savedCardDelay
        PaneHeaderButton.appIsActive = { NSApp.isActive }
        super.tearDown()
    }

    private func spin(_ seconds: TimeInterval = 0.08) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private func makeDefaults(_ suffix: String) throws -> (String, UserDefaults) {
        let suite = TestDefaults.name("com.fugue.tests.stationary-hover.\(suffix).\(UUID().uuidString)")
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defaults.removePersistentDomain(forName: suite)
        return (suite, defaults)
    }

    private func views<T: NSView>(_ type: T.Type, in root: NSView) -> [T] {
        var result: [T] = []
        var stack: [NSView] = [root]
        while let current = stack.popLast() {
            if let match = current as? T { result.append(match) }
            stack.append(contentsOf: current.subviews)
        }
        return result
    }

    private func makeHeader(
        paneID: UUID = UUID(),
        eligible: @escaping () -> Bool = { true },
        commandsAdmitted: @escaping () -> Bool = { true },
        commands: [PaneHeaderCommand]? = nil
    ) -> (NSWindow, PaneHeaderView) {
        let window = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: 640, height: 120),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.orderBack(nil)
        let header = PaneHeaderView(frame: NSRect(x: 0, y: 40, width: 640, height: 36))
        window.contentView?.addSubview(header)
        let resolvedCommands = commands ?? [
            PaneHeaderCommand(
                id: .splitRight,
                symbol: "rectangle.split.2x1",
                label: "Split Right",
                toolTip: ShortcutTip("Split Right", shortcut: "⌘D"),
                enabled: true,
                action: {}
            ),
            PaneHeaderCommand(
                id: .closePane,
                symbol: "xmark",
                label: "Close Pane",
                toolTip: ShortcutTip("Close Pane", shortcut: "⌘W"),
                enabled: true,
                action: {}
            )
        ]
        header.configure(PaneHeader(
            paneID: paneID,
            paneStyle: .comfortable,
            title: "zsh",
            path: "~/repos",
            exited: nil,
            symbol: "terminal",
            foreground: NSColor(rgb: 0x40374F),
            secondary: NSColor(rgb: 0x6F677C),
            opacity: 1,
            showsActions: true,
            status: nil,
            commands: resolvedCommands,
            eligible: eligible,
            focus: {},
            commandsAdmitted: commandsAdmitted
        ))
        header.layoutSubtreeIfNeeded()
        return (window, header)
    }

    func testIneligibleOrZoomedOutPaneHeaderAndButtonsRejectHoverAndClearActiveHover() throws {
        var eligible = true
        let paneID = UUID()
        let (window, header) = makeHeader(paneID: paneID, eligible: { eligible })
        defer { window.close() }

        let button = try XCTUnwrap(header.subviews.compactMap { $0 as? PaneHeaderButton }.first)
        let buttonWindowPoint = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
        let headerEnter = try XCTUnwrap(NSEvent.enterExitEvent(
            with: .mouseEntered, location: buttonWindowPoint, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, trackingNumber: 0, userData: nil
        ))
        let buttonEnter = try XCTUnwrap(NSEvent.enterExitEvent(
            with: .mouseEntered, location: buttonWindowPoint, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, trackingNumber: 0, userData: nil
        ))

        header.mouseEntered(with: headerEnter)
        button.mouseEntered(with: buttonEnter)
        XCTAssertTrue(header.headerHovered)
        XCTAssertTrue(button.hovering)
        XCTAssertTrue(ShortcutToolTipController.shared.owner === button)

        // Simulate zooming a sibling pane: the view stays mounted (opacity 0), but eligible becomes false.
        eligible = false
        header.configure(PaneHeader(
            paneID: paneID,
            paneStyle: .comfortable,
            title: "zsh",
            path: "~/repos",
            exited: nil,
            symbol: "terminal",
            foreground: NSColor(rgb: 0x40374F),
            secondary: NSColor(rgb: 0x6F677C),
            opacity: 1,
            showsActions: true,
            status: nil,
            commands: [
                PaneHeaderCommand(id: .splitRight, symbol: "rectangle.split.2x1", label: "Split Right", toolTip: ShortcutTip("Split Right", shortcut: "⌘D"), enabled: true, action: {}),
                PaneHeaderCommand(id: .closePane, symbol: "xmark", label: "Close Pane", toolTip: ShortcutTip("Close Pane", shortcut: "⌘W"), enabled: true, action: {})
            ],
            eligible: { eligible },
            focus: {}
        ))
        XCTAssertFalse(header.headerHovered)
        XCTAssertFalse(header.titleHovered)
        XCTAssertFalse(button.hovering)
        XCTAssertNil(ShortcutToolTipController.shared.owner)

        // Subsequent tracking events on the zoomed-out sibling must be ignored.
        header.mouseEntered(with: headerEnter)
        button.mouseEntered(with: buttonEnter)
        XCTAssertFalse(header.headerHovered)
        XCTAssertFalse(button.hovering)
        XCTAssertNil(ShortcutToolTipController.shared.owner)
    }

    func testOccludedPaneHeaderAndButtonsRejectHoverBehindCoveringView() throws {
        let paneID = UUID()
        let (window, header) = makeHeader(paneID: paneID)
        defer { window.close() }

        let button = try XCTUnwrap(header.subviews.compactMap { $0 as? PaneHeaderButton }.first)
        let buttonWindowPoint = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
        let titleWindowPoint = header.convert(NSPoint(x: header.titleRegion.midX, y: header.titleRegion.midY), to: nil)

        // Cover the docked header with a sibling view (e.g. a floating pane card on top).
        let occluder = NSView(frame: header.frame)
        window.contentView?.addSubview(occluder)

        XCTAssertFalse(header.receivesPointerHover(at: buttonWindowPoint))
        let enter = try XCTUnwrap(NSEvent.enterExitEvent(
            with: .mouseEntered, location: buttonWindowPoint, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, trackingNumber: 0, userData: nil
        ))
        let move = try XCTUnwrap(NSEvent.mouseEvent(
            with: .mouseMoved, location: titleWindowPoint, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, clickCount: 0, pressure: 0
        ))
        header.mouseEntered(with: enter)
        header.mouseMoved(with: move)
        button.mouseEntered(with: enter)
        XCTAssertFalse(header.headerHovered)
        XCTAssertFalse(header.titleHovered)
        XCTAssertFalse(button.hovering)
        XCTAssertNil(ShortcutToolTipController.shared.owner)

        occluder.removeFromSuperview()

        // A FloatingPointerView belonging to a different pane still occludes this header.
        let otherFloating = FloatingPointerView(resizeEdge: nil, groupID: UUID(), focus: {}, drag: { _ in .zero })
        otherFloating.paneID = UUID()
        otherFloating.frame = header.frame
        window.contentView?.addSubview(otherFloating)
        XCTAssertFalse(header.receivesPointerHover(at: titleWindowPoint))
        otherFloating.removeFromSuperview()

        // This header's own move handle overlay still allows header hover.
        let ownFloating = FloatingPointerView(resizeEdge: nil, groupID: UUID(), focus: {}, drag: { _ in .zero })
        ownFloating.paneID = paneID
        ownFloating.frame = header.frame
        window.contentView?.addSubview(ownFloating)
        XCTAssertTrue(header.receivesPointerHover(at: titleWindowPoint))
    }

    func testHiddenAlphaZeroViewRejectsShortcutTipTrackerAndDisablingTrackingRemovesArea() throws {
        let window = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: 300, height: 200),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.close() }

        let alphaZeroContainer = NSView(frame: NSRect(x: 10, y: 10, width: 40, height: 30))
        alphaZeroContainer.alphaValue = 0
        let hiddenTracker = ShortcutTipTrackingView(frame: alphaZeroContainer.bounds)
        hiddenTracker.tip = ShortcutTip("Close Tab")
        alphaZeroContainer.addSubview(hiddenTracker)
        window.contentView?.addSubview(alphaZeroContainer)

        let enterZero = try XCTUnwrap(NSEvent.enterExitEvent(
            with: .mouseEntered, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil,
            eventNumber: 0, trackingNumber: 0, userData: nil
        ))
        hiddenTracker.mouseEntered(with: enterZero)
        XCTAssertNil(ShortcutToolTipController.shared.owner, "an opacity-0 tracker must not trigger a tooltip")

        let tracker = ShortcutTipTrackingView(frame: NSRect(x: 80, y: 10, width: 40, height: 30))
        tracker.tip = ShortcutTip("Collapse Session")
        tracker.trackingEnabled = false
        window.contentView?.addSubview(tracker)
        tracker.updateTrackingAreas()

        XCTAssertEqual(tracker.tip?.title, "Collapse Session", "disabling tracking keeps tip metadata inspectable")
        XCTAssertTrue(tracker.trackingAreas.isEmpty, "disabled tracker registers no NSTrackingArea")
        tracker.mouseEntered(with: enterZero)
        XCTAssertNil(ShortcutToolTipController.shared.owner)

        tracker.trackingEnabled = true
        XCTAssertFalse(tracker.trackingAreas.isEmpty)
        tracker.mouseEntered(with: enterZero)
        XCTAssertTrue(ShortcutToolTipController.shared.owner === tracker)

        tracker.trackingEnabled = false
        XCTAssertNil(ShortcutToolTipController.shared.owner, "disabling tracking exits any owned tooltip")
        XCTAssertTrue(tracker.trackingAreas.isEmpty)
    }

    func testRealTrackingMouseEnteredVerifiesPointerBeforePresentingTipAndMenuDismisses() throws {
        ShortcutToolTipController.initialDelay = 0.06
        ShortcutToolTipController.fadeDuration = 0

        let window = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: 300, height: 200),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.close() }

        let tracker = ShortcutTipTrackingView(frame: NSRect(x: 20, y: 20, width: 40, height: 30))
        tracker.tip = ShortcutTip("New Tab", shortcut: "⌘T")
        window.contentView?.addSubview(tracker)

        // Non-zero trackingNumber simulates a real AppKit NSTrackingArea event whose exit was missed.
        let centerInWindow = tracker.convert(NSPoint(x: tracker.bounds.midX, y: tracker.bounds.midY), to: nil)
        let realEnter = try XCTUnwrap(NSEvent.enterExitEvent(
            with: .mouseEntered, location: centerInWindow, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, trackingNumber: 42, userData: nil
        ))
        tracker.mouseEntered(with: realEnter)
        spin(0.18)
        XCTAssertFalse(ShortcutToolTipController.shared.isVisible, "delayed presentation must verify live pointer is still inside view")

        // Menu tracking immediately dismisses an active tooltip.
        let tips = ShortcutToolTipController.shared
        tips.hover(tracker, tip: ShortcutTip("New Tab", shortcut: "⌘T"), palette: .system(dark: false)) { tracker.bounds }
        spin(0.14)
        XCTAssertTrue(tips.isVisible)
        NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: nil)
        spin(0.05)
        XCTAssertFalse(tips.isVisible)
    }

    func testPaneHeaderMenuEndNotificationReconcilesStaleHover() throws {
        let (window, header) = makeHeader()
        defer { window.close() }

        let button = try XCTUnwrap(header.subviews.compactMap { $0 as? PaneHeaderButton }.first)
        let enterZero = try XCTUnwrap(NSEvent.enterExitEvent(
            with: .mouseEntered, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil,
            eventNumber: 0, trackingNumber: 0, userData: nil
        ))
        button.mouseEntered(with: enterZero)
        XCTAssertTrue(button.hovering)

        NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: nil)
        spin(0.05)
        XCTAssertFalse(button.hovering, "stale button hover clears after a menu ends when pointer is elsewhere")
        XCTAssertFalse(header.headerHovered)
    }

    func testTabStripStationaryGeometryUpdateDoesNotArmNewHoverCardAndMenuDismisses() throws {
        let (suite, defaults) = try makeDefaults("tab-strip")
        defer { defaults.removeTestSuite(named: suite) }
        defaults.set("left", forKey: "tabStyle")
        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults)
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.close() }
        let model = window.model
        model.newTab()
        spin(0.35)

        let root = try XCTUnwrap(window.contentView?.superview)
        let strip = try XCTUnwrap(views(NativeTabStripView.self, in: root).first(where: \.vertical))
        let tab = try XCTUnwrap(model.selectedTab)
        let frame = try XCTUnwrap(strip.tabFrames[tab])
        var local = NSPoint(x: frame.midX - 40, y: frame.midY)
        if !strip.host.isFlipped { local.y = strip.host.bounds.height - local.y }
        let tabWindowPoint = strip.host.convert(local, to: nil)

        TabHoverCardController.hoverDelay = 0.05
        defer { strip.tabInput.hoverCard.dismissImmediately() }

        // A stationary layout/geometry update must not start a brand-new hover card timer.
        strip.tabInput.hover(at: tabWindowPoint, allowsHoverCard: true, allowNewHoverCard: false)
        XCTAssertFalse(strip.tabInput.hoverCard.hasPendingShowTimer)
        XCTAssertNil(strip.tabInput.hoverCard.presentedTabID)

        // A real pointer move arms the hover card timer; mouseExited clears it even if the
        // exit event reports a location inside the strip bounds.
        strip.tabInput.hover(at: tabWindowPoint, allowsHoverCard: true, allowNewHoverCard: true)
        XCTAssertTrue(strip.tabInput.hoverCard.hasPendingShowTimer)
        XCTAssertEqual(strip.tabInput.hoverCard.hoveredTabID, tab)

        let exitEvent = try XCTUnwrap(NSEvent.enterExitEvent(
            with: .mouseExited, location: tabWindowPoint, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, trackingNumber: 0, userData: nil
        ))
        strip.mouseExited(with: exitEvent)
        XCTAssertFalse(strip.tabInput.hoverCard.hasPendingShowTimer)
        XCTAssertNil(strip.tabInput.hoverCard.hoveredTabID)

        // Opening a menu dismisses an active hover card, and an open session popup blocks new cards.
        let anchor = NSRect(x: 100, y: 700, width: 240, height: 32)
        strip.tabInput.hoverCard.presentImmediately(tabID: tab, screenRect: anchor, style: .left, window: window, model: model)
        XCTAssertEqual(strip.tabInput.hoverCard.presentedTabID, tab)

        NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: nil)
        spin(0.05)
        XCTAssertNil(strip.tabInput.hoverCard.presentedTabID)

        model.showSessionPopup = true
        strip.tabInput.hoverCard.presentImmediately(
            tabID: tab,
            screenRect: anchor,
            style: .left,
            window: window,
            model: model
        )
        XCTAssertNil(strip.tabInput.hoverCard.presentedTabID, "session popup open blocks tab hover cards")
    }

    func testHoverInterruptionCenterPublishesOnMenuAndFocusLoss() {
        let window = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: 200, height: 120),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        var count = 0
        let cancellable = HoverInterruptionCenter.shared.reset.sink { count += 1 }
        defer { cancellable.cancel() }

        NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: nil)
        NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: nil)
        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        spin(0.05)
        XCTAssertGreaterThanOrEqual(count, 4)
    }
}
