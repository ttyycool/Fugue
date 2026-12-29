import Foundation

/// How a model or reasoning level picked in the composer reaches the agent.
public enum DeckModelSwitch: Equatable, Sendable {
    /// A new tab, a draft or a switch to another agent: the agent starts with it.
    case atLaunch
    /// A Codex / TRAE thread Deck runs through its app-server: each turn names its model and effort.
    case withEachTurn
    /// Claude Code, Codex, TRAE or agy in a terminal tab: typed into the agent (`/model`, `/effort`).
    case typedIntoTerminal
    /// Another agent in a terminal tab: it cannot be switched while it runs.
    case unavailable
}

/// A model or reasoning level picked for an agent running in a terminal tab takes effect at once:
/// Deck types it into the agent as soon as the agent is idle and its input box shows empty
/// (Claude Code and agy: `/model <id>`, `/effort <level>`; Codex and TRAE:
/// `/model <id> --reasoning=<level>`, which switches the session). Never while a dialog, a question or a permission prompt is up,
/// while the agent works, or while the input holds text: the switch waits, the chip already
/// shows it, and it is typed the moment the agent can take it. Each command is typed only once the
/// agent took the one before. A prompt sent from Deck while a switch waits or is being typed is
/// held (shown as waiting) and goes right after it; one that cannot go goes back to the composer.
/// One switch does go into a turn: a reasoning level for Claude Code, sent with a prompt
/// (`switchGoesIntoTheTurn`).
extension DeckStore {
    /// Between two looks at the agent's input box while a switch waits or is typed.
    static let terminalSettingsPollNanoseconds: UInt64 = 150_000_000
    /// How long the agent gets to take a typed command (its input box empty again).
    nonisolated(unsafe) static var terminalSettingsAckTimeout: TimeInterval = 4
    /// How long a prompt sent while a switch waits is held for the agent to be idle; it goes back
    /// to the composer after.
    nonisolated(unsafe) static var terminalPromptHoldTimeout: TimeInterval = 600
    /// When the screen is read for the footer of Codex / TRAE after a switch was typed (seconds
    /// apart): the chip shows the switch until the footer does, or until the last read.
    nonisolated(unsafe) static var terminalSettingsConfirmReads: [TimeInterval] = [0.8, 1.2, 1.5]

    public var composerModelSwitch: DeckModelSwitch {
        if composerStartsAnAgent { return .atLaunch }
        if isActiveThreadAppServer { return .withEachTurn }
        switch currentThreadAgentPreset {
        case .claude, .codex, .trae, .agy: return .typedIntoTerminal
        default: return .unavailable
        }
    }

    /// Why the selected tab's agent keeps its model (the chip's and the picker's tooltip); nil
    /// when it can be switched.
    public var composerModelSwitchUnavailableReason: String? {
        guard composerModelSwitch == .unavailable else { return nil }
        return "\(currentThreadAgentPreset.shortName) 运行中不能切换模型和推理强度；可在列表里换用其他 Agent 的模型"
    }

    /// A switch picked for the selected terminal tab that its agent has not taken yet: it is
    /// working, or showing a dialog, or its input holds text.
    public var composerModelSwitchIsPending: Bool {
        guard !composerStartsAnAgent, let key = activeThreadKey else { return false }
        return !(pendingTerminalSettingsByThread[key]?.isEmpty ?? true)
    }

    /// What the chip says of a switch the agent has not taken yet. A terminal whose input box Deck
    /// cannot read (one on another host) gets it just before the next prompt only.
    public var composerModelSwitchPendingHelp: String {
        let agent = currentThreadAgentPreset.shortName
        return selectedTerminalInputIsReadable ? "\(agent) 空闲后立即切换" : "发送下一条消息前切换 \(agent)"
    }

    /// Deck reads the selected terminal's input box: a local tab fugue-server hosts.
    var selectedTerminalInputIsReadable: Bool {
        if terminalInputPortOverride != nil { return true }
        guard let blk = selectedBlock else { return false }
        return isThisMacTerminal(blk.block_id)
    }

    /// A model picked in the composer's model picker, applied at once. The picker never closes on
    /// a pick (it closes on a click outside it, Esc, its trigger or ⇧⌘M): its levels and speeds
    /// show the model picked. A click on the model in use changes nothing.
    public func pickModelInPicker(agent: DeckAgentPreset, modelID: String, alreadySelected: Bool) {
        guard !alreadySelected else { return }
        selectProviderModel(agent: agent, modelID: modelID)
    }

    /// The same for a row of the list, which may be a registered command's.
    public func pickModelInPicker(_ item: DeckPickerModelItem) {
        let selected = isPickerItemSelected(item)
        guard let commandID = item.commandID else {
            return pickModelInPicker(agent: item.agent, modelID: item.modelID, alreadySelected: selected)
        }
        if !selected { pickCommandModel(commandID: commandID, modelID: item.modelID) }
    }

