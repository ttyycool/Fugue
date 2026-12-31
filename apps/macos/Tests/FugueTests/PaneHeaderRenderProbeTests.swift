import AppKit
import XCTest
@testable import Fugue

/// With `FUGUE_RENDER_DIR` set, saves Fugue's pane header for a Claude, Codex, Cursor, plain
/// shell and remote-host tab, light and dark (the default themes), to compare with Deck's header
/// (`DeckThreadHeaderRenderProbeTests` renders the same tabs). A visual check, skipped otherwise.
@MainActor
final class PaneHeaderRenderProbeTests: XCTestCase {
    func testRenderPaneHeaders() throws {
        guard let dir = ProcessInfo.processInfo.environment["FUGUE_RENDER_DIR"] else { throw XCTSkip("FUGUE_RENDER_DIR not set") }
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        // Fugue shows a remote pane's path against the host's home and no host name in the header.
        let cases: [(name: String, program: String, title: String, path: String)] = [
            ("claude", "claude", "Claude Agy Review", "~/repos/demo-photo-viewer"),
            ("codex", "codex", "issue-1234567890-fix", "~/repos/Fugue"),
            ("cursor", "cursor-agent", "Repo Function", "~/repos/photo-studio"),
            ("shell", "zsh", "zsh", "~/Downloads"),
            ("remote", "claude", "夜间构建", "~/repos/builder"),
        ]
        for c in cases {
            // Light and dark at 700 pt, then light at 300 pt (where the title and path truncate).
            for (dark, width) in [(false, CGFloat(700)), (true, 700), (false, 300)] {
                let theme = TerminalTheme(dark: dark)
                let size = NSSize(width: width, height: PaneGeometry.headerHeight)
                let header = PaneHeaderView(frame: NSRect(origin: .zero, size: size))
                header.configure(PaneHeader(
                    paneID: UUID(), paneStyle: .comfortable, title: c.title, path: c.path, exited: nil,
                    symbol: "terminal", foreground: NSColor(rgb: theme.colors.foreground), secondary: NSColor(rgb: theme.colors.secondary),
                    actionInk: theme.chromeInkColor, opacity: 1, showsActions: false, status: nil, commands: [],
                    eligible: { true }, focus: {}, background: NSColor(rgb: theme.colors.background), program: c.program
                ))
                let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30000, y: -30000), size: size), styleMask: [.borderless], backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                window.contentView = header
                window.orderFrontRegardless()
                defer { window.orderOut(nil); window.contentView = nil }
                header.layoutSubtreeIfNeeded()
                let rep = try XCTUnwrap(header.bitmapImageRepForCachingDisplay(in: header.bounds))
                header.cacheDisplay(in: header.bounds, to: rep)
                try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                    .write(to: URL(fileURLWithPath: dir).appendingPathComponent("fugue-header-\(c.name)-\(width < 700 ? "narrow" : dark ? "dark" : "light").png"))
            }
        }
    }
}
