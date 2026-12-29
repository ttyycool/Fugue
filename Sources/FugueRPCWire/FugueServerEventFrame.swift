import Foundation

/// One event frame of fugue-server (`{"seq", "event", "session_id"?, "window_id"?, "block_id"?,
/// "payload"}`), read without parsing it whole: the payload stays the bytes the server sent, for
/// the subscribers that use it to decode. Shared by Fugue Agents and the Fugue Terminal app.
public struct FugueServerEventFrame: Sendable {
    public var name: String
    /// The server's event counter (one more for each event it sends every client); nil from a
    /// frame without one (`peer.request`, or a server that predates it).
    public var seq: UInt64?
    public var sessionID: String?
    public var windowID: String?
    public var blockID: String?
    /// The payload's bytes when it is an object or an array, else `{}`.
    public var payload: Data
    /// An id field (`session_id`, `window_id`, `block_id`) held something other than a string or
    /// null. `JSONDecoder` refused such a frame; the Terminal app still drops it.
    public var hasMalformedID = false

    public init(name: String, seq: UInt64? = nil, sessionID: String? = nil, windowID: String? = nil, blockID: String? = nil,
                payload: Data = Data("{}".utf8)) {
        self.name = name
        self.seq = seq
        self.sessionID = sessionID
        self.windowID = windowID
        self.blockID = blockID
        self.payload = payload
    }

    public static func parse(_ frame: Data) -> FugueServerEventFrame? {
        FugueJSONValue.withValue(frame) { value -> FugueServerEventFrame? in
            guard let value else { return nil }
            return parse(value)
        }
    }

    /// The envelope's fields, one pass over the frame's top level.
    static func parse(_ value: FugueJSONValue) -> FugueServerEventFrame? {
        var event = FugueServerEventFrame(name: "")
        var named = false
        var fields = value.fields
        while let (key, field) = fields.next() {
            switch key {
            case "event":
                guard let name = field.string else { return nil }
                event.name = name
                named = true
            case "seq": event.seq = field.uint64
            case "session_id": event.sessionID = id(field, &event)
            case "window_id": event.windowID = id(field, &event)
            case "block_id": event.blockID = id(field, &event)
            case "payload":
                if field.isObject || field.isArray { event.payload = field.data }
            default: break
            }
        }
        guard !fields.failed, named else { return nil }
        return event
    }

    private static func id(_ field: FugueJSONValue, _ event: inout FugueServerEventFrame) -> String? {
        if let text = field.string { return text }
        if !field.isNull { event.hasMalformedID = true }
        return nil
    }
}
