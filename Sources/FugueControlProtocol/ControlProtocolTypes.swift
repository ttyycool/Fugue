import Foundation
import FugueConfigurationValue

/// Wire constants shared between `FugueCLI`, `FugueControlProtocol`, and the `Fugue` GUI server.
public enum ControlProtocolConstants: Sendable {
    public static let protocolVersion = 1
    public static let terminalCreator = "com.superlogical.terminal"
    public static let shellFlavor = terminalCreator + ".shell"

    public static let socketEnvKey = "FUGUE_SOCKET"
    public static let stateDirEnvKey = "FUGUE_STATE_DIR"
    public static let paneEnvKey = "FUGUE_PANE"
    public static let sessionEnvKey = "FUGUE_SESSION"
    public static let cliEnvKey = "FUGUE_CLI"
}

/// Structured error code prefixes used by the local control API and CLI.
public enum ControlErrorCode: String, Codable, Equatable, Sendable {
    case badRequest = "bad_request"
    case notFound = "not_found"
    case sessionNotFound = "session_not_found"
    case methodNotFound = "method_not_found"
    case conflict = "conflict"
    case permissionDenied = "permission_denied"
    case timeout = "timeout"
    case protocolError = "protocol_error"
    case internalError = "internal_error"

    public static func parse(from message: String) -> ControlErrorCode? {
        guard let colon = message.firstIndex(of: ":") else { return nil }
        return ControlErrorCode(rawValue: String(message[..<colon]))
    }
}

/// User-facing and wire error thrown by control validation, transport, and CLI parsing.
public struct LocalControlFailure: LocalizedError, Equatable, Sendable {
    public let message: String
    public let code: ControlErrorCode?
    public let details: [String: ConfigurationValue]?

    public init(
        _ message: String,
        code: ControlErrorCode? = nil,
        details: [String: ConfigurationValue]? = nil
    ) {
        self.message = message
        self.code = code ?? ControlErrorCode.parse(from: message)
        self.details = details
    }

    public var errorDescription: String? { message }
}

/// Cardinal split/move/resize direction over the control wire protocol.
public enum ControlDirection: String, CaseIterable, Codable, Equatable, Sendable {
    case left
    case right
    case up
    case down
}

/// Typed, validated representation of a `LocalControlRequest` so routers
/// dispatch without validation-coupled force unwraps.
public enum LocalControlOperation: Equatable, Sendable {
    case list
    case whoami
    case version
    case inspect
    case blockInspect
    case capture
    case send(text: String)
    case sendKey(text: String)
    case new(cwd: String?, command: [String]?, label: String?, focus: Bool)
    case windowRename(text: String)
    case windowClose
    case split(direction: ControlDirection, command: [String]?, cwd: String?, ratio: Int?, focus: Bool)
    case move(source: String, target: String, direction: ControlDirection, ratio: Int?, focus: Bool)
    case swap(first: String, second: String)
    case resize(direction: ControlDirection, amount: Double)
    case focusTab(index: Int)
    case focusPane
    case zoom(enabled: Bool?)
    case kill
    case rename(text: String)
    case actions
    case doAction(name: String, args: [String: ConfigurationValue])
    case call(method: String, args: [String: ConfigurationValue])
    case events(scope: String?)
    case web(subcommand: String)
    case feishu(subcommand: String, args: [String: ConfigurationValue])
    case askOpen(block: String?, args: [String: ConfigurationValue])
    case askClose(block: String?, args: [String: ConfigurationValue])
}

/// The normal CLI request envelope sent as one bounded JSON line over the local Unix socket.
/// Exists only for the lifetime of the GUI process; no terminal survives app shutdown.
public struct LocalControlRequest: Codable, Equatable, Sendable {
    public var op: String
    public var block: String?
    public var target: String?
    public var session: String?
    public var window: String?
    public var index: Int?
    public var text: String?
    public var label: String?
    public var command: [String]?
    public var cwd: String?
    public var direction: String?
    public var ratio: Int?
    public var amount: Double?
    public var enabled: Bool?
    public var focus: Bool?
    public var action: String?
    public var args: [String: ConfigurationValue]?
    /// `call`: the API method name, such as `session.view`.
    public var method: String?
    /// `events`: `all` for every event, `session` for one session, otherwise server events.
    public var scope: String?

