import Foundation
import CoreFoundation
import CTerminal
import Darwin

/// Launches local PTYs off main. Completion transfers exclusive fd/child
/// ownership on the common main run loop; the shared lifecycle also tracks it.
final class PTYStartup {
    struct Request {
        let launcher: String?
        let shell, directory, paneID: String
        let integration: String?
        let environment: [String]
        var arguments: [String]? = nil
    }
    enum Result {
        case opened(fd: Int32, child: Int32)
        case failed(Int32)
        case discard(fd: Int32, child: Int32, error: Int32)
        case cancelled
    }
    final class Ticket {
        private let lock = NSLock()
        private var cancelled = false
        func cancel() { lock.lock(); cancelled = true; lock.unlock() }
        var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    }
    static let defaultReadinessTimeout: TimeInterval = 15
    static let shared = PTYStartup()
    let lifecycle: PTYShutdown
    private let queue = DispatchQueue(label: "fugue.pty-startup", qos: .userInitiated, attributes: .concurrent)
    private static let rawForkLock = NSLock()
    private let operation: (Request, () -> Bool) -> Result
    convenience init(lifecycle: PTYShutdown = .shared) {
        self.init(lifecycle: lifecycle, operationWithCancellation: { request, isCancelled in
            PTYStartup.launch(request, isCancelled: isCancelled)
        })
    }
    init(lifecycle: PTYShutdown = .shared, operation: @escaping (Request) -> Result) {
        self.lifecycle = lifecycle
        self.operation = { request, _ in operation(request) }
    }
    private init(lifecycle: PTYShutdown, operationWithCancellation: @escaping (Request, () -> Bool) -> Result) {
        self.lifecycle = lifecycle
        self.operation = operationWithCancellation
    }
    @discardableResult
    func start(_ request: Request, completion: @escaping (Result) -> Void) -> Ticket {
        let ticket = Ticket(), lifecycle = lifecycle, operation = operation
        lifecycle.beginStartup()
        queue.async {
            var result = ticket.isCancelled ? .cancelled : operation(request) { ticket.isCancelled }
            if case let .discard(fd, child, error) = result {
                lifecycle.close(fd: fd, child: child)
                result = (error == ECANCELED && ticket.isCancelled) ? .cancelled : .failed(error)
            }
            if ticket.isCancelled {
                if case let .opened(fd, child) = result { lifecycle.close(fd: fd, child: child) }
                result = .cancelled
            }
            let delivered = result
            CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
                completion(delivered)
                lifecycle.finishStartup()
            }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
        return ticket
    }
    static func launch(
        _ request: Request,
        readinessTimeout: TimeInterval = PTYStartup.defaultReadinessTimeout,
        isCancelled: () -> Bool = { false }
    ) -> Result {
        if isCancelled() { return .cancelled }
        var environment = request.environment.map { strdup($0) }
        defer { for pointer in environment { free(pointer) } }
        guard environment.allSatisfy({ $0 != nil }) else { return .failed(ENOMEM) }
        environment.append(nil)
        var child: Int32 = 0
        let needsForkLock = request.launcher == nil
        if needsForkLock { rawForkLock.lock() }
        let fd = environment.withUnsafeBufferPointer {
            environment in
            if let values = request.arguments {
                var arguments = values.map { strdup($0) }
                defer { for pointer in arguments { free(pointer) } }
                guard arguments.allSatisfy({ $0 != nil }) else { errno = ENOMEM; return Int32(-1) }
                arguments.append(nil)
                return arguments.withUnsafeBufferPointer {
                    tc_spawn_command_with_environment(request.launcher, request.shell, $0.baseAddress,
                        request.directory, request.paneID, 80, 24, request.integration, environment.baseAddress, &child)
                }
            }
            return tc_spawn_integrated_with_environment(request.launcher, request.shell, request.directory,
                request.paneID, 80, 24, request.integration, environment.baseAddress, &child)
        }
        if needsForkLock { rawForkLock.unlock() }
        guard fd >= 0 else { return .failed(errno) }
        // Do not deliver queued keys before the bootstrap has installed its
        // controlling TTY. The descriptor also becomes readable/HUP on failure.
        let startedAt = ProcessInfo.processInfo.systemUptime
        let deadline = startedAt + max(0, readinessTimeout)
        var hangup = false
        var cancelled = false
        while tcgetpgrp(fd) <= 0 {
            if isCancelled() { cancelled = true; break }
            let now = ProcessInfo.processInfo.systemUptime
            let remaining = deadline - now
            if remaining <= 0 { break }
            let sliceMs: Int32 = (now - startedAt) < 0.05 ? 1 : 5
            let timeoutMs = max(1, min(sliceMs, Int32((remaining * 1000.0).rounded(.up))))
            var state = pollfd(fd: fd, events: 0, revents: 0)
            if poll(&state, 1, timeoutMs) > 0 && state.revents & Int16(POLLHUP | POLLERR | POLLNVAL) != 0 {
                hangup = true
                break
            }
        }
        if cancelled { return .discard(fd: fd, child: child, error: ECANCELED) }
        if !hangup && tcgetpgrp(fd) <= 0 { return .discard(fd: fd, child: child, error: ETIMEDOUT) }
        return .opened(fd: fd, child: child)
    }
}
