import Foundation
import FugueConfigurationValue
import FugueControlProtocol
import FugueFoundation

/// The commands the `fugue` command line hands to the app's own binary, as `Fugue --control …`,
/// because the app holds what they need: Lua (`do SCRIPT`, `config check`) and the installers of the
/// agents' skill and hooks (`skill` and `hooks` with `setup`, `status` or `remove`).
///
/// `gui_delegation_if_needed` in `server/crates/fugue-cli/src/parser.rs` decides which those are; that
/// program answers every other command, and all help, itself.
enum AppCommandLine {
    /// Runs a handed-over command before `NSApplication` starts; nil when these arguments are not one.
    static func run(_ arguments: [String]) -> Int32? {
        guard arguments.dropFirst().first == "--control" else { return nil }
        let bundle = Bundle.main.bundleURL.pathExtension == "app" ? Bundle.main.bundleURL : nil
        return run(
            handedOver: Array(arguments.dropFirst(2)),
            environment: ProcessInfo.processInfo.environment,
            pinnedStateDirectory: FugueStateDirectory.pinnedRawPath(infoDictionary: Bundle.main.infoDictionary),
            ownCLI: bundle?.appendingPathComponent("Contents/Resources/bin/fugue").path
        )
    }

    /// `pinnedStateDirectory` and `ownCLI`: a build that pins its state directory (`build.sh --dev`) never
    /// talks to another Fugue. Outside its own app's terminals it uses the pinned directory.
    static func run(
        handedOver raw: [String],
        environment: [String: String],
        pinnedStateDirectory: String?,
        ownCLI: String?,
        installIntegrations: ([String], URL?) -> Int32? = { AgentIntegrationCommand.run($0, stateDir: $1) }
    ) -> Int32 {
        let environment = FugueStateDirectory.environment(environment, pinnedTo: pinnedStateDirectory, ownCLI: ownCLI)
        var json = false
        do {
            let (flag, arguments) = try FugueStateDirectory.extractFlag(from: raw)
            var stateDirectory: URL?
            if let named = flag ?? environment[ControlProtocolConstants.stateDirEnvKey], !named.isEmpty {
                stateDirectory = try FugueStateDirectory.resolve(rawPath: named, create: true)
            }
            let command = arguments.first ?? ""
            let sub = arguments.dropFirst().first
            if command == "skill" || command == "hooks", let status = installIntegrations(arguments, stateDirectory) {
                return status
            }
            if command == "do" {
                let script = try script(arguments, stateDirectory: flag == nil ? nil : stateDirectory, environment: environment)
                json = script.options.indent
                return try run(script, environment: environment)
            }
            if command == "config", sub == "check" {
                let options = try options(arguments)
                guard options.words.count <= 2 else {
                    throw LocalControlFailure("Use fugue config check [PATH]", code: .badRequest)
                }
                return checkConfiguration(options.words.dropFirst().first, json: options.json, environment: environment)
            }
            throw LocalControlFailure("The app does not run \"\(arguments.joined(separator: " "))\"; use the fugue command", code: .badRequest)
        } catch {
            if json, let line = errorJSON(error) {
                FileHandle.standardOutput.write(line)
            } else {
                fputs("fugue: " + error.localizedDescription + "\n", stderr)
            }
            return 1
        }
    }

    // MARK: - Lua scripts

    /// `fugue do (SCRIPT.lua | -e CODE | -) [KEY=VALUE…]`.
    struct Script {
        enum Source: Equatable {
            case file(String)
            case inline(String)
            case stdin
        }
        var source: Source
        /// The control socket named with `--socket` or `--state-dir`; nil finds the running Fugue.
        var socket: String?
        var session: String?
        /// The terminal the script acts on: `-b`, else the one it was started in.
        var block: String?
        var options = LuaScriptRuntime.Options()
    }

    static func script(_ arguments: [String], stateDirectory: URL? = nil, environment: [String: String]) throws -> Script {
        let options = try options(arguments)
        var pairs = options.words
        var script: Script
        if let code = options.code {
            script = Script(source: .inline(code))
        } else {
            guard !pairs.isEmpty else {
                throw LocalControlFailure("Use fugue do (ACTION | SCRIPT | -e CODE | -) [KEY=VALUE...]", code: .badRequest)
            }
            let named = pairs.removeFirst()
            script = Script(source: named == "-" ? .stdin : .file(named))
        }
        script.options.args = options.args
        for pair in pairs {
            guard let equals = pair.firstIndex(of: "="), equals > pair.startIndex else {
                throw LocalControlFailure("Script arguments must be KEY=VALUE or --args JSON", code: .badRequest)
            }
            script.options.args[String(pair[..<equals])] = value(String(pair[pair.index(after: equals)...]))
        }
        script.options.all = options.all
        script.options.duration = options.duration
        script.options.failFast = options.failFast
        script.options.indent = options.json
        script.socket = try options.socket.map(LocalControlSocket.filePath)
            ?? stateDirectory?.appendingPathComponent("control.sock").path

        let inheritsTerminal = script.socket == nil || script.socket == environment[ControlProtocolConstants.socketEnvKey]
        let terminal = inheritsTerminal ? environment[ControlProtocolConstants.paneEnvKey] : nil
        script.session = options.session.map { prefixed($0, "session") }
        script.block = (options.block ?? (script.session == nil ? terminal : nil)).map { prefixed($0, "block") }
        return script
    }