    public init(
        op: String,
        block: String? = nil,
        target: String? = nil,
        session: String? = nil,
        window: String? = nil,
        index: Int? = nil,
        text: String? = nil,
        label: String? = nil,
        command: [String]? = nil,
        cwd: String? = nil,
        direction: String? = nil,
        ratio: Int? = nil,
        amount: Double? = nil,
        enabled: Bool? = nil,
        focus: Bool? = nil,
        action: String? = nil,
        args: [String: ConfigurationValue]? = nil,
        method: String? = nil,
        scope: String? = nil
    ) {
        self.op = op
        self.block = block
        self.target = target
        self.session = session
        self.window = window
        self.index = index
        self.text = text
        self.label = label
        self.command = command
        self.cwd = cwd
        self.direction = direction
        self.ratio = ratio
        self.amount = amount
        self.enabled = enabled
        self.focus = focus
        self.action = action
        self.args = args
        self.method = method
        self.scope = scope
    }

    public static let allowedFields: Set<String> = [
        "op", "block", "target", "session", "window", "index", "text", "label",
        "command", "cwd", "direction", "ratio", "amount", "enabled", "focus", "action", "args", "method", "scope",
    ]

    public static let operations: Set<String> = [
        "list", "whoami", "version", "inspect", "block-inspect", "capture", "send", "send-key",
        "new", "window-rename", "window-close", "split", "move", "swap", "resize",
        "focus", "zoom", "kill", "rename", "actions", "do", "call", "events", "web", "feishu", "ask_open", "ask_close",
    ]

    public func validate() throws {
        _ = try validatedOperation()
    }

    /// `new`: the `args` key naming the Feishu group the new tab's topics open in.
    public static let newFeishuChatArgument = "feishu_chat_id"
    /// `new`: the `args` key opting out of the session's default Feishu group.
    public static let newNoFeishuRouteArgument = "no_feishu_route"