    /// A reasoning level picked in the model picker: applied at once; the picker stays open.
    public func pickEffortInPicker(_ effort: String) {
        selectComposerEffort(effort)
    }

    /// Types the selected tab's pending switch into its agent if the agent can take it now, in a
    /// task of its own; a prompt sent meanwhile waits for it.
    func requestTerminalSettingsApply() {
        guard let key = activeThreadKey, terminalSettingsApplyTasks[key] == nil,
              !(pendingTerminalSettingsByThread[key]?.isEmpty ?? true) else { return }
        terminalSettingsApplyTasks[key] = Task { @MainActor [weak self] in
            await self?.applyPendingTerminalSettings(threadKey: key, waitingForIdle: false)
            self?.terminalSettingsApplyTasks[key] = nil
        }
    }

    /// A prompt is about to go to tab `key` while a switch is pending there: the switch is typed
    /// first, once the agent is idle (waited for, up to `terminalPromptHoldTimeout`), each command
    /// taken by the agent before the next input. False when it could not be: the prompt is not
    /// to be sent then. True at once when there is nothing to switch.
    func applyTerminalSettingsBeforePrompt(threadKey key: String) async -> Bool {
        // One switch at a time per tab: one being typed finishes first.
        while let running = terminalSettingsApplyTasks[key] { await running.value }
        guard !(pendingTerminalSettingsByThread[key]?.isEmpty ?? true) else { return true }
        let typing = Task { @MainActor [weak self] () -> Bool in
            await self?.applyPendingTerminalSettings(threadKey: key, waitingForIdle: true) ?? false
        }
        terminalSettingsApplyTasks[key] = Task { _ = await typing.value }
        let done = await typing.value
        terminalSettingsApplyTasks[key] = nil
        return done
    }

    /// Between the commands of a switch and the prompt typed into a terminal Deck cannot read the
    /// input box of: no way to see each taken, so each gets this long.
    static let unreadTerminalCommandGapNanoseconds: UInt64 = 1_500_000_000

    /// Waits for the agent of tab `key` to be idle (not working, no question or permission
    /// prompt), up to `terminalPromptHoldTimeout`: a switch typed with a prompt is not typed into
    /// a turn. False when it did not get idle.
    func waitUntilTerminalAgentIdle(threadKey key: String) async -> Bool {
        let deadline = Date().addingTimeInterval(Self.terminalPromptHoldTimeout)
        while Date() < deadline, !Task.isCancelled {
            if terminalAgentTakesInput(threadKey: key) { return true }
            try? await Task.sleep(nanoseconds: Self.terminalSettingsPollNanoseconds)
        }
        return false
    }

    /// The agent of tab `key` is not in a turn and asks nothing: idle, or (like the composer's
    /// send button, `activeComposerActivity`) its own turn over with only background work left,
    /// when Claude Code's input box takes a prompt or a command at once.
    private func terminalAgentTakesInput(threadKey key: String) -> Bool {
        let activity = threadActivityByKey[key] ?? (activeThreadKey == key ? activeTranscript?.activity : nil) ?? .idle
        if activity == .waiting_for_user { return false }
        return activity != .working || ownTurnRestsOnBackgroundWork(threadKey: key, transcript: activeTranscript)
    }

    /// The switch waiting for tab `key` is typed into its agent's running turn when a prompt goes
    /// with it: only a reasoning level, for Claude Code. Claude Code (2.1.346, probed 2026-12-13)
    /// sets `/effort` at once in the middle of a turn, with no dialog, and queues the prompt typed
    /// after it, so the prompt shows in its own terminal as waiting instead of sitting in Deck
    /// until the turn ends. Not with a model in the switch: `/model` in a turn asks "Switch
    /// model?", and the keys typed next answer it (in the probe the prompt was lost and its Enter
    /// confirmed the switch). Not while the agent asks something. Codex and TRAE are not probed.
    func switchGoesIntoTheTurn(threadKey key: String) -> Bool {
        guard activeThreadKey == key, currentThreadAgentPreset == .claude,
              let pending = pendingTerminalSettingsByThread[key], pending.model == nil, pending.effort != nil else { return false }
        let activity = threadActivityByKey[key] ?? activeTranscript?.activity ?? .idle
        return activity != .waiting_for_user
    }

