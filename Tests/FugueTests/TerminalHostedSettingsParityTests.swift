import AppKit
import SwiftUI
import XCTest
@testable import Fugue
@testable import FugueServerSettingsKit
import FugueTestDefaults

/// The Terminal's Settings window on the shared server settings pages (FugueServerSettingsKit's
/// Integrations, Scheduled Tasks and Remote Hosts, hosted by `TerminalHostedServerSettingsPage`
/// with `TerminalServerSettingsHosting`), drawn offscreen from a scratch fugue-server that holds
/// each case's settings. For every case, in English and Simplified Chinese, light and dark:
///
/// - the real `WorkspaceSettingsView` on the route draws its content, whole;
/// - it draws what the shared page draws in a copy of the Settings window's chrome
///   (`TerminalSettingsPageChrome`): the window adds nothing of its own to a shared page and
///   takes nothing away, and a sheet the page presents looks the same from either;
/// - the Terminal's own parts are in the pages' slots (a host's New Session / Disconnect /
///   Reconnect, the title previews), and the rows only Fugue Agents and the menu bar helper show
///   are not there;
/// - the sheets and the Add / Edit Remote Host panel are the ones the app presents: opened by
///   pressing the page's own buttons or through `AddRemoteHostWindowController`.
///
/// Then what the pages do in the Terminal's Settings window: the links between them, a search
/// result's row opened and scrolled to, the Settings window's own fields and switches, a saved
/// host's connection buttons, and a host added, edited and removed through the app's dialog.
///
/// `<case>-<language>-<appearance>.png` goes to `SETTINGS_RENDER_DIR` (else a folder in the
/// temporary directory) with `parity-report.txt`: one line a case with the pixels that differ
/// from the replica and, when `SETTINGS_PARITY_REFERENCE_DIR` names a folder of earlier renders
/// (`<case>-…-terminal.png` or `<case>-….png`, as this test or its predecessor wrote them), from
/// that file. Both must be 0, a channel differing by more than `channelTolerance` of 255.
/// `SETTINGS_RENDER_ONLY` limits the cases to the names that contain it;
/// `SETTINGS_PARITY_MEASURE_ONLY` records the counts without failing on them.
///
/// No window of the test is on a display: see `ParityRender.OffscreenWindow`; the run stops if
/// one is found there.
///
/// The server is `server/target/debug/fugue-server` (`cargo build` in `server/`), which loads
/// `libghostty-vt.dylib` from `server/target/Frameworks/` or the path it was linked with. The
/// tests skip when the binary is not built, as the other server-backed tests do, and fail when
/// it is built and does not start. What a scratch debug server cannot be (a bot connected to
/// Feishu, a relay with machines on it) is put into its replies on the wire by
/// `SettingsParityServerShim`: see `ParityWorld.Seed`.
@MainActor
final class TerminalHostedSettingsParityTests: XCTestCase {
    /// A channel may differ by this much (of 255) before a pixel counts as different.
    static let channelTolerance = 2
    /// How many times a case is drawn before a difference between the page and its replica
    /// stands (see `check`).
    static let drawings = 5
    /// Where the task editor is drawn: its three views overlap, so every field is in one.
    static let editorScrolls: [(suffix: String, scroll: CGFloat?)] = [("", nil), ("-middle", 0.5), ("-end", 1)]
    /// Rows of the shared pages that only Fugue Agents and the menu bar helper show
    /// (`ServerSettingsHosting.showsFeishuServerRows`, `.showsHostPeerControl`).
    static let rowsTheTerminalLeavesOut = ["fugue-feishu-default-agent", "fugue-remote-host-peer-control"]

    // MARK: Set-up

    private var worlds: [ParityWorld] = []
    private var previousRuntime: FugueServerClient?
    nonisolated(unsafe) private static var report: [String] = []

    override func setUp() async throws {
        try await super.setUp()
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        previousRuntime = FugueServerRuntime.shared
    }

    override func tearDown() async throws {
        for world in worlds { await world.stop() }
        worlds = []
        FugueServerRuntime.shared = previousRuntime
        FugueServerSettingsEvents.shared.attach(previousRuntime)
        Localization.shared.set(.english)
        ServerSettingsLocalization.language = .english
        NSApp.appearance = nil
        AddRemoteHostWindowController.shared.show = nil
        TerminalServerSettings.shared.resetForTesting()
        try? Self.report.joined(separator: "\n").appending("\n")
            .write(to: SettingsLookRenderTests.outputDirectory.appendingPathComponent("parity-report.txt"), atomically: true, encoding: .utf8)
        try await super.tearDown()
    }

    static let languages: [AppLanguage] = [.english, .simplifiedChinese]
    static let pageWidth: CGFloat = 525

    private func wanted(_ name: String) -> Bool {
        guard let filter = ProcessInfo.processInfo.environment["SETTINGS_RENDER_ONLY"], !filter.isEmpty else { return true }
        // A test asks with the stem its cases share, a case with its whole name.
        return name.contains(filter) || filter.contains(name)
    }

    /// A world for `seed` in `language`, kept until the test ends.
    private func world(_ seed: ParityWorld.Seed, _ language: AppLanguage) async throws -> ParityWorld {
        let world = try await ParityWorld.start(seed: seed, language: language)
        worlds.append(world)
        return world
    }

    private func retire(_ world: ParityWorld) async {
        await world.stop()
        worlds.removeAll { $0 === world }
    }

    // MARK: Integrations

    func testIntegrationsWithoutABot() async throws {
        guard wanted("integrations-unconfigured") else { return }
        for language in Self.languages {
            let world = try await world(.init(), language)
            for dark in [false, true] {
                try await checkPage("integrations-unconfigured", world, .integrations, height: 900, dark: dark,
                                    holds: ["fugue-agent-integrations-enabled", "fugue-web-shell-enabled", "fugue-feishu-onboarding-card"])
            }
            await retire(world)
        }
    }

    func testIntegrationsWithABotConnected() async throws {
        guard wanted("integrations-connected") else { return }
        for language in Self.languages {
            var seed = ParityWorld.Seed()
            seed.feishu = ParityWorld.Seed.connectedBot
            seed.botConnected = true
            seed.missingScopes = ["im:message.group_msg", "im:chat:update"]
            seed.grants = ParityWorld.Seed.someGrants
            seed.webShell = true
            seed.webShellSessions = 2
            seed.agentFolders = [".claude", ".codex"]
            seed.agentsInstalled = true
            let world = try await world(seed, language)
            for dark in [false, true] {
                try await checkPage("integrations-connected", world, .integrations, height: 3000, dark: dark,
                                    holds: ["fugue-agent-status-claude", "fugue-agent-status-codex", "fugue-web-shell-toggle-qr",
                                            "fugue-web-shell-open-remote-hosts", "fugue-feishu-scheduled-tasks-link-row", "fugue-feishu-advanced-toggle"])
            }
            await retire(world)
        }
    }

    /// The user OAuth authorized, the Web Shell's QR code shown, every scope granted.
    func testIntegrationsWithOAuthAuthorizedAndTheQRCodeShown() async throws {
        guard wanted("integrations-authorized") else { return }
        for language in Self.languages {
            var seed = ParityWorld.Seed()
            seed.feishu = ParityWorld.Seed.connectedBot
            seed.botConnected = true
            seed.oauthAuthorized = true
            seed.webShell = true
            seed.webShellSessions = 1
            seed.relayConnected = true
            seed.relay = ParityWorld.Seed.someRelay
            let world = try await world(seed, language)
            for dark in [false, true] {
                try await checkPage("integrations-authorized-qr", world, .integrations, height: 3000, dark: dark,
                                    press: ["fugue-web-shell-toggle-qr"], holds: ["fugue-web-shell-qr-image", "fugue-feishu-relay-row", "fugue-feishu-user-oauth-account"])
            }
            await retire(world)
        }
    }

    /// Advanced unfolded, as a settings-search result for the card footer script opens it, with
    /// a group as the target chat.
    func testIntegrationsWithAdvancedOpen() async throws {
        guard wanted("integrations-advanced") else { return }
        for language in Self.languages {
            var seed = ParityWorld.Seed()
            seed.feishu = { prefs in
                ParityWorld.Seed.connectedBot(&prefs)
                prefs.targetID = "oc_5f2e7a9c41d8b36e"
                prefs.receiveIDType = .chatID
            }
            seed.botConnected = true
            seed.chats = [("oc_5f2e7a9c41d8b36e", "Fugue Daily"), ("oc_ops0000000000001", "Ops")]
            let world = try await world(seed, language)
            for dark in [false, true] {
                try await checkPage("integrations-advanced-open", world, .integrations, height: 3000, dark: dark,
                                    target: FeishuPage.cardFooterScriptRowID, holds: ["fugue-feishu-advanced-toggle", "fugue-feishu-target-id"])
            }
            await retire(world)
        }
    }

    // MARK: Scheduled Tasks

    func testScheduledTasksWithoutABot() async throws {
        guard wanted("schedules-unconfigured") else { return }
        for language in Self.languages {
            let world = try await world(.init(), language)
            for dark in [false, true] {
                try await checkPage("schedules-unconfigured", world, .schedules, height: 500, dark: dark,
                                    holds: ["fugue-schedules-page", "fugue-schedules-feishu-required-card"])
            }
            await retire(world)
        }
    }

    func testScheduledTasksEmpty() async throws {
        guard wanted("schedules-empty") else { return }
        for language in Self.languages {
            var seed = ParityWorld.Seed()
            seed.feishu = ParityWorld.Seed.connectedBot
            seed.botConnected = true
            let world = try await world(seed, language)
            for dark in [false, true] {
                try await checkPage("schedules-empty", world, .schedules, height: 1500, dark: dark,
                                    holds: ["fugue-schedules-page", "fugue-schedule-add-button", "fugue-schedule-defaults-section",
                                            "fugue-schedule-defaults-title-preview"])
            }
            await retire(world)
        }
    }

