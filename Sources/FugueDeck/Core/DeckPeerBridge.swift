import Darwin
import Foundation

/// Lets agents on a remote host reach this Mac's terminals: `fugue --host mac ls` on a devbox.
///
/// The Mac is usually behind NAT, so the devbox cannot connect to it. Deck already keeps a
/// WebSocket open to each remote `fugue-server`; for a host the user allowed, it registers there
/// as the peer `mac`, and the server passes `peer.request` events down that connection. Deck
/// answers each one from this Mac's fugue-server (its `control` RPC, which takes the same op
/// requests as the `fugue` CLI) and replies with `peer.reply`.
///
/// Only reading and typing pass: listing terminals, reading a screen, typing text and sending
/// keys, each naming its terminal. Everything else (closing tabs, Lua, settings) is refused.
public enum DeckPeerBridge {
    /// The name this Mac registers under: `fugue --host mac …`.
    public static let peerName = "mac"

    public static let allowedOps: Set<String> = ["list", "capture", "send", "send-key"]

    public struct Refusal: Error, Equatable {
        public var message: String
    }

    /// The request reduced to the fields its op uses, or a refusal.
    public static func sanitized(_ request: [String: Any]) throws -> [String: Any] {
        guard let op = request["op"] as? String else { throw Refusal(message: "the request has no op") }
        guard allowedOps.contains(op) else {
            throw Refusal(message: "this Mac only allows ls, capture, send and send-key from remote hosts (not '\(op)')")
        }
        var clean: [String: Any] = ["op": op]
        if op == "list" {
            if let session = request["session"] as? String { clean["session"] = session }
            return clean
        }
        guard let block = request["block"] as? String, !block.isEmpty else {
            throw Refusal(message: "\(op) on this Mac needs -b BLOCK (ids: `fugue --host \(peerName) ls`)")
        }
        clean["block"] = block
        if op == "send" || op == "send-key" {
            guard let text = request["text"] as? String, !text.isEmpty else {
                throw Refusal(message: "\(op) needs text")
            }
            clean["text"] = text
        }
        return clean
    }

    /// Answers one request with this Mac's fugue-server (`server`, nil when Deck is not connected
    /// to it).
    public static func answer(_ request: [String: Any], server: DeckServerClient?) async -> Result<[String: Any], Refusal> {
        do {
            let clean = try sanitized(request)
            guard let server, server.isConnected else { throw Refusal(message: "fugue-server is not running on this Mac") }
            let data = try await server.rpcRaw(method: "control", params: ["request": clean])
            var reply = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
            reply.removeValue(forKey: "ok")
            reply.removeValue(forKey: "protocol")
            return .success(reply)
        } catch let refusal as Refusal {
            return .failure(refusal)
        } catch {
            return .failure(Refusal(message: error.localizedDescription))
        }
    }
}
