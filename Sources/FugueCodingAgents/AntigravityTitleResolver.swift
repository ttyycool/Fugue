import CTerminal
import Darwin
import Foundation
import FugueFoundation
import os
import SQLite3

/// Normalizes session titles across coding agents (`claude`, `codex`, `agy`, etc.)
/// so Tabs, Sidebar rows, and PaneHeaders all show `<Session Title> <gray path>`.
public enum AgentTitleNormalizer: Sendable {
    private static let spinnerDingbats: Set<Unicode.Scalar> = Set("✢✳✶✻✽◐◓◑◒·•⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏".unicodeScalars)
    private static let claudeDingbatPrefixes = ["✳", "✢", "✶", "✻", "✽"]
    private static let codexActivityOrGenericWords: Set<String> = [
        "codex", "openai codex", "trae", "traex", "trae cli", "trae-cli", "trae-agent",
        "idle", "working", "running", "thinking",
        "waiting", "done", "paused", "ready", "error", "active", "busy",
    ]

    public static func hasClaudeDingbatPrefix(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        for prefix in claudeDingbatPrefixes {
            if trimmed == prefix || trimmed.hasPrefix(prefix + " ") {
                return true
            }
        }
        return false
    }

    public static func isClaudePane(programName: String, oscTitle: String) -> Bool {
        CodingAgent.normalizedProgramName(programName) == "claude" || hasClaudeDingbatPrefix(oscTitle)
    }

    public static func showsDirectoryBesideReportedTitle(programName: String, oscTitle: String) -> Bool {
        let normalized = CodingAgent.normalizedProgramName(programName)
        return CodingAgent.exact(programName: normalized) != nil || hasClaudeDingbatPrefix(oscTitle)
    }

    public static func sanitizedClaudeTitle(_ raw: String) -> String {
        let stripped = stripLeadingSpinnersAndSpaces(raw)
        let singleLine = collapseWhitespace(stripped)
        let lower = singleLine.lowercased()
        if singleLine.isEmpty || lower == "claude" || lower == "claude code" {
            return "Claude Code"
        }
        return truncate(singleLine, maxLength: 80)
    }

    public static func sanitizedCodexOSCTitle(_ raw: String, cwd: String, fallbackTitle: String = "Codex") -> String {
        let projectName = URL(fileURLWithPath: cwd).lastPathComponent
        let abbreviatedPath = FuguePaths.abbreviatedPath(cwd, home: FuguePaths.effectiveHomeDirectoryURL().path)
        let segments = splitCodexSegments(raw)

        for segment in segments {
            let clean = collapseWhitespace(stripEdgeSpinnersAndSpaces(segment))
            if clean.isEmpty || isUUID36(clean) || isShortenedUUID(clean) { continue }
            let trimmedGenericKey = clean.trimmingCharacters(in: CharacterSet(charactersIn: ".…")).lowercased()
            if codexActivityOrGenericWords.contains(trimmedGenericKey) { continue }
            if !projectName.isEmpty && projectName != "/" && clean.caseInsensitiveCompare(projectName) == .orderedSame {
                continue
            }
            if clean == abbreviatedPath || clean == cwd { continue }
            return truncate(clean, maxLength: 80)
        }
        return fallbackTitle
    }

    /// The thread id Codex shows in its title, whole or cut short ("… | build-tools-platform |
    /// 01a25e98-f090-7c9c-bb16-d264e..."), lowercased: the start of the id of the conversation this
    /// Codex runs. Nil when the title shows none.
    public static func codexThreadIDPrefix(in title: String) -> String? {
        if let full = extractUUID36(from: title) { return full.lowercased() }
        for segment in splitCodexSegments(title) {
            let clean = collapseWhitespace(stripEdgeSpinnersAndSpaces(segment))
            if isShortenedUUID(clean) {
                return clean.trimmingCharacters(in: CharacterSet(charactersIn: ".…")).lowercased()
            }
        }
        return nil
    }

    /// Whether a thread found by correlating the Codex process with the threads its app-server
    /// holds can be this Codex's: its id must start as the title shows. The app-server holds the
    /// threads of every Codex in the folder, and a new conversation with nothing written yet
    /// otherwise matched another tab's busy thread and took its title.
    public static func codexTitleAdmitsThread(_ threadID: String, oscTitle: String) -> Bool {
        guard let prefix = codexThreadIDPrefix(in: oscTitle) else { return true }
        return threadID.lowercased().hasPrefix(prefix)
    }

    /// A thread id Codex cut short for a title ("01a24b98-088d-7c7b-84ac-56aa7..."): a new
    /// conversation, not a name.
    public static func isShortenedUUID(_ text: String) -> Bool {
        let body = text.trimmingCharacters(in: CharacterSet(charactersIn: ".…"))
        guard body.count >= 18, body.count < 36, body.count < text.count else { return false }
        return body.range(of: #"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}(-[0-9a-fA-F]{0,4}(-[0-9a-fA-F]{0,12})?)?$"#,
                          options: .regularExpression) != nil
    }

    public static func isUUID36(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        guard bytes.count == 36 else { return false }
        return isUUID36Bytes(bytes, at: 0)
    }

    public static func extractUUID36(from text: String) -> String? {
        let bytes = Array(text.utf8)
        guard bytes.count >= 36 else { return nil }
        for start in 0...(bytes.count - 36) {
            if start > 0 && isHexByte(bytes[start - 1]) { continue }
            let end = start + 36
            if end < bytes.count && isHexByte(bytes[end]) { continue }
            if isUUID36Bytes(bytes, at: start) {
                return String(bytes: bytes[start..<end], encoding: .utf8)
            }
        }
        return nil
    }

    public static func normalizedSingleLineTitle(_ raw: String, maxLength: Int = 80) -> String? {
        let singleLine = collapseWhitespace(raw)
        guard !singleLine.isEmpty else { return nil }
        return truncate(singleLine, maxLength: maxLength)
    }

    public static func normalizedPreviewLine(_ raw: String, maxLength: Int = 48) -> String? {
        for line in raw.components(separatedBy: .newlines) {
            let clean = collapseWhitespace(line)
            if clean.isEmpty { continue }
            if clean.hasPrefix("[plan review]") || clean.hasPrefix("<") || clean.hasPrefix("--NATIVE-AUTOMATION--") { continue }
            if clean.hasPrefix("/") && !clean.contains(" ") { continue }
            return truncate(clean, maxLength: maxLength)
        }
        return nil
    }

    public static func collapseWhitespace(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        var pendingSpace = false
        for scalar in text.unicodeScalars {
            if scalar.properties.isWhitespace || scalar.properties.generalCategory == .control {
                if !scalars.isEmpty { pendingSpace = true }
            } else {
                if pendingSpace {
                    scalars.append(" ")
                    pendingSpace = false
                }
                scalars.append(scalar)
            }
        }
        return String(scalars)
    }

    public static func truncate(_ text: String, maxLength: Int) -> String {
        guard text.count > maxLength, maxLength > 1 else { return text }
        let prefix = text.prefix(maxLength - 1).trimmingCharacters(in: .whitespaces)
        return String(prefix) + "…"
    }

    private static func stripLeadingSpinnersAndSpaces(_ text: String) -> String {
        var scalars = text.unicodeScalars[...]
        while let first = scalars.first,
              first.properties.isWhitespace || first.properties.generalCategory == .control || spinnerDingbats.contains(first) {
            scalars = scalars.dropFirst()
        }
        return String(scalars)
    }

    private static func stripEdgeSpinnersAndSpaces(_ text: String) -> String {
        var scalars = text.unicodeScalars[...]
        while let first = scalars.first,
              first.properties.isWhitespace || first.properties.generalCategory == .control || spinnerDingbats.contains(first) {
            scalars = scalars.dropFirst()
        }
        while let last = scalars.last,
              last.properties.isWhitespace || last.properties.generalCategory == .control || spinnerDingbats.contains(last) {
            scalars = scalars.dropLast()
        }
        return String(scalars)
    }

    private static func splitCodexSegments(_ raw: String) -> [String] {
        var parts = [raw]
        for separator in [" · ", " | ", " — "] {
            parts = parts.flatMap { $0.components(separatedBy: separator) }
        }
        return parts
    }

    private static func isHexByte(_ byte: UInt8) -> Bool {
        (byte >= 48 && byte <= 57) || (byte >= 65 && byte <= 70) || (byte >= 97 && byte <= 102)
    }

