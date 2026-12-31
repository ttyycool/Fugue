import AppKit
import ApplicationServices
import ScreenCaptureKit

_ = NSApplication.shared
NSApp.setActivationPolicy(.prohibited)

struct HelperError: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { self.description = message }
}

func axVal(_ e: AXUIElement, _ name: String) -> CFTypeRef? {
    var result: CFTypeRef?
    return AXUIElementCopyAttributeValue(e, name as CFString, &result) == .success ? result : nil
}

func axStr(_ e: AXUIElement, _ name: String) -> String {
    axVal(e, name) as? String ?? ""
}

func axBool(_ e: AXUIElement, _ name: String) -> Bool? {
    (axVal(e, name) as? NSNumber)?.boolValue
}

func axFrame(_ e: AXUIElement) -> CGRect? {
    guard let p = axVal(e, kAXPositionAttribute),
          let z = axVal(e, kAXSizeAttribute),
          CFGetTypeID(p) == AXValueGetTypeID(),
          CFGetTypeID(z) == AXValueGetTypeID() else { return nil }
    var origin = CGPoint.zero
    var size = CGSize.zero
    guard AXValueGetValue(unsafeBitCast(p, to: AXValue.self), .cgPoint, &origin),
          AXValueGetValue(unsafeBitCast(z, to: AXValue.self), .cgSize, &size) else { return nil }
    return CGRect(origin: origin, size: size)
}

func setAXFrame(_ e: AXUIElement, rect: CGRect) {
    var pt = rect.origin
    var sz = rect.size
    if let pVal = AXValueCreate(.cgPoint, &pt) {
        _ = AXUIElementSetAttributeValue(e, kAXPositionAttribute as CFString, pVal)
    }
    if let sVal = AXValueCreate(.cgSize, &sz) {
        _ = AXUIElementSetAttributeValue(e, kAXSizeAttribute as CFString, sVal)
    }
}

func walkNodes(_ root: AXUIElement, maxDepth: Int = 26) -> [AXUIElement] {
    var out: [AXUIElement] = []
    func visit(_ node: AXUIElement, _ depth: Int) {
        guard depth <= maxDepth, out.count < 8000 else { return }
        out.append(node)
        let role = axStr(node, kAXRoleAttribute)
        if role == "AXBrowser" { return }
        for attr in [kAXChildrenAttribute, "AXSheets", "AXContents"] {
            if let children = axVal(node, attr) as? [AXUIElement] {
                for child in children { visit(child, depth + 1) }
            }
        }
    }
    visit(root, 0)
    return out
}

func verifyOwnedShippingApp(pid: Int32) throws -> (NSRunningApplication, AXUIElement) {
    guard AXIsProcessTrusted() else { throw HelperError("Accessibility permission not granted") }
    guard let app = NSRunningApplication(processIdentifier: pid) else {
        throw HelperError("Process \(pid) is not running")
    }
    let expectedPath = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        .appendingPathComponent("dist/Fugue.app").resolvingSymlinksInPath().path
    let actualPath = app.bundleURL?.resolvingSymlinksInPath().path ?? ""
    guard app.bundleIdentifier == "local.fugue.terminal", actualPath == expectedPath else {
        throw HelperError("Refusing non-owned target pid=\(pid) id=\(app.bundleIdentifier ?? "") bundle=\(actualPath)")
    }
    let ax = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(ax, 2.0)
    return (app, ax)
}

func ensureForeground(_ app: NSRunningApplication, pid: Int32) throws {
    if NSWorkspace.shared.frontmostApplication?.processIdentifier != pid {
        _ = app.activate(options: [.activateAllWindows])
    }
    let deadline = Date().addingTimeInterval(3.0)
    while NSWorkspace.shared.frontmostApplication?.processIdentifier != pid {
        if Date() > deadline {
            throw HelperError("Could not bring owned dist/Fugue.app (pid \(pid)) to foreground")
        }
        _ = app.activate(options: [.activateAllWindows])
        RunLoop.current.run(until: Date().addingTimeInterval(0.04))
    }
}

