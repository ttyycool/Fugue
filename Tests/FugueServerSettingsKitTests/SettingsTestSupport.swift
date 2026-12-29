import Foundation
import XCTest
@testable import FugueServerSettingsKit
import FugueTestDefaults

/// A fugue-server of this checkout (`server/target/debug/fugue-server`) in a scratch directory.
struct ScratchFugueServer {
    let process: Process
    let dir: String
    let port: Int

    var socketPath: String { dir + "/server.sock" }
    var local: LocalFugueServer { LocalFugueServer(stateDirectory: dir) }

    static func start(filePath: String = #filePath) throws -> ScratchFugueServer {
        let binary = TestServerBinary.url(.debug).path
        guard FileManager.default.isExecutableFile(atPath: binary) else {
            throw XCTSkip("build server/ first (cargo build --bin fugue-server)")
        }
        // Unix socket paths must stay short.
        let dir = "/tmp/fgss-\(UUID().uuidString.prefix(6))"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let port = 40_000 + Int.random(in: 0..<20_000)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = ["--state-dir", dir, "--http-bind", "127.0.0.1:\(port)", "--auth-token", "tok"]
        // Nothing of the user's Fugue: no FUGUE_* variable reaches the scratch server.
        process.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("FUGUE_") }
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        let server = ScratchFugueServer(process: process, dir: dir, port: port)
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline, !server.local.isRunning() { usleep(50_000) }
        guard server.local.isRunning() else {
            server.stop()
            XCTFail("the scratch server did not come up")
            throw XCTSkip("no server")
        }
        return server
    }

    func stop() {
        if process.isRunning {
            process.terminate()
            process.waitUntilExit()
        }
        try? FileManager.default.removeItem(atPath: dir)
    }

    /// A store on this server; agent integrations are looked for in `dir`, never the user's home.
    @MainActor
    func store(pollInterval: TimeInterval = 4) -> ServerSettingsStore {
        ServerSettingsStore(localServer: local, options: .init(pollInterval: pollInterval, integrationRoot: dir))
    }

    /// A raw RPC on its own connection.
    func call(_ method: String, _ params: [String: Any] = [:]) async throws -> [String: Any] {
        let client = ServerSettingsSocketClient(endpoint: .unixSocket(socketPath))
        defer { client.close() }
        try await client.connect()
        let data = try await client.call(method, params: params, timeout: 10)
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }
}

/// Canned answers, recorded calls and events on demand.
final class MockSettingsTransport: ServerSettingsTransport, @unchecked Sendable {
    private let lock = NSLock()
    var replies: [String: Any]
    private(set) var calls: [(method: String, params: [String: Any])] = []
    private var handler: (@Sendable (String, Data) -> Void)?
    /// A server on this Mac unless a test says otherwise.
    var local = true
    var isLocal: Bool { local }

    init(replies: [String: Any]) { self.replies = replies }

    func connect() async throws {}

    func call(_ method: String, params: [String: Any], timeout: TimeInterval) async throws -> Data {
        let reply: Any? = lock.withLock {
            calls.append((method, params))
            // A CLI method answers per subcommand when a test gives it one ("feishu.cli/chats").
            if let subcommand = params["subcommand"] as? String, let reply = replies[method + "/" + subcommand] { return reply }
            return replies[method]
        }
        guard let reply else { throw ServerSettingsError.server("method_not_found: \(method)") }
        return try JSONSerialization.data(withJSONObject: reply)
    }

    func setEventHandler(_ handler: @escaping @Sendable (String, Data) -> Void) { lock.withLock { self.handler = handler } }
    func setDisconnectHandler(_ handler: @escaping @Sendable () -> Void) {}
    func close() {}

    func emit(_ name: String, _ payload: [String: Any]) {
        let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{}".utf8)
        lock.withLock { handler }?(name, data)
    }

    func count(_ method: String) -> Int { lock.withLock { calls.filter { $0.method == method }.count } }
    func lastParams(_ method: String) -> [String: Any]? { lock.withLock { calls.last { $0.method == method }?.params } }
    /// The last call of a CLI method's subcommand.
    func lastParams(_ method: String, subcommand: String) -> [String: Any]? {
        lock.withLock { calls.last { $0.method == method && $0.params["subcommand"] as? String == subcommand }?.params }
    }
}

