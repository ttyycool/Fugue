import Foundation
import XCTest
@testable import FugueDeck

/// Verifies `/goal` parsing from Cursor store messages + live terminal screen banners,
/// `/goal` user prompt preservation, and DeckStore completed-goal dismissal.
final class DeckGoalStateTests: XCTestCase {
    func testParseScreenBannerActiveAndPaused() {
        let active = DeckGoalParser.parseScreenBanner("  Goal active (42s) · Fix all remaining issues  ")
        XCTAssertEqual(active?.status, .active)
        XCTAssertEqual(active?.duration, "42s")

        let paused = DeckGoalParser.parseScreenBanner("  Goal paused (2m 10s) · Need confirmation")
        XCTAssertEqual(paused?.status, .paused)
        XCTAssertEqual(paused?.duration, "2m 10s")

        XCTAssertNil(DeckGoalParser.parseScreenBanner("No goal banner here"))
    }

    func testExtractGoalFromMessagesTracksCreatePauseAndComplete() {
        let messages: [[String: Any]] = [
            ["role": "user", "content": "<user_query>/goal Verify and fix every item in the tracker</user_query>"],
            [
                "role": "assistant",
                "content": [
                    [
                        "type": "tool-call",
                        "toolName": "CallDynamicTool",
                        "args": [
                            "namespace": "cursor",
                            "toolName": "CreateGoal",
                            "arguments": ["objective": "Verify and fix every item in the tracker"],
                        ],
                    ],
                ],
            ],
        ]
        let created = DeckGoalParser.extract(inCursorMessages: messages, screen: "")
        XCTAssertEqual(created?.status, .active)
        XCTAssertEqual(created?.objective, "Verify and fix every item in the tracker")

        var pausedMessages = messages
        pausedMessages.append([
            "role": "assistant",
            "content": [
                [
                    "type": "tool-call",
                    "toolName": "UpdateGoal",
                    "args": ["status": "paused"],
                ],
            ],
        ])
        let paused = DeckGoalParser.extract(inCursorMessages: pausedMessages, screen: "")
        XCTAssertEqual(paused?.status, .paused)
        XCTAssertEqual(paused?.objective, "Verify and fix every item in the tracker")

        var completedMessages = pausedMessages
        completedMessages.append([
            "role": "assistant",
            "content": [
                [
                    "type": "tool-call",
                    "toolName": "CallDynamicTool",
                    "args": [
                        "namespace": "cursor",
                        "toolName": "UpdateGoal",
                        "arguments": ["status": "complete"],
                    ],
                ],
            ],
        ])
        let done = DeckGoalParser.extract(inCursorMessages: completedMessages, screen: "")
        XCTAssertEqual(done?.status, .complete)
        XCTAssertEqual(done?.objective, "Verify and fix every item in the tracker")
    }

    func testScreenBannerOverridesStatusAndDurationLabel() {
        let messages: [[String: Any]] = [
            [
                "role": "assistant",
                "content": [
                    [
                        "type": "tool-call",
                        "toolName": "CreateGoal",
                        "args": ["objective": "Ship Browser Use"],
                    ],
                ],
            ],
        ]
        let state = DeckGoalParser.extract(inCursorMessages: messages, screen: "  Goal paused (1m 5s)\n")
        XCTAssertEqual(state?.status, .paused)
        XCTAssertEqual(state?.objective, "Ship Browser Use")
        XCTAssertEqual(state?.duration_label, "1m 5s")
    }

    /// `/goal clear` (2026-12-09): Cursor sends any `/goal <text>` to the model, which created no
    /// goal; the prompt's text is not a goal in progress.
    func testSlashGoalPromptWithoutCreateGoalIsNoGoal() {
        let messages: [[String: Any]] = [
            ["role": "user", "content": "<user_query>/goal test goal func</user_query>"],
            ["role": "user", "content": "<user_query>/goal clear</user_query>"],
            ["role": "assistant", "content": [["type": "text", "text": "目前没有处于激活状态的 Goal"]]],
        ]
        XCTAssertNil(DeckGoalParser.extract(inCursorMessages: messages, screen: ""))
        XCTAssertNil(DeckGoalParser.extract(inCursorMessages: messages, screen: " → Add a follow-up\n"))
    }

