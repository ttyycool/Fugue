import AppKit
import SwiftUI
import XCTest
@testable import FugueServerSettingsKit

/// Integrations › Feishu after the settings that are fixed on the server left it: the card no
/// longer shows or writes them, and Target Chat ID and the card footer script are folded under
/// "Advanced" at the bottom of the card, as in the Terminal's Settings (`FeishuBridgeSettingsView`):
/// closed whenever the page opens, opened by hand or by a settings-search result for one of the
/// two rows, which the page then scrolls to.
@MainActor
final class FeishuAdvancedTests: XCTestCase {
    override func tearDown() {
        ServerSettingsLocalization.language = .english
        super.tearDown()
    }

    /// The `bridge` keys the server no longer reads (`RETIRED_KEYS` in
    /// `server/crates/fugue-feishu/src/bridge/settings.rs`).
    private static let retiredKeys = ["user_oauth_keepalive_enabled", "auto_rename_flat_groups", "multi_bot_policy",
                                      "show_card_usage", "show_reply_timing", "web_terminal_agents_skip_permissions"]
    /// The controls of the rows that were removed with them.
    private static let retiredIdentifiers = ["fugue-feishu-flat-group-auto-rename", "fugue-feishu-multi-bot-policy",
                                             "fugue-feishu-show-card-usage", "fugue-feishu-show-reply-timing",
                                             "fugue-feishu-web-agents-skip-permissions", "fugue-feishu-user-oauth-keepalive"]
    /// The fields of the rows inside Advanced, by placeholder (SwiftUI gives the AppKit field no identifier).
    private static let targetChatField = "ou_… / oc_…"
    private static let footerScriptField = "~/.fugue/scripts/card-footer.sh"

    // MARK: The disclosure's state

    func testAdvancedIsClosedUntilItIsOpenedByHand() {
        var advanced = FeishuAdvancedDisclosure()
        XCTAssertFalse(advanced.isExpanded(target: nil, revision: 0), "closed when the page opens")
        advanced.settle(target: nil, revision: 0)
        XCTAssertFalse(advanced.isExpanded(target: nil, revision: 0))
        // A request for the card itself, or for another page's section, leaves it closed.
        for target in ["feishu-bridge", "web-shell", "remote-hosts-relay", ""] {
            XCTAssertFalse(advanced.isExpanded(target: target, revision: 1), target)
            advanced.settle(target: target, revision: 1)
            XCTAssertFalse(advanced.isExpanded(target: target, revision: 1), target)
        }

        advanced.toggle(target: nil, revision: 1)
        XCTAssertTrue(advanced.isExpanded(target: nil, revision: 1), "opened by hand")
        XCTAssertTrue(advanced.isExpanded(target: "feishu-bridge", revision: 2), "a request for another row does not close it")
        advanced.toggle(target: nil, revision: 1)
        XCTAssertFalse(advanced.isExpanded(target: nil, revision: 1), "closed by hand")

    }

    func testARequestForARowInsideAdvancedOpensItEveryTimeItIsMade() {
        XCTAssertEqual(FeishuPage.advancedRowIDs, ["feishu-target-chat-id", "feishu-card-footer-extension"])
        for row in [FeishuPage.targetChatRowID, FeishuPage.cardFooterScriptRowID] {
            var advanced = FeishuAdvancedDisclosure()
            // The page comes up for the request: the rows are there in that same pass, before
            // the page has appeared and settled, so there is a row to scroll to.
            XCTAssertTrue(advanced.isExpanded(target: row, revision: 4), row)
            advanced.settle(target: row, revision: 4)
            XCTAssertTrue(advanced.isExpanded(target: row, revision: 4))
            XCTAssertTrue(advanced.shown, "it stays open after the request was acted on")
            XCTAssertTrue(advanced.isExpanded(target: nil, revision: 5), "and while other settings are asked for")

            // Closed by hand: the request that opened it does not open it again by itself…
            advanced.toggle(target: row, revision: 4)
            XCTAssertFalse(advanced.isExpanded(target: row, revision: 4))
            advanced.settle(target: row, revision: 4)
            XCTAssertFalse(advanced.isExpanded(target: row, revision: 4))
            // …and choosing the same result again does (its number moved).
            XCTAssertTrue(advanced.isExpanded(target: row, revision: 5), "\(row) asked for again")
            advanced.settle(target: row, revision: 5)
            XCTAssertTrue(advanced.shown)

            // The click that closes it while a request is still pending settles that request.
            var pending = FeishuAdvancedDisclosure()
            XCTAssertTrue(pending.isExpanded(target: row, revision: 9))
            pending.toggle(target: row, revision: 9)
            XCTAssertFalse(pending.isExpanded(target: row, revision: 9))
        }
    }

