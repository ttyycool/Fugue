import Darwin
import Foundation
import os
import Security
import FugueCodingAgents
import FugueControlProtocol

enum FeishuCredentialStore {
    private static let serviceName = "com.fugue.feishu-bridge"
    private static let lock = OSAllocatedUnfairLock<Void>()
    private static var isolatedSecrets: [String: String] = [:]

    private static let usesSystemKeychain: Bool = {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return false }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return false }
        var infoRef: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &infoRef) == errSecSuccess,
              let info = infoRef as? [String: Any],
              let teamID = info[kSecCodeInfoTeamIdentifier as String] as? String,
              !teamID.isEmpty else {
            return false
        }
        return true
    }()

    static func loadSecret(for appID: String, defaults: UserDefaults) -> String? {
        let account = appID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !account.isEmpty else { return nil }

        if defaults !== UserDefaults.standard {
            lock.lock()
            defer { lock.unlock() }
            return isolatedSecrets[isolatedKey(appID: account, defaults: defaults)]
        }

        if usesSystemKeychain, let keychainValue = readKeychain(account: account), !keychainValue.isEmpty {
            return keychainValue
        }
        return readVaultFile(account: account)
    }

    static func saveSecret(_ secret: String, for appID: String, defaults: UserDefaults) {
        let account = appID.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSecret = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !account.isEmpty else { return }

        if defaults !== UserDefaults.standard {
            lock.lock()
            defer { lock.unlock() }
            let key = isolatedKey(appID: account, defaults: defaults)
            if trimmedSecret.isEmpty {
                isolatedSecrets.removeValue(forKey: key)
            } else {
                isolatedSecrets[key] = trimmedSecret
            }
            return
        }

        if trimmedSecret.isEmpty {
            if usesSystemKeychain { deleteKeychain(account: account) }
            _ = writeVaultFile(secret: nil, account: account, to: vaultFileURL())
        } else {
            saveSecretToStore(
                secret: trimmedSecret,
                account: account,
                useKeychain: usesSystemKeychain,
                writeKeychain: { Self.writeKeychain(secret: $0, account: $1) },
                vaultURL: vaultFileURL()
            )
        }
    }

    /// Testable persistence path: when Keychain storage succeeds, removes any stale plaintext
    /// entry for `account` from the fallback vault file.
    static func saveSecretToStore(
        secret: String,
        account: String,
        useKeychain: Bool,
        writeKeychain: (String, String) -> Bool,
        vaultURL: URL
    ) {
        if useKeychain {
            if writeKeychain(secret, account) {
                removeVaultEntryIfPresent(account: account, at: vaultURL)
            } else {
                _ = writeVaultFile(secret: secret, account: account, to: vaultURL)
            }
        } else {
            _ = writeVaultFile(secret: secret, account: account, to: vaultURL)
        }
    }

    static let relayAuthTokenAccount = "__fugue_web_terminal_relay_auth_token__"
    static let webShellTokenAccount = "__fugue_web_shell_permanent_token__"

    static func relayTunnelSecretAccount(for tunnelID: String) -> String {
        "__fugue_web_terminal_relay_secret_\(tunnelID)__"
    }

    static func loadRelayAuthToken(defaults: UserDefaults) -> String? {
        loadSecret(for: relayAuthTokenAccount, defaults: defaults)
    }

    static func saveRelayAuthToken(_ token: String, defaults: UserDefaults) {
        saveSecret(token, for: relayAuthTokenAccount, defaults: defaults)
    }

    static func loadWebShellToken(defaults: UserDefaults) -> String? {
        loadSecret(for: webShellTokenAccount, defaults: defaults)
    }

    static func saveWebShellToken(_ token: String, defaults: UserDefaults) {
        saveSecret(token, for: webShellTokenAccount, defaults: defaults)
    }

    static func loadOrCreateWebShellToken(defaults: UserDefaults) -> String {
        if let existing = loadWebShellToken(defaults: defaults)?.trimmingCharacters(in: .whitespacesAndNewlines),
           existing.count >= 24 {
            return existing
        }
        let fresh = generateRandomHexToken(byteCount: 24)
        saveWebShellToken(fresh, defaults: defaults)
        return fresh
    }

    static func rotateWebShellToken(defaults: UserDefaults) -> String {
        let fresh = generateRandomHexToken(byteCount: 24)
        saveWebShellToken(fresh, defaults: defaults)
        return fresh
    }

    private static func generateRandomHexToken(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: max(16, byteCount))
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess {
            return bytes.map { String(format: "%02x", $0) }.joined()
        }
        return (UUID().uuidString + UUID().uuidString)
            .replacingOccurrences(of: "-", with: "")
            .lowercased()
    }

    static func loadRelayTunnelSecret(for tunnelID: String, defaults: UserDefaults) -> String? {
        let cleaned = tunnelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        return loadSecret(for: relayTunnelSecretAccount(for: cleaned), defaults: defaults)
    }

    static func saveRelayTunnelSecret(_ secret: String, for tunnelID: String, defaults: UserDefaults) {
        let cleaned = tunnelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        saveSecret(secret, for: relayTunnelSecretAccount(for: cleaned), defaults: defaults)
    }

    private static func isolatedKey(appID: String, defaults: UserDefaults) -> String {
        "\(ObjectIdentifier(defaults)):\(appID)"
    }

    private static func vaultFileURL() -> URL {
        FugueStateDirectory.effectiveHomeDirectoryURL()
            .appendingPathComponent("Library/Application Support/Fugue/secrets/feishu-credentials.json")
    }

    private static func readVaultFile(account: String) -> String? {
        readVaultFile(account: account, from: vaultFileURL())
    }

    static func readVaultFile(account: String, from url: URL) -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard let data = readRegularFileNoFollow(at: url),
              let dict = try? JSONDecoder().decode([String: String].self, from: data) else {
            return nil
        }
        return dict[account]
    }

    private static func removeVaultEntryIfPresent(account: String, at url: URL) {
        lock.lock()
        defer { lock.unlock() }
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return }
        guard let existingData = readRegularFileNoFollow(at: url),
              var dict = try? JSONDecoder().decode([String: String].self, from: existingData) else {
            NSLog("Fugue FeishuCredentialStore: preserving unreadable or corrupt vault during stale-entry cleanup at %@", url.path)
            return
        }
        guard dict.removeValue(forKey: account) != nil else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let encoded = try? encoder.encode(dict) else { return }
        _ = writeAtomicRestrictedFile(encoded, to: url)
    }

    /// Atomically updates the fallback vault file with `0o600` permissions from creation.
    /// Never overwrites or wipes an existing file whose JSON fails to decode.
    @discardableResult
    static func writeVaultFile(secret: String?, account: String, to url: URL) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let dir = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            NSLog("Fugue FeishuCredentialStore: failed to create secrets directory %@: %@", dir.path, error.localizedDescription)
            return false
        }
        _ = chmod(dir.path, 0o700)

        var dict: [String: String] = [:]
        var st = stat()
        if lstat(url.path, &st) == 0 {
            guard let existingData = readRegularFileNoFollow(at: url) else {
                NSLog("Fugue FeishuCredentialStore: refusing to overwrite unreadable vault at %@", url.path)
                return false
            }
            do {
                dict = try JSONDecoder().decode([String: String].self, from: existingData)
            } catch {
                NSLog("Fugue FeishuCredentialStore: refusing to overwrite corrupt JSON vault at %@: %@", url.path, error.localizedDescription)
                return false
            }
        } else if errno != ENOENT {
            NSLog("Fugue FeishuCredentialStore: failed to stat vault at %@ (errno %d)", url.path, errno)
            return false
        }

        if let secret, !secret.isEmpty {
            dict[account] = secret
        } else {
            dict.removeValue(forKey: account)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let encoded = try? encoder.encode(dict) else { return false }
        return writeAtomicRestrictedFile(encoded, to: url)
    }

    private static func readRegularFileNoFollow(at url: URL) -> Data? {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 { break }
            data.append(contentsOf: buffer.prefix(n))
        }
        return data
    }

    private static func writeAtomicRestrictedFile(_ data: Data, to url: URL) -> Bool {
        let dir = url.deletingLastPathComponent()
        let tempURL = dir.appendingPathComponent(".feishu-credentials.\(UUID().uuidString).tmp")
        let fd = Darwin.open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
        guard fd >= 0 else {
            NSLog("Fugue FeishuCredentialStore: failed to create temporary vault file (errno %d)", errno)
            return false
        }
        var committed = false
        defer {
            if !committed {
                _ = Darwin.unlink(tempURL.path)
            }
        }
        _ = Darwin.fchmod(fd, mode_t(0o600))
        let wroteAll = data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { return false }
                offset += n
            }
            return true
        }
        let synced = wroteAll && (Darwin.fsync(fd) == 0)
        let closed = Darwin.close(fd) == 0
        guard wroteAll, synced, closed else {
            NSLog("Fugue FeishuCredentialStore: failed writing temporary vault file")
            return false
        }
        guard Darwin.rename(tempURL.path, url.path) == 0 else {
            NSLog("Fugue FeishuCredentialStore: failed renaming temporary vault file (errno %d)", errno)
            return false
        }
        committed = true
        return true
    }

    private static func readKeychain(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func writeKeychain(secret: String, account: String) -> Bool {
        guard let data = secret.data(using: .utf8) else { return false }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess { return true }
        if updateStatus == errSecItemNotFound {
            var insert = query
            insert[kSecValueData as String] = data
            return SecItemAdd(insert as CFDictionary, nil) == errSecSuccess
        }
        return false
    }

    private static func deleteKeychain(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}

enum FeishuBridgeDomain: String, CaseIterable, Codable, Identifiable {
    case feishu = "https://open.feishu.cn"
    case lark = "https://open.larksuite.com"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .feishu: return "Feishu (open.feishu.cn)"
        case .lark: return "Lark (open.larksuite.com)"
        }
    }

    var shortLabel: String {
        switch self {
        case .feishu: return "Feishu"
        case .lark: return "Lark"
        }
    }
}

