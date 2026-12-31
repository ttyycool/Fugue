import AppKit
import Combine
import FugueCodingAgents
import SwiftUI
import FugueControlProtocol

enum PaletteSubpage: Equatable {
    case theme
    case colorScheme
    case interfaceStyle
    case cursorStyle
    case optionKey
    /// A generic list of choices (Build 1758 "Change …" palette pages).
    case choice(String)
    /// Build 1853 browses folders inside the palette; the search field holds the path.
    case goToDirectory
    /// Build 1853 renames the focused pane on a palette page, as it renames tabs.
    case renamePane(UUID)
    /// Change Working/Blocked/Error/Done Status: the policy toggles with their values.
    case activityStatus(ProgramActivityState)
    /// The status page's Sound row.
    case activitySound(ProgramActivityState)
    /// Change Shortcut: every action by section with its shortcut; picking one records.
    case changeShortcut
    /// Multi-Agent Relay: hands off context from the specified pane to another coding agent.
    case agentRelay(UUID)
    /// Move Tab to: the sessions of this and other windows, a new session, or a new window.
    case moveTab(UUID)
    /// Add a remote host directly from the command palette.
    case addRemoteHost
    /// Pick an existing saved remote host to edit or rename.
    case editRemoteHost
    /// `presentNewSessionHostPage`: pick This Mac or a remote host to create a session on.
    case newSessionOnHost

    var placeholder: String {
        switch self {
        case .choice(let id): return PaletteChoice.placeholder(id)
        case .goToDirectory: return "Path…"
        case .renamePane: return "Pane name…"
        case .activityStatus: return "Search \(chip)…"
        case .changeShortcut: return "Search actions…"
        case .agentRelay: return "Add handoff note or filter agents…"
        case .moveTab: return "Move tab to…"
        case .addRemoteHost: return "ssh://me@host, https://host, /sock"
        case .editRemoteHost, .newSessionOnHost: return "Choose a host"
        default: return "Select \(chip)…"
        }
    }
    /// The page name Build 1853 shows as a chip in the search field.
    var chip: String {
        switch self {
        case .theme: return "Theme"
        case .colorScheme: return "Color Scheme"
        case .interfaceStyle: return "Interface Style"
        case .cursorStyle: return "Cursor Style"
        case .optionKey: return "Option Key Behavior"
        case .choice(let id): return PaletteChoice.chip(id)
        case .goToDirectory: return "Go to Directory"
        case .renamePane: return "Rename Pane"
        case .activityStatus(let state): return state.label + " Status"
        case .activitySound: return "Sound"
        case .changeShortcut: return "Change Shortcut"
        case .agentRelay: return "Relay to Agent"
        case .moveTab: return "Move Tab to"
        case .addRemoteHost: return "Add Remote Host"
        case .editRemoteHost: return "Edit Remote Host"
        case .newSessionOnHost: return "New Session on Host"
        }
    }
    /// The page Escape returns to on an empty field, when the page was opened from another page.
    var parent: PaletteSubpage? {
        if case .activitySound(let state) = self { return .activityStatus(state) }
        return nil
    }
}

/// Forwards a `@Published` property on `WorkspaceSession` directly onto `WorkspaceModel`
/// (preserving both single-source-of-truth mutations and `$property` Combine publishers).
@propertyWrapper
struct SessionPublished<Value> {
    private let keyPath: ReferenceWritableKeyPath<WorkspaceSession, Value>
    private let publisherKeyPath: KeyPath<WorkspaceSession, Published<Value>.Publisher>

    init(
        _ keyPath: ReferenceWritableKeyPath<WorkspaceSession, Value>,
        publisher: KeyPath<WorkspaceSession, Published<Value>.Publisher>
    ) {
        self.keyPath = keyPath
        self.publisherKeyPath = publisher
    }

    @available(*, unavailable, message: "@SessionPublished can only be used on WorkspaceModel")
    var wrappedValue: Value {
        get { fatalError() }
        set { fatalError() }
    }

    @available(*, unavailable, message: "@SessionPublished can only be used on WorkspaceModel")
    var projectedValue: Published<Value>.Publisher {
        fatalError()
    }

    static subscript(
        _enclosingInstance instance: WorkspaceModel,
        wrapped _: ReferenceWritableKeyPath<WorkspaceModel, Value>,
        storage storageKeyPath: ReferenceWritableKeyPath<WorkspaceModel, Self>
    ) -> Value {
        get { instance.session[keyPath: instance[keyPath: storageKeyPath].keyPath] }
        set { instance.session[keyPath: instance[keyPath: storageKeyPath].keyPath] = newValue }
    }

    static subscript(
        _enclosingInstance instance: WorkspaceModel,
        projected _: KeyPath<WorkspaceModel, Published<Value>.Publisher>,
        storage storageKeyPath: ReferenceWritableKeyPath<WorkspaceModel, Self>
    ) -> Published<Value>.Publisher {
        instance.session[keyPath: instance[keyPath: storageKeyPath].publisherKeyPath]
    }
}

/// Forwards a `@Published` property on `WorkspacePreferencesStore` directly onto `WorkspaceModel`.
@propertyWrapper
struct PreferencePublished<Value> {
    private let keyPath: ReferenceWritableKeyPath<WorkspacePreferencesStore, Value>
    private let publisherKeyPath: KeyPath<WorkspacePreferencesStore, Published<Value>.Publisher>

    init(
        _ keyPath: ReferenceWritableKeyPath<WorkspacePreferencesStore, Value>,
        publisher: KeyPath<WorkspacePreferencesStore, Published<Value>.Publisher>
    ) {
        self.keyPath = keyPath
        self.publisherKeyPath = publisher
    }

    @available(*, unavailable, message: "@PreferencePublished can only be used on WorkspaceModel")
    var wrappedValue: Value {
        get { fatalError() }
        set { fatalError() }
    }

    @available(*, unavailable, message: "@PreferencePublished can only be used on WorkspaceModel")
    var projectedValue: Published<Value>.Publisher {
        fatalError()
    }

    static subscript(
        _enclosingInstance instance: WorkspaceModel,
        wrapped _: ReferenceWritableKeyPath<WorkspaceModel, Value>,
        storage storageKeyPath: ReferenceWritableKeyPath<WorkspaceModel, Self>
    ) -> Value {
        get { instance.preferencesStore[keyPath: instance[keyPath: storageKeyPath].keyPath] }
        set { instance.preferencesStore[keyPath: instance[keyPath: storageKeyPath].keyPath] = newValue }
    }

    static subscript(
        _enclosingInstance instance: WorkspaceModel,
        projected _: KeyPath<WorkspaceModel, Published<Value>.Publisher>,
        storage storageKeyPath: ReferenceWritableKeyPath<WorkspaceModel, Self>
    ) -> Published<Value>.Publisher {
        instance.preferencesStore[keyPath: instance[keyPath: storageKeyPath].publisherKeyPath]
    }
}

enum FeishuNewTabRouteBehavior: Equatable, Sendable {
    /// Inherit the workspace session's `feishuDefaultRoute` when configured and Feishu is active.
    case inheritGroupDefault
    /// Do not inherit the session's default Feishu group (used by `--no-feishu-route`, explicit
    /// `--feishu-chat` override, Feishu `/new`, and scheduled task launches).
    case none
    /// The tab's topics open in this group, set without asking Feishu: the route a restored
    /// tab was saved with.
    case group(FeishuGroupDefaultRoute)

    /// What `window.new` is told; nil lets the server give the tab its session's default.
    var serverRoute: ServerNewTabFeishuRoute? {
        switch self {
        case .inheritGroupDefault: return nil
        case .none: return ServerNewTabFeishuRoute.none
        case .group(let route): return .chat(route)
        }
    }
}

final class WorkspaceModel: ObservableObject {
    static let localInteractionPreferencesDidChange = WorkspacePreferencesStore.localInteractionPreferencesDidChange
    static let fontSizeRange: ClosedRange<Double> = WorkspacePreferencesStore.fontSizeRange

    // MARK: - Collaborators

    let session: WorkspaceSession
    let preferencesStore: WorkspacePreferencesStore
    let sessionStore: WorkspaceSessionStore
    let applicationLinks: ApplicationLinkController
    let paletteStore = CommandPaletteStore()
    let paneDragging = PaneDragController()
    /// Holds terminal grids while the canvas animates pane frames (see `TerminalGridHold`).
    let terminalGridHold = TerminalGridHold()
    let tabDragging = TabReorderController()
    let sessionDragging = SessionDragController()
    let localTabClearMonitor = LocalTabSessionClearMonitor()

    var agentIntegrations: AgentIntegrationController?
    var feishuBridge: FeishuBridgeCoordinator?
    weak var sessionRegistry: WorkspaceSessionRegistry?
    /// Whether the tab menu offers Copy Web Shell Link: Web Shell is on. Reads the bridge the
    /// session already has, without making one.
    @MainActor var offersWebShellLink: Bool {
        (feishuBridge ?? sessionRegistry?.sharedFeishuBridge)?.preferences.webShellEnabled ?? false
    }

    @MainActor var resolvedFeishuBridge: FeishuBridgeCoordinator {
        if let feishuBridge { return feishuBridge }
        if let shared = sessionRegistry?.sharedFeishuBridge {
            feishuBridge = shared
            return shared
        }
        return sessionStore.standaloneFeishuBridge(defaults: defaults)
    }
    var localControlEndpoint: String?
    var preservingPaneDragAcrossTabSwitch = false
    let defaultStartShell: Bool
    var sessionFactory: ((String, WorkspaceSessionStore, Bool) -> WorkspaceModel)?
    #if DEBUG
    var debugActionTrace: DebugActionTrace?
    #endif

    let defaults: UserDefaults
    private var sessionForwardObservation: AnyCancellable?
    private var preferencesForwardObservation: AnyCancellable?
    private var shortcutObservation: AnyCancellable?

    // MARK: - Single-Source-of-Truth Session State (with `$` Combine Publishers)

    var controlID: UUID { session.controlID }
    /// The server hosting this session's terminals (this Mac's `fugue-server` or a remote host's);
    /// nil for a session whose terminals run in this app.
    var serverClient: FugueServerClient?
    var serverEventToken: UUID?
    /// fugue-server's rollup of each tab's (window's) blocks, as it last sent it (`activity.v1`),
    /// relayed verbatim in the control API listing.
    var serverWindowActivity: [UUID: ServerWindowActivityDTO] = [:]
    /// While a session restore makes this session's blocks on the server: they are created with
    /// `restored: true`, so the server's activity does not take a resumed agent's done for a new one.
    var restoringOnServer = false
    var serverSessionIDOverride: String?
    /// What this session's tabs share with fugue-server besides their panes: zoom and divider
    /// ratios (`WorkspaceServerLayoutSync.swift`).
    var serverLayoutSync = ServerLayoutSyncState()
    var serverSessionID: String { serverSessionIDOverride ?? ("session:" + controlID.uuidString) }
    @Published var remoteHostID: UUID?
    @Published var remoteHostName: String?
    var isRemoteSession: Bool { remoteHostID != nil }
    var initialDirectory: String { session.initialDirectory }
    var isClosed: Bool { session.isClosed }
    var panes: [UUID: TerminalPane] { session.panes }
    var resizedDividers: Set<UUID> {
        get { session.resizedDividers }
        set { session.resizedDividers = newValue }
    }

    @SessionPublished(\.workspaceName, publisher: \.$workspaceName)
    private(set) var workspaceName: String

    @SessionPublished(\.tabs, publisher: \.$tabs)
    var tabs: [WorkspaceTab]

    @SessionPublished(\.selectedTab, publisher: \.$selectedTab)
    var selectedTab: UUID?

    @SessionPublished(\.zoomed, publisher: \.$zoomed)
    var zoomed: UUID?

    @SessionPublished(\.mutedTabs, publisher: \.$mutedTabs)
    private(set) var mutedTabs: Set<UUID>

    @SessionPublished(\.feishuDefaultRoute, publisher: \.$feishuDefaultRoute)
    var feishuDefaultRoute: FeishuGroupDefaultRoute?

    func setFeishuDefaultRoute(_ route: FeishuGroupDefaultRoute?) {
        if let route {
            let cleanID = route.chatID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanID.isEmpty else {
                feishuDefaultRoute = nil
                return
            }
            let cleanName = route.chatName.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanMode = route.chatMode?.trimmingCharacters(in: .whitespacesAndNewlines)
            feishuDefaultRoute = FeishuGroupDefaultRoute(
                chatID: cleanID,
                chatName: cleanName.isEmpty ? cleanID : cleanName,
                chatMode: (cleanMode?.isEmpty == false) ? cleanMode : nil
            )
        } else {
            feishuDefaultRoute = nil
        }
    }

    // MARK: - Preferences Facade (Backed by `preferencesStore`)

    @PreferencePublished(\.colorScheme, publisher: \.$colorScheme)
    var colorScheme: WorkspaceColorScheme

    @PreferencePublished(\.cursorShadersEnabled, publisher: \.$cursorShadersEnabled)
    var cursorShadersEnabled: Bool

    @PreferencePublished(\.cursorShader, publisher: \.$cursorShader)
    var cursorShader: CursorShaderChoice

    @PreferencePublished(\.updateAutomation, publisher: \.$updateAutomation)
    var updateAutomation: AppUpdateAutomation

    @PreferencePublished(\.resetTabNameOnSessionClear, publisher: \.$resetTabNameOnSessionClear)
    var resetTabNameOnSessionClear: Bool

    @PreferencePublished(\.sessionClearTabNameTemplate, publisher: \.$sessionClearTabNameTemplate)
    var sessionClearTabNameTemplate: String

    var developer: DeveloperPreferences {
        get { preferencesStore.developer }
        set { preferencesStore.developer = newValue }
    }
    var agentRelayPreferences: AgentRelayPreferences {
        get { preferencesStore.agentRelayPreferences }
        set { preferencesStore.agentRelayPreferences = newValue }
    }
    var typography: TerminalTypography {
        get { preferencesStore.typography }
        set { preferencesStore.typography = newValue }
    }
    var selectionPreferences: TerminalSelectionPreferences {
        get { preferencesStore.selectionPreferences }
        set { preferencesStore.selectionPreferences = newValue }
    }
    var localPreferences: WorkspaceLocalPreferences {
        get { preferencesStore.localPreferences }
        set { preferencesStore.localPreferences = newValue }
    }
    var chromeButtons: ChromeButtonPreferences {
        get { preferencesStore.chromeButtons }
        set { preferencesStore.chromeButtons = newValue }
    }
    var paneBehavior: PaneBehaviorPreferences {
        get { preferencesStore.paneBehavior }
        set { preferencesStore.paneBehavior = newValue }
    }
    var terminalBehavior: TerminalBehaviorPreferences {
        get { preferencesStore.terminalBehavior }
        set { preferencesStore.terminalBehavior = newValue }
    }
    var terminalInput: TerminalInputPreferences {
        get { preferencesStore.terminalInput }
        set { preferencesStore.terminalInput = newValue }
    }
    var notifications: NotificationPreferences {
        get { preferencesStore.notifications }
        set { preferencesStore.notifications = newValue }
    }
    var terminalPadding: TerminalPaddingPreferences {
        get { preferencesStore.terminalPadding }
        set { preferencesStore.terminalPadding = newValue }
    }
    var terminalColors: TerminalColorPreferences {
        get { preferencesStore.terminalColors }
        set { preferencesStore.terminalColors = newValue }
    }
    var terminalSession: TerminalSessionPreferences {
        get { preferencesStore.terminalSession }
        set { preferencesStore.terminalSession = newValue }
    }
    var tabIcons: TabIconPreferences {
        get { preferencesStore.tabIcons }
        set { preferencesStore.tabIcons = newValue }
    }
    var interfaceAppearance: WorkspaceInterfaceAppearance {
        get { preferencesStore.interfaceAppearance }
        set { preferencesStore.interfaceAppearance = newValue }
    }
    var fontSize: CGFloat {
        get { preferencesStore.fontSize }
        set { preferencesStore.fontSize = newValue }
    }
    var inactivePaneFade: InactivePaneFade {
        get { preferencesStore.inactivePaneFade }
        set { preferencesStore.inactivePaneFade = newValue }
    }
    var fadeInactiveWindows: Bool {
        get { preferencesStore.fadeInactiveWindows }
        set { preferencesStore.fadeInactiveWindows = newValue }
    }
    var animationStyle: WorkspaceAnimationStyle {
        get { preferencesStore.animationStyle }
        set { preferencesStore.animationStyle = newValue }
    }
    var paneStyle: WorkspacePaneStyle {
        get { preferencesStore.paneStyle }
        set { preferencesStore.paneStyle = newValue }
    }
    var showsPaneHeaders: Bool {
        get { preferencesStore.showsPaneHeaders }
        set { preferencesStore.showsPaneHeaders = newValue }
    }
    var tabStyle: WorkspaceTabStyle {
        get { preferencesStore.tabStyle }
        set { preferencesStore.tabStyle = newValue }
    }
    var sidebarVisible: Bool {
        get { preferencesStore.sidebarVisible }
        set { preferencesStore.sidebarVisible = newValue }
    }
    var sidebarWidth: CGFloat {
        get { preferencesStore.sidebarWidth }
        set { preferencesStore.sidebarWidth = newValue }
    }
    var improveTextContrast: Bool {
        get { preferencesStore.improveTextContrast }
        set { preferencesStore.improveTextContrast = newValue }
    }
    var autobalanceSplits: Bool {
        get { preferencesStore.autobalanceSplits }
        set { preferencesStore.autobalanceSplits = newValue }
    }
    var bouncesTabIcons: Bool {
        get { preferencesStore.bouncesTabIcons }
        set { preferencesStore.bouncesTabIcons = newValue }
    }
    var sidebarTextPointSize: Double? {
        get { preferencesStore.sidebarTextPointSize }
        set { preferencesStore.sidebarTextPointSize = newValue }
    }
    var sidebarTextSize: CGFloat { preferencesStore.sidebarTextSize }
    var preservesWindowWidthOnSidebarToggle: Bool {
        get { preferencesStore.preservesWindowWidthOnSidebarToggle }
        set { preferencesStore.preservesWindowWidthOnSidebarToggle = newValue }
    }
    var sidebarSwipeMode: SidebarSwipeMode {
        get { preferencesStore.sidebarSwipeMode }
        set { preferencesStore.sidebarSwipeMode = newValue }
    }
    var appIcon: AppIconChoice {
        get { preferencesStore.appIcon }
        set { preferencesStore.appIcon = newValue }
    }
    var appIconVisibility: AppIconVisibility {
        get { preferencesStore.appIconVisibility }
        set { preferencesStore.appIconVisibility = newValue }
    }
    var shellIconTheme: ShellIconTheme {
        get { preferencesStore.shellIconTheme }
        set { preferencesStore.shellIconTheme = newValue }
    }
    var smoothTerminalResizing: Bool {
        get { preferencesStore.smoothTerminalResizing }
        set { preferencesStore.smoothTerminalResizing = newValue }
    }
    var language: AppLanguage {
        get { preferencesStore.language }
        set { preferencesStore.language = newValue }
    }
    var showWindowOnLaunch: Bool {
        get { preferencesStore.showWindowOnLaunch }
        set { preferencesStore.showWindowOnLaunch = newValue }
    }
    var keepRunningAfterLastWindowClosed: Bool {
        get { preferencesStore.keepRunningAfterLastWindowClosed }
        set { preferencesStore.keepRunningAfterLastWindowClosed = newValue }
    }
    var pastesOnMiddleClick: Bool {
        get { preferencesStore.pastesOnMiddleClick }
        set { preferencesStore.pastesOnMiddleClick = newValue }
    }
    var confirmUnsafePaste: Bool {
        get { preferencesStore.confirmUnsafePaste }
        set { preferencesStore.confirmUnsafePaste = newValue }
    }
    var pinnedPaletteCommandIDs: [String] {
        get { preferencesStore.pinnedPaletteCommandIDs }
        set { preferencesStore.pinnedPaletteCommandIDs = newValue }
    }
    var restoresSessionsOnLaunch: Bool {
        get { preferencesStore.restoresSessionsOnLaunch }
        set { preferencesStore.restoresSessionsOnLaunch = newValue }
    }
    var motionEnabled: Bool { preferencesStore.motionEnabled }
    var effectiveTextContrast: Bool { preferencesStore.effectiveTextContrast }

