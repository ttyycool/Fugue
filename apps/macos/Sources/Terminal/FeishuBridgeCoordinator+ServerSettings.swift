import Foundation

/// The Feishu settings kept by fugue-server (`settings_events.v1`).
///
/// With such a server the server's copy is the one copy every client edits (this app, Fugue
/// Deck, the menu-bar helper). This app's preferences become a cache of it:
/// - on connecting, the app takes the server's values; it hands over its own only while the
///   server has none (`feishu.get_config` `saved: false`), or the sections an older client never
///   sent (`bridge`, `schedule`), plus the interface language its cards use;
/// - a change made in this app's Settings goes to the server as a three-way merge: only the
///   fields the user changed here replace the server's, so a change another client made meanwhile
///   is kept;
/// - `settings.changed` (`feishu`, `relay`, `webshell`, `feishu_schedules`, `feishu_grants`,
///   `feishu_routes`) makes
///   the app read the area again at once and show it, without sending it back.
/// An older server keeps the old behaviour: the app's settings are sent on every connection.
extension FeishuBridgeCoordinator {
    /// Reads and writes of the server's Feishu settings, in the order they were asked for: a
    /// change made here reaches the server before a later read can bring an older copy back.
    static let serverSettingsQueue = DispatchQueue(label: "fugue.feishu.server-settings", qos: .userInitiated)

    // MARK: - Connecting

