import Combine
import AppKit
import CTerminal
import XCTest
@testable import Fugue

final class PTYLifecycleTests: XCTestCase {
    private var fixtureDirectory: URL?
    private var fixtureShell: String!
    override func setUpWithError() throws {
        try super.setUpWithError()
        _ = NSApplication.shared
        if ProcessInfo.processInfo.environment["FUGUE_BACKGROUND_FIXTURE"] == "1" {
            _ = NSApp.setActivationPolicy(.prohibited)
            guard NSApp.activationPolicy() == .prohibited else { throw NSError(domain: "PTYLifecycleFixture", code: 1) }
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("FuguePTYLifecycle-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        fixtureDirectory = directory
        let shell = directory.appendingPathComponent("clean-shell")
        try "#!/bin/sh\nHISTFILE=/dev/null; export HISTFILE\nexec /bin/bash --noprofile --norc -i\n".write(to: shell, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: shell.path)
        fixtureShell = shell.path
    }
    override func tearDown() {
        let drained = expectation(description: "All fixture PTYs are shut down and reaped")
        PTYShutdown.shared.whenFinished { drained.fulfill() }
        wait(for: [drained], timeout: 5)
        if let fixtureDirectory { try? FileManager.default.removeItem(at: fixtureDirectory) }
        super.tearDown()
    }
    private func waitForRawInput(_ pane: TerminalPane, exitAfterDelay: Bool) {
        let tail = exitAfterDelay ? "sleep 1; exit" : "sleep 10"
        // Synchronize with the executed command, not echoed input or screen wrapping.
        let marker = "RAW_QUEUE_READY_" + UUID().uuidString
        let ready = expectation(description: "The PTY consumer has disabled echo and entered raw mode")
        let observation = pane.$reportedTitle.filter { $0 == marker }.prefix(1).sink { _ in ready.fulfill() }
        defer { observation.cancel() }
        pane.send(Data("stty raw -echo && printf '\\033]2;\(marker)\\007'; \(tail)\n".utf8))
        wait(for: [ready], timeout: 3)
    }

    func testExitedShellDiscardsPendingInput() throws {
        let pane = try TerminalPane(cwd: "/tmp", shell: fixtureShell)
        defer { pane.close() }
        waitForRawInput(pane, exitAfterDelay: true)
        pane.send(Data(repeating: 120, count: 2 * 1024 * 1024))
        XCTAssertGreaterThan(pane.pendingInputBytes, 0)
        let exited = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in pane.exited != nil }, object: pane)
        wait(for: [exited], timeout: 5)
        XCTAssertEqual(pane.exited, 0)
        XCTAssertEqual(pane.pendingInputBytes, 0, "An exited shell cannot consume queued input")
        XCTAssertFalse(pane.isWaitingToWrite, "A dead PTY must not keep a writable dispatch source alive")
    }

    func testClosingPaneDiscardsPendingInput() throws {
        let pane = try TerminalPane(cwd: "/tmp", shell: fixtureShell)
        defer { pane.close() }
        waitForRawInput(pane, exitAfterDelay: false)
        pane.send(Data(repeating: 120, count: 2 * 1024 * 1024))
        XCTAssertGreaterThan(pane.pendingInputBytes, 0)
        pane.close()
        XCTAssertEqual(pane.pendingInputBytes, 0)
        XCTAssertFalse(pane.isWaitingToWrite)
        pane.send(Data("ignored".utf8))
        XCTAssertEqual(pane.pendingInputBytes, 0)
    }

    func testImmediateCloseAndReplacementKeepsPTYReadNotifications() throws {
        // Reuse descriptors before the main queue can finish old dispatch-source cancellation.
        for _ in 0..<24 {
            let old = try TerminalPane(cwd: "/tmp", shell: fixtureShell)
            old.close()
        }
        let pane = try TerminalPane(cwd: "/tmp", shell: fixtureShell)
        defer { pane.close() }
        let marker = "REPLACEMENT_READY_" + UUID().uuidString
        let ready = expectation(description: "Replacement PTY delivers output through its read source")
        let observation = pane.$reportedTitle.sink { if $0 == marker { ready.fulfill() } }
        defer { observation.cancel() }
        pane.send(Data("builtin printf '\\033]2;\(marker)\\007'\n".utf8))
        wait(for: [ready], timeout: 3)
        XCTAssertEqual(pane.reportedTitle, marker, pane.capture())
    }

