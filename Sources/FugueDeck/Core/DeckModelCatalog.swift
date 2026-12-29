import Foundation

public enum DeckAgentCLIRunner {
    public struct Output: Sendable {
        public let stdout: String
        public let stderr: String
        public let exitCode: Int32
        public let timedOut: Bool
    }

    public static func executableSearchPath(
        existingPath: String? = ProcessInfo.processInfo.environment["PATH"],
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> String {
        var dirs: [String] = [
            "\(homeDirectory)/.local/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "\(homeDirectory)/.bun/bin",
            "\(homeDirectory)/.grok/bin",
            "\(homeDirectory)/.claude/local",
            "\(homeDirectory)/.trae/bin",
            "\(homeDirectory)/.cargo/bin"
        ]

        // Pick up nvm node installations (GUI .app bundles do not inherit zsh nvm PATH), newest first.
        let nvmVersionsDir = "\(homeDirectory)/.nvm/versions/node"
        if let versions = try? FileManager.default.contentsOfDirectory(atPath: nvmVersionsDir) {
            for version in versions.sorted(by: { Self.compareNumericVersion($1, $0) }) {
                dirs.append("\(nvmVersionsDir)/\(version)/bin")
            }
        }

        if let existingPath, !existingPath.isEmpty {
            dirs.append(contentsOf: existingPath.split(separator: ":").map(String.init))
        }
        dirs.append(contentsOf: ["/usr/bin", "/bin", "/usr/sbin", "/sbin"])

        var seen = Set<String>()
        var result: [String] = []
        for dir in dirs where !dir.isEmpty && seen.insert(dir).inserted {
            result.append(dir)
        }
        return result.joined(separator: ":")
    }

    /// `"v9.1.0"` before `"v22.17.0"`: numeric runs compared as numbers, matching `locate.rs`.
    static func compareNumericVersion(_ a: String, _ b: String) -> Bool {
        func parts(_ s: String) -> [UInt64] {
            s.split { !$0.isASCII || !$0.isNumber }.compactMap { UInt64($0) }
        }
        let pa = parts(a)
        let pb = parts(b)
        for (x, y) in zip(pa, pb) where x != y {
            return x < y
        }
        if pa.count != pb.count {
            return pa.count < pb.count
        }
        return a < b
    }

    public static func resolveExecutable(
        _ name: String,
        searchPath: String = executableSearchPath()
    ) -> String? {
        if name.contains("/"), FileManager.default.isExecutableFile(atPath: name) {
            return name
        }
        for dir in searchPath.split(separator: ":").map(String.init) where !dir.isEmpty {
            let candidate = "\(dir)/\(name)"
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    /// The name Cursor's CLI runs as on this Mac: `cursor-agent`, else the `agent` its newer
    /// installs link, else `cursor-agent` (the server finds it the same way, `Agent::executables`).
    public static func cursorExecutable(searchPath: String = executableSearchPath()) -> String {
        DeckAgentPreset.cursor.localCommand { resolveExecutable($0, searchPath: searchPath) }
    }

    public static func run(
        executable: String,
        arguments: [String],
        stdinText: String? = nil,
        extraEnvironment: [String: String] = [:],
        timeoutSeconds: Double = 10.0
    ) async -> Output {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let searchPath = executableSearchPath()
                let resolvedPath = resolveExecutable(executable, searchPath: searchPath)

                let process = Process()
                if let resolvedPath {
                    process.executableURL = URL(fileURLWithPath: resolvedPath)
                    process.arguments = arguments
                } else {
                    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                    process.arguments = [executable] + arguments
                }

                var env = ProcessInfo.processInfo.environment
                env["PATH"] = searchPath
                env["NO_COLOR"] = "1"
                env["CLICOLOR"] = "0"
                env["TERM"] = "dumb"
                for (key, value) in extraEnvironment {
                    env[key] = value
                }
                process.environment = env

                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                let stdinPipe: Pipe? = stdinText == nil ? nil : Pipe()
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe
                process.standardInput = stdinPipe ?? FileHandle.nullDevice

                let lock = NSLock()
                var resumed = false
                var timedOut = false
                var stdoutData = Data()
                var stderrData = Data()

                let finish: () -> Void = {
                    lock.lock()
                    defer { lock.unlock() }
                    guard !resumed else { return }
                    resumed = true
                    stdoutPipe.fileHandleForReading.readabilityHandler = nil
                    stderrPipe.fileHandleForReading.readabilityHandler = nil
                    stdoutData.append(stdoutPipe.fileHandleForReading.readDataToEndOfFile())
                    stderrData.append(stderrPipe.fileHandleForReading.readDataToEndOfFile())
                    let out = String(data: stdoutData, encoding: .utf8) ?? ""
                    let err = String(data: stderrData, encoding: .utf8) ?? ""
                    continuation.resume(
                        returning: Output(
                            stdout: out,
                            stderr: err,
                            exitCode: process.isRunning ? -1 : process.terminationStatus,
                            timedOut: timedOut
                        )
                    )
                }

                stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
                    let chunk = handle.availableData
                    if !chunk.isEmpty {
                        lock.lock()
                        stdoutData.append(chunk)
                        lock.unlock()
                    }
                }
                stderrPipe.fileHandleForReading.readabilityHandler = { handle in
                    let chunk = handle.availableData
                    if !chunk.isEmpty {
                        lock.lock()
                        stderrData.append(chunk)
                        lock.unlock()
                    }
                }

                let timeoutWork = DispatchWorkItem {
                    lock.lock()
                    let alreadyDone = resumed
                    if !alreadyDone {
                        timedOut = true
                    }
                    lock.unlock()
                    if !alreadyDone {
                        if process.isRunning {
                            process.terminate()
                        }
                        DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) {
                            finish()
                        }
                    }
                }

                process.terminationHandler = { _ in
                    timeoutWork.cancel()
                    finish()
                }

                do {
                    try process.run()
                    if let stdinPipe, let stdinText, let data = stdinText.data(using: .utf8) {
                        try? stdinPipe.fileHandleForWriting.write(contentsOf: data)
                        try? stdinPipe.fileHandleForWriting.close()
                    } else if let stdinPipe {
                        try? stdinPipe.fileHandleForWriting.close()
                    }
                    DispatchQueue.global().asyncAfter(deadline: .now() + timeoutSeconds, execute: timeoutWork)
                } catch {
                    timeoutWork.cancel()
                    try? stdinPipe?.fileHandleForWriting.close()
                    lock.lock()
                    let shouldResume = !resumed
                    resumed = true
                    lock.unlock()
                    if shouldResume {
                        continuation.resume(
                            returning: Output(
                                stdout: "",
                                stderr: error.localizedDescription,
                                exitCode: -1,
                                timedOut: false
                            )
                        )
                    }
                }
            }
        }
    }
}

