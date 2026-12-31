import AppKit
import CTerminal
import Darwin
import FugueControlProtocol

extension ControlDirection {
    fileprivate var paneDirection: PaneDirection {
        switch self {
        case .left: return .left
        case .right: return .right
        case .up: return .up
        case .down: return .down
        }
    }
}

final class LocalControlRouter {
    /// The program is not reading and its pending input is at the cap, so the write was refused whole.
    static let inputQueueFull = "The terminal's input queue is full; nothing was written"
    private(set) weak var delegate: AppDelegate?
    /// The saved remote hosts `remote_host.*` reports; nil means `RemoteHostManager.shared`.
    var remoteHosts: (any LocalControlRemoteHosts)?
    init(_ delegate: AppDelegate) {
        self.delegate = delegate
        FugueEventBus.shared.modelsProvider = { [weak delegate] in delegate?.allLiveModels ?? [] }
    }
    struct Location {
        let model: WorkspaceModel, tab: WorkspaceTab
        var session: UUID { model.controlID }
        var label: String { model.workspaceName }
    }
    var locations: [Location] {
        delegate?.allLiveModels.flatMap { m in m.tabs.map { Location(model: m, tab: $0) } } ?? []
    }
    func id(_ raw: String, _ kind: String) throws -> UUID {
        let value = raw.hasPrefix(kind + ":") ? String(raw.dropFirst(kind.count + 1)) : raw
        guard let id = UUID(uuidString: value) else { throw LocalControlFailure("Use a full " + kind + " ID") }
        return id
    }
    func candidates(_ request: LocalControlRequest) throws -> [Location] {
        var result = locations
        if let session = request.session {
            let target = try id(session, "session")
            result = result.filter { $0.session == target }
        }
        if let window = request.window {
            let target = try id(window, "window")
            result = result.filter { $0.tab.id == target }
        }
        if let block = request.block {
            let target = try id(block, "block")
            result = result.filter { $0.tab.paneIDs.contains(target) }
        }
        return result
    }
    func target(_ request: LocalControlRequest) throws -> (Location, TerminalPane) {
        let values = try candidates(request)
        if let block = request.block {
            let target = try id(block, "block")
            guard values.count == 1, let location = values.first, let pane = location.model.panes[target],
                !pane.isClosed
            else { throw LocalControlFailure("The terminal is no longer available") }
            return (location, pane)
        }
        if values.count == 1, let location = values.first, let pane = location.model.panes[location.tab.focused],
            !pane.isClosed
        {
            return (location, pane)
        }
        if let window = delegate?.windowContext().key as? WorkspaceWindow,
            let location = values.first(where: { $0.model === window.model && $0.tab.id == window.model.selectedTab }),
            let pane = location.model.panes[location.tab.focused], !pane.isClosed
        {
            return (location, pane)
        }
        let selected = values.filter { $0.tab.id == $0.model.selectedTab }
        if selected.count == 1, let location = selected.first, let pane = location.model.panes[location.tab.focused],
            !pane.isClosed
        {
            return (location, pane)
        }
        if values.isEmpty {
            let hasExplicitTarget = request.window != nil || request.session != nil || request.block != nil
            if hasExplicitTarget {
                throw LocalControlFailure(
                    "No matching live terminal (IDs change after Fugue restarts; omit window_id for the current tab or run 'fugue whoami --json')"
                )
            }
            throw LocalControlFailure("No matching live terminal")
        }
        throw LocalControlFailure("Several terminals match; pass --block, --window or --session")
    }
    func resolveWorkspace(_ request: LocalControlRequest) throws -> WorkspaceModel {
        guard let delegate else { throw LocalControlFailure("Fugue is closing") }
        if request.session != nil || request.window != nil || request.block != nil {
            guard !(try candidates(request)).isEmpty else { throw LocalControlFailure("No matching live target") }
        }
        if let session = request.session {
            let targetID = try id(session, "session")
            guard let owner = delegate.allLiveModels.first(where: { $0.controlID == targetID }) else {
                throw LocalControlFailure("No matching live session")
            }
            return owner
        }
        if let block = request.block {
            return try target(LocalControlRequest(op: "whoami", block: block)).0.model
        }
        if let (location, _) = try? target(request) { return location.model }
        let open = delegate.windows.filter { !$0.model.isClosed }
        if let key = delegate.windowContext().key as? WorkspaceWindow, open.contains(where: { $0 === key }) {
            return key.model
        }
        guard open.count == 1, let owner = open.first else {
            throw LocalControlFailure("Choose a session before selecting a window")
        }
        return owner.model
    }
    func block(_ pane: TerminalPane, location: Location) -> [String: Any] {
        var value: [String: Any] = [
            "block_id": "block:" + pane.id.uuidString, "window_id": "window:" + location.tab.id.uuidString,
            "session_id": "session:" + location.session.uuidString, "title": pane.title, "cwd": pane.cwd,
            "starting": pane.starting, "exited": NSNull()
        ]
        if let code = pane.exited { value["exited"] = code }
        value.merge(hostFields(location.model)) { _, new in new }
        // fugue-server's activity for the block, verbatim (Fugue Agents renders it; `activity.v1`).
        if let activity = pane.serverActivity { value["activity"] = activity.relayJSON }
        if let features = pane.serverClient?.features { value["server_features"] = features.sorted() }
        return value
    }
    /// The remote host (`RemoteHostManager`) whose server runs a session's terminals, so a client
    /// listing this Mac's sessions can tell them apart: `host_id` and `host_name`, absent for a
    /// session on this Mac.
    func hostFields(_ model: WorkspaceModel) -> [String: Any] {
        guard let hostID = model.remoteHostID else { return [:] }
        return ["host_id": hostID.uuidString, "host_name": model.remoteHostName ?? ""]
    }
    func window(_ location: Location) -> [String: Any] {
        var value: [String: Any] = [
            "window_id": "window:" + location.tab.id.uuidString, "session_id": "session:" + location.session.uuidString,
            "label": location.tab.label ?? "", "focused_block_id": "block:" + location.tab.focused.uuidString,
            "layout": layout(location.tab.layout),
            "floating": location.tab.floating.map { group in
                var value = layout(group.layout)
                if group.minimized { value["state"] = "minimized" }
                return value
            }, "zoomed_block_id": NSNull(), "muted": location.model.isTabMuted(location.tab.id),
            // The tab menu offers Copy Web Shell Link (`session.web_shell_link`) while Web Shell is on.
            "web_shell": MainActor.assumeIsolated { location.model.offersWebShellLink },
            "blocks": location.tab.paneIDs.compactMap { location.model.panes[$0] }.filter { !$0.isClosed }.map {
                block($0, location: location)
            }
        ]
        if let zoomed = location.model.zoomed, location.tab.paneIDs.contains(zoomed) {
            value["zoomed_block_id"] = "block:" + zoomed.uuidString
        }
        // The server's rollup over the window's blocks, verbatim (`activity.v1`).
        if let activity = location.model.serverWindowActivity[location.tab.id] {
            value["window_activity"] = activity.relayJSON
        }
        return value
    }
    func layout(_ value: PaneLayout) -> [String: Any] {
        switch value {
        case .terminal(let id): return ["type": "terminal", "block_id": "block:" + id.uuidString]
        case .split(let id, let axis, let ratio, let first, let second):
            return [
                "type": "split", "split_id": id.uuidString, "axis": axis.rawValue, "ratio": ratio,
                "first": layout(first), "second": layout(second)
            ]
        }
    }
    /// The scope of an `events` stream: every event (`all`), one session (a
    /// target or `session`), or server events only.
    func eventScope(_ request: LocalControlRequest) throws -> (FugueEventScope, [String: Any]) {
        precondition(Thread.isMainThread)
        try request.validate()
        guard delegate != nil else { throw LocalControlFailure("Fugue is closing") }
        if request.scope == "all" { return (.all, ["scope": "all"]) }
        if request.scope == "session" || request.session != nil || request.window != nil || request.block != nil {
            let owner = try resolveWorkspace(request)
            return (
                .session(owner.controlID),
                [
                    "scope": "session", "session_id": "session:" + owner.controlID.uuidString,
                    "label": owner.workspaceName
                ]
            )
        }
        return (.server, ["scope": "server"])
    }
    @MainActor
    func handleFeishuAsync(_ request: LocalControlRequest) async throws -> [String: Any] {
        let operation = try request.validatedOperation()
        guard case .feishu(let subcommand, let rawArgs) = operation else {
            throw LocalControlFailure("Not a Feishu control request", code: .badRequest)
        }
        guard let delegate, !delegate.terminationPending else {
            throw LocalControlFailure("Fugue is closing")
        }
        guard let bridge = delegate.feishuBridge else {
            throw LocalControlFailure("Feishu bridge is unavailable", code: .internalError)
        }
        if subcommand.lowercased() == "auth" {
            // fugue-server hosts the user OAuth (`feishu_oauth.v1`).
            guard let client = bridge.serverOAuthClient else {
                throw LocalControlFailure("Not connected to fugue-server, which keeps the Feishu user authorization", code: .internalError)
            }
            return try await FeishuBridgeCoordinator.forwardFeishuCLI(subcommand: "auth", args: rawArgs, blockID: nil, client: client)
        }
        if subcommand.lowercased().hasPrefix("schedule.") {
            // fugue-server runs the scheduled tasks (`feishu_schedules.v1`) and answers these.
            guard let client = bridge.serverScheduleClient else {
                throw LocalControlFailure("Not connected to fugue-server, which runs the scheduled tasks", code: .internalError)
            }
            return try await FeishuBridgeCoordinator.forwardScheduleControl(
                subcommand: subcommand, args: rawArgs.mapValues(\.jsonObjectValue), client: client, bridge: bridge
            )
        }
        if FeishuBridgeCoordinator.serverAnswersFeishuCLI(subcommand), let client = bridge.serverSendClient {
            // fugue-server answers `fugue feishu send|chats|status` (`feishu_send.v1`).
            return try await FeishuBridgeCoordinator.forwardFeishuCLI(
                subcommand: subcommand,
                args: rawArgs,
                blockID: bridge.serverBlockID(forControlBlock: request.block),
                client: client
            )
        }
        let explicitPaneID: UUID?
        if let rawBlock = request.block {
            explicitPaneID = try id(rawBlock, "block")
        } else {
            explicitPaneID = nil
        }
        return try await FeishuProactiveSendService.handle(
            subcommand: subcommand,
            args: rawArgs,
            paneID: explicitPaneID,
            coordinator: bridge
        )
    }

