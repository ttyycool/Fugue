import AppKit
import Combine
import Darwin

/// One event in the wire shape. Server events (`session_created`,
/// `session_destroyed`, `keymap_changed`) have no session; session events are
/// wrapped in `session_event`; terminal events are wrapped once more in a
/// `block_event` naming the block, its creator and the short event name.
struct FugueEvent {
    static let terminalCreator = FugueEnvironment.terminalCreator
    let type: String
    let sessionID: UUID?
    let blockID: UUID?
    let name: String?
    let payload: [String: Any]
    /// The session a server event is about, so a session-scoped stream also
    /// hears that session being destroyed.
    var relatedSession: UUID?

    static func server(_ type: String, _ payload: [String: Any], about session: UUID? = nil) -> FugueEvent {
        FugueEvent(type: type, sessionID: nil, blockID: nil, name: nil, payload: payload, relatedSession: session)
    }
    static func session(_ type: String, _ session: UUID, _ payload: [String: Any]) -> FugueEvent {
        FugueEvent(type: type, sessionID: session, blockID: nil, name: nil, payload: payload, relatedSession: session)
    }
    static func block(_ name: String, session: UUID, block: UUID, _ payload: [String: Any]) -> FugueEvent {
        FugueEvent(type: "block_event", sessionID: session, blockID: block, name: name, payload: payload, relatedSession: session)
    }

    var wire: [String: Any] {
        guard let sessionID else { return ["type": type, "payload": payload] }
        let inner: [String: Any]
        if let blockID, let name {
            inner = ["type": "block_event", "payload": ["block_id": "block:" + blockID.uuidString, "creator_name": Self.terminalCreator,
                                                        "name": name, "payload": payload] as [String: Any]]
        } else {
            inner = ["type": type, "payload": payload]
        }
        return ["type": "session_event", "payload": ["session_id": "session:" + sessionID.uuidString, "event": inner] as [String: Any]]
    }

    /// One NDJSON line, as `fugue events --json` prints it.
    var line: Data? {
        guard var data = try? JSONSerialization.data(withJSONObject: wire, options: [.sortedKeys]) else { return nil }
        data.append(10)
        return data
    }
}

enum FugueEventScope: Equatable {
    /// Server events only: sessions created, destroyed and the keymap.
    case server
    /// Every event in one session, including terminal events, and its destruction.
    case session(UUID)
    /// Everything.
    case all

    func matches(_ event: FugueEvent) -> Bool {
        switch self {
        case .all: return true
        case .server: return event.sessionID == nil
        case .session(let id): return event.sessionID == id || (event.sessionID == nil && event.relatedSession == id)
        }
    }
}

/// Publishes events for local subscribers (control-socket streams
/// and tests). Main thread only. Structural events are found by diffing a
/// snapshot of the live workspaces whenever one of them changes; terminal
/// events come from per-pane hooks installed by `attach`.
///
/// Hooks for terminal code: `terminalBell(_:)` and
/// `terminalClipboardWritten(_:text:)`. `attach` wires them to
/// `TerminalPane.onBell` and `TerminalPane.onClipboardWritten`.
final class FugueEventBus {
    static let shared = FugueEventBus()

    /// Live workspaces; set by the local control router from its app delegate.
    var modelsProvider: () -> [WorkspaceModel] = { [] }
    /// Hookable for tests verifying that `pwd_changed` skips `gethostname` / URL work with zero subscribers.
    var fileURLBuilder: (String) -> String = FugueEventBus.fileURL

    private struct Subscriber { let scope: FugueEventScope; let deliver: (FugueEvent) -> Void }
    private var subscribers: [UUID: Subscriber] = [:]
    private var paneObservations: [ObjectIdentifier: (pane: Weak<TerminalPane>, bag: [AnyCancellable])] = [:]
    private var modelObservations: [ObjectIdentifier: (model: Weak<WorkspaceModel>, bag: AnyCancellable)] = [:]
    private var storeObservations: [ObjectIdentifier: AnyCancellable] = [:]
    private var snapshot: [UUID: SessionSnapshot]?
    private var sessionOrder: [UUID] = []
    private var revisions: [UUID: Int] = [:]
    private var keymapRevision: UInt64?
    private var refreshScheduled = false
    private var fallback: Timer?
    private(set) var snapshotRefreshCount = 0

    private final class Weak<T: AnyObject> { weak var value: T?; init(_ value: T) { self.value = value } }

    struct SessionSnapshot: Equatable {
        var label: String
        var windows: [UUID]
        var windowLabels: [UUID: String]
        var active: UUID?
        var blocks: [UUID: UUID]   // block → window
        var signature: String
    }