func selectAXWindow(_ ax: AXUIElement, kind: String) throws -> AXUIElement {
    let wins = (axVal(ax, kAXWindowsAttribute) as? [AXUIElement]) ?? []
    guard !wins.isEmpty else { throw HelperError("No AX windows found") }
    switch kind {
    case "settings":
        if let w = wins.first(where: { axStr($0, kAXIdentifierAttribute) == "fugue-settings-window" }) {
            return w
        }
        throw HelperError("Settings window not open")
    case "about":
        if let w = wins.first(where: {
            let id = axStr($0, kAXIdentifierAttribute)
            let title = axStr($0, kAXTitleAttribute)
            let f = axFrame($0) ?? .zero
            return id != "fugue-settings-window" && (title.contains("About") || (f.width < 500 && f.height < 500))
        }) {
            return w
        }
        throw HelperError("About panel not found")
    case "second":
        let workspaceWins = wins.filter {
            axStr($0, kAXIdentifierAttribute) != "fugue-settings-window" && (axFrame($0)?.width ?? 0) >= 500
        }
        guard workspaceWins.count >= 2 else { throw HelperError("Expected at least 2 workspace windows, got \(workspaceWins.count)") }
        return workspaceWins[0]
    case "workspace":
        if let w = wins.first(where: {
            axStr($0, kAXIdentifierAttribute) != "fugue-settings-window" && (axFrame($0)?.width ?? 0) >= 500
        }) {
            return w
        }
        return wins[0]
    default:
        return wins[0]
    }
}

func captureWindow(pid: Int32, ax: AXUIElement, kind: String, outPath: String) throws {
    let targetAX = try selectAXWindow(ax, kind: kind)
    guard let bounds = axFrame(targetAX) else { throw HelperError("Target window has no AX frame") }

    var shareable: SCShareableContent?
    var captureErr: Error?
    var done = false
    SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { content, err in
        shareable = content
        captureErr = err
        done = true
    }
    let deadline = Date().addingTimeInterval(4.0)
    while !done && Date() < deadline {
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
    }
    if let captureErr { throw captureErr }
    let ownedWindows = (shareable?.windows ?? []).filter { $0.owningApplication?.processID == pid }
    guard !ownedWindows.isEmpty else {
        throw HelperError("No on-screen SCWindow found for pid \(pid)")
    }
    let best = ownedWindows.min { lhs, rhs in
        let dl = abs(lhs.frame.minX - bounds.minX) + abs(lhs.frame.minY - bounds.minY) + abs(lhs.frame.width - bounds.width) + abs(lhs.frame.height - bounds.height)
        let dr = abs(rhs.frame.minX - bounds.minX) + abs(rhs.frame.minY - bounds.minY) + abs(rhs.frame.width - bounds.width) + abs(rhs.frame.height - bounds.height)
        return dl < dr
    }!

    let scale: CGFloat = NSScreen.main?.backingScaleFactor ?? 2.0
    let cfg = SCStreamConfiguration()
    cfg.width = max(2, Int((best.frame.width * scale).rounded()))
    cfg.height = max(2, Int((best.frame.height * scale).rounded()))
    cfg.includeChildWindows = true
    cfg.ignoreShadowsSingleWindow = true
    cfg.showsCursor = false
    cfg.colorSpaceName = CGColorSpace.sRGB

    var cgImage: CGImage?
    done = false
    captureErr = nil
    SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: best), configuration: cfg) { img, err in
        cgImage = img
        captureErr = err
        done = true
    }
    let deadline2 = Date().addingTimeInterval(4.0)
    while !done && Date() < deadline2 {
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
    }
    if let captureErr { throw captureErr }
    guard let cgImage,
          let png = NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:]) else {
        throw HelperError("Failed to encode PNG screenshot")
    }
    let url = URL(fileURLWithPath: outPath)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try png.write(to: url)
    print(JSONString(["ok": true, "path": url.path, "width": cgImage.width, "height": cgImage.height]))
}

