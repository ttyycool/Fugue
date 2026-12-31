#if DEBUG
import AppKit
import CTerminal
import CoreGraphics
import Darwin
import os
import SwiftUI
import FugueControlProtocol

enum DebugExecutionMode: String {
    case interactive, background, passive

    init(arguments: [String]) throws {
        let background = arguments.contains("--debug-background"), passive = arguments.contains("--debug-passive")
        guard !(background && passive) else { throw DebugFailure("Choose only one debug execution mode") }
        guard !(background || passive) || arguments.contains("--debug-socket") else {
            throw DebugFailure("Debug execution modes require --debug-socket")
        }
        self = background ? .background : passive ? .passive : .interactive
    }
    var allowsNativeInput: Bool { self == .interactive }
    var activationPolicy: NSApplication.ActivationPolicy {
        switch self {
        case .interactive: return .regular
        case .background: return .prohibited
        case .passive: return .accessory
        }
    }
}

enum DebugHover {
    static var entered: [NSView] = []
    private static func event(_ type: NSEvent.EventType, _ location: NSPoint, _ window: NSWindow) -> NSEvent? {
        type == .mouseMoved
            ? NSEvent.mouseEvent(with: .mouseMoved, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0)
            : NSEvent.enterExitEvent(with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil)
    }
    static func enter(_ view: NSView, at location: NSPoint, in window: NSWindow) {
        guard let entered = event(.mouseEntered, location, window) else { return }
        view.mouseEntered(with: entered)
        if view is PaneHeaderView, let moved = event(.mouseMoved, location, window) { view.mouseMoved(with: moved) }
    }
    static func exit(_ view: NSView) {
        guard let window = view.window, let exited = event(.mouseExited, .zero, window) else { return }
        view.mouseExited(with: exited)
    }
}

/// Responder-level replay for this explicit debug instance. No global event is
/// posted; physical trackpad delivery remains a separate native acceptance gate.
private final class DebugGestureEvent: NSEvent {
    let owner: NSWindow, kind: String, travelX: CGFloat, travelY: CGFloat, gesturePhase: NSEvent.Phase
    init(window: NSWindow, kind: String, x: Double, y: Double, phase: NSEvent.Phase) {
        owner = window; self.kind = kind; travelX = CGFloat(x); travelY = CGFloat(y); gesturePhase = phase
        super.init()
    }
    required init?(coder: NSCoder) { return nil }
    override var window: NSWindow? { owner }
    override var windowNumber: Int { owner.windowNumber }
    override var type: NSEvent.EventType { kind == "pinch" ? .magnify : .scrollWheel }
    override var magnification: CGFloat { travelX }
    override var scrollingDeltaX: CGFloat { travelX }
    override var scrollingDeltaY: CGFloat { travelY }
    override var phase: NSEvent.Phase { gesturePhase }
    override var momentumPhase: NSEvent.Phase { [] }
    override var hasPreciseScrollingDeltas: Bool { true }
    override var modifierFlags: NSEvent.ModifierFlags { [] }
}

/// Independent of the main queue, to distinguish main-loop stalls from a
/// process-wide scheduling pause. No view access or forced layout occurs here.
final class DebugSampleHeartbeat {
    private let lock = OSAllocatedUnfairLock<Void>()
    private let timer: DispatchSourceTimer
    private let start: Double
    private var previous: Double
    private var maximumGap = 0.0
    private var times: [Double] = []
    private var stopped = false

    init(start: Double, interval: Double) {
        self.start = start; previous = start
        timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "fugue.debug.heartbeat", qos: .userInitiated))
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let now = ProcessInfo.processInfo.systemUptime
            self.lock.lock(); defer { self.lock.unlock() }
            guard !self.stopped else { return }
            self.maximumGap = max(self.maximumGap, now - self.previous); self.previous = now
            if self.times.count < 1_000 { self.times.append(now - self.start) }
        }
        timer.resume()
    }
    deinit { timer.cancel() }
    func stop() -> [String: Any] {
        lock.lock(); defer { lock.unlock() }
        stopped = true; timer.cancel()
        return ["elapsed": times, "maxCallbackGap": maximumGap]
    }
}

/// Bounded phase marks for an explicitly sampled main-thread model operation.
final class DebugActionTrace {
    static var current: DebugActionTrace? {
        get { Thread.current.threadDictionary["fugue.debug.actionTrace"] as? DebugActionTrace }
        set { Thread.current.threadDictionary["fugue.debug.actionTrace"] = newValue }
    }
    let start: Double
    private(set) var phases: [[String: Any]] = []
    init(start: Double) { self.start = start }
    func mark(_ name: String) {
        if phases.count < 64 { phases.append(["phase": name, "elapsed": ProcessInfo.processInfo.systemUptime - start]) }
    }
}

/// Opt-in, same-user IPC for one debug application's own windows. No global input.
final class DebugControlServer {
    @MainActor private static var rejectedHostProbe = false
    static let version = 1
    #if FUGUE_DEBUG_OPTIMIZED
    private static let buildProfile = "optimized-debug"
    #else
    private static let buildProfile = "debug"
    #endif
    private weak var delegate: AppDelegate?
    private let path: String
    private var transport: UnixLineControlServer?
    private var sampling = false
    private let activityLock = OSAllocatedUnfairLock<NSObjectProtocol?>(initialState: nil)