    /// `new` with a Feishu group: checks the group before opening the tab, so a group Fugue cannot
    /// see leaves no tab behind, then routes the new tab's topics there. The topic itself opens
    /// once the agent in the tab starts.
    @MainActor
    func handleRoutedNewAsync(_ request: LocalControlRequest) async throws -> [String: Any] {
        guard let chatID = request.newTabFeishuChatID else { return try handle(request) }
        guard let delegate, !delegate.terminationPending else {
            throw LocalControlFailure("Fugue is closing")
        }
        guard let bridge = delegate.feishuBridge else {
            throw LocalControlFailure("Feishu bridge is unavailable", code: .internalError)
        }
        let chat = try await bridge.validatePaneRouteChat(chatID)
        var value = try handle(request)
        guard let rawBlock = value["block_id"] as? String, let paneID = try? id(rawBlock, "block") else {
            throw LocalControlFailure("Opened a tab but could not identify its terminal to route it", code: .internalError)
        }
        do {
            value["feishu"] = try await bridge.routePane(paneID, to: chat)
        } catch {
            // An unrouted tab would open its topic in the default target instead, so close it.
            if let location = locations.first(where: { $0.tab.paneIDs.contains(paneID) }) {
                location.model.closePane(paneID)
            }
            throw LocalControlFailure(
                "Could not route the new tab to \(chat.chatID), so it was closed: \(error.localizedDescription)",
                code: (error as? LocalControlFailure)?.code ?? .internalError
            )
        }
        return value
    }