func invokeMenu(ax: AXUIElement, path: [String]) throws {
    guard !path.isEmpty else { throw HelperError("Empty menu path") }
    guard let menuBarRef = axVal(ax, kAXMenuBarAttribute) else {
        throw HelperError("Menu bar unavailable")
    }
    let menuBar = unsafeBitCast(menuBarRef, to: AXUIElement.self)
    guard let topItems = axVal(menuBar, kAXChildrenAttribute) as? [AXUIElement] else {
        throw HelperError("Menu bar has no items")
    }
    let topTarget: AXUIElement
    if path[0] == "Fugue" || path[0] == "__APP__" {
        // Index 0 is Apple menu, index 1 is App menu
        guard topItems.count > 1 else { throw HelperError("App menu missing") }
        topTarget = topItems[1]
    } else if let found = topItems.first(where: { axStr($0, kAXTitleAttribute) == path[0] }) {
        topTarget = found
    } else {
        let titles = topItems.map { axStr($0, kAXTitleAttribute) }
        throw HelperError("Top menu '\(path[0])' not found in \(titles)")
    }

    var currentContainer = topTarget
    for segment in path.dropFirst().dropLast() {
        guard let subMenus = axVal(currentContainer, kAXChildrenAttribute) as? [AXUIElement],
              let menu = subMenus.first,
              let items = axVal(menu, kAXChildrenAttribute) as? [AXUIElement] else {
            throw HelperError("Submenu container empty at '\(segment)'")
        }
        guard let next = items.first(where: { axStr($0, kAXTitleAttribute) == segment }) else {
            let titles = items.map { axStr($0, kAXTitleAttribute) }.filter { !$0.isEmpty }
            throw HelperError("Submenu '\(segment)' not found in \(titles)")
        }
        currentContainer = next
    }

    let leafName = path.last!
    guard let subMenus = axVal(currentContainer, kAXChildrenAttribute) as? [AXUIElement],
          let menu = subMenus.first,
          let items = axVal(menu, kAXChildrenAttribute) as? [AXUIElement] else {
        throw HelperError("Leaf menu empty for '\(leafName)'")
    }
    guard let leaf = items.first(where: { axStr($0, kAXTitleAttribute) == leafName && axBool($0, "AXHidden") != true })
            ?? items.first(where: { axStr($0, kAXTitleAttribute) == leafName }) else {
        let titles = items.map { axStr($0, kAXTitleAttribute) }.filter { !$0.isEmpty }
        throw HelperError("Menu item '\(leafName)' not found in \(titles)")
    }
    if axBool(leaf, kAXEnabledAttribute) == false {
        throw HelperError("Menu item '\(leafName)' is disabled")
    }
    guard AXUIElementPerformAction(leaf, kAXPressAction as CFString) == .success else {
        throw HelperError("AXPress failed on menu item '\(leafName)'")
    }
    print(JSONString(["ok": true, "menu": path]))
}

func JSONString(_ dict: [String: Any]) -> String {
    guard let d = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]),
          let s = String(data: d, encoding: .utf8) else { return "{}" }
    return s
}

func findElement(ax: AXUIElement, id: String) -> AXUIElement? {
    let wins = (axVal(ax, kAXWindowsAttribute) as? [AXUIElement]) ?? []
    for w in wins {
        for node in walkNodes(w) where axStr(node, kAXIdentifierAttribute) == id {
            return node
        }
    }
    return nil
}