    private static func run(_ script: Script, environment: [String: String]) throws -> Int32 {
        let code: String
        let name: String
        let directory: String
        switch script.source {
        case .inline(let text):
            code = text
            name = "=(command line)"
            directory = FileManager.default.currentDirectoryPath
        case .stdin:
            code = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
            name = "=stdin"
            directory = FileManager.default.currentDirectoryPath
        case .file(let path):
            let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            guard let data = FileManager.default.contents(atPath: url.path) else {
                throw LocalControlFailure("Cannot read " + path)
            }
            code = String(decoding: data, as: UTF8.self)
            name = "@" + path
            directory = url.deletingLastPathComponent().path
        }

        var options = script.options
        var transport: LocalControlSocketTransport?
        if let path = try? (script.socket ?? LocalControlSocket.discover(environment: environment)) {
            transport = LocalControlSocketTransport(path: path)
        } else if script.socket != nil {
            throw LocalControlFailure("Fugue is not running at this socket")
        }
        if let transport {
            func call(_ method: String, _ args: [String: ConfigurationValue]) -> [String: Any]? {
                var request = LocalControlRequest(op: "call")
                request.method = method
                request.args = args
                return (try? transport.exchange(request))?["result"] as? [String: Any]
            }
            if let session = script.session {
                guard let view = call("session.view", ["session_id": .string(session)]) else {
                    throw LocalControlFailure("No session " + session)
                }
                options.sessionID = view["session_id"] as? String
                options.scopeLabel = view["label"] as? String
                options.scopeSession = options.sessionID
            }
            if let block = script.block {
                if let described = call("session.describe_block", ["block_id": .string(block)]) {
                    options.blockID = described["block_id"] as? String
                    if options.sessionID == nil {
                        options.sessionID = described["session_id"] as? String
                        options.scopeSession = options.sessionID
                        options.scopeLabel = options.sessionID.flatMap { call("session.view", ["session_id": .string($0)])?["label"] as? String }
                    }
                } else if script.session == nil,
                          environment[ControlProtocolConstants.paneEnvKey].map({ prefixed($0, "block") }) != block {
                    throw LocalControlFailure("No block " + block)
                }
            }
        }
        return LuaScriptRuntime(options: options, transport: transport).run(code: code, chunkName: name, directory: directory)
    }

    // MARK: - Configuration check

    private static func checkConfiguration(_ path: String?, json: Bool, environment: [String: String]) -> Int32 {
        let url = path.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            ?? ShortcutController.defaultConfigurationURL(environment: environment)
        let exists = FileManager.default.fileExists(atPath: url.path)
        var result: [String: Any] = ["path": url.path, "exists": exists]
        var failed = false
        if exists {
            do {
                let document = try LuaConfiguration.load(at: url).document
                result["bindings"] = document.bindings.count
                result["unbinds"] = document.removals.count
                result["modes"] = document.modes.count
                result["actions"] = document.actions.count
                result["diagnostics"] = document.diagnostics.map(\.jsonObject)
                failed = document.diagnostics.contains { $0.severity == "error" }
            } catch {
                result["diagnostics"] = [["severity": "error", "message": String(describing: error), "source": url.path]]
                failed = true
            }
        }
        if json {
            if let line = jsonLine(result) { FileHandle.standardOutput.write(line) }
            return failed ? 1 : 0
        }
        print(url.path + (exists ? "" : " (not found)"))
        if let bindings = result["bindings"], let unbinds = result["unbinds"],
           let modes = result["modes"], let actions = result["actions"] {
            print("\(bindings) bindings, \(unbinds) unbinds, \(modes) modes, \(actions) actions")
        }
        for diagnostic in result["diagnostics"] as? [[String: Any]] ?? [] {
            print(["severity", "source", "message"].map { diagnostic[$0] as? String ?? "" }.joined(separator: ": "))
        }
        return failed ? 1 : 0
    }

    // MARK: - Arguments

