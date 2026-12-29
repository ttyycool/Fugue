import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// Clicking a tab in Deck's sidebar leaves the sidebar where it is (user report: "点击左侧Tab后，
/// 左侧整体会有一个非预期的滚动"), and a new tab is brought into view only when it is off screen,
/// no further than that. The list comes from the mock's server socket, with Deck's poll
/// refreshing every 40 ms; rows are clicked through the window.
@MainActor
final class DeckSidebarScrollStabilityTests: XCTestCase {
    func testClickingAVisibleTabLeavesTheSidebarWhereItIs() async throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let programs = ["claude", "codex", "claude", "codex"]
        for s in 0..<12 {
            server.seedSession(id: "session:s\(s)", label: "project-\(s)", windows: (0..<3).map { w in
                .init(id: "window:s\(s)-w\(w)", label: "tab-\(s)-\(w)", blockID: "block:s\(s)-w\(w)", programName: programs[(s + w) % 4],
                      title: programs[(s + w) % 4] == "claude" ? "Claude Code" : "Codex", cwd: "/tmp/p\(s)", statusState: "idle")
            })
        }
        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        defer { store.shutdownAllTransports() }
        let local = DeckHostConfig.localMac.id
        await store.connectHost(id: local)
        store.selectThread(hostID: local, sessionID: "session:s0", windowID: "window:s0-w0")

        let size = NSSize(width: 1300, height: 640)
        let hosting = NSHostingView(
            rootView: DeckRootView(store: store, palette: .dark, onNewThread: { _, _, _ in }, onAddRemoteHost: {})
                .frame(width: size.width, height: size.height)
        )
        hosting.frame = NSRect(origin: .zero, size: size)
        // Offscreen; key, as Deck's window is (focus only moves in a key window).
        let window = DeckSidebarScrollTestWindow(
            contentRect: NSRect(origin: NSPoint(x: -30000, y: -30000), size: size),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.contentView = hosting
        window.orderFrontRegardless()
        window.makeKey()
        defer { window.orderOut(nil); window.contentView = nil }

        let polling = Task { @MainActor in
            while !Task.isCancelled {
                await store.refreshHostState(id: local)
                try? await Task.sleep(nanoseconds: 40_000_000)
            }
        }
        defer { polling.cancel() }

        let harness = DeckSidebarScrollHarness(hosting: hosting, window: window)
        await harness.pump(1.2)
        let sidebar = try XCTUnwrap(harness.scrollViews().first { sv in
            let frame = sv.convert(sv.bounds, to: nil)
            return frame.minX < 4 && frame.width <= store.sidebarWidth + 1
        }, "the sidebar's scroll view")
        func offset() -> CGFloat { sidebar.contentView.bounds.origin.y }
        let viewport = sidebar.contentView.bounds.height
        let maxOffset = try XCTUnwrap(sidebar.documentView).bounds.height - viewport
        XCTAssertGreaterThan(maxOffset, 300, "the sidebar must be long enough to scroll")
        sidebar.contentView.scroll(to: NSPoint(x: 0, y: (maxOffset / 2).rounded()))
        sidebar.reflectScrolledClipView(sidebar.contentView)
        await harness.pump(0.4)

        var report: [String] = []
        var moved = false
        var selected: Set<String> = []
        let frame = sidebar.convert(sidebar.bounds, to: nil)
        for fraction in [0.3, 0.6, 0.45, 0.8, 0.2, 0.5] as [CGFloat] {
            let start = offset()
            let selectedBefore = store.activeThreadKey
            harness.click(NSPoint(x: frame.minX + 120, y: frame.maxY - frame.height * fraction))
            let seen = await harness.samples(over: 1.0, offset)
            if seen.contains(where: { abs($0 - start) > 0.5 }) { moved = true }
            if let key = store.activeThreadKey { selected.insert(key) }
            report.append("click at \(fraction): \(selectedBefore ?? "nil") -> \(store.activeThreadKey ?? "nil"), offset \(start) -> \(Set(seen).sorted())")
        }
        let trace = report.joined(separator: "\n")
        XCTAssertFalse(moved, trace)
        XCTAssertGreaterThanOrEqual(selected.count, 3, "the clicks selected rows\n\(trace)")

        // A new tab in a session on screen: its row shows where it is, nothing scrolls.
        let parts = try XCTUnwrap(store.activeThreadKey).components(separatedBy: "::")
        XCTAssertEqual(parts.count, 3)
        let before = offset()
        let visibleTab = store.createNewTab(hostID: local, sessionID: parts[1], cwd: "/tmp")
        XCTAssertEqual(store.selectedPendingTabID, visibleTab.id)
        let afterVisible = await harness.samples(over: 0.6, offset)
        XCTAssertTrue(afterVisible.allSatisfy { abs($0 - before) < 0.5 }, "a new tab on screen scrolled the sidebar: \(before) -> \(Set(afterVisible).sorted())")

        // A new tab in the last session, below the viewport: scrolled just into view, no further.
        let hiddenTab = store.createNewTab(hostID: local, sessionID: "session:s11", cwd: "/tmp")
        XCTAssertEqual(store.selectedPendingTabID, hiddenTab.id)
        await harness.pump(0.6)
        let end = try XCTUnwrap(sidebar.documentView).bounds.height - viewport
        XCTAssertGreaterThan(offset(), before + 100, "the new tab was brought into view")
        XCTAssertLessThan(offset(), end - 1, "no further than the new tab: the remote host below stays out of view")
    }
}

@MainActor
private struct DeckSidebarScrollHarness {
    let hosting: NSView
    let window: NSWindow

    func pump(_ seconds: TimeInterval) async {
        _ = await samples(over: seconds) { 0 }
    }

    /// `value` every 10 ms for `seconds`, laid out and drawn as the window would be. The test
    /// suspends in between, so the main queue's blocks (`DispatchQueue.main.async`) and the
    /// store's tasks run as they do in the app.
    func samples(over seconds: TimeInterval, _ value: () -> CGFloat) async -> [CGFloat] {
        var seen: [CGFloat] = []
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
            hosting.layoutSubtreeIfNeeded()
            hosting.displayIfNeeded()
            seen.append(value())
        }
        return seen
    }

    func scrollViews() -> [NSScrollView] {
        var found: [NSScrollView] = []
        func walk(_ view: NSView) {
            if let sv = view as? NSScrollView { found.append(sv) }
            view.subviews.forEach(walk)
        }
        walk(hosting)
        return found
    }

    func click(_ point: NSPoint) {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            if let event = NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ) {
                window.sendEvent(event)
            }
        }
    }
}

private final class DeckSidebarScrollTestWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}