    private static func isUUID36Bytes(_ bytes: [UInt8], at start: Int) -> Bool {
        for i in 0..<36 {
            let b = bytes[start + i]
            if i == 8 || i == 13 || i == 18 || i == 23 {
                if b != 45 { return false }
            } else if !isHexByte(b) {
                return false
            }
        }
        return true
    }
}

/// Generic synchronous Swift wrapper over `tc_process_group_foreach_open_vnode`.
public enum ProcessOpenFileScanner: Sendable {
    @discardableResult
    public static func forEachOpenVnode(
        pid: Int32,
        foregroundGroup: Int32 = 0,
        highestFirst: Bool = true,
        visitor: (String) -> Bool
    ) -> Bool {
        guard pid > 0 || foregroundGroup > 0 else { return false }
        return withoutActuallyEscaping(visitor) { escapingVisitor in
            var box = escapingVisitor
            return withUnsafeMutablePointer(to: &box) { contextPtr in
                tc_process_group_foreach_open_vnode(pid, foregroundGroup, highestFirst, { rawPath, rawContext in
                    guard let rawPath, let rawContext else { return false }
                    let path = String(cString: rawPath)
                    guard !path.isEmpty else { return false }
                    return rawContext.assumingMemoryBound(to: ((String) -> Bool).self).pointee(path)
                }, contextPtr)
            }
        }
    }

    public static func processCWDAndStartTime(
        pid: Int32,
        foregroundGroup: Int32 = 0
    ) -> (cwd: String?, startTime: TimeInterval?) {
        guard pid > 0 || foregroundGroup > 0 else { return (nil, nil) }
        var cwdBuffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) + 1)
        var startSeconds: Double = 0
        let ok = cwdBuffer.withUnsafeMutableBufferPointer { buf in
            tc_process_group_cwd_and_start_time(pid, foregroundGroup, buf.baseAddress, buf.count, &startSeconds)
        }
        guard ok else { return (nil, nil) }
        let rawCWD = cwdBuffer.withUnsafeBufferPointer { buf -> String in
            guard let base = buf.baseAddress else { return "" }
            return String(cString: base)
        }
        let cwd = rawCWD.isEmpty ? nil : rawCWD
        let startTime: TimeInterval? = startSeconds > 0 ? startSeconds : nil
        return (cwd, startTime)
    }
}

/// Agent-specific open-vnode path matchers migrated out of `CTerminal` into Swift.
/// All process-group scans run with `highestFirst = true` so the most recently opened
/// descriptor wins (e.g. after `/resume`).
public enum AgentOpenFileMatcher: Sendable {
    public enum AntigravityMatch: Equatable, Sendable {
        case primary(conversationID: String, dataDirectory: URL?)
    }

    public enum CodexMatch: Equatable, Sendable {
        case primary(threadID: String, dataDirectory: URL?)
        case fallback(threadID: String, dataDirectory: URL?)
    }

    /// Matches an Antigravity CLI active-conversation presence lock:
    /// `.../presence/<id>.lock` (either under `/antigravity-cli/presence/` or with a 36-char UUID).
    ///
    /// Note: `.../antigravity-cli/conversations/<id>.db` is intentionally NOT matched. During startup
    /// summary reconciliation, `ListConversations`, `/resume` listing, and subagent runs, `agy` opens
    /// dozens or hundreds of historical `.db` files from unrelated workspaces while holding no
    /// `presence/<id>.lock` yet. Treating open `.db` descriptors as an active conversation hijacks
    /// fresh sessions with old transcripts from other directories.
    public static func matchAntigravityPath(_ path: String) -> AntigravityMatch? {
        guard let presenceRange = path.range(of: "/presence/") else { return nil }
        let remainder = path[presenceRange.upperBound...]
        guard remainder.hasSuffix(".lock") else { return nil }
        let idSlice = remainder.dropLast(5)
        guard !idSlice.isEmpty, !idSlice.contains("/") else { return nil }
        let conversationID = String(idSlice)
        guard path.contains("/antigravity-cli/presence/") || AgentTitleNormalizer.isUUID36(conversationID) else {
            return nil
        }
        let dirPrefix = String(path[..<presenceRange.lowerBound])
        let dataDirectory = dirPrefix.isEmpty ? nil : URL(fileURLWithPath: dirPrefix, isDirectory: true)
        return .primary(conversationID: conversationID, dataDirectory: dataDirectory)
    }

    /// Matches a Codex CLI / TRAE CLI open file path:
    /// - Primary: `.../thread-writer-locks/<uuid>.lock` or `.../thread-lifecycle-locks/<uuid>.lock`.
    /// - Fallback: `.../sessions/.../rollout-...-<uuid>.jsonl` (separator `-`, `/`, or `_` before the 36-char UUID).
    public static func matchCodexPath(_ path: String) -> CodexMatch? {
        let lockRange = path.range(of: "/thread-writer-locks/") ?? path.range(of: "/thread-lifecycle-locks/")
        if let lockRange {
            let remainder = path[lockRange.upperBound...]
            if remainder.utf8.count == 41, remainder.hasSuffix(".lock") {
                let threadID = String(remainder.dropLast(5))
                if AgentTitleNormalizer.isUUID36(threadID) {
                    let dirPrefix = String(path[..<lockRange.lowerBound])
                    let dataDirectory = dirPrefix.isEmpty ? nil : URL(fileURLWithPath: dirPrefix, isDirectory: true)
                    return .primary(threadID: threadID, dataDirectory: dataDirectory)
                }
            }
        }

        if let sessionsRange = path.range(of: "/sessions/") {
            let after = path[sessionsRange.upperBound...]
            let utf8 = Array(after.utf8)
            if utf8.count >= 43, after.hasSuffix(".jsonl") {
                let uuidStart = utf8.count - 6 - 36
                let sep = utf8[uuidStart - 1]
                if sep == UInt8(ascii: "-") || sep == UInt8(ascii: "/") || sep == UInt8(ascii: "_") {
                    if let threadID = String(bytes: utf8[uuidStart..<(uuidStart + 36)], encoding: .utf8),
                       AgentTitleNormalizer.isUUID36(threadID) {
                        let dirPrefix = String(path[..<sessionsRange.lowerBound])
                        let dataDirectory = dirPrefix.isEmpty ? nil : URL(fileURLWithPath: dirPrefix, isDirectory: true)
                        return .fallback(threadID: threadID, dataDirectory: dataDirectory)
                    }
                }
            }
        }
        return nil
    }

    /// Matches a Cursor CLI chat store path (`.../chats/<32-hex>/<uuid>/store.db{,-wal,-shm}`)
    /// and normalizes `-wal`/`-shm` back to `.../store.db`.
    public static func matchCursorChatStorePath(_ path: String) -> String? {
        guard let chatsRange = path.range(of: "/chats/") else { return nil }
        let afterChats = path[chatsRange.upperBound...]
        let utf8 = Array(afterChats.utf8)
        guard utf8.count >= 32 + 1 + 36 + 9 else { return nil }
        for index in 0..<32 {
            let byte = utf8[index]
            let isLowerHex = (byte >= 48 && byte <= 57) || (byte >= 97 && byte <= 102)
            if !isLowerHex { return nil }
        }
        guard utf8[32] == 47 else { return nil }
        guard let uuid = String(bytes: utf8[33..<69], encoding: .utf8),
              AgentTitleNormalizer.isUUID36(uuid) else { return nil }
        guard let fileTail = String(bytes: utf8[69...], encoding: .utf8),
              fileTail == "/store.db" || fileTail == "/store.db-wal" || fileTail == "/store.db-shm" else {
            return nil
        }
        let prefix = String(path[..<chatsRange.upperBound])
        guard let hashAndUUID = String(bytes: utf8[0..<69], encoding: .utf8) else { return nil }
        return prefix + hashAndUUID + "/store.db"
    }

    public static func locateAntigravityConversation(forProcess pid: Int32) -> (conversationID: String, dataDirectory: URL?)? {
        guard pid > 0 else { return nil }
        let rawGroup = Darwin.getpgid(pid)
        let pgrp: Int32 = rawGroup > 0 ? rawGroup : 0
        var primary: (conversationID: String, dataDirectory: URL?)?
        ProcessOpenFileScanner.forEachOpenVnode(pid: pid, foregroundGroup: pgrp, highestFirst: true) { path in
            guard case let .primary(conversationID, dataDirectory) = matchAntigravityPath(path) else {
                return false
            }
            primary = (conversationID, dataDirectory)
            return true
        }
        return primary
    }