    /// The navigation hands the page the target and a number that moves with every request, the
    /// same result chosen twice included (`SettingsHistory.revision`).
    func testChoosingASearchResultTwiceIsTwoRequestsForItsRow() throws {
        let navigation = ServerSettingsNavigation(page: .integrations)
        for (query, id, row) in [("Target Chat ID", "feishu-target-chat-id", FeishuPage.targetChatRowID),
                                 ("Custom card footer script", "feishu-card-footer-extension", FeishuPage.cardFooterScriptRowID)] {
            navigation.query = query
            let entry = try XCTUnwrap(navigation.results.first { $0.id == id }, query)
            XCTAssertEqual(entry.page, .integrations)
            XCTAssertEqual(entry.target, row, "the result leads to the row, not just the Feishu card")
            navigation.select(entry.page, target: entry.target)
            let first = navigation.route.revision
            XCTAssertEqual(navigation.route.focusTarget, row)
            navigation.select(entry.page, target: entry.target)
            XCTAssertEqual(navigation.route.focusTarget, row)
            XCTAssertNotEqual(navigation.route.revision, first, "the same result again is a new request")
            XCTAssertEqual(navigation.page, .integrations)
            navigation.query = ""
        }

        // "advanced" finds the two rows, in English and in Chinese.
        let rows = ["feishu-card-footer-extension", "feishu-target-chat-id"]
        XCTAssertEqual(ServerSettingsSearchEntry.matches("advanced").map(\.id).sorted(), rows)
        ServerSettingsLocalization.language = .simplifiedChinese
        XCTAssertEqual(ServerSettingsSearchEntry.matches("高级").map(\.id).sorted(), rows)
        XCTAssertEqual(SL("Advanced"), "高级")
        XCTAssertEqual(SL("Expanded"), "已展开")
        XCTAssertEqual(SL("Collapsed"), "已折叠")
    }

    /// The results for the settings that are fixed now are gone from the search.
    func testTheSearchNoLongerListsTheRemovedRows() {
        let removed = ["feishu-flat-group-auto-rename", "feishu-multi-bot-policy", "feishu-card-usage", "feishu-reply-timing",
                       "feishu-user-oauth-keepalive", "local-control"]
        let ids = Set(ServerSettingsSearchEntry.all.map(\.id))
        XCTAssertEqual(ids.intersection(removed), [])
        for language in [ServerSettingsLanguage.english, .simplifiedChinese] {
            ServerSettingsLocalization.language = language
            for query in ["rename", "primary bot", "usage", "timing", "keepalive", "skip permission", "feishu", "飞书", "保活", "耗时"] {
                XCTAssertEqual(Set(ServerSettingsSearchEntry.matches(query).map(\.id)).intersection(removed), [], query)
            }
            XCTAssertTrue(ServerSettingsSearchEntry.matches("keepalive").contains { $0.id == "feishu-user-oauth" },
                          "the user OAuth row, which says its token is kept fresh, is still found")
        }
    }

    // MARK: The page

