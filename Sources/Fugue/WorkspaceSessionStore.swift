import AppKit
import Combine
import Foundation

/// Windows that show the same sessions: a tab pulled out of a window opens a second window on the
/// first one's sessions (`AppDelegate.openMirrorWindow`). Each window lists every session of the
/// group through models of its own, attached to the same `fugue-server` sessions, so tabs, panes
/// and terminals follow from the server in both. What a window only shows is its own: the selected
/// session and tab, scroll positions, collapsed sessions, the sidebar.
final class WorkspaceMirrorGroup {
    private struct Member { weak var store: WorkspaceSessionStore? }
    private var members: [Member] = []

    /// The stores of the group's open windows, in the order they joined.
    var stores: [WorkspaceSessionStore] { members.compactMap(\.store) }

    func add(_ store: WorkspaceSessionStore) {
        members.removeAll { $0.store == nil }
        guard !members.contains(where: { $0.store === store }) else { return }
        members.append(Member(store: store))
        store.mirrorGroup = self
    }

    func remove(_ store: WorkspaceSessionStore) {
        members.removeAll { $0.store == nil || $0.store === store }
        if store.mirrorGroup === self { store.mirrorGroup = nil }
        // One window left shows its sessions alone again.
        if members.count == 1, let last = members.first?.store {
            members.removeAll()
            if last.mirrorGroup === self { last.mirrorGroup = nil }
        }
    }
}

final class WorkspaceSessionStore: ObservableObject {
    @Published private(set) var sessions: [WorkspaceModel] = []
    @Published var collapsedSessionIDs: Set<UUID> = []
    @Published var inlineRenameRequest: (sessionID: UUID, token: UUID)?
    @Published var editingSessionID: UUID?
    /// Where a tab being dragged, from this window or another, would land in one of these sessions.
    /// Kept on an object of its own (`tabDrop`): only the views that mark the slot observe it, so
    /// the mark moving from row to row does not render every window of these sessions again.
    var tabDropTarget: TabDropTarget? {
        get { tabDrop.target }
        set { if tabDrop.target != newValue { tabDrop.target = newValue } }
    }
    let tabDrop = TabDropIndicator()
    var editingSessionDraft: String = ""
    var inlineRenameFocusPending = false
    /// Injected app-level session/window registry shared by all sessions in this store.
    weak var registry: WorkspaceSessionRegistry?
    /// The windows showing these sessions besides this store's own, if any (`WorkspaceMirrorGroup`).
    fileprivate(set) var mirrorGroup: WorkspaceMirrorGroup?
    /// The other stores listing the same sessions, in mirror windows.
    var mirrorStores: [WorkspaceSessionStore] { mirrorGroup?.stores.filter { $0 !== self } ?? [] }
    /// The window showing this store closed: the others of its group go on without it.
    func leaveMirrorGroup() { mirrorGroup?.remove(self) }
    /// Non-started fallback coordinator used only in standalone tests/previews without an `AppDelegate`.
    @MainActor private var standaloneBridge: FeishuBridgeCoordinator?

    private var sessionCancellables: [UUID: AnyCancellable] = [:]

    @MainActor func standaloneFeishuBridge(defaults: UserDefaults) -> FeishuBridgeCoordinator {
        if let standaloneBridge { return standaloneBridge }
        let coordinator = FeishuBridgeCoordinator(defaults: defaults) { [weak self] in
            self?.sessions.filter { !$0.isClosed } ?? []
        }
        standaloneBridge = coordinator
        return coordinator
    }

    /// Lists `session` at `index` (clamped), or last when nil.
    func register(_ session: WorkspaceModel, at index: Int? = nil) {
        guard !sessions.contains(where: { $0.controlID == session.controlID }) else { return }
        if let index {
            sessions.insert(session, at: min(max(0, index), sessions.count))
        } else {
            sessions.append(session)
        }
        observe(session)
    }

    func unregister(_ id: UUID) {
        sessionCancellables.removeValue(forKey: id)
        collapsedSessionIDs.remove(id)
        if inlineRenameRequest?.sessionID == id || editingSessionID == id {
            clearInlineRename()
        }
        sessions.removeAll { $0.controlID == id }
    }

    func session(for id: UUID) -> WorkspaceModel? {
        sessions.first { $0.controlID == id }
    }

    func index(of id: UUID) -> Int? {
        sessions.firstIndex { $0.controlID == id }
    }

    func canMoveSession(_ id: UUID, direction: Int) -> Bool {
        guard sessions.count > 1, let idx = index(of: id) else { return false }
        let target = idx + (direction < 0 ? -1 : 1)
        return sessions.indices.contains(target)
    }