    /// The Feishu group a `new` request routes its tab's topics to, if any.
    public var newTabFeishuChatID: String? {
        guard op == "new", case .string(let chat)? = args?[Self.newFeishuChatArgument] else { return nil }
        let trimmed = chat.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// True when a `new` request explicitly opts out of inheriting the session's default Feishu group.
    public var newTabDisableFeishuRoute: Bool {
        guard op == "new", case .bool(let disabled)? = args?[Self.newNoFeishuRouteArgument] else { return false }
        return disabled
    }

    /// Requests the app answers only after talking to Feishu, which can take longer than the
    /// usual local reply deadline.
    public var waitsForFeishu: Bool {
        op == "feishu" || newTabFeishuChatID != nil
    }

    public func validatedOperation() throws -> LocalControlOperation {
        guard Self.operations.contains(op) else {
            throw LocalControlFailure("Unknown command: " + op, code: .badRequest)
        }
        for value in [block, target, session, window, cwd, direction, label, action, method, scope].compactMap({ $0 }) {
            guard value.utf8.count <= 4096, !value.contains("\0") else {
                throw LocalControlFailure("Invalid command argument", code: .badRequest)
            }
        }
        guard (text?.utf8.count ?? 0) <= 32768, command?.isEmpty != true, (command?.count ?? 0) <= 256 else {
            throw LocalControlFailure("Command arguments are too large or empty", code: .badRequest)
        }
        if let command {
            guard !command[0].isEmpty, command.allSatisfy({ !$0.contains("\0") && $0.utf8.count <= 8192 }) else {
                throw LocalControlFailure("Invalid executable or argument", code: .badRequest)
            }
        }
        if let scope, !["server", "session", "all"].contains(scope) {
            throw LocalControlFailure("Event scope must be server, session or all", code: .badRequest)
        }
        let parsedDirection: ControlDirection?
        if let direction {
            guard let resolved = ControlDirection(rawValue: direction) else {
                throw LocalControlFailure("Direction must be left, right, up or down", code: .badRequest)
            }
            parsedDirection = resolved
        } else {
            parsedDirection = nil
        }
        if let ratio, !(1...99).contains(ratio) {
            throw LocalControlFailure("Split ratio must be between 1 and 99", code: .badRequest)
        }
        if let amount, (!amount.isFinite || amount <= 0 || amount > 1000) {
            throw LocalControlFailure("Resize amount must be between 1 and 1000", code: .badRequest)
        }
        if let index, index != -1 && !(1...999).contains(index) {
            throw LocalControlFailure("Window index must be 1..999 or -1", code: .badRequest)
        }
        if command != nil && !["new", "split"].contains(op) {
            throw LocalControlFailure("Only new and split accept a command", code: .badRequest)
        }
        guard text == nil || ["send", "send-key", "rename", "window-rename"].contains(op),
              label == nil || op == "new",
              cwd == nil || ["new", "split"].contains(op),
              direction == nil || ["split", "move", "resize"].contains(op),
              target == nil || ["move", "swap"].contains(op),
              ratio == nil || ["split", "move"].contains(op),
              amount == nil || op == "resize",
              enabled == nil || op == "zoom",
              focus == nil || ["new", "split", "move"].contains(op),
              index == nil || op == "focus",
              action == nil || op == "do" || op == "web" || op == "feishu",
              args == nil || op == "do" || op == "call" || op == "feishu" || op == "ask_open" || op == "ask_close" || op == "new",
              method == nil || op == "call",
              scope == nil || op == "events" else {
            throw LocalControlFailure("A field does not apply to this command", code: .badRequest)
        }
        if let cwd {
            var directory: ObjCBool = false
            guard cwd.hasPrefix("/"),
                  FileManager.default.fileExists(atPath: cwd, isDirectory: &directory),
                  directory.boolValue else {
                throw LocalControlFailure("Working directory must be an existing absolute directory", code: .badRequest)
            }
        }

        switch op {
        case "list": return .list
        case "whoami": return .whoami
        case "version": return .version
        case "inspect": return .inspect
        case "block-inspect": return .blockInspect
        case "capture": return .capture
        case "send":
            guard let text else { throw LocalControlFailure("This command requires text or a key", code: .badRequest) }
            return .send(text: text)
        case "send-key":
            guard let text else { throw LocalControlFailure("This command requires text or a key", code: .badRequest) }
            return .sendKey(text: text)
        case "new":
            if let args {
                let allowed: Set<String> = [Self.newFeishuChatArgument, Self.newNoFeishuRouteArgument]
                guard !args.isEmpty, Set(args.keys).isSubset(of: allowed) else {
                    throw LocalControlFailure(
                        "new accepts only \(Self.newFeishuChatArgument) or \(Self.newNoFeishuRouteArgument)",
                        code: .badRequest
                    )
                }
                var hasChat = false
                if let rawChat = args[Self.newFeishuChatArgument] {
                    guard case .string(let chat) = rawChat,
                          !chat.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        throw LocalControlFailure(
                            "new accepts only a non-empty \(Self.newFeishuChatArgument) argument",
                            code: .badRequest
                        )
                    }
                    hasChat = true
                }
                var hasNoRoute = false
                if let rawNoRoute = args[Self.newNoFeishuRouteArgument] {
                    guard case .bool(let flag) = rawNoRoute else {
                        throw LocalControlFailure(
                            "\(Self.newNoFeishuRouteArgument) must be a boolean",
                            code: .badRequest
                        )
                    }
                    hasNoRoute = flag
                }
                if hasChat && hasNoRoute {
                    throw LocalControlFailure("Choose either --feishu-chat or --no-feishu-route", code: .badRequest)
                }
            }
            return .new(cwd: cwd, command: command, label: label, focus: focus ?? true)
        case "window-rename":
            guard let text else { throw LocalControlFailure("This command requires text or a key", code: .badRequest) }
            return .windowRename(text: text)
        case "window-close": return .windowClose
        case "split":
            return .split(direction: parsedDirection ?? .right, command: command, cwd: cwd, ratio: ratio, focus: focus ?? true)
        case "move":
            guard let block, let target, let parsedDirection else {
                throw LocalControlFailure("Move requires source block, direction and target block", code: .badRequest)
            }
            return .move(source: block, target: target, direction: parsedDirection, ratio: ratio, focus: focus ?? true)
        case "swap":
            guard let block, let target else {
                throw LocalControlFailure("Swap requires two block IDs", code: .badRequest)
            }
            return .swap(first: block, second: target)
        case "resize":
            guard let parsedDirection else {
                throw LocalControlFailure("Resize requires a direction", code: .badRequest)
            }
            return .resize(direction: parsedDirection, amount: amount ?? 5)
        case "focus":
            if let index { return .focusTab(index: index) }
            return .focusPane
        case "zoom": return .zoom(enabled: enabled)
        case "kill": return .kill
        case "rename":
            guard let text else { throw LocalControlFailure("This command requires text or a key", code: .badRequest) }
            return .rename(text: text)
        case "actions": return .actions
        case "do":
            guard let action, !action.isEmpty else {
                throw LocalControlFailure("Do requires an action name", code: .badRequest)
            }
            return .doAction(name: action, args: args ?? [:])
        case "call":
            guard let method, !method.isEmpty else {
                throw LocalControlFailure("Call requires a method name", code: .badRequest)
            }
            return .call(method: method, args: args ?? [:])
        case "events":
            return .events(scope: scope)
        case "web":
            let sub = (action ?? "url").lowercased()
            guard ["url", "qr", "status", "rotate", "on", "off"].contains(sub) else {
                throw LocalControlFailure("Use fugue web url|qr|status|rotate|on|off", code: .badRequest)
            }
            return .web(subcommand: sub)
        case "feishu":
            let sub = (action ?? "status").lowercased()
            let isValid = ["send", "title", "route", "chats", "status", "auth", "user_send", "trigger_reply"].contains(sub) || (sub.hasPrefix("schedule.") && sub.count > "schedule.".count)
            guard isValid else {
                throw LocalControlFailure("Use fugue feishu status|chats|send|title|route|auth|schedule [OPTIONS]", code: .badRequest)
            }
            return .feishu(subcommand: sub, args: args ?? [:])
        case "ask_open":
            return .askOpen(block: block, args: args ?? [:])
        case "ask_close":
            return .askClose(block: block, args: args ?? [:])
        default:
            throw LocalControlFailure("Unknown command: " + op, code: .badRequest)
        }
    }
}

