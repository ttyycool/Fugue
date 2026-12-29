import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// With `FUGUE_DECK_RENDER_DIR` set, saves how the composer shows quotes from elsewhere, the
/// permission mode control and Claude Code's permission dialog. A visual check, skipped otherwise.
@MainActor
final class DeckPermissionComposerRenderProbeTests: XCTestCase {
    private func render(_ store: DeckStore, name: String, dir: String) throws {
        for dark in [false, true] {
            let palette: DeckPalette = dark ? .dark : .light
            let size = NSSize(width: 900, height: 420)
            let root = VStack(spacing: 0) {
                Spacer(minLength: 0)
                DeckComposerView(store: store, palette: palette, focusRequestCount: 0)
                    .frame(maxWidth: 820)
            }
            .frame(width: size.width, height: size.height)
            .background(palette.canvasBg)
            let hosting = NSHostingView(rootView: root)
            hosting.frame = NSRect(origin: .zero, size: size)
            let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30000, y: -30000), size: size), styleMask: [.titled], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.contentView = hosting
            window.orderFrontRegardless()
            defer { window.orderOut(nil); window.contentView = nil }
            let d = Date().addingTimeInterval(0.8)
            while Date() < d { RunLoop.main.run(until: Date().addingTimeInterval(0.02)); hosting.layoutSubtreeIfNeeded() }
            let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds)!
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])!
                .write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name)-\(dark ? "dark" : "light").png"))
        }
    }

    private func claudeTab(_ server: MockLocalControlServer, screen: String) async -> DeckStore {
        server.seedSession(id: "session:rrrrrrrr-rrrr-rrrr-rrrr-rrrrrrrrrrrr", label: "Fugue", windows: [
            .init(id: "window:r", label: "fix-login", blockID: "block:r", programName: "claude", title: "Claude", cwd: "/tmp", statusState: "idle")
        ], captureText: screen)
        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        await store.connectHost(id: DeckHostConfig.localMac.id)
        store.selectThread(hostID: DeckHostConfig.localMac.id, sessionID: "session:rrrrrrrr-rrrr-rrrr-rrrr-rrrrrrrrrrrr", windowID: "window:r")
        await store.refreshActiveBlockDetails()
        return store
    }

    func testRenderQuotesAndClaudeMode() async throws {
        guard let dir = ProcessInfo.processInfo.environment["FUGUE_DECK_RENDER_DIR"] else { throw XCTSkip("FUGUE_DECK_RENDER_DIR not set") }
        NSApplication.shared.setActivationPolicy(.accessory)
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let store = await claudeTab(server, screen: "> 你好\n● 准备就绪。\n❯ \n────\n  ⏵⏵ auto mode on (shift+tab to cycle)")
        defer { store.shutdownAllTransports() }
        store.addQuote("先把登录页的 token 刷新逻辑改成在 401 时重试一次。", author: "Codex", isExcerpt: true, conversationAgent: "Codex", fromEarlierAgent: true)
        store.quotesByThread["appserver::codex::other"] = [
            DeckQuote(text: "构建脚本需要 Xcode 16.1", author: "Codex", isExcerpt: false,
                      source: DeckQuoteSource(threadKey: "appserver::codex::other", threadTitle: "Release 检查", agentName: "Codex"))
        ]
        store.setDraftText("这个方案在 Claude 这边也成立吗？", for: store.activeComposerKey)
        try render(store, name: "quotes-claude-mode", dir: dir)
    }

    func testRenderClaudePermissionDialog() async throws {
        guard let dir = ProcessInfo.processInfo.environment["FUGUE_DECK_RENDER_DIR"] else { throw XCTSkip("FUGUE_DECK_RENDER_DIR not set") }
        NSApplication.shared.setActivationPolicy(.accessory)
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let store = await claudeTab(server, screen: DeckPermissionModeTests.claudePermissionDialog)
        defer { store.shutdownAllTransports() }
        XCTAssertEqual(store.activeTranscript?.interstitial?.kind, .permission)
        try render(store, name: "claude-permission-dialog", dir: dir)
    }

    func testRenderCodexModeAwaitingTheNextTurn() async throws {
        guard let dir = ProcessInfo.processInfo.environment["FUGUE_DECK_RENDER_DIR"] else { throw XCTSkip("FUGUE_DECK_RENDER_DIR not set") }
        NSApplication.shared.setActivationPolicy(.accessory)
        let store = DeckStore(autoStart: false)
        defer { store.shutdownAllTransports() }
        if let idx = store.appServerRuntimes.firstIndex(where: { $0.provider == .codex }) {
            store.appServerRuntimes[idx].isAvailable = true
            store.appServerRuntimes[idx].isConnected = true
            store.appServerRuntimes[idx].threads = [DeckAppServerThreadSummary(provider: .codex, threadID: "th-r", name: "Render", cwd: "/tmp")]
        }
        store.appServerClients[.codex] = makeStubCodexClient(log: AppServerRequestLog())
        store.selectAppServerThread(provider: .codex, threadID: "th-r")
        let key = DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: "th-r")
        store.appServerPermissionsByThread[key] = DeckAppServerPermissions(approvalPolicy: "never", sandbox: "dangerFullAccess")
        store.selectComposerAccessMode(.workspaceWrite)
        try render(store, name: "codex-mode-pending", dir: dir)
    }

    /// Bypass is amber and the other modes grey: a borderless-button menu drew both in the
    /// control text colour.
    func testRenderClaudeBypassMode() async throws {
        guard let dir = ProcessInfo.processInfo.environment["FUGUE_DECK_RENDER_DIR"] else { throw XCTSkip("FUGUE_DECK_RENDER_DIR not set") }
        NSApplication.shared.setActivationPolicy(.accessory)
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let store = await claudeTab(server, screen: DeckPermissionModeTests.claudeScreens[.bypassPermissions]!)
        defer { store.shutdownAllTransports() }
        XCTAssertEqual(store.activeClaudePermissionMode, .bypassPermissions)
        try render(store, name: "claude-bypass-mode", dir: dir)
    }

    /// The mode control still opens its menu on a click (left-clicks along the toolbar, as a
    /// user would, and reads the menu shown). FUGUE_DECK_MENU_PROBE=1 to run.
    func testTheModeControlOpensItsMenuOnAClick() async throws {
        guard ProcessInfo.processInfo.environment["FUGUE_DECK_MENU_PROBE"] != nil else { throw XCTSkip("FUGUE_DECK_MENU_PROBE not set") }
        NSApplication.shared.setActivationPolicy(.accessory)
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let store = await claudeTab(server, screen: DeckPermissionModeTests.claudeScreens[.bypassPermissions]!)
        defer { store.shutdownAllTransports() }
        let menus = clickAlongTheToolbar(store)
        let report = menus.map { $0.joined(separator: " | ") }.joined(separator: "\n")
        print("COMPOSER MENUS\n" + report)
        let labels = DeckClaudePermissionMode.allCases.map(\.label)
        XCTAssertTrue(menus.contains { items in labels.allSatisfy { label in items.contains { $0.hasPrefix(label) } } }, report)
    }

    /// Left-clicks along the composer's toolbar row offscreen and returns each menu shown.
    private func clickAlongTheToolbar(_ store: DeckStore) -> [[String]] {
        let size = NSSize(width: 900, height: 420)
        let hosting = NSHostingView(rootView: VStack(spacing: 0) {
            Spacer(minLength: 0)
            DeckComposerView(store: store, palette: .dark, focusRequestCount: 0).frame(maxWidth: 820)
        }.frame(width: size.width, height: size.height))
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30000, y: -30000), size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        window.orderFrontRegardless()
        defer { window.orderOut(nil); window.contentView = nil }
        let settle = Date().addingTimeInterval(0.8)
        while Date() < settle { RunLoop.main.run(until: Date().addingTimeInterval(0.02)); hosting.layoutSubtreeIfNeeded() }

        var shown: [String]?
        let observer = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { note in
            guard let menu = note.object as? NSMenu, menu.supermenu == nil else { return }
            MainActor.assumeIsolated { shown = menu.items.map(\.title) }
            RunLoop.main.perform(inModes: [.eventTracking, .default, .modalPanel]) { menu.cancelTracking() }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        var menus: [[String]] = []
        // The composer's toolbar row (56 pt above the bottom), right half where the controls sit.
        var x: CGFloat = size.width / 2
        while x < size.width - 40 {
            shown = nil
            let point = NSPoint(x: x, y: 56)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                if let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                  windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
                    window.sendEvent(event)
                }
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
            if let shown, menus.last != shown { menus.append(shown) }
            x += 6
        }
        return menus
    }
}
