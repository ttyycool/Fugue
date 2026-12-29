import Foundation
import FugueConfigurationValue
import FugueRPCWire
import FugueStatusGlyphs

// MARK: - Reading fugue-server's DTOs without JSONDecoder
//
// fugue-server's frames were decoded with `JSONDecoder`: for a 40-tab `server.state` about
// 20,700 allocations and 4.9 MB, most of them for the verbatim copy of each activity
// (`ConfigurationValue(from:)` tries Bool, Double, String and array in turn and throws for each
// miss). These readers take the fields from the bytes where they lie (`FugueJSONValue`).
//
// Each reader returns nil whenever a field is not what `JSONDecoder` would accept (a missing
// required field, a wrong type, a number out of range): `decodeServerDTO` then decodes the bytes
// with `JSONDecoder` as before, so the value (or the error) is always the one it gives. Fields
// the types do not list are skipped, as `Decodable` skips them.

/// A fugue-server DTO with a reader of its own (see above).
protocol ServerJSONReadable: Decodable {
    init?(serverJSON value: FugueJSONValue)
}

extension ServerJSONReadable {
    /// The DTO in `data`, as `JSONDecoder().decode(Self.self, from: data)` gives it (or throws).
    static func decodeServerDTO(_ data: Data) throws -> Self {
        if let read = FugueJSONValue.withValue(data, { $0.flatMap(Self.init(serverJSON:)) }) { return read }
        return try JSONDecoder().decode(Self.self, from: data)
    }
}

extension FugueJSONValue {
    // `decodeIfPresent` fields: `.some(nil)` for null, `.some(value)` for a value of the type,
    // nil (the decode fails) for anything else.
    var optionalString: String?? { isNull ? .some(nil) : string.map { .some($0) } }
    var optionalBool: Bool?? { isNull ? .some(nil) : bool.map { .some($0) } }
    var optionalInt: Int?? { isNull ? .some(nil) : int.map { .some($0) } }
    var optionalInt64: Int64?? { isNull ? .some(nil) : int64.map { .some($0) } }
    var optionalUInt64: UInt64?? { isNull ? .some(nil) : uint64.map { .some($0) } }
    var optionalUInt32: UInt32?? { isNull ? .some(nil) : uint32.map { .some($0) } }

    var int: Int? { int64.flatMap { Int(exactly: $0) } }
    var int32: Int32? { int64.flatMap { Int32(exactly: $0) } }
    var uint32: UInt32? { uint64.flatMap { UInt32(exactly: $0) } }
    var uint16: UInt16? { uint64.flatMap { UInt16(exactly: $0) } }

    /// The value as `ConfigurationValue(from:)` decodes it.
    var configurationValue: ConfigurationValue? {
        if isObject {
            // Sized once: growing a dictionary field by field reallocates it several times.
            var counted = self.fields
            var count = 0
            while counted.next() != nil { count += 1 }
            var result = [String: ConfigurationValue](minimumCapacity: count)
            var fields = self.fields
            while let (key, field) = fields.next() {
                guard let item = field.configurationValue else { return nil }
                result[key.string] = item
            }
            return fields.failed ? nil : .object(result)
        }
        if isArray {
            var result: [ConfigurationValue] = []
            var elements = self.elements
            while let element = elements.next() {
                guard let item = element.configurationValue else { return nil }
                result.append(item)
            }
            return elements.failed ? nil : .array(result)
        }
        if isString { return string.map { .string($0) } }
        if isNull { return .null }
        if let flag = bool { return .bool(flag) }
        return double.map { .number($0) }
    }
}

extension ServerProgramStatusDTO: ServerJSONReadable {
    init?(serverJSON value: FugueJSONValue) {
        var id: String?, state: Int?, kind: Int?, progress: Int?, app: String?, message: String?, title: String?
        var updated: Int64?
        var seen: Bool?
        var fields = value.fields
        while let (key, field) = fields.next() {
            switch key {
            case "id": id = field.string; if id == nil { return nil }
            case "state": state = field.int; if state == nil { return nil }
            case "kind": kind = field.int; if kind == nil { return nil }
            case "progress": progress = field.int; if progress == nil { return nil }
            case "app": app = field.string; if app == nil { return nil }
            case "message": message = field.string; if message == nil { return nil }
            case "title": title = field.string; if title == nil { return nil }
            case "updated_at_ms": updated = field.int64; if updated == nil { return nil }
            case "seen": guard let read = field.optionalBool else { return nil }; seen = read
            default: break
            }
        }
        guard !fields.failed, let id, let state, let kind, let progress, let app, let message, let title, let updated else { return nil }
        self.init(id: id, state: state, kind: kind, progress: progress, app: app, message: message, title: title,
                  updated_at_ms: updated, seen: seen)
    }

