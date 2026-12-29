import AppKit
import XCTest
@testable import FugueDeck

/// An enlarged image larger than its area is dragged with the left button, up to its edges.
@MainActor
final class DeckImagePanTests: XCTestCase {
    private let content = CGSize(width: 1000, height: 800)
    private let viewport = CGSize(width: 400, height: 300)

    private func dragged(_ x: CGFloat, _ y: CGFloat, from start: CGPoint = CGPoint(x: 200, y: 100), content: CGSize? = nil) -> CGPoint {
        DeckImagePan.origin(from: start, drag: CGSize(width: x, height: y), content: content ?? self.content, viewport: viewport)
    }

    func testTheImageFollowsTheDragAndStopsAtItsEdges() {
        XCTAssertEqual(dragged(50, 30), CGPoint(x: 150, y: 70), "dragged right and down: what is left and above shows")
        XCTAssertEqual(dragged(-50, -30), CGPoint(x: 250, y: 130))
        XCTAssertEqual(dragged(5000, 5000), .zero)
        XCTAssertEqual(dragged(-5000, -5000), CGPoint(x: 600, y: 500))
        XCTAssertEqual(dragged(5000, -10), CGPoint(x: 0, y: 110), "at one edge it still moves along it")
        // Only as wide as its area: it moves up and down only.
        XCTAssertEqual(dragged(-50, -30, from: CGPoint(x: 0, y: 100), content: CGSize(width: 400, height: 800)), CGPoint(x: 0, y: 130))
        // Narrower, and drawn in the middle of it: it stays there.
        XCTAssertEqual(dragged(-50, -30, from: CGPoint(x: -50, y: 100), content: CGSize(width: 300, height: 800)), CGPoint(x: -50, y: 130))
    }

    func testWhetherThereIsMoreToSee() {
        XCTAssertTrue(DeckImagePan.overflows(content: content, viewport: viewport))
        XCTAssertTrue(DeckImagePan.overflows(content: CGSize(width: 100, height: 301), viewport: viewport))
        XCTAssertFalse(DeckImagePan.overflows(content: viewport, viewport: viewport))
        XCTAssertFalse(DeckImagePan.overflows(content: CGSize(width: 100, height: 100), viewport: viewport))
    }

    func testTheClickedPointStaysInPlace() {
        func origin(_ unit: CGPoint, _ point: CGPoint) -> CGPoint {
            DeckImagePan.origin(showing: unit, at: point, content: content, viewport: viewport, from: .zero)
        }
        XCTAssertEqual(origin(CGPoint(x: 0.5, y: 0.5), CGPoint(x: 200, y: 150)), CGPoint(x: 300, y: 250))
        XCTAssertEqual(origin(CGPoint(x: 0.4, y: 0.5), CGPoint(x: 100, y: 200)), CGPoint(x: 300, y: 200))
        XCTAssertEqual(origin(CGPoint(x: 0, y: 1), CGPoint(x: 50, y: 250)), CGPoint(x: 0, y: 500), "no further than its edges")
    }

    // MARK: - The view in a scroll view

    private final class Document: NSView {
        override var isFlipped: Bool { true }
    }

    private func makeView(content: CGSize, focus: DeckImagePan.Focus? = nil) -> (DeckImagePanView, NSScrollView, NSWindow) {
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30_000, y: -30_000), size: viewport),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let scrollView = NSScrollView(frame: NSRect(origin: .zero, size: viewport))
        let document = Document(frame: NSRect(origin: .zero, size: content))
        let view = DeckImagePanView(frame: document.bounds)
        view.focus = focus
        document.addSubview(view)
        scrollView.documentView = document
        window.contentView = scrollView
        view.needsLayout = true
        window.layoutIfNeeded()
        return (view, scrollView, window)
    }

    private func event(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat, in window: NSWindow) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: y), modifierFlags: [], timestamp: 0,
                                         windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    }

    func testADragMovesTheImageAndIsNoClick() throws {
        let (view, scrollView, window) = makeView(content: content, focus: .center)
        defer { window.contentView = nil }
        var clicks = 0
        view.onClick = { clicks += 1 }
        XCTAssertEqual(scrollView.contentView.bounds.origin, CGPoint(x: 300, y: 250), "its middle first")

        view.mouseDown(with: try event(.leftMouseDown, 200, 150, in: window))
        view.mouseDragged(with: try event(.leftMouseDragged, 240, 130, in: window))
        XCTAssertEqual(scrollView.contentView.bounds.origin, CGPoint(x: 260, y: 230), "right and down, by as much as the pointer")
        view.mouseDragged(with: try event(.leftMouseDragged, 5000, 5000, in: window))
        XCTAssertEqual(scrollView.contentView.bounds.origin, CGPoint(x: 0, y: 500))
        // Back where it was pressed: still a drag.
        view.mouseDragged(with: try event(.leftMouseDragged, 200, 150, in: window))
        XCTAssertEqual(scrollView.contentView.bounds.origin, CGPoint(x: 300, y: 250))
        view.mouseUp(with: try event(.leftMouseUp, 200, 150, in: window))
        XCTAssertEqual(clicks, 0)

        view.mouseDown(with: try event(.leftMouseDown, 200, 150, in: window))
        view.mouseDragged(with: try event(.leftMouseDragged, 201, 151, in: window))
        view.mouseUp(with: try event(.leftMouseUp, 201, 151, in: window))
        XCTAssertEqual(clicks, 1, "a hand that shakes still clicks")
        XCTAssertEqual(scrollView.contentView.bounds.origin, CGPoint(x: 300, y: 250))

        // Laid out again (the window resized): where it was left, not where it started.
        view.mouseDown(with: try event(.leftMouseDown, 200, 150, in: window))
        view.mouseDragged(with: try event(.leftMouseDragged, 250, 150, in: window))
        view.mouseUp(with: try event(.leftMouseUp, 250, 150, in: window))
        view.needsLayout = true
        window.layoutIfNeeded()
        XCTAssertEqual(scrollView.contentView.bounds.origin, CGPoint(x: 250, y: 250))
    }
}
