import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// A prompt sent with quotes (引用) reaches the agent as Markdown block quotes headed by who
/// wrote them (`formatDeckPromptWithQuotes`). Its bubble showed that string; it now shows the
/// quotes as the composer's cards again.
@MainActor
final class DeckSentQuoteTests: XCTestCase {
    private let here = DeckQuoteDestination(threadKey: "A", agentName: "Claude Code")
    private let claudeInA = DeckQuoteSource(threadKey: "A", threadTitle: "fix-login", agentName: "Claude Code")

    // MARK: Parsing

    func testASingleQuoteIsReadBackWithTheMessage() throws {
        let quote = DeckQuote(text: "第一段\n\n第二段", author: "Claude Code", isExcerpt: false, source: claudeInA)
        let sent = formatDeckPromptWithQuotes(text: "这里为什么要这样改？", quotes: [quote], destination: here)
        XCTAssertTrue(sent.hasPrefix("> Quoting Claude Code's reply:\n> 第一段\n>\n> 第二段\n\n"), sent)
        let parsed = try XCTUnwrap(DeckSentPrompt.parse(sent))
        XCTAssertEqual(parsed.text, "这里为什么要这样改？")
        XCTAssertEqual(parsed.quotes, [DeckSentQuote(text: "第一段\n\n第二段", author: "Claude Code", isExcerpt: false, origin: .sameConversation)])
        XCTAssertEqual(parsed.quotes[0].cardHeading, "引用 Claude Code 的消息")
    }

    /// Several quotes, by the user and by agents, from this conversation, from before an agent
    /// switch and from other threads: each comes back with what the composer's card said.
    func testSeveralQuotesFromDifferentPlacesKeepTheirHeadings() throws {
        var earlier = claudeInA
        earlier.isEarlierAgent = true
        let otherTitled = DeckQuoteSource(threadKey: "B", threadTitle: "部署脚本", agentName: "Codex")
        let otherUntitled = DeckQuoteSource(threadKey: "C", threadTitle: "", agentName: "")
        let quotes = [
            DeckQuote(text: "一段话", author: "Claude Code", isExcerpt: true, source: claudeInA),
            DeckQuote(text: "我之前说的", author: "你", isExcerpt: false, source: claudeInA),
            DeckQuote(text: "切换前的回答", author: "Claude Code", isExcerpt: false, source: earlier),
            DeckQuote(text: "另一个会话的回答", author: "Codex", isExcerpt: true, source: otherTitled),
            DeckQuote(text: "无名会话", author: "Gemini", isExcerpt: false, source: otherUntitled),
        ]
        let destination = DeckQuoteDestination(threadKey: "A", agentName: "Codex")
        let sent = formatDeckPromptWithQuotes(text: "对比一下", quotes: quotes, destination: destination)
        XCTAssertEqual(sent.components(separatedBy: "\n").filter { $0.hasPrefix("> Quoting ") }, [
            "> Quoting part of Claude Code's reply:",
            "> Quoting my earlier message:",
            "> Quoting Claude Code's reply (from this conversation with Claude Code, before the agent was switched):",
            "> Quoting part of Codex's reply (from another conversation “部署脚本” with Codex):",
            "> Quoting Gemini's reply (from another conversation):",
        ])
        let parsed = try XCTUnwrap(DeckSentPrompt.parse(sent))
        XCTAssertEqual(parsed.text, "对比一下")
        XCTAssertEqual(parsed.quotes.map(\.text), quotes.map(\.text))
        XCTAssertEqual(parsed.quotes.map(\.author), ["Claude Code", "你", "Claude Code", "Codex", "Gemini"])
        XCTAssertEqual(parsed.quotes.map(\.isExcerpt), [true, false, false, true, false])
        XCTAssertEqual(parsed.quotes.map(\.origin), [
            .sameConversation, .sameConversation, .earlierAgent("Claude Code"),
            .otherThread(title: "部署脚本", agentName: "Codex"), .otherThread(title: "", agentName: ""),
        ])
        // The bubble's card says what the composer's card said for the same quote.
        for (quote, back) in zip(quotes, parsed.quotes) {
            XCTAssertEqual(back.cardHeading, deckQuoteCardHeading(author: quote.author, isExcerpt: quote.isExcerpt,
                                                                  origin: DeckQuoteOrigin.of(quote, sentTo: destination)))
        }
        XCTAssertEqual(parsed.quotes.map(\.cardHeading), [
            "引用 Claude Code 的片段", "引用 你 的消息", "引用 Claude Code 的消息 · 切换前与 Claude Code 的对话",
            "引用 Codex 的片段 · 来自「部署脚本」", "引用 Gemini 的消息 · 来自另一个会话",
        ])
    }

