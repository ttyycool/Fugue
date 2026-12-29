import AppKit
import Combine
import CTerminal
import Darwin
import XCTest
@testable import Fugue

final class PTYSpawnTests: XCTestCase {
    private var directory: URL!
    private var executable: URL!
    private var canonicalDirectory: String!
    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("Fugue Spawn 空格 " + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let canonical = try XCTUnwrap(directory.path.withCString { realpath($0, nil) })
        canonicalDirectory = String(cString: canonical)
        directory = URL(fileURLWithPath: canonicalDirectory); free(canonical)
        executable = directory.appendingPathComponent("spawn-probe")
        let script = """
        #!/usr/bin/python3
        import json, os, signal, sys
        inherited_hup = signal.getsignal(signal.SIGHUP)
        inherited_int = signal.getsignal(signal.SIGINT)
        inherited_term_blocked = signal.SIGTERM in signal.pthread_sigmask(signal.SIG_BLOCK, [])
        def interrupted(*_): print('INTERRUPTED', flush=True)
        def resized(*_):
            size = os.get_terminal_size(0)
            print('SIZE:%dx%d' % (size.columns, size.lines), flush=True)
        signal.signal(signal.SIGINT, interrupted)
        signal.signal(signal.SIGWINCH, resized)
        size = os.get_terminal_size(0)
        print(json.dumps(dict(pid=os.getpid(), sid=os.getsid(0), pgrp=os.getpgrp(), foreground=os.tcgetpgrp(0),
            cwd=os.getcwd(), ttys=[os.ttyname(i) for i in range(3)], columns=size.columns, rows=size.lines,
            pane=os.environ['FUGUE_PANE'], term=os.environ['TERM'], program=os.environ['TERM_PROGRAM'],
            bootstrap='FUGUE_PTY_BOOTSTRAP' in os.environ, args=sys.argv[1:], inheritedHUP=inherited_hup,
            fds=sorted(int(name) for name in os.listdir('/dev/fd')),
            inheritedINTIgnored=inherited_int == signal.SIG_IGN, inheritedTERMBlocked=inherited_term_blocked)), flush=True)
        while True: signal.pause()
        """
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    }
    override func tearDown() {
        let drained = expectation(description: "Owned spawn fixtures reaped")
        PTYShutdown.shared.whenFinished { drained.fulfill() }
        wait(for: [drained], timeout: 5)
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }
    private func receive(_ fd: Int32, until predicate: (String) -> Bool) throws -> String {
        var data = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            let count = read(fd, &buffer, buffer.count)
            if count > 0 { data.append(contentsOf: buffer.prefix(count)) }
            let text = String(decoding: data, as: UTF8.self)
            if predicate(text) { return text }
            usleep(10_000)
        }
        throw NSError(domain: "PTYSpawnFixture", code: 1, userInfo: [NSLocalizedDescriptionKey: String(decoding: data, as: UTF8.self)])
    }
    func testSessionControllingTTYResizeAndInterruptUseOwnedChild() throws {
        var child: Int32 = 0
        let launcher = try XCTUnwrap(TerminalPane.ptyBootstrapExecutable)
        let fd = tc_spawn_integrated_with_launcher(launcher, executable.path, directory.path, "owned-spawn-probe", 80, 24, nil, &child)
        XCTAssertGreaterThanOrEqual(fd, 0); XCTAssertGreaterThan(child, 0)
        guard fd >= 0 else { return }
        defer { PTYShutdown.shared.close(fd: fd, child: child) }
        XCTAssertNotEqual(fcntl(fd, F_GETFD) & FD_CLOEXEC, 0)
        XCTAssertNotEqual(fcntl(fd, F_GETFL) & O_NONBLOCK, 0)
        let text = try receive(fd) { $0.utf8.contains(10) }
        let record = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(text.trimmingCharacters(in: .whitespacesAndNewlines).utf8)) as? [String: Any])
        for key in ["pid", "sid", "pgrp", "foreground"] { XCTAssertEqual(record[key] as? Int, Int(child), key) }
        XCTAssertEqual(record["cwd"] as? String, canonicalDirectory)
        let ttys = try XCTUnwrap(record["ttys"] as? [String]); XCTAssertEqual(Set(ttys).count, 1)
        XCTAssertEqual(record["columns"] as? Int, 80); XCTAssertEqual(record["rows"] as? Int, 24)
        XCTAssertEqual(record["pane"] as? String, "owned-spawn-probe")
        XCTAssertEqual(record["term"] as? String, "xterm-256color"); XCTAssertEqual(record["program"] as? String, "Fugue")
        XCTAssertEqual(record["bootstrap"] as? Bool, false)
        XCTAssertEqual(record["args"] as? [String], ["-l"])
        XCTAssertEqual(tc_resize_pty_cells(fd, 97, 31, 14, 28), 0)
        _ = try receive(fd) { $0.contains("SIZE:97x31") }
        var interrupt: UInt8 = 3
        XCTAssertEqual(write(fd, &interrupt, 1), 1)
        _ = try receive(fd) { $0.contains("INTERRUPTED") }
    }
    func testMissingLauncherReturnsNoChildAndChildFailureStatusesArePreserved() throws {
        var child: Int32 = 12345
        XCTAssertEqual(tc_spawn_integrated_with_launcher("/nonexistent/fugue-launcher", executable.path, directory.path, "bad-launcher", 80, 24, nil, &child), -1)
        XCTAssertEqual(errno, ENOENT); XCTAssertEqual(child, 0)
        let launcher = try XCTUnwrap(TerminalPane.ptyBootstrapExecutable)
        for (shell, cwd, expected) in [("/nonexistent/fugue-shell", directory.path, Int32(127)),
                                        (executable.path, directory.appendingPathComponent("missing").path, 126)] {
            let fd = tc_spawn_integrated_with_launcher(launcher, shell, cwd, "failed-bootstrap", 80, 24, nil, &child)
            XCTAssertGreaterThanOrEqual(fd, 0)
            guard fd >= 0 else { continue }
            var reaped = false
            defer { if reaped { close(fd) } else { PTYShutdown.shared.close(fd: fd, child: child) } }
            var status: Int32 = 0
            let deadline = Date().addingTimeInterval(3)
            while Date() < deadline {
                if tc_child_status(child, &status) == child { reaped = true; break }
                usleep(10_000)
            }
            XCTAssertTrue(reaped); XCTAssertEqual(status, expected)
        }
    }
    func testPTYChildResetsIgnoredAndBlockedParentSignals() throws {
        let launcher = try XCTUnwrap(TerminalPane.ptyBootstrapExecutable)
        for useLauncher in [true, false] {
        let previousHUP = signal(SIGHUP, SIG_IGN), previousINT = signal(SIGINT, SIG_IGN)
        var blocked = sigset_t(), previousMask = sigset_t()
        sigemptyset(&blocked); sigaddset(&blocked, SIGTERM)
        XCTAssertEqual(pthread_sigmask(SIG_BLOCK, &blocked, &previousMask), 0)
        var child: Int32 = 0
        let fd: Int32
        if useLauncher { fd = tc_spawn_integrated_with_launcher(launcher, executable.path, directory.path, "signal-reset-probe", 80, 24, nil, &child) }
        else { fd = tc_spawn_integrated_with_launcher(nil, executable.path, directory.path, "signal-reset-probe", 80, 24, nil, &child) }
        _ = signal(SIGHUP, previousHUP); _ = signal(SIGINT, previousINT)
        XCTAssertEqual(pthread_sigmask(SIG_SETMASK, &previousMask, nil), 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        guard fd >= 0 else { return }
        defer { PTYShutdown.shared.close(fd: fd, child: child) }
        let text = try receive(fd) { $0.utf8.contains(10) }
        let record = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(text.trimmingCharacters(in: .whitespacesAndNewlines).utf8)) as? [String: Any])
        XCTAssertEqual(record["inheritedHUP"] as? Int, 0)
        XCTAssertEqual(record["inheritedINTIgnored"] as? Bool, false)
        XCTAssertEqual(record["inheritedTERMBlocked"] as? Bool, false)
        }
    }
    func testPTYChildInheritsOnlyTheTerminal() throws {
        // A descriptor the app holds without FD_CLOEXEC, like the web terminal's listening socket
        // used to be, must not reach the shell on either spawn path.
        // Far above the probe's own descriptors (listdir opens the lowest free one).
        let opened = socket(AF_INET, SOCK_STREAM, 0)
        let leaked = fcntl(opened, F_DUPFD, 200)
        close(opened)
        XCTAssertGreaterThanOrEqual(leaked, 200)
        defer { close(leaked) }
        XCTAssertEqual(fcntl(leaked, F_GETFD) & FD_CLOEXEC, 0)
        let launcher = try XCTUnwrap(TerminalPane.ptyBootstrapExecutable)
        for useLauncher in [true, false] {
            var child: Int32 = 0
            let fd = useLauncher
                ? tc_spawn_integrated_with_launcher(launcher, executable.path, directory.path, "fd-probe", 80, 24, nil, &child)
                : tc_spawn_integrated_with_launcher(nil, executable.path, directory.path, "fd-probe", 80, 24, nil, &child)
            XCTAssertGreaterThanOrEqual(fd, 0)
            guard fd >= 0 else { continue }
            defer { PTYShutdown.shared.close(fd: fd, child: child) }
            let text = try receive(fd) { $0.utf8.contains(10) }
            let record = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(text.trimmingCharacters(in: .whitespacesAndNewlines).utf8)) as? [String: Any])
            let fds = try XCTUnwrap(record["fds"] as? [Int])
            XCTAssertFalse(fds.contains(Int(leaked)), "launcher=\(useLauncher) fds=\(fds)")
            // stdio plus the descriptor listdir itself opens.
            XCTAssertLessThanOrEqual(fds.filter { $0 > 2 }.count, 1, "launcher=\(useLauncher) fds=\(fds)")
        }
    }
    func testRequestedDirectoryDoesNotExposeTheBootstrapParentsDirectory() throws {
        _ = try XCTUnwrap(TerminalPane.ptyBootstrapExecutable)
        for _ in 0..<4 {
            let pane = try TerminalPane(cwd: directory.path, shell: "/bin/sh")
            XCTAssertEqual(URL(fileURLWithPath: pane.currentDirectory()).resolvingSymlinksInPath().path,
                           directory.resolvingSymlinksInPath().path)
            pane.close()
        }
    }
    func testIntegratedZshDirectoryAndForegroundJobWithPrivateStartup() throws {
        _ = NSApplication.shared
        if ProcessInfo.processInfo.environment["FUGUE_BACKGROUND_FIXTURE"] == "1" { _ = NSApp.setActivationPolicy(.prohibited) }
        let previous = ProcessInfo.processInfo.environment["ZDOTDIR"]
        setenv("ZDOTDIR", canonicalDirectory, 1)
        defer { if let previous { setenv("ZDOTDIR", previous, 1) } else { unsetenv("ZDOTDIR") } }
        try "HISTFILE=\"$ZDOTDIR/history\"; HISTSIZE=0; SAVEHIST=0\n".write(to: directory.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
        let readyMarker = "ZSH_BOOTSTRAP_" + UUID().uuidString
        try "builtin printf '\\033]2;\(readyMarker)\\007'\n".write(to: directory.appendingPathComponent(".zlogin"), atomically: true, encoding: .utf8)
        let pane = try TerminalPane(cwd: canonicalDirectory, shell: "/bin/zsh")
        defer { pane.close() }
        func awaitTitle(_ marker: String, send: String? = nil) {
            let ready = expectation(description: marker)
            let token = pane.$reportedTitle.filter { $0 == marker }.prefix(1).sink { _ in ready.fulfill() }
            defer { token.cancel() }
            if let send { pane.send(Data((send + "\r").utf8)) }
            wait(for: [ready], timeout: 5)
        }
        awaitTitle(readyMarker)
        let shellDirectory = directory.appendingPathComponent("shell-dir")
        let jobDirectory = directory.appendingPathComponent("job-dir")
        for url in [shellDirectory, jobDirectory] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false) }
        func quote(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let shellMarker = "SHELL_DIR_" + UUID().uuidString
        awaitTitle(shellMarker, send: "builtin cd \(quote(shellDirectory.path)) && builtin printf '\\033]2;\(shellMarker)\\007'")
        pane.cwd = "/tmp"
        XCTAssertEqual(pane.currentDirectory(), shellDirectory.path)
        let jobMarker = "JOB_DIR_" + UUID().uuidString
        awaitTitle(jobMarker, send: "(builtin cd \(quote(jobDirectory.path)); builtin printf '\\033]2;\(jobMarker)\\007'; /bin/sleep 5)")
        pane.cwd = "/tmp"
        XCTAssertEqual(pane.currentDirectory(), jobDirectory.path)
    }
}
