import Foundation

/// Server features Deck checks before offering a control.
public enum DeckServerFeatureName {
    /// Contract C1: `agent` / `agent_title` per block, `muted` per window, `window.set_muted`.
    public static let agentMeta = "agent_meta.v1"
    /// Contract C4: `ui.reveal {block_id}`.
    public static let uiReveal = "ui_reveal.v1"
    /// `block.submit_prompt {block_id, text}`: the server types a prompt and presses Enter once
    /// its screen shows it (`DeckPromptDelivery.typeAndSubmit`).
    public static let submitPrompt = "block.submit_prompt"
    /// `block.deck_transcript` with `have` and `viewport`: the whole conversation, then what
    /// changed (`fetchDeckTranscript`).
    public static let deckTranscriptChanges = "deck_transcript.v2"
}

/// What Deck does to the terminals of a fugue-server (this Mac's over its local socket, a remote
/// host's over WebSocket): typed wrappers over the server's RPCs.
extension DeckServerClient {
    /// The bytes a named key sends (the names of `fugue send-key`; the server's control socket
    /// maps them the same way). Any other name is sent as it is.
    public static func keySequence(_ name: String) -> String {
        switch name.lowercased() {
        case "enter", "return": return "\r"
        case "tab": return "\t"
        case "escape", "esc": return "\u{1b}"
        case "backspace": return "\u{7f}"
        case "space": return " "
        case "up": return "\u{1b}[A"
        case "down": return "\u{1b}[B"
        case "right": return "\u{1b}[C"
        case "left": return "\u{1b}[D"
        case "ctrl+c": return "\u{03}"
        case "ctrl+d": return "\u{04}"
        case "ctrl+z": return "\u{1a}"
        case "ctrl+l": return "\u{0c}"
        default: return name
        }
    }

