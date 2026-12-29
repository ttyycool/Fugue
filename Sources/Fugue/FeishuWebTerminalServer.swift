import CryptoKit
import CTerminal
import Darwin
import Foundation
import os
import Security

struct FeishuWebTerminalLink: Equatable, Sendable {
    var url: String
    var paneID: UUID
    var writable: Bool
    var expiresAt: Date
}

/// Whose read-only access a view token carries. Each audience gets its own token for a pane, so
/// taking that access away (revoking a collaborator, turning guest viewing off) can invalidate
/// exactly the tokens it produced and close the connections using them.
enum FeishuWebTerminalViewAudience: Hashable, Sendable {
    /// A collaborator, identified by the `FeishuCollaboratorGrant.id` that authorised the link.
    case collaborator(grantID: String)
    /// Anyone admitted by `allowGuestReadOnlyWebTerminal`.
    case guest
}

/// Self-contained non-blocking HTTP + RFC 6455 WebSocket server delivering Fugue's live `xterm.js`
/// web terminal viewing and interactive control experience directly from `TerminalPane`s.
final class FeishuWebTerminalServer: @unchecked Sendable {
    typealias PaneLookup = @MainActor @Sendable (UUID) -> (pane: TerminalPane, title: String)?

    /// Typed out-of-band server→browser control messages delivered strictly as WebSocket text
    /// frames (`0x1`), completely isolated from raw PTY output delivered in binary frames (`0x2`).
    enum ControlMessage: Equatable, Sendable {
        case writePermission(Bool)
        case mobileInputMode(String)
        case gridOwner
        case gridPin(cols: Int, rows: Int)
        case gridFollower(cols: Int, rows: Int)
        case gridScaled(cols: Int, rows: Int)
        case history(prepended: Int)
        /// The answer to the page's `{"type":"ping"}` liveness check.
        case pong

        var jsonText: String {
            switch self {
            case .writePermission(let writable):
                return writable
                    ? #"{"botmux":"terminal.write","write":true}"#
                    : #"{"botmux":"terminal.write","write":false}"#
            case .mobileInputMode(let mode):
                let safe = (mode == "live") ? "live" : "buffer"
                return #"{"fugue":"wt.control","type":"mobile_input_mode","mode":"\#(safe)"}"#
            case .gridOwner:
                return #"{"fugue":"wt.control","type":"grid_owner"}"#
            case .gridPin(let cols, let rows):
                return #"{"fugue":"wt.control","type":"grid_pin","cols":\#(cols),"rows":\#(rows)}"#
            case .gridFollower(let cols, let rows):
                return #"{"fugue":"wt.control","type":"grid_follower","cols":\#(cols),"rows":\#(rows)}"#
            case .gridScaled(let cols, let rows):
                return #"{"fugue":"wt.control","type":"grid_scaled","cols":\#(cols),"rows":\#(rows)}"#
            case .history(let prepended):
                return #"{"fugue":"wt.control","type":"history","prepended":\#(max(0, prepended))}"#
            case .pong:
                return #"{"fugue":"wt.control","type":"pong"}"#
            }
        }
    }

    enum LiveStreamFrame: Equatable, Sendable {
        case ptyOutput(Data)
        case control(String)
    }

    struct Grant {
        var token: String
        var paneID: UUID
        var writable: Bool
        var expiresAt: Date
        var oneTimeTicket: Bool = false
        /// Owner-only: the token may open any pane and use `/nav` (switch and create sessions and tabs).
        /// Only ever writable, and only minted by `issueOneTimeTicketLink(workspace: true)` or permanent `/w` entry.
        var workspace: Bool = false
        /// Permanent Web Shell session grant (survives individual pane closure; revoked only when Web Shell is paused/rotated).
        var permanent: Bool = false
        /// A navigation ticket redeems into this existing workspace session instead of a new one.
        var sessionToken: String?
        /// Set on read-only view tokens issued to a collaborator or guest; `nil` for the owner's.
        var audience: FeishuWebTerminalViewAudience?
    }

    /// Non-blocking event-driven TCP connection managed by `DispatchSourceRead`/`DispatchSourceWrite`
    /// on the server's `ioQueue`, using `writev` for zero-copy WebSocket framing and bounded async drain.
    final class Connection: @unchecked Sendable {
        private static let maxOutboundBytes = 4 * 1024 * 1024
        private static let drainTimeout: TimeInterval = 5.0
        private static let closeDrainTimeout: TimeInterval = 1.0

        private struct Metadata {
            var closed = false
            var closing = false
            var webSocketUpgraded = false
            var closeFrameSent = false
            var scopedPaneID: UUID?
            var scopedWritable = false
            var scopedToken: String?
            var lastActivityTimestamp: TimeInterval = ProcessInfo.processInfo.systemUptime
        }

        private let metaLock = OSAllocatedUnfairLock(initialState: Metadata())
        private let writeLock = NSLock()
        let ioQueue: DispatchQueue
        let id = UUID().uuidString

        private var fd: Int32
        private var writeClosed = false
        private var outboundChunks: [Data] = []
        private var outboundHeadOffset = 0
        private var outboundBytes = 0
        private var closingAfterDrain = false
        private var writeSourceArmed = false

        // Accessed exclusively on `ioQueue`
        private var readSource: DispatchSourceRead?
        private var writeSource: DispatchSourceWrite?
        private var readSuspended = false
        private var writeSuspended = false
        private var fdOwnedBySources = false
        private var drainTimer: DispatchSourceTimer?
        private var headerTimer: DispatchSourceTimer?
        private var pingTimer: DispatchSourceTimer?
        private var onCloseCallback: (() -> Void)?
        private var didInvokeOnClose = false

        // Ordered per-connection @MainActor action queue (avoids DispatchSemaphore while preserving FIFO order)
        private let actionLock = OSAllocatedUnfairLock(initialState: (actions: [@MainActor @Sendable () -> Void](), draining: false))

        let isLoopbackPeer: Bool

        init(_ fd: Int32, ioQueue: DispatchQueue) {
            self.fd = fd
            self.ioQueue = ioQueue
            self.isLoopbackPeer = FeishuWebTerminalServer.isLoopbackPeer(fd)
        }

        deinit {
            let sock: Int32 = writeLock.withLock {
                let current = fd
                fd = -1
                writeClosed = true
                return current
            }
            // If `startIO` transferred ownership of `sock` to the sources' standalone refcounted
            // cancel handler, keep those cancel handlers intact and only resume/cancel any remaining
            // sources so libdispatch closes `sock` once kqueue deregistration finishes (no leak, no double-close).
            if let rs = readSource {
                rs.setEventHandler(handler: nil)
                if readSuspended {
                    readSuspended = false
                    rs.resume()
                }
                rs.cancel()
                readSource = nil
            }
            if let ws = writeSource {
                ws.setEventHandler(handler: nil)
                if writeSuspended {
                    writeSuspended = false
                    ws.resume()
                }
                ws.cancel()
                writeSource = nil
            }
            if !fdOwnedBySources && sock >= 0 {
                Darwin.close(sock)
            }
        }

        func scope(paneID: UUID, writable: Bool, token: String) {
            metaLock.withLock {
                $0.scopedPaneID = paneID
                $0.scopedWritable = writable
                $0.scopedToken = token
            }
        }

        var token: String? { metaLock.withLock { $0.scopedToken } }
        var paneID: UUID? { metaLock.withLock { $0.scopedPaneID } }
        var isWritable: Bool { metaLock.withLock { $0.scopedWritable } }
        var isClosed: Bool { metaLock.withLock { $0.closed } }

        func markActivity(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
            metaLock.withLock { $0.lastActivityTimestamp = now }
        }

        func idleDuration(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> TimeInterval {
            metaLock.withLock { max(0, now - $0.lastActivityTimestamp) }
        }

        func markWebSocketUpgraded() {
            metaLock.withLock { $0.webSocketUpgraded = true }
            writeLock.withLock {
                if fd >= 0 {
                    var keepAlive: Int32 = 1
                    setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &keepAlive, socklen_t(MemoryLayout<Int32>.size))
                }
            }
        }

        func beginAsyncClose() -> Bool {
            metaLock.withLock { state in
                if state.closed || state.closing { return false }
                state.closing = true
                return true
            }
        }

        /// Enqueues a `@MainActor` mutation for this connection, preserving strict FIFO order and
        /// coalescing rapid bursts into a single draining `Task { @MainActor }` without semaphores.
        /// Pending actions are dropped as soon as the connection closes so late input/grid_mode
        /// tasks can never re-claim grid ownership after disconnect cleanup.
        func enqueueMainActorAction(_ action: @escaping @MainActor @Sendable () -> Void) {
            guard !isClosed else { return }
            let shouldStart = actionLock.withLock { state -> Bool in
                guard !self.isClosed else { return false }
                state.actions.append(action)
                if state.draining { return false }
                state.draining = true
                return true
            }
            guard shouldStart else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                while true {
                    let batch = self.actionLock.withLock { state -> [@MainActor @Sendable () -> Void] in
                        if self.isClosed || state.actions.isEmpty {
                            state.actions.removeAll(keepingCapacity: false)
                            state.draining = false
                            return []
                        }
                        let taken = state.actions
                        state.actions.removeAll(keepingCapacity: true)
                        return taken
                    }
                    if batch.isEmpty { return }
                    for work in batch {
                        guard !self.isClosed else {
                            self.clearPendingMainActorActions()
                            return
                        }
                        work()
                    }
                }
            }
        }