    /// `fugue web …` with fugue-server serving Web Shell: the server's link and state
    /// (`webshell.*`), asked now. `qr` is drawn here from the server's link.
    @MainActor
    static func serverWebShellReply(
        subcommand: String,
        paneID: UUID?,
        bridge: FeishuBridgeCoordinator
    ) throws -> [String: Any] {
        let status: ServerWebShellStatusDTO?
        switch subcommand {
        case "on", "off": status = bridge.setServerWebShellEnabledNow(subcommand == "on")
        default: status = bridge.fetchServerWebShellStatus()
        }
        guard let status else {
            throw LocalControlFailure("fugue-server did not answer about Web Shell", code: .internalError)
        }
        func reply(_ status: ServerWebShellStatusDTO) -> [String: Any] {
            let pane = paneID.map { bridge.permanentWebShellPaneParameter(for: $0) }
            var payload: [String: Any] = [
                "enabled": status.enabled,
                "url": FeishuBridgeCoordinator.webShellURL(status.enabled ? status.url : nil, pane: pane) ?? NSNull(),
                "display_url": FeishuBridgeCoordinator.webShellURL(status.enabled ? status.display_url : nil, pane: pane) ?? NSNull(),
                "relay_state": status.relay_state,
                "active_sessions": status.active_sessions,
            ]
            if let via = status.via { payload["via"] = via }
            if let paneID { payload["block_id"] = "block:" + paneID.uuidString }
            return payload
        }
        if ["status", "on", "off"].contains(subcommand) {
            return reply(status)
        }
        guard status.enabled else {
            throw LocalControlFailure("Web Shell is disabled. Enable it in Settings › Integrations › Web Shell or run `fugue web on`.", code: .conflict)
        }
        if subcommand == "rotate" {
            guard bridge.rotatePermanentWebShellURL() != nil, let rotated = bridge.serverWebShellStatus else {
                throw LocalControlFailure("Unable to rotate Web Shell URL", code: .internalError)
            }
            return reply(rotated)
        }
        var payload = reply(status)
        guard let url = payload["url"] as? String else {
            throw LocalControlFailure("Web Shell server is not ready", code: .internalError)
        }
        if subcommand == "qr" {
            payload["qr"] = FeishuQRCodeGenerator.generateTerminalString(from: url) ?? NSNull()
        }
        return payload
    }

