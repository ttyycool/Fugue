import Foundation

/// `fugue --host NAME COMMAND …` and `fugue remote add|ls|rm`: the same commands, run on
/// another machine's `fugue-server` (a devbox) over its WebSocket.
///
/// Hosts live in this Mac's `fugue-server` (`remote_hosts.v1`, `LocalServerRegistry`): the list
/// Fugue's Settings › Remote Hosts and Fugue Agents show, which `fugue remote add` adds to. Without
/// that server, `~/.config/fugue/remotes.json` (mode 0600: it holds tokens); the server mirrors
/// its HTTP(S) hosts there for older CLIs. The server runs each command with
/// its `control` method, the same op requests the CLI writes to the local control socket, so
/// output and options match the local commands.
public enum RemoteHostCommand {
    public static let help = """
    Usage: fugue --host NAME COMMAND [OPTIONS]
           fugue remote add NAME URL [--token TOKEN]
           fugue remote ls [--json]
           fugue remote rm NAME

    --host NAME runs a command on another machine's fugue-server, such as a devbox: ls, whoami,
    capture, send, send-key, new, run, split, kill, rename, focus, window/block commands and
    `api call`. Targets never default to the terminal the command runs in; pass -b BLOCK (ids
    come from `fugue --host NAME ls`). Streaming commands (events, wait), Lua and app settings
    stay local.

    remote add   Save a host. URL is the server's address (http(s)://, ws(s)://, a relay
                 /t/<id> address, or one with ?token=…); TOKEN is its access token.
    remote ls    List saved hosts (tokens are not printed).
    remote rm    Forget a host.

    The hosts are the ones this Mac's fugue-server keeps: Fugue's Settings › Remote Hosts
    and Fugue Agents show the same list.
    """

    // MARK: Saved hosts

    public struct Host: Codable, Equatable, Sendable {
        public var name: String
        public var url: String
        public var token: String
        /// `deck` for hosts Fugue Agents saved; Deck updates only those.
        public var source: String?

        public init(name: String, url: String, token: String, source: String? = nil) {
            self.name = name
            self.url = url
            self.token = token
            self.source = source
        }
    }

    struct File: Codable {
        var hosts: [Host]
    }

    public static func configPath(environment: [String: String]) -> String {
        if let explicit = environment["FUGUE_REMOTES_FILE"], !explicit.isEmpty { return explicit }
        let base = environment["XDG_CONFIG_HOME"].flatMap { $0.isEmpty ? nil : $0 }
            ?? (NSHomeDirectory() + "/.config")
        return base + "/fugue/remotes.json"
    }