/// Typed representation of a single NDJSON control response line.
public struct ControlResponseEnvelope: Codable, Equatable, Sendable {
    public var ok: Bool
    public var `protocol`: Int
    public var error: String?
    public var fields: [String: ConfigurationValue]

    public init(ok: Bool, protocol version: Int = ControlProtocolConstants.protocolVersion, error: String? = nil, fields: [String: ConfigurationValue] = [:]) {
        self.ok = ok
        self.protocol = version
        self.error = error
        self.fields = fields
    }

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode([String: ConfigurationValue].self)
        guard case let .number(protoNum) = raw["protocol"], protoNum.isFinite, Int(protoNum) == ControlProtocolConstants.protocolVersion else {
            throw LocalControlFailure("Unsupported Fugue control response", code: .protocolError)
        }
        guard case let .bool(okValue) = raw["ok"] else {
            throw LocalControlFailure("Unsupported Fugue control response", code: .protocolError)
        }
        self.protocol = Int(protoNum)
        self.ok = okValue
        if case let .string(errorText) = raw["error"] {
            self.error = errorText
        } else {
            self.error = nil
        }
        var extra = raw
        extra.removeValue(forKey: "ok")
        extra.removeValue(forKey: "protocol")
        extra.removeValue(forKey: "error")
        self.fields = extra
    }

    public func encode(to encoder: Encoder) throws {
        var merged = fields
        merged["ok"] = .bool(ok)
        merged["protocol"] = .number(Double(`protocol`))
        if let error {
            merged["error"] = .string(error)
        }
        var container = encoder.singleValueContainer()
        try container.encode(merged)
    }

    public static func decode(_ data: Data) throws -> ControlResponseEnvelope {
        let envelope = try JSONDecoder().decode(ControlResponseEnvelope.self, from: data)
        guard envelope.ok else {
            throw LocalControlFailure(
                envelope.error ?? "Fugue rejected the command",
                details: envelope.fields.isEmpty ? nil : envelope.fields
            )
        }
        return envelope
    }
}

