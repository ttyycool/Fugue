import Darwin
import Foundation
import XCTest
@testable import Fugue
import FugueTestDefaults

/// The app talks to fugue-server for its whole lifetime: an RPC every few seconds (server status,
/// state refreshes) and an event frame for every change. Whatever one such cycle leaves behind
/// accumulates for hours, so these tests drive many cycles against a scratch server and check
/// that the process's live heap does not grow with them.
final class ServerClientMemoryTests: XCTestCase {
    private func runLoop(until timeout: TimeInterval, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    private func resolveServerBinaryForTest() -> String? {
        for path in [TestServerBinary.url(.debug).path, TestServerBinary.url(.release).path] {
            if FileManager.default.isExecutableFile(atPath: path) { return path }
        }
        return nil
    }

    /// Bytes of live malloc allocations in every zone of this process.
    private func liveHeapBytes() -> Int {
        var stats = malloc_statistics_t()
        malloc_zone_statistics(nil, &stats)
        return Int(stats.size_in_use)
    }

    private struct ScratchServer {
        let process: Process
        let stateDir: URL

        func stop() {
            if process.isRunning {
                process.terminate()
                process.waitUntilExit()
            }
            try? FileManager.default.removeItem(at: stateDir)
        }
    }

    private func startScratchServer(_ bin: String) throws -> ScratchServer {
        let stateDir = URL(fileURLWithPath: "/tmp/fg-mem-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(
            at: stateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bin)
        proc.arguments = [
            "--state-dir", stateDir.path,
            "--socket", stateDir.appendingPathComponent("server.sock").path,
            "--control-socket", stateDir.appendingPathComponent("control.sock").path,
            "--http-bind", "127.0.0.1:0",
        ]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        return ScratchServer(process: proc, stateDir: stateDir)
    }

    /// Live heap growth per cycle over `cycles` runs of `body`, after a warm-up. Each run has
    /// its own autorelease pool, as each main run loop pass has in the app, so what remains is
    /// what the client's own threads keep.
    private func heapGrowthPerCycle(cycles: Int, settle: () -> Void, _ body: (Int) throws -> Void) rethrows -> Double {
        for i in 0..<100 { try autoreleasepool { try body(i) } }
        settle()
        let before = liveHeapBytes()
        for i in 0..<cycles { try autoreleasepool { try body(i) } }
        settle()
        let after = liveHeapBytes()
        return Double(after - before) / Double(cycles)
    }

    /// Every RPC response arrives on the client's read thread, which parses it with
    /// JSONSerialization. Without an autorelease pool per frame, the parsed response, the
    /// JSON writer that re-encodes its result and the result bytes all stayed alive until the
    /// connection closed: ~43 KB per `server.info` + `server.state` pair with 15 terminals.
    func testRPCRepliesDoNotAccumulateOnTheReadThread() throws {
        guard let bin = resolveServerBinaryForTest() else { throw XCTSkip("fugue-server binary not built yet") }
        let server = try startScratchServer(bin)
        defer { server.stop() }
        let client = FugueServerClient(stateDirectory: server.stateDir)
        XCTAssertTrue(runLoop(until: 5.0) { client.tryConnect() })
        defer { client.disconnect() }

        // A few terminals so `server.state` replies have the size they have in real use.
        let session = try client.createSession(label: "mem", cwd: "/tmp", command: ["/bin/cat"], cols: 80, rows: 24)
        for i in 0..<14 {
            _ = try client.newWindow(sessionID: session.session_id, label: "w\(i)", cwd: "/tmp",
                                     command: ["/bin/cat"], focus: false, cols: 80, rows: 24)
        }
        let replyBytes = try client.callRaw(method: "server.state").count

        let cycles = 2_000
        let perCycle = try heapGrowthPerCycle(cycles: cycles, settle: { _ = runLoop(until: 0.3) { false } }) { _ in
            _ = try client.fetchServerInfo(timeout: 5)
            _ = try client.fetchState()
        }
        print("[memory] server.state reply \(replyBytes) B; heap growth \(Int(perCycle)) B per server.info+server.state cycle")
        XCTAssertLessThan(perCycle, 512, "RPC replies leave \(Int(perCycle)) bytes live each")
    }

    /// Event frames (state changes, activity) are parsed on the same read thread.
    func testEventFramesDoNotAccumulateOnTheReadThread() throws {
        guard let bin = resolveServerBinaryForTest() else { throw XCTSkip("fugue-server binary not built yet") }
        let server = try startScratchServer(bin)
        defer { server.stop() }
        let client = FugueServerClient(stateDirectory: server.stateDir)
        let observer = FugueServerClient(stateDirectory: server.stateDir)
        XCTAssertTrue(runLoop(until: 5.0) { client.tryConnect() })
        XCTAssertTrue(observer.tryConnect())
        defer {
            client.disconnect()
            observer.disconnect()
        }
        var seen = 0
        _ = observer.addEventHandler { _, _ in seen += 1 }

        let session = try client.createSession(label: "mem", cwd: "/tmp", command: ["/bin/cat"], cols: 80, rows: 24)
        let window = try client.newWindow(sessionID: session.session_id, label: "w", cwd: "/tmp",
                                          command: ["/bin/cat"], focus: false, cols: 80, rows: 24)
        _ = runLoop(until: 1.0) { seen > 0 }

        let cycles = 2_000
        let perCycle = try heapGrowthPerCycle(cycles: cycles, settle: { _ = runLoop(until: 0.5) { false } }) { i in
            // A label change is a window meta event every connected client receives.
            _ = try client.callRaw(method: "window.rename",
                                   params: ["window_id": window.window_id, "label": "label-\(i)"])
            if i % 50 == 0 { _ = runLoop(until: 0.01) { false } }
        }
        print("[memory] \(seen) events seen; heap growth \(Int(perCycle)) B per event cycle")
        XCTAssertGreaterThan(seen, cycles / 2, "the observer should have received the label events")
        XCTAssertLessThan(perCycle, 512, "event frames leave \(Int(perCycle)) bytes live each")
    }
}