func run() throws {
    let args = Array(CommandLine.arguments.dropFirst())
    guard args.count >= 2, let pid = Int32(args[0]) else {
        throw HelperError("Usage: shipping-gui-helper <pid> <cmd> [args...]")
    }
    let cmd = args[1]
    let (app, ax) = try verifyOwnedShippingApp(pid: pid)

    switch cmd {
    case "activate":
        try ensureForeground(app, pid: pid)
        let deadline = Date().addingTimeInterval(4.0)
        var win: AXUIElement?
        while win == nil && Date() < deadline {
            win = try? selectAXWindow(ax, kind: "workspace")
            if win == nil { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
        }
        guard let win else { throw HelperError("Workspace window did not appear") }
        if let screen = NSScreen.main?.visibleFrame {
            let w: CGFloat = min(1240, screen.width - 80)
            let h: CGFloat = min(780, screen.height - 80)
            let x = screen.minX + ((screen.width - w) / 2).rounded()
            let y = (NSScreen.screens.first?.frame.height ?? 1080) - screen.maxY + 40
            setAXFrame(win, rect: CGRect(x: x, y: max(40, y), width: w, height: h))
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        print(JSONString(["ok": true, "title": axStr(win, kAXTitleAttribute)]))

    case "capture":
        guard args.count >= 4 else { throw HelperError("capture requires <kind> <out.png>") }
        try captureWindow(pid: pid, ax: ax, kind: args[2], outPath: args[3])

    case "menu":
        guard args.count >= 4 else { throw HelperError("menu requires <Top> <Item...>") }
        try ensureForeground(app, pid: pid)
        try invokeMenu(ax: ax, path: Array(args.dropFirst(2)))

    case "ax-click":
        guard args.count >= 3 else { throw HelperError("ax-click requires <identifier>") }
        try ensureForeground(app, pid: pid)
        let id = args[2]
        let deadline = Date().addingTimeInterval(4.0)
        var elem: AXUIElement?
        while elem == nil && Date() < deadline {
            elem = findElement(ax: ax, id: id)
            if elem == nil {
                // Scroll down in settings if open
                if let settings = try? selectAXWindow(ax, kind: "settings"), let box = axFrame(settings) {
                    let pt = CGPoint(x: box.maxX - 40, y: box.midY)
                    if let wheel = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -180, wheel2: 0, wheel3: 0) {
                        wheel.location = pt
                        wheel.post(tap: .cgSessionEventTap)
                    }
                }
                RunLoop.current.run(until: Date().addingTimeInterval(0.08))
            }
        }
        guard let elem else { throw HelperError("AX element not found: \(id)") }
        _ = AXUIElementPerformAction(elem, "AXScrollToVisible" as CFString)
        RunLoop.current.run(until: Date().addingTimeInterval(0.08))
        if AXUIElementPerformAction(elem, kAXPressAction as CFString) != .success {
            guard let box = axFrame(elem) else { throw HelperError("Cannot click \(id): no frame") }
            let pt = CGPoint(x: box.midX, y: box.midY)
            for t in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
                let ev = CGEvent(mouseEventSource: nil, mouseType: t, mouseCursorPosition: pt, mouseButton: .left)!
                ev.setIntegerValueField(.mouseEventClickState, value: 1)
                ev.post(tap: .cgSessionEventTap)
            }
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        print(JSONString(["ok": true, "clicked": id, "value": axStr(elem, kAXValueAttribute), "bool": axBool(elem, kAXValueAttribute) as Any]))

    case "ax-info":
        guard args.count >= 3 else { throw HelperError("ax-info requires <identifier>") }
        let id = args[2]
        if let elem = findElement(ax: ax, id: id) {
            print(JSONString([
                "ok": true,
                "found": true,
                "role": axStr(elem, kAXRoleAttribute),
                "title": axStr(elem, kAXTitleAttribute),
                "value": axStr(elem, kAXValueAttribute),
                "bool": axBool(elem, kAXValueAttribute) as Any,
                "enabled": axBool(elem, kAXEnabledAttribute) as Any
            ]))
        } else {
            print(JSONString(["ok": true, "found": false]))
        }

    case "ax-scroll":
        guard args.count >= 4, let dy = Int32(args[3]) else { throw HelperError("ax-scroll requires <kind> <dy>") }
        try ensureForeground(app, pid: pid)
        let win = try selectAXWindow(ax, kind: args[2])
        guard let box = axFrame(win) else { throw HelperError("Window has no frame") }
        let pt = CGPoint(x: box.maxX - 50, y: box.midY)
        for _ in 0..<5 {
            let wheel = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: dy, wheel2: 0, wheel3: 0)!
            wheel.location = pt
            wheel.post(tap: .cgSessionEventTap)
            RunLoop.current.run(until: Date().addingTimeInterval(0.04))
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.12))
        print(JSONString(["ok": true, "scrolled": dy]))

    case "ax-close":
        guard args.count >= 3 else { throw HelperError("ax-close requires <kind>") }
        let win = try selectAXWindow(ax, kind: args[2])
        if let closeRef = axVal(win, kAXCloseButtonAttribute) {
            let btn = unsafeBitCast(closeRef, to: AXUIElement.self)
            _ = AXUIElementPerformAction(btn, kAXPressAction as CFString)
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        print(JSONString(["ok": true, "closed": args[2]]))

    case "type":
        guard args.count >= 3 else { throw HelperError("type requires <text>") }
        try ensureForeground(app, pid: pid)
        let text = args[2]
        for u16 in text.utf16 {
            for down in [true, false] {
                let ev = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down)!
                ev.flags = []
                ev.keyboardSetUnicodeString(stringLength: 1, unicodeString: [u16])
                ev.post(tap: .cgSessionEventTap)
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.015))
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.10))
        print(JSONString(["ok": true, "typed": text.count]))

    case "key":
        guard args.count >= 3, let code = UInt16(args[2]) else { throw HelperError("key requires <keyCode> [mods...]") }
        try ensureForeground(app, pid: pid)
        var flags: CGEventFlags = []
        for m in args.dropFirst(3) {
            switch m {
            case "cmd", "command": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            case "alt", "option": flags.insert(.maskAlternate)
            case "ctrl", "control": flags.insert(.maskControl)
            default: break
            }
        }
        for down in [true, false] {
            let ev = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: down)!
            ev.flags = flags
            ev.post(tap: .cgSessionEventTap)
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.12))
        print(JSONString(["ok": true, "key": code]))

    case "windows":
        let wins = (axVal(ax, kAXWindowsAttribute) as? [AXUIElement]) ?? []
        let list: [[String: Any]] = wins.map { w in
            let f = axFrame(w) ?? .zero
            return [
                "id": axStr(w, kAXIdentifierAttribute),
                "title": axStr(w, kAXTitleAttribute),
                "role": axStr(w, kAXRoleAttribute),
                "x": f.origin.x, "y": f.origin.y, "w": f.size.width, "h": f.size.height
            ]
        }
        print(JSONString(["ok": true, "count": list.count, "windows": list]))

    default:
        throw HelperError("Unknown command: \(cmd)")
    }
}

do {
    try run()
} catch {
    fputs("shipping-gui-helper: \(error)\n", stderr)
    exit(1)
}