enum FeishuReceiveIDType: String, CaseIterable, Codable, Identifiable {
    case chatID = "chat_id"
    case openID = "open_id"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .chatID: return "Group Chat (chat_id)"
        case .openID: return "Direct Message (open_id)"
        }
    }

    var placeholder: String {
        switch self {
        case .chatID: return "oc_..."
        case .openID: return "ou_..."
        }
    }
}

enum FeishuCollaboratorScope: String, Codable, Equatable, Sendable {
    /// Scoped strictly to one bound Feishu topic (`rootMessageID` / `paneID`).
    case topic
    /// Scoped to all bound topics within a specific Feishu group chat (`chatID`).
    case chat
    /// Scoped across all bound topics regardless of group chat.
    case global

    var badgeLabel: String {
        switch self {
        case .topic: return L("Topic")
        case .chat: return L("Group")
        case .global: return L("Global")
        }
    }
}

struct FeishuCollaboratorGrant: Codable, Equatable, Identifiable, Sendable {
    var id: String
    /// Collaborator `open_id` (`ou_...`) or `"*"` when granted to all members of the topic/group.
    var granteeOpenID: String
    var granteeName: String
    var scope: FeishuCollaboratorScope
    var chatID: String
    var rootMessageID: String?
    var paneID: UUID?
    /// `nil` means unlimited prompts while active; `> 0` counts down per delivered prompt.
    var remainingMessages: Int?
    /// `nil` means valid until manually revoked or pane closed.
    var expiresAt: Date?
    var createdAt: Date

