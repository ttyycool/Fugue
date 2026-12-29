import AppKit
import ApplicationServices
import CoreGraphics

_ = NSApplication.shared
NSApp.setActivationPolicy(.prohibited)

// A UI-test helper, never bundled in Fugue or used to target another app.
if CommandLine.arguments.count == 2, CommandLine.arguments[1] == "--desktop-status" {
    let session = CGSessionCopyCurrentDictionary() as? [String: Any]
    let status = ["available": session != nil,
                  "locked": (session?["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue ?? false]
    let data = try JSONSerialization.data(withJSONObject: status, options: [.sortedKeys])
    print(String(decoding: data, as: UTF8.self)); exit(0)
}
guard CommandLine.arguments.count == 2,
      let pid = Int32(CommandLine.arguments[1]),
      let app = NSRunningApplication(processIdentifier: pid),
      app.bundleIdentifier == "local.fugue.debug" else {
    fputs("A live FugueDebug PID is required\n", stderr); exit(2)
}
let expected = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .deletingLastPathComponent().appendingPathComponent(".cache/debug/FugueDebug.app").resolvingSymlinksInPath()
guard app.bundleURL?.resolvingSymlinksInPath() == expected else {
    fputs("Refusing an app outside this checkout's debug bundle\n", stderr); exit(2)
}
guard AXIsProcessTrusted() else {
    fputs("Existing accessibility access is unavailable; no permission was requested\n", stderr); exit(3)
}
let desktop = CGSessionCopyCurrentDictionary() as? [String: Any]
guard desktop != nil, (desktop?["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue != true else {
    fputs("Desktop is locked or unavailable; no activation requested\n", stderr); exit(5)
}
// AX may acknowledge frontmost before a directly launched app is activated.
// Request Cocoa activation too; callers still observe actual app/key state.
_ = app.activate(options: [.activateAllWindows])
let element = AXUIElementCreateApplication(pid)
AXUIElementSetMessagingTimeout(element, 1)
let result = AXUIElementSetAttributeValue(element, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
let deadline = Date().addingTimeInterval(2)
while NSWorkspace.shared.frontmostApplication?.processIdentifier != pid, Date() < deadline {
    RunLoop.current.run(until: Date().addingTimeInterval(0.02))
}
guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
    fputs("Owned debug app did not become foreground (AX status \(result.rawValue))\n", stderr); exit(4)
}
print("{\"ok\":true,\"pid\":\(pid),\"axStatus\":\(result.rawValue)}")