    /// Advanced on the page: closed when the page comes up, every time; opened and closed by its
    /// heading; folding the rows changes no setting.
    func testAdvancedIsCollapsedWheneverThePageOpensAndTogglesByHand() async throws {
        let (store, transport) = SettingsFixtures.store()
        try setTarget("oc_team", transport)
        await store.start()
        defer { store.stop() }
        let writes = { transport.count("feishu.update_config") + transport.count("feishu.set_config") }

        func open() async -> (NSWindow, NSView) {
            await offscreen(ServerSettingsDetail(store: store, navigation: ServerSettingsNavigation(page: .integrations)),
                            size: NSSize(width: 525, height: 2600))
        }
        let (window, host) = await open()
        defer { window.close() }
        var toggle = try XCTUnwrap(element("fugue-feishu-advanced-toggle", in: host), "the Feishu card ends with Advanced")
        XCTAssertEqual(FeishuPage.advancedToggleIdentifier, "fugue-feishu-advanced-toggle")
        XCTAssertEqual(value(of: toggle), "Collapsed")
        XCTAssertNil(field(Self.targetChatField, in: host), "Target Chat ID is folded away")
        XCTAssertNil(field(Self.footerScriptField, in: host), "the card footer script is folded away")
        XCTAssertNil(element("fugue-feishu-target-id", in: host))
        XCTAssertNil(element("fugue-feishu-footer-extension-refresh", in: host))

        XCTAssertTrue(press(toggle))
        await settle(host)
        toggle = try XCTUnwrap(element(FeishuPage.advancedToggleIdentifier, in: host))
        XCTAssertEqual(value(of: toggle), "Expanded")
        XCTAssertEqual(field(Self.targetChatField, in: host)?.stringValue, "oc_team")
        XCTAssertEqual(field(Self.footerScriptField, in: host)?.stringValue, "~/.fugue/scripts/card-footer.sh")
        XCTAssertNotNil(element("fugue-feishu-footer-extension-refresh", in: host), "the refresh interval goes with the script")
        XCTAssertNotNil(element("fugue-feishu-target-id", in: host))
        // Advanced is the last thing in the card, after the relay row; its rows show under it,
        // Target Chat ID first.
        let relay = try XCTUnwrap(element("fugue-feishu-relay-row", in: host))
        let target = try XCTUnwrap(field(Self.targetChatField, in: host))
        let script = try XCTUnwrap(field(Self.footerScriptField, in: host))
        XCTAssertGreaterThan(frame(of: relay).minY, frame(of: toggle).maxY, "Advanced comes after the relay row")
        XCTAssertGreaterThan(frame(of: toggle).minY, target.accessibilityFrame().maxY, "its rows show under its heading")
        XCTAssertGreaterThan(target.accessibilityFrame().minY, script.accessibilityFrame().maxY, "Target Chat ID, then the script")

        XCTAssertTrue(press(toggle))
        await settle(host)
        XCTAssertNil(field(Self.targetChatField, in: host))
        XCTAssertNil(field(Self.footerScriptField, in: host))
        toggle = try XCTUnwrap(element(FeishuPage.advancedToggleIdentifier, in: host))
        XCTAssertEqual(value(of: toggle), "Collapsed")

        // Opened by hand, then the page comes up again: closed.
        XCTAssertTrue(press(toggle))
        await settle(host)
        XCTAssertNotNil(field(Self.targetChatField, in: host))
        let (again, againHost) = await open()
        defer { again.close() }
        XCTAssertNil(field(Self.targetChatField, in: againHost))
        XCTAssertNil(field(Self.footerScriptField, in: againHost))
        XCTAssertEqual(writes(), 0, "folding the rows changes no setting")
        XCTAssertEqual(store.feishuChats.map(\.id), ["oc_team", "oc_ops"], "the bot's groups are read with Advanced closed")

        // The heading and its state are worded in the settings language.
        ServerSettingsLocalization.language = .simplifiedChinese
        let (chinese, chineseHost) = await open()
        defer { chinese.close() }
        XCTAssertEqual(value(of: try XCTUnwrap(element(FeishuPage.advancedToggleIdentifier, in: chineseHost))), "已折叠")
    }

