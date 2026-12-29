import AppKit
import Darwin
import Foundation
import XCTest
@testable import Fugue
import FugueTestDefaults

/// What a change on fugue-server costs the Terminal app until its model shows it: CPU of the
/// whole process, allocations of every thread and latency, against a scratch server with 40 tabs
/// in four sessions, each session attached to a `WorkspaceModel` as the app attaches them.
///
/// `FUGUE_EVENT_COST_REPORT=<file>` appends the numbers; `FUGUE_EVENT_COST_ROUNDS=<n>` runs more
/// rounds.
final class ServerEventCostTests: XCTestCase {
    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
    }

    private static func report(_ line: String) {
        print("[event-cost] \(line)")
        guard let path = ProcessInfo.processInfo.environment["FUGUE_EVENT_COST_REPORT"], !path.isEmpty else { return }
        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile()
            handle.write(Data((line + "\n").utf8))
            try? handle.close()
        } else {
            FileManager.default.createFile(atPath: path, contents: Data((line + "\n").utf8))
        }
    }

    private static var rounds: Int { Int(ProcessInfo.processInfo.environment["FUGUE_EVENT_COST_ROUNDS"] ?? "") ?? 30 }

    private static func processCPU() -> TimeInterval {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func seconds(_ t: timeval) -> TimeInterval { TimeInterval(t.tv_sec) + TimeInterval(t.tv_usec) / 1_000_000 }
        return seconds(usage.ru_utime) + seconds(usage.ru_stime)
    }

    private func runLoop(until timeout: TimeInterval, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005))
        }
        return condition()
    }

    private struct Scratch {
        let process: Process
        let dir: URL
        func stop() {
            if process.isRunning { process.terminate(); process.waitUntilExit() }
            try? FileManager.default.removeItem(at: dir)
        }
    }

    private func startServer() throws -> Scratch {
        let bin = TestServerBinary.url(.debug).path
        guard FileManager.default.isExecutableFile(atPath: bin) else { throw XCTSkip("fugue-server binary not built yet") }
        let dir = URL(fileURLWithPath: "/tmp/fg-ec-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bin)
        proc.arguments = ["--state-dir", dir.path, "--socket", dir.appendingPathComponent("server.sock").path,
                          "--control-socket", dir.appendingPathComponent("control.sock").path,
                          "--http-bind", "127.0.0.1:0", "--relay", "none"]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        return Scratch(process: proc, dir: dir)
    }

    private struct Samples {
        var cpu: [Double] = []
        var latency: [Double] = []
        var allocations = 0
        var bytes = 0

        func line(_ name: String) -> String {
            func median(_ v: [Double]) -> Double { v.isEmpty ? 0 : v.sorted()[v.count / 2] }
            let n = Double(max(cpu.count, 1))
            return String(format: "%@ n=%d cpu_median=%.2fms cpu_mean=%.2fms latency_median=%.1fms latency_max=%.0fms allocs_per_op=%.0f bytes_per_op=%.0f",
                          name, cpu.count, median(cpu), cpu.reduce(0, +) / n, median(latency), latency.max() ?? 0,
                          Double(allocations) / n, Double(bytes) / n)
        }
    }

    /// Runs `change` and the run loop until `shown`, adding its CPU, allocations and latency.
    private func measure(_ samples: inout Samples, wait: TimeInterval = 5, _ change: () throws -> Void,
                         until shown: () -> Bool) rethrows -> Bool {
        _ = runLoop(until: 0.15) { false }
        var ok = false
        let (_, count) = try AllocationCounter.measure {
            let cpuStart = Self.processCPU()
            let start = Date()
            try change()
            ok = runLoop(until: wait, condition: shown)
            samples.latency.append(Date().timeIntervalSince(start) * 1000)
            samples.cpu.append((Self.processCPU() - cpuStart) * 1000)
        }
        samples.allocations += count.allocations
        samples.bytes += count.bytes
        return ok
    }

    /// A tab renamed by another client (`window.label_changed`), a terminal's new title
    /// (`block.meta_changed` and the pane's meta frame) and a terminal's activity
    /// (`block.activity_changed`), each until the model shows it.
    func testCostAndLatencyOfAServerChangeReachingTheModel() throws {
        let server = try startServer()
        defer { server.stop() }
        let client = FugueServerClient(stateDirectory: server.dir)
        XCTAssertTrue(runLoop(until: 5) { client.tryConnect() })
        defer { client.disconnect() }
        XCTAssertTrue(runLoop(until: 3) { client.features != nil })
        let other = FugueServerClient(stateDirectory: server.dir)
        XCTAssertTrue(runLoop(until: 5) { other.tryConnect() })
        defer { other.disconnect() }

        var sessions: [ServerSessionSnapshotDTO] = []
        for s in 0..<4 {
            sessions.append(try client.createSession(label: "cost-\(s)", cwd: "/tmp", command: rawInputCommand(["/bin/cat"]), cols: 80, rows: 24))
        }
        for t in 4..<40 {
            _ = try client.newWindow(sessionID: sessions[t % 4].session_id, label: "tab-\(t)", cwd: "/tmp", command: rawInputCommand(["/bin/cat"]),
                                     focus: false, cols: 80, rows: 24)
        }
        let state = try client.fetchState()
        let suite = TestDefaults.name("fugue-event-cost-\(UUID().uuidString)")
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var models: [WorkspaceModel] = []
        for session in state.sessions {
            let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false, sessionStore: WorkspaceSessionStore(),
                                       controlID: session.uuid, serverClient: client)
            model.attachToServerSession(session, client: client)
            models.append(model)
        }
        defer { models.forEach { $0.detachAll() } }
        let settingsToken = client.addSettingsChangedHandler { _ in }
        defer { client.removeEventHandler(settingsToken) }
        // Which events each kind of change brings (printed with the numbers).
        var heard: [String: Int] = [:]
        let tally = client.addEventHandler { event, _ in heard[event.event, default: 0] += 1 }
        defer { client.removeEventHandler(tally) }
        func events() -> String {
            defer { heard.removeAll() }
            return heard.sorted { $0.key < $1.key }.map { "\($0.key)x\($0.value)" }.joined(separator: " ")
        }
        XCTAssertEqual(models.reduce(0) { $0 + $1.tabs.count }, 40)
        XCTAssertTrue(runLoop(until: 10) { models.allSatisfy { $0.panes.values.allSatisfy { $0.usesServerActivity } } })
        _ = runLoop(until: 1) { false }
        _ = events()
        let rounds = Self.rounds

        var idle = Samples()
        for _ in 0..<rounds {
            _ = measure(&idle, wait: 0.13, {}, until: { false })
        }
        Self.report(idle.line("idle-130ms") + " events: " + events())

        var renames = Samples()
        for round in 0..<rounds {
            let model = models[round % models.count]
            let tab = model.tabs[(round / models.count) % model.tabs.count]
            let label = "renamed-\(round)-\(Int.random(in: 1000..<9999))"
            let shown = try measure(&renames, {
                _ = try other.callRaw(method: "window.rename", params: ["window_id": "window:" + tab.id.uuidString, "label": label])
            }, until: { model.tabs.first { $0.id == tab.id }?.label == label })
            XCTAssertTrue(shown, "round \(round): the label never reached the model")
        }
        Self.report(renames.line("rename-to-model") + " events: " + events())

        var titles = Samples()
        for round in 0..<rounds {
            let model = models[round % models.count]
            let pane = try XCTUnwrap(model.panes[model.tabs[(round / models.count) % model.tabs.count].paneIDs.first ?? UUID()])
            let title = "Title \(round) \(Int.random(in: 100_000..<999_999))"
            let shown = measure(&titles, {
                pane.send(Data("\u{1b}]0;\(title)\u{7}\n".utf8))
            }, until: { pane.title == title })
            XCTAssertTrue(shown, "round \(round): the title never reached the pane (\(pane.title))")
        }
        Self.report(titles.line("title-to-pane") + " events: " + events())

        var activity = Samples()
        for round in 0..<rounds {
            let model = models[round % models.count]
            let pane = try XCTUnwrap(model.panes[model.tabs[(round / models.count) % model.tabs.count].paneIDs.first ?? UUID()])
            let phase = pane.serverActivity?.phase == "working" ? "idle" : "working"
            let shown = measure(&activity, {
                pane.send(Data("\u{1b}]7501;state=\(phase):app=claude-code\u{7}\n".utf8))
            }, until: { pane.serverActivity?.phase == phase })
            XCTAssertTrue(shown, "round \(round): the activity never reached the pane")
        }
        Self.report(activity.line("activity-to-pane") + " events: " + events())
    }
}
