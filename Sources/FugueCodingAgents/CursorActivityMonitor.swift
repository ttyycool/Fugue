import Foundation

/// What Cursor CLI's live terminal bottom chrome currently shows.
public enum CursorObservedActivity: Equatable, Sendable {
    case working
    case blocked(kind: Int, message: String)
    case idle(cancelled: Bool)
    case unknown
}

/// Synthesized `ProgramStatus` state for Cursor CLI, which does not emit OSC 7501 natively.
public enum SynthesizedCursorState: Equatable, Sendable {
    case none
    case idle
    case working
    case done
    case blocked(kind: Int, message: String)

    public var programStatusState: Int? {
        switch self {
        case .none: return nil
        case .idle: return 0
        case .working: return 1
        case .done: return 2
        case .blocked: return 3
        }
    }

    public var programStatusKind: Int {
        if case .blocked(let kind, _) = self { return kind }
        return 0
    }

    public var programStatusMessage: String {
        if case .blocked(_, let message) = self { return message }
        return ""
    }
}

/// Classifies Cursor CLI's live activity from the bottom of the terminal grid (and optional OSC title).
///
/// Cursor CLI (`cursor-agent` / `agent`) does not emit OSC 7501 status reports, so Fugue synthesizes
/// `working`, `blocked`, `done` and `idle` from Cursor's own Ink TUI chrome:
/// - **Blocked**: approval dropdown (`Run (once) (y)` + `Skip (esc or n)`), mode-switch approval,
///   AskQuestion, plan approval (`Ready to build?` + `Yes, build locally`), workspace trust, or decision prompt bar.
/// - **Working**: `ctrl+c to stop` right-aligned on the composer row, or Cursor's 2-cell Braille
///   spinner status row (`⠀⠞`/`⠠⠜`/`⠰⠰`/`⠘⠤`/`⠘⠆`/`⠘⠣`/`⠰⠳`/`⠠⠛` + active verb) right above
///   the composer (covers `isSubmitting`, typing a follow-up draft, narrow widths, `Summarizing`, `Reconnecting`).
/// - **Idle**: composer row without `ctrl+c to stop` and without a live `topStatus` spinner, or idle footer.
public enum CursorActivityProbe {
    /// Cursor CLI's 2-cell Braille spinner frames (`spinner-definitions.ts`, 250 ms interval).
    public static let spinnerFrames: [String] = ["⠀⠞", "⠠⠜", "⠰⠰", "⠘⠤", "⠘⠆", "⠘⠣", "⠰⠳", "⠠⠛"]

    private static let singleCellSpinners: Set<Unicode.Scalar> = Set("⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏".unicodeScalars)
    private static let trailingCtrlCStopRegex: NSRegularExpression = compileStaticRegex(
        #"\s{2,}ctrl\+c to stop$"#,
        options: [.caseInsensitive]
    )
    private static let cursorStatusLineRegexes: [NSRegularExpression] = AgentScreenChrome.cursor.statusLines.map {
        compileStaticRegex($0)
    }

    private struct ComposerRow {
        let index: Int
        let hasCtrlCStop: Bool
    }

    public static func observe(tailText: String, oscTitle: String = "") -> CursorObservedActivity {
        let rawLines = tailText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
        let nonEmpty = rawLines
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !isBlankOrBoxPadding($0) }
        guard !nonEmpty.isEmpty else {
            return observeOSCTitle(oscTitle) ?? .unknown
        }

        let bottom = Array(nonEmpty.suffix(20))

