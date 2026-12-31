import Darwin
import Foundation
import FugueConfigurationValue

/// Pure-Foundation representation of options parsed for `fugue do (SCRIPT.lua | -e CODE | -)`.
public struct ControlScriptOptions: Equatable, Sendable {
    public var args: [String: ConfigurationValue] = [:]
    public var sessionID: String?
    public var blockID: String?
    public var scopeSession: String?
    public var scopeLabel: String?
    public var all = false
    public var duration: Double?
    public var failFast = false
    public var indent = false

    public init(
        args: [String: ConfigurationValue] = [:],
        sessionID: String? = nil,
        blockID: String? = nil,
        scopeSession: String? = nil,
        scopeLabel: String? = nil,
        all: Bool = false,
        duration: Double? = nil,
        failFast: Bool = false,
        indent: Bool = false
    ) {
        self.args = args
        self.sessionID = sessionID
        self.blockID = blockID
        self.scopeSession = scopeSession
        self.scopeLabel = scopeLabel
        self.all = all
        self.duration = duration
        self.failFast = failFast
        self.indent = indent
    }
}

/// Pure-Foundation specification for a Lua script invocation.
public struct ControlScriptSpec: Equatable, Sendable {
    public enum Source: Equatable, Sendable {
        case file(String)
        case inline(String)
        case stdin
    }

    public var source: Source
    public var options: ControlScriptOptions
    public var session: String?
    public var block: String?

    public init(
        source: Source,
        options: ControlScriptOptions = ControlScriptOptions(),
        session: String? = nil,
        block: String? = nil
    ) {
        self.source = source
        self.options = options
        self.session = session
        self.block = block
    }
}

/// CLI commands executed on the client side (multi-request, streaming, or GUI-delegated).
public enum ControlAutomation: Equatable, Sendable {
    case script(ControlScriptSpec)
    case events(session: String?, all: Bool)
    case wait(target: String, session: String?, duration: Double?)
    case api(method: String, args: [String: ConfigurationValue], output: Output)
    case apiList(quiet: Bool)
    case apiDescribe(String)
    case configCheck(String?)
    case blockTypes
    case requests([LocalControlRequest])
    case sessionMove(session: String?, before: String?, after: String?, index: Int?)
    case windowMove(window: String?, session: String?, before: String?, after: String?, index: Int?)
    case windowInspect(window: String?, session: String?)

    public enum Output: Equatable, Sendable {
        case json
        case keymap
        case configReload
        case quiet
    }
}

/// Parsed CLI command ready for execution.
public struct ControlCLIInvocation: Equatable, Sendable {
    public var request: LocalControlRequest
    public var socket: String?
    public var json = false
    public var trim = false
    /// `send --enter`: Return goes as a separate `send-key enter` after the paste-encoded text.
    public var enter = false
    public var listing = "sessions"
    /// Commands that run on the CLI side; `request` is unused for these.
    public var automation: ControlAutomation?
    public var sessions: [String] = []
    public var focusWindow = false

    public init(
        request: LocalControlRequest,
        socket: String? = nil,
        json: Bool = false,
        trim: Bool = false,
        enter: Bool = false,
        listing: String = "sessions",
        automation: ControlAutomation? = nil,
        sessions: [String] = [],
        focusWindow: Bool = false
    ) {
        self.request = request
        self.socket = socket
        self.json = json
        self.trim = trim
        self.enter = enter
        self.listing = listing
        self.automation = automation
        self.sessions = sessions
        self.focusWindow = focusWindow
    }

    fileprivate func with(sessions: [String]) -> Self {
        var copy = self
        copy.sessions = sessions
        return copy
    }

    fileprivate func focusing() -> Self {
        var copy = self
        copy.focusWindow = true
        return copy
    }
}

/// Identifies invocations that require the sibling GUI binary (e.g. Lua runtime or agent installers).
public enum ControlGUIDelegation: Equatable, Sendable {
    /// Invoke `<GUI> <arguments...>` directly (used for `--check-config`).
    case direct([String])
    /// Invoke `<GUI> --control <arguments...>` (used for Lua scripts, `config check`, `skill setup|status|remove`, `hooks`).
    case control([String])
}

/// Pure-Foundation argument parser and command builder shared between `FugueCLI` and `Fugue`.
public enum ControlCLIParser: Sendable {
    public static let help = """
    Usage: fugue COMMAND [OPTIONS] [-- EXECUTABLE ARGUMENT...]

    version                Show CLI and running app version info
    ls                     List live workspaces, tabs and terminals
    whoami                 Show the live terminal context
    session ls             List workspaces
    session inspect ID     Inspect a workspace and its tabs
    session rename [ID] LABEL  Rename a workspace without changing terminals
    session move [ID] (--before S | --after S | --index N)
                           Move a workspace in the session order
    session kill ID...     Close workspaces and their terminals
    window ls              List tabs
    window new [LABEL] [--feishu-chat CHAT_ID | --no-feishu-route] [-- COMMAND...]
                           Open a tab (optionally named or running COMMAND); --feishu-chat
                           opens its agent's Feishu topic in that group, --no-feishu-route
                           skips the session's default Feishu group
    window rename [ID] LABEL
                           Rename a tab; empty restores the dynamic title
    window close [ID]      Close a tab
    window inspect [ID]    Show a tab's layout and terminals
    window focus [ID|next|prev] [--wrap]
                           Make a tab active without raising the app
    window move [ID] (--before W | --after W | --index N)
                           Move a tab in the tab order
    block ls               List terminals
    block inspect [ID]     Inspect terminal state, screen and mouse mode
    block close [ID]       Close a terminal
    block focus [ID]       Focus a terminal without raising the app
    block rename [ID] LABEL
                           Label a terminal; empty restores its title
    block call METHOD [ARGS]
                           Call format|process|pwd|title|size|write|reset|program_status
    block types            List block types
    block send|send-key|capture|zoom|move|swap
                           The same as the top-level commands
    new                    Open a tab with the configured shell
    run -- COMMAND...      Open a tab running exactly these arguments
    split [DIRECTION]      Split a terminal (left|right|up|down, default: right)
    move [SRC] DIR DST     Move terminal SRC beside DST (left|right|up|down|above|below)
    swap BLOCK_A BLOCK_B   Swap two terminals in place
    resize [BLOCK] DIR [AMOUNT]
                           Resize split boundary in DIR by AMOUNT% (default: 5)
    capture                Read terminal output
    send [TEXT]            Send text (paste-encoded; stdin when omitted); --enter presses Return
    send-key KEY...        Send keys: enter, tab, escape, arrows, ctrl+c, shift+left, ...
    focus [TARGET]         Reveal a terminal, window:ID, or tab index (1..N, -1)
    zoom [--on|--off]      Toggle, maximize or restore a terminal
    kill [SESSION...]      Close a terminal, or close the given workspaces
    actions                List built-in and Lua actions
    do ACTION [KEY=VALUE...] [--args JSON|@FILE|-]
                           Invoke a built-in or Lua action
    do (SCRIPT.lua | -e CODE | -) [KEY=VALUE...] [--all] [--for DURATION] [--fail-fast] [--json]
                           Run a Lua script with the fugue API
    events [-s SESSION | --all] [--json]
                           Stream events as they happen
    wait TARGET [--for DURATION] [--json]
                           Wait for a terminal's program to exit, or a tab or workspace to close
    api call METHOD [ARGS] | api list [-q] | api describe METHOD
                           Call or browse the local control API
    config check [PATH]    Load a configuration file and report what it found
    config reload          Make the app read init.lua again
    keymap                 Show what each key does
    skill show [--session-naming[=true|false]]
                           Print the current agent guide
    skill setup|status|remove [--project] [--agent AGENT] [--session-naming[=true|false]] [--json]
                           Install, inspect or remove agent skills/hooks
          open URL [--id KEY] [--no-fallback]
          browser <navigate|snapshot|click|hover|fill|select|press|scroll|back|forward|reload|wait|screenshot|eval|console|network|ls|close> [--id KEY] [--json]
                           Show a web page in the Fugue Agents side panel; the default browser
                           when Fugue Agents is not open
    remote add NAME URL [--token TOKEN] | remote ls | remote rm NAME
                           Save another machine's fugue-server (a devbox) for --host
    web [url|qr|status|rotate|on|off] [-b BLOCK] [--json]
                           Print, show QR for, inspect, rotate, turn on or off the permanent Web Shell URL
    feishu status|chats|send [TEXT | --content-file PATH] [--title TITLE] [--card|--text] [--chat CHAT_ID|--open-id OPEN_ID] [--reply-to MSG_ID] [--top-level] [--no-quote] [--mention OPEN_ID]... [--image PATH]... [--file PATH]... [-b BLOCK] [--json]
                           Inspect Feishu bridge, list group chats, or proactively send messages and attachments
    feishu send --as-user [TEXT | --content-file PATH] (--chat ID | --open-id ID | --reply-to ID [--reply-in-thread])
                           [--text | --post] [--title TITLE] [--dry-run | --wait [--timeout SEC]] [-b BLOCK] [--json]
                           Request personal delivery after confirmation in the paired owner’s bot DM
    feishu user-send status ID [--wait [--timeout SEC]] | ls | cancel ID [--json]
    feishu user-send auth status | login [--force] [--dm | --import-stdin] | refresh | revoke [--json]
    feishu user-send targets [--query TEXT] [--limit N] [--json]
    feishu title TEXT [-b BLOCK] [--json]
                           Update the Feishu topic root card title for the current or specified terminal
    feishu route [--chat CHAT_ID | --clear] [-b BLOCK] [--json]
                           Open the terminal's Feishu topics in a group (the live topic moves there),
                           stop routing it, or show its route
    feishu auth status|login|request|refresh|revoke|token|callback [--scope SCOPES] [--open-id OPEN_ID] [--force] [--json]
                           Manage hosted Feishu user OAuth tokens for agents (reuse-first with keepalive)
    feishu schedule ls|add|update|show|defaults|run|pause|resume|delete|runs|calendars [OPTIONS]
                           Manage Feishu scheduled tasks, defaults and work calendars (including built-in cn)

    Options: --host NAME (run the command on a saved remote host; see `fugue remote --help`),
             --socket PATH, --state-dir PATH, -s/--session ID, -w/--window ID, -b/--block ID,
             -c/--cwd PATH, --label LABEL, --feishu-chat CHAT_ID | --no-feishu-route (new, run), --split left|right|up|down,
             --ratio 1..99, --focus[=true|false], --args JSON,
             --json, --trim (capture), --enter (send)

    Targets default to FUGUE_PANE inside Fugue. Outside Fugue, specify a target when
    several terminals match. Commands require a running app and never start a
    daemon or keep terminals alive after the app closes.
    """

    public static let skillHelp = """
    Usage: fugue skill setup|status|remove|show [OPTIONS]

    setup     Install/update the current skill and supported SessionStart hooks
    status    Read installed state without changing agent configuration
    remove    Remove Fugue-owned entries; preserve other settings and hooks
    show      Print the current installed-version terminal command guide

    Setup/removal options:
      --project       Use the current project instead of the account
      --agent AGENT   Select claude, codex, traex, agy or cursor (repeatable)
      --dry-run       Report planned changes without writing files
      --force         Replace a foreign skill named fugue (setup only)
      --session-naming[=true|false]  Let agents name tabs (setup only)
      --json          Print the report as JSON
    Status accepts --project and --json. Show needs no running app.
    Project Codex hooks are skipped.
    """

    public static let turnHooksHelp = """
    Usage: fugue hooks setup|status|remove [--agent AGENT]...

    Installs Stop hooks into Claude Code, Codex, Antigravity and Cursor for instant Feishu completion notices,
    installs a local statusLine snapshot side-tap for Claude Code and Antigravity (preserving any existing
    statusLine command) so Feishu card footers show accurate local context % and 5h/7d quota without network calls,
    and installs PreToolUse interactive-question hooks for Claude Code (AskUserQuestion) and Antigravity
    (ask_question) so Feishu-bound sessions present clickable question cards in Feishu.
    Only Fugue-owned entries are changed. Codex asks you to trust a newly added hook the next time it starts.
    """

    public static func isScriptPath(_ value: String) -> Bool {
        value.hasSuffix(".lua") || value.contains("/")
    }

