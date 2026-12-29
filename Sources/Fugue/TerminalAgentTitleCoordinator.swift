import Foundation
import FugueCodingAgents

/// Narrow host interface implemented by `TerminalPane` for `TerminalAgentTitleCoordinator`.
protocol TerminalAgentTitleHost: AnyObject {
    var isClosed: Bool { get }
    var foregroundGroup: Int32 { get }
    var programName: String { get }
    var preferGeneratedTitles: Bool { get }
    func applyResolvedTitle(display: String, isReported: Bool)
}

/// Owns OSC + synthesized coding-agent (`agy`, `codex`, `traex`, `claude`) title state,
/// generation gating (`needsSynthesizedTitleCheck`), and off-main title lookup dispatch.
///
/// A pane `fugue-server` hosts on a server with `agent_meta.v1` takes its agent and conversation
/// title from the server instead (`applyServerAgentMeta`): nothing is resolved here then, and the
/// Swift resolvers serve only panes without a server (Debug builds with local PTYs) and older servers.
final class TerminalAgentTitleCoordinator {
    private static let titleResolverQueue = DispatchQueue(label: "local.fugue.agent-title-resolver", qos: .utility)

    /// Bounded idle retries for a newly launched agent PID whose synthesized session title has not
    /// resolved yet (e.g. while `codex app-server`, SQLite, or presence lock FDs finish opening
    /// after startup PTY output stops). Rides existing `TerminalPaneProcessMonitor` settle polls
    /// (+2s / +8s) without keeping hidden panes awake past App Nap.
    static let maxUnresolvedStartupRetries = 2
    /// Grace window for a `SessionRestore`-seeded title to remain visible while the shell boots
    /// and runs the auto-typed resume command before expiring on a failed launch.
    static let restoredTitleSeedStartupGrace: TimeInterval = 10.0

    private static let shellBinaryNames: Set<String> = [
        "sh", "bash", "zsh", "fish", "csh", "tcsh", "ksh", "dash", "nu", "pwsh", "login", "fugueptylauncher",
    ]

    private struct RestoredTitleSeed {
        let title: String
        let agent: CodingAgent
        let deadline: TimeInterval
        var observedAgentProcess: Bool = false
    }

    weak var host: TerminalAgentTitleHost?

    private var titleState = TerminalTitleState()
    private var oscReportedTitle = ""
    private var oscTitleWasShell = false
    private var oscTitleGroup: Int32 = 0
    private var synthesizedProgramTitle = ""
    private var synthesizedTitleGroup: Int32 = 0
    private var hasResolvedSynthesizedTitle = false
    private var lastSynthesizedAgentPID: Int32 = 0
    private var lastSynthesizedOutputGeneration: UInt64 = 0
    private var unresolvedStartupRetriesUsed = 0
    private var titleResolutionGeneration: UInt64 = 0
    private var restoredTitleSeed: RestoredTitleSeed?
    /// The server's agent and conversation title (`agent_meta.v1`); nil: resolve here.
    private var serverMeta: ServerAgentMeta?

    /// What `fugue-server` says a block runs (`agent`) and its conversation's title (`agent_title`).
    struct ServerAgentMeta: Equatable {
        var agent: String?
        var title: String?
    }

    /// Whether titles come from the server (`applyServerAgentMeta`).
    var usesServerAgentMeta: Bool { serverMeta != nil }

    private let resolveAntigravityTitle: (Int32) -> String?
    private let resolveCodexDisplayTitle: (Int32, Int32, String, String, URL?, String) -> String
    private let uptime: () -> TimeInterval

    init(
        resolveAntigravityTitle: @escaping (Int32) -> String? = { AntigravityTitleResolver.shared.title(forProcess: $0) },
        resolveCodexDisplayTitle: @escaping (Int32, Int32, String, String, URL?, String) -> String = { process, group, oscTitle, cwd, defaultDirectory, fallbackTitle in
            CodexTitleResolver.shared.resolveDisplayTitle(
                process: process,
                foregroundGroup: group,
                oscTitle: oscTitle,
                cwd: cwd,
                defaultDirectory: defaultDirectory,
                fallbackTitle: fallbackTitle
            )
        },
        uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.resolveAntigravityTitle = resolveAntigravityTitle
        self.resolveCodexDisplayTitle = resolveCodexDisplayTitle
        self.uptime = uptime
    }

    func activeOSCTitle(forGroup group: Int32) -> String {
        (!oscTitleWasShell && oscTitleGroup == group) ? oscReportedTitle : ""
    }

