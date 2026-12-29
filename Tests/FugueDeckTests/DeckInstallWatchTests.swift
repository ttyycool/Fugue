import AppKit
import Darwin
import FugueServerSettingsKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// Deck after an update of the install it ships in (`DeckInstallWatch`): when it reopens itself,
/// what it does about a server behind the install, and what it leaves to the Fugue Terminal app
/// while that runs. Scratch bundles and a recording environment: no app is opened, no alert
/// shown, no server reached.
@MainActor
final class DeckInstallWatchTests: XCTestCase {
    private var scratch: URL!
    private var stores: [DeckStore] = []

    override func setUp() async throws {
        try await super.setUp()
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("deck-install-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        stores.removeAll()
        try? FileManager.default.removeItem(at: scratch)
        try await super.tearDown()
    }

    // MARK: Fixtures

    /// A Fugue.app with a server, the helper's `Info.plist` and an embedded Deck.
    private func makeInstall(build: String = "778", revision: String = "bbbb") throws -> (app: URL, deck: URL) {
        let app = scratch.appendingPathComponent("Fugue.app")
        let helper = app.appendingPathComponent(FugueInstall.helperRelativePath)
        let macOS = helper.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        let server = macOS.appendingPathComponent("fugue-server")
        try Data("#!/bin/sh\n".utf8).write(to: server)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: server.path)
        try writeInfo(["CFBundleIdentifier": "test.fugue.terminal", "CFBundleVersion": build], to: app)
        try writeInfo(["CFBundleVersion": build, "FugueServerRevision": revision], to: helper)
        let deck = app.appendingPathComponent("Contents/Applications/Fugue Agents.app")
        try writeInfo(["CFBundleIdentifier": "test.fugue.terminal.deck", "CFBundleVersion": build], to: deck)
        return (app, deck)
    }

    private func writeInfo(_ info: [String: Any], to bundle: URL) throws {
        let contents = bundle.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
    }

    private func makeStore() -> DeckStore {
        let empty = scratch.appendingPathComponent("control-\(UUID().uuidString.prefix(6))").path
        try? FileManager.default.createDirectory(atPath: empty, withIntermediateDirectories: true)
        let store = DeckStore(autoStart: false, localControlDirectory: empty)
        stores.append(store)
        return store
    }

    /// What the watch did, and what it is told about the world.
    private final class World {
        var bundle: (build: RunningBuild?, executablePresent: Bool) = (RunningBuild(running: "777", onDisk: "777"), true)
        var info: ServerInfoDTO?
        var terminalAppRunning = false
        var deckIsActive = true
        var dialogOpen = false
        var context = ServerStopContext()
        var confirmAnswer = true
        var outcome: ServerRestart.Outcome = .restarted
        var busy: [BusyTerminalDTO]? = []
        var clock = Date(timeIntervalSince1970: 1_700_000_000)
        /// Runs while `server.info` is being read.
        var duringFetch: (() -> Void)?

        var infoReads = 0
        var terminalChecks = 0
        var confirmations: [(purpose: ServerStopConfirmation.Purpose, busy: [BusyTerminalDTO])] = []
        var restarts: [Bool] = []
        var reopened: [AppRelaunch] = []
        var quits = 0
    }

    private func makeWatch(_ world: World, install: (app: URL, deck: URL)?, store: DeckStore?) -> DeckInstallWatch {
        let environment = DeckInstallWatch.Environment(
            install: install?.app,
            deckBundle: install?.deck ?? scratch.appendingPathComponent("FugueDeck"),
            server: LocalFugueServer(stateDirectory: scratch.appendingPathComponent("runtime").path),
            readBundle: { world.bundle },
            fetchInfo: { _ in
                world.infoReads += 1
                let info = world.info
                world.duringFetch?()
                return info
            },
            terminalAppRunning: { _ in world.terminalChecks += 1; return world.terminalAppRunning },
            deckIsActive: { world.deckIsActive },
            dialogOpen: { world.dialogOpen },
            stopContext: { _ in world.context },
            confirm: { purpose, busy in world.confirmations.append((purpose, busy)); return world.confirmAnswer },
            updateServer: { _, _, onlyWithoutTerminals in world.restarts.append(onlyWithoutTerminals); return world.outcome },
            busyTerminals: { _ in world.busy },
            reopen: { world.reopened.append($0); return true },
            quit: { world.quits += 1 },
            now: { world.clock })
        return DeckInstallWatch(store: store, environment: environment)
    }

    /// `server.info` of a server started from `install` before its update.
    private func staleInfo(_ install: (app: URL, deck: URL), blocks: Int) throws -> ServerInfoDTO {
        let executable = try XCTUnwrap(FugueInstall.installedServer(in: install.app)?.executable)
        return ServerInfoDTO(block_count: blocks, features: [ServerInfoDTO.buildIdentityFeature], build: "777", revision: "aaaa",
                             executable: executable)
    }

    // MARK: Deck's own bundle

