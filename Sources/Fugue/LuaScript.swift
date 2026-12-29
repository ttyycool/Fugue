import Foundation
import CLua
import Darwin
import FugueConfigurationValue
import FugueFoundation
import FugueControlProtocol

/// How a script reaches the running app.
protocol LuaScriptTransport: AnyObject {
    func exchange(_ request: LocalControlRequest) throws -> [String: Any]
    /// Starts delivering wire events. Returns a function that stops delivery.
    func subscribe(_ request: LocalControlRequest, deliver: @escaping ([String: Any]) -> Void,
                   ended: @escaping (String) -> Void) throws -> () -> Void
}

/// The control socket: one connection per call, and one long-lived `events` stream.
final class LocalControlSocketTransport: LuaScriptTransport {
    let path: String
    init(path: String) { self.path = path }
    func exchange(_ request: LocalControlRequest) throws -> [String: Any] {
        try LocalControlSocket.exchange(request, path: path)
    }
    func subscribe(_ request: LocalControlRequest, deliver: @escaping ([String: Any]) -> Void,
                   ended: @escaping (String) -> Void) throws -> () -> Void {
        let (reader, _) = try LocalControlSocket.openStream(request, path: path)
        let thread = Thread {
            defer { reader.close() }
            do {
                while let line = try reader.next(timeout: nil) {
                    if let value = try? JSONSerialization.jsonObject(with: line) as? [String: Any] { deliver(value) }
                }
            } catch { ended(error.localizedDescription) }
        }
        thread.name = "fugue.script.events"
        thread.start()
        return { reader.shutdown() }
    }
}

/// Runs one `fugue do` script to completion in this process.
final class LuaScriptRuntime {
    struct Options {
        var args: [String: ConfigurationValue] = [:]
        var sessionID: String?
        var blockID: String?
        var scopeSession: String?
        var scopeLabel: String?
        var all = false
        var duration: Double?
        var failFast = false
        var indent = false
    }
    enum Item {
        case event([String: Any])
        case output(Int, String, Data)
        case exit(Int, [String: Any], Data, Int, Bool, Bool)
        case ended(String)
    }

    let options: Options
    private let transport: LuaScriptTransport?
    private let standardOutput: (Data) -> Void
    private let standardError: (String) -> Void
    private let condition = NSCondition()
    private var items: [Item] = []
    private static let maximumQueuedEvents = 100_000
    private var processes: [Int: LuaScriptProcess] = [:]
    private var processSequence = 0
    private let processLock = NSLock()
    private var eventsError: String?

    init(options: Options, transport: LuaScriptTransport?,
         standardOutput: @escaping (Data) -> Void = { data in
             // Lua's print and io.write share C stdio; keep their order.
             data.withUnsafeBytes { _ = fwrite($0.baseAddress, 1, data.count, stdout) }; fflush(stdout)
         },
         standardError: @escaping (String) -> Void = { text in fflush(stdout); fputs(text + "\n", stderr); fflush(stderr) }) {
        self.options = options; self.transport = transport
        self.standardOutput = standardOutput; self.standardError = standardError
    }

    static func prelude() throws -> String {
        guard let bundle = FugueResources.bundle,
              let common = bundle.url(forResource: "common", withExtension: "lua", subdirectory: "LuaConfig"),
              let script = bundle.url(forResource: "script", withExtension: "lua", subdirectory: "LuaConfig") else {
            throw LocalControlFailure("Lua script support is missing")
        }
        return try String(contentsOf: common, encoding: .utf8) + "\n" + String(contentsOf: script, encoding: .utf8)
    }

