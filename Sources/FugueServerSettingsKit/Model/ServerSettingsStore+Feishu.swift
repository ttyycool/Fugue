import Foundation

/// The Feishu user OAuth hosted by the server, as `fugue feishu auth status` reports it: never the
/// tokens, only who authorized, how many scopes and when the tokens expire.
public struct FeishuUserOAuthStatus: Equatable, Sendable {
    public var authorized: Bool
    public var redirectURI: String
    public var user: String?
    public var scopeCount: Int
    public var expiresAt: Date?
    public var refreshExpiresAt: Date?

    public init(authorized: Bool, redirectURI: String = "", user: String? = nil,
                scopeCount: Int = 0, expiresAt: Date? = nil, refreshExpiresAt: Date? = nil) {
        self.authorized = authorized
        self.redirectURI = redirectURI
        self.user = user
        self.scopeCount = scopeCount
        self.expiresAt = expiresAt
        self.refreshExpiresAt = refreshExpiresAt
    }

    /// `reply` of `feishu.cli {subcommand: auth, args: {auth_action: status}}`.
    public init(reply: [String: Any]) {
        let account = reply["account"] as? [String: Any]
        let iso = ISO8601DateFormatter()
        func date(_ key: String) -> Date? { (account?[key] as? String).flatMap(iso.date(from:)) }
        let accountActive = (account?["access_valid"] as? Bool) == true || (account?["refreshable"] as? Bool) == true
        authorized = (reply["authorized"] as? Bool) ?? accountActive
        redirectURI = reply["redirect_uri"] as? String ?? ""
        user = (account?["user_name"] as? String) ?? (account?["open_id"] as? String)
        scopeCount = (account?["granted_scopes_count"] as? NSNumber)?.intValue ?? (account?["granted_scopes"] as? [Any])?.count ?? 0
        expiresAt = date("expires_at")
        refreshExpiresAt = date("refresh_expires_at")
    }
}

/// What an OAuth action from Settings did, worded as the Terminal's Settings word it.
public struct FeishuUserOAuthFeedback: Equatable, Sendable {
    public var message: String
    public var isError: Bool
}

/// `feishu.permissions.audit`: the bot's granted permissions against the ones Fugue needs.
public struct FeishuPermissionAudit: Equatable, Sendable {
    /// `complete`, `missing`, `needs_self_manage`, `unavailable` or `unconfigured`.
    public var status: String
    public var requiredCount: Int
    public var grantedCount: Int
    public var missing: [String]
    public var detail: String?

    public init(status: String, requiredCount: Int = 0, grantedCount: Int = 0, missing: [String] = [], detail: String? = nil) {
        self.status = status
        self.requiredCount = requiredCount
        self.grantedCount = grantedCount
        self.missing = missing
        self.detail = detail
    }

    public init(reply: [String: Any]) {
        status = reply["status"] as? String ?? "unavailable"
        requiredCount = (reply["required_count"] as? NSNumber)?.intValue ?? 0
        grantedCount = (reply["granted_count"] as? NSNumber)?.intValue ?? 0
        missing = reply["missing"] as? [String] ?? []
        detail = reply["detail"] as? String
    }

    /// Something to grant: missing scopes, or ones that cannot be read until self-manage is.
    public var needsAttention: Bool { status == "missing" || status == "needs_self_manage" }

    /// The line under "Bot Permissions", as the Terminal's Settings say it.
    public var summary: String {
        switch status {
        case "complete":
            return SL(format: "All %d required permissions enabled (including @-free group thread replies and images)", grantedCount)
        case "missing":
            return SL(format: "%d permission(s) missing. Scan to grant them or open in Feishu Console.", missing.count)
        case "needs_self_manage":
            return SL("Cannot read granted permissions automatically yet. Scan once to add missing permissions (including @-free group replies).")
        case "unconfigured":
            return SL("Check granted permissions or add missing ones in one scan")
        default:
            let text = detail?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return text.isEmpty ? SL("Could not verify bot permissions.") : text
        }
    }

