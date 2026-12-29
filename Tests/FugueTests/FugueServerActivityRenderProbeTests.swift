import AppKit
import SwiftUI
import XCTest
@testable import Fugue
import FugueTestDefaults

/// With `FUGUE_DECK_RENDER_DIR` set, saves Fugue's sidebar (tabs, then Show Activity) and the
/// horizontal Activity panel, light and dark in Simplified Chinese, for tabs whose state comes
/// from a real debug fugue-server's activity (`activity.v1`): a done tab out of view (unseen
/// dot), a working tab, a tab working only on background work, a blocked tab, a split whose
/// focused shell is done while its agent works (the tab shows the agent: D2), and a failed tab in
/// a second session. Skipped otherwise.
final class FugueServerActivityRenderProbeTests: XCTestCase {
    private func spin(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
    private func runLoop(until timeout: TimeInterval, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    private func osc(_ fields: String) -> String { "printf '\\033]7501;\(fields)\\007'" }
    private func b64(_ text: String) -> String { Data(text.utf8).base64EncodedString().replacingOccurrences(of: "=", with: "") }

    func testRenderServerActivity() throws {
        guard let dir = ProcessInfo.processInfo.environment["FUGUE_DECK_RENDER_DIR"] else { throw XCTSkip("FUGUE_DECK_RENDER_DIR not set") }
        let bin = TestServerBinary.url(.debug).path
        guard FileManager.default.isExecutableFile(atPath: bin) else { throw XCTSkip("build server/ first") }
        let stateDir = URL(fileURLWithPath: "/tmp/fg-actr-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bin)
        proc.arguments = ["--state-dir", stateDir.path, "--socket", stateDir.appendingPathComponent("server.sock").path,
                          "--control-socket", stateDir.appendingPathComponent("control.sock").path,
                          "--http-bind", "127.0.0.1:0", "--relay", "none"]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        defer { proc.terminate(); proc.waitUntilExit(); try? FileManager.default.removeItem(at: stateDir) }
        let client = FugueServerClient(stateDirectory: stateDir)
        XCTAssertTrue(runLoop(until: 5) { client.tryConnect() })
        defer { client.disconnect() }

        let language = Localization.shared.language
        Localization.shared.set(.simplifiedChinese)
        defer { Localization.shared.set(language) }
        let suite = TestDefaults.name("fugue-server-activity-render-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defaults.set("left", forKey: "tabStyle")
        defaults.set(AppLanguage.simplifiedChinese.rawValue, forKey: AppLanguage.defaultsKey)
        let store = WorkspaceSessionStore()
        func session(_ label: String) throws -> WorkspaceModel {
            let dto = try client.createSession(label: label, cwd: "/tmp", command: ["/bin/sh"], cols: 80, rows: 24)
            let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false, sessionStore: store,
                                       controlID: dto.uuid, serverClient: client)
            model.attachToServerSession(dto, client: client)
            return model
        }
        let sessionA = try session("fugue")
        let sessionB = try session("deck")
        let window = WorkspaceWindow(model: sessionA)
        defer {
            window.close()
            sessionA.closeAll(); sessionB.closeAll()
            defaults.removeTestSuite(named: suite)
        }
        window.alphaValue = 0; window.orderBack(nil)
        sessionA.tabStyle = .left
        sessionA.sidebarVisible = true

        func label(_ model: WorkspaceModel, _ pane: TerminalPane, _ text: String) {
            if let tab = model.tabs.first(where: { $0.paneIDs.contains(pane.id) }) { _ = try? model.setTabLabel(tab.id, label: text) }
        }
        let done = try XCTUnwrap(sessionA.focusedPane)
        label(sessionA, done, "Done")
        let working = try XCTUnwrap(sessionA.newTab(command: TerminalLaunchCommand(arguments: ["/bin/sh"])))
        label(sessionA, working, "Working")
        let background = try XCTUnwrap(sessionA.newTab(command: TerminalLaunchCommand(arguments: ["/bin/sh"])))
        label(sessionA, background, "Background")
        let blocked = try XCTUnwrap(sessionA.newTab(command: TerminalLaunchCommand(arguments: ["/bin/sh"])))
        label(sessionA, blocked, "Blocked")
        let splitShell = try XCTUnwrap(sessionA.newTab(command: TerminalLaunchCommand(arguments: ["/bin/sh"])))
        label(sessionA, splitShell, "Split")
        let splitAgent = try XCTUnwrap(sessionA.split(.right, pane: splitShell.id, command: TerminalLaunchCommand(arguments: ["/bin/sh"]), focus: false))
        let failed = try XCTUnwrap(sessionB.focusedPane)
        label(sessionB, failed, "Failed")
        // A tab the user looks at: the first one, which has nothing to report.
        let quiet = try XCTUnwrap(sessionA.newTab(command: TerminalLaunchCommand(arguments: ["/bin/sh"])))
        label(sessionA, quiet, "Quiet")
        spin(0.8)

        done.send(Data((osc("state=working:app=claude-code") + "; sleep 0.2; " + osc("state=done:app=claude-code") + "\n").utf8))
        working.send(Data((osc("state=working:app=claude-code:msg=\(b64("Thinking"))") + "\n").utf8))
        background.send(Data((osc("state=working:app=claude-code:msg=\(b64("1 shell still running"))") + "; "
            + osc("state=working:id=bq1:app=claude-code:title=\(b64("sleep 90"))") + "\n").utf8))
        blocked.send(Data((osc("state=blocked:kind=permission:app=codex:msg=\(b64("Allow edit?"))") + "\n").utf8))
        splitShell.send(Data((osc("state=done:id=job:app=make") + "\n").utf8))
        splitAgent.send(Data((osc("state=working:app=claude-code") + "\n").utf8))
        failed.send(Data((osc("state=error:app=codex:msg=\(b64("Exited 1"))") + "\n").utf8))
        XCTAssertTrue(runLoop(until: 8) {
            done.serverActivity?.phase == "done" && working.serverActivity?.phase == "working"
                && background.serverActivity?.working?.sub == "background_only" && blocked.serverActivity?.phase == "blocked"
                && splitAgent.serverActivity?.phase == "working" && splitShell.serverActivity?.phase == "done"
                && failed.serverActivity?.phase == "error"
        }, "every tab reached its state")
        XCTAssertTrue(sessionA.tabStatusPane(try XCTUnwrap(sessionA.tabs.first { $0.paneIDs.contains(splitAgent.id) })) === splitAgent)

        let root = try XCTUnwrap(window.contentView)
        func capture(_ name: String, height: CGFloat = 480) throws {
            spin(0.8)
            root.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(root.bitmapImageRepForCachingDisplay(in: root.bounds))
            root.cacheDisplay(in: root.bounds, to: bitmap)
            let scale = CGFloat(bitmap.pixelsWide) / root.bounds.width
            let crop = CGRect(x: 0, y: 0, width: sessionA.sidebarWidth * scale, height: min(height * scale, CGFloat(bitmap.pixelsHigh)))
            let image = try XCTUnwrap(bitmap.cgImage?.cropping(to: crop))
            let png = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
        }
        func capturePanel(_ name: String, dark: Bool) throws {
            let view = NSHostingView(rootView: WorkspaceActivityView(model: sessionA).environment(\.colorScheme, dark ? .dark : .light))
            view.frame = NSRect(x: 0, y: 0, width: 300, height: 420)
            let panel = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            panel.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            panel.contentView = view
            panel.alphaValue = 0
            panel.orderBack(nil)
            defer { panel.close() }
            spin(0.6)
            view.layoutSubtreeIfNeeded()
            let fitting = view.fittingSize
            view.frame.size = NSSize(width: 300, height: max(60, fitting.height))
            panel.setContentSize(view.frame.size)
            spin(0.3)
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
        }
        for dark in [false, true] {
            sessionA.colorScheme = dark ? .dark : .light
            sessionB.colorScheme = dark ? .dark : .light
            if sessionA.sidebarShowsActivity { sessionA.toggleActivity() }
            try capture(dark ? "fugue-server-tabs-dark.png" : "fugue-server-tabs-light.png", height: 560)
            sessionA.toggleActivity()
            XCTAssertTrue(sessionA.sidebarShowsActivity)
            try capture(dark ? "fugue-server-activity-dark.png" : "fugue-server-activity-light.png", height: 560)
            sessionA.toggleActivity()
            var processes = sessionA.notifications
            processes.showProcessesInActivity = false
            sessionA.notifications = processes
            try capturePanel(dark ? "fugue-server-panel-dark.png" : "fugue-server-panel-light.png", dark: dark)
            processes.showProcessesInActivity = true
            sessionA.notifications = processes
        }
    }
}
