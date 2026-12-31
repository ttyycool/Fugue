import AppKit
import ApplicationServices
_ = NSApplication.shared; NSApp.setActivationPolicy(.prohibited)
struct Failure: Error { let reason: String }
func value(_ e: AXUIElement, _ key: String) -> CFTypeRef? { var v: CFTypeRef?; return AXUIElementCopyAttributeValue(e, key as CFString, &v) == .success ? v : nil }
func run() throws {
    guard CommandLine.arguments.count == 4, let pid = Int32(CommandLine.arguments[1]), let app = NSRunningApplication(processIdentifier: pid),
          app.bundleIdentifier == "local.fugue.debug", app.bundleURL?.resolvingSymlinksInPath().path == FileManager.default.currentDirectoryPath + "/.cache/debug/FugueDebug.app", AXIsProcessTrusted() else { throw Failure(reason: "Explicit owned debug app required") }
    func admitted() throws {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        guard session != nil, session?["CGSSessionScreenIsLocked"] as? Bool != true, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { throw Failure(reason: "Owned foreground lost") }
    }
    try admitted()
    let ax = AXUIElementCreateApplication(pid)
    guard let window = (value(ax, kAXWindowsAttribute) as? [AXUIElement])?.first(where: { (value($0, kAXMainAttribute) as? NSNumber)?.boolValue == true }),
          let position = value(window, kAXPositionAttribute), let size = value(window, kAXSizeAttribute) else { throw Failure(reason: "Owned main window not found") }
    var origin = CGPoint.zero, dimensions = CGSize.zero
    guard AXValueGetValue(unsafeBitCast(position, to: AXValue.self), .cgPoint, &origin), AXValueGetValue(unsafeBitCast(size, to: AXValue.self), .cgSize, &dimensions) else { throw Failure(reason: "Window geometry unavailable") }
    let point = CGPoint(x: origin.x + dimensions.width * 0.6, y: origin.y + dimensions.height * 0.6)
    var hit: AXUIElement?, owner: Int32 = 0
    guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &hit) == .success, let hit else { throw Failure(reason: "Scroll hit missing") }
    AXUIElementGetPid(hit, &owner)
    guard owner == pid, ![CGMouseButton.left, .right, .center].contains(where: { CGEventSource.buttonState(.combinedSessionState, button: $0) }) else { throw Failure(reason: "Scroll target or pointer gesture is not owned") }
    let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 3, wheel2: 0, wheel3: 0)!
    event.location = point; event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
    try admitted(); event.post(tap: .cgSessionEventTap)
    RunLoop.current.run(until: Date().addingTimeInterval(0.15)); try admitted()
    let result: [String: Any] = ["pid": pid, "window": CommandLine.arguments[2], "preciseDeltaPixels": 3, "passed": true]
    try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]).write(to: URL(fileURLWithPath: CommandLine.arguments[3]))
}
do { try run() } catch { print(error); exit(1) }