    func isPaletteCommandPinned(_ id: String) -> Bool { preferencesStore.isPaletteCommandPinned(id) }
    func togglePinnedPaletteCommand(_ id: String) { preferencesStore.togglePinnedPaletteCommand(id) }
    func isTabButtonVisible(_ button: WorkspaceTabBarButton) -> Bool { preferencesStore.isTabButtonVisible(button) }
    func toggleTabButton(_ button: WorkspaceTabBarButton) { preferencesStore.toggleTabButton(button) }
    func isPaneButtonVisible(_ button: WorkspacePaneHeaderButton) -> Bool { preferencesStore.isPaneButtonVisible(button) }
    func togglePaneButton(_ button: WorkspacePaneHeaderButton) { preferencesStore.togglePaneButton(button) }
    func setPaneBehavior(_ value: PaneBehaviorPreferences) { paneBehavior = value }
    func setAutobalanceSplits(_ value: Bool) { guard !isClosed else { return }; autobalanceSplits = value }
    func setInactivePaneFade(_ value: InactivePaneFade) { guard !isClosed else { return }; inactivePaneFade = value }
    func setFadeInactiveWindows(_ value: Bool) { guard !isClosed else { return }; fadeInactiveWindows = value }
    func toggleTabStyle() { preferencesStore.toggleTabStyle() }
    func persistSidebarWidth() { preferencesStore.persistSidebarWidth() }
    func changeFont(_ delta: CGFloat) { preferencesStore.changeFont(delta) }

    // MARK: - Themes & Appearance UI State

    var paletteRenderedRows: [String] = []
    /// Each rendered row's detail (its shortcut or value) and section title, for the debug state.
    var paletteRenderedDetails: [[String]] = []
    var availableThemes: [WorkspaceTheme] { preferencesStore.availableThemes }
    func paletteThemes(dark: Bool) -> [WorkspaceTheme] { preferencesStore.paletteThemes(dark: dark) }
    var customThemes: [WorkspaceTheme] { preferencesStore.customThemes }
    var importedThemes: [WorkspaceTheme] { preferencesStore.importedThemes }
    var themeSelection: WorkspaceThemeSelection {
        get { preferencesStore.themeSelection }
        set { preferencesStore.themeSelection = newValue }
    }
    var themeID: String { preferencesStore.themeID(dark: dark) }
    func refreshShellIconPalettes() { preferencesStore.refreshShellIconPalettes() }
    var theme: WorkspaceTheme? { preferencesStore.theme(dark: dark) }

    @Published var themeEditorDraft: ThemeEditorDraft?
    @Published var importThemeFile = false
    @Published var themeImportError: String?
    @Published private(set) var themeImportLoading = false