    /// A quoted passage with block quotes, code fences, blank lines and a heading-like line of
    /// its own stays one quote, byte for byte; a passage cut at `DeckQuote.maxCharacters` keeps
    /// its "…".
    func testQuotedMarkdownStaysInsideItsQuote() throws {
        let passage = """
        结论如下：
        > 原文里的引用
        > > 嵌套的
        > 引用 Codex 的回复：

        ```swift
        let x = 1

        print(x)
        ```
            缩进的行
        """
        let long = String(repeating: "长", count: DeckQuote.maxCharacters + 10)
        let quotes = [
            DeckQuote(text: passage, author: "Claude Code", isExcerpt: false, source: claudeInA),
            DeckQuote(text: long, author: "Claude Code", isExcerpt: false, source: claudeInA),
        ]
        let sent = formatDeckPromptWithQuotes(text: "> 我自己的引用\n\n然后呢？", quotes: quotes, destination: here)
        let parsed = try XCTUnwrap(DeckSentPrompt.parse(sent))
        XCTAssertEqual(parsed.quotes.map(\.text), [passage, quotes[1].text])
        XCTAssertTrue(parsed.quotes[1].text.hasSuffix("\n…"))
        XCTAssertEqual(parsed.text, "> 我自己的引用\n\n然后呢？", "the user's own block quote is the message's")
    }

    /// Only Deck's own headings are read as quotes.
    func testAnOrdinaryBlockQuoteIsLeftAsText() {
        for text in [
            "> 这句话是什么意思？\n\n解释一下",
            "> 引用一下上面的：\n> 内容\n\n问题",
            "> 引用 Claude Code 的回答：\n> 内容\n\n问题",
            "引用 Claude Code 的回复：\n内容",
            "> 引用 Claude Code 的回复（出自火星）：\n> 内容\n\n问题",
            "> Quoting the docs:\n> 内容\n\n问题",
            "> Quoting Claude Code's answer:\n> 内容\n\n问题",
            "Quoting Claude Code's reply:\n内容",
            "> Quoting Claude Code's reply (from Mars):\n> 内容\n\n问题",
            "> Quoting Claude Code's reply:\n\n问题",
            "> Quoting Claude Code's reply:\n> 内容\n问题",
            // The heading, then no quoted line.
            "> 引用 Claude Code 的回复：\n\n问题",
            // Text right under the quote, without the blank line Deck puts there.
            "> 引用 Claude Code 的回复：\n> 内容\n问题",
            "普通的消息",
            "",
        ] {
            XCTAssertNil(DeckSentPrompt.parse(text), text)
        }
    }

    /// Conversations on disk keep the Chinese headings Deck wrote before 2026-12-19: each form is
    /// still read back with what the card said, and the quotes come back into the composer the
    /// same (`DeckPromptEditTests` takes them from `parse`). A prompt may mix both forms.
    func testChineseHeadingsFromBefore20261219AreStillReadBack() throws {
        let legacy = """
        > 引用 Claude Code 的回复中的一段：
        > 一段话
        >
        > 第二段

        > 引用我之前的消息：
        > 我之前说的

        > 引用 Claude Code 的回复（出自本会话切换 agent 之前与 Claude Code 的对话）：
        > 切换前的回答

        > 引用我之前的消息中的一段（出自本会话切换 agent 之前与 上一个 agent 的对话）：
        > 不知道是谁

        > 引用 Codex 的回复中的一段（出自另一个会话「部署脚本」中与 Codex 的对话）：
        > 另一个会话的回答

        > 引用 Gemini 的回复（出自另一个会话）：
        > 无名会话

        > Quoting Codex's reply (from this conversation with the previous agent, before the agent was switched):
        > 新的写法

        对比一下
        """
        let parsed = try XCTUnwrap(DeckSentPrompt.parse(legacy))
        XCTAssertEqual(parsed.text, "对比一下")
        XCTAssertEqual(parsed.quotes.map(\.text), ["一段话\n\n第二段", "我之前说的", "切换前的回答", "不知道是谁", "另一个会话的回答", "无名会话", "新的写法"])
        XCTAssertEqual(parsed.quotes.map(\.author), ["Claude Code", "你", "Claude Code", "你", "Codex", "Gemini", "Codex"])
        XCTAssertEqual(parsed.quotes.map(\.isExcerpt), [true, false, false, true, true, false, false])
        XCTAssertEqual(parsed.quotes.map(\.origin), [
            .sameConversation, .sameConversation, .earlierAgent("Claude Code"), .earlierAgent(""),
            .otherThread(title: "部署脚本", agentName: "Codex"), .otherThread(title: "", agentName: ""), .earlierAgent(""),
        ])
        // The card says the same, whichever language the heading was in.
        XCTAssertEqual(parsed.quotes.map(\.cardHeading), [
            "引用 Claude Code 的片段", "引用 你 的消息", "引用 Claude Code 的消息 · 切换前与 Claude Code 的对话",
            "引用 你 的片段 · 切换前与 上一个 agent 的对话", "引用 Codex 的片段 · 来自「部署脚本」", "引用 Gemini 的消息 · 来自另一个会话",
            "引用 Codex 的消息 · 切换前与 上一个 agent 的对话",
        ])
        XCTAssertEqual(try XCTUnwrap(DeckSentPrompt.parse("> 引用 Claude Code 的回复：\n> 内容")).quotes.map(\.text), ["内容"], "quotes alone")
    }

