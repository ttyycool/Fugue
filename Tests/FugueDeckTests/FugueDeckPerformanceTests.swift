import AppKit
import SwiftUI
import Vision
import XCTest
@testable import FugueDeck

/// Measures what the Deck window costs on the main thread for the things people do all day:
/// a background refresh that changes nothing, typing, streamed output and switching tabs.
/// The window holds a long conversation and a full sidebar, as a real working day does.
///
/// The numbers are main-thread CPU time. Set `FUGUE_DECK_PERF_REPORT=<path>` to also write them
/// to a file, which is how the before/after comparison of an optimisation is taken.
@MainActor
final class FugueDeckPerformanceTests: XCTestCase {
    private static func mainThreadCPUNanos() -> UInt64 {
        clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
    }

    private func richTranscript(turnCount: Int, tag: String) -> DeckStructuredTranscript {
        var turns: [DeckTranscriptTurn] = []
        for idx in 0..<turnCount {
            if idx % 2 == 0 {
                turns.append(DeckTranscriptTurn(
                    id: "\(tag)-u-\(idx)",
                    kind: .user,
                    text: "第 \(idx) 轮：请检查 `DeckStore.refreshHostState` 的调用链，并说明为什么切换 tab 时会卡顿。"
                ))
                continue
            }
            let answer = """
            ## 结论 \(idx)

            切换时的开销主要来自 **整棵视图树重算**，其次是 `Markdown` 的重复解析。下面是这一轮的细节：

            - 第一点：`@Published` 属性每次赋值都会触发 `objectWillChange`，与值是否变化无关
            - 第二点：对话行拿到的是闭包，SwiftUI 无法判断它没有变化
            - 第三点：*代码高亮* 在 `body` 里执行，每次刷新都重新做一遍

            1. 先确认采样结果
            2. 再缓存解析产物
            3. 最后收窄订阅范围

            ```swift
            func refresh(turn index: Int) async throws -> [String] {
                let items = try await client.fetch(index) // round \(idx)
                return items.filter { !$0.isEmpty }.map { "\\($0)-\\(index)" }
            }
            ```

            | 场景 | 优化前 | 优化后 |
            | --- | --- | --- |
            | 空闲 | 30% | 1% |
            | 输入 | 40ms | 2ms |

            > 备注：这一轮的编号是 \(idx)，用于让每一行的内容都不相同。
            """
            let steps: [DeckTimelineStep] = [
                DeckTimelineStep(id: "\(tag)-s-\(idx)-1", kind: .thinking, text: "先看一下 store 的发布属性有哪些，再决定从哪里下手。round \(idx)"),
                DeckTimelineStep(
                    id: "\(tag)-s-\(idx)-2",
                    kind: .tool,
                    tool: DeckToolSummary(name: "Bash", detail: "rg -n \"@Published\" Sources/FugueDeck | head -\(idx)", output: "69: hosts\n70: selectedHostID", exitCode: 0, durationMs: 120)
                ),
                DeckTimelineStep(
                    id: "\(tag)-s-\(idx)-3",
                    kind: .tool,
                    tool: DeckToolSummary(name: "Read", detail: "Sources/FugueDeck/Core/DeckStore.swift:\(idx)")
                ),
                DeckTimelineStep(id: "\(tag)-s-\(idx)-4", kind: .text, text: answer)
            ]
            turns.append(DeckTranscriptTurn(id: "\(tag)-a-\(idx)", kind: .assistant, text: answer, steps: steps))
        }
        return DeckStructuredTranscript(
            agent_name: "Codex",
            activity: .idle,
            source: "app_server",
            source_path: nil,
            approval: nil,
            turns: turns,
            viewport_tail: ""
        )
    }

    /// Lists a Codex thread in the store, as its app-server would. A selected thread that no
    /// runtime lists is not an open conversation, and the centre shows the draft page instead.
    private func listAppServerThread(_ store: DeckStore, threadID: String) {
        guard let idx = store.appServerRuntimes.firstIndex(where: { $0.provider == .codex }) else { return }
        store.appServerRuntimes[idx].threads.append(
            DeckAppServerThreadSummary(provider: .codex, threadID: threadID, name: threadID, cwd: "/tmp")
        )
    }

    private func seedBusySidebar(_ store: DeckStore) {
        guard let localIdx = store.hosts.firstIndex(where: { $0.config.isLocal }) else { return }
        var sessions = store.hosts[localIdx].sessions
        for s in 0..<8 {
            let sid = "perf-s\(s)"
            var windows: [DeckWindowSnapshot] = []
            for w in 0..<5 {
                let wid = "perf-s\(s)-w\(w)"
                let prog = ["claude", "codex", "agy", "traex"][w % 4]
                let block = DeckBlockSnapshot(
                    block_id: "perf-b-\(s)-\(w)", window_id: wid, session_id: sid, title: "Task \(s)-\(w)", label: nil,
                    program_name: prog, cwd: "/Users/dev/repos/project-\(s)", cols: 120, rows: 36, pid: 5000, foreground_group: 5000,
                    starting: false, exited: nil, output_seq: 10,
                    statuses: [prog: DeckProgramStatus(id: prog, state: w == 0 ? 1 : 0, kind: 1, progress: 0, app: prog, message: "", title: "Task \(s)-\(w)", updated_at_ms: 0)]
                )
                windows.append(DeckWindowSnapshot(window_id: wid, session_id: sid, label: "tab-\(s)-\(w)", focused_block_id: block.block_id, blocks: [block]))
            }
            sessions.append(DeckSessionSnapshot(
                session_id: sid, label: "project-\(s)", cwd: "/Users/dev/repos/project-\(s)",
                active_window_id: windows.first?.window_id, revision: 1, windows: windows
            ))
        }
        store.hosts[localIdx].sessions = sessions
        store.hosts[localIdx].allSessions = sessions
        // A couple of tabs are busy, as on a normal working day.
        for s in 0..<2 {
            let key = DeckStore.threadKey(hostID: DeckHostConfig.localMac.id, sessionID: "perf-s\(s)", windowID: "perf-s\(s)-w0")
            store.threadActivityByKey[key] = .working
            store.workingSinceByThread[key] = Date()
        }
    }

    // MARK: - Behaviour the per-property observation must keep

    func testGitStatusChangeStillRecomputesParsedDiffs() {
        let store = DeckStore(autoStart: false)
        XCTAssertTrue(store.parsedDiffFiles.isEmpty)
        let diff = """
        diff --git a/Sources/App.swift b/Sources/App.swift
        index 1111111..2222222 100644
        --- a/Sources/App.swift
        +++ b/Sources/App.swift
        @@ -1,3 +1,4 @@
         import Foundation
        +import Observation
         let a = 1
        -let b = 2
        +let b = 3
        """
        store.activeGitStatus = DeckGitStatus(
            is_repo: true,
            branch: "main",
            files: [DeckGitFileChange(status: "M", path: "Sources/App.swift")],
            diff: diff
        )
        XCTAssertEqual(store.parsedDiffFiles.count, 1, "assigning the git status must still parse its diff")
        XCTAssertEqual(store.totalDiffStat, DeckDiffStat(additions: 2, deletions: 1))
        store.activeGitStatus = .empty
        XCTAssertTrue(store.parsedDiffFiles.isEmpty)
        XCTAssertEqual(store.totalDiffStat, .zero)
    }