        // 1. Anchor on the bottom-most Cursor composer row (`→ ...`, or ASCII `>` / `!` / `&`).
        // When a normal composer is visible, any prior trust/plan/decision box above it is finished
        // history in scrollback, not a live blocking prompt. Only waiting-for-user prompts AT or BELOW
        // the composer (or anywhere in the bottom window when the composer is hidden) count as blocked.
        if let composer = findComposerRow(in: bottom) {
            let composerAndBelow = Array(bottom[composer.index...])
            if let blocked = detectBlocked(in: composerAndBelow) {
                return blocked
            }
            if composer.hasCtrlCStop {
                return .working
            }

            let aboveStart = max(0, composer.index - 5)
            let linesAbove = aboveStart < composer.index ? Array(bottom[aboveStart..<composer.index]) : []

            // Check Cursor's live `topStatus` slot right above the composer (immediately above, or
            // immediately above a `Tip: ...` line). This catches all working phases where `ctrl+c to stop`
            // is absent: `isSubmitting` (`⠘⠣ Working` above `→ Plan, search, build anything`), typing a
            // follow-up draft, narrow terminals, `Summarizing`, and `Reconnecting`.
            if hasLiveTopStatusSpinner(in: linesAbove) {
                return .working
            }
            return .idle(cancelled: containsUserCancellation(in: linesAbove))
        }

        // 2. Composer hidden: check blocked dialogs (tool approval dropdown, plan approval, workspace trust,
        // sandbox network) before working, since Cursor can keep its generating banner mounted above them.
        if let blocked = detectBlocked(in: Array(bottom.suffix(14))) {
            return blocked
        }

        // 3. No composer row visible and not blocked (e.g. prompt bar hidden, `/diff` while generating).
        let tailSix = Array(bottom.suffix(6))
        if tailSix.contains(where: isSpinnerStatusLine) || tailSix.contains(where: isDiffGeneratingRow) {
            return .working
        }

        // 4. Known idle footer chrome without a composer row (e.g. Ctrl+C/D exit confirmation).
        let tailFour = Array(bottom.suffix(4))
        for line in tailFour {
            let lower = line.lowercased()
            if lower.contains("press ctrl+c again to exit") || lower.contains("press ctrl+d again to exit") {
                return .idle(cancelled: true)
            }
        }
        if tailFour.contains(where: isCursorFooterStatusLine) {
            return .idle(cancelled: false)
        }

