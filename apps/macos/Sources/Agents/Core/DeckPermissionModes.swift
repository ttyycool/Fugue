import Foundation

// MARK: - Claude Code's permission modes, read from and switched in its terminal UI

/// A permission mode of Claude Code, as its status line shows it under the input box. Claude Code
/// cycles through its modes with Shift+Tab; Bypass is in the cycle only when the session was
/// started with `--dangerously-skip-permissions` or `--allow-dangerously-skip-permissions`.
///
/// Claude Code 2.1.337, started with `--dangerously-skip-permissions`, cycles
/// bypass → auto → manual → accept edits → plan → bypass, and shows
/// "⏵⏵ bypass permissions on (shift+tab to cycle)", "⏵⏵ auto mode on (…)", "⏸ manual mode on",
/// "⏵⏵ accept edits on (…)" and "⏸ plan mode on (…)". Older versions show nothing in their
/// default mode, only "? for shortcuts".
public enum DeckClaudePermissionMode: String, CaseIterable, Identifiable, Sendable {
    case bypassPermissions
    case auto
    case acceptEdits
    case plan
    case manual

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .bypassPermissions: return "Bypass"
        case .auto: return "Auto"
        case .acceptEdits: return "Accept Edits"
        case .plan: return "Plan"
        case .manual: return "Manual"
        }
    }

    public var subtitle: String {
        switch self {
        case .bypassPermissions: return "跳过所有审批，直接执行命令和修改文件"
        case .auto: return "安全的操作自动通过，有风险的才问"
        case .acceptEdits: return "自动接受文件修改，命令仍需确认"
        case .plan: return "只调研和规划，不改动文件"
        case .manual: return "每个工具调用都要你确认"
        }
    }

    public var sfSymbol: String {
        switch self {
        case .bypassPermissions: return "bolt.shield"
        case .auto: return "wand.and.stars"
        case .acceptEdits: return "pencil.and.outline"
        case .plan: return "list.bullet.rectangle"
        case .manual: return "hand.raised"
        }
    }

    /// The words of the status line in this mode.
    var statusMarker: String {
        switch self {
        case .bypassPermissions: return "bypass permissions on"
        case .auto: return "auto mode on"
        case .acceptEdits: return "accept edits on"
        case .plan: return "plan mode on"
        case .manual: return "manual mode on"
        }
    }

    /// `claude --permission-mode` value.
    public var cliValue: String { rawValue }

    /// What a Claude Code started from Deck in this mode is launched with. Every mode keeps Bypass
    /// in the Shift+Tab cycle, so the session can be switched to any mode later.
    public var launchArguments: [String] {
        switch self {
        case .bypassPermissions:
            return ["--dangerously-skip-permissions"]
        default:
            return ["--allow-dangerously-skip-permissions", "--permission-mode", cliValue]
        }
    }

    /// The mode the status line at the bottom of Claude Code's screen shows; nil when it is not on
    /// screen (a dialog or a picker covers it, or the tab runs something else).
    public static func current(onScreen plainText: String) -> DeckClaudePermissionMode? {
        let lines = plainText
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .suffix(12)
        for line in lines.reversed() {
            let lower = line.lowercased()
            if let mode = allCases.first(where: { lower.contains($0.statusMarker) }) {
                return mode
            }
        }
        // Versions before "manual mode" show no mode at all in their default one.
        if lines.contains(where: { $0.lowercased().contains("? for shortcuts") }) {
            return .manual
        }
        return nil
    }

    public enum SwitchFailure: LocalizedError, Equatable {
        /// The status line is not on screen, so the mode cannot be read; nothing was pressed.
        case unreadable
        /// Shift+Tab did not change the mode shown.
        case noChange
        /// The cycle came back round without the mode: it is not offered in this session.
        case notOffered(DeckClaudePermissionMode)

        public var errorDescription: String? {
            switch self {
            case .unreadable:
                return "读不到 Claude Code 现在的权限模式（状态栏不在屏幕上，可能正显示对话框），没有切换"
            case .noChange:
                return "按了 Shift+Tab，Claude Code 的模式没有变化，已停止切换"
            case .notOffered(.bypassPermissions):
                return "这个 Claude Code 会话启动时没有允许 Bypass，切换不到 Bypass；从 Fugue Agents 新建的 Claude 会话都可以切到 Bypass"
            case .notOffered(let mode):
                return "这个 Claude Code 会话的 Shift+Tab 循环里没有 \(mode.label)，已回到原来的模式"
            }
        }
    }

    /// Presses Shift+Tab in Claude Code until its status line shows `target`, reading the screen
    /// before every press: when the mode cannot be read (a dialog is up, where Shift+Tab answers
    /// the dialog) nothing more is pressed. Returns the mode reached, which is `target`.
    static func switchMode(
        to target: DeckClaudePermissionMode,
        pressShiftTab: () async throws -> Void,
        screen: () async -> String,
        pause: () async -> Void = { try? await Task.sleep(nanoseconds: 100_000_000) },
        maxPresses: Int = 8,
        waitsPerPress: Int = 25
    ) async throws -> DeckClaudePermissionMode {
        guard let start = current(onScreen: await screen()) else { throw SwitchFailure.unreadable }
        if start == target { return start }
        var shown = start
        var seen: [DeckClaudePermissionMode] = [start]
        for _ in 0..<maxPresses {
            // The mode must still be on screen right before the key goes in.
            guard current(onScreen: await screen()) == shown else { throw SwitchFailure.unreadable }
            try await pressShiftTab()
            var next: DeckClaudePermissionMode?
            for _ in 0..<waitsPerPress {
                await pause()
                if let mode = current(onScreen: await screen()), mode != shown {
                    next = mode
                    break
                }
            }
            guard let next else { throw SwitchFailure.noChange }
            if next == target { return next }
            if seen.contains(next) { throw SwitchFailure.notOffered(target) }
            seen.append(next)
            shown = next
        }
        throw SwitchFailure.notOffered(target)
    }
}

