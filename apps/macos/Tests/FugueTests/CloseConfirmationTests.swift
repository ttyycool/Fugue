import AppKit
import CTerminal
import XCTest
@testable import Fugue
import FugueTestDefaults

/// Build 1853 asks "Did you mean to close this session?" (or tab, pane, the other tabs or
/// panes) when a program in it is working, waiting on a response, or holds an unseen
/// response; otherwise the close happens at once.
final class CloseConfirmationTests: XCTestCase {
    private func report(_ pane: TerminalPane, _ state: String) {
        let bytes = Array("\u{1b}]7501;state=\(state):id=close-test:app=probe\u{7}".utf8)
        tc_terminal_write(pane.engine, bytes, bytes.count)
    }

    func testBusyProgramsAskBeforeClosingAndIdleOnesCloseAtOnce() throws {
        _ = NSApplication.shared
        let previous = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
        let suite = TestDefaults.name("fugue-close-confirm-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults)
        defer {
            CloseConfirmationPresenter.shared.dismiss()
            window.close(); defaults.removeTestSuite(named: suite)
            if let previous { setenv("SHELL", previous, 1) } else { unsetenv("SHELL") }
        }
        window.makeKeyAndOrderFront(nil)
        let model = window.model
        let first = try XCTUnwrap(model.focusedPane)
        waitUntil { first.view?.window === window }
        model.split(.columns)
        let second = try XCTUnwrap(model.focusedPane)
        waitUntil { second.view?.window === window }
        let tab = try XCTUnwrap(model.selectedTab)

        XCTAssertTrue(model.busyPrograms(.session(model.controlID)).isEmpty)
        var closed = false
        model.requestClose(.pane(first.id)) { closed = true }
        XCTAssertTrue(closed, "nothing busy: no question")

        report(first, "working")
        waitUntil { first.statuses.values.contains { $0.state == 1 } }
        XCTAssertEqual(model.busyPrograms(.pane(first.id)).map(\.reason), [.working])
        XCTAssertEqual(model.busyPrograms(.tab(tab)).map(\.id), [first.id])
        XCTAssertEqual(model.busyPrograms(.session(model.controlID)).map(\.id), [first.id])
        XCTAssertTrue(model.busyPrograms(.pane(second.id)).isEmpty)
        XCTAssertTrue(model.busyPrograms(.otherPanes).map(\.id) == [first.id], "the focused pane stays; the other is busy")
        XCTAssertEqual(model.busyPrograms(.pane(first.id)).first?.description, "is still working")

        closed = false
        model.requestClose(.pane(first.id)) { closed = true }
        XCTAssertFalse(closed, "a working program is closed only after confirmation")
        XCTAssertEqual(CloseConfirmationPresenter.shared.scope, .pane(first.id))
        XCTAssertNotNil(CloseConfirmationPresenter.shared.popover)
        CloseConfirmationPresenter.shared.dismiss()
        XCTAssertFalse(closed, "Cancel keeps the pane")

        report(first, "blocked")
        waitUntil { first.statuses.values.contains { $0.state == 3 } }
        XCTAssertEqual(model.busyPrograms(.pane(first.id)).first?.description, "is waiting on a response")
        // Done arriving on a visible pane is already seen on screen and must not trigger `.unseen`.
        report(second, "done")
        waitUntil { second.statuses.values.contains { $0.state == 2 } }
        XCTAssertTrue(model.busyPrograms(.pane(second.id)).isEmpty, "a response that came in on screen was seen")
        model.newTab(cwd: "/tmp")
        report(second, "working")
        waitUntil { second.statuses.values.contains { $0.state == 1 } }
        report(second, "done")
        waitUntil { second.statuses.values.contains { $0.state == 2 } }
        XCTAssertEqual(model.busyPrograms(.pane(second.id)).first?.description, "has a response you haven\u{2019}t seen")
        second.markStatusesSeen()
        XCTAssertTrue(model.busyPrograms(.pane(second.id)).isEmpty, "a response seen elsewhere (Fugue Agents' mark_seen) does not ask")
        model.selectTab(tab)

        XCTAssertEqual(CloseScope.session(UUID()).question, "Did you mean to close this session?")
        XCTAssertEqual(CloseScope.otherPanes.confirmTitle, "Close Other Panes")
    }

    /// The red button and Close Window end every session the window holds, so they ask as closing
    /// a session does; with nothing busy the window closes at once, as before.
    func testClosingAWindowAsksWhileAnyOfItsSessionsIsBusy() throws {
        _ = NSApplication.shared
        let previous = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
        let suite = TestDefaults.name("fugue-close-window-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults)
        defer {
            CloseConfirmationPresenter.shared.dismiss()
            window.close(); defaults.removeTestSuite(named: suite)
            if let previous { setenv("SHELL", previous, 1) } else { unsetenv("SHELL") }
        }
        window.makeKeyAndOrderFront(nil)
        let model = window.model
        let shown = try XCTUnwrap(model.focusedPane)
        waitUntil { shown.view?.window === window }
        let other = model.createSession(name: "Other", cwd: "/tmp", startShell: true, select: false)
        let hidden = try XCTUnwrap(other.focusedPane)

        XCTAssertTrue(model.busyPrograms(.window).isEmpty)
        XCTAssertTrue(window.windowShouldClose(window), "nothing busy: no question")
        XCTAssertNil(CloseConfirmationPresenter.shared.popover)

        report(hidden, "working")
        waitUntil { hidden.statuses.values.contains { $0.state == 1 } }
        XCTAssertTrue(model.busyPrograms(.session(model.controlID)).isEmpty, "the session on screen is idle")
        XCTAssertEqual(model.busyPrograms(.window).map(\.id), [hidden.id], "a session that is not shown closes with the window too")
        XCTAssertFalse(other.outlivesItsWindow, "a session on local PTYs ends with its window")
        // In a fugue-server the session is only let go of and its program goes on: no question
        // for it, as when Fugue quits. Closing that session itself ends it, and still asks.
        XCTAssertTrue(model.busyPrograms(.window, outlivesItsWindow: { $0 === other }).isEmpty,
                      "a server's session goes on after its window closes")
        XCTAssertEqual(model.busyPrograms(.session(other.controlID), outlivesItsWindow: { $0 === other }).map(\.id), [hidden.id],
                       "closing the session ends its terminals in the server")
        XCTAssertEqual(CloseScope.window.question, "Did you mean to close this window?")
        XCTAssertEqual(CloseScope.window.confirmTitle, "Close Window")

        XCTAssertFalse(window.windowShouldClose(window), "a working program is closed only after confirmation")
        XCTAssertEqual(CloseConfirmationPresenter.shared.scope, .window)
        XCTAssertNotNil(CloseConfirmationPresenter.shared.popover)
        let close = try XCTUnwrap(window.standardWindowButton(.closeButton))
        XCTAssertEqual(CloseConfirmationPresenter.anchor(for: .window, model: model, window: window),
                       close.convert(close.bounds, to: nil), "the question points at the red button")
        CloseConfirmationPresenter.shared.dismiss()
        XCTAssertFalse(model.isClosed, "Cancel keeps the window")
        XCTAssertFalse(hidden.isClosed)

        XCTAssertFalse(window.windowShouldClose(window))
        CloseConfirmationPresenter.shared.confirm()
        XCTAssertNil(CloseConfirmationPresenter.shared.popover)
        XCTAssertTrue(model.isClosed, "the red button closes the window and every session in it")
        XCTAssertTrue(other.isClosed)
        XCTAssertTrue(hidden.isClosed)
    }

    /// Quitting ends every program in every window: it asks once, by the same definition of busy, and
    /// Cancel leaves everything as it was, with nothing saved or closed.
    func testQuittingAsksWhileProgramsAreBusyAndCancelKeepsEverything() throws {
        let app = NSApplication.shared
        let previous = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
        let suite = TestDefaults.name("fugue-quit-confirm-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        SessionRestore.setEnabled(true, defaults: defaults)
        let delegate = AppDelegate()
        delegate.preferencesOverride = defaults
        delegate.replyToTermination = { _, _ in }
        defer {
            for window in Array(delegate.windows) { window.close() }
            defaults.removeTestSuite(named: suite)
            if let previous { setenv("SHELL", previous, 1) } else { unsetenv("SHELL") }
        }
        let first = delegate.createWorkspaceWindow(directory: "/tmp")!
        let second = delegate.createWorkspaceWindow(directory: "/tmp")!
        let idle = try XCTUnwrap(first.model.focusedPane), busy = try XCTUnwrap(second.model.focusedPane)
        XCTAssertTrue(QuitConfirmation.busyPrograms(in: delegate.allLiveModels).isEmpty)

        report(busy, "working")
        waitUntil { busy.statuses.values.contains { $0.state == 1 } }
        var asked: [[BusyProgram]] = []
        delegate.confirmQuit = { programs in asked.append(programs); return false }
        XCTAssertEqual(delegate.applicationShouldTerminate(app), .terminateCancel)
        XCTAssertEqual(asked.map { $0.map(\.id) }, [[busy.id]], "one question, naming the busy program in the other window")
        XCTAssertFalse(delegate.terminationPending)
        XCTAssertFalse(idle.isClosed)
        XCTAssertFalse(busy.isClosed)
        XCTAssertNil(defaults.data(forKey: SessionRestore.snapshotKey), "a cancelled quit has not started shutting down")

        delegate.confirmQuit = { programs in asked.append(programs); return true }
        XCTAssertNotEqual(delegate.applicationShouldTerminate(app), .terminateCancel)
        XCTAssertEqual(asked.count, 2)
        XCTAssertNotNil(defaults.data(forKey: SessionRestore.snapshotKey), "the shutdown sequence follows the answer")
        XCTAssertTrue(first.model.isClosed)
        XCTAssertTrue(second.model.isClosed)
    }

    /// A terminal that runs in a fugue-server keeps running when Fugue quits: quitting does not
    /// ask about it. Stopping the server ends it, and that asks, naming the busy agents.
    func testQuitLeavesServerTerminalsOutAndStoppingTheServerAsks() throws {
        _ = NSApplication.shared
        let previous = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
        let suite = TestDefaults.name("fugue-quit-server-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        let delegate = AppDelegate()
        delegate.preferencesOverride = defaults
        delegate.replyToTermination = { _, _ in }
        defer {
            for window in Array(delegate.windows) { window.close() }
            defaults.removeTestSuite(named: suite)
            if let previous { setenv("SHELL", previous, 1) } else { unsetenv("SHELL") }
        }
        let window = delegate.createWorkspaceWindow(directory: "/tmp")!
        let busy = try XCTUnwrap(window.model.focusedPane)
        report(busy, "working")
        waitUntil { busy.statuses.values.contains { $0.state == 1 } }
        XCTAssertEqual(QuitConfirmation.busyPrograms(in: delegate.allLiveModels).map(\.id), [busy.id], "a local PTY ends with Fugue")
        XCTAssertTrue(QuitConfirmation.busyPrograms(in: delegate.allLiveModels, keepsRunning: { $0 === busy }).isEmpty,
                      "a server's terminal goes on after Fugue quits")

        let detail = QuitConfirmation.detail([
            ServerBusyTerminalDTO(block_id: "block:a", name: "MR 1234567 报错", reason: "working", agent: "claude"),
            ServerBusyTerminalDTO(block_id: "block:b", name: "登录页面需求", reason: "blocked", agent: "claude"),
            ServerBusyTerminalDTO(block_id: "block:c", name: "SnackShop", reason: "unseen", agent: "codex"),
        ])
        XCTAssertEqual(detail.components(separatedBy: "\n"), [
            "MR 1234567 报错 " + L("is still working"),
            "登录页面需求 " + L("is waiting on a response"),
            "SnackShop " + L("has a response you haven\u{2019}t seen"),
        ])
        // No server here and no terminal on one: stopping asks nothing.
        var asked = 0
        delegate.confirmServerStopOverride = { _, _ in asked += 1; return false }
        XCTAssertTrue(MainActor.assumeIsolated { delegate.confirmServerStop(restart: false) })
        XCTAssertEqual(asked, 0)
    }

    func testQuitDoesNotAskWhenIdleOrAfterTheLastWindowAskedOrFromTheDebugChannel() throws {
        let app = NSApplication.shared
        let previous = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
        let suite = TestDefaults.name("fugue-quit-silent-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        var delegates: [AppDelegate] = []
        defer {
            CloseConfirmationPresenter.shared.dismiss()
            for delegate in delegates { for window in Array(delegate.windows) { window.close() } }
            defaults.removeTestSuite(named: suite)
            if let previous { setenv("SHELL", previous, 1) } else { unsetenv("SHELL") }
        }
        func makeDelegate() -> AppDelegate {
            let delegate = AppDelegate()
            delegate.preferencesOverride = defaults
            delegate.replyToTermination = { _, _ in }
            delegate.confirmQuit = { _ in XCTFail("This quit must not ask"); return false }
            delegates.append(delegate)
            return delegate
        }

        // Nothing busy: exactly as before.
        let idle = makeDelegate()
        idle.createWorkspaceWindow(directory: "/tmp")
        XCTAssertNotEqual(idle.applicationShouldTerminate(app), .terminateCancel)

        // The last window asked as it closed; the quit that follows finds its programs gone.
        let last = makeDelegate()
        let window = last.createWorkspaceWindow(directory: "/tmp")!
        window.makeKeyAndOrderFront(nil)
        let pane = try XCTUnwrap(window.model.focusedPane)
        report(pane, "working")
        waitUntil { pane.statuses.values.contains { $0.state == 1 } }
        XCTAssertFalse(window.windowShouldClose(window))
        CloseConfirmationPresenter.shared.confirm()
        XCTAssertTrue(last.windows.isEmpty)
        XCTAssertNotEqual(last.applicationShouldTerminate(app), .terminateCancel)

        // The debug channel's quit ends its own process without stopping at a question.
        let debug = makeDelegate()
        let working = try XCTUnwrap(debug.createWorkspaceWindow(directory: "/tmp")?.model.focusedPane)
        report(working, "working")
        waitUntil { working.statuses.values.contains { $0.state == 1 } }
        XCTAssertFalse(QuitConfirmation.busyPrograms(in: debug.allLiveModels).isEmpty)
        debug.quitsWithoutAsking = true
        XCTAssertNotEqual(debug.applicationShouldTerminate(app), .terminateCancel)
    }

    func testQuitAlertListsBusyProgramsAndCountsTheRest() {
        let programs = (0..<8).map { _ in BusyProgram(id: UUID(), tab: UUID(), name: "Claude Code", reason: .working) }
        XCTAssertEqual(QuitConfirmation.detail(Array(programs.prefix(2))), "Claude Code is still working\nClaude Code is still working")
        let lines = QuitConfirmation.detail(programs).components(separatedBy: "\n")
        XCTAssertEqual(lines.count, QuitConfirmation.listed + 1)
        XCTAssertEqual(lines.last, "and 2 more")
        Localization.shared.set(.simplifiedChinese)
        defer { Localization.shared.set(.english) }
        let blocked = BusyProgram(id: UUID(), tab: UUID(), name: "Codex", reason: .unseen)
        XCTAssertEqual(QuitConfirmation.detail([blocked]), "Codex 有你尚未查看的回复")
        XCTAssertEqual(L("Did you mean to quit Fugue?"), "要退出 Fugue 吗？")
        XCTAssertEqual(L("Did you mean to close this window?"), "要关闭此窗口吗？")
    }

    /// The popover is not under the workspace view's locale, so its question, its red button and each
    /// program's line take the interface language from the strings table themselves.
    func testPopoverTextFollowsTheInterfaceLanguage() {
        let pane = CloseScope.pane(UUID())
        XCTAssertEqual(pane.question, "Did you mean to close this pane?")
        XCTAssertEqual(pane.confirmTitle, "Close Pane")
        Localization.shared.set(.simplifiedChinese)
        defer { Localization.shared.set(.english) }
        XCTAssertEqual(pane.question, "要关闭此窗格吗？")
        XCTAssertEqual(pane.confirmTitle, "关闭窗格")
        XCTAssertEqual(CloseScope.window.question, "要关闭此窗口吗？")
        XCTAssertEqual(CloseScope.window.confirmTitle, "关闭窗口")
        XCTAssertEqual(CloseScope.session(UUID()).question, "要关闭此会话吗？")
        XCTAssertEqual(CloseScope.tab(UUID()).confirmTitle, "关闭标签页")
        XCTAssertEqual(CloseScope.otherTabs.question, "要关闭其他标签页吗？")
        XCTAssertEqual(CloseScope.otherPanes.confirmTitle, "关闭其他窗格")
        func described(_ reason: BusyProgram.Reason) -> String { BusyProgram(id: UUID(), tab: UUID(), name: "Codex", reason: reason).description }
        XCTAssertEqual(described(.working), "仍在运行")
        XCTAssertEqual(described(.blocked), "正在等待响应")
        XCTAssertEqual(described(.unseen), "有你尚未查看的回复")
        XCTAssertGreaterThan(CloseConfirmationView.width(pane.question), 30, "the popover is sized for the text it shows")
        // A Chinese question is short: the popover must still fit its buttons and show the rows.
        let busy = [BusyProgram(id: UUID(), tab: UUID(), name: "Claude Code", reason: .working)]
        let chinese = CloseConfirmationView.width(question: CloseScope.window.question, confirmTitle: CloseScope.window.confirmTitle, programs: busy)
        XCTAssertGreaterThan(chinese, CloseConfirmationView.width(CloseScope.window.question))
        XCTAssertGreaterThanOrEqual(chinese, 170)
        Localization.shared.set(.english)
        let english = CloseConfirmationView.width(question: CloseScope.window.question, confirmTitle: CloseScope.window.confirmTitle, programs: busy)
        XCTAssertEqual(english, CloseConfirmationView.width(CloseScope.window.question), "English keeps the question's width")
    }

    func testTabsMarkOnlyReportsThatArrivedOutOfView() throws {
        // Build 1853: a Blocked or Done report made while its tab was out of view puts a dot on
        // the tab's icon; once the tab has been on screen the dot goes.
        _ = NSApplication.shared
        let previous = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
        let suite = TestDefaults.name("fugue-unseen-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults)
        defer {
            window.close(); defaults.removeTestSuite(named: suite)
            if let previous { setenv("SHELL", previous, 1) } else { unsetenv("SHELL") }
        }
        window.makeKeyAndOrderFront(nil)
        let model = window.model
        let first = try XCTUnwrap(model.focusedPane)
        let firstTab = try XCTUnwrap(model.selectedTab)
        waitUntil { first.view?.window === window }
        model.newTab(cwd: "/tmp")
        let secondTab = try XCTUnwrap(model.selectedTab)
        XCTAssertNotEqual(firstTab, secondTab)

        report(first, "blocked")
        waitUntil { first.statuses.values.contains { $0.state == 3 } }
        XCTAssertEqual(first.unseenStatus?.state, 3, "reported out of view")
        model.selectTab(firstTab)
        XCTAssertNil(first.unseenStatus, "seen once on screen")
        report(first, "done")
        waitUntil { first.statuses.values.contains { $0.state == 2 } }
        model.selectTab(secondTab)
        XCTAssertNil(first.unseenStatus, "reported while on screen")
        report(first, "working")
        waitUntil { first.statuses.values.contains { $0.state == 1 } }
        XCTAssertTrue(first.isWorking)
    }

    func testViewedDoneSessionsDoNotTriggerCloseOrQuitConfirmation() throws {
        _ = NSApplication.shared
        let previous = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
        let suite = "fugue-close-seen-sessions-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults)
        defer {
            CloseConfirmationPresenter.shared.dismiss()
            window.close(); defaults.removeTestSuite(named: suite)
            if let previous { setenv("SHELL", previous, 1) } else { unsetenv("SHELL") }
        }
        window.makeKeyAndOrderFront(nil)
        let primary = window.model
        let primaryPane = try XCTUnwrap(primary.focusedPane)
        waitUntil { primaryPane.view?.window === window }

        let other = primary.createSession(name: "Background", cwd: "/tmp", startShell: true, select: false)
        let backgroundPane = try XCTUnwrap(other.focusedPane)

        // Done arrives on the hidden background session -> triggers window & quit confirmation.
        report(backgroundPane, "done")
        waitUntil { backgroundPane.statuses.values.contains { $0.state == 2 } }
        XCTAssertEqual(primary.busyPrograms(.window).map(\.id), [backgroundPane.id])
        XCTAssertEqual(QuitConfirmation.busyPrograms(in: [primary, other]).map(\.id), [backgroundPane.id])

        // Switching to view the background session marks it seen even without clicking/typing in the terminal.
        window.setActiveSession(other)
        XCTAssertTrue(other.busyPrograms(.window).isEmpty, "viewing the session clears unseen done confirmation")
        XCTAssertTrue(QuitConfirmation.busyPrograms(in: [primary, other]).isEmpty)
        XCTAssertTrue(window.windowShouldClose(window), "window closes without nagging once all done responses were viewed")
    }
}