    /// Parsed logs are reused while the file is unchanged; anything appended or rewritten must
    /// show up on the very next read.
    func testTranscriptLogChangesAreNeverServedFromTheParseCache() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("deck-parse-cache-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Claude Code log: append, then rewrite in place with the same byte count.
        let claude = dir.appendingPathComponent("session.jsonl")
        let first = #"{"type":"user","message":{"content":"first question"}}"# + "\n"
            + #"{"type":"assistant","message":{"content":[{"type":"text","text":"first answer"}]}}"# + "\n"
        try first.write(to: claude, atomically: true, encoding: .utf8)
        let initial = try XCTUnwrap(DeckLocalTrackAReader.parseClaudeTranscript(at: claude))
        XCTAssertEqual(initial.map(\.text), ["first question", "first answer"])
        XCTAssertEqual(DeckLocalTrackAReader.parseClaudeTranscript(at: claude), initial, "an unchanged file reads the same")

        let handle = try FileHandle(forWritingTo: claude)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((#"{"type":"user","message":{"content":"second question"}}"# + "\n").utf8))
        try handle.close()
        let appended = try XCTUnwrap(DeckLocalTrackAReader.parseClaudeTranscript(at: claude))
        XCTAssertEqual(appended.map(\.text), ["first question", "first answer", "second question"])

        let rewritten = first.replacingOccurrences(of: "first answer", with: "other answer")
        XCTAssertEqual(rewritten.utf8.count, first.utf8.count)
        try rewritten.write(to: claude, atomically: true, encoding: .utf8)
        let afterRewrite = try XCTUnwrap(DeckLocalTrackAReader.parseClaudeTranscript(at: claude))
        XCTAssertEqual(afterRewrite.map(\.text), ["first question", "other answer"])

        // Antigravity: the compact log is read until the full one appears next to it.
        let compact = dir.appendingPathComponent("transcript.jsonl")
        try (#"{"type":"USER_INPUT","content":"from compact log"}"# + "\n").write(to: compact, atomically: true, encoding: .utf8)
        XCTAssertEqual(DeckLocalTrackAReader.parseAntigravityTranscript(at: compact)?.map(\.text), ["from compact log"])
        let full = dir.appendingPathComponent("transcript_full.jsonl")
        try (#"{"type":"USER_INPUT","content":"from full log"}"# + "\n").write(to: full, atomically: true, encoding: .utf8)
        XCTAssertEqual(DeckLocalTrackAReader.parseAntigravityTranscript(at: compact)?.map(\.text), ["from full log"])
        try (#"{"type":"USER_INPUT","content":"from full log"}"# + "\n"
            + #"{"type":"PLANNER_RESPONSE","content":"full answer"}"# + "\n").write(to: full, atomically: true, encoding: .utf8)
        XCTAssertEqual(
            DeckLocalTrackAReader.parseAntigravityTranscript(at: full)?.map(\.text),
            ["from full log", "full answer"]
        )

        // Tool results are clipped to 2400 characters, short ones are kept whole.
        let clipped = dir.appendingPathComponent("clipped.jsonl")
        let long = String(repeating: "界a", count: 2500)
        try ("""
        {"type":"assistant","message":{"content":[{"type":"tool_use","id":"t-long","name":"Bash","input":{"command":"long"}},{"type":"tool_use","id":"t-short","name":"Bash","input":{"command":"short"}}]}}
        {"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t-long","content":"\(long)"}]}}
        {"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t-short","content":"exactly this"}]}}

        """).write(to: clipped, atomically: true, encoding: .utf8)
        let clippedTurns = try XCTUnwrap(DeckLocalTrackAReader.parseClaudeTranscript(at: clipped))
        let outputs = clippedTurns[0].steps.compactMap { $0.tool?.output }
        XCTAssertEqual(outputs.count, 2)
        XCTAssertEqual(outputs[0].count, 2401)
        XCTAssertTrue(outputs[0].hasSuffix("…"))
        XCTAssertEqual(String(outputs[0].dropLast()), String(long.prefix(2400)))
        XCTAssertEqual(outputs[1], "exactly this")

        // A file that disappears stops producing turns.
        try FileManager.default.removeItem(at: claude)
        XCTAssertNil(DeckLocalTrackAReader.parseClaudeTranscript(at: claude))
    }

    /// A log longer than the parser's 4 MB window is read from somewhere in its middle, and that
    /// start moves with every append. Turns and steps must keep their ids across such reads:
    /// the conversation view rebuilds every row whose id changes.
    func testTurnAndStepIdsSurviveTheTailWindowMoving() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("deck-stable-ids-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = dir.appendingPathComponent("session.jsonl")

        func userLine(_ text: String) -> String {
            #"{"type":"user","message":{"content":"\#(text)"}}"# + "\n"
        }
        func toolLine(_ n: Int, padding: Int) -> String {
            let pad = String(repeating: "x", count: padding)
            return #"{"type":"assistant","message":{"content":[{"type":"text","text":"note \#(n) \#(pad)"},{"type":"tool_use","id":"tool-\#(n)","name":"Bash","input":{"command":"echo \#(n)"}}]}}"# + "\n"
        }
        // About 5 MB: a user message, then one long assistant turn of varied line lengths.
        var content = userLine("opening question")
        var n = 0
        while content.utf8.count < 5 * 1024 * 1024 {
            content += toolLine(n, padding: 5000 + (n * 371) % 6000)
            n += 1
        }
        try content.write(to: log, atomically: true, encoding: .utf8)

        func idsByContent(_ turns: [DeckTranscriptTurn]) -> [String: String] {
            var out: [String: String] = [:]
            for turn in turns {
                for step in turn.steps {
                    let key = step.kind == .tool ? "tool:\(step.itemID ?? "")" : "\(step.kind.rawValue):\(step.text ?? "")"
                    out[key] = step.id
                }
            }
            return out
        }

        let first = try XCTUnwrap(DeckLocalTrackAReader.parseClaudeTranscript(at: log))
        XCTAssertEqual(first.count, 1, "the opening question is outside the window; only the long turn is left")
        XCTAssertEqual(first[0].kind, .assistant)
        XCTAssertGreaterThan(first[0].steps.count, 600)
        XCTAssertEqual(Set(first[0].steps.map(\.id)).count, first[0].steps.count, "step ids are unique")

        // Append a little: the window start moves past a few lines at the front.
        let handle = try FileHandle(forWritingTo: log)
        try handle.seekToEnd()
        var appended = ""
        for extra in 0..<7 { appended += toolLine(n + extra, padding: 300 + extra * 211) }
        try handle.write(contentsOf: Data(appended.utf8))
        try handle.close()

        let second = try XCTUnwrap(DeckLocalTrackAReader.parseClaudeTranscript(at: log))
        XCTAssertEqual(second.count, 1)
        XCTAssertEqual(second[0].id, first[0].id, "the turn cut by the window keeps its id")
        let before = idsByContent(first)
        let after = idsByContent(second)
        let shared = Set(before.keys).intersection(after.keys)
        XCTAssertGreaterThan(shared.count, 600)
        let changed = shared.filter { before[$0] != after[$0] }
        XCTAssertTrue(changed.isEmpty, "\(changed.count) of \(shared.count) steps changed id when the log grew")
        XCTAssertLessThan(before.count - shared.count, 40, "only the few oldest steps leave the window")
        XCTAssertEqual(after.count - shared.count, 14, "the appended lines add their steps")

        // A new user message starts a new turn with an id of its own; the long turn is unaffected.
        let handle2 = try FileHandle(forWritingTo: log)
        try handle2.seekToEnd()
        try handle2.write(contentsOf: Data((userLine("follow-up question") + toolLine(n + 100, padding: 50)).utf8))
        try handle2.close()
        let third = try XCTUnwrap(DeckLocalTrackAReader.parseClaudeTranscript(at: log))
        XCTAssertEqual(third.map(\.kind), [.assistant, .user, .assistant])
        XCTAssertEqual(third[0].id, first[0].id)
        XCTAssertEqual(Set(third.map(\.id)).count, 3)
        let fourthRead = try XCTUnwrap(DeckLocalTrackAReader.parseClaudeTranscript(at: log))
        XCTAssertEqual(fourthRead.map(\.id), third.map(\.id), "an unchanged log reads the same ids")

        // A short log is read whole and numbers from its own start.
        let short = dir.appendingPathComponent("short.jsonl")
        try (userLine("hello") + toolLine(1, padding: 5)).write(to: short, atomically: true, encoding: .utf8)
        let shortTurns = try XCTUnwrap(DeckLocalTrackAReader.parseClaudeTranscript(at: short))
        XCTAssertEqual(shortTurns.map(\.kind), [.user, .assistant])
        XCTAssertNotEqual(shortTurns[1].id, "claude-a-head")
        let shortHandle = try FileHandle(forWritingTo: short)
        try shortHandle.seekToEnd()
        try shortHandle.write(contentsOf: Data(toolLine(2, padding: 5).utf8))
        try shortHandle.close()
        let shortAgain = try XCTUnwrap(DeckLocalTrackAReader.parseClaudeTranscript(at: short))
        XCTAssertEqual(shortAgain.map(\.id), shortTurns.map(\.id))
        XCTAssertEqual(Array(shortAgain[1].steps.prefix(2)).map(\.id), shortTurns[1].steps.map(\.id))
    }

    /// The sidebar list is laid out like the terminal's (rows 32 pt apart and touching, session
    /// groups 6 pt apart, names and captions at the terminal's insets), groups collapse and open
    /// again, the sidebar hides and returns, and the conversation uses the whole centre column.
    /// Positions are read back from the rendered pixels.
    func testSidebarFollowsTheTerminalLayoutAndTheConversationFillsItsColumn() throws {
        NSApplication.shared.setActivationPolicy(.accessory)

        let store = DeckStore(autoStart: false)
        store.loadDemoShowcase()
        seedBusySidebar(store)
        store.inspectorVisible = false
        let key = DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: "fill-a")
        let longLine = (0..<60).map { "WIDE\($0)" }.joined(separator: " ")
        store.appServerTranscripts[key] = DeckStructuredTranscript(
            agent_name: "Codex", activity: .idle, source: "app_server", source_path: nil, approval: nil,
            turns: [
                DeckTranscriptTurn(id: "fill-1", kind: .user, text: "FILL question"),
                DeckTranscriptTurn(id: "fill-2", kind: .assistant, text: longLine)
            ],
            viewport_tail: ""
        )
        listAppServerThread(store, threadID: "fill-a")
        store.selectAppServerThread(provider: .codex, threadID: "fill-a")
        XCTAssertTrue(store.hasActiveThread, "the conversation shows, not the draft page")

        let size = NSSize(width: 1500, height: 940)
        let hosting = NSHostingView(
            rootView: DeckRootView(store: store, palette: .dark, onNewThread: { _, _, _ in }, onAddRemoteHost: {})
                .frame(width: size.width, height: size.height)
        )
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        window.layoutIfNeeded()
        defer { window.contentView = nil }

        func settle(_ seconds: TimeInterval = 0.8) {
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
                hosting.layoutSubtreeIfNeeded()
                hosting.displayIfNeeded()
            }
        }
        var shot = 0
        /// Every line of text the window shows, with its frame in points from the top-left corner.
        func visibleLines() -> [(text: String, frame: CGRect)] {
            guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { return [] }
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            if let dir = ProcessInfo.processInfo.environment["FUGUE_DECK_LAYOUT_SHOTS"],
               let png = rep.representation(using: .png, properties: [:]) {
                shot += 1
                try? png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("layout-\(shot).png"))
            }
            guard let image = rep.cgImage else { return [] }
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = false
            try? VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
            return (request.results ?? []).compactMap { observation in
                guard let text = observation.topCandidates(1).first?.string else { return nil }
                let box = observation.boundingBox
                return (text, CGRect(
                    x: box.minX * size.width, y: (1 - box.maxY) * size.height,
                    width: box.width * size.width, height: box.height * size.height
                ))
            }
        }
        func frame(of text: String, in lines: [(text: String, frame: CGRect)]) -> CGRect? {
            // OCR reads a zero as the letter o now and then ("project-o"): compare with both
            // sides folded the same way.
            func folded(_ s: String) -> String { s.replacingOccurrences(of: "o", with: "0").replacingOccurrences(of: "O", with: "0") }
            return lines.first(where: { folded($0.text).contains(folded(text)) })?.frame
        }
        settle(1.2)
        // A conversation just entered stays covered until it is in place (at the latest by the
        // reveal fallback, 0.8 s after it appears); a slow first layout pushes that past a fixed wait.
        var lines = visibleLines()
        let revealedBy = Date().addingTimeInterval(5)
        while !lines.contains(where: { $0.text.contains("WIDE") }), Date() < revealedBy {
            settle(0.2)
            lines = visibleLines()
        }

        // --- The list's geometry.
        let header0 = try XCTUnwrap(frame(of: "project-0", in: lines), "session header is not on screen")
        let row01 = try XCTUnwrap(frame(of: "tab-0-1", in: lines))
        let row02 = try XCTUnwrap(frame(of: "tab-0-2", in: lines))
        let row04 = try XCTUnwrap(frame(of: "tab-0-4", in: lines))
        let header1 = try XCTUnwrap(frame(of: "project-1", in: lines))
        let row10 = try XCTUnwrap(frame(of: "tab-1-0", in: lines))
        XCTAssertEqual(row02.midY - row01.midY, 32, accuracy: 1.5, "rows are 32 pt apart and touch")
        XCTAssertEqual(row10.midY - row04.midY, 32 + 6 + 26, accuracy: 2, "a 6 pt gap and a 26 pt header between groups")
        XCTAssertEqual(header0.minX, 22, accuracy: 2.5, "the session name starts 22 pt in")
        XCTAssertEqual(header1.minX, header0.minX, accuracy: 1)
        XCTAssertEqual(row01.minX, 9 + 11 + 20 + 7, accuracy: 2.5, "the caption follows a 20 pt icon, 9 + 11 pt in")
        XCTAssertEqual(row02.minX, row01.minX, accuracy: 2.5)
        // Close's slot is 5.75 pt in from the row's edge, and the row 9 pt in from the sidebar's:
        // a working row's dots are centred there.
        let dotsCentre = store.sidebarWidth - 9 - 5.75 - 11
        XCTAssertGreaterThan(dotsCentre - row01.maxX, 20, "the caption runs into Close's slot")

        // --- The conversation uses the centre column's width, not a 740 pt lane in its middle.
        let columnLeft = store.sidebarWidth + DeckResizableDivider.thickness
        let wide = lines.filter { $0.text.contains("WIDE") }
        let wideLeft = try XCTUnwrap(wide.map(\.frame.minX).min(), "the long paragraph is not on screen")
        let wideRight = try XCTUnwrap(wide.map(\.frame.maxX).max())
        XCTAssertLessThan(wideLeft - columnLeft, 60, "the paragraph starts at the column's leading edge")
        XCTAssertGreaterThan(wideRight, size.width - 120, "the paragraph runs to the column's trailing edge")
        XCTAssertGreaterThan(wideRight - wideLeft, 1000)

        /// The top of the ink of the session name drawn in `header`'s band, read from the pixels
        /// while an animation is in flight (OCR is too slow and too coarse for that).
        func drawnNameTop(_ header: CGRect) -> CGFloat? {
            let band = NSRect(x: 0, y: header.minY - 5, width: 150, height: header.height + 10)
            let flipped = hosting.isFlipped ? band : NSRect(x: band.minX, y: size.height - band.maxY, width: band.width, height: band.height)
            guard let rep = hosting.bitmapImageRepForCachingDisplay(in: flipped) else { return nil }
            hosting.cacheDisplay(in: flipped, to: rep)
            guard let data = rep.bitmapData else { return nil }
            let scale = CGFloat(rep.pixelsHigh) / band.height
            let bytesPerPixel = rep.bitsPerPixel / 8
            for y in 0..<rep.pixelsHigh {
                var ink = 0
                for x in Int(20 * scale)..<min(rep.pixelsWide, Int(120 * scale)) {
                    let p = data + y * rep.bytesPerRow + x * bytesPerPixel
                    if (Int(p[0]) + Int(p[1]) + Int(p[2])) / 3 > 80 { ink += 1 }
                }
                if ink > 2 { return band.minY + CGFloat(y) / scale }
            }
            return nil
        }
        /// Runs `change`, then follows the session name's drawn position for the whole animation.
        var framesSeen = 0
        func nameTops(of header: CGRect, during change: () -> Void) -> [CGFloat] {
            var tops: [CGFloat] = []
            // The rows under the header, to tell that the animation was caught in flight.
            let below = NSRect(x: 0, y: header.maxY, width: 240, height: 150)
            let belowFlipped = hosting.isFlipped ? below : NSRect(x: 0, y: size.height - below.maxY, width: below.width, height: below.height)
            var pictures = Set<Int>()
            defer { framesSeen = pictures.count }
            change()
            let deadline = Date().addingTimeInterval(0.8)
            while Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.008))
                hosting.layoutSubtreeIfNeeded()
                hosting.displayIfNeeded()
                if let top = drawnNameTop(header) { tops.append(top) }
                if let rep = hosting.bitmapImageRepForCachingDisplay(in: belowFlipped) {
                    hosting.cacheDisplay(in: belowFlipped, to: rep)
                    if let data = rep.bitmapData {
                        var hasher = Hasher()
                        hasher.combine(bytes: UnsafeRawBufferPointer(start: data, count: rep.bytesPerRow * rep.pixelsHigh))
                        pictures.insert(hasher.finalize())
                    }
                }
            }
            return tops
        }
        let nameTopAtRest = try XCTUnwrap(drawnNameTop(header0), "the session name is not drawn where it was read")