    /// A host name: 1–32 of `a-z 0-9 - _ .`.
    public static func isValidName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 32 && name.unicodeScalars.allSatisfy {
            ("a"..."z").contains($0) || ("0"..."9").contains($0) || "-_.".unicodeScalars.contains($0)
        }
    }

    public static func loadHosts(environment: [String: String]) throws -> [Host] {
        let path = configPath(environment: environment)
        guard let data = FileManager.default.contents(atPath: path) else { return [] }
        do {
            return try JSONDecoder().decode(File.self, from: data).hosts
        } catch {
            throw LocalControlFailure("Cannot read \(path): \(error.localizedDescription)", code: .badRequest)
        }
    }

    public static func saveHosts(_ hosts: [Host], environment: [String: String]) throws {
        let path = configPath(environment: environment)
        let dir = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(File(hosts: hosts.sorted { $0.name < $1.name }))
        let temp = path + ".tmp-\(getpid())"
        guard FileManager.default.createFile(atPath: temp, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw LocalControlFailure("Cannot write \(path)", code: .permissionDenied)
        }
        guard rename(temp, path) == 0 else {
            unlink(temp)
            throw LocalControlFailure("Cannot write \(path)", code: .permissionDenied)
        }
    }

    /// `--host NAME`: this Mac's server's saved hosts first (Fugue's Settings › Remote Hosts,
    /// Fugue Agents), then `remotes.json` (hosts an older CLI saved, or no server running).
    public static func host(named name: String, environment: [String: String]) throws -> Host {
        var known: [String] = []
        if let answer = try LocalServerRegistry.resolve(name, environment: environment) {
            if let saved = answer {
                guard ["http", "https"].contains(saved.kind) else {
                    throw LocalControlFailure(
                        "'\(name)' is \(saved.kind == "ssh" ? "an ssh://" : "a socket") host; --host reaches HTTP(S) and relay hosts (connect it in Fugue)",
                        code: .badRequest
                    )
                }
                return Host(name: saved.cliName, url: saved.address, token: saved.token, source: "server")
            }
            known += (try? LocalServerRegistry.list(environment: environment))??.map(\.cliName) ?? []
        }
        let hosts = try loadHosts(environment: environment)
        if let found = hosts.first(where: { $0.name == name }) { return found }
        known += hosts.map(\.name)
        let names = Array(Set(known)).sorted().joined(separator: ", ")
        throw LocalControlFailure(
            "No saved host named '\(name)'" + (names.isEmpty ? "; add one with `fugue remote add NAME URL --token TOKEN`" : " (saved: \(names))"),
            code: .notFound
        )
    }

    // MARK: `fugue remote …`

    public static func runRemote(_ args: [String], environment: [String: String]) -> Int32 {
        do {
            guard let sub = args.first, !["--help", "-h", "help"].contains(sub) else {
                print(help)
                return 0
            }
            var rest = Array(args.dropFirst())
            let json = rest.contains("--json")
            rest.removeAll { $0 == "--json" }
            switch sub {
            case "add":
                var token: String?
                if let i = rest.firstIndex(of: "--token") {
                    guard i + 1 < rest.count else { throw LocalControlFailure("--token needs a value", code: .badRequest) }
                    token = rest[i + 1]
                    rest.removeSubrange(i...(i + 1))
                }
                guard rest.count == 2 else { throw LocalControlFailure("Use: fugue remote add NAME URL [--token TOKEN]", code: .badRequest) }
                let name = rest[0]
                guard isValidName(name) else {
                    throw LocalControlFailure("A host name is 1-32 characters of a-z, 0-9, '-', '_' or '.'", code: .badRequest)
                }
                let (url, urlToken) = try splitToken(from: rest[1])
                // This Mac's server keeps the list (Fugue and Deck show it); it mirrors HTTP(S)
                // hosts into remotes.json for older CLIs.
                if let saved = try LocalServerRegistry.add(name: name, address: url, token: token ?? urlToken, environment: environment) {
                    if json { ControlCLIFormatter.writeJSON(["ok": true, "name": saved.cliName, "url": saved.address, "id": saved.id], pretty: true) }
                    else { print("Saved \(saved.cliName) (\(saved.address))") }
                    return 0
                }
                var hosts = try loadHosts(environment: environment)
                hosts.removeAll { $0.name == name }
                hosts.append(Host(name: name, url: url, token: token ?? urlToken ?? ""))
                try saveHosts(hosts, environment: environment)
                if json { ControlCLIFormatter.writeJSON(["ok": true, "name": name, "url": url], pretty: true) }
                else { print("Saved \(name) (\(url))") }
            case "ls", "list":
                guard rest.isEmpty else { throw LocalControlFailure("Unexpected argument: \(rest[0])", code: .badRequest) }
                if let saved = try LocalServerRegistry.list(environment: environment) {
                    if json {
                        let rows: [[String: Any]] = saved.map {
                            ["name": $0.cliName, "label": $0.name, "url": $0.address, "kind": $0.kind,
                             "has_token": $0.hasToken, "source": "server", "id": $0.id]
                        }
                        ControlCLIFormatter.writeJSON(["ok": true, "hosts": rows], pretty: true)
                    } else {
                        for host in saved {
                            let notes = [host.hasToken || host.kind != "http" && host.kind != "https" ? nil : "no token",
                                         host.name != host.cliName ? host.name : nil].compactMap { $0 }
                            print([host.cliName, host.address, notes.isEmpty ? nil : "(" + notes.joined(separator: ", ") + ")"]
                                .compactMap { $0 }.joined(separator: "  "))
                        }
                    }
                    return 0
                }
                let hosts = try loadHosts(environment: environment)
                if json {
                    let rows: [[String: Any]] = hosts.map {
                        ["name": $0.name, "url": $0.url, "has_token": !$0.token.isEmpty, "source": $0.source ?? "cli"]
                    }
                    ControlCLIFormatter.writeJSON(["ok": true, "hosts": rows], pretty: true)
                } else {
                    for host in hosts {
                        let notes = [host.token.isEmpty ? "no token" : nil, host.source == "deck" ? "from Fugue Agents" : nil].compactMap { $0 }
                        print([host.name, host.url, notes.isEmpty ? nil : "(" + notes.joined(separator: ", ") + ")"]
                            .compactMap { $0 }.joined(separator: "  "))
                    }
                }
            case "rm", "remove":
                guard rest.count == 1 else { throw LocalControlFailure("Use: fugue remote rm NAME", code: .badRequest) }
                if let answer = try LocalServerRegistry.resolve(rest[0], environment: environment), let saved = answer,
                   try LocalServerRegistry.remove(id: saved.id, environment: environment) == true {
                    if json { ControlCLIFormatter.writeJSON(["ok": true], pretty: true) }
                    return 0
                }
                var hosts = try loadHosts(environment: environment)
                guard hosts.contains(where: { $0.name == rest[0] }) else {
                    throw LocalControlFailure("No saved host named '\(rest[0])'", code: .notFound)
                }
                hosts.removeAll { $0.name == rest[0] }
                try saveHosts(hosts, environment: environment)
                if json { ControlCLIFormatter.writeJSON(["ok": true], pretty: true) }
            default:
                throw LocalControlFailure("Unknown remote command: \(sub)\n\n" + help, code: .badRequest)
            }
            return 0
        } catch {
            fputs("fugue: " + error.localizedDescription + "\n", stderr)
            return 1
        }
    }

    /// Takes `?token=` out of a pasted address.
    static func splitToken(from raw: String) throws -> (url: String, token: String?) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var comps = URLComponents(string: trimmed.contains("://") ? trimmed : "http://" + trimmed),
              let scheme = comps.scheme?.lowercased(), ["http", "https", "ws", "wss"].contains(scheme),
              comps.host?.isEmpty == false else {
            throw LocalControlFailure("Not a server address: \(raw)", code: .badRequest)
        }
        let token = comps.queryItems?.first { $0.name == "token" }?.value
        comps.queryItems = comps.queryItems?.filter { $0.name != "token" }
        if comps.queryItems?.isEmpty == true { comps.queryItems = nil }
        return (comps.string ?? trimmed, token)
    }

    // MARK: `--host NAME`

    /// Removes `--host NAME` / `--host=NAME` (before any `--`) and returns the name.
    public static func extractHostFlag(_ args: [String]) throws -> (host: String?, rest: [String]) {
        var host: String?
        var rest: [String] = []
        var index = 0
        while index < args.count {
            let arg = args[index]
            if arg == "--" {
                rest.append(contentsOf: args[index...])
                break
            }
            if arg == "--host" {
                guard index + 1 < args.count, !args[index + 1].isEmpty else {
                    throw LocalControlFailure("--host needs a host name", code: .badRequest)
                }
                host = args[index + 1]
                index += 2
                continue
            }
            if arg.hasPrefix("--host=") {
                host = String(arg.dropFirst("--host=".count))
                guard host?.isEmpty == false else { throw LocalControlFailure("--host needs a host name", code: .badRequest) }
                index += 1
                continue
            }
            rest.append(arg)
            index += 1
        }
        return (host, rest)
    }

    /// The op requests a parsed command sends, or a failure for commands that only run locally.
    static func requests(for invocation: ControlCLIInvocation) throws -> [LocalControlRequest] {
        let requests: [LocalControlRequest]
        switch invocation.automation {
        case nil:
            requests = [invocation.request]
        case .requests(let list):
            // `kill SESSION…` closes whole sessions through the API, then any listed terminals.
            requests = invocation.sessions.map { session in
                var request = LocalControlRequest(op: "call")
                request.method = "session.destroy"
                request.args = ["session_id": .string(session)]
                return request
            } + list
        case .api(let method, let args, _):
            var request = LocalControlRequest(op: "call")
            request.method = method
            request.args = args
            requests = [request]
        default:
            throw LocalControlFailure("This command only runs on this Mac, not with --host", code: .badRequest)
        }
        if let local = requests.first(where: { ["events", "web", "feishu", "actions", "do"].contains($0.op) }) {
            throw LocalControlFailure("'\(local.op)' only runs on this Mac, not with --host", code: .badRequest)
        }
        // Typing goes to a terminal named on purpose, never to whichever one the host focused.
        if let typing = requests.first(where: { ["send", "send-key"].contains($0.op) && $0.block == nil }) {
            throw LocalControlFailure("With --host, \(typing.op) needs -b BLOCK (ids: `fugue --host NAME block ls`)", code: .badRequest)
        }
        return requests
    }

    /// Runs one command on the host `name`; `args` no longer hold `--host`.
    public static func run(host name: String, args: [String], environment: [String: String]) -> Int32 {
        if args.isEmpty || args.contains("--help") || args == ["help"] {
            print(help)
            return 0
        }
        var json = args.contains("--json")
        do {
            let host = try host(named: name, environment: environment)
            // A remote command never targets the terminal it runs in.
            var remoteEnvironment = environment
            remoteEnvironment.removeValue(forKey: ControlProtocolConstants.paneEnvKey)
            remoteEnvironment.removeValue(forKey: ControlProtocolConstants.socketEnvKey)
            let invocation = try ControlCLIParser.parse(args, environment: remoteEnvironment)
            json = invocation.json
            let requests = try requests(for: invocation)
            let client = try RemoteControlClient(host: host)
            defer { client.close() }
            for request in requests {
                var value = try client.control(request)
                if invocation.enter && invocation.automation == nil {
                    try ControlCLIRunner.pressEnterAfter(request) { enterRequest in
                        _ = try client.control(enterRequest)
                    }
                }
                if invocation.automation != nil {
                    if case .api(_, _, let output) = invocation.automation, output != .quiet || invocation.json {
                        ControlCLIFormatter.writeJSON(value["result"] ?? NSNull(), pretty: true)
                    }
                    continue
                }
                value["ok"] = true
                value["protocol"] = ControlProtocolConstants.protocolVersion
                try ControlCLIRunner.emit(value, for: invocation)
            }
            return 0
        } catch {
            if json, let bytes = ControlCLIRunner.formatErrorJSON(for: error) {
                FileHandle.standardOutput.write(bytes)
                FileHandle.standardOutput.write(Data("\n".utf8))
            } else {
                fputs("fugue: " + error.localizedDescription + "\n", stderr)
            }
            return 1
        }
    }
}

