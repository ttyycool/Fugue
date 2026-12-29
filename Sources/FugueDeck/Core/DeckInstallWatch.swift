import AppKit
import Foundation
import FugueServerSettingsKit
import Observation

// Deck after an update of the install it ships in (`Fugue.app`): Sparkle replaces the whole
// bundle while Deck and fugue-server keep running the code they started with. Deck finds out on
// a slow timer and catches up by itself where nothing is lost, and says so where the user has a
// say (`FugueServerSettingsKit`'s `InstallFreshness` and `InstallCatchUp` hold what it shares
// with the menu bar helper).

/// What only this Deck process holds and a relaunch would lose. Conversations are read from the
/// server and the agents' records, the selected tab is remembered (`lastSelectedThreadKey`), and
/// what an agent's own input box holds stays in its terminal: none of that counts. Composer
/// drafts are kept in memory only, so they do.
struct DeckUnsentWork: Equatable {
    /// Composers with typed text, attached files, pasted images, quotes or a picked agent
    /// switch that were not sent.
    var composing = 0
    /// Prompts, answers and settings on their way to an agent.
    var inFlight = 0
    /// Questions and approvals an agent waits for in Deck, and Deck's own open dialogs.
    var awaitingAnswer = 0

    var isEmpty: Bool { composing == 0 && inFlight == 0 && awaitingAnswer == 0 }
}

extension DeckStore {
    /// Read on the install watch's timer only: nothing observes it.
    var unsentWork: DeckUnsentWork {
        var work = DeckUnsentWork()
        var composers = Set<String>()
        for (key, text) in draftsByThread where !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { composers.insert(key) }
        for (key, chips) in contextChipsByThread where !chips.isEmpty { composers.insert(key) }
        for (key, quotes) in quotesByThread where !quotes.isEmpty { composers.insert(key) }
        for (key, text) in sideQuestionDrafts where !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { composers.insert(key) }
        work.composing = composers.count + (pendingAgentSwitch == nil ? 0 : 1)

        // A prompt waiting behind the agent's step ("排队中") is in the agent's queue: sent.
        let typing = pendingPromptsByThread.values.reduce(0) { $0 + $1.filter { !DeckPendingPrompt.isQueuedTurnID($0.id) }.count }
        work.inFlight = typing + heldPromptIDs.count + promptEditsInFlight.count + answeringClaudeQuestionIDs.count
            + pendingTerminalSettingsByThread.count + terminalSettingsApplyTasks.count + agentRestartingInTab.count
            + (outgoingPrompt == nil ? 0 : 1) + (launchingPendingTabID == nil ? 0 : 1) + (folderCheckInFlight ? 1 : 0)
            + (switchingPermissionModeThreadKey == nil ? 0 : 1)
            // A side chat is the server's: it is there again after a restart.
            + sideQuestionsByThread.values.reduce(0) { $0 + $1.filter { $0.isChat ? $0.sending != nil : $0.state == .asking }.count }

        work.awaitingAnswer = pendingApprovalByThread.count + pendingUserInputByThread.count + claudeQuestionDrafts.count
            + (folderSheet == nil ? 0 : 1) + (editingRemoteHost == nil ? 0 : 1) + (terminalAppMissingForReveal == nil ? 0 : 1)
        return work
    }
}

enum DeckSelfReopen {
    /// Given to a Deck that reopened itself while the user was in another app: it does not come
    /// forward at launch.
    static let backgroundArgument = "--reopened-in-background"

    static var launchedInBackground: Bool { CommandLine.arguments.contains(backgroundArgument) }

    /// Whether Deck reopens itself without being asked now that an update replaced its bundle:
    /// only behind the user's back in the literal sense. Deck is not the app in front, holds
    /// nothing unsent and shows no dialog. Otherwise the banner's "立即重新打开" is the way.
    static func reopensOnItsOwn(replaced: Bool, deckIsActive: Bool, unsent: DeckUnsentWork, dialogOpen: Bool) -> Bool {
        replaced && !deckIsActive && unsent.isEmpty && !dialogOpen
    }