        // --- Collapsing a session takes its rows away and brings the next session up; opening it restores both.
        // The clicked session's own name stays exactly where it is throughout, as in the terminal.
        let whileCollapsing = nameTops(of: header0) {
            store.toggleSessionCollapsed(hostID: DeckHostConfig.localMac.id, sessionID: "perf-s0")
        }
        // Three different pictures are the start, the end and at least one frame in between.
        XCTAssertGreaterThanOrEqual(framesSeen, 3, "the collapse was not caught in flight")
        XCTAssertLessThanOrEqual((whileCollapsing.map { abs($0 - nameTopAtRest) }.max() ?? 99), 0.75,
            "the session name moved while its session collapsed: \(Set(whileCollapsing).sorted())")
        settle(0.2)
        let collapsed = visibleLines()
        XCTAssertNil(frame(of: "tab-0-1", in: collapsed), "a collapsed session still shows its rows")
        XCTAssertNotNil(frame(of: "project-0", in: collapsed))
        let header1Collapsed = try XCTUnwrap(frame(of: "project-1", in: collapsed))
        XCTAssertEqual(header1Collapsed.midY - header0.midY, 26 + 6, accuracy: 2, "the next session moves up under the collapsed header")

        let whileOpening = nameTops(of: header0) {
            store.toggleSessionCollapsed(hostID: DeckHostConfig.localMac.id, sessionID: "perf-s0")
        }
        XCTAssertGreaterThanOrEqual(framesSeen, 3, "the opening was not caught in flight")
        XCTAssertLessThanOrEqual((whileOpening.map { abs($0 - nameTopAtRest) }.max() ?? 99), 0.75,
            "the session name moved while its session opened: \(Set(whileOpening).sorted())")
        settle(0.2)
        let reopened = visibleLines()
        let row01Again = try XCTUnwrap(frame(of: "tab-0-1", in: reopened), "an opened session shows no rows")
        XCTAssertEqual(row01Again.midY, row01.midY, accuracy: 1.5)
        XCTAssertEqual(try XCTUnwrap(frame(of: "project-1", in: reopened)).midY, header1.midY, accuracy: 1.5)

        // A quick collapse-and-open leaves the rows on screen.
        store.toggleSessionCollapsed(hostID: DeckHostConfig.localMac.id, sessionID: "perf-s0")
        settle(0.05)
        store.toggleSessionCollapsed(hostID: DeckHostConfig.localMac.id, sessionID: "perf-s0")
        settle()
        XCTAssertNotNil(frame(of: "tab-0-1", in: visibleLines()), "rows are gone after a quick collapse and open")

        // --- Hiding the sidebar gives the conversation the whole window; showing it brings the list back.
        store.sidebarVisible = false
        settle()
        let hidden = visibleLines()
        XCTAssertNil(frame(of: "tab-0-1", in: hidden), "the hidden sidebar is still drawn")
        let hiddenWideLeft = try XCTUnwrap(hidden.filter { $0.text.contains("WIDE") }.map(\.frame.minX).min())
        XCTAssertLessThan(hiddenWideLeft, 60, "the conversation did not take the sidebar's room")