    init(
        granteeOpenID: String,
        granteeName: String,
        scope: FeishuCollaboratorScope,
        chatID: String = "",
        rootMessageID: String? = nil,
        paneID: UUID? = nil,
        remainingMessages: Int? = nil,
        expiresAt: Date? = nil,
        createdAt: Date = Date()
    ) {
        let targetKey: String
        switch scope {
        case .topic:
            targetKey = paneID?.uuidString.lowercased() ?? (rootMessageID ?? chatID)
        case .chat:
            targetKey = chatID
        case .global:
            targetKey = "all"
        }
        self.id = "\(scope.rawValue):\(targetKey):\(granteeOpenID)"
        self.granteeOpenID = granteeOpenID
        self.granteeName = granteeName
        self.scope = scope
        self.chatID = chatID
        self.rootMessageID = rootMessageID
        self.paneID = paneID
        self.remainingMessages = remainingMessages
        self.expiresAt = expiresAt
        self.createdAt = createdAt
    }

    func isExpired(at now: Date = Date()) -> Bool {
        if let expiresAt, now >= expiresAt {
            return true
        }
        if let remaining = remainingMessages, remaining <= 0 {
            return true
        }
        return false
    }
}

struct FeishuWebTerminalRelayEndpoint: Equatable, Sendable {
    static let defaultRelayPort = 8765

    var scheme: String // "http" or "https"
    var host: String   // bare host without IPv6 brackets
    var port: Int      // 1...65535
    var basePath: String // "" or "/prefix" (no trailing slash)

    var webSocketScheme: String { scheme == "https" ? "wss" : "ws" }

    /// The tunnel and every browser link use unencrypted `ws://` / `http://`.
    var isCleartext: Bool { scheme != "https" }

    /// Whether the address being edited in Settings resolves to a cleartext relay; falls back to
    /// the saved endpoint while the draft does not parse.
    static func draftIsCleartext(host: String, portText: String, saved: Self?) -> Bool {
        let port = Int(portText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        let normalized = normalizeAddressInput(host, fallbackPort: port)
        let endpoint = parse(host: normalized.host, port: normalized.port) ?? saved
        return endpoint?.isCleartext ?? false
    }

    var isDefaultPort: Bool {
        (scheme == "http" && port == 80) || (scheme == "https" && port == 443)
    }

    /// The relay as one address (`http(s)://host:port[/prefix]`), as `server-config.json` keeps it.
    var displayAddress: String {
        "\(scheme)://\(formattedAuthority)\(basePath)"
    }

    var formattedAuthority: String {
        let hostText = host.contains(":") ? "[\(host)]" : host
        return isDefaultPort ? hostText : "\(hostText):\(port)"
    }

    var tunnelWebSocketURL: URL? {
        URL(string: "\(webSocketScheme)://\(formattedAuthority)\(basePath)/_fugue/tunnel")
    }

    func publicBaseURL(tunnelID: String) -> String {
        "\(scheme)://\(formattedAuthority)\(basePath)/t/\(tunnelID)"
    }

    /// Extracts an embedded port if the user pasted `host:port` or `https://host:port` into the host field.
    static func normalizeAddressInput(_ rawHost: String, fallbackPort: Int) -> (host: String, port: Int) {
        let trimmed = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ("", fallbackPort) }
        guard let parsed = parseRawHost(trimmed) else { return (trimmed, fallbackPort) }
        guard let embeddedPort = parsed.embeddedPort else { return (trimmed, fallbackPort) }
        let formattedHost = parsed.host.contains(":") ? "[\(parsed.host)]" : parsed.host
        let rebuilt: String
        if parsed.hasExplicitScheme {
            rebuilt = "\(parsed.scheme)://\(formattedHost)\(parsed.basePath)"
        } else {
            rebuilt = "\(formattedHost)\(parsed.basePath)"
        }
        return (rebuilt, embeddedPort)
    }

    static func parse(host rawHost: String, port rawPort: Int) -> Self? {
        let trimmed = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard !trimmed.contains(where: { $0.isWhitespace || $0.isNewline }) else { return nil }
        guard rawPort >= 0 && rawPort <= 65535 else { return nil }
        guard let parsed = parseRawHost(trimmed) else { return nil }

        let resolvedPort: Int
        if (1...65535).contains(rawPort) {
            resolvedPort = rawPort
        } else if let embedded = parsed.embeddedPort, (1...65535).contains(embedded) {
            resolvedPort = embedded
        } else if parsed.hasExplicitScheme {
            resolvedPort = (parsed.scheme == "https") ? 443 : 80
        } else {
            return nil
        }

        return FeishuWebTerminalRelayEndpoint(
            scheme: parsed.scheme,
            host: parsed.host,
            port: resolvedPort,
            basePath: parsed.basePath
        )
    }

    private struct ParsedRawHost {
        var scheme: String
        var hasExplicitScheme: Bool
        var host: String
        var embeddedPort: Int?
        var basePath: String
    }

    private static func parseRawHost(_ trimmed: String) -> ParsedRawHost? {
        let hasExplicitScheme: Bool
        let normalizedScheme: String
        let remainder: String
        if let range = trimmed.range(of: "://") {
            let rawScheme = String(trimmed[..<range.lowerBound]).lowercased()
            switch rawScheme {
            case "http", "ws": normalizedScheme = "http"
            case "https", "wss": normalizedScheme = "https"
            default: return nil
            }
            hasExplicitScheme = true
            remainder = String(trimmed[range.upperBound...])
        } else {
            hasExplicitScheme = false
            normalizedScheme = "http"
            remainder = trimmed
        }

        guard !remainder.isEmpty else { return nil }

        // Handle bare unbracketed IPv6 literal (e.g. "::1" or "2001:db8::1") with no path.
        let candidateURLString: String
        if !remainder.hasPrefix("["),
           !remainder.contains("/"),
           remainder.filter({ $0 == ":" }).count >= 2 {
            candidateURLString = "\(normalizedScheme)://[\(remainder)]"
        } else {
            candidateURLString = "\(normalizedScheme)://\(remainder)"
        }

        guard let components = URLComponents(string: candidateURLString),
              let rawParsedHost = components.host,
              !rawParsedHost.isEmpty else {
            return nil
        }
        // Strip brackets if Foundation kept them around an IPv6 literal.
        let cleanHost: String
        if rawParsedHost.hasPrefix("[") && rawParsedHost.hasSuffix("]") {
            cleanHost = String(rawParsedHost.dropFirst().dropLast())
        } else {
            cleanHost = rawParsedHost
        }
        guard !cleanHost.isEmpty else { return nil }

        if let embedded = components.port, !(1...65535).contains(embedded) {
            return nil
        }

        let segments = components.path
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .split(separator: "/")
            .map { "/" + $0 }
            .joined()

        return ParsedRawHost(
            scheme: normalizedScheme,
            hasExplicitScheme: hasExplicitScheme,
            host: cleanHost,
            embeddedPort: components.port,
            basePath: segments
        )
    }
}

