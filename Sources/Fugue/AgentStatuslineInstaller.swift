import CoreFoundation
import Foundation
import FugueCodingAgents
import FugueControlProtocol

/// Installs and removes Fugue's local `statusLine` snapshot side-tap in Claude Code
/// (`~/.claude/settings.json`) and Antigravity (`~/.gemini/antigravity-cli/settings.json`).
///
/// Design invariants:
/// - **User-first primary path**: when the user already configured a `statusLine.command`, that
///   command remains the primary pipeline, run (`eval`) by the very shell the agent runs it with —
///   its stdout, stderr, ANSI colors, trailing newlines, and exit code are never routed through or
///   altered by `fugue`.
/// - **Pane-gated, failure-isolated side-tap**: `fugue __internal statusline` is only invoked when
///   running inside a Fugue pane (`FUGUE_PANE` is non-empty, preferring the running bundle's
///   `FUGUE_CLI` over the installed fallback path). All output and non-zero exit codes from `fugue`
///   are silenced (`>/dev/null 2>&1 || :`), so missing subcommands, version mismatches, or crashes
///   never blank or break the user's status bar. Outside Fugue, only the original command runs.
/// - **One command, two installers**: fugue-server's `agent_launch/status_line.rs`, which the
///   Settings switch uses, writes the same bytes; `fugue hooks setup` uses this one.
/// - **Local-only**: `fugue __internal statusline` persists a per-pane snapshot locally (zero
///   network calls).
/// - **Lossless upgrade & removal**: v2 stores the original command's UTF-8 base64 payload in the
///   trailing shell comment marker (`# fugue-managed-statusline-v2:<b64>`), and continues to
///   recognize, upgrade, and unwrap legacy v1 (`--chain-b64 ... # fugue-managed-statusline-v1`)
///   installations losslessly.
/// - **Respects opt-out**: never overwrites a user-disabled `statusLine` (`enabled: false`) or a
///   non-`command` `statusLine.type`.
final class AgentStatuslineInstaller {
    static let marker = "# fugue-managed-statusline-v2"
    static let chainedMarkerPrefix = "# fugue-managed-statusline-v2:"
    static let legacyMarkerV1 = "# fugue-managed-statusline-v1"
    static let supportedAgents: [CodingAgent] = [.claude, .agy]

    struct AgentState: Codable, Equatable {
        let agent: CodingAgent
        let path: String
        var state: String
    }

    let context: AgentIntegrationContext
    init(_ context: AgentIntegrationContext) { self.context = context }

    func settingsURL(for agent: CodingAgent) -> URL? {
        guard !context.project else { return nil }
        switch agent {
        case .claude:
            return context.root.appendingPathComponent(".claude/settings.json")
        case .agy:
            return context.root.appendingPathComponent(".gemini/antigravity-cli/settings.json")
        default:
            return nil
        }
    }

    /// Builds the Fugue-managed `statusLine.command` string, keeping any existing `chainedCommand`
    /// as the primary command while side-tapping stdin to `fugue __internal statusline` only inside
    /// a Fugue pane (`FUGUE_PANE`).
    func command(for agent: CodingAgent, chainedCommand: String? = nil) -> String {
        let quotedCLI = AgentIntegrationInstaller.quote(context.cli.path)
        let resolveCLI = "_fugue_cli=${FUGUE_CLI-}; [ -n \"$_fugue_cli\" ] || _fugue_cli=\(quotedCLI)"
        let trimmedChain = chainedCommand?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let original = trimmedChain, !original.isEmpty {
            let b64 = Data(original.utf8).base64EncodedString()
            let quotedOriginal = AgentIntegrationInstaller.quote(original)
            // Preserve exact stdin bytes (including any trailing newlines) with the POSIX `.` sentinel,
            // side-tap to Fugue silently, then run the user's original command as the final pipeline so
            // its stdout, stderr, and exit code pass through verbatim.
            return "\(resolveCLI); if [ -n \"${FUGUE_PANE-}\" ] && [ -x \"$_fugue_cli\" ]; then _fugue_sl_in=$(cat; printf .); _fugue_sl_in=${_fugue_sl_in%.}; printf '%s' \"$_fugue_sl_in\" | \"$_fugue_cli\" __internal statusline --agent \(agent.rawValue) >/dev/null 2>&1 || :; printf '%s' \"$_fugue_sl_in\" | eval \(quotedOriginal); else eval \(quotedOriginal); fi \(Self.chainedMarkerPrefix)\(b64)"
        }
        return "\(resolveCLI); if [ -n \"${FUGUE_PANE-}\" ] && [ -x \"$_fugue_cli\" ]; then \"$_fugue_cli\" __internal statusline --agent \(agent.rawValue) >/dev/null 2>&1 || :; fi \(Self.marker)"
    }

