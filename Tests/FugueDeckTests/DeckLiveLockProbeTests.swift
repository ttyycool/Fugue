import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// Tools for hunting the conversation's SwiftUI live-lock (2026-12-04, 2026-12-12 twice; see
/// `DeckConversationListView`, which replaced the lazy stack), and what they need to drive real SwiftUI the way the app does:
///
/// - Hover: SwiftUI asks the window where the pointer is (`mouseLocationOutsideOfEventStream`)
///   and marks itself "inside" only on its first hover update, so a test window must report the
///   pointer before it is first shown (`PointerWindow`). Synthetic mouse events alone never reach
///   `.onHover`.
/// - Idle prefetch: AppKit gives SwiftUI scroll views idle time before each frame
///   (`_updateCycleIdleUntil:`), where they prefetch lazy-stack rows. Off-screen windows get no
///   frames, so without `DeckIdlePrefetchDriver` tests never run that path.
///
/// Both run by default only in the hover check; the replay and the fuzz need environment
/// variables (a run is minutes long and the replay reads a log given at run time). Neither has
/// reproduced the live-lock: `LazyLayoutCacheItem.AllItemsPhaseMutation`, the mutation the live
/// samples loop on, was never applied in these windows (lldb breakpoint counts, 2026-12-12).
@MainActor
final class DeckLiveLockProbeTests: XCTestCase {
    /// Reports a fixed pointer position inside the window, and that it is visible and key.
    final class PointerWindow: NSWindow {
        var pointer: NSPoint?
        override var occlusionState: NSWindow.OcclusionState { [.visible] }
        override var mouseLocationOutsideOfEventStream: NSPoint { pointer ?? NSPoint(x: -1000, y: -1000) }
        override var isKeyWindow: Bool { true }
    }

    /// The main thread's last return to the test's run-loop pump, watched from another thread: a
    /// live-lock never returns, so the watcher samples the process and ends it (exit 86).
    final class Heartbeat: @unchecked Sendable {
        private let lock = NSLock()
        private var lastBeat = Date()
        private var done = false
        private var log: [String] = []

        func beat() { lock.withLock { lastBeat = Date() } }
        func note(_ s: String) { lock.withLock { log.append(s); if log.count > 60 { log.removeFirst() } } }
        func finish() { lock.withLock { done = true } }

        func watch(limit: TimeInterval, samplePath: String?) {
            Thread { [self] in
                while !lock.withLock({ done }) {
                    Thread.sleep(forTimeInterval: 0.25)
                    let (stale, notes) = lock.withLock { (Date().timeIntervalSince(lastBeat), log.joined(separator: "\n")) }
                    guard stale > limit else { continue }
                    FileHandle.standardError.write(Data("LIVELOCK: the main thread did not return to the run loop for \(Int(stale)) s\nLAST ACTIONS:\n\(notes)\n".utf8))
                    if let samplePath {
                        let p = Process()
                        p.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
                        p.arguments = ["\(ProcessInfo.processInfo.processIdentifier)", "2", "-file", samplePath]
                        try? p.run()
                        p.waitUntilExit()
                    }
                    exit(86)
                }
            }.start()
        }
    }

    static let question = DeckClaudePendingQuestion(tool_use_id: "toolu_probe_fruit", questions: [
        .init(question: "你想要哪些水果？", header: "选水果",
              options: [.init(label: "苹果", description: "苹果"), .init(label: "香蕉", description: "香蕉"), .init(label: "橙子", description: "橙子")],
              multi_select: true)
    ])

    @MainActor private struct App {
        let store: DeckStore
        let key: String
        let hosting: NSView
        let window: PointerWindow
        let heartbeat: Heartbeat
        let idlePrefetch: Bool

