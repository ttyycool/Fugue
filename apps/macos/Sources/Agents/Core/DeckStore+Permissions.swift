import Foundation

/// The composer's permission mode: what the agent actually runs with, read back from it, and
/// switched where the agent allows it (`DeckPermissionControl`).
extension DeckStore {
    /// What a terminal agent started from Deck gets on its command line.
    func launchPermissionArguments(for agent: DeckAgentPreset) -> [String] {
        DeckLaunchPermissions.arguments(for: agent, claudeMode: claudeLaunchPermissionMode)
    }

    /// The mode the next Claude Code started from Deck starts in.
    public func setClaudeLaunchPermissionMode(_ mode: DeckClaudePermissionMode) {
        claudeLaunchPermissionMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: claudeLaunchPermissionModeKey)
    }

    /// The composer is about to start an agent rather than talk to one already running.
    public var composerStartsAnAgent: Bool {
        pendingAgentSwitch != nil || activePendingTab != nil || !hasActiveThread
    }

    /// How the composer shows and changes the permission mode of the agent it talks to.
    public var composerPermissionControl: DeckPermissionControl {
        if composerStartsAnAgent {
            return DeckPermissionControl.control(for: effectiveComposerAgent, viaAppServer: effectiveComposerIsAppServer)
        }
        return DeckPermissionControl.control(for: currentThreadAgentPreset, viaAppServer: isActiveThreadAppServer)
    }

    /// The approval policy and sandbox the selected Codex / TRAE thread runs with, as its server
    /// reported them; nil before it has.
    public var activeAppServerPermissions: DeckAppServerPermissions? {
        guard isActiveThreadAppServer, let key = activeThreadKey else { return nil }
        return appServerPermissionsByThread[key]
    }

    /// The mode Claude Code shows in the selected terminal tab; nil when its status line is not
    /// on screen (or the tab is not Claude Code).
    public var activeClaudePermissionMode: DeckClaudePermissionMode? {
        guard !composerStartsAnAgent, !isActiveThreadAppServer, currentThreadAgentPreset == .claude else { return nil }
        return DeckClaudePermissionMode.current(onScreen: String(activeRawTerminal.suffix(6000)))
    }

    public var isSwitchingActivePermissionMode: Bool {
        guard let key = activeThreadKey else { return false }
        return switchingPermissionModeThreadKey == key
    }

    /// Switches Claude Code in the selected terminal tab to `mode`, the way it is done by hand:
    /// Shift+Tab, until its status line shows the mode. Every press is checked on the screen.
    public func switchClaudePermissionMode(to mode: DeckClaudePermissionMode) {
        guard let key = activeThreadKey, switchingPermissionModeThreadKey == nil else { return }
        if activeClaudePermissionMode == mode { return }
        if let gate = activeTranscript?.interstitial {
            showToast("Claude Code 在等你处理「\(gate.subject)」，处理好后再切换模式")
            return
        }
        if activeClaudeQuestion != nil || activeTranscript?.approval != nil {
            showToast("Claude Code 正在等你回答，先回答它再切换模式")
            return
        }
        guard let driver = claudeTerminalDriver() else {
            showToast("这个终端不能远程操作，请在终端里按 Shift+Tab 切换")
            return
        }
        switchingPermissionModeThreadKey = key
        Task { [weak self] in
            do {
                let reached = try await DeckClaudePermissionMode.switchMode(
                    to: mode,
                    pressShiftTab: { try await driver.raw("\u{1b}[Z") },
                    screen: driver.screen
                )
                self?.showToast("Claude Code 已切到 \(reached.label)")
            } catch {
                self?.showToast(error.localizedDescription)
            }
            self?.switchingPermissionModeThreadKey = nil
            await self?.refreshActiveBlockDetails(silent: true, background: true)
        }
    }
}
