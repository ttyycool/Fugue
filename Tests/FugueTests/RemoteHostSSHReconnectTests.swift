import Darwin
import Foundation
import XCTest
@testable import Fugue
import FugueRPCWire
import FugueTestDefaults

/// An SSH host whose ControlMaster dies reconnects by itself (`RemoteHostManager`), against a
/// scratch sshd (as `scripts/scratch_sshd.py` makes it): its own host key, authorized key and
/// port on 127.0.0.1, a `ForceCommand` that gives the login a scratch HOME where a scratch
/// `fugue-server` listens, and a scratch ssh config the Debug build takes from `FUGUE_SSH_CONFIG`
/// (a scratch key, no agent, scratch known hosts). Nothing reads `~/.ssh` or reaches a real host.
@MainActor
final class RemoteHostSSHReconnectTests: XCTestCase {
    private var dir: URL!
    private var procs: [Process] = []
    private var manager: RemoteHostManager?
    private var suite: String?
    private var previousConfig: String?

    override func setUp() async throws {
        try await super.setUp()
        FugueReconnectPolicy.timeScale = 0.05
        previousConfig = ProcessInfo.processInfo.environment["FUGUE_SSH_CONFIG"]
    }

    override func tearDown() async throws {
        manager?.disconnectAllForShutdown()
        for p in procs where p.isRunning {
            p.terminate()
            p.waitUntilExit()
        }
        if let dir {
            for pid in Self.processes(naming: dir.path) { kill(pid, SIGTERM) }
            try? FileManager.default.removeItem(at: dir)
        }
        if let suite { UserDefaults().removePersistentDomain(forName: suite) }
        if let previousConfig { setenv("FUGUE_SSH_CONFIG", previousConfig, 1) } else { unsetenv("FUGUE_SSH_CONFIG") }
        FugueReconnectPolicy.timeScale = 1
        try await super.tearDown()
    }

    func testAnSSHHostWhoseControlMasterWasKilledReconnectsByItself() throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/sbin/sshd"),
              FileManager.default.isExecutableFile(atPath: "/usr/bin/ssh-keygen") else {
            throw XCTSkip("no /usr/sbin/sshd or ssh-keygen")
        }
        let bin = TestServerBinary.url(.debug)
        guard FileManager.default.isExecutableFile(atPath: bin.path) else {
            throw XCTSkip("fugue-server is not built (cargo build -p fugue-server)")
        }
        let (port, user) = try startSshd()
        try startFarServer(bin: bin)

        let suite = TestDefaults.name("fugue-ssh-reconnect-\(UUID().uuidString.prefix(8))")
        self.suite = suite
        let manager = RemoteHostManager(defaults: TestDefaults.suite(suite)!)
        self.manager = manager
        var added: Result<RemoteHostRecord, Error>?
        manager.addAndConnect(rawAddress: "ssh://\(user)@127.0.0.1:\(port)", token: nil, label: "devbox") { added = $0 }
        XCTAssertTrue(runLoop(until: 40) { added != nil })
        let id = try XCTUnwrap(added).get().id
        XCTAssertTrue(manager.state(for: id).isConnected, "\(manager.state(for: id)) \(sshdLog())")