    /// The scopes the one-scan grant asks for: the missing ones when known, else every one.
    public var scopesToRequest: [String]? { status == "missing" && !missing.isEmpty ? missing : nil }
}

/// The Feishu console pages a missing permission links to, and what each permission is for
/// (`FeishuSetupPlan.scopeDescription` / `scopeDeepLinkURL` in the Terminal).
public enum FeishuScopes {
    public static func description(_ scope: String) -> String {
        switch scope {
        case "application:application:self_manage": return SL("Read app granted permissions automatically")
        case "im:message.group_msg": return SL("Read all group messages (@-free replies in bound threads)")
        case "im:resource": return SL("Download images and media from messages")
        case "im:message": return SL("Send and receive messages")
        case "im:message:send_as_bot": return SL("Send cards and replies as bot")
        case "im:message:readonly": return SL("Read quoted and forwarded messages")
        case "im:message.p2p_msg:readonly": return SL("Receive direct messages")
        case "im:message.group_at_msg:readonly": return SL("Receive @bot mentions in group chats")
        case "im:message.reactions:write_only": return SL("Add typing and completion emoji reactions")
        case "im:message.urgent": return SL("Send urgent turn notifications")
        case "im:chat:read": return SL("Discover joined group chats")
        default: return scope
        }
    }

    /// The tenant scopes Fugue's bot needs (`FeishuSetupPlan.requiredScopes` in the Terminal;
    /// `ServerSettingsDriftTests` keeps the two lists equal).
    public static let required: [String] = [
        "application:application:self_manage",
        "im:message",
        "im:message:send_as_bot",
        "im:message:readonly",
        "im:message.p2p_msg:readonly",
        "im:message.group_at_msg:readonly",
        "im:message.group_msg",
        "im:message.reactions:write_only",
        "im:message.urgent",
        "im:resource",
        "im:chat:read",
        "im:chat:create",
        "im:chat:update",
        "im:chat:operate_as_owner",
    ]

    /// What "Copy Permissions JSON" copies: the payload of the console's permission import.
    public static var permissionImportJSON: String {
        let object: [String: Any] = ["scopes": ["tenant": required, "user": [String]()]]
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]),
              let string = String(data: data, encoding: .utf8) else { return "" }
        return string
    }

    /// The developer console's page of `appID` ("Open Console"); without one, the app list.
    public static func manageAppURL(domain: String, appID: String) -> URL? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = domain == "lark" ? "open.larksuite.com" : "open.feishu.cn"
        let app = appID.trimmingCharacters(in: .whitespacesAndNewlines)
        components.path = app.isEmpty ? "/app" : "/app/\(app)/auth"
        return components.url
    }

    /// The developer console's permission page for `scope` of `appID` (`domain` `feishu`/`lark`).
    public static func consoleURL(domain: String, appID: String, scope: String, user: Bool = false) -> URL? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = domain == "lark" ? "open.larksuite.com" : "open.feishu.cn"
        let app = appID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !app.isEmpty else {
            components.path = "/app"
            return components.url
        }
        components.path = "/app/\(app)/auth"
        components.queryItems = [
            URLQueryItem(name: "q", value: scope),
            URLQueryItem(name: "op_from", value: "openapi"),
            URLQueryItem(name: "token_type", value: user ? "user" : "tenant"),
        ]
        return components.url
    }
}

struct FeishuSendAsUserProviderDTO: Decodable, Identifiable, Sendable {
    let id: String
    let name: String
    let version: String?
    let description: String?
    let warning: String?
    let auth_methods: [String]?
    let supports_idempotency: Bool?
    let supports_personal_trigger: Bool?
    let valid: Bool
    let error: String?
}

struct PersonalSendLogin: Identifiable, Sendable {
    let loginID: String
    let qrContent: String
    let expiresAt: String
    let pollIntervalMs: Int
    let hint: String?
    let dmCardSent: Bool
    var id: String { loginID }