    /// A settings-search result for a row inside Advanced opens Advanced and scrolls to the row,
    /// again after it was closed by hand; the page opened any other way has it closed.
    func testASearchResultForARowInsideAdvancedOpensItAndScrollsToTheRow() async throws {
        let (store, transport) = SettingsFixtures.store()
        try setTarget("oc_team", transport)
        await store.start()
        defer { store.stop() }

        let navigation = ServerSettingsNavigation(page: .integrations)
        // A window much shorter than the page: the rows inside Advanced are far below the fold.
        let (window, host) = await offscreen(ServerSettingsDetail(store: store, navigation: navigation), size: NSSize(width: 525, height: 420))
        defer { window.close() }
        func shown(_ placeholder: String) -> Bool {
            guard let found = field(placeholder, in: host) else { return false }
            return host.bounds.contains(found.convert(found.bounds, to: host))
        }
        func toggleValue() throws -> String { value(of: try XCTUnwrap(element(FeishuPage.advancedToggleIdentifier, in: host))) }
        XCTAssertNil(field(Self.targetChatField, in: host), "opened from the sidebar, Advanced is closed")
        XCTAssertNil(field(Self.footerScriptField, in: host))

        let entries = [("Target Chat ID", "feishu-target-chat-id", Self.targetChatField),
                       ("Custom card footer script", "feishu-card-footer-extension", Self.footerScriptField)]
        for (query, id, placeholder) in entries {
            // Away and back through a search result, as picking it in the Settings search does.
            navigation.select(.server)
            await settle(host)
            XCTAssertNil(field(placeholder, in: host))
            navigation.query = query
            await settle(host)
            let entry = try XCTUnwrap(navigation.results.first { $0.id == id })
            navigation.select(entry.page, target: entry.target)
            await settle(host)
            XCTAssertNotNil(field(Self.targetChatField, in: host), "\(id) opens Advanced")
            XCTAssertNotNil(field(Self.footerScriptField, in: host))
            XCTAssertTrue(shown(placeholder), "\(id): the page scrolled to its row")
            XCTAssertEqual(try toggleValue(), "Expanded")

            // Closed by hand, and the same result chosen again without leaving the page.
            XCTAssertTrue(press(try XCTUnwrap(element(FeishuPage.advancedToggleIdentifier, in: host))))
            await settle(host)
            XCTAssertNil(field(placeholder, in: host), "closed by hand")
            navigation.select(.integrations, target: "web-shell")
            await settle(host)
            XCTAssertNil(field(placeholder, in: host), "a request for another section leaves it closed")
            XCTAssertFalse(shown(placeholder))
            navigation.select(entry.page, target: entry.target)
            await settle(host)
            XCTAssertEqual(try toggleValue(), "Expanded", "\(id) chosen again opens Advanced again")
            XCTAssertTrue(shown(placeholder), "\(id): and the page scrolled to its row again")
            // Scrolled away while it is open: the same result brings the row back.
            navigation.select(.integrations, target: "coding-agents")
            await settle(host)
            XCTAssertFalse(shown(placeholder))
            navigation.select(entry.page, target: entry.target)
            await settle(host)
            XCTAssertTrue(shown(placeholder), "\(id): the same result scrolls to its row again")
            navigation.query = ""
        }

        // A result for a row outside Advanced, and the page opened again from the sidebar: closed.
        navigation.select(.server)
        await settle(host)
        navigation.select(.integrations, target: "feishu-bridge")
        await settle(host)
        XCTAssertNil(field(Self.targetChatField, in: host), "a result for another Feishu row leaves Advanced closed")
        XCTAssertEqual(try toggleValue(), "Collapsed")
        navigation.select(.server)
        await settle(host)
        navigation.show(.integrations)
        await settle(host)
        XCTAssertNil(field(Self.targetChatField, in: host))
        XCTAssertNil(field(Self.footerScriptField, in: host))
    }