    static func isManagedCommand(_ command: String) -> Bool {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasSuffix(marker) || trimmed.hasSuffix(legacyMarkerV1) {
            return true
        }
        return extractV2ChainedCommand(from: trimmed) != nil
    }

    /// Extracts the original user command embedded in a Fugue-managed wrapper (both v2 trailing
    /// marker `# fugue-managed-statusline-v2:<b64>` and legacy v1 `--chain-b64 <b64>`).
    static func extractChainedCommand(from managedCommand: String) -> String? {
        let trimmed = managedCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        if let v2Original = extractV2ChainedCommand(from: trimmed) {
            return v2Original
        }
        if trimmed.hasSuffix(marker) {
            return nil
        }
        guard trimmed.hasSuffix(legacyMarkerV1) else { return nil }
        let flag = "--chain-b64 "
        guard let flagRange = trimmed.range(of: flag) else { return nil }
        let tail = trimmed[flagRange.upperBound...]
        let token = tail.prefix { !$0.isWhitespace && $0 != ";" }
        guard !token.isEmpty else { return nil }
        return decodedBase64(token)
    }

    private static func decodedBase64(_ encoded: Substring) -> String? {
        Data(base64Encoded: String(encoded)).flatMap { String(data: $0, encoding: .utf8) }
    }

    private static func extractV2ChainedCommand(from trimmedCommand: String) -> String? {
        guard let markerRange = trimmedCommand.range(of: chainedMarkerPrefix, options: .backwards) else {
            return nil
        }
        if markerRange.lowerBound > trimmedCommand.startIndex {
            let before = trimmedCommand[trimmedCommand.index(before: markerRange.lowerBound)]
            guard before.isWhitespace else { return nil }
        }
        let encoded = trimmedCommand[markerRange.upperBound...]
        guard !encoded.isEmpty,
              encoded.allSatisfy({ !$0.isWhitespace }),
              let decoded = decodedBase64(encoded),
              !decoded.isEmpty else {
            return nil
        }
        return decoded
    }

    func status() -> [AgentState] {
        Self.supportedAgents.compactMap { agent in
            guard let url = settingsURL(for: agent) else { return nil }
            let state: String
            if !FileManager.default.fileExists(atPath: url.path) {
                state = "absent"
            } else if let root = try? readJSON(url) {
                state = statusState(in: root, agent: agent)
            } else {
                state = "unreadable"
            }
            return AgentState(agent: agent, path: url.path, state: state)
        }
    }

