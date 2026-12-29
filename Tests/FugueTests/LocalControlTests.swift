import AppKit
import CTerminal
import XCTest
import FugueControlProtocol
@testable import Fugue
import FugueTestDefaults

final class LocalControlTests:XCTestCase {
    override func setUp(){super.setUp();_ = NSApplication.shared;NSApp.setActivationPolicy(.prohibited)}
    func testCLIArgumentsUseInheritedLocationOnlyWhenNoExplicitTargetAndRetainExactArgv()throws {
        let environment=["FUGUE_SOCKET":"/tmp/old.sock","FUGUE_PANE":UUID().uuidString]
        let first=try LocalControlCommand.parse(["run","--","/usr/bin/printf","%s\\n","hello $HOME; $(literal)",""],environment:environment)
        XCTAssertEqual(first.request.block,environment["FUGUE_PANE"])
        XCTAssertEqual(first.request.command,["/usr/bin/printf","%s\\n","hello $HOME; $(literal)",""])
        let second=try LocalControlCommand.parse(["capture","--session","session:"+UUID().uuidString],environment:environment)
        XCTAssertNil(second.request.block)
        XCTAssertNil(try LocalControlCommand.parse(["whoami","--socket","/tmp/other.sock"],environment:environment).request.block)
        let sendEnter = try LocalControlCommand.parse(["send","--enter","a\nb"],environment:environment)
        XCTAssertEqual(sendEnter.request.text,"a\nb")
        XCTAssertTrue(sendEnter.enter)
        XCTAssertThrowsError(try LocalControlCommand.parse(["send-key","--enter","enter"],environment:environment))
        XCTAssertThrowsError(try LocalControlCommand.parse(["run","--"],environment:environment))
        XCTAssertThrowsError(try LocalControlCommand.parse(["capture","--cwd","/tmp"],environment:environment))
    }
    private func fixture()throws->(AppDelegate,WorkspaceWindow,TerminalPane) {
        let model=WorkspaceModel(cwd:"/tmp",defaults:TestDefaults.suite("fugue-control-"+UUID().uuidString)!,startShell:false)
        model.newTab(command:TerminalLaunchCommand(arguments:["/usr/bin/tail","-f","/dev/null"]))
        let pane=try XCTUnwrap(model.focusedPane)
        let window=WorkspaceWindow(model:model),delegate=AppDelegate();delegate.windows=[window]
        return(delegate,window,pane)
    }
    func testRouterPreservesExplicitTargetAndRejectsStaleCrossSessionOrModalMutations()throws {
        let (delegate,window,pane)=try fixture();defer{window.close()}
        let router=LocalControlRouter(delegate),identifier="block:"+pane.id.uuidString
        let bytes=Array("control capture 你好\r\n".utf8);tc_terminal_write(pane.engine,bytes,bytes.count)
        let result=try router.handle(LocalControlRequest(op:"capture",block:identifier))
        XCTAssertTrue((result["text"]as?String)?.contains("control capture 你好")==true)
        XCTAssertThrowsError(try router.handle(LocalControlRequest(op:"capture",block:UUID().uuidString)))
        XCTAssertThrowsError(try router.handle(LocalControlRequest(op:"new",block:identifier,session:UUID().uuidString)))
        window.model.showSettings=true
        XCTAssertThrowsError(try router.handle(LocalControlRequest(op:"send",block:identifier,text:"must not arrive")))
        XCTAssertNoThrow(try router.handle(LocalControlRequest(op:"capture",block:identifier)))
        window.model.showSettings=false
        let identity=try router.handle(LocalControlRequest(op:"whoami",block:identifier))
        XCTAssertEqual(identity["session_id"]as?String,"session:"+window.model.controlID.uuidString)
        window.close()
        XCTAssertNil(try router.handle(LocalControlRequest(op:"whoami",block:identifier))["block_id"]as?String)
    }
    func testTransportRoundTripValidatesOwnedSocketAndStopRemovesIt()throws {
        let (delegate,window,pane)=try fixture();defer{window.close()}
        let directory=URL(fileURLWithPath:"/tmp/fugue-control-test-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700]);defer{try?FileManager.default.removeItem(at:directory)}
        let path=directory.appendingPathComponent("app.sock").path,server=try LocalControlServer(path:path,delegate:delegate);defer{server.stop()}
        XCTAssertTrue(LocalControlSocket.owned(path,type:S_IFSOCK))
        let finished=expectation(description:"Normal CLI transport reaches main-thread router")
        DispatchQueue.global().async {
            do{let result=try LocalControlSocket.exchange(LocalControlRequest(op:"whoami",block:pane.id.uuidString),path:path);XCTAssertEqual(result["block_id"]as?String,"block:"+pane.id.uuidString)}catch{XCTFail(error.localizedDescription)}
            finished.fulfill()
        }
        wait(for:[finished],timeout:5);server.stop();XCTAssertFalse(FileManager.default.fileExists(atPath:path))
        XCTAssertThrowsError(try LocalControlSocket.exchange(LocalControlRequest(op:"list"),path:path))
    }
    private func privateDirectory() throws -> URL {
        let directory = URL(fileURLWithPath: "/tmp/fugue-control-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return directory
    }
    /// What a crashed instance leaves at a fixed path: a bound socket file nobody listens on.
    private func leaveDeadSocket(at path: String) throws {
        var address = try LocalControlSocket.address(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        XCTAssertEqual(bound, 0)
        XCTAssertEqual(listen(fd, 1), 0)
        Darwin.close(fd)
    }
    private func whoami(_ pane: TerminalPane, path: String) -> String? {
        var block: String?
        let finished = expectation(description: "control exchange")
        DispatchQueue.global().async {
            block = (try? LocalControlSocket.exchange(LocalControlRequest(op: "whoami", block: pane.id.uuidString), path: path))?["block_id"] as? String
            finished.fulfill()
        }
        wait(for: [finished], timeout: 5)
        return block
    }
    /// A fixed socket path (`control.sock` in a state directory) outlives a crash. The dead file is
    /// replaced; a socket a running instance listens on, and anything that is not a socket, is not.
    func testSendAndWriteReportAWriteTheTerminalRefused() throws {
        // A program that never reads, on a raw terminal: input stays in the pane's queue instead of
        // being consumed or discarded by the line discipline.
        let model = WorkspaceModel(cwd: "/tmp", defaults: TestDefaults.suite("fugue-control-" + UUID().uuidString)!, startShell: false)
        model.newTab(command: TerminalLaunchCommand(arguments: ["/bin/sh", "-c", "stty raw -echo; printf '\\033]2;RAW_READY\\007'; exec sleep 30"]))
        let pane = try XCTUnwrap(model.focusedPane)
        let window = WorkspaceWindow(model: model), delegate = AppDelegate(); delegate.windows = [window]
        defer { window.close() }
        let router = LocalControlRouter(delegate), identifier = "block:" + pane.id.uuidString
        waitUntil("the program switched its terminal to raw mode") { pane.reportedTitle == "RAW_READY" }

        func settle() {
            waitUntil("the kernel took what it could") {
                let before = pane.pendingInputBytes
                RunLoop.main.run(until: Date().addingTimeInterval(0.1))
                return pane.pendingInputBytes == before
            }
        }
        XCTAssertTrue(pane.send(Data(repeating: 120, count: TerminalPane.maxPendingInputBytes - 64 * 1024)))
        settle()
        XCTAssertGreaterThan(pane.pendingInputBytes, TerminalPane.maxPendingInputBytes / 2, "The program is not reading")
        // Leave room for exactly 100 bytes.
        XCTAssertTrue(pane.send(Data(repeating: 120, count: TerminalPane.maxPendingInputBytes - pane.pendingInputBytes - 100)))
        settle()
        let queued = pane.pendingInputBytes
        XCTAssertEqual(queued, TerminalPane.maxPendingInputBytes - 100)

        let tooMuch = String(repeating: "y", count: 101)
        XCTAssertThrowsError(try router.handle(LocalControlRequest(op: "send", block: identifier, text: tooMuch))) {
            XCTAssertEqual(($0 as? LocalControlFailure)?.message, LocalControlRouter.inputQueueFull)
        }
        XCTAssertThrowsError(try router.call(LocalControlAPI.terminalCreator + ".write", ["block_id": identifier, "data": tooMuch])) {
            XCTAssertEqual(($0 as? LocalControlFailure)?.message, "conflict: " + LocalControlRouter.inputQueueFull)
        }
        XCTAssertEqual(pane.pendingInputBytes, queued, "A refused write queues nothing")
        XCTAssertNoThrow(try router.handle(LocalControlRequest(op: "send", block: identifier, text: "fits")))
        XCTAssertEqual(pane.pendingInputBytes, queued + 4)
    }

    func testDeadSocketIsReplacedWhileALiveSocketAndOtherFilesAreLeftAlone() throws {
        let (delegate, window, pane) = try fixture(); defer { window.close() }
        let directory = try privateDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("control.sock").path

        try leaveDeadSocket(at: path)
        XCTAssertTrue(LocalControlSocket.owned(path, type: S_IFSOCK, privateMode: false))
        XCTAssertThrowsError(try LocalControlSocket.exchange(LocalControlRequest(op: "list"), path: path), "nothing listens on it")
        let server = try LocalControlServer(path: path, delegate: delegate); defer { server.stop() }
        XCTAssertEqual(whoami(pane, path: path), "block:" + pane.id.uuidString, "the new instance serves the path")

        XCTAssertThrowsError(try LocalControlServer(path: path, delegate: delegate), "a live instance keeps its socket") {
            XCTAssertEqual($0.localizedDescription, "The control socket path is already in use")
        }
        XCTAssertEqual(whoami(pane, path: path), "block:" + pane.id.uuidString, "and is still reachable after the refused start")

        let file = directory.appendingPathComponent("file.sock").path
        try Data("keep".utf8).write(to: URL(fileURLWithPath: file))
        XCTAssertThrowsError(try LocalControlServer(path: file, delegate: delegate))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: file)), Data("keep".utf8), "a file that is not a socket is never removed")

        let target = directory.appendingPathComponent("dead.sock").path, link = directory.appendingPathComponent("link.sock").path
        try leaveDeadSocket(at: target)
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)
        XCTAssertThrowsError(try LocalControlServer(path: link, delegate: delegate))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link), target, "a symlink is not followed or removed")
        XCTAssertTrue(LocalControlSocket.owned(target, type: S_IFSOCK, privateMode: false))
    }
    /// The channel is always on. Settings › Integrations had a switch for it (the default
    /// `localControlEnabled`): a user who had turned it off gets the channel all the same, new
    /// terminals are told where it is, and Settings no longer offers the switch.
    func testTheChannelRunsForAUserWhoHadTurnedItOff() throws {
        let (delegate, window, pane) = try fixture()
        let suite = TestDefaults.name("fugue-control-pref-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        let directory = try privateDirectory()
        let saved = TerminalPane.controlEnvironment
        defer {
            delegate.stopLocalControl()
            TerminalPane.controlEnvironment = saved
            window.close(); defaults.removeTestSuite(named: suite); try? FileManager.default.removeItem(at: directory)
        }
        let path = directory.appendingPathComponent("app.sock").path
        defaults.set(false, forKey: "localControlEnabled")
        delegate.preferencesOverride = defaults
        delegate.localControlSocketOverride = path

        delegate.prepareLocalControl()
        XCTAssertEqual(delegate.localControlPath, path)
        XCTAssertEqual(TerminalPane.controlEnvironment[FugueEnvironment.socket], path, "new terminals are told where the channel is")
        XCTAssertEqual(whoami(pane, path: path), "block:" + pane.id.uuidString)
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        delegate.configureModel(model)
        XCTAssertEqual(model.localControlEndpoint, path)
        XCTAssertEqual(defaults.object(forKey: "localControlEnabled") as? Bool, false, "the stored switch is left as it was, unread")

        delegate.stopLocalControl()
        XCTAssertNil(delegate.localControlPath)
        XCTAssertTrue(TerminalPane.controlEnvironment.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))

        let navigation = SettingsNavigation()
        navigation.query = "command channel"
        XCTAssertFalse(navigation.results.contains { $0.id == "local-control" }, "Settings search no longer leads to the switch")
        navigation.query = "本地命令通道"
        XCTAssertFalse(navigation.results.contains { $0.id == "local-control" })
    }
    func testNormalCommandValidationRejectsUnsupportedFieldsAndInvalidExecutable()throws {
        XCTAssertThrowsError(try LocalControlRequest(op:"send",text:"test",command:["/bin/sh"]).validate())
        XCTAssertThrowsError(try LocalControlRequest(op:"capture",text:"not an option").validate())
        XCTAssertThrowsError(try LocalControlRequest(op:"new",command:[""]).validate())
        XCTAssertThrowsError(try LocalControlRequest(op:"new",command:["/usr/bin/printf","bad\0argument"]).validate())
        XCTAssertThrowsError(try LocalControlRequest(op:"new",cwd:"relative").validate())
    }
    func testStateDirectoryFlagResolvesPrivateControlSocketAndSuiteName()throws {
        let statePath="/tmp/fugue-state-"+String(UUID().uuidString.prefix(8))
        let resolved=try FugueStateDirectory.resolve(rawPath:statePath,create:true)
        defer{try?FileManager.default.removeItem(at:resolved)}
        XCTAssertTrue(LocalControlSocket.owned(resolved.path,type:S_IFDIR))
        let environment=["FUGUE_SOCKET":"/tmp/foreign.sock","FUGUE_PANE":UUID().uuidString]
        let lead=try LocalControlCommand.parse(["--state-dir",statePath,"ls","--json"],environment:environment)
        let trail=try LocalControlCommand.parse(["ls","--state-dir="+statePath,"--json"],environment:environment)
        XCTAssertEqual(lead.socket,resolved.appendingPathComponent("control.sock").path)
        XCTAssertEqual(trail.socket,resolved.appendingPathComponent("control.sock").path)
        XCTAssertNil(lead.request.block)
        XCTAssertEqual(try LocalControlSocket.discover(environment:["FUGUE_STATE_DIR":statePath]),resolved.appendingPathComponent("control.sock").path)
        XCTAssertTrue(FugueStateDirectory.preferencesSuiteName(for:resolved).hasPrefix("local.fugue.state."))
    }
    func testEffectiveHomeDirectoryURLHonorsEnvironmentAndSymlinkedHomeAbbreviation()throws {
        let symlinkHome="/tmp/fugue-home-"+String(UUID().uuidString.prefix(8))
        let canonicalHome=URL(fileURLWithPath:symlinkHome,isDirectory:true)
        try FileManager.default.createDirectory(at:canonicalHome,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        defer{try?FileManager.default.removeItem(at:canonicalHome)}
        let resolvedCanonical=try XCTUnwrap(Darwin.realpath(symlinkHome,nil).map{ptr -> String in defer{free(ptr)};return String(cString:ptr)})
        let env=["HOME":symlinkHome]
        XCTAssertEqual(FugueStateDirectory.effectiveHomeDirectoryURL(environment:env).path,symlinkHome)
        XCTAssertEqual(FugueStateDirectory.effectiveHomeDirectoryURL(environment:["HOME":resolvedCanonical]).path,resolvedCanonical)
        XCTAssertEqual(ShortcutController.defaultConfigurationURL(environment:env).path,symlinkHome+"/.config/fugue/init.lua")
        XCTAssertEqual(ShortcutController.defaultConfigurationURL(environment:["HOME":symlinkHome,"FUGUE_CONFIG":"~/custom.lua"]).path,symlinkHome+"/custom.lua")
        XCTAssertEqual(LocalPathCatalog.abbreviated(symlinkHome,home:symlinkHome),"~")
        XCTAssertEqual(LocalPathCatalog.abbreviated(resolvedCanonical,home:symlinkHome),"~")
        XCTAssertEqual(LocalPathCatalog.abbreviated(symlinkHome,home:resolvedCanonical),"~")
        XCTAssertEqual(LocalPathCatalog.abbreviated(resolvedCanonical+"/projects/demo",home:symlinkHome),"~/projects/demo")
    }

    /// Reproduces the multi-tab restart burst: 12 restored tabs invoke `whoami` (via `SessionStart:resume`)
    /// simultaneously while the main thread is briefly busy finishing startup. With the old
    /// `maxConcurrentClients: 4` and instant `Darwin.close(client)`, connections #5..#12 fail with EOF,
    /// causing `fugue __internal session-start` to emit empty stdout and skip injecting fresh IDs.
    func testLocalControlServerHandlesConcurrentStartupBurstWithoutDroppingSessionStartClients() throws {
        _ = NSApplication.shared; NSApp.setActivationPolicy(.prohibited)
        let domain = "fugue-burst-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removeTestSuite(named: domain) }
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        model.newTab(command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"]))
        let window = WorkspaceWindow(model: model)
        let delegate = AppDelegate()
        delegate.windows = [window]
        defer { for w in delegate.windows.reversed() { w.close() } }
        let pane = try XCTUnwrap(model.focusedPane)

        let dir = URL(fileURLWithPath: "/tmp/fugue-burst-" + String(UUID().uuidString.prefix(8)))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let sockPath = dir.appendingPathComponent("control.sock").path
        let server = try LocalControlServer(path: sockPath, delegate: delegate)
        defer { server.stop() }

        let clientCount = 12
        let barrier = DispatchGroup()
        let startGate = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var failures: [String] = []
        var successes = 0

        for i in 0..<clientCount {
            barrier.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { barrier.leave() }
                startGate.wait()
                do {
                    let reply = try LocalControlSocket.exchange(
                        LocalControlRequest(op: "whoami", block: pane.id.uuidString),
                        path: sockPath
                    )
                    let blockID = reply["block_id"] as? String
                    lock.lock()
                    if blockID == "block:" + pane.id.uuidString {
                        successes += 1
                    } else {
                        failures.append("client \(i): unexpected block_id \(String(describing: blockID))")
                    }
                    lock.unlock()
                } catch {
                    lock.lock()
                    failures.append("client \(i): \(error.localizedDescription)")
                    lock.unlock()
                }
            }
        }

        // Release all 12 clients simultaneously while the main thread is occupied for 60ms (startup restore burst).
        for _ in 0..<clientCount { startGate.signal() }
        Thread.sleep(forTimeInterval: 0.06)

        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if barrier.wait(timeout: .now()) == .success { break }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertEqual(successes, clientCount, "All \(clientCount) concurrent startup clients must succeed; failures: \(failures)")
    }

    /// Already-running sessions that still hold an outdated `window_id` from before a Fugue restart
    /// receive an actionable hint telling them IDs change on restart and to omit `window_id` or run
    /// `fugue whoami --json`.
    func testStaleExplicitTargetErrorGuidesAgentToOmitWindowIDOrRunWhoami() throws {
        _ = NSApplication.shared; NSApp.setActivationPolicy(.prohibited)
        let domain = "fugue-stale-hint-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removeTestSuite(named: domain) }
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        model.newTab(command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"]))
        let window = WorkspaceWindow(model: model)
        let delegate = AppDelegate()
        delegate.windows = [window]
        defer { for w in delegate.windows.reversed() { w.close() } }

        let router = LocalControlRouter(delegate)
        let staleWindowID = "window:" + UUID().uuidString
        do {
            _ = try router.handle(LocalControlRequest(op: "window-rename", window: staleWindowID, text: "notebook-weekly-check"))
            XCTFail("Expected stale window_id to throw")
        } catch {
            let msg = error.localizedDescription
            XCTAssertTrue(msg.hasPrefix("No matching live terminal"), msg)
            XCTAssertTrue(msg.contains("fugue whoami --json"), msg)
            XCTAssertTrue(msg.localizedCaseInsensitiveContains("restart"), msg)
        }
    }

    func testPruneDeadEntriesRemovesOrphanedDeadPIDSocketsAndPreservesLiveOnes() throws {
        let dir = URL(fileURLWithPath: "/tmp/fugue-prune-" + String(UUID().uuidString.prefix(8)))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }

        // Spawn and immediately reap a short-lived child process so its PID is guaranteed dead (ESRCH).
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try child.run()
        child.waitUntilExit()
        let deadPID = child.processIdentifier

        let deadSock = dir.appendingPathComponent("\(deadPID).sock")
        let deadJSON = dir.appendingPathComponent("\(deadPID).json")
        let liveSock = dir.appendingPathComponent("\(getpid()).sock")
        let liveJSON = dir.appendingPathComponent("\(getpid()).json")
        let namedSock = dir.appendingPathComponent("control.sock")
        for url in [deadSock, deadJSON, liveSock, liveJSON, namedSock] {
            FileManager.default.createFile(atPath: url.path, contents: Data())
        }

        LocalControlServer.pruneDeadEntries(in: dir.path)

        XCTAssertFalse(FileManager.default.fileExists(atPath: deadSock.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: deadJSON.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: liveSock.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: liveJSON.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: namedSock.path))
    }

    func testSendUsesGhosttyPasteEncodingPerBracketedPasteMode() throws {
        let (delegate, window, pane) = try fixture()
        defer { window.close() }
        let router = LocalControlRouter(delegate)
        let identifier = "block:" + pane.id.uuidString

        var observed: [Data] = []
        _ = pane.addInputObserver { data, _ in observed.append(data) }

        // Default (DEC mode 2004 off): newlines convert to CR and unsafe control bytes become spaces.
        _ = try router.handle(LocalControlRequest(op: "send", block: identifier, text: "line1\nline2"))
        XCTAssertEqual(observed.last, Data("line1\rline2".utf8))

        // Enable DEC mode 2004 (bracketed paste) on the terminal.
        let enable = Array("\u{1b}[?2004h".utf8)
        tc_terminal_write(pane.engine, enable, enable.count)

        _ = try router.handle(LocalControlRequest(op: "send", block: identifier, text: "line1\nline2"))
        XCTAssertEqual(observed.last, Data("\u{1b}[200~line1\nline2\u{1b}[201~".utf8))

        // ESC inside text is stripped to space so it cannot break out of the bracketed paste frame.
        _ = try router.handle(LocalControlRequest(op: "send", block: identifier, text: "a\u{1b}[201~b"))
        XCTAssertEqual(observed.last, Data("\u{1b}[200~a [201~b\u{1b}[201~".utf8))
    }
}
