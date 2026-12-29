import AppKit
import SwiftUI
import Vision
import XCTest
@testable import FugueDeck

/// Collapsing steps of a long tool-call run keeps the reader's place. The user expanded 4 steps
/// of a run and collapsed them again; the conversation then sat far earlier than before, at the
/// top of the long message holding the run, not 4 steps' height away (2026-12-08).
@MainActor
final class DeckCollapseInPlaceTests: XCTestCase {
    private let size = NSSize(width: 900, height: 700)
    private var shot = 0

    /// Earlier turns, then a long assistant message whose one conversation row holds a long
    /// paragraph run, nine tool calls (the middle four fold) and more text, then later turns.
    private func transcript() -> DeckStructuredTranscript {
        var turns: [DeckTranscriptTurn] = []
        for idx in 0..<6 {
            let body = (0..<(3 + idx % 4)).map { "earlier \(idx) line \($0): the quick brown fox jumps over the lazy dog" }
                .joined(separator: "\n\n")
            turns.append(DeckTranscriptTurn(id: "ci-\(idx)", kind: idx % 2 == 0 ? .user : .assistant, text: body))
        }
        turns.append(DeckTranscriptTurn(id: "ci-ask", kind: .user, text: "run the checks"))
        let above = (0..<28).map { "ABOVE\($0) the quick brown fox jumps over the lazy dog" }.joined(separator: "\n\n")
        var steps = [DeckTimelineStep(id: "ci-above", kind: .commentary, text: above)]
        for i in 1...9 {
            steps.append(DeckTimelineStep(
                id: "ci-tool-\(i)", kind: .tool,
                tool: DeckToolSummary(name: "Bash", detail: "echo STEPX\(i)", output: "STEPX\(i)\n", exitCode: 0, durationMs: 5)
            ))
        }
        let below = (0..<20).map { "BELOW\($0) the quick brown fox jumps over the lazy dog" }.joined(separator: "\n\n")
        steps.append(DeckTimelineStep(id: "ci-below", kind: .text, text: below))
        turns.append(DeckTranscriptTurn(id: "ci-answer", kind: .assistant, text: below, steps: steps))
        for idx in 0..<4 {
            turns.append(DeckTranscriptTurn(id: "ci-later-\(idx)", kind: idx % 2 == 0 ? .user : .assistant,
                                            text: "later \(idx): the quick brown fox jumps over the lazy dog"))
        }
        return DeckStructuredTranscript(agent_name: "Claude Code", activity: .idle, source: "track_a_claude", source_path: nil,
                                        approval: nil, turns: turns, viewport_tail: "")
    }

