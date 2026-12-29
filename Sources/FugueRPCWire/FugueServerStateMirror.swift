import Foundation

// MARK: - The kept `server.state`, applied events to

/// A session of `server.state` as a client keeps it (Deck's `DeckSessionSnapshot`, the Terminal
/// app's `ServerSessionSnapshotDTO`). Each client reads an event's payload with its own types.
public protocol FugueMirroredSession: Equatable {
    associatedtype Window: FugueMirroredWindow
    var session_id: String { get }
    var label: String { get set }
    var active_window_id: String? { get set }
    var windows: [Window] { get set }

    /// `block.meta_changed`'s payload: the terminal it names (nil: the event's `block_id`) and
    /// the change to its listing (title, label, program, cwd, pid, foreground group, exit,
    /// statuses, activity, agent and its title). nil when the payload cannot be read.
    static func blockMetaChange(_ payload: Data) -> FugueMirrorChange<Window.Block>?
    /// `block.activity_changed`'s payload: the terminal's new activity, and its tab's rollup.
    static func activityChange(_ payload: Data) -> FugueMirrorActivityChange<Window>?
}

public protocol FugueMirroredWindow: Equatable {
    associatedtype Block: FugueMirroredBlock
    var window_id: String { get }
    var label: String { get set }
    var muted: Bool? { get set }
    var focused_block_id: String { get set }
    var blocks: [Block] { get set }
}

public protocol FugueMirroredBlock: Equatable {
    var block_id: String { get }
}

/// What an event's payload changes in one listed item.
public struct FugueMirrorChange<Item> {
    /// The terminal (or tab) the payload names; nil when it names none (the event's id then).
    public var id: String?
    public var apply: (inout Item) -> Void

    public init(id: String?, apply: @escaping (inout Item) -> Void) {
        self.id = id
        self.apply = apply
    }
}

/// `block.activity_changed`: the terminal's activity and its tab's rollup.
public struct FugueMirrorActivityChange<Window: FugueMirroredWindow> {
    public var blockID: String?
    public var windowID: String?
    public var block: (inout Window.Block) -> Void
    public var window: (inout Window) -> Void

    public init(blockID: String?, windowID: String?, block: @escaping (inout Window.Block) -> Void,
                window: @escaping (inout Window) -> Void) {
        self.blockID = blockID
        self.windowID = windowID
        self.block = block
        self.window = window
    }
}

/// The last `server.state` of a server, kept up to date from its events. Shared by Fugue Agents
/// (each host's listing) and the Fugue Terminal app (the sessions its windows show).
///
/// Clients used to take the whole `server.state` again (and decode it, about 3.6 MB of
/// allocations for 40 tabs) after every event. The events carry what changed: a terminal's
/// metadata (title, label, program, statuses, activity, agent and its title), a terminal's and its
/// tab's activity, a tab's label or mute, a session's label, which tab and terminal are focused.
/// Those are applied to the kept state.
///
/// What cannot be applied:
/// - tabs or terminals opened, closed, moved or reordered, a layout change, a terminal or tab the
///   kept session does not list: that session must be taken again (`session(_:)` gives none
///   until then; `current()` gives no whole state);
/// - sessions created, closed or reordered: the kept list is no longer the server's whole list
///   (`current()` gives none; each kept session still stands for itself);
/// - an event the mirror does not know, a gap in the server's event counter, or a server that
///   sends none: nothing kept is used again until taken anew.
/// A kept state (or session) older than `maxAge` is not used either: a bound on how long
/// anything the server changes without an event could go unseen.
public struct FugueServerStateMirror<Session: FugueMirroredSession> {
    public enum Outcome: Equatable {
        /// Nothing listed changed.
        case unchanged
        case changed
        /// The event cannot be applied.
        case needsFullState
    }

    /// The longest a kept state is used without taking it again.
    public static var maxAge: TimeInterval { 60 }

    /// Events that change nothing `server.state` lists (`FugueServerEventNames.changingNoState`).
    public static var eventsThatChangeNoState: Set<String> { FugueServerEventNames.changingNoState }

