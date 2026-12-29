import Foundation

/// The agents a host has and what they offer (models, efforts, permission modes), from its
/// server's `agent.catalog` (contract C3, `agent_launch.v1`). Deck asks the agents' CLIs itself
/// only for this Mac's agents when this Mac's server does not have the feature.
extension DeckStore {
    /// The host whose agents the composer offers: the one its new agent starts on.
    var agentCatalogHostID: String {
        effectiveComposerIsLocal ? DeckHostConfig.localMac.id : effectiveComposerHostID
    }

    /// The Claude Code modes the launch picker offers: those the host's server starts it in.
    public var claudeLaunchPermissionModes: [DeckClaudePermissionMode] {
        agentCatalogByHost[agentCatalogHostID]?.claudePermissionModes ?? DeckClaudePermissionMode.allCases
    }

    /// After connecting to `hostID`'s server: its `agent.catalog` when it has one; for this Mac
    /// without one (an older or unreachable server), Deck's own look at the CLIs, once.
    func startAgentDiscovery(hostID: String) {
        guard autoFetchAgentCatalog, !isDemoShowcase else { return }
        Task { [weak self] in await self?.refreshAgentCommands(hostID: hostID) }
        if directServerFeatures[hostID]?.contains(DeckServerFeatureName.agentLaunch) == true {
            Task { [weak self] in
                await self?.refreshAgentCatalog(hostID: hostID, refresh: false)
                // A conversation selected before its server answered.
                if self?.selectedHostID == hostID { await self?.refreshCodexThreadCatalog() }
            }
        } else if hostID == DeckHostConfig.localMac.id, !didStartOwnAgentDiscovery {
            didStartOwnAgentDiscovery = true
            Task { [weak self] in await self?.refreshAllDiscoveredModels() }
            Task { [weak self] in await self?.refreshInstalledAgents() }
        }
    }

    /// The selected tab, when the composer is on the Codex conversation in it.
    private var composerCodexBlock: DeckBlockSnapshot? {
        guard pendingAgentSwitch == nil, hasActiveThread, !isActiveThreadAppServer, currentThreadAgentPreset == .codex else { return nil }
        return selectedBlock
    }

    /// The catalog Codex's models are read from: the conversation's own (the provider it was
    /// started on, whatever the config names by now), else the host's.
    func codexCatalog(hostID: String) -> DeckServerAgentCatalog? {
        composerCodexBlock.flatMap { codexCatalogByBlock[$0.block_id] } ?? agentCatalogByHost[hostID]
    }

    /// The selected Codex conversation's own models, read once per tab, and again with the picker.
    func refreshCodexThreadCatalog(refresh: Bool = false, again: Bool = false) async {
        guard let block = composerCodexBlock, let client = connectedClient(hostID: selectedHostID),
              directServerFeatures[selectedHostID]?.contains(DeckServerFeatureName.agentLaunch) == true,
              refresh || again || codexCatalogByBlock[block.block_id] == nil,
              agentCatalogFetches.insert(block.block_id).inserted else { return }
        defer { agentCatalogFetches.remove(block.block_id) }
        guard let catalog = try? await client.agentCatalog(refresh: refresh, codexBlockID: block.block_id) else { return }
        if codexCatalogByBlock[block.block_id] != catalog { codexCatalogByBlock[block.block_id] = catalog }
    }

    /// The model picker opens: what the server knows by now (Codex's provider may have changed in
    /// its config since Deck connected). From the server's cache, so no CLI is asked for it.
    func modelPickerOpened() {
        guard autoFetchAgentCatalog, !isDemoShowcase else { return }
        let hostID = agentCatalogHostID
        if let command = composerAgentCommand { loadCommandModels(id: command.id) }
        guard directServerFeatures[hostID]?.contains(DeckServerFeatureName.agentLaunch) == true else { return }
        Task { [weak self] in await self?.refreshCodexThreadCatalog(again: true) }
        Task { [weak self] in await self?.refreshAgentCatalog(hostID: hostID, refresh: false) }
    }

    /// A new conversation is being set up: as `modelPickerOpened`, since it starts with a model of
    /// that list though the picker is never opened.
    func rereadCatalogForNewConversation() {
        let hostID = agentCatalogHostID
        guard autoFetchAgentCatalog, !isDemoShowcase, agentCatalogByHost[hostID] != nil else { return }
        Task { [weak self] in await self?.refreshAgentCatalog(hostID: hostID, refresh: false) }
    }

    /// The model and effort a new conversation of `agent` starts with: the ones picked, else, when
    /// the agent offers that model no longer (Codex's provider changed in its config since), what
    /// the composer shows by then. Codex would start on the old one all the same, and the new
    /// provider refuse every prompt (user report 2026-12-28).
    func offeredModel(_ picked: String?, effort: String?, agent: DeckAgentPreset, isLocal: Bool) -> (modelID: String?, effort: String?) {
        guard let picked, !picked.isEmpty, agent != .claude else { return (picked, effort) }
        let models = catalogModels(for: agent, isLocal: isLocal)
        guard !models.isEmpty, !models.contains(where: { Self.modelEntry($0, matches: picked, agent: agent) }) else { return (picked, effort) }
        let now = defaultModelAndEffort(for: agent, isLocal: isLocal)
        let entry = models.first { Self.modelEntry($0, matches: now.modelID ?? "", agent: agent) }
        return (now.modelID, Self.reconciledEffort(current: effort, for: entry))
    }

    /// What a conversation just started runs on.
    func rememberStart(of threadKey: String, modelID: String?, effort: String?) {
        if let used = replacedModelByThread.removeValue(forKey: threadKey) {
            selectedModelByThread[threadKey] = used
            selectedEffortByThread[threadKey] = nil
            return
        }
        if let modelID, !modelID.isEmpty { selectedModelByThread[threadKey] = modelID }
        if let effort, !effort.isEmpty { selectedEffortByThread[threadKey] = effort }
    }

    /// Reads `hostID`'s `agent.catalog` (`refresh`: asks the agents again rather than the
    /// server's cache).
    func refreshAgentCatalog(hostID: String, refresh: Bool) async {
        guard let client = connectedClient(hostID: hostID), agentCatalogFetches.insert(hostID).inserted else { return }
        defer { agentCatalogFetches.remove(hostID) }
        guard let catalog = try? await client.agentCatalog(refresh: refresh) else { return }
        if agentCatalogByHost[hostID] != catalog { agentCatalogByHost[hostID] = catalog }
        // Antigravity's orchestrator picks its planner and executor from this Mac's models.
        if hostID == DeckHostConfig.localMac.id, let agy = catalog.models(for: .agy) {
            antigravityOrchestratorConfig = hasCustomAntigravityOrchestratorEdit
                ? DeckModelCatalog.reconcileAntigravityOrchestratorConfig(antigravityOrchestratorConfig, catalog: agy)
                : DeckModelCatalog.loadAntigravityOrchestratorSettings(catalog: agy)
        }
    }
}