    /// Installs (`install: true`) or removes (`install: false`) Fugue's `statusLine` wrapper for
    /// Claude Code and Antigravity. Returns one human-readable line per processed agent.
    func change(install: Bool, agents: [CodingAgent]? = nil) throws -> [String] {
        var lines: [String] = []
        let targetAgents = (agents ?? Self.supportedAgents).filter { Self.supportedAgents.contains($0) }
        for agent in targetAgents {
            guard let url = settingsURL(for: agent) else { continue }
            let exists = FileManager.default.fileExists(atPath: url.path)
            guard exists || (install && context.detected(agent)) else {
                lines.append("\(agent.label): statusLine skipped (not installed)")
                continue
            }
            try checkPath(url)
            var root = try readJSON(url) ?? [:]

            if install {
                if let rawStatusLine = root["statusLine"] {
                    guard var statusLine = rawStatusLine as? [String: Any] else {
                        lines.append("\(agent.label): statusLine skipped (unsupported configuration format)")
                        continue
                    }
                    if isExplicitlyDisabled(statusLine["enabled"]) {
                        lines.append("\(agent.label): statusLine skipped (disabled in settings)")
                        continue
                    }
                    if let type = statusLine["type"] as? String, !type.isEmpty, type != "command" {
                        lines.append("\(agent.label): statusLine skipped (unsupported type '\(type)')")
                        continue
                    }
                    let existingCommand = (statusLine["command"] as? String)?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let originalChain: String?
                    if Self.isManagedCommand(existingCommand) {
                        originalChain = Self.extractChainedCommand(from: existingCommand)
                    } else {
                        originalChain = existingCommand.isEmpty ? nil : existingCommand
                    }
                    let desired = command(for: agent, chainedCommand: originalChain)
                    if existingCommand == desired, (statusLine["type"] as? String) == "command" {
                        lines.append("\(agent.label): statusLine already current (\(url.path))")
                        continue
                    }
                    statusLine["type"] = "command"
                    statusLine["command"] = desired
                    root["statusLine"] = statusLine
                } else {
                    var statusLine: [String: Any] = [
                        "type": "command",
                        "command": command(for: agent, chainedCommand: nil),
                    ]
                    switch agent {
                    case .claude:
                        statusLine["refreshInterval"] = 60
                    case .agy:
                        statusLine["enabled"] = true
                        statusLine["stack_with_default"] = true
                    default:
                        break
                    }
                    root["statusLine"] = statusLine
                }

                try writeJSON(root, to: url, existedBefore: exists)
                lines.append("\(agent.label): statusLine snapshot installed (\(url.path))")
            } else {
                guard var statusLine = root["statusLine"] as? [String: Any],
                      let existingCommand = statusLine["command"] as? String,
                      Self.isManagedCommand(existingCommand) else {
                    lines.append("\(agent.label): statusLine absent (\(url.path))")
                    continue
                }
                if let original = Self.extractChainedCommand(from: existingCommand), !original.isEmpty {
                    statusLine["command"] = original
                    root["statusLine"] = statusLine
                } else {
                    root.removeValue(forKey: "statusLine")
                }
                try writeJSON(root, to: url, existedBefore: exists)
                lines.append("\(agent.label): statusLine snapshot removed (\(url.path))")
            }
        }
        return lines
    }

    // MARK: - Helpers

    private func statusState(in root: [String: Any], agent: CodingAgent) -> String {
        guard let statusLine = root["statusLine"] as? [String: Any],
              let currentCommand = statusLine["command"] as? String,
              Self.isManagedCommand(currentCommand) else {
            return "absent"
        }
        guard (statusLine["type"] as? String) == "command",
              !isExplicitlyDisabled(statusLine["enabled"]) else {
            return "outdated"
        }
        let chain = Self.extractChainedCommand(from: currentCommand)
        return currentCommand == command(for: agent, chainedCommand: chain) ? "current" : "outdated"
    }

    private func isExplicitlyDisabled(_ value: Any?) -> Bool {
        guard let num = value as? NSNumber,
              CFGetTypeID(num) == CFBooleanGetTypeID() else {
            return false
        }
        return !num.boolValue
    }

    private func readJSON(_ url: URL) throws -> [String: Any]? {
        try AgentHookFileStore.readJSONObject(
            at: url,
            invalidObjectMessage: "Agent settings file must contain a JSON object: " + url.path
        )
    }

    private func checkPath(_ url: URL) throws {
        try AgentHookFileStore.validateScopedPath(
            url,
            under: context.root,
            outsideScopeMessage: "Settings path is outside its selected scope"
        )
    }

    private func writeJSON(_ root: [String: Any], to url: URL, existedBefore: Bool) throws {
        let mode: Any = existedBefore
            ? ((try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions]) ?? 0o600)
            : 0o600
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let data = try AgentHookFileStore.encodeJSONObject(
            root,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
        try data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }
}
