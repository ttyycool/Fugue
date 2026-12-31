import CoreImage
import Darwin
import Foundation
import FugueConfigurationValue

/// Extension hooks allowing the standalone `FugueCLI` executable (which `execv`s the sibling GUI
/// binary for Lua/installer features) and the `Fugue` GUI binary (which runs them in-process)
/// to share 100% of the CLI parsing, wire protocol, streaming, and formatting code.
public struct ControlCLIDelegates: Sendable {
    public var localBundleInfo: @Sendable () -> FugueAppBundleInfo
    public var delegateToGUI: (@Sendable (_ delegation: ControlGUIDelegation) -> Int32)?
    public var runAgentIntegration: (@Sendable (_ args: [String], _ stateDir: URL?) -> Int32?)?
    public var loadGuide: (@Sendable (_ enabled: Bool) throws -> String)?
    public var runScript: (@Sendable (_ spec: ControlScriptSpec, _ socket: String?, _ environment: [String: String]) throws -> Int32)?
    public var runConfigCheck: (@Sendable (_ path: String?, _ json: Bool, _ environment: [String: String]) throws -> Int32)?

    public init(
        localBundleInfo: @escaping @Sendable () -> FugueAppBundleInfo = { FugueAppBundleLocator.locate() },
        delegateToGUI: (@Sendable (_ delegation: ControlGUIDelegation) -> Int32)? = nil,
        runAgentIntegration: (@Sendable (_ args: [String], _ stateDir: URL?) -> Int32?)? = nil,
        loadGuide: (@Sendable (_ enabled: Bool) throws -> String)? = nil,
        runScript: (@Sendable (_ spec: ControlScriptSpec, _ socket: String?, _ environment: [String: String]) throws -> Int32)? = nil,
        runConfigCheck: (@Sendable (_ path: String?, _ json: Bool, _ environment: [String: String]) throws -> Int32)? = nil
    ) {
        self.localBundleInfo = localBundleInfo
        self.delegateToGUI = delegateToGUI
        self.runAgentIntegration = runAgentIntegration
        self.loadGuide = loadGuide
        self.runScript = runScript
        self.runConfigCheck = runConfigCheck
    }

    /// Default delegates for the standalone lightweight `FugueCLI` binary.
    public static var standalone: ControlCLIDelegates {
        ControlCLIDelegates(
            localBundleInfo: { FugueAppBundleLocator.locate() },
            delegateToGUI: { delegation in
                ControlCLIRunner.execSiblingGUI(delegation)
            },
            runAgentIntegration: nil,
            loadGuide: { enabled in
                let info = FugueAppBundleLocator.locate()
                guard let resourceBundle = info.resourceBundleURL else {
                    throw LocalControlFailure("The packaged Fugue agent guide is missing", code: .notFound)
                }
                let guideURL = resourceBundle
                    .appendingPathComponent("AgentIntegration", isDirectory: true)
                    .appendingPathComponent("guide.md")
                guard FileManager.default.fileExists(atPath: guideURL.path) else {
                    throw LocalControlFailure("The packaged Fugue agent guide is missing", code: .notFound)
                }
                let template = try String(contentsOf: guideURL, encoding: .utf8)
                return template.replacingOccurrences(
                    of: "{{SESSION_NAMING_GUIDANCE}}",
                    with: ControlCLIParser.sessionNamingInstructions(enabled: enabled)
                )
            },
            runScript: nil,
            runConfigCheck: nil
        )
    }
}

/// Shared CLI execution engine for both `FugueCLI` and `Fugue --control`.
public enum ControlCLIRunner: Sendable {
    private static var terminalOutput: Bool { isatty(STDOUT_FILENO) == 1 }

    /// Replaces the current process with the sibling GUI executable when a GUI/Lua-only
    /// command is invoked on the standalone `FugueCLI` binary.
    public static func execSiblingGUI(
        _ delegation: ControlGUIDelegation,
        bundleInfo: FugueAppBundleInfo = FugueAppBundleLocator.locate()
    ) -> Int32 {
        let forwardedArgs: [String]
        let label: String
        switch delegation {
        case .direct(let args):
            forwardedArgs = args
            label = args.first ?? "command"
        case .control(let args):
            forwardedArgs = ["--control"] + args
            label = args.first ?? "command"
        }

        guard let guiURL = bundleInfo.guiExecutableURL else {
            fputs("fugue: '\(label)' requires the Fugue app bundle (adjacent GUI binary was not found)\n", stderr)
            return 1
        }
        if let selfPath = FugueAppBundleLocator.currentExecutablePath(),
           FugueAppBundleLocator.refersToSameFile(selfPath, guiURL.path) {
            fputs("fugue: '\(label)' requires the Fugue app bundle (adjacent GUI binary was not found)\n", stderr)
            return 1
        }

        let guiPath = guiURL.path
        let argv = [guiPath] + forwardedArgs
        var cArgs: [UnsafeMutablePointer<CChar>?] = argv.map { strdup($0) }
        cArgs.append(nil)
        defer {
            for ptr in cArgs where ptr != nil { free(ptr) }
        }
        _ = Darwin.execv(guiPath, &cArgs)
        let reason = String(cString: strerror(errno))
        fputs("fugue: failed to launch \(guiPath): \(reason)\n", stderr)
        return 1
    }