        private func clearPendingMainActorActions() {
            actionLock.withLock { state in
                state.actions.removeAll(keepingCapacity: false)
            }
        }

        /// Starts non-blocking read/write `DispatchSource` monitoring on `ioQueue`. Must be called on `ioQueue`.
        func startIO(
            onReadable: @escaping (Data) -> Void,
            onEOFOrError: @escaping () -> Void,
            onClose: @escaping () -> Void
        ) {
            let sock = writeLock.withLock { fd }
            guard sock >= 0, !isClosed else {
                onClose()
                return
            }
            onCloseCallback = onClose
            fdOwnedBySources = true

            // Transfer `sock` ownership to a standalone refcounted closer independent of `self`
            // so `Darwin.close(sock)` is guaranteed to run after both kqueue sources cancel, even
            // if `Connection` deinits before the asynchronous cancel handlers execute.
            let cancelCounter = OSAllocatedUnfairLock(initialState: 2)
            let releaseFDOnCancel: @Sendable () -> Void = {
                let left = cancelCounter.withLock { c -> Int in
                    c -= 1
                    return c
                }
                if left == 0 && sock >= 0 {
                    Darwin.close(sock)
                }
            }

            let rs = DispatchSource.makeReadSource(fileDescriptor: sock, queue: ioQueue)
            rs.setEventHandler { [weak self] in
                guard let self, !self.isClosed else { return }
                self.drainReadableOnIOQueue(onReadable: onReadable, onEOFOrError: onEOFOrError)
            }
            rs.setCancelHandler(handler: releaseFDOnCancel)
            readSource = rs
            readSuspended = false

            let ws = DispatchSource.makeWriteSource(fileDescriptor: sock, queue: ioQueue)
            ws.setEventHandler { [weak self] in
                self?.flushOutboundOnIOQueue()
            }
            ws.setCancelHandler(handler: releaseFDOnCancel)
            writeSource = ws
            writeSuspended = true

            rs.resume()
        }

        func setOnClose(_ handler: @escaping () -> Void) {
            ioQueue.async { [weak self] in
                guard let self else { return }
                if self.didInvokeOnClose {
                    handler()
                } else {
                    let prev = self.onCloseCallback
                    self.onCloseCallback = {
                        prev?()
                        handler()
                    }
                }
            }
        }

        func setHeaderTimeout(seconds: TimeInterval, onTimeout: @escaping () -> Void) {
            cancelHeaderTimeoutOnIOQueue()
            let timer = DispatchSource.makeTimerSource(queue: ioQueue)
            timer.schedule(deadline: .now() + max(0.05, seconds))
            timer.setEventHandler { [weak self] in
                guard let self, !self.isClosed else { return }
                onTimeout()
            }
            headerTimer = timer
            timer.resume()
        }

        func cancelHeaderTimeoutOnIOQueue() {
            headerTimer?.cancel()
            headerTimer = nil
        }

        /// `isStillAuthorized` is asked on every tick, so a socket that only receives output (and
        /// therefore never has a client frame re-validated) is still closed when its grant expires
        /// or is revoked.
        func startPingTimerOnIOQueue(
            interval: TimeInterval,
            livenessTimeout: TimeInterval,
            isStillAuthorized: @escaping @Sendable () -> Bool = { true }
        ) {
            pingTimer?.cancel()
            let timer = DispatchSource.makeTimerSource(queue: ioQueue)
            timer.schedule(deadline: .now() + interval, repeating: interval)
            timer.setEventHandler { [weak self] in
                guard let self, !self.isClosed else { return }
                if !isStillAuthorized() {
                    self.sendCloseAndShutdown(code: 1008)
                    return
                }
                if self.idleDuration() >= livenessTimeout {
                    self.sendCloseAndShutdown(code: 1001)
                    return
                }
                if !self.sendWebSocketFrame(opcode: 0x9, payload: Data()) {
                    self.close()
                }
            }
            pingTimer = timer
            timer.resume()
        }

        private func drainReadableOnIOQueue(
            onReadable: (Data) -> Void,
            onEOFOrError: () -> Void
        ) {
            var scratch = [UInt8](repeating: 0, count: 16_384)
            var aggregated = Data()
            var hitEOFOrError = false

            while !isClosed {
                let sock = writeLock.withLock { fd }
                guard sock >= 0 else {
                    hitEOFOrError = true
                    break
                }
                let n = Darwin.read(sock, &scratch, scratch.count)
                if n > 0 {
                    aggregated.append(contentsOf: scratch.prefix(n))
                    // Yield back to parser periodically so large bursts are processed promptly
                    if aggregated.count >= 65_536 {
                        break
                    }
                } else if n == 0 {
                    hitEOFOrError = true
                    break
                } else {
                    let err = errno
                    if err == EINTR { continue }
                    if err == EAGAIN || err == EWOULDBLOCK {
                        break
                    }
                    FeishuWebTerminalServer.logFailure(
                        "reading a request failed: \(String(cString: strerror(err))) (errno \(err))"
                    )
                    hitEOFOrError = true
                    break
                }
            }

            if !aggregated.isEmpty && !isClosed {
                onReadable(aggregated)
            }
            if hitEOFOrError && !isClosed {
                onEOFOrError()
            }
        }

        /// Writes raw bytes non-blockingly using the connection's outbound buffer and `DispatchSourceWrite`.
        /// If `closeAfterDrain` is true, shuts down `SHUT_WR` and closes once all queued bytes flush.
        @discardableResult
        func enqueueWrite(_ data: Data, closeAfterDrain: Bool = false, drainTimeout: TimeInterval = Connection.drainTimeout) -> Bool {
            var shouldArmWrite = false
            var shouldCloseNow = false
            var shouldFailClose = false

            writeLock.lock()
            if writeClosed || closingAfterDrain || fd < 0 {
                writeLock.unlock()
                return false
            }
            if closeAfterDrain {
                closingAfterDrain = true
            }
            if outboundBytes + data.count > Self.maxOutboundBytes {
                writeClosed = true
                writeLock.unlock()
                ioQueue.async { self.closeNowOnIOQueue() }
                return false
            }

            if outboundChunks.isEmpty && !data.isEmpty {
                let writtenResult = writeSingleNonBlockingLocked(data)
                switch writtenResult {
                case .complete:
                    if closingAfterDrain {
                        _ = Darwin.shutdown(fd, SHUT_WR)
                        shouldCloseNow = true
                    }
                case .partial(let written):
                    let remainder = written > 0 ? Data(data.dropFirst(written)) : data
                    outboundChunks.append(remainder)
                    outboundHeadOffset = 0
                    outboundBytes += remainder.count
                    if !writeSourceArmed {
                        writeSourceArmed = true
                        shouldArmWrite = true
                    }
                case .failed:
                    writeClosed = true
                    shouldFailClose = true
                }
            } else if !data.isEmpty {
                outboundChunks.append(data)
                outboundBytes += data.count
                if !writeSourceArmed {
                    writeSourceArmed = true
                    shouldArmWrite = true
                }
            } else if closingAfterDrain && outboundChunks.isEmpty {
                _ = Darwin.shutdown(fd, SHUT_WR)
                shouldCloseNow = true
            }
            writeLock.unlock()

            if shouldFailClose {
                ioQueue.async { self.closeNowOnIOQueue() }
                return false
            }
            if shouldCloseNow {
                ioQueue.async { self.closeNowOnIOQueue() }
                return true
            }
            if shouldArmWrite || closeAfterDrain {
                ioQueue.async {
                    self.armWriteDrainOnIOQueue(closeAfterDrain: closeAfterDrain, timeout: drainTimeout)
                }
            }
            return true
        }