        let master = try XCTUnwrap(masterPID(user: user, port: port), "no ControlMaster: \(sshdLog())")
        kill(master, SIGKILL)
        XCTAssertTrue(runLoop(until: 10) { !manager.state(for: id).isConnected }, "\(manager.state(for: id))")
        XCTAssertTrue(runLoop(until: 40) { manager.state(for: id).isConnected }, "\(manager.state(for: id)) \(sshdLog())")
        let again = try XCTUnwrap(masterPID(user: user, port: port))
        XCTAssertNotEqual(again, master, "a new master")
    }

    // MARK: - Helpers

    private func startSshd() throws -> (Int, String) {
        dir = URL(fileURLWithPath: "/tmp/fgsd-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let home = dir.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".local/bin"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".local/state/fugue"), withIntermediateDirectories: true)
        for name in ["host_key", "client_key"] {
            try run("/usr/bin/ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-C", "fugue-scratch", "-f", dir.appendingPathComponent(name).path])
        }
        try FileManager.default.copyItem(at: dir.appendingPathComponent("client_key.pub"), to: dir.appendingPathComponent("authorized_keys"))
        try script(home.appendingPathComponent(".local/bin/id"),
                   "#!/bin/sh\nif [ \"$1\" = -u ]; then echo scratch-none; else exec /usr/bin/id \"$@\"; fi\n")
        try script(dir.appendingPathComponent("login.sh"),
                   "#!/bin/sh\nexport HOME=\"\(home.path)\"\nunset XDG_RUNTIME_DIR\nexport PATH=\"$HOME/.local/bin:/usr/bin:/bin\"\nexec /bin/sh -c \"$SSH_ORIGINAL_COMMAND\"\n")
        let port = freePort()
        let d = dir.path
        let base = "Port \(port)\nListenAddress 127.0.0.1\nHostKey \(d)/host_key\nAuthorizedKeysFile \(d)/authorized_keys\n"
            + "PidFile \(d)/sshd.pid\nStrictModes no\nUsePAM no\nPasswordAuthentication no\nKbdInteractiveAuthentication no\n"
            + "PubkeyAuthentication yes\nAllowStreamLocalForwarding yes\nForceCommand \(d)/login.sh\n"
        let cfg = dir.appendingPathComponent("sshd_config")
        try (base + "PerSourcePenalties no\n").write(to: cfg, atomically: true, encoding: .utf8)
        if (try? run("/usr/sbin/sshd", ["-t", "-f", cfg.path])) == nil {
            try base.write(to: cfg, atomically: true, encoding: .utf8)
        }
        let client = dir.appendingPathComponent("ssh_config")
        try ("Host *\n  IdentityFile \(d)/client_key\n  IdentitiesOnly yes\n  IdentityAgent none\n"
             + "  UserKnownHostsFile \(d)/known_hosts\n  GlobalKnownHostsFile /dev/null\n"
             + "  StrictHostKeyChecking accept-new\n  PasswordAuthentication no\n  KbdInteractiveAuthentication no\n")
            .write(to: client, atomically: true, encoding: .utf8)
        setenv("FUGUE_SSH_CONFIG", client.path, 1)
        let sshd = Process()
        sshd.executableURL = URL(fileURLWithPath: "/usr/sbin/sshd")
        sshd.arguments = ["-D", "-e", "-f", cfg.path]
        sshd.standardOutput = FileHandle.nullDevice
        FileManager.default.createFile(atPath: d + "/sshd.log", contents: nil)
        sshd.standardError = FileHandle(forWritingAtPath: d + "/sshd.log")
        try sshd.run()
        procs.append(sshd)
        XCTAssertTrue(runLoop(until: 5) { Self.acceptsTCP(port: port) }, "the scratch sshd never listened")
        let user = String(decoding: try run("/usr/bin/id", ["-un"]), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return (port, user)
    }

    /// The far server, where the probe looks first: `$HOME/.local/state/fugue/server.sock`.
    private func startFarServer(bin: URL) throws {
        let state = dir.appendingPathComponent("home/.local/state/fugue")
        let p = Process()
        p.executableURL = bin
        p.arguments = ["--state-dir", state.path, "--http-bind", "none", "--relay", "none"]
        p.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("FUGUE_") }
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        procs.append(p)
        let sock = state.appendingPathComponent("server.sock").path
        let client = FugueServerClient(remoteHostID: UUID(), remoteHostName: "setup")
        XCTAssertTrue(runLoop(until: 15) { client.connectUnixSocket(path: sock) })
        _ = try client.createSession(label: "Far", cwd: "/tmp", command: ["/bin/cat"], cols: 80, rows: 24)
        client.disconnect()
    }

    /// The pid of the app's ControlMaster for the host (`ssh -O check`).
    private func masterPID(user: String, port: Int) -> pid_t? {
        let config = dir.appendingPathComponent("ssh_config").path
        let controlPath = dir.appendingPathComponent("app-ssh").path + "/cm-%C"
        guard let out = try? run("/usr/bin/ssh", ["-F", config, "-o", "ControlPath=\(controlPath)", "-o", "BatchMode=yes",
                                                   "-p", "\(port)", "-O", "check", "\(user)@127.0.0.1"], stderrToo: true) else {
            return nil
        }
        let text = String(decoding: out, as: UTF8.self)
        guard let range = text.range(of: "pid=") else { return nil }
        return pid_t(text[range.upperBound...].prefix { $0.isNumber })
    }

    @discardableResult
    private func run(_ path: String, _ args: [String], stderrToo: Bool = false) throws -> Data {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = stderrToo ? out : FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            throw NSError(domain: "test", code: Int(p.terminationStatus), userInfo: [NSLocalizedDescriptionKey: String(decoding: data, as: UTF8.self)])
        }
        return data
    }

    private func script(_ url: URL, _ body: String) throws {
        try body.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    private func sshdLog() -> String {
        (try? String(contentsOf: dir.appendingPathComponent("sshd.log"), encoding: .utf8)) ?? ""
    }

    private static func processes(naming needle: String) -> [pid_t] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-ax", "-o", "pid=,command="]
        let out = Pipe()
        p.standardOutput = out
        guard (try? p.run()) != nil else { return [] }
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        return text.split(separator: "\n").compactMap { line in
            guard line.contains(needle) else { return nil }
            return pid_t(line.split(separator: " ").first ?? "")
        }.filter { $0 != getpid() }
    }

    private static func acceptsTCP(port: Int) -> Bool {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        defer { Darwin.close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(port).bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        return withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        } == 0
    }

    private func runLoop(until timeout: TimeInterval, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    private func freePort() -> Int {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        defer { Darwin.close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        _ = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.getsockname(fd, $0, &len) }
        }
        return Int(UInt16(bigEndian: addr.sin_port))
    }
}
