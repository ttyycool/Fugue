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
        if subcommand.lowercased() == "auth", let client = bridge.serverOAuthClient {
            // fugue-server hosts the user OAuth (`feishu_oauth.v1`).
            return try await FeishuBridgeCoordinator.forwardFeishuCLI(subcommand: "auth", args: rawArgs, blockID: nil, client: client)
        }
        if subcommand.lowercased() == "auth" {
            return try await bridge.userOAuthService.handleCLI(args: rawArgs, preferences: bridge.preferences)
        }
        if subcommand.lowercased().hasPrefix("schedule.") {
            let args = rawArgs.mapValues(\.jsonObjectValue)
            return try await Self.dispatchFeishuControl(subcommand: subcommand, args: args, bridge: bridge)()
        }
        if subcommand == "trigger_reply",
           bridge.serverSendClient?.features?.contains("feishu_personal_trigger.v1") != true {
            throw LocalControlFailure("This server does not support personal trigger replies.", code: .permissionDenied)
        }
        if subcommand == "user_send" || (subcommand == "send" && rawArgs["as_user"] != nil) {
            guard let client = bridge.serverSendClient, client.features?.contains("feishu_send_as_user.v1") == true else {
                throw LocalControlFailure("Update Fugue Server to send personal messages.", code: .permissionDenied)
            }
            var args = rawArgs
            if case .string(let origin)? = args["origin_block"], let mapped = bridge.serverBlockID(forControlBlock: origin) {
                args["origin_block"] = .string(mapped)
            }
            let send = subcommand == "user_send" && args["action"] == .string("send") && args["as_user"] == .bool(true)
            if send { args.removeValue(forKey: "action") }
            return try await FeishuBridgeCoordinator.forwardFeishuCLI(
                subcommand: send ? "send" : subcommand, args: args,
                blockID: bridge.serverBlockID(forControlBlock: request.block), client: client)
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

    @MainActor
    static func dispatchFeishuControl(
        subcommand: String,
        args: [String: Any],
        bridge: FeishuBridgeCoordinator
    ) throws -> (@MainActor () async throws -> [String: Any]) {
        if let client = bridge.serverScheduleClient {
            // fugue-server runs the scheduled tasks (`feishu_schedules.v1`) and answers these.
            return { try await FeishuBridgeCoordinator.forwardScheduleControl(subcommand: subcommand, args: args, client: client, bridge: bridge) }
        }
        let engine = bridge.scheduleEngine
        switch subcommand.lowercased() {
        case "schedule.list":
            return {
                let defaultTZ = bridge.preferences.scheduleDefaultTimeZone
                let systemTZ = engine.systemTimeZoneProvider()
                let items: [[String: Any]] = engine.tasks.map { task in
                    var obj = task.jsonObject(defaultTimeZoneID: defaultTZ, systemTimeZone: systemTZ)
                    if let calStatus = engine.calendarStatus(for: task) {
                        obj["calendar_expired"] = calStatus.isExpired
                        if let covEnd = calStatus.coverageEnd {
                            obj["calendar_coverage_end"] = covEnd
                        }
                    }
                    return obj
                }
                return ["tasks": items]
            }
        case "schedule.show":
            guard let id = args["id"] as? String, !id.isEmpty else {
                throw LocalControlFailure("Task ID or name is required", code: .badRequest)
            }
            return {
                guard let task = bridge.findScheduledTask(matching: id) else {
                    throw LocalControlFailure("No scheduled task matched '\(id)'", code: .notFound)
                }
                let prefs = bridge.preferences
                let systemTZ = engine.systemTimeZoneProvider()
                let iso = ISO8601DateFormatter()
                let resolvedTarget = task.target.resolved(defaultTarget: prefs.scheduleDefaultTarget)
                let effectiveTemplate = task.titleTemplate ?? prefs.scheduleDefaultTitleTemplate
                let effectiveIdleHours = task.tabIdleCloseHours ?? prefs.scheduleTabIdleCloseHours
                let effectiveTimeZone = engine.runtimeTimeZoneIdentifier(for: task)
                let timeZoneSource = engine.timeZoneSource(for: task)
                let nextPreview = engine.preview(for: task)
                let nextRunAt = task.state == .active ? (task.nextRunAt ?? nextPreview.nextRunAt) : nil
                let nextRunNumber = engine.nextDispatchedRunNumber(for: task.id)
                let calStatus = engine.calendarStatus(for: task)
                var taskObj = task.jsonObject(
                    defaultTimeZoneID: prefs.scheduleDefaultTimeZone,
                    systemTimeZone: systemTZ
                )
                if let calStatus {
                    taskObj["calendar_expired"] = calStatus.isExpired
                    if let covEnd = calStatus.coverageEnd {
                        taskObj["calendar_coverage_end"] = covEnd
                    }
                }
                var payload: [String: Any] = [
                    "task": taskObj,
                    "resolved_target": resolvedTarget.jsonValue,
                    "effective_title_template": effectiveTemplate,
                    "effective_tab_idle_close_hours": effectiveIdleHours,
                    "effective_time_zone": effectiveTimeZone,
                    "time_zone_source": timeZoneSource
                ]
                if let nextRunAt {
                    payload["next_run_at"] = iso.string(from: nextRunAt)
                    payload["next_title_preview"] = FeishuScheduleTitleTemplate.preview(
                        for: task,
                        nextRunAt: nextRunAt,
                        defaultTemplate: prefs.scheduleDefaultTitleTemplate,
                        defaultTimeZoneID: prefs.scheduleDefaultTimeZone,
                        systemTimeZone: systemTZ,
                        nextRunNumber: nextRunNumber
                    )
                }
                if let calCheck = nextPreview.calendarCheck {
                    payload["calendar_check"] = calCheck.localizedSummary
                }
                if let calStatus {
                    payload["calendar_expired"] = calStatus.isExpired
                    if let covEnd = calStatus.coverageEnd {
                        payload["calendar_coverage_end"] = covEnd
                    }
                    if let reason = calStatus.reason {
                        payload["calendar_reason"] = reason.rawValue
                    }
                }
                return payload
            }
        case "schedule.defaults":
            let target = try parseScheduleTarget(from: args, allowInherit: false)
            let titleTemplate = args["title_template"] as? String
            let timeZoneUpdate: FeishuBridgeCoordinator.ScheduleDefaultTimeZoneUpdate?
            if let rawTZ = args["time_zone"] as? String {
                let trimmed = rawTZ.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.lowercased() == "system" {
                    timeZoneUpdate = .useSystem
                } else {
                    guard let validTZ = FugueScheduleTimeZone.validatedIdentifier(trimmed) else {
                        throw LocalControlFailure(
                            "Invalid time zone '\(rawTZ)'. Use a valid IANA time zone (e.g. Asia/Singapore) or 'system'.",
                            code: .badRequest
                        )
                    }
                    timeZoneUpdate = .set(validTZ)
                }
            } else {
                timeZoneUpdate = nil
            }
            let tabIdleCloseHours = (args["tab_idle_close_hours"] as? NSNumber)?.doubleValue
            let maxRunHours: Double?
            if let rawMax = args["max_run_hours"] {
                guard let num = rawMax as? NSNumber,
                      CFGetTypeID(num) != CFBooleanGetTypeID(),
                      num.doubleValue.isFinite else {
                    throw LocalControlFailure("--max-run-hours expects a positive number", code: .badRequest)
                }
                maxRunHours = num.doubleValue
            } else {
                maxRunHours = nil
            }
            let failureAlertThreshold: Int?
            if let rawThresh = args["failure_alert_threshold"] {
                guard let num = rawThresh as? NSNumber,
                      CFGetTypeID(num) != CFBooleanGetTypeID(),
                      num.doubleValue.isFinite,
                      floor(num.doubleValue) == num.doubleValue else {
                    throw LocalControlFailure("--failure-alert-threshold expects an integer >= 1", code: .badRequest)
                }
                failureAlertThreshold = num.intValue
            } else {
                failureAlertThreshold = nil
            }
            let dedicatedWorkspace: Bool?
            if let rawDedicated = args["dedicated_workspace"] {
                guard let num = rawDedicated as? NSNumber,
                      CFGetTypeID(num) == CFBooleanGetTypeID() else {
                    throw LocalControlFailure("--dedicated-workspace expects on or off", code: .badRequest)
                }
                dedicatedWorkspace = num.boolValue
            } else {
                dedicatedWorkspace = nil
            }
            let workspaceName: String?
            if let rawWorkspaceName = args["workspace_name"] {
                guard let str = rawWorkspaceName as? String else {
                    throw LocalControlFailure("--workspace-name expects a string", code: .badRequest)
                }
                workspaceName = str
            } else {
                workspaceName = nil
            }
            let hasUpdates = target != nil
                || titleTemplate != nil
                || timeZoneUpdate != nil
                || tabIdleCloseHours != nil
                || maxRunHours != nil
                || failureAlertThreshold != nil
                || dedicatedWorkspace != nil
                || workspaceName != nil
            return {
                if hasUpdates {
                    do {
                        try bridge.updateScheduleDefaults(
                            target: target,
                            titleTemplate: titleTemplate,
                            timeZone: timeZoneUpdate,
                            tabIdleCloseHours: tabIdleCloseHours,
                            maxRunHours: maxRunHours,
                            failureAlertThreshold: failureAlertThreshold,
                            useDedicatedWorkspace: dedicatedWorkspace,
                            workspaceName: workspaceName
                        )
                    } catch {
                        throw Self.mapScheduleControlError(error)
                    }
                }
                let prefs = bridge.preferences
                let effectiveTZ = prefs.scheduleDefaultTimeZone ?? engine.systemTimeZoneProvider().identifier
                let dedicatedStatus = bridge.scheduleDedicatedWorkspaceStatus()
                return [
                    "defaults": [
                        "target": prefs.scheduleDefaultTarget.jsonValue,
                        "title_template": prefs.scheduleDefaultTitleTemplate,
                        "time_zone": prefs.scheduleDefaultTimeZone ?? NSNull(),
                        "effective_time_zone": effectiveTZ,
                        "tab_idle_close_hours": prefs.scheduleTabIdleCloseHours,
                        "max_run_hours": prefs.scheduleMaxRunHours,
                        "failure_alert_threshold": prefs.scheduleFailureAlertThreshold,
                        "dedicated_workspace": prefs.scheduleUseDedicatedWorkspace,
                        "workspace_name": prefs.resolvedScheduleWorkspaceName,
                        "dedicated_workspace_id": dedicatedStatus.sessionID ?? NSNull(),
                        "dedicated_workspace_open": dedicatedStatus.isOpen
                    ] as [String: Any]
                ]
            }
        case "schedule.calendars":
            let checkDate: Date
            if let rawDate = args["date"] as? String,
               FeishuWorkCalendarDefinition.isValidISODate(rawDate),
               let parsed = FeishuScheduleTrigger.parseOnceDate("\(rawDate)T09:00:00+08:00") {
                checkDate = parsed
            } else {
                checkDate = engine.now()
            }
            let refresh = (args["refresh"] as? Bool) == true
            return {
                let autoUpdateStatus: FeishuWorkCalendarAutoUpdateStatus
                if refresh {
                    autoUpdateStatus = await bridge.refreshWorkCalendars()
                } else {
                    autoUpdateStatus = bridge.workCalendarAutoUpdateStatus()
                }
                let items: [[String: Any]] = FeishuWorkCalendarRegistry.listCalendars(
                    localFileURL: engine.calendarFileURL,
                    autoFileURL: engine.autoCalendarFileURL
                ).map { cal in
                    var dict: [String: Any] = [
                        "id": cal.id,
                        "kind": cal.kind.rawValue,
                        "source": cal.kind.cliSourceLabel,
                        "label": cal.displayLabel
                    ]
                    if let tz = cal.timeZone { dict["time_zone"] = tz }
                    if let cov = cal.coverage {
                        dict["coverage_start"] = cov.start
                        dict["coverage_end"] = cov.end
                    }
                    if let err = cal.error {
                        dict["error"] = err
                    } else if let check = FeishuWorkCalendarRegistry.checkForTask(
                        calendarID: cal.id,
                        dayType: .workday,
                        isOnceTrigger: false,
                        at: checkDate,
                        localFileURL: engine.calendarFileURL,
                        autoFileURL: engine.autoCalendarFileURL
                    ) {
                        dict["status"] = check.status.rawValue
                        dict["reason"] = check.reason.rawValue
                        if let d = check.date { dict["date"] = d }
                    }
                    return dict
                }
                var response: [String: Any] = [
                    "calendars": items,
                    "auto_update": autoUpdateStatus.jsonObject()
                ]
                if refresh {
                    response["refreshed"] = true
                }
                return response
            }
        case "schedule.runs":
            let taskID = args["id"] as? String
            let limit = (args["limit"] as? NSNumber)?.intValue ?? 20
            return {
                ["runs": engine.recentRuns(taskID: taskID, limit: limit).map { $0.jsonObject() }]
            }
        case "schedule.add":
            let explicitTimeZone: String?
            if let rawTZ = args["time_zone"] as? String {
                guard let validTZ = FugueScheduleTimeZone.validatedIdentifier(rawTZ) else {
                    throw LocalControlFailure(
                        "Invalid time zone '\(rawTZ)'. Use a valid IANA time zone (e.g. Asia/Singapore).",
                        code: .badRequest
                    )
                }
                explicitTimeZone = validTZ
            } else {
                explicitTimeZone = nil
            }
            guard var trigger = try parseScheduleTrigger(from: args, required: true) else {
                throw LocalControlFailure("Specify one of --cron, --at, or --every", code: .badRequest)
            }
            if let explicitTimeZone {
                guard case .cron(let expr, _) = trigger else {
                    throw LocalControlFailure("--tz only applies to cron schedules", code: .badRequest)
                }
                trigger = .cron(expression: expr, timeZoneID: explicitTimeZone)
            }
            let prompt = (args["prompt"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !prompt.isEmpty else {
                throw LocalControlFailure("--prompt is required", code: .badRequest)
            }
            let name = args["name"] as? String ?? ""
            let calendarID = args["calendar"] as? String
            let dayTypeRaw = (args["day_type"] as? String ?? "workday").lowercased()
            guard let dayType = FeishuCalendarDayType(rawValue: dayTypeRaw) else {
                throw LocalControlFailure("--day must be workday or restday", code: .badRequest)
            }
            let agent: FeishuLauncherAgent
            if let agentRaw = args["agent"] as? String {
                guard let resolved = FeishuBridgeSlashHandlers.resolveLauncherAgent(agentRaw) else {
                    throw LocalControlFailure("Unknown agent: '\(agentRaw)'", code: .badRequest)
                }
                agent = resolved
            } else {
                agent = FeishuLauncherAgent(rawValue: bridge.preferences.defaultLauncherAgent) ?? .claude
            }
            try Self.refuseScheduleAgentCommand(args)
            let model = args["model"] as? String
            let effort = args["effort"] as? String
            let cwd = (args["cwd"] as? String) ?? "~"
            let chat = args["chat"] as? String
            let target = try parseScheduleTarget(from: args, allowInherit: true)
            if target != nil && chat != nil {
                throw LocalControlFailure("--target and --chat are mutually exclusive", code: .badRequest)
            }
            let deliveryMode = try parseScheduleDeliveryMode(from: args) ?? .launchAgent
            let titleTemplate = args["title_template"] as? String
            let precondition: FeishuSchedulePrecondition?
            if let script = args["precondition_script"] as? String {
                let preEnabled = (args["precondition_enabled"] as? Bool) ?? true
                precondition = FeishuSchedulePrecondition(script: script, enabled: preEnabled)
            } else {
                precondition = nil
            }
            let silent = (args["silent"] as? Bool) ?? false
            let missedAlert = (args["missed_alert"] as? Bool) ?? true
            let tabIdleCloseHours = (args["tab_idle_close_hours"] as? NSNumber)?.doubleValue
            return {
                do {
                    let task = try bridge.addScheduledTask(
                        name: name,
                        trigger: trigger,
                        calendarID: calendarID,
                        calendarDayType: dayType,
                        agent: agent,
                        model: model,
                        effort: effort,
                        workingDirectory: cwd,
                        prompt: prompt,
                        targetChatID: chat,
                        target: target,
                        deliveryMode: deliveryMode,
                        titleTemplate: titleTemplate,
                        precondition: precondition,
                        silent: silent,
                        missedAlert: missedAlert,
                        tabIdleCloseHours: tabIdleCloseHours
                    )
                    return [
                        "task": task.jsonObject(
                            defaultTimeZoneID: bridge.preferences.scheduleDefaultTimeZone,
                            systemTimeZone: engine.systemTimeZoneProvider()
                        )
                    ]
                } catch {
                    throw Self.mapScheduleControlError(error)
                }
            }
        case "schedule.update":
            guard let id = args["id"] as? String, !id.isEmpty else {
                throw LocalControlFailure("Task ID or name is required", code: .badRequest)
            }
            var patch = FeishuScheduledTaskPatch()
            patch.name = args["name"] as? String
            patch.trigger = try parseScheduleTrigger(from: args, required: false)
            if let rawTZ = args["time_zone"] as? String {
                guard let validTZ = FugueScheduleTimeZone.validatedIdentifier(rawTZ) else {
                    throw LocalControlFailure(
                        "Invalid time zone '\(rawTZ)'. Use a valid IANA time zone (e.g. Asia/Singapore).",
                        code: .badRequest
                    )
                }
                patch.timeZoneID = validTZ
            }
            patch.calendarID = args["calendar"] as? String
            if let dayTypeRaw = args["day_type"] as? String {
                guard let dayType = FeishuCalendarDayType(rawValue: dayTypeRaw.lowercased()) else {
                    throw LocalControlFailure("--day must be workday or restday", code: .badRequest)
                }
                patch.calendarDayType = dayType
            }
            if let agentRaw = args["agent"] as? String {
                guard let resolved = FeishuBridgeSlashHandlers.resolveLauncherAgent(agentRaw) else {
                    throw LocalControlFailure("Unknown agent: '\(agentRaw)'", code: .badRequest)
                }
                patch.agent = resolved
            }
            try Self.refuseScheduleAgentCommand(args)
            patch.model = args["model"] as? String
            patch.effort = args["effort"] as? String
            patch.workingDirectory = args["cwd"] as? String
            patch.prompt = args["prompt"] as? String
            patch.deliveryMode = try parseScheduleDeliveryMode(from: args)
            patch.target = try parseScheduleTarget(from: args, allowInherit: true)
            patch.titleTemplate = args["title_template"] as? String
            let clearPrecondition = (args["clear_precondition"] as? Bool) == true
            let preScript = args["precondition_script"] as? String
            let preEnabled = args["precondition_enabled"] as? Bool
            if clearPrecondition {
                guard preScript == nil && preEnabled == nil else {
                    throw LocalControlFailure("--no-precondition cannot be combined with other precondition options", code: .badRequest)
                }
                patch.precondition = .clear
            } else if let preScript {
                patch.precondition = .set(script: preScript, enabled: preEnabled)
            } else if let preEnabled {
                patch.precondition = .setEnabled(preEnabled)
            }
            patch.silent = args["silent"] as? Bool
            patch.missedAlert = args["missed_alert"] as? Bool
            if (args["clear_tab_idle_close_hours"] as? Bool) == true {
                patch.tabIdleCloseHours = .clear
            } else if let hoursNum = args["tab_idle_close_hours"] as? NSNumber {
                patch.tabIdleCloseHours = .set(hoursNum.doubleValue)
            }
            return {
                do {
                    let updated = try bridge.updateScheduledTask(idOrName: id, patch: patch)
                    return [
                        "task": updated.jsonObject(
                            defaultTimeZoneID: bridge.preferences.scheduleDefaultTimeZone,
                            systemTimeZone: engine.systemTimeZoneProvider()
                        )
                    ]
                } catch {
                    throw Self.mapScheduleControlError(error)
                }
            }
        case "schedule.pause", "schedule.resume":
            guard let id = args["id"] as? String, !id.isEmpty else {
                throw LocalControlFailure("Task ID or name is required", code: .badRequest)
            }
            let pause = subcommand.lowercased() == "schedule.pause"
            return {
                guard let task = bridge.setScheduledTaskPaused(pause, idOrName: id) else {
                    throw LocalControlFailure("No scheduled task matched '\(id)'", code: .notFound)
                }
                return [
                    "task": task.jsonObject(
                        defaultTimeZoneID: bridge.preferences.scheduleDefaultTimeZone,
                        systemTimeZone: engine.systemTimeZoneProvider()
                    )
                ]
            }
        case "schedule.delete":
            guard let id = args["id"] as? String, !id.isEmpty else {
                throw LocalControlFailure("Task ID or name is required", code: .badRequest)
            }
            return {
                guard let task = bridge.deleteScheduledTask(idOrName: id) else {
                    throw LocalControlFailure("No scheduled task matched '\(id)'", code: .notFound)
                }
                return [
                    "task": task.jsonObject(
                        defaultTimeZoneID: bridge.preferences.scheduleDefaultTimeZone,
                        systemTimeZone: engine.systemTimeZoneProvider()
                    )
                ]
            }
        case "schedule.run":
            guard let id = args["id"] as? String, !id.isEmpty else {
                throw LocalControlFailure("Task ID or name is required", code: .badRequest)
            }
            let skipPrecondition = (args["skip_precondition"] as? Bool) == true
            return {
                guard let run = await bridge.runScheduledTaskNow(idOrName: id, skipPrecondition: skipPrecondition) else {
                    throw LocalControlFailure("No scheduled task matched '\(id)'", code: .notFound)
                }
                return ["run": run.jsonObject()]
            }
        default:
            throw LocalControlFailure("Unknown Feishu subcommand: " + subcommand, code: .badRequest)
        }
    }

    private static func parseScheduleTrigger(
        from args: [String: Any],
        required: Bool
    ) throws -> FeishuScheduleTrigger? {
        let hasCron = args["cron"] != nil
        let hasAt = args["at"] != nil
        let hasEvery = args["every"] != nil
        let count = (hasCron ? 1 : 0) + (hasAt ? 1 : 0) + (hasEvery ? 1 : 0)
        if count > 1 {
            throw LocalControlFailure("Specify at most one of --cron, --at, or --every", code: .badRequest)
        }
        if let cron = args["cron"] as? String {
            guard !cron.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw LocalControlFailure("--cron expression cannot be empty", code: .badRequest)
            }
            return .cron(expression: cron, timeZoneID: nil)
        }
        if let atRaw = args["at"] as? String {
            guard let parsed = FeishuScheduleTrigger.parseOnceDate(atRaw) else {
                throw LocalControlFailure("Invalid --at date; use ISO-8601 such as 2026-11-30T09:00", code: .badRequest)
            }
            return .once(at: parsed)
        }
        if let every = (args["every"] as? NSNumber)?.intValue {
            return .interval(minutes: every)
        }
        if required {
            throw LocalControlFailure("Specify one of --cron, --at, or --every", code: .badRequest)
        }
        return nil
    }

    private static func parseScheduleDeliveryMode(from args: [String: Any]) throws -> FeishuScheduledTask.DeliveryMode? {
        let hasMode = args["mode"] != nil
        let hasNotify = (args["notify"] as? Bool) == true
        if hasMode && hasNotify {
            throw LocalControlFailure("--mode and --notify are mutually exclusive", code: .badRequest)
        }
        if let rawMode = args["mode"] as? String {
            switch rawMode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "launch", "launchagent": return .launchAgent
            case "notify", "notifyonly": return .notifyOnly
            default:
                throw LocalControlFailure("--mode must be launch or notify", code: .badRequest)
            }
        }
        if hasNotify {
            return .notifyOnly
        }
        return nil
    }

    private static func parseScheduleTarget(
        from args: [String: Any],
        allowInherit: Bool
    ) throws -> FeishuScheduleTarget? {
        guard let raw = args["target"] as? String else { return nil }
        guard let parsed = FeishuScheduleTarget.parse(raw, allowInherit: allowInherit) else {
            throw LocalControlFailure(
                allowInherit ? "--target must be dm, inherit, or oc_xxx" : "--target must be dm or oc_xxx",
                code: .badRequest
            )
        }
        return parsed
    }

    /// A task's own agent command is fugue-server's: this app's scheduler would start the agent
    /// under its usual name.
    private static func refuseScheduleAgentCommand(_ args: [String: Any]) throws {
        if let command = args["agent_command"] as? String, !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw LocalControlFailure("--agent-command needs fugue-server to run the scheduled tasks", code: .badRequest)
        }
    }

    private static func mapScheduleControlError(_ error: Error) -> LocalControlFailure {
        if let failure = error as? LocalControlFailure {
            return failure
        }
        if let scheduleError = error as? FeishuScheduleEngine.LocalScheduleError {
            switch scheduleError {
            case .taskNotFound:
                return LocalControlFailure(scheduleError.localizedDescription, code: .notFound)
            case .taskInFlight:
                return LocalControlFailure(scheduleError.localizedDescription, code: .conflict)
            default:
                return LocalControlFailure(scheduleError.localizedDescription, code: .badRequest)
            }
        }
        return LocalControlFailure(error.localizedDescription, code: .badRequest)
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
                if bridge.isServerMode {
                    return try Self.serverWebShellReply(subcommand: subcommand, paneID: explicitPaneID, bridge: bridge)
                }
                if subcommand == "on" || subcommand == "off" {
                    bridge.setWebShellEnabled(subcommand == "on")
                }
                let relayStateLabel = bridge.webShellRelayStateLabel

                if subcommand == "status" || subcommand == "on" || subcommand == "off" {
                    let enabled = bridge.preferences.webShellEnabled
                    let url = enabled ? bridge.permanentWebShellURL(for: explicitPaneID) : nil
                    let displayURL = enabled ? bridge.permanentWebShellDisplayURL(for: explicitPaneID) : nil
                    return [
                        "enabled": enabled,
                        "url": url ?? NSNull(),
                        "display_url": displayURL ?? NSNull(),
                        "relay_enabled": bridge.preferences.webTerminalRelayEnabled,
                        "relay_state": relayStateLabel,
                        "active_sessions": bridge.webShellActiveSessionCount,
                    ]
                }

                guard bridge.preferences.webShellEnabled else {
                    throw LocalControlFailure("Web Shell is disabled. Enable it in Settings › Integrations › Web Shell.", code: .conflict)
                }

                if subcommand == "rotate" {
                    guard let rotated = bridge.rotatePermanentWebShellURL() else {
                        throw LocalControlFailure("Unable to rotate Web Shell URL", code: .internalError)
                    }
                    let finalURL = explicitPaneID.flatMap { bridge.permanentWebShellURL(for: $0) } ?? rotated
                    return [
                        "enabled": true,
                        "url": finalURL,
                        "display_url": bridge.permanentWebShellDisplayURL(for: explicitPaneID) ?? NSNull(),
                        "relay_state": relayStateLabel,
                        "active_sessions": bridge.webShellActiveSessionCount,
                    ]
                }

                guard let url = bridge.permanentWebShellURL(for: explicitPaneID) else {
                    throw LocalControlFailure("Web Shell server is not ready", code: .internalError)
                }
                var payload: [String: Any] = [
                    "enabled": true,
                    "url": url,
                    "display_url": bridge.permanentWebShellDisplayURL(for: explicitPaneID) ?? NSNull(),
                    "relay_state": relayStateLabel,
                    "active_sessions": bridge.webShellActiveSessionCount,
                ]
                if let explicitPaneID {
                    payload["block_id"] = "block:" + explicitPaneID.uuidString
                }
                if subcommand == "qr" {
                    payload["qr"] = FeishuQRCodeGenerator.generateTerminalString(from: url) ?? NSNull()
                }
                return payload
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
