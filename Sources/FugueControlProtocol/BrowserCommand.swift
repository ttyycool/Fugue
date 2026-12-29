import Darwin
import Foundation

/// `fugue browser <subcommand>`: drives the live Fugue Agents side-panel WKWebView pages from any
/// coding agent over `/tmp/fugue-<uid>/deck.sock` (`op: "browser"`).
public enum BrowserCommand {
    public static let help = """
    Usage: fugue browser <subcommand> [options]

    Inspect and interact with web pages in the live Fugue Agents side panel (one isolated WKWebView
    per conversation and `--id`). Traverses open Shadow DOM and same-origin iframes.

    Subcommands:
      navigate <URL> [--id KEY] [--wait-ms N]         Open or navigate a page (alias: open)
               [--ephemeral]                          Use an isolated non-persistent cookie jar
      snapshot [--id KEY] [--interactive-only]        Structured DOM/Shadow-DOM/iframe tree with
               [--max-elements N]                     [e1], [e2] refs and ARIA state
      click <ref|selector> [--js] [--id KEY]          Click an [eN] ref or CSS selector (uses native
                                                      mouse events when visible, --js forces JS click)
      hover <ref|selector> [--id KEY]                 Hover an element (triggers :hover / menus)
      fill <ref|selector> <value> [--id KEY]          Fill an input/textarea/contenteditable
      select <ref|selector> <value> [--id KEY]        Select an option in a <select> by value/label
      press <key> [--ref <ref|selector>] [--id KEY]   Send a key press (Enter, Tab, Escape, Cmd+A, …)
      scroll [up|down|left|right|top|bottom]          Scroll page or target container
             [--px N] [--ref <ref|selector>] [--id KEY]
      back | forward | reload [--id KEY]              Navigate page history or reload
      wait [--text STR] [--selector CSS]              Wait for text, selector, network idle, or time
           [--network-idle] [--ms N] [--timeout-ms N] [--id KEY]
      screenshot [--out PATH] [--full-page] [--id KEY] Capture viewport or full-page PNG
      eval <JS> [--id KEY]                            Evaluate JavaScript and print result
      console [--clear] [--id KEY]                    Read captured console logs & uncaught errors
      network [--clear] [--errors-only] [--id KEY]    Read captured fetch/XHR/resource network log
      ls                                              List open side-panel browser pages
      close [--id KEY]                                Close a side-panel browser page

    Global flags:
      --id KEY      Target named page within this conversation (default: "default")
      --json        Print machine-readable JSON output
    """

    public struct Parsed: Equatable, Sendable {
        public var action: String
        public var id: String?
        public var json: Bool
        public var params: [String: String]
    }

    public static var deckSocketPath: String { LocalControlSocket.directory + "/deck.sock" }

    /// `deckSocketPath`, or `FUGUE_DECK_SOCKET` when set (the CLI parity tests point it at a stub).
    public static func deckSocketPath(environment: [String: String]) -> String {
        environment["FUGUE_DECK_SOCKET"].flatMap { $0.isEmpty ? nil : $0 } ?? deckSocketPath
    }

