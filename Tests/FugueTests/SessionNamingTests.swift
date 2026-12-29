import AppKit
import FugueCodingAgents
import XCTest
import FugueControlProtocol
@testable import Fugue
import FugueTestDefaults

final class SessionNamingTests:XCTestCase {
    func testSetupDefaultsOffPreservesChoiceAndExplicitDisableUpdatesSharedGuideAndHook()throws {
        let root=URL(fileURLWithPath:"/tmp/fugue-naming-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false);defer{try?FileManager.default.removeItem(at:root)}
        let installer=AgentIntegrationInstaller(.init(root:root,project:false,cli:URL(fileURLWithPath:"/tmp/fugue"),environment:[:]))
        _ = try installer.change(install:true,agents:CodingAgent.allCases)
        XCTAssertFalse(installer.status().harnesses.contains{$0.session_naming})
        _ = try installer.change(install:true,agents:CodingAgent.allCases,sessionNaming:true)
        XCTAssertTrue(installer.status().harnesses.allSatisfy{$0.session_naming})
        let preserved=try installer.change(install:true,agents:CodingAgent.allCases)
        XCTAssertTrue(preserved.steps.allSatisfy{["unchanged","skipped"].contains($0.change)})
        let hook=try String(contentsOf:root.appendingPathComponent(".codex/hooks.json"))
        XCTAssertTrue(hook.contains("--feature-session-naming=true"))
        try FileManager.default.removeItem(at:root.appendingPathComponent(".claude/skills/fugue/SKILL.md"))
        try FileManager.default.removeItem(at:root.appendingPathComponent(".codex"))
        _ = try installer.change(install:true)
        XCTAssertTrue(installer.status().harnesses.allSatisfy{$0.session_naming})
        _ = try installer.change(install:true,sessionNaming:false)
        XCTAssertFalse(installer.status().harnesses.contains{$0.session_naming})
        _ = try installer.change(install:true,agents:CodingAgent.allCases,sessionNaming:false)
        XCTAssertFalse(installer.status().harnesses.contains{$0.session_naming})
        XCTAssertTrue(installer.status().harnesses.allSatisfy{$0.items.allSatisfy{["current","unsupported"].contains($0.state)}})
        let navigation=SettingsNavigation();navigation.query="name tabs"
        XCTAssertEqual(navigation.results.first?.id,"session-naming");XCTAssertEqual(navigation.results.first?.page,.integrations)
        navigation.query="name sessions"
        XCTAssertEqual(navigation.results.first?.id,"session-naming")
    }

    func testAutoNamingTargetsTabAndNeverRenamesSession() throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let domain = TestDefaults.name("fugue-tab-auto-name-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(domain))
        defer { defaults.removeTestSuite(named: domain) }

        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        _ = try model.setWorkspaceName("DemoWorkspace")
        model.newTab(command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"]))
        let window = WorkspaceWindow(model: model)
        let delegate = AppDelegate()
        delegate.windows = [window]
        defer { for w in delegate.windows.reversed() { w.close() } }

        let pane = try XCTUnwrap(model.focusedPane)
        let tab = try XCTUnwrap(model.currentTab)
        let router = LocalControlRouter(delegate)

        let unnamedWhoami = try router.handle(LocalControlRequest(op: "whoami", block: pane.id.uuidString))
        XCTAssertEqual(unnamedWhoami["window_label"] as? String, "")

        let hookText = try XCTUnwrap(
            LocalControlCommand.sessionStartOutput(whoami: unnamedWhoami, agent: .claude, naming: true)
        )
        XCTAssertTrue(hookText.contains("fugue window rename"))
        XCTAssertTrue(hookText.contains("Never rename\nthe session/workspace (`fugue session rename`) unless the user explicitly asks."))
        XCTAssertFalse(hookText.contains("window_label:"))

        // Renaming the tab via window-rename updates only the tab label and leaves the session name untouched.
        _ = try router.handle(LocalControlRequest(op: "window-rename", window: "window:" + tab.id.uuidString, text: "fix-login-redirect"))
        XCTAssertEqual(model.currentTab?.label, "fix-login-redirect")
        XCTAssertEqual(model.workspaceName, "DemoWorkspace")

        let namedWhoami = try router.handle(LocalControlRequest(op: "whoami", block: pane.id.uuidString))
        XCTAssertEqual(namedWhoami["window_label"] as? String, "fix-login-redirect")
        let namedHookText = try XCTUnwrap(
            LocalControlCommand.sessionStartOutput(whoami: namedWhoami, agent: .claude, naming: true)
        )
        XCTAssertTrue(namedHookText.contains("window_label: fix-login-redirect"))

        let guide = try AgentNamingGuidance.guide(enabled: true)
        XCTAssertTrue(guide.contains("## Name the tab"))
        XCTAssertTrue(guide.contains("fugue whoami --json"))
        XCTAssertTrue(guide.contains("fugue window rename 'fix-login-redirect'"))
        XCTAssertFalse(guide.contains("fugue session rename session:FULL-UUID"))
    }
    func testRenameUpdatesTheSessionAndItsWindowTitleWithoutReplacingTerminal()throws {
        _ = NSApplication.shared;NSApp.setActivationPolicy(.prohibited)
        let domain=TestDefaults.name("fugue-name-model-"+UUID().uuidString),defaults=TestDefaults.suite(domain)!
        defer{defaults.removeTestSuite(named: domain)}
        let root=WorkspaceModel(cwd:"/tmp",defaults:defaults,startShell:false)
        let defaultSlug=root.workspaceName
        XCTAssertTrue(WorkspaceSlug.isValidDefault(defaultSlug))
        root.newTab(command:TerminalLaunchCommand(arguments:["/usr/bin/tail","-f","/dev/null"]))
        let first=WorkspaceWindow(model:root),delegate=AppDelegate();delegate.windows=[first];defer{for window in delegate.windows.reversed(){window.close()}}
        let pane=try XCTUnwrap(root.focusedPane),engine=pane.engine,tab=try XCTUnwrap(root.selectedTab)
        pane.title="editor";pane.cwd="/tmp/work"
        let router=LocalControlRouter(delegate)
        let result=try router.handle(LocalControlRequest(op:"rename",block:pane.id.uuidString,text:"  中文 project  "))
        XCTAssertEqual(result["session_id"]as?String,"session:"+root.controlID.uuidString)
        XCTAssertEqual(root.workspaceName,"中文 project")
        XCTAssertEqual(first.title,"\(pane.title) /tmp/work - 中文 project")
        XCTAssertEqual(root.currentTab?.id,tab);XCTAssertEqual(root.focusedPane?.engine,engine)
        XCTAssertThrowsError(try root.setWorkspaceName(String(repeating:"e\u{301}",count:65)))
        XCTAssertThrowsError(try root.setWorkspaceName("a\nb"))
        XCTAssertEqual(try root.setWorkspaceName("a\u{200d}b"),"a\u{200d}b")
        XCTAssertEqual(try root.setWorkspaceName("  "),defaultSlug)
    }
    func testRenameParserUsesLiveInheritedPaneAndExplicitSessionOverridesIt()throws {
        let environment=["FUGUE_SOCKET":"/tmp/app.sock","FUGUE_PANE":UUID().uuidString]
        let inherited=try LocalControlCommand.parse(["session","rename","new task"],environment:environment)
        XCTAssertEqual(inherited.request.op,"rename");XCTAssertEqual(inherited.request.block,environment["FUGUE_PANE"]);XCTAssertEqual(inherited.request.text,"new task")
        let id=UUID().uuidString,explicit=try LocalControlCommand.parse(["session","rename",id,"named"],environment:environment)
        XCTAssertNil(explicit.request.block);XCTAssertEqual(explicit.request.session,id)
        let dashed=try LocalControlCommand.parse(["session","rename","--","--leading-dash"],environment:environment)
        XCTAssertEqual(dashed.request.block,environment["FUGUE_PANE"]);XCTAssertEqual(dashed.request.text,"--leading-dash")
        let explicitDashed=try LocalControlCommand.parse(["session","rename",id,"--","-s"],environment:environment)
        XCTAssertEqual(explicitDashed.request.session,id);XCTAssertEqual(explicitDashed.request.text,"-s")
        XCTAssertEqual(try LocalControlCommand.parse(["send","--","--literal"],environment:environment).request.text,"--literal")
        XCTAssertThrowsError(try LocalControlCommand.parse(["session","rename","-x","named"],environment:environment))
        XCTAssertThrowsError(try LocalControlCommand.parse(["session","rename","-b",id,id,"named"],environment:environment))
    }

    private func allDescendants(of root: NSView) -> [NSView] {
        [root] + root.subviews.flatMap(allDescendants(of:))
    }

    func testInlineSidebarSessionRenameSupportsIMEClickOutsideConfirmationAndEscapeCancel() throws {
        _ = NSApplication.shared
        let previousPolicy = NSApp.activationPolicy()
        if ProcessInfo.processInfo.environment["FUGUE_BACKGROUND_FIXTURE"] == "1" {
            _ = NSApp.setActivationPolicy(.prohibited)
        }
        defer {
            if NSApp.activationPolicy() != previousPolicy {
                _ = NSApp.setActivationPolicy(previousPolicy)
            }
            let drained = expectation(description: "Inline rename test PTYs reaped")
            PTYShutdown.shared.whenFinished { drained.fulfill() }
            wait(for: [drained], timeout: 5)
        }

        let suite = TestDefaults.name("fugue-inline-session-rename-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defaults.set("off", forKey: "animationStyle")
        defaults.set("left", forKey: "tabStyle")
        defer { defaults.removeTestSuite(named: suite) }

        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults)
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.close() }

        let model = window.model
        let root = try XCTUnwrap(window.contentView)
        waitUntil("Terminal mounted") { model.focusedPane?.view?.window === window }
        let terminal = try XCTUnwrap(model.focusedPane?.view)
        let originalName = model.workspaceName

        model.beginInlineSessionRename(model.controlID)
        waitUntil("Inline rename field mounted and focused") {
            model.isInlineRenamingSession && model.isSidebarSessionRenameFocused
        }

        let renameField = try XCTUnwrap(model.sidebarSessionRenameField)
        let editor = try XCTUnwrap(renameField.currentEditor() as? NSTextView)
        XCTAssertTrue(window.firstResponder === editor)
        XCTAssertFalse(window.firstResponder === terminal)
        XCTAssertNotNil(editor.inputContext)
        XCTAssertFalse(editor.inputContext === terminal.inputContext)
        XCTAssertEqual(DebugInputObservation.snapshot(window: window, model: model)["kind"] as? String, "sessionRename")

        // Replace initial selected name via Chinese IME preedit -> commit.
        editor.setMarkedText("ceshi", selectedRange: NSRange(location: 5, length: 0),
                             replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
        XCTAssertTrue(editor.hasMarkedText())
        XCTAssertEqual(model.workspaceName, originalName, "Uncommitted IME preedit must not commit early")
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertTrue(editor.hasMarkedText(), "SwiftUI updates must not clobber active IME preedit")

        editor.insertText("测试会话", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertFalse(editor.hasMarkedText())
        XCTAssertEqual(editor.string, "测试会话")

        let strip = try XCTUnwrap(allDescendants(of: root).compactMap { $0 as? NativeTabStripView }.first(where: \.vertical))

        // Clicking inside the active rename field keeps editing intact and is not swallowed by TabReorderInput.
        let insideWindowPoint = renameField.convert(NSPoint(x: renameField.bounds.midX, y: renameField.bounds.midY), to: nil)
        let insideDown = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: insideWindowPoint, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
        ))
        XCTAssertFalse(strip.tabInput.handle(insideDown))
        model.dismissTransientOverlays(at: root.convert(insideWindowPoint, from: nil))
        XCTAssertTrue(model.isInlineRenamingSession)

        // Clicking the already-selected sidebar tab confirms the rename and restores terminal focus.
        let selectedTab = try XCTUnwrap(model.selectedTab)
        let tabFrame = try XCTUnwrap(strip.tabFrames[selectedTab])
        var localTabPoint = NSPoint(x: tabFrame.midX - 30, y: tabFrame.midY)
        if !strip.host.isFlipped { localTabPoint.y = strip.host.bounds.height - localTabPoint.y }
        let tabWindowPoint = strip.host.convert(localTabPoint, to: nil)
        let tabDown = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: tabWindowPoint, modifierFlags: [], timestamp: 0.01,
            windowNumber: window.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 1
        ))
        let tabUp = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp, location: tabWindowPoint, modifierFlags: [], timestamp: 0.02,
            windowNumber: window.windowNumber, context: nil, eventNumber: 3, clickCount: 1, pressure: 0
        ))
        _ = strip.tabInput.handle(tabDown)
        _ = strip.tabInput.handle(tabUp)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(model.isInlineRenamingSession)
        XCTAssertEqual(model.workspaceName, "测试会话")
        XCTAssertTrue(window.firstResponder === terminal)

        // Clicking blank space outside the rename field (via window.sendEvent) also confirms the rename.
        model.beginInlineSessionRename(model.controlID)
        waitUntil("Second inline rename focused") {
            model.isInlineRenamingSession && model.isSidebarSessionRenameFocused
        }
        let secondEditor = try XCTUnwrap(model.sidebarSessionRenameField?.currentEditor() as? NSTextView)
        secondEditor.insertText("空白处确认", replacementRange: NSRange(location: 0, length: (secondEditor.string as NSString).length))
        let blankSidebarPoint = root.convert(NSPoint(x: 40, y: 12), to: nil)
        let blankDown = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: blankSidebarPoint, modifierFlags: [], timestamp: 0.03,
            windowNumber: window.windowNumber, context: nil, eventNumber: 4, clickCount: 1, pressure: 1
        ))
        window.sendEvent(blankDown)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(model.isInlineRenamingSession)
        XCTAssertEqual(model.workspaceName, "空白处确认")
        XCTAssertTrue(window.firstResponder === terminal)

        // Escape cancels inline rename and preserves the prior session name.
        model.beginInlineSessionRename(model.controlID)
        waitUntil("Third inline rename focused") {
            model.isInlineRenamingSession && model.isSidebarSessionRenameFocused
        }
        let thirdEditor = try XCTUnwrap(model.sidebarSessionRenameField?.currentEditor() as? NSTextView)
        thirdEditor.insertText("将被取消", replacementRange: NSRange(location: 0, length: (thirdEditor.string as NSString).length))
        thirdEditor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(model.isInlineRenamingSession)
        XCTAssertEqual(model.workspaceName, "空白处确认")
        XCTAssertTrue(window.firstResponder === terminal)
    }

    func testCommandPaletteSessionRenameFocusesIMEAndConfirmsOnOutsideClick() throws {
        _ = NSApplication.shared
        let previousPolicy = NSApp.activationPolicy()
        if ProcessInfo.processInfo.environment["FUGUE_BACKGROUND_FIXTURE"] == "1" {
            _ = NSApp.setActivationPolicy(.prohibited)
        }
        defer {
            if NSApp.activationPolicy() != previousPolicy {
                _ = NSApp.setActivationPolicy(previousPolicy)
            }
            let drained = expectation(description: "Palette rename test PTYs reaped")
            PTYShutdown.shared.whenFinished { drained.fulfill() }
            wait(for: [drained], timeout: 5)
        }

        let suite = TestDefaults.name("fugue-palette-session-rename-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defaults.set("off", forKey: "animationStyle")
        defer { defaults.removeTestSuite(named: suite) }

        let window = WorkspaceWindow(directory: "/tmp", defaults: defaults)
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.close() }

        let model = window.model
        let root = try XCTUnwrap(window.contentView)
        waitUntil("Terminal mounted") { model.focusedPane?.view?.window === window }
        let terminal = try XCTUnwrap(model.focusedPane?.view)

        // Simulate opening Command Palette first, moving responder away (e.g. row click), then invoking renameWorkspace().
        model.showPalette = true
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        _ = window.makeFirstResponder(nil)
        model.renameWorkspace()
        waitUntil("Palette search field focused with palette frame recorded") {
            guard let field = model.paletteSearchField,
                  let editor = field.currentEditor() as? NSTextView else { return false }
            return window.firstResponder === editor && model.transientOverlayFrames["palette"] != nil
        }

        let paletteField = try XCTUnwrap(model.paletteSearchField)
        let paletteEditor = try XCTUnwrap(paletteField.currentEditor() as? NSTextView)
        XCTAssertNotNil(paletteEditor.inputContext)
        XCTAssertFalse(paletteEditor.inputContext === terminal.inputContext)

        paletteEditor.setMarkedText("xin", selectedRange: NSRange(location: 3, length: 0),
                                    replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(paletteEditor.hasMarkedText())
        paletteEditor.insertText("新项目", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(model.paletteQuery, "新项目")

        let paletteFrame = try XCTUnwrap(model.transientOverlayFrames["palette"])
        let outsidePoint = NSPoint(x: max(8, paletteFrame.minX - 24), y: paletteFrame.maxY + 40)
        model.dismissTransientOverlays(at: outsidePoint)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(model.showPalette)
        XCTAssertEqual(model.workspaceName, "新项目")
        XCTAssertTrue(window.firstResponder === terminal)

        // Clicking outside with active IME marked text also commits the composed session name.
        model.renameWorkspace()
        waitUntil("Palette re-focused for marked text commit") {
            guard let field = model.paletteSearchField,
                  let editor = field.currentEditor() as? NSTextView else { return false }
            return window.firstResponder === editor
        }
        let secondEditor = try XCTUnwrap(model.paletteSearchField?.currentEditor() as? NSTextView)
        secondEditor.setMarkedText("预编辑会话", selectedRange: NSRange(location: 5, length: 0),
                                    replacementRange: NSRange(location: NSNotFound, length: 0))
        model.dismissTransientOverlays(at: outsidePoint)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(model.showPalette)
        XCTAssertEqual(model.workspaceName, "预编辑会话")

        // Clicking outside an untouched empty palette does not reset a custom session name to default slug.
        model.renameWorkspace()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(model.workspaceRenameDraft, "")
        let outsideWindowPoint = root.convert(outsidePoint, to: nil)
        let outsideClick = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: outsideWindowPoint, modifierFlags: [], timestamp: 0.05,
            windowNumber: window.windowNumber, context: nil, eventNumber: 5, clickCount: 1, pressure: 1
        ))
        window.sendEvent(outsideClick)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(model.showPalette)
        XCTAssertEqual(model.workspaceName, "预编辑会话")
    }

    /// Bug 1 regression: `SessionStart` injects a launch-specific `window_id` that becomes stale
    /// after Fugue restarts and restores the tab with a new UUID. Naming guidance must instruct
    /// agents to omit `window_id` (`fugue window rename <label>`) so Fugue resolves the live
    /// inherited `FUGUE_PANE`, and warn against reusing stale IDs from conversation history.
    func testSessionNamingGuidanceUsesInheritedPaneInsteadOfCachedWindowID() throws {
        let whoami: [String: Any] = [
            "session_id": "session:11111111-1111-1111-1111-111111111111",
            "window_id": "window:22222222-2222-2222-2222-222222222222",
            "block_id": "block:33333333-3333-3333-3333-333333333333",
            "window_label": "getting-started",
        ]
        let hookText = try XCTUnwrap(
            LocalControlCommand.sessionStartOutput(whoami: whoami, agent: .claude, naming: true)
        )
        XCTAssertTrue(hookText.contains("fugue window rename <label>"), hookText)
        XCTAssertFalse(
            hookText.contains("fugue window rename <window_id> <label>"),
            "Guidance must not tell agents to pass a launch-specific window_id that goes stale on restart"
        )
        XCTAssertTrue(hookText.contains("fugue whoami --json"), hookText)
        XCTAssertTrue(
            hookText.localizedCaseInsensitiveContains("restart"),
            "SessionStart output should warn that IDs change across Fugue restarts: \(hookText)"
        )

        let guide = try AgentNamingGuidance.guide(enabled: true)
        let nameSection = try XCTUnwrap(guide.components(separatedBy: "## Name the tab").dropFirst().first)
        XCTAssertTrue(nameSection.contains("fugue window rename 'fix-login-redirect'"), nameSection)
        XCTAssertTrue(nameSection.contains("fugue window rename -- '--leading-dash'"), nameSection)
        XCTAssertFalse(nameSection.contains("fugue window rename window:FULL-UUID"), nameSection)
    }

    /// End-to-end verification of Bug 1 across a Fugue restart when multiple tabs share the exact
    /// same working directory (such as the `Agent` workspace under `AgentScratchpad`):
    /// - Reusing Launch 1's cached `window_id` fails in Launch 2.
    /// - Omitting `window_id` (`fugue window rename <label>`) uses Launch 2's live `FUGUE_PANE`,
    ///   renames ONLY the restored tab even when a sibling same-cwd tab is focused, and leaves the
    ///   sibling tab untouched.
    func testInheritedWindowRenameTargetsRestoredTabAcrossRestartWithSameCWDSiblings() throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let domain = "fugue-restart-rename-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removeTestSuite(named: domain) }

        let sharedDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fugue-same-cwd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: sharedDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sharedDir) }

        // Launch 1: two tabs sharing the exact same cwd.
        let launch1Model = WorkspaceModel(cwd: sharedDir.path, defaults: defaults, startShell: false)
        _ = try launch1Model.setWorkspaceName("Agent")
        _ = launch1Model.newTab(cwd: sharedDir.path,
                                command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"]),
                                label: "Personal-Website")
        _ = launch1Model.newTab(cwd: sharedDir.path,
                                command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"]),
                                label: "getting-started")
        let launch1Window = WorkspaceWindow(model: launch1Model)
        let launch1Delegate = AppDelegate()
        launch1Delegate.windows = [launch1Window]

        let oldTabBWindowID = "window:" + launch1Model.tabs[1].id.uuidString
        let savedSession = try XCTUnwrap(launch1Model.sessionRestoreRecord())
        for w in launch1Delegate.windows.reversed() { w.close() }

        // Launch 2: restore both tabs; all UUIDs are freshly generated. Focus Tab A (sibling).
        let launch2Model = WorkspaceModel(cwd: sharedDir.path, defaults: defaults, startShell: false)
        XCTAssertEqual(launch2Model.restore(savedSession), 2)
        launch2Model.selectTab(launch2Model.tabs[0].id)
        let launch2Window = WorkspaceWindow(model: launch2Model)
        let launch2Delegate = AppDelegate()
        launch2Delegate.windows = [launch2Window]
        defer { for w in launch2Delegate.windows.reversed() { w.close() } }

        let restoredTabA = launch2Model.tabs[0]
        let restoredTabB = launch2Model.tabs[1]
        let restoredTabBPaneID = try XCTUnwrap(restoredTabB.paneIDs.first)
        let router = LocalControlRouter(launch2Delegate)

        // 1. Stale window_id from Launch 1's SessionStart fails in Launch 2.
        let staleCmd = try LocalControlCommand.parse(
            ["window", "rename", oldTabBWindowID, "notebook-weekly-check"],
            environment: ["FUGUE_PANE": restoredTabBPaneID.uuidString]
        )
        XCTAssertThrowsError(try router.handle(staleCmd.request))

        // 2. Omitting window_id (`fugue window rename <label>`) resolves Launch 2's live FUGUE_PANE
        //    and renames ONLY Tab B even though sibling same-cwd Tab A is focused.
        let liveCmd = try LocalControlCommand.parse(
            ["window", "rename", "notebook-weekly-check"],
            environment: ["FUGUE_PANE": restoredTabBPaneID.uuidString]
        )
        let reply = try router.handle(liveCmd.request)
        XCTAssertEqual(reply["window_id"] as? String, "window:" + restoredTabB.id.uuidString)
        XCTAssertEqual(reply["label"] as? String, "notebook-weekly-check")
        XCTAssertEqual(launch2Model.tabs.first { $0.id == restoredTabB.id }?.label, "notebook-weekly-check")
        XCTAssertEqual(launch2Model.tabs.first { $0.id == restoredTabA.id }?.label, "Personal-Website")

        // 3. Labels beginning with `-` work via `--` without passing a window_id.
        let dashedCmd = try LocalControlCommand.parse(
            ["window", "rename", "--", "--leading-dash"],
            environment: ["FUGUE_PANE": restoredTabBPaneID.uuidString]
        )
        let dashedReply = try router.handle(dashedCmd.request)
        XCTAssertEqual(dashedReply["label"] as? String, "--leading-dash")
        XCTAssertEqual(launch2Model.tabs.first { $0.id == restoredTabB.id }?.label, "--leading-dash")
        XCTAssertEqual(launch2Model.tabs.first { $0.id == restoredTabA.id }?.label, "Personal-Website")
    }
}
