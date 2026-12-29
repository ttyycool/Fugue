import Foundation

// MARK: - A new tab giving way to what its agent became

/// A new session or tab Deck made, and what Fugue makes of it: the session Fugue creates, the
/// window the agent runs in, or the App-Server thread with its linked terminal tab.
///
/// The new tab's row stays, selected and launching, until Fugue lists what replaces it; then, in
/// the update that brings that list, the row gives way to it and the selection moves with it, so
/// no state in between is ever drawn. Before, the tab was dropped first and the new window was
/// selected after a refresh: in between nothing was selected, the refresh's selection fallback
/// picked the first session's tab, and a window whose agent Fugue had not seen run yet was not
/// listed at all (user report 2026-12-07: the highlight jumped around after New Session).
extension DeckStore {
    /// The pending session gives way to Fugue's session `sessionID` once Fugue lists it.
    /// `shellWindowID`, the window Fugue opened it with, is closed by the launch: never listed.
    func pendingSession(_ pendingID: String, becomes sessionID: String, closingShellWindow shellWindowID: String?) {
        if let shellWindowID { windowsClosingForLaunch[shellWindowID] = Date() }
        if let idx = pendingSessions.firstIndex(where: { $0.id == pendingID }) {
            pendingSessions[idx].realSessionID = sessionID
        }
        completePendingHandovers()
    }

    /// The pending tab gives way to window `windowID` once Fugue lists it. The window is listed
    /// as `agentName` from then on, before Fugue sees the agent run in it.
    func pendingTab(_ tabID: String, becomesWindow windowID: String, agentName: String) {
        launchedAgentWindows[windowID] = DeckLaunchedAgentWindow(agentName: agentName)
        if let idx = pendingTabs.firstIndex(where: { $0.id == tabID }) {
            pendingTabs[idx].materializingWindowID = windowID
            // A new conversation: what is read for the window before the agent logged it is not.
            freshConversationsByWindowID[windowID] = DeckFreshConversation(firstPrompt: pendingTabs[idx].firstPrompt)
        }
        completePendingHandovers()
    }

    /// The pending tab gives way to App-Server thread `key` once the thread's terminal tab is
    /// linked and listed (its row is then where it stays); its row is not shown before.
    func pendingTab(_ tabID: String, becomesAppThread key: String) {
        if let idx = pendingTabs.firstIndex(where: { $0.id == tabID }) {
            pendingTabs[idx].materializingAppThreadKey = key
        }
        completePendingHandovers()
    }

    /// The ids of a session's tabs in Fugue's order, those Deck does not list included.
    func fugueWindowOrder(hostID: String, sessionID: String) -> [String] {
        hosts.first(where: { $0.id == hostID })?.allSessions.first(where: { $0.session_id == sessionID })?.windows.map(\.fugueWindowID) ?? []
    }

    /// App-Server threads a new tab is turning into: not listed until it has.
    var appThreadKeysBeingMaterialized: Set<String> {
        Set(pendingTabs.compactMap(\.materializingAppThreadKey))
    }

    /// Refreshes `hostID` until the tab has given way (Fugue lists its window a moment after
    /// making it); after about 8 s it gives way anyway. True when Fugue listed it in time.
    @discardableResult
    func awaitHandover(ofPendingTab tabID: String, refreshing hostID: String) async -> Bool {
        let windowID = pendingTabs.first(where: { $0.id == tabID })?.materializingWindowID
        for delay in [0.0, 0.3, 0.7, 1.0, 1.5, 2.0, 2.5] {
            guard pendingTabs.contains(where: { $0.id == tabID }) else {
                showLaunchedWindowIfTabWasClosed(windowID, hostID: hostID)
                return true
            }
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            await refreshHostState(id: hostID)
        }
        guard pendingTabs.contains(where: { $0.id == tabID }) else {
            showLaunchedWindowIfTabWasClosed(windowID, hostID: hostID)
            return true
        }
        forceHandover(ofPendingTab: tabID)
        return false
    }

    /// The user closed the new tab while its agent started: the launch still shows the agent's
    /// window, as it always did (its first prompt is typed into what is selected).
    private func showLaunchedWindowIfTabWasClosed(_ windowID: String?, hostID: String) {
        guard let windowID, selectedWindowID != windowID,
              let session = hosts.first(where: { $0.id == hostID })?.allSessions
                .first(where: { $0.windows.contains { $0.fugueWindowID == windowID } }) else { return }
        selectThread(hostID: hostID, sessionID: session.session_id, windowID: windowID)
    }

    /// The tab gives way now, to what it was turning into, listed or not.
    func forceHandover(ofPendingTab tabID: String) {
        guard let tab = pendingTabs.first(where: { $0.id == tabID }) else { return }
        let realSessionID = pendingSessions.first(where: { $0.id == tab.sessionID && $0.hostID == tab.hostID })?.realSessionID
        if let realSessionID {
            moveTabs(ofPendingSession: tab.sessionID, hostID: tab.hostID, to: realSessionID)
        }
        if let windowID = tab.materializingWindowID {
            let sessionID = hosts.first(where: { $0.id == tab.hostID })?.allSessions
                .first(where: { $0.windows.contains { $0.fugueWindowID == windowID } })?.session_id
                ?? realSessionID ?? tab.sessionID
            finishHandover(tab, toWindow: windowID, sessionID: sessionID)
        } else if let key = tab.materializingAppThreadKey {
            finishHandover(tab, toAppThread: key)
        } else {
            removePendingTab(tab)
            reapplyVisibleSessions(hostID: tab.hostID)
        }
    }

