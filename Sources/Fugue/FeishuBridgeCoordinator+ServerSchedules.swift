import Foundation
import FugueControlProtocol

/// Scheduled tasks run by fugue-server (`feishu_schedules.v1`).
///
/// With such a server the scheduler is the server's: it keeps the tasks and their runs in its
/// persistent directory, fires them whether this app runs or not, posts their Feishu topics and
/// answers `/schedule`. This app then runs no `FeishuScheduleEngine` timer: Settings > Scheduled
/// Tasks and `fugue feishu schedule …` read the server's tasks and change them through
/// `feishu.schedule.*` (`ServerClient+FeishuSchedules.swift`). The app's engine object stays as a
/// read-only mirror of the server's tasks and runs, so the settings' previews and run lists keep
/// working. The first time the app meets such a server it hands over its own tasks, runs and
/// in-flight runs (`feishu.schedule.import`); the server takes them only while it has none.
extension FeishuBridgeCoordinator {
    /// Set once this app's scheduled tasks went to a server (`feishu.schedule.import`).
    static let schedulesHandedToServerDefaultsKey = "feishuBridgeSchedulesHandedToServer"

    /// The connection to the server that runs the scheduled tasks; nil without one (no server,
    /// an older server, or one that has not said what it supports yet).
    var serverScheduleClient: FugueServerClient? {
        guard let client = FugueServerRuntime.shared, client.isConnected, client.supportsFeishuSchedules else {
            return nil
        }
        return client
    }

    var serverRunsSchedules: Bool { serverScheduleClient != nil }

