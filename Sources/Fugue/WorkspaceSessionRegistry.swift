import AppKit
import Combine
import Foundation

/// App-level session/window registry injected into `WorkspaceModel` and `WorkspaceSessionStore`
/// so workspace code never reaches upward through `NSApp?.delegate as? AppDelegate`.
protocol WorkspaceSessionRegistry: AnyObject {
    var allLiveModels: [WorkspaceModel] { get }
    func hostWindow(for model: WorkspaceModel) -> WorkspaceWindow?
    @MainActor var sharedFeishuBridge: FeishuBridgeCoordinator? { get }
    func openNewWindow()
}

/// Default `WorkspaceSessionRegistry` backed by `AppDelegate`'s live windows and integrations.
final class AppSessionRegistry: WorkspaceSessionRegistry {
    private let windowsProvider: () -> [WorkspaceWindow]
    private let feishuBridgeProvider: @MainActor () -> FeishuBridgeCoordinator?
    private let openNewWindowHandler: () -> Void

    init(
        windowsProvider: @escaping () -> [WorkspaceWindow],
        feishuBridgeProvider: @escaping @MainActor () -> FeishuBridgeCoordinator?,
        openNewWindowHandler: @escaping () -> Void
    ) {
        self.windowsProvider = windowsProvider
        self.feishuBridgeProvider = feishuBridgeProvider
        self.openNewWindowHandler = openNewWindowHandler
    }

    var allLiveModels: [WorkspaceModel] {
        let windows = windowsProvider()
        var seen = Set<UUID>()
        var result: [WorkspaceModel] = []
        let candidates = windows.flatMap { $0.model.sessionStore.sessions } + windows.map(\.model)
        for candidate in candidates where !candidate.isClosed {
            if seen.insert(candidate.controlID).inserted {
                result.append(candidate)
            }
        }
        return result
    }

    func hostWindow(for model: WorkspaceModel) -> WorkspaceWindow? {
        let windows = windowsProvider()
        if let existing = model.window as? WorkspaceWindow, !existing.model.isClosed {
            return existing
        }
        if let owner = windows.first(where: { !$0.model.isClosed && $0.model.sessionStore === model.sessionStore }) {
            return owner
        }
        return windows.first(where: { !$0.model.isClosed })
    }

    @MainActor var sharedFeishuBridge: FeishuBridgeCoordinator? {
        feishuBridgeProvider()
    }

    func openNewWindow() {
        openNewWindowHandler()
    }
}

/// Per-window chrome state and active-session holder.
///
/// `WorkspaceWindow` mounts `WorkspaceView(chromeState:)` once and swaps `activeSession`
/// through this object instead of replacing `workspaceHostingView.rootView`, keeping SwiftUI's
/// root view identity stable across session switches while carrying window chrome cleanly.
final class WorkspaceWindowChromeState: ObservableObject {
    @Published var activeSession: WorkspaceModel
    @Published var tabStyle: WorkspaceTabStyle
    @Published var paneStyle: WorkspacePaneStyle
    @Published var sidebarVisible: Bool
    @Published var sidebarWidth: CGFloat
    @Published var sidebarFilterQuery: String
    @Published var sidebarFilterExpanded: Bool
    @Published var sidebarShowsActivity: Bool
    @Published var sidebarHostFilter: WorkspaceModel.SidebarHostFilter
    @Published var windowActive: Bool

    init(activeSession: WorkspaceModel) {
        self.activeSession = activeSession
        self.tabStyle = activeSession.tabStyle
        self.paneStyle = activeSession.paneStyle
        self.sidebarVisible = activeSession.sidebarVisible
        self.sidebarWidth = activeSession.sidebarWidth
        self.sidebarFilterQuery = activeSession.sidebarFilterQuery
        self.sidebarFilterExpanded = activeSession.sidebarFilterExpanded
        self.sidebarShowsActivity = activeSession.sidebarShowsActivity
        self.sidebarHostFilter = activeSession.sidebarHostFilter
        self.windowActive = activeSession.windowActive
    }

    /// Captures the outgoing session's live window-chrome fields before detaching it.
    func capture(from session: WorkspaceModel) {
        tabStyle = session.tabStyle
        paneStyle = session.paneStyle
        sidebarVisible = session.sidebarVisible
        sidebarWidth = session.sidebarWidth
        sidebarFilterQuery = session.sidebarFilterQuery
        sidebarFilterExpanded = session.sidebarFilterExpanded
        sidebarShowsActivity = session.sidebarShowsActivity
        sidebarHostFilter = session.sidebarHostFilter
        windowActive = session.windowActive
    }

    /// Synchronizes window-level chrome onto the incoming session and publishes it as `activeSession`.
    func apply(to session: WorkspaceModel, windowIsKey: Bool) {
        if session.tabStyle != tabStyle { session.tabStyle = tabStyle }
        if session.paneStyle != paneStyle { session.paneStyle = paneStyle }
        if session.sidebarVisible != sidebarVisible { session.sidebarVisible = sidebarVisible }
        _ = session.resizeSidebar(to: sidebarWidth, persist: false)
        if session.sidebarFilterQuery != sidebarFilterQuery { session.sidebarFilterQuery = sidebarFilterQuery }
        if session.sidebarFilterExpanded != sidebarFilterExpanded { session.sidebarFilterExpanded = sidebarFilterExpanded }
        session.adoptSidebarShowsActivity(sidebarShowsActivity)
        if session.sidebarHostFilter != sidebarHostFilter { session.sidebarHostFilter = sidebarHostFilter }
        let nextActive = windowActive || windowIsKey
        windowActive = nextActive
        session.updateWindowActivity(active: nextActive)
        activeSession = session
    }
}
