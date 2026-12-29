import Foundation
import XCTest
@testable import FugueDeck

/// A Deck thread (Codex on Deck's App-Server) shown through a terminal tab of Fugue's, and the
/// tab going away (live QA 2026-12-07: after the user's session was killed, Deck kept the Codex
/// thread of an agent switch as a session "Deck / qa-claude" with no terminal behind it).
@MainActor
final class DeckLinkedThreadEndTests: XCTestCase {
    private let thread = DeckAppServerThreadSummary(
        provider: .codex, threadID: "0199aaaa-bbbb-cccc-dddd-eeeeffff0001", name: "qa-claude", preview: "",
        cwd: "/tmp", model: "gpt-6.2-sol", updatedAt: Date().timeIntervalSince1970, statusType: "idle"
    )

    private func seeded() throws -> (MockLocalControlServer, DeckStore) {
        let server = try MockLocalControlServer()
        server.seedSession(
            id: "session:user", label: "Fugue",
            windows: [.init(id: "window:user", label: "restore-agent-sessions", blockID: "block:user", programName: "claude", title: "Claude Code", cwd: "/tmp", statusState: "idle")]
        )
        server.seedSession(
            id: "session:qa", label: "qa-main",
            windows: [.init(id: "window:qa-claude", label: "qa-claude", blockID: "block:codex-tui", programName: "codex", title: "Codex", cwd: "/tmp", statusState: "idle")]
        )
        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        store.appServerRuntimes = [DeckAppServerRuntime(provider: .codex, executablePath: "/usr/bin/true", isAvailable: true, isConnected: true, threads: [thread])]
        return (server, store)
    }

    private func link(_ store: DeckStore, server: MockLocalControlServer, block: String = "block:codex-tui") {
        store.linkedTerminalByAppServerKey[thread.id] = DeckTerminalLink(
            socketPath: deckThisMacServerLinkSocket, appPID: 0, sessionID: "session:qa", windowID: "window:qa-claude", blockID: block
        )
        store.deckOwnedAppServerKeys.insert(thread.id)
    }

    private func rows(_ store: DeckStore) -> [String] {
        DeckSidebarView.listedRows(store: store, hostID: DeckHostConfig.localMac.id).map(\.key)
    }

    /// The tab's session is killed: the thread's row goes with it, and the selection moves to a
    /// tab that is there.
    func testAThreadWhoseTerminalTabIsGoneLeavesTheList() async throws {
        let (server, store) = try seeded()
        defer { server.stop(); store.shutdownAllTransports() }
        let localID = DeckHostConfig.localMac.id
        await store.connectHost(id: localID)
        link(store, server: server)
        await store.refreshHostState(id: localID)
        store.selectAppServerThread(provider: .codex, threadID: thread.threadID)
        XCTAssertTrue(rows(store).contains(thread.id), "\(rows(store))")

        server.replaceSessions(server.snapshotSessions().filter { $0.id != "session:qa" })
        await store.refreshHostState(id: localID)

        XCTAssertFalse(rows(store).contains(thread.id), "no session without a terminal: \(rows(store))")
        XCTAssertTrue(store.linkedAppServerThreadsForDeckSession.isEmpty)
        XCTAssertNil(store.linkedTerminalByAppServerKey[thread.id])
        XCTAssertNil(store.selectedAppServerThreadKey)
        XCTAssertEqual(store.activeThreadKey, DeckStore.threadKey(hostID: localID, sessionID: "session:user", windowID: "window:user"))
    }

    /// An agent switch replaces the program in the tab: a new block in the same tab. The thread
    /// keeps its tab (before, a refresh in between dropped the link for good).
    func testAThreadWhoseTabRunsANewBlockKeepsItsTab() async throws {
        let (server, store) = try seeded()
        defer { server.stop(); store.shutdownAllTransports() }
        let localID = DeckHostConfig.localMac.id
        await store.connectHost(id: localID)
        link(store, server: server, block: "block:claude-before-switch")
        await store.refreshHostState(id: localID)

        XCTAssertEqual(store.linkedTerminalByAppServerKey[thread.id]?.blockID, "block:codex-tui")
        XCTAssertTrue(rows(store).contains(thread.id))
    }