    /// Run in the update that brings a host's list from Fugue, before anything looks at the
    /// selection: every new session and tab whose replacement is now listed gives way to it.
    func completePendingHandovers() {
        pruneLaunchMarks()
        var touchedHosts = Set<String>()
        for pending in pendingSessions {
            guard let realID = pending.realSessionID,
                  hosts.first(where: { $0.id == pending.hostID })?.allSessions.contains(where: { $0.session_id == realID }) == true
            else { continue }
            moveTabs(ofPendingSession: pending.id, hostID: pending.hostID, to: realID)
            touchedHosts.insert(pending.hostID)
        }
        for hostID in touchedHosts { reapplyVisibleSessions(hostID: hostID) }

        for tab in pendingTabs {
            if let windowID = tab.materializingWindowID,
               let session = hosts.first(where: { $0.id == tab.hostID })?.allSessions
                .first(where: { $0.windows.contains { $0.fugueWindowID == windowID } }),
               !pendingSessions.contains(where: { $0.id == tab.sessionID && $0.hostID == tab.hostID }) {
                finishHandover(tab, toWindow: windowID, sessionID: session.session_id)
            } else if let key = tab.materializingAppThreadKey, let link = linkedTerminalByAppServerKey[key],
                      hosts.first(where: \.config.isLocal)?.allSessions
                        .contains(where: { $0.session_id == link.sessionID && $0.windows.contains { $0.fugueWindowID == link.windowID } }) == true {
                finishHandover(tab, toAppThread: key)
            }
        }
    }

    // MARK: - Steps

    private func moveTabs(ofPendingSession pendingID: String, hostID: String, to realID: String) {
        for idx in pendingTabs.indices where pendingTabs[idx].sessionID == pendingID && pendingTabs[idx].hostID == hostID {
            pendingTabs[idx].sessionID = realID
        }
        // A group the user folded stays folded.
        if collapsedSessionKeys.contains("\(hostID)::\(pendingID)") {
            collapsedSessionKeys.insert("\(hostID)::\(realID)")
        } else {
            collapsedSessionKeys.remove("\(hostID)::\(realID)")
        }
        pendingSessions.removeAll { $0.id == pendingID && $0.hostID == hostID }
    }

    private func removePendingTab(_ tab: DeckPendingTab) {
        let composerKey = "pending-tab::\(tab.id)"
        pendingTabs.removeAll { $0.id == tab.id }
        draftsByThread.removeValue(forKey: composerKey)
        contextChipsByThread.removeValue(forKey: composerKey)
        if pendingSessions.contains(where: { $0.id == tab.sessionID && $0.hostID == tab.hostID }),
           !pendingTabs.contains(where: { $0.sessionID == tab.sessionID && $0.hostID == tab.hostID }) {
            pendingSessions.removeAll { $0.id == tab.sessionID && $0.hostID == tab.hostID }
        }
    }

    /// The launch shows what it started (its first prompt is typed there), as before.
    private func finishHandover(_ tab: DeckPendingTab, toWindow windowID: String, sessionID: String) {
        removePendingTab(tab)
        reapplyVisibleSessions(hostID: tab.hostID)
        selectThread(hostID: tab.hostID, sessionID: sessionID, windowID: windowID)
    }

    private func finishHandover(_ tab: DeckPendingTab, toAppThread key: String) {
        removePendingTab(tab)
        reapplyVisibleSessions(hostID: tab.hostID)
        if let thread = appServerRuntimes.flatMap(\.threads).first(where: { $0.id == key }) {
            selectAppServerThread(provider: thread.provider, threadID: thread.threadID)
        }
    }

    /// Drops the marks of launched windows Fugue has seen running their agent for a few seconds
    /// or that are gone, and of closed shell windows Fugue no longer lists.
    private func pruneLaunchMarks() {
        guard !launchedAgentWindows.isEmpty || !windowsClosingForLaunch.isEmpty || !freshConversationsByWindowID.isEmpty else { return }
        let windows = Dictionary(
            hosts.flatMap(\.allSessions).flatMap(\.windows).map { ($0.fugueWindowID, $0) },
            uniquingKeysWith: { first, second in first.hasActiveAgent ? first : second }
        )
        let waitedOn = Set(pendingTabs.compactMap(\.materializingWindowID))
        let now = Date()
        var launched = launchedAgentWindows
        for (windowID, mark) in launchedAgentWindows {
            if let running = mark.runningSince {
                // Fugue saw the agent run: the window is listed as its own a little longer.
                if windows[windowID] == nil || now.timeIntervalSince(running) > DeckLaunchedAgentWindow.settling {
                    launched.removeValue(forKey: windowID)
                }
            } else if let window = windows[windowID] {
                if window.hasActiveAgent { launched[windowID]?.runningSince = now }
            } else if !waitedOn.contains(windowID), now.timeIntervalSince(mark.since) > 10 {
                launched.removeValue(forKey: windowID)
            }
        }
        if launched != launchedAgentWindows { launchedAgentWindows = launched }
        freshConversationsByWindowID = freshConversationsByWindowID.filter {
            now.timeIntervalSince($0.value.since) < DeckFreshConversation.watchFor
        }
        windowsClosingForLaunch = windowsClosingForLaunch.filter { windowID, since in
            let age = now.timeIntervalSince(since)
            return age < 30 && (windows[windowID] != nil || age < 3)
        }
    }
}
