import Foundation
import FugueCodingAgents

/// Flat group chats bound to one terminal tab: binding and releasing a group (`/bind`, `/unbind`,
/// the tab menu, moving a topic into a group), and starting the agent again in a bound tab.
extension FeishuBridgeTopicSharing {
    /// Picker value that asks Fugue to create a new group instead of using an existing one.
    static let newGroupOptionValue = "__fugue_new_group__"

    static func isNewGroupRequest(_ query: String) -> Bool {
        ["new", "新建", "新群", "新建群", "新建群聊"].contains(query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    // MARK: - Binding Records

    /// Records `chatID` ↔ `paneID` and stops streaming into the groups this replaces: the group's
    /// previous tab is released, and the pane's previous group is told it lost its tab.
    func bindGroupRecord(chatID: String, chatName: String, paneID: UUID) async {
        let displaced = topicStore.setGroupBinding(chatID: chatID, chatName: chatName, paneID: paneID)
        for old in displaced {
            if old.chatID == chatID {
                stopStreaming(paneID: old.paneID, intoGroup: chatID)
            } else {
                await postGroupNotice(
                    chatID: old.chatID,
                    title: "📌 \(L("Terminal Tab Moved"))",
                    tag: L("Unbound"),
                    body: L("This group's terminal tab is now bound to another group, so this group is no longer bound. Send /bind to bind a tab again.")
                )
            }
        }
        syncEngine.ensureTickTimer()
    }

    private func stopStreaming(paneID: UUID, intoGroup chatID: String) {
        guard let binding = topicStore.binding(for: paneID),
              binding.chatID(forRoot: binding.rootMessageID) == chatID else { return }
        syncEngine.unbindPane(paneID)
    }

    /// Binds a flat group to `pane`. With an agent running there, the pane's live output moves into
    /// the group (its previous topic gets a note); otherwise the group is told the next message
    /// starts an agent in the tab.
    @discardableResult
    func bindGroup(
        chatID: String,
        chatName: String,
        pane: TerminalPane,
        in model: WorkspaceModel,
        requesterOpenID: String
    ) async -> Bool {
        guard env.preferences().isGroupFlatChatEnabled, !chatID.isEmpty, !pane.isClosed else { return false }
        guard !env.isScheduleDedicatedGroup(chatID) else { return false }
        let name = await resolveGroupName(chatID: chatID, fallback: chatName)
        if FeishuBridgeSyncEngine.isAgentRunningInForeground(pane) {
            let current = topicStore.binding(for: pane.id)
            let layout = syncEngine.sessionLayout(forChatType: "group", chatID: chatID)
            if !FeishuBridgeSyncEngine.binding(current, streamsInto: chatID, layout: layout) {
                guard await sharePaneTopicToGroup(
                    pane: pane,
                    in: model,
                    targetChatID: chatID,
                    targetChatName: name,
                    grantGroupTalk: false,
                    previousBinding: current,
                    sharerOpenID: requesterOpenID
                ) != nil else {
                    return false
                }
            }
            await bindGroupRecord(chatID: chatID, chatName: name, paneID: pane.id)
            let liveAgentName = FeishuBridgeSyncEngine.resolveAgentDisplayName(
                for: pane,
                preserving: topicStore.binding(for: pane.id)?.agentName
            )
            syncEngine.recordGroupBindingLastAgent(
                liveAgentName,
                sessionKey: topicStore.binding(for: pane.id)?.agentSessionKey ?? pane.restoredAgentSessionKey,
                forPane: pane.id
            )
            return true
        }
        await bindGroupRecord(chatID: chatID, chatName: name, paneID: pane.id)
        let resolved = resolvedRelaunchPlan(for: pane)
        let plan = resolved.plan
        if resolved.source != .defaultPreference {
            syncEngine.recordGroupBindingLastAgent(plan.agent.displayName, forPane: pane.id)
        }
        let next: String
        if let byHand = reopenedByHand(in: pane, plan: resolved) {
            next = byHand.onBinding
        } else if plan.resumedConversation != nil {
            next = L(format: "No agent is running in this tab. Your next message reopens its previous %@ conversation with that message as the next turn.", plan.agent.displayName)
        } else if resolved.source == .defaultPreference {
            next = L(format: "No agent is running in this tab and no previous agent is on record. Your next message starts %@ using your default setting with that message as its task.", plan.agent.displayName)
        } else {
            next = L(format: "No agent is running in this tab. Your next message starts %@ in it with that message as its task.", plan.agent.displayName)
        }
        await postGroupNotice(
            chatID: chatID,
            title: "📌 \(L("Group Bound to Terminal Tab"))",
            tag: L("Bound"),
            body: "**\(FeishuStreamingCardBuilder.escapeMarkdownInline(Self.paneDisplayName(pane, in: model)))**\n"
                + "<font color='grey'>\(FeishuStreamingCardBuilder.escapeMarkdownInline(next))</font>"
        )
        return true
    }

    /// Releases a flat group's tab. The terminal keeps running on this Mac.
    @discardableResult
    func unbindGroup(chatID: String, announce: Bool) async -> FeishuGroupBinding? {
        guard let removed = topicStore.removeGroupBinding(chatID: chatID) else { return nil }
        stopStreaming(paneID: removed.paneID, intoGroup: chatID)
        if announce {
            let tabName = syncEngine.locatePane(removed.paneID).map { Self.paneDisplayName($0.1, in: $0.0) } ?? L("Terminal Tab")
            await postGroupNotice(
                chatID: chatID,
                title: "📌 \(L("Group Unbound"))",
                tag: L("Unbound"),
                body: "**\(FeishuStreamingCardBuilder.escapeMarkdownInline(tabName))**\n"
                    + "<font color='grey'>\(FeishuStreamingCardBuilder.escapeMarkdownInline(L("The terminal tab keeps running on this Mac. Your next message starts a new session; send /bind to bind a tab instead.")))</font>"
            )
        }
        return removed
    }

    /// Creates a group with the owner in it, named after `pane`.
    func createGroupChat(for pane: TerminalPane, in model: WorkspaceModel, ownerOpenID: String) async throws -> FeishuDiscoveredChat {
        let rawName = "\(Self.paneDisplayName(pane, in: model)) · Fugue"
        let name = String(rawName.prefix(60))
        let created = try await messaging.createGroupChat(name: name, ownerOpenID: ownerOpenID, preferences: env.preferences())
        var chats = env.discoveredChats()
        if !chats.contains(where: { $0.id == created.id }) {
            chats.insert(created, at: 0)
            env.setDiscoveredChats(chats)
        }
        return created
    }

    // MARK: - Agent Relaunch

    enum RelaunchOutcome: Equatable {
        case started
        /// The tab's foreground program is something other than an idle shell or an agent.
        case busy(program: String)
        /// An agent launch typed moments ago has not taken over the tab yet.
        case starting
        /// Another operation held the tab for `inboundPaneLockTimeout`, so nothing was typed.
        case paneBusy
        case failed
        /// The tab's agent is reopened only by hand: nothing was typed, the message was not
        /// delivered, and the restored record stays so the conversation can still be reopened in the
        /// terminal.
        case manualResume(ReopenByHand)
    }

    /// An agent that is gone from its tab and that Fugue does not start again: it ran with an
    /// account or settings of its own (`SessionRestoreSnapshot.Agent.manualResume`,
    /// `FeishuTopicBinding.agentOwnSetup`), or nobody knows with which. One Fugue starts has the
    /// usual ones, and a message handed to it would go to another account.
    struct ReopenByHand: Equatable {
        var agent: String
        /// The arguments that reopen its conversation, when that is known.
        var resumeArguments: String?
        /// It is known to have had a setup of its own.
        var isKnown: Bool

        /// To a group whose message stays undelivered for it.
        var notDelivered: String {
            let why = isKnown
                ? L(format: "This message was not delivered. This tab's previous %@ was started with its own launcher or settings, so Fugue does not reopen it.", agent)
                : L(format: "This message was not delivered. Fugue cannot tell which account or settings this tab's previous %@ was started with, so it does not reopen it.", agent)
            let how = resumeArguments.map {
                L(format: "Reopen it in the terminal the way you started it, adding `%@`, then send your message again. Send /new to start a new conversation with the usual launch command instead.", $0)
            } ?? L("Start it in the terminal the way you started it, then send your message again. Send /new to start a new conversation with the usual launch command instead.")
            return why + "\n" + how
        }

        /// To a group bound to its tab.
        var onBinding: String {
            let why = isKnown
                ? L(format: "No agent is running in this tab. Its previous %@ was started with its own launcher or settings, so Fugue does not reopen it.", agent)
                : L(format: "No agent is running in this tab. Fugue cannot tell which account or settings its previous %@ was started with, so it does not reopen it.", agent)
            let how = resumeArguments.map {
                L(format: "Reopen it in the terminal the way you started it, adding `%@`; until then, messages sent here are not delivered. Send /new to start a new conversation with the usual launch command instead.", $0)
            } ?? L("Start it in the terminal the way you started it; until then, messages sent here are not delivered. Send /new to start a new conversation with the usual launch command instead.")
            return why + "\n" + how
        }
    }

    /// What a group message starts in a bound tab with no agent running.
    struct RelaunchPlan: Equatable {
        var agent: FeishuLauncherAgent
        /// The restored conversation to reopen; nil starts a new one.
        var resumedConversation: SessionRestoreSnapshot.Agent?
    }

    /// Which record determined the agent chosen by `relaunchPlan(for:)` — logged on every relaunch
    /// and used to surface an explicit notice whenever the global default setting had to be used.
    enum RelaunchAgentSource: String, Equatable {
        case restoredConversation
        case activeBinding
        case archivedBinding
        case restoredSessionKey
        case previousPaneBinding
        case restoredAgentKind
        case groupBindingLastAgent
        case defaultPreference
    }

    /// The tab keeps the agent it had. A tab Fugue restored whose conversation never came back
    /// (its resume command failed, say because the network was not up yet after a reboot) reopens that
    /// conversation; a tab whose agent exited starts the same agent again. Only a tab with no agent
    /// on record starts the default agent.
    func relaunchPlan(for pane: TerminalPane) -> RelaunchPlan {
        resolvedRelaunchPlan(for: pane).plan
    }

    func resolvedRelaunchPlan(for pane: TerminalPane) -> (plan: RelaunchPlan, source: RelaunchAgentSource) {
        if let restored = pane.restoredAgent,
           pane.restoredAgentSessionKey == restored.sessionIdentityKey,
           let agent = CodingAgent(rawValue: restored.agent).flatMap(FeishuLauncherAgent.init(agent:)),
           restored.resumeCommand != nil {
            return (RelaunchPlan(agent: agent, resumedConversation: restored), .restoredConversation)
        }
        if let previous = previousAgentWithSource(of: pane) {
            return (RelaunchPlan(agent: previous.agent, resumedConversation: nil), previous.source)
        }
        return (RelaunchPlan(agent: defaultRelaunchAgent(), resumedConversation: nil), .defaultPreference)
    }

    /// The agent that last ran in `pane`, newest record first: its binding (the agent may have just
    /// exited), the binding archived when its agent exited, what Fugue restored into it (with or
    /// without a session ID), its one-hop previous pane, and finally the persistent `lastAgent`
    /// carried on the flat group binding across any number of restarts.
    private func previousAgentWithSource(of pane: TerminalPane) -> (agent: FeishuLauncherAgent, source: RelaunchAgentSource)? {
        func launcher(named name: String?) -> FeishuLauncherAgent? {
            guard let name else { return nil }
            if let direct = FeishuLauncherAgent(rawValue: name) { return direct }
            return CodingAgent.detect(text: name).flatMap(FeishuLauncherAgent.init(agent:))
        }
        func launcher(fromSessionKey key: String?) -> FeishuLauncherAgent? {
            guard let key, !key.isEmpty,
                  let raw = key.split(separator: ":", maxSplits: 1).first else { return nil }
            return CodingAgent(rawValue: String(raw)).flatMap(FeishuLauncherAgent.init(agent:))
        }
        if let binding = topicStore.binding(for: pane.id),
           let agent = launcher(named: binding.agentName) ?? launcher(fromSessionKey: binding.agentSessionKey) {
            return (agent, .activeBinding)
        }
        if let archived = topicStore.archivedBindingsByPaneID[pane.id],
           let agent = launcher(named: archived.agentName) ?? launcher(fromSessionKey: archived.agentSessionKey) {
            return (agent, .archivedBinding)
        }
        if let agent = launcher(fromSessionKey: pane.restoredAgentSessionKey) {
            return (agent, .restoredSessionKey)
        }
        if let previousPaneID = pane.restoredFromPaneID,
           let record = topicStore.binding(for: previousPaneID) ?? topicStore.archivedBindingsByPaneID[previousPaneID],
           let agent = launcher(named: record.agentName) ?? launcher(fromSessionKey: record.agentSessionKey) {
            return (agent, .previousPaneBinding)
        }
        if let kind = pane.restoredAgentKind,
           let agent = CodingAgent(rawValue: kind).flatMap(FeishuLauncherAgent.init(agent:)) ?? launcher(named: kind) {
            return (agent, .restoredAgentKind)
        }
        if let saved = topicStore.groupBinding(forPane: pane.id)?.lastAgent,
           let agent = launcher(named: saved) {
            return (agent, .groupBindingLastAgent)
        }
        return nil
    }

    /// The agent `plan` would start in `pane`, when it is not for Fugue to start again. One whose
    /// setup nobody noted (it exited before that was known, or an earlier version did not look) is
    /// if its conversation is in the usual folder, unless it ran on a remote host, whose folders are
    /// not on this disk. With no agent on record there is nothing to go wrong with.
    func reopenedByHand(in pane: TerminalPane, plan: (plan: RelaunchPlan, source: RelaunchAgentSource)) -> ReopenByHand? {
        let agent = plan.plan.agent
        if let restored = plan.plan.resumedConversation {
            guard restored.manualResume == true else { return nil }
            return ReopenByHand(agent: agent.displayName, resumeArguments: agent.agent.resumeArguments(sessionID: restored.sessionID), isKnown: restored.setupUnknown != true)
        }
        let group = topicStore.groupBinding(forPane: pane.id)
        let topic = topicStore.binding(for: pane.id) ?? topicStore.archivedBindingsByPaneID[pane.id]
            ?? pane.restoredFromPaneID.flatMap { topicStore.binding(for: $0) ?? topicStore.archivedBindingsByPaneID[$0] }
        let fresh = pane.restoredFreshAgent.flatMap { $0.setupUnknown == true ? nil : $0.manualResume }
        let own = topic.map { $0.agentOwnSetup } ?? group?.agentOwnSetup ?? fresh
        let prefix = agent.agent.rawValue + ":"
        let sessionID = [topic?.agentSessionKey, pane.restoredAgentSessionKey].compactMap { $0 }.first { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
        switch own {
        case false?: return nil
        case true?: break
        case nil:
            guard plan.source != .defaultPreference, pane.serverClient?.remoteHostID == nil,
                  agent.agent == .claude || agent.agent.keepsAccountInFolder,
                  !(sessionID.map { AgentConfigFolder.usualHas(agent.agent, $0) } ?? false) else { return nil }
        }
        return ReopenByHand(agent: agent.displayName, resumeArguments: sessionID.map(agent.agent.resumeArguments), isKnown: own != nil)
    }

    /// `/new` or `/clear`: the user asks for a new conversation, with the usual launch command.
    static func asksForNewConversation(_ message: String) -> Bool {
        ["/new", "/clear"].contains(message.split(whereSeparator: \.isWhitespace).first?.lowercased() ?? "")
    }

    /// Starts the tab's agent again (see `relaunchPlan(for:)`) in a bound tab whose agent is not
    /// running, with `prompt` as its task. The command is typed only at an idle shell prompt; a slash
    /// command such as `/clear` starts the agent without a task.
    func relaunchAgent(
        in pane: TerminalPane,
        model: WorkspaceModel,
        group: FeishuGroupBinding,
        prompt: String,
        requesterOpenID: String
    ) async -> RelaunchOutcome {
        if let blocker = relaunchBlocker(for: pane) { return blocker }
        // Planned before the exited agent's binding is finalized below, while it still names the agent.
        let resolved = resolvedRelaunchPlan(for: pane)
        let plan = resolved.plan
        let task = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        // An agent reopened only by hand has a resume command that only prints how. Typing it would
        // start nothing and drop the message, and clearing the record would let the next message start
        // the agent under the usual command, maybe another account. So nothing is typed or cleared:
        // each message is answered with how to reopen it, until it is reopened in the terminal or
        // `/new` or `/clear` asks for a new conversation.
        if !Self.asksForNewConversation(task), let byHand = reopenedByHand(in: pane, plan: resolved) {
            FeishuBridgeLogger.auth.notice("Group message not delivered to pane \(pane.id.uuidString, privacy: .public): its last agent, \(plan.agent.rawValue, privacy: .public), is reopened only by hand")
            return .manualResume(byHand)
        }
        let lockTimeout = topicStore.inboundPaneLockTimeout
        if topicStore.binding(for: pane.id) != nil {
            // The exited agent's binding; finalizing takes the pane lock itself.
            guard await syncEngine.finalizeExitedTopic(
                paneID: pane.id,
                livePane: pane,
                lockTimeout: lockTimeout,
                reason: "a group message restarts the agent"
            ) else { return .paneBusy }
        }

        guard await topicStore.waitForPaneIdleAndLock(pane.id, timeout: lockTimeout) else { return .paneBusy }
        defer { topicStore.unlockPane(pane.id) }
        // Another message may have launched the agent while this one waited for the pane.
        if let blocker = relaunchBlocker(for: pane) { return blocker }
        if topicStore.binding(for: pane.id) != nil { return .starting }

        let launchPrompt = task.hasPrefix("/") ? "" : task
        // A slash command such as `/new` or `/clear` asks for a new conversation, not the restored one.
        let reopened = task.hasPrefix("/") ? nil : plan.resumedConversation
        let isClearRelaunch = FeishuTerminalOutputSegmenter.isSlashClearCommand(task)
        let appliedClearPlaceholder: String? = (isClearRelaunch && SessionClearTabNamingPreference.isEnabled(model.preferencesStore.defaults))
            ? model.applySessionClearTabPlaceholder(forPaneID: pane.id, detectedAgent: plan.agent.agent)
            : nil
        let resumeCommand = reopened.flatMap { prepareResumeCommand(for: $0, initialPrompt: launchPrompt) }
        FeishuBridgeLogger.auth.notice("Group message starts \(plan.agent.rawValue, privacy: .public) in pane \(pane.id.uuidString, privacy: .public) (source: \(resolved.source.rawValue, privacy: .public)); reopening the restored conversation: \(resumeCommand != nil)")
        if plan.resumedConversation != nil {
            // One try: if this resume fails too, the next message starts a new conversation instead
            // of failing the same way again.
            pane.restoredAgentSessionKey = nil
            pane.restoredAgent = nil
        }
        let launched = await launchAgentAndBindTopic(
            selectedAgent: plan.agent,
            resolvedModel: nil,
            resolvedEffort: nil,
            resolvedFastMode: false,
            effectiveLaunchPrompt: launchPrompt,
            effectivePendingPrompt: launchPrompt.isEmpty ? nil : launchPrompt,
            targetPane: pane,
            targetSession: model,
            chatID: group.chatID,
            chatType: "group",
            requesterOpenID: requesterOpenID,
            messageID: "",
            baselineCleanLines: syncEngine.captureCleanedTerminalLines(from: pane),
            desiredTabLabel: nil,
            launchCommandOverride: resumeCommand
        )
        guard launched != nil else { return .failed }
        if appliedClearPlaceholder != nil {
            syncEngine.requestImmediateFlatGroupAutoRename(forPaneID: pane.id)
        }
        if resolved.source == .defaultPreference {
            await postGroupNotice(
                chatID: group.chatID,
                title: "ℹ️ \(L("Started Default Agent"))",
                tag: L("Default"),
                body: L(format: "No previous agent was on record for this tab, so Fugue started %@ using your default setting.", plan.agent.displayName)
            )
        }
        return .started
    }

    /// Why the launch command must not be typed into `pane` right now, if anything stops it.
    func relaunchBlocker(for pane: TerminalPane) -> RelaunchOutcome? {
        if FeishuBridgeSyncEngine.isAgentRunningInForeground(pane) { return .starting }
        if isAwaitingLaunchConfirmation(for: pane.id) { return .starting }
        // A restored tab types its agent's resume command at the first prompt (a tab opened from the
        // web terminal its launch). Until then, and for a moment after while the agent starts, the
        // tab looks like an idle shell; a launch typed now would run into that agent.
        if pane.hasPendingFirstPromptInput { return .starting }
        if let typed = pane.firstPromptInputSentAt,
           Date().timeIntervalSince(typed) < FeishuBridgeSyncEngine.shellLaunchGraceWindow {
            return .starting
        }
        if let pending = topicStore.binding(for: pane.id),
           pending.hasObservedForegroundAgent != true,
           let launchedAt = pending.launchedFromShellAt,
           Date().timeIntervalSince(launchedAt) < FeishuBridgeSyncEngine.shellLaunchGraceWindow {
            return .starting
        }
        let program = ProgramIconCatalog.normalized(pane.programName)
        guard pane.controlMetrics.pid > 0, FeishuBridgeSyncEngine.interactiveShellNames.contains(program) else {
            return .busy(program: pane.programName.isEmpty ? L("another program") : pane.programName)
        }
        // A script under a shell's name holds the terminal: text typed now would reach whatever it
        // starts. Soon after a launch or resume was typed it is most likely an agent wrapper (such as
        // `claude-vps`) still waiting for its network before it starts the agent.
        guard pane.isForegroundInteractiveShell(live: true) else {
            let typedAt = [pane.firstPromptInputSentAt, topicStore.binding(for: pane.id)?.launchedFromShellAt].compactMap { $0 }.max()
            if let typedAt, Date().timeIntervalSince(typedAt) < Self.agentWrapperStartupWindow {
                return .starting
            }
            return .busy(program: pane.programName)
        }
        return nil
    }

    /// How long after typing an agent's launch or resume a shell script in the foreground counts as
    /// that agent still starting: an agent wrapper may wait this long for its network.
    static let agentWrapperStartupWindow: TimeInterval = 120

    func defaultRelaunchAgent() -> FeishuLauncherAgent {
        FeishuLauncherAgent(rawValue: env.preferences().defaultLauncherAgent) ?? .codex
    }

    // MARK: - `/bind` Picker

    /// Terminal tabs a group can bind to, agents first.
    func bindablePanes() -> [(model: WorkspaceModel, pane: TerminalPane)] {
        var agents: [(WorkspaceModel, TerminalPane)] = []
        var others: [(WorkspaceModel, TerminalPane)] = []
        for model in slashHandlers.liveLauncherSessions() {
            for tab in model.tabs {
                for paneID in tab.paneIDs {
                    guard let pane = model.panes[paneID], !pane.isClosed, pane.exited == nil else { continue }
                    if FeishuBridgeSyncEngine.isAgentRunningInForeground(pane) {
                        agents.append((model, pane))
                    } else {
                        others.append((model, pane))
                    }
                }
            }
        }
        return agents + others
    }

    /// `/bind` or `/bind <name>`: binds directly when the name matches exactly one tab, otherwise
    /// posts a picker card.
    func handleBindCommand(query: String, msg: FeishuInboundMessage) async {
        if env.isScheduleDedicatedGroup(msg.chatID) {
            await replyDedicatedScheduleGroupNotice(to: msg)
            return
        }
        let candidates = bindablePanes()
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !needle.isEmpty {
            let matches = candidates.filter { entry in
                [Self.paneDisplayName(entry.pane, in: entry.model), entry.model.workspaceName, entry.pane.title]
                    .contains { $0.lowercased().contains(needle) }
            }
            if matches.count == 1 {
                let match = matches[0]
                if await bindGroup(chatID: msg.chatID, chatName: "", pane: match.pane, in: match.model, requesterOpenID: msg.senderOpenID) {
                    return
                }
            }
        }
        guard !candidates.isEmpty else {
            await slashHandlers.postStatusReply(
                title: "📌 \(L("Bind Group to Terminal Tab"))",
                tagText: L("No Tab"),
                tagColor: "orange",
                bodyMarkdown: L("No open terminal tab in Fugue to bind. Open one on your Mac, or send a message to start a new session."),
                msg: msg,
                binding: nil
            )
            return
        }
        let current = topicStore.groupBinding(forChat: msg.chatID)?.paneID
        let options = candidates.prefix(40).map { entry -> FeishuLauncherOption in
            let marker = FeishuBridgeSyncEngine.isAgentRunningInForeground(entry.pane) ? "🤖" : "⌨️"
            let suffix = entry.pane.id == current ? " · \(L("Current"))" : ""
            return FeishuLauncherOption(
                value: entry.pane.id.uuidString,
                label: "\(marker) \(Self.paneDisplayName(entry.pane, in: entry.model)) — \(entry.model.workspaceName)\(suffix)"
            )
        }
        let groupName = await resolveGroupName(chatID: msg.chatID, fallback: "")
        guard let cardData = try? FeishuStreamingCardBuilder.buildGroupBindPickerCardData(
            groupName: groupName,
            chatID: msg.chatID,
            paneOptions: Array(options),
            selectedPaneValue: (current ?? candidates[0].pane.id).uuidString
        ) else { return }
        _ = await syncEngine.replyNoticeCard(to: msg, binding: nil, fallbackRootMessageID: "", cardData: cardData)
    }

    func handleUnbindCommand(msg: FeishuInboundMessage) async {
        if await unbindGroup(chatID: msg.chatID, announce: true) == nil {
            await slashHandlers.postStatusReply(
                title: "📌 \(L("Group Unbound"))",
                tagText: L("Unbound"),
                tagColor: "neutral",
                bodyMarkdown: L("This group is not bound to a terminal tab."),
                msg: msg,
                binding: nil
            )
        }
    }

    func handleGroupBindSubmit(_ action: FeishuInboundCardAction) async -> [String: Any]? {
        let chatID = (action.value["chat"] ?? action.openChatID).trimmingCharacters(in: .whitespacesAndNewlines)
        if env.isScheduleDedicatedGroup(chatID) {
            return FeishuBridgeSlashHandlers.inlineCardCallbackResponse(
                toastType: "error",
                toastContent: FeishuScheduleRouting.dedicatedScheduleGroupRejectionMessage
            )
        }
        guard let paneID = UUID(uuidString: action.formValue["target_pane"] ?? ""),
              let (model, pane) = syncEngine.locatePane(paneID), !pane.isClosed else {
            return FeishuBridgeSlashHandlers.inlineCardCallbackResponse(
                toastType: "warning",
                toastContent: L("The selected terminal tab is no longer open.")
            )
        }
        guard await bindGroup(chatID: chatID, chatName: "", pane: pane, in: model, requesterOpenID: action.operatorOpenID) else {
            return FeishuBridgeSlashHandlers.inlineCardCallbackResponse(
                toastType: "error",
                toastContent: L("Could not bind this group to the terminal tab.")
            )
        }
        let tabName = Self.paneDisplayName(pane, in: model)
        let doneCard = FeishuStreamingCardBuilder.buildLauncherStatusCardObject(
            title: "📌 \(L("Group Bound to Terminal Tab"))",
            tagText: L("Bound"),
            tagColor: "green",
            bodyMarkdown: "✅ **\(FeishuStreamingCardBuilder.escapeMarkdownInline(tabName))** — \(FeishuStreamingCardBuilder.escapeMarkdownInline(model.workspaceName))"
        )
        return FeishuBridgeSlashHandlers.inlineCardCallbackResponse(
            toastType: "success",
            toastContent: L(format: "Bound this group to %@", tabName),
            cardObject: doneCard
        )
    }

    func handleGroupBindCancel(_ action: FeishuInboundCardAction) async -> [String: Any]? {
        let cancelled = FeishuStreamingCardBuilder.buildLauncherStatusCardObject(
            title: "📌 \(L("Bind Group to Terminal Tab"))",
            tagText: L("Cancelled"),
            tagColor: "neutral",
            bodyMarkdown: "<font color='grey'>\(FeishuStreamingCardBuilder.escapeMarkdownInline(L("Binding cancelled.")))</font>"
        )
        return FeishuBridgeSlashHandlers.inlineCardCallbackResponse(
            toastType: "info",
            toastContent: L("Binding cancelled."),
            cardObject: cancelled
        )
    }

    // MARK: - Helpers

    static func paneDisplayName(_ pane: TerminalPane, in model: WorkspaceModel) -> String {
        let tab = model.tabs.first { $0.paneIDs.contains(pane.id) }
        let candidates = [tab?.label, pane.label, pane.title, model.workspaceName]
        return candidates.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty } ?? L("Terminal Tab")
    }

    func resolveGroupName(chatID: String, fallback: String) async -> String {
        let trimmed = fallback.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        if let known = env.discoveredChats().first(where: { $0.id == chatID }), !known.name.isEmpty {
            return known.name
        }
        if let stored = topicStore.groupBinding(forChat: chatID)?.chatName, !stored.isEmpty, stored != chatID {
            return stored
        }
        return await resolveAvailableGroupChats().first(where: { $0.id == chatID })?.name ?? chatID
    }

    func postGroupNotice(chatID: String, title: String, tag: String, body: String) async {
        guard let card = try? FeishuStreamingCardBuilder.buildLauncherStatusCardData(
            title: title,
            tagText: tag,
            tagColor: "blue",
            bodyMarkdown: body
        ) else { return }
        do {
            _ = try await messaging.postCard(
                cardData: card,
                preferences: env.preferences(),
                receiveIDOverride: chatID,
                receiveIDTypeOverride: FeishuReceiveIDType.chatID.rawValue
            )
        } catch {
            FeishuBridgeLogger.sync.warning("Failed to post group binding notice: \(error.localizedDescription, privacy: .public)")
        }
    }
}