    /// A tab this Mac's server has not listed yet (Deck just opened it) is not an ended one: the
    /// thread stays.
    func testAThreadWhoseTabIsNotListedYetStays() async throws {
        let (server, store) = try seeded()
        defer { server.stop(); store.shutdownAllTransports() }
        let localID = DeckHostConfig.localMac.id
        await store.connectHost(id: localID)
        store.linkedTerminalByAppServerKey[thread.id] = DeckTerminalLink(
            socketPath: deckThisMacServerLinkSocket, appPID: 0, sessionID: "session:qa", windowID: "window:opening", blockID: "block:opening"
        )
        store.deckOwnedAppServerKeys.insert(thread.id)
        await store.refreshHostState(id: localID)

        XCTAssertTrue(store.deckOwnedAppServerKeys.contains(thread.id))
        XCTAssertEqual(store.linkedAppServerThreadsForDeckSession.map(\.id), [thread.id])
    }

    // MARK: - Links saved before a restart

    /// Fugue (or fugue-server) restarted: every tab has new ids, Fugue a new socket. The link Deck
    /// saved names a window on a socket nobody answers any more.
    private func staleLink() -> DeckTerminalLink {
        DeckTerminalLink(
            socketPath: "/tmp/fugue-gone-\(UUID().uuidString.prefix(8))/38816.sock", appPID: 38816,
            sessionID: "session:C00E1CFE-before-restart", windowID: "window:FCE8C4C0-before-restart", blockID: "block:DC4A2B4B-before-restart"
        )
    }

    /// Deck as it starts with links saved in a previous run: owned, and counted as seen.
    private func restarted(_ store: DeckStore, links: [String: DeckTerminalLink]) {
        store.linkedTerminalByAppServerKey = links
        store.deckOwnedAppServerKeys = Set(links.keys)
        store.linkedTabsSeenLive = Set(links.keys)
    }

    /// After the restart Fugue's session restore resumes the conversation in tab "hi" of 周报 under
    /// new ids. Before, Deck listed the thread as a session of its own under "Deck" and the tab
    /// "hi" again: the same conversation twice. Now the link moves to that tab: one row, where the
    /// tab is, and the new ids are what is saved.
    func testALinkSavedBeforeARestartFollowsTheTabNowRunningItsThread() async throws {
        let server = try MockLocalControlServer()
        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        defer { server.stop(); store.shutdownAllTransports() }
        server.seedSession(id: "session:user", label: "Fugue", windows: [
            .init(id: "window:user", label: "restore-agent-sessions", blockID: "block:user", programName: "claude", title: "Claude Code", cwd: "/tmp", statusState: "idle"),
        ])
        server.seedSession(id: "session:week", label: "周报", windows: [
            .init(id: "window:hi", label: "hi", blockID: "block:hi", programName: "codex", title: "在Win会话中执行prompt", cwd: "/tmp", statusState: "idle"),
        ])
        store.appServerRuntimes = [DeckAppServerRuntime(provider: .codex, executablePath: "/usr/bin/true", isAvailable: true, isConnected: true, threads: [thread])]
        let threadID = thread.threadID
        store.terminalThreadResolver = { block, provider in
            block.block_id == "block:hi" && provider == .codex ? threadID : nil
        }
        restarted(store, links: [thread.id: staleLink()])
        let localID = DeckHostConfig.localMac.id
        await store.connectHost(id: localID)
        await store.refreshHostState(id: localID)

        // Linked to the tab on this Mac's server (no Terminal app socket).
        XCTAssertEqual(store.linkedTerminalByAppServerKey[thread.id], DeckTerminalLink(
            socketPath: deckThisMacServerLinkSocket, appPID: 0, sessionID: "session:week", windowID: "window:hi", blockID: "block:hi"
        ))
        XCTAssertTrue(store.unassignedLinkedAppServerThreads.isEmpty, "no session of its own under Deck")
        XCTAssertEqual(store.linkedAppServerThreads(forSessionID: "session:week", isDeckSession: false).map(\.id), [thread.id])
        let listed = rows(store)
        XCTAssertEqual(listed.filter { $0 == thread.id }.count, 1, "\(listed)")
        XCTAssertFalse(listed.contains(DeckStore.threadKey(hostID: localID, sessionID: "session:week", windowID: "window:hi")),
                       "the tab is the thread's row, not a second one: \(listed)")
        XCTAssertTrue(store.deckOwnedAppServerKeys.contains(thread.id))

        // It stays there on the next listing.
        await store.refreshHostState(id: localID)
        XCTAssertEqual(store.linkedTerminalByAppServerKey[thread.id]?.windowID, "window:hi")
    }