    func handle(_ request: LocalControlRequest) throws -> [String: Any] {
        precondition(Thread.isMainThread)
        let operation = try request.validatedOperation()
        guard let delegate, !delegate.terminationPending else { throw LocalControlFailure("Fugue is closing") }

        switch operation {
        case .version:
            let info = DeveloperInstallation(endpoint: nil)
            return ["app_pid": getpid(), "version": info.version, "build": info.build]

        case .call(let method, let args):
            let arguments = args.mapValues(\.jsonObjectValue)
            return ["result": try call(method, arguments)]

        case .events:
            throw LocalControlFailure("Events stream over their own connection")

        case .feishu:
            throw LocalControlFailure("Feishu commands run asynchronously")

        case .askOpen(let rawBlock, let args):
            guard let bridge = delegate.feishuBridge,
                  let rawBlock,
                  let paneID = try? id(rawBlock, "block") else {
                return ["accepted": false]
            }
            let agent = (args["agent"]?.jsonObjectValue as? String) ?? ""
            let hookEventName = (args["hook_event_name"]?.jsonObjectValue as? String) ?? "PreToolUse"
            let callID = args["call_id"]?.jsonObjectValue as? String
            let questionsJSON = (args["questions_json"]?.jsonObjectValue as? String) ?? ""
            guard !agent.isEmpty,
                  let questions = AgentAskAdapter.decodeQuestionsJSON(questionsJSON),
                  !questions.isEmpty else {
                return ["accepted": false]
            }
            MainActor.assumeIsolated {
                bridge.handleIncomingAskOpen(
                    paneID: paneID,
                    agent: agent,
                    hookEventName: hookEventName,
                    callID: callID,
                    questions: questions
                )
            }
            return ["accepted": true]

        case .askClose(let rawBlock, let args):
            guard let bridge = delegate.feishuBridge,
                  let rawBlock,
                  let paneID = try? id(rawBlock, "block") else {
                return ["closed": false]
            }
            let agent = (args["agent"]?.jsonObjectValue as? String) ?? ""
            let callID = args["call_id"]?.jsonObjectValue as? String
            let failed = (args["failed"]?.jsonObjectValue as? Bool) ?? false
            let summary = args["summary"]?.jsonObjectValue as? String
            MainActor.assumeIsolated {
                bridge.handleIncomingAskClose(
                    paneID: paneID,
                    agent: agent,
                    callID: callID,
                    failed: failed,
                    summary: summary
                )
            }
            return ["closed": true]

        case .web(let subcommand):
            guard let bridge = delegate.feishuBridge else {
                throw LocalControlFailure("Web Shell service is unavailable", code: .internalError)
            }
            let explicitPaneID: UUID?
            if let rawBlock = request.block {
                let uuid = try id(rawBlock, "block")
                explicitPaneID = uuid
            } else {
                explicitPaneID = nil
            }
            return try MainActor.assumeIsolated {
                try Self.serverWebShellReply(subcommand: subcommand, paneID: explicitPaneID, bridge: bridge)
            }

        case .actions:
            let items = (delegate.shortcutController?.cliActions() ?? []).map(\.jsonObject)
            return ["actions": items]

        case .doAction(let actionName, let args):
            guard let controller = delegate.shortcutController else {
                throw LocalControlFailure("Actions are unavailable")
            }
            let resolved = try? target(request)
            if let (loc, _) = resolved { try admitted(loc.model) }
            let blockUUID = resolved?.1.id.uuidString ?? (try? request.block.map { try id($0, "block").uuidString })
            return try controller.invokeCLIAction(
                name: actionName,
                arguments: args,
                blockID: blockUUID,
                sessionID: resolved?.0.session.uuidString
            )

        case .list, .inspect:
            let values = try candidates(request)
            let groups = Dictionary(grouping: values, by: { $0.session })
            if case .inspect = operation, values.isEmpty {
                throw LocalControlFailure("No matching live session")
            }
            let keyModel = (delegate.windowContext().key as? WorkspaceWindow)?.model
            let sessions: [[String: Any]] = groups.keys.sorted { $0.uuidString < $1.uuidString }.compactMap { id in
                guard let rows = groups[id], let first = rows.first else { return nil }
                let active =
                    rows.first { $0.model === keyModel && $0.model.selectedTab == $0.tab.id }
                    ?? rows.first { $0.model.selectedTab == $0.tab.id }
                    ?? first
                return ([
                    "session_id": "session:" + id.uuidString,
                    "label": first.label,
                    "active_window_id": "window:" + active.tab.id.uuidString,
                    "windows": rows.map(window)
                ] as [String: Any]).merging(hostFields(first.model)) { _, new in new }
            }
            return ["sessions": sessions]

        case .whoami:
            var result: [String: Any] = [
                "app_pid": getpid(),
                "session_id": NSNull(),
                "window_id": NSNull(),
                "block_id": NSNull()
            ]
            if let (location, pane) = try? target(request) {
                result.merge(block(pane, location: location)) { _, new in new }
                result["window_label"] = location.tab.label ?? ""
            }
            return result

        case .new(let cwd, let command, let label, let shouldFocus):
            let inherited = try? target(request)
            let model = try resolveWorkspace(request)
            try admitted(model)
            if let label, !label.isEmpty {
                let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.unicodeScalars.count <= 128,
                    !trimmed.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 })
                else {
                    throw LocalControlFailure("Window label must be at most 128 printable characters")
                }
            }
            let old = Set(model.panes.keys)
            let inheritRoute = request.newTabFeishuChatID == nil && !request.newTabDisableFeishuRoute
            model.newTab(
                cwd: cwd ?? inherited?.1.currentDirectory(),
                command: command.map { TerminalLaunchCommand(arguments: $0) },
                label: label,
                focus: shouldFocus,
                feishuRouteBehavior: inheritRoute ? .inheritGroupDefault : .none
            )
            let created = Set(model.panes.keys).subtracting(old)
            guard let addedID = created.first,
                let pane = model.panes[addedID],
                let tab = model.tabs.first(where: { $0.paneIDs.contains(addedID) })
            else {
                throw LocalControlFailure(model.error ?? "Could not open a terminal")
            }
            var response = block(pane, location: Location(model: model, tab: tab))
            if inheritRoute, let bridge = model.feishuBridge ?? delegate.feishuBridge {
                let inheritedStatus: [String: Any]? = MainActor.assumeIsolated {
                    bridge.inheritedRouteStatus(ofNewPane: pane.id, in: model)
                }
                if let inheritedStatus {
                    response["feishu"] = inheritedStatus
                }
            }
            return response