    /// The selected tab's agent takes input now: it is idle (no turn, no question or permission
    /// prompt, no dialog), Deck is not driving its terminal, and nothing is in its input. A prompt
    /// held for the switch is Deck's own and does not count as waiting; with one, a reasoning
    /// level for Claude Code does not wait for the turn to end (`switchGoesIntoTheTurn`).
    private func terminalReadyForSettings(threadKey key: String, holdingPrompt: Bool = false) -> DeckTerminalInputPort? {
        guard activeThreadKey == key, !isDemoShowcase, composerModelSwitch == .typedIntoTerminal else { return nil }
        guard terminalAgentTakesInput(threadKey: key) || (holdingPrompt && switchGoesIntoTheTurn(threadKey: key)),
              activeTranscript?.approval == nil, activeClaudeQuestion == nil else { return nil }
        if !holdingPrompt {
            guard pendingPromptsByThread[key]?.isEmpty ?? true,
                  draftText(for: key).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        }
        // Readable only for a local terminal, and not while a trust / hooks / update screen is up.
        guard let (target, port) = terminalSettingsInputTarget(), target == key else { return nil }
        if terminalInputPaused(threadKey: key) { return nil }
        return port
    }

    /// Types `pendingTerminalSettingsByThread[key]` into the agent when it is ready, again for a
    /// switch picked while it was being typed. Not ready: left pending, or, `waitingForIdle`,
    /// waited for. Each command is typed only after the one before it was taken (the agent shows
    /// its input box again, empty): Claude Code ignores keys while it runs a command, and once lost
    /// `/effort` and the prompt typed 0.4 s after a `/model`. What is not typed goes back in the
    /// queue. True when nothing is left to switch.
    @discardableResult
    func applyPendingTerminalSettings(threadKey key: String, waitingForIdle: Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(Self.terminalPromptHoldTimeout)
        while let pending = pendingTerminalSettingsByThread[key], !pending.isEmpty {
            guard let port = terminalReadyForSettings(threadKey: key, holdingPrompt: waitingForIdle),
                  let box = await port.readBox(), box.text.isEmpty, !box.hasTokens,
                  // The agent may have started or a dialog come up while the screen was read.
                  terminalReadyForSettings(threadKey: key, holdingPrompt: waitingForIdle) != nil,
                  pendingTerminalSettingsByThread[key] == pending else {
                // A side chat has the keys: the switch is typed into the conversation.
                if serverSideQuestionTarget()?.route.chats == true,
                   let port = terminalReadyForSettings(threadKey: key, holdingPrompt: waitingForIdle), await port.readBox() == nil,
                   await leaveServerSideQuestion(), await port.readBox() != nil { continue }
                if let port = terminalReadyForSettings(threadKey: key, holdingPrompt: waitingForIdle),
                   let pane = await port.readSideChat(), pane.focused, await Self.leaveSideChat(pane, port: port) { continue }
                guard waitingForIdle, Date() < deadline, !Task.isCancelled else { return false }
                try? await Task.sleep(nanoseconds: Self.terminalSettingsPollNanoseconds)
                continue
            }
            let agent = currentThreadAgentPreset
            let steps = takePendingTerminalSettings(threadKey: key, agent: agent)
            guard !steps.isEmpty else { return true }
            pauseTerminalInput(seconds: Double(steps.count) * (Self.terminalSettingsAckTimeout + 1))
            var typedAll = true
            for (index, step) in steps.enumerated() {
                let taken = await typeTerminalCommand(step.command, port: port)
                if !taken {
                    // Not taken in time, or a dialog came up: nothing more is typed into it.
                    requeueTerminalSettings(steps[(index + 1)...].map(\.part), threadKey: key)
                    typedAll = false
                    break
                }
            }
            pauseTerminalInput(seconds: 0)
            if [.codex, .trae, .agy].contains(agent) {
                confirmTerminalSettings(threadKey: key, agent: agent)
            }
            if !typedAll { return false }
        }
        return true
    }

    /// Types `command` (text, then Enter once it shows: `DeckTerminalInputPort.typeAndSubmit`) and
    /// waits until the agent took it: its input box shows again, empty, on two reads in a row.
    /// False when it did not within `terminalSettingsAckTimeout`, or writing failed.
    private func typeTerminalCommand(_ command: String, port: DeckTerminalInputPort) async -> Bool {
        let (body, _) = DeckPromptDelivery.split(command)
        do {
            try await port.typeAndSubmit(body)
        } catch {
            showToast("切换模型失败：\(error.localizedDescription)")
            return false
        }
        let deadline = Date().addingTimeInterval(Self.terminalSettingsAckTimeout)
        var emptyReads = 0
        try? await Task.sleep(nanoseconds: Self.terminalSettingsPollNanoseconds)
        while Date() < deadline {
            if let box = await port.readBox(), box.text.isEmpty, !box.hasTokens {
                emptyReads += 1
                if emptyReads >= 2 { return true }
            } else {
                emptyReads = 0
            }
            try? await Task.sleep(nanoseconds: Self.terminalSettingsPollNanoseconds)
        }
        return false
    }

