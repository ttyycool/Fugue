import AppKit
import ApplicationServices
import SwiftUI
import XCTest
@testable import FugueDeck

/// The composer's icon-only controls have names: VoiceOver and UI scripts read "发送", not the
/// symbol's own name ("向上", "正在同步"), and the model picker's agent icons say which agent.
/// The tree is read as an assistive app reads it, through the accessibility API.
@MainActor
final class DeckComposerAccessibilityTests: XCTestCase {
    private var windows: [NSWindow] = []

    override func setUp() async throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        // Registers the app with the accessibility server, as `NSApplicationMain` does; without
        // it the app shows assistive apps no windows.
        NSApp.finishLaunching()
        try XCTSkipUnless(AXIsProcessTrusted(), "reading the accessibility tree needs the Accessibility permission")
    }

    override func tearDown() async throws {
        windows.forEach { $0.orderOut(nil); $0.contentView = nil }
        windows = []
    }

    private func host<V: View>(_ view: V, size: NSSize) {
        let hosting = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30000, y: -30000), size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        window.orderFrontRegardless()
        windows.append(window)
        pump(0.6)
    }

    private func pump(_ t: TimeInterval) {
        let end = Date().addingTimeInterval(t)
        while Date() < end {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            windows.forEach { $0.contentView?.layoutSubtreeIfNeeded() }
        }
    }

    private struct Element: CustomStringConvertible {
        let role: String
        let name: String
        var description: String { "\(role) \"\(name)\"" }
    }

    /// Every element of this app's windows: role and name (description, else title). Asked from
    /// another thread while this one runs the loop that answers.
    private func tree() -> [Element] {
        let pid = getpid()
        let lock = NSLock()
        var result: [Element]?
        DispatchQueue.global().async {
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 5)
            func attr(_ e: AXUIElement, _ name: String) -> AnyObject? {
                var v: AnyObject?
                return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
            }
            var out: [Element] = []
            func walk(_ e: AXUIElement, depth: Int) {
                guard depth < 60 else { return }
                let role = attr(e, kAXRoleAttribute) as? String ?? ""
                let name = [kAXDescriptionAttribute, kAXTitleAttribute]
                    .compactMap { attr(e, $0) as? String }.first { !$0.isEmpty } ?? ""
                out.append(Element(role: role, name: name))
                for child in (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? [] { walk(child, depth: depth + 1) }
            }
            for window in (attr(app, kAXWindowsAttribute) as? [AXUIElement]) ?? [] { walk(window, depth: 0) }
            lock.lock(); result = out; lock.unlock()
        }
        let end = Date().addingTimeInterval(20)
        while Date() < end {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            lock.lock(); let done = result != nil; lock.unlock()
            if done { break }
        }
        lock.lock(); defer { lock.unlock() }
        return result ?? []
    }

    private func buttons(_ tree: [Element]) -> [String] {
        tree.filter { $0.role == kAXButtonRole || $0.role == kAXMenuButtonRole }.map(\.name)
    }

    func testTheSendButtonIsCalledSend() {
        let store = DeckStore(autoStart: false)
        store.loadDemoShowcase()
        store.setDraftText("hello", for: store.activeComposerKey)
        host(DeckComposerView(store: store, palette: .light, focusRequestCount: 0), size: NSSize(width: 760, height: 260))
        let names = buttons(tree())
        XCTAssertTrue(names.contains("发送"), "\(names)")
        XCTAssertFalse(names.contains("向上"), "\(names)")
        XCTAssertFalse(names.contains(""), "every button has a name: \(names)")
    }

    func testTheHandoffSendButtonSaysWhatItDoes() throws {
        let store = DeckStore(autoStart: false)
        store.loadDemoShowcase()
        let key = try XCTUnwrap(store.activeThreadKey)
        let target: DeckAgentPreset = store.currentThreadAgentPreset == .claude ? .codex : .claude
        store.pendingAgentSwitch = DeckPendingAgentSwitch(
            sourceThreadKey: key, targetHostID: DeckHostConfig.localMac.id, targetAgent: target,
            targetModelID: "", targetEffort: nil, targetAccessMode: store.activeAccessMode,
            targetPlanMode: false, carryContextSummary: true
        )
        store.setDraftText("hello", for: store.activeComposerKey)
        host(DeckComposerView(store: store, palette: .light, focusRequestCount: 0), size: NSSize(width: 760, height: 300))
        let names = buttons(tree())
        XCTAssertTrue(names.contains("切换至 \(target.shortName) 并发送"), "\(names)")
        XCTAssertFalse(names.contains("正在同步"), "\(names)")
        XCTAssertFalse(names.contains("bolt.shield"), "the permission chip's symbol is not an element of its own: \(names)")
    }

    func testThePickersAgentIconsAreNamed() {
        let store = DeckStore(autoStart: false)
        store.beginDraft(hostID: DeckHostConfig.localMac.id, cwd: FileManager.default.currentDirectoryPath, agent: .claude)
        host(DeckModelPickerPopover(store: store, palette: .light), size: NSSize(width: 600, height: 420))
        let names = buttons(tree())
        XCTAssertTrue(names.contains("已收藏模型"), "\(names)")
        for preset in store.listedAgents {
            XCTAssertTrue(names.contains { $0.hasPrefix(preset.shortName) }, "\(preset.shortName) in \(names)")
        }
        XCTAssertFalse(names.contains(""), "every button has a name: \(names)")
    }

    /// Every pick takes effect at once: the picker has no Done button; its levels are buttons.
    func testThePickerHasNoDoneButton() {
        let store = DeckStore(autoStart: false)
        store.beginDraft(hostID: DeckHostConfig.localMac.id, cwd: FileManager.default.currentDirectoryPath, agent: .claude)
        host(DeckModelPickerPopover(store: store, palette: .light), size: NSSize(width: 600, height: 420))
        let names = buttons(tree())
        XCTAssertFalse(names.contains("完成"), "\(names)")
        for level in ["Low", "Medium", "High", "Extra High", "Max"] {
            XCTAssertTrue(names.contains(level), "\(level) in \(names)")
        }
    }

    /// A Codex thread on the app-server: the speeds in the bottom bar, no Plan row (the
    /// composer's own Plan toggle stays where it is).
    func testThePickerOffersSpeedsAndNoPlanRow() {
        let store = DeckStore(autoStart: false)
        store.loadDemoShowcase()
        store.selectAppServerThread(provider: .codex, threadID: "codex-demo-1")
        host(DeckModelPickerPopover(store: store, palette: .light), size: NSSize(width: 600, height: 420))
        let names = buttons(tree())
        XCTAssertTrue(names.contains("标准"), "\(names)")
        XCTAssertTrue(names.contains("Fast"), "\(names)")
        XCTAssertFalse(names.contains { $0.contains("Plan") }, "\(names)")
    }
}