    /// The sessions kept, in the server's order; nil when none are.
    public private(set) var sessions: [Session]?
    /// `sessions` is the server's whole list (taken whole, and no session came or went since).
    private var listComplete = false
    /// Sessions an event could not be applied to.
    private var staleSessions: Set<String> = []
    private var sessionTakenAt: [String: Date] = [:]
    public private(set) var lastSeq: UInt64?
    public private(set) var fetchedAt = Date.distantPast
    /// How many times the whole state was taken (tests).
    public private(set) var fullFetches = 0
    /// How many times one session was taken (tests).
    public private(set) var sessionFetches = 0
    private var fetching = 0
    private var heardWhileFetching: [FugueServerEventFrame] = []
    private var lostWhileFetching = false
    private var sessionFetching: [String: (count: Int, heard: [FugueServerEventFrame], lost: Bool)] = [:]

    /// Terminal changes (`block.meta_changed`, `block.activity_changed`) are only noted as they
    /// come, the latest of each kind per terminal, and read and applied when the kept state is
    /// asked for. For a client that asks rarely (the Terminal app, which hears each terminal's
    /// metadata on its own stream): a terminal that changes a hundred times between two asks is
    /// read once. `receive` then tells nothing about whether such a change changed anything.
    public let defersTerminalChanges: Bool
    private var deferred: [String: DeferredTerminal] = [:]
    private var deferredCounter: UInt64 = 0
    /// The session of each kept terminal (when deferring): an event is noted without a search.
    private var sessionOfBlock: [String: String] = [:]

    private struct DeferredTerminal {
        var sessionID: String
        var meta: (order: UInt64, event: FugueServerEventFrame)?
        var activity: (order: UInt64, event: FugueServerEventFrame)?
    }

    public init(defersTerminalChanges: Bool = false) {
        self.defersTerminalChanges = defersTerminalChanges
    }

    /// The kept state, when it can stand for the server's whole state.
    public mutating func current(now: Date = Date()) -> [Session]? {
        guard sessions != nil, listComplete, now.timeIntervalSince(fetchedAt) < Self.maxAge else { return nil }
        settleDeferred(session: nil)
        guard staleSessions.isEmpty else { return nil }
        return sessions
    }

    /// The kept session `id`, when it can stand for the server's.
    public mutating func session(_ id: String, now: Date = Date()) -> Session? {
        guard sessions != nil, !staleSessions.contains(id), let at = sessionTakenAt[id],
              now.timeIntervalSince(at) < Self.maxAge else { return nil }
        settleDeferred(session: id)
        guard !staleSessions.contains(id) else { return nil }
        return sessions?.first { $0.session_id == id }
    }

    /// Applies the deferred terminal changes of session `id` (all for nil), in the order they came.
    private mutating func settleDeferred(session id: String?) {
        guard !deferred.isEmpty, var listed = sessions else { return }
        var due: [(order: UInt64, event: FugueServerEventFrame, sessionID: String)] = []
        for (blockID, terminal) in deferred where id == nil || terminal.sessionID == id {
            if let meta = terminal.meta { due.append((meta.order, meta.event, terminal.sessionID)) }
            if let activity = terminal.activity { due.append((activity.order, activity.event, terminal.sessionID)) }
            deferred.removeValue(forKey: blockID)
        }
        guard !due.isEmpty else { return }
        due.sort { $0.order < $1.order }
        for item in due where Self.apply(item.event, to: &listed) == .needsFullState {
            staleSessions.insert(item.sessionID)
        }
        sessions = listed
    }

    /// Notes a terminal change to apply later; false when the kept state does not list the terminal.
    private mutating func deferTerminalChange(_ event: FugueServerEventFrame) -> Bool {
        guard let blockID = event.blockID, let sessionID = sessionOfBlock[blockID] else { return false }
        deferredCounter &+= 1
        var terminal = deferred[blockID] ?? DeferredTerminal(sessionID: sessionID)
        if event.name == "block.meta_changed" {
            terminal.meta = (deferredCounter, event)
        } else {
            terminal.activity = (deferredCounter, event)
        }
        deferred[blockID] = terminal
        return true
    }

