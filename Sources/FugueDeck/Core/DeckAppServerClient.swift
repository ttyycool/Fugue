import Foundation

/// Bidirectional JSON-RPC 2.0 client speaking the `codex app-server` and `traex app-server` protocol.
///
/// The server is started listening on a loopback WebSocket port, so the CLI's own terminal UI can
/// attach to the same server (`--remote`) and show the thread Deck is driving, live. When a CLI is
/// too old to listen on a socket, the client falls back to the server's stdio.
public final class DeckAppServerClient: @unchecked Sendable {
    public let provider: DeckAppServerProvider
    public let executablePath: String

    private let lock = NSLock()
    private let ioQueue = DispatchQueue(label: "dev.fugue.deck.appserver.io")
    private var process: Process?
    private var stdinHandle: FileHandle?
    private var stdoutHandle: FileHandle?
    private var stderrHandle: FileHandle?
    private var webSocket: URLSessionWebSocketTask?
    private var urlSession: URLSession?
    private var sharedURL: String?
    private var nextID: Int = 1
    private var lineBuffer = Data()
    private var pendingRPC: [String: CheckedContinuation<[String: Any], Error>] = [:]
    private var started = false

    /// Tests: answers requests in place of a server process (a reply Deck sends to a server request
    /// arrives as method "(response)"). A client with one counts as running.
    var stubResponder: (@Sendable (String, [String: Any]) throws -> [String: Any])? {
        get { lock.withLock { _stubResponder } }
        set { lock.withLock { _stubResponder = newValue } }
    }
    private var _stubResponder: (@Sendable (String, [String: Any]) throws -> [String: Any])?

    public var onNotification: (@Sendable (String, [String: Any]) -> Void)?
    /// The approval policy and sandbox a thread runs with, as `thread/start` and `thread/resume`
    /// answer them (`thread/settings/updated` arrives through `onNotification`).
    public var onThreadPermissions: (@Sendable (String, DeckAppServerPermissions) -> Void)?
    /// The service tier a thread runs with, as `thread/start` and `thread/resume` answer it
    /// ("default" for the standard speed).
    public var onThreadServiceTier: (@Sendable (String, String) -> Void)?
    public var onServerRequest: (@Sendable (DeckJSONRPCID, String, [String: Any]) -> Void)?
    public var onTermination: (@Sendable (Int32) -> Void)?

    public init(provider: DeckAppServerProvider, executablePath: String) {
        self.provider = provider
        self.executablePath = executablePath
    }

    deinit {
        stop()
    }

    public var isRunning: Bool {
        lock.withLock { _stubResponder != nil || (started && (process?.isRunning ?? false)) }
    }

    /// The endpoint a terminal UI can attach to (`<cli> --remote <url> resume <thread>`), when the
    /// server is shared. Nil on the stdio fallback.
    public var remoteURL: String? {
        lock.withLock { started ? sharedURL : nil }
    }

    public func startAndInitialize() async throws {
        if !(await spawnSharedProcess()) {
            try spawnProcess()
        }

        let initParams: [String: Any] = [
            "clientInfo": [
                "name": "fugue-deck",
                "title": "Fugue Agents",
                "version": "0.1.0"
            ],
            "capabilities": [
                "experimentalApi": true
            ]
        ]
        _ = try await request(method: "initialize", params: initParams)
        try notify(method: "initialized", params: nil)
    }