/// A short-lived WebSocket connection to a `fugue-server`, speaking its 12-byte framed RPC.
final class RemoteControlClient: @unchecked Sendable {
    let host: RemoteHostCommand.Host
    private let session: URLSession
    private let task: URLSessionWebSocketTask
    private var nextID = 0
    static let timeout: TimeInterval = 30

    init(host: RemoteHostCommand.Host) throws {
        self.host = host
        let url = try Self.webSocketURL(host.url, token: host.token)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = Self.timeout
        config.connectionProxyDictionary = [:] // devboxes are reached directly, like Fugue Agents does
        session = URLSession(configuration: config)
        var request = URLRequest(url: url)
        if !host.token.isEmpty {
            request.setValue("Bearer \(host.token)", forHTTPHeaderField: "Authorization")
        }
        task = session.webSocketTask(with: request)
        task.maximumMessageSize = 16 << 20
        task.resume()
    }

    func close() {
        task.cancel(with: .normalClosure, reason: nil)
        session.invalidateAndCancel()
    }

    /// `ws(s)://…/v1/ws?token=…` from a saved address (http, https, ws, wss; relay `/t/<id>` kept).
    static func webSocketURL(_ raw: String, token: String) throws -> URL {
        let (base, urlToken) = try RemoteHostCommand.splitToken(from: raw)
        guard var comps = URLComponents(string: base) else {
            throw LocalControlFailure("Not a server address: \(raw)", code: .badRequest)
        }
        switch comps.scheme?.lowercased() {
        case "https", "wss": comps.scheme = "wss"
        default: comps.scheme = "ws"
        }
        var path = comps.path
        while path.hasSuffix("/") { path.removeLast() }
        for suffix in ["/v1/ws", "/mobile"] where path.hasSuffix(suffix) { path.removeLast(suffix.count) }
        comps.path = path + "/v1/ws"
        let effective = token.isEmpty ? (urlToken ?? "") : token
        if !effective.isEmpty { comps.queryItems = [URLQueryItem(name: "token", value: effective)] }
        guard let url = comps.url else { throw LocalControlFailure("Not a server address: \(raw)", code: .badRequest) }
        return url
    }

