import Foundation
import Observation
import XCTest
@testable import FugueDeck

/// A new session or tab made in Deck keeps one row, highlighted, from the moment it is made to
/// the moment its agent's tab replaces it (user report 2026-12-07: "Deck创建新会话后，tab高亮会在
/// Deck中来回跳，需要保持住同一个tab，不要消失再生成"). Fugue's list is replayed over time by the
/// mock control socket, with Deck's poll refreshing meanwhile, and the sidebar's rows are
/// recorded at every change: in no state may the highlight leave the new row (or its
/// replacement), the row leave its place, or both rows show.
@MainActor
final class DeckNewSessionHandoverTests: XCTestCase {
    struct Row: Equatable, CustomStringConvertible {
        let key: String
        let selected: Bool
        var description: String { (selected ? "*" : "") + key }
    }

    /// The sidebar's rows (`DeckSidebarView.listedRows`) after every change to what they read.
    final class SidebarRecorder {
        let store: DeckStore
        let hostID: String
        private(set) var states: [[Row]] = []
        private var stopped = false

        init(store: DeckStore, hostID: String) {
            self.store = store
            self.hostID = hostID
            record()
            observe()
        }

        func stop() { stopped = true }

        private func rows() -> [Row] {
            DeckSidebarView.listedRows(store: store, hostID: hostID).map { Row(key: $0.key, selected: $0.selected) }
        }

        private func observe() {
            guard !stopped else { return }
            withObservationTracking {
                _ = rows()
            } onChange: { [weak self] in
                // Read once the change has landed, as a render would (the next main-actor turn).
                Task { @MainActor in
                    self?.record()
                    self?.observe()
                }
            }
        }

        func record() {
            guard !stopped else { return }
            let now = rows()
            if now != states.last { states.append(now) }
        }
    }

    /// Every recorded state shows exactly one highlighted row, the new tab's (`pendingKey`) and
    /// then, for good, its replacement's, at one place in the list, never both.
    private func assertStaysOnOneRow(_ states: [[Row]], pendingKey: String, finalKey: String, file: StaticString = #filePath, line: UInt = #line) {
        let trace = states.map { $0.map(\.description).joined(separator: " ") }.joined(separator: "\n")
        if ProcessInfo.processInfo.environment["FUGUE_DECK_HANDOVER_TRACE"] != nil { print("sidebar states:\n\(trace)") }
        XCTAssertGreaterThan(states.count, 1, "no change recorded", file: file, line: line)
        var place: Int?
        var replaced = false
        for (index, state) in states.enumerated() {
            let selected = state.enumerated().filter(\.element.selected)
            XCTAssertEqual(selected.count, 1, "state \(index): one highlighted row\n\(trace)", file: file, line: line)
            guard let (at, row) = selected.first.map({ ($0.offset, $0.element) }) else { continue }
            XCTAssertTrue([pendingKey, finalKey].contains(row.key), "state \(index): the highlight is on \(row.key)\n\(trace)", file: file, line: line)
            XCTAssertFalse(state.contains { $0.key == pendingKey } && state.contains { $0.key == finalKey },
                           "state \(index): the new tab and its replacement both listed\n\(trace)", file: file, line: line)
            if let place { XCTAssertEqual(at, place, "state \(index): the row moved\n\(trace)", file: file, line: line) }
            place = place ?? at
            if row.key == finalKey { replaced = true }
            if replaced { XCTAssertEqual(row.key, finalKey, "state \(index): back to the new tab\n\(trace)", file: file, line: line) }
        }
        XCTAssertEqual(states.last?.first(where: \.selected)?.key, finalKey, "ends on the agent's tab\n\(trace)", file: file, line: line)
    }

    private func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    /// Deck's own poll, faster: a refresh every 40 ms while the launch runs.
    private func poll(_ store: DeckStore, hostID: String) -> Task<Void, Never> {
        Task { @MainActor in
            while !Task.isCancelled {
                await store.refreshHostState(id: hostID)
                try? await Task.sleep(nanoseconds: 40_000_000)
            }
        }
    }

    private func seededServer() throws -> MockLocalControlServer {
        let server = try MockLocalControlServer()
        server.seedSession(
            id: "session:existing-1", label: "Fugue",
            windows: [.init(id: "window:w-1", label: "Claude", blockID: "block:b-1", programName: "claude", title: "Claude Code", cwd: "/tmp", statusState: "idle")]
        )
        server.seedSession(
            id: "session:existing-2", label: "Docs",
            windows: [.init(id: "window:w-2", label: "Codex", blockID: "block:b-2", programName: "codex", title: "Codex", cwd: "/tmp", statusState: "idle")]
        )
        server.setSupportsSessionCreate(true)
        // Fugue lists a new window with its shell first and sees the agent run a moment later.
        server.setAgentsStartLater(true)
        return server
    }

