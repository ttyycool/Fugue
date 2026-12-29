import Foundation

// MARK: - Unified Feishu Slash Command Parser

/// Unifies all inbound Feishu slash commands (`/web`, `/esc`, `/relay`, `/share`, `/grant`, `/ungrant`, `/grants`, `/schedule`, `/new`)
/// into a single strongly typed parser instead of scattered prefix `if` chains.
enum FeishuSlashCommand: Equatable, Sendable {
    case web
    case esc(prompt: String)
    case relay(instruction: String)
    case share(query: String)
    case grant(args: [String])
    case ungrant(args: [String])
    case grants
    case schedule(args: String)
    case auth(args: [String])

    var isCollaboratorCommand: Bool {
        switch self {
        case .grant, .ungrant, .grants:
            return true
        case .web, .esc, .relay, .share, .schedule, .auth:
            return false
        }
    }

    private static let launcherWakeKeywords: Set<String> = [
        "new", "/new", "新建", "新建会话", "创建会话", "/start"
    ]

    static func parse(_ rawText: String) -> FeishuSlashCommand? {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.hasPrefix("/") else { return nil }

        let lower = trimmed.lowercased()
        if lower == "/web" || lower == "/term" || lower == "/terminal" {
            return .web
        }

        if let arg = parseCommandArgument(trimmed, lower: lower, command: "/esc") {
            return .esc(prompt: arg)
        }

        if let arg = parseCommandArgument(trimmed, lower: lower, command: "/relay") {
            return .relay(instruction: arg)
        }

        if let arg = parseCommandArgument(trimmed, lower: lower, command: "/share") {
            return .share(query: arg)
        }

        if let arg = parseCommandArgument(trimmed, lower: lower, command: "/schedule")
            ?? parseCommandArgument(trimmed, lower: lower, command: "/schedules") {
            return .schedule(args: arg)
        }

        let parts = trimmed.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard let head = parts.first?.lowercased() else { return nil }
        let args = Array(parts.dropFirst())

        switch head {
        case "/grants":
            return .grants
        case "/grant":
            if args.first?.lowercased() == "list" {
                return .grants
            }
            return .grant(args: args)
        case "/ungrant", "/revoke":
            return .ungrant(args: args)
        case "/auth":
            return .auth(args: args)
        default:
            return nil
        }
    }

    static func parseAuthCommandArgs(from rawText: String) -> [String]? {
        guard case .auth(let args) = parse(rawText) else { return nil }
        return args
    }

    static func isCollaboratorCommand(_ rawText: String) -> Bool {
        parse(rawText)?.isCollaboratorCommand == true
    }

    static func isWebTerminalCommand(_ rawText: String) -> Bool {
        parse(rawText) == .web
    }

    /// `/esc` or `/esc <new instruction>`: returns the trimmed follow-up prompt (empty for bare `/esc`).
    static func parseEscFollowUp(from rawText: String) -> String? {
        guard case .esc(let prompt) = parse(rawText) else { return nil }
        return prompt
    }

    static func parseShareQuery(from rawText: String) -> String? {
        guard case .share(let query) = parse(rawText) else { return nil }
        return query
    }

    static func parseRelayInstruction(from rawText: String) -> String? {
        guard case .relay(let instruction) = parse(rawText) else { return nil }
        return instruction
    }

    static func parseScheduleArgs(from rawText: String) -> String? {
        guard case .schedule(let args) = parse(rawText) else { return nil }
        return args
    }

    static func extractLauncherPrompt(from rawText: String) -> String {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return parseNewSessionPrompt(trimmed) ?? trimmed
    }

    /// `/bind` or `/bind <tab name>` in a flat group: returns the (possibly empty) tab name.
    static func parseBindQuery(_ rawText: String) -> String? {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        return parseCommandArgument(trimmed, lower: trimmed.lowercased(), command: "/bind")
    }

    static func isUnbindCommand(_ rawText: String) -> Bool {
        rawText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "/unbind"
    }

    /// A group's `/primary` choice for this bot.
    enum PrimaryBotCommand: Equatable {
        /// `/primary`: take messages without an @mention even when the group has other bots.
        case makePrimary
        /// `/primary off`: wait for an @mention while the group has other bots.
        case yield
        /// `/primary auto`: follow the global setting again.
        case followGlobal
        /// `/primary` with an argument it doesn't know.
        case usage
    }