/// How a Feishu conversation hosts the sessions that start in it.
enum FeishuSessionLayout: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Each session gets a root card and streams its output as replies inside that card's thread.
    case topic
    /// A group bound to one terminal tab: its cards are ordinary chat messages and every message
    /// to the bot goes to that tab. Direct messages always use `.topic`.
    case flat

    var id: String { rawValue }

    /// Maps a stored value back to a layout, treating missing or unknown values as `.topic`.
    static func decoded(_ raw: String?) -> FeishuSessionLayout {
        raw.flatMap(FeishuSessionLayout.init(rawValue:)) ?? .topic
    }
}

/// Feishu behaviour that was a setting once and is fixed now. The preferences no longer hold
/// these, a stored value (`FeishuBridgePreferences.retiredKeys`) is skipped when the preferences
/// are read, and none is sent to fugue-server, which fixes the same (`bridge::settings::RETIRED_KEYS`).
enum FeishuFixedBehavior {
    /// "When a group has other bots" (`multiBotPolicy`): in a group that has other bots and made
    /// no `/primary` choice, the bot waits for its @mention (the setting's default, `requireMention`).
    static let actsAsPrimaryWithoutAGroupChoice = false
}

struct FeishuBridgePreferences: Codable, Equatable {
    var format = "fugue-feishu-bridge-v1"
    var enabled = false
    var appID = ""
    var appSecret = ""
    var targetID = ""
    var receiveIDType: FeishuReceiveIDType = .chatID
    var domain: FeishuBridgeDomain = .feishu
    var autoBindAgentPanes = true
    var allowInboundControl = true
    var showToolCalls = true
    var showThinkingProcess = false
    var ownerOpenID = ""
    var defaultLauncherAgent = "codex"
    var webTerminalBindAllInterfaces = true
    var webTerminalPort = 0
    var webTerminalExternalBaseURL = ""
    var webTerminalRelayEnabled = false
    var webTerminalRelayHost = ""
    var webTerminalRelayPort = FeishuWebTerminalRelayEndpoint.defaultRelayPort
    var webTerminalRelayAuthToken = ""
    var webTerminalRelayTunnelID = ""
    /// Independent permanent Web Shell portal (`/w`) accessible from any browser without Feishu.
    var webShellEnabled = false
    var allowGuestReadOnlyWebTerminal = false
    var collaboratorGrants: [FeishuCollaboratorGrant] = []
    /// Layout for group chats; `.flat` binds each group to one terminal tab.
    var groupSessionLayout: FeishuSessionLayout = .topic
    /// Messages from the owner and granted collaborators reach the agent without an @mention:
    /// replies inside a session's topic and messages in a bound flat group.
    var groupMentionFree = true
    /// When a turn ends, its final card goes out as a new message and the card that streamed the turn
    /// is recalled. Feishu raises no unread badge or @mention alert for an edited message.
    var repostFinishedTurnCards = false
    /// Optional `/bin/sh -c` command whose output segments append to the Feishu card footer.
    var cardFooterExtensionCommand = ""
    /// Background refresh interval (seconds, clamped 10...3600) for `cardFooterExtensionCommand`.
    var cardFooterExtensionRefreshSeconds = 60
    /// Local loopback port for Feishu user OAuth callbacks (`http://127.0.0.1:<port>/oauth/feishu/callback`).
    var userOAuthCallbackPort = 14580
    /// Global default target for scheduled tasks whose own target is `.inherit` (`.direct` or `.group`, never `.inherit`).
    var scheduleDefaultTarget: FeishuScheduleTarget = .direct
    /// Global default topic title template for scheduled tasks.
    var scheduleDefaultTitleTemplate = FeishuBridgePreferences.defaultScheduleTitleTemplate
    /// Global default IANA time zone for scheduled tasks (`nil` uses the system time zone).
    var scheduleDefaultTimeZone: String? = nil
    /// Global default idle tab auto-close duration (in hours) for scheduled tasks; `0` disables auto-close.
    var scheduleTabIdleCloseHours: Double = FeishuBridgePreferences.defaultScheduleTabIdleCloseHours
    /// Maximum runtime (in hours) for a scheduled agent run before it is marked timed out.
    var scheduleMaxRunHours: Double = FeishuBridgePreferences.defaultScheduleMaxRunHours
    /// Consecutive failure threshold before alerting the owner via DM for scheduled tasks (must be >= 1).
    var scheduleFailureAlertThreshold: Int = FeishuBridgePreferences.defaultScheduleFailureAlertThreshold
    /// Automatically check holiday-cn for new years of the built-in China statutory work calendar.
    var scheduleCalendarAutoUpdate: Bool = FeishuBridgePreferences.defaultScheduleCalendarAutoUpdate
    /// Launch scheduled agent tabs inside a dedicated Fugue workspace session instead of the first open session.
    var scheduleUseDedicatedWorkspace: Bool = FeishuBridgePreferences.defaultScheduleUseDedicatedWorkspace
    /// Session name for the dedicated scheduler workspace (blank falls back to localized "Scheduled Tasks").
    var scheduleWorkspaceName: String = FeishuBridgePreferences.defaultScheduleWorkspaceName

