import CTerminal
import Darwin
import Foundation
import FugueFoundation
import os

/// Compiles a compile-time static regular expression pattern and fails fast on syntax errors
/// so security-critical DLP redaction, ANSI stripping, and screen-chrome matchers never silently
/// degrade into no-ops.
public func compileStaticRegex(
    _ pattern: String,
    options: NSRegularExpression.Options = []
) -> NSRegularExpression {
    do {
        return try NSRegularExpression(pattern: pattern, options: options)
    } catch {
        preconditionFailure("Invalid static regex pattern \(pattern): \(error)")
    }
}

/// Structured `os.Logger` categories for the coding-agent layer (decoupled from FeishuBridge).
public enum AgentLogger: Sendable {
    private static let subsystem = Bundle.main.bundleIdentifier ?? "com.fugue.app"
    public static let trackA = Logger(subsystem: subsystem, category: "agents.track-a")
}

/// Canonical POSIX shell quoting helpers delegating to `FugueFoundation.POSIXShell`.
public enum AgentShellQuoting: Sendable {
    /// Strict POSIX single-quoting safe for `/bin/sh -c` and all Bourne-compatible shells.
    public static func singleQuoted(_ text: String) -> String {
        POSIXShell.quote(text)
    }

    /// Quotes `text` using ANSI-C `$'...'` when control whitespace (`\n`, `\r`, `\t`) is present,
    /// otherwise standard POSIX single quotes.
    public static func quoted(_ text: String) -> String {
        POSIXShell.quoteANSI(text)
    }

    /// True when `value` consists solely of ASCII shell-safe bare characters (never empty, never leading `=`).
    public static func isBareSafe(_ value: String, allowAtCommaEquals: Bool = false) -> Bool {
        POSIXShell.isBareSafe(value, allowEqualsAndAt: allowAtCommaEquals)
    }

    /// Leaves bare ASCII identifiers (`gpt-6.1-sol`, `vendor/gpt-6-luna`) unquoted while quoting
    /// values containing shell metacharacters such as `[1m]` (`'claude-opus-5-5[1m]'`).
    public static func quotedIfNeeded(_ token: String) -> String {
        POSIXShell.quoteIfNeeded(token)
    }

    /// POSIX-safe quoting for CLI arguments: keeps simple bare tokens unquoted and quotes only
    /// the value portion of `--flag=value` when the flag name is bare-safe.
    public static func quotedArgument(_ value: String) -> String {
        POSIXShell.quoteArgument(value)
    }
}

/// Pure validation and sentinel rules shared between coding-agent CLI launchers and model catalogs.
public enum AgentModelValidation: Sendable {
    public static let defaultModelSentinel = "default"
    public static let customModelSentinel = "__custom__"
    public static let defaultEffortSentinel = "default"
    public static let canonicalAntigravityEffortOrder = [
        "none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"
    ]

    public static func isSafeModelID(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed == value, !trimmed.isEmpty, trimmed.count <= 128, !trimmed.hasPrefix("-") else {
            return false
        }
        return trimmed.unicodeScalars.allSatisfy { scalar in
            CharacterSet.alphanumerics.contains(scalar) || "-._/:+@[]".unicodeScalars.contains(scalar)
        }
    }

    public static func isSafeEffort(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed == value, !trimmed.isEmpty, trimmed.count <= 32, !trimmed.hasPrefix("-") else {
            return false
        }
        return trimmed.unicodeScalars.allSatisfy { scalar in
            CharacterSet.alphanumerics.contains(scalar) || "-_".unicodeScalars.contains(scalar)
        }
    }

    public static func splitAntigravityEmbeddedEffort(_ modelID: String) -> (baseID: String, effort: String)? {
        let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        for effort in canonicalAntigravityEffortOrder {
            let suffix = "-\(effort)"
            if lower.hasSuffix(suffix), trimmed.count > suffix.count {
                let baseEnd = trimmed.index(trimmed.endIndex, offsetBy: -suffix.count)
                let base = String(trimmed[..<baseEnd])
                if isSafeModelID(base) {
                    return (baseID: base, effort: effort)
                }
            }
        }
        return nil
    }

    public static func antigravityModelHasEmbeddedEffort(_ modelID: String) -> Bool {
        splitAntigravityEmbeddedEffort(modelID) != nil
    }
}

// MARK: - Canonical Coding Agent Identity & Metadata

/// Canonical coding agent identity shared across integrations, hooks, Track A transcripts,
/// multi-agent relay, Feishu launcher, and web terminal drawer.
public enum CodingAgent: String, CaseIterable, Codable, Identifiable, Sendable {
    case claude
    case codex
    case traex
    case agy
    case cursor

    private static let pythonVersionRegex: NSRegularExpression = compileStaticRegex("^python[0-9]+(?:\\.[0-9]+)*$")

    public var id: String { rawValue }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let parsed = Self.parse(raw) else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unknown CodingAgent value: \(raw)"
            )
        }
        self = parsed
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var label: String { descriptor.displayName }

    /// Normalizes a process or argv[0] name (`-zsh`, `/usr/bin/python3.12`, `claude --resume`) to its
    /// lowercase canonical command name.
    ///
    /// The file name is cut out of the string. `URL(fileURLWithPath:)` resolves a relative name such
    /// as `claude` against the working directory, a getcwd system call. This runs on the Terminal's
    /// main thread at the end of every synchronized-output frame of an agent's TUI, and under heavy
    /// disk load each call took ~0.4 s (sampled 2026-12-12).
    public static func normalizedProgramName(_ process: String) -> String {
        let first = process.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { $0.isWhitespace })
            .first ?? ""
        var name = first.split(separator: "/").last.map { $0.lowercased() } ?? ""
        while name.hasPrefix("-") { name.removeFirst() }
        if name.hasPrefix("python"),
           pythonVersionRegex.firstMatch(in: name, range: NSRange(location: 0, length: name.utf16.count)) != nil {
            return "python"
        }
        return name
    }

    public static func parse(_ raw: String) -> Self? {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch cleaned {
        case "claude", "claude-code", "claudecode":
            return .claude
        case "codex", "openai-codex":
            return .codex
        case "traex", "trae", "trae-cli", "trae-agent", "trae cli":
            return .traex
        case "agy", "antigravity":
            return .agy
        case "cursor", "cursor-agent", "cursor agent":
            return .cursor
        default:
            return Self(rawValue: cleaned)
        }
    }
}

/// Static display, shell-launch, and session-detection metadata for a single `CodingAgent`.
public struct CodingAgentDescriptor: Sendable {
    public let agent: CodingAgent
    public let displayName: String
    public let launcherOptionLabel: String
    public let relaySymbol: String
    public let iconGlyphID: String?
    public let singleTokenNames: [String]
    public let shellLaunchTokens: [String]
    public let resumePatterns: [String]
    public let displayPrefixes: [String]

    public init(
        agent: CodingAgent,
        displayName: String,
        launcherOptionLabel: String,
        relaySymbol: String,
        iconGlyphID: String?,
        singleTokenNames: [String],
        shellLaunchTokens: [String],
        resumePatterns: [String],
        displayPrefixes: [String]
    ) {
        self.agent = agent
        self.displayName = displayName
        self.launcherOptionLabel = launcherOptionLabel
        self.relaySymbol = relaySymbol
        self.iconGlyphID = iconGlyphID
        self.singleTokenNames = singleTokenNames
        self.shellLaunchTokens = shellLaunchTokens
        self.resumePatterns = resumePatterns
        self.displayPrefixes = displayPrefixes
    }
}

public extension CodingAgent {
    var descriptor: CodingAgentDescriptor {
        switch self {
        case .claude:
            return CodingAgentDescriptor(
                agent: .claude,
                displayName: "Claude Code",
                launcherOptionLabel: "Claude Code",
                relaySymbol: "sparkles",
                iconGlyphID: "claude",
                singleTokenNames: ["claude"],
                shellLaunchTokens: ["claude"],
                resumePatterns: [
                    "claude --resume", "claude -r", "claude --continue", "claude -c"
                ],
                displayPrefixes: ["claude"]
            )
        case .codex:
            return CodingAgentDescriptor(
                agent: .codex,
                displayName: "Codex",
                launcherOptionLabel: "Codex",
                relaySymbol: "terminal",
                iconGlyphID: "codex",
                singleTokenNames: ["codex"],
                shellLaunchTokens: ["codex"],
                resumePatterns: ["codex resume"],
                displayPrefixes: ["codex"]
            )
        case .traex:
            return CodingAgentDescriptor(
                agent: .traex,
                displayName: "TRAE",
                launcherOptionLabel: "TRAE (traex)",
                relaySymbol: "terminal",
                iconGlyphID: "trae",
                singleTokenNames: ["traex", "trae", "trae-cli", "trae-agent"],
                shellLaunchTokens: ["traex", "trae-cli", "trae-agent", "trae"],
                resumePatterns: [
                    "traex resume", "trae resume", "trae-cli resume", "trae-agent resume"
                ],
                displayPrefixes: ["traex", "trae-cli", "trae-agent", "trae"]
            )
        case .agy:
            return CodingAgentDescriptor(
                agent: .agy,
                displayName: "Antigravity",
                launcherOptionLabel: "Antigravity (agy)",
                relaySymbol: "wand.and.stars",
                iconGlyphID: "antigravity",
                singleTokenNames: ["agy", "antigravity"],
                shellLaunchTokens: ["agy", "antigravity"],
                resumePatterns: [
                    "agy --conversation", "agy --resume", "agy resume",
                    "antigravity --conversation", "antigravity --resume", "antigravity resume"
                ],
                displayPrefixes: ["agy", "antigravity"]
            )
        case .cursor:
            return CodingAgentDescriptor(
                agent: .cursor,
                displayName: "Cursor",
                launcherOptionLabel: "Cursor (cursor-agent)",
                relaySymbol: "cursorarrow.rays",
                iconGlyphID: "cursor",
                singleTokenNames: ["cursor-agent"],
                shellLaunchTokens: ["cursor-agent"],
                // `agent` is the same CLI under the shorter name Cursor's installer also links;
                // its bare `agent resume` would match prose ("the agent resumed"), the flag does not.
                resumePatterns: ["cursor-agent --resume", "cursor-agent resume", "agent --resume"],
                displayPrefixes: ["cursor-agent", "cursor"]
            )
        }
    }

    static let allIconGlyphIDs: Set<String> = Set(allCases.compactMap { $0.descriptor.iconGlyphID })
    static let allSingleTokenNames: Set<String> = Set(allCases.flatMap { $0.descriptor.singleTokenNames })
    static let allShellLaunchTokens: [String] = {
        var seen = Set<String>()
        return allCases
            .flatMap { $0.descriptor.shellLaunchTokens }
            .filter { seen.insert($0).inserted }
            .sorted { $0.count > $1.count }
    }()
    static let allResumePatterns: [String] = allCases.flatMap { $0.descriptor.resumePatterns }

    /// Whether a captured terminal command or screen snippet shows an agent resumed from a prior session.
    static func matchesResumedCommand(_ text: String) -> Bool {
        let lower = text.lowercased()
        for pattern in allResumePatterns {
            if lower.contains(pattern) {
                return true
            }
        }
        return false
    }

    /// Friendly agent display name matching a program name or title prefix (e.g. `"cursor-agent"` -> `"Cursor"`).
    static func displayName(matchingPrefix rawName: String) -> String? {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()
        for agent in allCases {
            for prefix in agent.descriptor.displayPrefixes {
                if lower == prefix || lower.hasPrefix(prefix + " ") || lower.hasPrefix(prefix + "-") || lower.hasPrefix(prefix + "/") {
                    return agent.descriptor.displayName
                }
            }
        }
        if let exactMatch = exact(programName: trimmed) {
            return exactMatch.descriptor.displayName
        }
        return nil
    }

    /// The agent a pane's foreground program is. `programName` is what `TerminalPane` reports
    /// (`ProgramIconCatalog.programName`), so Cursor's `node` launcher already reads `cursor-agent`.
    static func detect(programName: String) -> CodingAgent? {
        if let exact = exact(programName: programName) { return exact }
        // Wrappers and paths (`claude-wrapper`, `~/.antigravity/bin/agy`) keep the looser match the
        // per-feature checks used before.
        let lower = programName.lowercased()
        if lower.contains("claude") { return .claude }
        if lower.contains("codex") { return .codex }
        if isTraexText(lower) { return .traex }
        if lower == "agy" || lower.contains("antigravity") || lower.hasSuffix("/agy") { return .agy }
        return nil
    }

    /// The agent whose own command name `programName` is, with no looser matching.
    static func exact(programName: String) -> CodingAgent? {
        switch CodingAgent.normalizedProgramName(programName) {
        case "claude": return .claude
        case "codex": return .codex
        case "traex", "trae", "trae-cli", "trae-agent": return .traex
        case "agy", "antigravity": return .agy
        case "cursor-agent": return .cursor
        default: return nil
        }
    }

