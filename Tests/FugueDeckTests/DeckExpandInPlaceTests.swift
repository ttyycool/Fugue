import AppKit
import SwiftUI
import Vision
import XCTest
@testable import FugueDeck

/// Opening a tool call's output in a conversation row: the call and everything above it stay
/// where they are on screen, through the animation as well as after it, and what follows moves
/// down as the output opens.
@MainActor
final class DeckExpandInPlaceTests: XCTestCase {
    private let size = NSSize(width: 900, height: 700)

    private func transcript(linesAfter: Int) -> DeckStructuredTranscript {
        var turns: [DeckTranscriptTurn] = []
        for idx in 0..<6 {
            let body = (0..<(3 + idx % 4)).map { "earlier \(idx) line \($0): the quick brown fox jumps over the lazy dog" }
                .joined(separator: "\n\n")
            turns.append(DeckTranscriptTurn(id: "ex-\(idx)", kind: idx % 2 == 0 ? .user : .assistant, text: body))
        }
        turns.append(DeckTranscriptTurn(id: "ex-ask", kind: .user, text: "look at the file"))
        let above = (0..<12).map { "ABOVE\($0) the quick brown fox jumps over the lazy dog" }.joined(separator: "\n\n")
        let output = (0..<12).map { "OUTLINE\($0) some file content" }.joined(separator: "\n")
        let steps = [
            DeckTimelineStep(id: "ex-above", kind: .commentary, text: above),
            DeckTimelineStep(id: "ex-tool", kind: .tool,
                             tool: DeckToolSummary(name: "Grep", detail: "TOOLHEAD pattern", output: output, exitCode: 0, durationMs: 5)),
            DeckTimelineStep(id: "ex-below", kind: .text, text: (0..<linesAfter).map { $0 == 0 ? "AFTERTEXT the quick brown fox" : "BELOW\($0) the quick brown fox" }.joined(separator: "\n\n")),
        ]
        turns.append(DeckTranscriptTurn(id: "ex-answer", kind: .assistant, text: "", steps: steps))
        turns.append(DeckTranscriptTurn(id: "ex-later", kind: .user, text: "LATERTURN thanks"))
        return DeckStructuredTranscript(agent_name: "Claude Code", activity: .idle, source: "track_a_claude", source_path: nil,
                                        approval: nil, turns: turns, viewport_tail: "")
    }