    /// Only quotes (the prompt was its images), line endings an agent changed, and the image
    /// placeholder Claude Code logs in front of a pasted image.
    func testQuotesAloneAndAgentRewrittenText() throws {
        let quote = DeckQuote(text: "图里这个按钮", author: "你", isExcerpt: true, source: claudeInA)
        let only = formatDeckPromptWithQuotes(text: "", quotes: [quote], destination: here)
        XCTAssertEqual(try XCTUnwrap(DeckSentPrompt.parse(only)).text, "")
        XCTAssertEqual(try XCTUnwrap(DeckSentPrompt.parse(only)).quotes.first?.text, "图里这个按钮")

        let sent = formatDeckPromptWithQuotes(text: "改成蓝色", quotes: [quote], destination: here)
        let crlf = "\n" + sent.replacingOccurrences(of: "\n", with: "\r\n") + "\r\n"
        XCTAssertEqual(try XCTUnwrap(DeckSentPrompt.parse(crlf)).text, "改成蓝色")

        let logged = "[Image #3] " + sent
        let shown = DeckTurnImages.displayText(logged, imageCount: 1)
        let parsed = try XCTUnwrap(DeckSentPrompt.parse(shown), shown)
        XCTAssertEqual(parsed.text, "改成蓝色")
    }

    // MARK: Waiting bubbles

    /// A prompt typed into a terminal tab shows as a waiting bubble with the same text: it is read
    /// back the same way, and still matched to its turn when the agent logs it.
    func testAWaitingQuotedPromptIsReadBackAndDelivered() throws {
        let quote = DeckQuote(text: "引用的段落", author: "Claude Code", isExcerpt: false, source: claudeInA)
        let sent = formatDeckPromptWithQuotes(text: "好的，照这个做", quotes: [quote], destination: here)
        let store = DeckStore(autoStart: false)
        let before = DeckStructuredTranscript(agent_name: "Claude Code", activity: .working, source: "track_a_claude", source_path: nil,
                                              approval: nil, turns: [DeckTranscriptTurn(id: "u0", kind: .user, text: "hi")], viewport_tail: "")
        store.notePendingPrompt(sent, threadKey: "t", transcript: before)
        let waiting = try XCTUnwrap(store.undeliveredPrompts(for: "t", in: before).first)
        XCTAssertEqual(DeckSentPrompt.parse(waiting.turn.text)?.text, "好的，照这个做")
        var after = before
        after.turns.append(DeckTranscriptTurn(id: "u1", kind: .user, text: sent))
        XCTAssertEqual(store.undeliveredPrompts(for: "t", in: after).map(\.text), [])
    }

    // MARK: Copying

    func testASelectionAcrossTheQuoteCopiesItAsABlockQuote() throws {
        guard #available(macOS 15.0, *) else { throw XCTSkip("selection needs macOS 15") }
        let selection = DeckMessageSelection()
        let quote = selection.entry(key: "m/prompt-quote-0", order: 0, messageID: "m", text: "第一行\n\n第二行", kind: .quote)
        let body = selection.entry(key: "m/prompt", order: 0, messageID: "m", text: "为什么？", kind: .prose)
        selection.frameChanged(quote, to: CGRect(x: 0, y: 0, width: 200, height: 40))
        selection.frameChanged(body, to: CGRect(x: 0, y: 48, width: 200, height: 20))
        selection.select(anchor: .init(key: quote.key, offset: 0), focus: .init(key: body.key, offset: body.length))
        XCTAssertEqual(selection.selectedText(), "> 第一行\n>\n> 第二行\n\n为什么？")
    }
}

