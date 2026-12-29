import AppKit
import CTerminal
import Darwin
import FugueConfigurationValue
import XCTest
import FugueControlProtocol
@testable import Fugue
import FugueFoundation
import FugueTestDefaults

final class Wave1AppWorkspaceTests: XCTestCase {
    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        _ = NSApp.setActivationPolicy(.prohibited)
    }

    // MARK: - 1. Ordered Startup & Bounded Async Shutdown

    @MainActor
    func testOrderedLaunchPhasesRestoreSessionsBeforeStartingFeishuBridge() {
        var events: [String] = []
        AppDelegate.runOrderedLaunchPhases(
            forcedWindow: false,
            showOnLaunch: true,
            prepareBridge: { events.append("prepareBridge") },
            restoreSavedSessions: {
                events.append("restoreSavedSessions")
                return true
            },
            openDefaultWindow: { events.append("openDefaultWindow") },
            startBridge: { events.append("startBridge") }
        )
        XCTAssertEqual(events, ["prepareBridge", "restoreSavedSessions", "startBridge"])

        var fallbackEvents: [String] = []
        AppDelegate.runOrderedLaunchPhases(
            forcedWindow: false,
            showOnLaunch: true,
            prepareBridge: { fallbackEvents.append("prepareBridge") },
            restoreSavedSessions: {
                fallbackEvents.append("restoreSavedSessions")
                return false
            },
            openDefaultWindow: { fallbackEvents.append("openDefaultWindow") },
            startBridge: { fallbackEvents.append("startBridge") }
        )
        XCTAssertEqual(fallbackEvents, ["prepareBridge", "restoreSavedSessions", "openDefaultWindow", "startBridge"])

        // When showOnLaunch is false (and no forced window flag), startup must stay silent:
        // neither restoreSavedSessions nor openDefaultWindow should run (so the snapshot is preserved).
        var silentEvents: [String] = []
        AppDelegate.runOrderedLaunchPhases(
            forcedWindow: false,
            showOnLaunch: false,
            prepareBridge: { silentEvents.append("prepareBridge") },
            restoreSavedSessions: {
                silentEvents.append("restoreSavedSessions")
                return true
            },
            openDefaultWindow: { silentEvents.append("openDefaultWindow") },
            startBridge: { silentEvents.append("startBridge") }
        )
        XCTAssertEqual(silentEvents, ["prepareBridge", "startBridge"])

        // Explicit CLI launch flags (--cwd / --demo / etc.) override showOnLaunch == false.
        var forcedEvents: [String] = []
        AppDelegate.runOrderedLaunchPhases(
            forcedWindow: true,
            showOnLaunch: false,
            prepareBridge: { forcedEvents.append("prepareBridge") },
            restoreSavedSessions: {
                forcedEvents.append("restoreSavedSessions")
                return true
            },
            openDefaultWindow: { forcedEvents.append("openDefaultWindow") },
            startBridge: { forcedEvents.append("startBridge") }
        )
        XCTAssertEqual(forcedEvents, ["prepareBridge", "openDefaultWindow", "startBridge"])
    }

    @MainActor
    func testApplicationShouldTerminateFinalizesFeishuBeforeClosingModels() throws {
        let suite = TestDefaults.name("fugue-shutdown-order-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removeTestSuite(named: suite) }

        let delegate = AppDelegate()
        delegate.preferencesOverride = defaults
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        let window = WorkspaceWindow(model: model)
        delegate.windows = [window]
        defer { window.close() }

        var observedModelOpenDuringFinalization = false
        var replyCount = 0
        var repliedAllow: Bool?
        let replied = expectation(description: "termination reply")
        delegate.replyToTermination = { _, allow in
            replyCount += 1
            repliedAllow = allow
            replied.fulfill()
        }
        delegate.shutdownFinalizationDeadline = 1.5
        delegate.feishuShutdownFinalizer = {
            try? await Task.sleep(nanoseconds: 50_000_000)
            observedModelOpenDuringFinalization = !model.isClosed
        }

        let decision = delegate.applicationShouldTerminate(NSApp)
        XCTAssertEqual(decision, .terminateLater)
        XCTAssertFalse(model.isClosed, "Models must stay live until async Feishu finalization finishes")

        wait(for: [replied], timeout: 2.0)
        XCTAssertTrue(observedModelOpenDuringFinalization, "Finalizer must observe live unclosed models")
        XCTAssertTrue(model.isClosed, "Models must close after finalization completes")
        XCTAssertEqual(replyCount, 1)
        XCTAssertEqual(repliedAllow, true)
    }

    @MainActor
    func testApplicationShouldTerminateEnforcesBoundedShutdownDeadline() throws {
        let suite = TestDefaults.name("fugue-shutdown-timeout-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removeTestSuite(named: suite) }

        let delegate = AppDelegate()
        delegate.preferencesOverride = defaults
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        let window = WorkspaceWindow(model: model)
        delegate.windows = [window]
        defer { window.close() }

        var replyCount = 0
        var taskWasCancelled = false
        let replied = expectation(description: "bounded deadline reply")
        delegate.replyToTermination = { _, allow in
            replyCount += 1
            XCTAssertTrue(allow)
            replied.fulfill()
        }
        delegate.shutdownFinalizationDeadline = 0.15
        delegate.feishuShutdownFinalizer = {
            do {
                try await Task.sleep(nanoseconds: 5_000_000_000)
            } catch {
                taskWasCancelled = Task.isCancelled
            }
        }

        let start = ProcessInfo.processInfo.systemUptime
        XCTAssertEqual(delegate.applicationShouldTerminate(NSApp), .terminateLater)
        wait(for: [replied], timeout: 1.5)
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        XCTAssertLessThan(elapsed, 1.0, "Shutdown barrier must enforce the configured deadline")
        XCTAssertTrue(model.isClosed)
        XCTAssertEqual(replyCount, 1)

        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(replyCount, 1, "Late task unwind must never double-reply to termination")
        XCTAssertTrue(taskWasCancelled)
    }

    // MARK: - 2. Session Ownership, No Rogue FeishuBridge, Stable Window Chrome

    @MainActor
    func testCreateSessionFallbackPreservesFeishuBridgeAndNeverCreatesRogueCoordinator() throws {
        let suite = TestDefaults.name("fugue-bridge-fallback-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removeTestSuite(named: suite) }

        let bridge = FeishuBridgeCoordinator(defaults: defaults)
        let store = WorkspaceSessionStore()
        let first = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false, sessionStore: store)
        first.feishuBridge = bridge
        XCTAssertNil(first.sessionFactory)

        let second = first.createSession(name: "Second", cwd: "/tmp", startShell: false, select: false)
        defer { first.closeAll(); second.closeAll() }

        XCTAssertTrue(second.feishuBridge === bridge, "Fallback createSession must propagate feishuBridge")
        XCTAssertTrue(second.resolvedFeishuBridge === bridge, "resolvedFeishuBridge must reuse the shared coordinator")
    }

    @MainActor
    func testInjectedSessionRegistryResolvesCrossWindowSessionsWithoutAppDelegate() throws {
        final class StubRegistry: WorkspaceSessionRegistry {
            var models: [WorkspaceModel] = []
            var hostMap: [UUID: WorkspaceWindow] = [:]
            var openedWindows = 0
            @MainActor var bridge: FeishuBridgeCoordinator?

            var allLiveModels: [WorkspaceModel] { models.filter { !$0.isClosed } }
            func hostWindow(for model: WorkspaceModel) -> WorkspaceWindow? { hostMap[model.controlID] }
            @MainActor var sharedFeishuBridge: FeishuBridgeCoordinator? { bridge }
            func openNewWindow() { openedWindows += 1 }
        }

        let suite = TestDefaults.name("fugue-registry-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removeTestSuite(named: suite) }

        let registry = StubRegistry()
        let sharedBridge = FeishuBridgeCoordinator(defaults: defaults)
        registry.bridge = sharedBridge

        let storeA = WorkspaceSessionStore(); storeA.registry = registry
        let storeB = WorkspaceSessionStore(); storeB.registry = registry
        let modelA = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false, sessionStore: storeA, sessionRegistry: registry)
        let modelB = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false, sessionStore: storeB, sessionRegistry: registry)
        let modelBHidden = modelB.createSession(name: "HiddenB", cwd: "/tmp", startShell: false, select: false)
        let winA = WorkspaceWindow(model: modelA)
        let winB = WorkspaceWindow(model: modelB)
        defer { winA.close(); winB.close() }

        registry.models = [modelA, modelB, modelBHidden]
        registry.hostMap = [
            modelA.controlID: winA,
            modelB.controlID: winB,
            modelBHidden.controlID: winB,
        ]

        XCTAssertTrue(modelA.resolvedFeishuBridge === sharedBridge, "Registry should supply shared FeishuBridge without creating a rogue instance")

        let discovered = WorkspaceSessionDirectory.openWorkspaces(including: modelA)
        XCTAssertTrue(discovered.contains { $0.controlID == modelBHidden.controlID })

        modelA.selectSession(modelBHidden.controlID)
        XCTAssertTrue(winB.model === modelBHidden, "Cross-window session selection must route via injected SessionRegistry")
    }

    func testWindowSetActiveSessionPreservesHostingIdentityAndSyncsChromeState() throws {
        let suite = TestDefaults.name("fugue-chrome-state-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removeTestSuite(named: suite) }

        let store = WorkspaceSessionStore()
        let sessionA = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false, sessionStore: store)
        let sessionB = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false, sessionStore: store)
        let window = WorkspaceWindow(model: sessionA)
        defer { window.close(); sessionA.closeAll(); sessionB.closeAll() }

        let initialHost = try XCTUnwrap(window.workspaceHostingView)
        sessionA.tabStyle = .left
        sessionA.paneStyle = .compact
        sessionA.sidebarVisible = true
        _ = sessionA.resizeSidebar(to: 240, persist: false)
        sessionA.sidebarFilterQuery = "api"
        sessionA.sidebarFilterExpanded = true
        sessionA.sidebarShowsActivity = true

        window.setActiveSession(sessionB)
        XCTAssertTrue(window.workspaceHostingView === initialHost, "Switching sessions must keep the NSHostingView identity intact")
        XCTAssertTrue(window.chromeState.activeSession === sessionB)
        XCTAssertEqual(sessionB.tabStyle, .left)
        XCTAssertEqual(sessionB.paneStyle, .compact)
        XCTAssertEqual(sessionB.sidebarVisible, true)
        XCTAssertEqual(sessionB.sidebarFilterQuery, "api")
        XCTAssertEqual(sessionB.sidebarFilterExpanded, true)
        XCTAssertEqual(sessionB.sidebarShowsActivity, true)
    }

    // MARK: - 3. Shared UnixLineControlServer, DebugControlServer & LocalControl Hardening

    #if DEBUG
    func testDebugControlServerUsesSharedUnixLineTransportAndRespondsToHello() throws {
        let dir = URL(fileURLWithPath: "/tmp/fugue-debug-srv-" + String(UUID().uuidString.prefix(8)))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }

        let delegate = AppDelegate()
        let path = dir.appendingPathComponent("debug.sock").path
        let server = try DebugControlServer(path: path, delegate: delegate)
        defer { server.stop() }

        XCTAssertTrue(UnixLineControlServer.owned(path, type: S_IFSOCK))

        let replied = expectation(description: "debug hello reply")
        var response: [String: Any]?
        DispatchQueue.global().async {
            do {
                var address = try UnixLineControlServer.address(path)
                let fd = socket(AF_UNIX, SOCK_STREAM, 0)
                XCTAssertGreaterThanOrEqual(fd, 0)
                defer { Darwin.close(fd) }
                UnixLineControlServer.configure(fd)
                let connected = withUnsafePointer(to: &address) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                    }
                }
                XCTAssertEqual(connected, 0)
                XCTAssertTrue(UnixLineControlServer.verifyPeerSameUser(fd))
                try UnixLineControlServer.writeAll(Data("{\"op\":\"hello\"}\n".utf8), to: fd)
                let raw = try UnixLineControlServer.read(fd, maximum: LocalControlSocket.maximumResponse)
                response = try JSONSerialization.jsonObject(with: raw) as? [String: Any]
            } catch {
                XCTFail("DebugControlServer hello failed: \(error)")
            }
            replied.fulfill()
        }
        wait(for: [replied], timeout: 5.0)
        XCTAssertEqual(response?["ok"] as? Bool, true)
        XCTAssertEqual(response?["protocol"] as? Int, DebugControlServer.version)
        XCTAssertEqual(response?["debug"] as? Bool, true)
    }
    #endif

    func testLocalControlValidatedOperationEliminatesValidationDrift() throws {
        let sendReq = LocalControlRequest(op: "send", text: "hi")
        if case let .send(text) = try sendReq.validatedOperation() {
            XCTAssertEqual(text, "hi")
        } else {
            XCTFail("Expected .send")
        }

        let moveReq = LocalControlRequest(op: "move", block: "block:a", target: "block:b", direction: "left", ratio: 40, focus: false)
        if case let .move(source, target, direction, ratio, focus) = try moveReq.validatedOperation() {
            XCTAssertEqual(source, "block:a")
            XCTAssertEqual(target, "block:b")
            XCTAssertEqual(direction, .left)
            XCTAssertEqual(ratio, 40)
            XCTAssertFalse(focus)
        } else {
            XCTFail("Expected .move")
        }

        XCTAssertThrowsError(try LocalControlRequest(op: "move", block: "block:a").validatedOperation())
        XCTAssertThrowsError(try LocalControlRequest(op: "resize").validatedOperation())
        XCTAssertThrowsError(try LocalControlRequest(op: "call").validatedOperation())
        XCTAssertThrowsError(try LocalControlRequest(op: "do").validatedOperation())
    }

    // MARK: - 4. Foundation, Theme, Selectors & FugueEventBus Hygiene

    func testPOSIXShellQuotingHelpersCoverAllEdgeCases() {
        XCTAssertEqual(POSIXShell.quote("plain"), "'plain'")
        XCTAssertEqual(POSIXShell.quote("it's here"), "'it'\\''s here'")
        XCTAssertEqual(POSIXShell.quoteANSI("line1\nline2\t'q'\\"), "$'line1\\nline2\\t\\'q\\'\\\\'")
        XCTAssertEqual(POSIXShell.quoteANSI("no-control"), "'no-control'")
        // Typed into a terminal a raw control character is a keystroke (Ctrl-C, an escape sequence).
        XCTAssertEqual(POSIXShell.quoteANSI("a\u{3}b\u{1b}[31m"), "$'a\\x03b\\x1b[31m'")
        XCTAssertFalse(POSIXShell.quoteANSI("x\u{7f}y\u{85}z").unicodeScalars.contains { $0.properties.generalCategory == .control })

        XCTAssertEqual(POSIXShell.quoteIfNeeded(""), "''")
        XCTAssertEqual(POSIXShell.quoteIfNeeded("gpt-6.1-sol"), "gpt-6.1-sol")
        XCTAssertEqual(POSIXShell.quoteIfNeeded("vendor/gpt-6-luna"), "vendor/gpt-6-luna")
        XCTAssertEqual(POSIXShell.quoteIfNeeded("claude-opus-5-5[1m]"), "'claude-opus-5-5[1m]'")
        XCTAssertEqual(POSIXShell.quoteIfNeeded("中文"), "'中文'")

        XCTAssertEqual(POSIXShell.quoteArgument("--model=gpt-5"), "--model=gpt-5")
        XCTAssertEqual(POSIXShell.quoteArgument("--prompt=hello world"), "--prompt='hello world'")
        XCTAssertEqual(POSIXShell.quoteArgument("=leading"), "'=leading'")
        XCTAssertEqual(POSIXShell.join(["echo", "--msg=a b", "it's"]), "echo --msg='a b' 'it'\\''s'")
    }

    func testLockedCachesSupportGetOrInsertAndPruneExpired() {
        let lru = LockedLRUCache<String, Int>(capacity: 2)
        var calls = 0
        XCTAssertEqual(lru.getOrInsert("a") { calls += 1; return 10 }, 10)
        XCTAssertEqual(lru.getOrInsert("a") { calls += 1; return 99 }, 10)
        XCTAssertEqual(calls, 1)

        var clock: TimeInterval = 50.0
        let ttl = LockedTTLCache<String, String>(capacity: 4, defaultTTL: 10.0, now: { clock })
        XCTAssertEqual(ttl.getOrInsert("fresh") { "v1" }, "v1")
        ttl.set("short", for: "expiring", ttl: 2.0)
        clock = 53.0
        XCTAssertEqual(ttl.pruneExpired(), 1)
        XCTAssertEqual(ttl.count, 1)
        XCTAssertEqual(ttl.value(for: "fresh"), "v1")
        XCTAssertNil(ttl.value(for: "expiring"))
    }

    func testLockedTTLCacheGetOrInsertSkipsCachingAcrossInvalidateAll() {
        let clock: TimeInterval = 100.0
        let ttl = LockedTTLCache<String, String>(capacity: 4, defaultTTL: 30.0, now: { clock })

        // Reentrant invalidation while `compute` is running outside the lock must not cache the stale value.
        let stale = ttl.getOrInsert("k") {
            ttl.invalidateAll()
            return "stale-value"
        }
        XCTAssertEqual(stale, "stale-value")
        XCTAssertNil(ttl.value(for: "k"))
        XCTAssertEqual(ttl.count, 0)

        // Concurrent invalidation from another thread during `compute` must likewise skip caching.
        let enteredCompute = DispatchSemaphore(value: 0)
        let invalidated = DispatchSemaphore(value: 0)
        let finished = expectation(description: "concurrent getOrInsert finished")
        var concurrentResult: String?

        DispatchQueue.global().async {
            concurrentResult = ttl.getOrInsert("concurrent") {
                enteredCompute.signal()
                invalidated.wait()
                return "pre-invalidation"
            }
            finished.fulfill()
        }

        XCTAssertEqual(enteredCompute.wait(timeout: .now() + 5.0), .success)
        ttl.invalidateAll()
        invalidated.signal()
        wait(for: [finished], timeout: 5.0)

        XCTAssertEqual(concurrentResult, "pre-invalidation")
        XCTAssertNil(ttl.value(for: "concurrent"))
        XCTAssertEqual(ttl.count, 0)

        // Subsequent getOrInsert after invalidation caches normally under the new epoch.
        XCTAssertEqual(ttl.getOrInsert("concurrent") { "post-invalidation" }, "post-invalidation")
        XCTAssertEqual(ttl.value(for: "concurrent"), "post-invalidation")
        XCTAssertEqual(ttl.count, 1)
    }

    func testJSONSchemaValidatorUsesTypedValidationFailureKindsWithoutRegexes() throws {
        let schema: ConfigurationValue = .object([
            "type": .string("object"),
            "required": .array([.string("a"), .string("b")]),
            "additionalProperties": .bool(false),
            "properties": .object([
                "a": .object(["type": .string("integer")]),
                "b": .object(["type": .string("string")]),
            ]),
        ])
        let compiled = try JSONSchemaValidator.compile(schema)

        let typeFail = try XCTUnwrap(compiled.validate(.object(["a": .string("oops"), "b": .string("ok")])))
        XCTAssertEqual(typeFail.kind, .typeMismatch(got: "string", want: "integer"))

        let missingFail = try XCTUnwrap(compiled.validate(.object([:])))
        XCTAssertEqual(missingFail.kind, .missingRequiredProperties(["a", "b"]))

        let extraFail = try XCTUnwrap(compiled.validate(.object(["a": .number(1), "b": .string("ok"), "z": .bool(true)])))
        XCTAssertEqual(extraFail.kind, .unexpectedAdditionalProperties(["z"]))

        let eval = JSONSchemaValidator.evaluate(
            schemas: ["s": schema],
            checks: [
                .init(id: "type", schema: "s", instance: .object(["a": .string("oops"), "b": .string("ok")])),
                .init(id: "missing", schema: "s", instance: .object([:])),
                .init(id: "extra", schema: "s", instance: .object(["a": .number(1), "b": .string("ok"), "z": .bool(true)])),
            ]
        )
        XCTAssertEqual(eval.results["type"], #""a" must be integer, not string"#)
        XCTAssertEqual(eval.results["missing"], #"missing required properties "a", "b""#)
        XCTAssertEqual(eval.results["extra"], #"unknown property "z""#)
    }

    func testTypedNativeEditingSelectorsMatchStandardObjCSelectors() {
        XCTAssertEqual(NSStringFromSelector(NativeEditingSelectors.undo), "undo:")
        XCTAssertEqual(NSStringFromSelector(NativeEditingSelectors.redo), "redo:")
    }

    func testThemeRolesHandleIncompleteDictionariesSafely() {
        let partial = WorkspaceTheme(
            id: "custom-partial",
            name: "Partial",
            appearance: "dark",
            colors: ["background": 0x102030],
            ansi: Array(repeating: 0, count: 16),
            paletteGenerate: false,
            paletteHarmonious: false,
            nativeRolesMeasured: false
        )
        let roles = partial.resolvedRoles
        XCTAssertEqual(roles.background, 0x102030)
        XCTAssertEqual(partial.vtColors.background, 0x102030)
        let draft = ThemeEditorDraft(theme: partial, name: "Partial Draft")
        XCTAssertEqual(draft.baseColors.background, 0x102030)
        XCTAssertEqual(draft.basic["background"], 0x102030)
    }

    func testFugueEventBusChainsPaneHooksAndSkipsSnapshotDiffsForUIOnlyToggles() throws {
        let suite = TestDefaults.name("fugue-bus-hardening-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removeTestSuite(named: suite) }

        let delegate = AppDelegate()
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        model.newTab(command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"]))
        let window = WorkspaceWindow(model: model)
        delegate.windows = [window]
        defer { window.close() }

        let bus = FugueEventBus.shared
        bus.modelsProvider = { [weak delegate] in delegate?.allLiveModels ?? [] }

        // Test chaining on a fresh pane before attach.
        let pane = try TerminalPane(cwd: "/tmp", shell: "/usr/bin/true")
        defer { pane.close() }

        var preBellCount = 0
        var preProgressArgs: [(Int, Int)] = []
        var preClipboard: [String] = []
        pane.onBell = { preBellCount += 1 }
        pane.onProgressReport = { state, progress in preProgressArgs.append((state, progress)) }
        pane.onClipboardWritten = { text in preClipboard.append(text) }

        bus.attach(pane, model: model)
        // Second attach must be idempotent (must not double-wrap callbacks).
        bus.attach(pane, model: model)

        pane.onBell?()
        pane.onProgressReport?(1, 55)
        pane.onClipboardWritten?("copied")

        XCTAssertEqual(preBellCount, 1, "Pre-existing onBell callback must be chained, not clobbered or duplicated")
        XCTAssertEqual(preProgressArgs.count, 1)
        XCTAssertEqual(preProgressArgs.first?.0, 1)
        XCTAssertEqual(preProgressArgs.first?.1, 55)
        XCTAssertEqual(preClipboard, ["copied"])

        // Subscribe and verify UI-only @Published mutations do NOT schedule snapshot diffs.
        var delivered: [FugueEvent] = []
        let sub = bus.subscribe(.all) { delivered.append($0) }
        defer { bus.unsubscribe(sub) }

        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        let refreshesBeforeUI = bus.snapshotRefreshCount

        model.showPalette = true
        model.showPalette = false
        model.sidebarFilterQuery = "needle"
        model.sidebarFilterExpanded = false
        model.fontSize = 14
        model.updateWindowActivity(active: true)
        model.updateWindowActivity(active: false)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertEqual(bus.snapshotRefreshCount, refreshesBeforeUI, "UI-only @Published mutations must not trigger layout snapshot diffs")

        // Structural mutation MUST still trigger a refresh and emit the event.
        _ = try model.setTabLabel(try XCTUnwrap(model.selectedTab), label: "structural")
        let deadline = Date().addingTimeInterval(2.0)
        while Date() < deadline, !delivered.contains(where: { $0.type == "window_label_changed" }) {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertGreaterThan(bus.snapshotRefreshCount, refreshesBeforeUI)
        XCTAssertTrue(delivered.contains { $0.type == "window_label_changed" })
    }
}
