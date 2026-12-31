import Foundation
import FugueCodingAgents
import FugueFoundation

/// Settings › Integrations › Coding Agents toggle (off by default): when a coding agent tab
/// starts a fresh conversation via `/clear`, `/new`, or `/reset`, temporarily label the tab
/// using the configured template (default `new · {{group}} · {{agent}}`) until the agent renames
/// it or emits a new dynamic session title.
enum SessionClearTabNamingPreference {
    static let enabledKey = "resetTabNameOnSessionClear"
    static let templateKey = "sessionClearTabNameTemplate"
    static let defaultTemplate = "new · {{group}} · {{agent}}"
    static let didChange = Notification.Name("FugueResetTabNameOnSessionClearPreferenceChanged")

    static func isEnabled(_ defaults: UserDefaults) -> Bool {
        defaults.object(forKey: enabledKey) as? Bool ?? false
    }

    static func setEnabled(_ enabled: Bool, defaults: UserDefaults) {
        guard enabled != isEnabled(defaults) else { return }
        defaults.set(enabled, forKey: enabledKey)
        NotificationCenter.default.post(name: didChange, object: defaults)
    }

    /// Raw stored template string (preserves an intentionally blank string while editing in
    /// Settings; falls back to `defaultTemplate` when the key has never been written).
    static func rawTemplate(_ defaults: UserDefaults) -> String {
        defaults.string(forKey: templateKey) ?? defaultTemplate
    }

    /// Active template used for rendering placeholders (blank/whitespace falls back to `defaultTemplate`).
    static func effectiveTemplate(_ defaults: UserDefaults) -> String {
        let raw = rawTemplate(defaults)
        return raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? defaultTemplate : raw
    }

    static func setTemplate(_ template: String, defaults: UserDefaults) {
        guard template != rawTemplate(defaults) else { return }
        defaults.set(template, forKey: templateKey)
        NotificationCenter.default.post(name: didChange, object: defaults)
    }
}

/// Tracks a temporary `new · <workspaceName> · <Agent>` tab label applied after a coding agent
/// session clear so Fugue can yield it back to dynamic titles when the next conversation names
/// itself, preserve the pre-clear tab label for Feishu clear cards, and refresh it if the
/// workspace is renamed.
struct TabClearPlaceholder: Equatable, Sendable {
    var label: String
    var paneID: UUID
    var baselinePaneTitle: String
    var previousTabLabel: String?
    var agent: CodingAgent?
    var sawResetTitle: Bool = false
    var appliedAt: Date = Date()
}

/// Pure formatting, recognition, and yield rules for `new · <workspaceName> · <Agent>` tab clear placeholders.
enum SessionClearTabNaming {
    static let maxTabLabelScalars = 128
    static let placeholderPrefix = "new · "
    static let barePlaceholder = "new"

    private static let shellBinaryNames: Set<String> = [
        "sh", "bash", "zsh", "fish", "csh", "tcsh", "ksh", "dash", "nu", "pwsh", "login", "fugueptylauncher",
    ]
    private static let leadingSpinnerDingbats: Set<Unicode.Scalar> = Set("✢✳✶✻✽◐◓◑◒·•".unicodeScalars)

    private static func isSpinnerScalar(_ scalar: Unicode.Scalar) -> Bool {
        leadingSpinnerDingbats.contains(scalar) || (0x2800...0x28FF).contains(scalar.value)
    }

    private static func stripEdgeSpinners(_ raw: String) -> String {
        var scalars = raw.unicodeScalars[...]
        while let first = scalars.first,
              first.properties.isWhitespace || first.properties.generalCategory == .control || isSpinnerScalar(first) {
            scalars = scalars.dropFirst()
        }
        while let last = scalars.last,
              last.properties.isWhitespace || last.properties.generalCategory == .control || isSpinnerScalar(last) {
            scalars = scalars.dropLast()
        }
        return AgentTitleNormalizer.collapseWhitespace(String(scalars))
    }