    /// The same, read the way Deck reads a real tab: the tab's Codex was started by session restore
    /// as `codex resume --yolo <id>` (here a process of this test named `codex`, which the mock
    /// Fugue reports as every tab's process).
    func testTheTabIsFoundFromTheResumeCommandLine() async throws {
        let server = try MockLocalControlServer()
        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        let fakeCodex = Process()
        fakeCodex.executableURL = URL(fileURLWithPath: "/bin/bash")
        fakeCodex.arguments = ["-c", "exec -a codex /bin/sh -c 'sleep 30; true' resume --yolo \(thread.threadID)"]
        try fakeCodex.run()
        defer { fakeCodex.terminate(); server.stop(); store.shutdownAllTransports() }
        server.seedSession(id: "session:week", label: "周报", windows: [
            .init(id: "window:zsh", label: "shell", blockID: "block:zsh", programName: "zsh", title: "zsh", cwd: "/tmp", statusState: nil),
            .init(id: "window:hi", label: "hi", blockID: "block:hi", programName: "codex", title: "在Win会话中执行prompt", cwd: "/tmp", statusState: "idle"),
        ])
        store.appServerRuntimes = [DeckAppServerRuntime(provider: .codex, executablePath: "/usr/bin/true", isAvailable: true, isConnected: true, threads: [thread])]
        let home = NSTemporaryDirectory() + "deck-home-\(UUID().uuidString)"
        store.terminalThreadResolver = { DeckStore.runningAppServerThreadID(block: $0, provider: $1, homeDir: home) }
        // `exec` has replaced bash by the time the arguments are read.
        for _ in 0..<50 where DeckLocalTrackAReader.processArguments(pid: fakeCodex.processIdentifier).first != "codex" {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        restarted(store, links: [thread.id: staleLink()])
        let localID = DeckHostConfig.localMac.id
        await store.connectHost(id: localID)
        await store.refreshHostState(id: localID)

        XCTAssertEqual(store.linkedTerminalByAppServerKey[thread.id]?.windowID, "window:hi")
        XCTAssertEqual(store.linkedTerminalByAppServerKey[thread.id]?.socketPath, deckThisMacServerLinkSocket)
    }

    /// No tab runs the thread after the restart (its tab was not restored): once every Fugue has
    /// answered, the link and the thread's row go, instead of an orphan session under "Deck". A
    /// thread Deck runs on its App-Server with no terminal at all stays.
    func testALinkSavedBeforeARestartWithNoTabRunningItsThreadIsDropped() async throws {
        let server = try MockLocalControlServer()
        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        defer { server.stop(); store.shutdownAllTransports() }
        server.seedSession(id: "session:user", label: "Fugue", windows: [
            .init(id: "window:user", label: "restore-agent-sessions", blockID: "block:user", programName: "claude", title: "Claude Code", cwd: "/tmp", statusState: "idle"),
            .init(id: "window:other-codex", label: "other", blockID: "block:other-codex", programName: "codex", title: "Codex", cwd: "/tmp", statusState: "idle"),
        ])
        let deckOnly = DeckAppServerThreadSummary(
            provider: .codex, threadID: "0199aaaa-bbbb-cccc-dddd-eeeeffff0002", name: "deck-only", preview: "",
            cwd: "/tmp", model: nil, updatedAt: Date().timeIntervalSince1970, statusType: "idle"
        )
        store.appServerRuntimes = [DeckAppServerRuntime(provider: .codex, executablePath: "/usr/bin/true", isAvailable: true, isConnected: true, threads: [thread, deckOnly])]
        store.terminalThreadResolver = { block, _ in block.block_id == "block:other-codex" ? "0199ffff-0000-0000-0000-000000000009" : nil }
        restarted(store, links: [thread.id: staleLink()])
        store.deckOwnedAppServerKeys.insert(deckOnly.id)
        // Deck reopens on the thread selected when it last ran.
        store.selectAppServerThread(provider: .codex, threadID: thread.threadID)
        let localID = DeckHostConfig.localMac.id
        await store.connectHost(id: localID)
        await store.refreshHostState(id: localID)

        XCTAssertNil(store.linkedTerminalByAppServerKey[thread.id])
        XCTAssertFalse(store.deckOwnedAppServerKeys.contains(thread.id))
        XCTAssertFalse(rows(store).contains(thread.id), "\(rows(store))")
        XCTAssertNotEqual(store.selectedAppServerThreadKey, thread.id)
        // The Deck-only thread is untouched.
        XCTAssertTrue(store.deckOwnedAppServerKeys.contains(deckOnly.id))
        XCTAssertEqual(store.linkedAppServerThreadsForDeckSession.map(\.id), [deckOnly.id])
        XCTAssertTrue(rows(store).contains(deckOnly.id))
    }

    /// A link saved while the Terminal app listed this Mac's tabs names the app's socket; the tab
    /// keeps its ids on this Mac's server, so the link names the server from then on.
    func testALinkToTheTerminalAppsSocketMovesToThisMacsServer() async throws {
        let (server, store) = try seeded()
        defer { server.stop(); store.shutdownAllTransports() }
        let localID = DeckHostConfig.localMac.id
        restarted(store, links: [thread.id: DeckTerminalLink(
            socketPath: "/tmp/fugue-501/38816.sock", appPID: 38816, sessionID: "session:qa", windowID: "window:qa-claude", blockID: "block:codex-tui"
        )])
        await store.connectHost(id: localID)
        await store.refreshHostState(id: localID)
        XCTAssertEqual(store.linkedTerminalByAppServerKey[thread.id], DeckTerminalLink(
            socketPath: deckThisMacServerLinkSocket, appPID: 0, sessionID: "session:qa", windowID: "window:qa-claude", blockID: "block:codex-tui"
        ))
        XCTAssertTrue(rows(store).contains(thread.id))
    }

    /// The rules on their own: which links are looked for, and when one is dropped.
    func testWhichSavedLinksAreLookedForAndWhenOneIsDropped() {
        let session = DeckSessionSnapshot(session_id: "s-new", label: "", cwd: "/tmp", active_window_id: nil, revision: 0, windows: [
            DeckWindowSnapshot(window_id: "w-new", session_id: "s-new", label: "hi", focused_block_id: "b-new", blocks: [
                DeckBlockSnapshot(block_id: "b-new", window_id: "w-new", session_id: "s-new", title: "", label: nil, program_name: "codex", cwd: "/tmp",
                                  cols: 80, rows: 24, pid: 0, foreground_group: 0, starting: false, exited: nil, output_seq: 0, statuses: [:])
            ])
        ])
        let listing = [DeckLinkListing(socketPath: "/live", appPID: 7, sessions: [session])]
        let gone = DeckTerminalLink(socketPath: "/gone", appPID: 1, sessionID: "s", windowID: "w", blockID: "b")
        let opening = DeckTerminalLink(socketPath: "/live", appPID: 7, sessionID: "s", windowID: "w-opening", blockID: "b-opening")
        let closed = DeckTerminalLink(socketPath: "/live", appPID: 7, sessionID: "s", windowID: "w-closed", blockID: "b-closed")
        let listed = DeckTerminalLink(socketPath: "/live", appPID: 7, sessionID: "s-new", windowID: "w-new", blockID: "b-old")
        let links = ["gone": gone, "opening": opening, "closed": closed, "listed": listed]
        XCTAssertEqual(
            DeckStore.linksToRelink(links, liveSockets: ["/live"], listing: listing, seenLive: ["gone", "closed", "listed"]),
            ["gone", "closed"], "a tab being opened, or still listed, is not looked for"
        )

        let key = DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: "t1")
        XCTAssertEqual(DeckStore.appServerThread(fromKey: key)?.threadID, "t1")
        XCTAssertNil(DeckStore.appServerThread(fromKey: "local-mac::s::w"))
        var result = DeckStore.relinkedTerminalLinks([key: gone], stale: [key], listing: listing, runningThreadByBlock: ["b-new": key], listingComplete: false)
        XCTAssertEqual(result.links[key], DeckTerminalLink(socketPath: "/live", appPID: 7, sessionID: "s-new", windowID: "w-new", blockID: "b-new"))
        XCTAssertEqual(result.relinked, [key])
        // Nothing runs it: kept while a Fugue has not answered, dropped once all have.
        result = DeckStore.relinkedTerminalLinks([key: gone], stale: [key], listing: listing, runningThreadByBlock: [:], listingComplete: false)
        XCTAssertEqual(result.links[key], gone)
        result = DeckStore.relinkedTerminalLinks([key: gone], stale: [key], listing: listing, runningThreadByBlock: [:], listingComplete: true)
        XCTAssertNil(result.links[key])
        XCTAssertEqual(result.dropped, [key])
        // A tab another link already has is not taken.
        result = DeckStore.relinkedTerminalLinks([key: gone, "other": listed], stale: [key], listing: listing, runningThreadByBlock: ["b-new": key], listingComplete: false)
        XCTAssertEqual(result.links[key], gone)
    }