    func testScheduledTasksWithTasksTheirEditorAndRuns() async throws {
        guard wanted("schedule") else { return }
        for language in Self.languages {
            var seed = ParityWorld.Seed()
            seed.feishu = { prefs in
                ParityWorld.Seed.connectedBot(&prefs)
                prefs.scheduleDefaultTarget = .group(chatID: "oc_5f2e7a9c41d8b36e")
                prefs.scheduleDefaultTitleTemplate = "⏰ {{name}} {{date}}"
                prefs.scheduleDefaultTimeZone = "Asia/Shanghai"
                prefs.scheduleFailureAlertThreshold = 3
            }
            seed.botConnected = true
            seed.chats = [("oc_5f2e7a9c41d8b36e", "Fugue Daily"), ("oc_ops0000000000001", "Ops")]
            seed.tasks = ParityWorld.Seed.someTasks
            seed.runs = ParityWorld.Seed.someRuns
            let world = try await world(seed, language)
            let weekly = try XCTUnwrap(world.coordinator.scheduledTasks.first { $0.name == "Weekly report" })
            let checkCI = try XCTUnwrap(world.coordinator.scheduledTasks.first { $0.name == "Check CI" })
            for dark in [false, true] {
                if wanted("schedules-tasks") {
                    try await checkPage("schedules-tasks", world, .schedules, height: 2200, dark: dark,
                                        holds: ["fugue-schedule-task-list", "fugue-schedule-task-row-" + weekly.shortID,
                                                "fugue-schedule-task-streak-" + checkCI.shortID, "fugue-schedule-defaults-title-preview"])
                }
                // The sheets are the ones the page presents when its buttons are pressed, drawn in
                // the sheet's own window. The editor is 680 pt tall and scrolls: drawn at its
                // top, half way down and at its end.
                let size = NSSize(width: Self.pageWidth, height: 2200)
                func sheets(_ name: String, press: String, scroll: CGFloat? = nil, holds: [String]) async throws {
                    try await check(name, world, dark: dark, holds: holds,
                                    replica: sheet(of: { world.sharedPageInChrome(.schedules, target: nil) }, size: size, dark: dark, press: press, scroll: scroll),
                                    hosted: sheet(of: { world.hostedPage(.schedules) }, size: size, dark: dark, press: press, scroll: scroll))
                }
                for (suffix, scroll) in Self.editorScrolls where wanted("schedule-editor-new") {
                    try await sheets("schedule-editor-new" + suffix, press: "fugue-schedule-add-button", scroll: scroll, holds: ["fugue-schedule-form"])
                }
                for (suffix, scroll) in Self.editorScrolls where wanted("schedule-editor-cron") {
                    // The title preview under the editor's field is the Terminal's own view
                    // (`ServerSettingsHosting.scheduleTaskTitlePreview`): the sheet the Settings
                    // window presents has the Terminal's hosting.
                    try await sheets("schedule-editor-cron-precondition" + suffix, press: "fugue-schedule-task-edit-" + weekly.shortID, scroll: scroll,
                                     holds: ["fugue-schedule-form", "fugue-schedule-form-title-preview"])
                }
                if wanted("schedule-runs") {
                    try await sheets("schedule-runs", press: "fugue-schedule-task-runs-" + checkCI.shortID, holds: [])
                }
            }
            await retire(world)
        }
    }

    // MARK: Remote Hosts

    func testRemoteHostsEmpty() async throws {
        guard wanted("remote-hosts-empty") else { return }
        for language in Self.languages {
            let world = try await world(.init(), language)
            for dark in [false, true] {
                try await checkPage("remote-hosts-empty", world, .remoteHosts, height: 1500, dark: dark,
                                    holds: ["fugue-remote-hosts-add", "fugue-relay-token", "fugue-relay-token-reveal"])
            }
            await retire(world)
        }
    }

    func testRemoteHostsWithHostsARelayAndItsMachines() async throws {
        guard wanted("remote-host") else { return }
        for language in Self.languages {
            var seed = ParityWorld.Seed()
            seed.hosts = ParityWorld.Seed.someHosts
            seed.relay = ParityWorld.Seed.someRelay
            seed.relayConnected = true
            seed.relayNodes = ParityWorld.Seed.someNodes
            seed.connectedHost = true
            let world = try await world(seed, language)
            let saved = try XCTUnwrap(RemoteHostManager.shared.hosts.first { $0.displayName == "office-mac" })
            let own = try XCTUnwrap(RemoteHostManager.shared.hosts.first { $0.displayName == ParityWorld.Seed.connectedHostName })
            let node = ParityWorld.Seed.someNodes[1]
            for dark in [false, true] {
                if wanted("remote-hosts-filled") {
                    // The Terminal's slots: the connected host offers New Session and Disconnect,
                    // the others Reconnect.
                    try await checkPage("remote-hosts-filled", world, .remoteHosts, height: 2000, dark: dark,
                                        holds: ["fugue-remote-host-edit-" + saved.id.uuidString, "fugue-remote-host-reconnect-" + saved.id.uuidString,
                                                "fugue-remote-host-new-session-" + own.id.uuidString, "fugue-remote-host-disconnect-" + own.id.uuidString,
                                                "fugue-relay-nodes-refresh", "fugue-relay-node-connect-" + node.tunnelId,
                                                "fugue-this-mac-copy-link", "fugue-this-mac-copy-token"])
                }
                if wanted("remote-host-dialog") {
                    // The dialog the app shows: the panel `AddRemoteHostWindowController` makes,
                    // opened the way the app opens it (a button of the Settings page, or one of
                    // the controller's other entry points), as a sheet of the window it was
                    // asked from.
                    let size = NSSize(width: Self.pageWidth, height: 2000)
                    func dialog(_ name: String, holds: [String] = [], open: @escaping (ParityRender.Host) -> Void) async throws {
                        try await check(name, world, dark: dark, holds: ["fugue-host-editor-address", "fugue-host-editor-name", "fugue-host-editor-save"] + holds,
                                        hosted: panel(of: { world.hostedPage(.remoteHosts) }, size: size, dark: dark, open: open))
                    }
                    try await dialog("remote-host-dialog-add-empty") { host in
                        XCTAssertTrue(host.press("fugue-remote-hosts-add"), "the Remote Hosts page has no Add Remote Host…")
                    }
                    // A pairing link, a `fugue://` link or another prefill: an address handed in.
                    try await dialog("remote-host-dialog-add-https", holds: ["fugue-remote-host-token"]) { _ in
                        AddRemoteHostWindowController.shared.present(initialAddress: "https://build.example.com:17777")
                    }
                    try await dialog("remote-host-dialog-edit-https-token", holds: ["fugue-remote-host-token"]) { host in
                        let edit = "fugue-remote-host-edit-" + saved.id.uuidString
                        XCTAssertTrue(host.press(edit), "the Remote Hosts page has no \(edit)")
                    }
                    // A machine picked from the relay's list: the route picker, its name filled in.
                    try await dialog("remote-host-dialog-add-relay-machine", holds: ["fugue-remote-host-token"]) { host in
                        let connect = "fugue-relay-node-connect-" + node.tunnelId
                        XCTAssertTrue(host.press(connect), "the Remote Hosts page has no \(connect)")
                    }
                }
            }
            await retire(world)
        }
    }

    // MARK: What the pages do in the Settings window

    /// `page` in the Settings window (`WorkspaceSettingsView` on the route), in a window no screen
    /// shows, until `body` ends.
    private func withHostedPage(_ world: ParityWorld, _ page: SettingsPage, target: String? = nil, height: CGFloat = 2000,
                                _ body: @MainActor (ParityRender.Host, SettingsNavigation) async throws -> Void) async throws {
        let (view, navigation) = world.hostedPageAndNavigation(page, target: target)
        let host = ParityRender.Host(view, size: NSSize(width: Self.pageWidth, height: height), dark: false)
        defer { host.close() }
        try ParityRender.requireOffscreen()
        try await ParityRender.settle { host.capture() }
        try await body(host, navigation)
    }

    /// The pages' links to one another, pressed in the Settings window, go where the Terminal's
    /// own pages sent them: Scheduled Tasks, Remote Hosts at its relay, Remote Hosts at its top
    /// (the Web Shell's), and from Scheduled Tasks without a bot to the bot's settings.
    func testTheLinksBetweenThePagesGoWhereTheTerminalsDid() async throws {
        guard wanted("links") else { return }
        // Each world in a scope of its own: a coordinator that is stopped but still alive takes
        // the next server's connection for its own and hands it its settings.
        do {
            var seed = ParityWorld.Seed()
            seed.feishu = ParityWorld.Seed.connectedBot
            seed.botConnected = true
            seed.webShell = true
            let connected = try await world(seed, .english)
            let links: [(press: String, page: SettingsPage, target: String?, shows: String)] = [
                ("fugue-feishu-scheduled-tasks-link-row", .schedules, nil, "fugue-schedules-page"),
                ("fugue-feishu-relay-row", .remoteHosts, "remote-hosts-relay", "fugue-remote-hosts-add"),
                ("fugue-web-shell-open-remote-hosts", .remoteHosts, nil, "fugue-remote-hosts-add"),
            ]
            for link in links {
                try await withHostedPage(connected, .integrations, height: 3000) { host, navigation in
                    XCTAssertTrue(host.press(link.press), "Integrations has no \(link.press)")
                    await ParityWorld.eventually("\(link.press) opened \(link.page)") { navigation.page == link.page }
                    XCTAssertEqual(navigation.route.focusTarget, link.target, link.press)
                    await ParityWorld.eventually("the window shows \(link.page)") { host.identifiers().contains(link.shows) }
                }
            }
            await retire(connected)
        }

        let bare = try await world(.init(), .english)
        try await withHostedPage(bare, .schedules, height: 600) { host, navigation in
            XCTAssertTrue(host.press("fugue-schedules-feishu-required-card"), "Scheduled Tasks has no link to the bot's settings")
            await ParityWorld.eventually("the link opened Integrations") { navigation.page == .integrations }
            XCTAssertEqual(navigation.route.focusTarget, "feishu-bridge")
            await ParityWorld.eventually("the window shows Integrations") { host.identifiers().contains("fugue-feishu-onboarding-card") }
        }
        await retire(bare)
    }