    /// Normalizes a pane title for placeholder comparison: strips leading/trailing spinner & Braille
    /// glyphs and delegates Codex/Trae and Claude titles to `AgentTitleNormalizer` so spinner ticks
    /// or CWD-basename OSC titles (e.g. `"⠋ Fugue"`, `"Fugue"`, `"⠐ Old topic"`) do not prematurely
    /// wipe out `new · <workspaceName>`.
    static func normalizedComparableTitle(
        _ raw: String,
        agent: CodingAgent?,
        cwd: String = ""
    ) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let edgeStripped = stripEdgeSpinners(trimmed)
        guard !edgeStripped.isEmpty else { return "" }
        if agent == .codex || agent == .traex {
            let fallback = agent?.descriptor.displayName ?? "Codex"
            return AgentTitleNormalizer.sanitizedCodexOSCTitle(edgeStripped, cwd: cwd, fallbackTitle: fallback)
        }
        if agent == .claude || AgentTitleNormalizer.hasClaudeDingbatPrefix(trimmed) {
            return AgentTitleNormalizer.sanitizedClaudeTitle(edgeStripped)
        }
        return edgeStripped
    }

    static func isDirectoryFallbackTitle(_ cleanedTitle: String, cwd: String) -> Bool {
        let cleanCwd = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedTitle.isEmpty, !cleanCwd.isEmpty else { return false }
        let projectName = URL(fileURLWithPath: cleanCwd).lastPathComponent
        if !projectName.isEmpty, projectName != "/",
           cleanedTitle.caseInsensitiveCompare(projectName) == .orderedSame {
            return true
        }
        if cleanedTitle == cleanCwd {
            return true
        }
        let abbreviated = FuguePaths.abbreviatedPath(cleanCwd, home: FuguePaths.effectiveHomeDirectoryURL().path)
        if !abbreviated.isEmpty, cleanedTitle == abbreviated {
            return true
        }
        return false
    }

    static func isResetOrGenericTitle(
        _ rawTitle: String,
        agent: CodingAgent?,
        programName: String,
        cwd: String = ""
    ) -> Bool {
        let effectiveAgent = CodingAgent.detect(programName: programName) ?? agent
        let normalized = normalizedComparableTitle(rawTitle, agent: effectiveAgent, cwd: cwd)
        guard !normalized.isEmpty else { return true }
        if shellBinaryNames.contains(normalized.lowercased()) {
            return true
        }
        if isDirectoryFallbackTitle(normalized, cwd: cwd) {
            return true
        }
        if let effectiveAgent, TerminalAgentTitleCoordinator.isGenericAgentTitle(normalized, for: effectiveAgent) {
            return true
        }
        if CodingAgent.allCases.contains(where: { TerminalAgentTitleCoordinator.isGenericAgentTitle(normalized, for: $0) }) {
            return true
        }
        return false
    }

    enum TemplateVariable: Equatable, Sendable {
        case group
        case agent
        case dir
    }

    enum TemplateSegment: Equatable, Sendable {
        case literal(String)
        case variable(TemplateVariable)
    }

    private static let separatorCharacters: Set<Character> = Set("·•/-–—|:,")
    private static let emptyBracketPairs: [(open: Character, close: Character)] = [
        ("[", "]"), ("(", ")"), ("（", "）"), ("【", "】"), ("<", ">"), ("「", "」"), ("『", "』"),
    ]

    /// Short agent name substituted for `{{agent}}` in session-clear tab name templates.
    static func agentShortName(for agent: CodingAgent) -> String {
        switch agent {
        case .claude: return "Claude"
        case .codex: return "Codex"
        case .traex: return "TRAE"
        case .agy: return "Antigravity"
        case .cursor: return "Cursor"
        }
    }

    static func agent(forShortName raw: String) -> CodingAgent? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return CodingAgent.allCases.first { agent in
            agentShortName(for: agent).caseInsensitiveCompare(trimmed) == .orderedSame
        }
    }

    private static func stripControlCharacters(_ raw: String) -> String {
        String(
            raw.unicodeScalars.filter { $0.properties.generalCategory != .control }
        )
    }

    private static func cleanedDirectoryName(from cwd: String) -> String {
        let trimmed = stripControlCharacters(cwd).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "/" else { return "" }
        let last = URL(fileURLWithPath: trimmed).lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (last.isEmpty || last == "/") ? "" : last
    }

    static func parseTemplate(_ rawTemplate: String) -> [TemplateSegment] {
        let sanitized = stripControlCharacters(rawTemplate)
        guard !sanitized.isEmpty else { return [] }
        var segments: [TemplateSegment] = []
        var cursor = sanitized.startIndex

        func appendLiteral(_ text: String) {
            guard !text.isEmpty else { return }
            if case .literal(let prev) = segments.last {
                segments[segments.count - 1] = .literal(prev + text)
            } else {
                segments.append(.literal(text))
            }
        }

        while cursor < sanitized.endIndex {
            guard let openRange = sanitized.range(of: "{{", range: cursor..<sanitized.endIndex) else {
                appendLiteral(String(sanitized[cursor...]))
                break
            }
            if openRange.lowerBound > cursor {
                appendLiteral(String(sanitized[cursor..<openRange.lowerBound]))
            }
            guard let closeRange = sanitized.range(of: "}}", range: openRange.upperBound..<sanitized.endIndex) else {
                appendLiteral(String(sanitized[openRange.lowerBound...]))
                break
            }
            let rawToken = sanitized[openRange.upperBound..<closeRange.lowerBound]
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            switch rawToken {
            case "group", "session", "workspace":
                segments.append(.variable(.group))
            case "agent":
                segments.append(.variable(.agent))
            case "dir", "cwd":
                segments.append(.variable(.dir))
            default:
                appendLiteral(String(sanitized[openRange.lowerBound..<closeRange.upperBound]))
            }
            cursor = closeRange.upperBound
        }
        return segments
    }

    private enum RenderedPart {
        case literal(String)
        case value(String)
        case emptyVariable
    }

    private static func isSeparatorOnly(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        return text.allSatisfy { $0.isWhitespace || separatorCharacters.contains($0) }
    }

    private static func trimTrailingSeparators(_ text: String) -> String {
        var result = text
        while let last = result.last, last.isWhitespace || separatorCharacters.contains(last) {
            result.removeLast()
        }
        return result
    }

    private static func trimLeadingSeparators(_ text: String) -> String {
        var result = text
        while let first = result.first, first.isWhitespace || separatorCharacters.contains(first) {
            result.removeFirst()
        }
        return result
    }

    private static func renderSegments(
        _ segments: [TemplateSegment],
        group: String,
        agent: String,
        dir: String
    ) -> String {
        var parts: [RenderedPart] = segments.map { segment in
            switch segment {
            case .literal(let text):
                return .literal(text)
            case .variable(.group):
                return group.isEmpty ? .emptyVariable : .value(group)
            case .variable(.agent):
                return agent.isEmpty ? .emptyVariable : .value(agent)
            case .variable(.dir):
                return dir.isEmpty ? .emptyVariable : .value(dir)
            }
        }

        // Pass 1: strip empty bracket pairs directly wrapping an empty variable (e.g. "[{{agent}}]").
        for index in parts.indices {
            guard case .emptyVariable = parts[index],
                  index > 0, index + 1 < parts.count,
                  case .literal(let lhs) = parts[index - 1],
                  case .literal(let rhs) = parts[index + 1] else { continue }
            var lhsTrimmed = lhs
            while let last = lhsTrimmed.last, last.isWhitespace { lhsTrimmed.removeLast() }
            var rhsTrimmed = rhs
            while let first = rhsTrimmed.first, first.isWhitespace { rhsTrimmed.removeFirst() }
            if let openChar = lhsTrimmed.last,
               let closeChar = rhsTrimmed.first,
               emptyBracketPairs.contains(where: { $0.open == openChar && $0.close == closeChar }) {
                lhsTrimmed.removeLast()
                rhsTrimmed.removeFirst()
                parts[index - 1] = .literal(lhsTrimmed)
                parts[index + 1] = .literal(rhsTrimmed)
            }
        }

        // Pass 2: remove dangling separator literals adjacent to empty variables.
        var idx = 0
        while idx < parts.count {
            guard case .emptyVariable = parts[idx] else {
                idx += 1
                continue
            }
            if idx + 1 < parts.count, case .literal(let rhs) = parts[idx + 1], isSeparatorOnly(rhs) {
                parts.remove(at: idx + 1)
                parts.remove(at: idx)
                continue
            }
            if idx > 0, case .literal(let lhs) = parts[idx - 1], isSeparatorOnly(lhs) {
                parts.remove(at: idx)
                parts.remove(at: idx - 1)
                idx = max(0, idx - 1)
                continue
            }
            let hasContentAfter = parts[(idx + 1)...].contains { part in
                switch part {
                case .value(let v): return !v.isEmpty
                case .literal(let s): return !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isSeparatorOnly(s)
                case .emptyVariable: return false
                }
            }
            let hasContentBefore = parts[..<idx].contains { part in
                switch part {
                case .value(let v): return !v.isEmpty
                case .literal(let s): return !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isSeparatorOnly(s)
                case .emptyVariable: return false
                }
            }
            if !hasContentAfter, idx > 0, case .literal(let lhs) = parts[idx - 1] {
                parts[idx - 1] = .literal(trimTrailingSeparators(lhs))
            } else if !hasContentBefore, idx + 1 < parts.count, case .literal(let rhs) = parts[idx + 1] {
                parts[idx + 1] = .literal(trimLeadingSeparators(rhs))
            }
            parts.remove(at: idx)
        }

        let joined = parts.compactMap { part -> String? in
            switch part {
            case .literal(let s): return s
            case .value(let v): return v
            case .emptyVariable: return nil
            }
        }.joined()
        let collapsed = AgentTitleNormalizer.collapseWhitespace(joined)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return collapsed
    }

    /// Extracts the coding agent encoded in a clear placeholder label (either matching the active
    /// `template` or the default `new · <group> · <agent>` format) so session restore keeps the
    /// agent segment across workspace renames.
    static func extractAgent(fromPlaceholderLabel label: String?, template: String? = nil) -> CodingAgent? {
        guard let trimmed = label?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        let effective = {
            guard let t = template?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else {
                return SessionClearTabNamingPreference.defaultTemplate
            }
            return t
        }()
        if let matched = matchTemplateRegex(label: trimmed, template: effective), let agent = matched.agent {
            return agent
        }
        if effective != SessionClearTabNamingPreference.defaultTemplate,
           let matchedDefault = matchTemplateRegex(label: trimmed, template: SessionClearTabNamingPreference.defaultTemplate),
           let agent = matchedDefault.agent {
            return agent
        }
        if isLegacyDefaultPlaceholder(trimmed) {
            let parts = trimmed.components(separatedBy: " · ")
            if parts.count >= 3, let tail = parts.last, let parsed = agent(forShortName: tail) {
                return parsed
            }
        }
        return nil
    }

    /// Formats a temporary session-clear tab label using `template` (defaulting to
    /// `new · {{group}} · {{agent}}`), collapsing dangling separators when variables are absent
    /// and enforcing `WorkspaceSession.setTabLabel`'s 128-scalar cap while prioritizing `{{agent}}`.
    static func placeholderLabel(
        workspaceName: String,
        agent: CodingAgent? = nil,
        cwd: String = "",
        template: String? = nil
    ) -> String {
        let effectiveTemplate: String = {
            guard let t = template, !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return SessionClearTabNamingPreference.defaultTemplate
            }
            return t
        }()
        let segments = parseTemplate(effectiveTemplate)
        let cleanedWorkspace = stripControlCharacters(workspaceName)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let agentName = agent.map(agentShortName(for:)) ?? ""
        let dirName = cleanedDirectoryName(from: cwd)

        let rendered = renderSegments(segments, group: cleanedWorkspace, agent: agentName, dir: dirName)
        guard !rendered.isEmpty else { return barePlaceholder }
        if rendered.unicodeScalars.count <= maxTabLabelScalars {
            return rendered
        }
        if !cleanedWorkspace.isEmpty, segments.contains(.variable(.group)) {
            let overflow = rendered.unicodeScalars.count - maxTabLabelScalars
            let budget = cleanedWorkspace.unicodeScalars.count - overflow
            if budget > 0 {
                let shorter = String(cleanedWorkspace.unicodeScalars.prefix(budget))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let rerendered = renderSegments(segments, group: shorter, agent: agentName, dir: dirName)
                if !rerendered.isEmpty, rerendered.unicodeScalars.count <= maxTabLabelScalars {
                    return rerendered
                }
            }
            let withoutGroup = renderSegments(segments, group: "", agent: agentName, dir: dirName)
            if !withoutGroup.isEmpty, withoutGroup.unicodeScalars.count <= maxTabLabelScalars {
                return withoutGroup
            }
        }
        let truncated = String(rendered.unicodeScalars.prefix(maxTabLabelScalars))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return truncated.isEmpty ? barePlaceholder : truncated
    }

    private static func isLegacyDefaultPlaceholder(_ trimmed: String) -> Bool {
        let lower = trimmed.lowercased()
        return lower == barePlaceholder || lower.hasPrefix(placeholderPrefix)
    }

    private static func matchTemplateRegex(label: String, template: String) -> (matched: Bool, agent: CodingAgent?)? {
        let segments = parseTemplate(template)
        guard !segments.isEmpty else { return nil }
        let hasLiteralAnchor = segments.contains { segment in
            if case .literal(let s) = segment {
                return !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            return false
        }
        let hasAgentVar = segments.contains(.variable(.agent))
        guard hasLiteralAnchor || hasAgentVar else { return nil }

        let agentAlternation = CodingAgent.allCases
            .map { NSRegularExpression.escapedPattern(for: agentShortName(for: $0)) }
            .joined(separator: "|")

        var pattern = "^"
        var agentCaptureGroupIndex: Int?
        var captureCount = 0
        for segment in segments {
            switch segment {
            case .literal(let text):
                let trimmedEnds = text
                let escaped = NSRegularExpression.escapedPattern(for: trimmedEnds)
                pattern += escaped
            case .variable(.agent):
                captureCount += 1
                agentCaptureGroupIndex = captureCount
                pattern += "(\(agentAlternation))"
            case .variable(.group), .variable(.dir):
                pattern += ".+?"
            }
        }
        pattern += "$"

        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let range = NSRange(label.startIndex..<label.endIndex, in: label)
        guard let match = regex.firstMatch(in: label, range: range) else { return nil }
        var extractedAgent: CodingAgent?
        if let groupIdx = agentCaptureGroupIndex,
           groupIdx < match.numberOfRanges,
           let swiftRange = Range(match.range(at: groupIdx), in: label) {
            extractedAgent = agent(forShortName: String(label[swiftRange]))
        }
        return (true, extractedAgent)
    }

    /// True when `label` matches the default `new` / `new · ...` placeholder format or the active
    /// custom `template` (when the template has a literal anchor or `{{agent}}` segment).
    static func isPlaceholderLabel(_ label: String?, template: String? = nil) -> Bool {
        guard let trimmed = label?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return false
        }
        if isLegacyDefaultPlaceholder(trimmed) {
            return true
        }
        guard let rawTemplate = template?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawTemplate.isEmpty,
              rawTemplate != SessionClearTabNamingPreference.defaultTemplate else {
            return false
        }
        if matchTemplateRegex(label: trimmed, template: rawTemplate)?.matched == true {
            return true
        }
        // Also match reduced forms where optional variables (like {{agent}} or {{group}}) were omitted.
        let segments = parseTemplate(rawTemplate)
        let hasLiteralAnchor = segments.contains { segment in
            if case .literal(let s) = segment {
                return !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            return false
        }
        if hasLiteralAnchor {
            let emptyRender = renderSegments(segments, group: "", agent: "", dir: "")
            if !emptyRender.isEmpty, trimmed.caseInsensitiveCompare(emptyRender) == .orderedSame {
                return true
            }
            if segments.contains(.variable(.agent)) {
                let reduced = renderSegments(segments, group: "{{group}}", agent: "", dir: "{{dir}}")
                if !reduced.isEmpty, matchTemplateRegex(label: trimmed, template: reduced)?.matched == true {
                    return true
                }
            }
        }
        return false
    }

    /// Decides whether an incoming dynamic `pane.title` update for the cleared pane represents a
    /// genuine title for the new conversation (and should therefore clear the temporary placeholder).
    /// Generic product names (e.g. "Claude Code", "Codex"), CWD-basename/spinner titles (e.g.
    /// "⠋ Fugue", "Fugue"), and shell names keep the placeholder active while marking `sawResetTitle = true`.
    static func shouldYieldPlaceholder(
        _ placeholder: TabClearPlaceholder,
        toPaneTitle newTitle: String,
        programName: String,
        cwd: String = "",
        template: String? = nil
    ) -> (yield: Bool, sawResetTitle: Bool) {
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return (false, true) }
        if trimmed.caseInsensitiveCompare(placeholder.label) == .orderedSame
            || isPlaceholderLabel(trimmed, template: template) {
            return (false, placeholder.sawResetTitle)
        }
        let effectiveAgent = CodingAgent.detect(programName: programName) ?? placeholder.agent
        let normalizedNew = normalizedComparableTitle(trimmed, agent: effectiveAgent, cwd: cwd)
        guard !normalizedNew.isEmpty else { return (false, true) }
        if normalizedNew.caseInsensitiveCompare(placeholder.label) == .orderedSame
            || isPlaceholderLabel(normalizedNew, template: template) {
            return (false, placeholder.sawResetTitle)
        }
        if isResetOrGenericTitle(trimmed, agent: effectiveAgent, programName: programName, cwd: cwd) {
            return (false, true)
        }
        let normalizedBaseline = normalizedComparableTitle(
            placeholder.baselinePaneTitle,
            agent: effectiveAgent,
            cwd: cwd
        )
        if placeholder.sawResetTitle || normalizedNew != normalizedBaseline {
            return (true, placeholder.sawResetTitle)
        }
        return (false, false)
    }
}

