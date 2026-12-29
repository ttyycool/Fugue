import AppKit
import XCTest
@testable import Fugue
import FugueTestDefaults

final class TrackpadGestureTests: XCTestCase {
    override func setUp() { super.setUp(); _ = NSApplication.shared; NSApp.setActivationPolicy(.prohibited) }
    private final class Gesture: NSEvent {
        var amount: CGFloat = 0
        var x: CGFloat = 0, y: CGFloat = 0
        var testGesturePhase: NSEvent.Phase = .changed
        override var type: NSEvent.EventType { .magnify }
        override var magnification: CGFloat { amount }
        override var phase: NSEvent.Phase { testGesturePhase }
        override var momentumPhase: NSEvent.Phase { [] }
        override var scrollingDeltaX: CGFloat { x }
        override var scrollingDeltaY: CGFloat { y }
        override var hasPreciseScrollingDeltas: Bool { true }
        override var modifierFlags: NSEvent.ModifierFlags { [] }
    }
    func testLegacyPreferencesAndSharedGestureSwitch() throws {
        let name = TestDefaults.name("fugue-gestures-" + UUID().uuidString), defaults = try XCTUnwrap(TestDefaults.suite(name))
        defer { defaults.removeTestSuite(named: name) }
        defaults.set(Data(#"{"format":"fugue-workspace-local-v1","fillAvailableTabSpace":true,"matchProgramBackgrounds":false,"showRecentPaths":false}"#.utf8), forKey: "workspaceLocalPreferences")
        let a = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        let b = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { a.closeAll(); b.closeAll() }
        XCTAssertTrue(a.localPreferences.usesTrackpadGestures); XCTAssertTrue(a.localPreferences.fillAvailableTabSpace)
        XCTAssertFalse(a.localPreferences.matchProgramBackgrounds); XCTAssertFalse(a.localPreferences.showRecentPaths)
        a.localPreferences.usesTrackpadGestures = false
        RunLoop.main.run(until: Date().addingTimeInterval(0.04))
        XCTAssertFalse(b.localPreferences.usesTrackpadGestures)
        XCTAssertEqual(WorkspaceLocalPreferences.load(defaults), a.localPreferences)
        let saved = defaults.data(forKey: "workspaceLocalPreferences")
        a.closeAll(); a.localPreferences.usesTrackpadGestures = true
        XCTAssertEqual(defaults.data(forKey: "workspaceLocalPreferences"), saved)
    }
    func testNativeResponderGesturesPreservePTYsAndRejectDisabledHiddenAndCancelledInput() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("FugueGestures-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let script = folder.appendingPathComponent("receiver.py")
        try "import os,sys,time,tty,select\nfrom pathlib import Path\ntty.setraw(0)\nprint('TRACKPAD_READY',flush=True)\nout=Path(os.environ['FUGUE_PANE']+'.input')\nwhile True:\n if select.select([0],[],[],.1)[0]:\n  with out.open('ab') as f:f.write(os.read(0,4096))\n".write(to: script, atomically: true, encoding: .utf8)
        let name = TestDefaults.name("fugue-gesture-views-" + UUID().uuidString), defaults = try XCTUnwrap(TestDefaults.suite(name))
        defaults.set("off", forKey: "animationStyle")
        let model = WorkspaceModel(cwd: folder.path, defaults: defaults, startShell: false)
        let window = WorkspaceWindow(model: model)
        defer {
            window.close()
            let done = expectation(description: "Gesture fixture PTYs reaped")
            PTYShutdown.shared.whenFinished { done.fulfill() }; wait(for: [done], timeout: 5)
            defaults.removeTestSuite(named: name); try? FileManager.default.removeItem(at: folder)
        }
        model.terminalSession.startupCommand = "/usr/bin/python3 -u '" + script.path + "'"
        model.newTab(); model.split(.columns)
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in model.panes.count == 2 && model.panes.values.allSatisfy { $0.capture().contains("TRACKPAD_READY") } }, object: nil)
        wait(for: [ready], timeout: 5)
        window.contentView?.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        let panes = model.tabs[0].paneIDs.compactMap { model.panes[$0] }
        let first = try XCTUnwrap(panes.first), second = try XCTUnwrap(panes.last)
        let firstView = try XCTUnwrap(first.view), secondView = try XCTUnwrap(second.view)
        let engines = panes.map(\.engine)
        func pinch(_ view: TerminalView, _ delta: CGFloat) {
            let event = Gesture(); event.testGesturePhase = .began; view.magnify(with: event)
            event.testGesturePhase = .changed; event.amount = delta
            for _ in 0..<12 { view.magnify(with: event) }
            event.amount = 0; event.testGesturePhase = .ended; view.magnify(with: event)
        }
        pinch(firstView, 0.05); XCTAssertEqual(model.zoomed, first.id)
        pinch(secondView, -0.05); XCTAssertEqual(model.zoomed, first.id, "A hidden sibling must not restore another pane")
        pinch(firstView, 0.05); XCTAssertEqual(model.zoomed, first.id, "One direction must not toggle repeatedly")
        pinch(firstView, -0.05); XCTAssertNil(model.zoomed)
        let partial = Gesture(); partial.testGesturePhase = .began; firstView.magnify(with: partial)
        partial.testGesturePhase = .changed; partial.amount = 0.1; firstView.magnify(with: partial)
        partial.testGesturePhase = .cancelled; firstView.magnify(with: partial)
        partial.testGesturePhase = .changed; partial.amount = 0.06; firstView.magnify(with: partial)
        XCTAssertNil(model.zoomed, "Cancelled travel cannot leak into a later gesture")
        partial.testGesturePhase = .ended; partial.amount = 0; firstView.magnify(with: partial)
        model.localPreferences.usesTrackpadGestures = false
        pinch(firstView, 0.05); XCTAssertNil(model.zoomed)
        model.tabStyle = .left
        func swipe(_ delta: CGFloat, vertical: CGFloat = 0) {
            let event = Gesture(); event.testGesturePhase = .began; firstView.scrollWheel(with: event)
            event.testGesturePhase = .changed; event.x = delta; event.y = vertical
            for _ in 0..<10 { firstView.scrollWheel(with: event) }
            event.testGesturePhase = .ended; event.x = 0; event.y = 0; firstView.scrollWheel(with: event)
        }
        swipe(-30); XCTAssertTrue(model.sidebarVisible)
        model.localPreferences.usesTrackpadGestures = true
        swipe(-30); XCTAssertFalse(model.sidebarVisible)
        swipe(30); XCTAssertTrue(model.sidebarVisible)
        swipe(-1, vertical: 10); XCTAssertTrue(model.sidebarVisible, "Vertical history scrolling must stay vertical")
        model.tabStyle = .right
        swipe(30); XCTAssertFalse(model.sidebarVisible)
        swipe(-30); XCTAssertTrue(model.sidebarVisible)
        XCTAssertEqual(panes.map(\.engine), engines)
        XCTAssertFalse(window.isVisible); XCTAssertFalse(NSApp.isActive)
        for pane in panes {
            let bytes = (try? Data(contentsOf: folder.appendingPathComponent(pane.id.uuidString + ".input"))) ?? Data()
            XCTAssertTrue(bytes.isEmpty, "Host gestures must not type into the program")
        }
        model.closeAll(); pinch(firstView, 0.05); XCTAssertTrue(model.panes.isEmpty)
    }
}
