import Darwin
import Foundation
import os
import FugueControlProtocol

/// Shared, same-user newline-delimited JSON control server over `AF_UNIX` sockets.
/// Used by both `LocalControlServer` and `DebugControlServer` so both enforce private
/// parent ownership, `getpeereid` peer-UID matching, checked `fcntl(F_GETFL)` flags,
/// `EINTR`-safe bounded I/O, and thread-safe teardown.
final class UnixLineControlServer {
    enum ConnectionOutcome {
        /// Serialize and write a single NDJSON reply line, close the client descriptor, and release the concurrency slot.
        case reply([String: Any])
        /// The handler adopted ownership of the client descriptor (e.g. an event stream); release the slot without closing it.
        case handoff
    }

    typealias RequestHandler = (
        _ requestData: Data,
        _ clientFD: Int32,
        _ complete: @escaping (ConnectionOutcome) -> Void
    ) -> Void

    private struct LifecycleState {
        var listener: DispatchSourceRead?
        var bound = false
        var started = false
        var stopped = false
    }

    /// Atomic once-guard guaranteeing every accepted client descriptor and semaphore slot
    /// is released exactly once, even if the server stops or deallocates mid-request.
    private final class ClientResponder {
        private let fd: Int32
        private let slots: DispatchSemaphore
        private let queue: DispatchQueue
        private let protocolVersion: Int
        private let maximumResponse: Int
        private let completed = OSAllocatedUnfairLock(initialState: false)

        init(
            fd: Int32,
            slots: DispatchSemaphore,
            queue: DispatchQueue,
            protocolVersion: Int,
            maximumResponse: Int
        ) {
            self.fd = fd
            self.slots = slots
            self.queue = queue
            self.protocolVersion = protocolVersion
            self.maximumResponse = maximumResponse
        }

        deinit {
            let needsCleanup = completed.withLock { done -> Bool in
                if done { return false }
                done = true
                return true
            }
            if needsCleanup {
                Darwin.close(fd)
                slots.signal()
            }
        }

        func finish(_ outcome: ConnectionOutcome) {
            let claimed = completed.withLock { done -> Bool in
                if done { return false }
                done = true
                return true
            }
            guard claimed else { return }
            switch outcome {
            case .handoff:
                slots.signal()
            case .reply(let payload):
                let fd = self.fd
                let slots = self.slots
                let version = self.protocolVersion
                let maxResponse = self.maximumResponse
                queue.async {
                    defer {
                        Darwin.close(fd)
                        slots.signal()
                    }
                    var response = payload
                    response["protocol"] = version
                    guard var data = try? JSONSerialization.data(withJSONObject: response, options: [.sortedKeys]),
                          data.count <= maxResponse else { return }
                    data.append(10)
                    try? UnixLineControlServer.writeAll(data, to: fd)
                }
            }
        }

        func closeWithoutReply() {
            let claimed = completed.withLock { done -> Bool in
                if done { return false }
                done = true
                return true
            }
            guard claimed else { return }
            Darwin.close(fd)
            slots.signal()
        }
    }

    let path: String
    private let queue: DispatchQueue
    private let slots: DispatchSemaphore
    private let protocolVersion: Int
    private let maximumRequest: Int
    private let maximumResponse: Int
    private let state = OSAllocatedUnfairLock(initialState: LifecycleState())

    var isRunning: Bool {
        state.withLock { !$0.stopped && $0.bound }
    }