    // MARK: The settings that are fixed now

    /// The card has no control for a setting the server fixed, and nothing it sends names one:
    /// every switch of the card flipped, and the two rows inside Advanced sent as the page sends
    /// them, on a server whose settings still hold the old keys.
    func testTheCardNeitherShowsNorWritesTheSettingsThatAreFixedNow() async throws {
        let (store, transport) = SettingsFixtures.store()
        // An older client wrote them once: the server keeps them as sent and reads none.
        var config = try XCTUnwrap(transport.replies["feishu.get_config"] as? [String: Any])
        var bridge = try XCTUnwrap(config["bridge"] as? [String: Any])
        bridge.merge(["user_oauth_keepalive_enabled": false, "auto_rename_flat_groups": true, "multi_bot_policy": "actAsPrimary",
                      "show_card_usage": true, "show_reply_timing": true, "web_terminal_agents_skip_permissions": true]) { $1 }
        config["bridge"] = bridge
        transport.replies["feishu.get_config"] = config
        transport.replies["feishu.update_config"] = ["ok": true]
        await store.start()
        defer { store.stop() }
        XCTAssertTrue(store.supports(ServerSettingsFeature.feishuConfigPatch))

        let navigation = ServerSettingsNavigation(page: .integrations)
        navigation.select(.integrations, target: FeishuPage.cardFooterScriptRowID)
        let (window, host) = await offscreen(ServerSettingsDetail(store: store, navigation: navigation), size: NSSize(width: 525, height: 3000))
        defer { window.close() }
        for identifier in Self.retiredIdentifiers {
            XCTAssertNil(element(identifier, in: host), "\(identifier) is no control of the card any more")
        }

        // The card's switches, in its order, each with what it writes.
        let switches: [(identifier: String, section: String?, key: String)] = [
            ("fugue-feishu-auto-bind", "bridge", "auto_bind_agent_panes"),
            ("fugue-feishu-group-flat-chat", "bridge", "group_session_layout"),
            ("fugue-feishu-group-mention-free", "bridge", "group_mention_free"),
            ("fugue-feishu-show-tool-calls", nil, "show_tools"),
            ("fugue-feishu-show-thinking", nil, "show_thinking"),
            ("fugue-feishu-repost-finished-replies", "bridge", "repost_finished_turn_cards"),
        ]
        var previous: CGFloat = .greatestFiniteMagnitude
        for (identifier, section, key) in switches {
            let control = try XCTUnwrap(element(identifier, in: host), identifier)
            XCTAssertLessThan(frame(of: control).midY, previous, "\(identifier) follows the row before it")
            previous = frame(of: control).midY
            let before = transport.count("feishu.update_config")
            XCTAssertTrue(press(control), identifier)
            try await waitUntil("\(identifier) was sent") { transport.count("feishu.update_config") > before && !store.busy.contains(.feishu) }
            let patch = try XCTUnwrap(transport.lastParams("feishu.update_config")?["patch"] as? [String: Any])
            let sent = try XCTUnwrap(section.map { patch[$0] as? [String: Any] } ?? patch, identifier)
            XCTAssertEqual(Array(sent.keys), [key], "\(identifier) writes its own setting and nothing else")
            XCTAssertEqual(patch.count, 1, identifier)
            await settle(host, 0.1)
        }
        let toggle = try XCTUnwrap(element(FeishuPage.advancedToggleIdentifier, in: host))
        XCTAssertLessThan(frame(of: toggle).midY, previous, "Advanced closes the card")

        // The rows inside Advanced: the target and the footer script, as the page sends them.
        let refused = await store.setFeishuTarget("oc_ops")
        XCTAssertNil(refused)
        await store.patchFeishu(["bridge": ["card_footer_extension_command": "echo hi", "card_footer_extension_refresh_seconds": 45]])

        let patches = transport.calls.filter { $0.method == "feishu.update_config" }.compactMap { $0.params["patch"] as? [String: Any] }
        XCTAssertEqual(patches.count, switches.count + 2)
        XCTAssertEqual(transport.count("feishu.set_config"), 0)
        var written = Set<String>()
        for patch in patches {
            written.formUnion(patch.keys)
            written.formUnion((patch["bridge"] as? [String: Any] ?? [:]).keys)
        }
        XCTAssertEqual(written.intersection(Self.retiredKeys), [], "a setting that is fixed now was written")
        XCTAssertEqual(written, ["bridge", "auto_bind_agent_panes", "group_session_layout", "group_mention_free", "show_tools", "show_thinking",
                                 "repost_finished_turn_cards", "receive_id", "receive_id_type", "card_footer_extension_command",
                                 "card_footer_extension_refresh_seconds"])
    }

