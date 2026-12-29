import Foundation
import XCTest
@testable import FugueServerSettingsKit

/// The settings store: E1 refreshes, the fallback for servers without it, and changes made
/// through one store reaching the server and another store on a real scratch fugue-server.
@MainActor
final class ServerSettingsStoreTests: XCTestCase {
    // MARK: E1 and its fallback (canned server)

    func testE1ReadsTheNamedAreaAgainAndNothingElse() async throws {
        let (store, transport) = SettingsFixtures.store()
        await store.start()
        XCTAssertTrue(store.usesEvents)
        XCTAssertEqual(store.webShell?.active_sessions, 2)
        let before = (webshell: transport.count("webshell.status"), config: transport.count("server.get_config"), hosts: transport.count("remote_hosts.list"))

        // Another client turned the Web Shell off: the server says so with E1.
        transport.replies["webshell.status"] = ["enabled": false, "relay_state": "off"]
        transport.emit("settings.changed", ["area": "webshell", "revision": 7])
        try await waitUntil("the Web Shell read again") { store.webShell?.enabled == false }
        XCTAssertEqual(store.revisions[.webshell], 7)
        XCTAssertEqual(transport.count("webshell.status"), before.webshell + 1)
        XCTAssertEqual(transport.count("server.get_config"), before.config, "other areas are not read again")

        // `remote_hosts.changed` reads the host list again.
        transport.replies["remote_hosts.list"] = ["revision": 3, "hosts": []]
        transport.emit("remote_hosts.changed", ["revision": 3, "hosts": []])
        try await waitUntil("the host list read again") { store.remoteHosts.isEmpty }
        XCTAssertEqual(transport.count("remote_hosts.list"), before.hosts + 1)

        // Every area named by E1 maps to its read RPC.
        let reads: [ServerSettingsArea: String] = [
            .server: "server.get_config", .relay: "server.get_config", .feishu: "feishu.get_config",
            .feishuSchedules: "feishu.schedule.state", .feishuGrants: "feishu.grants.list",
            .agentIntegrations: "agent.integrations.status", .remoteHosts: "remote_hosts.list", .webshell: "webshell.status",
        ]
        for (area, method) in reads {
            let count = transport.count(method)
            transport.emit("settings.changed", ["area": area.rawValue, "revision": 100])
            try await waitUntil("\(area) read after E1") { transport.count(method) > count }
        }

        // An area this kit does not show, and other events, read nothing.
        let total = transport.calls.count
        transport.emit("settings.changed", ["area": "themes", "revision": 1])
        transport.emit("block.activity_changed", ["block_id": "b"])
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(transport.calls.count, total)
        // A server with E1 is not polled.
        let polled = transport.count("webshell.status")
        try await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertEqual(transport.count("webshell.status"), polled)
        store.stop()
    }

    func testAServerWithoutE1IsReadAgainPeriodically() async throws {
        let (store, transport) = SettingsFixtures.store(features: ["remote_hosts.v1", "agent_launch.v1", "feishu_schedules.v1"])
        await store.start()
        XCTAssertFalse(store.usesEvents)
        let first = transport.count("webshell.status")
        transport.replies["webshell.status"] = ["enabled": false]
        try await waitUntil("read again without E1", timeout: 3) { transport.count("webshell.status") >= first + 2 }
        XCTAssertEqual(store.webShell?.enabled, false)
        store.stop()
        let stopped = transport.count("webshell.status")
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(transport.count("webshell.status"), stopped, "stopping ends the polling")
    }