        return observeOSCTitle(oscTitle) ?? .unknown
    }

    /// True for Cursor CLI's live `topStatus` spinner row, such as `⠠⠛ Running  174.01k tokens`,
    /// `⠀⠞ Thinking`, `⠘⠆ Generating`, `⠰⠰ Summarizing`, or `⠠⠜ Reconnecting (attempt 1, 3s)`.
    public static func isSpinnerStatusLine(_ trimmedLine: String) -> Bool {
        spinnerStatusWord(in: trimmedLine) != nil
    }

    /// Cursor renders `topStatus` immediately above the composer, optionally followed by a single
    /// `Tip: ...` line. Checking only that exact slot avoids matching pasted spinner text in prose
    /// or code blocks higher up in the conversation.
    private static func hasLiveTopStatusSpinner(in linesAbove: [String]) -> Bool {
        guard let last = linesAbove.last else { return false }
        if isSpinnerStatusLine(last) { return true }
        if last.hasPrefix("Tip:") || last.hasPrefix("Tip ") {
            if linesAbove.count >= 2, isSpinnerStatusLine(linesAbove[linesAbove.count - 2]) {
                return true
            }
        }
        return false
    }

    private static func spinnerStatusWord(in trimmedLine: String) -> String? {
        guard !trimmedLine.isEmpty else { return nil }
        var remainder: Substring?

        for frame in spinnerFrames where trimmedLine.hasPrefix(frame) {
            remainder = trimmedLine.dropFirst(frame.count)
            break
        }
        if remainder == nil, let first = trimmedLine.unicodeScalars.first, singleCellSpinners.contains(first) {
            let afterFirst = trimmedLine.unicodeScalars.index(after: trimmedLine.unicodeScalars.startIndex)
            let nextIsBraille = afterFirst < trimmedLine.unicodeScalars.endIndex
                && (0x2800...0x28FF).contains(trimmedLine.unicodeScalars[afterFirst].value)
            if !nextIsBraille {
                remainder = trimmedLine[afterFirst...]
            }
        }

        guard let remainder, let firstAfterSpinner = remainder.first, firstAfterSpinner.isWhitespace else {
            return nil
        }
        let rest = remainder.trimmingCharacters(in: .whitespaces)
        guard !rest.isEmpty, rest.count <= 96 else { return nil }
        // `--resume` draws the same spinner beside "Loading conversation" while it loads the chat,
        // right above the composer: that is Cursor starting up, not a turn.
        if rest.hasPrefix("Loading conversation") { return nil }

        let firstWord = rest.prefix(while: { $0.isLetter })
        guard firstWord.count >= 3,
              let firstChar = firstWord.first, firstChar.isASCII, firstChar.isUppercase,
              firstWord.dropFirst().allSatisfy({ $0.isASCII && $0.isLowercase }) else {
            return nil
        }

        let afterWord = rest.dropFirst(firstWord.count).trimmingCharacters(in: .whitespaces)
        if afterWord.isEmpty || afterWord == "..." || afterWord == "…" {
            return String(firstWord)
        }
        let lowerAfter = afterWord.lowercased()
        if lowerAfter.hasSuffix("tokens")
            || lowerAfter.contains("attempt ")
            || afterWord.count <= 48 {
            return String(firstWord)
        }
        return nil
    }

    private static func isBlankOrBoxPadding(_ trimmedLine: String) -> Bool {
        trimmedLine.isEmpty || trimmedLine.unicodeScalars.allSatisfy { $0 == "│" || $0.properties.isWhitespace }
    }

    private static func isDiffGeneratingRow(_ trimmedLine: String) -> Bool {
        trimmedLine.hasPrefix("Generating  —") || trimmedLine.hasPrefix("Generating —")
    }

    private static func isCursorFooterStatusLine(_ trimmedLine: String) -> Bool {
        let range = NSRange(trimmedLine.startIndex..., in: trimmedLine)
        return cursorStatusLineRegexes.contains { $0.firstMatch(in: trimmedLine, range: range) != nil }
    }

    private static func containsUserCancellation(in lines: [String]) -> Bool {
        for line in lines.suffix(3) {
            let lower = line.lowercased()
            if lower.contains("cancelled by user") || lower.contains("aborted by user") {
                return true
            }
        }
        return false
    }

    // MARK: - Composer detection

    private static func findComposerRow(in bottom: [String]) -> ComposerRow? {
        let lowerBound = max(0, bottom.count - 12)
        for index in stride(from: bottom.count - 1, through: lowerBound, by: -1) {
            let line = bottom[index]
            guard let first = line.first else { continue }
            let isArrow = first == "→"
            let isAlternatePrompt = first == ">" || first == "!" || first == "&"
            guard isArrow || isAlternatePrompt else { continue }

            let afterGlyph = line.dropFirst()
            guard afterGlyph.isEmpty || afterGlyph.first?.isWhitespace == true else { continue }

            let hasCtrlCStop = matchesTrailingCtrlCStop(line)
            let stripped = hasCtrlCStop ? strippingTrailingCtrlCStop(String(afterGlyph)) : String(afterGlyph)
            let inner = stripped.trimmingCharacters(in: .whitespaces)
            let isPlaceholder = isIdleComposerPlaceholder(inner)

            if !isArrow && !hasCtrlCStop && !isPlaceholder {
                continue
            }

            return ComposerRow(index: index, hasCtrlCStop: hasCtrlCStop)
        }
        return nil
    }

    private static func matchesTrailingCtrlCStop(_ line: String) -> Bool {
        let range = NSRange(line.startIndex..., in: line)
        return trailingCtrlCStopRegex.firstMatch(in: line, range: range) != nil
    }

    private static func strippingTrailingCtrlCStop(_ text: String) -> String {
        let range = NSRange(text.startIndex..., in: text)
        guard let match = trailingCtrlCStopRegex.firstMatch(in: text, range: range),
              let matchRange = Range(match.range, in: text) else {
            return text
        }
        return String(text[..<matchRange.lowerBound])
    }

    private static func isIdleComposerPlaceholder(_ inner: String) -> Bool {
        let lower = inner.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".… "))
        if lower == "plan, search, build anything"
            || lower == "add a follow-up"
            || lower == "add a followup"
            || lower.hasPrefix("add a follow-up —")
            || lower.hasPrefix("add a follow-up -")
            || lower == "run a command"
            || lower.hasPrefix("run a command —")
            || lower.hasPrefix("run a command -") {
            return true
        }
        return false
    }

    // MARK: - Blocked / decision detection

    private static let decisionApprovePrefixes: [String] = [
        "run (once)",
        "run outside sandbox (once)",
        "allow once",
        "allow search",
        "proceed",
        "delete",
        "fetch",
        "approve mode switch"
    ]

    private static let decisionRejectHints: [String] = [
        "(esc or n)",
        "(n or esc)",
        "(esc or n or p)",
        "(p)"
    ]

    private static func detectBlocked(in promptWindow: [String]) -> CursorObservedActivity? {
        for line in promptWindow {
            let lower = line.lowercased()
            if lower.contains("waiting for decision (y/n/p)") {
                return .blocked(kind: 1, message: "Waiting for decision")
            }
            if lower.contains("approve mode switch (y/n)") {
                return .blocked(kind: 1, message: "Approve mode switch")
            }
            if lower.contains("answer questions (enter to select/next") {
                return .blocked(kind: 2, message: "Waiting for your answer")
            }
            if lower.contains("edit the image prompt, then press enter to generate")
                || lower.contains("edit the prompt, then press enter to generate") {
                return .blocked(kind: 1, message: "Edit image prompt")
            }
            if lower.contains("tell the agent what to do instead (enter to send") {
                return .blocked(kind: 2, message: "Waiting for instructions")
            }
            if lower.contains("describe how to revise the plan (enter to submit") {
                return .blocked(kind: 2, message: "Waiting for plan revision")
            }
        }

        let decisionWindow = Array(promptWindow.suffix(12))
        var sawApproveOption = false
        var sawRejectOption = false
        var sawReadyToBuild = false
        var sawBuildLocally = false
        var sawEnableSandboxNet = false
        var sawDisableSandboxNet = false
        var sawTrustPrompt = false
        var sawTrustOption = false

        for line in decisionWindow {
            let lower = line.lowercased()
            let cleanOption = stripOptionPrefix(lower)
            if cleanOption.hasSuffix("(y)"),
               decisionApprovePrefixes.contains(where: { cleanOption.hasPrefix($0) }) {
                sawApproveOption = true
            }
            if decisionRejectHints.contains(where: { cleanOption.hasSuffix($0) }) {
                sawRejectOption = true
            }
            if lower == "ready to build?" || lower.hasSuffix("ready to build?") {
                sawReadyToBuild = true
            }
            if lower.contains("yes, build locally") {
                sawBuildLocally = true
            }
            if lower.contains("enable network access in sandbox") {
                sawEnableSandboxNet = true
            }
            if lower.contains("disable network access in sandbox") {
                sawDisableSandboxNet = true
            }
            if lower.contains("do you trust the contents of this directory?") {
                sawTrustPrompt = true
            }
            if lower.contains("trust this workspace") {
                sawTrustOption = true
            }
        }

        if sawApproveOption && sawRejectOption {
            return .blocked(kind: 1, message: "Waiting for confirmation")
        }
        if sawReadyToBuild && sawBuildLocally {
            return .blocked(kind: 1, message: "Approve plan")
        }
        if sawEnableSandboxNet && sawDisableSandboxNet {
            return .blocked(kind: 1, message: "Sandbox network approval")
        }
        if sawTrustPrompt && sawTrustOption {
            return .blocked(kind: 1, message: "Trust workspace")
        }
        return nil
    }

    private static func stripOptionPrefix(_ lower: String) -> String {
        let markers = CharacterSet(charactersIn: "❯›>●○▸▶→*-• \t")
        return String(lower.unicodeScalars.drop(while: { markers.contains($0) }))
    }

    // MARK: - OSC title fallback (`display.showStatusIndicators: true`)

    private static func observeOSCTitle(_ title: String) -> CursorObservedActivity? {
        guard let range = title.range(of: " - ", options: .backwards) else { return nil }
        let suffix = title[range.upperBound...].trimmingCharacters(in: .whitespaces)
        guard !suffix.isEmpty else { return nil }

        if suffix.hasPrefix("⏳")
            || suffix.hasPrefix("🔄")
            || suffix.hasPrefix("⌨️")
            || suffix.hasPrefix("🧭")
            || suffix.hasPrefix("📋")
            || suffix.hasPrefix("📤")
            || suffix == "Working ···"
            || suffix == "Working .··"
            || suffix == "Working ..·"
            || suffix == "Working ..." {
            return .working
        }
        if suffix.hasPrefix("❓") {
            return .blocked(kind: 2, message: "Waiting for you")
        }
        if suffix.hasPrefix("🔐") {
            return .blocked(kind: 1, message: "Waiting for confirmation")
        }
        if suffix.hasPrefix("✅") {
            return .idle(cancelled: false)
        }
        return nil
    }
}

