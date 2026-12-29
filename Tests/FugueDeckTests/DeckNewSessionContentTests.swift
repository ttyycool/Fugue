import Foundation
import Observation
import XCTest
@testable import FugueDeck

/// What the centre shows while a new tab made in Deck hands over to its agent's tab, sent from
/// the new-agent page (live QA 2026-12-07, item 22: the sidebar's highlight stayed, but for
/// 0.4–0.8 s the centre showed another page: another tab, a "新建对话" draft page in
/// another folder, or an older conversation from the folder). The centre is recorded at every
/// change, Fugue's list replayed over time by the mock control socket with Deck's poll running:
/// it shows the new tab's launching state, then the agent's tab, and nothing else in between.
@MainActor
final class DeckNewSessionContentTests: XCTestCase {
    /// What the centre draws, as `DeckConversationView` and `DeckThreadHeaderView` choose it.
    static func contentState(_ store: DeckStore) -> String {
        if let tab = store.activePendingTab { return "pending:\(tab.id)" }
        guard store.hasActiveThread else {
            // The draft page ("要在 ⟨folder⟩ 里做些什么？" under "新建对话").
            return "draft:\(store.effectiveComposerCwd)"
        }
        let key = store.activeThreadKey ?? "?"
        let shown = store.activeTranscript.map { transcript in
            transcript.turns.map(\.text) + (store.activeThreadKey.map { store.undeliveredPrompts(for: $0, in: transcript) } ?? []).map(\.text)
        }
        return "thread:\(key) \(shown.map { $0.joined(separator: Self.turnSeparator) } ?? "<loading>")"
    }

    static let turnSeparator = "\u{1}"

    @MainActor final class ContentRecorder {
        let store: DeckStore
        private(set) var states: [String] = []
        private var stopped = false

        init(store: DeckStore) {
            self.store = store
            record()
            observe()
        }

        func stop() { stopped = true }

        private func observe() {
            guard !stopped else { return }
            withObservationTracking {
                _ = DeckNewSessionContentTests.contentState(store)
            } onChange: { [weak self] in
                Task { @MainActor in
                    self?.record()
                    self?.observe()
                }
            }
        }

        func record() {
            guard !stopped else { return }
            let now = DeckNewSessionContentTests.contentState(store)
            if now != states.last { states.append(now) }
        }
    }

    /// The centre shows the new tab (`pendingID`), then only the agent's tab (`finalKey`), never
    /// a draft page, another tab, or a turn other than the `own` ones (another conversation's).
    private func assertStaysOnTheNewTab(_ states: [String], pendingID: String, finalKey: String, own: Set<String>,
                                        file: StaticString = #filePath, line: UInt = #line) {
        let trace = states.joined(separator: "\n").replacingOccurrences(of: Self.turnSeparator, with: " | ")
        if ProcessInfo.processInfo.environment["FUGUE_DECK_HANDOVER_TRACE"] != nil { print("content states:\n\(trace)") }
        var handedOver = false
        for (index, state) in states.enumerated() {
            if state == "pending:\(pendingID)" {
                XCTAssertFalse(handedOver, "state \(index): back to the new tab\n\(trace)", file: file, line: line)
                continue
            }
            XCTAssertTrue(state.hasPrefix("thread:\(finalKey) "), "state \(index): shows \(state)\n\(trace)", file: file, line: line)
            let shown = String(state.dropFirst("thread:\(finalKey) ".count))
            if shown != "<loading>", !shown.isEmpty {
                for text in shown.components(separatedBy: Self.turnSeparator) where !own.contains(text) {
                    XCTAssertTrue(false, "state \(index): shows \"\(text)\" from another conversation\n\(trace)", file: file, line: line)
                }
            }
            handedOver = true
        }
        XCTAssertTrue(handedOver, "ends on the agent's tab\n\(trace)", file: file, line: line)
    }

    private func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    private func poll(_ store: DeckStore, hostID: String) -> Task<Void, Never> {
        Task { @MainActor in
            while !Task.isCancelled {
                await store.refreshHostState(id: hostID)
                try? await Task.sleep(nanoseconds: 40_000_000)
            }
        }
    }

