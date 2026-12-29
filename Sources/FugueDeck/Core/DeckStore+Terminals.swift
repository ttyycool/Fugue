import AppKit
import Foundation
import FugueServerSettingsKit

/// The `socketPath` of a `DeckTerminalLink` to a tab on this Mac's fugue-server (links saved
/// before named the Fugue app's socket; such a link is looked for again on this Mac's server).
let deckThisMacServerLinkSocket = "fugue-server://local"

/// Where Deck acts on a terminal it lists: the fugue-server running it, this Mac's (over its local
/// socket) or a remote host's (over WebSocket, a relay, an SSH tunnel or a socket path). Deck
/// never talks to the Fugue Terminal app.
extension DeckStore {
    /// This Mac's fugue-server, when Deck is connected to it.
    var localServer: DeckServerClient? { connectedClient(hostID: DeckHostConfig.localMac.id) }

    func route(for transport: DeckTerminalTransport?) -> DeckServerClient? {
        switch transport {
        case .fugueServer(let hostID)?: return connectedClient(hostID: hostID)
        case nil: return nil
        }
    }

    func terminalRoute(block blockID: String) -> DeckServerClient? {
        route(for: terminalTransport(block: blockID))
    }

    func terminalRoute(window windowID: String) -> DeckServerClient? {
        route(for: terminalTransport(window: windowID))
    }

    func terminalRoute(session sessionID: String) -> DeckServerClient? {
        route(for: terminalTransport(session: sessionID))
    }

    /// A linked App-Server thread's tab: as Deck lists it, else on this Mac's server (a tab not
    /// listed yet: Deck is opening it).
    func terminalRoute(link: DeckTerminalLink) -> DeckServerClient? {
        if let listed = terminalTransport(block: link.blockID) ?? terminalTransport(window: link.windowID) {
            return route(for: listed)
        }
        return localServer
    }

    /// Whether `blockID` is a terminal of this Mac (on this Mac's fugue-server): its agent's logs,
    /// files and processes are on this Mac.
    func isThisMacTerminal(_ blockID: String) -> Bool {
        if case .fugueServer(let hostID)? = terminalTransport(block: blockID) {
            return hostID == DeckHostConfig.localMac.id
        }
        return false
    }

    // MARK: Actions

    func writeTerminal(_ server: DeckServerClient, blockID: String, text: String) async throws {
        guard !text.isEmpty else { return }
        try await server.writeBlock(blockID: blockID, text: text)
    }

    func pressTerminalKey(_ server: DeckServerClient, blockID: String, key: String) async throws {
        try await server.sendKey(blockID: blockID, key: key)
    }

    /// The terminal's screen and scrollback as plain text.
    func captureTerminal(_ server: DeckServerClient, blockID: String) async throws -> String {
        try await server.captureBlockPlain(blockID: blockID)
    }

    func renameTerminalWindow(_ server: DeckServerClient, windowID: String, label: String) async throws {
        try await server.renameWindow(windowID: windowID, label: label)
    }

    func closeTerminalWindow(_ server: DeckServerClient, windowID: String) async throws {
        try await server.closeWindow(windowID: windowID)
    }

    func closeTerminalBlock(_ server: DeckServerClient, blockID: String) async throws {
        try await server.closeBlock(blockID: blockID)
    }

    /// Whether `hostID`'s server types a prompt and presses Enter itself once its screen shows it
    /// (`block.submit_prompt`).
    func serverSubmitsPrompts(hostID: String) -> Bool {
        directServerFeatures[hostID]?.contains(DeckServerFeatureName.submitPrompt) == true
    }

    nonisolated static let leftInInputMessage = "这条消息可能没发出去，还留在终端的输入框里，请到终端里确认"

    /// `block.submit_prompt` for terminal `blockID` on `server`, when that server has it; nil for
    /// an older one (`DeckPromptDelivery.typeAndSubmit` pauses before Enter then). A prompt the
    /// server still finds in Claude Code's input box after its Enter is told of, not sent again:
    /// another Enter could answer a dialog that opened meanwhile.
    func serverSubmit(_ server: DeckServerClient, blockID: String) -> (@Sendable (String) async throws -> Void)? {
        guard let host = hostID(of: server), serverSubmitsPrompts(hostID: host) else { return nil }
        return { [weak self] text in
            if try await server.submitPrompt(blockID: blockID, text: text) {
                await self?.showToast(Self.leftInInputMessage, seconds: 8, warning: true)
            }
        }
    }

