import AppKit
import CTerminal
import SwiftUI
import XCTest
@testable import Fugue
@testable import FugueStatusGlyphs
import FugueTestDefaults

/// A tab whose program waits for the user looked like one that finished: both had the blue dot.
/// Build 2275 shows the program's message in the caption by turns with the title, hops the icon
/// every 3.7 s, and marks a failure red (measured 2026-12-18).
@MainActor
final class TabAttentionTests: XCTestCase {
    private func pump(_ seconds: TimeInterval) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func offscreen(_ view: NSView, size: NSSize) -> NSWindow {
        NSApplication.shared.setActivationPolicy(.accessory)
        view.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30_000, y: -30_000), size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = view
        window.orderFrontRegardless()
        return window
    }

    private func tickers(in view: NSView) -> [TabAttentionTickerView] {
        (view as? TabAttentionTickerView).map { [$0] } ?? view.subviews.flatMap { tickers(in: $0) }
    }

    private func status(_ state: Int, _ message: String = "") -> ProgramStatus {
        ProgramStatus(id: "", state: state, kind: 0, progress: -1, app: "claude-code", message: message)
    }

    func testTheCaptionIsTheMessagesFirstLine() {
        XCTAssertEqual(TabAttention.caption("Which database\tshould   the cache use?\n1. SQLite"), "Which database should the cache use?")
        XCTAssertEqual(TabAttention.caption("\n\n  Allow edit to main.swift?  "), "Allow edit to main.swift?")
        XCTAssertNil(TabAttention.caption(" \n\t"))
        XCTAssertNil(TabAttention.caption(nil))
    }

    func testAMessageThatFitsRestsAndALongerOneScrollsOnceRound() {
        XCTAssertNil(TabAttention.scrollDistance(textWidth: 146.7, room: 150))
        XCTAssertEqual(TabAttention.messageDuration(textWidth: 146.7, room: 150), 5.1, accuracy: 0.001)
        // the reference app's row took 10.5 to 10.9 s for a 236 pt message in about 150 pt.
        XCTAssertEqual(try XCTUnwrap(TabAttention.scrollDistance(textWidth: 236.4, room: 150)), 266.4, accuracy: 0.01)
        XCTAssertEqual(TabAttention.messageDuration(textWidth: 236.4, room: 150), 1.4 + 266.4 / 34 + 1.5, accuracy: 0.001)
        XCTAssertEqual(TabAttention.messageDuration(textWidth: 236.4, room: 150), 10.7, accuracy: 0.2)
    }

    func testEveryTabHopsAtTheSameInstants() {
        let start = Date(timeIntervalSinceReferenceDate: 3.7 * 1000)
        for offset in [0.0, 0.4, 1.9, 3.6] {
            let now = start.addingTimeInterval(offset)
            let next = now.addingTimeInterval(TabAttention.secondsToNextBounce(now: now))
            XCTAssertEqual(next.timeIntervalSinceReferenceDate, 3.7 * 1001, accuracy: 0.001, "from \(offset) s into the interval")
        }
        XCTAssertEqual(TabAttention.bounceRise + TabAttention.bounceFall, 0.45, accuracy: 0.001)
    }

    func testTheTerminalRowAsksOnlyForATabTheUserIsNotLookingAt() {
        func asks(bounces: Bool = true, muted: Bool = false, activityRow: Bool = false, selected: Bool = false, windowActive: Bool = true) -> Bool {
            TabAttentionRule.asks(bounces: bounces, muted: muted, activityRow: activityRow, selected: selected, windowActive: windowActive)
        }
        XCTAssertTrue(asks())
        XCTAssertFalse(asks(selected: true), "the tab on screen")
        XCTAssertTrue(asks(selected: true, windowActive: false), "the reference app keeps on for the selected tab of a window in the back")
        XCTAssertFalse(asks(bounces: false), "\"Bounce tab icons\" off keeps only the dot")
        XCTAssertFalse(asks(muted: true))
        XCTAssertFalse(asks(activityRow: true))
    }

    func testAWaitingTabsCaptionCarriesItsQuestion() {
        XCTAssertEqual(TabAttentionRule.waitingMessage(asks: true, status: status(3, "Which database should the cache use?\n1. SQLite")),
                       "Which database should the cache use?")
        XCTAssertEqual(TabAttentionRule.waitingMessage(asks: true, status: status(3)), L("Waiting for you"),
                       "a wait that says nothing still reads as one")
        XCTAssertNil(TabAttentionRule.waitingMessage(asks: false, status: status(3, "Allow?")))
        for state in [0, 1, 2, 4] {
            XCTAssertNil(TabAttentionRule.waitingMessage(asks: true, status: status(state, "Build failed")), "state \(state)")
        }
        XCTAssertNil(TabAttentionRule.waitingMessage(asks: true, status: nil))
    }

    func testTheIconHopsWhileTheTabWaitsAndWhileAFailureIsUnseen() {
        XCTAssertTrue(TabAttentionRule.hops(asks: true, status: status(3), unseen: nil), "a wait the user saw still waits")
        XCTAssertTrue(TabAttentionRule.hops(asks: true, status: status(4), unseen: status(4)))
        XCTAssertFalse(TabAttentionRule.hops(asks: true, status: status(4), unseen: nil), "a failure the user saw")
        XCTAssertFalse(TabAttentionRule.hops(asks: true, status: status(2), unseen: status(2)), "done does not hop")
        XCTAssertFalse(TabAttentionRule.hops(asks: true, status: status(1), unseen: nil))
        XCTAssertFalse(TabAttentionRule.hops(asks: false, status: status(3), unseen: status(3)))
    }

    func testTheTickerScrollsOnlyAMessageLongerThanItsRoom() throws {
        let timing = TabAttention.Timing(titleHold: 0.2, messageHold: 0.3, scrollLeadIn: 0.1, scrollLeadOut: 0.1, scrollSpeed: 2000)
        let font = NSFont.systemFont(ofSize: 13)
        let long = "Which database should the cache use?"
        let width = ceil((long as NSString).size(withAttributes: [.font: font]).width)

        let ticker = TabAttentionTickerView()
        let window = offscreen(ticker, size: NSSize(width: 150, height: 28))
        defer { window.orderOut(nil); window.contentView = nil }
        var finished = 0
        ticker.onFinished = { finished += 1 }
        ticker.show(text: long, font: font, color: .black, timing: timing)
        ticker.layoutSubtreeIfNeeded()

        let distance = try XCTUnwrap(ticker.scrollDistance, "longer than its room: it scrolls")
        XCTAssertEqual(distance, width + TabAttention.scrollGap, accuracy: 0.5)
        let scroll = try XCTUnwrap(ticker.track.animation(forKey: TabAttentionTickerView.animationKey) as? CABasicAnimation)
        XCTAssertEqual(scroll.keyPath, "sublayerTransform.translation.x")
        XCTAssertEqual(try XCTUnwrap(scroll.toValue as? CGFloat), -distance, accuracy: 0.5, "once round: the next copy ends where the first began")
        XCTAssertEqual(scroll.duration, Double(distance) / 2000, accuracy: 0.001)
        XCTAssertEqual(ticker.lines[0].frame.minX, 0, accuracy: 0.01)
        XCTAssertEqual(ticker.lines[1].frame.minX, distance, accuracy: 0.5)
        XCTAssertFalse(ticker.lines[1].isHidden)
        XCTAssertEqual(ticker.lines[0].string as? String, long)
        XCTAssertEqual(ticker.duration, 0.1 + Double(distance) / 2000 + 0.1, accuracy: 0.001)
        XCTAssertEqual(finished, 0)
        pump(ticker.duration + 0.25)
        XCTAssertEqual(finished, 1, "it says when the message's turn is over")

        ticker.show(text: "Allow edit?", font: font, color: .black, timing: timing)
        ticker.layoutSubtreeIfNeeded()
        XCTAssertNil(ticker.scrollDistance, "it fits: it rests")
        XCTAssertNil(ticker.track.animation(forKey: TabAttentionTickerView.animationKey))
        XCTAssertTrue(ticker.lines[1].isHidden)
        XCTAssertEqual(ticker.duration, 0.3, accuracy: 0.001)
        pump(0.55)
        XCTAssertEqual(finished, 2)
    }

    /// The message is drawn where the title is, in the title's colour.
    func testTheMessageTakesTheTitlesPlaceAndColour() throws {
        let timing = TabAttention.Timing(titleHold: 60, messageHold: 60, scrollLeadIn: 60, scrollLeadOut: 60, scrollSpeed: 34)
        func render(message: String?) throws -> NSBitmapImageRep {
            let root = TabAttentionCaption(message: message, font: .systemFont(ofSize: 13), color: .black, timing: timing) {
                Text("Hxqp").font(.system(size: 13)).foregroundStyle(.black).frame(width: 150, alignment: .leading)
            }
            .frame(width: 150, height: 28, alignment: .leading)
            .background(Color.white)
            let hosting = NSHostingView(rootView: root)
            let window = offscreen(hosting, size: NSSize(width: 150, height: 28))
            window.appearance = NSAppearance(named: .aqua)
            defer { window.orderOut(nil); window.contentView = nil }
            pump(0.5)
            hosting.layoutSubtreeIfNeeded()
            XCTAssertEqual(tickers(in: hosting).count, message == nil ? 0 : 1)
            let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            return rep
        }
        /// The rows and columns that hold ink, and the darkest pixel.
        func ink(_ rep: NSBitmapImageRep) -> (rows: ClosedRange<Int>, left: Int, darkest: CGFloat)? {
            var rows: [Int] = [], left = Int.max, darkest: CGFloat = 1
            for y in 0..<rep.pixelsHigh {
                for x in 0..<rep.pixelsWide {
                    guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                    let light = (c.redComponent + c.greenComponent + c.blueComponent) / 3
                    if light < 0.5 { rows.append(y); left = min(left, x) }
                    darkest = min(darkest, light)
                }
            }
            guard let first = rows.min(), let last = rows.max() else { return nil }
            return (first...last, left, darkest)
        }
        let title = try XCTUnwrap(ink(render(message: nil)), "the title is drawn")
        let message = try XCTUnwrap(ink(render(message: "Hxqp")), "the message is drawn in its place")
        XCTAssertEqual(message.rows.lowerBound, title.rows.lowerBound, accuracy: 2, "the same line (pixels)")
        XCTAssertEqual(message.rows.upperBound, title.rows.upperBound, accuracy: 2)
        XCTAssertEqual(message.left, title.left, accuracy: 2, "the same start")
        XCTAssertEqual(message.darkest, title.darkest, accuracy: 0.15, "the same colour")
    }

    /// The message first, then the title and the message by turns; back to the title for good
    /// once the program no longer waits.
    func testTheCaptionShowsTheMessageAndTheTitleByTurns() throws {
        final class Model: ObservableObject { @Published var message: String? = "Allow edit to main.swift?" }
        struct Row: View {
            @ObservedObject var model: Model
            let timing: TabAttention.Timing
            var body: some View {
                TabAttentionCaption(message: model.message, font: .systemFont(ofSize: 13), color: .black, timing: timing) {
                    Text("Claude Code").frame(width: 200, alignment: .leading)
                }
            }
        }
        let timing = TabAttention.Timing(titleHold: 0.6, messageHold: 0.6, scrollLeadIn: 0.1, scrollLeadOut: 0.1, scrollSpeed: 2000)
        let model = Model()
        let hosting = NSHostingView(rootView: Row(model: model, timing: timing).frame(width: 200, height: 28))
        let window = offscreen(hosting, size: NSSize(width: 200, height: 28))
        defer { window.orderOut(nil); window.contentView = nil }

        /// Whether the message shows, sampled every 50 ms for `seconds`.
        func sample(_ seconds: TimeInterval) -> [Bool] {
            var shown: [Bool] = []
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                pump(0.05)
                hosting.layoutSubtreeIfNeeded()
                shown.append(!tickers(in: hosting).isEmpty)
            }
            return shown
        }
        func changes(_ shown: [Bool]) -> Int { zip(shown, shown.dropFirst()).filter { $0 != $1 }.count }

        pump(0.25)
        hosting.layoutSubtreeIfNeeded()
        XCTAssertFalse(tickers(in: hosting).isEmpty, "the message comes first")
        let turns = sample(3.0)
        XCTAssertTrue(turns.contains(false), "the title has its turns")
        XCTAssertGreaterThanOrEqual(changes(turns), 3, "by turns: \(turns)")

        model.message = nil
        pump(0.4)
        XCTAssertFalse(sample(1.5).contains(true), "the program no longer waits: the title stays")
    }

    /// The Terminal's own sidebar, in a hidden window: the tab that asks while the user is on
    /// another shows its question in its row until it is answered; the tab on screen does not,
    /// unless its window is in the back.
    func testAWaitingTabsRowShowsItsQuestionUntilItIsAnswered() throws {
        _ = NSApplication.shared
        let suite = TestDefaults.name("fugue-tab-attention-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        let oldShell = ProcessInfo.processInfo.environment["SHELL"]; setenv("SHELL", "/bin/sh", 1)
        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults), model = window.model
        window.alphaValue = 0; window.orderBack(nil)
        defer {
            window.close()
            let done = expectation(description: "PTYs reaped")
            PTYShutdown.shared.whenFinished { done.fulfill() }; wait(for: [done], timeout: 5)
            defaults.removeTestSuite(named: suite)
            if let oldShell { setenv("SHELL", oldShell, 1) } else { unsetenv("SHELL") }
        }
        model.tabStyle = .left
        let first = try XCTUnwrap(model.focusedPane)
        // The pane's shell must not change its statuses mid-test.
        first.detachPTYReadForTesting()
        let firstTab = try XCTUnwrap(model.selectedTab)
        model.newTab(cwd: "/tmp")
        XCTAssertNotEqual(model.selectedTab, firstTab)
        model.updateWindowActivity(active: true)
        let root = try XCTUnwrap(window.contentView?.superview)
        func report(_ text: String) {
            let bytes = Array("\u{1b}]7501;\(text)\u{7}".utf8)
            tc_terminal_write(first.engine, bytes, bytes.count)
        }
        func settle(until condition: () -> Bool) {
            let deadline = Date().addingTimeInterval(5)
            while !condition(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)); root.layoutSubtreeIfNeeded() }
        }
        func shown() -> [String] { tickers(in: root).compactMap { $0.lines[0].string as? String } }
        pump(0.3)
        XCTAssertEqual(shown(), [], "nothing waits")

        // "Which database should the cache use?", asked out of view.
        report("state=blocked:kind=question:id=probe:app=probe:msg=V2hpY2ggZGF0YWJhc2Ugc2hvdWxkIHRoZSBjYWNoZSB1c2U/")
        settle { !shown().isEmpty }
        XCTAssertEqual(first.tabAttention?.state, 3)
        XCTAssertEqual(first.tabAttention?.message, "Which database should the cache use?")
        XCTAssertTrue(model.bouncesTabIcons && model.motionEnabled, "the default: tabs ask")
        XCTAssertEqual(shown(), ["Which database should the cache use?"], "the row shows the question")

        // The user goes to it: they are looking at the question itself.
        model.selectTab(firstTab)
        settle { shown().isEmpty }
        XCTAssertEqual(shown(), [], "the tab on screen keeps its title")
        // Its window goes to the back (the reference app keeps asking there).
        model.updateWindowActivity(active: false)
        settle { !shown().isEmpty }
        XCTAssertEqual(shown(), ["Which database should the cache use?"], "the selected tab of a window in the back asks again")

        // Answered: the program works again.
        report("state=working:id=probe:app=probe")
        settle { shown().isEmpty }
        XCTAssertEqual(shown(), [], "answered: the title alone")

        // A tab that finished never shows a message.
        report("state=done:id=probe:app=probe:msg=V2hpY2ggZGF0YWJhc2Ugc2hvdWxkIHRoZSBjYWNoZSB1c2U/")
        pump(0.5)
        XCTAssertEqual(shown(), [], "done is not a wait")

        // Its dot: blue for a report that finished, red for one that failed (out of view again).
        model.updateWindowActivity(active: true)
        model.selectTab(try XCTUnwrap(model.tabs.last?.id))
        func dotPixels() throws -> (red: Int, blue: Int) {
            pump(0.4); root.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(root.bitmapImageRepForCachingDisplay(in: root.bounds))
            root.cacheDisplay(in: root.bounds, to: bitmap)
            var red = 0, blue = 0
            // The sidebar's rows, below the toolbar's eye.
            for y in (bitmap.pixelsHigh / 10)..<(bitmap.pixelsHigh / 2) {
                for x in 0..<min(bitmap.pixelsWide, 400) {
                    var p = [Int](repeating: 0, count: 4); bitmap.getPixel(&p, atX: x, y: y)
                    if p[0] > 170, p[1] < 110, p[0] - p[2] > 80 { red += 1 }
                    if p[2] > 170, p[0] < 120, p[2] - p[0] > 80 { blue += 1 }
                }
            }
            return (red, blue)
        }
        report("state=done:id=probe2:app=probe")
        settle { first.unseenStatus?.state == 2 }
        let done = try dotPixels()
        XCTAssertGreaterThan(done.blue, 20, "an unseen Done report: the blue dot")
        XCTAssertEqual(done.red, 0)
        report("state=error:id=probe2:app=probe")
        settle { first.unseenStatus?.state == 4 }
        XCTAssertEqual(first.unseenStatus?.state, 4)
        let failed = try dotPixels()
        XCTAssertGreaterThan(failed.red, 20, "an unseen failure: the red dot")
        XCTAssertEqual(failed.blue, 0)
    }

    /// With `FUGUE_RENDER_DIR` set, saves a hidden window whose other tabs wait (a question, a
    /// permission), failed and finished out of view, with the tabs at the side and above, light
    /// and dark: `tab-attention-*.png`. Skipped otherwise.
    func testRenderWaitingTabs() throws {
        guard let dir = ProcessInfo.processInfo.environment["FUGUE_RENDER_DIR"] else { throw XCTSkip("FUGUE_RENDER_DIR not set") }
        _ = NSApplication.shared
        let suite = TestDefaults.name("fugue-tab-attention-probe-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        let oldShell = ProcessInfo.processInfo.environment["SHELL"]; setenv("SHELL", "/bin/sh", 1)
        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults), model = window.model
        window.alphaValue = 0; window.orderBack(nil)
        defer {
            window.close()
            let done = expectation(description: "PTYs reaped")
            PTYShutdown.shared.whenFinished { done.fulfill() }; wait(for: [done], timeout: 5)
            defaults.removeTestSuite(named: suite)
            if let oldShell { setenv("SHELL", oldShell, 1) } else { unsetenv("SHELL") }
        }
        var panes = [try XCTUnwrap(model.focusedPane)]
        for _ in 0..<4 { panes.append(try XCTUnwrap(model.newTab(cwd: "/tmp"))) }
        panes.forEach { $0.detachPTYReadForTesting() }
        model.updateWindowActivity(active: true)
        let reports = [
            "state=blocked:kind=question:id=probe:app=probe:msg=V2hpY2ggZGF0YWJhc2Ugc2hvdWxkIHRoZSBjYWNoZSB1c2U/",
            "state=blocked:kind=permission:id=probe:app=probe:msg=QWxsb3cgZWRpdCB0byBtYWluLnN3aWZ0Pw==",
            "state=error:id=probe:app=probe:msg=QnVpbGQgZmFpbGVk",
            "state=done:id=probe:app=probe",
        ]
        for (pane, text) in zip(panes, reports) { feed(pane, "\u{1b}]7501;\(text)\u{7}") }
        let root = try XCTUnwrap(window.contentView?.superview)
        for style in [WorkspaceTabStyle.left, .above] {
            for dark in [false, true] {
                model.tabStyle = style
                model.colorScheme = dark ? .dark : .light
                pump(0.8)
                root.layoutSubtreeIfNeeded()
                let bitmap = try XCTUnwrap(root.bitmapImageRepForCachingDisplay(in: root.bounds))
                root.cacheDisplay(in: root.bounds, to: bitmap)
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                    .write(to: URL(fileURLWithPath: dir).appendingPathComponent("tab-attention-\(style.rawValue)-\(dark ? "dark" : "light").png"))
            }
        }
    }

    /// Build 2275's red dot, sampled where the blue one is (`UnseenDotRenderProbeTests`): about
    /// (197,77,86) at the middle, (204,96,106) near the top and (190,71,80) near the bottom of
    /// the same 14 px disc (derived from a capture of an inactive window, a few units either way).
    func testTheFailedDotMatchesBaselineCapture() throws {
        let bg = Color(.sRGB, red: 241 / 255, green: 238 / 255, blue: 245 / 255)
        let renderer = ImageRenderer(content: UnseenReportDot(dark: false, failed: true).frame(width: 15, height: 15).background(bg))
        renderer.scale = 2
        let rep = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(renderer.nsImage?.tiffRepresentation)))
        func rgb(_ x: Int, _ y: Int) -> [Int] {
            var p = [Int](repeating: 0, count: 4); rep.getPixel(&p, atX: x, y: y); return Array(p.prefix(3))
        }
        func near(_ x: Int, _ y: Int, _ expected: [Int], _ tolerance: Int, _ what: String) {
            let got = rgb(x, y)
            XCTAssertTrue(zip(got, expected).allSatisfy { abs($0 - $1) <= tolerance }, "\(what): \(got) vs the reference app \(expected)")
        }
        XCTAssertEqual((0..<30).filter { let p = rgb($0, 15); return p[0] - p[2] > 45 }.count, 14, "a 7 pt disc")
        near(15, 15, [197, 77, 86], 8, "middle")
        near(15, 10, [204, 96, 106], 10, "upper")
        near(15, 19, [190, 71, 80], 8, "lower")
        near(15 - 9, 15, [255, 255, 255], 3, "rim, left")
    }

    func testAFailedReportsDotIsRedAndTheOthersStayBlue() throws {
        func centre(failed: Bool, dark: Bool) throws -> NSColor {
            let renderer = ImageRenderer(content: UnseenReportDot(dark: dark, failed: failed).padding(4))
            renderer.scale = 2
            let rep = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
            return try XCTUnwrap(rep.colorAt(x: rep.pixelsWide / 2, y: rep.pixelsHigh / 2)?.usingColorSpace(.sRGB))
        }
        for dark in [false, true] {
            let red = try centre(failed: true, dark: dark)
            XCTAssertGreaterThan(red.redComponent, red.blueComponent + 0.3, "a failure's dot is red (dark: \(dark))")
            XCTAssertGreaterThan(red.redComponent, red.greenComponent + 0.3)
            let blue = try centre(failed: false, dark: dark)
            XCTAssertGreaterThan(blue.blueComponent, blue.redComponent + 0.3, "any other report's stays blue (dark: \(dark))")
        }
    }
}