    /// Hands the server this app's tasks once, then shows the server's.
    func attachServerSchedules(client: FugueServerClient) {
        scheduleEngine.stop()
        scheduleKeepAlive.update(bridgeEnabled: false, activeTaskCount: 0)
        let payload: [String: Any]? = defaults.bool(forKey: Self.schedulesHandedToServerDefaultsKey)
            ? nil
            : makeScheduleImportPayload(client: client)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var imported = false
            if let payload {
                do {
                    let reply = try client.feishuScheduleImport(payload)
                    imported = (reply["imported"] as? Bool) == true
                    FeishuBridgeLogger.lifecycle.notice("Scheduled tasks handed to fugue-server: \(imported ? "imported" : "the server keeps its own", privacy: .public)")
                } catch {
                    FeishuBridgeLogger.lifecycle.error("Could not hand the scheduled tasks to fugue-server: \(error.localizedDescription, privacy: .public)")
                    DispatchQueue.main.async { self?.refreshServerSchedules(client: client) }
                    return
                }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                if payload != nil {
                    self.defaults.set(true, forKey: Self.schedulesHandedToServerDefaultsKey)
                    if imported {
                        // The server tracks the runs in flight and the tabs to close from now on.
                        self.scheduleEngine.store.replaceActiveRuns([])
                        self.scheduleEngine.store.replaceSettledTabs([])
                    }
                }
                self.refreshServerSchedules(client: client)
            }
        }
    }

    /// Fetches the server's tasks and runs (off the main thread) and shows them.
    func refreshServerSchedules(client: FugueServerClient) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let state = try? client.feishuScheduleState() else { return }
            DispatchQueue.main.async {
                self?.applyServerScheduleState(state)
            }
        }
    }

    /// The server's `feishu.status` reported this schedule revision: refetch when it moved.
    func noteServerScheduleRevision(_ revision: UInt64?) {
        guard let revision, let client = serverScheduleClient else { return }
        if lastServerScheduleRevision != revision {
            refreshServerSchedules(client: client)
        }
    }

    func applyServerScheduleState(_ state: ServerFeishuScheduleStateDTO) {
        lastServerScheduleRevision = state.revision
        scheduleEngine.store.mirrorServerState(tasks: state.tasks, runs: state.runs)
        scheduledTasks = state.tasks
        scheduleRuns = state.runs
        // The dedicated workspace is a server session: show it as the window this app has for it.
        if let sessionID = state.dedicated_workspace_session_id,
           let workspace = slashHandlers.liveLauncherSessions().first(where: { $0.serverSessionID == sessionID }),
           scheduleDedicatedWorkspaceID != workspace.controlID {
            rememberDedicatedScheduleWorkspaceID(workspace.controlID)
        }
    }

    /// Runs `body` against the server and refreshes the mirror right after (blocking: these are
    /// a user's own actions, as the app's engine calls were).
    func withServerSchedules<T>(_ client: FugueServerClient, _ body: (FugueServerClient) throws -> T) rethrows -> T {
        let result = try body(client)
        if let state = try? client.feishuScheduleState() {
            applyServerScheduleState(state)
        }
        return result
    }

    /// What `feishu.schedule.import` takes: the app's five schedule files as their `Codable` JSON,
    /// its custom work calendars, and where its panes and the dedicated workspace live on the
    /// server (`pane_blocks`: app pane UUID → server block id; panes not on this server are left
    /// out and their in-flight runs dropped by the server).
    func makeScheduleImportPayload(client: FugueServerClient) -> [String: Any] {
        let store = scheduleEngine.store
        var payload: [String: Any] = [:]
        payload["tasks"] = (try? FugueServerClient.scheduleJSONObject(store.tasks)) ?? []
        payload["runs"] = (try? FugueServerClient.scheduleJSONObject(store.runs)) ?? []
        payload["active_runs"] = (try? FugueServerClient.scheduleJSONObject(store.activeRuns)) ?? []
        payload["settled_tabs"] = (try? FugueServerClient.scheduleJSONObject(store.settledTabs)) ?? []
        payload["calendar_state"] = (try? FugueServerClient.scheduleJSONObject(store.calendarState)) ?? [:]
        var paneBlocks: [String: String] = [:]
        let paneIDs = Set(store.activeRuns.compactMap(\.paneID))
            .union(store.settledTabs.map(\.paneID))
            .union(store.runs.compactMap(\.paneID))
        for paneID in paneIDs {
            guard let blockID = serverBlockID(forStoredPane: paneID, client: client) else { continue }
            paneBlocks[paneID.uuidString] = blockID
        }
        payload["pane_blocks"] = paneBlocks
        if let customURL = scheduleEngine.calendarFileURL,
           let data = try? Data(contentsOf: customURL),
           let text = String(data: data, encoding: .utf8) {
            payload["custom_calendars"] = text
        }
        if let workspace = FeishuScheduleWorkspaceResolver.findLiveSession(
            id: scheduleDedicatedWorkspaceID,
            in: slashHandlers.liveLauncherSessions()
        ), workspace.serverClient === client {
            payload["dedicated_workspace_session_id"] = workspace.serverSessionID
        }
        return payload
    }

    /// `fugue feishu schedule.*` answered by the server, with the same JSON the app's local
    /// control gave; a refusal comes back with the server's message.
    static func forwardScheduleControl(
        subcommand: String,
        args: [String: Any],
        client: FugueServerClient,
        bridge: FeishuBridgeCoordinator
    ) async throws -> [String: Any] {
        let result: Result<[String: Any], Error> = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: Result { try client.feishuScheduleCLI(subcommand: subcommand, args: args) })
            }
        }
        bridge.refreshServerSchedules(client: client)
        switch result {
        case .success(let reply):
            return reply
        case .failure(let error):
            let message = error.localizedDescription
            let code: ControlErrorCode = message.hasPrefix("No scheduled task matched") ? .notFound : .badRequest
            throw LocalControlFailure(message, code: code)
        }
    }

    /// Whether fugue-server streams this pane's terminal to Feishu itself.
    func isServerOwnedPane(_ paneID: UUID) -> Bool {
        guard !serverOwnedBlockIDs.isEmpty,
              let (client, blockID) = serverHostedBlock(for: paneID) else { return false }
        return client.isConnected && serverOwnedBlockIDs.contains(blockID)
    }

    /// The scheduler settings the server reads (`feishu.set_config`'s `schedule`).
    static func serverScheduleSettings(_ prefs: FeishuBridgePreferences) -> ServerFeishuScheduleSettingsDTO {
        ServerFeishuScheduleSettingsDTO(
            owner_open_id: prefs.trimmedOwnerOpenID,
            target_id: prefs.trimmedTargetID,
            receive_id_type: prefs.effectiveReceiveIDType.rawValue,
            default_target: prefs.scheduleDefaultTarget.jsonValue,
            default_title_template: prefs.scheduleDefaultTitleTemplate,
            default_time_zone: prefs.scheduleDefaultTimeZone,
            tab_idle_close_hours: prefs.scheduleTabIdleCloseHours,
            max_run_hours: prefs.scheduleMaxRunHours,
            failure_alert_threshold: prefs.scheduleFailureAlertThreshold,
            calendar_auto_update: prefs.scheduleCalendarAutoUpdate,
            use_dedicated_workspace: prefs.scheduleUseDedicatedWorkspace,
            workspace_name: prefs.resolvedScheduleWorkspaceName,
            default_launcher_agent: prefs.defaultLauncherAgent
        )
    }
}

/// `feishu.set_config`'s `schedule` (the server's `ScheduleSettings`).
struct ServerFeishuScheduleSettingsDTO: Codable, Equatable, Sendable {
    var owner_open_id: String
    var target_id: String
    var receive_id_type: String
    var default_target: String
    var default_title_template: String
    var default_time_zone: String?
    var tab_idle_close_hours: Double
    var max_run_hours: Double
    var failure_alert_threshold: Int
    var calendar_auto_update: Bool
    var use_dedicated_workspace: Bool
    var workspace_name: String
    var default_launcher_agent: String?
}