    func testDeckReopensOnItsOwnOnlyBehindTheUsersBackWithNothingUnsent() {
        let nothing = DeckUnsentWork()
        XCTAssertTrue(DeckSelfReopen.reopensOnItsOwn(replaced: true, deckIsActive: false, unsent: nothing, dialogOpen: false))
        XCTAssertFalse(DeckSelfReopen.reopensOnItsOwn(replaced: false, deckIsActive: false, unsent: nothing, dialogOpen: false))
        XCTAssertFalse(DeckSelfReopen.reopensOnItsOwn(replaced: true, deckIsActive: true, unsent: nothing, dialogOpen: false))
        XCTAssertFalse(DeckSelfReopen.reopensOnItsOwn(replaced: true, deckIsActive: false, unsent: nothing, dialogOpen: true))
        for work in [DeckUnsentWork(composing: 1), DeckUnsentWork(inFlight: 1), DeckUnsentWork(awaitingAnswer: 1)] {
            XCTAssertFalse(DeckSelfReopen.reopensOnItsOwn(replaced: true, deckIsActive: false, unsent: work, dialogOpen: false), "\(work)")
        }
    }

    func testTheReopenedDeckIsTheEmbeddedDeckOfTheSameInstallWithoutThisProcesssFugueEnvironment() throws {
        let install = try makeInstall()
        XCTAssertEqual(DeckSelfReopen.target(for: install.deck)?.path, install.deck.path)
        // A Deck that is not embedded in a Fugue.app (`swift run`) has nothing to reopen.
        XCTAssertNil(DeckSelfReopen.target(for: scratch.appendingPathComponent("FugueDeck")))
        XCTAssertNil(DeckSelfReopen.target(for: scratch.appendingPathComponent("Fugue Agents.app")))
        // A Deck from before the rename ("Fugue Deck.app") whose install now carries "Fugue
        // Agents.app": the renamed app is the one to open.
        XCTAssertEqual(DeckSelfReopen.target(for: install.app.appendingPathComponent("Contents/Applications/Fugue Deck.app"))?.path,
                       install.deck.path)

        let argv = ["/x/FugueDeck", "--appearance-light", DeckSelfReopen.backgroundArgument]
        XCTAssertEqual(DeckSelfReopen.arguments(from: argv, inBackground: true), ["--appearance-light", DeckSelfReopen.backgroundArgument])
        XCTAssertEqual(DeckSelfReopen.arguments(from: argv, inBackground: false), ["--appearance-light"])

        let environment = ["HOME": "/Users/me", "FUGUE_PANE": "p", "FUGUE_BLOCK": "b", "FUGUE_SESSION": "s", "FUGUE_SOCKET": "/tmp/x.sock",
                           "FUGUE_STATE_DIR": "/tmp/elsewhere", "FUGUE_SERVER_SOCKET": "/tmp/elsewhere/server.sock"]
        let quiet = DeckSelfReopen.command(deck: install.deck, argv: ["/x/FugueDeck"], inBackground: true, pid: 4321, environment: environment)
        XCTAssertEqual(quiet.environment, ["HOME": "/Users/me"])
        XCTAssertEqual(Array(quiet.arguments.suffix(7)),
                       ["4321", String(AppRelaunch.waitLimit), "/usr/bin/open", "-g", install.deck.path, "--args", DeckSelfReopen.backgroundArgument])
        let front = DeckSelfReopen.command(deck: install.deck, argv: ["/x/FugueDeck"], inBackground: false, pid: 4321, environment: environment)
        XCTAssertEqual(Array(front.arguments.suffix(4)), ["4321", String(AppRelaunch.waitLimit), "/usr/bin/open", install.deck.path])
    }

    func testWhatOnlyThisProcessHoldsCountsAsUnsent() {
        let store = makeStore()
        XCTAssertTrue(store.unsentWork.isEmpty, "\(store.unsentWork)")
        // Typed text, in any composer; blank text is nothing.
        store.setDraftText("   \n", for: "a::s::w")
        XCTAssertTrue(store.unsentWork.isEmpty)
        store.setDraftText("fix the tests", for: "a::s::w")
        XCTAssertEqual(store.unsentWork, DeckUnsentWork(composing: 1))
        store.setDraftText("and another", for: DeckStore.draftComposerKey)
        XCTAssertEqual(store.unsentWork.composing, 2)
        store.setDraftText("", for: "a::s::w")
        store.setDraftText("", for: DeckStore.draftComposerKey)
        XCTAssertTrue(store.unsentWork.isEmpty)
        // Attached files and pasted images.
        store.contextChipsByThread["a::s::w"] = [DeckContextChip(path: "/tmp/a.png", kind: .pastedImage)]
        XCTAssertEqual(store.unsentWork.composing, 1)
        store.contextChipsByThread.removeAll()
        // A prompt on its way: just typed counts, one waiting in the agent's own queue does not.
        store.pendingPromptsByThread["a::s::w"] = [DeckPendingPrompt(id: "deck-pending-1", text: "go", sentAt: Date(), knownTurnIDs: [], ahead: 0)]
        XCTAssertEqual(store.unsentWork, DeckUnsentWork(inFlight: 1))
        store.pendingPromptsByThread["a::s::w"] = [DeckPendingPrompt(id: DeckPendingPrompt.queuedIDPrefix + "1", text: "go", sentAt: Date(), knownTurnIDs: [], ahead: 0)]
        XCTAssertTrue(store.unsentWork.isEmpty)
        store.pendingPromptsByThread.removeAll()
        store.promptEditsInFlight = ["a::s::w"]
        XCTAssertEqual(store.unsentWork.inFlight, 1)
        store.promptEditsInFlight = []
        // Deck's own dialogs.
        store.terminalAppMissingForReveal = "block"
        XCTAssertEqual(store.unsentWork, DeckUnsentWork(awaitingAnswer: 1))
    }