    static let defaultScheduleTitleTemplate = "⏰ {{name}} {{date}}"
    static let defaultScheduleTabIdleCloseHours: Double = 12
    static let defaultScheduleMaxRunHours: Double = 4
    static let defaultScheduleFailureAlertThreshold: Int = 3
    static let defaultScheduleCalendarAutoUpdate: Bool = true
    static let defaultScheduleUseDedicatedWorkspace: Bool = false
    static let maxScheduleWorkspaceNameLength: Int = FugueScheduleWorkspaceName.maxLength
    static var defaultScheduleWorkspaceName: String { L("Scheduled Tasks") }
    static var standard: Self { Self() }

    static func normalizedScheduleWorkspaceName(_ raw: String) -> String {
        FugueScheduleWorkspaceName.normalizeOptional(raw) ?? defaultScheduleWorkspaceName
    }

    static func validateScheduleWorkspaceName(_ raw: String) throws -> String {
        do {
            return try FugueScheduleWorkspaceName.validateOptional(raw) ?? defaultScheduleWorkspaceName
        } catch FugueScheduleWorkspaceName.ValidationError.containsControlCharacters {
            throw FeishuScheduleWorkspaceError.containsControlCharacters
        } catch FugueScheduleWorkspaceName.ValidationError.tooLong(let maxLength) {
            throw FeishuScheduleWorkspaceError.nameTooLong(maxLength: maxLength)
        }
    }

    var resolvedScheduleWorkspaceName: String {
        Self.normalizedScheduleWorkspaceName(scheduleWorkspaceName)
    }
    static let didChange = Notification.Name("FugueFeishuBridgePreferencesChanged")
    static let defaultsKey = "feishuBridge"

