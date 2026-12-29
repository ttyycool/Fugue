import AppKit
import XCTest
@testable import Fugue
import FugueTestDefaults

final class WorkspaceLocalPreferencesTests: XCTestCase {
    override func setUp() {
        super.setUp(); _ = NSApplication.shared; NSApp.setActivationPolicy(.prohibited)
    }
    func testSourceDefaultsPersistenceSynchronizationAndClosedModelGuard() throws {
        struct Reference: Decodable { let defaults: WorkspaceLocalPreferences }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "reference-local-options-1696", withExtension: "json", subdirectory: "Fixtures"))
        XCTAssertEqual(try JSONDecoder().decode(Reference.self, from: Data(contentsOf: url)).defaults, .standard)
        let name = TestDefaults.name("fugue-local-" + UUID().uuidString), defaults = try XCTUnwrap(TestDefaults.suite(name))
        defer { defaults.removeTestSuite(named: name) }
        let a = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        let b = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { a.closeAll(); b.closeAll() }
        a.localPreferences.fillAvailableTabSpace = true
        a.localPreferences.matchProgramBackgrounds = false
        a.localPreferences.showRecentPaths = false
        RunLoop.main.run(until: Date().addingTimeInterval(0.04))
        XCTAssertEqual(b.localPreferences, a.localPreferences)
        XCTAssertEqual(WorkspaceLocalPreferences.load(defaults), a.localPreferences)
        let saved = defaults.data(forKey: "workspaceLocalPreferences")
        a.closeAll(); a.localPreferences.showRecentPaths = true
        XCTAssertEqual(defaults.data(forKey: "workspaceLocalPreferences"), saved)
        defaults.set(Data("{\"format\":\"unknown\"}".utf8), forKey: "workspaceLocalPreferences")
        XCTAssertEqual(WorkspaceLocalPreferences.load(defaults), .standard)
    }
    func testFillSpaceAndProgramChromeChangeWithoutReplacingTerminal() throws {
        let name = TestDefaults.name("fugue-local-" + UUID().uuidString), defaults = try XCTUnwrap(TestDefaults.suite(name))
        defer { defaults.removeTestSuite(named: name) }
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        defer { model.closeAll(); pane.close() }
        let engine = pane.engine
        pane.setProgramBackground(0x123456)
        XCTAssertEqual(model.chromeProgramBackground(for: pane), 0x123456)
        model.localPreferences.matchProgramBackgrounds = false
        XCTAssertNil(model.chromeProgramBackground(for: pane))
        XCTAssertEqual(pane.programBackground, 0x123456)
        XCTAssertEqual(pane.engine, engine)
        model.localPreferences.matchProgramBackgrounds = true
        XCTAssertEqual(model.chromeProgramBackground(for: pane), 0x123456)
        let viewport: CGFloat = 1000, count = 3
        let width = HorizontalTabGeometry.width(viewport: viewport, count: count, fillAvailableSpace: true)
        XCTAssertGreaterThan(width, PaneGeometry.tabWidth)
        XCTAssertEqual(width * CGFloat(count) + PaneGeometry.tabSpacing * CGFloat(count - 1) + HorizontalTabGeometry.documentInset * 2, viewport, accuracy: 0.001)
        XCTAssertEqual(HorizontalTabGeometry.width(viewport: viewport, count: count), PaneGeometry.tabWidth)
        XCTAssertEqual(HorizontalTabGeometry.width(viewport: 20, count: 3, fillAvailableSpace: true), HorizontalTabGeometry.minimumWidth)
        XCTAssertEqual(HorizontalTabGeometry.width(viewport: .nan, count: 0, fillAvailableSpace: true), 0)
    }

    func testSharedPreferenceChangesDoNotEchoNotificationsAcrossSessions() throws {
        let name = TestDefaults.name("fugue-echo-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(name))
        defer { defaults.removeTestSuite(named: name) }
        let models = (0..<5).map { _ in WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false) }
        defer { models.forEach { $0.closeAll() } }

        var localNotifications = 0
        var typographyNotifications = 0
        let localToken = NotificationCenter.default.addObserver(forName: WorkspaceModel.localInteractionPreferencesDidChange, object: defaults, queue: nil) { _ in
            localNotifications += 1
        }
        let typoToken = NotificationCenter.default.addObserver(forName: TerminalTypography.didChange, object: defaults, queue: nil) { _ in
            typographyNotifications += 1
        }
        defer {
            NotificationCenter.default.removeObserver(localToken)
            NotificationCenter.default.removeObserver(typoToken)
        }

        models[0].bouncesTabIcons = false
        models[0].appIcon = .bright
        models[0].pinnedPaletteCommandIDs = ["newTab"]
        var nextTypo = models[0].typography
        nextTypo.lineHeightAdjustment = 15
        models[0].typography = nextTypo

        RunLoop.main.run(until: Date().addingTimeInterval(0.08))

        for model in models {
            XCTAssertFalse(model.bouncesTabIcons)
            XCTAssertEqual(model.appIcon, .bright)
            XCTAssertEqual(model.pinnedPaletteCommandIDs, ["newTab"])
            XCTAssertEqual(model.typography.lineHeightAdjustment, 15)
        }
        XCTAssertEqual(localNotifications, 3, "other sessions applying shared interaction prefs must not echo notifications")
        XCTAssertEqual(typographyNotifications, 1, "other sessions applying shared typography must not echo notifications")
    }

    func testCloseAllCancelsAllPreferenceAndShortcutObservations() throws {
        let name = TestDefaults.name("fugue-close-obs-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(name))
        defer { defaults.removeTestSuite(named: name) }

        let a = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        let b = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { b.closeAll() }

        let controller = ShortcutController(menu: NSMenu(), defaults: defaults)
        a.shortcutController = controller

        var changesOnClosedModel = 0
        let sink = a.objectWillChange.sink { changesOnClosedModel += 1 }
        defer { sink.cancel() }

        a.closeAll()
        changesOnClosedModel = 0

        controller.objectWillChange.send()
        b.localPreferences.fillAvailableTabSpace.toggle()
        b.tabIcons.maximumIcons = 1
        b.terminalPadding.horizontal = 12
        b.terminalColors.useDisplayP3.toggle()
        b.terminalInput.smoothScrolling.toggle()
        b.terminalBehavior.cursor.forceStyle.toggle()
        b.terminalSession.preferGeneratedTitles.toggle()
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))

        XCTAssertEqual(changesOnClosedModel, 0, "closed WorkspaceModel must not receive shortcut or preference observer callbacks")
    }

    func testCodablePreferenceLoadSaveAndObserveRoundTrip() throws {
        let name = TestDefaults.name("fugue-codable-pref-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(name))
        defer { defaults.removeTestSuite(named: name) }

        var observed: [WorkspaceLocalPreferences] = []
        let sub = WorkspaceLocalPreferences.observe(in: defaults) { observed.append($0) }
        defer { sub.cancel() }

        var updated = WorkspaceLocalPreferences.standard
        updated.fillAvailableTabSpace = true
        updated.showRecentPaths = false
        updated.savePreference(to: defaults, notify: true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))

        XCTAssertEqual(WorkspaceLocalPreferences.loadPreference(from: defaults), updated)
        XCTAssertEqual(observed, [updated])

        defaults.set(Data("{not valid json".utf8), forKey: WorkspaceLocalPreferences.defaultsKey)
        XCTAssertEqual(WorkspaceLocalPreferences.loadPreference(from: defaults), .standard)
    }

    func testSidebarTextSizeCachesSystemDomainAndInvalidatesOnNotifications() {
        let savedProvider = SidebarTextSize.systemDomainProvider
        defer {
            SidebarTextSize.systemDomainProvider = savedProvider
            SidebarTextSize.invalidateSystemCache()
        }

        var readCount = 0
        var mode = 2
        SidebarTextSize.systemDomainProvider = {
            readCount += 1
            return ["NSTableViewDefaultSizeMode": mode]
        }
        SidebarTextSize.invalidateSystemCache()

        for _ in 0..<10 {
            XCTAssertEqual(SidebarTextSize.system(), 13)
        }
        XCTAssertEqual(readCount, 1, "repeated SidebarTextSize.system() reads must hit cache without repeated cfprefsd XPC")

        mode = 3
        NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: nil)
        XCTAssertEqual(SidebarTextSize.system(), 15)
        XCTAssertEqual(readCount, 2)

        mode = 1
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        XCTAssertEqual(SidebarTextSize.system(), 13)
        XCTAssertEqual(readCount, 3)
    }

    func testTerminalMetricsCachesRepeatedFontAndTypographyLookups() {
        TerminalMetrics.clearCache()
        let first = TerminalMetrics(fontSize: 13, backingScale: 2, typography: .standard)
        for _ in 0..<10 {
            let next = TerminalMetrics(fontSize: 13, backingScale: 2, typography: .standard)
            XCTAssertTrue(next.font === first.font)
            XCTAssertEqual(next.cell, first.cell)
        }
        XCTAssertEqual(TerminalMetrics.cacheMissCount, 1)

        var taller = TerminalTypography.standard
        taller.lineHeightAdjustment = 10
        let adjusted = TerminalMetrics(fontSize: 13, backingScale: 2, typography: taller)
        XCTAssertGreaterThan(adjusted.cell.height, first.cell.height)
        XCTAssertEqual(TerminalMetrics.cacheMissCount, 2)
    }

    func testSidebarTextSizeDoesNotCacheStaleValueAcrossMidReadInvalidation() {
        let savedProvider = SidebarTextSize.systemDomainProvider
        defer {
            SidebarTextSize.systemDomainProvider = savedProvider
            SidebarTextSize.invalidateSystemCache()
        }

        var readCount = 0
        SidebarTextSize.systemDomainProvider = {
            readCount += 1
            if readCount == 1 {
                SidebarTextSize.invalidateSystemCache()
                return ["NSTableViewDefaultSizeMode": 2]
            }
            return ["NSTableViewDefaultSizeMode": 3]
        }
        SidebarTextSize.invalidateSystemCache()

        XCTAssertEqual(SidebarTextSize.system(), 13)
        XCTAssertEqual(SidebarTextSize.system(), 15, "mid-read invalidation must prevent stale value from being cached")
        XCTAssertEqual(SidebarTextSize.system(), 15)
        XCTAssertEqual(readCount, 2)
    }

    func testSettingsPresenterShortCircuitCancelsPendingAsyncOpen() throws {
        let name = TestDefaults.name("fugue-settings-cancel-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(name))
        defer { defaults.removeTestSuite(named: name) }
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }

        let coordinator = WorkspaceSettingsPresenter.Coordinator()
        defer { coordinator.close(restoringFocus: false) }

        model.showSettings = true
        coordinator.update(model: model)
        model.showSettings = false
        coordinator.update(model: model)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        let opened = NSApp.windows.compactMap { $0 as? WorkspaceSettingsWindow }.first { $0.workspaceModel === model }
        XCTAssertNil(opened, "short-circuiting update when showSettings flips false must cancel queued async apply")
    }

    func testUpdatePreferenceCommitsPublishedValueBeforeSynchronousObserversAndSideEffects() throws {
        let name = TestDefaults.name("fugue-pref-sync-commit-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(name))
        defer { defaults.removeTestSuite(named: name) }
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }

        var observedDuringNotification: DeveloperPreferences?
        let token = NotificationCenter.default.addObserver(
            forName: DeveloperPreferences.didChange,
            object: defaults,
            queue: nil
        ) { _ in
            observedDuringNotification = model.developer
        }
        defer { NotificationCenter.default.removeObserver(token) }

        let updatedDeveloper = DeveloperPreferences(enabled: true, cursorShadersEnabled: true, cursorShader: .blaze)
        model.developer = updatedDeveloper
        XCTAssertEqual(
            observedDuringNotification,
            updatedDeveloper,
            "synchronous didChange observers must see the committed @Published value immediately"
        )

        var sessionPrefs = model.terminalSession
        sessionPrefs.preferGeneratedTitles.toggle()
        model.terminalSession = sessionPrefs
        for pane in model.panes.values {
            XCTAssertEqual(
                pane.preferGeneratedTitles,
                sessionPrefs.preferGeneratedTitles,
                "beforeNotify side effects must read the committed @Published value"
            )
        }
    }

    func testWorkspacePreferencesStorePersistenceSyncThemeDraftsAndClose() throws {
        let name = TestDefaults.name("fugue-pref-store-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(name))
        defer { defaults.removeTestSuite(named: name) }

        // Legacy `dark` key resolves into `WorkspaceColorScheme` on initial load.
        defaults.set(true, forKey: "dark")
        let storeA = WorkspacePreferencesStore(defaults: defaults)
        let storeB = WorkspacePreferencesStore(defaults: defaults)
        defer { storeA.close(); storeB.close() }

        XCTAssertEqual(storeA.colorScheme, .dark)
        XCTAssertEqual(storeA.fontSize, 12)
        storeA.changeFont(100)
        XCTAssertEqual(storeA.fontSize, CGFloat(WorkspacePreferencesStore.fontSizeRange.upperBound))
        storeA.changeFont(-200)
        XCTAssertEqual(storeA.fontSize, CGFloat(WorkspacePreferencesStore.fontSizeRange.lowerBound))

        // Tab/pane button visibility and pinned palette commands persist and sync across stores without echo.
        var localNotifs = 0
        let localToken = NotificationCenter.default.addObserver(
            forName: WorkspacePreferencesStore.localInteractionPreferencesDidChange,
            object: defaults,
            queue: nil
        ) { _ in localNotifs += 1 }
        defer { NotificationCenter.default.removeObserver(localToken) }

        var chromeCallbackCount = 0
        storeB.callbacks.onChromeButtonsChanged = { chromeCallbackCount += 1 }

        XCTAssertTrue(storeA.isTabButtonVisible(.newTab))
        storeA.toggleTabButton(.newTab)
        XCTAssertFalse(storeA.isTabButtonVisible(.newTab))
        storeA.togglePinnedPaletteCommand("cmd.split")
        XCTAssertTrue(storeA.isPaletteCommandPinned("cmd.split"))

        RunLoop.main.run(until: Date().addingTimeInterval(0.06))
        XCTAssertFalse(storeB.isTabButtonVisible(.newTab))
        XCTAssertTrue(storeB.isPaletteCommandPinned("cmd.split"))
        XCTAssertEqual(chromeCallbackCount, 1)
        XCTAssertEqual(localNotifs, 1, "storeB applying shared interaction prefs must not echo notification")

        // Theme draft validation, save, and removal work directly on WorkspacePreferencesStore.
        let baseTheme = try XCTUnwrap(storeA.availableThemes.first)
        var draft = ThemeEditorDraft(theme: baseTheme)
        draft.name = "   "
        XCTAssertNotNil(storeA.themeDraftValidation(draft))
        draft.name = "Wave2A Custom Store Theme"
        XCTAssertNil(storeA.themeDraftValidation(draft))
        let savedTheme = try storeA.saveThemeDraft(draft)
        XCTAssertTrue(storeA.customThemes.contains(where: { $0.id == savedTheme.id }))
        storeA.removeCustomTheme(savedTheme.id)
        XCTAssertFalse(storeA.customThemes.contains(where: { $0.id == savedTheme.id }))

        // Closing the store cancels observations and blocks further mutations.
        var closedChanges = 0
        let sink = storeA.objectWillChange.sink { closedChanges += 1 }
        defer { sink.cancel() }
        storeA.close()
        closedChanges = 0
        storeA.togglePinnedPaletteCommand("cmd.afterClose")
        storeB.togglePinnedPaletteCommand("cmd.fromB")
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(closedChanges, 0)
        XCTAssertFalse(storeA.isPaletteCommandPinned("cmd.afterClose"))
        XCTAssertFalse(storeA.isPaletteCommandPinned("cmd.fromB"))
    }

    func testWorkspaceSessionSplitTreeMutationsTransfersAndQueries() throws {
        let session = WorkspaceSession(initialDirectory: "/tmp", defaultWorkspaceName: "alpha-1")
        let pane1 = try TerminalPane(cwd: "/tmp", deferredStartup: true, launchCommand: nil)
        let pane2 = try TerminalPane(cwd: "/tmp", deferredStartup: true, launchCommand: nil)
        let pane3 = try TerminalPane(cwd: "/tmp", deferredStartup: true, launchCommand: nil)
        defer { session.closeAll() }

        session.registerPane(pane1)
        session.registerPane(pane2)
        session.registerPane(pane3)

        XCTAssertTrue(session.appendTab(pane: pane1, label: "Main", focus: true))
        let tab1ID = try XCTUnwrap(session.selectedTab)
        XCTAssertEqual(session.tabs.count, 1)
        XCTAssertEqual(session.focusedPane?.id, pane1.id)

        // Split with autobalance & resize pinning.
        XCTAssertTrue(session.insertSplitPane(direction: .right, anchor: pane1.id, added: pane2, tabIndex: 0, ratio: 0.5, rebalance: true, focus: true))
        XCTAssertEqual(session.focusedPane?.id, pane2.id)
        XCTAssertTrue(session.resizePane(pane2.id, direction: .right, amount: 10))
        XCTAssertEqual(session.resizedDividers.count, 1)
        session.balanceSplits()
        XCTAssertTrue(session.resizedDividers.isEmpty)

        // Zoom, swap, and naming validation.
        let zoomOn = try session.setZoom(pane: pane1.id, enabled: true)
        XCTAssertTrue(zoomOn.zoomed)
        XCTAssertEqual(session.zoomed, pane1.id)
        try session.swapPanes(pane1.id, pane2.id)
        XCTAssertNil(session.zoomed)
        XCTAssertEqual(session.tabs[0].layout.panes, [pane2.id, pane1.id])

        XCTAssertEqual(try session.setWorkspaceName("  custom-ws  "), "custom-ws")
        XCTAssertEqual(try session.setWorkspaceName("   "), "alpha-1")
        XCTAssertThrowsError(try session.setWorkspaceName("bad\nname"))

        // Second tab + cross-tab movePaneBeside + mute + detach/accept transfer.
        XCTAssertTrue(session.appendTab(pane: pane3, label: "Logs", focus: true))
        let tab2ID = try XCTUnwrap(session.selectedTab)
        session.setTabMuted(tab2ID, muted: true)
        XCTAssertTrue(session.paneIsMuted(pane3.id))
        XCTAssertTrue(session.sidebarTabMatchesFilter(session.tabs[1], query: "logs", activityOnly: false, notifications: .standard))
        XCTAssertFalse(session.sidebarTabMatchesFilter(session.tabs[1], query: "nonexistent", activityOnly: false, notifications: .standard))

        let targetSession = WorkspaceSession(initialDirectory: "/tmp", defaultWorkspaceName: "beta-1")
        defer { targetSession.closeAll() }
        let transfer = try XCTUnwrap(session.detachTabForMove(tab2ID))
        XCTAssertTrue(transfer.wasMuted)
        XCTAssertFalse(transfer.leftSessionEmpty)
        let movedFocus = targetSession.acceptMovedTab(transfer, at: nil, bindPane: { _ in })
        XCTAssertEqual(movedFocus?.id, pane3.id)
        XCTAssertTrue(targetSession.isTabMuted(tab2ID))
        XCTAssertEqual(session.tabs.map(\.id), [tab1ID])
    }
}