    init?(_ reply: [String: Any]) {
        guard reply["status"] as? String == "qr_required",
              let id = reply["login_id"] as? String, !id.isEmpty,
              let content = reply["qr_content"] as? String, (1...2048).contains(content.utf8.count),
              let expires = reply["expires_at"] as? String else { return nil }
        loginID = id
        qrContent = content
        expiresAt = expires
        pollIntervalMs = min(10_000, max(250, reply["poll_interval_ms"] as? Int ?? 2000))
        hint = reply["hint"] as? String
        dmCardSent = reply["dm_card_sent"] as? Bool == true
    }
}

extension ServerSettingsStore {
    func personalTriggerStatus() async throws -> PersonalTriggerStatus? {
        guard supports(ServerSettingsFeature.feishuPersonalTrigger) else { return nil }
        return try JSONDecoder().decode(PersonalTriggerStatus.self, from: await call("feishu.personal_trigger.status"))
    }

    func triggerAgentCatalog(_ agent: String) async throws -> TriggerAgent? {
        struct Reply: Decodable { let agents: [TriggerAgent] }
        let data = try await call("agent.catalog", ["agents": [agent], "models": true], timeout: 30)
        return try JSONDecoder().decode(Reply.self, from: data).agents.first { $0.id == agent }
    }

    func loadSendAsUserProviders() async throws -> [FeishuSendAsUserProviderDTO] {
        guard supports(ServerSettingsFeature.feishuSendAsUserPlugins) else { return [] }
        struct ListReply: Decodable { let providers: [FeishuSendAsUserProviderDTO] }
        let data = try await call("feishu.send_as_user.providers")
        return try JSONDecoder().decode(ListReply.self, from: data).providers
    }

    func pollPersonalSendLogin(_ loginID: String) async throws -> String {
        let reply = try await feishuAuthCLI(["action": "auth_poll", "login_id": loginID], subcommand: "user_send")
        return reply["status"] as? String ?? "failed"
    }

    func cancelPersonalSendLogin(_ loginID: String) async throws {
        _ = try await feishuAuthCLI(["action": "auth_cancel", "login_id": loginID], subcommand: "user_send")
    }

    // MARK: User OAuth

