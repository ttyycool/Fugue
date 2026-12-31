import AppKit
import XCTest
@testable import Fugue
import FugueTestDefaults

/// Build 1853 holds each terminal's grid while the window animates pane frames (zoom, float,
/// dock, split, sidebar) and resizes it once when the motion ends. Fugue used to resize the
/// PTY on every animation frame: one zoom sent the shell 16 SIGWINCH, a restore 25.
final class TerminalGridHoldTests: XCTestCase {
    private func size(_ pane: TerminalPane) -> [UInt16] { [pane.size.columns, pane.size.rows] }
    /// A layer-backed view reports a pending redraw through its layer.
    private func pending(_ view: TerminalView) -> Bool { view.layer?.needsDisplay() ?? false }

    func testHeldGridKeepsItsSizeThroughTheMotionAndResizesOnceAtTheEnd() throws {
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        defer { pane.close() }
        let view = TerminalView(pane: pane)
        let hold = TerminalGridHold()
        view.gridHold = hold
        view.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        let resting = size(pane)

        let generation = hold.begin()
        for width in stride(from: 620.0, through: 1200, by: 40) {
            view.setFrameSize(NSSize(width: width, height: 400 + (width - 600) / 4))
            XCTAssertEqual(size(pane), resting, "frames during the motion keep the grid")
        }
        view.setFrameSize(NSSize(width: 1200, height: 550))
        hold.end(generation)
        XCTAssertNotEqual(size(pane), resting, "the motion's end resizes to the final frame")
        let final = size(pane)
        view.setFrameSize(NSSize(width: 1200, height: 550))
        XCTAssertEqual(size(pane), final)

        view.setFrameSize(NSSize(width: 700, height: 400))
        XCTAssertNotEqual(size(pane), final, "without a hold a frame change resizes at once")
    }

    func testOnlyTheNewestMotionEndsTheHold() throws {
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        defer { pane.close() }
        let view = TerminalView(pane: pane)
        let hold = TerminalGridHold()
        view.gridHold = hold
        view.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        let resting = size(pane)

        let first = hold.begin()
        view.setFrameSize(NSSize(width: 900, height: 400))
        let second = hold.begin()
        hold.end(first)
        XCTAssertTrue(hold.active, "a superseded animation's completion leaves the newer one holding")
        XCTAssertEqual(size(pane), resting)
        view.setFrameSize(NSSize(width: 1000, height: 400))
        hold.end(second)
        XCTAssertFalse(hold.active)
        XCTAssertNotEqual(size(pane), resting)
    }

    func testHeldGridEndsByItselfWhenNoCompletionArrives() throws {
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        defer { pane.close() }
        let view = TerminalView(pane: pane)
        let hold = TerminalGridHold()
        view.gridHold = hold
        view.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        let resting = size(pane)
        _ = hold.begin()
        view.setFrameSize(NSSize(width: 900, height: 400))
        RunLoop.main.run(until: Date().addingTimeInterval(TerminalGridHold.timeout + 0.2))
        XCTAssertFalse(hold.active)
        XCTAssertNotEqual(size(pane), resting)
    }