    /// An event as it arrives. True when what is listed changed (or must be taken again), so a
    /// refresh is due.
    public mutating func receive(_ event: FugueServerEventFrame) -> Bool {
        var lost = false
        if let seq = event.seq {
            if let last = lastSeq, seq != last &+ 1 { lost = true }
            lastSeq = seq
        } else if !FugueServerEventNames.withoutCounter.contains(event.name) {
            // A server without an event counter: a missed event could not be told.
            lost = true
        }
        let changesNothing = FugueServerEventNames.changingNoState.contains(event.name)
        for (id, var pending) in sessionFetching {
            if lost { pending.lost = true }
            if !changesNothing, event.sessionID == id || event.sessionID == nil { pending.heard.append(event) }
            sessionFetching[id] = pending
        }
        if fetching > 0 {
            heardWhileFetching.append(event)
            if lost { lostWhileFetching = true }
            return lost || !changesNothing
        }
        guard var listed = sessions else { return lost || !changesNothing }
        if lost {
            drop()
            return true
        }
        if defersTerminalChanges, event.name == "block.meta_changed" || event.name == "block.activity_changed",
           deferTerminalChange(event) {
            return true
        }
        switch Self.apply(event, to: &listed) {
        case .unchanged:
            return false
        case .changed:
            sessions = listed
            return true
        case .needsFullState:
            if FugueServerEventNames.sessionList.contains(event.name) {
                listComplete = false
            } else if let id = event.sessionID, listed.contains(where: { $0.session_id == id }),
                      FugueServerEventNames.sessionStructure.contains(event.name) || FugueServerEventNames.applied.contains(event.name) {
                staleSessions.insert(id)
            } else {
                drop()
            }
            return true
        }
    }

    /// The whole state is being taken: events heard until it comes are applied on top of it.
    public mutating func beginFetch() {
        fullFetches += 1
        if fetching == 0 {
            heardWhileFetching.removeAll()
            lostWhileFetching = false
        }
        fetching += 1
    }

    /// The state taken, with what was heard meanwhile applied; it is kept unless an event could
    /// not be applied or was missed (then it is taken again next time).
    public mutating func finishFetch(_ fetched: [Session]?, at now: Date = Date()) -> [Session]? {
        fetching = max(0, fetching - 1)
        guard var listed = fetched else {
            if fetching == 0 { heardWhileFetching.removeAll() }
            return nil
        }
        var complete = !lostWhileFetching
        for event in heardWhileFetching where Self.apply(event, to: &listed) == .needsFullState {
            complete = false
        }
        if fetching == 0 {
            heardWhileFetching.removeAll()
            lostWhileFetching = false
        }
        if complete {
            sessions = listed
            listComplete = true
            staleSessions.removeAll()
            // What was noted before the state was taken is in it; what came since, applied.
            deferred.removeAll()
            indexBlocks()
            fetchedAt = now
            sessionTakenAt = Dictionary(listed.map { ($0.session_id, now) }, uniquingKeysWith: { first, _ in first })
        } else {
            drop()
        }
        return listed
    }

    /// One session is being taken (`session.view`): events about it heard until it comes are
    /// applied on top of it.
    public mutating func beginSessionFetch(_ id: String) {
        sessionFetches += 1
        var pending = sessionFetching[id] ?? (0, [], false)
        pending.count += 1
        sessionFetching[id] = pending
    }

    /// The session taken, with what was heard about it meanwhile applied; it is kept unless an
    /// event could not be applied or was missed.
    public mutating func finishSessionFetch(_ id: String, _ fetched: Session?, at now: Date = Date()) -> Session? {
        guard var pending = sessionFetching[id] else { return fetched }
        pending.count -= 1
        if pending.count <= 0 { sessionFetching.removeValue(forKey: id) } else { sessionFetching[id] = pending }
        guard let fetched else { return nil }
        var single = [fetched]
        var complete = !pending.lost && fetched.session_id == id
        for event in pending.heard where Self.apply(event, to: &single) == .needsFullState {
            complete = false
        }
        // A whole state on its way replaces everything kept anyway.
        guard complete, fetching == 0 else { return single.first }
        var listed = sessions ?? []
        if let index = listed.firstIndex(where: { $0.session_id == id }) {
            listed[index] = single[0]
        } else {
            listed.append(single[0])
            listComplete = false
        }
        sessions = listed
        staleSessions.remove(id)
        sessionTakenAt[id] = now
        deferred = deferred.filter { $0.value.sessionID != id }
        indexBlocks()
        return single.first
    }