    func testAReplacedBundleShowsTheBannerAndReopensOnlyWhenDeckIsNotInFrontAndHoldsNothing() async throws {
        let install = try makeInstall()
        let store = makeStore()
        let world = World()
        let watch = makeWatch(world, install: install, store: store)
        await watch.check()
        XCTAssertNil(watch.appUpdatedTo)
        XCTAssertFalse(watch.showsAppBanner)

        // The update lands while the user works in Deck.
        world.bundle = (RunningBuild(running: "777", onDisk: "778"), true)
        await watch.check()
        XCTAssertNil(watch.appUpdatedTo, "one reading is not enough")
        await watch.check()
        XCTAssertEqual(watch.appUpdatedTo, "778")
        XCTAssertTrue(watch.showsAppBanner)
        XCTAssertTrue(world.reopened.isEmpty, "never under the user's hands")

        // Deck goes to the back with a draft typed: it stays.
        world.deckIsActive = false
        store.setDraftText("half a prompt", for: DeckStore.draftComposerKey)
        await watch.check()
        XCTAssertTrue(world.reopened.isEmpty)
        // A dialog open: it stays.
        store.setDraftText("", for: DeckStore.draftComposerKey)
        world.dialogOpen = true
        await watch.check()
        XCTAssertTrue(world.reopened.isEmpty)
        XCTAssertEqual(world.quits, 0)

        // Nothing held, not in front: it reopens the embedded Deck behind the user's app and quits.
        world.dialogOpen = false
        await watch.check()
        XCTAssertEqual(world.reopened.count, 1)
        XCTAssertEqual(world.quits, 1)
        let command = try XCTUnwrap(world.reopened.first)
        XCTAssertTrue(command.arguments.contains("-g"))
        XCTAssertTrue(command.arguments.contains(install.deck.path))
        XCTAssertEqual(command.arguments.last, DeckSelfReopen.backgroundArgument)
        XCTAssertTrue(command.environment.keys.allSatisfy { !$0.hasPrefix("FUGUE_") })
    }

    func testTheBannersReopenComesForwardAndADismissedBannerStaysAway() async throws {
        let install = try makeInstall()
        let world = World()
        let watch = makeWatch(world, install: install, store: makeStore())
        world.bundle = (RunningBuild(running: "777", onDisk: "778"), true)
        await watch.check()
        await watch.check()
        XCTAssertTrue(watch.showsAppBanner)
        watch.dismissAppBanner()
        XCTAssertFalse(watch.showsAppBanner)
        await watch.check()
        XCTAssertFalse(watch.showsAppBanner, "it does not come back on the next look")
        XCTAssertEqual(watch.appUpdatedTo, "778")

        watch.reopenNow()
        XCTAssertEqual(world.quits, 1)
        let command = try XCTUnwrap(world.reopened.first)
        XCTAssertFalse(command.arguments.contains("-g"))
        XCTAssertFalse(command.arguments.contains(DeckSelfReopen.backgroundArgument))
        XCTAssertTrue(command.arguments.contains(install.deck.path))
    }

    func testAnUnreadableBundleIsNotAnUpdateAndADeckOutsideAnInstallWatchesNothing() async throws {
        let install = try makeInstall()
        let world = World()
        let watch = makeWatch(world, install: install, store: makeStore())
        world.deckIsActive = false
        world.bundle = (nil, false)
        for _ in 0..<3 { await watch.check() }
        XCTAssertNil(watch.appUpdatedTo)
        world.bundle = (RunningBuild(running: "777", onDisk: "778"), false)
        for _ in 0..<3 { await watch.check() }
        XCTAssertNil(watch.appUpdatedTo, "the executable is not in place yet")
        XCTAssertTrue(world.reopened.isEmpty)

        // `swift run`: no Fugue.app around Deck.
        let bare = World()
        bare.deckIsActive = false
        bare.bundle = (RunningBuild(running: "777", onDisk: "778"), true)
        bare.info = try staleInfo(install, blocks: 0)
        let loose = makeWatch(bare, install: nil, store: makeStore())
        for _ in 0..<3 { await loose.check() }
        XCTAssertTrue(bare.reopened.isEmpty)
        XCTAssertEqual(bare.infoReads, 0)
        XCTAssertTrue(bare.restarts.isEmpty)
    }

    // MARK: This Mac's server