    /// Runs `code` and returns the exit status: the script's `fugue.stop` code,
    /// 0 when it finishes, or 1 after printing `Error: …`.
    func run(code: String, chunkName: String, directory: String) -> Int32 {
        var source = code
        if source.hasPrefix("#!") { source = "--" + source.dropFirst(2) }
        let stopEvents = startEvents()
        defer { stopEvents?(); stopProcesses() }
        let prelude: String
        do { prelude = try Self.prelude() } catch { standardError("Error: " + error.localizedDescription); return 1 }
        guard let state = fugue_lua_script_create(luaScriptHost, Unmanaged.passUnretained(self).toOpaque()) else {
            standardError("Error: cannot allocate Lua"); return 1
        }
        defer { fugue_lua_destroy(state) }
        var setup: [String: Any] = ["args": options.args.mapValues(\.jsonObjectValue), "all": options.all,
                                    "fail_fast": options.failFast, "indent": options.indent, "events": stopEvents != nil]
        if let value = options.sessionID { setup["session_id"] = value }
        if let value = options.blockID { setup["block_id"] = value }
        if let value = options.scopeSession { setup["scope_session"] = value }
        if let value = options.scopeLabel { setup["scope_label"] = value }
        if let value = options.duration { setup["duration"] = value }
        if let eventsError { setup["events_error"] = eventsError }
        let setupJSON = (try? JSONSerialization.data(withJSONObject: setup)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        let bytes = Array(source.utf8)
        let result: UnsafePointer<CChar>? = bytes.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress, !buffer.isEmpty else {
                var empty: CChar = 0
                return fugue_lua_script_run(state, prelude, &empty, 0, chunkName, directory, setupJSON)
            }
            return base.withMemoryRebound(to: CChar.self, capacity: buffer.count) { pointer in
                fugue_lua_script_run(state, prelude, pointer, buffer.count, chunkName, directory, setupJSON)
            }
        }
        guard let result else {
            standardError("Error: " + String(cString: fugue_lua_error(state)))
            return 1
        }
        guard let value = try? JSONSerialization.jsonObject(with: Data(String(cString: result).utf8)) as? [String: Any] else {
            standardError("Error: invalid script result"); return 1
        }
        switch value["status"] as? String {
        case "ok": return 0
        case "stopped": return Int32(truncatingIfNeeded: (value["code"] as? Int) ?? 0)
        default:
            standardError("Error: " + ((value["error"] as? String) ?? "the script failed"))
            return 1
        }
    }

    private func startEvents() -> (() -> Void)? {
        guard let transport else { eventsError = "No running Fugue app; events are unavailable"; return nil }
        do {
            return try transport.subscribe(LocalControlRequest(op: "events", scope: "all"), deliver: { [weak self] event in
                self?.enqueue(.event(event))
            }, ended: { [weak self] message in self?.enqueue(.ended(message)) })
        } catch {
            eventsError = "Events are unavailable: " + error.localizedDescription
            return nil
        }
    }

    func enqueue(_ item: Item) {
        condition.lock()
        if case .event = item, items.count >= Self.maximumQueuedEvents, let index = items.firstIndex(where: { if case .event = $0 { return true }; return false }) {
            items.remove(at: index)
        }
        items.append(item)
        condition.signal()
        condition.unlock()
    }

    private func next(timeout: Double?) -> Item? {
        condition.lock(); defer { condition.unlock() }
        let deadline = timeout.map { Date().addingTimeInterval(max(0, $0)) }
        while items.isEmpty {
            if let deadline {
                if !condition.wait(until: deadline) { break }
            } else { condition.wait() }
        }
        return items.isEmpty ? nil : items.removeFirst()
    }

    private func stopProcesses() {
        processLock.lock(); let running = processes.values; processes = [:]; processLock.unlock()
        for process in running where !process.detached { process.kill(SIGTERM) }
    }

    private func process(_ payload: [String: Any]) throws -> LuaScriptProcess {
        guard let id = (payload["id"] as? NSNumber)?.intValue else { throw LocalControlFailure("bad process") }
        processLock.lock(); defer { processLock.unlock() }
        guard let process = processes[id] else { throw LocalControlFailure("the command has finished") }
        return process
    }