    /// `feishu.cli {subcommand: auth, args}` → its reply; a `failure` becomes the error.
    func feishuAuthCLI(_ args: [String: Any], subcommand: String = "auth") async throws -> [String: Any] {
        let data = try await call("feishu.cli", ["subcommand": subcommand, "args": args], timeout: 60)
        let object = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any]) ?? [:]
        if let failure = object["failure"] as? [String: Any] {
            throw ServerSettingsError.server(failure["message"] as? String ?? SL("Feishu request failed"))
        }
        return object["reply"] as? [String: Any] ?? [:]
    }

    func personalSendAuthorization(_ action: String, force: Bool = false, deliverDM: Bool = false,
                                   probe: Bool = false) async throws
        -> (account: FeishuUserOAuthStatus, audit: FeishuPermissionAudit?, consent: URL?, login: PersonalSendLogin?, statusNote: String?) {
        var args: [String: Any] = ["action": "auth_" + action, "force": force]
        if action == "status" { args["probe"] = probe }
        if deliverDM { args["deliver_dm"] = true }
        let reply = try await feishuAuthCLI(args, subcommand: "user_send")
        let audit = (reply["user_scopes"] as? [String: Any]).map(FeishuPermissionAudit.init(reply:))
        let consent = (reply["auth_url"] as? String).flatMap(URL.init(string:))
        var summary = FeishuUserOAuthStatus(reply: reply)
        if let account = reply["account"] as? [String: Any], let id = account["account_id"] as? String {
            summary.user = [account["display_name"] as? String, account["company"] as? String, id]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        }
        var notes: [String] = []
        for field in ["transient_error", "detail"] {
            if let text = (reply[field] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !text.isEmpty, !notes.contains(text) {
                notes.append(text)
            }
        }
        return (summary, audit, consent, PersonalSendLogin(reply), notes.isEmpty ? nil : notes.joined(separator: "\n"))
    }

    /// Reads the user OAuth the server hosts (only with a bot).
    public func reloadUserOAuth() async {
        guard supports(ServerSettingsFeature.feishuOAuth), feishuConfig?.hasCredentials == true else {
            if userOAuth != nil { userOAuth = nil }
            return
        }
        if let reply = try? await feishuAuthCLI(["auth_action": "status"]) {
            userOAuth = FeishuUserOAuthStatus(reply: reply)
        }
    }

    /// Authorize / Re-authorize (`login`, opening `auth_url` when Feishu asks for consent),
    /// Refresh (`refresh`) or Revoke (`revoke`), as the Terminal's Settings do them.
    public func userOAuthAction(_ action: String, force: Bool = false, open: (URL) -> Void) async -> FeishuUserOAuthFeedback {
        var args: [String: Any] = ["auth_action": action]
        if force { args["force"] = true }
        let feedback: FeishuUserOAuthFeedback
        do {
            let reply = try await feishuAuthCLI(args)
            let status = FeishuUserOAuthStatus(reply: reply)
            let who = status.user ?? ""
            switch action {
            case "revoke":
                feedback = .init(message: (reply["revoked"] as? Bool) == true
                    ? SL("Revoked your stored Feishu user OAuth token.") : SL("No stored Feishu user OAuth token was found."), isError: false)
            case "refresh":
                feedback = .init(message: SL(format: "Refreshed user OAuth for %@ (%d scopes).", who, status.scopeCount), isError: false)
            default:
                switch reply["status"] as? String {
                case "authorization_required":
                    if let raw = reply["auth_url"] as? String, let url = URL(string: raw) { open(url) }
                    feedback = .init(message: SL("Opened Feishu authorization in your browser. Complete consent to finish."), isError: false)
                case "refreshed":
                    feedback = .init(message: SL(format: "Refreshed user OAuth for %@ (%d scopes).", who, status.scopeCount), isError: false)
                default:
                    feedback = .init(message: SL(format: "Reusing valid user OAuth for %@ (%d scopes).", who, status.scopeCount), isError: false)
                }
            }
        } catch {
            feedback = .init(message: error.localizedDescription, isError: true)
        }
        await reloadUserOAuth()
        return feedback
    }

    // MARK: Bot permissions

    /// Reads which permissions the bot has (`feishu.permissions.audit`).
    public func auditFeishuPermissions() async {
        guard supports(ServerSettingsFeature.feishuPermissions) else { return }
        auditingPermissions = true
        defer { auditingPermissions = false }
        do {
            let data = try await call("feishu.permissions.audit", timeout: 25)
            permissionAudit = FeishuPermissionAudit(reply: ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any]) ?? [:])
        } catch {
            permissionAudit = FeishuPermissionAudit(status: "unavailable", detail: error.localizedDescription)
        }
    }

    /// Starts the one-scan grant for this bot: the link to show as a QR code.
    public func beginPermissionTopUp() async throws -> (id: String, url: String, interval: Int) {
        guard let config = feishuConfig, config.hasCredentials else { throw ServerSettingsError.server(SL("Not connected")) }
        var params: [String: Any] = ["domain": config.domain, "existing_app_id": config.appID]
        if let scopes = permissionAudit?.scopesToRequest { params["scopes"] = scopes }
        let data = try await call("feishu.registration.begin", params, timeout: 25)
        let reply = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any]) ?? [:]
        guard let id = reply["registration_id"] as? String, let url = reply["verification_url"] as? String else {
            throw ServerSettingsError.badReply("feishu.registration.begin")
        }
        return (id, url, (reply["interval"] as? NSNumber)?.intValue ?? 5)
    }

    // MARK: Card footer script

    /// Runs the footer script once on the server's machine (`feishu.card_footer.test`): its
    /// segments, or nil when it failed (with the server's reason).
    public func testCardFooterScript(_ command: String) async -> (segments: [String]?, message: String?) {
        guard supports(ServerSettingsFeature.feishuCardFooterTest) else {
            return (nil, SL("This Fugue Server cannot test the script. Update it to test here."))
        }
        do {
            var params: [String: Any] = ["command": command]
            if let refresh = feishuConfig?.bridge["card_footer_extension_refresh_seconds"] { params["refresh_seconds"] = refresh }
            let data = try await call("feishu.card_footer.test", params, timeout: 30)
            let reply = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any]) ?? [:]
            if (reply["ok"] as? Bool) == true { return (reply["segments"] as? [String] ?? [], nil) }
            return (nil, reply["message"] as? String ?? SL("Script failed or timed out."))
        } catch {
            return (nil, error.localizedDescription)
        }
    }

    // MARK: Work calendars

    /// Reads the work calendars (`schedule.calendars`); `refresh` checks for a newer China
    /// calendar first (Settings' Check Now).
    public func reloadWorkCalendars(refresh: Bool = false) async {
        guard supports(ServerSettingsFeature.feishuSchedules) else { return }
        var args: [String: Any] = [:]
        if refresh { args["refresh"] = true }
        guard let data = try? await call("feishu.schedule.cli", ["subcommand": "schedule.calendars", "args": args], timeout: refresh ? 30 : 10),
              let reply = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        workCalendars = (reply["calendars"] as? [[String: Any]] ?? []).compactMap { item in
            guard let id = item["id"] as? String else { return nil }
            return WorkCalendarDTO(id: id, label: item["label"] as? String ?? id, error: item["error"] as? String,
                                   todayStatus: item["status"] as? String, todayReason: item["reason"] as? String,
                                   todayDate: item["date"] as? String)
        }
        if let auto = reply["auto_update"] as? [String: Any] { calendarAutoUpdate = WorkCalendarAutoUpdateDTO(raw: auto) }
        await reloadExpiredTaskCalendars()
    }

    /// Reads which tasks follow a work calendar that no longer covers their runs
    /// (`fugue feishu schedule list`, `calendar_expired`): the server decides it from today and
    /// from the task's next run, as the Terminal does.
    func reloadExpiredTaskCalendars() async {
        guard let data = try? await call("feishu.schedule.cli", ["subcommand": "schedule.list", "args": [String: Any]()]),
              let reply = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let tasks = reply["tasks"] as? [[String: Any]] else { return }
        expiredCalendarTaskIDs = Set(tasks.compactMap { ($0["calendar_expired"] as? Bool) == true ? $0["id"] as? String : nil })
    }

    // MARK: Chats, runs and the Terminal's wording of the bot's state

    /// Reads the group chats the bot is in (`fugue feishu chats`), for the target pickers.
    public func refreshFeishuChats() async {
        guard feishuConfig?.hasCredentials == true,
              let data = try? await call("feishu.cli", ["subcommand": "chats", "args": [String: Any]()], timeout: 20),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let reply = object["reply"] as? [String: Any] ?? (object["chats"] != nil ? object : nil) else { return }
        feishuChats = (reply["chats"] as? [[String: Any]] ?? []).compactMap { row in
            guard let id = row["chat_id"] as? String, !id.isEmpty else { return nil }
            return FeishuChatDTO(id: id, name: row["name"] as? String ?? "")
        }
    }

    /// A task's recent runs, newest first (`fugue feishu schedule runs`).
    public func scheduledTaskRuns(id: String, limit: Int = 50) async -> [ScheduleRunDTO] {
        await readScheduledTaskRuns(id: id, limit: limit) ?? []
    }

    /// A task's recent runs, or nil when the server did not answer: a list that is read again
    /// while it is shown keeps what it has then.
    public func readScheduledTaskRuns(id: String, limit: Int = 50) async -> [ScheduleRunDTO]? {
        guard let data = try? await call("feishu.schedule.cli", ["subcommand": "schedule.runs", "args": ["id": id, "limit": limit]]),
              let reply = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        return (reply["runs"] as? [[String: Any]] ?? []).map(ScheduleRunDTO.init(raw:))
    }

    /// Sets where the bot writes, as the Terminal's Target Chat ID field does: empty clears it, a
    /// group's `oc_…` or a person's `ou_…` is taken, anything else is refused with the Terminal's
    /// message (returned; nil when it was applied).
    public func setFeishuTarget(_ raw: String) async -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            await patchFeishu(["receive_id": "", "receive_id_type": "open_id"])
            return errors[.feishu]
        }
        let valid = trimmed.count >= 4 && trimmed.count <= 128
            && trimmed.allSatisfy { $0.isASCII && !$0.isWhitespace && !$0.isNewline }
            && (trimmed.hasPrefix("oc_") || trimmed.hasPrefix("ou_"))
        guard valid else { return SL("Enter a valid Feishu Chat ID (oc_…) or Open ID (ou_…), or leave empty to pair via DM.") }
        await patchFeishu(["receive_id": trimmed, "receive_id_type": trimmed.hasPrefix("oc_") ? "chat_id" : "open_id"])
        return errors[.feishu]
    }
}

