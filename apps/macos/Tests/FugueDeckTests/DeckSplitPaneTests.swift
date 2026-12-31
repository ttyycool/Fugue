import XCTest
@testable import FugueDeck

/// A tab split into several agent panes is listed as one conversation per pane, under the tab's
/// name; what Deck asks of Fugue still names the tab, or the pane.
final class DeckSplitPaneTests: XCTestCase {
    private func block(_ id: String, program: String, title: String) -> DeckBlockSnapshot {
        DeckBlockSnapshot(
            block_id: id, window_id: "window:t", session_id: "session:s", title: title, label: nil,
            program_name: program, cwd: "/tmp", cols: 80, rows: 24, pid: 1, foreground_group: 1,
            starting: false, exited: nil, output_seq: 1, statuses: [:]
        )
    }

    private func tab(_ blocks: [DeckBlockSnapshot], focused: String) -> DeckWindowSnapshot {
        DeckWindowSnapshot(window_id: "window:t", session_id: "session:s", label: "deck-split", focused_block_id: focused, blocks: blocks)
    }

    func testEachAgentPaneOfASplitTabIsAnEntry() {
        let claude = block("block:a", program: "claude", title: "Claude Code")
        let shell = block("block:sh", program: "zsh", title: "zsh")
        let codex = block("block:b", program: "codex", title: "Codex")
        let panes = tab([claude, shell, codex], focused: "block:b").splitIntoAgentPanes()

        XCTAssertEqual(panes.map(\.window_id), ["window:t", "window:t#block:b"], "the first pane keeps the tab's id")
        XCTAssertEqual(panes.map { $0.blocks.map(\.block_id) }, [["block:a"], ["block:b"]], "the shell is no agent's")
        XCTAssertEqual(panes.map(\.activeAgentBlock?.block_id), ["block:a", "block:b"])
        XCTAssertEqual(Set(panes.map(\.fugueWindowID)), ["window:t"])
        XCTAssertEqual(Set(panes.map(\.label)), ["deck-split"], "all under the tab's name")
        XCTAssertTrue(panes.allSatisfy(\.isSplitPane))
        XCTAssertEqual(Set(panes.map(\.id)).count, 2)
    }

    func testATabWithOneAgentStaysAsItIs() {
        let one = tab([block("block:a", program: "claude", title: "Claude Code"), block("block:sh", program: "zsh", title: "zsh")], focused: "block:sh")
        XCTAssertEqual(one.splitIntoAgentPanes(), [one])
        XCTAssertFalse(one.isSplitPane)
        XCTAssertEqual(one.fugueWindowID, "window:t")
    }

    func testTheTabsIdForAPanesEntry() {
        XCTAssertEqual(DeckWindowSnapshot.fugueWindowID(fromDeckID: "window:t#block:b"), "window:t")
        XCTAssertEqual(DeckWindowSnapshot.fugueWindowID(fromDeckID: "window:t"), "window:t")
    }

    func testRowsSayWhichPane() {
        let panes = tab([block("block:a", program: "claude", title: "Claude Code"), block("block:b", program: "claude", title: "Claude Code")], focused: "block:a").splitIntoAgentPanes()
        let session = DeckSessionSnapshot(session_id: "session:s", label: "", cwd: "/tmp", active_window_id: "window:t", revision: 0, windows: panes)
        XCTAssertEqual(panes.map { DeckSidebarView.rowTitle($0, in: session) }, ["deck-split · 分屏 1/2", "deck-split · 分屏 2/2"])
    }
}

/// With `FUGUE_DECK_SPLIT_SOCKET` set to a fugue-server's `server.sock`, prints the rows Deck
/// lists for its split tabs. A live check, skipped otherwise.
final class DeckSplitPaneProbeTests: XCTestCase {
    func testProbeLiveSplitTabs() async throws {
        guard let socket = ProcessInfo.processInfo.environment["FUGUE_DECK_SPLIT_SOCKET"] else {
            throw XCTSkip("FUGUE_DECK_SPLIT_SOCKET not set")
        }
        let server = DeckServerClient(host: .localMac, localSocketPath: socket)
        try await server.connect()
        defer { server.disconnect() }
        for session in try await server.fetchState().sessions {
            for tab in session.windows where tab.blocks.count > 1 {
                var listed = session
                listed.windows = session.windows.flatMap { $0.splitIntoAgentPanes() }
                for row in tab.splitIntoAgentPanes() {
                    print("PROBE", DeckSidebarView.rowTitle(row, in: listed), "|", row.window_id, "|", row.activeAgentBlock?.block_id ?? "-", row.activeAgentBlock?.detectedAgentName ?? "-")
                }
            }
        }
    }
}
