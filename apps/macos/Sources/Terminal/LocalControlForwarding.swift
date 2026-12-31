import Foundation
import FugueControlProtocol

/// A block method answered by the fugue-server that runs the terminal, over the connection
/// Fugue already holds to it. A remote host's agent writes its log and its git repository on
/// that host, so only its own server can read them; a client of this Mac's control socket
/// (Fugue Agents) gets them here.
struct LocalControlForwardedCall {
    /// What a `fugue do` script waits for on the main thread.
    static let inProcessTimeout: TimeInterval = 4
    /// What a control socket client waits for: the server reads the agent's log, over SSH or a relay.
    static let socketTimeout: TimeInterval = 10

    let client: FugueServerClient?
    /// The server's RPC, such as `block.transcript`.
    let method: String
    let params: [String: Any]
    /// The answer Fugue gave itself on the main thread (a terminal no fugue-server hosts);
    /// nothing is sent then.
    var answered: [String: Any]? = nil

    /// The server's result, as JSON values. Blocks until it answers.
    func perform(timeout: TimeInterval) throws -> Any {
        if let answered { return answered }
        guard let client else { throw LocalControlFailure("conflict: no fugue-server hosts this terminal") }
        let data: Data
        do {
            data = try client.callRaw(method: method, params: params, timeout: timeout)
        } catch {
            throw LocalControlFailure("conflict: the terminal's server did not answer " + method + ": " + error.localizedDescription)
        }
        return try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    }
}

extension LocalControlRouter {
    /// Block methods the terminal's own server answers (`block.<name>` there).
    static let forwardedBlockMethods: Set<String> = Set(["transcript", "git_status", "list_files", "read_file", "turn_image"])
        .union(activityBlockMethods)

    /// The server's activity methods (`activity.v1`), forwarded to the block's server so Fugue
    /// Deck reaches it through Fugue, for this Mac's terminals and remote hosts' alike:
    /// `mark_seen` (the block was shown while the user looked), `acknowledge` (the user acted on
    /// it), `prompt_sent` (a client typed a prompt for the user), `interrupted`,
    /// `report_activity` (an app-server thread linked to the tab), `activity` (with `debug`) and
    /// `todos` (the agent's to-do list and its items' status changes, `activity.todos`).
    static let activityBlockMethods: Set<String> = [
        "mark_seen", "acknowledge", "prompt_sent", "interrupted", "report_activity", "activity", "todos"
    ]

    /// The forwarded block method a `call` request names (`block.method` with `method`, or
    /// `com.superlogical.terminal.<name>`), or nil for any other request.
    static func forwardedBlockMethod(of request: LocalControlRequest) -> String? {
        guard request.op == "call", let method = request.method else { return nil }
        let name: String?
        let terminalPrefix = LocalControlAPICatalog.terminalCreator + "."
        if method == "block.method", case .string(let inner)? = request.args?["method"] {
            name = inner
        } else if method.hasPrefix(terminalPrefix) {
            name = String(method.dropFirst(terminalPrefix.count))
        } else {
            name = nil
        }
        return name.flatMap { forwardedBlockMethods.contains($0) ? $0 : nil }
    }

    /// Resolves a forwarded `call` request to its server and RPC. Main thread; the caller
    /// performs it elsewhere.
    func forwardedCall(for request: LocalControlRequest) throws -> LocalControlForwardedCall {
        precondition(Thread.isMainThread)
        guard let delegate, !delegate.terminationPending else { throw LocalControlFailure("Fugue is closing") }
        guard let name = Self.forwardedBlockMethod(of: request) else {
            throw LocalControlFailure("bad_request: not a forwarded block method")
        }
        let args = (request.args ?? [:]).mapValues(\.jsonObjectValue)
        if request.method == "block.method" {
            var inner = (args["args"] as? [String: Any]) ?? [:]
            if inner["block_id"] == nil { inner["block_id"] = args["block_id"] }
            return try forwardedCall(name, inner)
        }
        return try forwardedCall(name, args)
    }

    /// `name` for the block `args["block_id"]`, with the method's other arguments (`rel_path`).
    func forwardedCall(_ name: String, _ args: [String: Any]) throws -> LocalControlForwardedCall {
        guard let raw = args["block_id"] as? String, !raw.isEmpty else {
            throw LocalControlFailure("bad_request: block_id is required")
        }
        let (_, pane) = try target(LocalControlRequest(op: "whoami", block: raw))
        let fugueBlockID = "block:" + pane.id.uuidString
        if Self.activityBlockMethods.contains(name) {
            if !pane.usesServerActivity && (name == "mark_seen" || name == "acknowledge") {
                // No server activity: Fugue's own (legacy) seen and acknowledge for its pane.
                var changed = false
                if name == "mark_seen" {
                    changed = pane.unseenStatus != nil
                    pane.markStatusesSeen(reportingToServer: false)
                } else {
                    changed = pane.statuses.values.contains { $0.state == 2 || $0.state == 4 }
                    pane.acknowledge()
                }
                // A server that predates activity still keeps "seen" for its own records.
                guard name == "mark_seen", let client = pane.serverClient, let serverBlockID = pane.serverBlockID,
                      client.isConnected else {
                    return LocalControlForwardedCall(client: nil, method: "block." + name, params: [:],
                                                     answered: ["block_id": fugueBlockID, "changed": changed])
                }
                return LocalControlForwardedCall(client: client, method: "block.mark_seen", params: ["block_id": serverBlockID])
            }
        }
        guard let client = pane.serverClient, let serverBlockID = pane.serverBlockID else {
            throw LocalControlFailure("conflict: this terminal runs in Fugue itself; no fugue-server hosts it")
        }
        guard client.isConnected else {
            throw LocalControlFailure("conflict: the terminal's server is not connected")
        }
        var params: [String: Any] = [:]
        for (key, value) in args where key != "block_id" && key != "method" { params[key] = value }
        params["block_id"] = serverBlockID
        return LocalControlForwardedCall(client: client, method: "block." + name, params: params)
    }
}