    @discardableResult func importTheme(at url: URL) throws -> WorkspaceTheme {
        guard !isClosed, !themeImportLoading else { throw ThemeImportFailure(message: L("This workspace is closed or an import is in progress.")) }
        return try preferencesStore.commitImportedTheme(ThemeImporter.read(url))
    }
    func importThemeInBackground(at url: URL, reader: @escaping (URL) throws -> WorkspaceTheme = ThemeImporter.read) {
        guard !isClosed, !themeImportLoading else { return }
        themeImportLoading = true
        themeImportError = nil
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try reader(url) }
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isClosed else { return }
                self.themeImportLoading = false
                do { _ = try self.preferencesStore.commitImportedTheme(result.get()) }
                catch { self.themeImportError = error.localizedDescription }
            }
        }
    }
    func removeImportedTheme(_ id: String) { preferencesStore.removeImportedTheme(id) }
    func removeCustomTheme(_ id: String) { preferencesStore.removeCustomTheme(id) }
    func themeDraftValidation(_ draft: ThemeEditorDraft) -> String? { preferencesStore.themeDraftValidation(draft) }
    @discardableResult func saveThemeDraft(_ draft: ThemeEditorDraft) throws -> WorkspaceTheme {
        try preferencesStore.saveThemeDraft(draft)
    }

    // MARK: - Window, Overlay & Palette UI State

    @Published var agentRelayHistory: [AgentRelayRecord] = []
    @Published var shortcutController: ShortcutController? {
        didSet {
            shortcutObservation = isClosed ? nil : shortcutController?.objectWillChange.sink { [weak self] _ in
                guard let self, !self.isClosed else { return }
                self.objectWillChange.send()
            }
        }
    }
    var onRecordedShortcut: ((NSEvent) -> Bool)?

    var paletteSelection: PaletteSelection {
        get { paletteStore.selection }
        set { paletteStore.selection = newValue }
    }
    var paletteQuery: String {
        get { paletteStore.query }
        set { paletteStore.query = newValue }
    }
    weak var paletteSearchField: NSTextField?
    var paletteRenameTabID: UUID? {
        get { paletteStore.renameTabID }
        set { paletteStore.renameTabID = newValue }
    }
    private var paletteRenameReturn: (query: String, selection: PaletteSelection)?
    var paletteRenameWorkspace: Bool {
        get { paletteStore.renameWorkspace }
        set { paletteStore.renameWorkspace = newValue }
    }
    var paletteRenameSessionID: UUID? {
        get { paletteStore.renameSessionID }
        set { paletteStore.renameSessionID = newValue }
    }
    private var paletteWorkspaceRenameReturn: (query: String, selection: PaletteSelection)?
    var palettePaneTransfer: PaneTabTransferContext? {
        get { paletteStore.paneTransfer }
        set { paletteStore.paneTransfer = newValue }
    }
    private var paletteTransferReturn: (query: String, selection: PaletteSelection)?
    var paletteSubpage: PaletteSubpage? {
        get { paletteStore.subpage }
        set { paletteStore.subpage = newValue }
    }
    private var paletteSubpageReturn: (query: String, selection: PaletteSelection)?
    var paletteRecordingActionID: String? {
        get { paletteStore.recordingActionID }
        set { paletteStore.recordingActionID = newValue }
    }
    var paletteRecordingActionTitle: String? {
        get { paletteStore.recordingActionTitle }
        set { paletteStore.recordingActionTitle = newValue }
    }
    private var paletteRecordingReturn: (query: String, selection: PaletteSelection)?
    private var directoryListing: (query: String, base: String, entries: [PathCandidate])?

    @Published var showPalette = false {
        didSet {
            guard showPalette != oldValue else { return }
            if showPalette {
                if isInlineRenamingSession { commitInlineSessionRename(restoringTerminalFocus: false) }
                showActivity = false
                showSessionPopup = false
                dismissPathBrowser(restoringFocus: false)
                if !isSidebarFiltering { sidebarFilterExpanded = false }
                sidebarFilterFocusPending = false
                paletteRenameTabID = nil; paletteRenameReturn = nil
                paletteRenameWorkspace = false; paletteRenameSessionID = nil; paletteWorkspaceRenameReturn = nil
                palettePaneTransfer = nil; paletteTransferReturn = nil
                paletteSubpage = nil; paletteSubpageReturn = nil
                paletteRecordingActionID = nil; paletteRecordingActionTitle = nil; paletteRecordingReturn = nil
                paletteQuery = ""
                paletteSelection.reset()
                if let field = paletteSearchField, let window, field.window === window {
                    field.stringValue = ""
                }
                focusPaletteSearchField()
            } else {
                paletteRenameTabID = nil; paletteRenameReturn = nil
                paletteRenameWorkspace = false; paletteRenameSessionID = nil; paletteWorkspaceRenameReturn = nil
                palettePaneTransfer = nil; paletteTransferReturn = nil
                paletteSubpage = nil; paletteSubpageReturn = nil
                paletteRecordingActionID = nil; paletteRecordingActionTitle = nil; paletteRecordingReturn = nil
                if let field = paletteSearchField, let window {
                    let editor = field.currentEditor()
                    if window.firstResponder === field || (editor != nil && window.firstResponder === editor) {
                        window.makeFirstResponder(nil)
                    }
                }
                restoreTerminalFocus()
            }
        }
    }

    @Published var showSessionPopup = false {
        didSet {
            guard showSessionPopup != oldValue else { return }
            if showSessionPopup {
                if isInlineRenamingSession { commitInlineSessionRename(restoringTerminalFocus: false) }
                dismissPathBrowser(restoringFocus: false)
                if showPalette { showPalette = false }
                if showActivity { showActivity = false }
            } else {
                restoreTerminalFocus()
            }
        }
    }

    @Published var showActivity = false {
        didSet {
            guard showActivity != oldValue else { return }
            if showActivity {
                dismissPathBrowser(restoringFocus: false)
                if showPalette { showPalette = false }
            } else { restoreTerminalFocus() }
        }
    }

    @Published var showSettings = false {
        didSet {
            guard showSettings != oldValue else { return }
            settingsBlocksInput = showSettings
            if showSettings {
                settingsPresentationPending = (window != nil)
                ShortcutToolTipController.shared.dismiss()
                showActivity = false
                dismissPathBrowser(restoringFocus: false)
            } else {
                settingsPresentationPending = false
                pendingSettingsActivate = false
                pendingSettingsPage = nil
                pendingSettingsTarget = nil
                restoreTerminalFocus()
            }
        }
    }
    @Published var pendingSettingsPage: SettingsPage?
    @Published var pendingSettingsTarget: String?
    @Published var pendingSettingsActivity: ProgramActivityState?
    var pendingSettingsActivate = false
    /// True between `showSettings = true` and `WorkspaceSettingsPresenter.apply` finishing its
    /// initial presentation so transient activation/menu-dismiss `windowDidBecomeKey` events on
    /// `WorkspaceWindow` cannot prematurely clear `settingsBlocksInput`.
    var settingsPresentationPending = false
    /// The tab showing the onboarding guide (Open Onboarding Session…).
    @Published var onboardingTabID: UUID?
    @Published private(set) var settingsBlocksInput = false
    func settingsDidBecomeKey() { if showSettings, !isClosed, !settingsBlocksInput { settingsBlocksInput = true } }
    func clearSettingsInputBlock() { if settingsBlocksInput { settingsBlocksInput = false } }
    /// Hands an already-open Settings window over during an in-window session switch so
    /// Settings stays open in place behind the newly activated workspace without blocking input.
    func transferSettingsState(to next: WorkspaceModel) {
        guard showSettings else { return }
        let page = pendingSettingsPage
        let target = pendingSettingsTarget
        let activity = pendingSettingsActivity
        pendingSettingsPage = nil
        pendingSettingsTarget = nil
        pendingSettingsActivity = nil
        pendingSettingsActivate = false
        settingsPresentationPending = false
        showSettings = false
        settingsBlocksInput = false
        next.pendingSettingsPage = page
        next.pendingSettingsTarget = target
        next.pendingSettingsActivity = activity
        next.showSettings = true
        next.settingsPresentationPending = false
        next.pendingSettingsActivate = false
        next.clearSettingsInputBlock()
    }

    @Published var error: String? {
        didSet {
            if error != nil { showActivity = false; dismissPathBrowser(restoringFocus: false) }
            if error == nil, oldValue != nil { restoreTerminalFocus() }
        }
    }

    @Published var notificationAuthorization = NotificationAuthorization.unknown
    @Published private(set) var lastTerminalNotification: TerminalNotification?
    @Published private(set) var notificationRequestCount = 0
    @Published private(set) var activitySoundRequestCount = 0
    @Published private(set) var lastActivitySound: ProgramActivitySound?
    var onSystemNotification: ((TerminalNotification) -> Void)?
    var onProgramSound: ((ProgramActivitySound) -> Void)?
    var onNotificationStateChanged: (() -> Void)?
    var onRequestNotificationAuthorization: (() -> Void)?
    var onOpenNotificationSettings: (() -> Void)?

    private struct PendingStatusAlertKey: Hashable {
        let paneID: UUID
        let recordID: String
    }
    private struct PendingStatusAlert {
        let state: ProgramActivityState
        let workItem: DispatchWorkItem
        /// The turn of a server-activity alert (`activity.v1`); nil for a legacy record's.
        var turn: UInt64? = nil
    }
    /// The pending-alert key of a block's server activity (one per block, not per record).
    private static let activityAlertRecordID = "\u{0}activity"

    private var pendingStatusAlerts: [PendingStatusAlertKey: PendingStatusAlert] = [:]
    /// Brief dwell before firing sounds/macOS notifications so transient startup status blips
    /// (e.g. an agent emitting `blocked:kind=auth` for ~20 ms before `idle`) self-cancel.
    var statusAlertSettleDelay: TimeInterval = NSClassFromString("XCTestCase") == nil ? 0.35 : 0
    /// Longer dwell for panes reopened by `SessionRestore` before user input, giving parallel
    /// agent launches headroom to finish credential/session hydration without burst alerts.
    var restoredStatusAlertSettleDelay: TimeInterval = NSClassFromString("XCTestCase") == nil ? 2.5 : 0

    private(set) var paneGeometryRevision: UInt64 = 0
    @Published var sidebarGroupCollapsed = false {
        didSet {
            if sidebarGroupCollapsed != oldValue {
                sessionStore.setCollapsed(sidebarGroupCollapsed, for: controlID)
                paneGeometryRevision &+= 1
            }
        }
    }
    @Published var sidebarFilterQuery = "" {
        didSet {
            let wasFiltering = !oldValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let nowFiltering = isSidebarFiltering
            if nowFiltering, !sidebarFilterExpanded { sidebarFilterExpanded = true }
            if wasFiltering != nowFiltering {
                paneGeometryRevision &+= 1
                tabDragging.clear()
            }
        }
    }
    /// `SidebarHostFilterPopover`: filter sidebar sessions by All Hosts, Online Hosts,
    /// or a specific set of selected hosts (`localHostKey` = This Mac, or remote host UUID).
    enum SidebarHostFilter: Equatable {
        case all
        case online
        case selected(Set<String>)
        static let localHostKey = "local"
    }
    @Published var sidebarHostFilter: SidebarHostFilter = .all
    @Published var showSidebarHostFilterPopover = false
    @Published var showSidebarNewSessionHostPopover = false
    @Published var collapsedHostKeys: Set<String> = []
    @Published var paletteAddHostError: String?
    @Published var paletteAddHostConnecting = false
    @Published var sidebarFilterExpanded = false
    @Published private(set) var sidebarFilterHoverPreview = false

    enum SidebarActivityGrouping: String { case session, priority }
    @Published var sidebarActivityGrouping = SidebarActivityGrouping.priority
    @Published var sidebarShowsActivity = false {
        didSet {
            if sidebarShowsActivity != oldValue {
                if sidebarShowsActivity && isInlineRenamingSession {
                    commitInlineSessionRename(restoringTerminalFocus: false)
                }
                paneGeometryRevision &+= 1
                tabDragging.clear()
                // A mode carried over from the window (`adoptSidebarShowsActivity`) is already
                // what the sidebar shows: no swap, no glide.
                guard !adoptingSidebarActivity else { return }
                sidebarActivityTransitionUntil = motionEnabled && tabStyle.isSidebar && sidebarVisible
                    ? ProcessInfo.processInfo.systemUptime + 0.32
                    : 0
                sidebarActivitySwapFrom = oldValue
                DispatchQueue.main.async { [weak self] in self?.sidebarActivitySwapFrom = nil }
            }
        }
    }
    @Published private(set) var sidebarActivitySwapFrom: Bool?
    private var adoptingSidebarActivity = false
    /// The window's Activity mode, handed to a session it switches to. The sidebar draws every
    /// session's rows, so a click on another session's row switches session; to the incoming
    /// session this is not a toggle. Treating it as one drew the session list for a turn and
    /// glided back to the Activity list, so the list seemed to reorder under the click.
    func adoptSidebarShowsActivity(_ shown: Bool) {
        guard shown != sidebarShowsActivity else { return }
        adoptingSidebarActivity = true
        defer { adoptingSidebarActivity = false }
        sidebarShowsActivity = shown
    }
    private(set) var sidebarActivityTransitionUntil: TimeInterval = 0
    var isSidebarActivityTransitioning: Bool {
        motionEnabled && (sidebarActivitySwapFrom != nil || ProcessInfo.processInfo.systemUptime < sidebarActivityTransitionUntil)
    }

    weak var sidebarFilterField: NSTextField?
    weak var sidebarSessionRenameField: NSTextField?
    var sidebarChromeFrames: [String: NSRect] = [:]
    var transientOverlayFrames: [String: NSRect] = [:]
    private(set) var sidebarFilterFocusPending = false

    @Published private(set) var systemDark: Bool
    @Published private(set) var windowActive = false
    private var preparingNativeFocus = false
    private(set) var pathBrowser: TerminalPathBrowser?
    /// Opens a window with a session of its own for the tab; returns that window.
    var onPresentTab: ((UUID, TabPresentationPlacement?) -> WorkspaceWindow?)?
    /// Opens a mirror window showing this window's sessions, the tab selected; returns that window.
    var onMirrorTab: ((UUID, TabPresentationPlacement?) -> WorkspaceWindow?)?
    weak var window: NSWindow? {
        didSet {
            updateWindowMinimum()
            reportServerView(window == nil ? nil : selectedTab)
        }
    }

    // MARK: - Initialization

    init(
        cwd: String,
        defaults: UserDefaults = .app,
        startShell: Bool = true,
        sessionStore: WorkspaceSessionStore? = nil,
        registerInStore: Bool = true,
        sessionRegistry: WorkspaceSessionRegistry? = nil,
        controlID: UUID = UUID(),
        serverClient: FugueServerClient? = nil
    ) {
        self.serverClient = serverClient
        let resolvedStore = sessionStore ?? WorkspaceSessionStore()
        let resolvedRegistry = sessionRegistry ?? resolvedStore.registry
        self.sessionStore = resolvedStore
        self.sessionRegistry = resolvedRegistry
        self.defaultStartShell = startShell
        self.defaults = defaults
        self.applicationLinks = ApplicationLinkController(defaults: defaults)
        self.preferencesStore = WorkspacePreferencesStore(defaults: defaults)
        self.systemDark = NSApplication.shared.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua

        var existingNames = Set((NSApp?.windows ?? []).compactMap { ($0 as? WorkspaceWindow)?.model.workspaceName })
        existingNames.formUnion((NSApp?.windows ?? []).compactMap { $0 as? WorkspaceWindow }.flatMap { $0.model.sessionStore.sessions.map(\.workspaceName) })
        if let registry = resolvedRegistry {
            existingNames.formUnion(registry.allLiveModels.map(\.workspaceName))
        }
        existingNames.formUnion(resolvedStore.sessions.map(\.workspaceName))
        let defaultName = WorkspaceSlug.nextDefault(avoiding: existingNames)
        self.session = WorkspaceSession(controlID: controlID, initialDirectory: cwd, defaultWorkspaceName: defaultName)

        bindCollaboratorCallbacks()

        if registerInStore {
            resolvedStore.register(self)
        }
        if startShell {
            newTab(cwd: cwd)
        }
    }

    private func bindCollaboratorCallbacks() {
        sessionForwardObservation = session.objectWillChange.sink { [weak self] _ in
            guard let self, !self.isClosed else { return }
            self.objectWillChange.send()
        }
        preferencesForwardObservation = preferencesStore.objectWillChange.sink { [weak self] _ in
            guard let self, !self.isClosed else { return }
            self.objectWillChange.send()
        }

        session.callbacks = WorkspaceSession.Callbacks(
            onTabsDidChange: { [weak self] in
                guard let self else { return }
                self.scheduleServerRatioPush()
                self.scheduleServerFloatingPush()
                self.noteServerPaneFocus()
                self.dismissPathBrowser(restoringFocus: false)
                self.updateWindowMinimum()
                if let target = self.paletteRenameTabID, !self.tabs.contains(where: { $0.id == target }) {
                    self.showPalette = false
                }
                if self.palettePaneTransfer != nil, !self.paneTransferContextIsValid {
                    self.showPalette = false
                }
                self.applicationLinks.dismissInvalid()
            },
            onSelectedTabDidChange: { [weak self] oldValue, newValue in
                guard let self else { return }
                if self.window != nil { self.reportServerView(newValue) }
                self.unzoomOnServerWhenSelected(newValue)
                if self.window != nil {
                    self.markStatusesSeen(in: oldValue)
                    self.markStatusesSeen(in: newValue)
                }
                (self.window as? WorkspaceWindow)?.cursorEffectOverlay.resetContext()
                self.applicationLinks.dismiss()
                if !self.preservingPaneDragAcrossTabSwitch {
                    self.paneDragging.end()
                }
                self.dismissPathBrowser(restoringFocus: false)
                if self.paletteRenameTabID != nil || self.palettePaneTransfer != nil {
                    self.showPalette = false
                }
            },
            onZoomedDidChange: { [weak self] oldValue, newValue in
                guard let self else { return }
                (self.window as? WorkspaceWindow)?.cursorEffectOverlay.resetContext()
                self.dismissPathBrowser(restoringFocus: false)
                self.pushZoomToServer(from: oldValue, to: newValue)
            },
            onPanesDidChange: { [weak self] in
                self?.onNotificationStateChanged?()
            },
            onNotificationStateChanged: { [weak self] in
                self?.onNotificationStateChanged?()
            }
        )

        session.clearTabNameTemplateProvider = { [weak self] in
            guard let self else { return SessionClearTabNamingPreference.defaultTemplate }
            return SessionClearTabNamingPreference.effectiveTemplate(self.preferencesStore.defaults)
        }

        preferencesStore.callbacks = WorkspacePreferencesStore.Callbacks(
            onTypographyChanged: { [weak self] in
                self?.dismissPathBrowser()
                self?.updateWindowMinimum()
            },
            onTrackpadGesturesChanged: { [weak self] in
                self?.panes.values.forEach { $0.view?.cancelTrackpadGestures() }
            },
            onShowRecentPathsChanged: { [weak self] show in
                self?.pathBrowser?.setShowsRecentPaths(show)
            },
            onChromeButtonsChanged: { [weak self] in
                self?.paneGeometryRevision &+= 1
            },
            onApplicationLinksChanged: { [weak self] in
                self?.applicationLinks.dismiss()
            },
            onNotificationsChanged: { [weak self] next in
                guard let self else { return }
                self.panes.values.forEach { $0.tabActivityPreferences = next }
                self.onNotificationStateChanged?()
            },
            onTerminalSessionChanged: { [weak self] _ in
                self?.applyTitlePreference()
            },
            onInterfaceAppearanceChanged: { [weak self] in
                self?.dismissPathBrowser(restoringFocus: false)
            },
            onThemePreferencesChanged: { [weak self] in
                self?.dismissPathBrowser(restoringFocus: false)
            },
            onFontSizeChanged: { [weak self] in
                self?.dismissPathBrowser()
                self?.updateWindowMinimum()
            },
            onColorSchemeAutoSelected: { [weak self] in
                self?.refreshSystemAppearance()
            },
            onPaneStyleChanged: { [weak self] in
                guard let self else { return }
                self.paneGeometryRevision &+= 1
                self.paneDragging.end()
                self.dismissPathBrowser(restoringFocus: false)
                self.updateWindowMinimum()
            },
            onShowsPaneHeadersChanged: { [weak self] in
                guard let self else { return }
                self.paneGeometryRevision &+= 1
                self.paneDragging.end()
                self.updateWindowMinimum()
            },
            onTabStyleChanged: { [weak self] in
                self?.refreshChromeGeometry()
            },
            onSidebarVisibleChanged: { [weak self] in
                self?.refreshChromeGeometry()
            },
            onSidebarSwipeModeChanged: { [weak self] in
                self?.panes.values.forEach { $0.view?.cancelTrackpadGestures() }
            },
            onSessionClearTabNameTemplateChanged: { [weak self] in
                self?.session.refreshClearPlaceholders()
            }
        )
    }

    // MARK: - Palette Helpers

    func openPaletteSubpage(_ subpage: PaletteSubpage, query: String = "") {
        guard !isClosed else { return }
        let context = showPalette ? (query: paletteQuery, selection: paletteSelection) : nil
        if !showPalette { showPalette = true }
        paletteSubpageReturn = context
        paletteSubpage = subpage
        if subpage == .addRemoteHost {
            paletteAddHostError = nil
            paletteAddHostConnecting = false
        }
        setPaletteQuery(query)
        focusPaletteSearchField()
    }

    func openNestedPaletteSubpage(_ subpage: PaletteSubpage) {
        guard showPalette, !isClosed else { return }
        let from = paletteSubpage
        paletteSubpage = subpage
        setPaletteQuery("")
        focusPaletteSearchField()
        if case .activitySound? = from, case .activityStatus = subpage { paletteSelection.select(5) } else { paletteSelection.reset() }
    }

    var goToDirectoryEntries: [PathCandidate] {
        guard paletteSubpage == .goToDirectory else { return [] }
        let base = focusedPane?.cwd ?? initialDirectory
        if let cached = directoryListing, cached.query == paletteQuery, cached.base == base { return cached.entries }
        let home = FugueStateDirectory.effectiveHomeDirectoryURL().path
        let entries = LocalPathCatalog.entries(query: paletteQuery, base: base, home: home, recents: []).filter(\.directory)
        directoryListing = (paletteQuery, base, entries)
        return entries
    }

    func completePaletteQuery(_ query: String) {
        setPaletteQuery(query)
        paletteSelection.reset()
    }

    func submitGoToDirectory(_ candidate: PathCandidate) {
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: candidate.path, isDirectory: &directory), directory.boolValue else { return }
        showPalette = false
        newTab(cwd: candidate.path)
    }

    func submitPaneRename(_ id: UUID, draft: String) {
        guard let pane = panes[id] else { return }
        _ = try? pane.setLabel(draft)
        if showPalette { showPalette = false }
    }

    func beginPaletteShortcutRecording(actionID: String, title: String) {
        guard !isClosed, let controller = shortcutController, controller.canRecord(actionID) else { return }
        let context = showPalette ? (query: paletteQuery, selection: paletteSelection) : nil
        if !showPalette { showPalette = true }
        paletteRecordingReturn = context
        paletteRecordingActionID = actionID
        paletteRecordingActionTitle = title
        setPaletteQuery("")
    }

    func finishPaletteShortcutRecording() {
        let context = paletteRecordingReturn
        paletteRecordingActionID = nil
        paletteRecordingActionTitle = nil
        paletteRecordingReturn = nil
        if let context {
            setPaletteQuery(context.query)
            paletteSelection = context.selection
        }
        focusPaletteSearchField()
    }

    var tabRenameDraft: String { paletteQuery.trimmingCharacters(in: .whitespacesAndNewlines) }
    var workspaceRenameDraft: String { paletteQuery.trimmingCharacters(in: .whitespacesAndNewlines) }
    var canSubmitWorkspaceRename: Bool {
        guard showPalette, !isClosed, !settingsBlocksInput, error == nil, window?.attachedSheet == nil,
              NSApp.modalWindow == nil, paletteRenameWorkspace else { return false }
        return workspaceRenameDraft.unicodeScalars.count <= 128 && workspaceRenameDraft.unicodeScalars.allSatisfy {
            $0.value >= 32 && !(127...159).contains($0.value) && !CharacterSet.newlines.contains($0)
        }
    }
    var workspaceRenameActionTitle: String {
        workspaceRenameDraft.isEmpty ? "Restore Default Name" : "Rename Session to “\(workspaceRenameDraft)”"
    }
    var canSubmitTabRename: Bool {
        guard showPalette, !isClosed, !settingsBlocksInput, error == nil, window?.attachedSheet == nil,
              NSApp.modalWindow == nil, let target = paletteRenameTabID,
              tabs.contains(where: { $0.id == target }) else { return false }
        return tabRenameDraft.unicodeScalars.allSatisfy {
            $0.value >= 32 && !(127...159).contains($0.value) && !CharacterSet.newlines.contains($0)
        }
    }
    var tabRenameActionTitle: String { tabRenameDraft.isEmpty ? "Restore Default Title" : "Rename to “\(tabRenameDraft)”" }

    func setPaletteQuery(_ query: String) {
        paletteSearchField?.setTextClearingIME(query)
        paletteQuery = query
    }

    func focusPaletteSearchField() {
        guard showPalette, !isClosed, paletteRecordingActionID == nil else { return }
        if let field = paletteSearchField as? QueryTextField {
            _ = field.focusAndActivateInputContext(selectAll: false)
        } else if let field = paletteSearchField, let window, field.window === window {
            _ = window.makeFirstResponder(field)
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.showPalette, !self.isClosed, self.paletteRecordingActionID == nil else { return }
            if let field = self.paletteSearchField as? QueryTextField {
                _ = field.focusAndActivateInputContext(selectAll: false)
            } else if let field = self.paletteSearchField, let window = self.window, field.window === window {
                _ = window.makeFirstResponder(field)
            }
        }
    }

    func cancelPalette() {
        guard showPalette, !isClosed else { return }
        if paletteRecordingActionID != nil {
            finishPaletteShortcutRecording()
            return
        }
        let field = paletteSearchField
        let editor = field?.currentEditor() as? NSTextView
        if !paletteQuery.isEmpty || editor?.hasMarkedText() == true || !(editor?.string ?? field?.stringValue ?? "").isEmpty {
            setPaletteQuery("")
        } else if let parent = paletteSubpage?.parent {
            openNestedPaletteSubpage(parent)
        } else if paletteSubpage != nil {
            let context = paletteSubpageReturn
            paletteSubpage = nil; paletteSubpageReturn = nil
            if let context {
                setPaletteQuery(context.query); paletteSelection = context.selection; focusPaletteSearchField()
            } else { showPalette = false }
        } else if palettePaneTransfer != nil {
            let context = paletteTransferReturn
            palettePaneTransfer = nil; paletteTransferReturn = nil
            if let context {
                setPaletteQuery(context.query); paletteSelection = context.selection; focusPaletteSearchField()
            } else { showPalette = false }
        } else if paletteRenameWorkspace {
            let context = paletteWorkspaceRenameReturn
            paletteRenameWorkspace = false; paletteRenameSessionID = nil; paletteWorkspaceRenameReturn = nil
            if let context {
                setPaletteQuery(context.query); paletteSelection = context.selection; focusPaletteSearchField()
            } else { showPalette = false }
        } else if paletteRenameTabID != nil {
            let context = paletteRenameReturn
            paletteRenameTabID = nil; paletteRenameReturn = nil
            if let context {
                setPaletteQuery(context.query); paletteSelection = context.selection; focusPaletteSearchField()
            } else { showPalette = false }
        } else { showPalette = false }
    }

    func toggleSessionPopup() {
        guard !isClosed, !settingsBlocksInput, error == nil, window?.attachedSheet == nil,
              NSApp.modalWindow == nil else { return }
        showSessionPopup.toggle()
    }

    // MARK: - Activity & Notifications

    func toggleActivity() {
        guard !isClosed, !settingsBlocksInput, error == nil, window?.attachedSheet == nil,
              NSApp.modalWindow == nil else { return }
        if tabStyle.isSidebar { toggleSidebarActivityFilter() } else { showActivity.toggle() }
    }

    var activityShown: Bool { tabStyle.isSidebar ? sidebarShowsActivity : showActivity }
    static let activityPriorityGroups = WorkspaceSession.activityPriorityGroups

    func sidebarActivityState(_ tab: WorkspaceTab) -> (state: ProgramActivityState, since: Date)? {
        session.sidebarActivityState(tab, notifications: notifications)
    }

    func selectActivityTab(_ id: UUID, pane target: UUID? = nil) {
        guard showActivity, !isClosed, !settingsBlocksInput, error == nil,
              window?.attachedSheet == nil, NSApp.modalWindow == nil,
              let tab = tabs.first(where: { $0.id == id }), let pane = panes[target ?? tab.focused], !pane.isClosed, tab.paneIDs.contains(pane.id),
              tab.paneIDs.contains(where: { id in panes[id]?.activityProcessRecords.values.contains(where: { notifications.includesInActivity($0.state) }) == true }) else { return }
        showActivity = false
        focus(pane.id)
    }

    /// The pane whose state a tab row shows with server activity (the tab's rollup, D2); nil for
    /// the legacy focused pane.
    func tabStatusPane(_ tab: WorkspaceTab) -> TerminalPane? {
        session.tabStatusPane(tab, notifications: notifications)
    }
    /// A pane of the tab whose unseen dot the row shows (server activity); nil otherwise.
    func tabUnseenPane(_ tab: WorkspaceTab) -> TerminalPane? { session.tabUnseenPane(tab) }

    func isTabMuted(_ id: UUID) -> Bool { session.isTabMuted(id) }
    func setTabMuted(_ id: UUID, muted: Bool) {
        applyTabMuted(id, muted: muted)
        pushTabMuteToServer(id)
    }
    func toggleTabMuted(_ id: UUID) {
        setTabMuted(id, muted: !isTabMuted(id))
    }
    /// The tab's mute as fugue-server keeps it (`agent_meta.v1`): applied here, not sent back.
    func applyTabMuted(_ id: UUID, muted: Bool) {
        session.setTabMuted(id, muted: muted)
        if muted, let tab = tabs.first(where: { $0.id == id }) {
            for paneID in tab.paneIDs { cancelPendingStatusAlerts(for: paneID) }
        }
    }
    /// A server tab's mute lives in fugue-server (`window.set_muted`), so Deck and every other
    /// client see it; an older server keeps none and the mute stays this app's own.
    private func pushTabMuteToServer(_ id: UUID) {
        guard let client = serverClient, client.supportsAgentMeta,
              tabs.contains(where: { $0.id == id }) else { return }
        client.setWindowMuted(windowID: "window:" + id.uuidString, muted: isTabMuted(id))
    }
    func paneIsMuted(_ paneID: UUID) -> Bool { session.paneIsMuted(paneID) }

    var activityDockBadgeCount: Int {
        session.activityDockBadgeCount(notifications: notifications)
    }

    private func cancelPendingStatusAlerts(for paneID: UUID) {
        let keys = pendingStatusAlerts.keys.filter { $0.paneID == paneID }
        for key in keys {
            pendingStatusAlerts.removeValue(forKey: key)?.workItem.cancel()
        }
    }

    private func cancelAllPendingStatusAlerts() {
        for pending in pendingStatusAlerts.values {
            pending.workItem.cancel()
        }
        pendingStatusAlerts.removeAll()
    }

    private func deliverStatusAlert(pane: TerminalPane, status: ProgramStatus, state: ProgramActivityState) {
        guard !isClosed, !pane.isClosed, panes[pane.id] === pane, !paneIsMuted(pane.id) else { return }
        let policy = notifications[state]
        guard policy.enabled else { return }
        if notifications.showSystemNotifications && policy.notifications {
            let request = TerminalNotification(
                pane: pane.id,
                title: status.label ?? pane.title,
                body: status.message.isEmpty ? status.stateLabel : status.message
            )
            lastTerminalNotification = request
            notificationRequestCount += 1
            onSystemNotification?(request)
        }
        if notifications.playSounds && policy.sound {
            playActivitySound(notifications.selectedSound(state))
        }
    }

    private func receiveNotification(_ value: TerminalNotification) {
        guard !isClosed, let pane = panes[value.pane], !pane.isClosed, !paneIsMuted(pane.id), notifications.terminalNotifications else { return }
        let request = TerminalNotification(pane: value.pane, title: value.title.isEmpty ? pane.title : value.title, body: value.body)
        lastTerminalNotification = request
        notificationRequestCount += 1
        onSystemNotification?(request)
    }

    private func receiveStatuses(_ pane: TerminalPane, old: [String: ProgramStatus], new: [String: ProgramStatus]) {
        guard !isClosed, !pane.isClosed, panes[pane.id] === pane else { return }
        if old.mapValues(\.state) != new.mapValues(\.state) { sessionStore.noteActivityStatesChanged() }
        if window != nil, currentTab?.paneIDs.contains(pane.id) == true { pane.markStatusesSeen(reportingToServer: userSeesWindow) }
        if pane.usesServerActivity {
            // Alerts follow the server's activity (`receiveActivity`); the raw records only feed
            // "show each process" and Feishu.
            syncFeishuIfStatesChanged(pane, old: old, new: new)
            onNotificationStateChanged?()
            return
        }
        for (key, pending) in pendingStatusAlerts where key.paneID == pane.id {
            let liveState = new[key.recordID].flatMap { ProgramActivityState(status: $0.state) }
            if liveState != pending.state {
                pending.workItem.cancel()
                pendingStatusAlerts.removeValue(forKey: key)
            }
        }
        if !paneIsMuted(pane.id) {
            let delay = pane.restoredOnLaunch ? restoredStatusAlertSettleDelay : statusAlertSettleDelay
            for (id, status) in new where old[id]?.state != status.state {
                guard let state = ProgramActivityState(status: status.state) else { continue }
                let policy = notifications[state]
                guard policy.enabled else { continue }
                let key = PendingStatusAlertKey(paneID: pane.id, recordID: id)
                pendingStatusAlerts.removeValue(forKey: key)?.workItem.cancel()
                if delay <= 0 {
                    deliverStatusAlert(pane: pane, status: status, state: state)
                } else {
                    let work = DispatchWorkItem { [weak self, weak pane] in
                        guard let self else { return }
                        self.pendingStatusAlerts.removeValue(forKey: key)
                        guard let pane, !self.isClosed, !pane.isClosed, self.panes[pane.id] === pane,
                              let liveStatus = pane.statuses[id],
                              ProgramActivityState(status: liveStatus.state) == state else { return }
                        self.deliverStatusAlert(pane: pane, status: liveStatus, state: state)
                    }
                    pendingStatusAlerts[key] = PendingStatusAlert(state: state, workItem: work)
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
                }
            }
        } else {
            cancelPendingStatusAlerts(for: pane.id)
        }
        syncFeishuIfStatesChanged(pane, old: old, new: new)
        onNotificationStateChanged?()
    }

    private func syncFeishuIfStatesChanged(_ pane: TerminalPane, old: [String: ProgramStatus], new: [String: ProgramStatus]) {
        guard let feishuBridge else { return }
        let statusStateChanged = old.count != new.count || new.contains { old[$0.key]?.state != $0.value.state }
        guard statusStateChanged else { return }
        let paneID = pane.id
        Task { @MainActor in
            if feishuBridge.preferences.enabled {
                feishuBridge.syncPane(paneID, force: false)
            }
        }
    }

    /// A block's server activity changed (`activity.v1`). Alerts fire on its transitions: the
    /// block enters working, blocked, done or error, or a new turn reaches one of them, with the
    /// user's per-state preferences, mute and the same settle as the legacy path. The first
    /// activity a pane hears (attaching, restoring) is its state, not a transition.
    private func receiveActivity(_ pane: TerminalPane, old: ServerBlockActivityDTO?, new: ServerBlockActivityDTO) {
        guard !isClosed, !pane.isClosed, panes[pane.id] === pane else { return }
        if old?.phase != new.phase || old?.seen != new.seen || old?.turn != new.turn {
            sessionStore.noteActivityStatesChanged()
        }
        if window != nil, currentTab?.paneIDs.contains(pane.id) == true { pane.markStatusesSeen(reportingToServer: userSeesWindow) }
        let key = PendingStatusAlertKey(paneID: pane.id, recordID: Self.activityAlertRecordID)
        let state = ProgramActivityState(status: new.state)
        if let pending = pendingStatusAlerts[key], pending.state != state || pending.turn != new.turn {
            pending.workItem.cancel()
            pendingStatusAlerts.removeValue(forKey: key)
        }
        defer { onNotificationStateChanged?() }
        guard let old, old.phase != new.phase || old.turn != new.turn, let state else { return }
        guard !paneIsMuted(pane.id) else {
            cancelPendingStatusAlerts(for: pane.id)
            return
        }
        guard notifications[state].enabled, pendingStatusAlerts[key] == nil else { return }
        let delay = pane.restoredOnLaunch ? restoredStatusAlertSettleDelay : statusAlertSettleDelay
        let turn = new.turn
        let deliver: () -> Void = { [weak self, weak pane] in
            guard let self, let pane, !self.isClosed, !pane.isClosed, self.panes[pane.id] === pane,
                  let live = pane.serverActivity, live.turn == turn, ProgramActivityState(status: live.state) == state,
                  let status = pane.activityStatus ?? TerminalPane.activityStatus(live, records: pane.statuses) else { return }
            self.deliverStatusAlert(pane: pane, status: status, state: state)
        }
        if delay <= 0 {
            deliver()
            return
        }
        let work = DispatchWorkItem { [weak self] in
            self?.pendingStatusAlerts.removeValue(forKey: key)
            deliver()
        }
        pendingStatusAlerts[key] = PendingStatusAlert(state: state, workItem: work, turn: turn)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func playActivitySound(_ choice: ProgramActivitySound) {
        guard !isClosed else { return }
        lastActivitySound = choice
        activitySoundRequestCount += 1
        onProgramSound?(choice)
    }

    func selectNotificationPane(_ id: UUID) {
        guard !isClosed, !settingsBlocksInput, error == nil, window?.attachedSheet == nil, NSApp.modalWindow == nil else { return }
        if panes[id] == nil {
            if let owner = crossWindowLiveModels().first(where: { $0.panes[id]?.isClosed == false }) {
                owner.selectNotificationPane(id)
            }
            return
        }
        guard let pane = panes[id], !pane.isClosed, let tab = tabs.first(where: { $0.paneIDs.contains(id) }) else { return }
        if window == nil { selectSession(controlID) }
        selectTab(tab.id)
        focus(id)
        window?.makeKeyAndOrderFront(nil)
    }

    private func applyTitlePreference() {
        session.applySessionPreferences(terminalSession)
    }

    func iconPaneIDs(for tab: WorkspaceTab) -> [UUID] { tab.iconPaneIDs(limit: tabIcons.maximumIcons) }
    func chromeProgramBackground(for pane: TerminalPane) -> UInt32? {
        localPreferences.matchProgramBackgrounds ? pane.programBackground : nil
    }

    // MARK: - Sidebar Filtering, Inline Session Rename & Chrome Geometry

    var maximumSidebarWidth: CGFloat {
        var required = minimumPaneSize.width + paneGeometry.leadingInset + paneGeometry.trailingInset
        for tab in tabs {
            required = max(required, tab.layout.minimumSize(leaf: minimumPaneSize, gutter: paneGeometry.gutter).width + paneGeometry.leadingInset + paneGeometry.trailingInset)
            for group in tab.floating { required = max(required, floatingContentMinimum(group.layout).width - paneGeometry.sidebarWidth) }
        }
        return min(TabSidebarGeometry.widthRange.upperBound, max(TabSidebarGeometry.widthRange.lowerBound, viewportSize().width - required))
    }

    @discardableResult
    func resizeSidebar(to width: CGFloat, persist: Bool = true) -> Bool {
        guard !isClosed, tabStyle.isSidebar, sidebarVisible, width.isFinite else { return false }
        let value = min(TabSidebarGeometry.normalizedWidth(width), maximumSidebarWidth.rounded(.down))
        if sidebarWidth != value {
            sidebarWidth = value
            paneGeometryRevision &+= 1
            paneDragging.end()
            updateWindowMinimum()
        }
        if persist { persistSidebarWidth() }
        return true
    }

    func setSidebarFilterHoverPreview(_ hovering: Bool) {
        if hovering {
            guard !isClosed, tabStyle.isSidebar, sidebarVisible, !settingsBlocksInput,
                  NSEvent.pressedMouseButtons == 0, !sidebarFilterHoverPreview else { return }
            sidebarFilterHoverPreview = true
        } else if sidebarFilterHoverPreview {
            if isSidebarFilterFocused { sidebarFilterExpanded = true }
            sidebarFilterHoverPreview = false
        }
    }

    func showSidebarActivity(grouping: SidebarActivityGrouping) {
        guard !isClosed, tabStyle.isSidebar else { return }
        if !sidebarVisible { setSidebarVisible(true) }
        sidebarActivityGrouping = grouping
        sidebarShowsActivity = true
    }

    func sidebarActivityRank(_ tab: WorkspaceTab) -> Int {
        session.sidebarActivityRank(tab)
    }

    func dismissTransientOverlays(at point: NSPoint) {
        guard !isClosed else { return }
        if showPalette, let frame = transientOverlayFrames["palette"], !frame.contains(point) {
            if paletteRenameWorkspace {
                if let field = paletteSearchField, let editor = field.currentEditor() as? NSTextView,
                   window?.firstResponder === editor, editor.hasMarkedText() {
                    editor.unmarkText()
                    paletteQuery = editor.string
                }
                if !workspaceRenameDraft.isEmpty && canSubmitWorkspaceRename { submitWorkspaceRename() }
                else { showPalette = false }
            } else {
                showPalette = false
            }
        }
        if showSessionPopup, tabStyle.isSidebar, let frame = transientOverlayFrames["sessionPage"], !frame.contains(point) { showSessionPopup = false }
        if isInlineRenamingSession, !sessionStore.inlineRenameFocusPending {
            let windowPoint = window?.contentView?.convert(point, to: nil) ?? point
            if !isPointInsideSidebarSessionRenameField(windowPoint: windowPoint) {
                commitInlineSessionRename(restoringTerminalFocus: true)
            }
        }
        if isSidebarFilterFocused, !["filterCapsule", "filterButton"].contains(where: { sidebarChromeFrames[$0]?.contains(point) == true }) {
            resignSidebarFilterFocusIfNeeded(restoringTerminalFocus: true)
        }
    }

    var isInlineRenamingSession: Bool { sessionStore.editingSessionID != nil }
    var isSidebarSessionRenameFocused: Bool {
        guard let field = sidebarSessionRenameField, let window, field.window === window else { return false }
        let editor = field.currentEditor()
        return window.firstResponder === field || (editor != nil && window.firstResponder === editor)
    }

    func consumeInlineSessionRenameFocusRequest(for sessionID: UUID) -> Bool {
        guard sessionStore.inlineRenameFocusPending, sessionStore.editingSessionID == sessionID,
              !isClosed, tabStyle.isSidebar, sidebarVisible else { return false }
        sessionStore.inlineRenameFocusPending = false
        return true
    }

    func isPointInsideSidebarSessionRenameField(windowPoint: NSPoint) -> Bool {
        guard let field = sidebarSessionRenameField, let window, field.window === window,
              !field.isHiddenOrHasHiddenAncestor else { return false }
        let local = field.convert(windowPoint, from: nil)
        return field.bounds.insetBy(dx: -4, dy: -3).contains(local)
    }

    func focusSidebarSessionRenameField(selectAll: Bool = false) {
        if let field = sidebarSessionRenameField as? QueryTextField,
           field.window === window, !field.isHiddenOrHasHiddenAncestor {
            if field.focusAndActivateInputContext(selectAll: selectAll) {
                sessionStore.inlineRenameFocusPending = false
            }
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isClosed, self.isInlineRenamingSession,
                  let field = self.sidebarSessionRenameField as? QueryTextField,
                  let window = self.window, field.window === window, !field.isHiddenOrHasHiddenAncestor else { return }
            let shouldSelectAll = selectAll && self.sessionStore.inlineRenameFocusPending
            _ = field.focusAndActivateInputContext(selectAll: shouldSelectAll)
            self.sessionStore.inlineRenameFocusPending = false
        }
    }

    func commitInlineSessionRename(restoringTerminalFocus: Bool = true) {
        guard let targetID = sessionStore.editingSessionID else { return }
        let rawDraft: String
        if let field = sidebarSessionRenameField, let editor = field.currentEditor() as? NSTextView,
           window?.firstResponder === editor || editor.hasMarkedText() {
            if editor.hasMarkedText() { editor.unmarkText() }
            rawDraft = editor.string
        } else {
            rawDraft = sessionStore.editingSessionDraft
        }
        let wasFocused = isSidebarSessionRenameFocused
        sessionStore.clearInlineRename()
        let target = sessionStore.session(for: targetID) ?? (controlID == targetID ? self : nil)
        if let target, !target.isClosed {
            _ = try? target.setWorkspaceName(rawDraft.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        if wasFocused { window?.makeFirstResponder(nil) }
        sidebarSessionRenameField = nil
        if restoringTerminalFocus {
            restoreTerminalFocus()
            DispatchQueue.main.async { [weak self] in self?.restoreTerminalFocusIfUnfocused() }
        }
    }

    func cancelInlineSessionRename(restoringTerminalFocus: Bool = true) {
        guard sessionStore.editingSessionID != nil else { return }
        if let editor = sidebarSessionRenameField?.currentEditor() as? NSTextView, editor.hasMarkedText() {
            editor.inputContext?.discardMarkedText()
            editor.setMarkedText("", selectedRange: NSRange(location: 0, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        }
        let wasFocused = isSidebarSessionRenameFocused
        sessionStore.clearInlineRename()
        if wasFocused { window?.makeFirstResponder(nil) }
        sidebarSessionRenameField = nil
        if restoringTerminalFocus {
            restoreTerminalFocus()
            DispatchQueue.main.async { [weak self] in self?.restoreTerminalFocusIfUnfocused() }
        }
    }

    var isSidebarFiltering: Bool { !sidebarFilterQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    var effectiveSidebarGroupCollapsed: Bool { sidebarGroupCollapsed && !isSidebarFiltering && !sidebarShowsActivity }
    var isSidebarFilterFocused: Bool {
        guard let field = sidebarFilterField, let window, field.window === window else { return false }
        let editor = field.currentEditor()
        return window.firstResponder === field || (editor != nil && window.firstResponder === editor)
    }

    func consumeSidebarFilterFocusRequest() -> Bool {
        guard sidebarFilterFocusPending else { return false }
        sidebarFilterFocusPending = false
        return !isClosed && tabStyle.isSidebar && sidebarVisible && (sidebarFilterExpanded || isSidebarFiltering)
    }

    func sidebarTabHasActivity(_ tab: WorkspaceTab) -> Bool {
        session.sidebarTabHasActivity(tab, notifications: notifications)
    }

    func toggleSidebarActivityFilter() {
        guard !isClosed, tabStyle.isSidebar else { return }
        if !sidebarVisible { setSidebarVisible(true) }
        sidebarShowsActivity.toggle()
    }

    func sidebarTabMatchesFilter(_ tab: WorkspaceTab) -> Bool {
        sidebarTabMatchesFilter(tab, query: sidebarFilterQuery, activityOnly: sidebarShowsActivity)
    }

    var sidebarDisplayedTabs: [WorkspaceTab] {
        (isSidebarFiltering || sidebarShowsActivity) ? tabs.filter(sidebarTabMatchesFilter) : tabs
    }

    var sidebarMatchingSessionTabs: [(session: WorkspaceModel, tab: WorkspaceTab)] {
        let candidates = sessionStore.sessions.isEmpty ? [self] : sessionStore.sessions
        var results: [(session: WorkspaceModel, tab: WorkspaceTab)] = []
        for session in candidates where !session.isClosed {
            let matching = (isSidebarFiltering || sidebarShowsActivity)
                ? session.tabs.filter { session.sidebarTabMatchesFilter($0, query: sidebarFilterQuery, activityOnly: sidebarShowsActivity) }
                : session.tabs
            for tab in matching { results.append((session, tab)) }
        }
        if sidebarShowsActivity, sidebarActivityGrouping == .priority {
            return results.enumerated().sorted { lhs, rhs in
                let a = lhs.element.session.sidebarActivityRank(lhs.element.tab)
                let b = rhs.element.session.sidebarActivityRank(rhs.element.tab)
                return a != b ? a < b : lhs.offset < rhs.offset
            }.map(\.element)
        }
        return results
    }

    func sidebarTabMatchesFilter(_ tab: WorkspaceTab, query: String, activityOnly: Bool) -> Bool {
        session.sidebarTabMatchesFilter(tab, query: query, activityOnly: activityOnly, notifications: notifications, hostName: remoteHostName)
    }

    func setSidebarFilterQuery(_ query: String) {
        sidebarFilterField?.setTextClearingIME(query)
        sidebarFilterQuery = query
    }

    func focusSidebarFilter() {
        guard !isClosed, tabStyle.isSidebar, !settingsBlocksInput, error == nil,
              window?.attachedSheet == nil, NSApp.modalWindow == nil else { return }
        if isInlineRenamingSession { commitInlineSessionRename(restoringTerminalFocus: false) }
        if !sidebarVisible { sidebarVisible = true }
        if showPalette { showPalette = false }
        if showActivity { showActivity = false }
        dismissPathBrowser(restoringFocus: false)
        sidebarFilterExpanded = true
        sidebarFilterFocusPending = true
        if let field = sidebarFilterField, let window, field.window === window, !field.isHiddenOrHasHiddenAncestor {
            if window.makeFirstResponder(field) { sidebarFilterFocusPending = false }
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isClosed, self.tabStyle.isSidebar, self.sidebarVisible,
                  self.sidebarFilterExpanded || self.isSidebarFiltering,
                  let field = self.sidebarFilterField, let window = self.window,
                  field.window === window, !field.isHiddenOrHasHiddenAncestor else { return }
            if !self.isSidebarFilterFocused { _ = window.makeFirstResponder(field) }
            self.sidebarFilterFocusPending = false
        }
    }

    func toggleSidebarFilter() {
        guard !isClosed, tabStyle.isSidebar else { return }
        if sidebarFilterExpanded && !isSidebarFiltering && isSidebarFilterFocused {
            sidebarFilterFocusPending = false
            sidebarFilterExpanded = false
            window?.makeFirstResponder(nil)
            restoreTerminalFocus()
        } else {
            focusSidebarFilter()
        }
    }

    func clearSidebarFilter(collapseIfUnfocused: Bool = true) {
        guard !isClosed else { return }
        let wasFocused = isSidebarFilterFocused
        setSidebarFilterQuery("")
        if wasFocused {
            if let field = sidebarFilterField, let window, field.window === window { window.makeFirstResponder(field) }
        } else if collapseIfUnfocused {
            sidebarFilterFocusPending = false
            sidebarFilterExpanded = false
            restoreTerminalFocus()
        }
    }

    func cancelSidebarFilter() {
        guard !isClosed else { return }
        let editor = sidebarFilterField?.currentEditor() as? NSTextView
        let editorString = editor?.string ?? sidebarFilterField?.stringValue ?? ""
        if !sidebarFilterQuery.isEmpty || editor?.hasMarkedText() == true || !editorString.isEmpty {
            setSidebarFilterQuery("")
        } else {
            sidebarFilterFocusPending = false
            sidebarFilterExpanded = false
            window?.makeFirstResponder(nil)
            restoreTerminalFocus()
        }
    }

    func submitSidebarFilter() {
        guard !isClosed else { return }
        let matches = sidebarMatchingSessionTabs
        if let first = matches.first, !matches.contains(where: { $0.session.controlID == controlID && $0.tab.id == selectedTab }) {
            if first.session.controlID == controlID {
                selectTab(first.tab.id)
            } else {
                first.session.selectedTab = first.tab.id
                first.session.zoomed = nil
                selectSession(first.session.controlID)
                return
            }
        }
        sidebarFilterFocusPending = false
        if !isSidebarFiltering { sidebarFilterExpanded = false }
        window?.makeFirstResponder(nil)
        restoreTerminalFocus()
    }

    func moveSidebarFilterSelection(_ direction: Int) {
        guard !isClosed, direction == -1 || direction == 1 else { return }
        let matches = sidebarMatchingSessionTabs
        guard !matches.isEmpty else { return }
        let target: (session: WorkspaceModel, tab: WorkspaceTab)
        if let current = matches.firstIndex(where: { $0.session.controlID == controlID && $0.tab.id == selectedTab }) {
            target = matches[(current + direction + matches.count) % matches.count]
        } else {
            target = direction > 0 ? matches[0] : matches[matches.count - 1]
        }
        if target.session.controlID == controlID {
            selectedTab = target.tab.id
            zoomed = nil
        } else {
            let keepFocus = isSidebarFilterFocused
            target.session.selectedTab = target.tab.id
            target.session.zoomed = nil
            selectSession(target.session.controlID)
            if keepFocus { target.session.focusSidebarFilter() }
        }
    }

    func sidebarFilterDidEndEditing() {
        sidebarFilterFocusPending = false
        if !isSidebarFiltering { sidebarFilterExpanded = false }
        if windowActive {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.windowActive else { return }
                self.restoreTerminalFocusIfUnfocused()
            }
        }
    }

    private func resignSidebarFilterFocusIfNeeded(restoringTerminalFocus: Bool) {
        sidebarFilterFocusPending = false
        let wasFocused = isSidebarFilterFocused
        if wasFocused {
            window?.makeFirstResponder(nil)
            if restoringTerminalFocus { restoreTerminalFocus() }
        }
        if !isSidebarFiltering { sidebarFilterExpanded = false }
    }

    private func refreshChromeGeometry() {
        paneGeometryRevision &+= 1
        paneDragging.end()
        showActivity = false
        if !tabStyle.isSidebar || !sidebarVisible {
            sidebarChromeFrames.removeAll()
            if isInlineRenamingSession { commitInlineSessionRename(restoringTerminalFocus: true) }
            resignSidebarFilterFocusIfNeeded(restoringTerminalFocus: true)
        }
        dismissPathBrowser(restoringFocus: false)
        updateWindowMinimum()
    }

    func setSidebarVisible(_ visible: Bool) {
        guard !isClosed, tabStyle.isSidebar, sidebarVisible != visible else { return }
        if !preservesWindowWidthOnSidebarToggle, let window, !window.styleMask.contains(.fullScreen) {
            var frame = window.frame
            let delta = visible ? sidebarWidth : -sidebarWidth
            let minWidth = max(window.minSize.width, 400)
            let nextWidth = max(minWidth, frame.width + delta)
            let appliedDelta = nextWidth - frame.width
            if tabStyle == .left { frame.origin.x -= appliedDelta }
            frame.size.width = nextWidth
            if let screenFrame = window.screen?.visibleFrame {
                if frame.width > screenFrame.width { frame.size.width = screenFrame.width }
                frame.origin.x = min(max(screenFrame.minX, frame.origin.x), screenFrame.maxX - frame.width)
            }
            sidebarVisible = visible
            window.setFrame(frame, display: true)
            return
        }
        sidebarVisible = visible
    }

    func toggleSidebar() {
        guard !isClosed, tabStyle.isSidebar else { return }
        setSidebarVisible(!sidebarVisible)
    }

    func chromeControlsAdmitted(style: WorkspaceTabStyle, revision: UInt64, allowActivityPopover: Bool = false) -> Bool {
        !isClosed && tabStyle == style && paneGeometryRevision == revision && !settingsBlocksInput && !showPalette &&
        (!showActivity || (allowActivityPopover && !style.isSidebar)) &&
        pathBrowser == nil && error == nil && window?.attachedSheet == nil && NSApp.modalWindow == nil
    }

    func tabControlsAdmitted(style: WorkspaceTabStyle, revision: UInt64, allowActivityPopover: Bool = false) -> Bool {
        let anySessionExpanded = isSidebarFiltering || sidebarShowsActivity ||
            (sessionStore.sessions.isEmpty
                ? !effectiveSidebarGroupCollapsed
                : sessionStore.sessions.contains { !$0.isClosed && !sessionStore.isCollapsed($0.controlID) })
        return chromeControlsAdmitted(style: style, revision: revision, allowActivityPopover: allowActivityPopover) &&
            (!style.isSidebar || (sidebarVisible && anySessionExpanded))
    }

    // MARK: - Window Appearance, Activity & Geometry

    var dark: Bool {
        get { colorScheme.resolvedDark(systemDark: systemDark) }
        set { colorScheme = newValue ? .dark : .light }
    }

    func updateSystemAppearance(dark: Bool) {
        if systemDark != dark { systemDark = dark }
    }

    func refreshSystemAppearance() {
        updateSystemAppearance(dark: NSApplication.shared.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua)
    }

    func updateWindowActivity(active: Bool) {
        let becameActive = active && !windowActive
        if active { settingsBlocksInput = false }
        if windowActive != active { windowActive = active }
        if active {
            markStatusesSeen(in: selectedTab)
            if becameActive || focusedPane?.view?.terminalFocused != true || window?.firstResponder === window {
                restoreTerminalFocusIfUnfocused()
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isClosed, TerminalView.appIsActive(), self.window?.isKeyWindow == true else { return }
                self.restoreTerminalFocusIfUnfocused()
            }
        }
    }

    func canAcceptFocusFollowsMouse(for paneID: UUID) -> Bool {
        guard !isClosed, paneBehavior.focusFollowsMouse, !settingsBlocksInput, !showSettings,
              !showPalette, !showActivity, pathBrowser == nil, error == nil,
              paneDragging.payload == nil, tabDragging.state == nil,
              let tab = currentTab, tab.focused != paneID,
              let pane = panes[paneID], presentsPane(pane) else { return false }
        if window?.firstResponder is NSTextView { return false }
        return true
    }

    var paneGeometry: PaneStyleGeometry {
        PaneStyleGeometry(style: paneStyle, showsPaneHeaders: showsPaneHeaders, tabStyle: tabStyle, sidebarVisible: sidebarVisible, preferredSidebarWidth: sidebarWidth)
    }
    var minimumPaneSize: NSSize {
        PaneGeometry.minimum(fontSize: fontSize, backingScale: backingScale, typography: typography, showsPaneHeaders: showsPaneHeaders)
    }
    var floatingPaneGeometry: PaneStyleGeometry {
        PaneStyleGeometry(style: paneStyle, showsPaneHeaders: showsPaneHeaders, floating: true)
    }
    var minimumFloatingPaneSize: NSSize {
        PaneGeometry.minimum(fontSize: fontSize, backingScale: backingScale, typography: typography)
    }
    func floatingMinimum(_ layout: PaneLayout) -> NSSize {
        layout.minimumSize(leaf: minimumFloatingPaneSize, gutter: floatingPaneGeometry.gutter)
    }
    private func floatingContentMinimum(_ layout: PaneLayout) -> NSSize {
        let minimum = floatingMinimum(layout)
        let inset = max(0, 4 - paneGeometry.outerInset)
        return NSSize(
            width: minimum.width + paneGeometry.leadingInset + paneGeometry.trailingInset + paneGeometry.sidebarWidth + inset * 2,
            height: minimum.height + (tabStyle.isSidebar ? 0 : paneGeometry.toolbarHeight) + paneGeometry.topInset + paneGeometry.outerInset + inset * 2
        )
    }
    func headerHeight(for pane: UUID) -> CGFloat {
        floatingGroup(for: pane) != nil ? floatingPaneGeometry.headerHeight : paneGeometry.headerHeight
    }
    var toolbarHeight: CGFloat { tabStyle.isSidebar ? 0 : paneGeometry.toolbarHeight }

    func headerChromeInsets(for frame: NSRect, floating: Bool) -> PaneHeaderChromeInsets {
        guard tabStyle.isSidebar else { return PaneHeaderChromeInsets() }
        let geometry = floating ? floatingPaneGeometry : paneGeometry
        guard ChromeTitlebarMetrics.isInTitlebarBand(headerTopY: frame.minY, style: paneStyle, contentOffset: geometry.headerContentOffset) else {
            return PaneHeaderChromeInsets()
        }
        let leading = ChromeTitlebarMetrics.leadingInset(
            headerMinX: frame.minX,
            style: paneStyle,
            dragLeading: geometry.headerDragLeading,
            includeLeftToggle: !sidebarVisible && tabStyle == .left
        )
        let trailing: CGFloat = tabStyle == .right && !sidebarVisible
            ? ChromeTitlebarMetrics.staticTrailingInset(headerMaxX: frame.maxX, containerWidth: viewportSize().width)
            : 0
        return PaneHeaderChromeInsets(leading: leading, trailing: trailing)
    }

    var backingScale: CGFloat { window?.backingScaleFactor ?? 2 }

    var minimumContentSize: NSSize {
        var minimum = NSSize(width: 760, height: 440)
        for tab in tabs {
            let size = PaneGeometry.contentSize(for: tab.layout, fontSize: fontSize, backingScale: backingScale, typography: typography, paneStyle: paneStyle, showsPaneHeaders: showsPaneHeaders, tabStyle: tabStyle, sidebarVisible: sidebarVisible, sidebarWidth: sidebarWidth)
            minimum.width = max(minimum.width, size.width)
            minimum.height = max(minimum.height, size.height)
            for group in tab.floating {
                let size = floatingContentMinimum(group.layout)
                minimum.width = max(minimum.width, size.width)
                minimum.height = max(minimum.height, size.height)
            }
        }
        return minimum
    }

    func refreshBackingGeometry() {
        objectWillChange.send()
        updateWindowMinimum()
    }

    private func updateWindowMinimum() {
        guard let window else { return }
        let minimum = minimumContentSize
        if window.contentMinSize != minimum { window.contentMinSize = minimum }
        let size = window.contentView?.bounds.size ?? window.contentRect(forFrameRect: window.frame).size
        if size.width < minimum.width || size.height < minimum.height {
            window.setContentSize(NSSize(width: max(size.width, minimum.width), height: max(size.height, minimum.height)))
        }
    }

    func viewportSize(_ size: NSSize? = nil) -> NSSize {
        if let size, size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 { return size }
        return window?.contentView?.bounds.size ?? window.map { $0.contentRect(forFrameRect: $0.frame).size } ?? NSSize(width: 1280, height: 800)
    }

    func layoutBounds(_ size: NSSize? = nil) -> NSRect {
        var bounds = PaneGeometry.layoutBounds(contentSize: viewportSize(size), paneStyle: paneStyle, tabStyle: tabStyle, sidebarVisible: sidebarVisible, sidebarWidth: sidebarWidth)
        if !tabStyle.isSidebar { bounds.origin.y = toolbarHeight + paneGeometry.topInset }
        return bounds
    }

    func paneFrames(size: NSSize? = nil) -> [PaneFrame] {
        guard !isClosed, let tab = currentTab else { return [] }
        let minimum = minimumPaneSize
        return tab.layout.frames(in: layoutBounds(size), leafMinimum: minimum, gutter: paneGeometry.gutter) +
            tab.floating.filter { !$0.minimized }.flatMap { group in
                group.layout.frames(in: floatingFrame(group, size: size), leafMinimum: minimumFloatingPaneSize, gutter: floatingPaneGeometry.gutter)
            }
    }

    // MARK: - Session Domain Delegation (Panes, Splits, Floating, Tabs & Transfers)

    var currentTab: WorkspaceTab? { session.currentTab }
    var focusedPane: TerminalPane? { session.focusedPane }
    var hasFloatingLayers: Bool { session.hasFloatingLayers }
    var minimizedFloatingGroups: [FloatingPaneGroup] { session.minimizedFloatingGroups }
    func floatingGroup(for pane: UUID) -> FloatingPaneGroup? { session.floatingGroup(for: pane) }
    func presentsPane(_ pane: TerminalPane) -> Bool { session.presentsPane(pane) }
    func canToggleFloating(_ pane: UUID? = nil) -> Bool { session.canToggleFloating(pane) }
    func floatingFrame(_ group: FloatingPaneGroup, size: NSSize? = nil) -> NSRect {
        FloatingGeometry.projected(group.unitFrame, in: floatingBounds(size), minimum: floatingMinimum(group.layout), scale: backingScale)
    }
    func floatingBounds(_ size: NSSize? = nil) -> NSRect {
        FloatingGeometry.bounds(in: layoutBounds(size), outerInset: paneGeometry.outerInset)
    }

    func canPresentTab(_ id: UUID) -> Bool {
        !isClosed && !settingsBlocksInput && error == nil &&
            tabs.contains(where: { $0.id == id }) && onPresentTab != nil &&
            (tabs.count > 1 || sessionStore.sessions.contains { $0 !== self && !$0.isClosed })
    }
    var canPresentTab: Bool { currentTab.map { canPresentTab($0.id) } ?? false }

    /// A tab pulled out of the window opens a mirror window: one showing the same sessions, live
    /// in both (`AppDelegate.openMirrorWindow`). Every session the window lists must run in a
    /// `fugue-server`, which is what keeps the two windows the same; a window's only tab can be
    /// pulled out too, since nothing leaves it.
    func canMirrorTab(_ id: UUID) -> Bool {
        guard !isClosed, !settingsBlocksInput, error == nil, onMirrorTab != nil,
              tabs.contains(where: { $0.id == id }), serverClient?.isConnected == true else { return false }
        return sessionStore.sessions.allSatisfy { $0.isClosed || $0.serverClient?.isConnected == true }
    }

    /// Whether a tab dragged off the strip lifts into a window: a mirror when it can, else moved.
    func canTearOffTab(_ id: UUID) -> Bool { canMirrorTab(id) || canPresentTab(id) }

    /// The tab released away from the strip (`TabReorderController`): a mirror window showing it,
    /// or, for sessions no server keeps, a window of its own as Move Tab to ▸ New Window does.
    /// The tab menu, the palette and the CLI keep moving the tab (`presentTab`).
    @discardableResult
    func tearOffTab(_ id: UUID, placement: TabPresentationPlacement? = nil) -> WorkspaceWindow? {
        if canMirrorTab(id), let mirror = onMirrorTab?(id, placement) { return mirror }
        return presentTab(id, placement: placement)
    }

    /// True when another window shows this session too and its model is the one the app speaks
    /// for (`WorkspaceSessionRegistry.allLiveModels` lists one model per session): notifications,
    /// sounds and events then come from that one, not twice.
    var isMirrorReplica: Bool {
        guard sessionStore.mirrorGroup != nil, let registry = sessionRegistry else { return false }
        return registry.allLiveModels.first { $0.controlID == controlID }.map { $0 !== self } ?? false
    }

    @discardableResult
    func presentTab(_ id: UUID? = nil, placement: TabPresentationPlacement? = nil) -> WorkspaceWindow? {
        guard let targetID = id ?? currentTab?.id, canPresentTab(targetID) else { return nil }
        return onPresentTab?(targetID, placement)
    }

    var tabMoveDestinations: (here: [WorkspaceModel], elsewhere: [WorkspaceModel]) {
        guard !isClosed else { return ([], []) }
        let here = sessionStore.sessions.filter { $0 !== self && !$0.isClosed && canMoveTabs(to: $0) }
        let elsewhere = crossWindowLiveModels().filter { other in
            other !== self && !other.isClosed && other.sessionStore !== sessionStore && canMoveTabs(to: other)
        }
        return (here, elsewhere)
    }

    /// Whether this session's tabs can move to `destination`. A tab whose terminals run in
    /// `fugue-server` moves on that server (which carries its running blocks across), so only to
    /// another session of the same server, or to a session just made for it, which then joins the
    /// server. A tab of this app's own stays among this app's own sessions.
    func canMoveTabs(to destination: WorkspaceModel) -> Bool {
        guard destination !== self, !destination.isClosed else { return false }
        switch (serverClient != nil, destination.serverClient != nil) {
        case (false, false): return true
        case (true, true): return remoteHostID == destination.remoteHostID
        case (true, false): return destination.tabs.isEmpty && destination.panes.isEmpty
        case (false, true): return false
        }
    }

    /// The tab menu's Move Tab to ▸ New Session. `select` shows the new session in this window,
    /// as the menu does; a client such as Fugue Agents moves the tab without changing what the
    /// window shows.
    @discardableResult
    func moveTabToNewSession(_ id: UUID, in host: WorkspaceModel? = nil, select: Bool = true) -> WorkspaceModel? {
        let host = host ?? self
        guard !isClosed, !host.isClosed, !settingsBlocksInput, error == nil,
              host.sessionStore !== sessionStore || tabs.count > 1,
              let tab = tabs.first(where: { $0.id == id }) else { return nil }
        let folder = panes[tab.focused]?.currentDirectory() ?? initialDirectory
        let created = host.createSession(cwd: folder, startShell: false, select: false)
        guard moveTab(id, to: created) else { created.closeAll(); return nil }
        if select { created.selectSession(created.controlID) }
        return created
    }

    @discardableResult
    func moveTab(_ id: UUID, to destination: WorkspaceModel, at index: Int? = nil) -> Bool {
        guard destination !== self, !isClosed, !destination.isClosed, canMoveTabs(to: destination),
              tabs.contains(where: { $0.id == id }) else { return false }
        // `fugue-server` owns a server session's windows: the window moves there first. Moved only
        // here, the next rebuild of the old session from the server brought the tab back into it,
        // so the tab was listed in both sessions.
        var joined: (client: FugueServerClient, session: ServerSessionSnapshotDTO)?
        if let client = serverClient {
            let joins = destination.serverClient == nil
            do {
                let moved = try client.moveWindow(
                    windowID: "window:" + id.uuidString, toSessionID: destination.serverSessionID,
                    create: joins, label: joins ? destination.workspaceName : nil, index: index)
                if joins { joined = (client, moved) }
            } catch {
                NSLog("[Fugue] the server could not move window %@: %@", id.uuidString, error.localizedDescription)
                return false
            }
        }
        dismissPathBrowser(restoringFocus: false)
        showPalette = false
        guard let transfer = session.detachTabForMove(id) else { return false }
        for pane in transfer.panes {
            localTabClearMonitor.detach(paneID: pane.id)
        }
        if let pane = destination.session.acceptMovedTab(transfer, at: index, bindPane: destination.bindPane) {
            destination.requestFocus(pane)
        }
        // A session made for the tab is the server's now: it follows the server from here on.
        if let joined { destination.attachToServerSession(joined.session, client: joined.client) }
        if transfer.leftSessionEmpty {
            closeSession(controlID)
        } else if transfer.wasSelected {
            selectTab(tabs[min(transfer.sourceIndex, tabs.count - 1)].id)
        }
        return true
    }

    func canSplit(_ axis: SplitAxis, pane: UUID? = nil, size viewport: NSSize? = nil) -> Bool {
        guard !isClosed, let tab = currentTab, let anchor = pane ?? focusedPane?.id,
              tab.paneIDs.contains(anchor), panes[anchor] != nil else { return false }
        guard window != nil else { return true }
        if let group = tab.floating.first(where: { $0.layout.panes.contains(anchor) }) {
            let candidate = group.layout.replacing(anchor, with: .split(UUID(), axis, 0.5, .terminal(anchor), .terminal(UUID())))
            let minimum = floatingMinimum(candidate)
            let bounds = floatingBounds(viewport)
            return minimum.width <= bounds.width && minimum.height <= bounds.height
        }
        let candidate = tab.layout.replacing(anchor, with: .split(UUID(), axis, 0.5, .terminal(anchor), .terminal(UUID())))
        let minimum = PaneGeometry.contentSize(for: candidate, fontSize: fontSize, backingScale: backingScale, typography: typography, paneStyle: paneStyle, showsPaneHeaders: showsPaneHeaders, tabStyle: tabStyle, sidebarVisible: sidebarVisible, sidebarWidth: sidebarWidth)
        let size = viewportSize(viewport)
        return minimum.width <= size.width && minimum.height <= size.height
    }

    func bestFitSplitDirection(pane: UUID? = nil, size: NSSize? = nil) -> PaneDirection? {
        guard let anchor = pane ?? focusedPane?.id,
              let frame = paneFrames(size: size).first(where: { $0.id == anchor }) else { return nil }
        let preferred: PaneDirection = frame.rect.width >= frame.rect.height ? .right : .down
        let fallback: PaneDirection = preferred == .right ? .down : .right
        return [preferred, fallback].first { canSplit($0.axis, pane: anchor, size: size) }
    }

    func splitBestFit() {
        guard let direction = bestFitSplitDirection() else { return }
        split(direction)
    }

    func createPane(cwd: String, command: TerminalLaunchCommand? = nil) -> TerminalPane? {
        guard !isClosed else { return nil }
        // A terminal in this process is a local PTY: Release builds have none (see
        // `FugueServerRuntime.allowsLocalPTY`). A remote host's session says its host is gone;
        // anything else is this Mac's server, and the app offers to start it again.
        guard FugueServerRuntime.allowsLocalPTY else {
            if let host = serverClient?.remoteHostName {
                self.error = L(format: "%@ is not connected.", host)
            } else {
                self.error = FugueServerRuntime.unavailableMessage
                FugueServerRuntime.onUnavailable?()
            }
            return nil
        }
        do {
            #if DEBUG
            debugActionTrace?.mark("pane.init.begin")
            #endif
            let resolved = try command ?? TerminalLaunchCommand.parse(terminalSession.startupCommand)
            let pane = try TerminalPane(cwd: cwd, deferredStartup: true, launchCommand: resolved, preferGeneratedTitles: terminalSession.preferGeneratedTitles, environmentOverrides: ["FUGUE_SESSION": "session:" + controlID.uuidString])
            #if DEBUG
            debugActionTrace?.mark("pane.init.end")
            #endif
            bindPane(pane)
            session.registerPane(pane)
            return pane
        } catch {
            self.error = error.localizedDescription
            return nil
        }
    }

    /// A pane running in `fugue-server`: bound like a local one and registered in the session.
    func bindServerPane(_ pane: TerminalPane) {
        bindPane(pane)
        session.registerPane(pane)
    }

    private func bindPane(_ pane: TerminalPane) {
        pane.preferGeneratedTitles = terminalSession.preferGeneratedTitles
        pane.setScrollbackMaxBytes(terminalSession.scrollbackMaxBytes)
        pane.tabActivityPreferences = notifications
        pane.onNotification = { [weak self] value in self?.receiveNotification(value) }
        pane.onStatusesChanged = { [weak self, weak pane] old, new in
            guard let pane else { return }
            self?.receiveStatuses(pane, old: old, new: new)
        }
        pane.onActivityChanged = { [weak self, weak pane] old, new in
            guard let pane else { return }
            self?.receiveActivity(pane, old: old, new: new)
        }
        pane.onTitleChanged = { [weak self, weak pane] _, newTitle in
            guard let self, let pane, !self.isClosed, !pane.isClosed else { return }
            self.session.handlePaneTitleChanged(
                paneID: pane.id,
                newTitle: newTitle,
                programName: pane.programName,
                cwd: pane.cwd
            )
        }
        localTabClearMonitor.attach(to: pane, in: self)
        pane.onStartupFailure = { [weak self, weak pane] message in
            guard let self, let pane, !self.isClosed, !pane.isClosed, self.panes[pane.id] === pane else { return }
            self.error = message
        }
        pane.onFocus = { [weak self, weak pane] in
            guard let self, let pane, !self.isClosed,
                  self.currentTab?.paneIDs.contains(pane.id) == true,
                  !self.preparingNativeFocus || self.focusedPane === pane else { return }
            self.focus(pane.id, requestResponder: false)
        }
        pane.onViewReady = { [weak self, weak pane] in
            if let pane { self?.requestFocus(pane, prepareLayout: false) }
        }
        pane.onSearchClose = { [weak self, weak pane] in
            guard let self, let pane, self.focusedPane === pane else { return }
            self.requestFocus(pane, prepareLayout: false)
        }
        FugueEventBus.shared.attach(pane, model: self)
    }

    @discardableResult
    func newTab(
        cwd: String? = nil,
        command: TerminalLaunchCommand? = nil,
        label: String? = nil,
        focus shouldFocus: Bool = true,
        feishuRouteBehavior: FeishuNewTabRouteBehavior = .inheritGroupDefault,
        restoredFromBlockID: String? = nil
    ) -> TerminalPane? {
        let resolvedCWD = cwd ?? focusedPane?.currentDirectory() ?? initialDirectory
        let pane: TerminalPane
        var tabID = UUID()
        if let serverClient, serverClient.isConnected {
            do {
                (pane, tabID) = try newServerTab(client: serverClient, cwd: resolvedCWD, command: command, label: label, focus: shouldFocus,
                                                 feishuRoute: feishuRouteBehavior.serverRoute,
                                                 restoredFromBlockID: restoredFromBlockID)
            } catch {
                self.error = error.localizedDescription
                return nil
            }
        } else {
            guard let local = createPane(cwd: resolvedCWD, command: command) else { return nil }
            pane = local
        }
        sidebarGroupCollapsed = false
        if session.appendTab(pane: pane, label: label, focus: shouldFocus, id: tabID) {
            requestFocus(pane)
        }
        let inherited: FeishuGroupDefaultRoute? = {
            switch feishuRouteBehavior {
            case .inheritGroupDefault: return feishuDefaultRoute
            case .group(let route): return route
            case .none: return nil
            }
        }()
        if let defaultRoute = inherited,
           let bridge = feishuBridge {
            let paneID = pane.id
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    bridge.applyInheritedGroupDefaultRoute(defaultRoute, toPane: paneID)
                }
            } else {
                Task { @MainActor in
                    bridge.applyInheritedGroupDefaultRoute(defaultRoute, toPane: paneID)
                }
            }
        }
        return pane
    }

    func canMovePaneToNewTab(_ pane: UUID? = nil) -> Bool {
        guard !isClosed, !settingsBlocksInput, error == nil, window?.attachedSheet == nil,
              NSApp.modalWindow == nil, let tab = currentTab,
              let target = pane ?? focusedPane?.id else { return false }
        return tab.paneIDs.count > 1 && tab.paneIDs.contains(target) && panes[target] != nil
    }

    func movePaneToNewTab(_ pane: UUID? = nil) {
        guard let target = pane ?? focusedPane?.id, canMovePaneToNewTab(target) else { return }
        showPalette = false
        showActivity = false
        paneDragging.end()
        let before = tabs
        if let survivor = session.movePaneToNewTab(target: target, autobalanceSplits: autobalanceSplits) {
            syncPaneMovesToServer(from: before)
            requestFocus(survivor)
        }
    }

    private func canTransferPane(_ pane: UUID) -> Bool {
        guard !isClosed, !settingsBlocksInput, error == nil, window?.attachedSheet == nil,
              NSApp.modalWindow == nil, let source = currentTab else { return false }
        return source.paneIDs.contains(pane) && panes[pane] != nil
    }

    private func receivingTab(_ destination: UUID, pane: UUID) -> WorkspaceTab? {
        guard canTransferPane(pane), destination != selectedTab,
              var tab = tabs.first(where: { $0.id == destination }),
              !tab.paneIDs.contains(pane), tab.paneIDs.allSatisfy({ panes[$0] != nil }) else { return nil }
        let anchor = tab.focused
        let insertion = PaneLayout.split(UUID(), .columns, 0.5, .terminal(anchor), .terminal(pane))
        if let group = tab.floating.firstIndex(where: { $0.layout.panes.contains(anchor) }) {
            let layout = tab.floating[group].layout.replacing(anchor, with: insertion)
            let minimum = floatingMinimum(layout)
            guard minimum.width <= floatingBounds().width, minimum.height <= floatingBounds().height else { return nil }
            tab.floating[group].layout = layout
        } else {
            guard tab.layout.panes.contains(anchor) else { return nil }
            let layout = tab.layout.replacing(anchor, with: insertion)
            let minimum = PaneGeometry.contentSize(for: layout, fontSize: fontSize, backingScale: backingScale, typography: typography, paneStyle: paneStyle, showsPaneHeaders: showsPaneHeaders, tabStyle: tabStyle, sidebarVisible: sidebarVisible, sidebarWidth: sidebarWidth)
            let size = viewportSize()
            guard minimum.width <= size.width, minimum.height <= size.height else { return nil }
            tab.layout = layout
        }
        tab.focused = pane
        return tab
    }

    var paneTransferContextIsValid: Bool {
        guard let context = palettePaneTransfer else { return false }
        return selectedTab == context.tab && focusedPane?.id == context.pane && canTransferPane(context.pane)
    }

    var paneTabDestinations: [PaneTabDestination] {
        let target = palettePaneTransfer?.pane ?? focusedPane?.id
        guard let target, canTransferPane(target), palettePaneTransfer == nil || paneTransferContextIsValid else { return [] }
        return tabs.compactMap { tab in
            guard receivingTab(tab.id, pane: target) != nil, let pane = panes[tab.focused] else { return nil }
            return PaneTabDestination(id: tab.id, title: tab.label ?? "\(pane.title) \(pane.displayPath)")
        }
    }

    var canChoosePaneTabDestination: Bool { !paneTabDestinations.isEmpty }

    func choosePaneTabDestination() {
        guard canChoosePaneTabDestination, let tab = selectedTab, let pane = focusedPane?.id else { return }
        if palettePaneTransfer != nil { return }
        let previous = showPalette ? (query: paletteQuery, selection: paletteSelection) : nil
        if !showPalette { showPalette = true }
        paletteTransferReturn = previous
        palettePaneTransfer = PaneTabTransferContext(tab: tab, pane: pane)
        setPaletteQuery("")
    }

    func submitPaneTabDestination(_ destination: UUID) {
        guard showPalette, paneTransferContextIsValid, let context = palettePaneTransfer else { return }
        movePaneToTab(destination, pane: context.pane)
    }

    func canMovePaneToTab(_ destination: UUID, pane: UUID? = nil) -> Bool {
        guard let pane = pane ?? focusedPane?.id else { return false }
        return receivingTab(destination, pane: pane) != nil
    }

    func movePaneToTab(_ destination: UUID, pane: UUID? = nil) {
        guard let target = pane ?? focusedPane?.id,
              let receiver = receivingTab(destination, pane: target) else { return }
        showPalette = false
        showActivity = false
        paneDragging.end()
        let before = tabs
        if let moved = session.movePaneToTab(target: target, destination: destination, receiver: receiver, autobalanceSplits: autobalanceSplits) {
            syncPaneMovesToServer(from: before)
            requestFocus(moved)
        }
    }

    func selectTab(_ id: UUID) {
        if let pane = session.selectTab(id) { requestFocus(pane) }
    }
    func selectTab(index: Int) {
        if let pane = session.selectTab(index: index) { requestFocus(pane) }
    }
    func nextTab(_ direction: Int = 1) {
        if let pane = session.nextTab(direction) { requestFocus(pane) }
    }
    func canMoveTab(_ direction: Int, tab id: UUID? = nil) -> Bool { session.canMoveTab(direction, tab: id) }
    /// Move Tab Up / Down (Left / Right): one place. False at either end, or when the server
    /// hosting the session would not take the new order.
    @discardableResult
    func moveTab(_ direction: Int, tab id: UUID? = nil) -> Bool {
        guard canMoveTab(direction, tab: id),
              let index = tabs.firstIndex(where: { $0.id == (id ?? selectedTab) }) else { return false }
        var order = tabs.map(\.id)
        order.swapAt(index, index + direction)
        return reorderTabs(order)
    }

    /// Puts the session's tabs in `order`, every tab once. `fugue-server` keeps the order of a
    /// server session's windows and Fugue rebuilds the session from it after any change there, so
    /// the server takes the order first; reordered only here, the tabs went back to the server's
    /// order on the next rebuild. False (nothing changes) when the server refuses, as an older
    /// server without `session.reorder_windows` does.
    @discardableResult
    func reorderTabs(_ order: [UUID]) -> Bool {
        guard !isClosed, order.count == tabs.count, Set(order).count == order.count,
              Set(order) == Set(tabs.map(\.id)) else { return false }
        guard order != tabs.map(\.id) else { return true }
        if let client = serverClient {
            do {
                try client.reorderWindows(sessionID: serverSessionID, windowIDs: order.map { "window:" + $0.uuidString })
            } catch {
                NSLog("[Fugue] the server could not reorder the tabs of %@: %@", serverSessionID, error.localizedDescription)
                return false
            }
        }
        let indexed = Dictionary(uniqueKeysWithValues: tabs.map { ($0.id, $0) })
        tabs = order.compactMap { indexed[$0] }
        return true
    }

    func split(_ axis: SplitAxis, pane: UUID? = nil) {
        split(axis == .columns ? .right : .down, pane: pane)
    }

    @discardableResult
    func split(_ direction: PaneDirection, pane: UUID? = nil, command: TerminalLaunchCommand? = nil, cwd: String? = nil, ratio: Double = 0.5, applyAutobalance: Bool = true, focus shouldFocus: Bool = true) -> TerminalPane? {
        #if DEBUG
        debugActionTrace?.mark("split.begin")
        #endif
        guard let anchor = pane ?? focusedPane?.id,
              let index = tabs.firstIndex(where: { $0.id == selectedTab }),
              tabs[index].paneIDs.contains(anchor),
              let source = panes[anchor] else { return nil }
        guard canSplit(direction.axis, pane: anchor) else { NSSound.beep(); return nil }
        #if DEBUG
        debugActionTrace?.mark("split.create.begin")
        #endif
        let added: TerminalPane
        // The divider's id, shared with fugue-server so later ratios find the server's split.
        let divider = UUID()
        if let serverClient, serverClient.isConnected, let anchorBlockID = source.serverBlockID {
            do {
                added = try newServerSplitPane(client: serverClient, anchorBlockID: anchorBlockID, direction: direction, ratio: ratio,
                                               cwd: cwd ?? source.currentDirectory(), command: command, focus: shouldFocus, splitID: divider)
            } catch {
                self.error = error.localizedDescription
                return nil
            }
        } else {
            guard let local = createPane(cwd: cwd ?? source.currentDirectory(), command: command) else { return nil }
            added = local
        }
        #if DEBUG
        debugActionTrace?.mark("split.create.end")
        #endif
        let shouldRequest = session.insertSplitPane(
            direction: direction,
            anchor: anchor,
            added: added,
            tabIndex: index,
            divider: divider,
            ratio: ratio,
            rebalance: applyAutobalance && autobalanceSplits,
            focus: shouldFocus
        )
        if shouldRequest { requestFocus(added) }
        return added
    }

    @discardableResult
    func splitPaneInAnyTab(_ direction: PaneDirection, pane anchor: UUID, ratio: Double = 0.5) -> TerminalPane? {
        guard !isClosed,
              let index = tabs.firstIndex(where: { $0.paneIDs.contains(anchor) }),
              let source = panes[anchor], !source.isClosed else { return nil }
        guard let added = createPane(cwd: source.currentDirectory(), command: nil) else { return nil }
        session.insertSplitPaneInAnyTab(direction: direction, anchor: anchor, added: added, tabIndex: index, ratio: ratio, rebalance: autobalanceSplits)
        return added
    }

    @discardableResult
    func resizeDividerInAnyTab(_ dividerID: UUID, ratio: Double) -> Bool {
        session.resizeDividerInAnyTab(dividerID, ratio: ratio)
    }

    func keyboardResizeTarget(_ direction: PaneDirection, for targetPane: UUID? = nil) -> (UUID, Double)? {
        session.keyboardResizeTarget(direction, for: targetPane, blocked: settingsBlocksInput || error != nil)
    }

    func resizeFocusedPane(_ direction: PaneDirection, amount: Double) {
        _ = resizePane(nil, direction: direction, amount: amount)
    }

    @discardableResult
    func resizePane(_ paneID: UUID? = nil, direction: PaneDirection, amount: Double = 5) -> Bool {
        session.resizePane(paneID, direction: direction, amount: amount, blocked: settingsBlocksInput || error != nil)
    }

    func resizeDivider(_ id: UUID, ratio: Double) { session.resizeDivider(id, ratio: ratio) }
    func balanceSplits() { session.balanceSplits() }

    @discardableResult
    func moveDivider(_ id: UUID, movement: CGFloat, available: CGFloat, limits: ClosedRange<Double> = PaneGeometry.preferredRatios) -> CGFloat {
        session.moveDivider(id, movement: movement, available: available, limits: limits)
    }

    func focus(_ id: UUID, requestResponder: Bool = true) {
        guard let pane = session.focus(id) else { return }
        if requestResponder { requestFocus(pane) }
    }

    func nextPane(_ direction: Int = 1) {
        if let pane = session.nextPane(direction) { requestFocus(pane) }
    }

    func toggleMinimizeFloating() {
        if let pane = session.toggleMinimizeFloating() { requestFocus(pane) }
    }

    func toggleMinimizeAllFloating() {
        if let pane = session.toggleMinimizeAllFloating() { requestFocus(pane) }
    }

    func restoreFloatingGroup(_ id: UUID, focus shouldFocus: Bool) {
        if let pane = session.restoreFloatingGroup(id, focus: shouldFocus) { requestFocus(pane) }
    }

    func focusPane(_ direction: PaneDirection) {
        guard let tab = currentTab,
              let target = PaneNavigation.target(from: tab.focused, direction: direction, frames: paneFrames()) else { return }
        focus(target)
        // The user moved to this pane: it takes back a size another client set, as a click would.
        panes[target]?.claimServerResizedGrid()
    }

    func paneMovementTarget(_ direction: PaneDirection, size: NSSize? = nil) -> UUID? {
        guard !isClosed, zoomed == nil, let tab = currentTab else { return nil }
        let context = tab.floating.first(where: { $0.layout.panes.contains(tab.focused) })?.layout ?? tab.layout
        return PaneNavigation.target(from: tab.focused, direction: direction, frames: paneFrames(size: size).filter { context.panes.contains($0.id) })
    }

    func movePane(_ direction: PaneDirection) {
        guard let target = paneMovementTarget(direction) else { return }
        let before = tabs
        session.swapFocusedPane(with: target)
        syncPaneMovesToServer(from: before)
        restoreTerminalFocus()
    }

    func canZoom(_ pane: UUID? = nil) -> Bool { session.canZoom(pane) }

    func zoom(_ pane: UUID? = nil) {
        if let target = session.toggleZoom(pane) { requestFocus(target) }
    }

    @discardableResult
    func setZoom(pane: UUID? = nil, enabled: Bool? = nil) throws -> Bool {
        let outcome = try session.setZoom(pane: pane, enabled: enabled)
        if let pane = outcome.paneToFocus { requestFocus(pane) }
        return outcome.zoomed
    }

    func swapPanes(_ firstID: UUID, _ secondID: UUID) throws {
        let before = tabs
        try session.swapPanes(firstID, secondID)
        syncPaneMovesToServer(from: before)
        restoreTerminalFocus()
    }

    func movePaneBeside(source: UUID, target: UUID, direction: PaneDirection, ratio: Double = 0.5, focus shouldFocus: Bool = true) throws {
        let before = tabs
        defer { syncPaneMovesToServer(from: before) }
        let result = try session.movePaneBeside(
            source: source,
            target: target,
            direction: direction,
            ratio: ratio,
            autobalanceSplits: autobalanceSplits,
            focus: shouldFocus
        )
        if result.shouldFocusMoved { requestFocus(result.movedPane) }
        else { restoreTerminalFocus() }
    }

    @discardableResult
    func adjustFloating(_ id: UUID, movement: NSSize, resizing: Bool) -> NSSize {
        adjustFloating(id, movement: movement, resizeEdge: resizing ? .bottomTrailing : nil)
    }

    @discardableResult
    func adjustFloating(_ id: UUID, movement: NSSize, resizeEdge: FloatingResizeEdge?) -> NSSize {
        session.adjustFloating(
            id,
            movement: movement,
            resizeEdge: resizeEdge,
            bounds: floatingBounds(),
            backingScale: backingScale,
            minimumForLayout: { self.floatingMinimum($0) },
            frameForGroup: { self.floatingFrame($0) }
        )
    }

    func toggleFloating(_ pane: UUID? = nil) {
        if let target = session.toggleFloating(
            pane: pane,
            autobalanceSplits: autobalanceSplits,
            floatingBounds: { self.floatingBounds() },
            minimumFloatingPaneSize: { self.minimumFloatingPaneSize },
            sourceRect: { id in self.paneFrames().first(where: { $0.id == id })?.rect },
            bestFitDirection: { sibling in self.bestFitSplitDirection(pane: sibling) }
        ) {
            requestFocus(target)
        }
    }

    func canClosePaneControl(_ id: UUID) -> Bool {
        guard !isClosed, let tab = currentTab, tab.paneIDs.count > 1 else { return false }
        return tab.paneIDs.contains(id) && panes[id] != nil
    }
    func closePaneFromControl(_ id: UUID) {
        guard canClosePaneControl(id) else { return }
        closePane(id)
    }
    private func paneControlView(_ id: UUID) -> TerminalView? {
        guard !isClosed, !settingsBlocksInput, !showPalette, error == nil, let window,
              window.attachedSheet == nil, NSApp.modalWindow == nil,
              let tab = currentTab, tab.paneIDs.contains(id),
              let view = panes[id]?.view, view.window === window, !view.isHiddenOrHasHiddenAncestor else { return nil }
        return view
    }
    func splitPaneFromControl(_ axis: SplitAxis, pane id: UUID) {
        guard zoomed == nil, paneControlView(id) != nil, canSplit(axis, pane: id) else { return }
        split(axis, pane: id)
    }
    func resetPaneFromControl(_ id: UUID) { paneControlView(id)?.resetTerminal() }

    func closePane(_ id: UUID? = nil) {
        guard let tabID = selectedTab else { return }
        closePaneInTab(tabID, pane: id)
    }

    func closePaneInTab(_ tabID: UUID, pane id: UUID? = nil) {
        switch session.closePaneInTab(tabID, pane: id, autobalanceSplits: autobalanceSplits, isGlass: interfaceAppearance.isGlass) {
        case .ignored: break
        case .updated(_, let focusPane, let restoreFocus):
            if let focusPane { requestFocus(focusPane) }
            else if restoreFocus { restoreTerminalFocus() }
        case .closeTab(let tabID):
            closeTab(tabID)
        }
    }

    func closeTab(_ id: UUID) {
        let serverWindow = serverClient != nil
        if let serverClient, tabs.contains(where: { $0.id == id }) {
            serverClient.closeWindow(windowID: "window:" + id.uuidString)
        }
        switch session.closeTab(id, detachPanes: serverWindow) {
        case .ignored: break
        case .sessionEmpty: closeSession(controlID)
        case .updated(let selectID):
            if let selectID { selectTab(selectID) }
        }
    }

    /// Detaches the frontend WorkspaceModel from `fugue-server` without killing live server sessions/PTYs.
    func detachAll() {
        teardownWorkspace(destroyServerSession: false)
    }

    func closeAll() {
        teardownWorkspace(destroyServerSession: true)
    }

    /// Deferred UI actions may outlive the window; close is terminal for PTY ownership in local
    /// mode, while detach preserves live PTYs and Feishu sessions inside `fugue-server`.
    private func teardownWorkspace(destroyServerSession: Bool) {
        reportServerView(nil)
        cancelAllPendingStatusAlerts()
        localTabClearMonitor.cancelAll()
        sessionStore.unregister(controlID)
        sessionForwardObservation = nil
        preferencesForwardObservation = nil
        shortcutObservation = nil
        preferencesStore.close()
        if let client = serverClient {
            if let token = serverEventToken {
                client.removeEventHandler(token)
                serverEventToken = nil
            }
            session.closeAll(detachPanes: true)
            if destroyServerSession {
                client.destroySession(sessionID: serverSessionID)
            }
            serverClient = nil
        } else {
            session.closeAll()
        }
        FugueEventBus.shared.pruneDeadObservations()
        applicationLinks.dismiss()
        paneDragging.end()
        tabDragging.clear()
        dismissPathBrowser(restoringFocus: false)
        paletteSearchField = nil
        sidebarSessionRenameField = nil
        sidebarFilterField = nil
        sidebarFilterFocusPending = false
        sidebarFilterExpanded = false
        showActivity = false
        showPalette = false
        showSessionPopup = false
        themeEditorDraft = nil
        showSettings = false
        importThemeFile = false
        themeImportLoading = false
        themeImportError = nil
        error = nil
        onNotificationStateChanged?()
    }

    // MARK: - Keyboard Navigation, Focus, Search & Path Browser

    func performNavigationKeyEquivalent(_ event: NSEvent) -> Bool {
        guard !isClosed else { return false }
        if showPalette, let recordingID = paletteRecordingActionID {
            if event.keyCode == 53 { finishPaletteShortcutRecording(); return true }
            if let controller = shortcutController, let stroke = ShortcutStroke.capture(event), stroke.modifiers & 7 != 0 {
                let existing = controller.sequence(for: recordingID)
                controller.recordBinding(for: recordingID, replacing: existing.isEmpty ? nil : existing, with: stroke)
                finishPaletteShortcutRecording()
                return true
            }
        }
        if onRecordedShortcut?(event) == true { return true }
        if shortcutController?.bypassesDefaultNavigation(event) == true { return false }
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if event.charactersIgnoringModifiers?.lowercased() == "w" {
            switch modifiers {
            case .command: requestClosePane(); return true
            case [.command, .option]: if let id = selectedTab { requestCloseTab(id) }; return true
            case [.command, .shift]: window?.performClose(nil); return true
            default: break
            }
        }
        if modifiers == [.command, .shift], event.charactersIgnoringModifiers?.lowercased() == "p" {
            showPalette.toggle(); return true
        }
        if modifiers == [.command, .shift], event.keyCode == 47 || [".", ">"].contains(event.charactersIgnoringModifiers ?? "") {
            applicationLinks.dismiss(); restoreTerminalFocus(); return true
        }
        if modifiers == .command, event.charactersIgnoringModifiers == "." { toggleActivity(); return true }
        if modifiers == .command, event.charactersIgnoringModifiers == "/" { toggleSidebar(); return true }
        if modifiers == .command || modifiers == [.command, .shift], event.charactersIgnoringModifiers?.lowercased() == "g" {
            if modifiers.contains(.shift), focusedPane?.searchOpen != true || pathBrowser != nil || showPalette || showActivity {
                goToDirectory()
            } else { findNext(older: !modifiers.contains(.shift)) }
            return true
        }
        if modifiers == [.command, .control], event.keyCode == 34 { insertPath(); return true }
        if modifiers == [.command, .option], event.keyCode == 36 { toggleFloating(); return true }
        if modifiers == [.command, .shift], event.keyCode == 36 { zoom(); return true }
        if modifiers == [.command, .option] || modifiers == [.command, .option, .shift],
           let index = [UInt16(123), 124, 126, 125].firstIndex(of: event.keyCode),
           event.charactersIgnoringModifiers == nil || event.charactersIgnoringModifiers == PaneDirection.allCases[index].keyEquivalent {
            let direction = PaneDirection.allCases[index]
            if modifiers.contains(.shift) { movePane(direction) } else { focusPane(direction) }
            return true
        }
        if event.keyCode == 48, modifiers == .control || modifiers == [.control, .shift] {
            nextTab(modifiers.contains(.shift) ? -1 : 1); return true
        }
        if modifiers == [.control, .shift] {
            if event.keyCode == 116 || event.charactersIgnoringModifiers == String(UnicodeScalar(NSPageUpFunctionKey)!) {
                moveTab(-1); return true
            }
            if event.keyCode == 121 || event.charactersIgnoringModifiers == String(UnicodeScalar(NSPageDownFunctionKey)!) {
                moveTab(1); return true
            }
        }
        return false
    }

    func requestFocus(_ pane: TerminalPane, prepareLayout: Bool = true) {
        guard !isClosed, !showPalette, !showActivity, !settingsBlocksInput, pathBrowser == nil, error == nil,
              focusedPane === pane, let window, window.attachedSheet == nil, NSApp.modalWindow == nil else { return }
        if prepareLayout && !preparingNativeFocus {
            #if DEBUG
            debugActionTrace?.mark("focus.layout.begin")
            #endif
            preparingNativeFocus = true
            defer { preparingNativeFocus = false }
            window.contentView?.needsLayout = true
            window.contentView?.layoutSubtreeIfNeeded()
            #if DEBUG
            debugActionTrace?.mark("focus.layout.end")
            #endif
        }
        guard !isClosed, focusedPane === pane, let view = pane.view,
              view.window === window, view.presentationEligible, !view.isHiddenOrHasHiddenAncestor else { return }
        #if DEBUG
        debugActionTrace?.mark("focus.responder.begin")
        #endif
        if pane.searchOpen { pane.focusSearch() } else { window.makeFirstResponder(view) }
        #if DEBUG
        debugActionTrace?.mark("focus.responder.end")
        #endif
    }

    func restoreTerminalFocus() {
        if let pane = focusedPane { requestFocus(pane) }
    }

    func restoreTerminalFocusIfUnfocused() {
        if let window, TerminalView.appIsActive(), window.isKeyWindow,
           let textView = window.firstResponder as? NSTextView,
           textView.window === window, !textView.isHiddenOrHasHiddenAncestor,
           let context = textView.inputContext, NSTextInputContext.current !== context {
            if !textView.isFieldEditor {
                context.activate()
            } else if let ownerView = textView.delegate as? NSView,
                      ownerView.window === window, !ownerView.isHiddenOrHasHiddenAncestor {
                context.activate()
            }
        }
        guard !isClosed, !showPalette, !showActivity, !showSessionPopup, !settingsBlocksInput,
              !sidebarFilterFocusPending, !sessionStore.inlineRenameFocusPending,
              pathBrowser == nil, error == nil,
              let window, window.attachedSheet == nil, NSApp.modalWindow == nil else { return }
        focusedPane?.view?.syncLiveApplicationActivityIfNeeded()
        if let terminal = window.firstResponder as? TerminalView,
           terminal.window === window, terminal.presentationEligible, !terminal.isHiddenOrHasHiddenAncestor {
            terminal.syncLiveApplicationActivityIfNeeded()
            terminal.ensureInputContextActiveIfNeeded()
            return
        }
        if let textView = window.firstResponder as? NSTextView,
           textView.window === window, !textView.isHiddenOrHasHiddenAncestor {
            if !textView.isFieldEditor { return }
            if let ownerView = textView.delegate as? NSView,
               ownerView.window === window, !ownerView.isHiddenOrHasHiddenAncestor { return }
        }
        if let field = window.firstResponder as? NSTextField,
           field.window === window, !field.isHiddenOrHasHiddenAncestor,
           field.isEditable || field.isSelectable { return }
        if window.firstResponder is ShortcutRecordingClient { return }
        if let button = window.firstResponder as? PaneHeaderButton,
           button.window === window, button.presentationEligible, !button.isHiddenOrHasHiddenAncestor { return }
        restoreTerminalFocus()
        focusedPane?.view?.ensureInputContextActiveIfNeeded()
    }

    var canInsertPath: Bool {
        guard !isClosed, !settingsBlocksInput, error == nil, let pane = focusedPane,
              pane.acceptsInput, let window, window.attachedSheet == nil, NSApp.modalWindow == nil else { return false }
        return pane.view?.window === window
    }

    func insertPath() { browsePaths(.insertPath) }

    func goToDirectory() {
        guard !isClosed, canInsertPath, let pane = focusedPane else { return }
        dismissPathBrowser(restoringFocus: false)
        let directory = pane.currentDirectory()
        let seed = directory == "/" ? "/" : directory + "/"
        if showPalette, paletteSubpage == .goToDirectory { completePaletteQuery(seed); return }
        openPaletteSubpage(.goToDirectory, query: seed)
    }

    private func browsePaths(_ purpose: PathBrowserPurpose) {
        showActivity = false
        if let browser = pathBrowser {
            let toggle = browser.purpose == purpose
            dismissPathBrowser(restoringFocus: purpose != .goToDirectory)
            if toggle, purpose == .insertPath { return }
        }
        guard canInsertPath, let pane = focusedPane, let tab = selectedTab, let window, let view = pane.view else { return }
        if showPalette { showPalette = false }
        let browser = TerminalPathBrowser(paneID: pane.id, tabID: tab, directory: pane.currentDirectory(), defaults: defaults, dark: dark, theme: theme, interface: interfaceAppearance, purpose: purpose, showsRecentPaths: localPreferences.showRecentPaths)
        pathBrowser = browser
        browser.onInsert = { [weak self, weak pane, weak browser] input in
            guard let self, let pane, let browser, self.pathBrowser === browser, !self.isClosed,
                  self.selectedTab == tab, self.focusedPane === pane, pane.view?.window === self.window else { return false }
            if purpose == .goToDirectory {
                self.newTab(cwd: input)
                return self.selectedTab != tab
            }
            return pane.view?.sendPastedText(input) == true
        }
        browser.onDismiss = { [weak self, weak browser] restore in
            guard let self, let browser, self.pathBrowser === browser else { return }
            self.pathBrowser = nil
            if restore, !self.isClosed { self.window?.makeKeyAndOrderFront(nil); self.restoreTerminalFocus() }
        }
        browser.show(parent: window, anchor: view.firstRect(forCharacterRange: NSRange(location: NSNotFound, length: 0), actualRange: nil))
    }

    func dismissPathBrowser(restoringFocus: Bool = true) { pathBrowser?.close(restoringFocus: restoringFocus) }

    func find() {
        guard !settingsBlocksInput, error == nil else { return }
        showActivity = false
        dismissPathBrowser(restoringFocus: false)
        if showPalette { showPalette = false }
        focusedPane?.openSearch()
    }

    func findNext(older: Bool) {
        guard !settingsBlocksInput, error == nil, let pane = focusedPane, pane.searchOpen else { return }
        dismissPathBrowser(restoringFocus: false)
        if showPalette { showPalette = false }
        pane.moveSearch(older: older)
    }

    func scrollHistory(toTop: Bool) {
        guard !settingsBlocksInput, error == nil, let view = focusedPane?.view else { return }
        if toTop { view.scrollToBeginningOfDocument(nil) } else { view.scrollToEndOfDocument(nil) }
    }

    func jumpToPrompt(_ delta: Int) {
        guard !settingsBlocksInput, error == nil, let view = focusedPane?.view else { return }
        view.jumpToPrompt(delta)
    }

    func chooseDirectory() {
        guard !isClosed else { return }
        dismissPathBrowser(restoringFocus: false)
        defer { restoreTerminalFocus() }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.message = "Open a folder in a new terminal tab."
        panel.directoryURL = URL(fileURLWithPath: focusedPane?.currentDirectory() ?? initialDirectory)
        if panel.runModal() == .OK, let url = panel.url { newTab(cwd: url.path) }
    }

    @discardableResult func setWorkspaceName(_ value: String) throws -> String {
        let name = try session.setWorkspaceName(value)
        serverClient?.setSessionLabel(sessionID: serverSessionID, label: name)
        return name
    }
    @discardableResult func setTabLabel(_ id: UUID, label value: String) throws -> String? {
        let label = try session.setTabLabel(id, label: value)
        serverClient?.setWindowLabel(windowID: "window:" + id.uuidString, label: label ?? "")
        return label
    }
    @discardableResult func applySessionClearTabPlaceholder(
        forPaneID paneID: UUID,
        detectedAgent: CodingAgent? = nil,
        now: Date = Date()
    ) -> String? {
        session.applySessionClearTabPlaceholder(forPaneID: paneID, detectedAgent: detectedAgent, now: now)
    }

    func renameWorkspace(sessionID: UUID? = nil) {
        guard !isClosed, !settingsBlocksInput, error == nil, window?.attachedSheet == nil, NSApp.modalWindow == nil else { return }
        let targetID = sessionID ?? controlID
        dismissPathBrowser(restoringFocus: false)
        if paletteRenameWorkspace && paletteRenameSessionID == targetID { return }
        if isInlineRenamingSession { commitInlineSessionRename(restoringTerminalFocus: false) }
        let context = showPalette ? (query: paletteQuery, selection: paletteSelection) : nil
        window?.makeKeyAndOrderFront(nil)
        if !showPalette { showPalette = true }
        paletteRenameTabID = nil; paletteRenameReturn = nil
        palettePaneTransfer = nil; paletteTransferReturn = nil
        paletteWorkspaceRenameReturn = context
        paletteRenameSessionID = targetID
        paletteRenameWorkspace = true
        setPaletteQuery("")
        focusPaletteSearchField()
    }

    func submitWorkspaceRename() {
        guard canSubmitWorkspaceRename else { return }
        let target = paletteRenameSessionID.flatMap { sessionStore.session(for: $0) } ?? self
        _ = try? target.setWorkspaceName(workspaceRenameDraft)
        showPalette = false
    }

    func renameTab(_ id: UUID? = nil) {
        guard !isClosed, !settingsBlocksInput, error == nil, window?.attachedSheet == nil, NSApp.modalWindow == nil else { return }
        guard let target = id ?? selectedTab, tabs.contains(where: { $0.id == target }) else { return }
        dismissPathBrowser(restoringFocus: false)
        if paletteRenameTabID == target { return }
        let context = showPalette ? (query: paletteQuery, selection: paletteSelection) : nil
        window?.makeKeyAndOrderFront(nil)
        if !showPalette { showPalette = true }
        paletteRenameReturn = context
        paletteRenameTabID = target
        setPaletteQuery("")
        focusPaletteSearchField()
    }

    func submitTabRename() {
        guard canSubmitTabRename, let target = paletteRenameTabID,
              let index = tabs.firstIndex(where: { $0.id == target }) else { return }
        let draft = tabRenameDraft
        tabs[index].label = draft.isEmpty ? nil : draft
        tabs[index].clearPlaceholder = nil
        showPalette = false
    }

    // MARK: - Local Multi-Session Operations

    @discardableResult
    func createSession(name: String? = nil, cwd: String? = nil, startShell: Bool? = nil, select: Bool = true) -> WorkspaceModel {
        let resolvedCWD = cwd ?? focusedPane?.currentDirectory() ?? initialDirectory
        // A session attached to a fugue-server starts no shell of its own (its windows come from
        // the server), but a session made beside it opens with one, as a new window does: without
        // it, New Session from such a session made a session with no window at all.
        let shouldStartShell = startShell ?? (defaultStartShell || serverClient != nil)
        let created: WorkspaceModel
        if let factory = sessionFactory {
            created = factory(resolvedCWD, sessionStore, shouldStartShell)
        } else if let serverClient, serverClient.isConnected, shouldStartShell,
                  let next = createServerSession(client: serverClient, name: name, cwd: cwd, resolvedCWD: resolvedCWD) {
            next.agentIntegrations = agentIntegrations
            next.feishuBridge = feishuBridge
            next.localControlEndpoint = localControlEndpoint
            next.shortcutController = shortcutController
            next.onRecordedShortcut = onRecordedShortcut
            next.notificationAuthorization = notificationAuthorization
            next.onSystemNotification = onSystemNotification
            next.onProgramSound = onProgramSound
            next.onNotificationStateChanged = onNotificationStateChanged
            next.onRequestNotificationAuthorization = onRequestNotificationAuthorization
            next.onOpenNotificationSettings = onOpenNotificationSettings
            next.onPresentTab = onPresentTab
            next.onMirrorTab = onMirrorTab
            created = next
        } else {
            let next = WorkspaceModel(
                cwd: resolvedCWD,
                defaults: defaults,
                startShell: shouldStartShell,
                sessionStore: sessionStore,
                sessionRegistry: sessionRegistry
            )
            next.agentIntegrations = agentIntegrations
            next.feishuBridge = feishuBridge
            next.localControlEndpoint = localControlEndpoint
            next.shortcutController = shortcutController
            next.onRecordedShortcut = onRecordedShortcut
            next.notificationAuthorization = notificationAuthorization
            next.onSystemNotification = onSystemNotification
            next.onProgramSound = onProgramSound
            next.onNotificationStateChanged = onNotificationStateChanged
            next.onRequestNotificationAuthorization = onRequestNotificationAuthorization
            next.onOpenNotificationSettings = onOpenNotificationSettings
            next.onPresentTab = onPresentTab
            next.onMirrorTab = onMirrorTab
            created = next
        }
        if let customName = name?.trimmingCharacters(in: .whitespacesAndNewlines), !customName.isEmpty {
            _ = try? created.setWorkspaceName(customName)
        }
        sessionStore.setCollapsed(false, for: created.controlID)
        created.sidebarGroupCollapsed = false
        if select { selectSession(created.controlID) }
        return created
    }

    private func crossWindowLiveModels() -> [WorkspaceModel] {
        var seen = Set<UUID>()
        var result: [WorkspaceModel] = []
        let windowList = (NSApp?.windows ?? []).compactMap { $0 as? WorkspaceWindow }
        let registryModels = (sessionRegistry ?? sessionStore.registry)?.allLiveModels ?? []
        let candidates = registryModels
            + windowList.flatMap { $0.model.sessionStore.sessions }
            + windowList.map(\.model)
            + sessionStore.sessions
        for candidate in candidates where !candidate.isClosed {
            if seen.insert(candidate.controlID).inserted { result.append(candidate) }
        }
        return result
    }

    private func resolveHostWindow(for target: WorkspaceModel) -> WorkspaceWindow? {
        if let existing = target.window as? WorkspaceWindow, !existing.model.isClosed { return existing }
        if let byRegistry = (sessionRegistry ?? sessionStore.registry)?.hostWindow(for: target) { return byRegistry }
        let windowList = (NSApp?.windows ?? []).compactMap { $0 as? WorkspaceWindow }
        return windowList.first { !$0.model.isClosed && $0.model.sessionStore === target.sessionStore }
    }

    func selectSession(_ id: UUID) {
        if isInlineRenamingSession { commitInlineSessionRename(restoringTerminalFocus: false) }
        let localTarget = sessionStore.session(for: id)
        guard let target = localTarget, !target.isClosed else {
            if let crossWindowTarget = crossWindowLiveModels().first(where: { $0.controlID == id }) {
                if let hostWindow = resolveHostWindow(for: crossWindowTarget) {
                    if crossWindowTarget.window === hostWindow {
                        hostWindow.makeKeyAndOrderFront(nil)
                        crossWindowTarget.restoreTerminalFocus()
                    } else {
                        hostWindow.setActiveSession(crossWindowTarget)
                        hostWindow.makeKeyAndOrderFront(nil)
                    }
                }
                return
            }
            if let otherWindow = (NSApp?.windows ?? []).compactMap({ $0 as? WorkspaceWindow }).first(where: { $0.model.controlID == id && !$0.model.isClosed }) {
                otherWindow.makeKeyAndOrderFront(nil)
            }
            return
        }
        if target === self {
            if let existingWindow = window as? WorkspaceWindow {
                existingWindow.makeKeyAndOrderFront(nil)
                restoreTerminalFocus()
            } else if let hostWindow = resolveHostWindow(for: self) {
                hostWindow.setActiveSession(self)
                hostWindow.makeKeyAndOrderFront(nil)
            }
            return
        }
        if let existingWindow = target.window as? WorkspaceWindow {
            existingWindow.makeKeyAndOrderFront(nil)
            target.restoreTerminalFocus()
            return
        }
        if let hostWindow = (window as? WorkspaceWindow) ?? resolveHostWindow(for: target) {
            hostWindow.setActiveSession(target)
            hostWindow.makeKeyAndOrderFront(nil)
        }
    }

    func nextSession(_ direction: Int = 1) {
        let list = sessionStore.sessions.filter { !$0.isClosed }
        guard list.count > 1, let idx = list.firstIndex(where: { $0.controlID == controlID }) else { return }
        let nextIdx = ((idx + direction) % list.count + list.count) % list.count
        selectSession(list[nextIdx].controlID)
    }

    func selectTabInSession(sessionID: UUID, tabID: UUID) {
        let candidate = sessionStore.session(for: sessionID)
            ?? crossWindowLiveModels().first(where: { $0.controlID == sessionID })
        guard let target = candidate, !target.isClosed else { return }
        let targetStore = target.sessionStore
        if targetStore.isCollapsed(sessionID) {
            targetStore.setCollapsed(false, for: sessionID)
            target.sidebarGroupCollapsed = false
        }
        if target === self {
            if window == nil { selectSession(sessionID) }
            selectTab(tabID)
        } else {
            target.selectedTab = tabID
            target.zoomed = nil
            selectSession(sessionID)
        }
    }

    func createTabInSession(_ id: UUID, cwd: String? = nil) {
        guard let target = sessionStore.session(for: id), !target.isClosed else { return }
        sessionStore.setCollapsed(false, for: id)
        target.sidebarGroupCollapsed = false
        let resolvedCWD = cwd ?? target.focusedPane?.currentDirectory() ?? target.initialDirectory
        target.newTab(cwd: resolvedCWD)
        if target !== self { selectSession(id) }
    }

    func isSessionCollapsed(_ id: UUID) -> Bool {
        guard !isSidebarFiltering, !sidebarShowsActivity else { return false }
        return sessionStore.isCollapsed(id)
    }

    func toggleSessionCollapsed(_ id: UUID) {
        guard !isClosed else { return }
        if isSidebarFiltering {
            setSidebarFilterQuery("")
            sidebarFilterFocusPending = false
            sidebarFilterExpanded = false
            sessionStore.setCollapsed(true, for: id)
            sessionStore.session(for: id)?.sidebarGroupCollapsed = true
        } else {
            let next = !sessionStore.isCollapsed(id)
            sessionStore.setCollapsed(next, for: id)
            sessionStore.session(for: id)?.sidebarGroupCollapsed = next
        }
        paneGeometryRevision &+= 1
    }

    func collapseOtherSessions(keeping id: UUID) {
        guard !isClosed else { return }
        sessionStore.collapseOthers(keeping: id)
        for session in sessionStore.sessions {
            session.sidebarGroupCollapsed = sessionStore.isCollapsed(session.controlID)
        }
        paneGeometryRevision &+= 1
    }

    func moveSession(_ id: UUID, direction: Int) {
        if sessionStore.moveSession(id, direction: direction) { paneGeometryRevision &+= 1 }
    }

    func markStatusesSeen(in tab: UUID?) { session.markStatusesSeen(in: tab, reportingToServer: userSeesWindow) }
    /// The user is looking at this window (Fugue in front, the window key): only then is a tab on
    /// screen a reply read for the other clients. A window left behind Fugue Agents still clears
    /// its own dots, as before, but not Deck's.
    var userSeesWindow: Bool { window?.isKeyWindow == true && TerminalView.appIsActive() }

    func applySessionOrder(_ order: [UUID]) {
        if sessionStore.reorder(order) { paneGeometryRevision &+= 1 }
    }

    /// The session list was put in another order without this model asking (the server's order).
    func sessionOrderChangedElsewhere() { paneGeometryRevision &+= 1 }

    func beginInlineSessionRename(_ id: UUID) {
        guard !isClosed, !settingsBlocksInput, error == nil, window?.attachedSheet == nil, NSApp.modalWindow == nil else { return }
        if sessionStore.editingSessionID != nil && sessionStore.editingSessionID != id {
            commitInlineSessionRename(restoringTerminalFocus: false)
        }
        if tabStyle.isSidebar && sidebarVisible && !sidebarShowsActivity {
            if showPalette { showPalette = false }
            if showActivity { showActivity = false }
            if showSessionPopup { showSessionPopup = false }
            dismissPathBrowser(restoringFocus: false)
            resignSidebarFilterFocusIfNeeded(restoringTerminalFocus: false)
            window?.makeKeyAndOrderFront(nil)
            let target = sessionStore.session(for: id) ?? (controlID == id ? self : nil)
            target?.sidebarGroupCollapsed = false
            sessionStore.requestInlineRename(for: id, initialName: target?.workspaceName)
            focusSidebarSessionRenameField(selectAll: true)
        } else {
            renameWorkspace(sessionID: id)
        }
    }

    /// Closes session `id` here: another session of the window takes its place, or the window
    /// closes with its last one. `endingServerSession: false` for a session the server already
    /// ended (another client closed it): its terminals are let go of, nothing is sent.
    func closeSession(_ id: UUID, endingServerSession: Bool = true) {
        guard let target = sessionStore.session(for: id) ?? (controlID == id ? self : nil),
              !target.isClosed else { return }
        func end() { if endingServerSession { target.closeAll() } else { target.detachAll() } }
        let idx = sessionStore.index(of: id) ?? 0
        let targetWindow = target.window as? WorkspaceWindow
        let unpresentedSurvivors = sessionStore.sessions.filter {
            $0.controlID != id && !$0.isClosed && $0.window == nil
        }
        if let targetWindow, !unpresentedSurvivors.isEmpty {
            let replacementIndex = min(idx, unpresentedSurvivors.count - 1)
            let replacement = unpresentedSurvivors[replacementIndex]
            targetWindow.setActiveSession(replacement)
            sessionStore.unregister(id)
            end()
        } else if let targetWindow {
            sessionStore.unregister(id)
            end()
            targetWindow.close()
        } else {
            sessionStore.unregister(id)
            end()
        }
    }

    func closeTabInAnySession(_ tabID: UUID) {
        if let owner = sessionStore.sessions.first(where: { $0.tabs.contains(where: { $0.id == tabID }) }) {
            owner.closeTab(tabID)
        } else {
            closeTab(tabID)
        }
    }
}