    func testAStaleServerWithTerminalsShowsTheBannerAndUpdatesOnlyAfterTheConfirmation() async throws {
        let install = try makeInstall()
        let world = World()
        let watch = makeWatch(world, install: install, store: makeStore())
        world.info = try staleInfo(install, blocks: 2)
        world.context = ServerStopContext(blockCount: 2, busy: try JSONDecoder().decode([BusyTerminalDTO].self, from: Data(#"""
        [{"block_id": "b1", "name": "claude · api", "reason": "working"}]
        """#.utf8)))
        await watch.check()
        XCTAssertEqual(watch.serverUpdate?.installed.revision, "bbbb")
        XCTAssertEqual(watch.serverUpdate?.running.revision, "aaaa")
        XCTAssertTrue(watch.showsServerBanner)
        XCTAssertTrue(world.restarts.isEmpty, "terminals are never closed without asking")

        // "立即重启", answered with Cancel: nothing stops.
        world.confirmAnswer = false
        await watch.updateServerNow()
        XCTAssertFalse(watch.restartingServer)
        XCTAssertEqual(world.confirmations.count, 1)
        XCTAssertEqual(world.confirmations.first?.purpose, .update(terminalAppRunning: false))
        XCTAssertEqual(world.confirmations.first?.busy.map(\.name), ["claude · api"])
        XCTAssertTrue(world.restarts.isEmpty)
        XCTAssertTrue(watch.showsServerBanner)
        XCTAssertFalse(watch.updatingServer)

        // Answered with Update: restarted on the install's binary, terminals or not.
        world.confirmAnswer = true
        await watch.updateServerNow()
        XCTAssertEqual(world.restarts, [false])
        XCTAssertFalse(watch.showsServerBanner)
    }

    func testAStaleServerWithoutTerminalsIsRestartedSilentlyOncePerRevision() async throws {
        let install = try makeInstall()
        let world = World()
        let watch = makeWatch(world, install: install, store: makeStore())
        world.info = try staleInfo(install, blocks: 0)
        world.outcome = .notNeeded
        await watch.check()
        XCTAssertEqual(world.restarts, [true], "only if the server still runs no terminal when it is read again")
        XCTAssertTrue(world.confirmations.isEmpty)
        XCTAssertFalse(watch.showsServerBanner)
        // Still behind on the next look: shown, not restarted again and again.
        await watch.check()
        XCTAssertEqual(world.restarts, [true])
        XCTAssertTrue(watch.showsServerBanner)
        // The update from the banner then needs no confirmation: there is nothing to close.
        world.outcome = .restarted
        await watch.updateServerNow()
        XCTAssertTrue(world.confirmations.isEmpty)
        XCTAssertEqual(world.restarts, [true, false])
        XCTAssertFalse(watch.showsServerBanner)
    }

    /// A server whose terminals survive the restart (PTY holders): restarted without asking,
    /// terminals and all, once no agent is mid-turn; until then nothing is shown or done. The
    /// banner's update asks nothing either. Its tabs are kept listed while it restarts.
    func testAStaleServerWhoseTerminalsSurviveIsRestartedWithoutAsking() async throws {
        let install = try makeInstall()
        let world = World()
        let store = makeStore()
        let watch = makeWatch(world, install: install, store: store)
        var info = try staleInfo(install, blocks: 3)
        info.features = (info.features ?? []) + [ServerHolders.feature]
        info.pty_holders = ServerPtyHoldersDTO(enabled: true, holder_blocks: 3, direct_blocks: 0, terminals_survive_restart: true)
        world.info = info
        world.outcome = .restartedKeepingTerminals(kept: 3)
        // An agent mid-turn, then a server that cannot say: it waits, at first without a word.
        world.busy = try JSONDecoder().decode([BusyTerminalDTO].self, from: Data(#"[{"block_id": "b1", "name": "codex · web", "reason": "working"}]"#.utf8))
        await watch.check()
        XCTAssertEqual(world.restarts, [])
        XCTAssertFalse(watch.showsServerBanner)
        world.busy = nil
        await watch.check()
        XCTAssertEqual(world.restarts, [])
        XCTAssertFalse(watch.showsServerBanner)
        XCTAssertFalse(store.localServerRestartKeepsTabs)
        // Only a reply nobody has seen: it goes.
        world.busy = try JSONDecoder().decode([BusyTerminalDTO].self, from: Data(#"[{"block_id": "b1", "name": "codex · web", "reason": "unseen"}]"#.utf8))
        await watch.check()
        XCTAssertEqual(world.restarts, [true])
        XCTAssertTrue(world.confirmations.isEmpty)
        XCTAssertFalse(watch.showsServerBanner)
        XCTAssertTrue(store.localServerRestartKeepsTabs, "its tabs stay while it restarts")

        // Still behind (an install whose server says otherwise): offered, and the update asks nothing.
        world.outcome = .notNeeded
        await watch.check()
        XCTAssertEqual(world.restarts, [true], "not restarted again and again")
        XCTAssertTrue(watch.showsServerBanner)
        XCTAssertEqual(DeckUpdateNotice.visible(watch), [.serverUpdate(.keepsTerminals)], "it does not say that terminals close")
        world.context = ServerStopContext(blockCount: 3, busy: [], terminalsSurviveRestart: true)
        world.outcome = .restartedKeepingTerminals(kept: 3)
        await watch.updateServerNow()
        XCTAssertTrue(world.confirmations.isEmpty, "its terminals keep running: nothing to ask")
        XCTAssertEqual(world.restarts, [true, false])
        XCTAssertFalse(watch.showsServerBanner)
    }

    /// An agent that starts a turn just as the restart is made: nothing stops, and a later look
    /// tries again (the revision does not count as tried).
    func testARestartThatFoundAnAgentMidTurnIsTriedAgainLater() async throws {
        let install = try makeInstall()
        let world = World()
        let watch = makeWatch(world, install: install, store: makeStore())
        var info = try staleInfo(install, blocks: 1)
        info.features = (info.features ?? []) + [ServerHolders.feature]
        info.pty_holders = ServerPtyHoldersDTO(enabled: true, holder_blocks: 1, direct_blocks: 0, terminals_survive_restart: true)
        world.info = info
        world.outcome = .waitsForAgents(1)
        await watch.check()
        XCTAssertEqual(world.restarts, [true])
        XCTAssertFalse(watch.showsServerBanner, "no banner: it is still waiting")
        world.outcome = .restartedKeepingTerminals(kept: 1)
        await watch.check()
        XCTAssertEqual(world.restarts, [true, true], "tried again")
        XCTAssertTrue(world.confirmations.isEmpty)
    }

    /// A terminal's exit code of -1 is unknown (a program handed to another holder): not an error.
    func testAnUnknownExitCodeIsNoError() {
        XCTAssertFalse(DeckBlockSnapshot.exitedWithError(0))
        XCTAssertFalse(DeckBlockSnapshot.exitedWithError(ServerHolders.unknownExitCode))
        XCTAssertTrue(DeckBlockSnapshot.exitedWithError(1))
        XCTAssertTrue(DeckBlockSnapshot.exitedWithError(130))
    }

    /// `server.info` of a stale server whose terminals survive its restart.
    private func staleHolderInfo(_ install: (app: URL, deck: URL), blocks: Int) throws -> ServerInfoDTO {
        var info = try staleInfo(install, blocks: blocks)
        info.features = (info.features ?? []) + [ServerHolders.feature]
        info.pty_holders = ServerPtyHoldersDTO(enabled: true, holder_blocks: blocks, direct_blocks: 0, terminals_survive_restart: true)
        return info
    }

    private func working() throws -> [BusyTerminalDTO] {
        try JSONDecoder().decode([BusyTerminalDTO].self, from: Data(#"[{"block_id": "b1", "name": "codex · web", "reason": "working"}]"#.utf8))
    }

    /// While the Terminal app runs it restarts the server. Fugue Agents never does so unasked, and
    /// says what the Terminal app's notice says.
    func testWhileTheTerminalAppRunsDeckOnlyShowsTheUpdate() async throws {
        let install = try makeInstall()
        let world = World()
        let watch = makeWatch(world, install: install, store: makeStore())
        world.terminalAppRunning = true
        // Without a terminal the Terminal app restarts it without a word.
        world.info = try staleInfo(install, blocks: 0)
        await watch.check()
        XCTAssertFalse(watch.showsServerBanner)
        XCTAssertTrue(world.restarts.isEmpty)

        world.info = try staleInfo(install, blocks: 3)
        world.context = ServerStopContext(blockCount: 3)
        await watch.check()
        XCTAssertEqual(DeckUpdateNotice.visible(watch), [.serverUpdate(.reopensTerminals)])
        XCTAssertTrue(world.restarts.isEmpty)
        await watch.updateServerNow()
        XCTAssertEqual(world.confirmations.map(\.purpose), [.update(terminalAppRunning: true)], "the question says that the sessions come back")
        XCTAssertEqual(world.restarts, [false])
        XCTAssertFalse(watch.showsServerBanner)
    }

    /// A restart that keeps the terminals and waits for an agent: said after a minute, whether
    /// the Terminal app or Fugue Agents is to make it.
    func testTheWaitForAnAgentIsSaidAfterAMinute() async throws {
        let install = try makeInstall()
        for terminalAppRunning in [true, false] {
            let world = World()
            let watch = makeWatch(world, install: install, store: makeStore())
            world.terminalAppRunning = terminalAppRunning
            world.info = try staleHolderInfo(install, blocks: 3)
            world.busy = try working()
            await watch.check()
            world.clock += 59
            await watch.check()
            XCTAssertFalse(watch.showsServerBanner)
            world.clock += 1
            await watch.check()
            XCTAssertEqual(DeckUpdateNotice.visible(watch), [.serverUpdate(.waitsForAgents)], "Terminal running: \(terminalAppRunning)")
            XCTAssertTrue(world.restarts.isEmpty)

            // Closed: it stays away for this update.
            watch.dismissServerBanner()
            await watch.check()
            XCTAssertFalse(watch.showsServerBanner)
        }
    }

    /// Restarted by any program: the notice goes as soon as Deck is connected to the next server,
    /// and a look that was still reading the old one does not bring it back.
    func testTheNoticeGoesOnceDeckIsConnectedToTheRestartedServer() async throws {
        let install = try makeInstall()
        let world = World()
        let store = makeStore()
        let watch = makeWatch(world, install: install, store: store)
        watch.followLocalServer()
        world.terminalAppRunning = true
        world.info = try staleHolderInfo(install, blocks: 3)
        world.busy = try working()
        await watch.check()
        world.clock += 60
        await watch.check()
        XCTAssertTrue(watch.showsServerBanner)

        let executable = try XCTUnwrap(FugueInstall.installedServer(in: install.app)?.executable)
        let restarted = ServerInfoDTO(block_count: 3, features: [ServerInfoDTO.buildIdentityFeature], build: "778", revision: "bbbb",
                                      executable: executable)
        world.duringFetch = {
            world.duringFetch = nil
            world.info = restarted
            store.onLocalServerConnected?()
        }
        await watch.check()
        for _ in 0..<50 where watch.showsServerBanner { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertFalse(watch.showsServerBanner)
        XCTAssertEqual(DeckUpdateNotice.visible(watch), [])
        XCTAssertTrue(world.restarts.isEmpty)
    }

    func testACurrentForeignOrSilentServerShowsNothing() async throws {
        let install = try makeInstall()
        let world = World()
        let watch = makeWatch(world, install: install, store: makeStore())
        let executable = try XCTUnwrap(FugueInstall.installedServer(in: install.app)?.executable)
        // Current.
        world.info = ServerInfoDTO(block_count: 2, features: [ServerInfoDTO.buildIdentityFeature], build: "778", revision: "bbbb",
                                   executable: executable)
        await watch.check()
        XCTAssertFalse(watch.showsServerBanner)
        XCTAssertFalse(watch.offersServerUpdate)
        await watch.updateServerNow()
        XCTAssertTrue(world.restarts.isEmpty, "nothing waits, nothing to start")
        XCTAssertEqual(world.terminalChecks, 0, "nothing is asked about the Terminal app for a current server")
        // Another install's server (a QA build sharing the runtime directory).
        world.info = ServerInfoDTO(block_count: 0, features: [ServerInfoDTO.buildIdentityFeature], build: "790", revision: "cccc",
                                   executable: "/Users/me/FugueQA.app/Contents/Helpers/Fugue Server.app/Contents/MacOS/fugue-server")
        await watch.check()
        XCTAssertFalse(watch.showsServerBanner)
        XCTAssertFalse(watch.offersServerUpdate)
        // No server answers.
        world.info = try staleInfo(install, blocks: 2)
        await watch.check()
        XCTAssertTrue(watch.showsServerBanner)
        XCTAssertTrue(watch.offersServerUpdate)
        world.info = nil
        await watch.check()
        XCTAssertFalse(watch.showsServerBanner)
        XCTAssertFalse(watch.offersServerUpdate)
        XCTAssertTrue(world.restarts.isEmpty)
    }

    func testAClosedServerBannerStaysAwayUntilAnotherUpdate() async throws {
        let install = try makeInstall()
        let world = World()
        let watch = makeWatch(world, install: install, store: makeStore())
        world.info = try staleInfo(install, blocks: 2)
        await watch.check()
        XCTAssertTrue(watch.showsServerBanner)
        watch.dismissServerBanner()
        XCTAssertFalse(watch.showsServerBanner)
        await watch.check()
        XCTAssertFalse(watch.showsServerBanner)
        // Another update replaces the install again.
        try writeInfo(["CFBundleVersion": "779", "FugueServerRevision": "cccc"],
                      to: install.app.appendingPathComponent(FugueInstall.helperRelativePath))
        await watch.check()
        XCTAssertEqual(watch.serverUpdate?.installed.revision, "cccc")
    }

    func testAFailedUpdateKeepsTheBannerAndSaysWhy() async throws {
        let install = try makeInstall()
        let store = makeStore()
        let world = World()
        let watch = makeWatch(world, install: install, store: store)
        world.info = try staleInfo(install, blocks: 0)
        world.outcome = .notNeeded
        await watch.check()
        await watch.check()
        XCTAssertTrue(watch.showsServerBanner)
        world.outcome = .failed("Fugue Server did not start again.")
        await watch.updateServerNow()
        XCTAssertTrue(watch.showsServerBanner)
        XCTAssertEqual(store.toastMessage, "Fugue Server 更新失败：Fugue Server did not start again.")
    }

    // MARK: The app menu

    /// Offered as long as the server is behind the install, whatever the notice does, and gone
    /// while the update runs: as `InstallCatchUpController.offersServerUpdate` in the Terminal.
    func testTheMenuOffersTheServersUpdateWhileItWaits() async throws {
        let install = try makeInstall()
        let world = World()
        let watch = makeWatch(world, install: install, store: makeStore())
        XCTAssertFalse(watch.offersServerUpdate, "nothing is known yet")
        // Waiting for an agent mid-turn, not said yet.
        world.info = try staleHolderInfo(install, blocks: 3)
        world.busy = try working()
        await watch.check()
        XCTAssertFalse(watch.showsServerBanner)
        XCTAssertTrue(watch.offersServerUpdate)
        // Said, and the notice closed.
        world.info = try staleInfo(install, blocks: 2)
        world.context = ServerStopContext(blockCount: 2)
        await watch.check()
        XCTAssertTrue(watch.showsServerBanner && watch.offersServerUpdate)
        watch.dismissServerBanner()
        await watch.check()
        XCTAssertFalse(watch.showsServerBanner)
        XCTAssertTrue(watch.offersServerUpdate)

        // Chosen: the notice's own update, question and all. Answered with Cancel, it stays.
        world.confirmAnswer = false
        await watch.updateServerNow()
        XCTAssertEqual(world.confirmations.map(\.purpose), [.update(terminalAppRunning: false)])
        XCTAssertTrue(world.restarts.isEmpty)
        XCTAssertTrue(watch.offersServerUpdate)
        world.confirmAnswer = true
        await watch.updateServerNow()
        XCTAssertEqual(world.restarts, [false])
        XCTAssertFalse(watch.offersServerUpdate)
    }

    /// Restarted by Deck without asking: not offered meanwhile, a second restart would meet the first.
    func testTheMenuDoesNotOfferTheUpdateDeckMakesOnItsOwn() async throws {
        let install = try makeInstall()
        let world = World()
        let watch = makeWatch(world, install: install, store: makeStore())
        world.info = try staleInfo(install, blocks: 0)
        world.outcome = .notNeeded
        await watch.check()
        XCTAssertEqual(world.restarts, [true])
        XCTAssertFalse(watch.offersServerUpdate)
        // Still behind on the next look.
        await watch.check()
        XCTAssertTrue(watch.offersServerUpdate)
    }

    /// One item while the update waits, none otherwise, however often that changes.
    func testTheMenuItemComesAndGoesWithTheUpdate() async throws {
        guard #available(macOS 14.4, *) else { throw XCTSkip("NSHostingMenu needs macOS 14.4") }
        let install = try makeInstall()
        let world = World()
        let watch = makeWatch(world, install: install, store: makeStore())
        func titles() -> [String] {
            NSHostingMenu(rootView: DeckServerUpdateMenuItem(watch: watch)).items.map(\.title)
        }
        XCTAssertEqual(titles(), [])
        for _ in 0..<2 {
            world.info = try staleInfo(install, blocks: 2)
            await watch.check()
            XCTAssertEqual(titles(), [DeckServerUpdateMenuItem.title])
            world.info = nil
            await watch.check()
            XCTAssertEqual(titles(), [])
        }
    }

    /// The Terminal's app menu and Fugue Agents' both have the item, under the same name.
    func testBothAppMenusHaveTheServersUpdate() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
        func source(_ path: String) throws -> String { try String(contentsOf: sources.appendingPathComponent(path), encoding: .utf8) }
        let english = "Update Fugue Server…"
        XCTAssertTrue(try source("Fugue/AppMenuController.swift").contains("item(\"\(english)\", #selector(AppDelegate.updateFugueServer(_:)))"))
        let deck = try source("FugueDeck/FugueDeckApp.swift").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        XCTAssertTrue(deck.contains("CommandGroup(after: .appInfo) { DeckServerUpdateMenuItem(watch: controller.installWatch)"))
        let strings = try XCTUnwrap(NSDictionary(contentsOf: sources.appendingPathComponent("Fugue/Localization/zh-Hans.lproj/Localizable.strings")))
        XCTAssertEqual(strings[english] as? String, DeckServerUpdateMenuItem.title)
    }

    // MARK: The notice

    /// Deck's own nearest the window's edge, the server's behind it, as in the Terminal.
    func testDecksOwnUpdateAndTheServersAreShownTogether() async throws {
        let install = try makeInstall()
        let world = World()
        let watch = makeWatch(world, install: install, store: makeStore())
        XCTAssertEqual(DeckUpdateNotice.visible(watch), [])
        world.bundle = (RunningBuild(running: "777", onDisk: "778"), true)
        world.info = try staleInfo(install, blocks: 2)
        await watch.check()
        await watch.check()
        XCTAssertTrue(watch.showsAppBanner && watch.showsServerBanner)
        XCTAssertEqual(DeckUpdateNotice.visible(watch), [.appReplaced, .serverUpdate(.closesTerminals)])
        watch.dismissAppBanner()
        XCTAssertEqual(DeckUpdateNotice.visible(watch), [.serverUpdate(.closesTerminals)])
        watch.dismissServerBanner()
        XCTAssertEqual(DeckUpdateNotice.visible(watch), [])
    }

    // MARK: How the banners look

    // MARK: Where the notice stands

    func testTheNoticeFollowsTheTerminalsNotificationPosition() {
        XCTAssertEqual(DeckNoticePosition(stored: nil), .bottomRight, "the Terminal's default")
        XCTAssertEqual(DeckNoticePosition(stored: Data("{".utf8)), .bottomRight)
        for position in DeckNoticePosition.allCases {
            let stored = Data(#"{"format":"fugue-notifications-v1","position":"\#(position.rawValue)","playSounds":true}"#.utf8)
            XCTAssertEqual(DeckNoticePosition(stored: stored), position)
        }
        let window = CGRect(x: 0, y: 0, width: 1200, height: 800), size = CGSize(width: 340, height: 50)
        func origin(_ position: DeckNoticePosition) -> CGPoint { position.frames(of: [size], in: window)[0].origin }
        XCTAssertEqual(origin(.bottomRight), CGPoint(x: 848, y: 738))
        XCTAssertEqual(origin(.bottomLeft), CGPoint(x: 12, y: 738))
        XCTAssertEqual(origin(.topRight), CGPoint(x: 848, y: 60))
        XCTAssertEqual(origin(.topCenter), CGPoint(x: 430, y: 60))
    }

    /// The Terminal's are 12 points from the window's edges (60 from its top), whatever is under them.
    func testNoticesOfAnyWidthStandInTheSamePlace() {
        let window = CGRect(x: 0, y: 0, width: 1290, height: 800)
        for position in DeckNoticePosition.allCases {
            for width in [CGFloat(290), 340, 440] {
                let frame = position.frames(of: [CGSize(width: width, height: 50)], in: window)[0]
                XCTAssertEqual(position.isTop ? frame.minY : window.maxY - frame.maxY, position.isTop ? 60 : 12, "\(position)")
            }
        }
    }

    /// The first is at the edge and the next behind it; without the first, the next is where it was.
    func testTwoNoticesStandOneBehindTheOther() {
        let window = CGRect(x: 0, y: 0, width: 1200, height: 800)
        let app = CGSize(width: 320, height: 50), server = CGSize(width: 440, height: 54)
        let bottom = DeckNoticePosition.bottomRight.frames(of: [app, server], in: window)
        XCTAssertEqual(bottom, [CGRect(x: 868, y: 738, width: 320, height: 50), CGRect(x: 748, y: 676, width: 440, height: 54)])
        XCTAssertEqual(DeckNoticePosition.bottomRight.frames(of: [server], in: window)[0].maxY, bottom[0].maxY)
        XCTAssertEqual(DeckNoticePosition.topLeft.frames(of: [app, server], in: window).map(\.origin),
                       [CGPoint(x: 12, y: 60), CGPoint(x: 12, y: 118)])
        XCTAssertEqual(DeckNoticePosition.bottomRight.frames(of: [], in: window), [])
    }

    private static let everyNotice: [DeckUpdateNotice] = [.appReplaced, .serverUpdate(.waitsForAgents), .serverUpdate(.keepsTerminals),
                                                          .serverUpdate(.reopensTerminals), .serverUpdate(.closesTerminals), .restartingServer]

    /// With `FUGUE_DECK_RENDER_DIR` set, saves the main window with each notice, light and dark,
    /// drawn off screen. A visual check, skipped otherwise.
    func testRenderTheBanners() async throws {
        guard let dir = ProcessInfo.processInfo.environment["FUGUE_DECK_RENDER_DIR"] else { throw XCTSkip("FUGUE_DECK_RENDER_DIR not set") }
        NSApplication.shared.setActivationPolicy(.accessory)
        let install = try makeInstall()
        let store = DeckStore(autoStart: false)
        store.loadDemoShowcase()
        store.selectThread(hostID: DeckHostConfig.localMac.id, sessionID: "s-fugue", windowID: "w1")
        for server in [false, true] {
            let world = World()
            if server { world.info = try staleInfo(install, blocks: 2) } else { world.bundle = (RunningBuild(running: "777", onDisk: "778"), true) }
            let watch = makeWatch(world, install: install, store: store)
            await watch.check()
            await watch.check()
            XCTAssertFalse(DeckUpdateNotice.visible(watch).isEmpty)
            for dark in [false, true] {
                store.isDarkMode = dark
                let palette = DeckPalette.forDark(dark)
                let root = DeckRootView(store: store, palette: palette, onNewThread: { _, _, _ in }, onAddRemoteHost: {})
                    .deckUpdateNotices(watch, palette: palette)
                try render(root, size: NSSize(width: 1300, height: 800), dark: dark,
                           to: URL(fileURLWithPath: dir).appendingPathComponent("update-\(server ? "server" : "app")-\(dark ? "dark" : "light").png"))
            }
        }
        // Without the side panel the composer is under that corner: the notices stand over it.
        do {
            let world = World()
            world.bundle = (RunningBuild(running: "777", onDisk: "778"), true)
            world.info = try staleInfo(install, blocks: 2)
            let watch = makeWatch(world, install: install, store: store)
            await watch.check()
            await watch.check()
            store.isDarkMode = false
            store.inspectorVisible = false
            let root = DeckRootView(store: store, palette: .forDark(false), onNewThread: { _, _, _ in }, onAddRemoteHost: {})
                .deckUpdateNotices(watch, palette: .forDark(false))
            try render(root, size: NSSize(width: 1300, height: 800), dark: false,
                       to: URL(fileURLWithPath: dir).appendingPathComponent("update-both-over-composer.png"))
            // The one at the edge closed on screen: the other falls into its place.
            try render(root, size: NSSize(width: 1300, height: 800), dark: false,
                       to: URL(fileURLWithPath: dir).appendingPathComponent("update-after-closing-one.png"),
                       meanwhile: { watch.dismissAppBanner() })
        }
        for dark in [false, true] {
            let palette = DeckPalette.forDark(dark)
            let notices = Self.everyNotice
            let list = VStack(spacing: 16) {
                ForEach(notices.indices, id: \.self) { DeckUpdateBanner(notice: notices[$0], palette: palette, onAction: {}, onClose: {}) }
            }
            try render(list.frame(width: 600, height: 480).background(palette.canvasBg), size: NSSize(width: 600, height: 480), dark: dark,
                       to: URL(fileURLWithPath: dir).appendingPathComponent("update-notices-\(dark ? "dark" : "light").png"))
        }
    }

    private func render(_ view: some View, size: NSSize, dark: Bool, to file: URL, meanwhile: (() -> Void)? = nil) throws {
        let hosting = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30000, y: -30000), size: size), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = hosting
        window.orderFrontRegardless()
        defer { window.orderOut(nil); window.contentView = nil }
        func wait() {
            let until = Date().addingTimeInterval(1.0)
            while Date() < until { RunLoop.main.run(until: Date().addingTimeInterval(0.02)); hosting.layoutSubtreeIfNeeded() }
        }
        wait()
        if let meanwhile { meanwhile(); wait() }
        let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: file)
    }
}