public enum DeckModelCatalog {
    private static let effortOrder: [String] = [
        "none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"
    ]

    public static func sortEfforts(_ efforts: [DeckReasoningEffortOption]) -> [DeckReasoningEffortOption] {
        var seen = Set<String>()
        let unique = efforts.filter { opt in
            let key = opt.effort.lowercased()
            return !key.isEmpty && seen.insert(key).inserted
        }
        return unique.sorted { lhs, rhs in
            let li = effortOrder.firstIndex(of: lhs.effort.lowercased()) ?? Int.max
            let ri = effortOrder.firstIndex(of: rhs.effort.lowercased()) ?? Int.max
            if li != ri { return li < ri }
            return lhs.effort < rhs.effort
        }
    }

    public static func isAntigravityOrchestratorModel(_ modelID: String?) -> Bool {
        guard let raw = modelID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return false
        }
        return raw.lowercased().contains("orchestrator")
    }

    public static func antigravityAcceptsEffortFlag(forModel modelID: String?) -> Bool {
        guard let raw = modelID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return true
        }
        let lower = raw.lowercased()
        if lower.contains("orchestrator") {
            return false
        }
        for suffix in ["-low", "-medium", "-high", "-xhigh", "-max"] {
            if lower.hasSuffix(suffix) {
                return false
            }
        }
        return true
    }

    public static func antigravityEffortDisplayTag(_ effort: String) -> String {
        switch effort.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "low": return "Low"
        case "medium", "med": return "Medium"
        case "high": return "High"
        case "xhigh", "extra", "extra high": return "XHigh"
        case "max": return "Max"
        default: return effort.trimmingCharacters(in: .whitespacesAndNewlines).capitalized
        }
    }

    /// Official Antigravity Orchestrator Planner candidates (`v1.5.14+`), filtered to models present in `catalog`.
    public static func antigravityOrchestratorPlannerModels(from catalog: [DeckAppServerModel]) -> [DeckAppServerModel] {
        let nonOrch = catalog.filter { !isAntigravityOrchestratorModel($0.model) }
        guard !nonOrch.isEmpty else { return [] }
        let preferredOrder = ["gemini-4-neon", "gemini-4-carbon", "claude-opus-5-5"]
        var result: [DeckAppServerModel] = []
        var seen = Set<String>()

        for id in preferredOrder {
            if let match = nonOrch.first(where: { $0.model.lowercased() == id }),
               seen.insert(match.model.lowercased()).inserted {
                result.append(match)
            }
        }
        for model in nonOrch {
            let low = model.model.lowercased()
            if (low.contains("argon") || low.contains("opus") || low.contains("pro"))
                && !model.supportedEfforts.isEmpty
                && seen.insert(low).inserted {
                result.append(model)
            }
        }
        if result.isEmpty {
            let adjustable = nonOrch.filter { !$0.supportedEfforts.isEmpty }
            return adjustable.isEmpty ? nonOrch : adjustable
        }
        return result
    }

    /// Official Antigravity Orchestrator Executor candidates (`v1.5.14+`), filtered to models present in `catalog`.
    public static func antigravityOrchestratorExecutorModels(from catalog: [DeckAppServerModel]) -> [DeckAppServerModel] {
        let nonOrch = catalog.filter { !isAntigravityOrchestratorModel($0.model) }
        guard !nonOrch.isEmpty else { return [] }
        let preferredOrder = ["gemini-4-hydrogen", "gemini-4-neon", "claude-sonnet-5-5"]
        var result: [DeckAppServerModel] = []
        var seen = Set<String>()

        for id in preferredOrder {
            if let match = nonOrch.first(where: { $0.model.lowercased() == id }),
               seen.insert(match.model.lowercased()).inserted {
                result.append(match)
            }
        }
        for model in nonOrch {
            let low = model.model.lowercased()
            if (low.contains("flash") || low.contains("sonnet"))
                && !model.supportedEfforts.isEmpty
                && seen.insert(low).inserted {
                result.append(model)
            }
        }
        if result.isEmpty {
            let adjustable = nonOrch.filter { !$0.supportedEfforts.isEmpty }
            return adjustable.isEmpty ? nonOrch : adjustable
        }
        return result
    }

    /// Default effort for an Orchestrator role per `agy v1.5.15`: `"high"` if offered, else highest available.
    public static func antigravityOrchestratorDefaultEffort(for model: DeckAppServerModel?) -> String {
        guard let model, !model.supportedEfforts.isEmpty else { return "high" }
        if model.supportedEfforts.contains(where: { $0.effort.lowercased() == "high" }) {
            return "high"
        }
        return model.supportedEfforts.last?.effort ?? "high"
    }

    /// Parses either a display label (`"Gemini 4 Neon (XHigh)"`) or model variant ID (`"gemini-4-neon-xhigh"`)
    /// into its base model ID and effort tier.
    public static func parseAntigravityRoleSelection(
        _ rawValue: String,
        catalog: [DeckAppServerModel]
    ) -> (modelID: String, effort: String?)? {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let labelTiers: [(tag: String, effort: String)] = [
            ("(low)", "low"),
            ("(medium)", "medium"),
            ("(high)", "high"),
            ("(xhigh)", "xhigh"),
            ("(extra high)", "xhigh"),
            ("(extra)", "xhigh"),
            ("(max)", "max")
        ]
        let idTiers: [(suffix: String, effort: String)] = [
            ("-low", "low"),
            ("-medium", "medium"),
            ("-high", "high"),
            ("-xhigh", "xhigh"),
            ("-max", "max")
        ]

        var baseText = trimmed
        var parsedEffort: String?
        let lower = trimmed.lowercased()

        for pair in labelTiers where lower.hasSuffix(pair.tag) {
            parsedEffort = pair.effort
            baseText = String(trimmed.dropLast(pair.tag.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            break
        }
        if parsedEffort == nil {
            for pair in idTiers where lower.hasSuffix(pair.suffix) {
                parsedEffort = pair.effort
                baseText = String(trimmed.dropLast(pair.suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                break
            }
        }

        let baseLower = baseText.lowercased()
        let nonOrch = catalog.filter { !isAntigravityOrchestratorModel($0.model) }
        if let matched = nonOrch.first(where: {
            $0.model.lowercased() == baseLower
                || $0.id.lowercased() == baseLower
                || $0.displayName.lowercased() == baseLower
        }) {
            return (matched.model, parsedEffort)
        }
        if nonOrch.isEmpty {
            let slug = baseText.lowercased()
                .replacingOccurrences(of: ".", with: "-")
                .replacingOccurrences(of: " ", with: "-")
            return (slug.isEmpty ? trimmed : slug, parsedEffort)
        }
        return nil
    }

    public static func reconcileAntigravityOrchestratorConfig(
        _ config: DeckAntigravityOrchestratorConfig?,
        catalog: [DeckAppServerModel]
    ) -> DeckAntigravityOrchestratorConfig {
        let planners = antigravityOrchestratorPlannerModels(from: catalog)
        let executors = antigravityOrchestratorExecutorModels(from: catalog)

        let rawPlannerID = config?.plannerModelID.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let plannerModel = planners.first(where: { $0.model.caseInsensitiveCompare(rawPlannerID) == .orderedSame })
            ?? planners.first(where: { $0.model.lowercased() == "gemini-4-neon" })
            ?? planners.first
        let resolvedPlannerID = plannerModel?.model ?? (rawPlannerID.isEmpty ? "gemini-4-neon" : rawPlannerID)

        let rawPlannerEffort = config?.plannerEffort.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let resolvedPlannerEffort: String = {
            if let plannerModel, !plannerModel.supportedEfforts.isEmpty {
                if let matched = plannerModel.supportedEfforts.first(where: { $0.effort.lowercased() == rawPlannerEffort }) {
                    return matched.effort
                }
                return antigravityOrchestratorDefaultEffort(for: plannerModel)
            }
            return rawPlannerEffort.isEmpty ? "high" : rawPlannerEffort
        }()

        let rawExecutorID = config?.executorModelID.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let executorModel = executors.first(where: { $0.model.caseInsensitiveCompare(rawExecutorID) == .orderedSame })
            ?? executors.first(where: { $0.model.lowercased() == "gemini-4-hydrogen" })
            ?? executors.first
        let resolvedExecutorID = executorModel?.model ?? (rawExecutorID.isEmpty ? "gemini-4-hydrogen" : rawExecutorID)

        let rawExecutorEffort = config?.executorEffort.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let resolvedExecutorEffort: String = {
            if let executorModel, !executorModel.supportedEfforts.isEmpty {
                if let matched = executorModel.supportedEfforts.first(where: { $0.effort.lowercased() == rawExecutorEffort }) {
                    return matched.effort
                }
                return antigravityOrchestratorDefaultEffort(for: executorModel)
            }
            return rawExecutorEffort.isEmpty ? "high" : rawExecutorEffort
        }()

        return DeckAntigravityOrchestratorConfig(
            plannerModelID: resolvedPlannerID,
            plannerEffort: resolvedPlannerEffort,
            executorModelID: resolvedExecutorID,
            executorEffort: resolvedExecutorEffort
        )
    }

    public static func loadAntigravityOrchestratorSettings(
        fromSettingsPath path: String? = nil,
        catalog: [DeckAppServerModel] = []
    ) -> DeckAntigravityOrchestratorConfig {
        let settingsPath = path
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".gemini/antigravity-cli/settings.json").path

        var parsed = DeckAntigravityOrchestratorConfig()
        if let data = try? Data(contentsOf: URL(fileURLWithPath: settingsPath)),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let orch = root["orchestrator"] as? [String: Any] {
            if let rawPlanner = orch["planner"] as? String,
               let resolved = parseAntigravityRoleSelection(rawPlanner, catalog: catalog) {
                parsed.plannerModelID = resolved.modelID
                if let eff = resolved.effort { parsed.plannerEffort = eff }
            }
            if let rawExecutor = orch["executor"] as? String,
               let resolved = parseAntigravityRoleSelection(rawExecutor, catalog: catalog) {
                parsed.executorModelID = resolved.modelID
                if let eff = resolved.effort { parsed.executorEffort = eff }
            }
        }
        return reconcileAntigravityOrchestratorConfig(parsed, catalog: catalog)
    }

    public static func antigravityVariantDisplayLabel(
        modelID: String,
        effort: String?,
        catalog: [DeckAppServerModel] = []
    ) -> String {
        let trimmedID = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        let matched = catalog.first(where: { $0.model.caseInsensitiveCompare(trimmedID) == .orderedSame })
        let baseLabel: String = {
            if let matched, !matched.displayName.isEmpty {
                return matched.displayName
            }
            return formatModelDisplayName(trimmedID)
        }()
        let trimmedEffort = effort?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmedEffort.isEmpty else { return baseLabel }
        return "\(baseLabel) (\(antigravityEffortDisplayTag(trimmedEffort)))"
    }

    public static func antigravityShortModelTag(
        modelID: String,
        catalog: [DeckAppServerModel] = []
    ) -> String {
        let trimmedID = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        let full = catalog.first(where: { $0.model.caseInsensitiveCompare(trimmedID) == .orderedSame })?.displayName
            ?? formatModelDisplayName(trimmedID)
        for prefix in ["Gemini 4 ", "Gemini 3.8 ", "Gemini 3.7 ", "Gemini 3.6 ", "Gemini 3.1 ", "Claude "] {
            if full.hasPrefix(prefix) {
                let tail = String(full.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !tail.isEmpty { return tail }
            }
        }
        return full
    }

    public static func antigravityOrchestratorBackingModelID(
        plannerModelID: String,
        requestedModelID: String,
        catalog: [DeckAppServerModel] = []
    ) -> String {
        let plannerLower = plannerModelID.lowercased()
        let reqTrimmed = requestedModelID.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackOrch = isAntigravityOrchestratorModel(reqTrimmed)
            ? reqTrimmed
            : (catalog.first(where: { isAntigravityOrchestratorModel($0.model) })?.model ?? "gemini-pro-orchestrator-neon")

        // When only Enterprise `gemini-pro-orchestrator` is discovered, keep it.
        if fallbackOrch == "gemini-pro-orchestrator"
            && !catalog.contains(where: { $0.model.lowercased() == "gemini-pro-orchestrator-neon" })
            && !plannerLower.contains("argon") {
            return "gemini-pro-orchestrator"
        }
        if plannerLower.contains("carbon") {
            return "gemini-pro-orchestrator"
        }
        if plannerLower.contains("argon") {
            return "gemini-pro-orchestrator-argon"
        }
        if plannerLower.contains("neon") {
            return "gemini-pro-orchestrator-neon"
        }
        return fallbackOrch
    }

    public static func antigravityOrchestratorSettingsJSON(
        config: DeckAntigravityOrchestratorConfig,
        catalog: [DeckAppServerModel] = []
    ) -> String? {
        let plannerLabel = antigravityVariantDisplayLabel(
            modelID: config.plannerModelID,
            effort: config.plannerEffort,
            catalog: catalog
        )
        let executorLabel = antigravityVariantDisplayLabel(
            modelID: config.executorModelID,
            effort: config.executorEffort,
            catalog: catalog
        )
        let payload: [String: Any] = [
            "orchestrator": [
                "planner": plannerLabel,
                "executor": executorLabel
            ]
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else {
            return nil
        }
        return json
    }

    public static func shellQuoted(_ arg: String) -> String {
        if !arg.isEmpty && arg.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_./:@=".contains($0)) }) {
            return arg
        }
        return "'" + arg.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    public static func cliLaunchArguments(
        agent: DeckAgentPreset,
        modelID: String?,
        effort: String?,
        antigravityOrchestrator: DeckAntigravityOrchestratorConfig? = nil,
        antigravityCatalog: [DeckAppServerModel] = [],
        serviceTier: String? = nil
    ) -> [String] {
        var parts = agent.command ?? [agent.defaultLabel]
        // The same options a server's `agent.launch` gets (`launchSettings`), as flags.
        let settings = launchSettings(
            agent: agent, modelID: modelID, effort: effort,
            antigravityOrchestrator: antigravityOrchestrator, antigravityCatalog: antigravityCatalog
        )
        switch agent {
        case .claude, .agy:
            if let model = settings.model { parts += ["--model", model] }
            if let effort = settings.effort { parts += ["--effort", effort] }
            if let agySettings = settings.agySettings { parts += ["--settings", agySettings] }
        case .codex:
            // No update screen in a tab Deck starts (as in its app-server tabs): it would sit in
            // front of the conversation until answered in the terminal.
            parts += ["-c", "check_for_update_on_startup=false"]
            if let model = settings.model { parts += ["--model", model] }
            if let effort = settings.effort { parts += ["-c", "model_reasoning_effort=\"\(effort)\""] }
            if let serviceTier, !serviceTier.isEmpty, serviceTier != DeckServiceTier.standardID {
                parts += ["-c", "service_tier=\"\(serviceTier)\""]
            }
        case .trae:
            parts += ["-c", "check_for_update_on_startup=false"]
            if let model = settings.model { parts += ["-m", model] }
        case .cursor:
            if let model = settings.model { parts += ["--model", model] }
        }
        return parts
    }

    public static func cliLaunchCommand(
        agent: DeckAgentPreset,
        modelID: String?,
        effort: String?,
        antigravityOrchestrator: DeckAntigravityOrchestratorConfig? = nil,
        antigravityCatalog: [DeckAppServerModel] = []
    ) -> String {
        cliLaunchArguments(
            agent: agent,
            modelID: modelID,
            effort: effort,
            antigravityOrchestrator: antigravityOrchestrator,
            antigravityCatalog: antigravityCatalog
        )
            .map(shellQuoted)
            .joined(separator: " ")
    }

    // MARK: - Live Discovery

    public static func discover(agent: DeckAgentPreset) async -> [DeckAppServerModel] {
        switch agent {
        case .claude:
            let settingsJSON = #"{"disableAllHooks":true}"#
            let stdinPayload = #"{"type":"control_request","request_id":"req_models_1","request":{"subtype":"list_models"}}"# + "\n"
            let out = await DeckAgentCLIRunner.run(
                executable: "claude",
                arguments: [
                    "--print",
                    "--verbose",
                    "--input-format", "stream-json",
                    "--output-format", "stream-json",
                    "--strict-mcp-config",
                    "--no-session-persistence",
                    "--settings", settingsJSON
                ],
                stdinText: stdinPayload,
                timeoutSeconds: 12.0
            )
            let parsed = parseClaudeListModels(output: out.stdout)
            return parsed.isEmpty ? claudeStaticCatalog() : parsed

        case .codex:
            let out = await DeckAgentCLIRunner.run(
                executable: "codex",
                arguments: ["debug", "models", "--bundled"],
                timeoutSeconds: 8.0
            )
            if let data = out.stdout.data(using: .utf8) {
                let parsed = parseCodexBundledModels(data: data)
                if !parsed.isEmpty { return parsed }
            }
            return codexFallback()

        case .trae:
            let out = await DeckAgentCLIRunner.run(
                executable: "traex",
                arguments: ["models", "--json"],
                timeoutSeconds: 8.0
            )
            if let data = out.stdout.data(using: .utf8) {
                let parsed = parseTraexModels(data: data)
                if !parsed.isEmpty { return parsed }
            }
            return []

        case .agy:
            let out = await DeckAgentCLIRunner.run(
                executable: "agy",
                arguments: ["models"],
                timeoutSeconds: 10.0
            )
            let parsed = parseAntigravityModels(output: out.stdout)
            return parsed

        case .cursor:
            // As the server asks it (`agent_launch/models.rs`): `models`, else the older flag.
            for arguments in [["models"], ["--list-models"]] {
                let out = await DeckAgentCLIRunner.run(executable: DeckAgentCLIRunner.cursorExecutable(), arguments: arguments, timeoutSeconds: 15.0)
                let parsed = parseCursorModels(output: out.stdout)
                if !parsed.isEmpty { return parsed }
            }
            return cursorFallback()
        }
    }

    // MARK: - Parsers

    public static func parseClaudeListModels(output: String) -> [DeckAppServerModel] {
        var rawModels: [[String: Any]] = []
        for rawLine in output.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.first == "{", let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                continue
            }
            if let type = obj["type"] as? String, type == "control_response",
               let outerResp = obj["response"] as? [String: Any] {
                if let innerResp = outerResp["response"] as? [String: Any],
                   let models = innerResp["models"] as? [[String: Any]] {
                    rawModels = models
                    break
                }
                if let models = outerResp["models"] as? [[String: Any]] {
                    rawModels = models
                    break
                }
            }
            if let models = obj["models"] as? [[String: Any]] {
                rawModels = models
                break
            }
        }

        var result: [DeckAppServerModel] = []
        var seen = Set<String>()
        for entry in rawModels {
            guard let rawValue = (entry["value"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawValue.isEmpty else {
                continue
            }
            let modelID = rawValue == "default" ? "" : rawValue
            guard seen.insert(rawValue).inserted else { continue }

            let rawDisplay = (entry["displayName"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let displayName: String = {
                if rawValue == "default" {
                    if let rawDisplay, !rawDisplay.isEmpty,
                       !rawDisplay.localizedCaseInsensitiveContains("default") {
                        return "Default (\(rawDisplay))"
                    }
                    // "Opus 5.5 · Best for everyday, complex tasks": the model Default stands for.
                    if let described = (entry["description"] as? String)?
                        .components(separatedBy: " · ").first?.trimmingCharacters(in: .whitespaces),
                       !described.isEmpty, described.count <= 24, described.contains(where: \.isNumber) {
                        return "Default (\(described))"
                    }
                    return "Default (Recommended)"
                }
                if let rawDisplay, !rawDisplay.isEmpty {
                    return rawDisplay
                }
                return rawValue
            }()

            let description = (entry["description"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let supportsEffort = (entry["supportsEffort"] as? Bool) ?? false
            let effortStrings = (entry["supportedEffortLevels"] as? [String]) ?? []
            var efforts = sortEfforts(effortStrings.map { DeckReasoningEffortOption(effort: $0) })
            if efforts.isEmpty && supportsEffort {
                efforts = [
                    DeckReasoningEffortOption(effort: "low"),
                    DeckReasoningEffortOption(effort: "medium"),
                    DeckReasoningEffortOption(effort: "high")
                ]
            }
            let defaultEffort: String? = efforts.isEmpty
                ? nil
                : (efforts.contains(where: { $0.effort == "high" }) ? "high" : efforts.last?.effort)

            result.append(
                DeckAppServerModel(
                    id: rawValue,
                    model: modelID,
                    displayName: displayName,
                    description: description,
                    supportedEfforts: efforts,
                    defaultEffort: defaultEffort,
                    hidden: false,
                    isDefault: rawValue == "default"
                )
            )
        }
        return result
    }

    /// "claude-opus-5-5" (or "claude-opus-5-5[1m]", "claude-haiku-4-5-20251001") as Claude
    /// Code names it: "Opus 5.5".
    public static func claudeDisplayName(forModelID id: String) -> String? {
        var parts = id.lowercased().components(separatedBy: "[").first?.split(separator: "-").map(String.init) ?? []
        guard parts.first == "claude", parts.count >= 3 else { return nil }
        parts.removeFirst()
        let family = parts.removeFirst()
        let version = parts.filter { $0.count <= 2 && Int($0) != nil }
        guard !version.isEmpty else { return nil }
        return family.prefix(1).uppercased() + family.dropFirst() + " " + version.joined(separator: ".")
    }

    /// The catalog entry for a model a Claude conversation logged: the one named the same
    /// ("opus" is "Opus 5.5"), never Default, which only stands for it.
    public static func claudeCatalogEntry(forLoggedModel id: String, in catalog: [DeckAppServerModel]) -> DeckAppServerModel? {
        let base = id.components(separatedBy: "[").first ?? id
        if let exact = catalog.first(where: { $0.model == id || $0.id == id || $0.model == base || $0.id == base }) {
            return exact
        }
        guard let name = claudeDisplayName(forModelID: id) else { return nil }
        return catalog.first { !$0.isDefault && $0.id != "default" && $0.displayName.caseInsensitiveCompare(name) == .orderedSame }
    }

    public static func claudeStaticCatalog() -> [DeckAppServerModel] {
        let standardEfforts = [
            DeckReasoningEffortOption(effort: "low"),
            DeckReasoningEffortOption(effort: "medium"),
            DeckReasoningEffortOption(effort: "high"),
            DeckReasoningEffortOption(effort: "xhigh"),
            DeckReasoningEffortOption(effort: "max")
        ]
        return [
            DeckAppServerModel(
                id: "default",
                model: "",
                displayName: "Default",
                description: "使用当前 Claude CLI 账号默认模型",
                supportedEfforts: standardEfforts,
                defaultEffort: "high",
                isDefault: true
            ),
            DeckAppServerModel(
                id: "opus",
                model: "opus",
                displayName: "Claude Opus",
                description: "最深度的推理与复杂重构",
                supportedEfforts: standardEfforts,
                defaultEffort: "high"
            ),
            DeckAppServerModel(
                id: "sonnet",
                model: "sonnet",
                displayName: "Claude Sonnet",
                description: "日常工程开发与代码审查平衡首选",
                supportedEfforts: standardEfforts,
                defaultEffort: "high"
            ),
            DeckAppServerModel(
                id: "haiku",
                model: "haiku",
                displayName: "Claude Haiku",
                description: "轻量高速问答与小修小改",
                supportedEfforts: [],
                defaultEffort: nil
            )
        ]
    }

    public static func parseCodexBundledModels(data: Data) -> [DeckAppServerModel] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let models = root["models"] as? [[String: Any]] else {
            return []
        }

        var result: [DeckAppServerModel] = []
        var seen = Set<String>()
        for (index, item) in models.enumerated() {
            let visibility = (item["visibility"] as? String)?.lowercased() ?? "list"
            if visibility == "hide" { continue }

            let slug = ((item["slug"] as? String) ?? (item["model"] as? String) ?? (item["id"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !slug.isEmpty, seen.insert(slug).inserted else { continue }

            let displayName = ((item["display_name"] as? String) ?? (item["displayName"] as? String) ?? slug)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let description = (item["description"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let defaultEffort = (item["default_reasoning_level"] as? String)
                ?? (item["defaultReasoningEffort"] as? String)
            let contextWindow = (item["context_window"] as? Int)
                ?? (item["contextWindow"] as? Int)

            let effortArray = (item["supported_reasoning_levels"] as? [[String: Any]]) ?? []
            let efforts = sortEfforts(
                effortArray.compactMap { e in
                    guard let eff = e["effort"] as? String, !eff.isEmpty else { return nil }
                    let desc = (e["description"] as? String) ?? ""
                    return DeckReasoningEffortOption(effort: eff, description: desc)
                }
            )

            result.append(
                DeckAppServerModel(
                    id: slug,
                    model: slug,
                    displayName: displayName,
                    description: description,
                    supportedEfforts: efforts,
                    defaultEffort: defaultEffort,
                    contextWindow: contextWindow,
                    hidden: false,
                    isDefault: index == 0,
                    serviceTiers: DeckServiceTier.parse(
                        tiers: item["service_tiers"] ?? item["serviceTiers"],
                        additional: item["additional_speed_tiers"] ?? item["additionalSpeedTiers"]
                    ),
                    defaultServiceTier: ((item["default_service_tier"] ?? item["defaultServiceTier"]) as? String)
                        .flatMap { $0.isEmpty ? nil : $0 }
                )
            )
        }
        return result
    }

    public static func codexFallback() -> [DeckAppServerModel] {
        let efforts = [
            DeckReasoningEffortOption(effort: "low", description: "Fast responses with lighter reasoning"),
            DeckReasoningEffortOption(effort: "medium", description: "Balances speed and reasoning depth"),
            DeckReasoningEffortOption(effort: "high", description: "Greater reasoning depth for complex problems"),
            DeckReasoningEffortOption(effort: "xhigh", description: "Extra high reasoning depth")
        ]
        return [
            DeckAppServerModel(
                id: "gpt-6-astra",
                model: "gpt-6-astra",
                displayName: "GPT-6-Astra",
                description: "Frontier intelligence for the most demanding work.",
                supportedEfforts: efforts,
                defaultEffort: "high",
                isDefault: true
            ),
            DeckAppServerModel(
                id: "gpt-5.4",
                model: "gpt-5.4",
                displayName: "GPT-5.4",
                description: "Balanced frontier coding model.",
                supportedEfforts: efforts,
                defaultEffort: "medium"
            ),
            DeckAppServerModel(
                id: "gpt-5.4-mini",
                model: "gpt-5.4-mini",
                displayName: "GPT-5.4 Mini",
                description: "Fast reasoning for focused subtasks.",
                supportedEfforts: efforts,
                defaultEffort: "medium"
            )
        ]
    }

    public static func parseTraexModels(data: Data) -> [DeckAppServerModel] {
        let rawList: [[String: Any]]
        if let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            rawList = arr
        } else if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let arr = (obj["models"] as? [[String: Any]]) ?? (obj["data"] as? [[String: Any]]) {
            rawList = arr
        } else {
            return []
        }

        var result: [DeckAppServerModel] = []
        var seen = Set<String>()
        for (index, item) in rawList.enumerated() {
            let name = (item["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let configName = (item["config_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let realName = (item["real_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let modelID = !name.isEmpty ? name : configName
            guard !modelID.isEmpty, seen.insert(modelID).inserted else { continue }

            let displayName = !realName.isEmpty ? realName : modelID
            let description = (item["description"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let contextWindow = item["context_window"] as? Int

            let metaTrae = (item["_meta"] as? [String: Any])?["trae"] as? [String: Any]
            let resolvedContext = contextWindow ?? (metaTrae?["contextWindow"] as? Int)

            let effortsArray = (item["supported_reasoning_levels"] as? [[String: Any]]) ?? []
            let efforts = sortEfforts(
                effortsArray.compactMap { e in
                    guard let eff = e["effort"] as? String, !eff.isEmpty else { return nil }
                    return DeckReasoningEffortOption(effort: eff, description: (e["description"] as? String) ?? "")
                }
            )
            let defaultEffort = (item["default_reasoning_level"] as? String)
                ?? (efforts.isEmpty ? nil : efforts.first?.effort)

            result.append(
                DeckAppServerModel(
                    id: modelID,
                    model: modelID,
                    displayName: displayName,
                    description: description,
                    supportedEfforts: efforts,
                    defaultEffort: defaultEffort,
                    contextWindow: resolvedContext,
                    hidden: false,
                    isDefault: index == 0
                )
            )
        }
        return result
    }

    public static func parseAntigravityModels(output: String) -> [DeckAppServerModel] {
        struct Entry {
            let id: String
            let label: String
            let hasExplicitLabel: Bool
        }

        let clean = stripInvisibleAndANSI(output)
        var rawEntries: [Entry] = []
        for rawLine in clean.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            let lower = line.lowercased()
            if lower.hasPrefix("fetching ") || lower.hasPrefix("available ") { continue }

            let parts = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard !parts.isEmpty else { continue }
            let id = String(parts[0]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard isSafeIdentifier(id) else { continue }
            let hasExplicitLabel = parts.count > 1
            let label = hasExplicitLabel
                ? String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
                : id
            rawEntries.append(Entry(id: id, label: label, hasExplicitLabel: hasExplicitLabel))
        }

        let tierPairs: [(suffix: String, effort: String, labelTags: [String])] = [
            ("-low", "low", ["(Low)"]),
            ("-medium", "medium", ["(Medium)"]),
            ("-high", "high", ["(High)"]),
            ("-xhigh", "xhigh", ["(XHigh)", "(Extra High)"]),
            ("-max", "max", ["(Max)"])
        ]

        struct Bucket {
            var baseID: String
            var displayName: String
            var efforts: [DeckReasoningEffortOption] = []
            var standalone: Bool
            var isOrchestrator: Bool = false
        }

        let orchestratorBucketKey = "__antigravity_orchestrator__"
        var orderedKeys: [String] = []
        var buckets: [String: Bucket] = [:]

        for entry in rawEntries {
            if isAntigravityOrchestratorModel(entry.id) {
                // Mirrors `agy v1.5.10+` & `v1.5.14+`: collapse all `Orchestrator (...)` rows
                // into a single unified `Orchestrator` row with Planner + Executor configuration.
                if var existing = buckets[orchestratorBucketKey] {
                    if entry.id.lowercased() == "gemini-pro-orchestrator-neon" {
                        existing.baseID = entry.id
                    } else if existing.baseID.lowercased() != "gemini-pro-orchestrator-neon"
                                && entry.id.lowercased() == "gemini-pro-orchestrator" {
                        existing.baseID = entry.id
                    }
                    buckets[orchestratorBucketKey] = existing
                } else {
                    orderedKeys.append(orchestratorBucketKey)
                    buckets[orchestratorBucketKey] = Bucket(
                        baseID: entry.id,
                        displayName: "Orchestrator",
                        efforts: [],
                        standalone: true,
                        isOrchestrator: true
                    )
                }
                continue
            }

            var matchedBase: String?
            var matchedEffort: String?
            var strippedLabel = entry.label

            for pair in tierPairs where entry.id.lowercased().hasSuffix(pair.suffix) {
                let candidateBase = String(entry.id.dropLast(pair.suffix.count))
                guard !candidateBase.isEmpty else { continue }
                let labelLower = entry.label.lowercased()
                let hasMatchingLabelTag = pair.labelTags.contains { tag in
                    labelLower.hasSuffix(tag.lowercased())
                }
                if (!entry.hasExplicitLabel || hasMatchingLabelTag)
                    && antigravityAcceptsEffortFlag(forModel: candidateBase) {
                    matchedBase = candidateBase
                    matchedEffort = pair.effort
                    for tag in pair.labelTags where labelLower.hasSuffix(tag.lowercased()) {
                        strippedLabel = String(entry.label.dropLast(tag.count))
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        break
                    }
                    break
                }
            }

            if let base = matchedBase, let effort = matchedEffort, antigravityAcceptsEffortFlag(forModel: base) {
                if buckets[base] == nil {
                    orderedKeys.append(base)
                    buckets[base] = Bucket(
                        baseID: base,
                        displayName: strippedLabel.isEmpty ? base : strippedLabel,
                        efforts: [],
                        standalone: false
                    )
                }
                buckets[base]?.efforts.append(DeckReasoningEffortOption(effort: effort))
            } else {
                if buckets[entry.id] == nil {
                    orderedKeys.append(entry.id)
                    buckets[entry.id] = Bucket(
                        baseID: entry.id,
                        displayName: entry.label,
                        efforts: [],
                        standalone: true
                    )
                }
            }
        }

        return orderedKeys.enumerated().compactMap { index, key in
            guard let bucket = buckets[key] else { return nil }
            let sorted = sortEfforts(bucket.efforts)
            let defaultEff: String? = {
                guard !sorted.isEmpty else { return nil }
                if sorted.contains(where: { $0.effort == "high" }) { return "high" }
                if sorted.contains(where: { $0.effort == "medium" }) { return "medium" }
                return sorted.last?.effort
            }()
            let desc: String = {
                if bucket.isOrchestrator {
                    return "双阶段协作：自定义 Planner 与 Executor 模型及思考强度"
                }
                return bucket.standalone ? "Dedicated mode" : "Antigravity CLI model"
            }()
            return DeckAppServerModel(
                id: bucket.baseID,
                model: bucket.baseID,
                displayName: bucket.displayName,
                description: desc,
                supportedEfforts: sorted,
                defaultEffort: defaultEff,
                hidden: false,
                isDefault: index == 0
            )
        }
    }

    /// `claude-opus-5-5` → "Claude Opus 5.5": a model id as a name, for a catalog that gives none.
    private static func formatModelDisplayName(_ id: String) -> String {
        let parts = id.split(separator: "-").map(String.init)
        var out: [String] = []
        var idx = 0
        while idx < parts.count {
            let cur = parts[idx]
            let lower = cur.lowercased()
            // Join integer version pairs like `claude-opus-5-5` -> `Claude Opus 5.5`
            if idx + 1 < parts.count,
               cur.allSatisfy(\.isNumber),
               parts[idx + 1].allSatisfy(\.isNumber) {
                out.append("\(cur).\(parts[idx + 1])")
                idx += 2
                continue
            }
            if lower == "gpt" { out.append("GPT") }
            else if lower == "glm" { out.append("GLM") }
            else if lower == "ai" { out.append("AI") }
            else if cur.first?.isNumber == true { out.append(cur) }
            else { out.append(cur.prefix(1).uppercased() + cur.dropFirst()) }
            idx += 1
        }
        return out.isEmpty ? id : out.joined(separator: " ")
    }

    public static func parseCursorModels(output: String) -> [DeckAppServerModel] {
        let clean = stripInvisibleAndANSI(output)
        var result: [DeckAppServerModel] = []
        var seen = Set<String>()

        for rawLine in clean.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            let lower = line.lowercased()
            if lower == "available models" || lower.hasPrefix("tip:") || lower.hasPrefix("loading") {
                continue
            }

            guard let dashRange = line.range(of: " - ") else { continue }
            let rawID = String(line[..<dashRange.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard isSafeIdentifier(rawID), seen.insert(rawID).inserted else { continue }

            var rawDisplay = String(line[dashRange.upperBound...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let isDefaultLine = rawID == "auto" || rawDisplay.localizedCaseInsensitiveContains("(default)")
            rawDisplay = rawDisplay
                .replacingOccurrences(of: "(default)", with: "", options: .caseInsensitive)
                .replacingOccurrences(of: "(current)", with: "", options: .caseInsensitive)
            // Normalize double spaces like "Grok 4.7  Low Fast"
            while rawDisplay.contains("  ") {
                rawDisplay = rawDisplay.replacingOccurrences(of: "  ", with: " ")
            }
            rawDisplay = rawDisplay.trimmingCharacters(in: .whitespacesAndNewlines)

            result.append(
                DeckAppServerModel(
                    id: rawID,
                    model: rawID,
                    displayName: rawDisplay.isEmpty ? rawID : rawDisplay,
                    description: isDefaultLine ? "Cursor CLI automatic routing" : "Cursor CLI model",
                    supportedEfforts: [],
                    defaultEffort: nil,
                    hidden: false,
                    isDefault: rawID == "auto"
                )
            )
        }

        return result
    }

    public static func cursorFallback() -> [DeckAppServerModel] {
        [
            DeckAppServerModel(id: "auto", model: "auto", displayName: "Auto", description: "Cursor automatic routing", isDefault: true),
            DeckAppServerModel(id: "composer-2.5", model: "composer-2.5", displayName: "Composer 2.5", description: "Cursor fast coding model"),
            DeckAppServerModel(id: "gpt-5.3-codex", model: "gpt-5.3-codex", displayName: "Codex 5.3", description: "Cursor CLI model")
        ]
    }

    // MARK: - Text Helpers

    private static func stripInvisibleAndANSI(_ input: String) -> String {
        var text = input.replacingOccurrences(
            of: #"\u{001B}\[[0-9;?]*[ -/]*[@-~]"#,
            with: "",
            options: .regularExpression
        )
        for ch in ["\u{200B}", "\u{200C}", "\u{200D}", "\u{FEFF}", "\r"] {
            text = text.replacingOccurrences(of: ch, with: "")
        }
        return text
    }

    private static func isSafeIdentifier(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 160 else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_/:@")
        return value.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    private static func formatSlugDisplayName(_ slug: String) -> String {
        slug
            .split(separator: "-")
            .map { token -> String in
                let s = String(token)
                let lower = s.lowercased()
                if lower == "gpt" { return "GPT" }
                if lower == "glm" { return "GLM" }
                if lower == "ai" { return "AI" }
                if s.first?.isNumber == true { return s }
                return s.prefix(1).uppercased() + s.dropFirst()
            }
            .joined(separator: " ")
    }
}