    private func desktopStatus() -> [String: Bool] {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        return ["available": session != nil,
                "locked": (session?["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue ?? false]
    }

    init(path: String, delegate: AppDelegate) throws {
        self.path = path
        self.delegate = delegate
        weak var weakSelf: DebugControlServer?
        do {
            let server = try UnixLineControlServer(
                path: path,
                queueLabel: "fugue.debug.transport",
                protocolVersion: Self.version,
                maximumRequest: 65_536,
                maximumResponse: LocalControlSocket.maximumResponse,
                maxConcurrentClients: 4,
                onErrorReplyOnEOF: false
            ) { requestData, _, complete in
                DispatchQueue.main.async {
                    guard let owner = weakSelf else {
                        complete(.reply(["ok": false, "error": "Debug app is closing"]))
                        return
                    }
                    owner.handle(requestData) { response in
                        complete(.reply(response))
                    }
                }
            }
            weakSelf = self
            self.transport = server
            server.start()
        } catch {
            throw DebugFailure(error.localizedDescription)
        }
        let token = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep,
            reason: "Explicit Fugue native debug session"
        )
        activityLock.withLock { $0 = token }
    }

    func stop() {
        let token = activityLock.withLock { current -> NSObjectProtocol? in
            let existing = current
            current = nil
            return existing
        }
        if let token { ProcessInfo.processInfo.endActivity(token) }
        transport?.stop()
    }
    deinit { stop() }

    private var quitPhase = "idle"
    private func handle(_ data: Data, completion: @escaping ([String: Any]) -> Void) {
        do {
            let request = try JSONDecoder().decode(DebugRequest.self, from: data)
            try request.validate(data)
            guard let delegate else { throw DebugFailure("Debug app is closing") }
            if (delegate.terminationPending || quitPhase != "idle") && !["hello", "state", "quit"].contains(request.op) {
                throw DebugFailure("Debug app is terminating")
            }
            if sampling && !["hello", "state", "screenshot", "quit"].contains(request.op) {
                throw DebugFailure("An animation sample is already running")
            }
            if request.op == "hello" {
                completion(["ok": true, "pid": getpid(), "bundle": Bundle.main.bundleIdentifier ?? "", "debug": true,
                            "buildProfile": Self.buildProfile,
                            "executionMode": delegate.debugExecutionMode.rawValue,
                            "activationPolicy": NSApp.activationPolicy().rawValue,
                            "preferencesScope": delegate.debugPreferencesScope ?? "",
                            "quitPhase": quitPhase, "terminationPending": delegate.terminationPending,
                            "modalWindow": NSApp.modalWindow?.windowNumber ?? 0,
                            "nativeWindows": NSApp.windows.map { ["id": $0.windowNumber, "class": String(describing: type(of: $0)), "sheetParent": $0.sheetParent?.windowNumber ?? 0, "attachedSheet": $0.attachedSheet?.windowNumber ?? 0] },
                            "capabilities": DebugRequest.fields.keys.sorted(), "desktop": desktopStatus(),
                            "requestFields": DebugRequest.fields.mapValues { $0.sorted() },
                            "geometry": [
                                "toolbarHeight": PaneGeometry.toolbarHeight, "headerHeight": PaneGeometry.headerHeight,
                                "outerInset": PaneGeometry.outerInset, "tabHeight": PaneGeometry.tabHeight,
                                "tabWidth": PaneGeometry.tabWidth, "tabStripHeight": PaneGeometry.tabStripHeight,
                                "headerControlSize": PaneGeometry.headerControlSize,
                                "headerControlSpacing": PaneGeometry.headerControlSpacing,
                                "headerControlTrailing": PaneGeometry.headerControlTrailing,
                                "terminalHorizontalInset": TerminalMetrics.horizontalInset,
                                "terminalVerticalInset": TerminalMetrics.verticalInset
                            ]]); return
            }
            if request.op == "quit" {
                completion(["ok": true, "closing": true])
                quitPhase = "cancelingModalUI"
                delegate.allLiveModels.forEach { session in
                    session.themeEditorDraft = nil
                    session.importThemeFile = false
                    session.themeImportError = nil
                    session.error = nil
                }
                // AppKit can defer terminate while a native modal sheet is open.
                // This endpoint explicitly ends its leased process, including UI.
                func cancelSheets(_ parent: NSWindow) {
                    guard let sheet = parent.attachedSheet else { return }
                    cancelSheets(sheet)
                    parent.endSheet(sheet, returnCode: .cancel)
                }
                if NSApp.modalWindow != nil { NSApp.abortModal() }
                NSApp.windows.forEach(cancelSheets)
                quitPhase = "terminationQueued"
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    self.quitPhase = "callingTerminate"
                    delegate.quitsWithoutAsking = true
                    NSApp.terminate(nil)
                    self.quitPhase = "terminateReturned"
                }; return
            }
            if request.op == "state" {
                let windows = delegate.windows.filter { !$0.model.isClosed }.map { snapshot($0, text: request.text == "capture") }
                var state: [String: Any] = ["ok": true, "windows": windows]
                // The debug runner quits without an alert. Inspect the same decision
                // as the interactive path without opening a modal loop during capture.
                if request.text == nil {
                    state["quitProgramCount"] = QuitConfirmation.busyPrograms(in: delegate.allLiveModels).count
                }
                completion(state); return
            }
            if request.op == "newWindow" { delegate.newWindow(nil); completion(["ok": true]); return }
            // A click on the Dock icon with no window open (reattaches the server's sessions).
            if request.op == "reopen" { _ = delegate.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false); completion(["ok": true]); return }
            guard let number = request.window,
                  let window = delegate.windows.first(where: { $0.windowNumber == number && !$0.model.isClosed }) else {
                throw DebugFailure("An owned live window ID is required")
            }
            if request.op == "terminalMenu" {
                try MainActor.assumeIsolated {
                    guard let pane = window.model.focusedPane, let view = pane.view, view.window === window,
                          let event = NSEvent.mouseEvent(with: .rightMouseDown,
                            location: view.convert(NSPoint(x: 20, y: 20), to: nil),
                            modifierFlags: try request.flags(), timestamp: ProcessInfo.processInfo.systemUptime,
                            windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)
                    else { throw DebugFailure("No visible terminal for context menu") }
                    let rows = view.menu(for: event)?.items.filter { !$0.isSeparatorItem } ?? []
                    let text = request.text ?? ""
                    let bytes = TerminalView.encodedPasteBytes(for: text, engine: pane.engine)
                    completion(["ok": true, "titles": rows.map(\.title),
                                "copyEnabled": rows.first?.isEnabled ?? false,
                                "wouldWarn": TerminalView.isUnsafePaste(text: text, encodedBytes: bytes)])
                }
                return
            }
            // What the frames the app draws of one terminal show (`DebugRenderProbe`): `start` (text:
            // the test program's lines per frame), `read`, `stop`, `echo` (text: typed one character
            // at a time; the milliseconds to each one's first drawn frame), `run` (text: a command that
            // prints BURST-END-42 last; the milliseconds until it is in the terminal and until a drawn frame
            // shows it), `send` (text: typed into the pane without native events), `front` (the window on
            // screen without activating the app).
            if request.op == "renderProbe" {
                try MainActor.assumeIsolated {
                    let pane: TerminalPane
                    if let id = request.pane {
                        guard let found = window.model.panes[id] else { throw DebugFailure("Unknown pane") }
                        pane = found
                    } else {
                        guard let focused = window.model.focusedPane else { throw DebugFailure("No focused pane") }
                        pane = focused
                    }
                    switch request.value {
                    case "start":
                        DebugRenderProbe.current = DebugRenderProbe(pane: pane, lines: Int(request.text ?? "") ?? 0)
                        completion(["ok": true])
                    case "read":
                        completion(["ok": true, "probe": DebugRenderProbe.current?.report ?? [:]])
                    case "stop":
                        let report = DebugRenderProbe.current?.report ?? [:]
                        DebugRenderProbe.current = nil
                        completion(["ok": true, "probe": report])
                    case "echo":
                        guard let text = request.text, !text.isEmpty, text.count <= 64 else { throw DebugFailure("Echo text required") }
                        let probe = DebugRenderProbe(pane: pane, lines: 0)
                        DebugRenderProbe.current = probe
                        probe.measureEcho(text) { results in
                            if DebugRenderProbe.current === probe { DebugRenderProbe.current = nil }
                            completion(["ok": true, "echoMs": results.map { $0.map { $0 as Any } ?? NSNull() }])
                        }
                    case "run":
                        guard let text = request.text, !text.isEmpty else { throw DebugFailure("Command required") }
                        let probe = DebugRenderProbe(pane: pane, lines: 0)
                        DebugRenderProbe.current = probe
                        probe.measureRun(text) { arrived, shown, frames in
                            if DebugRenderProbe.current === probe { DebugRenderProbe.current = nil }
                            completion(["ok": true, "arrivedMs": arrived.map { $0 as Any } ?? NSNull(),
                                        "shownMs": shown.map { $0 as Any } ?? NSNull(), "framesDrawn": frames])
                        }
                    case "send":
                        // Typed input without native events (works with the screen locked).
                        guard let text = request.text, !text.isEmpty else { throw DebugFailure("Text required") }
                        guard pane.send(Data(text.utf8), userInitiated: true) else { throw DebugFailure("The pane took no input") }
                        completion(["ok": true])
                    case "front":
                        // On screen (the Metal path draws only a window that shows), not activated:
                        // input stays with the app that has it.
                        window.orderFrontRegardless()
                        completion(["ok": true])
                    default: throw DebugFailure("renderProbe value must be start, read, stop, echo, run, send or front")
                    }
                }
                return
            }
            if ["key", "pointer", "text"].contains(request.op) {
                guard delegate.debugExecutionMode.allowsNativeInput else { throw DebugFailure("Native input is unavailable in \(delegate.debugExecutionMode.rawValue) mode") }
                let desktop = desktopStatus()
                guard desktop["available"] == true, desktop["locked"] == false else {
                    throw DebugFailure("Desktop locked or unavailable; native input was not posted")
                }
            }
            if request.op == "screenshot" {
                guard !delegate.debugBackground else { throw DebugFailure("Visual capture is unavailable in background mode") }
                if request.value == "settingsTopicRoutingCard" {
                    let rendered: (data: Data, width: Int, height: Int) = try MainActor.assumeIsolated {
                        let model = window.model
                        let dark = model.dark
                        let renderTheme = TerminalTheme(dark: dark, theme: model.theme, interface: model.interfaceAppearance)
                        let ink = model.interfaceAppearance.tintWithTheme
                            ? SettingsInk(background: renderTheme.background, secondary: renderTheme.secondary, field: renderTheme.raisedSurface)
                            : SettingsInk()
                        let cardView = FeishuTopicRoutingSettingsCard(coordinator: model.resolvedFeishuBridge)
                            .padding(20)
                            .frame(width: 680, alignment: .leading)
                            .foregroundStyle(model.interfaceAppearance.tintWithTheme ? AnyShapeStyle(renderTheme.foreground) : AnyShapeStyle(.primary))
                            .environment(\.settingsInk, ink)
                            .environment(\.locale, model.language.locale)
                            .background(model.interfaceAppearance.tintWithTheme ? renderTheme.windowSurface : Color(nsColor: .windowBackgroundColor))
                            .preferredColorScheme(dark ? .dark : .light)
                        let host = NSHostingView(rootView: cardView)
                        host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                        let size = host.fittingSize
                        host.frame = NSRect(origin: .zero, size: CGSize(width: 680, height: max(size.height, 140)))
                        host.layoutSubtreeIfNeeded()
                        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
                            throw DebugFailure("Could not allocate card bitmap")
                        }
                        host.cacheDisplay(in: host.bounds, to: bitmap)
                        guard let png = bitmap.representation(using: .png, properties: [:]) else {
                            throw DebugFailure("PNG encoding failed")
                        }
                        return (png, bitmap.pixelsWide, bitmap.pixelsHigh)
                    }
                    let output = URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".png")
                    try rendered.data.write(to: output, options: .withoutOverwriting)
                    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: output.path)
                    completion(["ok": true, "path": output.path, "width": rendered.width, "height": rendered.height,
                                "windowNumber": window.windowNumber]); return
                }
                // value "settings" captures the open Settings window; "settingsDetail" captures its detail pane;
                // "settingsSheet" captures its attached sheet.
                let settingsWindow = NSApp.windows.first { $0 is WorkspaceSettingsWindow && $0.isVisible }
                let captured: NSWindow? = {
                    switch request.value {
                    case "about": return NSApp.windows.first { $0.title == "About Fugue" && $0.isVisible }
                    case "settings", "settingsDetail": return settingsWindow
                    case "settingsSheet": return settingsWindow?.attachedSheet
                    default: return window
                    }
                }()
                guard let captured else { throw DebugFailure("Settings window or sheet is not open") }
                let targetView: NSView? = {
                    if request.value == "settingsDetail",
                       let split = captured.contentViewController as? NSSplitViewController,
                       split.splitViewItems.count > 1 {
                        return split.splitViewItems[1].viewController.view
                    }
                    return captured.contentView
                }()
                guard let root = targetView,
                      let bitmap = root.bitmapImageRepForCachingDisplay(in: root.bounds) else { throw DebugFailure("No rendered window") }
                root.displayIfNeeded(); root.cacheDisplay(in: root.bounds, to: bitmap)
                guard let png = bitmap.representation(using: .png, properties: [:]) else { throw DebugFailure("PNG encoding failed") }
                let output = URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".png")
                try png.write(to: output, options: .withoutOverwriting)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: output.path)
                completion(["ok": true, "path": output.path, "width": bitmap.pixelsWide, "height": bitmap.pixelsHigh,
                            "windowNumber": captured.windowNumber]); return
            }
            // The app's other windows (popovers, hover cards, tool tips, menus) while `action`
            // (`activity`: the eye; `none`) opens or closes them: each one's class, alpha and
            // frame at every tick, to measure their motion (web-parity.py's motion check).
            if request.op == "sampleWindows" {
                let duration = request.duration ?? 0.5, interval = request.interval ?? 1.0 / 120
                guard duration.isFinite, (0.05...2).contains(duration), interval.isFinite, (0.004...0.1).contains(interval) else {
                    throw DebugFailure("Sample duration must be 0.05…2 seconds; interval 0.004…0.1")
                }
                func others() -> [[String: Any]] {
                    NSApp.windows.filter { !($0 is WorkspaceWindow) && $0.isVisible }.map { other in
                        let f = other.frame
                        let layerOpacity = other.contentView?.superview?.layer?.presentation()?.opacity ?? other.contentView?.layer?.presentation()?.opacity
                        // Every layer under the frame view that is mid-animation: opacity and scale.
                        var moving: [[String: Any]] = []
                        func walk(_ layer: CALayer, _ depth: Int) {
                            guard depth < 6 else { return }
                            if let p = layer.presentation(), !(layer.animationKeys() ?? []).isEmpty || p.opacity != layer.opacity {
                                moving.append(["depth": depth, "opacity": Double(p.opacity), "scale": Double(p.transform.m11), "ty": Double(p.transform.m42),
                                               "keys": layer.animationKeys() ?? []])
                            }
                            for sub in layer.sublayers ?? [] { walk(sub, depth + 1) }
                        }
                        if let root = other.contentView?.superview?.layer ?? other.contentView?.layer { walk(root, 0) }
                        return ["class": String(describing: type(of: other)), "alpha": other.alphaValue,
                                "layerOpacity": layerOpacity.map { Double($0) } ?? -1, "moving": moving,
                                "frame": [f.minX, f.minY, f.width, f.height]]
                    }
                }
                let start = ProcessInfo.processInfo.systemUptime
                var frames: [[String: Any]] = [["elapsed": 0, "windows": others()]]
                if request.action == "activity" { window.model.toggleActivity() }
                let timer = Timer(timeInterval: interval, repeats: true) { timer in
                    let elapsed = ProcessInfo.processInfo.systemUptime - start
                    frames.append(["elapsed": elapsed, "windows": others()])
                    if elapsed >= duration { timer.invalidate(); completion(["ok": true, "frames": frames]) }
                }
                RunLoop.main.add(timer, forMode: .common)
                return
            }
            if request.op == "sample" {
                guard let action = request.action, ["split", "closePane", "zoom", "balance", "float", "resize", "sidebar"].contains(action) else {
                    throw DebugFailure("Unsupported sampled action")
                }
                guard action == "sidebar" || request.value == nil else { throw DebugFailure("Sample value is only supported for sidebar") }
                let duration = request.duration ?? 0.8, interval = request.interval ?? 1.0 / 60
                guard duration.isFinite, (0.1...3).contains(duration), interval.isFinite, (0.01...0.1).contains(interval) else {
                    throw DebugFailure("Sample duration must be 0.1…3 seconds; interval 0.01…0.1")
                }
                let spring = window.model.animationStyle.spring(chrome: action == "sidebar",
                    reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
                let motionSettlingDuration = action == "resize" ? 0 : spring?.settlingDuration(target: 1.0, epsilon: 0.001) ?? 0
                guard motionSettlingDuration.isFinite else { throw DebugFailure("Invalid motion settling duration") }
                let start = ProcessInfo.processInfo.systemUptime
                func foreground(_ state: [String: Any]) -> Bool {
                    ["active", "key", "windowActive", "visible", "occlusionVisible"].allSatisfy { state[$0] as? Bool == true }
                }
                let baseline = snapshot(window, text: false)
                let baselineReadDuration = ProcessInfo.processInfo.systemUptime - start
                var foregroundEligible = foreground(baseline)
                var frames: [[String: Any]] = [["elapsed": 0, "state": baseline]]
                WorkspaceMaterialDiagnostics.begin()
                let mutationStart = ProcessInfo.processInfo.systemUptime
                let mainStacks=DebugMainThreadSampler(start:mutationStart)
                let mutationHeartbeat = DebugSampleHeartbeat(start: mutationStart, interval: interval)
                let trace = DebugActionTrace(start: mutationStart)
                func mutate() throws {
                    window.model.debugActionTrace = trace
                    let previous = DebugActionTrace.current
                    DebugActionTrace.current = trace
                    defer { window.model.debugActionTrace = nil; DebugActionTrace.current = previous }
                    try perform(request, op: action, window: window)
                }
                do { try mutate() } catch { _ = mutationHeartbeat.stop(); _ = mainStacks.stop(); _ = WorkspaceMaterialDiagnostics.finish(); throw error }
                let mutationDuration = ProcessInfo.processInfo.systemUptime - mutationStart
                let mutationHeartbeatResult = mutationHeartbeat.stop()
                let samplingStart = ProcessInfo.processInfo.systemUptime
                let actionDuration = samplingStart - start
                var lastCallback = samplingStart
                var maxCallbackGap = 0.0
                var maxSnapshotDuration = 0.0
                let heartbeat = DebugSampleHeartbeat(start: samplingStart, interval: interval)
                sampling = true
                func finish(_ response: [String: Any]) {
                    self.sampling = false
                    var response = response; response["backgroundHeartbeat"] = heartbeat.stop()
                    response["materialWork"] = WorkspaceMaterialDiagnostics.finish()
                    response["motionSettlingDuration"] = motionSettlingDuration
                    response["baselineReadDuration"] = baselineReadDuration
                    response["mutationDuration"] = mutationDuration
                    response["mutationHeartbeat"] = mutationHeartbeatResult
                    response["actionPhases"] = trace.phases
                    response["mainThreadStacks"] = mainStacks.stop()
                    completion(response)
                }
                func tick() {
                    guard !window.model.isClosed else { finish(["ok": false, "error": "Window closed while sampling"]); return }
                    // Observe the real rendered geometry without forcing an extra layout pass.
                    let now = ProcessInfo.processInfo.systemUptime
                    mainStacks.pulse()
                    maxCallbackGap = max(maxCallbackGap, now - lastCallback)
                    lastCallback = now
                    let elapsed = now - start
                    let observed = self.snapshot(window, text: false)
                    foregroundEligible = foregroundEligible && foreground(observed)
                    let readDuration = ProcessInfo.processInfo.systemUptime - now
                    maxSnapshotDuration = max(maxSnapshotDuration, readDuration)
                    frames.append(["elapsed": elapsed, "readDuration": readDuration, "state": observed])
                    if ProcessInfo.processInfo.systemUptime - samplingStart >= duration {
                        finish(["ok": true, "frames": frames, "actionDuration": actionDuration,
                                "foregroundEligible": foregroundEligible,
                                "startedAt": start, "samplingStartedAt": samplingStart,
                                "maxSnapshotDuration": maxSnapshotDuration,
                                "maxCallbackGap": maxCallbackGap, "requestedInterval": interval])
                    }
                    else { DispatchQueue.main.asyncAfter(deadline: .now() + interval, execute: tick) }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + interval, execute: tick)
                return
            }
            try perform(request, op: request.op, window: window)
            completion(["ok": true, "queued": request.op == "key" || request.op == "pointer"])
        } catch { completion(["ok": false, "error": String(describing: error)]) }
    }

    private func perform(_ request: DebugRequest, op: String, window: WorkspaceWindow) throws {
        let model = window.model
        func target() throws -> TerminalPane {
            guard let id = request.pane ?? model.focusedPane?.id,
                  model.currentTab?.paneIDs.contains(id) == true, let pane = model.panes[id] else { throw DebugFailure("Pane is not in the active tab") }
            return pane
        }
        switch op {
        case "split":
            guard let axis = request.axis else { throw DebugFailure("Split axis required") }
            let pane = try target()
            guard model.canSplit(axis, pane: pane.id) else { throw DebugFailure("Split not available") }
            model.split(axis, pane: pane.id)
        case "gesture":
            let pane = try target()
            guard model.presentsPane(pane), let view = pane.view, view.window === window,
                  let kind = request.action, let name = request.value, let x = request.x, let y = request.y else { throw DebugFailure("An owned presented gesture responder is required") }
            let phases: [String: NSEvent.Phase] = ["began": .began, "changed": .changed, "ended": .ended, "cancelled": .cancelled]
            guard let phase = phases[name] else { throw DebugFailure("Invalid gesture phase") }
            let event = DebugGestureEvent(window: window, kind: kind, x: x, y: y, phase: phase)
            if kind == "pinch" { view.magnify(with: event) } else { view.scrollWheel(with: event) }
        case "closePane": model.closePane(try target().id)
        case "zoom":
            let pane = try target()
            guard model.canZoom(pane.id) else { throw DebugFailure("Zoom not available") }
            model.zoom(pane.id)
        case "float":
            let pane = try target()
            guard model.canToggleFloating(pane.id) else { throw DebugFailure("Float not available") }
            model.toggleFloating(pane.id)
        case "balance": model.balanceSplits()
        // What the window becoming key does (passive windows never become key): it takes back the
        // size of the terminals it shows that another client resized (web-parity's grid-take).
        case "claimSizes": window.claimTerminalSizes()
        case "focus": model.focus(try target().id)
        case "serverFocus":
            guard let tab = request.tab, let item = model.tabs.first(where: { $0.id == tab }),
                  request.pane.map({ item.paneIDs.contains($0) }) ?? true,
                  MainActor.assumeIsolated({
                      ServerFocusRequests.shared.focus(blockID: request.pane.map { "block:" + $0.uuidString },
                                                       windowID: "window:" + tab.uuidString)
                  })
            else { throw DebugFailure("Unknown server focus target") }
        // Moves the pane's view through its history by `value` lines (negative: back) without
        // counting as the user's interaction, as a view left scrolled back before another client
        // resizes the grid (web-parity's grid-bottom).
        case "scrollHistory":
            guard let lines = request.value.flatMap(Int32.init) else { throw DebugFailure("Line count required") }
            let pane = try target()
            tc_terminal_scroll(pane.engine, lines)
            pane.view?.needsDisplay = true
        case "holdCommand":
            // ⌘ pressed ("down") or released ("up") alone, as the window's hint monitor sees it
            // (without the hold delay: a passive window gets no real modifier state to check).
            guard let monitor = TabShortcutHintMonitor.monitor(for: window) else { throw DebugFailure("No tab hint monitor") }
            let down = request.value != "up"
            guard let event = NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: down ? .command : [],
                                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                                               characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 55) else { throw DebugFailure("No event") }
            monitor.process(event, immediate: true)
        case "newTab": model.newTab()
        case "sessionHeaderAction":
            guard let name = request.value, let title = request.action,
                  ["New Tab in Session", "Rename Session…", "Move Session Up", "Move Session Down", "Close Session"].contains(title),
                  let target = model.sessionStore.sessions.first(where: { !$0.isClosed && $0.workspaceName == name })
            else { throw DebugFailure("Expected a session and group action") }
            let menu = WorkspaceContextMenuBuilder.makeGroupHeaderMenu(model: model, sessionID: target.controlID)
            guard let index = menu.items.firstIndex(where: { $0.title == L(title) && $0.isEnabled }) else {
                throw DebugFailure("Session action unavailable")
            }
            menu.performActionForItem(at: index)
        case "toolbarMenuAction":
            guard let value = request.value, let button = WorkspaceTabBarButton(rawValue: value) else {
                throw DebugFailure("Expected a tab button")
            }
            let menu: NSMenu
            if model.isTabButtonVisible(button) {
                menu = WorkspaceContextMenuBuilder.makeChromeButtonMenu(model: model, button: button)
            } else {
                let background = WorkspaceContextMenuBuilder.makeBackgroundMenu(model: model)
                guard let customize = background.item(withTitle: L("Customize View"))?.submenu,
                      let buttons = customize.item(withTitle: L("Tab Buttons"))?.submenu else { throw DebugFailure("Missing tab button menu") }
                menu = buttons
            }
            guard let index = menu.items.firstIndex(where: { $0.title == L(button.label) && $0.isEnabled }),
                  (menu.items[index].state == .on) == model.isTabButtonVisible(button) else {
                throw DebugFailure("Incorrect tab button state")
            }
            menu.performActionForItem(at: index)
        case "tabMenuAction":
            guard let tab = request.tab, let title = request.value,
                  ["Mute Tab", "Unmute Tab", "Move Tab Up", "Move Tab Down", "Move Tab Left", "Move Tab Right", "Close Pane"].contains(title)
            else { throw DebugFailure("Expected a tab and menu action") }
            var pane: UUID?
            if title == "Close Pane" {
                // Exercise the same icon hit test as a right-click, without
                // entering native menu tracking. Never fall back to focus.
                guard let x = request.x, x.isFinite, let root = window.contentView else {
                    throw DebugFailure("Expected a tab-relative icon position")
                }
                var stack = [root]
                while let view = stack.popLast() {
                    stack.append(contentsOf: view.subviews)
                    guard let strip = view as? NativeTabStripView, !strip.isHiddenOrHasHiddenAncestor,
                          strip.vertical == model.tabStyle.isSidebar,
                          let frame = strip.tabFrames[tab], x >= 0, x < frame.width else { continue }
                    let point = NSPoint(x: frame.minX + x, y: frame.midY)
                    pane = strip.iconPane(at: point, in: tab, model: model, style: model.tabStyle)
                    if pane != nil { break }
                }
                guard pane != nil else { throw DebugFailure("No pane icon at that position") }
            }
            let menu: NSMenu
            if model.showActivity && !model.tabStyle.isSidebar {
                // Ask the real strip to dismiss Activity and resolve the target.
                // Showing NSMenu itself would enter a modal tracking loop.
                guard let root = window.contentView else { throw DebugFailure("Missing tab strip") }
                var stack = [root]
                var resolved: NSMenu?
                while let view = stack.popLast() {
                    stack.append(contentsOf: view.subviews)
                    guard let strip = view as? NativeTabStripView, !strip.isHiddenOrHasHiddenAncestor,
                          !strip.vertical, let frame = strip.tabFrames[tab] else { continue }
                    let point = NSPoint(x: request.x.map { frame.minX + $0 } ?? frame.midX, y: frame.midY)
                    guard strip.tab(at: point) == tab else { continue }
                    let local = NSPoint(x: point.x, y: strip.host.isFlipped ? point.y : strip.host.bounds.height - point.y)
                    let location = strip.host.convert(local, to: nil)
                    guard strip.contentView.bounds.contains(strip.contentView.convert(location, from: nil)),
                          let event = NSEvent.mouseEvent(with: .rightMouseDown, location: location,
                            modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                            windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)
                    else { continue }
                    resolved = strip.contextMenu(for: event)
                    break
                }
                guard let resolved else { throw DebugFailure("Expected a visible tab menu") }
                menu = resolved
            } else {
                menu = WorkspaceContextMenuBuilder.makeTabMenu(model: model, tabID: tab, style: model.tabStyle, paneID: pane)
            }
            guard let index = menu.items.firstIndex(where: { $0.title == L(title) && $0.isEnabled }) else {
                throw DebugFailure("Tab action unavailable")
            }
            menu.performActionForItem(at: index)
        case "tabPreview":
            // Synthetic moves do not change NSEvent.mouseLocation. Present the real
            // panel at the native tab frame without moving the user's pointer.
            guard let tab = request.tab, let root = window.contentView,
                  model.tabs.contains(where: { $0.id == tab }) else { throw DebugFailure("Unknown tab") }
            var stack = [root]
            var found = false
            while let view = stack.popLast() {
                stack.append(contentsOf: view.subviews)
                guard let strip = view as? NativeTabStripView, !strip.isHiddenOrHasHiddenAncestor,
                      strip.vertical == model.tabStyle.isSidebar, var rect = strip.tabFrames[tab] else { continue }
                let card = strip.tabInput.hoverCard
                if let pane = request.pane {
                    guard card.presentedTabID == tab,
                          TabHoverCardLogic.entries(for: tab, in: model).contains(where: { $0.id == pane })
                    else { throw DebugFailure("Unknown preview row") }
                    card.dismissImmediately()
                    TabHoverCardLogic.focusPane(tabID: tab, paneID: pane, in: model)
                } else {
                    if !strip.host.isFlipped { rect.origin.y = strip.host.bounds.height - rect.maxY }
                    card.presentImmediately(tabID: tab, screenRect: window.convertToScreen(strip.host.convert(rect, to: nil)),
                                            style: model.tabStyle, window: window, model: model)
                    guard card.presentedTabID == tab else { throw DebugFailure("Preview unavailable") }
                }
                found = true
                break
            }
            if !found { throw DebugFailure("Visible tab strip required") }
        case "selectTab":
            guard let tab = request.tab, model.tabs.contains(where: { $0.id == tab }) else { throw DebugFailure("Unknown tab") }
            model.selectTab(tab)
        case "selectSession":
            // A session of this window by name, a remote host's included (web-parity's hosts scenarios).
            guard let name = request.value,
                  let target = model.sessionStore.sessions.first(where: { !$0.isClosed && $0.workspaceName == name }) else { throw DebugFailure("Unknown session") }
            model.selectSession(target.controlID)
        case "find": model.find()
        case "text":
            guard let text = request.text else { throw DebugFailure("Text required") }
            NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil)
            // Native responder path: Find fields and terminal IME/paste rules stay real.
            guard let responder = window.firstResponder as? NSTextInputClient else { throw DebugFailure("No native text input responder") }
            responder.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        case "key":
            guard let code = request.keyCode, let text = request.text else { throw DebugFailure("Key code and text required") }
            let flags = try request.flags()
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code) else { throw DebugFailure("Cannot construct key") }
            NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil)
            // Let NSApplication establish currentEvent, route menu shortcuts and
            // finish SwiftUI's event transaction, just like ordinary native input.
            NSApp.postEvent(event, atStart: false)
        case "pointer":
            guard let x = request.x, let y = request.y, x.isFinite, y.isFinite, let root = window.contentView,
                  let name = request.event,
                  let type = ["click": NSEvent.EventType.leftMouseDown, "down": .leftMouseDown, "drag": .leftMouseDragged, "up": .leftMouseUp, "move": .mouseMoved][name] else { throw DebugFailure("Invalid content pointer event") }
            let location = root.convert(NSPoint(x: x, y: root.isFlipped ? y : root.bounds.height - y), to: nil)
            // A captured tab continues to deliver drag/up to its source
            // window even while the pointer is over a second workspace.
            if !(0...root.bounds.width).contains(x) || !(0...root.bounds.height).contains(y) {
                guard type == .leftMouseDragged || type == .leftMouseUp,
                      let drag = model.tabDragging.state, !drag.settling,
                      NSApp.orderedWindows.contains(where: {
                          $0 is WorkspaceWindow && $0 !== window && $0.isVisible
                              && $0.frame.contains(window.convertPoint(toScreen: location))
                      }) else { throw DebugFailure("Invalid content pointer event") }
            }
            let clicks = request.clickCount ?? 1
            guard (1...2).contains(clicks) else { throw DebugFailure("Invalid click count") }
            guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: try request.flags(),
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 1, clickCount: type == .mouseMoved ? 0 : clicks, pressure: (type == .leftMouseUp || type == .mouseMoved) ? 0 : 1) else { throw DebugFailure("Cannot construct pointer") }
            if name == "down" || name == "click" {
                NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil)
            }
            if name == "click" {
                guard let release = NSEvent.mouseEvent(with: .leftMouseUp, location: location, modifierFlags: event.modifierFlags,
                    timestamp: event.timestamp + 0.001, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 1, clickCount: clicks, pressure: 0) else { throw DebugFailure("Cannot construct release") }
                // Both events are ready before AppKit enters native mouse tracking.
                NSApp.postEvent(event, atStart: false)
                NSApp.postEvent(release, atStart: false)
            } else if name == "move" {
                // Synthetic NSEvent(.mouseMoved) has nil cgEvent and is dropped by NSApplication._routeMouseMovedEvent;
                // route queued in-window hover directly through the target window's sendEvent(_:) on the next main turn.
                DispatchQueue.main.async { window.sendEvent(event) }
            } else { NSApp.postEvent(event, atStart: false) }
        case "resize":
            guard let width = request.width, let height = request.height, width.isFinite, height.isFinite,
                  (760...3000).contains(width), (440...2000).contains(height) else { throw DebugFailure("Invalid window size") }
            window.setContentSize(NSSize(width: width, height: height))
        case "animation":
            guard let value = request.value.flatMap(WorkspaceAnimationStyle.init(rawValue:)) else { throw DebugFailure("Invalid animation style") }
            model.animationStyle = value
        case "appearance":
            guard let value = request.value.flatMap(WorkspaceColorScheme.init(rawValue:)) else { throw DebugFailure("Invalid color scheme") }
            model.colorScheme = value
        case "interface":
            guard let value = request.interface else { throw DebugFailure("Interface appearance required") }
            model.interfaceAppearance = value
        case "theme":
            guard let value = request.themes, value == value.normalized(themes: model.availableThemes) else { throw DebugFailure("Unknown theme in this workspace") }
            model.themeSelection = value
        case "themeImport":
            guard let path = request.path else { throw DebugFailure("Theme path required") }
            _ = try model.importTheme(at: URL(fileURLWithPath: path))
        case "themeRemove":
            guard let id = request.value, model.customThemes.contains(where: { $0.id == id }) else { throw DebugFailure("Imported theme is not in this workspace") }
            model.removeCustomTheme(id)
        case "typography":
            guard let value = request.typography else { throw DebugFailure("Typography configuration required") }
            if let size = request.fontSize { model.fontSize = CGFloat(size) }
            model.typography = value
        case "paneStyle":
            guard let value = request.value.flatMap(WorkspacePaneStyle.init(rawValue:)) else { throw DebugFailure("Invalid pane style") }
            model.paneStyle = value
        case "paneHeaders":
            guard let value = request.value, ["shown", "hidden"].contains(value) else { throw DebugFailure("Invalid pane header visibility") }
            model.showsPaneHeaders = value == "shown"
        case "tabStyle":
            guard let value = request.value.flatMap(WorkspaceTabStyle.init(rawValue:)) else { throw DebugFailure("Invalid tab style") }
            model.tabStyle = value
        case "sidebar":
            guard model.tabStyle.isSidebar, let value = request.value, ["shown", "hidden"].contains(value) else { throw DebugFailure("A side tab style and valid visibility are required") }
            model.sidebarVisible = value == "shown"
        case "hover":
            // Drive the chrome's own hover handlers at a content point without
            // activating the app or posting events: tracking areas only fire in
            // the active app, which passive checks must not become.
            guard let root = window.contentView else { throw DebugFailure("No content") }
            let leaving = request.value == "exit"
            for view in DebugHover.entered { DebugHover.exit(view) }
            DebugHover.entered = []
            if leaving { model.setSidebarFilterHoverPreview(false); break }
            guard let x = request.x, let y = request.y, (0...root.bounds.width).contains(x), (0...root.bounds.height).contains(y) else { throw DebugFailure("Invalid hover point") }
            let point = NSPoint(x: x, y: root.isFlipped ? y : root.bounds.height - y)
            let location = root.convert(point, to: nil)
            let overFilter = ["filterButton", "filterCapsule"].contains { model.sidebarChromeFrames[$0]?.contains(NSPoint(x: x, y: y)) == true }
            model.setSidebarFilterHoverPreview(overFilter)
            var stack: [NSView] = [root]
            while let view = stack.popLast() {
                stack.append(contentsOf: view.subviews)
                guard !view.isHiddenOrHasHiddenAncestor, view.bounds.contains(view.convert(location, from: nil)) else { continue }
                if view is ShortcutTipTrackingView || view is PaneHeaderButton || view is PaneHeaderView {
                    DebugHover.enter(view, at: location, in: window); DebugHover.entered.append(view)
                }
            }
        case "toggle":
            // Chrome presenters for live visual checks without native input.
            switch request.value {
            case "sessionSwitcher": model.toggleSessionPopup()
            case "closeConfirmation:show":
                guard let id = model.focusedPane?.id, !model.busyPrograms(.pane(id)).isEmpty else {
                    throw DebugFailure("A busy pane is required for the close confirmation")
                }
                // Exercise the normal presenter without giving this inspection a destructive callback.
                model.requestClose(.pane(id)) {}
            case "closeConfirmation:cancel":
                CloseConfirmationPresenter.shared.dismiss()
            case "activity": model.toggleActivity()
            case "palette": model.showPalette.toggle()
            case "activityPriority": model.showSidebarActivity(grouping: .priority)
            case "activitySession": model.showSidebarActivity(grouping: .session)
            // The capsule a server update waiting for agents mid-turn shows after a minute.
            case "catchUpServerWaiting":
                MainActor.assumeIsolated {
                    let controller = InstallCatchUpController.shared
                    controller.debugShow(controller.debugNotice == nil ? .serverUpdateWaiting(build: "1.0") : nil)
                }
            // The sidebar footer's New Session with hosts saved: its "New Session on Host" popover.
            case "newSessionHostPopover":
                model.showSidebarHostFilterPopover = false
                model.showSidebarNewSessionHostPopover.toggle()
            // Floating panes' commands without native input (web-parity.py's floating scenarios).
            case "minimizeFloating": model.toggleMinimizeFloating()
            case "minimizeAllFloating": model.toggleMinimizeAllFloating()
            case "newFloatingPane": model.newFloatingPane()
            // The relay page's Send Handoff to Sibling Pane row for the focused pane, as Return on it
            // runs it, without native input (web-parity.py's relay-from-desktop).
            case "relaySibling":
                guard let source = model.focusedPane, let sibling = model.siblingPanes(for: source.id).first else {
                    throw DebugFailure("No sibling pane")
                }
                let target = AgentRelayHarness.detect(from: sibling)
                    ?? AgentRelayHarness.suggestedTarget(for: source, preferred: model.agentRelayPreferences.defaultTarget)
                if model.showPalette { model.showPalette = false }
                Task { @MainActor in
                    _ = await model.performAgentRelayAsync(from: source.id, to: target, disposition: .siblingPane,
                                                           targetSiblingPaneID: sibling.id)
                }
            case "feishuTopicRoutingPreview":
                // In-memory deterministic fixture for Topic Routing Settings card & sheet checks (never touches real Feishu secrets).
                MainActor.assumeIsolated {
                    let bridge = model.resolvedFeishuBridge
                    model.feishuBridge = bridge
                    bridge.debugTopicRoutingPreviewActive = true
                    bridge.discoveredChats = [
                        FeishuDiscoveredChat(id: "oc_preview_dispatch", name: "project 讨论", chatMode: "topic"),
                        FeishuDiscoveredChat(id: "oc_preview_personal", name: "Copilot · Personal", chatMode: "topic"),
                        FeishuDiscoveredChat(id: "oc_preview_demo", name: "产品项目群", chatMode: "group"),
                        FeishuDiscoveredChat(id: "oc_preview_weekly", name: "团队周报同步", chatMode: "group"),
                    ]
                    bridge.topicStore.recordRecentRouteChat("oc_preview_dispatch")
                    model.setFeishuDefaultRoute(
                        FeishuGroupDefaultRoute(chatID: "oc_preview_dispatch", chatName: "project 讨论", chatMode: "topic")
                    )
                    if !model.tabs.contains(where: { $0.label == "cp-fugue-route-ui" }) {
                        _ = model.newTab(cwd: model.initialDirectory, label: "cp-fugue-route-ui", focus: false)
                    }
                    if !model.tabs.contains(where: { $0.label == "cp-flat-bound" }) {
                        if let flatPane = model.newTab(cwd: model.initialDirectory, label: "cp-flat-bound", focus: false, feishuRouteBehavior: .none) {
                            bridge.debugPreviewFlatBindings[flatPane.id] = FeishuGroupBinding(
                                chatID: "oc_preview_flat",
                                chatName: "Fugue 平铺测试群",
                                paneID: flatPane.id,
                                boundAt: Date()
                            )
                        }
                    }
                    bridge.bumpTopicRoutingRevision()
                }
            case "settingsTriggerLimits", "settingsTriggerLimits:max":
                let env = ProcessInfo.processInfo.environment
                guard env["FUGUE_STATE_DIR"] != nil, env["FUGUE_NO_MENU_BAR_HELPER"] == "1" else {
                    throw DebugFailure("Trigger settings require an isolated server")
                }
                try MainActor.assumeIsolated {
                    guard let store = TerminalServerSettings.shared.store else {
                        throw DebugFailure("Open server settings first")
                    }
                    let maximum = request.value == "settingsTriggerLimits:max"
                    Task { @MainActor in
                        _ = await store.patchFeishu(["bridge": ["personal_trigger_idle_close_minutes": maximum ? 4320 : 0,
                                                                 "personal_trigger_max_idle_tabs": maximum ? 50 : 3]])
                    }
                }
            case "settingsWebShell:on", "settingsWebShell:off":
                // Exercise the same async store as the toggle, only in the isolated regression instance.
                let env = ProcessInfo.processInfo.environment
                guard env["FUGUE_STATE_DIR"] != nil, env["FUGUE_NO_MENU_BAR_HELPER"] == "1" else {
                    throw DebugFailure("Web Shell scenarios require an isolated server")
                }
                let enabled = request.value == "settingsWebShell:on"
                try MainActor.assumeIsolated {
                    guard let store = TerminalServerSettings.shared.store else {
                        throw DebugFailure("Open server settings first")
                    }
                    Task { @MainActor in _ = await store.setWebShellEnabled(enabled) }
                }
            case "settings:integrations:agent-commands":
                model.openAgentCommandSettings()
            case "settings:integrations:topic-routing":
                model.pendingSettingsPage = .integrations
                model.pendingSettingsTarget = "feishu-topic-routing"
                model.showSettings = true
            case "settings:integrations:topic-routing-sheet":
                model.pendingSettingsPage = .integrations
                model.pendingSettingsTarget = "feishu-topic-routing"
                MainActor.assumeIsolated {
                    model.resolvedFeishuBridge.debugPendingOpenTopicRoutingSheet = true
                }
                model.showSettings = true
            case let value? where value.hasPrefix("settingsAppIcon:"):
                guard let icon = AppIconChoice(rawValue: String(value.dropFirst("settingsAppIcon:".count))) else {
                    throw DebugFailure("Unknown app icon")
                }
                model.appIcon = icon
            case let value? where value.hasPrefix("settingsAppIconVisibility:"):
                guard let mode = AppIconVisibility(rawValue: String(value.dropFirst("settingsAppIconVisibility:".count))) else {
                    throw DebugFailure("Unknown app icon visibility")
                }
                model.appIconVisibility = mode
            case let value? where value.hasPrefix("settingsSidebarWidth:"):
                guard let width = Int(value.dropFirst("settingsSidebarWidth:".count)), (200...300).contains(width),
                      let settings = NSApp.windows.compactMap({ $0 as? WorkspaceSettingsWindow })
                        .first(where: { $0.workspaceModel === model && $0.isVisible }),
                      let controller = settings.contentViewController as? NSSplitViewController else {
                    throw DebugFailure("Expected an open settings window and a sidebar width of 200 through 300")
                }
                controller.splitView.setPosition(CGFloat(width), ofDividerAt: 0)
                controller.splitView.layoutSubtreeIfNeeded()
            case "settingsToggleDeveloperMode":
                model.developer.enabled.toggle()
            case "settingsToggleDeveloperRenderer":
                guard model.developer.enabled else { throw DebugFailure("Developer Mode is disabled") }
                model.developer.metalTerminalRenderer.toggle()
            case "settingsToggleShowWindowOnLaunch":
                model.showWindowOnLaunch.toggle()
            case "settingsToggleKeepRunning":
                model.keepRunningAfterLastWindowClosed.toggle()
            case let value? where value == "settingsShortcutSelection" || value == "settingsShortcutComposition"
                || value == "settingsShortcutRoot" || value.hasPrefix("settingsShortcutFilter:"):
                func shortcutFilter(in view: NSView) -> NSTextField? {
                    if let field = view as? NSTextField, field.isEditable,
                       field.accessibilityIdentifier() == "fugue-shortcuts-filter"
                        || field.placeholderString == "Filter Shortcuts…"
                        || field.placeholderAttributedString?.string == "Filter Shortcuts…" {
                        return field
                    }
                    for child in view.subviews {
                        if let field = shortcutFilter(in: child) { return field }
                    }
                    return nil
                }
                guard let settings = NSApp.windows.compactMap({ $0 as? WorkspaceSettingsWindow })
                    .first(where: { $0.isVisible && $0.workspaceModel === model }),
                    let root = settings.contentView, let field = shortcutFilter(in: root),
                    settings.makeFirstResponder(field) else { throw DebugFailure("Open Shortcuts in Settings first") }
                field.selectText(nil)
                guard let editor = field.currentEditor() as? NSTextView else { throw DebugFailure("No shortcut filter editor") }
                if value.hasPrefix("settingsShortcutFilter:") {
                    let query = String(value.dropFirst("settingsShortcutFilter:".count))
                    editor.insertText(query, replacementRange: editor.selectedRange())
                    break
                }
                if value == "settingsShortcutRoot" {
                    editor.insertText("root/cmd+k", replacementRange: editor.selectedRange())
                    break
                }
                editor.insertText("New Tab", replacementRange: editor.selectedRange())
                let range = NSRange(location: 4, length: 3)
                if value == "settingsShortcutSelection" {
                    editor.setSelectedRange(range)
                } else {
                    editor.setMarkedText("窗口", selectedRange: NSRange(location: 1, length: 0), replacementRange: range)
                }
            case "settingsHistory:show":
                delegate?.presentSettings(for: model, activate: true)
            case "settingsHistory:font":
                guard let navigation = NSApp.windows.compactMap({ $0 as? WorkspaceSettingsWindow })
                    .first(where: { $0.isVisible && $0.workspaceModel === model })?.settingsNavigation,
                    let entry = navigation.results.first(where: { $0.id == "terminal-font" }) else {
                    throw DebugFailure("Terminal font missing from Settings search")
                }
                navigation.select(entry.page, target: entry.target)
            case "settingsHistory:back", "settingsHistory:forward":
                guard let navigation = NSApp.windows.compactMap({ $0 as? WorkspaceSettingsWindow })
                    .first(where: { $0.isVisible && $0.workspaceModel === model })?.settingsNavigation else {
                    throw DebugFailure("Open Settings first")
                }
                if request.value == "settingsHistory:back" { navigation.back() } else { navigation.forward() }
            case let value? where value.hasPrefix("settingsSearchSelection:"):
                guard let settings = NSApp.windows.compactMap({ $0 as? WorkspaceSettingsWindow })
                    .first(where: { $0.isVisible && $0.workspaceModel === model }),
                    settings.focusSearchField(), let editor = settings.firstResponder as? NSTextView else {
                    throw DebugFailure("Open Settings and focus the search field first")
                }
                let text = editor.string as NSString
                let selection = String(value.dropFirst("settingsSearchSelection:".count))
                if selection == "end" {
                    editor.setSelectedRange(NSRange(location: text.length, length: 0))
                } else if selection == "marked" {
                    editor.setMarkedText("工具", selectedRange: NSRange(location: 1, length: 0),
                                         replacementRange: NSRange(location: 0, length: text.length))
                } else {
                    let range = text.range(of: selection)
                    guard range.location != NSNotFound else { throw DebugFailure("Search text not found") }
                    editor.setSelectedRange(range)
                }
                editor.scrollRangeToVisible(editor.selectedRange())
            case let value? where value.hasPrefix("settingsSearch:") || value == "settingsOpenPaneBehavior" || value.hasPrefix("settingsInterfaceSection:") || value.hasPrefix("settingsTerminalSection:") || value == "settingsRelayDiscovery":
                // The normal debug text responder targets the terminal window.
                guard let settings = NSApp.windows.compactMap({ $0 as? WorkspaceSettingsWindow })
                    .first(where: { $0.isVisible && $0.workspaceModel === model }),
                    let navigation = settings.settingsNavigation else { throw DebugFailure("Open Settings first") }
                if value == "settingsRelayDiscovery" {
                    settings.makeFirstResponder(nil)
                    navigation.select(.remoteHosts, target: "remote-hosts-discovery")
                } else if value.hasPrefix("settingsTerminalSection:") {
                    let target = String(value.dropFirst("settingsTerminalSection:".count))
                    guard ["cursor", "keyboard", "resizing", "links", "path-browser", "titles", "shell", "restore"].contains(target) else {
                        throw DebugFailure("Unknown Terminal section")
                    }
                    settings.makeFirstResponder(nil)
                    navigation.select(.terminal, target: target)
                } else if value.hasPrefix("settingsInterfaceSection:") {
                    let target = String(value.dropFirst("settingsInterfaceSection:".count))
                    guard ["window", "panes", "animation", "app-icon", "language", "startup"].contains(target) else {
                        throw DebugFailure("Unknown Interface section")
                    }
                    settings.makeFirstResponder(nil)
                    navigation.select(.interface, target: target)
                } else if value == "settingsOpenPaneBehavior" {
                    guard let entry = navigation.results.first(where: { $0.paneBehavior }) else {
                        throw DebugFailure("Pane Behavior missing from results")
                    }
                    settings.makeFirstResponder(nil)
                    navigation.selectPaneBehavior(target: entry.target)
                } else {
                    settings.focusSearchField()
                    navigation.query = String(value.dropFirst("settingsSearch:".count))
                }
            case "about":
                delegate?.aboutFugue(nil)
            case "permissions":
                SystemPermissionsWindow.show()
            case "permissions:close":
                NSApp.windows.first { $0 is SystemPermissionsWindow && $0.isVisible }?.performClose(nil)
            case "about:close":
                NSApp.windows.first { $0.title == "About Fugue" && $0.isVisible }?.performClose(nil)
            case "diagnostics:reviewStop":
                // Exercise just the question. Never invoke the stop command or show an alert.
                guard let delegate, let info = MainActor.assumeIsolated({ FugueServerMonitor.shared.status.info }), info.block_count > 0
                else { throw DebugFailure("Expected a running server with terminals") }
                let saved = delegate.confirmServerStopOverride
                defer { delegate.confirmServerStopOverride = saved }
                var warning: String?
                delegate.confirmServerStopOverride = { restart, detail in
                    if !restart { warning = detail }
                    return false
                }
                guard !MainActor.assumeIsolated({ delegate.confirmServerStop(restart: false) }), let warning,
                      warning.contains(L("Stopping the server will terminate active terminal sessions and pause Feishu sync.")),
                      warning.contains(L("Restarting the server instead keeps them running.")) == info.terminalsSurviveRestart
                else { throw DebugFailure("Unexpected server stop warning") }
            case let value? where value.hasPrefix("diagnostics:"):
                let page = String(value.dropFirst("diagnostics:".count))
                if page == "close" {
                    NSApp.windows.first { $0 is FugueDiagnosticsWindow && $0.isVisible }?.performClose(nil)
                    break
                }
                guard let target = FugueDiagnosticsPage(rawValue: page) else { throw DebugFailure("Unknown diagnostics page") }
                FugueDiagnosticsWindow.show(model: model, initialPage: target)
            case let value? where value.hasPrefix("settings:"):
                // Opens Settings on a page ("settings:interface"); "settings:close" closes it.
                let page = String(value.dropFirst("settings:".count))
                if page == "close" { model.showSettings = false; break }
                guard let target = SettingsPage(rawValue: page) else { throw DebugFailure("Unknown settings page") }
                model.pendingSettingsPage = target; model.showSettings = true
            case let value? where value.hasPrefix("sidebarFilter:"):
                // The sidebar's Filter text without native input ("sidebarFilter:" clears it).
                let query = String(value.dropFirst("sidebarFilter:".count))
                model.sidebarFilterExpanded = !query.isEmpty
                model.setSidebarFilterQuery(query)
            case let value? where value.hasPrefix("paletteQuery:"):
                // The palette's search text without native input (passive runs, web-parity.py).
                if !model.showPalette { model.showPalette = true }
                model.setPaletteQuery(String(value.dropFirst("paletteQuery:".count)))
            case let value? where value.hasPrefix("palettePage:"):
                // A palette page as its command opens it ("palettePage:theme", "palettePage:choice.fontSize").
                let page = String(value.dropFirst("palettePage:".count))
                switch page {
                case "theme": model.openPaletteSubpage(.theme)
                case "newSessionOnHost": model.openPaletteSubpage(.newSessionOnHost)
                case "addRemoteHost": model.openPaletteSubpage(.addRemoteHost)
                case "editRemoteHost": model.openPaletteSubpage(.editRemoteHost)
                case "goToDirectory": model.goToDirectory()
                case "renamePane":
                    guard let id = model.focusedPane?.id else { throw DebugFailure("No focused pane") }
                    model.openPaletteSubpage(.renamePane(id))
                case let id where id.hasPrefix("choice."): model.openPaletteSubpage(.choice(String(id.dropFirst("choice.".count))))
                case "changeShortcut": model.openPaletteSubpage(.changeShortcut)
                case "agentRelay": model.openAgentRelayPalette()
                case "movePaneToTab": model.choosePaneTabDestination()
                case let id where id.hasPrefix("status."):
                    guard let state = ProgramActivityState(rawValue: String(id.dropFirst("status.".count))) else { throw DebugFailure("Unknown status") }
                    model.openPaletteSubpage(.activityStatus(state))
                case let id where id.hasPrefix("sound."):
                    guard let state = ProgramActivityState(rawValue: String(id.dropFirst("sound.".count))) else { throw DebugFailure("Unknown status") }
                    model.openPaletteSubpage(.activityStatus(state))
                    model.openNestedPaletteSubpage(.activitySound(state))
                default: throw DebugFailure("Unknown palette page")
                }
            case let value? where value.hasPrefix("lookSetting:"):
                // A palette look or behaviour row's setting, under the Web Shell's key
                // (web-parity.py's look scenarios): "lookSetting:inactiveFade=content".
                let parts = value.dropFirst("lookSetting:".count).split(separator: "=", maxSplits: 1).map(String.init)
                guard parts.count == 2 else { throw DebugFailure("lookSetting:<key>=<value>") }
                try DebugControlServer.applyLookSetting(key: parts[0], value: parts[1], model: model)
            case let value? where value.hasPrefix("paneMove:"):
                // The focused pane moved as the app's menus and pane drag move it (web-parity.py):
                // "paneMove:newTab", "paneMove:tab:<tab UUID>", "paneMove:drop:<left|right|up|down|swap>:<pane UUID>"
                // (dropped on a pane of its tab), "paneMove:strip:<tab UUID>" (dropped on a tab).
                let parts = value.split(separator: ":").map(String.init)
                guard let pane = model.focusedPane?.id else { throw DebugFailure("No focused pane") }
                switch parts.dropFirst().first {
                case "newTab":
                    guard model.canMovePaneToNewTab(pane) else { throw DebugFailure("Move Pane to New Tab not available") }
                    model.movePaneToNewTab(pane)
                case "tab":
                    guard parts.count == 3, let tab = UUID(uuidString: parts[2]), model.canMovePaneToTab(tab, pane: pane) else { throw DebugFailure("Move Pane to Tab not available") }
                    model.movePaneToTab(tab, pane: pane)
                case "cancel":
                    guard parts.count == 3, let target = UUID(uuidString: parts[2]),
                          let payload = model.beginPaneDrag(pane) else { throw DebugFailure("Pane drag not available") }
                    model.finishPaneDragSession(payload.token, input: model.paneDragging.input)
                    guard !model.dropPane(payload, target: target, placement: .swap) else {
                        throw DebugFailure("Cancelled drag accepted a late drop")
                    }
                case "drop":
                    guard parts.count == 4, let placement = PaneDropPlacement(rawValue: parts[2]), let target = UUID(uuidString: parts[3]),
                          let payload = model.beginPaneDrag(pane) else { throw DebugFailure("Pane drag not available") }
                    guard model.dropPane(payload, target: target, placement: placement) else { model.paneDragging.end(); throw DebugFailure("Drop refused") }
                case "strip":
                    guard parts.count == 3, let payload = model.beginPaneDrag(pane) else { throw DebugFailure("Pane drag not available") }
                    guard model.dropPaneOnTabStrip(payload, destinationTab: UUID(uuidString: parts[2])) else { model.paneDragging.end(); throw DebugFailure("Drop refused") }
                default: throw DebugFailure("Unknown pane move")
                }
            case "remoteHosts:workspaceEdit", "remoteHosts:workspaceCancel":
                // A transient record exercises sheet parenting without writing
                // to the registry, opening a connection or requiring a token.
                let env = ProcessInfo.processInfo.environment
                guard env["FUGUE_STATE_DIR"] != nil, env["FUGUE_NO_MENU_BAR_HELPER"] == "1" else {
                    throw DebugFailure("Host editor fixtures require an isolated server")
                }
                let openEditor = request.value == "remoteHosts:workspaceEdit"
                try MainActor.assumeIsolated {
                    let controller = AddRemoteHostWindowController.shared
                    if openEditor {
                        guard controller.panel == nil, window.attachedSheet == nil else {
                            throw DebugFailure("A sheet is already open")
                        }
                        let fixture = RemoteHostRecord(id: UUID(), label: "Studio",
                                                       address: "https://studio.example.org", kind: .http, token: nil)
                        controller.presentEdit(host: fixture, over: window)
                    } else {
                        guard controller.panel?.sheetParent === window else {
                            throw DebugFailure("No workspace host editor")
                        }
                        controller.dismiss()
                    }
                }
            case let value? where value.hasPrefix("remoteHosts:probe:"):
                let env = ProcessInfo.processInfo.environment
                guard env["FUGUE_STATE_DIR"] != nil, env["FUGUE_NO_MENU_BAR_HELPER"] == "1",
                      let port = UInt16(value.dropFirst("remoteHosts:probe:".count)), port >= 1024 else {
                    throw DebugFailure("Host probes require an isolated server and a test port")
                }
                MainActor.assumeIsolated {
                    Self.rejectedHostProbe = false
                    RemoteHostManager.shared.addAndConnect(rawAddress: "http://127.0.0.1:\(port)",
                                                           token: "fixture-only", label: "Studio") { result in
                        if case .failure = result { Self.rejectedHostProbe = true }
                    }
                }
            case "sidebarHosts:none":
                model.sidebarHostFilter = .selected([])
            case "sidebarHosts:missing":
                // A selected host can disappear while the sidebar is open.
                model.selectOnlyHostInFilter(UUID().uuidString)
            case "sidebarHosts:all":
                model.sidebarHostFilter = .all
            case "remoteHosts:reconnect":
                // Connects every saved remote host again, as the app does at launch.
                MainActor.assumeIsolated { RemoteHostManager.shared.hosts.forEach { RemoteHostManager.shared.reconnect(hostID: $0.id) } }
            case let value? where value.hasPrefix("language:"):
                // Sets Settings › Interface › Language ("language:zh-Hans", "language:en", "language:system").
                guard let language = AppLanguage(rawValue: String(value.dropFirst("language:".count))) else { throw DebugFailure("Unknown language") }
                model.language = language
            default: throw DebugFailure("Unsupported toggle")
            }
        case "sidebarGroup":
            guard model.tabStyle.isSidebar, model.sidebarVisible, let value = request.value, ["expanded", "collapsed"].contains(value) else { throw DebugFailure("A visible sidebar and valid group state are required") }
            model.sidebarGroupCollapsed = value == "collapsed"
        default: throw DebugFailure("Unsupported operation")
        }

    }

    /// The shared server settings pages (Integrations, Scheduled Tasks, Remote Hosts): whether
    /// they run on a server and their store has read everything once, so a capture does not catch
    /// "Reading Fugue Server's settings…". Read on the main thread, as the rest of the snapshot.
    private static func serverSettingsState() -> [String: Any] {
        MainActor.assumeIsolated { () -> [String: Bool] in
            let settings = TerminalServerSettings.shared
            let store = settings.store
            // No URL or tokens in the debug snapshot.
            return ["runsOnServer": settings.runsOnServer, "connected": store?.isConnected ?? false,
                    "hasReadEverything": store?.hasReadEverything ?? false,
                    "rejectedHostProbe": Self.rejectedHostProbe,
                    "triggerLimitsAtMaximum": store?.feishuConfig?.bridge["personal_trigger_idle_close_minutes"] as? Int == 4320
                        && store?.feishuConfig?.bridge["personal_trigger_max_idle_tabs"] as? Int == 50,
                    "triggerLimitsApplied": store?.feishuConfig?.bridge["personal_trigger_idle_close_minutes"] as? Int == 0
                        && store?.feishuConfig?.bridge["personal_trigger_max_idle_tabs"] as? Int == 3,
                    "personalTriggerAvailable": store?.supports("feishu_personal_trigger.v1") ?? false,
                    "personalTriggerEnabled": store?.feishuConfig?.bridgeBool("personal_trigger_enabled", default: false) ?? false,
                    "personalSendingFooterAvailable": store?.supports("feishu_send_as_user_footer.v1") ?? false,
                    "personalSendingFooterEnabled": !(store?.feishuConfig?.bridge["send_as_user_footer"] as? String ?? "").isEmpty,
                    "personalSendingPluginsAvailable": store?.supports("feishu_send_as_user_plugins.v1") ?? false,
                    "personalSendingBuiltIn": ["", "builtin:openapi"].contains(store?.feishuConfig?.bridge["send_as_user_provider"] as? String ?? ""),
                    "personalSendingAvailable": store?.supports("feishu_send_as_user.v1") ?? false,
                    "personalSendingEnabled": store?.feishuConfig?.bridgeBool("allow_send_as_user", default: false) ?? false,
                    "webShellEnabled": store?.webShell?.enabled ?? false,
                    "webShellReady": store?.webShell?.url != nil]
        }
    }

    /// The saved remote hosts as this window's sidebar shows them: name, kind, connection state and
    /// reason (`RemoteHostConnectionState`), and the sessions under each (web-parity.py compares
    /// them with the Web Shell's host list).
    private static func remoteHostsState(model: WorkspaceModel) -> [[String: Any]] {
        MainActor.assumeIsolated {
            let manager = RemoteHostManager.shared
            let sessions = model.sessionStore.sessions.filter { !$0.isClosed }
            return manager.hosts.map { host -> [String: Any] in
                var entry: [String: Any] = ["id": host.id.uuidString, "name": host.displayName, "address": host.address,
                                            "sessions": sessions.filter { $0.remoteHostID == host.id }.map(\.workspaceName)]
                switch manager.state(for: host.id) {
                case .connecting: entry["state"] = "connecting"
                case .connected: entry["state"] = "connected"
                case .reconnecting(let attempt, _): entry["state"] = "reconnecting"; entry["attempt"] = attempt
                case .disconnected(let reason):
                    entry["state"] = "disconnected"
                    if let reason, !reason.isEmpty { entry["reason"] = reason }
                }
                return entry
            }
        }
    }

    private func snapshot(_ window: WorkspaceWindow, text: Bool) -> [String: Any] {
        let model = window.model
        func rect(_ rect: NSRect) -> [String: Double] { ["x": rect.minX, "y": rect.minY, "width": rect.width, "height": rect.height] }
        func contentRect(_ view: NSView) -> NSRect {
            guard let root = window.contentView else { return .zero }
            var frame = view.convert(view.bounds, to: root)
            if !root.isFlipped { frame.origin.y = root.bounds.height - frame.maxY }
            return frame
        }
        let targets = model.paneFrames()
        let shortcutHintsShown = TabShortcutHintMonitor.monitor(for: window)?.showsHints ?? false
        var headers: [UUID: PaneHeaderView] = [:]
        var renderedHeaders: [[String: Any]] = []
        func collectHeaders(_ view: NSView) {
            if let header = view as? PaneHeaderView, let id = header.paneID {
                headers[id] = header
                renderedHeaders.append(["pane": id.uuidString,
                    "viewIdentity": String(describing: ObjectIdentifier(header)),
                    "rect": rect(contentRect(header)), "visible": !header.isHiddenOrHasHiddenAncestor,
                    "presentationEligible": header.presentationEligible])
            }
            view.subviews.forEach(collectHeaders)
        }
        if let root = window.contentView { collectHeaders(root) }
        let panes: [[String: Any]] = model.tabs.flatMap(\.paneIDs).compactMap { id in
            guard let pane = model.panes[id] else { return nil }
            var result: [String: Any] = ["id": id.uuidString, "title": pane.title, "reportedTitle": pane.reportedTitle, "program": pane.programName,
                "programIcon": ProgramIconCatalog.definition(for: pane.programName)?.id ?? "terminal", "cwd": pane.cwd, "starting": pane.starting,
                "acceptsInput": pane.acceptsInput, "pendingInputBytes": pane.pendingInputBytes,
                "searchOpen": pane.searchOpen, "searchQuery": pane.searchQuery,
                "searchTotal": pane.searchState.total, "mounted": pane.view?.window === window,
                "tabAttentionState":pane.tabAttention?.state ?? -1,
                "unseenStatusState":pane.unseenStatus?.state ?? -1, "seenStatusCount":pane.seenStatusKeys.count,
                "usesServerActivity": pane.usesServerActivity, "activityPhase": pane.serverActivity?.phase ?? "",
                "viewIdentity": pane.view.map { $0.debugIdentity.uuidString } ?? "",
                "presentationEligible": pane.view?.presentationEligible == true,
                "focused": model.focusedPane?.id == id,
                "responder": window.firstResponder === pane.view]
            result["displayTitle"] = pane.displayTitle
            result["titlePath"] = pane.titlePath
            result["scrollReceipts"] = pane.view?.debugScrollReceipts ?? 0
            result["lastScrollReceipt"] = pane.view?.debugLastScrollReceipt ?? [:]
            result["trackpadEvents"] = pane.view?.debugTrackpadEvents ?? 0
            result["lastTrackpadEvent"] = pane.view?.debugLastTrackpadEvent ?? [:]
            result["target"] = targets.first(where: { $0.id == id }).map { rect($0.rect) }
            result["floating"] = model.floatingGroup(for: id) != nil
            result["minimized"] = model.floatingGroup(for: id)?.minimized ?? false
            result["alternateScreen"] = tc_terminal_alternate_screen(pane.engine)
            // The terminal's grid and who set it: a mirror window or the Web Shell ("server").
            result["grid"] = [Int(pane.currentGridSize.columns), Int(pane.currentGridSize.rows)]
            result["gridOwner"] = { switch pane.gridOwner { case .desktop: return "desktop"; case .web: return "web"; case .server: return "server" } }()
            result["headerHeight"] = model.headerHeight(for: id)
            result["programBackground"] = pane.programBackground.map { $0 as Any } ?? NSNull()
            result["chromeProgramBackground"] = model.chromeProgramBackground(for: pane).map { $0 as Any } ?? NSNull()
            if let header = headers[id] {
                result["header"] = ["actual": rect(contentRect(header)),
                    "titleHovered": header.titleHovered,
                    "titleRegion": rect(header.titleRegion),
                    "visible": !header.isHiddenOrHasHiddenAncestor, "presentationEligible": header.presentationEligible,
                    "buttons": header.subviews.compactMap { view -> [String: Any]? in
                        guard let button = view as? NSButton, !button.isHidden else { return nil }
                        return ["label": button.accessibilityLabel() ?? "", "rect": rect(contentRect(button)),
                                "enabled": button.isEnabled, "presentationEligible": !button.isAccessibilityHidden()]
                    }]
            }
            if let view = pane.view, view.window === window {
                result["actual"] = rect(contentRect(view)); result["viewDark"] = view.dark
                result["themeID"] = view.themeID ?? ""
                result["interfaceAppearance"] = view.interfaceAppearance.jsonObject
                result["viewAlpha"] = view.alphaValue
                result["selectionPreferences"]=view.selectionPreferences.jsonObject
                result["copyAnimationCount"]=view.copyAnimationCount
                result["copyAnimating"]=view.isCopyAnimating
                result["cursorPreferences"] = view.cursorPreferences.jsonObject
                result["inputPreferences"] = view.inputPreferences.jsonObject
                result["paddingPreferences"] = view.paddingPreferences.jsonObject
                result["colorPreferences"] = view.colorPreferences.jsonObject
                result["effectiveTextContrast"] = view.improveTextContrast || view.colorPreferences.forceThemePalette
                result["historyScrollFraction"] = view.historyScrollFraction
                var requestedCursor = TCCursor()
                if tc_terminal_cursor(pane.engine, &requestedCursor) {
                    let displayedCursor = view.cursorPreferences.resolve(requestedCursor)
                    result["cursor"] = ["requestedStyle": requestedCursor.style, "style": displayedCursor.style,
                                        "blinking": displayedCursor.blinking, "visible": displayedCursor.visible]
                }
                result["fontName"] = view.debugFontName
                result["fallbackFonts"] = view.debugFallbackNames
                result["ligatures"] = view.typography.ligatures
                result["shapedRuns"] = view.debugShapedRuns
                result["shapingCacheCount"] = view.debugShapingCacheCount
                result["cellSize"] = ["width": view.debugCellSize.width, "height": view.debugCellSize.height]
                result["viewFadedSurface"] = view.fadedSurface
                result["viewFloating"] = view.floating
                result["firstCell"] = rect(view.cellRect(0, 0))
                // The part of the grid the view shows: a grid another client made taller than the
                // view does not fit (web-parity's grid-bottom).
                result["viewRows"] = view.fittingGridRows
                result["firstShownRow"] = view.firstShownGridRow
                var scrollbar = TCScrollbar()
                if tc_terminal_scrollbar(pane.engine, &scrollbar) {
                    result["scrollbar"] = ["offset": scrollbar.offset, "total": scrollbar.total, "visible": scrollbar.visible]
                }
                result["imagePlacements"] = view.debugInlineImagePlacementCount
                result["imageAnimationScheduled"] = view.debugImageAnimationScheduled
                result["inputDocument"] = view.debugUsesWindowInputDocument ? "window" : "private"
                let marked = view.hasMarkedText()
                result["preedit"] = ["marked": marked, "length": marked ? view.markedRange().length : 0]
            }
            if let editor = pane.searchBar?.field.currentEditor() as? NSTextView {
                let range = editor.selectedRange()
                result["searchSelection"] = ["location": range.location, "length": range.length]
            }
            if let selected = pane.searchState.selected { result["searchSelected"] = selected }
            result["historyTotal"] = pane.totalHistoryMatches
            if let first = pane.historyMatches.first {
                switch first.source {
                case .altScreenCapture: result["historySource"] = "screen"
                case .agentTranscript(let agent): result["historySource"] = agent
                }
            }
            if let selected = pane.selectedHistoryMatchIndex { result["historySelection"] = selected }
            if let exit = pane.exited { result["exit"] = exit }
            if text {
                let capture = pane.capture()
                result["capture"] = String(decoding: capture.utf8.suffix(1_048_576), as: UTF8.self)
                result["captureTruncated"] = capture.utf8.count > 1_048_576
                var count = 0
                if let bytes = tc_terminal_viewport_text(pane.engine, &count) {
                    let viewport = String(decoding: UnsafeBufferPointer(start: UnsafeRawPointer(bytes).assumingMemoryBound(to: UInt8.self), count: count), as: UTF8.self)
                    result["viewport"] = viewport
                    tc_buffer_free(bytes, count)
                    if let view = pane.view, view.window === window {
                        let lines = viewport.components(separatedBy: "\n")
                        let first = min(lines.count, view.firstShownGridRow)
                        result["shownText"] = lines[first..<min(lines.count, first + view.fittingGridRows)].joined(separator: "\n")
                    }
                }
            }
            return result
        }
        var controls: [[String: Any]] = []
        var materials: [[String: Any]] = []
        var renderedTerminals:[[String:Any]]=[]
        var paletteScrolls: [[String: Any]] = []
        var sidebarScroll: CGFloat?
        var tearoffPreviewFrame: NSRect?
        var tearoffPreviewWindowNumber: Int?
        var tearoffExpansion: Double?
        func visit(_ view: NSView) {
            if let terminal=view as?TerminalView {
                renderedTerminals.append(["pane":terminal.pane.id.uuidString,"viewIdentity":terminal.debugIdentity.uuidString,
                    "closed":terminal.pane.isClosed,"rect":rect(contentRect(terminal)),"visible": !terminal.isHiddenOrHasHiddenAncestor])
            }
            if let material = view as? WorkspaceMaterialView {
                var entry:[String:Any]=["kind":material.materialKind,"role":material.materialRole,"rect":rect(contentRect(material)),"visible": !material.isHiddenOrHasHiddenAncestor]
                entry["viewIdentity"]=material.debugIdentity.uuidString
                entry["presentationOpacity"]=material.layer?.presentation()?.opacity ?? material.layer?.opacity ?? 1
                let transform=material.layer?.presentation()?.transform ?? material.layer?.transform ?? CATransform3DIdentity
                entry["presentationScale"]=sqrt(transform.m11*transform.m11+transform.m12*transform.m12+transform.m13*transform.m13)
                if let pane=material.debugPaneID{entry["pane"]=pane.uuidString}
                materials.append(entry)
            }
            if model.showPalette, let scroll = view as? NSScrollView, !(scroll is NativeTabStripView) {
                paletteScrolls.append(["rect": rect(contentRect(scroll)), "viewport": rect(scroll.contentView.bounds),
                    "document": rect(scroll.documentView?.bounds ?? .zero)])
            }
            if let strip = view as? NativeTabStripView {
                if strip.vertical { sidebarScroll = strip.contentView.bounds.origin.y }
                if let preview = strip.tabInput.tearoffPreviewFrame { tearoffPreviewFrame = preview }
                if let number = strip.tabInput.tearoffPreviewWindowNumber { tearoffPreviewWindowNumber = number }
                if let value = strip.tabInput.tearoffExpansion { tearoffExpansion = value }
                let eligible = !strip.isHiddenOrHasHiddenAncestor && model.chromeControlsAdmitted(style: model.tabStyle, revision: model.paneGeometryRevision) &&
                    (strip.vertical ? model.tabStyle.isSidebar && model.sidebarVisible : !model.tabStyle.isSidebar)
                func documentRect(_ value: NSRect) -> [String: Double] {
                    var local = value
                    if !strip.host.isFlipped { local.origin.y = strip.host.bounds.height - value.maxY }
                    var converted = strip.host.convert(local, to: window.contentView)
                    if window.contentView?.isFlipped == false { converted.origin.y = (window.contentView?.bounds.height ?? 0) - converted.maxY }
                    return rect(converted)
                }
                controls.append(["kind": "NativeTabStripView", "rect": rect(contentRect(strip)), "vertical": strip.vertical,
                    "previewTab": strip.tabInput.hoverCard.presentedTabID?.uuidString ?? "",
                    "selectionRevealInset": strip.selectionRevealInset,
                    "edgeFadeWidth": strip.edgeFadeWidth,
                    "tabs": strip.tabFrames.map { ["id": $0.key.uuidString, "rect": documentRect($0.value)] as [String: Any] },
                    "closeTargets": strip.tabCloseFrames.map { ["id": $0.key.uuidString, "rect": documentRect($0.value)] as [String: Any] },
                    "clip": rect(strip.contentView.bounds), "document": rect(strip.host.frame), "documentFlipped": strip.host.isFlipped,
                    "presentationEligible": eligible, "hidden": !eligible])
            }
            if view is DividerView || view is PaneMoveView || view is FloatingPointerView || view is SidebarResizeView {
                let eligible = (view as? SidebarResizeView).map { !$0.isAccessibilityHidden() } ?? (view as? PaneMoveView)?.presentationEligible ?? (view as? FloatingPointerView)?.presentationEligible() ?? true
                var control: [String: Any] = ["kind": String(describing: type(of: view)), "rect": rect(contentRect(view)),
                    "presentationEligible": eligible, "hidden": view.isHiddenOrHasHiddenAncestor || !eligible]
                if let divider = view as? DividerView { control["axis"] = divider.axis.rawValue }
                if let sidebar = view as? SidebarResizeView { control["dragging"] = sidebar.dragging }
                if let floating = view as? FloatingPointerView {
                    control["resizing"] = floating.resizing
                    if let edge = floating.resizeEdge { control["resizeEdge"] = edge.rawValue }
                }
                controls.append(control)
            }
            view.subviews.forEach(visit)
        }
        if let root = window.contentView { visit(root) }
        var drag: [String: Any] = ["active": model.paneDragging.payload != nil,
            "nativeBegins": model.paneDragging.nativeBegins, "nativeEnds": model.paneDragging.nativeEnds]
        if let operation = model.paneDragging.nativeLastOperation { drag["nativeLastOperation"] = operation }
        if let payload = model.paneDragging.payload { drag["pane"] = payload.pane.uuidString }
        if let preview = model.paneDragging.preview {
            drag["preview"] = ["pane": preview.pane.uuidString, "placement": preview.placement.rawValue, "rect": rect(preview.rect)]
        }
        var palette: [String: Any] = ["visible": model.showPalette, "query": model.paletteQuery,
            "selection": model.paletteSelection.index, "scrollViews": paletteScrolls,
            "mode": model.palettePaneTransfer != nil ? "paneTabTransfer" : model.paletteRenameWorkspace ? "workspaceRename" : model.paletteRenameTabID != nil ? "rename" : "commands",
            // The page chip and the row titles as last drawn (full regression assertions).
            "subpage": model.paletteSubpage?.chip ?? "", "rows": model.showPalette ? model.paletteRenderedRows : [],
            // Rows as shown in the interface language.
            "displayedRows": model.showPalette ? model.paletteRenderedRows.map { L($0) } : [], "language": model.language.rawValue,
            // Each row's [detail, section] (web-parity.py compares catalogues, not only pixels).
            "rowDetails": model.showPalette ? model.paletteRenderedDetails : []]
        if model.paletteSubpage == .addRemoteHost {
            palette["hostSaveFailed"] = model.paletteAddHostError != nil
        }
        if let tab = model.paletteRenameTabID { palette["renameTab"] = tab.uuidString }
        if let context = model.palettePaneTransfer {
            palette["sourceTab"] = context.tab.uuidString; palette["sourcePane"] = context.pane.uuidString
            palette["destinations"] = model.paneTabDestinations.map { ["id": $0.id.uuidString, "title": $0.title] }
        }
        var tabDrag: [String: Any] = ["phase": "idle"]
        if let value = model.tabDragging.state {
            tabDrag = ["phase": value.settling ? "settling" : value.dragging ? "dragging" : "pressed", "tab": value.tab.uuidString,
                       "originalOrder": value.originalOrder.map { $0.uuidString }, "previewOrder": value.order.map { $0.uuidString },
                       "previewFrame": rect(value.previewFrame), "detaching": value.detaching, "nativePreview": value.nativePreview,
                       "detachDistance": TabLiftGeometry.detachDistance(for: value.style),
                       "detachBoundary": TabLiftGeometry.detachDistance(for: value.style) - 1, "detachBoundaryInclusive": false]
            if let preview = tearoffPreviewFrame {
                tabDrag["tearoffPreviewScreenFrame"] = rect(preview)
                tabDrag["tearoffPreviewWindow"] = tearoffPreviewWindowNumber
                tabDrag["tearoffExpansion"] = tearoffExpansion
            }
        }
        // Where a dragged tab would land in this window: a session and a slot, or a new session.
        var tabDrop: [String: Any] = [:]
        if let target = model.sessionStore.tabDropTarget {
            tabDrop = ["session": target.session.flatMap { model.sessionStore.session(for: $0)?.workspaceName } ?? "",
                       "index": target.index, "newSession": target.session == nil]
        }
        let sidebarActivityRows: [[String]] = model.sidebarShowsActivity ? model.sidebarMatchingSessionTabs.compactMap { item in
            guard let state = item.session.sidebarActivityState(item.tab)?.state else { return nil }
            return [state.rawValue, item.session.workspaceName, item.tab.label ?? item.session.panes[item.tab.focused]?.title ?? ""]
        } : []
        let activityPanelRows: [[String]] = WorkspaceActivityProjection.entries(tabs: model.tabs, panes: model.panes, preferences: model.notifications)
            .map { [$0.label ?? $0.pane.title, model.workspaceName] }
        // The sidebar footer's tips as SidebarFooterView builds them, measured by ShortcutTipView (a
        // passive window is never key, so it never shows them).
        let tipPalette = ShortcutTipPalette(theme: TerminalTheme(dark: model.dark, theme: model.theme, interface: model.interfaceAppearance))
        let footerTips: [[String: Any]] = [
            ShortcutTip("New Session", actionID: "newSession", fallback: "⇧⌘N", controller: model.shortcutController, above: true),
            ShortcutTip("Add Remote Host", above: true),
        ].map { tip in
            let width = ShortcutTipView.width(for: tip, palette: tipPalette)
            // A passive fixture cannot make the tracking view key. Exercise
            // placement for a right-hand footer at the window and screen edges.
            let anchor = NSRect(x: 1239, y: 10, width: 30, height: 30)
            let size = NSSize(width: width, height: ShortcutToolTipController.height)
            let work = NSRect(x: -320, y: -120, width: 1920, height: 1080)
            let free = ShortcutTipPlacement.frame(size: size, anchor: anchor, above: tip.above, screen: work)
            let flush = ShortcutTipPlacement.frame(size: size, anchor: anchor, above: tip.above,
                                                    screen: NSRect(x: 0, y: 0, width: 1280, height: 800))
            return ["title": tip.title, "shortcut": tip.shortcut, "above": tip.above, "width": width,
                    "freeCenter": free.midX, "freeBottom": free.minY, "flushRight": flush.maxX]
        }
        // Same 1280 x 800 workspace and lower sidebar anchor as the
        // Windows placement fixture. AppKit's screen y axis points up.
        let previewEdge: [String: CGFloat] = {
            let row = NSRect(x: 10, y: 55, width: 220, height: 30)
            let size = NSSize(width: 280, height: 130)
            let free = TabHoverCardLogic.frame(size: size, row: row, style: .left,
                                              screen: NSRect(x: -80, y: -140, width: 1920, height: 1060))
            let flush = TabHoverCardLogic.frame(size: size, row: row, style: .left,
                                               screen: NSRect(x: 0, y: 0, width: 1280, height: 800))
            return ["left": free.minX, "top": 800 - free.maxY, "bottom": 800 - free.minY,
                    "flushBottom": 800 - flush.minY]
        }()
        let tips = ShortcutToolTipController.shared
        let shortcutTip: [String: Any] = tips.isVisible
            ? ["title": tips.tip?.title ?? "", "shortcut": tips.tip?.shortcut ?? "", "width": tips.panel?.frame.width ?? 0] : [:]
        return ["id": window.windowNumber, "key": window.isKeyWindow, "active": NSApp.isActive, "tabDrag": tabDrag, "tabDrop": tabDrop,
                "sidebarScroll": sidebarScroll.map { Double($0) } ?? -1,
                "sessionDragTilt": model.sessionDragging.state?.tilt ?? 0, "sessionDragLifted": model.sessionDragging.lifted != nil,
                "workspaceName":model.workspaceName,"windowTitle":window.title,
                "sessionNames": model.sessionStore.sessions.filter { !$0.isClosed }.map(\.workspaceName),
                // Windows showing the same sessions (a pulled-out tab's mirror), by window id.
                "mirrorWindows": NSApp.windows.compactMap { $0 as? WorkspaceWindow }.filter { other in
                    other !== window && !other.model.isClosed &&
                        model.sessionStore.mirrorStores.contains { $0 === other.model.sessionStore }
                }.map(\.windowNumber),
                "palette": palette, "activityVisible": model.showActivity,
                "sessionSwitcherVisible": model.showSessionPopup,
                "closeConfirmationVisible": CloseConfirmationPresenter.shared.popover?.isShown == true,
                // Show Activity in either form (the Activity panel or the sidebar's list), the sidebar
                // list's rows (state, session, tab title), the panel's rows, the footer's New Session on
                // Host popover and its tips (web-parity.py's activity and hosts checks).
                "activityShown": model.activityShown, "sidebarShowsActivity": model.sidebarShowsActivity,
                "sidebarActivityRows": sidebarActivityRows, "activityPanelRows": activityPanelRows,
                "newSessionHostPopover": model.showSidebarNewSessionHostPopover,
                "footerTips": footerTips, "shortcutTip": shortcutTip,
                "previewEdge": previewEdge,
                "activeInput": DebugInputObservation.snapshot(window: window, model: model),
                "paneDrag": drag,
                "visible": window.isVisible, "occlusionVisible": window.occlusionState.contains(.visible),
                "windowActive": model.windowActive,
                "content": rect(window.contentView?.bounds ?? .zero), "screenFrame": rect(window.frame), "windowMovable": window.isMovable,
                "windowOpacity": window.alphaValue,
                "backingScale": window.backingScaleFactor,
                "selectedTab": model.selectedTab?.uuidString ?? "", "zoomed": model.zoomed?.uuidString ?? "",
                "interfaceAppearance": model.interfaceAppearance.jsonObject, "materials": materials,"renderedTerminals":renderedTerminals,
                "animation": model.animationStyle.rawValue, "colorScheme": model.colorScheme.rawValue, "dark": model.dark,
                "themes": model.themeSelection.jsonObject, "themeID": model.themeID,
                "themeEditorRequested": model.themeEditorDraft != nil,
                "themeImporting": model.importThemeFile, "themeImportLoading": model.themeImportLoading, "themeImportError": model.themeImportError ?? "",
                "customThemes": model.customThemes.map { ["id": $0.id, "name": $0.name, "appearance": $0.appearance, "sourceFileName": $0.sourceFileName ?? ""] },
                "importedThemes": model.importedThemes.map { ["id": $0.id, "name": $0.name, "appearance": $0.appearance, "sourceFileName": $0.sourceFileName ?? ""] },
                "typography": model.typography.jsonObject, "fontSize": model.fontSize,
                "restoreSessionsOnLaunch": model.restoresSessionsOnLaunch,
                "selectionPreferences":model.selectionPreferences.jsonObject,
                "paneBehavior":model.paneBehavior.debugSnapshot,
                "cursorEffect":window.cursorEffectOverlay.debugSnapshot,
                "cursorMotionAllowed":model.motionEnabled,
                "cursorShadersEnabled":model.cursorShadersEnabled,
                "cursorShader":model.cursorShader.rawValue,
                "localPreferences": model.localPreferences.jsonObject,
                "appIcon": model.appIcon.rawValue,
                "appIconVisibility": model.appIconVisibility.rawValue,
                "showWindowOnLaunch": model.showWindowOnLaunch,
                "keepRunningAfterLastWindowClosed": model.keepRunningAfterLastWindowClosed,
                "shortcuts": model.shortcutController?.preferences.jsonObject ?? ShortcutPreferences.standard.jsonObject,
                "configuration":model.shortcutController?.configurationObservation ?? [:],
                "shortcutActionCount": model.shortcutController?.actions.count ?? 0,
                "terminalBehavior": model.terminalBehavior.jsonObject,
                "terminalInput": model.terminalInput.jsonObject,
                "smoothTerminalResizing": model.smoothTerminalResizing,
                "notifications":model.notifications.jsonObject,
                "agentIntegrations":model.agentIntegrations?.snapshot ?? [:],
                "developer":model.developer.json,
                "localControlEndpoint":model.localControlEndpoint ?? "",
                "notificationRequestCount":model.notificationRequestCount,
                "activitySoundRequestCount":model.activitySoundRequestCount,
                "lastActivitySound":model.lastActivitySound?.rawValue ?? "",
                "notificationAuthorization":model.notificationAuthorization.rawValue,
                "activityDockBadgeCount":model.activityDockBadgeCount,
                "dockBadgeLabel":NSApp.dockTile.badgeLabel ?? "",
                "activityEntryCount":WorkspaceActivityProjection.entries(tabs:model.tabs,panes:model.panes,preferences:model.notifications).count,
                "lastTerminalNotification":model.lastTerminalNotification.map{["pane":$0.pane.uuidString,"title":$0.title,"body":$0.body]} ?? [:],
                "terminalPadding": model.terminalPadding.jsonObject,
                "terminalColors": model.terminalColors.jsonObject,
                "terminalSession": model.terminalSession.jsonObject,
                "tabIcons": model.tabIcons.jsonObject,
                "effectiveTextContrast": model.effectiveTextContrast,
                "improveTextContrastPreference": model.improveTextContrast,
                "settingsVisible": model.showSettings,
                "settingsBlocksInput": model.settingsBlocksInput,
                "aboutWindows": NSApp.windows.filter { $0.title == "About Fugue" && $0.isVisible }
                    .map { utility -> [String: Any] in
                        ["id": utility.windowNumber, "frame": rect(utility.frame),
                         "closable": utility.styleMask.contains(.closable),
                         "resizable": utility.styleMask.contains(.resizable),
                         "minimizable": utility.styleMask.contains(.miniaturizable)]
                    },
                "permissionWindows": NSApp.windows.filter { $0 is SystemPermissionsWindow && $0.isVisible }
                    .map { utility -> [String: Any] in
                        ["id": utility.windowNumber, "frame": rect(utility.contentLayoutRect),
                         "closable": utility.styleMask.contains(.closable),
                         "resizable": utility.styleMask.contains(.resizable),
                         "minimizable": utility.styleMask.contains(.miniaturizable)]
                    },
                "diagnosticsWindows": NSApp.windows.filter { $0 is FugueDiagnosticsWindow && $0.isVisible }
                    .map { utility -> [String: Any] in
                        let page = FugueDiagnosticsPage.allCases.first { $0.title == utility.title }
                        let (server, offersServerUpdate) = MainActor.assumeIsolated {
                            (FugueServerMonitor.shared.status.info, InstallCatchUpController.shared.offersServerUpdate)
                        }
                        return ["id": utility.windowNumber, "page": page?.rawValue ?? "", "frame": rect(utility.frame),
                                "serverPID": server?.server_pid ?? 0, "terminalCount": server?.block_count ?? 0,
                                "offersServerUpdate": offersServerUpdate]
                    },
                "workspaceHostEditor": MainActor.assumeIsolated {
                    AddRemoteHostWindowController.shared.panel?.sheetParent === window
                },
                "settingsWindow": NSApp.windows.compactMap { $0 as? WorkspaceSettingsWindow }
                    .first(where: { $0.workspaceModel === model && $0.isVisible })
                    .map { settings -> [String: Any] in
                        let split = (settings.contentViewController as? NSSplitViewController)?.splitView
                        return ["id": settings.windowNumber, "key": settings.isKeyWindow, "visible": settings.isVisible,
                                "page": settings.settingsNavigation?.route.page.rawValue ?? "",
                                "searching": settings.settingsNavigation?.route.search ?? false,
                                "canGoBack": settings.settingsNavigation?.canGoBack ?? false,
                                "canGoForward": settings.settingsNavigation?.canGoForward ?? false,
                                "hasSheet": settings.attachedSheet != nil, "frame": rect(settings.frame),
                                "sidebarWidth": split?.arrangedSubviews.first?.frame.width ?? 0,
                                "detailWidth": split?.arrangedSubviews.last?.frame.width ?? 0]
                    } ?? [:],
                "serverSettings": Self.serverSettingsState(),
                "remoteHosts": Self.remoteHostsState(model: model),
                "feishuTopicRouting": {
                    let bridge = model.feishuBridge ?? delegate?.feishuBridge
                    let summary = bridge.map { b in MainActor.assumeIsolated { b.topicRoutingSummary() } } ?? (0, 0, 0, model.tabs.count)
                    let sheetVisible = NSApp.windows.compactMap { $0 as? WorkspaceSettingsWindow }
                        .first(where: { $0.isVisible })?.attachedSheet != nil
                    return [
                        "defaultGroupID": model.feishuDefaultRoute?.chatID ?? "",
                        "defaultGroups": summary.0,
                        "routedTabs": summary.1,
                        "flatTabs": summary.2,
                        "totalTabs": summary.3,
                        "sheetVisible": sheetVisible,
                    ] as [String: Any]
                }(),
                "paneStyle": model.paneStyle.rawValue,
                "visibleTabButtons": WorkspaceTabBarButton.allCases.filter { model.isTabButtonVisible($0) }.map { $0.rawValue },
                "catchUpNotice": MainActor.assumeIsolated { InstallCatchUpController.shared.visibleNotices.map(\.kind.rawValue).joined(separator: " ") },
                "tabStyle": model.tabStyle.rawValue, "sidebarVisible": model.sidebarVisible, "sidebarWidth": model.sidebarWidth, "maximumSidebarWidth": model.maximumSidebarWidth,
                "sidebarGroupCollapsed": model.sidebarGroupCollapsed,
                "sidebarFilterExpanded": model.sidebarFilterExpanded,
                "sidebarFilterQuery": model.sidebarFilterQuery,
                "sidebarIncludesLocalHost": model.hostFilterIncludes(remoteHostID: nil),
                "sidebarHostSelectionEmpty": model.sidebarHostFilter == .selected([]),
                "sidebarDisplayedTabs": model.sidebarDisplayedTabs.map(\.id.uuidString),
                "sidebarChromeFrames": model.sidebarChromeFrames.mapValues(rect),
                "canvas": rect(model.layoutBounds()),
                "showsPaneHeaders": model.showsPaneHeaders,
                "geometry": ["toolbarHeight": model.toolbarHeight, "topInset": model.paneGeometry.topInset,
                    "headerHeight": model.paneGeometry.headerHeight, "headerContentOffset": model.paneGeometry.headerContentOffset,
                    "outerInset": model.paneGeometry.outerInset, "gutter": model.paneGeometry.gutter,
                    "tabHeight": model.paneGeometry.tabHeight, "tabWidth": PaneGeometry.tabWidth,
                    "headerControlSize": PaneGeometry.headerControlSize, "headerControlSpacing": PaneGeometry.headerControlSpacing,
                    "headerControlTrailing": PaneGeometry.headerControlTrailing],
                "windowMenuActions": NSApp.windowsMenu?.items.compactMap { item -> String? in
                    guard !item.isHidden, let action = item.action else { return nil }
                    return NSStringFromSelector(action)
                } ?? [],
                "windowControls": [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].compactMap { type -> [String: Any]? in
                    guard let button = window.standardWindowButton(type) else { return nil }
                    return ["type": type.rawValue, "rect": rect(contentRect(button)), "enabled": button.isEnabled,
                            "frame": rect(button.frame), "bounds": rect(button.bounds),
                            "parent": button.superview.map { String(describing: Swift.type(of: $0)) } ?? "none",
                            "parentFrame": button.superview.map { rect(contentRect($0)) } ?? [:]]
                },
                "firstResponder": window.firstResponder.map { String(describing: type(of: $0)) } ?? "",
                "pointerCursor": {
                    let current = NSCursor.current
                    if current === NSCursor.arrow { return "arrow" }
                    if current === NSCursor.iBeam { return "iBeam" }
                    if current === NSCursor.pointingHand { return "pointingHand" }
                    if current === NSCursor.resizeLeftRight { return "resizeLeftRight" }
                    if current === NSCursor.resizeUpDown { return "resizeUpDown" }
                    if current === NSCursor.openHand { return "openHand" }
                    if current === NSCursor.closedHand { return "closedHand" }
                    return String(describing: current)
                }(),
                "tabs": model.tabs.enumerated().map { index, tab in ["id": tab.id.uuidString, "panes": tab.paneIDs.map(\.uuidString), "focused": tab.focused.uuidString,
                    "muted": model.isTabMuted(tab.id),
                    "iconPanes": model.iconPaneIDs(for: tab).map(\.uuidString), "iconPrograms": model.iconPaneIDs(for: tab).compactMap { model.panes[$0]?.programName },
                    "serverFocusOrder": tab.serverFocusOrder.map { $0.map(\.uuidString) } as Any,
                    // The ⌘N badge the tab list shows while ⌘ is held (TabShortcutHintMonitor), in the
                    // session's own tab order (tabs above, or the sidebar's session list).
                    "shortcutHint": (shortcutHintsShown ? TabShortcutHintMonitor.shortcutNumber(for: index, total: model.tabs.count) : nil) as Any] as [String: Any] },
                "shortcutHintsShown": shortcutHintsShown,
                "panes": panes, "controls": controls, "renderedHeaders": renderedHeaders]
    }
}