        store.sidebarVisible = true
        settle()
        let shown = visibleLines()
        XCTAssertEqual(try XCTUnwrap(frame(of: "tab-0-1", in: shown)).minX, row01.minX, accuracy: 1)
        XCTAssertEqual(try XCTUnwrap(shown.filter { $0.text.contains("WIDE") }.map(\.frame.minX).min()), wideLeft, accuracy: 1.5)
    }

    /// Selectable text costs an AppKit overlay view per `Text`, and a lazy stack hung updating them
    /// in every row it had built. Conversation text is selectable only where `deckTextSelectable`
    /// says so (the row under the pointer); elsewhere it carries no overlay.
    func testSelectionOverlaysOnlyWhereTextIsSelectable() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let markdown = "第一段 **加粗** 和 `代码`。\n\n- 列表一\n- 列表二\n\n```swift\nlet x = 1\n```\n\n| a | b |\n|---|---|\n| 1 | 2 |"
        func appKitTextViews(selectable: Bool?) -> Int {
            let base = DeckMarkdownView(markdown: markdown, palette: .light).frame(width: 520)
            let hosting: NSView = selectable.map {
                NSHostingView(rootView: AnyView(base.environment(\.deckTextSelectable, $0)))
            } ?? NSHostingView(rootView: AnyView(base))
            hosting.frame = NSRect(x: 0, y: 0, width: 520, height: 420)
            let window = NSWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = hosting
            defer { window.contentView = nil }
            for _ in 0..<10 {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                hosting.layoutSubtreeIfNeeded()
                hosting.displayIfNeeded()
            }
            var count = 0
            func walk(_ view: NSView) {
                if view is NSTextField || view is NSTextView { count += 1 }
                view.subviews.forEach(walk)
            }
            walk(hosting)
            return count
        }
        let elsewhere = appKitTextViews(selectable: nil)
        let underPointer = appKitTextViews(selectable: true)
        let otherRows = appKitTextViews(selectable: false)
        XCTAssertGreaterThan(elsewhere, 0, "markdown outside the conversation stays selectable")
        XCTAssertEqual(underPointer, elsewhere)
        XCTAssertEqual(otherRows, 0, "rows away from the pointer carry no selection overlays")
    }

    /// Every view now re-renders only for the store properties it reads. This drives the real
    /// window through the changes people see all day and checks each one reaches the screen.
    func testViewsStillFollowStoreChanges() throws {
        NSApplication.shared.setActivationPolicy(.accessory)

        let store = DeckStore(autoStart: false)
        store.loadDemoShowcase()
        seedBusySidebar(store)
        let keyA = DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: "follow-a")
        let keyB = DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: "follow-b")
        store.appServerTranscripts[keyA] = DeckStructuredTranscript(
            agent_name: "Codex", activity: .idle, source: "app_server", source_path: nil, approval: nil,
            turns: [
                DeckTranscriptTurn(id: "fa-1", kind: .user, text: "FOLLOW-A question"),
                DeckTranscriptTurn(id: "fa-2", kind: .assistant, text: "FOLLOW-A answer")
            ],
            viewport_tail: ""
        )
        store.appServerTranscripts[keyB] = DeckStructuredTranscript(
            agent_name: "Codex", activity: .idle, source: "app_server", source_path: nil, approval: nil,
            turns: [DeckTranscriptTurn(id: "fb-1", kind: .user, text: "FOLLOW-B question")],
            viewport_tail: ""
        )
        listAppServerThread(store, threadID: "follow-a")
        listAppServerThread(store, threadID: "follow-b")
        store.selectAppServerThread(provider: .codex, threadID: "follow-a")
        XCTAssertTrue(store.hasActiveThread, "the conversation shows, not the draft page")

        let size = NSSize(width: 1500, height: 940)
        let hosting = NSHostingView(
            rootView: DeckRootView(store: store, palette: .dark, onNewThread: { _, _, _ in }, onAddRemoteHost: {})
                .frame(width: size.width, height: size.height)
        )
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        window.layoutIfNeeded()
        defer { window.contentView = nil }

        func settle(_ seconds: TimeInterval = 0.5) {
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
                hosting.layoutSubtreeIfNeeded()
                hosting.displayIfNeeded()
            }
        }
        /// Everything the window currently shows as text, read back from its rendered pixels.
        /// (SwiftUI builds no accessibility tree in a test host, so the picture is the evidence.)
        func visibleText() -> String {
            guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { return "" }
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            guard let image = rep.cgImage else { return "" }
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = false
            try? VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
            return (request.results ?? [])
                .compactMap { $0.topCandidates(1).first?.string }
                .joined(separator: "\n")
        }
        /// The window's text once it shows `needle`, or after `timeout`. A conversation just
        /// entered stays covered until it is in place (at the latest by the reveal fallback, 0.8 s
        /// after it appears); a slow first layout pushes that past a fixed wait.
        func visibleText(showing needle: String, timeout: TimeInterval = 5) -> String {
            var text = visibleText()
            let deadline = Date().addingTimeInterval(timeout)
            while !text.contains(needle), Date() < deadline {
                settle(0.2)
                text = visibleText()
            }
            return text
        }
        settle(1.0)

        // The conversation shows the selected thread.
        XCTAssertTrue(visibleText(showing: "FOLLOW-A answer").contains("FOLLOW-A answer"), "selected conversation is not on screen")

        // Streamed output appears.
        var tr = try XCTUnwrap(store.activeTranscript)
        tr.turns[1].text += " plus STREAMED-TAIL"
        store.activeTranscript = tr
        settle()
        XCTAssertTrue(visibleText(showing: "STREAMED-TAIL").contains("STREAMED-TAIL"), "streamed text did not reach the conversation")

        // A new turn appears.
        tr.turns.append(DeckTranscriptTurn(id: "fa-3", kind: .user, text: "FOLLOW-A third turn"))
        store.activeTranscript = tr
        settle()
        XCTAssertTrue(visibleText(showing: "FOLLOW-A third turn").contains("FOLLOW-A third turn"), "a new turn did not reach the conversation")

        // Switching tabs replaces the conversation.
        store.selectAppServerThread(provider: .codex, threadID: "follow-b")
        settle(1.0)
        let afterSwitch = visibleText(showing: "FOLLOW-B question")
        XCTAssertTrue(afterSwitch.contains("FOLLOW-B question"), "the other conversation is not on screen after the switch")
        XCTAssertFalse(afterSwitch.contains("FOLLOW-A answer"), "the previous conversation is still on screen")

        // The sidebar follows a rename coming from a refresh.
        let localIdx = try XCTUnwrap(store.hosts.firstIndex(where: { $0.config.isLocal }))
        XCTAssertTrue(afterSwitch.contains("tab-0-1"), "expected sidebar row is not on screen:\n\(afterSwitch)")
        var sessions = store.hosts[localIdx].sessions
        let sIdx = try XCTUnwrap(sessions.firstIndex(where: { $0.session_id == "perf-s0" }))
        sessions[sIdx].windows[1].label = "RENAMED-TAB"
        store.hosts[localIdx].sessions = sessions
        store.hosts[localIdx].allSessions = sessions
        settle()
        let afterRename = visibleText()
        XCTAssertTrue(afterRename.contains("RENAMED-TAB"), "the sidebar did not pick up a renamed tab")
        XCTAssertFalse(afterRename.contains("tab-0-1"))

        // Another tab starting to work is reflected without touching its other values.
        XCTAssertTrue(afterRename.contains("tab-1-2"))

        // The sidebar filter narrows the list.
        store.searchText = "RENAMED"
        settle()
        let filtered = visibleText()
        XCTAssertTrue(filtered.contains("RENAMED-TAB"))
        XCTAssertFalse(filtered.contains("tab-1-2"), "the sidebar filter did not hide other tabs")
        store.searchText = ""
        settle()
        XCTAssertTrue(visibleText().contains("tab-1-2"))

        // Selecting a terminal tab switches the conversation area away from the app-server thread.
        store.selectThread(hostID: DeckHostConfig.localMac.id, sessionID: "perf-s0", windowID: "perf-s0-w1")
        settle()
        XCTAssertEqual(store.selectedWindowID, "perf-s0-w1")
        XCTAssertFalse(visibleText().contains("FOLLOW-B question"), "the conversation did not follow the sidebar selection")

        // A toast appears and the theme flag flips without trapping.
        store.showToast("TOAST-VISIBLE")
        settle(0.3)
        XCTAssertTrue(visibleText().contains("TOAST-VISIBLE"), "the toast did not appear")
    }

    /// Diagnostic: hosts the window on a real conversation log and reports how busy the main
    /// thread stays once nothing changes any more. `FUGUE_DECK_REPRO_LOG=<claude jsonl>`.
    func testIdleCostOnARealConversationLog() throws {
        guard let path = ProcessInfo.processInfo.environment["FUGUE_DECK_REPRO_LOG"], !path.isEmpty else {
            throw XCTSkip("set FUGUE_DECK_REPRO_LOG to a Claude Code session log")
        }
        NSApplication.shared.setActivationPolicy(.accessory)
        let turns = try XCTUnwrap(DeckLocalTrackAReader.parseClaudeTranscript(at: URL(fileURLWithPath: path)))
        print("REPRO turns=\(turns.count) steps=\(turns.map { $0.steps.count })")

        let store = DeckStore(autoStart: false)
        store.loadDemoShowcase()
        seedBusySidebar(store)
        let key = DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: "repro")
        let working = ProcessInfo.processInfo.environment["FUGUE_DECK_REPRO_IDLE"] == nil
        store.appServerTranscripts[key] = DeckStructuredTranscript(
            agent_name: "Claude Code", activity: working ? .working : .idle, source: "track_a_claude", source_path: nil,
            approval: nil, turns: turns, viewport_tail: ""
        )
        store.selectAppServerThread(provider: .codex, threadID: "repro")
        if working {
            store.threadActivityByKey[key] = .working
            store.workingSinceByThread[key] = Date()
        }

        let size = NSSize(width: 1828, height: 1085)
        let hosting = NSHostingView(
            rootView: DeckRootView(store: store, palette: .dark, onNewThread: { _, _, _ in }, onAddRemoteHost: {})
                .frame(width: size.width, height: size.height)
        )
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        window.layoutIfNeeded()
        defer { window.contentView = nil }

        func pump(_ seconds: TimeInterval) -> (cpuMs: Double, passes: Int) {
            let start = Self.mainThreadCPUNanos()
            let deadline = Date().addingTimeInterval(seconds)
            var passes = 0
            while Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.004))
                hosting.layoutSubtreeIfNeeded()
                hosting.displayIfNeeded()
                passes += 1
            }
            return (Double(Self.mainThreadCPUNanos() - start) / 1_000_000, passes)
        }
        if ProcessInfo.processInfo.environment["FUGUE_DECK_REPRO_ONSCREEN"] != nil {
            window.setFrameOrigin(NSPoint(x: 40, y: 40))
            window.orderFrontRegardless()
        }
        func report(_ label: String, seconds: TimeInterval = 2.0) {
            let wallStart = Date()
            let r = pump(seconds)
            let wall = Date().timeIntervalSince(wallStart)
            print(String(format: "REPRO %@: wall %.2fs cpu %.0fms passes %d (%.2f ms/pass)", label, wall, r.cpuMs, r.passes, r.cpuMs / Double(max(1, r.passes))))
        }
        report("static 0")
        report("static 1")
        // The turn keeps growing, as while an agent works: a new tool step every refresh.
        for i in 0..<8 {
            guard var tr = store.activeTranscript, !tr.turns.isEmpty else { break }
            let last = tr.turns.count - 1
            tr.turns[last].steps.append(DeckTimelineStep(
                id: "grow-\(i)", kind: .tool,
                tool: DeckToolSummary(name: "Bash", detail: "echo step \(i) && sleep 1", output: "step \(i)", exitCode: 0, durationMs: 10)
            ))
            if i % 3 == 2 {
                tr.turns[last].steps.append(DeckTimelineStep(id: "grow-text-\(i)", kind: .commentary, text: "正在处理第 \(i) 步，稍后给出结果。"))
            }
            store.activeTranscript = tr
            store.appServerTranscripts[key] = tr
            report("grow \(i)", seconds: 0.8)
        }
        report("after growth 0")
        report("after growth 1")
    }

    /// Diagnostic: drives the real store against the running terminal, selects the tab named by
    /// `FUGUE_DECK_REPRO_TAB`, shows the window and reports main-thread CPU once per second.
    func testLiveTabIdleCost() async throws {
        guard let tabLabel = ProcessInfo.processInfo.environment["FUGUE_DECK_REPRO_TAB"], !tabLabel.isEmpty else {
            throw XCTSkip("set FUGUE_DECK_REPRO_TAB to a terminal tab label")
        }
        NSApplication.shared.setActivationPolicy(.accessory)
        let store = DeckStore(autoStart: true)
        defer { store.shutdownAllTransports() }

        var target: (host: String, session: String, window: String)?
        for _ in 0..<60 {
            for host in store.hosts {
                for sess in host.sessions {
                    for win in sess.windows where win.displayLabel == tabLabel {
                        target = (host.id, sess.session_id, win.window_id)
                    }
                }
            }
            if target != nil { break }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        let found = try XCTUnwrap(target, "tab \(tabLabel) not found")
        // Optionally start on another tab and switch over once the window is up, as a person does.
        let startLabel = ProcessInfo.processInfo.environment["FUGUE_DECK_REPRO_START_TAB"] ?? ""
        var startTarget: (host: String, session: String, window: String)?
        for host in store.hosts {
            for sess in host.sessions {
                for win in sess.windows where !startLabel.isEmpty && win.displayLabel == startLabel {
                    startTarget = (host.id, sess.session_id, win.window_id)
                }
            }
        }
        if let startTarget {
            store.selectThread(hostID: startTarget.host, sessionID: startTarget.session, windowID: startTarget.window)
        } else {
            store.selectThread(hostID: found.host, sessionID: found.session, windowID: found.window)
        }

        let size = NSSize(width: 1828, height: 1085)
        let hosting = NSHostingView(
            rootView: DeckRootView(store: store, palette: .dark, onNewThread: { _, _, _ in }, onAddRemoteHost: {})
                .frame(width: size.width, height: size.height)
        )
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        window.layoutIfNeeded()
        window.setFrameOrigin(NSPoint(x: 40, y: 40))
        if ProcessInfo.processInfo.environment["FUGUE_DECK_REPRO_OFFSCREEN"] == nil {
            window.orderFrontRegardless()
        }
        defer { window.orderOut(nil); window.contentView = nil }

        let seconds = Int(ProcessInfo.processInfo.environment["FUGUE_DECK_REPRO_SECONDS"] ?? "") ?? 20
        for second in 0..<seconds {
            if second == 6, startTarget != nil {
                print("LIVE switching to \(tabLabel)")
                store.selectThread(hostID: found.host, sessionID: found.session, windowID: found.window)
            }
            let cpuStart = Self.mainThreadCPUNanos()
            let wallStart = Date()
            // Sleeping lets the main actor run exactly as it does in the app: nothing here forces layout.
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            let cpu = Double(Self.mainThreadCPUNanos() - cpuStart) / 1_000_000
            let wall = Date().timeIntervalSince(wallStart)
            let turns = store.activeTranscript?.turns.count ?? -1
            let steps = store.activeTranscript?.turns.last?.steps.count ?? -1
            print(String(format: "LIVE t=%02d wall %.2fs main-cpu %.0fms turns %d lastSteps %d", second, wall, cpu, turns, steps))
        }
    }

    /// Stress: a working conversation whose single long turn keeps gaining steps while the window
    /// follows the bottom. A watchdog thread samples the process and exits if the main thread
    /// stops coming back to the run loop.
    func testLongWorkingTurnNeverHangsTheWindow() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let env = ProcessInfo.processInfo.environment
        let rounds = Int(env["FUGUE_DECK_STRESS_ROUNDS"] ?? "") ?? 120

        let store = DeckStore(autoStart: false)
        store.loadDemoShowcase()
        seedBusySidebar(store)
        let key = DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: "stress-long")
        var steps: [DeckTimelineStep] = []
        for i in 0..<170 {
            if i % 5 == 0 {
                steps.append(DeckTimelineStep(id: "st-c-\(i)", kind: .commentary, text: "第 \(i) 步：先看 `DeckStore` 的刷新路径，再决定怎么改。"))
            }
            steps.append(DeckTimelineStep(
                id: "st-t-\(i)", kind: .tool,
                tool: DeckToolSummary(name: i % 3 == 0 ? "Read" : "Bash", detail: "swift build --product App 2>&1 | head -\(i)",
                                      output: String(repeating: "output line \(i)\n", count: 8), exitCode: 0, durationMs: 100 + i)
            ))
        }
        store.appServerTranscripts[key] = DeckStructuredTranscript(
            agent_name: "Claude Code", activity: .working, source: "track_a_claude", source_path: nil, approval: nil,
            turns: [
                DeckTranscriptTurn(id: "st-u", kind: .user, text: "把性能优化一下"),
                DeckTranscriptTurn(id: "st-a", kind: .assistant, text: "", steps: steps)
            ],
            viewport_tail: ""
        )
        store.selectAppServerThread(provider: .codex, threadID: "stress-long")
        store.threadActivityByKey[key] = .working
        store.workingSinceByThread[key] = Date()

        let size = NSSize(width: 1828, height: 1085)
        let hosting = NSHostingView(
            rootView: DeckRootView(store: store, palette: .dark, onNewThread: { _, _, _ in }, onAddRemoteHost: {})
                .frame(width: size.width, height: size.height)
        )
        hosting.frame = NSRect(origin: .zero, size: size)
        // With the screen locked every window is occluded and SwiftUI runs no animations, which
        // hides the hang. `FUGUE_DECK_STRESS_CLAIM_VISIBLE` makes the window report itself visible.
        let claimVisible = env["FUGUE_DECK_STRESS_CLAIM_VISIBLE"] != nil
        let window: NSWindow = claimVisible
            ? AlwaysVisibleWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
            : NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        window.layoutIfNeeded()
        window.setFrameOrigin(NSPoint(x: 40, y: 40))
        window.orderFrontRegardless()
        if claimVisible {
            NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        }
        FileHandle.standardError.write(Data("STRESS window occlusion visible: \(window.occlusionState.contains(.visible))\n".utf8))
        defer { window.orderOut(nil); window.contentView = nil }

        // Watchdog: the main thread must keep returning from the run loop.
        let heartbeat = HeartbeatBox()
        let samplePath = env["FUGUE_DECK_STRESS_SAMPLE"] ?? (NSTemporaryDirectory() + "deck-stress-hang-sample.txt")
        let watchdog = Thread {
            var stallStart: Date?
            var sampled = false
            func say(_ text: String) { FileHandle.standardError.write(Data((text + "\n").utf8)) }
            while !heartbeat.finished {
                Thread.sleep(forTimeInterval: 0.25)
                let stale = Date().timeIntervalSince(heartbeat.last)
                if stale > 0.7 {
                    if stallStart == nil {
                        stallStart = heartbeat.last
                        say("STRESS STALL began in round \(heartbeat.round)")
                    }
                    if !sampled {
                        sampled = true
                        let p = Process()
                        p.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
                        p.arguments = ["\(ProcessInfo.processInfo.processIdentifier)", "4", "-file", samplePath]
                        try? p.run()
                        p.waitUntilExit()
                    }
                    if stale > 45 {
                        say("STRESS HANG: main thread gone for \(Int(stale)) s in round \(heartbeat.round)")
                        exit(86)
                    }
                } else if let began = stallStart {
                    say(String(format: "STRESS STALL ended after %.1f s (round %d)", Date().timeIntervalSince(began), heartbeat.round))
                    stallStart = nil
                    sampled = false
                }
            }
        }
        watchdog.start()
        defer { heartbeat.finished = true }

        func spin(_ seconds: TimeInterval) {
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
                heartbeat.beat()
            }
        }
        // `FUGUE_DECK_STRESS_HOVER=x,y` (points from the window's top-left): the pointer rests
        // inside the window, as it did both times the real app hung. The window is moved under
        // the real pointer and told about it, because hover tracking asks where the pointer is.
        var hoverPoint: NSPoint?
        if let raw = env["FUGUE_DECK_STRESS_HOVER"] {
            let parts = raw.split(separator: ",").compactMap { Double($0) }
            if parts.count == 2 {
                let mouse = NSEvent.mouseLocation
                window.setFrameOrigin(NSPoint(x: mouse.x - parts[0], y: mouse.y - (size.height - parts[1])))
                window.acceptsMouseMovedEvents = true
                hoverPoint = NSPoint(x: parts[0], y: size.height - parts[1])
            }
        }
        func nudgePointer(_ round: Int) {
            guard let base = hoverPoint else { return }
            let location = NSPoint(x: base.x + CGFloat(round % 2), y: base.y)
            let stamp = ProcessInfo.processInfo.systemUptime
            if round == 0, let entered = NSEvent.enterExitEvent(
                with: .mouseEntered, location: location, modifierFlags: [], timestamp: stamp,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil
            ) {
                hosting.mouseEntered(with: entered)
            }
            if let moved = NSEvent.mouseEvent(
                with: .mouseMoved, location: location, modifierFlags: [], timestamp: stamp,
                windowNumber: window.windowNumber, context: nil, eventNumber: round, clickCount: 0, pressure: 0
            ) {
                window.sendEvent(moved)
            }
        }
        spin(2.0)
        nudgePointer(0)
        spin(0.3)

        for round in 0..<rounds {
            heartbeat.round = round
            guard var tr = store.activeTranscript, tr.turns.count == 2 else { break }
            switch round % 4 {
            case 0, 1:
                tr.turns[1].steps.append(DeckTimelineStep(
                    id: "st-new-\(round)", kind: .tool,
                    tool: DeckToolSummary(name: "Bash", detail: "echo round \(round)", output: "round \(round)\n", exitCode: 0, durationMs: 20)
                ))
            case 2:
                tr.turns[1].steps.append(DeckTimelineStep(id: "st-nc-\(round)", kind: .commentary, text: "第 \(round) 轮：继续。**加粗** 和 `代码`。"))
            default:
                // The last tool's output grows, as while a command is still printing.
                if let idx = tr.turns[1].steps.lastIndex(where: { $0.kind == .tool }) {
                    let grown = (tr.turns[1].steps[idx].tool?.output ?? "") + "more output \(round)\n"
                    tr.turns[1].steps[idx].tool?.output = grown
                }
            }
            if env["FUGUE_DECK_STRESS_REID"] != nil {
                // What a log longer than the parser's tail window did before the fix: every refresh
                // renumbered the turns and steps, so every row came back under a new identity.
                tr.turns[1].id = "st-a-\(round)"
                for idx in tr.turns[1].steps.indices {
                    let base = tr.turns[1].steps[idx].id.split(separator: "#").first.map(String.init) ?? ""
                    tr.turns[1].steps[idx].id = "\(base)#\(round)"
                }
                if round % 3 == 0 {
                    tr.turns[0].id = "st-u-\(round)"
                }
            }
            store.activeTranscript = tr
            store.appServerTranscripts[key] = tr
            if round % 7 == 3 { nudgePointer(round) }
            if env["FUGUE_DECK_STRESS_FLIP"] != nil {
                // Two sources can disagree about a tab's activity from one refresh to the next, which
                // puts the working indicators (sidebar dots, working strip) in and out of the lists.
                store.threadActivityByKey[key] = round % 2 == 0 ? .idle : .working
                let other = DeckStore.threadKey(hostID: DeckHostConfig.localMac.id, sessionID: "perf-s0", windowID: "perf-s0-w0")
                store.threadActivityByKey[other] = round % 3 == 0 ? .idle : .working
            }
            // Uneven pacing, including bursts that land while the previous placement still settles.
            let roundCPUStart = Self.mainThreadCPUNanos()
            let roundWallStart = Date()
            spin([0.03, 0.12, 0.3, 0.07, 0.5][round % 5])
            let roundCPU = Double(Self.mainThreadCPUNanos() - roundCPUStart) / 1_000_000
            if roundCPU > 400 || env["FUGUE_DECK_STRESS_VERBOSE"] != nil {
                FileHandle.standardError.write(Data(String(
                    format: "STRESS slow round %d: main cpu %.0f ms, wall %.2f s\n",
                    round, roundCPU, Date().timeIntervalSince(roundWallStart)
                ).utf8))
            }
        }
        spin(1.5)
        XCTAssertEqual(store.activeTranscript?.turns.count, 2)
    }

    /// Diagnostic: replays a real Claude Code log record by record, from the last line containing
    /// `FUGUE_DECK_REPLAY_FROM` to the end of that turn, into a visible window that follows the
    /// bottom, the way the app sees the file grow. The tab stays working until the turn's closing
    /// `system` record. A watchdog samples the process and exits with 86 if the main thread stops
    /// coming back to the run loop for `FUGUE_DECK_REPLAY_HANG_SECONDS` (default 20).
    func testReplayOfARealTurnNeverHangsTheWindow() throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["FUGUE_DECK_REPLAY_LOG"], !path.isEmpty,
              let marker = env["FUGUE_DECK_REPLAY_FROM"], !marker.isEmpty else {
            throw XCTSkip("set FUGUE_DECK_REPLAY_LOG and FUGUE_DECK_REPLAY_FROM")
        }
        NSApplication.shared.setActivationPolicy(.accessory)
        let all = try String(contentsOfFile: path, encoding: .utf8).components(separatedBy: "\n")
        let start = try XCTUnwrap(all.lastIndex { $0.contains(marker) && $0.contains("\"type\":\"user\"") })
        var end = all.count - 1
        for i in (start + 1)..<all.count where all[i].contains("\"type\":\"system\"") && all[i].contains("turn_duration") {
            end = i
            break
        }
        // The file the app reads: up to 6 MB of history before the turn, then the turn line by line.
        var prefixBytes = 0
        var prefixStart = start
        while prefixStart > 0 && prefixBytes < 6 * 1024 * 1024 {
            prefixStart -= 1
            prefixBytes += all[prefixStart].utf8.count + 1
        }
        let logURL = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("deck-replay-\(UUID().uuidString).jsonl")
        try (all[prefixStart..<start].joined(separator: "\n") + "\n").write(to: logURL, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: logURL) }

        let store = DeckStore(autoStart: false)
        store.loadDemoShowcase()
        seedBusySidebar(store)
        let key = DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: "replay")
        func publish(activity: DeckActivityState) {
            let turns = DeckLocalTrackAReader.parseClaudeTranscript(at: logURL) ?? []
            let tr = DeckStructuredTranscript(
                agent_name: "Claude Code", activity: activity, source: "track_a_claude", source_path: logURL.path,
                approval: nil, turns: turns, viewport_tail: ""
            )
            if store.appServerTranscripts[key] != tr { store.appServerTranscripts[key] = tr }
            if store.activeTranscript != tr, store.activeThreadKey == key { store.activeTranscript = tr }
            if store.threadActivityByKey[key] != activity { store.threadActivityByKey[key] = activity }
        }
        publish(activity: .idle)
        store.selectAppServerThread(provider: .codex, threadID: "replay")

        let width = Double(env["FUGUE_DECK_REPLAY_WIDTH"] ?? "") ?? 1850
        let height = Double(env["FUGUE_DECK_REPLAY_HEIGHT"] ?? "") ?? 1105
        let size = NSSize(width: width, height: height)
        let hosting = NSHostingView(
            rootView: DeckRootView(store: store, palette: .light, onNewThread: { _, _, _ in }, onAddRemoteHost: {})
                .frame(width: size.width, height: size.height)
        )
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = AlwaysVisibleWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = hosting
        window.layoutIfNeeded()
        window.setFrameOrigin(NSPoint(x: 40, y: 40))
        window.orderFrontRegardless()
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        defer { window.orderOut(nil); window.contentView = nil }

        let heartbeat = HeartbeatBox()
        let hangSeconds = Double(env["FUGUE_DECK_REPLAY_HANG_SECONDS"] ?? "") ?? 20
        let samplePath = env["FUGUE_DECK_REPLAY_SAMPLE"] ?? (NSTemporaryDirectory() + "deck-replay-hang-sample.txt")
        let watchdog = Thread {
            var sampled = false
            func say(_ text: String) { FileHandle.standardError.write(Data((text + "\n").utf8)) }
            while !heartbeat.finished {
                Thread.sleep(forTimeInterval: 0.25)
                let stale = Date().timeIntervalSince(heartbeat.last)
                if stale > 2, !sampled {
                    sampled = true
                    say("REPLAY STALL in step \(heartbeat.round)")
                    let p = Process()
                    p.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
                    p.arguments = ["\(ProcessInfo.processInfo.processIdentifier)", "3", "-file", samplePath]
                    try? p.run()
                    p.waitUntilExit()
                }
                if stale > hangSeconds {
                    say("REPLAY HANG: main thread gone for \(Int(stale)) s in step \(heartbeat.round)")
                    exit(86)
                }
                if stale < 0.5 { sampled = false }
            }
        }
        watchdog.start()
        defer { heartbeat.finished = true }

        func spin(_ seconds: TimeInterval) {
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
                heartbeat.beat()
            }
        }
        spin(2.0)
        let pace = Double(env["FUGUE_DECK_REPLAY_PACE"] ?? "") ?? 0.6
        let handle = try FileHandle(forWritingTo: logURL)
        defer { try? handle.close() }
        var stepIndex = 0
        for i in start...end {
            heartbeat.round = stepIndex
            handle.seekToEndOfFile()
            handle.write(Data((all[i] + "\n").utf8))
            let closing = i == end
            let before = store.activeTranscript
            publish(activity: closing ? .idle : .working)
            if i == start { store.workingSinceByThread[key] = Date() }
            guard store.activeTranscript != before else { continue }
            let tr = store.activeTranscript
            FileHandle.standardError.write(Data(String(
                format: "REPLAY step %d line %d: turns %d lastSteps %d lastText %d %@\n",
                stepIndex, i, tr?.turns.count ?? 0, tr?.turns.last?.steps.count ?? 0,
                tr?.turns.last?.text.count ?? 0, closing ? "(idle)" : ""
            ).utf8))
            stepIndex += 1
            spin(pace)
        }
        spin(4.0)
        FileHandle.standardError.write(Data("REPLAY finished \(stepIndex) steps without a hang\n".utf8))
    }

    /// Diagnostic: a real conversation log (`FUGUE_DECK_REPRO_LOG`) in a visible window, scrolled
    /// by jumps and by wheel-sized steps the way a restored bookmark and a person move it, with a
    /// watchdog that samples and exits with 86 when the main thread stops returning to the run loop.
    func testScrollingARealConversationNeverHangsTheWindow() throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["FUGUE_DECK_REPRO_LOG"], !path.isEmpty else {
            throw XCTSkip("set FUGUE_DECK_REPRO_LOG to a Claude Code session log")
        }
        NSApplication.shared.setActivationPolicy(.accessory)
        let turns = try XCTUnwrap(DeckLocalTrackAReader.parseClaudeTranscript(at: URL(fileURLWithPath: path)))
        let store = DeckStore(autoStart: false)
        store.loadDemoShowcase()
        seedBusySidebar(store)
        let key = DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: "scroll-repro")
        store.appServerTranscripts[key] = DeckStructuredTranscript(
            agent_name: "Claude Code", activity: .idle, source: "track_a_claude", source_path: nil,
            approval: nil, turns: turns, viewport_tail: ""
        )
        // With `FUGUE_DECK_REPRO_LOG2` the test also switches between two conversations, so each
        // visit restores the position saved on the previous one.
        var threadIDs = ["scroll-repro"]
        if let second = env["FUGUE_DECK_REPRO_LOG2"], !second.isEmpty,
           let turns2 = DeckLocalTrackAReader.parseClaudeTranscript(at: URL(fileURLWithPath: second)) {
            let key2 = DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: "scroll-repro-2")
            store.appServerTranscripts[key2] = DeckStructuredTranscript(
                agent_name: "Claude Code", activity: .idle, source: "track_a_claude", source_path: nil,
                approval: nil, turns: turns2, viewport_tail: ""
            )
            threadIDs.append("scroll-repro-2")
        }
        store.selectAppServerThread(provider: .codex, threadID: "scroll-repro")

        let width = Double(env["FUGUE_DECK_REPLAY_WIDTH"] ?? "") ?? 1380
        let height = Double(env["FUGUE_DECK_REPLAY_HEIGHT"] ?? "") ?? 860
        let size = NSSize(width: width, height: height)
        let hosting = NSHostingView(
            rootView: DeckRootView(store: store, palette: .light, onNewThread: { _, _, _ in }, onAddRemoteHost: {})
                .frame(width: size.width, height: size.height)
        )
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = AlwaysVisibleWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = hosting
        window.layoutIfNeeded()
        window.setFrameOrigin(NSPoint(x: 40, y: 40))
        window.orderFrontRegardless()
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        defer { window.orderOut(nil); window.contentView = nil }

        let heartbeat = HeartbeatBox()
        let hangSeconds = Double(env["FUGUE_DECK_REPLAY_HANG_SECONDS"] ?? "") ?? 15
        let samplePath = env["FUGUE_DECK_REPLAY_SAMPLE"] ?? (NSTemporaryDirectory() + "deck-scroll-hang-sample.txt")
        let watchdog = Thread {
            var sampled = false
            func say(_ text: String) { FileHandle.standardError.write(Data((text + "\n").utf8)) }
            while !heartbeat.finished {
                Thread.sleep(forTimeInterval: 0.25)
                let stale = Date().timeIntervalSince(heartbeat.last)
                if stale > 3, !sampled {
                    sampled = true
                    say("SCROLL STALL in round \(heartbeat.round)")
                    let p = Process()
                    p.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
                    p.arguments = ["\(ProcessInfo.processInfo.processIdentifier)", "3", "-file", samplePath]
                    try? p.run()
                    p.waitUntilExit()
                }
                if stale > hangSeconds {
                    say("SCROLL HANG: main thread gone for \(Int(stale)) s in round \(heartbeat.round)")
                    exit(86)
                }
                if stale < 0.5 { sampled = false }
            }
        }
        watchdog.start()
        defer { heartbeat.finished = true }

        func spin(_ seconds: TimeInterval) {
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
                heartbeat.beat()
            }
        }
        spin(2.0)
        func conversationScrollView() -> NSScrollView? {
            var found: [NSScrollView] = []
            func walk(_ view: NSView) {
                if let sv = view as? NSScrollView { found.append(sv) }
                view.subviews.forEach(walk)
            }
            walk(hosting)
            return found.max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
        }
        var rng = SystemRandomNumberGenerator()
        let rounds = Int(env["FUGUE_DECK_STRESS_ROUNDS"] ?? "") ?? 150
        for round in 0..<rounds {
            heartbeat.round = round
            if threadIDs.count > 1, round % 4 == 3 {
                store.selectAppServerThread(provider: .codex, threadID: threadIDs[(round / 4) % threadIDs.count == 0 ? 1 : 0])
                spin([0.05, 0.3, 0.8][round % 3])
            }
            // Each conversation gets a scroll view of its own, so look it up every round.
            guard let sv = conversationScrollView(), let doc = sv.documentView else { break }
            let visible = sv.contentView.documentVisibleRect
            let maxY = max(0, doc.bounds.height - visible.height)
            var origin = visible.origin
            if round % 3 == 0 {
                // A jump, as a restored bookmark or a scroller click makes.
                origin.y = CGFloat(Double.random(in: 0...1, using: &rng)) * maxY
            } else {
                // A run of wheel-sized steps.
                let step: CGFloat = (round / 6) % 2 == 0 ? 60 : -60
                for _ in 0..<6 {
                    origin.y = min(max(0, origin.y + step), maxY)
                    sv.contentView.scroll(to: origin)
                    sv.reflectScrolledClipView(sv.contentView)
                    spin(0.016)
                }
            }
            sv.contentView.scroll(to: origin)
            sv.reflectScrolledClipView(sv.contentView)
            spin([0.02, 0.1, 0.3, 0.05][round % 4])
        }
        spin(1.0)
        FileHandle.standardError.write(Data("SCROLL finished \(rounds) rounds without a hang\n".utf8))
    }

    /// Stress (opt-in, `FUGUE_DECK_RESIZE_STRESS=1`): the window resized the way a person drags
    /// its corner, wider and narrower, taller and shorter, gesture after gesture, with a long
    /// conversation (`FUGUE_DECK_REPRO_LOG=<claude jsonl>`, otherwise a synthetic one with
    /// tables and code) and the inspector showing a large diff. Each frame is a synchronous
    /// `setFrame(display:)` inside a live resize, as AppKit runs it, then the run loop until the
    /// next 60 Hz tick. Reports the main thread's time per frame (median, p95, max), what a
    /// gesture costs in all, what the main thread still burns in the second after each gesture
    /// and once the storm is over, and the longest time the run loop did not come back. A
    /// watchdog samples the process when the run loop stays away over 0.7 s
    /// (`FUGUE_DECK_RESIZE_SAMPLE=<file>`) and exits with 86 after
    /// `FUGUE_DECK_RESIZE_HANG_SECONDS` (default 12). `FUGUE_DECK_RESIZE_GESTURES` (default 8),
    /// `FUGUE_DECK_RESIZE_REPORT=<file>` writes the numbers.
    func testResizingTheWindowStaysResponsive() throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["FUGUE_DECK_RESIZE_STRESS"] == "1", "set FUGUE_DECK_RESIZE_STRESS=1")
        NSApplication.shared.setActivationPolicy(.accessory)

        let store = DeckStore(autoStart: false)
        store.loadDemoShowcase()
        seedBusySidebar(store)
        let key = DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: "resize")
        if let path = env["FUGUE_DECK_REPRO_LOG"], !path.isEmpty {
            let parseStart = Date()
            let turns = try XCTUnwrap(DeckLocalTrackAReader.parseClaudeTranscript(at: URL(fileURLWithPath: path)))
            print(String(format: "RESIZE log: %d turns, %d steps, parsed in %.1f s", turns.count,
                         turns.reduce(0) { $0 + $1.steps.count }, Date().timeIntervalSince(parseStart)))
            store.appServerTranscripts[key] = DeckStructuredTranscript(
                agent_name: "Claude Code", activity: .idle, source: "track_a_claude", source_path: nil,
                approval: nil, turns: turns, viewport_tail: ""
            )
        } else {
            store.appServerTranscripts[key] = richTranscript(turnCount: 160, tag: "rs")
        }
        // A thread the store lists, or the centre shows the draft page instead of the conversation.
        if let idx = store.appServerRuntimes.firstIndex(where: { $0.provider == .codex }) {
            store.appServerRuntimes[idx].threads.append(
                DeckAppServerThreadSummary(provider: .codex, threadID: "resize", name: "Resize", cwd: "/tmp")
            )
        }
        store.selectAppServerThread(provider: .codex, threadID: "resize")
        XCTAssertTrue(store.hasActiveThread, "the conversation shows, not the draft page")
        store.inspectorVisible = true
        store.inspectorTab = .changes
        store.activeGitStatus = Self.largeDiffStatus()
        // `FUGUE_DECK_PERF_HIDE=sidebar,inspector` attributes the cost to a part of the window.
        let hidden = env["FUGUE_DECK_PERF_HIDE"] ?? ""
        if hidden.contains("sidebar") { store.sidebarVisible = false }
        if hidden.contains("inspector") { store.inspectorVisible = false }
        // `FUGUE_DECK_RESIZE_AXES=width|height`: only one dimension changes.
        let axes = env["FUGUE_DECK_RESIZE_AXES"] ?? "both"

        // The window as the app makes it: titled, resizable, the SwiftUI content in a hosting
        // controller that follows the window. Offscreen, so nothing shows on the desktop.
        let start = NSRect(x: -30_000, y: -30_000, width: 1600, height: 860)
        let window = LiveResizingWindow(
            contentRect: start, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false
        )
        window.titlebarAppearsTransparent = true
        window.contentViewController = NSHostingController(
            rootView: DeckRootView(store: store, palette: .dark, onNewThread: { _, _, _ in }, onAddRemoteHost: {})
        )
        window.setFrame(start, display: true)
        window.orderFrontRegardless()
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        defer { window.orderOut(nil); window.contentViewController = nil }

        let heartbeat = HeartbeatBox()
        let hangSeconds = Double(env["FUGUE_DECK_RESIZE_HANG_SECONDS"] ?? "") ?? 12
        let samplePath = env["FUGUE_DECK_RESIZE_SAMPLE"] ?? (NSTemporaryDirectory() + "deck-resize-hang-sample.txt")
        let watchdog = Thread {
            var sampled = false
            func say(_ text: String) { FileHandle.standardError.write(Data((text + "\n").utf8)) }
            while !heartbeat.finished {
                Thread.sleep(forTimeInterval: 0.1)
                let stale = Date().timeIntervalSince(heartbeat.last)
                if stale > 0.7, !sampled {
                    sampled = true
                    say(String(format: "RESIZE STALL in gesture %d (%.1f s so far), sampling to %@", heartbeat.round, stale, samplePath))
                    let p = Process()
                    p.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
                    p.arguments = ["\(ProcessInfo.processInfo.processIdentifier)", "3", "-file", samplePath]
                    try? p.run()
                    p.waitUntilExit()
                }
                if stale > hangSeconds {
                    say("RESIZE HANG: the run loop has not come back for \(Int(stale)) s in gesture \(heartbeat.round)")
                    exit(86)
                }
                if stale < 0.3 { sampled = false }
            }
        }
        watchdog.start()
        defer { heartbeat.finished = true }

        // The longest time between two returns of the run loop, over the whole run.
        var longestAway: TimeInterval = 0
        var lastReturn = Date()
        var phase = "setup"
        func returned() {
            let now = Date()
            let away = now.timeIntervalSince(lastReturn)
            if away > 0.15 { print(String(format: "RESIZE run loop away %.0f ms (%@)", away * 1000, phase)) }
            longestAway = max(longestAway, away)
            lastReturn = now
            heartbeat.beat()
        }
        func spin(_ seconds: TimeInterval) {
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                returned()
            }
        }
        func cpuMs(during seconds: TimeInterval) -> Double {
            let c0 = Self.mainThreadCPUNanos()
            spin(seconds)
            return Double(Self.mainThreadCPUNanos() - c0) / 1e6
        }
        func liveResize(_ starting: Bool) {
            func walk(_ view: NSView) {
                starting ? view.viewWillStartLiveResize() : view.viewDidEndLiveResize()
                view.subviews.forEach(walk)
            }
            if starting {
                window.liveResizing = true
                NotificationCenter.default.post(name: NSWindow.willStartLiveResizeNotification, object: window)
                window.contentView.map(walk)
            } else {
                window.liveResizing = false
                window.contentView.map(walk)
                NotificationCenter.default.post(name: NSWindow.didEndLiveResizeNotification, object: window)
            }
        }
        func conversationScrollView() -> NSScrollView? {
            var found: [NSScrollView] = []
            func walk(_ view: NSView) {
                if let sv = view as? NSScrollView { found.append(sv) }
                view.subviews.forEach(walk)
            }
            window.contentView.map(walk)
            return found.max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
        }
        func distanceFromBottom() -> CGFloat {
            guard let sv = conversationScrollView() else { return -1 }
            return deckDistanceFromConversationEnd(sv)
        }

        // `FUGUE_DECK_RESIZE_SNAPSHOT=<dir>`: the window as drawn, before and after the storm.
        func snapshot(_ name: String) {
            guard let dir = env["FUGUE_DECK_RESIZE_SNAPSHOT"], !dir.isEmpty, let view = window.contentView,
                  let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
            view.cacheDisplay(in: view.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
        }

        spin(3.0)
        snapshot("resize-before")
        // A person's drag stops at the window's minimum size; `setFrame` does not.
        let minimum = window.frameRect(forContentRect: NSRect(origin: .zero, size: window.contentMinSize)).size
        let fitting = window.contentViewController?.view.fittingSize ?? .zero
        print("RESIZE window minimum \(minimum), content fitting \(fitting), minSize \(window.minSize)")
        print(String(format: "RESIZE settled: idle main-thread %.0f ms/s, distance from bottom %.0f pt", cpuMs(during: 1.0), distanceFromBottom()))

        let gestures = Int(env["FUGUE_DECK_RESIZE_GESTURES"] ?? "") ?? 8
        let tick = 1.0 / 60
        var frameMs: [Double] = []
        var frameCPUMs: [Double] = []
        var frameGapMs: [Double] = []
        var gestureLines: [String] = []
        var stormCPU = 0.0
        let stormStart = Date()
        for gesture in 0..<gestures {
            heartbeat.round = gesture
            // Wider and taller, then back, as a corner dragged out and in; every other gesture
            // the other way round, and some in quick succession.
            let frames = 90
            let grow = gesture % 2 == 0
            let c0 = Self.mainThreadCPUNanos()
            let g0 = Date()
            var worst = 0.0
            liveResize(true)
            for f in 0...frames {
                phase = "gesture \(gesture) frame \(f)"
                let phase = Double(f) / Double(frames)
                let wave = phase < 0.5 ? phase * 2 : (1 - phase) * 2
                let t = grow ? wave : -wave
                let width = max(window.minSize.width, axes == "height" ? 1600 : (1600 + 420 * t).rounded())
                let height = axes == "width" ? 860 : (860 + 160 * t * (gesture % 3 == 2 ? -1 : 1)).rounded()
                let frameStart = Date()
                let frameCPU0 = Self.mainThreadCPUNanos()
                window.setFrame(NSRect(x: start.minX, y: start.maxY - height, width: width, height: height), display: true)
                let ms = Date().timeIntervalSince(frameStart) * 1000
                frameMs.append(ms)
                worst = max(worst, ms)
                // The rest of the frame: the run loop, as between two mouse-dragged events.
                let next = frameStart.addingTimeInterval(tick)
                repeat {
                    RunLoop.main.run(until: min(next, Date().addingTimeInterval(0.004)))
                    returned()
                } while Date() < next
                frameCPUMs.append(Double(Self.mainThreadCPUNanos() - frameCPU0) / 1e6)
                frameGapMs.append(Date().timeIntervalSince(frameStart) * 1000)
            }
            liveResize(false)
            phase = "after gesture \(gesture)"
            let gestureWall = Date().timeIntervalSince(g0)
            let gestureCPU = Double(Self.mainThreadCPUNanos() - c0) / 1e6
            stormCPU += gestureCPU
            let after = cpuMs(during: [1.0, 0.25, 0.05, 1.0][gesture % 4])
            stormCPU += after
            let line = String(format: "RESIZE gesture %d: %d frames in %.2f s (ideal %.2f), main CPU %.0f ms, worst frame %.0f ms, CPU in the pause after %.0f ms",
                              gesture, frames + 1, gestureWall, Double(frames + 1) * tick, gestureCPU, worst, after)
            print(line)
            gestureLines.append(line)
        }
        // Zooms: the window jumps between its size and a large screen's (the title bar's
        // double click, a full-screen toggle, a move to another display), animated or at once.
        // On 2026-12-08 Deck froze for good right after its column went from 682 to 1862 pt.
        let jumps = Int(env["FUGUE_DECK_RESIZE_JUMPS"] ?? "") ?? 6
        // `FUGUE_DECK_RESIZE_LIVE=1`: the agent works and writes during the jumps, which come at
        // uneven pauses, some before the last one has settled.
        let live = env["FUGUE_DECK_RESIZE_LIVE"] == "1"
        if live {
            store.threadActivityByKey[key] = .working
            store.workingSinceByThread[key] = Date()
        }
        for jump in 0..<jumps {
            heartbeat.round = gestures + jump
            phase = "jump \(jump)"
            let big = jump % 2 == 0
            let size = big ? NSSize(width: 2560, height: 1400) : NSSize(width: 1600, height: 860)
            let c0 = Self.mainThreadCPUNanos()
            let j0 = Date()
            window.setFrame(NSRect(x: start.minX, y: start.maxY - size.height, width: size.width, height: size.height),
                            display: true, animate: jump % 4 < 2)
            let jumpWall = Date().timeIntervalSince(j0)
            if live, var tr = store.activeTranscript, !tr.turns.isEmpty {
                // The agent keeps writing while the window changes size.
                let last = tr.turns.count - 1
                tr.turns[last].steps.append(DeckTimelineStep(
                    id: "resize-live-\(jump)", kind: jump % 3 == 0 ? .commentary : .tool,
                    text: "第 \(jump) 步：窗口变化时继续输出。",
                    tool: jump % 3 == 0 ? nil : DeckToolSummary(name: "Bash", detail: "echo \(jump)", output: "\(jump)\n", exitCode: 0, durationMs: 5)
                ))
                store.activeTranscript = tr
                store.appServerTranscripts[key] = tr
            }
            let after = cpuMs(during: live ? [0.03, 0.12, 0.2, 0.4, 1.0, 0.07, 0.25][jump % 7] : 1.0)
            let jumpCPU = Double(Self.mainThreadCPUNanos() - c0) / 1e6
            stormCPU += jumpCPU
            let line = String(format: "RESIZE jump %d to %.0fx%.0f (%@): setFrame %.0f ms, main CPU incl. the pause after %.0f ms (%.0f ms in the pause), distance from bottom %.0f pt",
                              jump, size.width, size.height, jump % 4 < 2 ? "animated" : "at once", jumpWall * 1000, jumpCPU, after, distanceFromBottom())
            print(line)
            gestureLines.append(line)
        }
        let stormWall = Date().timeIntervalSince(stormStart)
        let settleCPU = cpuMs(during: 2.0)
        let idleCPU = cpuMs(during: 2.0)
        func stats(_ values: [Double]) -> String {
            let sorted = values.sorted()
            func pct(_ p: Double) -> Double { sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * p))] }
            return String(format: "median %.1f ms, p95 %.1f ms, max %.1f ms, over 33 ms: %d", pct(0.5), pct(0.95), sorted.last ?? 0, sorted.filter { $0 > 33 }.count)
        }
        let summary = [
            "RESIZE \(frameMs.count) frames, setFrame(display:): \(stats(frameMs))",
            "RESIZE main CPU per frame (setFrame and the run loop until the next tick): \(stats(frameCPUMs))",
            "RESIZE frame to frame (16.7 ms when nothing is late): \(stats(frameGapMs))",
            String(format: "RESIZE storm: %.2f s wall, main CPU %.0f ms; 2 s after it %.0f ms, then idle %.0f ms/2 s; longest run-loop absence %.0f ms",
                   stormWall, stormCPU, settleCPU, idleCPU, longestAway * 1000),
            String(format: "RESIZE distance from bottom after the storm: %.0f pt", distanceFromBottom())
        ]
        summary.forEach { print($0) }
        snapshot("resize-after")
        if let path = env["FUGUE_DECK_RESIZE_REPORT"], !path.isEmpty {
            try (gestureLines + summary).joined(separator: "\n").write(toFile: path, atomically: true, encoding: .utf8)
        }
    }

    /// A working tree's diff of four files, ~3 700 lines: what the inspector's Changes tab holds
    /// on a busy day.
    private static func largeDiffStatus() -> DeckGitStatus {
        var out = ""
        var changes: [DeckGitFileChange] = []
        for f in 0..<4 {
            let path = "Sources/Module\(f)/File\(f).swift"
            changes.append(DeckGitFileChange(status: "M", path: path))
            out += "diff --git a/\(path) b/\(path)\nindex 1111111..2222222 100644\n--- a/\(path)\n+++ b/\(path)\n"
            for h in 0..<4 {
                var body: [String] = []
                var old = 0, new = 0
                for i in 0..<230 {
                    switch i % 5 {
                    case 0, 1: body.append(" let context\(i) = value(\(i)) // 上下文 \(i)"); old += 1; new += 1
                    case 2: body.append("-let removed\(i) = legacy(\(i))"); old += 1
                    case 3: body.append("+let added\(i) = modern(\(i), " + String(repeating: "argument, ", count: 12) + "last)"); new += 1
                    default: body.append("+// 新增的注释 \(i)：说明这一行为什么改动"); new += 1
                    }
                }
                out += "@@ -\(10 + h * 400),\(old) +\(10 + h * 400),\(new) @@ func section\(h)()\n" + body.joined(separator: "\n") + "\n"
            }
        }
        return DeckGitStatus(is_repo: true, branch: "main", files: changes, diff: out)
    }

    func testMainThreadCostOfEverydayInteractions() throws {
        NSApplication.shared.setActivationPolicy(.accessory)

        let store = DeckStore(autoStart: false)
        store.loadDemoShowcase()
        seedBusySidebar(store)

        let keyA = DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: "perf-a")
        let keyB = DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: "perf-b")
        store.appServerTranscripts[keyA] = richTranscript(turnCount: 160, tag: "a")
        store.appServerTranscripts[keyB] = richTranscript(turnCount: 120, tag: "b")
        store.selectAppServerThread(provider: .codex, threadID: "perf-a")
        // `FUGUE_DECK_PERF_HIDE=sidebar,inspector` attributes the cost to a part of the window.
        let hidden = ProcessInfo.processInfo.environment["FUGUE_DECK_PERF_HIDE"] ?? ""
        if hidden.contains("sidebar") { store.sidebarVisible = false }
        if hidden.contains("inspector") { store.inspectorVisible = false }

        let size = NSSize(width: 1500, height: 940)
        let hosting = NSHostingView(
            rootView: DeckRootView(store: store, palette: .dark, onNewThread: { _, _, _ in }, onAddRemoteHost: {})
                .frame(width: size.width, height: size.height)
        )
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = hosting
        window.layoutIfNeeded()

        func flush() {
            // One SwiftUI update pass: let the run loop deliver the change, then lay out and render.
            RunLoop.main.run(until: Date().addingTimeInterval(0.004))
            hosting.layoutSubtreeIfNeeded()
            hosting.displayIfNeeded()
        }
        func settle(_ seconds: TimeInterval) {
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline { flush() }
        }
        settle(2.0)

        // `FUGUE_DECK_PERF_ONLY=<substring>` with `FUGUE_DECK_PERF_SCALE=<n>` repeats one scenario
        // long enough to attach a sampler to it.
        let only = ProcessInfo.processInfo.environment["FUGUE_DECK_PERF_ONLY"] ?? ""
        let scale = max(1, Int(ProcessInfo.processInfo.environment["FUGUE_DECK_PERF_SCALE"] ?? "") ?? 1)
        var report: [(name: String, perOpMs: Double)] = []
        func measure(_ name: String, count baseCount: Int, settleAfter: TimeInterval = 0, _ op: (Int) -> Void) {
            if !only.isEmpty && !name.contains(only) { return }
            let count = baseCount * scale
            let start = Self.mainThreadCPUNanos()
            for i in 0..<count {
                op(i)
                flush()
                if settleAfter > 0 { settle(settleAfter) }
            }
            let ms = Double(Self.mainThreadCPUNanos() - start) / 1_000_000 / Double(count)
            report.append((name, ms))
        }

        // Baseline: the cost of our own pump with nothing changing.
        measure("idle pump (no change)", count: 60) { _ in }

        // A background refresh that brings identical data: the transcript is assigned again.
        measure("refresh with identical transcript", count: 40) { _ in
            let same = store.activeTranscript
            store.activeTranscript = same
        }

        // A background refresh that touches state no visible row depends on.
        measure("unrelated store change", count: 40) { i in
            store.diffStatByThread["perf-unrelated"] = DeckDiffStat(additions: i, deletions: 0)
        }

        // Another tab's activity flips, as the poll reports it.
        let otherKey = DeckStore.threadKey(hostID: DeckHostConfig.localMac.id, sessionID: "perf-s3", windowID: "perf-s3-w1")
        measure("another tab changes activity", count: 40) { i in
            store.threadActivityByKey[otherKey] = i % 2 == 0 ? .working : .idle
        }

        // Typing in the composer.
        let composerKey = store.activeComposerKey
        let sentence = Array("please look into why switching tabs feels slow and fix it")
        measure("keystroke in composer", count: sentence.count) { i in
            store.setDraftText(String(sentence[0...(i % sentence.count)]), for: composerKey)
        }
        store.setDraftText("", for: composerKey)
        settle(0.2)

        // Streamed output: the last assistant turn grows.
        measure("streamed delta on last turn", count: 40) { i in
            guard var tr = store.activeTranscript, !tr.turns.isEmpty else { return }
            tr.turns[tr.turns.count - 1].text += " delta-\(i) 增量文本"
            store.activeTranscript = tr
        }

        // Switching between two long conversations, including the scroll placement that follows.
        measure("tab switch (incl. 0.35s settle)", count: 8, settleAfter: 0.35) { i in
            store.selectAppServerThread(provider: .codex, threadID: i % 2 == 0 ? "perf-b" : "perf-a")
        }

        // Scrolling back through the conversation, half a screen at a time.
        func conversationScrollView() -> NSScrollView? {
            var found: [NSScrollView] = []
            func walk(_ view: NSView) {
                if let sv = view as? NSScrollView { found.append(sv) }
                view.subviews.forEach(walk)
            }
            walk(hosting)
            return found.max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
        }
        settle(0.6)
        if let sv = conversationScrollView(), let doc = sv.documentView {
            measure("scroll half a screen", count: 30) { i in
                let visible = sv.contentView.documentVisibleRect
                let step = visible.height / 2
                let goingUp = (i / 15) % 2 == 0
                let delta = (doc.isFlipped ? -1 : 1) * (goingUp ? step : -step)
                var origin = visible.origin
                origin.y = min(max(0, origin.y + delta), max(0, doc.bounds.height - visible.height))
                sv.contentView.scroll(to: origin)
                sv.reflectScrolledClipView(sv.contentView)
            }
        }

        // A long agentic turn: one assistant turn with a couple of hundred tool steps that gains a
        // step every few seconds while the agent works. This is what a busy coding session looks like.
        let keyLong = DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: "perf-long-turn")
        var longSteps: [DeckTimelineStep] = []
        for i in 0..<180 {
            if i % 6 == 0 {
                longSteps.append(DeckTimelineStep(id: "long-c-\(i)", kind: .commentary, text: "第 \(i) 步：先确认 `DeckStore` 的刷新路径，再决定怎么改。"))
            }
            longSteps.append(DeckTimelineStep(
                id: "long-t-\(i)", kind: .tool,
                tool: DeckToolSummary(
                    name: i % 3 == 0 ? "Read" : "Bash",
                    detail: "cd /Users/dev/repos/project && swift build --product App 2>&1 | grep -E \"error|warning\" | head -\(i)",
                    output: String(repeating: "line of output \(i)\n", count: 12), exitCode: 0, durationMs: 300 + i
                )
            ))
        }
        store.appServerTranscripts[keyLong] = DeckStructuredTranscript(
            agent_name: "Claude Code", activity: .working, source: "track_a_claude", source_path: nil, approval: nil,
            turns: [
                DeckTranscriptTurn(id: "long-u", kind: .user, text: "把性能优化一下"),
                DeckTranscriptTurn(id: "long-a", kind: .assistant, text: "", steps: longSteps)
            ],
            viewport_tail: ""
        )
        if only.isEmpty || "long turn".contains(only) || only.contains("long turn") {
            store.selectAppServerThread(provider: .codex, threadID: "perf-long-turn")
            store.threadActivityByKey[keyLong] = .working
            store.workingSinceByThread[keyLong] = Date()
            settle(2.0)
            measure("long turn gains a step (incl. 0.5s settle)", count: 10, settleAfter: 0.5) { i in
                guard var tr = store.activeTranscript, tr.turns.count == 2 else { return }
                tr.turns[1].steps.append(DeckTimelineStep(
                    id: "long-new-\(i)", kind: .tool,
                    tool: DeckToolSummary(name: "Bash", detail: "echo new step \(i)", output: "new step \(i)", exitCode: 0, durationMs: 20)
                ))
                store.activeTranscript = tr
                store.appServerTranscripts[keyLong] = tr
            }
            measure("long turn idle while working", count: 60) { _ in }
        }

        var lines = ["scenario,main_thread_ms_per_op"]
        for row in report {
            lines.append("\(row.name),\(String(format: "%.3f", row.perOpMs))")
        }
        let text = lines.joined(separator: "\n")
        print("DECK_PERF_REPORT_BEGIN\n\(text)\nDECK_PERF_REPORT_END")
        if let path = ProcessInfo.processInfo.environment["FUGUE_DECK_PERF_REPORT"], !path.isEmpty {
            try text.write(toFile: path, atomically: true, encoding: .utf8)
        }

        window.contentView = nil
    }
}

private final class HeartbeatBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _last = Date()
    var finished = false
    var round = 0
    var last: Date { lock.lock(); defer { lock.unlock() }; return _last }
    func beat() { lock.lock(); _last = Date(); lock.unlock() }
}

private final class AlwaysVisibleWindow: NSWindow {
    override var occlusionState: NSWindow.OcclusionState { [.visible] }
}

/// Reports itself visible, and in a live resize while the test drags it.
private final class LiveResizingWindow: NSWindow {
    var liveResizing = false
    override var occlusionState: NSWindow.OcclusionState { [.visible] }
    override var inLiveResize: Bool { liveResizing }
}