    /// Parses a duration such as `10m`, `90s`, `1h30m`, `500ms` or a number of seconds.
    public static func duration(_ raw: String) throws -> Double {
        if let seconds = Double(raw), seconds >= 0 { return seconds }
        var total = 0.0
        var number = ""
        var index = raw.startIndex
        let units: [String: Double] = ["ms": 0.001, "s": 1, "m": 60, "h": 3600]
        while index < raw.endIndex {
            let c = raw[index]
            if c.isNumber || c == "." {
                number.append(c)
                index = raw.index(after: index)
                continue
            }
            var unit = String(c)
            index = raw.index(after: index)
            if unit == "m", index < raw.endIndex, raw[index] == "s" {
                unit = "ms"
                index = raw.index(after: index)
            }
            guard let value = Double(number), let scale = units[unit] else {
                throw LocalControlFailure("Invalid duration: " + raw, code: .badRequest)
            }
            total += value * scale
            number = ""
        }
        guard number.isEmpty, total > 0 || raw == "0" else {
            throw LocalControlFailure("Invalid duration: " + raw, code: .badRequest)
        }
        return total
    }

    public static func parseAssignmentValue(_ raw: String) -> ConfigurationValue {
        if raw == "true" { return .bool(true) }
        if raw == "false" { return .bool(false) }
        if raw == "null" { return .null }
        if (raw.hasPrefix("{") || raw.hasPrefix("[") || raw.hasPrefix("\"")),
           let decoded = try? JSONDecoder().decode(ConfigurationValue.self, from: Data(raw.utf8)) {
            return decoded
        }
        if let number = Double(raw), number.isFinite, raw.trimmingCharacters(in: .whitespaces) == raw,
           !(raw.count > 1 && raw.hasPrefix("0") && !raw.hasPrefix("0.")),
           !(raw.count > 2 && raw.hasPrefix("-0") && !raw.hasPrefix("-0.")) {
            return .number(number)
        }
        return .string(raw)
    }

    /// `n=2` is a number, `on=true` a boolean, anything else a string.
    public static func scriptValue(_ raw: String) -> ConfigurationValue {
        if raw == "true" { return .bool(true) }
        if raw == "false" { return .bool(false) }
        if let number = Double(raw), number.isFinite, raw.trimmingCharacters(in: .whitespaces) == raw, !raw.hasPrefix("+") {
            return .number(number)
        }
        return .string(raw)
    }