/// Shared post-Enter confirmation outcome for local `/clear` / `/new` / `/reset` detection
/// used by both `FeishuBridgeLocalClear` (Feishu-bound panes) and `LocalTabSessionClearMonitor`
/// (all other Fugue tabs).
enum SessionClearConfirmationDecision: Equatable, Sendable {
    case confirmed(newSessionID: String?)
    case rejected
    case inconclusive
}

enum SessionClearConfirmationEvaluator {
    static func evaluate(
        detectedAgent: CodingAgent?,
        isBareClear: Bool,
        preSubmitSessionKey: String?,
        freshSessionKey: String?,
        preSubmitGeneration: UInt64,
        postGeneration: UInt64,
        preSubmitScreenLines: [String],
        postScreenLines: [String],
        postViewportSnapshot: TerminalViewportCursorSnapshot?,
        isWorkingNow: Bool
    ) -> SessionClearConfirmationDecision {
        if FeishuTerminalOutputSegmenter.composerClearCommandTail(
            in: postViewportSnapshot,
            agent: detectedAgent
        ) != nil {
            return .rejected
        }
        if FeishuTerminalOutputSegmenter.containsSlashCommandError(in: postScreenLines) {
            return .rejected
        }

        let freshSessionID = extractSessionID(fromIdentityKey: freshSessionKey)
        let distinctNewSessionID: String? = (freshSessionKey != preSubmitSessionKey) ? freshSessionID : nil

        if let preKey = preSubmitSessionKey, freshSessionKey != preKey {
            return .confirmed(newSessionID: distinctNewSessionID)
        }
        if preSubmitSessionKey == nil,
           let freshSessionKey,
           !freshSessionKey.isEmpty,
           !isBareClear {
            return .confirmed(newSessionID: distinctNewSessionID)
        }

        if postScreenLines.count < preSubmitScreenLines.count {
            return .confirmed(newSessionID: distinctNewSessionID)
        }
        if !preSubmitScreenLines.isEmpty,
           postScreenLines.first != preSubmitScreenLines.first,
           postScreenLines.count <= preSubmitScreenLines.count {
            return .confirmed(newSessionID: distinctNewSessionID)
        }
        let preBannerCount = FeishuTerminalOutputSegmenter.clearConfirmationBannerLineCount(
            in: preSubmitScreenLines
        )
        let postBannerCount = FeishuTerminalOutputSegmenter.clearConfirmationBannerLineCount(
            in: postScreenLines
        )
        if (postScreenLines != preSubmitScreenLines || postGeneration != preSubmitGeneration),
           postBannerCount > preBannerCount,
           (postScreenLines.count <= preSubmitScreenLines.count
            || FeishuTerminalOutputSegmenter.hasTrailingClearConfirmationBanner(in: postScreenLines)) {
            return .confirmed(newSessionID: distinctNewSessionID)
        }
        if !isBareClear,
           (isWorkingNow
            || postGeneration != preSubmitGeneration
            || postScreenLines != preSubmitScreenLines) {
            return .confirmed(newSessionID: distinctNewSessionID)
        }
        let screenGrew = postScreenLines.count > preSubmitScreenLines.count
        let unchangedSessionAndScreen = preSubmitSessionKey != nil
            && freshSessionKey == preSubmitSessionKey
            && postScreenLines == preSubmitScreenLines
        if preSubmitScreenLines.count <= 12,
           postGeneration != preSubmitGeneration,
           !screenGrew,
           !isWorkingNow,
           !unchangedSessionAndScreen {
            return .confirmed(newSessionID: distinctNewSessionID)
        }
        return .inconclusive
    }