    private func object(_ method: String, _ params: [String: Any], timeout: TimeInterval? = nil) async throws -> [String: Any] {
        let data = try await rpcRaw(method: method, params: params, timeout: timeout)
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    public func sendKey(blockID: String, key: String) async throws {
        try await writeBlock(blockID: blockID, text: Self.keySequence(key))
    }

    /// `block.submit_prompt`: the server types `text` into the terminal and presses Enter once
    /// its screen shows the text and is still (at the latest after 3 to 8 s, by length). Only on a
    /// server listing `DeckServerFeatureName.submitPrompt`. True when the text still stood in Claude
    /// Code's input box after the Enter, so that it was probably not sent (`left_in_input`; an older
    /// server does not say).
    @discardableResult
    public func submitPrompt(blockID: String, text: String, bracketed: Bool = false) async throws -> Bool {
        var params: [String: Any] = ["block_id": blockID, "text": text]
        if bracketed { params["bracketed"] = true }
        let data = try await rpcRaw(method: "block.submit_prompt", params: params, timeout: 20)
        let answer = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        return answer?["left_in_input"] as? Bool == true
    }

    /// A pending message can outlive its CLI. Check the original block again
    /// just before delivery, including on servers reporting only a program name.
    func stillRunsAgent(blockID: String, agent: DeckAgentPreset) async -> Bool {
        guard let live = try? await object("block.inspect", ["block_id": blockID], timeout: 3),
              live["exited"] as? Int == nil else { return false }
        let name = ((live["agent"] as? String) ?? (live["program_name"] as? String) ?? "").lowercased()
        switch agent {
        case .codex: return name == "codex"
        case .trae: return ["traex", "trae", "traecli", "trae-cli"].contains(name)
        default: return false
        }
    }

    /// The name of the program in front in the terminal ("zsh", "codex"), nil when unknown.
    public func programName(blockID: String) async -> String? {
        guard let block = try? await object("block.inspect", ["block_id": blockID]),
              let name = block["program_name"] as? String, !name.isEmpty else { return nil }
        return name
    }

    /// The visible screen with its styles and cursor, as VT bytes (`block.format` `vt`).
    /// `screen`: without the scrollback. With it, the closing cursor position (counted from the
    /// screen's top) fell on a row of the scrollback, and an input box was read as none or with
    /// its cursor in the wrong place (2026-12-23). An older server ignores it.
    public func captureVT(blockID: String) async throws -> String {
        // Decoded as a Swift string: the screen is parsed every 0.7 s (`terminalInputTick`), which on
        // a string bridged from Foundation went through Unicode normalisation.
        let data = try await rpcRaw(method: "block.format", params: ["block_id": blockID, "format": "vt", "screen": true])
        return (try? JSONDecoder().decode(DeckCapturedScreen.self, from: data))?.output ?? ""
    }

    /// A new window (tab) in `sessionID` running `command` (the shell when nil).
    public func newWindow(sessionID: String, cwd: String?, label: String?, command: [String]?,
                          focus: Bool = false) async throws -> DeckCreatedTab {
        var params: [String: Any] = ["session_id": sessionID, "focus": focus]
        if let cwd, !cwd.isEmpty { params["cwd"] = cwd }
        if let label = Self.cleanLabel(label) { params["label"] = label }
        if let command, !command.isEmpty { params["command"] = command }
        let block = try await object("window.new", params)
        guard let windowID = block["window_id"] as? String, !windowID.isEmpty else {
            throw DeckTerminalError.invalidResponse("window.new 未返回新窗口")
        }
        return DeckCreatedTab(
            blockID: (block["block_id"] as? String) ?? "",
            windowID: windowID,
            sessionID: (block["session_id"] as? String) ?? sessionID
        )
    }

    /// A new session; its first window runs `command` (the shell when nil).
    public func createSession(label: String?, cwd: String?, command: [String]? = nil) async throws -> DeckCreatedSession {
        var params: [String: Any] = [:]
        if let label = Self.cleanLabel(label) { params["label"] = label }
        if let cwd, !cwd.isEmpty { params["cwd"] = cwd }
        if let command, !command.isEmpty { params["command"] = command }
        let session = try await object("session.create", params)
        guard let sessionID = session["session_id"] as? String, !sessionID.isEmpty else {
            throw DeckTerminalError.invalidResponse("session.create 未返回会话")
        }
        let windows = (session["windows"] as? [[String: Any]]) ?? []
        let active = (session["active_window_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return DeckCreatedSession(sessionID: sessionID, initialWindowID: active ?? windows.first?["window_id"] as? String)
    }

    /// A new block beside `anchorBlockID` running `command`; its id.
    public func splitBlock(anchorBlockID: String, cwd: String?, command: [String]?, direction: String = "right",
                           focus: Bool = false) async throws -> String {
        var params: [String: Any] = ["block_id": anchorBlockID, "direction": direction, "focus": focus]
        if let cwd, !cwd.isEmpty { params["cwd"] = cwd }
        if let command, !command.isEmpty { params["command"] = command }
        guard let blockID = try await object("block.split", params)["block_id"] as? String, !blockID.isEmpty else {
            throw DeckTerminalError.invalidResponse("block.split 未返回新 block")
        }
        return blockID
    }

    public func closeBlock(blockID: String) async throws {
        _ = try await rpcRaw(method: "block.close", params: ["block_id": blockID])
    }

    public func closeWindow(windowID: String) async throws {
        _ = try await rpcRaw(method: "window.close", params: ["window_id": windowID])
    }

    public func renameWindow(windowID: String, label: String) async throws {
        _ = try await rpcRaw(method: "window.rename", params: ["window_id": windowID, "label": label])
    }

    public func renameSession(sessionID: String, label: String) async throws {
        _ = try await rpcRaw(method: "session.set_label", params: ["session_id": sessionID, "label": label])
    }

    public func destroySession(sessionID: String) async throws {
        _ = try await rpcRaw(method: "session.destroy", params: ["session_id": sessionID])
    }

    /// Mute Tab / Unmute Tab (`window.set_muted`, contract C1: `agent_meta.v1`).
    public func setWindowMuted(windowID: String, muted: Bool) async throws {
        _ = try await rpcRaw(method: "window.set_muted", params: ["window_id": windowID, "muted": muted])
    }

    /// Whether the server's Web Shell is on (`webshell.status`); nil when the server has none.
    public func webShellEnabled() async -> Bool? {
        guard let status = try? await object("webshell.status", [:], timeout: Self.listingReplyTimeout) else { return nil }
        return (status["enabled"] as? Bool) == true && (status["url"] as? String).map { !$0.isEmpty } == true
    }

    /// The Web Shell link that opens `blockID` in a browser (`webshell.status {block_id}`).
    public func webShellLink(blockID: String) async throws -> String {
        let status = try await object("webshell.status", ["block_id": blockID])
        guard (status["enabled"] as? Bool) == true else {
            throw DeckTerminalError.remoteError("Web Shell 未开启")
        }
        guard let url = status["url"] as? String, !url.isEmpty else {
            throw DeckTerminalError.remoteError("Web Shell 没有可用的链接")
        }
        return url
    }

    /// The session's windows in `windowIDs` order (`session.reorder_windows`).
    public func reorderWindows(sessionID: String, windowIDs: [String]) async throws {
        _ = try await rpcRaw(method: "session.reorder_windows", params: ["session_id": sessionID, "window_ids": windowIDs])
    }

    /// The sessions in `sessionIDs` order (`session.reorder`).
    public func reorderSessions(sessionIDs: [String]) async throws {
        _ = try await rpcRaw(method: "session.reorder", params: ["session_ids": sessionIDs])
    }

    /// Moves a window to another session, or to a new one (`create`, with `label`); the session
    /// it is in afterwards. `index`: its place among the session's windows (the end when nil).
    @discardableResult
    public func moveWindow(windowID: String, toSessionID: String, create: Bool = false, label: String? = nil,
                           index: Int? = nil) async throws -> String {
        var params: [String: Any] = ["window_id": windowID, "to_session_id": toSessionID, "create": create, "focus": false]
        if let label = Self.cleanLabel(label) { params["label"] = label }
        if let index { params["index"] = max(0, index) }
        return (try await object("window.move", params)["session_id"] as? String) ?? toSessionID
    }

    /// Asks the clients with windows (the Fugue Terminal app) to bring the terminal to the front
    /// (`ui.reveal`, contract C4).
    public func reveal(blockID: String) async throws {
        _ = try await rpcRaw(method: "ui.reveal", params: ["block_id": blockID, "client": "deck"])
    }

    static func cleanLabel(_ label: String?) -> String? {
        guard let trimmed = label?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return String(trimmed.prefix(120))
    }
}

/// A `block.format` / `block.capture` reply.
struct DeckCapturedScreen: Decodable {
    var output: String?
    var content: String?
    var text: String?
}
