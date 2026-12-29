import CryptoKit
import Darwin
import FugueCodingAgents
import os
import XCTest
import CTerminal
@testable import Fugue
import FugueTestDefaults

final class MockFeishuMessaging: FeishuBridgeMessaging, @unchecked Sendable {
    var postedCards: [(id: String, data: Data, receiveID: String, receiveType: String)] = []
    var repliedCards: [(id: String, rootID: String, data: Data)] = []
    var patchedCards: [(messageID: String, data: Data)] = []
    var deletedMessageIDs: [String] = []
    var allowDeleteMessage: Bool = true
    var repliedTexts: [(rootID: String, text: String)] = []
    var discoveredChatsToReturn: [FeishuDiscoveredChat] = []
    var snapshotsByMessageID: [String: FeishuQuotedMessageSnapshot] = [:]
    var fetchedSnapshotIDs: [String] = []
    var downloadedImageRequests: [(messageID: String, imageKey: String)] = []
    var imageDownloadHandler: ((String, String) async throws -> FeishuDownloadedImage)?
    var identityToReturn = FeishuBotIdentity()
    var groupAllMessageScopeToReturn: Bool? = nil
    var appScopesFetchResults: [FeishuAppScopesFetchResult] = []
    var defaultAppScopesFetchResult: FeishuAppScopesFetchResult = .unavailable("Mock")
    var fetchAppScopesCallCount = 0
    var ensureWebSocketConfigResult = true
    var ensureWebSocketConfigCallCount = 0
    var onPostCard: ((Data) async -> Void)?
    var onReplyCardInThread: ((String) async -> Void)?
    var postCounter = 0
    var replyCounter = 0

    // MARK: Send failure injection

    /// The calls that send a card: a new message, a reply, or a patch of a message already sent.
    enum Send: Equatable { case post, reply, patch }

    /// What Feishu answers when it turns a message down for good (here: the message was recalled).
    static let rejection = FeishuBridgeError.apiError(230011, "The message has been recalled.")
    /// What Feishu answers when the app sends too fast.
    static let rateLimit = FeishuBridgeError.apiError(99991400, "request trigger frequency limit")

    private struct SendFailureRule {
        var send: Send
        /// The message patched or replied to; nil matches any.
        var messageID: String?
        /// Matching calls to let through before failing.
        var skip: Int
        /// Calls still to fail; nil fails every one.
        var remaining: Int?
        var error: Error
    }
    private var sendFailureRules: [SendFailureRule] = []
    /// Every send attempted, failed ones included. `messageID` is the message patched or replied to.
    private(set) var sendAttempts: [(send: Send, messageID: String?)] = []
    /// The sends that failed by injection.
    private(set) var failedSends: [(send: Send, messageID: String?)] = []

    /// Fails calls of `send`: the `call`th from now on (1 is the next) and the `times - 1` after it,
    /// or every call from there with `times` nil. With `messageID`, only patches of or replies to
    /// that message count.
    func failSend(
        _ send: Send,
        messageID: String? = nil,
        call: Int = 1,
        times: Int? = 1,
        with error: Error = MockFeishuMessaging.rejection
    ) {
        sendFailureRules.append(SendFailureRule(
            send: send, messageID: messageID, skip: max(0, call - 1), remaining: times, error: error
        ))
    }

    func clearSendFailures() {
        sendFailureRules.removeAll()
    }

    func attemptCount(_ send: Send, messageID: String? = nil) -> Int {
        sendAttempts.filter { $0.send == send && (messageID == nil || $0.messageID == messageID) }.count
    }

    /// Records the attempt and throws when a rule fails it; a failed send leaves no card behind.
    private func attempt(_ send: Send, messageID: String?) throws {
        sendAttempts.append((send, messageID))
        for index in sendFailureRules.indices {
            let rule = sendFailureRules[index]
            guard rule.send == send, rule.messageID == nil || rule.messageID == messageID else { continue }
            if rule.skip > 0 {
                sendFailureRules[index].skip -= 1
                continue
            }
            if let remaining = rule.remaining {
                if remaining <= 1 {
                    sendFailureRules.remove(at: index)
                } else {
                    sendFailureRules[index].remaining = remaining - 1
                }
            }
            failedSends.append((send, messageID))
            throw rule.error
        }
    }

    func validateCredentials(preferences: FeishuBridgePreferences) async throws {}

    func postCard(
        cardData: Data,
        preferences: FeishuBridgePreferences,
        receiveIDOverride: String?,
        receiveIDTypeOverride: String?
    ) async throws -> String {
        if let onPostCard {
            await onPostCard(cardData)
        }
        try attempt(.post, messageID: nil)
        postCounter += 1
        let msgID = "om_root_\(postCounter)"
        let rID = receiveIDOverride ?? preferences.trimmedTargetID
        let rType = receiveIDTypeOverride ?? preferences.effectiveReceiveIDType.rawValue
        postedCards.append((msgID, cardData, rID, rType))
        return msgID
    }

    func replyCardInThread(
        rootMessageID: String,
        cardData: Data,
        preferences: FeishuBridgePreferences
    ) async throws -> String {
        try attempt(.reply, messageID: rootMessageID)
        replyCounter += 1
        let replyID = "om_seg_\(replyCounter)"
        if let hook = onReplyCardInThread {
            await hook(replyID)
        }
        repliedCards.append((replyID, rootMessageID, cardData))
        return replyID
    }

    /// Bots per group for `listChatBots`; a group without an entry fails the lookup.
    var chatBotsByChat: [String: [FeishuChatBot]] = [:]
    var chatBotLookups = 0
    /// Live group names for `fetchChatName` and `updateChatName`.
    var chatNamesByChat: [String: String] = [:]
    var renamedChats: [(chatID: String, name: String)] = []
    var renameChatError: Error?

    /// Holds `listChatBots` back so several messages wait on one lookup.
    var chatBotsDelayNanoseconds: UInt64 = 0
    var renameAttempts = 0

    func listChatBots(chatID: String, preferences: FeishuBridgePreferences) async throws -> [FeishuChatBot] {
        chatBotLookups += 1
        if chatBotsDelayNanoseconds > 0 { try await Task.sleep(nanoseconds: chatBotsDelayNanoseconds) }
        guard let bots = chatBotsByChat[chatID] else { throw FeishuBridgeError.apiError(-1, "bot list unavailable") }
        return bots
    }

    func fetchChatName(chatID: String, preferences: FeishuBridgePreferences) async throws -> String {
        guard let name = chatNamesByChat[chatID] else { throw FeishuBridgeError.apiError(-1, "unknown chat") }
        return name
    }

    /// `chat_mode` per chat for `fetchChatInfo`; chats without an entry report none.
    var chatModesByChat: [String: String] = [:]

    func fetchChatInfo(chatID: String, preferences: FeishuBridgePreferences) async throws -> FeishuChatInfo {
        FeishuChatInfo(
            chatID: chatID,
            name: try await fetchChatName(chatID: chatID, preferences: preferences),
            chatMode: chatModesByChat[chatID]
        )
    }

    func updateChatName(chatID: String, name: String, preferences: FeishuBridgePreferences) async throws {
        renameAttempts += 1
        if let renameChatError { throw renameChatError }
        renamedChats.append((chatID, name))
        chatNamesByChat[chatID] = name
    }

    /// Main-chat quoted replies (`reply_in_thread: false`); thread replies keep going to `repliedCards`.
    var quotedReplies: [(id: String, quotedMessageID: String, data: Data)] = []

    func replyCard(
        messageID: String,
        cardData: Data,
        inThread: Bool,
        preferences: FeishuBridgePreferences
    ) async throws -> String {
        if inThread {
            return try await replyCardInThread(rootMessageID: messageID, cardData: cardData, preferences: preferences)
        }
        try attempt(.reply, messageID: messageID)
        let replyID = "om_quote_\(quotedReplies.count + 1)"
        quotedReplies.append((replyID, messageID, cardData))
        return replyID
    }

    func patchCard(
        messageID: String,
        cardData: Data,
        preferences: FeishuBridgePreferences
    ) async throws {
        try attempt(.patch, messageID: messageID)
        patchedCards.append((messageID, cardData))
    }

    func deleteMessage(
        messageID: String,
        preferences: FeishuBridgePreferences
    ) async -> Bool {
        guard allowDeleteMessage else { return false }
        deletedMessageIDs.append(messageID)
        repliedCards.removeAll { $0.id == messageID }
        return true
    }

    var addedReactions: [(messageID: String, emojiType: String, reactionID: String)] = []
    var removedReactions: [(messageID: String, reactionID: String)] = []

    func addReaction(messageID: String, emojiType: String, preferences: FeishuBridgePreferences) async -> String? {
        let reactionID = "rx_\(addedReactions.count + 1)"
        addedReactions.append((messageID, emojiType, reactionID))
        return reactionID
    }

    func removeReaction(messageID: String, reactionID: String, preferences: FeishuBridgePreferences) async -> Bool {
        removedReactions.append((messageID, reactionID))
        return true
    }

    func replyText(
        rootMessageID: String,
        text: String,
        inThread: Bool,
        preferences: FeishuBridgePreferences
    ) async throws -> String {
        repliedTexts.append((rootMessageID, text))
        return "om_text_1"
    }

    func listChats(preferences: FeishuBridgePreferences, limit: Int) async throws -> [FeishuDiscoveredChat] {
        discoveredChatsToReturn
    }

    var createdGroups: [(name: String, ownerOpenID: String)] = []

    func createGroupChat(name: String, ownerOpenID: String, preferences: FeishuBridgePreferences) async throws -> FeishuDiscoveredChat {
        createdGroups.append((name, ownerOpenID))
        return FeishuDiscoveredChat(id: "oc_created_\(createdGroups.count)", name: name)
    }

    func fetchIdentity(preferences: FeishuBridgePreferences) async -> FeishuBotIdentity {
        identityToReturn
    }

    func downloadMessageImage(
        messageID: String,
        imageKey: String,
        preferences: FeishuBridgePreferences
    ) async throws -> FeishuDownloadedImage {
        downloadedImageRequests.append((messageID, imageKey))
        if let imageDownloadHandler {
            return try await imageDownloadHandler(messageID, imageKey)
        }
        throw FeishuImageDownloadError.unsupported
    }

    func fetchMessageSnapshot(messageID: String, preferences: FeishuBridgePreferences) async -> FeishuQuotedMessageSnapshot? {
        fetchedSnapshotIDs.append(messageID)
        return snapshotsByMessageID[messageID]
    }

    func probeGroupAllMessageScope(chatID: String, preferences: FeishuBridgePreferences) async -> Bool? {
        groupAllMessageScopeToReturn
    }

    // The account service asks for scopes from more than one task. Two calls that both saw a queued
    // result and both removed it crashed the test run on the CI runner, so the queue is locked.
    private let scopeLock = NSLock()
    func fetchAppScopes(preferences: FeishuBridgePreferences) async -> FeishuAppScopesFetchResult {
        scopeLock.withLock {
            fetchAppScopesCallCount += 1
            if !appScopesFetchResults.isEmpty {
                return appScopesFetchResults.removeFirst()
            }
            return defaultAppScopesFetchResult
        }
    }

    func ensureWebSocketAppConfig(preferences: FeishuBridgePreferences) async -> Bool {
        scopeLock.withLock {
            ensureWebSocketConfigCallCount += 1
            return ensureWebSocketConfigResult
        }
    }
}

final class MockRegistrationHTTPClient: FeishuRegistrationHTTPClient, @unchecked Sendable {
    var requests: [(url: URL, params: [String: String])] = []
    var pollResponses: [[String: Any]] = []
    private let lock = NSLock()

    func postForm(url: URL, parameters: [(String, String)]) async throws -> (statusCode: Int, data: Data) {
        let dict = Dictionary(parameters, uniquingKeysWith: { _, last in last })
        lock.withLock { requests.append((url, dict)) }
        let action = dict["action"] ?? ""
        switch action {
        case "init":
            let data = try JSONSerialization.data(withJSONObject: ["supported_auth_methods": ["client_secret"]])
            return (200, data)
        case "begin":
            let data = try JSONSerialization.data(withJSONObject: [
                "device_code": "dc_fugue_001",
                "verification_uri_complete": "https://accounts.feishu.cn/oauth/v1/app/registration?user_code=ABCD",
                "interval": 1,
                "expire_in": 300
            ])
            return (200, data)
        case "poll":
            let nextObj: [String: Any]
            if let queued = lock.withLock({ pollResponses.isEmpty ? nil : pollResponses.removeFirst() }) {
                nextObj = queued
            } else {
                nextObj = [
                    "client_id": "cli_oneclick_888",
                    "client_secret": "sec_oneclick_999",
                    "user_info": [
                        "open_id": "ou_owner_777",
                        "tenant_brand": "feishu"
                    ]
                ]
            }
            let data = try JSONSerialization.data(withJSONObject: nextObj)
            return (200, data)
        default:
            return (400, Data())
        }
    }
}