    /// The language changed (Settings › Interface › Language) while a shared page is open: the
    /// page is drawn again in that language, as it is when opened in it.
    func testALanguageChangeRedrawsTheOpenPage() async throws {
        guard wanted("language-change") else { return }
        var seed = ParityWorld.Seed()
        seed.hosts = ParityWorld.Seed.someHosts
        let world = try await world(seed, .english)
        let size = NSSize(width: Self.pageWidth, height: 1500)
        func steady(_ host: ParityRender.Host) async throws -> NSBitmapImageRep {
            try ParityRender.requireOffscreen()
            try await ParityRender.settle { host.capture() }
            // No field is being typed in: which one a window picks is not the subject here.
            host.window.makeFirstResponder(nil)
            try await ParityRender.settle { host.capture() }
            return host.capture()
        }
        let open = ParityRender.Host(world.hostedPage(.remoteHosts), size: size, dark: false)
        let english = try await steady(open)
        world.model.language = .simplifiedChinese
        XCTAssertEqual(ServerSettingsLocalization.language, .simplifiedChinese, "the shared pages follow the Terminal's language")
        let switched = try await steady(open)
        open.close()
        XCTAssertGreaterThan(ParityRender.difference(english, switched, tolerance: Self.channelTolerance).0, 5_000, "the open page was drawn again")
        XCTAssertEqual(TerminalServerSettings.shared.storesMade, 1, "with the store it had")

        let opened = ParityRender.Host(world.hostedPage(.remoteHosts), size: size, dark: false)
        let chinese = try await steady(opened)
        opened.close()
        let (count, picture) = ParityRender.difference(chinese, switched, tolerance: Self.channelTolerance)
        if count != 0 {
            let directory = SettingsLookRenderTests.outputDirectory
            try ParityRender.png(switched).write(to: directory.appendingPathComponent("language-change-switched.png"))
            try ParityRender.png(chinese).write(to: directory.appendingPathComponent("language-change-opened.png"))
            try ParityRender.png(picture).write(to: directory.appendingPathComponent("language-change-diff.png"))
        }
        XCTAssertEqual(count, 0, "the page switched to Chinese while open differs from the page opened in Chinese (see language-change-diff.png)")
        world.model.language = .english
        XCTAssertEqual(ServerSettingsLocalization.language, .english)
        await retire(world)
    }

    /// A Settings search result for a row under Advanced opens the page with Advanced unfolded
    /// and scrolled down to the row; the relay's result scrolls Remote Hosts to the relay.
    func testASearchResultsRowIsUnfoldedAndScrolledTo() async throws {
        guard wanted("search-target") else { return }
        var seed = ParityWorld.Seed()
        seed.feishu = ParityWorld.Seed.connectedBot
        seed.botConnected = true
        seed.hosts = ParityWorld.Seed.someHosts
        let world = try await world(seed, .english)

        // Opened from the sidebar: at its top, Advanced folded.
        try await withHostedPage(world, .integrations, height: 500) { host, _ in
            XCTAssertEqual(ParityRender.scrollOffset(host.root), 0)
            XCTAssertFalse(host.identifiers().contains("fugue-feishu-target-id"), "Advanced is folded until asked for")
        }
        let search = SettingsNavigation()
        search.query = "card footer"
        let footer = try XCTUnwrap(search.results.first { $0.page == .integrations && $0.target == FeishuPage.cardFooterScriptRowID },
                                   "Settings search finds the card footer script on Integrations")
        try await withHostedPage(world, footer.page, target: footer.target, height: 500) { host, _ in
            await ParityWorld.eventually("Advanced unfolded") { host.identifiers().contains("fugue-feishu-target-id") }
            await ParityWorld.eventually("the page scrolled down to the row") { ParityRender.scrollOffset(host.root) > 500 }
        }

        search.query = "relay"
        let relay = try XCTUnwrap(search.results.first { $0.page == .remoteHosts && $0.target == "remote-hosts-relay" })
        try await withHostedPage(world, .remoteHosts, height: 240) { host, _ in
            XCTAssertEqual(ParityRender.scrollOffset(host.root), 0)
        }
        try await withHostedPage(world, relay.page, target: relay.target, height: 240) { host, _ in
            await ParityWorld.eventually("the page scrolled down to the relay") { ParityRender.scrollOffset(host.root) > 100 }
        }
        await retire(world)
    }

    /// The Settings window's own controls on the shared pages: a text field takes the keyboard
    /// without a focus ring (the pages and the task editor's sheet), a switch is the Settings
    /// switch (no `NSSwitch`), and Integrations has no relay field (the relay is set on Remote
    /// Hosts).
    func testTheHostedPagesKeepTheSettingsWindowsFieldsAndSwitches() async throws {
        guard wanted("controls") else { return }
        var seed = ParityWorld.Seed()
        seed.feishu = ParityWorld.Seed.connectedBot
        seed.botConnected = true
        seed.webShell = true
        seed.tasks = ParityWorld.Seed.someTasks
        seed.hosts = ParityWorld.Seed.someHosts
        seed.relay = ParityWorld.Seed.someRelay
        let world = try await world(seed, .english)
        func checkFields(in root: NSView, of window: NSWindow, _ what: String) -> Int {
            let fields = ParityRender.views(NSTextField.self, in: root).filter { $0.isEditable && !$0.isHidden }
            for field in fields {
                XCTAssertTrue(window.makeFirstResponder(field), what)
                ParityRender.spin(0.02)
                XCTAssertEqual(field.focusRingType, .none, "\(what): \(field.placeholderString ?? field.stringValue) shows a focus ring")
            }
            XCTAssertEqual(ParityRender.views(NSSwitch.self, in: root).count, 0, "\(what): a native switch")
            return fields.count
        }
        // Integrations with Advanced unfolded (its fields are there).
        for (page, least) in [(SettingsPage.integrations, 2), (.schedules, 4), (.remoteHosts, 2)] {
            try await withHostedPage(world, page, target: page == .integrations ? FeishuPage.cardFooterScriptRowID : nil, height: 3000) { host, _ in
                if page == .integrations {
                    await ParityWorld.eventually("Advanced unfolded") { host.identifiers().contains("fugue-feishu-target-id") }
                }
                XCTAssertGreaterThanOrEqual(checkFields(in: host.root, of: host.window, "\(page)"), least, "\(page) has fields to check")
                if page == .integrations {
                    let relayFields = Set(host.identifiers()).intersection(["fugue-relay-url", "fugue-relay-token", "fugue-relay-node-name", "fugue-relay-apply"])
                    XCTAssertEqual(relayFields, [], "the relay is set on Remote Hosts")
                }
                if page == .remoteHosts {
                    XCTAssertTrue(Set(host.identifiers()).isSuperset(of: ["fugue-relay-url", "fugue-relay-token", "fugue-relay-node-name"]))
                }
            }
        }
        try await withHostedPage(world, .schedules, height: 2200) { host, _ in
            XCTAssertTrue(host.press("fugue-schedule-add-button"))
            await ParityWorld.eventually("the page presented the task editor") { host.window.attachedSheet?.contentView != nil }
            let sheet = try XCTUnwrap(host.window.attachedSheet)
            defer {
                host.window.endSheet(sheet)
                sheet.orderOut(nil)
            }
            try ParityRender.requireOffscreen()
            let content = try XCTUnwrap(sheet.contentView)
            try await ParityRender.settle { ParityRender.capture(content) }
            XCTAssertGreaterThanOrEqual(checkFields(in: content, of: sheet, "the task editor"), 3, "the task editor has fields to check")
        }
        await retire(world)
    }

    /// A saved host's Disconnect and Reconnect are the Terminal's, in the page's slot: they act
    /// on the app's host manager, and the row follows it.
    func testASavedHostsButtonsActOnTheAppsHostManager() async throws {
        guard wanted("host-buttons") else { return }
        var seed = ParityWorld.Seed()
        seed.connectedHost = true
        let world = try await world(seed, .english)
        let manager = RemoteHostManager.shared
        let own = try XCTUnwrap(manager.hosts.first { $0.displayName == ParityWorld.Seed.connectedHostName })
        let id = own.id.uuidString
        try await withHostedPage(world, .remoteHosts) { host, _ in
            XCTAssertTrue(Set(host.identifiers()).isSuperset(of: ["fugue-remote-host-new-session-" + id, "fugue-remote-host-disconnect-" + id]))
            XCTAssertTrue(host.press("fugue-remote-host-disconnect-" + id))
            await ParityWorld.eventually("the manager disconnected the host") { !manager.state(for: own.id).isConnected }
            await ParityWorld.eventually("the row offers Reconnect") { host.identifiers().contains("fugue-remote-host-reconnect-" + id) }
            XCTAssertFalse(host.identifiers().contains("fugue-remote-host-new-session-" + id), "no session on a host that is not connected")
            XCTAssertNotNil(manager.host(withID: own.id), "a disconnected host stays saved")

            XCTAssertTrue(host.press("fugue-remote-host-reconnect-" + id))
            await ParityWorld.eventually("the manager connected the host again") { manager.state(for: own.id).isConnected }
            await ParityWorld.eventually("the row offers Disconnect again") { host.identifiers().contains("fugue-remote-host-disconnect-" + id) }
        }
        await retire(world)
    }

    /// The app's Add Remote Host dialog, opened as a pairing link opens it and saved with its
    /// button: the host is connected, in the app's host manager (what the sidebar and the
    /// command palette list) and in the server, and its row is on the page. Edited through the
    /// row's pencil it stays one host. Removed from its row, without a confirmation, it is
    /// disconnected and gone from both.
    func testAHostIsAddedAndEditedThroughTheAppsDialogAndRemovedFromItsRow() async throws {
        guard wanted("host-dialog-saves") else { return }
        let world = try await world(.init(), .english)
        let manager = RemoteHostManager.shared
        XCTAssertTrue(manager.hosts.isEmpty)
        try await withHostedPage(world, .remoteHosts) { host, _ in
            let controller = AddRemoteHostWindowController.shared
            var shown: NSPanel?
            controller.show = { panel, _ in
                shown = panel
                host.window.beginSheet(panel)
                try? ParityRender.requireOffscreen()
            }
            defer {
                controller.dismiss()
                shown?.orderOut(nil)
                controller.show = nil
            }
            @MainActor func saveInDialog(_ what: String) async throws {
                await ParityWorld.eventually("\(what): the app asked for its host dialog") { shown != nil }
                let content = try XCTUnwrap(shown?.contentView, what)
                try await ParityRender.settle { ParityRender.capture(content) }
                XCTAssertTrue(ParityRender.press("fugue-host-editor-save", in: content), "\(what): the dialog's button did not take the press")
                await ParityWorld.eventually("\(what): the dialog closed", timeout: 20) { controller.panel == nil }
                shown?.orderOut(nil)
                shown = nil
            }

            // The token is in the link, as a pairing link carries it.
            controller.present(initialAddress: "http://127.0.0.1:\(world.port)/mobile?token=parity-token", initialLabel: "paired-mac")
            try await saveInDialog("Add")
            let record = try XCTUnwrap(manager.hosts.first, "the dialog's Add did not reach the app's host manager")
            XCTAssertEqual(manager.hosts.count, 1)
            XCTAssertEqual(record.displayName, "paired-mac")
            XCTAssertEqual(record.address, "http://127.0.0.1:\(world.port)")
            XCTAssertEqual(record.token, "parity-token", "the token came out of the link")
            XCTAssertTrue(manager.state(for: record.id).isConnected, "a host is connected when it is added")
            await ParityWorld.eventually("the server has the host") { world.store.remoteHosts.map(\.id) == [record.id.uuidString] }
            XCTAssertEqual(try world.terminal.remoteHostsList().hosts.count, 1)
            let id = record.id.uuidString
            await ParityWorld.eventually("the page shows the host connected") { host.identifiers().contains("fugue-remote-host-disconnect-" + id) }

            // The row's pencil opens the same dialog on the host; saved as it is, it stays one.
            XCTAssertTrue(host.press("fugue-remote-host-edit-" + id))
            try await saveInDialog("Edit")
            XCTAssertEqual(manager.hosts.map(\.id), [record.id])
            XCTAssertTrue(manager.state(for: record.id).isConnected, "an edit that changes nothing keeps the connection")
            XCTAssertEqual(world.store.remoteHosts.count, 1)

            // Removed from its row: the Terminal asks nothing.
            XCTAssertTrue(host.press("fugue-remote-host-remove-" + id))
            await ParityWorld.eventually("the manager forgot the host") { manager.hosts.isEmpty }
            XCTAssertNil(host.window.attachedSheet, "the Terminal removes a host without a confirmation")
            XCTAssertFalse(manager.state(for: record.id).isConnected)
            await ParityWorld.eventually("the server forgot the host") { world.store.remoteHosts.isEmpty }
            XCTAssertEqual(try world.terminal.remoteHostsList().hosts.count, 0)
            await ParityWorld.eventually("the row is gone") { !host.identifiers().contains("fugue-remote-host-edit-" + id) }
        }
        await retire(world)
    }

