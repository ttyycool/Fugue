import Darwin
import Foundation
import FugueControlProtocol
import os

/// Fugue was called Tyco, with `local.tyco.*` identifiers. Settings saved under the old
/// identifier are copied once, the first time the renamed app finds none of its own. Saved
/// values name their format (`tyco-…-v1`); those names are rewritten on the way.
enum LegacyPreferences {
    static func legacyDomain(for domain: String) -> String? {
        let prefix = "local.fugue."
        return domain.hasPrefix(prefix) ? "local.tyco." + domain.dropFirst(prefix.count) : nil
    }
    @discardableResult
    static func migrate(domain: String, in defaults: UserDefaults = .standard) -> Bool {
        guard let legacy = legacyDomain(for: domain),
            defaults.persistentDomain(forName: domain)?.isEmpty != false,
            let saved = defaults.persistentDomain(forName: legacy), !saved.isEmpty
        else { return false }
        defaults.setPersistentDomain(
            saved.mapValues { value in
                guard let data = value as? Data, let text = String(data: data, encoding: .utf8) else { return value }
                return Data(text.replacingOccurrences(of: "\"tyco-", with: "\"fugue-").utf8)
            }, forName: domain)
        return true
    }
}

/// The local command channel: any program this user runs (so every program in every terminal) can
/// read any terminal's output, type into any terminal and start programs; there is no per-terminal
/// scoping. It is always on (`AppDelegate.prepareLocalControl`); the `fugue` command, agent hooks
/// and tab naming rely on it.
final class LocalControlServer {
    let path: String
    let router: LocalControlRouter
    private var transport: UnixLineControlServer?
    private struct State {
        var streams: [ObjectIdentifier: LocalControlEventStream] = [:]
        var registry: String?
        var stopped = false
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    static let maximumStreams = 32

    static func errorReplyPayload(for error: Error) -> [String: Any] {
        guard let failure = error as? LocalControlFailure else {
            return ["ok": false, "error": error.localizedDescription]
        }
        var payload: [String: Any] = ["ok": false, "error": failure.message]
        if let details = failure.details {
            for (key, value) in details where key != "ok" && key != "protocol" && key != "error" {
                payload[key] = value.jsonObjectValue
            }
        }
        return payload
    }

