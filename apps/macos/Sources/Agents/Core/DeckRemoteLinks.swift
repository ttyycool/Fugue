import Foundation

extension DeckServerFeatureName {
    /// `net.open_url {host_id, url}` (local socket only): a web address of a saved remote host as
    /// this Mac can open it.
    public static let openURL = "net.open_url.v1"
}

extension DeckServerClient {
    private struct OpenURLReply: Decodable { var url: String }

    /// `net.open_url`: an address on the host's loopback or local network becomes one on this
    /// Mac's, which its server answers through the host; any other comes back as it is.
    func openURL(_ url: URL, hostID: String) async throws -> URL {
        let data = try await rpcRaw(method: "net.open_url", params: ["host_id": hostID, "url": url.absoluteString], timeout: 3)
        return URL(string: try JSONDecoder().decode(OpenURLReply.self, from: data).url) ?? url
    }
}

/// Web links of a remote host's conversation. `http://127.0.0.1:5173` in one is the host's own
/// page: this Mac's server opens it through the host. What counts is the server's to say
/// (`net.open_url`); a server too old for it leaves every address as it is.
extension DeckStore {
    /// Hands `open` the address this Mac reaches `url` of the conversation on screen by: at once in a
    /// conversation on this Mac, when the server has answered in a remote host's.
    func withReachableURL(_ url: URL, _ open: @escaping @MainActor (URL) -> Void) {
        guard linksNameRemoteFiles, DeckLinkMenuItem.isWeb(url),
              let server = connectedClient(hostID: DeckHostConfig.localMac.id) else { return open(url) }
        let hostID = selectedHostID
        Task { @MainActor in open((try? await server.openURL(url, hostID: hostID)) ?? url) }
    }

    /// `url` of the conversation on screen in its side panel, also when another one has come on
    /// screen by the time the server answers.
    func showWebLink(_ url: URL) {
        let owner = previewOwnerKey
        withReachableURL(url) { [weak self] reachable in
            guard let self else { return }
            if self.previewOwnerKey == owner {
                self.showPreview(.web(reachable))
            } else {
                var preview = DeckThreadPreview(item: DeckPreviewItem(.web(reachable)))
                preview.unseen = true
                self.previewsByThread[owner] = preview
            }
        }
    }
}
