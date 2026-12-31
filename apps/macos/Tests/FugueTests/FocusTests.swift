import AppKit
import CTerminal
import XCTest
@testable import Fugue
import FugueTestDefaults

final class FocusTests: XCTestCase {
    private final class FocusWindow: NSWindow {
        var key = false
        override var isKeyWindow: Bool { key }
        func setKey(_ key: Bool) {
            self.key = key
            NotificationCenter.default.post(name: key ? NSWindow.didBecomeKeyNotification : NSWindow.didResignKeyNotification,
                                             object: self)
        }
    }
    private final class ControlKey: NSEvent {
        override var keyCode: UInt16 { 0 }
        override var modifierFlags: NSEvent.ModifierFlags { .control }
        override var charactersIgnoringModifiers: String? { "a" }
        override var isARepeat: Bool { false }
        override func characters(byApplyingModifiers modifiers: NSEvent.ModifierFlags) -> String? { "a" }
    }

    private func encode(_ terminal: OpaquePointer, focused: Bool, capacity: Int = 3) -> String {
        var bytes = [CChar](repeating: 0, count: capacity)
        let count = tc_terminal_focus(terminal, focused, &bytes, capacity)
        return String(decoding: bytes.prefix(count).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    func testFocusEncodingRequiresExplicitModeAndHonorsReset() throws {
        let terminal = try XCTUnwrap(tc_terminal_new(80, 24))
        defer { tc_terminal_free(terminal) }
        XCTAssertEqual(encode(terminal, focused: true), "")
        XCTAssertEqual(encode(terminal, focused: false), "")
        feed(terminal, "\u{1b}[?1004h")
        XCTAssertEqual(encode(terminal, focused: true), "\u{1b}[I")
        XCTAssertEqual(encode(terminal, focused: false), "\u{1b}[O")
        XCTAssertEqual(encode(terminal, focused: true, capacity: 2), "")
        feed(terminal, "\u{1b}[?1004l")
        XCTAssertEqual(encode(terminal, focused: false), "")
        feed(terminal, "\u{1b}[?1004h\u{1b}c")
        XCTAssertEqual(encode(terminal, focused: true), "")
    }

    func testNativeResponderAndFocusNotificationFixturesReachRealPTYOnce() throws {
        _ = NSApplication.shared
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        let window = FocusWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { pane.close(); window.close() }
        let root = NSView(frame: window.contentLayoutRect)
        let terminal = TerminalView(pane: pane)
        terminal.frame = NSRect(x: 0, y: 0, width: 800, height: 450)
        let search = NSTextField(frame: NSRect(x: 0, y: 450, width: 300, height: 24))
        root.addSubview(terminal)
        root.addSubview(search)
        window.contentView = root
        let center = NotificationCenter.default
        center.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        window.setKey(true)
        XCTAssertTrue(window.isKeyWindow)
        XCTAssertTrue(window.makeFirstResponder(terminal))
        XCTAssertFalse(terminal.terminalFocused)
        let expected = "\u{1b}[I\u{1b}[O\u{1b}[I\u{1b}[O\u{1b}[I\u{1b}[O\u{1b}[I"
        pane.send(Data("stty raw -echo; printf '\\033[?1004h\\nFOCUS_READY\\n'; dd bs=1 count=\(expected.utf8.count) 2>/dev/null | od -An -tx1; printf '\\033[?1004l\\nFOCUS_DONE\\n'; exit\n".utf8))
        let ready = expectation(description: "Focus-reporting PTY is ready")
        let poll = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { timer in
            if pane.capture().contains("\nFOCUS_READY") { timer.invalidate(); ready.fulfill() }
        }
        defer { poll.invalidate() }
        wait(for: [ready], timeout: 5)

        // These notifications exercise the adapter, not OS-level app switching.
        center.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        XCTAssertTrue(terminal.terminalFocused)
        center.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        XCTAssertTrue(window.makeFirstResponder(search))
        XCTAssertFalse(terminal.terminalFocused)
        XCTAssertTrue(window.makeFirstResponder(terminal))
        XCTAssertTrue(terminal.terminalFocused)
        XCTAssertTrue(window.makeFirstResponder(terminal))
        center.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        XCTAssertFalse(terminal.terminalFocused)
        center.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        center.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        window.setKey(false)
        XCTAssertFalse(terminal.terminalFocused)
        window.setKey(true)
        XCTAssertTrue(terminal.terminalFocused)

        let exited = expectation(description: "Exact focus reports arrived at the PTY")
        let exitPoll = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { timer in
            if pane.exited != nil { timer.invalidate(); exited.fulfill() }
        }
        defer { exitPoll.invalidate() }
        wait(for: [exited], timeout: 5)
        let output = (pane.capture().components(separatedBy: "FOCUS_READY\n").last ?? "")
            .components(separatedBy: "FOCUS_DONE").first ?? ""
        XCTAssertEqual(output.split(whereSeparator: { $0.isWhitespace }).joined(separator: " "),
                       expected.utf8.map { String(format: "%02x", $0) }.joined(separator: " "), pane.capture())
    }

    func testHiddenDetachedAndBackgroundTerminalsCannotKeepFocus() throws {
        _ = NSApplication.shared
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        let otherPane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        let window = FocusWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 500),
                                 styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { pane.close(); otherPane.close(); window.close() }
        let root = NSView(frame: window.contentLayoutRect)
        let terminal = TerminalView(pane: pane)
        let other = TerminalView(pane: otherPane)
        root.addSubview(terminal)
        root.addSubview(other)
        window.contentView = root
        window.setKey(true)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        XCTAssertTrue(window.makeFirstResponder(terminal))
        XCTAssertTrue(terminal.terminalFocused)
        XCTAssertFalse(other.terminalFocused)
        root.isHidden = true
        XCTAssertFalse(terminal.terminalFocused)
        root.isHidden = false
        XCTAssertFalse(terminal.terminalFocused, "Unhiding must not steal the responder from another control")
        XCTAssertTrue(window.makeFirstResponder(terminal))
        XCTAssertTrue(terminal.terminalFocused)
        XCTAssertTrue(window.makeFirstResponder(other))
        XCTAssertFalse(terminal.terminalFocused)
        XCTAssertTrue(other.terminalFocused)
        other.removeFromSuperview()
        XCTAssertFalse(other.terminalFocused)
    }

    func testApplicationFocusLossDiscardsPendingPhysicalKeyRelease() throws {
        _ = NSApplication.shared
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        let window = FocusWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 500),
                                 styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { pane.close(); window.close() }
        let terminal = TerminalView(pane: pane)
        window.contentView = terminal
        window.setKey(true)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        XCTAssertTrue(window.makeFirstResponder(terminal))
        let expected = "\u{1b}[97;5uEND"
        pane.send(Data("stty raw -echo; printf '\\033[>3u\\nRELEASE_READY\\n'; dd bs=1 count=\(expected.utf8.count) 2>/dev/null | od -An -tx1; printf '\\nRELEASE_DONE\\n'; exit\n".utf8))
        let ready = expectation(description: "Key-release protocol is active")
        let poll = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { timer in
            if pane.capture().contains("\nRELEASE_READY") { timer.invalidate(); ready.fulfill() }
        }
        defer { poll.invalidate() }
        wait(for: [ready], timeout: 5)
        let key = ControlKey()
        terminal.keyDown(with: key)
        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        terminal.keyUp(with: key)
        pane.send(Data("END".utf8))
        let exited = expectation(description: "Only the press and explicit sentinel reach the PTY")
        let exitPoll = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { timer in
            if pane.exited != nil { timer.invalidate(); exited.fulfill() }
        }
        defer { exitPoll.invalidate() }
        wait(for: [exited], timeout: 5)
        let output = (pane.capture().components(separatedBy: "RELEASE_READY\n").last ?? "")
            .components(separatedBy: "RELEASE_DONE").first ?? ""
        XCTAssertEqual(output.split(whereSeparator: { $0.isWhitespace }).joined(separator: " "),
                       expected.utf8.map { String(format: "%02x", $0) }.joined(separator: " "))
    }

