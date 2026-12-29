import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// The conversation freeze (main thread at 100 % inside SwiftUI's layout, never back in the run
/// loop; seen live on 2026-12-04 and three times on 2026-12-12) reproduced on screen.
///
/// Off-screen test windows never ran the path the live samples loop on. This harness puts the
/// whole Deck window on the display, makes the test process a regular, active app, pumps events
/// the way `NSApplication.run` does, and drives it with real HID events (`CGEvent` pointer moves
/// and wheel scrolls through the window server) while transcripts grow, tabs switch and a
/// question card comes and goes. A watcher thread notes every turn of the main run loop; when
/// none comes for `FUGUE_DECK_LIVE_LIMIT` seconds (2.5) it samples the process, writes
/// `FREEZE` with the last actions and exits with status 86.
///
/// Opt-in, because it takes the screen and the pointer: `FUGUE_DECK_LIVE_HARNESS=<scenario>`
/// (`turnend`, `wheel`, `switch`, `mixed`), `FUGUE_DECK_LIVE_SECONDS` (default 60),
/// `FUGUE_DECK_LIVE_LOGS=<dir>` with `hang1.jsonl` (the 2026-12-12 turn-end log) and
/// `long-claude.jsonl` (a long Claude Code log) when available, `FUGUE_DECK_LIVE_SAMPLE=<file>` for
/// the sample, `FUGUE_DECK_LIVE_SEED`. `scripts`-free on purpose: one trial per process, so a
/// freeze ends one trial and a driver counts them.
@MainActor
final class DeckLiveFreezeHarnessTests: XCTestCase {
    /// Main run-loop activity, watched from another thread.
    final class Watcher: @unchecked Sendable {
        private let lock = NSLock()
        private var lastTurn = CFAbsoluteTimeGetCurrent()
        private var done = false
        private var notes: [String] = []
        private var observer: CFRunLoopObserver?

        func install() {
            let made = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.allActivities.rawValue, true, 0) { [weak self] _, _ in
                self?.beat()
            }
            observer = made
            CFRunLoopAddObserver(CFRunLoopGetMain(), made, .commonModes)
        }

        func beat() { lock.withLock { lastTurn = CFAbsoluteTimeGetCurrent() } }
        func note(_ s: String) {
            let line = String(format: "%.3f ", CFAbsoluteTimeGetCurrent()) + s
            lock.withLock { notes.append(line); if notes.count > 80 { notes.removeFirst() } }
        }
        func finish() {
            lock.withLock { done = true }
            if let observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
        }

