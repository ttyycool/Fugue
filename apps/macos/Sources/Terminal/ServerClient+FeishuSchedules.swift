import Foundation

/// fugue-server runs the Feishu scheduled tasks (`feishu_schedules.v1`): it keeps the tasks and
/// their runs, fires them with this app closed, and answers `/schedule` in Feishu. The settings
/// page talks to it directly (`FugueServerSettingsKit`); here are the app's own requests.
let serverFeishuSchedulesFeature = "feishu_schedules.v1"

/// `feishu.schedule.state`: the server's tasks and recent runs in the app's own `Codable` form.
struct ServerFeishuScheduleStateDTO: Decodable, Sendable {
    var revision: UInt64
    var tasks: [FeishuScheduledTask]
    var runs: [FeishuScheduleRunRecord]
    /// Whether the server keeps itself running for active tasks (`keep_alive`).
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

    /// `fugue feishu schedule.*`: the server answers with the same JSON the app's local control did.
    func feishuScheduleCLI(subcommand: String, args: [String: Any]) throws -> [String: Any] {
        let raw = try callRaw(
            method: "feishu.schedule.cli",
            params: ["subcommand": subcommand, "args": args],
            timeout: subcommand.lowercased() == "schedule.run" ? 120 : 30
        )
        return (try JSONSerialization.jsonObject(with: raw) as? [String: Any]) ?? [:]
    }

    /// `feishu.schedule.import`: hands the server this app's scheduled tasks once. The server
    /// takes them only while it has none of its own; `imported` says whether it did.
    func feishuScheduleImport(_ payload: [String: Any]) throws -> [String: Any] {
        let raw = try callRaw(method: "feishu.schedule.import", params: payload, timeout: 30)
        return (try JSONSerialization.jsonObject(with: raw) as? [String: Any]) ?? [:]
    }
}