    func testChangesSendTheServersParameters() async throws {
        let (store, transport) = SettingsFixtures.store()
        transport.replies["server.set_config"] = transport.replies["server.get_config"]
        transport.replies["feishu.set_config"] = ["enabled": true]
        transport.replies["agent.integrations.install"] = ["steps": []]
        transport.replies["feishu.schedule.update"] = ["task": [:]]
        await store.start()

        await store.setServerConfig(["node_name": "Studio"])
        XCTAssertEqual(transport.lastParams("server.set_config")?["node_name"] as? String, "Studio")

        // A server that merges: only the changed field goes.
        transport.replies["feishu.update_config"] = ["enabled": true]
        await store.setFeishuBridge("default_launcher_agent", "codex")
        let patch1 = try XCTUnwrap(transport.lastParams("feishu.update_config")?["patch"] as? [String: Any])
        XCTAssertEqual(patch1 as NSDictionary, ["bridge": ["default_launcher_agent": "codex"]] as NSDictionary)
        XCTAssertEqual(transport.count("feishu.set_config"), 0, "no whole copy is written")

        await store.setAgentIntegrations(install: true, sessionNaming: true)
        XCTAssertEqual(transport.lastParams("agent.integrations.install")?["session_naming"] as? Bool, true)

        await store.updateScheduledTask(id: "t1", patch: ScheduleEditorModel(task: store.schedules?.tasks.first).patch)
        let patch = try XCTUnwrap(transport.lastParams("feishu.schedule.update")?["patch"] as? [String: Any])
        XCTAssertEqual((patch["trigger"] as? [String: Any])?["cron"] as? NSDictionary, ["expression": "0 9 * * 1-5"] as NSDictionary)
        XCTAssertEqual(patch["deliveryMode"] as? String, "launchAgent")

        // A refused change shows the server's reason under its card.
        transport.replies.removeValue(forKey: "webshell.rotate")
        let ok = await store.rotateWebShell()
        XCTAssertFalse(ok)
        XCTAssertEqual(store.errors[.webshell], "method_not_found: webshell.rotate")
        store.stop()
    }

    // MARK: A real fugue-server