        func watch(limit: TimeInterval, scenario: String, samplePath: String?) {
            Thread { [self] in
                while !lock.withLock({ done }) {
                    Thread.sleep(forTimeInterval: 0.1)
                    let (stale, log) = lock.withLock { (CFAbsoluteTimeGetCurrent() - lastTurn, notes.joined(separator: "\n")) }
                    guard stale > limit else { continue }
                    FileHandle.standardError.write(Data("FREEZE \(scenario): the main run loop did not turn for \(String(format: "%.1f", stale)) s\nLAST ACTIONS:\n\(log)\n".utf8))
                    if let samplePath {
                        let p = Process()
                        p.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
                        p.arguments = ["\(ProcessInfo.processInfo.processIdentifier)", "3", "-file", samplePath]
                        try? p.run()
                        p.waitUntilExit()
                    }
                    // Still frozen after the sample (it is not a slow pass)?
                    let after = lock.withLock { CFAbsoluteTimeGetCurrent() - lastTurn }
                    FileHandle.standardError.write(Data("FREEZE \(scenario): still frozen after the sample: \(after > limit + 3) (\(String(format: "%.1f", after)) s)\n".utf8))
                    exit(after > limit + 3 ? 86 : 87)
                }
            }.start()
        }
    }

    /// The whole Deck window on the display, at the size and panel widths of the 2026-12-12
    /// freezes, on a Claude Code terminal tab of a session with several tabs.
    @MainActor final class LiveApp {
        let store: DeckStore
        let hosting: NSView
        let window: NSWindow
        let watcher: Watcher
        let sessionID = "session:live"
        let windowIDs: [String]
        var rng: RandomNumberGenerator

        init(store: DeckStore, hosting: NSView, window: NSWindow, watcher: Watcher, windowIDs: [String], seed: UInt64) {
            self.store = store
            self.hosting = hosting
            self.window = window
            self.watcher = watcher
            self.windowIDs = windowIDs
            self.rng = SeededGenerator(seed: seed)
        }

        /// As `NSApplication.run` does: the next event (the run loop runs meanwhile), sent.
        func pump(_ seconds: TimeInterval) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if let event = NSApp.nextEvent(matching: .any, until: min(end, Date().addingTimeInterval(0.05)), inMode: .default, dequeue: true) {
                    NSApp.sendEvent(event)
                }
                NSApp.updateWindows()
            }
        }

        var key: String? { store.activeThreadKey }

        func show(_ turns: [DeckTranscriptTurn], activity: DeckActivityState, question: DeckClaudePendingQuestion? = nil) {
            var transcript = DeckStructuredTranscript(agent_name: "Claude Code", activity: activity, source: "track_a_claude",
                                                      source_path: nil, approval: nil, turns: turns, viewport_tail: "")
            transcript.pending_question = question
            if let key { store.threadActivityByKey[key] = activity }
            store.activeTranscript = transcript
        }

        func select(tab index: Int) {
            store.selectedWindowID = windowIDs[index % windowIDs.count]
        }

        // MARK: Real input through the window server

        /// Screen areas (top left origin) the pointer keeps out of: a system dialog over the
        /// window would take the events (`FUGUE_DECK_LIVE_AVOID` = "x,y,w,h;…").
        lazy var avoid: [CGRect] = (ProcessInfo.processInfo.environment["FUGUE_DECK_LIVE_AVOID"] ?? "").split(separator: ";").compactMap {
            let v = $0.split(separator: ",").compactMap { Double($0) }
            return v.count == 4 ? CGRect(x: v[0], y: v[1], width: v[2], height: v[3]) : nil
        }

        /// A point of the conversation column, in window coordinates (bottom left origin).
        func randomConversationPoint() -> NSPoint {
            for _ in 0..<50 {
                let p = NSPoint(x: CGFloat.random(in: 300...950, using: &rng), y: CGFloat.random(in: 200...700, using: &rng))
                let g = global(p)
                if !avoid.contains(where: { $0.insetBy(dx: -8, dy: -8).contains(g) }) { return p }
            }
            return NSPoint(x: 900, y: 690)
        }

        private func global(_ windowPoint: NSPoint) -> CGPoint {
            let screen = window.convertPoint(toScreen: windowPoint)
            let height = NSScreen.screens.first?.frame.height ?? 0
            return CGPoint(x: screen.x, y: height - screen.y)
        }

        func movePointer(to windowPoint: NSPoint) {
            CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: global(windowPoint), mouseButton: .left)?
                .post(tap: .cghidEventTap)
        }

        /// A mouse wheel without phases: `lines` per notch, positive up (towards the start).
        func wheel(lines: Int32) {
            CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: lines, wheel2: 0, wheel3: 0)?
                .post(tap: .cghidEventTap)
        }

        /// A trackpad swipe: began, changed × n, ended, then momentum frames.
        func trackpadSwipe(pixelsPerFrame: Int32, frames: Int, momentum: Int) {
            func post(_ dy: Int32, phase: Int64, momentumPhase: Int64) {
                guard let e = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: dy, wheel2: 0, wheel3: 0) else { return }
                e.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                e.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
                e.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentumPhase)
                e.post(tap: .cghidEventTap)
            }
            post(pixelsPerFrame, phase: 1, momentumPhase: 0)  // kCGScrollPhaseBegan
            pump(0.008)
            for _ in 0..<frames { post(pixelsPerFrame, phase: 2, momentumPhase: 0); pump(0.008) }  // changed
            post(0, phase: 4, momentumPhase: 0)  // ended
            pump(0.008)
            var v = pixelsPerFrame
            for i in 0..<momentum {
                post(v, phase: 0, momentumPhase: i == 0 ? 1 : 2)  // momentum began / continue
                v = Int32(Double(v) * 0.92)
                pump(0.008)
            }
            post(0, phase: 0, momentumPhase: 3)  // momentum ended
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

        func metrics() -> String {
            guard let sv = scrollView, let doc = sv.documentView else { return "[no scroll view]" }
            let v = sv.contentView.documentVisibleRect
            return String(format: "[top %.0f docH %.0f viewH %.0f]", v.minY, doc.bounds.height, v.height)
        }
    }

    struct SeededGenerator: RandomNumberGenerator {
        var state: UInt64
        init(seed: UInt64) { state = seed == 0 ? 0x9E3779B97F4A7C15 : seed }
        mutating func next() -> UInt64 {
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            return state
        }
    }

    static let question = DeckClaudePendingQuestion(tool_use_id: "toolu_live_fruit", questions: [
        .init(question: "你想要哪些水果？", header: "选水果",
              options: [.init(label: "苹果", description: "苹果"), .init(label: "香蕉", description: "香蕉"), .init(label: "橙子", description: "橙子")],
              multi_select: true)
    ])

    private func makeApp(tabs: Int, seed: UInt64) throws -> LiveApp {
        let env = ProcessInfo.processInfo.environment
        NSApplication.shared.setActivationPolicy(.regular)
        let dir = NSTemporaryDirectory() + "deck-live-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let store = DeckStore(autoStart: false, localControlDirectory: dir)
        let sessionID = "session:live"
        var windows: [DeckWindowSnapshot] = []
        for i in 0..<tabs {
            let block = DeckBlockSnapshot(
                block_id: "block:\(i)", window_id: "window:\(i)", session_id: sessionID, title: "✳ Claude Code \(i)", label: nil,
                program_name: "claude", cwd: "/tmp", cols: 120, rows: 40, pid: 0, foreground_group: 0,
                starting: false, exited: nil, output_seq: 1, statuses: [:]
            )
            windows.append(DeckWindowSnapshot(window_id: "window:\(i)", session_id: sessionID, label: "Claude \(i)", focused_block_id: block.block_id, blocks: [block]))
        }
        let session = DeckSessionSnapshot(session_id: sessionID, label: "Work", cwd: "/tmp", active_window_id: "window:0", revision: 1, windows: windows)
        let idx = try XCTUnwrap(store.hosts.firstIndex { $0.config.isLocal })
        store.hosts[idx].isConnected = true
        store.hosts[idx].sessions = [session]
        store.hosts[idx].allSessions = [session]
        store.selectedHostID = DeckHostConfig.localMac.id
        store.selectedSessionID = sessionID
        store.selectedWindowID = "window:0"
        store.sidebarWidth = 258.76
        store.inspectorWidth = 325.81

        let size = NSSize(width: 1311, height: 761)
        let hosting = NSHostingView(rootView: DeckRootView(store: store, palette: .dark, onNewThread: { _, _, _ in }, onAddRemoteHost: {}))
        let window = NSWindow(contentRect: NSRect(x: 240, y: 200, width: size.width, height: size.height),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isReleasedWhenClosed = false
        window.acceptsMouseMovedEvents = true
        window.contentView = hosting
        // Above the user's windows for the trial, whatever comes to the front.
        window.level = .floating
        window.setFrame(NSRect(x: 240, y: 200, width: size.width, height: size.height), display: true)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)

        let watcher = Watcher()
        watcher.install()
        watcher.watch(limit: Double(env["FUGUE_DECK_LIVE_LIMIT"] ?? "2.5") ?? 2.5,
                      scenario: env["FUGUE_DECK_LIVE_HARNESS"] ?? "?", samplePath: env["FUGUE_DECK_LIVE_SAMPLE"])
        addTeardownBlock { @MainActor in
            watcher.finish()
            window.orderOut(nil)
            window.contentView = nil
            window.close()
        }
        let app = LiveApp(store: store, hosting: hosting, window: window, watcher: watcher,
                          windowIDs: windows.map(\.window_id), seed: seed)
        app.movePointer(to: NSPoint(x: 600, y: 400))
        app.pump(1.0)
        print("LIVE window \(window.frame) visible \(window.isVisible) key \(window.isKeyWindow) occlusion \(window.occlusionState.contains(.visible)) active \(NSApp.isActive) number \(window.windowNumber) pointer \(NSEvent.mouseLocation)")
        return app
    }

    // MARK: Conversations

    private static func turns(ofLog url: URL, throughLine last: Int?) throws -> [DeckTranscriptTurn] {
        guard let last else { return try XCTUnwrap(DeckLocalTrackAReader.parseClaudeLog(at: url)).turns }
        let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let cut = URL(fileURLWithPath: NSTemporaryDirectory() + "deck-live-cut-\(UUID().uuidString).jsonl")
        try (lines[0...min(last, lines.count - 1)].joined(separator: "\n") + "\n").write(to: cut, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: cut) }
        return try XCTUnwrap(DeckLocalTrackAReader.parseClaudeLog(at: cut)).turns
    }

    /// Prefixes of a log, cut at record boundaries: the conversation as it grew, record by record.
    private static func growth(ofLog url: URL, from first: Int, step: Int = 1) throws -> [[DeckTranscriptTurn]] {
        let count = try String(contentsOf: url, encoding: .utf8).split(separator: "\n").count
        var out: [[DeckTranscriptTurn]] = []
        var line = first
        while line < count {
            out.append(try turns(ofLog: url, throughLine: line))
            line += step
        }
        return out
    }

    private func logsDir() -> URL? {
        ProcessInfo.processInfo.environment["FUGUE_DECK_LIVE_LOGS"].map { URL(fileURLWithPath: $0) }
    }

    private func longTurns() throws -> [DeckTranscriptTurn] {
        if let dir = logsDir(), FileManager.default.fileExists(atPath: dir.appendingPathComponent("long-claude.jsonl").path) {
            return try Self.turns(ofLog: dir.appendingPathComponent("long-claude.jsonl"), throughLine: nil)
        }
        let url = URL(fileURLWithPath: NSTemporaryDirectory() + "deck-live-long.jsonl")
        if !FileManager.default.fileExists(atPath: url.path) {
            _ = try DeckClaudeLogFixture.write(to: url, bytes: 3 * 1024 * 1024, toolOutputBytes: 3000, toolsPerTurn: 12)
        }
        return try Self.turns(ofLog: url, throughLine: nil)
    }

    // MARK: The live shapes, replayed as they happened

    /// hang1 (2026-12-12): Claude Code's question card answered, the answer recorded, the tab
    /// idle, then the final text and the end of the turn; the pointer where the card's submit
    /// button was (or moving around it). The log's records are cut as they arrived.
    private func replayHang1(_ app: LiveApp, until end: Date) throws {
        guard let dir = logsDir(), FileManager.default.fileExists(atPath: dir.appendingPathComponent("hang1.jsonl").path) else {
            throw XCTSkip("hang1.jsonl not in FUGUE_DECK_LIVE_LOGS")
        }
        let url = dir.appendingPathComponent("hang1.jsonl")
        let asking = try Self.turns(ofLog: url, throughLine: 105)
        let answered = try Self.turns(ofLog: url, throughLine: 107)
        let ended = try Self.turns(ofLog: url, throughLine: 114)
        var cycle = 0
        while Date() < end {
            cycle += 1
            let pointer = cycle % 3 == 0 ? app.randomConversationPoint() : NSPoint(x: 795 + CGFloat(cycle % 5) * 7, y: 172 + CGFloat(cycle % 4) * 9)
            app.movePointer(to: pointer)
            app.watcher.note("hang1 cycle \(cycle) pointer \(Int(pointer.x)),\(Int(pointer.y)) \(app.metrics())")
            app.store.answeringClaudeQuestionIDs.remove(Self.question.tool_use_id)
            app.show(asking, activity: .waiting_for_user, question: Self.question)
            app.pump(Double.random(in: 0.4...1.0, using: &app.rng))
            app.watcher.note("card answered \(app.metrics())")
            app.store.answeringClaudeQuestionIDs.insert(Self.question.tool_use_id)
            app.show(asking, activity: .working, question: Self.question)
            app.pump(Double.random(in: 0.05...0.3, using: &app.rng))
            app.watcher.note("answer recorded \(app.metrics())")
            app.show(answered, activity: .working)
            app.pump(Double.random(in: 0.3...1.0, using: &app.rng))
            app.watcher.note("tab idle \(app.metrics())")
            if let key = app.key { app.store.threadActivityByKey[key] = .idle }
            app.pump(Double.random(in: 0.1...0.4, using: &app.rng))
            app.watcher.note("final text and turn end \(app.metrics())")
            app.show(ended, activity: .idle)
            app.pump(Double.random(in: 0.5...1.2, using: &app.rng))
        }
        print("LIVE hang1: \(cycle) cycles, no freeze")
    }

    /// hang3 (2026-12-12): a long conversation read further up while it grew, then the tab's
    /// split block shown (a short conversation, its cached turns first and the read a moment
    /// later), with the pointer over the window.
    private func replayHang3(_ app: LiveApp, long: [DeckTranscriptTurn], short: [DeckTranscriptTurn], until end: Date) {
        var cycle = 0
        while Date() < end {
            cycle += 1
            app.select(tab: 0)
            app.show(long, activity: .working)
            app.pump(0.5)
            // Read further up, as the user was (17 000 of 26 000 pt).
            app.movePointer(to: app.randomConversationPoint())
            for _ in 0..<Int.random(in: 4...10, using: &app.rng) { app.wheel(lines: 40); app.pump(0.02) }
            app.pump(0.3)
            var grown = long
            for step in 0..<Int.random(in: 1...4, using: &app.rng) {
                grown.append(DeckTranscriptTurn(id: "h3-\(cycle)-\(step)", kind: .assistant,
                                                text: String(repeating: "output line of the working agent\n\n", count: Int.random(in: 2...30, using: &app.rng))))
                app.show(grown, activity: .working)
                app.pump(Double.random(in: 0.1...0.5, using: &app.rng))
            }
            app.watcher.note("hang3 cycle \(cycle): to the split block \(app.metrics())")
            app.select(tab: 1 + cycle % 3)
            app.show(Array(short.prefix(Int.random(in: 1...short.count, using: &app.rng))), activity: .idle)
            app.pump(Double.random(in: 0.05...0.3, using: &app.rng))
            app.watcher.note("split block read \(app.metrics())")
            var updated = short
            if var last = updated.last { last.text += "\n\nmore " + String(repeating: "word ", count: Int.random(in: 5...200, using: &app.rng)); updated[updated.count - 1] = last }
            app.show(updated, activity: .working)
            app.movePointer(to: app.randomConversationPoint())
            app.pump(Double.random(in: 0.5...1.5, using: &app.rng))
        }
        print("LIVE hang3: \(cycle) cycles, no freeze")
    }

    // MARK: The trial

    func testLiveFreezeScenario() throws {
        let env = ProcessInfo.processInfo.environment
        guard let scenario = env["FUGUE_DECK_LIVE_HARNESS"] else { throw XCTSkip("FUGUE_DECK_LIVE_HARNESS not set (takes the screen and pointer)") }
        let seconds = Double(env["FUGUE_DECK_LIVE_SECONDS"] ?? "60") ?? 60
        let seed = UInt64(env["FUGUE_DECK_LIVE_SEED"] ?? "") ?? UInt64.random(in: 1...UInt64.max)
        print("LIVE scenario \(scenario) seed \(seed) for \(seconds) s")

        let long = try longTurns()
        let varied = DeckTabSwitchRevealTests.variedTranscript(turns: 120).turns
        var hangGrowth: [[DeckTranscriptTurn]] = []
        if let dir = logsDir(), FileManager.default.fileExists(atPath: dir.appendingPathComponent("hang1.jsonl").path) {
            hangGrowth = try Self.growth(ofLog: dir.appendingPathComponent("hang1.jsonl"), from: 60)
        }
        if hangGrowth.isEmpty {
            hangGrowth = (8..<varied.count).map { Array(varied.prefix($0)) }
        }
        let conversations: [[DeckTranscriptTurn]] = [long, varied, Array(varied.suffix(3)), hangGrowth.last ?? [], Array(long.suffix(8))]

        let app = try makeApp(tabs: 5, seed: seed)
        var growthIndex = 0
        if scenario == "hang1" {
            try replayHang1(app, until: Date().addingTimeInterval(seconds))
            return
        }
        if scenario == "hang3" {
            replayHang3(app, long: long, short: Array(varied.suffix(3)), until: Date().addingTimeInterval(seconds))
            return
        }
        if scenario == "wheel" {
            app.show(long, activity: .idle)
            growthIndex = hangGrowth.count
        } else {
            app.show(hangGrowth.first ?? varied, activity: .working)
        }
        app.pump(1.0)

        let end = Date().addingTimeInterval(seconds)
        var actions = 0
        var tab = 0
        while Date() < end {
            actions += 1
            let pick: String
            switch scenario {
            case "turnend": pick = ["grow", "grow", "grow", "hover", "card", "restart"].randomElement(using: &app.rng)!
            case "wheel": pick = ["wheelUp", "wheelUp", "wheelDown", "hover", "arrow", "swipe", "grow"].randomElement(using: &app.rng)!
            case "switch": pick = ["switch", "switch", "hover", "grow", "wheelUp"].randomElement(using: &app.rng)!
            default: pick = ["grow", "hover", "card", "restart", "wheelUp", "wheelDown", "arrow", "swipe", "switch", "resize"].randomElement(using: &app.rng)!
            }
            switch pick {
            case "grow":
                // The next record of the replayed log, or live output on the current conversation.
                if growthIndex + 1 < hangGrowth.count {
                    growthIndex += 1
                    let activity: DeckActivityState = growthIndex + 1 == hangGrowth.count ? .idle : .working
                    app.watcher.note("grow \(growthIndex)/\(hangGrowth.count) turns \(hangGrowth[growthIndex].count) \(activity) \(app.metrics())")
                    app.show(hangGrowth[growthIndex], activity: activity)
                } else if var turns = app.store.activeTranscript?.turns, var last = turns.last {
                    last.text += "\n\nmore output \(actions) " + String(repeating: "word ", count: Int.random(in: 1...120, using: &app.rng))
                    turns[turns.count - 1] = last
                    app.watcher.note("last turn grows \(app.metrics())")
                    app.show(turns, activity: .working)
                }
            case "restart":
                growthIndex = Int.random(in: 0..<max(1, hangGrowth.count / 2), using: &app.rng)
                app.watcher.note("restart growth at \(growthIndex) \(app.metrics())")
                app.show(hangGrowth[growthIndex], activity: .working)
            case "hover":
                let p = app.randomConversationPoint()
                app.watcher.note("pointer \(Int(p.x)),\(Int(p.y)) \(app.metrics())")
                app.movePointer(to: p)
            case "card":
                app.watcher.note("card on \(app.metrics())")
                app.store.answeringClaudeQuestionIDs.remove(Self.question.tool_use_id)
                app.show(app.store.activeTranscript?.turns ?? [], activity: .waiting_for_user, question: Self.question)
                app.pump(Double.random(in: 0.2...1.0, using: &app.rng))
                app.watcher.note("card answered \(app.metrics())")
                app.store.answeringClaudeQuestionIDs.insert(Self.question.tool_use_id)
                app.show(app.store.activeTranscript?.turns ?? [], activity: .working, question: Self.question)
                app.pump(0.2)
                app.watcher.note("card off, next record \(app.metrics())")
                if growthIndex + 1 < hangGrowth.count { growthIndex += 1 }
                app.show(hangGrowth[growthIndex], activity: .working)
            case "wheelUp", "wheelDown":
                let notches = Int.random(in: 3...14, using: &app.rng)
                let lines = Int32.random(in: 10...60, using: &app.rng) * (pick == "wheelUp" ? 1 : -1)
                app.movePointer(to: app.randomConversationPoint())
                app.watcher.note("wheel \(notches) x \(lines) lines \(app.metrics())")
                for _ in 0..<notches {
                    app.wheel(lines: lines)
                    app.pump(Double.random(in: 0.0...0.03, using: &app.rng))
                }
            case "swipe":
                let up = Bool.random(using: &app.rng)
                app.movePointer(to: app.randomConversationPoint())
                app.watcher.note("swipe \(up ? "up" : "down") \(app.metrics())")
                app.trackpadSwipe(pixelsPerFrame: Int32.random(in: 20...160, using: &app.rng) * (up ? 1 : -1),
                                  frames: Int.random(in: 3...12, using: &app.rng), momentum: Int.random(in: 0...40, using: &app.rng))
            case "arrow":
                app.watcher.note("arrow to the end \(app.metrics())")
                app.store.scrollToBottomTrigger &+= 1
            case "switch":
                tab = (tab + Int.random(in: 1...4, using: &app.rng)) % app.windowIDs.count
                let target = conversations[tab % conversations.count]
                app.watcher.note("switch to tab \(tab) (\(target.count) turns) \(app.metrics())")
                // As the store does: the cached tail first, the read a moment later.
                app.select(tab: tab)
                app.show(Array(target.suffix(Int.random(in: 1...3, using: &app.rng))), activity: .idle)
                app.pump(Double.random(in: 0.05...0.4, using: &app.rng))
                app.watcher.note("transcript read (\(target.count) turns) \(app.metrics())")
                app.show(target, activity: Bool.random(using: &app.rng) ? .working : .idle)
            case "resize":
                var frame = app.window.frame
                let dh = CGFloat.random(in: -120...120, using: &app.rng)
                frame.size.height = min(900, max(560, frame.size.height + dh))
                app.watcher.note("resize to \(Int(frame.height)) \(app.metrics())")
                app.window.setFrame(frame, display: true)
            default:
                break
            }
            app.pump(Double.random(in: 0.02...0.5, using: &app.rng))
        }
        print("LIVE \(scenario) seed \(seed): \(actions) actions, no freeze")
    }
}