/// A group chat the bot is in.
public struct FeishuChatDTO: Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
    /// "Name (oc_…)", or the id alone.
    public var displayLabel: String { name.isEmpty ? id : "\(name) (\(id))" }
}

/// One run of a scheduled task (`schedule.runs`), as the server's ledger keeps it.
public struct ScheduleRunDTO: Equatable, Sendable, Identifiable {
    public var id: String
    public var runNumber: Int?
    /// `dispatched`, `completed`, `failed`, `timedOut`, `interrupted`, `missed`, `skippedCalendar`,
    /// `skippedPrecondition` or `skippedOverlap`.
    public var outcome: String
    /// `cron`, `interval`, `once` or `manual`.
    public var triggerKind: String
    public var startedAt: Date?
    public var completedAt: Date?
    public var detail: String

    public init(raw: [String: Any]) {
        func date(_ keys: String...) -> Date? {
            for key in keys {
                if let text = raw[key] as? String, let date = SchedulesPage.parseDate(text) { return date }
            }
            return nil
        }
        func text(_ keys: String...) -> String? {
            for key in keys { if let value = raw[key] as? String, !value.isEmpty { return value } }
            return nil
        }
        runNumber = ((raw["run_number"] ?? raw["runNumber"]) as? NSNumber)?.intValue
        outcome = text("outcome") ?? ""
        triggerKind = text("trigger_kind", "triggerKind") ?? ""
        startedAt = date("started_at", "startedAt")
        completedAt = date("completed_at", "completedAt")
        detail = text("detail") ?? ""
        id = text("id") ?? "\(runNumber ?? 0)-\(outcome)-\(startedAt?.timeIntervalSince1970 ?? 0)"
    }
}

struct PersonalTriggerStatus: Decodable, Sendable {
    let enabled: Bool
    let supported: Bool
    let state: String
    let provider_id: String
    let account_id: String?
    let error_code: String?
    let detail: String?
    let active_runs: Int?
    let last_trigger_at: Int64?

    static func entries(_ input: String) -> [String] {
        input.split { $0.isWhitespace || $0 == "," || $0 == "，" }.map(String.init)
    }
}

struct TriggerAgent: Decodable, Sendable {
    struct Model: Decodable, Identifiable, Sendable {
        let id: String
        let label: String?
        let efforts: [String]?
    }
    struct Capability: Decodable, Sendable { let efforts: [String] }
    let id: String
    let models: [Model]?
    let capabilities: [String: Capability]?

    func efforts(for model: String) -> [String] {
        let values = ["low", "medium", "high", "xhigh", "max"]
        if id == "agy", model.lowercased().contains("orchestrator") || values.contains(where: { model.lowercased().hasSuffix("-" + $0) }) { return [] }
        let allowed = models?.first(where: { $0.id == model })?.efforts
            ?? capabilities?[model.isEmpty ? "default" : "custom"]?.efforts ?? []
        return values.filter(allowed.contains)
    }
}