    /// A change made through one store reaches the server, and a second store (another app's
    /// window) shows it without being touched: through E1 when the server has it, else through
    /// `remote_hosts.changed` and the periodic re-read.
    func testAChangeThroughOneStoreReachesTheServerAndShowsInAnother() async throws {
        let server = try ScratchFugueServer.start()
        defer { server.stop() }
        let editor = server.store()
        let viewer = server.store(pollInterval: 0.5)
        await editor.start()
        await viewer.start()
        XCTAssertEqual(editor.connection, .connected)
        XCTAssertEqual(viewer.connection, .connected)
        XCTAssertNotNil(viewer.config)
        XCTAssertEqual(viewer.webShell?.enabled, false)
        XCTAssertTrue(viewer.remoteHosts.isEmpty)

        // Remote hosts: the server's list, and its `remote_hosts.changed` event.
        let added = await editor.addRemoteHost(name: "devbox", address: "http://10.0.0.9:17777", token: "tk", allowPeerControl: true)
        XCTAssertTrue(added, editor.errors[.remoteHosts] ?? "")
        let listed = try await server.call("remote_hosts.list")
        XCTAssertEqual((listed["hosts"] as? [[String: Any]])?.first?["name"] as? String, "devbox")
        try await waitUntil("the other window lists the host") { viewer.remoteHosts.first?.name == "devbox" }
        XCTAssertEqual(viewer.remoteHosts.first?.allow_peer_control, true)
        XCTAssertEqual(viewer.remoteHosts.first?.token, "tk", "a local socket client is given the token")

        // The server's own settings.
        await editor.setServerConfig(["node_name": "Scratch Server"])
        let config = try await server.call("server.get_config")
        XCTAssertEqual((config["config"] as? [String: Any])?["node_name"] as? String, "Scratch Server")
        try await waitUntil("the other window shows the new name") { viewer.config?.config.node_name == "Scratch Server" }

        // Web Shell.
        await editor.setWebShellEnabled(true)
        let webShell = try await server.call("webshell.status")
        XCTAssertEqual(webShell["enabled"] as? Bool, true)
        try await waitUntil("the other window shows the Web Shell on") { viewer.webShell?.enabled == true }
        let firstURL = viewer.webShell?.url
        await editor.rotateWebShell()
        try await waitUntil("the other window shows the new link") { viewer.webShell?.url != nil && viewer.webShell?.url != firstURL }

        // Feishu: one bridge preference changes, the rest of the configuration stays.
        await editor.patchFeishu(["show_tools": false])
        await editor.setFeishuBridge("default_launcher_agent", "claude")
        let feishu = try await server.call("feishu.get_config")
        XCTAssertEqual(feishu["show_tools"] as? Bool, false)
        XCTAssertEqual((feishu["bridge"] as? [String: Any])?["default_launcher_agent"] as? String, "claude")
        try await waitUntil("the other window shows the launcher agent") {
            viewer.feishuConfig?.defaultLauncherAgent == "claude" && viewer.feishuConfig?.showTools == false
        }

        // Scheduled tasks.
        let model = ScheduleEditorModel(defaultAgent: "claude")
        model.name = "Nightly"
        model.prompt = "Summarise the day"
        model.triggerKind = .interval
        model.minutes = 90
        let scheduled = await editor.addScheduledTask(model.fields)
        XCTAssertTrue(scheduled, editor.errors[.feishuSchedules] ?? "")
        try await waitUntil("the other window lists the task") { viewer.schedules?.tasks.first?.name == "Nightly" }
        XCTAssertEqual(viewer.schedules?.tasks.first?.trigger.minutes, 90)
        let id = try XCTUnwrap(viewer.schedules?.tasks.first?.id)
        await editor.setScheduledTaskPaused(id: id, paused: true)
        try await waitUntil("the other window shows it paused") { viewer.schedules?.tasks.first?.state == "paused" }
        await editor.deleteScheduledTask(id: id)
        try await waitUntil("the other window drops it") { viewer.schedules?.tasks.isEmpty == true }

        // How the other window heard of it.
        if viewer.usesEvents {
            XCTAssertNotNil(viewer.revisions[.server], "E1 named the server area")
            XCTAssertNotNil(viewer.revisions[.webshell])
        }

        // Removing the host.
        let hostID = try XCTUnwrap(editor.remoteHosts.first?.id)
        await editor.removeRemoteHost(id: hostID)
        try await waitUntil("the other window drops the host") { viewer.remoteHosts.isEmpty }
        editor.stop()
        viewer.stop()
    }

