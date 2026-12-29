import Foundation
import XCTest
@testable import FugueDeck

/// A tab whose agent starts after Deck opened (typed into the tab's shell, as `fugue send` or a
/// restored session's resume line does) is listed as soon as the server sees the agent, in a
/// session Deck already lists and in one it listed nothing of. On 2026-12-17 Deck kept seven such
/// tabs out of its sidebar for over an hour while the server (and Fugue) knew their agents.
@MainActor
final class DeckLateAgentListingTests: XCTestCase {
    private typealias Server = DeckTestFugueServer
    private let local = DeckHostConfig.localMac.id

    /// `sleep` started as `claude`: the server knows Claude Code by its argv[0] (its process is
    /// named after its version). A link, as macOS kills a copied system binary. Started reading
    /// its input raw (`Server.rawInput`), as Claude Code's terminal UI does: the server names no
    /// agent before.
    private func standInAgent(in dir: String) throws -> String {
        try FileManager.default.createDirectory(atPath: dir + "/bin", withIntermediateDirectories: true)
        let path = dir + "/bin/claude"
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: "/bin/sleep")
        return path
    }

    private func listedTabs(_ store: DeckStore) -> Set<String> {
        Set(store.hosts.first { $0.id == local }?.sessions.flatMap(\.windows).map(\.fugueWindowID) ?? [])
    }

    func testATabWhoseAgentStartsAfterDeckOpenedIsListed() async throws {
        let server = try Server.startServer()
        defer { server.stop() }
        try await Server.waitUntil("the server's socket") { FileManager.default.fileExists(atPath: server.dir + "/server.sock") }
        let agent = try standInAgent(in: server.dir)
        let raw = DeckServerClient(host: .localMac, localSocketPath: server.dir + "/server.sock")
        try await raw.connect()
        defer { raw.disconnect() }

        // A session with an agent already running and a shell tab beside it; a session of one shell.
        let withAgent = try await raw.createSession(label: "with-agent", cwd: server.dir, command: Server.rawInput([agent, "3600"]))
        let agentTab = try XCTUnwrap(withAgent.initialWindowID)
        let shellTab = try await raw.newWindow(sessionID: withAgent.sessionID, cwd: server.dir, label: "shell", command: ["/bin/sh"])
        let shellOnly = try await raw.createSession(label: "shell-only", cwd: server.dir, command: ["/bin/sh"])
        let loneShellTab = try XCTUnwrap(shellOnly.initialWindowID)
        let created = try await raw.fetchState()
        let loneShellBlock = try XCTUnwrap(
            created.sessions.flatMap(\.windows).first { $0.window_id == loneShellTab }?.blocks.first?.block_id
        )

        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        store.deckIsInFront = { false }
        defer { store.shutdownAllTransports() }
        await store.connectHost(id: local)
        try await Server.waitUntil("the running agent's tab is listed") { self.listedTabs(store).contains(agentTab) }
        XCTAssertFalse(listedTabs(store).contains(shellTab.windowID), "a shell is no agent's tab")
        XCTAssertFalse(listedTabs(store).contains(loneShellTab))

        // Both shells start the agent, as a typed command.
        try await raw.writeBlock(blockID: shellTab.blockID, text: Server.rawInputLine([agent, "3600"]) + "\r")
        try await raw.writeBlock(blockID: loneShellBlock, text: Server.rawInputLine([agent, "3600"]) + "\r")
        try await Server.waitUntil("the server sees both agents", timeout: 10) {
            let blocks = try await raw.fetchState().sessions.flatMap(\.windows).flatMap(\.blocks)
            return blocks.filter { $0.agent == "claude" }.count == 3
        }
        try await Server.waitUntil("Deck lists both tabs", timeout: 10) {
            self.listedTabs(store).isSuperset(of: [agentTab, shellTab.windowID, loneShellTab])
        }
    }

    /// A refresh whose `server.state` never comes gives up in time and keeps the tabs listed, and
    /// a later one lists what changed meanwhile. A fugue-server before 2026-12-17 dropped that
    /// reply when its queue to Deck was full; the refresh then waited for good, no later refresh
    /// ran, and agents started afterwards were never listed. Here the server is stopped instead.
    func testARefreshWhoseStateNeverComesGivesUpAndALaterOneCatchesUp() async throws {
        let server = try Server.startServer()
        let pid = server.process.processIdentifier
        defer { kill(pid, SIGCONT); server.stop() }
        try await Server.waitUntil("the server's socket") { FileManager.default.fileExists(atPath: server.dir + "/server.sock") }
        let agent = try standInAgent(in: server.dir)
        let raw = DeckServerClient(host: .localMac, localSocketPath: server.dir + "/server.sock")
        try await raw.connect()
        defer { raw.disconnect() }
        let withAgent = try await raw.createSession(label: "with-agent", cwd: server.dir, command: Server.rawInput([agent, "3600"]))
        let agentTab = try XCTUnwrap(withAgent.initialWindowID)
        let shellTab = try await raw.newWindow(sessionID: withAgent.sessionID, cwd: server.dir, label: "shell", command: ["/bin/sh"])

        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        store.deckIsInFront = { false }
        defer { store.shutdownAllTransports() }
        await store.connectHost(id: local)
        try await Server.waitUntil("the running agent's tab is listed") { self.listedTabs(store).contains(agentTab) }

        let saved = DeckServerClient.listingReplyTimeout
        DeckServerClient.listingReplyTimeout = 0.5
        defer { DeckServerClient.listingReplyTimeout = saved }
        kill(pid, SIGSTOP)
        final class Done { var value = false }
        let done = Done()
        Task { @MainActor in
            await store.refreshHostState(id: self.local)
            done.value = true
        }
        try await Server.waitUntil("the refresh gives up", timeout: 5) { done.value }
        XCTAssertTrue(listedTabs(store).contains(agentTab), "the tabs stay listed")

        // The server answers again; an agent starts in the shell tab, and a later refresh lists it.
        kill(pid, SIGCONT)
        try await raw.writeBlock(blockID: shellTab.blockID, text: Server.rawInputLine([agent, "3600"]) + "\r")
        try await Server.waitUntil("Deck lists the new agent's tab", timeout: 10) {
            await store.refreshHostState(id: self.local, wholeState: false)
            return self.listedTabs(store).isSuperset(of: [agentTab, shellTab.windowID])
        }
    }
}
