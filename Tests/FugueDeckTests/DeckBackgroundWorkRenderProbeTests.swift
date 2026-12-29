import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// With `FUGUE_DECK_RENDER_DIR` set, saves how Deck shows a Claude Code tab that waits on its
/// background subagents, works beside them, or ended its turn with them running (sidebar,
/// header, the conversation's strip), and a subagent opened read-only. A visual check, skipped
/// otherwise.
@MainActor
final class DeckBackgroundWorkRenderProbeTests: XCTestCase {
    private static let sessionID = "147fae9f-0000-4000-8000-0000000000aa"
    private static let agentA = "a04b8b6ac2e4becff"
    private static let agentB = "a1c264860f0c4b966"

    private func status(_ id: String, _ state: Int, msg: String = "", title: String = "", at: Int64 = 0) -> DeckProgramStatus {
        DeckProgramStatus(id: id, state: state, kind: 0, progress: 0, app: "claude-code", message: msg, title: title, updated_at_ms: at)
    }

    private func tab(_ id: String, label: String, statuses: [String: DeckProgramStatus]) -> DeckWindowSnapshot {
        let block = DeckBlockSnapshot(
            block_id: "block:\(id)", window_id: "window:\(id)", session_id: "session:probe", title: "✳ Claude Code", label: nil,
            program_name: "claude", cwd: "/Users/me/repos/Fugue", cols: 120, rows: 40, pid: 0, foreground_group: 0,
            starting: false, exited: nil, output_seq: 1, statuses: statuses
        )
        return DeckWindowSnapshot(window_id: "window:\(id)", session_id: "session:probe", label: label, focused_block_id: block.block_id, blocks: [block])
    }