    /// A JSON object of statuses by id.
    static func dictionary(_ value: FugueJSONValue) -> [String: ServerProgramStatusDTO]? {
        var result: [String: ServerProgramStatusDTO] = [:]
        var fields = value.fields
        while let (key, field) = fields.next() {
            guard let status = ServerProgramStatusDTO(serverJSON: field) else { return nil }
            result[key.string] = status
        }
        return fields.failed ? nil : result
    }
}

extension ServerPtySizeDTO: ServerJSONReadable {
    init?(serverJSON value: FugueJSONValue) {
        var cols: UInt16?, rows: UInt16?, cellWidth: UInt32?, cellHeight: UInt32?
        var fields = value.fields
        while let (key, field) = fields.next() {
            switch key {
            case "cols": cols = field.uint16; if cols == nil { return nil }
            case "rows": rows = field.uint16; if rows == nil { return nil }
            case "cell_width": cellWidth = field.uint32; if cellWidth == nil { return nil }
            case "cell_height": cellHeight = field.uint32; if cellHeight == nil { return nil }
            default: break
            }
        }
        guard !fields.failed, let cols, let rows, let cellWidth, let cellHeight else { return nil }
        self.init(cols: cols, rows: rows, cell_width: cellWidth, cell_height: cellHeight)
    }
}

extension ServerBlockActivityDTO: ServerJSONReadable {
    init(v: UInt32, rev: UInt64, agent: String?, phase: String, since_ms: Int64, turn: UInt64, working: Working?,
         blocked: Blocked?, error: String?, background: Background?, seen: Bool, group: String?, source: String?,
         todos: AgentTodoList?, raw: ConfigurationValue) {
        self.v = v
        self.rev = rev
        self.agent = agent
        self.phase = phase
        self.since_ms = since_ms
        self.turn = turn
        self.working = working
        self.blocked = blocked
        self.error = error
        self.background = background
        self.seen = seen
        self.group = group
        self.source = source
        self.todos = todos
        self.raw = raw
    }

    init?(serverJSON value: FugueJSONValue) {
        guard value.isObject, let raw = value.configurationValue else { return nil }
        var v: UInt32?, rev: UInt64?, agent: String?, phase: String?, since: Int64?, turn: UInt64?, seen: Bool?
        var working: Working?, blocked: Blocked?, error: String?, background: Background?, group: String?, source: String?
        var todos: AgentTodoList?
        var fields = value.fields
        while let (key, field) = fields.next() {
            switch key {
            // Strict, as `decodeIfPresent` without `try?`: a wrong type fails the decode.
            case "v": guard let read = field.optionalUInt32 else { return nil }; v = read
            case "rev": guard let read = field.optionalUInt64 else { return nil }; rev = read
            case "agent": guard let read = field.optionalString else { return nil }; agent = read
            case "phase": guard let read = field.optionalString else { return nil }; phase = read
            case "since_ms": guard let read = field.optionalInt64 else { return nil }; since = read
            case "turn": guard let read = field.optionalUInt64 else { return nil }; turn = read
            case "seen": guard let read = field.optionalBool else { return nil }; seen = read
            // Lenient (`try?`): anything not as expected reads as nil.
            case "working": working = Working(serverJSON: field)
            case "blocked": blocked = Blocked(serverJSON: field)
            case "error": error = field.string
            case "background": background = Background(serverJSON: field)
            case "group": group = field.string
            case "source": source = field.string
            case "todos": todos = field.isNull ? nil : try? JSONDecoder().decode(AgentTodoList.self, from: field.data)
            default: break
            }
        }
        guard !fields.failed else { return nil }
        self.init(v: v ?? 1, rev: rev ?? 0, agent: agent, phase: phase ?? "idle", since_ms: since ?? 0, turn: turn ?? 0,
                  working: working, blocked: blocked, error: error, background: background, seen: seen ?? true,
                  group: group, source: source, todos: todos, raw: raw)
    }