    /// The Deck to open in place of the one at `bundle`: the embedded Deck of the same install
    /// (`Fugue.app/Contents/Applications/Fugue Agents.app`), which after an update is the new
    /// build at the same path. Nil for a Deck outside an install (`swift run`, a bare build).
    static func target(for bundle: URL) -> URL? {
        guard let app = DeckLocalServer.containingFugueApp(of: bundle) else { return nil }
        return FugueInstall.deckApp(in: app)
    }

    /// The arguments the reopened Deck gets: the ones this Deck was started with, and whether it
    /// stays behind.
    static func arguments(from argv: [String], inBackground: Bool) -> [String] {
        argv.dropFirst().filter { $0 != backgroundArgument } + (inBackground ? [backgroundArgument] : [])
    }

    /// The command that opens `deck` once this process has quit, without this process's
    /// `FUGUE_*` environment (`AppRelaunch`).
    static func command(deck: URL, argv: [String] = CommandLine.arguments, inBackground: Bool, pid: pid_t = getpid(),
                        environment: [String: String] = ProcessInfo.processInfo.environment) -> AppRelaunch {
        AppRelaunch.command(bundle: deck, arguments: arguments(from: argv, inBackground: inBackground), waitingFor: pid,
                            activate: !inBackground, environment: environment)
    }
}

/// Watches the install for Deck: its own bundle, and this Mac's server against the install's.
///
/// Its state is read by the update notice (`DeckUpdateBanners`) and the app menu's item
/// (`DeckServerUpdateMenuItem`) alone, never by the conversation: a change here redraws one small
/// view. It looks every 30 seconds.
@MainActor
@Observable
final class DeckInstallWatch {
    /// A server update the user is told about.
    struct ServerUpdate: Equatable {
        var running: ServerBuildIdentity
        var installed: ServerBuildIdentity
        var restart: Restart

        /// What becomes of the server's terminals when it restarts.
        enum Restart: Equatable {
            /// They keep running, and it restarts by itself once no agent is mid-turn.
            case waitsForAgents
            /// They keep running (PTY holders).
            case keepsTerminals
            /// They close, and the Terminal app, which runs, brings its sessions back.
            case reopensTerminals
            /// They close.
            case closesTerminals
        }
    }

    /// An update replaced Deck's bundle: the build on disk. The banner offers to reopen.
    private(set) var appUpdatedTo: String?
    /// This Mac's server is behind the install and restarting it ends terminals, or its restart
    /// has waited for agents mid-turn for `serverWaitNoticeDelay` (or it was already restarted
    /// once for this install without asking and is still behind).
    private(set) var serverUpdate: ServerUpdate?
    /// This Mac's server is behind the install, whether or not a notice says so (closed, or not
    /// due yet). Not while Deck restarts it without asking.
    private var serverIsStale = false
    /// The user's update is under way: from the click, through its question, to the end.
    private(set) var updatingServer = false
    /// The server is being restarted as the user asked: the question, if any, was answered.
    private(set) var restartingServer = false
    /// The user closed the app's banner: it stays away until Deck is reopened.
    private(set) var appBannerDismissed = false
    /// The installed revision whose banner the user closed: it stays away until another update.
    @ObservationIgnored private var dismissedServerRevision: String?

    static let interval: TimeInterval = 30
    /// How long a restart that waits for agents mid-turn waits before the notice says so, as the
    /// Terminal's `InstallCatchUpController.serverWaitNoticeDelay`.
    static let serverWaitNoticeDelay: TimeInterval = 60