    /// What Deck types for an input sequence: a single control key goes as that key, a line
    /// ending in Return as its text then Enter, anything else as it is. A `prompt` (a prompt or a
    /// command the agent must submit) has its Enter once the server's screen shows the text, on a
    /// server that does that (`DeckPromptDelivery.typeAndSubmit`); keys (an approval's `y⏎`) and
    /// a prompt for an older server get Enter after a pause (Codex and TRAE read an Enter right
    /// after the text as part of a paste).
    func typeIntoTerminal(_ route: DeckServerClient, blockID: String, sequence: String, prompt: Bool = false) async throws {
        let keys = ["\u{03}": "ctrl+c", "\u{04}": "ctrl+d", "\r": "enter", "\u{1B}": "escape",
                    "\t": "tab", "\u{1B}[A": "up", "\u{1B}[B": "down"]
        if let key = keys[sequence] {
            try await pressTerminalKey(route, blockID: blockID, key: key)
        } else if sequence.hasSuffix("\r") {
            try await DeckPromptDelivery.typeAndSubmit(
                String(sequence.dropLast()),
                serverSubmit: prompt ? serverSubmit(route, blockID: blockID) : nil,
                write: { text in try await route.writeBlock(blockID: blockID, text: text) },
                enter: { try await route.sendKey(blockID: blockID, key: "enter") }
            )
        } else {
            try await writeTerminal(route, blockID: blockID, text: sequence)
        }
    }

    // MARK: This Mac's commands

    /// The command line Deck starts an agent with in a terminal of `hostID`: on this Mac wrapped
    /// so the user's PATH applies and a shell takes over when the agent exits, as a tab the
    /// Terminal app opens does; elsewhere as given.
    func launchCommand(_ command: [String]?, hostID: String) -> [String]? {
        guard hosts.first(where: { $0.id == hostID })?.config.isLocal == true else { return command }
        return Self.wrapLocalLaunchCommand(Self.localAgentCommand(command) { DeckAgentCLIRunner.resolveExecutable($0) })
    }

    /// Cursor's command as this Mac has it: `cursor-agent`, else the `agent` its newer installs
    /// link (`DeckAgentPreset.localCommand`). Every other command as given.
    nonisolated static func localAgentCommand(_ command: [String]?, resolve: (String) -> String?) -> [String]? {
        guard var command, command.first == DeckAgentPreset.cursor.command?.first else { return command }
        command[0] = DeckAgentPreset.cursor.localCommand(resolve: resolve)
        return command
    }

    /// Opens a terminal running an agent on `hostID`'s fugue-server. A server with
    /// `agent_launch.v1` starts it (`agent.launch`: its own command line for its own shell, typed at
    /// the shell's first prompt); an older one runs Deck's command line through its terminal RPCs.
    /// Tabs on this Mac open without pulling the Terminal app over to them.
    ///
    /// A server with `fs.dirs` is asked to refuse a folder that is not there (`require_cwd`; Deck
    /// checked it just before, this closes the gap) and the folder is remembered for the host; an
    /// older server starts in its home then, and Deck says where the terminal opened.
    func openAgentTerminal(
        hostID: String,
        client: DeckServerClient,
        target: DeckAgentLaunchTarget,
        launch: DeckAgentLaunch?,
        command: [String]?,
        cwd: String?,
        label: String?,
        sessionLabel: String? = nil
    ) async throws -> DeckCreatedTab {
        let isThisMac = hosts.first(where: { $0.id == hostID })?.config.isLocal == true
        let folder = cwd?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let requireCwd = !folder.isEmpty && supportsFolderRPCs(hostID: hostID)
        let created = try await openAgentTerminalOnServer(
            hostID: hostID, client: client, target: target, launch: launch, command: command,
            cwd: cwd, label: label, sessionLabel: sessionLabel, requireCwd: requireCwd
        )
        if let used = created.replacedModel {
            replacedModelByThread[Self.threadKey(hostID: hostID, sessionID: created.sessionID, windowID: created.windowID)] = used
        }
        if !isThisMac, !folder.isEmpty {
            if requireCwd {
                rememberUsedFolder(hostID: hostID, path: folder)
            } else {
                Task { [weak self] in await self?.noticeIfStartedElsewhere(hostID: hostID, requested: folder, created: created) }
            }
        }
        return created
    }