    private func settle(_ seconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    private struct Fixture {
        let hosting: NSView
        let window: NSWindow
        let scrollView: NSScrollView
    }

    private func host(_ store: DeckStore) throws -> Fixture {
        let hosting = NSHostingView(rootView: DeckConversationView(store: store, palette: .dark))
        hosting.frame = NSRect(origin: .zero, size: size)
        // Off screen but ordered in, so it takes `sendEvent` clicks without showing anything.
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30_000, y: -30_000), size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        window.orderFrontRegardless()
        settle(1.5)
        var found: [NSScrollView] = []
        func walk(_ view: NSView) {
            if let sv = view as? NSScrollView { found.append(sv) }
            view.subviews.forEach(walk)
        }
        walk(hosting)
        let sv = try XCTUnwrap(found.max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height })
        return Fixture(hosting: hosting, window: window, scrollView: sv)
    }

    /// Lines of text on screen, with frames in points from the top-left corner.
    private func lines(_ view: NSView) -> [(text: String, frame: CGRect)] {
        view.displayIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return [] }
        view.cacheDisplay(in: view.bounds, to: rep)
        if let dir = ProcessInfo.processInfo.environment["FUGUE_DECK_COLLAPSE_SHOTS"], let png = rep.representation(using: .png, properties: [:]) {
            shot += 1
            try? png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("collapse-\(shot).png"))
        }
        guard let image = rep.cgImage else { return [] }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        try? VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        let bounds = view.bounds
        return (request.results ?? []).compactMap { observation in
            guard let text = observation.topCandidates(1).first?.string else { return nil }
            let box = observation.boundingBox
            return (text, CGRect(x: box.minX * bounds.width, y: (1 - box.maxY) * bounds.height,
                                 width: box.width * bounds.width, height: box.height * bounds.height))
        }
    }

    private func top(of marker: String, in found: [(text: String, frame: CGRect)]) -> CGFloat? {
        found.first { $0.text.replacingOccurrences(of: " ", with: "").contains(marker) }?.frame.minY
    }

    /// Scrolls so `marker` sits `y` points below the viewport top.
    private func scroll(_ f: Fixture, marker: String, toY y: CGFloat) throws {
        for _ in 0..<12 {
            guard let now = top(of: marker, in: lines(f.hosting)) else {
                // Not on screen yet: walk up from the end until it is.
                var origin = f.scrollView.contentView.bounds.origin
                origin.y += f.scrollView.documentView?.isFlipped == false ? 400 : -400
                f.scrollView.contentView.scroll(to: origin)
                f.scrollView.reflectScrolledClipView(f.scrollView.contentView)
                settle(0.4)
                continue
            }
            let delta = now - y
            guard abs(delta) > 1 else { return }
            var origin = f.scrollView.contentView.bounds.origin
            origin.y += f.scrollView.documentView?.isFlipped == false ? -delta : delta
            f.scrollView.contentView.scroll(to: origin)
            f.scrollView.reflectScrolledClipView(f.scrollView.contentView)
            settle(0.4)
        }
    }

    /// Clicks the accent-coloured text on screen nearest `nearY` (points from the top): the
    /// run's "展开其余 N 步" / "收起中间 N 步" button.
    private func clickAccentButton(_ f: Fixture, nearY: CGFloat) throws {
        f.hosting.displayIfNeeded()
        let rep = try XCTUnwrap(f.hosting.bitmapImageRepForCachingDisplay(in: f.hosting.bounds))
        f.hosting.cacheDisplay(in: f.hosting.bounds, to: rep)
        let scale = CGFloat(rep.pixelsWide) / f.hosting.bounds.width
        // Rows of accent pixels, grouped into bands; the band nearest `nearY` is the button.
        var bands: [(minY: Int, maxY: Int, xs: [Int])] = []
        for y in 0..<rep.pixelsHigh {
            var xs: [Int] = []
            for x in stride(from: 0, to: rep.pixelsWide * 2 / 3, by: 1) {
                guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if c.blueComponent - c.redComponent > 0.35, c.blueComponent - c.greenComponent > 0.15, c.alphaComponent > 0.5 { xs.append(x) }
            }
            guard xs.count > 2 else { continue }
            if let last = bands.last, y - last.maxY <= 3 {
                bands[bands.count - 1] = (last.minY, y, last.xs + xs)
            } else {
                bands.append((y, y, xs))
            }
        }
        let band = try XCTUnwrap(bands.filter { $0.xs.count > 20 }.min {
            abs(CGFloat($0.minY + $0.maxY) / 2 / scale - nearY) < abs(CGFloat($1.minY + $1.maxY) / 2 / scale - nearY)
        }, "the button is on screen")
        let px = CGFloat(band.xs.reduce(0, +)) / CGFloat(band.xs.count) / scale
        let py = CGFloat(band.minY + band.maxY) / 2 / scale
        let point = f.hosting.convert(NSPoint(x: px, y: f.hosting.isFlipped ? py : f.hosting.bounds.height - py), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: f.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
            f.window.sendEvent(event)
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
    }

    private func makeStore() -> DeckStore {
        let store = DeckStore(autoStart: false)
        store.loadDemoShowcase()
        let key = DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: "collapse")
        store.appServerTranscripts[key] = transcript()
        store.selectAppServerThread(provider: .codex, threadID: "collapse")
        return store
    }

    /// The run in the middle of the screen, its message's top far above it: expanding and
    /// collapsing the four folded steps leaves the run's first step and the text above it
    /// where they were, at once and over the next moments.
    func testCollapsingFoldedStepsKeepsTheRunWhereItIs() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let store = makeStore()
        let f = try host(store)
        defer { f.window.orderOut(nil); f.window.contentView = nil }

        try scroll(f, marker: "STEPX1", toY: 250)
        let start = lines(f.hosting)
        let headBefore = try XCTUnwrap(top(of: "STEPX1", in: start), "the run's first step is on screen")
        let aboveBefore = try XCTUnwrap(top(of: "ABOVE27", in: start), "the text above the run is on screen")
        XCTAssertNil(top(of: "STEPX4", in: start), "the middle steps start folded")

        // 展开其余 4 步: under the third step.
        let thirdTop = try XCTUnwrap(top(of: "STEPX3", in: start))
        try clickAccentButton(f, nearY: thirdTop + 26)
        settle(0.8)
        let opened = lines(f.hosting)
        XCTAssertNotNil(top(of: "STEPX5", in: opened), "the middle steps opened")
        XCTAssertEqual(try XCTUnwrap(top(of: "STEPX1", in: opened)), headBefore, accuracy: 1, "expanding moved the run")

        // 收起中间 4 步: under the seventh step.
        let seventhTop = try XCTUnwrap(top(of: "STEPX7", in: opened), "the last folding step is on screen")
        try clickAccentButton(f, nearY: seventhTop + 26)
        for moment in [0.05, 0.3, 0.8] {
            settle(moment)
            let now = lines(f.hosting)
            XCTAssertNil(top(of: "STEPX5", in: now), "the middle steps folded again")
            XCTAssertEqual(try XCTUnwrap(top(of: "STEPX1", in: now), "the run's first step is still on screen"), headBefore,
                           accuracy: 1, "collapsing moved the run (after \(moment) s)")
            XCTAssertEqual(try XCTUnwrap(top(of: "ABOVE27", in: now)), aboveBefore, accuracy: 1, "collapsing moved the text above")
        }
    }

    /// Read past the run's start, the collapse button low on screen: collapsing keeps the button
    /// and what follows the run under the pointer, the folded steps go away above.
    func testCollapsingFromBelowKeepsTheButtonUnderThePointer() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let store = makeStore()
        let f = try host(store)
        defer { f.window.orderOut(nil); f.window.contentView = nil }

        try scroll(f, marker: "STEPX3", toY: 300)
        try clickAccentButton(f, nearY: 326)
        settle(0.8)
        // The run's first steps above the viewport, the button low on screen.
        try scroll(f, marker: "STEPX7", toY: 40)
        let opened = lines(f.hosting)
        XCTAssertNil(top(of: "STEPX2", in: opened), "the run's start is above the viewport")
        let tailBefore = try XCTUnwrap(top(of: "STEPX8", in: opened))
        let belowBefore = try XCTUnwrap(top(of: "BELOW3", in: opened))
        let seventhTop = try XCTUnwrap(top(of: "STEPX7", in: opened))
        try clickAccentButton(f, nearY: seventhTop + 26)
        for moment in [0.05, 0.3, 0.8] {
            settle(moment)
            let now = lines(f.hosting)
            XCTAssertNil(top(of: "STEPX5", in: now), "the middle steps folded again")
            XCTAssertEqual(try XCTUnwrap(top(of: "STEPX8", in: now), "the step after the button is still on screen"), tailBefore,
                           accuracy: 1, "collapsing moved what follows the button (after \(moment) s)")
            XCTAssertEqual(try XCTUnwrap(top(of: "BELOW3", in: now)), belowBefore, accuracy: 1, "collapsing moved the text below")
        }
    }

    /// A shell call that changed a file opens by itself, to show its diff. A long script in it
    /// shows its first lines; opening the rest and folding it again leaves it where it is.
    func testALongCommandShowsItsFirstLinesUntilAsked() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let store = DeckStore(autoStart: false)
        store.loadDemoShowcase()
        let key = DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: "command")
        var turns = transcript().turns
        let script = (["python3 - <<'PY'"] + (1...24).map { "print('SCRIPT\($0)X')" } + ["PY"]).joined(separator: "\n")
        let change = DeckToolFileChange(path: "notes.txt", status: .modified,
                                        hunks: [.init(oldStart: 1, newStart: 1, lines: ["-old", "+new"])])
        let at = try XCTUnwrap(turns.firstIndex { $0.id == "ci-answer" })
        turns[at] = DeckTranscriptTurn(id: "ci-answer", kind: .assistant, text: "", steps: [
            DeckTimelineStep(id: "cmd-above", kind: .commentary, text: (0..<20).map { "ABOVE\($0) the quick brown fox" }.joined(separator: "\n\n")),
            DeckTimelineStep(id: "cmd-tool", kind: .tool,
                             tool: DeckToolSummary(name: "Bash", detail: script, fileChanges: [change])),
            DeckTimelineStep(id: "cmd-below", kind: .text, text: (0..<20).map { "BELOW\($0) the quick brown fox" }.joined(separator: "\n\n")),
        ])
        store.appServerTranscripts[key] = DeckStructuredTranscript(
            agent_name: "Claude Code", activity: .idle, source: "track_a_claude", source_path: nil,
            approval: nil, turns: turns, viewport_tail: "")
        store.selectAppServerThread(provider: .codex, threadID: "command")
        let f = try host(store)
        defer { f.window.orderOut(nil); f.window.contentView = nil }

        try scroll(f, marker: "SCRIPT1X", toY: 200)
        let folded = lines(f.hosting)
        let head = try XCTUnwrap(top(of: "SCRIPT1X", in: folded), "the script's start is on screen")
        let above = try XCTUnwrap(top(of: "ABOVE19", in: folded))
        let last = try XCTUnwrap(top(of: "SCRIPT5X", in: folded), "six lines show")
        XCTAssertNil(top(of: "SCRIPT6X", in: folded), "the rest is folded")
        XCTAssertLessThan(try XCTUnwrap(top(of: "BELOW3", in: folded), "what follows the call is near"), last + 200)

        try clickAccentButton(f, nearY: last + 28)
        settle(0.8)
        let opened = lines(f.hosting)
        XCTAssertNotNil(top(of: "SCRIPT24X", in: opened), "the whole script shows")
        XCTAssertEqual(try XCTUnwrap(top(of: "SCRIPT1X", in: opened)), head, accuracy: 1, "opening moved the script")

        let end = try XCTUnwrap(top(of: "SCRIPT24X", in: opened))
        try clickAccentButton(f, nearY: end + 45)
        settle(0.8)
        let closed = lines(f.hosting)
        XCTAssertNil(top(of: "SCRIPT6X", in: closed), "the script folded again")
        XCTAssertEqual(try XCTUnwrap(top(of: "SCRIPT1X", in: closed)), head, accuracy: 1, "folding moved the script")
        XCTAssertEqual(try XCTUnwrap(top(of: "ABOVE19", in: closed)), above, accuracy: 1, "folding moved the text above")

        // Read down to its end, the first lines above the screen: what follows the button stays.
        try clickAccentButton(f, nearY: last + 28)
        settle(0.8)
        try scroll(f, marker: "SCRIPT21X", toY: 80)
        let read = lines(f.hosting)
        XCTAssertNil(top(of: "SCRIPT12X", in: read))
        let below = try XCTUnwrap(top(of: "BELOW3", in: read))
        try clickAccentButton(f, nearY: try XCTUnwrap(top(of: "SCRIPT24X", in: read)) + 45)
        settle(0.8)
        let after = lines(f.hosting)
        XCTAssertNil(top(of: "SCRIPT21X", in: after), "the script folded again")
        XCTAssertEqual(try XCTUnwrap(top(of: "BELOW3", in: after)), below, accuracy: 1, "folding moved the text below")
    }

    /// Once the row has shrunk, the viewport goes up by exactly the height that folded.
    func testTheViewportGoesUpByWhatFolded() {
        let collapse = DeckPendingCollapse(rowID: "r", offset: 800, rowHeight: 2000, until: Date().addingTimeInterval(1))
        XCTAssertNil(collapse.readerOffset(newRowHeight: 2000), "nothing folded yet")
        XCTAssertNil(collapse.readerOffset(newRowHeight: 2100), "the row grew")
        XCTAssertEqual(collapse.readerOffset(newRowHeight: 1600), 400)
        XCTAssertEqual(collapse.readerOffset(newRowHeight: 600), -600, "the row's top comes below the viewport top")
    }
}