    // MARK: Drawing

    /// One of the three pages, whole: `height` must leave room under the page.
    private func checkPage(_ name: String, _ world: ParityWorld, _ page: SettingsPage, height: CGFloat, dark: Bool,
                           target: String? = nil, press: [String] = [], holds: [String]) async throws {
        let size = NSSize(width: Self.pageWidth, height: height)
        try await check(name, world, dark: dark, wholePage: true, holds: holds,
                        replica: self.page({ world.sharedPageInChrome(page, target: target) }, size: size, dark: dark, press: press),
                        hosted: self.page({ world.hostedPage(page, target: target) }, size: size, dark: dark, press: press))
    }

    /// One drawing: the picture, the field being typed in, and what a script can find in it by
    /// accessibility identifier.
    struct Drawing {
        var image: NSBitmapImageRep
        var focus: String
        var identifiers: [String] = []
    }

    typealias Draw = () async throws -> Drawing

    /// A page of the Settings window, alone in a window no screen shows.
    private func page(_ view: @escaping () -> AnyView, size: NSSize, dark: Bool, press: [String] = []) -> Draw {
        {
            let host = ParityRender.Host(view(), size: size, dark: dark)
            defer { host.close() }
            try ParityRender.requireOffscreen()
            try await ParityRender.settle { host.capture() }
            for identifier in press {
                XCTAssertTrue(host.press(identifier), "the page has no \(identifier)")
            }
            if !press.isEmpty { try await ParityRender.settle { host.capture() } }
            try ParityRender.requireOffscreen()
            return Drawing(image: host.capture(), focus: host.focus, identifiers: host.identifiers())
        }
    }

    /// The sheet a page presents when `identifier` is pressed, as the page presents it: the
    /// sheet's own window, with whatever of the page's environment reaches it.
    private func sheet(of view: @escaping () -> AnyView, size: NSSize, dark: Bool, press identifier: String, scroll: CGFloat? = nil) -> Draw {
        {
            let host = ParityRender.Host(view(), size: size, dark: dark)
            defer { host.close() }
            try ParityRender.requireOffscreen()
            try await ParityRender.settle { host.capture() }
            XCTAssertTrue(host.press(identifier), "the page has no \(identifier); it has \(Set(host.identifiers()).sorted().prefix(40))")
            await ParityWorld.eventually("the page presented its sheet") { host.window.attachedSheet?.contentView != nil }
            let sheet = try XCTUnwrap(host.window.attachedSheet, "pressing \(identifier) presented no sheet")
            defer {
                host.window.endSheet(sheet)
                sheet.orderOut(nil)
            }
            try ParityRender.requireOffscreen()
            let content = try XCTUnwrap(sheet.contentView)
            try await ParityRender.settle { ParityRender.capture(content) }
            if let scroll {
                XCTAssertTrue(ParityRender.scroll(content, to: scroll), "the sheet has nothing to scroll")
                try await ParityRender.settle { ParityRender.capture(content) }
            }
            return Drawing(image: ParityRender.capture(content), focus: ParityRender.focus(of: sheet), identifiers: ParityRender.identifiers(in: content))
        }
    }

    /// The panel `AddRemoteHostWindowController` makes when `open` asks for the dialog (a press
    /// on the page, or one of the controller's entry points), as a sheet of the Settings page's
    /// window: the app's own path, except that the window is the test's.
    private func panel(of view: @escaping () -> AnyView, size: NSSize, dark: Bool, open: @escaping (ParityRender.Host) -> Void) -> Draw {
        {
            let host = ParityRender.Host(view(), size: size, dark: dark)
            defer { host.close() }
            try ParityRender.requireOffscreen()
            try await ParityRender.settle { host.capture() }
            let controller = AddRemoteHostWindowController.shared
            var shown: NSPanel?
            controller.show = { panel, _ in
                shown = panel
                host.window.beginSheet(panel)
                try? ParityRender.requireOffscreen()
            }
            defer {
                controller.dismiss()
                shown?.orderOut(nil)
                controller.show = nil
            }
            open(host)
            await ParityWorld.eventually("the app asked for its host dialog") { shown != nil }
            let panel = try XCTUnwrap(shown, "no host dialog was presented")
            let content = try XCTUnwrap(panel.contentView)
            try ParityRender.requireOffscreen()
            try await ParityRender.settle { ParityRender.capture(content) }
            return Drawing(image: ParityRender.capture(content), focus: ParityRender.focus(of: panel), identifiers: ParityRender.identifiers(in: content))
        }
    }

    /// The earlier render of `full` in `SETTINGS_PARITY_REFERENCE_DIR`, if that is set.
    private func reference(_ full: String) throws -> NSBitmapImageRep? {
        guard let folder = ProcessInfo.processInfo.environment["SETTINGS_PARITY_REFERENCE_DIR"], !folder.isEmpty else { return nil }
        let directory = URL(fileURLWithPath: folder, isDirectory: true)
        let file = [full + "-terminal.png", full + ".png"].map(directory.appendingPathComponent).first { FileManager.default.fileExists(atPath: $0.path) }
        let found = try XCTUnwrap(file, "\(folder) holds no earlier render of \(full)")
        return try XCTUnwrap(NSBitmapImageRep(data: try Data(contentsOf: found)), "\(found.path) is not a picture")
    }

    /// Draws the case as the Settings window shows it, writes the PNG and checks it: against
    /// the replica (when the case has one), against the earlier render (when a folder of them
    /// is given), for its content and for what it holds and leaves out.
    private func check(_ name: String, _ world: ParityWorld, dark: Bool, wholePage: Bool = false, holds: [String],
                       replica: Draw? = nil, hosted: Draw) async throws {
        world.setDark(dark)
        let variant = "\(world.language.rawValue)-\(dark ? "dark" : "light")"
        let full = "\(name)-\(variant)"
        guard wanted(full) else { return }
        let directory = SettingsLookRenderTests.outputDirectory
        let earlier = try reference(full)
        // One window at a time, each the only one from its first drawing to its capture: SwiftUI
        // edits text in one field editor for the whole app, so of two windows that each focus a
        // field only one would show it focused.
        var drawn = try await hosted()
        var copy = try await replica?()
        var notes: [String] = []

        // As a file, the way the earlier render is read: the two are compared decoded alike.
        func asFile(_ image: NSBitmapImageRep) throws -> NSBitmapImageRep { try XCTUnwrap(NSBitmapImageRep(data: try ParityRender.png(image))) }
        func differences() throws -> (replica: (Int, NSBitmapImageRep)?, earlier: (Int, NSBitmapImageRep)?) {
            (try copy.map { ParityRender.difference($0.image, drawn.image, tolerance: Self.channelTolerance) },
             try earlier.map { ParityRender.difference($0, try asFile(drawn.image), tolerance: Self.channelTolerance) })
        }
        var found = try differences()
        // A real difference is there in every drawing. Once in about ten drawings AppKit lays a
        // text field out a point taller or shorter (the page or its replica, whichever), which
        // moves everything below it, and may do so twice running. So the page and its replica
        // are drawn up to `drawings` times and the first drawing in which they agree is the one
        // kept: what differs in all of them fails. Against an earlier file alone there is no
        // second opinion, so there a drawing is replaced only when the page did not draw the
        // same picture twice. Every drawing set aside is written to `redrawn/` and named in the
        // report.
        var drawing = 1
        while drawing < Self.drawings {
            let replicaDiffers = (found.replica?.0 ?? 0) != 0
            guard replicaDiffers || (found.earlier?.0 ?? 0) != 0 else { break }
            let again = try await hosted()
            let copyAgain = try await replica?()
            let drift = ParityRender.difference(drawn.image, again.image, tolerance: Self.channelTolerance).0
            let copyDrift = copy.flatMap { first in copyAgain.map { ParityRender.difference(first.image, $0.image, tolerance: Self.channelTolerance).0 } } ?? 0
            guard replicaDiffers || drift != 0 else { break }
            notes.append("drawing \(drawing) differed (replica \(found.replica.map { String($0.0) } ?? "-"), earlier \(found.earlier.map { String($0.0) } ?? "-"); "
                + "drawn again the page differs from it by \(drift), the replica by \(copyDrift))")
            let aside = directory.appendingPathComponent("redrawn", isDirectory: true)
            try FileManager.default.createDirectory(at: aside, withIntermediateDirectories: true)
            try ParityRender.png(drawn.image).write(to: aside.appendingPathComponent("\(full)-drawing\(drawing).png"))
            if let copy { try ParityRender.png(copy.image).write(to: aside.appendingPathComponent("\(full)-drawing\(drawing)-replica.png")) }
            (drawn, copy) = (again, copyAgain)
            found = try differences()
            drawing += 1
        }

        try ParityRender.png(drawn.image).write(to: directory.appendingPathComponent(full + ".png"))
        if let (count, picture) = found.replica, count != 0, let copy {
            try ParityRender.png(copy.image).write(to: directory.appendingPathComponent(full + "-replica.png"))
            try ParityRender.png(picture).write(to: directory.appendingPathComponent(full + "-replica-diff.png"))
        }
        if let (count, picture) = found.earlier, count != 0 {
            try ParityRender.png(picture).write(to: directory.appendingPathComponent(full + "-earlier-diff.png"))
        }

        if let copy {
            // The field being typed in is part of the picture: both must have chosen the same.
            XCTAssertEqual(drawn.focus, copy.focus, "\(full): the page and its replica focus different fields")
            if drawn.focus != copy.focus { notes.append("focus: replica \(copy.focus), page \(drawn.focus)") }
        }
        if wholePage {
            // The page ends above the bottom edge: nothing was cut off.
            XCTAssertTrue(ParityRender.bottomIsBlank(drawn.image), "\(full): the page is taller than the render")
        }
        XCTAssertGreaterThan(ParityRender.inkedPixels(drawn.image), 2_000, "\(full): the page drew its content")
        // What a script (the regression scenarios, the debug control) finds by identifier, the
        // Terminal's own parts among it; and nothing of the rows the Terminal leaves out.
        let missing = Set(holds).subtracting(drawn.identifiers).sorted()
        let leftIn = Set(Self.rowsTheTerminalLeavesOut).intersection(drawn.identifiers).sorted()
        XCTAssertEqual(missing, [], "\(full): not found by accessibility identifier; the drawing has \(Set(drawn.identifiers).sorted())")
        XCTAssertEqual(leftIn, [], "\(full): rows the Terminal's hosting leaves out are shown")
        if !missing.isEmpty { notes.append("identifiers missing: " + missing.joined(separator: " ")) }
        if !leftIn.isEmpty { notes.append("rows left in: " + leftIn.joined(separator: " ")) }
        let columns = [full, found.replica.map { String($0.0) } ?? "-", found.earlier.map { String($0.0) } ?? "-",
                       "\(drawn.image.pixelsWide)x\(drawn.image.pixelsHigh)"] + (notes.isEmpty ? [] : [notes.joined(separator: "; ")])
        Self.report.append(columns.joined(separator: "\t"))

        guard ProcessInfo.processInfo.environment["SETTINGS_PARITY_MEASURE_ONLY"] == nil else { return }
        if let (count, _) = found.replica {
            XCTAssertEqual(count, 0, "\(full): \(count) pixels differ between the Settings window's page and the shared page in the replica of its chrome (see \(full)-replica-diff.png)")
        }
        if let (count, _) = found.earlier {
            XCTAssertEqual(count, 0, "\(full): \(count) pixels differ from the earlier render (see \(full)-earlier-diff.png)")
        }
    }
}