    static func extractSessionID(fromIdentityKey key: String?) -> String? {
        guard let key else { return nil }
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let colon = trimmed.firstIndex(of: ":") {
            let rest = String(trimmed[trimmed.index(after: colon)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            return rest.isEmpty ? nil : rest
        }
        return trimmed
    }
}

/// Detects local `/clear`, `/new`, and `/reset` session switches for Fugue tabs that are not
/// actively managed by `FeishuBridgeLocalClear` (e.g. Feishu disabled or tab unbound), via both
/// Signal 1 (PTY Enter submission + post-Enter confirmation) and Signal 2 (`SessionStart` hook
/// session rotation), and updates the tab label when `SessionClearTabNamingPreference` is enabled.
final class LocalTabSessionClearMonitor {
    private struct PendingCandidate {
        let token: UUID
        let paneID: UUID
        let isBareClear: Bool
        let preSubmitGeneration: UInt64
        let preSubmitScreenLines: [String]
        let preSubmitSessionKey: String?
        let detectedAgent: CodingAgent?
        var task: Task<Void, Never>?
    }

    var confirmationDelay: TimeInterval = 0.8
    var confirmationRetryDelay: TimeInterval = 1.5
    var sleepProvider: ((TimeInterval) async -> Void)?
    var viewportSnapshotProvider: ((TerminalPane) -> TerminalViewportCursorSnapshot?)?
    var terminalCaptureProvider: ((TerminalPane) -> String)?
    var sessionIdentityProvider: ((TerminalPane) -> String?)?
    var agentRunningProvider: ((TerminalPane) -> Bool)?

    private var inputObservers: [UUID: (pane: TerminalPane, token: UUID)] = [:]
    private var pendingClears: [UUID: PendingCandidate] = [:]

    func attach(to pane: TerminalPane, in model: WorkspaceModel) {
        detach(paneID: pane.id)
        let token = pane.addInputObserver { [weak self, weak model, weak pane] data, origin in
            guard let self, let model, let pane else { return }
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self.handleLocalPaneInput(pane: pane, in: model, data: data, origin: origin)
                }
            } else {
                Task { @MainActor [weak self, weak model, weak pane] in
                    guard let self, let model, let pane else { return }
                    self.handleLocalPaneInput(pane: pane, in: model, data: data, origin: origin)
                }
            }
        }
        inputObservers[pane.id] = (pane: pane, token: token)
    }

