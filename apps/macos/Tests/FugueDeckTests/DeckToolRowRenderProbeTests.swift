import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// With `FUGUE_DECK_RENDER_DIR` set, opens a Bash row and a Read row and saves how they look.
/// A visual check, skipped otherwise.
@MainActor
final class DeckToolRowRenderProbeTests: XCTestCase {
    func testRenderOpenedToolRows() throws {
        guard let dir = ProcessInfo.processInfo.environment["FUGUE_DECK_RENDER_DIR"] else { throw XCTSkip("FUGUE_DECK_RENDER_DIR not set") }
        NSApplication.shared.setActivationPolicy(.accessory)
        for dark in [false, true] {
            var bash = DeckToolSummary(name: "Bash", detail: "swift test --filter \"DeckSplitPaneTests|DeckModelPickerStarTests\" 2>&1 | grep -E \"error|Executed\"",
                                       output: "Test Suite 'Selected tests' started\n\t Executed 7 tests, with 0 failures (0 unexpected) in 3.1 seconds", exitCode: 0, durationMs: 3400)
            bash.hint = "Run the new tests"
            let read = DeckToolSummary(name: "Read", detail: "/Users/me/repos/x/Sources/App/Main.swift", output: "1 import Foundation")
            let items = [DeckWorkItem(key: "a", kind: .tool(bash)), DeckWorkItem(key: "b", kind: .tool(read)), DeckWorkItem(key: "c", kind: .tool(DeckToolSummary(name: "Bash", detail: "ls", output: "a\nb", exitCode: 0)))]
            let palette: DeckPalette = dark ? .dark : .light
            let size = NSSize(width: 640, height: 300)
            let hosting = NSHostingView(rootView: DeckInlineToolClusterView(items: items, isWorking: false, palette: palette)
                .padding(16).frame(width: size.width, height: size.height, alignment: .top).background(palette.canvasBg))
            hosting.frame = NSRect(origin: .zero, size: size)
            let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30000, y: -30000), size: size), styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = hosting
            window.orderFrontRegardless()
            defer { window.orderOut(nil); window.contentView = nil }
            func pump() { let d = Date().addingTimeInterval(0.5); while Date() < d { RunLoop.main.run(until: Date().addingTimeInterval(0.02)); hosting.layoutSubtreeIfNeeded() } }
            pump()
            // Open the first row: a click on its name, near the top.
            let p = NSPoint(x: 16 + 30, y: size.height - 16 - 9)
            for t in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                window.sendEvent(NSEvent.mouseEvent(with: t, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!)
            }
            pump()
            let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds)!
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: dir).appendingPathComponent(dark ? "toolrow-dark.png" : "toolrow-light.png"))
        }
    }
}
