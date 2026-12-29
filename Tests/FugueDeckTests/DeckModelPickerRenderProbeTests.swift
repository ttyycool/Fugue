import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// With `FUGUE_DECK_RENDER_DIR` set, saves how the composer's model picker looks, open over its
/// chip, for a Claude Code terminal tab, a Codex app-server thread and a new tab's draft, in light
/// and dark. A visual check, skipped otherwise.
@MainActor
final class DeckModelPickerRenderProbeTests: XCTestCase {
    private func claudeTab() -> DeckStore {
        let store = DeckStore(autoStart: false)
        store.favoriteModelKeys = [DeckStore.favoriteModelKey(agent: .claude, modelID: "opus")]
        let block = DeckBlockSnapshot(
            block_id: "block:c", window_id: "window:c", session_id: "session:c", title: "Claude Code", label: nil,
            program_name: "claude", cwd: "/tmp", cols: 80, rows: 24, pid: 1, foreground_group: 1,
            starting: false, exited: nil, output_seq: 1, statuses: [:]
        )
        let window = DeckWindowSnapshot(window_id: "window:c", session_id: "session:c", label: "c", focused_block_id: block.block_id, blocks: [block])
        let session = DeckSessionSnapshot(session_id: "session:c", label: "", cwd: "/tmp", active_window_id: window.window_id, revision: 0, windows: [window])
        store.hosts = [DeckHostRuntime(config: .localMac, isConnected: true, sessions: [session], allSessions: [session])]
        store.selectThread(hostID: DeckHostConfig.localMac.id, sessionID: session.session_id, windowID: window.window_id)
        store.selectComposerModel("opus")
        store.selectComposerEffort("xhigh")
        // Typed into the agent already (no terminal here to type into).
        store.pendingTerminalSettingsByThread = [:]
        return store
    }

    /// Picked while Claude works: the chip shows the pick, with the dot until Claude takes it.
    private func claudeTabPending() -> DeckStore {
        let store = claudeTab()
        if let key = store.activeThreadKey { store.threadActivityByKey[key] = .working }
        store.selectComposerEffort("max")
        return store
    }

    /// Antigravity in a terminal tab: it cannot switch while it runs; its models show, not picked.
    private func antigravityTab() -> DeckStore {
        let store = DeckStore(autoStart: false)
        store.loadDemoShowcase()
        store.selectThread(hostID: "demo-devbox", sessionID: "s-srv", windowID: "w4")
        return store
    }

    /// Antigravity's Orchestrator for a new tab: its planner and executor beside the list.
    private func orchestratorDraft() -> DeckStore {
        let store = DeckStore(autoStart: false)
        store.favoriteModelKeys = []
        store.discoveredModelsByAgent[.agy] = DeckModelCatalog.parseAntigravityModels(output: """
        gemini-4-neon-low\tGemini 4 Neon (Low)
        gemini-4-neon-medium\tGemini 4 Neon (Medium)
        gemini-4-neon-high\tGemini 4 Neon (High)
        gemini-4-hydrogen-low\tGemini 4 Hydrogen (Low)
        gemini-4-hydrogen-medium\tGemini 4 Hydrogen (Medium)
        gemini-4-hydrogen-high\tGemini 4 Hydrogen (High)
        gemini-pro-orchestrator-neon\tOrchestrator (Neon)
        claude-opus-5-5-low\tClaude Opus 5.5 (Low)
        claude-opus-5-5-high\tClaude Opus 5.5 (High)
        """)
        store.beginDraft(hostID: DeckHostConfig.localMac.id, cwd: "/Users/me/repos/Fugue", agent: .agy)
        store.selectProviderModel(agent: .agy, modelID: "gemini-pro-orchestrator-neon")
        return store
    }

    private func codexThread() -> DeckStore {
        let store = DeckStore(autoStart: false)
        store.loadDemoShowcase()
        store.selectAppServerThread(provider: .codex, threadID: "codex-demo-1")
        return store
    }

    private func claudeDraft() -> DeckStore {
        let store = DeckStore(autoStart: false)
        store.favoriteModelKeys = []
        store.beginDraft(hostID: DeckHostConfig.localMac.id, cwd: "/Users/me/repos/Fugue", agent: .claude)
        return store
    }

    func testRenderModelPicker() throws {
        guard let dir = ProcessInfo.processInfo.environment["FUGUE_DECK_RENDER_DIR"] else { throw XCTSkip("FUGUE_DECK_RENDER_DIR not set") }
        NSApplication.shared.setActivationPolicy(.accessory)
        let cases: [(String, () -> DeckStore)] = [
            ("claude-tab", claudeTab),
            ("claude-tab-pending", claudeTabPending),
            ("codex-thread", codexThread),
            ("claude-draft", claudeDraft),
            ("agy-terminal", antigravityTab),
            ("agy-orchestrator", orchestratorDraft)
        ]
        for (name, make) in cases {
            for dark in [false, true] {
                let store = make()
                store.isDarkMode = dark
                let palette: DeckPalette = dark ? .dark : .light
                let size = NSSize(width: 640, height: 470)
                let root = VStack(alignment: .trailing, spacing: 8) {
                    Spacer(minLength: 0)
                    DeckModelPickerPopover(store: store, palette: palette)
                    DeckModelPickerTrigger(store: store, palette: palette)
                }
                .padding(20)
                .frame(width: size.width, height: size.height, alignment: .bottomTrailing)
                .background(palette.canvasBg)
                try render(root, size: size, dark: dark, to: URL(fileURLWithPath: dir).appendingPathComponent("picker-\(name)-\(dark ? "dark" : "light").png"))
            }
        }
    }

    private func render<V: View>(_ view: V, size: NSSize, dark: Bool, to url: URL) throws {
        let hosting = NSHostingView(rootView: view)
        hosting.frame = NSRect(origin: .zero, size: size)
        // Borderless: a titled window is moved onto the screen, where the pointer may hover it.
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30000, y: -30000), size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = hosting
        window.orderFrontRegardless()
        defer { window.orderOut(nil); window.contentView = nil }
        let d = Date().addingTimeInterval(0.8)
        while Date() < d { RunLoop.main.run(until: Date().addingTimeInterval(0.02)); hosting.layoutSubtreeIfNeeded() }
        let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds)!
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        try rep.representation(using: .png, properties: [:])!.write(to: url)
    }
}
