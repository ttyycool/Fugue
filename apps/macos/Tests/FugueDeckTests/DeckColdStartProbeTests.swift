import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// Times Deck's cold start against this Mac's live fugue-server, read-only. A second Deck app would
/// take the focus and mark the shown tab's replies seen in Fugue, so the app's startup is
/// rebuilt here instead: the real store, and for `testColdStartWindow` the real window content
/// offscreen.
///
/// Opt-in (`FUGUE_DECK_COLD_START_PROBE=1`): it talks to the running Fugue and starts the
/// Codex/TRAE app-servers and model probes, as Deck does at launch.
///
/// - `testColdStartWindow` (also `FUGUE_DECK_SCROLL_TRACE=<file>`): time from the store's
///   creation to the sidebar, the selected conversation in the store and revealed on screen,
///   and every main-thread stall over 30 ms. `FUGUE_DECK_PROBE_WAIT=<s>` waits first, to
///   attach `sample`.
/// - `testColdStartMilestones`: the same without a window. `testColdStartSteps`: each startup
///   step alone. `testColdTranscriptReads`: the first read of every agent tab's conversation,
///   with its CPU time. `testDumpClaudeParses` (`FUGUE_DECK_PARSE_DUMP=<file>`): the parser's
///   output for recent Claude Code logs, to compare before and after a parser change.
@MainActor
final class DeckColdStartProbeTests: XCTestCase {
    private var enabled: Bool { ProcessInfo.processInfo.environment["FUGUE_DECK_COLD_START_PROBE"] == "1" }

    private func ms(_ since: CFAbsoluteTime) -> String {
        String(format: "%.0f ms", (CFAbsoluteTimeGetCurrent() - since) * 1000)
    }