    /// Encodes a CLI failure as a structured JSON error envelope (preserving any `LocalControlFailure.details`).
    public static func formatErrorJSON(for error: Error) -> Data? {
        let envelope: ControlResponseEnvelope
        if let failure = error as? LocalControlFailure {
            envelope = ControlResponseEnvelope(
                ok: false,
                error: failure.message,
                fields: failure.details ?? [:]
            )
        } else {
            envelope = ControlResponseEnvelope(
                ok: false,
                error: error.localizedDescription
            )
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try? encoder.encode(envelope)
    }

    public static func run(
        rawArguments rawArgs: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment,
        delegates: ControlCLIDelegates = .standalone
    ) -> Int32 {
        // `--host NAME`: the command runs on another machine's fugue-server (RemoteHostCommand).
        do {
            let (host, rest) = try RemoteHostCommand.extractHostFlag(rawArgs)
            if let host {
                return RemoteHostCommand.run(host: host, args: rest, environment: environment)
            }
        } catch {
            fputs("fugue: " + error.localizedDescription + "\n", stderr)
            return 2
        }
        if rawArgs.first == "remote" {
            return RemoteHostCommand.runRemote(Array(rawArgs.dropFirst()), environment: environment)
        }
        // Check early GUI delegation BEFORE reading stdin (critical for `do -` / `do -e ... --args -` / `--check-config`).
        if let delegateToGUI = delegates.delegateToGUI,
           let delegation = ControlCLIParser.guiDelegationIfNeeded(rawArguments: rawArgs) {
            return delegateToGUI(delegation)
        }
        // A CLI bundled in a build that pins its state directory (`build.sh --dev`) never talks to another
        // Fugue: outside its own app's terminals it uses the pinned directory, and `skill` / `hooks` install there.
        let bundle = delegates.localBundleInfo()
        let environment = FugueStateDirectory.environment(
            environment,
            pinnedTo: bundle.pinnedStateDirectory,
            ownCLI: bundle.bundleURL?.appendingPathComponent("Contents/Resources/bin/fugue").path)

        // Fast path for `__internal statusline`: never fail noisily on state-dir or `--help` flags,
        // so Claude Code / Antigravity's status bar (and any chained user statusLine command) stays intact.
        if let extracted = try? FugueStateDirectory.extractFlag(from: rawArgs),
           Array(extracted.remaining.prefix(2)) == ["__internal", "statusline"] {
            let statuslineStateDir: URL?
            if let raw = extracted.stateDir ?? environment[ControlProtocolConstants.stateDirEnvKey], !raw.isEmpty {
                statuslineStateDir = try? FugueStateDirectory.resolve(rawPath: raw, create: false)
            } else {
                statuslineStateDir = nil
            }
            return AgentStatuslineCommand.run(
                arguments: Array(extracted.remaining.dropFirst(2)),
                stateDir: statuslineStateDir,
                environment: environment
            )
        }

        // Fast path for `__internal ask-hook`: never fail noisily on state-dir or `--help`,
        // so Claude Code / Antigravity always receives either a valid answer JSON or silent passthrough.
        if let extracted = try? FugueStateDirectory.extractFlag(from: rawArgs),
           Array(extracted.remaining.prefix(2)) == ["__internal", "ask-hook"] {
            return AgentAskHookCommand.run(
                arguments: Array(extracted.remaining.dropFirst(2)),
                environment: environment
            )
        }

        let args: [String]
        let resolvedStateDir: URL?
        do {
            let (flag, stripped) = try FugueStateDirectory.extractFlag(from: rawArgs)
            args = stripped
            if let raw = flag ?? environment[ControlProtocolConstants.stateDirEnvKey], !raw.isEmpty {
                resolvedStateDir = try FugueStateDirectory.resolve(rawPath: raw, create: true)
            } else {
                resolvedStateDir = nil
            }
        } catch {
            fputs("fugue: " + error.localizedDescription + "\n", stderr)
            return 1
        }

        if args.first == "skill", args.count == 1 || args.contains("--help") {
            print(ControlCLIParser.skillHelp)
            return 0
        }
        if args.first == "hooks", args.count == 1 || args.contains("--help") {
            print(ControlCLIParser.turnHooksHelp)
            return 0
        }
        if args.first == "hooks", args.count > 1, !["setup", "status", "remove"].contains(args[1]) {
            print(ControlCLIParser.turnHooksHelp)
            return 2
        }
        // Before the general help: `fugue open --help` and `fugue browser --help` print their own.
        if args.first == "open" {
            return OpenURLCommand.run(Array(args.dropFirst()), environment: environment)
        }
        if args.first == "browser" {
            return BrowserCommand.run(Array(args.dropFirst()), environment: environment)
        }

        if args.isEmpty || args == ["--help"] || args == ["help"] || args.prefix(while: { $0 != "--" }).contains("--help") {
            print(ControlCLIParser.help)
            return 0
        }

        if let result = delegates.runAgentIntegration?(args, resolvedStateDir) {
            return result
        }

        if Array(args.prefix(2)) == ["skill", "show"] || Array(args.prefix(2)) == ["__internal", "skill"] {
            do {
                guard args.count == 2 || args.count == 3 else {
                    throw LocalControlFailure("Unexpected guide arguments", code: .badRequest)
                }
                let naming: Bool
                if args.count == 2 {
                    naming = false
                } else if args[0] == "skill" {
                    switch args[2] {
                    case "--session-naming", "--session-naming=true": naming = true
                    case "--session-naming=false": naming = false
                    default: throw LocalControlFailure("Use --session-naming[=true|false]", code: .badRequest)
                    }
                } else {
                    naming = try ControlCLIParser.parseSessionNamingFlag(args[2])
                }
                if let loadGuide = delegates.loadGuide {
                    print(try loadGuide(naming))
                    return 0
                }
                throw LocalControlFailure("The packaged Fugue agent guide is missing", code: .notFound)
            } catch {
                fputs("fugue: " + error.localizedDescription + "\n", stderr)
                return 1
            }
        }

        if Array(args.prefix(2)) == ["__internal", "session-start"] {
            if isNestedCodingAgentChain(currentProcessAncestorNames()) {
                return 0
            }
            let hookPayload = readBoundedStdinIfPiped()
            let parsedHookInput = ControlCLIParser.parseSessionStartHookInput(hookPayload)
            var naming = false
            var targetAgent: String?
            do {
                var index = 2
                while index < args.count {
                    if args[index] == "--agent" {
                        index += 1
                        guard args.indices.contains(index),
                              let parsed = ControlCLIParser.normalizeCodingAgent(args[index]) else {
                            throw LocalControlFailure("Unknown agent", code: .badRequest)
                        }
                        targetAgent = parsed
                    } else {
                        naming = try ControlCLIParser.parseSessionNamingFlag(args[index])
                    }
                    index += 1
                }
            } catch {
                fputs("fugue: " + error.localizedDescription + "\n", stderr)
                return 1
            }
            let hookStartNS = DispatchTime.now().uptimeNanoseconds
            let rawSocket = environment[ControlProtocolConstants.socketEnvKey] ?? ""
            let rawPane = environment[ControlProtocolConstants.paneEnvKey] ?? ""
            let hasSocket = !rawSocket.isEmpty
            let hasPane = !rawPane.isEmpty
            do {
                guard hasSocket && hasPane else {
                    if hasSocket || hasPane {
                        let missing = hasSocket ? ControlProtocolConstants.paneEnvKey : ControlProtocolConstants.socketEnvKey
                        logSessionStartFailure(
                            environment: environment,
                            agent: targetAgent,
                            source: parsedHookInput.source,
                            attempts: 0,
                            elapsedMilliseconds: elapsedMilliseconds(since: hookStartNS),
                            socketPath: rawSocket,
                            paneID: rawPane,
                            reason: "Missing \(missing) in terminal environment"
                        )
                    }
                    if let fallback = ControlCLIParser.sessionStartOutput(whoami: nil, agent: targetAgent, naming: naming) {
                        print(fallback)
                        fflush(stdout)
                    }
                    return 0
                }
                let invocation = try ControlCLIParser.parse(["whoami", "--json"], environment: environment)
                let path = try UnixLineControlClient.discover(environment: environment)
                let whoamiOutcome = try exchangeSessionStartWhoamiWithDiagnostics(
                    request: invocation.request,
                    path: path,
                    maxWaitSeconds: 3.8,
                    perAttemptTimeoutMilliseconds: 1200
                )
                var value = whoamiOutcome.value
                let blockID = (value["block_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                let shouldForwardClearHookFirst = parsedHookInput.source == "clear"
                    && targetAgent != nil
                    && blockID != nil
                    && (4500 - elapsedMilliseconds(since: hookStartNS)) >= 600
                func forwardAgentHook(timeoutMS: Int) -> [String: Any]? {
                    guard let targetAgent, let blockID else { return nil }
                    var hookArgs: [String: ConfigurationValue] = [
                        "block_id": .string(blockID),
                        "agent": .string(targetAgent),
                        "event": .string("SessionStart"),
                    ]
                    if let source = parsedHookInput.source {
                        hookArgs["source"] = .string(source)
                    }
                    if let sessionID = parsedHookInput.sessionID {
                        hookArgs["session_id"] = .string(sessionID)
                    }
                    var hookRequest = LocalControlRequest(op: "call")
                    hookRequest.method = ControlProtocolConstants.terminalCreator + ".agent_hook"
                    hookRequest.args = hookArgs
                    return try? UnixLineControlClient.exchange(
                        hookRequest,
                        path: path,
                        timeoutMilliseconds: timeoutMS
                    )
                }
                if shouldForwardClearHookFirst {
                    let remainingForHookMS = 4500 - elapsedMilliseconds(since: hookStartNS)
                    if let hookReply = forwardAgentHook(timeoutMS: min(300, max(100, remainingForHookMS - 300))),
                       let updatedLabel = ((hookReply["result"] as? [String: Any])?["window_label"] as? String)
                           ?? (hookReply["window_label"] as? String) {
                        value["window_label"] = updatedLabel
                    }
                }
                // Emit SessionStart context immediately before forwarding non-clear `agent_hook`, so a slow
                // startup hook call can never cause the 5s agent hook timeout to kill stdout delivery.
                if let output = ControlCLIParser.sessionStartOutput(whoami: value, agent: targetAgent, naming: naming) {
                    print(output)
                    fflush(stdout)
                }
                if !shouldForwardClearHookFirst, targetAgent != nil, blockID != nil {
                    let remainingForHookMS = 4500 - elapsedMilliseconds(since: hookStartNS)
                    if remainingForHookMS >= 200 {
                        _ = forwardAgentHook(timeoutMS: min(800, remainingForHookMS))
                    }
                }
                return 0
            } catch let diagnostic as SessionStartWhoamiFailure {
                logSessionStartFailure(
                    environment: environment,
                    agent: targetAgent,
                    source: parsedHookInput.source,
                    attempts: diagnostic.attempts,
                    elapsedMilliseconds: elapsedMilliseconds(since: hookStartNS),
                    socketPath: rawSocket,
                    paneID: rawPane,
                    reason: diagnostic.underlying.localizedDescription
                )
                if let fallback = ControlCLIParser.sessionStartOutput(whoami: nil, agent: targetAgent, naming: naming) {
                    print(fallback)
                    fflush(stdout)
                }
                return 0
            } catch {
                logSessionStartFailure(
                    environment: environment,
                    agent: targetAgent,
                    source: parsedHookInput.source,
                    attempts: 1,
                    elapsedMilliseconds: elapsedMilliseconds(since: hookStartNS),
                    socketPath: rawSocket,
                    paneID: rawPane,
                    reason: error.localizedDescription
                )
                if let fallback = ControlCLIParser.sessionStartOutput(whoami: nil, agent: targetAgent, naming: naming) {
                    print(fallback)
                    fflush(stdout)
                }
                return 0
            }
        }

        let personal = rawArgs.contains("feishu") && (rawArgs.contains("--as-user") || rawArgs.contains("user-send"))
        var jsonOutput = personal && rawArgs.contains("--json")
        do {
            let invocation = try ControlCLIParser.parse(rawArgs, environment: environment)
            jsonOutput = invocation.json
            if let automation = invocation.automation {
                return try runAutomation(invocation, automation, rawArgs: rawArgs, environment: environment, delegates: delegates)
            }

            if invocation.request.op == "version" {
                let local = delegates.localBundleInfo()
                var value: [String: Any] = [
                    "ok": true,
                    "protocol": ControlProtocolConstants.protocolVersion,
                    "version": local.version,
                    "build": local.build,
                ]
                if let explicit = invocation.socket {
                    value = try UnixLineControlClient.exchange(invocation.request, path: explicit)
                } else if let discovered = try? UnixLineControlClient.discover(environment: environment),
                          let live = try? UnixLineControlClient.exchange(invocation.request, path: discovered) {
                    value = live
                }
                if invocation.json {
                    let bytes = try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys])
                    FileHandle.standardOutput.write(bytes)
                    print("")
                } else {
                    print(ControlCLIFormatter.formatVersion(value, fallbackVersion: local.version, fallbackBuild: local.build))
                }
                return 0
            }

            if invocation.request.op == "call",
               invocation.request.method == ControlProtocolConstants.terminalCreator + ".agent_hook",
               isNestedCodingAgentChain(currentProcessAncestorNames()) {
                return 0
            }

            let path = try invocation.socket ?? UnixLineControlClient.discover(environment: environment)
            var targetPath = path
            var value: [String: Any]
            do {
                value = try UnixLineControlClient.exchange(invocation.request, path: path)
            } catch let failure as LocalControlFailure where invocation.socket == nil {
                // A terminal fugue-server hosts points FUGUE_SOCKET at the server's control socket,
                // which has no app-only commands (`web`, `feishu`): ask the app instead.
                guard UnixLineControlClient.isServerOnlyRefusal(failure),
                      let appPath = UnixLineControlClient.discoverApp(excluding: path, environment: environment) else {
                    throw failure
                }
                targetPath = appPath
                value = try UnixLineControlClient.exchange(invocation.request, path: appPath)
            }
            if invocation.enter {
                try pressEnterAfter(invocation.request) { enterRequest in
                    _ = try UnixLineControlClient.exchange(enterRequest, path: targetPath)
                }
            }
            if invocation.request.op == "feishu", invocation.request.action == "user_send" {
                if !invocation.json, isatty(STDOUT_FILENO) != 0, value["status"] as? String == "qr_required" {
                    value = try interactiveLogin(value, path: targetPath)
                }
                if invocation.request.args?["wait"] == .bool(true) {
                    guard let id = value["ticket_id"] as? String, !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        throw LocalControlFailure("Missing confirmation ID", code: .protocolError)
                    }
                    var seconds = 300.0
                    if case .number(let timeout)? = invocation.request.args?["timeout"] { seconds = timeout }
                    let deadline = ProcessInfo.processInfo.systemUptime + seconds
                    let poll = LocalControlRequest(op: "feishu", action: "user_send",
                                                   args: ["action": .string("status"), "ticket_id": .string(id)])
                    let pending = ["pending_confirmation", "approved", "sending"]
                    while pending.contains(value["status"] as? String ?? "") {
                        Thread.sleep(forTimeInterval: max(0, min(1.5, deadline - ProcessInfo.processInfo.systemUptime)))
                        // Even a wait shorter than one poll interval gets a final status read.
                        let left = Int(ceil((deadline - ProcessInfo.processInfo.systemUptime) * 1000))
                        let budget = left > 0 ? min(left, 30_000) : 200
                        do {
                            value = try UnixLineControlClient.exchangeWithin(poll, path: targetPath, timeoutMilliseconds: budget)
                        } catch let failure as LocalControlFailure where failure.code == .timeout && ProcessInfo.processInfo.systemUptime >= deadline {
                            // Keep the last response so the caller can resume with the original ID.
                        }
                        if ProcessInfo.processInfo.systemUptime >= deadline, pending.contains(value["status"] as? String ?? "") {
                            value["ticket_id"] = id
                            value["status"] = "timeout"
                            value["reason"] = "wait_timeout"
                            break
                        }
                    }
                }
                let status = value["status"] as? String ?? ""
                let isCancel = invocation.request.args?["action"] == .string("cancel")
                if ["failed", "unknown", "rejected", "expired", "timeout"].contains(status) || (status == "cancelled" && !isCancel) {
                    value["ok"] = false
                    try emit(value, for: invocation)
                    return 1
                }
            }
            try emit(value, for: invocation)
            return 0
        } catch {
            let reported: Error
            if personal, let failure = error as? LocalControlFailure, failure.details == nil {
                reported = LocalControlFailure(failure.message, code: failure.code,
                                               details: ["status": .string("error"), "reason": .string("request_failed")])
            } else {
                reported = error
            }
            if jsonOutput, let bytes = formatErrorJSON(for: reported) {
                FileHandle.standardOutput.write(bytes)
                FileHandle.standardOutput.write(Data("\n".utf8))
            } else {
                fputs("fugue: " + error.localizedDescription + "\n", stderr)
            }
            return 1
        }
    }


