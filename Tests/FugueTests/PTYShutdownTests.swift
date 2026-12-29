import AppKit
import Darwin
import XCTest
@testable import Fugue

final class PTYShutdownTests: XCTestCase {
    private func pipe() throws -> (Int32, Int32) {
        var descriptors = [Int32](repeating: -1, count: 2)
        guard Darwin.pipe(&descriptors) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        return (descriptors[0], descriptors[1])
    }

    private func application() throws -> NSApplication {
        let app = NSApplication.shared
        if ProcessInfo.processInfo.environment["FUGUE_BACKGROUND_FIXTURE"] == "1" {
            _ = app.setActivationPolicy(.prohibited)
            guard app.activationPolicy() == .prohibited else { throw NSError(domain: "PTYShutdownFixture", code: 1) }
            XCTAssertFalse(app.isActive)
        }
        return app
    }

    /// Starts `/bin/sh -c script ready extra…` as a child of this process and waits for it to create `ready`.
    private func spawn(_ script: String, _ extra: String...) throws -> pid_t {
        let ready = FileManager.default.temporaryDirectory.appendingPathComponent("fugue-shutdown-ready-" + UUID().uuidString).path
        defer { try? FileManager.default.removeItem(atPath: ready) }
        var arguments: [UnsafeMutablePointer<CChar>?] = (["/bin/sh", "-c", script, ready] + extra).map { strdup($0) } + [nil]
        defer { arguments.forEach { free($0) } }
        var child: pid_t = 0
        let result = posix_spawn(&child, "/bin/sh", nil, nil, &arguments, nil)
        guard result == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(result)) }
        guard pollUntil(timeout: 20, { FileManager.default.fileExists(atPath: ready) }) else {
            terminate(child)
            throw NSError(domain: "PTYShutdownFixture", code: 2)
        }
        return child
    }

    /// Kills and reaps `child` only while it is still this process's child: a reaped PID may be reused.
    private func terminate(_ child: pid_t) {
        var status: Int32 = 0
        guard waitpid(child, &status, WNOHANG) == 0 else { return }
        kill(child, SIGKILL)
        while waitpid(child, &status, 0) < 0 && errno == EINTR { }
    }

    /// True once `child` is reaped: a zombie still answers signal 0.
    private func isGone(_ child: pid_t) -> Bool { kill(child, 0) != 0 && errno == ESRCH }

    func testSlowExitTrapFinishesInsideTheCloseGrace() throws {
        let finished = FileManager.default.temporaryDirectory.appendingPathComponent("fugue-shutdown-trap-" + UUID().uuidString).path
        defer { try? FileManager.default.removeItem(atPath: finished) }
        // The trap outlasts the 0.5 s the child used to get, as a history save or session flush can.
        let child = try spawn("trap '/bin/sleep 1; : > \"$1\"; exit 0' HUP; : > \"$0\"; while :; do /bin/sleep 0.1; done", finished)
        defer { terminate(child) }
        let shutdown = PTYShutdown()
        shutdown.close(fd: -1, child: child)
        XCTAssertTrue(pollUntil(timeout: 30, pollInterval: 0.05) { !shutdown.hasPending })
        XCTAssertTrue(FileManager.default.fileExists(atPath: finished), "SIGKILL must not cut the exit trap short")
        XCTAssertTrue(isGone(child), "The child must be reaped once it exits")
    }

    func testChildIgnoringHangupIsKilledAfterTheGraceAndReaped() throws {
        let child = try spawn("trap '' HUP; : > \"$0\"; exec /bin/sleep 600")
        defer { terminate(child) }
        let shutdown = PTYShutdown(closeGrace: 0.5, quitGrace: 0.5)
        shutdown.close(fd: -1, child: child)
        XCTAssertTrue(pollUntil(timeout: 30, pollInterval: 0.05) { !shutdown.hasPending })
        XCTAssertTrue(isGone(child))
    }

    func testWaitingForTheDrainShortensTheGrace() throws {
        let child = try spawn("trap '' HUP; : > \"$0\"; exec /bin/sleep 600")
        defer { terminate(child) }
        let shutdown = PTYShutdown(closeGrace: 600, quitGrace: 0.5)
        shutdown.close(fd: -1, child: child)
        let drained = expectation(description: "Quit is not held for the whole close grace")
        shutdown.whenFinished { drained.fulfill() }
        wait(for: [drained], timeout: 60)
        XCTAssertTrue(isGone(child))
    }

    func testChildThatCannotBeKilledIsReapedLaterWithoutHoldingTheDrain() throws {
        let child = try spawn("trap '' HUP; : > \"$0\"; exec /bin/sleep 600")
        defer { terminate(child) }
        // What kill(2) answers for a setuid child such as sudo.
        let shutdown = PTYShutdown(closeGrace: 0.3, quitGrace: 0.3)
        shutdown.sendSignal = { _, _ in errno = EPERM; return -1 }
        shutdown.close(fd: -1, child: child)
        let drained = expectation(description: "A child that cannot be signalled does not hold the drain")
        shutdown.whenFinished { drained.fulfill() }
        wait(for: [drained], timeout: 30)
        XCTAssertEqual(kill(child, 0), 0, "The child was never signalled, so it is still running")
        XCTAssertEqual(kill(child, SIGKILL), 0)
        let reaped = pollUntil(timeout: 30, pollInterval: 0.05) { self.isGone(child) }
        let probe = kill(child, 0), probeError = errno
        XCTAssertTrue(reaped, "The child must be reaped when it exits later, not left a zombie (kill(pid, 0) = \(probe), errno \(probeError))")
    }

    func testBlockingShutdownRunsOffMainAndDrainNotificationWaits() throws {
        let (read, write) = try pipe()
        defer { Darwin.close(write) }
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let started = expectation(description: "Shutdown worker started")
        let mainResponsive = expectation(description: "Main queue remains responsive while shutdown is blocked")
        let finished = expectation(description: "Owned shutdown drained")
        let shutdown = PTYShutdown { descriptor, child in
            XCTAssertFalse(Thread.isMainThread)
            XCTAssertEqual(descriptor, read); XCTAssertEqual(child, 0)
            started.fulfill()
            _ = release.wait(timeout: .now() + 5)
            Darwin.close(descriptor)
        }
        shutdown.close(fd: read, child: 0)
        var notified = false
        shutdown.whenFinished { XCTAssertTrue(Thread.isMainThread); notified = true; finished.fulfill() }
        DispatchQueue.main.async {
            XCTAssertTrue(shutdown.hasPending)
            XCTAssertFalse(notified)
            mainResponsive.fulfill()
        }
        wait(for: [started, mainResponsive], timeout: 2)
        release.signal()
        wait(for: [finished], timeout: 3)
        XCTAssertFalse(shutdown.hasPending)
        let alreadyIdle = expectation(description: "Idle notification remains asynchronous")
        var returned = false
        shutdown.whenFinished { XCTAssertTrue(returned); XCTAssertTrue(Thread.isMainThread); alreadyIdle.fulfill() }
        returned = true
        wait(for: [alreadyIdle], timeout: 2)
    }

    func testTerminationWaitsForShutdownAndRepliesOnceWithoutOpeningNewWindows() throws {
        let app = try application()
        let (read, write) = try pipe()
        defer { Darwin.close(write) }
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let shutdown = PTYShutdown { descriptor, _ in
            _ = release.wait(timeout: .now() + 5)
            Darwin.close(descriptor)
        }
        shutdown.close(fd: read, child: 0)
        let delegate = AppDelegate()
        delegate.shutdowns = shutdown
        var replies = 0
        let terminated = expectation(description: "AppKit is allowed to terminate only after owned resources drain")
        delegate.replyToTermination = { [weak delegate] sender, allow in
            guard let delegate else { XCTFail("The pending delegate must remain alive"); terminated.fulfill(); return }
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertTrue(sender === app); XCTAssertTrue(allow)
            XCTAssertFalse(shutdown.hasPending)
            XCTAssertEqual(delegate.applicationShouldTerminate(sender), .terminateNow,
                           "A reentrant AppKit termination inquiry must accept the completed drain")
            replies += 1; terminated.fulfill()
        }
        XCTAssertEqual(delegate.applicationShouldTerminate(app), .terminateLater)
        XCTAssertEqual(delegate.applicationShouldTerminate(app), .terminateLater)
        XCTAssertTrue(delegate.terminationPending)
        XCTAssertEqual(replies, 0)
        let newWindow = NSMenuItem(title: "New Window", action: #selector(AppDelegate.newWindow(_:)), keyEquivalent: "n")
        XCTAssertFalse(delegate.validateMenuItem(newWindow))
        delegate.newWindow(nil)
        XCTAssertTrue(delegate.windows.isEmpty, "No test window or PTY may be created during pending termination")
        release.signal()
        wait(for: [terminated], timeout: 3)
        XCTAssertEqual(replies, 1)
        if ProcessInfo.processInfo.environment["FUGUE_BACKGROUND_FIXTURE"] == "1" { XCTAssertFalse(app.isActive) }
    }

    func testIdleApplicationTerminatesImmediatelyWithoutDeferredReply() throws {
        let app = try application()
        let delegate = AppDelegate()
        delegate.shutdowns = PTYShutdown()
        delegate.replyToTermination = { _, _ in XCTFail("An idle app does not need a deferred AppKit reply") }
        XCTAssertEqual(delegate.applicationShouldTerminate(app), .terminateNow)
        XCTAssertFalse(delegate.terminationPending)
        XCTAssertTrue(delegate.windows.isEmpty)
    }

    func testDrainReplyRunsInsideNestedMainRunLoopWithoutWaitingForMainDispatchBlock() throws {
        _ = try application()
        let (read, write) = try pipe()
        defer { Darwin.close(write) }
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let shutdown = PTYShutdown { descriptor, _ in
            _ = release.wait(timeout: .now() + 5)
            Darwin.close(descriptor)
        }
        shutdown.close(fd: read, child: 0)
        let completed = expectation(description: "Deferred quit can reply while its initiating main-dispatch block is still active")
        DispatchQueue.main.async {
            var replied = false
            shutdown.whenFinished { XCTAssertTrue(Thread.isMainThread); replied = true }
            release.signal()
            let deadline = Date().addingTimeInterval(1)
            while !replied && Date() < deadline { _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
            XCTAssertTrue(replied, "AppKit's nested termination loop must not wait on another block behind its current serial main-queue block")
            completed.fulfill()
        }
        wait(for: [completed], timeout: 3)
    }
}