// MARK: - One server, the Terminal's models and the shared settings' store on it

/// A scratch fugue-server holding `seed`, the Terminal connected to it as a release build is
/// (`FugueServerRuntime.shared`, a `FeishuBridgeCoordinator` in server mode that hands the seed's
/// Feishu settings and tasks to the server, a `WorkspaceModel`, the app's `RemoteHostManager` on
/// the server's host list), and the Settings window's `ServerSettingsStore`
/// (`TerminalServerSettings.shared`) on the same server.
@MainActor
final class ParityWorld {
    struct Seed {
        /// The Terminal's Feishu preferences, handed to the server when it connects; nil: no bot.
        var feishu: ((inout FeishuBridgePreferences) -> Void)?
        /// `feishu.status` says the bot is connected (a scratch server reaches no Feishu).
        var botConnected = false
        /// The bot's scopes that are not granted, as the server's audit
        /// (`feishu.permissions.audit`) reports them.
        var missingScopes: [String] = []
        /// The groups the bot is in, as the server lists them (`feishu.cli chats`).
        var chats: [(id: String, name: String)] = []
        var grants: [FeishuCollaboratorGrant] = []
        var oauthAuthorized = false
        var webShell = false
        var webShellSessions = 0
        var agentFolders: [String] = []
        var agentsInstalled = false
        var tasks: [FeishuScheduledTask] = []
        var runs: [FeishuScheduleRunRecord] = []
        var hosts: [(name: String, address: String, token: String?)] = []
        /// One more host, the test's own server, which the Terminal connects to: the one way a
        /// row shows its connected state (the status line, New Session, Disconnect) in a test.
        var connectedHost = false
        var relay: (url: String, token: String, nodeName: String)?
        var relayConnected = false
        var relayNodes: [RelayNodeDTO] = []

        static let owner = "ou_7d8a6e6df7621556ce0d21922b676706"

        /// A bot with several switches away from their defaults and a card footer script.
        static func connectedBot(_ prefs: inout FeishuBridgePreferences) {
            prefs.enabled = true
            prefs.appID = "cli_test_app"
            prefs.appSecret = "sec_parity_0123456789"
            prefs.targetID = owner
            prefs.receiveIDType = .openID
            prefs.ownerOpenID = owner
            prefs.autoBindAgentPanes = false
            prefs.groupSessionLayout = .flat
            prefs.showToolCalls = false
            prefs.repostFinishedTurnCards = true
            prefs.cardFooterExtensionCommand = "~/.fugue/scripts/card-footer.sh"
            prefs.cardFooterExtensionRefreshSeconds = 30
        }

        static var someGrants: [FeishuCollaboratorGrant] {
            [FeishuCollaboratorGrant(granteeOpenID: "ou_alice", granteeName: "Alice", scope: .topic, chatID: "oc_room",
                                     rootMessageID: "om_1", paneID: nil, remainingMessages: 5, expiresAt: nil,
                                     createdAt: Date(timeIntervalSince1970: 1_796_000_000)),
             FeishuCollaboratorGrant(granteeOpenID: "*", granteeName: "", scope: .chat, chatID: "oc_room",
                                     rootMessageID: nil, paneID: nil, remainingMessages: nil, expiresAt: nil,
                                     createdAt: Date(timeIntervalSince1970: 1_796_000_100))]
        }

        static func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
            return calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
        }

        /// A cron task with a last run, an interval task that failed, a one-shot task, a disabled
        /// silent one with a long name, and a cron task with everything set (the editor's case).
        /// None launches an agent while the test runs: the nearest fire time is hours away, and
        /// the reminder-only ones would only post a card.
        static var someTasks: [FeishuScheduledTask] {
            let created = date(2026, 12, 1, 9, 0)
            return [
                FeishuScheduledTask(
                    id: "aaaa1111-0000-0000-0000-000000000001", name: "Morning brief", state: .active,
                    trigger: .cron(expression: "0 9 1 1 *", timeZoneID: "Asia/Shanghai"), calendarID: "cn", calendarDayType: .workday,
                    prompt: "Summarize yesterday's commits", target: .inherit, deliveryMode: .notifyOnly, createdAt: created, updatedAt: created,
                    lastRunAt: date(2026, 12, 11, 9, 0), lastRunOutcome: .completed,
                    stats: FeishuScheduleStats(dispatched: 12, completed: 11, skipped: 3, failed: 1)),
                FeishuScheduledTask(
                    id: "bbbb2222-0000-0000-0000-000000000002", name: "Check CI", state: .active,
                    trigger: .interval(minutes: 720), agent: .codex, workingDirectory: "~/work", prompt: "Check CI and report failures",
                    target: .direct, deliveryMode: .notifyOnly, createdAt: created, updatedAt: created,
                    lastRunAt: date(2026, 12, 11, 18, 30), lastRunOutcome: .failed,
                    stats: FeishuScheduleStats(dispatched: 4, completed: 1, failed: 3, consecutiveFailures: 3)),
                FeishuScheduledTask(
                    id: "cccc3333-0000-0000-0000-000000000003", name: "Release reminder", state: .active,
                    trigger: .once(at: date(2031, 3, 1, 10, 0)), prompt: "Remind the team about the release", target: .inherit,
                    deliveryMode: .notifyOnly, createdAt: created, updatedAt: created),
                FeishuScheduledTask(
                    id: "dddd4444-0000-0000-0000-000000000004",
                    name: "A very long scheduled task name that checks truncation while badges and actions stay whole (weekly review)",
                    state: .paused, trigger: .cron(expression: "45 18 * * 1-5", timeZoneID: "Asia/Shanghai"), calendarID: "cn",
                    calendarDayType: .workday, prompt: "Weekly review", target: .inherit, silent: true, createdAt: created, updatedAt: created,
                    lastRunAt: date(2026, 12, 10, 18, 45), lastRunOutcome: .skippedPrecondition,
                    stats: FeishuScheduleStats(dispatched: 2, completed: 2, skipped: 5)),
                FeishuScheduledTask(
                    id: "eeee5555-0000-0000-0000-000000000005", name: "Weekly report", state: .paused,
                    trigger: .cron(expression: "30 17 * * 5", timeZoneID: "Asia/Singapore"), calendarID: "cn", calendarDayType: .workday,
                    agent: .codex, model: "gpt-5", effort: "high", workingDirectory: "~/reports", prompt: "Write the weekly report",
                    target: .direct, titleTemplate: "📊 {{name}} {{week}}",
                    precondition: FeishuSchedulePrecondition(script: "#!/bin/bash\ntest -d ~/reports", enabled: true),
                    silent: true, tabIdleCloseHours: 2, createdAt: created, updatedAt: created),
            ]
        }

        static var someRuns: [FeishuScheduleRunRecord] {
            let id = "bbbb2222-0000-0000-0000-000000000002"
            return [
                FeishuScheduleRunRecord(id: "run-0001", taskID: id, taskName: "Check CI", startedAt: date(2026, 12, 10, 6, 30),
                                        finishedAt: date(2026, 12, 10, 6, 34), completedAt: date(2026, 12, 10, 6, 34), runNumber: 1,
                                        triggerKind: .scheduled, outcome: .completed, detail: "Posted the summary."),
                FeishuScheduleRunRecord(id: "run-0002", taskID: id, taskName: "Check CI", startedAt: date(2026, 12, 10, 18, 30),
                                        finishedAt: date(2026, 12, 10, 18, 31), runNumber: 2, triggerKind: .scheduled, outcome: .failed,
                                        detail: "The agent exited with status 1."),
                FeishuScheduleRunRecord(id: "run-0003", taskID: id, taskName: "Check CI", startedAt: date(2026, 12, 11, 6, 30),
                                        finishedAt: date(2026, 12, 11, 6, 30), triggerKind: .scheduled, outcome: .skippedOverlap,
                                        detail: "The previous run was still going."),
                FeishuScheduleRunRecord(id: "run-0004", taskID: id, taskName: "Check CI", startedAt: date(2026, 12, 11, 18, 30),
                                        finishedAt: date(2026, 12, 11, 18, 32), runNumber: 3, triggerKind: .manual, outcome: .timedOut,
                                        detail: "No reply within the run's time limit."),
            ]
        }

        static let connectedHostName = "this-server"

