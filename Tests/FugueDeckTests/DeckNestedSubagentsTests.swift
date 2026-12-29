import XCTest
@testable import FugueDeck

/// A subagent's own subagents listed under it in the background strip, as Claude Code nests them.
/// Claude Code's program status records list every running subagent flat (seen live on
/// 2026-12-10, Claude Code 2.1.340: a depth-2 fork had a record of its own, no parent field); only
/// the subagent's `agent-<id>.meta.json` names its parent (`parentAgentId`, `spawnDepth`). The
/// metas below are shortened copies of what that version wrote.
final class DeckNestedSubagentsTests: XCTestCase {
    private static let topLevelMeta = #"{"agentType":"general-purpose","isBuiltIn":true,"launchedWithDefaults":true,"description":"Move permanent Web Shell into fugue-server","toolUseId":"toolu_019krhP8qhc3FDc2thifwJKV","spawnDepth":1,"requestShape":"background","requestNonInteractive":true,"model":"claude-opus-5-5","modelNotNamed":true,"effort":"high","pickedEffortModel":"claude-opus-5-5"}"#
    private static let nestedMeta = #"{"agentType":"fork","isFork":true,"isBuiltIn":true,"launchedWithDefaults":true,"description":"Swift side of server Web Shell","toolUseId":"toolu_01AdbhMrX4zp9en3cTLbsKAz","parentAgentId":"ad5863102cb8fc336","spawnDepth":2,"requestShape":"background","requestNonInteractive":true,"model":"inherit","pickedEffortModel":"claude-opus-5-5"}"#

    private func agent(_ id: String, _ title: String = "", at: Int64 = 0) -> DeckBackgroundTask {
        DeckBackgroundTask(id: id, title: title.isEmpty ? id : title, kind: .agent, updatedAtMs: at)
    }

    private func shell(_ id: String) -> DeckBackgroundTask {
        DeckBackgroundTask(id: id, title: id, kind: .shell)
    }

    private func layout(_ work: DeckBackgroundWork) -> [String] {
        work.tasks.map { String(repeating: "  ", count: $0.depth) + $0.id }
    }

    // MARK: Meta