    /// A folder no agent ever logged a conversation for, so this Mac's own logs stay out of it.
    private let freshFolder = "/tmp/deck-content-\(UUID().uuidString.prefix(8))"

    // Deck checks a new session's folder before it starts anything there: it exists.
    override func setUp() async throws {
        try FileManager.default.createDirectory(atPath: freshFolder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(atPath: freshFolder)
    }

    /// New Session on this Mac, Claude Code, first prompt from the new-agent page: Fugue lists the
    /// agent's window with its shell first and sees Claude run a moment later.
    func testSendingFromANewSessionShowsOnlyTheNewTabUntilItsAgentsConversation() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        server.seedSession(
            id: "session:shop", label: "SHOP",
            windows: [.init(id: "window:w-shop", label: "login-page-animation-fix", blockID: "block:b-shop", programName: "claude", title: "Claude Code", cwd: freshFolder, statusState: "idle")]
        )
        server.setSupportsSessionCreate(true)
        server.setAgentsStartLater(true)
        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        defer { store.shutdownAllTransports() }
        let localID = DeckHostConfig.localMac.id
        await store.connectHost(id: localID)
        store.selectThread(hostID: localID, sessionID: "session:shop", windowID: "window:w-shop")

        let created = store.createNewSession(hostID: localID, label: "restless-meadow", cwd: freshFolder)
        let recorder = ContentRecorder(store: store)
        let polling = poll(store, hostID: localID)
        let launch = Task { await store.launchAgentInPendingTab(tabID: created.tab.id, agent: .claude, initialPrompt: "Reply with exactly: NEW-SESSION-OK") }
        let opened = await waitUntil(timeout: 5) { server.recordedOps.contains { $0["op"] as? String == "new" || $0["method"] as? String == "session.create" } }
        XCTAssertTrue(opened)
        try? await Task.sleep(nanoseconds: 500_000_000)
        // Claude starts and shows its input box.
        let session = try XCTUnwrap(server.snapshotSessions().first { $0.label == "restless-meadow" })
        let window = try XCTUnwrap(session.windows.last)
        server.setCaptureText(blockID: window.blockID, text: "❯ \n────\n  ? for shortcuts")
        server.startLaunchedAgents()
        await launch.value
        try? await Task.sleep(nanoseconds: 400_000_000)
        polling.cancel()
        recorder.record()
        recorder.stop()

        assertStaysOnTheNewTab(recorder.states, pendingID: created.tab.id,
                               finalKey: DeckStore.threadKey(hostID: localID, sessionID: session.id, windowID: window.id),
                               own: ["Reply with exactly: NEW-SESSION-OK"])
    }

    /// As above, and while Claude starts Fugue reports its tab's program once more as the shell
    /// (the launch command's wrapper shell, or a process lookup that came back late): the tab is
    /// the agent's still. Before, the selection fell back to the first session's tab for that
    /// update (another tab) and came back when the launch looked again.
    func testATabWhoseAgentFlickersWhileStartingKeepsTheCentre() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        server.seedSession(
            id: "session:shop", label: "SHOP",
            windows: [.init(id: "window:w-shop", label: "login-page-animation-fix", blockID: "block:b-shop", programName: "claude", title: "Claude Code", cwd: freshFolder, statusState: "idle")]
        )
        server.setSupportsSessionCreate(true)
        server.setAgentsStartLater(true)
        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        defer { store.shutdownAllTransports() }
        let localID = DeckHostConfig.localMac.id
        await store.connectHost(id: localID)
        store.selectThread(hostID: localID, sessionID: "session:shop", windowID: "window:w-shop")