    func testCreateGoalWithoutObjectiveTakesThePromptsObjective() {
        let messages: [[String: Any]] = [
            ["role": "user", "content": "<user_query>/goal Ship the fix</user_query>"],
            ["role": "assistant", "content": [["type": "tool-call", "toolName": "CreateGoal", "args": [:] as [String: Any]]]],
        ]
        XCTAssertEqual(DeckGoalParser.extract(inCursorMessages: messages, screen: "")?.objective, "Ship the fix")
    }

    func testClearedGoalEnds() {
        let messages: [[String: Any]] = [
            ["role": "assistant", "content": [["type": "tool-call", "toolName": "CreateGoal", "args": ["objective": "Audit"]]]],
            ["role": "assistant", "content": [["type": "tool-call", "toolName": "UpdateGoal", "args": ["status": "cleared"]]]],
        ]
        XCTAssertNil(DeckGoalParser.extract(inCursorMessages: messages, screen: ""))
    }

    /// Cursor shows `Goal active` / `Goal paused` under the prompt while a goal runs: a screen
    /// without it has no goal running, whatever the messages said; a completed goal stays.
    func testScreenWithoutBannerEndsActiveGoalButKeepsCompletedOne() {
        let created: [[String: Any]] = [
            ["role": "assistant", "content": [["type": "tool-call", "toolName": "CreateGoal", "args": ["objective": "Audit"]]]],
        ]
        XCTAssertNil(DeckGoalParser.extract(inCursorMessages: created, screen: " → Add a follow-up\n"))
        XCTAssertEqual(DeckGoalParser.extract(inCursorMessages: created, screen: "  Goal active (3s)\n")?.status, .active)

        let completed = created + [
            ["role": "assistant", "content": [["type": "tool-call", "toolName": "UpdateGoal", "args": ["status": "complete"]]]],
        ]
        XCTAssertEqual(DeckGoalParser.extract(inCursorMessages: completed, screen: " → Add a follow-up\n")?.status, .complete)
    }

    /// Claude Code's `Goal achieved`, and Codex's / TRAE's goal lines.
    func testCompletionAndCodexGoalLines() {
        XCTAssertEqual(DeckGoalParser.parseScreenBanner("  ⎿  Goal achieved\n> \n")?.status, .complete)
        let achieved = DeckGoalParser.parseScreenBanner("  Goal achieved (12m 4s)\n")
        XCTAssertEqual(achieved?.status, .complete)
        XCTAssertEqual(achieved?.duration, "12m 4s")
        let pursuing = DeckGoalParser.parseScreenBanner("  Pursuing goal (3m 2s)\n")
        XCTAssertEqual(pursuing?.status, .active)
        XCTAssertEqual(pursuing?.duration, "3m 2s")
        XCTAssertEqual(DeckGoalParser.parseScreenBanner("  Pursuing goal\n")?.status, .active)
        for line in ["Goal paused (/goal resume)", "Goal stalled (/goal resume)", "Goal hit usage limits (/goal resume)"] {
            let parsed = DeckGoalParser.parseScreenBanner("  \(line)\n")
            XCTAssertEqual(parsed?.status, .paused, line)
            XCTAssertNil(parsed?.duration, "a command hint is no duration: \(line)")
        }
        XCTAssertNil(DeckGoalParser.parseScreenBanner("  Goal couldn't be achieved\n"))
    }

    /// A completed line with no goal known shows no card: there is no text to show (an achieved
    /// goal never read, or a line left on screen after the goal was cleared).
    func testACompletedLineAloneShowsNoCard() {
        XCTAssertNil(DeckGoalParser.merged(nil, screen: "  ⎿  Goal achieved\n> \n", unknownObjective: ""))
        XCTAssertEqual(DeckGoalParser.merged(nil, screen: "  Goal active (3s)\n", unknownObjective: "")?.status, .active)
    }