/// Observe local marked state without reading composition contents, activating
/// an input context or enumerating input sources. A native editor is the control
/// case for terminal/provider comparisons in the explicitly owned debug app.
enum DebugInputObservation {
    static func snapshot(window: NSWindow, model: WorkspaceModel) -> [String: Any] {
        func state(_ kind: String, _ client: NSTextInputClient?) -> [String: Any] {
            let marked = client?.hasMarkedText() ?? false
            let length = marked ? (client?.markedRange().length ?? 0) : 0
            return ["kind": kind, "preedit": ["marked": marked, "length": length]]
        }
        if let terminal = window.firstResponder as? TerminalView,
           terminal.window === window, terminal.pane.view === terminal {
            var result = state("terminal", terminal)
            result["pane"] = terminal.pane.id.uuidString
            result["inputDocument"] = terminal.debugUsesWindowInputDocument ? "window" : "private"
            return result
        }
        guard let editor = window.firstResponder as? NSTextView else { return state("none", nil) }
        if model.showPalette, let field = model.paletteSearchField,
           field.window === window, field.currentEditor() === editor { return state("palette", editor) }
        if model.isInlineRenamingSession, let field = model.sidebarSessionRenameField,
           field.window === window, field.currentEditor() === editor { return state("sessionRename", editor) }
        if (model.sidebarFilterExpanded || model.isSidebarFiltering), let field = model.sidebarFilterField,
           field.window === window, field.currentEditor() === editor { return state("sidebarFilter", editor) }
        if let pane = model.panes.values.first(where: {
            $0.searchOpen && $0.searchBar?.window === window && $0.searchBar?.field.currentEditor() === editor
        }) {
            var result = state("find", editor)
            result["pane"] = pane.id.uuidString
            return result
        }
        return state("textEditor", editor)
    }
}

