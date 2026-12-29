import Darwin
import Foundation

/// The fugue-server backing a live session / window / block Deck lists: this Mac's
/// (`DeckHostConfig.localMac`) or one of the remote hosts Deck connects to itself.
public enum DeckTerminalTransport: Equatable, Hashable, Sendable {
    case fugueServer(hostID: String)
}

/// A tab (window) a server opened.
public struct DeckCreatedTab: Equatable, Sendable {
    public var blockID: String
    public var windowID: String
    public var sessionID: String
    /// `agent.launch`'s `model_replaced.used`: Codex's provider does not have the model asked for.
    public var replacedModel: String?
}

/// A session a server made, with the window it opened first.
public struct DeckCreatedSession: Equatable, Sendable {
    public var sessionID: String
    public var initialWindowID: String?
}

/// Where Fugue's Move Tab to puts a tab.
public enum DeckTabDestination: Equatable, Sendable {
    case session(String)
    case newSession
}

/// A server's answer Deck could not use, or its refusal.
public enum DeckTerminalError: LocalizedError {
    case invalidResponse(String)
    case remoteError(String)

    public var errorDescription: String? {
        switch self {
        case .invalidResponse(let msg): return "服务端响应无效：\(msg)"
        case .remoteError(let msg): return msg
        }
    }

    /// Whether the server answered that it does not have the method (an older server).
    static func isMethodNotFound(_ error: Error) -> Bool {
        let message: String
        if case DeckTerminalError.remoteError(let text)? = error as? DeckTerminalError {
            message = text
        } else {
            message = (error as NSError).localizedDescription
        }
        return message.hasPrefix("method_not_found") || message.contains("unknown method")
    }
}

/// `/tmp/fugue-<uid>`: the runtime directory Fugue and Deck share on this Mac.
public func deckDefaultRuntimeDirectory() -> String {
    "/tmp/fugue-\(getuid())"
}

/// The executable of a process on this Mac, "" when unknown.
public func deckProcessExecutablePath(pid: Int32) -> String {
    guard pid > 0 else { return "" }
    // PROC_PIDPATHINFO_MAXSIZE is 4 * MAXPATHLEN (4096) on macOS.
    var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
    let len = proc_pidpath(pid, &buffer, UInt32(buffer.count))
    guard len > 0 else { return "" }
    return String(cString: buffer)
}

extension DeckProgramStatus {
    /// A status record (`FugueEventBus.statusRecord`: string or numeric state and kind).
    public static func parse(id: String, record: [String: Any]) -> DeckProgramStatus {
        let stateInt: Int = {
            if let s = record["state"] as? String {
                switch s.lowercased() {
                case "working": return 1
                case "done": return 2
                case "blocked", "waiting", "waiting_for_user": return 3
                case "error": return 4
                default: return 0
                }
            }
            if let n = record["state"] as? NSNumber {
                return n.intValue
            }
            return 0
        }()

        let kindInt: Int = {
            if let k = record["kind"] as? String {
                switch k.lowercased() {
                case "permission": return 1
                case "question": return 2
                case "auth": return 3
                default: return 0
                }
            }
            if let n = record["kind"] as? NSNumber {
                return n.intValue
            }
            return 0
        }()

        return DeckProgramStatus(
            id: id,
            state: stateInt,
            kind: kindInt,
            progress: (record["progress"] as? NSNumber)?.intValue ?? 0,
            app: (record["app"] as? String) ?? "",
            message: (record["msg"] as? String) ?? (record["message"] as? String) ?? "",
            title: (record["title"] as? String) ?? "",
            updated_at_ms: (record["updated_at_ms"] as? NSNumber)?.int64Value ?? 0,
            seen: record["seen"] as? Bool
        )
    }
}