    /// Infers a Codex / TRAE data directory from a TUI process's open SQLite handles
    /// (`state_<N>.sqlite`, `logs_<N>.sqlite`, `queue_<N>.sqlite`, `memories_<N>.sqlite`, `goals_<N>.sqlite`)
    /// when the process connects to a managed `codex app-server` daemon and holds no thread lock itself.
    public static func matchCodexDataDirectory(_ path: String) -> URL? {
        guard let slash = path.lastIndex(of: "/"), slash > path.startIndex else { return nil }
        var name = String(path[path.index(after: slash)...])
        for suffix in ["-wal", "-shm"] where name.hasSuffix(suffix) {
            name.removeLast(suffix.count)
            break
        }
        guard name.hasSuffix(".sqlite") else { return nil }
        let stem = String(name.dropLast(7))
        let isKnownStore: Bool
        if stem == "state" || stem == "logs" {
            isKnownStore = true
        } else {
            let prefixes = ["state_", "logs_", "queue_", "memories_", "goals_", "thread_history_"]
            isKnownStore = prefixes.contains { prefix in
                guard stem.hasPrefix(prefix) else { return false }
                let rest = stem.dropFirst(prefix.count)
                return !rest.isEmpty && rest.allSatisfy(\.isNumber)
            }
        }
        guard isKnownStore else { return nil }
        let dirPath = String(path[..<slash])
        guard !dirPath.isEmpty else { return nil }
        let fm = FileManager.default
        let looksLikeCodexRoot =
            fm.fileExists(atPath: dirPath + "/sessions")
            || fm.fileExists(atPath: dirPath + "/app-server-daemon")
            || fm.fileExists(atPath: dirPath + "/thread-writer-locks")
            || fm.fileExists(atPath: dirPath + "/thread-lifecycle-locks")
        guard looksLikeCodexRoot else { return nil }
        return URL(fileURLWithPath: dirPath, isDirectory: true)
    }

    /// Scans `(pid, foregroundGroup)` once, returning any direct thread lock / rollout match plus
    /// any inferred Codex data directory (from open `state_*.sqlite` / `logs_*.sqlite` handles).
    public static func locateCodexThreadAndDataDirectory(
        forProcess pid: Int32,
        foregroundGroup: Int32
    ) -> (directMatch: CodexResolvedThreadLocation?, inferredDataDirectory: URL?) {
        guard pid > 0 || foregroundGroup > 0 else { return (nil, nil) }
        var primary: CodexResolvedThreadLocation?
        var fallback: CodexResolvedThreadLocation?
        var inferredDataDirectory: URL?
        ProcessOpenFileScanner.forEachOpenVnode(pid: pid, foregroundGroup: foregroundGroup, highestFirst: true) { path in
            if let matched = matchCodexPath(path) {
                switch matched {
                case let .primary(threadID, dataDirectory):
                    primary = CodexResolvedThreadLocation(threadID: threadID, dataDirectory: dataDirectory, rolloutURL: nil)
                    return true
                case let .fallback(threadID, dataDirectory):
                    if fallback == nil {
                        fallback = CodexResolvedThreadLocation(
                            threadID: threadID,
                            dataDirectory: dataDirectory,
                            rolloutURL: URL(fileURLWithPath: path, isDirectory: false)
                        )
                    }
                    return false
                }
            }
            if inferredDataDirectory == nil, let dataDir = matchCodexDataDirectory(path) {
                inferredDataDirectory = dataDir
            }
            return false
        }
        return (primary ?? fallback, inferredDataDirectory)
    }

    public struct OpenDaemonThread: Equatable, Sendable {
        public let threadID: String
        public let dataDirectory: URL?
        public let rolloutURL: URL?
        public let hasLock: Bool
    }

    /// Collects every Codex thread currently held open by a managed `codex app-server` daemon
    /// (`thread-writer-locks/*.lock`, `thread-lifecycle-locks/*.lock`, and `sessions/.../rollout-*.jsonl`).
    public static func collectOpenCodexThreads(
        forDaemonPID pid: Int32,
        expectedDataDirectory: URL? = nil
    ) -> [OpenDaemonThread] {
        guard pid > 0 else { return [] }
        let expectedPath = expectedDataDirectory.map { canonicalPath($0.path) }
        var orderedIDs: [String] = []
        var byID: [String: (dataDirectory: URL?, rolloutURL: URL?, hasLock: Bool)] = [:]

        ProcessOpenFileScanner.forEachOpenVnode(pid: pid, foregroundGroup: 0, highestFirst: true) { path in
            guard let matched = matchCodexPath(path) else { return false }
            let threadID: String
            let dataDirectory: URL?
            let rolloutURL: URL?
            let isLock: Bool
            switch matched {
            case let .primary(id, dir):
                threadID = id
                dataDirectory = dir
                rolloutURL = nil
                isLock = true
            case let .fallback(id, dir):
                threadID = id
                dataDirectory = dir
                rolloutURL = URL(fileURLWithPath: path, isDirectory: false)
                isLock = false
            }
            if let expectedPath, let dataDirectory, canonicalPath(dataDirectory.path) != expectedPath {
                return false
            }
            if var existing = byID[threadID] {
                existing.hasLock = existing.hasLock || isLock
                if existing.rolloutURL == nil { existing.rolloutURL = rolloutURL }
                if existing.dataDirectory == nil { existing.dataDirectory = dataDirectory }
                byID[threadID] = existing
            } else {
                orderedIDs.append(threadID)
                byID[threadID] = (dataDirectory, rolloutURL, isLock)
            }
            return false
        }

        return orderedIDs.compactMap { id in
            guard let entry = byID[id] else { return nil }
            return OpenDaemonThread(
                threadID: id,
                dataDirectory: entry.dataDirectory ?? expectedDataDirectory,
                rolloutURL: entry.rolloutURL,
                hasLock: entry.hasLock
            )
        }
    }

    fileprivate static func canonicalPath(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        return URL(fileURLWithPath: raw).resolvingSymlinksInPath().standardizedFileURL.path
    }

    public static func locateCursorChatStore(forProcess pid: Int32, foregroundGroup: Int32) -> String? {
        guard pid > 0 || foregroundGroup > 0 else { return nil }
        var storePath: String?
        ProcessOpenFileScanner.forEachOpenVnode(pid: pid, foregroundGroup: foregroundGroup, highestFirst: true) { path in
            guard let normalized = matchCursorChatStorePath(path) else { return false }
            storePath = normalized
            return true
        }
        return storePath
    }
}

/// Resolves the live conversation title for an Antigravity CLI (`agy`) process
/// from its open `presence/<conversation_id>.lock` descriptor and SQLite WAL
/// summary store (`conversation_summaries.db`).
public final class AntigravityTitleResolver: @unchecked Sendable {
    public static let shared = AntigravityTitleResolver()
    public static let fdCacheTTL: TimeInterval = 12.0
    /// Short TTL for misses so a newly started `agy` process picks up its `presence/<id>.lock`
    /// promptly once the user starts or resumes a conversation.
    public static let negativeFDCacheTTL: TimeInterval = 2.0
    private static let maxFDCacheEntries = 128
    private static let maxTitleCacheEntries = 256

    private struct CacheKey: Hashable {
        let directory: String
        let conversationID: String
    }

    private struct CachedTitle {
        let stamp: SQLiteQueryOnlyReader.FileStamp
        let title: String?
    }

    private struct CachedFDLocation {
        let location: (conversationID: String, dataDirectory: URL?)?
    }

    private let titleCache = LockedLRUCache<CacheKey, CachedTitle>(capacity: maxTitleCacheEntries)
    private let fdCache: LockedTTLCache<Int32, CachedFDLocation>
    private let scanCounter = OSAllocatedUnfairLock(initialState: 0)

    public var fdScanCountForTesting: Int {
        scanCounter.withLock { $0 }
    }

    public init(uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.fdCache = LockedTTLCache<Int32, CachedFDLocation>(
            capacity: Self.maxFDCacheEntries,
            defaultTTL: Self.fdCacheTTL,
            now: uptime
        )
    }

    public func conversationLocation(forProcess pid: Int32, bypassCache: Bool = false) -> (conversationID: String, dataDirectory: URL?)? {
        guard pid > 0 else { return nil }

        if !bypassCache, let cached = fdCache.value(for: pid) {
            return cached.location
        }

        let location = AgentOpenFileMatcher.locateAntigravityConversation(forProcess: pid)
        scanCounter.withLock { $0 += 1 }
        let ttl = location == nil ? Self.negativeFDCacheTTL : Self.fdCacheTTL
        fdCache.set(CachedFDLocation(location: location), for: pid, ttl: ttl)
        return location
    }

