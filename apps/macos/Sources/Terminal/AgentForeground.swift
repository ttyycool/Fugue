import CTerminal
import Foundation
import FugueCodingAgents

/// Whether a coding agent runs in a pane's foreground, and whether it works.
@MainActor
enum AgentForeground {
    static let agentGlyphIDs: Set<String> = CodingAgent.allIconGlyphIDs.union([
        "trae", "traex", "gemini", "amp", "copilot", "crush", "devin",
        "droid", "goose", "grok", "hermes", "junie", "kiro",
        "maki", "openclaw", "prime-agent"
    ])

    static let interactiveShellNames: Set<String> = [
        "zsh", "bash", "sh", "fish", "nushell", "nu", "tcsh", "csh", "ksh", "dash"
    ]

    static let singleTokenAgentNames: Set<String> = CodingAgent.allSingleTokenNames.union([
        "gemini", "aider", "goose", "amp", "crush", "kiro", "junie"
    ])

    /// Whether an agent holds the pane's foreground right now, by what Fugue observes itself: an
    /// agent status hook is active, the foreground program is an agent, or the foreground program
    /// is a script or an interpreter and a process it started is an agent. A tab label or a title
    /// naming an agent does not count, a title starting with Claude Code's `✳` included: a label
    /// outlives the agent, the program in the pane writes the title, and text sent to a pane that
    /// fails this check would reach a shell or whatever program runs there instead.
    static func isAgentRunningInForeground(_ pane: TerminalPane) -> Bool {
        guard !pane.isClosed, pane.exited == nil, pane.controlMetrics.pid > 0 else { return false }
        let hasActiveAgentHook = pane.statuses.values.contains { status in
            status.state != 0 && (matchesAgentHeading(status.app) || matchesAgentHeading(status.title))
        }
        if hasActiveAgentHook { return true }
        let program = ProgramIconCatalog.normalized(pane.programName)
        if interactiveShellNames.contains(program) {
            // The shell at its prompt, or a script that runs under the shell's name.
            return !pane.isForegroundInteractiveShell() && foregroundGroupRunsAgent(pane)
        }
        if isAgentProgramName(pane.programName) { return true }
        return !pane.isForegroundInteractiveShell() && foregroundGroupRunsAgent(pane)
    }

    /// The same for a pane on a remote host, whose processes are not this Mac's to look at: what
    /// its server names the program, and the agent's own reports.
    static func isRemoteAgent(_ pane: TerminalPane) -> Bool {
        guard !pane.isClosed, pane.exited == nil else { return false }
        return isAgentProgramName(pane.programName) || pane.statuses.values.contains { $0.state != 0 && matchesAgentHeading($0.app) }
    }

    /// Whether the pane's most pressing status is a working agent: one that waits for an answer or
    /// failed comes before one that works.
    static func isAgentWorking(in pane: TerminalPane) -> Bool {
        let priorityOrder: [Int] = [3, 4, 1, 2, 0]
        let chosen = pane.statuses.values.min { lhs, rhs in
            let lRank = priorityOrder.firstIndex(of: lhs.state) ?? priorityOrder.count
            let rRank = priorityOrder.firstIndex(of: rhs.state) ?? priorityOrder.count
            if lRank != rRank { return lRank < rRank }
            return lhs.since > rhs.since
        }
        return chosen?.state == 1
    }

    /// Interpreters an agent installed as a script runs under (`node …/bin/gemini`, `python …/aider`).
    static let agentHostRuntimeNames: Set<String> = ["node", "nodejs", "bun", "deno", "python"]

    /// Whether `name` is an agent's own program name.
    static func isAgentProgramName(_ name: String) -> Bool {
        if let definition = ProgramIconCatalog.definition(for: name), agentGlyphIDs.contains(definition.id) {
            return true
        }
        return matchesAgentHeading(name)
    }

    /// Whether a process is an agent, by its executable and arguments as the kernel reports them:
    /// the agent's own binary, or an interpreter running the agent's script.
    static func isAgentCommandLine(executablePath: String, arguments: [String]) -> Bool {
        guard let command = arguments.first, !command.isEmpty else { return false }
        if isAgentProgramName(command) { return true }
        if ProgramIconCatalog.installedProgramName(executablePath: executablePath).map(isAgentProgramName) == true {
            return true
        }
        guard agentHostRuntimeNames.contains(ProgramIconCatalog.normalized(command)),
              let script = arguments.dropFirst().first(where: { !$0.hasPrefix("-") }) else { return false }
        return isAgentProgramName(URL(fileURLWithPath: script).deletingPathExtension().lastPathComponent)
    }

    /// Whether a process in the pane's foreground group is an agent. The pane's program name is the
    /// group's leader, which hides an agent started by a wrapper script (`claude-vps` runs as
    /// `bash`) or by a package runner (`npx` runs as `node`).
    static func foregroundGroupRunsAgent(_ pane: TerminalPane) -> Bool {
        foregroundGroupRunsAgent(group: pane.foregroundGroup)
    }

    static func foregroundGroupRunsAgent(group: Int32) -> Bool {
        guard group > 0 else { return false }
        var found = false
        withUnsafeMutablePointer(to: &found) { foundPointer in
            _ = tc_process_group_foreach_argv(0, group, { executablePath, count, argv, context in
                guard let context, let argv, count > 0 else { return false }
                let arguments = (0..<Int(count)).compactMap { argv[$0].map { String(cString: $0) } }
                guard AgentForeground.isAgentCommandLine(
                    executablePath: executablePath.map { String(cString: $0) } ?? "",
                    arguments: arguments
                ) else { return false }
                context.assumingMemoryBound(to: Bool.self).pointee = true
                return true
            }, foundPointer)
        }
        return found
    }

    static func matchesAgentHeading(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.hasPrefix("✳") { return true }

        let lower = trimmed.lowercased()
        for multiWord in ["claude code", "prime agent", "cursor agent"] {
            if lower == multiWord ||
                lower.hasPrefix(multiWord + " ") ||
                lower.hasPrefix(multiWord + " ·") ||
                lower.hasPrefix(multiWord + ":") ||
                lower.hasPrefix(multiWord + " -") ||
                lower.hasPrefix(multiWord + " —") {
                return true
            }
        }

        guard let firstToken = trimmed.split(whereSeparator: { $0.isWhitespace || $0 == "·" || $0 == ":" }).first else {
            return false
        }
        let base = ProgramIconCatalog.normalized(String(firstToken))
        guard !base.isEmpty, !interactiveShellNames.contains(base) else { return false }
        if singleTokenAgentNames.contains(base) {
            return true
        }
        if let def = ProgramIconCatalog.definition(for: base), agentGlyphIDs.contains(def.id) {
            return true
        }
        return false
    }
}
