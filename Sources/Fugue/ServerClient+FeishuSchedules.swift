import Foundation

/// fugue-server runs the Feishu scheduled tasks (`feishu_schedules.v1`): it keeps the tasks and
/// their runs, fires them with this app closed, and answers `/schedule` in Feishu. With such a
/// server this app shows and edits its tasks through these requests and runs no scheduler of its
/// own; with an older server (or none) the app's `FeishuScheduleEngine` runs them as before.
let serverFeishuSchedulesFeature = "feishu_schedules.v1"

/// `feishu.schedule.state`: the server's tasks and recent runs in the app's own `Codable` form.
struct ServerFeishuScheduleStateDTO: Decodable, Sendable {
    var revision: UInt64
    var tasks: [FeishuScheduledTask]
    var runs: [FeishuScheduleRunRecord]
    /// Whether the server keeps itself running for active tasks (`ScheduleKeepAlive`).
    var keep_alive: Bool?
    /// The server session the dedicated schedule workspace is, if one was made.
    var dedicated_workspace_session_id: String?

    private enum CodingKeys: String, CodingKey {
        case revision, tasks, runs, keep_alive, dedicated_workspace_session_id
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        revision = (try? c.decode(UInt64.self, forKey: .revision)) ?? 0
        // One task or run this build cannot read does not hide the others.
        tasks = (try? c.decode([LossyScheduleElement<FeishuScheduledTask>].self, forKey: .tasks))?.compactMap(\.value) ?? []
        runs = (try? c.decode([LossyScheduleElement<FeishuScheduleRunRecord>].self, forKey: .runs))?.compactMap(\.value) ?? []
        keep_alive = try? c.decodeIfPresent(Bool.self, forKey: .keep_alive)
        dedicated_workspace_session_id = try? c.decodeIfPresent(String.self, forKey: .dedicated_workspace_session_id)
    }
}

private struct LossyScheduleElement<T: Decodable>: Decodable {
    var value: T?
    init(from decoder: Decoder) throws {
        value = try? T(from: decoder)
    }
}

private struct ServerScheduleTaskReplyDTO: Decodable {
    var task: FeishuScheduledTask?
}

private struct ServerScheduleRunReplyDTO: Decodable {
    var run: FeishuScheduleRunRecord?
}

extension FugueServerClient {
    /// Whether this server runs the Feishu scheduled tasks (`feishu_schedules.v1`).
    var supportsFeishuSchedules: Bool { features?.contains(serverFeishuSchedulesFeature) == true }

    static func scheduleDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    static func scheduleJSONObject<T: Encodable>(_ value: T) throws -> Any {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(value)
        return try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    }

    private func scheduleCall<T: Decodable>(_ type: T.Type, method: String, params: [String: Any] = [:], timeout: TimeInterval = 10) throws -> T {
        let raw = try callRaw(method: method, params: params, timeout: timeout)
        return try Self.scheduleDecoder().decode(T.self, from: raw)
    }

    func feishuScheduleState() throws -> ServerFeishuScheduleStateDTO {
        try scheduleCall(ServerFeishuScheduleStateDTO.self, method: "feishu.schedule.state")
    }

    /// `feishu.schedule.add`: the task as the server saved it (validated as the app's engine did;
    /// a refusal is thrown with the server's message).
    func feishuScheduleAdd(
        name: String,
        trigger: FeishuScheduleTrigger,
        calendarID: String?,
        calendarDayType: FeishuCalendarDayType,
        agent: FeishuLauncherAgent,
        model: String?,
        effort: String?,
        workingDirectory: String,
        prompt: String,
        targetChatID: String?,
        target: FeishuScheduleTarget?,
        deliveryMode: FeishuScheduledTask.DeliveryMode,
        titleTemplate: String?,
        precondition: FeishuSchedulePrecondition?,
        silent: Bool,
        missedAlert: Bool,
        tabIdleCloseHours: Double?
    ) throws -> FeishuScheduledTask {
        var params: [String: Any] = [
            "name": name,
            "trigger": try Self.scheduleJSONObject(trigger),
            "calendarDayType": calendarDayType.rawValue,
            "agent": agent.rawValue,
            "workingDirectory": workingDirectory,
            "prompt": prompt,
            "deliveryMode": deliveryMode.rawValue,
            "silent": silent,
            "missedAlert": missedAlert,
        ]
        if let calendarID { params["calendarID"] = calendarID }
        if let model { params["model"] = model }
        if let effort { params["effort"] = effort }
        if let targetChatID { params["targetChatID"] = targetChatID }
        if let target { params["target"] = target.jsonValue }
        if let titleTemplate { params["titleTemplate"] = titleTemplate }
        if let precondition { params["precondition"] = try Self.scheduleJSONObject(precondition) }
        if let tabIdleCloseHours { params["tabIdleCloseHours"] = tabIdleCloseHours }
        guard let task = try scheduleCall(ServerScheduleTaskReplyDTO.self, method: "feishu.schedule.add", params: params).task else {
            throw FugueServerError.invalidResponse
        }
        return task
    }

