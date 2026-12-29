import AppKit
import FugueServerSettingsKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// Commands the user registered for coding agents, in Fugue Agents: picked beside the agents for a
/// new conversation, with their own models; one that does not start leaves the conversation in the
/// list and the message in the composer, and never starts the agent's usual command instead.
@MainActor
final class DeckAgentCommandsTests: XCTestCase {
    private static let lab: [String: Any] = ["id": "cmd-lab", "command": "codex-lab", "name": "", "display_name": "codex-lab", "agent": "codex", "config_dir": "~/.codex-lab"]
    private static let work: [String: Any] = ["id": "cmd-work", "command": "claude-work", "name": "Work", "display_name": "Work", "agent": "claude", "config_dir": ""]
    private static let prompt = "把登录页的错误提示改成中文，别漏了网络超时那条"

    private func server(commands: [[String: Any]] = [lab, work]) throws -> MockLocalControlServer {
        let server = try MockLocalControlServer()
        server.seedSession(
            id: "session:web", label: "fugue-web",
            windows: [.init(id: "window:w-1", label: "梳理支付回调的重试", blockID: "block:b-1", programName: "claude", title: "Claude Code", cwd: "/tmp", statusState: "idle")])
        server.setListedFeatures(MockLocalControlServer.serverFeatures + ["agent_launch.v1", "agent_commands.v1", "agent_launch.prompt.v1"])
        server.serverReplies["agent.commands.list"] = { _ in .success(["commands": commands, "config_dir_checked": ["claude", "codex", "traex", "agy"]]) }
        server.serverReplies["agent.commands.models"] = { params in
            guard params["id"] as? String == "cmd-lab" else {
                return .success(["models_state": "failed", "models_error": "agent_command_no_models", "models": [Any]()])
            }
            return .success(["models_state": "ok", "models": [
                ["id": "lab-large", "label": "Lab Large", "efforts": ["medium", "high"], "default_effort": "high"],
                ["id": "lab-small", "label": "Lab Small", "efforts": [String]()],
            ]])
        }
        server.serverReplies["session.view"] = { [weak server] params in
            let sessions = (server?.serverState()["sessions"] as? [[String: Any]]) ?? []
            return .success(sessions.first { $0["session_id"] as? String == params["session_id"] as? String } ?? [:])
        }
        return server
    }

    private func store(on server: MockLocalControlServer) async -> DeckStore {
        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        await store.connectHost(id: DeckHostConfig.localMac.id)
        await store.refreshAgentCommands(hostID: DeckHostConfig.localMac.id)
        return store
    }

