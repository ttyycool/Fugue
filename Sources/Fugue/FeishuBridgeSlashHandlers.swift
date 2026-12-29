import Foundation
import FugueControlProtocol

enum FeishuLauncherSessionSelection: Equatable {
    case existing(UUID)
    case createNew
    case createNewWindow
}

struct FeishuLauncherRelaySource: Equatable {
    var sourcePaneID: UUID
    var sourceSessionID: UUID
    var sourceAgentName: String
    var sourceWorkspaceName: String
    var sourceDisplayPath: String
}

struct FeishuSessionLauncherDraft: Equatable {
    var messageID: String
    var chatID: String
    var chatType: String
    var creatorOpenID: String
    var initialPrompt: String
    var sessionSelection: FeishuLauncherSessionSelection
    var selectedAgent: FeishuLauncherAgent
    var modelSelection: String = FeishuAgentModelCatalog.defaultModelSentinel
    var customModel: String = ""
    var selectedEffort: String = FeishuAgentModelCatalog.defaultEffortSentinel
    var fastMode: Bool = false
    var customDirectory: String
    var customSessionName: String = ""
    var relaySource: FeishuLauncherRelaySource? = nil
    var relayRole: AgentRelayRolePreset = .implementPlan
    var quotedContext: String? = nil
    var createdAt: Date = Date()
}

/// Handles Feishu slash commands (`/grant`, `/ungrant`, `/grants`, `/web`), agent model catalog
/// discovery/caching/prewarming, launcher draft & card rendering, and web-terminal access links.
@MainActor
final class FeishuBridgeSlashHandlers {
    struct Environment {
        let preferences: () -> FeishuBridgePreferences
        let updatePreferences: ((inout FeishuBridgePreferences) -> Void) -> Void
        let models: () -> [WorkspaceModel]
        let botDisplayName: () -> String?
        let botOpenID: () -> String?
        var discoveredChats: () -> [FeishuDiscoveredChat] = { [] }
    }

    struct CachedModelCatalog: Codable, Sendable {
        var options: [FeishuAgentModelOption]
        var fetchedAt: Date
        var executableFingerprint: String?
    }

    nonisolated static let modelCatalogCacheDefaultsKey = "feishuBridgeCachedModelCatalogsV2"

    let defaults: UserDefaults
    let topicStore: FeishuTopicStore
    let authPolicy: FeishuBridgeAuthPolicy
    let webTerminalHost: FeishuWebTerminalHost
    let syncEngine: FeishuBridgeSyncEngine
    let messaging: FeishuBridgeMessaging
    let env: Environment

    let maxActiveLaunchers = 64

    private(set) var activeLaunchers: [String: FeishuSessionLauncherDraft] = [:]
    private var discoveredModelCache: [FeishuLauncherAgent: CachedModelCatalog] = [:]
    private var inFlightModelDiscoveryTasks: [FeishuLauncherAgent: Task<FeishuAgentModelDiscoveryResult, Never>] = [:]
    private var prewarmCatalogTask: Task<Void, Never>?
    private var modelCatalogPersistGeneration: UInt64 = 0

    var modelCatalogDiscoverer: (@Sendable (FeishuLauncherAgent) -> [FeishuAgentModelOption])? {
        didSet { resetModelCatalogDiscoveryState() }
    }
    var asyncModelCatalogDiscoverer: (@Sendable (FeishuLauncherAgent) async -> FeishuAgentModelDiscoveryResult)? {
        didSet { resetModelCatalogDiscoveryState() }
    }
    var executableFingerprintProvider: ((FeishuLauncherAgent) -> String?)? {
        didSet { resetModelCatalogDiscoveryState() }
    }
    var modelCatalogCacheTTL: TimeInterval = 1800
    var launcherCatalogInlineTimeoutNs: UInt64 = 1_400_000_000
    var launcherDeferredPatchSettleDelayNs: UInt64 = 220_000_000
    var startupPrewarmDelayNs: UInt64 = 5_000_000_000

    init(
        defaults: UserDefaults,
        topicStore: FeishuTopicStore,
        authPolicy: FeishuBridgeAuthPolicy,
        webTerminalHost: FeishuWebTerminalHost,
        syncEngine: FeishuBridgeSyncEngine,
        messaging: FeishuBridgeMessaging,
        environment: Environment
    ) {
        self.defaults = defaults
        self.topicStore = topicStore
        self.authPolicy = authPolicy
        self.webTerminalHost = webTerminalHost
        self.syncEngine = syncEngine
        self.messaging = messaging
        self.env = environment
        loadPersistedModelCatalogs()
        if NSClassFromString("XCTestCase") != nil {
            self.modelCatalogDiscoverer = { FeishuAgentModelCatalog.staticFallback(for: $0) }
        }
    }

    deinit {
        prewarmCatalogTask?.cancel()
        prewarmCatalogTask = nil
        for task in inFlightModelDiscoveryTasks.values {
            task.cancel()
        }
        inFlightModelDiscoveryTasks.removeAll()
    }

    func cancelPrewarm() {
        prewarmCatalogTask?.cancel()
        prewarmCatalogTask = nil
    }

    func resetForDisconnect() -> UInt64 {
        activeLaunchers.removeAll()
        modelCatalogPersistGeneration &+= 1
        return modelCatalogPersistGeneration
    }

    // MARK: - Static Slash Command & Path Helpers

    static func isCollaboratorCommand(_ rawText: String) -> Bool {
        FeishuSlashCommand.isCollaboratorCommand(rawText)
    }

    static func parseSlashShareQuery(from rawText: String) -> String? {
        FeishuSlashCommand.parseShareQuery(from: rawText)
    }

    static func parseDurationSeconds(_ token: String) -> TimeInterval? {
        FeishuSlashCommand.parseDurationSeconds(token)
    }

    static func parseMessageQuota(_ token: String) -> Int? {
        FeishuSlashCommand.parseMessageQuota(token)
    }

    static func isSlashWebTerminalCommand(_ rawText: String) -> Bool {
        FeishuSlashCommand.isWebTerminalCommand(rawText)
    }

    static func parseSlashEscFollowUp(from rawText: String) -> String? {
        FeishuSlashCommand.parseEscFollowUp(from: rawText)
    }

    static func parseSlashRelayInstruction(from rawText: String) -> String? {
        FeishuSlashCommand.parseRelayInstruction(from: rawText)
    }

    static func extractLauncherPrompt(from rawText: String) -> String {
        FeishuSlashCommand.extractLauncherPrompt(from: rawText)
    }