    var hasActiveRestoredTitleSeed: Bool { restoredTitleSeed != nil }

    var hasExpiredRestoredTitleSeed: Bool {
        guard let seed = restoredTitleSeed, !seed.observedAgentProcess else { return false }
        return uptime() >= seed.deadline
    }

    func seedRestoredAgentTitle(_ rawTitle: String, agent: CodingAgent) {
        guard let clean = Self.restorableAgentTitle(rawTitle, for: agent) else { return }
        restoredTitleSeed = RestoredTitleSeed(
            title: clean,
            agent: agent,
            deadline: uptime() + Self.restoredTitleSeedStartupGrace,
            observedAgentProcess: false
        )
        updateDisplayedTitle()
    }

    func invalidate() {
        titleResolutionGeneration &+= 1
    }

    static func isAntigravityProgram(_ name: String) -> Bool {
        CodingAgent.detect(programName: name) == .agy
    }

    static func isCodexProgram(_ name: String) -> Bool {
        CodingAgent.detect(programName: name) == .codex
    }

    static func isTraexProgram(_ name: String) -> Bool {
        CodingAgent.detect(programName: name) == .traex
    }

    static func codexFamilyTitleDescriptor(for name: String) -> (defaultDirectory: URL?, fallbackTitle: String)? {
        if isCodexProgram(name) {
            return (nil, "Codex")
        }
        if isTraexProgram(name) {
            return (CodexTitleResolver.defaultTraexDataDirectory(), "TRAE")
        }
        return nil
    }

    static func isGenericAntigravityTitle(_ value: String) -> Bool {
        let lower = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower.isEmpty || lower == "agy" || lower == "antigravity"
    }

    static func isGenericSynthesizedTitle(_ value: String, fallbackTitle: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed.caseInsensitiveCompare(fallbackTitle) == .orderedSame
    }