    init(path: String, delegate: AppDelegate, publish: Bool = false) throws {
        self.path = path
        self.router = LocalControlRouter(delegate)
        let router = self.router
        weak var weakSelf: LocalControlServer?
        let server = try UnixLineControlServer(
            path: path,
            queueLabel: "fugue.local-control",
            protocolVersion: 1,
            maximumRequest: LocalControlSocket.maximumRequest,
            maximumResponse: LocalControlSocket.maximumResponse,
            maxConcurrentClients: 32,
            onErrorReplyOnEOF: true
        ) { data, fd, complete in
            do {
                guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                    Set(object.keys).isSubset(of: LocalControlRequest.allowedFields)
                else {
                    throw LocalControlFailure("Unsupported request fields")
                }
                guard !object.values.contains(where: { $0 is NSNull }) else {
                    throw LocalControlFailure("Omit optional fields instead of sending null")
                }
                let request = try JSONDecoder().decode(LocalControlRequest.self, from: data)
                try request.validate()
                if request.op == "events" {
                    DispatchQueue.main.async {
                        guard let owner = weakSelf, owner.isRunning else {
                            complete(.reply(["ok": false, "error": "Fugue is closing"]))
                            return
                        }
                        do {
                            let underLimit = owner.state.withLock {
                                !$0.stopped && $0.streams.count < Self.maximumStreams
                            }
                            guard underLimit else { throw LocalControlFailure("Too many event streams are open") }
                            let (scope, acknowledgement) = try router.eventScope(request)
                            var ack = acknowledgement
                            ack["ok"] = true
                            ack["protocol"] = 1
                            let stream = LocalControlEventStream(fd)
                            let accepted = owner.state.withLock { current -> Bool in
                                guard !current.stopped, current.streams.count < Self.maximumStreams else {
                                    return false
                                }
                                current.streams[ObjectIdentifier(stream)] = stream
                                return true
                            }
                            guard accepted else { throw LocalControlFailure("Fugue is closing") }
                            stream.onClose = { [weak owner] closed in
                                owner?.state.withLock { _ = $0.streams.removeValue(forKey: ObjectIdentifier(closed)) }
                            }
                            complete(.handoff)
                            stream.start(scope, acknowledgement: ack)
                        } catch {
                            complete(.reply(["ok": false, "error": error.localizedDescription]))
                        }
                    }
                    return
                }
                if request.waitsForFeishu {
                    Task { @MainActor in
                        guard let owner = weakSelf, owner.isRunning else {
                            complete(.reply(["ok": false, "error": "Fugue is closing"]))
                            return
                        }
                        let response: [String: Any]
                        do {
                            var value = request.op == "feishu"
                                ? try await router.handleFeishuAsync(request)
                                : try await router.handleRoutedNewAsync(request)
                            value["ok"] = true
                            response = value
                        } catch {
                            response = Self.errorReplyPayload(for: error)
                        }
                        complete(.reply(response))
                    }
                    return
                }
                if request.op == "call", request.method == "session.create" {
                    // A remote host makes the session over its connection; the reply waits for it
                    // without holding the main thread.
                    DispatchQueue.main.async {
                        guard let owner = weakSelf, owner.isRunning else {
                            complete(.reply(["ok": false, "error": "Fugue is closing"]))
                            return
                        }
                        let args = (request.args ?? [:]).mapValues(\.jsonObjectValue)
                        do {
                            let value = try router.createSession(args) { result in
                                switch result {
                                case .success(let value): complete(.reply(["ok": true, "result": value]))
                                case .failure(let error): complete(.reply(Self.errorReplyPayload(for: error)))
                                }
                            }
                            if let value { complete(.reply(["ok": true, "result": value])) }
                        } catch {
                            complete(.reply(Self.errorReplyPayload(for: error)))
                        }
                    }
                    return
                }
                if LocalControlRouter.forwardedBlockMethod(of: request) != nil {
                    // Answered by the terminal's own server (a remote host's): found on the main
                    // thread, then waited for off it.
                    DispatchQueue.main.async {
                        guard let owner = weakSelf, owner.isRunning else {
                            complete(.reply(["ok": false, "error": "Fugue is closing"]))
                            return
                        }
                        let call: LocalControlForwardedCall
                        do {
                            call = try router.forwardedCall(for: request)
                        } catch {
                            complete(.reply(Self.errorReplyPayload(for: error)))
                            return
                        }
                        DispatchQueue.global(qos: .userInitiated).async {
                            do {
                                let result = try call.perform(timeout: LocalControlForwardedCall.socketTimeout)
                                complete(.reply(["ok": true, "result": result]))
                            } catch {
                                complete(.reply(Self.errorReplyPayload(for: error)))
                            }
                        }
                    }
                    return
                }
                DispatchQueue.main.async {
                    guard let owner = weakSelf, owner.isRunning else {
                        complete(.reply(["ok": false, "error": "Fugue is closing"]))
                        return
                    }
                    let response: [String: Any]
                    do {
                        var value = try router.handle(request)
                        value["ok"] = true
                        response = value
                    } catch {
                        response = Self.errorReplyPayload(for: error)
                    }
                    complete(.reply(response))
                }
            } catch {
                complete(.reply(Self.errorReplyPayload(for: error)))
            }
        }
        weakSelf = self
        self.transport = server
        if publish {
            let record = URL(fileURLWithPath: path).deletingPathExtension().appendingPathExtension("json")
            do {
                try JSONSerialization.data(withJSONObject: ["pid": getpid(), "socket": path, "protocol": 1]).write(
                    to: record, options: .atomic)
                guard chmod(record.path, 0o600) == 0 else {
                    throw LocalControlFailure("Cannot protect the control registry")
                }
                state.withLock { $0.registry = record.path }
            } catch {
                stop()
                throw error
            }
        }
        server.start()
    }

    private var isRunning: Bool {
        let stopped = state.withLock { $0.stopped }
        return !stopped && (transport?.isRunning == true)
    }

    static func start(delegate: AppDelegate, override: String? = nil) throws -> LocalControlServer {
        if let override { return try Self(path: override, delegate: delegate) }
        let directory = LocalControlSocket.directory
        if !FileManager.default.fileExists(atPath: directory) {
            try FileManager.default.createDirectory(
                atPath: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        guard LocalControlSocket.owned(directory, type: S_IFDIR) else {
            throw LocalControlFailure("The Fugue control directory is unavailable")
        }
        pruneDeadEntries(in: directory)
        removeAbandonedSockets(in: directory)
        return try Self(path: directory + "/" + String(getpid()) + ".sock", delegate: delegate, publish: true)
    }

    /// Removes orphaned `<pid>.sock` / `<pid>.json` files left behind in `directory` by Fugue
    /// processes that exited without running teardown (e.g. crash or SIGKILL). Only removes
    /// numeric PID entries whose process is provably absent (`ESRCH`); live processes and
    /// unrelated files are never touched.
    static func pruneDeadEntries(in directory: String) {
        guard LocalControlSocket.owned(directory, type: S_IFDIR),
              let names = try? FileManager.default.contentsOfDirectory(atPath: directory) else {
            return
        }
        let selfPID = getpid()
        for name in names {
            let ext: String
            if name.hasSuffix(".sock") {
                ext = ".sock"
            } else if name.hasSuffix(".json") {
                ext = ".json"
            } else {
                continue
            }
            let stem = String(name.dropLast(ext.count))
            guard !stem.isEmpty,
                  stem.unicodeScalars.allSatisfy({ $0.value >= 48 && $0.value <= 57 }),
                  let pid = Int32(stem),
                  pid > 0,
                  pid != selfPID else {
                continue
            }
            errno = 0
            if kill(pid, 0) != 0 && errno == ESRCH {
                unlink(directory + "/" + name)
            }
        }
    }

    /// Removes earlier instances' sockets (`<pid>.sock`) whose process is gone. An app that was
    /// killed, crashed or quit without `stop()` left its socket behind, and they piled up in the
    /// state directory (35 on one Mac, 2026-12-12). A socket is removed only when its process no
    /// longer exists and nothing listens on it (`clearStaleSocket`); this instance's own socket, a
    /// live instance's, and any other file are left alone.
    static func removeAbandonedSockets(in directory: String, ownPID: Int32 = getpid()) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory) else { return }
        for name in names where name.hasSuffix(".sock") {
            guard let pid = Int32(name.dropLast(5)), pid > 0, pid != ownPID else { continue }
            guard kill(pid, 0) != 0, errno == ESRCH else { continue }
            let path = directory + "/" + name
            guard let address = try? UnixLineControlServer.address(path) else { continue }
            _ = UnixLineControlServer.clearStaleSocket(path, address: address)
        }
    }