    func detach(paneID: UUID) {
        cancelPending(for: paneID)
        if let entry = inputObservers.removeValue(forKey: paneID) {
            entry.pane.removeInputObserver(entry.token)
        }
    }

    func cancelPending(for paneID: UUID) {
        if let removed = pendingClears.removeValue(forKey: paneID) {
            removed.task?.cancel()
        }
    }

    func cancelAll() {
        let existingPending = pendingClears
        pendingClears.removeAll()
        for entry in existingPending.values {
            entry.task?.cancel()
        }
        let existingObservers = inputObservers
        inputObservers.removeAll()
        for entry in existingObservers.values {
            entry.pane.removeInputObserver(entry.token)
        }
    }

    @MainActor
    func handleLocalPaneInput(
        pane: TerminalPane,
        in model: WorkspaceModel,
        data: Data,
        origin: TerminalInputOrigin
    ) {
        guard origin != .feishuBridge else { return }
        guard data.contains(0x0d) || data.contains(0x0a) || data.contains(0x1b) else { return }
        guard SessionClearTabNamingPreference.isEnabled(model.preferencesStore.defaults) else { return }
        guard !model.isClosed, !pane.isClosed, pane.exited == nil, model.panes[pane.id] === pane else { return }
        // Feishu-bound panes already run Signal 1 + Signal 2 in `FeishuBridgeLocalClear`, which
        // invokes `applySessionClearTabPlaceholder` inside `completeSessionClearLocked`.
        if model.feishuBridge?.hasActiveBinding(for: pane.id) == true {
            return
        }
        guard isAgentRunning(in: pane) else { return }

        let detectedAgent = CodingAgent.detect(programName: pane.programName)
            ?? CodingAgent.detect(text: pane.title)
        let snapshot = captureViewportSnapshot(for: pane)
        guard let command = FeishuTerminalOutputSegmenter.submittedSlashClearCommand(
            fromInputBytes: data,
            viewportSnapshot: snapshot,
            agent: detectedAgent
        ) else {
            return
        }

        let trimmedCommand = command.trimmingCharacters(in: .whitespacesAndNewlines)
        let isBareClear = trimmedCommand.split(whereSeparator: { $0.isWhitespace }).count <= 1
        let preScreenLines = captureScreenCleanLines(from: pane)
        let preSessionKey = pane.lastObservedHookSessionKey
            ?? pane.restoredAgentSessionKey
            ?? sessionIdentityProvider?(pane)

        cancelPending(for: pane.id)
        let token = UUID()
        var candidate = PendingCandidate(
            token: token,
            paneID: pane.id,
            isBareClear: isBareClear,
            preSubmitGeneration: pane.terminalGeneration,
            preSubmitScreenLines: preScreenLines,
            preSubmitSessionKey: preSessionKey,
            detectedAgent: detectedAgent,
            task: nil
        )
        pendingClears[pane.id] = candidate

        let confirmTask = Task { @MainActor [weak self, weak pane, weak model] in
            guard let self, let pane, let model else { return }
            let delays = [self.confirmationDelay, self.confirmationRetryDelay]
            for (attempt, delay) in delays.enumerated() {
                await self.sleep(seconds: delay)
                guard !Task.isCancelled,
                      let liveCandidate = self.pendingClears[pane.id],
                      liveCandidate.token == token,
                      !model.isClosed,
                      !pane.isClosed,
                      pane.exited == nil,
                      model.panes[pane.id] === pane,
                      SessionClearTabNamingPreference.isEnabled(model.preferencesStore.defaults),
                      model.feishuBridge?.hasActiveBinding(for: pane.id) != true,
                      self.isAgentRunning(in: pane) else {
                    return
                }

                let decision = await self.evaluateConfirmation(candidate: liveCandidate, pane: pane)
                guard !Task.isCancelled,
                      self.pendingClears[pane.id]?.token == token else {
                    return
                }
                switch decision {
                case .confirmed(let newSessionID):
                    self.pendingClears.removeValue(forKey: pane.id)
                    if let newSessionID, let agent = liveCandidate.detectedAgent {
                        pane.lastObservedHookSessionKey = "\(agent.rawValue):\(newSessionID)"
                    }
                    pane.markAgentSessionCleared()
                    _ = model.applySessionClearTabPlaceholder(
                        forPaneID: pane.id,
                        detectedAgent: liveCandidate.detectedAgent
                    )
                    return
                case .rejected:
                    self.pendingClears.removeValue(forKey: pane.id)
                    return
                case .inconclusive:
                    if attempt == delays.count - 1 {
                        self.pendingClears.removeValue(forKey: pane.id)
                        return
                    }
                }
            }
        }
        candidate.task = confirmTask
        if pendingClears[pane.id]?.token == token {
            pendingClears[pane.id] = candidate
        }
    }