/// Pure, clock-injected state machine governing synthesized `ProgramStatus` transitions for Cursor CLI.
public struct CursorActivityStateMachine: Sendable {
    public static let recordID = ""
    public static let appName = "cursor-agent"
    public static let defaultIdleSettleInterval: TimeInterval = 0.6
    public static let defaultInterruptGraceInterval: TimeInterval = 2.0

    public enum Action: Equatable, Sendable {
        case none
        case publish(SynthesizedCursorState)
        case clear
        case scheduleRecheck(TimeInterval)
    }

    public var idleSettleInterval: TimeInterval
    public var interruptGraceInterval: TimeInterval

    public private(set) var state: SynthesizedCursorState = .none
    public private(set) var hasPublishedRecord = false
    private var hadWorkingInTurn = false
    private var idlePendingSince: Date?
    private var lastInterruptSentAt: Date?
    private var activeGroup: Int32 = 0
    private var protocolOwnedGroup: Int32?

    public var hasPendingIdleSettle: Bool { idlePendingSince != nil }

    public init(
        idleSettleInterval: TimeInterval = defaultIdleSettleInterval,
        interruptGraceInterval: TimeInterval = defaultInterruptGraceInterval
    ) {
        self.idleSettleInterval = idleSettleInterval
        self.interruptGraceInterval = interruptGraceInterval
    }