        static let someHosts: [(name: String, address: String, token: String?)] = [
            ("devbox", "ssh://me@devbox.example.com", nil),
            ("build-server", "http://10.0.0.5:17777", "tok-build"),
            ("office-mac", "https://office.example.com:17777", "tok-office"),
            ("linux-desk", "https://relay.fugue.invalid/t/lin-server01", "tok-linux"),
        ]

        /// `.invalid` never resolves: the server's attempt to reach the relay ends on this Mac.
        static let someRelay = (url: "https://relay.fugue.invalid", token: "relay-tok", nodeName: "Studio Mac")

        static let someNodes: [RelayNodeDTO] = [
            RelayNodeDTO(tunnelId: "lin-server01", name: "linux-desk", os: "linux", arch: "x86_64", serverVersion: "0.9.3",
                         relayPath: "/t/lin-server01", directUrls: ["http://10.0.0.7:17777"], authRequired: true,
                         capabilities: ["server"], connectedAt: nil),
            RelayNodeDTO(tunnelId: "win-server02", name: "build-pc", os: "windows", arch: "x86_64", serverVersion: "0.9.2",
                         relayPath: "/t/win-server02", directUrls: [], authRequired: true, capabilities: ["server"], connectedAt: nil),
        ]
    }

    let seed: Seed
    let language: AppLanguage
    private let directory: URL
    private let process: Process
    let shim: SettingsParityServerShim
    private let suite: String
    let defaults: UserDefaults
    let terminal: FugueServerClient
    let messaging: MockFeishuMessaging
    let coordinator: FeishuBridgeCoordinator
    let model: WorkspaceModel
    let store: ServerSettingsStore
    /// The scratch server's own HTTP address and token (a host the Terminal can connect to).
    let port: Int

    private init(seed: Seed, language: AppLanguage, directory: URL, process: Process, shim: SettingsParityServerShim, suite: String,
                 defaults: UserDefaults, terminal: FugueServerClient, coordinator: FeishuBridgeCoordinator, model: WorkspaceModel,
                 store: ServerSettingsStore, messaging: MockFeishuMessaging, port: Int) {
        self.seed = seed
        self.language = language
        self.directory = directory
        self.process = process
        self.shim = shim
        self.suite = suite
        self.defaults = defaults
        self.terminal = terminal
        self.coordinator = coordinator
        self.model = model
        self.store = store
        self.messaging = messaging
        self.port = port
    }

    /// Waits for `condition`, letting both the main run loop (the Terminal's models) and the
    /// main actor's tasks (the store) run.
    static func eventually(_ what: String, timeout: TimeInterval = 10, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { XCTFail("timed out: " + what); return }
            ParityRender.spin(0.02)
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    static func start(seed: Seed, language: AppLanguage) async throws -> ParityWorld {
        let binary = TestServerBinary.url(.debug)
        guard FileManager.default.isExecutableFile(atPath: binary.path) else { throw XCTSkip("fugue-server is not built (cargo build -p fugue-server)") }

        // Unix socket paths must stay short.
        let directory = URL(fileURLWithPath: "/tmp/fg-hp-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let state = directory.appendingPathComponent("state", isDirectory: true)
        let front = directory.appendingPathComponent("front", isDirectory: true)
        let home = directory.appendingPathComponent("home", isDirectory: true)
        for folder in [state, front, home] + seed.agentFolders.map({ home.appendingPathComponent($0) }) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }

        Localization.shared.set(language)
        ServerSettingsLocalization.language = language == .simplifiedChinese ? .simplifiedChinese : .english

        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("FUGUE_") }
        environment["FUGUE_REMOTES_FILE"] = state.appendingPathComponent("remotes.json").path
        // Nothing the server sends leaves this Mac: its HTTP client (Feishu, the work calendar's
        // update) goes to a proxy nobody listens on.
        for key in ["HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy", "ALL_PROXY", "all_proxy"] {
            environment[key] = "http://127.0.0.1:9"
        }
        for key in ["NO_PROXY", "no_proxy"] { environment.removeValue(forKey: key) }
        let socket = state.appendingPathComponent("server.sock").path

        // The HTTP port is a guess; a taken one (or a Mac too busy to start the server in time)
        // gets another try on a new port.
        var process = Process()
        var port = 0
        var started = false
        for _ in 0..<3 where !started {
            process = Process()
            process.executableURL = binary
            port = 40_000 + Int.random(in: 0..<20_000)
            process.arguments = ["--state-dir", state.path, "--http-bind", "127.0.0.1:\(port)", "--auth-token", "parity-token"]
            process.environment = environment
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            let launched = process
            let deadline = Date().addingTimeInterval(15)
            while Date() < deadline, launched.isRunning, !LocalFugueServer(stateDirectory: state.path).isRunning() {
                ParityRender.spin(0.02)
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            started = LocalFugueServer(stateDirectory: state.path).isRunning()
            if !started, process.isRunning {
                process.terminate()
                process.waitUntilExit()
            }
        }
        guard started else {
            try? FileManager.default.removeItem(at: directory)
            struct ServerDidNotStart: Error, CustomStringConvertible {
                var description: String {
                    "the staged fugue-server (TestServerBinary) did not start in three tries: see its log, and that "
                        + "libghostty-vt.dylib was copied beside it (.cache/ghostty-vt/lib, or FUGUE_GHOSTTY_VT_DIR)."
                }
            }
            throw ServerDidNotStart()
        }

        let shim = SettingsParityServerShim(socketPath: front.appendingPathComponent("server.sock").path, upstreamPath: socket)
        try shim.start()
        Self.configure(shim, seed, port: port)

        // The Terminal, connected as a release build is.
        let terminal = FugueServerClient(stateDirectory: front)
        await eventually("the Terminal connected") { terminal.tryConnect() }
        await eventually("the server's features") { terminal.features != nil }

        // What only the server keeps is set before either side reads it.
        if let relay = seed.relay {
            _ = try terminal.serverSetConfig(["relay_enabled": true, "relay_url": relay.url, "relay_auth_token": relay.token, "node_name": relay.nodeName])
        }
        if seed.webShell { _ = try terminal.webShellSetEnabled(true) }
        for host in seed.hosts {
            var params: [String: Any] = ["name": host.name, "address": host.address]
            if let token = host.token { params["token"] = token }
            _ = try terminal.callRaw(method: "remote_hosts.add", params: params)
        }
        if seed.connectedHost {
            _ = try terminal.callRaw(method: "remote_hosts.add", params: [
                "name": Seed.connectedHostName, "address": "http://127.0.0.1:\(port)", "token": "parity-token",
            ])
        }
        let hostCount = seed.hosts.count + (seed.connectedHost ? 1 : 0)

        FugueServerRuntime.shared = terminal
        FugueServerSettingsEvents.shared.start()
        FugueServerSettingsEvents.shared.attach(terminal)

        let suite = TestDefaults.name("fugue-settings-host-parity-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        let messaging = MockFeishuMessaging()
        let coordinator = FeishuBridgeCoordinator(defaults: defaults, messaging: messaging, modelsProvider: { [] })
        coordinator.scheduleEngine.calendarFileURL = nil
        coordinator.scheduleEngine.autoCalendarFileURL = nil
        if let feishu = seed.feishu {
            var prefs = coordinator.preferences
            feishu(&prefs)
            prefs.collaboratorGrants = seed.grants
            coordinator.setPreferences(prefs)
        }
        if !seed.tasks.isEmpty {
            coordinator.scheduleEngine.store.replaceTasks(seed.tasks)
            for run in seed.runs { coordinator.scheduleEngine.store.appendRun(run) }
        }
        coordinator.applyLifecycle()
        await eventually("the Terminal handed its settings over") { ((try? terminal.feishuGetConfigObject())?["saved"] as? Bool) == true }
        if seed.feishu != nil {
            await eventually("the Terminal reads the bot's state") { coordinator.connectionState == (seed.botConnected ? .connected : coordinator.connectionState) && coordinator.serverScheduleClient != nil }
            await eventually("the Terminal shows the server's tasks") { coordinator.scheduledTasks.count == seed.tasks.count }
        }

        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false, sessionStore: WorkspaceSessionStore())
        model.language = language
        model.feishuBridge = coordinator
        let agents = AgentIntegrationController(
            .init(root: home, project: false, cli: URL(fileURLWithPath: "/tmp/fugue-parity/bin/fugue"), environment: [:]), server: { terminal })
        if seed.agentsInstalled {
            await eventually("the agents' first status") { !agents.busy }
            agents.setEnabled(true)
        }
        await eventually("the agents' status") { !agents.busy }
        model.agentIntegrations = agents

        RemoteHostManager.shared.attachRegistry(terminal)
        await eventually("the Terminal lists the server's hosts") { RemoteHostManager.shared.registry === terminal && RemoteHostManager.shared.hosts.count == hostCount }
        if seed.connectedHost, let own = RemoteHostManager.shared.hosts.first(where: { $0.displayName == Seed.connectedHostName }) {
            RemoteHostManager.shared.reconnect(hostID: own.id)
            await eventually("the Terminal connected to the test's server") { RemoteHostManager.shared.state(for: own.id).isConnected }
        }

        let nodes = seed.relayNodes

        // The shared settings, on the same server.
        TerminalServerSettings.shared.resetForTesting()
        TerminalServerSettings.shared.serverForTesting = (
            LocalFugueServer(stateDirectory: state.path, socketPath: shim.socketPath),
            .init(integrationCLIPath: "/tmp/fugue-parity/bin/fugue", pollInterval: 1, integrationRoot: home.path))
        let store = TerminalServerSettings.shared.sharedStore()
        store.fetchRelayNodes = { _, _ in nodes }
        await store.start()
        XCTAssertEqual(store.connection, .connected)
        if seed.feishu != nil, store.supports(ServerSettingsFeature.feishuPermissions) { await store.auditFeishuPermissions() }
        if seed.relay != nil {
            await eventually("the relay's machines are listed") { store.relayServers.count == nodes.count }
        }
        await eventually("the shared settings read every area") {
            store.feishuConfig != nil && store.webShell != nil && store.config != nil && store.integrations != nil
                && store.remoteHosts.count == hostCount && (store.schedules?.tasks.count ?? 0) == seed.tasks.count
                && store.grants.count == seed.grants.count
        }
        // The work calendar's status is the server's. Its check finds the built-in calendar
        // current without asking the network.
        if seed.feishu != nil {
            let status = try XCTUnwrap(store.calendarAutoUpdate, "the server's work calendar status")
            XCTAssertEqual(status.outcome, "up_to_date", "the built-in work calendar no longer covers next year: the check would ask the network")
        }
        await eventually("the Terminal read the relay and the Web Shell") {
            coordinator.serverWebShellStatus != nil && coordinator.preferences.webShellEnabled == seed.webShell
        }
        return ParityWorld(seed: seed, language: language, directory: directory, process: process, shim: shim, suite: suite, defaults: defaults,
                           terminal: terminal, coordinator: coordinator, model: model, store: store, messaging: messaging, port: port)
    }

    /// What a scratch server cannot be, put into its replies for every client alike.
    private static func configure(_ shim: SettingsParityServerShim, _ seed: Seed, port: Int) {
        let relayURL = seed.relay?.url ?? ""
        let publicURL = relayURL + "/t/mac-1234"
        if seed.botConnected {
            var status: [String: Any] = ["connection_state": "connected", "bot_name": "Fugue Bot", "last_error": NSNull()]
            if seed.relayConnected { status["relay_state"] = "connected" }
            shim.merge("feishu.status", status)
            shim.merge("feishu.set_config", status)
            shim.merge("feishu.update_config", status)
            let required = FeishuSetupPlan.requiredScopes
            let missing = seed.missingScopes
            shim.rewrite("feishu.permissions.audit") { _, _ in
                ["status": missing.isEmpty ? "complete" : "missing", "required_count": required.count,
                 "granted_count": required.count - missing.count, "missing": missing]
            }
        }
        let chats = seed.chats.map { ["chat_id": $0.id, "name": $0.name] }
        let authorized = seed.oauthAuthorized
        shim.rewrite("feishu.cli") { params, result in
            switch params["subcommand"] as? String {
            case "chats":
                return ["reply": ["chats": chats]]
            case "auth":
                guard authorized, let args = params["args"] as? [String: Any], (args["auth_action"] as? String ?? "status") == "status" else { return result }
                var reply = (result["reply"] as? [String: Any]) ?? [:]
                reply["authorized"] = true
                reply["account"] = ["app_id": "cli_test_app", "open_id": Seed.owner, "user_name": "Han Meimei",
                                    "granted_scopes": ["docx:document", "drive:drive", "wiki:wiki"], "granted_scopes_count": 3,
                                    "expires_at": "2031-01-01T09:00:00Z", "refresh_expires_at": "2031-01-08T07:00:00Z",
                                    "updated_at": "2026-12-01T01:00:00Z", "access_valid": true, "refreshable": true]
                var out = result
                out["reply"] = reply
                // The Terminal's coordinator reads the account at the top level, the shared settings under `reply`.
                for (key, value) in reply { out[key] = value }
                return out
            default:
                return result
            }
        }
        if seed.relayConnected {
            let relay: [String: Any] = ["state": "connected", "public_url": publicURL, "tunnel_id": "mac-1234", "error": NSNull()]
            let pairing: [String: Any] = ["url": publicURL + "/mobile?token=parity-token", "via": "relay", "reason": NSNull(), "relay_state": "connected"]
            for method in ["server.get_config", "server.set_config"] {
                shim.merge(method, ["relay": relay, "mobile_pairing": pairing])
            }
            shim.merge("server.info", ["relay_state": "connected", "mobile_pairing": pairing])
        }
        let sessions = seed.webShellSessions
        let relayConnected = seed.relayConnected
        shim.rewrite("webshell.status") { _, result in
            var out = result
            if out["enabled"] as? Bool == true { out["active_sessions"] = sessions }
            if relayConnected, out["enabled"] as? Bool == true {
                out["relay_state"] = "connected"
                out["relay_public_url"] = publicURL
                out["via"] = "relay"
                out["url"] = publicURL + "/shell?token=parity-web-shell-token-0123456789"
                out["display_url"] = publicURL + "/shell"
            }
            return out
        }
        _ = port
    }

    func stop() async {
        store.stop()
        TerminalServerSettings.shared.resetForTesting()
        // The app's host list is one object for the process: emptied again for the next test.
        if !RemoteHostManager.shared.hosts.isEmpty, RemoteHostManager.shared.registry === terminal {
            for host in RemoteHostManager.shared.hosts {
                RemoteHostManager.shared.disconnect(hostID: host.id)
                try? terminal.remoteHostsRemove(id: host.id)
            }
            var refreshed = false
            RemoteHostManager.shared.refreshFromRegistry { refreshed = true }
            await Self.eventually("the Terminal's host list emptied") { refreshed }
        }
        RemoteHostManager.shared.detachRegistry()
        coordinator.stop()
        model.closeAll()
        terminal.disconnect()
        shim.stop()
        if process.isRunning {
            process.terminate()
            process.waitUntilExit()
        }
        try? FileManager.default.removeItem(at: directory)
        defaults.removePersistentDomain(forName: suite)
    }

    func setDark(_ dark: Bool) {
        if model.dark != dark { model.dark = dark }
    }

    // MARK: The page and its replica

    /// The page as the Settings window shows it: `WorkspaceSettingsView` on the route.
    func hostedPage(_ page: SettingsPage, target: String? = nil) -> AnyView { hostedPageAndNavigation(page, target: target).0 }

    func hostedPageAndNavigation(_ page: SettingsPage, target: String? = nil) -> (AnyView, SettingsNavigation) {
        let navigation = SettingsNavigation()
        if let target { navigation.select(page, target: target) } else { navigation.open(page) }
        return (AnyView(WorkspaceSettingsView(model: model, navigation: navigation)), navigation)
    }

    /// The shared page with the Terminal's hosting in a copy of the Settings window's chrome.
    func sharedPageInChrome(_ page: SettingsPage, target: String?) -> AnyView {
        let shared = TerminalHostedServerSettingsPage.page(for: page) ?? .remoteHosts
        let (store, hosting) = (store, TerminalServerSettings.shared.hosting(feishu: coordinator))
        return AnyView(TerminalSettingsPageChrome(model: model, identity: page.id) {
            ServerSettingsPageView(store: store, page: shared, target: target, targetRevision: target == nil ? 0 : 1)
                .serverSettingsHosting(hosting)
        })
    }
}