        func pump(_ seconds: TimeInterval) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                RunLoop.main.run(until: Date().addingTimeInterval(0.004))
                heartbeat.beat()
                if idlePrefetch {
                    DeckIdlePrefetchDriver.idle(hosting)
                    heartbeat.beat()
                }
            }
        }

        func show(_ turns: [DeckTranscriptTurn], activity: DeckActivityState, question: DeckClaudePendingQuestion? = nil) {
            var transcript = DeckStructuredTranscript(agent_name: "Claude Code", activity: activity, source: "track_a_claude",
                                                      source_path: nil, approval: nil, turns: turns, viewport_tail: "")
            transcript.pending_question = question
            store.threadActivityByKey[key] = activity
            store.activeTranscript = transcript
        }

        func movePointer(to point: NSPoint, serial: Int) {
            window.pointer = point
            if let moved = NSEvent.mouseEvent(with: .mouseMoved, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                              windowNumber: window.windowNumber, context: nil, eventNumber: serial, clickCount: 0, pressure: 0) {
                hosting.mouseMoved(with: moved)
            }
        }

        var scrollView: NSScrollView? {
            var found: [NSScrollView] = []
            func walk(_ view: NSView) {
                if let sv = view as? NSScrollView { found.append(sv); return }
                view.subviews.forEach(walk)
            }
            walk(hosting)
            return found.max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
        }
    }

    /// The whole Deck window at the size it froze at (1311x761, the user's panel widths), on a
    /// Claude Code terminal tab, with the pointer at `pointer` (points from the bottom left).
    private func makeApp(pointer: NSPoint?, initial: [DeckTranscriptTurn], activity: DeckActivityState,
                         question: DeckClaudePendingQuestion? = nil) throws -> App {
        let env = ProcessInfo.processInfo.environment
        NSApplication.shared.setActivationPolicy(.accessory)
        let dir = NSTemporaryDirectory() + "deck-livelock-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let sessionID = "session:livelock"
        let store = DeckStore(autoStart: false, localControlDirectory: dir)
        let block = DeckBlockSnapshot(
            block_id: "block:w", window_id: "window:w", session_id: sessionID, title: "✳ Claude Code", label: nil,
            program_name: "claude", cwd: "/tmp", cols: 120, rows: 40, pid: 0, foreground_group: 0,
            starting: false, exited: nil, output_seq: 1, statuses: [:]
        )
        let tab = DeckWindowSnapshot(window_id: "window:w", session_id: sessionID, label: "Claude", focused_block_id: block.block_id, blocks: [block])
        let session = DeckSessionSnapshot(session_id: sessionID, label: "Work", cwd: "/tmp", active_window_id: "window:w", revision: 1, windows: [tab])
        let idx = try XCTUnwrap(store.hosts.firstIndex { $0.config.isLocal })
        store.hosts[idx].isConnected = true
        store.hosts[idx].sessions = [session]
        store.hosts[idx].allSessions = [session]
        store.selectedHostID = DeckHostConfig.localMac.id
        store.selectedSessionID = sessionID
        store.selectedWindowID = "window:w"
        store.sidebarWidth = 258.76
        store.inspectorWidth = 325.81
        let key = try XCTUnwrap(store.activeThreadKey)

        let size = NSSize(width: 1311, height: 761)
        let hosting = NSHostingView(
            rootView: DeckRootView(store: store, palette: .dark, onNewThread: { _, _, _ in }, onAddRemoteHost: {})
                .frame(width: size.width, height: size.height)
        )
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = PointerWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.pointer = pointer  // before the first layout: see the type's comment
        window.contentView = hosting
        window.setFrameOrigin(NSPoint(x: -30000, y: -30000))
        window.orderFrontRegardless()
        let heartbeat = Heartbeat()
        heartbeat.watch(limit: Double(env["FUGUE_DECK_LIVELOCK_LIMIT"] ?? "5") ?? 5, samplePath: env["FUGUE_DECK_LIVELOCK_SAMPLE"])
        addTeardownBlock { @MainActor in heartbeat.finish(); window.orderOut(nil); window.contentView = nil }
        let app = App(store: store, key: key, hosting: hosting, window: window, heartbeat: heartbeat,
                      idlePrefetch: env["FUGUE_DECK_IDLE_PREFETCH"] != nil)
        app.show(initial, activity: activity, question: question)
        app.pump(1.5)
        return app
    }

    /// The harness's hover reaches the conversation's rows (what makes the other probes mean
    /// anything with the pointer "over the window").
    func testHoverReachesTheRowsUnderThePointer() throws {
        final class Box { var events: [String] = [] }
        struct Probe: View {
            let box: Box
            @State var tall = false
            var body: some View {
                VStack(spacing: 0) {
                    Color.red.frame(height: tall ? 150 : 50).onHover { box.events.append("top \($0)") }
                    Color.blue.frame(height: 300).onHover { box.events.append("bottom \($0)") }
                    Spacer()
                }
                .onReceive(NotificationCenter.default.publisher(for: Notification.Name("DeckLiveLockProbe.grow"))) { _ in tall = true }
            }
        }
        let box = Box()
        let hosting = NSHostingView(rootView: Probe(box: box).frame(width: 400, height: 400))
        hosting.frame = NSRect(x: 0, y: 0, width: 400, height: 400)
        let window = PointerWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.pointer = NSPoint(x: 200, y: 400 - 80)  // 80 pt from the top: in the blue view
        window.contentView = hosting
        window.setFrameOrigin(NSPoint(x: -30000, y: -30000))
        window.orderFrontRegardless()
        defer { window.orderOut(nil); window.contentView = nil }
        func pump(_ s: TimeInterval) { let end = Date().addingTimeInterval(s); while Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) } }
        pump(0.5)
        XCTAssertEqual(box.events, ["bottom true"])
        // The red view grows under the still pointer: the hover moves with the layout.
        NotificationCenter.default.post(name: Notification.Name("DeckLiveLockProbe.grow"), object: nil)
        pump(0.3)
        XCTAssertEqual(box.events, ["bottom true", "bottom false", "top true"])
    }

    /// Replays the Claude Code log of the 2026-12-12 freeze in the order and grouping its records
    /// arrived: the question card up, the card answered (it goes away) and the answer recorded,
    /// the tab going idle, then the final text and the end of the turn; the pointer where the
    /// card's submit button was, or at `FUGUE_DECK_LIVELOCK_POINTERS` ("x,y;x,y", points from the
    /// bottom left). The log's path comes in `FUGUE_DECK_LIVELOCK_LOG` (it is not in the repo);
    /// the cut points are its line numbers, as in that log.
    func testReplayTheTurnEndThatFroze() throws {
        let env = ProcessInfo.processInfo.environment
        guard let logPath = env["FUGUE_DECK_LIVELOCK_LOG"] else { throw XCTSkip("FUGUE_DECK_LIVELOCK_LOG not set") }
        let lines = try String(contentsOfFile: logPath, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let dir = NSTemporaryDirectory() + "deck-livelock-log-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        func turns(through last: Int) throws -> [DeckTranscriptTurn] {
            let url = URL(fileURLWithPath: dir).appendingPathComponent("through-\(last).jsonl")
            try (lines[0...last].joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
            return try XCTUnwrap(DeckLocalTrackAReader.parseClaudeLog(at: url)).turns
        }
        let asking = try turns(through: 105), answered = try turns(through: 107), ended = try turns(through: 114)
        let pointers: [NSPoint] = (env["FUGUE_DECK_LIVELOCK_POINTERS"] ?? "795,172").split(separator: ";").compactMap {
            let xy = $0.split(separator: ",").compactMap { Double($0) }
            return xy.count == 2 ? NSPoint(x: xy[0], y: xy[1]) : nil
        }
        let app = try makeApp(pointer: pointers.first, initial: asking, activity: .waiting_for_user, question: Self.question)
        for (serial, pointer) in pointers.enumerated() {
            app.heartbeat.note("pointer \(pointer)")
            app.store.answeringClaudeQuestionIDs.remove(Self.question.tool_use_id)
            app.show(asking, activity: .waiting_for_user, question: Self.question)
            app.movePointer(to: pointer, serial: serial)
            app.pump(1.0)
            app.heartbeat.note("card answered")
            app.store.answeringClaudeQuestionIDs.insert(Self.question.tool_use_id)
            app.show(asking, activity: .working, question: Self.question)
            app.pump(0.2)
            app.show(answered, activity: .working)
            app.pump(1.0)
            app.heartbeat.note("tab idle")
            app.store.threadActivityByKey[app.key] = .idle
            app.pump(0.3)
            app.heartbeat.note("final text and turn end")
            app.show(ended, activity: .idle)
            app.pump(1.5)
        }
    }

    /// Random live scrolls, jumps, live output, activity changes, the question card coming and
    /// going and pointer moves over three conversations, for `FUGUE_DECK_FUZZ_SECONDS`.
    func testFuzzForALiveLock() throws {
        let env = ProcessInfo.processInfo.environment
        guard let seconds = env["FUGUE_DECK_FUZZ_SECONDS"].flatMap(Double.init) else { throw XCTSkip("FUGUE_DECK_FUZZ_SECONDS not set") }
        let dir = NSTemporaryDirectory() + "deck-livelock-fuzz-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let url = URL(fileURLWithPath: dir).appendingPathComponent("log.jsonl")
        try DeckClaudeLogFixture.write(to: url, bytes: 1024 * 1024, toolOutputBytes: 3000, toolsPerTurn: 12)
        let long = try XCTUnwrap(DeckLocalTrackAReader.parseClaudeLog(at: url)).turns
        let varied = DeckTabSwitchRevealTests.variedTranscript(turns: 60).turns
        let short = Array(varied.suffix(3))
        var turns = long
        let app = try makeApp(pointer: NSPoint(x: 795, y: 400), initial: turns, activity: .idle)
        var rng = SystemRandomNumberGenerator()
        var activity: DeckActivityState = .idle
        var question: DeckClaudePendingQuestion?
        let end = Date().addingTimeInterval(seconds)
        var n = 0
        while Date() < end {
            n += 1
            guard let sv = app.scrollView, let doc = sv.documentView else { app.pump(0.1); continue }
            let r = Int.random(in: 0..<100, using: &rng)
            switch r {
            case 0..<30:
                let step = CGFloat.random(in: 40...900, using: &rng) * (Bool.random(using: &rng) ? -1 : 1) * (r < 22 ? 1 : 0.2)
                let frames = Int.random(in: 1...20, using: &rng)
                app.heartbeat.note("live scroll \(Int(step)) x \(frames) from \(Int(sv.contentView.bounds.minY)) docH \(Int(doc.bounds.height))")
                NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: sv)
                for _ in 0..<frames {
                    let y = min(max(0, sv.contentView.bounds.minY + step), max(0, doc.bounds.height - sv.contentView.bounds.height))
                    sv.contentView.scroll(to: NSPoint(x: 0, y: y))
                    sv.reflectScrolledClipView(sv.contentView)
                    NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: sv)
                    app.pump(Double.random(in: 0.004...0.02, using: &rng))
                }
                NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: sv)
            case 30..<38:
                app.heartbeat.note("arrow to the end")
                app.store.scrollToBottomTrigger &+= 1
            case 38..<52:
                if var last = turns.last, Bool.random(using: &rng) {
                    last.text += "\n\nmore output \(n) " + String(repeating: "word ", count: Int.random(in: 1...80, using: &rng))
                    turns[turns.count - 1] = last
                    app.heartbeat.note("last turn grows")
                } else {
                    turns.append(DeckTranscriptTurn(id: "fz-\(n)", kind: Bool.random(using: &rng) ? .user : .assistant,
                                                    text: String(repeating: "line of a new turn \(n)\n\n", count: Int.random(in: 1...30, using: &rng))))
                    app.heartbeat.note("turn added")
                }
                app.show(turns, activity: activity, question: question)
            case 52..<60:
                activity = [.idle, .working, .waiting_for_user].randomElement(using: &rng)!
                app.heartbeat.note("activity \(activity)")
                app.store.threadActivityByKey[app.key] = activity
            case 60..<68:
                question = question == nil ? Self.question : nil
                if question == nil { app.store.answeringClaudeQuestionIDs.insert(Self.question.tool_use_id) } else { app.store.answeringClaudeQuestionIDs.removeAll() }
                app.heartbeat.note("card \(question == nil ? "off" : "on")")
                app.show(turns, activity: question == nil ? activity : .waiting_for_user, question: question)
            case 68..<80:
                let p = NSPoint(x: CGFloat.random(in: 540...1080, using: &rng), y: CGFloat.random(in: 40...720, using: &rng))
                app.heartbeat.note("pointer \(Int(p.x)),\(Int(p.y))")
                app.movePointer(to: p, serial: n)
            case 80..<83:
                let which = Int.random(in: 0..<3, using: &rng)
                turns = [long, short, varied][which]
                app.heartbeat.note("conversation \(which)")
                app.show(turns, activity: activity, question: question)
            case 83..<86:
                let y = CGFloat.random(in: 0...max(1, doc.bounds.height), using: &rng)
                app.heartbeat.note("jump to \(Int(y))")
                sv.contentView.scroll(to: NSPoint(x: 0, y: y))
                sv.reflectScrolledClipView(sv.contentView)
            default:
                break
            }
            app.pump(Double.random(in: 0.0...0.4, using: &rng))
        }
        print("FUZZ \(n) actions, no live-lock")
    }
}

