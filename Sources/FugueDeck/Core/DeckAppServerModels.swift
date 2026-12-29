import Foundation

public enum DeckAppServerProvider: String, CaseIterable, Identifiable, Codable, Sendable {
    case codex
    case traex

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .codex: return "Codex"
        case .traex: return "TRAE"
        }
    }

    public var binaryName: String {
        switch self {
        case .codex: return "codex"
        case .traex: return "traex"
        }
    }

    public var sfSymbol: String {
        switch self {
        case .codex: return "chevron.left.forwardslash.chevron.right"
        case .traex: return "bolt.fill"
        }
    }

    public var agentPreset: DeckAgentPreset {
        switch self {
        case .codex: return .codex
        case .traex: return .trae
        }
    }

    public func resolveExecutablePath() -> String? {
        resolveExecutablePath(
            environment: ProcessInfo.processInfo.environment,
            homeDirectory: FileManager.default.homeDirectoryForCurrentUser.path
        )
    }

    public func resolveExecutablePath(environment: [String: String], homeDirectory: String) -> String? {
        let envKey = self == .codex ? "FUGUE_CODEX_BIN" : "FUGUE_TRAEX_BIN"
        if let explicit = environment[envKey], !explicit.isEmpty,
           FileManager.default.isExecutableFile(atPath: explicit) {
            return explicit
        }

        let searchPath = DeckAgentCLIRunner.executableSearchPath(
            existingPath: environment["PATH"],
            homeDirectory: homeDirectory
        )
        return DeckAgentCLIRunner.resolveExecutable(binaryName, searchPath: searchPath)
    }
}

public enum DeckJSONRPCID: Equatable, Hashable, Sendable {
    case int(Int)
    case string(String)

    public var rawValue: Any {
        switch self {
        case .int(let v): return v
        case .string(let v): return v
        }
    }

    public var stringKey: String {
        switch self {
        case .int(let v): return String(v)
        case .string(let v): return v
        }
    }

    public init?(anyValue: Any?) {
        if let s = anyValue as? String {
            self = .string(s)
            return
        }
        if let n = anyValue as? NSNumber {
            if CFGetTypeID(n) != CFBooleanGetTypeID() {
                self = .int(n.intValue)
                return
            }
        }
        if let i = anyValue as? Int {
            self = .int(i)
            return
        }
        return nil
    }
}

public struct DeckReasoningEffortOption: Identifiable, Equatable, Sendable {
    public let effort: String
    public let description: String

    public var id: String { effort }

    public var shortLabel: String {
        switch effort.lowercased() {
        case "low": return "Low"
        case "medium": return "Medium"
        case "high": return "High"
        case "xhigh": return "Extra High"
        case "max": return "Max"
        case "ultra": return "Ultra"
        case "minimal": return "Minimal"
        case "none": return "None"
        default: return effort.capitalized
        }
    }

    public init(effort: String, description: String = "") {
        self.effort = effort
        self.description = description
    }
}

/// A speed a model offers besides the standard one (Codex's `serviceTiers`: `{id: "priority",
/// name: "Fast", description: "1.5x speed"}`). The standard speed has no entry: it is
/// `DeckServiceTier.standardID`.
public struct DeckServiceTier: Identifiable, Equatable, Hashable, Sendable {
    /// What a turn or thread is sent for the standard speed (Codex: "Use `default` or a tier
    /// supported by its model").
    public static let standardID = "default"

    public let id: String
    public let name: String
    public let description: String

    public init(id: String, name: String = "", description: String = "") {
        self.id = id
        self.name = name.isEmpty ? Self.fallbackName(id) : name
        self.description = description
    }

    /// A tier known only by its id (the deprecated `additionalSpeedTiers`).
    static func fallbackName(_ id: String) -> String {
        id.lowercased() == "priority" ? "Fast" : id.capitalized
    }