    /// Processes `SessionStart` hook events (`source: "startup"` / `nil`) for panes without an active
    /// Feishu binding so Codex/TRAE/Antigravity `/new` session rotations still reset the tab name.
    @MainActor
    func handleUnboundSessionStartHook(
        pane: TerminalPane,
        in model: WorkspaceModel,
        agent: String,
        source: String?,
        sessionID: String?
    ) -> Bool {
        guard !model.isClosed, !pane.isClosed, pane.exited == nil else { return false }
        let normalizedSource = source?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let cleanSource: String? = normalizedSource.isEmpty ? nil : normalizedSource
        let cleanSessionID: String? = {
            let trimmed = sessionID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? nil : trimmed
        }()
        let detectedAgent = CodingAgent.parse(agent)
            ?? CodingAgent.detect(programName: pane.programName)
            ?? CodingAgent.detect(text: pane.title)
        let newSessionKey: String? = {
            guard let cleanSessionID, let detectedAgent else { return nil }
            return "\(detectedAgent.rawValue):\(cleanSessionID)"
        }()

        if cleanSource == "resume" || cleanSource == "compact" {
            cancelPending(for: pane.id)
            if let newSessionKey { pane.lastObservedHookSessionKey = newSessionKey }
            return false
        }
        guard cleanSource == nil || cleanSource == "startup" else {
            return false
        }

        if let pending = pendingClears[pane.id] {
            cancelPending(for: pane.id)
            if let newSessionKey { pane.lastObservedHookSessionKey = newSessionKey }
            pane.markAgentSessionCleared()
            if SessionClearTabNamingPreference.isEnabled(model.preferencesStore.defaults) {
                _ = model.applySessionClearTabPlaceholder(
                    forPaneID: pane.id,
                    detectedAgent: detectedAgent ?? pending.detectedAgent
                )
            }
            return true
        }

        let prevKey = pane.lastObservedHookSessionKey ?? pane.restoredAgentSessionKey
        guard let prevKey, let newKey = newSessionKey, newKey != prevKey else {
            if prevKey == nil {
                pane.restoredFreshAgent = nil
                if let newSessionKey { pane.lastObservedHookSessionKey = newSessionKey }
            }
            return false
        }

        if let restoredFresh = pane.restoredFreshAgent,
           let detectedAgent,
           restoredFresh.agent == detectedAgent.rawValue {
            pane.restoredFreshAgent = nil
            pane.lastObservedHookSessionKey = newKey
            return false
        }

        // Switching agent kinds is not a `/clear` or `/new` inside `prevKey`.
        if let colon = prevKey.firstIndex(of: ":"),
           let prevAgent = CodingAgent.parse(String(prevKey[..<colon])),
           let detectedAgent,
           prevAgent != detectedAgent {
            if CodingAgent.detect(programName: pane.programName) != prevAgent
                && !isAgentRunning(in: pane) {
                pane.lastObservedHookSessionKey = newKey
            }
            return false
        }

        Task { @MainActor [weak self, weak pane, weak model] in
            guard let self, let pane, let model, !model.isClosed, !pane.isClosed else { return }
            let suppressed = await self.shouldSuppressStartupSessionStartAsNonClear(
                for: pane,
                previousSessionKey: prevKey,
                expectedSessionKey: newKey
            )
            guard !suppressed, !model.isClosed, !pane.isClosed else { return }
            pane.lastObservedHookSessionKey = newKey
            pane.markAgentSessionCleared()
            if SessionClearTabNamingPreference.isEnabled(model.preferencesStore.defaults) {
                _ = model.applySessionClearTabPlaceholder(
                    forPaneID: pane.id,
                    detectedAgent: detectedAgent
                )
            }
        }
        return true
    }

