import Foundation

/// How the model picker offers a speed (Codex's service tiers: Standard, Fast, ...).
public enum DeckSpeedControl: Equatable, Sendable {
    /// Not Codex, or a model with no tier besides the standard one.
    case hidden
    /// A Codex draft or handoff (applied at launch), a Codex thread Deck runs through its own
    /// app-server, or a Codex tab on this Mac's server's app-server (sent with each new turn).
    case enabled
    /// A Codex conversation Deck cannot send a speed to: shown, not changed (why).
    case disabled(String)
}

/// The speed of a Codex conversation, remembered per conversation like Plan mode
/// (`planModeByThread`). Picked in the model picker; a Codex thread on Deck's app-server gets it
/// as `serviceTier` on every `turn/start` while one is picked ("default" for the standard speed,
/// the tier's id such as "priority" for Fast), a new conversation at its start (`thread/start`, or
/// `agent.launch`'s `fast_mode` / `-c service_tier=…` for one started in a terminal tab). Steering
/// carries none. Only tiers the model lists are sent: Codex refuses the others ("Service tier `X`
/// is unavailable for model `Y`"), so a model without the picked tier falls back to the standard
/// speed. Shown as current: the pick, else what the thread reports, else the standard speed; for a
/// Codex Deck cannot send a speed to, what it reports first (`refreshTerminalServiceTier`).
extension DeckStore {
    nonisolated static var standardServiceTier: String { DeckServiceTier.standardID }

    nonisolated static let speedUnavailableReason = "仅 App Server 托管的 Codex 会话可切换速度"

    /// The tiers the composer's model offers besides the standard one.
    public var effectiveComposerServiceTiers: [DeckServiceTier] {
        guard effectiveComposerAgent == .codex else { return [] }
        return effectiveComposerCatalogModel?.serviceTiers ?? []
    }

    public var composerSpeedControl: DeckSpeedControl {
        guard !effectiveComposerServiceTiers.isEmpty else { return .hidden }
        if composerStartsAnAgent || isActiveThreadAppServer || isActiveThreadHostedCodex { return .enabled }
        return .disabled(Self.speedUnavailableReason)
    }

    /// The selected tab runs Codex on this Mac's server's app-server: its prompts go as
    /// `app_server.prompt`, which carries a speed.
    var isActiveThreadHostedCodex: Bool {
        guard hasActiveThread, !isActiveThreadAppServer, currentThreadAgentPreset == .codex,
              let block = hostedAppServerBlock(selectedBlock) else { return false }
        return (block.agent ?? block.program_name).lowercased() == "codex"
    }

    /// The conversation key of a tab on this Mac's server.
    nonisolated static func hostedThreadKey(_ block: DeckBlockSnapshot) -> String {
        threadKey(hostID: DeckHostConfig.localMac.id, sessionID: block.session_id, windowID: block.window_id)
    }

    /// The `speed` an `app_server.prompt` to a hosted Codex tab carries: the speed picked for the
    /// conversation, checked against the model it runs (nil when nothing is picked, and while a
    /// turn runs: the prompt is steered into it, which takes no speed).
    func hostedTurnServiceTier(block: DeckBlockSnapshot) -> String? {
        let key = Self.hostedThreadKey(block)
        guard (block.agent ?? block.program_name).lowercased() == "codex", serviceTierByThread[key] != nil,
              threadActivityByKey[key] != .working else { return nil }
        let running = activeThreadKey == key ? activeTerminalCodexRunning?.model : nil
        let modelID = running ?? selectedModelByThread[key]
        let catalog = catalogModels(for: .codex, isLocal: true)
        let model = modelID.flatMap { id in catalog.first { Self.modelEntry($0, matches: id, agent: .codex) } }
        return serviceTierForTurn(threadKey: key, model: model)
    }