    /// A `decodeIfPresent` activity field (see `FugueJSONValue.optionalString`).
    static func optional(_ field: FugueJSONValue) -> ServerBlockActivityDTO?? {
        field.isNull ? .some(nil) : ServerBlockActivityDTO(serverJSON: field).map { .some($0) }
    }
}

extension ServerBlockActivityDTO.Working {
    init?(serverJSON value: FugueJSONValue) {
        var sub: String?, message: String?
        var fields = value.fields
        while let (key, field) = fields.next() {
            switch key {
            case "sub": sub = field.string; if sub == nil { return nil }
            case "message": guard let read = field.optionalString else { return nil }; message = read
            default: break
            }
        }
        guard !fields.failed, let sub else { return nil }
        self.init(sub: sub, message: message)
    }
}

extension ServerBlockActivityDTO.Blocked {
    init?(serverJSON value: FugueJSONValue) {
        var kind: String?, detail: String?, message: String?
        var fields = value.fields
        while let (key, field) = fields.next() {
            switch key {
            case "kind": kind = field.string; if kind == nil { return nil }
            case "detail": guard let read = field.optionalString else { return nil }; detail = read
            case "message": guard let read = field.optionalString else { return nil }; message = read
            default: break
            }
        }
        guard !fields.failed, let kind else { return nil }
        self.init(kind: kind, detail: detail, message: message)
    }
}

extension ServerBlockActivityDTO.Background {
    init?(serverJSON value: FugueJSONValue) {
        var phase: String?, ownTurnOver: Bool?, agents: UInt32?, shells: UInt32?, other: UInt32?
        var fields = value.fields
        while let (key, field) = fields.next() {
            switch key {
            case "phase": phase = field.string; if phase == nil { return nil }
            case "own_turn_over": guard let read = field.optionalBool else { return nil }; ownTurnOver = read
            case "agents": guard let read = field.optionalUInt32 else { return nil }; agents = read
            case "shells": guard let read = field.optionalUInt32 else { return nil }; shells = read
            case "other": guard let read = field.optionalUInt32 else { return nil }; other = read
            default: break
            }
        }
        guard !fields.failed, let phase else { return nil }
        self.init(phase: phase, own_turn_over: ownTurnOver, agents: agents, shells: shells, other: other)
    }
}

extension ServerWindowActivityDTO: ServerJSONReadable {
    init(phase: String, since_ms: Int64, group: String?, seen: Bool, block_id_of_best: String?, raw: ConfigurationValue) {
        self.phase = phase
        self.since_ms = since_ms
        self.group = group
        self.seen = seen
        self.block_id_of_best = block_id_of_best
        self.raw = raw
    }

    init?(serverJSON value: FugueJSONValue) {
        guard value.isObject, let raw = value.configurationValue else { return nil }
        var phase: String?, since: Int64?, group: String?, seen: Bool?, best: String?
        var fields = value.fields
        while let (key, field) = fields.next() {
            switch key {
            case "phase": guard let read = field.optionalString else { return nil }; phase = read
            case "since_ms": guard let read = field.optionalInt64 else { return nil }; since = read
            case "seen": guard let read = field.optionalBool else { return nil }; seen = read
            case "group": group = field.string
            case "block_id_of_best": best = field.string
            default: break
            }
        }
        guard !fields.failed else { return nil }
        self.init(phase: phase ?? "idle", since_ms: since ?? 0, group: group, seen: seen ?? true, block_id_of_best: best, raw: raw)
    }

    static func optional(_ field: FugueJSONValue) -> ServerWindowActivityDTO?? {
        field.isNull ? .some(nil) : ServerWindowActivityDTO(serverJSON: field).map { .some($0) }
    }
}

extension ServerActivityChangedDTO: ServerJSONReadable {
    init?(serverJSON value: FugueJSONValue) {
        var blockID: String?, sessionID: String?, windowID: String?
        var activity: ServerBlockActivityDTO?, windowActivity: ServerWindowActivityDTO?, prev: Prev?
        var fields = value.fields
        while let (key, field) = fields.next() {
            switch key {
            case "block_id": blockID = field.string; if blockID == nil { return nil }
            case "session_id": sessionID = field.string; if sessionID == nil { return nil }
            case "window_id": windowID = field.string; if windowID == nil { return nil }
            case "activity": activity = ServerBlockActivityDTO(serverJSON: field); if activity == nil { return nil }
            case "window_activity": guard let read = ServerWindowActivityDTO.optional(field) else { return nil }; windowActivity = read
            case "prev": prev = Prev(serverJSON: field); if prev == nil { return nil }
            default: break
            }
        }
        guard !fields.failed, let blockID, let sessionID, let windowID, let activity, let prev else { return nil }
        self.init(block_id: blockID, session_id: sessionID, window_id: windowID, activity: activity,
                  window_activity: windowActivity, prev: prev)
    }
}

