import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// With `FUGUE_DECK_RENDER_DIR` set, saves how a Cursor turn looks: the anonymised Gemini chat
/// of `DeckCursorTranscriptTests`, and, when `FUGUE_DECK_CURSOR_PROBE` names a real `store.db`,
/// the start of that chat's last answer. A visual check, skipped otherwise.
@MainActor
final class DeckCursorNarrationRenderProbeTests: XCTestCase {
    func testRenderACursorTurn() throws {
        guard let dir = ProcessInfo.processInfo.environment["FUGUE_DECK_RENDER_DIR"] else { throw XCTSkip("FUGUE_DECK_RENDER_DIR not set") }
        NSApplication.shared.setActivationPolicy(.accessory)

        let fixture = try DeckCursorTranscriptTests.store(DeckCursorTranscriptTests.geminiChat())
        defer { try? FileManager.default.removeItem(at: fixture.deletingLastPathComponent()) }
        var chats = [("fixture", fixture)]
        if let real = ProcessInfo.processInfo.environment["FUGUE_DECK_CURSOR_PROBE"] {
            chats.append(("real", URL(fileURLWithPath: real)))
        }

        for (name, url) in chats {
            let turns = try XCTUnwrap(DeckLocalTrackAReader.parseCursorTranscript(at: url))
            var turn = try XCTUnwrap(turns.last { $0.kind == .assistant })
            // The first steps of the answer, as in the user's screenshot.
            turn.steps = Array(turn.steps.prefix(30))
            for dark in [false, true] {
                let palette: DeckPalette = dark ? .dark : .light
                let width: CGFloat = 760
                let root = DeckChronologicalTurnStepsView(turn: turn, agentName: "Cursor", palette: palette)
                    .padding(16)
                    .frame(width: width, alignment: .topLeading)
                    .background(palette.canvasBg)
                let hosting = NSHostingView(rootView: root)
                let height = max(200, hosting.fittingSize.height)
                let size = NSSize(width: width, height: height)
                hosting.frame = NSRect(origin: .zero, size: size)
                let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30000, y: -30000), size: size), styleMask: [.titled], backing: .buffered, defer: false)
                window.contentView = hosting
                window.orderFrontRegardless()
                defer { window.orderOut(nil); window.contentView = nil }
                let until = Date().addingTimeInterval(0.5)
                while Date() < until {
                    RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                    hosting.layoutSubtreeIfNeeded()
                }
                let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
                hosting.cacheDisplay(in: hosting.bounds, to: rep)
                let file = URL(fileURLWithPath: dir).appendingPathComponent("cursor-\(name)-\(dark ? "dark" : "light").png")
                try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: file)
            }
        }
    }
}