    public func invalidateProcess(_ pid: Int32) {
        invalidateFDCache(forProcess: pid)
    }

    public func invalidateFDCache(forProcess pid: Int32, foregroundGroup: Int32 = 0) {
        if pid > 0 {
            _ = fdCache.removeValue(forKey: pid)
        }
        if foregroundGroup > 0, foregroundGroup != pid {
            _ = fdCache.removeValue(forKey: foregroundGroup)
        }
    }

    public func title(forProcess pid: Int32, bypassCache: Bool = false) -> String? {
        guard let location = conversationLocation(forProcess: pid, bypassCache: bypassCache) else { return nil }
        return resolveTitle(conversationID: location.conversationID, dataDirectory: location.dataDirectory)
    }

    public func resolveTitle(conversationID: String, dataDirectory: URL? = nil) -> String? {
        guard !conversationID.isEmpty else { return nil }
        let directory = (dataDirectory ?? FuguePaths.effectiveHomeDirectoryURL()
            .appendingPathComponent(".gemini/antigravity-cli", isDirectory: true)).standardizedFileURL
        let dbURL = directory.appendingPathComponent("conversation_summaries.db", isDirectory: false)
        let walURL = directory.appendingPathComponent("conversation_summaries.db-wal", isDirectory: false)

        guard let stamp = SQLiteQueryOnlyReader.statPair(dbPath: dbURL.path, walPath: walURL.path) else {
            return nil
        }

        let key = CacheKey(directory: directory.path, conversationID: conversationID)
        if let cached = titleCache.value(for: key), cached.stamp == stamp {
            return cached.title
        }

        let resolved = Self.queryTitle(dbPath: dbURL.path, conversationID: conversationID)
        titleCache.set(CachedTitle(stamp: stamp, title: resolved), for: key)
        return resolved
    }

    private static func queryTitle(dbPath: String, conversationID: String) -> String? {
        SQLiteQueryOnlyReader.withConnection(dbPath: dbPath) { db in
            let sql = "SELECT title, preview, parent_conversation_id FROM conversation_summaries WHERE conversation_id = ?1 LIMIT 1;"
            return SQLiteQueryOnlyReader.withStatement(db, sql: sql) { stmt in
                var currentID = conversationID
                var visited: Set<String> = []
                var bestFallbackRow: (title: String, preview: String)?

                for _ in 0..<4 {
                    guard !currentID.isEmpty, visited.insert(currentID).inserted else { break }
                    sqlite3_reset(stmt)
                    sqlite3_clear_bindings(stmt)
                    guard SQLiteQueryOnlyReader.bindText(stmt, index: 1, value: currentID) == SQLITE_OK,
                          sqlite3_step(stmt) == SQLITE_ROW else { break }

                    let titleText = SQLiteQueryOnlyReader.columnString(stmt, index: 0)
                    let previewText = SQLiteQueryOnlyReader.columnString(stmt, index: 1)
                    let parentID = SQLiteQueryOnlyReader.columnString(stmt, index: 2).trimmingCharacters(in: .whitespacesAndNewlines)

                    bestFallbackRow = (titleText, previewText)
                    if parentID.isEmpty { break }
                    currentID = parentID
                }

                guard let row = bestFallbackRow else { return nil }
                if let cleanTitle = AgentTitleNormalizer.normalizedSingleLineTitle(row.title) {
                    return cleanTitle
                }
                return AgentTitleNormalizer.normalizedPreviewLine(row.preview)
            }
        }
    }
}

/// Resolved Codex / TRAE thread location, carrying an optional direct rollout path when
/// already discovered via open descriptors or `state_<N>.sqlite`.
public struct CodexResolvedThreadLocation: Equatable, Sendable {
    public let threadID: String
    public let dataDirectory: URL?
    public let rolloutURL: URL?

    public init(threadID: String, dataDirectory: URL? = nil, rolloutURL: URL? = nil) {
        self.threadID = threadID
        self.dataDirectory = dataDirectory
        self.rolloutURL = rolloutURL
    }
}

/// Metadata candidate evaluated when correlating a Codex TUI client process with an active
/// thread hosted by the shared `codex app-server` daemon.
public struct CodexDaemonThreadCandidate: Equatable, Sendable {
    public let threadID: String
    public let cwd: String
    public let rolloutPath: String?
    public let originator: String
    public let source: String
    public let createdAt: TimeInterval?
    public let updatedAt: TimeInterval?
    public let lockTimestamp: TimeInterval?
    public let archived: Bool
    public let verifiedHeldByDaemon: Bool

    public init(
        threadID: String,
        cwd: String,
        rolloutPath: String? = nil,
        originator: String = "",
        source: String = "",
        createdAt: TimeInterval? = nil,
        updatedAt: TimeInterval? = nil,
        lockTimestamp: TimeInterval? = nil,
        archived: Bool = false,
        verifiedHeldByDaemon: Bool = true
    ) {
        self.threadID = threadID
        self.cwd = cwd
        self.rolloutPath = rolloutPath
        self.originator = originator
        self.source = source
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.lockTimestamp = lockTimestamp
        self.archived = archived
        self.verifiedHeldByDaemon = verifiedHeldByDaemon
    }
}

/// Resolves the clean session title and live thread location for a Codex CLI / TRAE CLI process
/// across both standalone processes (open `thread-writer-locks/<uuid>.lock` / `rollout-*.jsonl`)
/// and managed `codex app-server` daemon clients, with schema-adaptive SQLite and `session_meta`
/// fallbacks so any unavailable or changed layer degrades cleanly without failing Track B.
public final class CodexTitleResolver: @unchecked Sendable {
    public static let shared = CodexTitleResolver()
    public static let fdCacheTTL: TimeInterval = 12.0
    /// Shorter TTL for negative (`nil`) lookups so newly launched Codex sessions pick up Track A
    /// promptly once `app-server` finishes `thread/start`.
    public static let negativeFDCacheTTL: TimeInterval = 2.0
    private static let maxFDCacheEntries = 128
    private static let maxDBPathCacheEntries = 32
    private static let maxTitleCacheEntries = 256

    public struct DaemonPIDInfo: Equatable, Sendable {
        public let pid: Int32
        public let startSeconds: TimeInterval?

        public init(pid: Int32, startSeconds: TimeInterval?) {
            self.pid = pid
            self.startSeconds = startSeconds
        }
    }

    public struct RolloutSessionMeta: Equatable, Sendable {
        public let threadID: String?
        public let cwd: String
        public let originator: String
        public let source: String
        public let createdAt: TimeInterval?

        public init(
            threadID: String?,
            cwd: String,
            originator: String,
            source: String,
            createdAt: TimeInterval?
        ) {
            self.threadID = threadID
            self.cwd = cwd
            self.originator = originator
            self.source = source
            self.createdAt = createdAt
        }
    }

    private struct CacheKey: Hashable {
        let dbPath: String
        let threadID: String
    }

    private struct DirectoryStamp: Equatable {
        let sec: Int
        let nsec: Int
    }

    private struct CachedDBPath {
        let stamp: DirectoryStamp
        let dbURL: URL?
    }

    private struct CachedThreadTitle {
        let stamp: SQLiteQueryOnlyReader.FileStamp
        let result: (foundInDB: Bool, title: String?)
    }

    private struct CachedFDEntry {
        let group: Int32
        let defaultDirPath: String
        let location: CodexResolvedThreadLocation?
    }

    private let dbPathCache = LockedLRUCache<String, CachedDBPath>(capacity: maxDBPathCacheEntries)
    private let titleCache = LockedLRUCache<CacheKey, CachedThreadTitle>(capacity: maxTitleCacheEntries)
    private let fdCache: LockedTTLCache<Int32, CachedFDEntry>
    private let scanCounter = OSAllocatedUnfairLock(initialState: 0)

    public var fdScanCountForTesting: Int {
        scanCounter.withLock { $0 }
    }

    public init(uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.fdCache = LockedTTLCache<Int32, CachedFDEntry>(
            capacity: Self.maxFDCacheEntries,
            defaultTTL: Self.fdCacheTTL,
            now: uptime
        )
    }