extension ServerActivityChangedDTO.Prev {
    init?(serverJSON value: FugueJSONValue) {
        var phase: String?, since: Int64?, turn: UInt64?
        var fields = value.fields
        while let (key, field) = fields.next() {
            switch key {
            case "phase": phase = field.string; if phase == nil { return nil }
            case "since_ms": since = field.int64; if since == nil { return nil }
            case "turn": turn = field.uint64; if turn == nil { return nil }
            default: break
            }
        }
        guard !fields.failed, let phase, let since, let turn else { return nil }
        self.init(phase: phase, since_ms: since, turn: turn)
    }
}

extension ServerBlockMetaDTO: ServerJSONReadable {
    init?(serverJSON value: FugueJSONValue) {
        var blockID: String?, title: String?, label: String?, program: String?, cwd: String?
        var pid: Int32?, group: Int32?, exited: Int?, statuses: [String: ServerProgramStatusDTO]?
        var ptySize: ServerPtySizeDTO?, activity: ServerBlockActivityDTO?, agent: String?, agentTitle: String?, agentCommand: ServerAgentCommandDTO?
        var fields = value.fields
        while let (key, field) = fields.next() {
            switch key {
            case "block_id": blockID = field.string; if blockID == nil { return nil }
            case "title": title = field.string; if title == nil { return nil }
            case "program_name": program = field.string; if program == nil { return nil }
            case "cwd": cwd = field.string; if cwd == nil { return nil }
            case "pid": pid = field.int32; if pid == nil { return nil }
            case "foreground_group": group = field.int32; if group == nil { return nil }
            case "statuses": statuses = ServerProgramStatusDTO.dictionary(field); if statuses == nil { return nil }
            case "label": guard let read = field.optionalString else { return nil }; label = read
            case "exited": guard let read = field.optionalInt else { return nil }; exited = read
            case "pty_size":
                if field.isNull {
                    ptySize = nil
                } else {
                    ptySize = ServerPtySizeDTO(serverJSON: field)
                    if ptySize == nil { return nil }
                }
            case "activity": guard let read = ServerBlockActivityDTO.optional(field) else { return nil }; activity = read
            case "agent": guard let read = field.optionalString else { return nil }; agent = read
            case "agent_title": guard let read = field.optionalString else { return nil }; agentTitle = read
            case "agent_command" where !field.isNull:
                agentCommand = ServerAgentCommandDTO(serverJSON: field)
                if agentCommand == nil { return nil }
            default: break
            }
        }
        guard !fields.failed, let blockID, let title, let program, let cwd, let pid, let group, let statuses else { return nil }
        self.init(block_id: blockID, title: title, label: label, program_name: program, cwd: cwd, pid: pid,
                  foreground_group: group, exited: exited, statuses: statuses, pty_size: ptySize, activity: activity,
                  agent: agent, agent_title: agentTitle, agent_command: agentCommand)
    }
}

/// `window.muted_changed`'s payload.
struct ServerWindowMutedDTO: Decodable, Equatable, ServerJSONReadable {
    var window_id: String
    var muted: Bool

    init(window_id: String, muted: Bool) {
        self.window_id = window_id
        self.muted = muted
    }

    init?(serverJSON value: FugueJSONValue) {
        var windowID: String?, muted: Bool?
        var fields = value.fields
        while let (key, field) = fields.next() {
            switch key {
            case "window_id": windowID = field.string; if windowID == nil { return nil }
            case "muted": muted = field.bool; if muted == nil { return nil }
            default: break
            }
        }
        guard !fields.failed, let windowID, let muted else { return nil }
        self.init(window_id: windowID, muted: muted)
    }

    static func read(_ payload: Data) -> ServerWindowMutedDTO? { try? decodeServerDTO(payload) }
}

// MARK: - server.state, session.view, window.new, block.split

