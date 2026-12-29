import Foundation

/// The exit cache kept by fugue-server (`feishu_exit_cache.v1`).
///
/// A server that streams the topics (`feishu_sync.v1`) keeps each topic's last segment text
/// itself, so this app's `FeishuExitCacheStore` is no longer written. The texts the app still
/// holds for topics it handed over go to the server once (`feishu.exit_cache.import`), keyed by
/// the server block of their pane; panes not on that server are left out.
extension FeishuBridgeCoordinator {
    /// Set once this app's exit cache went to a server.
    static let exitCacheHandedToServerDefaultsKey = "feishuBridgeExitCacheHandedToServer"

    func attachServerExitCacheIfNeeded() {
        guard let client = FugueServerRuntime.shared, client.isConnected,
              client.features?.contains("feishu_exit_cache.v1") == true,
              !defaults.bool(forKey: Self.exitCacheHandedToServerDefaultsKey) else { return }
        defaults.set(true, forKey: Self.exitCacheHandedToServerDefaultsKey)
        topicStore.flushExitCacheSynchronously()
        var entries: [String: String] = [:]
        let files = (try? FileManager.default.contentsOfDirectory(at: topicStore.exitCacheDirectoryURL, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.pathExtension == "txt" {
            guard let paneID = UUID(uuidString: file.deletingPathExtension().lastPathComponent),
                  let blockID = serverBlockID(forStoredPane: paneID, client: client),
                  let text = try? String(contentsOf: file, encoding: .utf8), !text.isEmpty else { continue }
            entries[blockID] = text
        }
        guard !entries.isEmpty else { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            do {
                _ = try client.callRaw(method: "feishu.exit_cache.import", params: ["entries": entries], timeout: 15)
            } catch {
                FeishuBridgeLogger.exitCache.error("Could not hand the exit cache to fugue-server: \(error.localizedDescription, privacy: .public)")
                DispatchQueue.main.async { self?.defaults.removeObject(forKey: Self.exitCacheHandedToServerDefaultsKey) }
            }
        }
    }
}