    /// Everything the watch reads and does outside itself, so tests give their own.
    struct Environment {
        /// The Fugue.app Deck is embedded in; nil outside an install (nothing is watched).
        var install: URL?
        var deckBundle: URL
        var server: LocalFugueServer
        var readBundle: () -> (build: RunningBuild?, executablePresent: Bool)
        var fetchInfo: (LocalFugueServer) async -> ServerInfoDTO?
        var terminalAppRunning: (URL) -> Bool
        var deckIsActive: () -> Bool
        var dialogOpen: () -> Bool
        var stopContext: (LocalFugueServer) async -> ServerStopContext
        var confirm: (ServerStopConfirmation.Purpose, [BusyTerminalDTO]) -> Bool
        var updateServer: (LocalFugueServer, URL, _ onlyWithoutTerminals: Bool) async -> ServerRestart.Outcome
        /// `server.busy_terminals`; nil when it could not be read.
        var busyTerminals: (LocalFugueServer) async -> [BusyTerminalDTO]? = { _ in nil }
        /// Starts the command that reopens Deck; true when it was started (Deck then quits).
        var reopen: (AppRelaunch) -> Bool
        var quit: () -> Void
        var now: () -> Date = { Date() }
        /// Where the Terminal shows its notices, as set now.
        var noticePosition: () -> DeckNoticePosition = { .standard }

        @MainActor
        static func live() -> Environment {
            let bundle = Bundle.main.bundleURL
            let install = DeckLocalServer.containingFugueApp(of: bundle)
            let terminal = install.flatMap(FugueInstall.terminalBundleIdentifier(of:)) ?? "local.fugue.terminal"
            return Environment(
                install: install,
                deckBundle: bundle,
                server: DeckLocalServer.localServer,
                readBundle: { ReplacedBundleWatch.reading() },
                fetchInfo: { await $0.fetchInfo() },
                terminalAppRunning: { FugueInstall.terminalAppIsRunning(of: $0) },
                deckIsActive: { NSApplication.shared.isActive },
                dialogOpen: {
                    NSApp.modalWindow != nil || NSApp.windows.contains { $0.attachedSheet != nil } || DeckSettingsWindow.shared.isOpen
                },
                stopContext: { await $0.stopContext() },
                confirm: { ServerStopConfirmation.ask($0, busy: $1) },
                updateServer: { await ServerRestart.update($0, toInstall: $1, onlyWithoutTerminals: $2) },
                busyTerminals: { await $0.busyTerminals() },
                reopen: { $0.spawn() },
                quit: { NSApp.terminate(nil) },
                noticePosition: { DeckNoticePosition.current(terminal: terminal) })
        }
    }

    @ObservationIgnored let environment: Environment
    @ObservationIgnored private weak var store: DeckStore?
    @ObservationIgnored private var bundleWatch = ReplacedBundleWatch()
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var silentRestartsTried: Set<String> = []
    @ObservationIgnored private var checking = false
    @ObservationIgnored private var checkingServer = false
    @ObservationIgnored private var serverCheckWanted = false
    /// Counts the servers Deck connected to: what was read from an earlier one says nothing.
    @ObservationIgnored private var serverGeneration = 0
    /// Since when, and for which installed revision, the restart has waited for agents.
    @ObservationIgnored private var serverWait: (revision: String, since: Date)?

    init(store: DeckStore?, environment: Environment) {
        self.store = store
        self.environment = environment
    }

    /// Whether the banners show (a dismissed one stays away: the app's until Deck is reopened,
    /// the server's until another update arrives).
    var showsAppBanner: Bool { appUpdatedTo != nil && !appBannerDismissed }
    var showsServerBanner: Bool { serverUpdate != nil }
    /// The app menu offers the server's update while it waits, also after the notice was closed,
    /// as the Terminal's does (`InstallCatchUpController.offersServerUpdate`).
    var offersServerUpdate: Bool { serverIsStale && !updatingServer }