/// A server with every area filled in, as the renders and the event tests read it.
enum SettingsFixtures {
    /// Every feature, the settings-parity ones included.
    static let allFeatures = ["remote_hosts.v1", "agent_launch.v1", "busy_terminals.v1", "feishu_schedules.v1",
                              "feishu_registration.v1", "feishu_grants.v1", "settings_events.v1", "feishu_config_patch.v1",
                              "feishu_oauth.v1", "feishu_permissions.v1", "feishu_card_footer_test.v1", "web_terminal_agents.v1",
                              "permissions.v1", "agent_commands.v1"]

    static func replies(features: [String] = allFeatures) -> [String: Any] {
        let config: [String: Any] = [
            "http_port": 17777, "allow_lan": true, "auth_token": "s3cr3t-token", "relay_enabled": true,
            "relay_url": "https://relay.example.com", "relay_auth_token": "relay-tok", "tunnel_id": "mac-1234",
            "node_name": "Studio Mac",
        ]
        return [
            "server.version": ["protocol": 1, "version": "0.9.3", "features": features],
            "server.info": ["version": "0.9.3", "server_pid": 4242, "uptime_seconds": 7380, "state_dir": "/Users/me/Library/Application Support/Fugue/server",
                            "runtime_dir": "/tmp/fugue-501", "session_count": 2, "window_count": 5, "block_count": 7,
                            "server_socket": "/Users/me/Library/Application Support/Fugue/server/server.sock",
                            "mobile_url": "http://127.0.0.1:17777/mobile?token=s3cr3t-token",
                            "feishu_enabled": true, "feishu_state": "connected", "feishu_bot_name": "Fugue Bot", "relay_state": "connected",
                            "mobile_pairing": ["url": "https://relay.example.com/t/mac-1234/mobile?token=s3cr3t-token", "via": "relay"]],
            "server.get_config": [
                "config": config, "effective": config, "overridden": [], "path": "/Users/me/Library/Application Support/Fugue/server/server-config.json",
                "exposed_remotely": true,
                "http": ["listening": "0.0.0.0:17777", "base_url": "http://127.0.0.1:17777"],
                "mobile_pairing": ["url": "https://relay.example.com/t/mac-1234/mobile?token=s3cr3t-token", "via": "relay"],
                "relay": ["state": "connected", "public_url": "https://relay.example.com/t/mac-1234", "tunnel_id": "mac-1234"],
            ],
            "webshell.status": ["enabled": true, "has_token": true, "url": "https://relay.example.com/t/mac-1234/shell?token=abc",
                                "display_url": "https://relay.example.com/t/mac-1234/shell", "via": "relay", "relay_state": "connected",
                                "relay_public_url": "https://relay.example.com/t/mac-1234", "active_sessions": 2],
            "feishu.get_config": ["enabled": true, "domain": "feishu", "app_id": "cli_a1b2c3", "app_secret": "secret",
                                  "receive_id": "", "receive_id_type": "chat_id", "owner_open_id": "ou_owner123",
                                  "show_thinking": true, "show_tools": false,
                                  "bridge": ["default_launcher_agent": "claude", "group_session_layout": "flat",
                                             "card_footer_extension_command": "~/.fugue/scripts/card-footer.sh",
                                             "card_footer_extension_refresh_seconds": 30],
                                  "schedule": ["default_target": "direct", "tab_idle_close_hours": 12, "max_run_hours": 4, "use_dedicated_workspace": true,
                                               "failure_alert_threshold": 3, "default_title_template": "⏰ {{name}} {{date}}",
                                               "default_time_zone": "Asia/Shanghai", "workspace_name": "Nightly"]],
            "feishu.status": ["enabled": true, "connection_state": "connected", "bot_name": "Fugue Bot", "schedule_revision": 3],
            "feishu.schedule.state": ["revision": 3, "tasks": [
                ["id": "t1", "name": "Morning standup notes", "state": "active", "trigger": ["cron": ["expression": "0 9 * * 1-5"]],
                 "calendarDayType": "workday", "agent": "claude", "workingDirectory": "~/work", "prompt": "Summarise yesterday",
                 "target": "inherit", "deliveryMode": "launchAgent", "silent": false, "missedAlert": true,
                 "createdAt": "2026-12-01T01:00:00Z", "updatedAt": "2026-12-01T01:00:00Z", "nextRunAt": "2026-12-12T01:00:00Z",
                 "lastRunAt": "2026-12-11T01:00:00Z", "lastRunOutcome": "completed",
                 "stats": ["dispatched": 12, "completed": 11, "skipped": 3, "failed": 1, "missed": 0]],
                ["id": "t2", "name": "Check CI", "state": "paused", "trigger": ["interval": ["minutes": 30]],
                 "calendarDayType": "workday", "agent": "codex", "workingDirectory": "~", "prompt": "Check CI", "target": "direct",
                 "deliveryMode": "notifyOnly", "silent": false, "missedAlert": false,
                 "createdAt": "2026-12-01T01:00:00Z", "updatedAt": "2026-12-01T01:00:00Z"],
                ["id": "t3", "name": "Weekly report", "state": "active",
                 "trigger": ["cron": ["expression": "30 17 * * 5", "timeZoneID": "Asia/Singapore"]],
                 "calendarID": "cn", "calendarDayType": "workday", "agent": "codex", "model": "gpt-5", "effort": "high",
                 "workingDirectory": "~/reports", "prompt": "Write the weekly report", "target": "direct",
                 "deliveryMode": "launchAgent", "titleTemplate": "📊 {{name}} {{week}}",
                 "precondition": ["script": "#!/bin/bash\necho 1", "enabled": true], "silent": true, "missedAlert": true,
                 "tabIdleCloseHours": 2, "createdAt": "2026-12-01T01:00:00Z", "updatedAt": "2026-12-01T01:00:00Z"],
            ]],
            "feishu.cli": ["reply": ["authorized": true, "keepalive_enabled": true,
                                     "redirect_uri": "http://127.0.0.1:14580/oauth/feishu/callback",
                                     "account": ["app_id": "cli_a1b2c3", "open_id": "ou_owner123", "user_name": "Han Meimei",
                                                 "granted_scopes": ["docx:document", "drive:drive", "wiki:wiki"], "granted_scopes_count": 3,
                                                 "expires_at": "2026-12-11T09:00:00Z", "refresh_expires_at": "2026-12-18T07:00:00Z",
                                                 "access_valid": true, "refreshable": true]]],
            "feishu.permissions.audit": ["status": "missing", "required_count": 14, "granted_count": 12,
                                         "missing": ["im:message.group_msg", "im:chat:update"]],
            "feishu.card_footer.test": ["ok": true, "segments": ["build ✓", "ctx 42%"]],
            "feishu.cli/chats": ["reply": ["chats": [["chat_id": "oc_team", "name": "Fugue Daily"], ["chat_id": "oc_ops", "name": ""]]]],
            "feishu.schedule.cli/schedule.list": ["tasks": [["id": "t1", "calendar_expired": false], ["id": "t3", "calendar_expired": true]]],
            "feishu.schedule.cli/schedule.runs": ["runs": [
                ["id": "r3", "run_number": 3, "outcome": "completed", "trigger_kind": "scheduled",
                 "started_at": "2026-12-10T01:00:00Z", "completed_at": "2026-12-10T01:04:00Z", "detail": "Posted the brief."],
                ["id": "r2", "run_number": 2, "outcome": "failed", "trigger_kind": "manual",
                 "started_at": "2026-12-09T01:00:00Z", "detail": "The agent exited with status 1."],
            ]],
            "feishu.schedule.cli": ["calendars": [["id": "cn", "kind": "builtin", "label": "China statutory work calendar",
                                                   "status": "rest", "reason": "rest_week", "date": "2026-12-12"]],
                                    "auto_update": ["enabled": true, "outcome": "up_to_date", "detail": "",
                                                    "last_checked_at": "2026-12-10T01:00:00Z", "coverage_end": "2026-12-31"]],
            "feishu.grants.list": ["revision": 1, "grants": [
                ["id": "g1", "granteeOpenID": "ou_abc", "granteeName": "Li Lei", "scope": "chat", "chatID": "oc_1", "remainingMessages": 5],
            ]],
            "agent.integrations.status": ["scope": "user", "harnesses": [
                ["id": "claude", "detected": true, "items": [["kind": "skill", "state": "current"], ["kind": "hook", "state": "current"], ["kind": "status_line", "state": "missing"]], "session_naming": true],
                ["id": "codex", "detected": true, "items": [["kind": "skill", "state": "outdated"], ["kind": "hook", "state": "current"]]],
                ["id": "cursor", "detected": false, "items": [["kind": "skill", "state": "missing"]]],
            ]],
            "agent.commands.list": ["config_dir_checked": ["claude", "codex", "traex", "agy"], "commands": [
                ["id": "c1", "command": "codex-lab", "name": NSNull(), "display_name": "codex-lab", "agent": "codex", "config_dir": "~/.codex-lab",
                 "config_dir_read": true],
                ["id": "c2", "command": "claude-work --profile team", "name": "Claude Code on the team's gateway, for the nightly import",
                 "display_name": "Claude Code on the team's gateway, for the nightly import", "agent": "claude", "config_dir": NSNull()],
                ["id": "c3", "command": "codex-next", "name": "实验版 Codex", "display_name": "实验版 Codex", "agent": "codex", "config_dir": "~/.codex"],
            ]],
            "server.permissions": ["platform": "macos", "supported": true,
                                   "permissions": ["accessibility": "granted", "screen_recording": "denied",
                                                   "full_disk_access": "denied", "automation": "unknown"],
                                   "identity": ["executable": "/Applications/Fugue.app/Contents/Helpers/Fugue Server.app/Contents/MacOS/fugue-server",
                                                "bundle_path": "/Applications/Fugue.app/Contents/Helpers/Fugue Server.app",
                                                "bundle_id": "local.fugue.terminal.server-helper", "bundle_name": "Fugue Server",
                                                "responsible_path": "/Applications/Fugue.app/Contents/Helpers/Fugue Server.app/Contents/MacOS/fugue-server",
                                                "responsible_is_self": true]],
            "server.permissions.request": ["kind": "screen_recording", "status": "denied", "prompted": true, "opened_settings": true],
            "remote_hosts.list": ["revision": 2, "hosts": [
                ["id": "h1", "name": "devbox", "address": "https://relay.example.com/t/linux-9f8e", "kind": "https", "relay_tunnel_id": "linux-9f8e",
                 "has_token": true, "token": "x", "allow_peer_control": true],
                ["id": "h2", "name": "build-server", "address": "ssh://me@build.local", "kind": "ssh", "has_token": false, "allow_peer_control": false],
            ]],
        ]
    }