extension DebugControlServer {
    /// The settings behind the palette's look and behaviour rows, by the Web Shell's preference
    /// keys (fugue-server's PREF_SCHEMA), so a scenario sets on the app what it checks on the page.
    fileprivate static func applyLookSetting(key: String, value: String, model: WorkspaceModel) throws {
        func flag() throws -> Bool {
            guard value == "true" || value == "false" else { throw DebugFailure("\(key) takes true or false") }
            return value == "true"
        }
        func choice<T: RawRepresentable>(_: T.Type) throws -> T where T.RawValue == String {
            guard let parsed = T(rawValue: value) else { throw DebugFailure("\(key): unknown value \(value)") }
            return parsed
        }
        switch key {
        case "interfaceStyle": var next = model.interfaceAppearance; next.style = try choice(WorkspaceInterfaceAppearance.Style.self); model.interfaceAppearance = next
        case "tint": var next = model.interfaceAppearance; next.tintWithTheme = try flag(); model.interfaceAppearance = next
        case "selectionFg": model.selectionPreferences.foreground = try choice(TerminalSelectionColorSource.self)
        case "selectionBg": model.selectionPreferences.background = try choice(TerminalSelectionColorSource.self)
        case "copyOnSelect": model.selectionPreferences.copyOnSelection = try flag()
        case "ligatures": model.typography.ligatures = try flag()
        case "boldItalic": model.typography.boldItalic = try choice(FontStyleSynthesis.self)
        case "forceCursor": model.terminalBehavior.cursor.forceStyle = try flag()
        case "applicationLinks": model.terminalBehavior.applicationLinks = try choice(ApplicationLinkPolicy.self)
        case "optionKey": model.terminalInput.optionKey = try choice(TerminalOptionKey.self)
        case "smoothScrolling": model.terminalInput.smoothScrolling = try flag()
        case "autobalance": model.setAutobalanceSplits(try flag())
        case "focusFollowsMouse": var next = model.paneBehavior; next.focusFollowsMouse = try flag(); model.paneBehavior = next
        case "activeBorderColor":
            var next = model.paneBehavior
            next.highlightColor = try choice(ActivePaneHighlightColor.self)
            model.paneBehavior = next
        case "activeBorderCustomHex":
            guard let hex = PaneBehaviorPreferences.normalizedHex(value) else { throw DebugFailure("Invalid highlight color") }
            var next = model.paneBehavior
            next.customHighlightHex = hex
            model.paneBehavior = next
        case "activeBorderAnimation":
            var next = model.paneBehavior
            next.highlightAnimation = try choice(ActivePaneHighlightAnimation.self)
            model.paneBehavior = next
        case "activeBorder": var next = model.paneBehavior; next.highlightActivePane = try flag(); model.paneBehavior = next
        case "textContrast": model.improveTextContrast = try flag()
        case "forceThemePalette": model.terminalColors.forceThemePalette = try flag()
        case "useDisplayP3": model.terminalColors.useDisplayP3 = try flag()
        case "tabIconCount":
            guard let count = Int(value), (0...5).contains(count) else { throw DebugFailure("tabIconCount takes 0–5") }
            model.tabIcons.maximumIcons = count
        case "tabIconColor": model.tabIcons.colorMode = try choice(TabIconColorMode.self)
        case "sidebarTextSize":
            guard let size = Int(value), size == 0 || (13...15).contains(size) else { throw DebugFailure("sidebarTextSize takes 0 or 13–15") }
            model.sidebarTextPointSize = size == 0 ? nil : Double(size)
        case "inactiveFade": model.setInactivePaneFade(try choice(InactivePaneFade.self))
        case "fadeInactiveWindows": model.setFadeInactiveWindows(try flag())
        case "shellSample":
            switch value {
            case "empty": model.terminalSession.startupCommand = ""
            case "unfinished": model.terminalSession.startupCommand = "/bin/zsh -lc \"echo FUGUE-START-READY"
            case "complete": model.terminalSession.startupCommand = "/bin/zsh -lc \"echo FUGUE-START-READY\""
            default: throw DebugFailure("Unknown startup command sample")
            }
        case "preferGeneratedTitles": model.terminalSession.preferGeneratedTitles = try flag()
        case "includeIdleProcesses": var next = model.notifications; next.includeIdleProcesses = try flag(); model.notifications = next
        case "showProcessesInActivity": var next = model.notifications; next.showProcessesInActivity = try flag(); model.notifications = next
        case "terminalNotifications": var next = model.notifications; next.terminalNotifications = try flag(); model.notifications = next
        case "lineHeight":
            guard let percent = Double(value), (-50...200).contains(percent) else { throw DebugFailure("lineHeight takes -50–200") }
            model.typography.lineHeightAdjustment = percent
        case "cursorShaders": model.cursorShadersEnabled = try flag()
        case "cursorBlink":
            guard let ms = Double(value), (0...2000).contains(ms) else { throw DebugFailure("cursorBlink takes 0–2000 ms") }
            var next = model.terminalBehavior
            next.cursor.blinkSpeed = ms == 0 ? .off : [TerminalBlinkSpeed.fast, .normal, .slow].first { $0.presetMilliseconds == ms } ?? .custom
            if ms > 0 { next.cursor.blinkIntervalMilliseconds = ms }
            model.terminalBehavior = next
        case let button where button.hasPrefix("tabButton."):
            guard let id = WorkspaceTabBarButton(rawValue: String(button.dropFirst("tabButton.".count))) else { throw DebugFailure("Unknown tab button") }
            let want = try flag()
            if model.isTabButtonVisible(id) != want { model.toggleTabButton(id) }
        case let button where button.hasPrefix("paneButton."):
            guard let id = WorkspacePaneHeaderButton(rawValue: String(button.dropFirst("paneButton.".count))) else { throw DebugFailure("Unknown pane button") }
            let want = try flag()
            if model.isPaneButtonVisible(id) != want { model.togglePaneButton(id) }
        default: throw DebugFailure("Unknown look setting \(key)")
        }
    }
}