    /// Feeds one screen/title observation for the active Cursor foreground group.
    public mutating func observe(_ observation: CursorObservedActivity, foregroundGroup: Int32, now: Date) -> Action {
        if protocolOwnedGroup == foregroundGroup {
            return .none
        }
        var groupChanged = false
        if activeGroup != foregroundGroup {
            groupChanged = activeGroup != 0
            activeGroup = foregroundGroup
            idlePendingSince = nil
            lastInterruptSentAt = nil
            hadWorkingInTurn = false
            state = .none
        }

        switch observation {
        case .working:
            idlePendingSince = nil
            hadWorkingInTurn = true
            if state != .working {
                lastInterruptSentAt = nil
                state = .working
                hasPublishedRecord = true
                return .publish(.working)
            }
            return .none

        case .blocked(let kind, let message):
            idlePendingSince = nil
            let next = SynthesizedCursorState.blocked(kind: kind, message: message)
            if state != next {
                state = next
                hasPublishedRecord = true
                return .publish(next)
            }
            return .none

        case .idle(let cancelled):
            switch state {
            case .working, .blocked:
                if idleSettleInterval > 0 {
                    guard let pendingSince = idlePendingSince else {
                        idlePendingSince = now
                        return .scheduleRecheck(idleSettleInterval)
                    }
                    let elapsed = now.timeIntervalSince(pendingSince)
                    if elapsed < idleSettleInterval {
                        return .scheduleRecheck(idleSettleInterval - elapsed)
                    }
                }
                idlePendingSince = nil
                let wasCancelled = cancelled || isWithinInterruptGrace(now)
                let shouldEmitDone = hadWorkingInTurn && !wasCancelled
                hadWorkingInTurn = false
                lastInterruptSentAt = nil
                let next: SynthesizedCursorState = shouldEmitDone ? .done : .idle
                state = next
                hasPublishedRecord = true
                return .publish(next)

            case .none:
                idlePendingSince = nil
                state = .idle
                hasPublishedRecord = true
                return .publish(.idle)

            case .idle, .done:
                idlePendingSince = nil
                return .none
            }

        case .unknown:
            // Hold current state across transient redraws; do not count `.unknown` toward idle settle.
            idlePendingSince = nil
            if groupChanged && hasPublishedRecord {
                hasPublishedRecord = false
                return .clear
            }
            return .none
        }
    }

