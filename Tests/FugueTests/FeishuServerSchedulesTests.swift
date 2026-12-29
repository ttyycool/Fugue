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
        let coordinator = makeCoordinator()
        // Made by the app's own engine, before it meets a server that runs schedules.
        let local = try coordinator.addScheduledTask(
            name: "Morning brief",
            trigger: .cron(expression: "0 9 * * 1-5", timeZoneID: "Asia/Shanghai"),
            workingDirectory: "~",
            prompt: "Summarise yesterday's commits",
            target: .direct
        )
        XCTAssertFalse(coordinator.serverRunsSchedules)

        let client = try startServer()
        defer { client.disconnect() }
        FugueServerRuntime.shared = client
        XCTAssertTrue(coordinator.serverRunsSchedules)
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

    func testEditsInServerModeGoToTheServer() throws {
        let coordinator = makeCoordinator()
        let client = try startServer()
        defer { client.disconnect() }
        FugueServerRuntime.shared = client
        coordinator.attachServerSchedules(client: client)
        XCTAssertTrue(runLoop(until: 5) { coordinator.lastServerScheduleRevision != nil })

        let added = try coordinator.addScheduledTask(
            name: "Nightly tests",
            trigger: .interval(minutes: 90),
            agent: .codex,
            workingDirectory: "/tmp",
            prompt: "Run the suite",
            target: .direct,
            deliveryMode: .notifyOnly
        )
        XCTAssertEqual(try client.feishuScheduleState().tasks.map(\.id), [added.id])
        XCTAssertEqual(coordinator.scheduledTasks.map(\.name), ["Nightly tests"])

        var patch = FeishuScheduledTaskPatch()
        patch.name = "Nightly suite"
        patch.precondition = .set(script: "exit 0", enabled: true)
        patch.tabIdleCloseHours = .set(2)
        let updated = try coordinator.updateScheduledTask(idOrName: added.id, patch: patch)
        XCTAssertEqual(updated.name, "Nightly suite")
        XCTAssertEqual(updated.precondition, FeishuSchedulePrecondition(script: "exit 0", enabled: true))
        XCTAssertEqual(updated.tabIdleCloseHours, 2)
        XCTAssertEqual(try client.feishuScheduleState().tasks.first?.name, "Nightly suite")

        XCTAssertEqual(coordinator.setScheduledTaskPaused(true, idOrName: "Nightly suite")?.state, .paused)
        XCTAssertEqual(try client.feishuScheduleState().tasks.first?.state, .paused)
        XCTAssertEqual(coordinator.findScheduledTask(matching: added.id)?.state, .paused, "the mirror follows")

        // A refusal comes back with the server's message.
        XCTAssertThrowsError(try coordinator.addScheduledTask(
            name: "Bad",
            trigger: .cron(expression: "not a cron", timeZoneID: nil),
            prompt: "x"
        ))

        XCTAssertEqual(coordinator.deleteScheduledTask(idOrName: added.id)?.id, added.id)
        XCTAssertTrue(try client.feishuScheduleState().tasks.isEmpty)
        XCTAssertTrue(coordinator.scheduledTasks.isEmpty)
    }

    func testScheduleControlCommandsAreAnsweredByTheServer() async throws {
        let coordinator = makeCoordinator()
        let client = try startServer()
        defer { client.disconnect() }
        FugueServerRuntime.shared = client
        _ = try client.feishuScheduleAdd(
            name: "Weekly report",
            trigger: .cron(expression: "0 17 * * 5", timeZoneID: "Asia/Shanghai"),
            calendarID: nil,
            calendarDayType: .workday,
            agent: .claude,
            model: nil,
            effort: nil,
            workingDirectory: "~",
            prompt: "Write the weekly report",
            targetChatID: nil,
            target: .direct,
            deliveryMode: .launchAgent,
            titleTemplate: nil,
            precondition: nil,
            silent: false,
            missedAlert: true,
            tabIdleCloseHours: nil
        )
        let list = try await LocalControlRouter.dispatchFeishuControl(subcommand: "schedule.list", args: [:], bridge: coordinator)()
        let tasks = try XCTUnwrap(list["tasks"] as? [[String: Any]])
        XCTAssertEqual(tasks.map { $0["name"] as? String }, ["Weekly report"])
        XCTAssertEqual(tasks.first?["time_zone"] as? String, "Asia/Shanghai")

        do {
            _ = try await LocalControlRouter.dispatchFeishuControl(subcommand: "schedule.show", args: ["id": "nothing-like-it"], bridge: coordinator)()
            XCTFail("an unknown task must be refused")
        } catch let failure as LocalControlFailure {
            XCTAssertEqual(failure.code, .notFound)
        }
    }

    func testWithoutTheSchedulerFeatureTheAppRunsItsOwnEngine() throws {
        let coordinator = makeCoordinator()
        let client = FugueServerClient(stateDirectory: URL(fileURLWithPath: "/tmp/fg-fsch-none-\(UUID().uuidString.prefix(8))"))
        FugueServerRuntime.shared = client
        XCTAssertNil(coordinator.serverScheduleClient, "a server that is not connected runs no schedules")
        let task = try coordinator.addScheduledTask(name: "Local", trigger: .interval(minutes: 30), prompt: "x")
        XCTAssertEqual(coordinator.scheduleEngine.tasks.map(\.id), [task.id], "the app's engine keeps it")
    }

    func testServerOwnedPanesNeverGetAnAppTopic() {
        let coordinator = makeCoordinator()
        XCTAssertFalse(coordinator.isServerOwnedPane(UUID()), "nothing is server-owned before the server says so")
    }
}