    /// Cursor summarises a long chat into a root that no longer lists its older messages, the
    /// goal's `CreateGoal` among them; a later `UpdateGoal` names only a status. The goal keeps
    /// the `/goal <objective>` prompt's text (the store's `CreateGoal` is looked up afterwards:
    /// `DeckCursorTranscriptTests.testACompletedGoalKeepsTheTextOfACreateGoalSummarisedAway`).
    func testAnUpdateGoalWithoutItsCreateGoalTakesThePromptsObjective() {
        let messages: [[String: Any]] = [
            ["role": "user", "content": "<user_query>/goal Ship the release notes</user_query>"],
            ["role": "user", "content": "<user_info>summary of the chat so far</user_info>"],
            ["role": "assistant", "content": [["type": "tool-call", "toolName": "CallDynamicTool",
                                               "args": ["toolName": "UpdateGoal", "arguments": ["status": "complete"]]]]],
        ]
        var fold = DeckGoalParser.CursorGoalFold()
        for message in messages { DeckGoalParser.fold(message, into: &fold) }
        XCTAssertEqual(fold.goal, DeckGoalState(objective: "Ship the release notes", status: .complete))
        XCTAssertTrue(fold.objectiveLost)

        // `/goal clear` names no objective.
        var cleared = DeckGoalParser.CursorGoalFold()
        for message in [["role": "user", "content": "<user_query>/goal clear</user_query>"]] + messages.suffix(1) {
            DeckGoalParser.fold(message, into: &cleared)
        }
        XCTAssertEqual(cleared.goal?.objective, "")

        // A CreateGoal folded later is the goal's own text again.
        DeckGoalParser.fold(["role": "assistant", "content": [["type": "tool-call", "toolName": "CreateGoal", "args": ["objective": "Next"]]]], into: &fold)
        XCTAssertFalse(fold.objectiveLost)
        XCTAssertEqual(fold.goal?.objective, "Next")
    }

    func testSlashGoalCommandClassificationAndToolSummary() throws {
        XCTAssertTrue(DeckLocalTrackAReader.cursorIsCommand("/clear"))
        XCTAssertTrue(DeckLocalTrackAReader.cursorIsCommand("/goal"))
        XCTAssertFalse(DeckLocalTrackAReader.cursorIsCommand("/goal Fix all remaining bugs"))

        let createdTool = DeckLocalTrackAReader.cursorTool(
            name: "CallDynamicTool",
            args: [
                "namespace": "cursor",
                "toolName": "CreateGoal",
                "arguments": ["objective": "Verify and fix every item"],
            ]
        )
        XCTAssertEqual(createdTool.name, "Goal")
        XCTAssertEqual(createdTool.detail, "Verify and fix every item")

        let completedTool = DeckLocalTrackAReader.cursorTool(
            name: "UpdateGoal",
            args: ["status": "complete"]
        )
        XCTAssertEqual(completedTool.name, "Goal")
        XCTAssertEqual(completedTool.detail, "目标已完成")

        let messages: [[String: Any]] = [
            ["role": "user", "content": "<user_query>/goal Fix all remaining bugs</user_query>"],
            ["role": "assistant", "content": [["type": "text", "text": "Starting goal verification."]]],
        ]
        let turns = try XCTUnwrap(DeckLocalTrackAReader.cursorTurns(from: messages))
        XCTAssertEqual(turns.first(where: { $0.kind == .user })?.text, "/goal Fix all remaining bugs")
    }

    @MainActor
    func testDismissCompletedGoalHidesBannerUntilNewGoalAppears() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let sessionID = "session:90a10000-0000-0000-0000-000000000001"
        server.replaceSessions([.init(
            id: sessionID,
            label: "Repo",
            windows: [
                .init(id: "window:w1", label: "Work", blockID: "block:b1", programName: "cursor-agent", title: "Cursor", cwd: "/tmp", statusState: "idle"),
            ],
            captureText: ""
        )])
        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        defer { store.shutdownAllTransports() }
        let localID = DeckHostConfig.localMac.id
        await store.connectHost(id: localID)
        store.selectThread(hostID: localID, sessionID: sessionID, windowID: "window:w1")
        XCTAssertNotNil(store.activeThreadKey)

        let completed = DeckGoalState(objective: "Finish audit", status: .complete, duration_label: "30s")
        store.activeTranscript = DeckStructuredTranscript(
            agent_name: "Cursor",
            activity: .idle,
            source: "track_a_cursor",
            source_path: nil,
            approval: nil,
            turns: [],
            viewport_tail: "",
            goal_state: completed
        )
        XCTAssertEqual(store.visibleGoalState?.objective, "Finish audit")

        store.dismissCompletedGoal(completed)
        XCTAssertNil(store.visibleGoalState, "dismissing completed goal hides it for the same objective")

        store.activeTranscript?.goal_state = DeckGoalState(objective: "Next goal", status: .active, duration_label: "5s")
        XCTAssertEqual(store.visibleGoalState?.objective, "Next goal")
    }
}