    static func encodeFrame(kind: UInt8, payload: Data) -> Data {
        var out = Data([1, kind, 0, 0, 0, 0, 0, 0])
        var length = UInt32(payload.count).littleEndian
        withUnsafeBytes(of: &length) { out.append(contentsOf: $0) }
        out.append(payload)
        return out
    }

    /// `(kind, payload)` of one frame, or nil when it is not a whole frame.
    static func decodeFrame(_ data: Data) -> (kind: UInt8, payload: Data)? {
        let bytes = [UInt8](data)
        guard bytes.count >= 12, bytes[0] == 1 else { return nil }
        let length = Int(bytes[8]) | Int(bytes[9]) << 8 | Int(bytes[10]) << 16 | Int(bytes[11]) << 24
        guard bytes.count == 12 + length else { return nil }
        return (bytes[1], Data(bytes[12...]))
    }

    /// Sends one RPC and waits for its answer; returns the result object.
    func rpc(_ method: String, _ params: [String: Any]) throws -> Any {
        nextID += 1
        let id = "cli\(nextID)"
        let body = try JSONSerialization.data(withJSONObject: ["id": id, "method": method, "params": params])
        try wait { done in
            self.task.send(.data(Self.encodeFrame(kind: 0x01, payload: body))) { done($0) }
        }
        let deadline = Date().addingTimeInterval(Self.timeout)
        while Date() < deadline {
            let received = MessageBox()
            try wait { done in
                self.task.receive { result in
                    switch result {
                    case .success(let message): received.message = message; done(nil)
                    case .failure(let error): done(error)
                    }
                }
            }
            guard case .data(let data)? = received.message, let frame = Self.decodeFrame(data), frame.kind == 0x81,
                  let reply = try JSONSerialization.jsonObject(with: frame.payload) as? [String: Any],
                  reply["id"] as? String == id else { continue }
            if reply["ok"] as? Bool == true { return reply["result"] ?? NSNull() }
            throw LocalControlFailure(reply["error"] as? String ?? "The request failed on \(host.name)")
        }
        throw LocalControlFailure("\(host.name) did not answer in \(Int(Self.timeout))s", code: .timeout)
    }