extension ServerBlockSnapshotDTO: ServerJSONReadable {
    init?(serverJSON value: FugueJSONValue) {
        var blockID: String?, windowID: String?, sessionID: String?, title: String?, label: String?, program: String?
        var cwd: String?, cols: UInt16?, rows: UInt16?, cellWidth: UInt32?, cellHeight: UInt32?, pid: Int32?
        var group: Int32?, starting: Bool?, exited: Int?, outputSeq: UInt64?, statuses: [String: ServerProgramStatusDTO]?
        var activity: ServerBlockActivityDTO?, agent: String?, agentTitle: String?, agentCommand: ServerAgentCommandDTO?
        var fields = value.fields
        while let (key, field) = fields.next() {
            switch key {
            case "block_id": blockID = field.string; if blockID == nil { return nil }
            case "window_id": windowID = field.string; if windowID == nil { return nil }
            case "session_id": sessionID = field.string; if sessionID == nil { return nil }
            case "title": title = field.string; if title == nil { return nil }
            case "program_name": program = field.string; if program == nil { return nil }
            case "cwd": cwd = field.string; if cwd == nil { return nil }
            case "cols": cols = field.uint16; if cols == nil { return nil }
            case "rows": rows = field.uint16; if rows == nil { return nil }
            case "cell_width": cellWidth = field.uint32; if cellWidth == nil { return nil }
            case "cell_height": cellHeight = field.uint32; if cellHeight == nil { return nil }
            case "pid": pid = field.int32; if pid == nil { return nil }
            case "foreground_group": group = field.int32; if group == nil { return nil }
            case "starting": starting = field.bool; if starting == nil { return nil }
            case "output_seq": outputSeq = field.uint64; if outputSeq == nil { return nil }
            case "statuses": statuses = ServerProgramStatusDTO.dictionary(field); if statuses == nil { return nil }
            case "label": guard let read = field.optionalString else { return nil }; label = read
            case "exited": guard let read = field.optionalInt else { return nil }; exited = read
            case "activity": guard let read = ServerBlockActivityDTO.optional(field) else { return nil }; activity = read
            case "agent": guard let read = field.optionalString else { return nil }; agent = read
            case "agent_title": guard let read = field.optionalString else { return nil }; agentTitle = read
            case "agent_command" where !field.isNull:
                agentCommand = ServerAgentCommandDTO(serverJSON: field)
                if agentCommand == nil { return nil }
            default: break
            }
        }
        guard !fields.failed, let blockID, let windowID, let sessionID, let title, let program, let cwd, let cols, let rows,
              let cellWidth, let cellHeight, let pid, let group, let starting, let outputSeq, let statuses else { return nil }
        self.init(block_id: blockID, window_id: windowID, session_id: sessionID, title: title, label: label,
                  program_name: program, cwd: cwd, cols: cols, rows: rows, cell_width: cellWidth, cell_height: cellHeight,
                  pid: pid, foreground_group: group, starting: starting, exited: exited, output_seq: outputSeq,
                  statuses: statuses, activity: activity, agent: agent, agent_title: agentTitle, agent_command: agentCommand)
    }
}

extension ServerLayoutNodeDTO: ServerJSONReadable {
    init?(serverJSON value: FugueJSONValue) {
        var type: String?, blockID: String?, splitID: String?, axis: String?, ratio: Double?
        var first: ServerLayoutNodeDTO?, second: ServerLayoutNodeDTO?
        // A split's children are read only for a split, as its Decodable init reads them.
        var firstField: FugueJSONValue?, secondField: FugueJSONValue?
        var fields = value.fields
        while let (key, field) = fields.next() {
            switch key {
            case "type": type = field.string; if type == nil { return nil }
            case "block_id": blockID = field.string
            case "split_id": splitID = field.string
            case "axis": axis = field.string
            case "ratio": ratio = field.double
            case "first": firstField = field
            case "second": secondField = field
            default: break
            }
        }
        guard !fields.failed, let type else { return nil }
        if type == "split" {
            guard let splitID, let axis, let ratio, let firstField, let secondField else { return nil }
            first = ServerLayoutNodeDTO(serverJSON: firstField)
            second = ServerLayoutNodeDTO(serverJSON: secondField)
            guard let first, let second else { return nil }
            self = .split(splitID: splitID, axis: axis, ratio: ratio, first: first, second: second)
        } else {
            guard let blockID else { return nil }
            self = .terminal(blockID: blockID)
        }
    }
}