    public static func parse(_ args: [String]) throws -> Parsed {
        guard let rawSub = args.first, !rawSub.isEmpty else {
            throw LocalControlFailure("Give a browser subcommand (run `fugue browser --help`)")
        }
        let sub = rawSub == "open" ? "navigate" : rawSub
        let supported: Set<String> = [
            "navigate", "snapshot", "click", "hover", "fill", "select", "press",
            "scroll", "back", "forward", "reload",
            "wait", "screenshot", "eval", "console", "network", "ls", "close",
        ]
        guard supported.contains(sub) else {
            throw LocalControlFailure("Unknown browser subcommand: \(rawSub)")
        }

        var id: String?
        var json = false
        var params: [String: String] = [:]
        var positional: [String] = []
        var i = 1
        while i < args.count {
            let arg = args[i]
            switch arg {
            case "--id":
                i += 1
                guard i < args.count, !args[i].isEmpty else { throw LocalControlFailure("--id needs a value") }
                id = args[i]
            case "--json":
                json = true
            case "--interactive-only":
                params["interactive_only"] = "true"
            case "--clear":
                params["clear"] = "true"
            case "--errors-only":
                params["errors_only"] = "true"
            case "--full-page":
                params["full_page"] = "true"
            case "--network-idle":
                params["network_idle"] = "true"
            case "--ephemeral":
                params["ephemeral"] = "true"
            case "--js":
                params["force_js"] = "true"
            case "--wait-ms", "--ms", "--timeout-ms", "--max-elements", "--text", "--selector", "--out", "--ref", "--px":
                let key = String(arg.dropFirst(2)).replacingOccurrences(of: "-", with: "_")
                i += 1
                guard i < args.count else { throw LocalControlFailure("\(arg) needs a value") }
                params[key] = args[i]
            default:
                if arg.hasPrefix("-") {
                    throw LocalControlFailure("Unexpected flag: \(arg)")
                }
                positional.append(arg)
            }
            i += 1
        }

        switch sub {
        case "navigate":
            guard let rawURL = positional.first, positional.count == 1 else {
                throw LocalControlFailure("navigate expects exactly one URL")
            }
            let url = try OpenURLCommand.webURL(rawURL)
            params["url"] = url.absoluteString
        case "click", "hover":
            guard let target = positional.first, positional.count == 1 else {
                throw LocalControlFailure("\(sub) expects a ref (e.g. e1) or CSS selector")
            }
            params["target"] = target
        case "fill", "select":
            guard positional.count == 2 else {
                throw LocalControlFailure("\(sub) expects <ref|selector> <value>")
            }
            params["target"] = positional[0]
            params["value"] = positional[1]
        case "press":
            guard let key = positional.first, positional.count == 1 else {
                throw LocalControlFailure("press expects a key name (e.g. Enter, Tab, Escape, Cmd+A)")
            }
            params["key"] = key
        case "scroll":
            if positional.count > 1 {
                throw LocalControlFailure("scroll expects at most one direction (up|down|left|right|top|bottom)")
            }
            if let dir = positional.first {
                let lower = dir.lowercased()
                guard ["up", "down", "left", "right", "top", "bottom"].contains(lower) else {
                    throw LocalControlFailure("scroll direction must be up, down, left, right, top, or bottom")
                }
                params["direction"] = lower
            } else {
                params["direction"] = "down"
            }
        case "eval":
            guard !positional.isEmpty else {
                throw LocalControlFailure("eval expects a JavaScript expression")
            }
            params["script"] = positional.joined(separator: " ")
        default:
            if !positional.isEmpty {
                throw LocalControlFailure("Unexpected argument: \(positional[0])")
            }
        }

        return Parsed(action: sub, id: id, json: json, params: params)
    }

    /// Builds the JSON payload sent over `deck.sock`, normalizing `FUGUE_PANE` to `block:<uuid>`
    /// so Deck binds the action to the exact terminal conversation that invoked it.
    public static func requestPayload(_ parsed: Parsed, environment: [String: String]) -> [String: Any] {
        var payload: [String: Any] = [
            "op": "browser",
            "action": parsed.action,
        ]
        if let id = parsed.id { payload["id"] = id }
        if let pane = environment["FUGUE_PANE"], !pane.isEmpty {
            payload["block_id"] = pane.hasPrefix("block:") ? pane : "block:" + pane
        }
        if let session = environment["FUGUE_SESSION"], !session.isEmpty {
            payload["session_id"] = session
        }
        for (k, v) in parsed.params { payload[k] = v }
        return payload
    }

    public static func run(_ args: [String], environment: [String: String]) -> Int32 {
        if args.isEmpty || args.contains("--help") || args.first == "help" {
            print(help)
            return 0
        }
        let parsed: Parsed
        do {
            parsed = try parse(args)
        } catch {
            fputs("fugue browser: " + error.localizedDescription + "\n", stderr)
            return 2
        }

        let payload = requestPayload(parsed, environment: environment)

        let timeoutSec: Int = {
            if let raw = parsed.params["timeout_ms"], let ms = Int(raw) {
                return max(5, (ms / 1000) + 5)
            }
            if parsed.action == "navigate" || parsed.action == "wait" || parsed.action == "reload" { return 30 }
            return 15
        }()

        switch sendRequest(payload, socketPath: deckSocketPath(environment: environment), timeoutSec: timeoutSec) {
        case .failure(let error):
            let message = error.localizedDescription
            if parsed.json {
                printJSON(["ok": false, "error": message])
            } else {
                fputs("fugue browser: \(message)\n", stderr)
            }
            return 1
        case .success(let response):
            let ok = (response["ok"] as? Bool) ?? false
            if parsed.json {
                printJSON(response)
            } else if ok {
                printHumanReadable(action: parsed.action, response: response)
            } else {
                fputs("fugue browser: \((response["error"] as? String) ?? "failed")\n", stderr)
            }
            return ok ? 0 : 1
        }
    }