    // MARK: - Helpers

    @MainActor
    private func isAgentRunning(in pane: TerminalPane) -> Bool {
        if let agentRunningProvider {
            return agentRunningProvider(pane)
        }
        return FeishuBridgeSyncEngine.isAgentRunningInForeground(pane)
    }

    @MainActor
    private func captureViewportSnapshot(for pane: TerminalPane) -> TerminalViewportCursorSnapshot? {
        if let viewportSnapshotProvider {
            return viewportSnapshotProvider(pane)
        }
        return terminalCaptureProvider == nil ? pane.viewportCursorSnapshot() : nil
    }

    @MainActor
    private func captureScreenCleanLines(from pane: TerminalPane) -> [String] {
        let maxRows = FeishuBridgeSyncEngine.defaultTailCaptureRows
        let raw: String
        if let terminalCaptureProvider {
            raw = terminalCaptureProvider(pane)
        } else {
            raw = pane.captureTail(maxRows: maxRows)
        }
        let snapshot = captureViewportSnapshot(for: pane)
        return FeishuTerminalOutputSegmenter.extractCleanAndActivityTailLines(
            from: raw,
            viewportSnapshot: snapshot,
            maxActivityLines: 1
        ).cleanLines
    }

    private func sleep(seconds: TimeInterval) async {
        guard seconds > 0 else { return }
        if let sleepProvider {
            await sleepProvider(seconds)
        } else {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        }
    }

