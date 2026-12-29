import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// The end of the conversation as a Claude Code tab goes through a turn that leaves shells
/// running: the server counts the tab as working throughout, and the strip says "思考中" only
/// while the agent itself works.
@MainActor
final class DeckTurnEndedStripTests: XCTestCase {
    private typealias Activity = DeckServerActivity

    /// What the server says of the tab: working since ten minutes ago, on an answer that began
    /// `answering` seconds ago, with `shells` and `agents` in the background.
    private func activity(_ sub: Activity.Working.Sub, _ phase: String?, answering: TimeInterval? = nil, agents: Int = 0, shells: Int = 0) -> Activity {
        let tasks = (0..<agents).map { Activity.BackgroundTask(id: "a\($0)", kind: "agent", title: "Read the server side", since_ms: 0) }
            + (0..<shells).map { Activity.BackgroundTask(id: "b\($0)", kind: "shell", title: "sleep 90", since_ms: 0) }
        let background = phase.map {
            Activity.Background(phase: $0, own_turn_over: $0 != "alongside", agents: agents, shells: shells, other: 0, tasks: tasks)
        }
        let ago = { (seconds: TimeInterval) in Int64((Date().timeIntervalSince1970 - seconds) * 1000) }
        return Activity(rev: 1, phase: .working, since_ms: ago(600), answering_since_ms: answering.map(ago),
                        working: .init(sub: sub), background: background)
    }

    private struct Tab {
        let store: DeckStore, key: String, window: NSWindow, hosting: NSHostingView<AnyView>
    }