    /// Pause between `send --enter`'s paste-encoded text write and its separate `send-key enter`.
    public static let enterDelaySeconds: TimeInterval = 0.15

    public static func enterRequest(for send: LocalControlRequest) -> LocalControlRequest {
        LocalControlRequest(
            op: "send-key",
            block: send.block,
            session: send.session,
            window: send.window,
            text: "enter"
        )
    }

    public static func pressEnterAfter(
        _ send: LocalControlRequest,
        exchange: (LocalControlRequest) throws -> Void
    ) throws {
        Thread.sleep(forTimeInterval: enterDelaySeconds)
        try exchange(enterRequest(for: send))
    }

    /// Prints a command's reply the way the local command does (shared with `--host`).
    private static func interactiveLogin(_ login: [String: Any], path: String) throws -> [String: Any] {
        guard let id = login["login_id"] as? String else {
            throw LocalControlFailure("Missing sign-in ID", code: .protocolError)
        }
        let interrupted = DispatchSemaphore(value: 0)
        let previous = signal(SIGINT, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        source.setEventHandler { interrupted.signal() }
        source.resume()
        defer {
            source.cancel()
            signal(SIGINT, previous)
        }
        if login["dm_card_sent"] as? Bool == true {
            print("Scan the QR code in your bot DM. Press Ctrl-C to cancel.")
        } else {
            guard let text = login["qr_content"] as? String, let code = terminalQR(text) else {
                throw LocalControlFailure("Invalid sign-in QR code", code: .protocolError)
            }
            print("Scan with your phone. Press Ctrl-C to cancel.")
            print(code)
        }
        let interval = min(10_000, max(250, login["poll_interval_ms"] as? Int ?? 2000))
        while true {
            let cancel = interrupted.wait(timeout: .now() + .milliseconds(interval)) == .success
            let request = LocalControlRequest(op: "feishu", action: "user_send",
                args: ["action": .string(cancel ? "auth_cancel" : "auth_poll"), "login_id": .string(id)])
            let reply = try UnixLineControlClient.exchange(request, path: path)
            if cancel || !["pending", "scanned"].contains(reply["status"] as? String ?? "") { return reply }
        }
    }

    static func terminalQR(_ text: String) -> String? {
        let filter = CIFilter(name: "CIQRCodeGenerator", parameters: ["inputMessage": Data(text.utf8),
                                                                      "inputCorrectionLevel": "L"])
        guard let image = filter?.outputImage else { return nil }
        let side = Int(image.extent.width)
        var bitmap = [UInt8](repeating: 255, count: side * side)
        bitmap.withUnsafeMutableBytes { buffer in
            CIContext().render(image, toBitmap: buffer.baseAddress!, rowBytes: side, bounds: image.extent,
                               format: .L8, colorSpace: CGColorSpaceCreateDeviceGray())
        }
        func dark(_ x: Int, _ y: Int) -> Bool {
            (0..<side).contains(x) && (0..<side).contains(y) && bitmap[y * side + x] < 128
        }
        var lines: [String] = []
        for y in stride(from: -4, to: side + 4, by: 2) {
            let row = (-4..<(side + 4)).map { x -> String in
                if dark(x, y) { return dark(x, y + 1) ? "█" : "▀" }
                return dark(x, y + 1) ? "▄" : " "
            }
            lines.append("\u{1b}[30;47m" + row.joined() + "\u{1b}[0m")
        }
        return lines.joined(separator: "\n")
    }

    static func emit(_ reply: [String: Any], for invocation: ControlCLIInvocation) throws {
        var value = reply
        if invocation.listing != "sessions", let sessions = value["sessions"] as? [[String: Any]] {
            let windows = sessions.flatMap { $0["windows"] as? [[String: Any]] ?? [] }
            value = [
                "ok": true,
                "protocol": ControlProtocolConstants.protocolVersion,
                invocation.listing: invocation.listing == "windows"
                    ? windows
                    : windows.flatMap { $0["blocks"] as? [[String: Any]] ?? [] },
            ]
        }
        if invocation.json {
            let bytes = try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys])
            FileHandle.standardOutput.write(bytes)
            print("")
        } else if invocation.request.op == "capture" {
            let text = ControlCLIFormatter.formatCapture(text: value["text"] as? String ?? "", trim: invocation.trim)
            FileHandle.standardOutput.write(Data(text.utf8))
        } else if invocation.request.op == "actions", let actions = value["actions"] as? [[String: Any]] {
            for line in ControlCLIFormatter.formatActions(actions) {
                print(line)
            }
        } else if invocation.request.op == "web" {
            let output = ControlCLIFormatter.formatWeb(value, subcommand: invocation.request.action ?? "url")
            if !output.isEmpty { print(output) }
        } else if invocation.request.op == "feishu" {
            let output: String
            if (invocation.request.action ?? "").lowercased() == "auth" {
                let authAction: String
                if case .string(let s)? = invocation.request.args?["auth_action"] {
                    authAction = s
                } else {
                    authAction = "status"
                }
                output = ControlCLIFormatter.formatFeishuAuth(value, authAction: authAction)
            } else {
                output = ControlCLIFormatter.formatFeishu(value, subcommand: invocation.request.action ?? "status")
            }
            if !output.isEmpty { print(output) }
        } else if let records = value[invocation.listing] as? [[String: Any]] {
            for line in ControlCLIFormatter.formatListing(records) {
                print(line)
            }
        } else {
            let bytes = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
            FileHandle.standardOutput.write(bytes)
            print("")
        }
    }

    public static func runAutomation(
        _ invocation: ControlCLIInvocation,
        _ automation: ControlAutomation,
        rawArgs: [String] = [],
        environment: [String: String],
        delegates: ControlCLIDelegates = .standalone
    ) throws -> Int32 {
        let resolvePath: () throws -> String = {
            try invocation.socket ?? UnixLineControlClient.discover(environment: environment)
        }
        func call(_ method: String, _ args: [String: ConfigurationValue] = [:]) throws -> Any {
            var request = LocalControlRequest(op: "call")
            request.method = method
            request.args = args
            return try UnixLineControlClient.exchange(request, path: resolvePath())["result"] ?? NSNull()
        }

        switch automation {
        case .script(let spec):
            if let runScript = delegates.runScript {
                return try runScript(spec, invocation.socket, environment)
            }
            if let delegateToGUI = delegates.delegateToGUI {
                return delegateToGUI(.control(rawArgs))
            }
            throw LocalControlFailure("Lua scripts require the Fugue app bundle", code: .notFound)

        case .events(let session, let all):
            var request = LocalControlRequest(op: "events", session: session)
            request.scope = all ? "all" : (session == nil ? "server" : "session")
            let (reader, _) = try UnixLineControlClient.openStream(request, path: resolvePath())
            defer { reader.close() }
            let formatter = DateFormatter()
            formatter.dateFormat = "HH:mm:ss"
            while true {
                guard let line = try? reader.next(timeout: nil) else { return 0 }
                if invocation.json {
                    var data = line
                    data.append(10)
                    FileHandle.standardOutput.write(data)
                } else if let event = try? JSONSerialization.jsonObject(with: line) as? [String: Any] {
                    print(formatter.string(from: Date()) + "  " + ControlCLIFormatter.formatEvent(event))
                    fflush(stdout)
                }
            }

        case let .wait(target, session, duration):
            return try wait(target: target, session: session, duration: duration, json: invocation.json, path: resolvePath())

        case let .api(method, args, output):
            let result = try call(method, args)
            switch output {
            case .json:
                ControlCLIFormatter.writeJSON(result, pretty: invocation.json || terminalOutput)
            case .quiet:
                if invocation.json { ControlCLIFormatter.writeJSON(result, pretty: true) }
            case .configReload, .keymap:
                let value = result as? [String: Any] ?? [:]
                let diagnostics = value["diagnostics"] as? [[String: Any]] ?? []
                if invocation.json {
                    ControlCLIFormatter.writeJSON(result, pretty: true)
                } else {
                    let lines = output == .keymap
                        ? ControlCLIFormatter.formatKeymap(value)
                        : ControlCLIFormatter.formatConfigReload(value)
                    for line in lines { print(line) }
                }
                let failed = diagnostics.contains { $0["severity"] as? String == "error" } || value["error"] is String
                return failed ? 1 : 0
            }
            return 0

        case .apiList(let quiet):
            if invocation.json {
                ControlCLIFormatter.writeJSON(LocalControlAPICatalog.help, pretty: true)
                return 0
            }
            for line in ControlCLIFormatter.formatAPIList(quiet: quiet) {
                print(line)
            }
            return 0

        case .apiDescribe(let name):
            guard let method = LocalControlAPICatalog.method(named: name) else {
                throw LocalControlFailure("Unknown method: " + name, code: .methodNotFound)
            }
            if invocation.json {
                ControlCLIFormatter.writeJSON(LocalControlAPICatalog.describe(method), pretty: true)
                return 0
            }
            print(ControlCLIFormatter.formatAPIDescribe(method))
            return 0

        case .configCheck(let raw):
            if let runConfigCheck = delegates.runConfigCheck {
                return try runConfigCheck(raw, invocation.json, environment)
            }
            if let delegateToGUI = delegates.delegateToGUI {
                return delegateToGUI(.control(rawArgs))
            }
            throw LocalControlFailure("Configuration checking requires the Fugue app bundle", code: .notFound)

        case .blockTypes:
            let types: [[String: Any]] = [[
                "creator_name": LocalControlAPICatalog.terminalCreator,
                "flavors": [LocalControlAPICatalog.shellFlavor],
                "methods": LocalControlAPICatalog.blockMethods.map(\.name),
            ]]
            if invocation.json {
                ControlCLIFormatter.writeJSON(["block_types": types], pretty: true)
            } else {
                print(LocalControlAPICatalog.terminalCreator + "  " + LocalControlAPICatalog.shellFlavor)
            }
            return 0

        case .requests(let requests):
            for session in invocation.sessions {
                _ = try call("session.destroy", ["session_id": .string(session)])
            }
            for request in requests {
                _ = try UnixLineControlClient.exchange(request, path: resolvePath())
            }
            return 0

        case let .sessionMove(session, before, after, index):
            var args: [String: ConfigurationValue] = [:]
            if let session { args["session_id"] = .string(session) }
            if let before { args["before_session_id"] = .string(before) }
            if let index { args["index"] = .number(Double(index)) }
            if let after {
                let sessions = ((try call("session.list") as? [String: Any])?["sessions"] as? [[String: Any]] ?? [])
                    .compactMap { $0["session_id"] as? String }
                guard let position = sessions.firstIndex(of: after) else {
                    throw LocalControlFailure("No session " + after, code: .sessionNotFound)
                }
                let rest = sessions.dropFirst(position + 1).filter { $0 != session }
                if let next = rest.first { args["before_session_id"] = .string(next) }
            }
            let result = try call("session.move", args)
            if invocation.json { ControlCLIFormatter.writeJSON(result, pretty: true) }
            return 0

        case let .windowMove(window, session, before, after, index):
            var args: [String: ConfigurationValue] = [:]
            if let session { args["session_id"] = .string(session) }
            let target = try window ?? currentWindow(environment: environment, session: session, call: call)
            args["window_id"] = .string(target)
            if let before { args["before_window_id"] = .string(before) }
            if let index { args["index"] = .number(Double(index)) }
            if let after {
                let view = try call("session.view", args) as? [String: Any] ?? [:]
                let windows = (view["windows"] as? [[String: Any]] ?? []).compactMap { $0["window_id"] as? String }
                guard let position = windows.firstIndex(of: after) else {
                    throw LocalControlFailure("No window " + after, code: .notFound)
                }
                if let next = windows.dropFirst(position + 1).first(where: { $0 != target }) {
                    args["before_window_id"] = .string(next)
                }
            }
            let result = try call("session.move_window", args)
            if invocation.json { ControlCLIFormatter.writeJSON(result, pretty: true) }
            return 0

        case let .windowInspect(window, session):
            let target = try window ?? currentWindow(environment: environment, session: session, call: call)
            if invocation.focusWindow {
                _ = try call("session.focus_window", ["window_id": .string(target)])
                return 0
            }
            var args: [String: ConfigurationValue] = ["window_id": .string(target)]
            if let session { args["session_id"] = .string(session) }
            let view = try call("session.view", args) as? [String: Any] ?? [:]
            guard let found = (view["windows"] as? [[String: Any]] ?? []).first(where: { $0["window_id"] as? String == target }) else {
                throw LocalControlFailure("No window " + target, code: .notFound)
            }
            var value = found
            value["session_id"] = view["session_id"]
            value["blocks"] = (view["blocks"] as? [[String: Any]] ?? []).filter { $0["window_id"] as? String == target }
            ControlCLIFormatter.writeJSON(value, pretty: true)
            return 0
        }
    }

    /// Returns the window holding `FUGUE_PANE`, else the session's active window.
    private static func currentWindow(
        environment: [String: String],
        session: String?,
        call: (String, [String: ConfigurationValue]) throws -> Any
    ) throws -> String {
        if session == nil, let pane = environment[ControlProtocolConstants.paneEnvKey] {
            let blockID = pane.hasPrefix("block:") || UUID(uuidString: pane) == nil ? pane : "block:" + pane
            let view = try call("session.describe_block", ["block_id": .string(blockID)]) as? [String: Any]
            if let window = view?["window_id"] as? String { return window }
        }
        var args: [String: ConfigurationValue] = [:]
        if let session { args["session_id"] = .string(session) }
        guard let active = (try call("session.view", args) as? [String: Any])?["active_window_id"] as? String else {
            throw LocalControlFailure("The session has no windows", code: .conflict)
        }
        return active
    }

    public static func wait(
        target raw: String,
        session: String?,
        duration: Double?,
        json: Bool,
        path: String
    ) throws -> Int32 {
        let (reader, _) = try UnixLineControlClient.openStream(LocalControlRequest(op: "events", scope: "all"), path: path)
        defer { reader.close() }
        var listRequest = LocalControlRequest(op: "list")
        listRequest.session = session
        let listing = try UnixLineControlClient.exchange(listRequest, path: path)
        let sessions = listing["sessions"] as? [[String: Any]] ?? []
        let bare = raw.split(separator: ":").last.map(String.init) ?? raw

        func matches(_ id: String) -> Bool {
            id == raw || id.hasSuffix(":" + bare) || (bare.count >= 4 && id.hasSuffix(bare))
        }
        func emit(_ value: [String: Any]) {
            if json { ControlCLIFormatter.writeJSON(value, pretty: false) }
        }

        enum Kind { case block(String), window(String), session(String) }
        var kind: Kind?
        var matched: [String] = []
        for record in sessions {
            if let sessionID = record["session_id"] as? String,
               matches(sessionID) || (record["label"] as? String)?.caseInsensitiveCompare(raw) == .orderedSame {
                kind = .session(sessionID)
                matched.append(sessionID)
            }
            let windows = record["windows"] as? [[String: Any]] ?? []
            for (position, window) in windows.enumerated() {
                if let windowID = window["window_id"] as? String,
                   matches(windowID)
                    || (window["label"] as? String)?.caseInsensitiveCompare(raw) == .orderedSame
                    || (session != nil && Int(raw) == position + 1) {
                    kind = .window(windowID)
                    matched.append(windowID)
                }
                for block in window["blocks"] as? [[String: Any]] ?? [] {
                    guard let id = block["block_id"] as? String, matches(id) else { continue }
                    matched.append(id)
                    if let code = block["exited"] as? Int {
                        emit(["block_id": id, "exit_code": code])
                        return Int32(code % 256)
                    }
                    kind = .block(id)
                }
            }
        }
        guard matched.count == 1, let kind else {
            fputs("fugue: " + (matched.isEmpty ? "target \"\(raw)\" was not found" : "target \"\(raw)\" is ambiguous") + "\n", stderr)
            return 3
        }
        let deadline = duration.map { Date().addingTimeInterval($0) }
        while true {
            let remaining = deadline.map { $0.timeIntervalSinceNow }
            if let remaining, remaining <= 0 {
                fputs("fugue: timed out waiting for \(raw)\n", stderr)
                return 1
            }
            guard let line = try reader.next(timeout: remaining) else { continue }
            guard let event = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            let payload = event["payload"] as? [String: Any] ?? [:]
            let inner = payload["event"] as? [String: Any]
            let innerPayload = inner?["payload"] as? [String: Any] ?? [:]
            switch kind {
            case .block(let id):
                if inner?["type"] as? String == "block_event",
                   innerPayload["block_id"] as? String == id,
                   innerPayload["name"] as? String == "child_exited" {
                    let exit = innerPayload["payload"] as? [String: Any] ?? [:]
                    emit(exit)
                    return Int32(((exit["exit_code"] as? Int) ?? 1) % 256)
                }
                if inner?["type"] as? String == "block_closed",
                   innerPayload["block_id"] as? String == id {
                    emit(innerPayload)
                    return 1
                }
            case .window(let id):
                if inner?["type"] as? String == "window_closed",
                   innerPayload["window_id"] as? String == id {
                    emit(innerPayload)
                    return 0
                }
            case .session(let id):
                if event["type"] as? String == "session_destroyed",
                   payload["session_id"] as? String == id {
                    emit(payload)
                    return 0
                }
            }
        }
    }

    private struct SessionStartWhoamiFailure: Error {
        let underlying: Error
        let attempts: Int
    }

    private static func elapsedMilliseconds(since startNS: UInt64) -> Int {
        let now = DispatchTime.now().uptimeNanoseconds
        guard now >= startNS else { return 0 }
        return Int((now - startNS) / 1_000_000)
    }

    private static func sleepNanoseconds(_ ns: UInt64) {
        guard ns > 0 else { return }
        var req = timespec(
            tv_sec: Int(ns / 1_000_000_000),
            tv_nsec: Int(ns % 1_000_000_000)
        )
        _ = nanosleep(&req, nil)
    }

    /// Exchanges the `SessionStart` `whoami` request with bounded retries over a startup deadline
    /// budget (`maxWaitSeconds`, default 3.8s so it stays inside the 5s agent hook timeout).
    /// Retries both transport errors (socket not ready, EOF, timeout) and `whoami` replies whose
    /// `block_id` is still null while restored tabs finish registering.
    public static func exchangeSessionStartWhoami(
        request: LocalControlRequest,
        path: String,
        maxAttempts: Int = 3,
        retryDelaysNanoseconds: [UInt64] = [100_000_000, 250_000_000],
        exchange: (LocalControlRequest, String) throws -> [String: Any] = UnixLineControlClient.exchange
    ) throws -> [String: Any] {
        do {
            return try exchangeSessionStartWhoamiWithDiagnostics(
                request: request,
                path: path,
                maxWaitSeconds: 30,
                maxAttempts: max(1, maxAttempts),
                perAttemptTimeoutMilliseconds: 1200,
                retryDelaysNanoseconds: retryDelaysNanoseconds,
                exchange: { req, sock, _ in try exchange(req, sock) }
            ).value
        } catch let failure as SessionStartWhoamiFailure {
            throw failure.underlying
        }
    }

    public static func exchangeSessionStartWhoami(
        request: LocalControlRequest,
        path: String,
        maxWaitSeconds: TimeInterval,
        perAttemptTimeoutMilliseconds: Int = 1200,
        retryDelaysNanoseconds: [UInt64] = [100_000_000, 200_000_000, 350_000_000, 500_000_000],
        exchange: (LocalControlRequest, String, Int) throws -> [String: Any] = { req, sock, timeoutMS in
            try UnixLineControlClient.exchange(req, path: sock, timeoutMilliseconds: timeoutMS)
        }
    ) throws -> [String: Any] {
        do {
            return try exchangeSessionStartWhoamiWithDiagnostics(
                request: request,
                path: path,
                maxWaitSeconds: maxWaitSeconds,
                maxAttempts: nil,
                perAttemptTimeoutMilliseconds: perAttemptTimeoutMilliseconds,
                retryDelaysNanoseconds: retryDelaysNanoseconds,
                exchange: exchange
            ).value
        } catch let failure as SessionStartWhoamiFailure {
            throw failure.underlying
        }
    }

    private static func exchangeSessionStartWhoamiWithDiagnostics(
        request: LocalControlRequest,
        path: String,
        maxWaitSeconds: TimeInterval,
        maxAttempts: Int? = nil,
        perAttemptTimeoutMilliseconds: Int = 1200,
        retryDelaysNanoseconds: [UInt64] = [100_000_000, 200_000_000, 350_000_000, 500_000_000],
        exchange: (LocalControlRequest, String, Int) throws -> [String: Any] = { req, sock, timeoutMS in
            try UnixLineControlClient.exchange(req, path: sock, timeoutMilliseconds: timeoutMS)
        }
    ) throws -> (value: [String: Any], attempts: Int) {
        let startNS = DispatchTime.now().uptimeNanoseconds
        let budgetNS = UInt64(max(0.1, maxWaitSeconds) * 1_000_000_000)
        let deadlineNS = startNS &+ budgetNS
        var attempts = 0
        var lastError: Error?

        while true {
            attempts += 1
            let nowNS = DispatchTime.now().uptimeNanoseconds
            let remainingNS = deadlineNS > nowNS ? (deadlineNS - nowNS) : 0
            let remainingMS = Int(remainingNS / 1_000_000)
            let attemptTimeoutMS = max(200, min(perAttemptTimeoutMilliseconds, remainingMS > 0 ? remainingMS : 200))

            do {
                let value = try exchange(request, path, attemptTimeoutMS)
                if let blockID = value["block_id"] as? String, !blockID.isEmpty {
                    return (value, attempts)
                }
                lastError = LocalControlFailure(
                    "No matching live terminal (whoami returned null block_id)",
                    code: .notFound
                )
            } catch {
                lastError = error
            }

            if let maxAttempts, attempts >= maxAttempts {
                break
            }
            let afterAttemptNS = DispatchTime.now().uptimeNanoseconds
            guard afterAttemptNS < deadlineNS else { break }
            let retryIndex = attempts - 1
            let baseDelayNS = retryIndex < retryDelaysNanoseconds.count
                ? retryDelaysNanoseconds[retryIndex]
                : (retryDelaysNanoseconds.last ?? 500_000_000)
            let leftNS = deadlineNS - afterAttemptNS
            // Stop retrying if less than 150ms remains after backoff so we still have time to log cleanly.
            guard leftNS > 150_000_000 else { break }
            let sleepNS = min(baseDelayNS, leftNS - 150_000_000)
            sleepNanoseconds(sleepNS)
        }

        throw SessionStartWhoamiFailure(
            underlying: lastError ?? LocalControlFailure("Fugue did not reply before the connection deadline", code: .timeout),
            attempts: attempts
        )
    }

    public static func sessionStartFailureLogURL(environment: [String: String]) -> URL {
        if let rawState = environment[ControlProtocolConstants.stateDirEnvKey],
           !rawState.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let stateDir = try? FugueStateDirectory.resolve(rawPath: rawState, create: false) {
            return stateDir.appendingPathComponent("logs/session-start.log", isDirectory: false)
        }
        return FugueStateDirectory.effectiveHomeDirectoryURL(environment: environment)
            .appendingPathComponent("Library/Logs/Fugue/session-start.log", isDirectory: false)
    }

    private static func logSessionStartFailure(
        environment: [String: String],
        agent: String?,
        source: String?,
        attempts: Int,
        elapsedMilliseconds: Int,
        socketPath: String,
        paneID: String,
        reason: String
    ) {
        let logURL = sessionStartFailureLogURL(environment: environment)
        let dirURL = logURL.deletingLastPathComponent()
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: dirURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let ts = formatter.string(from: Date())
            let cleanReason = reason
                .replacingOccurrences(of: "\r", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let line = "\(ts) agent=\(agent ?? "unknown") source=\(source ?? "unknown") attempts=\(attempts) elapsed_ms=\(elapsedMilliseconds) pane=\(paneID.isEmpty ? "(missing)" : paneID) socket=\(socketPath.isEmpty ? "(missing)" : socketPath) reason=\(cleanReason)\n"
            let maxLogBytes = 256 * 1024
            if let existing = try? Data(contentsOf: logURL), existing.count > maxLogBytes {
                let kept = existing.suffix(maxLogBytes / 2)
                try Data(kept).write(to: logURL, options: .atomic)
            }
            if !fm.fileExists(atPath: logURL.path) {
                fm.createFile(atPath: logURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
            }
            let handle = try FileHandle(forWritingTo: logURL)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(line.utf8))
        } catch {
            // Never let diagnostic logging disrupt a coding agent's SessionStart hook.
        }
    }

    private static let nestedAgentBoundaryNames: Set<String> = [
        "fugue",
        "fuguedev",
        "fugueqa",
        "fuguedebug",
        "xctest",
        "swift-test",
        "swiftpm-testing-helper",
    ]

    private static let recognizedCodingAgentExecutables: Set<String> = [
        "claude",
        "claude-code",
        "claudecode",
        "codex",
        "openai-codex",
        "agy",
        "antigravity",
        "antigravity-cli",
        "cursor-agent",
        "trae",
        "traex",
        "trae-cli",
        "trae-agent",
    ]

    /// True when the ancestor process chain (ordered from immediate parent upwards) contains two
    /// or more coding-agent executables before reaching Fugue or a test runner boundary — e.g.
    /// `agy -p` or `codex exec` spawned inside an interactive `claude` pane's Bash tool.
    public static func isNestedCodingAgentChain(_ ancestorNames: [String]) -> Bool {
        var agentCount = 0
        for raw in ancestorNames {
            let base = URL(fileURLWithPath: raw).lastPathComponent
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            guard !base.isEmpty else { continue }
            if nestedAgentBoundaryNames.contains(base) {
                break
            }
            if recognizedCodingAgentExecutables.contains(base) {
                agentCount += 1
                if agentCount >= 2 {
                    return true
                }
            }
        }
        return false
    }

    private static func currentProcessAncestorNames(maxDepth: Int = 16) -> [String] {
        var names: [String] = []
        names.reserveCapacity(maxDepth)
        var pid = Darwin.getppid()
        var visited = Set<pid_t>()
        for _ in 0..<maxDepth {
            guard pid > 1, visited.insert(pid).inserted else { break }
            var info = proc_bsdinfo()
            let expectedSize = Int32(MemoryLayout<proc_bsdinfo>.stride)
            let got = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, expectedSize)
            guard got == expectedSize else { break }

            var pathBuf = [UInt8](repeating: 0, count: 4096)
            let pathLen = proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count))
            if pathLen > 0 {
                let path = String(decoding: pathBuf.prefix(Int(pathLen)), as: UTF8.self)
                let base = URL(fileURLWithPath: path).lastPathComponent
                if !base.isEmpty {
                    names.append(base)
                }
            } else {
                let comm = withUnsafePointer(to: info.pbi_comm) { ptr in
                    ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXCOMLEN)) { String(cString: $0) }
                }
                if !comm.isEmpty {
                    names.append(comm)
                }
            }
            let parent = pid_t(info.pbi_ppid)
            if parent == pid { break }
            pid = parent
        }
        return names
    }

    private static func readBoundedStdinIfPiped(maxBytes: Int = 64 * 1024, timeoutMs: Int32 = 50) -> Data {
        guard isatty(STDIN_FILENO) == 0 else { return Data() }
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        var drainIterations = 0
        while drainIterations < 256 {
            var pfd = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
            let ready = Darwin.poll(&pfd, 1, timeoutMs)
            if ready < 0 {
                if errno == EINTR { continue }
                break
            }
            if ready == 0 {
                break
            }
            let count = Darwin.read(STDIN_FILENO, &buffer, buffer.count)
            if count < 0 {
                if errno == EINTR { continue }
                break
            }
            if count == 0 {
                break
            }
            drainIterations += 1
            if result.count < maxBytes {
                let appendCount = min(count, maxBytes - result.count)
                result.append(contentsOf: buffer[..<appendCount])
            }
        }
        return result
    }
}
