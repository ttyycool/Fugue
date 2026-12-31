import AppKit
import CTerminal
import FugueFoundation
import Metal
import XCTest
import FugueControlProtocol
@testable import Fugue
import FugueTestDefaults

final class ParityCompletionTests: XCTestCase {
    private var previousPolicy: NSApplication.ActivationPolicy = .regular
    private var previousMenu: NSMenu?
    private var previousWindowsMenu: NSMenu?

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        previousPolicy = NSApp.activationPolicy()
        previousMenu = NSApp.mainMenu
        previousWindowsMenu = NSApp.windowsMenu
        if ProcessInfo.processInfo.environment["FUGUE_BACKGROUND_FIXTURE"] == "1" {
            _ = NSApp.setActivationPolicy(.prohibited)
        }
    }

    override func tearDown() {
        NSApp.mainMenu = previousMenu
        NSApp.windowsMenu = previousWindowsMenu
        if NSApp.activationPolicy() != previousPolicy {
            _ = NSApp.setActivationPolicy(previousPolicy)
        }
        let drained = expectation(description: "Parity test PTYs reaped")
        PTYShutdown.shared.whenFinished { drained.fulfill() }
        wait(for: [drained], timeout: 5)
        super.tearDown()
    }

    func testWorkspaceSlugVocabularyAvoidanceAndGUIRenameFlow() throws {
        XCTAssertEqual(WorkspaceSlug.adjectives.count, 36)
        XCTAssertEqual(WorkspaceSlug.nouns.count, 48)
        let firstSlug = WorkspaceSlug.nextDefault(avoiding: [])
        XCTAssertTrue(WorkspaceSlug.isValidDefault(firstSlug))
        let secondSlug = WorkspaceSlug.nextDefault(avoiding: [firstSlug])
        XCTAssertTrue(WorkspaceSlug.isValidDefault(secondSlug))
        XCTAssertNotEqual(firstSlug, secondSlug)

        let suite = TestDefaults.name("fugue-parity-slug-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removeTestSuite(named: suite) }

        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        model.newTab(command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"]))
        let window = WorkspaceWindow(model: model)
        defer { window.close() }

        let originalSlug = model.workspaceName
        XCTAssertTrue(WorkspaceSlug.isValidDefault(originalSlug))

        model.renameWorkspace()
        XCTAssertTrue(model.showPalette)
        XCTAssertTrue(model.paletteRenameWorkspace)
        XCTAssertEqual(model.workspaceRenameDraft, "")

        model.paletteQuery = "  release-candidate  "
        XCTAssertEqual(model.workspaceRenameDraft, "release-candidate")
        XCTAssertTrue(model.canSubmitWorkspaceRename)
        model.submitWorkspaceRename()
        XCTAssertFalse(model.showPalette)
        XCTAssertFalse(model.paletteRenameWorkspace)
        XCTAssertEqual(model.workspaceName, "release-candidate")
        XCTAssertTrue(window.title.hasSuffix(" - release-candidate"))

        model.renameWorkspace()
        model.paletteQuery = "   "
        XCTAssertEqual(model.workspaceRenameActionTitle, "Restore Default Name")
        model.submitWorkspaceRename()
        XCTAssertEqual(model.workspaceName, originalSlug)
    }

    func testMenuBarParityAndShortcutReferences() throws {
        let suite = TestDefaults.name("fugue-parity-menu-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removeTestSuite(named: suite) }

        let delegate = AppDelegate()
        delegate.preferencesOverride = defaults
        delegate.buildMenu()
        let menu = try XCTUnwrap(NSApp.mainMenu)

        let appMenu = try XCTUnwrap(menu.items.first?.submenu)
        XCTAssertEqual(appMenu.items.first?.title, "About Fugue")

        let fileMenu = try XCTUnwrap(menu.item(withTitle: "File")?.submenu)
        XCTAssertNotNil(fileMenu.item(withTitle: "New Session"))
        XCTAssertNotNil(fileMenu.item(withTitle: "Rename Session…"))
        XCTAssertNotNil(fileMenu.item(withTitle: "Rename Tab…"))
        XCTAssertNotNil(fileMenu.item(withTitle: "Close Session"))

        let viewMenu = try XCTUnwrap(menu.item(withTitle: "View")?.submenu)
        XCTAssertNotNil(viewMenu.item(withTitle: "Change Session…"))
        let customizeMenu = try XCTUnwrap(viewMenu.item(withTitle: "Customize View")?.submenu)
        let interfaceMenu = try XCTUnwrap(customizeMenu.item(withTitle: "Interface Style")?.submenu)
        XCTAssertNotNil(interfaceMenu.item(withTitle: "Classic"))
        XCTAssertNotNil(interfaceMenu.item(withTitle: "Glass"))
        XCTAssertNotNil(interfaceMenu.item(withTitle: "Tint with theme"))
        XCTAssertNotNil(customizeMenu.item(withTitle: "Change Theme…"))

        let windowMenu = try XCTUnwrap(menu.item(withTitle: "Window")?.submenu)
        XCTAssertNotNil(windowMenu.item(withTitle: "Next Session"))
        XCTAssertNotNil(windowMenu.item(withTitle: "Previous Session"))
        XCTAssertNotNil(windowMenu.item(withTitle: "Collapse Session"))
        XCTAssertNotNil(windowMenu.item(withTitle: "Collapse Other Sessions"))
        XCTAssertNotNil(windowMenu.item(withTitle: "Copy Version Info"))
        XCTAssertNotNil(windowMenu.item(withTitle: "Copy Debug Info"))

        for (canonical, native) in [
            ("session.new", "newSession"),
            ("session.switch", "changeSession"),
            ("session.next", "nextSession"),
            ("session.previous", "previousSession"),
            ("session.rename", "renameWorkspace"),
            ("session.close", "closeSession"),
            ("session.collapse", "collapseSession"),
            ("session.collapse_others", "collapseOtherSessions"),
            ("client.tab.rename", "renameTab"),
            ("client.theme.picker", "changeTheme"),
            ("client.version.copy", "copyVersionInfo"),
            ("client.debug.copy", "copyDebugInfo")
        ] {
            XCTAssertEqual(ShortcutFileReference.nativeID(.init(name: canonical, args: nil)), native)
        }
    }

    func testPaneBehaviorPreferencesSettingsNavigationAndFocusFollowsMouseGuards() throws {
        let suite = TestDefaults.name("fugue-parity-pane-behavior-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removeTestSuite(named: suite) }
        defaults.set("off", forKey: "animationStyle")

        let first = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        let second = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        first.newTab(command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"]))
        let window = WorkspaceWindow(model: first)
        window.alphaValue = 0; window.orderBack(nil)
        defer { window.close(); second.closeAll() }

        XCTAssertFalse(first.paneBehavior.focusFollowsMouse)
        XCTAssertFalse(first.paneBehavior.highlightActivePane)

        first.paneBehavior.focusFollowsMouse = true
        first.paneBehavior.highlightActivePane = true
        first.paneBehavior.highlightColor = .custom
        first.paneBehavior.customHighlightHex = "#3498DB"
        first.paneBehavior.highlightOpacity = 0.7
        first.paneBehavior.highlightAnimation = .move

        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(second.paneBehavior, first.paneBehavior)
        XCTAssertEqual(PaneBehaviorPreferences.load(defaults), first.paneBehavior)

        // WorkspaceLocalPreferences v1 contract remains untouched.
        XCTAssertEqual(Set(first.localPreferences.jsonObject.keys),
                       Set(["format", "fillAvailableTabSpace", "matchProgramBackgrounds", "showRecentPaths", "usesTrackpadGestures"]))

        // Settings navigation Back/Forward and search routing for Pane Behavior & Experimental.
        let nav = SettingsNavigation()
        nav.select(.interface)
        nav.selectPaneBehavior()
        XCTAssertTrue(nav.route.paneBehavior)
        XCTAssertEqual(nav.title, "Pane Behavior")
        XCTAssertTrue(nav.canGoBack)
        nav.back()
        XCTAssertFalse(nav.route.paneBehavior)
        XCTAssertEqual(nav.title, "Interface")
        XCTAssertTrue(nav.canGoForward)
        nav.forward()
        XCTAssertTrue(nav.route.paneBehavior)

        nav.query = "focus follows mouse"
        let paneEntry = try XCTUnwrap(nav.results.first)
        XCTAssertEqual(paneEntry.id, "focus-follows-mouse")
        XCTAssertEqual(paneEntry.breadcrumb, "Interface › Pane Behavior")
        XCTAssertTrue(paneEntry.paneBehavior)
        nav.selectPaneBehavior(target: paneEntry.target)
        XCTAssertTrue(nav.route.paneBehavior)
        XCTAssertEqual(nav.route.focusTarget, "splits-focus")
        // Build 1853 keeps the query after a result opens; Back returns to the results.
        XCTAssertEqual(nav.query, "focus follows mouse")

        nav.query = "cursor shader"
        XCTAssertEqual(nav.results.first?.id, "cursor-shaders")
        XCTAssertEqual(nav.results.first?.page, .terminal)
        XCTAssertEqual(nav.results.first?.section, "Cursor")
        XCTAssertEqual(nav.results.first?.target, "cursor")
        XCTAssertTrue(nav.results.contains { $0.id == "cursor-shader" && $0.page == .terminal && $0.section == "Cursor" })

        nav.query = "metal terminal renderer"
        XCTAssertEqual(nav.results.first?.id, "developer-experimental")
        XCTAssertEqual(nav.results.first?.page, .developer)

        // Focus-follows-mouse eligibility guards.
        first.split(.right)
        XCTAssertEqual(first.panes.count, 2)
        let panes = Array(first.panes.keys)
        let unfocused = try XCTUnwrap(panes.first(where: { $0 != first.focusedPane?.id }))
        XCTAssertTrue(first.canAcceptFocusFollowsMouse(for: unfocused))
        first.showPalette = true
        XCTAssertFalse(first.canAcceptFocusFollowsMouse(for: unfocused))
        first.showPalette = false
        first.zoom(try XCTUnwrap(first.focusedPane?.id))
        XCTAssertFalse(first.canAcceptFocusFollowsMouse(for: unfocused))
        first.zoom(try XCTUnwrap(first.focusedPane?.id))
        XCTAssertTrue(first.canAcceptFocusFollowsMouse(for: unfocused))

        // Enabling cursor shaders on WorkspaceWindow (without Developer Mode) must never intercept hitTest over panes.
        first.cursorShadersEnabled = true
        first.cursorShader = .blaze
        window.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertTrue(window.cursorEffectOverlay.enabled)
        let root = try XCTUnwrap(window.contentView)
        let leftView = try XCTUnwrap(first.panes[unfocused]?.view)
        let centerInWindow = leftView.convert(NSPoint(x: leftView.bounds.midX, y: leftView.bounds.midY), to: nil)
        let superPoint = root.superview?.convert(centerInWindow, from: nil) ?? centerInWindow
        let hit = root.hitTest(superPoint)
        XCTAssertFalse(hit === window.cursorEffectOverlay)
        XCTAssertTrue(hit === leftView || hit?.isDescendant(of: leftView) == true)
    }

    func testExpandedCLIParserRouterAndLuaActionInvocation() throws {
        let suite = TestDefaults.name("fugue-parity-cli-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        let configDir = FileManager.default.temporaryDirectory.appendingPathComponent("fugue-cli-lua-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
        let luaPath = configDir.appendingPathComponent("init.lua")
        try """
        fugue.action {
            name = "echo_task",
            title = "Echo Task",
            description = "Returns structured CLI payload",
            args = {
                type = "object",
                required = {"count"},
                additionalProperties = false,
                properties = {
                    count = { type = "integer", minimum = 1 },
                    tag = { type = "string" }
                }
            },
            run = function(ctx, args)
                return { origin = ctx.origin, block = ctx.block_id, doubled = args.count * 2, tag = args.tag or "none" }
            end
        }
        """.write(to: luaPath, atomically: true, encoding: .utf8)

        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        model.newTab(command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"]))
        let window = WorkspaceWindow(model: model)
        let delegate = AppDelegate()
        delegate.preferencesOverride = defaults
        delegate.configurationURLOverride = luaPath
        delegate.windows = [window]
        delegate.windowContext = { AppWindowContext(key: window, main: window, modal: nil) }
        delegate.buildMenu()
        delegate.shortcutController?.reloadConfiguration(asynchronously: false)
        window.model.shortcutController = delegate.shortcutController
        defer {
            window.close()
            defaults.removeTestSuite(named: suite)
            try? FileManager.default.removeItem(at: configDir)
        }

        let sockDir = URL(fileURLWithPath: "/tmp/fugue-p-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: sockDir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: sockDir) }
        let sockPath = sockDir.appendingPathComponent("s.sock").path
        let server = try LocalControlServer(path: sockPath, delegate: delegate)
        defer { server.stop() }

        func send(_ request: LocalControlRequest) throws -> [String: Any] {
            var outcome: Result<[String: Any], Error>?
            let done = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                outcome = Result { try LocalControlSocket.exchange(request, path: sockPath) }
                done.signal()
            }
            while done.wait(timeout: .now()) == .timedOut {
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
            }
            return try outcome!.get()
        }

        // 1. version (over real Unix socket transport)
        let versionRes = try send(LocalControlRequest(op: "version"))
        XCTAssertNotNil(versionRes["version"] as? String)
        XCTAssertNotNil(versionRes["build"] as? String)

        // 2. window new / rename / focus by index / close (over real Unix socket transport)
        let winNew = try send(LocalControlRequest(op: "new", label: "logs", command: ["/usr/bin/tail", "-f", "/dev/null"], cwd: "/tmp", focus: false))
        let secondWindowID = try XCTUnwrap(winNew["window_id"] as? String)
        XCTAssertEqual(model.tabs.count, 2)
        XCTAssertEqual(model.tabs.last?.label, "logs")
        XCTAssertEqual(model.selectedTab, model.tabs.first?.id, "--focus=false must keep current tab active")

        _ = try send(LocalControlRequest(op: "focus", index: 2))
        XCTAssertEqual("window:" + (model.selectedTab?.uuidString ?? ""), secondWindowID)

        let renamedWin = try send(LocalControlRequest(op: "window-rename", window: secondWindowID, text: "metrics"))
        XCTAssertEqual(renamedWin["label"] as? String, "metrics")
        XCTAssertEqual(model.tabs.last?.label, "metrics")

        _ = try send(LocalControlRequest(op: "window-close", window: secondWindowID))
        XCTAssertEqual(model.tabs.count, 1)

        // 3. split with ratio, block inspect (including alternate screen), swap, resize, move, zoom toggle, block close
        let firstPane = try XCTUnwrap(model.focusedPane)
        let firstBlockID = "block:" + firstPane.id.uuidString
        let splitRes = try send(LocalControlRequest(op: "split", block: firstBlockID, command: ["/usr/bin/tail", "-f", "/dev/null"], direction: "right", ratio: 35))
        let secondBlockID = try XCTUnwrap(splitRes["block_id"] as? String)
        XCTAssertEqual(model.panes.count, 2)

        let altEnter = Array("\u{1b}[?1049h".utf8)
        tc_terminal_write(firstPane.engine, altEnter, altEnter.count)
        let inspectAlt = try send(LocalControlRequest(op: "block-inspect", block: firstBlockID))
        XCTAssertEqual(inspectAlt["screen"] as? String, "alternate")
        let altExit = Array("\u{1b}[?1049l".utf8)
        tc_terminal_write(firstPane.engine, altExit, altExit.count)
        let inspectPri = try send(LocalControlRequest(op: "block-inspect", block: firstBlockID))
        XCTAssertEqual(inspectPri["screen"] as? String, "primary")

        _ = try send(LocalControlRequest(op: "resize", block: firstBlockID, direction: "right", amount: 10))
        _ = try send(LocalControlRequest(op: "swap", block: firstBlockID, target: secondBlockID))
        _ = try send(LocalControlRequest(op: "move", block: secondBlockID, target: firstBlockID, direction: "down", ratio: 40))
        if case let .split(_, axis, ratio, _, _) = try XCTUnwrap(model.currentTab?.layout) {
            XCTAssertEqual(axis, .rows)
            XCTAssertEqual(ratio, 0.6, accuracy: 0.02)
        } else {
            XCTFail("Expected vertical split after moving pane down")
        }

        let zoomOn = try send(LocalControlRequest(op: "zoom", block: firstBlockID))
        XCTAssertEqual(zoomOn["zoomed"] as? Bool, true)
        let zoomOff = try send(LocalControlRequest(op: "zoom", block: firstBlockID))
        XCTAssertEqual(zoomOff["zoomed"] as? Bool, false)

        // 4. actions + do (both built-in and Lua with CSchema validation)
        let actionsRes = try send(LocalControlRequest(op: "actions"))
        let actionRows = try XCTUnwrap(actionsRes["actions"] as? [[String: Any]])
        XCTAssertTrue(actionRows.contains { $0["name"] as? String == "echo_task" && $0["origin"] as? String == "lua" && $0["has_schema"] as? Bool == true })
        XCTAssertTrue(actionRows.contains { $0["name"] as? String == "pane.balance" && $0["origin"] as? String == "builtin" })

        _ = try send(LocalControlRequest(op: "do", action: "pane.balance"))

        let luaDo = try send(LocalControlRequest(op: "do", block: firstBlockID, action: "echo_task", args: ["count": .number(3), "tag": .string("smoke")]))
        XCTAssertEqual(luaDo["origin"] as? String, "lua")
        let payload = try XCTUnwrap(luaDo["result"] as? [String: Any])
        XCTAssertEqual(payload["origin"] as? String, "cli")
        XCTAssertEqual(payload["block"] as? String, "block:" + firstPane.id.uuidString)
        XCTAssertEqual((payload["doubled"] as? NSNumber)?.intValue, 6)
        XCTAssertEqual(payload["tag"] as? String, "smoke")

        // Schema violation must throw cleanly
        XCTAssertThrowsError(try send(LocalControlRequest(op: "do", action: "echo_task", args: ["count": .string("not_an_int")])))

        _ = try send(LocalControlRequest(op: "kill", block: secondBlockID))
        XCTAssertEqual(model.panes.count, 1)
    }

    func testCopyShineAnimationStartsAndAutoStopsCleanly() throws {
        let pane = try TerminalPane(cwd: "/tmp", shell: "/usr/bin/true")
        let view = TerminalView(pane: pane)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 240), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        let pasteboard = NSPasteboard.general
        let savedItems = pasteboard.pasteboardItems?.map { item in
            item.types.compactMap { type -> (NSPasteboard.PasteboardType, Data)? in item.data(forType: type).map { (type, $0) } }
        } ?? []
        defer {
            pane.close()
            window.close()
            pasteboard.clearContents()
            pasteboard.writeObjects(savedItems.map { pairs in
                let item = NSPasteboardItem()
                for (t, d) in pairs { item.setData(d, forType: t) }
                return item
            })
        }

        let sample = Array("COPY_SHINE_VERIFICATION_LINE\r\n".utf8)
        tc_terminal_write(pane.engine, sample, sample.count)
        view.selectAll(nil)
        XCTAssertNotNil(view.selectionText())

        view.selectionPreferences.playAnimationOnCopy = false
        view.copy(nil)
        XCTAssertEqual(view.copyAnimationCount, 0)
        XCTAssertFalse(view.isCopyAnimating)

        view.selectionPreferences.playAnimationOnCopy = true
        view.copy(nil)
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            XCTAssertEqual(view.copyAnimationCount, 1)
            XCTAssertTrue(view.isCopyAnimating)
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let end = Date().addingTimeInterval(0.8)
            while view.isCopyAnimating && Date() < end {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
            XCTAssertFalse(view.isCopyAnimating, "Copy shine timer must auto-stop at completion")
        }
    }

    func testAllNineCursorEffectShadersCompileAndRenderRealMetalPixels() throws {
        guard MTLCreateSystemDefaultDevice() != nil else {
            throw XCTSkip("No Metal device available")
        }
        let cache = CursorEffectPipelineCache.shared
        XCTAssertNotNil(cache.device)
        for choice in CursorShaderChoice.allCases {
            _ = try cache.pipeline(for: choice)
            var midUniforms = CursorEffectUniforms(
                resolution: SIMD4<Float>(320, 160, 1, 0),
                timing: SIMD4<Float>(0.08, 1.0 / 60.0, 60.0, 5.0),
                currentCursor: SIMD4<Float>(240, 100, 10, 20),
                previousCursor: SIMD4<Float>(40, 100, 10, 20),
                currentCursorColor: SIMD4<Float>(0.3, 0.7, 1.0, 1.0),
                previousCursorColor: SIMD4<Float>(0.3, 0.7, 1.0, 1.0),
                cursorTiming: SIMD4<Float>(0.0, 0.0, 1.0, 0.0),
                mouse: .zero,
                date: .zero
            )
            let midPixels = try cache.renderOffscreen(choice: choice, width: 320, height: 160, uniforms: midUniforms)
            var nonZeroTrailMid = 0
            for y in 0..<160 {
                for x in 65..<225 {
                    let idx = (y * 320 + x) * 4
                    if midPixels[idx + 3] > 2 || midPixels[idx] > 2 || midPixels[idx + 1] > 2 || midPixels[idx + 2] > 2 {
                        nonZeroTrailMid += 1
                    }
                }
            }
            if choice != .blazeNoTrail {
                XCTAssertGreaterThan(nonZeroTrailMid, 10, "Shader \(choice.rawValue) must produce visible trail coverage mid-transition")
            }

            midUniforms.timing.x = 5.0
            let settledPixels = try cache.renderOffscreen(choice: choice, width: 320, height: 160, uniforms: midUniforms)
            var nonZeroTrailSettled = 0
            for y in 0..<160 {
                for x in 65..<225 {
                    let idx = (y * 320 + x) * 4
                    if settledPixels[idx + 3] > 2 {
                        nonZeroTrailSettled += 1
                    }
                }
            }
            XCTAssertEqual(nonZeroTrailSettled, 0, "Shader \(choice.rawValue) trail must decay to transparent once settled")
        }
    }

    func testAllRepositorySchemasAndExamplesValidateUnderCSchema() throws {
        let repo = Checkout.root
        let docs = repo.appendingPathComponent("docs")
        let schemaURLs = try FileManager.default.contentsOfDirectory(at: docs, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasSuffix(".schema.json") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        XCTAssertGreaterThanOrEqual(schemaURLs.count, 18)

        var schemas: [String: Any] = [:]
        for url in schemaURLs {
            let text = try String(contentsOf: url, encoding: .utf8)
                .replacingOccurrences(of: "\\\\u0000", with: "\\\\x00")
            schemas[url.lastPathComponent] = try JSONSerialization.jsonObject(with: Data(text.utf8))
        }

        let instances: [(String, String, Any)] = [
            ("dev-default", "developer.schema.json", ["format": "fugue-developer-v1", "enabled": true, "cursorShadersEnabled": true, "cursorShader": "blaze"]),
            ("dev-example", "developer.schema.json", try JSONSerialization.jsonObject(with: Data(contentsOf: docs.appendingPathComponent("examples/developer.json")))),
            ("pane-behavior", "pane-behavior.schema.json", ["format": "fugue-pane-behavior-v1", "focusFollowsMouse": true, "highlightActivePane": true, "highlightColor": "custom", "customHighlightHex": "#3498DB", "highlightOpacity": 0.75, "highlightAnimation": "move"]),
            ("selection", "terminal-selection.schema.json", ["format": "fugue-terminal-selection-v1", "copyOnSelection": true, "roundedCorners": true, "playAnimationOnCopy": true, "foreground": "theme", "background": "theme"]),
            ("lc-example", "local-control.schema.json", try JSONSerialization.jsonObject(with: Data(contentsOf: docs.appendingPathComponent("examples/local-control.json")))),
            ("lc-rename", "local-control.schema.json", try JSONSerialization.jsonObject(with: Data(contentsOf: docs.appendingPathComponent("examples/local-control-rename.json")))),
            ("lc-version", "local-control.schema.json", ["op": "version"]),
            ("lc-actions", "local-control.schema.json", ["op": "actions"]),
            ("lc-do", "local-control.schema.json", ["op": "do", "action": "echo_task", "args": ["count": 2]]),
            ("lc-move", "local-control.schema.json", ["op": "move", "block": "block:11111111-1111-1111-1111-111111111111", "target": "block:22222222-2222-2222-2222-222222222222", "direction": "right", "ratio": 40, "focus": true]),
            ("lc-swap", "local-control.schema.json", ["op": "swap", "block": "block:11111111-1111-1111-1111-111111111111", "target": "block:22222222-2222-2222-2222-222222222222"]),
            ("lc-resize", "local-control.schema.json", ["op": "resize", "direction": "left", "amount": 5]),
            ("lc-block-inspect", "local-control.schema.json", ["op": "block-inspect", "block": "block:11111111-1111-1111-1111-111111111111"]),
            ("lc-win-rename", "local-control.schema.json", ["op": "window-rename", "window": "window:11111111-1111-1111-1111-111111111111", "text": "logs"]),
            ("lc-win-close", "local-control.schema.json", ["op": "window-close", "window": "window:11111111-1111-1111-1111-111111111111"]),
            ("lc-focus-idx", "local-control.schema.json", ["op": "focus", "index": 2]),
            ("lc-call", "local-control.schema.json", ["op": "call", "method": "session.new_split", "args": ["direction": "horizontal", "side": "after", "layout": ["block": ["flavor": "com.superlogical.terminal.shell"]]]]),
            ("lc-events", "local-control.schema.json", ["op": "events", "session": "session:11111111-1111-1111-1111-111111111111", "scope": "session"]),
            ("lcr-version", "local-control-response.schema.json", ["ok": true, "protocol": 1, "version": "0.1.0", "build": "1", "app_pid": 1234]),
            ("lcr-inspect", "local-control-response.schema.json", ["ok": true, "protocol": 1, "block_id": "block:11111111-1111-1111-1111-111111111111", "window_id": "window:22222222-2222-2222-2222-222222222222", "session_id": "session:33333333-3333-3333-3333-333333333333", "title": "zsh", "cwd": "/tmp", "starting": false, "exited": NSNull(), "screen": "primary", "mouse_tracking": 0, "focused": true, "zoomed": false, "floating": false]),
            ("lcr-actions", "local-control-response.schema.json", ["ok": true, "protocol": 1, "actions": [["name": "pane.balance", "origin": "builtin", "title": "Balance Splits", "category": "Pane", "shortcut": "", "has_schema": false]]]),
            ("lcr-do", "local-control-response.schema.json", ["ok": true, "protocol": 1, "action": "echo_task", "origin": "lua", "handled": true, "result": ["doubled": 6]]),
            ("lcr-call", "local-control-response.schema.json", ["ok": true, "protocol": 1, "result": ["window_id": "window:11111111-1111-1111-1111-111111111111", "block_ids": ["block:22222222-2222-2222-2222-222222222222"]]]),
            ("lcr-events", "local-control-response.schema.json", ["ok": true, "protocol": 1, "scope": "session", "session_id": "session:11111111-1111-1111-1111-111111111111", "label": "work"])
        ]
        let checks = instances.map { ["id": $0.0, "schema": $0.1, "instance": $0.2] as [String: Any] }
        let response = JSONSchemaValidator.evaluateJSONObject(["schemas": schemas, "checks": checks])
        XCTAssertNil(response["error"] as? String)
        let schemaErrors = (response["schema_errors"] as? [String: String]) ?? [:]
        for (name, err) in schemaErrors {
            XCTAssertEqual(err, "", "Schema \(name) failed Draft 2020-12 compilation: \(err)")
        }
        let results = (response["results"] as? [String: String]) ?? [:]
        for (checkID, _, _) in instances {
            XCTAssertEqual(results[checkID], "", "Instance \(checkID) failed schema validation: \(results[checkID] ?? "missing")")
        }
    }
}