    private static func json(_ value: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed])) ?? Data("{}".utf8)
    }

    private func request(_ op: String, _ payload: [String: Any]) -> [String: Any] {
        guard let transport else { return ["ok": false, "error": "No running Fugue app; open Fugue first"] }
        do {
            var request = LocalControlRequest(op: op)
            if op == "call" {
                request.method = payload["method"] as? String
                request.args = try Self.configurationObject(payload["args"])
                let value = try transport.exchange(request)
                return ["ok": true, "result": value["result"] ?? NSNull()]
            }
            request.action = payload["action"] as? String
            request.block = payload["block_id"] as? String
            let args = try Self.configurationObject(payload["args"])
            request.args = args.isEmpty ? nil : args
            var value = try transport.exchange(request)
            value.removeValue(forKey: "ok"); value.removeValue(forKey: "protocol")
            return ["ok": true, "result": value]
        } catch {
            return ["ok": false, "error": error.localizedDescription]
        }
    }

    static func configurationObject(_ value: Any?) throws -> [String: ConfigurationValue] {
        guard let value, !(value is NSNull) else { return [:] }
        if let array = value as? [Any], array.isEmpty { return [:] }
        guard value is [String: Any] else { throw LocalControlFailure("args must be a table") }
        let data = try JSONSerialization.data(withJSONObject: value)
        return try JSONDecoder().decode([String: ConfigurationValue].self, from: data)
    }

    /// One `_fugue_host` call. Returns JSON and optional raw bytes.
    fileprivate func host(_ op: String, _ payloadData: Data, _ raw: Data?) throws -> (Data, Data?) {
        let decoded = (try? JSONSerialization.jsonObject(with: payloadData))
            ?? (try? JSONSerialization.jsonObject(with: Data(String(decoding: payloadData, as: UTF8.self).utf8)))
        let payload = decoded as? [String: Any] ?? [:]
        switch op {
        case "now":
            return (Self.json(["t": ProcessInfo.processInfo.systemUptime]), nil)
        case "call", "do":
            return (Self.json(request(op, payload)), nil)
        case "poll":
            let timeout = (payload["timeout"] as? NSNumber)?.doubleValue
            switch next(timeout: timeout) {
            case nil: return (Self.json([:] as [String: Any]), nil)
            case .event(let event)?: return (Self.json(["kind": "event", "event": event]), nil)
            case .ended(let message)?: return (Self.json(["kind": "ended", "error": message]), nil)
            case let .output(id, stream, data)?: return (Self.json(["kind": "output", "id": id, "stream": stream]), data)
            case let .exit(id, result, data, stdoutLength, discardOut, discardErr)?:
                processLock.lock(); processes.removeValue(forKey: id); processLock.unlock()
                return (Self.json(["kind": "exit", "id": id, "result": result, "stdout_length": stdoutLength,
                                   "discard_stdout": discardOut, "discard_stderr": discardErr]), data)
            }
        case "exec_start":
            do {
                processLock.lock(); processSequence += 1; let id = processSequence; processLock.unlock()
                let process = try LuaScriptProcess(id: id, payload: payload, stdin: raw) { [weak self] item in self?.enqueue(item) }
                processLock.lock(); processes[id] = process; processLock.unlock()
                process.begin()
                return (Self.json(["ok": true, "id": id, "pid": Int(process.pid)]), nil)
            } catch {
                return (Self.json(["ok": false, "error": error.localizedDescription]), nil)
            }
        case "exec_write":
            do { try process(payload).write(raw ?? Data()); return (Self.json(["ok": true]), nil) }
            catch { return (Self.json(["ok": false, "error": error.localizedDescription]), nil) }
        case "exec_close_stdin":
            try? process(payload).closeStandardInput()
            return (Self.json(["ok": true]), nil)
        case "exec_kill":
            do {
                let signal = try LuaScriptProcess.signal(payload["signal"])
                try process(payload).kill(signal)
                return (Self.json(["ok": true]), nil)
            } catch { return (Self.json(["ok": false, "error": error.localizedDescription]), nil) }
        case "exec_running":
            return (Self.json(["running": (try? process(payload).running) ?? false]), nil)
        case "result":
            var data = raw ?? Data(); data.append(10)
            standardOutput(data)
            return (Self.json(["ok": true]), nil)
        case "log":
            let level = payload["level"] as? String ?? "info", message = payload["message"] as? String ?? ""
            standardError(level == "info" ? message : level + ": " + message)
            return (Self.json(["ok": true]), nil)
        case "error":
            standardError("Error: " + (payload["message"] as? String ?? "unknown error"))
            return (Self.json(["ok": true]), nil)
        case "notice":
            standardError(payload["message"] as? String ?? "")
            return (Self.json(["ok": true]), nil)
        default:
            throw LocalControlFailure("unknown host operation " + op)
        }
    }
}

