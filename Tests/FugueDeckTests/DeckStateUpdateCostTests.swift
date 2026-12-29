import Darwin
import Foundation
import XCTest
@testable import FugueDeck

/// What a change on the server costs Deck before its row shows it, and what a periodic refresh
/// costs when nothing changed: CPU of the whole process, allocations (every thread) and latency,
/// against a scratch fugue-server with 40 tabs, over this Mac's socket and over a remote host's
/// WebSocket.
///
/// `FUGUE_DECK_STATE_COST_REPORT=<file>` appends the numbers; `FUGUE_DECK_STATE_COST_ROUNDS=<n>`
/// runs more rounds.
@MainActor
final class DeckStateUpdateCostTests: XCTestCase {
    private typealias Server = DeckTestFugueServer
    private let local = DeckHostConfig.localMac.id

    private static func report(_ line: String) {
        print("[deck-state-cost] \(line)")
        guard let path = ProcessInfo.processInfo.environment["FUGUE_DECK_STATE_COST_REPORT"], !path.isEmpty else { return }
        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile()
            handle.write(Data((line + "\n").utf8))
            try? handle.close()
        } else {
            FileManager.default.createFile(atPath: path, contents: Data((line + "\n").utf8))
        }
    }

    private static var rounds: Int {
        Int(ProcessInfo.processInfo.environment["FUGUE_DECK_STATE_COST_ROUNDS"] ?? "") ?? 40
    }

    private static func processCPU() -> TimeInterval {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func seconds(_ t: timeval) -> TimeInterval { TimeInterval(t.tv_sec) + TimeInterval(t.tv_usec) / 1_000_000 }
        return seconds(usage.ru_utime) + seconds(usage.ru_stime)
    }

    /// Prints its input's lines back; a line starting with "S" becomes the terminal's title, "R<state>"
    /// reports a status as Claude Code does (the tab is then an agent's).
    private static let titleScript =
        "$| = 1; while (my $l = <STDIN>) { $l =~ s/[\\r\\n]//g; print \"\\e]2;$l\\a\" if $l =~ /^S/; " +
        "print \"\\e]7501;state=$1:app=claude-code\\a\" if $l =~ /^R(\\w+)/; print \"got-$l\\r\\n\"; }"

    private struct Fixture {
        let server: Server.RunningServer
        let raw: DeckServerClient
        let store: DeckStore
        let sessionID: String
        let windowIDs: [String]
        let titleBlock: String
        let remoteID: String
    }

    /// 40 tabs in four sessions (one of them runs `titleScript`), and a store that has this Mac's
    /// server as its local host and the same server again as a remote host over its WebSocket.
    private func fixture(agents: Bool = false) async throws -> Fixture {
        let server = try Server.startServer()
        try await Server.waitUntil("the server's socket") { FileManager.default.fileExists(atPath: server.dir + "/server.sock") }
        let raw = DeckServerClient(host: .localMac, localSocketPath: server.dir + "/server.sock")
        try await raw.connect()
        var sessionIDs: [String] = []
        var windowIDs: [String] = []
        let titled = try await raw.createSession(label: "project-0", cwd: server.dir, command: Server.rawInput(["/usr/bin/perl", "-e", Self.titleScript]))
        sessionIDs.append(titled.sessionID)
        windowIDs.append(try XCTUnwrap(titled.initialWindowID))
        for s in 1..<4 {
            let created = try await raw.createSession(label: "project-\(s)", cwd: server.dir,
                                                      command: agents ? Server.rawInput(["/usr/bin/perl", "-e", Self.titleScript]) : ["/bin/sleep", "3600"])
            sessionIDs.append(created.sessionID)
            windowIDs.append(try XCTUnwrap(created.initialWindowID))
        }
        for t in 4..<40 {
            let made = try await raw.newWindow(sessionID: sessionIDs[t % 4], cwd: server.dir, label: "tab-\(t)",
                                               command: agents ? Server.rawInput(["/usr/bin/perl", "-e", Self.titleScript]) : ["/bin/sleep", "3600"])
            windowIDs.append(made.windowID)
        }
        var state = try await raw.fetchState()
        if agents {
            // Every tab reports as Claude Code: Deck lists each as an agent's row.
            try await Task.sleep(nanoseconds: 300_000_000)
            for block in state.sessions.flatMap(\.windows).flatMap(\.blocks) {
                try await raw.writeBlock(blockID: block.block_id, text: "Ridle\r")
            }
            try await Server.waitUntil("every tab is an agent's") {
                ((try? await raw.fetchState())?.sessions.flatMap(\.windows).filter(\.hasActiveAgent).count ?? 0) == 40
            }
            state = try await raw.fetchState()
        }
        let titleBlock = try XCTUnwrap(state.sessions.first { $0.session_id == titled.sessionID }?.windows.first?.blocks.first?.block_id)

        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        store.deckIsInFront = { false }
        await store.connectHost(id: local)
        let remoteID = await store.attachTestRemoteHost(name: "same server", url: "http://127.0.0.1:\(server.port)", token: "tok")
        try await Server.waitUntil("both hosts list the tabs") {
            store.hosts.filter { $0.id == self.local || $0.id == remoteID }
                .allSatisfy { $0.allSessions.flatMap(\.windows).count == 40 && (!agents || $0.sessions.flatMap(\.windows).count == 40) }
        }
        return Fixture(server: server, raw: raw, store: store, sessionID: titled.sessionID, windowIDs: windowIDs,
                       titleBlock: titleBlock, remoteID: remoteID)
    }

    /// Looked up without building arrays: the polling must cost next to nothing.
    private func windowLabel(_ store: DeckStore, host: String, _ windowID: String) -> String? {
        guard let runtime = store.hosts.first(where: { $0.id == host }) else { return nil }
        for session in runtime.allSessions {
            for window in session.windows where window.window_id == windowID { return window.label }
        }
        return nil
    }

    private func blockTitle(_ store: DeckStore, host: String, _ blockID: String) -> String? {
        guard let runtime = store.hosts.first(where: { $0.id == host }) else { return nil }
        for session in runtime.allSessions {
            for window in session.windows {
                for block in window.blocks where block.block_id == blockID { return block.title }
            }
        }
        return nil
    }

    /// Polls every 5 ms (on the main actor, so the store's own work runs between polls).
    private func waitFor(_ timeout: TimeInterval = 10, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return false }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return true
    }

    private struct Samples {
        var cpu: [Double] = []
        var latency: [Double] = []
        var allocations = 0
        var bytes = 0

        func line(_ name: String) -> String {
            func median(_ v: [Double]) -> Double { v.isEmpty ? 0 : v.sorted()[v.count / 2] }
            let n = Double(max(cpu.count, 1))
            return String(format: "%@ n=%d cpu_median=%.2fms cpu_mean=%.2fms latency_median=%.0fms latency_max=%.0fms allocs_per_op=%.0f bytes_per_op=%.0f",
                          name, cpu.count, median(cpu), cpu.reduce(0, +) / n, median(latency), latency.max() ?? 0,
                          Double(allocations) / n, Double(bytes) / n)
        }
    }

    /// A tab renamed on the server (`window.label_changed`) until both hosts' rows show it, and
    /// a terminal's new title (`block.meta_changed`) until both show it.
    func testCostAndLatencyOfAChangeReachingTheRows() async throws {
        try await costAndLatencyOfAChange(agents: false)
    }

    /// The same with every tab an agent's: Deck lists 40 rows on each host.
    func testCostAndLatencyOfAChangeReachingTheRowsOfAgentTabs() async throws {
        try await costAndLatencyOfAChange(agents: true)
    }

    private func costAndLatencyOfAChange(agents: Bool) async throws {
        let f = try await fixture(agents: agents)
        let tag = agents ? "agents-" : ""
        defer { f.server.stop() }
        defer { f.raw.disconnect() }
        defer { f.store.shutdownAllTransports() }
        let store = f.store
        let rounds = Self.rounds

        // What the process spends over as long with no change (Deck's own background work and
        // this test's polling), to read the numbers below against.
        var idle = Samples()
        for _ in 0..<rounds {
            try await Task.sleep(nanoseconds: 150_000_000)
            DeckAllocationCounter.start()
            let cpu = Self.processCPU()
            let start = Date()
            _ = await waitFor(0.13) { false }
            idle.latency.append(Date().timeIntervalSince(start) * 1000)
            idle.cpu.append((Self.processCPU() - cpu) * 1000)
            let count = DeckAllocationCounter.stop()
            idle.allocations += count.allocations
            idle.bytes += count.bytes
        }
        Self.report(idle.line(tag + "idle-130ms"))

        var labels = Samples()
        for round in 0..<rounds {
            let windowID = f.windowIDs[(round * 7) % f.windowIDs.count]
            let label = "renamed-\(round)-\(Int.random(in: 1000..<9999))"
            try await Task.sleep(nanoseconds: 150_000_000)
            DeckAllocationCounter.start()
            let cpu = Self.processCPU()
            let start = Date()
            try await f.raw.renameWindow(windowID: windowID, label: label)
            let shown = await waitFor {
                self.windowLabel(store, host: self.local, windowID) == label && self.windowLabel(store, host: f.remoteID, windowID) == label
            }
            let latency = Date().timeIntervalSince(start) * 1000
            let used = (Self.processCPU() - cpu) * 1000
            let count = DeckAllocationCounter.stop()
            XCTAssertTrue(shown, "round \(round): the new label never reached both rows")
            labels.cpu.append(used)
            labels.latency.append(latency)
            labels.allocations += count.allocations
            labels.bytes += count.bytes
        }
        Self.report(labels.line(tag + "rename-to-rows"))

        var titles = Samples()
        for round in 0..<rounds {
            let title = "S\(round)-\(Int.random(in: 100_000..<999_999))"
            try await Task.sleep(nanoseconds: 150_000_000)
            DeckAllocationCounter.start()
            let cpu = Self.processCPU()
            let start = Date()
            try await f.raw.writeBlock(blockID: f.titleBlock, text: title + "\r")
            let shown = await waitFor {
                self.blockTitle(store, host: self.local, f.titleBlock) == title && self.blockTitle(store, host: f.remoteID, f.titleBlock) == title
            }
            let latency = Date().timeIntervalSince(start) * 1000
            let used = (Self.processCPU() - cpu) * 1000
            let count = DeckAllocationCounter.stop()
            XCTAssertTrue(shown, "round \(round): the new title never reached both rows")
            titles.cpu.append(used)
            titles.latency.append(latency)
            titles.allocations += count.allocations
            titles.bytes += count.bytes
        }
        Self.report(titles.line(tag + "title-to-rows"))
    }

    /// The periodic refresh of a host when nothing changed on its server (`wholeState: false`
    /// since it uses the state kept from the server's events; before that it took the whole state).
    func testCostOfAnUnchangedRefresh() async throws {
        let f = try await fixture()
        defer { f.server.stop() }
        defer { f.raw.disconnect() }
        defer { f.store.shutdownAllTransports() }
        let store = f.store
        for _ in 0..<10 {
            await store.refreshHostState(id: local)
            await store.refreshHostState(id: f.remoteID)
        }
        for (name, host) in [("refresh-local", local), ("refresh-remote", f.remoteID)] {
            var samples = Samples()
            for _ in 0..<Self.rounds * 2 {
                DeckAllocationCounter.start()
                let cpu = Self.processCPU()
                let start = Date()
                await store.refreshHostState(id: host, wholeState: false)
                samples.latency.append(Date().timeIntervalSince(start) * 1000)
                samples.cpu.append((Self.processCPU() - cpu) * 1000)
                let count = DeckAllocationCounter.stop()
                samples.allocations += count.allocations
                samples.bytes += count.bytes
            }
            Self.report(samples.line(name))
        }
        XCTAssertEqual(store.hosts.first { $0.id == local }?.allSessions.flatMap(\.windows).count, 40)
    }
}