    public static func readArgs(_ raw: String, stdinData: (() -> Data)? = nil) throws -> [String: ConfigurationValue] {
        let data: Data
        if raw == "-" {
            data = stdinData?() ?? FileHandle.standardInput.readDataToEndOfFile()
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

    private static func prefixed(_ raw: String, _ kind: String) -> String {
        raw.hasPrefix(kind + ":") || UUID(uuidString: raw) == nil ? raw : kind + ":" + raw
    }

    private static func parseFlagBool(_ token: String, prefix: String) throws -> Bool? {
        if token == prefix { return true }
        if token.hasPrefix(prefix + "=") {
            switch String(token.dropFirst(prefix.count + 1)) {
            case "true", "1": return true
            case "false", "0": return false
            default: throw LocalControlFailure("Use " + prefix + "[=true|false]", code: .badRequest)
            }
        }
        return nil
    }

    /// Detects commands that require the sibling GUI binary (`CLua` or agent installers)
    /// BEFORE reading stdin, so piped `do -` / `do -e ... --args -` streams pass intact across `execv`.
    public static func guiDelegationIfNeeded(rawArguments: [String]) -> ControlGUIDelegation? {
        if rawArguments.first == "--check-config" {
            return .direct(rawArguments)
        }
        let args: [String]
        if let extracted = try? FugueStateDirectory.extractFlag(from: rawArguments) {
            args = extracted.remaining
        } else {
            return nil
        }
        guard let verb = args.first else { return nil }
        let sub = args.count > 1 ? args[1] : nil
        if args.prefix(while: { $0 != "--" }).contains("--help") {
            return nil
        }
        switch verb {
        case "config":
            return sub == "check" ? .control(rawArguments) : nil
        case "skill":
            if let sub, ["setup", "status", "remove"].contains(sub) {
                return .control(rawArguments)
            }
            return nil
        case "hooks":
            if let sub, ["setup", "status", "remove"].contains(sub) {
                return .control(rawArguments)
            }
            return nil
        case "do":
            if isLuaScriptInvocation(args) {
                return .control(rawArguments)
            }
            return nil
        default:
            return nil
        }
    }

    private static func isLuaScriptInvocation(_ arguments: [String]) -> Bool {
        guard arguments.first == "do" else { return false }
        let valued: Set<String> = [
            "--socket", "-s", "--session", "-w", "--window", "-b", "--block", "-e", "--eval", "--args", "--for",
            "--before", "--after", "--index", "-c", "--cwd", "--label", "--split", "--ratio",
        ]
        var positional: [String] = []
        var skip = false
        for token in arguments.dropFirst() {
            if token == "--" { break }
            if skip { skip = false; continue }
            if valued.contains(token) { skip = true; continue }
            if !token.hasPrefix("-") || token == "-" { positional.append(token) }
        }
        return arguments.dropFirst().contains { $0 == "-e" || $0 == "--eval" || $0.hasPrefix("--eval=") }
            || (positional.first.map { $0 == "-" || isScriptPath($0) } ?? false)
    }

    /// Returns an invocation for automation commands, or nil for single-request commands.
    public static func parseAutomation(
        _ arguments: [String],
        socket rawSocket: String?,
        stateDir: String?,
        environment: [String: String],
        stdinData: (() -> Data)? = nil
    ) throws -> ControlCLIInvocation? {
        guard let verb = arguments.first else { return nil }
        let sub = arguments.count > 1 ? arguments[1] : nil
        let valued: Set<String> = [
            "--socket", "-s", "--session", "-w", "--window", "-b", "--block", "-e", "--eval", "--args", "--for",
            "--before", "--after", "--index", "-c", "--cwd", "--label", "--split", "--ratio",
        ]
        var positional: [String] = []
        var skip = false
        for token in arguments.dropFirst() {
            if token == "--" { break }
            if skip { skip = false; continue }
            if valued.contains(token) { skip = true; continue }
            if !token.hasPrefix("-") || token == "-" { positional.append(token) }
        }
        let handled: Bool
        switch verb {
        case "do":
            handled = arguments.dropFirst().contains { $0 == "-e" || $0 == "--eval" || $0.hasPrefix("--eval=") }
                || (positional.first.map { $0 == "-" || isScriptPath($0) } ?? false)
        case "events", "wait", "api", "config", "keymap": handled = true
        case "kill": handled = !positional.isEmpty
        case "send-key": handled = positional.count > 1
        case "session": handled = ["move", "kill", "destroy"].contains(sub ?? "")
        case "window": handled = ["inspect", "focus", "move"].contains(sub ?? "")
        case "block": handled = ["focus", "rename", "call", "types", "stream"].contains(sub ?? "")
        default: handled = false
        }
        guard handled else { return nil }

        var words: [String] = []
        var socket = rawSocket
        var session: String?, window: String?, block: String?, before: String?, after: String?, index: Int?
        var json = false, all = false, quiet = false, wrap = false, failFast = false
        var code: String?, durationValue: Double?, args: [String: ConfigurationValue]?
        var i = 1
        func value() throws -> String {
            i += 1
            guard arguments.indices.contains(i) else {
                throw LocalControlFailure("An option is missing its value", code: .badRequest)
            }
            return arguments[i]
        }
        while i < arguments.count {
            let token = arguments[i]
            switch token {
            case "--":
                words.append(contentsOf: arguments[(i + 1)...])
                i = arguments.count
                continue
            case "--socket": socket = try value()
            case "-s", "--session": session = try value()
            case "-w", "--window": window = try value()
            case "-b", "--block": block = try value()
            case "-e", "--eval": code = try value()
            case "--args":
                var merged = args ?? [:]
                for (k, v) in try readArgs(try value(), stdinData: stdinData) { merged[k] = v }
                args = merged
            case "--for": durationValue = try duration(try value())
            case "--before": before = try value()
            case "--after": after = try value()
            case "--index":
                guard let parsed = Int(try value()), parsed >= 1 else {
                    throw LocalControlFailure("--index counts from one", code: .badRequest)
                }
                index = parsed
            case "--json": json = true
            case "--all", "-A": all = true
            case "-q", "--quiet": quiet = true
            case "--wrap": wrap = true
            case "--fail-fast": failFast = true
            case "--on", "--off": words.append(token)
            default:
                if token.hasPrefix("--args=") {
                    var merged = args ?? [:]
                    for (k, v) in try readArgs(String(token.dropFirst(7)), stdinData: stdinData) { merged[k] = v }
                    args = merged
                } else if token.hasPrefix("--eval=") {
                    code = String(token.dropFirst(7))
                } else if token.hasPrefix("--for=") {
                    durationValue = try duration(String(token.dropFirst(6)))
                } else if token.hasPrefix("-") && token != "-" {
                    throw LocalControlFailure("Unknown option: " + token, code: .badRequest)
                } else {
                    words.append(token)
                }
            }
            i += 1
        }

        if let value = socket {
            socket = try UnixLineControlClient.filePath(value)
        } else if let rawState = stateDir {
            socket = try FugueStateDirectory.resolve(rawPath: rawState, create: false).appendingPathComponent("control.sock").path
        }

        let inherit = socket == nil || socket == environment[ControlProtocolConstants.socketEnvKey]
        let pane = inherit ? environment[ControlProtocolConstants.paneEnvKey].map { prefixed($0, "block") } : nil
        session = session.map { prefixed($0, "session") }
        window = window.map { prefixed($0, "window") }
        block = block.map { prefixed($0, "block") }
        let placeholder = LocalControlRequest(op: "whoami")

        func make(_ automation: ControlAutomation, json: Bool = json) -> ControlCLIInvocation {
            ControlCLIInvocation(request: placeholder, socket: socket, json: json, automation: automation)
        }

        func sessionArgs(_ extra: [String: ConfigurationValue] = [:]) -> [String: ConfigurationValue] {
            var result = extra
            if let session { result["session_id"] = .string(session) }
            else if let block { result["block_id"] = .string(block) }
            else if let pane { result["block_id"] = .string(pane) }
            return result
        }

        switch verb {
        case "do":
            var spec: ControlScriptSpec
            var pairs = words
            if let code {
                spec = ControlScriptSpec(source: .inline(code))
            } else {
                guard let first = words.first else {
                    throw LocalControlFailure("Use fugue do (ACTION | SCRIPT | -e CODE | -) [KEY=VALUE...]", code: .badRequest)
                }
                pairs = Array(words.dropFirst())
                spec = ControlScriptSpec(source: first == "-" ? .stdin : .file(first))
            }
            var merged = args ?? [:]
            for pair in pairs {
                guard let eq = pair.firstIndex(of: "="), eq > pair.startIndex else {
                    throw LocalControlFailure("Script arguments must be KEY=VALUE or --args JSON", code: .badRequest)
                }
                merged[String(pair[..<eq])] = scriptValue(String(pair[pair.index(after: eq)...]))
            }
            spec.options.args = merged
            spec.options.all = all
            spec.options.duration = durationValue
            spec.options.failFast = failFast
            spec.options.indent = json
            spec.session = session
            spec.block = block ?? (session == nil ? pane : nil)
            return make(.script(spec))

        case "events":
            guard words.isEmpty else {
                throw LocalControlFailure("Use fugue events [-s SESSION | --all] [--json]", code: .badRequest)
            }
            guard !(all && session != nil) else {
                throw LocalControlFailure("Choose -s or --all", code: .badRequest)
            }
            return make(.events(session: session, all: all))

        case "wait":
            guard words.count == 1 else {
                throw LocalControlFailure("Use fugue wait TARGET [--for DURATION] [--json]", code: .badRequest)
            }
            return make(.wait(target: words[0], session: session, duration: durationValue))

        case "api":
            switch sub {
            case "call":
                guard words.count == 2 || words.count == 3 else {
                    throw LocalControlFailure("Use fugue api call METHOD [ARGS]", code: .badRequest)
                }
                var callArgs = words.count == 3 ? try readArgs(words[2], stdinData: stdinData) : [:]
                if let session, callArgs["session_id"] == nil { callArgs["session_id"] = .string(session) }
                return make(.api(method: words[1], args: callArgs, output: .json))
            case "list":
                return make(.apiList(quiet: quiet))
            case "describe":
                guard words.count == 2 else {
                    throw LocalControlFailure("Use fugue api describe METHOD", code: .badRequest)
                }
                return make(.apiDescribe(words[1]))
            default:
                throw LocalControlFailure("Use fugue api call|list|describe", code: .badRequest)
            }

        case "config":
            switch sub {
            case "check":
                guard words.count <= 2 else {
                    throw LocalControlFailure("Use fugue config check [PATH]", code: .badRequest)
                }
                return make(.configCheck(words.count == 2 ? words[1] : nil))
            case "reload":
                guard words.count == 1 else {
                    throw LocalControlFailure("Use fugue config reload [--json]", code: .badRequest)
                }
                return make(.api(method: "server.config_reload", args: [:], output: .configReload))
            default:
                throw LocalControlFailure("Use fugue config check [PATH] or fugue config reload", code: .badRequest)
            }

        case "keymap":
            guard words.isEmpty else {
                throw LocalControlFailure("Use fugue keymap [--json]", code: .badRequest)
            }
            return make(.api(method: "client.keymap", args: [:], output: .keymap))

        case "kill":
            return make(.requests([]), json: json).with(sessions: words.map { prefixed($0, "session") })

        case "send-key":
            let target = block ?? (session == nil && window == nil ? pane : nil)
            let requests = words.map { LocalControlRequest(op: "send-key", block: target, session: session, window: window, text: $0) }
            for request in requests { try request.validate() }
            return make(.requests(requests))

        case "session":
            switch sub {
            case "move":
                guard words.count <= 2 else {
                    throw LocalControlFailure("Use fugue session move [SESSION] (--before S | --after S | --index N)", code: .badRequest)
                }
                guard [before, after, index.map(String.init)].compactMap({ $0 }).count == 1 else {
                    throw LocalControlFailure("Pass exactly one of --before, --after or --index", code: .badRequest)
                }
                let target = words.count == 2
                    ? prefixed(words[1], "session")
                    : session ?? environment[ControlProtocolConstants.sessionEnvKey].map { prefixed($0, "session") }
                return make(.sessionMove(
                    session: target,
                    before: before.map { prefixed($0, "session") },
                    after: after.map { prefixed($0, "session") },
                    index: index
                ))
            default:
                guard words.count >= 2 else {
                    throw LocalControlFailure("Use fugue session kill SESSION...", code: .badRequest)
                }
                return make(.requests([])).with(sessions: words.dropFirst().map { prefixed($0, "session") })
            }

        case "window":
            switch sub {
            case "inspect":
                guard words.count <= 2 else {
                    throw LocalControlFailure("Use fugue window inspect [WINDOW]", code: .badRequest)
                }
                return make(.windowInspect(window: words.count == 2 ? prefixed(words[1], "window") : window, session: session))
            case "focus":
                guard words.count <= 2 else {
                    throw LocalControlFailure("Use fugue window focus [WINDOW|next|prev]", code: .badRequest)
                }
                let target = words.count == 2 ? words[1] : window
                if target == "next" || target == "prev" || target == "previous" {
                    var callArgs = sessionArgs()
                    if wrap { callArgs["wrap"] = .bool(true) }
                    return make(.api(method: target == "next" ? "session.focus_next_window" : "session.focus_previous_window", args: callArgs, output: .quiet))
                }
                if let target {
                    return make(.api(method: "session.focus_window", args: sessionArgs(["window_id": .string(prefixed(target, "window"))]), output: .quiet))
                }
                return make(.windowInspect(window: nil, session: session), json: false).focusing()
            case "move":
                guard words.count <= 2 else {
                    throw LocalControlFailure("Use fugue window move [WINDOW] (--before W | --after W | --index N)", code: .badRequest)
                }
                guard [before, after, index.map(String.init)].compactMap({ $0 }).count == 1 else {
                    throw LocalControlFailure("Pass exactly one of --before, --after or --index", code: .badRequest)
                }
                return make(.windowMove(
                    window: words.count == 2 ? prefixed(words[1], "window") : window,
                    session: session,
                    before: before.map { prefixed($0, "window") },
                    after: after.map { prefixed($0, "window") },
                    index: index
                ))
            default:
                return nil
            }

        case "block":
            switch sub {
            case "focus":
                guard words.count <= 2 else {
                    throw LocalControlFailure("Use fugue block focus [BLOCK]", code: .badRequest)
                }
                guard let target = words.count == 2 ? prefixed(words[1], "block") : block ?? pane else {
                    throw LocalControlFailure("Pass a block", code: .badRequest)
                }
                return make(.api(method: "session.focus_block", args: ["block_id": .string(target)], output: .quiet))
            case "rename":
                guard words.count == 2 || words.count == 3, let newLabel = words.last else {
                    throw LocalControlFailure("Use fugue block rename [BLOCK] LABEL", code: .badRequest)
                }
                guard let target = words.count == 3 ? prefixed(words[1], "block") : block ?? pane else {
                    throw LocalControlFailure("Pass a block", code: .badRequest)
                }
                return make(.api(method: "session.set_block_label", args: ["block_id": .string(target), "label": .string(newLabel)], output: .quiet))
            case "call":
                guard words.count == 2 || words.count == 3 else {
                    throw LocalControlFailure("Use fugue block call METHOD [ARGS]", code: .badRequest)
                }
                guard let target = block ?? pane else {
                    throw LocalControlFailure("Pass --block BLOCK", code: .badRequest)
                }
                var callArgs = words.count == 3 ? try readArgs(words[2], stdinData: stdinData) : [:]
                callArgs["block_id"] = .string(target)
                let method = words[1].contains(".") ? words[1] : ControlProtocolConstants.terminalCreator + "." + words[1]
                return make(.api(method: method, args: callArgs, output: .json))
            case "types":
                return make(.blockTypes)
            default:
                throw LocalControlFailure("Fugue can't stream raw block data; use fugue events -s SESSION --json or fugue capture", code: .badRequest)
            }

        default:
            return nil
        }
    }

    public static func parse(
        _ rawArguments: [String],
        environment: [String: String],
        stdinData: (() -> Data)? = nil
    ) throws -> ControlCLIInvocation {
        let (stateDirFlag, parsedArguments) = try FugueStateDirectory.extractFlag(from: rawArguments)
        var arguments = parsedArguments
        if arguments.first == "block", arguments.count > 1,
           ["send", "send-key", "capture", "zoom", "move", "swap"].contains(arguments[1]) {
            arguments.remove(at: 0)
            if arguments[0] == "zoom", arguments.count > 1, !arguments[1].hasPrefix("-") {
                arguments.insert("--block", at: 1)
            }
        }
        if arguments.first == "session", arguments.count > 1,
           arguments[1] == "ls" || arguments[1] == "list" {
            arguments.removeFirst()
        }
        var socketFlag: String?
        if let index = arguments.firstIndex(of: "--socket"),
           arguments.indices.contains(index + 1),
           !arguments.prefix(index).contains("--") {
            socketFlag = arguments[index + 1]
        }
        if let automation = try parseAutomation(
            arguments,
            socket: socketFlag,
            stateDir: stateDirFlag,
            environment: environment,
            stdinData: stdinData
        ) {
            return automation
        }
        guard let rawVerb = arguments.first else {
            throw LocalControlFailure(help)
        }
        let verb = (rawVerb == "--version" || rawVerb == "-V") ? "version" : rawVerb
        if verb == "feishu" {
            return try parseFeishuCommand(
                arguments,
                socket: socketFlag,
                stateDir: stateDirFlag,
                environment: environment,
                stdinData: stdinData
            )
        }
        var renameLabel: String?
        var words: [String] = []
        var command: [String]?
        var socket: String?, session: String?, window: String?, block: String?, target: String?
        var cwd: String?, label: String?, direction: String?, ratio: Int?, amount: Double?, tabIndex: Int?
        var enabled: Bool?, focus: Bool?, actionName: String?, actionArgs: [String: ConfigurationValue]?
        var json = false, trim = false, enter = false
        var feishuChat: String?
        var noFeishuRoute = false
        var index = 1

        func value() throws -> String {
            index += 1
            guard arguments.indices.contains(index) else {
                throw LocalControlFailure("An option is missing its value", code: .badRequest)
            }
            return arguments[index]
        }

        while index < arguments.count {
            let token = arguments[index]
            switch token {
            case "--":
                if ["run", "new", "split"].contains(verb) || (verb == "window" && words.first == "new") {
                    command = Array(arguments.dropFirst(index + 1))
                } else {
                    words.append(contentsOf: arguments.dropFirst(index + 1))
                }
                index = arguments.count
                continue
            case "--socket": socket = try value()
            case "-s", "--session": session = try value()
            case "-w", "--window": window = try value()
            case "-b", "--block": block = try value()
            case "-c", "--cwd": cwd = try value()
            case "--label": label = try value()
            case "--feishu-chat":
                guard feishuChat == nil else {
                    throw LocalControlFailure("Specify --feishu-chat once", code: .badRequest)
                }
                let raw = try value().trimmingCharacters(in: .whitespacesAndNewlines)
                guard !raw.isEmpty else {
                    throw LocalControlFailure("--feishu-chat needs a group chat ID (oc_...)", code: .badRequest)
                }
                feishuChat = raw
            case "--no-feishu-route":
                noFeishuRoute = true
            case "--split": direction = try value()
            case "--ratio":
                let raw = try value()
                guard let parsed = Int(raw), (1...99).contains(parsed) else {
                    throw LocalControlFailure("Ratio must be an integer between 1 and 99", code: .badRequest)
                }
                ratio = parsed
            case "--no-focus": focus = false
            case "--args":
                let raw = try value()
                guard let decoded = try? readArgs(raw, stdinData: stdinData) else {
                    throw LocalControlFailure("--args must be a JSON object, @FILE or -", code: .badRequest)
                }
                var merged = actionArgs ?? [:]
                for (k, v) in decoded { merged[k] = v }
                actionArgs = merged
            case "--json": json = true
            case "--trim": trim = true
            case "--enter": enter = true
            case "--on":
                guard enabled == nil else { throw LocalControlFailure("Choose --on or --off", code: .badRequest) }
                enabled = true
            case "--off":
                guard enabled == nil else { throw LocalControlFailure("Choose --on or --off", code: .badRequest) }
                enabled = false
            default:
                if let flag = try parseFlagBool(token, prefix: "--focus") {
                    focus = flag
                } else if token == "-1", verb == "focus" {
                    words.append(token)
                } else {
                    guard !token.hasPrefix("-") || token == "-" else {
                        throw LocalControlFailure("Unknown option: " + token, code: .badRequest)
                    }
                    words.append(token)
                }
            }
            index += 1
        }

        if let value = socket {
            socket = try UnixLineControlClient.filePath(value)
        } else if let rawState = stateDirFlag {
            let dir = try FugueStateDirectory.resolve(rawPath: rawState, create: false)
            socket = dir.appendingPathComponent("control.sock").path
        }

        let operation: String
        var listing = "sessions"
        switch verb {
        case "version":
            operation = "version"
        case "ls", "list":
            operation = "list"
            listing = "sessions"
        case "window":
            guard let sub = words.first else {
                throw LocalControlFailure("Use fugue window ls|new|rename|close", code: .badRequest)
            }
            switch sub {
            case "ls", "list":
                guard words.count == 1 else { throw LocalControlFailure("Use fugue window ls", code: .badRequest) }
                operation = "list"
                listing = "windows"
                words = []
            case "new":
                guard words.count <= 2 else {
                    throw LocalControlFailure("Use fugue window new [LABEL] [--feishu-chat CHAT_ID | --no-feishu-route] [-- COMMAND...]", code: .badRequest)
                }
                if words.count == 2 {
                    guard label == nil else { throw LocalControlFailure("Specify window label once", code: .badRequest) }
                    label = words[1]
                }
                operation = "new"
                words = []
            case "rename":
                guard words.count == 2 || words.count == 3, let newLabel = words.last else {
                    throw LocalControlFailure("Use fugue window rename [ID] LABEL", code: .badRequest)
                }
                operation = "window-rename"
                renameLabel = newLabel
                if words.count == 3 {
                    guard window == nil, block == nil else {
                        throw LocalControlFailure("Choose one window target", code: .badRequest)
                    }
                    window = words[1]
                }
                words = []
            case "close":
                guard words.count == 1 || words.count == 2 else {
                    throw LocalControlFailure("Use fugue window close [ID]", code: .badRequest)
                }
                operation = "window-close"
                if words.count == 2 {
                    guard window == nil, block == nil else {
                        throw LocalControlFailure("Choose one window target", code: .badRequest)
                    }
                    window = words[1]
                }
                words = []
            default:
                throw LocalControlFailure("Use fugue window ls|new|rename|close", code: .badRequest)
            }
        case "block":
            guard let sub = words.first else {
                throw LocalControlFailure("Use fugue block ls|inspect|close", code: .badRequest)
            }
            switch sub {
            case "ls", "list":
                guard words.count == 1 else { throw LocalControlFailure("Use fugue block ls", code: .badRequest) }
                operation = "list"
                listing = "blocks"
                words = []
            case "inspect":
                guard words.count == 1 || words.count == 2 else {
                    throw LocalControlFailure("Use fugue block inspect [ID]", code: .badRequest)
                }
                operation = "block-inspect"
                if words.count == 2 {
                    guard block == nil else { throw LocalControlFailure("Choose one block target", code: .badRequest) }
                    block = words[1]
                }
                words = []
            case "close", "kill":
                guard words.count == 1 || words.count == 2 else {
                    throw LocalControlFailure("Use fugue block close [ID]", code: .badRequest)
                }
                operation = "kill"
                if words.count == 2 {
                    guard block == nil else { throw LocalControlFailure("Choose one block target", code: .badRequest) }
                    block = words[1]
                }
                words = []
            default:
                throw LocalControlFailure("Use fugue block ls|inspect|close", code: .badRequest)
            }
        case "session":
            listing = "sessions"
            if words.count == 2, words[0] == "inspect", session == nil {
                operation = "inspect"
                session = words[1]
            } else if words.first == "rename", words.count == 2 || words.count == 3, let newLabel = words.last {
                operation = "rename"
                renameLabel = newLabel
                if words.count == 3 {
                    guard session == nil, window == nil, block == nil else {
                        throw LocalControlFailure("Choose one session target", code: .badRequest)
                    }
                    session = words[1]
                }
            } else {
                throw LocalControlFailure("Use fugue session inspect ID or session rename [ID] LABEL", code: .badRequest)
            }
            words = []
        case "run":
            guard command?.isEmpty == false else {
                throw LocalControlFailure("Use fugue run -- EXECUTABLE ARGUMENT...", code: .badRequest)
            }
            operation = "new"
        case "new":
            operation = "new"
        case "split":
            operation = "split"
            if words.count == 1 {
                guard direction == nil else {
                    throw LocalControlFailure("Specify split direction once", code: .badRequest)
                }
                direction = words[0]
                words = []
            }
        case "move":
            words = words.map { $0 == "above" ? "up" : $0 == "below" ? "down" : $0 }
            if words.count == 2, block == nil,
               let pane = environment[ControlProtocolConstants.paneEnvKey],
               socket == nil || socket == environment[ControlProtocolConstants.socketEnvKey] {
                words.insert(pane, at: 0)
            }
            guard words.count == 3, block == nil else {
                throw LocalControlFailure("Use fugue move [BLOCK] DIRECTION ANCHOR", code: .badRequest)
            }
            operation = "move"
            block = words[0]
            direction = words[1]
            target = words[2]
            words = []
        case "swap":
            guard words.count == 2, block == nil else {
                throw LocalControlFailure("Use fugue swap BLOCK_A BLOCK_B", code: .badRequest)
            }
            operation = "swap"
            block = words[0]
            target = words[1]
            words = []
        case "resize":
            operation = "resize"
            if words.count == 1 {
                direction = words[0]
                words = []
            } else if words.count == 2 {
                if ControlDirection(rawValue: words[0]) != nil {
                    direction = words[0]
                    guard let parsed = Double(words[1]), parsed.isFinite else {
                        throw LocalControlFailure("Resize amount must be a number", code: .badRequest)
                    }
                    amount = parsed
                } else {
                    guard block == nil else { throw LocalControlFailure("Choose one block target", code: .badRequest) }
                    block = words[0]
                    direction = words[1]
                }
                words = []
            } else if words.count == 3 {
                guard block == nil else { throw LocalControlFailure("Choose one block target", code: .badRequest) }
                block = words[0]
                direction = words[1]
                guard let parsed = Double(words[2]), parsed.isFinite else {
                    throw LocalControlFailure("Resize amount must be a number", code: .badRequest)
                }
                amount = parsed
                words = []
            } else {
                throw LocalControlFailure("Use fugue resize [BLOCK] DIRECTION [AMOUNT]", code: .badRequest)
            }
        case "focus":
            operation = "focus"
            if words.count == 1 {
                let raw = words[0]
                words = []
                if raw.hasPrefix("window:") {
                    guard window == nil, block == nil else { throw LocalControlFailure("Choose one focus target", code: .badRequest) }
                    window = raw
                } else if raw.hasPrefix("block:") {
                    guard block == nil, window == nil else { throw LocalControlFailure("Choose one focus target", code: .badRequest) }
                    block = raw
                } else if let idx = Int(raw), (idx == -1 || (1...999).contains(idx)) {
                    guard block == nil, window == nil else { throw LocalControlFailure("Choose one focus target", code: .badRequest) }
                    tabIndex = idx
                } else {
                    guard block == nil, window == nil else { throw LocalControlFailure("Choose one focus target", code: .badRequest) }
                    block = raw
                }
            }
        case "actions":
            operation = "actions"
        case "do":
            guard let first = words.first, !first.isEmpty else {
                throw LocalControlFailure("Use fugue do ACTION [KEY=VALUE...] [--args JSON]", code: .badRequest)
            }
            operation = "do"
            actionName = first
            var merged = actionArgs ?? [:]
            for pair in words.dropFirst() {
                guard let eq = pair.firstIndex(of: "="), eq > pair.startIndex else {
                    throw LocalControlFailure("Arguments to fugue do must be KEY=VALUE or --args JSON", code: .badRequest)
                }
                let key = String(pair[..<eq])
                let rawVal = String(pair[pair.index(after: eq)...])
                merged[key] = parseAssignmentValue(rawVal)
            }
            if !merged.isEmpty || actionArgs != nil { actionArgs = merged }
            words = []
        case "web":
            operation = "web"
            if let sub = words.first {
                guard words.count == 1, ["url", "qr", "status", "rotate", "on", "off"].contains(sub.lowercased()) else {
                    throw LocalControlFailure("Use fugue web [url|qr|status|rotate|on|off] [-b BLOCK] [--json]", code: .badRequest)
                }
                actionName = sub.lowercased()
                words = []
            } else {
                actionName = "url"
            }
        case "whoami", "capture", "send", "send-key", "zoom", "kill":
            operation = verb
        default:
            throw LocalControlFailure("Unknown command: " + verb + "\n" + help, code: .badRequest)
        }

        let skipInheritedPane = Set(["list", "inspect", "version", "actions", "move", "swap", "web"]).contains(operation) || tabIndex != nil
        if !skipInheritedPane, block == nil, session == nil, window == nil,
           (socket == nil || socket == environment[ControlProtocolConstants.socketEnvKey]) {
            block = environment[ControlProtocolConstants.paneEnvKey]
        }

        let text: String?
        if operation == "rename" || operation == "window-rename" {
            text = renameLabel
        } else if operation == "send" || operation == "send-key" {
            if operation == "send", words.isEmpty {
                if let stdinData {
                    words = [String(decoding: stdinData(), as: UTF8.self)]
                } else if isatty(STDIN_FILENO) == 0 {
                    words = [String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)]
                }
            }
            guard words.count == 1 else {
                throw LocalControlFailure("Pass exactly one text/key argument, quoted when it contains spaces", code: .badRequest)
            }
            // Keep text and Return separate (aligned with Ghostty `input text` + `send key "enter"`):
            // `send` uses paste encoding, so appending `\r` would land inside a bracketed paste.
            text = words[0]
        } else {
            guard words.isEmpty else {
                throw LocalControlFailure("Unexpected positional arguments", code: .badRequest)
            }
            text = nil
        }

        guard !enter || operation == "send",
              !trim || operation == "capture",
              enabled == nil || operation == "zoom",
              direction == nil || ["split", "move", "resize"].contains(operation),
              cwd == nil || ["new", "split"].contains(operation),
              label == nil || operation == "new",
              ratio == nil || ["split", "move"].contains(operation),
              focus == nil || ["new", "split", "move"].contains(operation),
              actionArgs == nil || operation == "do",
              feishuChat == nil || operation == "new",
              !noFeishuRoute || operation == "new" else {
            throw LocalControlFailure("An option does not apply to this command", code: .badRequest)
        }
        if feishuChat != nil && noFeishuRoute {
            throw LocalControlFailure("Choose either --feishu-chat or --no-feishu-route", code: .badRequest)
        }
        if let feishuChat {
            actionArgs = [LocalControlRequest.newFeishuChatArgument: .string(feishuChat)]
        } else if noFeishuRoute {
            actionArgs = [LocalControlRequest.newNoFeishuRouteArgument: .bool(true)]
        }

        let request = LocalControlRequest(
            op: operation,
            block: block,
            target: target,
            session: session,
            window: window,
            index: tabIndex,
            text: text,
            label: label,
            command: command,
            cwd: cwd,
            direction: direction,
            ratio: ratio,
            amount: amount,
            enabled: enabled,
            focus: focus,
            action: actionName,
            args: actionArgs
        )
        try request.validate()
        return ControlCLIInvocation(
            request: request,
            socket: socket,
            json: json,
            trim: trim,
            enter: enter && operation == "send",
            listing: listing
        )
    }

    // MARK: - Feishu CLI Parser

    private static let maxSchedulePromptBytes = 256 * 1024
    private static let maxSchedulePreconditionBytes = 64 * 1024
    private static let maxFeishuContentFileBytes = 256 * 1024

    private static let feishuScheduleHelp = """
    Usage: fugue feishu schedule <subcommand> [OPTIONS]

      ls [--json]
      add (--cron EXPR | --at ISO | --every MINUTES) (--prompt TEXT | --prompt-file PATH)
          [--tz IANA] [--name NAME] [--cal ID] [--day workday|restday]
          [--agent claude|codex|traex|agy|cursor] [--agent-command CMD]
          [--model ID] [--effort LEVEL] [--cwd PATH] [--mode launch|notify | --notify]
          [--target dm|inherit|oc_xxx] [--title TEMPLATE]
          [--precondition SCRIPT | --precondition-file PATH] [--precondition-enabled true|false]
          [--silent | --no-silent] [--missed-alert true|false] [--tab-idle-close-hours N|default] [--json]
      update ID_OR_NAME [OPTIONS]
          [--name NAME] [--cron EXPR | --at ISO | --every MINUTES] [--tz IANA]
          [--cal ID|none] [--day workday|restday]
          [--agent AGENT] [--agent-command CMD|''] [--model ID|''] [--effort LEVEL|''] [--cwd PATH]
          [--prompt TEXT | --prompt-file PATH] [--mode launch|notify | --notify]
          [--target dm|inherit|oc_xxx] [--title TEMPLATE|'']
          [--precondition SCRIPT | --precondition-file PATH | --no-precondition]
          [--precondition-enabled true|false]
          [--silent | --no-silent] [--missed-alert true|false] [--tab-idle-close-hours N|default] [--json]
      show ID_OR_NAME [--json]
      defaults [--target dm|oc_xxx] [--title TEMPLATE] [--time-zone IANA|system]
               [--tab-idle-close-hours N] [--max-run-hours N] [--failure-alert-threshold N]
               [--dedicated-workspace on|off] [--workspace-name NAME] [--json]
      run ID_OR_NAME [--skip-precondition] [--json]
      pause ID_OR_NAME [--json]
      resume ID_OR_NAME [--json]
      delete ID_OR_NAME [--json]
      runs [ID] [--limit N] [--json]
      calendars [--date YYYY-MM-DD] [--refresh] [--json]

    --agent-command starts the agent with a command of your own instead of its usual name: an alias, a function or a
    script, with its own arguments if it has any (--agent-command 'claude-work --profile team'). Your shell runs it,
    with the model, the effort and the prompt added after it. --agent still says which agent it is; another --agent
    clears it.
    """

    private static func parseFeishuCommand(
        _ arguments: [String],
        socket rawSocket: String?,
        stateDir stateDirFlag: String?,
        environment: [String: String],
        stdinData: (() -> Data)?
    ) throws -> ControlCLIInvocation {
        if let firstSub = arguments.dropFirst().first?.lowercased() {
            if firstSub == "schedule" || firstSub == "schedules" {
                return try parseFeishuSchedule(
                    Array(arguments.dropFirst()),
                    socket: rawSocket,
                    stateDir: stateDirFlag
                )
            }
            if firstSub == "auth" {
                return try parseFeishuAuthCommand(
                    arguments,
                    socket: rawSocket,
                    stateDir: stateDirFlag
                )
            }
        }

        var personal = false, post = false, thread = false, dryRun = false
        var wait = false, force = false, card = false
        var timeout: Int?
        var targetCount = 0
        func invalid(_ message: String) -> LocalControlFailure { LocalControlFailure(message, code: .badRequest) }
        var socket = rawSocket
        var block: String?
        var json = false
        var title: String?
        var mode: String?
        var chatID: String?
        var openID: String?
        var replyTo: String?
        var dm = false, importStdin = false
        var query: String?
        var limit: Int?
        var topLevel = false
        var noQuote = false
        var clearRoute = false
        var contentFile: String?
        var mentions: [String] = []
        var images: [String] = []
        var files: [String] = []
        var words: [String] = []

        var i = 1
        func value(inline: String? = nil) throws -> String {
            if let inline { return inline }
            i += 1
            guard arguments.indices.contains(i) else {
                throw LocalControlFailure("An option is missing its value", code: .badRequest)
            }
            return arguments[i]
        }

        while i < arguments.count {
            let token = arguments[i]
            if token == "--" {
                words.append(contentsOf: arguments.dropFirst(i + 1))
                i = arguments.count
                continue
            }
            let flagName: String
            let inlineVal: String?
            if token.hasPrefix("--"), let eq = token.firstIndex(of: "=") {
                flagName = String(token[..<eq])
                inlineVal = String(token[token.index(after: eq)...])
            } else {
                flagName = token
                inlineVal = nil
            }
            if ["--chat", "--open-id", "--reply-to"].contains(flagName) { targetCount += 1 }
            switch flagName {
            case "--query": query = try value(inline: inlineVal)
            case "--limit":
                guard let n = Int(try value(inline: inlineVal)), (1...100).contains(n) else {
                    throw invalid("--limit needs a number from 1 to 100")
                }
                limit = n
            case "--dm", "--import-stdin":
                guard inlineVal == nil else { throw invalid(flagName + " does not take a value") }
                if flagName == "--dm" { dm = true } else { importStdin = true }
            case "--as-user", "--post", "--reply-in-thread", "--dry-run", "--wait", "--force":
                guard inlineVal == nil else { throw invalid(flagName + " does not take a value") }
                switch flagName {
                case "--as-user": personal = true
                case "--post": post = true
                case "--reply-in-thread": thread = true
                case "--dry-run": dryRun = true
                case "--wait": wait = true
                default: force = true
                }
            case "--timeout":
                guard let seconds = Int(try value(inline: inlineVal)), (1...600).contains(seconds) else {
                    throw invalid("--timeout needs 1 to 600 seconds")
                }
                timeout = seconds
            case "--socket": socket = try value(inline: inlineVal)
            case "-b", "--block": block = try value(inline: inlineVal)
            case "--json":
                guard inlineVal == nil else {
                    throw LocalControlFailure("--json does not take a value", code: .badRequest)
                }
                json = true
            case "--title": title = try value(inline: inlineVal)
            case "--card":
                guard inlineVal == nil else {
                    throw LocalControlFailure("--card does not take a value", code: .badRequest)
                }
                card = true
                mode = "card"
            case "--text":
                guard inlineVal == nil else {
                    throw LocalControlFailure("--text does not take a value", code: .badRequest)
                }
                mode = "text"
            case "--chat": chatID = try value(inline: inlineVal)
            case "--open-id": openID = try value(inline: inlineVal)
            case "--reply-to": replyTo = try value(inline: inlineVal)
            case "--top-level":
                guard inlineVal == nil else {
                    throw LocalControlFailure("--top-level does not take a value", code: .badRequest)
                }
                topLevel = true
            case "--no-quote":
                guard inlineVal == nil else {
                    throw LocalControlFailure("--no-quote does not take a value", code: .badRequest)
                }
                noQuote = true
            case "--clear":
                guard inlineVal == nil else {
                    throw LocalControlFailure("--clear does not take a value", code: .badRequest)
                }
                clearRoute = true
            case "--content-file":
                guard contentFile == nil else {
                    throw LocalControlFailure("--content-file may only be specified once", code: .badRequest)
                }
                contentFile = try value(inline: inlineVal)
            case "--mention": mentions.append(try value(inline: inlineVal))
            case "--image": images.append(resolveRelativePath(try value(inline: inlineVal)))
            case "--file": files.append(resolveRelativePath(try value(inline: inlineVal)))
            default:
                guard !token.hasPrefix("-") || token == "-" else {
                    throw LocalControlFailure("Unknown feishu option: " + token, code: .badRequest)
                }
                words.append(token)
            }
            i += 1
        }

        if let value = socket {
            socket = try UnixLineControlClient.filePath(value)
        } else if let rawState = stateDirFlag {
            let dir = try FugueStateDirectory.resolve(rawPath: rawState, create: false)
            socket = dir.appendingPathComponent("control.sock").path
        }

        if block == nil, (socket == nil || socket == environment[ControlProtocolConstants.socketEnvKey]) {
            block = environment[ControlProtocolConstants.paneEnvKey]
        }

        var sub = (words.first ?? "status").lowercased()
        let rest = Array(words.dropFirst())
        guard ["status", "chats", "send", "title", "route", "user-send"].contains(sub) else {
            throw LocalControlFailure("Use fugue feishu status|chats|send|title|route|auth|schedule [OPTIONS]", code: .badRequest)
        }
        guard !clearRoute || sub == "route" else {
            throw LocalControlFailure("--clear is only valid with fugue feishu route", code: .badRequest)
        }

        let hasSendOnlyOptions = title != nil
            || mode != nil
            || chatID != nil
            || openID != nil
            || replyTo != nil
            || topLevel
            || noQuote
            || contentFile != nil
            || !mentions.isEmpty
            || !images.isEmpty
            || !files.isEmpty

        var payloadArgs: [String: ConfigurationValue] = [:]
        if !personal && arguments.prefix(while: { $0 != "--" }).contains("--as-user") {
            throw invalid("--as-user cannot be an option value. Use -- before literal message text.")
        }
        if (dm || importStdin) && (sub != "user-send" || rest != ["auth", "login"] || dm && importStdin) {
            throw invalid("Use --dm or --import-stdin only with user-send auth login.")
        }
        if (query != nil || limit != nil) && (sub != "user-send" || rest != ["targets"]) {
            throw invalid("Use --query and --limit only with user-send targets.")
        }
        guard personal || !(post || thread || dryRun), !personal || sub == "send", !(dryRun && wait),
              timeout == nil || wait, sub == "user-send" || (!force && (!wait || personal)) else {
            throw invalid("Use --as-user with send, --wait with send or status, and --timeout only with --wait.")
        }
        if wait {
            payloadArgs["wait"] = .bool(true)
            payloadArgs["timeout"] = .number(Double(timeout ?? 300))
        }
        if sub == "user-send" {
            guard !hasSendOnlyOptions else { throw invalid("Send options require feishu send --as-user.") }
            var action: String
            if rest == ["targets"] {
                action = "targets"
                if let query { payloadArgs["query"] = .string(query) }
                if let limit { payloadArgs["limit"] = .number(Double(limit)) }
            } else if rest == ["ls"] {
                action = "ls"
            } else if rest.count == 2, ["status", "cancel"].contains(rest[0]), !rest[1].isEmpty {
                action = rest[0]
                payloadArgs["ticket_id"] = .string(rest[1])
            } else if rest.count == 2, rest[0] == "auth", ["status", "login", "refresh", "revoke"].contains(rest[1]) {
                action = "auth_" + rest[1]
            } else {
                throw invalid("Use user-send status ID|ls|targets|cancel ID|auth status|login|refresh|revoke.")
            }
            guard !wait || action == "status", !force || action == "auth_login" else {
                throw invalid("Only status takes --wait and only auth login takes --force.")
            }
            if action == "auth_login" {
                if let origin = environment[ControlProtocolConstants.paneEnvKey], !origin.isEmpty, origin != block {
                    payloadArgs["origin_block"] = .string(origin)
                }
                if dm { payloadArgs["deliver_dm"] = .bool(true) }
                if importStdin {
                    guard stdinData != nil || isatty(STDIN_FILENO) == 0 else {
                        throw invalid("Pipe a UTF-8 credential to --import-stdin.")
                    }
                    let data = stdinData?() ?? FileHandle.standardInput.readDataToEndOfFile()
                    guard var credential = String(data: data, encoding: .utf8) else {
                        throw invalid("Pipe a UTF-8 credential to --import-stdin.")
                    }
                    while let last = credential.last, last.isNewline { credential.removeLast() }
                    guard !credential.trimmingCharacters(in: .whitespaces).isEmpty, credential.utf8.count <= 65536,
                          credential.rangeOfCharacter(from: .controlCharacters) == nil else {
                        throw invalid("Provide a single credential on standard input.")
                    }
                    action = "auth_import"
                    payloadArgs["credential"] = .string(credential)
                }
            }
            if force { payloadArgs["force"] = .bool(true) }
            payloadArgs["action"] = .string(action)
            sub = "user_send"
        } else if sub == "send" {
            if personal {
                func valid(_ id: String?, _ prefix: String) -> Bool {
                    guard let id else { return false }
                    if (6...25).contains(id.utf8.count), id.first != "0", id.utf8.allSatisfy({ (48...57).contains($0) }) { return true }
                    guard id.hasPrefix(prefix), id.count > prefix.count, id.utf8.count <= 128 else { return false }
                    return id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
                }
                guard targetCount == 1, valid(chatID, "oc_") || valid(openID, "ou_") || valid(replyTo, "om_"),
                      !thread || replyTo != nil else {
                    throw invalid("Use exactly one matching OpenAPI ID or numeric provider ID with --chat, --open-id or --reply-to.")
                }
                guard !card, !topLevel, !noQuote, images.isEmpty, files.isEmpty, mentions.isEmpty, !(post && mode == "text") else {
                    throw invalid("--as-user supports only --text or --post with one explicit target.")
                }
                mode = post || title != nil ? "post" : "text"
                sub = "user_send"
                payloadArgs["action"] = .string("send")
                payloadArgs["as_user"] = .bool(true)
                if let origin = environment[ControlProtocolConstants.paneEnvKey], !origin.isEmpty, origin != block {
                    payloadArgs["origin_block"] = .string(origin)
                }
                if thread { payloadArgs["reply_in_thread"] = .bool(true) }
                if dryRun { payloadArgs["dry_run"] = .bool(true) }
            }
            var bodyText: String
            if let contentFile {
                guard rest.isEmpty else {
                    throw LocalControlFailure("--content-file and positional TEXT are mutually exclusive", code: .badRequest)
                }
                bodyText = try readUTF8TextFile(
                    at: contentFile,
                    flag: "--content-file",
                    maxBytes: maxFeishuContentFileBytes
                )
                if bodyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    throw LocalControlFailure("--content-file '\(contentFile)' is empty", code: .badRequest)
                }
            } else {
                bodyText = rest.joined(separator: " ")
                if bodyText.isEmpty && images.isEmpty && files.isEmpty && title == nil {
                    if let stdinData {
                        bodyText = String(decoding: stdinData(), as: UTF8.self)
                    } else if isatty(STDIN_FILENO) == 0 {
                        bodyText = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
                    }
                } else if bodyText == "-" {
                    if let stdinData {
                        bodyText = String(decoding: stdinData(), as: UTF8.self)
                    } else {
                        bodyText = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
                    }
                }
            }
            if personal && bodyText.utf8.count + (title?.utf8.count ?? 0) > 8_000 {
                throw LocalControlFailure("Split the message into parts of at most 8,000 UTF-8 bytes including the title.",
                                          code: .badRequest, details: ["status": .string("error"), "reason": .string("payload_too_large")])
            }
            if personal && bodyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw invalid("Provide personal message text within 8,000 UTF-8 bytes including the title.")
            }
            if !bodyText.isEmpty { payloadArgs["text"] = .string(bodyText) }
            if let title, !title.isEmpty { payloadArgs["title"] = .string(title) }
            if let mode { payloadArgs["mode"] = .string(mode) }
            if let chatID, !chatID.isEmpty { payloadArgs["chat_id"] = .string(chatID) }
            if let openID, !openID.isEmpty { payloadArgs["open_id"] = .string(openID) }
            if let replyTo, !replyTo.isEmpty { payloadArgs["reply_to"] = .string(replyTo) }
            if topLevel { payloadArgs["top_level"] = .bool(true) }
            if noQuote { payloadArgs["no_quote"] = .bool(true) }
            if !mentions.isEmpty { payloadArgs["mentions"] = .array(mentions.map(ConfigurationValue.string)) }
            if !images.isEmpty { payloadArgs["images"] = .array(images.map(ConfigurationValue.string)) }
            if !files.isEmpty { payloadArgs["files"] = .array(files.map(ConfigurationValue.string)) }
            guard payloadArgs["text"] != nil || payloadArgs["title"] != nil || !images.isEmpty || !files.isEmpty else {
                throw LocalControlFailure("Use fugue feishu send [TEXT | --content-file PATH] [--image PATH] [--file PATH] [OPTIONS]", code: .badRequest)
            }
        } else if sub == "route" {
            let routeChat = chatID?.trimmingCharacters(in: .whitespacesAndNewlines)
            let hasOtherSendOptions = title != nil
                || mode != nil
                || openID != nil
                || replyTo != nil
                || topLevel
                || noQuote
                || contentFile != nil
                || !mentions.isEmpty
                || !images.isEmpty
                || !files.isEmpty
            guard !hasOtherSendOptions, rest.isEmpty else {
                throw LocalControlFailure("Use fugue feishu route [--chat CHAT_ID | --clear] [-b BLOCK] [--json]", code: .badRequest)
            }
            if chatID != nil, routeChat?.isEmpty != false {
                throw LocalControlFailure("--chat needs a group chat ID (oc_...)", code: .badRequest)
            }
            guard !(clearRoute && routeChat != nil) else {
                throw LocalControlFailure("Choose --chat or --clear, not both", code: .badRequest)
            }
            if let routeChat { payloadArgs["chat_id"] = .string(routeChat) }
            if clearRoute { payloadArgs["clear"] = .bool(true) }
        } else if sub == "title" {
            guard !hasSendOnlyOptions else {
                throw LocalControlFailure("Send options cannot be used with fugue feishu title", code: .badRequest)
            }
            let titleText = rest.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !titleText.isEmpty else {
                throw LocalControlFailure("Use fugue feishu title TEXT [-b BLOCK] [--json]", code: .badRequest)
            }
            payloadArgs["title"] = .string(titleText)
        } else {
            guard !hasSendOnlyOptions else {
                throw LocalControlFailure("Send options are only valid with fugue feishu send", code: .badRequest)
            }
            guard rest.isEmpty else {
                throw LocalControlFailure("Unexpected positional arguments for fugue feishu \(sub)", code: .badRequest)
            }
        }

