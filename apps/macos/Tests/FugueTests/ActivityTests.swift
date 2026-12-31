import AppKit
import CTerminal
import XCTest
@testable import Fugue

final class ActivityTests: XCTestCase {
    private var originalShell: String?
    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        originalShell = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
    }
    override func tearDown() {
        if let originalShell { setenv("SHELL", originalShell, 1) } else { unsetenv("SHELL") }
        super.tearDown()
    }
    private func report(_ pane: TerminalPane, _ state: Int) {
        let name = ["idle", "working", "done", "blocked", "error"][state]
        let bytes = Array("\u{1b}]7501;state=\(name):id=activity-test:app=test:msg=TG9jYWwgdGFzaw\u{7}".utf8)
        tc_terminal_write(pane.engine, bytes, bytes.count)
    }
    func testLiveListTracksProtocolReportsClearAndPaneRemoval() throws {
        // A program without shell integration: a login shell's first prompt mark
        // clears transient status, which would race this test's reports.
        let pane = try TerminalPane(cwd: "/tmp", launchCommand: TerminalLaunchCommand(arguments: ["/bin/cat"]))
        defer { pane.close() }
        let activity = WorkspaceActivityList()
        activity.bind([pane])
        XCTAssertTrue(activity.panes.isEmpty)
        report(pane, 2)
        waitUntil { activity.panes.map(\.id) == [pane.id] }
        XCTAssertEqual(pane.attention?.state, 2)
        pane.acknowledge()
        waitUntil { activity.panes.isEmpty }
        report(pane, 3)
        waitUntil { activity.panes.count == 1 }
        activity.bind([])
        report(pane, 4)
        let drained = expectation(description: "Removed source notifications drained")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 1)
        XCTAssertTrue(activity.panes.isEmpty)
    }
    func testActivitySelectionRestoresPaneWithoutChangingStatusOrLayout() throws {
        let window = WorkspaceWindow(directory: "/tmp")
        let model = window.model
        defer { window.close() }
        window.makeKeyAndOrderFront(nil)
        let first = try XCTUnwrap(model.focusedPane)
        report(first, 2)
        let firstTab = try XCTUnwrap(model.selectedTab)
        model.newTab()
        waitUntil { model.focusedPane?.view?.window === window }
        let layout = model.tabs.map(\.layout)
        model.toggleActivity()
        XCTAssertTrue(model.showActivity)
        model.selectActivityTab(firstTab)
        waitUntil { window.firstResponder === first.view }
        XCTAssertFalse(model.showActivity)
        XCTAssertTrue(model.focusedPane === first)
        XCTAssertEqual(model.tabs.map(\.layout), layout)
        XCTAssertEqual(first.attention?.state, 2, "Viewing activity does not erase program reports")
    }
    func testStaleActivitySelectionAndModalAdmission() throws {
        let model = WorkspaceModel(cwd: "/tmp")
        defer { model.closeAll() }
        let old = try XCTUnwrap(model.focusedPane)
        let tab = try XCTUnwrap(model.selectedTab)
        report(old, 2)
        model.newTab()
        let surviving = try XCTUnwrap(model.focusedPane)
        model.toggleActivity()
        model.closeTab(tab)
        model.selectActivityTab(tab)
        XCTAssertTrue(model.focusedPane === surviving)
        model.showSettings = true
        XCTAssertFalse(model.showActivity)
        model.toggleActivity()
        XCTAssertFalse(model.showActivity)
        model.showSettings = false
        model.showPalette = true
        model.toggleActivity()
        XCTAssertTrue(model.showActivity)
        XCTAssertFalse(model.showPalette)
        model.showPalette = true
        XCTAssertFalse(model.showActivity)
        model.closeAll()
        model.toggleActivity()
        XCTAssertFalse(model.showActivity)
    }
    func testActivityShortcutIsConsumedAndDoesNotWriteToPTY() throws {
        let model = WorkspaceModel(cwd: "/tmp")
        defer { model.closeAll() }
        let pane = try XCTUnwrap(model.focusedPane)
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: .command, timestamp: 1, windowNumber: 0, context: nil,
            characters: ".", charactersIgnoringModifiers: ".", isARepeat: false, keyCode: 47))
        XCTAssertTrue(model.performNavigationKeyEquivalent(event))
        XCTAssertTrue(model.showActivity)
        XCTAssertTrue(model.performNavigationKeyEquivalent(event))
        XCTAssertFalse(model.showActivity)
        XCTAssertEqual(pane.pendingInputBytes, 0)
        let keyboard = ActivityKeyboardView()
        keyboard.dismiss = { model.showActivity = false }
        let tabID = try XCTUnwrap(model.selectedTab)
        keyboard.choose = { model.selectActivityTab(tabID) }
        report(pane, 2)
        model.toggleActivity()
        XCTAssertTrue(keyboard.performKeyEquivalent(with: event))
        XCTAssertFalse(model.showActivity)
        model.toggleActivity()
        let enter = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: [], timestamp: 1, windowNumber: 0, context: nil,
            characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        keyboard.keyDown(with: enter)
        XCTAssertFalse(model.showActivity)
        XCTAssertTrue(model.focusedPane === pane)
    }
    func testActivityListSkipsRedundantPublishWhenPanesUnchanged() throws {
        let pane = try TerminalPane(cwd: "/tmp", launchCommand: TerminalLaunchCommand(arguments: ["/bin/cat"]))
        defer { pane.close() }
        let buttonActivity = WorkspaceActivityList()
        let popoverActivity = WorkspaceActivityList(tracksStatusUpdates: true)
        buttonActivity.bind([pane])
        popoverActivity.bind([pane])

        report(pane, 1)
        waitUntil { buttonActivity.panes.map(\.id) == [pane.id] && popoverActivity.panes.map(\.id) == [pane.id] }
        pane.markStatusesSeen()
        waitUntil { !buttonActivity.hasUnseen }

        var buttonChanges = 0
        let buttonSink = buttonActivity.objectWillChange.sink { buttonChanges += 1 }
        defer { buttonSink.cancel() }
        let revisionBefore = popoverActivity.statusRevision

        // Same pane remains active while status transitions from working -> done and stays seen.
        pane.statuses = ["activity-test": ProgramStatus(id: "activity-test", state: 2, kind: 0, progress: -1, app: "test", message: "Done", title: "")]
        pane.markStatusesSeen()
        let drained = expectation(description: "Activity updates drained")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 1)

        XCTAssertEqual(buttonChanges, 0, "WorkspaceActivityList must not republish unchanged panes")
        XCTAssertGreaterThan(popoverActivity.statusRevision, revisionBefore, "popover list still tracks status transitions for grouping")
    }

    /// A pane on a server that resolves activity (`activity.v1`): Activity, the unseen dot and the
    /// working dots follow the server's activity, not the raw records, and acknowledging leaves the
    /// records to the server (which drops them for every client).
    func testActivityListFollowsServerActivity() throws {
        let client = FugueServerClient(remoteHostID: UUID(), remoteHostName: "box")
        var block = ServerBlockSnapshotDTO(
            block_id: "block:\(UUID().uuidString)", window_id: "window:\(UUID().uuidString)",
            session_id: "session:\(UUID().uuidString)", title: "claude", label: nil, program_name: "claude",
            cwd: "/tmp", cols: 80, rows: 24, cell_width: 9, cell_height: 20, pid: 100,
            foreground_group: 100, starting: false, exited: nil, output_seq: 0, statuses: [:]
        )
        block.activity = .make(rev: 1, phase: "idle")
        let pane = try TerminalPane(serverClient: client, block: block, preferGeneratedTitles: true)
        defer { pane.close() }
        let activity = WorkspaceActivityList()
        activity.bind([pane])
        XCTAssertTrue(activity.panes.isEmpty)

        // A dialog only the server reads on screen: no raw record, yet blocked.
        pane.applyServerActivity(.make(rev: 2, phase: "blocked", seen: false, message: "Session paused", blockedKind: "session_dialog"))
        waitUntil { activity.panes.map(\.id) == [pane.id] && activity.hasUnseen }
        XCTAssertEqual(pane.attention?.state, 3)
        XCTAssertEqual(pane.attention?.message, "Session paused")
        XCTAssertTrue(pane.statuses.isEmpty)

        // Raw records that disagree (a stale done) do not change what is shown.
        pane.applyServerStatuses(["": ServerProgramStatusDTO(id: "", state: 2, kind: 0, progress: -1, app: "claude-code",
                                                             message: "", title: "", updated_at_ms: 1, seen: false)])
        XCTAssertEqual(pane.tabAttention?.state, 3)

        // Seen on the server: the dot goes; the row stays (D1).
        pane.applyServerActivity(.make(rev: 3, phase: "blocked", seen: true, blockedKind: "session_dialog"))
        waitUntil { !activity.hasUnseen }
        XCTAssertEqual(activity.panes.count, 1)

        // Background-only work shows the working dots.
        pane.applyServerActivity(.make(rev: 4, phase: "working", turn: 2, workingSub: "background_only", background: "turn_ended"))
        XCTAssertTrue(pane.isWorking)
        XCTAssertEqual(pane.backgroundPhase, .turnEnded)

        // Acknowledge on a server pane is the server's: nothing is dropped here.
        pane.applyServerActivity(.make(rev: 5, phase: "done", turn: 2, seen: false))
        pane.acknowledge()
        XCTAssertEqual(pane.statuses.count, 1)
        XCTAssertEqual(pane.tabAttention?.state, 2)
        pane.applyServerActivity(.make(rev: 6, phase: "idle", turn: 2))
        waitUntil { activity.panes.isEmpty }
    }

    func testBundledActivitySoundsLoadFromCompressedCAF() throws {
        for choice in ProgramActivitySound.allCases {
            let url = try XCTUnwrap(ProgramActivityAudio.soundURL(for: choice), choice.rawValue)
            XCTAssertEqual(url.pathExtension, "caf", "Expected compressed CAF sound for \(choice.rawValue)")
            XCTAssertNotNil(NSSound(contentsOf: url, byReference: false), "NSSound failed to decode \(url.lastPathComponent)")
        }
    }
}