        let created = store.createNewSession(hostID: localID, label: "restless-meadow", cwd: freshFolder)
        let recorder = ContentRecorder(store: store)
        let polling = poll(store, hostID: localID)
        let launch = Task { await store.launchAgentInPendingTab(tabID: created.tab.id, agent: .claude, initialPrompt: "Reply with exactly: NEW-SESSION-OK") }
        let opened = await waitUntil(timeout: 5) { server.recordedOps.contains { $0["op"] as? String == "new" || $0["method"] as? String == "session.create" } }
        XCTAssertTrue(opened)
        try? await Task.sleep(nanoseconds: 300_000_000)
        let session = try XCTUnwrap(server.snapshotSessions().first { $0.label == "restless-meadow" })
        let window = try XCTUnwrap(session.windows.last)
        server.setCaptureText(blockID: window.blockID, text: "❯ \n────\n  ? for shortcuts")
        server.startLaunchedAgents()
        let seen = await waitUntil(timeout: 3) { store.selectedBlock?.block_id == window.blockID }
        XCTAssertTrue(seen)
        try? await Task.sleep(nanoseconds: 200_000_000)
        // One listing shows the shell in front again, then Claude.
        func setProgram(_ program: String, status: String?) {
            server.replaceSessions(server.snapshotSessions().map { entry in
                var entry = entry
                for index in entry.windows.indices where entry.windows[index].id == window.id {
                    entry.windows[index].programName = program
                    entry.windows[index].statusState = status
                }
                return entry
            })
        }
        setProgram("zsh", status: nil)
        try? await Task.sleep(nanoseconds: 250_000_000)
        setProgram("claude", status: "idle")
        await launch.value
        try? await Task.sleep(nanoseconds: 400_000_000)
        polling.cancel()
        recorder.record()
        recorder.stop()

        assertStaysOnTheNewTab(recorder.states, pendingID: created.tab.id,
                               finalKey: DeckStore.threadKey(hostID: localID, sessionID: session.id, windowID: window.id),
                               own: ["Reply with exactly: NEW-SESSION-OK"])
    }

    /// The rule on its own: another log's turns are hidden until the new conversation's own log
    /// is read (the prompt in it, or, started without one, a log other than the one there before).
    func testAFreshConversationHidesOnlyAnotherConversationsTurns() {
        func read(_ path: String, _ texts: [String]) -> DeckStructuredTranscript {
            DeckStructuredTranscript(agent_name: "Claude Code", activity: .idle, source: "track_a_claude", source_path: path,
                                     approval: nil, turns: texts.enumerated().map { DeckTranscriptTurn(id: "\(path)-\($0.offset)", kind: .user, text: $0.element) },
                                     viewport_tail: "")
        }
        var fresh: DeckFreshConversation? = DeckFreshConversation(firstPrompt: "fix   the\ntests please")
        XCTAssertEqual(DeckFreshConversation.screened(read("/old.jsonl", ["hi"]), fresh: &fresh).turns, [])
        XCTAssertNotNil(fresh)
        XCTAssertEqual(DeckFreshConversation.screened(read("/new.jsonl", ["fix the tests please"]), fresh: &fresh).turns.count, 1)
        XCTAssertNil(fresh, "the prompt is in it: the conversation is the agent's own")

        fresh = DeckFreshConversation(firstPrompt: nil)
        XCTAssertEqual(DeckFreshConversation.screened(read("/old.jsonl", ["hi"]), fresh: &fresh).turns, [])
        XCTAssertEqual(DeckFreshConversation.screened(read("/old.jsonl", ["hi"]), fresh: &fresh).turns, [])
        XCTAssertEqual(DeckFreshConversation.screened(read("/new.jsonl", ["typed in the terminal"]), fresh: &fresh).turns.count, 1)
        XCTAssertNil(fresh)

        fresh = DeckFreshConversation(firstPrompt: "go")
        _ = DeckFreshConversation.screened(read("/registered.jsonl", []), fresh: &fresh)
        XCTAssertNil(fresh, "Claude Code registered the new session: its log is read from then on")

        fresh = DeckFreshConversation(firstPrompt: "go")
        let later = Date().addingTimeInterval(DeckFreshConversation.watchFor + 1)
        XCTAssertEqual(DeckFreshConversation.screened(read("/old.jsonl", ["hi"]), fresh: &fresh, now: later).turns.count, 1)
        XCTAssertNil(fresh, "a prompt that never arrives does not hide the tab's conversation for good")
    }
}