    /// The agent named by free text: a pane label, title or agent heading (`Claude Code`, `codex`,
    /// `TRAE CLI · repo`, `Cursor`). Looser than `detect(programName:)`.
    static func detect(text: String) -> CodingAgent? {
        let lower = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return nil }
        if lower.contains("claude") { return .claude }
        if lower.contains("codex") { return .codex }
        if isTraexText(lower) { return .traex }
        if lower == "agy" || lower.hasPrefix("agy ") || lower.contains("antigravity") || lower.hasSuffix("/agy") { return .agy }
        if lower.contains("cursor") { return .cursor }
        return nil
    }

    /// TRAE's CLI goes by `traex`, `trae-cli` and `trae-agent`, and titles itself `TRAE CLI · …`.
    static func isTraexText(_ lower: String) -> Bool {
        lower.contains("traex")
            || lower.contains("trae-cli")
            || lower.contains("trae-agent")
            || lower == "trae"
            || lower.hasPrefix("trae ")
            || lower.hasPrefix("trae ·")
            || lower.contains("/trae")
    }

    var adapter: CodingAgentAdapter { AgentRegistry.adapter(for: self) }

    // MARK: - Unified Shell Quoting & Launch Command Line

    static func shellQuoted(_ text: String) -> String {
        AgentShellQuoting.quoted(text)
    }

    /// Strict POSIX single-quoting suitable for paths inside shell command substitutions.
    static func shellSingleQuoted(_ text: String) -> String {
        AgentShellQuoting.singleQuoted(text)
    }

    /// Shell expression expanding to the contents of `filePath` as a single POSIX argument.
    /// Calls `/bin/cat` directly to bypass interactive shell aliases such as `alias cat=bat`.
    static func promptFileShellExpression(path filePath: String) -> String {
        "\"$(/bin/cat \(Self.shellSingleQuoted(filePath)))\""
    }

    /// Leaves bare ASCII identifiers (`gpt-6.1-sol`, `vendor/gpt-6-luna`) unquoted while single-quoting
    /// values containing shell glob metacharacters such as `[1m]` (`'claude-opus-5-5[1m]'`).
    static func shellQuotedIfNeeded(_ token: String) -> String {
        AgentShellQuoting.quotedIfNeeded(token)
    }

    /// The first prompt as this agent's command line carries it, from the trimmed text, so that it
    /// is only ever the prompt. fugue-server's rule (`agent_launch::command::prompt_argument`):
    /// - Claude Code and Cursor (commander) run one of their commands for a lone word that names
    ///   one, also after `--` (`claude -- update`); Codex and TRAE get the same: a one-word prompt
    ///   gets a trailing space, which names no command.
    func promptArgument(_ trimmed: String) -> String {
        let bareWord = !trimmed.isEmpty && trimmed.unicodeScalars.allSatisfy({
            ($0.isASCII && CharacterSet.alphanumerics.contains($0)) || $0 == "-" || $0 == "_" || $0 == "."
        })
        switch self {
        case .claude, .cursor, .codex, .traex: return bareWord ? trimmed + " " : trimmed
        case .agy: return trimmed
        }
    }

    /// Canonical CLI invocation line shared by agent launchers and Multi-Agent Relay.
    /// When `promptFilePath` is provided and non-empty, passes the prompt via `"$(/bin/cat '<path>')"`
    /// so the typed shell command remains short and avoids macOS canonical-mode `MAX_CANON` truncation.
    func buildLaunchCommandLine(
        model: String? = nil,
        effort: String? = nil,
        fastMode: Bool = false,
        initialPrompt: String? = nil,
        promptFilePath: String? = nil
    ) -> String {
        let trimmedModel = (model ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let validModel: String? = (
            trimmedModel.isEmpty ||
            trimmedModel == AgentModelValidation.defaultModelSentinel ||
            trimmedModel == AgentModelValidation.customModelSentinel ||
            !AgentModelValidation.isSafeModelID(trimmedModel)
        ) ? nil : trimmedModel

        let trimmedEffort = (effort ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let validEffort: String? = (
            trimmedEffort.isEmpty ||
            trimmedEffort == AgentModelValidation.defaultEffortSentinel ||
            !AgentModelValidation.isSafeEffort(trimmedEffort)
        ) ? nil : trimmedEffort

        let promptShellArg: String?
        if let promptFilePath, !promptFilePath.isEmpty {
            promptShellArg = Self.promptFileShellExpression(path: promptFilePath)
        } else {
            let trimmedPrompt = (initialPrompt ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            promptShellArg = trimmedPrompt.isEmpty ? nil : Self.shellQuoted(promptArgument(trimmedPrompt))
        }
        let primaryExecutable = integration.executables[0]

        switch self {
        case .codex, .traex:
            var parts = [primaryExecutable]
            if let m = validModel {
                parts += ["-m", Self.shellQuotedIfNeeded(m)]
            }
            if let e = validEffort {
                parts += ["-c", Self.shellQuoted("model_reasoning_effort=\"\(e)\"")]
            }
            if fastMode {
                parts += ["-c", Self.shellQuoted("service_tier=\"priority\"")]
            }
            // After `--`: never an option or the value of `-i <FILE>...`, never a subcommand.
            if let promptShellArg {
                parts += ["--", promptShellArg]
            }
            return parts.joined(separator: " ")

        case .claude:
            var parts = ["claude"]
            if let m = validModel {
                parts += ["--model", Self.shellQuotedIfNeeded(m)]
            }
            if let e = validEffort {
                parts += ["--effort", Self.shellQuotedIfNeeded(e)]
            }
            if fastMode {
                parts += ["--settings", Self.shellQuoted("{\"fastMode\":true}")]
            }
            if let promptShellArg {
                parts += ["--", promptShellArg]
            }
            return parts.joined(separator: " ")

        case .agy:
            var parts = ["agy"]
            if let m = validModel {
                parts += ["--model", Self.shellQuotedIfNeeded(m)]
            }
            if let e = validEffort,
               !(validModel.map(AgentModelValidation.antigravityModelHasEmbeddedEffort) ?? false) {
                parts += ["--effort", Self.shellQuotedIfNeeded(e)]
            }
            if let promptShellArg {
                parts += ["-i", promptShellArg]
            }
            return parts.joined(separator: " ")

        case .cursor:
            // Cursor names reasoning effort and speed in the model ID (`gpt-5.3-codex-high`,
            // `grok-4.7-low-fast`), so the model is the only setting.
            var parts = ["cursor-agent"]
            if let m = validModel {
                parts += ["--model", Self.shellQuotedIfNeeded(m)]
            }
            if let promptShellArg {
                parts += ["--", promptShellArg]
            }
            return parts.joined(separator: " ")
        }
    }
}

// MARK: - Shared Executable & Hook File Helpers

/// Shared executable discovery and fingerprinting used by agent integrations, launcher, and drawer.
public enum AgentExecutableLocator: Sendable {
    public static func searchPath(from existingPath: String? = ProcessInfo.processInfo.environment["PATH"]) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var entries: [String] = [
            "\(home)/.gemini/antigravity-cli/bin",
            "\(home)/.antigravity/bin",
            "\(home)/.bun/bin",
            "\(home)/.local/bin",
            "\(home)/.cargo/bin"
        ]

        let nvmVersionsDir = "\(home)/.nvm/versions/node"
        if let versions = try? FileManager.default.contentsOfDirectory(atPath: nvmVersionsDir) {
            let sorted = versions.sorted { lhs, rhs in
                lhs.compare(rhs, options: .numeric) == .orderedDescending
            }
            for version in sorted {
                entries.append("\(nvmVersionsDir)/\(version)/bin")
            }
        }

        entries += [
            "\(home)/Library/pnpm",
            "/opt/homebrew/bin",
            "/opt/homebrew/sbin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin"
        ]
        if let existingPath, !existingPath.isEmpty {
            entries += existingPath.split(separator: ":").map(String.init)
        }

        var seen = Set<String>()
        return entries.filter { !$0.isEmpty && seen.insert($0).inserted }.joined(separator: ":")
    }

    public static func resolveExecutable(_ name: String, searchPath: String) -> String? {
        if name.contains("/") {
            return FileManager.default.isExecutableFile(atPath: name) ? name : nil
        }
        for dir in searchPath.split(separator: ":") {
            let candidate = "\(dir)/\(name)"
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    public static func executableFingerprint(_ name: String, searchPath: String? = nil) -> String? {
        let resolvedSearchPath = searchPath ?? Self.searchPath()
        guard let rawPath = resolveExecutable(name, searchPath: resolvedSearchPath) else {
            return nil
        }
        let resolvedPath = URL(fileURLWithPath: rawPath).resolvingSymlinksInPath().path
        let fm = FileManager.default
        let targetAttrs = try? fm.attributesOfItem(atPath: resolvedPath)
        let linkAttrs = (resolvedPath == rawPath) ? targetAttrs : (try? fm.attributesOfItem(atPath: rawPath))
        let targetMtime = Int64(((targetAttrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0) * 1000)
        let linkMtime = Int64(((linkAttrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0) * 1000)
        let size = (targetAttrs?[.size] as? NSNumber)?.uint64Value ?? 0
        return "\(resolvedPath)|\(targetMtime)|\(linkMtime)|\(size)"
    }

    public static func isAgentInstalled(
        _ agent: CodingAgent,
        in root: URL,
        project: Bool,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        let spec = agent.integration
        if spec.detectionPaths(project: project).contains(where: {
            FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path)
        }) {
            return true
        }
        let pathValue = environment["PATH"] ?? ""
        return pathValue.split(separator: ":").contains { dir in
            spec.executables.contains {
                FileManager.default.isExecutableFile(atPath: String(dir) + "/" + $0)
            }
        }
    }
}

// MARK: - Step Reduction Helper

public enum AgentTranscriptStepReduction: Sendable {
    private static let preferredToolInputKeys = [
        "command", "cmd", "CommandLine", "file_path", "path", "Path", "pattern", "query"
    ]

    public static func reduceToolInput(_ input: [String: Any]?) -> [String: Any]? {
        guard let input, !input.isEmpty else { return nil }
        var kept: [String: Any] = [:]
        for key in preferredToolInputKeys {
            if let value = input[key] as? String {
                kept[key] = value
            }
        }
        // Preserve `AgentVirtualScreenBuilder.detail` fallback (first sorted non-empty String value)
        // when `summarizeToolInput` does not produce a non-empty summary.
        if AgentTranscriptExtractor.summarizeToolInput(name: "", input: kept).isEmpty {
            for key in input.keys.sorted() {
                if let value = input[key] as? String,
                   !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    kept[key] = AgentTranscriptExtractor.truncateInline(value, maxLength: 120)
                    break
                }
            }
        }
        return kept.isEmpty ? nil : kept
    }
}

// MARK: - Adapter

/// Where an agent's own record of the session running in a pane lives, found from that pane's process.
public struct AgentSessionLocation: Equatable, Sendable {
    public let agent: CodingAgent
    /// The agent's own conversation/thread/chat ID.
    public let sessionID: String
    public let url: URL

    public init(agent: CodingAgent, sessionID: String, url: URL) {
        self.agent = agent
        self.sessionID = sessionID
        self.url = url
    }

    /// Stable while the same conversation runs; changes on `/resume` of another one.
    public var identityKey: String { agent.rawValue + ":" + sessionID }
}

public enum AgentTranscriptStorage: Sendable {
    /// An append-only `.jsonl` log, tailed incrementally.
    case jsonLines
    /// Cursor's content-addressed SQLite chat store (`CursorChatStoreReader`).
    case cursorChatStore
}

/// Everything Fugue knows about one coding agent's own files. Bridge, relay and session tracking go
/// through this instead of checking agent names themselves; adding an agent means adding an adapter.
public protocol CodingAgentAdapter: Sendable {
    var agent: CodingAgent { get }

    /// The record of the session the pane's process (or its foreground group) is running, or nil when
    /// the agent keeps none Fugue can read.
    func locateSession(pid: Int32, foregroundGroup: Int32, homeDirectory: URL) -> AgentSessionLocation?
    /// The agent's own title/name for the conversation at `location`, or nil when unavailable.
    func sessionTitle(for location: AgentSessionLocation) -> String?
    var transcriptStorage: AgentTranscriptStorage { get }
    /// Strips bulky unused fields from a raw transcript step; returns nil for steps never rendered or summarized.
    func reduceStep(_ step: [String: Any]) -> [String: Any]?
    /// Whether a record step is a prompt the user typed (turn boundaries for trimming and summaries).
    func isUserTurnStart(_ step: [String: Any]) -> Bool
    /// The record as the agent-style virtual screen (`> prompt`, reply text, `● Tool(…)`).
    func render(_ steps: [[String: Any]]) -> [String]
    /// The record as the agent-style virtual screen, optionally including thinking/reasoning summaries.
    func render(_ steps: [[String: Any]], includeThinking: Bool) -> [String]
    /// Renders the virtual screen together with exact user-turn line indices and byte offsets.
    func renderWithTurnBoundaries(
        _ steps: [[String: Any]],
        includeThinking: Bool
    ) -> (lines: [String], turnLineIndices: [Int], turnByteOffsets: [UInt64])
    /// The latest turn's prompt, reply, tools and whether it is still running.
    func summarizeLatestTurn(_ steps: [[String: Any]], fileAgeSeconds: TimeInterval) -> AgentTrackATranscript?
    /// What the agent's TUI draws around the conversation, for the screen fallback.
    var screenChrome: AgentScreenChrome { get }
}

public extension CodingAgentAdapter {
    var transcriptStorage: AgentTranscriptStorage { .jsonLines }
    var screenChrome: AgentScreenChrome { AgentScreenChrome() }
    func sessionTitle(for location: AgentSessionLocation) -> String? { nil }
    func reduceStep(_ step: [String: Any]) -> [String: Any]? { step }
    func render(_ steps: [[String: Any]], includeThinking: Bool) -> [String] { render(steps) }

    func renderWithTurnBoundaries(
        _ steps: [[String: Any]],
        includeThinking: Bool
    ) -> (lines: [String], turnLineIndices: [Int], turnByteOffsets: [UInt64]) {
        (render(steps, includeThinking: includeThinking), [], [])
    }

    /// The last `maxTurns` user turns of `steps`, rendered.
    func renderVirtualScreen(
        steps: [[String: Any]],
        maxTurns: Int = AgentTranscriptReading.defaultMaxTurns,
        includeThinking: Bool = false
    ) -> [String] {
        renderVirtualScreenWithTurnBoundaries(steps: steps, maxTurns: maxTurns, includeThinking: includeThinking).lines
    }

    /// The last `maxTurns` user turns of `steps`, rendered together with each turn's exact line
    /// index and starting byte offset (aligned 1:1 from `AgentVirtualScreenBuilder`).
    func renderVirtualScreenWithTurnBoundaries(
        steps: [[String: Any]],
        maxTurns: Int = AgentTranscriptReading.defaultMaxTurns,
        includeThinking: Bool = false
    ) -> (lines: [String], turnLineIndices: [Int], turnByteOffsets: [UInt64]) {
        let turnStarts = steps.indices.filter { isUserTurnStart(steps[$0]) }
        let firstIndex = turnStarts.count > maxTurns ? turnStarts[turnStarts.count - maxTurns] : 0
        return renderWithTurnBoundaries(Array(steps[firstIndex...]), includeThinking: includeThinking)
    }
}

public enum AgentRegistry: Sendable {
    private static let claude = ClaudeAgentAdapter()
    private static let codex = CodexAgentAdapter(agent: .codex)
    private static let traex = CodexAgentAdapter(agent: .traex)
    private static let agy = AntigravityAgentAdapter()
    private static let cursor = CursorAgentAdapter()

    public static func adapter(for agent: CodingAgent) -> CodingAgentAdapter {
        switch agent {
        case .claude: return claude
        case .codex: return codex
        case .traex: return traex
        case .agy: return agy
        case .cursor: return cursor
        }
    }

    /// The record of the agent running in a pane. Claude Code is tried for any program, because it
    /// registers every session by pid and can run under a wrapper or a versioned binary name.
    public static func locateSession(
        programName: String,
        pid: Int32,
        foregroundGroup: Int32,
        homeDirectory: URL = FuguePaths.effectiveHomeDirectoryURL()
    ) -> AgentSessionLocation? {
        if let claude = adapter(for: .claude).locateSession(pid: pid, foregroundGroup: foregroundGroup, homeDirectory: homeDirectory) {
            return claude
        }
        guard let agent = CodingAgent.detect(programName: programName), agent != .claude else { return nil }
        return adapter(for: agent).locateSession(pid: pid, foregroundGroup: foregroundGroup, homeDirectory: homeDirectory)
    }

    public static func sessionTitle(for location: AgentSessionLocation) -> String? {
        adapter(for: location.agent).sessionTitle(for: location)
    }

    /// Invalidates per-process open-descriptor session caches (Antigravity / Codex / TRAE) so
    /// `/clear` or `/resume` immediately observes the new session instead of waiting for the 12s TTL.
    public static func invalidateSessionLocationCaches(pid: Int32, foregroundGroup: Int32) {
        AntigravityTitleResolver.shared.invalidateFDCache(forProcess: pid, foregroundGroup: foregroundGroup)
        CodexTitleResolver.shared.invalidateFDCache(forProcess: pid, foregroundGroup: foregroundGroup)
    }

    /// Returns the live session identity key (e.g. `agy:<conversation_id>`, `codex:<thread_id>`)
    /// directly from open process descriptors even before a brand-new session writes its first
    /// transcript file, so desktop `/clear` can reset stale Track A state immediately.
    public static func activeSessionIdentityKey(
        programName: String,
        pid: Int32,
        foregroundGroup: Int32,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> String? {
        guard let agent = CodingAgent.detect(programName: programName) else { return nil }
        switch agent {
        case .agy:
            for candidate in [pid, foregroundGroup] where candidate > 0 {
                if let loc = AntigravityTitleResolver.shared.conversationLocation(forProcess: candidate),
                   !loc.conversationID.isEmpty {
                    return "\(CodingAgent.agy.rawValue):\(loc.conversationID)"
                }
            }
            return nil
        case .codex, .traex:
            // Use the exact same `fallbackDirectory` as `CodexAgentAdapter.locateSession` so both
            // calls share the same `CodexTitleResolver.fdCache` slot and never double-scan FDs when
            // the rollout file is missing.
            let fallbackDirectory = (agent == .traex ? CodexTitleResolver.defaultTraexDataDirectory() : nil)
                ?? homeDirectory.appendingPathComponent(".codex", isDirectory: true)
            if let loc = CodexTitleResolver.shared.resolvedThreadLocation(
                forProcess: pid,
                foregroundGroup: foregroundGroup,
                defaultDirectory: fallbackDirectory
            ), !loc.threadID.isEmpty {
                return "\(agent.rawValue):\(loc.threadID)"
            }
            return nil
        default:
            return nil
        }
    }
}

// MARK: - A process's own environment

/// The environment a process was started with, as the kernel keeps it (`KERN_PROCARGS2`: the
/// executable path, the arguments, then the environment). What the process got at `exec`; a later
/// `setenv` in it is not seen. Claude Code keeps its sessions where its own `CLAUDE_CONFIG_DIR`
/// says, which a wrapper or an inline assignment sets for that process alone.
public enum ProcessEnvironment {
    /// Process `pid`'s environment, or nil when it cannot be read: another user's process, one
    /// that has ended, or one of Apple's platform binaries (`/bin/zsh`), whose environment macOS
    /// withholds.
    public static func read(pid: Int32) -> [String: String]? {
        guard pid > 0 else { return nil }
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return nil }
        return parse(procargs2: Array(buffer.prefix(size)))
    }

    /// The environment strings of a `KERN_PROCARGS2` buffer: after its `argc` arguments, up to the
    /// first empty string (then come NUL padding and the kernel's own `key=value` strings). The
    /// first of a repeated name wins, as `getenv` reads it. Nil when the buffer has no such layout
    /// or ends with the arguments (withheld, so unknown rather than empty).
    public static func parse(procargs2 buffer: [UInt8]) -> [String: String]? {
        guard buffer.count >= 4 else { return nil }
        let argc = max(0, Int(buffer.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }))
        var index = 4
        while index < buffer.count, buffer[index] != 0 { index += 1 } // the executable path
        guard index < buffer.count else { return nil }
        while index < buffer.count, buffer[index] == 0 { index += 1 } // its padding
        var skipped = 0
        while skipped < argc, index < buffer.count {
            while index < buffer.count, buffer[index] != 0 { index += 1 }
            index += 1
            skipped += 1
        }
        guard skipped == argc, index < buffer.count,
              buffer[index...].contains(where: { $0 != 0 }) else { return nil }
        var environment: [String: String] = [:]
        while index < buffer.count, buffer[index] != 0 {
            let start = index
            while index < buffer.count, buffer[index] != 0 { index += 1 }
            let entry = String(decoding: buffer[start..<index], as: UTF8.self)
            if let equals = entry.firstIndex(of: "="), equals != entry.startIndex {
                let name = String(entry[..<equals])
                if environment[name] == nil {
                    environment[name] = String(entry[entry.index(after: equals)...])
                }
            }
            index += 1
        }
        return environment
    }
}

// MARK: - Claude Code: `<CLAUDE_CONFIG_DIR or ~/.claude>/projects/<encoded cwd>/<sessionId>.jsonl`

public struct ClaudeAgentAdapter: CodingAgentAdapter {
    public var agent: CodingAgent { .claude }
    public var screenChrome: AgentScreenChrome { .claude }
    private let environmentOverride: [String: String]?
    private let processEnvironment: @Sendable (Int32) -> [String: String]?

    /// `environment`: the app's own, used only for a process whose environment cannot be read.
    /// `processEnvironment`: reads a process's own environment (`ProcessEnvironment.read`; tests
    /// give their own).
    public init(
        environment: [String: String]? = nil,
        processEnvironment: (@Sendable (Int32) -> [String: String]?)? = nil
    ) {
        self.environmentOverride = environment
        self.processEnvironment = processEnvironment ?? { ProcessEnvironment.read(pid: $0) }
    }

    private var effectiveEnvironment: [String: String] {
        environmentOverride ?? ProcessInfo.processInfo.environment
    }

    /// Resolves Claude Code's config directory, respecting `CLAUDE_CONFIG_DIR` when configured
    /// and falling back to `<homeDirectory>/.claude`.
    public static func configDirectories(
        homeDirectory: URL,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [URL] {
        let defaultDir = homeDirectory.appendingPathComponent(".claude", isDirectory: true).standardizedFileURL
        guard let raw = environment["CLAUDE_CONFIG_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return [defaultDir]
        }
        let customDir: URL
        if raw == "~" {
            customDir = homeDirectory.standardizedFileURL
        } else if raw.hasPrefix("~/") {
            customDir = homeDirectory.appendingPathComponent(String(raw.dropFirst(2)), isDirectory: true).standardizedFileURL
        } else if raw.hasPrefix("/") {
            customDir = URL(fileURLWithPath: raw, isDirectory: true).standardizedFileURL
        } else {
            customDir = homeDirectory.appendingPathComponent(raw, isDirectory: true).standardizedFileURL
        }
        if customDir.path == defaultDir.path {
            return [customDir]
        }
        return [customDir, defaultDir]
    }

    /// The config folders process `pid`'s registration can be in: its own only, from its own
    /// environment (`CLAUDE_CONFIG_DIR=/elsewhere claude` registers there, never in `~/.claude`;
    /// a registration for its pid elsewhere is another, ended process's). When its environment
    /// cannot be read, the app's `CLAUDE_CONFIG_DIR` and `~/.claude`.
    public func configDirectories(forProcess pid: Int32, homeDirectory: URL) -> [URL] {
        if let own = processEnvironment(pid) {
            return Array(Self.configDirectories(homeDirectory: homeDirectory, environment: own).prefix(1))
        }
        return Self.configDirectories(homeDirectory: homeDirectory, environment: effectiveEnvironment)
    }

    /// Claude Code registers every running session as `<configDir>/sessions/<pid>.json`, in its
    /// process's own config folder (`configDirectories(forProcess:)`).
    /// When Claude re-spawns a child binary in the same foreground group (for example `--resume`
    /// spawning a versioned child process) or runs under a local wrapper script, the registration
    /// file belongs to a child PID inside `foregroundGroup` rather than the group leader itself,
    /// so we also scan surviving members of `foregroundGroup`.
    public func locateSession(pid: Int32, foregroundGroup: Int32, homeDirectory: URL) -> AgentSessionLocation? {
        guard pid > 0 || foregroundGroup > 0 else { return nil }
        for candidate in Self.processGroupPIDs(pid: pid, foregroundGroup: foregroundGroup) {
            guard candidate > 0, kill(candidate, 0) == 0 else { continue }
            for configDir in configDirectories(forProcess: candidate, homeDirectory: homeDirectory) {
                if let located = Self.registeredSession(pid: candidate, configDir: configDir) {
                    return located
                }
            }
        }
        return nil
    }

    /// `foregroundGroup`, `pid`, then the group's other members (`tc_process_group_foreach_pid`).
    private static func processGroupPIDs(pid: Int32, foregroundGroup: Int32) -> [Int32] {
        final class Collector { var pids: [Int32] = [] }
        let collector = Collector()
        _ = tc_process_group_foreach_pid(pid, foregroundGroup, { candidatePID, rawCtx in
            guard let rawCtx else { return true }
            let box = Unmanaged<Collector>.fromOpaque(rawCtx).takeUnretainedValue()
            if !box.pids.contains(candidatePID) { box.pids.append(candidatePID) }
            return false
        }, Unmanaged.passUnretained(collector).toOpaque())
        return collector.pids
    }

    /// The session `<configDir>/sessions/<pid>.json` names, when its log exists.
    private static func registeredSession(pid: Int32, configDir: URL) -> AgentSessionLocation? {
        let registration = configDir
            .appendingPathComponent("sessions", isDirectory: true)
            .appendingPathComponent("\(pid).json")
        guard let data = try? Data(contentsOf: registration),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let sessionID = object["sessionId"] as? String, !sessionID.isEmpty,
              let cwd = object["cwd"] as? String, !cwd.isEmpty else {
            return nil
        }
        for directory in projectDirectories(cwd: cwd, configDirectory: configDir) {
            let file = directory.appendingPathComponent("\(sessionID).jsonl")
            if FileManager.default.fileExists(atPath: file.path) {
                return AgentSessionLocation(agent: .claude, sessionID: sessionID, url: file)
            }
        }
        return nil
    }

    public func reduceStep(_ step: [String: Any]) -> [String: Any]? {
        guard let type = step["type"] as? String else { return nil }
        switch type {
        case "user":
            if ClaudeTranscriptRenderer.isSyntheticCompactionStep(step) {
                return nil
            }
            if step["toolUseResult"] != nil {
                return ["type": "user", "toolUseResult": true]
            }
            if let message = step["message"] as? [String: Any],
               let blocks = message["content"] as? [[String: Any]],
               blocks.contains(where: { ($0["type"] as? String) == "tool_result" }) {
                return ["type": "user", "toolUseResult": true]
            }
            var out: [String: Any] = ["type": "user"]
            if let isSidechain = step["isSidechain"] as? Bool { out["isSidechain"] = isSidechain }
            if let isMeta = step["isMeta"] as? Bool { out["isMeta"] = isMeta }
            if let message = step["message"] as? [String: Any] {
                if let contentStr = message["content"] as? String {
                    out["message"] = ["content": contentStr]
                } else if let blocks = message["content"] as? [[String: Any]] {
                    let reducedBlocks: [[String: Any]] = blocks.compactMap { block in
                        guard (block["type"] as? String) == "text",
                              let text = block["text"] as? String else { return nil }
                        return ["type": "text", "text": text]
                    }
                    out["message"] = ["content": reducedBlocks]
                }
            }
            return out

        case "assistant":
            var out: [String: Any] = ["type": "assistant"]
            if let isSidechain = step["isSidechain"] as? Bool { out["isSidechain"] = isSidechain }
            if let message = step["message"] as? [String: Any] {
                var reducedMsg: [String: Any] = [:]
                if let stopReason = message["stop_reason"] as? String {
                    reducedMsg["stop_reason"] = stopReason
                }
                if let model = message["model"] as? String, !model.isEmpty {
                    reducedMsg["model"] = model
                }
                if let rawUsage = message["usage"] as? [String: Any] {
                    var reducedUsage: [String: Any] = [:]
                    for key in ["input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens", "output_tokens"] {
                        if let value = rawUsage[key] as? NSNumber {
                            reducedUsage[key] = value
                        }
                    }
                    if !reducedUsage.isEmpty {
                        reducedMsg["usage"] = reducedUsage
                    }
                }
                if let blocks = message["content"] as? [[String: Any]] {
                    let reducedBlocks: [[String: Any]] = blocks.compactMap { block in
                        guard let blockType = block["type"] as? String else { return nil }
                        switch blockType {
                        case "text":
                            return ["type": "text", "text": (block["text"] as? String) ?? ""]
                        case "thinking":
                            guard let thinking = block["thinking"] as? String else { return nil }
                            let trimmed = thinking.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !trimmed.isEmpty else { return nil }
                            let summary = AntigravityTranscriptRenderer.thinkingSummary(from: trimmed)
                                ?? AgentTranscriptExtractor.truncateInline(trimmed, maxLength: 180)
                            return [
                                "type": "thinking",
                                "thinking": summary
                            ]
                        case "tool_use":
                            var reduced: [String: Any] = ["type": "tool_use"]
                            if let name = block["name"] as? String { reduced["name"] = name }
                            if let input = AgentTranscriptStepReduction.reduceToolInput(block["input"] as? [String: Any]) {
                                reduced["input"] = input
                            }
                            return reduced
                        default:
                            return nil
                        }
                    }
                    reducedMsg["content"] = reducedBlocks
                }
                out["message"] = reducedMsg
            }
            return out

        case "result":
            return ["type": "result"]

        case "system":
            if let subtype = step["subtype"] as? String,
               subtype == "turn_duration" || subtype == "stop_hook_summary" {
                var out: [String: Any] = ["type": "system", "subtype": subtype]
                if let durationMs = step["durationMs"] as? NSNumber {
                    out["durationMs"] = durationMs
                }
                return out
            }
            return nil

        default:
            return nil
        }
    }

    public func isUserTurnStart(_ step: [String: Any]) -> Bool { ClaudeTranscriptRenderer.promptText(step) != nil }
    public func render(_ steps: [[String: Any]]) -> [String] { ClaudeTranscriptRenderer.render(steps) }
    public func render(_ steps: [[String: Any]], includeThinking: Bool) -> [String] {
        ClaudeTranscriptRenderer.render(steps, includeThinking: includeThinking)
    }
    public func renderWithTurnBoundaries(
        _ steps: [[String: Any]],
        includeThinking: Bool
    ) -> (lines: [String], turnLineIndices: [Int], turnByteOffsets: [UInt64]) {
        ClaudeTranscriptRenderer.renderWithTurnBoundaries(steps, includeThinking: includeThinking)
    }
    public func summarizeLatestTurn(_ steps: [[String: Any]], fileAgeSeconds: TimeInterval) -> AgentTrackATranscript? {
        AgentTranscriptExtractor.summarizeClaude(steps, fileAgeSeconds: fileAgeSeconds)
    }

    /// Reads the newest session title from a Claude Code transcript (`custom-title` > `ai-title` >
    /// `summary`), bounded to at most 64 KB from the tail (and 16 KB from the head when larger).
    public func sessionTitle(for location: AgentSessionLocation) -> String? {
        guard location.agent == .claude else { return nil }
        return Self.readTranscriptSessionTitle(at: location.url)
    }

    private static let titleTailReadLimit: UInt64 = 65_536
    private static let titleHeadReadLimit: Int = 16_384

    static func readTranscriptSessionTitle(at url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let fileSize = (try? handle.seekToEnd()) ?? 0
        guard fileSize > 0 else { return nil }

        let tailOffset = fileSize > titleTailReadLimit ? (fileSize - titleTailReadLimit) : 0
        try? handle.seek(toOffset: tailOffset)
        let tailData = (try? handle.read(upToCount: Int(min(fileSize - tailOffset, titleTailReadLimit)))) ?? Data()
        if let found = extractTitleFromJSONLines(tailData, dropLeadingPartialLine: tailOffset > 0) {
            return found
        }
        guard tailOffset > 0 else { return nil }
        try? handle.seek(toOffset: 0)
        let headData = (try? handle.read(upToCount: titleHeadReadLimit)) ?? Data()
        return extractTitleFromJSONLines(headData, dropLeadingPartialLine: false)
    }

    private static func extractTitleFromJSONLines(_ data: Data, dropLeadingPartialLine: Bool) -> String? {
        guard !data.isEmpty, var text = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self) as String? else {
            return nil
        }
        if dropLeadingPartialLine, let newline = text.firstIndex(of: "\n") {
            text = String(text[text.index(after: newline)...])
        }
        var latestAITitle: String?
        var latestSummary: String?
        for rawLine in text.split(separator: "\n").reversed() {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty,
                  line.contains("custom-title") || line.contains("ai-title") || line.contains("\"summary\"") else {
                continue
            }
            guard let lineData = line.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any],
                  let type = obj["type"] as? String else {
                continue
            }
            switch type {
            case "custom-title":
                if let raw = obj["customTitle"] as? String,
                   let clean = AgentTitleNormalizer.normalizedSingleLineTitle(raw, maxLength: 120) {
                    return clean
                }
            case "ai-title":
                if latestAITitle == nil,
                   let raw = (obj["aiTitle"] as? String) ?? (obj["title"] as? String),
                   let clean = AgentTitleNormalizer.normalizedSingleLineTitle(raw, maxLength: 120) {
                    latestAITitle = clean
                }
            case "summary":
                if latestSummary == nil,
                   let raw = obj["summary"] as? String,
                   let clean = AgentTitleNormalizer.normalizedSingleLineTitle(raw, maxLength: 120) {
                    latestSummary = clean
                }
            default:
                continue
            }
        }
        return latestAITitle ?? latestSummary
    }

    /// Candidate `<configDir>/projects/<encoded cwd>` directories.
    /// Claude Code encodes every non-ASCII-alphanumeric character (`/`, `.`, `_`, spaces, etc.)
    /// as `-` (matching JS `/[^a-zA-Z0-9]/g`); legacy `/`+`.` and `/`-only encodings and symlink-resolved
    /// paths are included as deduplicated fallbacks.
    public static func projectDirectories(cwd: String, configDirectory: URL) -> [URL] {
        let projectsRoot = configDirectory.appendingPathComponent("projects")
        let standardized = URL(fileURLWithPath: cwd).standardizedFileURL.path
        let resolved = URL(fileURLWithPath: cwd).resolvingSymlinksInPath().standardizedFileURL.path
        let rawPaths = resolved == standardized ? [standardized] : [standardized, resolved]

        var seen = Set<String>()
        var directories: [URL] = []

        func appendCandidate(_ name: String) {
            guard !name.isEmpty else { return }
            let url = projectsRoot.appendingPathComponent(name)
            if seen.insert(url.path).inserted {
                directories.append(url)
            }
        }

        for path in rawPaths {
            let encodedAlnum = String(path.unicodeScalars.map { scalar -> Character in
                let v = scalar.value
                let isASCIIAlnum = (v >= 0x30 && v <= 0x39)
                    || (v >= 0x41 && v <= 0x5A)
                    || (v >= 0x61 && v <= 0x7A)
                return isASCIIAlnum ? Character(scalar) : "-"
            })
            let encodedDash = path
                .replacingOccurrences(of: "/", with: "-")
                .replacingOccurrences(of: ".", with: "-")
            let encodedSlashOnly = path.replacingOccurrences(of: "/", with: "-")

            appendCandidate(encodedAlnum)
            appendCandidate(encodedDash)
            appendCandidate(encodedSlashOnly)
            if encodedAlnum.hasPrefix("-") {
                appendCandidate(String(encodedAlnum.dropFirst()))
            }
            if encodedDash.hasPrefix("-") {
                appendCandidate(String(encodedDash.dropFirst()))
            }
        }
        return directories
    }

    /// Candidate Claude project directories across `CLAUDE_CONFIG_DIR` (if set) and `~/.claude`.
    public static func projectDirectories(
        cwd: String,
        homeDirectory: URL,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [URL] {
        var seen = Set<String>()
        var directories: [URL] = []
        for configDir in configDirectories(homeDirectory: homeDirectory, environment: environment) {
            for candidate in projectDirectories(cwd: cwd, configDirectory: configDir) {
                if seen.insert(candidate.path).inserted {
                    directories.append(candidate)
                }
            }
        }
        return directories
    }
}

// MARK: - Codex / TRAE: `<data>/sessions/YYYY/MM/DD/rollout-<timestamp>-<threadID>.jsonl`

public struct CodexAgentAdapter: CodingAgentAdapter {
    public let agent: CodingAgent
    public init(agent: CodingAgent) { self.agent = agent }
    public var screenChrome: AgentScreenChrome { agent == .traex ? .traex : .codex }

    public static let rolloutCacheLimit = 256
    private static let negativeRolloutCacheTTLLock = OSAllocatedUnfairLock<TimeInterval>(initialState: 15.0)
    public static var negativeRolloutCacheTTL: TimeInterval {
        get { negativeRolloutCacheTTLLock.withLock { $0 } }
        set { negativeRolloutCacheTTLLock.withLock { $0 = newValue } }
    }
    public static let maxRolloutScanDirectories = 1024

    private static let rolloutURLCache = LockedLRUCache<String, URL>(capacity: rolloutCacheLimit)
    private static let negativeRolloutCache = LockedTTLCache<String, Bool>(
        capacity: rolloutCacheLimit,
        defaultTTL: 15.0
    )

    public static var cachedRolloutCount: Int {
        rolloutURLCache.count
    }

    public static var cachedNegativeRolloutCount: Int {
        negativeRolloutCache.count
    }

    public static func clearRolloutCache() {
        rolloutURLCache.removeAll()
        negativeRolloutCache.invalidateAll(keepingCapacity: false)
    }

    public func locateSession(pid: Int32, foregroundGroup: Int32, homeDirectory: URL) -> AgentSessionLocation? {
        let fallbackDirectory = (agent == .traex ? CodexTitleResolver.defaultTraexDataDirectory() : nil)
            ?? homeDirectory.appendingPathComponent(".codex", isDirectory: true)
        guard let location = CodexTitleResolver.shared.resolvedThreadLocation(
            forProcess: pid,
            foregroundGroup: foregroundGroup,
            defaultDirectory: fallbackDirectory
        ) else {
            return nil
        }
        let dataDirectory = location.dataDirectory ?? fallbackDirectory
        if let directURL = location.rolloutURL, FileManager.default.fileExists(atPath: directURL.path) {
            return AgentSessionLocation(agent: agent, sessionID: location.threadID, url: directURL)
        }
        guard let url = Self.rollout(threadID: location.threadID, dataDirectory: dataDirectory) else { return nil }
        return AgentSessionLocation(agent: agent, sessionID: location.threadID, url: url)
    }

    public func sessionTitle(for location: AgentSessionLocation) -> String? {
        guard location.agent == agent else { return nil }
        let dataDirectory = Self.dataDirectory(forRolloutURL: location.url)
            ?? (agent == .traex ? CodexTitleResolver.defaultTraexDataDirectory() : CodexTitleResolver.defaultDataDirectory())
        return CodexTitleResolver.shared.resolveThreadTitle(
            threadID: location.sessionID,
            dataDirectory: dataDirectory
        ).title
    }

    private static func dataDirectory(forRolloutURL url: URL) -> URL? {
        var current = url.standardizedFileURL.deletingLastPathComponent()
        for _ in 0..<8 {
            let name = current.lastPathComponent
            if name == "sessions" || name == "archived_sessions" {
                return current.deletingLastPathComponent()
            }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            current = parent
        }
        return nil
    }

    public static func rollout(threadID: String, dataDirectory: URL) -> URL? {
        let cacheKey = dataDirectory.path + "|" + threadID
        if let cachedURL = rolloutURLCache.value(for: cacheKey) {
            if FileManager.default.fileExists(atPath: cachedURL.path) {
                return cachedURL
            }
            rolloutURLCache.removeValue(forKey: cacheKey)
        } else if negativeRolloutCache.value(for: cacheKey) != nil {
            return nil
        }

        let suffix = "-\(threadID).jsonl"
        let sessionsDir = dataDirectory.appendingPathComponent("sessions", isDirectory: true)
        if let found = findRolloutFile(in: sessionsDir, suffix: suffix, maxDirectories: maxRolloutScanDirectories) {
            negativeRolloutCache.removeValue(forKey: cacheKey)
            rolloutURLCache.set(found, for: cacheKey)
            return found
        }
        negativeRolloutCache.set(true, for: cacheKey, ttl: negativeRolloutCacheTTL)
        return nil
    }

    /// Walks `<data>/sessions` newest date directory first (`YYYY/MM/DD` descending) using
    /// `contentsOfDirectory(atPath:)` without `stat`ing `.jsonl` files, bounded to `maxDirectories`
    /// so active sessions resolve in O(1) directory reads and multi-year archives never stall.
    public static func findRolloutFile(
        in sessionsDir: URL,
        suffix: String,
        maxDirectories: Int = maxRolloutScanDirectories
    ) -> URL? {
        let fm = FileManager.default
        var stack: [URL] = [sessionsDir]
        var visited = 0
        let limit = max(1, maxDirectories)

        while let dir = stack.popLast(), visited < limit {
            visited += 1
            guard let names = try? fm.contentsOfDirectory(atPath: dir.path), !names.isEmpty else {
                continue
            }
            // Check matching files first before touching subdirectories.
            var subdirs: [String] = []
            for name in names {
                guard !name.hasPrefix(".") else { continue }
                if name.hasPrefix("rollout-") && name.hasSuffix(suffix) {
                    return dir.appendingPathComponent(name, isDirectory: false)
                }
                if name.hasSuffix(".jsonl") {
                    continue
                }
                let childPath = dir.path + "/" + name
                var st = Darwin.stat()
                if Darwin.lstat(childPath, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR {
                    subdirs.append(name)
                }
            }
            if !subdirs.isEmpty {
                // Sort ascending so LIFO stack pops descending (e.g. 2026 -> 11 -> 21 first).
                subdirs.sort()
                for name in subdirs {
                    stack.append(dir.appendingPathComponent(name, isDirectory: true))
                }
            }
        }
        return nil
    }

    public func reduceStep(_ step: [String: Any]) -> [String: Any]? {
        guard let type = step["type"] as? String else { return nil }
        let payload = (step["payload"] as? [String: Any]) ?? step
        switch type {
        case "event_msg":
            guard let payloadType = payload["type"] as? String else { return nil }
            switch payloadType {
            case "item_completed":
                guard let item = payload["item"] as? [String: Any],
                      let itemType = item["type"] as? String else { return nil }
                var reducedItem: [String: Any] = ["type": itemType]
                switch itemType {
                case "UserMessage", "AgentMessage":
                    if let content = item["content"] { reducedItem["content"] = content }
                case "Reasoning":
                    // Preserve `item_completed` marker for `usesItemEvents` and a bounded summary
                    // so enabling Feishu thinking output can surface Codex reasoning summaries.
                    if let summary = CodexTranscriptRenderer.reasoningSummary(from: item) {
                        reducedItem["summary_text"] = [summary]
                    }
                case "CommandExecution":
                    if let cmd = item["command"] { reducedItem["command"] = cmd }
                case "FileChange":
                    if let changes = item["changes"] as? [[String: Any]] {
                        reducedItem["changes"] = changes.compactMap { change -> [String: Any]? in
                            guard let path = change["path"] as? String else { return nil }
                            return ["path": path]
                        }
                    }
                case "McpToolCall":
                    if let server = item["server"] as? String { reducedItem["server"] = server }
                    if let tool = item["tool"] as? String { reducedItem["tool"] = tool }
                case "WebSearch":
                    if let query = item["query"] as? String { reducedItem["query"] = query }
                case "Extension":
                    if let kind = item["kind"] as? String { reducedItem["kind"] = kind }
                    if let query = item["query"] as? String { reducedItem["query"] = query }
                    if let action = item["action"] as? [String: Any], let q = action["query"] as? String {
                        reducedItem["action"] = ["query": q]
                    }
                default:
                    break
                }
                return ["type": "event_msg", "payload": ["type": "item_completed", "item": reducedItem]]

            case "user_message", "agent_message":
                var reducedPayload: [String: Any] = ["type": payloadType]
                if let msg = payload["message"] as? String { reducedPayload["message"] = msg }
                return ["type": "event_msg", "payload": reducedPayload]

            case "task_started", "turn_started":
                return ["type": "event_msg", "payload": ["type": payloadType]]

            case "task_complete", "turn_complete", "turn_aborted":
                var reducedPayload: [String: Any] = ["type": payloadType]
                if let lastMsg = payload["last_agent_message"] as? String {
                    reducedPayload["last_agent_message"] = lastMsg
                }
                return ["type": "event_msg", "payload": reducedPayload]

            case "token_count":
                var reducedPayload: [String: Any] = ["type": "token_count"]
                if let info = payload["info"] as? [String: Any] {
                    var reducedInfo: [String: Any] = [:]
                    if let lastUsage = info["last_token_usage"] as? [String: Any] {
                        var reducedLast: [String: Any] = [:]
                        for key in ["input_tokens", "cached_input_tokens", "output_tokens", "total_tokens"] {
                            if let value = lastUsage[key] as? NSNumber {
                                reducedLast[key] = value
                            }
                        }
                        if !reducedLast.isEmpty {
                            reducedInfo["last_token_usage"] = reducedLast
                        }
                    }
                    if let window = info["model_context_window"] as? NSNumber {
                        reducedInfo["model_context_window"] = window
                    }
                    if !reducedInfo.isEmpty {
                        reducedPayload["info"] = reducedInfo
                    }
                }
                if let rateLimits = payload["rate_limits"] as? [String: Any] {
                    var reducedLimits: [String: Any] = [:]
                    for slot in ["primary", "secondary"] {
                        if let win = rateLimits[slot] as? [String: Any] {
                            var reducedWin: [String: Any] = [:]
                            for key in ["used_percent", "window_minutes", "resets_at"] {
                                if let value = win[key] as? NSNumber {
                                    reducedWin[key] = value
                                }
                            }
                            if !reducedWin.isEmpty {
                                reducedLimits[slot] = reducedWin
                            }
                        }
                    }
                    if !reducedLimits.isEmpty {
                        reducedPayload["rate_limits"] = reducedLimits
                    }
                }
                guard reducedPayload["info"] != nil || reducedPayload["rate_limits"] != nil else { return nil }
                return ["type": "event_msg", "payload": reducedPayload]

            default:
                return nil
            }

        case "turn_context", "session_meta":
            if let model = payload["model"] as? String, !model.isEmpty {
                return ["type": type, "payload": ["model": model]]
            }
            return nil

        case "response_item":
            guard let itemType = payload["type"] as? String else { return nil }
            switch itemType {
            case "function_call":
                var reducedPayload: [String: Any] = ["type": itemType]
                if let name = payload["name"] as? String {
                    reducedPayload["name"] = name
                    if name == "request_user_input", let callID = payload["call_id"] as? String, !callID.isEmpty {
                        reducedPayload["call_id"] = callID
                    }
                }
                if let args = payload["arguments"] as? String { reducedPayload["arguments"] = args }
                return ["type": "response_item", "payload": reducedPayload]
            case "function_call_output":
                // Keep only the tiny call_id marker (drop the output payload) so summarizeCodex
                // knows when a pending `request_user_input` call has been answered.
                guard let callID = payload["call_id"] as? String, !callID.isEmpty else { return nil }
                return ["type": "response_item", "payload": ["type": itemType, "call_id": callID]]
            case "custom_tool_call":
                var reducedPayload: [String: Any] = ["type": itemType]
                if let name = payload["name"] as? String { reducedPayload["name"] = name }
                if let input = payload["input"] as? String { reducedPayload["input"] = input }
                if let args = payload["arguments"] as? String { reducedPayload["arguments"] = args }
                return ["type": "response_item", "payload": reducedPayload]
            case "local_shell_call":
                var reducedPayload: [String: Any] = ["type": itemType]
                if let action = payload["action"] as? [String: Any], let cmd = action["command"] {
                    reducedPayload["action"] = ["command": cmd]
                }
                return ["type": "response_item", "payload": reducedPayload]
            case "message":
                guard (payload["role"] as? String) == "assistant",
                      let content = payload["content"] as? [[String: Any]] else { return nil }
                let reducedParts: [[String: Any]] = content.compactMap { part in
                    if let text = part["text"] as? String { return ["text": text] }
                    if let output = part["output_text"] as? String { return ["output_text": output] }
                    return nil
                }
                guard !reducedParts.isEmpty else { return nil }
                return ["type": "response_item", "payload": ["type": "message", "role": "assistant", "content": reducedParts]]
            case "reasoning":
                guard let summary = CodexTranscriptRenderer.reasoningSummary(from: payload) else { return nil }
                return ["type": "response_item", "payload": ["type": "reasoning", "summary": [["text": summary]]]]
            default:
                // Drop `function_call_output`, `custom_tool_call_output`, etc.
                return nil
            }

        case "history_mutation":
            guard (payload["operation"] as? String) == "append",
                  let items = payload["items"] as? [[String: Any]] else { return nil }
            let reducedItems: [[String: Any]] = items.compactMap { item in
                guard let itemType = item["type"] as? String else { return nil }
                switch itemType {
                case "function_call":
                    var r: [String: Any] = ["type": itemType]
                    if let name = item["name"] as? String {
                        r["name"] = name
                        if name == "request_user_input", let callID = item["call_id"] as? String, !callID.isEmpty {
                            r["call_id"] = callID
                        }
                    }
                    if let args = item["arguments"] as? String { r["arguments"] = args }
                    return r
                case "function_call_output":
                    guard let callID = item["call_id"] as? String, !callID.isEmpty else { return nil }
                    return ["type": itemType, "call_id": callID]
                case "custom_tool_call":
                    var r: [String: Any] = ["type": itemType]
                    if let name = item["name"] as? String { r["name"] = name }
                    if let input = item["input"] as? String { r["input"] = input }
                    if let args = item["arguments"] as? String { r["arguments"] = args }
                    return r
                case "message":
                    guard let role = item["role"] as? String,
                          role == "assistant" || role == "user",
                          let content = item["content"] as? [[String: Any]] else { return nil }
                    let reducedParts: [[String: Any]] = content.compactMap { part in
                        if let text = part["text"] as? String { return ["text": text] }
                        if let output = part["output_text"] as? String { return ["output_text": output] }
                        return nil
                    }
                    guard !reducedParts.isEmpty else { return nil }
                    return ["type": "message", "role": role, "content": reducedParts]
                default:
                    return nil
                }
            }
            guard !reducedItems.isEmpty else { return nil }
            return ["type": "history_mutation", "payload": ["operation": "append", "items": reducedItems]]

        default:
            return nil
        }
    }

    public func isUserTurnStart(_ step: [String: Any]) -> Bool { CodexTranscriptRenderer.promptText(step) != nil }
    public func render(_ steps: [[String: Any]]) -> [String] { CodexTranscriptRenderer.render(steps) }
    public func render(_ steps: [[String: Any]], includeThinking: Bool) -> [String] {
        CodexTranscriptRenderer.render(steps, includeThinking: includeThinking)
    }
    public func renderWithTurnBoundaries(
        _ steps: [[String: Any]],
        includeThinking: Bool
    ) -> (lines: [String], turnLineIndices: [Int], turnByteOffsets: [UInt64]) {
        CodexTranscriptRenderer.renderWithTurnBoundaries(steps, includeThinking: includeThinking)
    }
    public func summarizeLatestTurn(_ steps: [[String: Any]], fileAgeSeconds: TimeInterval) -> AgentTrackATranscript? {
        AgentTranscriptExtractor.summarizeCodex(steps, fileAgeSeconds: fileAgeSeconds)
    }
}

// MARK: - Antigravity (`agy`): `<data>/brain/<conversation>/.system_generated/logs/transcript_full.jsonl`

public struct AntigravityAgentAdapter: CodingAgentAdapter {
    private let resolver: AntigravityTitleResolver

    public init(resolver: AntigravityTitleResolver = .shared) {
        self.resolver = resolver
    }
    public var agent: CodingAgent { .agy }
    public var screenChrome: AgentScreenChrome { .agy }

    public func locateSession(pid: Int32, foregroundGroup: Int32, homeDirectory: URL) -> AgentSessionLocation? {
        for candidate in [pid, foregroundGroup] where candidate > 0 {
            guard let location = resolver.conversationLocation(forProcess: candidate) else { continue }
            let logs = (location.dataDirectory ?? homeDirectory.appendingPathComponent(".gemini/antigravity-cli", isDirectory: true))
                .appendingPathComponent("brain", isDirectory: true)
                .appendingPathComponent(location.conversationID, isDirectory: true)
                .appendingPathComponent(".system_generated/logs", isDirectory: true)
            for name in ["transcript_full.jsonl", "transcript.jsonl"] {
                let file = logs.appendingPathComponent(name, isDirectory: false)
                if FileManager.default.fileExists(atPath: file.path) {
                    return AgentSessionLocation(agent: .agy, sessionID: location.conversationID, url: file)
                }
            }
        }
        return nil
    }

    public func sessionTitle(for location: AgentSessionLocation) -> String? {
        guard location.agent == .agy else { return nil }
        let dataDirectory = Self.dataDirectory(forTranscriptURL: location.url)
        return AntigravityTitleResolver.shared.resolveTitle(
            conversationID: location.sessionID,
            dataDirectory: dataDirectory
        )
    }

    private static func dataDirectory(forTranscriptURL url: URL) -> URL? {
        var current = url.standardizedFileURL.deletingLastPathComponent()
        for _ in 0..<8 {
            if current.lastPathComponent == "brain" {
                return current.deletingLastPathComponent()
            }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            current = parent
        }
        return nil
    }

    public func reduceStep(_ step: [String: Any]) -> [String: Any]? {
        let type = (step["type"] as? String) ?? ""
        var out: [String: Any] = [:]
        if let idx = step["step_index"] as? Int {
            out["step_index"] = idx
        }
        switch type {
        case "USER_INPUT":
            out["type"] = type
            if let content = step["content"] as? String { out["content"] = content }
            return out
        case "PLANNER_RESPONSE":
            out["type"] = type
            if let model = step["model"] as? String, !model.isEmpty {
                out["model"] = model
            }
            for key in ["input_tokens", "cache_read_tokens", "output_tokens"] {
                if let value = step[key] as? NSNumber {
                    out[key] = value
                }
            }
            let trimmedContent = (step["content"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if let content = step["content"] as? String, !trimmedContent.isEmpty {
                out["content"] = content
            }
            if let rawThinking = step["thinking"] as? String,
               let summary = AntigravityTranscriptRenderer.thinkingSummary(from: rawThinking) {
                out["thinking"] = summary
            }
            if let rawCalls = step["tool_calls"] as? [[String: Any]], !rawCalls.isEmpty {
                out["tool_calls"] = rawCalls.map { call -> [String: Any] in
                    var reducedCall: [String: Any] = [:]
                    if let name = call["name"] as? String { reducedCall["name"] = name }
                    if let args = AgentTranscriptStepReduction.reduceToolInput(call["args"] as? [String: Any]) {
                        reducedCall["args"] = args
                    }
                    return reducedCall
                }
            }
            return out
        case "ERROR_MESSAGE":
            out["type"] = type
            if let content = step["content"] as? String { out["content"] = content }
            if let errorID = step["error_id"] as? String { out["error_id"] = errorID }
            return out
        default:
            // Keep only `step_index` so `mergeSteps` preserves ordering & `minIndex` without retaining huge tool outputs.
            return out["step_index"] != nil ? out : nil
        }
    }

    public func isUserTurnStart(_ step: [String: Any]) -> Bool { AntigravityTranscriptRenderer.isUserTurnStart(step) }
    public func render(_ steps: [[String: Any]]) -> [String] { AntigravityTranscriptRenderer.render(steps) }
    public func render(_ steps: [[String: Any]], includeThinking: Bool) -> [String] {
        AntigravityTranscriptRenderer.render(steps, includeThinking: includeThinking)
    }
    public func renderWithTurnBoundaries(
        _ steps: [[String: Any]],
        includeThinking: Bool
    ) -> (lines: [String], turnLineIndices: [Int], turnByteOffsets: [UInt64]) {
        AntigravityTranscriptRenderer.renderWithTurnBoundaries(steps, includeThinking: includeThinking)
    }

    public func summarizeLatestTurn(_ steps: [[String: Any]], fileAgeSeconds: TimeInterval) -> AgentTrackATranscript? {
        var summary = AgentTurnSummaryBuilder()
        var usageSnapshot = AgentUsageSnapshot()
        for step in steps {
            let content = (step["content"] as? String) ?? ""
            switch (step["type"] as? String) ?? "" {
            case "USER_INPUT":
                let prompt = AntigravityTranscriptRenderer.unwrapUserRequest(content)
                if !prompt.isEmpty {
                    summary.startTurn(prompt: prompt)
                    usageSnapshot = AgentUsageSnapshot()
                }
            case "PLANNER_RESPONSE":
                if let model = step["model"] as? String, !model.isEmpty {
                    usageSnapshot.model = model
                }
                let input = (step["input_tokens"] as? NSNumber)?.intValue ?? 0
                let cacheRead = (step["cache_read_tokens"] as? NSNumber)?.intValue ?? 0
                let output = (step["output_tokens"] as? NSNumber)?.intValue ?? 0
                if input > 0 || cacheRead > 0 {
                    usageSnapshot.inputTokens = input + cacheRead
                    usageSnapshot.cacheReadTokens = cacheRead
                }
                if output > 0 {
                    usageSnapshot.outputTokens = (usageSnapshot.outputTokens ?? 0) + output
                }
                let trimmedContent = content.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmedContent.isEmpty {
                    summary.reply(trimmedContent)
                } else if let thinking = step["thinking"] as? String,
                          let preview = AntigravityTranscriptRenderer.thinkingSummary(from: thinking) {
                    summary.thinking(preview)
                }
                for call in (step["tool_calls"] as? [[String: Any]]) ?? [] {
                    let name = (call["name"] as? String) ?? "tool"
                    summary.tool(name: AntigravityTranscriptRenderer.displayName(forTool: name),
                                 detail: AgentTranscriptExtractor.summarizeToolInput(name: name, input: call["args"] as? [String: Any]))
                }
            default:
                continue
            }
        }
        return summary.build(fileAgeSeconds: fileAgeSeconds, usage: usageSnapshot.isEmpty ? nil : usageSnapshot)
    }

    /// Classifies a historical `~/.gemini/antigravity-cli/brain/<id>/.system_generated/logs/transcript.jsonl`
    /// file using the `AgentOutputCategory` taxonomy and tool-batch coalescing rules.
    public static func classifyTranscriptJSONL(_ content: String) -> AgentClassificationResult {
        var blocks: [AgentClassifiedBlock] = []
        var lineIndex = 0

        func appendBlock(
            category: AgentOutputCategory,
            rawText: String,
            toolSummary: AgentClassifiedToolSummary? = nil
        ) {
            let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            let splitLines = trimmed.components(separatedBy: .newlines)
            let start = lineIndex
            lineIndex += splitLines.count
            blocks.append(AgentClassifiedBlock(
                category: category,
                lines: splitLines,
                lineRange: start..<lineIndex,
                toolSummary: toolSummary
            ))
        }

        for rawLine in content.split(separator: "\n", omittingEmptySubsequences: true) {
            autoreleasepool {
                guard let data = String(rawLine).data(using: .utf8),
                      let step = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    return
                }

                let stepType = (step["type"] as? String) ?? ""
                let textContent = (step["content"] as? String) ?? ""

                switch stepType {
                case "USER_INPUT":
                    let unwrapped = AntigravityTranscriptRenderer.unwrapUserRequest(textContent)
                    appendBlock(category: .userPrompt, rawText: unwrapped)

                case "PLANNER_RESPONSE":
                    if let thinking = step["thinking"] as? String {
                        appendBlock(category: .thinking, rawText: thinking)
                    }
                    if !textContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        appendBlock(category: .narrative, rawText: textContent)
                    }
                    if let toolCalls = step["tool_calls"] as? [[String: Any]] {
                        for tc in toolCalls {
                            let name = (tc["name"] as? String) ?? "tool"
                            let args = (tc["args"] as? [String: Any]) ?? [:]
                            let detail = AgentTranscriptExtractor.summarizeToolInput(name: name, input: args)
                            let header = detail.isEmpty ? "● \(name)()" : "● \(name)(\(detail))"
                            let category: AgentOutputCategory = (name == "ask_question") ? .interactivePrompt : .toolCall
                            let summary = AgentClassifiedToolSummary(name: name, detail: detail, sourceLine: header)
                            appendBlock(category: category, rawText: header, toolSummary: category == .toolCall ? summary : nil)
                        }
                    }

                case "GENERIC":
                    let snippet = AgentTranscriptExtractor.truncateInline(
                        textContent.replacingOccurrences(of: "\r\n", with: "\n"),
                        maxLength: 140
                    )
                    guard !snippet.isEmpty else { return }
                    if let lastIdx = blocks.indices.last, blocks[lastIdx].category == .toolCall {
                        let resultLine = "  ⎿ \(snippet)"
                        blocks[lastIdx].lines.append(resultLine)
                        blocks[lastIdx].lineRange = blocks[lastIdx].lineRange.lowerBound..<(blocks[lastIdx].lineRange.upperBound + 1)
                        lineIndex += 1
                    } else {
                        appendBlock(
                            category: .toolCall,
                            rawText: "  ⎿ \(snippet)",
                            toolSummary: AgentClassifiedToolSummary(name: "tool_result", detail: snippet, sourceLine: snippet)
                        )
                    }

                case "ERROR_MESSAGE":
                    appendBlock(category: .interactivePrompt, rawText: textContent)

                case "SYSTEM_MESSAGE", "CHECKPOINT":
                    let compact = AgentTranscriptExtractor.truncateInline(textContent, maxLength: 120)
                    appendBlock(category: .chromeNoise, rawText: compact.isEmpty ? "[\(stepType)]" : compact)

                default:
                    if !textContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        appendBlock(category: .chromeNoise, rawText: textContent)
                    }
                }
            }
        }

        return AgentClassificationResult(blocks: blocks)
    }
}

// MARK: - Cursor CLI: `~/.cursor/chats/<md5 of workspace>/<chat id>/store.db`

public struct CursorAgentAdapter: CodingAgentAdapter {
    public init() {}
    public var agent: CodingAgent { .cursor }
    public var transcriptStorage: AgentTranscriptStorage { .cursorChatStore }
    public var screenChrome: AgentScreenChrome { .cursor }

    /// The chat store the Cursor CLI process has open; none exists until the chat's first message.
    public func locateSession(pid: Int32, foregroundGroup: Int32, homeDirectory: URL) -> AgentSessionLocation? {
        guard let value = AgentOpenFileMatcher.locateCursorChatStore(forProcess: pid, foregroundGroup: foregroundGroup),
              !value.isEmpty else { return nil }
        let url = URL(fileURLWithPath: value)
        return AgentSessionLocation(agent: .cursor, sessionID: url.deletingLastPathComponent().lastPathComponent, url: url)
    }

    public func sessionTitle(for location: AgentSessionLocation) -> String? {
        guard location.agent == .cursor,
              let raw = CursorChatStoreReader.shared.snapshot(at: location.url)?.title,
              let clean = AgentTitleNormalizer.normalizedSingleLineTitle(raw, maxLength: 120),
              clean.caseInsensitiveCompare("New Agent") != .orderedSame else {
            return nil
        }
        return clean
    }

    public func reduceStep(_ step: [String: Any]) -> [String: Any]? {
        let reduced = CursorChatStoreReader.reduced(step)
        return reduced.isEmpty ? nil : reduced
    }

    public func isUserTurnStart(_ step: [String: Any]) -> Bool { CursorTranscriptRenderer.promptText(step) != nil }
    public func render(_ steps: [[String: Any]]) -> [String] { CursorTranscriptRenderer.render(steps) }
    public func render(_ steps: [[String: Any]], includeThinking: Bool) -> [String] {
        CursorTranscriptRenderer.render(steps, includeThinking: includeThinking)
    }

    public func summarizeLatestTurn(_ steps: [[String: Any]], fileAgeSeconds: TimeInterval) -> AgentTrackATranscript? {
        var summary = AgentTurnSummaryBuilder()
        for step in steps {
            if CursorTranscriptRenderer.isInterruption(step) { continue }
            if let prompt = CursorTranscriptRenderer.promptText(step) {
                summary.startTurn(prompt: prompt)
                continue
            }
            guard (step["role"] as? String) == "assistant", let parts = step["content"] as? [[String: Any]] else { continue }
            for part in parts {
                switch (part["type"] as? String) ?? "" {
                case "text":
                    summary.reply((part["text"] as? String) ?? "")
                case "tool-call":
                    let name = (part["toolName"] as? String) ?? "Tool"
                    let args = part["args"] as? [String: Any]
                    summary.tool(name: CursorTranscriptRenderer.displayName(forTool: name, args: args),
                                 detail: AgentTranscriptExtractor.summarizeToolInput(name: name, input: args))
                default:
                    continue
                }
            }
        }
        return summary.build(fileAgeSeconds: fileAgeSeconds)
    }
}

// MARK: - Turn summaries for records without explicit turn markers

/// Builds `AgentTrackATranscript` the way the Claude and Codex summaries do: text before a tool call
/// is narration, text after the last tool call is the deliverable. Neither agy's transcript nor
/// Cursor's store marks the end of a turn, so a turn whose last step is a reply is `.undetermined`
/// (completion then comes from the agent's Stop hook or the screen settling); a turn still waiting on
/// a tool or the first reply is `.streaming` until the record has been quiet for 10 s.
public struct AgentTurnSummaryBuilder: Sendable {
    public static let quietSeconds: TimeInterval = 10
    private var prompt: String?
    private var deliverables: [String] = []
    private var narration: [String] = []
    private var thinkingPreview: String?
    private var tools: [AgentToolSummary] = []
    private var lastWasTool = false

    public init() {}

    public mutating func startTurn(prompt: String) {
        self = AgentTurnSummaryBuilder()
        self.prompt = prompt
    }

    public mutating func reply(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if deliverables.last != trimmed { deliverables.append(trimmed) }
        lastWasTool = false
    }

    public mutating func thinking(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        thinkingPreview = AgentTranscriptExtractor.truncateInline(trimmed, maxLength: AntigravityTranscriptRenderer.maxThinkingSummaryLength)
    }

    public mutating func tool(name: String, detail: String) {
        for segment in deliverables {
            let compact = AgentTranscriptExtractor.truncateInline(segment, maxLength: 140)
            if !compact.isEmpty, narration.last != compact { narration.append(compact) }
        }
        deliverables.removeAll()
        tools.append(AgentToolSummary(name: name, detail: detail))
        lastWasTool = true
    }

    public func build(fileAgeSeconds: TimeInterval, usage: AgentUsageSnapshot? = nil) -> AgentTrackATranscript? {
        let waiting = lastWasTool || (prompt != nil && deliverables.isEmpty && tools.isEmpty)
        let state: AgentTranscriptTurnState = waiting
            ? (fileAgeSeconds < Self.quietSeconds ? .streaming : .completed)
            : .undetermined
        let markdown = deliverables.isEmpty ? nil : deliverables.joined(separator: "\n\n")
        let result = AgentTrackATranscript(
            userPrompt: prompt.map { AgentTranscriptExtractor.truncateInline($0, maxLength: 240) },
            assistantMarkdown: markdown,
            thinkingPreview: markdown == nil ? thinkingPreview : nil,
            recentTools: Array(tools.suffix(8)),
            narrationSteps: Array(narration.suffix(6)),
            totalToolCount: tools.count,
            turnState: state,
            usage: usage
        )
        return result.isEmpty ? nil : result
    }
}

// MARK: - Screen chrome (Track B)

/// What an agent's TUI draws around the conversation, as data. The screen cleaner
/// (`FeishuTerminalOutputSegmenter`, `FeishuViewportExtractor`) keeps its algorithm agent-neutral and
/// reads the union of every adapter's chrome plus its own generic rules, so adding an agent's chrome
/// here never changes how another agent's screen is cleaned.
public struct AgentScreenChrome: Sendable {
    /// Composer prompt glyphs beyond the generic `>`, `❯` and `›`.
    public var composerGlyphs: Set<Character> = []
    /// Regexes for an idle composer's placeholder text (lowercased, after the glyph).
    public var composerPlaceholders: [String] = []
    /// Regexes for hints right-aligned on the composer row while a turn runs.
    public var composerTrailingHints: [String] = []
    /// Regex alternatives for the startup banner's headline.
    public var startupBanners: [String] = []
    /// Lowercased substrings that mark a footer hint line under the composer.
    public var footerHints: [String] = []
    /// Regexes for status rows under the composer (model, context, approval mode). A bare workspace
    /// path under such a row is footer too.
    public var statusLines: [String] = []
    /// Regexes for rows docked under the composer (background tasks), any number of them.
    public var dockedRows: [String] = []
    /// Regexes (case-insensitive) for the key-hint row that closes a list opened under the composer,
    /// such as a slash-command picker or typeahead. The list is the agent's own UI, so it and the
    /// composer above it are chrome.
    public var composerPickerHints: [String] = []
    /// Lowercased substrings that mean a turn is running.
    public var workingMarkers: [String] = []

    public init(
        composerGlyphs: Set<Character> = [],
        composerPlaceholders: [String] = [],
        composerTrailingHints: [String] = [],
        startupBanners: [String] = [],
        footerHints: [String] = [],
        statusLines: [String] = [],
        dockedRows: [String] = [],
        composerPickerHints: [String] = [],
        workingMarkers: [String] = []
    ) {
        self.composerGlyphs = composerGlyphs
        self.composerPlaceholders = composerPlaceholders
        self.composerTrailingHints = composerTrailingHints
        self.startupBanners = startupBanners
        self.footerHints = footerHints
        self.statusLines = statusLines
        self.dockedRows = dockedRows
        self.composerPickerHints = composerPickerHints
        self.workingMarkers = workingMarkers
    }
}

public extension AgentScreenChrome {
    static let claude = AgentScreenChrome(
        composerPlaceholders: [#"^try\s+["“'].+["”']$"#],
        startupBanners: [#"Claude\s+Code"#],
        footerHints: ["? for shortcuts"],
        workingMarkers: ["esc to interrupt"]
    )
    static let codex = AgentScreenChrome(
        composerPlaceholders: [#"^ask\s+[a-z0-9_.-]+(?:\s+[a-z0-9_.-]+)?\s+to\s+do\s+anything[.…]*$"#, #"^(tab\s+to\s+queue|queue\s+a\s+message)\b.*$"#],
        startupBanners: [#"[>›]_?\s*OpenAI\s+Codex"#, #"OpenAI\s+Codex"#],
        footerHints: ["? for shortcuts"],
        workingMarkers: ["esc to interrupt"]
    )
    static let traex = AgentScreenChrome(
        composerPlaceholders: codex.composerPlaceholders,
        startupBanners: [#"[>›]_?\s*TRAE\s+CLI"#, #"TRAE\s+CLI"#],
        footerHints: ["? for shortcuts"],
        workingMarkers: ["esc to interrupt"]
    )
    static let agy = AgentScreenChrome(
        startupBanners: [#"Antigravity\s+CLI"#],
        // `auto · Orchestrator (Carbon)`: approval mode and model, right-aligned under the composer;
        // it stands alone when the hint on its left is empty.
        statusLines: [#"^[a-z][a-z-]*\s·\s\S.*$"#],
        // `● [00:22:28] sh build.sh running`
        dockedRows: [#"^[●○◌◉◯]\s*\[\d{1,2}:\d{2}(?::\d{2})?\]\s+\S"#],
        // Every slash-command panel ends in a key-hint row: `Keyboard: ↑/↓ Navigate … esc Go Back`
        // (/model, /config, /tasks …), `↑/↓ Navigate · enter Select · tab Complete` (typeahead),
        // `↑/↓ Scroll · … esc Close` (/context, /usage), `←/→ switch view · esc dismiss` (/diff),
        // `esc Go back / Clear search` (/resume).
        composerPickerHints: [
            #"^keyboard:\s"#,
            #"(?:↑/↓|←/→)\s+[a-z]"#,
            #"^esc\s+(?:go\s+back|close|cancel|dismiss|exit)\b"#
        ]
    )
    static let cursor = AgentScreenChrome(
        composerGlyphs: ["→"],
        // `→ Plan, search, build anything` before the first turn, `→ Add a follow-up` (or
        // `→ Add a follow-up — /plan to review and build`) after, `→ Run a command…` in `!` mode.
        composerPlaceholders: [
            #"^plan,\s+search,\s+build\s+anything[.…]*$"#,
            #"^add\s+a\s+follow-?up(?:\s+[—-]\s+/plan\b.*|[.…]*)$"#,
            #"^run\s+a\s+command(?:\s+[—-]\s+.*)?$"#
        ],
        composerTrailingHints: [#"\s{2,}ctrl\+c to stop$"#],
        startupBanners: [#"Cursor\s+(?:Cloud\s+)?Agent"#],
        footerHints: [
            "press ctrl+c again to exit",
            "press ctrl+d again to exit"
        ],
        // `Gemini 4 Neon 1M Extra High · MAX · 25.7%      Run Everything`: model, optional tier/context,
        // right-aligned approval mode; Allowlist mode shows no right label (`· 1.9%` or `· MAX`).
        statusLines: [
            #"^\S.*?(?:\s·\s\d+(?:\.\d+)?%)?\s{3,}(?:Run Everything|Run in Sandbox|Auto-review)$"#,
            #"^\S.*\s·\s\d+(?:\.\d+)?%$"#,
            #"^\S.*\s·\sMAX$"#
        ],
        dockedRows: [#"^\d+\s+tasks?$"#],
        workingMarkers: ["ctrl+c to stop"]
    )
}

/// The union of all agents' chrome, compiled once.
public struct CompiledScreenChrome: @unchecked Sendable {
    public static let shared = CompiledScreenChrome(CodingAgent.allCases.map { $0.adapter.screenChrome })

    public let composerGlyphs: Set<Character>
    public let composerPlaceholders: [NSRegularExpression]
    public let composerTrailingHints: [NSRegularExpression]
    public let startupBanner: NSRegularExpression?
    public let footerHints: [String]
    public let statusLines: [NSRegularExpression]
    public let dockedRows: [NSRegularExpression]
    public let composerPickerHints: [NSRegularExpression]
    public let workingMarkers: [String]

    public init(_ chromes: [AgentScreenChrome]) {
        func unique<T: Hashable>(_ values: [T]) -> [T] { var seen = Set<T>(); return values.filter { seen.insert($0).inserted } }
        func compile(_ patterns: [String], _ options: NSRegularExpression.Options = []) -> [NSRegularExpression] {
            unique(patterns).map { compileStaticRegex($0, options: options) }
        }
        composerGlyphs = Set(chromes.flatMap(\.composerGlyphs))
        composerPlaceholders = compile(chromes.flatMap(\.composerPlaceholders))
        composerTrailingHints = compile(chromes.flatMap(\.composerTrailingHints), [.caseInsensitive])
        let banners = unique(chromes.flatMap(\.startupBanners))
        startupBanner = banners.isEmpty ? nil : compileStaticRegex("^(?:" + banners.joined(separator: "|") + #")\b"#, options: [.caseInsensitive])
        footerHints = unique(chromes.flatMap(\.footerHints))
        statusLines = compile(chromes.flatMap(\.statusLines))
        dockedRows = compile(chromes.flatMap(\.dockedRows))
        composerPickerHints = compile(chromes.flatMap(\.composerPickerHints), [.caseInsensitive])
        workingMarkers = unique(chromes.flatMap(\.workingMarkers))
    }

    private static func matches(_ text: String, _ regex: NSRegularExpression) -> Bool {
        regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }
    public func isStatusLine(_ trimmed: String) -> Bool { statusLines.contains { Self.matches(trimmed, $0) } }
    public func isDockedRow(_ trimmed: String) -> Bool { dockedRows.contains { Self.matches(trimmed, $0) } }
    public func isComposerPickerHint(_ trimmed: String) -> Bool { composerPickerHints.contains { Self.matches(trimmed, $0) } }
    public func isComposerPlaceholder(_ lowered: String) -> Bool { composerPlaceholders.contains { Self.matches(lowered, $0) } }
    /// `inner` without a right-aligned composer hint.
    public func strippingTrailingHint(_ inner: String) -> String {
        for regex in composerTrailingHints {
            if let match = regex.firstMatch(in: inner, range: NSRange(inner.startIndex..., in: inner)),
               let range = Range(match.range, in: inner) {
                return String(inner[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
            }
        }
        return inner
    }
}

// MARK: - Integration (skill, session-start and turn-end hooks)

/// How an agent's hook file nests its entries.
public enum AgentHookLayout: Sendable {
    /// Claude Code, Codex, TRAE: `{"hooks": {"Event": [{"matcher": …, "hooks": [entry]}]}}`.
    case matcherGroups
    /// Antigravity: `{"<group>": {"enabled": true, "Event": [entry]}}`, one group per owner.
    case namedGroups
    /// Cursor: `{"version": 1, "hooks": {"event": [entry]}}`.
    case flat
}

/// Where an agent keeps its skills and hooks, relative to the user's home or the project.
public struct AgentIntegrationSpec: Sendable {
    public struct Scoped<Value: Sendable>: Sendable {
        public let user: Value
        public let project: Value
        public init(_ user: Value, project: Value) { self.user = user; self.project = project }
        public init(both: Value) { user = both; project = both }
        public func callAsFunction(project isProject: Bool) -> Value { isProject ? project : user }
    }
    public let skill: Scoped<String>
    /// nil: the agent has no command hooks in that scope.
    public let hookFile: Scoped<String?>
    /// Folders whose presence means the agent is installed.
    public let detectionPaths: Scoped<[String]>
    public let executables: [String]
    public let hookLayout: AgentHookLayout
    public let sessionStartEvent: String
    /// The turn-end event `fugue hooks setup` uses; nil when Fugue installs none.
    public let stopEvent: String?

    public init(
        skill: Scoped<String>,
        hookFile: Scoped<String?>,
        detectionPaths: Scoped<[String]>,
        executables: [String],
        hookLayout: AgentHookLayout,
        sessionStartEvent: String,
        stopEvent: String?
    ) {
        self.skill = skill
        self.hookFile = hookFile
        self.detectionPaths = detectionPaths
        self.executables = executables
        self.hookLayout = hookLayout
        self.sessionStartEvent = sessionStartEvent
        self.stopEvent = stopEvent
    }

    /// agy and Cursor parse every hook's stdout as JSON, so Fugue's hooks must print an object.
    public var hookOutputIsJSON: Bool { hookLayout != .matcherGroups }
}

public extension AgentIntegrationSpec {
    static let claude = AgentIntegrationSpec(
        skill: .init(both: ".claude/skills/fugue"),
        hookFile: .init(".claude/settings.json", project: ".claude/settings.local.json"),
        detectionPaths: .init(both: [".claude"]), executables: ["claude"],
        hookLayout: .matcherGroups, sessionStartEvent: "SessionStart", stopEvent: "Stop")
    static let codex = AgentIntegrationSpec(
        skill: .init(both: ".agents/skills/fugue"),
        // Codex only trusts account-level hooks.
        hookFile: .init(".codex/hooks.json", project: nil),
        detectionPaths: .init(both: [".codex"]), executables: ["codex"],
        hookLayout: .matcherGroups, sessionStartEvent: "SessionStart", stopEvent: "Stop")
    static let traex = AgentIntegrationSpec(
        skill: .init(both: ".agents/skills/fugue"),
        hookFile: .init(both: ".trae/cli/hooks.json"),
        detectionPaths: .init(both: [".trae/cli", ".trae"]), executables: ["traex", "trae-cli", "trae-agent"],
        hookLayout: .matcherGroups, sessionStartEvent: "SessionStart", stopEvent: nil)
    static let agy = AgentIntegrationSpec(
        skill: .init(".gemini/config/skills/fugue", project: ".agents/skills/fugue"),
        hookFile: .init(".gemini/config/hooks.json", project: ".agents/hooks.json"),
        detectionPaths: .init([".gemini/antigravity-cli", ".gemini/config"], project: [".agents"]), executables: ["agy"],
        hookLayout: .namedGroups, sessionStartEvent: "SessionStart", stopEvent: "Stop")
    static let cursor = AgentIntegrationSpec(
        // Cursor reads `~/.agents/skills` and `.agents/skills` as well as its own folders.
        skill: .init(both: ".agents/skills/fugue"),
        hookFile: .init(both: ".cursor/hooks.json"),
        detectionPaths: .init(both: [".cursor"]), executables: ["cursor-agent", "agent"],
        hookLayout: .flat, sessionStartEvent: "sessionStart", stopEvent: "stop")
}

public extension CodingAgent {
    var integration: AgentIntegrationSpec {
        switch self {
        case .claude: return .claude
        case .codex: return .codex
        case .traex: return .traex
        case .agy: return .agy
        case .cursor: return .cursor
        }
    }

    /// Slash command heads (`"/clear"`, `"/new"`, `"/reset"`) that start a fresh conversation
    /// inside this agent's interactive CLI.
    var supportedSlashClearCommands: Set<String> {
        switch self {
        case .claude:
            return ["/clear"]
        case .codex, .traex, .cursor:
            return ["/clear", "/new"]
        case .agy:
            return ["/clear", "/new", "/reset"]
        }
    }
}

// MARK: - Resume (session restore)

public extension CodingAgent {
    private enum ResumeArgRule {
        case keepBool
        case keepSingle
        case keepOptional
        case keepOptionalBoolLiteral
        case keepVariadic
        case dropBool
        case dropSingle
        case dropOptional
        case dropVariadic
    }

    private struct ArgvCaptureState {
        let agent: CodingAgent
        var extracted: [String]? = nil
    }

    private struct ArgvSessionFallbackState {
        let candidates: [CodingAgent]
        var match: (CodingAgent, String)? = nil
    }

    /// The command that reopens conversation `sessionID` in the folder it ran in, or nil when the agent
    /// has no resume-by-ID or the ID is not one Fugue would pass to a shell unquoted. Only exact IDs:
    /// `--continue`/`--last` would pick whichever conversation ran last in that folder.
    /// Preserves sanitized launch `arguments` (POSIX-quoted as needed) and, when `skipPermissions` is
    /// true and not already represented in `arguments`, appends the agent's verified permission-bypass flags.
    /// A non-empty `initialPrompt` becomes the reopened conversation's next message, passed the way
    /// `buildLaunchCommandLine` passes a new conversation's task.
    func resumeCommand(
        sessionID: String,
        arguments: [String] = [],
        skipPermissions: Bool = false,
        initialPrompt: String? = nil,
        promptFilePath: String? = nil
    ) -> String? {
        guard Self.isResumableSessionID(sessionID) else { return nil }
        var preserved = Self.sanitizeResumeArguments(arguments, for: self)
        if skipPermissions,
           !Self.containsPermissionBypassArgument(preserved, for: self),
           let bypass = permissionBypassArguments {
            preserved.append(contentsOf: bypass)
        }
        let quoted = preserved.map(Self.shellQuoteArgument)
        let promptShellArg: String?
        if let promptFilePath, !promptFilePath.isEmpty {
            promptShellArg = Self.promptFileShellExpression(path: promptFilePath)
        } else {
            let trimmedPrompt = (initialPrompt ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            promptShellArg = trimmedPrompt.isEmpty ? nil : Self.shellQuoted(promptArgument(trimmedPrompt))
        }
        let prompt: [String]
        if let promptShellArg {
            switch self {
            case .agy: prompt = ["-i", promptShellArg]
            case .claude, .cursor, .codex, .traex: prompt = ["--", promptShellArg]
            }
        } else {
            prompt = []
        }
        switch self {
        case .claude: return (["claude"] + quoted + ["--resume", sessionID] + prompt).joined(separator: " ")
        case .codex: return (["codex", "resume"] + quoted + [sessionID] + prompt).joined(separator: " ")
        case .traex: return (["traex", "resume"] + quoted + [sessionID] + prompt).joined(separator: " ")
        case .agy: return (["agy"] + quoted + ["--conversation", sessionID] + prompt).joined(separator: " ")
        case .cursor: return (["cursor-agent"] + quoted + ["--resume", sessionID] + prompt).joined(separator: " ")
        }
    }

    /// Launches a fresh interactive session of this coding agent with its preserved launch flags
    /// when a tab was running the CLI with no persisted session ID yet (e.g. brand-new conversation
    /// or immediately after `/clear` / `/new`). Scoped to the resumable CLIs for parity with `resumeCommand`.
    func freshLaunchCommand(
        arguments: [String] = [],
        skipPermissions: Bool = false
    ) -> String? {
        var preserved = Self.sanitizeResumeArguments(arguments, for: self)
        if skipPermissions,
           !Self.containsPermissionBypassArgument(preserved, for: self),
           let bypass = permissionBypassArguments {
            preserved.append(contentsOf: bypass)
        }
        let quoted = preserved.map(Self.shellQuoteArgument)
        switch self {
        case .claude: return (["claude"] + quoted).joined(separator: " ")
        case .codex: return (["codex"] + quoted).joined(separator: " ")
        case .traex: return (["traex"] + quoted).joined(separator: " ")
        case .agy: return (["agy"] + quoted).joined(separator: " ")
        case .cursor: return (["cursor-agent"] + quoted).joined(separator: " ")
        }
    }

    private static let nonInteractiveFreshFlags: Set<String> = [
        "-p", "--print", "--print-timeout", "--output-format", "--input-format",
        "-h", "--help", "-v", "--version",
    ]

    private static let nonInteractiveFreshSubcommands: Set<String> = [
        "exec", "mcp", "auth", "login", "logout", "config", "doctor",
        "update", "upgrade", "install", "uninstall", "setup-token",
        "migrate-installer", "completion", "completions", "sandbox",
        "app-server", "cloud", "debug", "features", "review", "apply",
        "help", "version", "status", "models", "whoami", "ls", "list",
    ]

    /// True when `rawArgs` represent an interactive coding-agent session rather than a one-shot
    /// headless (`-p`/`--print`/`exec`) or administrative (`mcp`/`login`/`--help`/`doctor`) command.
    static func isInteractiveFreshLaunchArguments(_ rawArgs: [String], for agent: CodingAgent) -> Bool {
        guard !rawArgs.isEmpty else { return true }
        let rules = resumeArgRules(for: agent)
        var index = 0
        var sawFirstPositional = false
        while index < rawArgs.count {
            let token = rawArgs[index]
            if token == "--" {
                break
            }
            if !token.hasPrefix("-") || token == "-" {
                if !sawFirstPositional {
                    sawFirstPositional = true
                    if nonInteractiveFreshSubcommands.contains(token.lowercased()) {
                        return false
                    }
                }
                index += 1
                continue
            }
            let eqIndex = token.firstIndex(of: "=")
            let rawFlag = eqIndex.map { String(token[..<$0]) } ?? token
            let lookupKey: String
            if agent == .agy, !rawFlag.hasPrefix("--"), rawFlag.count > 2 {
                lookupKey = "-" + rawFlag
            } else {
                lookupKey = rawFlag
            }
            if nonInteractiveFreshFlags.contains(rawFlag.lowercased())
                || nonInteractiveFreshFlags.contains(lookupKey.lowercased()) {
                return false
            }
            if eqIndex != nil {
                index += 1
                continue
            }
            if let rule = rules[lookupKey] {
                switch rule {
                case .keepBool, .dropBool:
                    index += 1
                case .keepSingle, .dropSingle:
                    index += (index + 1 < rawArgs.count) ? 2 : 1
                case .keepOptional, .dropOptional, .keepOptionalBoolLiteral:
                    if index + 1 < rawArgs.count, !rawArgs[index + 1].hasPrefix("-") {
                        index += 2
                    } else {
                        index += 1
                    }
                case .keepVariadic, .dropVariadic:
                    index += 1
                    while index < rawArgs.count, !rawArgs[index].hasPrefix("-") {
                        index += 1
                    }
                }
            } else {
                index += 1
            }
        }
        return true
    }

    /// Returns true if the running agent process group (`pid` / `foregroundGroup`) was started with
    /// any of this agent's permission-bypass ("YOLO") flags in its argv.
    func hasPermissionBypassArgument(pid: Int32, foregroundGroup: Int32) -> Bool {
        detectPermissionBypassInProcessGroup(pid: pid, foregroundGroup: foregroundGroup)
    }

    /// Captures all reusable, non-sensitive CLI launch arguments from the running agent process group.
    func captureResumeArguments(pid: Int32, foregroundGroup: Int32) -> [String] {
        detectResumeArgumentsInProcessGroup(pid: pid, foregroundGroup: foregroundGroup)
    }

    /// Fallback session locator when the agent's session registry / lockfile is not yet written
    /// (for instance while loading a large transcript or waiting on a startup prompt): recovers
    /// an explicit resumable session ID directly from the live agent process's `argv`.
    static func locateSessionFromProcessArguments(
        programName: String,
        pid: Int32,
        foregroundGroup: Int32
    ) -> (agent: CodingAgent, sessionID: String)? {
        guard let found = detectSessionFromProcessGroupArguments(programName: programName, pid: pid, foregroundGroup: foregroundGroup) else {
            return nil
        }
        return (agent: found.0, sessionID: found.1)
    }

    private static let resumableAgents: [CodingAgent] = [.claude, .codex, .traex, .agy, .cursor]

    private static func detectSessionFromProcessGroupArguments(
        programName: String,
        pid: Int32,
        foregroundGroup: Int32
    ) -> (CodingAgent, String)? {
        guard pid > 0 || foregroundGroup > 0 else { return nil }
        var candidates: [CodingAgent] = []
        if let detected = CodingAgent.detect(programName: programName), resumableAgents.contains(detected) {
            candidates.append(detected)
        }
        for agent in resumableAgents where !candidates.contains(agent) {
            candidates.append(agent)
        }
        var state = ArgvSessionFallbackState(candidates: candidates)
        withUnsafeMutablePointer(to: &state) { statePtr in
            _ = tc_process_group_foreach_argv(pid, foregroundGroup, { execPtr, argc, argvPtr, rawCtx in
                guard let rawCtx, let argvPtr, argc > 0 else { return false }
                let state = rawCtx.assumingMemoryBound(to: ArgvSessionFallbackState.self)
                let execPath = execPtr.map { String(cString: $0) } ?? ""
                var argv: [String] = []
                argv.reserveCapacity(Int(argc))
                for index in 0..<Int(argc) {
                    if let argPtr = argvPtr[index] {
                        argv.append(String(cString: argPtr))
                    }
                }
                for agent in state.pointee.candidates {
                    guard let cliArgs = agent.extractCLIArguments(execPath: execPath, argv: argv),
                          let sessionID = CodingAgent.extractSessionID(fromCLIArguments: cliArgs, for: agent) else {
                        continue
                    }
                    state.pointee.match = (agent, sessionID)
                    return true
                }
                return false
            }, statePtr)
        }
        return state.match
    }

    /// Extracts an explicit resumable session ID from a running agent's CLI arguments
    /// (e.g. `claude --resume <id>`, `codex resume <id>`, `traex resume <id>`, `agy --conversation <id>`,
    /// `cursor-agent --resume <id>`). Returns nil for `--continue`/`--last`/`fork` or invalid IDs.
    static func extractSessionID(fromCLIArguments rawArgs: [String], for agent: CodingAgent) -> String? {
        guard !rawArgs.isEmpty else { return nil }
        let rules = resumeArgRules(for: agent)
        var inResumeSubcommand = false
        var matchedID: String? = nil
        var index = 0

        func accept(_ candidate: String) {
            if isResumableSessionID(candidate) {
                matchedID = candidate
            }
        }

        while index < rawArgs.count {
            let token = rawArgs[index]
            if token == "--" {
                break
            }

            if !token.hasPrefix("-") || token == "-" {
                if agent == .codex || agent == .traex {
                    if !inResumeSubcommand {
                        if token == "resume" {
                            inResumeSubcommand = true
                            index += 1
                            continue
                        }
                        // Non-resume subcommand (`fork`, `exec`, etc.) or initial prompt: stop.
                        break
                    } else {
                        accept(token)
                        return matchedID
                    }
                }
                index += 1
                continue
            }

            let eqIndex = token.firstIndex(of: "=")
            let rawFlag = eqIndex.map { String(token[..<$0]) } ?? token
            let inlineValue = eqIndex.map { String(token[token.index(after: $0)...]) }
            let lookupKey: String
            if agent == .agy, !rawFlag.hasPrefix("--"), rawFlag.count > 2 {
                lookupKey = "-" + rawFlag
            } else {
                lookupKey = rawFlag
            }

            let isSessionIDFlag: Bool
            switch agent {
            case .claude:
                isSessionIDFlag = (lookupKey == "--resume" || lookupKey == "-r" || lookupKey == "--session-id")
            case .traex:
                isSessionIDFlag = (lookupKey == "--resume" || lookupKey == "--session-id")
            case .agy:
                isSessionIDFlag = (lookupKey == "--conversation" || lookupKey == "-r" || lookupKey == "--resume")
            case .cursor:
                isSessionIDFlag = (lookupKey == "--resume")
            case .codex:
                isSessionIDFlag = false
            }

            if isSessionIDFlag {
                if let inlineValue {
                    accept(inlineValue)
                    index += 1
                } else if index + 1 < rawArgs.count, !rawArgs[index + 1].hasPrefix("-") {
                    accept(rawArgs[index + 1])
                    index += 2
                } else {
                    index += 1
                }
                continue
            }

            if let rule = rules[lookupKey] {
                switch rule {
                case .keepBool, .dropBool:
                    index += 1
                case .keepSingle, .dropSingle:
                    index += (inlineValue != nil) ? 1 : min(2, rawArgs.count - index)
                case .keepOptional:
                    if inlineValue != nil {
                        index += 1
                    } else if index + 1 < rawArgs.count,
                              !rawArgs[index + 1].hasPrefix("-"),
                              !rawArgs[index + 1].contains(where: \.isWhitespace) {
                        index += 2
                    } else {
                        index += 1
                    }
                case .keepOptionalBoolLiteral:
                    if inlineValue != nil {
                        index += 1
                    } else if index + 1 < rawArgs.count,
                              optionalBoolLiterals.contains(rawArgs[index + 1].lowercased()) {
                        index += 2
                    } else {
                        index += 1
                    }
                case .dropOptional:
                    if inlineValue != nil {
                        index += 1
                    } else if index + 1 < rawArgs.count, !rawArgs[index + 1].hasPrefix("-") {
                        index += 2
                    } else {
                        index += 1
                    }
                case .keepVariadic, .dropVariadic:
                    if inlineValue != nil {
                        index += 1
                    } else {
                        var next = index + 1
                        while next < rawArgs.count, !rawArgs[next].hasPrefix("-") {
                            next += 1
                        }
                        index = next
                    }
                }
            } else {
                index += 1
            }
        }
        return matchedID
    }

    private func detectResumeArgumentsInProcessGroup(pid: Int32, foregroundGroup: Int32) -> [String] {
        guard pid > 0 || foregroundGroup > 0 else { return [] }
        var state = ArgvCaptureState(agent: self)
        withUnsafeMutablePointer(to: &state) { statePtr in
            _ = tc_process_group_foreach_argv(pid, foregroundGroup, { execPtr, argc, argvPtr, rawCtx in
                guard let rawCtx, let argvPtr, argc > 0 else { return false }
                let state = rawCtx.assumingMemoryBound(to: ArgvCaptureState.self)
                let execPath = execPtr.map { String(cString: $0) } ?? ""
                var argv: [String] = []
                argv.reserveCapacity(Int(argc))
                for index in 0..<Int(argc) {
                    if let argPtr = argvPtr[index] {
                        argv.append(String(cString: argPtr))
                    }
                }
                guard let cliArgs = state.pointee.agent.extractCLIArguments(execPath: execPath, argv: argv) else {
                    return false
                }
                state.pointee.extracted = CodingAgent.sanitizeResumeArguments(cliArgs, for: state.pointee.agent)
                return true
            }, statePtr)
        }
        return state.extracted ?? []
    }

    /// Extracts the CLI arguments belonging to `self` from a process's `(execPath, argv)` pair,
    /// stripping runtime wrappers (`node`, `bun`, `env`, wrapper shell scripts, `exec -a` Node preludes).
    /// Returns nil when the process does not correspond to this agent.
    func extractCLIArguments(execPath: String, argv: [String]) -> [String]? {
        guard !argv.isEmpty else { return nil }
        let argv0Base = Self.normalizedBasename(argv[0])
        let execBase = Self.normalizedBasename(execPath)

        // `env [flags] [VAR=VAL ...] <command> [args...]`
        if argv0Base == "env" {
            var index = 1
            while index < argv.count {
                let token = argv[index]
                if token == "--" {
                    index += 1
                    break
                } else if token == "-u" || token == "-S" || token == "-C" || token == "-P" {
                    index += 2
                } else if token.hasPrefix("-") {
                    index += 1
                } else if token.contains("=") && !token.hasPrefix("=") {
                    index += 1
                } else {
                    break
                }
            }
            guard index < argv.count else { return nil }
            return extractCLIArguments(execPath: "", argv: Array(argv[index...]))
        }

        // Standard JS/script runtime invocation: `node [--node-flags...] /path/to/cli.js [args...]`
        if Self.isJSRuntime(argv0Base) {
            guard let scriptIndex = Self.findJSScriptIndex(in: argv, startIndex: 1) else { return nil }
            let script = argv[scriptIndex]
            guard matchesExecutable(script) || matchesAgentPath(script) else { return nil }
            return Array(argv[(scriptIndex + 1)...])
        }

        // Wrapper shell script invocation: `/bin/sh /path/to/claude [args...]`
        // Note: `sh -c ...` has `argv[1] == "-c"`, so it never matches here.
        if Self.isShellRuntime(argv0Base) {
            guard argv.count >= 2, !argv[1].hasPrefix("-"), matchesExecutable(argv[1]) else { return nil }
            return Array(argv[2...])
        }

        // Direct native executable OR `exec -a "$0" node [--node-flags...] index.js [args...]` (e.g. cursor-agent)
        guard matchesExecutable(argv[0]) || matchesExecutable(execPath) || matchesAgentPath(execPath) else {
            return nil
        }
        // `exec -a "$0" node [node flags] index.js [user args]` keeps the user's command as argv[0] but
        // puts the launcher's own Node flags (`--disable-sigusr1 --use-system-ca`) before the script;
        // they belong to Node, and the agent's CLI rejects them.
        if Self.isJSRuntime(execBase),
           let scriptIndex = Self.findJSScriptIndex(in: argv, startIndex: 1)
               ?? Self.findPreludedJSScriptIndex(in: argv, startIndex: 1) {
            return Array(argv[(scriptIndex + 1)...])
        }
        return Array(argv[1...])
    }

    /// Whether this agent's process (`execPath`, `argv`) is a Claude Code started by a launcher
    /// of its own (an `argv[0]` such as `claude-work`: not `claude`, an interpreter, a shell,
    /// `env`, nor a versioned binary such as `2.1.339`), whose conversation is reopened only by
    /// hand. Account, backend and config variables that differ from what a new terminal gets are
    /// judged by the server against the login shell (`agent.resume_by_hand`), never here.
    func startedByOwnLauncher(execPath: String, argv: [String]) -> Bool {
        guard self == .claude, extractCLIArguments(execPath: execPath, argv: argv) != nil else { return false }
        let base = Self.normalizedBasename(argv[0])
        return !(base == "claude" || base == "env" || Self.isJSRuntime(base) || Self.isShellRuntime(base)
            || Self.isPythonRuntime(base) || Self.isVersionNumber(base))
    }

    /// `python`, `python3`, `python3.12`.
    private static func isPythonRuntime(_ name: String) -> Bool {
        name.hasPrefix("python") && name.dropFirst("python".count).allSatisfy { $0 == "." || ("0"..."9").contains($0) }
    }

    /// A versioned binary's name, such as Claude Code's `2.1.339`.
    private static func isVersionNumber(_ name: String) -> Bool {
        let parts = name.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count > 1 && parts.allSatisfy { !$0.isEmpty && $0.allSatisfy { ("0"..."9").contains($0) } }
    }

    private static func normalizedBasename(_ path: String) -> String {
        guard !path.isEmpty else { return "" }
        let raw = path.split(separator: "/").last.map(String.init) ?? path
        let stripped = raw.hasPrefix("-") ? String(raw.dropFirst()) : raw
        return stripped.lowercased()
    }

    private static func isJSRuntime(_ name: String) -> Bool {
        name == "node" || name == "nodejs" || name == "bun" || name == "deno"
    }

    private static func isShellRuntime(_ name: String) -> Bool {
        name == "sh" || name == "bash" || name == "zsh" || name == "dash"
    }

    private static func findJSScriptIndex(in argv: [String], startIndex: Int) -> Int? {
        var index = startIndex
        while index < argv.count {
            let token = argv[index]
            if token == "--" {
                let next = index + 1
                return next < argv.count ? next : nil
            }
            if !token.hasPrefix("-") {
                let lower = token.lowercased()
                let isScript = lower.hasSuffix(".js") || lower.hasSuffix(".mjs") || lower.hasSuffix(".cjs")
                    || lower.hasSuffix(".ts") || token.contains("/")
                return isScript ? index : nil
            }
            let flagName = token.split(separator: "=", maxSplits: 1).first.map(String.init) ?? token
            let hasEquals = token.contains("=")
            if jsRuntimeValueFlags.contains(flagName) {
                index += hasEquals ? 1 : 2
            } else if isJSRuntimeFlag(flagName) {
                index += 1
            } else {
                return nil
            }
        }
        return nil
    }

    /// The script of an `exec -a` Node prelude whose runtime flags are not all known: the first
    /// `.js`/`.mjs`/`.cjs` token. Only for a process already known to be the agent, whose own entry
    /// point comes before any of the user's arguments.
    private static func findPreludedJSScriptIndex(in argv: [String], startIndex: Int) -> Int? {
        var index = startIndex
        while index < argv.count {
            let token = argv[index]
            if token == "--" { return nil }
            let lower = token.lowercased()
            if !token.hasPrefix("-"),
               lower.hasSuffix(".js") || lower.hasSuffix(".mjs") || lower.hasSuffix(".cjs") {
                return index
            }
            index += 1
        }
        return nil
    }

    private static let jsRuntimeValueFlags: Set<String> = [
        "-r", "--require", "--import", "--loader", "--experimental-loader",
        "-C", "--conditions", "--env-file", "--env-file-if-exists",
        "--diagnostic-dir", "--redirect-warnings", "--heapsnapshot-signal",
        "--title", "--max-old-space-size", "--max-semi-space-size",
        "--inspect", "--inspect-brk", "--preload", "--config", "--cwd"
    ]

    private static func isJSRuntimeFlag(_ flagName: String) -> Bool {
        if jsRuntimeBoolFlags.contains(flagName) { return true }
        return flagName.hasPrefix("--experimental-")
            || flagName.hasPrefix("--no-experimental-")
            || flagName.hasPrefix("--tls-")
            || flagName.hasPrefix("--openssl-")
            || flagName.hasPrefix("--dns-")
            || flagName.hasPrefix("--disable-proto")
            || flagName.hasPrefix("--v8-")
    }

    private static let jsRuntimeBoolFlags: Set<String> = [
        "--use-system-ca", "--use-bundled-ca", "--use-openssl-ca",
        "--no-warnings", "--no-deprecation", "--trace-deprecation",
        "--throw-deprecation", "--enable-source-maps", "--expose-gc",
        "--frozen-intrinsics", "--preserve-symlinks", "--preserve-symlinks-main",
        "--disable-sigusr1", "--disable-wasm-trap-handler", "--no-addons", "--no-global-search-paths",
        "--smol", "--bun"
    ]

    private func matchesExecutable(_ token: String) -> Bool {
        let base = Self.normalizedBasename(token)
        guard !base.isEmpty else { return false }
        switch self {
        case .claude: return base == "claude" || base == "claude-code"
        case .codex: return base == "codex"
        case .traex: return base == "traex" || base == "trae" || base == "traecli" || base == "trae-cli" || base == "trae-agent"
        case .agy: return base == "agy" || base == "antigravity" || base == "antigravity-cli"
        case .cursor: return base == "cursor-agent" || base == "agent"
        }
    }

    private func matchesAgentPath(_ path: String) -> Bool {
        guard !path.isEmpty else { return false }
        let parts = Set(path.lowercased().split(separator: "/").map(String.init))
        switch self {
        case .claude: return parts.contains("claude") || parts.contains("claude-code")
        case .codex: return parts.contains("codex")
        case .traex: return parts.contains("traex") || parts.contains("traecli") || parts.contains("trae-cli") || parts.contains("trae-agent")
        case .agy: return parts.contains("antigravity-cli") || parts.contains("agy")
        case .cursor: return parts.contains("cursor-agent")
        }
    }

    /// Filters raw CLI arguments into safe, reusable interactive-session flags for `agent`:
    /// drops session-selection flags (`--resume`, `--continue`, `--last`, `--conversation`, `--fork-session`),
    /// worktree/one-shot/non-interactive flags (`-w`, `-p/--print`, `-i/--image`, `--output-format`),
    /// credentials (`--api-key`, `-H/--header`), positional prompts/subcommands, and unsafe control characters.
    static func sanitizeResumeArguments(_ rawArgs: [String], for agent: CodingAgent) -> [String] {
        guard !rawArgs.isEmpty else { return [] }
        var rules = resumeArgRules(for: agent)
        // The hosted endpoint belongs to one fugue-server run. Strip its flags both when
        // capturing argv and when replaying older snapshots. A user-supplied remote stays.
        if agent == .codex || agent == .traex {
            let options = rawArgs.prefix { $0 != "--" }
            let hosted = options.indices.contains { i in
                options[i] == "--remote-auth-token-env=FUGUE_APP_SERVER_TOKEN"
                    || (options[i] == "--remote-auth-token-env" && i + 1 < options.endIndex
                        && options[i + 1] == "FUGUE_APP_SERVER_TOKEN")
            }
            if hosted {
                rules["--remote"] = .dropSingle
                rules["--remote-auth-token-env"] = .dropSingle
            }
        }
        // Cursor's CLI (commander) exits on an option it does not know, so only flags its `--help`
        // lists are kept for it; Claude and agy forward future long flags.
        let allowUnknownLongFlags = (agent == .claude || agent == .agy)
        let maxTokens = 64
        let maxTotalChars = 4096

        var result: [String] = []
        var totalChars = 0

        func appendIfWithinBudget(_ tokens: [String]) {
            guard !tokens.isEmpty, result.count + tokens.count <= maxTokens else { return }
            guard tokens.allSatisfy(isSafeArgumentToken) else { return }
            let added = tokens.reduce(0) { $0 + $1.count + 1 }
            guard totalChars + added <= maxTotalChars else { return }
            result.append(contentsOf: tokens)
            totalChars += added
        }

        var index = 0
        while index < rawArgs.count {
            let token = rawArgs[index]
            if token == "--" {
                // Everything after `--` is a positional argument (e.g. initial prompt).
                break
            }
            guard token.hasPrefix("-"), token.count > 1 else {
                // Drop positional arguments (subcommands like `resume`/`fork`, old session IDs, initial prompts).
                index += 1
                continue
            }

            let eqIndex = token.firstIndex(of: "=")
            let rawFlag = eqIndex.map { String(token[..<$0]) } ?? token
            let inlineValue = eqIndex.map { String(token[token.index(after: $0)...]) }

            // Go's `flag` package (`agy`) accepts both `-model` and `--model`.
            let lookupKey: String
            if agent == .agy, !rawFlag.hasPrefix("--"), rawFlag.count > 2 {
                lookupKey = "-" + rawFlag
            } else {
                lookupKey = rawFlag
            }

            if let rule = rules[lookupKey] {
                let emittedFlag = (agent == .agy && lookupKey != rawFlag) ? lookupKey : rawFlag
                let emittedToken = inlineValue.map { "\(emittedFlag)=\($0)" } ?? emittedFlag
                switch rule {
                case .keepBool:
                    appendIfWithinBudget([emittedToken])
                    index += 1
                case .keepSingle:
                    if inlineValue != nil {
                        appendIfWithinBudget([emittedToken])
                        index += 1
                    } else if index + 1 < rawArgs.count {
                        let value = rawArgs[index + 1]
                        appendIfWithinBudget([emittedFlag, value])
                        index += 2
                    } else {
                        index += 1
                    }
                case .keepOptional:
                    if inlineValue != nil {
                        appendIfWithinBudget([emittedToken])
                        index += 1
                    } else if index + 1 < rawArgs.count,
                              !rawArgs[index + 1].hasPrefix("-"),
                              !rawArgs[index + 1].contains(where: \.isWhitespace) {
                        appendIfWithinBudget([emittedFlag, rawArgs[index + 1]])
                        index += 2
                    } else {
                        appendIfWithinBudget([emittedFlag])
                        index += 1
                    }
                case .keepOptionalBoolLiteral:
                    if inlineValue != nil {
                        appendIfWithinBudget([emittedToken])
                        index += 1
                    } else if index + 1 < rawArgs.count,
                              optionalBoolLiterals.contains(rawArgs[index + 1].lowercased()) {
                        appendIfWithinBudget([emittedFlag, rawArgs[index + 1]])
                        index += 2
                    } else {
                        appendIfWithinBudget([emittedFlag])
                        index += 1
                    }
                case .keepVariadic:
                    if inlineValue != nil {
                        appendIfWithinBudget([emittedToken])
                        index += 1
                    } else {
                        var values: [String] = []
                        var next = index + 1
                        while next < rawArgs.count, !rawArgs[next].hasPrefix("-") {
                            values.append(rawArgs[next])
                            next += 1
                        }
                        if !values.isEmpty {
                            appendIfWithinBudget([emittedFlag] + values)
                        }
                        index = next
                    }
                case .dropBool:
                    index += 1
                case .dropSingle:
                    index += (inlineValue != nil) ? 1 : min(2, rawArgs.count - index)
                case .dropOptional:
                    if inlineValue != nil {
                        index += 1
                    } else if index + 1 < rawArgs.count, !rawArgs[index + 1].hasPrefix("-") {
                        index += 2
                    } else {
                        index += 1
                    }
                case .dropVariadic:
                    if inlineValue != nil {
                        index += 1
                    } else {
                        var next = index + 1
                        while next < rawArgs.count, !rawArgs[next].hasPrefix("-") {
                            next += 1
                        }
                        index = next
                    }
                }
                continue
            }

            // Unknown flag: forward future non-sensitive `--flag=value` or unambiguous boolean `--flag`
            // on single-command CLIs (claude/agy), never on strict CLIs (codex/traex/cursor), and never
            // a Node runtime flag a wrapper put in the agent's argv (`--disable-sigusr1`).
            if allowUnknownLongFlags,
               lookupKey.hasPrefix("--"),
               !isSensitiveFlagName(lookupKey),
               !isJSRuntimeFlag(lookupKey) {
                if inlineValue != nil {
                    appendIfWithinBudget([token])
                } else if index + 1 >= rawArgs.count || rawArgs[index + 1].hasPrefix("-") {
                    appendIfWithinBudget([token])
                }
            }
            index += 1
        }

        return result
    }

    private static let optionalBoolLiterals: Set<String> = [
        "true", "false", "1", "0", "yes", "no", "on", "off"
    ]

    private static func isSafeArgumentToken(_ value: String) -> Bool {
        guard value.count <= 2048 else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            scalar.value >= 0x20 && scalar.value != 0x7F
        }
    }

    private static func isSensitiveFlagName(_ flag: String) -> Bool {
        let lower = flag.drop(while: { $0 == "-" }).lowercased()
        return lower.contains("api-key")
            || lower.contains("apikey")
            || lower.contains("secret")
            || lower.contains("password")
            || lower.contains("passwd")
            || lower.contains("token")
            || lower.contains("credential")
            || lower.contains("cookie")
            || lower.contains("header")
            || lower.contains("auth")
    }

    private static func resumeArgRules(for agent: CodingAgent) -> [String: ResumeArgRule] {
        switch agent {
        case .claude:
            return [
                // Keep (boolean)
                "--dangerously-skip-permissions": .keepBool,
                "--allow-dangerously-skip-permissions": .keepBool,
                "--ax-screen-reader": .keepBool,
                "--bare": .keepBool,
                "--brief": .keepBool,
                "--chrome": .keepBool,
                "--no-chrome": .keepBool,
                "--disable-slash-commands": .keepBool,
                "--exclude-dynamic-system-prompt-sections": .keepBool,
                "--ide": .keepBool,
                "--restricted": .keepBool,
                "--safe-mode": .keepBool,
                "--strict-mcp-config": .keepBool,
                "--verbose": .keepBool,
                // Keep (single value)
                "--agent": .keepSingle,
                "--agents": .keepSingle,
                "--append-system-prompt": .keepSingle,
                "--append-system-prompt-file": .keepSingle,
                "--autocompact": .keepSingle,
                "--debug-file": .keepSingle,
                "--effort": .keepSingle,
                "--fallback-model": .keepSingle,
                "--model": .keepSingle,
                "-n": .keepSingle,
                "--name": .keepSingle,
                "--permission-mode": .keepSingle,
                "--plugin-dir": .keepSingle,
                "--plugin-url": .keepSingle,
                "--remote-control-session-name-prefix": .keepSingle,
                "--setting-sources": .keepSingle,
                "--settings": .keepSingle,
                "--system-prompt": .keepSingle,
                "--system-prompt-file": .keepSingle,
                "--system-prompt-snapshot": .keepSingle,
                // Keep (optional value)
                "-d": .keepOptional,
                "--debug": .keepOptional,
                "--remote-control": .keepOptional,
                "--prompt-suggestions": .keepOptionalBoolLiteral,
                // Keep (variadic)
                "--add-dir": .keepVariadic,
                "--allowedTools": .keepVariadic,
                "--allowed-tools": .keepVariadic,
                "--betas": .keepVariadic,
                "--disallowedTools": .keepVariadic,
                "--disallowed-tools": .keepVariadic,
                "--mcp-config": .keepVariadic,
                "--tools": .keepVariadic,
                // Drop (session selection, lifecycle, worktree, cloud, print-only, help)
                "-r": .dropOptional,
                "--resume": .dropOptional,
                "-c": .dropBool,
                "--continue": .dropBool,
                "--session-id": .dropSingle,
                "--fork-session": .dropBool,
                "--from-pr": .dropOptional,
                "--teleport": .dropOptional,
                "--cloud": .dropOptional,
                "--environment": .dropSingle,
                "--bg": .dropBool,
                "--background": .dropBool,
                "--desktop": .dropBool,
                "-w": .dropOptional,
                "--worktree": .dropOptional,
                "--tmux": .dropBool,
                "-p": .dropBool,
                "--print": .dropBool,
                "--output-format": .dropSingle,
                "--input-format": .dropSingle,
                "--json-schema": .dropSingle,
                "--max-budget-usd": .dropSingle,
                "--permission-prompts": .dropSingle,
                "--no-session-persistence": .dropBool,
                "--include-partial-messages": .dropBool,
                "--include-hook-events": .dropBool,
                "--forward-subagent-text": .dropBool,
                "--replay-user-messages": .dropBool,
                "--file": .dropVariadic,
                "-h": .dropBool,
                "--help": .dropBool,
                "-v": .dropBool,
                "--version": .dropBool,
            ]
        case .codex:
            return [
                // Keep (boolean, verified on `codex resume`)
                "--oss": .keepBool,
                "--approve-for-me": .keepBool,
                "--dangerously-bypass-approvals-and-sandbox": .keepBool,
                "--yolo": .keepBool,
                "--dangerously-bypass-hook-trust": .keepBool,
                "--strict-config": .keepBool,
                "--search": .keepBool,
                "--no-alt-screen": .keepBool,
                "--no-daemon": .keepBool,
                // Keep (single value, verified on `codex resume`)
                "-c": .keepSingle,
                "--config": .keepSingle,
                "-m": .keepSingle,
                "--model": .keepSingle,
                "-p": .keepSingle,
                "--profile": .keepSingle,
                "-s": .keepSingle,
                "--sandbox": .keepSingle,
                "-a": .keepSingle,
                "--ask-for-approval": .keepSingle,
                "--enable": .keepSingle,
                "--disable": .keepSingle,
                "--add-dir": .keepSingle,
                "--local-provider": .keepSingle,
                // A user's own remote stays; the hosted endpoint (FUGUE_APP_SERVER_TOKEN) is
                // stripped in sanitizeResumeArguments, and fugue-server re-attaches the current
                // one only when Codex hosting is opted in.
                "--remote": .keepSingle,
                "--remote-auth-token-env": .keepSingle,
                "-C": .keepSingle,
                "--cd": .keepSingle,
                // Drop
                "--last": .dropBool,
                "--all": .dropBool,
                "--include-non-interactive": .dropBool,
                "-i": .dropVariadic,
                "--image": .dropVariadic,
                "--worktree": .dropBool,
                "-h": .dropBool,
                "--help": .dropBool,
                "-V": .dropBool,
                "--version": .dropBool,
            ]
        case .traex:
            return [
                // Keep (boolean, verified on `traex resume`)
                "--oss": .keepBool,
                "-y": .keepBool,
                "--dangerously-bypass-approvals-and-sandbox": .keepBool,
                "--dangerously-bypass-hook-trust": .keepBool,
                "--strict-config": .keepBool,
                "--no-daemon": .keepBool,
                "--search": .keepBool,
                "--no-alt-screen": .keepBool,
                // Keep (single value, verified on `traex resume`)
                "-c": .keepSingle,
                "--config": .keepSingle,
                "--enable": .keepSingle,
                "--disable": .keepSingle,
                "--remote": .keepSingle,
                "--remote-auth-token-env": .keepSingle,
                "-m": .keepSingle,
                "--model": .keepSingle,
                "--local-provider": .keepSingle,
                "-p": .keepSingle,
                "--profile": .keepSingle,
                "--permission-mode": .keepSingle,
                "-s": .keepSingle,
                "--sandbox": .keepSingle,
                "-C": .keepSingle,
                "--cd": .keepSingle,
                "--add-dir": .keepSingle,
                "-a": .keepSingle,
                "--ask-for-approval": .keepSingle,
                "--allowed-tool": .keepSingle,
                "--disallowed-tool": .keepSingle,
                // Drop (session selection, worktree, ACP, root-only flags, help)
                "--last": .dropBool,
                "--all": .dropBool,
                "--include-non-interactive": .dropBool,
                "-i": .dropVariadic,
                "--image": .dropVariadic,
                "-w": .dropOptional,
                "--worktree": .dropOptional,
                "--worktree-base": .dropSingle,
                "--worktree-mode": .dropSingle,
                "--resume": .dropOptional,
                "--session-id": .dropSingle,
                "--acp": .dropBool,
                "--disabled-tool": .dropSingle,
                "--shell-tool-timeout": .dropSingle,
                "-h": .dropBool,
                "--help": .dropBool,
                "-v": .dropBool,
                "-V": .dropBool,
                "--version": .dropBool,
            ]
        case .agy:
            return [
                // Keep (boolean)
                "--dangerously-skip-permissions": .keepBool,
                "--disable-slash-commands": .keepBool,
                "--remote-agent": .keepBool,
                "--remote-control": .keepBool,
                "--sandbox": .keepBool,
                // Keep (single value)
                "--add-dir": .keepSingle,
                "--agent": .keepSingle,
                "--effort": .keepSingle,
                "--log-file": .keepSingle,
                "--mode": .keepSingle,
                "--model": .keepSingle,
                "--project": .keepSingle,
                "--settings": .keepSingle,
                // Drop
                "-c": .dropBool,
                "--continue": .dropBool,
                "--conversation": .dropSingle,
                "-r": .dropSingle,
                "--resume": .dropSingle,
                "-i": .dropSingle,
                "--prompt-interactive": .dropSingle,
                "-p": .dropSingle,
                "--print": .dropSingle,
                "--prompt": .dropSingle,
                "--new-project": .dropBool,
                "--input-format": .dropSingle,
                "--output-format": .dropSingle,
                "--print-timeout": .dropSingle,
                "--json-schema": .dropSingle,
                "-h": .dropBool,
                "--help": .dropBool,
                "-v": .dropBool,
                "--version": .dropBool,
            ]
        case .cursor:
            return [
                // Keep (boolean)
                "--plan": .keepBool,
                "-f": .keepBool,
                "--force": .keepBool,
                "--yolo": .keepBool,
                "--auto-review": .keepBool,
                "--approve-mcps": .keepBool,
                "--trust": .keepBool,
                // Keep (single value)
                "-e": .keepSingle,
                "--endpoint": .keepSingle,
                "--mode": .keepSingle,
                "--model": .keepSingle,
                "--sandbox": .keepSingle,
                "--workspace": .keepSingle,
                "--add-dir": .keepSingle,
                "--plugin-dir": .keepSingle,
                // Drop (secrets, session selection, print-only, worktree, help)
                "--api-key": .dropSingle,
                "-H": .dropSingle,
                "--header": .dropSingle,
                "-p": .dropBool,
                "--print": .dropBool,
                "--output-format": .dropSingle,
                "--stream-partial-output": .dropBool,
                "--resume": .dropOptional,
                "--continue": .dropBool,
                "--list-models": .dropBool,
                "-w": .dropOptional,
                "--worktree": .dropOptional,
                "--worktree-base": .dropSingle,
                "--skip-worktree-setup": .dropBool,
                "-h": .dropBool,
                "--help": .dropBool,
                "-v": .dropBool,
                "--version": .dropBool,
            ]
        }
    }

    /// Returns true when `args` already contains one of `agent`'s permission-bypass ("YOLO") flags.
    static func containsPermissionBypassArgument(_ args: [String], for agent: CodingAgent) -> Bool {
        func has(_ flag: String, value: String? = nil) -> Bool {
            for (index, token) in args.enumerated() {
                if let value {
                    if token == "\(flag)=\(value)" { return true }
                    if token == flag, index + 1 < args.count, args[index + 1] == value { return true }
                } else if token == flag {
                    return true
                }
            }
            return false
        }
        switch agent {
        case .claude:
            return has("--dangerously-skip-permissions")
                || has("--permission-mode", value: "bypassPermissions")
        case .agy:
            return has("--dangerously-skip-permissions")
        case .codex:
            return has("--dangerously-bypass-approvals-and-sandbox") || has("--yolo")
        case .traex:
            return has("--permission-mode", value: "bypass_permissions")
                || has("--dangerously-bypass-approvals-and-sandbox")
                || has("-y")
        case .cursor:
            return has("--yolo") || has("--force") || has("-f")
        }
    }

    /// POSIX-safe single-quoting for shell arguments. Keeps simple bare tokens unquoted,
    /// and quotes only the value part of `--flag=value` when the flag name is bare-safe.
    static func shellQuoteArgument(_ value: String) -> String {
        AgentShellQuoting.quotedArgument(value)
    }

    private func detectPermissionBypassInProcessGroup(pid: Int32, foregroundGroup: Int32) -> Bool {
        guard pid > 0 || foregroundGroup > 0 else { return false }
        func hasFlag(_ flag: String, value: String? = nil) -> Bool {
            flag.withCString { fPtr in
                if let value {
                    return value.withCString { vPtr in
                        tc_process_group_has_arg(pid, foregroundGroup, fPtr, vPtr)
                    }
                }
                return tc_process_group_has_arg(pid, foregroundGroup, fPtr, nil)
            }
        }
        switch self {
        case .claude:
            return hasFlag("--dangerously-skip-permissions")
                || hasFlag("--permission-mode", value: "bypassPermissions")
        case .agy:
            return hasFlag("--dangerously-skip-permissions")
        case .codex:
            return hasFlag("--dangerously-bypass-approvals-and-sandbox") || hasFlag("--yolo")
        case .traex:
            return hasFlag("--permission-mode", value: "bypass_permissions")
                || hasFlag("--dangerously-bypass-approvals-and-sandbox")
                || hasFlag("-y")
        case .cursor:
            return hasFlag("--yolo") || hasFlag("--force") || hasFlag("-f")
        }
    }

    /// Flags that start the agent without asking before each tool call or command ("YOLO").
    /// nil when the agent has none.
    var permissionBypassArguments: [String]? {
        switch self {
        case .claude, .agy: return ["--dangerously-skip-permissions"]
        case .codex: return ["--dangerously-bypass-approvals-and-sandbox"]
        case .traex: return ["--permission-mode", "bypass_permissions"]
        case .cursor: return ["--yolo"]
        }
    }

    static func isResumableSessionID(_ value: String) -> Bool {
        !value.isEmpty && value.count <= 128 && !value.hasPrefix("-")
            && value.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "-_.".unicodeScalars.contains($0)) }
    }
}