    var trimmedAppID: String { appID.trimmingCharacters(in: .whitespacesAndNewlines) }
    var trimmedAppSecret: String { appSecret.trimmingCharacters(in: .whitespacesAndNewlines) }
    var trimmedTargetID: String { targetID.trimmingCharacters(in: .whitespacesAndNewlines) }
    var trimmedWebTerminalExternalBaseURL: String {
        webTerminalExternalBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    var trimmedWebTerminalRelayHost: String {
        webTerminalRelayHost.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    var trimmedWebTerminalRelayAuthToken: String {
        webTerminalRelayAuthToken.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    var trimmedWebTerminalRelayTunnelID: String {
        webTerminalRelayTunnelID.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The token travels in an HTTP `Authorization` header, so it must be printable ASCII
    /// without spaces. An empty token is valid and means "none".
    static func isValidRelayAuthToken(_ value: String) -> Bool {
        value.unicodeScalars.allSatisfy { $0.value > 0x20 && $0.value < 0x7F }
    }

    static func isValidRelayTunnelID(_ value: String) -> Bool {
        guard value.count >= 8 && value.count <= 64 else { return false }
        return value.allSatisfy { ch in
            ch.isASCII && (ch.isLetter || ch.isNumber || ch == "_" || ch == "-")
        }
    }

    var webTerminalRelayEndpoint: FeishuWebTerminalRelayEndpoint? {
        FeishuWebTerminalRelayEndpoint.parse(host: trimmedWebTerminalRelayHost, port: webTerminalRelayPort)
    }
    var trimmedOwnerOpenID: String {
        let explicit = ownerOpenID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !explicit.isEmpty { return explicit }
        let target = trimmedTargetID
        if effectiveReceiveIDType == .openID && target.hasPrefix("ou_") {
            return target
        }
        return ""
    }

    var hasCredentials: Bool {
        !trimmedAppID.isEmpty && !trimmedAppSecret.isEmpty
    }

    var isConfigured: Bool {
        hasCredentials && !trimmedTargetID.isEmpty
    }

    /// Infers receive_id_type if the user pasted an explicit `oc_` or `ou_` prefix.
    var effectiveReceiveIDType: FeishuReceiveIDType {
        let id = trimmedTargetID
        if id.hasPrefix("oc_") { return .chatID }
        if id.hasPrefix("ou_") { return .openID }
        return receiveIDType
    }

    /// The layout for a session starting in a conversation of `chatType`: direct messages always
    /// use topics; groups follow `groupSessionLayout`.
    func sessionLayout(forChatType chatType: String?) -> FeishuSessionLayout {
        chatType == "p2p" ? .topic : groupSessionLayout
    }

    var isGroupFlatChatEnabled: Bool { groupSessionLayout == .flat }

    /// Flat groups follow their session's name, shown on topic cards, until a member renames them.
    /// It applies while groups use the flat layout (it was a switch of its own, `autoRenameFlatGroups`).
    var isFlatGroupAutoRenameActive: Bool { isGroupFlatChatEnabled }

    var outputDisplayOptions: FeishuOutputDisplayOptions {
        FeishuOutputDisplayOptions(
            showToolCalls: showToolCalls,
            showThinkingProcess: showThinkingProcess
        )
    }

    var trimmedCardFooterExtensionCommand: String {
        cardFooterExtensionCommand.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var json: [String: Any] {
        [
            "format": format,
            "enabled": enabled,
            "appID": trimmedAppID,
            "hasSecret": !trimmedAppSecret.isEmpty,
            "targetID": trimmedTargetID,
            "receiveIDType": effectiveReceiveIDType.rawValue,
            "domain": domain.rawValue,
            "autoBindAgentPanes": autoBindAgentPanes,
            "allowInboundControl": allowInboundControl,
            "showToolCalls": showToolCalls,
            "showThinkingProcess": showThinkingProcess,
            "ownerOpenID": trimmedOwnerOpenID,
            "defaultLauncherAgent": defaultLauncherAgent,
            "webTerminalBindAllInterfaces": webTerminalBindAllInterfaces,
            "webTerminalPort": webTerminalPort,
            "webTerminalExternalBaseURL": trimmedWebTerminalExternalBaseURL,
            "webTerminalRelayEnabled": webTerminalRelayEnabled,
            "webTerminalRelayHost": trimmedWebTerminalRelayHost,
            "webTerminalRelayPort": webTerminalRelayPort,
            "hasWebTerminalRelayAuthToken": !trimmedWebTerminalRelayAuthToken.isEmpty,
            "webTerminalRelayTunnelID": trimmedWebTerminalRelayTunnelID,
            "allowGuestReadOnlyWebTerminal": allowGuestReadOnlyWebTerminal,
            "collaboratorGrantCount": collaboratorGrants.count,
            "groupSessionLayout": groupSessionLayout.rawValue,
            "groupMentionFree": groupMentionFree,
            "repostFinishedTurnCards": repostFinishedTurnCards,
            "cardFooterExtensionCommand": cardFooterExtensionCommand.trimmingCharacters(in: .whitespacesAndNewlines),
            "cardFooterExtensionRefreshSeconds": cardFooterExtensionRefreshSeconds,
            "userOAuthCallbackPort": userOAuthCallbackPort,
            "scheduleDefaultTarget": scheduleDefaultTarget.jsonValue,
            "scheduleDefaultTitleTemplate": scheduleDefaultTitleTemplate,
            "scheduleDefaultTimeZone": scheduleDefaultTimeZone ?? "",
            "scheduleTabIdleCloseHours": scheduleTabIdleCloseHours,
            "scheduleMaxRunHours": scheduleMaxRunHours,
            "scheduleFailureAlertThreshold": scheduleFailureAlertThreshold,
            "scheduleCalendarAutoUpdate": scheduleCalendarAutoUpdate,
            "scheduleUseDedicatedWorkspace": scheduleUseDedicatedWorkspace,
            "scheduleWorkspaceName": resolvedScheduleWorkspaceName
        ]
    }

    init(
        format: String = "fugue-feishu-bridge-v1",
        enabled: Bool = false,
        appID: String = "",
        appSecret: String = "",
        targetID: String = "",
        receiveIDType: FeishuReceiveIDType = .chatID,
        domain: FeishuBridgeDomain = .feishu,
        autoBindAgentPanes: Bool = true,
        allowInboundControl: Bool = true,
        ownerOpenID: String = "",
        defaultLauncherAgent: String = "codex",
        webTerminalBindAllInterfaces: Bool = true,
        webTerminalPort: Int = 0,
        webTerminalExternalBaseURL: String = "",
        webTerminalRelayEnabled: Bool = false,
        webTerminalRelayHost: String = "",
        webTerminalRelayPort: Int = FeishuWebTerminalRelayEndpoint.defaultRelayPort,
        allowGuestReadOnlyWebTerminal: Bool = false,
        collaboratorGrants: [FeishuCollaboratorGrant] = [],
        webTerminalRelayAuthToken: String = "",
        webTerminalRelayTunnelID: String = "",
        webShellEnabled: Bool = false,
        showToolCalls: Bool = true,
        showThinkingProcess: Bool = false,
        groupSessionLayout: FeishuSessionLayout = .topic,
        groupMentionFree: Bool = true,
        repostFinishedTurnCards: Bool = false,
        cardFooterExtensionCommand: String = "",
        cardFooterExtensionRefreshSeconds: Int = 60,
        userOAuthCallbackPort: Int = 14580,
        scheduleDefaultTarget: FeishuScheduleTarget = .direct,
        scheduleDefaultTitleTemplate: String = FeishuBridgePreferences.defaultScheduleTitleTemplate,
        scheduleDefaultTimeZone: String? = nil,
        scheduleTabIdleCloseHours: Double = FeishuBridgePreferences.defaultScheduleTabIdleCloseHours,
        scheduleMaxRunHours: Double = FeishuBridgePreferences.defaultScheduleMaxRunHours,
        scheduleFailureAlertThreshold: Int = FeishuBridgePreferences.defaultScheduleFailureAlertThreshold,
        scheduleCalendarAutoUpdate: Bool = FeishuBridgePreferences.defaultScheduleCalendarAutoUpdate,
        scheduleUseDedicatedWorkspace: Bool = FeishuBridgePreferences.defaultScheduleUseDedicatedWorkspace,
        scheduleWorkspaceName: String = FeishuBridgePreferences.defaultScheduleWorkspaceName
    ) {
        self.format = format
        self.enabled = enabled
        self.appID = appID
        self.appSecret = appSecret
        self.targetID = targetID
        self.receiveIDType = receiveIDType
        self.domain = domain
        self.autoBindAgentPanes = autoBindAgentPanes
        self.allowInboundControl = allowInboundControl
        self.showToolCalls = showToolCalls
        self.showThinkingProcess = showThinkingProcess
        self.ownerOpenID = ownerOpenID
        self.defaultLauncherAgent = defaultLauncherAgent
        self.webTerminalBindAllInterfaces = webTerminalBindAllInterfaces
        self.webTerminalPort = webTerminalPort
        self.webTerminalExternalBaseURL = webTerminalExternalBaseURL
        self.webTerminalRelayEnabled = webTerminalRelayEnabled
        self.webTerminalRelayHost = webTerminalRelayHost
        self.webTerminalRelayPort = webTerminalRelayPort
        self.webTerminalRelayAuthToken = webTerminalRelayAuthToken
        self.webTerminalRelayTunnelID = webTerminalRelayTunnelID
        self.webShellEnabled = webShellEnabled
        self.allowGuestReadOnlyWebTerminal = allowGuestReadOnlyWebTerminal
        self.collaboratorGrants = collaboratorGrants
        self.groupSessionLayout = groupSessionLayout
        self.groupMentionFree = groupMentionFree
        self.repostFinishedTurnCards = repostFinishedTurnCards
        self.cardFooterExtensionCommand = cardFooterExtensionCommand
        self.cardFooterExtensionRefreshSeconds = cardFooterExtensionRefreshSeconds
        self.userOAuthCallbackPort = userOAuthCallbackPort
        self.scheduleDefaultTarget = scheduleDefaultTarget.isValidDefaultTarget ? scheduleDefaultTarget : .direct
        self.scheduleDefaultTitleTemplate = scheduleDefaultTitleTemplate
        self.scheduleDefaultTimeZone = scheduleDefaultTimeZone.flatMap(FugueScheduleTimeZone.validatedIdentifier)
        self.scheduleTabIdleCloseHours = scheduleTabIdleCloseHours
        self.scheduleMaxRunHours = (scheduleMaxRunHours.isFinite && scheduleMaxRunHours > 0)
            ? scheduleMaxRunHours
            : Self.defaultScheduleMaxRunHours
        self.scheduleFailureAlertThreshold = max(1, scheduleFailureAlertThreshold)
        self.scheduleCalendarAutoUpdate = scheduleCalendarAutoUpdate
        self.scheduleUseDedicatedWorkspace = scheduleUseDedicatedWorkspace
        self.scheduleWorkspaceName = Self.normalizedScheduleWorkspaceName(scheduleWorkspaceName)
    }

    /// Keys an earlier build stored for settings that are fixed now (`FeishuFixedBehavior`, and
    /// the always-on user OAuth keepalive, flat-group renaming and card footer usage and reply
    /// timing). They have no coding key: a stored value is skipped on reading and gone at the
    /// next save.
    static let retiredKeys = [
        "userOAuthKeepaliveEnabled", "autoRenameFlatGroups", "multiBotPolicy", "showCardUsage", "showReplyTiming",
        "webTerminalAgentsSkipPermissions",
    ]

    private enum CodingKeys: String, CodingKey {
        case format
        case enabled
        case appID
        case appSecret
        case targetID
        case receiveIDType
        case domain
        case autoBindAgentPanes
        case allowInboundControl
        case showToolCalls
        case showThinkingProcess
        case ownerOpenID
        case defaultLauncherAgent
        case webTerminalBindAllInterfaces = "webTerminalLANEnabled"
        case webTerminalPort
        case webTerminalExternalBaseURL
        case webTerminalRelayEnabled
        case webTerminalRelayHost
        case webTerminalRelayPort
        case webTerminalRelayAuthToken
        case webTerminalRelayTunnelID
        case webShellEnabled
        case allowGuestReadOnlyWebTerminal
        case collaboratorGrants
        case groupSessionLayout
        case groupMentionFree
        case repostFinishedTurnCards
        case cardFooterExtensionCommand
        case cardFooterExtensionRefreshSeconds
        case userOAuthCallbackPort
        case scheduleDefaultTarget
        case scheduleDefaultTitleTemplate
        case scheduleDefaultTimeZone
        case scheduleTabIdleCloseHours
        case scheduleMaxRunHours
        case scheduleFailureAlertThreshold
        case scheduleCalendarAutoUpdate
        case scheduleUseDedicatedWorkspace
        case scheduleWorkspaceName
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        format = try container.decode(String.self, forKey: .format)
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        appID = try container.decodeIfPresent(String.self, forKey: .appID) ?? ""
        appSecret = try container.decodeIfPresent(String.self, forKey: .appSecret) ?? ""
        targetID = try container.decodeIfPresent(String.self, forKey: .targetID) ?? ""
        receiveIDType = try container.decodeIfPresent(FeishuReceiveIDType.self, forKey: .receiveIDType) ?? .chatID
        domain = try container.decodeIfPresent(FeishuBridgeDomain.self, forKey: .domain) ?? .feishu
        autoBindAgentPanes = try container.decodeIfPresent(Bool.self, forKey: .autoBindAgentPanes) ?? true
        allowInboundControl = try container.decodeIfPresent(Bool.self, forKey: .allowInboundControl) ?? true
        showToolCalls = try container.decodeIfPresent(Bool.self, forKey: .showToolCalls) ?? true
        showThinkingProcess = try container.decodeIfPresent(Bool.self, forKey: .showThinkingProcess) ?? false
        ownerOpenID = try container.decodeIfPresent(String.self, forKey: .ownerOpenID) ?? ""
        defaultLauncherAgent = try container.decodeIfPresent(String.self, forKey: .defaultLauncherAgent) ?? "codex"
        webTerminalBindAllInterfaces = try container.decodeIfPresent(Bool.self, forKey: .webTerminalBindAllInterfaces) ?? true
        webTerminalPort = try container.decodeIfPresent(Int.self, forKey: .webTerminalPort) ?? 0
        webTerminalExternalBaseURL = try container.decodeIfPresent(String.self, forKey: .webTerminalExternalBaseURL) ?? ""
        webTerminalRelayEnabled = try container.decodeIfPresent(Bool.self, forKey: .webTerminalRelayEnabled) ?? false
        webTerminalRelayHost = try container.decodeIfPresent(String.self, forKey: .webTerminalRelayHost) ?? ""
        webTerminalRelayPort = try container.decodeIfPresent(Int.self, forKey: .webTerminalRelayPort) ?? FeishuWebTerminalRelayEndpoint.defaultRelayPort
        webTerminalRelayAuthToken = try container.decodeIfPresent(String.self, forKey: .webTerminalRelayAuthToken) ?? ""
        webTerminalRelayTunnelID = try container.decodeIfPresent(String.self, forKey: .webTerminalRelayTunnelID) ?? ""
        webShellEnabled = try container.decodeIfPresent(Bool.self, forKey: .webShellEnabled) ?? false
        allowGuestReadOnlyWebTerminal = try container.decodeIfPresent(Bool.self, forKey: .allowGuestReadOnlyWebTerminal) ?? false
        collaboratorGrants = try container.decodeIfPresent([FeishuCollaboratorGrant].self, forKey: .collaboratorGrants) ?? []
        // Decoded as strings so a value from a newer build falls back to `.topic` instead of
        // failing the whole decode and resetting every bridge setting.
        groupSessionLayout = FeishuSessionLayout.decoded(try? container.decodeIfPresent(String.self, forKey: .groupSessionLayout))
        groupMentionFree = (try? container.decodeIfPresent(Bool.self, forKey: .groupMentionFree)) ?? true
        repostFinishedTurnCards = (try? container.decodeIfPresent(Bool.self, forKey: .repostFinishedTurnCards)) ?? false
        cardFooterExtensionCommand = (try? container.decodeIfPresent(String.self, forKey: .cardFooterExtensionCommand)) ?? ""
        cardFooterExtensionRefreshSeconds = (try? container.decodeIfPresent(Int.self, forKey: .cardFooterExtensionRefreshSeconds)) ?? 60
        userOAuthCallbackPort = (try? container.decodeIfPresent(Int.self, forKey: .userOAuthCallbackPort)) ?? 14580
        if let decodedTarget = try? container.decodeIfPresent(FeishuScheduleTarget.self, forKey: .scheduleDefaultTarget),
           decodedTarget.isValidDefaultTarget {
            scheduleDefaultTarget = decodedTarget
        } else {
            scheduleDefaultTarget = .direct
        }
        if let decodedTemplate = try? container.decodeIfPresent(String.self, forKey: .scheduleDefaultTitleTemplate),
           !decodedTemplate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            scheduleDefaultTitleTemplate = decodedTemplate
        } else {
            scheduleDefaultTitleTemplate = Self.defaultScheduleTitleTemplate
        }
        if let decodedTZ = try? container.decodeIfPresent(String.self, forKey: .scheduleDefaultTimeZone),
           let validTZ = FugueScheduleTimeZone.validatedIdentifier(decodedTZ) {
            scheduleDefaultTimeZone = validTZ
        } else {
            scheduleDefaultTimeZone = nil
        }
        if let decodedHours = try? container.decodeIfPresent(Double.self, forKey: .scheduleTabIdleCloseHours),
           decodedHours.isFinite, decodedHours >= 0 {
            scheduleTabIdleCloseHours = decodedHours
        } else {
            scheduleTabIdleCloseHours = Self.defaultScheduleTabIdleCloseHours
        }
        if let decodedMaxRunHours = try? container.decodeIfPresent(Double.self, forKey: .scheduleMaxRunHours),
           decodedMaxRunHours.isFinite, decodedMaxRunHours > 0 {
            scheduleMaxRunHours = decodedMaxRunHours
        } else {
            scheduleMaxRunHours = Self.defaultScheduleMaxRunHours
        }
        if let decodedThreshold = try? container.decodeIfPresent(Int.self, forKey: .scheduleFailureAlertThreshold),
           decodedThreshold >= 1 {
            scheduleFailureAlertThreshold = decodedThreshold
        } else {
            scheduleFailureAlertThreshold = Self.defaultScheduleFailureAlertThreshold
        }
        scheduleCalendarAutoUpdate = (try? container.decodeIfPresent(Bool.self, forKey: .scheduleCalendarAutoUpdate))
            ?? Self.defaultScheduleCalendarAutoUpdate
        scheduleUseDedicatedWorkspace = (try? container.decodeIfPresent(Bool.self, forKey: .scheduleUseDedicatedWorkspace))
            ?? Self.defaultScheduleUseDedicatedWorkspace
        if let decodedWorkspaceName = try? container.decodeIfPresent(String.self, forKey: .scheduleWorkspaceName) {
            scheduleWorkspaceName = Self.normalizedScheduleWorkspaceName(decodedWorkspaceName)
        } else {
            scheduleWorkspaceName = Self.defaultScheduleWorkspaceName
        }
    }

    static func load(_ defaults: UserDefaults) -> Self {
        guard let data = defaults.data(forKey: defaultsKey),
              var value = try? JSONDecoder().decode(Self.self, from: data),
              value.format == standard.format else {
            return .standard
        }
        var needsScrubWrite = false
        let account = value.trimmedAppID
        if !value.trimmedAppSecret.isEmpty {
            // Transparently migrate legacy plaintext AppSecret out of UserDefaults
            if !account.isEmpty {
                FeishuCredentialStore.saveSecret(value.trimmedAppSecret, for: account, defaults: defaults)
                needsScrubWrite = true
            }
        } else if !account.isEmpty, let stored = FeishuCredentialStore.loadSecret(for: account, defaults: defaults) {
            value.appSecret = stored
        }

        if !value.trimmedWebTerminalRelayAuthToken.isEmpty {
            FeishuCredentialStore.saveRelayAuthToken(value.trimmedWebTerminalRelayAuthToken, defaults: defaults)
            needsScrubWrite = true
        } else if let storedRelayToken = FeishuCredentialStore.loadRelayAuthToken(defaults: defaults) {
            value.webTerminalRelayAuthToken = storedRelayToken
        }

        if needsScrubWrite {
            var scrubbed = value
            scrubbed.appSecret = ""
            scrubbed.webTerminalRelayAuthToken = ""
            if let cleanData = try? JSONEncoder().encode(scrubbed) {
                defaults.set(cleanData, forKey: defaultsKey)
            }
        }
        return value
    }

    func save(_ defaults: UserDefaults, postNotification: Bool = true) {
        guard format == Self.standard.format else { return }
        if !trimmedAppID.isEmpty {
            FeishuCredentialStore.saveSecret(trimmedAppSecret, for: trimmedAppID, defaults: defaults)
        }
        FeishuCredentialStore.saveRelayAuthToken(trimmedWebTerminalRelayAuthToken, defaults: defaults)
        var scrubbed = self
        scrubbed.appSecret = ""
        scrubbed.webTerminalRelayAuthToken = ""
        scrubbed.scheduleWorkspaceName = resolvedScheduleWorkspaceName
        if let data = try? JSONEncoder().encode(scrubbed) {
            defaults.set(data, forKey: Self.defaultsKey)
        }
        if postNotification {
            NotificationCenter.default.post(name: Self.didChange, object: defaults)
        }
    }
}
