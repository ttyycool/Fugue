import Darwin
import Foundation
import FugueControlProtocol

struct FeishuUserOAuthRecord: Codable, Equatable, Sendable {
    var appID: String
    var domain: FeishuBridgeDomain
    var openID: String
    var userName: String?
    var accessToken: String
    var refreshToken: String
    var tokenType: String
    var expiresAt: Date
    var refreshExpiresAt: Date?
    var grantedScopes: [String]
    var updatedAt: Date

    var grantedScopeSet: Set<String> {
        Set(grantedScopes.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
    }

    func isAccessTokenValid(at now: Date = Date(), buffer: TimeInterval = 300) -> Bool {
        !accessToken.isEmpty && expiresAt > now.addingTimeInterval(buffer)
    }

    func isRefreshable(at now: Date = Date(), buffer: TimeInterval = 300) -> Bool {
        guard !refreshToken.isEmpty else { return false }
        if let refreshExpiresAt {
            return refreshExpiresAt > now.addingTimeInterval(buffer)
        }
        return true
    }

    /// Proactive keepalive: refresh before the rolling 7-day Feishu refresh token expires
    /// (refresh after 48h since last update, or if refresh token has < 72h left, or access token < 5m left).
    func needsKeepaliveRefresh(at now: Date = Date()) -> Bool {
        guard isRefreshable(at: now, buffer: 60) else { return false }
        if !isAccessTokenValid(at: now, buffer: 300) {
            return true
        }
        if now.timeIntervalSince(updatedAt) >= 48 * 3600 {
            return true
        }
        if let refreshExpiresAt, refreshExpiresAt.timeIntervalSince(now) <= 72 * 3600 {
            return true
        }
        return false
    }

    /// Non-sensitive status representation safe for logs, CLI status output, and Settings UI.
    /// Never includes `accessToken` or `refreshToken`.
    func redactedSummary(at now: Date = Date()) -> [String: Any] {
        let iso = ISO8601DateFormatter()
        var out: [String: Any] = [
            "app_id": appID,
            "domain": domain.rawValue,
            "open_id": openID,
            "granted_scopes": grantedScopes.sorted(),
            "granted_scopes_count": grantedScopes.count,
            "expires_at": iso.string(from: expiresAt),
            "access_valid": isAccessTokenValid(at: now),
            "refreshable": isRefreshable(at: now),
            "updated_at": iso.string(from: updatedAt),
        ]
        if let userName, !userName.isEmpty {
            out["user_name"] = userName
        }
        if let refreshExpiresAt {
            out["refresh_expires_at"] = iso.string(from: refreshExpiresAt)
        }
        return out
    }
}

/// Secure per-(appID, openID) storage for Feishu User OAuth credentials and monotonic revoke epochs.
/// Uses atomic `0o600` regular-file persistence (`O_NOFOLLOW`) in `0o700` secrets directory,
/// or pure in-memory isolation when `vaultURL == nil` (used by unit tests).
final class FeishuUserOAuthStore: @unchecked Sendable {
    enum SaveOutcome: Equatable, Sendable {
        case saved(FeishuUserOAuthRecord)
        case revoked
        case scopeDowngrade(dropped: [String])
        case superseded(FeishuUserOAuthRecord)
    }

    private struct VaultDocument: Codable {
        var format: Int = 1
        var records: [String: FeishuUserOAuthRecord] = [:]
        var epochs: [String: UInt64] = [:]
    }

    private let lock = NSLock()
    let vaultURL: URL?
    private var document: VaultDocument

    static var defaultVaultURL: URL {
        FugueStateDirectory.effectiveHomeDirectoryURL()
            .appendingPathComponent("Library/Application Support/Fugue/secrets/feishu-user-oauth.json")
    }

    init(vaultURL: URL? = defaultVaultURL) {
        self.vaultURL = vaultURL
        if let vaultURL, let loaded = Self.loadVault(at: vaultURL) {
            self.document = loaded
        } else {
            self.document = VaultDocument()
        }
    }

    static func recordKey(appID: String, openID: String) -> String {
        "\(appID.trimmingCharacters(in: .whitespacesAndNewlines)):\(openID.trimmingCharacters(in: .whitespacesAndNewlines))"
    }

