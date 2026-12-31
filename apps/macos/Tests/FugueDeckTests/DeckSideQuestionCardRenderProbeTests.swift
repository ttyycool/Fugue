import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// With `FUGUE_DECK_RENDER_DIR` set, saves how a Claude Code side question (`/btw`) looks in
/// Deck: the card answered and still answering, and docked above the composer of a busy tab. A
/// visual check, skipped otherwise.
@MainActor
final class DeckSideQuestionCardRenderProbeTests: XCTestCase {
    func testRenderSideQuestionCard() throws {
        guard let dir = ProcessInfo.processInfo.environment["FUGUE_DECK_RENDER_DIR"] else { throw XCTSkip("FUGUE_DECK_RENDER_DIR not set") }
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        NSApplication.shared.setActivationPolicy(.accessory)

        var answered = DeckSideQuestion(question: DeckSideQuestionParsingTests.userQuestion)
        answered.update(from: DeckClaudeSidePanel.parse(vt: DeckSideQuestionScreens.panelLongQuestion).map { panel in
            var p = panel
            p.selectedQuestion = DeckSideQuestionParsingTests.userQuestion
            return p
        })
        XCTAssertEqual(answered.state, .answered)
        let asking = DeckSideQuestion(question: "这个页面能否接上通知栏？")
        var waiting = DeckSideQuestion(question: "这个改动在哪个文件里？")
        waiting.follow(nil, busy: true)
        var chat = DeckSideQuestion(question: "这个仓库是做什么的？")
        chat.take(DeckSideChat(question: chat.question, answer: "一个 **macOS 终端**：\n\n- 标签页和分屏\n- `fugue` 命令行\n\n入口在 `Sources/Fugue`。", count: 1, followed: false))

        var panel = DeckSideQuestion(question: "agy 的面板开着时呢？", agent: "Antigravity")
        panel.take(DeckServerSideQuestion(id: "b", question: panel.question, state: "answered", answer: "输入框照样能用。", markdown: false, partial: false, streaming: false, panel_open: true, followed: false))
        func told(_ exchanges: [(String, String)], waits: String? = nil) -> DeckSideQuestion {
            let all = exchanges.map { DeckServerSideQuestion.Exchange(question: $0.0, state: $0.1.isEmpty ? "asking" : "answered", answer: $0.1) }
            var item = DeckSideQuestion(question: all.last!.question, agent: "Claude Code")
            item.take(DeckServerSideQuestion(id: "c", question: all.last!.question, state: all.last!.state, answer: all.last!.answer, markdown: true, partial: false,
                                             streaming: all.last!.answer.isEmpty, panel_open: false, followed: false, chat: true, asks: true, waits: waits, exchanges: all))
            return item
        }
        let asksOn = told([("这个仓库是做什么的？", "一个 **macOS 终端**，入口在 `Sources/Fugue`。"), ("那网页端呢？", "")], waits: "turn")
        let longChat = told([
            ("这个仓库是做什么的？", (1...12).map { "- 第 \($0) 点说明" }.joined(separator: "\n")),
            ("展开讲讲第 3 点", "第 3 点说的是分屏：\n\n1. 左右分\n2. 上下分\n\n快捷键在设置里改。"),
        ])
        var none = DeckSideQuestion(question: "Codex 还没开始对话时呢？", agent: "Codex")
        none.state = .unanswered
        var long = DeckSideQuestion(question: String(repeating: "一个很长的顺便问，带着前面引用的一大段话。", count: 40))
        long.follow(nil, busy: true)

        let store = DeckStore(autoStart: false)
        var runtime = DeckHostRuntime(config: DeckHostConfig(id: "h", name: "Box", isLocal: false, url: "http://127.0.0.1:1", token: ""))
        runtime.allSessions = [DeckSessionSnapshot(
            session_id: "session:s", label: "s", cwd: "/tmp", active_window_id: "window:w", revision: 1,
            windows: [DeckWindowSnapshot(window_id: "window:w", session_id: "session:s", label: "w", focused_block_id: "block:b", blocks: [
                DeckBlockSnapshot(block_id: "block:b", window_id: "window:w", session_id: "session:s", title: "Claude Code", label: nil,
                                  program_name: "claude", cwd: "/tmp", cols: 80, rows: 24, pid: 1, foreground_group: 1, starting: false,
                                  exited: nil, output_seq: 0, statuses: [:]),
            ])]
        )]
        runtime.sessions = runtime.allSessions
        store.hosts.append(runtime)
        store.selectThread(hostID: "h", sessionID: "session:s", windowID: "window:w")
        store.activeTranscript = DeckStructuredTranscript(
            agent_name: "Claude Code", activity: .working, source: "track_a_claude", source_path: nil, approval: nil,
            turns: [DeckTranscriptTurn(id: "u1", kind: .user, text: "做一个小图表页面")], viewport_tail: ""
        )
        let key = try XCTUnwrap(store.activeThreadKey)
        store.threadActivityByKey[key] = .working
        store.sideQuestionsByThread[key] = [answered]
        XCTAssertNotNil(store.activeSideQuestion)

        for dark in [false, true] {
            let palette: DeckPalette = dark ? .dark : .light
            let cards = VStack(spacing: 16) {
                DeckSideQuestionCard(item: answered, palette: palette, onDismiss: {})
                DeckSideQuestionCard(item: asking, palette: palette, onDismiss: {})
                DeckSideQuestionCard(item: waiting, palette: palette, onDismiss: {})
                DeckSideQuestionCard(item: chat, palette: palette, onDismiss: {})
                DeckSideQuestionCard(item: panel, palette: palette, onDismiss: {})
                DeckSideQuestionCard(item: none, palette: palette, onDismiss: {})
                DeckSideQuestionCard(item: long, palette: palette, onDismiss: {})
            }
            let chats = VStack(spacing: 16) {
                DeckSideQuestionCard(item: told([("这个仓库是做什么的？", "一个 **macOS 终端**。")]), palette: palette, onDismiss: {})
                DeckSideQuestionCard(item: asksOn, palette: palette, draft: .constant("还有桌面端"), onDismiss: {})
                DeckSideQuestionCard(item: longChat, palette: palette, onDismiss: {})
            }
            try render(chats.frame(width: 760).padding(24), size: NSSize(width: 808, height: 860), dark: dark,
                       palette: palette, to: URL(fileURLWithPath: dir).appendingPathComponent(dark ? "btw-chat-dark.png" : "btw-chat-light.png"))
            try render(cards.frame(width: 760).padding(24), size: NSSize(width: 808, height: 1080), dark: dark,
                       palette: palette, to: URL(fileURLWithPath: dir).appendingPathComponent(dark ? "btw-card-dark.png" : "btw-card-light.png"))

            let docked = VStack(spacing: 0) {
                Spacer(minLength: 0)
                DeckComposerView(store: store, palette: palette, focusRequestCount: 0)
                    .frame(maxWidth: 820)
            }
            try render(docked, size: NSSize(width: 1000, height: 560), dark: dark,
                       palette: palette, to: URL(fileURLWithPath: dir).appendingPathComponent(dark ? "btw-docked-dark.png" : "btw-docked-light.png"))
        }
    }

    private func render<V: View>(_ view: V, size: NSSize, dark: Bool, palette: DeckPalette, to url: URL) throws {
        let root = view.frame(width: size.width, height: size.height).background(palette.canvasBg)
        let hosting = NSHostingView(rootView: root)
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30000, y: -30000), size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = hosting
        window.orderFrontRegardless()
        defer { window.orderOut(nil); window.contentView = nil }
        let d = Date().addingTimeInterval(0.8)
        while Date() < d { RunLoop.main.run(until: Date().addingTimeInterval(0.02)); hosting.layoutSubtreeIfNeeded() }
        let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: url)
    }
}