    static let relayNodes: [RelayNodeDTO] = [
        RelayNodeDTO(tunnelId: "linux-9f8e", name: "devbox", os: "linux", serverVersion: "0.9.3", relayPath: "/t/linux-9f8e", capabilities: ["server"]),
        RelayNodeDTO(tunnelId: "win-1111", name: "WIN-DESK", os: "windows", serverVersion: "0.9.2", relayPath: "/t/win-1111", capabilities: ["server"]),
    ]

    @MainActor
    static func store(features: [String]? = nil,
                      askLocalHelper: @escaping @MainActor (FugueServerHelper.PermissionRequest) -> Bool = { _ in false })
        -> (ServerSettingsStore, MockSettingsTransport) {
        let transport = MockSettingsTransport(replies: features.map { replies(features: $0) } ?? replies())
        let store = ServerSettingsStore(transport: transport, options: .init(pollInterval: 0.2, askLocalHelper: askLocalHelper))
        store.fetchRelayNodes = { _, _ in relayNodes }
        return (store, transport)
    }
}

func waitUntil(_ what: String, timeout: TimeInterval = 8, _ condition: @MainActor () async throws -> Bool) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while try await !condition() {
        if Date() > deadline { XCTFail("timed out: \(what)"); return }
        try await Task.sleep(nanoseconds: 50_000_000)
    }
}
