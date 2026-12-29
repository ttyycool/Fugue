import AVFoundation
import AppKit
import ApplicationServices
import ScreenCaptureKit

struct Failure: Error { let message: String }
func wait(_ condition: () -> Bool) throws {
    let deadline = Date().addingTimeInterval(8)
    while !condition() {
        if Date() > deadline { throw Failure(message: "Timeout") }
        RunLoop.current.run(until: Date().addingTimeInterval(0.01))
    }
}
@available(macOS 15.0, *)
final class Delegate: NSObject, SCRecordingOutputDelegate, SCStreamDelegate, SCStreamOutput {
    var started = false, finished = false
    var error: Error?
    private let frameLock = NSLock()
    private var frames: [[String: Double]] = []
    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, buffer.isValid else { return }
        let received = ProcessInfo.processInfo.systemUptime
        let hostClock = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        let pts = CMSampleBufferGetPresentationTimeStamp(buffer).seconds
        guard pts.isFinite else { return }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]]
        let status = attachments?.first?[.status] as? Int ?? -1
        let frame = ["receivedAt": received, "presentationTime": pts,
                     "presentationUptime": pts + received - hostClock, "status": Double(status)]
        frameLock.lock(); defer { frameLock.unlock() }
        if frames.count < 5_000 { frames.append(frame) }
    }
    func frameTimes() -> [[String: Double]] {
        frameLock.lock(); defer { frameLock.unlock() }
        return frames
    }
    func recordingOutputDidStartRecording(_ output: SCRecordingOutput) { started = true }
    func recordingOutputDidFinishRecording(_ output: SCRecordingOutput) { finished = true }
    func recordingOutput(_ output: SCRecordingOutput, didFailWithError error: Error) {
        self.error = error
        finished = true
    }
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        self.error = error
        finished = true
    }
}
let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
guard CommandLine.arguments.count == 2 else {
    fputs("Usage: record-fugue-window <private-debug-session>\n", stderr)
    exit(64)
}
let session = CommandLine.arguments[1]
func call(_ command: [String: Any]) throws -> [String: Any] {
    let process = Process()
    let pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    let json = String(decoding: try JSONSerialization.data(withJSONObject: command), as: UTF8.self)
    process.arguments = [
        "python3", repo.appendingPathComponent("scripts/fugue-debug.py").path, "call", session, json,
    ]
    process.currentDirectoryURL = repo
    process.standardOutput = pipe
    try process.run()
    let result = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0,
        let object = try JSONSerialization.jsonObject(with: result) as? [String: Any],
        object["ok"] as? Bool == true
    else { throw Failure(message: "Debug request failed") }
    return object
}
@available(macOS 15.0, *)
func run() throws {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    let hello = try call(["op": "hello"])
    guard CGPreflightScreenCaptureAccess(), let desktop = hello["desktop"] as? [String: Bool], desktop["available"] == true,
        desktop["locked"] == false,
        let pid = hello["pid"] as? Int32, let app = NSRunningApplication(processIdentifier: pid),
        app.bundleIdentifier == "local.fugue.debug",
        app.bundleURL?.resolvingSymlinksInPath().path
            == repo.appendingPathComponent(".cache/debug/FugueDebug.app").resolvingSymlinksInPath().path
    else { throw Failure(message: "Scoped unlocked debug app required") }
    let passive = hello["executionMode"] as? String == "passive"
    func eligibility() -> [String: Any] {
        let desktop = CGSessionCopyCurrentDictionary() as? [String: Any]
        return ["desktopAvailable": desktop != nil,
                "desktopLocked": (desktop?["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue ?? false,
                "appActive": app.isActive,
                "frontmostPID": NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1]
    }
    func admitted(_ observation: [String: Any]) -> Bool {
        guard observation["desktopAvailable"] as? Bool == true,
              observation["desktopLocked"] as? Bool == false else { return false }
        let front = observation["frontmostPID"] as? Int32 == pid
        let active = observation["appActive"] as? Bool == true
        return passive ? !active && !front : active && front
    }
    let initialEligibility = eligibility()
    guard admitted(initialEligibility) else {
        throw Failure(message: "Owned capture mode is not currently eligible; capture never activates it")
    }
    let state = try call(["op": "state"])
    let windows = state["windows"] as! [[String: Any]]
    guard windows.count == 1, let id = windows[0]["id"] as? UInt32, windows[0]["visible"] as? Bool == true,
        (windows[0]["windowActive"] as? Bool == true) == !passive
    else { throw Failure(message: "Active single owned window required") }
    var shareable: SCShareableContent?
    var fetchError: Error?
    var fetched = false
    SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { result, error in
        shareable = result
        fetchError = error
        fetched = true
    }
    try wait { fetched }
    if let fetchError { throw fetchError }
    guard
        let window = shareable?.windows.first(where: {
            $0.windowID == id && $0.owningApplication?.processID == pid
        })
    else { throw Failure(message: "Window not found") }
    let folder = URL(fileURLWithPath: session).appendingPathComponent("window-motion-" + UUID().uuidString)
    try FileManager.default.createDirectory(
        at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    func config(_ scale: Int) -> SCStreamConfiguration {
        let result = SCStreamConfiguration()
        result.width = Int(window.frame.width) * scale
        result.height = Int(window.frame.height) * scale
        result.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        result.showsCursor = false
        result.ignoreShadowsSingleWindow = true
        result.colorSpaceName = CGColorSpace.sRGB
        return result
    }

    let delegate = Delegate()
    let stream = SCStream(
        filter: SCContentFilter(desktopIndependentWindow: window), configuration: config(1),
        delegate: delegate)
    try stream.addStreamOutput(delegate, type: .screen, sampleHandlerQueue: DispatchQueue(label: "fugue.debug.screen-times"))
    let outputConfig = SCRecordingOutputConfiguration()
    outputConfig.outputURL = folder.appendingPathComponent("motion.mp4")
    outputConfig.videoCodecType = .h264
    outputConfig.outputFileType = .mp4
    let output = SCRecordingOutput(configuration: outputConfig, delegate: delegate)
    try stream.addRecordingOutput(output)
    var started = false
    stream.startCapture { error in
        delegate.error = error
        started = true
    }
    try wait { started && delegate.started || delegate.error != nil }
    if let error = delegate.error { throw error }
    let ready = URL(fileURLWithPath: session).appendingPathComponent("motion-ready.json")
    let stop = URL(fileURLWithPath: session).appendingPathComponent("motion-stop")
    try JSONSerialization.data(withJSONObject: ["directory": folder.path, "pid": pid, "window": id]).write(
        to: ready, options: .withoutOverwriting)
    let deadline = Date().addingTimeInterval(40)
    let begin = ProcessInfo.processInfo.systemUptime
    var observations = 0
    var lost = false
    var eligibilityLoss: [String: Any] = [:]
    let initialPointer = CGEvent(source: nil)?.location
    var pointerAvailable = initialPointer != nil
    var maxPointerDisplacement = 0.0
    var pointerButtonObserved = false
    while !FileManager.default.fileExists(atPath: stop.path), Date() < deadline {
        let observation = eligibility()
        if let initialPointer, let point = CGEvent(source: nil)?.location {
            maxPointerDisplacement = max(maxPointerDisplacement,
                hypot(point.x - initialPointer.x, point.y - initialPointer.y))
        } else { pointerAvailable = false }
        pointerButtonObserved = pointerButtonObserved || [.left, .right, .center].contains {
            CGEventSource.buttonState(.combinedSessionState, button: $0)
        }
        if !admitted(observation) || delegate.error != nil {
            lost = true
            eligibilityLoss = observation
            eligibilityLoss["elapsed"] = ProcessInfo.processInfo.systemUptime - begin
            break
        }
        observations += 1
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
    }
    var stopped = false
    stream.stopCapture { error in
        if let error { delegate.error = error }
        stopped = true
    }
    try wait { stopped && delegate.finished }
    let report: [String: Any] = [
        "pid": pid, "window": id, "video": outputConfig.outputURL.path,
        "executionMode": passive ? "passive" : "interactive", "foregroundQualified": !passive && !lost,
        "passiveQualified": passive && !lost, "observations": observations,
        "durationSeconds": ProcessInfo.processInfo.systemUptime - begin,
        "captureError": delegate.error.map { String(describing: $0) } ?? "",
        "sourceFrames": delegate.frameTimes(),
        "initialEligibility": initialEligibility, "eligibilityLoss": eligibilityLoss,
        "pointerObservation": [
            "available": pointerAvailable,
            "initialX": Double(initialPointer?.x ?? 0), "initialY": Double(initialPointer?.y ?? 0),
            "maxDisplacement": maxPointerDisplacement, "buttonObserved": pointerButtonObserved,
            "scope": "Approximately 20 ms polling during recording; motion between observations is not captured",
        ],
    ]
    try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(
        to: folder.appendingPathComponent("report.json"))
    print(folder.path)
    guard !lost, delegate.error == nil else { throw Failure(message: "Foreground/capture lost") }

}
if #available(macOS 15.0, *) {
    do { try run() } catch {
        print(error)
        exit(1)
    }
} else {
    fputs("Native window recording requires macOS 15 or later\n", stderr)
    exit(69)
}