    func stop() {
        let (activeStreams, registryPath) = state.withLock { current -> ([LocalControlEventStream], String?) in
            current.stopped = true
            let streams = Array(current.streams.values)
            current.streams = [:]
            let reg = current.registry
            current.registry = nil
            return (streams, reg)
        }
        for stream in activeStreams { stream.close() }
        transport?.stop()
        if let registryPath { unlink(registryPath) }
    }

    deinit { stop() }
}

/// One subscribed `events` connection on the app side. Events are written in
/// order on a private queue; a client that stops reading for the socket's send
/// timeout, or disconnects, is dropped.
final class LocalControlEventStream {
    static let maximumPendingWrites = 256
    let fd: Int32
    private let maximumPendingWrites: Int
    private let queue = DispatchQueue(label: "fugue.local-control.events")
    private let lock = NSLock()
    private var reader: DispatchSourceRead?
    private var subscription: UUID?
    private var closed = false
    private var pendingWrites = 0
    var onClose: ((LocalControlEventStream) -> Void)?
    var isClosed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return closed
    }
    var pendingWriteCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return pendingWrites
    }
    init(_ fd: Int32, maximumPendingWrites: Int = LocalControlEventStream.maximumPendingWrites) {
        self.fd = fd
        self.maximumPendingWrites = max(1, maximumPendingWrites)
    }
    func start(_ scope: FugueEventScope, acknowledgement: [String: Any]) {
        dispatchPrecondition(condition: .onQueue(.main))
        let descriptor = fd
        lock.lock()
        guard !closed else {
            lock.unlock()
            return
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler { [weak self] in
            var bytes = [UInt8](repeating: 0, count: 512)
            let count = recv(descriptor, &bytes, bytes.count, MSG_DONTWAIT)
            if count == 0 || (count < 0 && errno != EAGAIN && errno != EINTR) { self?.close() }
        }
        source.setCancelHandler { Darwin.close(descriptor) }
        reader = source
        source.resume()
        lock.unlock()
        if var data = try? JSONSerialization.data(withJSONObject: acknowledgement, options: [.sortedKeys]) {
            data.append(10)
            send(data)
        }
        guard !isClosed else { return }
        subscription = FugueEventBus.shared.subscribe(scope) { [weak self] event in self?.send(event.line) }
    }
    func send(_ data: Data?) {
        guard let data else { return }
        var shouldClose = false
        lock.lock()
        if closed {
            lock.unlock()
            return
        }
        if pendingWrites >= maximumPendingWrites {
            shouldClose = true
        } else {
            pendingWrites += 1
        }
        lock.unlock()
        if shouldClose {
            close()
            return
        }
        queue.async { [self] in
            lock.lock()
            pendingWrites = max(0, pendingWrites - 1)
            let alreadyClosed = closed
            lock.unlock()
            guard !alreadyClosed else { return }
            do { try LocalControlSocket.write(data, to: fd) } catch { close() }
        }
    }
    func close() {
        let shouldClose: Bool
        let activeReader: DispatchSourceRead?
        lock.lock()
        if closed {
            shouldClose = false
            activeReader = nil
        } else {
            closed = true
            shouldClose = true
            activeReader = reader
            reader = nil
        }
        lock.unlock()
        guard shouldClose else { return }
        _ = Darwin.shutdown(fd, SHUT_RDWR)
        if let activeReader {
            activeReader.cancel()
        } else {
            let descriptor = fd
            queue.async { Darwin.close(descriptor) }
        }
        let cleanup = { [self] in
            if let activeSubscription = subscription {
                subscription = nil
                FugueEventBus.shared.unsubscribe(activeSubscription)
            }
            let callback = onClose
            onClose = nil
            callback?(self)
        }
        if Thread.isMainThread {
            cleanup()
        } else {
            DispatchQueue.main.async(execute: cleanup)
        }
    }
}