    /// Once per connection (and when the credentials change): the server's settings become this
    /// app's, or this app's become the server's while it has none.
    func reconcileFeishuConfigWithServer(client: FugueServerClient) {
        let mine = Self.feishuConfigObject(makeServerFeishuConfig(preferences))
        guard client.supportsSettingsEvents else {
            // An older server: the app's settings win, as before.
            pendingServerFeishuPushes += 1
            Self.serverSettingsQueue.async { [weak self] in
                let status = try? client.feishuSetConfigObject(mine)
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.pendingServerFeishuPushes -= 1
                    if let status { self.applyServerFeishuStatus(status) }
                }
            }
            return
        }
        Self.serverSettingsQueue.async { [weak self] in
            guard let theirs = try? client.feishuGetConfigObject() else { return }
            var current = theirs
            var status: ServerFeishuStatusDTO?
            if let handover = Self.serverFeishuHandover(mine: mine, theirs: theirs) {
                status = try? client.feishuSetConfigObject(handover)
                current = (try? client.feishuGetConfigObject()) ?? handover
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.adoptServerFeishuConfig(current)
                if let status { self.applyServerFeishuStatus(status) }
            }
        }
    }

    /// What to send a server on connecting, nil for nothing: everything while it has no settings
    /// of its own; else its settings with the sections it lacks and this app's language.
    nonisolated static func serverFeishuHandover(mine: [String: Any], theirs: [String: Any]) -> [String: Any]? {
        guard theirs["saved"] as? Bool == true else { return mine }
        var patch = theirs
        var changed = false
        for section in ["bridge", "schedule"] where !(theirs[section] is [String: Any]) {
            if let value = mine[section] {
                patch[section] = value
                changed = true
            }
        }
        // Bridge preferences added since the server got its `bridge` (an older client sent it, or
        // the setting only moved to the server later): this app's value goes over once; from then
        // on the server's copy is the one.
        if var theirBridge = theirs["bridge"] as? [String: Any], let myBridge = mine["bridge"] as? [String: Any] {
            var added = false
            for (key, value) in myBridge where theirBridge[key] == nil {
                theirBridge[key] = value
                added = true
            }
            if added {
                patch["bridge"] = theirBridge
                changed = true
            }
        }
        if let language = mine["language"] as? String, theirs["language"] as? String != language {
            patch["language"] = language
            changed = true
        }
        return changed ? withoutRelay(patch) : nil
    }

    // MARK: - Changes made here

    /// A change made in this app's Settings: the fields it changed go to the server, merged into
    /// the server's current settings.
    func pushFeishuPreferenceChange(from old: FeishuBridgePreferences, to new: FeishuBridgePreferences, client: FugueServerClient) {
        let base = Self.feishuConfigObject(makeServerFeishuConfig(old))
        let mine = Self.feishuConfigObject(makeServerFeishuConfig(new))
        guard !Self.jsonEqual(base, mine) else { return }
        let merges = client.supportsSettingsEvents
        pendingServerFeishuPushes += 1
        let patches = merges && client.supportsFeishuConfigPatch
        Self.serverSettingsQueue.async { [weak self] in
            let status: ServerFeishuStatusDTO?
            if patches {
                // The server merges only the fields changed here into what it has now.
                status = try? client.feishuUpdateConfig(patch: Self.feishuConfigPatch(base: base, mine: mine))
            } else {
                var next = mine
                if merges, let theirs = try? client.feishuGetConfigObject() {
                    next = Self.withoutRelay(Self.mergeServerFeishuConfig(base: base, mine: mine, theirs: theirs))
                }
                status = try? client.feishuSetConfigObject(next)
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.pendingServerFeishuPushes -= 1
                if let status { self.applyServerFeishuStatus(status) }
            }
        }
    }

    /// `theirs` with every field that differs between `base` and `mine` taken from `mine`
    /// (objects field by field, so a change to one bridge preference keeps the others).
    nonisolated static func mergeServerFeishuConfig(base: [String: Any], mine: [String: Any], theirs: [String: Any]) -> [String: Any] {
        var result = theirs
        result.removeValue(forKey: "saved")
        for key in Set(base.keys).union(mine.keys) where !jsonEqual(base[key], mine[key]) {
            if let b = base[key] as? [String: Any], let m = mine[key] as? [String: Any], let t = theirs[key] as? [String: Any] {
                result[key] = mergeServerFeishuConfig(base: b, mine: m, theirs: t)
            } else {
                result[key] = mine[key]
            }
        }
        return result
    }

    /// The fields that differ between `base` and `mine`, as `feishu.update_config` takes them:
    /// `bridge` and `schedule` field by field (a field gone from `mine` is null, which removes
    /// it); the relay fields are left out (the relay is `server.set_config`'s).
    nonisolated static func feishuConfigPatch(base: [String: Any], mine: [String: Any]) -> [String: Any] {
        var patch: [String: Any] = [:]
        for key in Set(base.keys).union(mine.keys) where key != "saved" && !key.hasPrefix("web_terminal_relay_") {
            guard !jsonEqual(base[key], mine[key]) else { continue }
            if (key == "bridge" || key == "schedule"), let b = base[key] as? [String: Any], let m = mine[key] as? [String: Any] {
                var section: [String: Any] = [:]
                for field in Set(b.keys).union(m.keys) where !jsonEqual(b[field], m[field]) {
                    section[field] = m[field] ?? NSNull()
                }
                patch[key] = section
            } else {
                patch[key] = mine[key] ?? NSNull()
            }
        }
        return patch
    }

    // MARK: - Following the server

    /// Follows `settings.changed` of this app's server from now on (idempotent).
    func followServerSettings() {
        FugueServerSettingsEvents.shared.start()
        guard serverSettingsObservation == nil else { return }
        serverSettingsObservation = NotificationCenter.default.addObserver(
            forName: FugueServerSettingsEvents.didChangeNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let client = note.object as? FugueServerClient,
                  let change = FugueServerSettingsEvents.change(in: note) else { return }
            MainActor.assumeIsolated { self?.serverSettingsDidChange(change, client: client) }
        }
    }

    /// One `settings.changed` of `client`: the area is read again and shown here.
    func serverSettingsDidChange(_ change: ServerSettingsChange, client: FugueServerClient) {
        guard client === FugueServerRuntime.shared, client.isConnected else { return }
        switch change.area {
        case ServerSettingsChange.feishu:
            refreshServerFeishuConfig(client: client)
        case ServerSettingsChange.relay:
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let reply = try? client.serverGetConfig() else { return }
                DispatchQueue.main.async { self?.adoptServerRelay(reply.config) }
            }
        case ServerSettingsChange.webShell:
            refreshServerWebShellStatus(client: client)
        case ServerSettingsChange.feishuSchedules:
            if let client = serverScheduleClient { refreshServerSchedules(client: client) }
        case ServerSettingsChange.feishuGrants:
            if let client = serverGrantsClient { refreshServerGrants(client: client) }
        case ServerSettingsChange.feishuRoutes:
            if let client = serverRoutesClient { refreshServerRoutes(client: client) }
            if let client = serverGroupsClient { refreshServerGroups(client: client) }
        default:
            break
        }
    }

    /// Reads the server's Feishu settings and status again and shows them.
    func refreshServerFeishuConfig(client: FugueServerClient) {
        Self.serverSettingsQueue.async { [weak self] in
            guard let config = try? client.feishuGetConfigObject() else { return }
            let status = try? client.feishuStatus()
            DispatchQueue.main.async {
                guard let self else { return }
                self.adoptServerFeishuConfig(config)
                if let status { self.applyServerFeishuStatus(status) }
            }
        }
    }

    /// The server's settings into the preferences, shown and saved here, never sent back. Not
    /// while a change made here is on its way (its own `settings.changed` brings it back).
    func adoptServerFeishuConfig(_ config: [String: Any]) {
        guard pendingServerFeishuPushes == 0 else { return }
        let next = Self.preferences(preferences, adoptingServerFeishuConfig: config)
        guard next != preferences else { return }
        adoptingServerSettings = true
        setPreferences(next)
        adoptingServerSettings = false
    }

    // MARK: - Mapping

    /// `dto` as the JSON object `feishu.set_config` takes.
    nonisolated static func feishuConfigObject(_ dto: ServerFeishuConfigDTO) -> [String: Any] {
        guard let data = try? JSONEncoder().encode(dto),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [:] }
        return object
    }

    /// The relay is the server's own setting (`server.set_config`): an empty host in the Feishu
    /// settings leaves it alone.
    nonisolated static func withoutRelay(_ config: [String: Any]) -> [String: Any] {
        var out = config
        out.removeValue(forKey: "saved")
        out["web_terminal_relay_enabled"] = false
        out["web_terminal_relay_host"] = ""
        out["web_terminal_relay_port"] = FeishuWebTerminalRelayEndpoint.defaultRelayPort
        return out
    }

    nonisolated static func jsonEqual(_ a: Any?, _ b: Any?) -> Bool {
        switch (a, b) {
        case (nil, nil): return true
        case (nil, _), (_, nil): return false
        case let (a as NSNull, b): return b is NSNull || (a as AnyObject).isEqual(b)
        case let (a?, b?): return (a as AnyObject).isEqual(b as AnyObject)
        }
    }

    /// `prefs` with the server's settings (`feishu.get_config`) in place of its own. Fields the
    /// server does not send stay as they are; so do the relay (the server's configuration, shown
    /// by `adoptServerRelay`), the collaborator grants (`feishu.grants.*`) and the language (this
    /// app's interface).
    nonisolated static func preferences(_ prefs: FeishuBridgePreferences, adoptingServerFeishuConfig cfg: [String: Any]) -> FeishuBridgePreferences {
        var next = prefs
        func bool(_ object: [String: Any], _ key: String) -> Bool? { (object[key] as? NSNumber)?.boolValue }
        func string(_ object: [String: Any], _ key: String) -> String? { object[key] as? String }
        func int(_ object: [String: Any], _ key: String) -> Int? { (object[key] as? NSNumber)?.intValue }
        func double(_ object: [String: Any], _ key: String) -> Double? { (object[key] as? NSNumber)?.doubleValue }

        if let v = bool(cfg, "enabled") { next.enabled = v }
        if let v = string(cfg, "domain") { next.domain = v == "lark" ? .lark : .feishu }
        // The server keeps trimmed values: an untrimmed copy here that means the same stays.
        if let v = string(cfg, "app_id"), v != next.trimmedAppID { next.appID = v }
        if let v = string(cfg, "app_secret"), v != next.trimmedAppSecret { next.appSecret = v }
        if let v = string(cfg, "receive_id"), v != next.trimmedTargetID { next.targetID = v }
        if let v = string(cfg, "receive_id_type").flatMap(FeishuReceiveIDType.init(rawValue:)) { next.receiveIDType = v }
        // The owner this app sends is the effective one (the target when it is a person): keep an
        // owner derived from the target derived.
        if let v = string(cfg, "owner_open_id"), v != next.trimmedOwnerOpenID { next.ownerOpenID = v }
        if let v = bool(cfg, "show_thinking") { next.showThinkingProcess = v }
        if let v = bool(cfg, "show_tools") { next.showToolCalls = v }

        if let b = cfg["bridge"] as? [String: Any] {
            if let v = bool(b, "auto_bind_agent_panes") { next.autoBindAgentPanes = v }
            if let v = bool(b, "allow_inbound_control") { next.allowInboundControl = v }
            if let v = string(b, "default_launcher_agent"), !v.isEmpty { next.defaultLauncherAgent = v }
            if let v = bool(b, "allow_guest_read_only_web_terminal") { next.allowGuestReadOnlyWebTerminal = v }
            if let v = string(b, "group_session_layout").flatMap(FeishuSessionLayout.init(rawValue:)) { next.groupSessionLayout = v }
            if let v = bool(b, "group_mention_free") { next.groupMentionFree = v }
            if let v = bool(b, "repost_finished_turn_cards") { next.repostFinishedTurnCards = v }
            if let v = string(b, "card_footer_extension_command") { next.cardFooterExtensionCommand = v }
            if let v = int(b, "card_footer_extension_refresh_seconds") { next.cardFooterExtensionRefreshSeconds = v }
            if let v = int(b, "user_oauth_callback_port") { next.userOAuthCallbackPort = v }
        }

        if let s = cfg["schedule"] as? [String: Any] {
            if let v = string(s, "default_target").flatMap({ FeishuScheduleTarget.parse($0, allowInherit: false) }) {
                next.scheduleDefaultTarget = v
            }
            if let v = string(s, "default_title_template") { next.scheduleDefaultTitleTemplate = v }
            if s.keys.contains("default_time_zone") {
                next.scheduleDefaultTimeZone = string(s, "default_time_zone").flatMap { $0.isEmpty ? nil : $0 }
            }
            if let v = double(s, "tab_idle_close_hours") { next.scheduleTabIdleCloseHours = v }
            if let v = double(s, "max_run_hours") { next.scheduleMaxRunHours = v }
            if let v = int(s, "failure_alert_threshold") { next.scheduleFailureAlertThreshold = v }
            if let v = bool(s, "calendar_auto_update") { next.scheduleCalendarAutoUpdate = v }
            if let v = bool(s, "use_dedicated_workspace") { next.scheduleUseDedicatedWorkspace = v }
            if let v = string(s, "workspace_name"), v != next.resolvedScheduleWorkspaceName { next.scheduleWorkspaceName = v }
        }
        return next
    }
}
