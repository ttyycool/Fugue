import AppKit
import CTerminal
import XCTest
import FugueControlProtocol
@testable import Fugue
import FugueTestDefaults

final class SidebarTests: XCTestCase {
    override func setUp() {
        super.setUp(); _ = NSApplication.shared
        if ProcessInfo.processInfo.environment["FUGUE_BACKGROUND_FIXTURE"] == "1" { _ = NSApp.setActivationPolicy(.prohibited) }
    }
    override func tearDown() {
        let drained = expectation(description: "Sidebar fixture PTYs reaped")
        PTYShutdown.shared.whenFinished { drained.fulfill() }; wait(for: [drained], timeout: 5)
        super.tearDown()
    }
    func testSidebarCanvasMatchesIndependentInstalledReference() throws {
        struct Reference: Decodable {
            struct Sample: Decodable {
                struct Size: Decodable { let width, height: CGFloat }
                struct Rect: Decodable { let x, y, width, height: CGFloat; var rect: NSRect { NSRect(x: x, y: y, width: width, height: height) } }
                let paneStyle, tabStyle: String; let window: Size; let terminalBodies: [Rect]
            }
            struct Resize: Decodable {
                struct ToolbarCase: Decodable { let paneStyle, tabStyle, mode: String; let width: CGFloat }
                let minimumWidth, maximumWidth: CGFloat
                let toolbarCases: [ToolbarCase]
            }
            let sidebarWidth, rowHeight, rowInset: CGFloat; let cases: [Sample]; let resize: Resize
        }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "reference-sidebar-layout", withExtension: "json", subdirectory: "Fixtures"))
        let reference = try JSONDecoder().decode(Reference.self, from: Data(contentsOf: url))
        XCTAssertEqual(TabSidebarGeometry.width, reference.sidebarWidth)
        XCTAssertEqual(TabSidebarGeometry.widthRange, reference.resize.minimumWidth...reference.resize.maximumWidth)
        for sample in reference.resize.toolbarCases {
            let side = try XCTUnwrap(WorkspaceTabStyle(rawValue: sample.tabStyle))
            let density = try XCTUnwrap(WorkspacePaneStyle(rawValue: sample.paneStyle))
            XCTAssertEqual(TabSidebarGeometry.toolbarMode(width: sample.width, side: side, style: density).rawValue, sample.mode,
                "Reference app toolbar at \(sample.paneStyle) \(sample.tabStyle) \(sample.width)")
        }
        XCTAssertEqual(TabSidebarGeometry.rowHeight, reference.rowHeight)
        XCTAssertEqual(TabSidebarGeometry.rowInset, reference.rowInset)
        let layout = PaneLayout.split(UUID(), .columns, 0.5, .terminal(UUID()), .terminal(UUID()))
        for sample in reference.cases {
            let density = try XCTUnwrap(WorkspacePaneStyle(rawValue: sample.paneStyle)), style = try XCTUnwrap(WorkspaceTabStyle(rawValue: sample.tabStyle))
            let bounds = PaneGeometry.layoutBounds(contentSize: NSSize(width: sample.window.width, height: sample.window.height), paneStyle: density, tabStyle: style)
            let frames = layout.frames(in: bounds, leafMinimum: PaneGeometry.minimum(fontSize: 12), gutter: density.geometry.gutter)
            let bodies = frames.map { NSRect(x: $0.rect.minX, y: $0.rect.minY + 36, width: $0.rect.width, height: $0.rect.height - 36) }
            XCTAssertEqual(bodies, sample.terminalBodies.map(\.rect), sample.tabStyle + sample.paneStyle)
        }
        XCTAssertEqual(WorkspaceThemeRoles.defaults(dark: false).windowSurface, 0xf1eef5)
        XCTAssertEqual(WorkspaceThemeRoles.defaults(dark: false).selectedTabSurface, 0xfaf8fd)
        XCTAssertEqual(WorkspaceThemeRoles.defaults(dark: true).windowSurface, 0x090d13)
        XCTAssertEqual(WorkspaceThemeRoles.defaults(dark: true).selectedTabSurface, 0x2d3035)
    }
    func testSidebarPreferencesVisibilityAndStaleAdmissionRemainWindowLocal() throws {
        _ = NSApplication.shared
        let suite = TestDefaults.name("fugue-sidebar-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removeTestSuite(named: suite) }
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        XCTAssertEqual(model.tabStyle, .above)
        model.tabStyle = .right
        let revision = model.paneGeometryRevision
        XCTAssertTrue(model.tabControlsAdmitted(style: .right, revision: revision))
        model.sidebarGroupCollapsed = true
        XCTAssertFalse(model.tabControlsAdmitted(style: .right, revision: revision))
        model.sidebarGroupCollapsed = false
        XCTAssertFalse(model.tabControlsAdmitted(style: .right, revision: revision))
        model.toggleSidebar(); XCTAssertFalse(model.sidebarVisible); XCTAssertEqual(model.tabStyle, .right)
        model.tabStyle = .left; XCTAssertFalse(model.sidebarVisible)
        model.toggleTabStyle(); XCTAssertEqual(model.tabStyle, .above); XCTAssertTrue(model.sidebarVisible)
        model.toggleTabStyle(); XCTAssertEqual(model.tabStyle, .left)
        let reopened = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { reopened.closeAll() }
        XCTAssertEqual(reopened.tabStyle, .left)
        defaults.set("future-style", forKey: "tabStyle")
        let fallback = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { fallback.closeAll() }
        XCTAssertEqual(fallback.tabStyle, .above)
        model.closeAll(); model.toggleTabStyle(); XCTAssertEqual(model.tabStyle, .left)
        XCTAssertTrue(model.panes.isEmpty)
    }
    func testTitlebarChromeReservesOnlyIntersectingPaneHeaders() throws {
        let suite = TestDefaults.name("fugue-sidebar-insets-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removeTestSuite(named: suite) }
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        model.tabStyle = .right
        let right = NSRect(x: 8, y: 8, width: 1032, height: 784)
        XCTAssertEqual(model.headerChromeInsets(for: right, floating: false), PaneHeaderChromeInsets(leading: 76, trailing: 0))
        model.tabStyle = .left
        XCTAssertEqual(model.headerChromeInsets(for: right.offsetBy(dx: 232, dy: 0), floating: false).leading, 0)
        model.sidebarVisible = false
        let full = NSRect(x: 8, y: 8, width: 1264, height: 784)
        XCTAssertEqual(model.headerChromeInsets(for: full, floating: false).leading, 116)
        model.tabStyle = .right
        XCTAssertEqual(model.headerChromeInsets(for: full, floating: false), PaneHeaderChromeInsets(leading: 76, trailing: 34))
        XCTAssertEqual(model.headerChromeInsets(for: full.offsetBy(dx: 0, dy: 400), floating: false), PaneHeaderChromeInsets())
    }
    func testSidebarWidthPersistenceAndSharedGeometry() throws {
        let suite = TestDefaults.name("fugue-sidebar-width-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removeTestSuite(named: suite) }
        defaults.set(340, forKey: "sidebarWidth"); defaults.set("left", forKey: "tabStyle")
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        XCTAssertEqual(model.sidebarWidth, 340)
        XCTAssertEqual(model.layoutBounds().minX, 340)
        model.tabStyle = .right
        XCTAssertEqual(model.layoutBounds().maxX, 940)
        XCTAssertTrue(model.resizeSidebar(to: 90)); XCTAssertEqual(model.sidebarWidth, 167)
        XCTAssertTrue(model.resizeSidebar(to: 900)); XCTAssertEqual(model.sidebarWidth, 480)
        XCTAssertFalse(model.resizeSidebar(to: .nan)); XCTAssertEqual(model.sidebarWidth, 480)
        model.sidebarVisible = false
        XCTAssertFalse(model.resizeSidebar(to: 240)); XCTAssertEqual(model.paneGeometry.sidebarWidth, 0)
        model.sidebarVisible = true; model.tabStyle = .above
        XCTAssertFalse(model.resizeSidebar(to: 240)); XCTAssertEqual(model.paneGeometry.sidebarWidth, 0)
        let reopened = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { reopened.closeAll() }
        XCTAssertEqual(reopened.sidebarWidth, 480)
        defaults.set(Double.infinity, forKey: "sidebarWidth")
        let invalid = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { invalid.closeAll() }
        XCTAssertEqual(invalid.sidebarWidth, 240)
    }

    func testNativeSidebarDragTracksAbsolutePointerAndRejectsStaleChrome() throws {
        _ = NSApplication.shared
        let suite = TestDefaults.name("fugue-sidebar-pointer-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removeTestSuite(named: suite) }
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; model.window = window
        defer { model.closeAll(); window.close() }
        let view = SidebarResizeView(model: model)
        window.contentView!.addSubview(view)
        func event(_ type: NSEvent.EventType, _ x: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: 300), modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        for side in [WorkspaceTabStyle.left, .right] {
            model.tabStyle = side
            func x(_ width: CGFloat) -> CGFloat { side == .left ? width : 1280 - width }
            view.mouseDown(with: try event(.leftMouseDown, x(240)))
            for width: CGFloat in [300, 900, 600, 450, 90, 160, 200] {
                view.mouseDragged(with: try event(.leftMouseDragged, x(width)))
                XCTAssertEqual(model.sidebarWidth, TabSidebarGeometry.normalizedWidth(width))
            }
            view.mouseUp(with: try event(.leftMouseUp, x(340)))
            XCTAssertEqual(model.sidebarWidth, 340); XCTAssertFalse(view.dragging)
            XCTAssertEqual(defaults.double(forKey: "sidebarWidth"), 340)
            view.mouseDown(with: try event(.leftMouseDown, x(340)))
            model.sidebarVisible = false
            view.mouseDragged(with: try event(.leftMouseDragged, x(400)))
            XCTAssertEqual(model.sidebarWidth, 340); XCTAssertFalse(view.dragging)
            model.sidebarVisible = true
            view.mouseDown(with: try event(.leftMouseDown, x(340)))
            model.showSettings = true
            view.mouseDragged(with: try event(.leftMouseDragged, x(400)))
            XCTAssertEqual(model.sidebarWidth, 340); XCTAssertFalse(view.dragging)
            model.showSettings = false
        }
    }

    func testSidebarResizePreservesWindowAndAdmittedSplitMinimum() throws {
        _ = NSApplication.shared
        let suite = TestDefaults.name("fugue-sidebar-minimum-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removeTestSuite(named: suite) }
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        model.newTab()
        model.tabStyle = .left
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; model.window = window
        defer { model.closeAll(); window.close() }
        model.split(.columns)
        let original = window.frame
        window.setContentSize(NSSize(width: 800, height: 800))
        let resized = window.frame
        XCTAssertTrue(model.resizeSidebar(to: 480))
        XCTAssertEqual(window.frame, resized)
        XCTAssertLessThan(model.sidebarWidth, 480)
        XCTAssertGreaterThanOrEqual(model.layoutBounds().width, model.currentTab!.layout.minimumSize(leaf: model.minimumPaneSize, gutter: model.paneGeometry.gutter).width)
        XCTAssertNotEqual(original, resized)
    }

    func testHostedSidebarDragKeepsNativePaneIdentityAndActualCanvasAligned() throws {
        let suite = TestDefaults.name("fugue-sidebar-hosted-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removeTestSuite(named: suite) }
        defaults.set("off", forKey: "animationStyle")
        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults)
        defer { window.close() }
        let model = window.model
        let root = try XCTUnwrap(window.contentView)
        func views<T: NSView>(_ type: T.Type, _ parent: NSView) -> [T] {
            (parent as? T).map { [$0] } ?? parent.subviews.flatMap { views(type, $0) }
        }
        func settle() { root.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.04)); root.layoutSubtreeIfNeeded() }
        settle()
        let original = views(TerminalView.self, root).map(ObjectIdentifier.init)
        XCTAssertEqual(original.count, 1)
        for density in [WorkspacePaneStyle.comfortable, .compact] {
            model.paneStyle = density
            for side in [WorkspaceTabStyle.left, .right] {
                model.tabStyle = side; settle()
                let handle = try XCTUnwrap(views(SidebarResizeView.self, root).first)
                func event(_ type: NSEvent.EventType, width: CGFloat) throws -> NSEvent {
                    let x = side == .left ? width : root.bounds.width - width
                    return try XCTUnwrap(NSEvent.mouseEvent(with: type, location: root.convert(NSPoint(x: x, y: 300), to: nil),
                        modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                        eventNumber: 1, clickCount: 1, pressure: 1))
                }
                handle.mouseDown(with: try event(.leftMouseDown, width: model.sidebarWidth))
                let frame = window.frame
                for width: CGFloat in [167, 220, 480, 340, 240] {
                    handle.mouseDragged(with: try event(.leftMouseDragged, width: width)); settle()
                    XCTAssertTrue(handle.dragging)
                    XCTAssertEqual(model.sidebarWidth, width)
                    XCTAssertEqual(window.frame, frame)
                    XCTAssertEqual(views(TerminalView.self, root).map(ObjectIdentifier.init), original)
                    let terminal = try XCTUnwrap(views(TerminalView.self, root).first)
                    let actual = root.convert(terminal.bounds, from: terminal)
                    let x = actual.minX, expected = model.layoutBounds()
                    XCTAssertEqual(x, expected.minX, accuracy: 0.5)
                    XCTAssertEqual(actual.width, expected.width, accuracy: 0.5)
                    let strip = try XCTUnwrap(views(NativeTabStripView.self, root).first(where: \.vertical))
                    XCTAssertEqual(strip.frame.width, width, accuracy: 0.5)
                    XCTAssertEqual(strip.host.frame.width, width, accuracy: 0.5)
                    if let path = ProcessInfo.processInfo.environment["FUGUE_SIDEBAR_CAPTURE_DIR"], width == 167 || width == 480 {
                        let directory = URL(fileURLWithPath: path)
                        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                        let bitmap = try XCTUnwrap(root.bitmapImageRepForCachingDisplay(in: root.bounds))
                        root.cacheDisplay(in: root.bounds, to: bitmap)
                        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to:
                            directory.appendingPathComponent(density.rawValue + "-" + side.rawValue + "-" + String(Int(width)) + ".png"))
                    }
                }
                handle.mouseUp(with: try event(.leftMouseUp, width: 240))
                XCTAssertFalse(handle.dragging)
            }
        }
    }

    func testLocalSidebarFilterMatchesMetadataAutoExpandsCollapsedGroupAndNavigates() throws {
        let suite = TestDefaults.name("fugue-sidebar-filter-model-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removeTestSuite(named: suite) }
        let home = FugueStateDirectory.effectiveHomeDirectoryURL().path
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        model.tabStyle = .left
        model.newTab(cwd: "/tmp")
        model.newTab(cwd: "/tmp")
        model.newTab(cwd: "/tmp")
        XCTAssertEqual(model.tabs.count, 3)

        let firstTab = model.tabs[0].id
        let secondTab = model.tabs[1].id
        let thirdTab = model.tabs[2].id
        model.tabs[2].label = "Release Notes"
        let firstPane = try XCTUnwrap(model.panes[model.tabs[0].focused])
        let secondPane = try XCTUnwrap(model.panes[model.tabs[1].focused])
        let thirdPane = try XCTUnwrap(model.panes[model.tabs[2].focused])
        firstPane.cwd = home + "/repos/alpha"
        secondPane.cwd = "/var/tmp/backend-api"
        thirdPane.cwd = "/opt/docs"
        firstPane.title = "editor-pane"
        secondPane.title = "uvicorn --reload"
        XCTAssertEqual(firstPane.programName, "zsh")

        // Abbreviated ~ path + program multi-token match
        model.setSidebarFilterQuery("~/repos/alpha zsh")
        XCTAssertTrue(model.isSidebarFiltering)
        XCTAssertTrue(model.sidebarFilterExpanded)
        XCTAssertEqual(model.sidebarDisplayedTabs.map(\.id), [firstTab])

        // Pane title match
        model.setSidebarFilterQuery("uvicorn")
        XCTAssertEqual(model.sidebarDisplayedTabs.map(\.id), [secondTab])

        // Custom tab label match
        model.setSidebarFilterQuery("release")
        XCTAssertEqual(model.sidebarDisplayedTabs.map(\.id), [thirdTab])

        // Collapsed group auto-expands during active filter and admits tab controls, then restores on clear
        model.setSidebarFilterQuery("")
        model.sidebarFilterExpanded = false
        model.sidebarGroupCollapsed = true
        XCTAssertTrue(model.effectiveSidebarGroupCollapsed)
        XCTAssertFalse(model.tabControlsAdmitted(style: .left, revision: model.paneGeometryRevision))

        model.setSidebarFilterQuery("backend")
        XCTAssertFalse(model.effectiveSidebarGroupCollapsed)
        XCTAssertTrue(model.tabControlsAdmitted(style: .left, revision: model.paneGeometryRevision))

        // Keyboard Up/Down selection stepping within matches & Return submission
        model.setSidebarFilterQuery("")
        model.sidebarGroupCollapsed = true
        model.tabs[0].label = "Service One"
        model.tabs[1].label = "Worker Two"
        model.tabs[2].label = "Service Three"
        model.selectTab(secondTab)
        model.setSidebarFilterQuery("service")
        XCTAssertEqual(model.sidebarDisplayedTabs.map(\.id), [firstTab, thirdTab])
        model.submitSidebarFilter()
        XCTAssertEqual(model.selectedTab, firstTab)
        XCTAssertTrue(model.isSidebarFiltering) // stays pinned while non-empty

        model.moveSidebarFilterSelection(1)
        XCTAssertEqual(model.selectedTab, thirdTab)
        model.moveSidebarFilterSelection(1)
        XCTAssertEqual(model.selectedTab, firstTab)

        // Two-stage Escape: first clears query while keeping expanded, second collapses and restores collapsed group
        model.cancelSidebarFilter()
        XCTAssertFalse(model.isSidebarFiltering)
        XCTAssertTrue(model.sidebarFilterExpanded)
        XCTAssertTrue(model.effectiveSidebarGroupCollapsed)
        model.cancelSidebarFilter()
        XCTAssertFalse(model.sidebarFilterExpanded)
    }

    func testHostedSidebarFooterAlignsFilterAndNewWindowControlsAndFiltersLive() throws {
        let suite = TestDefaults.name("fugue-sidebar-footer-hosted-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removeTestSuite(named: suite) }
        defaults.set("off", forKey: "animationStyle")
        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults)
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.close() }
        let model = window.model
        model.newTab(cwd: "/tmp")
        model.newTab(cwd: "/tmp")
        XCTAssertEqual(model.tabs.count, 3)
        model.tabs[0].label = "Gateway"
        model.tabs[1].label = "Frontend"
        model.tabs[2].label = "Database"
        let root = try XCTUnwrap(window.contentView)

        func settle() {
            root.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            root.layoutSubtreeIfNeeded()
        }
        func views<T: NSView>(_ type: T.Type, _ parent: NSView) -> [T] {
            (parent as? T).map { [$0] } ?? parent.subviews.flatMap { views(type, $0) }
        }

        for density in [WorkspacePaneStyle.comfortable, .compact] {
            model.paneStyle = density
            let edgeCenter: CGFloat = density == .compact ? 20 : 24
            for side in [WorkspaceTabStyle.left, .right] {
                model.clearSidebarFilter()
                model.sidebarFilterExpanded = false
                model.tabStyle = side
                settle()

                let sidebarMinX: CGFloat = side == .left ? 0 : root.bounds.width - model.sidebarWidth
                let filterRect = try XCTUnwrap(model.sidebarChromeFrames["filterButton"], "\(density) \(side) filter")
                let newSessionRect = try XCTUnwrap(model.sidebarChromeFrames["newSessionButton"], "\(density) \(side) newSession")
                let addRemoteHostRect = try XCTUnwrap(model.sidebarChromeFrames["addRemoteHostButton"], "\(density) \(side) addRemoteHost")

                // Build 1853: the filter sits 1 pt further in, and Add Remote Host takes the footer's
                // trailing slot (under the toolbar '+'), with New Session immediately to its left.
                XCTAssertEqual(filterRect.midX, sidebarMinX + edgeCenter + 1, accuracy: 0.5, "\(density) \(side) filter leading alignment")
                XCTAssertEqual(addRemoteHostRect.midX, sidebarMinX + model.sidebarWidth - edgeCenter, accuracy: 0.5, "\(density) \(side) addRemoteHost trailing alignment")
                XCTAssertLessThan(newSessionRect.maxX, addRemoteHostRect.minX + 0.5, "\(density) \(side) newSession precedes addRemoteHost")
                XCTAssertEqual(filterRect.midY, newSessionRect.midY, accuracy: 0.5)
                XCTAssertEqual(filterRect.midY, addRemoteHostRect.midY, accuracy: 0.5)

                if side == .left {
                    let topPlusRect = try XCTUnwrap(model.sidebarChromeFrames["topNewTab"], "\(density) left top New tab")
                    XCTAssertEqual(addRemoteHostRect.midX, topPlusRect.midX, accuracy: 0.5)
                }
            }
        }

        // Verify live interactive filtering, focus, non-shifting New Session button, and disabled dragModel while filtering
        model.paneStyle = .comfortable
        model.tabStyle = .left
        settle()
        let collapsedNewSessionRect = try XCTUnwrap(model.sidebarChromeFrames["newSessionButton"])
        model.focusSidebarFilter()
        settle()

        let field = try XCTUnwrap(model.sidebarFilterField)
        XCTAssertEqual(field.accessibilityIdentifier(), "fugue-sidebar-filter")
        XCTAssertTrue(model.isSidebarFilterFocused)
        let expandedNewSessionRect = try XCTUnwrap(model.sidebarChromeFrames["newSessionButton"])
        XCTAssertEqual(expandedNewSessionRect.midX, collapsedNewSessionRect.midX, accuracy: 0.5)
        let capsuleRect = try XCTUnwrap(model.sidebarChromeFrames["filterCapsule"])
        // Build 1853 (2x captures): the capsule starts 10 pt in and ends 8 pt before the New Session glyph.
        XCTAssertEqual(capsuleRect.minX, 10, accuracy: 0.5)
        XCTAssertLessThan(capsuleRect.maxX, expandedNewSessionRect.minX)

        field.stringValue = "front"
        field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
        settle()

        let strip = try XCTUnwrap(views(NativeTabStripView.self, root).first(where: \.vertical))
        XCTAssertEqual(Set(strip.tabFrames.keys), [model.tabs[1].id])
        XCTAssertFalse(strip.acceptsTabInput)

        // Two-stage cancel via field delegate command
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        XCTAssertTrue(field.delegate?.control?(field, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:))) == true)
        settle()
        XCTAssertEqual(model.sidebarFilterQuery, "")
        XCTAssertTrue(model.sidebarFilterExpanded)
        XCTAssertEqual(strip.tabFrames.count, 3)
        XCTAssertTrue(strip.acceptsTabInput)

        XCTAssertTrue(field.delegate?.control?(field, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:))) == true)
        settle()
        XCTAssertFalse(model.sidebarFilterExpanded)
        XCTAssertFalse(model.isSidebarFilterFocused)
    }

    /// Show Activity keeps the old list for one run-loop turn, so the sidebar can lift the
    /// selected row out of it before the lists cross-fade and the row glides into place.
    func testActivityToggleHandsTheOldListOverForOneTurn() throws {
        let suite = TestDefaults.name("fugue-activity-handoff-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removeTestSuite(named: suite) }
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        model.tabStyle = .left
        XCTAssertNil(model.sidebarActivitySwapFrom)
        model.sidebarShowsActivity = true
        XCTAssertEqual(model.sidebarActivitySwapFrom, false)
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        XCTAssertNil(model.sidebarActivitySwapFrom)
        model.sidebarShowsActivity = false
        XCTAssertEqual(model.sidebarActivitySwapFrom, true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        XCTAssertNil(model.sidebarActivitySwapFrom)
        model.sidebarShowsActivity = false
        XCTAssertNil(model.sidebarActivitySwapFrom, "no change, no handoff")
    }

    /// Build 1853: clicking blank space outside the focused filter ends the edit; an empty filter
    /// folds away, a typed one stays applied. Clicks in the capsule keep the caret.
    func testClickOutsideTheFocusedFilterEndsTheEdit() throws {
        let suite = TestDefaults.name("fugue-sidebar-filter-click-away-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removeTestSuite(named: suite) }
        defaults.set("off", forKey: "animationStyle")
        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults)
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.close() }
        let model = window.model
        model.tabStyle = .left
        let root = try XCTUnwrap(window.contentView)
        func settle() {
            root.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            root.layoutSubtreeIfNeeded()
        }
        func click(_ point: NSPoint) throws {
            let location = root.convert(point, to: nil)
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: location, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 1, clickCount: 1, pressure: 1))
            window.sendEvent(event)
            let release = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseUp, location: location, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 1, clickCount: 1, pressure: 0))
            window.sendEvent(release)
            settle()
        }
        settle()
        // Blank sidebar space below the only tab, clear of the footer.
        let blank = NSPoint(x: model.sidebarWidth / 2, y: root.bounds.height / 2)

        model.focusSidebarFilter(); settle()
        XCTAssertTrue(model.isSidebarFilterFocused)
        let capsule = try XCTUnwrap(model.sidebarChromeFrames["filterCapsule"])
        try click(NSPoint(x: capsule.midX, y: capsule.midY))
        XCTAssertTrue(model.isSidebarFilterFocused, "a click in the capsule keeps the caret")
        try click(blank)
        XCTAssertFalse(model.isSidebarFilterFocused)
        XCTAssertFalse(model.sidebarFilterExpanded, "an empty filter folds away")

        model.focusSidebarFilter(); settle()
        let field = try XCTUnwrap(model.sidebarFilterField)
        field.stringValue = "zzz"
        field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
        settle()
        try click(blank)
        XCTAssertFalse(model.isSidebarFilterFocused)
        XCTAssertEqual(model.sidebarFilterQuery, "zzz", "a typed filter stays applied")
        XCTAssertTrue(model.sidebarFilterExpanded)
    }

    func testHostedSidebarAndHorizontalTabContextMenusCoverMuteSplitTearOffAndGhostRestore() throws {
        let suite = TestDefaults.name("fugue-sidebar-tab-menu-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removeTestSuite(named: suite) }
        defaults.set("off", forKey: "animationStyle")
        defaults.set("left", forKey: "tabStyle")
        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults)
        window.alphaValue = 0
        window.orderBack(nil)
        var extraWindows: [WorkspaceWindow] = []
        defer {
            extraWindows.forEach { $0.close() }
            window.close()
        }
        let model = window.model
        model.onPresentTab = { [weak model] tab, _ in
            let destination = WorkspaceWindow(directory: "/tmp", startShell: false, sessionStore: WorkspaceSessionStore())
            destination.alphaValue = 0
            destination.orderBack(nil)
            extraWindows.append(destination)
            return model?.moveTab(tab, to: destination.model) == true ? destination : nil
        }

        model.newTab(cwd: "/tmp")
        model.newTab(cwd: "/tmp")
        XCTAssertEqual(model.tabs.count, 3)
        let firstTab = model.tabs[0].id
        let secondTab = model.tabs[1].id
        let thirdTab = model.tabs[2].id
        // Split the second tab into two panes, then select the first tab so secondTab is inactive & multi-pane.
        model.selectTab(secondTab)
        let splitPane = try XCTUnwrap(model.split(.right))
        XCTAssertEqual(model.tabs[1].paneIDs.count, 2)
        model.selectTab(firstTab)

        let root = try XCTUnwrap(window.contentView)
        func settle() {
            root.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            root.layoutSubtreeIfNeeded()
        }
        func views<T: NSView>(_ type: T.Type, _ parent: NSView) -> [T] {
            (parent as? T).map { [$0] } ?? parent.subviews.flatMap { views(type, $0) }
        }
        func rightClickEvent(in strip: NativeTabStripView, docPoint: NSPoint) throws -> NSEvent {
            let hostY = strip.host.isFlipped ? docPoint.y : strip.host.bounds.height - docPoint.y
            let winPoint = strip.host.convert(NSPoint(x: docPoint.x, y: hostY), to: nil)
            return try XCTUnwrap(NSEvent.mouseEvent(
                with: .rightMouseDown, location: winPoint, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
            ))
        }
        func invoke(_ item: NSMenuItem) throws {
            XCTAssertTrue(item.isEnabled, "Expected menu item '\(item.title)' to be enabled")
            let action = try XCTUnwrap(item.action)
            XCTAssertTrue(NSApp.sendAction(action, to: item.target, from: item))
        }

        settle()
        let sidebarStrip = try XCTUnwrap(views(NativeTabStripView.self, root).first(where: \.vertical))

        // 1. First tab (single pane): no 'Close Pane', 'Move Tab Up' disabled, 'Move Tab Down' enabled.
        let firstRect = try XCTUnwrap(sidebarStrip.tabFrames[firstTab])
        let firstMenu = try XCTUnwrap(sidebarStrip.host.menu(for: rightClickEvent(in: sidebarStrip, docPoint: NSPoint(x: firstRect.midX, y: firstRect.midY))))
        XCTAssertEqual(firstMenu.items.map { $0.isSeparatorItem ? "---" : $0.title }, [
            "Rename Tab…", "Mute Tab", "---", "Move Tab Up", "Move Tab Down", "Move Tab to", "---", "Close Tab"
        ])
        XCTAssertFalse(try XCTUnwrap(firstMenu.item(withTitle: "Move Tab Up")).isEnabled)
        XCTAssertTrue(try XCTUnwrap(firstMenu.item(withTitle: "Move Tab Down")).isEnabled)
        // Build 1758's tab menu stops at the two moves. Fugue adds where else the tab can go: with one
        // session and one window, that is a new session or a window of its own.
        let moveTo = try XCTUnwrap(firstMenu.item(withTitle: "Move Tab to")?.submenu)
        XCTAssertEqual(moveTo.items.map { $0.isSeparatorItem ? "---" : $0.title }, ["New Session", "New Window"])
        XCTAssertTrue(moveTo.items.allSatisfy(\.isEnabled))

        // 2. Mute Tab suppresses notifications and dock badge, and toggles menu item to 'Unmute Tab'.
        let firstPane = try XCTUnwrap(model.panes[model.tabs[0].focused])
        var notifPrefs = NotificationPreferences.standard
        notifPrefs.terminalNotifications = true
        model.notifications = notifPrefs
        let baselineNotifs = model.notificationRequestCount
        try invoke(try XCTUnwrap(firstMenu.item(withTitle: "Mute Tab")))
        XCTAssertTrue(model.isTabMuted(firstTab))
        firstPane.onNotification?(TerminalNotification(pane: firstPane.id, title: "Ping", body: "Muted"))
        XCTAssertEqual(model.notificationRequestCount, baselineNotifs, "Muted tab must suppress terminal notifications")

        let mutedMenu = try XCTUnwrap(sidebarStrip.host.menu(for: rightClickEvent(in: sidebarStrip, docPoint: NSPoint(x: firstRect.midX, y: firstRect.midY))))
        let unmuteItem = try XCTUnwrap(mutedMenu.item(withTitle: "Unmute Tab"))
        try invoke(unmuteItem)
        XCTAssertFalse(model.isTabMuted(firstTab))
        firstPane.onNotification?(TerminalNotification(pane: firstPane.id, title: "Ping", body: "Unmuted"))
        XCTAssertEqual(model.notificationRequestCount, baselineNotifs + 1)

        // 3. Second tab (inactive, 2 panes): includes 'Close Pane' and closes inactive pane without switching selectedTab.
        let secondRect = try XCTUnwrap(sidebarStrip.tabFrames[secondTab])
        let secondMenu = try XCTUnwrap(sidebarStrip.host.menu(for: rightClickEvent(in: sidebarStrip, docPoint: NSPoint(x: secondRect.midX, y: secondRect.midY))))
        XCTAssertEqual(secondMenu.items.map { $0.isSeparatorItem ? "---" : $0.title }, [
            "Rename Tab…", "Mute Tab", "---", "Move Tab Up", "Move Tab Down", "Move Tab to", "---", "Close Pane", "Close Tab"
        ])
        try invoke(try XCTUnwrap(secondMenu.item(withTitle: "Close Pane")))
        settle()
        XCTAssertEqual(model.selectedTab, firstTab, "Closing a pane on an inactive tab must keep current tab selected")
        XCTAssertEqual(model.tabs.first(where: { $0.id == secondTab })?.paneIDs.count, 1)
        XCTAssertNil(model.panes[splitPane.id])

        // 4. Move the inactive thirdTab to a new window: it leaves this sidebar, with no row left behind.
        model.presentTab(thirdTab)
        settle()
        XCTAssertEqual(model.tabs.map(\.id), [firstTab, secondTab])
        XCTAssertNil(sidebarStrip.tabFrames[thirdTab])
        XCTAssertEqual(extraWindows.count, 1)
        XCTAssertEqual(extraWindows.first?.model.tabs.map(\.id), [thirdTab])

        // 5. Horizontal tab strip (.above) uses 'Move Tab Left' / 'Move Tab Right'.
        model.tabStyle = .above
        settle()
        let topStrip = try XCTUnwrap(views(NativeTabStripView.self, root).first { !$0.vertical })
        let topSecondRect = try XCTUnwrap(topStrip.tabFrames[secondTab])
        let topMenu = try XCTUnwrap(topStrip.host.menu(for: rightClickEvent(in: topStrip, docPoint: NSPoint(x: topSecondRect.midX, y: topSecondRect.midY))))
        XCTAssertTrue(topMenu.items.contains(where: { $0.title == "Move Tab Left" }))
        XCTAssertTrue(topMenu.items.contains(where: { $0.title == "Move Tab Right" }))
    }

    func testHostedSidebarGroupHeaderAndBackgroundCustomizeViewMenus() throws {
        let suite = TestDefaults.name("fugue-sidebar-customize-menu-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removeTestSuite(named: suite) }
        defaults.set("off", forKey: "animationStyle")
        defaults.set("left", forKey: "tabStyle")
        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults)
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.close() }
        let model = window.model
        let root = try XCTUnwrap(window.contentView)

        func settle() {
            root.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            root.layoutSubtreeIfNeeded()
        }
        func views<T: NSView>(_ type: T.Type, _ parent: NSView) -> [T] {
            (parent as? T).map { [$0] } ?? parent.subviews.flatMap { views(type, $0) }
        }
        func rightClickInStrip(_ strip: NativeTabStripView, docPoint: NSPoint) throws -> NSEvent {
            let hostY = strip.host.isFlipped ? docPoint.y : strip.host.bounds.height - docPoint.y
            let winPoint = strip.host.convert(NSPoint(x: docPoint.x, y: hostY), to: nil)
            return try XCTUnwrap(NSEvent.mouseEvent(
                with: .rightMouseDown, location: winPoint, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
            ))
        }
        func invoke(_ item: NSMenuItem) throws {
            XCTAssertTrue(item.isEnabled, "Expected menu item '\(item.title)' to be enabled")
            let action = try XCTUnwrap(item.action)
            XCTAssertTrue(NSApp.sendAction(action, to: item.target, from: item))
        }

        settle()
        let strip = try XCTUnwrap(views(NativeTabStripView.self, root).first(where: \.vertical))
        let headerRect = try XCTUnwrap(strip.groupHeaderFrame)

        // 1. Session header right-click menu (single session)
        let headerMenu = try XCTUnwrap(strip.host.menu(for: rightClickInStrip(strip, docPoint: NSPoint(x: headerRect.midX, y: headerRect.midY))))
        XCTAssertEqual(headerMenu.items.map { $0.isSeparatorItem ? "---" : $0.title }, [
            "New Tab in Session", "---", "Rename Session…", "---", "Move Session Up", "Move Session Down", "---", "Close Session"
        ])
        XCTAssertFalse(try XCTUnwrap(headerMenu.item(withTitle: "Move Session Up")).isEnabled)
        XCTAssertFalse(try XCTUnwrap(headerMenu.item(withTitle: "Move Session Down")).isEnabled)
        // Build 1758 collapses sessions from the header chevron, not its context menu.
        model.sidebarGroupCollapsed = true
        settle()
        XCTAssertTrue(model.sidebarGroupCollapsed)
        model.sidebarGroupCollapsed = false
        settle()
        XCTAssertFalse(model.sidebarGroupCollapsed)

        // 2. Empty sidebar space inside NativeTabStripView AND top chrome outside NativeTabStripView
        let emptyDocPoint = NSPoint(x: 120, y: strip.host.bounds.height - 12)
        let bgMenu = try XCTUnwrap(strip.host.menu(for: rightClickInStrip(strip, docPoint: emptyDocPoint)))
        XCTAssertEqual(bgMenu.items.map { $0.isSeparatorItem ? "---" : $0.title }, [
            "New Tab", "---", "Rename Session…", "Close Session", "---", "New Session", "Add Remote Host…", "---", "Customize View"
        ])

        let topChromeWinY = root.isFlipped ? 18 : (root.bounds.height - 18)
        let topChromeEvent = try XCTUnwrap(NSEvent.mouseEvent(
            with: .rightMouseDown, location: root.convert(NSPoint(x: 140, y: topChromeWinY), to: nil),
            modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 1
        ))
        let topChromeMenu = try XCTUnwrap(window.chromeContextMenu(for: topChromeEvent))
        XCTAssertEqual(topChromeMenu.items.map(\.title), bgMenu.items.map(\.title))

        // 3. Customize View submenus & ChromeButtonPreferences persistence
        let customize = try XCTUnwrap(bgMenu.item(withTitle: "Customize View")?.submenu)
        XCTAssertEqual(customize.items.map { $0.isSeparatorItem ? "---" : $0.title }, [
            "Change Theme…", "---", "Color Scheme", "Tab Style", "Pane Style", "Interface Style", "---", "Tab Buttons", "Pane Buttons"
        ])
        let schemes = try XCTUnwrap(customize.item(withTitle: "Color Scheme")?.submenu)
        XCTAssertEqual(schemes.items.map { $0.isSeparatorItem ? "---" : $0.title }, ["Auto", "---", "Light", "Dark"])

        let tabButtons = try XCTUnwrap(customize.item(withTitle: "Tab Buttons")?.submenu)
        XCTAssertEqual(tabButtons.items.map(\.title), ["Activity", "Command Palette", "New Tab"])
        try invoke(try XCTUnwrap(tabButtons.item(withTitle: "Command Palette")))
        XCTAssertFalse(model.isTabButtonVisible(.commandPalette))

        let paneButtons = try XCTUnwrap(customize.item(withTitle: "Pane Buttons")?.submenu)
        XCTAssertEqual(paneButtons.items.map { $0.isSeparatorItem ? "---" : $0.title }, [
            "Split Right", "Split Down", "Float Pane", "Zoom Pane", "Minimize Floating Window", "Close Pane"
        ])
        try invoke(try XCTUnwrap(paneButtons.item(withTitle: "Float Pane")))
        XCTAssertFalse(model.isPaneButtonVisible(.floatPane))

        let secondModel = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { secondModel.closeAll() }
        XCTAssertFalse(secondModel.isTabButtonVisible(.commandPalette))
        XCTAssertFalse(secondModel.isPaneButtonVisible(.floatPane))
    }

    func testSidebarToggleKeepsControlsAndPaneTitleOutOfTrafficLightsDuringTransition() throws {
        let suite = TestDefaults.name("fugue-sidebar-transition-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removeTestSuite(named: suite) }
        defaults.set("snappy", forKey: "animationStyle")
        defaults.set("left", forKey: "tabStyle")
        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults)
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.close() }
        let model = window.model
        let root = try XCTUnwrap(window.contentView)

        func views<T: NSView>(_ type: T.Type, _ parent: NSView) -> [T] {
            (parent as? T).map { [$0] } ?? parent.subviews.flatMap { views(type, $0) }
        }
        func step(_ seconds: TimeInterval) {
            root.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(seconds))
            root.layoutSubtreeIfNeeded()
        }

        step(0.08)
        let paneID = try XCTUnwrap(model.currentTab?.focused)
        let toggleShown = try XCTUnwrap(views(ShortcutTipTrackingView.self, root).first { $0.tip?.title == "Hide Sidebar" })
        let toggleShownFrame = root.convert(toggleShown.bounds, from: toggleShown)
        XCTAssertEqual(toggleShownFrame.midX, 106.75, accuracy: 0.5)

        // Hide sidebar with Snappy animation: toggle stays stationary, sidebar strip stays at x >= 0,
        // and pane header title never enters the traffic-lights + sidebar-toggle region (x < 130).
        model.toggleSidebar()
        XCTAssertFalse(model.sidebarVisible)
        for _ in 0..<10 {
            step(0.025)
            let header = try XCTUnwrap(PaneHeaderView.header(for: paneID, in: window))
            let iconWindowX = root.convert(NSPoint(x: header.iconSlotMinX, y: 0), from: header).x
            XCTAssertGreaterThanOrEqual(iconWindowX, 130, "Pane header icon/title must not cross into traffic-lights/toggle zone while hiding sidebar")
            if let strip = views(NativeTabStripView.self, root).first(where: \.vertical) {
                let stripFrame = root.convert(strip.bounds, from: strip)
                XCTAssertEqual(stripFrame.minX, 0, accuracy: 0.5, "Sidebar tab strip must remain anchored at x = 0 instead of sliding across traffic lights")
            }
        }
        step(0.25)
        let toggleHidden = try XCTUnwrap(views(ShortcutTipTrackingView.self, root).first { $0.tip?.title == "Show Sidebar" })
        let toggleHiddenFrame = root.convert(toggleHidden.bounds, from: toggleHidden)
        XCTAssertEqual(toggleHiddenFrame.midX, toggleShownFrame.midX, accuracy: 0.5)
        XCTAssertEqual(toggleHiddenFrame.midY, toggleShownFrame.midY, accuracy: 0.5)

        // Show sidebar with Snappy animation: pane header icon/title must never jump left into x < 130 on frame 1 or during motion.
        model.toggleSidebar()
        XCTAssertTrue(model.sidebarVisible)
        for _ in 0..<10 {
            step(0.025)
            let header = try XCTUnwrap(PaneHeaderView.header(for: paneID, in: window))
            let iconWindowX = root.convert(NSPoint(x: header.iconSlotMinX, y: 0), from: header).x
            XCTAssertGreaterThanOrEqual(iconWindowX, 130, "Pane header icon/title must not jump into traffic-lights/toggle zone while showing sidebar")
            if let strip = views(NativeTabStripView.self, root).first(where: \.vertical) {
                let stripFrame = root.convert(strip.bounds, from: strip)
                XCTAssertEqual(stripFrame.minX, 0, accuracy: 0.5, "Sidebar tab strip must remain anchored at x = 0 while revealing")
            }
        }
    }

}