    init(
        path: String,
        queueLabel: String,
        protocolVersion: Int = 1,
        maximumRequest: Int = LocalControlSocket.maximumRequest,
        maximumResponse: Int = LocalControlSocket.maximumResponse,
        maxConcurrentClients: Int = 4,
        onErrorReplyOnEOF: Bool = false,
        requestHandler: @escaping RequestHandler
    ) throws {
        let effectiveMaxClients = max(1, maxConcurrentClients)
        self.path = path
        self.queue = DispatchQueue(label: queueLabel, attributes: .concurrent)
        self.slots = DispatchSemaphore(value: effectiveMaxClients)
        self.protocolVersion = protocolVersion
        self.maximumRequest = maximumRequest
        self.maximumResponse = maximumResponse

        try Self.checkParent(path)
        var address = try Self.address(path)
        guard Self.clearStaleSocket(path, address: address) else {
            throw LocalControlFailure("The control socket path is already in use")
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw LocalControlFailure("Cannot create the control socket")
        }
        var success = false
        defer {
            if !success { Darwin.close(fd) }
        }
        Self.configure(fd)
        let bindResult = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            throw LocalControlFailure("Cannot bind the control socket")
        }
        state.withLock { $0.bound = true }
        let backlog = Int32(min(128, max(32, effectiveMaxClients * 2)))
        guard chmod(path, 0o600) == 0, listen(fd, backlog) == 0 else {
            stop()
            throw LocalControlFailure("Cannot listen on the control socket")
        }
        Self.setNonBlocking(fd, enabled: true)

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        let slots = self.slots
        let workerQueue = self.queue
        let version = self.protocolVersion
        let maxReq = self.maximumRequest
        let maxResp = self.maximumResponse
        let acceptBurst = max(8, effectiveMaxClients)
        source.setEventHandler { [weak self] in
            guard self != nil else { return }
            // Bound each readiness turn; clients have a 3-second IO deadline.
            for _ in 0..<acceptBurst {
                let client = accept(fd, nil, nil)
                if client < 0 { break }
                guard slots.wait(timeout: .now() + .milliseconds(200)) == .success else {
                    Darwin.close(client)
                    continue
                }
                let responder = ClientResponder(
                    fd: client,
                    slots: slots,
                    queue: workerQueue,
                    protocolVersion: version,
                    maximumResponse: maxResp
                )
                workerQueue.async {
                    Self.configure(client)
                    Self.setNonBlocking(client, enabled: false)
                    guard Self.verifyPeerSameUser(client) else {
                        responder.finish(.reply(["ok": false, "error": "This connection belongs to another user"]))
                        return
                    }
                    do {
                        let line = try Self.readLine(client, maximum: maxReq)
                        requestHandler(line, client) { outcome in
                            responder.finish(outcome)
                        }
                    } catch let readError as LineReadError {
                        switch readError {
                        case .eof:
                            if onErrorReplyOnEOF {
                                responder.finish(.reply(["ok": false, "error": LocalControlFailure("Fugue did not reply before the connection deadline").localizedDescription]))
                            } else {
                                responder.closeWithoutReply()
                            }
                        case .tooLarge:
                            responder.finish(.reply(["ok": false, "error": "The control message is too large"]))
                        }
                    } catch {
                        responder.finish(.reply(["ok": false, "error": error.localizedDescription]))
                    }
                }
            }
        }
        source.setCancelHandler { Darwin.close(fd) }
        state.withLock { $0.listener = source }
        success = true
    }

    /// Resumes the accept dispatch source once the owning wrapper has finished initialization.
    func start() {
        let toResume = state.withLock { current -> DispatchSourceRead? in
            guard !current.stopped, !current.started else { return nil }
            current.started = true
            return current.listener
        }
        toResume?.resume()
    }

    func stop() {
        let (listener, wasStarted, shouldUnlink) = state.withLock { current -> (DispatchSourceRead?, Bool, Bool) in
            current.stopped = true
            let existing = current.listener
            current.listener = nil
            let started = current.started
            current.started = false
            let unlinkPath = current.bound
            current.bound = false
            return (existing, started, unlinkPath)
        }
        if let listener {
            listener.cancel()
            // A DispatchSource that was never resumed must be resumed before deallocation to avoid a libdispatch trap.
            if !wasStarted { listener.resume() }
        }
        if shouldUnlink {
            unlink(path)
        }
    }

    deinit {
        stop()
    }

    // MARK: - Shared POSIX Socket Primitives

    private enum LineReadError: Error {
        case eof
        case tooLarge
    }

    static func address(_ path: String) throws -> sockaddr_un {
        var value = sockaddr_un()
        value.sun_family = sa_family_t(AF_UNIX)
        value.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bytes = path.utf8CString
        guard !path.contains("\0"), bytes.count <= MemoryLayout.size(ofValue: value.sun_path) else {
            throw LocalControlFailure("The control socket path is too long")
        }
        withUnsafeMutableBytes(of: &value.sun_path) {
            $0.copyBytes(from: bytes.map { UInt8(bitPattern: $0) })
        }
        return value
    }

    static func owned(_ path: String, type: mode_t, privateMode: Bool = true) -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0 else { return false }
        return info.st_uid == getuid()
            && (info.st_mode & S_IFMT) == type
            && (!privateMode || (info.st_mode & 0o077) == 0)
    }

    /// True when `path` is free to bind. A fixed path (`control.sock` in a state directory) outlives a
    /// crashed instance, and binding it again failed until someone deleted the file by hand. A socket
    /// this user owns that refuses connections has no listener and is removed; one that accepts a
    /// connection belongs to a running instance and is left alone, as is anything that is not this
    /// user's socket (a regular file, a symlink, another user's socket).
    static func clearStaleSocket(_ path: String, address: sockaddr_un) -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0 else { return errno == ENOENT }
        guard info.st_uid == getuid(), (info.st_mode & S_IFMT) == S_IFSOCK else { return false }
        let probe = socket(AF_UNIX, SOCK_STREAM, 0)
        guard probe >= 0 else { return false }
        defer { Darwin.close(probe) }
        configure(probe)
        var target = address
        let connected = withUnsafePointer(to: &target) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(probe, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected != 0 else { return false }
        let failure = errno
        if failure == ENOENT { return true }
        guard failure == ECONNREFUSED else { return false }
        // Only the file that was probed: another instance may have replaced it in the meantime.
        var current = stat()
        guard lstat(path, &current) == 0 else { return errno == ENOENT }
        guard current.st_ino == info.st_ino, current.st_dev == info.st_dev else { return false }
        return unlink(path) == 0 || errno == ENOENT
    }

    static func checkParent(_ path: String) throws {
        guard owned(URL(fileURLWithPath: path).deletingLastPathComponent().path, type: S_IFDIR) else {
            throw LocalControlFailure("The control socket needs a private directory owned by this user")
        }
    }

    static func configure(_ fd: Int32) {
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var timeout = timeval(tv_sec: 3, tv_usec: 0)
        var enabled: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout.size(ofValue: enabled)))
    }

    static func setNonBlocking(_ fd: Int32, enabled: Bool) {
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0 else { return }
        let updated = enabled ? (flags | O_NONBLOCK) : (flags & ~O_NONBLOCK)
        _ = fcntl(fd, F_SETFL, updated)
    }

    static func verifyPeerSameUser(_ fd: Int32) -> Bool {
        var uid: uid_t = 0
        var gid: gid_t = 0
        return getpeereid(fd, &uid, &gid) == 0 && uid == getuid()
    }

    static func writeAll(_ data: Data, to fd: Int32) throws {
        guard !data.isEmpty else { return }
        try data.withUnsafeBytes { buffer in
            guard let baseAddress = buffer.baseAddress else { return }
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.write(fd, baseAddress.advanced(by: offset), buffer.count - offset)
                if count > 0 {
                    offset += count
                } else if count < 0 && errno == EINTR {
                    continue
                } else {
                    throw LocalControlFailure("The Fugue connection ended while writing")
                }
            }
        }
    }

    private static func readLine(_ fd: Int32, maximum: Int) throws -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while data.count <= maximum {
            let count = Darwin.read(fd, &buffer, min(buffer.count, maximum + 1 - data.count))
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { throw LineReadError.eof }
            data.append(buffer, count: count)
            if let end = data.firstIndex(of: 10) {
                guard end <= maximum else { break }
                return Data(data[..<end])
            }
        }
        throw LineReadError.tooLarge
    }

    static func read(_ fd: Int32, maximum: Int) throws -> Data {
        do {
            return try readLine(fd, maximum: maximum)
        } catch LineReadError.eof {
            throw LocalControlFailure("Fugue did not reply before the connection deadline")
        } catch LineReadError.tooLarge {
            throw LocalControlFailure("The control message is too large")
        }
    }
}