    func authEpoch(appID: String, openID: String) -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        reloadFromDiskLocked()
        return document.epochs[Self.recordKey(appID: appID, openID: openID)] ?? 0
    }

    func record(appID: String, domain: FeishuBridgeDomain, openID: String) -> FeishuUserOAuthRecord? {
        let cleanApp = appID.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanOpen = openID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanApp.isEmpty, !cleanOpen.isEmpty else { return nil }
        lock.lock()
        defer { lock.unlock() }
        reloadFromDiskLocked()
        guard let rec = document.records[Self.recordKey(appID: cleanApp, openID: cleanOpen)],
              rec.appID == cleanApp,
              rec.domain == domain,
              rec.openID == cleanOpen else {
            return nil
        }
        return rec
    }

    func listRecords(appID: String, domain: FeishuBridgeDomain) -> [FeishuUserOAuthRecord] {
        let cleanApp = appID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanApp.isEmpty else { return [] }
        lock.lock()
        defer { lock.unlock() }
        reloadFromDiskLocked()
        return document.records.values
            .filter { $0.appID == cleanApp && $0.domain == domain }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    func saveRecord(
        _ record: FeishuUserOAuthRecord,
        expectedEpoch: UInt64,
        expectedPrevious: FeishuUserOAuthRecord? = nil,
        allowScopeNarrowing: Bool = false
    ) -> SaveOutcome {
        let key = Self.recordKey(appID: record.appID, openID: record.openID)
        lock.lock()
        defer { lock.unlock() }
        reloadFromDiskLocked()

        let currentEpoch = document.epochs[key] ?? 0
        guard currentEpoch == expectedEpoch else {
            return .revoked
        }

        let current = document.records[key]
        if let expectedPrevious {
            guard let current else {
                return .revoked
            }
            if current.accessToken != expectedPrevious.accessToken
                || current.refreshToken != expectedPrevious.refreshToken
                || current.expiresAt != expectedPrevious.expiresAt {
                return .superseded(current)
            }
        }

        if !allowScopeNarrowing, let current, current.domain == record.domain {
            let dropped = current.grantedScopeSet.subtracting(record.grantedScopeSet).sorted()
            if !dropped.isEmpty {
                return .scopeDowngrade(dropped: dropped)
            }
        }

        document.records[key] = record
        persistToDiskLocked()
        return .saved(record)
    }

    @discardableResult
    func revoke(appID: String, domain: FeishuBridgeDomain, openID: String) -> Bool {
        let key = Self.recordKey(appID: appID, openID: openID)
        lock.lock()
        defer { lock.unlock() }
        reloadFromDiskLocked()
        document.epochs[key] = (document.epochs[key] ?? 0) &+ 1
        let removed: Bool
        if let existing = document.records[key], existing.domain == domain {
            document.records.removeValue(forKey: key)
            removed = true
        } else {
            removed = false
        }
        persistToDiskLocked()
        return removed
    }

    // MARK: - Private Atomic 0o600 Persistence

    private func reloadFromDiskLocked() {
        guard let vaultURL else { return }
        if let fresh = Self.loadVault(at: vaultURL) {
            document = fresh
        }
    }

    private func persistToDiskLocked() {
        guard let vaultURL else { return }
        let dir = vaultURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            return
        }
        _ = chmod(dir.path, 0o700)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(document) else { return }
        _ = Self.writeAtomicRestrictedFile(data, to: vaultURL)
    }

    private static func loadVault(at url: URL) -> VaultDocument? {
        guard let data = readRegularFileNoFollow(at: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(VaultDocument.self, from: data)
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

    @discardableResult
    private static func writeAtomicRestrictedFile(_ data: Data, to url: URL) -> Bool {
        let dir = url.deletingLastPathComponent()
        let tempURL = dir.appendingPathComponent(".feishu-user-oauth.\(UUID().uuidString).tmp")
        let fd = Darwin.open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
        guard fd >= 0 else { return false }
        var committed = false
        defer {
            if !committed { _ = Darwin.unlink(tempURL.path) }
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
        guard wroteAll, synced, closed else { return false }
        guard Darwin.rename(tempURL.path, url.path) == 0 else { return false }
        committed = true
        return true
    }
}