extension ServerFloatingLayerDTO: ServerJSONReadable {
    init?(serverJSON value: FugueJSONValue) {
        var layerID: String?, layout: ServerLayoutNodeDTO?, x: Double?, y: Double?, width: Double?, height: Double?
        var minimized: Bool?, anchors: [ServerDockAnchorDTO]?
        var fields = value.fields
        while let (key, field) = fields.next() {
            switch key {
            case "layer_id": layerID = field.string; if layerID == nil { return nil }
            case "layout": layout = ServerLayoutNodeDTO(serverJSON: field); if layout == nil { return nil }
            case "x": x = field.double; if x == nil { return nil }
            case "y": y = field.double; if y == nil { return nil }
            case "width": width = field.double; if width == nil { return nil }
            case "height": height = field.double; if height == nil { return nil }
            case "minimized": minimized = field.bool; if minimized == nil { return nil }
            case "anchors":
                var list: [ServerDockAnchorDTO] = []
                var elements = field.elements
                while let element = elements.next() {
                    guard let anchor = ServerDockAnchorDTO(serverJSON: element) else { return nil }
                    list.append(anchor)
                }
                if elements.failed { return nil }
                anchors = list
            default: break
            }
        }
        guard !fields.failed, let layerID, let layout, let x, let y, let width, let height, let minimized else { return nil }
        self.init(layer_id: layerID, layout: layout, x: x, y: y, width: width, height: height, minimized: minimized,
                  anchors: anchors)
    }
}

extension ServerDockAnchorDTO: ServerJSONReadable {
    init?(serverJSON value: FugueJSONValue) {
        var blockID: String?, splitID: String?, axis: String?, ratio: Double?, before: Bool?, siblings: [String]?
        var fields = value.fields
        while let (key, field) = fields.next() {
            switch key {
            case "block_id": blockID = field.string; if blockID == nil { return nil }
            case "split_id": splitID = field.string; if splitID == nil { return nil }
            case "axis": axis = field.string; if axis == nil { return nil }
            case "ratio": ratio = field.double; if ratio == nil { return nil }
            case "before": before = field.bool; if before == nil { return nil }
            case "siblings":
                var list: [String] = []
                var elements = field.elements
                while let element = elements.next() {
                    guard let id = element.string else { return nil }
                    list.append(id)
                }
                if elements.failed { return nil }
                siblings = list
            default: break
            }
        }
        guard !fields.failed, let blockID, let splitID, let axis, let ratio, let before, let siblings else { return nil }
        self.init(block_id: blockID, split_id: splitID, axis: axis, ratio: ratio, before: before, siblings: siblings)
    }
}

extension ServerWindowSnapshotDTO: ServerJSONReadable {
    init?(serverJSON value: FugueJSONValue) {
        var windowID: String?, sessionID: String?, label: String?, focused: String?, layout: ServerLayoutNodeDTO?
        var floating: [ServerFloatingLayerDTO]?, zoomed: String?, blocks: [ServerBlockSnapshotDTO]?
        var activity: ServerWindowActivityDTO?, muted: Bool?, recentFocus: [String]?
        var fields = value.fields
        while let (key, field) = fields.next() {
            switch key {
            case "window_id": windowID = field.string; if windowID == nil { return nil }
            case "session_id": sessionID = field.string; if sessionID == nil { return nil }
            case "label": label = field.string; if label == nil { return nil }
            case "focused_block_id": focused = field.string; if focused == nil { return nil }
            case "layout": layout = ServerLayoutNodeDTO(serverJSON: field); if layout == nil { return nil }
            case "floating":
                var list: [ServerFloatingLayerDTO] = []
                var elements = field.elements
                while let element = elements.next() {
                    guard let layer = ServerFloatingLayerDTO(serverJSON: element) else { return nil }
                    list.append(layer)
                }
                if elements.failed { return nil }
                floating = list
            case "blocks":
                var list: [ServerBlockSnapshotDTO] = []
                var elements = field.elements
                while let element = elements.next() {
                    guard let block = ServerBlockSnapshotDTO(serverJSON: element) else { return nil }
                    list.append(block)
                }
                if elements.failed { return nil }
                blocks = list
            case "zoomed_block_id": guard let read = field.optionalString else { return nil }; zoomed = read
            case "activity": guard let read = ServerWindowActivityDTO.optional(field) else { return nil }; activity = read
            case "muted": guard let read = field.optionalBool else { return nil }; muted = read
            case "recent_focus":
                var list: [String] = []
                var elements = field.elements
                while let element = elements.next() {
                    guard let id = element.string else { return nil }
                    list.append(id)
                }
                if elements.failed { return nil }
                recentFocus = list
            default: break
            }
        }
        guard !fields.failed, let windowID, let sessionID, let label, let focused, let layout, let floating,
              let blocks else { return nil }
        self.init(window_id: windowID, session_id: sessionID, label: label, focused_block_id: focused, layout: layout,
                  floating: floating, zoomed_block_id: zoomed, blocks: blocks, activity: activity, muted: muted,
                  recent_focus: recentFocus)
    }
}