    func testLinksArePrunedByTab() {
        let link = DeckTerminalLink(socketPath: "/s", appPID: 1, sessionID: "s", windowID: "w", blockID: "b-old")
        let window = DeckWindowSnapshot(window_id: "w", session_id: "s", label: "", focused_block_id: "b-new", blocks: [
            DeckBlockSnapshot(block_id: "b-new", window_id: "w", session_id: "s", title: "", label: nil, program_name: "codex", cwd: "/tmp",
                              cols: 80, rows: 24, pid: 0, foreground_group: 0, starting: false, exited: nil, output_seq: 0, statuses: [:])
        ])
        var result = DeckStore.prunedTerminalLinks(["k": link], blocksBySocket: ["/s": ["b-new"]], windowsBySocket: ["/s": ["w": window]])
        XCTAssertEqual(result.links["k"]?.blockID, "b-new")
        XCTAssertTrue(result.ended.isEmpty)
        result = DeckStore.prunedTerminalLinks(["k": link], blocksBySocket: ["/s": []], windowsBySocket: ["/s": [:]])
        XCTAssertNil(result.links["k"])
        XCTAssertEqual(result.ended, ["k"])
        result = DeckStore.prunedTerminalLinks(["k": link], blocksBySocket: [:], windowsBySocket: [:])
        XCTAssertEqual(result.links["k"], link, "a socket that did not answer leaves its links")
    }
}
