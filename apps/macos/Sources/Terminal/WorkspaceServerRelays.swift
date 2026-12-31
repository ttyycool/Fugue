import Foundation

/// fugue-server keeps relays between agent panes for every client (`relay.v1`): `relay.note`
/// takes one, `relay.list` gives them, newest first, and event `relay.noted` tells each kept
/// relay, a Web Shell page's or a client's.
let serverRelayFeature = "relay.v1"

/// A relay as fugue-server keeps it (its `AgentRelayRecord`): panes are the server's block ids.
struct ServerRelayRecordDTO: Codable, Equatable {
    var id: String
    var timestamp: String?
    var sourceBlockId: String
    var targetBlockId: String
    var sourceAgentLabel: String
    var targetHarness: String
    var role: String
    var disposition: String
    var customInstruction: String?
    var packetPath: String?
}

extension FugueServerClient {
    /// Whether the server keeps clients' relays; asks it when its features are not known yet.
    /// Waits on the server: call it off the main thread.
    func keepsRelays() -> Bool {
        (features ?? refreshFeatures())?.contains(serverRelayFeature) == true
    }

    /// `relay.note`, off the caller's thread. Nothing is sent to a server without `relay.v1`, and
    /// a failure changes nothing here: the relay is already in this app's history.
    func noteRelay(_ params: [String: Any]) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self, self.keepsRelays() else { return }
            do {
                _ = try self.callRaw(method: "relay.note", params: params)
            } catch {
                NSLog("[Fugue] the server did not take the relay: %@", error.localizedDescription)
            }
        }
    }

    /// `relay.list` for one session, newest first. Waits on the server.
    func listRelays(sessionID: String) throws -> [ServerRelayRecordDTO] {
        struct Reply: Decodable { var relays: [ServerRelayRecordDTO] }
        let raw = try callRaw(method: "relay.list", params: ["session_id": sessionID])
        return try JSONDecoder().decode(Reply.self, from: raw).relays
    }
}

extension WorkspaceModel {
    /// How many relays a window keeps (as the server does).
    static let agentRelayHistoryLimit = 20

    /// Keeps a relay started here, newest first, and tells the server when both panes are its
    /// own, so the Web Shell's Return Findings, Focus Relay Partner and partner rows know it.
    func recordAgentRelay(_ record: AgentRelayRecord) {
        insertAgentRelay(record)
        noteAgentRelayOnServer(record)
    }

    private func insertAgentRelay(_ record: AgentRelayRecord) {
        agentRelayHistory.removeAll { $0.id == record.id }
        agentRelayHistory.insert(record, at: 0)
        if agentRelayHistory.count > Self.agentRelayHistoryLimit {
            agentRelayHistory.removeLast(agentRelayHistory.count - Self.agentRelayHistoryLimit)
        }
    }

    private func noteAgentRelayOnServer(_ record: AgentRelayRecord) {
        guard let source = panes[record.sourcePaneID], let target = panes[record.targetPaneID],
              let client = source.serverClient, client === target.serverClient,
              let sourceBlock = source.serverBlockID, let targetBlock = target.serverBlockID else { return }
        client.noteRelay(Self.serverRelayParams(record, sourceBlock: sourceBlock, targetBlock: targetBlock))
    }

    /// `relay.note`'s parameters for `record`.
    static func serverRelayParams(_ record: AgentRelayRecord, sourceBlock: String, targetBlock: String) -> [String: Any] {
        var params: [String: Any] = [
            "id": record.id.uuidString,
            "timestamp": serverRelayTimestamp(record.timestamp),
            "sourceBlockId": sourceBlock,
            "targetBlockId": targetBlock,
            "sourceAgentLabel": record.sourceAgentLabel,
            "targetHarness": record.targetHarness.rawValue,
            "role": record.role.rawValue,
            "disposition": record.disposition.rawValue,
            "customInstruction": record.customInstruction,
        ]
        if let path = record.packetPath { params["packetPath"] = path }
        return params
    }