        /// Writes an RFC 6455 WebSocket frame using `writev` (2-segment gather write) so the payload
        /// is never copied into a combined buffer on the fast path.
        @discardableResult
        func sendWebSocketFrame(opcode: UInt8, payload: Data, closeAfterDrain: Bool = false) -> Bool {
            var headerBytes = [UInt8]()
            headerBytes.reserveCapacity(10)
            headerBytes.append(0x80 | (opcode & 0x0F))
            let len = payload.count
            if len < 126 {
                headerBytes.append(UInt8(len))
            } else if len <= 65_535 {
                headerBytes.append(126)
                headerBytes.append(UInt8((len >> 8) & 0xFF))
                headerBytes.append(UInt8(len & 0xFF))
            } else {
                headerBytes.append(127)
                var be = UInt64(len).bigEndian
                withUnsafeBytes(of: &be) { headerBytes.append(contentsOf: $0) }
            }

            let totalLen = headerBytes.count + payload.count
            var shouldArmWrite = false
            var shouldCloseNow = false
            var shouldFailClose = false

            writeLock.lock()
            if writeClosed || closingAfterDrain || fd < 0 {
                writeLock.unlock()
                return false
            }
            if closeAfterDrain {
                closingAfterDrain = true
            }
            if outboundBytes + totalLen > Self.maxOutboundBytes {
                writeClosed = true
                writeLock.unlock()
                ioQueue.async { self.closeNowOnIOQueue() }
                return false
            }

            if outboundChunks.isEmpty {
                let result = writevFrameNonBlockingLocked(header: headerBytes, payload: payload)
                switch result {
                case .complete:
                    if closingAfterDrain {
                        _ = Darwin.shutdown(fd, SHUT_WR)
                        shouldCloseNow = true
                    }
                case .partial(let written):
                    if written < headerBytes.count {
                        let remHeader = Data(headerBytes[written...])
                        outboundChunks.append(remHeader)
                        outboundBytes += remHeader.count
                        if !payload.isEmpty {
                            outboundChunks.append(payload)
                            outboundBytes += payload.count
                        }
                    } else {
                        let payloadOffset = written - headerBytes.count
                        if payloadOffset < payload.count {
                            let remPayload = Data(payload.dropFirst(payloadOffset))
                            outboundChunks.append(remPayload)
                            outboundBytes += remPayload.count
                        }
                    }
                    outboundHeadOffset = 0
                    if !writeSourceArmed {
                        writeSourceArmed = true
                        shouldArmWrite = true
                    }
                case .failed:
                    writeClosed = true
                    shouldFailClose = true
                }
            } else {
                outboundChunks.append(Data(headerBytes))
                if !payload.isEmpty {
                    outboundChunks.append(payload)
                }
                outboundBytes += totalLen
                if !writeSourceArmed {
                    writeSourceArmed = true
                    shouldArmWrite = true
                }
            }
            writeLock.unlock()

            if shouldFailClose {
                ioQueue.async { self.closeNowOnIOQueue() }
                return false
            }
            if shouldCloseNow {
                ioQueue.async { self.closeNowOnIOQueue() }
                return true
            }
            if shouldArmWrite || closeAfterDrain {
                let timeout = closeAfterDrain ? Self.closeDrainTimeout : Self.drainTimeout
                ioQueue.async {
                    self.armWriteDrainOnIOQueue(closeAfterDrain: closeAfterDrain, timeout: timeout)
                }
            }
            return true
        }

        @discardableResult
        func sendWebSocketText(_ string: String) -> Bool {
            sendWebSocketFrame(opcode: 0x1, payload: Data(string.utf8))
        }

        @discardableResult
        func sendWebSocketBinary(_ data: Data) -> Bool {
            sendWebSocketFrame(opcode: 0x2, payload: data)
        }

        /// Non-blocking close: sends RFC 6455 close frame (if upgraded) and schedules clean shutdown
        /// without ever blocking the caller (safe to invoke directly from `@MainActor`).
        func sendCloseAndShutdown(code: UInt16) {
            let shouldSendFrame = metaLock.withLock { state -> Bool in
                let send = state.webSocketUpgraded && !state.closed && !state.closeFrameSent
                if send { state.closeFrameSent = true }
                return send
            }
            if shouldSendFrame {
                let payload = Data([UInt8((code >> 8) & 0xFF), UInt8(code & 0xFF)])
                if !sendWebSocketFrame(opcode: 0x8, payload: payload, closeAfterDrain: true) {
                    close()
                }
            } else {
                close()
            }
        }

        func enqueueMobileInputModeBroadcast(_ mode: String) {
            guard !isClosed else { return }
            let controlJSON = ControlMessage.mobileInputMode(mode).jsonText
            ioQueue.async { [weak self] in
                guard let self, !self.isClosed else { return }
                if !self.sendWebSocketText(controlJSON) {
                    self.closeNowOnIOQueue()
                }
            }
        }

        func close() {
            let alreadyClosed = metaLock.withLock { state -> Bool in
                if state.closed { return true }
                state.closed = true
                return false
            }
            if alreadyClosed { return }
            clearPendingMainActorActions()
            ioQueue.async {
                self.closeNowOnIOQueue()
            }
        }

        private enum NonBlockingWriteResult {
            case complete
            case partial(Int)
            case failed
        }