    private func writeLogs(in dir: URL) throws -> (sessionLog: URL, subagentLog: URL) {
        let projectDir = dir.appendingPathComponent("projects/-Users-me-repos-Fugue")
        let subagents = projectDir.appendingPathComponent("\(Self.sessionID)/subagents")
        try FileManager.default.createDirectory(at: subagents, withIntermediateDirectories: true)
        let sessionLog = projectDir.appendingPathComponent("\(Self.sessionID).jsonl")
        try "".write(to: sessionLog, atomically: true, encoding: .utf8)
        func rec(_ uuid: String, _ parent: String?, _ type: String, _ content: String, stop: String? = nil, result: String? = nil) -> String {
            let p = parent.map { "\"\($0)\"" } ?? "null"
            if type == "assistant" {
                return #"{"parentUuid":\#(p),"isSidechain":true,"agentId":"a04b8b6ac2e4becff","type":"assistant","uuid":"\#(uuid)","message":{"model":"claude-opus-5-5","id":"msg_\#(uuid)","role":"assistant","content":\#(content),"stop_reason":"\#(stop ?? "tool_use")"}}"#
            }
            let extra = result.map { #","toolUseResult":\#($0)"# } ?? ""
            return #"{"parentUuid":\#(p),"isSidechain":true,"agentId":"a04b8b6ac2e4becff","type":"user","uuid":"\#(uuid)","message":{"role":"user","content":\#(content)}\#(extra)}"#
        }
        let lines = [
            rec("s1", nil, "user", #""Claude Code shows \"Waiting for N background agents to finish\" while its subagents run; Deck shows that as 思考中. Find where Deck decides the tab's state, make it say the wait apart, and let the user open a running subagent.""#),
            rec("s2", "s1", "assistant", #"[{"type":"text","text":"Reading how the status rule is decided first."},{"type":"tool_use","id":"t1","name":"Bash","input":{"command":"grep -rn \"still running\\|statusActivity\" Sources/FugueDeck","description":"Find the status rule"}}]"#),
            rec("s3", "s2", "user", #"[{"tool_use_id":"t1","type":"tool_result","content":"Sources/FugueDeck/Core/DeckModels.swift:101:    public var statusActivity: DeckActivityState? {\nSources/FugueDeck/Core/DeckModels.swift:133:        return status.message.lowercased().contains(\"still running\")"}]"#),
            rec("s4", "s3", "assistant", #"[{"type":"tool_use","id":"t2","name":"Read","input":{"file_path":"/Users/me/repos/Fugue/Sources/FugueDeck/Core/DeckModels.swift","offset":90,"limit":50}}]"#),
            rec("s5", "s4", "user", #"[{"tool_use_id":"t2","type":"tool_result","content":"    public var statusActivity: DeckActivityState? {"}]"#),
            rec("s6", "s5", "assistant", #"[{"type":"text","text":"The main record stays `working` with no message while Claude Code waits, and each subagent has a record of its own (`a…` ids). The log's last records are the reply and `turn_duration`, which tells waiting apart from a new turn."},{"type":"tool_use","id":"t3","name":"Bash","input":{"command":"swift test --skip-build --filter DeckBackgroundWorkTests","description":"Run the new tests"}}]"#),
            rec("s7", "s6", "user", #"[{"tool_use_id":"t3","type":"tool_result","content":"Executed 10 tests, with 0 failures (0 unexpected) in 0.029 seconds"}]"#),
            rec("s8", "s7", "assistant", #"[{"type":"text","text":"Running the render probe next."}]"#, stop: "end_turn"),
        ]
        let subagentLog = subagents.appendingPathComponent("agent-\(Self.agentA).jsonl")
        try lines.joined(separator: "\n").write(to: subagentLog, atomically: true, encoding: .utf8)
        try #"{"agentType":"general-purpose","description":"Deck background-wait states","model":"claude-opus-5-5"}"#
            .write(to: subagents.appendingPathComponent("agent-\(Self.agentA).meta.json"), atomically: true, encoding: .utf8)
        try "".write(to: subagents.appendingPathComponent("agent-\(Self.agentB).jsonl"), atomically: true, encoding: .utf8)
        return (sessionLog, subagentLog)
    }

    private func render<V: View>(_ view: V, size: NSSize, dark: Bool, to url: URL, settle: TimeInterval = 0.8) throws {
        let hosting = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30000, y: -30000), size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = hosting
        window.orderFrontRegardless()
        defer { window.orderOut(nil); window.contentView = nil }
        let d = Date().addingTimeInterval(settle)
        while Date() < d { RunLoop.main.run(until: Date().addingTimeInterval(0.02)); hosting.layoutSubtreeIfNeeded() }
        let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: url)
    }

    /// The waiting strip alone: each openable subagent row ends in a quiet chevron, no words.
    func testRenderWaitingStripRows() throws {
        guard let out = ProcessInfo.processInfo.environment["FUGUE_DECK_RENDER_DIR"] else { throw XCTSkip("FUGUE_DECK_RENDER_DIR not set") }
        NSApplication.shared.setActivationPolicy(.accessory)
        let work = DeckBackgroundWork(phase: .waitingForAgents, tasks: [
            DeckBackgroundTask(id: Self.agentA, title: "Fix Deck extra tab and missing Win", kind: .agent),
            DeckBackgroundTask(id: Self.agentB, title: "Show pasted images in Deck turns", kind: .agent),
            DeckBackgroundTask(id: "b5226ewwf", title: "swift build --build-tests", kind: .shell),
        ])
        for dark in [false, true] {
            let palette: DeckPalette = dark ? .dark : .light
            let strip = DeckBackgroundWorkStrip(work: work, agentName: "Claude Code", since: Date().addingTimeInterval(-217),
                                                palette: palette, canOpen: { _ in true }, onOpen: { _ in })
                .padding(16)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(palette.canvasBg)
            try render(strip, size: NSSize(width: 640, height: 130), dark: dark,
                       to: URL(fileURLWithPath: out).appendingPathComponent("bg-strip-\(dark ? "dark" : "light").png"))
        }
    }

    /// Claude Code's nesting (a general-purpose agent that forked, and the fork's own fork):
    /// the strip alone, and the whole window with the parents read from meta files.
    func testRenderNestedSubagents() throws {
        guard let out = ProcessInfo.processInfo.environment["FUGUE_DECK_RENDER_DIR"] else { throw XCTSkip("FUGUE_DECK_RENDER_DIR not set") }
        NSApplication.shared.setActivationPolicy(.accessory)
        let outDir = URL(fileURLWithPath: out)
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("deck-nest-probe-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let logs = try writeLogs(in: tmp)
        let subagents = logs.subagentLog.deletingLastPathComponent()
        let ids = (main: "ad5863102cb8fc336", fork: "aa0d99c638bc46ea2", forkOfFork: "ab00000000000000f", other: "a748b74a7e62b2776")
        func meta(_ id: String, _ description: String, type: String, parent: String?) throws {
            try "".write(to: subagents.appendingPathComponent("agent-\(id).jsonl"), atomically: true, encoding: .utf8)
            let parentField = parent.map { #","parentAgentId":"\#($0)""# } ?? ""
            try #"{"agentType":"\#(type)","description":"\#(description)"\#(parentField),"spawnDepth":1}"#
                .write(to: subagents.appendingPathComponent("agent-\(id).meta.json"), atomically: true, encoding: .utf8)
        }
        try meta(ids.main, "Checking split_block state mutation signatures", type: "general-purpose", parent: nil)
        try meta(ids.fork, "Renaming serverPaneParameters helper in LocalControl", type: "fork", parent: ids.main)
        try meta(ids.forkOfFork, "Updating the LocalControl call sites", type: "fork", parent: ids.fork)
        try meta(ids.other, "Removing old Remote Hosts settings view", type: "general-purpose", parent: nil)

        // Flat, as Claude Code's records list them: oldest first.
        let records: [String: DeckProgramStatus] = [
            "": status("", 1),
            ids.main: status(ids.main, 1, title: "Checking split_block state mutation signatures", at: 10),
            ids.other: status(ids.other, 1, title: "Removing old Remote Hosts settings view", at: 20),
            ids.fork: status(ids.fork, 1, title: "Renaming serverPaneParameters helper in LocalControl", at: 30),
            ids.forkOfFork: status(ids.forkOfFork, 1, title: "Updating the LocalControl call sites", at: 40),
            "b5226ewwf": status("b5226ewwf", 1, title: "swift build --build-tests", at: 50),
        ]
        let window = tab("nest", label: "嵌套 subagent", statuses: records)
        let session = DeckSessionSnapshot(session_id: "session:probe", label: "Fugue", cwd: "/Users/me/repos/Fugue", active_window_id: window.window_id, revision: 1, windows: [window])
        let control = tmp.appendingPathComponent("control").path
        try FileManager.default.createDirectory(atPath: control, withIntermediateDirectories: true)
        let store = DeckStore(autoStart: false, localControlDirectory: control)
        let host = DeckHostConfig.localMac.id
        let localIdx = try XCTUnwrap(store.hosts.firstIndex { $0.config.isLocal })
        store.hosts[localIdx].isConnected = true
        store.hosts[localIdx].sessions = [session]
        store.hosts[localIdx].allSessions = [session]
        let key = DeckStore.threadKey(hostID: host, sessionID: "session:probe", windowID: window.window_id)
        store.threadActivityByKey[key] = .working
        store.workingSinceByThread[key] = Date().addingTimeInterval(-75)
        store.selectedHostID = host
        store.selectedSessionID = "session:probe"
        store.selectedWindowID = window.window_id
        var transcript = DeckStructuredTranscript(
            agent_name: "Claude Code", activity: .working, source: "track_a_claude", source_path: logs.sessionLog.path,
            approval: nil, turns: [
                DeckTranscriptTurn(id: "u1", kind: .user, text: "把 split_block 的改动和 Remote Hosts 的清理分给后台 agent。"),
                DeckTranscriptTurn(id: "a1", kind: .assistant, text: "开了 2 个后台 agent，等它们完成。"),
            ], viewport_tail: ""
        )
        transcript.own_turn_over = true
        store.activeTranscript = transcript
        let work = try XCTUnwrap(store.activeBackgroundWork)
        XCTAssertEqual(store.nestedBackgroundWork(work).tasks.map(\.depth), [0, 1, 2, 0, 0])

        for dark in [false, true] {
            let palette: DeckPalette = dark ? .dark : .light
            let strip = DeckBackgroundWorkStrip(work: store.nestedBackgroundWork(work), agentName: "Claude Code",
                                                since: Date().addingTimeInterval(-217), palette: palette,
                                                canOpen: { _ in true }, onOpen: { _ in })
                .padding(16)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(palette.canvasBg)
            try render(strip, size: NSSize(width: 640, height: 190), dark: dark,
                       to: outDir.appendingPathComponent("bg-nested-strip-\(dark ? "dark" : "light").png"))
            store.isDarkMode = dark
            let root = DeckRootView(store: store, palette: palette, onNewThread: { _, _, _ in }, onAddRemoteHost: {})
                .background(palette.canvasBg)
            try render(root, size: NSSize(width: 1180, height: 640), dark: dark,
                       to: outDir.appendingPathComponent("bg-nested-\(dark ? "dark" : "light").png"))
        }
    }

    func testRenderBackgroundStates() throws {
        guard let out = ProcessInfo.processInfo.environment["FUGUE_DECK_RENDER_DIR"] else { throw XCTSkip("FUGUE_DECK_RENDER_DIR not set") }
        NSApplication.shared.setActivationPolicy(.accessory)
        let outDir = URL(fileURLWithPath: out)
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("deck-bg-probe-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let logs = try writeLogs(in: tmp)
        let control = tmp.appendingPathComponent("control").path
        try FileManager.default.createDirectory(atPath: control, withIntermediateDirectories: true)

        let store = DeckStore(autoStart: false, localControlDirectory: control)
        let host = DeckHostConfig.localMac.id
        let subagents: [String: DeckProgramStatus] = [
            Self.agentA: status(Self.agentA, 1, title: "Deck background-wait states", at: 10),
            Self.agentB: status(Self.agentB, 1, title: "Install plan and pairing QR", at: 20),
            "b5226ewwf": status("b5226ewwf", 1, title: "swift build --build-tests", at: 30),
        ]
        var waiting = subagents; waiting[""] = status("", 1)
        var alongside = subagents; alongside[""] = status("", 1, msg: "Reading the Lark comment reference")
        let turnEnded: [String: DeckProgramStatus] = ["": status("", 1, msg: "1 shell still running"), "bqi5xuk3r": status("bqi5xuk3r", 1, title: "sleep 90 && echo done")]
        let windows = [
            tab("wait", label: "等待后台 agent", statuses: waiting),
            tab("along", label: "边做边跑后台", statuses: alongside),
            tab("ended", label: "本轮已结束", statuses: turnEnded),
            tab("busy", label: "普通思考中", statuses: ["": status("", 1, msg: "Thinking")]),
            tab("idle", label: "空闲", statuses: ["": status("", 0)]),
        ]
        let session = DeckSessionSnapshot(session_id: "session:probe", label: "Fugue", cwd: "/Users/me/repos/Fugue", active_window_id: "window:wait", revision: 1, windows: windows)
        let localIdx = try XCTUnwrap(store.hosts.firstIndex { $0.config.isLocal })
        store.hosts[localIdx].isConnected = true
        store.hosts[localIdx].sessions = [session]
        store.hosts[localIdx].allSessions = [session]
        for win in windows {
            let key = DeckStore.threadKey(hostID: host, sessionID: "session:probe", windowID: win.window_id)
            let activity = win.blocks[0].statusActivity ?? .idle
            store.threadActivityByKey[key] = activity
            if activity == .working { store.workingSinceByThread[key] = Date().addingTimeInterval(-75) }
        }

        let turns = [
            DeckTranscriptTurn(id: "u1", kind: .user, text: "把文档里的 15 个问题分给后台 subagent 逐条处理。"),
            DeckTranscriptTurn(id: "a1", kind: .assistant, text: "现在开了 2 个 subagent 在后台逐条处理文档里的问题，全部回来后我合并、整体验证。", steps: [
                DeckTimelineStep(id: "a1-t1", kind: .tool, tool: DeckToolSummary(name: "Agent", detail: "Deck background-wait states")),
                DeckTimelineStep(id: "a1-t2", kind: .tool, tool: DeckToolSummary(name: "Agent", detail: "Install plan and pairing QR")),
                DeckTimelineStep(id: "a1-x", kind: .text, text: "现在开了 2 个 subagent 在后台逐条处理文档里的问题，全部回来后我合并、整体验证。"),
            ]),
        ]

        for (id, ownTurnOver) in [("wait", true), ("along", false), ("ended", true)] {
            store.selectedHostID = host
            store.selectedSessionID = "session:probe"
            store.selectedWindowID = "window:\(id)"
            var transcript = DeckStructuredTranscript(
                agent_name: "Claude Code", activity: windows.first { $0.window_id == "window:\(id)" }!.blocks[0].statusActivity ?? .idle,
                source: "track_a_claude", source_path: logs.sessionLog.path, approval: nil, turns: turns, viewport_tail: ""
            )
            transcript.own_turn_over = ownTurnOver
            store.activeTranscript = transcript
            for dark in [false, true] where id == "wait" || dark {
                let palette: DeckPalette = dark ? .dark : .light
                store.isDarkMode = dark
                let root = DeckRootView(store: store, palette: palette, onNewThread: { _, _, _ in }, onAddRemoteHost: {})
                    .background(palette.canvasBg)
                try render(root, size: NSSize(width: 1180, height: 640), dark: dark,
                           to: outDir.appendingPathComponent("bg-\(id)-\(dark ? "dark" : "light").png"))
            }
        }

        // The subagent, opened from the waiting tab.
        store.selectedWindowID = "window:wait"
        let ref = DeckSubagentRef(agentID: Self.agentA, title: "Deck background-wait states", logPath: logs.subagentLog.path)
        for dark in [false, true] {
            let palette: DeckPalette = dark ? .dark : .light
            try render(DeckSubagentTranscriptView(ref: ref, store: store, palette: palette, onClose: {}),
                       size: NSSize(width: 820, height: 640), dark: dark,
                       to: outDir.appendingPathComponent("subagent-\(dark ? "dark" : "light").png"), settle: 1.2)
        }
    }
}