/// Typed representation of a single NDJSON control stream event.
public struct ControlWireEvent: Codable, Equatable, Sendable {
    public var type: String
    public var payload: [String: ConfigurationValue]

    public init(type: String, payload: [String: ConfigurationValue] = [:]) {
        self.type = type
        self.payload = payload
    }

    public static func decode(_ data: Data) throws -> ControlWireEvent {
        try JSONDecoder().decode(ControlWireEvent.self, from: data)
    }
}

/// Static catalog of local control API methods shared between `FugueCLI` (`api list`,
/// `api describe`, `block types`) and the `Fugue` GUI router (`session.help`, `help.all`).
public enum LocalControlAPICatalog: Sendable {
    public struct Method: Sendable {
        public let name: String
        public let summary: String
        public let args: [(String, String)]

        public init(name: String, summary: String, args: [(String, String)]) {
            self.name = name
            self.summary = summary
            self.args = args
        }
    }

    public static let terminalCreator = ControlProtocolConstants.terminalCreator
    public static let shellFlavor = ControlProtocolConstants.shellFlavor

    public static let blockMethods: [Method] = [
        Method(name: "format", summary: "Return the screen and scrollback as text.", args: [("format", "text (vt and html are not available in Fugue)"), ("trim", "Remove trailing blank lines"), ("unwrap", "Accepted; Fugue's text is already unwrapped per row")]),
        Method(name: "process", summary: "Describe the terminal's child and foreground process.", args: []),
        Method(name: "pwd", summary: "Return the working directory the terminal last reported.", args: []),
        Method(name: "title", summary: "Return the terminal's title and label.", args: []),
        Method(name: "size", summary: "Return the terminal's size in cells and pixels.", args: []),
        Method(name: "write", summary: "Write bytes to the terminal as if they were typed.", args: [("data", "Required. The text to write")]),
        Method(name: "reset", summary: "Reset the terminal.", args: []),
        Method(name: "resize", summary: "Not available: a Fugue pane's size follows its window.", args: [("columns", ""), ("rows", "")]),
        Method(name: "program_status", summary: "Return the status records programs have reported.", args: []),
        Method(name: "transcript", summary: "Return the agent's conversation, read by the fugue-server that runs the terminal (a remote host's).", args: []),
        Method(name: "git_status", summary: "Return git status and diff of the terminal's directory, from the server that runs it.", args: []),
        Method(name: "list_files", summary: "List a folder of the terminal's directory, from the server that runs it.", args: [("rel_path", "The folder, relative to the terminal's directory")]),
        Method(name: "read_file", summary: "Read a text file of the terminal's directory, from the server that runs it.", args: [("rel_path", "Required. The file, relative to the terminal's directory")]),
        Method(name: "turn_image", summary: "Read an image a prompt in the terminal's transcript carried (base64), from the server that runs it.", args: [("hash", "Required. The image's hash, as the transcript reports it")]),
        Method(name: "activity", summary: "Return the agent activity the server that runs the terminal resolves for it (activity.v1).", args: [("debug", "Also return the inputs and the rule that decided")]),
        Method(name: "mark_seen", summary: "Mark the terminal's done, blocked or error report seen, for every client (the server that runs it keeps seen).", args: []),
        Method(name: "acknowledge", summary: "Tell the terminal's server the user acted on it: a done or error becomes idle.", args: []),
        Method(name: "prompt_sent", summary: "Tell the terminal's server a prompt was typed for the user, so it shows working until the agent takes it.", args: [("prompt_id", "The prompt's id"), ("text_sha256", "The prompt text's SHA-256 (or text)"), ("client", "Who sent it")]),
        Method(name: "interrupted", summary: "Tell the terminal's server the user interrupted the agent.", args: []),
        Method(name: "report_activity", summary: "Report an app-server thread's activity for the tab it is linked to, with a lease.", args: [("source", "app_server"), ("provider", "codex or traex"), ("thread_id", "Required"), ("phase", "Required. idle, working, blocked, done or error"), ("lease_ms", "How long the report holds")]),
        Method(name: "todos", summary: "Return the agent's to-do list and the history of its items' status changes this session, from the server that runs the terminal (activity.todos).", args: []),
    ]