    func feishuScheduleUpdate(idOrName: String, patch: FeishuScheduledTaskPatch) throws -> FeishuScheduledTask {
        let params: [String: Any] = ["id": idOrName, "patch": try patch.serverJSON()]
        guard let task = try scheduleCall(ServerScheduleTaskReplyDTO.self, method: "feishu.schedule.update", params: params).task else {
            throw FugueServerError.invalidResponse
        }
        return task
    }

    /// Pauses or resumes a task; nil when no task matched.
    func feishuScheduleSetPaused(_ paused: Bool, idOrName: String) throws -> FeishuScheduledTask? {
        try scheduleCall(
            ServerScheduleTaskReplyDTO.self,
            method: paused ? "feishu.schedule.pause" : "feishu.schedule.resume",
            params: ["id": idOrName]
        ).task
    }

    /// Deletes a task; the deleted task, nil when none matched.
    func feishuScheduleDelete(idOrName: String) throws -> FeishuScheduledTask? {
        try scheduleCall(ServerScheduleTaskReplyDTO.self, method: "feishu.schedule.delete", params: ["id": idOrName]).task
    }

    /// Runs a task now on the server and waits for its run record (the launch, not the agent's
    /// work); nil when no task matched.
    func feishuScheduleRunNow(idOrName: String, skipPrecondition: Bool) throws -> FeishuScheduleRunRecord? {
        try scheduleCall(
            ServerScheduleRunReplyDTO.self,
            method: "feishu.schedule.run",
            params: ["id": idOrName, "skip_precondition": skipPrecondition],
            timeout: 120
        ).run
    }

    /// `fugue feishu schedule.*`: the server answers with the same JSON the app's local control did.
    func feishuScheduleCLI(subcommand: String, args: [String: Any]) throws -> [String: Any] {
        let raw = try callRaw(
            method: "feishu.schedule.cli",
            params: ["subcommand": subcommand, "args": args],
            timeout: subcommand.lowercased() == "schedule.run" ? 120 : 30
        )
        return (try JSONSerialization.jsonObject(with: raw) as? [String: Any]) ?? [:]
    }

    /// `feishu.schedule.calendars.refresh`: checks for new holiday calendars now.
    func feishuScheduleRefreshCalendars() throws -> [String: Any] {
        let raw = try callRaw(method: "feishu.schedule.calendars.refresh", timeout: 60)
        return (try JSONSerialization.jsonObject(with: raw) as? [String: Any]) ?? [:]
    }

    /// `feishu.schedule.import`: hands the server this app's scheduled tasks once. The server
    /// takes them only while it has none of its own; `imported` says whether it did.
    func feishuScheduleImport(_ payload: [String: Any]) throws -> [String: Any] {
        let raw = try callRaw(method: "feishu.schedule.import", params: payload, timeout: 30)
        return (try JSONSerialization.jsonObject(with: raw) as? [String: Any]) ?? [:]
    }
}

extension FeishuScheduledTaskPatch {
    /// The patch as `feishu.schedule.update` takes it: the fields' camelCase names, a trigger in
    /// its `Codable` form, `precondition` as `{"set":{script,enabled?}}`, `"clear"` or
    /// `{"setEnabled":bool}`, `tabIdleCloseHours` as `{"set":hours}` or `"clear"`.
    func serverJSON() throws -> [String: Any] {
        var out: [String: Any] = [:]
        if let name { out["name"] = name }
        if let trigger { out["trigger"] = try FugueServerClient.scheduleJSONObject(trigger) }
        if let timeZoneID { out["timeZoneID"] = timeZoneID }
        if let calendarID { out["calendarID"] = calendarID }
        if let calendarDayType { out["calendarDayType"] = calendarDayType.rawValue }
        if let agent { out["agent"] = agent.rawValue }
        if let model { out["model"] = model }
        if let effort { out["effort"] = effort }
        if let workingDirectory { out["workingDirectory"] = workingDirectory }
        if let prompt { out["prompt"] = prompt }
        if let deliveryMode { out["deliveryMode"] = deliveryMode.rawValue }
        if let target { out["target"] = target.jsonValue }
        if let titleTemplate { out["titleTemplate"] = titleTemplate }
        if let precondition {
            switch precondition {
            case .set(let script, let enabled):
                var set: [String: Any] = ["script": script]
                if let enabled { set["enabled"] = enabled }
                out["precondition"] = ["set": set]
            case .clear:
                out["precondition"] = "clear"
            case .setEnabled(let enabled):
                out["precondition"] = ["setEnabled": enabled]
            }
        }
        if let silent { out["silent"] = silent }
        if let missedAlert { out["missedAlert"] = missedAlert }
        if let tabIdleCloseHours {
            switch tabIdleCloseHours {
            case .set(let hours): out["tabIdleCloseHours"] = ["set": hours]
            case .clear: out["tabIdleCloseHours"] = "clear"
            }
        }
        return out
    }
}
