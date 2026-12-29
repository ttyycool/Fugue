import Foundation
import FugueConfigurationValue
import FugueFoundation
import FugueControlProtocol

/// Wires GUI-only capabilities (Lua scripts, Lua config check, agent skill/hook installers,
/// and packaged resource guide lookup) into `FugueControlProtocol`'s shared `ControlCLIRunner`.
extension LocalControlCommand {
    static func isScriptPath(_ value: String) -> Bool {
        ControlCLIParser.isScriptPath(value)
    }

    static func duration(_ raw: String) throws -> Double {
        try ControlCLIParser.duration(raw)
    }

    static func scriptValue(_ raw: String) -> ConfigurationValue {
        ControlCLIParser.scriptValue(raw)
    }

    static func readArgs(_ raw: String) throws -> [String: ConfigurationValue] {
        try ControlCLIParser.readArgs(raw)
    }

    static func parseAutomation(
        _ arguments: [String],
        socket rawSocket: String?,
        stateDir: String?,
        environment: [String: String]
    ) throws -> Invocation? {
        try ControlCLIParser.parseAutomation(arguments, socket: rawSocket, stateDir: stateDir, environment: environment)
    }

    static func describe(_ event: [String: Any]) -> String {
        ControlCLIFormatter.formatEvent(event)
    }

    static func wait(target raw: String, session: String?, duration: Double?, json: Bool, path: String) throws -> Int32 {
        try ControlCLIRunner.wait(target: raw, session: session, duration: duration, json: json, path: path)
    }

    static func guiDelegates() -> ControlCLIDelegates {
        ControlCLIDelegates(
            localBundleInfo: {
                let info = DeveloperInstallation(endpoint: nil)
                return FugueAppBundleInfo(
                    bundleURL: Bundle.main.bundleURL.pathExtension == "app" ? Bundle.main.bundleURL : nil,
                    guiExecutableURL: Bundle.main.executableURL,
                    resourceBundleURL: FugueResources.bundle?.bundleURL,
                    version: info.version,
                    build: info.build,
                    pinnedStateDirectory: FugueStateDirectory.pinnedRawPath(infoDictionary: Bundle.main.infoDictionary)
                )
            },
            delegateToGUI: nil,
            runAgentIntegration: { args, stateDir in
                AgentIntegrationCommand.run(args, stateDir: stateDir)
            },
            loadGuide: { enabled in
                try AgentNamingGuidance.guide(enabled: enabled)
            },
            runScript: { spec, socket, environment in
                try runScript(spec, socket: socket, environment: environment)
            },
            runConfigCheck: { raw, json, environment in
                runConfigCheck(raw: raw, json: json, environment: environment)
            }
        )
    }

    private static func prefixed(_ raw: String, _ kind: String) -> String {
        raw.hasPrefix(kind + ":") || UUID(uuidString: raw) == nil ? raw : kind + ":" + raw
    }

    private static func runConfigCheck(raw: String?, json: Bool, environment: [String: String]) -> Int32 {
        let url = raw.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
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
            ControlCLIFormatter.writeJSON(result, pretty: true)
        } else {
            print(url.path + (exists ? "" : " (not found)"))
            if exists,
               let bindings = result["bindings"],
               let unbinds = result["unbinds"],
               let modes = result["modes"],
               let actions = result["actions"] {
                print("\(bindings) bindings, \(unbinds) unbinds, \(modes) modes, \(actions) actions")
            }
            for line in ControlCLIFormatter.formatDiagnostics(result["diagnostics"] as? [[String: Any]] ?? []) {
                print(line)
            }
        }
        return failed ? 1 : 0
    }

    private static func runScript(_ spec: ScriptSpec, socket: String?, environment: [String: String]) throws -> Int32 {
        let code: String
        let name: String
        let directory: String
        switch spec.source {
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

        var options = LuaScriptRuntime.Options(
            args: spec.options.args,
            sessionID: spec.options.sessionID,
            blockID: spec.options.blockID,
            scopeSession: spec.options.scopeSession,
            scopeLabel: spec.options.scopeLabel,
            all: spec.options.all,
            duration: spec.options.duration,
            failFast: spec.options.failFast,
            indent: spec.options.indent
        )

        var transport: LocalControlSocketTransport?
        if let path = try? (socket ?? LocalControlSocket.discover(environment: environment)) {
            transport = LocalControlSocketTransport(path: path)
        } else if socket != nil {
            throw LocalControlFailure("Fugue is not running at this socket")
        }
        if let transport {
            func call(_ method: String, _ args: [String: ConfigurationValue]) -> [String: Any]? {
                var request = LocalControlRequest(op: "call")
                request.method = method
                request.args = args
                return (try? transport.exchange(request))?["result"] as? [String: Any]
            }
            if let session = spec.session {
                guard let view = call("session.view", ["session_id": .string(session)]) else {
                    throw LocalControlFailure("No session " + session)
                }
                options.sessionID = view["session_id"] as? String
                options.scopeLabel = view["label"] as? String
                options.scopeSession = options.sessionID
            }
            if let block = spec.block {
                if let described = call("session.describe_block", ["block_id": .string(block)]) {
                    options.blockID = described["block_id"] as? String
                    if options.sessionID == nil {
                        options.sessionID = described["session_id"] as? String
                        options.scopeSession = options.sessionID
                        options.scopeLabel = options.sessionID.flatMap { call("session.view", ["session_id": .string($0)])?["label"] as? String }
                    }
                } else if spec.session == nil, environment["FUGUE_PANE"].map({ prefixed($0, "block") }) != block {
                    throw LocalControlFailure("No block " + block)
                }
            }
        }
        let runtime = LuaScriptRuntime(options: options, transport: transport)
        return runtime.run(code: code, chunkName: name, directory: directory)
    }
}