    /// Starts looking, in a Deck that runs from an install. Not for a store of a test or the
    /// demo, and not under XCTest.
    func start() {
        guard timer == nil, environment.install != nil, NSClassFromString("XCTestCase") == nil,
              let store, store.localControlDirectory == nil, !store.isDemoShowcase else { return }
        followLocalServer()
        timer = Timer.scheduledTimer(withTimeInterval: Self.interval, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.check() }
        }
    }

    /// Looks at the server as soon as Deck is connected to it (again), whoever restarted it: the
    /// notice of an update it now runs goes at once, not at the next look.
    func followLocalServer() {
        store?.onLocalServerConnected = { [weak self] in
            guard let self else { return }
            self.serverGeneration += 1
            Task { await self.checkServer() }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    /// One look at the bundle and the server. Writes its state only when it changes.
    func check() async {
        guard !checking else { return }
        checking = true
        defer { checking = false }
        if checkOwnBundle() { return }
        await checkServer()
    }

    // MARK: Deck's own bundle

    /// True when Deck is on its way out (the reopen was started).
    @discardableResult
    private func checkOwnBundle() -> Bool {
        let reading = environment.readBundle()
        bundleWatch.note(reading.build, executablePresent: reading.executablePresent)
        if appUpdatedTo != bundleWatch.replacedBy { appUpdatedTo = bundleWatch.replacedBy }
        guard DeckSelfReopen.reopensOnItsOwn(replaced: bundleWatch.isReplaced, deckIsActive: environment.deckIsActive(),
                                             unsent: store?.unsentWork ?? DeckUnsentWork(), dialogOpen: environment.dialogOpen()),
              !updatingServer else { return false }
        return reopen(inBackground: true)
    }

    /// The banner's "立即重新打开": the new Deck comes forward in this one's place. Not while this
    /// one restarts the server: it would quit with the server stopped.
    func reopenNow() {
        guard !updatingServer else { return }
        reopen(inBackground: false)
    }

    @discardableResult
    private func reopen(inBackground: Bool) -> Bool {
        guard let deck = DeckSelfReopen.target(for: environment.deckBundle) else { return false }
        guard environment.reopen(DeckSelfReopen.command(deck: deck, inBackground: inBackground)) else { return false }
        NSLog("FugueDeck: reopening after an update (build %@)", bundleWatch.replacedBy ?? "?")
        stop()
        environment.quit()
        return true
    }

    func dismissAppBanner() {
        appBannerDismissed = true
    }

    // MARK: This Mac's server

    private func checkServer() async {
        // One look at a time; one asked for meanwhile follows it.
        serverCheckWanted = true
        guard !checkingServer else { return }
        checkingServer = true
        defer { checkingServer = false }
        while serverCheckWanted {
            serverCheckWanted = false
            await lookAtServer()
        }
    }

    private func lookAtServer() async {
        guard let app = environment.install, !updatingServer else { return }
        let generation = serverGeneration
        guard let info = await environment.fetchInfo(environment.server) else {
            if serverUpdate != nil { serverUpdate = nil }
            noteServer(stale: false)
            return
        }
        let freshness = info.freshness(against: app)
        var tried = false
        if case .stale(_, let installed) = freshness { tried = silentRestartsTried.contains(installed.revision ?? "") }
        // A server that keeps its terminals waits while an agent is mid-turn (asked again at the
        // next look, every 30 s, when it could not be read).
        var midTurn: Int?
        if freshness.isStale, info.terminalsSurviveRestart, info.block_count != 0 {
            midTurn = ServerHolders.agentsMidTurn(await environment.busyTerminals(environment.server))
        }
        // Another server answers by now, or the notice's update began: this reading is of the past.
        guard generation == serverGeneration, !updatingServer else { return }
        if !freshness.isStale { serverWait = nil }
        let terminalAppRunning = freshness.isStale && environment.terminalAppRunning(app)
        let action = ServerCatchUp.action(for: .deck, freshness: freshness, blockCount: info.block_count,
                                          terminalAppRunning: terminalAppRunning, silentRestartTried: tried,
                                          terminalsSurviveRestart: info.terminalsSurviveRestart, agentsMidTurn: midTurn)
        noteServer(stale: freshness.isStale && action != .restartSilently)
        switch action {
        case .restartSilently:
            if serverUpdate != nil { serverUpdate = nil }
            guard case .stale(_, let installed) = freshness else { return }
            silentRestartsTried.insert(installed.revision ?? "")
            // Its tabs stay listed while the server restarts keeping its terminals.
            if info.terminalsSurviveRestart { store?.localServerIsRestartingKeepingTerminals() }
            // Reads the server once more right before stopping it: nothing stops if a terminal
            // was opened (unless its terminals survive the restart and no agent is mid-turn) or
            // the helper restarted it first.
            let outcome = await environment.updateServer(environment.server, app, true)
            NSLog("FugueDeck: server update nobody was asked about: %@", String(describing: outcome))
            // An agent started a turn just then: tried again at a later look, still without a word.
            if case .waitsForAgents = outcome { silentRestartsTried.remove(installed.revision ?? "") }
            if outcome.replacedServer { await store?.reconnectLocalServerNow() }
        case .offer(let running, let installed, let terminalAppRunning):
            show(ServerUpdate(running: running, installed: installed, restart: info.terminalsSurviveRestart ? .keepsTerminals
                : terminalAppRunning ? .reopensTerminals : .closesTerminals))
        case .waiting(let running, let installed):
            let revision = installed.revision ?? ""
            let now = environment.now()
            let since = serverWait?.revision == revision ? serverWait?.since ?? now : now
            serverWait = (revision, since)
            let due = now.timeIntervalSince(since) >= Self.serverWaitNoticeDelay
            show(due ? ServerUpdate(running: running, installed: installed, restart: .waitsForAgents) : nil)
        case .nothing, .foreign:
            if serverUpdate != nil { serverUpdate = nil }
        }
    }

    private func noteServer(stale: Bool) {
        if serverIsStale != stale { serverIsStale = stale }
    }

    private func show(_ update: ServerUpdate?) {
        let shown = update?.installed.revision == dismissedServerRevision ? nil : update
        if serverUpdate != shown { serverUpdate = shown }
    }

    func dismissServerBanner() {
        dismissedServerRevision = serverUpdate?.installed.revision
        serverUpdate = nil
    }

    /// The banner's "立即重启" and the app menu's "更新 Fugue Server…": says what the restart ends
    /// (the terminals, naming the busy agents), and on a yes restarts the server on the install's
    /// binary and connects Deck to it again. A server whose terminals survive the restart (PTY
    /// holders) keeps them running: nothing is asked, and the tabs stay.
    func updateServerNow() async {
        guard let app = environment.install, offersServerUpdate else { return }
        updatingServer = true
        defer { updatingServer = false }
        let context = await environment.stopContext(environment.server)
        let purpose = ServerStopConfirmation.Purpose.update(terminalAppRunning: environment.terminalAppRunning(app))
        if ServerStopConfirmation.needed(purpose, context: context) {
            guard environment.confirm(purpose, context.busy) else { return }
        }
        if context.terminalsSurviveRestart { store?.localServerIsRestartingKeepingTerminals() }
        restartingServer = true
        defer { restartingServer = false }
        let outcome = await environment.updateServer(environment.server, app, false)
        switch outcome {
        case .restarted, .restartedKeepingTerminals, .notNeeded:
            serverUpdate = nil
            noteServer(stale: false)
            await store?.reconnectLocalServerNow()
        case .hasTerminals, .waitsForAgents:
            break
        case .failed(let reason):
            store?.showToast("Fugue Server 更新失败：\(reason)", seconds: 5)
            // Whatever state it is in, Deck looks for it again.
            await store?.reconnectLocalServerNow()
        }
    }
}
