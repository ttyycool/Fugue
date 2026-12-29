import Foundation

/// Whether a group message that doesn't @mention this bot is still for it.
enum FeishuGroupMentionRules {
    /// - Parameters:
    ///   - otherBots: the group's other bots, or nil when Feishu couldn't list them.
    ///   - primaryOverride: the group's `/primary` choice, if any. Without one, a group that has
    ///     other bots is not this bot's unless it is @mentioned (`FeishuFixedBehavior`).
    static func takesUnmentionedMessage(
        mentionFree: Bool,
        mentions: [FeishuMessageMention],
        otherBots: [FeishuChatBot]?,
        primaryOverride: Bool?
    ) -> Bool {
        guard mentionFree else { return false }
        let others = otherBots ?? []
        // A message that names another bot (and not this one) is for that bot.
        if mentions.contains(where: { mention in others.contains { matches(mention, $0) } }) {
            return false
        }
        guard !others.isEmpty else { return true }
        return primaryOverride ?? FeishuFixedBehavior.actsAsPrimaryWithoutAGroupChoice
    }

    static func matches(_ mention: FeishuMessageMention, _ bot: FeishuChatBot) -> Bool {
        if !bot.openID.isEmpty, mention.openID == bot.openID { return true }
        return !bot.name.isEmpty && mention.name.caseInsensitiveCompare(bot.name) == .orderedSame
    }
}

/// Caches which other bots each group has, so mention-free messages can step aside for them.
@MainActor
final class FeishuGroupBotRoster {
    private struct Entry {
        let otherBots: [FeishuChatBot]?
        let fetchedAt: Date
        let provisional: Bool
    }

    /// How long a group's bot list is trusted before it is fetched again.
    static let freshFor: TimeInterval = 300
    /// How soon a failed lookup is retried.
    static let retryFailedAfter: TimeInterval = 60
    /// Card updates wait on lookups, so a slow one counts as failed.
    static let lookupTimeout: TimeInterval = 3

    private let messaging: FeishuBridgeMessaging
    private let preferences: () -> FeishuBridgePreferences
    private let botOpenID: () -> String?
    private let botDisplayName: () -> String?
    var now: () -> Date = Date.init
    private var entries: [String: Entry] = [:]
    private var lookups: [String: Task<[FeishuChatBot]?, Never>] = [:]
    /// Bumped by `reset()` so a lookup started before it can't store its answer afterwards.
    private var generation = 0

    init(
        messaging: FeishuBridgeMessaging,
        preferences: @escaping () -> FeishuBridgePreferences,
        botOpenID: @escaping () -> String?,
        botDisplayName: @escaping () -> String?
    ) {
        self.messaging = messaging
        self.preferences = preferences
        self.botOpenID = botOpenID
        self.botDisplayName = botDisplayName
    }

    /// The group's bots other than this one; nil when Feishu can't say.
    func otherBots(inChat chatID: String) async -> [FeishuChatBot]? {
        let chat = chatID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !chat.isEmpty else { return nil }
        if let entry = entries[chat] {
            let lifetime = (entry.otherBots == nil || entry.provisional) ? Self.retryFailedAfter : Self.freshFor
            if now().timeIntervalSince(entry.fetchedAt) < lifetime { return entry.otherBots }
        }
        // Everyone waiting on the same lookup gets the same answer, already without this bot.
        if let lookup = lookups[chat] { return await lookup.value }
        let startedIn = generation
        let lookup = Task { @MainActor [weak self, messaging, preferences] () -> [FeishuChatBot]? in
            let prefs = preferences()
            let bots = await withTaskGroup(of: [FeishuChatBot]?.self) { group -> [FeishuChatBot]? in
                group.addTask {
                    do {
                        return try await messaging.listChatBots(chatID: chat, preferences: prefs)
                    } catch {
                        FeishuBridgeLogger.sync.info("Could not list the bots in group \(chat, privacy: .public): \(error.localizedDescription, privacy: .public)")
                        return nil
                    }
                }
                group.addTask {
                    try? await Task.sleep(nanoseconds: UInt64(Self.lookupTimeout * 1_000_000_000))
                    return nil
                }
                let first = await group.next() ?? nil
                group.cancelAll()
                return first
            }
            guard let self else { return nil }
            let identityKnown = !(self.botOpenID()?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "").isEmpty
                || !(self.botDisplayName()?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "").isEmpty
            let others: [FeishuChatBot]? = bots.map { list in
                if !identityKnown && list.count <= 1 {
                    return []
                }
                return list.filter { !self.isThisBot($0) }
            }
            if self.generation == startedIn {
                self.entries[chat] = Entry(otherBots: others, fetchedAt: self.now(), provisional: !identityKnown)
                self.lookups[chat] = nil
            }
            return others
        }
        lookups[chat] = lookup
        return await lookup.value
    }

    func reset() {
        generation += 1
        entries.removeAll()
        lookups.values.forEach { $0.cancel() }
        lookups.removeAll()
    }

    /// Whether `msg` @mentions one of the group's other bots and not this one.
    func mentionsOnlyOtherBots(_ msg: FeishuInboundMessage, mentionsThisBot: Bool) async -> Bool {
        guard !mentionsThisBot, !msg.mentions.isEmpty else { return false }
        guard let others = await otherBots(inChat: msg.chatID), !others.isEmpty else { return false }
        return msg.mentions.contains { mention in others.contains { FeishuGroupMentionRules.matches(mention, $0) } }
    }

    private func isThisBot(_ bot: FeishuChatBot) -> Bool {
        if let own = botOpenID()?.trimmingCharacters(in: .whitespacesAndNewlines), !own.isEmpty, !bot.openID.isEmpty {
            return bot.openID == own
        }
        guard let name = botDisplayName()?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return false }
        return bot.name.caseInsensitiveCompare(name) == .orderedSame
    }
}
