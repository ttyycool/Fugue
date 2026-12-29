import Foundation

/// A Deck thread's terminal tab after Fugue or fugue-server restarted.
///
/// Deck saves which terminal tab runs each of its App-Server threads (`DeckTerminalLink`: Fugue's
/// socket, session, window and block ids). A restart gives every tab new ids, and a relaunched
/// Fugue a new socket; Fugue's session restore resumes the conversation in a tab with the new ids
/// (`codex resume <id>`). The saved link then named a window that no longer exists, on a socket
/// nobody answers, and was kept forever ("a socket that did not answer leaves its links"): Deck
/// showed the thread as a session of its own under "Deck", and the restored tab again, the same
/// conversation twice (QA 2026-12-08).
///
/// On each listing of Fugue's sockets, a link whose socket is gone, or whose tab is gone after
/// Deck had seen it, is moved to the tab that now runs the same conversation. With no such tab
/// once every Fugue has answered, a link whose socket is gone is dropped with its row.
struct DeckLinkListing: Sendable {
    var socketPath: String
    var appPID: Int32
    var sessions: [DeckSessionSnapshot]
}

extension DeckStore {
    /// The provider and thread id of an App-Server thread key (`appserver::<provider>::<id>`).
    nonisolated static func appServerThread(fromKey key: String) -> (provider: DeckAppServerProvider, threadID: String)? {
        let parts = key.components(separatedBy: "::")
        guard parts.count == 3, parts[0] == "appserver",
              let provider = DeckAppServerProvider(rawValue: parts[1]), !parts[2].isEmpty else { return nil }
        return (provider, parts[2])
    }

    /// The links whose tab has to be looked for again: their socket is not one of the Fugues
    /// running now, or it answered without their tab (neither its block nor its window) and Deck
    /// had seen that tab listed. A tab not listed yet (Deck is opening it) is not looked for.
    nonisolated static func linksToRelink(
        _ links: [String: DeckTerminalLink],
        liveSockets: Set<String>,
        listing: [DeckLinkListing],
        seenLive: Set<String>
    ) -> Set<String> {
        var stale = Set<String>()
        for (key, link) in links {
            guard !liveSockets.contains(link.socketPath) else {
                guard seenLive.contains(key),
                      let answered = listing.first(where: { $0.socketPath == link.socketPath }) else { continue }
                let windows = answered.sessions.flatMap(\.windows)
                let listed = windows.contains { $0.window_id == link.windowID || $0.blocks.contains { $0.block_id == link.blockID } }
                if !listed { stale.insert(key) }
                continue
            }
            stale.insert(key)
        }
        return stale
    }

    /// The App-Server thread (its key) each of this Mac's Codex and TRAE tabs runs, by block id,
    /// for the providers asked. `resolve` reads a tab's thread (`runningAppServerThreadID`);
    /// `hints` are the sessions found from the files the agent holds open.
    nonisolated static func runningAppServerThreads(
        in listing: [DeckLinkListing],
        providers: Set<DeckAppServerProvider>,
        hints: [String: String],
        resolve: (DeckBlockSnapshot, DeckAppServerProvider) -> String?
    ) -> [String: String] {
        var out: [String: String] = [:]
        for entry in listing {
            for session in entry.sessions where session.host_id == nil {
                for window in session.windows {
                    for block in window.blocks {
                        let provider: DeckAppServerProvider
                        switch block.detectedAgentName {
                        case "Codex": provider = .codex
                        case "TRAE": provider = .traex
                        default: continue
                        }
                        guard providers.contains(provider),
                              let threadID = resolve(block, provider) ?? hints[block.block_id] else { continue }
                        out[block.block_id] = DeckAppServerThreadSummary.makeKey(provider: provider, threadID: threadID)
                    }
                }
            }
        }
        return out
    }

    /// The thread a Codex / TRAE tab runs: what its app-server last logged for the TUI (it follows
    /// `/clear` and `/resume`), else the `resume <id>` it was started with.
    nonisolated static func runningAppServerThreadID(
        block: DeckBlockSnapshot,
        provider: DeckAppServerProvider,
        homeDir: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> String? {
        let dataDir = DeckLocalTrackAReader.codexDataDir(agent: provider == .codex ? "codex" : "traex", homeDir: homeDir)
        let marker = provider == .codex ? "codex" : "trae"
        let pids = DeckLocalTrackAReader.codexProcessIDs(block: block).filter { pid in
            let exe = DeckLocalTrackAReader.processArguments(pid: pid).first ?? ""
            return (exe as NSString).lastPathComponent.lowercased().contains(marker)
        }
        for pid in pids {
            if let threadID = DeckLocalTrackAReader.codexServerLogThread(dataDir: dataDir, pid: pid) { return threadID }
        }
        for pid in pids {
            if let threadID = DeckLocalTrackAReader.codexResumeID(DeckLocalTrackAReader.processArguments(pid: pid)) { return threadID }
        }
        return nil
    }

    /// The links after looking for the `stale` ones' tabs: a link moves to the tab of this Mac
    /// that runs its thread now (a tab no other link has), with that Fugue's socket and the tab's
    /// ids. A link whose socket is gone and whose thread no tab runs is dropped once every Fugue
    /// has answered (`listingComplete`); until then it is kept.
    nonisolated static func relinkedTerminalLinks(
        _ links: [String: DeckTerminalLink],
        stale: Set<String>,
        listing: [DeckLinkListing],
        runningThreadByBlock: [String: String],
        listingComplete: Bool
    ) -> (links: [String: DeckTerminalLink], relinked: Set<String>, dropped: Set<String>) {
        var next = links
        var relinked = Set<String>()
        var dropped = Set<String>()
        let liveSockets = Set(listing.map(\.socketPath))
        for key in stale.sorted() {
            guard let link = next[key] else { continue }
            let taken = Set(next.filter { $0.key != key }.map(\.value.windowID))
            var found: DeckTerminalLink?
            search: for entry in listing {
                for session in entry.sessions where session.host_id == nil {
                    for window in session.windows where !taken.contains(window.window_id) {
                        if let block = window.blocks.first(where: { runningThreadByBlock[$0.block_id] == key }) {
                            found = DeckTerminalLink(
                                socketPath: entry.socketPath, appPID: entry.appPID, sessionID: session.session_id,
                                windowID: window.window_id, blockID: block.block_id
                            )
                            break search
                        }
                    }
                }
            }
            if let found {
                if found != link {
                    next[key] = found
                    relinked.insert(key)
                }
            } else if listingComplete, !liveSockets.contains(link.socketPath) {
                next.removeValue(forKey: key)
                dropped.insert(key)
            }
        }
        return (next, relinked, dropped)
    }
}