    /// `serviceTiers` (objects) and the deprecated `additionalSpeedTiers` (ids), each tier once.
    public static func parse(tiers: Any?, additional: Any?) -> [DeckServiceTier] {
        var out: [DeckServiceTier] = []
        var seen = Set<String>()
        for row in (tiers as? [[String: Any]]) ?? [] {
            guard let id = (row["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty,
                  id != standardID, seen.insert(id).inserted else { continue }
            out.append(DeckServiceTier(id: id, name: (row["name"] as? String) ?? "", description: (row["description"] as? String) ?? ""))
        }
        for raw in (additional as? [String]) ?? [] {
            let id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, id != standardID, seen.insert(id).inserted else { continue }
            out.append(DeckServiceTier(id: id))
        }
        return out
    }
}

public struct DeckAppServerModel: Identifiable, Equatable, Sendable {
    public let id: String
    public let model: String
    public let displayName: String
    public let description: String
    public let supportedEfforts: [DeckReasoningEffortOption]
    public let defaultEffort: String?
    public let contextWindow: Int?
    /// Listed by the CLI only on request (Codex `hidden`): the picker keeps it under "Show more".
    public let hidden: Bool
    public let isDefault: Bool
    /// The speeds besides the standard one (Codex `serviceTiers`); empty when it has none.
    public let serviceTiers: [DeckServiceTier]
    /// The tier the model runs with when none is asked for (Codex `defaultServiceTier`).
    public let defaultServiceTier: String?

    public init(
        id: String,
        model: String,
        displayName: String,
        description: String = "",
        supportedEfforts: [DeckReasoningEffortOption] = [],
        defaultEffort: String? = nil,
        contextWindow: Int? = nil,
        hidden: Bool = false,
        isDefault: Bool = false,
        serviceTiers: [DeckServiceTier] = [],
        defaultServiceTier: String? = nil
    ) {
        self.id = id
        self.model = model
        self.displayName = displayName
        self.description = description
        self.supportedEfforts = supportedEfforts
        self.defaultEffort = defaultEffort
        self.contextWindow = contextWindow
        self.hidden = hidden
        self.isDefault = isDefault
        self.serviceTiers = serviceTiers
        self.defaultServiceTier = defaultServiceTier
    }

    /// Whether a turn may ask this model for `tier`: the standard speed, or one it lists.
    public func offers(serviceTier tier: String) -> Bool {
        tier == DeckServiceTier.standardID || serviceTiers.contains { $0.id == tier }
    }
}

public enum DeckAccessMode: String, CaseIterable, Identifiable, Sendable {
    case readOnly
    case workspaceWrite
    case fullAccess

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .readOnly: return "只读审查"
        case .workspaceWrite: return "工作区自动"
        case .fullAccess: return "完全权限"
        }
    }

    public var shortLabel: String {
        switch self {
        case .readOnly: return "Read Only"
        case .workspaceWrite: return "Agent"
        case .fullAccess: return "Full Access"
        }
    }

    public var subtitle: String {
        switch self {
        case .readOnly: return "仅读取与分析，修改或执行命令需确认"
        case .workspaceWrite: return "允许编辑当前工作区，危险命令需审批"
        case .fullAccess: return "免确认直接执行命令与修改文件"
        }
    }

    public var sfSymbol: String {
        switch self {
        case .readOnly: return "lock"
        case .workspaceWrite: return "shield.lefthalf.filled"
        case .fullAccess: return "bolt.shield"
        }
    }

    public var threadSandboxString: String {
        switch self {
        case .readOnly: return "read-only"
        case .workspaceWrite: return "workspace-write"
        case .fullAccess: return "danger-full-access"
        }
    }

    public var approvalPolicyString: String {
        switch self {
        case .readOnly: return "on-request"
        case .workspaceWrite: return "on-request"
        case .fullAccess: return "never"
        }
    }

    public var turnSandboxPolicyObject: [String: Any] {
        switch self {
        case .readOnly: return ["type": "readOnly"]
        case .workspaceWrite: return ["type": "workspaceWrite"]
        case .fullAccess: return ["type": "dangerFullAccess"]
        }
    }
}

public struct DeckPlanStep: Identifiable, Equatable, Sendable {
    public enum Status: String, Equatable, Sendable {
        case pending
        case inProgress
        case completed
    }

    public let id: String
    public let step: String
    public let status: Status

    public init(id: String, step: String, status: Status) {
        self.id = id
        self.step = step
        self.status = status
    }
}

public struct DeckTokenUsageSnapshot: Equatable, Sendable {
    public let usedTokens: Int
    public let maxTokens: Int?
    public let inputTokens: Int
    public let cachedInputTokens: Int
    public let outputTokens: Int
    public let reasoningOutputTokens: Int

