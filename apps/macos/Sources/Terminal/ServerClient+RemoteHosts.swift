import Foundation

/// One saved remote host as this Mac's `fugue-server` keeps it (`remote_hosts.v1`). `token` is
/// only sent to clients on the local socket.
struct ServerRemoteHostDTO: Codable, Equatable, Sendable {
    var id: String
    var name: String
    var address: String
    var kind: String
    var cli_name: String? = nil
    var has_token: Bool? = nil
    var token: String? = nil
    var allow_peer_control: Bool? = nil
    var relay_tunnel_id: String? = nil
    var created_at_ms: Int64? = nil
    var updated_at_ms: Int64? = nil

    /// The Terminal's record for this host; nil for an id or kind this build does not know.
    var record: RemoteHostRecord? {
        guard let uuid = UUID(uuidString: id) else { return nil }
        let parsedKind = RemoteHostAddressKind(rawValue: kind)
            ?? (try? ParsedRemoteHostAddress.parse(address).get())?.kind
        guard let parsedKind else { return nil }
        let trimmedToken = token?.trimmingCharacters(in: .whitespacesAndNewlines)
        return RemoteHostRecord(
            id: uuid,
            label: name,
            address: address,
            kind: parsedKind,
            token: (trimmedToken?.isEmpty == false) ? trimmedToken : nil
        )
    }
}

struct ServerRemoteHostListDTO: Codable, Sendable {
    var revision: UInt64? = nil
    var hosts: [ServerRemoteHostDTO]
}

private struct ServerRemoteHostReplyDTO: Codable, Sendable {
    var host: ServerRemoteHostDTO
}

struct ServerRemoteHostImportDTO: Codable, Equatable, Sendable {
    var already_imported: Bool
    var imported: Int
    var merged: Int
}

/// The remote host list RPCs (contract C2: `remote_hosts.list/add/update/remove/import`).
extension FugueServerClient {
    static let remoteHostsFeature = "remote_hosts.v1"
    static let remoteHostsChangedEvent = "remote_hosts.changed"

    /// Whether this server keeps the remote host list (asks `server.info`).
    func supportsRemoteHostRegistry(timeout: TimeInterval = 2.0) -> Bool {
        (try? fetchServerInfo(timeout: timeout))?.features?.contains(Self.remoteHostsFeature) == true
    }

    func remoteHostsList() throws -> ServerRemoteHostListDTO {
        try callDecodable(ServerRemoteHostListDTO.self, method: "remote_hosts.list")
    }

    /// Saves a host. `id` is kept when it is new to the server; an address already saved updates
    /// that host and returns it (with its own id).
    func remoteHostsAdd(_ record: RemoteHostRecord) throws -> ServerRemoteHostDTO {
        var params: [String: Any] = [
            "id": record.id.uuidString,
            "name": record.label,
            "address": record.address,
        ]
        if let token = record.token, !token.isEmpty { params["token"] = token }
        return try callDecodable(ServerRemoteHostReplyDTO.self, method: "remote_hosts.add", params: params).host
    }

    /// Replaces a host's name, address and token (`nil` token clears it).
    func remoteHostsUpdate(_ record: RemoteHostRecord) throws -> ServerRemoteHostDTO {
        let params: [String: Any] = [
            "id": record.id.uuidString,
            "name": record.label,
            "address": record.address,
            "token": record.token ?? "",
        ]
        return try callDecodable(ServerRemoteHostReplyDTO.self, method: "remote_hosts.update", params: params).host
    }

    func remoteHostsRemove(id: UUID) throws {
        _ = try callRaw(method: "remote_hosts.remove", params: ["id": id.uuidString])
    }

    /// The Terminal's own saved hosts, taken once by the server (`source: terminal`). The
    /// server keeps these ids, which open windows refer to.
    func remoteHostsImportTerminalHosts(_ records: [RemoteHostRecord]) throws -> ServerRemoteHostImportDTO {
        let hosts: [[String: Any]] = records.map { record in
            var host: [String: Any] = [
                "id": record.id.uuidString,
                "name": record.label,
                "address": record.address,
                "kind": record.kind.rawValue,
            ]
            if let token = record.token, !token.isEmpty { host["token"] = token }
            return host
        }
        return try callDecodable(
            ServerRemoteHostImportDTO.self,
            method: "remote_hosts.import",
            params: ["source": "terminal", "prefer_ids": true, "hosts": hosts]
        )
    }
}
