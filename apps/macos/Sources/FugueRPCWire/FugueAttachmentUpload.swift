import Foundation

/// A file of this Mac for an agent on another machine, sent to that machine's fugue-server
/// (`attachment.save`, `fugue_conversations::attachments`): the server keeps it and the prompt
/// names its path there. Sent in pieces, so a relay passes each on and a terminal's own traffic
/// goes on between two of them:
///
///     while let piece = upload.next { try upload.take(call(piece)) }
public struct FugueAttachmentUpload {
    public static let feature = "attachments.v1"
    public static let method = "attachment.save"
    /// What the server takes at most.
    public static let maxBytes = 12 * 1024 * 1024
    static let pieceBytes = 256 * 1024

    private let name: String
    private let data: Data
    private var sent = 0
    /// The file on the other machine, once it is all there.
    public private(set) var path: String?
    private var kept: String?

    public init(name: String, data: Data) {
        self.name = name
        self.data = data
    }

    /// The parameters of the next request; nil once the file is there.
    public var next: [String: Any]? {
        guard path == nil else { return nil }
        let start = data.startIndex + sent
        let piece = data[start..<min(start + Self.pieceBytes, data.endIndex)].base64EncodedString()
        guard let kept else { return ["name": name, "data": piece] }
        return ["path": kept, "offset": sent, "data": piece]
    }

    private struct Reply: Decodable {
        var path: String
        var size: Int
    }

    public enum Failure: Error { case badReply }

    /// The server's answer to `next`.
    public mutating func take(_ reply: Data) throws {
        let reply = try JSONDecoder().decode(Reply.self, from: reply)
        // The path is typed into a terminal.
        guard reply.size == min(sent + Self.pieceBytes, data.count), !reply.path.isEmpty,
              !reply.path.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else { throw Failure.badReply }
        kept = reply.path
        sent = reply.size
        if sent == data.count { path = reply.path }
    }
}
