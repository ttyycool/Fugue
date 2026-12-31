import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// Selecting text across paragraphs and messages of a conversation and copying it whole
/// (user report: "无法跨段落选择文字整体复制"). Each paragraph was its own SwiftUI `Text` with
/// its own selection, so a drag stopped at the paragraph's end.
///
/// The drags are real mouse events through `NSApp.sendEvent` in a window far off every display;
/// the copy goes through the responder chain (and ⌘C as a key equivalent). The user's clipboard
/// is put back as it was after each test.
@MainActor
final class DeckMessageSelectionTests: XCTestCase {
    private var savedPasteboard: [NSPasteboardItem] = []

    override func setUp() async throws {
        try await super.setUp()
        guard #available(macOS 15.0, *) else { throw XCTSkip("cross-paragraph selection needs macOS 15") }
        savedPasteboard = (NSPasteboard.general.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for type in item.types {
                if let data = item.data(forType: type) { copy.setData(data, forType: type) }
            }
            return copy
        }
    }

    override func tearDown() async throws {
        NSPasteboard.general.clearContents()
        if !savedPasteboard.isEmpty { NSPasteboard.general.writeObjects(savedPasteboard) }
        try await super.tearDown()
    }

    @MainActor private struct Harness {
        let window: NSWindow
        let hosting: NSView
        let host: DeckMessageSelectionHostView
        let selection: DeckMessageSelection
        let store: DeckStore

        func pump(_ seconds: TimeInterval) {
            RunLoop.main.run(until: Date().addingTimeInterval(seconds))
        }

        /// The registered texts on screen whose string contains `text`.
        func entry(containing text: String) throws -> DeckMessageTextEntry {
            let found = selection.liveEntries.first { $0.text.contains(text) }
            return try XCTUnwrap(found, "a text containing \(text)")
        }

        /// A window point at a fraction of a text's frame.
        func point(in entry: DeckMessageTextEntry, x: CGFloat, y: CGFloat) throws -> NSPoint {
            let entryFrame = entry.frame
            let frame = try XCTUnwrap(entryFrame)
            let local = NSPoint(x: frame.minX + frame.width * x, y: frame.minY + frame.height * y)
            return host.convert(local, to: nil)
        }