    private func waitUntil(_ timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    private func newTab(_ store: DeckStore) -> DeckPendingTab {
        store.createNewTab(hostID: DeckHostConfig.localMac.id, sessionID: "session:web", cwd: "/tmp", agent: .codex)
    }

    // MARK: Choosing

    func testWithNothingRegisteredTheComposerAndThePickerAreAsBefore() async throws {
        let server = try server(commands: [])
        defer { server.stop() }
        let store = await store(on: server)
        defer { store.shutdownAllTransports() }
        _ = newTab(store)
        XCTAssertTrue(store.pickerAgentCommands.isEmpty)
        XCTAssertNil(store.composerAgentCommand)
        XCTAssertFalse(store.composerIsOnOwnAccount)
        XCTAssertFalse(DeckThreadHeaderContent(store: store).path.contains(" · "))
    }

    func testPickingACommandsModelKeepsTheUsualAgentsChoices() async throws {
        let server = try server()
        defer { server.stop() }
        let store = await store(on: server)
        defer { store.shutdownAllTransports() }
        _ = newTab(store)
        store.preferredModelByAgent[.codex] = "usual-model"
        XCTAssertEqual(store.pickerAgentCommands.map(\.display_name), ["codex-lab", "Work"])

        store.loadCommandModels(id: "cmd-lab")
        XCTAssertEqual(store.models(ofCommand: "cmd-lab"), .loading)
        let listed = await waitUntil { store.models(ofCommand: "cmd-lab") != .loading }
        XCTAssertTrue(listed)
        let rows = store.modelsForPicker(command: try XCTUnwrap(store.pickerAgentCommands.first))
        guard rows.map(\.displayName) == ["Lab Large", "Lab Small"] else { return XCTFail("\(rows)") }
        store.pickModelInPicker(rows[0])

        XCTAssertEqual(store.composerAgentCommand?.name, "codex-lab")
        XCTAssertEqual(store.effectiveComposerAgent, .codex)
        XCTAssertEqual(DeckModelPickerTrigger.modelTitle(store), "Lab Large")
        XCTAssertEqual(store.effectiveComposerEffort, "high")
        XCTAssertTrue(store.isPickerItemSelected(rows[0]))
        XCTAssertFalse(store.isPickerItemSelected(rows[1]))
        XCTAssertTrue(store.composerIsOnOwnAccount, "the usual account's quota is not shown for it")
        XCTAssertEqual(store.preferredModelByAgent[.codex], "usual-model")
        XCTAssertTrue(DeckThreadHeaderContent(store: store).path.hasPrefix("codex-lab · "))

        store.selectProviderModel(agent: .codex, modelID: "usual-model")
        XCTAssertNil(store.composerAgentCommand, "the agent's own row is its usual command")
        XCTAssertFalse(store.composerIsOnOwnAccount)
    }

    func testWithoutAModelListItsDefaultOrATypedNameIsUsed() async throws {
        let server = try server()
        defer { server.stop() }
        let store = await store(on: server)
        defer { store.shutdownAllTransports() }
        _ = newTab(store)
        store.loadCommandModels(id: "cmd-work")
        let failed = await waitUntil { store.models(ofCommand: "cmd-work") == .failed(AgentCommandProblem(kind: .noModels)) }
        XCTAssertTrue(failed)

        store.pickCommandModel(commandID: "cmd-work", modelID: "")
        XCTAssertEqual(DeckModelPickerTrigger.modelTitle(store), "默认模型")
        XCTAssertNil(store.effectiveComposerSelectedModelID)
        store.pickCommandModel(commandID: "cmd-work", modelID: " my-model ")
        XCTAssertEqual(DeckModelPickerTrigger.modelTitle(store), "my-model")

        store.loadCommandModels(id: "cmd-work", refresh: true)
        let asked = await waitUntil { server.serverCalls("agent.commands.models").count == 2 }
        XCTAssertTrue(asked)
        XCTAssertEqual(server.serverCalls("agent.commands.models").last?["refresh"] as? Bool, true)
    }

    func testTheListFollowsWhatIsRegistered() async throws {
        let server = try server()
        defer { server.stop() }
        let store = await store(on: server)
        defer { store.shutdownAllTransports() }
        _ = newTab(store)
        store.pickCommandModel(commandID: "cmd-lab", modelID: "")
        server.serverReplies["agent.commands.list"] = { _ in .success(["commands": [Self.work]]) }
        server.pushServerEvent("settings.changed", payload: ["area": "agent_commands"])
        let followed = await waitUntil { store.pickerAgentCommands.map(\.id) == ["cmd-work"] }
        XCTAssertTrue(followed)
        XCTAssertEqual(store.composerAgentCommand?.name, "codex-lab", "one picked and then removed is not swapped for the usual command")
        XCTAssertEqual(store.models(ofCommand: "cmd-lab"), .failed(AgentCommandProblem(kind: .notRegistered)))
    }

    // MARK: Starting

    func testACommandStartsWithItsModelAndGivesItsNameToTheConversation() async throws {
        let server = try server()
        defer { server.stop() }
        server.serverReplies["agent.launch"] = { [weak server] params in
            guard let server else { return .success([:]) }
            let opened = server.openAgentWindow(params, program: "codex")
            server.blockFields[opened["block_id"] as! String] = ["agent_command": ["id": "cmd-lab", "name": "codex-lab", "state": "running"], "own_account": true]
            return .success(opened)
        }
        let store = await store(on: server)
        defer { store.shutdownAllTransports() }
        let tab = newTab(store)
        store.loadCommandModels(id: "cmd-lab")
        _ = await waitUntil { store.models(ofCommand: "cmd-lab") != .loading }
        store.pickCommandModel(commandID: "cmd-lab", modelID: "lab-large")
        await store.launchAgentInPendingTab(tabID: tab.id, agent: .codex)

        let launch = try XCTUnwrap(server.serverCalls("agent.launch").first)
        XCTAssertEqual(launch["command_id"] as? String, "cmd-lab")
        XCTAssertNil(launch["agent"], "the command says which agent")
        XCTAssertNil(launch["label"], "the tab has the command's name and the conversation's title")
        XCTAssertEqual(launch["model"] as? String, "lab-large")
        XCTAssertEqual(launch["effort"] as? String, "high")
        XCTAssertTrue(store.pendingTabs.isEmpty)
        XCTAssertNil(store.activeCommandFailure)
        XCTAssertEqual(store.composerAgentCommand?.name, "codex-lab")
        XCTAssertTrue(store.composerIsOnOwnAccount)
        XCTAssertTrue(DeckThreadHeaderContent(store: store).path.hasPrefix("codex-lab · "))
        XCTAssertEqual(store.pickerAgentCommands.map(\.id), ["cmd-lab"], "an open conversation keeps its command")
    }

    /// Begun on the blank first page, on the command's own default model or one typed in: it starts
    /// with no reasoning level, not with the usual agent's.
    func testFromTheBlankPageACommandGetsNoLevelOfTheUsualAgent() async throws {
        let server = try server()
        defer { server.stop() }
        server.serverReplies["agent.launch"] = { [weak server] params in .success(server?.openAgentWindow(params, program: "codex") ?? [:]) }
        let store = await store(on: server)
        defer { store.shutdownAllTransports() }
        let high = DeckReasoningEffortOption(effort: "xhigh")
        for agent in [DeckAgentPreset.codex, .claude] {
            store.discoveredModelsByAgent[agent] = [DeckAppServerModel(id: "usual", model: "usual", displayName: "Usual", supportedEfforts: [high],
                                                                       defaultEffort: "xhigh", isDefault: true)]
        }
        for (index, model) in ["", "typed-in"].enumerated() {
            store.beginDraft(hostID: DeckHostConfig.localMac.id, cwd: "/tmp", agent: .codex, existingSessionID: "session:web")
            store.pickCommandModel(commandID: "cmd-lab", modelID: model)
            store.setDraftText("hello \(index)", for: store.activeComposerKey)
            store.sendComposerMessage()
            let asked = await waitUntil { server.serverCalls("agent.launch").count == index + 1 }
            XCTAssertTrue(asked)
            let launch = try XCTUnwrap(server.serverCalls("agent.launch").last)
            XCTAssertEqual(launch["command_id"] as? String, "cmd-lab")
            XCTAssertNil(launch["effort"], "\(launch)")
            XCTAssertEqual(launch["model"] as? String, model.isEmpty ? nil : model)
        }
    }

    func testARefusedCommandLeavesTheConversationAndTheMessage() async throws {
        let server = try server()
        defer { server.stop() }
        server.serverReplies["agent.launch"] = { _ in
            .failure(.init(message: "agent_command_missing: command not found: codex-lab", data: ["code": "agent_command_missing", "word": "codex-lab"]))
        }
        let store = await store(on: server)
        defer { store.shutdownAllTransports() }
        let tab = newTab(store)
        store.pickCommandModel(commandID: "cmd-lab", modelID: "lab-large")
        store.setDraftText(Self.prompt, for: store.activeComposerKey)
        store.sendComposerMessage()
        let failed = await waitUntil { store.activeCommandFailure != nil && store.launchingPendingTabID == nil }
        XCTAssertTrue(failed)

        let failure = try XCTUnwrap(store.activeCommandFailure)
        XCTAssertEqual(failure.name, "codex-lab")
        XCTAssertEqual(failure.problem, AgentCommandProblem(kind: .missing, details: AgentCommandDetails(word: "codex-lab")))
        XCTAssertTrue(failure.heldMessage)
        XCTAssertEqual(store.draftText(for: store.activeComposerKey), Self.prompt)
        XCTAssertEqual(store.pendingTabs.map(\.id), [tab.id])
        XCTAssertEqual(store.shownTitle(of: try XCTUnwrap(store.pendingTabs.first)), Self.prompt)
        XCTAssertEqual(store.composerAgentCommand?.name, "codex-lab")
        XCTAssertEqual(server.serverCalls("agent.launch").count, 1, "nothing else is started in its place")

        server.serverReplies["agent.launch"] = { [weak server] params in .success(server?.openAgentWindow(params, program: "codex") ?? [:]) }
        store.retryCommandLaunch()
        let started = await waitUntil(10) { store.pendingTabs.isEmpty }
        XCTAssertTrue(started)
        XCTAssertEqual(server.serverCalls("agent.launch").last?["command_id"] as? String, "cmd-lab")
        XCTAssertTrue(store.commandFailures.isEmpty)
    }

    func testACommandThatQuitsClosesItsTerminalAndSaysWhatItShowed() async throws {
        let server = try server()
        defer { server.stop() }
        server.serverReplies["agent.launch"] = { [weak server] params in
            guard let server else { return .success([:]) }
            let opened = server.openAgentWindow(params, program: "zsh")
            server.blockFields[opened["block_id"] as! String] = [
                "agent_command": ["id": "cmd-lab", "name": "codex-lab", "state": "failed", "code": "agent_command_did_not_start", "message": "it ended", "details": [String: Any]()],
            ]
            return .success(opened)
        }
        server.serverReplies["block.capture"] = { _ in .success(["output": "% codex-lab -m lab-large\ncodex-lab: no route to host\n% "]) }
        let store = await store(on: server)
        defer { store.shutdownAllTransports() }
        // From the blank first page: there is no row for it yet.
        store.beginDraft(hostID: DeckHostConfig.localMac.id, cwd: "/tmp", agent: .codex, existingSessionID: "session:web")
        store.pickCommandModel(commandID: "cmd-lab", modelID: "lab-large")
        store.setDraftText(Self.prompt, for: store.activeComposerKey)
        store.sendComposerMessage()
        let failed = await waitUntil { store.activeCommandFailure != nil }
        XCTAssertTrue(failed)

        XCTAssertEqual(store.activeCommandFailure?.problem.kind, .didNotStart)
        XCTAssertEqual(store.activeCommandFailure?.output, "codex-lab: no route to host")
        XCTAssertEqual(server.snapshotSessions().flatMap(\.windows).map(\.id), ["window:w-1"], "its terminal is closed")
        XCTAssertEqual(store.pendingTabs.count, 1, "the conversation is in the list")
        XCTAssertEqual(store.draftText(for: store.activeComposerKey), Self.prompt)
        XCTAssertEqual(store.activeDraft?.modelID, "lab-large")
        XCTAssertNil(store.shownOutgoingTurn)
    }

    /// Its tab is shown once the command is seen running, when the agent may have the message in
    /// its log already: it is not shown a second time as on its way.
    func testAMessageTheAgentLoggedBeforeItsTabWasShownIsNotShownTwice() async throws {
        let server = try server()
        defer { server.stop() }
        let store = await store(on: server)
        defer { store.shutdownAllTransports() }
        store.selectThread(hostID: DeckHostConfig.localMac.id, sessionID: "session:web", windowID: "window:w-1")
        let key = try XCTUnwrap(store.activeThreadKey)
        var log = DeckStore.newConversation(of: .codex)
        log.source_path = "/r/new.jsonl"
        log.turns = [DeckTranscriptTurn(id: "u-1", kind: .user, text: Self.prompt)]
        store.activeTranscript = log
        store.noteFirstPrompt(Self.prompt, images: [], threadKey: key, id: nil, onCommandLine: true)
        XCTAssertTrue(store.undeliveredPrompts(for: key, in: log).isEmpty)
        store.pendingPromptsByThread[key] = nil
        store.noteFirstPrompt(Self.prompt, images: [], threadKey: key, id: nil)
        XCTAssertEqual(store.undeliveredPrompts(for: key, in: log).count, 1, "typed in later, the turn there is an earlier one")
    }

    func testWhatACommandSaidIsToldFromWhatWasTyped() {
        XCTAssertEqual(DeckStore.commandOutput(onScreen: "Last login: today\n~ % codex-lab -- \"$(cat '/tmp/launch-prompts/a.txt')\"\nbad gateway\n\n~ % \n"), "bad gateway")
        XCTAssertNil(DeckStore.commandOutput(onScreen: "~ % codex-lab\n~ % "))
        XCTAssertNil(DeckStore.commandOutput(onScreen: ""))
    }

    // MARK: Renders

    /// With `FUGUE_DECK_RENDER_DIR` set, saves the window with a command picked, its models, a
    /// list it could not get, and one that did not start.
    func testRenderCommands() async throws {
        guard let dir = ProcessInfo.processInfo.environment["FUGUE_DECK_RENDER_DIR"] else { throw XCTSkip("FUGUE_DECK_RENDER_DIR not set") }
        NSApplication.shared.setActivationPolicy(.accessory)
        ServerSettingsLocalization.language = .simplifiedChinese
        defer { ServerSettingsLocalization.language = .english }
        let server = try server()
        defer { server.stop() }
        server.serverReplies["agent.launch"] = { _ in
            .failure(.init(message: "agent_command_missing: command not found: codex-lab", data: ["code": "agent_command_missing", "word": "codex-lab"]))
        }
        let store = await store(on: server)
        defer { store.shutdownAllTransports() }
        _ = newTab(store)
        for id in ["cmd-lab", "cmd-work"] { store.loadCommandModels(id: id) }
        _ = await waitUntil { ["cmd-lab", "cmd-work"].allSatisfy { store.models(ofCommand: $0) != .loading } }
        store.setDraftText(Self.prompt, for: store.activeComposerKey)
        store.pickCommandModel(commandID: "cmd-lab", modelID: "lab-large")
        store.modelPickerOpen = true
        try await snap(store, "new", dir)
        store.pickCommandModel(commandID: "cmd-work", modelID: "")
        try await snap(store, "no-models", dir)
        store.modelPickerOpen = false
        store.pickCommandModel(commandID: "cmd-lab", modelID: "lab-large")
        store.sendComposerMessage()
        _ = await waitUntil { store.activeCommandFailure != nil && store.launchingPendingTabID == nil }
        try await snap(store, "not-started", dir)
    }

    private func snap(_ store: DeckStore, _ name: String, _ dir: String) async throws {
        for dark in [false, true] {
            store.isDarkMode = dark
            let size = NSSize(width: 1180, height: 760)
            let root = DeckRootView(store: store, palette: dark ? .dark : .light, onNewThread: { _, _, _ in }, onAddRemoteHost: {})
                .frame(width: size.width, height: size.height)
            let hosting = NSHostingView(rootView: root)
            hosting.frame = NSRect(origin: .zero, size: size)
            let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30000, y: -30000), size: size), styleMask: [.borderless], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.contentView = hosting
            window.orderFrontRegardless()
            defer { window.orderOut(nil); window.contentView = nil }
            let until = Date().addingTimeInterval(1)
            while Date() < until { try? await Task.sleep(nanoseconds: 20_000_000); hosting.layoutSubtreeIfNeeded() }
            let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds)!
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])!
                .write(to: URL(fileURLWithPath: dir).appendingPathComponent("command-\(name)-\(dark ? "dark" : "light").png"))
        }
    }
}
