import Darwin
import Foundation
import XCTest
@testable import Fugue
import FugueTestDefaults

/// What one RPC reply costs the Terminal app's server client: CPU and allocations from the
/// reply's frame to the bytes the caller decodes. The client used to parse every reply into
/// Foundation objects and write its `result` back out for the caller to parse again.
///
/// `FUGUE_PARSE_COST_REPORT=<file>` appends the numbers.
final class ServerClientParseCostTests: XCTestCase {
    private func runLoop(until timeout: TimeInterval, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    private func serverBinary() -> String? {
        let path = TestServerBinary.url(.debug).path
        return FileManager.default.isExecutableFile(atPath: path) ? path : nil
    }

    private static func report(_ line: String) {
        print("[parse-cost] \(line)")
        guard let path = ProcessInfo.processInfo.environment["FUGUE_PARSE_COST_REPORT"], !path.isEmpty else { return }
        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile()
            handle.write(Data((line + "\n").utf8))
            try? handle.close()
        } else {
            FileManager.default.createFile(atPath: path, contents: Data((line + "\n").utf8))
        }
    }

    private static func processCPU() -> TimeInterval {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func seconds(_ t: timeval) -> TimeInterval { TimeInterval(t.tv_sec) + TimeInterval(t.tv_usec) / 1_000_000 }
        return seconds(usage.ru_utime) + seconds(usage.ru_stime)
    }

    private struct Scratch {
        let process: Process
        let dir: URL
        func stop() {
            if process.isRunning { process.terminate(); process.waitUntilExit() }
            try? FileManager.default.removeItem(at: dir)
        }
    }

    private func startServer(_ bin: String) throws -> Scratch {
        let dir = URL(fileURLWithPath: "/tmp/fg-pc-\(UUID().uuidString.prefix(8))", isDirectory: true)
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

    /// `server.state` of 40 terminals and `server.info`, read many times: CPU and allocations per
    /// reply, and the bytes the caller gets are the server's `result` as sent.
    func testReplyCost() throws {
        guard let bin = serverBinary() else { throw XCTSkip("fugue-server binary not built yet") }
        let server = try startServer(bin)
        defer { server.stop() }
        let client = FugueServerClient(stateDirectory: server.dir)
        XCTAssertTrue(runLoop(until: 5.0) { client.tryConnect() })
        defer { client.disconnect() }

        let session = try client.createSession(label: "cost", cwd: "/tmp", command: ["/bin/sleep", "3600"], cols: 80, rows: 24)
        for i in 0..<39 {
            _ = try client.newWindow(sessionID: session.session_id, label: "tab-\(i)", cwd: "/tmp",
                                     command: ["/bin/sleep", "3600"], focus: false, cols: 80, rows: 24)
        }
        let raw = try client.callRaw(method: "server.state")
        let state = try client.fetchState()
        XCTAssertEqual(state.sessions.first?.windows.count, 40)
        // The caller's bytes are a JSON object it can decode, the same state.
        XCTAssertEqual(try JSONDecoder().decode(ServerStateSnapshotDTO.self, from: raw).sessions.map(\.session_id),
                       state.sessions.map(\.session_id))

        let calls = Int(ProcessInfo.processInfo.environment["FUGUE_PARSE_COST_CALLS"] ?? "") ?? 400
        for _ in 0..<20 { _ = try autoreleasepool { try client.callRaw(method: "server.state") } }

        func measure(_ name: String, _ body: () throws -> Void) rethrows {
            var cpu: [Double] = []
            let (_, count) = try AllocationCounter.measure {
                for _ in 0..<calls {
                    let start = Self.processCPU()
                    try autoreleasepool { try body() }
                    cpu.append((Self.processCPU() - start) * 1_000_000)
                }
            }
            let sorted = cpu.sorted()
            Self.report(String(format: "%@ reply=%dB calls=%d cpu_median=%.0fus cpu_mean=%.0fus allocs_per_call=%.0f bytes_per_call=%.0f",
                               name, raw.count, calls, sorted[calls / 2], cpu.reduce(0, +) / Double(calls),
                               Double(count.allocations) / Double(calls), Double(count.bytes) / Double(calls)))
        }
        try measure("callRaw(server.state)") { _ = try client.callRaw(method: "server.state") }
        try measure("fetchState()") { _ = try client.fetchState() }
        try measure("fetchServerInfo()") { _ = try client.fetchServerInfo(timeout: 5) }
    }

    /// A failed call still throws the server's message; an unknown method is one.
    func testFailedCallThrowsTheServersMessage() throws {
        guard let bin = serverBinary() else { throw XCTSkip("fugue-server binary not built yet") }
        let server = try startServer(bin)
        defer { server.stop() }
        let client = FugueServerClient(stateDirectory: server.dir)
        XCTAssertTrue(runLoop(until: 5.0) { client.tryConnect() })
        defer { client.disconnect() }
        XCTAssertThrowsError(try client.callRaw(method: "no.such.method")) { error in
            guard case FugueServerError.rpcFailure(let message) = error else { return XCTFail("\(error)") }
            XCTAssertFalse(message.isEmpty)
        }
        // A call whose result is not an object (here `{}`-less results) still gives the caller an object.
        let info = try client.callRaw(method: "server.info")
        XCTAssertEqual(info.first, UInt8(ascii: "{"))
    }
}