    static func parsePrimaryBotCommand(_ rawText: String) -> PrimaryBotCommand? {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let argument = parseCommandArgument(trimmed, lower: trimmed.lowercased(), command: "/primary") else { return nil }
        switch argument.lowercased() {
        case "", "on": return .makePrimary
        case "off": return .yield
        case "auto", "reset", "default": return .followGlobal
        default: return .usage
        }
    }

    /// Recognizes an explicit request for a new session — a wake keyword such as `/new`, or
    /// `/new <prompt>` — and returns the prompt that follows it (empty when there is none).
    static func parseNewSessionPrompt(_ rawText: String) -> String? {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if launcherWakeKeywords.contains(lower) {
            return ""
        }
        return parseCommandArgument(trimmed, lower: lower, command: "/new")
    }

    static func parseDurationSeconds(_ token: String) -> TimeInterval? {
        let lower = token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return nil }
        let units: [(suffix: String, mult: TimeInterval)] = [
            ("mins", 60), ("min", 60), ("分钟", 60), ("m", 60),
            ("hrs", 3600), ("hr", 3600), ("小时", 3600), ("h", 3600),
            ("days", 86400), ("day", 86400), ("天", 86400), ("d", 86400)
        ]
        for (suffix, mult) in units where lower.hasSuffix(suffix) {
            let numStr = String(lower.dropLast(suffix.count))
            if let val = Double(numStr), val > 0 {
                return min(val * mult, 365 * 86400)
            }
        }
        return nil
    }

    static func parseMessageQuota(_ token: String) -> Int? {
        var clean = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.hasSuffix("次") {
            clean = String(clean.dropLast())
        }
        if let n = Int(clean), (1...9999).contains(n) {
            return n
        }
        return nil
    }

    private static func parseCommandArgument(_ trimmed: String, lower: String, command: String) -> String? {
        if lower == command {
            return ""
        }
        if lower.hasPrefix(command + " ") || lower.hasPrefix(command + "\t") || lower.hasPrefix(command + "\n") {
            return String(trimmed.dropFirst(command.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return nil
    }
}

// MARK: - Unified Feishu API Endpoint URL Builder

/// Centralizes Feishu/Lark API base normalization and path escaping, eliminating duplicated
/// `domain.rawValue.trimmingCharacters(...)` URL construction across transport & OAuth clients.
enum FeishuEndpoint {
    static func normalizedBase(_ rawBase: String) -> String {
        rawBase.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
    }

    private static let pathSegmentAllowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))

    private static let strictPathSegmentAllowed: CharacterSet = {
        var set = CharacterSet.alphanumerics
        set.insert(charactersIn: "-._~")
        return set
    }()

    static func escapedPathSegment(_ segment: String) -> String {
        segment.addingPercentEncoding(withAllowedCharacters: pathSegmentAllowed) ?? segment
    }

    static func strictEscapedPathSegment(_ segment: String) -> String {
        segment.addingPercentEncoding(withAllowedCharacters: strictPathSegmentAllowed) ?? segment
    }

    static func url(
        base rawBase: String,
        path: String,
        queryItems: [URLQueryItem]? = nil
    ) throws -> URL {
        let cleanBase = normalizedBase(rawBase)
        let normalizedPath = path.hasPrefix("/") ? path : "/\(path)"
        if let queryItems, !queryItems.isEmpty {
            guard var components = URLComponents(string: "\(cleanBase)\(normalizedPath)") else {
                throw FeishuBridgeError.invalidEndpoint(cleanBase)
            }
            components.queryItems = queryItems
            guard let resolved = components.url else {
                throw FeishuBridgeError.invalidEndpoint(cleanBase)
            }
            return resolved
        }
        guard let resolved = URL(string: "\(cleanBase)\(normalizedPath)") else {
            throw FeishuBridgeError.invalidEndpoint(cleanBase)
        }
        return resolved
    }

    static func url(
        domain: FeishuBridgeDomain,
        path: String,
        queryItems: [URLQueryItem]? = nil
    ) throws -> URL {
        try url(base: domain.rawValue, path: path, queryItems: queryItems)
    }

    static func tenantAccessToken(apiBase: String) throws -> URL {
        try url(base: apiBase, path: "/open-apis/auth/v3/tenant_access_token/internal")
    }

    static func sendMessage(domain: FeishuBridgeDomain, receiveIDType: String) throws -> URL {
        try url(
            domain: domain,
            path: "/open-apis/im/v1/messages",
            queryItems: [URLQueryItem(name: "receive_id_type", value: receiveIDType)]
        )
    }

    static func uploadImage(domain: FeishuBridgeDomain) throws -> URL {
        try url(domain: domain, path: "/open-apis/im/v1/images")
    }

    static func uploadFile(domain: FeishuBridgeDomain) throws -> URL {
        try url(domain: domain, path: "/open-apis/im/v1/files")
    }

    static func listChatMessages(domain: FeishuBridgeDomain, chatID: String, pageSize: Int = 1) throws -> URL {
        try url(
            domain: domain,
            path: "/open-apis/im/v1/messages",
            queryItems: [
                URLQueryItem(name: "container_id_type", value: "chat"),
                URLQueryItem(name: "container_id", value: chatID),
                URLQueryItem(name: "page_size", value: String(pageSize))
            ]
        )
    }

    static func message(
        domain: FeishuBridgeDomain,
        messageID: String,
        queryItems: [URLQueryItem]? = nil
    ) throws -> URL {
        try url(
            domain: domain,
            path: "/open-apis/im/v1/messages/\(escapedPathSegment(messageID))",
            queryItems: queryItems
        )
    }

    static func replyMessage(domain: FeishuBridgeDomain, messageID: String) throws -> URL {
        try url(
            domain: domain,
            path: "/open-apis/im/v1/messages/\(escapedPathSegment(messageID))/reply"
        )
    }

    static func messageResource(
        domain: FeishuBridgeDomain,
        messageID: String,
        fileKey: String,
        type: String = "image"
    ) throws -> URL {
        let cleanMessageID = messageID.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanFileKey = fileKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanMessageID.isEmpty, !cleanFileKey.isEmpty else {
            throw FeishuBridgeError.invalidEndpoint("Empty message_id or file_key")
        }
        return try url(
            domain: domain,
            path: "/open-apis/im/v1/messages/\(strictEscapedPathSegment(cleanMessageID))/resources/\(strictEscapedPathSegment(cleanFileKey))",
            queryItems: [URLQueryItem(name: "type", value: type)]
        )
    }

    static func reactions(domain: FeishuBridgeDomain, messageID: String) throws -> URL {
        try url(
            domain: domain,
            path: "/open-apis/im/v1/messages/\(escapedPathSegment(messageID))/reactions"
        )
    }

    static func reaction(domain: FeishuBridgeDomain, messageID: String, reactionID: String) throws -> URL {
        try url(
            domain: domain,
            path: "/open-apis/im/v1/messages/\(escapedPathSegment(messageID))/reactions/\(escapedPathSegment(reactionID))"
        )
    }

    static func createChat(domain: FeishuBridgeDomain) throws -> URL {
        try url(
            domain: domain,
            path: "/open-apis/im/v1/chats",
            queryItems: [URLQueryItem(name: "user_id_type", value: "open_id")]
        )
    }

    static func chats(domain: FeishuBridgeDomain, limit: Int) throws -> URL {
        try url(
            domain: domain,
            path: "/open-apis/im/v1/chats",
            queryItems: [URLQueryItem(name: "page_size", value: String(min(max(1, limit), 100)))]
        )
    }

    static func chat(domain: FeishuBridgeDomain, chatID: String) throws -> URL {
        try url(
            domain: domain,
            path: "/open-apis/im/v1/chats/\(escapedPathSegment(chatID))"
        )
    }

    static func chatBots(domain: FeishuBridgeDomain, chatID: String) throws -> URL {
        try url(
            domain: domain,
            path: "/open-apis/im/v1/chats/\(escapedPathSegment(chatID))/members/bots"
        )
    }

    static func botInfo(domain: FeishuBridgeDomain) throws -> URL {
        try url(domain: domain, path: "/open-apis/bot/v3/info")
    }

    static func appScopes(domain: FeishuBridgeDomain) throws -> URL {
        try url(domain: domain, path: "/open-apis/application/v6/scopes")
    }

    static func appConfig(domain: FeishuBridgeDomain, appID: String) throws -> URL {
        let cleanAppID = appID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanAppID.isEmpty else {
            throw FeishuBridgeError.invalidEndpoint("Empty app_id")
        }
        return try url(
            domain: domain,
            path: "/open-apis/application/v7/applications/\(escapedPathSegment(cleanAppID))/config"
        )
    }

    static func wsEndpoint(domain: FeishuBridgeDomain) throws -> URL {
        try url(domain: domain, path: "/callback/ws/endpoint")
    }

    static func appRegistration(accountsBase: String) throws -> URL {
        try url(base: accountsBase, path: "/oauth/v1/app/registration")
    }
}