    func testColdStartMilestones() async throws {
        try XCTSkipUnless(enabled, "set FUGUE_DECK_COLD_START_PROBE=1")
        let t0 = CFAbsoluteTimeGetCurrent()
        let store = DeckStore()
        let initMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        var milestones: [String: Double] = [:]
        var maxStall = 0.0
        var last = CFAbsoluteTimeGetCurrent()
        let deadline = t0 + 20
        while CFAbsoluteTimeGetCurrent() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
            let now = CFAbsoluteTimeGetCurrent()
            maxStall = max(maxStall, (now - last) * 1000 - 5)
            last = now
            let at = (now - t0) * 1000
            func mark(_ name: String, _ cond: Bool) { if cond, milestones[name] == nil { milestones[name] = at } }
            let local = store.hosts.first(where: \.config.isLocal)
            mark("sidebar (local sessions listed)", (local?.sessions.isEmpty == false))
            mark("thread selected", store.selectedBlock != nil || store.selectedAppServerThread != nil)
            mark("transcript shown", store.activeTranscript != nil)
            mark("installed agents known", store.installedLocalAgents != nil)
            mark("git status", store.activeGitStatus != .empty)
            mark("workspace listing", !store.workspaceListing.entries.isEmpty)
            mark("raw terminal", !store.activeRawTerminal.isEmpty)
            mark("codex threads listed", store.appServerRuntimes.contains { $0.provider == .codex && !$0.threads.isEmpty })
            mark("model catalogs (claude)", store.discoveredModelsByAgent[.claude] != nil)
            if milestones["transcript shown"] != nil && milestones["model catalogs (claude)"] != nil { break }
        }
        store.shutdownAllTransports()
        print("COLDSTART init \(String(format: "%.1f", initMs)) ms")
        for (name, at) in milestones.sorted(by: { $0.value < $1.value }) {
            print("COLDSTART \(name): \(String(format: "%.0f", at)) ms")
        }
        print("COLDSTART max main-thread stall: \(String(format: "%.0f", maxStall)) ms")
    }

    func testColdStartSteps() async throws {
        try XCTSkipUnless(enabled, "set FUGUE_DECK_COLD_START_PROBE=1")
        var t = CFAbsoluteTimeGetCurrent()
        let server = DeckServerClient(host: .localMac)
        var allSessions: [DeckSessionSnapshot] = []
        do {
            try await server.connect()
            allSessions = try await server.fetchState().sessions
            print("STEP fugue-server connect+state (\(allSessions.count) sessions): \(ms(t))")
        } catch {
            print("STEP fugue-server failed \(error): \(ms(t))")
        }
        defer { server.disconnect() }
        let blocks = allSessions.flatMap(\.windows).flatMap(\.blocks)
        t = CFAbsoluteTimeGetCurrent()
        var hints = 0
        for blk in blocks where blk.detectedAgentName == "Codex" || blk.detectedAgentName == "TRAE" {
            if DeckLocalTrackAReader.locateAgentSessionHint(block: blk) != nil { hints += 1 }
        }
        print("STEP codex session hints (\(hints)): \(ms(t))")

        var transcriptTimes: [(String, Double, Int)] = []
        for blk in blocks where blk.isActiveAgent {
            let plain = (try? await server.captureBlockPlain(blockID: blk.block_id)) ?? ""
            let h0 = CFAbsoluteTimeGetCurrent()
            let hint = DeckLocalTrackAReader.locateAgentSessionHint(block: blk)
            let hintMs = (CFAbsoluteTimeGetCurrent() - h0) * 1000
            let s = CFAbsoluteTimeGetCurrent()
            let ex = DeckLocalTrackAReader.extractTranscript(block: blk, capturedPlain: plain)
            let again0 = CFAbsoluteTimeGetCurrent()
            _ = DeckLocalTrackAReader.extractTranscript(block: blk, capturedPlain: plain)
            print("STEP transcript \(blk.detectedAgentName ?? "") hint \(hint?.agent ?? "-") \(String(format: "%.0f", hintMs)) ms, first \(String(format: "%.0f", (again0 - s) * 1000)) ms, again \(String(format: "%.0f", (CFAbsoluteTimeGetCurrent() - again0) * 1000)) ms, turns \(ex.transcript.turns.count)")
            _ = DeckLocalTrackAReader.contextUsage(transcript: ex.transcript)
            let size = (try? FileManager.default.attributesOfItem(atPath: ex.transcript.source_path ?? "")[.size] as? Int) ?? 0
            transcriptTimes.append((blk.detectedAgentName ?? blk.program_name, (CFAbsoluteTimeGetCurrent() - s) * 1000, size))
        }
        for (name, time, size) in transcriptTimes.sorted(by: { $0.1 > $1.1 }).prefix(8) {
            print("STEP extractTranscript \(name) log \(size / 1024) KB: \(String(format: "%.0f", time)) ms")
        }

        for cwd in (ProcessInfo.processInfo.environment["FUGUE_DECK_SCAN_CWDS"]?.split(separator: ":").map(String.init) ?? [FileManager.default.currentDirectoryPath, NSHomeDirectory()]) {
            t = CFAbsoluteTimeGetCurrent()
            let cmds = DeckComposerCommandCatalog.scanClaudeCustomCommands(cwd: cwd, home: NSHomeDirectory())
            print("STEP scanClaudeCustomCommands \(cwd) (\(cmds.count)): \(ms(t))")
        }

        t = CFAbsoluteTimeGetCurrent()
        let installed = DeckStore.findInstalledAgents()
        print("STEP findInstalledAgents (\(installed?.count ?? -1)): \(ms(t))")

        for agent in DeckAgentPreset.allCases {
            t = CFAbsoluteTimeGetCurrent()
            let models = await DeckModelCatalog.discover(agent: agent)
            print("STEP discover models \(agent) (\(models.count)): \(ms(t))")
        }

        for provider in DeckAppServerProvider.allCases {
            guard let exe = provider.resolveExecutablePath() else { continue }
            t = CFAbsoluteTimeGetCurrent()
            let client = DeckAppServerClient(provider: provider, executablePath: exe)
            do {
                try await client.startAndInitialize()
                print("STEP app-server \(provider) start+initialize: \(ms(t))")
                let t2 = CFAbsoluteTimeGetCurrent()
                async let models = client.listModels()
                async let threads = client.listThreads(limit: 40)
                let (m, th) = try await (models, threads)
                print("STEP app-server \(provider) models \(m.count) + threads \(th.count): \(ms(t2))")
            } catch {
                print("STEP app-server \(provider) failed \(error): \(ms(t))")
            }
            client.stop()
        }
    }

    /// The whole window, as the app shows it: the real store and `DeckRootView` in an offscreen
    /// window, timed from the store's creation until the selected conversation is revealed
    /// (its cover lifted, from the scroll trace), with the main thread's stalls on the way.
    func testColdStartWindow() async throws {
        try XCTSkipUnless(enabled, "set FUGUE_DECK_COLD_START_PROBE=1")
        guard let tracePath = ProcessInfo.processInfo.environment["FUGUE_DECK_SCROLL_TRACE"] else {
            throw XCTSkip("set FUGUE_DECK_SCROLL_TRACE=<file> too")
        }
        if let wait = ProcessInfo.processInfo.environment["FUGUE_DECK_PROBE_WAIT"].flatMap(Double.init) {
            // Time to attach `sample` before the store is made.
            try await Task.sleep(nanoseconds: UInt64(wait * 1e9))
        }
        DeckScrollTrace.log("probeStart")
        let traceStartLines = ((try? String(contentsOfFile: tracePath, encoding: .utf8)) ?? "").split(separator: "\n").count
        let t0 = CFAbsoluteTimeGetCurrent()
        let store = DeckStore()
        // `FUGUE_DECK_PERF_HIDE=sidebar,inspector` attributes the cost to a part of the window.
        let hidden = ProcessInfo.processInfo.environment["FUGUE_DECK_PERF_HIDE"] ?? ""
        if hidden.contains("sidebar") { store.sidebarVisible = false }
        if hidden.contains("inspector") { store.inspectorVisible = false }
        let size = NSSize(width: 1380, height: 860)
        let hosting = NSHostingView(
            rootView: DeckRootView(store: store, palette: .light, onNewThread: { _, _, _ in }, onAddRemoteHost: {})
                .frame(width: size.width, height: size.height)
        )
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        window.setFrameOrigin(NSPoint(x: -30000, y: -30000))
        window.orderFrontRegardless()
        defer { window.orderOut(nil); window.contentView = nil; store.shutdownAllTransports() }
        let firstFrameMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000

        var milestones: [String: Double] = [:]
        var stalls: [(at: Double, ms: Double)] = []
        var last = CFAbsoluteTimeGetCurrent()
        while CFAbsoluteTimeGetCurrent() < t0 + 12 {
            try await Task.sleep(nanoseconds: 5_000_000)
            let now = CFAbsoluteTimeGetCurrent()
            let gap = (now - last) * 1000 - 5
            if gap > 30 { stalls.append(((last - t0) * 1000, gap)) }
            last = now
            let at = (now - t0) * 1000
            func mark(_ name: String, _ cond: Bool) { if cond, milestones[name] == nil { milestones[name] = at } }
            mark("sidebar (local sessions listed)", store.hosts.first(where: \.config.isLocal)?.sessions.isEmpty == false)
            mark("thread selected", store.selectedBlock != nil || store.selectedAppServerThread != nil)
            mark("transcript in store", store.activeTranscript != nil)
            mark("installed agents known", store.installedLocalAgents != nil)
            mark("git status", store.activeGitStatus != .empty)
            mark("workspace listing", !store.workspaceListing.entries.isEmpty)
            mark("raw terminal", !store.activeRawTerminal.isEmpty)
            for provider in DeckAppServerProvider.allCases {
                mark("\(provider) threads listed", store.appServerRuntimes.contains { $0.provider == provider && !$0.threads.isEmpty })
            }
            for agent in DeckAgentPreset.allCases {
                mark("\(agent) models", store.discoveredModelsByAgent[agent] != nil)
            }
            if milestones["conversation revealed"] == nil,
               let text = try? String(contentsOfFile: tracePath, encoding: .utf8),
               text.split(separator: "\n").dropFirst(traceStartLines).contains(where: { $0.contains(" reveal local-mac") || $0.contains(" reveal appserver") }) {
                milestones["conversation revealed"] = at
            }
        }
        let diffLines = store.parsedDiffFiles.reduce(0) { $0 + $1.hunks.reduce(0) { $0 + $1.lines.count } }
        print("WINDOW workspace \(store.activeThreadCwd): \(store.parsedDiffFiles.count) changed files, \(diffLines) diff lines")
        print("WINDOW first frame (store + view + orderFront): \(String(format: "%.0f", firstFrameMs)) ms")
        for (name, at) in milestones.sorted(by: { $0.value < $1.value }) {
            print("WINDOW \(name): \(String(format: "%.0f", at)) ms")
        }
        for stall in stalls {
            print("WINDOW stall at \(String(format: "%.0f", stall.at)) ms: \(String(format: "%.0f", stall.ms)) ms")
        }
    }

    /// The first read of every agent tab's conversation, as at launch, for `sample` to attach to.
    func testColdTranscriptReads() async throws {
        try XCTSkipUnless(enabled, "set FUGUE_DECK_COLD_START_PROBE=1")
        let server = DeckServerClient(host: .localMac)
        try await server.connect()
        defer { server.disconnect() }
        var work: [(DeckBlockSnapshot, String)] = []
        for blk in try await server.fetchState().sessions.flatMap(\.windows).flatMap(\.blocks) where blk.isActiveAgent {
            work.append((blk, (try? await server.captureBlockPlain(blockID: blk.block_id)) ?? ""))
        }
        if let wait = ProcessInfo.processInfo.environment["FUGUE_DECK_PROBE_WAIT"].flatMap(Double.init) {
            try await Task.sleep(nanoseconds: UInt64(wait * 1e9))
        }
        let t = CFAbsoluteTimeGetCurrent()
        let cpu0 = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        for (blk, plain) in work {
            let s = CFAbsoluteTimeGetCurrent()
            let ex = DeckLocalTrackAReader.extractTranscript(block: blk, capturedPlain: plain)
            print("READ \(blk.detectedAgentName ?? "") \(ex.transcript.turns.count) turns: \(ms(s))")
        }
        let cpuMs = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpu0) / 1e6
        print("READ all \(work.count): \(ms(t)), CPU \(String(format: "%.0f", cpuMs)) ms")
    }

    /// Writes every Claude Code log's parsed turns (the newest logs on this Mac) to
    /// `FUGUE_DECK_PARSE_DUMP`, to compare the parser's output before and after a change.
    func testDumpClaudeParses() throws {
        try XCTSkipUnless(enabled, "set FUGUE_DECK_COLD_START_PROBE=1")
        guard let out = ProcessInfo.processInfo.environment["FUGUE_DECK_PARSE_DUMP"] else { throw XCTSkip("set FUGUE_DECK_PARSE_DUMP") }
        let root = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".claude/projects")
        var logs: [(URL, Date)] = []
        for dir in (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
            for file in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            where file.pathExtension == "jsonl" {
                logs.append((file, (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast))
            }
        }
        // Old logs only: a log being written changes between the two runs.
        let cutoff = Date().addingTimeInterval(-3600)
        let picked = logs.filter { $0.1 < cutoff }.sorted { $0.1 > $1.1 }.prefix(40).map(\.0).sorted { $0.path < $1.path }
        var text = ""
        var total = 0.0
        for url in picked {
            let t = CFAbsoluteTimeGetCurrent()
            let turns = DeckLocalTrackAReader.parseClaudeTranscript(at: url) ?? []
            total += CFAbsoluteTimeGetCurrent() - t
            text += "== \(url.lastPathComponent) \(turns.count)\n"
            for turn in turns { text += String(describing: turn) + "\n" }
        }
        try text.write(toFile: out, atomically: true, encoding: .utf8)
        print("PARSE \(picked.count) logs: \(String(format: "%.0f", total * 1000)) ms")
    }

    /// Each step of finding a Codex / TRAE tab's conversation, twice (the second read is what
    /// every refresh of the open tab costs).
    func testCodexTabLookups() async throws {
        try XCTSkipUnless(enabled, "set FUGUE_DECK_COLD_START_PROBE=1")
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let server = DeckServerClient(host: .localMac)
        try await server.connect()
        defer { server.disconnect() }
        do {
            for blk in try await server.fetchState().sessions.flatMap(\.windows).flatMap(\.blocks)
            where blk.detectedAgentName == "Codex" || blk.detectedAgentName == "TRAE" {
                let agent = blk.detectedAgentName == "TRAE" ? "traex" : "codex"
                let dataDir = DeckLocalTrackAReader.codexDataDir(agent: agent, homeDir: home)
                for pass in 1...2 {
                    var t = CFAbsoluteTimeGetCurrent()
                    let pids = DeckLocalTrackAReader.codexProcessIDs(block: blk)
                    var line = "CODEX \(agent) \(blk.title.prefix(20)) pass \(pass): pids \(pids) \(ms(t))"
                    for pid in pids {
                        t = CFAbsoluteTimeGetCurrent()
                        let thread = DeckLocalTrackAReader.codexServerLogThread(dataDir: dataDir, pid: pid)
                        line += ", log thread \(thread ?? "nil") \(ms(t))"
                    }
                    t = CFAbsoluteTimeGetCurrent()
                    let fallback = DeckLocalTrackAReader.codexRolloutFallback(block: blk, agent: agent, homeDir: home)
                    line += ", fallback \(fallback == nil ? "nil" : "found") \(ms(t))"
                    t = CFAbsoluteTimeGetCurrent()
                    let conversation = DeckLocalTrackAReader.codexConversation(block: blk, agent: agent, homeDir: home)
                    line += ", total \(conversation == .unknown ? "unknown" : "found") \(ms(t))"
                    print(line)
                }
            }
        }
    }
}