    private func wait(_ start: (@escaping @Sendable (Error?) -> Void) -> Void) throws {
        let semaphore = DispatchSemaphore(value: 0)
        let box = ErrorBox()
        start { error in
            box.error = error
            semaphore.signal()
        }
        guard semaphore.wait(timeout: .now() + Self.timeout) == .success else {
            throw LocalControlFailure("\(host.name) did not answer in \(Int(Self.timeout))s", code: .timeout)
        }
        if let error = box.error {
            throw LocalControlFailure("Cannot reach \(host.name) (\(host.url)): \(error.localizedDescription)", code: .protocolError)
        }
    }

    private final class ErrorBox: @unchecked Sendable { var error: Error? }
    private final class MessageBox: @unchecked Sendable { var message: URLSessionWebSocketTask.Message? }

    /// Runs one op request on the host. Servers older than the `control` method still answer
    /// `ls`, `capture`, `send` and `send-key` through their terminal methods.
    func control(_ request: LocalControlRequest) throws -> [String: Any] {
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(request))
        do {
            return try rpc("control", ["request": encoded]) as? [String: Any] ?? [:]
        } catch let failure as LocalControlFailure where failure.message.hasPrefix("method_not_found") {
            return try legacy(request)
        }
    }

    private func legacy(_ request: LocalControlRequest) throws -> [String: Any] {
        func block() throws -> String {
            guard let block = request.block else {
                throw LocalControlFailure("\(host.name) runs an older fugue-server: pass -b BLOCK", code: .badRequest)
            }
            return block
        }
        switch request.op {
        case "list":
            return try rpc("session.list", [:]) as? [String: Any] ?? [:]
        case "capture":
            let result = try rpc("block.capture", ["block_id": try block(), "format": "text"]) as? [String: Any]
            return ["block_id": request.block ?? "", "text": result?["output"] as? String ?? ""]
        case "send":
            _ = try rpc("block.write", ["block_id": try block(), "data": request.text ?? ""])
            return ["block_id": request.block ?? ""]
        case "send-key":
            let keys: [String: String] = [
                "enter": "\r", "return": "\r", "tab": "\t", "escape": "\u{1b}", "esc": "\u{1b}",
                "backspace": "\u{7f}", "space": " ", "up": "\u{1b}[A", "down": "\u{1b}[B",
                "right": "\u{1b}[C", "left": "\u{1b}[D", "ctrl+c": "\u{03}", "ctrl+d": "\u{04}",
                "ctrl+z": "\u{1a}", "ctrl+l": "\u{0c}",
            ]
            let key = (request.text ?? "").lowercased()
            _ = try rpc("block.write", ["block_id": try block(), "data": keys[key] ?? key])
            return ["block_id": request.block ?? ""]
        default:
            throw LocalControlFailure("\(host.name) runs an older fugue-server without '\(request.op)'; update it", code: .notFound)
        }
    }
}
