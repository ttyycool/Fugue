import AppKit
import ApplicationServices
import CoreGraphics
import Darwin

struct ProbeError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}
// Optional diagnostic helper, never bundled in Fugue. OS events remain inside
// one foreground checkout-owned debug window, with an unconditional release.
_ = NSApplication.shared
NSApp.setActivationPolicy(.prohibited)
func unlocked() -> Bool {
    let status = CGSessionCopyCurrentDictionary() as? [String: Any]
    return status != nil && (status?["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue != true
}
func run() throws {
    let args = CommandLine.arguments
    if args.count == 2, args[1] == "--status" {
        let status = ["unlocked": unlocked(), "accessibility": AXIsProcessTrusted(),
                      "eventPosting": CGPreflightPostEventAccess(),
                      "leftButtonHeld": CGEventSource.buttonState(.combinedSessionState, button:.left)]
        print(String(decoding: try JSONSerialization.data(withJSONObject: status, options: [.sortedKeys]), as: UTF8.self))
        return
    }
    let expected = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent(".cache/debug/FugueDebug.app").resolvingSymlinksInPath()
    guard args.count == 8, let pid = Int32(args[1]), let windowID = UInt32(args[2]),
          let x0 = Double(args[3]), let y0 = Double(args[4]), let x1 = Double(args[5]), let y1 = Double(args[6]),
          ["drop", "cancel"].contains(args[7]), [x0,y0,x1,y1].allSatisfy(\.isFinite),
          let app = NSRunningApplication(processIdentifier: pid), app.bundleIdentifier == "local.fugue.debug",
          app.bundleURL?.resolvingSymlinksInPath() == expected,
          unlocked(), AXIsProcessTrusted(), CGPreflightPostEventAccess() else {
        throw ProbeError("A live checkout-owned debug window and existing unlocked event access are required")
    }
    func frame() throws -> CGRect {
        guard unlocked(), !app.isTerminated, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              let rows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String:Any]],
              let row = rows.first(where: { ($0[kCGWindowNumber as String] as? UInt32) == windowID && ($0[kCGWindowOwnerPID as String] as? Int32) == pid }),
              let dictionary = row[kCGWindowBounds as String] as? [String:Any],
              let rect = CGRect(dictionaryRepresentation: dictionary as CFDictionary) else {
            throw ProbeError("Owned window lost foreground/visibility or desktop locked; input stopped")
        }
        return rect
    }
    let bounds = try frame(), localStart = CGPoint(x:x0,y:y0), localEnd = CGPoint(x:x1,y:y1)
    guard CGRect(origin:.zero,size:bounds.size).insetBy(dx:8,dy:8).contains(localStart),
          CGRect(origin:.zero,size:bounds.size).insetBy(dx:8,dy:8).contains(localEnd) else {
        throw ProbeError("Points must stay within the owned window; no drag events were posted")
    }
    guard !CGEventSource.buttonState(.combinedSessionState, button:.left) else {
        throw ProbeError("A left mouse button is already held; no drag events were posted")
    }
    let start = CGPoint(x:bounds.minX+x0,y:bounds.minY+y0), end = CGPoint(x:bounds.minX+x1,y:bounds.minY+y1)
    let source = CGEventSource(stateID:.hidSystemState)
    var held = false, posted = 0, last = start
    var interrupted = false
    var signals: [DispatchSourceSignal] = []
    for number in [SIGTERM, SIGINT] {
        signal(number, SIG_IGN)
        let handler = DispatchSource.makeSignalSource(signal: number, queue: .main)
        handler.setEventHandler { interrupted = true }
        handler.resume(); signals.append(handler)
    }
    defer { signals.forEach { $0.cancel() } }
    func post(_ type: CGEventType, at point: CGPoint, validate: Bool = true) throws {
        if validate {
            guard !interrupted else { throw ProbeError("Native drag helper interrupted") }
            let current = try frame()
            guard abs(current.minX-bounds.minX)<1,abs(current.minY-bounds.minY)<1 else { throw ProbeError("Owned window moved during drag: initial=\(bounds), current=\(current)") }
        }
        guard let event = CGEvent(mouseEventSource:source,mouseType:type,mouseCursorPosition:point,mouseButton:.left) else { throw ProbeError("Cannot create native pointer event") }
        if type == .mouseMoved || type == .leftMouseDragged {
            guard CGWarpMouseCursorPosition(point) == .success else {
                throw ProbeError("Cannot position the pointer inside the owned window")
            }
        }
        event.flags=[];event.setIntegerValueField(.mouseEventClickState,value:1)
        event.post(tap:.cgSessionEventTap);posted += 1;last=point
    }
    func escape() throws {
        for down in [true,false] {
            guard let key = CGEvent(keyboardEventSource:source,virtualKey:53,keyDown:down) else { throw ProbeError("Cannot construct Escape") }
            key.flags=[];key.post(tap:.cgSessionEventTap)
        }
        RunLoop.current.run(until:Date().addingTimeInterval(0.15))
    }
    defer {
        if held {
            if unlocked(), NSWorkspace.shared.frontmostApplication?.processIdentifier == pid { try? escape() }
            try? post(.leftMouseUp,at:last,validate:false)
        }
    }
    var initialHit: AXUIElement?
    let initialStatus = AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(start.x), Float(start.y), &initialHit)
    var initialPID: pid_t = 0
    if let initialHit { AXUIElementGetPid(initialHit, &initialPID) }
    guard initialStatus == .success, initialPID == pid else {
        throw ProbeError("Initial pointer target is not the owned debug app; no events were posted")
    }
    try post(.mouseMoved,at:start)
    RunLoop.current.run(until:Date().addingTimeInterval(0.1))
    // Window metadata alone does not prove where WindowServer routes a point
    // across displays/overlapping windows. Check the actual hit before pressing.
    var hit: AXUIElement?
    let hitStatus = AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(start.x), Float(start.y), &hit)
    var hitPID: pid_t = 0
    if let hit { AXUIElementGetPid(hit, &hitPID) }
    let pointer = CGEvent(source:nil)?.location
    guard hitStatus == .success, hitPID == pid,
          let pointer, hypot(pointer.x-start.x,pointer.y-start.y) < 4 else {
        let delta = pointer.map { hypot($0.x-start.x,$0.y-start.y) } ?? -1
        throw ProbeError("Pointer hit refused: AX status \(hitStatus.rawValue), hit PID \(hitPID), expected PID \(pid), cursor delta \(delta); no button press was posted")
    }
    try post(.leftMouseDown,at:start);held=true
    RunLoop.current.run(until:Date().addingTimeInterval(0.12))
    for step in 1...30 {
        let t = Double(step)/30
        try post(.leftMouseDragged,at:CGPoint(x:start.x+(end.x-start.x)*t,y:start.y+(end.y-start.y)*t))
        RunLoop.current.run(until:Date().addingTimeInterval(0.025))
    }
    RunLoop.current.run(until:Date().addingTimeInterval(0.15))
    if args[7] == "cancel" {
        _ = try frame()
        try escape()
    }
    try post(.leftMouseUp,at:end);held=false
    print("{\"ok\":true,\"pid\":\(pid),\"window\":\(windowID),\"pointerEventsPosted\":\(posted),\"cancel\":\(args[7] == "cancel")}")
}
do { try run() } catch { fputs("\(error)\n",stderr);exit(1) }
