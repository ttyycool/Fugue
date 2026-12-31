import AppKit
import SwiftUI
import FugueSettingsUI
import XCTest
@testable import FugueServerSettingsKit

/// Offscreen renders of every server settings page, in English and light, and in Chinese and
/// dark, from a server with every area filled in. The PNGs go to `SS_RENDER_DIR` (else a folder
/// in the temporary directory) for a person to look at; the test checks they were drawn.
@MainActor
final class ServerSettingsRenderTests: XCTestCase {
    override func tearDown() {
        ServerSettingsLocalization.language = .english
        super.tearDown()
    }

    private var outputDirectory: URL {
        let path = ProcessInfo.processInfo.environment["SS_RENDER_DIR"]
            ?? (NSTemporaryDirectory() as NSString).appendingPathComponent("fugue-server-settings-renders")
        let url = URL(fileURLWithPath: path, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func testPersonalTriggerControlsAndStatusRenderInBothLanguages() async throws {
        let (store, transport) = SettingsFixtures.store(features: SettingsFixtures.allFeatures + ["feishu_personal_trigger.v1"])
        var cfg = try XCTUnwrap(transport.replies["feishu.get_config"] as? [String: Any])
        cfg["bridge"] = ["send_as_user_provider": "plugin:example", "personal_trigger_enabled": true,
                         "personal_trigger_launcher": "codex", "personal_trigger_model": "example-model"]
        transport.replies["feishu.get_config"] = cfg
        transport.replies["feishu.personal_trigger.status"] = ["enabled": true, "supported": true, "provider_id": "plugin:example", "state": "connected"]
        transport.replies["agent.catalog"] = ["agents": [["id": "codex", "models": [
            ["id": "example-model", "label": "Example", "efforts": ["low", "high"]]
        ]]]]
        await store.start()
        defer { store.stop() }
        for dark in [false, true] {
            ServerSettingsLocalization.language = dark ? .simplifiedChinese : .english
            XCTAssertEqual(SL("Close idle tabs after (0–4320 min)"), dark ? "空闲自动关闭（0–4320 分钟）" : "Close idle tabs after (0–4320 min)")
            XCTAssertEqual(SL("Maximum idle tabs (0–50)"), dark ? "最多保留空闲标签页（0–50）" : "Maximum idle tabs (0–50)")
            let view = FeishuPersonalTriggerSection(store: store)
                .environment(\.settingsLocalizer, .serverSettings)
                .background(Color(nsColor: .windowBackgroundColor))
            let data = try render(view, size: NSSize(width: 455, height: 690), dark: dark)
            XCTAssertGreaterThan(data.count, 10_000)
            try data.write(to: outputDirectory.appendingPathComponent(dark ? "trigger-zh.png" : "trigger-en.png"))
        }
        XCTAssertGreaterThan(transport.count("agent.catalog"), 0)
    }

    func testPersonalFeishuConsentOnlyAppearsAfterOptIn() async throws {
        let (store, transport) = SettingsFixtures.store(features: SettingsFixtures.allFeatures + ["feishu_send_as_user.v1", "feishu_send_as_user_footer.v1"])
        transport.replies["feishu.cli/user_send"] = ["reply": ["authorized": false, "user_scopes": ["status": "complete"]]]
        await store.start()
        defer { store.stop() }
        func draw(_ suffix: String, dark: Bool) throws {
            let view = FeishuPage(store: store, openSchedules: {})
                .environment(\.settingsLocalizer, .serverSettings)
                .background(Color(nsColor: .windowBackgroundColor))
            let image = try render(view, size: NSSize(width: 490, height: 2100), dark: dark)
            XCTAssertGreaterThan(image.count, 10_000)
            try image.write(to: outputDirectory.appendingPathComponent("personal-send-" + suffix + ".png"))
        }
        try draw("disabled", dark: false)
        XCTAssertFalse(transport.calls.contains { $0.params["subcommand"] as? String == "user_send" })
        var cfg = try XCTUnwrap(transport.replies["feishu.get_config"] as? [String: Any])
        cfg["bridge"] = ["allow_send_as_user": true]
        transport.replies["feishu.get_config"] = cfg
        await store.reload(.feishu)
        try draw("enabled", dark: false)
        XCTAssertTrue(transport.calls.contains { $0.params["subcommand"] as? String == "user_send" })
        ServerSettingsLocalization.language = .simplifiedChinese
        try draw("enabled-zh", dark: true)
    }

    /// Every page as the helper's and Deck's Settings windows show it: the sidebar (215 pt) and the
    /// page (525 pt, drawn tall so long pages show whole), the Terminal Settings' geometry, so the
    /// PNGs sit beside the Terminal's (`SettingsLookRenderTests`) for comparison. Also Integrations
    /// with Feishu's Advanced open, and the search results for "relay".
    func testEveryPageRendersInBothLanguagesAndAppearances() async throws {
        for (language, dark) in [(ServerSettingsLanguage.english, false), (.english, true), (.simplifiedChinese, false), (.simplifiedChinese, true)] {
            ServerSettingsLocalization.language = language
            let (store, _) = SettingsFixtures.store()
            await store.start()
            await store.auditFeishuPermissions()
            try await waitUntil("the relay's machines") { !store.relayServers.isEmpty }
            // Integrations again as a settings-search result for the card footer script opens it:
            // Feishu's Advanced unfolded (Target Chat ID, the script and its refresh interval).
            let advancedOpen = ServerSettingsNavigation(page: .integrations)
            advancedOpen.select(.integrations, target: FeishuPage.cardFooterScriptRowID)
            let stops: [(String, ServerSettingsNavigation)] = ServerSettingsPage.allCases.map { ($0.rawValue, ServerSettingsNavigation(page: $0)) }
                + [("integrations-advanced-open", advancedOpen),
                   ("search", { let n = ServerSettingsNavigation(); n.query = "relay"; return n }())]
            for (stop, navigation) in stops {
                let name = "server-\(stop)-\(language.rawValue)-\(dark ? "dark" : "light")"
                let height: CGFloat = navigation.page == .integrations && !navigation.route.search ? 3600 : 1600
                // The window draws the sidebar on the system's sidebar material, which an offscreen
                // bitmap does not capture: the window background stands in for it.
                let sidebar = try render(ServerSettingsSidebar(navigation: navigation).background(Color(nsColor: .windowBackgroundColor)), size: NSSize(width: 215, height: 572), dark: dark)
                let page = try render(ServerSettingsDetail(store: store, navigation: navigation), size: NSSize(width: 525, height: height), dark: dark)
                XCTAssertGreaterThan(sidebar.count, 10_000, "\(name) sidebar has content")
                XCTAssertGreaterThan(page.count, 20_000, "\(name) has content")
                try sidebar.write(to: outputDirectory.appendingPathComponent(name + "-sidebar.png"))
                try page.write(to: outputDirectory.appendingPathComponent(name + "-page.png"))
            }
            store.stop()
        }
    }

    /// The states and dialogs the pages' own renders do not reach: Integrations without a bot,
    /// Scheduled Tasks without one, a task's runs, and the Add / Edit Remote Host dialog.
    func testTheStatesAndDialogsBesideThePagesRender() async throws {
        for (language, dark) in [(ServerSettingsLanguage.english, false), (.simplifiedChinese, false), (.simplifiedChinese, true)] {
            ServerSettingsLocalization.language = language
            let suffix = "\(language.rawValue)-\(dark ? "dark" : "light")"
            func write(_ name: String, _ png: Data) throws {
                XCTAssertGreaterThan(png.count, 8_000, name)
                try png.write(to: outputDirectory.appendingPathComponent("\(name)-\(suffix).png"))
            }

            // No bot yet: the one-scan card, and Scheduled Tasks saying it needs one.
            let (bare, transport) = SettingsFixtures.store()
            transport.replies["feishu.get_config"] = ["enabled": false, "domain": "feishu", "app_id": "", "has_app_secret": false,
                                                      "receive_id": "", "bridge": [String: Any](), "schedule": [String: Any]()]
            await bare.start()
            try write("integrations-unconnected", render(ServerSettingsDetail(store: bare, navigation: ServerSettingsNavigation(page: .integrations)),
                                                         size: NSSize(width: 525, height: 900), dark: dark))
            try write("schedules-unconnected", render(ServerSettingsDetail(store: bare, navigation: ServerSettingsNavigation(page: .schedules)),
                                                      size: NSSize(width: 525, height: 400), dark: dark))
            bare.stop()

            // Coding agents after an update that left some of it: a skill the user links elsewhere, and
            // settings behind a link.
            let (left, agents) = SettingsFixtures.store()
            func item(_ kind: String, _ state: String) -> [String: Any] { ["kind": kind, "state": state] }
            func agent(_ id: String, _ items: [[String: Any]]) -> [String: Any] { ["id": id, "detected": true, "items": items] }
            agents.replies["agent.integrations.status"] = ["scope": "user", "harnesses": [
                agent("claude", [item("skill", "current"), item("hook", "unreadable"), item("status_line", "unreadable")]),
                agent("codex", [item("skill", "current"), item("hook", "current")]),
                agent("agy", [item("skill", "linked"), item("hook", "current"), item("status_line", "current")]),
            ]]
            agents.replies["agent.integrations.install"] = ["harnesses": [Any](), "steps": ["hook", "status_line"].map { kind in
                ["harnesses": ["claude"], "kind": kind, "path": "/Users/me/.claude/settings.json", "change": "unreadable", "problem": "link"] as [String: Any]
            }]
            await left.start()
            await left.setAgentIntegrations(install: true)
            XCTAssertFalse(left.integrationsLeft.isEmpty)
            try write("integrations-left", render(ServerSettingsDetail(store: left, navigation: ServerSettingsNavigation(page: .integrations)),
                                                  size: NSSize(width: 525, height: 900), dark: dark))
            left.stop()

            let (store, _) = SettingsFixtures.store()
            await store.start()
            let task = try XCTUnwrap(store.schedules?.tasks.first)
            let runs = [
                ScheduleRunDTO(raw: ["id": "r3", "run_number": 3, "outcome": "completed", "trigger_kind": "cron",
                                     "started_at": "2026-12-10T01:00:00Z", "completed_at": "2026-12-10T01:04:00Z", "detail": "Posted the brief."]),
                ScheduleRunDTO(raw: ["id": "r2", "run_number": 2, "outcome": "failed", "trigger_kind": "manual",
                                     "started_at": "2026-12-09T01:00:00Z", "detail": "The agent exited with status 1."]),
                ScheduleRunDTO(raw: ["id": "r1", "outcome": "skippedCalendar", "trigger_kind": "cron", "started_at": "2026-12-06T01:00:00Z"]),
            ]
            try write("schedule-runs", render(ScheduleRunsSheet(store: store, task: task, done: {}, preloaded: runs)
                .background(Color(nsColor: .windowBackgroundColor)), size: NSSize(width: 520, height: 460), dark: dark))
            try write("schedule-editor-new", render(ScheduleEditorSheet(model: ScheduleEditorModel(defaultAgent: "claude"), store: store, done: {}, height: 1100)
                .background(Color(nsColor: .windowBackgroundColor)), size: NSSize(width: 600, height: 1100), dark: dark))

            func dialog(_ model: HostEditorModel) throws -> Data {
                let sheet = HostEditorSheet(model: model, store: store, done: {}).background(Color(nsColor: .windowBackgroundColor))
                let height = ceil(NSHostingView(rootView: sheet).fittingSize.height)
                return try render(sheet, size: NSSize(width: 440, height: height), dark: dark)
            }
            try write("add-remote-host", dialog(HostEditorModel()))
            let node = try XCTUnwrap(store.relayServers.first ?? store.relayNodes.first)
            try write("add-remote-host-discovered", dialog(HostEditorModel(
                name: node.name, address: node.relayConnectURL(relayBaseURL: "https://relay.example.com"),
                choices: HostEditorModel.choices(for: node, relayBaseURL: "https://relay.example.com"), authRequired: true)))
            try write("edit-remote-host", dialog(HostEditorModel(host: try XCTUnwrap(store.remoteHosts.first))))
            store.stop()
        }
    }

    /// The schedule editor with every field (a task using them all), and the menu bar helper's
    /// pairing row in its three states.
    func testTheScheduleEditorAndTheHelpersPairingRowRender() async throws {
        for (language, dark) in [(ServerSettingsLanguage.english, false), (.simplifiedChinese, true)] {
            ServerSettingsLocalization.language = language
            let (store, _) = SettingsFixtures.store()
            await store.start()
            let task = try XCTUnwrap(store.schedules?.tasks.first { $0.id == "t3" })
            let editor = ScheduleEditorSheet(model: ScheduleEditorModel(task: task), store: store, done: {}, height: 1500)
                .background(Color(nsColor: .windowBackgroundColor))
            let png = try render(editor, size: NSSize(width: 600, height: 1500), dark: dark)
            XCTAssertGreaterThan(png.count, 20_000)
            try png.write(to: outputDirectory.appendingPathComponent("schedule-editor-\(language.rawValue)-\(dark ? "dark" : "light").png"))
            store.stop()

            let states: [(String, MobilePairingState?)] = [
                ("relay", .reachable(url: "https://relay.example.com/t/mac-1234/mobile?token=s3cr3t-token", viaRelay: true)),
                ("loopback", .loopbackOnly(relayState: nil)),
                ("stopped", nil),
            ]
            for (name, state) in states {
                let row = MobilePairingMenuRow(pairing: state, feishuLine: state == nil ? nil : "Feishu: connected (Fugue Bot)",
                                               onOpen: {}, onCopy: {}, onAllowLAN: {}, onSetUpRelay: {})
                let host = NSHostingView(rootView: row)
                let height = max(34, ceil(host.fittingSize.height))
                if name == "loopback" { XCTAssertGreaterThan(height, 60, "the explanation and its buttons need several lines") }
                if name == "relay" { XCTAssertGreaterThanOrEqual(height, 70, "the QR code row") }
                let png = try render(row.background(Color(nsColor: .windowBackgroundColor)),
                                     size: NSSize(width: MobilePairingMenuRow.width, height: height), dark: dark)
                try png.write(to: outputDirectory.appendingPathComponent("helper-pairing-\(name)-\(language.rawValue)-\(dark ? "dark" : "light").png"))
            }
        }
    }

    /// "System Permissions" on its own (the Terminal's "Grant System Permissions…" window): a Mac
    /// server answering for itself, one started the old way, a Linux server and an older server.
    func testTheSystemPermissionsPanelRendersItsStates() async throws {
        func permissions(_ statuses: [String: String], platform: String = "macos", supported: Bool = true, borrowed: Bool = false,
                         bundle: Bool = false, restart: [String]? = nil) -> [String: Any] {
            var identity: [String: Any] = ["bundle_name": "Fugue Server", "responsible_is_self": !borrowed]
            identity["responsible_path"] = borrowed ? "/Applications/Fugue.app/Contents/MacOS/Fugue" : "/x/Fugue Server.app/Contents/MacOS/fugue-server"
            if bundle { identity["bundle_path"] = "/Applications/Fugue.app/Contents/Helpers/Fugue Server.app" }
            var reply: [String: Any] = ["platform": platform, "supported": supported, "permissions": statuses, "identity": supported ? identity : NSNull()]
            if let restart { reply["restart_required"] = restart }
            return reply
        }
        func nested(_ statuses: [String: String]) -> [String: Any] {
            let helper = "/Applications/Fugue.app/Contents/Helpers/Fugue Server.app"
            var reply = permissions(statuses, bundle: true)
            reply["helper_path"] = helper
            reply["entries"] = ["accessibility": ["name": "Fugue Server", "path": helper],
                                "screen_recording": ["name": "Fugue", "path": "/Applications/Fugue.app"],
                                "full_disk_access": ["name": "Fugue", "path": "/Applications/Fugue.app"]]
            return reply
        }
        let mixed = ["accessibility": "granted", "screen_recording": "denied", "full_disk_access": "denied", "automation": "unknown"]
        let restarting = ["accessibility": "denied", "screen_recording": "granted", "full_disk_access": "denied", "automation": "unknown"]
        let none = ["accessibility": "not_applicable", "screen_recording": "not_applicable", "full_disk_access": "not_applicable", "automation": "not_applicable"]
        let cases: [(String, [String: Any]?, ServerSettingsLanguage, Bool)] = [
            ("mac", permissions(mixed), .english, false),
            ("mac", permissions(mixed), .simplifiedChinese, true),
            ("borrowed", permissions(mixed, borrowed: true), .english, false),
            ("borrowed", permissions(mixed, borrowed: true), .simplifiedChinese, false),
            ("linux", permissions(none, platform: "linux", supported: false), .english, false),
            ("older", nil, .english, false),
            // permissions.helper.v1: Screen Recording granted but waiting for a restart; Show in
            // Finder for the lists Fugue Server is missing from.
            ("helper", permissions(restarting, bundle: true, restart: ["screen_recording"]), .english, false),
            ("helper", permissions(restarting, bundle: true, restart: ["screen_recording"]), .simplifiedChinese, true),
            // The installed layout: Fugue Server.app inside Fugue.app, so two lists are "Fugue"'s.
            ("nested", nested(mixed), .english, false),
            ("nested", nested(mixed), .simplifiedChinese, true),
        ]
        for (name, reply, language, dark) in cases {
            ServerSettingsLocalization.language = language
            let (store, transport) = SettingsFixtures.store(features: reply == nil ? [] : SettingsFixtures.allFeatures)
            transport.replies["server.permissions"] = reply
            await store.start()
            if reply != nil { try await waitUntil("the report") { store.permissions != nil } }
            let png = try render(ServerPermissionsPanel(store: store), size: NSSize(width: 600, height: 520), dark: dark)
            XCTAssertGreaterThan(png.count, 15_000, name)
            try png.write(to: outputDirectory.appendingPathComponent("permissions-\(name)-\(language.rawValue)-\(dark ? "dark" : "light").png"))
            store.stop()
        }
    }

    /// The states a server can be in when there is nothing to show yet.
    func testUnreachableAndOlderServersRender() async throws {
        let unreachable = ServerSettingsStore(localServer: LocalFugueServer(stateDirectory: "/tmp/fgss-none"))
        await unreachable.start()
        let png = try render(ServerSettingsView(store: unreachable, page: .server), size: NSSize(width: 900, height: 600), dark: false)
        try png.write(to: outputDirectory.appendingPathComponent("unreachable-en-light.png"))

        // A server from before the remote host list, schedules and agent integrations.
        let (older, _) = SettingsFixtures.store(features: [])
        await older.start()
        for page in [ServerSettingsPage.remoteHosts, .schedules, .integrations] {
            let png = try render(ServerSettingsView(store: older, page: page), size: NSSize(width: 900, height: 700), dark: false)
            try png.write(to: outputDirectory.appendingPathComponent("older-\(page.rawValue)-en-light.png"))
        }
        older.stop()
    }

    private func render<V: View>(_ view: V, size: NSSize, dark: Bool) throws -> Data { try Self.png(view, size: size, dark: dark) }

    static func png<V: View>(_ view: V, size: NSSize, dark: Bool) throws -> Data {
        let hosting = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30_000, y: -30_000), size: size),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = hosting
        window.orderFrontRegardless()
        defer { window.orderOut(nil); window.contentView = nil }
        let deadline = Date().addingTimeInterval(0.8)
        while Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            hosting.layoutSubtreeIfNeeded()
        }
        let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
    }
}
