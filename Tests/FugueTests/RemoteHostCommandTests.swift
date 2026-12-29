import Foundation
import XCTest
@testable import FugueControlProtocol
import FugueTestDefaults

/// `fugue --host NAME …` and `fugue remote …`: saved hosts, addresses, and what may run remotely.
final class RemoteHostCommandTests: XCTestCase {
    private var environment: [String: String] = [:]
    private var directory = ""

    override func setUp() {
        super.setUp()
        directory = NSTemporaryDirectory() + "remote-hosts-\(UUID().uuidString)"
        // `none`: these tests never reach a fugue-server (the user's own one least of all).
        environment = ["FUGUE_REMOTES_FILE": directory + "/fugue/remotes.json", "FUGUE_SERVER_SOCKET": "none"]
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: directory)
        super.tearDown()
    }

    func testHostFlagIsTakenOutBeforeTheCommand() throws {
        let (host, rest) = try RemoteHostCommand.extractHostFlag(["--host", "devbox", "capture", "-b", "block:1"])
        XCTAssertEqual(host, "devbox")
        XCTAssertEqual(rest, ["capture", "-b", "block:1"])
        let (equals, after) = try RemoteHostCommand.extractHostFlag(["send", "--host=mac", "-b", "x", "hi"])
        XCTAssertEqual(equals, "mac")
        XCTAssertEqual(after, ["send", "-b", "x", "hi"])
        // A command's own arguments after `--` stay as they are.
        let (none, kept) = try RemoteHostCommand.extractHostFlag(["run", "--", "ssh", "--host", "x"])
        XCTAssertNil(none)
        XCTAssertEqual(kept, ["run", "--", "ssh", "--host", "x"])
        XCTAssertThrowsError(try RemoteHostCommand.extractHostFlag(["ls", "--host"]))
    }

    func testAddSavesThePastedTokenPrivatelyAndRemoveForgetsIt() throws {
        XCTAssertEqual(RemoteHostCommand.runRemote(["add", "devbox", "http://10.0.0.2:17777/mobile?token=abc"], environment: environment), 0)
        let hosts = try RemoteHostCommand.loadHosts(environment: environment)
        XCTAssertEqual(hosts, [RemoteHostCommand.Host(name: "devbox", url: "http://10.0.0.2:17777/mobile", token: "abc")])
        let mode = try FileManager.default.attributesOfItem(atPath: RemoteHostCommand.configPath(environment: environment))[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)

        XCTAssertEqual(RemoteHostCommand.runRemote(["add", "devbox", "devbox.example:17777", "--token", "new"], environment: environment), 0)
        XCTAssertEqual(try RemoteHostCommand.loadHosts(environment: environment).map(\.token), ["new"])
        XCTAssertEqual(RemoteHostCommand.runRemote(["add", "My Box", "x:1"], environment: environment), 1)
        XCTAssertEqual(RemoteHostCommand.runRemote(["rm", "devbox"], environment: environment), 0)
        XCTAssertEqual(try RemoteHostCommand.loadHosts(environment: environment), [])
        XCTAssertEqual(RemoteHostCommand.runRemote(["rm", "devbox"], environment: environment), 1)
    }

    func testAddressesBecomeTheServersWebSocket() throws {
        XCTAssertEqual(
            try RemoteControlClient.webSocketURL("http://10.0.0.2:17777/mobile?token=abc", token: "").absoluteString,
            "ws://10.0.0.2:17777/v1/ws?token=abc")
        XCTAssertEqual(
            try RemoteControlClient.webSocketURL("https://relay.example/t/abcdef1234/", token: "tok").absoluteString,
            "wss://relay.example/t/abcdef1234/v1/ws?token=tok")
        XCTAssertEqual(
            try RemoteControlClient.webSocketURL("ws://box:1/v1/ws", token: "").absoluteString,
            "ws://box:1/v1/ws")
        XCTAssertThrowsError(try RemoteControlClient.webSocketURL("ftp://box", token: ""))
    }

    func testFramesMatchTheServersLayout() {
        let frame = RemoteControlClient.encodeFrame(kind: 0x01, payload: Data("{}".utf8))
        XCTAssertEqual([UInt8](frame), [1, 1, 0, 0, 0, 0, 0, 0, 2, 0, 0, 0, 0x7B, 0x7D])
        var reply = frame
        reply[1] = 0x81
        XCTAssertEqual(RemoteControlClient.decodeFrame(reply)?.kind, 0x81)
        XCTAssertEqual(RemoteControlClient.decodeFrame(reply)?.payload, Data("{}".utf8))
        XCTAssertNil(RemoteControlClient.decodeFrame(reply.dropLast()))
    }

    func testRemoteCommandsNeverUseTheLocalTerminalAndLocalOnlyOnesAreRefused() throws {
        let env = ["FUGUE_PANE": "block:LOCAL"]
        var remote = env
        remote.removeValue(forKey: "FUGUE_PANE")
        let capture = try ControlCLIParser.parse(["capture"], environment: remote)
        XCTAssertNil(try RemoteHostCommand.requests(for: capture).first?.block)

        let send = try ControlCLIParser.parse(["send", "hi"], environment: remote)
        XCTAssertThrowsError(try RemoteHostCommand.requests(for: send)) {
            XCTAssertTrue(($0 as? LocalControlFailure)?.message.contains("needs -b") == true)
        }
        let keys = try ControlCLIParser.parse(["send-key", "-b", "block:9", "down", "enter"], environment: remote)
        XCTAssertEqual(try RemoteHostCommand.requests(for: keys).map(\.text), ["down", "enter"])

        let kill = try ControlCLIParser.parse(["kill", "session:S1"], environment: remote)
        XCTAssertEqual(try RemoteHostCommand.requests(for: kill).map(\.method), ["session.destroy"])

        let events = try ControlCLIParser.parse(["events"], environment: remote)
        XCTAssertThrowsError(try RemoteHostCommand.requests(for: events))
    }

    /// With this Mac's server keeping the list, `fugue remote add|ls|rm` and `--host NAME` use it;
    /// the server mirrors its HTTP(S) hosts into remotes.json for older CLIs, and a name only in
    /// remotes.json still resolves. A scratch server (`server/target/debug`) in its own directory.
    func testHostsComeFromTheLocalServersListThenRemotesJSON() throws {
        let bin = TestServerBinary.url(.debug)
        guard FileManager.default.isExecutableFile(atPath: bin.path) else {
            throw XCTSkip("fugue-server is not built (cargo build -p fugue-server)")
        }
        let stateDir = "/tmp/fg-rhc-\(UUID().uuidString.prefix(8))"
        try FileManager.default.createDirectory(atPath: stateDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: stateDir) }
        let remotesFile = environment["FUGUE_REMOTES_FILE"]!
        let proc = Process()
        proc.executableURL = bin
        proc.arguments = ["--state-dir", stateDir, "--http-bind", "none"]
        var serverEnv = ProcessInfo.processInfo.environment
        serverEnv["FUGUE_REMOTES_FILE"] = remotesFile
        proc.environment = serverEnv
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        defer {
            proc.terminate()
            proc.waitUntilExit()
        }
        let sock = stateDir + "/server.sock"
        let deadline = Date().addingTimeInterval(8)
        while !FileManager.default.fileExists(atPath: sock), Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        Thread.sleep(forTimeInterval: 0.1)
        var env = environment
        env["FUGUE_SERVER_SOCKET"] = sock

        XCTAssertEqual(RemoteHostCommand.runRemote(["add", "devbox", "http://10.0.0.2:17777/mobile?token=abc"], environment: env), 0)
        let listed = try XCTUnwrap(LocalServerRegistry.list(environment: env))
        XCTAssertEqual(listed.map(\.cliName), ["devbox"])
        XCTAssertEqual(listed.first?.address, "http://10.0.0.2:17777")
        XCTAssertEqual(listed.first?.token, "abc")

        let host = try RemoteHostCommand.host(named: "devbox", environment: env)
        XCTAssertEqual(host, RemoteHostCommand.Host(name: "devbox", url: "http://10.0.0.2:17777", token: "abc", source: "server"))
        // The server wrote it for older CLIs (and this one without a server).
        XCTAssertEqual(try RemoteHostCommand.loadHosts(environment: environment),
                       [RemoteHostCommand.Host(name: "devbox", url: "http://10.0.0.2:17777", token: "abc", source: "server")])

        // A name only in remotes.json (an older CLI saved it) still resolves; an ssh:// host
        // in the server's list is refused with a reason.
        var file = try RemoteHostCommand.loadHosts(environment: environment)
        file.append(.init(name: "old", url: "http://old:1", token: "t"))
        try RemoteHostCommand.saveHosts(file, environment: environment)
        XCTAssertEqual(try RemoteHostCommand.host(named: "old", environment: env).url, "http://old:1")
        XCTAssertNotNil(try LocalServerRegistry.add(name: "shell box", address: "ssh://me@box", token: nil, environment: env))
        XCTAssertThrowsError(try RemoteHostCommand.host(named: "shell-box", environment: env)) {
            XCTAssertTrue(($0 as? LocalControlFailure)?.message.contains("ssh://") == true, "\($0)")
        }
        XCTAssertThrowsError(try RemoteHostCommand.host(named: "nope", environment: env)) {
            let message = ($0 as? LocalControlFailure)?.message ?? ""
            XCTAssertTrue(message.contains("devbox") && message.contains("old") && message.contains("shell-box"), message)
        }

        XCTAssertEqual(RemoteHostCommand.runRemote(["rm", "devbox"], environment: env), 0)
        XCTAssertEqual(try LocalServerRegistry.list(environment: env)?.map(\.cliName), ["shell-box"])
        XCTAssertFalse(try RemoteHostCommand.loadHosts(environment: environment).contains { $0.name == "devbox" })
    }

    func testAnUnknownHostNamesTheSavedOnes() throws {
        try RemoteHostCommand.saveHosts([.init(name: "devbox", url: "http://x:1", token: "")], environment: environment)
        XCTAssertThrowsError(try RemoteHostCommand.host(named: "mac", environment: environment)) {
            XCTAssertTrue(($0 as? LocalControlFailure)?.message.contains("saved: devbox") == true)
        }
    }
}