    private struct Options {
        var words: [String] = []
        var socket: String?
        var session: String?
        var block: String?
        var code: String?
        var args: [String: ConfigurationValue] = [:]
        var duration: Double?
        var all = false
        var failFast = false
        var json = false
    }

    private static func options(_ arguments: [String]) throws -> Options {
        var options = Options()
        var rest = arguments.dropFirst()
        while let token = rest.popFirst() {
            // `--args`, `--eval` and `--for` take their value behind `=` as well.
            let parts = token.hasPrefix("--") ? token.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init) : [token]
            func value() throws -> String {
                if parts.count == 2 { return parts[1] }
                guard let next = rest.popFirst() else {
                    throw LocalControlFailure("An option is missing its value", code: .badRequest)
                }
                return next
            }
            switch parts.count == 2 && !["--args", "--eval", "--for"].contains(parts[0]) ? token : parts[0] {
            case "--":
                options.words += rest
                rest = []
            case "--socket": options.socket = try value()
            case "-s", "--session": options.session = try value()
            case "-b", "--block": options.block = try value()
            case "-e", "--eval": options.code = try value()
            case "--args": options.args.merge(try jsonArguments(try value())) { $1 }
            case "--for": options.duration = try duration(try value())
            case "--all", "-A": options.all = true
            case "--fail-fast": options.failFast = true
            case "--json": options.json = true
            // Other commands' options, which a script has no use for.
            case "-w", "--window", "--before", "--after", "--index": _ = try value()
            case "-q", "--quiet", "--wrap": break
            default:
                guard !token.hasPrefix("-") || token == "-" else {
                    throw LocalControlFailure("Unknown option: " + token, code: .badRequest)
                }
                options.words.append(token)
            }
        }
        return options
    }

    /// `n=2` is a number, `on=true` a boolean, anything else a string.
    static func value(_ raw: String) -> ConfigurationValue {
        if raw == "true" { return .bool(true) }
        if raw == "false" { return .bool(false) }
        if let number = Double(raw), number.isFinite, raw.trimmingCharacters(in: .whitespaces) == raw, !raw.hasPrefix("+") {
            return .number(number)
        }
        return .string(raw)
    }

    /// `--args`: a JSON object, `@FILE` or `-` for stdin.
    private static func jsonArguments(_ raw: String) throws -> [String: ConfigurationValue] {
        let data: Data
        if raw == "-" {
            data = FileHandle.standardInput.readDataToEndOfFile()
        } else if raw.hasPrefix("@") {
            guard let contents = FileManager.default.contents(atPath: String(raw.dropFirst())) else {
                throw LocalControlFailure("Cannot read " + raw.dropFirst(), code: .badRequest)
            }
            data = contents
        } else {
            data = Data(raw.utf8)
        }
        guard let value = try? JSONDecoder().decode([String: ConfigurationValue].self, from: data) else {
            throw LocalControlFailure("Arguments must be a JSON object", code: .badRequest)
        }
        return value
    }

    /// `10m`, `90s`, `1h30m`, `500ms` or a number of seconds.
    static func duration(_ raw: String) throws -> Double {
        if let seconds = Double(raw), seconds >= 0 { return seconds }
        let units: [String: Double] = ["ms": 0.001, "s": 1, "m": 60, "h": 3600]
        var total = 0.0
        var rest = Substring(raw)
        while !rest.isEmpty {
            let number = rest.prefix { $0.isNumber || $0 == "." }
            rest = rest.dropFirst(number.count)
            let unit = rest.prefix(rest.hasPrefix("ms") ? 2 : 1)
            rest = rest.dropFirst(unit.count)
            guard let amount = Double(number), let scale = units[String(unit)] else {
                throw LocalControlFailure("Invalid duration: " + raw, code: .badRequest)
            }
            total += amount * scale
        }
        guard total > 0 else { throw LocalControlFailure("Invalid duration: " + raw, code: .badRequest) }
        return total
    }

    /// A bare UUID gets its kind's prefix.
    private static func prefixed(_ raw: String, _ kind: String) -> String {
        raw.hasPrefix(kind + ":") || UUID(uuidString: raw) == nil ? raw : kind + ":" + raw
    }

    // MARK: - Output

    private static func jsonLine(_ value: Any) -> Data? {
        (try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys])).map { $0 + Data("\n".utf8) }
    }

    /// A failure as the reply a Fugue gives, with whatever details it carries.
    static func errorJSON(_ error: Error) -> Data? {
        let failure = error as? LocalControlFailure
        let envelope = ControlResponseEnvelope(
            ok: false, error: failure?.message ?? error.localizedDescription, fields: failure?.details ?? [:])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(envelope)).map { $0 + Data("\n".utf8) }
    }
}
