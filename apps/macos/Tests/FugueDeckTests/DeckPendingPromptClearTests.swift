import Foundation
import XCTest
@testable import FugueDeck

/// A prompt sent from Deck to a terminal tab, then `/clear` typed in the terminal (live QA
/// 2026-12-07, item 2, Codex): the new conversation is empty. Before, the prompt's bubble ("deck
/// text codex") stayed over it, also after reselecting the tab, its answer gone with the old
/// conversation: Deck shows a sent prompt until the agent's log has it, and the new log never
/// would.
@MainActor
final class DeckPendingPromptClearTests: XCTestCase {

    private func codex(_ path: String, _ turns: [(String, String, String)], activity: String = "idle") -> [String: Any] {
        [
            "agent_name": "Codex", "activity": activity, "source": "track_a_codex", "source_path": path,
            "turns": turns.map { ["id": $0.0, "kind": $0.1, "text": $0.2] },
            "viewport_tail": "",
        ]
    }

    /// What the conversation shows: its turns, then the prompts still on their way.
    private func shown(_ store: DeckStore) -> [String] {
        guard let transcript = store.activeTranscript, let key = store.activeThreadKey else { return [] }
        return transcript.turns.map(\.text) + store.undeliveredPrompts(for: key, in: transcript).map(\.text)
    }

    private func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    /// A Codex tab on a remote host Deck reaches itself (the mock's server socket, as a socket
    /// path host): its log is read there (the mock's `block.transcript`).
    private func codexTab() async throws -> (MockLocalControlServer, DeckStore, String, String) {
        let server = try MockLocalControlServer()
        server.seedSession(
            id: "session:qa", label: "qa-main",
            windows: [.init(id: "window:qa-codex", label: "qa-codex", blockID: "block:qa-codex", programName: "codex", title: "Codex", cwd: "/home/x/qa", statusState: "idle")],
            captureText: "› \n\n  ? for shortcuts"
        )
        server.setForwardedReply("transcript", codex("/home/x/.codex/sessions/rollout-A.jsonl", [
            ("u1", "user", "draft from terminal codex"), ("a1", "assistant", "ok"),
        ]))
        let store = DeckStore(autoStart: false, localControlDirectory: server.dir + "/no-local-server")
        let host = await store.attachTestRemoteHost(name: "DevBox", url: server.serverSocketPath, token: "", kind: "unixSocket")
        return (server, store, DeckStore.threadKey(hostID: host, sessionID: "session:qa", windowID: "window:qa-codex"), host)
    }

    private func send(_ text: String, store: DeckStore, server: MockLocalControlServer) async {
        store.setDraftText(text, for: store.activeComposerKey)
        store.sendComposerMessage()
        let typed = await waitUntil(timeout: 5) {
            server.recordedOps.contains { $0["op"] as? String == "send" && ($0["text"] as? String)?.contains(text) == true }
        }
        XCTAssertTrue(typed, "the prompt was typed into the tab")
    }

    /// Sent, answered while the tab is shown, then `/clear`: an empty conversation.
    func testAPromptAnsweredBeforeClearIsGoneAfterIt() async throws {
        let (server, store, key, host) = try await codexTab()
        defer { server.stop(); store.shutdownAllTransports() }
        store.selectThread(hostID: host, sessionID: "session:qa", windowID: "window:qa-codex")
        await store.refreshActiveBlockDetails()
        XCTAssertEqual(store.activeThreadKey, key)

        await send("deck text codex", store: store, server: server)
        XCTAssertEqual(shown(store), ["draft from terminal codex", "ok", "deck text codex"], "shown as sent at once")

        server.setForwardedReply("transcript", codex("/home/x/.codex/sessions/rollout-A.jsonl", [
            ("u1", "user", "draft from terminal codex"), ("a1", "assistant", "ok"),
            ("u2", "user", "deck text codex"), ("a2", "assistant", "Got it."),
        ]))
        await store.refreshActiveBlockDetails()
        XCTAssertEqual(shown(store), ["draft from terminal codex", "ok", "deck text codex", "Got it."])

        // `/clear` in the terminal: Codex starts a thread it has not written yet.
        server.setForwardedReply("transcript", codex("", []))
        await store.refreshActiveBlockDetails()
        XCTAssertEqual(shown(store), [], "after /clear the conversation is empty")

        // Reselecting the tab shows it empty too.
        store.selectThread(hostID: host, sessionID: "session:qa", windowID: "window:qa-codex")
        await store.refreshActiveBlockDetails()
        XCTAssertEqual(shown(store), [])

        // The first prompt of the new conversation is written to a new log.
        server.setForwardedReply("transcript", codex("/home/x/.codex/sessions/rollout-B.jsonl", [("n1", "user", "next")]))
        await store.refreshActiveBlockDetails()
        XCTAssertEqual(shown(store), ["next"])
    }

    /// Sent, and `/clear` typed before Deck read the tab again (it was showing another tab):
    /// the prompt went with the old conversation, the new one is empty.
    func testAPromptSentBeforeClearIsNotShownOverTheNewConversation() async throws {
        let (server, store, key, host) = try await codexTab()
        defer { server.stop(); store.shutdownAllTransports() }
        store.selectThread(hostID: host, sessionID: "session:qa", windowID: "window:qa-codex")
        await store.refreshActiveBlockDetails()
        await send("deck text codex", store: store, server: server)
        XCTAssertEqual(store.undeliveredPrompts(for: key, in: store.activeTranscript).map(\.text), ["deck text codex"])

        server.setForwardedReply("transcript", codex("", []))
        await store.refreshActiveBlockDetails()
        XCTAssertEqual(shown(store), [], "after /clear the conversation is empty")
    }

    /// The bubble of a prompt still on its way stays while the conversation is read from the
    /// same log, or from the screen for a moment.
    func testAPromptOnItsWayStaysInTheSameConversation() {
        let store = DeckStore(autoStart: false)
        func read(_ source: String, _ path: String?, _ ids: [String]) -> DeckStructuredTranscript {
            DeckStructuredTranscript(agent_name: "Codex", activity: .working, source: source, source_path: path, approval: nil,
                                     turns: ids.map { DeckTranscriptTurn(id: $0, kind: .user, text: $0) }, viewport_tail: "")
        }
        let log = read("track_a_codex", "/r/A.jsonl", ["u1"])
        store.notePendingPrompt("waiting", threadKey: "t", transcript: log)
        XCTAssertEqual(store.undeliveredPrompts(for: "t", in: log).map(\.text), ["waiting"])
        XCTAssertEqual(store.undeliveredPrompts(for: "t", in: read("terminal", nil, ["u1"])).map(\.text), ["waiting"], "a screen read is no other log")
        XCTAssertEqual(store.undeliveredPrompts(for: "t", in: read("track_a_codex", "/r/B.jsonl", [])).map(\.text), [], "another log")

        // Sent into a conversation not written yet: delivered there, then gone for good.
        store.notePendingPrompt("first", threadKey: "n", transcript: read("track_a_codex", "", []))
        let written = read("track_a_codex", "/r/C.jsonl", ["first"])
        XCTAssertEqual(store.undeliveredPrompts(for: "n", in: written).map(\.text), [])
        store.pruneDeliveredPrompts(threadKey: "n", transcript: written)
        XCTAssertEqual(store.undeliveredPrompts(for: "n", in: read("track_a_codex", "", [])).map(\.text), [], "not back after /clear")
    }
}