final class FeishuBridgeTests: XCTestCase {
    var suiteName: String!
    var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = TestDefaults.name("fugue-feishu-tests-" + UUID().uuidString)
        defaults = TestDefaults.suite(suiteName)
    }

    override func tearDown() {
        if let suiteName {
            UserDefaults.standard.removeTestSuite(named: suiteName)
        }
        Localization.shared.set(.english)
        super.tearDown()
    }

    /// The settings fugue-server's Web Shell page takes as its desktop preferences
    /// (`webshell.set_appearance`'s `defaults`), read from the active window's model.
    @MainActor
    func testWebShellPreferenceDefaultsCarryTheDesktopsSettings() throws {
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        model.colorScheme = .dark
        model.paneStyle = .compact
        model.tabStyle = .left
        model.fontSize = 15
        var behavior = model.terminalBehavior
        behavior.cursor.style = .bar
        behavior.cursor.blinkSpeed = .off
        model.terminalBehavior = behavior
        var padding = model.terminalPadding
        padding.horizontal = 12
        padding.vertical = 8
        model.terminalPadding = padding
        var typography = model.typography
        typography.lineHeightAdjustment = 10
        model.typography = typography
        model.language = .simplifiedChinese
        var notifications = model.notifications
        notifications[.done].dockBadge = false
        model.notifications = notifications

        let prefs = FeishuBridgeCoordinator.webShellPreferenceDefaults(model: model)
        XCTAssertEqual(prefs["colorScheme"] as? String, "dark")
        XCTAssertEqual(prefs["paneStyle"] as? String, "compact")
        XCTAssertEqual(prefs["tabStyle"] as? String, "left")
        XCTAssertEqual(prefs["paneHeaders"] as? Bool, model.showsPaneHeaders)
        XCTAssertEqual(prefs["fontSize"] as? Double, 15)
        XCTAssertEqual(prefs["cursorStyle"] as? String, "bar")
        XCTAssertEqual(prefs["cursorBlink"] as? String, "off")
        XCTAssertEqual(prefs["blinkMs"] as? Int, 500)
        XCTAssertEqual(prefs["paddingX"] as? Double, 12)
        XCTAssertEqual(prefs["paddingY"] as? Double, 8)
        XCTAssertEqual(prefs["lineHeight"] as? Double, 10)
        XCTAssertEqual(prefs["charSpacing"] as? Double, 0)
        XCTAssertEqual(prefs["charSpacingUnit"] as? String, "px")
        XCTAssertEqual(prefs["language"] as? String, "zh-Hans")
        XCTAssertEqual(prefs["animation"] as? String, model.animationStyle.rawValue)
        XCTAssertEqual(prefs["lightTheme"] as? String, model.themeSelection.light)
        XCTAssertEqual(prefs["darkTheme"] as? String, model.themeSelection.dark)
        XCTAssertEqual(prefs["fontFamily"] as? String, "Menlo")
        XCTAssertEqual(prefs["activityInTabs"] as? Bool, true)
        XCTAssertEqual(prefs["status.done.badge"] as? Bool, false)
        XCTAssertEqual(prefs["status.done.tabs"] as? Bool, true)
        XCTAssertEqual(prefs["status.working.notifications"] as? Bool, false, "the app's default for Working")
        // Four states, each with five switches and its sound.
        XCTAssertEqual(prefs.keys.filter { $0.hasPrefix("status.") }.count, 24)
        XCTAssertEqual(prefs["status.working.sound"] as? Bool, false, "the app's default for Working")
        XCTAssertEqual(prefs["status.blocked.soundChoice"] as? String, "attention")
        XCTAssertEqual(prefs["playSounds"] as? Bool, true)
        XCTAssertEqual(prefs["relayTarget"] as? String, model.agentRelayPreferences.defaultTarget.rawValue)
        XCTAssertEqual(prefs["relayRole"] as? String, model.agentRelayPreferences.defaultRole.rawValue)
        var relay = model.agentRelayPreferences
        relay.defaultTarget = .claude
        relay.defaultRole = .reviewAndTest
        model.agentRelayPreferences = relay
        let relayed = FeishuBridgeCoordinator.webShellPreferenceDefaults(model: model)
        XCTAssertEqual(relayed["relayTarget"] as? String, "claude", "the relay page's default target is the app's")
        XCTAssertEqual(relayed["relayRole"] as? String, "reviewAndTest")
        XCTAssertNil(prefs["confirmPaste"], "not a desktop setting the page takes")
        // The palette's look and behaviour rows: the app's defaults, then a change of each kind.
        XCTAssertEqual(prefs["interfaceStyle"] as? String, model.interfaceAppearance.style.rawValue)
        XCTAssertEqual(prefs["tint"] as? Bool, model.interfaceAppearance.tintWithTheme)
        XCTAssertEqual(prefs["autobalance"] as? Bool, model.autobalanceSplits)
        XCTAssertEqual(prefs["textContrast"] as? Bool, model.effectiveTextContrast)
        XCTAssertEqual(prefs["inactiveFade"] as? String, model.inactivePaneFade.rawValue)
        XCTAssertEqual(prefs["fadeInactiveWindows"] as? Bool, model.fadeInactiveWindows)
        XCTAssertEqual(prefs["tabButton.commandPalette"] as? Bool, model.isTabButtonVisible(.commandPalette))
        XCTAssertEqual(prefs["paneButton.closePane"] as? Bool, model.isPaneButtonVisible(.closePane))
        var selection = TerminalSelectionPreferences()
        selection.copyOnSelection = true
        selection.background = .cellForeground
        var lookTypography = TerminalTypography()
        lookTypography.ligatures = false
        lookTypography.boldItalic = .boldOnly
        var input = TerminalInputPreferences()
        input.optionKey = .leftSendsAlt
        input.smoothScrolling = true
        var paneBehavior = PaneBehaviorPreferences()
        paneBehavior.focusFollowsMouse = true
        paneBehavior.highlightActivePane = true
        paneBehavior.highlightColor = .custom
        paneBehavior.customHighlightHex = "#FF8800"
        var icons = TabIconPreferences()
        icons.maximumIcons = 0
        icons.colorMode = .activeTabs
        var glass = WorkspaceInterfaceAppearance()
        glass.style = .glass
        glass.tintWithTheme = false
        var forced = TerminalCursorPreferences()
        forced.forceStyle = true
        var quietNotifications = NotificationPreferences()
        quietNotifications.includeIdleProcesses = false
        quietNotifications.terminalNotifications = false
        let look = FeishuBridgeCoordinator.webShellLookPreferences(
            interface: glass, selection: selection, typography: lookTypography, cursor: forced, input: input,
            paneBehavior: paneBehavior, accentHex: "#007AFF", autobalanceSplits: false, textContrast: false, tabIcons: icons,
            sidebarTextPointSize: 14, inactivePaneFade: .content, fadeInactiveWindows: false,
            hiddenTabButtons: [.newTab], hiddenPaneButtons: [.floatPane, .zoomPane], preferGeneratedTitles: false, notifications: quietNotifications)
        let expected: [String: Any] = [
            "interfaceStyle": "glass", "tint": false, "selectionFg": "theme", "selectionBg": "cellForeground", "copyOnSelect": true,
            "ligatures": false, "boldItalic": "boldOnly", "forceCursor": true, "optionKey": "leftSendsAlt", "smoothScrolling": true,
            "autobalance": false, "focusFollowsMouse": true, "activeBorder": true, "activeBorderColor": "custom",
            "activeBorderHex": "#FF8800", "activeBorderOpacity": 0.85, "activeBorderAnimation": "fade", "textContrast": false,
            "tabIconCount": 0, "tabIconColor": "activeTabs", "sidebarTextSize": 14, "inactiveFade": "content",
            "fadeInactiveWindows": false, "tabButton.activity": true, "tabButton.commandPalette": true, "tabButton.newTab": false,
            "paneButton.splitRight": true, "paneButton.splitDown": true, "paneButton.floatPane": false, "paneButton.zoomPane": false,
            "paneButton.minimizeFloating": true, "paneButton.closePane": true, "preferGeneratedTitles": false,
            "includeIdleProcesses": false, "showProcessesInActivity": true, "terminalNotifications": false,
        ]
        XCTAssertEqual(NSDictionary(dictionary: look), NSDictionary(dictionary: expected))
        paneBehavior.highlightColor = .accent
        let accent = FeishuBridgeCoordinator.webShellLookPreferences(
            interface: glass, selection: selection, typography: lookTypography, cursor: forced, input: input,
            paneBehavior: paneBehavior, accentHex: "#007AFF", autobalanceSplits: false, textContrast: false, tabIcons: icons,
            sidebarTextPointSize: nil, inactivePaneFade: .content, fadeInactiveWindows: false, hiddenTabButtons: [], hiddenPaneButtons: [])
        XCTAssertEqual(accent["activeBorderHex"] as? String, "#007AFF", "the page cannot read the Mac's accent colour")
        XCTAssertEqual(accent["sidebarTextSize"] as? Int, 0, "System")

        // Out of the page's ranges: clamped, never sent as is.
        var wide = TerminalTypography()
        wide.lineHeightAdjustment = 250
        wide.characterSpacingUnit = .percent
        wide.characterSpacing = 180
        var slow = TerminalCursorPreferences()
        slow.blinkSpeed = .custom
        slow.blinkIntervalMilliseconds = 9_000
        let clamped = FeishuBridgeCoordinator.webShellPreferenceDefaults(
            colorScheme: .auto, themeSelection: WorkspaceThemeSelection(), tabStyle: .above, paneStyle: .comfortable,
            showsPaneHeaders: true, fontFamily: "Bad;Font", fontSize: 72, typography: wide,
            padding: TerminalPaddingPreferences(), cursor: slow, animationStyle: .snappy, language: .system,
            notifications: NotificationPreferences())
        XCTAssertEqual(clamped["fontSize"] as? Double, 64)
        XCTAssertEqual(clamped["lineHeight"] as? Double, 200)
        XCTAssertEqual(clamped["charSpacing"] as? Double, 100)
        XCTAssertEqual(clamped["charSpacingUnit"] as? String, "%")
        XCTAssertEqual(clamped["blinkMs"] as? Int, 2000)
        XCTAssertNil(clamped["fontFamily"], "a name the page would refuse is left out")

        // The push: the theme, the catalog and the defaults; a change of any setting changes what
        // is compared, so it is sent again.
        let params = FeishuBridgeCoordinator.webShellAppearanceParams(themeID: model.themeID, defaults: prefs)
        XCTAssertEqual((params["defaults"] as? [String: Any])?["paneStyle"] as? String, "compact")
        XCTAssertNotNil(params["themes"] as? [[String: Any]])
        XCTAssertNil(FeishuBridgeCoordinator.webShellAppearanceParams(themeID: nil)["defaults"], "no window: the server keeps its defaults")
        let before = FeishuBridgeCoordinator.webShellAppearanceSignature(themeID: model.themeID, defaults: prefs)
        model.fontSize = 16
        let after = FeishuBridgeCoordinator.webShellAppearanceSignature(
            themeID: model.themeID, defaults: FeishuBridgeCoordinator.webShellPreferenceDefaults(model: model))
        XCTAssertNotEqual(before, after)
        XCTAssertEqual(before, FeishuBridgeCoordinator.webShellAppearanceSignature(themeID: model.themeID, defaults: prefs))
    }

    func testPreferencesPersistenceAndKeychainSecretStorage() throws {
        XCTAssertEqual(FeishuBridgePreferences.load(defaults), .standard)

        var chatPrefs = FeishuBridgePreferences(
            enabled: true,
            appID: "cli_test_app_1",
            appSecret: "secret_xyz_123",
            targetID: "oc_group_999",
            receiveIDType: .chatID,
            domain: .feishu
        )
        XCTAssertEqual(chatPrefs.trimmedAppID, "cli_test_app_1")
        XCTAssertEqual(chatPrefs.trimmedAppSecret, "secret_xyz_123")
        XCTAssertEqual(chatPrefs.trimmedTargetID, "oc_group_999")
        XCTAssertEqual(chatPrefs.effectiveReceiveIDType, .chatID)
        XCTAssertEqual(chatPrefs.domain, .feishu)
        XCTAssertTrue(chatPrefs.isConfigured)

        chatPrefs.targetID = "ou_user_abc"
        XCTAssertEqual(chatPrefs.effectiveReceiveIDType, .openID)

        let larkPrefs = FeishuBridgePreferences(
            enabled: true,
            appID: "cli_section_001",
            appSecret: "sec_section_002",
            targetID: "ou_section_user",
            receiveIDType: .openID,
            domain: .lark
        )
        XCTAssertEqual(larkPrefs.trimmedAppID, "cli_section_001")
        XCTAssertEqual(larkPrefs.trimmedAppSecret, "sec_section_002")
        XCTAssertEqual(larkPrefs.trimmedTargetID, "ou_section_user")
        XCTAssertEqual(larkPrefs.effectiveReceiveIDType, .openID)
        XCTAssertEqual(larkPrefs.domain, .lark)

        larkPrefs.save(defaults, postNotification: false)
        let rawDefaultsData = try XCTUnwrap(defaults.data(forKey: FeishuBridgePreferences.defaultsKey))
        let rawDefaultsJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: rawDefaultsData) as? [String: Any])
        XCTAssertEqual(rawDefaultsJSON["appSecret"] as? String, "", "AppSecret must not remain in plaintext UserDefaults")
        let reloaded = FeishuBridgePreferences.load(defaults)
        XCTAssertEqual(reloaded.trimmedAppSecret, "sec_section_002")
        XCTAssertEqual(reloaded.domain, .lark)
    }

    func testTrackAClaudeAndCodexJSONLExtractorsForAgentRelay() throws {
        let claudeJSONL = """
        {"type":"user","message":{"role":"user","content":"Implement multi-segment terminal streaming"}}
        {"type":"assistant","message":{"role":"assistant","content":[{"type":"thinking","thinking":"Inspecting terminal capture"},{"type":"tool_use","name":"Read","input":{"file_path":"/Users/developer/repos/Fugue/Sources/Fugue/TerminalPane.swift"}},{"type":"tool_use","name":"Bash","input":{"command":"swift test --filter FeishuBridgeTests"}}]}}
        {"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":"ok"}]}}
        {"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"Implemented pure terminal segment streaming."}]}}
        """
        let extracted = try XCTUnwrap(FeishuTranscriptExtractor.parseClaudeJSONL(claudeJSONL))
        XCTAssertEqual(extracted.userPrompt, "Implement multi-segment terminal streaming")
        XCTAssertEqual(extracted.assistantMarkdown, "Implemented pure terminal segment streaming.")
        XCTAssertEqual(extracted.recentTools.count, 2)
        XCTAssertEqual(extracted.recentTools[0], FeishuToolSummary(name: "Read", detail: "TerminalPane.swift"))

        let codexJSONL = """
        {"type":"event_msg","payload":{"type":"user_message","message":"Fix the WebSocket reconnect"}}
        {"type":"response_item","payload":{"type":"function_call","name":"exec_command","arguments":"{\\"cmd\\":\\"git status -sb\\"}"}}
        {"type":"event_msg","payload":{"type":"agent_message","message":"Reconnection backoff is now configured."}}
        """
        let codexExtracted = try XCTUnwrap(FeishuTranscriptExtractor.parseCodexJSONL(codexJSONL))
        XCTAssertEqual(codexExtracted.userPrompt, "Fix the WebSocket reconnect")
        XCTAssertEqual(codexExtracted.assistantMarkdown, "Reconnection backoff is now configured.")
        XCTAssertEqual(codexExtracted.recentTools, [FeishuToolSummary(name: "exec_command", detail: "git status -sb")])
    }

    func testFrameCodecRoundTripAndInboundEventParser() throws {
        let eventJSON: [String: Any] = [
            "header": [
                "event_id": "evt_1001",
                "event_type": "im.message.receive_v1"
            ],
            "event": [
                "sender": [
                    "sender_id": ["open_id": "ou_sender_1"]
                ],
                "message": [
                    "message_id": "om_msg_2",
                    "root_id": "om_root_1",
                    "parent_id": "om_root_1",
                    "chat_id": "oc_chat_1",
                    "chat_type": "group",
                    "message_type": "text",
                    "content": "{\"text\":\"@_user_1 Please run the unit tests\"}"
                ]
            ]
        ]
        let payload = try JSONSerialization.data(withJSONObject: eventJSON)
        let frame = FeishuFrame(
            sequenceID: 42,
            logID: 99,
            service: 101,
            method: 1,
            headers: [
                FeishuFrameHeader(key: "type", value: "event"),
                FeishuFrameHeader(key: "message_id", value: "msg_frag_1"),
                FeishuFrameHeader(key: "sum", value: "2"),
                FeishuFrameHeader(key: "seq", value: "0")
            ],
            payloadEncoding: "utf-8",
            payloadType: "application/json",
            payload: payload,
            logIDNew: "log_abc"
        )
        let encoded = FeishuFrameCodec.encode(frame)
        let decoded = try FeishuFrameCodec.decode(encoded)
        XCTAssertEqual(decoded, frame)

        let assembler = FeishuFragmentAssembler()
        let half = payload.count / 2
        let part0 = payload.prefix(half)
        let part1 = payload.suffix(from: half)
        XCTAssertNil(assembler.ingest(messageID: "m1", sum: 2, seq: 0, payload: Data(part0)))
        let combined = try XCTUnwrap(assembler.ingest(messageID: "m1", sum: 2, seq: 1, payload: Data(part1)))
        XCTAssertEqual(combined, payload)

        let parsed = try XCTUnwrap(FeishuInboundParser.parse(payload: combined))
        guard case .message(let inboundMsg) = parsed else {
            return XCTFail("Expected message event")
        }
        XCTAssertEqual(inboundMsg.eventID, "evt_1001")
        XCTAssertEqual(inboundMsg.rootID, "om_root_1")
        XCTAssertEqual(inboundMsg.text, "Please run the unit tests")
    }

    func testSettingsSearchFindsFeishuBridgeInEnglishAndChinese() {
        defer { Localization.shared.set(.english) }
        for language in [AppLanguage.english, .simplifiedChinese] {
            Localization.shared.set(language)
            let navigation = SettingsNavigation()
            navigation.query = language == .simplifiedChinese ? "飞书" : "feishu"
            XCTAssertTrue(navigation.results.contains { $0.id == "feishu-bridge" })
            XCTAssertTrue(navigation.resultPages.contains(.integrations))

            navigation.query = language == .simplifiedChinese ? "自动同步" : "auto-sync"
            XCTAssertTrue(navigation.results.contains { $0.id == "feishu-dual-track" && $0.page == .integrations })

            navigation.query = language == .simplifiedChinese ? "默认接力搭档" : "default partner"
            XCTAssertFalse(navigation.results.contains { $0.id == "agent-relay" })
        }
    }

    @MainActor
    func testOneClickBotRegistrationFlowAndQRCodeGeneration() async throws {
        let qrImage = FeishuQRCodeGenerator.generateImage(from: "https://accounts.feishu.cn/oauth/v1/app/registration?user_code=ABCD")
        XCTAssertNotNil(qrImage)

        let permData = try XCTUnwrap(FeishuSetupPlan.permissionImportJSON.data(using: .utf8))
        let permObj = try XCTUnwrap(JSONSerialization.jsonObject(with: permData) as? [String: Any])
        let scopes = try XCTUnwrap((permObj["scopes"] as? [String: Any])?["tenant"] as? [String])
        XCTAssertTrue(scopes.contains("im:message"))
        XCTAssertTrue(scopes.contains("im:chat:read"))

        let mockMessaging = MockFeishuMessaging()
        let mockRegHTTP = MockRegistrationHTTPClient()
        mockRegHTTP.pollResponses = [
            [
                "error": "authorization_pending",
                "user_info": ["tenant_brand": "lark"]
            ],
            [
                "client_id": "cli_oneclick_888",
                "client_secret": "sec_oneclick_999",
                "user_info": [
                    "open_id": "ou_owner_777",
                    "tenant_brand": "lark"
                ]
            ]
        ]

        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: mockMessaging,
            registrationHTTPClient: mockRegHTTP,
            modelsProvider: { [] }
        )

        coordinator.startOneClickBotRegistration(preferredDomain: .feishu)

        let deadline = Date().addingTimeInterval(4.0)
        while Date() < deadline {
            if case .succeeded = coordinator.registrationState { break }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }

        XCTAssertEqual(
            coordinator.registrationState,
            .succeeded(appID: "cli_oneclick_888", openID: "ou_owner_777", tenantBrand: "lark")
        )
        XCTAssertTrue(coordinator.preferences.enabled)
        XCTAssertEqual(coordinator.preferences.trimmedAppID, "cli_oneclick_888")
        XCTAssertEqual(coordinator.preferences.trimmedAppSecret, "sec_oneclick_999")
        XCTAssertEqual(coordinator.preferences.trimmedTargetID, "ou_owner_777")
        XCTAssertEqual(coordinator.preferences.effectiveReceiveIDType, .openID)
        XCTAssertEqual(coordinator.preferences.domain, .lark)
    }

    @MainActor
    func testCodexRolloutSummaryFollowsAppendsAndInboundSecurityScope() async throws {
        let tempHome = FileManager.default.temporaryDirectory.appendingPathComponent("fugue-home-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempHome) }

        let sessionsDir = tempHome.appendingPathComponent(".codex/sessions/2026/11/11", isDirectory: true)
        try FileManager.default.createDirectory(at: sessionsDir, withIntermediateDirectories: true)
        let rolloutURL = sessionsDir.appendingPathComponent("rollout-2026-11-11-001.jsonl")
        let initialRollout = """
        {"type":"session_meta","payload":{"id":"s1","cwd":"/Users/test/repo-app-v2"}}
        {"type":"event_msg","payload":{"type":"user_message","message":"Initial V2 task"}}
        {"type":"event_msg","payload":{"type":"agent_message","message":"Initial V2 answer"}}

        """
        try initialRollout.write(to: rolloutURL, atomically: true, encoding: .utf8)

        // The adapter reads the rollout of the pane's own thread; appends are picked up incrementally.
        let reader = AgentTranscriptTailReader()
        let location = AgentSessionLocation(agent: .codex, sessionID: "s1", url: rolloutURL)
        let firstExtract = try XCTUnwrap(reader.read(location)?.summary)
        XCTAssertEqual(firstExtract.assistantMarkdown, "Initial V2 answer")

        let handle = try FileHandle(forWritingTo: rolloutURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{\"type\":\"event_msg\",\"payload\":{\"type\":\"agent_message\",\"message\":\"Updated V2 answer\"}}\n".utf8))
        try handle.close()
        let secondExtract = try XCTUnwrap(reader.read(location)?.summary)
        XCTAssertEqual(secondExtract.assistantMarkdown, "Initial V2 answer\n\nUpdated V2 answer")

        // Bot/app sender events must be ignored by FeishuInboundParser to prevent self-trigger loops
        let botEventJSON: [String: Any] = [
            "header": ["event_id": "evt_bot_1", "event_type": "im.message.receive_v1"],
            "event": [
                "sender": ["sender_type": "app", "sender_id": ["open_id": "ou_bot_self"]],
                "message": [
                    "message_id": "om_bot_msg",
                    "chat_id": "oc_group_1",
                    "chat_type": "group",
                    "message_type": "text",
                    "content": "{\"text\":\"hello\"}"
                ]
            ]
        ]
        let botPayload = try JSONSerialization.data(withJSONObject: botEventJSON)
        XCTAssertNil(FeishuInboundParser.parse(payload: botPayload))

        // Unauthorized chats must never deliver prompts to any pane
        let mockMessaging = MockFeishuMessaging()
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        let pane = try XCTUnwrap(model.newTab(
            cwd: "/tmp",
            command: .testAgent()
        ))
        pane.title = "claude"
        try await waitForProcess(in: pane)

        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: mockMessaging,
            modelsProvider: { [model] }
        )
        var delivered: [(UUID, String)] = []
        coordinator.textDeliveryObserver = { id, text, _ in delivered.append((id, text)) }
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_sec",
            appSecret: "sec_val",
            targetID: "oc_authorized_chat",
            receiveIDType: .chatID,
            domain: .feishu
        ))
        _ = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: true)

        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_unauth_1",
            messageID: "om_unauth_1",
            rootID: nil,
            parentID: nil,
            chatID: "oc_rogue_chat",
            chatType: "group",
            senderOpenID: "ou_rogue",
            text: "rm -rf /"
        )))
        XCTAssertTrue(delivered.isEmpty, "Unauthorized chat must not deliver prompts")
    }

    @MainActor
    func testZeroConfigAutoPairingIdentityAndDisconnect() async throws {
        let mockMessaging = MockFeishuMessaging()
        mockMessaging.identityToReturn = FeishuBotIdentity(
            botName: "Fugue 助手",
            avatarURL: nil,
            chatName: "研发协作群",
            chatMode: "group"
        )

        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: mockMessaging,
            modelsProvider: { [] }
        )

        var connectedCallbackCalled = false
        coordinator.connectManualBot(
            domain: .feishu,
            appID: "cli_manual_01",
            appSecret: "sec_manual_01"
        ) {
            connectedCallbackCalled = true
        }
        try await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertTrue(connectedCallbackCalled)
        XCTAssertTrue(coordinator.preferences.enabled)
        XCTAssertTrue(coordinator.preferences.trimmedTargetID.isEmpty)
        XCTAssertEqual(coordinator.botDisplayName, "Fugue 助手")
        XCTAssertEqual(coordinator.humanTargetDescription, L("Send any message to the bot in Feishu to pair automatically"))

        // First message in Feishu DM pairs `open_id` once the Mac's user allows it, and posts the
        // read-only connection ready card
        var pairingRequests: [FeishuOwnerPairingRequest] = []
        coordinator.ownerPairingConfirmation = { request in
            pairingRequests.append(request)
            return true
        }
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_first_dm_pair",
            messageID: "om_first_dm_1",
            rootID: nil,
            parentID: nil,
            chatID: "oc_p2p_chat_9",
            chatType: "p2p",
            senderOpenID: "ou_human_owner_9",
            text: "你好"
        )))
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(pairingRequests, [
            FeishuOwnerPairingRequest(openID: "ou_human_owner_9", isDirectMessage: true, chatID: "", messagePreview: "你好")
        ])
        XCTAssertEqual(coordinator.preferences.trimmedTargetID, "ou_human_owner_9")
        XCTAssertEqual(coordinator.preferences.effectiveReceiveIDType, .openID)
        XCTAssertEqual(coordinator.humanTargetDescription, L("Direct Message"))
        XCTAssertEqual(mockMessaging.postedCards.count, 1)

        coordinator.disconnectBot()
        XCTAssertFalse(coordinator.preferences.hasCredentials)
        XCTAssertFalse(coordinator.preferences.enabled)
        XCTAssertNil(coordinator.botDisplayName)
    }

    @MainActor
    func testConnectManualBotDefaultsToDMWhenSingleGroupExistsAndAllowsEditingChatID() async throws {
        let mockMessaging = MockFeishuMessaging()
        mockMessaging.discoveredChatsToReturn = [
            FeishuDiscoveredChat(id: "oc_only_group_1", name: "测试联调群")
        ]
        mockMessaging.identityToReturn = FeishuBotIdentity(
            botName: "Fugue 已有机器人",
            avatarURL: nil,
            chatName: "测试联调群",
            chatMode: "group"
        )

        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: mockMessaging,
            modelsProvider: { [] }
        )
        defer { coordinator.stop() }

        coordinator.connectManualBot(
            domain: .feishu,
            appID: "cli_existing_01",
            appSecret: "sec_existing_01"
        )
        try await Task.sleep(nanoseconds: 100_000_000)

        // Must NOT auto-hijack the single group chat; stays unpaired in DM mode while keeping discoveredChats.
        XCTAssertTrue(coordinator.preferences.trimmedTargetID.isEmpty)
        XCTAssertEqual(coordinator.preferences.effectiveReceiveIDType, .openID)
        XCTAssertEqual(coordinator.discoveredChats.map(\.id), ["oc_only_group_1"])
        XCTAssertTrue(mockMessaging.postedCards.isEmpty, "Must not send welcome card into an unrequested group chat")

        // Stray group message while unpaired must NOT hijack target into the group, nor ask to.
        var pairingRequests: [String] = []
        coordinator.ownerPairingConfirmation = { request in
            pairingRequests.append(request.openID)
            return true
        }
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_stray_group",
            messageID: "om_stray_group",
            rootID: nil,
            parentID: nil,
            chatID: "oc_only_group_1",
            chatType: "group",
            senderOpenID: "ou_someone_in_group",
            text: "群里随便聊一句"
        )))
        XCTAssertTrue(coordinator.preferences.trimmedTargetID.isEmpty)
        XCTAssertTrue(pairingRequests.isEmpty)

        // First DM pairs owner's Direct Message once confirmed on the Mac.
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_owner_dm",
            messageID: "om_owner_dm",
            rootID: nil,
            parentID: nil,
            chatID: "oc_p2p_owner",
            chatType: "p2p",
            senderOpenID: "ou_owner_real",
            text: "hi"
        )))
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(coordinator.preferences.trimmedTargetID, "ou_owner_real")
        XCTAssertEqual(coordinator.preferences.effectiveReceiveIDType, .openID)
        XCTAssertEqual(coordinator.preferences.trimmedOwnerOpenID, "ou_owner_real")

        // User can explicitly override chat_id to a group while preserving ownerOpenID.
        XCTAssertNil(coordinator.updateTargetID("oc_only_group_1"))
        XCTAssertEqual(coordinator.preferences.trimmedTargetID, "oc_only_group_1")
        XCTAssertEqual(coordinator.preferences.effectiveReceiveIDType, .chatID)
        XCTAssertEqual(coordinator.preferences.trimmedOwnerOpenID, "ou_owner_real")

        // Invalid chat_id is rejected without mutating preferences.
        XCTAssertNotNil(coordinator.updateTargetID("not-a-chat-id"))
        XCTAssertEqual(coordinator.preferences.trimmedTargetID, "oc_only_group_1")

        // Switching back to DM restores ownerOpenID immediately.
        coordinator.switchTargetToDirectMessage()
        XCTAssertEqual(coordinator.preferences.trimmedTargetID, "ou_owner_real")
        XCTAssertEqual(coordinator.preferences.effectiveReceiveIDType, .openID)
    }

    @MainActor
    func testAgentOnlyFilteringIgnoresNonAgentShellAndUtilityPanes() async throws {
        let mockMessaging = MockFeishuMessaging()
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }

        let idleCmd = TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"])

        // 1. Plain zsh shell — even inside a repo path containing `/claude`!
        model.newTab(cwd: "/tmp/claude", command: idleCmd)
        let zshPane = try XCTUnwrap(model.focusedPane)
        zshPane.title = "zsh ~/repos/claude"

        // 2. Non-agent build tool emitting OSC status (`make`)
        model.newTab(cwd: "/tmp", command: idleCmd)
        let makePane = try XCTUnwrap(model.focusedPane)
        makePane.title = "make ~/repos/Fugue"
        makePane.statuses["build"] = ProgramStatus(
            id: "build",
            state: 1,
            kind: 1,
            progress: 40,
            app: "make",
            message: "Compiling target",
            title: "make",
            since: Date()
        )

        // 3. Editor pane (`vim`)
        model.newTab(cwd: "/tmp", command: idleCmd)
        let vimPane = try XCTUnwrap(model.focusedPane)
        vimPane.title = "vim Sources/Claude.swift"

        // 4. Coding Agent panes (`claude` and `codex`)
        model.newTab(cwd: "/tmp", command: .testAgent())
        let claudePane = try XCTUnwrap(model.focusedPane)
        claudePane.title = "Claude Code"
        try await waitForProcess(in: claudePane)

        model.newTab(cwd: "/tmp", command: .testAgent("codex"))
        let codexPane = try XCTUnwrap(model.focusedPane)
        codexPane.title = "codex"
        try await waitForProcess(in: codexPane)

        XCTAssertFalse(FeishuBridgeCoordinator.isAgentCandidatePane(zshPane))
        XCTAssertFalse(FeishuBridgeCoordinator.isAgentCandidatePane(makePane))
        XCTAssertFalse(FeishuBridgeCoordinator.isAgentCandidatePane(vimPane))
        XCTAssertTrue(FeishuBridgeCoordinator.isAgentCandidatePane(claudePane))
        XCTAssertTrue(FeishuBridgeCoordinator.isAgentCandidatePane(codexPane))

        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: mockMessaging,
            modelsProvider: { [model] }
        )
        coordinator.terminalCaptureProvider = { pane in
            if pane.id == claudePane.id { return "⏺ Ready in Claude Code" }
            if pane.id == codexPane.id { return "• Ready in Codex" }
            return "$ ls -la"
        }
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_test",
            appSecret: "sec_test",
            targetID: "oc_chat_1",
            receiveIDType: .chatID,
            domain: .feishu,
            autoBindAgentPanes: true
        ))

        // Attempt manual sync on non-agent shell pane -> rejected without posting any card
        coordinator.syncSpecificPane(zshPane, in: model)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(mockMessaging.postedCards.isEmpty)
        XCTAssertEqual(coordinator.statusBanner?.isError, true)

        // Streaming loop binds ONLY the 2 agent panes (`claudePane` and `codexPane`)
        await coordinator.tickStreamingLoop()
        XCTAssertEqual(coordinator.boundTopics.count, 2)
        XCTAssertNotNil(coordinator.boundTopics[claudePane.id])
        XCTAssertNotNil(coordinator.boundTopics[codexPane.id])
        XCTAssertNil(coordinator.boundTopics[zshPane.id])
        XCTAssertNil(coordinator.boundTopics[makePane.id])
        XCTAssertNil(coordinator.boundTopics[vimPane.id])
        XCTAssertEqual(mockMessaging.postedCards.count, 2, "2 topic root cards for the 2 agent panes")
        XCTAssertEqual(mockMessaging.repliedCards.count, 2, "1 initial segment thread reply per agent topic")
    }

    func testTerminalOutputSegmenterStripsIdleChromeSplitsLogicalSegmentsAndPaginates() throws {
        let rawCapture = """
        Claude Code v2.1.0 ~/repos/Fugue

        > Analyze FocusTests.swift

        ⏺ Let me inspect FocusTests.swift and WorkspaceWindow.swift first.

        ⏺ Read(Tests/FugueTests/FocusTests.swift)
          ⎿  Read 85 lines
        ⏺ Grep(makeFirstResponder)
          ⎿  Found 4 matches across 2 files

        ⏺ Here is the root cause:
          ```swift
          // Inside fenced code block:
          // ⏺ Bash(echo should not split inside code fence)
          window.makeFirstResponder(surfaceView)
          ```

        ────────────────────────────────────────
        >
        ────────────────────────────────────────
          ? for shortcuts
        """

        let cleaned = FeishuTerminalOutputSegmenter.cleanTerminalLines(from: rawCapture)
        let joinedCleaned = cleaned.joined(separator: "\n")
        XCTAssertFalse(joinedCleaned.contains("? for shortcuts"), "Idle footer shortcut bar must be stripped")
        XCTAssertFalse(joinedCleaned.hasSuffix(">"), "Empty bottom TUI input box must be stripped")

        let segments = FeishuTerminalOutputSegmenter.segment(lines: cleaned)
        XCTAssertEqual(segments.count, 1, "One turn under the card limit must stay on ONE card with chronological content intact")
        XCTAssertTrue(segments[0].contains("Analyze FocusTests.swift"))
        XCTAssertTrue(segments[0].contains("⏺ Let me inspect FocusTests.swift"))
        XCTAssertTrue(segments[0].contains("⏺ Read(Tests/FugueTests/FocusTests.swift)"))
        XCTAssertTrue(segments[0].contains("⏺ Grep(makeFirstResponder)"))
        XCTAssertTrue(segments[0].contains("⏺ Here is the root cause:"))
        XCTAssertTrue(segments[0].contains("window.makeFirstResponder(surfaceView)"))

        let turnElements = FeishuStreamingCardBuilder.makeDirectTerminalBodyElements(segments[0])
        XCTAssertEqual(turnElements.map { $0["tag"] as? String }, ["markdown", "collapsible_panel", "markdown"])
        XCTAssertEqual(turnElements[1]["expanded"] as? Bool, false)

        // Interactive confirmation prompts at the bottom MUST be preserved (never stripped as idle chrome)
        let confirmCapture = """
        ⏺ Edit(Sources/Fugue/WorkspaceWindow.swift)
          Do you want to make this edit to WorkspaceWindow.swift?
          ❯ 1. Yes
            2. No (esc)
        """
        let confirmCleaned = FeishuTerminalOutputSegmenter.cleanTerminalLines(from: confirmCapture)
        XCTAssertTrue(confirmCleaned.joined(separator: "\n").contains("❯ 1. Yes"))

        // Deterministic pagination: page 1 stays byte-for-byte identical while page 2 grows!
        let paragraphChunk = (1...25).map { "Line \($0): Detailed terminal log output with diagnostics." }.joined(separator: "\n")
        let mediumText = paragraphChunk
        let longerText = paragraphChunk + "\n\n" + (26...45).map { "Line \($0): Additional streaming continuation." }.joined(separator: "\n")
        let pagesBefore = FeishuTerminalOutputSegmenter.paginateDeterministically(mediumText, maxCharacters: 600)
        let pagesAfter = FeishuTerminalOutputSegmenter.paginateDeterministically(longerText, maxCharacters: 600)
        XCTAssertGreaterThanOrEqual(pagesBefore.count, 2)
        XCTAssertGreaterThan(pagesAfter.count, pagesBefore.count)
        XCTAssertEqual(pagesBefore[0], pagesAfter[0], "Completed pagination pages must remain immutable as tail grows")

        // Alternate screen scroll-up stitching in FeishuTerminalStreamBuffer
        var streamBuffer = FeishuTerminalStreamBuffer()
        let screen0 = (1...10).map { "Row \($0)" }
        streamBuffer.resetForNewTurn(currentCleanLines: screen0, freshCardID: "om_c1")
        XCTAssertTrue(streamBuffer.ingest(cleanLines: screen0).isEmpty)

        // Screen scrolls up by 3 lines (`Row 4 ... Row 13`)
        let screen1 = (4...13).map { "Row \($0)" }
        let delta1 = streamBuffer.ingest(cleanLines: screen1)
        XCTAssertEqual(delta1, ["Row 11", "Row 12", "Row 13"])

        // When earlier historical lines mutate/evict (breaking longestCommonPrefix at index 0),
        // suffix-anchor recovery must keep old replies out of the active turn's delta.
        var anchoredBuffer = FeishuTerminalStreamBuffer()
        let oldTurnHistory = [
            "› 构建先",
            "已启动 sh scripts/build.sh 进行 Release 构建，等待完成。",
            "已完成 Release 构建（sh scripts/build.sh，耗时 123.25s，退出码 0），生成并签名：",
            "• dist/Fugue.app",
            "或者你也可以直接运行 dist/Fugue.app 验证效果。",
            "⠋ Thinking..."
        ]
        anchoredBuffer.resetForNewTurn(currentCleanLines: oldTurnHistory, freshCardID: "om_c2")
        let nextTickAfterMutation = [
            "已启动 sh scripts/build.sh 进行 Release 构建，等待完成。",
            "已完成 Release 构建（sh scripts/build.sh，耗时 123.25s，退出码 0），生成并签名：",
            "• dist/Fugue.app",
            "或者你也可以直接运行 dist/Fugue.app 验证效果。",
            "新的提问响应第一行"
        ]
        let recoveredDelta = anchoredBuffer.ingest(cleanLines: nextTickAfterMutation)
        XCTAssertEqual(recoveredDelta, ["新的提问响应第一行"])
    }

    @MainActor
    func testLiveMultiSegmentStreamingPostsSequentialRepliesInSameTopic() async throws {
        let mockMessaging = MockFeishuMessaging()
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        model.newTab(
            cwd: "/tmp",
            command: .testAgent()
        )
        let pane = try XCTUnwrap(model.focusedPane)
        pane.title = "Claude Code"
        try await waitForProcess(in: pane)

        var currentScreen = """
        > Explain FeishuBridgeCoordinator
        ⏺ Let me read FeishuBridgeCoordinator.swift
        """

        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: mockMessaging,
            modelsProvider: { [model] }
        )
        coordinator.terminalCaptureProvider = { _ in currentScreen }
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_test",
            appSecret: "sec_test",
            targetID: "oc_chat_1",
            receiveIDType: .chatID,
            domain: .feishu
        ))

        // Tick 1: Creates Topic Root (`om_root_1`) + Segment 1 thread reply (`om_seg_1`)
        let rawInitial = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: true)
        let initialBinding = try XCTUnwrap(rawInitial)
        XCTAssertEqual(initialBinding.rootMessageID, "om_root_1")
        XCTAssertEqual(initialBinding.streamingMessageID, "om_seg_1")
        XCTAssertEqual(mockMessaging.postedCards.count, 1)
        XCTAssertEqual(mockMessaging.repliedCards.count, 1)
        XCTAssertEqual(mockMessaging.repliedCards[0].rootID, "om_root_1")

        // Tick 2: Segment 1 narrative grows -> PATCHes `om_seg_1` in place without creating a new card
        currentScreen += " and check how topics are bound."
        _ = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: true)
        XCTAssertEqual(mockMessaging.repliedCards.count, 1)
        XCTAssertEqual(mockMessaging.patchedCards.last?.messageID, "om_seg_1")

        // Tick 3: Tool batch starts (`⏺ Read(...)` + `⏺ Grep(...)`) -> stays in `om_seg_1` (patched in place with collapsed panel)!
        currentScreen += """

        ⏺ Read(Sources/Fugue/FeishuBridgeCoordinator.swift)
          ⎿  Read 120 lines
        ⏺ Grep(replyCardInThread)
          ⎿  Found 3 matches
        """
        let rawAfterTools = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: true)
        let afterToolsBinding = try XCTUnwrap(rawAfterTools)
        XCTAssertEqual(mockMessaging.repliedCards.count, 1)
        XCTAssertEqual(afterToolsBinding.streamingMessageID, "om_seg_1")
        let afterToolsCardStr = String(decoding: try XCTUnwrap(mockMessaging.patchedCards.last { $0.messageID == "om_seg_1" }?.data), as: UTF8.self)
        XCTAssertTrue(afterToolsCardStr.contains("\"collapsible_panel\""))
        XCTAssertTrue(afterToolsCardStr.contains("Read(Sources/Fugue/FeishuBridgeCoordinator.swift)"))

        // Tick 4: Closing narrative in the same turn ALSO patches `om_seg_1` in place in chronological order!
        currentScreen += """

        ⏺ Summary: Each agent pane owns one topic and keeps one turn inside a single card while under the limit.
        """
        let rawAfterAnswer = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: true)
        let afterAnswerBinding = try XCTUnwrap(rawAfterAnswer)
        XCTAssertEqual(mockMessaging.repliedCards.count, 1)
        XCTAssertEqual(afterAnswerBinding.streamingMessageID, "om_seg_1")
        let afterAnswerCardObj = try XCTUnwrap(
            JSONSerialization.jsonObject(
                with: try XCTUnwrap(mockMessaging.patchedCards.last { $0.messageID == "om_seg_1" }?.data)
            ) as? [String: Any]
        )
        let afterAnswerElements = try XCTUnwrap((afterAnswerCardObj["body"] as? [String: Any])?["elements"] as? [[String: Any]])
        // Index 0 is the Card 2.0 shell subtitle/header row; index 1... are our chronological body elements.
        XCTAssertEqual(afterAnswerElements.map { $0["tag"] as? String }, ["markdown", "markdown", "collapsible_panel", "markdown"])
        XCTAssertTrue((afterAnswerElements[3]["content"] as? String)?.contains("Each agent pane owns one topic") == true)

        // Tick 5: Adding >defaultMaxSegmentCharacters (8,000+) approaches card limit -> seals `om_seg_1` and overflows cleanly into `om_seg_2` without losing characters!
        let overflowMarker = "OVERFLOW_TAIL_MARKER_END"
        let longExtension = (1...110).map { "Detail line \($0): Verifying deterministic overflow segmentation without character loss." }.joined(separator: "\n")
            + "\n\(overflowMarker)"
        currentScreen += "\n\n" + longExtension
        let rawOverflow = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: true)
        let overflowBinding = try XCTUnwrap(rawOverflow)
        XCTAssertEqual(mockMessaging.repliedCards.count, 2)
        XCTAssertEqual(mockMessaging.repliedCards[1].id, "om_seg_2")
        XCTAssertEqual(mockMessaging.repliedCards[1].rootID, "om_root_1")
        XCTAssertEqual(overflowBinding.streamingMessageID, "om_seg_2")

        let seg1SealPatch = try XCTUnwrap(mockMessaging.patchedCards.last { $0.messageID == "om_seg_1" })
        let seg1SealStr = String(decoding: seg1SealPatch.data, as: UTF8.self)
        XCTAssertTrue(seg1SealStr.contains("<text_tag color='neutral'>"))
        let seg2Str = String(decoding: mockMessaging.repliedCards[1].data, as: UTF8.self)
        XCTAssertTrue(seg2Str.contains(overflowMarker))
    }

    @MainActor
    func testTopicOnlyInboundPromptRoutingDeliversToBoundAgentAndIgnoresTopLevelMessages() async throws {
        let mockMessaging = MockFeishuMessaging()
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        model.newTab(
            cwd: "/tmp",
            command: .testAgent()
        )
        let pane = try XCTUnwrap(model.focusedPane)
        pane.title = "Claude Code"
        try await waitForProcess(in: pane)

        var currentScreen = "⏺ Ready for instructions."
        var deliveredPrompts: [(paneID: UUID, text: String, submit: Bool)] = []

        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: mockMessaging,
            modelsProvider: { [model] }
        )
        coordinator.terminalCaptureProvider = { _ in currentScreen }
        coordinator.textDeliveryObserver = { paneID, text, submit in
            deliveredPrompts.append((paneID, text, submit))
        }
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_test",
            appSecret: "sec_test",
            targetID: "oc_chat_1",
            receiveIDType: .chatID,
            domain: .feishu,
            ownerOpenID: "ou_1"
        ))

        // Establish topic (`om_root_1`, initial reply `om_seg_1`)
        let rawBinding = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: true)
        let binding = try XCTUnwrap(rawBinding)
        XCTAssertEqual(binding.rootMessageID, "om_root_1")
        XCTAssertEqual(mockMessaging.repliedCards.count, 1)

        // 1. Top-level plain message, `/new`, `/help`, and reply in unrelated thread MUST ALL BE IGNORED
        for (idx, ignoredMsg) in [
            FeishuInboundMessage(eventID: "e_top_1", messageID: "m_1", rootID: nil, parentID: nil, chatID: "oc_chat_1", chatType: "group", senderOpenID: "ou_1", text: "Top-level message outside topic"),
            FeishuInboundMessage(eventID: "e_top_2", messageID: "m_2", rootID: nil, parentID: nil, chatID: "oc_chat_1", chatType: "group", senderOpenID: "ou_1", text: "/new codex /tmp test"),
            FeishuInboundMessage(eventID: "e_top_3", messageID: "m_3", rootID: nil, parentID: nil, chatID: "oc_chat_1", chatType: "group", senderOpenID: "ou_1", text: "/help"),
            FeishuInboundMessage(eventID: "e_other_thread", messageID: "m_4", rootID: "om_unrelated_topic", parentID: "om_unrelated_topic", chatID: "oc_chat_1", chatType: "group", senderOpenID: "ou_1", text: "Reply in another topic")
        ].enumerated() {
            _ = await coordinator.handleInboundEvent(.message(ignoredMsg))
            XCTAssertTrue(deliveredPrompts.isEmpty, "Message \(idx) outside bound topic must be ignored")
        }
        XCTAssertEqual(model.tabs.count, 1, "No tabs should ever be spawned from Feishu messages")
        XCTAssertEqual(mockMessaging.repliedCards.count, 1, "No router/help/launchpad cards should be posted")

        // 2. Reply inside the bound topic (`rootID == "om_root_1"`) delivers prompt to `pane` and opens a fresh reply card (`om_seg_2`)
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "e_topic_reply_1",
            messageID: "om_user_reply_1",
            rootID: "om_root_1",
            parentID: "om_seg_1",
            chatID: "oc_chat_1",
            chatType: "group",
            senderOpenID: "ou_1",
            text: "请运行 FocusTests 并汇报结果"
        )))

        XCTAssertEqual(deliveredPrompts.count, 1)
        XCTAssertEqual(deliveredPrompts[0].paneID, pane.id)
        XCTAssertEqual(deliveredPrompts[0].text, "请运行 FocusTests 并汇报结果")
        XCTAssertTrue(deliveredPrompts[0].submit)

        XCTAssertEqual(mockMessaging.repliedCards.count, 2)
        XCTAssertEqual(mockMessaging.repliedCards[1].id, "om_seg_2")
        XCTAssertEqual(mockMessaging.repliedCards[1].rootID, "om_root_1")
        XCTAssertEqual(coordinator.boundTopics[pane.id]?.streamingMessageID, "om_seg_2")

        // 3. Subsequent agent output streams into `om_seg_2` in chronological order (bold prompt -> collapsible tool -> reply) without repeating Turn 1!
        currentScreen += """

        > 请运行 FocusTests 并汇报结果
        ⏺ Bash(swift test --filter FocusTests)
          ⎿  Executed 6 tests, with 0 failures
        ⏺ FocusTests 全部通过（6/6）。
        """
        _ = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: false)
        XCTAssertEqual(mockMessaging.repliedCards.count, 2)

        let seg2Patch = try XCTUnwrap(mockMessaging.patchedCards.last { $0.messageID == "om_seg_2" })
        let seg2Text = String(decoding: seg2Patch.data, as: UTF8.self)
        XCTAssertFalse(seg2Text.contains("Ready for instructions"), "Turn 1 baseline must not be repeated in Turn 2 cards")
        XCTAssertTrue(seg2Text.contains("\"collapsible_panel\""))
        XCTAssertTrue(seg2Text.contains("Bash(swift test --filter FocusTests)"))
        XCTAssertTrue(seg2Text.contains("FocusTests 全部通过"))
    }

    @MainActor
    func testThreadReplyOnlyWorkflowIgnoresTopLevelAndLegacyCardFormCallbacks() async throws {
        let mockMessaging = MockFeishuMessaging()
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        model.newTab(
            cwd: "/tmp",
            command: .testAgent()
        )
        let pane = try XCTUnwrap(model.focusedPane)
        pane.title = "Claude Code"
        try await waitForProcess(in: pane)

        var currentScreen = "⏺ Ready for instructions."
        var deliveredPrompts: [(paneID: UUID, text: String, submit: Bool)] = []

        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: mockMessaging,
            modelsProvider: { [model] }
        )
        coordinator.terminalCaptureProvider = { _ in currentScreen }
        coordinator.textDeliveryObserver = { paneID, text, submit in
            deliveredPrompts.append((paneID, text, submit))
        }
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_test",
            appSecret: "sec_test",
            targetID: "oc_chat_1",
            receiveIDType: .chatID,
            domain: .feishu,
            ownerOpenID: "ou_1"
        ))

        let rawBinding = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: true)
        let binding = try XCTUnwrap(rawBinding)
        let blockID = binding.blockID

        // Neither TopicRootCard nor Segment 1 card carries any inline form/input/button
        let rootInitStr = String(decoding: mockMessaging.postedCards[0].data, as: UTF8.self)
        let seg1InitStr = String(decoding: mockMessaging.repliedCards[0].data, as: UTF8.self)
        XCTAssertFalse(rootInitStr.contains("\"prompt_form\""), "TopicRootCard must be display-only without inline form")
        XCTAssertFalse(seg1InitStr.contains("\"prompt_form\""), "Segment card must be display-only without inline form")

        // Legacy card action callback from historical cards returns info toast and never injects text
        let rawLegacyResp = await coordinator.handleInboundEvent(.cardAction(FeishuInboundCardAction(
            eventID: "evt_legacy_card_submit",
            openMessageID: "om_root_1",
            openChatID: "oc_chat_1",
            operatorOpenID: "ou_1",
            value: ["op": "submit_prompt", "source": "root", "block": blockID],
            formValue: ["prompt_text": "不应从旧卡片表单注入"]
        )))
        let legacyResp = try XCTUnwrap(rawLegacyResp)
        XCTAssertEqual((legacyResp["toast"] as? [String: Any])?["type"] as? String, "info")
        XCTAssertTrue(deliveredPrompts.isEmpty, "Legacy card callbacks must not deliver prompts")

        // Top-level chat message outside the topic thread is ignored
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_top_level_ignored",
            messageID: "om_top_1",
            rootID: nil,
            parentID: nil,
            chatID: "oc_chat_1",
            chatType: "group",
            senderOpenID: "ou_1",
            text: "普通群聊消息不应触发"
        )))
        XCTAssertTrue(deliveredPrompts.isEmpty)

        // 1. Replying directly inside the topic thread (`rootID == om_root_1`) delivers prompt and opens Turn 1 reply card
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_thread_reply_1",
            messageID: "om_user_reply_1",
            rootID: "om_root_1",
            parentID: "om_seg_1",
            chatID: "oc_chat_1",
            chatType: "group",
            senderOpenID: "ou_1",
            text: "运行 FeishuBridgeTests"
        )))
        XCTAssertEqual(deliveredPrompts.count, 1)
        XCTAssertEqual(deliveredPrompts[0].text, "运行 FeishuBridgeTests")
        XCTAssertTrue(deliveredPrompts[0].submit)
        XCTAssertEqual(mockMessaging.repliedCards.count, 2)
        XCTAssertEqual(mockMessaging.repliedCards[1].id, "om_seg_2")
        XCTAssertEqual(mockMessaging.repliedCards[1].rootID, "om_root_1")

        // 2. Agent finishes Turn 1 -> follow-up thread reply seals `om_seg_2` and opens `om_seg_3`
        currentScreen += "\n\n> 运行 FeishuBridgeTests\n⏺ 全部测试已通过。"
        _ = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: false)

        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_thread_reply_2",
            messageID: "om_user_reply_2",
            rootID: "om_root_1",
            parentID: "om_seg_2",
            chatID: "oc_chat_1",
            chatType: "group",
            senderOpenID: "ou_1",
            text: "继续同步更新云文档"
        )))
        XCTAssertEqual(deliveredPrompts.count, 2)
        XCTAssertEqual(deliveredPrompts[1].text, "继续同步更新云文档")
        let seg2SealedPatch = try XCTUnwrap(mockMessaging.patchedCards.last { $0.messageID == "om_seg_2" })
        XCTAssertTrue(String(decoding: seg2SealedPatch.data, as: UTF8.self).contains("全部测试已通过"))
        XCTAssertEqual(mockMessaging.repliedCards.count, 3)
        XCTAssertEqual(mockMessaging.repliedCards[2].id, "om_seg_3")
        XCTAssertEqual(mockMessaging.repliedCards[2].rootID, "om_root_1")
    }

    @MainActor
    func testTurnTransitionSerializesWithStreamingTickPreventingDuplicateReplyCards() async throws {
        let mockMessaging = MockFeishuMessaging()
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        Localization.shared.set(.simplifiedChinese)
        model.newTab(
            cwd: "/tmp",
            command: .testAgent("agy")
        )
        let pane = try XCTUnwrap(model.focusedPane)
        pane.title = "Antigravity"
        try await waitForProcess(in: pane)

        var currentScreen = """
              ▄▀▀▄        Antigravity CLI 1.5.5
             ▀▀▀▀▀▀       Gemini 4 Carbon (High)
        """

        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: mockMessaging,
            modelsProvider: { [model] }
        )
        coordinator.terminalCaptureProvider = { _ in currentScreen }
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_test",
            appSecret: "sec_test",
            targetID: "oc_chat_1",
            receiveIDType: .chatID,
            domain: .feishu,
            ownerOpenID: "ou_1"
        ))

        // 1. Initial bind posts TopicRootCard (`om_root_1`) + Banner Segment 1 (`om_seg_1`)
        _ = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: true)
        XCTAssertEqual(mockMessaging.repliedCards.count, 1)
        XCTAssertEqual(mockMessaging.repliedCards[0].id, "om_seg_1")

        // 2. Simulate concurrent `tickStreamingLoop` / `syncPaneInternal` firing WHILE `deliverPromptToBoundTopic`
        //    is awaiting `replyCardInThread` for the new turn's placeholder card (`om_seg_2`).
        mockMessaging.onReplyCardInThread = { replyID in
            guard replyID == "om_seg_2" else { return }
            currentScreen += "\n\n> test msg\n"
            _ = try? await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: false)
        }

        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_race_reply_1",
            messageID: "om_user_test_msg",
            rootID: "om_root_1",
            parentID: "om_seg_1",
            chatID: "oc_chat_1",
            chatType: "group",
            senderOpenID: "ou_1",
            text: "test msg"
        )))
        mockMessaging.onReplyCardInThread = nil

        // Only ONE new reply card (`om_seg_2`) may exist for this turn (no competing `om_seg_3` / `第 2 段`!)
        XCTAssertEqual(mockMessaging.repliedCards.count, 2, "Must create only 1 card for the new turn")
        XCTAssertEqual(coordinator.boundTopics[pane.id]?.streamingMessageID, "om_seg_2")

        // 3. Intermediate tick where only the echoed `> test msg` prompt is visible keeps `om_seg_2` waiting in `.working`
        _ = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: false)
        XCTAssertEqual(mockMessaging.repliedCards.count, 2)
        XCTAssertEqual(coordinator.boundTopics[pane.id]?.activityState, .working)

        // 4. Agent finishes replying (`收到！测试消息正常，随时可以开始任务。`) -> patches `om_seg_2` IN PLACE
        //    with `发送给：@ou_1` at its bottom (no recall/delete, no duplicate reply card!).
        currentScreen += "\n  收到！测试消息正常，随时可以开始任务。"
        pane.statuses["agent"] = ProgramStatus(
            id: "agent",
            state: 2, // .done
            kind: 0,
            progress: -1,
            app: "antigravity",
            message: "",
            title: "Antigravity",
            since: Date()
        )
        _ = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: false)

        XCTAssertTrue(mockMessaging.deletedMessageIDs.isEmpty, "Turn completion must patch in place without recalling streaming card")
        XCTAssertEqual(coordinator.boundTopics[pane.id]?.streamingMessageID, "om_seg_2")
        XCTAssertEqual(mockMessaging.repliedCards.count, 2, "Must not post an extra reply card on completion")
        let finalPatchedCard = try XCTUnwrap(mockMessaging.patchedCards.last(where: { $0.messageID == "om_seg_2" }))
        let finalCardJSON = String(decoding: finalPatchedCard.data, as: UTF8.self)
        XCTAssertTrue(finalCardJSON.contains("收到！测试消息正常，随时可以开始任务。"))
        XCTAssertTrue(finalCardJSON.contains("**› test msg**"))
        XCTAssertTrue(finalCardJSON.contains("已完成"))
        XCTAssertTrue(finalCardJSON.contains("发送给：<at id=ou_1></at>"), "Completed reply card must attach 发送给：@xxx directly at its bottom")
        XCTAssertFalse(finalCardJSON.contains("回复完成"), "Must not show ✅ or 回复完成 prefix")
        XCTAssertFalse(finalCardJSON.contains("第 2 段"), "Segment 1 card must not be mislabeled as Segment 2")
        XCTAssertFalse(finalCardJSON.contains("等待智能体窗口输出"), "Waiting placeholder must be replaced")
    }

    func testAllFeishuCard20BuildersConformStrictlyToSchemaAndZeroFormPolicy() throws {
        let fencedOutput = """
        ⏺ Updated `FeishuBridgeCoordinator.swift`:
        ```swift
        let clean = FeishuTerminalOutputSegmenter.cleanTerminalLines(from: raw)
        ```
        """
        let wrapped = FeishuStreamingCardBuilder.wrapTerminalCodeBlock(fencedOutput)
        XCTAssertTrue(wrapped.hasPrefix("````text\n"))
        XCTAssertTrue(wrapped.hasSuffix("\n````"))

        let blockID = "block:11111111-2222-3333-4444-555555555555"

        let topicRootWorking = FeishuStreamingCardBuilder.buildTopicRootCardObject(
            agentName: "Claude Code",
            tabTitle: "Fugue",
            workspaceName: "Fugue",
            displayPath: "~/repos/Fugue",
            activityState: .working,
            blockID: blockID,
            allowInboundControl: true
        )
        let topicRootReadOnly = FeishuStreamingCardBuilder.buildTopicRootCardObject(
            agentName: "Codex",
            tabTitle: "",
            workspaceName: "Fugue",
            displayPath: "~/repos/Fugue",
            activityState: .idle,
            blockID: blockID,
            allowInboundControl: false
        )
        let segmentIdle = FeishuStreamingCardBuilder.buildTerminalSegmentCardObject(
            agentName: "Claude Code",
            tabTitle: "Fugue",
            displayPath: "~/repos/Fugue",
            activityState: .idle,
            terminalText: "",
            blockID: blockID,
            allowInboundControl: true
        )
        let segmentBlocked = FeishuStreamingCardBuilder.buildTerminalSegmentCardObject(
            agentName: "Claude Code",
            tabTitle: "Fugue",
            displayPath: "~/repos/Fugue",
            activityState: .blocked,
            terminalText: "Do you want to proceed? [Y/n]",
            segmentIndex: 2,
            isSealed: false,
            blockID: blockID,
            allowInboundControl: true
        )
        let segmentWorking = FeishuStreamingCardBuilder.buildTerminalSegmentCardObject(
            agentName: "Claude Code",
            tabTitle: "Fugue",
            displayPath: "~/repos/Fugue",
            activityState: .working,
            terminalText: fencedOutput,
            segmentIndex: 2,
            isSealed: false,
            blockID: blockID,
            allowInboundControl: true
        )
        let segmentSealed = FeishuStreamingCardBuilder.buildTerminalSegmentCardObject(
            agentName: "Codex",
            tabTitle: "Fugue",
            displayPath: "~/repos/Fugue",
            activityState: .done,
            terminalText: "• Ran swift test --filter FeishuBridgeTests",
            segmentIndex: 1,
            isSealed: true,
            blockID: blockID,
            allowInboundControl: true
        )
        let connectionReady = FeishuStreamingCardBuilder.buildConnectionReadyCardObject(boundAgentCount: 2)
        let segmentCompletedWithMention = FeishuStreamingCardBuilder.buildTerminalSegmentCardObject(
            agentName: "Claude Code",
            tabTitle: "Fugue",
            displayPath: "~/repos/Fugue",
            activityState: .done,
            terminalText: "All tests passed.",
            blockID: blockID,
            allowInboundControl: true,
            mentionOpenID: "ou_target_person"
        )

        // TopicRootCard with `allowInboundControl == true` carries ONLY the standalone `open_relay_launcher` callback button (never form/input/select/checker)
        XCTAssertFalse(containsTag("form", in: topicRootWorking))
        XCTAssertFalse(containsTag("input", in: topicRootWorking))
        XCTAssertFalse(containsTag("select_static", in: topicRootWorking))
        XCTAssertFalse(containsTag("checker", in: topicRootWorking))
        XCTAssertTrue(containsTag("button", in: topicRootWorking), "Editable TopicRootCard must include the Relay to Another Agent button")
        let rootWorkingData = try JSONSerialization.data(withJSONObject: topicRootWorking)
        let rootWorkingWire = try XCTUnwrap(JSONSerialization.jsonObject(with: rootWorkingData) as? [String: Any])
        assertValidFeishuCard20Root(
            rootWorkingWire,
            cardName: "topicRootWorking",
            forbiddenTags: ["form", "input", "select_static", "checker", "collapsible_panel"],
            allowStandaloneButtons: true
        )
        let rootWorkingStr = String(decoding: rootWorkingData, as: UTF8.self)
        XCTAssertTrue(rootWorkingStr.contains("\"open_relay_launcher\""))

        // Read-only TopicRootCard, all TerminalSegmentCards (including with mention footer), and ConnectionReadyCard remain 100% zero-button & zero-form
        let nonCollapsibleZeroButtonCards: [(String, [String: Any])] = [
            ("topicRootReadOnly", topicRootReadOnly),
            ("connectionReady", connectionReady)
        ]
        let segmentZeroButtonCards: [(String, [String: Any])] = [
            ("segmentIdle", segmentIdle),
            ("segmentBlocked", segmentBlocked),
            ("segmentWorking", segmentWorking),
            ("segmentSealed", segmentSealed),
            ("segmentCompletedWithMention", segmentCompletedWithMention)
        ]

        let rootForbiddenTags: Set<String> = ["form", "input", "button", "select_static", "checker", "collapsible_panel"]
        let segmentForbiddenTags: Set<String> = ["form", "input", "button", "select_static", "checker"]

        for (cardName, card) in nonCollapsibleZeroButtonCards {
            XCTAssertFalse(containsTag("form", in: card), "\(cardName) must not contain inline form")
            XCTAssertFalse(containsTag("input", in: card), "\(cardName) must not contain inline input")
            XCTAssertFalse(containsTag("button", in: card), "\(cardName) must not contain inline button")
            let data = try JSONSerialization.data(withJSONObject: card)
            let wireCard = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any], cardName)
            assertValidFeishuCard20Root(wireCard, cardName: cardName, forbiddenTags: rootForbiddenTags)
        }
        for (cardName, card) in segmentZeroButtonCards {
            XCTAssertFalse(containsTag("form", in: card), "\(cardName) must not contain inline form")
            XCTAssertFalse(containsTag("input", in: card), "\(cardName) must not contain inline input")
            XCTAssertFalse(containsTag("button", in: card), "\(cardName) must not contain inline button")
            let data = try JSONSerialization.data(withJSONObject: card)
            let wireCard = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any], cardName)
            assertValidFeishuCard20Root(wireCard, cardName: cardName, forbiddenTags: segmentForbiddenTags)
        }
        XCTAssertTrue(containsTag("collapsible_panel", in: segmentWorking), "Tool calls inside segment card must fold inside collapsible_panel")
        XCTAssertTrue(containsTag("collapsible_panel", in: segmentSealed), "Tool calls inside sealed segment card must fold inside collapsible_panel")

        // Verify Feishu DLP audit sanitization (`ErrCode 230028: EMAIL_ADDRESS`) & wide-window idle chrome stripping
        let agyBannerRaw = """
              ▄▀▀▄        Antigravity CLI 1.5.5
             ▀▀▀▀▀▀       demo.account@example.com (Google AI Ultra)
            ▀▀▀▀▀▀▀▀      Gemini 4 Carbon (High)
        ─────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────
        >
        ─────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────
        ? for shortcuts                                                                                                        Gemini 4 Carbon · high
        """
        let cleanBannerLines = FeishuTerminalOutputSegmenter.cleanTerminalLines(from: agyBannerRaw)
        XCTAssertFalse(cleanBannerLines.joined(separator: "\n").contains("? for shortcuts"), "Wide-window footer (>140 cols) must be stripped")
        XCTAssertEqual(cleanBannerLines.count, 3)

        let bannerCardData = try FeishuStreamingCardBuilder.buildTerminalSegmentCardData(
            agentName: "Antigravity",
            tabTitle: "Antigravity",
            displayPath: "~/repos/Fugue",
            activityState: .idle,
            terminalText: cleanBannerLines.joined(separator: "\n") + "\n────────────────────────────────────────\n> 你好\n\n  我是直接显示在卡片内的正文，不再包裹整卡灰底引用框。"
        )
        let bannerCardStr = String(decoding: bannerCardData, as: UTF8.self)
        XCTAssertFalse(bannerCardStr.contains("demo.account@example.com"), "Unmasked email addresses trigger Feishu DLP ErrCode 230028")
        XCTAssertTrue(bannerCardStr.contains("de***@example.com"))
        XCTAssertEqual(
            FeishuStreamingCardBuilder.redactSensitiveAuditPatterns("de***@example.com", aggressive: true),
            "de***@\u{200B}example.com"
        )
        XCTAssertFalse(bannerCardStr.contains("```text"), "Terminal segment card must render directly on the card canvas instead of wrapping in a ```text fence")
        XCTAssertFalse(bannerCardStr.contains("\\n> "), "Prompt lines must not trigger Markdown > blockquote styling")
        XCTAssertTrue(bannerCardStr.contains("**› 你好**"))

        // Verify Codex v0.167+ docked bottom composer (`› Ask Codex to do anything`) + `Context 2% used` footer
        // are stripped cleanly instead of spawning a bogus Segment 2 card, and `  >_ OpenAI Codex` does not trigger a blockquote!
        let codexLiveCapture = ([
            "",
            "  >_ OpenAI Codex (v0.167.1)",
            "     ~/repos/Fugue",
            "  permissions: YOLO mode",
            "",
            "",
            "› test",
            "",
            "",
            "• 收到，工作正常。",
            "",
            "  Worked for 5s • 3:38 PM"
        ] + Array(repeating: "", count: 35) + [
            "› Ask Codex to do anything",
            "",
            "  GPT-6.1-Sol high · ~/repos/Fugue · feat/feishu-bridge-and-agent-relay · +10971 -20 · Context 2% used",
            "  ← for agents · ? for shortcuts                                                                                    ⚠ 1 warning · f2 to view"
        ]).joined(separator: "\n")

        let codexCleanLines = FeishuTerminalOutputSegmenter.cleanTerminalLines(from: codexLiveCapture)
        let codexCleanJoined = codexCleanLines.joined(separator: "\n")
        XCTAssertFalse(codexCleanJoined.contains("Ask Codex to do anything"), "Codex bottom composer placeholder must be stripped")
        XCTAssertFalse(codexCleanJoined.contains("Context 2% used"), "Codex bottom context usage status bar must be stripped")
        XCTAssertFalse(codexCleanJoined.contains("? for shortcuts"), "Codex bottom shortcut bar must be stripped")
        XCTAssertEqual(codexCleanLines.last, "  Worked for 5s • 3:38 PM", "Last visible line must be the end of Codex's actual response")

        let codexSegments = FeishuTerminalOutputSegmenter.segment(lines: codexCleanLines)
        XCTAssertEqual(codexSegments.count, 1, "Must produce only 1 segment ending at Codex's response — never a bogus Segment 2 for the idle composer")

        let codexCardObj = FeishuStreamingCardBuilder.buildTerminalSegmentCardObject(
            agentName: "Codex",
            tabTitle: "Test | Fugue",
            displayPath: "~/repos/Fugue",
            activityState: .done,
            terminalText: codexSegments[0]
        )
        let codexElements = try XCTUnwrap((codexCardObj["body"] as? [String: Any])?["elements"] as? [[String: Any]])
        let codexBodyMarkdown = try XCTUnwrap(codexElements.last?["content"] as? String)
        XCTAssertFalse(codexBodyMarkdown.contains(">_ OpenAI Codex"), "Raw `>_` at <=3 spaces triggers CommonMark blockquote (`引用文字`)")
        XCTAssertTrue(codexBodyMarkdown.contains("›_ OpenAI Codex (v0.167.1)"))
        XCTAssertTrue(codexBodyMarkdown.contains("**› test**"))
        XCTAssertTrue(codexBodyMarkdown.contains("• 收到，工作正常。"))
        XCTAssertFalse(codexBodyMarkdown.contains("Worked for 5s"), "Timing metadata must be hidden from Feishu segment cards")

        // Verify TRAE CLI (`traex`) bottom composer (`› Ask TRAE CLI to do anything`) and `>_ TRAE CLI` banner.
        let traexLiveCapture = [
            "",
            "  >_ TRAE CLI (v0.214.1)",
            "     ~/repos/Fugue",
            "",
            "› 你好",
            "",
            "• 收到，TRAE CLI 正常。",
            "",
            "› Ask TRAE CLI to do anything",
            "  Seed-Evolving medium · ~/repos/Fugue · main · ? for shortcuts"
        ].joined(separator: "\n")

        let traexCleanLines = FeishuTerminalOutputSegmenter.cleanTerminalLines(from: traexLiveCapture)
        let traexCleanJoined = traexCleanLines.joined(separator: "\n")
        XCTAssertFalse(traexCleanJoined.contains("Ask TRAE CLI to do anything"))
        XCTAssertEqual(traexCleanLines.last, "• 收到，TRAE CLI 正常。")

        let traexCardObj = FeishuStreamingCardBuilder.buildTerminalSegmentCardObject(
            agentName: "TRAE",
            tabTitle: "TRAE | Fugue",
            displayPath: "~/repos/Fugue",
            activityState: .done,
            terminalText: traexCleanJoined
        )
        let traexElements = try XCTUnwrap((traexCardObj["body"] as? [String: Any])?["elements"] as? [[String: Any]])
        let traexBodyMarkdown = try XCTUnwrap(traexElements.last?["content"] as? String)
        XCTAssertTrue(traexBodyMarkdown.contains("›_ TRAE CLI (v0.214.1)"))
        XCTAssertTrue(traexBodyMarkdown.contains("**› 你好**"))
    }

    func testCardDisplaySanitizesNerdFontPUABlockArtMascotsDismissableToastsAndTypography() throws {
        // Exact live capture from a Powerlevel10k Nerd Font shell launching `agy --dangerously-skip-permissions`
        let agySplashCapture = [
            "\u{E0B6}\u{F0035} ~ \u{E0B4} ✔ agy --dangerously-skip-permissions",
            "",
            "      ▄▀▀▄        Antigravity CLI 1.5.6",
            "     ▀▀▀▀▀▀       demo.account@example.com (Google AI Ultra)",
            "    ▀▀▀▀▀▀▀▀      Gemini 4 Carbon (High)",
            "   ▄▀▀    ▀▀▄     ~",
            "  ▄▀▀      ▀▀▄",
            "",
            " ┃ Introducing Gemini 4 Carbon",
            " ┃ Our most advanced model yet!",
            " ┃ esc to dismiss",
            "──────────────────────────────────────────────────",
            "> ",
            "──────────────────────────────────────────────────",
            "? for shortcuts                     Gemini 4 Carbon · high"
        ].joined(separator: "\n")

        let cleanedLines = FeishuTerminalOutputSegmenter.cleanTerminalLines(from: agySplashCapture)
        let cleanedJoined = cleanedLines.joined(separator: "\n")
        XCTAssertFalse(cleanedJoined.contains("\u{E0B6}"), "Powerline PUA glyphs must be stripped so Feishu never renders broken豆腐块")
        XCTAssertFalse(cleanedJoined.contains("\u{F0035}"), "Supplementary PUA Nerd Font glyphs must be stripped")
        XCTAssertFalse(cleanedJoined.contains("agy --dangerously-skip-permissions"), "Pre-agent shell launch command echo must be stripped")
        XCTAssertFalse(cleanedJoined.contains("▄"), "Half-block pixel-art mascot characters must be stripped")
        XCTAssertFalse(cleanedJoined.contains("▀"), "Half-block pixel-art mascot characters must be stripped")
        XCTAssertFalse(cleanedJoined.contains("Introducing Gemini 4 Carbon"), "Dismissable release promo callout must be stripped")
        XCTAssertFalse(cleanedJoined.contains("esc to dismiss"), "Dismissable callout hint must be stripped")
        XCTAssertEqual(cleanedLines, [
            "Antigravity CLI 1.5.6",
            "demo.account@example.com (Google AI Ultra)",
            "Gemini 4 Carbon (High)"
        ])

        let splashCardObj = FeishuStreamingCardBuilder.buildTerminalSegmentCardObject(
            agentName: "Antigravity",
            tabTitle: "Test | Fugue | 01a1c98b-24ad-7ef3-979c-cb7e6...",
            displayPath: "~",
            activityState: .idle,
            terminalText: cleanedJoined
        )
        let splashElements = try XCTUnwrap((splashCardObj["body"] as? [String: Any])?["elements"] as? [[String: Any]])
        let headerMarkdown = try XCTUnwrap(splashElements.first?["content"] as? String)
        XCTAssertTrue(headerMarkdown.contains("Test · Fugue"), "Header subtitle must clean pipe separators")
        XCTAssertFalse(headerMarkdown.contains("01a1c98b"), "Header subtitle must strip trailing session UUIDs")

        let splashBody = try XCTUnwrap(splashElements.last?["content"] as? String)
        XCTAssertEqual(
            splashBody,
            "<font color='grey'>Antigravity CLI 1.5.6 · de***@example.com (Google AI Ultra) · Gemini 4 Carbon (High)</font>"
        )

        // Verify tool badge, tree sub-line, unindented code fence, and non-dismissable callout box formatting
        let richTurn = """
        ⏺ Read(Sources/Fugue/FeishuDualTrackExtractor.swift)
          ⎿  Read 120 lines
        ╭────────────────────────────╮
        │ Plan: Clean card rendering │
        ╰────────────────────────────╯
        ⏺ Updated formatter:
          ```swift
          let ok = true
          ```
        """
        let richElements = FeishuStreamingCardBuilder.makeDirectTerminalBodyElements(richTurn)
        XCTAssertFalse(richElements.contains { ($0["tag"] as? String) == "hr" }, "Box frame corners must not emit stray <hr> dividers")
        XCTAssertEqual(richElements.map { $0["tag"] as? String }, ["collapsible_panel", "markdown"])
        XCTAssertEqual(richElements[0]["expanded"] as? Bool, false)
        let panelHeader = try XCTUnwrap(richElements[0]["header"] as? [String: Any])
        let panelTitle = try XCTUnwrap((panelHeader["title"] as? [String: Any])?["content"] as? String)
        XCTAssertTrue(panelTitle.contains("工具调用 ×1（Read）"))
        let panelChildren = try XCTUnwrap(richElements[0]["elements"] as? [[String: Any]])
        let panelMarkdown = try XCTUnwrap(panelChildren.first?["content"] as? String)
        XCTAssertTrue(panelMarkdown.contains("▸ `Read(Sources/Fugue/FeishuDualTrackExtractor.swift)`"))
        XCTAssertTrue(panelMarkdown.contains("<font color='grey'>↳ Read 120 lines</font>"))
        let richMarkdown = try XCTUnwrap(richElements[1]["content"] as? String)
        XCTAssertTrue(richMarkdown.contains("<font color='grey'>▎</font> Plan: Clean card rendering"))
        XCTAssertTrue(richMarkdown.contains("• Updated formatter:\n\n```swift\nlet ok = true\n```"))
    }

    @MainActor
    func testAgentAgnosticCursorGeometryStripsArbitraryUnknownAgentComposerAndCustomStatusline() throws {
        let model = WorkspaceModel(cwd: "/Users/developer/repos/Fugue", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        model.newTab(
            cwd: "/Users/developer/repos/Fugue",
            command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"])
        )
        let pane = try XCTUnwrap(model.focusedPane)
        pane.title = "other-agent"

        // Render a hypothetical Agent TUI whose placeholder text and custom status bar match ZERO hardcoded keywords,
        // parking the visible VT cursor right after `❯ ` on row 20 (`\u{1b}[20;3H`, 1-indexed -> row 19, col 2).
        let ansiScene = [
            "\u{1b}[2J\u{1b}[H",
            "❯ 检查当前服务状态\r\n\r\n",
            "• 服务运行正常，监听端口 8080。\r\n",
            "\u{1b}[19;1H────────────────────────────────────────────",
            "\u{1b}[20;1H❯ \u{1b}[2m随便输入任何需求（按 Tab 切换模式）\u{1b}[0m",
            "\u{1b}[21;1H────────────────────────────────────────────",
            "\u{1b}[22;1H[CustomStatusPlugin] 余额 ¥99.20 | 延迟 42ms | 节点 cn-north",
            "\u{1b}[20;3H\u{1b}[?25h"
        ].joined()
        let bytes = Array(ansiScene.utf8)
        tc_terminal_write(pane.engine, bytes, bytes.count)

        let snap = try XCTUnwrap(pane.viewportCursorSnapshot())
        XCTAssertEqual(snap.cursorRow, 19)
        XCTAssertEqual(snap.cursorColumn, 2)
        XCTAssertTrue(snap.cursorVisible)

        let cleaned = FeishuTerminalOutputSegmenter.cleanTerminalLines(
            from: pane.capture(),
            viewportSnapshot: snap
        )
        let joined = cleaned.joined(separator: "\n")
        XCTAssertFalse(joined.contains("随便输入任何需求"), "Cursor-geometry slicer must strip unknown placeholder text in any language")
        XCTAssertFalse(joined.contains("CustomStatusPlugin"), "Cursor-geometry slicer must strip arbitrary custom status bars below the composer")
        XCTAssertEqual(cleaned.last, "• 服务运行正常，监听端口 8080。")
        XCTAssertEqual(FeishuTerminalOutputSegmenter.segment(lines: cleaned).count, 1)

        // Ensure interactive numbered approval menus (`❯ 1. 允许执行`) are NEVER stripped even if cursor sits nearby
        let menuScene = [
            "\u{1b}[2J\u{1b}[H",
            "• 准备执行数据库迁移脚本：\r\n",
            "  ❯ 1. 允许执行\r\n",
            "    2. 取消操作\u{1b}[2;5H\u{1b}[?25h"
        ].joined()
        let menuBytes = Array(menuScene.utf8)
        tc_terminal_write(pane.engine, menuBytes, menuBytes.count)
        let menuClean = FeishuTerminalOutputSegmenter.cleanTerminalLines(
            from: pane.capture(),
            viewportSnapshot: pane.viewportCursorSnapshot()
        )
        XCTAssertTrue(menuClean.joined(separator: "\n").contains("❯ 1. 允许执行"), "Interactive approval choices must never be stripped")

        // Typing an active draft inside a borderless bottom composer (cursor after typed characters)
        // must also be hidden while preserving earlier submitted prompts and agent output.
        let typingDraftScene = [
            "\u{1b}[2J\u{1b}[H",
            "❯ 检查当前服务状态\r\n",
            "• 服务运行正常，监听端口 8080。\r\n",
            "\u{1b}[21;1H› 正在终端里打字还没提交\u{1b}[22;1H? for shortcuts\u{1b}[21;15H\u{1b}[?25h"
        ].joined()
        let draftBytes = Array(typingDraftScene.utf8)
        tc_terminal_write(pane.engine, draftBytes, draftBytes.count)
        let draftSnap = try XCTUnwrap(pane.viewportCursorSnapshot())
        XCTAssertEqual(draftSnap.cursorRow, 20)
        XCTAssertGreaterThan(draftSnap.cursorColumn, 2)
        let draftCleaned = FeishuTerminalOutputSegmenter.cleanTerminalLines(
            from: pane.capture(),
            viewportSnapshot: draftSnap
        ).joined(separator: "\n")
        XCTAssertTrue(draftCleaned.contains("❯ 检查当前服务状态"))
        XCTAssertTrue(draftCleaned.contains("• 服务运行正常，监听端口 8080。"))
        XCTAssertFalse(draftCleaned.contains("正在终端里打字还没提交"), "Active borderless composer draft under cursor must be stripped")

        // Borderless agent reply directly below a submitted prompt with cursor at end of streaming text
        // must NEVER be misclassified as a multi-line draft composer.
        let streamingReplyScene = [
            "\u{1b}[2J\u{1b}[H",
            "❯ 检查当前服务状态\r\n",
            "The tracker file reflects Feishu table data and migration statuses. The `lark-cli` tool directly updates the Feishu table. Analyzing\u{1b}[?25h"
        ].joined()
        let replyBytes = Array(streamingReplyScene.utf8)
        tc_terminal_write(pane.engine, replyBytes, replyBytes.count)
        let replySnap = try XCTUnwrap(pane.viewportCursorSnapshot())
        let replyCleaned = FeishuTerminalOutputSegmenter.cleanTerminalLines(
            from: pane.capture(),
            viewportSnapshot: replySnap
        ).joined(separator: "\n")
        XCTAssertTrue(replyCleaned.contains("The tracker file reflects Feishu table data and migration statuses."))
        XCTAssertTrue(replyCleaned.contains("Analyzing"))
    }

    @MainActor
    func testDirectMessagePromptOpensLauncherAndCreatesNewTabTransformingCardIntoTopic() async throws {
        let mockMessaging = MockFeishuMessaging()
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        Localization.shared.set(.simplifiedChinese)
        defer {
            Localization.shared.set(.english)
            model.closeAll()
        }

        _ = try XCTUnwrap(model.newTab(cwd: "/tmp", command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"])))

        var currentScreen = ""
        var deliveredPrompts: [(paneID: UUID, text: String, submit: Bool)] = []

        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: mockMessaging,
            modelsProvider: { [model] }
        )
        coordinator.terminalCaptureProvider = { _ in currentScreen }
        coordinator.textDeliveryObserver = { paneID, text, submit in
            deliveredPrompts.append((paneID, text, submit))
        }
        coordinator.paneSpawner = { ws, cwd, label in
            ws.newTab(
                cwd: cwd,
                command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"]),
                label: label,
                focus: true
            )
        }
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_dm_launcher",
            appSecret: "sec_dm_launcher",
            targetID: "ou_owner_dm",
            receiveIDType: .openID,
            domain: .feishu,
            ownerOpenID: "ou_owner_dm"
        ))

        // 1. Owner sends a task directly in DM outside any topic -> posts Launcher Card (`om_root_1`) with prompt prefilled
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_dm_task_1",
            messageID: "om_dm_msg_1",
            rootID: nil,
            parentID: nil,
            chatID: "oc_p2p_dm_1",
            chatType: "p2p",
            senderOpenID: "ou_owner_dm",
            text: "帮我排查打包签名报错"
        )))

        XCTAssertEqual(mockMessaging.postedCards.count, 1)
        let launcherMsgID = mockMessaging.postedCards[0].id
        XCTAssertEqual(launcherMsgID, "om_root_1")
        XCTAssertEqual(mockMessaging.postedCards[0].receiveID, "oc_p2p_dm_1")
        let launcherJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: mockMessaging.postedCards[0].data) as? [String: Any])
        assertValidFeishuCard20Root(launcherJSON, cardName: "SessionLauncherCard", allowStandaloneButtons: true)
        let launcherRaw = String(decoding: mockMessaging.postedCards[0].data, as: UTF8.self)
        XCTAssertTrue(launcherRaw.contains("帮我排查打包签名报错"))
        XCTAssertTrue(launcherRaw.contains(model.workspaceName))
        XCTAssertFalse(launcherRaw.contains("tab_target"), "Tab selection dropdown must be removed from SessionLauncherCard")
        XCTAssertFalse(launcherRaw.contains("tab_label"), "Tab label input must be removed from SessionLauncherCard")
        XCTAssertTrue(launcherRaw.contains("agent_target"))
        XCTAssertTrue(launcherRaw.contains("model_target"))

        // 2. Owner cascades Agent -> `antigravity` and Model -> `gemini-4-carbon`, then submits with `effort = high`
        let agentCascadeResp = await coordinator.handleInboundEvent(.cardAction(FeishuInboundCardAction(
            eventID: "evt_dm_select_agent",
            openMessageID: launcherMsgID,
            openChatID: "oc_p2p_dm_1",
            operatorOpenID: "ou_owner_dm",
            value: ["op": "launcher_select_agent", "option": "antigravity"]
        )))
        let agentCascadedCard = try XCTUnwrap((agentCascadeResp?["card"] as? [String: Any])?["data"] as? [String: Any])
        assertValidFeishuCard20Root(agentCascadedCard, cardName: "AgentCascadedLauncherCard", allowStandaloneButtons: true)
        let agentCascadedRaw = String(decoding: try JSONSerialization.data(withJSONObject: agentCascadedCard), as: UTF8.self)
        XCTAssertFalse(agentCascadedRaw.contains("fast_mode"), "Antigravity does not advertise Fast mode")
        XCTAssertTrue(agentCascadedRaw.contains("gemini-4-carbon"))
        XCTAssertTrue(agentCascadedRaw.contains("gemini-pro-orchestrator"))
        XCTAssertFalse(agentCascadedRaw.contains("gemini-4-carbon-high"))

        _ = await coordinator.handleInboundEvent(.cardAction(FeishuInboundCardAction(
            eventID: "evt_dm_select_model",
            openMessageID: launcherMsgID,
            openChatID: "oc_p2p_dm_1",
            operatorOpenID: "ou_owner_dm",
            value: ["op": "launcher_select_model", "option": "gemini-4-carbon"]
        )))

        let submitResp = await coordinator.handleInboundEvent(.cardAction(FeishuInboundCardAction(
            eventID: "evt_dm_submit_1",
            openMessageID: launcherMsgID,
            openChatID: "oc_p2p_dm_1",
            operatorOpenID: "ou_owner_dm",
            value: ["op": "launcher_submit"],
            formValue: [
                "effort": "high",
                "prompt": "帮我排查打包签名报错"
            ]
        )))

        XCTAssertEqual(model.tabs.count, 2, "Must spawn a new Tab inside the selected Session")
        XCTAssertEqual(mockMessaging.postedCards.count, 1, "Must transform Launcher Card in-place without posting an extra root card")
        XCTAssertEqual(deliveredPrompts.count, 1)
        let extractedDM = try extractLaunchPromptFile(from: deliveredPrompts[0].text)
        XCTAssertEqual(extractedDM.prefix, "agy --model gemini-4-carbon --effort high -i")
        XCTAssertEqual(extractedDM.contents, "帮我排查打包签名报错")
        XCTAssertTrue(deliveredPrompts[0].submit)

        let newPaneID = deliveredPrompts[0].paneID
        let binding = try XCTUnwrap(coordinator.boundTopics[newPaneID])
        XCTAssertEqual(binding.rootMessageID, launcherMsgID)
        XCTAssertEqual(binding.chatID, "oc_p2p_dm_1")
        XCTAssertEqual(binding.agentName, "Antigravity")
        XCTAssertEqual(mockMessaging.repliedCards.count, 1)
        XCTAssertEqual(mockMessaging.repliedCards[0].rootID, launcherMsgID)

        // Verify the inline callback card & patched root card is a zero-form TopicRootCard carrying the Relay button
        let callbackCardContainer = try XCTUnwrap(submitResp?["card"] as? [String: Any])
        let transformedRootCard = try XCTUnwrap(callbackCardContainer["data"] as? [String: Any])
        assertValidFeishuCard20Root(
            transformedRootCard,
            cardName: "TransformedTopicRootCard",
            forbiddenTags: ["form", "input", "select_static", "checker"],
            allowStandaloneButtons: true
        )
        XCTAssertTrue(containsTag("button", in: transformedRootCard))

        // 3. Transient shell launch echo (even wrapped across lines) is suppressed until real Agent output arrives
        currentScreen = "developer@Mac Fugue % \(deliveredPrompts[0].text)"
        _ = try await coordinator.syncPaneInternal(pane: try XCTUnwrap(model.panes[newPaneID]), in: model, force: true, allowCreateTopic: false)
        XCTAssertEqual(mockMessaging.repliedCards.count, 1, "Shell launch echo must not spawn extra segment cards")

        currentScreen = """
        developer@Mac Fugue % \(deliveredPrompts[0].text)
        > 帮我排查打包签名报错
        已定位签名证书问题并修复完成。
        """
        _ = try await coordinator.syncPaneInternal(pane: try XCTUnwrap(model.panes[newPaneID]), in: model, force: true, allowCreateTopic: false)
        XCTAssertEqual(mockMessaging.repliedCards.count, 1)
        let segPatch = try XCTUnwrap(mockMessaging.patchedCards.last { $0.messageID == binding.streamingMessageID })
        let segBody = String(decoding: segPatch.data, as: UTF8.self)
        XCTAssertFalse(segBody.contains("developer@Mac"), "Shell launch command echo must be stripped from Segment 1")
        XCTAssertTrue(segBody.contains("已定位签名证书问题并修复完成。"))
    }

    @MainActor
    func testCrossGroupMentionByOwnerCascadesNewSessionAndRejectsNonOwner() async throws {
        let mockMessaging = MockFeishuMessaging()
        mockMessaging.identityToReturn = FeishuBotIdentity(
            botName: "Fugue",
            avatarURL: nil,
            chatName: nil,
            chatMode: "p2p",
            botOpenID: "ou_bot_fugue"
        )

        let sessionStore = WorkspaceSessionStore()
        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("fugue-feishu-launcher-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let model1 = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false, sessionStore: sessionStore)
        defer {
            for s in Array(sessionStore.sessions) {
                s.closeAll()
            }
        }
        _ = try XCTUnwrap(model1.newTab(cwd: "/tmp", command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"])))

        var deliveredPrompts: [(paneID: UUID, text: String, submit: Bool)] = []
        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: mockMessaging,
            modelsProvider: { sessionStore.sessions }
        )
        coordinator.terminalCaptureProvider = { _ in "" }
        coordinator.textDeliveryObserver = { paneID, text, submit in
            deliveredPrompts.append((paneID, text, submit))
        }
        coordinator.paneSpawner = { ws, cwd, label in
            ws.newTab(
                cwd: cwd,
                command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"]),
                label: label,
                focus: true
            )
        }
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_group_bot",
            appSecret: "sec_group_bot",
            targetID: "ou_owner_77",
            receiveIDType: .openID,
            domain: .feishu,
            ownerOpenID: "ou_owner_77"
        ))
        coordinator.refreshBotIdentity()
        let identityDeadline = Date().addingTimeInterval(1.5)
        while coordinator.botOpenID == nil && Date() < identityDeadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(coordinator.botOpenID, "ou_bot_fugue")

        // 1. Plain group message or @other_user or @bot by non-owner MUST NOT trigger Launcher
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_grp_plain",
            messageID: "om_grp_1",
            rootID: nil,
            parentID: nil,
            chatID: "oc_other_group_99",
            chatType: "group",
            senderOpenID: "ou_owner_77",
            text: "普通群聊讨论"
        )))
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_grp_other_mention",
            messageID: "om_grp_2",
            rootID: nil,
            parentID: nil,
            chatID: "oc_other_group_99",
            chatType: "group",
            senderOpenID: "ou_owner_77",
            text: "请看下",
            mentions: [FeishuMessageMention(key: "@_user_1", openID: "ou_colleague_2", name: "Alice")]
        )))
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_grp_stranger_bot",
            messageID: "om_grp_3",
            rootID: nil,
            parentID: nil,
            chatID: "oc_other_group_99",
            chatType: "group",
            senderOpenID: "ou_stranger_colleague",
            text: "帮我跑命令",
            mentions: [FeishuMessageMention(key: "@_user_1", openID: "ou_bot_fugue", name: "Fugue")]
        )))
        XCTAssertTrue(mockMessaging.postedCards.isEmpty, "Unmentioned or non-owner group messages must never open Launcher")

        // 2. Owner `@Fugue`s in `oc_other_group_99` (via real Feishu event JSON parser) -> opens Launcher in `oc_other_group_99`
        let rawMentionPayload = try JSONSerialization.data(withJSONObject: [
            "header": [
                "event_id": "evt_grp_owner_mention",
                "event_type": "im.message.receive_v1"
            ],
            "event": [
                "sender": [
                    "sender_type": "user",
                    "sender_id": ["open_id": "ou_owner_77"]
                ],
                "message": [
                    "message_id": "om_grp_4",
                    "chat_id": "oc_other_group_99",
                    "chat_type": "group",
                    "message_type": "text",
                    "content": "{\"text\":\"@_user_1 检查发布分支测试\"}",
                    "mentions": [
                        [
                            "key": "@_user_1",
                            "id": ["open_id": "ou_bot_fugue"],
                            "name": "Fugue"
                        ]
                    ]
                ]
            ]
        ])
        let parsedEvent = try XCTUnwrap(FeishuInboundParser.parse(payload: rawMentionPayload))
        _ = await coordinator.handleInboundEvent(parsedEvent)

        XCTAssertEqual(mockMessaging.postedCards.count, 1)
        XCTAssertEqual(mockMessaging.postedCards[0].receiveID, "oc_other_group_99")
        let launcherID = mockMessaging.postedCards[0].id

        // 3. Stranger clicking the Launcher Card in that group is rejected with a warning toast
        let strangerClickResp = await coordinator.handleInboundEvent(.cardAction(FeishuInboundCardAction(
            eventID: "evt_stranger_click",
            openMessageID: launcherID,
            openChatID: "oc_other_group_99",
            operatorOpenID: "ou_stranger_colleague",
            value: ["op": "launcher_submit"],
            formValue: ["prompt": "evil"]
        )))
        let strangerToast = (strangerClickResp?["toast"] as? [String: Any])?["type"] as? String
        XCTAssertEqual(strangerToast, "warning")
        XCTAssertNotNil(coordinator.activeLaunchers[launcherID], "Stranger click must not consume owner's Launcher draft")

        // 4. Owner cascades `session_target` -> `"new_session"` -> card updates in-place with directory & session_name inputs
        let cascadeResp = await coordinator.handleInboundEvent(.cardAction(FeishuInboundCardAction(
            eventID: "evt_owner_cascade_new_session",
            openMessageID: launcherID,
            openChatID: "oc_other_group_99",
            operatorOpenID: "ou_owner_77",
            value: ["op": "launcher_select_session", "option": "new_session"]
        )))
        let cascadedCard = try XCTUnwrap((cascadeResp?["card"] as? [String: Any])?["data"] as? [String: Any])
        assertValidFeishuCard20Root(cascadedCard, cardName: "CascadedNewSessionLauncherCard", allowStandaloneButtons: true)
        let cascadedJSONText = String(decoding: try JSONSerialization.data(withJSONObject: cascadedCard), as: UTF8.self)
        XCTAssertTrue(cascadedJSONText.contains("custom_cwd"))
        XCTAssertTrue(cascadedJSONText.contains("session_name"))
        XCTAssertTrue(cascadedJSONText.contains("检查发布分支测试"), "Draft prompt must survive cascade refreshes")

        // 5. Owner picks `gpt-6.1-sol` + `xhigh` + `fast_mode = 1` and submits New Session (`release-audit`) in `baseDir.path`
        _ = await coordinator.handleInboundEvent(.cardAction(FeishuInboundCardAction(
            eventID: "evt_owner_select_codex_model",
            openMessageID: launcherID,
            openChatID: "oc_other_group_99",
            operatorOpenID: "ou_owner_77",
            value: ["op": "launcher_select_model", "option": "gpt-6.1-sol"]
        )))
        _ = await coordinator.handleInboundEvent(.cardAction(FeishuInboundCardAction(
            eventID: "evt_owner_submit_new_session",
            openMessageID: launcherID,
            openChatID: "oc_other_group_99",
            operatorOpenID: "ou_owner_77",
            value: ["op": "launcher_submit"],
            formValue: [
                "custom_cwd": baseDir.path,
                "session_name": "release-audit",
                "effort": "xhigh",
                "fast_mode": "1",
                "prompt": "检查发布分支测试"
            ]
        )))

        XCTAssertEqual(sessionStore.sessions.count, 2, "Must create a brand-new Fugue Session in WorkspaceSessionStore")
        let createdSession = try XCTUnwrap(sessionStore.sessions.last)
        XCTAssertEqual(createdSession.workspaceName, "release-audit")
        XCTAssertEqual(createdSession.tabs.count, 1)
        XCTAssertEqual(deliveredPrompts.count, 1)
        let extractedGroupCodex = try extractLaunchPromptFile(from: deliveredPrompts[0].text)
        XCTAssertEqual(
            extractedGroupCodex.prefix,
            #"codex -m gpt-6.1-sol -c 'model_reasoning_effort="xhigh"' -c 'service_tier="priority"' --"#
        )
        XCTAssertEqual(extractedGroupCodex.contents, "检查发布分支测试")

        let createdPaneID = deliveredPrompts[0].paneID
        let groupBinding = try XCTUnwrap(coordinator.boundTopics[createdPaneID])
        XCTAssertEqual(groupBinding.rootMessageID, launcherID)
        XCTAssertEqual(groupBinding.chatID, "oc_other_group_99")

        // 6. Owner replies inside the group topic (`om_root_1` in `oc_other_group_99`) -> delivers follow-up prompt cleanly
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_grp_thread_reply",
            messageID: "om_grp_reply_1",
            rootID: launcherID,
            parentID: groupBinding.streamingMessageID,
            chatID: "oc_other_group_99",
            chatType: "group",
            senderOpenID: "ou_owner_77",
            text: "顺便跑一下回归冒烟"
        )))
        XCTAssertEqual(deliveredPrompts.count, 2)
        XCTAssertEqual(deliveredPrompts[1].paneID, createdPaneID)
        XCTAssertEqual(deliveredPrompts[1].text, "顺便跑一下回归冒烟")
    }

    @MainActor
    func testResumedAgentAndRestoredPaneRevivePriorFeishuTopicWithoutDuplicate() async throws {
        let mockMessaging = MockFeishuMessaging()
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }

        // 1. Bind Pane 1 running conversation `claude:conv-restore-1` -> creates topic root `om_root_1`
        let pane1 = try XCTUnwrap(model.newTab(cwd: "/tmp", command: .testAgent()))
        pane1.title = "Claude Code"
        try await waitForProcess(in: pane1)

        var sessionKeysByPane: [UUID: String] = [pane1.id: "claude:conv-restore-1"]
        var screensByPane: [UUID: String] = [
            pane1.id: """
            > Fix web terminal split
            ⏺ Split screen parity is done.
            """
        ]
        var deliveredPrompts: [(UUID, String)] = []

        let prefs = FeishuBridgePreferences(
            enabled: true,
            appID: "cli_resume_test",
            appSecret: "sec_resume_test",
            targetID: "oc_resume_chat",
            receiveIDType: .chatID,
            domain: .feishu,
            autoBindAgentPanes: true,
            ownerOpenID: "ou_owner_1"
        )

        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: mockMessaging,
            modelsProvider: { [model] }
        )
        coordinator.terminalCaptureProvider = { screensByPane[$0.id] ?? "" }
        coordinator.sessionIdentityProvider = { sessionKeysByPane[$0.id] }
        coordinator.textDeliveryObserver = { paneID, text, _ in deliveredPrompts.append((paneID, text)) }
        coordinator.setPreferences(prefs)

        let rawBound1 = try await coordinator.syncPaneInternal(pane: pane1, in: model, force: true, allowCreateTopic: true)
        let bound1 = try XCTUnwrap(rawBound1)
        XCTAssertEqual(bound1.rootMessageID, "om_root_1")
        XCTAssertEqual(bound1.agentSessionKey, "claude:conv-restore-1")
        XCTAssertEqual(mockMessaging.postedCards.count, 1)

        // 2. Agent exits -> topic archived & marked exited (`om_root_1` in `exitedRootMessageIDs`)
        await coordinator.finalizeExitedTopic(paneID: pane1.id, livePane: pane1)
        XCTAssertNil(coordinator.boundTopics[pane1.id])
        XCTAssertTrue(coordinator.exitedRootMessageIDs.contains("om_root_1"))
        XCTAssertEqual(coordinator.archivedBindingsBySessionKey["claude:conv-restore-1"]?.rootMessageID, "om_root_1")

        // 3. User resumes the same conversation (`claude:conv-restore-1`) in Pane 2 -> revives `om_root_1` with 0 new root cards
        let pane2 = try XCTUnwrap(model.newTab(cwd: "/tmp", command: .testAgent()))
        pane2.title = "Claude Code"
        try await waitForProcess(in: pane2)
        sessionKeysByPane[pane2.id] = "claude:conv-restore-1"
        screensByPane[pane2.id] = """
        > Fix web terminal split
        ⏺ Split screen parity is done.
        """
        let replyCountBeforeRevive = mockMessaging.repliedCards.count

        let rawRevived2 = try await coordinator.syncPaneInternal(pane: pane2, in: model, force: true, allowCreateTopic: true)
        let revived2 = try XCTUnwrap(rawRevived2)
        XCTAssertEqual(revived2.rootMessageID, "om_root_1", "Resumed conversation must reuse prior Feishu topic")
        XCTAssertEqual(revived2.paneID, pane2.id)
        XCTAssertEqual(mockMessaging.postedCards.count, 1, "Must NOT post a duplicate topic card on resume")
        XCTAssertEqual(mockMessaging.repliedCards.count, replyCountBeforeRevive, "Must suppress old replayed history on revive")
        XCTAssertFalse(coordinator.exitedRootMessageIDs.contains("om_root_1"), "Revived root must be cleared from exited list")
        XCTAssertTrue(mockMessaging.patchedCards.contains { $0.messageID == "om_root_1" })

        // Inbound Feishu reply inside revived `om_root_1` delivers directly to Pane 2
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_revived_reply_1",
            messageID: "om_revived_in_1",
            rootID: "om_root_1",
            parentID: "om_root_1",
            chatID: "oc_resume_chat",
            chatType: "group",
            senderOpenID: "ou_owner_1",
            text: "继续检查测试"
        )))
        XCTAssertEqual(deliveredPrompts.count, 1)
        let firstDelivered = try XCTUnwrap(deliveredPrompts.first)
        XCTAssertEqual(firstDelivered.0, pane2.id)
        XCTAssertEqual(firstDelivered.1, "继续检查测试")

        // 4. Simulate Fugue quit & relaunch (brand-new model & coordinator sharing `defaults`) + restored Pane 3 before transcript FD opens
        coordinator.archiveActiveBindingsForShutdown()
        let relaunchedModel = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { relaunchedModel.closeAll() }

        let relaunchedCoordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: mockMessaging,
            modelsProvider: { [relaunchedModel] }
        )
        let pane3 = try XCTUnwrap(relaunchedModel.newTab(cwd: "/tmp", command: .testAgent()))
        pane3.title = "Claude Code"
        try await waitForProcess(in: pane3)
        pane3.restoredFromPaneID = pane2.id
        pane3.restoredAgentSessionKey = "claude:conv-restore-1"
        screensByPane[pane3.id] = "⏺ Resuming conversation..."
        // Simulate early startup before agent opens transcript FD (`sessionIdentityProvider` returns nil)
        relaunchedCoordinator.terminalCaptureProvider = { screensByPane[$0.id] ?? "" }
        relaunchedCoordinator.sessionIdentityProvider = { sessionKeysByPane[$0.id] }
        relaunchedCoordinator.setPreferences(prefs)

        let rawRevived3 = try await relaunchedCoordinator.syncPaneInternal(pane: pane3, in: relaunchedModel, force: true, allowCreateTopic: true)
        let revived3 = try XCTUnwrap(rawRevived3)
        XCTAssertEqual(revived3.rootMessageID, "om_root_1", "SessionRestore pane must immediately re-attach to prior topic")
        XCTAssertEqual(revived3.paneID, pane3.id)
        XCTAssertEqual(mockMessaging.postedCards.count, 1, "Relaunch restore must NOT create a second Feishu topic")
        XCTAssertNil(pane3.restoredFromPaneID, "Restore hint is consumed once attached")
        XCTAssertNil(pane3.restoredAgentSessionKey)

        // 5. A genuinely new conversation creates a brand-new topic (`om_root_2`)
        let pane4 = try XCTUnwrap(relaunchedModel.newTab(cwd: "/tmp", command: .testAgent()))
        pane4.title = "Claude Code"
        try await waitForProcess(in: pane4)
        sessionKeysByPane[pane4.id] = "claude:conv-brand-new-2"
        screensByPane[pane4.id] = "> Start new task"

        let rawBound4 = try await relaunchedCoordinator.syncPaneInternal(pane: pane4, in: relaunchedModel, force: true, allowCreateTopic: true)
        let bound4 = try XCTUnwrap(rawBound4)
        XCTAssertEqual(bound4.rootMessageID, "om_root_2")
        XCTAssertEqual(mockMessaging.postedCards.count, 2)

        // 6. Explicitly unbinding a pane prunes its archive so it does NOT auto-revive
        relaunchedCoordinator.unbindPane(pane4.id)
        XCTAssertNil(relaunchedCoordinator.archivedBindingsBySessionKey["claude:conv-brand-new-2"])
        let rawBound4Again = try await relaunchedCoordinator.syncPaneInternal(pane: pane4, in: relaunchedModel, force: true, allowCreateTopic: true)
        let bound4Again = try XCTUnwrap(rawBound4Again)
        XCTAssertEqual(bound4Again.rootMessageID, "om_root_3")
        XCTAssertEqual(mockMessaging.postedCards.count, 3)
    }

    @MainActor
    func testRevivedTopicSuppressesLateTrackAAndLateIdleTrackBHistoryReplay() async throws {
        let mockMessaging = MockFeishuMessaging()
        let prefs = FeishuBridgePreferences(
            enabled: true,
            appID: "cli_revive_replay",
            appSecret: "sec_revive_replay",
            targetID: "oc_revive_replay",
            receiveIDType: .chatID,
            domain: .feishu,
            autoBindAgentPanes: true,
            ownerOpenID: "ou_owner_1"
        )

        // 1. Original session before restart: bind Track A (`agy`) and Track B-only (`codex`) panes
        let modelBefore = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { modelBefore.closeAll() }
        let oldAgyPane = try XCTUnwrap(modelBefore.newTab(cwd: "/tmp", command: .testAgent("agy")))
        oldAgyPane.title = "Antigravity"
        try await waitForProcess(in: oldAgyPane)
        let oldCodexPane = try XCTUnwrap(modelBefore.newTab(cwd: "/tmp", command: .testAgent("codex")))
        oldCodexPane.title = "Codex"
        try await waitForProcess(in: oldCodexPane)

        var sessionKeys: [UUID: String] = [
            oldAgyPane.id: "antigravity:conv-old-tracka",
            oldCodexPane.id: "codex:conv-old-trackb"
        ]
        var screens: [UUID: String] = [
            oldAgyPane.id: "> Old prompt from yesterday\nOld finished reply from yesterday",
            oldCodexPane.id: "› Old codex prompt\n• Old codex reply"
        ]
        var trackALinesByPane: [UUID: [String]] = [:]

        let coordBefore = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: mockMessaging,
            modelsProvider: { [modelBefore] }
        )
        coordBefore.terminalCaptureProvider = { screens[$0.id] ?? "" }
        coordBefore.sessionIdentityProvider = { sessionKeys[$0.id] }
        coordBefore.trackAStreamLinesProvider = { trackALinesByPane[$0.id] }
        coordBefore.setPreferences(prefs)

        let rawBoundAgy = try await coordBefore.syncPaneInternal(pane: oldAgyPane, in: modelBefore, force: true, allowCreateTopic: true)
        let boundAgy = try XCTUnwrap(rawBoundAgy)
        let rawBoundCodex = try await coordBefore.syncPaneInternal(pane: oldCodexPane, in: modelBefore, force: true, allowCreateTopic: true)
        let boundCodex = try XCTUnwrap(rawBoundCodex)
        XCTAssertEqual(boundAgy.rootMessageID, "om_root_1")
        XCTAssertEqual(boundCodex.rootMessageID, "om_root_2")

        // Simulate app quit archiving active bindings
        coordBefore.archiveActiveBindingsForShutdown()

        // 2. Relaunch: revive both panes while agents are still booting (Track A = nil)
        let modelAfter = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { modelAfter.closeAll() }
        let newAgyPane = try XCTUnwrap(modelAfter.newTab(cwd: "/tmp", command: .testAgent("agy")))
        newAgyPane.title = "Antigravity"
        try await waitForProcess(in: newAgyPane)
        newAgyPane.restoredFromPaneID = oldAgyPane.id
        newAgyPane.restoredAgentSessionKey = "antigravity:conv-old-tracka"

        let newCodexPane = try XCTUnwrap(modelAfter.newTab(cwd: "/tmp", command: .testAgent("codex")))
        newCodexPane.title = "Codex"
        try await waitForProcess(in: newCodexPane)
        newCodexPane.restoredFromPaneID = oldCodexPane.id
        newCodexPane.restoredAgentSessionKey = "codex:conv-old-trackb"

        screens[newAgyPane.id] = "Antigravity CLI 1.5.6"
        screens[newCodexPane.id] = "OpenAI Codex (v0.167.1)"
        sessionKeys[newAgyPane.id] = "antigravity:conv-old-tracka"
        sessionKeys[newCodexPane.id] = "codex:conv-old-trackb"

        let coordAfter = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: mockMessaging,
            modelsProvider: { [modelAfter] }
        )
        coordAfter.terminalCaptureProvider = { screens[$0.id] ?? "" }
        coordAfter.sessionIdentityProvider = { sessionKeys[$0.id] }
        coordAfter.trackAStreamLinesProvider = { trackALinesByPane[$0.id] }
        coordAfter.setPreferences(prefs)

        let repliesBeforeRevive = mockMessaging.repliedCards.count
        let postsBeforeRevive = mockMessaging.postedCards.count

        let rawRevivedAgy = try await coordAfter.syncPaneInternal(pane: newAgyPane, in: modelAfter, force: true, allowCreateTopic: true)
        let revivedAgy = try XCTUnwrap(rawRevivedAgy)
        let rawRevivedCodex = try await coordAfter.syncPaneInternal(pane: newCodexPane, in: modelAfter, force: true, allowCreateTopic: true)
        let revivedCodex = try XCTUnwrap(rawRevivedCodex)
        XCTAssertEqual(revivedAgy.rootMessageID, "om_root_1")
        XCTAssertEqual(revivedCodex.rootMessageID, "om_root_2")
        XCTAssertEqual(mockMessaging.postedCards.count, postsBeforeRevive)
        XCTAssertEqual(mockMessaging.repliedCards.count, repliesBeforeRevive)

        // Subcase A1: Loading spinner during the 15s settle window without user interaction must NOT break out of settle
        screens[newAgyPane.id] = "Antigravity CLI 1.5.6\n⠋ Loading conversation..."
        _ = try await coordAfter.syncPaneInternal(pane: newAgyPane, in: modelAfter, force: false, allowCreateTopic: false)
        XCTAssertEqual(mockMessaging.repliedCards.count, repliesBeforeRevive, "Restore loading spinner must not post reply cards")

        // Subcase A2: 40 seconds later (`resumeSettleUntil` expired!), Track A finally loads old historical single-turn transcript
        coordAfter.topicStore.paneStates[newAgyPane.id]?.resumeSettleUntil = .distantPast
        screens[newAgyPane.id] = "Antigravity CLI 1.5.6"
        trackALinesByPane[newAgyPane.id] = [
            "› Old prompt from yesterday",
            "● Read(Sources/Fugue/TerminalPane.swift)",
            "Old finished reply from yesterday"
        ]
        _ = try await coordAfter.syncPaneInternal(pane: newAgyPane, in: modelAfter, force: false, allowCreateTopic: false)
        XCTAssertEqual(mockMessaging.repliedCards.count, repliesBeforeRevive, "Late Track A historical load after revive must be absorbed without posting reply cards")
        XCTAssertEqual(mockMessaging.postedCards.count, postsBeforeRevive)

        // Subcase A3: Genuine post-revive local turn streams ONLY the new turn (never replaying the old turn)
        newAgyPane.markDesktopInteraction()
        trackALinesByPane[newAgyPane.id] = [
            "› Old prompt from yesterday",
            "● Read(Sources/Fugue/TerminalPane.swift)",
            "Old finished reply from yesterday",
            "› Brand new prompt today",
            "Brand new answer today"
        ]
        _ = try await coordAfter.syncPaneInternal(pane: newAgyPane, in: modelAfter, force: true, allowCreateTopic: false)
        XCTAssertEqual(mockMessaging.repliedCards.count, repliesBeforeRevive + 1)
        let newAgyCardJSON = String(decoding: try XCTUnwrap(mockMessaging.repliedCards.last?.data), as: UTF8.self)
        XCTAssertTrue(newAgyCardJSON.contains("Brand new answer today"))
        XCTAssertFalse(newAgyCardJSON.contains("Old finished reply from yesterday"))

        // Subcase B: Late idle Track B historical screen dump after settle expires (no Track A, no user interaction) must also be suppressed
        let repliesBeforeCodexDump = mockMessaging.repliedCards.count
        coordAfter.topicStore.paneStates[newCodexPane.id]?.resumeSettleUntil = .distantPast
        screens[newCodexPane.id] = """
        OpenAI Codex (v0.167.1)
        › Old codex prompt
        • Old codex reply
        """
        _ = try await coordAfter.syncPaneInternal(pane: newCodexPane, in: modelAfter, force: false, allowCreateTopic: false)
        XCTAssertEqual(mockMessaging.repliedCards.count, repliesBeforeCodexDump, "Late idle Track B dump after revive must not replay old conversation")

        // Genuine local turn on revived Track B pane streams cleanly after desktop interaction
        newCodexPane.markDesktopInteraction()
        coordAfter.topicStore.paneStates[newCodexPane.id]?.resumeSettleUntil = .distantPast
        screens[newCodexPane.id] = """
        OpenAI Codex (v0.167.1)
        › Old codex prompt
        • Old codex reply
        › Fresh codex question
        • Fresh codex answer
        """
        _ = try await coordAfter.syncPaneInternal(pane: newCodexPane, in: modelAfter, force: true, allowCreateTopic: false)
        XCTAssertEqual(mockMessaging.repliedCards.count, repliesBeforeCodexDump + 1)
        let newCodexCardJSON = String(decoding: try XCTUnwrap(mockMessaging.repliedCards.last?.data), as: UTF8.self)
        XCTAssertTrue(newCodexCardJSON.contains("Fresh codex answer"))
        XCTAssertFalse(newCodexCardJSON.contains("Old codex reply"))
    }

    @MainActor
    func testReviveClearsStaleDeadBindingsAndProtectsLiveTopicFromStaleFinalize() async throws {
        let mockMessaging = MockFeishuMessaging()
        let prefs = FeishuBridgePreferences(
            enabled: true,
            appID: "cli_stale_cleanup",
            appSecret: "sec_stale_cleanup",
            targetID: "oc_stale_cleanup",
            receiveIDType: .chatID,
            domain: .feishu,
            autoBindAgentPanes: true,
            ownerOpenID: "ou_owner_1"
        )

        // 1. Original session binds pane1 -> `om_root_1`, then quits hitting the 1.5s shutdown deadline:
        //    `archiveActiveBindingsForShutdown()` saved the archive, while `boundTopics[pane1.id]` remained persisted!
        let modelBefore = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { modelBefore.closeAll() }
        let pane1 = try XCTUnwrap(modelBefore.newTab(cwd: "/tmp", command: .testAgent("agy")))
        pane1.title = "Antigravity"
        try await waitForProcess(in: pane1)

        var sessionKeys: [UUID: String] = [pane1.id: "antigravity:conv-stale-guard"]
        var screens: [UUID: String] = [pane1.id: "> Initial task\nDone."]

        let coordBefore = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: mockMessaging,
            modelsProvider: { [modelBefore] }
        )
        coordBefore.terminalCaptureProvider = { screens[$0.id] ?? "" }
        coordBefore.sessionIdentityProvider = { sessionKeys[$0.id] }
        coordBefore.setPreferences(prefs)

        let rawBound1 = try await coordBefore.syncPaneInternal(pane: pane1, in: modelBefore, force: true, allowCreateTopic: true)
        let bound1 = try XCTUnwrap(rawBound1)
        XCTAssertEqual(bound1.rootMessageID, "om_root_1")

        // Archive for shutdown WITHOUT finalizing/removing `boundTopics[pane1.id]` (simulates 1.5s deadline truncation)
        coordBefore.archiveActiveBindingsForShutdown()
        coordBefore.topicStore.persistBindings(immediate: true)
        XCTAssertNotNil(coordBefore.boundTopics[pane1.id])

        // 2. Relaunch: `boundTopics` reloads dead `pane1.id`, while live `pane2` revives `om_root_1` from archive
        let modelAfter = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { modelAfter.closeAll() }
        let pane2 = try XCTUnwrap(modelAfter.newTab(cwd: "/tmp", command: .testAgent("agy")))
        pane2.title = "Antigravity"
        try await waitForProcess(in: pane2)
        pane2.restoredFromPaneID = pane1.id
        pane2.restoredAgentSessionKey = "antigravity:conv-stale-guard"
        screens[pane2.id] = "Antigravity CLI 1.5.6"
        sessionKeys[pane2.id] = "antigravity:conv-stale-guard"

        let coordAfter = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: mockMessaging,
            modelsProvider: { [modelAfter] }
        )
        coordAfter.terminalCaptureProvider = { screens[$0.id] ?? "" }
        coordAfter.sessionIdentityProvider = { sessionKeys[$0.id] }
        coordAfter.setPreferences(prefs)

        XCTAssertNotNil(coordAfter.boundTopics[pane1.id], "Precondition: dead pane1 binding loaded from defaults")

        let rawRevived2 = try await coordAfter.syncPaneInternal(pane: pane2, in: modelAfter, force: true, allowCreateTopic: true)
        let revived2 = try XCTUnwrap(rawRevived2)
        XCTAssertEqual(revived2.rootMessageID, "om_root_1")
        XCTAssertNil(coordAfter.boundTopics[pane1.id], "Reviving from archive must immediately clear stale dead binding sharing the same rootMessageID")
        XCTAssertEqual(coordAfter.boundTopics[pane2.id]?.rootMessageID, "om_root_1")

        // Running the streaming tick loop must NOT mark `om_root_1` exited
        let patchesBeforeTick = mockMessaging.patchedCards.count
        await coordAfter.tickStreamingLoop()
        XCTAssertFalse(coordAfter.exitedRootMessageIDs.contains("om_root_1"))
        XCTAssertEqual(coordAfter.boundTopics[pane2.id]?.rootMessageID, "om_root_1")
        let exitPatchesAfterTick = mockMessaging.patchedCards.dropFirst(patchesBeforeTick).filter {
            String(decoding: $0.data, as: UTF8.self).contains("已退出") || String(decoding: $0.data, as: UTF8.self).contains("Exited")
        }
        XCTAssertTrue(exitPatchesAfterTick.isEmpty)

        // 3. Defense-in-depth: even if `finalizeExitedTopic` is called directly for a dead pane sharing a live root,
        //    it must clean up locally without patching `.exited`, recording exited root IDs, or re-archiving over the live pane.
        let deadDupPaneID = UUID()
        var dupBinding = revived2
        dupBinding.paneID = deadDupPaneID
        coordAfter.topicStore.setBinding(dupBinding, for: deadDupPaneID)

        let patchesBeforeDupFinalize = mockMessaging.patchedCards.count
        await coordAfter.finalizeExitedTopic(paneID: deadDupPaneID, livePane: nil)
        XCTAssertNil(coordAfter.boundTopics[deadDupPaneID])
        XCTAssertEqual(coordAfter.boundTopics[pane2.id]?.rootMessageID, "om_root_1", "Live pane binding must stay intact")
        XCTAssertFalse(coordAfter.exitedRootMessageIDs.contains("om_root_1"), "Live root must NOT be recorded as exited")
        XCTAssertNil(coordAfter.archivedBindingsBySessionKey["antigravity:conv-stale-guard"], "Live root must NOT be re-archived by dead duplicate finalize")
        XCTAssertEqual(mockMessaging.patchedCards.count, patchesBeforeDupFinalize, "Dead duplicate finalize must NOT patch live Feishu cards to exited")
    }

    func testFeishuBridgePreferencesIgnoresRemovedLegacyStreamKeys() throws {
        let legacyJSON = """
        {
            "format": "fugue-feishu-bridge-v1",
            "enabled": true,
            "appID": "cli_legacy",
            "targetID": "oc_legacy",
            "streamTranscript": false,
            "streamViewport": false,
            "autoBindAgentPanes": false
        }
        """
        let decoded = try JSONDecoder().decode(FeishuBridgePreferences.self, from: Data(legacyJSON.utf8))
        XCTAssertTrue(decoded.enabled)
        XCTAssertEqual(decoded.appID, "cli_legacy")
        XCTAssertEqual(decoded.targetID, "oc_legacy")
        XCTAssertFalse(decoded.autoBindAgentPanes)
        XCTAssertNil(decoded.json["streamTranscript"])
        XCTAssertNil(decoded.json["streamViewport"])
    }

}