        func send(_ type: NSEvent.EventType, at point: NSPoint, clickCount: Int = 1, flags: NSEvent.ModifierFlags = []) throws {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: clickCount, pressure: 1
            ))
            NSApp.sendEvent(event)
            pump(0.02)
        }

        /// Presses at `from`, moves in steps to `to`, releases there.
        func drag(from: NSPoint, to: NSPoint) throws {
            try send(.leftMouseDown, at: from)
            for step in 1...8 {
                let t = CGFloat(step) / 8
                try send(.leftMouseDragged, at: NSPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t))
            }
            try send(.leftMouseUp, at: to)
            pump(0.15)
        }

        /// Copies through the responder chain, as Edit > Copy does, and reads the clipboard.
        func copy() -> String? {
            NSPasteboard.general.clearContents()
            _ = window.firstResponder?.tryToPerform(#selector(NSText.copy(_:)), with: nil)
            return NSPasteboard.general.string(forType: .string)
        }
    }

    private func makeHarness(turns: [DeckTranscriptTurn], height: CGFloat = 700, overlay: DeckLightboxItem? = nil) throws -> Harness {
        NSApplication.shared.setActivationPolicy(.accessory)
        let store = DeckStore(autoStart: false)
        store.loadDemoShowcase()
        let threadID = "select-\(UUID().uuidString.prefix(6))"
        let key = DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: threadID)
        store.appServerTranscripts[key] = DeckStructuredTranscript(
            agent_name: "Codex", activity: .idle, source: "app_server", source_path: nil, approval: nil,
            turns: turns, viewport_tail: ""
        )
        store.selectAppServerThread(provider: .codex, threadID: threadID)

        let size = NSSize(width: 900, height: height)
        // As in the app: links and images open through the store, the lightbox over everything.
        let hosting = NSHostingView(rootView: ZStack {
            DeckConversationView(store: store, palette: .light)
            if let overlay {
                DeckImageLightbox(item: overlay, palette: .light, onClose: {}, onPreview: { _ in })
            }
        }
        .environment(\.openURL, OpenURLAction { url in store.openLinkInPreview(url) ? .handled : .systemAction }))
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30_000, y: -30_000), size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        window.orderFrontRegardless()
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(1.2))
        // Until the conversation is placed and shown: it is covered (and takes no clicks) while
        // it scrolls into place, which takes longer on a busy machine.
        var scrollViews: [NSScrollView] = []
        func findScrollViews(_ view: NSView) {
            if let sv = view as? NSScrollView { scrollViews.append(sv) }
            view.subviews.forEach(findScrollViews)
        }
        findScrollViews(hosting)
        let scrollView = scrollViews.max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
        var last: [CGFloat] = []
        var stable = 0
        let deadline = Date().addingTimeInterval(6)
        while stable < 6, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            let now = [scrollView?.contentView.bounds.minY ?? 0, scrollView?.documentView?.bounds.height ?? 0]
            stable = now == last ? stable + 1 : 0
            last = now
        }
        hosting.displayIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))

        var hosts: [DeckMessageSelectionHostView] = []
        func walk(_ view: NSView) {
            if let host = view as? DeckMessageSelectionHostView { hosts.append(host) }
            view.subviews.forEach(walk)
        }
        walk(hosting)
        let host = try XCTUnwrap(hosts.first, "the selection's view is behind the conversation")
        let selection = try XCTUnwrap(host.selection)
        return Harness(window: window, hosting: hosting, host: host, selection: selection, store: store)
    }

    private let firstParagraph = "Alpha paragraph opens the answer with a sentence."
    private let secondParagraph = "Beta paragraph closes it with another sentence."

    /// A drag from the first paragraph's start to the second's end selects both, and copying
    /// gives both, a blank line apart.
    func testDragAcrossTwoParagraphsCopiesBoth() throws {
        let h = try makeHarness(turns: [
            DeckTranscriptTurn(id: "u1", kind: .user, text: "Explain it"),
            DeckTranscriptTurn(id: "a1", kind: .assistant, text: "\(firstParagraph)\n\n\(secondParagraph)"),
        ])
        defer { h.window.orderOut(nil) }
        let first = try h.entry(containing: "Alpha paragraph")
        let second = try h.entry(containing: "Beta paragraph")
        XCTAssertNotEqual(first.key, second.key, "each paragraph is a text of its own")

        try h.drag(from: h.point(in: first, x: 0, y: 0.5), to: h.point(in: second, x: 0.999, y: 0.5))

        XCTAssertEqual(first.mark?.range, NSRange(location: 0, length: first.length), "the first paragraph is selected whole")
        XCTAssertEqual(second.mark?.range, NSRange(location: 0, length: second.length), "and the second")
        XCTAssertTrue(h.window.firstResponder === h.host, "the selection takes the focus, so Copy reaches it")
        XCTAssertEqual(h.copy(), "\(firstParagraph)\n\n\(secondParagraph)")

        // ⌘C as a key equivalent copies too.
        NSPasteboard.general.clearContents()
        let commandC = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: h.window.windowNumber, context: nil, characters: "c", charactersIgnoringModifiers: "c",
            isARepeat: false, keyCode: 8
        ))
        XCTAssertTrue(h.host.performKeyEquivalent(with: commandC))
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "\(firstParagraph)\n\n\(secondParagraph)")
    }

    /// The highlight is drawn under both paragraphs, in the selection colour.
    func testTheSelectionIsDrawnUnderEveryParagraphItCovers() throws {
        let h = try makeHarness(turns: [
            DeckTranscriptTurn(id: "u1", kind: .user, text: "Explain it"),
            DeckTranscriptTurn(id: "a1", kind: .assistant, text: "\(firstParagraph)\n\n\(secondParagraph)"),
        ])
        defer { h.window.orderOut(nil) }
        let first = try h.entry(containing: "Alpha paragraph")
        let second = try h.entry(containing: "Beta paragraph")
        func highlightedPixels(in entry: DeckMessageTextEntry) throws -> Int {
            h.hosting.displayIfNeeded()
            let rep = try XCTUnwrap(h.hosting.bitmapImageRepForCachingDisplay(in: h.hosting.bounds))
            h.hosting.cacheDisplay(in: h.hosting.bounds, to: rep)
            let frame = try XCTUnwrap(entry.frame)
            let inWindow = h.host.convert(frame, to: nil)
            let inHosting = h.hosting.convert(inWindow, from: nil)
            let scale = CGFloat(rep.pixelsWide) / h.hosting.bounds.width
            let target = try XCTUnwrap(NSColor.selectedTextBackgroundColor.usingColorSpace(.sRGB))
            var count = 0
            let top = h.hosting.isFlipped ? inHosting.minY : h.hosting.bounds.height - inHosting.maxY
            for y in stride(from: Int(top * scale), to: Int((top + inHosting.height) * scale), by: 2) {
                for x in stride(from: Int(inHosting.minX * scale), to: Int(inHosting.maxX * scale), by: 2) {
                    guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                    if abs(c.redComponent - target.redComponent) < 0.08, abs(c.greenComponent - target.greenComponent) < 0.08,
                       abs(c.blueComponent - target.blueComponent) < 0.08 { count += 1 }
                }
            }
            return count
        }
        XCTAssertEqual(try highlightedPixels(in: first), 0, "nothing highlighted before the drag")
        try h.drag(from: h.point(in: first, x: 0, y: 0.5), to: h.point(in: second, x: 0.999, y: 0.5))
        h.pump(0.2)
        XCTAssertGreaterThan(try highlightedPixels(in: first), 100, "the first paragraph shows selected")
        XCTAssertGreaterThan(try highlightedPixels(in: second), 100, "the second paragraph shows selected")
    }

    /// From the middle of a prompt into the middle of the answer: the end of one message and the
    /// start of the next, a blank line apart. Dragging upwards selects the same.
    func testDragAcrossTwoMessagesCopiesThePartsOfBoth() throws {
        let prompt = "Please check the cache layout today"
        let answer = "The cache layout is fine as it stands."
        let h = try makeHarness(turns: [
            DeckTranscriptTurn(id: "u1", kind: .user, text: prompt),
            DeckTranscriptTurn(id: "a1", kind: .assistant, text: answer),
        ])
        defer { h.window.orderOut(nil) }
        let promptText = try h.entry(containing: "Please check")
        let answerText = try h.entry(containing: "The cache layout")
        XCTAssertNotEqual(promptText.messageID, answerText.messageID)

        try h.drag(from: h.point(in: promptText, x: 0.5, y: 0.5), to: h.point(in: answerText, x: 0.5, y: 0.5))
        let copied = try XCTUnwrap(h.copy())
        let parts = copied.components(separatedBy: "\n\n")
        XCTAssertEqual(parts.count, 2, "two messages, a blank line apart: \(copied)")
        XCTAssertTrue(prompt.hasSuffix(parts[0]) && parts[0].count > 4 && parts[0].count < prompt.count, "the end of the prompt: \(parts[0])")
        XCTAssertTrue(answer.hasPrefix(parts[1]) && parts[1].count > 4 && parts[1].count < answer.count, "the start of the answer: \(parts[1])")

        try h.drag(from: h.point(in: answerText, x: 0.5, y: 0.5), to: h.point(in: promptText, x: 0.5, y: 0.5))
        XCTAssertEqual(h.copy(), copied, "dragging upwards selects the same")
    }

    /// Lists keep their bullets and numbers, code blocks are fenced, and a drag that starts in
    /// the space between two paragraphs is not a selection.
    func testCopiedTextKeepsListsAndFencesCodeBlocks() throws {
        let markdown = """
        Intro line before the list.

        - first bullet item
        - second bullet item

        1. numbered one
        2. numbered two

        ```swift
        let x = 1
        print(x)
        ```

        Closing line after the code.
        """
        let h = try makeHarness(turns: [
            DeckTranscriptTurn(id: "u1", kind: .user, text: "Show me"),
            DeckTranscriptTurn(id: "a1", kind: .assistant, text: markdown),
        ], height: 900)
        defer { h.window.orderOut(nil) }
        let intro = try h.entry(containing: "Intro line")
        let closing = try h.entry(containing: "Closing line")
        try h.drag(from: h.point(in: intro, x: 0, y: 0.5), to: h.point(in: closing, x: 0.999, y: 0.5))
        if let dir = ProcessInfo.processInfo.environment["FUGUE_DECK_RENDER_DIR"] {
            h.hosting.displayIfNeeded()
            if let rep = h.hosting.bitmapImageRepForCachingDisplay(in: h.hosting.bounds) {
                h.hosting.cacheDisplay(in: h.hosting.bounds, to: rep)
                try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("selection-markdown.png"))
            }
        }
        XCTAssertEqual(h.copy(), """
        Intro line before the list.

        - first bullet item
        - second bullet item

        1. numbered one
        2. numbered two

        ```swift
        let x = 1
        print(x)
        ```

        Closing line after the code.
        """)

        // Inside the code block alone: the code as it is, no fence.
        let code = try h.entry(containing: "let x = 1")
        try h.drag(from: h.point(in: code, x: 0, y: 0.25), to: h.point(in: code, x: 0.999, y: 0.75))
        XCTAssertEqual(h.copy(), "let x = 1\nprint(x)")
    }

    /// A double click selects a word; a click elsewhere clears the selection.
    func testDoubleClickSelectsAWordAndAClickOffTheTextClears() throws {
        let h = try makeHarness(turns: [
            DeckTranscriptTurn(id: "u1", kind: .user, text: "Explain it"),
            DeckTranscriptTurn(id: "a1", kind: .assistant, text: "\(firstParagraph)\n\n\(secondParagraph)"),
        ])
        defer { h.window.orderOut(nil) }
        let first = try h.entry(containing: "Alpha paragraph")
        let point = try h.point(in: first, x: 0.02, y: 0.5)
        try h.send(.leftMouseDown, at: point, clickCount: 2)
        try h.send(.leftMouseUp, at: point, clickCount: 2)
        h.pump(0.1)
        XCTAssertEqual(h.copy(), "Alpha")

        // Far left of the conversation, beside no text.
        let blank = h.host.convert(NSPoint(x: 4, y: (first.frame?.midY ?? 0)), to: nil)
        try h.send(.leftMouseDown, at: blank)
        try h.send(.leftMouseUp, at: blank)
        h.pump(0.1)
        XCTAssertFalse(h.selection.hasSelection, "a click beside the texts clears the selection")
        XCTAssertNil(first.mark)
    }

    /// Dragging above the top of the conversation scrolls it, and the selection runs on through
    /// the messages that come into view: each once, in order.
    func testDraggingPastTheTopScrollsAndSelectsTheMessagesOnTheWay() throws {
        var turns: [DeckTranscriptTurn] = []
        for index in 0..<16 {
            let body = (0..<4).map { "message \(index) paragraph \($0) with enough words to wrap the line" }.joined(separator: "\n\n")
            turns.append(DeckTranscriptTurn(id: "t\(index)", kind: index % 2 == 0 ? .user : .assistant, text: body))
        }
        let h = try makeHarness(turns: turns, height: 500)
        defer { h.window.orderOut(nil) }
        let scrollView = try XCTUnwrap(h.host.enclosingScrollView)
        let offsetBefore = scrollView.contentView.bounds.minY
        XCTAssertGreaterThan(offsetBefore, 500, "starts at the latest message")
        let last = try h.entry(containing: "message 15 paragraph 3")
        let start = try h.point(in: last, x: 0.5, y: 0.5)
        try h.send(.leftMouseDown, at: start)
        try h.send(.leftMouseDragged, at: NSPoint(x: start.x, y: start.y + 100))
        // Above the window's top edge (window coordinates grow upwards), held there.
        let above = NSPoint(x: start.x, y: h.window.frame.height + 40)
        try h.send(.leftMouseDragged, at: above)
        h.pump(0.8)
        try h.send(.leftMouseUp, at: above)
        h.pump(0.2)
        XCTAssertLessThan(scrollView.contentView.bounds.minY, offsetBefore - 300, "the conversation scrolled up while dragging")

        let copied = try XCTUnwrap(h.copy())
        let endPart = try XCTUnwrap(copied.components(separatedBy: "\n\n").last)
        XCTAssertTrue(endPart.count > 10 && last.text.hasPrefix(endPart) && endPart != last.text, "ends where the drag started: \(endPart)")
        // Every paragraph between, once and in order.
        let pattern = try NSRegularExpression(pattern: "message (\\d+) paragraph (\\d+)")
        var lastFound: (Int, Int)?
        var seen = Set<String>()
        for line in copied.components(separatedBy: "\n\n") {
            let ns = line as NSString
            guard let match = pattern.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else { continue }
            let here = (Int(ns.substring(with: match.range(at: 1)))!, Int(ns.substring(with: match.range(at: 2)))!)
            XCTAssertFalse(seen.contains("\(here)"), "\(here) copied twice")
            seen.insert("\(here)")
            if let previous = lastFound {
                let next = previous.1 == 3 ? (previous.0 + 1, 0) : (previous.0, previous.1 + 1)
                XCTAssertTrue(here == next, "\(here) follows \(previous)")
            }
            lastFound = here
        }
        XCTAssertGreaterThan(seen.count, 8, "paragraphs of several messages: \(seen.count)")
    }

    /// Inline images under a paragraph still take their click (the lightbox opens), and a
    /// selection across them copies the texts around them: an image is not text, the paragraph
    /// that names it copies as it reads.
    func testImagesKeepTheirClickAndASelectionCopiesTheTextAroundThem() throws {
        let dir = NSTemporaryDirectory() + "deck-select-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/shot.png"
        try DeckTestImages.png(width: 300, height: 120).write(to: URL(fileURLWithPath: path))
        let h = try makeHarness(turns: [
            DeckTranscriptTurn(id: "u1", kind: .user, text: "Show the screenshot"),
            DeckTranscriptTurn(id: "a1", kind: .assistant, text: "Here is the screenshot: ![shot](\(path))\n\nAnd this is the text after it."),
        ])
        defer { h.window.orderOut(nil) }
        let before = try h.entry(containing: "Here is the screenshot")
        let after = try h.entry(containing: "And this is the text after it")
        let beforeFrame = try XCTUnwrap(before.frame), afterFrame = try XCTUnwrap(after.frame)
        XCTAssertGreaterThan(afterFrame.minY - beforeFrame.maxY, 100, "the image sits between the two paragraphs")

        // The first click into the window only brings it forward: on empty space.
        let blank = h.host.convert(NSPoint(x: 4, y: beforeFrame.minY), to: nil)
        try h.send(.leftMouseDown, at: blank)
        try h.send(.leftMouseUp, at: blank)
        let onImage = h.host.convert(NSPoint(x: beforeFrame.minX + 60, y: beforeFrame.maxY + 8 + 40), to: nil)
        try h.send(.leftMouseDown, at: onImage)
        try h.send(.leftMouseUp, at: onImage)
        h.pump(0.3)
        XCTAssertEqual(h.store.lightboxImage?.source, .file(path), "a click on the image enlarges it")
        h.store.closeLightbox()

        try h.drag(from: h.point(in: before, x: 0, y: 0.5), to: h.point(in: after, x: 0.999, y: 0.5))
        XCTAssertEqual(h.copy(), "\(before.text)\n\n\(after.text)")
    }

    /// Something drawn over the conversation (the enlarged image) takes the mouse: a drag on it
    /// selects nothing underneath.
    func testADragOverTheLightboxSelectsNothingUnderIt() throws {
        let dir = NSTemporaryDirectory() + "deck-select-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/shot.png"
        try DeckTestImages.png(width: 300, height: 120).write(to: URL(fileURLWithPath: path))
        let h = try makeHarness(turns: [
            DeckTranscriptTurn(id: "u1", kind: .user, text: "Explain it"),
            DeckTranscriptTurn(id: "a1", kind: .assistant, text: "\(firstParagraph)\n\n\(secondParagraph)"),
        ], overlay: DeckLightboxItem(source: .file(path)))
        defer { h.window.orderOut(nil) }
        let first = try h.entry(containing: "Alpha paragraph")
        let second = try h.entry(containing: "Beta paragraph")
        try h.drag(from: h.point(in: first, x: 0, y: 0.5), to: h.point(in: second, x: 0.999, y: 0.5))
        XCTAssertFalse(h.selection.hasSelection)
        XCTAssertNil(first.mark)
    }

    /// SwiftUI's layout counts characters from the start of each paragraph; offsets found by
    /// pointing are in the whole text (wrapped lines, blank lines, CJK and emoji included).
    func testPointingFindsOffsetsInTheWholeText() throws {
        guard #available(macOS 15.0, *) else { return }
        let box = DeckTextLayoutBox()
        let text = "alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu nu xi omicron pi rho\n\nsecond 中文字 😀 line\nthird"
        box.setText(text)
        let view = Text(text).font(.system(size: 13))
            .textRenderer(DeckSelectionTextRenderer(box: box, mark: nil))
            .frame(width: 200, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
        let hosting = NSHostingView(rootView: view)
        hosting.frame = NSRect(x: 0, y: 0, width: 200, height: 300)
        let window = NSWindow(contentRect: NSRect(x: -30_000, y: -30_000, width: 200, height: 300), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        hosting.displayIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        hosting.displayIfNeeded()
        let layout = try XCTUnwrap(box.layout)
        let lines = DeckTextLayoutGeometry.lines(of: layout, paragraphStarts: box.text.starts)
        let ns = text as NSString
        XCTAssertGreaterThanOrEqual(lines.count, 5, "wrapped first paragraph, a blank line, two more")
        func offset(atStartOf line: DeckTextLayoutGeometry.LaidLine) -> Int? {
            box.characterOffset(at: CGPoint(x: line.originX + 0.5, y: (line.top + line.bottom) / 2))
        }
        XCTAssertEqual(offset(atStartOf: lines[0]), 0)
        XCTAssertEqual(offset(atStartOf: lines[lines.count - 2]), ns.range(of: "second").location)
        XCTAssertEqual(offset(atStartOf: lines[lines.count - 1]), ns.range(of: "third").location)
        let blank = try XCTUnwrap(lines.first { $0.glyphs.isEmpty })
        XCTAssertEqual(offset(atStartOf: blank), ns.range(of: "\n\n").location + 1, "the blank line is the empty paragraph")
        // After the emoji (two UTF-16 units) comes the space before "line".
        let emoji = ns.range(of: "😀")
        let glyph = try XCTUnwrap(lines[lines.count - 2].glyphs.first { $0.lowest == emoji.location })
        XCTAssertEqual(box.characterOffset(at: CGPoint(x: glyph.maxX - 0.5, y: (lines[lines.count - 2].top + lines[lines.count - 2].bottom) / 2)), NSMaxRange(emoji))
        XCTAssertEqual(box.characterOffset(at: CGPoint(x: 199, y: lines[lines.count - 1].bottom - 1)), ns.length, "past the end")
    }

    /// A drag that starts in the blank space past a line's end (user report, a press right of
    /// the last line of an answer, near the scroll bar: "我在红框这个地方开始框选 选不到文字")
    /// selects from that line's end, like a text view; up to the first paragraph's start it
    /// copies both paragraphs whole.
    func testADragFromPastTheEndOfALineSelectsFromThatLinesEnd() throws {
        let h = try makeHarness(turns: [
            DeckTranscriptTurn(id: "u1", kind: .user, text: "Explain it"),
            DeckTranscriptTurn(id: "a1", kind: .assistant, text: "\(firstParagraph)\n\n\(secondParagraph)"),
        ])
        defer { h.window.orderOut(nil) }
        let first = try h.entry(containing: "Alpha paragraph")
        let second = try h.entry(containing: "Beta paragraph")
        let secondFrame = try XCTUnwrap(second.frame)
        let visible = try XCTUnwrap(h.host.enclosingScrollView?.contentView.bounds)
        // Near the column's right edge, left of where the scroll bar shows, on the line's height.
        let blankX = h.host.convert(visible, from: h.host.enclosingScrollView?.contentView).maxX - 30
        XCTAssertGreaterThan(blankX, secondFrame.maxX + 40, "the press is well past the line's end")
        let start = h.host.convert(NSPoint(x: blankX, y: secondFrame.midY), to: nil)
        XCTAssertNil(h.selection.position(at: h.host.convert(start, from: nil), strict: true), "not on the text itself")

        try h.drag(from: start, to: h.point(in: first, x: 0, y: 0.5))

        XCTAssertEqual(first.mark?.range, NSRange(location: 0, length: first.length))
        XCTAssertEqual(second.mark?.range, NSRange(location: 0, length: second.length), "the second paragraph up to its end")
        XCTAssertTrue(h.window.firstResponder === h.host)
        XCTAssertEqual(h.copy(), "\(firstParagraph)\n\n\(secondParagraph)")

        // From the gap between the two paragraphs down to the second's middle: from the first's
        // end, so only the second's part is copied.
        let firstFrame = try XCTUnwrap(first.frame)
        let gap = h.host.convert(NSPoint(x: firstFrame.minX + 20, y: (firstFrame.maxY + secondFrame.minY) / 2), to: nil)
        XCTAssertNil(h.selection.position(at: h.host.convert(gap, from: nil), strict: true), "between the paragraphs")
        let middle = try h.point(in: second, x: 0.5, y: 0.5)
        try h.drag(from: gap, to: middle)
        let copied = try XCTUnwrap(h.copy())
        XCTAssertTrue(secondParagraph.hasPrefix(copied) && copied.count > 5, "the start of the second paragraph: \(copied)")
        XCTAssertNil(first.mark)

        // From the left margin, beside the first paragraph's line, across to its end.
        let margin = h.host.convert(NSPoint(x: 4, y: firstFrame.midY), to: nil)
        try h.drag(from: margin, to: h.point(in: first, x: 0.999, y: 0.5))
        XCTAssertEqual(h.copy(), firstParagraph)
    }

    /// A press beside the texts with no drag selects nothing: it clears the selection, and the
    /// first move of a few points does not start one either.
    func testAClickOrATwitchBesideTheTextsSelectsNothing() throws {
        let h = try makeHarness(turns: [
            DeckTranscriptTurn(id: "u1", kind: .user, text: "Explain it"),
            DeckTranscriptTurn(id: "a1", kind: .assistant, text: "\(firstParagraph)\n\n\(secondParagraph)"),
        ])
        defer { h.window.orderOut(nil) }
        let second = try h.entry(containing: "Beta paragraph")
        let frame = try XCTUnwrap(second.frame)
        let blank = h.host.convert(NSPoint(x: frame.maxX + 60, y: frame.midY), to: nil)
        try h.send(.leftMouseDown, at: blank)
        try h.send(.leftMouseDragged, at: NSPoint(x: blank.x + 1, y: blank.y))
        try h.send(.leftMouseUp, at: NSPoint(x: blank.x + 1, y: blank.y))
        h.pump(0.1)
        XCTAssertFalse(h.selection.hasSelection)
        XCTAssertNil(h.selection.anchor, "no selection was started")
    }

    /// Tool calls keep their own selection and clicks: a drag that starts on a tool row, or
    /// beside it, selects nothing of the messages around it.
    func testADragFromBesideAToolRowSelectsNothing() throws {
        func step(_ id: String, _ kind: DeckTimelineStepKind, _ text: String? = nil, tool: String? = nil) -> DeckTimelineStep {
            DeckTimelineStep(id: id, kind: kind, text: text, tool: tool.map { DeckToolSummary(name: $0, detail: "swift test --filter Something") })
        }
        let h = try makeHarness(turns: [
            DeckTranscriptTurn(id: "u1", kind: .user, text: "Explain it"),
            DeckTranscriptTurn(id: "a1", kind: .assistant, text: "", steps: [
                step("x1", .text, firstParagraph),
                step("c1", .tool, tool: "Bash"),
                step("c2", .tool, tool: "Bash"),
                step("x2", .text, secondParagraph),
            ]),
        ])
        defer { h.window.orderOut(nil) }
        let first = try h.entry(containing: "Alpha paragraph")
        let second = try h.entry(containing: "Beta paragraph")
        let firstFrame = try XCTUnwrap(first.frame), secondFrame = try XCTUnwrap(second.frame)
        let barrier = try XCTUnwrap(h.selection.barriers.values.first { $0.isLive }, "the tool calls are marked")
        XCTAssertGreaterThan(barrier.frame.minY, firstFrame.maxY - 1)
        XCTAssertLessThan(barrier.frame.maxY, secondFrame.minY + 1)
        let onTools = h.host.convert(NSPoint(x: barrier.frame.midX, y: barrier.frame.midY), to: nil)
        let besideTools = h.host.convert(NSPoint(x: barrier.frame.maxX + 40, y: barrier.frame.midY), to: nil)
        for start in [onTools, besideTools] {
            try h.drag(from: start, to: h.point(in: second, x: 0.999, y: 0.5))
            XCTAssertFalse(h.selection.hasSelection, "a drag from the tool calls selects nothing")
            XCTAssertNil(second.mark)
        }
        // Past the end of the answer's first line, it does.
        try h.drag(from: h.host.convert(NSPoint(x: firstFrame.maxX + 40, y: firstFrame.midY), to: nil),
                   to: h.point(in: second, x: 0.999, y: 0.5))
        XCTAssertEqual(h.copy(), secondParagraph)
    }

    /// Where a drag that starts off the texts begins, without any view: beside a line its
    /// nearest character, between texts the end of the one above, never on a barrier.
    func testWhereADragFromTheBlankSpaceStarts() {
        let selection = DeckMessageSelection()
        func add(_ key: String, _ text: String, order: Int, frame: CGRect) -> DeckMessageTextEntry {
            let entry = selection.entry(key: key, order: order, messageID: "m\(order)", text: text, kind: .prose)
            selection.frameChanged(entry, to: frame)
            selection.liveChanged(entry, live: true)
            return entry
        }
        let first = add("a", "First paragraph", order: 1, frame: CGRect(x: 26, y: 0, width: 300, height: 18))
        let second = add("b", "Second", order: 1, frame: CGRect(x: 26, y: 30, width: 120, height: 18))
        let later = add("c", "Later message", order: 2, frame: CGRect(x: 26, y: 200, width: 200, height: 18))
        selection.barrierChanged(key: "tools", frame: CGRect(x: 40, y: 60, width: 400, height: 100), live: true)

        typealias P = DeckMessageSelection.Position
        XCTAssertEqual(selection.startPosition(at: CGPoint(x: 700, y: 39)), P(key: second.key, offset: second.length), "past a line's end: its end")
        XCTAssertEqual(selection.startPosition(at: CGPoint(x: 2, y: 9)), P(key: first.key, offset: 0), "in the left margin: the line's start")
        XCTAssertEqual(selection.startPosition(at: CGPoint(x: 100, y: 24)), P(key: first.key, offset: first.length), "between paragraphs: the end of the one above")
        XCTAssertNil(selection.startPosition(at: CGPoint(x: 100, y: 100)), "on the tool calls")
        XCTAssertNil(selection.startPosition(at: CGPoint(x: 700, y: 100)), "beside the tool calls")
        XCTAssertEqual(selection.startPosition(at: CGPoint(x: 100, y: 180)), P(key: second.key, offset: second.length), "below them, the text above")
        XCTAssertEqual(selection.startPosition(at: CGPoint(x: 700, y: 300)), P(key: later.key, offset: later.length), "under the last text")
        selection.barrierChanged(key: "tools", live: false)
        XCTAssertNotNil(selection.startPosition(at: CGPoint(x: 100, y: 100)), "a barrier scrolled away blocks nothing")
        selection.reset()
        XCTAssertNil(selection.startPosition(at: CGPoint(x: 100, y: 9)), "no texts, nothing to select")
        XCTAssertTrue(selection.barriers.isEmpty)
    }

    /// The model's copy format without any view: separators and markers by kind.
    func testSelectedTextJoinsTextsByKind() {
        let selection = DeckMessageSelection()
        func add(_ key: String, _ text: String, _ kind: DeckMessageTextKind, message: String = "m1", y: CGFloat) -> DeckMessageTextEntry {
            let entry = selection.entry(key: key, order: message == "m1" ? 1 : 2, messageID: message, text: text, kind: kind)
            selection.frameChanged(entry, to: CGRect(x: kind == .tableCell(table: "t", row: 0) && key.hasSuffix("b") ? 100 : 0, y: y, width: 80, height: 18))
            return entry
        }
        _ = add("p", "Para", .prose, y: 0)
        _ = add("c0a", "A", .tableCell(table: "t", row: 0), y: 30)
        _ = add("c0b", "B", .tableCell(table: "t", row: 0), y: 30)
        _ = add("c1a", "C", .tableCell(table: "t", row: 1), y: 50)
        let last = add("n", "Next message", .prose, message: "m2", y: 0)
        selection.select(anchor: .init(key: "p", offset: 0), focus: .init(key: last.key, offset: 4))
        XCTAssertEqual(selection.selectedText(), "Para\n\nA\tB\nC\n\nNext")
        selection.select(anchor: .init(key: "p", offset: 1), focus: .init(key: "p", offset: 3))
        XCTAssertEqual(selection.selectedText(), "ar")
        selection.clear()
        XCTAssertNil(selection.selectedText())
    }
}