    private func openTab(dark: Bool = false) throws -> Tab {
        NSApplication.shared.setActivationPolicy(.accessory)
        // SwiftUI makes its accessibility elements, which the tests read, only when they are asked for.
        NSApp.setValue(true, forKey: "accessibilityEnhancedUserInterface")
        let store = DeckStore(autoStart: false, localControlDirectory: NSTemporaryDirectory() + "deck-ended-\(UUID().uuidString)")
        let block = DeckBlockSnapshot(
            block_id: "block:w", window_id: "window:w", session_id: "session:w", title: "✳ Claude Code", label: nil,
            program_name: "claude", cwd: "/tmp", cols: 120, rows: 40, pid: 0, foreground_group: 0,
            starting: false, exited: nil, output_seq: 1, statuses: [:]
        )
        let tab = DeckWindowSnapshot(window_id: "window:w", session_id: "session:w", label: "Claude", focused_block_id: block.block_id, blocks: [block])
        let session = DeckSessionSnapshot(session_id: "session:w", label: "Work", cwd: "/tmp", active_window_id: "window:w", revision: 1, windows: [tab])
        let idx = try XCTUnwrap(store.hosts.firstIndex { $0.config.isLocal })
        store.hosts[idx].isConnected = true
        store.hosts[idx].sessions = [session]
        store.hosts[idx].allSessions = [session]
        store.selectedHostID = DeckHostConfig.localMac.id
        store.selectedSessionID = "session:w"
        store.selectedWindowID = "window:w"
        store.isDarkMode = dark

        let size = NSSize(width: 1100, height: 480), palette: DeckPalette = dark ? .dark : .light
        let hosting = NSHostingView(rootView: AnyView(
            DeckRootView(store: store, palette: palette, onNewThread: { _, _, _ in }, onAddRemoteHost: {})
                .background(palette.canvasBg)
                .frame(width: size.width, height: size.height)
        ))
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30000, y: -30000), size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = hosting
        window.orderFrontRegardless()
        return Tab(store: store, key: try XCTUnwrap(store.activeThreadKey), window: window, hosting: hosting)
    }

    private func close(_ tab: Tab) {
        NSApp.setValue(false, forKey: "accessibilityEnhancedUserInterface")
        tab.window.orderOut(nil); tab.window.contentView = nil; tab.store.shutdownAllTransports()
    }

    private func show(_ tab: Tab, _ activity: Activity) {
        tab.store.serverActivityByKey[tab.key] = activity
        tab.store.threadActivityByKey[tab.key] = activity.deckState
        tab.store.workingSinceByThread[tab.key] = activity.since
        tab.store.activeTranscript = DeckStructuredTranscript(
            agent_name: "Claude Code", activity: .working, source: "track_a_claude", source_path: nil, approval: nil,
            turns: [DeckTranscriptTurn(id: "u1", kind: .user, text: "Start the watchers and tell me when they are up."),
                    DeckTranscriptTurn(id: "a1", kind: .assistant, text: "They are up and run on in the background.")],
            viewport_tail: ""
        )
        let end = Date().addingTimeInterval(0.6)
        while Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)); tab.hosting.layoutSubtreeIfNeeded() }
    }

    /// The texts at the end of the conversation (the strip), as accessibility has them.
    private func end(_ tab: Tab) throws -> [String] {
        func list(_ view: NSView) -> DeckConversationListView? {
            view as? DeckConversationListView ?? view.subviews.lazy.compactMap(list).first
        }
        let conversation = try XCTUnwrap(list(tab.hosting))
        var texts: [String] = []
        let deadline = Date().addingTimeInterval(5)
        while texts.isEmpty, Date() < deadline {
            _ = tab.hosting.accessibilityChildren()
            let row = conversation.document.subviews.lazy.compactMap { $0 as? DeckConversationListView.RowHost }
                .first { $0.rowID == "conversation-bottom" }
            texts = (row?.accessibilityChildren() ?? []).compactMap { element in
                // SwiftUI's elements answer the accessibility messages without declaring the protocol.
                let node = element as AnyObject
                guard (node.accessibilityRole?() ?? nil) == .staticText else { return nil }
                return node.perform(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue() as? String
            }
            if texts.isEmpty { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        }
        return texts
    }

    func testAnEndedTurnWithShellsRunningOnIsNotThinking() throws {
        let tab = try openTab(); defer { close(tab) }
        show(tab, activity(.turn, "alongside", answering: 95, shells: 2))
        XCTAssertEqual(try end(tab).first, "思考中", "the agent works, its shells beside it")

        show(tab, activity(.background_only, "turn_ended", shells: 2))
        XCTAssertEqual(try end(tab), ["Claude Code 本轮已结束，后台仍有 2 个 shell 在运行", "sleep 90", "shell", "sleep 90", "shell"],
                       "no 思考中 and no time")

        // One of them ends and wakes it: at work again, timed from then, not from when the tab went
        // to work ten minutes ago.
        show(tab, activity(.turn, "alongside", answering: 1, shells: 1))
        let woken = try end(tab)
        XCTAssertEqual(woken.first, "思考中")
        XCTAssertTrue(["1s", "2s", "3s"].contains(woken.dropFirst().first), "\(woken)")
        XCTAssertEqual(woken.dropFirst(2), ["后台 1 个 shell 运行中", "sleep 90", "shell"])
        show(tab, activity(.turn, nil, answering: 1))
        XCTAssertEqual(try end(tab).first, "思考中", "the last one ended")
    }

    func testAPromptSentWhileShellsRunOnIsThinkingAtOnce() throws {
        let tab = try openTab(); defer { close(tab) }
        show(tab, activity(.background_only, "turn_ended", shells: 1))
        XCTAssertNotEqual(try end(tab).first, "思考中")
        // The server still has the turn before; the agent is taking the prompt up.
        tab.store.notePendingPrompt("Stop them now.", threadKey: tab.key, transcript: tab.store.activeTranscript)
        show(tab, activity(.background_only, "turn_ended", shells: 1))
        let sent = try end(tab)
        XCTAssertEqual(sent.first, "思考中")
        XCTAssertTrue(["0s", "1s", "2s"].contains(sent.dropFirst().first), "not since the tab went to work: \(sent)")
    }

    func testWaitingForSubagentsIsSaidAsBefore() throws {
        let tab = try openTab(); defer { close(tab) }
        show(tab, activity(.background_only, "waiting_for_agents", agents: 1, shells: 1))
        let waiting = try end(tab)
        XCTAssertEqual(waiting.first, "等待 1 个后台 agent 完成（另有 1 个后台任务）")
        XCTAssertTrue(waiting.dropFirst().first?.hasPrefix("10m") == true, "\(waiting)")
    }

    /// With `FUGUE_DECK_RENDER_DIR` set, saves the window while the agent works beside its shells,
    /// once its turn is over, and woken again, light and dark. A visual check, skipped otherwise.
    func testRenderATurnThatLeavesShellsRunning() throws {
        guard let out = ProcessInfo.processInfo.environment["FUGUE_DECK_RENDER_DIR"] else { throw XCTSkip("FUGUE_DECK_RENDER_DIR not set") }
        for dark in [false, true] {
            let tab = try openTab(dark: dark); defer { close(tab) }
            for (name, state) in [("working", activity(.turn, "alongside", answering: 40, shells: 2)),
                                  ("ended", activity(.background_only, "turn_ended", shells: 2)),
                                  ("woken", activity(.turn, "alongside", answering: 1, shells: 1))] {
                show(tab, state)
                let rep = try XCTUnwrap(tab.hosting.bitmapImageRepForCachingDisplay(in: tab.hosting.bounds))
                tab.hosting.cacheDisplay(in: tab.hosting.bounds, to: rep)
                try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                    .write(to: URL(fileURLWithPath: out).appendingPathComponent("turn-\(name)-\(dark ? "dark" : "light").png"))
            }
        }
    }
}