    static func serverRelayTimestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    /// A server time (RFC 3339; the server writes nanoseconds, which the formatter does not read).
    static func parseServerRelayTimestamp(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: raw) { return date }
        // Fraction cut to milliseconds, or dropped.
        guard let dot = raw.firstIndex(of: "."),
              let zone = raw[dot...].firstIndex(where: { $0 == "Z" || $0 == "+" || $0 == "-" }) else {
            formatter.formatOptions = [.withInternetDateTime]
            return formatter.date(from: raw)
        }
        let digits = raw[raw.index(after: dot)..<zone].prefix(3)
        if let date = formatter.date(from: String(raw[..<dot]) + "." + digits + raw[zone...]) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: String(raw[..<dot]) + raw[zone...])
    }

    /// This window's record of a server relay: nil unless both panes are live here.
    func agentRelayRecord(fromServer dto: ServerRelayRecordDTO) -> AgentRelayRecord? {
        guard let id = UUID(uuidString: dto.id),
              let source = livePane(forServerBlock: dto.sourceBlockId),
              let target = livePane(forServerBlock: dto.targetBlockId),
              let harness = AgentRelayHarness(rawValue: dto.targetHarness),
              let role = AgentRelayRolePreset(rawValue: dto.role),
              let disposition = AgentRelayDisposition(rawValue: dto.disposition) else { return nil }
        return AgentRelayRecord(id: id, timestamp: Self.parseServerRelayTimestamp(dto.timestamp) ?? Date(),
                                sourcePaneID: source, targetPaneID: target, sourceAgentLabel: dto.sourceAgentLabel,
                                targetHarness: harness, role: role, disposition: disposition,
                                customInstruction: dto.customInstruction ?? "", packetPath: dto.packetPath)
    }

    private func livePane(forServerBlock block: String) -> UUID? {
        if let pane = panes.values.first(where: { $0.serverBlockID == block && !$0.isClosed }) { return pane.id }
        guard let id = Self.serverUUID(block, prefix: "block"), let pane = panes[id], !pane.isClosed,
              pane.serverBlockID != nil else { return nil }
        return id
    }

    /// fugue-server's `relay.noted` (its `payload`): a relay a Web Shell page (or another client)
    /// started joins this window's history, so Return Findings works here too. One this app
    /// started comes back with its own id and is already here.
    func receiveServerRelayNoted(payload: Data) {
        guard let dto = try? JSONDecoder().decode(ServerRelayRecordDTO.self, from: payload),
              let record = agentRelayRecord(fromServer: dto),
              !agentRelayHistory.contains(where: { $0.id == record.id }) else { return }
        insertAgentRelay(record)
    }

    /// Takes the relays the server kept for this session before this window followed it (a page's
    /// relays while the app was closed), off the main thread. Servers without `relay.v1` give none.
    func loadServerRelays(client: FugueServerClient) {
        let sessionID = serverSessionID
        DispatchQueue.global(qos: .utility).async { [weak self, weak client] in
            guard let client, client.keepsRelays(), let relays = try? client.listRelays(sessionID: sessionID) else { return }
            DispatchQueue.main.async {
                guard let self, !self.isClosed, self.serverClient === client else { return }
                self.mergeServerRelays(relays)
            }
        }
    }

    /// Adds the server's relays this window does not have, then keeps the newest 20.
    func mergeServerRelays(_ relays: [ServerRelayRecordDTO]) {
        let known = Set(agentRelayHistory.map(\.id))
        let added = relays.compactMap { agentRelayRecord(fromServer: $0) }.filter { !known.contains($0.id) }
        guard !added.isEmpty else { return }
        agentRelayHistory = Array((agentRelayHistory + added).sorted { $0.timestamp > $1.timestamp }
            .prefix(Self.agentRelayHistoryLimit))
    }
}