private let luaScriptHost: FugueLuaHostFn = { context, op, json, jsonLength, data, dataLength, outJSON, outJSONLength, outData, outDataLength in
    guard let context, let op, let json, let outJSON, let outJSONLength, let outData, let outDataLength else { return 1 }
    let runtime = Unmanaged<LuaScriptRuntime>.fromOpaque(context).takeUnretainedValue()
    do {
        let (resultJSON, resultData) = try runtime.host(String(cString: op), Data(bytes: json, count: jsonLength),
                                                        data.map { Data(bytes: $0, count: dataLength) })
        guard LuaHostBuffer.copy(resultJSON, to: outJSON, length: outJSONLength) else { return 1 }
        if let resultData {
            guard LuaHostBuffer.copy(resultData, to: outData, length: outDataLength) else {
                free(outJSON.pointee); outJSON.pointee = nil; outJSONLength.pointee = 0
                return 1
            }
        }
        return 0
    } catch {
        _ = LuaHostBuffer.copy(Data(error.localizedDescription.utf8), to: outJSON, length: outJSONLength)
        return 1
    }
}

/// A command started by `fugue.exec` or `fugue.exec.start`. One thread reads its
/// output, applies the timeout and reports its exit.
final class LuaScriptProcess {
    /// Per-stream capture cap (4 MiB) so a runaway subprocess cannot OOM Fugue.
    static var maxCaptureBytes = 4 * 1024 * 1024

    let id: Int
    private(set) var pid: pid_t = 0
    let detached: Bool
    private var stdinFD: Int32 = -1
    private var outFD: Int32 = -1, errFD: Int32 = -1
    private let streamOut: Bool, streamErr: Bool, discardOut: Bool, discardErr: Bool
    private let timeout: Double?
    private let captureLimit: Int
    private let deliver: (LuaScriptRuntime.Item) -> Void
    private let lock = NSLock()
    private var finished = false
    private var stdinData: Data?

    static let signals: [String: Int32] = ["SIGHUP": SIGHUP, "SIGINT": SIGINT, "SIGQUIT": SIGQUIT, "SIGKILL": SIGKILL, "SIGTERM": SIGTERM,
                                           "SIGUSR1": SIGUSR1, "SIGUSR2": SIGUSR2, "SIGSTOP": SIGSTOP, "SIGCONT": SIGCONT, "SIGPIPE": SIGPIPE,
                                           "SIGALRM": SIGALRM, "SIGABRT": SIGABRT, "SIGSEGV": SIGSEGV, "SIGTSTP": SIGTSTP, "SIGWINCH": SIGWINCH]
    static func signal(_ value: Any?) throws -> Int32 {
        if value == nil || value is NSNull { return SIGTERM }
        if let number = value as? NSNumber, number.int32Value > 0, number.int32Value < 32 { return number.int32Value }
        if let name = (value as? String)?.uppercased() {
            if let signal = signals[name] ?? signals["SIG" + name] { return signal }
        }
        throw LocalControlFailure("unknown signal \(String(describing: value))")
    }
    static func name(of signal: Int32) -> String? { signals.first { $0.value == signal }?.key }

