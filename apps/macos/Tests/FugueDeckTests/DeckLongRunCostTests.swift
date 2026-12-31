import Darwin
import Foundation
import XCTest
@testable import FugueDeck

/// What Deck costs over a long day against a real fugue-server: memory that must not grow with
/// every refresh, and CPU per refresh cycle. A user's Deck reached 1.27 GB and 100% CPU after six
/// hours (2026-12-10): replies parsed on the socket's reader thread were never freed (that
/// thread's autorelease pool never drains), and each refresh re-read the same files.
///
/// `FUGUE_DECK_LONGRUN_REPORT=<file>` appends the numbers; `FUGUE_DECK_LONGRUN_CYCLES=<n>` runs
/// longer. `FUGUE_DECK_LONGRUN_HEAP=1` also counts live JSON writers and dictionaries with `heap`.
@MainActor
final class DeckLongRunCostTests: XCTestCase {
    private typealias Server = DeckTestFugueServer
    private let local = DeckHostConfig.localMac.id

    // MARK: Probes

    enum Probe {
        /// Bytes malloc holds for the process.
        static func mallocInUse() -> Int {
            var stats = malloc_statistics_t()
            malloc_zone_statistics(nil, &stats)
            return Int(stats.size_in_use)
        }

        /// The footprint Activity Monitor shows.
        static func physFootprint() -> Int {
            var info = task_vm_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
            let kr = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
                }
            }
            return kr == KERN_SUCCESS ? Int(info.phys_footprint) : 0
        }

        /// CPU time of every thread of the process, in seconds.
        static func processCPU() -> TimeInterval {
            var usage = rusage()
            getrusage(RUSAGE_SELF, &usage)
            func seconds(_ t: timeval) -> TimeInterval { TimeInterval(t.tv_sec) + TimeInterval(t.tv_usec) / 1_000_000 }
            return seconds(usage.ru_utime) + seconds(usage.ru_stime)
        }

        /// Live instances per class name, as `heap` counts them; nil when `heap` cannot read this
        /// process.
        static func heapCounts(_ classes: [String]) -> [String: Int]? {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/heap")
            proc.arguments = ["\(getpid())"]
            let out = Pipe()
            proc.standardOutput = out
            proc.standardError = FileHandle.nullDevice
            guard (try? proc.run()) != nil else { return nil }
            let data = out.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0 else { return nil }
            var counts: [String: Int] = [:]
            for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
                let fields = line.split(separator: " ", omittingEmptySubsequences: true)
                guard fields.count >= 4, let count = Int(fields[0]) else { continue }
                let name = String(fields[3])
                if classes.contains(name) { counts[name, default: 0] += count }
            }
            return counts
        }
    }

    private static func report(_ line: String) {
        print("[deck-longrun] \(line)")
        guard let path = ProcessInfo.processInfo.environment["FUGUE_DECK_LONGRUN_REPORT"], !path.isEmpty else { return }
        let text = line + "\n"
        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile()
            handle.write(Data(text.utf8))
            try? handle.close()
        } else {
            FileManager.default.createFile(atPath: path, contents: Data(text.utf8))
        }
    }

    private static var cycles: Int {
        Int(ProcessInfo.processInfo.environment["FUGUE_DECK_LONGRUN_CYCLES"] ?? "") ?? 120
    }

    private static var countsHeap: Bool {
        ProcessInfo.processInfo.environment["FUGUE_DECK_LONGRUN_HEAP"] == "1"
    }

    // MARK: Fixture

    /// A server with `tabs` idle shell tabs in four sessions, so `server.state` is as long as on a
    /// working day.
    private func busyServer(tabs: Int) async throws -> (Server.RunningServer, DeckServerClient) {
        let server = try Server.startServer()
        try await Server.waitUntil("the server's socket") { FileManager.default.fileExists(atPath: server.dir + "/server.sock") }
        let client = DeckServerClient(host: .localMac, localSocketPath: server.dir + "/server.sock")
        try await client.connect()
        var sessionIDs: [String] = []
        for s in 0..<4 {
            let created = try await client.createSession(label: "project-\(s)", cwd: server.dir, command: ["/bin/sleep", "3600"])
            sessionIDs.append(created.sessionID)
        }
        for t in 4..<tabs {
            _ = try await client.newWindow(sessionID: sessionIDs[t % 4], cwd: server.dir, label: "tab-\(t)", command: ["/bin/sleep", "3600"])
        }
        return (server, client)
    }

    // MARK: Replies on the socket's reader thread

    /// Every reply read on the socket's reader thread is freed: `server.state` of 40 tabs, read
    /// hundreds of times, leaves the process no bigger.
    func testRepliesReadOnTheSocketThreadAreFreed() async throws {
        let (server, client) = try await busyServer(tabs: 40)
        defer { server.stop() }
        defer { client.disconnect() }

        let replyBytes = try await client.rpcRaw(method: "server.state").count
        for _ in 0..<20 { _ = try await client.fetchState() }
        let heapBefore = Self.countsHeap ? Probe.heapCounts(["_NSJSONWriter", "NSDictionary"]) : nil
        let before = Probe.mallocInUse()
        let footprintBefore = Probe.physFootprint()
        let calls = max(Self.cycles * 3, 300)
        let cpuStart = Probe.processCPU()
        for _ in 0..<calls { _ = try await client.fetchState() }
        let cpu = Probe.processCPU() - cpuStart
        let grown = Probe.mallocInUse() - before
        let footprintGrown = Probe.physFootprint() - footprintBefore
        let heapAfter = Self.countsHeap ? Probe.heapCounts(["_NSJSONWriter", "NSDictionary"]) : nil

        Self.report(String(
            format: "uds-replies calls=%d reply=%dB malloc_growth=%.1fKB per_call=%.0fB footprint_growth=%.1fMB cpu_per_call=%.3fms",
            calls, replyBytes, Double(grown) / 1024, Double(grown) / Double(calls), Double(footprintGrown) / 1_048_576, cpu * 1000 / Double(calls)
        ))
        if let heapBefore, let heapAfter {
            Self.report("uds-replies heap before=\(heapBefore.sorted { $0.key < $1.key }) after=\(heapAfter.sorted { $0.key < $1.key })")
        }
        // A reply kept costs about its size again in dictionaries and strings: 300 of them are
        // megabytes. Allow for allocator noise only.
        XCTAssertLessThan(grown / calls, replyBytes / 8, "every reply leaves \(grown / calls) bytes behind")
    }

    /// The same over a WebSocket (a remote host), whose replies are read in a task.
    func testRepliesReadOverAWebSocketAreFreed() async throws {
        let (server, uds) = try await busyServer(tabs: 40)
        defer { server.stop() }
        uds.disconnect()
        let client = try await Server.connectedClient(server)
        defer { client.disconnect() }

        let replyBytes = try await client.rpcRaw(method: "server.state").count
        for _ in 0..<20 { _ = try await client.fetchState() }
        let before = Probe.mallocInUse()
        let calls = 300
        for _ in 0..<calls { _ = try await client.fetchState() }
        let grown = Probe.mallocInUse() - before
        Self.report(String(format: "ws-replies calls=%d reply=%dB malloc_growth=%.1fKB per_call=%.0fB",
                           calls, replyBytes, Double(grown) / 1024, Double(grown) / Double(calls)))
        XCTAssertLessThan(grown / calls, replyBytes / 8, "every reply leaves \(grown / calls) bytes behind")
    }

    /// Foundation objects made in detached tasks (the Cursor store's messages, Claude's and
    /// Codex's logs are parsed there) are freed when the task's job ends: the cooperative
    /// threads drain their autorelease pools, unlike the socket's reader thread.
    func testFoundationObjectsMadeInDetachedTasksAreFreed() async throws {
        let message: [String: Any] = ["role": "assistant", "content": (0..<40).map { ["type": "text", "text": "part \($0) of a reply"] }]
        let data = try JSONSerialization.data(withJSONObject: Array(repeating: message, count: 50))
        for _ in 0..<20 {
            _ = await Task.detached { (try? JSONSerialization.jsonObject(with: data) as? [Any])?.count ?? 0 }.value
        }
        let before = Probe.mallocInUse()
        for _ in 0..<300 {
            _ = await Task.detached { (try? JSONSerialization.jsonObject(with: data) as? [Any])?.count ?? 0 }.value
        }
        let grown = Probe.mallocInUse() - before
        Self.report(String(format: "detached-json calls=300 bytes=%d malloc_growth=%.1fKB", data.count, Double(grown) / 1024))
        XCTAssertLessThan(grown / 300, data.count / 8)
    }

    // MARK: Refresh cycles of a selected agent tab

    /// A scratch git repository with some files and a change, as an agent's folder is.
    private func scratchRepo(in dir: String) throws -> String {
        let repo = dir + "/repo"
        try FileManager.default.createDirectory(atPath: repo + "/src", withIntermediateDirectories: true)
        for i in 0..<200 {
            try "line \(i)\n".write(toFile: repo + "/src/file\(i).swift", atomically: false, encoding: .utf8)
        }
        func git(_ args: [String]) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = ["-C", repo] + args
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            p.environment = ["GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t", "HOME": dir]
            try? p.run()
            p.waitUntilExit()
        }
        git(["init", "-q"])
        git(["add", "."])
        git(["commit", "-qm", "init"])
        try "changed\n".write(toFile: repo + "/src/file3.swift", atomically: false, encoding: .utf8)
        return repo
    }

    /// The perl program of an agent tab: reports itself as Claude Code and draws an input box.
    /// `busy`: then prints a line every 300 ms. Otherwise it answers each line typed with
    /// `got-<the line reversed>`; a line starting with `S` becomes its title.
    private func agentScript(busy: Bool) -> String {
        let box = "\\e[2J\\e[H Claude Code\\r\\n\\r\\n> Summarise the change\\r\\n\\r\\n● Done. The refresh no longer re-reads the files.\\r\\n\\r\\n╭──────────────────────────────╮\\r\\n│ > \\e[2mTry fix lint errors\\e[0m │\\r\\n╰──────────────────────────────╯\\r\\n"
        let loop = busy
            ? "my $i = 0; while (1) { select(undef, undef, undef, 0.3); $i++; print \"working $i\\r\\n\"; }"
            : "while (my $l = <STDIN>) { $l =~ s/[\\r\\n]//g; print \"\\e]2;$l\\a\" if $l =~ /^S/; my $r = reverse $l; print \"got-$r\\r\\n\"; }"
        return "$| = 1; print \"\\e]7501;state=idle:app=claude-code\\a\"; print \"\(box)\"; \(loop)"
    }

    private struct CycleFixture {
        let server: Server.RunningServer
        let raw: DeckServerClient
        let store: DeckStore
        let agentBlock: String
        let busyBlock: String
        let sessionID: String
        let windowID: String
    }

    private func cycleFixture(tabs: Int) async throws -> CycleFixture {
        let (server, raw) = try await busyServer(tabs: tabs)
        let repo = try scratchRepo(in: server.dir)
        let agent = try await raw.createSession(label: "agent", cwd: repo, command: DeckTestFugueServer.rawInput(["/usr/bin/perl", "-e", agentScript(busy: false)]))
        let busy = try await raw.newWindow(sessionID: agent.sessionID, cwd: repo, label: "busy", command: DeckTestFugueServer.rawInput(["/usr/bin/perl", "-e", agentScript(busy: true)]))
        let state = try await raw.fetchState()
        let window = try XCTUnwrap(state.sessions.first { $0.session_id == agent.sessionID }?.windows.first { $0.window_id == agent.initialWindowID })
        let agentBlock = try XCTUnwrap(window.blocks.first?.block_id)

        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        store.deckIsInFront = { false }
        await store.connectHost(id: local)
        try await Server.waitUntil("the agent's tab listed") {
            await store.refreshHostState(id: self.local)
            return store.hosts.first { $0.id == self.local }?.sessions.flatMap(\.windows).contains { $0.window_id == window.window_id && $0.hasActiveAgent } == true
        }
        store.selectThread(hostID: local, sessionID: agent.sessionID, windowID: window.window_id)
        // The terminal input tick reads this tab's real screen through the server, as for Claude Code.
        let server2 = try XCTUnwrap(store.localServer)
        store.terminalInputPortOverride = { _ in DeckStore.terminalInputPort(server: server2, blockID: agentBlock) }
        return CycleFixture(server: server, raw: raw, store: store, agentBlock: agentBlock, busyBlock: busy.blockID,
                            sessionID: agent.sessionID, windowID: window.window_id)
    }

    /// One pass of what Deck's timers do in 3.2 s: two host refreshes' worth of the selected
    /// tab's details, one host refresh, and the terminal input tick's reads (every 0.7 s).
    private func cycle(_ store: DeckStore) async {
        await store.refreshHostState(id: local)
        await store.refreshActiveBlockDetails(silent: true, background: true)
        for _ in 0..<4 { await store.terminalInputTick() }
    }

    /// CPU per refresh cycle and memory after many, with a Claude Code tab selected, another tab
    /// streaming output and 40 idle tabs.
    func testRefreshCyclesCostLittleAndKeepNothing() async throws {
        let fixture = try await cycleFixture(tabs: 40)
        defer { fixture.server.stop() }
        defer { fixture.raw.disconnect() }
        defer { fixture.store.shutdownAllTransports() }
        let store = fixture.store

        for _ in 0..<10 { await cycle(store) }
        let heapBefore = Self.countsHeap ? Probe.heapCounts(["_NSJSONWriter", "NSDictionary"]) : nil
        let mallocBefore = Probe.mallocInUse()
        let footprintBefore = Probe.physFootprint()
        let cycles = Self.cycles
        var cpuPerCycle: [Double] = []
        var wallPerCycle: [Double] = []
        for _ in 0..<cycles {
            let cpu = Probe.processCPU()
            let wall = Date()
            await cycle(store)
            cpuPerCycle.append((Probe.processCPU() - cpu) * 1000)
            wallPerCycle.append(Date().timeIntervalSince(wall) * 1000)
        }
        let grown = Probe.mallocInUse() - mallocBefore
        let footprintGrown = Probe.physFootprint() - footprintBefore
        let heapAfter = Self.countsHeap ? Probe.heapCounts(["_NSJSONWriter", "NSDictionary"]) : nil
        func median(_ v: [Double]) -> Double { v.sorted()[v.count / 2] }
        Self.report(String(
            format: "cycles n=%d cpu_median=%.2fms cpu_mean=%.2fms wall_median=%.1fms malloc_growth=%.1fKB per_cycle=%.0fB footprint_growth=%.1fMB",
            cycles, median(cpuPerCycle), cpuPerCycle.reduce(0, +) / Double(cycles), median(wallPerCycle),
            Double(grown) / 1024, Double(grown) / Double(cycles), Double(footprintGrown) / 1_048_576
        ))
        if let heapBefore, let heapAfter {
            Self.report("cycles heap before=\(heapBefore.sorted { $0.key < $1.key }) after=\(heapAfter.sorted { $0.key < $1.key })")
        }
        XCTAssertNotNil(store.activeTranscript)
        XCTAssertLessThan(grown / cycles, 64 * 1024, "every refresh cycle leaves \(grown / cycles) bytes behind")
    }

    // MARK: Git status

    /// The periodic refresh takes the shown folder's `git status` again only once something
    /// changed in its repository (or after `quietGitRefreshInterval`), and then at once.
    func testGitStatusIsTakenAgainOnlyAfterAChange() async throws {
        let fixture = try await cycleFixture(tabs: 4)
        defer { fixture.server.stop() }
        defer { fixture.raw.disconnect() }
        defer { fixture.store.shutdownAllTransports() }
        let store = fixture.store
        let repo = fixture.server.dir + "/repo"

        await store.refreshActiveBlockDetails(silent: true, background: true)
        XCTAssertEqual(store.activeGitStatus.files.map(\.path), ["src/file3.swift"])
        // The status taken before the folder was watched is taken once more, past the 2.5 s floor
        // between two runs; then, with nothing changed, no more.
        try await Task.sleep(nanoseconds: 2_800_000_000)
        await store.refreshActiveBlockDetails(silent: true, background: true)
        let runs = store.localGitStatusRuns
        try await Task.sleep(nanoseconds: 2_800_000_000)
        await store.refreshActiveBlockDetails(silent: true, background: true)
        await store.refreshActiveBlockDetails(silent: true, background: true)
        XCTAssertEqual(store.localGitStatusRuns, runs, "git ran again though nothing changed")

        // A file changed: the next refresh takes the status and shows it.
        try "new\n".write(toFile: repo + "/src/fresh.swift", atomically: false, encoding: .utf8)
        let changedAt = Date()
        try await Server.waitUntil("the change shown", timeout: 5) {
            await store.refreshActiveBlockDetails(silent: true, background: true)
            return store.activeGitStatus.files.map(\.path) == ["src/file3.swift", "src/fresh.swift"]
        }
        Self.report(String(format: "git change shown after %.0fms (refreshing every 50ms)", Date().timeIntervalSince(changedAt) * 1000))
        XCTAssertEqual(store.localGitStatusRuns, runs + 1)

        // A commit (only the git folder changes) shows as well.
        let commit = Process()
        commit.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        commit.arguments = ["-C", repo, "commit", "-qam", "more"]
        commit.environment = ["GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t", "HOME": fixture.server.dir]
        try commit.run()
        commit.waitUntilExit()
        XCTAssertEqual(commit.terminationStatus, 0)
        try await Server.waitUntil("the commit shown", timeout: 6) {
            await store.refreshActiveBlockDetails(silent: true, background: true)
            return store.activeGitStatus.files.map(\.path) == ["src/fresh.swift"]
        }
    }

    // MARK: Update latency

    /// How soon Deck's own timers show new output of the selected tab in its terminal text, and a
    /// tab's new state report in the sidebar, as Deck runs them.
    func testUpdateLatencyAfterOutput() async throws {
        let fixture = try await cycleFixture(tabs: 12)
        defer { fixture.server.stop() }
        defer { fixture.raw.disconnect() }
        defer { fixture.store.shutdownAllTransports() }
        let store = fixture.store
        store.startRefreshLoop()

        var screenLatencies: [Double] = []
        var rowLatencies: [Double] = []
        let rounds = Int(ProcessInfo.processInfo.environment["FUGUE_DECK_LONGRUN_ROUNDS"] ?? "") ?? 6
        func agentTitle() -> String? {
            store.hosts.first { $0.id == self.local }?.allSessions.flatMap(\.windows).flatMap(\.blocks)
                .first { $0.block_id == fixture.agentBlock }?.title
        }
        for round in 0..<rounds {
            // At a random point of the timers' period, as output comes.
            try await Task.sleep(nanoseconds: UInt64.random(in: 0..<1_600_000_000))
            let marker = "\(round)MARK\(Int.random(in: 1000..<9999))"
            let shown = "got-" + String(marker.reversed())
            let start = Date()
            try await fixture.raw.writeBlock(blockID: fixture.agentBlock, text: marker + "\r")
            try await Server.waitUntil("the output shown", timeout: 10) { store.activeRawTerminal.contains(shown) }
            screenLatencies.append(Date().timeIntervalSince(start) * 1000)
        }
        for _ in 0..<rounds {
            // A new title: the tab's row in the sidebar follows it.
            try await Task.sleep(nanoseconds: UInt64.random(in: 0..<1_600_000_000))
            let title = "S\(Int.random(in: 100_000..<999_999))"
            let start = Date()
            try await fixture.raw.writeBlock(blockID: fixture.agentBlock, text: title + "\r")
            try await Server.waitUntil("the row updated", timeout: 10) { agentTitle() == title }
            rowLatencies.append(Date().timeIntervalSince(start) * 1000)
        }
        func median(_ v: [Double]) -> Double { v.isEmpty ? 0 : v.sorted()[v.count / 2] }
        func mean(_ v: [Double]) -> Double { v.isEmpty ? 0 : v.reduce(0, +) / Double(v.count) }
        Self.report(String(format: "latency screen_median=%.0fms screen_mean=%.0fms screen_max=%.0fms row_median=%.0fms row_mean=%.0fms row_max=%.0fms rounds=%d",
                           median(screenLatencies), mean(screenLatencies), screenLatencies.max() ?? 0,
                           median(rowLatencies), mean(rowLatencies), rowLatencies.max() ?? 0, rounds))
    }

    // MARK: Cursor's commands and skills

    /// A home and a project as a Cursor user has them: Cursor's own skills, skill folders that
    /// link elsewhere, and a project whose `.claude/skills` holds a large tree.
    private func skillTree(in dir: String) throws -> (home: String, project: String) {
        let fm = FileManager.default
        let home = dir + "/home"
        let project = dir + "/project"
        func skill(_ path: String, _ description: String) throws {
            try fm.createDirectory(atPath: path, withIntermediateDirectories: true)
            try "---\nname: \((path as NSString).lastPathComponent)\ndescription: \(description)\n---\nBody\n"
                .write(toFile: path + "/SKILL.md", atomically: false, encoding: .utf8)
        }
        for i in 0..<12 { try skill(home + "/.cursor/skills-cursor/builtin\(i)", "Cursor's own \(i)") }
        for i in 0..<6 { try skill(dir + "/shared/linked\(i)", "Linked \(i)") }
        try fm.createDirectory(atPath: home + "/.agents/skills", withIntermediateDirectories: true)
        for i in 0..<6 {
            try fm.createSymbolicLink(atPath: home + "/.agents/skills/linked\(i)", withDestinationPath: dir + "/shared/linked\(i)")
        }
        for i in 0..<20 { try skill(home + "/.claude/skills/user\(i)", "User \(i)") }
        try fm.createDirectory(atPath: project + "/.cursor/commands", withIntermediateDirectories: true)
        try "Run the release\n".write(toFile: project + "/.cursor/commands/release.md", atomically: false, encoding: .utf8)
        // A vendored skill pack: 8 × 8 × 8 folders of reference files, a skill every few folders.
        for a in 0..<8 {
            for b in 0..<8 {
                for c in 0..<8 {
                    let folder = project + "/.claude/skills/pack/a\(a)/b\(b)/c\(c)"
                    try fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
                    for f in 0..<6 { fm.createFile(atPath: folder + "/ref\(f).md", contents: Data("ref".utf8)) }
                    if (a + b + c) % 7 == 0 { try skill(folder + "/skill", "Pack \(a)\(b)\(c)") }
                }
            }
        }
        return (home, project)
    }

    /// Reading Cursor's commands again for a folder whose skills did not change costs a fraction
    /// of the first read, and a skill added or edited deep in a folder still shows at the next.
    func testCursorCommandScanRepeatsCheaply() throws {
        let dir = NSTemporaryDirectory() + "deck-skills-\(UUID().uuidString.prefix(6))"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let (home, project) = try skillTree(in: dir)

        func timed(_ body: () -> [DeckComposerCommand]) -> (TimeInterval, [DeckComposerCommand]) {
            let cpu = Probe.processCPU()
            let result = body()
            return (Probe.processCPU() - cpu, result)
        }
        let (first, commands) = timed { DeckComposerCommandCatalog.scanCursorCustomCommands(cwd: project, home: home) }
        var again: [TimeInterval] = []
        for _ in 0..<10 {
            let (t, repeated) = timed { DeckComposerCommandCatalog.scanCursorCustomCommands(cwd: project, home: home) }
            XCTAssertEqual(repeated, commands)
            again.append(t)
        }
        let repeatMedian = again.sorted()[again.count / 2]
        Self.report(String(format: "cursor-scan commands=%d first=%.1fms repeat_median=%.1fms", commands.count, first * 1000, repeatMedian * 1000))
        XCTAssertTrue(commands.contains { $0.name == "release" })
        XCTAssertTrue(commands.contains { $0.name == "builtin3" })
        XCTAssertTrue(commands.contains { $0.name == "linked2" })
        XCTAssertTrue(commands.contains { $0.description == "Pack 007" })

        // A skill added deep in the pack, one edited, one removed: the next read has them.
        let added = project + "/.claude/skills/pack/a7/b7/c6/fresh"
        try FileManager.default.createDirectory(atPath: added, withIntermediateDirectories: true)
        try "---\ndescription: Fresh skill\n---\n".write(toFile: added + "/SKILL.md", atomically: false, encoding: .utf8)
        try "---\ndescription: Edited user skill\n---\n".write(toFile: home + "/.claude/skills/user4/SKILL.md", atomically: false, encoding: .utf8)
        try FileManager.default.removeItem(atPath: home + "/.cursor/skills-cursor/builtin5")
        try FileManager.default.removeItem(atPath: dir + "/shared/linked1/SKILL.md")
        let updated = DeckComposerCommandCatalog.scanCursorCustomCommands(cwd: project, home: home)
        XCTAssertTrue(updated.contains { $0.name == "fresh" && $0.description == "Fresh skill" })
        XCTAssertTrue(updated.contains { $0.name == "user4" && $0.description == "Edited user skill" })
        XCTAssertFalse(updated.contains { $0.name == "builtin5" })
        XCTAssertFalse(updated.contains { $0.name == "linked1" })
        XCTAssertEqual(updated.count, commands.count - 1)
    }
}