    func testMetaParsesTheParentAndDepth() throws {
        let top = try XCTUnwrap(DeckSubagentMeta.parse(Data(Self.topLevelMeta.utf8)))
        XCTAssertNil(top.parentAgentID)
        XCTAssertEqual(top.spawnDepth, 1)
        XCTAssertEqual(top.agentType, "general-purpose")
        XCTAssertEqual(top.description, "Move permanent Web Shell into fugue-server")

        let nested = try XCTUnwrap(DeckSubagentMeta.parse(Data(Self.nestedMeta.utf8)))
        XCTAssertEqual(nested.parentAgentID, "ad5863102cb8fc336")
        XCTAssertEqual(nested.spawnDepth, 2)
        XCTAssertEqual(nested.agentType, "fork")
        XCTAssertEqual(nested.model, "inherit")

        // An older meta says neither; an empty parent is none.
        let old = try XCTUnwrap(DeckSubagentMeta.parse(Data(#"{"agentType":"general-purpose","description":"x"}"#.utf8)))
        XCTAssertNil(old.parentAgentID)
        XCTAssertNil(old.spawnDepth)
        XCTAssertNil(DeckSubagentMeta.parse(Data(#"{"parentAgentId":"  "}"#.utf8))?.parentAgentID)
        XCTAssertNil(DeckSubagentMeta.parse(Data("{\"agentType\":".utf8)), "a meta still being written is not read")
    }

    // MARK: Ordering

    func testChildrenFollowTheirParentAtAnyDepth() {
        // Claude Code's order: subagents oldest first, then shells.
        let work = DeckBackgroundWork(phase: .waitingForAgents, tasks: [
            agent("a1"), agent("a2"), agent("a3"), agent("a4"), agent("a5"), shell("b1"),
        ])
        let parents = ["a3": "a1", "a4": "a3", "a5": "a1"]
        let nested = work.nested { parents[$0.id] }
        XCTAssertEqual(layout(nested), ["a1", "  a3", "    a4", "  a5", "a2", "b1"])
        XCTAssertEqual(nested.phase, .waitingForAgents)
        XCTAssertEqual(nested.agentCount, 5)
        XCTAssertEqual(nested.shellCount, 1)
        XCTAssertEqual(nested.summary, work.summary)
    }

    func testSiblingsKeepTheirOrder() {
        let work = DeckBackgroundWork(phase: .alongside, tasks: [
            agent("p", at: 1), agent("c2", at: 2), agent("q", at: 3), agent("c1", at: 4), agent("c3", at: 5),
        ])
        let parents = ["c1": "p", "c2": "p", "c3": "p"]
        XCTAssertEqual(layout(work.nested { parents[$0.id] }), ["p", "  c2", "  c1", "  c3", "q"])
    }

    func testAChildWhoseParentIsGoneStaysAtTheTop() {
        // The parent finished (no record), or the meta names an agent this list does not have.
        let work = DeckBackgroundWork(phase: .waitingForAgents, tasks: [agent("a1"), agent("a2"), agent("a3")])
        let parents = ["a2": "gone", "a3": "a2"]
        XCTAssertEqual(layout(work.nested { parents[$0.id] }), ["a1", "a2", "  a3"])
    }

    func testNoParentsKnownKeepsTheFlatList() {
        let work = DeckBackgroundWork(phase: .turnEnded, tasks: [agent("a1"), agent("a2"), shell("b1")])
        XCTAssertEqual(work.nested { _ in nil }, work)
        // Only the counts known: unnamed tasks never nest.
        let counts = DeckBackgroundWork(phase: .turnEnded, tasks: [agent(""), agent("")])
        XCTAssertEqual(counts.nested { _ in "a1" }, counts)
    }

    func testOnlySubagentsNestAndCyclesStayListed() {
        // A shell's id never names a parent, and a self-parent or a cycle keeps every task listed.
        let work = DeckBackgroundWork(phase: .alongside, tasks: [agent("a1"), agent("a2"), agent("a3"), shell("b1")])
        let parents = ["a1": "a1", "a2": "a3", "a3": "a2", "b1": "a1"]
        let nested = work.nested { parents[$0.id] }
        XCTAssertEqual(layout(nested), ["a1", "a2", "  a3", "b1"])
        XCTAssertEqual(Set(nested.tasks.map(\.id)), Set(work.tasks.map(\.id)))
    }

    // MARK: Files

    /// A session folder as Claude Code leaves it: every subagent's log and meta in one flat
    /// `subagents/` folder, a nested one's meta naming its parent.
    private func makeSession() throws -> (home: URL, sessionLog: URL, subagents: URL) {
        let home = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("claude-nest-\(UUID().uuidString)")
        let sessionLog = home.appendingPathComponent("c0e84b54.jsonl")
        let subagents = home.appendingPathComponent("c0e84b54/subagents")
        try FileManager.default.createDirectory(at: subagents, withIntermediateDirectories: true)
        try "".write(to: sessionLog, atomically: true, encoding: .utf8)
        func write(_ id: String, _ meta: String) throws {
            try "".write(to: subagents.appendingPathComponent("agent-\(id).jsonl"), atomically: true, encoding: .utf8)
            try meta.write(to: subagents.appendingPathComponent("agent-\(id).meta.json"), atomically: true, encoding: .utf8)
        }
        try write("a748b74a7e62b2776", Self.topLevelMeta.replacingOccurrences(of: "Move permanent Web Shell into fugue-server", with: "Relay settings in Remote Hosts page"))
        try write("ad5863102cb8fc336", Self.topLevelMeta)
        try write("aa0d99c638bc46ea2", Self.nestedMeta)
        // A fork of the fork, two levels down.
        try write("ab00000000000000f", Self.nestedMeta.replacingOccurrences(of: "ad5863102cb8fc336", with: "aa0d99c638bc46ea2")
            .replacingOccurrences(of: #""spawnDepth":2"#, with: #""spawnDepth":3"#))
        return (home, sessionLog, subagents)
    }

    /// Claude Code's program status records for that session, flat and oldest first.
    private var liveTasks: [DeckBackgroundTask] {
        [
            agent("ad5863102cb8fc336", "Move permanent Web Shell into fugue-server", at: 1_796_880_659_938),
            agent("a748b74a7e62b2776", "Relay settings in Remote Hosts page", at: 1_796_880_689_629),
            agent("aa0d99c638bc46ea2", "Swift side of server Web Shell", at: 1_796_881_052_492),
            agent("ab00000000000000f", "Fork of the fork", at: 1_796_881_100_000),
            shell("b593l96by"),
        ]
    }

    func testParentsResolveFromASessionsMetaFiles() throws {
        let session = try makeSession()
        defer { try? FileManager.default.removeItem(at: session.home) }
        let parents = DeckSubagentParents()
        let log = session.sessionLog.path
        XCTAssertNil(parents.parent(ofAgent: "ad5863102cb8fc336", sessionLogPath: log))
        XCTAssertEqual(parents.parent(ofAgent: "aa0d99c638bc46ea2", sessionLogPath: log), "ad5863102cb8fc336")
        XCTAssertEqual(parents.parent(ofAgent: "ab00000000000000f", sessionLogPath: log), "aa0d99c638bc46ea2")
        XCTAssertNil(parents.parent(ofAgent: "../../etc", sessionLogPath: log))

        let work = DeckBackgroundWork(phase: .waitingForAgents, tasks: liveTasks)
        let nested = work.nested { parents.parent(ofAgent: $0.id, sessionLogPath: log) }
        XCTAssertEqual(layout(nested), [
            "ad5863102cb8fc336",
            "  aa0d99c638bc46ea2",
            "    ab00000000000000f",
            "a748b74a7e62b2776",
            "b593l96by",
        ])

        // Each meta read once: later renders ask the cache.
        let reads = parents.reads
        _ = work.nested { parents.parent(ofAgent: $0.id, sessionLogPath: log) }
        XCTAssertEqual(parents.reads, reads)
    }

    func testAMissingMetaIsRetriedLater() throws {
        let session = try makeSession()
        defer { try? FileManager.default.removeItem(at: session.home) }
        let parents = DeckSubagentParents(retryAfter: 3)
        let log = session.sessionLog.path
        let t0 = Date()
        XCTAssertNil(parents.parent(ofAgent: "ac1111111111111aa", sessionLogPath: log, now: t0))
        XCTAssertEqual(parents.reads, 1)
        XCTAssertNil(parents.parent(ofAgent: "ac1111111111111aa", sessionLogPath: log, now: t0.addingTimeInterval(1)))
        XCTAssertEqual(parents.reads, 1, "not looked for again right away")

        // Claude Code writes it; the next look after the wait finds it.
        try Self.nestedMeta.write(to: session.subagents.appendingPathComponent("agent-ac1111111111111aa.meta.json"), atomically: true, encoding: .utf8)
        XCTAssertEqual(parents.parent(ofAgent: "ac1111111111111aa", sessionLogPath: log, now: t0.addingTimeInterval(4)), "ad5863102cb8fc336")
        XCTAssertEqual(parents.reads, 2)
    }

    // MARK: Store

    @MainActor
    func testTheStoreNestsTheSelectedTabsSubagentsOnlyForALocalClaudeLog() throws {
        let session = try makeSession()
        defer { try? FileManager.default.removeItem(at: session.home) }
        let store = DeckStore(autoStart: false)
        let work = DeckBackgroundWork(phase: .waitingForAgents, tasks: liveTasks)

        // No transcript yet: flat.
        XCTAssertEqual(store.nestedBackgroundWork(work), work)

        store.activeTranscript = DeckStructuredTranscript(agent_name: "Claude Code", activity: .working, source: "track_a_claude",
                                                          source_path: session.sessionLog.path, approval: nil, turns: [], viewport_tail: "")
        let nested = store.nestedBackgroundWork(work)
        XCTAssertEqual(nested.tasks.map(\.depth), [0, 1, 2, 0, 0])
        XCTAssertEqual(nested.tasks.map(\.id), ["ad5863102cb8fc336", "aa0d99c638bc46ea2", "ab00000000000000f", "a748b74a7e62b2776", "b593l96by"])
        XCTAssertEqual(nested.countsLabel, work.countsLabel)

        // A log on another host (its path not on this Mac) keeps today's flat list.
        store.activeTranscript = DeckStructuredTranscript(agent_name: "Claude Code", activity: .working, source: "track_a_claude",
                                                          source_path: "/Users/someone-else/.claude/projects/-x/c0e84b54.jsonl",
                                                          approval: nil, turns: [], viewport_tail: "")
        XCTAssertEqual(store.nestedBackgroundWork(work), work)

        // Not a Claude Code log: flat.
        store.activeTranscript = DeckStructuredTranscript(agent_name: "Codex", activity: .working, source: "track_a_codex",
                                                          source_path: session.sessionLog.path, approval: nil, turns: [], viewport_tail: "")
        XCTAssertEqual(store.nestedBackgroundWork(work), work)
    }
}