        case .focusTab(let tabIndex):
            let model = try resolveWorkspace(request)
            try admitted(model)
            let resolvedIndex = tabIndex == -1 ? model.tabs.count - 1 : tabIndex - 1
            guard model.tabs.indices.contains(resolvedIndex) else {
                throw LocalControlFailure("No tab at index \(tabIndex)")
            }
            let tab = model.tabs[resolvedIndex]
            if model.window == nil {
                delegate.hostWindow(for: model)?.setActiveSession(model)
            }
            if model.selectedTab != tab.id { model.selectTab(tab.id) }
            if let pane = model.panes[tab.focused], !pane.isClosed { model.focus(pane.id) }
            if NSApp.activationPolicy() != .prohibited {
                model.window?.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
            }
            return ["window_id": "window:" + tab.id.uuidString, "block_id": "block:" + tab.focused.uuidString]

        case .move(let source, let targetBlock, let direction, let ratio, let shouldFocus):
            let sourceID = try id(source, "block")
            let targetID = try id(targetBlock, "block")
            guard let sourceLoc = locations.first(where: { $0.tab.paneIDs.contains(sourceID) }),
                let targetLoc = locations.first(where: { $0.tab.paneIDs.contains(targetID) })
            else {
                throw LocalControlFailure("The source or target terminal is no longer available")
            }
            guard sourceLoc.model === targetLoc.model else {
                throw LocalControlFailure("Cannot move a pane across separate workspace windows")
            }
            let model = sourceLoc.model
            try admitted(model)
            let share = ratio.map { Double($0) / 100.0 } ?? 0.5
            do {
                try model.movePaneBeside(
                    source: sourceID, target: targetID, direction: direction.paneDirection, ratio: share,
                    focus: shouldFocus)
            } catch {
                throw LocalControlFailure(error.localizedDescription)
            }
            guard let pane = model.panes[sourceID],
                let updatedTab = model.tabs.first(where: { $0.paneIDs.contains(sourceID) })
            else {
                throw LocalControlFailure("Could not move the terminal")
            }
            return block(pane, location: Location(model: model, tab: updatedTab))

