import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// With `FUGUE_DECK_RENDER_DIR` set, saves Deck's tab icons (the terminal's tiles) and the header's
/// branch pill at a short and a long branch name. A visual check, skipped otherwise.
@MainActor
final class DeckProgramTileRenderProbeTests: XCTestCase {
    func testRenderTilesAndBranchPill() throws {
        guard let dir = ProcessInfo.processInfo.environment["FUGUE_DECK_RENDER_DIR"] else { throw XCTSkip("FUGUE_DECK_RENDER_DIR not set") }
        NSApplication.shared.setActivationPolicy(.accessory)
        for dark in [false, true] {
            let palette: DeckPalette = dark ? .dark : .light
            let size = NSSize(width: 420, height: 130)
            func pill(_ branch: String) -> some View {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.triangle.branch").font(.system(size: 10))
                    Text(branch).font(.system(size: 11, weight: .medium, design: .monospaced))
                        .lineLimit(1).truncationMode(.middle)
                }
                .foregroundStyle(palette.fgTertiary)
                .padding(.horizontal, 7).padding(.vertical, 2.5)
                .deckCappedWidth(195)
                .background(palette.hoverBg, in: Capsule())
            }
            let root = VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    ForEach(["claude", "codex", "zsh", "cursor-agent", "agy", "traex", "opencode", "gemini", "vim", "python3"], id: \.self) {
                        DeckProgramTileView(program: $0, side: 20, palette: palette)
                    }
                }
                HStack(spacing: 8) { Text("Fugue / deck").font(.system(size: 13.5, weight: .semibold)); pill("main") }
                HStack(spacing: 8) { Text("Fugue / deck").font(.system(size: 13.5, weight: .semibold)); pill("feat/rust-server-separation-and-something-long") }
            }
            .padding(16)
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .background(palette.canvasBg)
            let hosting = NSHostingView(rootView: root)
            hosting.frame = NSRect(origin: .zero, size: size)
            let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30000, y: -30000), size: size), styleMask: [.titled], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.contentView = hosting
            window.orderFrontRegardless()
            defer { window.orderOut(nil); window.contentView = nil }
            let d = Date().addingTimeInterval(0.5)
            while Date() < d { RunLoop.main.run(until: Date().addingTimeInterval(0.02)); hosting.layoutSubtreeIfNeeded() }
            let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds)!
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: dir).appendingPathComponent(dark ? "tiles-dark.png" : "tiles-light.png"))
        }
    }
}