// MARK: - The Terminal's page chrome

/// What `WorkspaceSettingsView` puts around a page (its `body`'s modifiers, in its order): the
/// 13 pt text in the theme's foreground when Tint with theme is on, the theme's ink for cards and
/// fields, the window surface behind, the accent, the capsule buttons and the Settings switch, the
/// Terminal's localizer, colour scheme and language. Every case holds it to `WorkspaceSettingsView`:
/// the shared page in this chrome must draw what the Settings window draws.
struct TerminalSettingsPageChrome<Content: View>: View {
    @ObservedObject var model: WorkspaceModel
    let identity: String
    @ViewBuilder var content: () -> Content

    var body: some View {
        let theme = TerminalTheme(dark: model.dark, theme: model.theme, interface: model.interfaceAppearance)
        let tinted = model.interfaceAppearance.tintWithTheme
        Group { content() }
            .id(identity + "/" + model.language.rawValue)
            .buttonStyle(SettingsCapsuleButtonStyle())
            .font(.system(size: 13))
            .foregroundStyle(tinted ? AnyShapeStyle(theme.foreground) : AnyShapeStyle(.primary))
            .scrollContentBackground(.hidden)
            .environment(\.settingsInk, tinted
                ? SettingsInk(background: theme.background, secondary: theme.secondary, field: theme.raisedSurface) : SettingsInk())
            .background(tinted ? theme.windowSurface : Color(nsColor: .windowBackgroundColor))
            .tint(theme.accentSolid)
            .toggleStyle(SettingsSwitchToggleStyle())
            .settingsInputsWithoutFocusRing()
            .environment(\.settingsLocalizer, .terminal)
            .environment(\.colorScheme, model.dark ? .dark : .light)
            .environment(\.locale, model.language.locale)
    }
}

// MARK: - Drawing and comparing

