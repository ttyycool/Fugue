import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// With `FUGUE_DECK_RENDER_DIR` set, saves how a new tab looks: the composer in the middle under
/// "要在 ⟨folder⟩ 里做些什么？" (t3code's draft). A visual check, skipped otherwise.
@MainActor
final class DeckDraftHeroRenderProbeTests: XCTestCase {
    func testRenderNewTab() throws {
        guard let dir = ProcessInfo.processInfo.environment["FUGUE_DECK_RENDER_DIR"] else { throw XCTSkip("FUGUE_DECK_RENDER_DIR not set") }
        NSApplication.shared.setActivationPolicy(.accessory)
        let control = NSTemporaryDirectory() + "deck-hero-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: control, withIntermediateDirectories: true)
        let store = DeckStore(autoStart: false, localControlDirectory: control)
        let tab = store.createNewSession(hostID: DeckHostConfig.localMac.id, cwd: "/Users/me/repos/Fugue").tab
        for dark in [false, true] {
            let palette: DeckPalette = dark ? .dark : .light
            let size = NSSize(width: 1000, height: 640)
            let root = VStack(spacing: 0) {
                Spacer(minLength: 24)
                DeckDraftHeroHeadline(store: store, hostID: tab.hostID, cwd: tab.cwd, palette: palette)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 18)
                DeckComposerView(store: store, palette: palette, focusRequestCount: 0)
                    .frame(maxWidth: 820)
                Spacer(minLength: 24)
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
            try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: dir).appendingPathComponent(dark ? "hero-dark.png" : "hero-light.png"))
        }
    }
}

/// With `FUGUE_DECK_RENDER_DIR` set, saves the whole window after another agent is picked for an
/// agent just started in a terminal tab: the same tab, now the new agent's empty conversation.
@MainActor
final class DeckAgentSwitchRenderProbeTests: XCTestCase {
    func testRenderAgentSwitchForAnEmptyTerminalAgent() throws {
        guard let dir = ProcessInfo.processInfo.environment["FUGUE_DECK_RENDER_DIR"] else { throw XCTSkip("FUGUE_DECK_RENDER_DIR not set") }
        NSApplication.shared.setActivationPolicy(.accessory)
        let store = DeckStore(autoStart: false)
        store.loadDemoShowcase()
        store.selectThread(hostID: DeckHostConfig.localMac.id, sessionID: "s-fugue", windowID: "w1")
        let key = try XCTUnwrap(store.activeThreadKey)
        store.activeTranscript = DeckStructuredTranscript(agent_name: store.activeThreadAgentName, activity: .idle, source: "track_b_terminal",
                                                          source_path: nil, approval: nil, turns: [], viewport_tail: "")
        store.threadActivityByKey[key] = .idle
        store.switchComposerAgent(to: .claude == store.currentThreadAgentPreset ? .cursor : .claude)
        store.isDarkMode = false
        let size = NSSize(width: 1300, height: 800)
        let root = DeckRootView(store: store, palette: .light, onNewThread: { _, _, _ in }, onAddRemoteHost: {})
            .frame(width: size.width, height: size.height)
        let hosting = NSHostingView(rootView: root)
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30000, y: -30000), size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = hosting
        window.orderFrontRegardless()
        defer { window.orderOut(nil); window.contentView = nil }
        let d = Date().addingTimeInterval(1.0)
        while Date() < d { RunLoop.main.run(until: Date().addingTimeInterval(0.02)); hosting.layoutSubtreeIfNeeded() }
        let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds)!
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: dir).appendingPathComponent("agent-switch-empty-terminal.png"))
    }
}