    public init(
        usedTokens: Int,
        maxTokens: Int?,
        inputTokens: Int = 0,
        cachedInputTokens: Int = 0,
        outputTokens: Int = 0,
        reasoningOutputTokens: Int = 0
    ) {
        self.usedTokens = max(0, usedTokens)
        self.maxTokens = maxTokens
        self.inputTokens = max(0, inputTokens)
        self.cachedInputTokens = max(0, cachedInputTokens)
        self.outputTokens = max(0, outputTokens)
        self.reasoningOutputTokens = max(0, reasoningOutputTokens)
    }

    public var fractionUsed: Double? {
        guard let maxTokens, maxTokens > 0 else { return nil }
        return min(1.0, max(0.0, Double(usedTokens) / Double(maxTokens)))
    }

    public var percentLabel: String {
        if let frac = fractionUsed {
            return "\(Int((frac * 100.0).rounded()))%"
        }
        return Self.formatCompactTokens(usedTokens)
    }

    public var detailSummary: String {
        let used = Self.formatCompactTokens(usedTokens)
        if let maxTokens, maxTokens > 0 {
            let total = Self.formatCompactTokens(maxTokens)
            return "上下文已用 \(used) / \(total)（\(percentLabel)）"
        }
        return "上下文已用 \(used) tokens"
    }

    public static func formatCompactTokens(_ count: Int) -> String {
        if count >= 1_000_000 {
            return String(format: "%.1fM", Double(count) / 1_000_000.0)
        }
        if count >= 1_000 {
            return String(format: "%.0fK", Double(count) / 1_000.0)
        }
        return "\(count)"
    }
}

public struct DeckAppServerApprovalRequest: Identifiable, Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case commandExecution(command: String, cwd: String?, reason: String?)
        case fileChange(grantRoot: String?, reason: String?)
        /// More than the sandbox allows (`item/permissions/requestApproval`): folders to write,
        /// network access. `requestedJSON` is the permission profile asked for, granted as it is.
        case permissions(summary: String, reason: String?, requestedJSON: String)
    }

    public let id: String
    public let rawRequestID: DeckJSONRPCID
    public let provider: DeckAppServerProvider
    public let threadID: String
    public let turnID: String
    public let itemID: String
    public let kind: Kind

    public init(
        rawRequestID: DeckJSONRPCID,
        provider: DeckAppServerProvider,
        threadID: String,
        turnID: String,
        itemID: String,
        kind: Kind
    ) {
        self.id = "\(provider.rawValue)-\(rawRequestID.stringKey)"
        self.rawRequestID = rawRequestID
        self.provider = provider
        self.threadID = threadID
        self.turnID = turnID
        self.itemID = itemID
        self.kind = kind
    }

    public var headline: String {
        switch kind {
        case .commandExecution: return "请求执行终端命令"
        case .fileChange: return "请求修改工作区文件"
        case .permissions: return "请求沙箱之外的权限"
        }
    }

    /// The reply Deck sends for `decision` (accept, acceptForSession, decline).
    public func responseResult(decision: String) -> [String: Any] {
        guard case .permissions(_, _, let requestedJSON) = kind else { return ["decision": decision] }
        let requested = (try? JSONSerialization.jsonObject(with: Data(requestedJSON.utf8))) as? [String: Any] ?? [:]
        switch decision {
        case "accept": return ["permissions": requested, "scope": "turn"]
        case "acceptForSession": return ["permissions": requested, "scope": "session"]
        default: return ["permissions": [String: Any]()]
        }
    }

    public var detailText: String {
        switch kind {
        case .commandExecution(let command, _, let reason):
            if !command.isEmpty { return command }
            return reason ?? "执行命令"
        case .fileChange(let grantRoot, let reason):
            if let reason, !reason.isEmpty { return reason }
            if let grantRoot, !grantRoot.isEmpty { return "授权目录：\(grantRoot)" }
            return "应用文件补丁变更"
        case .permissions(let summary, _, _):
            return summary
        }
    }

    public var reasonText: String? {
        switch kind {
        case .commandExecution(let command, _, let reason):
            return command.isEmpty ? nil : reason
        case .fileChange(let grantRoot, let reason):
            return (reason?.isEmpty == false) ? grantRoot : nil
        case .permissions(_, let reason, _):
            return reason
        }
    }
}