@MainActor
enum ParityRender {
    /// A window no screen shows. AppKit puts a titled window that is off every screen onto the
    /// main one: when it is made, when it is ordered front, and when a sheet is begun on it. This
    /// one takes every such move as a move back to its place far off every display; its sheets
    /// are placed over it, so they are off every display too.
    final class OffscreenWindow: NSWindow {
        static let origin = NSPoint(x: -30_000, y: -30_000)
        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
            NSRect(origin: Self.origin, size: frameRect.size)
        }
        override func setFrame(_ frameRect: NSRect, display flag: Bool) {
            super.setFrame(NSRect(origin: Self.origin, size: frameRect.size), display: flag)
        }
        override func setFrame(_ frameRect: NSRect, display displayFlag: Bool, animate animateFlag: Bool) {
            super.setFrame(NSRect(origin: Self.origin, size: frameRect.size), display: displayFlag, animate: false)
        }
        override func setFrameOrigin(_ point: NSPoint) { super.setFrameOrigin(Self.origin) }
        override func setFrameTopLeftPoint(_ point: NSPoint) { super.setFrameOrigin(Self.origin) }
    }

    /// Thrown when a window of the comparison was found on a display: the run stops there.
    struct WindowOnScreen: Error, CustomStringConvertible {
        var frames: [CGRect]
        var description: String { "a window of the comparison is on a screen at \(frames); the run was stopped" }
    }
    nonisolated(unsafe) static var sawWindowOnScreen = false

    /// The comparison's windows: its hosts and the sheets and panels shown on them. Windows that
    /// other tests of the same run left open are theirs.
    static func ownWindows() -> [NSWindow] {
        NSApp.windows.filter { $0 is OffscreenWindow }.flatMap { [$0] + $0.sheets + ($0.childWindows ?? []) }
    }

    /// Takes the comparison's windows off the screen and stops the run when one of them is on a
    /// display (checked after each window or sheet is shown, before anything else is done).
    static func requireOffscreen() throws {
        let frames = windowsOnScreen()
        guard !frames.isEmpty || sawWindowOnScreen else { return }
        sawWindowOnScreen = true
        for window in ownWindows() where window.isVisible {
            window.sheets.forEach { window.endSheet($0); $0.orderOut(nil) }
            window.orderOut(nil)
        }
        throw WindowOnScreen(frames: frames)
    }

    /// A view in a window of its own, off every screen.
    @MainActor
    final class Host {
        let window: NSWindow
        let root: NSView

        convenience init(_ view: AnyView, size: NSSize, dark: Bool) {
            self.init(content: NSHostingView(rootView: AnyView(view.frame(width: size.width, height: size.height))), size: size, dark: dark)
        }

        init(content: NSView, size: NSSize, dark: Bool) {
            // A panel or sheet with no appearance of its own takes the app's, as in the app.
            NSApp.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            root = content
            root.frame = NSRect(origin: .zero, size: size)
            window = OffscreenWindow(contentRect: NSRect(origin: OffscreenWindow.origin, size: size),
                                     styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.contentView = root
            window.setFrameOrigin(OffscreenWindow.origin)
            guard !ParityRender.sawWindowOnScreen, window.frame.origin == OffscreenWindow.origin else {
                XCTFail("the comparison's window is at \(window.frame.origin), or a window was on a screen before: not shown")
                return
            }
            window.orderFrontRegardless()
        }

        /// The text of the field being edited, or "none".
        var focus: String { ParityRender.focus(of: window) }

        func close() {
            window.orderOut(nil)
            window.contentView = nil
        }

        func capture() -> NSBitmapImageRep { ParityRender.capture(root) }

        /// The accessibility identifiers in the view.
        func identifiers() -> [String] { ParityRender.identifiers(in: root) }

        /// Presses the control with this accessibility identifier, in this process.
        func press(_ identifier: String) -> Bool { ParityRender.press(identifier, in: root) }
    }

    /// Presses the control with this accessibility identifier in `root`, in this process.
    static func press(_ identifier: String, in root: NSView) -> Bool {
        NSApp.setValue(true, forKey: "accessibilityEnhancedUserInterface")
        _ = root.accessibilityChildren()
        let selector = NSSelectorFromString("accessibilityPerformPress")
        typealias Press = @convention(c) (AnyObject, Selector) -> ObjCBool
        // The first that takes the press: a container hands its identifier to what it holds.
        for element in elements(identifier, in: root) {
            guard element.responds(to: selector), let implementation = class_getMethodImplementation(type(of: element), selector) else { continue }
            if unsafeBitCast(implementation, to: Press.self)(element, selector).boolValue { return true }
        }
        return false
    }

    /// The views of this class in `root`.
    static func views<V: NSView>(_ type: V.Type, in root: NSView) -> [V] {
        var found: [V] = []
        func walk(_ view: NSView) {
            if let match = view as? V { found.append(match) }
            view.subviews.forEach(walk)
        }
        walk(root)
        return found
    }

    /// How far down the largest scroll view in `root` is scrolled, in points.
    static func scrollOffset(_ root: NSView) -> CGFloat {
        root.layoutSubtreeIfNeeded()
        let scrolls = views(NSScrollView.self, in: root)
        guard let scroll = scrolls.max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }),
              let document = scroll.documentView else { return 0 }
        let y = scroll.contentView.bounds.origin.y
        return document.isFlipped ? y : document.frame.height - scroll.contentSize.height - y
    }

    /// The text of the field being edited in `window`, or "none".
    static func focus(of window: NSWindow) -> String {
        guard let editor = window.firstResponder as? NSTextView else { return "none" }
        return "field \"\(editor.string)\""
    }

    /// `view` as it draws (two pixels to the point: a window off every screen keeps the main
    /// screen's scale).
    static func capture(_ view: NSView) -> NSBitmapImageRep {
        view.layoutSubtreeIfNeeded()
        let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep
    }

    /// Scrolls the largest scroll view in `root` this far down (0 its top, 1 its end). False when
    /// nothing scrolls.
    static func scroll(_ root: NSView, to fraction: CGFloat) -> Bool {
        root.layoutSubtreeIfNeeded()
        var found: [NSScrollView] = []
        func walk(_ view: NSView) {
            if let scroll = view as? NSScrollView { found.append(scroll) }
            view.subviews.forEach(walk)
        }
        walk(root)
        guard let scroll = found.max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }),
              let document = scroll.documentView, document.frame.height > scroll.contentSize.height + 1 else { return false }
        let travel = document.frame.height - scroll.contentSize.height
        let y = (document.isFlipped ? travel * fraction : travel * (1 - fraction)).rounded()
        scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
        scroll.reflectScrolledClipView(scroll.contentView)
        return true
    }

    /// Where the window server shows a window of the comparison on a display. Empty: nothing of
    /// the comparison is on the user's screen.
    static func windowsOnScreen() -> [CGRect] {
        var displays = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        CGGetActiveDisplayList(16, &displays, &count)
        let screens = displays.prefix(Int(count)).map { CGDisplayBounds($0) }
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        let own = Set(ownWindows().map(\.windowNumber))
        return windows.compactMap { window -> CGRect? in
            guard (window[kCGWindowOwnerPID as String] as? Int32) == getpid(),
                  let number = window[kCGWindowNumber as String] as? Int, own.contains(number),
                  let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { return nil }
            return screens.contains { $0.intersects(rect) } ? rect : nil
        }
    }

    /// Turns the main run loop once (the Terminal's models finish their reads on the main queue).
    static func spin(_ seconds: TimeInterval) {
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(seconds))
    }

    static func fittingSize(_ view: AnyView) -> NSSize {
        let size = NSHostingView(rootView: view).fittingSize
        return NSSize(width: ceil(size.width), height: ceil(size.height))
    }

    private static func children(of object: NSObject) -> [NSObject] {
        var found: [NSObject] = []
        for name in ["accessibilityChildren", "accessibilityChildrenInNavigationOrder", "accessibilityVisibleChildren"] {
            let selector = NSSelectorFromString(name)
            if object.responds(to: selector), let raw = object.perform(selector)?.takeUnretainedValue() as? [Any] {
                found += raw.compactMap { $0 as? NSObject }
            }
        }
        return found
    }

    static func identifiers(in root: NSView) -> [String] {
        NSApp.setValue(true, forKey: "accessibilityEnhancedUserInterface")
        _ = root.accessibilityChildren()
        var visited = Set<ObjectIdentifier>()
        var found: [String] = []
        func walk(_ node: NSObject) {
            guard visited.insert(ObjectIdentifier(node)).inserted else { return }
            let selector = NSSelectorFromString("accessibilityIdentifier")
            if node.responds(to: selector), let identifier = node.perform(selector)?.takeUnretainedValue() as? String, !identifier.isEmpty {
                found.append(identifier)
            }
            children(of: node).forEach(walk)
            ((node as? NSView)?.subviews ?? []).forEach(walk)
        }
        walk(root)
        return found
    }

    /// The elements with this accessibility identifier, outermost first.
    static func elements(_ identifier: String, in root: NSView) -> [NSObject] {
        let selector = NSSelectorFromString("accessibilityIdentifier")
        var visited = Set<ObjectIdentifier>()
        var found: [NSObject] = []
        func walk(_ node: NSObject) {
            guard visited.insert(ObjectIdentifier(node)).inserted else { return }
            if node.responds(to: selector), node.perform(selector)?.takeUnretainedValue() as? String == identifier { found.append(node) }
            children(of: node).forEach(walk)
            ((node as? NSView)?.subviews ?? []).forEach(walk)
        }
        walk(root)
        return found
    }

    /// Waits until `capture` gives the same picture three times in a row (the data arrived, the
    /// animations ended), at least 0.6 s.
    static func settle(timeout: TimeInterval = 8, _ capture: () -> NSBitmapImageRep) async throws {
        let started = Date()
        var last: Data?
        var steady = 0
        while Date().timeIntervalSince(started) < timeout {
            spin(0.05)
            try await Task.sleep(nanoseconds: 150_000_000)
            let rep = capture()
            let data = Data(bytes: rep.bitmapData!, count: rep.bytesPerRow * rep.pixelsHigh)
            steady = data == last ? steady + 1 : 0
            last = data
            if steady >= 3, Date().timeIntervalSince(started) >= 0.6 { return }
        }
        XCTFail("a page kept changing for \(Int(timeout)) s (still loading, or animating)")
    }

    static func png(_ rep: NSBitmapImageRep) throws -> Data {
        try XCTUnwrap(rep.representation(using: .png, properties: [:]))
    }

    /// The pixels of `a` and `b` that differ by more than `tolerance` in a channel, and a picture
    /// of them: red on a faded copy of `a`. Pictures of different sizes differ everywhere.
    static func difference(_ a: NSBitmapImageRep, _ b: NSBitmapImageRep, tolerance: Int) -> (Int, NSBitmapImageRep) {
        let width = a.pixelsWide, height = a.pixelsHigh
        let out = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: width * 4, bitsPerPixel: 32)!
        out.size = a.size
        let target = out.bitmapData!
        guard b.pixelsWide == width, b.pixelsHigh == height, a.samplesPerPixel == b.samplesPerPixel, a.samplesPerPixel >= 3,
              let pa = a.bitmapData, let pb = b.bitmapData else {
            for index in 0..<(width * height) {
                target[index * 4] = 255; target[index * 4 + 1] = 0; target[index * 4 + 2] = 48; target[index * 4 + 3] = 255
            }
            return (width * height, out)
        }
        let samples = a.samplesPerPixel
        var count = 0
        for y in 0..<height {
            let rowA = pa + y * a.bytesPerRow, rowB = pb + y * b.bytesPerRow, rowOut = target + y * width * 4
            let same = memcmp(rowA, rowB, width * samples) == 0
            for x in 0..<width {
                let p = rowA + x * samples, q = rowB + x * samples, o = rowOut + x * 4
                var differs = false
                if !same {
                    for channel in 0..<samples where abs(Int(p[channel]) - Int(q[channel])) > tolerance { differs = true }
                }
                if differs {
                    count += 1
                    o[0] = 255; o[1] = 0; o[2] = 48; o[3] = 255
                } else {
                    o[0] = UInt8(190 + Int(p[0]) / 4); o[1] = UInt8(190 + Int(p[1]) / 4); o[2] = UInt8(190 + Int(p[2]) / 4); o[3] = 255
                }
            }
        }
        return (count, out)
    }

    /// Whether the last rows are one colour: the content ended above them.
    static func bottomIsBlank(_ rep: NSBitmapImageRep, rows: Int = 24) -> Bool {
        guard let data = rep.bitmapData, rep.pixelsHigh > rows else { return false }
        let samples = rep.samplesPerPixel
        let first = data + (rep.pixelsHigh - rows) * rep.bytesPerRow
        for y in (rep.pixelsHigh - rows)..<rep.pixelsHigh {
            let row = data + y * rep.bytesPerRow
            for x in 0..<rep.pixelsWide where memcmp(row + x * samples, first, samples) != 0 { return false }
        }
        return true
    }

    /// The pixels that are not the top-left pixel's colour: how much was drawn.
    static func inkedPixels(_ rep: NSBitmapImageRep) -> Int {
        guard let data = rep.bitmapData else { return 0 }
        let samples = rep.samplesPerPixel
        var count = 0
        for y in 0..<rep.pixelsHigh {
            let row = data + y * rep.bytesPerRow
            for x in 0..<rep.pixelsWide where memcmp(row + x * samples, data, samples) != 0 { count += 1 }
        }
        return count
    }
}