    /// Notes which session holds each kept terminal (when deferring terminal changes).
    private mutating func indexBlocks() {
        guard defersTerminalChanges else { return }
        sessionOfBlock.removeAll(keepingCapacity: true)
        for session in sessions ?? [] {
            for window in session.windows {
                for block in window.blocks { sessionOfBlock[block.block_id] = session.session_id }
            }
        }
    }

    private mutating func drop() {
        sessions = nil
        deferred.removeAll()
        sessionOfBlock.removeAll()
        listComplete = false
        staleSessions.removeAll()
        sessionTakenAt.removeAll()
    }

    // MARK: Applying an event

    /// Applies `event` to `sessions`, as a new `server.state` would list it.
    public static func apply(_ event: FugueServerEventFrame, to sessions: inout [Session]) -> Outcome {
        if FugueServerEventNames.changingNoState.contains(event.name) { return .unchanged }
        switch event.name {
        case "block.meta_changed":
            guard let change = Session.blockMetaChange(event.payload),
                  let blockID = change.id ?? event.blockID else { return .needsFullState }
            return updateBlock(blockID, in: &sessions, change.apply)

        case "block.activity_changed":
            guard let change = Session.activityChange(event.payload),
                  let blockID = change.blockID ?? event.blockID else { return .needsFullState }
            var outcome = updateBlock(blockID, in: &sessions, change.block)
            guard outcome != .needsFullState else { return outcome }
            let windowID = change.windowID ?? event.windowID
            let windowOutcome = updateWindow(windowID, holding: blockID, in: &sessions, change.window)
            if windowOutcome == .needsFullState { return .needsFullState }
            if windowOutcome == .changed { outcome = .changed }
            return outcome

        case "window.label_changed":
            guard let label = label(event.payload) else { return .needsFullState }
            // The server keeps the label trimmed; the event repeats it as it was asked.
            let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
            return updateWindow(event.windowID, holding: nil, in: &sessions) { $0.label = trimmed }

        case "window.muted_changed":
            guard let muted = muted(event.payload) else { return .needsFullState }
            return updateWindow(muted.windowID ?? event.windowID, holding: nil, in: &sessions) { $0.muted = muted.muted }

        case "session.label_changed":
            guard let label = label(event.payload),
                  let s = sessions.firstIndex(where: { $0.session_id == event.sessionID }) else { return .needsFullState }
            let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
            guard sessions[s].label != trimmed else { return .unchanged }
            sessions[s].label = trimmed
            return .changed

        case "block.focused":
            guard let blockID = event.blockID else { return .needsFullState }
            for s in sessions.indices {
                guard let w = sessions[s].windows.firstIndex(where: { $0.blocks.contains { $0.block_id == blockID } }) else { continue }
                let windowID = sessions[s].windows[w].window_id
                guard sessions[s].windows[w].focused_block_id != blockID || sessions[s].active_window_id != windowID else {
                    return .unchanged
                }
                sessions[s].windows[w].focused_block_id = blockID
                sessions[s].active_window_id = windowID
                return .changed
            }
            return .needsFullState

        case "window.focused":
            guard let windowID = event.windowID,
                  let s = sessions.firstIndex(where: { $0.windows.contains { $0.window_id == windowID } }) else { return .needsFullState }
            guard sessions[s].active_window_id != windowID else { return .unchanged }
            sessions[s].active_window_id = windowID
            return .changed

        default:
            // Tabs, terminals or sessions opened, closed, moved or reordered, a layout change, or
            // an event this client does not know.
            return .needsFullState
        }
    }