    func testReadOutputBatchesMultiChunkBurstPerTurnForOutputObservers() throws {
        // Write a 64 KB fixture file and `cat` it through a real PTY so the kernel delivers
        // ~1 KB Darwin.read() chunks back-to-back while our single-turn loop batches them.
        let directory = try XCTUnwrap(fixtureDirectory)
        let token = UUID().uuidString
        let startMarker = "BATCH_BEGIN_" + token
        let endMarker = "BATCH_END_" + token
        let body = (0..<1024).map {
            String(format: "chunk-%04d-0123456789abcdef0123456789abcdef0123456789abcdef\n", $0)
        }.joined()
        let payloadFile = directory.appendingPathComponent("burst.txt")
        try (startMarker + body + endMarker).write(to: payloadFile, atomically: true, encoding: .utf8)

        let burstPane = try TerminalPane(cwd: "/tmp", shell: fixtureShell)
        defer { burstPane.close() }
        var chunks: [Data] = []
        var combined = Data()
        let observerID = burstPane.addOutputObserver { data in
            chunks.append(data)
            combined.append(data)
        }
        defer { burstPane.removeOutputObserver(observerID) }

        let escapedPath = payloadFile.path.replacingOccurrences(of: "'", with: "'\\''")
        let command = "stty raw -echo; cat '\(escapedPath)'\n"
        burstPane.send(Data(command.utf8))

        let endBytes = Data(endMarker.utf8)
        let deadline = Date().addingTimeInterval(5)
        while combined.range(of: endBytes) == nil, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        let startRange = try XCTUnwrap(combined.range(of: Data(startMarker.utf8)), "Missing start marker in observer stream")
        let endRange = try XCTUnwrap(combined.range(of: endBytes), "Missing end marker in observer stream")
        let payload = String(decoding: combined[startRange.upperBound..<endRange.lowerBound], as: UTF8.self)
        XCTAssertEqual(payload, body, "Batched observer stream must preserve exact payload bytes")

        let maxChunk = chunks.map(\.count).max() ?? 0
        XCTAssertGreaterThan(maxChunk, 1024,
                             "Single-turn observerBatch must coalesce multiple ~1 KB PTY reads into larger batches (chunks=\(chunks.map(\.count)))")
    }

    func testOutputActivityObserverFiresWithoutByteObserverAndCleansUp() throws {
        let pane = try TerminalPane(cwd: "/tmp", shell: fixtureShell)
        defer { pane.close() }

        var activitySignals = 0
        let token = pane.addOutputActivityObserver {
            activitySignals += 1
        }
        pane.send(Data("printf 'activity-wakeup-1\\n'\n".utf8))
        let deadline = Date().addingTimeInterval(3)
        while activitySignals == 0, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertGreaterThan(activitySignals, 0, "Activity observer must fire on PTY output even with 0 raw byte observers")

        pane.removeOutputActivityObserver(token)
        let countAfterRemove = activitySignals
        let marker = "POST_REMOVE_" + UUID().uuidString
        let ready = expectation(description: "Post-remove title arrives")
        let sub = pane.$reportedTitle.filter { $0 == marker }.prefix(1).sink { _ in ready.fulfill() }
        defer { sub.cancel() }
        pane.send(Data("builtin printf '\\033]2;\(marker)\\007'\n".utf8))
        wait(for: [ready], timeout: 3)
        XCTAssertEqual(activitySignals, countAfterRemove, "Removed activity observer must not fire again")
    }