    init(id: Int, payload: [String: Any], stdin: Data?, maxCaptureBytes: Int = LuaScriptProcess.maxCaptureBytes, deliver: @escaping (LuaScriptRuntime.Item) -> Void) throws {
        self.id = id; self.deliver = deliver; self.captureLimit = max(0, maxCaptureBytes)
        detached = payload["detach"] as? Bool ?? false
        let out = payload["stdout"] as? String ?? "capture", err = payload["stderr"] as? String ?? "capture"
        streamOut = out == "stream"; streamErr = err == "stream"; discardOut = out == "discard"; discardErr = err == "discard"
        timeout = (payload["timeout"] as? NSNumber)?.doubleValue
        guard let argv = payload["argv"] as? [String], let program = argv.first, !program.isEmpty else {
            throw LocalControlFailure("expected a program and its arguments")
        }
        var environment = (payload["clear_env"] as? Bool) == true ? [:] : ProcessInfo.processInfo.environment
        for key in payload["unset"] as? [String] ?? [] { environment.removeValue(forKey: key) }
        for (key, value) in payload["env"] as? [String: String] ?? [:] { environment[key] = value }
        let cwd = payload["cwd"] as? String
        if let cwd {
            var directory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: cwd, isDirectory: &directory), directory.boolValue else {
                throw LocalControlFailure("no such directory: " + cwd)
            }
        }
        let executable: String
        if program.contains("/") {
            let resolved: String
            if program.hasPrefix("/") {
                resolved = program
            } else if let cwd {
                resolved = cwd + "/" + program
            } else {
                resolved = program
            }
            guard FileManager.default.isExecutableFile(atPath: resolved) else { throw LocalControlFailure("program not found: " + program) }
            executable = program
        } else {
            let search = (environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin").split(separator: ":").map(String.init)
            guard let found = search.map({ ($0.isEmpty ? "." : $0) + "/" + program }).first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
                throw LocalControlFailure("program not found: " + program)
            }
            executable = found
        }
        var actions: posix_spawn_file_actions_t? = nil
        posix_spawn_file_actions_init(&actions); defer { posix_spawn_file_actions_destroy(&actions) }
        var attributes: posix_spawnattr_t? = nil
        posix_spawnattr_init(&attributes); defer { posix_spawnattr_destroy(&attributes) }
        var pipes: [Int32] = []
        defer { pipes.forEach { Darwin.close($0) } }
        func pipePair() throws -> (Int32, Int32) {
            var fds: [Int32] = [0, 0]
            guard pipe(&fds) == 0 else { throw LocalControlFailure("cannot create a pipe") }
            pipes.append(fds[0]); pipes.append(fds[1])
            return (fds[0], fds[1])
        }
        let stdinMode = payload["stdin"] as? String ?? "null"
        if stdinMode == "null" {
            posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        } else {
            let (read, write) = try pipePair()
            posix_spawn_file_actions_adddup2(&actions, read, 0)
            stdinFD = dup(write)
            if stdinMode == "data" { stdinData = stdin ?? Data() }
        }
        if discardOut { posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0) }
        else { let (read, write) = try pipePair(); posix_spawn_file_actions_adddup2(&actions, write, 1); outFD = dup(read) }
        if discardErr { posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0) }
        else { let (read, write) = try pipePair(); posix_spawn_file_actions_adddup2(&actions, write, 2); errFD = dup(read) }
        for fd in [stdinFD, outFD, errFD] where fd >= 0 { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
        if let cwd { posix_spawn_file_actions_addchdir_np(&actions, cwd) }
        var defaults = sigset_t(), empty = sigset_t()
        sigemptyset(&defaults); sigemptyset(&empty)
        for signal in [SIGPIPE, SIGINT, SIGTERM, SIGHUP, SIGQUIT, SIGCHLD, SIGTSTP, SIGTTIN, SIGTTOU] { sigaddset(&defaults, signal) }
        posix_spawnattr_setsigdefault(&attributes, &defaults)
        posix_spawnattr_setsigmask(&attributes, &empty)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT))
        let arguments = argv.map { strdup($0) } + [nil], environmentStrings = environment.map { strdup($0.key + "=" + $0.value) } + [nil]
        defer { arguments.forEach { free($0) }; environmentStrings.forEach { free($0) } }
        var child: pid_t = 0
        let status = posix_spawn(&child, executable, &actions, &attributes, arguments, environmentStrings)
        guard status == 0 else {
            for fd in [stdinFD, outFD, errFD] where fd >= 0 { Darwin.close(fd) }
            throw LocalControlFailure("cannot run " + program + ": " + String(cString: strerror(status)))
        }
        pid = child
    }

    func begin() {
        if let data = stdinData {
            stdinData = nil
            DispatchQueue.global().async { [self] in try? write(data); closeStandardInput() }
        }
        let thread = Thread { [self] in readUntilExit() }
        thread.name = "fugue.script.exec"
        thread.start()
    }

    var running: Bool { lock.lock(); defer { lock.unlock() }; return !finished }

    func write(_ data: Data) throws {
        lock.lock(); let fd = stdinFD; lock.unlock()
        guard fd >= 0 else { throw LocalControlFailure("standard input is closed") }
        try data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.write(fd, base.advanced(by: offset), buffer.count - offset)
                if count > 0 { offset += count } else if errno != EINTR { throw LocalControlFailure("cannot write to the command: " + String(cString: strerror(errno))) }
            }
        }
    }

    func closeStandardInput() {
        lock.lock(); let fd = stdinFD; stdinFD = -1; lock.unlock()
        if fd >= 0 { Darwin.close(fd) }
    }

    func kill(_ signal: Int32) {
        lock.lock(); let alive = !finished; lock.unlock()
        if alive, pid > 0 { Darwin.kill(pid, signal) }
    }

    private func readUntilExit() {
        var out = Data(), err = Data()
        var outTruncated = false, errTruncated = false
        var status: Int32 = 0, exited = false, exitTime: TimeInterval = 0
        var timedOut = false
        var terminateAt = timeout.map { ProcessInfo.processInfo.systemUptime + $0 }
        var killAt: TimeInterval?
        var buffer = [UInt8](repeating: 0, count: 65536)
        func drain(_ fd: inout Int32, stream: String, into storage: inout Data, truncated: inout Bool, streaming: Bool) {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count > 0 {
                if streaming {
                    deliver(.output(id, stream, Data(buffer.prefix(count))))
                } else {
                    let remaining = captureLimit - storage.count
                    if remaining > 0 {
                        let toCopy = min(count, remaining)
                        storage.append(contentsOf: buffer.prefix(toCopy))
                        if count > toCopy { truncated = true }
                    } else {
                        truncated = true
                    }
                }
            } else if count == 0 || (errno != EINTR && errno != EAGAIN) {
                Darwin.close(fd); fd = -1
            }
        }
        while outFD >= 0 || errFD >= 0 || !exited {
            var descriptors: [pollfd] = []
            if outFD >= 0 { descriptors.append(pollfd(fd: outFD, events: Int16(POLLIN), revents: 0)) }
            if errFD >= 0 { descriptors.append(pollfd(fd: errFD, events: Int16(POLLIN), revents: 0)) }
            let ready = poll(&descriptors, nfds_t(descriptors.count), 100)
            if ready > 0 {
                for descriptor in descriptors where descriptor.revents != 0 {
                    if descriptor.fd == outFD { drain(&outFD, stream: "stdout", into: &out, truncated: &outTruncated, streaming: streamOut) }
                    else if descriptor.fd == errFD { drain(&errFD, stream: "stderr", into: &err, truncated: &errTruncated, streaming: streamErr) }
                }
            }
            let now = ProcessInfo.processInfo.systemUptime
            if !exited, waitpid(pid, &status, WNOHANG) == pid { exited = true; exitTime = now }
            // A background child that keeps the pipes open must not hold the result.
            if exited, outFD >= 0 || errFD >= 0, now - exitTime > 0.5 {
                if outFD >= 0 { Darwin.close(outFD); outFD = -1 }
                if errFD >= 0 { Darwin.close(errFD); errFD = -1 }
            }
            if !exited, let deadline = terminateAt, now >= deadline {
                Darwin.kill(pid, SIGTERM); timedOut = true; terminateAt = nil; killAt = now + 2
            }
            if !exited, let deadline = killAt, now >= deadline { Darwin.kill(pid, SIGKILL); killAt = nil }
        }
        closeStandardInput()
        lock.lock(); finished = true; lock.unlock()
        var result: [String: Any] = ["timed_out": timedOut]
        if outTruncated { result["stdout_truncated"] = true }
        if errTruncated { result["stderr_truncated"] = true }
        if (status & 0x7f) == 0 {
            let code = Int((status >> 8) & 0xff)
            result["code"] = code
            result["ok"] = code == 0 && !timedOut
        } else {
            result["code"] = -1
            result["signal"] = Self.name(of: status & 0x7f) ?? "SIG\(status & 0x7f)"
            result["ok"] = false
        }
        deliver(.exit(id, result, out + err, out.count, discardOut, discardErr))
    }
}