    func testDisplayAfterAHeldResizeWaitsUntilTheProgramsRedrawPauses() throws {
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        defer { pane.close() }
        let view = TerminalView(pane: pane)
        let hold = TerminalGridHold()
        view.gridHold = hold
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 500), styleMask: [.borderless], backing: .buffered, defer: false)
        defer { window.close() }
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(view)
        view.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        view.layer?.displayIfNeeded()

        let generation = hold.begin()
        view.setFrameSize(NSSize(width: 900, height: 400))
        view.layer?.displayIfNeeded()
        hold.end(generation)
        XCTAssertFalse(pending(view), "the resized grid is not painted before the program redraws")
        view.terminalOutputArrived()
        XCTAssertFalse(pending(view), "a first write (Claude Code clears the screen first) is not painted alone")
        RunLoop.main.run(until: Date().addingTimeInterval(TerminalView.resizeOutputQuietGap / 2))
        view.terminalOutputArrived()
        XCTAssertTrue(view.displayAwaitsOutput, "more output restarts the quiet period")
        // The pane runs a real shell, whose own output restarts the quiet period: a fixed 30 ms of
        // slack after the gap was not enough on the CI runner. Wait for the pause instead.
        let painted = Date().addingTimeInterval(3)
        repeat {
            RunLoop.main.run(until: Date().addingTimeInterval(TerminalView.resizeOutputQuietGap + 0.03))
        } while view.displayAwaitsOutput && Date() < painted
        XCTAssertFalse(view.displayAwaitsOutput, "a pause in the output paints the redraw")

        view.layer?.displayIfNeeded()
        XCTAssertFalse(view.displayAwaitsOutput)
        let next = hold.begin()
        view.setFrameSize(NSSize(width: 600, height: 400))
        view.layer?.displayIfNeeded()
        hold.end(next)
        XCTAssertTrue(view.displayAwaitsOutput)
        XCTAssertFalse(pending(view))
        RunLoop.main.run(until: Date().addingTimeInterval(TerminalView.resizeOutputTimeout + 0.1))
        XCTAssertFalse(view.displayAwaitsOutput, "a program that never redraws is painted after the timeout")
    }

    /// the reference app's motion target: with the settled size known, the grid takes it as the motion starts
    /// (one resize, while the pane moves) and keeps it while a spring overshoots or falls short.
    func testGridTakesTheMotionTargetAtTheStartAndKeepsItThroughTheSpringsTail() throws {
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        defer { pane.close() }
        let view = TerminalView(pane: pane)
        let hold = TerminalGridHold()
        view.gridHold = hold
        view.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        view.layoutTarget = NSSize(width: 600, height: 400)
        let resting = size(pane)

        let probe = TerminalView(pane: try TerminalPane(cwd: "/tmp", shell: "/bin/sh"))
        defer { probe.pane.close() }
        probe.frame = NSRect(x: 0, y: 0, width: 1200, height: 400)
        let settled = size(probe.pane)

        let generation = hold.begin()
        view.layoutTarget = NSSize(width: 1200, height: 400)
        XCTAssertEqual(size(pane), settled, "the grid takes the settled size as the motion starts")
        XCTAssertNotEqual(settled, resting)
        view.setFrameSize(NSSize(width: 700, height: 400))
        view.setFrameSize(NSSize(width: 1100, height: 400))
        hold.end(generation)
        XCTAssertEqual(size(pane), settled, "a spring that reports completion short of the target changes nothing")
        XCTAssertFalse(view.displayAwaitsOutput, "nothing was resized at the end, so nothing waits to be painted")
        for width in [1230.0, 1199.5, 1200.4, 1199.9, 1200] {
            view.setFrameSize(NSSize(width: width, height: 400))
            XCTAssertEqual(size(pane), settled, "nor does its overshoot or sub-point tail")
        }
        RunLoop.main.run(until: Date().addingTimeInterval(TerminalView.motionTargetSettleTimeout + 0.1))
        XCTAssertEqual(size(pane), settled, "the frame settled where the target said")

        view.setFrameSize(NSSize(width: 800, height: 400))
        XCTAssertNotEqual(size(pane), settled, "once settled, the grid follows the frame again")
    }

    func testAMotionTargetTheFrameNeverReachesIsAbandoned() throws {
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        defer { pane.close() }
        let view = TerminalView(pane: pane)
        let hold = TerminalGridHold()
        view.gridHold = hold
        view.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        let generation = hold.begin()
        view.layoutTarget = NSSize(width: 1200, height: 400)
        let targeted = size(pane)
        view.setFrameSize(NSSize(width: 900, height: 400))
        hold.end(generation)
        XCTAssertEqual(size(pane), targeted)
        RunLoop.main.run(until: Date().addingTimeInterval(TerminalView.motionTargetSettleTimeout + 0.2))
        XCTAssertNotEqual(size(pane), targeted, "the grid follows the frame where it actually settled")
    }

    func testSmoothTerminalResizingOffHoldsMotionTargetLiveDragsAndWindowLiveResize() throws {
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        defer { pane.close() }
        let view = TerminalView(pane: pane)
        let hold = TerminalGridHold()
        view.gridHold = hold
        view.smoothTerminalResizing = false
        view.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        view.layoutTarget = NSSize(width: 600, height: 400)
        let resting = size(pane)

        // 1. Animation hold with smoothTerminalResizing == false must NOT jump to layoutTarget early.
        let generation = hold.begin()
        view.layoutTarget = NSSize(width: 1100, height: 400)
        view.setFrameSize(NSSize(width: 850, height: 400))
        XCTAssertEqual(size(pane), resting, "with smooth resizing off, animation hold keeps the pre-motion grid until completion")
        view.setFrameSize(NSSize(width: 1100, height: 400))
        hold.end(generation)
        let afterAnim = size(pane)
        XCTAssertNotEqual(afterAnim, resting, "ending the animation hold resizes once to the settled frame")

        // 2. Live-resize hold (used by split divider / sidebar / floating drag) holds even when layoutTarget updates.
        let token = hold.beginLiveResize()
        XCTAssertTrue(hold.active)
        XCTAssertTrue(hold.isLiveResizeActive)
        view.layoutTarget = NSSize(width: 700, height: 400)
        view.setFrameSize(NSSize(width: 700, height: 400))
        XCTAssertEqual(size(pane), afterAnim, "live-resize hold keeps the grid fixed through intermediate drag frames")
        hold.endLiveResize(token)
        XCTAssertFalse(hold.active)
        let afterDrag = size(pane)
        XCTAssertNotEqual(afterDrag, afterAnim, "ending the live-resize hold resizes once to the final drag size")

        // 3. Window live resize holds while `window.inLiveResize == true` and resizes once in `viewDidEndLiveResize()`.
        final class FakeLiveResizeWindow: NSWindow {
            var fakeInLiveResize = false
            override var inLiveResize: Bool { fakeInLiveResize }
        }
        let window = FakeLiveResizeWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1200, height: 500),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(view)
        defer { window.close() }

        view.setFrameSize(NSSize(width: 700, height: 400))
        let beforeWindowDrag = size(pane)
        window.fakeInLiveResize = true
        view.setFrameSize(NSSize(width: 1050, height: 400))
        XCTAssertEqual(size(pane), beforeWindowDrag, "window live resize must hold the grid when smooth resizing is off")
        window.fakeInLiveResize = false
        view.viewDidEndLiveResize()
        XCTAssertNotEqual(size(pane), beforeWindowDrag, "viewDidEndLiveResize must flush the deferred grid resize")

        // 4. With smooth resizing ON, window live resize reflows on every frame immediately.
        view.smoothTerminalResizing = true
        let beforeSmoothWindowDrag = size(pane)
        window.fakeInLiveResize = true
        view.setFrameSize(NSSize(width: 650, height: 400))
        XCTAssertNotEqual(size(pane), beforeSmoothWindowDrag, "with smooth resizing on, window live resize reflows immediately")
        window.fakeInLiveResize = false
    }

    func testDividerDragRespectsSmoothTerminalResizingPreference() throws {
        _ = NSApplication.shared
        let suite = TestDefaults.name("fugue-smooth-divider-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removeTestSuite(named: suite) }
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        let window = WorkspaceWindow(model: model)
        defer { window.close(); model.closeAll() }

        let divider = DividerView(axis: .columns, onDrag: { $0 })
        divider.frame = NSRect(x: 100, y: 0, width: 8, height: 400)
        window.contentView?.addSubview(divider)

        let down = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: NSPoint(x: 104, y: 200),
            modifierFlags: [],
            timestamp: 1,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1
        ))
        let up = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: NSPoint(x: 144, y: 200),
            modifierFlags: [],
            timestamp: 2,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 2,
            clickCount: 1,
            pressure: 0
        ))

        // Smooth ON (default): dragging does NOT acquire a live-resize hold.
        XCTAssertTrue(model.smoothTerminalResizing)
        divider.mouseDown(with: down)
        XCTAssertFalse(model.terminalGridHold.isLiveResizeActive)
        divider.mouseUp(with: up)

        // Smooth OFF: dragging holds the grid until mouseUp.
        model.smoothTerminalResizing = false
        divider.mouseDown(with: down)
        XCTAssertTrue(model.terminalGridHold.isLiveResizeActive)
        divider.mouseUp(with: up)
        XCTAssertFalse(model.terminalGridHold.isLiveResizeActive)
    }
}
