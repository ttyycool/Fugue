import XCTest
@testable import FugueDeck

/// Deck opens on t3code's draft ("要在 ⟨folder⟩ 里做些什么？" over the composer), not the old agent
/// cards: the centre shows the draft for a new tab, a draft, and nothing selected alike.
@MainActor
final class DeckDraftHeroTests: XCTestCase {
    private func makeStore() throws -> DeckStore {
        let control = NSTemporaryDirectory() + "deck-hero-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: control, withIntermediateDirectories: true)
        return DeckStore(autoStart: false, localControlDirectory: control)
    }

    func testNothingSelectedShowsTheDraftForTheComposersFolder() throws {
        let store = try makeStore()
        XCTAssertFalse(store.hasActiveThread)
        let hero = try XCTUnwrap(store.draftHero)
        XCTAssertEqual(hero.hostID, store.effectiveComposerHostID)
        XCTAssertEqual(hero.cwd, store.effectiveComposerCwd)
    }

    func testADraftShowsItsFolder() throws {
        let store = try makeStore()
        let cwd = FileManager.default.currentDirectoryPath
        store.beginDraft(hostID: DeckHostConfig.localMac.id, cwd: cwd, agent: .claude)
        let hero = try XCTUnwrap(store.draftHero)
        XCTAssertEqual(hero.hostID, DeckHostConfig.localMac.id)
        XCTAssertEqual(hero.cwd, cwd)
    }

    func testANewTabShowsItsHostAndFolder() throws {
        let store = try makeStore()
        let tab = store.createNewSession(hostID: DeckHostConfig.localMac.id, cwd: "/tmp/deck-hero-folder").tab
        let hero = try XCTUnwrap(store.draftHero)
        XCTAssertEqual(hero.hostID, tab.hostID)
        XCTAssertEqual(hero.cwd, tab.cwd)
    }

    func testTheDraftPageShowsOneComposer() throws {
        let store = try makeStore()
        XCTAssertFalse(store.showsBottomComposer, "nothing selected")
        store.beginDraft(hostID: DeckHostConfig.localMac.id, cwd: "/tmp", agent: .claude)
        XCTAssertFalse(store.showsBottomComposer, "a draft")
        store.createNewSession(hostID: DeckHostConfig.localMac.id, cwd: "/tmp/deck-hero-folder")
        XCTAssertFalse(store.showsBottomComposer, "a new tab")
    }

    /// An agent just started in a terminal tab has no turns yet; picking another agent that Deck
    /// starts in a terminal restarts the tab with it: no new tab, the same row, what was typed kept
    /// (user report 2026-12-09: each switch opened a new tab and they piled up in the session).
    func testAnotherAgentForAnEmptyTerminalAgentRestartsTheSameTab() throws {
        let store = DeckStore(autoStart: false)
        store.loadDemoShowcase()
        store.selectThread(hostID: DeckHostConfig.localMac.id, sessionID: "s-fugue", windowID: "w1")
        XCTAssertTrue(store.hasActiveThread)
        let oldKey = try XCTUnwrap(store.activeThreadKey)
        store.activeTranscript = DeckStructuredTranscript(agent_name: store.activeThreadAgentName, activity: .idle, source: "track_b_terminal",
                                                          source_path: nil, approval: nil, turns: [], viewport_tail: "")
        store.threadActivityByKey[oldKey] = .idle
        XCTAssertTrue(store.isActiveThreadEmptyForDirectSwitch)
        let pendingTabsBefore = store.pendingTabs.count
        let windowsBefore = store.hosts.flatMap(\.allSessions).flatMap(\.windows).count
        store.setDraftText("check the build", for: oldKey)

        store.switchComposerAgent(to: .agy)

        XCTAssertNil(store.activePendingTab, "no new tab")
        XCTAssertEqual(store.pendingTabs.count, pendingTabsBefore)
        XCTAssertEqual(store.hosts.flatMap(\.allSessions).flatMap(\.windows).count, windowsBefore, "no second row")
        XCTAssertNil(store.pendingAgentSwitch)
        XCTAssertEqual(store.activeThreadKey, oldKey)
        XCTAssertEqual(store.currentThreadAgentPreset, .agy)
        XCTAssertEqual(store.effectiveComposerAgent, .agy)
        XCTAssertNil(store.draftHero)
        XCTAssertTrue(store.showsBottomComposer)
        XCTAssertEqual(store.draftText(for: store.activeComposerKey), "check the build")
        XCTAssertEqual(store.activeTranscript?.agent_name, DeckAgentPreset.agy.shortName)
        XCTAssertEqual(store.activeTranscript?.turns.isEmpty, true)
    }

    /// Codex runs on Deck's App-Server, whose thread starts with the first prompt: the switch
    /// waits for it, then happens in the same tab, as for a conversation with turns.
    func testCodexForAnEmptyTerminalAgentSwitchesWithTheFirstPromptInTheSameTab() throws {
        let store = DeckStore(autoStart: false)
        store.loadDemoShowcase()
        store.selectThread(hostID: DeckHostConfig.localMac.id, sessionID: "s-fugue", windowID: "w1")
        let oldKey = try XCTUnwrap(store.activeThreadKey)
        store.activeTranscript = DeckStructuredTranscript(agent_name: store.activeThreadAgentName, activity: .idle, source: "track_b_terminal",
                                                          source_path: nil, approval: nil, turns: [], viewport_tail: "")
        store.threadActivityByKey[oldKey] = .idle

        store.switchComposerAgent(to: .codex)

        XCTAssertNil(store.activePendingTab, "no new tab")
        let pending = try XCTUnwrap(store.pendingAgentSwitch)
        XCTAssertEqual(pending.targetAgent, .codex)
        XCTAssertEqual(pending.sourceThreadKey, oldKey)
        XCTAssertFalse(pending.carryContextSummary, "nothing to hand over")
        XCTAssertEqual(store.effectiveComposerAgent, .codex)
        XCTAssertEqual(store.activeThreadKey, oldKey)
    }

    func testAnotherModelOfAnotherAgentForAnEmptyTerminalAgentRestartsTheTabWithIt() throws {
        let store = DeckStore(autoStart: false)
        store.loadDemoShowcase()
        store.selectThread(hostID: DeckHostConfig.localMac.id, sessionID: "s-fugue", windowID: "w1")
        let oldKey = try XCTUnwrap(store.activeThreadKey)
        store.activeTranscript = DeckStructuredTranscript(agent_name: store.activeThreadAgentName, activity: .idle, source: "track_b_terminal",
                                                          source_path: nil, approval: nil, turns: [], viewport_tail: "")
        store.threadActivityByKey[oldKey] = .idle

        store.selectProviderModel(agent: .trae, modelID: "Seed-Evolving")

        XCTAssertNil(store.activePendingTab)
        XCTAssertEqual(store.pendingAgentSwitch?.targetAgent, .trae)
        XCTAssertEqual(store.effectiveComposerSelectedModelID, "Seed-Evolving")

        store.pendingAgentSwitch = nil
        let cursorModel = store.catalogModels(for: .cursor, isLocal: true).first?.model
        store.selectProviderModel(agent: .cursor, modelID: cursorModel ?? "")
        XCTAssertNil(store.activePendingTab)
        XCTAssertNil(store.pendingAgentSwitch)
        XCTAssertEqual(store.activeThreadKey, oldKey)
        XCTAssertEqual(store.currentThreadAgentPreset, .cursor)
        if let cursorModel { XCTAssertEqual(store.selectedModelByThread[oldKey], cursorModel) }
    }
}