    private func launchEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        // A Deck conversation runs in no terminal tab (see `FugueDeckApp.forgetLaunchingTerminal`).
        for key in ["FUGUE_PANE", "FUGUE_BLOCK", "FUGUE_SESSION"] { env.removeValue(forKey: key) }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let extraBins = [
            "\(home)/.local/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin"
        ]
        let existingPath = env["PATH"] ?? ""
        let combined = (extraBins + existingPath.split(separator: ":").map(String.init))
            .reduce(into: [String]()) { acc, dir in
                if !dir.isEmpty && !acc.contains(dir) { acc.append(dir) }
            }
        env["PATH"] = combined.joined(separator: ":")
        return env
    }

    private static func freeLoopbackPort() -> Int? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0 else { return nil }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        guard named == 0 else { return nil }
        return Int(UInt16(bigEndian: addr.sin_port))
    }

    private static func canConnect(toLoopbackPort port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(port).bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        } == 0
    }

    /// Starts the server on a loopback WebSocket port and connects to it. False when that is not
    /// possible, with nothing left running.
    private func spawnSharedProcess() async -> Bool {
        stop()
        guard let port = Self.freeLoopbackPort() else { return false }
        let url = "ws://127.0.0.1:\(port)"

        // The supervising shell stops the server when Deck goes away, however that happens: a server
        // on a socket does not notice its client dying the way one on stdio does.
        let script = """
        "$0" app-server --listen "$1" & child=$!
        trap 'kill $child 2>/dev/null; exit 0' TERM INT HUP
        while kill -0 $PPID 2>/dev/null && kill -0 $child 2>/dev/null; do sleep 1; done
        kill $child 2>/dev/null
        """
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = ["-c", script, executablePath, url]
        proc.environment = launchEnvironment()
        proc.standardInput = FileHandle.nullDevice
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        for handle in [outPipe.fileHandleForReading, errPipe.fileHandleForReading] {
            handle.readabilityHandler = { h in
                if h.availableData.isEmpty { h.readabilityHandler = nil }
            }
        }
        proc.terminationHandler = { [weak self] finished in
            self?.handleProcessExit(status: finished.terminationStatus)
        }
        do {
            try proc.run()
        } catch {
            return false
        }

        var listening = false
        for _ in 0..<80 where proc.isRunning {
            if Self.canConnect(toLoopbackPort: port) {
                listening = true
                break
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        guard listening, proc.isRunning, let wsURL = URL(string: url) else {
            proc.terminationHandler = nil
            if proc.isRunning { proc.terminate() }
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            return false
        }

        let session = URLSession(configuration: .ephemeral)
        let task = session.webSocketTask(with: wsURL)
        task.maximumMessageSize = 256 * 1024 * 1024
        lock.withLock {
            process = proc
            stdoutHandle = outPipe.fileHandleForReading
            stderrHandle = errPipe.fileHandleForReading
            stdinHandle = nil
            webSocket = task
            urlSession = session
            sharedURL = url
            lineBuffer = Data()
            started = true
        }
        task.resume()
        receiveNextWebSocketMessage(from: task)
        return true
    }

    private func receiveNextWebSocketMessage(from task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let message):
                let data: Data
                switch message {
                case .string(let text): data = Data(text.utf8)
                case .data(let raw): data = raw
                @unknown default: data = Data()
                }
                if !data.isEmpty {
                    self.ioQueue.async { self.dispatchJSONLine(data) }
                }
                self.receiveNextWebSocketMessage(from: task)
            case .failure:
                // The connection is gone; without it the server is of no use to this client.
                let proc: Process? = self.lock.withLock { self.webSocket === task ? self.process : nil }
                if let proc, proc.isRunning { proc.terminate() }
            }
        }
    }

    private func spawnProcess() throws {
        stop()

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executablePath)
        proc.arguments = ["app-server"]
        proc.environment = launchEnvironment()

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        let stdoutFD = outPipe.fileHandleForReading
        let stderrFD = errPipe.fileHandleForReading

        stdoutFD.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            self?.handleStdoutChunk(chunk)
        }

        // Drain stderr so child never blocks on a full pipe buffer
        stderrFD.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
            }
        }

        proc.terminationHandler = { [weak self] finished in
            self?.handleProcessExit(status: finished.terminationStatus)
        }

        try proc.run()

        lock.withLock {
            process = proc
            stdinHandle = inPipe.fileHandleForWriting
            stdoutHandle = stdoutFD
            stderrHandle = stderrFD
            lineBuffer = Data()
            started = true
        }
    }

    public func stop() {
        let (proc, outH, errH, inH, waiters): (Process?, FileHandle?, FileHandle?, FileHandle?, [CheckedContinuation<[String: Any], Error>]) = lock.withLock {
            let p = process
            let o = stdoutHandle
            let e = stderrHandle
            let i = stdinHandle
            let w = Array(pendingRPC.values)
            webSocket?.cancel(with: .goingAway, reason: nil)
            webSocket = nil
            urlSession?.invalidateAndCancel()
            urlSession = nil
            sharedURL = nil
            process = nil
            stdoutHandle = nil
            stderrHandle = nil
            stdinHandle = nil
            started = false
            pendingRPC.removeAll()
            lineBuffer = Data()
            return (p, o, e, i, w)
        }

        outH?.readabilityHandler = nil
        errH?.readabilityHandler = nil
        try? inH?.close()
        if let proc, proc.isRunning {
            proc.terminate()
        }
        let err = NSError(domain: "DeckAppServer", code: 99, userInfo: [NSLocalizedDescriptionKey: "\(provider.displayName) App-Server 已停止"])
        for cont in waiters {
            cont.resume(throwing: err)
        }
    }

    private func handleProcessExit(status: Int32) {
        let (outH, errH, waiters): (FileHandle?, FileHandle?, [CheckedContinuation<[String: Any], Error>]) = lock.withLock {
            let o = stdoutHandle
            let e = stderrHandle
            let w = Array(pendingRPC.values)
            webSocket?.cancel(with: .goingAway, reason: nil)
            webSocket = nil
            urlSession?.invalidateAndCancel()
            urlSession = nil
            sharedURL = nil
            stdoutHandle = nil
            stderrHandle = nil
            stdinHandle = nil
            started = false
            pendingRPC.removeAll()
            return (o, e, w)
        }
        outH?.readabilityHandler = nil
        errH?.readabilityHandler = nil
        let err = NSError(domain: "DeckAppServer", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "\(provider.displayName) App-Server 意外退出 (\(status))"])
        for cont in waiters {
            cont.resume(throwing: err)
        }
        onTermination?(status)
    }

    private func handleStdoutChunk(_ chunk: Data) {
        ioQueue.async { [weak self] in
            guard let self else { return }
            var completedLines: [Data] = []
            self.lock.withLock {
                self.lineBuffer.append(chunk)
                if self.lineBuffer.count > 64 * 1024 * 1024 {
                    self.lineBuffer.removeAll(keepingCapacity: false)
                    return
                }
                while let nlIndex = self.lineBuffer.firstIndex(of: 0x0A) {
                    let line = self.lineBuffer.subdata(in: self.lineBuffer.startIndex..<nlIndex)
                    self.lineBuffer.removeSubrange(self.lineBuffer.startIndex...nlIndex)
                    if !line.isEmpty {
                        completedLines.append(line)
                    }
                }
            }
            for lineData in completedLines {
                self.dispatchJSONLine(lineData)
            }
        }
    }

    private func dispatchJSONLine(_ data: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }
        let method = obj["method"] as? String
        let hasID = obj["id"] != nil && !(obj["id"] is NSNull)

        if let method, hasID, let rpcID = DeckJSONRPCID(anyValue: obj["id"]) {
            // Incoming server request (approvals, user input)
            let params = (obj["params"] as? [String: Any]) ?? [:]
            onServerRequest?(rpcID, method, params)
            return
        }

        if let method {
            // Server notification
            let params = (obj["params"] as? [String: Any]) ?? [:]
            onNotification?(method, params)
            return
        }

        if hasID, let rpcID = DeckJSONRPCID(anyValue: obj["id"]) {
            // RPC response
            let cont: CheckedContinuation<[String: Any], Error>? = lock.withLock {
                pendingRPC.removeValue(forKey: rpcID.stringKey)
            }
            guard let cont else { return }
            if let errDict = obj["error"] as? [String: Any] {
                let msg = (errDict["message"] as? String) ?? "App-Server RPC 错误"
                let code = (errDict["code"] as? Int) ?? -1
                cont.resume(throwing: NSError(domain: "DeckAppServerRPC", code: code, userInfo: [NSLocalizedDescriptionKey: msg]))
            } else {
                let result = (obj["result"] as? [String: Any]) ?? [:]
                cont.resume(returning: result)
            }
        }
    }

    private func writeJSON(_ object: [String: Any]) throws {
        var payload = try JSONSerialization.data(withJSONObject: object)
        let socketTask: URLSessionWebSocketTask? = lock.withLock { webSocket }
        if let socketTask {
            socketTask.send(.string(String(decoding: payload, as: UTF8.self))) { _ in }
            return
        }
        payload.append(0x0A)
        let handle: FileHandle? = lock.withLock { stdinHandle }
        guard let handle else {
            throw NSError(domain: "DeckAppServer", code: 2, userInfo: [NSLocalizedDescriptionKey: "\(provider.displayName) App-Server 未启动"])
        }
        try handle.write(contentsOf: payload)
    }

    public func request(method: String, params: [String: Any] = [:]) async throws -> [String: Any] {
        try await request(method: method, params: params, timeout: nil)
    }

    private func request(method: String, params: [String: Any], timeout: TimeInterval?) async throws -> [String: Any] {
        if let stub = stubResponder { return try stub(method, params) }
        let id: Int = lock.withLock {
            let v = nextID
            nextID += 1
            return v
        }
        let body: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "method": method,
            "params": params
        ]
        let expiry = timeout.map { limit in
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(limit * 1_000_000_000))
                guard !Task.isCancelled, let self else { return }
                let pending = self.lock.withLock { self.pendingRPC.removeValue(forKey: String(id)) }
                pending?.resume(throwing: DeckRPCTimeout(method: method))
            }
        }
        defer { expiry?.cancel() }
        return try await withCheckedThrowingContinuation { cont in
            lock.withLock {
                pendingRPC[String(id)] = cont
            }
            do {
                try writeJSON(body)
            } catch {
                let removed = lock.withLock { pendingRPC.removeValue(forKey: String(id)) }
                removed?.resume(throwing: error)
            }
        }
    }

    public func notify(method: String, params: [String: Any]?) throws {
        var body: [String: Any] = [
            "jsonrpc": "2.0",
            "method": method
        ]
        if let params {
            body["params"] = params
        }
        try writeJSON(body)
    }

    public func respondToServerRequest(id: DeckJSONRPCID, result: [String: Any]) {
        let body: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id.rawValue,
            "result": result
        ]
        if let stub = stubResponder {
            _ = try? stub("(response)", body)
            return
        }
        try? writeJSON(body)
    }

    // MARK: - Typed High-Level Methods

    public func listModels() async throws -> [DeckAppServerModel] {
        var collected: [DeckAppServerModel] = []
        var seen = Set<String>()
        var cursor = ""
        var visitedCursors = Set<String>()

        for _ in 0..<10 {
            // Hidden models too (Codex): the picker lists them under "Show more". A server that
            // refuses the option is asked again without it.
            let params: [String: Any] = cursor.isEmpty ? [:] : ["cursor": cursor]
            let res: [String: Any]
            if provider == .codex {
                var withHidden = params
                withHidden["includeHidden"] = true
                if let answered = try? await request(method: "model/list", params: withHidden) {
                    res = answered
                } else {
                    res = try await request(method: "model/list", params: params)
                }
            } else {
                res = try await request(method: "model/list", params: params)
            }
            for item in Self.parseModels(from: res) {
                let key = item.model.isEmpty ? item.id : item.model
                if seen.insert(key).inserted {
                    collected.append(item)
                }
            }
            let nextCursor = (res["nextCursor"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !nextCursor.isEmpty, visitedCursors.insert(nextCursor).inserted else {
                break
            }
            cursor = nextCursor
        }
        return collected
    }

    public func listThreads(limit: Int = 35) async throws -> [DeckAppServerThreadSummary] {
        let res = try await request(method: "thread/list", params: ["limit": limit])
        return Self.parseThreadSummaries(from: res, provider: provider)
    }

    public func readThread(threadID: String) async throws -> DeckAppServerThreadSnapshot {
        let res = try await request(
            method: "thread/read",
            params: ["threadId": threadID, "includeTurns": true]
        )
        return Self.parseThreadSnapshot(from: res, provider: provider)
    }

    /// Without `accessMode` the thread keeps the approval policy and sandbox it has; the snapshot
    /// carries the ones in effect either way.
    public func resumeThread(
        threadID: String,
        cwd: String?,
        model: String?,
        accessMode: DeckAccessMode?
    ) async throws -> DeckAppServerThreadSnapshot {
        var params: [String: Any] = ["threadId": threadID]
        if let accessMode {
            params["approvalPolicy"] = accessMode.approvalPolicyString
            params["sandbox"] = accessMode.threadSandboxString
        }
        if let cwd, !cwd.isEmpty { params["cwd"] = cwd }
        if let model, !model.isEmpty { params["model"] = model }
        let res = try await request(method: "thread/resume", params: params)
        let snapshot = Self.parseThreadSnapshot(from: res, provider: provider)
        if let permissions = snapshot.permissions { onThreadPermissions?(threadID, permissions) }
        if let tier = Self.reportedServiceTier(from: res) { onThreadServiceTier?(threadID, tier) }
        return snapshot
    }

    /// `serviceTier`: the speed the thread starts with ("default", or a tier its model lists);
    /// nil leaves it to Codex's config.
    public func startThread(
        cwd: String?,
        model: String?,
        accessMode: DeckAccessMode,
        serviceTier: String? = nil
    ) async throws -> DeckAppServerThreadSummary {
        var params: [String: Any] = [
            "approvalPolicy": accessMode.approvalPolicyString,
            "sandbox": accessMode.threadSandboxString
        ]
        if let cwd, !cwd.isEmpty { params["cwd"] = cwd }
        if let model, !model.isEmpty { params["model"] = model }
        if let serviceTier, !serviceTier.isEmpty { params["serviceTier"] = serviceTier }
        let res = try await request(method: "thread/start", params: params)
        let threadDict = (res["thread"] as? [String: Any]) ?? res
        let summary = Self.parseThreadSummaryDict(threadDict, provider: provider)
            ?? DeckAppServerThreadSummary(provider: provider, threadID: UUID().uuidString, cwd: cwd ?? "")
        if let permissions = DeckAppServerPermissions(from: res) { onThreadPermissions?(summary.threadID, permissions) }
        if let tier = Self.reportedServiceTier(from: res) { onThreadServiceTier?(summary.threadID, tier) }
        return summary
    }

    public func setThreadName(threadID: String, name: String) async throws {
        _ = try await request(method: "thread/name/set", params: [
            "threadId": threadID,
            "name": name
        ])
    }

    public func forkThread(threadID: String) async throws -> DeckAppServerThreadSummary {
        let res = try await request(method: "thread/fork", params: ["threadId": threadID])
        let threadDict = (res["thread"] as? [String: Any]) ?? res
        return Self.parseThreadSummaryDict(threadDict, provider: provider)
            ?? DeckAppServerThreadSummary(provider: provider, threadID: threadID)
    }

    public func archiveThread(threadID: String) async throws {
        _ = try await request(method: "thread/archive", params: ["threadId": threadID])
    }

    public func compactThread(threadID: String) async throws {
        _ = try await request(method: "thread/compact/start", params: ["threadId": threadID])
    }

    public func startTurn(
        threadID: String,
        text: String,
        images: [String] = [],
        model: String?,
        effort: String?,
        accessMode: DeckAccessMode?,
        planMode: Bool,
        serviceTier: String? = nil
    ) async throws -> String? {
        var params: [String: Any] = [
            "threadId": threadID,
            // Images the prompt names (attached in the composer) and pasted images (temporary
            // files) go as `localImage`.
            "input": DeckAttachments.appServerInputs(for: text, images: images)
        ]
        // The policy and sandbox hold for this turn and the ones after it; without them the
        // thread keeps what it has.
        if let accessMode {
            params["approvalPolicy"] = accessMode.approvalPolicyString
            params["sandboxPolicy"] = accessMode.turnSandboxPolicyObject
        }
        if let model, !model.isEmpty {
            params["model"] = model
        }
        if let effort, !effort.isEmpty {
            params["effort"] = effort
        }
        // The speed picked for the conversation, on every turn while one is picked (it holds for
        // the turns after too); nil leaves the thread's own.
        if let serviceTier, !serviceTier.isEmpty {
            params["serviceTier"] = serviceTier
        }
        if planMode, let resolvedModel = model, !resolvedModel.isEmpty {
            var settings: [String: Any] = ["model": resolvedModel]
            if let effort, !effort.isEmpty {
                settings["reasoning_effort"] = effort
            }
            params["collaborationMode"] = [
                "mode": "plan",
                "settings": settings
            ]
        }

        let res = try await request(method: "turn/start", params: params)
        if let turn = res["turn"] as? [String: Any], let id = turn["id"] as? String {
            return id
        }
        return res["turnId"] as? String
    }

    public func steerTurn(threadID: String, expectedTurnID: String, text: String, images: [String] = []) async throws {
        _ = try await request(method: "turn/steer", params: [
            "threadId": threadID,
            "expectedTurnId": expectedTurnID,
            "input": DeckAttachments.appServerInputs(for: text, images: images)
        ])
    }

    func runningTurnID(threadID: String) async throws -> String? {
        let result = try await request(method: "thread/read", params: ["threadId": threadID, "includeTurns": true], timeout: 6)
        guard let thread = result["thread"] as? [String: Any], thread["id"] as? String == threadID,
              let turn = (thread["turns"] as? [[String: Any]])?.last, turn["status"] as? String == "inProgress" else { return nil }
        return turn["id"] as? String
    }

    public func interruptTurn(threadID: String, turnID: String) async throws {
        _ = try await request(method: "turn/interrupt", params: [
            "threadId": threadID,
            "turnId": turnID
        ], timeout: 6)
    }

    // MARK: - Pure Static JSON Parsers (Test-Verified)

    public static func parseModels(from result: [String: Any]) -> [DeckAppServerModel] {
        guard let arr = result["data"] as? [[String: Any]] else { return [] }
        return arr.compactMap { item in
            let id = (item["id"] as? String) ?? (item["model"] as? String) ?? ""
            guard !id.isEmpty else { return nil }
            let model = (item["model"] as? String) ?? id
            let displayName = (item["displayName"] as? String) ?? model
            let desc = (item["description"] as? String) ?? ""
            let hidden = (item["hidden"] as? Bool) ?? false
            let isDefault = (item["isDefault"] as? Bool) ?? false
            let defaultEffort = item["defaultReasoningEffort"] as? String
            let ctx = item["contextWindow"] as? Int
            let effortsRaw = (item["supportedReasoningEfforts"] as? [[String: Any]]) ?? []
            let efforts = effortsRaw.compactMap { row -> DeckReasoningEffortOption? in
                guard let eff = row["reasoningEffort"] as? String, !eff.isEmpty else { return nil }
                return DeckReasoningEffortOption(
                    effort: eff,
                    description: (row["description"] as? String) ?? ""
                )
            }
            let defaultTier = (item["defaultServiceTier"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            return DeckAppServerModel(
                id: id,
                model: model,
                displayName: displayName,
                description: desc,
                supportedEfforts: efforts,
                defaultEffort: defaultEffort,
                contextWindow: ctx,
                hidden: hidden,
                isDefault: isDefault,
                serviceTiers: DeckServiceTier.parse(tiers: item["serviceTiers"], additional: item["additionalSpeedTiers"]),
                defaultServiceTier: defaultTier
            )
        }
    }

    /// The service tier a thread reports (`thread/start`, `thread/resume`, `threadSettings` of
    /// `thread/settings/updated`): nil when the message does not say, the standard tier for a
    /// null.
    public static func reportedServiceTier(from dict: [String: Any]) -> String? {
        let source = (dict["threadSettings"] as? [String: Any]) ?? dict
        guard let raw = source["serviceTier"] else { return nil }
        guard let tier = (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !tier.isEmpty else {
            return DeckServiceTier.standardID
        }
        return tier
    }

    public static func parseThreadSummaries(
        from result: [String: Any],
        provider: DeckAppServerProvider
    ) -> [DeckAppServerThreadSummary] {
        guard let arr = result["data"] as? [[String: Any]] else { return [] }
        return arr.compactMap { parseThreadSummaryDict($0, provider: provider) }
    }

    public static func parseThreadSummaryDict(
        _ dict: [String: Any],
        provider: DeckAppServerProvider
    ) -> DeckAppServerThreadSummary? {
        guard let tid = dict["id"] as? String, !tid.isEmpty else { return nil }
        let name = (dict["name"] as? String) ?? ""
        let preview = (dict["preview"] as? String) ?? ""
        let cwd = (dict["cwd"] as? String) ?? ""
        let model = dict["model"] as? String
        let effort = dict["reasoningEffort"] as? String
        let gitInfo = dict["gitInfo"] as? [String: Any]
        let gitBranch = gitInfo?["branch"] as? String
        let updatedAt = (dict["updatedAt"] as? Double)
            ?? (dict["updatedAt"] as? Int).map(Double.init)
            ?? (dict["recencyAt"] as? Double)
            ?? 0
        let status = dict["status"] as? [String: Any]
        let statusType = (status?["type"] as? String) ?? "notLoaded"

        return DeckAppServerThreadSummary(
            provider: provider,
            threadID: tid,
            name: name,
            preview: preview,
            cwd: cwd,
            model: model,
            reasoningEffort: effort,
            gitBranch: gitBranch,
            updatedAt: updatedAt,
            statusType: statusType
        )
    }

    public static func parseThreadSnapshot(
        from result: [String: Any],
        provider: DeckAppServerProvider
    ) -> DeckAppServerThreadSnapshot {
        let threadDict = (result["thread"] as? [String: Any]) ?? result
        let summary = parseThreadSummaryDict(threadDict, provider: provider)
            ?? DeckAppServerThreadSummary(provider: provider, threadID: "")
        let rawTurns = (threadDict["turns"] as? [[String: Any]]) ?? []
        let turns = parseTurns(from: rawTurns)
        return DeckAppServerThreadSnapshot(summary: summary, turns: turns, permissions: DeckAppServerPermissions(from: result))
    }

    public static func parseTurns(from rawTurns: [[String: Any]]) -> [DeckTranscriptTurn] {
        var out: [DeckTranscriptTurn] = []

        for (tIdx, rawTurn) in rawTurns.enumerated() {
            let turnID = (rawTurn["id"] as? String) ?? "turn-\(tIdx)"
            let items = (rawTurn["items"] as? [[String: Any]]) ?? []

            var steps: [DeckTimelineStep] = []

            func flushAssistantIfNeeded(suffix: String) {
                guard !steps.isEmpty else { return }
                if let lastNonTextIdx = steps.lastIndex(where: { $0.kind == .thinking || $0.kind == .tool }) {
                    for idx in steps.indices where idx < lastNonTextIdx && steps[idx].kind == .text {
                        steps[idx].kind = .commentary
                    }
                }
                let thoughts = steps.filter { $0.kind == .thinking }.compactMap(\.text)
                let tools = steps.filter { $0.kind == .tool }.compactMap(\.tool)
                let texts = steps.filter { $0.kind == .text }.compactMap(\.text)
                out.append(
                    DeckTranscriptTurn(
                        id: "\(turnID)-\(suffix)-\(out.count)",
                        kind: .assistant,
                        text: texts.joined(separator: "\n\n"),
                        thinking: thoughts.isEmpty ? nil : thoughts.joined(separator: "\n\n"),
                        tools: tools,
                        steps: steps
                    )
                )
                steps.removeAll()
            }

            for (iIdx, item) in items.enumerated() {
                let type = (item["type"] as? String) ?? ""
                let itemID = item["id"] as? String
                let stepID = "\(turnID)-s-\(iIdx)"

                switch type {
                case "userMessage":
                    flushAssistantIfNeeded(suffix: "pre")
                    // A reply to Codex's async question reads as its answers (DeckCodexAsyncQuestion).
                    let raw = extractUserMessageText(item)
                    let prompt = DeckCodexAsyncQuestion.parseReply(raw).map(DeckCodexAsyncQuestion.replySummary) ?? raw
                    let images = userMessageImages(item)
                    if !prompt.isEmpty || !images.isEmpty {
                        out.append(DeckTranscriptTurn(id: "\(turnID)-u-\(iIdx)", kind: .user, text: prompt, images: images))
                    }

                case "reasoning":
                    let summary = extractTextArrayOrString(item["summary"])
                    let content = extractTextArrayOrString(item["content"])
                    let combined = [summary, content].filter { !$0.isEmpty }.joined(separator: "\n")
                    if !combined.isEmpty {
                        steps.append(DeckTimelineStep(id: stepID, kind: .thinking, text: combined, itemID: itemID))
                    }

                case "plan":
                    // The plan the agent drew up: a checklist row, not part of the answer.
                    if let txt = item["text"] as? String, !txt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        steps.append(DeckTimelineStep(id: stepID, kind: .tool,
                                                      tool: DeckToolSummary(name: "Plan", detail: "计划", output: txt), itemID: itemID))
                    }

                case "agentMessage" where !DeckCodexAsyncQuestion.questions(ofItem: item).isEmpty:
                    // Codex's async question: Claude Code's AskUserQuestion row.
                    steps.append(DeckTimelineStep(id: stepID, kind: .tool,
                                                  tool: DeckCodexAsyncQuestion.toolSummary(DeckCodexAsyncQuestion.questions(ofItem: item)), itemID: itemID))

                case "agentMessage":
                    if let txt = item["text"] as? String, !txt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        let phase = (item["phase"] as? String)?.lowercased() ?? ""
                        steps.append(DeckTimelineStep(
                            id: stepID,
                            kind: phase == "commentary" ? .commentary : .text,
                            text: txt,
                            itemID: itemID
                        ))
                    }

                default:
                    if let tool = DeckAppServerItems.tool(type: type, item: item) {
                        steps.append(DeckTimelineStep(id: stepID, kind: .tool, tool: tool, itemID: itemID))
                    }
                }
            }
            flushAssistantIfNeeded(suffix: "end")
            // A turn that failed (usage limit, auth, network): its error is the end of it.
            if (rawTurn["status"] as? String) == "failed",
               let message = turnErrorText(rawTurn["error"]) {
                out.append(DeckTranscriptTurn(id: turnErrorRowID(turnID: turnID), kind: .system, text: message))
            }
        }

        return out
    }

    /// The row a failed turn's error is shown in; the same id live (`error`, `turn/completed`)
    /// and when the thread is read again, so it is shown once.
    public static func turnErrorRowID(turnID: String) -> String { "\(turnID)-error" }

    /// What a Codex / TRAE turn error says: `{message, codexErrorInfo, additionalDetails}` (the
    /// `error` notification's `error`, a failed turn's `error`). The message carries the reset
    /// time of a usage limit ("…or try again at 4:45 PM.").
    public static func turnErrorText(_ raw: Any?) -> String? {
        let dict = raw as? [String: Any]
        let message = ((dict?["message"] as? String) ?? (raw as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else { return nil }
        let details = (dict?["additionalDetails"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return details.isEmpty || message.contains(details) ? message : message + "\n" + details
    }

    public static func parseApprovalRequest(
        id: DeckJSONRPCID,
        method: String,
        params: [String: Any],
        provider: DeckAppServerProvider
    ) -> DeckAppServerApprovalRequest? {
        let threadID = (params["threadId"] as? String) ?? ""
        let turnID = (params["turnId"] as? String) ?? ""
        let itemID = (params["itemId"] as? String) ?? ""
        guard !threadID.isEmpty else { return nil }

        switch method {
        case "item/commandExecution/requestApproval":
            let cmd = (params["command"] as? String) ?? ""
            let cwd = params["cwd"] as? String
            let reason = params["reason"] as? String
            return DeckAppServerApprovalRequest(
                rawRequestID: id,
                provider: provider,
                threadID: threadID,
                turnID: turnID,
                itemID: itemID,
                kind: .commandExecution(command: cmd, cwd: cwd, reason: reason)
            )
        case "item/fileChange/requestApproval":
            let grantRoot = params["grantRoot"] as? String
            let reason = params["reason"] as? String
            return DeckAppServerApprovalRequest(
                rawRequestID: id,
                provider: provider,
                threadID: threadID,
                turnID: turnID,
                itemID: itemID,
                kind: .fileChange(grantRoot: grantRoot, reason: reason)
            )
        case "item/permissions/requestApproval":
            let requested = (params["permissions"] as? [String: Any]) ?? [:]
            let json = (try? JSONSerialization.data(withJSONObject: requested, options: [.sortedKeys]))
                .map { String(decoding: $0, as: UTF8.self) } ?? "{}"
            return DeckAppServerApprovalRequest(
                rawRequestID: id,
                provider: provider,
                threadID: threadID,
                turnID: turnID,
                itemID: itemID,
                kind: .permissions(
                    summary: Self.permissionRequestSummary(requested),
                    reason: params["reason"] as? String,
                    requestedJSON: json
                )
            )
        default:
            return nil
        }
    }

    /// What a permission request asks for, in a line: folders to read or write, network access.
    static func permissionRequestSummary(_ requested: [String: Any]) -> String {
        var parts: [String] = []
        if let fs = requested["fileSystem"] as? [String: Any] {
            for (key, label) in [("write", "写入"), ("read", "读取")] {
                if let paths = fs[key] as? [String], !paths.isEmpty {
                    parts.append("\(label) \(paths.joined(separator: ", "))")
                }
            }
            if parts.isEmpty, !fs.isEmpty { parts.append("文件系统访问") }
        }
        if let network = requested["network"] as? [String: Any], !network.isEmpty {
            if let enabled = network["enabled"] as? Bool {
                parts.append(enabled ? "访问网络" : "网络（关闭）")
            } else {
                parts.append("访问网络")
            }
        }
        return parts.isEmpty ? "额外权限" : parts.joined(separator: "；")
    }

    public static func parseUserInputRequest(
        id: DeckJSONRPCID,
        params: [String: Any],
        provider: DeckAppServerProvider
    ) -> DeckAppServerUserInputRequest? {
        let threadID = (params["threadId"] as? String) ?? ""
        let turnID = (params["turnId"] as? String) ?? ""
        let itemID = (params["itemId"] as? String) ?? ""
        guard !threadID.isEmpty,
              let rawQs = params["questions"] as? [[String: Any]] else { return nil }

        let questions = rawQs.compactMap { q -> DeckAppServerUserInputQuestion? in
            let qid = (q["id"] as? String) ?? ""
            let qtext = (q["question"] as? String) ?? ""
            guard !qid.isEmpty || !qtext.isEmpty else { return nil }
            let header = (q["header"] as? String) ?? ""
            let isOther = (q["isOther"] as? Bool) ?? false
            let isSecret = (q["isSecret"] as? Bool) ?? false
            let rawOpts = (q["options"] as? [[String: Any]]) ?? []
            let opts = rawOpts.compactMap { o -> DeckAppServerUserInputQuestion.Option? in
                guard let label = o["label"] as? String, !label.isEmpty else { return nil }
                return DeckAppServerUserInputQuestion.Option(
                    label: label,
                    description: (o["description"] as? String) ?? ""
                )
            }
            return DeckAppServerUserInputQuestion(
                id: qid.isEmpty ? header : qid,
                header: header,
                question: qtext,
                options: opts,
                isOther: isOther,
                isSecret: isSecret
            )
        }
        guard !questions.isEmpty else { return nil }

        return DeckAppServerUserInputRequest(
            rawRequestID: id,
            provider: provider,
            threadID: threadID,
            turnID: turnID,
            itemID: itemID,
            questions: questions
        )
    }

    public static func parsePlanSteps(from params: [String: Any]) -> [DeckPlanStep] {
        guard let arr = params["plan"] as? [[String: Any]] else { return [] }
        return arr.enumerated().compactMap { idx, item in
            guard let step = item["step"] as? String, !step.isEmpty else { return nil }
            let rawStatus = (item["status"] as? String)?.lowercased() ?? "pending"
            let status: DeckPlanStep.Status
            if rawStatus.contains("progress") {
                status = .inProgress
            } else if rawStatus == "completed" || rawStatus == "done" {
                status = .completed
            } else {
                status = .pending
            }
            return DeckPlanStep(id: "plan-\(idx)-\(step)", step: step, status: status)
        }
    }

    public static func parseTokenUsage(from params: [String: Any]) -> DeckTokenUsageSnapshot? {
        guard let usage = params["tokenUsage"] as? [String: Any],
              let last = usage["last"] as? [String: Any] else { return nil }
        let totalTokens = (last["totalTokens"] as? Int) ?? 0
        let inputTokens = (last["inputTokens"] as? Int) ?? 0
        let cached = (last["cachedInputTokens"] as? Int) ?? 0
        let output = (last["outputTokens"] as? Int) ?? 0
        let reasoning = (last["reasoningOutputTokens"] as? Int) ?? 0
        let window = usage["modelContextWindow"] as? Int
        return DeckTokenUsageSnapshot(
            usedTokens: totalTokens,
            maxTokens: window,
            inputTokens: inputTokens,
            cachedInputTokens: cached,
            outputTokens: output,
            reasoningOutputTokens: reasoning
        )
    }

    private static func extractUserMessageText(_ item: [String: Any]) -> String {
        if let str = item["text"] as? String { return str }
        guard let content = item["content"] as? [[String: Any]] else { return "" }
        let parts = content.compactMap { part -> String? in
            if let text = part["text"] as? String { return text }
            if (part["type"] as? String) == "mention", let name = part["name"] as? String {
                return "@\(name)"
            }
            return nil
        }
        return parts.joined(separator: "\n")
    }

    /// The images of a `userMessage` item: `image` inputs with a data URL, and `localImage`
    /// files (a pasted image Codex saved, or a temporary file Deck wrote for its own prompt and
    /// has deleted since; `DeckTurnImages` remembers those). A web address or a TRAE upload key
    /// is not shown.
    static func userMessageImages(_ item: [String: Any]) -> [DeckTurnImage] {
        guard let content = item["content"] as? [[String: Any]] else { return [] }
        return content.compactMap { part -> DeckTurnImage? in
            switch part["type"] as? String {
            case "image":
                guard let url = (part["url"] as? String) ?? (part["image_url"] as? String) else { return nil }
                return DeckTurnImages.shared.image(dataURL: url)
            case "localImage", "local_image":
                guard let path = part["path"] as? String else { return nil }
                return DeckTurnImages.shared.image(file: path)
            default:
                return nil
            }
        }
    }

    private static func extractTextArrayOrString(_ value: Any?) -> String {
        if let str = value as? String {
            return str.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let arr = value as? [String] {
            return arr.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
        }
        return ""
    }
}

/// The row an app-server item shows as, from the start of the item to its end: the conversation
/// read back from the server and the live notifications build it the same way.
enum DeckAppServerItems {
    static func tool(type: String, item: [String: Any], streamedOutput: String? = nil) -> DeckToolSummary? {
        let status = (item["status"] as? String) ?? ""
        let failed = status == "failed" || status == "declined"
        var tool: DeckToolSummary
        switch type {
        case "commandExecution":
            tool = DeckToolSummary(
                name: "Bash",
                detail: (item["command"] as? String) ?? "",
                output: (item["aggregatedOutput"] as? String) ?? streamedOutput,
                exitCode: item["exitCode"] as? Int
            )
            if status == "declined" { tool.resultSummary = "已拒绝" }
        case "fileChange":
            let changes = DeckToolFileChange.codexChanges(item["changes"])
            let paths = changes.map(\.path)
            tool = DeckToolSummary(
                name: "Edit",
                detail: paths.isEmpty ? "修改文件" : paths.joined(separator: ", "),
                filePaths: paths.isEmpty ? nil : paths,
                fileChanges: changes.isEmpty ? nil : changes
            )
        case "mcpToolCall", "dynamicToolCall":
            let server = (item["server"] as? String) ?? (item["namespace"] as? String)
            let name = [server, item["tool"] as? String].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ".")
            tool = DeckToolSummary(name: name.isEmpty ? "MCP" : name, detail: argumentsSummary(item["arguments"]))
            let content = ((item["result"] as? [String: Any])?["content"] as? [[String: Any]])
                ?? (item["contentItems"] as? [[String: Any]])
            let text = (content ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
            let error = (item["error"] as? [String: Any])?["message"] as? String
            if let output = error ?? (text.isEmpty ? nil : text) { tool.output = String(output.prefix(8000)) }
            if error != nil || (item["success"] as? Bool) == false { tool.isError = true }
        case "webSearch":
            let action = item["action"] as? [String: Any]
            let query = (item["query"] as? String) ?? ""
            switch action?["type"] as? String {
            case "openPage":
                tool = DeckToolSummary(name: "WebFetch", detail: (action?["url"] as? String) ?? query)
            case "findInPage":
                let pattern = (action?["pattern"] as? String).map { "“\($0)”" }
                tool = DeckToolSummary(name: "WebFetch", detail: [pattern, action?["url"] as? String].compactMap { $0 }.joined(separator: " · "))
            default:
                let queries = (action?["queries"] as? [String]) ?? []
                tool = DeckToolSummary(name: "WebSearch", detail: query.isEmpty ? queries.joined(separator: " · ") : query)
            }
        case "imageView":
            tool = DeckToolSummary(name: "ImageView", detail: (item["path"] as? String) ?? "")
        case "sleep":
            tool = DeckToolSummary(name: "Sleep", detail: "\(((item["durationMs"] as? Int) ?? 0) / 1000)s")
        case "imageGeneration":
            tool = DeckToolSummary(name: "ImageGen", detail: (item["savedPath"] as? String) ?? (item["revisedPrompt"] as? String) ?? "")
        case "collabAgentToolCall":
            tool = subagentTool(item)
        case "enteredReviewMode":
            tool = DeckToolSummary(name: "Review", detail: (item["review"] as? String) ?? "代码审查")
        default:
            return nil
        }
        if failed { tool.isError = true }
        if let ms = item["durationMs"] as? Int, ms > 0, type != "sleep" { tool.durationMs = ms }
        return tool
    }

    /// A call to another agent: spawning one, writing to it, waiting for it.
    private static func subagentTool(_ item: [String: Any]) -> DeckToolSummary {
        let prompt = (item["prompt"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let receivers = ((item["receiverThreadIds"] as? [String]) ?? []).map { String($0.suffix(8)) }
        let firstLine = prompt.flatMap { $0.split(separator: "\n").first.map(String.init) }
        var tool: DeckToolSummary
        switch (item["tool"] as? String) ?? "" {
        case "spawnAgent":
            tool = DeckToolSummary(name: "Agent", detail: firstLine.map { String($0.prefix(140)) } ?? "子代理")
            tool.resultSummary = [item["model"] as? String, item["reasoningEffort"] as? String].compactMap { $0 }.joined(separator: " · ")
        case "sendInput", "sendMessage", "followupTask":
            tool = DeckToolSummary(name: "SendMessage", detail: receivers.isEmpty ? "" : "→ " + receivers.joined(separator: ", "))
        case "wait":
            tool = DeckToolSummary(name: "Poll", detail: "等待子代理" + (receivers.isEmpty ? "" : " " + receivers.joined(separator: ", ")))
        case "closeAgent":
            tool = DeckToolSummary(name: "TaskStop", detail: "关闭子代理 " + receivers.joined(separator: ", "))
        case "interruptAgent":
            tool = DeckToolSummary(name: "TaskStop", detail: "中断子代理 " + receivers.joined(separator: ", "))
        case "resumeAgent":
            tool = DeckToolSummary(name: "Agent", detail: "恢复子代理 " + receivers.joined(separator: ", "))
        default:
            tool = DeckToolSummary(name: "Agent", detail: "列出子代理")
        }
        if tool.resultSummary?.isEmpty == true { tool.resultSummary = nil }
        tool.hint = prompt.map { String($0.prefix(600)) }
        let states = ((item["agentsStates"] as? [String: Any]) ?? [:]).sorted { $0.key < $1.key }
        let reports = states.compactMap { id, raw -> String? in
            guard let state = raw as? [String: Any] else { return nil }
            let message = (state["message"] as? String) ?? ""
            let status = (state["status"] as? String) ?? ""
            return message.isEmpty ? nil : "[\(id.suffix(8)) · \(status)]\n\(message)"
        }
        if !reports.isEmpty { tool.output = String(reports.joined(separator: "\n\n").prefix(8000)) }
        return tool
    }

    private static func argumentsSummary(_ raw: Any?) -> String {
        guard let args = raw as? [String: Any], !args.isEmpty else { return "" }
        for key in ["command", "path", "file_path", "query", "url", "intention", "action", "prompt", "name"] {
            if let value = args[key] as? String, !value.isEmpty { return String(value.prefix(140)) }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: args, options: [.sortedKeys]),
              let str = String(data: data, encoding: .utf8) else { return "" }
        return String(str.prefix(140))
    }
}
