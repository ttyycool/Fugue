import AppKit
import CTerminal
import Darwin
import Combine
import XCTest
@testable import Fugue

final class PTYStartupTests: XCTestCase {
    private var directory: URL!
    private var shell: String!
    override func setUpWithError() throws {
        _ = NSApplication.shared
        if ProcessInfo.processInfo.environment["FUGUE_BACKGROUND_FIXTURE"] == "1" { _ = NSApp.setActivationPolicy(.prohibited) }
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("FugueStartup-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let file = directory.appendingPathComponent("clean-shell")
        try "#!/bin/sh\nHISTFILE=/dev/null; export HISTFILE\nexec /bin/bash --noprofile --norc -i\n".write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        shell = file.path
    }
    override func tearDown() {
        let done = expectation(description: "Shared lifecycle drained")
        PTYShutdown.shared.whenFinished { done.fulfill() }
        wait(for: [done], timeout: 5)
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }
    private func drain(_ lifecycle: PTYShutdown) {
        let done = expectation(description: "Owned startup and shutdown drained")
        lifecycle.whenFinished { done.fulfill() }
        wait(for: [done], timeout: 5)
        XCTAssertFalse(lifecycle.hasPending)
    }
    func testBlockedStartupLeavesMainResponsiveAndPreservesQueuedUnicodeAndSize() throws {
        let lifecycle = PTYShutdown(), release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let started = expectation(description: "Worker entered"), responsive = expectation(description: "Main still runs")
        let startup = PTYStartup(lifecycle: lifecycle) { request in
            XCTAssertFalse(Thread.isMainThread); started.fulfill()
            _ = release.wait(timeout: .now() + 3)
            return PTYStartup.launch(request)
        }
        let pane = try TerminalPane(cwd: directory.path, shell: shell, deferredStartup: true, startup: startup)
        defer { pane.close(); drain(lifecycle) }
        XCTAssertTrue(pane.starting); XCTAssertTrue(pane.acceptsInput)
        let marker = "EARLY_你好_" + UUID().uuidString
        let committed = expectation(description: "Buffered bytes reach this PTY")
        let observation = pane.$reportedTitle.filter { $0 == marker }.prefix(1).sink { _ in committed.fulfill() }
        defer { observation.cancel() }
        pane.resize(columns: 97, rows: 31, cellWidth: 14, cellHeight: 28)
        pane.send(Data("builtin printf '\\033]2;\(marker)\\007'; stty size\r".utf8))
        XCTAssertGreaterThan(pane.pendingInputBytes, 0); XCTAssertFalse(pane.isWaitingToWrite)
        DispatchQueue.main.async { XCTAssertTrue(lifecycle.hasPending); responsive.fulfill() }
        wait(for: [started, responsive], timeout: 2)
        release.signal()
        wait(for: [committed], timeout: 3)
        let size = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in pane.capture().contains("31 97") }, object: nil)
        wait(for: [size], timeout: 3)
        XCTAssertFalse(pane.starting); XCTAssertEqual(pane.pendingInputBytes, 0)
    }
    func testCloseDuringLaunchDiscardsInputAndReapsLateChild() throws {
        let lifecycle = PTYShutdown(), release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let entered = expectation(description: "Worker blocked before child creation")
        let lock = NSLock()
        var launched: Int32 = 0
        let startup = PTYStartup(lifecycle: lifecycle) { request in
            entered.fulfill(); _ = release.wait(timeout: .now() + 3)
            let result = PTYStartup.launch(request)
            if case let .opened(_, child) = result { lock.lock(); launched = child; lock.unlock() }
            return result
        }
        let pane = try TerminalPane(cwd: directory.path, shell: shell, deferredStartup: true, startup: startup)
        wait(for: [entered], timeout: 2)
        pane.send(Data("never delivered\r".utf8)); pane.close()
        XCTAssertEqual(pane.pendingInputBytes, 0); XCTAssertFalse(pane.acceptsInput)
        release.signal(); drain(lifecycle)
        lock.lock(); let child = launched; lock.unlock()
        XCTAssertGreaterThan(child, 0)
        var status: Int32 = 0
        XCTAssertEqual(tc_child_status(child, &status), -1); XCTAssertEqual(errno, ECHILD)
    }
    func testEnvironmentSnapshotAndAsynchronousFailureDoNotRetainPendingInput() throws {
        let key = "FUGUE_STARTUP_FIXTURE", previous = ProcessInfo.processInfo.environment["FUGUE_STARTUP_FIXTURE"]
        setenv(key, "before", 1)
        defer { if let previous { setenv(key, previous, 1) } else { unsetenv(key) } }
        let lifecycle = PTYShutdown(), release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let startup = PTYStartup(lifecycle: lifecycle) { request in
            _ = release.wait(timeout: .now() + 3)
            XCTAssertTrue(request.environment.contains(key + "=before"))
            XCTAssertFalse(request.environment.contains(key + "=after"))
            return .failed(EMFILE)
        }
        let pane = try TerminalPane(cwd: directory.path, shell: shell, deferredStartup: true, startup: startup)
        defer { pane.close(); drain(lifecycle) }
        let failed = expectation(description: "Failure delivered once on main")
        pane.onStartupFailure = { _ in XCTAssertTrue(Thread.isMainThread); failed.fulfill() }
        setenv(key, "after", 1); pane.send(Data("queued".utf8)); release.signal()
        wait(for: [failed], timeout: 3)
        XCTAssertEqual(pane.exited, 127); XCTAssertFalse(pane.starting)
        XCTAssertFalse(pane.acceptsInput); XCTAssertEqual(pane.pendingInputBytes, 0)
    }
    func testRejectedOpenedDescriptorClosesBeforeLifecycleDrain() throws {
        var fds = [Int32](repeating: -1, count: 2)
        XCTAssertEqual(Darwin.pipe(&fds), 0)
        defer { Darwin.close(fds[1]) }
        let lifecycle = PTYShutdown()
        let startup = PTYStartup(lifecycle: lifecycle) { _ in .discard(fd: fds[0], child: 0, error: ETIMEDOUT) }
        let request = PTYStartup.Request(launcher: "unused", shell: "unused", directory: "/tmp", paneID: "fixture", integration: nil, environment: [])
        let rejected = expectation(description: "Readiness timeout transfers descriptor ownership")
        startup.start(request) { result in
            if case .failed(ETIMEDOUT) = result { rejected.fulfill() } else { XCTFail("Discard must be normalized") }
        }
        wait(for: [rejected], timeout: 2); drain(lifecycle)
        XCTAssertEqual(fcntl(fds[0], F_GETFD), -1); XCTAssertEqual(errno, EBADF)
    }
    func testApplicationQuitWaitsForPendingStartupWithoutOpeningAWindow() throws {
        let app = NSApplication.shared, lifecycle = PTYShutdown(), release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let startup = PTYStartup(lifecycle: lifecycle) { _ in
            _ = release.wait(timeout: .now() + 3); return .failed(ECANCELED)
        }
        let request = PTYStartup.Request(launcher: "unused", shell: "unused", directory: "/tmp", paneID: "fixture", integration: nil, environment: [])
        startup.start(request) { _ in }
        let delegate = AppDelegate(); delegate.shutdowns = lifecycle
        let quit = expectation(description: "Quit waits for startup ownership to settle")
        delegate.replyToTermination = { _, allow in XCTAssertTrue(allow); XCTAssertFalse(lifecycle.hasPending); quit.fulfill() }
        XCTAssertEqual(delegate.applicationShouldTerminate(app), .terminateLater)
        XCTAssertTrue(delegate.windows.isEmpty)
        release.signal(); wait(for: [quit], timeout: 3)
    }
    func testConcurrentStartupsDoNotBlockBehindASlowSiblingStartup() throws {
        let lifecycle = PTYShutdown()
        let slowEntered = expectation(description: "Slow startup worker entered")
        let releaseSlow = DispatchSemaphore(value: 0)
        defer { releaseSlow.signal() }

        var fds = [Int32](repeating: -1, count: 2)
        XCTAssertEqual(Darwin.pipe(&fds), 0)
        defer { Darwin.close(fds[1]) }

        let startup = PTYStartup(lifecycle: lifecycle) { request in
            if request.paneID == "slow" {
                slowEntered.fulfill()
                _ = releaseSlow.wait(timeout: .now() + 3)
                return .failed(ECANCELED)
            }
            return .opened(fd: fds[0], child: 0)
        }
        let slowReq = PTYStartup.Request(launcher: "unused", shell: "unused", directory: directory.path, paneID: "slow", integration: nil, environment: [])
        let fastReq = PTYStartup.Request(launcher: "unused", shell: "unused", directory: directory.path, paneID: "fast", integration: nil, environment: [])

        let slowDone = expectation(description: "Slow startup finishes after release")
        let fastDone = expectation(description: "Fast startup completes without waiting for slow sibling")
        startup.start(slowReq) { _ in slowDone.fulfill() }
        wait(for: [slowEntered], timeout: 2)

        startup.start(fastReq) { result in
            if case let .opened(fd, _) = result {
                Darwin.close(fd)
                fastDone.fulfill()
            } else {
                XCTFail("Expected fast request to succeed concurrently")
            }
        }
        wait(for: [fastDone], timeout: 1.0)
        releaseSlow.signal()
        wait(for: [slowDone], timeout: 3)
        drain(lifecycle)
    }
    func testReadinessWaitExceedingOneSecondSucceedsAndTicketCancelAbortsPromptly() throws {
        XCTAssertGreaterThanOrEqual(PTYStartup.defaultReadinessTimeout, 10)
        let launcher = try XCTUnwrap(TerminalPane.ptyBootstrapExecutable)
        let slowBootstrap = directory.appendingPathComponent("slow-bootstrap")
        let slowScript = "#!/bin/sh\nsleep 1.25\nexec \"\(launcher)\" \"$@\"\n"
        try slowScript.write(to: slowBootstrap, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: slowBootstrap.path)

        let lifecycle = PTYShutdown()
        let startup = PTYStartup(lifecycle: lifecycle)
        let slowRequest = PTYStartup.Request(
            launcher: slowBootstrap.path,
            shell: shell,
            directory: directory.path,
            paneID: UUID().uuidString,
            integration: nil,
            environment: ["FUGUE_PTY_BOOTSTRAP=1"]
        )
        let opened = expectation(description: "Bootstrap taking 1.25s completes instead of ETIMEDOUT")
        startup.start(slowRequest) { result in
            switch result {
            case let .opened(fd, child):
                lifecycle.close(fd: fd, child: child)
                opened.fulfill()
            default:
                XCTFail("Expected startup > 1s to open cleanly, got \(result)")
            }
        }
        wait(for: [opened], timeout: 6)

        let stallBootstrap = directory.appendingPathComponent("stall-bootstrap")
        try "#!/bin/sh\nsleep 8\n".write(to: stallBootstrap, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stallBootstrap.path)
        let stallRequest = PTYStartup.Request(
            launcher: stallBootstrap.path,
            shell: shell,
            directory: directory.path,
            paneID: UUID().uuidString,
            integration: nil,
            environment: ["FUGUE_PTY_BOOTSTRAP=1"]
        )
        let cancelled = expectation(description: "Cancelling ticket aborts long readiness wait promptly")
        let ticket = startup.start(stallRequest) { result in
            if case .cancelled = result {
                cancelled.fulfill()
            } else {
                XCTFail("Expected cancelled result, got \(result)")
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            ticket.cancel()
        }
        wait(for: [cancelled], timeout: 1.5)
        drain(lifecycle)
    }
}