// MARK: - What each agent can do about permissions from Deck

/// How Deck shows and changes an agent's permission mode.
public enum DeckPermissionControl: Equatable, Sendable {
    /// Codex / TRAE through their app-server: the approval policy and sandbox go with every turn
    /// (`turn/start`), and the server reports what is in effect (`thread/settings/updated`).
    case appServerPerTurn
    /// Claude Code in a terminal tab: its status line shows the mode, Shift+Tab changes it.
    case claudeShiftTab
    /// No mode Deck can read or change while the agent runs: Deck starts it with its bypass flag,
    /// and its own prompts, if any, are answered in the terminal.
    case launchBypassOnly(flags: [String])
    /// An agent Deck does not start itself.
    case none

    public static func control(for agent: DeckAgentPreset, viaAppServer: Bool) -> DeckPermissionControl {
        if viaAppServer, agent == .codex || agent == .trae { return .appServerPerTurn }
        if agent == .claude { return .claudeShiftTab }
        if let flags = DeckLaunchPermissions.bypassArguments(for: agent) { return .launchBypassOnly(flags: flags) }
        return .none
    }
}

/// The permission flags an agent started in a terminal tab from Deck gets.
public enum DeckLaunchPermissions {
    /// The bypass ("YOLO") flags of an agent Deck cannot read or switch the mode of while it runs.
    /// Claude Code is not one: it starts in the mode picked (`DeckClaudePermissionMode`).
    public static func bypassArguments(for agent: DeckAgentPreset) -> [String]? {
        switch agent {
        case .claude: return nil
        case .codex: return ["--dangerously-bypass-approvals-and-sandbox"]
        case .trae: return ["--permission-mode", "bypass_permissions"]
        case .agy: return ["--dangerously-skip-permissions"]
        case .cursor: return ["--yolo"]
        }
    }

    /// Appended to the agent's command (`DeckModelCatalog.cliLaunchArguments`).
    public static func arguments(for agent: DeckAgentPreset, claudeMode: DeckClaudePermissionMode) -> [String] {
        agent == .claude ? claudeMode.launchArguments : (bypassArguments(for: agent) ?? [])
    }
}

// MARK: - Codex / TRAE app-server: the permissions in effect, as the server reports them

/// The approval policy and sandbox a Codex or TRAE thread runs with, as the app-server reports
/// them (`thread/start`, `thread/resume` and `thread/settings/updated`).
public struct DeckAppServerPermissions: Equatable, Sendable {
    /// `untrusted`, `on-failure`, `on-request`, `never`, or `granular`.
    public var approvalPolicy: String
    /// `readOnly`, `workspaceWrite`, `dangerFullAccess` or `externalSandbox`.
    public var sandbox: String

    public init(approvalPolicy: String, sandbox: String) {
        self.approvalPolicy = approvalPolicy
        self.sandbox = sandbox
    }

    /// From a response or notification carrying `approvalPolicy` and `sandbox` / `sandboxPolicy`
    /// (`threadSettings` for the notification).
    public init?(from dict: [String: Any]) {
        let source = (dict["threadSettings"] as? [String: Any]) ?? dict
        let policy: String?
        if let text = source["approvalPolicy"] as? String {
            policy = text
        } else if let object = source["approvalPolicy"] as? [String: Any] {
            policy = object.keys.sorted().first
        } else {
            policy = nil
        }
        let rawSandbox = source["sandboxPolicy"] ?? source["sandbox"]
        let sandbox: String?
        if let object = rawSandbox as? [String: Any] {
            sandbox = object["type"] as? String
        } else if let text = rawSandbox as? String {
            sandbox = Self.camelSandbox(text)
        } else {
            sandbox = nil
        }
        guard let policy, let sandbox else { return nil }
        self.init(approvalPolicy: policy, sandbox: sandbox)
    }

    private static func camelSandbox(_ text: String) -> String {
        switch text {
        case "read-only": return "readOnly"
        case "workspace-write": return "workspaceWrite"
        case "danger-full-access": return "dangerFullAccess"
        default: return text
        }
    }

    /// The Deck mode these are, nil for a combination Deck does not offer.
    public var accessMode: DeckAccessMode? {
        DeckAccessMode.allCases.first {
            $0.approvalPolicyString == approvalPolicy && ($0.turnSandboxPolicyObject["type"] as? String) == sandbox
        }
    }

    public var summary: String {
        "审批 \(approvalPolicy) · 沙箱 \(sandbox)"
    }
}