    /// New Session on this Mac, then Claude Code in it: Fugue makes the session with a shell
    /// window, Deck opens the agent's window and closes the shell's, and Fugue sees Claude run a
    /// moment later.
    func testNewSessionOnThisMacKeepsItsRowHighlightedUntilTheAgentsTab() async throws {
        let server = try seededServer()
        defer { server.stop() }
        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        defer { store.shutdownAllTransports() }
        let localID = DeckHostConfig.localMac.id
        await store.connectHost(id: localID)
        store.selectThread(hostID: localID, sessionID: "session:existing-1", windowID: "window:w-1")

        let created = store.createNewSession(hostID: localID, label: "feature-x", cwd: "/tmp")
        let recorder = SidebarRecorder(store: store, hostID: localID)
        XCTAssertEqual(recorder.states.last?.last, Row(key: "pending-tab::\(created.tab.id)", selected: true),
                       "the new session sits where Fugue adds it, last")
        let polling = poll(store, hostID: localID)
        let launch = Task { await store.launchAgentInPendingTab(tabID: created.tab.id, agent: .claude) }
        let opened = await waitUntil(timeout: 5) { server.recordedOps.contains { $0["op"] as? String == "new" || $0["method"] as? String == "session.create" } }
        XCTAssertTrue(opened)
        try? await Task.sleep(nanoseconds: 400_000_000)
        server.startLaunchedAgents()
        await launch.value
        try? await Task.sleep(nanoseconds: 300_000_000)
        polling.cancel()
        recorder.record()
        recorder.stop()

        let session = try XCTUnwrap(server.snapshotSessions().first { $0.label == "feature-x" })
        let window = try XCTUnwrap(session.windows.first)
        XCTAssertEqual(session.windows.count, 1, "the shell window gave way to Claude's")
        let finalKey = DeckStore.threadKey(hostID: localID, sessionID: session.id, windowID: window.id)
        assertStaysOnOneRow(recorder.states, pendingKey: "pending-tab::\(created.tab.id)", finalKey: finalKey)
        XCTAssertTrue(store.pendingTabs.isEmpty)
        XCTAssertTrue(store.pendingSessions.isEmpty)
        XCTAssertTrue(store.launchedAgentWindows.values.allSatisfy { $0.runningSince != nil },
                      "Fugue sees Claude run: the window is an agent's of its own, its mark only settling")
        XCTAssertFalse(recorder.states.contains { $0.contains { $0.key.hasSuffix("window:created-") } }, "the shell window was never listed")
    }

    /// New Tab in a session that has tabs: the new tab's row sits last, where Fugue adds the
    /// agent's window, and the window's row takes its place.
    func testNewTabInASessionKeepsItsRowHighlightedUntilTheAgentsTab() async throws {
        let server = try seededServer()
        defer { server.stop() }
        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        defer { store.shutdownAllTransports() }
        let localID = DeckHostConfig.localMac.id
        await store.connectHost(id: localID)
        store.selectThread(hostID: localID, sessionID: "session:existing-2", windowID: "window:w-2")

        let tab = store.createNewTab(hostID: localID, sessionID: "session:existing-1", cwd: "/tmp")
        let recorder = SidebarRecorder(store: store, hostID: localID)
        XCTAssertEqual(recorder.states.last?.map(\.key).firstIndex(of: "pending-tab::\(tab.id)"), 1, "after the session's tab")
        let polling = poll(store, hostID: localID)
        let launch = Task { await store.launchAgentInPendingTab(tabID: tab.id, agent: .claude) }
        let opened = await waitUntil(timeout: 5) { server.recordedOps.contains { $0["op"] as? String == "new" || $0["method"] as? String == "session.create" } }
        XCTAssertTrue(opened)
        try? await Task.sleep(nanoseconds: 400_000_000)
        server.startLaunchedAgents()
        await launch.value
        try? await Task.sleep(nanoseconds: 300_000_000)
        polling.cancel()
        recorder.record()
        recorder.stop()

        let session = try XCTUnwrap(server.snapshotSessions().first { $0.id == "session:existing-1" })
        let window = try XCTUnwrap(session.windows.last)
        XCTAssertEqual(session.windows.count, 2)
        assertStaysOnOneRow(recorder.states, pendingKey: "pending-tab::\(tab.id)",
                            finalKey: DeckStore.threadKey(hostID: localID, sessionID: session.id, windowID: window.id))
    }

    /// The order rule on its own: threads with no tab of the session first, then the session's
    /// tabs in Fugue's order with a linked thread where its tab is, then new tabs.
    func testGroupRowsFollowFuguesTabOrder() {
        func window(_ id: String) -> DeckWindowSnapshot {
            DeckWindowSnapshot(window_id: id, session_id: "s", label: id, focused_block_id: "b-\(id)", blocks: [])
        }
        func thread(_ id: String) -> DeckAppServerThreadSummary {
            DeckAppServerThreadSummary(provider: .codex, threadID: id, name: id, preview: "", cwd: "/tmp", model: nil,
                                       reasoningEffort: nil, gitBranch: nil, updatedAt: 0, statusType: "idle")
        }
        let linked = thread("t-linked"), loose = thread("t-loose")
        let pending = DeckPendingTab(id: "p", hostID: "h", sessionID: "s", cwd: "/tmp")
        let rows = DeckSidebarView.groupRows(
            windows: [window("w1"), window("w3")],
            linkedThreads: [linked, loose],
            linkedWindowIDs: [linked.id: "w2"],
            fugueWindowOrder: ["w1", "w2", "w3"],
            pendingTabs: [pending]
        )
        XCTAssertEqual(rows.map(\.id), ["thread::\(loose.id)", "window::w1", "thread::\(linked.id)", "window::w3", "pending-tab::p"])
    }
}