    public static func defaultDataDirectory() -> URL {
        if let raw = ProcessInfo.processInfo.environment["CODEX_HOME"], !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return URL(fileURLWithPath: raw, isDirectory: true).standardizedFileURL
        }
        return FuguePaths.effectiveHomeDirectoryURL().appendingPathComponent(".codex", isDirectory: true).standardizedFileURL
    }

    public static func defaultTraexDataDirectory() -> URL {
        let env = ProcessInfo.processInfo.environment
        if let raw = env["TRAECLI_HOME"], !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return URL(fileURLWithPath: raw, isDirectory: true).standardizedFileURL
        }
        if let raw = env["TRAE_HOME"], !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return URL(fileURLWithPath: raw, isDirectory: true).appendingPathComponent("cli", isDirectory: true).standardizedFileURL
        }
        return FuguePaths.effectiveHomeDirectoryURL().appendingPathComponent(".trae/cli", isDirectory: true).standardizedFileURL
    }

    public func threadLocation(
        forProcess pid: Int32,
        foregroundGroup: Int32 = 0,
        bypassCache: Bool = false
    ) -> (threadID: String, dataDirectory: URL?)? {
        guard let resolved = resolvedThreadLocation(
            forProcess: pid,
            foregroundGroup: foregroundGroup,
            defaultDirectory: nil,
            bypassCache: bypassCache
        ) else {
            return nil
        }
        return (resolved.threadID, resolved.dataDirectory)
    }

    /// Multi-layer Codex / TRAE thread locator:
    /// 1. Direct open vnode scan on `(pid, foregroundGroup)` (standalone / legacy Codex & TRAE).
    /// 2. Managed `codex app-server` daemon FD scan (`app-server-daemon/daemon.pid`) correlated
    ///    by TUI `cwd`, client originator/source, `argv` resume ID, and process start time, using
    ///    read-only `state_<N>.sqlite` with line-0 `session_meta` JSONL fallback.
    /// 3. Fallback when `daemon.pid` is absent/stale: explicit `argv` resume ID or fresh
    ///    `thread-writer-locks/*.lock` scan strictly guarded by `cwd` + post-start activity.
    /// Returns `nil` when unresolved or genuinely ambiguous so callers fall back cleanly to Track B.
    public func resolvedThreadLocation(
        forProcess pid: Int32,
        foregroundGroup: Int32 = 0,
        defaultDirectory: URL? = nil,
        bypassCache: Bool = false
    ) -> CodexResolvedThreadLocation? {
        guard pid > 0 || foregroundGroup > 0 else { return nil }
        let cacheKey = pid > 0 ? pid : -foregroundGroup
        let defaultDirPath = defaultDirectory?.standardizedFileURL.path ?? ""

        if !bypassCache,
           let cached = fdCache.value(for: cacheKey),
           cached.group == foregroundGroup,
           cached.defaultDirPath == defaultDirPath {
            return cached.location
        }

        // Layer 1: direct open lock / rollout on the TUI process group itself.
        let directScan = AgentOpenFileMatcher.locateCodexThreadAndDataDirectory(
            forProcess: pid,
            foregroundGroup: foregroundGroup
        )
        let resolved: CodexResolvedThreadLocation?
        if let directMatch = directScan.directMatch {
            resolved = directMatch
        } else {
            // Layer 2 & 3: managed `codex app-server` daemon correlation + resilient fallbacks.
            let candidateDataDirectory = (directScan.inferredDataDirectory ?? defaultDirectory ?? Self.defaultDataDirectory()).standardizedFileURL
            resolved = locateViaAppServerOrFallbacks(
                pid: pid,
                foregroundGroup: foregroundGroup,
                dataDirectory: candidateDataDirectory
            )
        }

        scanCounter.withLock { $0 += 1 }
        let ttl = resolved == nil ? Self.negativeFDCacheTTL : Self.fdCacheTTL
        fdCache.set(
            CachedFDEntry(group: foregroundGroup, defaultDirPath: defaultDirPath, location: resolved),
            for: cacheKey,
            ttl: ttl
        )
        return resolved
    }

    public func invalidateProcess(_ pid: Int32, foregroundGroup: Int32 = 0) {
        invalidateFDCache(forProcess: pid, foregroundGroup: foregroundGroup)
    }

    public func invalidateFDCache(forProcess pid: Int32, foregroundGroup: Int32 = 0) {
        if pid > 0 {
            _ = fdCache.removeValue(forKey: pid)
        }
        if foregroundGroup > 0 {
            _ = fdCache.removeValue(forKey: foregroundGroup)
            _ = fdCache.removeValue(forKey: -foregroundGroup)
        }
    }

    // MARK: - Managed `codex app-server` Daemon & Fallback Resolution

    public static func parseDaemonPIDFile(at url: URL) -> DaemonPIDInfo? {
        guard let data = try? Data(contentsOf: url),
              data.count <= 64 * 1024,
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        let pidValue: Int32?
        if let intPID = json["pid"] as? Int, intPID > 0, intPID <= Int(Int32.max) {
            pidValue = Int32(intPID)
        } else if let numPID = json["pid"] as? NSNumber, numPID.intValue > 0 {
            pidValue = numPID.int32Value
        } else {
            pidValue = nil
        }
        guard let pid = pidValue else { return nil }

        var startSeconds: TimeInterval?
        if let identity = json["processIdentity"] as? [String: Any] {
            if let sec = identity["startSeconds"] as? Double, sec > 0 {
                startSeconds = sec
            } else if let sec = identity["startSeconds"] as? Int, sec > 0 {
                startSeconds = TimeInterval(sec)
            } else if let sec = identity["startSeconds"] as? NSNumber, sec.doubleValue > 0 {
                startSeconds = sec.doubleValue
            }
        }
        return DaemonPIDInfo(pid: pid, startSeconds: startSeconds)
    }

    public static func parseRolloutSessionMeta(at url: URL) -> RolloutSessionMeta? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        // Read up to 64 KiB of the first line (session_meta includes base_instructions).
        guard let chunk = try? handle.read(upToCount: 64 * 1024), !chunk.isEmpty else { return nil }
        let lineData: Data
        if let newline = chunk.firstIndex(of: 0x0A) {
            lineData = Data(chunk[..<newline])
        } else {
            lineData = chunk
        }
        if let obj = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any],
           (obj["type"] as? String) == "session_meta",
           let payload = obj["payload"] as? [String: Any] {
            let threadID = (payload["id"] as? String) ?? (payload["session_id"] as? String)
            let cwd = (payload["cwd"] as? String) ?? ""
            let originator = (payload["originator"] as? String) ?? ""
            let source = (payload["source"] as? String) ?? ""
            let createdAt = parseISO8601Timestamp(payload["timestamp"] as? String)
                ?? parseISO8601Timestamp(obj["timestamp"] as? String)
            guard !cwd.isEmpty else { return nil }
            return RolloutSessionMeta(
                threadID: threadID,
                cwd: cwd,
                originator: originator,
                source: source,
                createdAt: createdAt
            )
        }
        // Fallback when line 0 exceeds 64 KiB (`base_instructions` truncated the closing brace):
        // extract the leading metadata fields that precede `base_instructions`.
        guard let prefixText = String(data: lineData, encoding: .utf8),
              prefixText.contains("\"session_meta\"") else {
            return nil
        }
        guard let cwd = extractJSONStringField("cwd", from: prefixText), !cwd.isEmpty else {
            return nil
        }
        let threadID = extractJSONStringField("id", from: prefixText)
            ?? extractJSONStringField("session_id", from: prefixText)
        let originator = extractJSONStringField("originator", from: prefixText) ?? ""
        let source = extractJSONStringField("source", from: prefixText) ?? ""
        let createdAt = parseISO8601Timestamp(extractJSONStringField("timestamp", from: prefixText))
        return RolloutSessionMeta(
            threadID: threadID,
            cwd: cwd,
            originator: originator,
            source: source,
            createdAt: createdAt
        )
    }

    private static func extractJSONStringField(_ key: String, from jsonPrefix: String) -> String? {
        let needle = "\"\(key)\":\""
        guard let range = jsonPrefix.range(of: needle) else { return nil }
        var idx = range.upperBound
        var raw = "\""
        var escaped = false
        while idx < jsonPrefix.endIndex {
            let ch = jsonPrefix[idx]
            raw.append(ch)
            if escaped {
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else if ch == "\"" {
                if let data = raw.data(using: .utf8),
                   let decoded = try? JSONDecoder().decode(String.self, from: data) {
                    return decoded
                }
                return nil
            }
            idx = jsonPrefix.index(after: idx)
        }
        return nil
    }

    private static func parseISO8601Timestamp(_ raw: String?) -> TimeInterval? {
        guard let raw, !raw.isEmpty else { return nil }
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFractional.date(from: raw) {
            return date.timeIntervalSince1970
        }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: raw)?.timeIntervalSince1970
    }

    private enum ThreadClientKind {
        case tui
        case unknown
        case excluded
    }

    private static func classifyThreadClientKind(originator: String, source: String) -> ThreadClientKind {
        let orig = originator.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let src = source.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        if src.hasPrefix("{") || src.contains("subagent") || src == "exec" {
            return .excluded
        }
        if orig.contains("exec")
            || orig.contains("desktop")
            || orig == "amazingisland"
            || orig == "orca_swift" {
            return .excluded
        }
        if orig.contains("tui") || orig == "codex-cli" || orig == "codex_cli" || orig.contains("trae") {
            return .tui
        }
        if orig.isEmpty {
            return src == "cli" ? .tui : .unknown
        }
        return .excluded
    }

    /// Pure deterministic candidate selection for matching a Codex TUI process against active
    /// threads hosted by `codex app-server` (or lock-directory fallback). Returns `nil` whenever
    /// no candidate matches `tuiCWD` or multiple candidates remain genuinely ambiguous so Fugue
    /// never cross-contaminates panes and degrades cleanly to Track B.
    public static func selectDaemonThreadCandidate(
        candidates: [CodexDaemonThreadCandidate],
        tuiCWD: String?,
        tuiStartTime: TimeInterval?,
        argvThreadID: String? = nil
    ) -> CodexDaemonThreadCandidate? {
        guard !candidates.isEmpty else { return nil }

        // 1. Explicit `codex resume <uuid>` in process argv wins unconditionally when active.
        if let argvThreadID, !argvThreadID.isEmpty,
           let exact = candidates.first(where: { $0.threadID.caseInsensitiveCompare(argvThreadID) == .orderedSame }) {
            return exact
        }

        // Require a known TUI working directory to correlate against shared daemon threads.
        guard let tuiCWD, !tuiCWD.isEmpty else { return nil }
        let canonicalTUICWD = AgentOpenFileMatcher.canonicalPath(tuiCWD)
        guard !canonicalTUICWD.isEmpty else { return nil }

        let activeInCWD = candidates.filter { candidate in
            !candidate.archived
                && !candidate.cwd.isEmpty
                && AgentOpenFileMatcher.canonicalPath(candidate.cwd) == canonicalTUICWD
        }
        guard !activeInCWD.isEmpty else { return nil }

        let tuiMatches = activeInCWD.filter { classifyThreadClientKind(originator: $0.originator, source: $0.source) == .tui }
        let unknownMatches = activeInCWD.filter { classifyThreadClientKind(originator: $0.originator, source: $0.source) == .unknown }
        let pool = !tuiMatches.isEmpty ? tuiMatches : unknownMatches
        guard !pool.isEmpty else { return nil }

        // If any candidates are unverified (directory-scan fallback without validated daemon PID),
        // strictly require observed activity at or after TUI process start so stale crash locks never match.
        let verifiedPool = pool.filter(\.verifiedHeldByDaemon)
        let workingPool: [CodexDaemonThreadCandidate]
        if !verifiedPool.isEmpty {
            // The daemon holds every loaded thread, including ones other tabs resumed earlier in
            // this folder. Without `resume <id>` in argv, a thread is this TUI's only when it saw
            // activity (created, locked or written) since the TUI started: a new Codex in a folder
            // where another tab had resumed an idle thread took that thread's title.
            guard let tuiStartTime else { return nil }
            let freshThreshold = tuiStartTime - 3.0
            workingPool = verifiedPool.filter { candidate in
                [candidate.createdAt, candidate.lockTimestamp, candidate.updatedAt].compactMap { $0 }.contains { $0 >= freshThreshold }
            }
            guard !workingPool.isEmpty else { return nil }
        } else {
            guard let tuiStartTime else { return nil }
            let freshThreshold = tuiStartTime - 3.0
            workingPool = pool.filter { candidate in
                let timestamps = [candidate.lockTimestamp, candidate.createdAt, candidate.updatedAt].compactMap { $0 }
                return timestamps.contains { $0 >= freshThreshold }
            }
            guard !workingPool.isEmpty else { return nil }
        }

        // Single unambiguous active TUI thread for this cwd (covers both fresh & `/resume` threads).
        if workingPool.count == 1 {
            return workingPool[0]
        }

        // Multiple active TUI threads share the same cwd: disambiguate only when start-time proximity
        // uniquely identifies the thread spawned by this TUI process.
        guard let tuiStartTime else { return nil }
        let scored: [(candidate: CodexDaemonThreadCandidate, delta: TimeInterval)] = workingPool.compactMap { candidate in
            let deltas = [candidate.createdAt, candidate.lockTimestamp]
                .compactMap { ts -> TimeInterval? in
                    guard let ts else { return nil }
                    let diff = ts - tuiStartTime
                    guard diff >= -3.0 && diff <= 30.0 else { return nil }
                    return abs(diff)
                }
            guard let bestDelta = deltas.min() else { return nil }
            return (candidate, bestDelta)
        }.sorted { $0.delta < $1.delta }

        if scored.count == 1 {
            return scored[0].candidate
        }
        if scored.count >= 2,
           scored[0].delta <= 10.0,
           (scored[1].delta - scored[0].delta) >= 10.0 {
            return scored[0].candidate
        }

        // Genuinely ambiguous across multiple concurrent sessions in the same cwd:
        // return nil rather than risking cross-pane transcript leakage.
        return nil
    }

    private func locateViaAppServerOrFallbacks(
        pid: Int32,
        foregroundGroup: Int32,
        dataDirectory: URL
    ) -> CodexResolvedThreadLocation? {
        let meta = ProcessOpenFileScanner.processCWDAndStartTime(pid: pid, foregroundGroup: foregroundGroup)
        let argvThreadID = CodingAgent.locateSessionFromProcessArguments(
            programName: "codex",
            pid: pid,
            foregroundGroup: foregroundGroup
        )?.sessionID

        // Layer 2: validated managed `codex app-server` daemon open FDs.
        let daemonPIDURL = dataDirectory
            .appendingPathComponent("app-server-daemon", isDirectory: true)
            .appendingPathComponent("daemon.pid", isDirectory: false)
        var scannedLiveDaemon = false
        if let daemonInfo = Self.parseDaemonPIDFile(at: daemonPIDURL),
           daemonInfo.pid > 0,
           daemonInfo.pid != pid,
           Darwin.kill(daemonInfo.pid, 0) == 0,
           Self.validateDaemonStartTime(daemonInfo) {
            scannedLiveDaemon = true
            let openThreads = AgentOpenFileMatcher.collectOpenCodexThreads(
                forDaemonPID: daemonInfo.pid,
                expectedDataDirectory: dataDirectory
            )
            // Prefer threads with an active writer/lifecycle lock; fall back to open rollouts if no locks exist.
            let lockedThreads = openThreads.filter(\.hasLock)
            let activeEntries = !lockedThreads.isEmpty ? lockedThreads : openThreads
            if !activeEntries.isEmpty {
                let candidates = buildDaemonCandidates(
                    entries: activeEntries,
                    dataDirectory: dataDirectory,
                    verifiedHeldByDaemon: true
                )
                if let matched = Self.selectDaemonThreadCandidate(
                    candidates: candidates,
                    tuiCWD: meta.cwd,
                    tuiStartTime: meta.startTime,
                    argvThreadID: argvThreadID
                ) {
                    return resolvedLocation(from: matched, openEntries: activeEntries, dataDirectory: dataDirectory)
                }
            }
        }

        // Layer 3a: explicit `codex resume <uuid>` from argv when its rollout exists on disk.
        if let argvThreadID, !argvThreadID.isEmpty {
            let directPath = queryDaemonThreadMetadata(
                threadIDs: [argvThreadID],
                dataDirectory: dataDirectory
            )[argvThreadID]?.rolloutPath
            let directURL = directPath.flatMap { path -> URL? in
                guard !path.isEmpty, FileManager.default.fileExists(atPath: path) else { return nil }
                return URL(fileURLWithPath: path, isDirectory: false)
            }
            if directURL != nil || CodexAgentAdapter.rollout(threadID: argvThreadID, dataDirectory: dataDirectory) != nil {
                return CodexResolvedThreadLocation(
                    threadID: argvThreadID,
                    dataDirectory: dataDirectory,
                    rolloutURL: directURL
                )
            }
        }

        // Layer 3b: lock-directory fallback when `daemon.pid` was missing/stale (e.g. future daemon layout change).
        if !scannedLiveDaemon {
            let lockEntries = scanLockDirectoryEntries(in: dataDirectory)
            if !lockEntries.isEmpty {
                let candidates = buildDaemonCandidates(
                    entries: lockEntries,
                    dataDirectory: dataDirectory,
                    verifiedHeldByDaemon: false
                )
                if let matched = Self.selectDaemonThreadCandidate(
                    candidates: candidates,
                    tuiCWD: meta.cwd,
                    tuiStartTime: meta.startTime,
                    argvThreadID: argvThreadID
                ) {
                    return resolvedLocation(from: matched, openEntries: lockEntries, dataDirectory: dataDirectory)
                }
            }
        }

        return nil
    }

    private static func validateDaemonStartTime(_ info: DaemonPIDInfo) -> Bool {
        guard let expectedStart = info.startSeconds else { return true }
        guard let actualStart = ProcessOpenFileScanner.processCWDAndStartTime(pid: info.pid).startTime else {
            return true
        }
        return abs(actualStart - expectedStart) <= 3.0
    }

    private func scanLockDirectoryEntries(in dataDirectory: URL) -> [AgentOpenFileMatcher.OpenDaemonThread] {
        var seen = Set<String>()
        var results: [AgentOpenFileMatcher.OpenDaemonThread] = []
        let fm = FileManager.default
        for subdir in ["thread-writer-locks", "thread-lifecycle-locks"] {
            let dirURL = dataDirectory.appendingPathComponent(subdir, isDirectory: true)
            guard let names = try? fm.contentsOfDirectory(atPath: dirURL.path) else { continue }
            for name in names {
                guard !name.hasPrefix("."), name.utf8.count == 41, name.hasSuffix(".lock") else { continue }
                let threadID = String(name.dropLast(5))
                guard AgentTitleNormalizer.isUUID36(threadID), seen.insert(threadID).inserted else { continue }
                results.append(AgentOpenFileMatcher.OpenDaemonThread(
                    threadID: threadID,
                    dataDirectory: dataDirectory,
                    rolloutURL: nil,
                    hasLock: true
                ))
            }
        }
        return results
    }

    private func resolvedLocation(
        from candidate: CodexDaemonThreadCandidate,
        openEntries: [AgentOpenFileMatcher.OpenDaemonThread],
        dataDirectory: URL
    ) -> CodexResolvedThreadLocation {
        let openURL = openEntries.first(where: { $0.threadID == candidate.threadID })?.rolloutURL
        let dbURL: URL? = candidate.rolloutPath.flatMap { path in
            guard !path.isEmpty, FileManager.default.fileExists(atPath: path) else { return nil }
            return URL(fileURLWithPath: path, isDirectory: false)
        }
        return CodexResolvedThreadLocation(
            threadID: candidate.threadID,
            dataDirectory: dataDirectory,
            rolloutURL: openURL ?? dbURL
        )
    }

    private func buildDaemonCandidates(
        entries: [AgentOpenFileMatcher.OpenDaemonThread],
        dataDirectory: URL,
        verifiedHeldByDaemon: Bool
    ) -> [CodexDaemonThreadCandidate] {
        let threadIDs = entries.map(\.threadID)
        let dbMetaByID = queryDaemonThreadMetadata(threadIDs: threadIDs, dataDirectory: dataDirectory)

        var candidates: [CodexDaemonThreadCandidate] = []
        candidates.reserveCapacity(entries.count)
        for entry in entries {
            let lockTS = Self.lockFileTimestamp(threadID: entry.threadID, dataDirectory: dataDirectory)
            if let dbRow = dbMetaByID[entry.threadID], !dbRow.cwd.isEmpty {
                let resolvedRolloutPath = entry.rolloutURL?.path ?? dbRow.rolloutPath
                let resolvedOriginator: String = {
                    if !dbRow.originator.isEmpty { return dbRow.originator }
                    guard let path = resolvedRolloutPath, !path.isEmpty else { return "" }
                    return Self.parseRolloutSessionMeta(at: URL(fileURLWithPath: path, isDirectory: false))?.originator ?? ""
                }()
                candidates.append(CodexDaemonThreadCandidate(
                    threadID: entry.threadID,
                    cwd: dbRow.cwd,
                    rolloutPath: resolvedRolloutPath,
                    originator: resolvedOriginator,
                    source: dbRow.source,
                    createdAt: dbRow.createdAt,
                    updatedAt: dbRow.updatedAt,
                    lockTimestamp: lockTS,
                    archived: dbRow.archived,
                    verifiedHeldByDaemon: verifiedHeldByDaemon
                ))
            } else if let rolloutURL = entry.rolloutURL ?? CodexAgentAdapter.rollout(threadID: entry.threadID, dataDirectory: dataDirectory),
                      let sessionMeta = Self.parseRolloutSessionMeta(at: rolloutURL) {
                // Schema-independent fallback: read line 0 `session_meta` directly from the rollout JSONL.
                let fileMtime = Self.fileMtime(at: rolloutURL.path)
                candidates.append(CodexDaemonThreadCandidate(
                    threadID: entry.threadID,
                    cwd: sessionMeta.cwd,
                    rolloutPath: rolloutURL.path,
                    originator: sessionMeta.originator,
                    source: sessionMeta.source,
                    createdAt: sessionMeta.createdAt,
                    updatedAt: fileMtime,
                    lockTimestamp: lockTS,
                    archived: false,
                    verifiedHeldByDaemon: verifiedHeldByDaemon
                ))
            }
        }
        return candidates
    }

    private static func fileMtime(at path: String) -> TimeInterval? {
        var st = Darwin.stat()
        guard Darwin.lstat(path, &st) == 0 else { return nil }
        return TimeInterval(st.st_mtimespec.tv_sec) + TimeInterval(st.st_mtimespec.tv_nsec) / 1_000_000_000.0
    }

    private static func lockFileTimestamp(threadID: String, dataDirectory: URL) -> TimeInterval? {
        for subdir in ["thread-writer-locks", "thread-lifecycle-locks"] {
            let path = dataDirectory
                .appendingPathComponent(subdir, isDirectory: true)
                .appendingPathComponent("\(threadID).lock", isDirectory: false)
                .path
            if let mtime = fileMtime(at: path) {
                return mtime
            }
        }
        return nil
    }

    private struct DBThreadRow {
        let cwd: String
        let rolloutPath: String?
        let originator: String
        let source: String
        let createdAt: TimeInterval?
        let updatedAt: TimeInterval?
        let archived: Bool
    }

    private func queryDaemonThreadMetadata(
        threadIDs: [String],
        dataDirectory: URL
    ) -> [String: DBThreadRow] {
        guard !threadIDs.isEmpty,
              let dbURL = resolveDatabaseURL(in: dataDirectory) else {
            return [:]
        }
        let limitedIDs = Array(threadIDs.prefix(64))
        let placeholders = Array(repeating: "?", count: limitedIDs.count).joined(separator: ",")
        let queries = [
            "SELECT id, COALESCE(cwd, ''), COALESCE(rollout_path, ''), COALESCE(originator, ''), COALESCE(source, ''), COALESCE(created_at_ms, created_at * 1000), COALESCE(updated_at_ms, updated_at * 1000), COALESCE(archived, 0) FROM threads WHERE id IN (\(placeholders));",
            "SELECT id, COALESCE(cwd, ''), COALESCE(rollout_path, ''), '', COALESCE(source, ''), COALESCE(created_at_ms, created_at * 1000), COALESCE(updated_at_ms, updated_at * 1000), COALESCE(archived, 0) FROM threads WHERE id IN (\(placeholders));",
            "SELECT id, COALESCE(cwd, ''), COALESCE(rollout_path, ''), '', '', COALESCE(created_at, 0) * 1000, COALESCE(updated_at, 0) * 1000, 0 FROM threads WHERE id IN (\(placeholders));"
        ]

        return SQLiteQueryOnlyReader.withConnection(dbPath: dbURL.path) { db in
            SQLiteQueryOnlyReader.withFirstPreparableStatement(db, queries: queries) { stmt in
                for (offset, threadID) in limitedIDs.enumerated() {
                    guard SQLiteQueryOnlyReader.bindText(stmt, index: Int32(offset + 1), value: threadID) == SQLITE_OK else {
                        return [:]
                    }
                }
                var rows: [String: DBThreadRow] = [:]
                while sqlite3_step(stmt) == SQLITE_ROW {
                    let id = SQLiteQueryOnlyReader.columnString(stmt, index: 0)
                    guard !id.isEmpty else { continue }
                    let cwd = SQLiteQueryOnlyReader.columnString(stmt, index: 1)
                    let rolloutPathRaw = SQLiteQueryOnlyReader.columnString(stmt, index: 2)
                    let originator = SQLiteQueryOnlyReader.columnString(stmt, index: 3)
                    let source = SQLiteQueryOnlyReader.columnString(stmt, index: 4)
                    let createdMs = sqlite3_column_int64(stmt, 5)
                    let updatedMs = sqlite3_column_int64(stmt, 6)
                    let archived = sqlite3_column_int64(stmt, 7) != 0
                    rows[id] = DBThreadRow(
                        cwd: cwd,
                        rolloutPath: rolloutPathRaw.isEmpty ? nil : rolloutPathRaw,
                        originator: originator,
                        source: source,
                        createdAt: createdMs > 0 ? TimeInterval(createdMs) / 1000.0 : nil,
                        updatedAt: updatedMs > 0 ? TimeInterval(updatedMs) / 1000.0 : nil,
                        archived: archived
                    )
                }
                return rows
            }
        } ?? [:]
    }

    public func resolveDatabaseURL(in directory: URL) -> URL? {
        let dirPath = directory.standardizedFileURL.path
        var dirStat = Darwin.stat()
        guard Darwin.lstat(dirPath, &dirStat) == 0 else { return nil }
        let stamp = DirectoryStamp(sec: dirStat.st_mtimespec.tv_sec, nsec: dirStat.st_mtimespec.tv_nsec)

        if let cached = dbPathCache.value(for: dirPath), cached.stamp == stamp {
            return cached.dbURL
        }

        let entries = (try? FileManager.default.contentsOfDirectory(atPath: dirPath)) ?? []
        var bestVersion = -1
        var bestName: String?
        var hasLegacyState = false
        for entry in entries {
            if entry == "state.sqlite" {
                hasLegacyState = true
                continue
            }
            guard entry.hasPrefix("state_"), entry.hasSuffix(".sqlite") else { continue }
            let start = entry.index(entry.startIndex, offsetBy: 6)
            let end = entry.index(entry.endIndex, offsetBy: -7)
            guard start < end, let version = Int(entry[start..<end]) else { continue }
            if version >= bestVersion {
                bestVersion = version
                bestName = entry
            }
        }
        let chosenName = bestName ?? (hasLegacyState ? "state.sqlite" : nil)
        let dbURL = chosenName.map { URL(fileURLWithPath: dirPath, isDirectory: true).appendingPathComponent($0, isDirectory: false) }

        dbPathCache.set(CachedDBPath(stamp: stamp, dbURL: dbURL), for: dirPath)
        return dbURL
    }

    public func resolveThreadTitle(threadID: String, dataDirectory: URL? = nil) -> (foundInDB: Bool, title: String?) {
        guard !threadID.isEmpty else { return (false, nil) }
        let directory = (dataDirectory ?? Self.defaultDataDirectory()).standardizedFileURL
        guard let dbURL = resolveDatabaseURL(in: directory) else { return (false, nil) }
        let walURL = URL(fileURLWithPath: dbURL.path + "-wal", isDirectory: false)

        guard let stamp = SQLiteQueryOnlyReader.statPair(dbPath: dbURL.path, walPath: walURL.path) else {
            return (false, nil)
        }

        let key = CacheKey(dbPath: dbURL.path, threadID: threadID)
        if let cached = titleCache.value(for: key), cached.stamp == stamp {
            return cached.result
        }

        let resolved = Self.queryThreadTitle(dbPath: dbURL.path, threadID: threadID)
        titleCache.set(CachedThreadTitle(stamp: stamp, result: resolved), for: key)
        return resolved
    }

    public func resolveDisplayTitle(
        process: Int32,
        foregroundGroup: Int32 = 0,
        oscTitle: String,
        cwd: String,
        dataDirectory: URL? = nil,
        defaultDirectory: URL? = nil,
        fallbackTitle: String = "Codex"
    ) -> String {
        let oscUUID = AgentTitleNormalizer.extractUUID36(from: oscTitle)
        let fdLocation: (threadID: String, dataDirectory: URL?)?
        if let oscUUID {
            fdLocation = (oscUUID, dataDirectory ?? defaultDirectory)
        } else if process > 0 || foregroundGroup > 0 {
            if let resolved = resolvedThreadLocation(
                forProcess: process,
                foregroundGroup: foregroundGroup,
                defaultDirectory: dataDirectory ?? defaultDirectory
            ), AgentTitleNormalizer.codexTitleAdmitsThread(resolved.threadID, oscTitle: oscTitle) {
                fdLocation = (resolved.threadID, resolved.dataDirectory)
            } else {
                fdLocation = nil
            }
        } else {
            fdLocation = nil
        }

        if let location = fdLocation, !location.threadID.isEmpty {
            let resolvedDir = dataDirectory ?? location.dataDirectory ?? defaultDirectory
            let lookup = resolveThreadTitle(threadID: location.threadID, dataDirectory: resolvedDir)
            if let dbTitle = lookup.title, !dbTitle.isEmpty {
                return dbTitle
            }
            if lookup.foundInDB {
                return oscTitle.isEmpty ? fallbackTitle : AgentTitleNormalizer.sanitizedCodexOSCTitle(oscTitle, cwd: cwd, fallbackTitle: fallbackTitle)
            }
        }

        if !oscTitle.isEmpty {
            return AgentTitleNormalizer.sanitizedCodexOSCTitle(oscTitle, cwd: cwd, fallbackTitle: fallbackTitle)
        }
        return fallbackTitle
    }

    private static func queryThreadTitle(dbPath: String, threadID: String) -> (foundInDB: Bool, title: String?) {
        let queries = [
            "SELECT COALESCE(name, ''), COALESCE(title, ''), COALESCE(first_user_message, ''), COALESCE(attached_thread_parent_id, '') FROM threads WHERE id = ?1 LIMIT 1;",
            "SELECT COALESCE(name, ''), COALESCE(title, ''), COALESCE(first_user_message, ''), '' FROM threads WHERE id = ?1 LIMIT 1;",
            "SELECT '', COALESCE(title, ''), COALESCE(first_user_message, ''), '' FROM threads WHERE id = ?1 LIMIT 1;"
        ]

        return SQLiteQueryOnlyReader.withConnection(dbPath: dbPath) { db in
            SQLiteQueryOnlyReader.withFirstPreparableStatement(db, queries: queries) { stmt in
                var currentID = threadID
                var visited: Set<String> = []
                var bestRow: (name: String, title: String, firstUserMessage: String)?

                for _ in 0..<4 {
                    guard !currentID.isEmpty, visited.insert(currentID).inserted else { break }
                    sqlite3_reset(stmt)
                    sqlite3_clear_bindings(stmt)
                    guard SQLiteQueryOnlyReader.bindText(stmt, index: 1, value: currentID) == SQLITE_OK,
                          sqlite3_step(stmt) == SQLITE_ROW else { break }

                    let nameText = SQLiteQueryOnlyReader.columnString(stmt, index: 0)
                    let titleText = SQLiteQueryOnlyReader.columnString(stmt, index: 1)
                    let firstMessage = SQLiteQueryOnlyReader.columnString(stmt, index: 2)
                    let parentID = SQLiteQueryOnlyReader.columnString(stmt, index: 3).trimmingCharacters(in: .whitespacesAndNewlines)

                    bestRow = (nameText, titleText, firstMessage)
                    if parentID.isEmpty { break }
                    currentID = parentID
                }

                guard let row = bestRow else { return (false, nil) }
                if let cleanName = AgentTitleNormalizer.normalizedSingleLineTitle(row.name) {
                    return (true, cleanName)
                }
                if let cleanTitle = AgentTitleNormalizer.normalizedPreviewLine(row.title) {
                    return (true, cleanTitle)
                }
                if let cleanFirst = AgentTitleNormalizer.normalizedPreviewLine(row.firstUserMessage) {
                    return (true, cleanFirst)
                }
                return (true, nil)
            }
        } ?? (false, nil)
    }
}