        case .swap(let first, let second):
            let firstID = try id(first, "block")
            let secondID = try id(second, "block")
            guard let firstLoc = locations.first(where: { $0.tab.paneIDs.contains(firstID) }),
                let secondLoc = locations.first(where: { $0.tab.paneIDs.contains(secondID) }),
                firstLoc.model === secondLoc.model
            else {
                throw LocalControlFailure("Both terminals must belong to the same live workspace")
            }
            try admitted(firstLoc.model)
            do {
                try firstLoc.model.swapPanes(firstID, secondID)
            } catch {
                throw LocalControlFailure(error.localizedDescription)
            }
            return ["block_id": "block:" + firstID.uuidString, "target_block_id": "block:" + secondID.uuidString]

        case .blockInspect, .windowRename, .windowClose, .rename, .capture,
            .send, .sendKey, .split, .resize, .focusPane, .zoom, .kill:
            return try handlePaneOperation(operation, request: request, delegate: delegate)
        }
    }

    private func handlePaneOperation(
        _ operation: LocalControlOperation, request: LocalControlRequest, delegate: AppDelegate
    ) throws -> [String: Any] {
        let (location, pane) = try target(request)
        let model = location.model

        switch operation {
        case .blockInspect:
            var detail = block(pane, location: location)
            detail["screen"] = tc_terminal_alternate_screen(pane.engine) ? "alternate" : "primary"
            detail["mouse_tracking"] = tc_terminal_mouse_tracking(pane.engine)
            detail["focused"] = location.tab.focused == pane.id
            detail["zoomed"] = model.zoomed == pane.id
            detail["floating"] = model.floatingGroup(for: pane.id) != nil
            return detail

        case .windowRename(let text):
            try admitted(model)
            let label = try model.setTabLabel(location.tab.id, label: text)
            return [
                "window_id": "window:" + location.tab.id.uuidString,
                "session_id": "session:" + location.session.uuidString, "label": label ?? ""
            ]

        case .windowClose:
            try admitted(model)
            let windowID = "window:" + location.tab.id.uuidString
            let sessionID = "session:" + location.session.uuidString
            model.closeTab(location.tab.id)
            return ["window_id": windowID, "session_id": sessionID]

        case .rename(let text):
            try admitted(model)
            let label = try model.setWorkspaceName(text)
            return ["session_id": "session:" + location.session.uuidString, "label": label]

        case .capture:
            let capture = pane.capture()
            let bytes = capture.utf8
            return [
                "block_id": "block:" + pane.id.uuidString,
                "text": String(decoding: bytes.suffix(1_048_576), as: UTF8.self),
                "truncated": bytes.count > 1_048_576
            ]

        case .send(let text):
            try admitted(model)
            guard pane.acceptsInput else { throw LocalControlFailure("The terminal has exited") }
            // Align with Ghostty's `input text`: encode via libghostty-vt's paste encoder for the
            // terminal's current DEC mode 2004 state, and queue whole or refuse without blocking.
            if !text.isEmpty {
                let encoded = TerminalInputController.encodedPasteBytes(for: text, engine: pane.engine)
                let payload = encoded.isEmpty ? Data(text.utf8) : Data(encoded)
                guard pane.send(payload) else { throw LocalControlFailure(Self.inputQueueFull) }
            }

        case .sendKey(let text):
            try admitted(model)
            guard pane.acceptsInput else { throw LocalControlFailure("The terminal has exited") }
            if let value = try? key(text) {
                var output = [CChar](repeating: 0, count: 128)
                let count = value.1.withCString {
                    tc_terminal_key(pane.engine, value.0, value.2, $0, value.1.utf8.count, &output, output.count)
                }
                guard count > 0, count <= output.count else {
                    throw LocalControlFailure("The terminal could not encode that key")
                }
                guard pane.send(Data(output.prefix(count).map { UInt8(bitPattern: $0) })) else {
                    throw LocalControlFailure(Self.inputQueueFull)
                }
            } else if let binding = TerminalKeyBinding.parse(text), pane.sendKey(binding) {
                // Key syntax, such as ctrl+a, shift+left or [KeyQ].
            } else {
                _ = try key(text)
            }

        case .split(let direction, let command, let cwd, let ratio, let shouldFocus):
            try admitted(model)
            model.selectTab(location.tab.id)
            let paneDirection = direction.paneDirection
            guard model.canSplit(paneDirection.axis, pane: pane.id) else {
                throw LocalControlFailure("The pane is too small for that split")
            }
            let old = Set(model.panes.keys)
            let customRatio = ratio.map { Double($0) / 100.0 }
            _ = model.split(
                paneDirection,
                pane: pane.id,
                command: command.map { TerminalLaunchCommand(arguments: $0) },
                cwd: cwd,
                ratio: customRatio ?? 0.5,
                applyAutobalance: customRatio == nil,
                focus: shouldFocus
            )
            let created = Set(model.panes.keys).subtracting(old)
            guard let addedID = created.first,
                let added = model.panes[addedID],
                let tab = model.tabs.first(where: { $0.paneIDs.contains(addedID) })
            else {
                throw LocalControlFailure(model.error ?? "Could not split the pane")
            }
            return block(added, location: Location(model: model, tab: tab))

        case .resize(let direction, let amount):
            try admitted(model)
            model.selectTab(location.tab.id)
            guard model.resizePane(pane.id, direction: direction.paneDirection, amount: amount) else {
                throw LocalControlFailure("No split divider in that direction")
            }

        case .focusPane:
            try admitted(model)
            if model.window == nil {
                delegate.hostWindow(for: model)?.setActiveSession(model)
            }
            if model.selectedTab != location.tab.id { model.selectTab(location.tab.id) }
            model.focus(pane.id)
            if NSApp.activationPolicy() != .prohibited {
                model.window?.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
            }

        case .zoom(let enabled):
            try admitted(model)
            let zoomedNow: Bool
            do {
                zoomedNow = try model.setZoom(pane: pane.id, enabled: enabled)
            } catch {
                throw LocalControlFailure(error.localizedDescription)
            }
            return ["block_id": "block:" + pane.id.uuidString, "zoomed": zoomedNow]

        case .kill:
            try admitted(model)
            model.selectTab(location.tab.id)
            model.closePane(pane.id)

        default:
            throw LocalControlFailure("Unknown command")
        }
        return ["block_id": "block:" + pane.id.uuidString]
    }

    func admitted(_ model: WorkspaceModel) throws {
        guard !model.isClosed, !model.settingsBlocksInput, model.error == nil, model.window?.attachedSheet == nil,
            NSApp.modalWindow == nil
        else { throw LocalControlFailure("Finish the current dialog before changing this workspace") }
    }
    func key(_ name: String) throws -> (UInt16, String, UInt8) {
        switch name.lowercased() {
        case "enter", "return": return (36, "\r", 0)
        case "tab": return (48, "\t", 0)
        case "escape", "esc": return (53, "\u{1b}", 0)
        case "backspace": return (51, "\u{7f}", 0)
        case "up": return (126, "", 0)
        case "down": return (125, "", 0)
        case "left": return (123, "", 0)
        case "right": return (124, "", 0)
        case "home": return (115, "", 0)
        case "end": return (119, "", 0)
        case "page-up": return (116, "", 0)
        case "page-down": return (121, "", 0)
        case "ctrl+c": return (8, "c", 2)
        case "ctrl+d": return (2, "d", 2)
        case "ctrl+z": return (6, "z", 2)
        case "ctrl+l": return (37, "l", 2)
        default:
            throw LocalControlFailure(
                "Supported keys: enter, tab, escape, backspace, arrows, home, end, page-up, page-down, ctrl+c/d/z/l. Use send for literal bytes."
            )
        }
    }
}
