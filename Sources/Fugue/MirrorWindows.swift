import AppKit
import Foundation

/// Mirror windows (user decision, 2026-12-14): a tab pulled out of a window opens a second window
/// with the same content, not a window with a session of its own.
///
/// - Both windows list the same sessions and tabs, and show the same terminals, live in both:
///   each window holds models of its own (`makeServerModel`), attached to the same `fugue-server`
///   sessions, and terminals subscribed to the same blocks. Tabs, panes, splits, zoom, floating
///   panes, labels and order follow from the server's events in each (`attachToServerSession`);
///   sessions made, closed or reordered follow through `ServerSessionFollower` and
///   `listInMirrors`. Remote-host sessions mirror the same way.
/// - What a window only shows stays its own: the selected session and tab, scroll positions,
///   collapsed sessions, the sidebar's width, filter and Activity view.
/// - A terminal shown in both windows at different sizes takes the size of the window used last
///   (typed into, clicked, resized or made key); the other draws it at that size, as it does when
///   the Web Shell or another client resized it (`TerminalWebGridArbitrator`).
/// - Closing one of the windows ends nothing: its models detach from the server sessions, which
///   go on in the other. Closing the last one is closing a window as before.
/// - The app speaks for one model per session (`allLiveModels`); a mirror's replica does not
///   notify, play sounds or publish events a second time (`WorkspaceModel.isMirrorReplica`).
extension AppDelegate {
    /// Every live model of every window, a session shown in two mirror windows twice.
    var allWindowModels: [WorkspaceModel] {
        var seen = Set<ObjectIdentifier>()
        return (windows.flatMap { $0.model.sessionStore.sessions } + windows.map(\.model)).filter {
            !$0.isClosed && seen.insert(ObjectIdentifier($0)).inserted
        }
    }

    /// Opens a window showing `source`'s sessions, `tab` selected in it (the tab pulled out), at
    /// `placement` when given. `selection` gives other sessions' selected tabs (a restore);
    /// `activeSession` the session to show when no tab is given. Nil when a session of the window
    /// is not kept by a connected server, or the server cannot list one.
    @discardableResult
    func openMirrorWindow(of source: WorkspaceWindow, showing tab: UUID? = nil, placement: TabPresentationPlacement? = nil,
                          activeSession: UUID? = nil, selection: [UUID: UUID] = [:], reveal: Bool = true) -> WorkspaceWindow? {
        guard !terminationPending, windows.contains(where: { $0 === source }), !source.model.isClosed,
              source.attachedSheet == nil, NSApp.modalWindow == nil else { return nil }
        let sourceStore = source.model.sessionStore
        let sessions = sourceStore.sessions.filter { !$0.isClosed }
        guard !sessions.isEmpty, sessions.allSatisfy({ $0.serverClient?.isConnected == true }) else { return nil }
        let shownID = tab.flatMap { id in sessions.first { $0.tabs.contains { $0.id == id } }?.controlID }
            ?? activeSession ?? source.model.controlID

        let store = WorkspaceSessionStore()
        store.registry = sessionRegistry
        var mirrors: [WorkspaceModel] = []
        for session in sessions {
            guard let client = session.serverClient,
                  let dto = try? client.sessionSnapshot(session.serverSessionID, whole: true) else { continue }
            let mirror = makeServerModel(dto, client: client, store: store, cwd: session.initialDirectory)
            let selected = selection[session.controlID] ?? session.selectedTab
            if let selected, mirror.tabs.contains(where: { $0.id == selected }) { mirror.selectedTab = selected }
            mirrors.append(mirror)
        }
        guard let shown = mirrors.first(where: { $0.controlID == shownID }) ?? mirrors.first else {
            mirrors.forEach { $0.detachAll() }
            return nil
        }
        store.collapsedSessionIDs = sourceStore.collapsedSessionIDs.filter { $0 != shown.controlID }
        let group = sourceStore.mirrorGroup ?? WorkspaceMirrorGroup()
        group.add(sourceStore)
        group.add(store)

        let window = WorkspaceWindow(model: shown)
        let animated = placement != nil && source.model.animationStyle.allowsMotion(
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        window.animationBehavior = animated ? .documentWindow : .none
        register(window)
        for mirror in mirrors where mirror !== shown { configureModel(mirror) }
        if let tab, shown.tabs.contains(where: { $0.id == tab }) { shown.selectTab(tab) }
        if let placement {
            window.placeTabPresentation(placement)
        } else {
            window.setFrame(source.frame, display: false)
            window.setFrameTopLeftPoint(source.cascadeTopLeft(from: NSPoint(x: source.frame.minX, y: source.frame.maxY)))
        }
        guard reveal else { return window }
        #if DEBUG
        if debugBackground { window.contentView?.layoutSubtreeIfNeeded(); return window }
        if debugExecutionMode == .passive { window.orderBack(nil); return window }
        #endif
        if placement != nil { window.revealTabPresentation(animated: animated) } else { window.makeKeyAndOrderFront(nil) }
        return window
    }

    /// Lists `model`'s server session in each window mirroring the one that lists it, where it is
    /// not listed yet: after the session before it there, else first. Called for every session the
    /// app lists from the server (`ServerSessionFollower.adopt`, remote hosts' sessions), so a
    /// session made in one window, by the CLI or by another client shows in all of them.
    func listInMirrors(_ model: WorkspaceModel) {
        guard !terminationPending, !model.isClosed, let client = model.serverClient else { return }
        let source = model.sessionStore
        let targets = source.mirrorStores.filter { store in
            store.session(for: model.controlID) == nil &&
                windows.contains { !$0.model.isClosed && $0.model.sessionStore === store }
        }
        guard !targets.isEmpty,
              let dto = try? client.sessionSnapshot(model.serverSessionID, whole: true) else { return }
        let order = source.sessions.map(\.controlID)
        for store in targets {
            let before = order.prefix { $0 != model.controlID }.reversed()
            let index = before.lazy.compactMap { store.index(of: $0) }.first.map { $0 + 1 } ?? 0
            let mirror = makeServerModel(dto, client: client, store: store, cwd: model.initialDirectory, at: index)
            configureModel(mirror)
        }
    }
}