    func testTerminalPaneCachesDisplayPathAndDerivedStatusProperties() throws {
        let pane = try TerminalPane(cwd: "/tmp", shell: fixtureShell)
        defer { pane.close() }

        let home = NSHomeDirectory()
        pane.cwd = home
        XCTAssertEqual(pane.displayPath, "~")
        pane.cwd = home + "/Projects/Fugue"
        XCTAssertEqual(pane.displayPath, "~/Projects/Fugue")
        pane.cwd = "/var/tmp/sub"
        XCTAssertEqual(pane.displayPath, "/var/tmp/sub")

        // Cached status properties must stay synchronized with statuses, seen keys, and preferences.
        XCTAssertNil(pane.attention)
        XCTAssertNil(pane.tabAttention)
        XCTAssertFalse(pane.isWorking)
        XCTAssertNil(pane.unseenStatus)

        let working = ProgramStatus(id: "job-1", state: 1, kind: 0, progress: -1, app: "codex", message: "Running", title: "")
        pane.statuses = ["job-1": working]
        XCTAssertTrue(pane.isWorking)
        XCTAssertEqual(pane.attention?.state, 1)
        XCTAssertEqual(pane.tabAttention?.state, 1)
        XCTAssertEqual(pane.attentionSummary, "Running")
        XCTAssertNil(pane.unseenStatus, "Working state (1) does not produce an unseen dot")

        // Done / Blocked / Error states populate unseenStatus until marked seen.
        let done = ProgramStatus(id: "job-2", state: 2, kind: 0, progress: -1, app: "codex", message: "Done", title: "")
        pane.statuses = ["job-1": working, "job-2": done]
        XCTAssertTrue(pane.isWorking)
        XCTAssertEqual(pane.attention?.id, "job-2")
        XCTAssertEqual(pane.attentionSummary, "Done +1")
        XCTAssertEqual(pane.unseenStatus?.id, "job-2")

        pane.markStatusesSeen()
        XCTAssertNil(pane.unseenStatus)

        // Updating tabActivityPreferences to disable tab indicators hides tabAttention while preserving attention.
        var muted = NotificationPreferences.standard
        muted.showActivityInTabs = false
        pane.tabActivityPreferences = muted
        XCTAssertNil(pane.tabAttention)
        XCTAssertEqual(pane.tabAttentionSummary, "")
        XCTAssertEqual(pane.attention?.state, 2)

        // Clearing statuses resets all cached values.
        pane.statuses = [:]
        XCTAssertNil(pane.attention)
        XCTAssertEqual(pane.attentionSummary, "")
        XCTAssertFalse(pane.isWorking)
        XCTAssertNil(pane.unseenStatus)
    }