    func testTerminalAcceptsFirstMouseOnlyWhilePresentationEligible() throws {
        _ = NSApplication.shared
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        defer { pane.close() }
        let terminal = TerminalView(pane: pane)
        XCTAssertTrue(terminal.acceptsFirstMouse(for: nil))
        terminal.relinquishPresentation()
        XCTAssertFalse(terminal.acceptsFirstMouse(for: nil))
    }

    func testWindowReactivationRestoresOrphanedFirstResponderWhilePreservingActiveTextInput() throws {
        _ = NSApplication.shared
        let suite = TestDefaults.name("fugue-focus-reactivate-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defaults.set("off", forKey: "animationStyle")
        defer { defaults.removeTestSuite(named: suite) }

        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults)
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.close() }
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))

        let model = window.model
        let pane = try XCTUnwrap(model.focusedPane)
        let terminal = try XCTUnwrap(pane.view)
        XCTAssertTrue(window.makeFirstResponder(terminal))

        // Simulate focus stranded on WorkspaceWindow across an app/aux-window switch
        // (e.g. Settings window resignation, cancelled inline rename, or dismissed overlay).
        model.showSettings = true
        defer { model.showSettings = false }
        XCTAssertTrue(model.settingsBlocksInput)
        model.updateWindowActivity(active: false)
        XCTAssertTrue(window.makeFirstResponder(nil))
        XCTAssertTrue(window.firstResponder === window)

        model.updateWindowActivity(active: true)
        XCTAssertFalse(model.settingsBlocksInput)
        XCTAssertTrue(window.firstResponder === terminal)

        // Active text editing (such as Find bar or Sidebar Filter) must not be stolen on reactivation.
        let searchField = NSTextField(frame: NSRect(x: 0, y: 0, width: 160, height: 24))
        searchField.isEditable = true
        window.contentView?.addSubview(searchField)
        XCTAssertTrue(window.makeFirstResponder(searchField))
        XCTAssertFalse(window.firstResponder === terminal)

        model.updateWindowActivity(active: false)
        model.updateWindowActivity(active: true)
        XCTAssertFalse(window.firstResponder === terminal, "Active text field editing must be preserved across window reactivation")
    }

    func testClickingAlreadySelectedTabRestoresTerminalFocusWhenWindowWasFirstResponder() throws {
        _ = NSApplication.shared
        let suite = TestDefaults.name("fugue-focus-selected-tab-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defaults.set("off", forKey: "animationStyle")
        defaults.set("left", forKey: "tabStyle")
        defer { defaults.removeTestSuite(named: suite) }

        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults)
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.close() }
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))

        let model = window.model
        let terminal = try XCTUnwrap(model.focusedPane?.view)
        let selectedTab = try XCTUnwrap(model.selectedTab)
        let root = try XCTUnwrap(window.contentView?.superview)
        var stack: [NSView] = [root]
        var foundStrip: NativeTabStripView?
        while let view = stack.popLast() {
            if let strip = view as? NativeTabStripView, strip.vertical {
                foundStrip = strip
                break
            }
            stack.append(contentsOf: view.subviews)
        }
        let strip = try XCTUnwrap(foundStrip)
        let tabFrame = try XCTUnwrap(strip.tabFrames[selectedTab])
        var local = NSPoint(x: tabFrame.midX - 30, y: tabFrame.midY)
        if !strip.host.isFlipped { local.y = strip.host.bounds.height - local.y }
        let windowPoint = strip.host.convert(local, to: nil)

        XCTAssertTrue(window.makeFirstResponder(nil))
        XCTAssertTrue(window.firstResponder === window)

        let down = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: windowPoint, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
        ))
        let up = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp, location: windowPoint, modifierFlags: [], timestamp: 0.01,
            windowNumber: window.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 0
        ))
        XCTAssertTrue(strip.tabInput.handle(down))
        _ = strip.tabInput.handle(up)
        XCTAssertTrue(window.firstResponder === terminal)
    }

    func testFloatingTipAndTabHoverPanelsNeverBecomeKeyAndBackgroundHoverSkipsCard() throws {
        _ = NSApplication.shared
        let savedInitial = ShortcutToolTipController.initialDelay
        let savedFade = ShortcutToolTipController.fadeDuration
        let savedHoverDelay = TabHoverCardController.hoverDelay
        let savedAppActive = PaneHeaderButton.appIsActive
        ShortcutToolTipController.initialDelay = 0.01
        ShortcutToolTipController.fadeDuration = 0
        TabHoverCardController.hoverDelay = 0.02
        defer {
            ShortcutToolTipController.shared.dismiss()
            ShortcutToolTipController.initialDelay = savedInitial
            ShortcutToolTipController.fadeDuration = savedFade
            TabHoverCardController.hoverDelay = savedHoverDelay
            PaneHeaderButton.appIsActive = savedAppActive
        }

        let suite = TestDefaults.name("fugue-focus-panels-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defaults.set("off", forKey: "animationStyle")
        defaults.set("left", forKey: "tabStyle")
        defer { defaults.removeTestSuite(named: suite) }

        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults)
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.close() }
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))

        let anchor = NSView(frame: NSRect(x: 20, y: 20, width: 32, height: 24))
        window.contentView?.addSubview(anchor)
        ShortcutToolTipController.shared.hover(anchor, tip: ShortcutTip("New Tab", shortcut: "⌘T"), palette: .system(dark: false)) { anchor.bounds }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        let tipPanel = try XCTUnwrap(ShortcutToolTipController.shared.panel)
        XCTAssertFalse(tipPanel.canBecomeKey)
        XCTAssertFalse(tipPanel.canBecomeMain)

        let cards = TabHoverCardController()
        defer { cards.dismissImmediately() }
        let selectedTab = try XCTUnwrap(window.model.selectedTab)
        cards.presentImmediately(tabID: selectedTab, screenRect: NSRect(x: 100, y: 500, width: 220, height: 32), style: .left, window: window, model: window.model)
        let cardPanel = try XCTUnwrap(cards.panel)
        XCTAssertFalse(cardPanel.canBecomeKey)
        XCTAssertFalse(cardPanel.canBecomeMain)

        // Live mouseMoved while the application is inactive must not pop a tab hover card in the background.
        PaneHeaderButton.appIsActive = { false }
        let root = try XCTUnwrap(window.contentView?.superview)
        var stack: [NSView] = [root]
        var foundStrip: NativeTabStripView?
        while let view = stack.popLast() {
            if let strip = view as? NativeTabStripView, strip.vertical {
                foundStrip = strip
                break
            }
            stack.append(contentsOf: view.subviews)
        }
        let strip = try XCTUnwrap(foundStrip)
        defer { strip.tabInput.hoverCard.dismissImmediately() }
        let tabFrame = try XCTUnwrap(strip.tabFrames[selectedTab])
        var local = NSPoint(x: tabFrame.midX - 30, y: tabFrame.midY)
        if !strip.host.isFlipped { local.y = strip.host.bounds.height - local.y }
        let windowPoint = strip.host.convert(local, to: nil)
        let move = try XCTUnwrap(NSEvent.mouseEvent(
            with: .mouseMoved, location: windowPoint, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 3, clickCount: 0, pressure: 0
        ))
        strip.mouseMoved(with: move)
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        XCTAssertNil(strip.tabInput.hoverCard.presentedTabID)
    }

    private final class SimulatedKeyWindow: NSWindow {
        var simulatedKey = false
        override var isKeyWindow: Bool { simulatedKey }
    }

    func testUpdateWindowActivityRecoversOrphanedFirstResponderWhenWindowWasAlreadyActive() throws {
        let suite = TestDefaults.name("FocusTests-\(UUID().uuidString)")
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defaults.removeTestSuite(named: suite)
        defer { defaults.removeTestSuite(named: suite) }

        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults)
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.close() }
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))

        let terminal = try XCTUnwrap(window.model.focusedPane?.view)
        window.model.updateWindowActivity(active: true)
        XCTAssertTrue(window.makeFirstResponder(window))
        XCTAssertTrue(window.firstResponder === window)

        // Even if windowActive was already true (no false->true edge), foreground reactivation
        // must still restore the focused terminal responder.
        window.model.updateWindowActivity(active: true)
        XCTAssertTrue(window.firstResponder === terminal)
    }

    func testOutOfOrderKeyNotificationAndResignDuringActiveApp() throws {
        let suite = TestDefaults.name("FocusTests-\(UUID().uuidString)")
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defaults.removeTestSuite(named: suite)
        defer { defaults.removeTestSuite(named: suite) }

        let workspaceWindow = WorkspaceWindow(directory: "/tmp", defaults: defaults)
        workspaceWindow.alphaValue = 0
        workspaceWindow.orderBack(nil)
        defer { workspaceWindow.close() }
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))

        let terminal = try XCTUnwrap(workspaceWindow.model.focusedPane?.view)
        let hostWindow = SimulatedKeyWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 240),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        hostWindow.isReleasedWhenClosed = false
        hostWindow.alphaValue = 0
        hostWindow.orderBack(nil)
        defer {
            hostWindow.contentView = nil
            hostWindow.close()
        }

        terminal.removeFromSuperview()
        terminal.frame = NSRect(x: 0, y: 0, width: 400, height: 240)
        hostWindow.contentView?.addSubview(terminal)
        hostWindow.simulatedKey = true
        XCTAssertTrue(hostWindow.makeFirstResponder(terminal))

        var fakeAppActive = false
        TerminalView.appIsActive = { fakeAppActive }
        defer { TerminalView.appIsActive = { NSApplication.shared.isActive } }

        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        XCTAssertFalse(terminal.terminalFocused)

        // App becomes active before didBecomeActiveNotification is delivered, while didBecomeKey fires first.
        fakeAppActive = true
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: hostWindow)
        XCTAssertTrue(terminal.terminalFocused)

        // Resigning firstResponder while the app and key window remain active must still drop terminalFocused.
        let otherResponder = NSView(frame: NSRect(x: 0, y: 0, width: 40, height: 20))
        hostWindow.contentView?.addSubview(otherResponder)
        XCTAssertTrue(hostWindow.makeFirstResponder(otherResponder))
        XCTAssertFalse(terminal.terminalFocused)

        // Regaining focus reconciles live app activity without waiting for another notification.
        XCTAssertTrue(hostWindow.makeFirstResponder(terminal))
        XCTAssertTrue(terminal.terminalFocused)
    }

    private final class SimulatedKeyWorkspaceWindow: WorkspaceWindow {
        var simulatedKey = false
        var makeKeyCalls = 0
        var mouseDownsSent = 0
        override var isKeyWindow: Bool { simulatedKey }
        override func sendEvent(_ event: NSEvent) {
            if event.type == .leftMouseDown { mouseDownsSent += 1 }
            super.sendEvent(event)
        }
        override func makeKeyAndOrderFront(_ sender: Any?) {
            makeKeyCalls += 1
            simulatedKey = true
            super.makeKeyAndOrderFront(sender)
            NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: self)
        }
    }

    func testTabStripLocalMonitorClickActivatesNonKeyWindowAndFocusesTerminal() throws {
        _ = NSApplication.shared
        let suite = TestDefaults.name("FocusTests-tab-monitor-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defaults.set("off", forKey: "animationStyle")
        defaults.set("left", forKey: "tabStyle")
        defer { defaults.removeTestSuite(named: suite) }

        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        let window = SimulatedKeyWorkspaceWindow(model: model)
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.close() }
        _ = model.newTab(cwd: "/tmp")
        _ = model.newTab(cwd: "/tmp")
        let firstTab = model.tabs[0].id
        let secondTab = model.tabs[1].id
        model.selectTab(secondTab)
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        window.contentView?.layoutSubtreeIfNeeded()

        var fakeAppActive = false
        let savedTerminalAppActive = TerminalView.appIsActive
        let savedHeaderAppActive = PaneHeaderButton.appIsActive
        TerminalView.appIsActive = { fakeAppActive }
        PaneHeaderButton.appIsActive = { fakeAppActive }
        defer {
            TerminalView.appIsActive = savedTerminalAppActive
            PaneHeaderButton.appIsActive = savedHeaderAppActive
        }

        let root = try XCTUnwrap(window.contentView?.superview)
        var stack: [NSView] = [root]
        var foundStrip: NativeTabStripView?
        while let view = stack.popLast() {
            if let strip = view as? NativeTabStripView, strip.vertical {
                foundStrip = strip
                break
            }
            stack.append(contentsOf: view.subviews)
        }
        let strip = try XCTUnwrap(foundStrip)
        let tabFrame = try XCTUnwrap(strip.tabFrames[firstTab])
        var local = NSPoint(x: tabFrame.midX - 30, y: tabFrame.midY)
        if !strip.host.isFlipped { local.y = strip.host.bounds.height - local.y }
        let windowPoint = strip.host.convert(local, to: nil)

        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        window.simulatedKey = false
        XCTAssertFalse(window.isKeyWindow)

        // Dispatch through NSApp.sendEvent so TabReorderInput's local event monitor intercepts
        // the click exactly as a real click on a sidebar tab in an inactive / non-key window does.
        fakeAppActive = true
        let down = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: windowPoint, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 100, clickCount: 1, pressure: 1
        ))
        let up = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp, location: windowPoint, modifierFlags: [], timestamp: 0.01,
            windowNumber: window.windowNumber, context: nil, eventNumber: 100, clickCount: 1, pressure: 0
        ))
        NSApp.sendEvent(down)
        NSApp.sendEvent(up)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertEqual(model.selectedTab, firstTab)
        XCTAssertTrue(window.isKeyWindow, "Consuming a tab click in TabReorderInput must still make the clicked WorkspaceWindow key")
        XCTAssertGreaterThanOrEqual(window.makeKeyCalls, 1)
        let focusedTerminal = try XCTUnwrap(model.focusedPane?.view)
        XCTAssertTrue(window.firstResponder === focusedTerminal)
        XCTAssertTrue(focusedTerminal.terminalFocused)
    }

    /// A click on another sidebar tab while Fugue is in the background: the strip's monitor
    /// switches the tab and still hands the press to the window, whose own mouse-down handling
    /// activates the app. Swallowing it (and calling NSApp.activate instead) left Fugue in front
    /// but inactive whenever the button came up first, so no key press reached the terminal.
    func testSidebarTabClickInInactiveAppSwitchesTabAndLeavesThePressToTheWindow() throws {
        _ = NSApplication.shared
        let suite = TestDefaults.name("FocusTests-inactive-tab-click-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defaults.set("off", forKey: "animationStyle")
        defaults.set("left", forKey: "tabStyle")
        defer { defaults.removeTestSuite(named: suite) }

        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        let window = SimulatedKeyWorkspaceWindow(model: model)
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.close() }
        _ = model.newTab(cwd: "/tmp")
        _ = model.newTab(cwd: "/tmp")
        let firstTab = model.tabs[0].id
        let secondTab = model.tabs[1].id
        model.selectTab(secondTab)
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        window.contentView?.layoutSubtreeIfNeeded()

        let savedTerminalAppActive = TerminalView.appIsActive
        let savedHeaderAppActive = PaneHeaderButton.appIsActive
        TerminalView.appIsActive = { false }
        PaneHeaderButton.appIsActive = { false }
        defer {
            TerminalView.appIsActive = savedTerminalAppActive
            PaneHeaderButton.appIsActive = savedHeaderAppActive
        }

        let root = try XCTUnwrap(window.contentView?.superview)
        var stack: [NSView] = [root]
        var foundStrip: NativeTabStripView?
        while let view = stack.popLast() {
            if let strip = view as? NativeTabStripView, strip.vertical {
                foundStrip = strip
                break
            }
            stack.append(contentsOf: view.subviews)
        }
        let strip = try XCTUnwrap(foundStrip)
        let tabFrame = try XCTUnwrap(strip.tabFrames[firstTab])
        var local = NSPoint(x: tabFrame.midX - 30, y: tabFrame.midY)
        if !strip.host.isFlipped { local.y = strip.host.bounds.height - local.y }
        let windowPoint = strip.host.convert(local, to: nil)

        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        window.simulatedKey = false
        let down = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: windowPoint, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 400, clickCount: 1, pressure: 1
        ))
        let up = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp, location: windowPoint, modifierFlags: [], timestamp: 0.01,
            windowNumber: window.windowNumber, context: nil, eventNumber: 400, clickCount: 1, pressure: 0
        ))
        NSApp.sendEvent(down)
        NSApp.sendEvent(up)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertEqual(model.selectedTab, firstTab, "The first click switches tabs")
        XCTAssertEqual(window.mouseDownsSent, 1, "The press reaches the window, which activates the app for a click")
        XCTAssertFalse(TabStripHandledPress.take(down), "The strip's view let the handled press pass without starting its own")
        XCTAssertTrue(window.firstResponder === model.focusedPane?.view, "The new tab's terminal is first responder once the app is active")
    }

    /// While Fugue is active the strip keeps the press to itself, as before.
    func testSidebarTabClickInActiveAppKeepsThePressInTheStrip() throws {
        _ = NSApplication.shared
        let suite = TestDefaults.name("FocusTests-active-tab-click-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defaults.set("off", forKey: "animationStyle")
        defaults.set("left", forKey: "tabStyle")
        defer { defaults.removeTestSuite(named: suite) }

        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        let window = SimulatedKeyWorkspaceWindow(model: model)
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.close() }
        _ = model.newTab(cwd: "/tmp")
        _ = model.newTab(cwd: "/tmp")
        let firstTab = model.tabs[0].id
        model.selectTab(model.tabs[1].id)
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        window.contentView?.layoutSubtreeIfNeeded()

        let savedTerminalAppActive = TerminalView.appIsActive
        TerminalView.appIsActive = { true }
        defer { TerminalView.appIsActive = savedTerminalAppActive }
        window.simulatedKey = true

        let root = try XCTUnwrap(window.contentView?.superview)
        var stack: [NSView] = [root]
        var foundStrip: NativeTabStripView?
        while let view = stack.popLast() {
            if let strip = view as? NativeTabStripView, strip.vertical { foundStrip = strip; break }
            stack.append(contentsOf: view.subviews)
        }
        let strip = try XCTUnwrap(foundStrip)
        let tabFrame = try XCTUnwrap(strip.tabFrames[firstTab])
        var local = NSPoint(x: tabFrame.midX - 30, y: tabFrame.midY)
        if !strip.host.isFlipped { local.y = strip.host.bounds.height - local.y }
        let windowPoint = strip.host.convert(local, to: nil)
        let down = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: windowPoint, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 401, clickCount: 1, pressure: 1
        ))
        let up = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp, location: windowPoint, modifierFlags: [], timestamp: 0.01,
            windowNumber: window.windowNumber, context: nil, eventNumber: 401, clickCount: 1, pressure: 0
        ))
        NSApp.sendEvent(down)
        NSApp.sendEvent(up)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertEqual(model.selectedTab, firstTab)
        XCTAssertEqual(window.mouseDownsSent, 0, "An active app's tab press stays with the strip's monitor")
    }

    func testTabHoverCardIgnoresMouseWhenSinglePaneAndDismissesOnAppDeactivate() throws {
        _ = NSApplication.shared
        let suite = TestDefaults.name("FocusTests-hover-card-mouse-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defaults.set("off", forKey: "animationStyle")
        defaults.set("left", forKey: "tabStyle")
        defer { defaults.removeTestSuite(named: suite) }

        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults, startShell: false)
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.close() }
        _ = window.model.newTab(cwd: "/tmp")
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))

        let cards = TabHoverCardController()
        defer { cards.dismissImmediately() }
        let tabID = try XCTUnwrap(window.model.selectedTab)

        // Single-pane tab card has no interactive buttons and must be click-through so clicking
        // the terminal underneath never lands on a .nonactivatingPanel.
        cards.presentImmediately(
            tabID: tabID,
            screenRect: NSRect(x: 100, y: 500, width: 220, height: 32),
            style: .left,
            window: window,
            model: window.model
        )
        let singlePanel = try XCTUnwrap(cards.panel)
        XCTAssertTrue(singlePanel.ignoresMouseEvents, "Single-pane hover card must ignore mouse events so clicks pass through to TerminalView")

        // Multi-pane tab card keeps interactive pane buttons, so it accepts mouse events while active,
        // and immediately tears down when the application resigns active.
        window.model.split(.columns)
        cards.presentImmediately(
            tabID: tabID,
            screenRect: NSRect(x: 100, y: 500, width: 220, height: 32),
            style: .left,
            window: window,
            model: window.model
        )
        let multiPanel = try XCTUnwrap(cards.panel)
        XCTAssertFalse(multiPanel.ignoresMouseEvents, "Multi-pane hover card must allow clicking individual pane rows")

        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        XCTAssertNil(cards.presentedTabID, "Deactivating the app must immediately dismiss any presented tab hover card")
        XCTAssertNil(cards.panel)
    }

    func testDelayedSkyLightAppActivationReconcilesTerminalFocusWithoutExtraAppSwitch() throws {
        _ = NSApplication.shared
        let suite = TestDefaults.name("FocusTests-delayed-skylight-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defaults.set("off", forKey: "animationStyle")
        defer { defaults.removeTestSuite(named: suite) }

        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        let window = SimulatedKeyWorkspaceWindow(model: model)
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.close() }
        _ = model.newTab(cwd: "/tmp")
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        window.contentView?.layoutSubtreeIfNeeded()

        let terminal = try XCTUnwrap(model.focusedPane?.view)
        var fakeAppActive = false
        let savedAppActive = TerminalView.appIsActive
        TerminalView.appIsActive = { fakeAppActive }
        defer { TerminalView.appIsActive = savedAppActive }

        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        window.simulatedKey = false
        XCTAssertFalse(terminal.terminalFocused)

        // Window becomes key and receives first-mouse click BEFORE SkyLight flips NSApp.isActive to true,
        // and didBecomeActiveNotification is coalesced / not re-posted afterwards.
        window.simulatedKey = true
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        let down = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: NSPoint(x: 40, y: 40), modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 200, clickCount: 1, pressure: 1
        ))
        terminal.mouseDown(with: down)
        let up = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp, location: NSPoint(x: 40, y: 40), modifierFlags: [], timestamp: 0.01,
            windowNumber: window.windowNumber, context: nil, eventNumber: 200, clickCount: 1, pressure: 0
        ))
        terminal.mouseUp(with: up)
        // Flush the immediate next-tick DispatchQueue.main.async before SkyLight finishes activating the app.
        DispatchQueue.main.async {}
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        XCTAssertFalse(terminal.terminalFocused)

        // SkyLight finishes activating the app ~30ms later without another notification.
        fakeAppActive = true
        RunLoop.main.run(until: Date().addingTimeInterval(0.12))
        XCTAssertTrue(terminal.terminalFocused, "Bounded post-click reconciliation must promote terminalFocused once NSApp.isActive settles")
    }

    func testSidebarTabClickClearsSettingsInputBlockAndSwitchesTabOnFirstClick() throws {
        _ = NSApplication.shared
        let suite = TestDefaults.name("FocusTests-settings-tab-click-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defaults.set("off", forKey: "animationStyle")
        defaults.set("left", forKey: "tabStyle")
        defer { defaults.removeTestSuite(named: suite) }

        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        let window = SimulatedKeyWorkspaceWindow(model: model)
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.close() }
        _ = model.newTab(cwd: "/tmp")
        _ = model.newTab(cwd: "/tmp")
        let firstTab = model.tabs[0].id
        let secondTab = model.tabs[1].id
        model.selectTab(secondTab)
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        window.contentView?.layoutSubtreeIfNeeded()

        var fakeAppActive = false
        let savedTerminalAppActive = TerminalView.appIsActive
        let savedHeaderAppActive = PaneHeaderButton.appIsActive
        TerminalView.appIsActive = { fakeAppActive }
        PaneHeaderButton.appIsActive = { fakeAppActive }
        defer {
            TerminalView.appIsActive = savedTerminalAppActive
            PaneHeaderButton.appIsActive = savedHeaderAppActive
        }

        let root = try XCTUnwrap(window.contentView?.superview)
        var stack: [NSView] = [root]
        var foundStrip: NativeTabStripView?
        while let view = stack.popLast() {
            if let strip = view as? NativeTabStripView, strip.vertical {
                foundStrip = strip
                break
            }
            stack.append(contentsOf: view.subviews)
        }
        let strip = try XCTUnwrap(foundStrip)
        let tabFrame = try XCTUnwrap(strip.tabFrames[firstTab])
        var local = NSPoint(x: tabFrame.midX - 30, y: tabFrame.midY)
        if !strip.host.isFlipped { local.y = strip.host.bounds.height - local.y }
        let windowPoint = strip.host.convert(local, to: nil)

        // Settings window is open and key, blocking workspace actions; app activation is still lagging.
        model.showSettings = true
        defer { model.showSettings = false }
        window.simulatedKey = false
        XCTAssertTrue(model.settingsBlocksInput)

        // Clicking a sidebar tab directly in WorkspaceWindow must clear settingsBlocksInput
        // and switch tabs on the very first click even before NSApp.isActive finishes flipping.
        let down = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: windowPoint, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 300, clickCount: 1, pressure: 1
        ))
        let up = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp, location: windowPoint, modifierFlags: [], timestamp: 0.01,
            windowNumber: window.windowNumber, context: nil, eventNumber: 300, clickCount: 1, pressure: 1
        ))
        NSApp.sendEvent(down)
        NSApp.sendEvent(up)
        fakeAppActive = true
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertFalse(model.settingsBlocksInput, "Clicking a sidebar tab in WorkspaceWindow must unblock settingsBlocksInput")
        XCTAssertEqual(model.selectedTab, firstTab, "First click on a sidebar tab while Settings is open must switch tabs")
        XCTAssertTrue(window.isKeyWindow)
    }

    func testWorkspaceBecomingKeyClearsSettingsBlockDuringDelayedAppActivationAndSessionSwitchPreservesSettingsInPlace() throws {
        _ = NSApplication.shared
        let suite = TestDefaults.name("FocusTests-settings-key-lag-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defaults.set("off", forKey: "animationStyle")
        defer { defaults.removeTestSuite(named: suite) }

        let sessionA = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        let window = SimulatedKeyWorkspaceWindow(model: sessionA)
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.close() }
        _ = sessionA.newTab(cwd: "/tmp")
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))

        var fakeAppActive = false
        let savedAppActive = TerminalView.appIsActive
        TerminalView.appIsActive = { fakeAppActive }
        defer { TerminalView.appIsActive = savedAppActive }

        sessionA.showSettings = true
        XCTAssertTrue(sessionA.settingsBlocksInput)
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))

        let settingsWindow = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? WorkspaceSettingsWindow }.first { $0.workspaceModel === sessionA }
        )
        let customFrame = NSRect(x: 240, y: 180, width: 760, height: 590)
        settingsWindow.setFrame(customFrame, display: false)
        settingsWindow.settingsNavigation?.open(.integrations)
        let settledFrame = settingsWindow.frame

        // WorkspaceWindow becomes key before SkyLight flips NSApp.isActive to true.
        window.simulatedKey = true
        window.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: window))
        XCTAssertFalse(sessionA.settingsBlocksInput, "WorkspaceWindow becoming key must clear settingsBlocksInput even when NSApp.isActive lags")
        XCTAssertTrue(sessionA.showSettings)

        // Switching to another session in the same window must hand off the existing Settings
        // window to the new session without closing it, moving it, resetting its page, or
        // re-locking workspace input.
        let sessionB = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false, sessionStore: sessionA.sessionStore)
        _ = sessionB.newTab(cwd: "/tmp")
        window.setActiveSession(sessionB)
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))

        XCTAssertFalse(sessionA.showSettings)
        XCTAssertFalse(sessionA.settingsBlocksInput)
        XCTAssertTrue(sessionB.showSettings, "Open Settings must transfer to the newly active session")
        XCTAssertFalse(sessionB.settingsBlocksInput, "Transferred background Settings must not lock input on the active workspace")

        let afterSwitch = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? WorkspaceSettingsWindow }.first { $0.workspaceModel === sessionB }
        )
        XCTAssertTrue(afterSwitch === settingsWindow, "Session switch must keep the same Settings window instance instead of closing/recreating it")
        XCTAssertEqual(afterSwitch.frame, settledFrame, "Session switch must preserve the Settings window's exact screen position and size")
        XCTAssertEqual(afterSwitch.settingsNavigation?.page, .integrations, "Session switch must preserve the current Settings page")
        XCTAssertFalse(afterSwitch.isKeyWindow, "Background Settings must not steal key focus from the activated workspace")

        // Closing Settings on sessionB and switching back to sessionA must not re-open Settings.
        sessionB.showSettings = false
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        window.setActiveSession(sessionA)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertFalse(sessionA.showSettings)
        XCTAssertFalse(sessionA.settingsBlocksInput)
        fakeAppActive = true
    }

    func testActivationPreservesFrontSettingsWindowAndMouseDownReassertsSettingsFront() throws {
        _ = NSApplication.shared
        let suite = TestDefaults.name("FocusTests-settings-zorder-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defaults.set("off", forKey: "animationStyle")
        defer { defaults.removeTestSuite(named: suite) }

        final class SpySettingsWindow: WorkspaceSettingsWindow {
            var orderFrontCalls = 0
            override var canBecomeKey: Bool { true }
            override func makeKeyAndOrderFront(_ sender: Any?) {
                orderFrontCalls += 1
            }
        }

        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        let workspaceWindow = SimulatedKeyWorkspaceWindow(model: model)
        workspaceWindow.alphaValue = 0
        workspaceWindow.orderBack(nil)
        defer { workspaceWindow.close() }

        let settingsWindow = SpySettingsWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        settingsWindow.isReleasedWhenClosed = false
        settingsWindow.workspaceModel = model
        settingsWindow.alphaValue = 0
        settingsWindow.orderBack(nil)
        defer { settingsWindow.close() }

        // 1. When Settings is frontmost in orderedWindows, app activation must keep Settings in
        // front rather than promoting the background WorkspaceWindow over it.
        let frontWhenSettingsVisible = AppDelegate.resolveFrontActivationWindow(
            keyWindow: nil,
            modalWindow: nil,
            orderedWindows: [settingsWindow, workspaceWindow],
            workspaceWindows: [workspaceWindow]
        )
        XCTAssertTrue(frontWhenSettingsVisible === settingsWindow)

        // 2. When Settings is actively opening (showSettings && settingsBlocksInput) and the
        // WorkspaceWindow is still at index 0, activation must prefer the Settings window (or nil
        // while the Settings window is still instantiating) rather than yanking WorkspaceWindow.
        model.showSettings = true
        defer { model.showSettings = false }
        let frontWhileSettingsPresent = AppDelegate.resolveFrontActivationWindow(
            keyWindow: nil,
            modalWindow: nil,
            orderedWindows: [workspaceWindow, settingsWindow],
            workspaceWindows: [workspaceWindow]
        )
        XCTAssertTrue(frontWhileSettingsPresent === settingsWindow)

        let frontWhileSettingsInstantiating = AppDelegate.resolveFrontActivationWindow(
            keyWindow: nil,
            modalWindow: nil,
            orderedWindows: [workspaceWindow],
            workspaceWindows: [workspaceWindow]
        )
        XCTAssertNil(frontWhileSettingsInstantiating)

        // 3. Clicking a non-key visible Settings window synchronously brings it key and front.
        let down = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: NSPoint(x: 40, y: 40),
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: settingsWindow.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1
        ))
        settingsWindow.sendEvent(down)
        XCTAssertEqual(settingsWindow.orderFrontCalls, 1)
    }

    func testChildHoverPanelsAndPendingPresentationCannotRaiseWorkspaceOverSettings() throws {
        _ = NSApplication.shared
        let suite = TestDefaults.name("FocusTests-settings-hover-zorder-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defaults.set("off", forKey: "animationStyle")
        defaults.set("left", forKey: "tabStyle")
        defer { defaults.removeTestSuite(named: suite) }

        let savedTipDelay = ShortcutToolTipController.initialDelay
        let savedTipFade = ShortcutToolTipController.fadeDuration
        let savedCardDelay = TabHoverCardController.hoverDelay
        ShortcutToolTipController.initialDelay = 0.05
        ShortcutToolTipController.fadeDuration = 0
        TabHoverCardController.hoverDelay = 0.05
        defer {
            ShortcutToolTipController.shared.dismiss()
            ShortcutToolTipController.initialDelay = savedTipDelay
            ShortcutToolTipController.fadeDuration = savedTipFade
            TabHoverCardController.hoverDelay = savedCardDelay
        }

        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        let workspaceWindow = SimulatedKeyWorkspaceWindow(model: model)
        workspaceWindow.alphaValue = 0
        workspaceWindow.orderBack(nil)
        defer { workspaceWindow.close() }
        _ = model.newTab(cwd: "/tmp")
        let tab = try XCTUnwrap(model.selectedTab)

        let control = NSView(frame: NSRect(x: 10, y: 10, width: 32, height: 28))
        workspaceWindow.contentView?.addSubview(control)

        // 1. Arm both a chrome ShortcutToolTip timer and a TabHoverCard timer right before Settings opens.
        let tips = ShortcutToolTipController.shared
        let cards = TabHoverCardController()
        defer { cards.dismissImmediately() }
        tips.hover(control, tip: ShortcutTip("New Tab", shortcut: "⌘T"), palette: .system(dark: false)) { control.bounds }
        cards.updateHover(
            tabID: tab,
            screenRect: NSRect(x: 100, y: 700, width: 220, height: 32),
            style: .left,
            window: workspaceWindow,
            model: model
        )

        // 2. Open Settings: transient WorkspaceWindow.windowDidBecomeKey while presentation is
        // pending must NOT clear settingsBlocksInput or let activation promote WorkspaceWindow.
        model.showSettings = true
        XCTAssertTrue(model.settingsPresentationPending)
        XCTAssertTrue(model.settingsBlocksInput)
        workspaceWindow.simulatedKey = true
        workspaceWindow.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: workspaceWindow))
        XCTAssertTrue(model.settingsBlocksInput, "Transient windowDidBecomeKey while Settings is instantiating must not clear settingsBlocksInput")
        XCTAssertNil(AppDelegate.resolveFrontActivationWindow(
            keyWindow: nil,
            modalWindow: nil,
            orderedWindows: [workspaceWindow],
            workspaceWindows: [workspaceWindow]
        ))

        // Wait for WorkspaceSettingsPresenter to instantiate and for both 50ms hover timers to expire.
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))

        XCTAssertFalse(model.settingsPresentationPending, "settingsPresentationPending must clear once WorkspaceSettingsWindow has presented")
        XCTAssertFalse(tips.isVisible, "ShortcutToolTip must dismiss on showSettings and not fire while Settings is active")
        XCTAssertNil(cards.presentedTabID, "Pending TabHoverCard timer must abort once Settings is open")

        // 3. Even if a hover card presents directly on a background WorkspaceWindow (e.g. after
        // Settings moved behind or during a race), ordering relative to the parent window must
        // never lift WorkspaceWindow above Settings in NSApp.orderedWindows.
        let settingsWindow = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? WorkspaceSettingsWindow }.first { $0.workspaceModel === model }
        )
        settingsWindow.alphaValue = 0
        settingsWindow.order(.above, relativeTo: workspaceWindow.windowNumber)
        model.clearSettingsInputBlock()
        cards.presentImmediately(
            tabID: tab,
            screenRect: NSRect(x: 100, y: 700, width: 220, height: 32),
            style: .left,
            window: workspaceWindow,
            model: model
        )
        let ordered = NSApp.orderedWindows
        if let settingsIndex = ordered.firstIndex(where: { $0 === settingsWindow }),
           let workspaceIndex = ordered.firstIndex(where: { $0 === workspaceWindow }) {
            XCTAssertLessThan(settingsIndex, workspaceIndex, "Child hover panel must never raise WorkspaceWindow above Settings")
        }
        model.showSettings = false
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    }
}