    /// The speed a hosted thread runs on, as the server's `app_server.block` reports it
    /// (`thread.service_tier`); nil when it does not say.
    nonisolated static func hostedServiceTier(fromThread thread: [String: Any]?) -> String? {
        guard let tier = (thread?["service_tier"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !tier.isEmpty else { return nil }
        return tier
    }

    /// Reads the hosted Codex tab's thread for the speed it runs on (`app_server.block`): at most
    /// every 10 s per tab, unless `force` (right after a prompt that named one).
    func refreshHostedServiceTier(block: DeckBlockSnapshot, force: Bool = false) {
        guard (block.agent ?? block.program_name).lowercased() == "codex",
              hostedAppServerBlock(block) != nil, let client = localServer else { return }
        let key = Self.hostedThreadKey(block)
        if !force, let last = hostedServiceTierReadAt[key], Date().timeIntervalSince(last) < 10 { return }
        hostedServiceTierReadAt[key] = Date()
        let blockID = block.block_id
        Task { [weak self] in
            if force { try? await Task.sleep(nanoseconds: 800_000_000) }
            guard let self else { return }
            do {
                let thread = try await client.appServerThread(blockID: blockID)
                let attached = (thread != nil)
                if self.hostedAppServerAttachedByBlockID[blockID] != attached {
                    self.hostedAppServerAttachedByBlockID[blockID] = attached
                }
                if let tier = Self.hostedServiceTier(fromThread: thread) {
                    self.noteReportedServiceTier(tier, threadKey: key)
                }
            } catch {
                // Transient RPC errors leave attachment state unchanged until the next read.
            }
        }
    }

    /// The speed picked or reported for the composer's conversation, before it is checked against
    /// the model; nil when neither says.
    private var composerServiceTierChoice: String? {
        if let pending = pendingAgentSwitch { return pending.targetServiceTier }
        if !hasActiveThread { return activeDraft?.serviceTier }
        guard let key = activeThreadKey else { return nil }
        let picked = serviceTierByThread[key], reported = appServerServiceTierByThread[key]
        // A pick reaches a Codex in a terminal of its own only at its start; `/fast` changes it there.
        return isActiveThreadAppServer || isActiveThreadHostedCodex ? picked ?? reported : reported ?? picked
    }

    /// Reads the speed of a Codex tab that is not on the server's app-server (`agent.status`: its
    /// footer and its log), for the chip's ⚡: at most every 5 s per tab.
    func refreshTerminalServiceTier(block: DeckBlockSnapshot, threadKey: String?, client: DeckServerClient) async {
        guard (block.agent ?? block.program_name).lowercased() == "codex",
              hostedAppServerAttachedByBlockID[block.block_id] != true, let key = threadKey,
              serverSupports(DeckServerFeatureName.agentStatus, blockID: block.block_id) else { return }
        if let last = terminalServiceTierReadAt[key], Date().timeIntervalSince(last) < 5 { return }
        terminalServiceTierReadAt[key] = Date()
        guard let tier = try? await client.fetchAgentStatus(blockID: block.block_id).serviceTier, !tier.isEmpty,
              hostedAppServerAttachedByBlockID[block.block_id] != true else { return }
        noteReportedServiceTier(tier, threadKey: key)
    }

    /// The speed in effect for the composer's conversation: a tier id, or "default".
    public var effectiveComposerServiceTier: String {
        Self.reconciledServiceTier(composerServiceTierChoice, for: effectiveComposerCatalogModel)
    }

    /// The composer's chip marks a speed other than the standard one (⚡).
    public var composerRunsFasterThanStandard: Bool {
        composerSpeedControl != .hidden && effectiveComposerServiceTier != Self.standardServiceTier
    }

    /// `tier` when `model` offers it, else the standard speed.
    nonisolated static func reconciledServiceTier(_ tier: String?, for model: DeckAppServerModel?) -> String {
        guard let tier, tier != standardServiceTier, let model, model.offers(serviceTier: tier) else {
            return standardServiceTier
        }
        return tier
    }

    /// A speed picked in the model picker: for the conversation the composer talks to, applied at
    /// once (its next turn, or its start).
    public func selectComposerServiceTier(_ tier: String) {
        guard composerSpeedControl == .enabled else { return }
        if var pending = pendingAgentSwitch {
            guard pending.targetServiceTier != tier else { return }
            pending.targetServiceTier = tier
            pendingAgentSwitch = pending
            return
        }
        if !hasActiveThread {
            ensureActiveDraftExists()
            guard activeDraft?.serviceTier != tier else { return }
            activeDraft?.serviceTier = tier
            syncActiveDraftToPendingTab()
            return
        }
        guard let key = activeThreadKey, serviceTierByThread[key] != tier else { return }
        serviceTierByThread[key] = tier
    }

    /// After a model or agent change: a speed the new model does not offer goes back to the
    /// standard one (sent as such, so the thread does not keep asking for it).
    func fallBackToStandardSpeedIfUnoffered() {
        guard let choice = composerServiceTierChoice, choice != Self.standardServiceTier else { return }
        let model = effectiveComposerCatalogModel
        if effectiveComposerAgent == .codex, let model, model.offers(serviceTier: choice) { return }
        let standard = Self.standardServiceTier
        if var pending = pendingAgentSwitch {
            pending.targetServiceTier = standard
            pendingAgentSwitch = pending
        } else if !hasActiveThread {
            guard activeDraft != nil else { return }
            activeDraft?.serviceTier = standard
            syncActiveDraftToPendingTab()
        } else if let key = activeThreadKey {
            serviceTierByThread[key] = standard
        }
    }

    /// What a `turn/start` of thread `key` carries: the picked speed while one is picked (nil
    /// otherwise: the thread keeps its own), the standard one when `model` does not list it.
    func serviceTierForTurn(threadKey key: String, model: DeckAppServerModel?) -> String? {
        guard let picked = serviceTierByThread[key] else { return nil }
        return Self.reconciledServiceTier(picked, for: model)
    }

    /// The speed a new Codex conversation starts with: the pick, checked against its model (nil
    /// when nothing was picked, or for another agent).
    /// A registered command's model has the speeds that command lists for it.
    func launchServiceTier(_ picked: String?, agent: DeckAgentPreset, modelID: String?, isLocal: Bool,
                           registered: DeckAgentCommandRef? = nil, hostID: String = "") -> String? {
        guard agent == .codex, let picked else { return nil }
        if let registered {
            guard case .listed(let models) = agentCommandModels[Self.commandKey(hostID: hostID, id: registered.id)] else { return nil }
            return Self.reconciledServiceTier(picked, for: models.first { $0.model == modelID ?? "" })
        }
        let catalog = catalogModels(for: agent, isLocal: isLocal)
        let model = modelID.flatMap { id in catalog.first { Self.modelEntry($0, matches: id, agent: agent) } }
            ?? ((modelID?.isEmpty ?? true) ? Self.defaultModel(in: catalog) : nil)
        return Self.reconciledServiceTier(picked, for: model)
    }

    /// The speed a thread reports (`thread/start`, `thread/resume`, `thread/settings/updated`).
    func noteReportedServiceTier(_ tier: String, threadKey key: String) {
        if appServerServiceTierByThread[key] != tier { appServerServiceTierByThread[key] = tier }
    }

    /// ⌘1…⌘9 while the model picker is open: picks that row of its list. False when there is no
    /// such row (the shortcut does what it does otherwise).
    @discardableResult
    public func pickModelByShortcut(_ number: Int) -> Bool {
        guard modelPickerOpen, number >= 1, number <= modelPickerShortcutItems.count else { return false }
        pickModelInPicker(modelPickerShortcutItems[number - 1])
        return true
    }

    /// Whether `item` is the model the composer's conversation runs (the picker's check mark).
    public func isPickerItemSelected(_ item: DeckPickerModelItem) -> Bool {
        guard item.agent == effectiveComposerAgent, item.commandID == composerAgentCommand?.id else { return false }
        if let catModel = effectiveComposerCatalogModel {
            if item.modelID.isEmpty {
                return catModel.isDefault || catModel.model.isEmpty
            }
            return catModel.model == item.modelID || catModel.id == item.modelID
        }
        if item.agent == .claude {
            let cur = DeckClaudeModelOption.resolve(effectiveComposerSelectedModelID).slug
            return item.modelID == cur
        }
        if item.modelID.isEmpty { return true }
        return effectiveComposerSelectedModelID == item.modelID
    }
}