public struct DeckAppServerUserInputQuestion: Identifiable, Equatable, Sendable {
    public struct Option: Identifiable, Equatable, Sendable {
        public let label: String
        public let description: String

        public var id: String { label }

        public init(label: String, description: String = "") {
            self.label = label
            self.description = description
        }
    }

    public let id: String
    public let header: String
    public let question: String
    public let options: [Option]
    public let isOther: Bool
    public let isSecret: Bool

    public init(
        id: String,
        header: String,
        question: String,
        options: [Option],
        isOther: Bool = false,
        isSecret: Bool = false
    ) {
        self.id = id
        self.header = header
        self.question = question
        self.options = options
        self.isOther = isOther
        self.isSecret = isSecret
    }
}

public struct DeckAppServerUserInputRequest: Identifiable, Equatable, Sendable {
    public let id: String
    public let rawRequestID: DeckJSONRPCID
    public let provider: DeckAppServerProvider
    public let threadID: String
    public let turnID: String
    public let itemID: String
    public let questions: [DeckAppServerUserInputQuestion]

    public init(
        rawRequestID: DeckJSONRPCID,
        provider: DeckAppServerProvider,
        threadID: String,
        turnID: String,
        itemID: String,
        questions: [DeckAppServerUserInputQuestion]
    ) {
        self.id = "\(provider.rawValue)-\(rawRequestID.stringKey)"
        self.rawRequestID = rawRequestID
        self.provider = provider
        self.threadID = threadID
        self.turnID = turnID
        self.itemID = itemID
        self.questions = questions
    }
}

public struct DeckAppServerThreadSummary: Identifiable, Equatable, Sendable {
    public let provider: DeckAppServerProvider
    public let threadID: String
    public var name: String
    public var preview: String
    public var cwd: String
    public var model: String?
    public var reasoningEffort: String?
    public var gitBranch: String?
    public var updatedAt: TimeInterval
    public var statusType: String

    public var id: String {
        Self.makeKey(provider: provider, threadID: threadID)
    }

    public static func makeKey(provider: DeckAppServerProvider, threadID: String) -> String {
        "appserver::\(provider.rawValue)::\(threadID)"
    }

    public var displayTitle: String {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedName.isEmpty { return trimmedName }
        let firstLine = preview
            .split(separator: "\n", omittingEmptySubsequences: true)
            .first
            .map(String.init)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !firstLine.isEmpty {
            return firstLine.count > 64 ? String(firstLine.prefix(64)) + "…" : firstLine
        }
        return "New \(provider.displayName) Thread"
    }

    public var projectName: String {
        let trimmed = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Workspace" }
        let last = URL(fileURLWithPath: trimmed).lastPathComponent
        return last.isEmpty ? trimmed : last
    }

    public var isWorking: Bool {
        statusType.lowercased() == "active" || statusType.lowercased() == "working"
    }

    public init(
        provider: DeckAppServerProvider,
        threadID: String,
        name: String = "",
        preview: String = "",
        cwd: String = "",
        model: String? = nil,
        reasoningEffort: String? = nil,
        gitBranch: String? = nil,
        updatedAt: TimeInterval = 0,
        statusType: String = "notLoaded"
    ) {
        self.provider = provider
        self.threadID = threadID
        self.name = name
        self.preview = preview
        self.cwd = cwd
        self.model = model
        self.reasoningEffort = reasoningEffort
        self.gitBranch = gitBranch
        self.updatedAt = updatedAt
        self.statusType = statusType
    }
}

public struct DeckAppServerThreadSnapshot: Equatable, Sendable {
    public let summary: DeckAppServerThreadSummary
    public let turns: [DeckTranscriptTurn]
    /// The approval policy and sandbox in effect, when the response says (`thread/resume`).
    public let permissions: DeckAppServerPermissions?

    public init(summary: DeckAppServerThreadSummary, turns: [DeckTranscriptTurn], permissions: DeckAppServerPermissions? = nil) {
        self.summary = summary
        self.turns = turns
        self.permissions = permissions
    }
}