        private func writeSingleNonBlockingLocked(_ data: Data) -> NonBlockingWriteResult {
            guard fd >= 0 else { return .failed }
            return data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress, raw.count > 0 else { return .complete }
                var offset = 0
                while offset < raw.count {
                    let w = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                    if w > 0 {
                        offset += w
                    } else if w == 0 {
                        return .failed
                    } else {
                        let err = errno
                        if err == EINTR { continue }
                        if err == EAGAIN || err == EWOULDBLOCK {
                            return .partial(offset)
                        }
                        return .failed
                    }
                }
                return .complete
            }
        }

        private func writevFrameNonBlockingLocked(header: [UInt8], payload: Data) -> NonBlockingWriteResult {
            guard fd >= 0 else { return .failed }
            let total = header.count + payload.count
            if payload.isEmpty {
                return header.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return .complete }
                    var offset = 0
                    while offset < raw.count {
                        let w = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                        if w > 0 {
                            offset += w
                        } else if w == 0 {
                            return .failed
                        } else {
                            let err = errno
                            if err == EINTR { continue }
                            if err == EAGAIN || err == EWOULDBLOCK { return .partial(offset) }
                            return .failed
                        }
                    }
                    return .complete
                }
            }

            return header.withUnsafeBytes { hdrRaw in
                payload.withUnsafeBytes { payRaw in
                    guard let hdrBase = hdrRaw.baseAddress, let payBase = payRaw.baseAddress else {
                        return .complete
                    }
                    var writtenTotal = 0
                    while writtenTotal < total {
                        var iovs: (iovec, iovec) = (
                            iovec(iov_base: nil, iov_len: 0),
                            iovec(iov_base: nil, iov_len: 0)
                        )
                        let iovCount: Int32
                        if writtenTotal < header.count {
                            iovs.0 = iovec(
                                iov_base: UnsafeMutableRawPointer(mutating: hdrBase.advanced(by: writtenTotal)),
                                iov_len: header.count - writtenTotal
                            )
                            iovs.1 = iovec(
                                iov_base: UnsafeMutableRawPointer(mutating: payBase),
                                iov_len: payload.count
                            )
                            iovCount = 2
                        } else {
                            let pOff = writtenTotal - header.count
                            iovs.0 = iovec(
                                iov_base: UnsafeMutableRawPointer(mutating: payBase.advanced(by: pOff)),
                                iov_len: payload.count - pOff
                            )
                            iovCount = 1
                        }
                        let w = withUnsafeMutablePointer(to: &iovs) { ptr in
                            ptr.withMemoryRebound(to: iovec.self, capacity: 2) { iovPtr in
                                Darwin.writev(fd, iovPtr, iovCount)
                            }
                        }
                        if w > 0 {
                            writtenTotal += w
                        } else if w == 0 {
                            return .failed
                        } else {
                            let err = errno
                            if err == EINTR { continue }
                            if err == EAGAIN || err == EWOULDBLOCK {
                                return .partial(writtenTotal)
                            }
                            return .failed
                        }
                    }
                    return .complete
                }
            }
        }

        private func armWriteDrainOnIOQueue(closeAfterDrain: Bool, timeout: TimeInterval) {
            if closeAfterDrain && drainTimer == nil {
                let timer = DispatchSource.makeTimerSource(queue: ioQueue)
                timer.schedule(deadline: .now() + timeout)
                timer.setEventHandler { [weak self] in
                    self?.closeNowOnIOQueue()
                }
                drainTimer = timer
                timer.resume()
            }
            if let ws = writeSource, writeSuspended {
                writeSuspended = false
                ws.resume()
            }
            flushOutboundOnIOQueue()
        }

        private func flushOutboundOnIOQueue() {
            var shouldClose = false
            var queueEmptied = false

            writeLock.lock()
            if writeClosed || fd < 0 {
                writeLock.unlock()
                closeNowOnIOQueue()
                return
            }

            while !outboundChunks.isEmpty {
                let head = outboundChunks[0]
                let remaining = head.count - outboundHeadOffset
                if remaining <= 0 {
                    outboundChunks.removeFirst()
                    outboundHeadOffset = 0
                    continue
                }
                let (written, err): (Int, Int32) = head.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return (remaining, 0) }
                    let w = Darwin.write(fd, base.advanced(by: outboundHeadOffset), remaining)
                    return (w, w < 0 ? errno : 0)
                }
                if written > 0 {
                    outboundHeadOffset += written
                    outboundBytes = max(0, outboundBytes - written)
                    if outboundHeadOffset >= head.count {
                        outboundChunks.removeFirst()
                        outboundHeadOffset = 0
                    }
                } else if written == 0 {
                    writeClosed = true
                    shouldClose = true
                    break
                } else {
                    if err == EINTR { continue }
                    if err == EAGAIN || err == EWOULDBLOCK {
                        break
                    }
                    writeClosed = true
                    shouldClose = true
                    break
                }
            }

            if !shouldClose && outboundChunks.isEmpty {
                queueEmptied = true
                writeSourceArmed = false
                if closingAfterDrain {
                    _ = Darwin.shutdown(fd, SHUT_WR)
                    shouldClose = true
                }
            }
            writeLock.unlock()

            if shouldClose {
                closeNowOnIOQueue()
            } else if queueEmptied, let ws = writeSource, !writeSuspended {
                ws.suspend()
                writeSuspended = true
            }
        }

        func closeNowOnIOQueue() {
            metaLock.withLock { $0.closed = true }
            clearPendingMainActorActions()

            headerTimer?.cancel()
            headerTimer = nil
            pingTimer?.cancel()
            pingTimer = nil
            drainTimer?.cancel()
            drainTimer = nil

            writeLock.lock()
            writeClosed = true
            outboundChunks.removeAll(keepingCapacity: false)
            outboundHeadOffset = 0
            outboundBytes = 0
            let currentFD = fd
            fd = -1
            writeLock.unlock()

            if currentFD >= 0 {
                _ = Darwin.shutdown(currentFD, SHUT_RDWR)
            }

            if let rs = readSource {
                if readSuspended {
                    readSuspended = false
                    rs.resume()
                }
                rs.cancel()
                readSource = nil
            }
            if let ws = writeSource {
                if writeSuspended {
                    writeSuspended = false
                    ws.resume()
                }
                ws.cancel()
                writeSource = nil
            }
            if !fdOwnedBySources && currentFD >= 0 {
                Darwin.close(currentFD)
            }

            if !didInvokeOnClose {
                didInvokeOnClose = true
                let cb = onCloseCallback
                onCloseCallback = nil
                cb?()
            }
        }
    }

    /// Buffers PTY output and resize notifications while initial handshake frames (1–4) are being transmitted,
    /// then switches atomically to live streaming with leading-edge immediate dispatch and 10 ms / 64 KB burst
    /// coalescing while preserving valid UTF-8 codepoint boundaries and output/resize ordering.
    ///
    /// PTY bytes are emitted strictly in binary WebSocket frames (`LiveStreamFrame.ptyOutput`), while
    /// geometry/ownership updates are emitted out-of-band as JSON text frames (`LiveStreamFrame.control`).
    /// DEC Mode 2026 (`\x1b[?2026h` / `\x1b[?2026l`) state is tracked incrementally in O(chunk) and UTF-8
    /// boundary slicing runs outside `lock` so MainActor `enqueueOutput` never stalls behind decoding.
    final class LiveStreamRelay: @unchecked Sendable {
        private enum QueuedEvent {
            case output(Data)
            case resize(cols: Int, rows: Int)
            case ownership(pinFixedGrid: Bool, cols: Int, rows: Int)
        }

        private static let syncPrefixBytes: [UInt8] = [0x1B, 0x5B, 0x3F, 0x32, 0x30, 0x32, 0x36] // \x1b[?2026
        private static let bsuFinalByte: UInt8 = 0x68 // 'h'
        private static let esuFinalByte: UInt8 = 0x6C // 'l'

        static let defaultCoalesceWindow: TimeInterval = 0.010
        static let defaultCoalesceMaxBytes = 64 * 1024
        private static let maxQueuedBytes = 2 * 1024 * 1024
        private static let defaultMaxLivePendingBytes = 4 * 1024 * 1024

        private let lock = NSLock()
        private let sendQueue = DispatchQueue(label: "fugue.feishu.webterm.relay", qos: .userInitiated)
        private let coalesceWindow: TimeInterval
        private let coalesceMaxBytes: Int
        private let maxLivePendingBytes: Int
        private let clock: @Sendable () -> TimeInterval
        private let isOpen: @Sendable () -> Bool
        private let sendFrame: @Sendable (LiveStreamFrame) -> Bool
        private let onSlowClient: @Sendable () -> Void
        private let onSendFailure: @Sendable () -> Void

        // Protected by `lock`
        private var buffering = true
        private var stopped = false
        /// Latest enqueued ownership state so immediate post-toggle resizes / dedups stay race-free.
        private var desiredPinFixedGrid = true
        private var pendingEvents: [QueuedEvent] = []
        private var pendingBytes = 0
        private var inFlightBytes = 0
        private var flushScheduled = false
        private var flushTimer: DispatchSourceTimer?
        private var lastLiveFlushUptime: TimeInterval = -.infinity
        /// Incremental O(chunk) DEC Mode 2026 parser state for currently buffered live output.
        private var inSyncUpdate = false
        private var syncMatchProgress: Int = 0

        // Owned exclusively by the active drain path (`flushAndBeginLiveStreaming` while `buffering == true`,
        // then `drainPendingOnSendQueue` on serial `sendQueue` after `buffering == false`) — never touched under `lock`.
        private var effectivePinFixedGrid = true
        private var utf8Tail = Data()

        convenience init(connection: Connection) {
            self.init(
                coalesceWindow: Self.defaultCoalesceWindow,
                coalesceMaxBytes: Self.defaultCoalesceMaxBytes,
                maxLivePendingBytes: Self.defaultMaxLivePendingBytes,
                clock: { ProcessInfo.processInfo.systemUptime },
                isOpen: { [weak connection] in
                    guard let connection else { return false }
                    return !connection.isClosed
                },
                sendFrame: { [weak connection] frame in
                    guard let connection, !connection.isClosed else { return false }
                    switch frame {
                    case .ptyOutput(let bytes):
                        return connection.sendWebSocketBinary(bytes)
                    case .control(let json):
                        return connection.sendWebSocketText(json)
                    }
                },
                onSlowClient: { [weak connection] in
                    connection?.sendCloseAndShutdown(code: 1001)
                },
                onSendFailure: { [weak connection] in
                    connection?.close()
                }
            )
        }

        init(
            coalesceWindow: TimeInterval = LiveStreamRelay.defaultCoalesceWindow,
            coalesceMaxBytes: Int = LiveStreamRelay.defaultCoalesceMaxBytes,
            maxLivePendingBytes: Int = LiveStreamRelay.defaultMaxLivePendingBytes,
            clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
            isOpen: @escaping @Sendable () -> Bool = { true },
            sendFrame: @escaping @Sendable (LiveStreamFrame) -> Bool,
            onSlowClient: @escaping @Sendable () -> Void = {},
            onSendFailure: @escaping @Sendable () -> Void = {}
        ) {
            self.coalesceWindow = max(0, coalesceWindow)
            self.coalesceMaxBytes = max(1, coalesceMaxBytes)
            self.maxLivePendingBytes = max(1, maxLivePendingBytes)
            self.clock = clock
            self.isOpen = isOpen
            self.sendFrame = sendFrame
            self.onSlowClient = onSlowClient
            self.onSendFailure = onSendFailure
        }

        deinit {
            flushTimer?.cancel()
        }

        func stop() {
            lock.lock()
            stopped = true
            buffering = false
            pendingEvents.removeAll(keepingCapacity: false)
            pendingBytes = 0
            inSyncUpdate = false
            syncMatchProgress = 0
            let timer = flushTimer
            flushTimer = nil
            lock.unlock()
            timer?.cancel()
        }

        /// Advances the incremental DEC Mode 2026 (`\x1b[?2026h` / `\x1b[?2026l`) state machine in O(chunk.count).
        /// Uses `memchr` to skip non-ESC spans at native speed when not mid-sequence.
        private func updateSyncUpdateStateLocked(scanning chunk: Data) {
            chunk.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Void in
                guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                let count = raw.count
                var i = 0
                let prefix = Self.syncPrefixBytes
                let prefixLen = prefix.count

                while i < count {
                    if syncMatchProgress == 0 {
                        guard let found = memchr(base.advanced(by: i), 0x1B, count - i) else {
                            return
                        }
                        let foundPtr = UnsafePointer(found.assumingMemoryBound(to: UInt8.self))
                        let escIndex = base.distance(to: foundPtr)
                        syncMatchProgress = 1
                        i = escIndex + 1
                        continue
                    }

                    let byte = base[i]
                    if syncMatchProgress == prefixLen {
                        if byte == Self.bsuFinalByte {
                            inSyncUpdate = true
                            syncMatchProgress = 0
                        } else if byte == Self.esuFinalByte {
                            inSyncUpdate = false
                            syncMatchProgress = 0
                        } else {
                            syncMatchProgress = (byte == 0x1B) ? 1 : 0
                        }
                    } else if byte == prefix[syncMatchProgress] {
                        syncMatchProgress += 1
                    } else {
                        syncMatchProgress = (byte == 0x1B) ? 1 : 0
                    }
                    i += 1
                }
            }
        }

        private func appendOutputLocked(_ chunk: Data, trackSync: Bool) {
            if let last = pendingEvents.popLast() {
                if case .output(var existing) = last {
                    existing.append(chunk)
                    pendingEvents.append(.output(existing))
                } else {
                    pendingEvents.append(last)
                    pendingEvents.append(.output(chunk))
                }
            } else {
                pendingEvents.append(.output(chunk))
            }
            pendingBytes += chunk.count
            if trackSync {
                updateSyncUpdateStateLocked(scanning: chunk)
            }
        }

        private func appendResizeLocked(cols: Int, rows: Int) {
            if case .resize = pendingEvents.last {
                pendingEvents[pendingEvents.count - 1] = .resize(cols: cols, rows: rows)
            } else {
                pendingEvents.append(.resize(cols: cols, rows: rows))
            }
        }

        private func appendOwnershipLocked(pinFixedGrid: Bool, cols: Int, rows: Int) {
            if case .ownership = pendingEvents.last {
                pendingEvents[pendingEvents.count - 1] = .ownership(pinFixedGrid: pinFixedGrid, cols: cols, rows: rows)
            } else {
                pendingEvents.append(.ownership(pinFixedGrid: pinFixedGrid, cols: cols, rows: rows))
            }
        }

        private func trimBufferedEventsLocked() {
            while pendingBytes > Self.maxQueuedBytes, !pendingEvents.isEmpty {
                let excess = pendingBytes - Self.maxQueuedBytes
                let first = pendingEvents.removeFirst()
                switch first {
                case .output(let data):
                    if data.count <= excess {
                        pendingBytes = max(0, pendingBytes - data.count)
                    } else {
                        var dropCount = excess
                        var skippedContinuations = 0
                        while dropCount < data.count && skippedContinuations < 3 && (data[data.startIndex + dropCount] & 0xC0) == 0x80 {
                            dropCount += 1
                            skippedContinuations += 1
                        }
                        let kept = Data(data.dropFirst(dropCount))
                        if !kept.isEmpty {
                            pendingEvents.insert(.output(kept), at: 0)
                        }
                        pendingBytes = max(0, pendingBytes - dropCount)
                    }
                case .resize, .ownership:
                    continue
                }
            }
        }

        private func armTimerLocked() {
            guard flushTimer == nil, !stopped, !flushScheduled, !pendingEvents.isEmpty else { return }
            let timer = DispatchSource.makeTimerSource(queue: sendQueue)
            let delayNs = max(1, Int(coalesceWindow * 1_000_000_000))
            timer.schedule(deadline: .now() + .nanoseconds(delayNs), leeway: .milliseconds(1))
            timer.setEventHandler { [weak self, weak timer] in
                guard let self else { return }
                self.handleCoalesceTimerFired(timer)
            }
            flushTimer = timer
            timer.resume()
        }

        private func handleCoalesceTimerFired(_ firedTimer: DispatchSourceTimer?) {
            lock.lock()
            guard let activeTimer = flushTimer, activeTimer === firedTimer else {
                lock.unlock()
                return
            }
            flushTimer = nil
            activeTimer.cancel()
            guard !stopped, !flushScheduled, !pendingEvents.isEmpty else {
                lock.unlock()
                return
            }
            flushScheduled = true
            lock.unlock()
            drainPendingOnSendQueue()
        }

        private func scheduleLiveFlushLocked() -> (dispatchNow: Bool, timerToCancel: DispatchSourceTimer?) {
            guard !flushScheduled else {
                return (false, nil)
            }
            let now = clock()
            let hitSizeLimit = pendingBytes >= coalesceMaxBytes
            let awaitingSyncEnd = !hitSizeLimit && coalesceWindow > 0 && (inSyncUpdate || syncMatchProgress >= 3)
            let leadingEdgeReady = !awaitingSyncEnd && (flushTimer == nil) && (now - lastLiveFlushUptime >= coalesceWindow)
            if hitSizeLimit || leadingEdgeReady {
                let timer = flushTimer
                flushTimer = nil
                flushScheduled = true
                return (true, timer)
            }
            armTimerLocked()
            return (false, nil)
        }

        /// Converts a drained batch into ordered `LiveStreamFrame`s completely OUTSIDE `lock`.
        private func buildFramesOffLock(from batch: [QueuedEvent], mergeAdjacentOutput: Bool) -> [LiveStreamFrame] {
            var framesToSend: [LiveStreamFrame] = []
            framesToSend.reserveCapacity(batch.count)

            if mergeAdjacentOutput {
                var mergedOutput = Data()
                func emitMergedOutput() {
                    guard !mergedOutput.isEmpty else { return }
                    let validBytes = extractCompleteUTF8Bytes(appending: mergedOutput)
                    mergedOutput.removeAll(keepingCapacity: true)
                    if !validBytes.isEmpty {
                        framesToSend.append(.ptyOutput(validBytes))
                    }
                }
                for event in batch {
                    switch event {
                    case .output(let data):
                        mergedOutput.append(data)
                    case .resize(let cols, let rows):
                        if effectivePinFixedGrid {
                            emitMergedOutput()
                            framesToSend.append(.control(ControlMessage.gridPin(cols: cols, rows: rows).jsonText))
                        }
                    case .ownership(let pinned, let cols, let rows):
                        effectivePinFixedGrid = pinned
                        emitMergedOutput()
                        if pinned {
                            if cols > 0 && rows > 0 {
                                framesToSend.append(.control(ControlMessage.gridPin(cols: cols, rows: rows).jsonText))
                            }
                        } else {
                            framesToSend.append(.control(ControlMessage.gridOwner.jsonText))
                        }
                    }
                }
                emitMergedOutput()
                return framesToSend
            }

            for event in batch {
                switch event {
                case .output(let data):
                    let validBytes = extractCompleteUTF8Bytes(appending: data)
                    if !validBytes.isEmpty {
                        framesToSend.append(.ptyOutput(validBytes))
                    }
                case .resize(let cols, let rows):
                    if effectivePinFixedGrid {
                        framesToSend.append(.control(ControlMessage.gridPin(cols: cols, rows: rows).jsonText))
                    }
                case .ownership(let pinned, let cols, let rows):
                    effectivePinFixedGrid = pinned
                    if pinned {
                        if cols > 0 && rows > 0 {
                            framesToSend.append(.control(ControlMessage.gridPin(cols: cols, rows: rows).jsonText))
                        }
                    } else {
                        framesToSend.append(.control(ControlMessage.gridOwner.jsonText))
                    }
                }
            }
            return framesToSend
        }

        private func drainPendingOnSendQueue() {
            while true {
                lock.lock()
                if stopped || !isOpen() {
                    stopped = true
                    flushScheduled = false
                    pendingEvents.removeAll(keepingCapacity: false)
                    pendingBytes = 0
                    inSyncUpdate = false
                    syncMatchProgress = 0
                    let timer = flushTimer
                    flushTimer = nil
                    lock.unlock()
                    utf8Tail.removeAll(keepingCapacity: false)
                    timer?.cancel()
                    return
                }
                if pendingEvents.isEmpty {
                    flushScheduled = false
                    lock.unlock()
                    return
                }
                let batch = pendingEvents
                pendingEvents.removeAll(keepingCapacity: true)
                let drainedBytes = pendingBytes
                pendingBytes = 0
                inSyncUpdate = false
                syncMatchProgress = 0
                inFlightBytes += drainedBytes
                lock.unlock()

                // UTF-8 boundary slicing and control encoding happen completely outside `lock`.
                let framesToSend = buildFramesOffLock(from: batch, mergeAdjacentOutput: false)

                var sendOK = true
                for frame in framesToSend {
                    if !sendFrame(frame) {
                        sendOK = false
                        break
                    }
                }

                lock.lock()
                inFlightBytes = max(0, inFlightBytes - drainedBytes)
                if !sendOK {
                    stopped = true
                    flushScheduled = false
                    pendingEvents.removeAll(keepingCapacity: false)
                    pendingBytes = 0
                    inSyncUpdate = false
                    syncMatchProgress = 0
                    let timer = flushTimer
                    flushTimer = nil
                    lock.unlock()
                    utf8Tail.removeAll(keepingCapacity: false)
                    timer?.cancel()
                    onSendFailure()
                    return
                }
                if !framesToSend.isEmpty {
                    lastLiveFlushUptime = clock()
                }
                if stopped || pendingEvents.isEmpty {
                    flushScheduled = false
                    lock.unlock()
                    return
                }
                if pendingBytes >= coalesceMaxBytes {
                    lock.unlock()
                    continue
                }
                flushScheduled = false
                armTimerLocked()
                lock.unlock()
                return
            }
        }

        func enqueueOutput(_ chunk: Data) {
            guard !chunk.isEmpty else { return }
            lock.lock()
            guard !stopped, isOpen() else {
                lock.unlock()
                return
            }
            if buffering {
                appendOutputLocked(chunk, trackSync: false)
                trimBufferedEventsLocked()
                lock.unlock()
                return
            }
            if pendingBytes + inFlightBytes + chunk.count > maxLivePendingBytes {
                stopped = true
                pendingEvents.removeAll(keepingCapacity: false)
                pendingBytes = 0
                inSyncUpdate = false
                syncMatchProgress = 0
                let timer = flushTimer
                flushTimer = nil
                lock.unlock()
                timer?.cancel()
                onSlowClient()
                return
            }
            appendOutputLocked(chunk, trackSync: true)
            let decision = scheduleLiveFlushLocked()
            lock.unlock()

            decision.timerToCancel?.cancel()
            if decision.dispatchNow {
                sendQueue.async { [weak self] in
                    self?.drainPendingOnSendQueue()
                }
            }
        }

        func enqueueResize(cols: Int, rows: Int) {
            guard cols > 0, rows > 0 else { return }
            lock.lock()
            guard !stopped, isOpen() else {
                lock.unlock()
                return
            }
            if buffering {
                appendResizeLocked(cols: cols, rows: rows)
                lock.unlock()
                return
            }
            guard desiredPinFixedGrid else {
                lock.unlock()
                return
            }
            appendResizeLocked(cols: cols, rows: rows)
            let decision = scheduleLiveFlushLocked()
            lock.unlock()

            decision.timerToCancel?.cancel()
            if decision.dispatchNow {
                sendQueue.async { [weak self] in
                    self?.drainPendingOnSendQueue()
                }
            }
        }

        func enqueueOwnershipChange(pinFixedGrid: Bool, cols: Int, rows: Int) {
            lock.lock()
            guard !stopped, isOpen() else {
                lock.unlock()
                return
            }
            if buffering {
                appendOwnershipLocked(pinFixedGrid: pinFixedGrid, cols: cols, rows: rows)
                lock.unlock()
                return
            }
            if desiredPinFixedGrid == pinFixedGrid {
                lock.unlock()
                return
            }
            desiredPinFixedGrid = pinFixedGrid
            appendOwnershipLocked(pinFixedGrid: pinFixedGrid, cols: cols, rows: rows)
            let decision = scheduleLiveFlushLocked()
            lock.unlock()

            decision.timerToCancel?.cancel()
            if decision.dispatchNow {
                sendQueue.async { [weak self] in
                    self?.drainPendingOnSendQueue()
                }
            }
        }

        @discardableResult
        func flushAndBeginLiveStreaming(pinFixedGrid: Bool) -> Bool {
            effectivePinFixedGrid = pinFixedGrid
            lock.lock()
            self.desiredPinFixedGrid = pinFixedGrid
            lock.unlock()

            var flushedAnyFrame = false
            while true {
                lock.lock()
                guard !stopped, isOpen() else {
                    buffering = false
                    stopped = true
                    pendingEvents.removeAll(keepingCapacity: false)
                    pendingBytes = 0
                    inSyncUpdate = false
                    syncMatchProgress = 0
                    let timer = flushTimer
                    flushTimer = nil
                    lock.unlock()
                    utf8Tail.removeAll(keepingCapacity: false)
                    timer?.cancel()
                    return false
                }
                if pendingEvents.isEmpty {
                    buffering = false
                    desiredPinFixedGrid = effectivePinFixedGrid
                    inSyncUpdate = false
                    syncMatchProgress = 0
                    if flushedAnyFrame {
                        lastLiveFlushUptime = clock()
                    }
                    lock.unlock()
                    return true
                }
                let batch = pendingEvents
                pendingEvents.removeAll(keepingCapacity: true)
                pendingBytes = 0
                lock.unlock()

                // Build frames and extract UTF-8 boundaries completely outside `lock`.
                let framesToSend = buildFramesOffLock(from: batch, mergeAdjacentOutput: true)

                for frame in framesToSend {
                    if !sendFrame(frame) {
                        stop()
                        onSendFailure()
                        return false
                    }
                    flushedAnyFrame = true
                }
            }
        }

        private func extractCompleteUTF8Bytes(appending chunk: Data) -> Data {
            if utf8Tail.isEmpty {
                let splitIndex = Self.completeUTF8PrefixCount(in: chunk)
                if splitIndex == chunk.count {
                    return chunk
                }
                if splitIndex == 0 {
                    utf8Tail = chunk
                    return Data()
                }
                utf8Tail = Data(chunk.dropFirst(splitIndex))
                return Data(chunk.prefix(splitIndex))
            }

            utf8Tail.append(chunk)
            let splitIndex = Self.completeUTF8PrefixCount(in: utf8Tail)
            guard splitIndex > 0 else { return Data() }
            let complete = Data(utf8Tail.prefix(splitIndex))
            if splitIndex == utf8Tail.count {
                utf8Tail.removeAll(keepingCapacity: true)
            } else {
                utf8Tail = Data(utf8Tail.dropFirst(splitIndex))
            }
            return complete
        }

        /// Returns the byte count of `data` excluding 1–3 trailing bytes that form a valid incomplete UTF-8 lead/continuation prefix.
        static func completeUTF8PrefixCount(in data: Data) -> Int {
            let count = data.count
            guard count > 0 else { return 0 }
            let maxInspect = min(3, count)
            for back in 1...maxInspect {
                let idx = count - back
                let byte = data[data.startIndex + idx]
                if (byte & 0x80) == 0x00 {
                    return count
                }
                if (byte & 0xC0) == 0x80 {
                    continue
                }
                let expectedLength: Int
                if (byte & 0xE0) == 0xC0 {
                    expectedLength = 2
                } else if (byte & 0xF0) == 0xE0 {
                    expectedLength = 3
                } else if (byte & 0xF8) == 0xF0 {
                    expectedLength = 4
                } else {
                    return count
                }
                let available = count - idx
                if available < expectedLength {
                    return idx
                }
                return count
            }
            return count
        }
    }

    final class PaneCloseSentinel: @unchecked Sendable {
        private let lock = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)

        init(onClose: @escaping @Sendable () -> Void) {
            self.lock.withLock { $0 = onClose }
        }

        func disarm() {
            lock.withLock { $0 = nil }
        }

        deinit {
            let callback = lock.withLock { current -> (@Sendable () -> Void)? in
                let cb = current
                current = nil
                return cb
            }
            callback?()
        }
    }

    final class WeakSentinelBox: @unchecked Sendable {
        private let lock = NSLock()
        private weak var sentinel: PaneCloseSentinel?

        func set(_ value: PaneCloseSentinel) {
            lock.lock()
            sentinel = value
            lock.unlock()
        }

        func disarm() {
            lock.lock()
            let current = sentinel
            sentinel = nil
            lock.unlock()
            current?.disarm()
        }
    }

    /// Non-blocking `DispatchSourceRead` listener controller. Callers store the controller before
    /// invoking `resume()` so early accepted sockets never race with server publication. Closing
    /// cancels the source asynchronously and closes the listener fd in the cancel handler.
    final class ListenerControl: @unchecked Sendable {
        private let source: DispatchSourceRead
        private let state = OSAllocatedUnfairLock(initialState: (resumed: false, cancelled: false))

        init(fd: Int32, queue: DispatchQueue, onAccept: @escaping (Int32, ListenerControl) -> Void) {
            let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            self.source = src
            src.setEventHandler { [weak self] in
                guard let self else { return }
                while true {
                    let accepted = Darwin.accept(fd, nil, nil)
                    if accepted < 0 {
                        let err = errno
                        if err == EINTR || err == ECONNABORTED { continue }
                        return
                    }
                    onAccept(accepted, self)
                }
            }
            src.setCancelHandler {
                Darwin.close(fd)
            }
        }

        func resume() {
            let shouldResume = state.withLock { st -> Bool in
                guard !st.resumed, !st.cancelled else { return false }
                st.resumed = true
                return true
            }
            if shouldResume {
                source.resume()
            }
        }

        func cancel() {
            let (shouldCancel, needsResume) = state.withLock { st -> (Bool, Bool) in
                if st.cancelled { return (false, false) }
                st.cancelled = true
                let resumeNeeded = !st.resumed
                st.resumed = true
                return (true, resumeNeeded)
            }
            if shouldCancel {
                if needsResume {
                    source.resume()
                }
                source.cancel()
            }
        }

        deinit {
            cancel()
        }
    }

    static let defaultGrantLifetime: TimeInterval = 24 * 3600
    static let permanentGrantLifetime: TimeInterval = 30 * 24 * 3600
    static let permanentCookieName = "fugue_wt_ws"
    static let defaultPermanentPort: UInt16 = 18765
    static let permanentSentinelPaneID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
    static let websocketGUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
    static let maxWebSocketPayloadBytes = 262_144

    let lock = NSLock()
    let ioQueue = DispatchQueue(label: "fugue.feishu.webterm.io", qos: .userInitiated)
    var grants: [String: Grant] = [:]
    var permanentAccessTokenValue: String?
    var activeConnections: [String: Connection] = [:]
    var activeClientSlots = 0
    var mobileInputModeByPane: [UUID: String] = [:]
    static let maxClients = 24
    private static let lastFailureLog = OSAllocatedUnfairLock<(message: String, at: Date)?>(initialState: nil)

    /// Ping cadence, liveness timeout, and total HTTP header-read deadline (configurable for tests).
    var webSocketPingInterval: TimeInterval = 25.0
    var webSocketLivenessTimeout: TimeInterval = 75.0
    var httpHeaderReadTimeout: TimeInterval = 10.0

    var onConnectionsChangedValue: (@Sendable () -> Void)?
    var onConnectionsChanged: (@Sendable () -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return onConnectionsChangedValue }
        set { lock.lock(); onConnectionsChangedValue = newValue; lock.unlock() }
    }

    var activeConnectionCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return activeConnections.count
    }

    var activePermanentSessionCount: Int {
        lock.lock()
        defer { lock.unlock() }
        let permanentTokens = Set(grants.values.filter { $0.permanent && !$0.oneTimeTicket }.map(\.token))
        return activeConnections.values.filter { conn in
            guard let token = conn.token else { return false }
            return permanentTokens.contains(token)
        }.count
    }

    func notifyConnectionsChanged() {
        let callback = onConnectionsChanged
        callback?()
    }

    var permanentAccessToken: String? {
        lock.lock()
        defer { lock.unlock() }
        return permanentAccessTokenValue
    }

    func setPermanentAccessToken(_ token: String?) {
        let trimmed = token?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let next: String? = trimmed.isEmpty ? nil : trimmed
        lock.lock()
        let changed = permanentAccessTokenValue != next
        permanentAccessTokenValue = next
        lock.unlock()
        if changed {
            revokePermanentSessions()
        }
    }

    /// Ends every permanent Web Shell session and closes its active browser connections.
    func revokePermanentSessions() {
        lock.lock()
        let tokens = Set(grants.values.filter(\.permanent).map(\.token))
        grants = grants.filter { !$0.value.permanent }
        let matching = activeConnections.values.filter { tokens.contains($0.token ?? "") }
        lock.unlock()
        for conn in matching {
            closeConnectionAsync(conn, closeCode: 1008) // 1008 Policy Violation
        }
        notifyConnectionsChanged()
    }

    var trackedMobileInputModeCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return mobileInputModeByPane.count
    }

    /// Logs why a connection could not be served, at most once a minute per message, so a server
    /// that silently drops every connection leaves a trace in the system log.
    static func logFailure(_ message: String) {
        let shouldLog = lastFailureLog.withLock { state -> Bool in
            let now = Date()
            if let last = state, last.message == message, now.timeIntervalSince(last.at) < 60 {
                return false
            }
            state = (message, now)
            return true
        }
        if shouldLog {
            NSLog("Fugue web terminal: %@", message)
        }
    }

    var listenerControl: ListenerControl?
    var port: UInt16 = 0
    var bindAddress: String = "0.0.0.0"
    let paneLookup: PaneLookup
    var navigatorValue: FeishuWebTerminalNavigator?
    /// Answers `/nav` for workspace sessions; nil turns navigation off.
    var navigator: FeishuWebTerminalNavigator? {
        get { lock.lock(); defer { lock.unlock() }; return navigatorValue }
        set { lock.lock(); navigatorValue = newValue; lock.unlock() }
    }
    var desktopThemeIDProviderValue: (@MainActor @Sendable (UUID) -> String?)?
    /// Supplies the active desktop theme ID for a pane so Web Terminal's "Follow Desktop"
    /// theme matches the desktop workspace out of the box.
    var desktopThemeIDProvider: (@MainActor @Sendable (UUID) -> String?)? {
        get { lock.lock(); defer { lock.unlock() }; return desktopThemeIDProviderValue }
        set { lock.lock(); desktopThemeIDProviderValue = newValue; lock.unlock() }
    }

    init(paneLookup: @escaping PaneLookup) {
        self.paneLookup = paneLookup
    }

    deinit {
        stop()
    }

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return listenerControl != nil && port != 0
    }

    func start(bindAddress: String = "0.0.0.0", preferredPort: UInt16 = 0) throws {
        lock.lock()
        if listenerControl != nil, port != 0, self.bindAddress == bindAddress, (preferredPort == 0 || port == preferredPort) {
            lock.unlock()
            return
        }
        lock.unlock()

        stop()

        let bound: (fd: Int32, port: UInt16)
        if preferredPort != 0, let exact = try? Self.bindSocket(address: bindAddress, port: preferredPort) {
            bound = exact
        } else {
            bound = try Self.bindSocket(address: bindAddress, port: 0)
        }

        let control = ListenerControl(fd: bound.fd, queue: ioQueue) { [weak self] clientFD, expectedControl in
            guard let self else {
                Darwin.close(clientFD)
                return
            }
            self.handleAcceptedClientOnIOQueue(clientFD, control: expectedControl)
        }

        lock.lock()
        self.listenerControl = control
        self.port = bound.port
        self.bindAddress = bindAddress
        lock.unlock()

        control.resume()
    }

    static func bindSocket(address: String, port: UInt16) throws -> (fd: Int32, port: UInt16) {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: "FeishuWebTerminalServer", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to open TCP socket"])
        }
        // Not inherited by anything the app spawns: a child holding the listener keeps the port
        // bound after the app stops serving it.
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var sin = sockaddr_in()
        sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        sin.sin_family = sa_family_t(AF_INET)
        sin.sin_port = port.bigEndian
        guard inet_pton(AF_INET, address, &sin.sin_addr) == 1 else {
            Darwin.close(fd)
            throw NSError(domain: "FeishuWebTerminalServer", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid IPv4 bind address: \(address)"])
        }

        let bindResult = withUnsafePointer(to: &sin) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        var sockLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &sin) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &sockLen)
            }
        }
        guard bindResult == 0, nameResult == 0, Darwin.listen(fd, 24) == 0 else {
            Darwin.close(fd)
            throw NSError(domain: "FeishuWebTerminalServer", code: 3, userInfo: [NSLocalizedDescriptionKey: "Failed to bind web terminal listener"])
        }

        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
        return (fd, UInt16(bigEndian: sin.sin_port))
    }

    private func handleAcceptedClientOnIOQueue(_ clientFD: Int32, control: ListenerControl) {
        _ = fcntl(clientFD, F_SETFD, FD_CLOEXEC)
        let flags = fcntl(clientFD, F_GETFL)
        if flags >= 0 {
            _ = fcntl(clientFD, F_SETFL, flags | O_NONBLOCK)
        }
        var one: Int32 = 1
        setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(clientFD, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))

        let connection = Connection(clientFD, ioQueue: ioQueue)
        lock.lock()
        let stillActive = (listenerControl === control)
        let hasSlot = stillActive && activeClientSlots < Self.maxClients
        if hasSlot {
            activeClientSlots += 1
            activeConnections[connection.id] = connection
        }
        lock.unlock()

        guard stillActive else {
            connection.closeNowOnIOQueue()
            return
        }
        guard hasSlot else {
            Self.logFailure("all \(Self.maxClients) client slots are busy; refusing a connection")
            connection.startIO(onReadable: { _ in }, onEOFOrError: {}, onClose: {})
            sendErrorPage(
                to: connection,
                status: 503,
                title: L("Web Terminal Busy"),
                detail: L("Too many Web Terminal pages are open. Close some tabs and try again.")
            )
            return
        }

        serveNonBlockingOnIOQueue(connection)
    }

    /// Completely non-blocking shutdown: immediately cancels the listener source and schedules
    /// RFC 6455 close `1001` + teardown on `ioQueue`, never blocking `@MainActor`.
    func stop() {
        lock.lock()
        let currentControl = listenerControl
        listenerControl = nil
        port = 0
        grants.removeAll()
        mobileInputModeByPane.removeAll()
        let active = Array(activeConnections.values)
        activeConnections.removeAll()
        activeClientSlots = 0
        lock.unlock()

        currentControl?.cancel()
        if !active.isEmpty {
            ioQueue.async {
                for conn in active {
                    conn.sendCloseAndShutdown(code: 1001)
                }
            }
        }
    }

    func releaseClientSlot(for connectionID: String) {
        lock.lock()
        let removed = activeConnections.removeValue(forKey: connectionID) != nil
        if removed {
            activeClientSlots = max(0, activeClientSlots - 1)
        }
        lock.unlock()
        if removed {
            notifyConnectionsChanged()
        }
    }

    func closeConnectionAsync(_ connection: Connection, closeCode: UInt16) {
        guard connection.beginAsyncClose() else { return }
        ioQueue.async {
            connection.sendCloseAndShutdown(code: closeCode)
        }
    }

    func evictMobileInputMode(for paneID: UUID) {
        lock.lock()
        mobileInputModeByPane.removeValue(forKey: paneID)
        lock.unlock()
    }

    func handlePaneClosed(paneID: UUID, connection: Connection?) {
        evictMobileInputMode(for: paneID)
        guard let connection else { return }
        closeConnectionAsync(connection, closeCode: 4410)
    }

    func revoke(paneID: UUID) {
        revoke(paneIDs: [paneID])
    }

    func revoke(paneIDs: Set<UUID>) {
        guard !paneIDs.isEmpty else { return }
        lock.lock()
        // Includes a non-permanent workspace session opened from one of these panes: ending that
        // Feishu topic ends its workspace session, while permanent Web Shell sessions stay alive.
        let endedSessions = Set(grants.values.filter { $0.workspace && !$0.permanent && paneIDs.contains($0.paneID) }.map(\.token))
        grants = grants.filter {
            $0.value.permanent || (!paneIDs.contains($0.value.paneID) && !endedSessions.contains($0.value.sessionToken ?? ""))
        }
        for id in paneIDs {
            mobileInputModeByPane.removeValue(forKey: id)
        }
        // A browser that came in through the permanent Web Shell URL keeps watching the pane: its
        // session is not tied to the Feishu topic, and the page reads 1008 as "link expired" and stops
        // reconnecting. Closing the pane itself still ends it, with 4410 (`handlePaneClosed`).
        let permanentSessions = Set(grants.values.filter(\.permanent).map(\.token))
        let matchingConnections = activeConnections.values.filter { conn in
            if let token = conn.token, endedSessions.contains(token) { return true }
            if let token = conn.token, permanentSessions.contains(token) { return false }
            guard let scoped = conn.paneID else { return false }
            return paneIDs.contains(scoped)
        }
        lock.unlock()

        for conn in matchingConnections {
            closeConnectionAsync(conn, closeCode: 1008) // 1008 Policy Violation
        }
    }

    /// Ends every non-permanent (Feishu) workspace session and its tickets, and closes their connections.
    func revokeWorkspaceSessions() {
        lock.lock()
        let tokens = Set(grants.values.filter { $0.workspace && !$0.permanent }.map(\.token))
        grants = grants.filter { !($0.value.workspace && !$0.value.permanent) }
        let matching = activeConnections.values.filter { tokens.contains($0.token ?? "") }
        lock.unlock()
        for conn in matching {
            closeConnectionAsync(conn, closeCode: 1008) // 1008 Policy Violation
        }
    }

    /// Invalidates the view tokens issued to `audiences` and closes the connections using them.
    func revokeViewAccess(_ audiences: Set<FeishuWebTerminalViewAudience>) {
        guard !audiences.isEmpty else { return }
        lock.lock()
        let revoked = Set(grants.values.filter { $0.audience.map(audiences.contains) ?? false }.map(\.token))
        grants = grants.filter { !revoked.contains($0.key) }
        let matching = activeConnections.values.filter { revoked.contains($0.token ?? "") }
        lock.unlock()
        for conn in matching {
            closeConnectionAsync(conn, closeCode: 1008) // 1008 Policy Violation
        }
    }

    /// `audience` applies to read-only links only. A link for an audience reuses that audience's
    /// token for the pane and never another's, and its expiry is set by this call (so a `lifetime`
    /// capped to a collaborator grant holds); the owner's links (`audience == nil`) keep sharing
    /// one long-lived token per pane.
    func issueLink(
        paneID: UUID,
        writable: Bool,
        externalBaseURL: String? = nil,
        lifetime: TimeInterval? = nil,
        audience: FeishuWebTerminalViewAudience? = nil
    ) -> FeishuWebTerminalLink? {
        lock.lock()
        let activePort = port
        let currentBind = bindAddress
        guard listenerControl != nil, activePort != 0 else {
            lock.unlock()
            return nil
        }

        let now = Date()
        grants = grants.filter { $0.value.expiresAt > now }

        let effectiveLifetime = lifetime ?? Self.defaultGrantLifetime
        let viewAudience = writable ? nil : audience
        let reusableKey: String?
        if viewAudience != nil {
            reusableKey = grants.first(where: {
                !$0.value.oneTimeTicket &&
                !$0.value.workspace &&
                $0.value.paneID == paneID &&
                !$0.value.writable &&
                $0.value.audience == viewAudience
            })?.key
        } else if lifetime == nil {
            reusableKey = grants.first(where: {
                !$0.value.oneTimeTicket &&
                !$0.value.workspace &&
                $0.value.paneID == paneID &&
                $0.value.writable == writable &&
                $0.value.audience == nil &&
                $0.value.expiresAt.timeIntervalSince(now) > 3600
            })?.key
        } else {
            reusableKey = nil
        }

        let token: String
        let expiresAt: Date
        if let existingToken = reusableKey, let existingGrant = grants[existingToken] {
            token = existingToken
            let refreshedExpiry = now.addingTimeInterval(effectiveLifetime)
            let updatedExpiry = viewAudience != nil ? refreshedExpiry : max(existingGrant.expiresAt, refreshedExpiry)
            grants[existingToken]?.expiresAt = updatedExpiry
            expiresAt = updatedExpiry
        } else {
            guard grants.count < 4096 else {
                lock.unlock()
                return nil
            }
            token = Self.generateSecureToken()
            expiresAt = now.addingTimeInterval(effectiveLifetime)
            grants[token] = Grant(
                token: token,
                paneID: paneID,
                writable: writable,
                expiresAt: expiresAt,
                oneTimeTicket: false,
                audience: viewAudience
            )
        }
        lock.unlock()

        guard let urlString = buildScopedURLString(
            paneID: paneID,
            activePort: activePort,
            currentBind: currentBind,
            externalBaseURL: externalBaseURL,
            queryName: writable ? "token" : "viewToken",
            queryValue: token
        ) else {
            return nil
        }
        return FeishuWebTerminalLink(
            url: urlString,
            paneID: paneID,
            writable: writable,
            expiresAt: expiresAt
        )
    }

    /// Issues a single-use short-lived `?ticket=` link that atomically exchanges for an `HttpOnly` session cookie
    /// and an ephemeral WebSocket capability on first HTTP `GET`, preventing forwarded cards/URLs from leaking write access.
    func issueOneTimeTicketLink(
        paneID: UUID,
        writable: Bool,
        externalBaseURL: String? = nil,
        ticketLifetime: TimeInterval = 900,
        workspace: Bool = false
    ) -> FeishuWebTerminalLink? {
        lock.lock()
        let activePort = port
        let currentBind = bindAddress
        guard listenerControl != nil, activePort != 0 else {
            lock.unlock()
            return nil
        }
        let now = Date()
        grants = grants.filter { $0.value.expiresAt > now }
        guard grants.count < 4096 else {
            lock.unlock()
            return nil
        }
        let ticket = Self.generateSecureToken()
        let expiresAt = now.addingTimeInterval(max(30, ticketLifetime))
        grants[ticket] = Grant(
            token: ticket,
            paneID: paneID,
            writable: writable,
            expiresAt: expiresAt,
            oneTimeTicket: true,
            workspace: workspace && writable
        )
        lock.unlock()

        guard let urlString = buildScopedURLString(
            paneID: paneID,
            activePort: activePort,
            currentBind: currentBind,
            externalBaseURL: externalBaseURL,
            queryName: "ticket",
            queryValue: ticket
        ) else {
            return nil
        }
        return FeishuWebTerminalLink(
            url: urlString,
            paneID: paneID,
            writable: writable,
            expiresAt: expiresAt
        )
    }

    func buildScopedURLString(
        paneID: UUID,
        activePort: UInt16,
        currentBind: String,
        externalBaseURL: String?,
        queryName: String,
        queryValue: String
    ) -> String? {
        let trimmedExternal = externalBaseURL?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var components: URLComponents
        if !trimmedExternal.isEmpty,
           let parsed = URLComponents(string: trimmedExternal),
           let scheme = parsed.scheme?.lowercased(),
           (scheme == "http" || scheme == "https"),
           !(parsed.host ?? "").isEmpty {
            components = parsed
            let hasPathPrefix = !parsed.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).isEmpty
            if components.port == nil && scheme == "http" && !hasPathPrefix {
                components.port = Int(activePort)
            }
        } else {
            let host: String
            if currentBind == "0.0.0.0" {
                host = Self.primaryLANIPv4Address() ?? "127.0.0.1"
            } else {
                host = currentBind
            }
            components = URLComponents()
            components.scheme = "http"
            components.host = host
            components.port = Int(activePort)
        }

        let prefixSegments = components.path
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .split(separator: "/")
            .map { "/" + $0 }
            .joined()
        components.path = prefixSegments + "/s/" + paneID.uuidString.lowercased()
        components.queryItems = [
            URLQueryItem(name: queryName, value: queryValue)
        ]
        return components.string
    }

    /// Builds the permanent workspace portal URL (`<baseURL>/w?token=<secret>[&pane=<uuid>]`),
    /// or clean display URL (`<baseURL>/w[?pane=<uuid>]`) when `includeToken` is `false`.
    func buildPermanentPortalURLString(
        externalBaseURL: String?,
        paneID: UUID? = nil,
        includeToken: Bool = true
    ) -> String? {
        lock.lock()
        let activePort = port
        let currentBind = bindAddress
        let activeToken = permanentAccessTokenValue
        let running = listenerControl != nil && activePort != 0
        lock.unlock()

        guard running else { return nil }
        if includeToken, (activeToken == nil || activeToken?.isEmpty == true) {
            return nil
        }

        let trimmedExternal = externalBaseURL?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var components: URLComponents
        if !trimmedExternal.isEmpty,
           let parsed = URLComponents(string: trimmedExternal),
           let scheme = parsed.scheme?.lowercased(),
           (scheme == "http" || scheme == "https"),
           !(parsed.host ?? "").isEmpty {
            components = parsed
            let hasPathPrefix = !parsed.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).isEmpty
            if components.port == nil && scheme == "http" && !hasPathPrefix {
                components.port = Int(activePort)
            }
        } else {
            let host: String
            if currentBind == "0.0.0.0" {
                host = Self.primaryLANIPv4Address() ?? "127.0.0.1"
            } else {
                host = currentBind
            }
            components = URLComponents()
            components.scheme = "http"
            components.host = host
            components.port = Int(activePort)
        }

        let prefixSegments = components.path
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .split(separator: "/")
            .map { "/" + $0 }
            .joined()
        components.path = prefixSegments + "/w"

        var queryItems: [URLQueryItem] = []
        if includeToken, let activeToken {
            queryItems.append(URLQueryItem(name: "token", value: activeToken))
        }
        if let paneID {
            queryItems.append(URLQueryItem(name: "pane", value: paneID.uuidString.lowercased()))
        }
        components.queryItems = queryItems.isEmpty ? nil : queryItems
        return components.string
    }
}