    private static func label(_ payload: Data) -> String? {
        FugueJSONValue.withValue(payload) { value -> String? in
            guard let value else { return nil }
            var fields = value.fields
            var label: String?
            while let (key, field) = fields.next() {
                if case "label" = key {
                    guard let text = field.string else { return nil }
                    label = text
                }
            }
            return fields.failed ? nil : label
        }
    }

    private static func muted(_ payload: Data) -> (windowID: String?, muted: Bool)? {
        FugueJSONValue.withValue(payload) { value -> (windowID: String?, muted: Bool)? in
            guard let value else { return nil }
            var fields = value.fields
            var windowID: String?
            var muted: Bool?
            while let (key, field) = fields.next() {
                switch key {
                case "window_id":
                    if !field.isNull {
                        guard let text = field.string else { return nil }
                        windowID = text
                    }
                case "muted":
                    guard let flag = field.bool else { return nil }
                    muted = flag
                default: break
                }
            }
            guard !fields.failed, let muted else { return nil }
            return (windowID, muted)
        }
    }

    private static func updateBlock(_ blockID: String, in sessions: inout [Session],
                                    _ change: (inout Session.Window.Block) -> Void) -> Outcome {
        for s in sessions.indices {
            for w in sessions[s].windows.indices {
                guard let b = sessions[s].windows[w].blocks.firstIndex(where: { $0.block_id == blockID }) else { continue }
                var block = sessions[s].windows[w].blocks[b]
                change(&block)
                guard block != sessions[s].windows[w].blocks[b] else { return .unchanged }
                sessions[s].windows[w].blocks[b] = block
                return .changed
            }
        }
        return .needsFullState
    }

    /// The window `windowID`, or the one holding `blockID` when the event names no window.
    private static func updateWindow(_ windowID: String?, holding blockID: String?, in sessions: inout [Session],
                                     _ change: (inout Session.Window) -> Void) -> Outcome {
        for s in sessions.indices {
            let found = windowID.flatMap { id in sessions[s].windows.firstIndex { $0.window_id == id } }
                ?? blockID.flatMap { id in sessions[s].windows.firstIndex { $0.blocks.contains { $0.block_id == id } } }
            guard let w = found else { continue }
            var window = sessions[s].windows[w]
            change(&window)
            guard window != sessions[s].windows[w] else { return .unchanged }
            sessions[s].windows[w] = window
            return .changed
        }
        return .needsFullState
    }
}

/// The event names the mirror sorts events by (stored once: a generic type cannot keep a static
/// stored property, and building these sets on every event cost allocations).
public enum FugueServerEventNames {
    /// Events that change nothing `server.state` lists: what a program printed (a bell, a
    /// progress report, a notification, a copy), a request to the Terminal app, the server's
    /// settings and remote hosts, a child's exit (its terminal's `block.meta_changed` carries it),
    /// the server beginning to stop.
    public static let changingNoState: Set<String> = [
        "terminal.bell", "terminal.progress_report", "terminal.notification", "terminal.clipboard_written", "ui.reveal",
        "terminal.child_exited", "settings.changed", "remote_hosts.changed", "agent.quota_changed",
        "peer.request", "feishu.inbound", "server.stopping",
    ]
    /// Frames on the event stream that are requests, not events: they carry no counter.
    static let withoutCounter: Set<String> = ["peer.request", "feishu.inbound"]
    /// Events that change one session's tabs, terminals or layout: only that session is taken again.
    static let sessionStructure: Set<String> = [
        "window.created", "window.closed", "window.layout_changed", "window.reordered", "window.moved",
        "block.created", "block.closed",
    ]
    /// Events that change which sessions there are, or their order.
    static let sessionList: Set<String> = ["session.created", "session.closed", "session.reordered"]
    /// The events `apply` applies.
    static let applied: Set<String> = [
        "block.meta_changed", "block.activity_changed", "window.label_changed", "window.muted_changed",
        "session.label_changed", "block.focused", "window.focused",
    ]
}
