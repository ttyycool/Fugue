import Foundation

/// Codex and TRAE on this Mac's server's app-server (`codex_app_server.v1`). Every Codex/TRAE
/// Fugue starts is its CLI in a terminal tab, attached to the app-server the server hosts; Deck
/// shows that tab's conversation (the server's `block.transcript` comes from the app-server's
/// events) and acts on its thread through the server: a prompt is `app_server.prompt`, an
/// approval answer `app_server.respond`, Stop `app_server.interrupt`, so nothing is typed into the
/// CLI. Deck's own app-server (`DeckAppServerClient`) runs only for a server without the feature.
extension DeckStore {
    /// This Mac's server hosts the app-server, as far as Deck knows yet.
    var thisMacHostsAppServer: Bool {
        directServerFeatures[DeckHostConfig.localMac.id]?.contains(DeckServerFeatureName.codexAppServer) == true
    }

    /// Whether Deck starts its own app-server for `provider` (the CLI is installed and this Mac's
    /// server does not host one).
    func deckRunsOwnAppServer(_ provider: DeckAppServerProvider) -> Bool {
        appServerRuntime(for: provider)?.isAvailable == true && !thisMacHostsAppServer
    }

    /// Waits a little for this Mac's server's features when Deck has not read them yet (Deck
    /// connects to its app-servers and to the server at the same time at launch).
    func thisMacHostsAppServerAfterFeatures(timeout: TimeInterval = 6) async -> Bool {
        let localID = DeckHostConfig.localMac.id
        let deadline = Date().addingTimeInterval(timeout)
        while directServerFeatures[localID] == nil, Date() < deadline {
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        return thisMacHostsAppServer
    }

    /// The hosted app-server provider for `block`, if it runs Codex or TRAE.
    func hostedAppServerProvider(for block: DeckBlockSnapshot) -> DeckAppServerProvider? {
        switch (block.agent ?? block.program_name).lowercased() {
        case "codex": return .codex
        case "traex", "traecli": return .traex
        default: return nil
        }
    }

    /// Refreshes which providers this Mac's `fugue-server` hosts and which blocks are attached.
    func refreshHostedAppServerStatus(client: DeckServerClient? = nil) async {
        guard !isDemoShowcase, thisMacHostsAppServer, let target = client ?? localServer else { return }
        guard let status = try? await target.appServerStatus() else { return }
        if hostedAppServerProviderEnabled != status.providers {
            hostedAppServerProviderEnabled = status.providers
        }
        var next = hostedAppServerAttachedByBlockID
        for blockID in status.attachedBlockIDs {
            next[blockID] = true
        }
        for (blockID, wasAttached) in hostedAppServerAttachedByBlockID
        where wasAttached && !status.attachedBlockIDs.contains(blockID) {
            next[blockID] = false
        }
        if hostedAppServerAttachedByBlockID != next {
            hostedAppServerAttachedByBlockID = next
        }
    }

    /// The block's Codex/TRAE, when this Mac's server may host its thread.
    func hostedAppServerBlock(_ block: DeckBlockSnapshot?) -> DeckBlockSnapshot? {
        guard let block, thisMacHostsAppServer, isThisMacTerminal(block.block_id),
              let provider = hostedAppServerProvider(for: block) else { return nil }
        if let attached = hostedAppServerAttachedByBlockID[block.block_id] {
            return attached ? block : nil
        }
        if hostedAppServerProviderEnabled[provider] == false {
            return nil
        }
        return block
    }

    /// Sends a prompt to the block's thread on the server's app-server, with the speed picked for
    /// the conversation when it starts a turn (`hostedTurnServiceTier`). False when the block's
    /// CLI does not run there (the caller types it as before).
    func sendHostedAppServerPrompt(block: DeckBlockSnapshot?, text: String, imageFiles: [String] = []) async -> Bool {
        guard let block = hostedAppServerBlock(block), let client = localServer else { return false }
        let named = appServerImagePaths(for: text)
        defer { releaseAppServerImages(named) }
        let images = named + imageFiles
        let speed = hostedTurnServiceTier(block: block)
        do {
            try await client.appServerPrompt(blockID: block.block_id, text: text, images: images, speed: speed)
            if speed != nil { refreshHostedServiceTier(block: block, force: true) }
            return true
        } catch {
            NSLog("[FugueDeck] app_server.prompt for %@ failed, typing instead: %@", block.block_id, error.localizedDescription)
            return false
        }
    }

    /// An approval choice of the server's transcript (`app_server:<decision>`): answered on the
    /// app-server. True when `sequence` was one (whatever the outcome).
    func respondHostedAppServerIfChoice(_ sequence: String) -> Bool {
        guard let decision = DeckServerClient.appServerDecision(fromSequence: sequence) else { return false }
        guard let block = selectedBlock, let client = localServer else {
            showToast("未连接到本机 fugue-server")
            return true
        }
        let blockID = block.block_id
        Task { [weak self] in
            do {
                try await client.appServerRespond(blockID: blockID, decision: decision)
                await self?.refreshActiveBlockDetails(silent: true, background: true)
            } catch {
                self?.showToast("授权失败：\(error.localizedDescription)")
            }
        }
        return true
    }
}
