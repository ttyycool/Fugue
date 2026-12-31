import AppKit

/// Web links of a remote host's terminals. `http://127.0.0.1:5173` printed in one is the host's own
/// page: this Mac's server opens it through the host. What counts is the server's to say
/// (`net.open_url`, local socket only); a server too old for it leaves every address as it is.
enum RemoteHostLinks {
    private struct Reply: Decodable { var url: String }

    /// Opens `url`, clicked in a terminal of the saved host `hostID` (nil: of this Mac).
    static func open(_ url: URL, hostID: UUID?, server: FugueServerClient? = FugueServerRuntime.shared,
                     with opener: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) }) -> Bool {
        guard let hostID, ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let server, server.remoteHostID == nil, server.isConnected else { return opener(url) }
        DispatchQueue.global(qos: .userInitiated).async {
            let reply = try? server.callDecodable(Reply.self, method: "net.open_url",
                                                  params: ["host_id": hostID.uuidString, "url": url.absoluteString], timeout: 3)
            let reachable = reply.flatMap { URL(string: $0.url) } ?? url
            DispatchQueue.main.async { _ = opener(reachable) }
        }
        return true
    }
}
