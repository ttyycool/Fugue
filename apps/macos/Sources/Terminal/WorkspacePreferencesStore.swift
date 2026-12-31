import AppKit
import Combine
import Foundation
import FugueFoundation

/// Owns workspace preference persistence, default resolution, shared-`UserDefaults` observation,
/// change broadcasting (`CodablePreference` and local interaction preferences), and theme library
/// mutations cleanly outside `WorkspaceModel`.
final class WorkspacePreferencesStore: ObservableObject {
    static let localInteractionPreferencesDidChange = Notification.Name("FugueLocalInteractionPreferencesChanged")
    static let keepRunningAfterLastWindowClosedKey = "keepRunningAfterLastWindowClosed"

    static func keepRunningAfterLastWindowClosed(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: keepRunningAfterLastWindowClosedKey) as? Bool ?? false
    }

    static func setKeepRunningAfterLastWindowClosed(_ value: Bool, in defaults: UserDefaults) {
        defaults.set(value, forKey: keepRunningAfterLastWindowClosedKey)
        NotificationCenter.default.post(name: localInteractionPreferencesDidChange, object: defaults)
    }
    /// Build 1853 accepts terminal font sizes from 8 pt to 64 pt.
    static let fontSizeRange: ClosedRange<Double> = 8...64

    struct Callbacks {
        var onTypographyChanged: () -> Void = {}
        var onTrackpadGesturesChanged: () -> Void = {}
        var onShowRecentPathsChanged: (Bool) -> Void = { _ in }
        var onChromeButtonsChanged: () -> Void = {}
        var onApplicationLinksChanged: () -> Void = {}
        var onNotificationsChanged: (NotificationPreferences) -> Void = { _ in }
        var onTerminalSessionChanged: (TerminalSessionPreferences) -> Void = { _ in }
        var onInterfaceAppearanceChanged: () -> Void = {}
        var onThemePreferencesChanged: () -> Void = {}
        var onFontSizeChanged: () -> Void = {}
        var onColorSchemeAutoSelected: () -> Void = {}
        var onPaneStyleChanged: () -> Void = {}
        var onShowsPaneHeadersChanged: () -> Void = {}
        var onTabStyleChanged: () -> Void = {}
        var onSidebarVisibleChanged: () -> Void = {}
        var onSidebarSwipeModeChanged: () -> Void = {}
        var onSessionClearTabNameTemplateChanged: () -> Void = {}
    }

    let defaults: UserDefaults
    var callbacks = Callbacks()

    private(set) var isClosed = false
    private var applyingSharedPreferences = false
    private var preferenceObservations: Set<AnyCancellable> = []
    private var localInteractionObservation: AnyCancellable?

    // MARK: - CodablePreference-Backed State

    @Published private var developerValue: DeveloperPreferences
    var developer: DeveloperPreferences {
        get { developerValue }
        set { updatePreference(\.developerValue, to: newValue) }
    }

    @Published private var agentRelayPreferencesValue: AgentRelayPreferences
    var agentRelayPreferences: AgentRelayPreferences {
        get { agentRelayPreferencesValue }
        set { updatePreference(\.agentRelayPreferencesValue, to: newValue) }
    }

    @Published private var typographyValue: TerminalTypography
    var typography: TerminalTypography {
        get { typographyValue }
        set {
            updatePreference(\.typographyValue, to: newValue) { _, _ in
                callbacks.onTypographyChanged()
            }
        }
    }

    @Published private var selectionValue: TerminalSelectionPreferences
    var selectionPreferences: TerminalSelectionPreferences {
        get { selectionValue }
        set { updatePreference(\.selectionValue, to: newValue) }
    }

    @Published private var localPreferencesValue: WorkspaceLocalPreferences
    var localPreferences: WorkspaceLocalPreferences {
        get { localPreferencesValue }
        set {
            updatePreference(\.localPreferencesValue, to: newValue) { old, next in
                if next.usesTrackpadGestures != old.usesTrackpadGestures {
                    callbacks.onTrackpadGesturesChanged()
                }
                if next.showRecentPaths != old.showRecentPaths {
                    callbacks.onShowRecentPathsChanged(next.showRecentPaths)
                }
            }
        }
    }

    @Published private var chromeButtonValue: ChromeButtonPreferences
    var chromeButtons: ChromeButtonPreferences {
        get { chromeButtonValue }
        set {
            updatePreference(\.chromeButtonValue, to: newValue) { _, _ in
                callbacks.onChromeButtonsChanged()
            }
        }
    }

    @Published private var paneBehaviorValue: PaneBehaviorPreferences
    var paneBehavior: PaneBehaviorPreferences {
        get { paneBehaviorValue }
        set { updatePreference(\.paneBehaviorValue, to: newValue) }
    }

    @Published private var terminalBehaviorValue: TerminalBehaviorPreferences
    var terminalBehavior: TerminalBehaviorPreferences {
        get { terminalBehaviorValue }
        set {
            updatePreference(\.terminalBehaviorValue, to: newValue) { old, next in
                if next.applicationLinks != old.applicationLinks {
                    callbacks.onApplicationLinksChanged()
                }
            }
        }
    }

    @Published private var terminalInputValue: TerminalInputPreferences
    var terminalInput: TerminalInputPreferences {
        get { terminalInputValue }
        set { updatePreference(\.terminalInputValue, to: newValue) }
    }

    @Published private var notificationValue: NotificationPreferences
    var notifications: NotificationPreferences {
        get { notificationValue }
        set {
            updatePreference(\.notificationValue, to: newValue) { _, next in
                callbacks.onNotificationsChanged(next)
            }
        }
    }

    @Published private var terminalPaddingValue: TerminalPaddingPreferences
    var terminalPadding: TerminalPaddingPreferences {
        get { terminalPaddingValue }
        set { updatePreference(\.terminalPaddingValue, to: newValue) }
    }

    @Published private var terminalColorValue: TerminalColorPreferences
    var terminalColors: TerminalColorPreferences {
        get { terminalColorValue }
        set { updatePreference(\.terminalColorValue, to: newValue) }
    }

    @Published private var terminalSessionValue: TerminalSessionPreferences
    var terminalSession: TerminalSessionPreferences {
        get { terminalSessionValue }
        set {
            updatePreference(\.terminalSessionValue, to: newValue) { _, next in
                callbacks.onTerminalSessionChanged(next)
            }
        }
    }

    @Published private var tabIconValue: TabIconPreferences
    var tabIcons: TabIconPreferences {
        get { tabIconValue }
        set { updatePreference(\.tabIconValue, to: newValue) }
    }

    @Published private var interfaceValue: WorkspaceInterfaceAppearance
    var interfaceAppearance: WorkspaceInterfaceAppearance {
        get { interfaceValue }
        set {
            updatePreference(\.interfaceValue, to: newValue) { _, _ in
                callbacks.onInterfaceAppearanceChanged()
            }
        }
    }

    @Published private var themePreferencesValue: WorkspaceThemePreferences {
        didSet { refreshShellIconPalettes() }
    }

    // MARK: - Scalar & Interaction Preferences

    @Published var fontSize: CGFloat {
        didSet {
            guard fontSize != oldValue else { return }
            callbacks.onFontSizeChanged()
            guard !applyingSharedPreferences else { return }
            defaults.set(Double(fontSize), forKey: "fontSize")
            NotificationCenter.default.post(name: Self.localInteractionPreferencesDidChange, object: defaults)
        }
    }

    @Published var colorScheme: WorkspaceColorScheme {
        didSet {
            guard colorScheme != oldValue else { return }
            if colorScheme == .auto { callbacks.onColorSchemeAutoSelected() }
            guard !applyingSharedPreferences else { return }
            defaults.set(colorScheme.rawValue, forKey: "colorScheme")
            NotificationCenter.default.post(name: Self.localInteractionPreferencesDidChange, object: defaults)
        }
    }

    @Published var inactivePaneFade: InactivePaneFade {
        didSet {
            guard inactivePaneFade != oldValue, !applyingSharedPreferences else { return }
            defaults.set(inactivePaneFade.rawValue, forKey: "inactivePaneFade")
            NotificationCenter.default.post(name: Self.localInteractionPreferencesDidChange, object: defaults)
        }
    }

    @Published var fadeInactiveWindows: Bool {
        didSet {
            guard fadeInactiveWindows != oldValue, !applyingSharedPreferences else { return }
            defaults.set(fadeInactiveWindows, forKey: "fadeInactiveWindows")
            NotificationCenter.default.post(name: Self.localInteractionPreferencesDidChange, object: defaults)
        }
    }

    @Published var animationStyle: WorkspaceAnimationStyle {
        didSet {
            guard animationStyle != oldValue, !applyingSharedPreferences else { return }
            defaults.set(animationStyle.rawValue, forKey: "animationStyle")
            NotificationCenter.default.post(name: Self.localInteractionPreferencesDidChange, object: defaults)
        }
    }

    @Published var paneStyle: WorkspacePaneStyle {
        didSet {
            guard paneStyle != oldValue else { return }
            callbacks.onPaneStyleChanged()
            guard !applyingSharedPreferences else { return }
            defaults.set(paneStyle.rawValue, forKey: "paneStyle")
            NotificationCenter.default.post(name: Self.localInteractionPreferencesDidChange, object: defaults)
        }
    }

    @Published var showsPaneHeaders: Bool {
        didSet {
            guard showsPaneHeaders != oldValue else { return }
            callbacks.onShowsPaneHeadersChanged()
            guard !applyingSharedPreferences else { return }
            defaults.set(showsPaneHeaders, forKey: "showsPaneHeaders")
            NotificationCenter.default.post(name: Self.localInteractionPreferencesDidChange, object: defaults)
        }
    }

    @Published var tabStyle: WorkspaceTabStyle {
        didSet {
            guard tabStyle != oldValue else { return }
            if tabStyle.isSidebar {
                lastSidebarStyle = tabStyle
            } else {
                sidebarVisible = true
            }
            callbacks.onTabStyleChanged()
            guard !applyingSharedPreferences else { return }
            defaults.set(tabStyle.rawValue, forKey: "tabStyle")
            if tabStyle.isSidebar {
                defaults.set(tabStyle.rawValue, forKey: "lastSidebarStyle")
            }
            NotificationCenter.default.post(name: Self.localInteractionPreferencesDidChange, object: defaults)
        }
    }

    private(set) var lastSidebarStyle: WorkspaceTabStyle

    @Published var sidebarVisible: Bool {
        didSet {
            guard sidebarVisible != oldValue else { return }
            defaults.set(sidebarVisible, forKey: "sidebarVisible")
            callbacks.onSidebarVisibleChanged()
        }
    }

    @Published var sidebarWidth: CGFloat

    @Published var improveTextContrast: Bool {
        didSet {
            guard improveTextContrast != oldValue, !applyingSharedPreferences else { return }
            defaults.set(improveTextContrast, forKey: "improveTextContrast")
            NotificationCenter.default.post(name: Self.localInteractionPreferencesDidChange, object: defaults)
        }
    }

    @Published var autobalanceSplits: Bool {
        didSet {
            guard autobalanceSplits != oldValue, !applyingSharedPreferences else { return }
            defaults.set(autobalanceSplits, forKey: "autobalanceSplits")
            NotificationCenter.default.post(name: Self.localInteractionPreferencesDidChange, object: defaults)
        }
    }

    @Published var bouncesTabIcons: Bool {
        didSet {
            guard bouncesTabIcons != oldValue, !applyingSharedPreferences else { return }
            defaults.set(bouncesTabIcons, forKey: "bouncesTabIcons")
            NotificationCenter.default.post(name: Self.localInteractionPreferencesDidChange, object: defaults)
        }
    }

    /// Build 1853 "Sidebar text size": nil follows the system Sidebar icon size.
    @Published var sidebarTextPointSize: Double? {
        didSet {
            guard sidebarTextPointSize != oldValue, !applyingSharedPreferences else { return }
            if let sidebarTextPointSize { defaults.set(sidebarTextPointSize, forKey: "sidebarTextPointSize") }
            else { defaults.removeObject(forKey: "sidebarTextPointSize") }
            NotificationCenter.default.post(name: Self.localInteractionPreferencesDidChange, object: defaults)
        }
    }

    @Published var preservesWindowWidthOnSidebarToggle: Bool {
        didSet {
            guard preservesWindowWidthOnSidebarToggle != oldValue, !applyingSharedPreferences else { return }
            defaults.set(preservesWindowWidthOnSidebarToggle, forKey: "preservesWindowWidthOnSidebarToggle")
            NotificationCenter.default.post(name: Self.localInteractionPreferencesDidChange, object: defaults)
        }
    }

    @Published var sidebarSwipeMode: SidebarSwipeMode {
        didSet {
            guard sidebarSwipeMode != oldValue else { return }
            callbacks.onSidebarSwipeModeChanged()
            guard !applyingSharedPreferences else { return }
            defaults.set(sidebarSwipeMode.rawValue, forKey: "sidebarSwipeMode")
            NotificationCenter.default.post(name: Self.localInteractionPreferencesDidChange, object: defaults)
        }
    }

    @Published var appIcon: AppIconChoice {
        didSet {
            guard appIcon != oldValue, !applyingSharedPreferences else { return }
            defaults.set(appIcon.rawValue, forKey: "appIcon")
            NotificationCenter.default.post(name: Self.localInteractionPreferencesDidChange, object: defaults)
        }
    }

    @Published var appIconVisibility: AppIconVisibility {
        didSet {
            guard appIconVisibility != oldValue, !applyingSharedPreferences else { return }
            defaults.set(appIconVisibility.rawValue, forKey: "appIconVisibility")
            NotificationCenter.default.post(name: Self.localInteractionPreferencesDidChange, object: defaults)
        }
    }

    @Published var shellIconTheme: ShellIconTheme {
        didSet {
            guard shellIconTheme != oldValue else { return }
            ShellIconTheme.current = shellIconTheme
            guard !applyingSharedPreferences else { return }
            defaults.set(shellIconTheme.rawValue, forKey: "shellIconTheme")
            NotificationCenter.default.post(name: Self.localInteractionPreferencesDidChange, object: defaults)
        }
    }

    /// Reflow text on each frame a pane changes size (Build 1758 Terminal › Resizing).
    @Published var smoothTerminalResizing: Bool {
        didSet {
            guard smoothTerminalResizing != oldValue, !applyingSharedPreferences else { return }
            defaults.set(smoothTerminalResizing, forKey: "smoothTerminalResizing")
            NotificationCenter.default.post(name: Self.localInteractionPreferencesDidChange, object: defaults)
        }
    }

    /// Metal cursor trail shader overlay toggle (Build 2061 Terminal › Cursor).
    @Published var cursorShadersEnabled: Bool {
        didSet {
            guard cursorShadersEnabled != oldValue, !applyingSharedPreferences, !isClosed else { return }
            defaults.set(cursorShadersEnabled, forKey: "cursorShadersEnabled")
            NotificationCenter.default.post(name: Self.localInteractionPreferencesDidChange, object: defaults)
        }
    }

    /// Selected Metal cursor trail shader (Build 2061 Terminal › Cursor).
    @Published var cursorShader: CursorShaderChoice {
        didSet {
            guard cursorShader != oldValue, !applyingSharedPreferences, !isClosed else { return }
            defaults.set(cursorShader.rawValue, forKey: "cursorShader")
            NotificationCenter.default.post(name: Self.localInteractionPreferencesDidChange, object: defaults)
        }
    }

    /// How aggressively Fugue checks, downloads, and installs app updates (Build 2061).
    @Published var updateAutomation: AppUpdateAutomation {
        didSet {
            guard updateAutomation != oldValue else { return }
            let next = updateAutomation
            Task { @MainActor in
                if FugueAppUpdater.shared.automation != next {
                    FugueAppUpdater.shared.automation = next
                }
            }
            guard !applyingSharedPreferences, !isClosed else { return }
            defaults.set(updateAutomation.rawValue, forKey: FugueAppUpdater.automationDefaultsKey)
            NotificationCenter.default.post(name: Self.localInteractionPreferencesDidChange, object: defaults)
        }
    }

    /// Settings › Interface › Language. Stored once per Mac; the interface switches at once.
    @Published var language: AppLanguage {
        didSet {
            guard language != oldValue else { return }
            Localization.shared.set(language)
            guard !applyingSharedPreferences else { return }
            defaults.set(language.rawValue, forKey: AppLanguage.defaultsKey)
            NotificationCenter.default.post(name: Self.localInteractionPreferencesDidChange, object: defaults)
        }
    }

    @Published var showWindowOnLaunch: Bool {
        didSet {
            guard showWindowOnLaunch != oldValue, !applyingSharedPreferences else { return }
            defaults.set(showWindowOnLaunch, forKey: "showWindowOnLaunch")
            NotificationCenter.default.post(name: Self.localInteractionPreferencesDidChange, object: defaults)
        }
    }

    @Published var keepRunningAfterLastWindowClosed: Bool {
        didSet {
            guard keepRunningAfterLastWindowClosed != oldValue, !applyingSharedPreferences else { return }
            defaults.set(keepRunningAfterLastWindowClosed, forKey: Self.keepRunningAfterLastWindowClosedKey)
            NotificationCenter.default.post(name: Self.localInteractionPreferencesDidChange, object: defaults)
        }
    }

    @Published var resetTabNameOnSessionClear: Bool {
        didSet {
            guard resetTabNameOnSessionClear != oldValue, !applyingSharedPreferences else { return }
            SessionClearTabNamingPreference.setEnabled(resetTabNameOnSessionClear, defaults: defaults)
            NotificationCenter.default.post(name: Self.localInteractionPreferencesDidChange, object: defaults)
        }
    }

    @Published var sessionClearTabNameTemplate: String {
        didSet {
            guard sessionClearTabNameTemplate != oldValue else { return }
            if !applyingSharedPreferences {
                SessionClearTabNamingPreference.setTemplate(sessionClearTabNameTemplate, defaults: defaults)
                NotificationCenter.default.post(name: Self.localInteractionPreferencesDidChange, object: defaults)
            }
            callbacks.onSessionClearTabNameTemplateChanged()
        }
    }

    @Published var pastesOnMiddleClick: Bool {
        didSet {
            guard pastesOnMiddleClick != oldValue, !applyingSharedPreferences else { return }
            defaults.set(pastesOnMiddleClick, forKey: "pastesOnMiddleClick")
            NotificationCenter.default.post(name: Self.localInteractionPreferencesDidChange, object: defaults)
        }
    }

    @Published var confirmUnsafePaste: Bool {
        didSet {
            guard confirmUnsafePaste != oldValue, !applyingSharedPreferences else { return }
            defaults.set(confirmUnsafePaste, forKey: "confirmUnsafePaste")
            NotificationCenter.default.post(name: Self.localInteractionPreferencesDidChange, object: defaults)
        }
    }

    @Published var pinnedPaletteCommandIDs: [String] {
        didSet {
            guard pinnedPaletteCommandIDs != oldValue, !applyingSharedPreferences else { return }
            defaults.set(pinnedPaletteCommandIDs, forKey: "pinnedPaletteCommands")
            NotificationCenter.default.post(name: Self.localInteractionPreferencesDidChange, object: defaults)
        }
    }

    // MARK: - Initialization & Lifecycle

    init(defaults: UserDefaults = .app) {
        self.defaults = defaults
        let legacyDeveloper = DeveloperPreferences.load(defaults)
        self.developerValue = legacyDeveloper
        self.agentRelayPreferencesValue = AgentRelayPreferences.load(defaults)
        self.notificationValue = NotificationPreferences.load(defaults)
        self.typographyValue = TerminalTypography.load(defaults)
        self.selectionValue = TerminalSelectionPreferences.load(defaults)
        self.localPreferencesValue = WorkspaceLocalPreferences.load(defaults)
        self.chromeButtonValue = ChromeButtonPreferences.load(defaults)
        self.paneBehaviorValue = PaneBehaviorPreferences.load(defaults)
        self.terminalBehaviorValue = TerminalBehaviorPreferences.load(defaults)
        self.terminalInputValue = TerminalInputPreferences.load(defaults)
        self.terminalPaddingValue = TerminalPaddingPreferences.load(defaults)
        self.terminalColorValue = TerminalColorPreferences.load(defaults)
        self.terminalSessionValue = TerminalSessionPreferences.load(defaults)
        self.tabIconValue = TabIconPreferences.load(defaults)
        self.themePreferencesValue = WorkspaceThemePreferences.load(defaults)
        self.interfaceValue = WorkspaceInterfaceAppearance.load(defaults)

        let savedSize = defaults.double(forKey: "fontSize")
        self.fontSize = savedSize.isFinite && Self.fontSizeRange.contains(savedSize) ? CGFloat(savedSize) : 12

        if let value = defaults.string(forKey: "colorScheme") {
            self.colorScheme = WorkspaceColorScheme(rawValue: value) ?? .auto
        } else if defaults.object(forKey: "dark") != nil {
            self.colorScheme = defaults.bool(forKey: "dark") ? .dark : .light
        } else {
            self.colorScheme = .auto
        }

        self.inactivePaneFade = defaults.string(forKey: "inactivePaneFade").flatMap(InactivePaneFade.init(rawValue:)) ?? .surfaceAndContent
        self.fadeInactiveWindows = defaults.object(forKey: "fadeInactiveWindows") == nil || defaults.bool(forKey: "fadeInactiveWindows")
        self.autobalanceSplits = defaults.object(forKey: "autobalanceSplits") == nil || defaults.bool(forKey: "autobalanceSplits")
        self.animationStyle = defaults.string(forKey: "animationStyle").flatMap(WorkspaceAnimationStyle.init(rawValue:)) ?? .snappy
        self.paneStyle = defaults.string(forKey: "paneStyle").flatMap(WorkspacePaneStyle.init(rawValue:)) ?? .comfortable
        self.showsPaneHeaders = defaults.object(forKey: "showsPaneHeaders") == nil || defaults.bool(forKey: "showsPaneHeaders")
        let savedTabStyle = defaults.string(forKey: "tabStyle").flatMap(WorkspaceTabStyle.init(rawValue:)) ?? .above
        self.tabStyle = savedTabStyle
        self.sidebarVisible = defaults.object(forKey: "sidebarVisible") == nil || defaults.bool(forKey: "sidebarVisible")
        self.sidebarWidth = defaults.object(forKey: "sidebarWidth").map { _ in TabSidebarGeometry.normalizedWidth(CGFloat(defaults.double(forKey: "sidebarWidth"))) } ?? TabSidebarGeometry.width
        let savedSidebar = defaults.string(forKey: "lastSidebarStyle").flatMap(WorkspaceTabStyle.init(rawValue:)) ?? .left
        self.lastSidebarStyle = savedTabStyle.isSidebar ? savedTabStyle : savedSidebar.isSidebar ? savedSidebar : .left
        self.improveTextContrast = defaults.object(forKey: "improveTextContrast") as? Bool ?? true
        self.bouncesTabIcons = defaults.object(forKey: "bouncesTabIcons") as? Bool ?? true
        self.preservesWindowWidthOnSidebarToggle = defaults.object(forKey: "preservesWindowWidthOnSidebarToggle") as? Bool ?? true
        self.sidebarTextPointSize = (defaults.object(forKey: "sidebarTextPointSize") as? NSNumber)?.doubleValue
        self.sidebarSwipeMode = defaults.string(forKey: "sidebarSwipeMode").flatMap(SidebarSwipeMode.init(rawValue:)) ?? .swipe
        self.showWindowOnLaunch = defaults.object(forKey: "showWindowOnLaunch") as? Bool ?? true
        self.keepRunningAfterLastWindowClosed = Self.keepRunningAfterLastWindowClosed(in: defaults)
        self.resetTabNameOnSessionClear = SessionClearTabNamingPreference.isEnabled(defaults)
        self.sessionClearTabNameTemplate = SessionClearTabNamingPreference.rawTemplate(defaults)
        let savedLanguage = defaults.string(forKey: AppLanguage.defaultsKey).flatMap(AppLanguage.init(rawValue:)) ?? .system
        self.language = savedLanguage
        self.appIcon = defaults.string(forKey: "appIcon").flatMap(AppIconChoice.init(rawValue:)) ?? .dynamic
        self.appIconVisibility = defaults.string(forKey: "appIconVisibility").flatMap(AppIconVisibility.init(rawValue:)) ?? .dockAndMenuBar
        self.shellIconTheme = defaults.string(forKey: "shellIconTheme").flatMap(ShellIconTheme.init(rawValue:)) ?? .standard
        self.smoothTerminalResizing = defaults.object(forKey: "smoothTerminalResizing") as? Bool ?? true
        if defaults.object(forKey: "cursorShadersEnabled") != nil {
            self.cursorShadersEnabled = defaults.bool(forKey: "cursorShadersEnabled")
        } else if legacyDeveloper.enabled && legacyDeveloper.cursorShadersEnabled {
            // Migrate once from legacy Developer › Experimental so turning off Developer Mode keeps cursor shaders active.
            self.cursorShadersEnabled = true
            defaults.set(true, forKey: "cursorShadersEnabled")
        } else {
            self.cursorShadersEnabled = false
        }
        if let savedShader = defaults.string(forKey: "cursorShader"),
           let choice = CursorShaderChoice(rawValue: savedShader) {
            self.cursorShader = choice
        } else if legacyDeveloper.enabled && legacyDeveloper.cursorShadersEnabled {
            self.cursorShader = legacyDeveloper.cursorShader
            defaults.set(legacyDeveloper.cursorShader.rawValue, forKey: "cursorShader")
        } else {
            self.cursorShader = .comet
        }
        self.pastesOnMiddleClick = defaults.object(forKey: "pastesOnMiddleClick") as? Bool ?? true
        self.updateAutomation = defaults.string(forKey: FugueAppUpdater.automationDefaultsKey)
            .flatMap(AppUpdateAutomation.init(rawValue:)) ?? .download
        self.confirmUnsafePaste = defaults.object(forKey: "confirmUnsafePaste") as? Bool ?? true
        self.pinnedPaletteCommandIDs = (defaults.array(forKey: "pinnedPaletteCommands") as? [String]) ?? []

        Localization.shared.set(savedLanguage)
        refreshShellIconPalettes()
        startObservations()
    }

    func close() {
        isClosed = true
        preferenceObservations.removeAll()
        localInteractionObservation = nil
    }

    // MARK: - Generic CodablePreference Persistence & Observation

    @discardableResult
    private func updatePreference<P: CodablePreference>(
        _ keyPath: ReferenceWritableKeyPath<WorkspacePreferencesStore, P>,
        to newValue: P,
        beforeNotify: (_ old: P, _ new: P) -> Void = { _, _ in }
    ) -> Bool {
        guard !isClosed, newValue.isValidPreference else { return false }
        let normalized = newValue.normalizedPreference()
        let old = self[keyPath: keyPath]
        guard normalized != old, normalized.savePreference(to: defaults, notify: false) else { return false }
        // Commit immediately before `beforeNotify` and synchronous `didChange` observers run.
        self[keyPath: keyPath] = normalized
        beforeNotify(old, normalized)
        NotificationCenter.default.post(name: P.didChange, object: defaults)
        return true
    }

    private func observePreference<P: CodablePreference>(
        _ keyPath: ReferenceWritableKeyPath<WorkspacePreferencesStore, P>,
        onApply: @escaping (_ store: WorkspacePreferencesStore, _ old: P, _ new: P) -> Void = { _, _, _ in }
    ) {
        P.observe(in: defaults) { [weak self] next in
            guard let self, !self.isClosed else { return }
            let old = self[keyPath: keyPath]
            guard next != old else { return }
            self[keyPath: keyPath] = next
            onApply(self, old, next)
        }.store(in: &preferenceObservations)
    }

    private func startObservations() {
        localInteractionObservation = NotificationCenter.default.publisher(for: Self.localInteractionPreferencesDidChange, object: defaults)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, !self.isClosed else { return }
                self.applyingSharedPreferences = true
                defer { self.applyingSharedPreferences = false }
                let savedSize = self.defaults.double(forKey: "fontSize")
                let nextFontSize: CGFloat = savedSize.isFinite && Self.fontSizeRange.contains(savedSize) ? CGFloat(savedSize) : 12
                if nextFontSize != self.fontSize { self.fontSize = nextFontSize }
                let nextColorScheme: WorkspaceColorScheme
                if let value = self.defaults.string(forKey: "colorScheme") {
                    nextColorScheme = WorkspaceColorScheme(rawValue: value) ?? .auto
                } else if self.defaults.object(forKey: "dark") != nil {
                    nextColorScheme = self.defaults.bool(forKey: "dark") ? .dark : .light
                } else {
                    nextColorScheme = .auto
                }
                if nextColorScheme != self.colorScheme { self.colorScheme = nextColorScheme }
                let nextInactiveFade = self.defaults.string(forKey: "inactivePaneFade").flatMap(InactivePaneFade.init(rawValue:)) ?? .surfaceAndContent
                if nextInactiveFade != self.inactivePaneFade { self.inactivePaneFade = nextInactiveFade }
                let nextFadeWindows = self.defaults.object(forKey: "fadeInactiveWindows") == nil || self.defaults.bool(forKey: "fadeInactiveWindows")
                if nextFadeWindows != self.fadeInactiveWindows { self.fadeInactiveWindows = nextFadeWindows }
                let nextAnimation = self.defaults.string(forKey: "animationStyle").flatMap(WorkspaceAnimationStyle.init(rawValue:)) ?? .snappy
                if nextAnimation != self.animationStyle { self.animationStyle = nextAnimation }
                let nextPaneStyle = self.defaults.string(forKey: "paneStyle").flatMap(WorkspacePaneStyle.init(rawValue:)) ?? .comfortable
                if nextPaneStyle != self.paneStyle { self.paneStyle = nextPaneStyle }
                let nextShowsHeaders = self.defaults.object(forKey: "showsPaneHeaders") == nil || self.defaults.bool(forKey: "showsPaneHeaders")
                if nextShowsHeaders != self.showsPaneHeaders { self.showsPaneHeaders = nextShowsHeaders }
                let nextTabStyle = self.defaults.string(forKey: "tabStyle").flatMap(WorkspaceTabStyle.init(rawValue:)) ?? .above
                if nextTabStyle != self.tabStyle { self.tabStyle = nextTabStyle }
                let nextContrast = self.defaults.object(forKey: "improveTextContrast") as? Bool ?? true
                if nextContrast != self.improveTextContrast { self.improveTextContrast = nextContrast }
                let nextAutobalance = self.defaults.object(forKey: "autobalanceSplits") == nil || self.defaults.bool(forKey: "autobalanceSplits")
                if nextAutobalance != self.autobalanceSplits { self.autobalanceSplits = nextAutobalance }
                let nextBounce = self.defaults.object(forKey: "bouncesTabIcons") as? Bool ?? true
                if nextBounce != self.bouncesTabIcons { self.bouncesTabIcons = nextBounce }
                let nextPreserve = self.defaults.object(forKey: "preservesWindowWidthOnSidebarToggle") as? Bool ?? true
                if nextPreserve != self.preservesWindowWidthOnSidebarToggle { self.preservesWindowWidthOnSidebarToggle = nextPreserve }
                let nextText = (self.defaults.object(forKey: "sidebarTextPointSize") as? NSNumber)?.doubleValue
                if nextText != self.sidebarTextPointSize { self.sidebarTextPointSize = nextText }
                let nextSwipe = self.defaults.string(forKey: "sidebarSwipeMode").flatMap(SidebarSwipeMode.init(rawValue:)) ?? .swipe
                if nextSwipe != self.sidebarSwipeMode { self.sidebarSwipeMode = nextSwipe }
                let nextLaunch = self.defaults.object(forKey: "showWindowOnLaunch") as? Bool ?? true
                if nextLaunch != self.showWindowOnLaunch { self.showWindowOnLaunch = nextLaunch }
                let nextKeepRunning = Self.keepRunningAfterLastWindowClosed(in: self.defaults)
                if nextKeepRunning != self.keepRunningAfterLastWindowClosed { self.keepRunningAfterLastWindowClosed = nextKeepRunning }
                let nextResetTabNameOnClear = SessionClearTabNamingPreference.isEnabled(self.defaults)
                if nextResetTabNameOnClear != self.resetTabNameOnSessionClear { self.resetTabNameOnSessionClear = nextResetTabNameOnClear }
                let nextClearTemplate = SessionClearTabNamingPreference.rawTemplate(self.defaults)
                if nextClearTemplate != self.sessionClearTabNameTemplate { self.sessionClearTabNameTemplate = nextClearTemplate }
                let nextLanguage = self.defaults.string(forKey: AppLanguage.defaultsKey).flatMap(AppLanguage.init(rawValue:)) ?? .system
                if nextLanguage != self.language { self.language = nextLanguage }
                let nextIcon = self.defaults.string(forKey: "appIcon").flatMap(AppIconChoice.init(rawValue:)) ?? .dynamic
                if nextIcon != self.appIcon { self.appIcon = nextIcon }
                let nextVisibility = self.defaults.string(forKey: "appIconVisibility").flatMap(AppIconVisibility.init(rawValue:)) ?? .dockAndMenuBar
                if nextVisibility != self.appIconVisibility { self.appIconVisibility = nextVisibility }
                let nextShell = self.defaults.string(forKey: "shellIconTheme").flatMap(ShellIconTheme.init(rawValue:)) ?? .standard
                if nextShell != self.shellIconTheme { self.shellIconTheme = nextShell }
                let nextResize = self.defaults.object(forKey: "smoothTerminalResizing") as? Bool ?? true
                if nextResize != self.smoothTerminalResizing { self.smoothTerminalResizing = nextResize }
                let nextCursorShaders = self.defaults.object(forKey: "cursorShadersEnabled") as? Bool ?? false
                if nextCursorShaders != self.cursorShadersEnabled { self.cursorShadersEnabled = nextCursorShaders }
                let nextCursorShader = self.defaults.string(forKey: "cursorShader").flatMap(CursorShaderChoice.init(rawValue:)) ?? .comet
                if nextCursorShader != self.cursorShader { self.cursorShader = nextCursorShader }
                let nextUpdateAuto = self.defaults.string(forKey: FugueAppUpdater.automationDefaultsKey)
                    .flatMap(AppUpdateAutomation.init(rawValue:)) ?? .download
                if nextUpdateAuto != self.updateAutomation { self.updateAutomation = nextUpdateAuto }
                let nextMiddle = self.defaults.object(forKey: "pastesOnMiddleClick") as? Bool ?? true
                if nextMiddle != self.pastesOnMiddleClick { self.pastesOnMiddleClick = nextMiddle }
                let nextUnsafe = self.defaults.object(forKey: "confirmUnsafePaste") as? Bool ?? true
                if nextUnsafe != self.confirmUnsafePaste { self.confirmUnsafePaste = nextUnsafe }
                let nextPinned = (self.defaults.array(forKey: "pinnedPaletteCommands") as? [String]) ?? []
                if nextPinned != self.pinnedPaletteCommandIDs { self.pinnedPaletteCommandIDs = nextPinned }
            }

        observePreference(\.paneBehaviorValue)
        observePreference(\.developerValue)
        observePreference(\.agentRelayPreferencesValue)
        observePreference(\.notificationValue) { store, _, value in
            store.callbacks.onNotificationsChanged(value)
        }
        observePreference(\.tabIconValue)
        observePreference(\.terminalSessionValue) { store, _, value in
            store.callbacks.onTerminalSessionChanged(value)
        }
        observePreference(\.terminalColorValue)
        observePreference(\.terminalPaddingValue)
        observePreference(\.terminalInputValue)
        observePreference(\.terminalBehaviorValue) { store, old, value in
            if value.applicationLinks != old.applicationLinks {
                store.callbacks.onApplicationLinksChanged()
            }
        }
        observePreference(\.localPreferencesValue) { store, old, value in
            if value.usesTrackpadGestures != old.usesTrackpadGestures {
                store.callbacks.onTrackpadGesturesChanged()
            }
            store.callbacks.onShowRecentPathsChanged(value.showRecentPaths)
        }
        observePreference(\.chromeButtonValue) { store, _, _ in
            store.callbacks.onChromeButtonsChanged()
        }
        observePreference(\.selectionValue)
        observePreference(\.typographyValue) { store, _, _ in
            store.callbacks.onTypographyChanged()
        }
        observePreference(\.interfaceValue) { store, _, _ in
            store.callbacks.onInterfaceAppearanceChanged()
        }
        observePreference(\.themePreferencesValue) { store, _, _ in
            store.callbacks.onThemePreferencesChanged()
        }
        NotificationCenter.default.publisher(for: SessionClearTabNamingPreference.didChange, object: defaults)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, !self.isClosed else { return }
                let nextEnabled = SessionClearTabNamingPreference.isEnabled(self.defaults)
                let nextTemplate = SessionClearTabNamingPreference.rawTemplate(self.defaults)
                if nextEnabled != self.resetTabNameOnSessionClear || nextTemplate != self.sessionClearTabNameTemplate {
                    self.applyingSharedPreferences = true
                    if nextEnabled != self.resetTabNameOnSessionClear {
                        self.resetTabNameOnSessionClear = nextEnabled
                    }
                    if nextTemplate != self.sessionClearTabNameTemplate {
                        self.sessionClearTabNameTemplate = nextTemplate
                    }
                    self.applyingSharedPreferences = false
                }
            }
            .store(in: &preferenceObservations)
    }

    // MARK: - Derived Preferences & Mutations

    var restoresSessionsOnLaunch: Bool {
        get { SessionRestore.isEnabled(defaults) }
        set {
            guard !isClosed, newValue != restoresSessionsOnLaunch else { return }
            objectWillChange.send()
            SessionRestore.setEnabled(newValue, defaults: defaults)
        }
    }

    var motionEnabled: Bool {
        animationStyle.allowsMotion(reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    var effectiveTextContrast: Bool {
        terminalColors.forceThemePalette || improveTextContrast
    }

    var sidebarTextSize: CGFloat {
        CGFloat(sidebarTextPointSize.map(SidebarTextSize.clamped) ?? SidebarTextSize.system())
    }

    func persistSidebarWidth() {
        if !isClosed {
            defaults.set(sidebarWidth, forKey: "sidebarWidth")
        }
    }

    func changeFont(_ delta: CGFloat) {
        fontSize = CGFloat(Self.fontSizeRange.clamp(Double(fontSize + delta)))
    }

    func toggleTabStyle() {
        guard !isClosed else { return }
        tabStyle = tabStyle.isSidebar ? .above : lastSidebarStyle
    }

    func isTabButtonVisible(_ button: WorkspaceTabBarButton) -> Bool {
        !chromeButtonValue.hiddenTabButtons.contains(button)
    }

    func toggleTabButton(_ button: WorkspaceTabBarButton) {
        guard !isClosed else { return }
        var next = chromeButtons
        if !next.hiddenTabButtons.insert(button).inserted {
            next.hiddenTabButtons.remove(button)
        }
        chromeButtons = next
    }

    func isPaneButtonVisible(_ button: WorkspacePaneHeaderButton) -> Bool {
        !chromeButtonValue.hiddenPaneButtons.contains(button)
    }

    func togglePaneButton(_ button: WorkspacePaneHeaderButton) {
        guard !isClosed else { return }
        var next = chromeButtons
        if !next.hiddenPaneButtons.insert(button).inserted {
            next.hiddenPaneButtons.remove(button)
        }
        chromeButtons = next
    }

    func isPaletteCommandPinned(_ id: String) -> Bool {
        pinnedPaletteCommandIDs.contains(id)
    }

    func togglePinnedPaletteCommand(_ id: String) {
        guard !isClosed, !id.isEmpty else { return }
        if let idx = pinnedPaletteCommandIDs.firstIndex(of: id) {
            pinnedPaletteCommandIDs.remove(at: idx)
        } else {
            pinnedPaletteCommandIDs.append(id)
        }
    }

    // MARK: - Theme Library & Selection

    var availableThemes: [WorkspaceTheme] { themePreferencesValue.themes }

    func paletteThemes(dark: Bool) -> [WorkspaceTheme] {
        let lead = ThemeDefaults.seedID(dark: dark)
        return availableThemes.filter { $0.appearance == (dark ? "dark" : "light") }.sorted {
            if ($0.id == lead) != ($1.id == lead) { return $0.id == lead }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    var customThemes: [WorkspaceTheme] { themePreferencesValue.customThemes }
    var importedThemes: [WorkspaceTheme] { customThemes.filter(\.isImported) }

    var themeSelection: WorkspaceThemeSelection {
        get { themePreferencesValue.selection }
        set {
            guard !isClosed else { return }
            var preferences = themePreferencesValue
            preferences.selection = newValue.normalized(themes: preferences.themes)
            setThemePreferences(preferences)
        }
    }

    func themeID(dark: Bool) -> String {
        dark ? themeSelection.dark : themeSelection.light
    }

    func theme(dark: Bool) -> WorkspaceTheme? {
        let id = themeID(dark: dark)
        let source = customThemes.first { $0.id == id } ?? WorkspaceThemes.theme(id)
        return source?.usingExtendedPalette(dark ? themeSelection.darkExtendedPalette : themeSelection.lightExtendedPalette)
    }

    func refreshShellIconPalettes() {
        for appearance in [false, true] {
            let colors = TerminalTheme(dark: appearance, theme: theme(dark: appearance)).colors
            ShellIconTheme.palettes[appearance] = .init(
                background: colors.background,
                foreground: colors.foreground,
                accent: colors.accentSolid,
                accentForeground: colors.accentOnSolid
            )
        }
    }

    private func setThemePreferences(_ value: WorkspaceThemePreferences) {
        // Persist selection and library together: observers never see a selected
        // custom ID before its colors exist in their own preferences scope.
        updatePreference(\.themePreferencesValue, to: value) { _, _ in
            callbacks.onThemePreferencesChanged()
        }
    }

    @discardableResult
    func commitImportedTheme(_ theme: WorkspaceTheme) throws -> WorkspaceTheme {
        guard !isClosed else { throw ThemeImportFailure(message: L("This workspace is closed.")) }
        var preferences = themePreferencesValue
        let selected = try preferences.insert(theme)
        setThemePreferences(preferences)
        return selected
    }

    func removeImportedTheme(_ id: String) {
        guard importedThemes.contains(where: { $0.id == id }) else { return }
        removeCustomTheme(id)
    }

    func removeCustomTheme(_ id: String) {
        guard !isClosed, customThemes.contains(where: { $0.id == id }) else { return }
        var preferences = themePreferencesValue
        preferences.customThemes.removeAll { $0.id == id }
        setThemePreferences(preferences.normalized())
    }

    func themeDraftValidation(_ draft: ThemeEditorDraft) -> String? {
        if isClosed { return L("This workspace is closed.") }
        let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { return L("Give your theme a name.") }
        if name.count > 255 || name.unicodeScalars.contains(where: { $0.value < 32 || (127...159).contains($0.value) }) {
            return L("Use a single-line theme name of at most 255 characters.")
        }
        if availableThemes.contains(where: { $0.id != draft.editingID && $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }) {
            return L("A theme with this name already exists.")
        }
        if let id = draft.editingID {
            guard let current = customThemes.first(where: { $0.id == id }), current == draft.original else {
                return L("This theme changed or was removed in another window. Reopen it before saving.")
            }
        }
        if !draft.theme.valid { return L("The theme contains an invalid color or palette.") }
        return nil
    }

    @discardableResult
    func saveThemeDraft(_ draft: ThemeEditorDraft) throws -> WorkspaceTheme {
        if let error = themeDraftValidation(draft) { throw ThemeImportFailure(message: error) }
        let record = draft.theme
        var value = themePreferencesValue
        if let id = draft.editingID, let index = value.customThemes.firstIndex(where: { $0.id == id }) {
            value.customThemes[index] = record
        } else {
            guard value.customThemes.count < 256 else {
                throw ThemeImportFailure(message: L("Remove a custom theme before adding another."))
            }
            value.customThemes.append(record)
        }
        value.selection = value.selection.normalized(themes: value.themes)
        if record.appearance == "dark" { value.selection.dark = record.id } else { value.selection.light = record.id }
        setThemePreferences(value)
        return record
    }
}

extension UserDefaults {
    /// Where a workspace keeps its settings unless it is given another store: the app's own
    /// defaults. Tests get a store emptied when the test process starts instead.
    static let app: UserDefaults = {
        guard NSClassFromString("XCTestCase") != nil, let store = UserDefaults(suiteName: "fugue-unit-tests") else { return .standard }
        store.removePersistentDomain(forName: "fugue-unit-tests")
        return store
    }()
}