    @discardableResult
    func moveSession(_ id: UUID, direction: Int) -> Bool {
        guard canMoveSession(id, direction: direction), let idx = index(of: id) else { return false }
        let target = idx + (direction < 0 ? -1 : 1)
        var next = sessions
        next.swapAt(idx, target)
        guard serversAccept(next) else { return false }
        sessions = next
        return true
    }

    /// Reorders the listed sessions among the slots they occupy. `tellingServers: false` follows
    /// an order a server already has (its `session.reordered`): nothing is sent back.
    @discardableResult
    func reorder(_ order: [UUID], tellingServers: Bool = true) -> Bool {
        let listed = Set(order)
        guard listed.count == order.count else { return false }
        let slots = sessions.indices.filter { listed.contains(sessions[$0].controlID) }
        let moving = order.compactMap { id in sessions.first { $0.controlID == id } }
        guard moving.count == slots.count else { return false }
        var next = sessions
        for (slot, session) in zip(slots, moving) { next[slot] = session }
        guard next.map(\.controlID) != sessions.map(\.controlID), !tellingServers || serversAccept(next) else { return false }
        sessions = next
        return true
    }

    /// `fugue-server` keeps its own order of sessions, and a Fugue that attaches to it later lists
    /// them that way: each server whose sessions change order in `next` takes the new order
    /// first. False when one refuses (an older server without `session.reorder`); the order then
    /// stays as it is.
    private func serversAccept(_ next: [WorkspaceModel]) -> Bool {
        func server(_ session: WorkspaceModel) -> String? {
            guard !session.isClosed, session.serverClient != nil else { return nil }
            return session.remoteHostID?.uuidString ?? "this-mac"
        }
        let before = Dictionary(grouping: sessions.filter { server($0) != nil }) { server($0)! }
        let after = Dictionary(grouping: next.filter { server($0) != nil }) { server($0)! }
        for (key, members) in after {
            guard members.map(\.controlID) != before[key]?.map(\.controlID),
                  let client = members.first?.serverClient else { continue }
            do {
                try client.reorderSessions(sessionIDs: members.map(\.serverSessionID))
            } catch {
                NSLog("[Fugue] the server could not reorder its sessions: %@", error.localizedDescription)
                return false
            }
        }
        return true
    }

    func isCollapsed(_ id: UUID) -> Bool {
        collapsedSessionIDs.contains(id)
    }

    func setCollapsed(_ collapsed: Bool, for id: UUID) {
        if collapsed {
            if !collapsedSessionIDs.contains(id) {
                collapsedSessionIDs.insert(id)
            }
        } else if collapsedSessionIDs.contains(id) {
            collapsedSessionIDs.remove(id)
        }
    }

    func collapseOthers(keeping id: UUID) {
        var next = collapsedSessionIDs
        next.remove(id)
        for session in sessions where session.controlID != id {
            next.insert(session.controlID)
        }
        collapsedSessionIDs = next
    }

    func hasOtherExpandedSessions(excluding id: UUID) -> Bool {
        sessions.contains { $0.controlID != id && !collapsedSessionIDs.contains($0.controlID) }
    }

    func requestInlineRename(for id: UUID, initialName: String? = nil) {
        setCollapsed(false, for: id)
        editingSessionID = id
        editingSessionDraft = initialName ?? session(for: id)?.workspaceName ?? ""
        inlineRenameFocusPending = true
        inlineRenameRequest = (id, UUID())
    }

    func clearInlineRename() {
        inlineRenameFocusPending = false
        editingSessionDraft = ""
        editingSessionID = nil
        inlineRenameRequest = nil
    }

    /// A program in one of these sessions changed state (Working, Done, ...). The sidebar's
    /// Activity view groups every session's tabs by state, so it redraws as the report arrives.
    /// It used to wait for the next change it did observe, a click on a tab most often, and then
    /// moved every row that had changed state meanwhile, under the pointer.
    func noteActivityStatesChanged() { objectWillChange.send() }

    private func observe(_ session: WorkspaceModel) {
        let id = session.controlID
        let nameChanges = session.$workspaceName.dropFirst().map { _ in () }
        let tabChanges = session.$tabs.dropFirst().map { _ in () }
        let selectionChanges = session.$selectedTab.dropFirst().map { _ in () }
        let muteChanges = session.$mutedTabs.dropFirst().map { _ in () }
        sessionCancellables[id] = Publishers.Merge4(nameChanges, tabChanges, selectionChanges, muteChanges)
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
    }
}
