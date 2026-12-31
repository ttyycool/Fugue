import Foundation

extension DeckServerFeatureName {
    /// The server hosts the Codex/TRAE app-server, attaches the CLIs Fugue starts and serves
    /// their threads (`app_server.*`).
    public static let codexAppServer = "codex_app_server.v1"
}

/// Snapshot of `app_server.status` from this Mac's `fugue-server`.
public struct DeckHostedAppServerStatus: Equatable, Sendable {
    public var enabled: Bool
    public var providers: [DeckAppServerProvider: Bool]
    public var attachedBlockIDs: Set<String>

    public init(
        enabled: Bool,
        providers: [DeckAppServerProvider: Bool],
        attachedBlockIDs: Set<String> = []
    ) {
        self.enabled = enabled
        self.providers = providers
        self.attachedBlockIDs = attachedBlockIDs
    }
}

/// A block's Codex/TRAE thread on the server's app-server: what Deck reads and does through
/// `app_server.*` instead of typing into the terminal.
extension DeckServerClient {
    private func appServerObject(_ method: String, _ params: [String: Any]) async throws -> [String: Any] {
        let data = try await rpcRaw(method: method, params: params)
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    /// `app_server.status`: whether the server hosts each provider's app-server and which blocks
    /// are currently attached.
    public func appServerStatus() async throws -> DeckHostedAppServerStatus {
        let result = try await appServerObject("app_server.status", [:])
        let enabled = (result["enabled"] as? Bool) ?? false
        var providers: [DeckAppServerProvider: Bool] = [:]
        if let rawProviders = result["providers"] as? [String: Any] {
            if let codex = rawProviders["codex"] as? Bool { providers[.codex] = codex }
            if let traex = rawProviders["traex"] as? Bool { providers[.traex] = traex }
        } else {
            providers[.codex] = enabled
            providers[.traex] = enabled
        }
        var attached = Set<String>()
        if let blocks = result["blocks"] as? [[String: Any]] {
            for entry in blocks {
                if let bid = entry["block_id"] as? String, !bid.isEmpty {
                    attached.insert(bid)
                }
            }
        }
        return DeckHostedAppServerStatus(enabled: enabled, providers: providers, attachedBlockIDs: attached)
    }

    /// `app_server.block`: the thread of the block's CLI (turns, pending requests, plan), nil
    /// when its CLI does not run on the server's app-server.
    public func appServerThread(blockID: String) async throws -> [String: Any]? {
        let result = try await appServerObject("app_server.block", ["block_id": blockID])
        guard (result["attached"] as? Bool) == true else { return nil }
        return result["thread"] as? [String: Any]
    }

    /// `app_server.prompt`: a new turn, or text steered into the running one (as typing into the
    /// CLI does). Images are local file paths.
    @discardableResult
    public func appServerPrompt(blockID: String, text: String, images: [String] = [], speed: String? = nil) async throws -> [String: Any] {
        try await appServerObject(
            "app_server.prompt",
            Self.appServerPromptParams(blockID: blockID, text: text, images: images, speed: speed)
        )
    }

    /// `app_server.prompt`'s parameters. `speed`: the service tier a new turn starts on ("default"
    /// or a tier id such as "priority"); the server sends it as `serviceTier` on `turn/start` and
    /// never on a steer.
    public static func appServerPromptParams(blockID: String, text: String, images: [String] = [], speed: String? = nil) -> [String: Any] {
        var params: [String: Any] = ["block_id": blockID, "text": text]
        if !images.isEmpty { params["images"] = images }
        if let speed, !speed.isEmpty { params["speed"] = speed }
        return params
    }

    /// `app_server.respond`: answers the approval or question the thread waits on (the first one
    /// when `requestID` is nil). `decision`: accept, accept_for_session, decline, cancel.
    @discardableResult
    public func appServerRespond(blockID: String, decision: String? = nil, answers: [String: [String]]? = nil,
                                 requestID: Any? = nil) async throws -> [String: Any] {
        var params: [String: Any] = ["block_id": blockID]
        if let decision { params["decision"] = decision }
        if let answers { params["answers"] = answers }
        if let requestID { params["request_id"] = requestID }
        return try await appServerObject("app_server.respond", params)
    }

    /// `app_server.interrupt`: stops the running turn.
    public func appServerInterrupt(blockID: String) async throws {
        _ = try await rpcRaw(method: "app_server.interrupt", params: ["block_id": blockID], timeout: 6)
    }

    /// Hosting is a server capability, not a property of every Codex tab.
    /// A rejected or timed-out interrupt may already have reached the model.
    /// Never follow it with a second input into a possibly different turn.
    func interruptTerminal(_ block: DeckBlockSnapshot, checkHosted: Bool, sendHint: Bool) async throws -> String {
        let id = block.block_id
        let name = (block.agent ?? block.program_name).lowercased()
        let cli = ["codex", "traex", "trae", "traecli", "trae-cli"].contains(name)
        if cli && checkHosted {
            struct Status: Decodable {
                struct Binding: Decodable { let block_id: String }
                let blocks: [Binding]
            }
            let data = try await rpcRaw(method: "app_server.status", timeout: 3)
            if try JSONDecoder().decode(Status.self, from: data).blocks.contains(where: { $0.block_id == id }) {
                try await appServerInterrupt(blockID: id)
                return "已请求中断当前轮次"
            }
        }
        if cli {
            let data = try await rpcRaw(method: "block.inspect", params: ["block_id": id], timeout: 3)
            let live = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            let current = ((live?["agent"] as? String) ?? (live?["program_name"] as? String))?.lowercased()
            guard live?["exited"] as? Int == nil, current == name else {
                throw DeckTerminalError.invalidResponse("终端程序已变化，未发送中断")
            }
        }
        // Codex consumes Ctrl+C to clear its composer when a draft is
        // present. Esc requests turn/interrupt and leaves that draft intact.
        let input = Self.keySequence(cli ? "escape" : "ctrl+c")
        // `interrupt`: the server also deletes the prompt Claude Code puts back into its input box
        // then (`fugue_conversations::interrupt`); an older server writes the key alone.
        _ = try await rpcRaw(method: "block.write", params: ["block_id": id, "data": input, "interrupt": true], timeout: 4)
        if cli && sendHint {
            // Esc has many meanings in a terminal. Only this explicit Stop
            // action should also release the server's pending prompt hint.
            _ = try? await rpcRaw(method: "block.interrupted", params: ["block_id": id], timeout: 1)
        }
        return cli ? "已向终端发送中断请求 (Esc)" : "已发送中断信号 (Ctrl+C)"
    }

    /// The decision an approval choice of the server's transcript carries (`app_server:accept`).
    public static func appServerDecision(fromSequence sequence: String) -> String? {
        guard sequence.hasPrefix("app_server:") else { return nil }
        let decision = String(sequence.dropFirst("app_server:".count))
        return decision.isEmpty ? nil : decision
    }
}
