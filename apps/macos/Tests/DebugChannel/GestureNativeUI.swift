import AppKit
import ApplicationServices

_ = NSApplication.shared; NSApp.setActivationPolicy(.prohibited)
struct Failure: Error { let reason: String }
func attribute(_ e: AXUIElement, _ name: String) -> CFTypeRef? {
    var result: CFTypeRef?
    return AXUIElementCopyAttributeValue(e, name as CFString, &result) == .success ? result : nil
}
func pinchPacket(window: UInt32, point: CGPoint, subtype: Int64, phase: CGGesturePhase, amount: Double) -> CGEvent {
    let event = CGEvent(source: nil)!; event.type = CGEventType(rawValue: 29)!
    event.location = point; event.flags = []
    event.setIntegerValueField(CGEventField(rawValue: 51)!, value: Int64(window))
    event.setIntegerValueField(CGEventField(rawValue: 110)!, value: subtype)
    event.setDoubleValueField(CGEventField(rawValue: 113)!, value: amount)
    event.setIntegerValueField(CGEventField(rawValue: 132)!, value: Int64(phase.rawValue))
    return event
}
func checkCodec() throws {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: .titled, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    for (subtype,phase,type,nativePhase) in [(Int64(61),CGGesturePhase.began,NSEvent.EventType.beginGesture,NSEvent.Phase.began),
        (8,.began,.magnify,.began),(8,.changed,.magnify,.changed),(8,.ended,.magnify,.ended),(8,.cancelled,.magnify,.cancelled),(62,.ended,.endGesture,.ended)] {
        let event = pinchPacket(window: UInt32(window.windowNumber), point: CGPoint(x: 20, y: 20), subtype: subtype, phase: phase, amount: 0.125)
        guard let native = NSEvent(cgEvent: event), native.type == type, native.windowNumber == window.windowNumber, native.phase == nativePhase else { throw Failure(reason: "Native packet type/window/phase did not decode") }
        if type == .magnify, abs(native.magnification - 0.125) > 0.00001 { throw Failure(reason: "Native magnitude did not decode") }
    }
    print("Native gesture codec validated against AppKit; no input posted")
}
func geometry() throws {
    guard CommandLine.arguments.count == 4, let pid = Int32(CommandLine.arguments[2]), let id = UInt32(CommandLine.arguments[3]),
          let app = NSRunningApplication(processIdentifier: pid) else { throw Failure(reason: "Owned geometry arguments missing") }
    let root = FileManager.default.currentDirectoryPath, path = app.bundleURL?.resolvingSymlinksInPath().path ?? ""
    let owned = app.bundleIdentifier == "local.fugue.debug" && path == root + "/.cache/debug/FugueDebug.app" ||
        app.bundleIdentifier?.hasPrefix("local.fugue.reference-theme-reference.") == true && path.hasPrefix(root + "/.cache/reference-theme-ref-")
    let all = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
    guard owned, let row = all.first(where: { ($0[kCGWindowNumber as String] as? UInt32) == id && ($0[kCGWindowOwnerPID as String] as? Int32) == pid }),
          let bounds = row[kCGWindowBounds as String] as? [String: Any] else { throw Failure(reason: "Owned visible window missing") }
    FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: bounds, options: [.sortedKeys]))
}
func run() throws {
    guard CommandLine.arguments.count == 8, let pid = Int32(CommandLine.arguments[1]),
          let windowID = UInt32(CommandLine.arguments[2]), let x = Double(CommandLine.arguments[3]),
          let y = Double(CommandLine.arguments[4]), let delta = Double(CommandLine.arguments[6]),
          x.isFinite, y.isFinite, delta.isFinite, abs(delta) <= 100,
          ["pinch", "sidebar"].contains(CommandLine.arguments[5]),
          let app = NSRunningApplication(processIdentifier: pid), AXIsProcessTrusted()
    else { throw Failure(reason: "Explicit owned gesture arguments and permissions required") }
    let root = FileManager.default.currentDirectoryPath, mode = CommandLine.arguments[5]
    guard mode == "sidebar" else { throw Failure(reason: "OS pinch posting is unqualified; use the explicit Fugue responder replay operation") }
    let path = app.bundleURL?.resolvingSymlinksInPath().path ?? ""
    let debug = app.bundleIdentifier == "local.fugue.debug" && path == root + "/.cache/debug/FugueDebug.app"
    let reference = app.bundleIdentifier?.hasPrefix("local.fugue.reference-theme-reference.") == true && path.hasPrefix(root + "/.cache/reference-theme-ref-")
    guard debug || reference else { throw Failure(reason: "Target must be an owned Debug or isolated reference bundle") }
    let point = CGPoint(x: x, y: y)
    var postedCount = 0
    func admitted() throws {
        let desktop = CGSessionCopyCurrentDictionary() as? [String: Any]
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1
        let buttons = [CGMouseButton.left, .right, .center].map { CGEventSource.buttonState(.combinedSessionState, button: $0) }
        guard desktop != nil, desktop?["CGSSessionScreenIsLocked"] as? Bool != true, front == pid, !buttons.contains(true)
        else { throw Failure(reason: "Gesture admission stopped after \(postedCount) packets: desktop=\(desktop != nil), locked=\((desktop?["CGSSessionScreenIsLocked"] as? Bool) ?? false), frontPID=\(front), expectedPID=\(pid), heldButtons=\(buttons)") }
        let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
        guard let row = windows.first(where: { ($0[kCGWindowNumber as String] as? UInt32) == windowID && ($0[kCGWindowOwnerPID as String] as? Int32) == pid }),
              let data = row[kCGWindowBounds as String] as? [String: Any],
              let bounds = CGRect(dictionaryRepresentation: data as CFDictionary), bounds.insetBy(dx: 2, dy: 2).contains(point)
        else { throw Failure(reason: "Gesture window/point no longer owned") }
        var hit: AXUIElement?, owner: Int32 = 0
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(x), Float(y), &hit) == .success, let hit else { throw Failure(reason: "Gesture hit missing") }
        AXUIElementGetPid(hit, &owner)
        guard owner == pid else { throw Failure(reason: "Gesture hit is not owned") }
    }
    var events: [[String: Any]] = []
    var packets: [CGEvent] = []
    func post(_ event: CGEvent, expected: NSEvent.EventType, phase: NSEvent.Phase, magnitude: Double) throws {
        try admitted()
        event.location = point; event.flags = []
        // These transport fields are validated through AppKit before posting.
        // They are not a product/runtime dependency and fail closed on a new OS.
        if expected != .scrollWheel { event.setIntegerValueField(CGEventField(rawValue: 51)!, value: Int64(windowID)) }
        guard let native = NSEvent(cgEvent: event), native.type == expected, (expected == .scrollWheel || native.windowNumber == Int(windowID)), native.phase == phase else {
            throw Failure(reason: "OS native gesture encoding is unsupported")
        }
        if expected == .magnify {
            guard abs(native.magnification - magnitude) < 0.00001 else { throw Failure(reason: "Pinch magnitude did not decode") }
        } else if expected == .scrollWheel {
            guard native.hasPreciseScrollingDeltas, abs(native.scrollingDeltaX - magnitude) < 0.00001 else { throw Failure(reason: "Precise horizontal delta did not decode") }
        }
        events.append(["type": native.type.rawValue, "phase": native.phase.rawValue, "magnitude": magnitude, "window": native.windowNumber])
        packets.append(event)
    }
    func gesture(subtype: Int64, phase: CGGesturePhase, amount: Double = 0, expected: NSEvent.EventType, nativePhase: NSEvent.Phase) throws {
        let event = pinchPacket(window: windowID, point: point, subtype: subtype, phase: phase, amount: amount)
        try post(event, expected: expected, phase: nativePhase, magnitude: amount)
    }
    try admitted()
    if mode == "pinch" {
        guard abs(delta) <= 0.25 else { throw Failure(reason: "Pinch delta must be at most 0.25 per step") }
        try gesture(subtype: 61, phase: .began, expected: .beginGesture, nativePhase: .began)
        try gesture(subtype: 8, phase: .began, expected: .magnify, nativePhase: .began)
        for _ in 0..<12 { try gesture(subtype: 8, phase: .changed, amount: delta, expected: .magnify, nativePhase: .changed) }
        try gesture(subtype: 8, phase: .ended, expected: .magnify, nativePhase: .ended)
        try gesture(subtype: 62, phase: .ended, expected: .endGesture, nativePhase: .ended)
    } else {
        guard delta.rounded() == delta else { throw Failure(reason: "Sidebar delta must be an integer pixel step") }
        for i in 0...11 {
            let scrollPhase: CGScrollPhase = i == 0 ? .began : i == 11 ? .ended : .changed
            let nativePhase: NSEvent.Phase = i == 0 ? .began : i == 11 ? .ended : .changed
            let amount = i == 0 || i == 11 ? 0 : delta
            let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: 0, wheel2: Int32(amount), wheel3: 0)!
            event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            event.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(scrollPhase.rawValue))
            try post(event, expected: .scrollWheel, phase: nativePhase, magnitude: amount)
        }
    }
    let originalPointer = CGEvent(source: nil)?.location
    var pointerMoved = false
    defer {
        if pointerMoved, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
           let originalPointer, let current = CGEvent(source: nil)?.location,
           hypot(current.x-point.x,current.y-point.y) < 4,
           ![CGMouseButton.left,.right,.center].contains(where: {CGEventSource.buttonState(.combinedSessionState,button:$0)}) {
            CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: originalPointer, mouseButton: .left)?.post(tap: .cgSessionEventTap)
        }
    }
    try admitted()
    CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cgSessionEventTap)
    pointerMoved = true
    RunLoop.current.run(until: Date().addingTimeInterval(0.08))
    var started = false, finished = false
    defer {
        if started && !finished && !app.isTerminated {
            if mode == "pinch" {
                pinchPacket(window: windowID, point: point, subtype: 8, phase: .cancelled, amount: 0).postToPid(pid)
                pinchPacket(window: windowID, point: point, subtype: 62, phase: .ended, amount: 0).postToPid(pid)
            } else {
                let cancel = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: 0, wheel2: 0, wheel3: 0)!
                cancel.location = point; cancel.flags = []
                cancel.setIntegerValueField(CGEventField(rawValue: 51)!, value: Int64(windowID))
                cancel.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                cancel.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(CGScrollPhase.cancelled.rawValue))
                cancel.postToPid(pid)
            }
        }
    }
    // Validate the complete sequence before delivering its first event.
    for packet in packets {
        try admitted()
        guard let cursor = CGEvent(source:nil)?.location, hypot(cursor.x-point.x,cursor.y-point.y)<4 else {throw Failure(reason:"Pointer moved during the owned scroll gesture")}
        started = true
        if mode == "pinch" { packet.postToPid(pid) } else { packet.post(tap: .cgSessionEventTap) }
        postedCount += 1
        RunLoop.current.run(until: Date().addingTimeInterval(0.025))
    }
    finished = true
    let result: [String: Any] = ["packetValidated": true, "postedEvents": events, "pid": pid, "window": windowID, "kind": mode, "transport": mode == "pinch" ? "process-targeted AppKit gesture packets" : "public WindowServer precise scroll packets",
                                "scope": "Native packet validation and targeted posting; app receipt and behavior must be checked by the driver"]
    try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]).write(to: URL(fileURLWithPath: CommandLine.arguments[7]))
}
do { if CommandLine.arguments.count == 2 && CommandLine.arguments[1] == "--check-codec" { try checkCodec() } else if CommandLine.arguments.count == 4 && CommandLine.arguments[1] == "--geometry" { try geometry() } else { try run() } } catch { print(error); exit(1) }