    public static func sendRequest(
        _ payload: [String: Any],
        socketPath: String,
        timeoutSec: Int = 15
    ) -> Result<[String: Any], LocalControlFailure> {
        var st = stat()
        guard lstat(socketPath, &st) == 0, (st.st_mode & S_IFMT) == S_IFSOCK else {
            return .failure(LocalControlFailure("Fugue Agents is not running (no \(socketPath))"))
        }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return .failure(LocalControlFailure("could not open socket")) }
        defer { Darwin.close(fd) }
        var noSigpipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigpipe, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: timeoutSec, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        guard var addr = try? LocalControlSocket.address(socketPath) else {
            return .failure(LocalControlFailure("invalid socket path"))
        }
        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else {
            return .failure(LocalControlFailure("Fugue Agents is not accepting browser requests"))
        }
        guard var line = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else {
            return .failure(LocalControlFailure("could not encode request"))
        }
        line.append(0x0A)
        let written = line.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var sent = 0
            while sent < raw.count {
                let n = Darwin.write(fd, base + sent, raw.count - sent)
                if n <= 0 { return false }
                sent += n
            }
            return true
        }
        guard written else { return .failure(LocalControlFailure("failed writing request to Fugue Agents")) }

        var data = Data()
        var buf = [UInt8](repeating: 0, count: 8192)
        while data.count < 8 * 1024 * 1024 {
            let n = Darwin.read(fd, &buf, buf.count)
            if n <= 0 { break }
            data.append(contentsOf: buf[0..<n])
            if data.contains(0x0A) { break }
        }
        guard let nl = data.firstIndex(of: 0x0A),
              let obj = try? JSONSerialization.jsonObject(with: data[..<nl]) as? [String: Any] else {
            return .failure(LocalControlFailure("Fugue Agents returned an unreadable reply"))
        }
        return .success(obj)
    }

    private static func printJSON(_ object: [String: Any]) {
        if let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
           let text = String(data: data, encoding: .utf8) {
            print(text)
        }
    }

    private static func printHumanReadable(action: String, response: [String: Any]) {
        switch action {
        case "snapshot":
            if let text = response["snapshot"] as? String {
                print(text)
            } else {
                printJSON(response)
            }
        case "screenshot":
            let path = response["path"] as? String ?? ""
            let w = response["width"] as? Int ?? 0
            let h = response["height"] as? Int ?? 0
            print("\(path) (\(w)x\(h))")
        case "eval":
            if let value = response["value"] {
                if let str = value as? String { print(str) }
                else if JSONSerialization.isValidJSONObject(value),
                        let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]),
                        let s = String(data: data, encoding: .utf8) { print(s) }
                else { print("\(value)") }
            }
        case "console":
            let entries = (response["entries"] as? [[String: Any]]) ?? []
            if entries.isEmpty {
                print("(no console messages)")
            } else {
                for entry in entries {
                    let level = (entry["level"] as? String ?? "log").uppercased()
                    let msg = entry["message"] as? String ?? ""
                    print("[\(level)] \(msg)")
                }
            }
        case "network":
            let entries = (response["entries"] as? [[String: Any]]) ?? []
            if entries.isEmpty {
                print("(no network requests)")
            } else {
                for entry in entries {
                    let method = entry["method"] as? String ?? "GET"
                    let status = entry["status"] as? Int ?? 0
                    let ms = entry["duration_ms"] as? Int ?? 0
                    let url = entry["url"] as? String ?? ""
                    let err = entry["error"] as? String ?? ""
                    let suffix = err.isEmpty ? "" : " (\(err))"
                    print("\(method) \(status) \(ms)ms \(url)\(suffix)")
                }
            }
        case "ls":
            let pages = (response["pages"] as? [[String: Any]]) ?? []
            if pages.isEmpty {
                print("(no open browser pages)")
            } else {
                for page in pages {
                    let id = page["id"] as? String ?? "default"
                    let url = page["url"] as? String ?? ""
                    let title = page["title"] as? String ?? ""
                    let mode = (page["ephemeral"] as? Bool) == true ? " [ephemeral]" : ""
                    print("\(id)\(mode)\t\(url)\t\(title)")
                }
            }
        default:
            if let message = response["message"] as? String, !message.isEmpty {
                print(message)
            } else if let url = response["url"] as? String {
                print(url)
            } else {
                print("ok")
            }
        }
    }
}
