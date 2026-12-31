import Foundation
import XCTest
@testable import Fugue
@testable import FugueControlProtocol
import FugueTestDefaults

/// Scheduled tasks run by fugue-server (`feishu_schedules.v1`): the app hands the server its own
/// tasks once, then shows the server's and sends every edit there; `fugue feishu schedule.*` is
/// answered by the server; without such a server the app's own engine runs them as before.
/// Runs a scratch `fugue-server` (`server/target/debug`) in its own state directory, with the
/// Feishu bridge off on the server so nothing reaches Feishu.
@MainActor
final class FeishuServerSchedulesTests: XCTestCase {
    private var proc: Process?
    private var stateDir: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var previousRuntime: FugueServerClient?

    override func setUp() async throws {
        try await super.setUp()
        suiteName = TestDefaults.name("fugue-feishu-server-schedules-" + UUID().uuidString)
        defaults = TestDefaults.suite(suiteName)
        previousRuntime = FugueServerRuntime.shared
    }

    override func tearDown() async throws {
        FugueServerRuntime.shared = previousRuntime
        if let proc, proc.isRunning {
            proc.terminate()
            proc.waitUntilExit()
        }
        if let stateDir { try? FileManager.default.removeItem(at: stateDir) }
        if let suiteName { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        try await super.tearDown()
    }

    private func serverBinary() -> URL? {
        let debug = TestServerBinary.url(.debug)
        return FileManager.default.isExecutableFile(atPath: debug.path) ? debug : nil
    }

    private func runLoop(until timeout: TimeInterval, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    private func startServer() throws -> FugueServerClient {
        guard let bin = serverBinary() else {
            throw XCTSkip("fugue-server is not built (cargo build -p fugue-server)")
        }
        stateDir = URL(fileURLWithPath: "/tmp/fg-fsch-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = bin
        p.arguments = ["--state-dir", stateDir.path, "--http-bind", "none"]
        var env = ProcessInfo.processInfo.environment
        env["FUGUE_REMOTES_FILE"] = stateDir.appendingPathComponent("remotes.json").path
        p.environment = env
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        proc = p
        let sock = stateDir.appendingPathComponent("server.sock").path
        XCTAssertTrue(runLoop(until: 8) { FileManager.default.fileExists(atPath: sock) }, "fugue-server did not start")
        let client = FugueServerClient(stateDirectory: stateDir)
        XCTAssertTrue(runLoop(until: 4) { client.tryConnect() })
        XCTAssertTrue(runLoop(until: 4) { client.features != nil }, "the server did not say what it supports")
        return client
    }

    /// A coordinator with the bridge configured but off, so neither side contacts Feishu.
    private func makeCoordinator() -> FeishuBridgeCoordinator {
        let coordinator = FeishuBridgeCoordinator(defaults: defaults, messaging: MockFeishuMessaging())
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: false,
            appID: "cli_test_app",
            appSecret: "sec_schedules",
            targetID: "ou_7d8a6e6df7621556ce0d21922b676706",
            receiveIDType: .openID,
            ownerOpenID: "ou_7d8a6e6df7621556ce0d21922b676706"
        ))
        return coordinator
    }

    func testTheServerAdvertisesTheScheduler() throws {
        let client = try startServer()
        defer { client.disconnect() }
        XCTAssertTrue(client.supportsFeishuSchedules)
    }

    func testTheAppHandsItsTasksToTheServerOnceAndThenShowsTheServers() throws {
        // Kept by an earlier version of the app, before it met a server that runs schedules.
        let local = FeishuScheduledTask(
            id: "morning-brief",
            name: "Morning brief",
            trigger: .cron(expression: "0 9 * * 1-5", timeZoneID: "Asia/Shanghai"),
            workingDirectory: "~",
            prompt: "Summarise yesterday's commits",
            target: .direct
        )
        try seedAppSchedules([local], in: defaults)
        let coordinator = makeCoordinator()
        XCTAssertNil(coordinator.serverScheduleClient)
        XCTAssertEqual(coordinator.scheduledTasks.map(\.id), [local.id])

        let client = try startServer()
        defer { client.disconnect() }
        FugueServerRuntime.shared = client
        XCTAssertNotNil(coordinator.serverScheduleClient)
        coordinator.attachServerSchedules(client: client)
        XCTAssertTrue(runLoop(until: 5) { coordinator.lastServerScheduleRevision != nil })
        XCTAssertTrue(defaults.bool(forKey: FeishuBridgeCoordinator.schedulesHandedToServerDefaultsKey))

        let state = try client.feishuScheduleState()
        XCTAssertEqual(state.tasks.map(\.id), [local.id], "the server took the app's task with its id")
        XCTAssertEqual(state.tasks.first?.trigger, .cron(expression: "0 9 * * 1-5", timeZoneID: "Asia/Shanghai"))
        XCTAssertEqual(state.tasks.first?.prompt, "Summarise yesterday's commits")
        XCTAssertNotNil(state.tasks.first?.nextRunAt, "the server fills in the next run")
        XCTAssertEqual(coordinator.scheduledTasks.map(\.id), [local.id])

        // A second attach (a reconnect) hands nothing over again; the server's tasks stay.
        let reply = try client.feishuScheduleImport(coordinator.makeScheduleImportPayload(client: client))
        XCTAssertEqual(reply["imported"] as? Bool, false)
    }

    func testScheduleControlCommandsAreAnsweredByTheServer() async throws {
        let coordinator = makeCoordinator()
        let client = try startServer()
        defer { client.disconnect() }
        FugueServerRuntime.shared = client
        func control(_ subcommand: String, _ args: [String: Any] = [:]) async throws -> [String: Any] {
            try await FeishuBridgeCoordinator.forwardScheduleControl(subcommand: subcommand, args: args, client: client, bridge: coordinator)
        }
        _ = try await control("schedule.add", [
            "name": "Weekly report", "cron": "0 17 * * 5", "time_zone": "Asia/Shanghai", "prompt": "Write the weekly report", "target": "dm",
        ])
        let list = try await control("schedule.list")
        let tasks = try XCTUnwrap(list["tasks"] as? [[String: Any]])
        XCTAssertEqual(tasks.map { $0["name"] as? String }, ["Weekly report"])
        XCTAssertEqual(tasks.first?["time_zone"] as? String, "Asia/Shanghai")
        for _ in 0..<250 where coordinator.scheduledTasks.isEmpty { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(coordinator.scheduledTasks.map(\.name), ["Weekly report"], "the app shows what the command made")

        do {
            _ = try await control("schedule.show", ["id": "nothing-like-it"])
            XCTFail("an unknown task must be refused")
        } catch let failure as LocalControlFailure {
            XCTAssertEqual(failure.code, .notFound)
        }
    }

    /// Only enabled tasks of an enabled bridge count when the app asks whether to keep running.
    func testActiveTasksAreCountedOnlyWhileTheBridgeIsOn() throws {
        var paused = FeishuScheduledTask(id: "paused", name: "Paused", trigger: .interval(minutes: 30), workingDirectory: "~", prompt: "x", target: .direct)
        paused.state = .paused
        try seedAppSchedules([
            FeishuScheduledTask(id: "on", name: "On", trigger: .interval(minutes: 30), workingDirectory: "~", prompt: "x", target: .direct),
            paused,
        ], in: defaults)
        let coordinator = makeCoordinator()
        XCTAssertEqual(coordinator.activeScheduledTaskCount, 0, "the bridge is off")
        var on = coordinator.preferences
        on.enabled = true
        coordinator.preferences = on
        XCTAssertEqual(coordinator.activeScheduledTaskCount, 1)
    }

    func testServerOwnedPanesNeverGetAnAppTopic() {
        let coordinator = makeCoordinator()
        XCTAssertFalse(coordinator.isServerOwnedPane(UUID()), "nothing is server-owned before the server says so")
    }
}