    var hasSubscribers: Bool { !subscribers.isEmpty }
    var observedPaneCount: Int { paneObservations.count }

    @discardableResult
    func subscribe(_ scope: FugueEventScope, deliver: @escaping (FugueEvent) -> Void) -> UUID {
        dispatchPrecondition(condition: .onQueue(.main))
        if subscribers.isEmpty {
            observeAll()
            snapshot = takeSnapshot()
            keymapRevision = currentKeymapRevision()
            let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.refresh() }
            timer.tolerance = 0.5
            RunLoop.main.add(timer, forMode: .common)
            fallback = timer
        }
        let id = UUID()
        subscribers[id] = Subscriber(scope: scope, deliver: deliver)
        return id
    }

    func unsubscribe(_ id: UUID) {
        dispatchPrecondition(condition: .onQueue(.main))
        subscribers.removeValue(forKey: id)
        if subscribers.isEmpty {
            snapshot = nil
            fallback?.invalidate(); fallback = nil
        }
    }

    func publish(_ event: FugueEvent) {
        dispatchPrecondition(condition: .onQueue(.main))
        for subscriber in subscribers.values where subscriber.scope.matches(event) { subscriber.deliver(event) }
    }

    // MARK: Terminal hooks

    /// Installs the bus's per-pane hooks without clobbering any previously installed callbacks.
    /// Re-attaching an already-observed pane is idempotent so callbacks are never wrapped twice.
    func attach(_ pane: TerminalPane, model: WorkspaceModel) {
        dispatchPrecondition(condition: .onQueue(.main))
        observe(model)
        let paneKey = ObjectIdentifier(pane)
        if paneObservations[paneKey]?.pane.value === pane {
            scheduleRefresh()
            return
        }
        let previousNotification = pane.onNotification
        let previousStatuses = pane.onStatusesChanged
        let previousBell = pane.onBell
        let previousProgress = pane.onProgressReport
        let previousClipboard = pane.onClipboardWritten
        pane.onNotification = { [weak self, weak pane] value in
            previousNotification?(value)
            guard let self, !self.subscribers.isEmpty, let pane else { return }
            self.publishBlock(pane, "desktop_notification", ["title": value.title, "body": value.body])
        }
        pane.onStatusesChanged = { [weak self, weak pane] old, new in
            previousStatuses?(old, new)
            guard let self, !self.subscribers.isEmpty, let pane else { return }
            self.programStatusChanged(pane, old: old, new: new)
        }
        pane.onBell = { [weak self, weak pane] in
            previousBell?()
            if let pane { self?.terminalBell(pane) }
        }
        pane.onProgressReport = { [weak self, weak pane] state, progress in
            previousProgress?(state, progress)
            guard let self, !self.subscribers.isEmpty, let pane else { return }
            let names = ["remove", "set", "error", "indeterminate", "pause"]
            var payload: [String: Any] = ["state": names.indices.contains(state) ? names[state] : "remove"]
            if (0...100).contains(progress) { payload["progress"] = progress }
            self.publishBlock(pane, "progress_report", payload)
        }
        pane.onClipboardWritten = { [weak self, weak pane] text in
            previousClipboard?(text)
            if let pane { self?.terminalClipboardWritten(pane, text: text) }
        }
        var bag: [AnyCancellable] = []
        bag.append(pane.$title.dropFirst().removeDuplicates().sink { [weak self, weak pane] title in
            guard let self, !self.subscribers.isEmpty, let pane else { return }
            self.publishBlock(pane, "title_changed", ["title": title, "owner": ["name": pane.programName]])
        })
        bag.append(pane.$cwd.dropFirst().removeDuplicates().sink { [weak self, weak pane] path in
            guard let self, !self.subscribers.isEmpty, let pane else { return }
            self.publishBlock(pane, "pwd_changed", ["pwd": self.fileURLBuilder(path), "owner": ["name": pane.programName]])
        })
        bag.append(pane.$exited.dropFirst().removeDuplicates().sink { [weak self, weak pane] code in
            guard let self, !self.subscribers.isEmpty, let pane, let code else { return }
            var payload: [String: Any] = ["exit_code": code]
            if code != 0 { payload["error"] = "exit status \(code)" }
            self.publishBlock(pane, "child_exited", payload)
        })
        bag.append(pane.$programName.dropFirst().removeDuplicates().sink { [weak self, weak pane] name in
            guard let self, let pane else { return }
            self.processGeneration &+= 1
            guard !self.subscribers.isEmpty else { return }
            self.publishBlock(pane, "process_changed", ["generation": self.processGeneration,
                                                        "foreground": ["name": name, "cwd": pane.cwd]])
        })
        bag.append(pane.$label.dropFirst().sink { [weak self] _ in self?.scheduleRefresh() })
        if paneObservations.count >= 16 {
            paneObservations = paneObservations.filter { $0.value.pane.value.map { !$0.isClosed } ?? false }
        }
        paneObservations[paneKey] = (Weak(pane), bag)
        scheduleRefresh()
    }
    private var processGeneration = 0

    /// Drops a closed pane's Combine subscriptions right away; otherwise they
    /// (and the publishers they keep alive) stay until the next `attach`.
    func detach(_ pane: TerminalPane) {
        let key = ObjectIdentifier(pane)
        if Thread.isMainThread {
            paneObservations.removeValue(forKey: key)
        } else {
            DispatchQueue.main.async { self.paneObservations.removeValue(forKey: key) }
        }
    }

    /// Prunes closed workspaces, panes, and retired session stores immediately, even without active subscribers.
    func pruneDeadObservations() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.pruneDeadObservations() }
            return
        }
        modelObservations = modelObservations.filter { $0.value.model.value.map { !$0.isClosed } ?? false }
        paneObservations = paneObservations.filter { $0.value.pane.value.map { !$0.isClosed } ?? false }
        let liveModels = modelsProvider().filter { !$0.isClosed }
        let liveStores = Set(liveModels.map { ObjectIdentifier($0.sessionStore) })
        storeObservations = storeObservations.filter { liveStores.contains($0.key) }
        let liveSessionIDs = Set(liveModels.map(\.controlID))
        revisions = revisions.filter { liveSessionIDs.contains($0.key) }
    }

    /// Publishes `terminal.bell` for a pane.
    func terminalBell(_ pane: TerminalPane) {
        guard !subscribers.isEmpty else { return }
        publishBlock(pane, "bell", [:])
    }

    /// Publishes `terminal.clipboard_written` with the text a program wrote.
    func terminalClipboardWritten(_ pane: TerminalPane, text: String) {
        guard !subscribers.isEmpty else { return }
        publishBlock(pane, "clipboard_written", ["text": text])
    }

    /// `seen`: whether some client has shown the report (fugue-server's), when it is known.
    /// `updatedAt` adds `updated_at_ms`, when the record entered its state (`program_status`).
    static func statusRecord(_ status: ProgramStatus, seen: Bool? = nil, updatedAt: Bool = false) -> [String: Any] {
        let states = ["idle", "working", "done", "blocked", "error"], kinds = ["", "permission", "question", "auth"]
        var record: [String: Any] = ["state": states.indices.contains(status.state) ? states[status.state] : "idle"]
        if kinds.indices.contains(status.kind), !kinds[status.kind].isEmpty { record["kind"] = kinds[status.kind] }
        if status.progress >= 0, status.progress <= 100, status.state == 1 || status.state == 3 { record["progress"] = status.progress }
        if !status.app.isEmpty { record["app"] = status.app }
        if !status.title.isEmpty { record["title"] = status.title }
        if !status.message.isEmpty { record["msg"] = status.message }
        // When the record entered its state: on every record that has one; `updatedAt`
        // (`program_status`) always carries it.
        let sinceMs = Int((status.since.timeIntervalSince1970 * 1000.0).rounded())
        if sinceMs > 0 || updatedAt { record["updated_at_ms"] = sinceMs }
        if let seen { record["seen"] = seen }
        return record
    }

    /// Relays fugue-server's `block.activity_changed` to control-socket streams as the block event
    /// `activity_changed`, its payload verbatim (`block_id`, `session_id`, `window_id`,
    /// `activity`, `window_activity`, `prev`).
    func serverActivityChanged(session: UUID, block: UUID, payload: [String: Any]) {
        guard !subscribers.isEmpty else { return }
        if refreshScheduled { refresh() }
        publish(.block("activity_changed", session: session, block: block, payload))
    }

    private func programStatusChanged(_ pane: TerminalPane, old: [String: ProgramStatus], new: [String: ProgramStatus]) {
        guard !subscribers.isEmpty else { return }
        for id in new.keys.sorted() {
            guard let current = new[id], old[id] != current else { continue }
            publishBlock(pane, "program_status_changed", ["id": id, "record": Self.statusRecord(current), "reason": "report"])
        }
        let removed = old.keys.filter { new[$0] == nil }.sorted()
        if !removed.isEmpty { publishBlock(pane, "program_status_removed", ["ids": removed, "reason": "cleared"]) }
    }

    private func publishBlock(_ pane: TerminalPane, _ name: String, _ payload: [String: Any]) {
        guard !subscribers.isEmpty else { return }
        // Structural events describing a new pane go out before its first terminal event.
        if refreshScheduled { refresh() }
        guard let model = modelsProvider().first(where: { $0.panes[pane.id] === pane }) else { return }
        publish(.block(name, session: model.controlID, block: pane.id, payload))
    }

    static func fileURL(_ path: String) -> String {
        var host = [CChar](repeating: 0, count: 256)
        let name = gethostname(&host, host.count) == 0 ? String(cString: host) : ""
        var components = URLComponents()
        components.scheme = "file"; components.host = name; components.path = path
        return components.string ?? "file://" + path
    }

    // MARK: Structure

    private func observe(_ model: WorkspaceModel) {
        let key = ObjectIdentifier(model)
        if modelObservations[key]?.model.value === model { return }
        // Observe only structural properties that affect SessionSnapshot / keymap events,
        // avoiding wasted snapshot diffs when UI-only @Published toggles (palette, filter, hover, etc.) change.
        let workspaceName = model.$workspaceName.dropFirst().map { _ in () }.eraseToAnyPublisher()
        let tabs = model.$tabs.dropFirst().map { _ in () }.eraseToAnyPublisher()
        let selectedTab = model.$selectedTab.dropFirst().map { _ in () }.eraseToAnyPublisher()
        let zoomed = model.$zoomed.dropFirst().map { _ in () }.eraseToAnyPublisher()
        let keymap = model.$shortcutController
            .map { controller -> AnyPublisher<Void, Never> in
                guard let controller else { return Empty().eraseToAnyPublisher() }
                return controller.objectWillChange.map { _ in () }.eraseToAnyPublisher()
            }
            .switchToLatest()
            .eraseToAnyPublisher()
        let structural = Publishers.MergeMany([workspaceName, tabs, selectedTab, zoomed, keymap])
            .sink { [weak self] _ in self?.scheduleRefresh() }
        modelObservations[key] = (Weak(model), structural)
        let store = ObjectIdentifier(model.sessionStore)
        if storeObservations[store] == nil {
            storeObservations[store] = model.sessionStore.$sessions.dropFirst().sink { [weak self] _ in self?.scheduleRefresh() }
        }
    }

    private func observeAll() {
        modelObservations = modelObservations.filter { $0.value.model.value != nil }
        paneObservations = paneObservations.filter { $0.value.pane.value.map { !$0.isClosed } ?? false }
        let liveModels = modelsProvider()
        let liveStores = Set(liveModels.map { ObjectIdentifier($0.sessionStore) })
        storeObservations = storeObservations.filter { liveStores.contains($0.key) }
        for model in liveModels { observe(model) }
    }

    func scheduleRefresh() {
        guard !subscribers.isEmpty, !refreshScheduled else { return }
        refreshScheduled = true
        DispatchQueue.main.async { [weak self] in self?.refresh() }
    }

    /// Diffs the live workspaces against the last snapshot and publishes the changes.
    func refresh() {
        refreshScheduled = false
        guard !subscribers.isEmpty, let previous = snapshot else { return }
        snapshotRefreshCount += 1
        observeAll()
        let next = takeSnapshot()
        snapshot = next
        let order = sessionOrder
        for id in previous.keys.sorted(by: { $0.uuidString < $1.uuidString }) where next[id] == nil {
            guard let old = previous[id] else { continue }
            for window in old.windows {
                for (block, owner) in old.blocks.sorted(by: { $0.key.uuidString < $1.key.uuidString }) where owner == window {
                    publish(.session("block_closed", id, ["block_id": "block:" + block.uuidString]))
                }
                publish(.session("window_closed", id, ["window_id": "window:" + window.uuidString]))
            }
            revisions.removeValue(forKey: id)
            publish(.server("session_destroyed", ["session_id": "session:" + id.uuidString], about: id))
        }
        for id in order {
            guard let current = next[id] else { continue }
            guard let old = previous[id] else {
                publish(.server("session_created", ["session": ["session_id": "session:" + id.uuidString, "label": current.label]], about: id))
                diff(id, from: SessionSnapshot(label: current.label, windows: [], windowLabels: [:], active: nil, blocks: [:], signature: ""), to: current)
                continue
            }
            diff(id, from: old, to: current)
        }
        let keymap = currentKeymapRevision()
        if let keymap, keymap != keymapRevision {
            keymapRevision = keymap
            publish(.server("keymap_changed", ["generation": keymap, "hash": keymapHash()]))
        }
    }

    private func diff(_ id: UUID, from old: SessionSnapshot, to new: SessionSnapshot) {
        let wid = { (window: UUID) in "window:" + window.uuidString }
        for window in new.windows where !old.windows.contains(window) {
            publish(.session("window_created", id, ["window_id": wid(window), "label": new.windowLabels[window] ?? ""]))
        }
        for (block, window) in new.blocks.sorted(by: { $0.key.uuidString < $1.key.uuidString }) where old.blocks[block] == nil {
            _ = window
            publish(.session("block_created", id, ["block_id": "block:" + block.uuidString]))
        }
        for block in old.blocks.keys.sorted(by: { $0.uuidString < $1.uuidString }) where new.blocks[block] == nil {
            publish(.session("block_closed", id, ["block_id": "block:" + block.uuidString]))
        }
        for window in old.windows where !new.windows.contains(window) {
            publish(.session("window_closed", id, ["window_id": wid(window)]))
        }
        for window in new.windows where old.windows.contains(window) && old.windowLabels[window] != new.windowLabels[window] {
            publish(.session("window_label_changed", id, ["window_id": wid(window), "label": new.windowLabels[window] ?? ""]))
        }
        if new.active != old.active, let active = new.active {
            publish(.session("active_window_changed", id, ["window_id": wid(active)]))
        }
        if !old.signature.isEmpty, new.label != old.label {
            publish(.session("session_label_changed", id, ["label": new.label]))
        }
        if new.signature != old.signature {
            let revision = (revisions[id] ?? 0) + 1
            revisions[id] = revision
            publish(.session("session_view_changed", id, ["revision": revision]))
        }
    }

    /// The view revision of a session, as `session.view` reports it.
    func revision(of session: UUID) -> Int { revisions[session] ?? 0 }

    private func takeSnapshot() -> [UUID: SessionSnapshot] {
        var result: [UUID: SessionSnapshot] = [:]
        var order: [UUID] = []
        for model in modelsProvider() where !model.isClosed {
            let owner = model
            let id = owner.controlID
            var entry = result[id] ?? {
                order.append(id)
                return SessionSnapshot(label: owner.workspaceName, windows: [], windowLabels: [:], active: owner.selectedTab,
                                       blocks: [:], signature: "label=" + owner.workspaceName + ";active=" + (owner.selectedTab?.uuidString ?? "") + ";")
            }()
            for tab in model.tabs {
                entry.windows.append(tab.id)
                entry.windowLabels[tab.id] = tab.label ?? ""
                var signature = "w=" + tab.id.uuidString + "/" + (tab.label ?? "") + "/f=" + tab.focused.uuidString + "/z=" + (model.zoomed.map { tab.paneIDs.contains($0) ? $0.uuidString : "" } ?? "")
                signature += "/l=" + Self.signature(tab.layout)
                for group in tab.floating { signature += "/fl=" + Self.signature(group.layout) + (group.minimized ? "m" : "") }
                for pane in tab.paneIDs {
                    guard let terminal = model.panes[pane], !terminal.isClosed else { continue }
                    entry.blocks[pane] = tab.id
                    signature += "/b=" + pane.uuidString + ":" + (terminal.label ?? "")
                }
                entry.signature += signature + ";"
            }
            result[id] = entry
        }
        sessionOrder = order
        return result
    }

    private static func signature(_ layout: PaneLayout) -> String {
        switch layout {
        case .terminal(let id): return id.uuidString
        case let .split(id, axis, ratio, first, second):
            return "(" + id.uuidString + axis.rawValue + String(format: "%.4f", ratio) + signature(first) + "," + signature(second) + ")"
        }
    }

    private func currentKeymapRevision() -> UInt64? {
        modelsProvider().lazy.compactMap { $0.shortcutController?.revision }.first
    }

    private func keymapHash() -> String {
        guard let controller = modelsProvider().lazy.compactMap({ $0.shortcutController }).first else { return "" }
        var hash: UInt64 = 0xcbf29ce484222325
        for action in controller.actions {
            for byte in (action.id + "=" + controller.bindings(for: action.id).map { $0.map(\.label).joined(separator: " ") }.joined(separator: ",") + ";").utf8 {
                hash ^= UInt64(byte); hash &*= 0x100000001b3
            }
        }
        return String(format: "%016llx", hash)
    }
}
