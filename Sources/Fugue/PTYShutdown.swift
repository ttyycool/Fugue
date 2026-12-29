import Foundation
import CoreFoundation
import CTerminal
import Darwin
import os

/// Owns detached PTY descriptors until signal/close/reap finishes. A closed pane
/// stops UI/input synchronously; potentially blocking kernel work stays here.
final class PTYShutdown {
    static let shared = PTYShutdown()
    /// How long a closed pane's child has after SIGHUP before SIGKILL: enough for a shell's exit
    /// trap or history save and for an agent CLI to flush its session state.
    static let closeGrace: TimeInterval = 5
    /// The same wait while quit waits on `whenFinished`, which has no deadline of its own: every
    /// child still gets this long after its SIGHUP, and a stubborn one cannot hold quit for longer.
    static let quitGrace: TimeInterval = 2
    /// How long a worker waits to reap a child it killed before handing it to `reapWhenExited`.
    static let killGrace: TimeInterval = 1
    private let group = DispatchGroup()
    private let queue = DispatchQueue(label: "fugue.pty-shutdown", qos: .userInitiated, attributes: .concurrent)
    private let closeGrace: TimeInterval
    private let quitGrace: TimeInterval
    private let operation: ((Int32, Int32) -> Void)?
    /// Delivers the fallback SIGKILL; tests substitute a refusal.
    var sendSignal: (Int32, Int32) -> Int32 = Darwin.kill
    /// Callers of `whenFinished` still waiting; workers use `quitGrace` while there are any.
    private let drainWaiters = OSAllocatedUnfairLock(initialState: 0)

    /// `operation` replaces the whole close/reap step in tests.
    init(closeGrace: TimeInterval = PTYShutdown.closeGrace, quitGrace: TimeInterval = PTYShutdown.quitGrace,
         operation: ((Int32, Int32) -> Void)? = nil) {
        self.closeGrace = closeGrace
        self.quitGrace = min(quitGrace, closeGrace)
        self.operation = operation
    }

    var hasPending: Bool { group.wait(timeout: .now()) != .success }

    // Startup stays in the same lifetime group until its descriptor is either
    // adopted on main or transferred into close/reap. Quit cannot race that handoff.
    func beginStartup() { group.enter() }
    func finishStartup() { group.leave() }

    func close(fd: Int32, child: Int32) {
        guard fd >= 0 || child > 0 else { return }
        group.enter()
        let group = group
        queue.async { [self] in
            defer { group.leave() }
            if let operation { operation(fd, child) } else { closeAndReap(fd: fd, child: child) }
        }
    }

    /// Always asynchronous on the main run loop. AppKit may enter a nested quit
    /// loop while the initiating serial main-dispatch block has not returned.
    /// Only quit waits here, so children still inside their grace period get `quitGrace` from now on.
    func whenFinished(_ action: @escaping () -> Void) {
        drainWaiters.withLock { $0 += 1 }
        group.notify(queue: queue) { [drainWaiters] in
            drainWaiters.withLock { $0 -= 1 }
            CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue, action)
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
    }

    private func closeAndReap(fd: Int32, child: Int32) {
        tc_close_pty(fd, child)
        guard child > 0 else { return }
        let hungUp = ProcessInfo.processInfo.systemUptime
        // A reaped/non-child PID must never receive the fallback signal.
        if Self.reap(child, before: { [self] in hungUp + (drainWaiters.withLock { $0 > 0 } ? quitGrace : closeGrace) }) { return }
        // A refused SIGKILL (EPERM: a setuid launch command such as sudo) cannot be waited out here.
        if sendSignal(child, SIGKILL) == 0 || errno == ESRCH {
            let killed = ProcessInfo.processInfo.systemUptime
            if Self.reap(child, before: { killed + Self.killGrace }) { return }
        }
        Self.reapWhenExited(child)
    }

    /// Polls until `child` is reaped or is no longer ours to reap; false when the deadline passes first.
    private static func reap(_ child: Int32, before deadline: () -> TimeInterval) -> Bool {
        var status: Int32 = 0
        while true {
            let result = tc_child_status(child, &status)
            if result < 0 && errno == EINTR { continue }
            if result != 0 { return true }
            if ProcessInfo.processInfo.systemUptime >= deadline() { return false }
            usleep(25_000)
        }
    }

    /// Not a background queue: in a busy process a low-priority reaper was not scheduled for tens of
    /// seconds, which left the child a zombie for as long.
    private static let reaperQueue = DispatchQueue(label: "fugue.pty-reaper", qos: .userInitiated)

    /// Reaps a child that outlived the waits above once it does exit, so it never stays a zombie,
    /// without holding a shutdown worker or the quit barrier until then.
    private static func reapWhenExited(_ child: Int32) {
        let source = DispatchSource.makeProcessSource(identifier: child, eventMask: .exit, queue: reaperQueue)
        let reap: (Bool) -> Void = { exited in
            // One reap only: afterwards the PID may belong to another child.
            guard !source.isCancelled else { return }
            var status: Int32 = 0
            var result: pid_t
            repeat { result = waitpid(child, &status, exited ? 0 : WNOHANG) } while result < 0 && errno == EINTR
            if result != 0 { source.cancel() }
        }
        source.setEventHandler { reap(true) }
        source.resume()
        // The child may have exited before the source armed, and a zombie must not depend on one
        // exit event arriving: keep asking, once a second, until it is reaped. Children that reach
        // this point are rare (a refused or ineffective SIGKILL), so the polling costs nothing.
        func poll() {
            reap(false)
            guard !source.isCancelled else { return }
            reaperQueue.asyncAfter(deadline: .now() + 1) { poll() }
        }
        reaperQueue.async { poll() }
    }
}