/// With `FUGUE_DECK_RENDER_DIR` set, saves the composer with two quote cards over sent prompts
/// with quotes (short, long and collapsed, two of them, a waiting one, one expanded) and a
/// prompt with an ordinary block quote, light and dark. A visual check, skipped otherwise.
@MainActor
final class DeckSentQuoteRenderProbeTests: XCTestCase {
    func testRenderSentQuotesNextToTheComposersCards() throws {
        guard let dir = ProcessInfo.processInfo.environment["FUGUE_DECK_RENDER_DIR"] else { throw XCTSkip("FUGUE_DECK_RENDER_DIR not set") }
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        NSApplication.shared.setActivationPolicy(.accessory)
        let control = NSTemporaryDirectory() + "deck-sent-quote-probe-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: control, withIntermediateDirectories: true)
        let store = DeckStore(autoStart: false, localControlDirectory: control)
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
        let key = try XCTUnwrap(store.activeThreadKey)
        let here = DeckQuoteSource(threadKey: key, threadTitle: store.activeThreadTitle, agentName: "Claude Code")
        let destination = DeckQuoteDestination(threadKey: key, agentName: "Claude Code")

        let short = DeckQuote(text: "引用回复这个功能在输入框里很美观，但是到正文就回到了字符串展示", author: "Claude Code", isExcerpt: true, source: here)
        let long = DeckQuote(text: """
        根因：发送时 formatDeckPromptWithQuotes 把引用写成 Markdown 引用块，气泡直接显示了这段字符串。
        改动：DeckSentPrompt.parse 只认 Deck 自己写的标题行，把引用读回来画成卡片。
        > 原文里的一行引用
        ```swift
        let sent = DeckSentPrompt.parse(text)
        ```
        验证：解析测试、编辑恢复测试、渲染探针。
        """, author: "Claude Code", isExcerpt: false, source: here)
        let mine = DeckQuote(text: "先别动 server/crates", author: "你", isExcerpt: false, source: here)
        let other = DeckQuote(text: "部署脚本在 scripts/release.sh 里", author: "Codex", isExcerpt: true,
                              source: DeckQuoteSource(threadKey: "B", threadTitle: "部署脚本", agentName: "Codex"))
        let turns: [(DeckTranscriptTurn, Bool)] = [
            (DeckTranscriptTurn(id: "u1", kind: .user, text: formatDeckPromptWithQuotes(text: "我希望还是一个类似的美观展示方式", quotes: [short], destination: destination)), false),
            (DeckTranscriptTurn(id: "u2", kind: .user, text: formatDeckPromptWithQuotes(text: "好", quotes: [long], destination: destination)), false),
            (DeckTranscriptTurn(id: DeckPendingPrompt.queuedIDPrefix + "x", kind: .user,
                                text: formatDeckPromptWithQuotes(text: "两件事一起看一下，顺便确认部署脚本有没有改过", quotes: [mine, other], destination: destination)), false),
            (DeckTranscriptTurn(id: "u4", kind: .user, text: formatDeckPromptWithQuotes(text: "展开后的样子", quotes: [long], destination: destination)), true),
            (DeckTranscriptTurn(id: "u5", kind: .user, text: "> 这是我自己写的 Markdown 引用\n\n它不是 Deck 的引用，保持原样"), false),
        ]
        store.addQuote(short.text, author: "Claude Code", isExcerpt: true)
        store.addQuote(other.text, author: "Codex", isExcerpt: false)

        for dark in [false, true] {
            let palette: DeckPalette = dark ? .dark : .light
            let view = VStack(alignment: .trailing, spacing: 18) {
                ForEach(Array(turns.enumerated()), id: \.offset) { _, item in
                    if item.1, let sent = DeckSentPrompt.parse(item.0.text) {
                        // Expanded: the card alone, as the bubble draws it after 展开全部.
                        HStack {
                            Spacer(minLength: 72)
                            DeckSentQuoteCard(quote: sent.quotes[0], palette: palette, selectionKey: "probe", startsExpanded: true)
                                .padding(.horizontal, 14).padding(.vertical, 10)
                                .background(palette.userBubbleBg, in: RoundedRectangle(cornerRadius: 15))
                                .overlay(RoundedRectangle(cornerRadius: 15).stroke(palette.border, lineWidth: 1))
                        }
                    } else {
                        DeckTimelineTurnRow(turn: item.0, agentName: "Claude Code", isWorkingLastTurn: false, palette: palette,
                                            onQuote: { _ in })
                    }
                }
                Spacer(minLength: 0)
                DeckComposerView(store: store, palette: palette, focusRequestCount: 0)
            }
            try render(view.frame(width: 760).padding(20), size: NSSize(width: 800, height: 1180), dark: dark, palette: palette,
                       to: URL(fileURLWithPath: dir).appendingPathComponent(dark ? "sent-quote-dark.png" : "sent-quote-light.png"))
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
