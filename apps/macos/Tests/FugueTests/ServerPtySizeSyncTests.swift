import AppKit
import CTerminal
import Foundation
import XCTest
@testable import Fugue
import FugueTestDefaults

/// A pane `fugue-server` hosts shares its PTY with other clients (Fugue Mobile, the Feishu web
/// terminal), and any of them may resize it. The pane must draw at the size the program redraws
/// for, or its screen stays garbled until the next resize.
final class ServerPtySizeSyncTests: XCTestCase {
    private func runLoop(until timeout: TimeInterval, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    private func detachedBlock() -> ServerBlockSnapshotDTO {
        ServerBlockSnapshotDTO(
            block_id: "block:\(UUID().uuidString)", window_id: "window:\(UUID().uuidString)",
            session_id: "session:\(UUID().uuidString)", title: "", label: nil, program_name: "zsh",
            cwd: "/tmp", cols: 80, rows: 24, cell_width: 9, cell_height: 20, pid: 0,
            foreground_group: 0, starting: false, exited: nil, output_seq: 0, statuses: [:]
        )
    }

    private func grid(_ pane: TerminalPane) -> [UInt16] {
        [pane.currentGridSize.columns, pane.currentGridSize.rows]
    }

    // MARK: - Size reports, without a server

    func testOwnResizeStillOnItsWayOutranksAnEarlierReport() throws {
        let client = FugueServerClient(stateDirectory: URL(fileURLWithPath: NSTemporaryDirectory()))
        let pane = try TerminalPane(serverClient: client, block: detachedBlock())
        defer { pane.detach() }
        pane.recordDesktopSize(columns: 100, rows: 30, cellWidth: 14, cellHeight: 28)
        pane.resize(columns: 100, rows: 30, cellWidth: 14, cellHeight: 28)

        // Another client's size the server applied before this pane's request: the server ends
        // at this pane's size, so nothing changes.
        pane.applyServerPtySize(columns: 50, rows: 20)
        XCTAssertEqual(grid(pane), [100, 30])
        XCTAssertEqual(pane.gridOwner, .desktop)

        // This pane's request is live.
        pane.applyServerPtySize(columns: 100, rows: 30)
        XCTAssertEqual(grid(pane), [100, 30])
        XCTAssertEqual(pane.gridOwner, .desktop)
    }

    func testAnotherClientsSizeIsDrawnUntilTheDesktopUserReturns() throws {
        let client = FugueServerClient(stateDirectory: URL(fileURLWithPath: NSTemporaryDirectory()))
        let pane = try TerminalPane(serverClient: client, block: detachedBlock())
        defer { pane.detach() }
        var observed: [[UInt16]] = []
        pane.addResizeObserver { observed.append([$0, $1]) }
        pane.recordDesktopSize(columns: 100, rows: 30, cellWidth: 14, cellHeight: 28)
        pane.resize(columns: 100, rows: 30, cellWidth: 14, cellHeight: 28)
        pane.applyServerPtySize(columns: 100, rows: 30)

        pane.applyServerPtySize(columns: 45, rows: 18)
        XCTAssertEqual(grid(pane), [45, 18], "the pane must draw at the size the program now redraws for")
        XCTAssertEqual(pane.gridOwner, .server, "the desktop must not answer another client's resize with its own")
        XCTAssertEqual(observed.last, [45, 18])

        // Typing or clicking in the pane takes the size back.
        pane.markDesktopInteraction()
        XCTAssertEqual(pane.gridOwner, .desktop)
        XCTAssertEqual(grid(pane), [100, 30])
        pane.applyServerPtySize(columns: 100, rows: 30)
        XCTAssertEqual(grid(pane), [100, 30])

        // Another client asking for the desktop's own size changes nothing.
        pane.applyServerPtySize(columns: 100, rows: 30)
        XCTAssertEqual(pane.gridOwner, .desktop)
    }

    func testAReportOfTheDesktopsGridGivesOwnershipBack() throws {
        let client = FugueServerClient(stateDirectory: URL(fileURLWithPath: NSTemporaryDirectory()))
        let pane = try TerminalPane(serverClient: client, block: detachedBlock())
        defer { pane.detach() }
        pane.recordDesktopSize(columns: 100, rows: 30, cellWidth: 14, cellHeight: 28)
        pane.resize(columns: 100, rows: 30, cellWidth: 14, cellHeight: 28)
        pane.applyServerPtySize(columns: 100, rows: 30)
        pane.applyServerPtySize(columns: 45, rows: 18)
        XCTAssertEqual(pane.gridOwner, .server)
        pane.applyServerPtySize(columns: 100, rows: 30)
        XCTAssertEqual(pane.gridOwner, .desktop)
        XCTAssertEqual(grid(pane), [100, 30])
    }

    func testResizingTheDesktopViewTakesTheSizeBack() throws {
        let client = FugueServerClient(stateDirectory: URL(fileURLWithPath: NSTemporaryDirectory()))
        let pane = try TerminalPane(serverClient: client, block: detachedBlock())
        defer { pane.detach() }
        pane.recordDesktopSize(columns: 100, rows: 30, cellWidth: 14, cellHeight: 28)
        pane.resize(columns: 100, rows: 30, cellWidth: 14, cellHeight: 28)
        pane.applyServerPtySize(columns: 100, rows: 30)
        pane.applyServerPtySize(columns: 45, rows: 18)
        XCTAssertEqual(pane.gridOwner, .server)

        // A layout pass at the same desktop grid (nothing the user did) keeps the other size.
        pane.recordDesktopSize(columns: 100, rows: 30, cellWidth: 14, cellHeight: 28)
        XCTAssertEqual(pane.gridOwner, .server)
        // The user resizes the window: the desktop drives the PTY again.
        pane.recordDesktopSize(columns: 120, rows: 40, cellWidth: 14, cellHeight: 28)
        XCTAssertEqual(pane.gridOwner, .desktop)
    }

    func testAPaneNeverLaidOutFollowsWithoutClaimingOwnership() throws {
        let client = FugueServerClient(stateDirectory: URL(fileURLWithPath: NSTemporaryDirectory()))
        let pane = try TerminalPane(serverClient: client, block: detachedBlock())
        defer { pane.detach() }
        pane.applyServerPtySize(columns: 45, rows: 18)
        XCTAssertEqual(grid(pane), [45, 18])
        XCTAssertEqual(pane.gridOwner, .desktop, "a background tab's first layout must still size the PTY")
    }

    // MARK: - A grid taller than the view

    private final class GridWindow: NSWindow {
        override var isKeyWindow: Bool { true }
        var client: FugueServerClient?
    }

    /// A server pane shown in a 640x400 view, laid out and at its own size, with 200 lines of
    /// output whose last line (`BOTTOM`, the cursor's) is at the end.
    private func shownPane() throws -> (TerminalPane, TerminalView, NSWindow, [UInt16]) {
        _ = NSApplication.shared
        let client = FugueServerClient(stateDirectory: URL(fileURLWithPath: NSTemporaryDirectory()))
        let pane = try TerminalPane(serverClient: client, block: detachedBlock())
        let view = TerminalView(pane: pane)
        let window = GridWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.client = client  // the pane holds its client weakly
        window.contentView = view
        window.displayIfNeeded()
        _ = runLoop(until: 0.3) { false }
        // The server reports the sizes the view asked for, in order: none is left on its way.
        let own = grid(pane)
        XCTAssertEqual(Int(own[1]), view.fittingGridRows)
        for _ in 0..<40 { pane.applyServerPtySize(columns: own[0], rows: own[1]) }
        let lines = (1...200).map { "line \($0)" }.joined(separator: "\r\n") + "\r\nBOTTOM"
        pane.receiveServerOutput(Data(lines.utf8))
        XCTAssertEqual(view.firstShownGridRow, 0)
        XCTAssertEqual(Int(own[1]), view.fittingGridRows, "the pane is at its own size")
        return (pane, view, window, own)
    }

    private func lastRowFits(_ view: TerminalView, _ pane: TerminalPane) -> Bool {
        view.cellRect(0, Int(pane.currentGridSize.rows) - 1).maxY <= view.bounds.maxY
    }

    /// The Web Shell takes the grid at more rows than fit the desktop pane: the pane shows the
    /// grid's end (the prompt, an agent's input box), never its top with the end cut off at its
    /// bottom edge. The desktop user comes back: the pane's own size, still at the end.
    func testAGridTallerThanTheViewShowsItsEnd() throws {
        let (pane, view, window, own) = try shownPane()
        defer { window.close(); pane.detach() }
        pane.applyServerPtySize(columns: own[0] + 20, rows: own[1] + 12)
        XCTAssertEqual(pane.gridOwner, .server)
        XCTAssertEqual(grid(pane), [own[0] + 20, own[1] + 12])
        XCTAssertEqual(view.firstShownGridRow, 12, "the grid's top rows give way, not its last ones")
        XCTAssertTrue(lastRowFits(view, pane), "the grid's last row is below the view: \(view.cellRect(0, Int(own[1]) + 11)) in \(view.bounds)")
        XCTAssertGreaterThanOrEqual(view.cellRect(0, 12).minY, 0)

        pane.markDesktopInteraction()
        XCTAssertEqual(pane.gridOwner, .desktop)
        XCTAssertEqual(grid(pane), own)
        XCTAssertEqual(view.firstShownGridRow, 0)
        var state = TCScrollbar()
        XCTAssertTrue(tc_terminal_scrollbar(pane.engine, &state))
        XCTAssertEqual(state.offset + state.visible, state.total, "the view left the end of the output")
        XCTAssertTrue(pane.viewportText().contains("BOTTOM"))
    }

    /// A view the user left scrolled back keeps the line it shows when another client makes the
    /// grid taller.
    func testAViewScrolledBackKeepsItsLineInATallerGrid() throws {
        let (pane, view, window, own) = try shownPane()
        defer { window.close(); pane.detach() }
        tc_terminal_scroll(pane.engine, -50)
        let top = pane.viewportText().components(separatedBy: "\n").first
        pane.applyServerPtySize(columns: own[0], rows: own[1] + 12)
        XCTAssertEqual(view.firstShownGridRow, 0)
        XCTAssertEqual(pane.viewportText().components(separatedBy: "\n").first, top)
    }

    /// A grid shorter than the view starts at the view's top, as before.
    func testAGridShorterThanTheViewStartsAtTheTop() throws {
        let (pane, view, window, own) = try shownPane()
        defer { window.close(); pane.detach() }
        pane.applyServerPtySize(columns: own[0], rows: own[1] - 5)
        XCTAssertEqual(pane.gridOwner, .server)
        XCTAssertEqual(view.firstShownGridRow, 0)
        XCTAssertEqual(view.cellRect(0, 0), view.firstCellRectForTesting)
    }

    // MARK: - Against fugue-server

    private func resolveServerBinary() -> String? {
        for path in [TestServerBinary.url(.debug).path, TestServerBinary.url(.release).path] {
            if FileManager.default.isExecutableFile(atPath: path) { return path }
        }
        return nil
    }

    private struct Server {
        let process: Process
        let stateDir: URL
        let client: FugueServerClient

        func stop() {
            client.disconnect()
            if process.isRunning { process.terminate(); process.waitUntilExit() }
            try? FileManager.default.removeItem(at: stateDir)
        }

        func block(_ id: String) throws -> ServerBlockSnapshotDTO? {
            try client.fetchState().sessions.flatMap(\.windows).flatMap(\.blocks).first { $0.block_id == id }
        }

        func viewport(_ id: String) throws -> String {
            let data = try client.callRaw(method: "block.capture", params: ["block_id": id, "format": "viewport", "trim": false])
            let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            return obj["output"] as? String ?? ""
        }
    }

    private func startServer() throws -> Server {
        guard let serverBin = resolveServerBinary() else { throw XCTSkip("fugue-server binary not built yet") }
        let stateDir = URL(fileURLWithPath: "/tmp/fg-sz-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: serverBin)
        proc.arguments = ["--state-dir", stateDir.path, "--socket", stateDir.appendingPathComponent("server.sock").path,
                          "--control-socket", stateDir.appendingPathComponent("control.sock").path, "--http-bind", "127.0.0.1:0"]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        let client = FugueServerClient(stateDirectory: stateDir)
        let server = Server(process: proc, stateDir: stateDir, client: client)
        guard runLoop(until: 5, condition: { client.tryConnect() }) else {
            server.stop()
            throw XCTSkip("fugue-server did not start")
        }
        return server
    }

    /// The way Claude Code (Ink) redraws: up over the rows its last frame took at the PTY's
    /// width, erase, print the new frame. Starts once `go` exists, ends with `ALL-DRAWN`.
    private func inkLikeTUI(go: URL) -> [String] {
        let script = """
        prev=0; frame=0
        draw() {
          set -- $(stty size); c=$2
          if [ "$prev" -gt 0 ]; then printf '\\033[%dA\\r\\033[J' "$prev"; fi
          n=0
          for k in 1 2 3; do
            s="frame-$frame line-$k ............................................................... end"
            printf '%s\\r\\n' "$s"
            n=$((n + (${#s} + c - 1) / c))
          done
          prev=$n; frame=$((frame + 1))
        }
        printf 'ready\\r\\n'
        while [ ! -f '\(go.path)' ]; do sleep 0.02; done
        i=0; while [ $i -lt 6 ]; do draw; i=$((i + 1)); sleep 0.02; done
        printf 'ALL-DRAWN\\r\\n'
        exec sleep 600
        """
        return ["/bin/sh", "-c", script]
    }

    private func lines(_ text: String) -> [String] {
        var out = text.split(separator: "\n", omittingEmptySubsequences: false).map {
            String($0).replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
        }
        while out.last?.isEmpty == true { out.removeLast() }
        return out
    }

    /// Fugue Mobile resizes the PTY while the pane shows an Ink-style TUI: the pane keeps
    /// exactly the server's screen instead of the leftovers of earlier frames.
    func testPaneMatchesTheServerAfterAnotherClientResizes() throws {
        let server = try startServer()
        defer { server.stop() }
        let go = server.stateDir.appendingPathComponent("go")
        let dto = try server.client.createSession(label: "size", cwd: "/tmp", command: inkLikeTUI(go: go), cols: 50, rows: 20)
        let block = try XCTUnwrap(dto.windows.first?.blocks.first)
        let pane = try TerminalPane(serverClient: server.client, block: block)
        defer { pane.detach() }
        pane.recordDesktopSize(columns: 50, rows: 20, cellWidth: 14, cellHeight: 28)
        XCTAssertTrue(runLoop(until: 5) { pane.viewportText().contains("ready") })

        let mobile = FugueServerClient(stateDirectory: server.stateDir)
        XCTAssertTrue(mobile.tryConnect())
        defer { mobile.disconnect() }
        mobile.sendPtyResize(blockID: block.block_id, cols: 100, rows: 30, cellWidth: 9, cellHeight: 20)
        XCTAssertTrue(runLoop(until: 5) { self.grid(pane) == [100, 30] }, "the pane never heard of the new size")
        XCTAssertEqual(pane.gridOwner, .server)

        FileManager.default.createFile(atPath: go.path, contents: Data())
        XCTAssertTrue(runLoop(until: 10) { pane.viewportText().contains("ALL-DRAWN") })
        let serverScreen = try server.viewport(block.block_id)
        XCTAssertTrue(serverScreen.contains("ALL-DRAWN"))
        XCTAssertEqual(lines(pane.viewportText()), lines(serverScreen))
        XCTAssertFalse(pane.viewportText().contains("frame-4 line-"), "earlier frames left on screen:\n\(pane.viewportText())")

        // The desktop user comes back: the PTY goes back to the pane's size.
        pane.markDesktopInteraction()
        XCTAssertEqual(grid(pane), [50, 20])
        XCTAssertTrue(runLoop(until: 5) { (try? server.block(block.block_id)).flatMap { $0.map { [$0.cols, $0.rows] } } == [50, 20] })
        XCTAssertEqual(pane.gridOwner, .desktop)
    }

    /// Reattaching after a relaunch: the pane subscribes, then its first layout resizes the PTY
    /// before the snapshot (taken at the old size) has arrived. Fugue used to keep the snapshot's
    /// size while the PTY ran at the pane's, so every redraw landed on the wrong grid.
    func testFirstLayoutBeforeTheSnapshotLeavesThePaneAtTheLiveSize() throws {
        let server = try startServer()
        defer { server.stop() }
        let dto = try server.client.createSession(label: "reattach", cwd: "/tmp", command: ["/bin/sh"], cols: 50, rows: 20)
        let block = try XCTUnwrap(dto.windows.first?.blocks.first)

        let pane = try TerminalPane(serverClient: server.client, block: block)
        defer { pane.detach() }
        pane.recordDesktopSize(columns: 100, rows: 30, cellWidth: 14, cellHeight: 28)
        pane.resize(columns: 100, rows: 30, cellWidth: 14, cellHeight: 28)
        XCTAssertTrue(runLoop(until: 5) { (try? server.block(block.block_id))??.cols == 100 })

        _ = pane.send(Data("stty size\n".utf8))
        XCTAssertTrue(runLoop(until: 5) { pane.viewportText().contains("30 100") }, pane.viewportText())
        XCTAssertEqual(grid(pane), [100, 30])
        XCTAssertEqual(pane.gridOwner, .desktop)
    }
}