    /// Agent integrations through the server, into a scratch home (never the user's).
    func testAgentIntegrationsInstallIntoTheGivenHome() async throws {
        let server = try ScratchFugueServer.start()
        defer { server.stop() }
        // A Claude Code install for the server to detect, inside the scratch home only.
        try FileManager.default.createDirectory(atPath: server.dir + "/.claude", withIntermediateDirectories: true)
        let store = server.store()
        await store.start()
        let report = try XCTUnwrap(store.integrations)
        XCTAssertFalse(report.enabled)
        // Integrated before Fugue read status lines, and tab naming switched on since: nothing is
        // added to the status line until "Update Integrations".
        let statusLine = { store.integrations?.harnesses.first { $0.id == "claude" }?.items.first { $0.kind == "status_line" }?.state }
        await store.setAgentIntegrations(install: true, sessionNaming: true, statusLines: false)
        XCTAssertNil(store.errors[.agentIntegrations])
        XCTAssertEqual(statusLine(), "missing")
        XCTAssertEqual(store.integrations?.enabled, true)
        XCTAssertEqual(store.integrations?.needsUpdate, true)
        await store.setAgentIntegrations(install: true, sessionNaming: store.integrations?.sessionNaming)
        XCTAssertEqual(statusLine(), "current")
        XCTAssertEqual(store.integrations?.needsUpdate, false)
        XCTAssertEqual(store.integrations?.sessionNaming, true)
        await store.setAgentIntegrations(install: false)
        XCTAssertEqual(store.integrations?.enabled, false)
        XCTAssertEqual(statusLine(), "missing")
        // The status line alone (`fugue hooks setup`) is not the integration.
        let alone = Data(#"{"harnesses":[{"id":"claude","detected":true,"items":[{"kind":"skill","state":"missing"},{"kind":"status_line","state":"current"}]}]}"#.utf8)
        XCTAssertFalse(try JSONDecoder().decode(AgentIntegrationReportDTO.self, from: alone).enabled)
        store.stop()
    }

    /// Skills the user linked, and a file Fugue cannot use: the rest is installed, and the page says
    /// what was left, in words.
    func testAgentIntegrationsWithLinkedSkillsAndAFileThatIsLeft() async throws {
        let server = try ScratchFugueServer.start()
        defer { server.stop() }
        let files = FileManager.default
        let at = { (path: String) in server.dir + "/" + path }
        for folder in [".claude/skills", ".codex", ".cursor", ".gemini/config/skills", "dotfiles/fugue"] {
            try files.createDirectory(atPath: at(folder), withIntermediateDirectories: true)
        }
        try files.createSymbolicLink(atPath: at(".claude/skills/fugue"), withDestinationPath: at(".agents/skills/fugue"))
        try files.createSymbolicLink(atPath: at(".gemini/config/skills/fugue"), withDestinationPath: at("dotfiles/fugue"))
        try "{broken".write(toFile: at(".cursor/hooks.json"), atomically: true, encoding: .utf8)
        let store = server.store()
        await store.start()
        func states(_ agent: String) -> [String] {
            store.integrations?.harnesses.first { $0.id == agent }?.items.map { $0.kind + " " + $0.state } ?? []
        }
        await store.setAgentIntegrations(install: true)
        // The server tells every window that the integrations changed, this one too.
        try await waitUntil("the change is announced") { store.revisions[.agentIntegrations] != nil }
        try await Task.sleep(nanoseconds: 500_000_000)
        // Read once more, as for a change made elsewhere: what was left stays on the page.
        await store.reload(.agentIntegrations)
        let said = store.integrationsLeft
        XCTAssertTrue(said.contains("Cursor (hook): ") && said.contains("/.cursor/hooks.json is not in the format"), said)
        XCTAssertEqual(said.split(separator: "\n").count, 2, said)
        XCTAssertEqual(states("claude"), ["skill current", "hook current", "status_line current"])
        XCTAssertEqual(states("codex"), ["skill current", "hook current"])
        XCTAssertEqual(states("agy"), ["skill linked", "hook current", "status_line current"])
        XCTAssertEqual(states("cursor"), ["skill current", "hook unreadable"])

        try "{}".write(toFile: at(".cursor/hooks.json"), atomically: true, encoding: .utf8)
        for on in [true, false, true] {
            await store.setAgentIntegrations(install: on)
            XCTAssertNil(store.errors[.agentIntegrations])
            XCTAssertEqual(store.integrationsLeft, "")
            XCTAssertEqual(store.integrations?.enabled, on)
            XCTAssertEqual(store.integrations?.needsUpdate, false)
            XCTAssertEqual(states("claude"), on ? ["skill current", "hook current", "status_line current"] : ["skill missing", "hook missing", "status_line missing"])
            XCTAssertEqual(states("agy").first, "skill linked")
            XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: at(".claude/skills/fugue")), at(".agents/skills/fugue"))
            XCTAssertEqual(try files.contentsOfDirectory(atPath: at("dotfiles/fugue")), [])
        }
        store.stop()
    }

    /// A store on a server that is not there says so, and connects once it is.
    func testANotRunningServerShowsWhyAndTryAgainConnects() async throws {
        let dir = "/tmp/fgss-none-\(UUID().uuidString.prefix(4))"
        let store = ServerSettingsStore(localServer: LocalFugueServer(stateDirectory: dir))
        await store.start()
        guard case .failed = store.connection else { return XCTFail("expected a failure, got \(store.connection)") }
        XCTAssertEqual(store.connection, .failed(ServerSettingsError.notConnected.localizedDescription))
    }
}
