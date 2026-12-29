import AppKit
import Foundation
import XCTest
import FugueControlProtocol
@testable import FugueDeck

/// End-to-end live WKWebView + DeckOpenURLListener tests for `#29` Sidebar Browser Use:
/// per-(thread, id) isolation, Shadow DOM + same-origin iframe traversal, DOM snapshot refs,
/// fill, select, hover, click, press, scroll, wait --network-idle, eval, console & network capture,
/// full-page PNG screenshot, ephemeral data store, external domain approval, and user "停止" takeover.
@MainActor
final class DeckBrowserUseTests: XCTestCase {
    private var tempDir: URL!
    private var htmlURL: URL!
    private var page2URL: URL!
    private var socketPath = ""

    override func setUp() async throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("fugue-browser-use-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let iframeURL = tempDir.appendingPathComponent("frame.html")
        try """
        <!doctype html>
        <html><body>
          <button id="frame-btn" onclick="window.parent.postMessage('iframe-clicked', '*')">Frame Button</button>
        </body></html>
        """.write(to: iframeURL, atomically: true, encoding: .utf8)

        page2URL = tempDir.appendingPathComponent("page2.html")
        try """
        <!doctype html>
        <html><head><title>Page Two</title></head><body><h1>Second Page</h1></body></html>
        """.write(to: page2URL, atomically: true, encoding: .utf8)

        htmlURL = tempDir.appendingPathComponent("index.html")
        let html = """
        <!doctype html>
        <html>
        <head><meta charset="utf-8"><title>Fugue Browser Use Fixture</title></head>
        <body style="height: 2400px;">
          <h1>Test Page</h1>
          <form id="f" onsubmit="event.preventDefault(); document.getElementById('out').textContent='Submitted: ' + document.getElementById('name').value + '/' + document.getElementById('plan').value; console.log('submitted:' + document.getElementById('name').value);">
            <input id="name" type="text" placeholder="Your name" />
            <select id="plan">
              <option value="free">Free</option>
              <option value="pro">Pro Plan</option>
            </select>
            <button id="go" type="submit">Submit</button>
          </form>
          <button id="hover-btn" onmouseover="document.getElementById('hover-out').textContent='hovered'">Hover Me</button>
          <div id="hover-out">cold</div>
          <div id="shadow-host"></div>
          <iframe id="subframe" srcdoc="<!doctype html><html><body><button id='frame-btn' onclick=&quot;window.parent.postMessage('iframe-clicked', '*')&quot;>Frame Button</button></body></html>" width="200" height="80"></iframe>
          <div id="out">Idle</div>
          <div id="shadow-out">none</div>
          <div id="frame-out">none</div>
          <script>
            console.log('fixture-loaded');
            const host = document.getElementById('shadow-host');
            const root = host.attachShadow({ mode: 'open' });
            root.innerHTML = '<button id="sbtn">Shadow Action</button>';
            root.getElementById('sbtn').addEventListener('click', () => {
              document.getElementById('shadow-out').textContent = 'shadow-clicked';
            });
            window.addEventListener('message', (e) => {
              if (e.data === 'iframe-clicked') document.getElementById('frame-out').textContent = 'frame-clicked';
            });
            // Trigger an XHR/fetch telemetry entry (will fail cleanly on nonexistent local file and record in network log).
            fetch('nonexistent-api.json').catch(() => {});
          </script>
        </body>
        </html>
        """
        try html.write(to: htmlURL, atomically: true, encoding: .utf8)

        let sockDir = "/tmp/fg-bu-\(getpid())-\(UUID().uuidString.prefix(5))"
        try FileManager.default.createDirectory(atPath: sockDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        socketPath = sockDir + "/deck.sock"
    }

    override func tearDown() async throws {
        unlink(socketPath)
        let sockDir = (socketPath as NSString).deletingLastPathComponent
        if sockDir.hasPrefix("/tmp/fg-bu-") {
            try? FileManager.default.removeItem(atPath: sockDir)
        }
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
    }

    func testFullBrowserUseWorkflowShadowDOMIframeNetworkScrollFullPageAndGuards() async throws {
        let store = DeckStore(autoStart: false, localControlDirectory: tempDir.appendingPathComponent("ctrl").path)
        defer { store.shutdownAllTransports() }
        store.selectedHostID = "local"
        store.selectedSessionID = "session:s1"
        store.selectedWindowID = "window:w1"
        let manager = DeckBrowserManager()

        // 1. Navigate to real HTML page in isolated page `--id app`.
        let navReply = await manager.handleCommand(
            ["op": "browser", "action": "navigate", "url": htmlURL.absoluteString, "id": "app"],
            store: store,
            windowShown: true
        )
        XCTAssertEqual(navReply["ok"] as? Bool, true, "navigate failed: \(navReply)")
        XCTAssertEqual(navReply["title"] as? String, "Fugue Browser Use Fixture")

        // 2. Per-(thread, id) isolation + ephemeral non-persistent cookie store.
        let modelApp = manager.model(threadKey: store.previewOwnerKey, pageID: "app")
        let modelDocs = manager.model(threadKey: store.previewOwnerKey, pageID: "docs", ephemeral: true)
        let modelOtherThread = manager.model(threadKey: "other::thread", pageID: "app")
        XCTAssertFalse(modelApp === modelDocs)
        XCTAssertFalse(modelApp === modelOtherThread)
        XCTAssertFalse(modelApp.ephemeral)
        XCTAssertTrue(modelDocs.ephemeral)
        XCTAssertEqual(manager.pageIDsByThread[store.previewOwnerKey], ["app", "docs"])

        // 3. Snapshot pierces open Shadow DOM and same-origin <iframe>!
        let snapReply = await manager.handleCommand(
            ["op": "browser", "action": "snapshot", "id": "app", "interactive_only": "true"],
            store: store,
            windowShown: true
        )
        XCTAssertEqual(snapReply["ok"] as? Bool, true)
        let snapText = try XCTUnwrap(snapReply["snapshot"] as? String)
        XCTAssertTrue(snapText.contains("Shadow Action"), "snapshot should pierce open Shadow DOM: \(snapText)")
        XCTAssertTrue(snapText.contains("Frame Button"), "snapshot should pierce same-origin iframe: \(snapText)")

        let elements = try XCTUnwrap(snapReply["elements"] as? [[String: Any]])
        let inputRef = try XCTUnwrap(elements.first { ($0["tag"] as? String) == "input" }?["ref"] as? String)
        let selectRef = try XCTUnwrap(elements.first { ($0["tag"] as? String) == "select" }?["ref"] as? String)
        let submitRef = try XCTUnwrap(elements.first { ($0["text"] as? String) == "Submit" }?["ref"] as? String)
        let hoverRef = try XCTUnwrap(elements.first { ($0["text"] as? String) == "Hover Me" }?["ref"] as? String)
        let shadowBtnRef = try XCTUnwrap(elements.first { ($0["text"] as? String) == "Shadow Action" }?["ref"] as? String)
        let frameBtnRef = try XCTUnwrap(elements.first { ($0["text"] as? String) == "Frame Button" }?["ref"] as? String)

        // 4. Fill input, select dropdown option by label, click submit.
        let fillReply = await manager.handleCommand(
            ["op": "browser", "action": "fill", "id": "app", "target": inputRef, "value": "Fugue"],
            store: store, windowShown: true
        )
        XCTAssertEqual(fillReply["ok"] as? Bool, true)

        let selectReply = await manager.handleCommand(
            ["op": "browser", "action": "select", "id": "app", "target": selectRef, "value": "Pro Plan"],
            store: store, windowShown: true
        )
        XCTAssertEqual(selectReply["ok"] as? Bool, true)

        let submitReply = await manager.handleCommand(
            ["op": "browser", "action": "click", "id": "app", "target": submitRef],
            store: store, windowShown: true
        )
        XCTAssertEqual(submitReply["ok"] as? Bool, true)

        let waitReply = await manager.handleCommand(
            ["op": "browser", "action": "wait", "id": "app", "text": "Submitted: Fugue/pro", "timeout_ms": "3000"],
            store: store, windowShown: true
        )
        XCTAssertEqual(waitReply["ok"] as? Bool, true, "wait failed: \(waitReply)")

        // 5. Hover, Shadow DOM click, and same-origin iframe click!
        let hoverReply = await manager.handleCommand(
            ["op": "browser", "action": "hover", "id": "app", "target": hoverRef],
            store: store, windowShown: true
        )
        XCTAssertEqual(hoverReply["ok"] as? Bool, true)

        let shadowClickReply = await manager.handleCommand(
            ["op": "browser", "action": "click", "id": "app", "target": shadowBtnRef],
            store: store, windowShown: true
        )
        XCTAssertEqual(shadowClickReply["ok"] as? Bool, true)

        let frameClickReply = await manager.handleCommand(
            ["op": "browser", "action": "click", "id": "app", "target": frameBtnRef],
            store: store, windowShown: true
        )
        XCTAssertEqual(frameClickReply["ok"] as? Bool, true)

        let evalStates = await manager.handleCommand(
            ["op": "browser", "action": "eval", "id": "app",
             "script": "[document.getElementById('hover-out').textContent, document.getElementById('shadow-out').textContent, document.getElementById('frame-out').textContent]"],
            store: store, windowShown: true
        )
        XCTAssertEqual(evalStates["value"] as? [String], ["hovered", "shadow-clicked", "frame-clicked"])

        // 6. Scroll page and verify scrollY advances.
        let scrollReply = await manager.handleCommand(
            ["op": "browser", "action": "scroll", "id": "app", "direction": "down", "px": "500"],
            store: store, windowShown: true
        )
        XCTAssertEqual(scrollReply["ok"] as? Bool, true)
        let scrollY = (await manager.handleCommand(
            ["op": "browser", "action": "eval", "id": "app", "script": "Math.round(window.scrollY)"],
            store: store, windowShown: true
        ))["value"] as? Int
        XCTAssertGreaterThan(scrollY ?? 0, 100)

        // 7. Wait --network-idle + read network log & console log.
        let idleReply = await manager.handleCommand(
            ["op": "browser", "action": "wait", "id": "app", "network_idle": "true", "timeout_ms": "3000"],
            store: store, windowShown: true
        )
        XCTAssertEqual(idleReply["ok"] as? Bool, true, "network-idle failed: \(idleReply)")

        let netReply = await manager.handleCommand(
            ["op": "browser", "action": "network", "id": "app"],
            store: store, windowShown: true
        )
        XCTAssertEqual(netReply["ok"] as? Bool, true)
        let netEntries = try XCTUnwrap(netReply["entries"] as? [[String: Any]])
        XCTAssertTrue(netEntries.contains { ($0["url"] as? String ?? "").contains("nonexistent-api.json") },
                      "network log should capture fetch call: \(netEntries)")

        let consoleReply = await manager.handleCommand(
            ["op": "browser", "action": "console", "id": "app", "clear": "true"],
            store: store, windowShown: true
        )
        XCTAssertEqual(consoleReply["ok"] as? Bool, true)
        let entries = try XCTUnwrap(consoleReply["entries"] as? [[String: Any]])
        XCTAssertTrue(entries.compactMap { $0["message"] as? String }.contains { $0.contains("submitted:Fugue") })

        // 8. Full-page PNG screenshot captures taller than viewport height (body is 2400px).
        let fullShotPath = tempDir.appendingPathComponent("full.png").path
        let shotReply = await manager.handleCommand(
            ["op": "browser", "action": "screenshot", "id": "app", "out": fullShotPath, "full_page": "true"],
            store: store, windowShown: true
        )
        XCTAssertEqual(shotReply["ok"] as? Bool, true, "screenshot failed: \(shotReply)")
        let pngData = try Data(contentsOf: URL(fileURLWithPath: fullShotPath))
        XCTAssertEqual(Array(pngData.prefix(4)), [0x89, 0x50, 0x4E, 0x47], "PNG signature")
        let shotHeight = (shotReply["height"] as? Int) ?? 0
        XCTAssertGreaterThan(shotHeight, 1000, "full-page screenshot should capture beyond 720px viewport")

        // 9. Back / forward history navigation.
        let nav2Reply = await manager.handleCommand(
            ["op": "browser", "action": "navigate", "url": page2URL.absoluteString, "id": "app"],
            store: store, windowShown: true
        )
        XCTAssertEqual(nav2Reply["title"] as? String, "Page Two")

        let backReply = await manager.handleCommand(
            ["op": "browser", "action": "back", "id": "app"],
            store: store, windowShown: true
        )
        XCTAssertEqual(backReply["ok"] as? Bool, true)
        XCTAssertEqual(backReply["title"] as? String, "Fugue Browser Use Fixture")

        // 10. External domain approval guard blocks unapproved external domain when enabled.
        manager.requireExternalDomainApproval = true
        let navTask = Task {
            await manager.handleCommand(
                ["op": "browser", "action": "navigate", "url": "https://example.com/", "id": "app"],
                store: store, windowShown: true
            )
        }
        try? await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(manager.pendingDomainApproval?.host, "example.com")
        manager.resolvePendingDomainApproval(allow: false, remember: false)
        let denied = await navTask.value
        XCTAssertEqual(denied["ok"] as? Bool, false)
        XCTAssertEqual(denied["error"] as? String, "the user declined access to the external domain example.com")
        manager.requireExternalDomainApproval = false

        // 11. User clicks "停止" -> subsequent agent actions are blocked until resumed.
        manager.stopAgentControl()
        let blockedReply = await manager.handleCommand(
            ["op": "browser", "action": "snapshot", "id": "app"],
            store: store, windowShown: true
        )
        XCTAssertEqual(blockedReply["ok"] as? Bool, false)
        XCTAssertEqual(blockedReply["error"] as? String, "the user stopped the agent's browser actions; wait until they allow them again in Fugue Agents")
        manager.resumeAgentControl()

        // 12. End-to-end socket round-trip via DeckOpenURLListener + BrowserCommand.sendRequest.
        let listener = DeckOpenURLListener(
            path: socketPath,
            browserHandler: { line in
                await manager.handleCommandJSON(line, store: store, windowShown: true)
            },
            handler: { _ in .success(true) }
        )
        XCTAssertTrue(listener.start())
        defer { listener.stop() }

        let sock = self.socketPath
        let socketReply: Result<[String: Any], LocalControlFailure> = await Task.detached {
            BrowserCommand.sendRequest(
                ["op": "browser", "action": "eval", "id": "app", "script": "document.title"],
                socketPath: sock,
                timeoutSec: 5
            )
        }.value
        switch socketReply {
        case .failure(let err):
            XCTFail("socket round-trip failed: \(err.localizedDescription)")
        case .success(let obj):
            XCTAssertEqual(obj["ok"] as? Bool, true)
            XCTAssertEqual(obj["value"] as? String, "Fugue Browser Use Fixture")
        }

        // 13. Close removes page cleanly.
        let closeReply = await manager.handleCommand(
            ["op": "browser", "action": "close", "id": "app"],
            store: store, windowShown: true
        )
        XCTAssertEqual(closeReply["ok"] as? Bool, true)
        XCTAssertEqual(closeReply["closed"] as? Bool, true)
    }
}