    func testOffMainPTYFloodKeepsMainThreadResponsiveAndDeliversOrderedVTEvents() throws {
        let directory = try XCTUnwrap(fixtureDirectory)
        let token = UUID().uuidString
        let finalTitle = "FLOOD_TITLE_" + token
        let finalMarker = "FLOOD_DONE_" + token

        // Build ~2.4 MB of colored lines + BSU/ESU synchronized update + OSC title + OSC 7501 status.
        var payload = ""
        payload.reserveCapacity(2_600_000)
        let sampleLine = "\u{1b}[38;2;90;200;140mstream-line-abcdefghijklmnopqrstuvwxyz-0123456789-ABCDEFGHIJKLMNOPQRSTUVWXYZ\u{1b}[0m\r\n"
        for i in 0..<24_000 {
            if i == 12_000 {
                payload.append("\u{1b}[?2026h\u{1b}[33mSYNC_MID_\(token)\u{1b}[0m\r\n\u{1b}[?2026l")
            }
            payload.append(sampleLine)
        }
        payload.append("\u{1b}]2;\(finalTitle)\u{07}")
        payload.append("\u{1b}]7501;state=done:id=flood-job:app=codex:msg=ZG9uZQ\u{07}")
        payload.append(finalMarker + "\r\n")

        let floodFile = directory.appendingPathComponent("flood.txt")
        try payload.write(to: floodFile, atomically: true, encoding: .utf8)

        let pane = try TerminalPane(cwd: "/tmp", shell: fixtureShell)
        defer { pane.close() }
        let view = TerminalView(pane: pane)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 360),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }

        let escaped = floodFile.path.replacingOccurrences(of: "'", with: "'\\''")
        pane.send(Data("stty raw -echo; cat '\(escaped)'\n".utf8))

        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        var maxLockWait: TimeInterval = 0
        var uiSamples = 0
        let deadline = Date().addingTimeInterval(10)
        var finished = false
        while Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))

            // Concurrently hammer UI engine calls (render_begin, key encoding, scrollbar, captureTail, draw, resize)
            // while background ptyIOQueue parses the 2.4 MB flood.
            let t0 = ProcessInfo.processInfo.systemUptime
            tc_terminal_lock(pane.engine)
            let waitDuration = ProcessInfo.processInfo.systemUptime - t0
            maxLockWait = max(maxLockWait, waitDuration)
            var frame = TCRenderFrame()
            _ = tc_terminal_render_begin(pane.engine, 0, &frame)
            var keyOut = [CChar](repeating: 0, count: 64)
            _ = tc_terminal_key(pane.engine, 8, 2, "c", 1, &keyOut, keyOut.count)
            tc_terminal_unlock(pane.engine)

            if uiSamples % 5 == 0 {
                view.cacheDisplay(in: view.bounds, to: bitmap)
            }
            if uiSamples == 10 {
                pane.resize(columns: 92, rows: 28, cellWidth: 9, cellHeight: 20)
            }
            uiSamples += 1

            if pane.reportedTitle == finalTitle,
               pane.statuses["flood-job"]?.state == 2,
               pane.captureTail(maxRows: 40).contains(finalMarker) {
                finished = true
                break
            }
        }

        XCTAssertTrue(finished, "Flood must finish cleanly with ordered title, status, and final marker (title=\(pane.reportedTitle))")
        XCTAssertLessThan(maxLockWait, 0.25, "UI-priority lock acquisition must never be starved by off-main PTY flood (maxWait=\(maxLockWait)s)")
        XCTAssertFalse(tc_terminal_render_held(pane.engine), "Balanced BSU/ESU inside flood must not leave render held")
    }

    func testEventFloodReplaysBoundedWorkOnMain() throws {
        let directory = try XCTUnwrap(fixtureDirectory)
        let board = NSPasteboard(name: NSPasteboard.Name("fugue-test-" + UUID().uuidString))
        TerminalPane.clipboard = board
        defer { TerminalPane.clipboard = .general; board.releaseGlobally() }
        func base64(_ text: String) -> String { Data(text.utf8).base64EncodedString() }
        let token = UUID().uuidString
        let finalTitle = "EVENT_FLOOD_" + token
        let finalMarker = "EVENT_FLOOD_DONE_" + token
        let rounds = 20_000

        var payload = ""
        payload.reserveCapacity(4_000_000)
        for i in 0..<rounds {
            payload += "\u{1b}]52;c;\(base64("clip-\(i)"))\u{7}"
            payload += "\u{1b}]9;note-\(i)\u{7}"
            payload += "\u{1b}]9;4;1;\(i % 100)\u{7}"
            payload += "\u{7}"
            payload += "\u{1b}]2;title-\(i)\u{7}"
            // One record changes state every round; the other only refreshes its message.
            payload += "\u{1b}]7501;state=\(i % 2 == 0 ? "working" : "done"):id=flap:app=test\u{7}"
            payload += "\u{1b}]7501;state=working:id=steady:app=test:msg=\(base64("step \(i)"))\u{7}"
            if i == rounds - 50 {
                // A prompt start clears the working records reported before it, not those after.
                payload += "\u{1b}]7501;state=working:id=before-prompt:app=test\u{7}\u{1b}]133;A\u{7}"
                payload += "\u{1b}]7501;state=working:id=after-prompt:app=test\u{7}"
            }
        }
        payload += "\u{1b}]52;c;\(base64("clip-final"))\u{7}\u{1b}]9;4;1;77\u{7}\u{1b}]2;\(finalTitle)\u{7}"
        payload += finalMarker + "\r\n"
        let floodFile = directory.appendingPathComponent("event-flood.txt")
        try payload.write(to: floodFile, atomically: true, encoding: .utf8)

        let pane = try TerminalPane(cwd: "/tmp", shell: fixtureShell)
        defer { pane.close() }
        var clipboardWrites: [String] = []
        var progressReports: [Int] = []
        var bells = 0
        var notifications = 0
        var statusChanges = 0
        pane.onClipboardWritten = { clipboardWrites.append($0) }
        pane.onProgressReport = { _, value in progressReports.append(value) }
        pane.onBell = { bells += 1 }
        pane.onNotification = { _ in notifications += 1 }
        pane.onStatusesChanged = { _, _ in statusChanges += 1 }

        let escaped = floodFile.path.replacingOccurrences(of: "'", with: "'\\''")
        pane.send(Data("stty raw -echo; cat '\(escaped)'\n".utf8))

        // Main does not run while the I/O queue parses the whole flood, so everything it reports is
        // still pending when the single drain below replays it.
        let parsed = Date().addingTimeInterval(120)
        while !pane.captureTail(maxRows: 40).contains(finalMarker), Date() < parsed { Thread.sleep(forTimeInterval: 0.02) }
        XCTAssertTrue(pane.captureTail(maxRows: 40).contains(finalMarker), "The flood must be parsed off the main thread")
        XCTAssertEqual(clipboardWrites.count + progressReports.count + bells + notifications, 0)

        XCTAssertTrue(pollUntil(timeout: 30) { pane.reportedTitle == finalTitle })
        XCTAssertEqual(clipboardWrites, ["clip-final"], "Only the latest clipboard write reaches the pasteboard")
        XCTAssertEqual(board.string(forType: .string), "clip-final")
        XCTAssertEqual(progressReports, [77], "Only the latest progress report is replayed")
        XCTAssertEqual(bells, 1, "A drain reports the bell once")
        XCTAssertTrue((1...8).contains(notifications), "Notifications are capped, not replayed one for one (\(notifications))")
        XCTAssertLessThanOrEqual(statusChanges, 300, "Status reports replayed in one drain are capped at 256")
        XCTAssertGreaterThan(statusChanges, 0)
        XCTAssertEqual(pane.statuses["flap"]?.state, 2, "The latest state of a flooded record wins")
        XCTAssertEqual(pane.statuses["steady"]?.message, "step \(rounds - 1)")
        XCTAssertNil(pane.statuses["before-prompt"], "A prompt start keeps its place among the status reports")
        XCTAssertEqual(pane.statuses["after-prompt"]?.state, 1)
    }

    private func catRawBacklog(into pane: TerminalPane) throws -> (start: Data, body: Data, end: Data) {
        let directory = try XCTUnwrap(fixtureDirectory)
        let token = UUID().uuidString
        let start = Data(("RAW_BEGIN_" + token).utf8), end = Data(("RAW_END_" + token).utf8)
        let line = "raw-backlog-0123456789abcdef0123456789abcdef0123456789abcdef-row\n"
        let body = Data(String(repeating: line, count: 3 * TerminalPane.maxPendingRawOutputBytes / line.utf8.count).utf8)
        let file = directory.appendingPathComponent("raw-backlog-\(token).txt")
        try (start + body + end).write(to: file)
        let escaped = file.path.replacingOccurrences(of: "'", with: "'\\''")
        pane.send(Data("stty raw -echo; cat '\(escaped)'\n".utf8))
        return (start, body, end)
    }

    /// Without running main, waits for the raw backlog to reach its cap and stay there.
    private func assertReadsPauseAtRawBacklogCap(_ pane: TerminalPane) {
        let cap = TerminalPane.maxPendingRawOutputBytes
        let deadline = Date().addingTimeInterval(120)
        while pane.pendingRawOutputBytesForTesting < cap, Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        XCTAssertGreaterThanOrEqual(pane.pendingRawOutputBytesForTesting, cap)
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertLessThan(pane.pendingRawOutputBytesForTesting, cap + 64 * 1024,
                          "Reads must pause at the cap while main is busy, not queue the whole output")
    }

    func testRawOutputBacklogPausesReadsAndLosesNoBytes() throws {
        let pane = try TerminalPane(cwd: "/tmp", shell: fixtureShell)
        defer { pane.close() }
        var received = Data()
        let observerID = pane.addOutputObserver { received.append($0) }
        defer { pane.removeOutputObserver(observerID) }
        let (start, body, end) = try catRawBacklog(into: pane)
        assertReadsPauseAtRawBacklogCap(pane)

        XCTAssertTrue(pollUntil(timeout: 120) { received.suffix(4096).range(of: end) != nil },
                      "Reads must resume each time main takes the backlog (received \(received.count) bytes)")
        let startRange = try XCTUnwrap(received.range(of: start))
        let endRange = try XCTUnwrap(received.range(of: end, options: .backwards))
        XCTAssertTrue(received[startRange.upperBound..<endRange.lowerBound] == body,
                      "Observers must receive every byte in order across the pauses")
    }

    func testClosingPaneWhileReadsArePausedStillReleasesItsPTY() throws {
        let pane = try TerminalPane(cwd: "/tmp", shell: fixtureShell)
        defer { pane.close() }
        let observerID = pane.addOutputObserver { _ in }
        defer { pane.removeOutputObserver(observerID) }
        _ = try catRawBacklog(into: pane)
        assertReadsPauseAtRawBacklogCap(pane)

        pane.close()
        let released = expectation(description: "A suspended read source still hands its descriptor to shutdown")
        PTYShutdown.shared.whenFinished { released.fulfill() }
        wait(for: [released], timeout: 30)
    }

    func testWriteThatDoesNotFitThePendingInputCapIsRefusedWhole() throws {
        let pane = try TerminalPane(cwd: "/tmp", shell: fixtureShell)
        defer { pane.close() }
        waitForRawInput(pane, exitAfterDelay: false)
        let idle = pane.pendingInputBytes
        XCTAssertFalse(pane.send(Data(repeating: 120, count: TerminalPane.maxPendingInputBytes + 1)))
        XCTAssertEqual(pane.pendingInputBytes, idle, "A write larger than the whole queue must not be cut to fit")

        XCTAssertTrue(pane.send(Data(repeating: 120, count: 3 * 1024 * 1024)))
        let queued = pane.pendingInputBytes
        XCTAssertGreaterThan(queued, 2 * 1024 * 1024, "The program is not reading, so the write stays queued")
        XCTAssertFalse(pane.send(Data(repeating: 121, count: 2 * 1024 * 1024)))
        XCTAssertEqual(pane.pendingInputBytes, queued, "A write that does not fit beside the queue must not be cut to fit")
        XCTAssertTrue(pane.send(Data("fits".utf8)))
        XCTAssertEqual(pane.pendingInputBytes, queued + 4)
    }

    func testClosingPanesMidPTYFloodNeverDeadlocksOrBreaksReplacementPTY() throws {
        var floodingPanes: [TerminalPane] = []
        for _ in 0..<12 {
            let pane = try TerminalPane(
                cwd: "/tmp",
                launchCommand: TerminalLaunchCommand(arguments: ["/usr/bin/yes", "fugue-offmain-vt-flood-0123456789abcdef"])
            )
            floodingPanes.append(pane)
        }
        // Let background ptyIOQueue saturate across all 12 panes.
        let warmUntil = Date().addingTimeInterval(0.15)
        while Date() < warmUntil {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        for pane in floodingPanes {
            XCTAssertGreaterThan(pane.terminalGeneration, 0, "Flooding pane must have parsed output off-main")
            pane.close()
        }
        floodingPanes.removeAll()

        // Immediately open a fresh pane reusing kernel descriptors and confirm clean delivery.
        let replacement = try TerminalPane(cwd: "/tmp", shell: fixtureShell)
        defer { replacement.close() }
        let marker = "POST_FLOOD_CLOSE_" + UUID().uuidString
        let ready = expectation(description: "Replacement PTY works after closing 12 flooding panes")
        let sub = replacement.$reportedTitle.filter { $0 == marker }.prefix(1).sink { _ in ready.fulfill() }
        defer { sub.cancel() }
        replacement.send(Data("builtin printf '\\033]2;\(marker)\\007'\n".utf8))
        wait(for: [ready], timeout: 5)
        XCTAssertEqual(replacement.reportedTitle, marker)
    }

    func testTerminalLockUIWaitersFairnessUnderBackgroundWriteContention() throws {
        let engine = try XCTUnwrap(tc_terminal_new(80, 24))
        defer { tc_terminal_free(engine) }

        let chunk = Array(String(repeating: "\u{1b}[32mABCDEFGHIJ\u{1b}[0m\r\n", count: 600).utf8)
        let sentinel = Array("BG_CONTENTION_SENTINEL_OK\r\n".utf8)
        let done = expectation(description: "Background VT writer completed")

        DispatchQueue.global(qos: .userInteractive).async {
            for _ in 0..<150 {
                chunk.withUnsafeBufferPointer { ptr in
                    tc_terminal_write_background(engine, ptr.baseAddress, ptr.count)
                }
            }
            sentinel.withUnsafeBufferPointer { ptr in
                tc_terminal_write_background(engine, ptr.baseAddress, ptr.count)
            }
            done.fulfill()
        }

        var uiLocks = 0
        var maxWait: TimeInterval = 0
        for _ in 0..<80 {
            let start = ProcessInfo.processInfo.systemUptime
            tc_terminal_lock(engine)
            maxWait = max(maxWait, ProcessInfo.processInfo.systemUptime - start)
            var frame = TCRenderFrame()
            XCTAssertTrue(tc_terminal_render_begin(engine, 0, &frame))
            var cur = TCCursor()
            _ = tc_terminal_cursor(engine, &cur)
            var sb = TCScrollbar()
            _ = tc_terminal_scrollbar(engine, &sb)
            tc_terminal_unlock(engine)
            uiLocks += 1
            usleep(500)
        }
        wait(for: [done], timeout: 10)
        XCTAssertEqual(uiLocks, 80)
        XCTAssertEqual(tc_terminal_generation(engine), 151)
        XCTAssertLessThan(maxWait, 0.25)

        var count = 0
        let raw = try XCTUnwrap(tc_terminal_capture_tail(engine, 20, &count))
        defer { tc_buffer_free(raw, count) }
        let tail = String(decoding: UnsafeBufferPointer(start: UnsafeRawPointer(raw).assumingMemoryBound(to: UInt8.self), count: count), as: UTF8.self)
        XCTAssertTrue(tail.contains("BG_CONTENTION_SENTINEL_OK"))
    }

    func testDirectMainThreadVTWriteStillDispatchesCallbacksSynchronously() throws {
        let pane = try TerminalPane(cwd: "/tmp", shell: fixtureShell)
        defer { pane.close() }

        var bells = 0
        var notifications: [TerminalNotification] = []
        pane.onBell = { bells += 1 }
        pane.onNotification = { notifications.append($0) }

        let seq = Array("\u{1b}]2;SYNC_TITLE\u{07}\u{1b}]7501;state=blocked:id=sync-1:app=test:msg=b2s\u{07}\u{07}\u{1b}]9;HelloNotice\u{07}".utf8)
        tc_terminal_write(pane.engine, seq, seq.count)

        XCTAssertEqual(pane.reportedTitle, "SYNC_TITLE")
        XCTAssertEqual(pane.statuses["sync-1"]?.state, 3)
        XCTAssertEqual(bells, 1)
        XCTAssertEqual(notifications.last?.body, "HelloNotice")
    }

    func testFastExitingCommandDrainsFinalOutputBeforePublishingExited() throws {
        for i in 0..<8 {
            let marker = "FAST_EXIT_\(i)_\(UUID().uuidString)"
            let pane = try TerminalPane(
                cwd: "/tmp",
                launchCommand: TerminalLaunchCommand(arguments: ["/bin/sh", "-c", "printf '%s\\n' '\(marker)'"])
            )
            defer { pane.close() }
            let exited = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in pane.exited != nil }, object: pane)
            wait(for: [exited], timeout: 5)
            XCTAssertEqual(pane.exited, 0)
            XCTAssertTrue(pane.capture().contains(marker),
                          "Final output must be drained from ptyIOQueue before `exited` is published (iteration \(i))")
        }
    }
}