extension ServerSessionSnapshotDTO: ServerJSONReadable {
    init?(serverJSON value: FugueJSONValue) {
        var sessionID: String?, label: String?, cwd: String?, active: String?, revision: UInt64?
        var windows: [ServerWindowSnapshotDTO]?
        var fields = value.fields
        while let (key, field) = fields.next() {
            switch key {
            case "session_id": sessionID = field.string; if sessionID == nil { return nil }
            case "label": label = field.string; if label == nil { return nil }
            case "cwd": cwd = field.string; if cwd == nil { return nil }
            case "revision": revision = field.uint64; if revision == nil { return nil }
            case "active_window_id": guard let read = field.optionalString else { return nil }; active = read
            case "windows":
                var list: [ServerWindowSnapshotDTO] = []
                var elements = field.elements
                while let element = elements.next() {
                    guard let window = ServerWindowSnapshotDTO(serverJSON: element) else { return nil }
                    list.append(window)
                }
                if elements.failed { return nil }
                windows = list
            default: break
            }
        }
        guard !fields.failed, let sessionID, let label, let cwd, let revision, let windows else { return nil }
        self.init(session_id: sessionID, label: label, cwd: cwd, active_window_id: active, revision: revision, windows: windows)
    }
}

extension ServerStateSnapshotDTO: ServerJSONReadable {
    init?(serverJSON value: FugueJSONValue) {
        var protocolVersion: UInt32?, pid: UInt32?, version: String?, sessions: [ServerSessionSnapshotDTO]?
        var fields = value.fields
        while let (key, field) = fields.next() {
            switch key {
            case "protocol": protocolVersion = field.uint32; if protocolVersion == nil { return nil }
            case "server_pid": pid = field.uint32; if pid == nil { return nil }
            case "version": version = field.string; if version == nil { return nil }
            case "sessions":
                var list: [ServerSessionSnapshotDTO] = []
                var elements = field.elements
                while let element = elements.next() {
                    guard let session = ServerSessionSnapshotDTO(serverJSON: element) else { return nil }
                    list.append(session)
                }
                if elements.failed { return nil }
                sessions = list
            default: break
            }
        }
        guard !fields.failed, let protocolVersion, let pid, let version, let sessions else { return nil }
        self.init(protocolVersion: protocolVersion, server_pid: pid, version: version, sessions: sessions)
    }
}

// MARK: - The kept state (`FugueServerStateMirror`)

extension ServerBlockSnapshotDTO: FugueMirroredBlock {}
extension ServerWindowSnapshotDTO: FugueMirroredWindow {}

extension ServerSessionSnapshotDTO: FugueMirroredSession {
    static func blockMetaChange(_ payload: Data) -> FugueMirrorChange<ServerBlockSnapshotDTO>? {
        guard let meta = try? ServerBlockMetaDTO.decodeServerDTO(payload) else { return nil }
        return FugueMirrorChange(id: meta.block_id) { block in
            block.title = meta.title
            block.label = meta.label
            block.program_name = meta.program_name
            block.cwd = meta.cwd
            block.pid = meta.pid
            block.foreground_group = meta.foreground_group
            block.exited = meta.exited
            block.statuses = meta.statuses
            block.activity = meta.activity
            block.agent = meta.agent
            block.agent_title = meta.agent_title
            block.agent_command = meta.agent_command
        }
    }

    static func activityChange(_ payload: Data) -> FugueMirrorActivityChange<ServerWindowSnapshotDTO>? {
        guard let change = try? ServerActivityChangedDTO.decodeServerDTO(payload) else { return nil }
        return FugueMirrorActivityChange(blockID: change.block_id, windowID: change.window_id,
                                         block: { $0.activity = change.activity },
                                         window: { $0.activity = change.window_activity })
    }
}