    public static let methods: [Method] = [
        Method(name: "session.list", summary: "List the sessions (workspaces).", args: []),
        Method(name: "session.view", summary: "Return the session's windows, layouts, and blocks.", args: [("session_id", "The session")]),
        Method(name: "session.list_blocks", summary: "List every block in the session.", args: [("session_id", "The session")]),
        Method(name: "session.describe_block", summary: "Return a block's placement and the methods it offers.", args: [("block_id", "Required. The block")]),
        Method(name: "session.create", summary: "Create a session and return it, without depending on the key window: on this Mac in the key, main or frontmost window (a new window when none has a session here), or on a saved remote host. Over the control socket a connected host's session is returned once made; otherwise the result is accepted with the host's state.", args: [("label", "The session's label"), ("cwd", "Its directory (on the host for host_id)"), ("host_id", "Make it on this saved remote host (its id in this Mac's fugue-server's remote_hosts.list)"), ("select", "Show it in its window; defaults to true")]),
        Method(name: "session.new_window", summary: "Create a window (tab) from a layout.", args: [("layout", "Required. A layout from fugue.layout"), ("window_label", "The window's label"), ("focus", "Make it active; defaults to true")]),
        Method(name: "session.new_split", summary: "Create blocks in a new split beside an existing block.", args: [("anchor_id", "The block to split; defaults to the focused block"), ("window_id", "Split this window's focused block"), ("direction", "horizontal or vertical"), ("side", "before or after"), ("ratio", "The before part's share, 0..1"), ("layout", "Required. A layout from fugue.layout"), ("focus", "Focus the first new block; defaults to false")]),
        Method(name: "session.new_layer", summary: "Create blocks in a new floating pane.", args: [("window_id", "The window; defaults to the active window"), ("layout", "Required. A layout from fugue.layout"), ("focus", "Focus the first new block; defaults to false")]),
        Method(name: "session.close_window", summary: "Close a window and every block in it.", args: [("window_id", "The window; defaults to the active window")]),
        Method(name: "session.close_layer", summary: "Close a floating layer and every block in it.", args: [("layer_id", "Required. A floating layer from session.view")]),
        Method(name: "session.move_block", summary: "Move a block into a new split beside another.", args: [("block_id", "Required"), ("anchor_block_id", "Required"), ("direction", "horizontal or vertical"), ("side", "before or after"), ("ratio", "The before part's share, 0..1")]),
        Method(name: "session.swap_blocks", summary: "Exchange the positions of two blocks.", args: [("block_id", "Required"), ("other_block_id", "Required")]),
        Method(name: "session.float_block", summary: "Move a tiled block into a new floating layer.", args: [("block_id", "Required")]),
        Method(name: "session.zoom_block", summary: "Toggle or set whether a block fills its window.", args: [("block_id", "The block"), ("window_id", "Zoom this window's focused block"), ("zoom", "true, false, or absent to toggle")]),
        Method(name: "session.resize_pane", summary: "Move the border between two blocks.", args: [("direction", "horizontal or vertical (or left/right/up/down with block_id and amount)"), ("before_block_id", ""), ("after_block_id", ""), ("ratio", "The before part's share, 0..1"), ("block_id", ""), ("amount", "Percent, with a left/right/up/down direction")]),
        Method(name: "session.move_window", summary: "Move a window in the tab order, one place up or down, or to another session, a new session or a window of its own.", args: [("window_id", "Required"), ("before_window_id", "Place it before this window; absent moves it last"), ("index", "One-based position"), ("step", "-1 or 1: one place earlier or later (moved is false at either end)"), ("to_session_id", "Move it to the end of this session"), ("to", "new_session or new_window"), ("select", "With to: new_session, false leaves the window showing its current session (default true)")]),
        Method(name: "session.web_shell_link", summary: "The Web Shell link that opens a block in a browser, as the tab menu's Copy Web Shell Link copies it. Fails while Web Shell is off.", args: [("block_id", "The block"), ("window_id", "This window's focused block")]),
        Method(name: "session.set_window_muted", summary: "Mute or unmute a window's notifications, as the tab menu's Mute Tab does.", args: [("window_id", "Required"), ("muted", "Required. true or false")]),
        Method(name: "session.focus_block", summary: "Focus a block and make its window active.", args: [("block_id", "Required")]),
        Method(name: "session.focus_window", summary: "Make a window the active window.", args: [("window_id", "Required")]),
        Method(name: "session.focus_direction", summary: "Focus the nearest block in a direction.", args: [("direction", "left, right, up or down")]),
        Method(name: "session.focus_next_pane", summary: "Focus the next pane.", args: [("wrap", "Continue from the first")]),
        Method(name: "session.focus_previous_pane", summary: "Focus the previous pane.", args: [("wrap", "Continue from the last")]),
        Method(name: "session.focus_next_window", summary: "Make the next window active.", args: [("wrap", "Continue from the first")]),
        Method(name: "session.focus_previous_window", summary: "Make the previous window active.", args: [("wrap", "Continue from the last")]),
        Method(name: "session.set_label", summary: "Set the session's label.", args: [("label", "Empty restores the default")]),
        Method(name: "session.set_window_label", summary: "Set a window's label.", args: [("window_id", "Required"), ("label", "Empty restores the dynamic title")]),
        Method(name: "session.set_block_label", summary: "Set a block's label.", args: [("block_id", "Required"), ("label", "Empty restores the title")]),
        Method(name: "session.move", summary: "Move a session in the session order.", args: [("session_id", "The session"), ("before_session_id", "Place it before this one; absent moves it last"), ("index", "One-based position"), ("step", "-1 or 1: one place earlier or later (moved is false at either end)")]),
        Method(name: "session.destroy", summary: "Close a session and every block in it.", args: [("session_id", "Required")]),
        Method(name: "session.help", summary: "Describe the methods available through the session.", args: []),
        Method(name: "block.method", summary: "Call a method on a block.", args: [("block_id", "Required"), ("method", "Required. A block method"), ("args", "The method's arguments")]),
        Method(name: "block.close", summary: "Close a block.", args: [("block_id", "Required")]),
        Method(name: "server.config_reload", summary: "Read init.lua again and report its diagnostics.", args: []),
        Method(name: "client.keymap", summary: "Show what each key does.", args: []),
        Method(name: "help.all", summary: "Describe every method.", args: []),
    ]

    public static func method(named name: String) -> Method? {
        if let found = methods.first(where: { $0.name == name }) { return found }
        if name.hasPrefix(terminalCreator + "."),
           let found = blockMethods.first(where: { $0.name == String(name.dropFirst(terminalCreator.count + 1)) }) {
            return Method(name: name, summary: found.summary, args: [("block_id", "Required")] + found.args)
        }
        return nil
    }

    public static func describe(_ method: Method) -> [String: Any] {
        [
            "name": method.name,
            "summary": method.summary,
            "args": method.args.map { ["name": $0.0, "description": $0.1] },
        ]
    }

    public static var help: [String: Any] {
        [
            "methods": methods.map(describe),
            "block_types": [
                [
                    "creator_name": terminalCreator,
                    "flavors": [shellFlavor],
                    "methods": blockMethods.map(describe),
                ] as [String: Any],
            ],
        ]
    }
}