    private func openAgentTerminalOnServer(
        hostID: String,
        client: DeckServerClient,
        target: DeckAgentLaunchTarget,
        launch: DeckAgentLaunch?,
        command: [String]?,
        cwd: String?,
        label: String?,
        sessionLabel: String?,
        requireCwd: Bool
    ) async throws -> DeckCreatedTab {
        let isThisMac = hosts.first(where: { $0.id == hostID })?.config.isLocal == true
        if let launch, directServerFeatures[hostID]?.contains(DeckServerFeatureName.agentLaunch) == true {
            let created = try await client.launchAgent(
                launch, target: target, cwd: cwd, label: label, sessionLabel: sessionLabel, focus: !isThisMac,
                requireCwd: requireCwd
            )
            try await confirmCommandStarted(launch, client: client, created: created)
            return created
        }
        // Never the agent's usual command in place of a registered one.
        if let registered = launch?.registered {
            throw DeckCommandFailure(commandID: registered.id, name: registered.name, problem: AgentCommandProblem(kind: .notRegistered))
        }
        let wrapped = launchCommand(command ?? launch?.command, hostID: hostID)
        func object(_ method: String, _ params: [String: Any]) async throws -> [String: Any] {
            let data = try await client.rpcRaw(method: method, params: params)
            return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        }
        var params: [String: Any] = [:]
        if let cwd, !cwd.isEmpty { params["cwd"] = cwd }
        if requireCwd { params["require_cwd"] = true }
        if let wrapped, !wrapped.isEmpty { params["command"] = wrapped }
        switch target {
        case .newSession:
            if let sessionLabel = DeckServerClient.cleanLabel(sessionLabel) { params["label"] = sessionLabel }
            let created = try await object("session.create", params)
            let sessionID = (created["session_id"] as? String) ?? ""
            let first = (created["windows"] as? [[String: Any]])?.first
            let windowID = (first?["window_id"] as? String) ?? ""
            if !windowID.isEmpty, let label = DeckServerClient.cleanLabel(label) {
                _ = try? await client.rpcRaw(method: "window.rename", params: ["window_id": windowID, "label": label])
            }
            let blockID = ((first?["blocks"] as? [[String: Any]])?.first?["block_id"] as? String) ?? ""
            return DeckCreatedTab(blockID: blockID, windowID: windowID, sessionID: sessionID)
        case .newWindow(let sessionID):
            params["session_id"] = sessionID
            if let label = DeckServerClient.cleanLabel(label) { params["label"] = label }
            if isThisMac { params["focus"] = false }
            let created = try await object("window.new", params)
            return DeckCreatedTab(
                blockID: (created["block_id"] as? String) ?? "",
                windowID: (created["window_id"] as? String) ?? "",
                sessionID: (created["session_id"] as? String) ?? sessionID
            )
        case .split(let blockID, let direction):
            params["block_id"] = blockID
            params["direction"] = direction
            // Do not pull the server's clients over to this tab.
            params["focus"] = false
            let created = try await object("block.split", params)
            guard let newBlockID = created["block_id"] as? String, !newBlockID.isEmpty else {
                throw DeckTerminalError.invalidResponse("block.split 未返回新 block")
            }
            return DeckCreatedTab(
                blockID: newBlockID,
                windowID: (created["window_id"] as? String) ?? "",
                sessionID: (created["session_id"] as? String) ?? ""
            )
        }
    }

    /// The directory to start a terminal of `hostID` in: on this Mac an existing one (the home
    /// folder when it is gone), elsewhere the path as given.
    func launchDirectory(_ cwd: String?, hostID: String) -> String? {
        if hosts.first(where: { $0.id == hostID })?.config.isLocal == true {
            return DeckLocalServer.validatedLocalDirectory(cwd)
        }
        let trimmed = cwd?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    // MARK: Show in Terminal

    /// Whether the tab menu's "Show in Terminal" applies: a terminal of this Mac (the Terminal
    /// app shows this Mac's server's terminals).
    public func canFocusInTerminal(blockID: String?) -> Bool {
        guard let blockID else { return false }
        return isThisMacTerminal(blockID)
    }

    /// Brings the terminal to the front in the Fugue Terminal app: this Mac's server broadcasts
    /// `ui.reveal` and a running Terminal app shows it. With no Terminal app running, Deck offers
    /// to open it.
    public func focusInTerminal(blockID: String) async {
        guard !isDemoShowcase else { return }
        guard isThisMacTerminal(blockID), let server = localServer else {
            showToast("该会话不在本机 fugue-server 上")
            return
        }
        guard terminalAppIsRunning() else {
            terminalAppMissingForReveal = blockID
            return
        }
        do {
            try await server.reveal(blockID: blockID)
        } catch {
            showToast(Self.fugueTooOld(error) || "\(error)".contains("method_not_found")
                ? "本机 fugue-server 版本较旧，不支持在 Terminal 中显示"
                : "无法在 Terminal 中显示：\(error.localizedDescription)")
        }
    }

    /// "Open Fugue Terminal" from the notice that no Terminal app runs: opens it, and shows the
    /// terminal once the app is up.
    public func openTerminalAppAndReveal() {
        let blockID = terminalAppMissingForReveal
        terminalAppMissingForReveal = nil
        openTerminalApp()
        guard let blockID else { return }
        Task { [weak self] in
            for _ in 0..<40 {
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard let self else { return }
                if self.terminalAppIsRunning() {
                    // The app attaches to the server's sessions after it launches.
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    try? await self.localServer?.reveal(blockID: blockID)
                    return
                }
            }
        }
    }

    /// Whether a Fugue Terminal app runs on this Mac: the app Deck is embedded in (Deck's bundle
    /// id is the app's plus `.deck`), else the installed one.
    func terminalAppIsRunning() -> Bool {
        if let override = terminalAppRunningOverride { return override() }
        var ids: Set<String> = ["local.fugue.terminal"]
        if let own = Bundle.main.bundleIdentifier, own.hasSuffix(".deck") {
            ids.insert(String(own.dropLast(".deck".count)))
        }
        return NSWorkspace.shared.runningApplications.contains { app in
            app.bundleIdentifier.map(ids.contains) == true && !app.isTerminated
        }
    }

    func openTerminalApp() {
        if let override = openTerminalAppOverride { override(); return }
        DeckLocalServer.openFugueTerminal()
    }
}