    /// No source of the kit names a setting that is fixed now, so no page, model or store path
    /// can read or write one; nor does the user OAuth's state carry the keepalive switch.
    func testNoSourceOfTheKitNamesASettingThatIsFixedNow() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let folder = root.appendingPathComponent("Sources/FugueServerSettingsKit")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil))
        var read = 0
        for case let file as URL in files where file.pathExtension == "swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            read += 1
            for word in Self.retiredKeys + Self.retiredIdentifiers + ["keepalive_enabled", "keepaliveEnabled", "fugue web url"] {
                XCTAssertFalse(text.contains(word), "\(file.lastPathComponent) names \(word)")
            }
        }
        XCTAssertGreaterThan(read, 25, "the kit's sources were read")

        // The server still answers `keepalive_enabled` (always true): the status reads without it.
        let status = FeishuUserOAuthStatus(reply: ["authorized": true, "keepalive_enabled": false, "redirect_uri": "http://127.0.0.1:1/cb"])
        XCTAssertEqual(status, FeishuUserOAuthStatus(authorized: true, redirectURI: "http://127.0.0.1:1/cb"))
    }

    func testPersonalFeishuSuffixCanBeAppliedAndCleared() async throws {
        let server = try ScratchFugueServer.start()
        defer { server.stop() }
        let store = server.store()
        await store.start()
        defer { store.stop() }
        await store.setFeishuBridge("allow_send_as_user", true)
        let (window, host) = await offscreen(FeishuSendAsUserSection(store: store), size: NSSize(width: 450, height: 320))
        defer { window.close() }
        let placeholder = SL("🤖 Sent by AI, for reference only")
        for text in ["🤖 AI draft", ""] {
            let input = try XCTUnwrap(field(placeholder, in: host))
            XCTAssertTrue(window.makeFirstResponder(input))
            let editor = try XCTUnwrap(input.currentEditor() as? NSTextView)
            editor.selectAll(nil)
            if text.isEmpty { editor.deleteBackward(nil) } else { editor.insertText(text, replacementRange: editor.selectedRange()) }
            await settle(host)
            XCTAssertTrue(press(try XCTUnwrap(element("fugue-feishu-user-send-footer-apply", in: host))))
            try await waitUntil("the applied message suffix is saved") {
                store.feishuConfig?.bridge["send_as_user_footer"] as? String == text
            }
            await settle(host)
            XCTAssertEqual(field(placeholder, in: host)?.stringValue, text)
            XCTAssertNil(element("fugue-feishu-user-send-footer-apply", in: host))
        }
    }

    func testPersonalFeishuDeliveryProvider() async throws {
        let features = SettingsFixtures.allFeatures + ["feishu_send_as_user.v1", "feishu_send_as_user_plugins.v1"]
        let (store, transport) = SettingsFixtures.store(features: features)
        var cfg = try XCTUnwrap(transport.replies["feishu.get_config"] as? [String: Any])
        cfg["bridge"] = ["allow_send_as_user": true, "send_as_user_provider": "plugin:example"]
        transport.replies["feishu.get_config"] = cfg
        transport.replies["feishu.send_as_user.providers"] = ["providers": [
            ["id": "plugin:example", "name": "Example Provider", "valid": true,
             "auth_methods": ["qr"], "warning": "This provider is maintained separately."]
        ]]
        transport.replies["feishu.cli/user_send"] = ["reply": ["authorized": true,
            "transient_error": "Offline", "detail": "Showing saved account.",
            "account": ["account_id": "123456", "display_name": "Example User"]]]
        func lastProbe() -> Bool? {
            let args = transport.lastParams("feishu.cli", subcommand: "user_send")?["args"] as? [String: Any]
            return args?["probe"] as? Bool
        }
        await store.start()
        defer { store.stop() }
        for dark in [false, true] {
            ServerSettingsLocalization.language = dark ? .simplifiedChinese : .english
            let view = FeishuSendAsUserSection(store: store)
                .frame(width: 450, alignment: .leading)
                .background(Color(nsColor: .windowBackgroundColor))
            let (window, host) = await offscreen(view, size: NSSize(width: 450, height: 320))
            defer { window.orderOut(nil) }
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            XCTAssertNotNil(element("fugue-feishu-user-send-provider", in: host))
            XCTAssertNil(element("fugue-feishu-user-send-footer", in: host), "older servers cannot enforce the suffix")
            XCTAssertNil(element("fugue-feishu-user-send-authorize", in: host))
            XCTAssertEqual(lastProbe(), false)
            XCTAssertNotNil(element("fugue-feishu-user-send-status-note", in: host))
            XCTAssertTrue(press(try XCTUnwrap(element("fugue-feishu-user-send-refresh", in: host))))
            await settle(host)
            XCTAssertEqual(lastProbe(), true)
            NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
            await settle(host)
            XCTAssertEqual(lastProbe(), false)
            let signIn = try XCTUnwrap(element("fugue-feishu-user-send-sign-in", in: host))
            let summary = transport.replies["feishu.cli/user_send"]
            transport.replies["feishu.cli/user_send"] = ["reply": ["status": "qr_required", "login_id": "example",
                "qr_content": "example", "expires_at": "2030-01-01T00:00:00Z", "poll_interval_ms": 3000]]
            XCTAssertTrue(press(signIn))
            await settle(host)
            let args = transport.lastParams("feishu.cli", subcommand: "user_send")?["args"] as? [String: Any]
            XCTAssertEqual(args?["action"] as? String, "auth_login")
            XCTAssertNotNil(element("fugue-feishu-user-send-qr", in: host))
            if let dir = ProcessInfo.processInfo.environment["SS_RENDER_DIR"] {
                let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: rep)
                let image = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                try image.write(to: URL(fileURLWithPath: dir).appendingPathComponent(dark ? "provider-dark.png" : "provider-light.png"))
            }
            XCTAssertTrue(press(try XCTUnwrap(element("fugue-feishu-user-send-cancel", in: host))))
            await settle(host)
            let cancel = transport.lastParams("feishu.cli", subcommand: "user_send")?["args"] as? [String: Any]
            XCTAssertEqual(cancel?["action"] as? String, "auth_cancel")
            XCTAssertNil(element("fugue-feishu-user-send-qr", in: host))
            transport.replies["feishu.cli/user_send"] = summary
        }
        transport.replies["feishu.send_as_user.providers"] = ["providers": []]
        cfg["bridge"] = ["allow_send_as_user": true]
        transport.replies["feishu.get_config"] = cfg
        await store.reload(.feishu)
        let (window, host) = await offscreen(FeishuSendAsUserSection(store: store), size: NSSize(width: 450, height: 320))
        defer { window.orderOut(nil) }
        XCTAssertNil(element("fugue-feishu-user-send-provider", in: host))
        XCTAssertNotNil(element("fugue-feishu-user-send-authorize", in: host))
    }

    // MARK: Hosting and accessibility

    private func setTarget(_ target: String, _ transport: MockSettingsTransport) throws {
        var config = try XCTUnwrap(transport.replies["feishu.get_config"] as? [String: Any])
        config["receive_id"] = target
        transport.replies["feishu.get_config"] = config
    }

    private func offscreen<V: View>(_ view: V, size: NSSize) async -> (NSWindow, NSView) {
        _ = NSApplication.shared
        NSApp.setValue(true, forKey: "accessibilityEnhancedUserInterface")
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -5000, y: -5000), size: size),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        _ = host.accessibilityChildren()
        window.displayIfNeeded()
        await settle(host, 0.6)
        return (window, host)
    }

    /// Lets the page act and lay out. The wait suspends the test, so what the page hands to the
    /// main queue runs (its tasks, the scroll to a row): a run loop turned from inside an async
    /// test does not drain that queue.
    private func settle(_ host: NSView, _ seconds: TimeInterval = 0.6) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        host.layoutSubtreeIfNeeded()
        _ = host.accessibilityChildren()
    }

    private func children(of object: NSObject) -> [NSObject] {
        var found: [NSObject] = []
        for name in ["accessibilityChildren", "accessibilityChildrenInNavigationOrder", "accessibilityVisibleChildren"] {
            let selector = NSSelectorFromString(name)
            if object.responds(to: selector), let raw = object.perform(selector)?.takeUnretainedValue() as? [Any] {
                found += raw.compactMap { $0 as? NSObject }
            }
        }
        return found
    }

    private func string(_ name: String, of object: NSObject) -> String {
        let selector = NSSelectorFromString(name)
        guard object.responds(to: selector) else { return "" }
        return object.perform(selector)?.takeUnretainedValue() as? String ?? ""
    }

    /// The accessibility element with `identifier` under `root`, views and their elements alike.
    private func element(_ identifier: String, in root: NSView) -> NSObject? {
        var visited = Set<ObjectIdentifier>()
        func walk(_ node: NSObject) -> NSObject? {
            guard visited.insert(ObjectIdentifier(node)).inserted else { return nil }
            if string("accessibilityIdentifier", of: node) == identifier { return node }
            for child in children(of: node) {
                if let found = walk(child) { return found }
            }
            for subview in (node as? NSView)?.subviews ?? [] {
                if let found = walk(subview) { return found }
            }
            return nil
        }
        return walk(root)
    }

    private func value(of object: NSObject) -> String { string("accessibilityValue", of: object) }

    private func frame(of object: NSObject) -> NSRect {
        if let element = object as? NSAccessibilityElementProtocol { return element.accessibilityFrame() }
        let selector = NSSelectorFromString("accessibilityFrame")
        guard object.responds(to: selector), let implementation = class_getMethodImplementation(type(of: object), selector) else { return .zero }
        typealias Frame = @convention(c) (AnyObject, Selector) -> NSRect
        return unsafeBitCast(implementation, to: Frame.self)(object, selector)
    }

    private func press(_ object: NSObject) -> Bool {
        let selector = NSSelectorFromString("accessibilityPerformPress")
        guard object.responds(to: selector), let implementation = class_getMethodImplementation(type(of: object), selector) else { return false }
        typealias Press = @convention(c) (AnyObject, Selector) -> ObjCBool
        return unsafeBitCast(implementation, to: Press.self)(object, selector).boolValue
    }

    /// An editable field by its placeholder.
    private func field(_ placeholder: String, in root: NSView) -> NSTextField? {
        if let found = root as? NSTextField, found.isEditable, found.placeholderString == placeholder { return found }
        for subview in root.subviews {
            if let found = field(placeholder, in: subview) { return found }
        }
        return nil
    }
}