/// Calls what AppKit calls on SwiftUI's scroll views in the idle time before a frame
/// (`_NSUpdateCycleIdleObserver._updateCycleIdleUntil:`, registered by each scroll view's helper
/// when it moves to a window), so lazy-stack prefetching runs in an off-screen test window.
@MainActor
enum DeckIdlePrefetchDriver {
    static let selector = NSSelectorFromString("_updateCycleIdleUntil:")

    /// The idle observers of the scroll views under `root`: SwiftUI's `AppKitScrollView` keeps its
    /// helper in a lazy stored property.
    static func observers(in root: NSView) -> [NSObject] {
        var found: [NSObject] = []
        func helper(of view: NSScrollView) -> NSObject? {
            var cls: AnyClass? = object_getClass(view)
            while let c = cls, c != NSScrollView.self {
                if NSStringFromClass(c).hasSuffix("AppKitScrollView"), let ivar = class_getInstanceVariable(c, "$__lazy_storage_$_helper") {
                    return object_getIvar(view, ivar) as? NSObject
                }
                cls = class_getSuperclass(c)
            }
            return nil
        }
        func walk(_ view: NSView) {
            if let sv = view as? NSScrollView, let h = helper(of: sv), h.responds(to: selector) { found.append(h) }
            view.subviews.forEach(walk)
        }
        walk(root)
        return found
    }

    /// Gives each observer `budget` seconds of idle time.
    @discardableResult
    static func idle(_ root: NSView, budget: TimeInterval = 0.008) -> Int {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        let until = mach_absolute_time() + UInt64(budget * 1_000_000_000) * UInt64(info.denom) / UInt64(info.numer)
        typealias Idle = @convention(c) (AnyObject, Selector, UInt64) -> Void
        let list = observers(in: root)
        for observer in list {
            unsafeBitCast(observer.method(for: selector), to: Idle.self)(observer, selector, until)
        }
        return list.count
    }
}
