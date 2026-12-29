import XCTest
import SwiftUI
@testable import Fugue
import FugueTestDefaults

/// Hover behavior measured on Build 1758 by moving the pointer over its chrome
/// and polling its windows: the reference app replaces system tooltips with a themed
/// shortcut tip, gives each control family its own hover wash, previews the
/// filter capsule, shows a card for every tab, and marks the pane title as a
/// move handle.
final class Baseline1758HoverParityTests: XCTestCase {
    private var savedDelays: (TimeInterval, TimeInterval, TimeInterval, TimeInterval) = (0, 0, 0, 0)

    override func setUp() {
        super.setUp()
        savedDelays = (ShortcutToolTipController.initialDelay, ShortcutToolTipController.warmDelay,
                       ShortcutToolTipController.warmWindow, ShortcutToolTipController.fadeDuration)
    }

    override func tearDown() {
        ShortcutToolTipController.shared.dismiss()
        (ShortcutToolTipController.initialDelay, ShortcutToolTipController.warmDelay,
         ShortcutToolTipController.warmWindow, ShortcutToolTipController.fadeDuration) = savedDelays
        super.tearDown()
    }

    private func spin(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    private func makeDefaults(_ label: String) throws -> (String, UserDefaults) {
        let suite = TestDefaults.name("fugue-hover-parity-\(label)-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defaults.set("off", forKey: "animationStyle")
        return (suite, defaults)
    }

    private func views<T: NSView>(_ type: T.Type, in root: NSView) -> [T] {
        var found: [T] = [], stack = [root]
        while let view = stack.popLast() {
            if let match = view as? T { found.append(match) }
            stack.append(contentsOf: view.subviews)
        }
        return found
    }

    // MARK: Shortcut tips

    func testTipMetricsMatchReference() {
        let palette = ShortcutTipPalette(theme: TerminalTheme(dark: false))
        // Widths measured on Build 1758 with the real pointer (all even).
        let fugue: [(String, String, CGFloat)] = [("Hide Sidebar", "⌘/", 116), ("Show Activity", "⌘.", 118), ("Command Palette", "⇧⌘P", 154),
                                                 ("New Tab", "⌘T", 96), ("New Session", "⇧⌘N", 130), ("Split Right", "⌘D", 106),
                                                 ("Split Down", "⇧⌘D", 118), ("Close Pane", "⌘W", 114), ("Filter Hosts", "", 82), ("Close Tab", "", 72)]
        for (title, shortcut, width) in fugue {
            let tip = ShortcutTip(title, shortcut: shortcut)
            XCTAssertEqual(ShortcutTipView.width(for: tip, palette: palette), width, "\(title)")
            let drawn = NSHostingView(rootView: ShortcutTipView(tip: tip, palette: palette, width: width)).fittingSize
            XCTAssertEqual(drawn.width, width, "\(title)")
            XCTAssertEqual(drawn.height, 28)
        }
        // The reference app paints the card in the theme's raised surface with secondary text.
        let theme = TerminalTheme(dark: false)
        XCTAssertEqual(palette.background, theme.colors.raisedSurface)
        XCTAssertEqual(palette.text, theme.colors.secondary)
    }

    func testTipCentersBelowControlUnlessItAsksForAboveOrRunsOffScreen() {
        let screen = NSRect(x: 0, y: 0, width: 1800, height: 1100)
        let size = NSSize(width: 118, height: 28)
        let toolbar = NSRect(x: 254, y: 960, width: 28, height: 28)
        let below = ShortcutTipPlacement.frame(size: size, anchor: toolbar, screen: screen)
        XCTAssertEqual(below.midX, toolbar.midX, accuracy: 0.5)
        XCTAssertEqual(below.maxY, toolbar.minY - 5)
        // The reference app keeps a tip below even past the window's bottom (taskbar capsule)…
        let capsule = NSRect(x: 1515, y: 120, width: 176, height: 30)
        XCTAssertEqual(ShortcutTipPlacement.frame(size: size, anchor: capsule, screen: screen).maxY, capsule.minY - 5)
        // …the sidebar footer asks for above…
        let footer = NSRect(x: 285, y: 110, width: 28, height: 28)
        let above = ShortcutTipPlacement.frame(size: size, anchor: footer, above: true, screen: screen)
        XCTAssertEqual(above.minY, footer.maxY + 5)
        // …and a tip that would leave the screen flips.
        let low = NSRect(x: 600, y: 10, width: 28, height: 28)
        XCTAssertEqual(ShortcutTipPlacement.frame(size: size, anchor: low, screen: screen).minY, low.maxY + 5)
        let edge = ShortcutTipPlacement.frame(size: size, anchor: NSRect(x: 1780, y: 960, width: 22, height: 22), screen: screen)
        XCTAssertEqual(edge.maxX, screen.maxX - ShortcutTipPlacement.screenMargin)
    }

    func testTipOfAControlThatAppearedUnderThePointerNeedsThePointerStillThere() throws {
        // Show Sidebar brings Hide Sidebar under the resting pointer; AppKit never reports an exit
        // for that control, so a pointer that moved away left the tip to appear on its own.
        ShortcutToolTipController.initialDelay = 0.1
        ShortcutToolTipController.fadeDuration = 0
        let window = NSWindow(contentRect: NSRect(x: 400, y: 400, width: 300, height: 200), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0; window.orderBack(nil)
        defer { window.close() }
        let control = NSView(frame: NSRect(x: 10, y: 150, width: 30, height: 26))
        window.contentView?.addSubview(control)
        let pointer = control.convert(window.mouseLocationOutsideOfEventStream, from: nil)
        try XCTSkipIf(control.bounds.contains(pointer), "the real pointer happens to rest on the test control")
        let tips = ShortcutToolTipController.shared
        tips.dismiss()
        tips.hover(control, tip: ShortcutTip("Hide Sidebar", shortcut: "⌘S"), palette: .system(dark: false), appearedUnderPointer: true) { control.bounds }
        spin(0.25)
        XCTAssertFalse(tips.isVisible, "the pointer has left the control, so no tip")
        tips.dismiss()
    }

    func testTipWaitsWhenColdFollowsPointerWhenWarmAndClosesOnClick() throws {
        ShortcutToolTipController.initialDelay = 0.3
        ShortcutToolTipController.warmDelay = 0.01
        ShortcutToolTipController.warmWindow = 0.4
        ShortcutToolTipController.fadeDuration = 0
        let window = NSWindow(contentRect: NSRect(x: 400, y: 400, width: 300, height: 200), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0; window.orderBack(nil)
        defer { window.close() }
        let a = NSView(frame: NSRect(x: 10, y: 150, width: 30, height: 26))
        let b = NSView(frame: NSRect(x: 50, y: 150, width: 30, height: 26))
        window.contentView?.addSubview(a); window.contentView?.addSubview(b)
        let tips = ShortcutToolTipController.shared
        let palette = ShortcutTipPalette.system(dark: false)

        tips.hover(a, tip: ShortcutTip("Show Activity", shortcut: "⌘."), palette: palette) { a.bounds }
        spin(0.12)
        XCTAssertFalse(tips.isVisible, "the reference app waits ~0.75 s before the first tip")
        spin(0.3)
        XCTAssertTrue(tips.isVisible)
        let panel = try XCTUnwrap(tips.panel)
        XCTAssertTrue(panel.ignoresMouseEvents)
        XCTAssertTrue(panel.parent === window)
        let anchor = window.convertToScreen(a.convert(a.bounds, to: nil))
        XCTAssertEqual(panel.frame.midX, anchor.midX, accuracy: 0.5)
        XCTAssertEqual(panel.frame.maxY, anchor.minY - ShortcutTipPlacement.gap, accuracy: 0.5)

        // Moving straight to a neighbour keeps the tip up and retargets it.
        tips.exit(a)
        tips.hover(b, tip: ShortcutTip("Command Palette", shortcut: "⇧⌘P"), palette: palette) { b.bounds }
        spin(0.06)
        XCTAssertTrue(tips.isVisible, "the reference app shows the next tip at once after one was showing")
        XCTAssertEqual(tips.tip?.title, "Command Palette")

        // A click dismisses it.
        let click = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: 60, y: 160), modifierFlags: [], timestamp: 0,
                                                     windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        NSApp.sendEvent(click)
        XCTAssertFalse(tips.isVisible)

        // After the warm window lapses, the delay starts over.
        spin(0.5)
        tips.hover(a, tip: ShortcutTip("Show Activity"), palette: palette) { a.bounds }
        spin(0.06)
        XCTAssertFalse(tips.isVisible)
        tips.exit(a)
    }

    func testWorkspaceChromeUsesReferenceShortcutTipsAndLabels() throws {
        let (suite, defaults) = try makeDefaults("chrome")
        defer { defaults.removeTestSuite(named: suite) }
        defaults.set("left", forKey: "tabStyle")
        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults)
        window.alphaValue = 0; window.orderBack(nil)
        defer { window.close() }
        spin(0.4)
        let root = try XCTUnwrap(window.contentView?.superview)
        let tips = views(ShortcutTipTrackingView.self, in: root).compactMap(\.tip)
        let titles = Set(tips.map(\.title))
        for title in ["Hide Sidebar", "Show Activity", "Command Palette", "New Tab", "Filter Hosts", "New Session", "Collapse Session"] {
            XCTAssertTrue(titles.contains(title), "missing tip \(title) in \(titles.sorted())")
        }
        XCTAssertEqual(tips.first { $0.title == "Hide Sidebar" }?.shortcut, "⌘/")
        XCTAssertEqual(tips.first { $0.title == "Command Palette" }?.shortcut, "⇧⌘P")
        XCTAssertEqual(tips.first { $0.title == "New Session" }?.shortcut, "⇧⌘N")
        XCTAssertEqual(tips.first { $0.title == "New Session" }?.above, true, "footer tips sit above")
        XCTAssertEqual(tips.first { $0.title == "Filter Hosts" }?.above, true)
        XCTAssertEqual(tips.first { $0.title == "Command Palette" }?.above, false)
        XCTAssertEqual(tips.first { $0.title == "Filter Hosts" }?.shortcut, "")
        XCTAssertEqual(tips.first { $0.title == "Collapse Session" }?.shortcut, "")
        // No system tooltip competes with the themed tip.
        XCTAssertTrue(views(ShortcutTipTrackingView.self, in: root).allSatisfy { $0.toolTip == nil })
        // The tracker never takes clicks from the control underneath.
        XCTAssertTrue(views(ShortcutTipTrackingView.self, in: root).allSatisfy { $0.hitTest(NSPoint(x: 1, y: 1)) == nil })
    }

    func testFilterIconHoverPreviewsCapsuleUntilPointerLeaves() throws {
        let (suite, defaults) = try makeDefaults("filter")
        defer { defaults.removeTestSuite(named: suite) }
        defaults.set("left", forKey: "tabStyle")
        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults)
        window.alphaValue = 0; window.orderBack(nil)
        defer { window.close() }
        let model = window.model
        spin(0.2)
        XCTAssertFalse(model.sidebarFilterExpanded)
        model.setSidebarFilterHoverPreview(true)
        XCTAssertTrue(model.sidebarFilterHoverPreview)
        spin(0.2)
        XCTAssertNotNil(model.sidebarFilterField, "the capsule's field is mounted while previewed")
        XCTAssertFalse(model.isSidebarFiltering)
        model.setSidebarFilterHoverPreview(false)
        XCTAssertFalse(model.sidebarFilterHoverPreview)
        XCTAssertFalse(model.sidebarFilterExpanded, "an untouched preview folds away")

        // Typing into the previewed capsule keeps it open after the pointer leaves.
        model.setSidebarFilterHoverPreview(true)
        spin(0.2)
        let field = try XCTUnwrap(model.sidebarFilterField)
        XCTAssertTrue(window.makeFirstResponder(field))
        model.setSidebarFilterHoverPreview(false)
        XCTAssertTrue(model.sidebarFilterExpanded)
    }

    // MARK: Pane header

    private func header(commands: [PaneHeaderCommand] = []) -> (NSWindow, PaneHeaderView) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 80), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let header = PaneHeaderView(frame: NSRect(x: 0, y: 40, width: 640, height: 36))
        window.contentView?.addSubview(header)
        header.configure(PaneHeader(paneID: UUID(), paneStyle: .comfortable, title: "zsh", path: "~/repos", exited: nil,
            symbol: "terminal", foreground: NSColor(rgb: 0x40374F), secondary: NSColor(rgb: 0x6F677C),
            opacity: 1, showsActions: true, status: nil, commands: commands, eligible: { true }, focus: {}))
        header.layoutSubtreeIfNeeded()
        return (window, header)
    }

    private func move(_ header: PaneHeaderView, in window: NSWindow, to point: NSPoint) {
        let location = header.convert(point, to: nil)
        let event = NSEvent.mouseEvent(with: .mouseMoved, location: location, modifierFlags: [], timestamp: 0,
                                       windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0)!
        header.mouseMoved(with: event)
    }

    func testPaneTitleHoverShowsMoveHandleOverIconTitleAndPath() throws {
        let (window, header) = header()
        defer { window.close() }
        let fields = header.subviews.compactMap { $0 as? NSTextField }
        let path = try XCTUnwrap(fields.first { $0.stringValue == "~/repos" })
        let region = header.titleRegion
        // the reference app's capsule (and AX "Move … pane" element) spans icon, title and path, 22 pt tall.
        XCTAssertEqual(region.height, 22)
        XCTAssertGreaterThanOrEqual(region.maxX, path.frame.maxX - 2 + 6)
        XCTAssertFalse(header.titleHovered)
        let icon = try XCTUnwrap(header.subviews.compactMap { $0 as? NSImageView }.first)
        let processImage = icon.image
        let title = try XCTUnwrap(fields.first { $0.stringValue == "zsh" })
        let resting = (title: title.frame, path: path.frame, icon: icon.frame)
        move(header, in: window, to: NSPoint(x: path.frame.midX, y: region.midY))
        XCTAssertTrue(header.titleHovered, "the path is part of the move handle")
        XCTAssertFalse(icon.image === processImage, "the icon turns into the move glyph")
        header.layoutSubtreeIfNeeded()
        // Build 1853 (pixel columns compared): the text does not shift; the glyph sits centred in the icon's slot.
        XCTAssertEqual(title.frame, resting.title, "the title stays put on hover")
        XCTAssertEqual(path.frame, resting.path, "the path stays put on hover")
        XCTAssertEqual(header.titleRegion, region, "the capsule matches the resting handle")
        XCTAssertEqual(icon.frame.midX, resting.icon.midX, accuracy: 0.01)
        move(header, in: window, to: NSPoint(x: region.maxX + 12, y: region.midY))
        XCTAssertFalse(header.titleHovered, "the header past the capsule is title bar")
        XCTAssertTrue(icon.image === processImage)
    }

    func testPaneMoveHandleKeepsTheArrowCursor() {
        // Build 1853 (system cursor read over the hovered title capsule): the arrow, not a hand.
        let selector = #selector(NSView.resetCursorRects)
        XCTAssertEqual(class_getMethodImplementation(PaneMoveView.self, selector), class_getMethodImplementation(NSView.self, selector),
                       "the move handle adds no cursor rect")
    }

    func testPaneHeaderHoversInABackgroundWindow() throws {
        // Build 1853, probed with another app in front: the pane title still shows its move
        // handle and the header actions their wash (no tip); the sidebar does not hover.
        let (window, header) = header(commands: [PaneHeaderCommand(id: .splitRight, symbol: "rectangle.split.2x1", label: "Split Right", enabled: true, action: {})])
        defer { window.close() }
        header.updateTrackingAreas()
        XCTAssertTrue(header.trackingAreas.contains { $0.options.contains(.activeAlways) && $0.options.contains(.mouseMoved) })
        let button = try XCTUnwrap(header.subviews.compactMap { $0 as? PaneHeaderButton }.first)
        button.updateTrackingAreas()
        XCTAssertTrue(button.trackingAreas.contains { $0.options.contains(.activeAlways) })
    }

    func testHeaderHoverEndsWhenItsControlsMoveOrHideWithoutAnExit() throws {
        // A split slides the header under a resting pointer and re-tracks it; AppKit never
        // reports an exit for a replaced area, which left a wash on an unhovered action.
        let (window, header) = header(commands: [PaneHeaderCommand(id: .splitRight, symbol: "rectangle.split.2x1", label: "Split Right", enabled: true, action: {})])
        defer { window.close() }
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000)) // nowhere near the pointer
        let button = try XCTUnwrap(header.subviews.compactMap { $0 as? PaneHeaderButton }.first)
        let enter = NSEvent.enterExitEvent(with: .mouseEntered, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil)!
        button.mouseEntered(with: enter)
        XCTAssertTrue(button.hovering)
        button.updateTrackingAreas()
        XCTAssertFalse(button.hovering, "re-tracking away from the pointer ends the hover")
        XCTAssertTrue(window.isMovable)
        button.mouseEntered(with: enter)
        button.isHidden = true
        XCTAssertFalse(button.hovering, "a hidden action is not hovered")
        button.isHidden = false
        move(header, in: window, to: NSPoint(x: header.titleRegion.midX, y: header.titleRegion.midY))
        XCTAssertTrue(header.titleHovered)
        header.updateTrackingAreas()
        XCTAssertFalse(header.titleHovered, "the title handle follows the real pointer too")
    }

    func testShrinkingHeaderAwayFromPointerEndsHeaderHoverWithoutExitEvent() throws {
        let (window, header) = header(commands: [
            PaneHeaderCommand(id: .splitRight, symbol: "rectangle.split.2x1", label: "Split Right", enabled: true, action: {}),
            PaneHeaderCommand(id: .closePane, symbol: "xmark", label: "Close Pane", enabled: true, action: {})
        ])
        defer { window.close() }
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        header.configure(PaneHeader(
            paneID: UUID(), paneStyle: .comfortable, title: "zsh", path: "~/repos", exited: nil,
            symbol: "terminal", foreground: NSColor(rgb: 0x40374F), secondary: NSColor(rgb: 0x6F677C),
            opacity: 0.6, showsActions: false, revealsActionsOnHover: true, status: nil,
            commands: [
                PaneHeaderCommand(id: .splitRight, symbol: "rectangle.split.2x1", label: "Split Right", enabled: true, action: {}),
                PaneHeaderCommand(id: .closePane, symbol: "xmark", label: "Close Pane", enabled: true, action: {})
            ],
            eligible: { true }, focus: {}
        ))
        header.layoutSubtreeIfNeeded()

        let enterPoint = header.convert(NSPoint(x: 500, y: 18), to: nil)
        let enter = try XCTUnwrap(NSEvent.enterExitEvent(with: .mouseEntered, location: enterPoint, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil))
        header.mouseEntered(with: enter)
        XCTAssertTrue(header.headerHovered)
        XCTAssertTrue(header.subviews.compactMap { $0 as? PaneHeaderButton }.allSatisfy { !$0.isHidden })

        // Simulate Cmd+D shrinking the left pane's header width without delivering mouseExited.
        header.setFrameSize(NSSize(width: 310, height: 36))
        header.updateTrackingAreas()
        XCTAssertFalse(header.headerHovered)
        XCTAssertTrue(header.subviews.compactMap { $0 as? PaneHeaderButton }.allSatisfy(\.isHidden))
    }

    func testHoveredPaneTitleHoldsTheWindowStillAlongsideTabRows() throws {
        // Baseline: dragging the pane title moves the pane, never the window. macOS would start
        // a title-bar drag before the press reaches the handle, so hovering reserves the window.
        let (window, header) = header()
        defer { window.close() }
        let tabRows = NSObject()
        XCTAssertTrue(window.isMovable)
        move(header, in: window, to: NSPoint(x: header.titleRegion.midX, y: header.titleRegion.midY))
        XCTAssertFalse(window.isMovable)
        // Tab rows reserve the same window; neither owner may restore it while the other holds it.
        WindowMovementReservation.reserve(window, by: tabRows)
        move(header, in: window, to: NSPoint(x: header.titleRegion.maxX + 12, y: header.titleRegion.midY))
        XCTAssertFalse(window.isMovable, "the tab rows still hold the window")
        move(header, in: window, to: NSPoint(x: header.titleRegion.midX, y: header.titleRegion.midY))
        WindowMovementReservation.release(by: tabRows)
        XCTAssertFalse(window.isMovable, "the title still holds the window")
        // A pane drag carries the pointer off without an exit event.
        header.endTitleHover()
        XCTAssertTrue(window.isMovable)
        move(header, in: window, to: NSPoint(x: header.titleRegion.midX, y: header.titleRegion.midY))
        header.retirePresentation()
        XCTAssertTrue(window.isMovable, "a retired header lets go of the window")
        // A window that was already immovable stays so.
        window.isMovable = false
        WindowMovementReservation.reserve(window, by: tabRows)
        WindowMovementReservation.release(by: tabRows)
        XCTAssertFalse(window.isMovable)
    }

    func testHeaderActionsCarryShortcutTipsAndCircularWash() throws {
        let (window, header) = header(commands: [
            PaneHeaderCommand(id: .splitRight, symbol: "rectangle.split.2x1", label: "Split right", toolTip: ShortcutTip("Split Right", shortcut: "⌘D"), enabled: true, action: {}),
            PaneHeaderCommand(id: .closePane, symbol: "xmark", label: "Close pane", toolTip: ShortcutTip("Close Pane", shortcut: "⌘W"), enabled: false, action: {})
        ])
        defer { window.close() }
        let buttons = header.subviews.compactMap { $0 as? PaneHeaderButton }
        let split = try XCTUnwrap(buttons.first { $0.commandID == .splitRight })
        let close = try XCTUnwrap(buttons.first { $0.commandID == .closePane })
        XCTAssertEqual(split.tip, ShortcutTip("Split Right", shortcut: "⌘D"))
        XCTAssertNil(split.toolTip, "no system tooltip under the themed tip")
        XCTAssertEqual(split.frame.size, NSSize(width: 22, height: 22))
        // The reference app still hovers a disabled action: the wash and tip stay, only the glyph fades.
        let enter = NSEvent.enterExitEvent(with: .mouseEntered, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil)!
        let exit = NSEvent.enterExitEvent(with: .mouseExited, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil)!
        // Build 1853: in the background the action is washed but shows no tip.
        defer { PaneHeaderButton.appIsActive = { NSApp.isActive } }
        PaneHeaderButton.appIsActive = { false }
        close.mouseEntered(with: enter)
        XCTAssertTrue(close.hovering)
        XCTAssertNil(ShortcutToolTipController.shared.owner)
        close.mouseExited(with: exit)
        PaneHeaderButton.appIsActive = { true }
        close.mouseEntered(with: enter)
        XCTAssertTrue(close.hovering)
        XCTAssertEqual(close.contentTintColor?.alphaComponent ?? -1, PaneHeaderButton.hoverTintAlpha * PaneHeaderButton.disabledOpacity, accuracy: 0.001)
        XCTAssertTrue(ShortcutToolTipController.shared.owner === close)
        close.mouseExited(with: exit)
        XCTAssertNil(ShortcutToolTipController.shared.owner)
    }

    // MARK: Tab hover card

    func testEveryTabGetsACardAndPanesListOnlyWhenThereIsMoreToSay() throws {
        let (suite, defaults) = try makeDefaults("card")
        defer { defaults.removeTestSuite(named: suite) }
        defaults.set("left", forKey: "tabStyle")
        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults)
        window.alphaValue = 0; window.orderBack(nil)
        defer { window.close() }
        let model = window.model
        spin(0.2)
        let tabID = try XCTUnwrap(model.selectedTab)
        let single = try XCTUnwrap(TabHoverCardLogic.content(for: tabID, in: model))
        XCTAssertFalse(single.showsPanes, "the reference app shows just the title and path for a lone shell")
        XCTAssertEqual(single.entries.count, 1)
        model.split(.columns)
        let multi = try XCTUnwrap(TabHoverCardLogic.content(for: tabID, in: model))
        XCTAssertTrue(multi.showsPanes)
        XCTAssertEqual(multi.entries.count, 2)

        let row = NSRect(x: 90, y: 800, width: 253, height: 32)
        let frame = TabHoverCardLogic.frame(size: NSSize(width: 251, height: 25), row: row, style: .left, screen: NSRect(x: 0, y: 0, width: 1800, height: 1100))
        XCTAssertEqual(frame.minX, row.maxX + 4, "the reference app's card sits 4 pt right of the row")
        XCTAssertEqual(frame.maxY, row.maxY - 1, "and its top sits 1 pt below the row's top")
        // Horizontal tabs (Build 1853, 2x capture): a 242 pt tab gets a 240 pt card 4 pt below it, centred.
        let tab = NSRect(x: 300, y: 1000, width: 242, height: 32)
        let below = TabHoverCardLogic.frame(size: NSSize(width: 240, height: 25), row: tab, style: .above, screen: NSRect(x: 0, y: 0, width: 1800, height: 1100))
        XCTAssertEqual(below.maxY, tab.minY - 4)
        XCTAssertEqual(below.minX, tab.minX + 1)
        let right = TabHoverCardLogic.frame(size: NSSize(width: 251, height: 25), row: NSRect(x: 1400, y: 800, width: 253, height: 32), style: .right, screen: NSRect(x: 0, y: 0, width: 1800, height: 1100))
        XCTAssertEqual(right.maxX, 1396)

        let fitting = NSHostingView(rootView: TabHoverCardView(content: single, dark: false, themeRecord: nil, interfaceAppearance: .standard, onHoverCard: { _ in }, onSelectPane: { _ in })).fittingSize
        let card = TabHoverCardLogic.cardSize(fitting: fitting, anchorWidth: 253)
        XCTAssertEqual(card.width, 251, accuracy: 0.5, "Baseline: a 253 pt row gives a 251 pt card")
        XCTAssertEqual(card.height, 25, accuracy: 1)
        let narrow = NSHostingView(rootView: TabHoverCardView(content: single, dark: false, themeRecord: nil, interfaceAppearance: .standard, onHoverCard: { _ in }, onSelectPane: { _ in }, minWidth: 240)).fittingSize
        XCTAssertEqual(TabHoverCardLogic.cardSize(fitting: narrow, anchorWidth: 242), NSSize(width: 240, height: 25), "and a 242 pt tab a 240×25 card")
        XCTAssertEqual(TabHoverCardLogic.cardSize(fitting: NSSize(width: 900, height: 51), anchorWidth: 253).width, 280, "the reference app caps the card at 280 pt")
        let tall = TabHoverCardLogic.cardSize(fitting: NSHostingView(rootView: TabHoverCardView(content: multi, dark: false, themeRecord: nil, interfaceAppearance: .standard, onHoverCard: { _ in }, onSelectPane: { _ in })).fittingSize, anchorWidth: 253)
        XCTAssertEqual(tall.height, 108, accuracy: 2, "Baseline: 108 pt for a two-pane card")
        XCTAssertEqual(TabHoverCardController.hoverDelay, 0.72, accuracy: 0.05)
    }

    func testOpenCardFollowsPointerToAnotherTabWithoutWaiting() throws {
        let (suite, defaults) = try makeDefaults("card-follow")
        defer { defaults.removeTestSuite(named: suite) }
        defaults.set("left", forKey: "tabStyle")
        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults)
        window.alphaValue = 0; window.orderBack(nil)
        defer { window.close() }
        let model = window.model
        let first = try XCTUnwrap(model.selectedTab)
        model.newTab()
        let second = try XCTUnwrap(model.selectedTab)
        XCTAssertNotEqual(first, second)
        let cards = TabHoverCardController()
        defer { cards.dismissImmediately() }
        let row = NSRect(x: 100, y: 700, width: 240, height: 32)
        cards.presentImmediately(tabID: first, screenRect: row, style: .left, window: window, model: model)
        XCTAssertEqual(cards.presentedTabID, first)
        // The reference app draws the card's soft shadow itself inside a window padded 13 pt on
        // every side; the system window shadow drew a dark rim the reference app does not have.
        let panel = try XCTUnwrap(cards.panel)
        XCTAssertFalse(panel.hasShadow)
        let inset = TabHoverCardLogic.shadowInset
        XCTAssertEqual(inset, 13)
        let card = panel.frame.insetBy(dx: inset, dy: inset)
        XCTAssertEqual(card.height, 25, accuracy: 0.5, "a one-pane card is 25 pt tall")
        XCTAssertEqual(card, TabHoverCardLogic.frame(size: card.size, row: row, style: .left, screen: window.screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)))
        cards.updateHover(tabID: second, screenRect: row.offsetBy(dx: 0, dy: -36), style: .left, window: window, model: model)
        XCTAssertEqual(cards.presentedTabID, second, "the reference app retargets an open card at once")
    }

    func testTabHoverCardBalancesTopAndBottomVisualPadding() throws {
        _ = NSApplication.shared; NSApp.setActivationPolicy(.prohibited)
        let entry = TabHoverPaneEntry(
            id: UUID(),
            title: "Antigravity",
            path: "~/repos",
            programName: "agy",
            focused: true,
            statusState: 0,
            statusLabel: "Idle",
            hasStatus: true
        )
        let withPanes = TabHoverCardContent(title: "Antigravity", path: "~/repos", entries: [entry])
        let singleLine = TabHoverCardContent(
            title: "Antigravity",
            path: "~/repos",
            entries: [TabHoverPaneEntry(id: UUID(), title: "Antigravity", path: "~/repos", programName: "agy", focused: true, statusState: 0, statusLabel: "", hasStatus: false)]
        )

        func measureTopAndBottomInkMargins(for content: TabHoverCardContent) throws -> (topPt: CGFloat, bottomPt: CGFloat, cardHeightPt: CGFloat) {
            let view = TabHoverCardView(
                content: content,
                dark: false,
                themeRecord: nil,
                interfaceAppearance: .standard,
                onHoverCard: { _ in },
                onSelectPane: { _ in },
                minWidth: 251
            )
            let host = NSHostingView(rootView: view)
            let size = host.fittingSize
            host.frame = NSRect(origin: .zero, size: size)
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isOpaque = false
            window.backgroundColor = .clear
            window.contentView = host
            window.displayIfNeeded()
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)

            let scale = CGFloat(rep.pixelsWide) / max(1, size.width)
            let insetPx = Int((TabHoverCardLogic.shadowInset * scale).rounded())
            let cardTopPx = insetPx + Int(round(scale))       // skip 1 pt inner border
            let cardBottomPx = rep.pixelsHigh - insetPx - Int(round(scale)) - 1
            let xStart = insetPx + Int((8 * scale).rounded())
            let xEnd = rep.pixelsWide - insetPx - Int((8 * scale).rounded())

            var firstInkY: Int?
            var lastInkY: Int?
            for y in cardTopPx...cardBottomPx {
                var rowHasInk = false
                for x in xStart..<xEnd {
                    guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                    let luma = 0.2126 * c.redComponent + 0.7152 * c.greenComponent + 0.0722 * c.blueComponent
                    if luma < 0.85 {
                        rowHasInk = true
                        break
                    }
                }
                if rowHasInk {
                    if firstInkY == nil { firstInkY = y }
                    lastInkY = y
                }
            }
            let topInk = try XCTUnwrap(firstInkY, "Expected rendered ink inside hover card")
            let botInk = try XCTUnwrap(lastInkY, "Expected rendered ink inside hover card")
            return (
                topPt: CGFloat(topInk - cardTopPx) / scale,
                bottomPt: CGFloat(cardBottomPx - botInk) / scale,
                cardHeightPt: size.height - TabHoverCardLogic.shadowInset * 2
            )
        }

        let paneCard = try measureTopAndBottomInkMargins(for: withPanes)
        XCTAssertEqual(TabHoverCardLogic.cornerRadius, 10, "Build 1973 SuperTip.SurfaceView uses a 10 pt corner radius")
        XCTAssertEqual(TabHoverCardLogic.paneButtonInset, 5, "Build 1973 HoverCardPaneButton is inset 5 pt")
        XCTAssertEqual(TabHoverCardLogic.paneButtonCornerRadius, 5, "Build 1973 HoverCardPaneButton uses concentric 5 pt radius (10 - 5)")
        XCTAssertEqual(TabHoverCardLogic.headerHorizontalInset, 15, "Build 1973 header text is inset 15 pt horizontally")
        XCTAssertEqual(paneCard.cardHeightPt, 69, accuracy: 1.5, "One-pane status hover card height matches the reference app (~69 pt)")
        XCTAssertEqual(
            paneCard.topPt,
            paneCard.bottomPt,
            accuracy: 1.0,
            "Pane hover card top (\(paneCard.topPt) pt) and bottom (\(paneCard.bottomPt) pt) visual margins should match"
        )

        let singleCard = try measureTopAndBottomInkMargins(for: singleLine)
        XCTAssertEqual(singleCard.cardHeightPt, 25, accuracy: 1.0)
        XCTAssertEqual(
            singleCard.topPt,
            singleCard.bottomPt,
            accuracy: 1.0,
            "Single-line hover card top (\(singleCard.topPt) pt) and bottom (\(singleCard.bottomPt) pt) visual margins should match"
        )
    }

    /// User report: once Activity was shown, the eye had no tip. the reference app names the way back.
    func testActivityEyeTipsInBothStates() throws {
        let (suite, defaults) = try makeDefaults("activity-tip")
        defer { defaults.removeTestSuite(named: suite) }
        defaults.set("left", forKey: "tabStyle")
        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults)
        window.alphaValue = 0; window.orderBack(nil)
        defer { window.close() }
        let model = window.model
        ShortcutToolTipController.initialDelay = 0.05
        ShortcutToolTipController.fadeDuration = 0
        let root = try XCTUnwrap(window.contentView?.superview)
        func eyeTracker(_ title: String) -> ShortcutTipTrackingView? {
            views(ShortcutTipTrackingView.self, in: root).first { $0.tip?.title == title }
        }
        func hoverShows(_ tracker: ShortcutTipTrackingView) throws -> String? {
            let enter = try XCTUnwrap(NSEvent.enterExitEvent(with: .mouseEntered, location: .zero, modifierFlags: [], timestamp: 0,
                                                             windowNumber: 0, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil))
            tracker.mouseEntered(with: enter)
            spin(0.2)
            defer { ShortcutToolTipController.shared.dismiss() }
            return ShortcutToolTipController.shared.isVisible ? ShortcutToolTipController.shared.tip?.title : nil
        }
        spin(0.3)
        XCTAssertEqual(WorkspaceActivityButton.shortcutTipTitle(shown: false), "Show Activity")
        XCTAssertEqual(WorkspaceActivityButton.shortcutTipTitle(shown: true), "Hide Activity")
        let off = try XCTUnwrap(eyeTracker("Show Activity"))
        XCTAssertEqual(off.tip?.shortcut, "⌘.")
        XCTAssertEqual(try hoverShows(off), "Show Activity")

        model.toggleActivity()
        XCTAssertTrue(model.sidebarShowsActivity)
        spin(0.4)
        XCTAssertNil(eyeTracker("Show Activity"))
        let on = try XCTUnwrap(eyeTracker("Hide Activity"), "the toggled-on eye keeps a tip")
        XCTAssertEqual(on.tip?.shortcut, "⌘.")
        XCTAssertEqual(try hoverShows(on), "Hide Activity", "hovering the eye again after turning Activity on shows its tip")

        model.toggleActivity()
        spin(0.4)
        XCTAssertEqual(try hoverShows(try XCTUnwrap(eyeTracker("Show Activity"))), "Show Activity")
    }

    func testSidebarActivityFiltersTheSidebarAndGroupsByState() throws {
        let (suite, defaults) = try makeDefaults("activity")
        defer { defaults.removeTestSuite(named: suite) }
        defaults.set("left", forKey: "tabStyle")
        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults)
        window.alphaValue = 0; window.orderBack(nil)
        defer { window.close() }
        let model = window.model
        spin(0.2)
        // Baseline: with a sidebar the eye (⌘.) filters the sidebar instead of opening a panel.
        model.toggleActivity()
        XCTAssertTrue(model.sidebarShowsActivity)
        XCTAssertFalse(model.showActivity)
        XCTAssertTrue(model.activityShown)
        model.toggleActivity()
        XCTAssertFalse(model.sidebarShowsActivity)
        let pane = try XCTUnwrap(model.focusedPane)
        let tab = try XCTUnwrap(model.currentTab)
        pane.statuses = ["agent": ProgramStatus(id: "agent", state: 2, kind: 0, progress: 0, app: "codex", message: "", since: Date().addingTimeInterval(-3700))]
        let state = try XCTUnwrap(model.sidebarActivityState(tab))
        XCTAssertEqual(state.state, .done)
        XCTAssertEqual(TabActivityDetail.age(since: state.since), "1h")
        XCTAssertEqual(WorkspaceModel.activityPriorityGroups.map(\.title), ["Blocked", "Failed", "Working", "Done"])
        XCTAssertEqual(TabActivityDetail.age(since: Date()), "now")
        XCTAssertEqual(TabActivityDetail.age(since: Date().addingTimeInterval(-125)), "2m")
        XCTAssertEqual(TabActivityDetail.age(since: Date().addingTimeInterval(-90000)), "1d")
    }

    func testSessionSwitcherMatchesReferenceInBothTabStyles() throws {
        let (suite, defaults) = try makeDefaults("switcher")
        defer { defaults.removeTestSuite(named: suite) }
        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults)
        window.alphaValue = 0; window.orderBack(nil)
        defer { window.close() }
        let model = window.model
        _ = model.createSession(name: "dawn-steppe", cwd: "/tmp", select: false)
        let popover = NSHostingView(rootView: WorkspaceSessionPopup(model: model, isPresented: .constant(true), style: .popover)).fittingSize
        let palette = NSHostingView(rootView: WorkspaceSessionPopup(model: model, isPresented: .constant(true), style: .palette)).fittingSize
        // Baseline: a 194 pt popover from the session button; a 330 pt palette page with a sidebar.
        XCTAssertEqual(popover.width, 194)
        XCTAssertEqual(palette.width, 330)
        // Search, two 28 pt session rows, a divider and New Session.
        XCTAssertEqual(popover.height, 141, accuracy: 4)
    }

    func testHorizontalActivityPanelMatchesReferenceLayout() throws {
        let (suite, defaults) = try makeDefaults("activity-panel")
        defer { defaults.removeTestSuite(named: suite) }
        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults)
        window.alphaValue = 0; window.orderBack(nil)
        defer { window.close() }
        let model = window.model
        spin(0.3)
        let pane = try XCTUnwrap(model.focusedPane)
        pane.statuses = ["agent": ProgramStatus(id: "agent", state: 2, kind: 0, progress: 0, app: "codex", message: "", since: Date().addingTimeInterval(-3700))]
        // Horizontal tabs keep the panel.
        model.toggleActivity()
        XCTAssertTrue(model.showActivity)
        let host = NSHostingView(rootView: WorkspaceActivityView(model: model))
        let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.borderless], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false; panel.contentView = host; panel.alphaValue = 0; panel.orderBack(nil)
        defer { panel.close() }
        spin(0.5)
        // Baseline: 300 × 116 for one "Done" group with one row and the Filter field.
        XCTAssertEqual(host.fittingSize.width, 300)
        XCTAssertEqual(host.fittingSize.height, 116, accuracy: 3)
        model.showActivity = false
    }

    /// The filter glyph's top-left ink in the sidebar footer, in points.
    private func filterGlyphOrigin(_ window: NSWindow) throws -> NSPoint {
        let root = try XCTUnwrap(window.contentView?.superview)
        root.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(root.bitmapImageRepForCachingDisplay(in: root.bounds))
        root.cacheDisplay(in: root.bounds, to: rep)
        let scale = CGFloat(rep.pixelsWide) / root.bounds.width
        var minX = Int.max, minY = Int.max
        // Only the glyph's columns: stop before the placeholder text.
        for y in (rep.pixelsHigh - Int(65 * scale))..<(rep.pixelsHigh - Int(5 * scale)) {
            for x in 0..<Int(34 * scale) {
                guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if c.redComponent + c.greenComponent + c.blueComponent < 2.0 { minX = min(minX, x); minY = min(minY, y) }
            }
        }
        return NSPoint(x: CGFloat(minX) / scale, y: CGFloat(minY) / scale)
    }

    func testHoveringFilterOpensCapsuleWithoutNudgingTheGlyph() throws {
        let (suite, defaults) = try makeDefaults("filter-glyph")
        defer { defaults.removeTestSuite(named: suite) }
        defaults.set("left", forKey: "tabStyle")
        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults)
        window.alphaValue = 0; window.orderBack(nil)
        defer { window.close() }
        spin(0.6)
        let collapsed = try filterGlyphOrigin(window)
        window.model.setSidebarFilterHoverPreview(true)
        spin(0.5)
        let expanded = try filterGlyphOrigin(window)
        // The reference app keeps the icon in place as the capsule opens under the pointer.
        XCTAssertEqual(expanded.x, collapsed.x, accuracy: 0.25)
        XCTAssertEqual(expanded.y, collapsed.y, accuracy: 0.25)
    }

    func testActivitySidebarRowsStillShowTheTabCard() throws {
        let (suite, defaults) = try makeDefaults("activity-card")
        defer { defaults.removeTestSuite(named: suite) }
        defaults.set("left", forKey: "tabStyle")
        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults)
        window.alphaValue = 0; window.orderBack(nil)
        defer { window.close() }
        let model = window.model
        spin(0.3)
        let pane = try XCTUnwrap(model.focusedPane)
        pane.statuses = ["agent": ProgramStatus(id: "agent", state: 2, kind: 0, progress: 0, app: "codex", message: "")]
        model.toggleActivity()
        XCTAssertTrue(model.sidebarShowsActivity)
        spin(0.4)
        let root = try XCTUnwrap(window.contentView?.superview)
        let strip = try XCTUnwrap(views(NativeTabStripView.self, in: root).first(where: \.vertical))
        XCTAssertFalse(strip.acceptsTabInput, "the Activity sidebar does not reorder")
        let tab = try XCTUnwrap(model.selectedTab)
        let frame = try XCTUnwrap(strip.tabFrames[tab])
        var local = NSPoint(x: frame.midX - 40, y: frame.midY)
        if !strip.host.isFlipped { local.y = strip.host.bounds.height - local.y }
        let saved = TabHoverCardController.hoverDelay
        TabHoverCardController.hoverDelay = 0.05
        defer { TabHoverCardController.hoverDelay = saved; strip.tabInput.hoverCard.dismissImmediately() }
        strip.tabInput.hover(at: strip.host.convert(local, to: nil))
        spin(0.3)
        // Build 1758 shows the card for rows of its Activity view too.
        XCTAssertEqual(strip.tabInput.hoverCard.presentedTabID, tab)
    }

    func testWorkingActivityRowPutsCloseWhereItsDotsAre() throws {
        let (suite, defaults) = try makeDefaults("activity-close")
        defer { defaults.removeTestSuite(named: suite) }
        defaults.set("left", forKey: "tabStyle")
        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults)
        window.alphaValue = 0; window.orderBack(nil)
        defer { window.close() }
        let model = window.model
        spin(0.3)
        let pane = try XCTUnwrap(model.focusedPane)
        let tab = try XCTUnwrap(model.selectedTab)
        model.toggleActivity()
        XCTAssertTrue(model.sidebarShowsActivity)
        let root = try XCTUnwrap(window.contentView?.superview)
        let strip = try XCTUnwrap(views(NativeTabStripView.self, in: root).first(where: \.vertical))
        func frames(state: Int) throws -> (row: CGRect, close: CGRect) {
            pane.statuses = ["agent": ProgramStatus(id: "agent", state: state, kind: 0, progress: 0, app: "claude", message: "", since: Date().addingTimeInterval(-3300))]
            spin(0.4)
            return (try XCTUnwrap(strip.tabFrames[tab]), try XCTUnwrap(strip.tabCloseFrames[tab]))
        }
        // Baseline: a hovered Working row keeps its age ("55m") and shows Close on the title line,
        // centred where the dots were (they sit 12.5 pt in from the row's trailing edge).
        let working = try frames(state: 1)
        XCTAssertEqual(working.row.height, TabActivityDetail.rowHeight, accuracy: 0.5)
        XCTAssertEqual(working.close.size, CGSize(width: 22, height: 22))
        XCTAssertEqual(working.close.midX, working.row.maxX - 12.5 - WorkingDots.width / 2, accuracy: 0.5)
        let titleSide = strip.isFlipped ? working.close.midY < working.row.midY - 5 : working.close.midY > working.row.midY + 5
        XCTAssertTrue(titleSide, "Close sits on the title line, clear of the age line")
        // Other Activity rows keep Close in its usual place, centred on the row.
        let done = try frames(state: 2)
        XCTAssertEqual(done.close.midY, done.row.midY, accuracy: 0.5)
        XCTAssertEqual(done.close.maxX, done.row.maxX - TabCloseButton.trailingInset, accuracy: 0.5)
    }

    /// Ink bounding box in points of a 2x rendering, counting pixels at least half covered.
    private func inkBox(_ image: CGImage) -> CGSize {
        let w = image.width, h = image.height
        var data = [UInt8](repeating: 0, count: w * h * 4)
        let ctx = CGContext(data: &data, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        var minX = w, minY = h, maxX = -1, maxY = -1
        for y in 0..<h { for x in 0..<w where data[(y * w + x) * 4 + 3] > 127 {
            minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
        } }
        return maxX < 0 ? .zero : CGSize(width: CGFloat(maxX - minX + 1) / 2, height: CGFloat(maxY - minY + 1) / 2)
    }

    @MainActor private func swiftUIGlyph(_ symbol: String, size: CGFloat, weight: Font.Weight) throws -> CGSize {
        let renderer = ImageRenderer(content: Image(systemName: symbol).font(.system(size: size, weight: weight)).padding(4))
        renderer.scale = 2
        return inkBox(try XCTUnwrap(renderer.cgImage))
    }

    private func appKitGlyph(_ image: NSImage) throws -> CGSize {
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(image.size.width * 2) + 8, pixelsHigh: Int(image.size.height * 2) + 8,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        rep.size = NSSize(width: image.size.width + 4, height: image.size.height + 4)
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(x: 2, y: 2, width: image.size.width, height: image.size.height))
        NSGraphicsContext.restoreGraphicsState()
        return inkBox(try XCTUnwrap(rep.cgImage))
    }

    /// Glyph boxes measured from 2x captures of Build 1758 at rest (half-covered pixels).
    @MainActor func testChromeGlyphSizesMatchReference() throws {
        XCTAssertEqual(try swiftUIGlyph("line.3.horizontal.decrease.circle", size: SidebarFooterGlyph.filterSize, weight: SidebarFooterGlyph.filterWeight),
                       CGSize(width: 15, height: 15), "Filter Hosts")
        XCTAssertEqual(try swiftUIGlyph("rectangle.stack.badge.plus", size: SidebarFooterGlyph.newSessionSize, weight: .medium),
                       CGSize(width: 16, height: 15), "New Session")
        XCTAssertEqual(try swiftUIGlyph("plus.circle", size: SidebarGroupHeaderGlyph.newTabSize, weight: SidebarGroupHeaderGlyph.newTabWeight),
                       CGSize(width: 13, height: 13), "session header New Tab")
        XCTAssertEqual(try swiftUIGlyph("chevron.down", size: SidebarGroupHeaderGlyph.chevronSize, weight: SidebarGroupHeaderGlyph.chevronWeight),
                       CGSize(width: 9.5, height: 5.5), "session header Collapse")
        XCTAssertEqual(try swiftUIGlyph("xmark", size: TabCloseButton.symbolSize, weight: TabCloseButton.symbolWeight),
                       CGSize(width: 8, height: 8), "Close Tab")

        let header = PaneHeaderView()
        header.configure(PaneHeader(paneID: UUID(), paneStyle: .comfortable, title: "fixture", path: "/tmp", exited: nil,
            symbol: "terminal", foreground: .labelColor, secondary: .secondaryLabelColor, opacity: 1, showsActions: true, status: nil,
            commands: [
                PaneHeaderCommand(id: .splitRight, symbol: "rectangle.split.2x1", label: "Split Right", enabled: true, action: {}),
                PaneHeaderCommand(id: .splitDown, symbol: "rectangle.split.1x2", label: "Split Down", enabled: true, action: {}),
                PaneHeaderCommand(id: .floatPane, symbol: "rectangle.on.rectangle", label: "Float Pane", enabled: true, action: {}),
                PaneHeaderCommand(id: .zoomPane, symbol: "arrow.up.left.and.arrow.down.right", label: "Zoom Pane", enabled: true, action: {}),
            ], eligible: { true }, focus: {}))
        let expected: [String: CGSize] = ["Split Right": CGSize(width: 12.5, height: 10), "Split Down": CGSize(width: 12.5, height: 10),
                                          "Float Pane": CGSize(width: 13.5, height: 11), "Zoom Pane": CGSize(width: 10.5, height: 10.5)]
        for (label, size) in expected {
            let button = try XCTUnwrap(header.subviews.compactMap { $0 as? NSButton }.first { $0.accessibilityLabel() == label })
            XCTAssertEqual(try appKitGlyph(try XCTUnwrap(button.image)), size, label)
        }
    }

    func testShowSidebarOverlayInheritsThemeHoverForegroundAndTipPalette() throws {
        let (suite, defaults) = try makeDefaults("show-sidebar-hover")
        defer { defaults.removeTestSuite(named: suite) }
        defaults.set("left", forKey: "tabStyle")
        defaults.set("dark", forKey: "colorScheme")
        defaults.set(false, forKey: "sidebarVisible")
        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults)
        window.appearance = NSAppearance(named: .aqua)
        window.alphaValue = 0; window.orderBack(nil)
        defer { window.close() }
        spin(0.4)
        let root = try XCTUnwrap(window.contentView?.superview)
        let showSidebar = try XCTUnwrap(views(ShortcutTipTrackingView.self, in: root).first { $0.tip?.title == "Show Sidebar" })
        let darkTheme = TerminalTheme(dark: true, theme: window.model.theme, interface: window.model.interfaceAppearance, paneStyle: window.model.paneStyle)
        XCTAssertEqual(showSidebar.palette, ShortcutTipPalette(theme: darkTheme))
    }

    func testTabHoverCardReusesHostingViewAcrossTabSwitchesAndResizesCleanly() throws {
        let (suite, defaults) = try makeDefaults("card-reuse")
        defer { defaults.removeTestSuite(named: suite) }
        defaults.set("left", forKey: "tabStyle")
        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults)
        window.alphaValue = 0; window.orderBack(nil)
        defer { window.close() }
        let model = window.model
        let first = try XCTUnwrap(model.selectedTab)
        model.newTab()
        let second = try XCTUnwrap(model.selectedTab)
        model.split(.columns)

        let cards = TabHoverCardController()
        defer { cards.dismissImmediately() }
        let row = NSRect(x: 100, y: 700, width: 253, height: 32)
        let inset = TabHoverCardLogic.shadowInset

        cards.presentImmediately(tabID: first, screenRect: row, style: .left, window: window, model: model)
        let panel = try XCTUnwrap(cards.panel)
        let initialHost = try XCTUnwrap(panel.contentView as? NSHostingView<TabHoverCardView>)
        XCTAssertEqual(panel.frame.insetBy(dx: inset, dy: inset).height, 25, accuracy: 1)

        cards.presentImmediately(tabID: second, screenRect: row.offsetBy(dx: 0, dy: -36), style: .left, window: window, model: model)
        XCTAssertTrue(panel.contentView === initialHost, "switching hovered tabs must reuse the NSHostingView")
        XCTAssertEqual(panel.frame.insetBy(dx: inset, dy: inset).height, 108, accuracy: 2)

        cards.presentImmediately(tabID: first, screenRect: row, style: .left, window: window, model: model)
        XCTAssertTrue(panel.contentView === initialHost)
        XCTAssertEqual(panel.frame.insetBy(dx: inset, dy: inset).height, 25, accuracy: 1)
    }
}