        let request = LocalControlRequest(
            op: "feishu",
            block: block,
            action: sub,
            args: payloadArgs.isEmpty ? nil : payloadArgs
        )
        try request.validate()
        return ControlCLIInvocation(request: request, socket: socket, json: json)
    }

    private static func parseFeishuAuthCommand(
        _ arguments: [String],
        socket rawSocket: String?,
        stateDir stateDirFlag: String?
    ) throws -> ControlCLIInvocation {
        var socket = rawSocket
        var json = false
        var scopeParts: [String] = []
        var openID: String?
        var force = false
        var words: [String] = []

        var i = 1
        func value() throws -> String {
            i += 1
            guard arguments.indices.contains(i) else {
                throw LocalControlFailure("An option is missing its value", code: .badRequest)
            }
            return arguments[i]
        }

        while i < arguments.count {
            let token = arguments[i]
            switch token {
            case "--":
                words.append(contentsOf: arguments.dropFirst(i + 1))
                i = arguments.count
                continue
            case "--socket": socket = try value()
            case "--json": json = true
            case "--scope": scopeParts.append(try value())
            case "--open-id": openID = try value()
            case "--force": force = true
            default:
                guard !token.hasPrefix("-") else {
                    throw LocalControlFailure("Unknown feishu auth option: " + token, code: .badRequest)
                }
                words.append(token)
            }
            i += 1
        }

        if let value = socket {
            socket = try UnixLineControlClient.filePath(value)
        } else if let rawState = stateDirFlag {
            let dir = try FugueStateDirectory.resolve(rawPath: rawState, create: false)
            socket = dir.appendingPathComponent("control.sock").path
        }

        guard words.first?.lowercased() == "auth" else {
            throw LocalControlFailure("Use fugue feishu status|chats|send|title|route|auth|schedule [OPTIONS]", code: .badRequest)
        }
        let authAction = (words.count > 1 ? words[1] : "status").lowercased()
        let rest = Array(words.dropFirst(2))
        guard ["status", "login", "request", "refresh", "revoke", "token", "callback"].contains(authAction) else {
            throw LocalControlFailure("Use fugue feishu auth status|login|request|refresh|revoke|token|callback", code: .badRequest)
        }

        var args: [String: ConfigurationValue] = ["auth_action": .string(authAction)]
        if authAction == "callback" {
            guard rest.count == 1 else {
                throw LocalControlFailure("Use fugue feishu auth callback URL", code: .badRequest)
            }
            args["callback_url"] = .string(rest[0])
        } else if authAction == "request" || authAction == "login" {
            scopeParts.append(contentsOf: rest)
        } else if !rest.isEmpty {
            throw LocalControlFailure("Unexpected positional arguments for fugue feishu auth \(authAction)", code: .badRequest)
        }

        if !scopeParts.isEmpty {
            args["scope"] = .string(scopeParts.joined(separator: " "))
        }
        if let openID, !openID.isEmpty {
            args["open_id"] = .string(openID)
        }
        if force {
            args["force"] = .bool(true)
        }

        let request = LocalControlRequest(
            op: "feishu",
            action: "auth",
            args: args
        )
        try request.validate()
        return ControlCLIInvocation(request: request, socket: socket, json: json)
    }

    private static func readUTF8TextFile(at rawPath: String, flag: String, maxBytes: Int) throws -> String {
        let resolved = resolveRelativePath(rawPath)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved, isDirectory: &isDirectory) else {
            throw LocalControlFailure("Cannot read \(flag) '\(rawPath)': file not found", code: .badRequest)
        }
        guard !isDirectory.boolValue else {
            throw LocalControlFailure("Cannot read \(flag) '\(rawPath)': path is a directory", code: .badRequest)
        }
        if let attrs = try? FileManager.default.attributesOfItem(atPath: resolved),
           let size = attrs[.size] as? NSNumber,
           size.intValue > maxBytes {
            throw LocalControlFailure("\(flag) exceeds the \(maxBytes / 1024) KiB limit", code: .badRequest)
        }
        let data: Data
        do {
            data = try Data(contentsOf: URL(fileURLWithPath: resolved))
        } catch {
            throw LocalControlFailure("Cannot read \(flag) '\(rawPath)': \(error.localizedDescription)", code: .badRequest)
        }
        guard data.count <= maxBytes else {
            throw LocalControlFailure("\(flag) exceeds the \(maxBytes / 1024) KiB limit", code: .badRequest)
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw LocalControlFailure("\(flag) '\(rawPath)' is not valid UTF-8", code: .badRequest)
        }
        return text
    }

    private static func normalizeScheduleTarget(_ raw: String, allowInherit: Bool) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw LocalControlFailure(
                allowInherit ? "--target must be dm, inherit, or oc_xxx" : "--target must be dm or oc_xxx",
                code: .badRequest
            )
        }
        switch trimmed.lowercased() {
        case "dm", "direct":
            return "direct"
        case "inherit":
            guard allowInherit else {
                throw LocalControlFailure("Global default --target cannot be inherit; use dm or oc_xxx", code: .badRequest)
            }
            return "inherit"
        default:
            guard trimmed.hasPrefix("oc_"),
                  trimmed.count > 3,
                  !trimmed.contains(where: { $0.isWhitespace || $0.isNewline }) else {
                throw LocalControlFailure(
                    allowInherit ? "--target must be dm, inherit, or oc_xxx" : "--target must be dm or oc_xxx",
                    code: .badRequest
                )
            }
            return trimmed
        }
    }

    private static func parseScheduleBool(_ raw: String, flag: String) throws -> Bool {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "true": return true
        case "false": return false
        default:
            throw LocalControlFailure("\(flag) expects true or false", code: .badRequest)
        }
    }

    private static func parseScheduleOnOff(_ raw: String, flag: String) throws -> Bool {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "on", "true": return true
        case "off", "false": return false
        default:
            throw LocalControlFailure("\(flag) expects on or off", code: .badRequest)
        }
    }

    private static func normalizeScheduleTimeZone(_ raw: String, allowSystem: Bool) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if allowSystem && trimmed.lowercased() == "system" {
            return "system"
        }
        guard let valid = FugueScheduleTimeZone.validatedIdentifier(trimmed) else {
            let suffix = allowSystem
                ? "Use a valid IANA time zone (e.g. Asia/Singapore) or 'system'."
                : "Use a valid IANA time zone (e.g. Asia/Singapore)."
            throw LocalControlFailure("Invalid time zone '\(raw)'. \(suffix)", code: .badRequest)
        }
        return valid
    }

    private static func parseFeishuSchedule(
        _ args: [String],
        socket rawSocket: String?,
        stateDir stateDirFlag: String?
    ) throws -> ControlCLIInvocation {
        guard let domain = args.first?.lowercased(), domain == "schedule" || domain == "schedules" else {
            throw LocalControlFailure(feishuScheduleHelp, code: .badRequest)
        }
        let rest = Array(args.dropFirst())
        let sub = rest.first?.lowercased() ?? "ls"
        let tail = rest.isEmpty ? [] : Array(rest.dropFirst())

        let normalizedSub: String
        switch sub {
        case "ls", "list": normalizedSub = "schedule.list"
        case "add", "create", "new": normalizedSub = "schedule.add"
        case "update", "edit": normalizedSub = "schedule.update"
        case "show", "get", "inspect": normalizedSub = "schedule.show"
        case "defaults": normalizedSub = "schedule.defaults"
        case "run", "trigger": normalizedSub = "schedule.run"
        case "pause", "disable": normalizedSub = "schedule.pause"
        case "resume", "enable": normalizedSub = "schedule.resume"
        case "delete", "rm", "remove": normalizedSub = "schedule.delete"
        case "runs", "history": normalizedSub = "schedule.runs"
        case "calendars", "cal": normalizedSub = "schedule.calendars"
        default:
            throw LocalControlFailure(feishuScheduleHelp, code: .badRequest)
        }

        var socket = rawSocket
        var json = false
        var payload: [String: ConfigurationValue] = [:]
        var positional: [String] = []
        var usedFlags = Set<String>()

        var sawPrompt = false
        var sawPromptFile = false
        var sawPrecondition = false
        var sawPreconditionFile = false
        var sawNoPrecondition = false
        var sawPreconditionEnabled = false
        var sawSilent = false
        var sawNoSilent = false
        var sawMode = false
        var sawNotify = false
        var sawTarget = false
        var sawChat = false
        var triggerFlagCount = 0

        var i = 0
        func nextVal(inline: String?) throws -> String {
            if let inline { return inline }
            i += 1
            guard tail.indices.contains(i) else {
                throw LocalControlFailure("An option is missing its value", code: .badRequest)
            }
            return tail[i]
        }

        while i < tail.count {
            let tok = tail[i]
            if tok == "--" {
                positional.append(contentsOf: tail[(i + 1)...])
                i = tail.count
                continue
            }

            let flagName: String
            let inlineVal: String?
            if tok.hasPrefix("--"), let eq = tok.firstIndex(of: "=") {
                flagName = String(tok[..<eq])
                inlineVal = String(tok[tok.index(after: eq)...])
            } else {
                flagName = tok
                inlineVal = nil
            }

            switch flagName {
            case "--socket":
                socket = try nextVal(inline: inlineVal)
            case "--json":
                guard inlineVal == nil else {
                    throw LocalControlFailure("--json does not take a value", code: .badRequest)
                }
                json = true
            case "--cron":
                payload["cron"] = .string(try nextVal(inline: inlineVal))
                triggerFlagCount += 1
                usedFlags.insert("trigger")
            case "--at", "--once":
                payload["at"] = .string(try nextVal(inline: inlineVal))
                triggerFlagCount += 1
                usedFlags.insert("trigger")
            case "--every", "--interval":
                let raw = try nextVal(inline: inlineVal)
                guard let n = Int(raw), n > 0 else {
                    throw LocalControlFailure("--every expects a positive integer number of minutes", code: .badRequest)
                }
                payload["every"] = .number(Double(n))
                triggerFlagCount += 1
                usedFlags.insert("trigger")
            case "--tz", "--time-zone":
                let rawTZ = try nextVal(inline: inlineVal)
                let normalizedTZ = try normalizeScheduleTimeZone(
                    rawTZ,
                    allowSystem: normalizedSub == "schedule.defaults"
                )
                payload["time_zone"] = .string(normalizedTZ)
                usedFlags.insert("time_zone")
            case "--cal", "--calendar":
                payload["calendar"] = .string(try nextVal(inline: inlineVal))
                usedFlags.insert("calendar")
            case "--day", "--day-type":
                payload["day_type"] = .string(try nextVal(inline: inlineVal))
                usedFlags.insert("day_type")
            case "--agent":
                payload["agent"] = .string(try nextVal(inline: inlineVal))
                usedFlags.insert("agent")
            case "--agent-command":
                payload["agent_command"] = .string(try nextVal(inline: inlineVal))
                usedFlags.insert("agent_command")
            case "--model":
                payload["model"] = .string(try nextVal(inline: inlineVal))
                usedFlags.insert("model")
            case "--effort":
                payload["effort"] = .string(try nextVal(inline: inlineVal))
                usedFlags.insert("effort")
            case "--cwd":
                payload["cwd"] = .string(try nextVal(inline: inlineVal))
                usedFlags.insert("cwd")
            case "--name":
                payload["name"] = .string(try nextVal(inline: inlineVal))
                usedFlags.insert("name")
            case "--prompt":
                guard !sawPromptFile else {
                    throw LocalControlFailure("--prompt and --prompt-file are mutually exclusive", code: .badRequest)
                }
                let text = try nextVal(inline: inlineVal)
                guard text.utf8.count <= maxSchedulePromptBytes else {
                    throw LocalControlFailure("--prompt exceeds the \(maxSchedulePromptBytes / 1024) KiB limit", code: .badRequest)
                }
                payload["prompt"] = .string(text)
                sawPrompt = true
                usedFlags.insert("prompt")
            case "--prompt-file":
                guard !sawPrompt else {
                    throw LocalControlFailure("--prompt and --prompt-file are mutually exclusive", code: .badRequest)
                }
                let path = try nextVal(inline: inlineVal)
                let text = try readUTF8TextFile(at: path, flag: "--prompt-file", maxBytes: maxSchedulePromptBytes)
                payload["prompt"] = .string(text)
                sawPromptFile = true
                usedFlags.insert("prompt")
            case "--mode":
                guard !sawNotify else {
                    throw LocalControlFailure("--mode and --notify are mutually exclusive", code: .badRequest)
                }
                let rawMode = try nextVal(inline: inlineVal).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let normalizedMode: String
                switch rawMode {
                case "launch", "launchagent": normalizedMode = "launch"
                case "notify", "notifyonly": normalizedMode = "notify"
                default:
                    throw LocalControlFailure("--mode must be launch or notify", code: .badRequest)
                }
                payload["mode"] = .string(normalizedMode)
                sawMode = true
                usedFlags.insert("mode")
            case "--notify":
                guard inlineVal == nil else {
                    throw LocalControlFailure("--notify does not take a value", code: .badRequest)
                }
                guard !sawMode else {
                    throw LocalControlFailure("--mode and --notify are mutually exclusive", code: .badRequest)
                }
                payload["notify"] = .bool(true)
                sawNotify = true
                usedFlags.insert("mode")
            case "--chat":
                guard !sawTarget else {
                    throw LocalControlFailure("--target and --chat are mutually exclusive", code: .badRequest)
                }
                payload["chat"] = .string(try nextVal(inline: inlineVal))
                sawChat = true
                usedFlags.insert("chat")
            case "--target":
                guard !sawChat else {
                    throw LocalControlFailure("--target and --chat are mutually exclusive", code: .badRequest)
                }
                let rawTarget = try nextVal(inline: inlineVal)
                let normalizedTarget = try normalizeScheduleTarget(
                    rawTarget,
                    allowInherit: normalizedSub != "schedule.defaults"
                )
                payload["target"] = .string(normalizedTarget)
                sawTarget = true
                usedFlags.insert("target")
            case "--title":
                payload["title_template"] = .string(try nextVal(inline: inlineVal))
                usedFlags.insert("title")
            case "--precondition":
                guard !sawPreconditionFile else {
                    throw LocalControlFailure("--precondition and --precondition-file are mutually exclusive", code: .badRequest)
                }
                guard !sawNoPrecondition else {
                    throw LocalControlFailure("--no-precondition cannot be combined with --precondition", code: .badRequest)
                }
                let script = try nextVal(inline: inlineVal)
                guard script.utf8.count <= maxSchedulePreconditionBytes else {
                    throw LocalControlFailure("--precondition exceeds the \(maxSchedulePreconditionBytes / 1024) KiB limit", code: .badRequest)
                }
                payload["precondition_script"] = .string(script)
                sawPrecondition = true
                usedFlags.insert("precondition")
            case "--precondition-file":
                guard !sawPrecondition else {
                    throw LocalControlFailure("--precondition and --precondition-file are mutually exclusive", code: .badRequest)
                }
                guard !sawNoPrecondition else {
                    throw LocalControlFailure("--no-precondition cannot be combined with --precondition-file", code: .badRequest)
                }
                let path = try nextVal(inline: inlineVal)
                let script = try readUTF8TextFile(at: path, flag: "--precondition-file", maxBytes: maxSchedulePreconditionBytes)
                payload["precondition_script"] = .string(script)
                sawPreconditionFile = true
                usedFlags.insert("precondition")
            case "--no-precondition":
                guard inlineVal == nil else {
                    throw LocalControlFailure("--no-precondition does not take a value", code: .badRequest)
                }
                guard !sawPrecondition && !sawPreconditionFile && !sawPreconditionEnabled else {
                    throw LocalControlFailure("--no-precondition cannot be combined with other precondition options", code: .badRequest)
                }
                payload["clear_precondition"] = .bool(true)
                sawNoPrecondition = true
                usedFlags.insert("no_precondition")
            case "--precondition-enabled":
                guard !sawNoPrecondition else {
                    throw LocalControlFailure("--no-precondition cannot be combined with --precondition-enabled", code: .badRequest)
                }
                let flag = try parseScheduleBool(try nextVal(inline: inlineVal), flag: "--precondition-enabled")
                payload["precondition_enabled"] = .bool(flag)
                sawPreconditionEnabled = true
                usedFlags.insert("precondition_enabled")
            case "--skip-precondition":
                guard inlineVal == nil else {
                    throw LocalControlFailure("--skip-precondition does not take a value", code: .badRequest)
                }
                payload["skip_precondition"] = .bool(true)
                usedFlags.insert("skip_precondition")
            case "--silent":
                guard inlineVal == nil else {
                    throw LocalControlFailure("--silent does not take a value", code: .badRequest)
                }
                guard !sawNoSilent else {
                    throw LocalControlFailure("--silent and --no-silent are mutually exclusive", code: .badRequest)
                }
                payload["silent"] = .bool(true)
                sawSilent = true
                usedFlags.insert("silent")
            case "--no-silent":
                guard inlineVal == nil else {
                    throw LocalControlFailure("--no-silent does not take a value", code: .badRequest)
                }
                guard !sawSilent else {
                    throw LocalControlFailure("--silent and --no-silent are mutually exclusive", code: .badRequest)
                }
                payload["silent"] = .bool(false)
                sawNoSilent = true
                usedFlags.insert("silent")
            case "--missed-alert":
                let flag = try parseScheduleBool(try nextVal(inline: inlineVal), flag: "--missed-alert")
                payload["missed_alert"] = .bool(flag)
                usedFlags.insert("missed_alert")
            case "--tab-idle-close-hours":
                let rawHours = try nextVal(inline: inlineVal).trimmingCharacters(in: .whitespacesAndNewlines)
                if rawHours.lowercased() == "default" {
                    if normalizedSub == "schedule.defaults" {
                        throw LocalControlFailure("--tab-idle-close-hours expects a non-negative number for defaults", code: .badRequest)
                    }
                    payload.removeValue(forKey: "tab_idle_close_hours")
                    if normalizedSub == "schedule.update" {
                        payload["clear_tab_idle_close_hours"] = .bool(true)
                    }
                } else {
                    guard let hours = Double(rawHours), hours.isFinite, hours >= 0 else {
                        throw LocalControlFailure("--tab-idle-close-hours expects a non-negative number or 'default'", code: .badRequest)
                    }
                    payload.removeValue(forKey: "clear_tab_idle_close_hours")
                    payload["tab_idle_close_hours"] = .number(hours)
                }
                usedFlags.insert("tab_idle_close_hours")
            case "--max-run-hours":
                let rawHours = try nextVal(inline: inlineVal).trimmingCharacters(in: .whitespacesAndNewlines)
                guard let hours = Double(rawHours), hours.isFinite, hours > 0 else {
                    throw LocalControlFailure("--max-run-hours expects a positive number", code: .badRequest)
                }
                payload["max_run_hours"] = .number(hours)
                usedFlags.insert("max_run_hours")
            case "--failure-alert-threshold":
                let rawThreshold = try nextVal(inline: inlineVal).trimmingCharacters(in: .whitespacesAndNewlines)
                guard let threshold = Int(rawThreshold), threshold >= 1 else {
                    throw LocalControlFailure("--failure-alert-threshold expects an integer >= 1", code: .badRequest)
                }
                payload["failure_alert_threshold"] = .number(Double(threshold))
                usedFlags.insert("failure_alert_threshold")
            case "--dedicated-workspace":
                let flag = try parseScheduleOnOff(try nextVal(inline: inlineVal), flag: "--dedicated-workspace")
                payload["dedicated_workspace"] = .bool(flag)
                usedFlags.insert("dedicated_workspace")
            case "--workspace-name":
                let rawName = try nextVal(inline: inlineVal)
                do {
                    let validated = try FugueScheduleWorkspaceName.validateOptional(rawName)
                    payload["workspace_name"] = .string(validated ?? "")
                } catch FugueScheduleWorkspaceName.ValidationError.containsControlCharacters {
                    throw LocalControlFailure("--workspace-name cannot contain control characters", code: .badRequest)
                } catch FugueScheduleWorkspaceName.ValidationError.tooLong(let maxLength) {
                    throw LocalControlFailure("--workspace-name must be at most \(maxLength) characters", code: .badRequest)
                }
                usedFlags.insert("workspace_name")
            case "--date":
                payload["date"] = .string(try nextVal(inline: inlineVal))
                usedFlags.insert("date")
            case "--refresh":
                guard inlineVal == nil else {
                    throw LocalControlFailure("--refresh does not take a value", code: .badRequest)
                }
                payload["refresh"] = .bool(true)
                usedFlags.insert("refresh")
            case "--limit":
                let raw = try nextVal(inline: inlineVal)
                guard let n = Int(raw), n > 0 else {
                    throw LocalControlFailure("--limit expects a positive integer", code: .badRequest)
                }
                payload["limit"] = .number(Double(n))
                usedFlags.insert("limit")
            default:
                if tok.hasPrefix("-") {
                    throw LocalControlFailure("Unknown option: " + tok, code: .badRequest)
                }
                positional.append(tok)
            }
            i += 1
        }

        if triggerFlagCount > 1 {
            throw LocalControlFailure("Specify at most one of --cron, --at, or --every", code: .badRequest)
        }

        if let value = socket {
            socket = try UnixLineControlClient.filePath(value)
        } else if let rawState = stateDirFlag {
            let dir = try FugueStateDirectory.resolve(rawPath: rawState, create: false)
            socket = dir.appendingPathComponent("control.sock").path
        }

        if normalizedSub != "schedule.defaults",
           usedFlags.contains("max_run_hours")
            || usedFlags.contains("failure_alert_threshold")
            || usedFlags.contains("dedicated_workspace")
            || usedFlags.contains("workspace_name") {
            throw LocalControlFailure("--max-run-hours, --failure-alert-threshold, --dedicated-workspace, and --workspace-name only apply to schedule defaults", code: .badRequest)
        }
        if normalizedSub != "schedule.run", usedFlags.contains("skip_precondition") {
            throw LocalControlFailure("--skip-precondition only applies to schedule run", code: .badRequest)
        }
        if normalizedSub != "schedule.calendars", usedFlags.contains("refresh") {
            throw LocalControlFailure("--refresh only applies to schedule calendars", code: .badRequest)
        }
        if normalizedSub != "schedule.add" && normalizedSub != "schedule.update",
           usedFlags.contains("missed_alert") {
            throw LocalControlFailure("--missed-alert only applies to schedule add and update", code: .badRequest)
        }

        switch normalizedSub {
        case "schedule.list":
            guard positional.isEmpty && usedFlags.isEmpty else {
                throw LocalControlFailure("Use fugue feishu schedule ls [--json]", code: .badRequest)
            }
        case "schedule.add":
            guard !sawNoPrecondition else {
                throw LocalControlFailure("--no-precondition only applies to schedule update", code: .badRequest)
            }
            guard !usedFlags.contains("date")
                && !usedFlags.contains("limit")
                && !usedFlags.contains("max_run_hours")
                && !usedFlags.contains("failure_alert_threshold") else {
                throw LocalControlFailure("An option does not apply to schedule add", code: .badRequest)
            }
            if usedFlags.contains("time_zone"), payload["at"] != nil || payload["every"] != nil {
                throw LocalControlFailure("--tz only applies to cron schedules", code: .badRequest)
            }
            if sawPreconditionEnabled && !sawPrecondition && !sawPreconditionFile {
                throw LocalControlFailure("--precondition-enabled requires --precondition or --precondition-file on add", code: .badRequest)
            }
            if !positional.isEmpty {
                guard !sawPrompt && !sawPromptFile else {
                    throw LocalControlFailure("Specify prompt once using --prompt, --prompt-file, or positional text", code: .badRequest)
                }
                let joined = positional.joined(separator: " ")
                guard joined.utf8.count <= maxSchedulePromptBytes else {
                    throw LocalControlFailure("Prompt exceeds the \(maxSchedulePromptBytes / 1024) KiB limit", code: .badRequest)
                }
                payload["prompt"] = .string(joined)
            }
        case "schedule.update":
            guard !usedFlags.contains("date")
                && !usedFlags.contains("limit")
                && !usedFlags.contains("max_run_hours")
                && !usedFlags.contains("failure_alert_threshold")
                && !sawChat else {
                throw LocalControlFailure("An option does not apply to schedule update", code: .badRequest)
            }
            if usedFlags.contains("time_zone"), payload["at"] != nil || payload["every"] != nil {
                throw LocalControlFailure("--tz only applies to cron schedules", code: .badRequest)
            }
            guard let id = positional.first, !id.isEmpty else {
                throw LocalControlFailure("Use fugue feishu schedule update ID_OR_NAME [OPTIONS]", code: .badRequest)
            }
            guard positional.count == 1 else {
                throw LocalControlFailure("Unexpected positional arguments for schedule update", code: .badRequest)
            }
            guard !usedFlags.isEmpty else {
                throw LocalControlFailure("Specify at least one field to update", code: .badRequest)
            }
            payload["id"] = .string(id)
        case "schedule.show":
            guard usedFlags.isEmpty else {
                throw LocalControlFailure("Use fugue feishu schedule show ID_OR_NAME [--json]", code: .badRequest)
            }
            guard let id = positional.first, !id.isEmpty, positional.count == 1 else {
                throw LocalControlFailure("Use fugue feishu schedule show ID_OR_NAME [--json]", code: .badRequest)
            }
            payload["id"] = .string(id)
        case "schedule.defaults":
            guard positional.isEmpty else {
                throw LocalControlFailure("Use fugue feishu schedule defaults [--target dm|oc_xxx] [--title TEMPLATE] [--time-zone IANA|system] [--tab-idle-close-hours N] [--max-run-hours N] [--failure-alert-threshold N] [--dedicated-workspace on|off] [--workspace-name NAME] [--json]", code: .badRequest)
            }
            let allowedDefaultFlags: Set<String> = [
                "target", "title", "time_zone", "tab_idle_close_hours",
                "max_run_hours", "failure_alert_threshold",
                "dedicated_workspace", "workspace_name"
            ]
            guard usedFlags.isSubset(of: allowedDefaultFlags) else {
                throw LocalControlFailure("Only --target, --title, --time-zone, --tab-idle-close-hours, --max-run-hours, --failure-alert-threshold, --dedicated-workspace, and --workspace-name apply to schedule defaults", code: .badRequest)
            }
            if case .string(let title)? = payload["title_template"],
               title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw LocalControlFailure("--title cannot be empty for schedule defaults", code: .badRequest)
            }
        case "schedule.run":
            guard usedFlags.isSubset(of: ["skip_precondition"]) else {
                throw LocalControlFailure("Use fugue feishu schedule run ID_OR_NAME [--skip-precondition] [--json]", code: .badRequest)
            }
            guard let id = positional.first, !id.isEmpty, positional.count == 1 else {
                throw LocalControlFailure("Use fugue feishu schedule run ID_OR_NAME [--skip-precondition] [--json]", code: .badRequest)
            }
            payload["id"] = .string(id)
        case "schedule.pause":
            guard let id = positional.first, !id.isEmpty else {
                throw LocalControlFailure("Use fugue feishu schedule pause ID_OR_NAME", code: .badRequest)
            }
            payload["id"] = .string(id)
        case "schedule.resume":
            guard let id = positional.first, !id.isEmpty else {
                throw LocalControlFailure("Use fugue feishu schedule resume ID_OR_NAME", code: .badRequest)
            }
            payload["id"] = .string(id)
        case "schedule.delete":
            guard let id = positional.first, !id.isEmpty else {
                throw LocalControlFailure("Use fugue feishu schedule delete ID_OR_NAME", code: .badRequest)
            }
            payload["id"] = .string(id)
        case "schedule.runs":
            if let id = positional.first, !id.isEmpty {
                payload["id"] = .string(id)
            }
        case "schedule.calendars":
            guard usedFlags.isSubset(of: ["date", "refresh"]) else {
                throw LocalControlFailure("Use fugue feishu schedule calendars [--date YYYY-MM-DD] [--refresh] [--json]", code: .badRequest)
            }
            if payload["date"] == nil, let d = positional.first, !d.isEmpty {
                payload["date"] = .string(d)
            }
        default:
            throw LocalControlFailure(feishuScheduleHelp, code: .badRequest)
        }

        let request = LocalControlRequest(
            op: "feishu",
            action: normalizedSub,
            args: payload.isEmpty ? nil : payload
        )
        try request.validate()
        return ControlCLIInvocation(request: request, socket: socket, json: json)
    }

    private static func resolveRelativePath(_ raw: String) -> String {
        let expanded = (raw as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") { return expanded }
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(expanded)
            .standardizedFileURL
            .path
    }
    // MARK: - Agent Session-Start & Guide Helpers

    public static func normalizeCodingAgent(_ raw: String) -> String? {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch cleaned {
        case "claude", "claude-code", "claudecode": return "claude"
        case "codex", "openai-codex": return "codex"
        case "traex", "trae", "trae-cli", "trae-agent", "trae cli": return "traex"
        case "agy", "antigravity": return "agy"
        case "cursor", "cursor-agent", "cursor agent": return "cursor"
        default: return nil
        }
    }

    public static func sessionNamingInstructions(enabled: Bool) -> String {
        if !enabled {
            return "Rename the tab or workspace only when the user asks, using the requested label."
        }
        return """
        Give the current tab a label describing the user's task after the first request
        that identifies the work, using `fugue window rename <label>` (omit `window_id`
        so Fugue resolves your live `FUGUE_PANE`, which stays valid across app restarts
        and tab moves). A greeting or empty message is not enough context. Inspect the
        current tab's live label with `fugue whoami --json` before changing it; never
        reuse a `window_id` from earlier in the conversation or guess from `fugue ls`.
        Use two to four lowercase words joined by hyphens. Replace an empty, generic,
        or temporary new-session placeholder tab label (such as `new · ...`), retain an existing
        label for the same work, and update it when the task changes. A specific user tab label takes precedence. Never rename
        the session/workspace (`fugue session rename`) unless the user explicitly asks.
        Keep any mention brief; continue the task if rename fails.
        """
    }

    public static func parseSessionNamingFlag(_ value: String) throws -> Bool {
        switch value {
        case "--feature-session-naming=true": return true
        case "--feature-session-naming=false": return false
        default: throw LocalControlFailure("Use --feature-session-naming=true or false", code: .badRequest)
        }
    }

    public struct SessionStartHookPayload: Equatable, Sendable {
        public var source: String?
        public var sessionID: String?
        public var hookEventName: String?

        public init(source: String? = nil, sessionID: String? = nil, hookEventName: String? = nil) {
            self.source = source
            self.sessionID = sessionID
            self.hookEventName = hookEventName
        }
    }

    public static func parseSessionStartHookInput(_ data: Data) -> SessionStartHookPayload {
        guard !data.isEmpty,
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return SessionStartHookPayload()
        }
        func firstTrimmedValue(for keys: [String]) -> String? {
            for key in keys {
                guard let raw = object[key] as? String else { continue }
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return trimmed
                }
            }
            return nil
        }
        let source = firstTrimmedValue(for: ["source"])?.lowercased()
        let sessionID = firstTrimmedValue(for: [
            "session_id", "sessionId", "conversationId", "conversation_id", "thread_id", "threadId"
        ])
        let hookEventName = firstTrimmedValue(for: ["hook_event_name", "hookEventName"])
        return SessionStartHookPayload(source: source, sessionID: sessionID, hookEventName: hookEventName)
    }

    public static func sessionStartOutput(whoami: [String: Any]?, agent: String?, naming: Bool) -> String? {
        let normalizedAgent = agent.flatMap(normalizeCodingAgent) ?? agent
        // agy and Cursor parse the hook's stdout as JSON, so they always get an object.
        guard let whoami, whoami["block_id"] as? String != nil else {
            return normalizedAgent == "agy" || normalizedAgent == "cursor" ? "{}" : nil
        }
        var lines = ["Fugue terminal context (validated against the running app):"]
        for key in ["session_id", "window_id", "block_id"] {
            if let id = whoami[key] as? String { lines.append(key + ": " + id) }
        }
        if let windowLabel = whoami["window_label"] as? String, !windowLabel.isEmpty {
            lines.append("window_label: " + windowLabel)
        }
        lines.append("These IDs belong to the current Fugue launch only and change on restart; omit window_id when targeting your own tab or re-run fugue whoami --json.")
        lines.append(sessionNamingInstructions(enabled: naming))
        lines.append("To show the user a web page (a preview, a local server, docs), run `fugue open URL` instead of `open`: it shows the page in the Fugue Agents side panel when it is open and in the default browser otherwise. Pass --id KEY to reuse the page it already shows.")
        lines.append("To inspect or interact with a web page in the live Fugue Agents side-panel browser (DOM/Shadow-DOM/iframe snapshot with [eN] refs, click, hover, fill, select, press, scroll, wait --network-idle, full-page screenshot, console, network logs), run `fugue browser <subcommand>` (`fugue browser --help`). Pass --id KEY to isolate pages and --ephemeral for an isolated cookie session.")
        lines.append(
            naming
                ? "Run fugue skill show --session-naming=true for the current local command guide."
                : "Run fugue skill show for the current local command guide."
        )
        let text = lines.joined(separator: "\n")
        if normalizedAgent == "cursor" {
            if let data = try? JSONSerialization.data(withJSONObject: ["additional_context": text], options: [.sortedKeys]),
               let json = String(data: data, encoding: .utf8) {
                return json
            }
            return "{}"
        }
        if normalizedAgent == "agy" {
            let payload: [String: Any] = ["injectSteps": [["systemMessage": ["systemMessage": text]]]]
            if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
               let json = String(data: data, encoding: .utf8) {
                return json
            }
            return "{}"
        }
        return text
    }
}