    static func isGenericAgentTitle(_ value: String, for agent: CodingAgent) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let lower = trimmed.lowercased()
        if lower == agent.rawValue.lowercased()
            || lower == agent.descriptor.displayName.lowercased()
            || lower == ProgramIconCatalog.displayName(for: agent.rawValue).lowercased() {
            return true
        }
        switch agent {
        case .claude:
            return AgentTitleNormalizer.sanitizedClaudeTitle(trimmed).caseInsensitiveCompare("Claude Code") == .orderedSame
        case .codex:
            return lower == "codex" || lower == "openai codex"
        case .traex:
            return ["trae", "traex", "trae cli", "trae-cli", "trae-agent"].contains(lower)
        case .agy:
            return isGenericAntigravityTitle(trimmed)
        case .cursor:
            // Its CLI also titles itself "Grok Build".
            return ["cursor", "cursor-agent", "cursor cli", "agent", "grok build"].contains(lower)
        }
    }

    /// Returns a trimmed dynamic title suitable for persisting across `SessionRestore` for a resumed
    /// coding agent, or `nil` when the title is empty, a shell name, or merely the agent's product name.
    static func restorableAgentTitle(_ rawTitle: String, for agent: CodingAgent) -> String? {
        let trimmed = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if shellBinaryNames.contains(trimmed.lowercased()) { return nil }
        if isGenericAgentTitle(trimmed, for: agent) { return nil }
        return trimmed
    }

    private var unresolvedStartupRetriesRemaining: Int {
        max(0, Self.maxUnresolvedStartupRetries - unresolvedStartupRetriesUsed)
    }

    private func hasResolvedTitle(forGroup group: Int32) -> Bool {
        hasResolvedSynthesizedTitle && !synthesizedProgramTitle.isEmpty && synthesizedTitleGroup == group
    }

    static func needsSynthesizedTitleCheck(
        programName: String,
        process: Int32,
        group: Int32,
        oscTitleWasShell: Bool,
        oscTitleGroup: Int32,
        oscReportedTitle: String,
        outputGeneration: UInt64,
        lastOutputGeneration: UInt64,
        lastAgentPID: Int32,
        hasResolvedTitle: Bool = true,
        unresolvedRetriesRemaining: Int = 0
    ) -> Bool {
        guard process > 0 else { return false }
        if isAntigravityProgram(programName) {
            let hasOwnOSCTitle = !oscTitleWasShell && oscTitleGroup == group && !isGenericAntigravityTitle(oscReportedTitle)
            if hasOwnOSCTitle { return false }
            if outputGeneration != lastOutputGeneration || process != lastAgentPID { return true }
            return !hasResolvedTitle && unresolvedRetriesRemaining > 0
        }
        if codexFamilyTitleDescriptor(for: programName) != nil {
            if outputGeneration != lastOutputGeneration || process != lastAgentPID { return true }
            return !hasResolvedTitle && unresolvedRetriesRemaining > 0
        }
        return false
    }

    func needsSynthesizedTitleCheck(
        programName: String,
        process: Int32,
        group: Int32,
        outputGeneration: UInt64
    ) -> Bool {
        if serverMeta != nil { return false }
        return Self.needsSynthesizedTitleCheck(
            programName: programName,
            process: process,
            group: group,
            oscTitleWasShell: oscTitleWasShell,
            oscTitleGroup: oscTitleGroup,
            oscReportedTitle: oscReportedTitle,
            outputGeneration: outputGeneration,
            lastOutputGeneration: lastSynthesizedOutputGeneration,
            lastAgentPID: lastSynthesizedAgentPID,
            hasResolvedTitle: hasResolvedTitle(forGroup: group),
            unresolvedRetriesRemaining: unresolvedStartupRetriesRemaining
        )
    }

    /// Re-resolves synthesized agent titles on foreground PID change, new PTY output, or a bounded
    /// number of startup retries while the session title is still unresolved. Once a real title is
    /// known, throttles active queries to quarter-rate and emits zero queries when idle.
    static func shouldQuerySynthesizedTitle(
        process: Int32,
        lastProcess: Int32,
        hasTitle: Bool,
        processPollCount: Int,
        hidden: Bool,
        outputGeneration: UInt64 = 1,
        lastOutputGeneration: UInt64 = 0,
        unresolvedRetriesRemaining: Int = 0
    ) -> Bool {
        if process != lastProcess { return true }
        if outputGeneration == lastOutputGeneration {
            return !hasTitle && unresolvedRetriesRemaining > 0
        }
        if !hasTitle { return true }
        return processPollCount % 4 == 0
    }

    func receiveOSCTitle(
        _ value: String,
        programName: String,
        foregroundGroup: Int32,
        targetProcess: Int32,
        cwd: String,
        interactiveShell: Bool
    ) {
        oscReportedTitle = value
        oscTitleWasShell = interactiveShell
        oscTitleGroup = foregroundGroup

        if serverMeta != nil {
            showServerTitle(foregroundGroup: foregroundGroup)
            return
        }

        if !interactiveShell, let descriptor = Self.codexFamilyTitleDescriptor(for: programName) {
            let detectedAgent: CodingAgent = Self.isTraexProgram(programName) ? .traex : .codex
            markRestoredAgentObservedIfMatching(detectedAgent)
            let sanitizedOSC = AgentTitleNormalizer.sanitizedCodexOSCTitle(
                value,
                cwd: cwd,
                fallbackTitle: descriptor.fallbackTitle
            )
            if !Self.isGenericSynthesizedTitle(sanitizedOSC, fallbackTitle: descriptor.fallbackTitle) {
                restoredTitleSeed = nil
            }
            let immediate = (hasResolvedTitle(forGroup: foregroundGroup))
                ? synthesizedProgramTitle
                : sanitizedOSC
            titleState.receive(immediate, interactiveShell: false, foregroundGroup: foregroundGroup)
            scheduleCodexFamilyTitleResolution(
                process: targetProcess,
                group: foregroundGroup,
                oscTitle: value,
                cwd: cwd,
                defaultDirectory: descriptor.defaultDirectory,
                fallbackTitle: descriptor.fallbackTitle
            )
        } else if !interactiveShell, AgentTitleNormalizer.isClaudePane(programName: programName, oscTitle: value) {
            markRestoredAgentObservedIfMatching(.claude)
            let sanitized = AgentTitleNormalizer.sanitizedClaudeTitle(value)
            if !Self.isGenericAgentTitle(sanitized, for: .claude) {
                restoredTitleSeed = nil
            }
            titleResolutionGeneration &+= 1
            synthesizedProgramTitle = ""
            synthesizedTitleGroup = 0
            hasResolvedSynthesizedTitle = false
            unresolvedStartupRetriesUsed = 0
            titleState.receive(sanitized, interactiveShell: false, foregroundGroup: foregroundGroup)
        } else if !interactiveShell, Self.isAntigravityProgram(programName), Self.isGenericAntigravityTitle(value) {
            markRestoredAgentObservedIfMatching(.agy)
            if hasResolvedTitle(forGroup: foregroundGroup) {
                titleState.receive(synthesizedProgramTitle, interactiveShell: false, foregroundGroup: foregroundGroup)
            } else {
                titleState.receive(value, interactiveShell: false, foregroundGroup: foregroundGroup)
            }
        } else {
            if !interactiveShell {
                if let detected = CodingAgent.detect(programName: programName) {
                    markRestoredAgentObservedIfMatching(detected)
                    if let seed = restoredTitleSeed, seed.agent == detected,
                       !Self.isGenericAgentTitle(value, for: detected) {
                        restoredTitleSeed = nil
                    }
                } else if restoredTitleSeed?.observedAgentProcess == true {
                    restoredTitleSeed = nil
                }
            }
            titleResolutionGeneration &+= 1
            synthesizedProgramTitle = ""
            synthesizedTitleGroup = 0
            hasResolvedSynthesizedTitle = false
            unresolvedStartupRetriesUsed = 0
            titleState.receive(value, interactiveShell: interactiveShell, foregroundGroup: foregroundGroup)
        }

        updateDisplayedTitle()
    }

    func refreshSynthesizedProgramTitle(
        programName: String,
        group: Int32,
        process: Int32,
        cwd: String,
        outputGeneration: UInt64,
        processPollCount: Int,
        hidden: Bool,
        interactiveShell: Bool = false,
        hasPendingFirstPromptInput: Bool = false
    ) {
        reconcileRestoredTitleSeedOnPoll(
            programName: programName,
            interactiveShell: interactiveShell,
            hasPendingFirstPromptInput: hasPendingFirstPromptInput
        )
        if serverMeta != nil { return }

        if Self.isAntigravityProgram(programName), process > 0 {
            let hasOwnOSCTitle = !oscTitleWasShell && oscTitleGroup == group && !Self.isGenericAntigravityTitle(oscReportedTitle)
            if hasOwnOSCTitle {
                lastSynthesizedAgentPID = process
                lastSynthesizedOutputGeneration = outputGeneration
                unresolvedStartupRetriesUsed = 0
            } else {
                let isNewPID = process != lastSynthesizedAgentPID
                if isNewPID {
                    unresolvedStartupRetriesUsed = 0
                    if synthesizedTitleGroup != group {
                        hasResolvedSynthesizedTitle = false
                    }
                }
                let hasTitle = hasResolvedTitle(forGroup: group)
                let shouldQuery = Self.shouldQuerySynthesizedTitle(
                    process: process,
                    lastProcess: lastSynthesizedAgentPID,
                    hasTitle: hasTitle,
                    processPollCount: processPollCount,
                    hidden: hidden,
                    outputGeneration: outputGeneration,
                    lastOutputGeneration: lastSynthesizedOutputGeneration,
                    unresolvedRetriesRemaining: unresolvedStartupRetriesRemaining
                )
                if shouldQuery {
                    if !isNewPID && outputGeneration == lastSynthesizedOutputGeneration {
                        unresolvedStartupRetriesUsed += 1
                    }
                    lastSynthesizedAgentPID = process
                    lastSynthesizedOutputGeneration = outputGeneration
                    scheduleAntigravityTitleResolution(process: process, group: group)
                }
                return
            }
        } else if let descriptor = Self.codexFamilyTitleDescriptor(for: programName), process > 0 {
            let isNewPID = process != lastSynthesizedAgentPID
            if isNewPID {
                unresolvedStartupRetriesUsed = 0
                if synthesizedTitleGroup != group {
                    hasResolvedSynthesizedTitle = false
                }
            }
            let hasTitle = hasResolvedTitle(forGroup: group)
            let shouldQuery = Self.shouldQuerySynthesizedTitle(
                process: process,
                lastProcess: lastSynthesizedAgentPID,
                hasTitle: hasTitle,
                processPollCount: processPollCount,
                hidden: hidden,
                outputGeneration: outputGeneration,
                lastOutputGeneration: lastSynthesizedOutputGeneration,
                unresolvedRetriesRemaining: unresolvedStartupRetriesRemaining
            )
            if shouldQuery {
                if !isNewPID && outputGeneration == lastSynthesizedOutputGeneration {
                    unresolvedStartupRetriesUsed += 1
                }
                lastSynthesizedAgentPID = process
                lastSynthesizedOutputGeneration = outputGeneration
                let activeOSC = (!oscTitleWasShell && oscTitleGroup == group) ? oscReportedTitle : ""
                scheduleCodexFamilyTitleResolution(
                    process: process,
                    group: group,
                    oscTitle: activeOSC,
                    cwd: cwd,
                    defaultDirectory: descriptor.defaultDirectory,
                    fallbackTitle: descriptor.fallbackTitle
                )
            }
            return
        }

        if !synthesizedProgramTitle.isEmpty {
            titleResolutionGeneration &+= 1
            synthesizedProgramTitle = ""
            synthesizedTitleGroup = 0
            hasResolvedSynthesizedTitle = false
            lastSynthesizedAgentPID = 0
            lastSynthesizedOutputGeneration = 0
            unresolvedStartupRetriesUsed = 0
            let restored: String
            if !oscTitleWasShell, AgentTitleNormalizer.isClaudePane(programName: programName, oscTitle: oscReportedTitle) {
                restored = AgentTitleNormalizer.sanitizedClaudeTitle(oscReportedTitle)
            } else {
                restored = oscReportedTitle
            }
            titleState.receive(restored, interactiveShell: oscTitleWasShell, foregroundGroup: oscTitleGroup)
        } else if !Self.isAntigravityProgram(programName) && Self.codexFamilyTitleDescriptor(for: programName) == nil {
            if lastSynthesizedAgentPID != 0 || hasResolvedSynthesizedTitle || unresolvedStartupRetriesUsed != 0 {
                titleResolutionGeneration &+= 1
                hasResolvedSynthesizedTitle = false
                lastSynthesizedAgentPID = 0
                lastSynthesizedOutputGeneration = 0
                unresolvedStartupRetriesUsed = 0
            }
        }
    }

    /// The server's agent and conversation title for this pane (`agent_meta.v1`). From then on the
    /// tab shows the server's title for an agent (its product name while the server knows none)
    /// and the program's own title otherwise; nothing is looked up here.
    func applyServerAgentMeta(agent: String?, title: String?, foregroundGroup: Int32) {
        let next = ServerAgentMeta(
            agent: agent.flatMap { $0.isEmpty ? nil : $0 },
            title: title.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        )
        guard next != serverMeta else { return }
        if serverMeta == nil {
            // Drop any lookup in flight: the server answers from now on.
            titleResolutionGeneration &+= 1
            synthesizedProgramTitle = ""
            synthesizedTitleGroup = 0
            hasResolvedSynthesizedTitle = false
            lastSynthesizedAgentPID = 0
            lastSynthesizedOutputGeneration = 0
            unresolvedStartupRetriesUsed = 0
        }
        serverMeta = next
        showServerTitle(foregroundGroup: oscTitleGroup != 0 ? oscTitleGroup : foregroundGroup)
    }

    /// The name a tab shows for an agent the server knows no conversation title for, as the
    /// resolvers here showed it: Claude Code and Codex/TRAE by product name, other agents by
    /// their own terminal title.
    static func serverFallbackTitle(agent: CodingAgent?, oscTitle: String) -> String {
        switch agent {
        case .claude: return "Claude Code"
        case .codex: return "Codex"
        case .traex: return "TRAE"
        default: return oscTitle
        }
    }

    private func showServerTitle(foregroundGroup: Int32) {
        guard let meta = serverMeta else { return }
        if let rawAgent = meta.agent {
            let agent = CodingAgent.parse(rawAgent)
            if let agent { markRestoredAgentObservedIfMatching(agent) }
            let shown: String
            if let title = meta.title {
                // A real conversation title replaces a restored one.
                shown = title
                restoredTitleSeed = nil
            } else {
                shown = Self.serverFallbackTitle(agent: agent, oscTitle: oscReportedTitle)
                if let agent, let seed = restoredTitleSeed, seed.agent == agent,
                   agent != .claude, agent != .codex, agent != .traex,
                   !Self.isGenericAgentTitle(oscReportedTitle, for: agent) {
                    restoredTitleSeed = nil
                }
            }
            titleState.receive(shown, interactiveShell: false, foregroundGroup: foregroundGroup)
        } else {
            // The restored agent ran and is gone (back at the shell, or another program).
            if restoredTitleSeed?.observedAgentProcess == true { restoredTitleSeed = nil }
            titleState.receive(oscReportedTitle, interactiveShell: oscTitleWasShell, foregroundGroup: oscTitleGroup)
        }
        updateDisplayedTitle()
    }

    func updateDisplayedTitle() {
        guard let host else { return }
        if let seed = restoredTitleSeed {
            host.applyResolvedTitle(display: seed.title, isReported: true)
            return
        }
        // Title a recognised program by its product name ("Claude Code").
        let display = titleState.display(
            generated: ProgramIconCatalog.displayName(for: host.programName),
            foregroundGroup: host.foregroundGroup,
            preferGenerated: host.preferGeneratedTitles
        )
        let reported = titleState.showsReported(
            foregroundGroup: host.foregroundGroup,
            preferGenerated: host.preferGeneratedTitles
        )
        host.applyResolvedTitle(display: display, isReported: reported)
    }

    private func markRestoredAgentObservedIfMatching(_ agent: CodingAgent) {
        guard var seed = restoredTitleSeed, seed.agent == agent, !seed.observedAgentProcess else { return }
        seed.observedAgentProcess = true
        restoredTitleSeed = seed
    }

    private func reconcileRestoredTitleSeedOnPoll(
        programName: String,
        interactiveShell: Bool,
        hasPendingFirstPromptInput: Bool
    ) {
        guard var seed = restoredTitleSeed else { return }
        if !interactiveShell, CodingAgent.detect(programName: programName) == seed.agent {
            if !seed.observedAgentProcess {
                seed.observedAgentProcess = true
                restoredTitleSeed = seed
            }
            return
        }
        if seed.observedAgentProcess {
            // The resumed agent already ran and has now exited (back to shell) or switched programs.
            restoredTitleSeed = nil
            return
        }
        if !hasPendingFirstPromptInput && uptime() >= seed.deadline {
            restoredTitleSeed = nil
        }
    }

    private func scheduleAntigravityTitleResolution(process: Int32, group: Int32) {
        titleResolutionGeneration &+= 1
        let generation = titleResolutionGeneration
        let resolver = resolveAntigravityTitle
        Self.titleResolverQueue.async { [weak self] in
            let resolved = resolver(process)
            DispatchQueue.main.async {
                guard let self, let host = self.host, !host.isClosed,
                      self.titleResolutionGeneration == generation,
                      host.foregroundGroup == group else { return }
                if let resolved, !resolved.isEmpty, !Self.isGenericAntigravityTitle(resolved) {
                    self.hasResolvedSynthesizedTitle = true
                    self.unresolvedStartupRetriesUsed = 0
                    self.restoredTitleSeed = nil
                    if resolved != self.synthesizedProgramTitle || self.synthesizedTitleGroup != group {
                        self.synthesizedProgramTitle = resolved
                        self.synthesizedTitleGroup = group
                        self.titleState.receive(resolved, interactiveShell: false, foregroundGroup: group)
                        self.updateDisplayedTitle()
                    }
                } else {
                    self.hasResolvedSynthesizedTitle = false
                    if !self.synthesizedProgramTitle.isEmpty {
                        self.synthesizedProgramTitle = ""
                        self.synthesizedTitleGroup = 0
                        self.titleState.receive(self.oscReportedTitle, interactiveShell: self.oscTitleWasShell, foregroundGroup: self.oscTitleGroup)
                        self.updateDisplayedTitle()
                    }
                }
            }
        }
    }

    private func scheduleCodexFamilyTitleResolution(
        process: Int32,
        group: Int32,
        oscTitle: String,
        cwd: String,
        defaultDirectory: URL?,
        fallbackTitle: String
    ) {
        titleResolutionGeneration &+= 1
        let generation = titleResolutionGeneration
        let resolver = resolveCodexDisplayTitle
        Self.titleResolverQueue.async { [weak self] in
            let resolved = resolver(process, group, oscTitle, cwd, defaultDirectory, fallbackTitle)
            DispatchQueue.main.async {
                guard let self, let host = self.host, !host.isClosed,
                      self.titleResolutionGeneration == generation,
                      host.foregroundGroup == group else { return }
                let isRealTitle = !Self.isGenericSynthesizedTitle(resolved, fallbackTitle: fallbackTitle)
                self.hasResolvedSynthesizedTitle = isRealTitle
                if isRealTitle {
                    self.unresolvedStartupRetriesUsed = 0
                    self.restoredTitleSeed = nil
                }
                if isRealTitle || self.restoredTitleSeed == nil {
                    if resolved != self.synthesizedProgramTitle || self.synthesizedTitleGroup != group {
                        self.synthesizedProgramTitle = resolved
                        self.synthesizedTitleGroup = group
                        self.titleState.receive(resolved, interactiveShell: false, foregroundGroup: group)
                        self.updateDisplayedTitle()
                    }
                }
            }
        }
    }
}