    /// Parts of a switch not typed after all go back in the queue, under anything picked since.
    private func requeueTerminalSettings(_ parts: [DeckPendingTerminalSettings], threadKey key: String) {
        var merged = DeckPendingTerminalSettings()
        for part in parts {
            merged.model = part.model ?? merged.model
            merged.effort = part.effort ?? merged.effort
        }
        let newer = pendingTerminalSettingsByThread[key] ?? DeckPendingTerminalSettings()
        merged.model = newer.model ?? merged.model
        merged.effort = newer.effort ?? merged.effort
        pendingTerminalSettingsByThread[key] = merged
    }

    /// The pending switch of tab `key` as what to type into `agent`, taken from the queue: the
    /// chip goes on showing it, until Claude Code logs an answer after it, Codex / TRAE show it
    /// in their footer, or agy in its status line. A Codex / TRAE switch whose model is not known
    /// is dropped, and told.
    func takePendingTerminalSettings(threadKey key: String, agent: DeckAgentPreset) -> [(command: String, part: DeckPendingTerminalSettings)] {
        guard let pending = pendingTerminalSettingsByThread.removeValue(forKey: key), !pending.isEmpty else { return [] }
        let running = activeThreadKey == key ? activeTerminalCodexRunningOnScreen?.model : nil
        let steps = pending.steps(for: agent, runningModel: running ?? selectedModelByThread[key])
        if steps.isEmpty {
            showToast("读不到 \(agent.shortName) 正在用的模型，没有切换推理强度")
            return []
        }
        if activeThreadKey == key { notePickAnchor(key) }
        if [.codex, .trae, .agy].contains(agent) {
            terminalSettingsAwaitingByThread[key] = pending
        }
        return steps
    }

    /// Codex / TRAE switched (their footer shows it, agy its status line payload) or did not: the chip
    /// shows the footer again after a while either way, and a switch the agent did not take is told.
    private func confirmTerminalSettings(threadKey key: String, agent: DeckAgentPreset) {
        guard let wanted = terminalSettingsAwaitingByThread[key] else { return }
        Task { @MainActor [weak self] in
            // The screen is read again a few times, sooner than the periodic refresh does.
            for pause in Self.terminalSettingsConfirmReads {
                try? await Task.sleep(nanoseconds: UInt64(pause * 1_000_000_000))
                guard let self, self.terminalSettingsAwaitingByThread[key] == wanted else { return }
                if self.activeThreadKey == key { await self.refreshActiveBlockDetails(silent: true, background: true) }
                if self.activeThreadKey == key, let shown = self.activeTerminalCodexRunningOnScreen,
                   self.terminalShows(shown, wanted, agent: agent) {
                    self.terminalSettingsAwaitingByThread.removeValue(forKey: key)
                    return
                }
            }
            guard let self, self.terminalSettingsAwaitingByThread[key] == wanted else { return }
            self.terminalSettingsAwaitingByThread.removeValue(forKey: key)
            // agy's transcript names a new model only once it answers: only its own report says
            // it did not switch.
            if agent == .agy, self.antigravityStatusByThread[key] == nil { return }
            if self.activeThreadKey == key, let shown = self.activeTerminalCodexRunningOnScreen,
               !self.terminalShows(shown, wanted, agent: agent) {
                self.showToast("\(agent.shortName) 没有切换过去，仍在用 \(shown.model)\(shown.effort.map { " \($0)" } ?? "")")
            }
        }
    }

    /// The agent's footer (status line) shows the switch: agy's names the model by its title, which
    /// the list may not carry; its title then counts.
    private func terminalShows(_ shown: (model: String, effort: String?), _ wanted: DeckPendingTerminalSettings, agent: DeckAgentPreset) -> Bool {
        if Self.footer(shown, matches: wanted) { return true }
        guard agent == .agy, let model = wanted.model,
              let entry = effectiveComposerCatalogModels.first(where: { $0.model == model || $0.id == model }),
              DeckRunningModel.antigravityCatalogEntry(named: shown.model, in: [entry]) != nil else { return false }
        return Self.footer((model, shown.effort), matches: wanted)
    }

    /// The footer shows the model and effort of `wanted` (what it does not name, it need not show).
    nonisolated static func footer(_ shown: (model: String, effort: String?), matches wanted: DeckPendingTerminalSettings) -> Bool {
        if let model = wanted.model, shown.model.caseInsensitiveCompare(model) != .orderedSame { return false }
        if let effort = wanted.effort, (shown.effort ?? "").caseInsensitiveCompare(effort) != .orderedSame { return false }
        return true
    }
}