    /// Cursor's optional `stop` hook (`fugue block call agent_hook`) can settle a finished turn immediately.
    public mutating func noteStopHook(now: Date) -> Action {
        if protocolOwnedGroup == activeGroup {
            return .none
        }
        guard state == .working || isBlocked else { return .none }
        idlePendingSince = nil
        let wasCancelled = isWithinInterruptGrace(now)
        let shouldEmitDone = hadWorkingInTurn && !wasCancelled
        hadWorkingInTurn = false
        lastInterruptSentAt = nil
        let next: SynthesizedCursorState = shouldEmitDone ? .done : .idle
        state = next
        hasPublishedRecord = true
        return .publish(next)
    }

    /// Records Ctrl+C sent to Cursor while active so the resulting idle frame doesn't fire a Done notice.
    public mutating func noteUserInterrupt(now: Date) {
        if state == .working || isBlocked {
            lastInterruptSentAt = now
        }
    }

    /// Called when `TerminalPane.acknowledge()` clears `done` after user interaction.
    public mutating func noteAcknowledged() {
        if state == .done {
            state = .idle
            hasPublishedRecord = false
        }
    }

    /// Yields ownership immediately if the process emits native OSC 7501 reports.
    /// Returns whether a previously synthesized record should be removed before applying the native report.
    @discardableResult
    public mutating func noteProtocolStatusReceived(foregroundGroup: Int32) -> Bool {
        protocolOwnedGroup = foregroundGroup
        idlePendingSince = nil
        lastInterruptSentAt = nil
        hadWorkingInTurn = false
        state = .none
        let hadRecord = hasPublishedRecord
        hasPublishedRecord = false
        return hadRecord
    }

    /// Clears synthesized state when Cursor exits or another program takes the foreground.
    /// Returns whether a previously synthesized record should be removed from `statuses`.
    @discardableResult
    public mutating func noteLeftCursorProgram() -> Bool {
        idlePendingSince = nil
        lastInterruptSentAt = nil
        hadWorkingInTurn = false
        activeGroup = 0
        protocolOwnedGroup = nil
        state = .none
        let hadRecord = hasPublishedRecord
        hasPublishedRecord = false
        return hadRecord
    }

    private var isBlocked: Bool {
        if case .blocked = state { return true }
        return false
    }

    private func isWithinInterruptGrace(_ now: Date) -> Bool {
        guard let sent = lastInterruptSentAt else { return false }
        let elapsed = now.timeIntervalSince(sent)
        return elapsed >= 0 && elapsed <= interruptGraceInterval
    }
}