    @MainActor
    private func probeFreshSessionKey(for pane: TerminalPane) async -> String? {
        if let sessionIdentityProvider {
            return sessionIdentityProvider(pane)
        }
        // A remote host's process ids name nothing on this Mac; the screen decides there.
        guard pane.serverClient?.remoteHostID == nil else { return nil }
        let programName = pane.programName
        let pid = pane.controlMetrics.pid
        let foregroundGroup = pane.foregroundGroup
        AntigravityTitleResolver.shared.invalidateProcess(pid)
        CodexTitleResolver.shared.invalidateProcess(pid, foregroundGroup: foregroundGroup)
        guard pid > 0 || foregroundGroup > 0 else { return nil }
        return await Task.detached(priority: .userInitiated) {
            AgentRegistry.locateSession(
                programName: programName,
                pid: pid,
                foregroundGroup: foregroundGroup
            )?.identityKey
        }.value
    }

    @MainActor
    private func evaluateConfirmation(
        candidate: PendingCandidate,
        pane: TerminalPane
    ) async -> SessionClearConfirmationDecision {
        let postSnapshot = captureViewportSnapshot(for: pane)
        let postScreenLines = captureScreenCleanLines(from: pane)
        let freshSessionKey = await probeFreshSessionKey(for: pane)
        let isWorkingNow = FeishuBridgeSyncEngine.resolveActivityStatus(from: pane) == .working
        return SessionClearConfirmationEvaluator.evaluate(
            detectedAgent: candidate.detectedAgent,
            isBareClear: candidate.isBareClear,
            preSubmitSessionKey: candidate.preSubmitSessionKey,
            freshSessionKey: freshSessionKey,
            preSubmitGeneration: candidate.preSubmitGeneration,
            postGeneration: pane.terminalGeneration,
            preSubmitScreenLines: candidate.preSubmitScreenLines,
            postScreenLines: postScreenLines,
            postViewportSnapshot: postSnapshot,
            isWorkingNow: isWorkingNow
        )
    }

    private func shouldSuppressStartupSessionStartAsNonClear(
        for pane: TerminalPane,
        previousSessionKey: String,
        expectedSessionKey: String
    ) async -> Bool {
        if let sessionIdentityProvider,
           sessionIdentityProvider(pane) == previousSessionKey {
            return true
        }
        guard pane.serverClient?.remoteHostID == nil else { return false }
        let programName = pane.programName
        let pid = pane.controlMetrics.pid
        let foregroundGroup = pane.foregroundGroup
        guard pid > 0 || foregroundGroup > 0 else { return false }
        let server = pane.serverClient, serverBlockID = pane.serverBlockID
        return await Task.detached(priority: .userInitiated) {
            guard let location = AgentRegistry.locateSession(
                programName: programName,
                pid: pid,
                foregroundGroup: foregroundGroup
            ) else {
                return false
            }
            if location.identityKey == previousSessionKey {
                return true
            }
            guard location.identityKey == expectedSessionKey, let server, let serverBlockID,
                  let conversation = ServedConversation.read(blockID: serverBlockID, from: server) else {
                return false
            }
            return conversation.turns.filter { $0.kind == "user" }.count >= 2
        }.value
    }
}