private struct DebugFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

private struct DebugRequest: Decodable {
    let op: String
    var window: Int?, pane: UUID?, tab: UUID?, axis: SplitAxis?, text: String?, keyCode: UInt16?, modifiers: [String]?
    var x: Double?, y: Double?, width: Double?, height: Double?, event: String?, value: String?
    var action: String?, duration: Double?, interval: Double?
    var clickCount: Int?
    var typography: TerminalTypography?, fontSize: Double?
    var themes: WorkspaceThemeSelection?
    var path: String?
    var interface: WorkspaceInterfaceAppearance?
    static let fields: [String: Set<String>] = [
        "hello": [], "state": ["text"], "quit": [], "newWindow": [], "reopen": [],
        "split": ["window", "pane", "axis"], "closePane": ["window", "pane"], "zoom": ["window", "pane"],
        "float": ["window", "pane"], "balance": ["window"], "claimSizes": ["window"], "focus": ["window", "pane"], "scrollHistory": ["window", "pane", "value"],
        "serverFocus": ["window", "tab", "pane"],
        "sessionHeaderAction": ["window", "value", "action"], "toolbarMenuAction": ["window", "value"],
        "tabMenuAction": ["window", "tab", "value", "x"], "tabPreview": ["window", "tab", "pane"],
        "newTab": ["window"], "holdCommand": ["window", "value"], "selectTab": ["window", "tab"], "selectSession": ["window", "value"], "find": ["window"], "text": ["window", "text"],
        "gesture": ["window", "pane", "action", "value", "x", "y"],
        "key": ["window", "text", "keyCode", "modifiers"], "pointer": ["window", "event", "x", "y", "modifiers", "clickCount"],
        "resize": ["window", "width", "height"], "animation": ["window", "value"], "appearance": ["window", "value"], "paneStyle": ["window", "value"], "paneHeaders": ["window", "value"],
        "tabStyle": ["window", "value"], "sidebar": ["window", "value"], "sidebarGroup": ["window", "value"],
        "toggle": ["window", "value"],
        "hover": ["window", "x", "y", "value"],
        "typography": ["window", "typography", "fontSize"], "theme": ["window", "themes"], "themeImport": ["window", "path"], "interface": ["window", "interface"], "themeRemove": ["window", "value"],
        "terminalMenu": ["window", "text", "modifiers"],
        "renderProbe": ["window", "pane", "value", "text"],
        "screenshot": ["window", "value"], "sampleWindows": ["window", "action", "duration", "interval"], "sample": ["window", "action", "pane", "axis", "width", "height", "duration", "interval", "value"]
    ]
    func validate(_ data: Data) throws {
        guard let fields = Self.fields[op], let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              !object.values.contains(where: { $0 is NSNull }),
              Set(object.keys).isSubset(of: fields.union(["op"])) else { throw DebugFailure("Unknown operation or field") }
        if let width, !width.isFinite || !(760...3000).contains(width) { throw DebugFailure("Invalid width") }
        if let height, !height.isFinite || !(440...2000).contains(height) { throw DebugFailure("Invalid height") }
        if let text, text.utf8.count > 32_768 { throw DebugFailure("Text exceeds 32 KiB") }
        if op == "state", text != nil, text != "capture" { throw DebugFailure("State text must be capture or omitted") }
        if let fontSize, !fontSize.isFinite || !WorkspaceModel.fontSizeRange.contains(Double(fontSize)) { throw DebugFailure("Invalid font size") }
        if op == "gesture" {
            guard window != nil, pane != nil, let action, ["pinch", "sidebar"].contains(action),
                  let value, ["began", "changed", "ended", "cancelled"].contains(value),
                  let x, let y, x.isFinite, y.isFinite, abs(x) <= 100, abs(y) <= 100,
                  action != "pinch" || abs(x) <= 0.25 && y == 0 else { throw DebugFailure("Invalid responder gesture") }
        }
        if op == "interface" {
            guard window != nil, let interface, interface.format == WorkspaceInterfaceAppearance.standard.format,
                  let nested = object["interface"] as? [String: Any], Set(nested.keys) == ["format", "style", "tintWithTheme", "paneGlass"],
                  !nested.values.contains(where: { $0 is NSNull }) else { throw DebugFailure("Invalid interface appearance") }
        }
        if op == "theme" {
            guard let themes, let nested = object["themes"] as? [String: Any],
                  Set(["format", "light", "dark"]).isSubset(of: Set(nested.keys)),
                  Set(nested.keys).isSubset(of: ["format", "light", "dark", "lightExtendedPalette", "darkExtendedPalette"]), window != nil,
                  themes.format == WorkspaceThemeSelection.standard.format,
                  !nested.values.contains(where: { $0 is NSNull }) else {
                throw DebugFailure("Invalid theme selection")
            }
        }
        if op == "themeImport" {
            guard window != nil, let path, path.hasPrefix("/"), path.count <= 4096,
                  !path.unicodeScalars.contains(where: { $0.value < 32 }) else { throw DebugFailure("An absolute theme path and window are required") }
        }
        if op == "themeRemove", window == nil || value == nil { throw DebugFailure("An imported theme ID and window are required") }
        if op == "typography" {
            let keys: Set<String> = ["format", "postScriptName", "characterSpacing", "characterSpacingUnit", "lineHeightAdjustment", "fontSmoothing"]
            guard let typography, let nested = object["typography"] as? [String: Any], keys.isSubset(of: Set(nested.keys)),
                  Set(nested.keys).isSubset(of: keys.union(["fallbackPostScriptNames", "ligatures"])),
                  !nested.values.contains(where: { $0 is NSNull }),
                  typography.postScriptName.count <= 200, typography == typography.normalized() else { throw DebugFailure("Unavailable font or invalid typography configuration") }
        }
    }
    func flags() throws -> NSEvent.ModifierFlags {
        var result: NSEvent.ModifierFlags = []
        let values: [String: NSEvent.ModifierFlags] = ["command": .command, "shift": .shift, "control": .control, "option": .option]
        for name in modifiers ?? [] {
            guard let value = values[name] else { throw DebugFailure("Unknown modifier") }
            result.insert(value)
        }
        return result
    }
}
#endif
