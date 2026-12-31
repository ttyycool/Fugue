import AppKit
import Darwin
import Foundation
import os
import FugueControlProtocol
import XCTest
@testable import Fugue
import FugueTestDefaults

final class FugueCLITests: XCTestCase {
    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
    }

    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = URL(fileURLWithPath: "/tmp/\(prefix)-" + String(UUID().uuidString.prefix(8)), isDirectory: true)
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        return dir
    }

    /// The built `fugue`, copied into a scratch folder of its own that goes with the test; with
    /// `withApp`, in a bundle whose app binary is the one built with these tests.
    private func stagedCLI(withApp: Bool = false) throws -> URL {
        let directory = try makeTempDir("fugue-cli-bin")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let app = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("Fugue")
        guard let cli = try TestCLIBinary.stage(in: directory, gui: withApp ? app : nil) else {
            throw XCTSkip("fugue is not built (cargo build --bin fugue in server/)")
        }
        return cli
    }

    private func runProcess(
        _ executable: URL,
        arguments: [String],
        environment: [String: String]? = nil,
        stdin: Data? = nil,
        timeout: TimeInterval = 10
    ) throws -> (status: Int32, stdout: String, stderr: String) {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        if let environment {
            process.environment = environment
        }
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        if let stdin {
            let inPipe = Pipe()
            process.standardInput = inPipe
            try process.run()
            inPipe.fileHandleForWriting.write(stdin)
            try inPipe.fileHandleForWriting.close()
        } else {
            try process.run()
        }
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning && Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        if process.isRunning {
            process.terminate()
            XCTFail("Process timed out: \(executable.lastPathComponent) \(arguments.joined(separator: " "))")
        }
        process.waitUntilExit()
        let out = String(decoding: outPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let err = String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        return (process.terminationStatus, out, err)
    }

    private func fixture() throws -> (AppDelegate, WorkspaceWindow, TerminalPane) {
        let model = WorkspaceModel(
            cwd: "/tmp",
            defaults: TestDefaults.suite("fugue-cli-test-" + UUID().uuidString)!,
            startShell: false
        )
        model.newTab(command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"]))
        let pane = try XCTUnwrap(model.focusedPane)
        let window = WorkspaceWindow(model: model)
        let delegate = AppDelegate()
        delegate.windows = [window]
        return (delegate, window, pane)
    }

    // MARK: - Protocol DTOs & Validation

    func testControlResponseEnvelopeAndErrorCodeParsing() throws {
        XCTAssertEqual(ControlErrorCode.parse(from: "method_not_found: foo.bar"), .methodNotFound)
        XCTAssertEqual(ControlErrorCode.parse(from: "not_found: block 123"), .notFound)
        XCTAssertEqual(ControlErrorCode.parse(from: "session_not_found: session:abc"), .sessionNotFound)
        XCTAssertEqual(ControlErrorCode.parse(from: "bad_request: missing field"), .badRequest)
        XCTAssertEqual(ControlErrorCode.parse(from: "conflict: pane exited"), .conflict)
        XCTAssertNil(ControlErrorCode.parse(from: "Plain error message"))

        let failure = LocalControlFailure("not_found: block 42")
        XCTAssertEqual(failure.code, .notFound)
        XCTAssertEqual(failure.errorDescription, "not_found: block 42")

        let okJSON = Data(#"{"ok":true,"protocol":1,"version":"0.2.0","build":"999"}"#.utf8)
        let envelope = try ControlResponseEnvelope.decode(okJSON)
        XCTAssertTrue(envelope.ok)
        XCTAssertEqual(envelope.protocol, 1)
        XCTAssertEqual(envelope.fields["version"], .string("0.2.0"))
        XCTAssertEqual(envelope.fields["build"], .string("999"))

        let roundTripped = try ControlResponseEnvelope.decode(JSONEncoder().encode(envelope))
        XCTAssertEqual(roundTripped, envelope)

        let errJSON = Data(#"{"ok":false,"protocol":1,"error":"bad_request: invalid"}"#.utf8)
        XCTAssertThrowsError(try ControlResponseEnvelope.decode(errJSON)) { error in
            XCTAssertEqual((error as? LocalControlFailure)?.code, .badRequest)
        }

        let badProtoJSON = Data(#"{"ok":true,"protocol":99}"#.utf8)
        XCTAssertThrowsError(try ControlResponseEnvelope.decode(badProtoJSON)) { error in
            XCTAssertEqual((error as? LocalControlFailure)?.code, .protocolError)
        }

        let eventJSON = Data(#"{"type":"session_destroyed","payload":{"session_id":"session:123"}}"#.utf8)
        let event = try ControlWireEvent.decode(eventJSON)
        XCTAssertEqual(event.type, "session_destroyed")
        XCTAssertEqual(event.payload["session_id"], .string("session:123"))
    }

    func testAPICatalogMatchesExpectedMethodsAndBlockDescriptors() {
        XCTAssertNotNil(LocalControlAPICatalog.method(named: "session.view"))
        XCTAssertNotNil(LocalControlAPICatalog.method(named: "server.config_reload"))
        XCTAssertNotNil(LocalControlAPICatalog.method(named: "com.superlogical.terminal.format"))
        XCTAssertNil(LocalControlAPICatalog.method(named: "session.does_not_exist"))

        let formatMethod = LocalControlAPICatalog.method(named: "com.superlogical.terminal.format")
        XCTAssertEqual(formatMethod?.args.first?.0, "block_id")
        XCTAssertEqual(LocalControlAPICatalog.methods.count, LocalControlAPI.methods.count)
        XCTAssertEqual(LocalControlAPICatalog.blockMethods.count, LocalControlAPI.blockMethods.count)
    }

    func testUnixLineControlClientHardeningAndCheckedFcntl() throws {
        // Non-private parent directory must be rejected
        let openDir = try makeTempDir("fugue-open-dir")
        defer { try? FileManager.default.removeItem(at: openDir) }
        XCTAssertEqual(chmod(openDir.path, 0o755), 0)
        XCTAssertThrowsError(try UnixLineControlClient.checkParent(openDir.appendingPathComponent("app.sock").path))

        // Invalid fd returns false from checked fcntl helper
        XCTAssertFalse(UnixLineControlClient.setNonBlocking(-1, enabled: true))

        // Valid pipe fd toggles O_NONBLOCK cleanly
        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(pipe(&fds), 0)
        defer { Darwin.close(fds[0]); Darwin.close(fds[1]) }
        XCTAssertTrue(UnixLineControlClient.setNonBlocking(fds[0], enabled: true))
        XCTAssertNotEqual(fcntl(fds[0], F_GETFL) & O_NONBLOCK, 0)
        XCTAssertTrue(UnixLineControlClient.setNonBlocking(fds[0], enabled: false))
        XCTAssertEqual(fcntl(fds[0], F_GETFL) & O_NONBLOCK, 0)
    }

    // MARK: - The `fugue` command against this app

    func testTheCLIAgainstTheAppEndToEnd() throws {
        let cliURL = try stagedCLI(withApp: true)
        // No socket is named here: with a state directory the CLI looks nowhere else for an app.
        let emptyState = try makeTempDir("fugue-cli-state")
        defer { try? FileManager.default.removeItem(at: emptyState) }
        let plain = [
            "PATH": "/usr/bin:/bin",
            "FUGUE_STATE_DIR": emptyState.path,
            "FUGUE_SERVER_SOCKET": emptyState.appendingPathComponent("server.sock").path,
        ]

        // 1. --help & version & api list/describe & block types (no running app required)
        let helpRes = try runProcess(cliURL, arguments: ["--help"])
        XCTAssertEqual(helpRes.status, 0, helpRes.stderr)
        XCTAssertTrue(helpRes.stdout.contains("Usage: fugue COMMAND"))

        let verRes = try runProcess(cliURL, arguments: ["version", "--json"], environment: plain)
        XCTAssertEqual(verRes.status, 0, verRes.stderr)
        let verObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(verRes.stdout.utf8)) as? [String: Any])
        XCTAssertEqual(verObj["ok"] as? Bool, true)
        XCTAssertEqual(verObj["protocol"] as? Int, 1)

        let apiListRes = try runProcess(cliURL, arguments: ["api", "list", "-q"])
        XCTAssertEqual(apiListRes.status, 0, apiListRes.stderr)
        XCTAssertTrue(apiListRes.stdout.contains("session.view"))
        XCTAssertTrue(apiListRes.stdout.contains("com.superlogical.terminal.write"))

        let apiDescRes = try runProcess(cliURL, arguments: ["api", "describe", "session.view", "--json"])
        XCTAssertEqual(apiDescRes.status, 0, apiDescRes.stderr)
        let descObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(apiDescRes.stdout.utf8)) as? [String: Any])
        XCTAssertEqual(descObj["name"] as? String, "session.view")

        let blockTypesRes = try runProcess(cliURL, arguments: ["block", "types", "--json"])
        XCTAssertEqual(blockTypesRes.status, 0, blockTypesRes.stderr)
        XCTAssertTrue(blockTypesRes.stdout.contains("com.superlogical.terminal.shell"))

        // 2. Live socket round-trip: whoami, ls, capture, send, events streaming
        let (delegate, window, pane) = try fixture()
        defer { window.close(); withExtendedLifetime(delegate) {} }
        let sockDir = try makeTempDir("fugue-cli-sock")
        defer { try? FileManager.default.removeItem(at: sockDir) }
        let sockPath = sockDir.appendingPathComponent("app.sock").path
        let server = try LocalControlServer(path: sockPath, delegate: delegate)
        defer { server.stop() }

        let whoamiRes = try runProcess(
            cliURL,
            arguments: ["whoami", "--socket", sockPath, "--json"],
            environment: ["FUGUE_SOCKET": sockPath, "FUGUE_PANE": pane.id.uuidString]
        )
        XCTAssertEqual(whoamiRes.status, 0, whoamiRes.stderr)
        let whoamiObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(whoamiRes.stdout.utf8)) as? [String: Any])
        XCTAssertEqual(whoamiObj["block_id"] as? String, "block:" + pane.id.uuidString)
        XCTAssertEqual(whoamiObj["session_id"] as? String, "session:" + window.model.controlID.uuidString)

        // __internal session-start
        let cursorOutside = try runProcess(cliURL, arguments: ["__internal", "session-start", "--agent", "cursor"], environment: [:])
        XCTAssertEqual(cursorOutside.status, 0)
        XCTAssertEqual(cursorOutside.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "{}")

        let cursorInside = try runProcess(
            cliURL,
            arguments: ["__internal", "session-start", "--agent", "cursor", "--feature-session-naming=true"],
            environment: ["FUGUE_SOCKET": sockPath, "FUGUE_PANE": pane.id.uuidString]
        )
        XCTAssertEqual(cursorInside.status, 0, cursorInside.stderr)
        let cursorJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(cursorInside.stdout.utf8)) as? [String: Any])
        let ctxText = try XCTUnwrap(cursorJSON["additional_context"] as? String)
        XCTAssertTrue(ctxText.contains("block:" + pane.id.uuidString))
        XCTAssertTrue(ctxText.contains("--session-naming=true"))

        // Live streaming `events`
        let streamProc = Process()
        streamProc.executableURL = cliURL
        streamProc.arguments = ["events", "--socket", sockPath, "--all", "--json"]
        streamProc.environment = ["PATH": "/usr/bin:/bin"]
        let streamOut = Pipe()
        streamProc.standardOutput = streamOut
        streamProc.standardError = Pipe()
        try streamProc.run()
        defer {
            if streamProc.isRunning {
                streamProc.terminate()
                streamProc.waitUntilExit()
            }
        }
        let subDeadline = Date().addingTimeInterval(5)
        while !FugueEventBus.shared.hasSubscribers && Date() < subDeadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        XCTAssertTrue(FugueEventBus.shared.hasSubscribers, "fugue events must subscribe to FugueEventBus")
        var streamedBytes = Data()
        let streamLock = NSLock()
        streamOut.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if !chunk.isEmpty {
                streamLock.lock()
                streamedBytes.append(chunk)
                streamLock.unlock()
            }
        }
        defer { streamOut.fileHandleForReading.readabilityHandler = nil }
        pane.onBell?()
        let eventDeadline = Date().addingTimeInterval(5)
        while Date() < eventDeadline {
            streamLock.lock()
            let text = String(decoding: streamedBytes, as: UTF8.self)
            streamLock.unlock()
            if text.contains("\"bell\"") { break }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        streamLock.lock()
        let streamedText = String(decoding: streamedBytes, as: UTF8.self)
        streamLock.unlock()
        XCTAssertTrue(streamedText.contains("\"bell\""), "Expected streamed bell event, got: \(streamedText)")
        streamProc.terminate()
        streamProc.waitUntilExit()

        // 3. GUI-delegated commands via execv to sibling Fugue: `do -e`, `do -` (stdin), `do -e ... --args -`, and `--check-config`
        let luaRes = try runProcess(cliURL, arguments: ["do", "-e", "return 40 + 2"], environment: plain)
        XCTAssertEqual(luaRes.status, 0, luaRes.stderr)
        XCTAssertEqual(luaRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "42")

        let stdinLuaRes = try runProcess(
            cliURL,
            arguments: ["do", "-"],
            environment: plain,
            stdin: Data("return 'stdin-ok'\n".utf8)
        )
        XCTAssertEqual(stdinLuaRes.status, 0, stdinLuaRes.stderr)
        XCTAssertEqual(stdinLuaRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "\"stdin-ok\"")

        let stdinArgsRes = try runProcess(
            cliURL,
            arguments: ["do", "-e", "return fugue.args.answer", "--args", "-"],
            environment: plain,
            stdin: Data(#"{"answer":99}"#.utf8)
        )
        XCTAssertEqual(stdinArgsRes.status, 0, stdinArgsRes.stderr)
        XCTAssertEqual(stdinArgsRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "99")

        let cfgFile = sockDir.appendingPathComponent("init.lua")
        try Data("fugue.bind('cmd+k', 'pane.zoom')\n".utf8).write(to: cfgFile)
        let cfgRes = try runProcess(cliURL, arguments: ["--check-config", cfgFile.path], environment: plain)
        XCTAssertEqual(cfgRes.status, 0, cfgRes.stderr)
        let cfgObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(cfgRes.stdout.utf8)) as? [String: Any])
        XCTAssertNotNil(cfgObj["bindings"])

        // 4. Without the app binary in its bundle: a clean error on GUI-only flags
        let missingGUI = try runProcess(try stagedCLI(), arguments: ["--check-config", cfgFile.path], environment: plain)
        XCTAssertEqual(missingGUI.status, 1)
        XCTAssertTrue(missingGUI.stderr.contains("Fugue app bundle"), missingGUI.stderr)
    }

    /// Reproduces delayed control-socket readiness during app launch: `fugue __internal session-start`
    /// starts 0.8s BEFORE `LocalControlServer` binds its socket (beyond the old 350ms retry budget)
    /// and must keep retrying within the startup retry window until it receives live IDs.
    func testSessionStartRecoversWhenControlServerStartsDelayedBeyondShortRetryWindow() throws {
        let cliURL = try stagedCLI()
        let (delegate, window, pane) = try fixture()
        defer { window.close(); withExtendedLifetime(delegate) {} }

        let sockDir = try makeTempDir("fugue-delayed-sock")
        let fakeHome = try makeTempDir("fugue-delayed-home")
        defer {
            try? FileManager.default.removeItem(at: sockDir)
            try? FileManager.default.removeItem(at: fakeHome)
        }
        let sockPath = sockDir.appendingPathComponent("delayed.sock").path

        let proc = Process()
        proc.executableURL = cliURL
        proc.arguments = ["__internal", "session-start", "--agent", "claude", "--feature-session-naming=true"]
        proc.environment = [
            "HOME": fakeHome.path,
            "PATH": "/usr/bin:/bin",
            "FUGUE_SOCKET": sockPath,
            "FUGUE_PANE": pane.id.uuidString,
        ]
        let stdinPipe = Pipe(), stdoutPipe = Pipe(), stderrPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe
        try proc.run()
        stdinPipe.fileHandleForWriting.write(Data(#"{"source":"resume","session_id":"delayed-sid"}"#.utf8))
        stdinPipe.fileHandleForWriting.closeFile()

        // Start the server 0.8s AFTER `session-start` launched — past the old 350ms retry window.
        Thread.sleep(forTimeInterval: 0.8)
        let server = try LocalControlServer(path: sockPath, delegate: delegate)
        defer { server.stop() }

        let deadline = Date().addingTimeInterval(5)
        while proc.isRunning && Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        if proc.isRunning {
            proc.terminate()
            proc.waitUntilExit()
            return XCTFail("session-start process did not finish within 5s")
        }

        let stdout = String(decoding: stdoutPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertEqual(proc.terminationStatus, 0)
        XCTAssertTrue(stdout.contains("block_id: block:" + pane.id.uuidString), "Expected live block_id after delayed server start; stdout=\(stdout)")
        XCTAssertTrue(stdout.contains("window_id: window:"), stdout)
        XCTAssertTrue(stdout.contains("session_id: session:"), stdout)
    }

    /// When `fugue __internal session-start` ultimately fails inside a Fugue terminal, it must write
    /// a diagnostic log line (timestamp, agent, source, FUGUE_PANE, socket, reason) instead of
    /// failing silently. Running outside Fugue (no FUGUE_SOCKET / FUGUE_PANE) must NOT write a log.
    func testSessionStartLogsDetailedFailureReasonWhenControlChannelUnavailable() throws {
        let cliURL = try stagedCLI()
        let fakeHome = try makeTempDir("fugue-fail-log-home")
        defer { try? FileManager.default.removeItem(at: fakeHome) }
        let logURL = fakeHome.appendingPathComponent("Library/Logs/Fugue/session-start.log")

        // 1. Outside Fugue: no FUGUE_SOCKET / FUGUE_PANE -> silent no-op, no log file.
        let outsideRes = try runProcess(
            cliURL,
            arguments: ["__internal", "session-start", "--agent", "claude", "--feature-session-naming=true"],
            environment: ["HOME": fakeHome.path, "PATH": "/usr/bin:/bin"],
            stdin: Data(#"{"source":"startup"}"#.utf8)
        )
        XCTAssertEqual(outsideRes.status, 0)
        XCTAssertEqual(outsideRes.stdout, "")
        XCTAssertFalse(FileManager.default.fileExists(atPath: logURL.path), "Outside Fugue must not create failure log")

        // 2. Inside Fugue with an unreachable socket: retries briefly (bounded) and logs failure reason.
        let paneUUID = UUID().uuidString
        let missingSock = fakeHome.appendingPathComponent("missing.sock").path
        let insideRes = try runProcess(
            cliURL,
            arguments: ["__internal", "session-start", "--agent", "claude", "--feature-session-naming=true"],
            environment: [
                "HOME": fakeHome.path,
                "PATH": "/usr/bin:/bin",
                "FUGUE_SOCKET": missingSock,
                "FUGUE_PANE": paneUUID,
            ],
            stdin: Data(#"{"source":"resume","session_id":"s-fail"}"#.utf8)
        )
        XCTAssertEqual(insideRes.status, 0)
        XCTAssertEqual(insideRes.stdout, "")
        XCTAssertTrue(FileManager.default.fileExists(atPath: logURL.path), "Expected session-start failure log at \(logURL.path)")
        let logContent = try String(contentsOf: logURL, encoding: .utf8)
        XCTAssertTrue(logContent.contains("agent=claude"), logContent)
        XCTAssertTrue(logContent.contains("source=resume"), logContent)
        XCTAssertTrue(logContent.contains("pane=\(paneUUID)"), logContent)
        XCTAssertTrue(logContent.contains("reason="), logContent)
        XCTAssertTrue(logContent.contains("Fugue is not running at this socket"), logContent)
    }

    /// Reproduces a slow/busy main thread during startup: attempt 1 stalls past the 1.2s per-attempt
    /// timeout, attempt 2 replies promptly, and `fugue __internal session-start` delivers the live
    /// context well inside Claude Code's 5s hook timeout.
    func testSessionStartRecoversWhenServerIsSlowOnFirstAttemptAndStillFitsInsideHookTimeout() throws {
        let cliURL = try stagedCLI()
        let sockDir = try makeTempDir("fugue-slow-sock")
        let fakeHome = try makeTempDir("fugue-slow-home")
        defer {
            try? FileManager.default.removeItem(at: sockDir)
            try? FileManager.default.removeItem(at: fakeHome)
        }
        let sockPath = sockDir.appendingPathComponent("slow.sock").path
        let paneUUID = UUID().uuidString
        let counterLock = NSLock()
        var whoamiCalls = 0

        let server = try UnixLineControlServer(
            path: sockPath,
            queueLabel: "fugue.test.slow-session-start",
            protocolVersion: ControlProtocolConstants.protocolVersion,
            maximumRequest: UnixLineControlClient.maximumRequest,
            maximumResponse: UnixLineControlClient.maximumResponse,
            maxConcurrentClients: 8,
            onErrorReplyOnEOF: true
        ) { data, _, complete in
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let op = obj?["op"] as? String ?? ""
            if op == "whoami" {
                counterLock.lock()
                whoamiCalls += 1
                let callNumber = whoamiCalls
                counterLock.unlock()
                if callNumber == 1 {
                    // Stall attempt 1 past the 1.2s per-attempt socket timeout (simulating a busy main thread).
                    DispatchQueue.global().asyncAfter(deadline: .now() + 1.8) {
                        complete(.reply([
                            "ok": true,
                            "session_id": "session:late",
                            "window_id": "window:late",
                            "block_id": "block:" + paneUUID,
                        ]))
                    }
                    return
                }
                complete(.reply([
                    "ok": true,
                    "session_id": "session:recovered",
                    "window_id": "window:recovered",
                    "block_id": "block:" + paneUUID,
                ]))
                return
            }
            complete(.reply(["ok": true, "handled": true]))
        }
        server.start()
        defer { server.stop() }

        let start = Date()
        let res = try runProcess(
            cliURL,
            arguments: ["__internal", "session-start", "--agent", "claude", "--feature-session-naming=true"],
            environment: [
                "HOME": fakeHome.path,
                "PATH": "/usr/bin:/bin",
                "FUGUE_SOCKET": sockPath,
                "FUGUE_PANE": paneUUID,
            ],
            stdin: Data(#"{"source":"resume","session_id":"slow-sid"}"#.utf8)
        )
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertEqual(res.status, 0, res.stderr)
        XCTAssertTrue(res.stdout.contains("window_id: window:recovered"), res.stdout)
        XCTAssertTrue(res.stdout.contains("block_id: block:" + paneUUID), res.stdout)
        XCTAssertLessThan(elapsed, 4.5, "Must recover and exit cleanly inside the 5s hook timeout; elapsed=\(elapsed)s")
    }
}
