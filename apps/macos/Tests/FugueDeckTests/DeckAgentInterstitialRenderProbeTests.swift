import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// With `FUGUE_DECK_RENDER_DIR` set, saves how an agent's startup screen (trust this folder,
/// an update) looks docked above Deck's composer. A visual check, skipped otherwise.
@MainActor
final class DeckAgentInterstitialRenderProbeTests: XCTestCase {
    func testRenderInterstitialCards() throws {
        guard let dir = ProcessInfo.processInfo.environment["FUGUE_DECK_RENDER_DIR"] else { throw XCTSkip("FUGUE_DECK_RENDER_DIR not set") }
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        NSApplication.shared.setActivationPolicy(.accessory)
        let control = NSTemporaryDirectory() + "deck-gate-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: control, withIntermediateDirectories: true)
        let store = DeckStore(autoStart: false, localControlDirectory: control)
        let screens = [
            ("agy-tool-permission", DeckAgentInterstitialTests.agyPermission),
            ("claude-trust", DeckAgentInterstitialTests.claudeTrust),
            ("trae-trust", DeckAgentInterstitialTests.traeTrust),
            ("codex-update", DeckAgentInterstitialTests.codexUpdate),
            ("claude-session-paused", DeckClaudeSessionDialogTests.sessionPaused),
            ("claude-usage-limit", DeckClaudeSessionDialogTests.usageLimit),
        ]
        for (name, screen) in screens {
            var transcript = DeckStructuredTranscript(
                agent_name: "Agent", activity: .idle, source: "track_b_terminal", source_path: nil,
                approval: nil, turns: [], viewport_tail: screen
            )
            transcript = DeckAgentInterstitial.applied(to: transcript, screen: screen)
            XCTAssertNotNil(transcript.interstitial)
            store.activeTranscript = transcript
            for dark in [false, true] {
                let palette: DeckPalette = dark ? .dark : .light
                let docked = VStack(spacing: 0) {
                    Spacer(minLength: 0)
                    DeckComposerView(store: store, palette: palette, focusRequestCount: 0)
                        .frame(maxWidth: 820)
                }
                try render(docked, size: NSSize(width: 1000, height: 640), dark: dark, palette: palette,
                           to: URL(fileURLWithPath: dir).appendingPathComponent("\(name)-\(dark ? "dark" : "light").png"))
            }
        }
    }

    private func render<V: View>(_ view: V, size: NSSize, dark: Bool, palette: DeckPalette, to url: URL) throws {
        let root = view.frame(width: size.width, height: size.height).background(palette.canvasBg)
        let hosting = NSHostingView(rootView: root)
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30000, y: -30000), size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = hosting
        window.orderFrontRegardless()
        defer { window.orderOut(nil); window.contentView = nil }
        let d = Date().addingTimeInterval(0.8)
        while Date() < d { RunLoop.main.run(until: Date().addingTimeInterval(0.02)); hosting.layoutSubtreeIfNeeded() }
        let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: url)
    }
}
