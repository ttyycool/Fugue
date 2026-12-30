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

    private func builtCLIBinaryURL() -> URL? {
        let bundleDir = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        let direct = bundleDir.appendingPathComponent("FugueCLI")
        if FileManager.default.isExecutableFile(atPath: direct.path) {
            return direct
        }
        return nil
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

    // MARK: - Bundle Locator & GUI Delegation Detection

    func testAppBundleLocatorResolvesPackagedBundleSymlinkAndVariantNames() throws {
        let root = try makeTempDir("fugue-bundle-loc")
        defer { try? FileManager.default.removeItem(at: root) }

        let app = root.appendingPathComponent("FugueQA.app", isDirectory: true)
        let macOS = app.appendingPathComponent("Contents/MacOS", isDirectory: true)
        let bin = app.appendingPathComponent("Contents/Resources/bin", isDirectory: true)
        let resBundle = app.appendingPathComponent("Contents/Resources/Fugue_Fugue.bundle", isDirectory: true)
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: resBundle, withIntermediateDirectories: true)

        let plist: [String: Any] = [
            "CFBundleExecutable": "FugueQA",
            "CFBundleShortVersionString": "1.2.3",
            "CFBundleVersion": "456",
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try plistData.write(to: app.appendingPathComponent("Contents/Info.plist"))

        let guiExe = macOS.appendingPathComponent("FugueQA")
        let cliExe = bin.appendingPathComponent("fugue")
        try Data("#!/bin/sh\n".utf8).write(to: guiExe)
        try Data("#!/bin/sh\n".utf8).write(to: cliExe)
        XCTAssertEqual(chmod(guiExe.path, 0o755), 0)
        XCTAssertEqual(chmod(cliExe.path, 0o755), 0)

        let symlink = root.appendingPathComponent("fugue-link")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: cliExe)

        let located = FugueAppBundleLocator.locate(executablePath: symlink.path)
        XCTAssertEqual(located.bundleURL?.path, FugueAppBundleLocator.canonicalPath(app.path))
        XCTAssertEqual(located.guiExecutableURL?.path, FugueAppBundleLocator.canonicalPath(guiExe.path))
        XCTAssertEqual(located.resourceBundleURL?.path, FugueAppBundleLocator.canonicalPath(resBundle.path))
        XCTAssertEqual(located.version, "1.2.3")
        XCTAssertEqual(located.build, "456")

        // Isolated standalone CLI without adjacent GUI binary
        let isolatedDir = root.appendingPathComponent("isolated", isDirectory: true)
        try FileManager.default.createDirectory(at: isolatedDir, withIntermediateDirectories: true)
        let isolatedCLI = isolatedDir.appendingPathComponent("fugue")
        try Data("#!/bin/sh\n".utf8).write(to: isolatedCLI)
        XCTAssertEqual(chmod(isolatedCLI.path, 0o755), 0)

        let isolatedInfo = FugueAppBundleLocator.locate(executablePath: isolatedCLI.path)
        XCTAssertNil(isolatedInfo.bundleURL)
        XCTAssertNil(isolatedInfo.guiExecutableURL)
        XCTAssertEqual(isolatedInfo.version, "Development")
        XCTAssertEqual(isolatedInfo.build, "Unpackaged")
    }

    func testGUIDelegationClassifierSeparatesNativeAndGUICommands() {
        // Commands requiring GUI binary (CLua or installers)
        XCTAssertEqual(
            ControlCLIParser.guiDelegationIfNeeded(rawArguments: ["--check-config", "/tmp/init.lua"]),
            .direct(["--check-config", "/tmp/init.lua"])
        )
        XCTAssertEqual(
            ControlCLIParser.guiDelegationIfNeeded(rawArguments: ["config", "check", "/tmp/init.lua"]),
            .control(["config", "check", "/tmp/init.lua"])
        )
        XCTAssertEqual(
            ControlCLIParser.guiDelegationIfNeeded(rawArguments: ["do", "-e", "return 1"]),
            .control(["do", "-e", "return 1"])
        )
        XCTAssertEqual(
            ControlCLIParser.guiDelegationIfNeeded(rawArguments: ["do", "--eval=return 1", "--args", "-"]),
            .control(["do", "--eval=return 1", "--args", "-"])
        )
        XCTAssertEqual(
            ControlCLIParser.guiDelegationIfNeeded(rawArguments: ["do", "-"]),
            .control(["do", "-"])
        )
        XCTAssertEqual(
            ControlCLIParser.guiDelegationIfNeeded(rawArguments: ["do", "./script.lua"]),
            .control(["do", "./script.lua"])
        )
        XCTAssertEqual(
            ControlCLIParser.guiDelegationIfNeeded(rawArguments: ["skill", "setup", "--project"]),
            .control(["skill", "setup", "--project"])
        )
        XCTAssertEqual(
            ControlCLIParser.guiDelegationIfNeeded(rawArguments: ["hooks", "status"]),
            .control(["hooks", "status"])
        )

        // Commands running natively in lightweight FugueCLI (zero GUI/Lua)
        XCTAssertNil(ControlCLIParser.guiDelegationIfNeeded(rawArguments: ["--help"]))
        XCTAssertNil(ControlCLIParser.guiDelegationIfNeeded(rawArguments: ["version", "--json"]))
        XCTAssertNil(ControlCLIParser.guiDelegationIfNeeded(rawArguments: ["ls"]))
        XCTAssertNil(ControlCLIParser.guiDelegationIfNeeded(rawArguments: ["whoami"]))
        XCTAssertNil(ControlCLIParser.guiDelegationIfNeeded(rawArguments: ["do", "pane.split", "direction=right"]))
        XCTAssertNil(ControlCLIParser.guiDelegationIfNeeded(rawArguments: ["config", "reload"]))
        XCTAssertNil(ControlCLIParser.guiDelegationIfNeeded(rawArguments: ["keymap"]))
        XCTAssertNil(ControlCLIParser.guiDelegationIfNeeded(rawArguments: ["events", "--all", "--json"]))
        XCTAssertNil(ControlCLIParser.guiDelegationIfNeeded(rawArguments: ["wait", "block:123"]))
        XCTAssertNil(ControlCLIParser.guiDelegationIfNeeded(rawArguments: ["api", "list", "-q"]))
        XCTAssertNil(ControlCLIParser.guiDelegationIfNeeded(rawArguments: ["skill", "show", "--session-naming=true"]))
        XCTAssertNil(ControlCLIParser.guiDelegationIfNeeded(rawArguments: ["skill", "--help"]))
        XCTAssertNil(ControlCLIParser.guiDelegationIfNeeded(rawArguments: ["hooks", "--help"]))
        XCTAssertNil(ControlCLIParser.guiDelegationIfNeeded(rawArguments: ["__internal", "session-start", "--agent", "cursor"]))
        XCTAssertNil(ControlCLIParser.guiDelegationIfNeeded(rawArguments: ["__internal", "statusline", "--agent", "claude"]))
        XCTAssertNil(ControlCLIParser.guiDelegationIfNeeded(rawArguments: ["__internal", "ask-hook", "--agent", "claude"]))
        // `--check-config` after `--` or as an option value is NOT a GUI check-config flag.
        XCTAssertNil(ControlCLIParser.guiDelegationIfNeeded(rawArguments: ["run", "--", "echo", "--check-config"]))
        XCTAssertNil(ControlCLIParser.guiDelegationIfNeeded(rawArguments: ["new", "--label", "--check-config"]))
        XCTAssertEqual(
            ControlCLIParser.guiDelegationIfNeeded(rawArguments: ["do", "-e", "--check-config"]),
            .control(["do", "-e", "--check-config"])
        )
    }

    func testParserAndFormatterCoverStdinSendEvalEqualsAndOutputs() throws {
        let env = ["FUGUE_PANE": UUID().uuidString]
        let sent = try ControlCLIParser.parse(["send", "--enter"], environment: env, stdinData: { Data("hello".utf8) })
        XCTAssertEqual(sent.request.op, "send")
        XCTAssertEqual(sent.request.text, "hello")
        XCTAssertTrue(sent.enter)

        let evalEq = try ControlCLIParser.parse(["do", "--eval=return 42"], environment: env)
        guard case .script(let spec)? = evalEq.automation, case .inline("return 42") = spec.source else {
            return XCTFail("Expected inline script for --eval=")
        }

        XCTAssertEqual(ControlCLIFormatter.formatVersion(["version": "1.0", "build": "7"], fallbackVersion: "Dev", fallbackBuild: "0"), "Fugue 1.0 (7)")
        XCTAssertEqual(ControlCLIFormatter.formatCapture(text: "a\nb\n  \n\n", trim: true), "a\nb\n")
        XCTAssertEqual(
            ControlCLIFormatter.formatActions([["name": "pane.zoom", "origin": "builtin", "title": "Zoom", "shortcut": "⌘E"]]),
            ["pane.zoom  [builtin]  Zoom  ⌘E"]
        )
        XCTAssertEqual(
            ControlCLIFormatter.formatListing([["session_id": "session:1", "label": "work"]]),
            ["session:1  work"]
        )
        XCTAssertTrue(ControlCLIFormatter.formatAPIList(quiet: true).contains("session.view"))
        XCTAssertTrue(ControlCLIFormatter.formatAPIList(quiet: true).contains("com.superlogical.terminal.format"))
        XCTAssertTrue(ControlCLIFormatter.formatEvent(["type": "session_destroyed", "payload": ["session_id": "session:abcdef123456"]]).contains("session_destroyed"))

        // `fugue web` subcommand parsing & formatting
        let webDefault = try ControlCLIParser.parse(["web"], environment: env)
        XCTAssertEqual(webDefault.request.op, "web")
        XCTAssertEqual(webDefault.request.action, "url")
        XCTAssertNil(webDefault.request.block, "fugue web url must not inherit FUGUE_PANE implicitly")

        let explicitPane = "block:" + UUID().uuidString
        let webQR = try ControlCLIParser.parse(["web", "qr", "-b", explicitPane], environment: env)
        XCTAssertEqual(webQR.request.op, "web")
        XCTAssertEqual(webQR.request.action, "qr")
        XCTAssertEqual(webQR.request.block, explicitPane)

        let webStatus = try ControlCLIParser.parse(["web", "status", "--json"], environment: env)
        XCTAssertEqual(webStatus.request.action, "status")
        XCTAssertTrue(webStatus.json)

        let webRotate = try ControlCLIParser.parse(["web", "rotate"], environment: env)
        XCTAssertEqual(webRotate.request.action, "rotate")

        // `fugue web on|off` turn Web Shell on and off (fugue-server's when it serves it).
        let webOn = try ControlCLIParser.parse(["web", "on"], environment: env)
        XCTAssertEqual(webOn.request.op, "web")
        XCTAssertEqual(webOn.request.action, "on")
        XCTAssertEqual(try webOn.request.validatedOperation(), .web(subcommand: "on"))
        let webOff = try ControlCLIParser.parse(["web", "OFF", "--json"], environment: env)
        XCTAssertEqual(webOff.request.action, "off")
        XCTAssertEqual(try webOff.request.validatedOperation(), .web(subcommand: "off"))
        XCTAssertThrowsError(try ControlCLIParser.parse(["web", "toggle"], environment: env))
        XCTAssertEqual(
            ControlCLIFormatter.formatWeb(["enabled": false, "relay_state": "connected", "active_sessions": 0], subcommand: "off"),
            "Web Shell: disabled\nRelay: connected\nActive sessions: 0"
        )
        XCTAssertTrue(ControlCLIFormatter.formatWeb(["enabled": true, "url": "http://h/w?token=t"], subcommand: "on").contains("URL: http://h/w?token=t"))

        XCTAssertEqual(ControlCLIFormatter.formatWeb(["url": "http://127.0.0.1:18765/w?token=abc"], subcommand: "url"), "http://127.0.0.1:18765/w?token=abc")
        XCTAssertTrue(ControlCLIFormatter.formatWeb(["qr": "██", "url": "http://127.0.0.1:18765/w?token=abc"], subcommand: "qr").contains("██"))
        XCTAssertTrue(ControlCLIFormatter.formatWeb(["enabled": true, "url": "http://127.0.0.1:18765/w?token=abc", "relay_state": "off", "active_sessions": 2], subcommand: "status").contains("Active sessions: 2"))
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

    /// In a terminal fugue-server hosts, FUGUE_SOCKET names the server's control socket, which has
    /// no app-only commands such as `web`: the CLI asks the app's own socket instead of failing
    /// with "unsupported op on server".
    func testAppOnlyCommandFallsBackFromTheServerSocketToTheApp() throws {
        let dir = try makeTempDir("fugue-cli-fallback")
        defer { try? FileManager.default.removeItem(at: dir) }
        let stateDir = dir.appendingPathComponent("state", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let serverPath = dir.appendingPathComponent("server-control.sock").path
        let appPath = stateDir.appendingPathComponent("control.sock").path

        let served = OSAllocatedUnfairLock(initialState: (server: [String](), app: [String]()))
        @Sendable func op(_ data: Data) -> String {
            ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["op"] as? String ?? "?"
        }
        let server = try UnixLineControlServer(path: serverPath, queueLabel: "fugue.test.cli-fallback.server") { data, _, complete in
            served.withLock { $0.server.append(op(data)) }
            complete(.reply(LocalControlServer.errorReplyPayload(for: LocalControlFailure("unsupported op on server: \(op(data))"))))
        }
        server.start()
        defer { server.stop() }
        let app = try UnixLineControlServer(path: appPath, queueLabel: "fugue.test.cli-fallback.app") { data, _, complete in
            served.withLock { $0.app.append(op(data)) }
            complete(.reply(["ok": true, "enabled": true, "relay_state": "connected", "url": "http://relay/t/x/w?token=t"]))
        }
        app.start()
        defer { app.stop() }

        let environment = [
            ControlProtocolConstants.socketEnvKey: serverPath,
            ControlProtocolConstants.stateDirEnvKey: stateDir.path,
        ]
        XCTAssertEqual(ControlCLIRunner.run(rawArguments: ["web", "status", "--json"], environment: environment), 0)
        XCTAssertEqual(served.withLock { $0.server }, ["web"])
        XCTAssertEqual(served.withLock { $0.app }, ["web"])

        // An explicit --socket is never second-guessed.
        XCTAssertEqual(ControlCLIRunner.run(rawArguments: ["web", "status", "--json", "--socket", serverPath], environment: environment), 1)
        XCTAssertEqual(served.withLock { $0.app }, ["web"])

        // Nothing else to ask: the server's refusal stands.
        XCTAssertNil(UnixLineControlClient.discoverApp(excluding: appPath, environment: environment))
        XCTAssertEqual(UnixLineControlClient.discoverApp(excluding: serverPath, environment: environment), appPath)
        XCTAssertFalse(UnixLineControlClient.isServerOnlyRefusal(LocalControlFailure("block not found")))
    }

    // MARK: - Standalone FugueCLI Subprocess Integration

    func testPersonalSendCancellationAndBoundedWait() throws {
        let cli = try XCTUnwrap(builtCLIBinaryURL())
        let dir = try makeTempDir("fugue-personal-cli")
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("control.sock").path
        let polls = OSAllocatedUnfairLock(initialState: [String]())
        let server = try UnixLineControlServer(path: path, queueLabel: "fugue.test.personal-cli") { data, _, complete in
            guard let request = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  request["action"] as? String == "user_send", let args = request["args"] as? [String: Any],
                  let id = args["ticket_id"] as? String else {
                complete(.reply(["ok": false, "error": "Unexpected request"]))
                return
            }
            if id == "cancelled" {
                complete(.reply(["ok": true, "ticket_id": id, "status": "cancelled", "reason": "cancelled"]))
            } else if id == "missing" {
                complete(.reply(["ok": true, "status": "sending"]))
            } else if args["wait"] as? Bool == true {
                complete(.reply(["ok": true, "ticket_id": id, "status": "pending_confirmation"]))
            } else {
                polls.withLock { $0.append(id) }
                // A client that raises the final read budget to 30s would incorrectly see "sent".
                if id == "slow" { Thread.sleep(forTimeInterval: 0.8) }
                complete(.reply(["ok": true, "ticket_id": id, "status": "sent"]))
            }
        }
        server.start()
        defer { server.stop() }
        func run(_ arguments: [String], exit: Int32) throws -> [String: Any] {
            let result = try runProcess(cli, arguments: ["feishu", "user-send"] + arguments + ["--json"],
                                        environment: ["HOME": dir.path, "FUGUE_SOCKET": path])
            XCTAssertEqual(result.status, exit, result.stderr)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [String: Any])
        }
        let cancelled = try run(["cancel", "cancelled"], exit: 0)
        XCTAssertEqual(cancelled["ok"] as? Bool, true)
        XCTAssertEqual(cancelled["status"] as? String, "cancelled")
        XCTAssertEqual(try run(["status", "cancelled"], exit: 1)["ok"] as? Bool, false)
        XCTAssertEqual(try run(["status", "missing", "--wait"], exit: 1)["error"] as? String, "Missing confirmation ID")
        let short = try run(["status", "short", "--wait", "--timeout", "1"], exit: 0)
        XCTAssertEqual(short["status"] as? String, "sent")
        let timeout = try run(["status", "slow", "--wait", "--timeout", "2"], exit: 1)
        XCTAssertEqual(timeout["ok"] as? Bool, false)
        XCTAssertEqual(timeout["status"] as? String, "timeout")
        XCTAssertEqual(timeout["reason"] as? String, "wait_timeout")
        XCTAssertEqual(timeout["ticket_id"] as? String, "slow")
        XCTAssertEqual(polls.withLock { $0 }, ["short", "slow"])
    }

    func testStandaloneFugueCLIBinaryEndToEndParity() throws {
        let cliURL = try XCTUnwrap(builtCLIBinaryURL(), "Expected FugueCLI executable next to test bundle")

        // 1. --help & version & api list/describe & block types (no running app required)
        let helpRes = try runProcess(cliURL, arguments: ["--help"])
        XCTAssertEqual(helpRes.status, 0, helpRes.stderr)
        XCTAssertTrue(helpRes.stdout.contains("Usage: fugue COMMAND"))

        let verRes = try runProcess(cliURL, arguments: ["version", "--json"], environment: ["PATH": "/usr/bin:/bin"])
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

        // __internal session-start (native fast path in FugueCLI)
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

        // Live streaming `events` through standalone FugueCLI binary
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
        XCTAssertTrue(FugueEventBus.shared.hasSubscribers, "FugueCLI events must subscribe to FugueEventBus")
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
        let luaRes = try runProcess(cliURL, arguments: ["do", "-e", "return 40 + 2"], environment: ["PATH": "/usr/bin:/bin"])
        XCTAssertEqual(luaRes.status, 0, luaRes.stderr)
        XCTAssertEqual(luaRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "42")

        let stdinLuaRes = try runProcess(
            cliURL,
            arguments: ["do", "-"],
            environment: ["PATH": "/usr/bin:/bin"],
            stdin: Data("return 'stdin-ok'\n".utf8)
        )
        XCTAssertEqual(stdinLuaRes.status, 0, stdinLuaRes.stderr)
        XCTAssertEqual(stdinLuaRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "\"stdin-ok\"")

        let stdinArgsRes = try runProcess(
            cliURL,
            arguments: ["do", "-e", "return fugue.args.answer", "--args", "-"],
            environment: ["PATH": "/usr/bin:/bin"],
            stdin: Data(#"{"answer":99}"#.utf8)
        )
        XCTAssertEqual(stdinArgsRes.status, 0, stdinArgsRes.stderr)
        XCTAssertEqual(stdinArgsRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "99")

        let cfgFile = sockDir.appendingPathComponent("init.lua")
        try Data("fugue.bind('cmd+k', 'pane.zoom')\n".utf8).write(to: cfgFile)
        let cfgRes = try runProcess(cliURL, arguments: ["--check-config", cfgFile.path], environment: ["PATH": "/usr/bin:/bin"])
        XCTAssertEqual(cfgRes.status, 0, cfgRes.stderr)
        let cfgObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(cfgRes.stdout.utf8)) as? [String: Any])
        XCTAssertNotNil(cfgObj["bindings"])

        // 4. Isolated copy of FugueCLI (no sibling GUI binary) returns clean error on GUI-only flags
        let isolatedDir = try makeTempDir("fugue-cli-isolated")
        defer { try? FileManager.default.removeItem(at: isolatedDir) }
        let isolatedCLI = isolatedDir.appendingPathComponent("fugue")
        try FileManager.default.copyItem(at: cliURL, to: isolatedCLI)
        let missingGUI = try runProcess(isolatedCLI, arguments: ["--check-config", cfgFile.path], environment: ["PATH": "/usr/bin:/bin"])
        XCTAssertEqual(missingGUI.status, 1)
        XCTAssertTrue(missingGUI.stderr.contains("Fugue app bundle"), missingGUI.stderr)
    }

    func testSessionStartWhoamiRetriesTransientSocketFailureBeforeSucceeding() throws {
        var attempts = 0
        let request = LocalControlRequest(op: "whoami", block: "block:11111111-1111-1111-1111-111111111111")
        let result = try ControlCLIRunner.exchangeSessionStartWhoami(
            request: request,
            path: "/tmp/fake.sock",
            maxAttempts: 3,
            retryDelaysNanoseconds: [0, 0]
        ) { _, _ in
            attempts += 1
            if attempts < 3 {
                throw LocalControlFailure("The Fugue connection ended while writing", code: .timeout)
            }
            return [
                "session_id": "session:new-session",
                "window_id": "window:new-window",
                "block_id": "block:11111111-1111-1111-1111-111111111111",
            ]
        }
        XCTAssertEqual(attempts, 3)
        XCTAssertEqual(result["window_id"] as? String, "window:new-window")
    }

    /// Reproduces delayed control-socket readiness during app launch: `fugue __internal session-start`
    /// starts 0.8s BEFORE `LocalControlServer` binds its socket (beyond the old 350ms retry budget)
    /// and must keep retrying within the startup retry window until it receives live IDs.
    func testSessionStartRecoversWhenControlServerStartsDelayedBeyondShortRetryWindow() throws {
        let cliURL = try XCTUnwrap(builtCLIBinaryURL(), "Expected FugueCLI executable next to test bundle")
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
        let cliURL = try XCTUnwrap(builtCLIBinaryURL(), "Expected FugueCLI executable next to test bundle")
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

    /// If `whoami` transiently returns `ok: true` with `block_id: null` (e.g. pane lookup missed
    /// during startup registration), `exchangeSessionStartWhoami` must keep retrying until a valid
    /// `block_id` arrives rather than silently accepting the empty payload.
    func testSessionStartRecoversWhenWhoamiInitiallyReturnsNullBlockIDThenMatches() throws {
        var attempts = 0
        let request = LocalControlRequest(op: "whoami", block: "block:22222222-2222-2222-2222-222222222222")
        let result = try ControlCLIRunner.exchangeSessionStartWhoami(
            request: request,
            path: "/tmp/fake.sock",
            maxWaitSeconds: 2.0,
            perAttemptTimeoutMilliseconds: 500,
            retryDelaysNanoseconds: [10_000_000, 10_000_000]
        ) { _, _, _ in
            attempts += 1
            if attempts < 3 {
                return [
                    "ok": true,
                    "app_pid": 12345,
                    "session_id": NSNull(),
                    "window_id": NSNull(),
                    "block_id": NSNull(),
                ]
            }
            return [
                "ok": true,
                "session_id": "session:s-live",
                "window_id": "window:w-live",
                "block_id": "block:22222222-2222-2222-2222-222222222222",
            ]
        }
        XCTAssertEqual(attempts, 3)
        XCTAssertEqual(result["block_id"] as? String, "block:22222222-2222-2222-2222-222222222222")
        XCTAssertEqual(result["window_id"] as? String, "window:w-live")
    }

    /// Reproduces a slow/busy main thread during startup: attempt 1 stalls past the 1.2s per-attempt
    /// timeout, attempt 2 replies promptly, and `fugue __internal session-start` delivers the live
    /// context well inside Claude Code's 5s hook timeout.
    func testSessionStartRecoversWhenServerIsSlowOnFirstAttemptAndStillFitsInsideHookTimeout() throws {
        let cliURL = try XCTUnwrap(builtCLIBinaryURL(), "Expected FugueCLI executable next to test bundle")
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

    func testNestedCodingAgentChainDetectionForChildSubAgents() {
        XCTAssertFalse(
            ControlCLIRunner.isNestedCodingAgentChain(["sh", "/Users/u/.local/bin/claude", "/bin/zsh", "Fugue"]),
            "Top-level interactive Claude inside Fugue is NOT nested"
        )
        XCTAssertFalse(
            ControlCLIRunner.isNestedCodingAgentChain(["sh", "agy", "/bin/zsh", "Fugue"]),
            "Top-level interactive Agy inside Fugue is NOT nested"
        )
        XCTAssertTrue(
            ControlCLIRunner.isNestedCodingAgentChain(["sh", "agy", "bash", "/Users/u/.local/bin/claude", "zsh", "Fugue"]),
            "Child `agy -p` spawned by Claude Code's Bash tool MUST be detected as nested"
        )
        XCTAssertTrue(
            ControlCLIRunner.isNestedCodingAgentChain(["sh", "agy", "bash", "agy", "zsh", "Fugue"]),
            "Same-agent child `agy -p` spawned inside Agy MUST be detected as nested"
        )
        XCTAssertTrue(
            ControlCLIRunner.isNestedCodingAgentChain(["sh", "codex", "bash", "claude", "zsh", "Fugue"]),
            "Child `codex exec` spawned inside Claude Code MUST be detected as nested"
        )
        XCTAssertFalse(
            ControlCLIRunner.isNestedCodingAgentChain(["sh", "claude", "xctest", "agy", "zsh", "Fugue"]),
            "Detection must stop at the xctest/Fugue boundary so test runs inside an agent are unaffected"
        )
    }
}