    static func abbreviateHomePath(_ path: String) -> String {
        let home = FugueStateDirectory.effectiveHomeDirectoryURL().path
        if path == home { return "~" }
        if path.hasPrefix(home + "/") {
            return "~" + String(path.dropFirst(home.count))
        }
        return path
    }

    static func expandUserPath(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return FugueStateDirectory.effectiveHomeDirectoryURL().path
        }
        let home = FugueStateDirectory.effectiveHomeDirectoryURL().path
        if trimmed == "~" { return home }
        if trimmed.hasPrefix("~/") {
            return home + String(trimmed.dropFirst(1))
        }
        return (trimmed as NSString).expandingTildeInPath
    }

    static func inlineCardCallbackResponse(
        toastType: String,
        toastContent: String,
        cardObject: [String: Any]? = nil
    ) -> [String: Any] {
        var payload: [String: Any] = [
            "toast": [
                "type": toastType,
                "content": toastContent
            ]
        ]
        if let cardObject {
            payload["card"] = [
                "type": "raw",
                "data": cardObject
            ]
        }
        return payload
    }

    // MARK: - Status Replies & Collaborator Grant Commands

    func postStatusReply(
        title: String,
        tagText: String,
        tagColor: String,
        bodyMarkdown: String,
        msg: FeishuInboundMessage,
        binding: FeishuTopicBinding?
    ) async {
        let prefs = env.preferences()
        let isThreadReply = !(binding?.rootMessageID ?? "").isEmpty
        guard let cardData = try? FeishuStreamingCardBuilder.buildLauncherStatusCardData(
            title: title,
            tagText: tagText,
            tagColor: tagColor,
            bodyMarkdown: bodyMarkdown,
            mentionOpenID: isThreadReply
                ? authPolicy.resolvedMentionOpenID(preferred: msg.senderOpenID, preferences: prefs, botOpenID: env.botOpenID())
                : nil
        ) else {
            return
        }
        if let binding, !binding.rootMessageID.isEmpty {
            await syncEngine.replyNoticeCard(
                to: msg,
                binding: binding,
                fallbackRootMessageID: binding.rootMessageID,
                cardData: cardData
            )
            return
        }
        let receiveIDOverride: String?
        let receiveTypeOverride: String?
        if !msg.chatID.isEmpty {
            receiveIDOverride = msg.chatID
            receiveTypeOverride = FeishuReceiveIDType.chatID.rawValue
        } else if !msg.senderOpenID.isEmpty {
            receiveIDOverride = msg.senderOpenID
            receiveTypeOverride = FeishuReceiveIDType.openID.rawValue
        } else {
            receiveIDOverride = nil
            receiveTypeOverride = nil
        }
        do {
            _ = try await messaging.postCard(
                cardData: cardData,
                preferences: prefs,
                receiveIDOverride: receiveIDOverride,
                receiveIDTypeOverride: receiveTypeOverride
            )
        } catch {
            FeishuBridgeLogger.sync.warning("Failed to post status reply card: \(error.localizedDescription, privacy: .public)")
        }
    }

    func handleCollaboratorCommand(
        _ trimmed: String,
        msg: FeishuInboundMessage,
        binding: FeishuTopicBinding?
    ) async {
        authPolicy.pruneExpiredGrantsIfNeeded(
            preferences: env.preferences(),
            updatePreferences: env.updatePreferences
        )
        if env.preferences().trimmedOwnerOpenID.isEmpty, !msg.senderOpenID.isEmpty {
            env.updatePreferences { $0.ownerOpenID = msg.senderOpenID }
        }

        let parts = trimmed.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard let head = parts.first?.lowercased() else { return }
        let args = Array(parts.dropFirst())

        if head == "/grants" || (head == "/grant" && args.first?.lowercased() == "list") {
            let grants = env.preferences().collaboratorGrants
            let body: String
            if grants.isEmpty {
                body = "<font color='grey'>\(L("No active collaborator grants. Reply `/grant @colleague [count] [duration]` inside a thread to grant L1 conversation access."))</font>"
            } else {
                let lines = grants.map { g -> String in
                    let who = g.granteeOpenID == "*" ? "👥 \(L("All members")) (\(g.granteeName.isEmpty ? L("Current scope") : g.granteeName))" : "👤 \(g.granteeName.isEmpty ? g.granteeOpenID : g.granteeName)"
                    let scopeLabel: String
                    switch g.scope {
                    case .topic: scopeLabel = L("This thread")
                    case .chat: scopeLabel = L("This group")
                    case .global: scopeLabel = L("Global")
                    }
                    let quotaStr = g.remainingMessages.map { L(format: "%d msg(s) left", $0) } ?? L("Unlimited msgs")
                    let expStr: String
                    if let exp = g.expiresAt {
                        let mins = max(1, Int(ceil(exp.timeIntervalSinceNow / 60.0)))
                        expStr = L(format: "%d min left", mins)
                    } else {
                        expStr = L("No expiry")
                    }
                    return "• **\(FeishuStreamingCardBuilder.escapeMarkdownInline(who))** · `\(scopeLabel)` · \(quotaStr) · \(expStr)"
                }
                body = lines.joined(separator: "\n")
            }
            await postStatusReply(
                title: L("Collaborator Grants"),
                tagText: "\(grants.count)",
                tagColor: "blue",
                bodyMarkdown: body,
                msg: msg,
                binding: binding
            )
            return
        }

        let targetMentions = authPolicy.nonBotMentions(
            in: msg,
            botOpenID: env.botOpenID(),
            botDisplayName: env.botDisplayName()
        )
        let explicitOpenIDs = args.filter { $0.hasPrefix("ou_") && $0.count > 4 }
        let isWildcard = args.contains { tok in
            let l = tok.lowercased()
            return l == "all" || l == "*" || l == "全群" || l == "所有人"
        }

        if head == "/ungrant" || head == "/revoke" {
            let targetIDs = Set(targetMentions.map(\.openID) + explicitOpenIDs)
            let beforeCount = env.preferences().collaboratorGrants.count
            env.updatePreferences { next in
                next.collaboratorGrants.removeAll { g in
                    if isWildcard && targetIDs.isEmpty {
                        if let binding {
                            return g.paneID == binding.paneID || g.rootMessageID == binding.rootMessageID
                        }
                        if !msg.chatID.isEmpty && msg.chatType != "p2p" {
                            return g.chatID == msg.chatID
                        }
                        return true
                    }
                    guard targetIDs.contains(g.granteeOpenID) else { return false }
                    if let binding, g.scope == .topic {
                        return g.paneID == binding.paneID || g.rootMessageID == binding.rootMessageID
                    }
                    return true
                }
            }
            let removed = max(0, beforeCount - env.preferences().collaboratorGrants.count)
            await postStatusReply(
                title: L("Collaborator Access Revoked"),
                tagText: L("Revoked"),
                tagColor: "neutral",
                bodyMarkdown: L(format: "Revoked %d collaborator grant(s).", removed),
                msg: msg,
                binding: binding
            )
            return
        }

        // `/grant ...`
        var targets: [(openID: String, name: String)] = targetMentions.map { ($0.openID, $0.name) }
        for oid in explicitOpenIDs where !targets.contains(where: { $0.openID == oid }) {
            targets.append((oid, oid))
        }
        if isWildcard && targets.isEmpty {
            targets = [("*", L("All group members"))]
        }

        guard !targets.isEmpty else {
            await postStatusReply(
                title: L("Grant Collaborator Access"),
                tagText: L("Usage"),
                tagColor: "blue",
                bodyMarkdown: L("Usage: `/grant @colleague [count] [duration]` (e.g. `/grant @Alice 5 1h`, or `/grant all` in a thread). Revoke anytime with `/ungrant @colleague` or `/ungrant all`."),
                msg: msg,
                binding: binding
            )
            return
        }

        var resolvedScope: FeishuCollaboratorScope = binding != nil
            ? .topic
            : ((!msg.chatID.isEmpty && msg.chatType != "p2p") ? .chat : .global)
        var quota: Int?
        var durationSec: TimeInterval?

        for tok in args {
            let lower = tok.lowercased()
            if lower == "all" || lower == "*" || lower == "全群" || lower == "所有人" || tok.hasPrefix("ou_") {
                continue
            }
            if lower == "global" || lower == "全局" {
                resolvedScope = .global
                continue
            }
            if lower == "chat" || lower == "group" || lower == "本群" {
                resolvedScope = .chat
                continue
            }
            if lower == "topic" || lower == "thread" || lower == "本话题" {
                if binding != nil {
                    resolvedScope = .topic
                }
                continue
            }
            if durationSec == nil, let dur = Self.parseDurationSeconds(tok) {
                durationSec = dur
                continue
            }
            if quota == nil, let q = Self.parseMessageQuota(tok) {
                quota = q
                continue
            }
        }

        let effectiveChatID: String = !msg.chatID.isEmpty ? msg.chatID : (binding?.chatID ?? "")
        let expiresAt = durationSec.map { Date().addingTimeInterval($0) }
        let ownerOpenID = authPolicy.effectiveOwnerOpenID(preferences: env.preferences())

        env.updatePreferences { next in
            for t in targets where t.openID != ownerOpenID {
                let targetChatStr = resolvedScope == .global ? "" : effectiveChatID
                next.collaboratorGrants.removeAll { existing in
                    existing.granteeOpenID == t.openID &&
                    existing.scope == resolvedScope &&
                    existing.chatID == targetChatStr &&
                    existing.paneID == (resolvedScope == .topic ? binding?.paneID : nil)
                }
                next.collaboratorGrants.append(FeishuCollaboratorGrant(
                    granteeOpenID: t.openID,
                    granteeName: t.name,
                    scope: resolvedScope,
                    chatID: targetChatStr,
                    rootMessageID: resolvedScope == .topic ? binding?.rootMessageID : nil,
                    paneID: resolvedScope == .topic ? binding?.paneID : nil,
                    remainingMessages: quota,
                    expiresAt: expiresAt
                ))
            }
        }

        let targetSummary = targets.map { $0.name.isEmpty ? $0.openID : $0.name }.joined(separator: ", ")
        let scopeDesc: String
        switch resolvedScope {
        case .topic: scopeDesc = L("This thread")
        case .chat: scopeDesc = L("This group")
        case .global: scopeDesc = L("Global")
        }
        let quotaDesc = quota.map { L(format: "%d message(s)", $0) } ?? L("Unlimited messages")
        let durDesc: String
        if let durationSec {
            let mins = max(1, Int(round(durationSec / 60.0)))
            durDesc = L(format: "%d min", mins)
        } else {
            durDesc = L("Until revoked")
        }

        let confirmMarkdown = [
            "✅ **\(FeishuStreamingCardBuilder.escapeMarkdownInline(targetSummary))**",
            "<font color='grey'>\(L("Scope")): \(scopeDesc) · \(L("Quota")): \(quotaDesc) · \(L("Duration")): \(durDesc)",
            "\(L("Allowed: reply in bound thread & view read-only web terminal. Blocked: new sessions, agent relay, shell write."))</font>"
        ].joined(separator: "\n")

        await postStatusReply(
            title: L("Granted Collaborator (L1)"),
            tagText: "L1",
            tagColor: "green",
            bodyMarkdown: confirmMarkdown,
            msg: msg,
            binding: binding
        )
    }

    // MARK: - Live Session Lookup

    func liveLauncherSessions() -> [WorkspaceModel] {
        env.models().filter { !$0.isClosed }
    }

    func preferredSourceAgentPaneForRelay() -> (WorkspaceModel, TerminalPane)? {
        let sessions = liveLauncherSessions()
        let ordered = (sessions.filter(\.windowActive) + sessions.filter { !$0.windowActive })
        for session in ordered {
            if let focused = session.focusedPane, !focused.isClosed, FeishuBridgeSyncEngine.isAgentCandidatePane(focused) {
                return (session, focused)
            }
        }
        for session in ordered {
            for tab in session.tabs {
                for paneID in tab.paneIDs {
                    if let pane = session.panes[paneID], !pane.isClosed, FeishuBridgeSyncEngine.isAgentCandidatePane(pane) {
                        return (session, pane)
                    }
                }
            }
        }
        return nil
    }

    func resolveRelaySourcePane(for action: FeishuInboundCardAction) -> (WorkspaceModel, TerminalPane, FeishuTopicBinding?)? {
        if let binding = topicStore.findBinding(forCardAction: action),
           let (model, pane) = syncEngine.locatePane(binding.paneID),
           FeishuBridgeSyncEngine.isAgentCandidatePane(pane) {
            return (model, pane, binding)
        }
        if let blockRaw = action.value["block"], !blockRaw.isEmpty {
            let cleaned = blockRaw.hasPrefix("block:") ? String(blockRaw.dropFirst(6)) : blockRaw
            if let uuid = UUID(uuidString: cleaned),
               let (model, pane) = syncEngine.locatePane(uuid),
               FeishuBridgeSyncEngine.isAgentCandidatePane(pane) {
                return (model, pane, topicStore.binding(for: uuid))
            }
        }
        return nil
    }

    // MARK: - Model Catalog Discovery & Caching

    func loadPersistedModelCatalogs() {
        defaults.removeObject(forKey: "feishuBridgeCachedModelCatalogsV1")
        guard let data = defaults.data(forKey: Self.modelCatalogCacheDefaultsKey) else {
            return
        }
        let decoded: [String: CachedModelCatalog]
        do {
            decoded = try JSONDecoder().decode([String: CachedModelCatalog].self, from: data)
        } catch {
            FeishuBridgeLogger.lifecycle.warning("Failed to decode cached model catalogs: \(error.localizedDescription, privacy: .public)")
            return
        }
        for (rawAgent, entry) in decoded {
            guard let agent = FeishuLauncherAgent(rawValue: rawAgent),
                  !entry.options.isEmpty else {
                continue
            }
            discoveredModelCache[agent] = entry
        }
    }

    func persistDiscoveredModelCache() {
        modelCatalogPersistGeneration &+= 1
        let generation = modelCatalogPersistGeneration
        let encodedDict = Dictionary(uniqueKeysWithValues: discoveredModelCache.map { ($0.key.rawValue, $0.value) })
        let defaultsBox = FeishuTopicStore.UncheckedDefaultsBox(defaults: defaults)
        let stateLock = topicStore.persistenceState
        let defaultsKey = Self.modelCatalogCacheDefaultsKey

        FeishuTopicStore.enqueueAsyncPersistence {
            let data: Data
            do {
                data = try JSONEncoder().encode(encodedDict)
            } catch {
                FeishuBridgeLogger.lifecycle.warning("Failed to encode model catalog cache: \(error.localizedDescription, privacy: .public)")
                return
            }
            let shouldWrite = stateLock.withLock { state -> Bool in
                guard generation >= state.lastModelCatalogGeneration else { return false }
                state.lastModelCatalogGeneration = generation
                return true
            }
            if shouldWrite {
                defaultsBox.defaults.set(data, forKey: defaultsKey)
            }
        }
    }

    func resetModelCatalogDiscoveryState() {
        discoveredModelCache.removeAll()
        for task in inFlightModelDiscoveryTasks.values {
            task.cancel()
        }
        inFlightModelDiscoveryTasks.removeAll()
        if modelCatalogDiscoverer == nil {
            loadPersistedModelCatalogs()
        }
    }

    func currentExecutableFingerprint(for agent: FeishuLauncherAgent) -> String? {
        if let provider = executableFingerprintProvider {
            return provider(agent)
        }
        if modelCatalogDiscoverer != nil || asyncModelCatalogDiscoverer != nil {
            return nil
        }
        return FeishuAgentModelCatalog.executableFingerprint(for: agent)
    }

    func cachedLiveCatalogStatus(
        for agent: FeishuLauncherAgent,
        now: Date = Date()
    ) -> (options: [FeishuAgentModelOption], isFresh: Bool)? {
        guard let cached = discoveredModelCache[agent] else {
            return nil
        }
        if cached.executableFingerprint != currentExecutableFingerprint(for: agent) {
            discoveredModelCache.removeValue(forKey: agent)
            return nil
        }
        let isFresh = now.timeIntervalSince(cached.fetchedAt) < modelCatalogCacheTTL
        return (cached.options, isFresh)
    }

    func recordDiscoveryResultIfLive(
        _ result: FeishuAgentModelDiscoveryResult,
        for agent: FeishuLauncherAgent
    ) {
        guard result.isLive, !result.options.isEmpty else {
            return
        }
        let fingerprint = result.executableFingerprint ?? currentExecutableFingerprint(for: agent)
        discoveredModelCache[agent] = CachedModelCatalog(
            options: result.options,
            fetchedAt: Date(),
            executableFingerprint: fingerprint
        )
        persistDiscoveredModelCache()
    }

    @discardableResult
    func startOrJoinDiscoveryTask(
        for agent: FeishuLauncherAgent,
        priority: TaskPriority = .userInitiated
    ) -> Task<FeishuAgentModelDiscoveryResult, Never> {
        if let existing = inFlightModelDiscoveryTasks[agent] {
            return existing
        }
        let customAsync = asyncModelCatalogDiscoverer
        let task = Task.detached(priority: priority) {
            if let customAsync {
                return await customAsync(agent)
            }
            return await FeishuAgentModelCatalog.discoverPreferringServer(for: agent)
        }
        inFlightModelDiscoveryTasks[agent] = task
        Task { @MainActor [weak self] in
            let result = await task.value
            guard let self, !Task.isCancelled else { return }
            self.recordDiscoveryResultIfLive(result, for: agent)
            if self.inFlightModelDiscoveryTasks[agent] == task {
                self.inFlightModelDiscoveryTasks.removeValue(forKey: agent)
            }
        }
        return task
    }

    func scheduleLauncherCardRefresh(
        task: Task<FeishuAgentModelDiscoveryResult, Never>,
        agent: FeishuLauncherAgent,
        messageID: String?,
        initialOptions: [FeishuAgentModelOption]
    ) {
        guard let msgID = messageID, !msgID.isEmpty else { return }
        let settleDelay = launcherDeferredPatchSettleDelayNs
        Task { @MainActor [weak self] in
            let result = await task.value
            guard let self, !Task.isCancelled else { return }
            self.recordDiscoveryResultIfLive(result, for: agent)
            guard result.isLive, !result.options.isEmpty, result.options != initialOptions else {
                return
            }
            if settleDelay > 0 {
                try? await Task.sleep(nanoseconds: settleDelay)
            }
            guard !Task.isCancelled,
                  var liveDraft = self.activeLaunchers[msgID],
                  liveDraft.selectedAgent == agent else {
                return
            }
            let updatedCard = self.buildLauncherCardObject(for: &liveDraft, catalog: result.options)
            self.storeLauncherDraft(liveDraft)
            do {
                let cardData = try JSONSerialization.data(withJSONObject: updatedCard, options: [.withoutEscapingSlashes])
                try await self.messaging.patchCard(
                    messageID: msgID,
                    cardData: cardData,
                    preferences: self.env.preferences()
                )
            } catch {
                FeishuBridgeLogger.sync.warning("Failed to patch refreshed launcher card \(msgID, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func prewarmModelCatalogsIfNeeded() {
        guard modelCatalogDiscoverer == nil, asyncModelCatalogDiscoverer == nil else { return }
        prewarmCatalogTask?.cancel()
        let delayNs = startupPrewarmDelayNs
        prewarmCatalogTask = Task { @MainActor [weak self] in
            if delayNs > 0 {
                try? await Task.sleep(nanoseconds: delayNs)
            }
            guard let self, !Task.isCancelled else { return }
            let prefs = self.env.preferences()
            guard prefs.enabled, prefs.hasCredentials else { return }
            for agent in FeishuLauncherAgent.allCases {
                guard !Task.isCancelled else { return }
                if let status = self.cachedLiveCatalogStatus(for: agent), status.isFresh {
                    continue
                }
                let task = self.startOrJoinDiscoveryTask(for: agent, priority: .utility)
                _ = await task.value
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
    }

    func currentOrFallbackCatalog(for agent: FeishuLauncherAgent) -> [FeishuAgentModelOption] {
        if asyncModelCatalogDiscoverer == nil, let customDiscoverer = modelCatalogDiscoverer {
            let list = customDiscoverer(agent)
            discoveredModelCache[agent] = CachedModelCatalog(
                options: list,
                fetchedAt: Date(),
                executableFingerprint: currentExecutableFingerprint(for: agent)
            )
            return list
        }
        if let status = cachedLiveCatalogStatus(for: agent) {
            return status.options
        }
        return FeishuAgentModelCatalog.staticFallback(for: agent)
    }

    func resolveCatalogForLauncher(
        agent: FeishuLauncherAgent,
        messageID: String?
    ) async -> [FeishuAgentModelOption] {
        if asyncModelCatalogDiscoverer == nil, let customDiscoverer = modelCatalogDiscoverer {
            let list = customDiscoverer(agent)
            discoveredModelCache[agent] = CachedModelCatalog(
                options: list,
                fetchedAt: Date(),
                executableFingerprint: currentExecutableFingerprint(for: agent)
            )
            return list
        }
        if let status = cachedLiveCatalogStatus(for: agent) {
            if status.isFresh {
                return status.options
            }
            let refreshTask = startOrJoinDiscoveryTask(for: agent, priority: .userInitiated)
            scheduleLauncherCardRefresh(
                task: refreshTask,
                agent: agent,
                messageID: messageID,
                initialOptions: status.options
            )
            return status.options
        }

        let task = startOrJoinDiscoveryTask(for: agent, priority: .userInitiated)
        let inlineTimeoutNs = launcherCatalogInlineTimeoutNs

        let quickResult: FeishuAgentModelDiscoveryResult? = await withTaskGroup(of: FeishuAgentModelDiscoveryResult?.self) { group in
            group.addTask {
                await task.value
            }
            group.addTask {
                if inlineTimeoutNs > 0 {
                    try? await Task.sleep(nanoseconds: inlineTimeoutNs)
                }
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }

        if let quickResult {
            recordDiscoveryResultIfLive(quickResult, for: agent)
            return quickResult.options
        }

        let fallback = FeishuAgentModelCatalog.staticFallback(for: agent)
        scheduleLauncherCardRefresh(
            task: task,
            agent: agent,
            messageID: messageID,
            initialOptions: fallback
        )
        return fallback
    }

    // MARK: - Launcher Drafts & Card Presentation

    func makeDefaultLauncherDraft(
        messageID: String = "",
        chatID: String,
        chatType: String,
        creatorOpenID: String,
        initialPrompt: String
    ) -> FeishuSessionLauncherDraft {
        let sessions = liveLauncherSessions()
        let preferredSession = sessions.first(where: { $0.windowActive }) ?? sessions.first
        let sessionSelection: FeishuLauncherSessionSelection = preferredSession.map { .existing($0.controlID) } ?? .createNew
        let rawDir = preferredSession?.focusedPane?.currentDirectory()
            ?? preferredSession?.initialDirectory
            ?? FugueStateDirectory.effectiveHomeDirectoryURL().path
        let defaultDir = Self.abbreviateHomePath(rawDir)
        let agent = FeishuLauncherAgent(rawValue: env.preferences().defaultLauncherAgent) ?? .codex

        return FeishuSessionLauncherDraft(
            messageID: messageID,
            chatID: chatID,
            chatType: chatType,
            creatorOpenID: creatorOpenID,
            initialPrompt: initialPrompt,
            sessionSelection: sessionSelection,
            selectedAgent: agent,
            customDirectory: defaultDir
        )
    }

    func makeRelayLauncherDraft(
        sourcePane: TerminalPane,
        in sourceSession: WorkspaceModel,
        messageID: String = "",
        chatID: String,
        chatType: String,
        creatorOpenID: String,
        initialPrompt: String
    ) -> FeishuSessionLauncherDraft {
        let sourceAgentName = FeishuBridgeSyncEngine.resolveAgentDisplayName(for: sourcePane)
        let rawDir = sourcePane.currentDirectory()
        let effectiveDir = rawDir.isEmpty ? sourceSession.initialDirectory : rawDir
        let defaultDir = Self.abbreviateHomePath(effectiveDir)
        let rawDisplayPath = sourcePane.displayPath.isEmpty ? defaultDir : sourcePane.displayPath
        let preferredDefault = FeishuLauncherAgent(rawValue: env.preferences().defaultLauncherAgent) ?? .codex
        let suggestion = FeishuLauncherAgent.suggestedPartner(
            forSourceAgentName: sourceAgentName,
            preferred: preferredDefault
        )

        return FeishuSessionLauncherDraft(
            messageID: messageID,
            chatID: chatID,
            chatType: chatType,
            creatorOpenID: creatorOpenID,
            initialPrompt: initialPrompt,
            sessionSelection: .existing(sourceSession.controlID),
            selectedAgent: suggestion.agent,
            customDirectory: defaultDir,
            relaySource: FeishuLauncherRelaySource(
                sourcePaneID: sourcePane.id,
                sourceSessionID: sourceSession.controlID,
                sourceAgentName: sourceAgentName,
                sourceWorkspaceName: sourceSession.workspaceName,
                sourceDisplayPath: rawDisplayPath
            ),
            relayRole: suggestion.role
        )
    }

    func buildLauncherCardObject(
        for draft: inout FeishuSessionLauncherDraft,
        catalog: [FeishuAgentModelOption]
    ) -> [String: Any] {
        let sessions = liveLauncherSessions()

        if case .existing(let sid) = draft.sessionSelection,
           !sessions.contains(where: { $0.controlID == sid }) {
            let fallback = sessions.first(where: { $0.windowActive }) ?? sessions.first
            draft.sessionSelection = fallback.map { .existing($0.controlID) } ?? .createNew
        }

        var windowIndexByStore: [ObjectIdentifier: Int] = [:]
        for s in sessions {
            let key = ObjectIdentifier(s.sessionStore)
            if windowIndexByStore[key] == nil {
                windowIndexByStore[key] = windowIndexByStore.count + 1
            }
        }
        let multiWindow = windowIndexByStore.count > 1

        let activeSessionID = (sessions.first(where: { $0.windowActive }) ?? sessions.first)?.controlID
        var sessionOptions: [FeishuLauncherOption] = sessions.map { s in
            let isCurrent = s.controlID == activeSessionID
            let icon = isCurrent ? "🟢" : "⚪"
            let windowPrefix: String
            if multiWindow, let wIdx = windowIndexByStore[ObjectIdentifier(s.sessionStore)] {
                windowPrefix = "[\(L(format: "Window %d", wIdx))] "
            } else {
                windowPrefix = ""
            }
            let dir = Self.abbreviateHomePath(s.focusedPane?.currentDirectory() ?? s.initialDirectory)
            let activeSuffix = isCurrent ? " · \(L("Active"))" : ""
            let label = "\(icon) \(windowPrefix)\(s.workspaceName) · \(dir) (\(s.tabs.count) Tab\(activeSuffix))"
            return FeishuLauncherOption(value: "session:\(s.controlID.uuidString)", label: label)
        }
        sessionOptions.append(FeishuLauncherOption(
            value: "new_session",
            label: "➕ \(L("New Fugue Session…"))"
        ))
        sessionOptions.append(FeishuLauncherOption(
            value: "new_window",
            label: "🪟 \(L("New Fugue Window…"))"
        ))

        let selectedSessionValue: String
        let isNewSession: Bool
        let isNewWindow: Bool
        switch draft.sessionSelection {
        case .createNew:
            selectedSessionValue = "new_session"
            isNewSession = true
            isNewWindow = false
        case .createNewWindow:
            selectedSessionValue = "new_window"
            isNewSession = false
            isNewWindow = true
        case .existing(let sid):
            selectedSessionValue = "session:\(sid.uuidString)"
            isNewSession = false
            isNewWindow = false
        }

        let defaultLabel: String
        if let defEntry = catalog.first(where: \.isDefault) {
            defaultLabel = L(format: "Use CLI default (%@)", defEntry.pickerLabel)
        } else {
            defaultLabel = L("Use CLI default")
        }

        var modelOptions: [FeishuLauncherOption] = [
            FeishuLauncherOption(value: FeishuAgentModelCatalog.defaultModelSentinel, label: defaultLabel)
        ]
        for entry in catalog.prefix(FeishuAgentModelCatalog.maxDisplayedModels) {
            modelOptions.append(FeishuLauncherOption(value: entry.id, label: entry.pickerLabel))
        }
        modelOptions.append(FeishuLauncherOption(
            value: FeishuAgentModelCatalog.customModelSentinel,
            label: "✏️ \(L("Custom model…"))"
        ))

        if draft.modelSelection != FeishuAgentModelCatalog.defaultModelSentinel,
           draft.modelSelection != FeishuAgentModelCatalog.customModelSentinel,
           !modelOptions.contains(where: { $0.value == draft.modelSelection }) {
            draft.modelSelection = FeishuAgentModelCatalog.defaultModelSentinel
        }

        let capability = FeishuAgentModelCatalog.capability(
            for: draft.selectedAgent,
            modelSelection: draft.modelSelection,
            catalog: catalog
        )

        let effortOptions: [FeishuLauncherOption]
        if capability.efforts.isEmpty {
            effortOptions = []
            draft.selectedEffort = FeishuAgentModelCatalog.defaultEffortSentinel
        } else {
            var list: [FeishuLauncherOption] = [
                FeishuLauncherOption(
                    value: FeishuAgentModelCatalog.defaultEffortSentinel,
                    label: L("Use model default")
                )
            ]
            for effort in capability.efforts {
                list.append(FeishuLauncherOption(
                    value: effort,
                    label: FeishuAgentModelCatalog.effortDisplayLabel(for: effort)
                ))
            }
            effortOptions = list
            if draft.selectedEffort != FeishuAgentModelCatalog.defaultEffortSentinel,
               !capability.efforts.contains(draft.selectedEffort) {
                draft.selectedEffort = FeishuAgentModelCatalog.defaultEffortSentinel
            }
        }

        if !capability.supportsFastMode {
            draft.fastMode = false
        }

        let relayCardContext: FeishuRelaySourceCardContext?
        let relayRoleOptions: [FeishuLauncherOption]
        if let relaySource = draft.relaySource {
            relayCardContext = FeishuRelaySourceCardContext(
                sourceAgentName: relaySource.sourceAgentName,
                sourceWorkspaceName: relaySource.sourceWorkspaceName,
                sourceDisplayPath: relaySource.sourceDisplayPath
            )
            relayRoleOptions = [
                AgentRelayRolePreset.implementPlan,
                .reviewAndTest,
                .continueTask,
                .debugFailure
            ].map { preset in
                FeishuLauncherOption(
                    value: preset.rawValue,
                    label: "\(L(preset.badge)) · \(L(preset.label))"
                )
            }
        } else {
            relayCardContext = nil
            relayRoleOptions = []
        }

        return FeishuStreamingCardBuilder.buildSessionLauncherCardObject(
            sessionOptions: sessionOptions,
            selectedSessionValue: selectedSessionValue,
            isNewSession: isNewSession,
            isNewWindow: isNewWindow,
            selectedAgent: draft.selectedAgent,
            modelOptions: modelOptions,
            selectedModelValue: draft.modelSelection,
            customModel: draft.customModel,
            effortOptions: effortOptions,
            selectedEffortValue: draft.selectedEffort,
            supportsFastMode: capability.supportsFastMode,
            fastMode: draft.fastMode,
            customDirectory: draft.customDirectory,
            customSessionName: draft.customSessionName,
            initialPrompt: draft.initialPrompt,
            relaySource: relayCardContext,
            relayRoleOptions: relayRoleOptions,
            selectedRelayRoleValue: draft.relayRole.rawValue,
            quotedContextPreview: draft.quotedContext
        )
    }

    func presentSessionLauncher(
        for msg: FeishuInboundMessage,
        initialPromptOverride: String? = nil
    ) async {
        let effectiveSourceText = initialPromptOverride ?? msg.text
        if let relayNote = Self.parseSlashRelayInstruction(from: msg.text),
           let (sourceSession, sourcePane) = preferredSourceAgentPaneForRelay() {
            let effectiveRelayPrompt = initialPromptOverride ?? relayNote
            _ = await presentRelayLauncher(
                sourcePane: sourcePane,
                in: sourceSession,
                chatID: msg.chatID,
                chatType: msg.chatType,
                creatorOpenID: msg.senderOpenID,
                initialPrompt: effectiveRelayPrompt
            )
            return
        }

        let prompt = initialPromptOverride ?? Self.extractLauncherPrompt(from: effectiveSourceText)
        let draft = makeDefaultLauncherDraft(
            chatID: msg.chatID,
            chatType: msg.chatType,
            creatorOpenID: msg.senderOpenID,
            initialPrompt: prompt
        )
        _ = await postLauncherDraftCard(draft, fallbackOpenID: msg.senderOpenID)
    }

    @discardableResult
    func presentRelayLauncher(
        sourcePane: TerminalPane,
        in sourceSession: WorkspaceModel,
        chatID: String,
        chatType: String,
        creatorOpenID: String,
        initialPrompt: String
    ) async -> String? {
        let draft = makeRelayLauncherDraft(
            sourcePane: sourcePane,
            in: sourceSession,
            chatID: chatID,
            chatType: chatType,
            creatorOpenID: creatorOpenID,
            initialPrompt: initialPrompt
        )
        return await postLauncherDraftCard(draft, fallbackOpenID: creatorOpenID)
    }

    func postLauncherDraftCard(
        _ initialDraft: FeishuSessionLauncherDraft,
        fallbackOpenID: String
    ) async -> String? {
        var draft = initialDraft
        let initialCatalog = await resolveCatalogForLauncher(agent: draft.selectedAgent, messageID: nil)
        let cardObject = buildLauncherCardObject(for: &draft, catalog: initialCatalog)
        let cardData: Data
        do {
            cardData = try JSONSerialization.data(withJSONObject: cardObject, options: [.withoutEscapingSlashes])
        } catch {
            FeishuBridgeLogger.sync.warning("Failed to serialize launcher draft card: \(error.localizedDescription, privacy: .public)")
            return nil
        }

        let prefs = env.preferences()
        let receiveIDOverride: String?
        let receiveTypeOverride: String?
        if !draft.chatID.isEmpty {
            receiveIDOverride = draft.chatID
            receiveTypeOverride = FeishuReceiveIDType.chatID.rawValue
        } else if !fallbackOpenID.isEmpty && (prefs.effectiveReceiveIDType == .openID || prefs.trimmedTargetID.isEmpty) {
            receiveIDOverride = fallbackOpenID
            receiveTypeOverride = FeishuReceiveIDType.openID.rawValue
        } else {
            receiveIDOverride = nil
            receiveTypeOverride = nil
        }

        let postedID: String
        do {
            postedID = try await messaging.postCard(
                cardData: cardData,
                preferences: prefs,
                receiveIDOverride: receiveIDOverride,
                receiveIDTypeOverride: receiveTypeOverride
            )
        } catch {
            FeishuBridgeLogger.sync.warning("Failed to post launcher draft card: \(error.localizedDescription, privacy: .public)")
            return nil
        }

        draft.messageID = postedID
        storeLauncherDraft(draft)

        if let latest = cachedLiveCatalogStatus(for: draft.selectedAgent)?.options,
           latest != initialCatalog,
           var liveDraft = activeLaunchers[postedID],
           liveDraft.selectedAgent == draft.selectedAgent {
            let updated = buildLauncherCardObject(for: &liveDraft, catalog: latest)
            storeLauncherDraft(liveDraft)
            do {
                let updatedData = try JSONSerialization.data(withJSONObject: updated, options: [.withoutEscapingSlashes])
                try await messaging.patchCard(
                    messageID: postedID,
                    cardData: updatedData,
                    preferences: env.preferences()
                )
            } catch {
                FeishuBridgeLogger.sync.warning("Failed to patch launcher card \(postedID, privacy: .public) with cached catalog: \(error.localizedDescription, privacy: .public)")
            }
        } else if let task = inFlightModelDiscoveryTasks[draft.selectedAgent] {
            scheduleLauncherCardRefresh(
                task: task,
                agent: draft.selectedAgent,
                messageID: postedID,
                initialOptions: initialCatalog
            )
        }
        return postedID
    }

    func storeLauncherDraft(_ draft: FeishuSessionLauncherDraft) {
        guard !draft.messageID.isEmpty else { return }
        activeLaunchers[draft.messageID] = draft
        if activeLaunchers.count > maxActiveLaunchers {
            let sortedOldest = activeLaunchers.values.sorted { $0.createdAt < $1.createdAt }
            for stale in sortedOldest.prefix(activeLaunchers.count - maxActiveLaunchers) {
                activeLaunchers.removeValue(forKey: stale.messageID)
            }
        }
    }

    @discardableResult
    func removeLauncherDraft(for messageID: String) -> FeishuSessionLauncherDraft? {
        activeLaunchers.removeValue(forKey: messageID)
    }

    // MARK: - Relay Launcher & Web Terminal Access Handlers

    func handleOpenRelayLauncher(_ action: FeishuInboundCardAction) async -> [String: Any]? {
        guard let (sourceSession, sourcePane, binding) = resolveRelaySourcePane(for: action) else {
            return Self.inlineCardCallbackResponse(
                toastType: "warning",
                toastContent: L("Agent window is no longer open.")
            )
        }
        let targetChatID = !action.openChatID.isEmpty ? action.openChatID : (binding?.chatID ?? "")
        let postedID = await presentRelayLauncher(
            sourcePane: sourcePane,
            in: sourceSession,
            chatID: targetChatID,
            chatType: binding?.chatType ?? "",
            creatorOpenID: action.operatorOpenID,
            initialPrompt: ""
        )
        guard postedID != nil else {
            return Self.inlineCardCallbackResponse(
                toastType: "error",
                toastContent: L("Could not start agent relay.")
            )
        }
        return Self.inlineCardCallbackResponse(
            toastType: "info",
            toastContent: L("Opened Agent Relay launcher in chat.")
        )
    }

    func handleOpenWebTerminal(_ action: FeishuInboundCardAction) async -> [String: Any]? {
        guard let (session, pane, binding) = resolveRelaySourcePane(for: action) else {
            return Self.inlineCardCallbackResponse(
                toastType: "warning",
                toastContent: L("Agent window is no longer open.")
            )
        }
        let prefs = env.preferences()
        let callerIsOwner = authPolicy.isOwnerCardAction(action, preferences: prefs)
        let callerGrant = callerIsOwner
            ? nil
            : authPolicy.matchingCollaboratorGrant(
                openID: action.operatorOpenID,
                chatID: action.openChatID,
                binding: binding,
                preferences: prefs,
                updatePreferences: env.updatePreferences
            )

        if !callerIsOwner && callerGrant == nil && !prefs.allowGuestReadOnlyWebTerminal {
            return Self.inlineCardCallbackResponse(
                toastType: "warning",
                toastContent: L("Only the session owner or granted collaborators (/grant @member) can open the web terminal.")
            )
        }

        let writable = callerIsOwner && prefs.allowInboundControl
        let workspace = writable && authPolicy.isVerifiedOwner(openID: action.operatorOpenID, preferences: prefs)
        // A collaborator's or guest's read-only link is tied to what admitted them, so it ends with it.
        let viewAccess = callerIsOwner ? nil : FeishuWebTerminalHost.viewAccess(forCollaboratorGrant: callerGrant)
        guard let link = webTerminalHost.issueAccessLink(
            for: pane.id,
            writable: writable,
            workspace: workspace,
            preferences: prefs,
            viewAccess: viewAccess
        ) else {
            return Self.inlineCardCallbackResponse(
                toastType: "error",
                toastContent: L("Live Web Terminal server is not ready.")
            )
        }

        let ownerOpenID = authPolicy.effectiveOwnerOpenID(preferences: prefs)
        let dmRecipient: String
        if !action.operatorOpenID.isEmpty {
            dmRecipient = action.operatorOpenID
        } else if callerIsOwner {
            dmRecipient = ownerOpenID
        } else {
            dmRecipient = ""
        }
        let threadFallbackMentionID = authPolicy.resolvedMentionOpenID(
            preferred: dmRecipient,
            fallbackToOwner: callerIsOwner,
            preferences: prefs,
            botOpenID: env.botOpenID()
        )

        let agentName = FeishuBridgeSyncEngine.resolveAgentDisplayName(for: pane)
        let workspaceName = session.workspaceName
        let displayPath = pane.displayPath.isEmpty ? pane.cwd : pane.displayPath
        guard let cardData = try? FeishuStreamingCardBuilder.buildWebTerminalAccessCardData(
            agentName: agentName,
            workspaceName: workspaceName,
            displayPath: displayPath,
            url: link.url,
            writable: writable
        ) else {
            return Self.inlineCardCallbackResponse(
                toastType: "error",
                toastContent: L("Could not build web terminal link card.")
            )
        }

        if !dmRecipient.isEmpty {
            do {
                _ = try await messaging.postCard(
                    cardData: cardData,
                    preferences: prefs,
                    receiveIDOverride: dmRecipient,
                    receiveIDTypeOverride: FeishuReceiveIDType.openID.rawValue
                )
                let toast = writable
                    ? L("Sent one-time writable web terminal link to your Direct Message.")
                    : L("Sent read-only web terminal link to your Direct Message.")
                return Self.inlineCardCallbackResponse(
                    toastType: "success",
                    toastContent: toast
                )
            } catch {
                FeishuBridgeLogger.sync.warning("Failed to DM web terminal link card: \(error.localizedDescription, privacy: .public)")
            }
        }

        // Fallback only when DM open_id is unavailable: reply a strictly read-only link inside the thread.
        if let roLink = webTerminalHost.issueReadOnlyLink(for: pane.id, preferences: prefs, viewAccess: viewAccess),
           let binding,
           !binding.rootMessageID.isEmpty {
            do {
                let roCardData = try FeishuStreamingCardBuilder.buildWebTerminalAccessCardData(
                    agentName: agentName,
                    workspaceName: workspaceName,
                    displayPath: displayPath,
                    url: roLink.url,
                    writable: false,
                    mentionOpenID: threadFallbackMentionID
                )
                _ = try await syncEngine.sendSessionCard(for: binding, cardData: roCardData)
            } catch {
                FeishuBridgeLogger.sync.warning("Failed to reply fallback web terminal link card in thread \(binding.rootMessageID, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
        return Self.inlineCardCallbackResponse(
            toastType: "info",
            toastContent: L("Posted live web terminal link in thread.")
        )
    }

    func deliverWebTerminalLinkForBoundTopic(
        binding: FeishuTopicBinding,
        pane: TerminalPane,
        in model: WorkspaceModel,
        msg: FeishuInboundMessage,
        writableOverride: Bool?,
        collaboratorGrant: FeishuCollaboratorGrant? = nil
    ) async {
        let prefs = env.preferences()
        let ownerMsg = authPolicy.isOwnerMessage(msg, preferences: prefs)
        let writable = writableOverride ?? (ownerMsg && prefs.allowInboundControl)
        let workspace = writable && ownerMsg && authPolicy.isVerifiedOwner(openID: msg.senderOpenID, preferences: prefs)
        let viewAccess = ownerMsg ? nil : FeishuWebTerminalHost.viewAccess(forCollaboratorGrant: collaboratorGrant)
        guard let link = webTerminalHost.issueAccessLink(
            for: pane.id,
            writable: writable,
            workspace: workspace,
            preferences: prefs,
            viewAccess: viewAccess
        ) else {
            return
        }
        let ownerOpenID = authPolicy.effectiveOwnerOpenID(preferences: prefs)
        let dmRecipient = !msg.senderOpenID.isEmpty
            ? msg.senderOpenID
            : (writable ? ownerOpenID : "")
        let agentName = FeishuBridgeSyncEngine.resolveAgentDisplayName(for: pane)
        let displayPath = pane.displayPath.isEmpty ? pane.cwd : pane.displayPath
        guard let cardData = try? FeishuStreamingCardBuilder.buildWebTerminalAccessCardData(
            agentName: agentName,
            workspaceName: model.workspaceName,
            displayPath: displayPath,
            url: link.url,
            writable: writable
        ) else {
            return
        }

        if !dmRecipient.isEmpty {
            do {
                _ = try await messaging.postCard(
                    cardData: cardData,
                    preferences: prefs,
                    receiveIDOverride: dmRecipient,
                    receiveIDTypeOverride: FeishuReceiveIDType.openID.rawValue
                )
                return
            } catch {
                FeishuBridgeLogger.sync.warning("Failed to DM web terminal link card for bound topic: \(error.localizedDescription, privacy: .public)")
            }
        }

        // Never drop a writable ticket inside a group thread if DM delivery failed.
        if !writable, !binding.rootMessageID.isEmpty {
            _ = await syncEngine.sendSessionCardWithRetry(for: binding, cardData: cardData)
        }
    }
}
