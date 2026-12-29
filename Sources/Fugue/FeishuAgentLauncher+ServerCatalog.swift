import Foundation

extension AgentModelCatalog {
    static let serverCatalogTimeout: TimeInterval = 60

    /// Reads `agent`'s model catalog from this Mac's `fugue-server` (`agent.catalog`,
    /// `agent_launch.v1`) so live CLI probing stays in one place (the server). Falls back to
    /// direct local CLI probing only when no connected server supports `agent_launch.v1`; when a
    /// capable server fails or times out, returns non-live static fallback instead so callers
    /// never bypass the server to invoke the CLI binary directly.
    static func discoverPreferringServer(for agent: FeishuLauncherAgent) async -> FeishuAgentModelDiscoveryResult {
        let client = FugueServerRuntime.shared
        return await discoverPreferringServer(
            for: agent,
            serverSupportsAgentLaunch: client?.supportsAgentLaunch == true,
            fetchCatalog: { agentID, timeout in
                guard let client else { return nil }
                return await withCheckedContinuation { continuation in
                    DispatchQueue.global(qos: .userInitiated).async {
                        let raw = try? client.callRaw(
                            method: "agent.catalog",
                            params: ["agents": [agentID], "models": true],
                            timeout: timeout
                        )
                        continuation.resume(returning: raw)
                    }
                }
            },
            localFallback: { agent in
                await discoverCatalogAsync(for: agent)
            }
        )
    }

    static func discoverPreferringServer(
        for agent: FeishuLauncherAgent,
        serverSupportsAgentLaunch: Bool,
        fetchCatalog: @escaping @Sendable (_ agentID: String, _ timeout: TimeInterval) async -> Data?,
        localFallback: @escaping @Sendable (FeishuLauncherAgent) async -> FeishuAgentModelDiscoveryResult
    ) async -> FeishuAgentModelDiscoveryResult {
        guard serverSupportsAgentLaunch else {
            return await localFallback(agent)
        }
        let agentID = agent.agent.rawValue
        if let data = await fetchCatalog(agentID, serverCatalogTimeout),
           let parsed = options(fromCatalog: data, agentID: agentID) {
            return FeishuAgentModelDiscoveryResult(
                options: parsed.options,
                isLive: parsed.isLive,
                executableFingerprint: executableFingerprint(for: agent)
            )
        }
        return FeishuAgentModelDiscoveryResult(
            options: staticFallback(for: agent),
            isLive: false,
            executableFingerprint: executableFingerprint(for: agent)
        )
    }

    /// Maps one agent's `agent.catalog` JSON payload into launcher model options and its live flag.
    static func options(
        fromCatalog data: Data,
        agentID: String
    ) -> (options: [FeishuAgentModelOption], isLive: Bool)? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let agents = root["agents"] as? [[String: Any]],
              let entry = agents.first(where: { ($0["id"] as? String) == agentID }),
              let rawModels = entry["models"] as? [[String: Any]] else {
            return nil
        }
        var seen = Set<String>()
        let options: [FeishuAgentModelOption] = rawModels.compactMap { row in
            guard let id = (row["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  isSafeModelID(id),
                  seen.insert(id).inserted else {
                return nil
            }
            let rawLabel = (row["label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            var seenEfforts = Set<String>()
            let efforts = ((row["efforts"] as? [String]) ?? []).compactMap { token -> String? in
                let clean = token.trimmingCharacters(in: .whitespacesAndNewlines)
                guard isSafeEffort(clean), seenEfforts.insert(clean).inserted else { return nil }
                return clean
            }
            return FeishuAgentModelOption(
                id: id,
                label: rawLabel.isEmpty ? id : rawLabel,
                efforts: efforts,
                isDefault: (row["is_default"] as? Bool) == true,
                supportsFastMode: (row["supports_fast_mode"] as? Bool) == true
            )
        }
        return (options: options, isLive: (entry["models_live"] as? Bool) == true)
    }
}