    private func settle(_ seconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.004)) }
    }

    private struct Fixture {
        let hosting: NSView
        let window: NSWindow
        let scrollView: NSScrollView
    }

    private func host(linesAfter: Int) throws -> Fixture {
        NSApplication.shared.setActivationPolicy(.accessory)
        let store = DeckStore(autoStart: false)
        store.loadDemoShowcase()
        let key = DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: "expand")
        store.appServerTranscripts[key] = transcript(linesAfter: linesAfter)
        store.selectAppServerThread(provider: .codex, threadID: "expand")
        let hosting = NSHostingView(rootView: DeckConversationView(store: store, palette: .dark))
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30_000, y: -30_000), size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        window.orderFrontRegardless()
        addTeardownBlock { @MainActor in window.orderOut(nil); window.contentView = nil }
        settle(3.0)
        var found: [NSScrollView] = []
        func walk(_ view: NSView) {
            if let sv = view as? NSScrollView { found.append(sv) }
            view.subviews.forEach(walk)
        }
        walk(hosting)
        let sv = try XCTUnwrap(found.max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height })
        return Fixture(hosting: hosting, window: window, scrollView: sv)
    }

    private func snapshot(_ view: NSView) -> CGImage? {
        view.displayIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep.cgImage
    }

    /// Lines of text in the image, with frames in points from the top-left corner.
    private func lines(_ image: CGImage) -> [(text: String, frame: CGRect)] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        try? VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        return (request.results ?? []).compactMap { observation in
            guard let text = observation.topCandidates(1).first?.string else { return nil }
            let box = observation.boundingBox
            return (text, CGRect(x: box.minX * size.width, y: (1 - box.maxY) * size.height,
                                 width: box.width * size.width, height: box.height * size.height))
        }
    }

    private func top(of marker: String, in found: [(text: String, frame: CGRect)]) -> CGFloat? {
        found.first { $0.text.replacingOccurrences(of: " ", with: "").contains(marker) }?.frame.minY
    }

    private func frame(of marker: String, in found: [(text: String, frame: CGRect)]) -> CGRect? {
        found.first { $0.text.replacingOccurrences(of: " ", with: "").contains(marker) }?.frame
    }

    private func scroll(_ f: Fixture, marker: String, toY y: CGFloat) throws {
        for _ in 0..<12 {
            guard let image = snapshot(f.hosting), let now = top(of: marker, in: lines(image)) else {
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

    private func click(_ f: Fixture, at pointFromTop: CGPoint) throws {
        let local = NSPoint(x: pointFromTop.x, y: f.hosting.isFlipped ? pointFromTop.y : f.hosting.bounds.height - pointFromTop.y)
        let point = f.hosting.convert(local, to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: f.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
            f.window.sendEvent(event)
        }
    }

    /// Clicks the call's line at `headerY` and records the screen through the animation.
    private func expandAndRecord(_ f: Fixture, header: CGRect) throws -> [(t: TimeInterval, found: [(text: String, frame: CGRect)])] {
        let start = Date()
        try click(f, at: CGPoint(x: header.midX, y: header.midY))
        var images: [(TimeInterval, CGImage)] = []
        while Date().timeIntervalSince(start) < DeckConversationListView.growthDuration + 0.3 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.004))
            if let image = snapshot(f.hosting) { images.append((Date().timeIntervalSince(start), image)) }
        }
        settle(0.3)
        if let image = snapshot(f.hosting) { images.append((Date().timeIntervalSince(start), image)) }
        return images.map { ($0.0, lines($0.1)) }
    }

    private func report(_ frames: [(t: TimeInterval, found: [(text: String, frame: CGRect)])]) -> String {
        frames.map { frame in
            let cols = ["ABOVE11", "TOOLHEAD", "OUTLINE", "AFTERTEXT", "LATERTURN"].map { m in
                top(of: m, in: frame.found).map { "\(m)=\(Int($0))" } ?? "\(m)=-"
            }
            return String(format: "%.3f ", frame.t) + cols.joined(separator: " ")
        }.joined(separator: "\n")
    }

    /// The call in the middle of the screen: it and the text above it never move; what follows
    /// it only moves down.
    func testOpeningACallKeepsItAndWhatIsAboveItStill() throws {
        // Slower than in use, so that frames in the middle of it are seen.
        let duration = DeckConversationListView.growthDuration
        DeckConversationListView.growthDuration = 0.8
        defer { DeckConversationListView.growthDuration = duration }
        let f = try host(linesAfter: 30)
        try scroll(f, marker: "TOOLHEAD", toY: 300)
        let before = lines(try XCTUnwrap(snapshot(f.hosting)))
        let header = try XCTUnwrap(frame(of: "TOOLHEAD", in: before), "the call is on screen")
        let above = try XCTUnwrap(top(of: "ABOVE11", in: before), "the text above it is on screen")
        let below = try XCTUnwrap(top(of: "AFTERTEXT", in: before), "the text after it is on screen")
        XCTAssertNil(top(of: "OUTLINE", in: before), "the output starts closed")

        let frames = try expandAndRecord(f, header: header)
        let trace = report(frames)
        print("expand trace (middle):\n\(trace)")
        XCTAssertNotNil(top(of: "OUTLINE", in: frames.last!.found), "the output opened\n\(trace)")
        var lastBelow = below
        let finalBelow = top(of: "AFTERTEXT", in: frames.last!.found) ?? .infinity
        XCTAssertGreaterThan(finalBelow, below + 200, "what follows moved down by the output's height\n\(trace)")
        XCTAssertTrue(frames.contains { frame in top(of: "AFTERTEXT", in: frame.found).map { $0 > below + 20 && $0 < finalBelow - 20 } ?? false },
                      "what follows moved down gradually, not at once\n\(trace)")
        for frame in frames {
            if let y = top(of: "TOOLHEAD", in: frame.found) {
                XCTAssertEqual(y, header.minY, accuracy: 2, "the call stayed where it was at \(frame.t)\n\(trace)")
            }
            if let y = top(of: "ABOVE11", in: frame.found) {
                XCTAssertEqual(y, above, accuracy: 2, "the text above stayed where it was at \(frame.t)\n\(trace)")
            }
            if let y = top(of: "AFTERTEXT", in: frame.found) {
                XCTAssertGreaterThanOrEqual(y, lastBelow - 2, "what follows only moves down, at \(frame.t)\n\(trace)")
                lastBelow = y
            }
        }
    }

    /// At the end of the conversation (following it): opening the call near the bottom keeps the
    /// call where it is instead of following the new end.
    func testOpeningACallAtTheEndKeepsItStill() throws {
        let f = try host(linesAfter: 2)
        let before = lines(try XCTUnwrap(snapshot(f.hosting)))
        let header = try XCTUnwrap(frame(of: "TOOLHEAD", in: before), "the call is on screen at the end")
        let above = top(of: "ABOVE11", in: before)
        let frames = try expandAndRecord(f, header: header)
        let trace = report(frames)
        print("expand trace (end):\n\(trace)")
        XCTAssertNotNil(top(of: "OUTLINE", in: frames.last!.found), "the output opened\n\(trace)")
        for frame in frames {
            if let y = top(of: "TOOLHEAD", in: frame.found) {
                XCTAssertEqual(y, header.minY, accuracy: 2, "the call stayed where it was at \(frame.t)\n\(trace)")
            }
            if let above, let y = top(of: "ABOVE11", in: frame.found) {
                XCTAssertEqual(y, above, accuracy: 2, "the text above stayed where it was at \(frame.t)\n\(trace)")
            }
        }
    }
}
