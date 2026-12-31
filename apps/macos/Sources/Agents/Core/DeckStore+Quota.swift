import Foundation

/// Account-level local quota state per host (`agent_quota.v1`), driven by `fugue-server`'s
/// read-only `agent.quota` RPC and `agent.quota_changed` push events (zero network calls).
extension DeckStore {
    /// Whether `hostID`'s connected `fugue-server` advertises `agent_quota.v1` (or we already hold
    /// snapshots for that host, e.g. from local app-server push or tests).
    public func hostSupportsAgentQuota(hostID: String) -> Bool {
        if directServerFeatures[hostID]?.contains(DeckServerFeatureName.agentQuota) == true {
            return true
        }
        if let existing = agentQuotaByHost[hostID], !existing.isEmpty {
            return true
        }
        // Before feature negotiation completes on a fresh connection, avoid flashing "server too old".
        return directServerFeatures[hostID] == nil
    }

    /// Starts syncing account quota for `hostID` right after connecting and reading its features.
    func startAgentQuotaSync(hostID: String) {
        guard autoFetchAgentCatalog, !isDemoShowcase else { return }
        guard directServerFeatures[hostID]?.contains(DeckServerFeatureName.agentQuota) == true else { return }
        Task { [weak self] in
            await self?.refreshAgentQuota(hostID: hostID)
        }
    }

    /// Fetches local account quota snapshots from `hostID`'s `fugue-server` if it supports
    /// `agent_quota.v1`.
    func refreshAgentQuota(hostID: String) async {
        guard !isDemoShowcase,
              directServerFeatures[hostID]?.contains(DeckServerFeatureName.agentQuota) == true,
              let client = connectedClient(hostID: hostID),
              agentQuotaFetches.insert(hostID).inserted else { return }
        defer { agentQuotaFetches.remove(hostID) }
        guard let response = try? await client.fetchAgentQuota() else { return }
        var map = agentQuotaByHost[hostID] ?? [:]
        for (rawAgent, snap) in response.quotas {
            guard let preset = DeckAgentPreset(serverAgentID: rawAgent), preset.supportsAccountQuota else { continue }
            if let current = map[preset], current.updated_at_ms > snap.updated_at_ms {
                continue
            }
            map[preset] = snap
        }
        if agentQuotaByHost[hostID] != map {
            agentQuotaByHost[hostID] = map
        }
    }

    /// Applies an `agent.quota_changed` push event from `hostID`'s server.
    func applyAgentQuotaChange(hostID: String, change: DeckAgentQuotaChangedEvent) {
        guard let preset = DeckAgentPreset(serverAgentID: change.agent), preset.supportsAccountQuota else { return }
        var map = agentQuotaByHost[hostID] ?? [:]
        if let current = map[preset], current.updated_at_ms > change.quota.updated_at_ms {
            return
        }
        if map[preset] != change.quota {
            map[preset] = change.quota
            agentQuotaByHost[hostID] = map
        }
    }

    /// Records a passive Codex `account/rateLimits/updated` notification from Deck's direct
    /// local `DeckAppServerClient` (when running without a hosted `fugue-server` app-server).
    func recordLocalCodexRateLimitsNotification(params: [String: Any], now: Date = Date()) {
        let nowMs = Int64((now.timeIntervalSince1970 * 1000.0).rounded())
        guard let snap = DeckAgentQuotaSnapshot.parseCodexRateLimitsNotification(params: params, nowMs: nowMs) else {
            return
        }
        let hostID = DeckHostConfig.localMac.id
        var map = agentQuotaByHost[hostID] ?? [:]
        if let current = map[.codex], current.updated_at_ms > snap.updated_at_ms {
            return
        }
        if map[.codex] != snap {
            map[.codex] = snap
            agentQuotaByHost[hostID] = map
        }
    }

    /// The model hint used to route Antigravity's per-model quota buckets for `agent`.
    /// When the composer is on Antigravity Orchestrator, uses the configured planner model.
    public func quotaModelHint(for agent: DeckAgentPreset) -> String? {
        guard agent == .agy else { return nil }
        let isLocal = effectiveComposerIsLocal
        let models = catalogModels(for: .agy, isLocal: isLocal)
        if effectiveComposerAgent == .agy {
            if isEffectiveComposerAntigravityOrchestrator {
                let plannerID = effectiveAntigravityOrchestratorConfig.plannerModelID
                let plannerName = effectiveAntigravityOrchestratorPlannerModel?.displayName ?? ""
                return [plannerID, plannerName].filter { !$0.isEmpty }.joined(separator: " ")
            }
            if let catalogModel = effectiveComposerCatalogModel {
                return "\(catalogModel.model) \(catalogModel.displayName)"
            }
            if let selectedID = effectiveComposerSelectedModelID, !selectedID.isEmpty {
                return selectedID
            }
        }
        if let remembered = preferredModelByAgent[.agy], !remembered.isEmpty {
            if DeckModelCatalog.isAntigravityOrchestratorModel(remembered) {
                let plannerID = effectiveAntigravityOrchestratorConfig.plannerModelID
                let plannerName = effectiveAntigravityOrchestratorPlannerModel?.displayName ?? ""
                return [plannerID, plannerName].filter { !$0.isEmpty }.joined(separator: " ")
            }
            if let matched = models.first(where: { Self.modelEntry($0, matches: remembered, agent: .agy) }) {
                return "\(matched.model) \(matched.displayName)"
            }
            return remembered
        }
        if let def = Self.defaultModel(in: models) {
            if DeckModelCatalog.isAntigravityOrchestratorModel(def.model) {
                let plannerID = effectiveAntigravityOrchestratorConfig.plannerModelID
                let plannerName = effectiveAntigravityOrchestratorPlannerModel?.displayName ?? ""
                return [plannerID, plannerName].filter { !$0.isEmpty }.joined(separator: " ")
            }
            return "\(def.model) \(def.displayName)"
        }
        return nil
    }

    /// Whether `agent` runs on the account its quota is of. Codex on a provider of its own (a
    /// gateway) spends none of the OpenAI account's: the conversation's provider when the composer
    /// is on one, else the one the host's config names, as the models listed for it.
    public func showsAccountQuota(for agent: DeckAgentPreset, hostID: String? = nil) -> Bool {
        guard agent.supportsAccountQuota else { return false }
        return agent != .codex || codexCatalog(hostID: hostID ?? agentCatalogHostID)?.codexHasOwnProvider != true
    }

    /// Resolves the UI display state of `agent`'s account quota on `hostID` (defaults to the
    /// composer's active host) at `now`.
    public func accountQuotaDisplayState(
        for agent: DeckAgentPreset,
        hostID: String? = nil,
        modelHint: String? = nil,
        now: Date = Date()
    ) -> DeckQuotaDisplayState {
        let targetHostID = hostID ?? agentCatalogHostID
        guard showsAccountQuota(for: agent, hostID: targetHostID) else { return .unsupported }
        let snapshot = agentQuotaByHost[targetHostID]?[agent]
        let hint = modelHint ?? quotaModelHint(for: agent)
        let nowMs = Int64((now.timeIntervalSince1970 * 1000.0).rounded())
        return DeckQuotaResolver.resolve(
            agent: agent,
            snapshot: snapshot,
            serverSupportsQuota: hostSupportsAgentQuota(hostID: targetHostID),
            modelHint: hint,
            nowMs: nowMs
        )
    }
}
