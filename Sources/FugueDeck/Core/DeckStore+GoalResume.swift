import Foundation

/// 继续目标 on the card of a paused `/goal` (`DeckGoalBannerView`).
///
/// Codex and TRAE have a command for it: `/goal resume` marks the goal active again and the agent
/// carries on with it by itself ("Mark it active and continue when idle", Codex 0.179.0). The
/// prompt Deck sent instead (`goalResumePrompt`) ran one turn and left the goal paused (user report
/// 2026-12-19: a Codex conversation restarted in its tab, footer `Goal paused (/goal resume)`).
/// Deck's `.paused` stands for their paused, stalled and usage-limited goals alike, whose footers
/// all name `/goal resume`.
///
/// So for them the card types the command into the agent's own input box, as the composer types a
/// `/command` (`sendComposerMessage`): never a message of the conversation (no bubble, never
/// "排队中"), never a turn on an app-server, where `turn/start` would hand the text to the model.
/// A CLI attached to this Mac's server's app-server (`codex --remote`) is still its terminal UI in
/// a tab, and takes it there. The composer's draft, chips and quotes stay as they are.
///
/// Every other agent has no such command and gets the prompt, as before; so does a thread on
/// Deck's own app-server (for a server without the hosted one), which Deck reaches only through
/// that app-server. Its transcript carries no goal, so the card does not show there today.
extension DeckStore {
    /// What 继续目标 sends as a prompt where the agent has no command for it. English whatever the
    /// UI language (user decision 2026-12-19; it was 继续完成目标 before), the same words the Web
    /// Shell page types (`resumeGoal` in clients/fugue-web/palette.js).
    static let goalResumePrompt = "Continue working toward the goal"
    /// Codex's and TRAE's own command.
    static let goalResumeCommand = "/goal resume"

    /// The command 继续目标 types for the selected conversation; nil where it sends the prompt.
    var goalResumeCommand: String? {
        guard !isDemoShowcase, hasActiveThread, selectedAppServerThread == nil, selectedBlock != nil else { return nil }
        // The conversation's own agent, not one a staged switch would hand it to.
        switch currentThreadAgentPreset {
        case .codex, .trae: return Self.goalResumeCommand
        default: return nil
        }
    }

    public func resumePausedGoal() {
        guard let command = goalResumeCommand else {
            setDraftText(Self.goalResumePrompt, for: activeComposerKey)
            sendComposerMessage()
            return
        }
        sendTerminalCommand(command)
    }

    /// Types `command` into the selected terminal tab's agent the way the composer types a lone
    /// `/command`: not while the agent shows a screen only the user answers (trust, hooks, an
    /// update); a model / effort switch waiting for the tab goes in first; the input box is emptied
    /// first, and nothing is typed when it cannot be. Like the composer's, it goes at once while
    /// the agent works or asks something. Nothing is noted as a prompt, and nothing is put into
    /// the composer when it does not go.
    func sendTerminalCommand(_ command: String) {
        guard selectedBlock != nil else { return }
        let agent = currentThreadAgentPreset
        if let gate = activeTranscript?.interstitial {
            showToast("\(activeThreadAgentName) 正在等待你处理「\(gate.subject)」，先在上方选择；没有输入 \(command)")
            return
        }
        let threadKey = activeThreadKey
        let sequence = Self.promptSequence(command)
        let switchFirst = threadKey.map { !(pendingTerminalSettingsByThread[$0]?.isEmpty ?? true) || terminalSettingsApplyTasks[$0] != nil } ?? false
        // A terminal Deck reads (a local tab) took the switch command by command already; one on
        // another host gets it with the command, each given time to be taken.
        let readable = selectedTerminalInputIsReadable
        let deliver = { [weak self] in
            guard let self else { return }
            let commands = readable ? [] : (threadKey.map { self.takePendingTerminalSettings(threadKey: $0, agent: agent).map(\.command) } ?? [])
            if commands.isEmpty {
                self.sendRawInput(sequence, prompt: true)
            } else {
                self.sendInOrder(commands + [sequence], gap: Self.unreadTerminalCommandGapNanoseconds)
            }
        }
        guard terminalInputTarget() != nil || switchFirst else {
            deliver()
            return
        }
        Task { [weak self] in
            guard let self else { return }
            if switchFirst, let threadKey {
                let switched = readable
                    ? await self.applyTerminalSettingsBeforePrompt(threadKey: threadKey)
                    : await self.waitUntilTerminalAgentIdle(threadKey: threadKey)
                guard switched else {
                    self.showToast("\(agent.shortName) 没能先切换模型，没有输入 \(command)")
                    return
                }
            }
            if await self.clearTerminalInputBeforeSending() {
                deliver()
            } else {
                self.showToast("\(self.terminalInputFailure)，没有输入 \(command)", warning: true)
            }
        }
    }
}
