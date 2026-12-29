import AppKit
import Combine
import CTerminal
import Foundation
import FugueCodingAgents

/// Settings › Terminal › Restore on Launch: what was open when Fugue quit, reopened at the next launch.
/// Terminal processes cannot outlive Fugue, so a restored pane is a new shell in the same folder;
/// a coding agent's conversation is reopened with the agent's own resume command.
/// The snapshot is saved at quit and, while Fugue runs, by `SessionAutosave`, so a crash, Force Quit
/// or power loss reopens the last saved state.
enum SessionRestore {
    static let enabledKey = "restoreSessionsOnLaunch"
    static let snapshotKey = "sessionRestoreSnapshot"
    static let oneShotUpdateRestoreKey = "sessionRestoreOneShotForUpdate"
    /// Restores in a row that were followed neither by a quit nor by `confirmationDelay` of running.
    static let unconfirmedRestoresKey = "sessionRestoreUnconfirmedRestores"
    /// A snapshot is given up after this many restores in a row ended without a quit: if reopening it
    /// is what brings Fugue down, the next launch starts clean instead of trying forever.
    static let maximumUnconfirmedRestores = 2
    /// How long a run lasts after a restore before the restore counts as having worked.
    static let confirmationDelay: TimeInterval = 60

    static func isEnabled(_ defaults: UserDefaults) -> Bool { defaults.bool(forKey: enabledKey) }

    static func setEnabled(_ enabled: Bool, defaults: UserDefaults) {
        defaults.set(enabled, forKey: enabledKey)
        if !enabled && !hasOneShotUpdateRestore(defaults) { defaults.removeObject(forKey: snapshotKey) }
    }

    /// Marks that the upcoming relaunch is an app update so sessions are saved and restored once
    /// even when "Restore sessions on launch" is normally turned off.
    static func markOneShotUpdateRestore(_ defaults: UserDefaults) {
        defaults.set(true, forKey: oneShotUpdateRestoreKey)
    }

    static func hasOneShotUpdateRestore(_ defaults: UserDefaults) -> Bool {
        defaults.bool(forKey: oneShotUpdateRestoreKey)
    }

    static func consumeOneShotUpdateRestore(_ defaults: UserDefaults) -> Bool {
        guard defaults.bool(forKey: oneShotUpdateRestoreKey) else { return false }
        defaults.removeObject(forKey: oneShotUpdateRestoreKey)
        return true
    }

    static func shouldSaveOnShutdown(_ defaults: UserDefaults) -> Bool {
        isEnabled(defaults) || hasOneShotUpdateRestore(defaults)
    }

    static func save(_ snapshot: SessionRestoreSnapshot, to defaults: UserDefaults) {
        guard !snapshot.windows.isEmpty, let data = try? JSONEncoder().encode(snapshot) else {
            defaults.removeObject(forKey: snapshotKey)
            return
        }
        defaults.set(data, forKey: snapshotKey)
    }

    /// The saved snapshot, left in place.
    static func saved(in defaults: UserDefaults) -> SessionRestoreSnapshot? {
        defaults.data(forKey: snapshotKey).flatMap(decoded)
    }

    private static func decoded(_ data: Data) -> SessionRestoreSnapshot? {
        guard let snapshot = try? JSONDecoder().decode(SessionRestoreSnapshot.self, from: data),
              snapshot.format == SessionRestoreSnapshot.currentFormat else { return nil }
        return snapshot.decidingUncheckedAgents()
    }

    /// Reads and forgets the saved snapshot, so a restore that fails is not retried on every launch:
    /// a crash while it is being reopened leaves nothing saved. Once it has been reopened the app saves
    /// again, and a snapshot whose restores keep ending without a quit is given up (`maximumUnconfirmedRestores`).
    static func take(from defaults: UserDefaults) -> SessionRestoreSnapshot? {
        guard let data = defaults.data(forKey: snapshotKey) else { return nil }
        defaults.removeObject(forKey: snapshotKey)
        let unconfirmed = defaults.integer(forKey: unconfirmedRestoresKey)
        guard unconfirmed < maximumUnconfirmedRestores else {
            defaults.removeObject(forKey: unconfirmedRestoresKey)
            return nil
        }
        guard let snapshot = decoded(data) else { return nil }
        defaults.set(unconfirmed + 1, forKey: unconfirmedRestoresKey)
        return snapshot
    }

    /// The snapshot a launch reopens: with the setting on, or once after an update relaunch. The update
    /// flag is spent by the launch it was set for, also when the setting is on anyway; left set, it
    /// restored once more after the setting was later turned off.
    static func takeForLaunch(from defaults: UserDefaults) -> SessionRestoreSnapshot? {
        let afterUpdate = consumeOneShotUpdateRestore(defaults)
        guard isEnabled(defaults) || afterUpdate else { return nil }
        return take(from: defaults)
    }

    /// The run that restored quit normally or has lasted `confirmationDelay`: its restore worked.
    static func confirmRestore(_ defaults: UserDefaults) {
        if defaults.object(forKey: unconfirmedRestoresKey) != nil { defaults.removeObject(forKey: unconfirmedRestoresKey) }
    }
}

/// Keeps the saved snapshot current while Fugue runs: shortly after tabs, splits or sessions change,
/// and on a slow timer for what changes without them (folders, agent conversations, window frames).
/// Building a snapshot asks the kernel about every pane's processes on the main thread, measured at
/// about 0.3 to 2 ms a pane, so it is debounced and never runs on a short interval.
final class SessionAutosave {
    /// Quiet time after the last structural change before saving.
    var debounce: TimeInterval = 2
    /// The slow timer's period.
    var interval: TimeInterval = 60
    var save: () -> Void = {}
    private var pending: Timer?
    private var periodic: Timer?
    private var observed: [ObjectIdentifier: (model: () -> WorkspaceModel?, changes: [AnyCancellable])] = [:]

    var isRunning: Bool { periodic != nil }
    var hasPendingSave: Bool { pending != nil }

    func start() {
        guard periodic == nil else { return }
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in self?.save() }
        timer.tolerance = interval / 6
        RunLoop.main.add(timer, forMode: .common)
        periodic = timer
    }

    func stop() {
        pending?.invalidate(); pending = nil
        periodic?.invalidate(); periodic = nil
        observed = [:]
    }

    /// Saves `debounce` after the session's tabs or panes were last added, closed or moved, or after a
    /// coding agent left a pane's foreground; focus and split ratios wait for the slow timer. Sessions
    /// that closed are dropped.
    ///
    /// An agent's leaving is saved at once because a save made after this Mac's server went away keeps
    /// what the last save recorded for its panes (`AppDelegate.keepingAgentsOfPanesWhoseServerWentAway`):
    /// an agent the user ended must be recorded as ended by then.
    func observe(_ model: WorkspaceModel) {
        observed = observed.filter { $0.value.model()?.isClosed == false }
        let structure = model.$tabs.map { $0.map { [$0.id] + $0.paneIDs } }.removeDuplicates().dropFirst()
        let sessionOrder = model.sessionStore.$sessions.map { $0.map(\.controlID) }.removeDuplicates().dropFirst()
        let defaultRoute = model.$feishuDefaultRoute.removeDuplicates().dropFirst()
        let agentLeft = model.$tabs
            .map { [weak model] tabs -> AnyPublisher<Void, Never> in
                let panes = tabs.flatMap(\.paneIDs).compactMap { model?.panes[$0] }
                return Publishers.MergeMany(panes.map { pane in
                    pane.$programName.map { CodingAgent.detect(programName: $0) != nil }
                        .removeDuplicates().dropFirst().filter { !$0 }.map { _ in () }
                }).eraseToAnyPublisher()
            }
            .switchToLatest()
        observed[ObjectIdentifier(model)] = ({ [weak model] in model }, [
            structure.sink { [weak self] _ in self?.schedule() },
            sessionOrder.sink { [weak self] _ in self?.schedule() },
            defaultRoute.sink { [weak self] _ in self?.schedule() },
            agentLeft.sink { [weak self] in self?.schedule() },
        ])
        schedule()
    }

    func schedule() {
        guard periodic != nil else { return }
        pending?.invalidate()
        let timer = Timer(timeInterval: debounce, repeats: false) { [weak self] _ in
            self?.pending = nil
            self?.save()
        }
        RunLoop.main.add(timer, forMode: .common)
        pending = timer
    }
}

struct SessionRestoreSnapshot: Codable, Equatable {
    static let currentFormat = "fugue-session-restore-v1"

    /// Panes of the run that saved this snapshot whose agent conversation the next launch resumes.
    var resumedAgentPaneIDs: Set<UUID> {
        func collect(_ layout: Layout, into ids: inout Set<UUID>) {
            switch layout {
            case .pane(let pane):
                if pane.agent != nil, let id = pane.previousPaneID { ids.insert(id) }
            case .split(_, _, let first, let second):
                collect(first, into: &ids)
                collect(second, into: &ids)
            }
        }
        var ids = Set<UUID>()
        for window in windows {
            for session in window.sessions {
                for tab in session.tabs {
                    collect(tab.layout, into: &ids)
                    tab.floating.forEach { collect($0.layout, into: &ids) }
                }
            }
        }
        return ids
    }
    /// The snapshot with every pane's record passed through `transform`.
    func mappingPanes(_ transform: (Pane) -> Pane) -> SessionRestoreSnapshot {
        func map(_ layout: Layout) -> Layout {
            switch layout {
            case .pane(let pane):
                return .pane(transform(pane))
            case .split(let axis, let ratio, let first, let second):
                return .split(axis: axis, ratio: ratio, first: map(first), second: map(second))
            }
        }
        var copy = self
        for w in copy.windows.indices {
            for s in copy.windows[w].sessions.indices {
                for t in copy.windows[w].sessions[s].tabs.indices {
                    copy.windows[w].sessions[s].tabs[t].layout = map(copy.windows[w].sessions[s].tabs[t].layout)
                    for f in copy.windows[w].sessions[s].tabs[t].floating.indices {
                        copy.windows[w].sessions[s].tabs[t].floating[f].layout =
                            map(copy.windows[w].sessions[s].tabs[t].floating[f].layout)
                    }
                }
            }
        }
        return copy
    }
    /// The snapshot with each pane in `panes` given the agent, and its title, that `previous` saved for
    /// it, found by the pane's id or else by the pane it was restored from (`restoredFrom`). Their
    /// server went away and took their programs with it, so the last save made while the agents ran
    /// knows them better than a look at the dead processes. A pane `previous` lacks keeps its record,
    /// and so does one that has an agent already: its agent was found running (a server that said it
    /// is stopping has not ended it yet), or it is still reopening the one it was restored with.
    func keepingAgents(of panes: Set<UUID>, restoredFrom: [UUID: UUID], from previous: SessionRestoreSnapshot?) -> SessionRestoreSnapshot {
        guard let previous, !panes.isEmpty else { return self }
        var saved: [UUID: Pane] = [:]
        _ = previous.mappingPanes { pane in
            if let id = pane.previousPaneID { saved[id] = pane }
            return pane
        }
        return mappingPanes { pane in
            guard pane.agent == nil, let id = pane.previousPaneID, panes.contains(id),
                  let earlier = saved[id] ?? restoredFrom[id].flatMap({ saved[$0] }) else { return pane }
            var kept = pane
            kept.agent = earlier.agent
            kept.restoredTitle = earlier.restoredTitle
            return kept
        }
    }
    var format = currentFormat
    /// Back to front, so the window that was frontmost opens last and ends up in front.
    var windows: [Window]

    struct Window: Codable, Equatable {
        var frame: Frame?
        var sessions: [Session]
        var activeSession: Int
        /// A mirror window (a pulled-out tab's): the index in `windows` of the window whose
        /// sessions it shows, saved before it. It saves no sessions of its own, so its sessions
        /// are not restored twice; `activeSession` and `mirrorSelectedTabs` index that window's.
        /// Builds without mirror windows skip a window without sessions.
        var mirrorOf: Int? = nil
        /// Per session of the mirrored window, the tab this window showed in it.
        var mirrorSelectedTabs: [Int]? = nil
    }

    struct Session: Codable, Equatable {
        var name: String
        var cwd: String
        var tabs: [Tab]
        var selectedTab: Int
        var feishuDefaultRoute: FeishuGroupDefaultRoute? = nil
        /// True when the tabs were saved with their Feishu routes (`Tab.feishuRoute`): the
        /// routes fugue-server kept for them (`feishu_routes.v1`). A tab without one then had
        /// none; without this the tabs' routes are not known.
        var feishuRoutesRecorded: Bool? = nil
        /// Previous session UUID from before quit so fugue-server can rebind session-level
        /// references (e.g. the dedicated scheduled-tasks workspace) across restarts.
        var previousSessionID: UUID? = nil

        init(
            name: String,
            cwd: String,
            tabs: [Tab],
            selectedTab: Int,
            feishuDefaultRoute: FeishuGroupDefaultRoute? = nil,
            feishuRoutesRecorded: Bool? = nil,
            previousSessionID: UUID? = nil
        ) {
            self.name = name
            self.cwd = cwd
            self.tabs = tabs
            self.selectedTab = selectedTab
            self.feishuDefaultRoute = feishuDefaultRoute
            self.feishuRoutesRecorded = feishuRoutesRecorded
            self.previousSessionID = previousSessionID
        }

        private enum CodingKeys: String, CodingKey {
            case name, cwd, tabs, selectedTab, feishuDefaultRoute, feishuRoutesRecorded, previousSessionID
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            name = try c.decode(String.self, forKey: .name)
            cwd = try c.decode(String.self, forKey: .cwd)
            tabs = try c.decode([Tab].self, forKey: .tabs)
            selectedTab = try c.decode(Int.self, forKey: .selectedTab)
            feishuDefaultRoute = try c.decodeIfPresent(FeishuGroupDefaultRoute.self, forKey: .feishuDefaultRoute)
            feishuRoutesRecorded = try c.decodeIfPresent(Bool.self, forKey: .feishuRoutesRecorded)
            previousSessionID = try c.decodeIfPresent(UUID.self, forKey: .previousSessionID)
        }
    }

    struct Tab: Codable, Equatable {
        var label: String?
        var layout: Layout
        var floating: [Floating]
        /// Index of the focused pane among the tab's panes: tiled first, then each floating layer.
        var focusedPane: Int
        /// True when `label` was automatically set as a `new · <workspace>` clear placeholder.
        var isClearPlaceholder: Bool? = nil
        /// The Feishu group the tab's topics opened in, as fugue-server kept it
        /// (`feishu_routes.v1`). The server's terminals get new ids when it restarts, so the
        /// restore hands the route back with the tab.
        var feishuRoute: FeishuGroupDefaultRoute? = nil

        init(
            label: String?,
            layout: Layout,
            floating: [Floating],
            focusedPane: Int,
            isClearPlaceholder: Bool? = nil,
            feishuRoute: FeishuGroupDefaultRoute? = nil
        ) {
            self.label = label
            self.layout = layout
            self.floating = floating
            self.focusedPane = focusedPane
            self.isClearPlaceholder = isClearPlaceholder
            self.feishuRoute = feishuRoute
        }

        private enum CodingKeys: String, CodingKey {
            case label, layout, floating, focusedPane, isClearPlaceholder, feishuRoute
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            label = try c.decodeIfPresent(String.self, forKey: .label)
            layout = try c.decode(Layout.self, forKey: .layout)
            floating = try c.decode([Floating].self, forKey: .floating)
            focusedPane = try c.decode(Int.self, forKey: .focusedPane)
            isClearPlaceholder = try c.decodeIfPresent(Bool.self, forKey: .isClearPlaceholder)
            feishuRoute = try c.decodeIfPresent(FeishuGroupDefaultRoute.self, forKey: .feishuRoute)
        }
    }

    struct Floating: Codable, Equatable {
        var layout: Layout
        /// Fraction of the floating canvas, as `FloatingPaneGroup.unitFrame` keeps it.
        var frame: Frame
        var minimized: Bool
    }

    indirect enum Layout: Codable, Equatable {
        case pane(Pane)
        case split(axis: SplitAxis, ratio: Double, first: Layout, second: Layout)

        var paneCount: Int {
            switch self {
            case .pane: return 1
            case .split(_, _, let first, let second): return first.paneCount + second.paneCount
            }
        }
    }

    struct Pane: Codable, Equatable {
        var cwd: String
        var label: String?
        var agent: Agent?
        /// Previous pane UUID from before quit so FeishuBridge can re-attach its prior topic binding.
        var previousPaneID: UUID? = nil
        /// Last meaningful dynamic title before quit for a resumed coding agent, shown immediately
        /// on restore while the background agent boots or before it re-emits/resolves its live title.
        var restoredTitle: String? = nil
        /// Last coding agent kind (`CodingAgent.rawValue`) observed in this pane even when no
        /// resumable session ID existed yet, so Feishu group relaunch keeps the same agent.
        var lastAgent: String? = nil
        /// Interactive coding agent actively running in the foreground with no persisted session ID
        /// yet (brand-new conversation or post-`/clear`), so restart relaunches the fresh CLI with
        /// its preserved flags instead of dropping to an empty shell.
        var freshAgent: FreshAgent? = nil
        /// The registered command (`agent.commands.*`) `agent` or `freshAgent` ran on: the server
        /// starts it with that again, or says why not. Their `manualResume` is true then, for a
        /// server or a version of the app that knows nothing of commands.
        var agentCommandID: String? = nil
    }

    struct FreshAgent: Codable, Equatable {
        /// `CodingAgent.rawValue`.
        var agent: String
        /// True when the running agent process was launched with permission-bypass ("YOLO") flags.
        var skipPermissions: Bool? = nil
        /// Sanitized reusable CLI launch flags captured from the running agent process.
        var arguments: [String]? = nil
        /// True when the agent was started with its own launcher or settings: it is only shown
        /// how to start it again (`Agent.manualResume`).
        var manualResume: Bool? = nil
        /// `Agent.setupUnknown`.
        var setupUnknown: Bool? = nil

        fileprivate enum CodingKeys: String, CodingKey {
            case agent, skipPermissions, arguments, manualResume, setupUnknown
        }

        var launchCommand: String? {
            guard let line = CodingAgent(rawValue: agent)?.freshLaunchCommand(
                arguments: arguments ?? [],
                skipPermissions: skipPermissions == true
            ) else { return nil }
            return manualResume == true
                ? SessionRestoreSnapshot.manualResumeHint(agent: agent, sessionID: nil, setupUnknown: setupUnknown == true) : line
        }
    }

    struct Agent: Codable, Equatable {
        /// `CodingAgent.rawValue`.
        var agent: String
        var sessionID: String
        /// True when the running agent process was launched with permission-bypass ("YOLO") flags.
        var skipPermissions: Bool? = nil
        /// Sanitized reusable CLI launch flags captured from the running agent process
        /// (e.g. `--model`, `--effort`, `-c`, `--permission-mode`, `--add-dir`, `--dangerously-skip-permissions`).
        var arguments: [String]? = nil
        /// True when Claude Code was started by a launcher of its own, or with account, backend or
        /// config variables a new terminal would not give it, and when Codex or TRAE has a folder of
        /// its own (`SessionRestoreSnapshot.Pane.manualResume`): reopened another way it could run
        /// under another account or backend, so its terminal is only shown how to reopen it. Else
        /// false or, for Claude Code, nil: reopened as usual. Nil for Codex and TRAE: saved by a
        /// version that did not look (`decidingUncheckedAgents`).
        var manualResume: Bool? = nil
        /// `manualResume` because nobody knows what it was started with.
        var setupUnknown: Bool? = nil

        fileprivate enum CodingKeys: String, CodingKey {
            case agent, sessionID, skipPermissions, arguments, manualResume, setupUnknown
        }

        var sessionIdentityKey: String { "\(agent):\(sessionID)" }
        var resumeCommand: String? { resumeCommand(initialPrompt: nil) }

        /// The resume command with `initialPrompt` as the reopened conversation's next message;
        /// for a conversation reopened only by hand, the line that says how (no prompt).
        func resumeCommand(initialPrompt: String?, promptFilePath: String? = nil) -> String? {
            guard let line = CodingAgent(rawValue: agent)?.resumeCommand(
                sessionID: sessionID,
                arguments: arguments ?? [],
                skipPermissions: skipPermissions == true,
                initialPrompt: initialPrompt,
                promptFilePath: promptFilePath
            ) else { return nil }
            // `resumeCommand` took only an ID that is safe to show.
            return manualResume == true
                ? SessionRestoreSnapshot.manualResumeHint(agent: agent, sessionID: sessionID, setupUnknown: setupUnknown == true) : line
        }
    }

    /// What a terminal is given instead of an agent reopened only by hand (`Agent.manualResume`):
    /// a line that prints how to reopen it and starts nothing.
    static func manualResumeHint(agent raw: String, sessionID: String?, setupUnknown: Bool = false) -> String {
        let agent = CodingAgent(rawValue: raw)
        let name = agent?.label ?? raw
        let text: String
        switch (sessionID.map { agent?.resumeArguments(sessionID: $0) ?? $0 }, setupUnknown) {
        case (let resume?, false):
            text = L(format: "Fugue: this %@ conversation was started with its own launcher or settings, so it is not reopened by itself. Reopen it the way you started it, adding %@", name, resume)
        case (let resume?, true):
            text = L(format: "Fugue: it is not known which account or settings this %@ conversation was started with, so it is not reopened by itself. Reopen it the way you started it, adding %@", name, resume)
        case (nil, false):
            text = L(format: "Fugue: this %@ session was started with its own launcher or settings, so it is not started again by itself. Start it the way you started it.", name)
        case (nil, true):
            text = L(format: "Fugue: it is not known which account or settings this %@ session was started with, so it is not started again by itself. Start it the way you started it.", name)
        }
        return "echo " + CodingAgent.shellQuoted(text)
    }

    /// Codex and TRAE as a version saved them that did not look at their folder (`manualResume`
    /// nil): a conversation in the usual folder is reopened as before. One that is not there, and an
    /// agent that had none yet, may have been on another account: they are left to reopen by hand.
    func decidingUncheckedAgents(
        usualFolderHas: (CodingAgent, String) -> Bool = AgentConfigFolder.usualHas
    ) -> SessionRestoreSnapshot {
        mappingPanes { pane in
            var pane = pane
            if let saved = pane.agent, saved.manualResume == nil, let agent = CodingAgent(rawValue: saved.agent), agent.keepsAccountInFolder {
                let known = usualFolderHas(agent, saved.sessionID)
                pane.agent?.manualResume = !known
                pane.agent?.setupUnknown = known ? nil : true
            }
            if let saved = pane.freshAgent, saved.manualResume == nil, CodingAgent(rawValue: saved.agent)?.keepsAccountInFolder == true {
                pane.freshAgent?.manualResume = true
                pane.freshAgent?.setupUnknown = true
            }
            return pane
        }
    }

    struct Frame: Codable, Equatable {
        var x, y, width, height: Double
        init(_ rect: NSRect) { x = rect.origin.x; y = rect.origin.y; width = rect.width; height = rect.height }
        var rect: NSRect { NSRect(x: x, y: y, width: width, height: height) }
    }
}

// Snapshots saved by 3af2e3a/0365e77 named how Claude Code was started (`program`, its own
// `configDirectory`) to start it that way again; such a conversation is now reopened only by hand.
// The old keys are read, never written.
private enum StartedItsOwnWayKeys: String, CodingKey, CaseIterable {
    case program, configDirectory
}

private func decodeManualResume(_ decoder: Decoder, saved: Bool?) throws -> Bool? {
    let old = try decoder.container(keyedBy: StartedItsOwnWayKeys.self)
    let startedItsOwnWay = StartedItsOwnWayKeys.allCases.contains {
        old.contains($0) && (try? old.decodeNil(forKey: $0)) == false
    }
    return startedItsOwnWay ? true : saved
}

extension SessionRestoreSnapshot.Agent {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            agent: try c.decode(String.self, forKey: .agent),
            sessionID: try c.decode(String.self, forKey: .sessionID),
            skipPermissions: try c.decodeIfPresent(Bool.self, forKey: .skipPermissions),
            arguments: try c.decodeIfPresent([String].self, forKey: .arguments),
            manualResume: try decodeManualResume(decoder, saved: c.decodeIfPresent(Bool.self, forKey: .manualResume)),
            setupUnknown: try c.decodeIfPresent(Bool.self, forKey: .setupUnknown)
        )
    }
}

extension SessionRestoreSnapshot.FreshAgent {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            agent: try c.decode(String.self, forKey: .agent),
            skipPermissions: try c.decodeIfPresent(Bool.self, forKey: .skipPermissions),
            arguments: try c.decodeIfPresent([String].self, forKey: .arguments),
            manualResume: try decodeManualResume(decoder, saved: c.decodeIfPresent(Bool.self, forKey: .manualResume)),
            setupUnknown: try c.decodeIfPresent(Bool.self, forKey: .setupUnknown)
        )
    }
}

// MARK: - Capture

extension SessionRestoreSnapshot.Pane {
    struct ProcessArgvEntry {
        let pid: Int32
        let execPath: String
        let argv: [String]
    }

    private final class ProcessArgvCollector {
        var pid: Int32 = 0
        var entries: [ProcessArgvEntry] = []
    }

    private static let resumableAgents: [CodingAgent] = [.claude, .codex, .traex, .agy, .cursor]

    /// Snapshots `(pid, execPath, argv)` for every process in `(pid, foregroundGroup)` in a single
    /// walk of the group so session fallback, resume-arg extraction, and permission-bypass detection
    /// reuse one snapshot instead of 5+ redundant `KERN_PROCARGS2` / `proc_listpids` scans.
    static func snapshotProcessGroupArgv(pid: Int32, foregroundGroup: Int32) -> [ProcessArgvEntry] {
        guard pid > 0 || foregroundGroup > 0 else { return [] }
        let collector = ProcessArgvCollector()
        _ = tc_process_group_foreach_pid(pid, foregroundGroup, { candidate, rawCtx in
            guard let rawCtx else { return true }
            Unmanaged<ProcessArgvCollector>.fromOpaque(rawCtx).takeUnretainedValue().pid = candidate
            // Group 0: `candidate` alone.
            _ = tc_process_group_foreach_argv(candidate, 0, { execPtr, argc, argvPtr, rawCtx in
                guard let rawCtx, let argvPtr, argc > 0 else { return false }
                let box = Unmanaged<ProcessArgvCollector>.fromOpaque(rawCtx).takeUnretainedValue()
                let execPath = execPtr.map { String(cString: $0) } ?? ""
                var argv: [String] = []
                argv.reserveCapacity(Int(argc))
                for index in 0..<Int(argc) {
                    if let argPtr = argvPtr[index] {
                        argv.append(String(cString: argPtr))
                    }
                }
                box.entries.append(ProcessArgvEntry(pid: box.pid, execPath: execPath, argv: argv))
                return false
            }, rawCtx)
            return false
        }, Unmanaged.passUnretained(collector).toOpaque())
        return collector.entries
    }

    /// `true` when the pane's `agent` may be reopened only by hand; nil otherwise, as a snapshot
    /// reads without it. A Claude Code started by a launcher of its own
    /// (`CodingAgent.startedByOwnLauncher`, any of its processes: a wrapper that does not exec and
    /// the Claude Code it starts both count), or one the server says a new terminal would start
    /// with another account, backend or config folder (`serverSaysByHand`, from
    /// `agent.resume_by_hand`: it compares with the login shell, so variables the user's profile
    /// sets reopen as usual). No answer from the server counts as no.
    ///
    /// Codex and TRAE keep their account and conversations in one folder. Always true or false
    /// for them: as the server says, else true when their processes have another folder than the
    /// usual one (`ownFolder`), or when that cannot be told and `sessionID` is not in the usual one.
    static func manualResume(
        of agent: CodingAgent,
        in entries: [ProcessArgvEntry],
        sessionID: String? = nil,
        serverSaysByHand: () -> Bool? = { nil },
        ownFolder: (CodingAgent, [Int32]) -> Bool? = { AgentConfigFolder.isOwn(of: $0, pids: $1) },
        usualFolderHas: (CodingAgent, String) -> Bool = AgentConfigFolder.usualHas
    ) -> Bool? {
        if agent.keepsAccountInFolder {
            return serverSaysByHand() ?? ownFolder(agent, entries.map(\.pid)) ?? !(sessionID.map { usualFolderHas(agent, $0) } ?? false)
        }
        // Antigravity's folder is in its options, which the server reads.
        if agent == .agy { return serverSaysByHand() == true ? true : nil }
        guard agent == .claude else { return nil }
        if entries.contains(where: { agent.startedByOwnLauncher(execPath: $0.execPath, argv: $0.argv) }) { return true }
        return serverSaysByHand() == true ? true : nil
    }

    /// Whether the running `agent` was started with an account, backend or config folder of its
    /// own, for whoever would start it again once it has exited; nil when that cannot be told.
    /// Always no for an agent of which nothing is known of how it chooses them.
    static func ownSetup(
        of agent: CodingAgent,
        in entries: [ProcessArgvEntry],
        serverSaysByHand: () -> Bool? = { nil },
        ownFolder: (CodingAgent, [Int32]) -> Bool? = { AgentConfigFolder.isOwn(of: $0, pids: $1) }
    ) -> Bool? {
        if agent.keepsAccountInFolder { return serverSaysByHand() ?? ownFolder(agent, entries.map(\.pid)) }
        if agent == .agy { return serverSaysByHand() ?? false }
        guard agent == .claude else { return false }
        return entries.contains(where: { agent.startedByOwnLauncher(execPath: $0.execPath, argv: $0.argv) }) ? true : serverSaysByHand()
    }

    private static func locateSessionFromSnapshot(
        programName: String,
        entries: [ProcessArgvEntry]
    ) -> (agent: CodingAgent, sessionID: String)? {
        guard !entries.isEmpty else { return nil }
        var candidates: [CodingAgent] = []
        if let detected = CodingAgent.detect(programName: programName), resumableAgents.contains(detected) {
            candidates.append(detected)
        }
        for agent in resumableAgents where !candidates.contains(agent) {
            candidates.append(agent)
        }
        for entry in entries {
            for agent in candidates {
                guard let cliArgs = agent.extractCLIArguments(execPath: entry.execPath, argv: entry.argv),
                      let sessionID = CodingAgent.extractSessionID(fromCLIArguments: cliArgs, for: agent) else {
                    continue
                }
                return (agent, sessionID)
            }
        }
        return nil
    }

    /// What `capture` reads from the pane itself. Taking it needs the main thread and is quick; the
    /// rest (`resolve`) reads the agent's session files and asks the kernel about its processes,
    /// which can take seconds on a busy machine and needs no pane.
    struct Probe {
        var paneID: UUID
        var program: String
        var pid: Int32
        var foregroundGroup: Int32
        var directory: String
        var label: String?
        var agentStillBeingRestored: SessionRestoreSnapshot.Agent?
        /// The pane's title, when it is one a resumed agent could be shown with (`restoredTitle`).
        var restorableTitle: String?
        /// A relaunched agent without a session that has not come to the foreground yet.
        var freshAgentStillBeingRestored: SessionRestoreSnapshot.FreshAgent?
        /// The apps of the pane's status reports that are not idle, to tell which agent ran last.
        var reportingApps: [String] = []
        /// The agent kind the pane was restored with (`lastAgent`).
        var restoredAgentKind: String?
        /// Whether a session named only by the program's `argv` may be taken (not after `/clear`).
        var argvFallback = TerminalPane.ArgvSessionFallback()
        /// The pane, to give it the session `resolve` saw (`recordObserved`); used on the main thread only.
        weak var pane: TerminalPane?
        /// The server's `agent.resume_by_hand` for the pane's block and this agent (`manualResume`);
        /// nil without a server that answers it.
        var resumeByHand: (CodingAgent) -> Bool? = { _ in nil }
        /// The id of the registered command the pane's agent runs on, as its server tells it.
        var registeredCommand: () -> String? = { nil }
        /// The command the pane was reopened with, for the agent still being restored.
        var commandStillBeingRestored: String?

        /// The record before `resolve` has looked for an agent: the folder and label only.
        var unresolved: SessionRestoreSnapshot.Pane {
            .init(cwd: directory, label: label, agent: nil, previousPaneID: paneID)
        }
    }

    static func probe(_ pane: TerminalPane) -> Probe {
        let live = pane.liveForegroundProcessAndDirectoryForCapture()
        // Not reopened, and the tab still says so: the next launch tries again.
        let failed = pane.agentCommand.flatMap { $0.failed ? $0 : nil }
        return Probe(
            paneID: pane.id,
            program: live.program,
            pid: live.pid,
            foregroundGroup: live.foregroundGroup,
            directory: live.directory,
            label: pane.label,
            agentStillBeingRestored: failed?.savedAgent ?? pane.agentStillBeingRestored(shellInForeground: live.shellInForeground),
            restorableTitle: pane.titleIsReported || pane.hasRestoredTitleSeed ? pane.title : nil,
            freshAgentStillBeingRestored: failed?.savedFreshAgent ?? pane.freshAgentStillBeingRestored,
            reportingApps: pane.statuses.values.filter { $0.state != 0 }.map(\.app),
            restoredAgentKind: pane.restoredAgentKind,
            argvFallback: pane.argvSessionFallback,
            pane: pane,
            resumeByHand: pane.serverResumeByHandQuery(),
            registeredCommand: pane.serverRegisteredCommandQuery(),
            commandStillBeingRestored: failed?.id ?? pane.restoredAgentCommandID
        )
    }

    private static func captureFreshForegroundAgent(
        programName: String,
        entries: [ProcessArgvEntry],
        serverSaysByHand: (CodingAgent) -> Bool? = { _ in nil }
    ) -> SessionRestoreSnapshot.FreshAgent? {
        var matchedAgent: CodingAgent?
        var matchedCLIArgs: [String]?
        for entry in entries {
            for candidate in resumableAgents {
                if let cliArgs = candidate.extractCLIArguments(execPath: entry.execPath, argv: entry.argv) {
                    matchedAgent = candidate
                    matchedCLIArgs = cliArgs
                    break
                }
            }
            if matchedAgent != nil { break }
        }
        if matchedAgent == nil,
           let detected = CodingAgent.detect(programName: programName),
           resumableAgents.contains(detected) {
            matchedAgent = detected
        }
        guard let foundAgent = matchedAgent else { return nil }
        if let cliArgs = matchedCLIArgs,
           !CodingAgent.isInteractiveFreshLaunchArguments(cliArgs, for: foundAgent) {
            return nil
        }
        let args = matchedCLIArgs.map { CodingAgent.sanitizeResumeArguments($0, for: foundAgent) } ?? []
        var bypass = CodingAgent.containsPermissionBypassArgument(args, for: foundAgent)
        if !bypass {
            for entry in entries where entry.argv.count > 1 {
                if CodingAgent.containsPermissionBypassArgument(Array(entry.argv.dropFirst()), for: foundAgent) {
                    bypass = true
                    break
                }
            }
        }
        let fresh = SessionRestoreSnapshot.FreshAgent(
            agent: foundAgent.rawValue,
            skipPermissions: bypass ? true : nil,
            arguments: args.isEmpty ? nil : args,
            manualResume: manualResume(of: foundAgent, in: entries, serverSaysByHand: { serverSaysByHand(foundAgent) })
        )
        return fresh.launchCommand == nil ? nil : fresh
    }

    /// The pane's folder and, when a coding agent runs in it, the conversation to resume. The agent's
    /// process must still be running: its session is found from the process (with an `argv` fallback
    /// if the agent is still loading a large transcript or waiting on a startup prompt).
    static func capture(_ pane: TerminalPane) -> Self {
        let resolved = resolveObserving(probe(pane))
        resolved.observed?.record(on: pane)
        return resolved.pane
    }

    /// The live session `resolve` found for a pane's foreground program, for the pane to keep
    /// (`TerminalPane.recordObservedLiveSession`): a program that has moved on from the
    /// conversation in its `argv` is never resumed with that one.
    struct ObservedSession {
        var agent: CodingAgent
        var sessionID: String
        var processGroupKey: Int32?

        func record(on pane: TerminalPane) {
            pane.recordObservedLiveSession(agent: agent, sessionID: sessionID, processGroupKey: processGroupKey)
        }
    }

    /// The slow half of `capture`; safe on any thread.
    static func resolve(_ probe: Probe) -> Self {
        resolveObserving(probe).pane
    }

    /// `resolve`, with the live session it found for the caller to record on the main thread.
    static func resolveObserving(_ probe: Probe) -> (pane: Self, observed: ObservedSession?) {
        var observed: ObservedSession?
        let pane = resolve(probe, observed: &observed)
        return (pane, observed)
    }

    private static func resolve(_ probe: Probe, observed: inout ObservedSession?) -> Self {
        let program = probe.program
        let pid = probe.pid
        let pgrp = probe.foregroundGroup
        var argvSnapshot: [ProcessArgvEntry]?
        func processArgvSnapshot() -> [ProcessArgvEntry] {
            if let existing = argvSnapshot { return existing }
            let captured = snapshotProcessGroupArgv(pid: pid, foregroundGroup: pgrp)
            argvSnapshot = captured
            return captured
        }

        let pgKey = TerminalPane.foregroundProcessGroupKey(pid: pid, foregroundGroup: pgrp)
        let resolved: (agent: CodingAgent, sessionID: String)?
        if let loc = AgentRegistry.locateSession(programName: program, pid: pid, foregroundGroup: pgrp) {
            observed = ObservedSession(agent: loc.agent, sessionID: loc.sessionID, processGroupKey: pgKey)
            resolved = (loc.agent, loc.sessionID)
        } else if let candidate = locateSessionFromSnapshot(programName: program, entries: processArgvSnapshot()),
                  !probe.argvFallback.suppresses(
                      agent: candidate.agent,
                      sessionID: candidate.sessionID,
                      processGroupKey: pgKey
                  ) {
            resolved = candidate
        } else {
            resolved = nil
        }
        let liveAgent = resolved
            .map { found -> SessionRestoreSnapshot.Agent in
                let entries = processArgvSnapshot()
                var args: [String] = []
                for entry in entries {
                    if let cliArgs = found.agent.extractCLIArguments(execPath: entry.execPath, argv: entry.argv) {
                        args = CodingAgent.sanitizeResumeArguments(cliArgs, for: found.agent)
                        break
                    }
                }
                var bypass = CodingAgent.containsPermissionBypassArgument(args, for: found.agent)
                if !bypass {
                    for entry in entries where entry.argv.count > 1 {
                        if CodingAgent.containsPermissionBypassArgument(Array(entry.argv.dropFirst()), for: found.agent) {
                            bypass = true
                            break
                        }
                    }
                }
                return SessionRestoreSnapshot.Agent(
                    agent: found.agent.rawValue,
                    sessionID: found.sessionID,
                    skipPermissions: bypass ? true : nil,
                    arguments: args.isEmpty ? nil : args,
                    manualResume: manualResume(of: found.agent, in: entries, sessionID: found.sessionID,
                                               serverSaysByHand: { probe.resumeByHand(found.agent) })
                )
            }
            .flatMap { $0.resumeCommand == nil ? nil : $0 }
        var agent = liveAgent ?? probe.agentStillBeingRestored
        var freshAgent: SessionRestoreSnapshot.FreshAgent?
        var runsNow = liveAgent != nil
        if agent == nil {
            let liveFresh = captureFreshForegroundAgent(
                programName: program,
                entries: processArgvSnapshot(),
                serverSaysByHand: probe.resumeByHand
            )
            freshAgent = liveFresh ?? probe.freshAgentStillBeingRestored
            runsNow = liveFresh != nil
        } else {
            freshAgent = nil
        }
        let agentCommandID = agent == nil && freshAgent == nil ? nil
            : runsNow ? probe.registeredCommand() : probe.commandStillBeingRestored
        if agentCommandID != nil {
            agent?.manualResume = true
            freshAgent?.manualResume = true
        }
        let lastAgentKind: String? = {
            if let agent { return agent.agent }
            if let freshAgent { return freshAgent.agent }
            if let detected = CodingAgent.detect(programName: program) {
                return detected.rawValue
            }
            for entry in processArgvSnapshot() {
                for candidate in CodingAgent.allCases {
                    if candidate.extractCLIArguments(execPath: entry.execPath, argv: entry.argv) != nil {
                        return candidate.rawValue
                    }
                }
            }
            for app in probe.reportingApps {
                if let detected = CodingAgent.detect(programName: app) ?? CodingAgent.detect(text: app) {
                    return detected.rawValue
                }
            }
            return probe.restoredAgentKind
        }()
        let restoredTitle: String?
        if let agent, let codingAgent = CodingAgent(rawValue: agent.agent), let title = probe.restorableTitle {
            restoredTitle = TerminalAgentTitleCoordinator.restorableAgentTitle(title, for: codingAgent)
        } else {
            restoredTitle = nil
        }
        return Self(
            cwd: probe.directory,
            label: probe.label,
            agent: agent,
            previousPaneID: probe.paneID,
            restoredTitle: restoredTitle,
            lastAgent: lastAgentKind,
            freshAgent: freshAgent,
            agentCommandID: agentCommandID
        )
    }
}

extension TerminalPane {
    /// The conversation this pane was reopened with, while the pane has not been used since and
    /// nothing shows the restored agent ended. A save finds no conversation running before the shell
    /// has typed the resume command, before the agent's process is up (slow shell startup, a macOS
    /// TCC dialog), while the agent is up but has not yet written what names its conversation, and
    /// once a stopping server has ended it; without this such a save drops the conversation the pane
    /// exists to reopen. On 2026-12-17 Fugue was quit 14 s after restoring on a Mac just rebooted, and
    /// every agent still starting was saved as a plain shell. The agent ended by itself only when it
    /// was seen running and its shell has the terminal again (`shellInForeground`, read live).
    fileprivate func agentStillBeingRestored(shellInForeground: Bool) -> SessionRestoreSnapshot.Agent? {
        guard restoredOnLaunch, let agent = restoredAgent, agent.sessionIdentityKey == restoredAgentSessionKey,
              agent.resumeCommand != nil else { return nil }
        if hasObservedRestoredAgentRunning, !hasPendingFirstPromptInput, shellInForeground { return nil }
        return agent
    }

    fileprivate var freshAgentStillBeingRestored: SessionRestoreSnapshot.FreshAgent? {
        guard restoredOnLaunch, let fresh = restoredFreshAgent,
              fresh.launchCommand != nil,
              hasPendingFirstPromptInput || !hasObservedRestoredAgentRunning else { return nil }
        return fresh
    }
}

extension WorkspaceModel {
    /// This session's tabs, or nil when it has none to restore.
    /// `capture` makes each pane's record (`SessionRestoreSnapshot.Pane.capture` unless the caller
    /// resolves agents later, off the main thread).
    func sessionRestoreRecord(
        capture: (TerminalPane) -> SessionRestoreSnapshot.Pane = SessionRestoreSnapshot.Pane.capture
    ) -> SessionRestoreSnapshot.Session? {
        guard !isClosed else { return nil }
        var records: [SessionRestoreSnapshot.Tab] = []
        var selected = 0
        for tab in tabs {
            guard let record = restoreRecord(for: tab, capture: capture) else { continue }
            if tab.id == selectedTab { selected = records.count }
            records.append(record)
        }
        guard !records.isEmpty else { return nil }
        return .init(
            name: workspaceName,
            cwd: initialDirectory,
            tabs: records,
            selectedTab: selected,
            feishuDefaultRoute: feishuDefaultRoute,
            feishuRoutesRecorded: savedServerRoutes == nil ? nil : true,
            previousSessionID: controlID
        )
    }

    /// The routes fugue-server keeps for this session's terminals, when it keeps routes and
    /// this app has read them; nil otherwise (the tabs are then saved without routes).
    private var savedServerRoutes: (bridge: FeishuBridgeCoordinator, client: FugueServerClient)? {
        guard Thread.isMainThread else { return nil }
        return MainActor.assumeIsolated {
            guard let bridge = feishuBridge, let client = bridge.serverRoutesClient, serverClient === client,
                  bridge.serverTopicRoutes != nil else { return nil }
            return (bridge, client)
        }
    }

    /// The Feishu group `tab`'s topics open in on the server: its focused terminal's route, or
    /// else another of its terminals'.
    private func savedFeishuRoute(of tab: WorkspaceTab) -> FeishuGroupDefaultRoute? {
        guard let (bridge, client) = savedServerRoutes else { return nil }
        return MainActor.assumeIsolated {
            for paneID in [tab.focused] + tab.paneIDs.filter({ $0 != tab.focused }) {
                if let held = bridge.serverPaneRoute(forPane: paneID, client: client)?.route {
                    return FeishuGroupDefaultRoute(chatID: held.chatID, chatName: held.chatName, chatMode: held.chatMode)
                }
            }
            return nil
        }
    }

    private func restoreRecord(
        for tab: WorkspaceTab, capture: (TerminalPane) -> SessionRestoreSnapshot.Pane
    ) -> SessionRestoreSnapshot.Tab? {
        var order: [UUID] = []
        guard let layout = restoreRecord(for: tab.layout, order: &order, capture: capture) else { return nil }
        let floating = tab.floating.compactMap { group in
            restoreRecord(for: group.layout, order: &order, capture: capture).map {
                SessionRestoreSnapshot.Floating(layout: $0, frame: .init(group.unitFrame), minimized: group.minimized)
            }
        }
        let isClearPlaceholder: Bool? = (tab.clearPlaceholder != nil && tab.label == tab.clearPlaceholder?.label) ? true : nil
        return .init(
            label: tab.label,
            layout: layout,
            floating: floating,
            focusedPane: order.firstIndex(of: tab.focused) ?? 0,
            isClearPlaceholder: isClearPlaceholder,
            feishuRoute: savedFeishuRoute(of: tab)
        )
    }

    private func restoreRecord(
        for layout: PaneLayout, order: inout [UUID], capture: (TerminalPane) -> SessionRestoreSnapshot.Pane
    ) -> SessionRestoreSnapshot.Layout? {
        switch layout {
        case .terminal(let id):
            guard let pane = panes[id], !pane.isClosed else { return nil }
            order.append(id)
            return .pane(capture(pane))
        case .split(_, let axis, let ratio, let first, let second):
            let a = restoreRecord(for: first, order: &order, capture: capture)
            let b = restoreRecord(for: second, order: &order, capture: capture)
            if let a, let b { return .split(axis: axis, ratio: ratio, first: a, second: b) }
            return a ?? b
        }
    }
}

// MARK: - Restore

extension WorkspaceModel {
    /// Adds the record's tabs to this session, each pane a new shell in its saved folder that resumes
    /// the saved agent conversation at its first prompt. Returns how many tabs were added.
    @discardableResult
    func restore(_ record: SessionRestoreSnapshot.Session) -> Int {
        guard !isClosed else { return 0 }
        if !record.name.isEmpty { _ = try? setWorkspaceName(record.name) }
        setFeishuDefaultRoute(record.feishuDefaultRoute)
        var added = 0
        var selection: (tab: UUID, pane: TerminalPane)?
        for (index, tabRecord) in record.tabs.enumerated() {
            var made: [TerminalPane] = []
            guard let layout = restoredLayout(tabRecord.layout, made: &made), let first = made.first else { continue }
            var tab = WorkspaceTab(layout: layout, focused: first.id)
            tab.label = tabRecord.label
            let unit = NSRect(x: 0, y: 0, width: 1, height: 1)
            for floating in tabRecord.floating {
                guard let layout = restoredLayout(floating.layout, made: &made) else { continue }
                var group = FloatingPaneGroup(layout: layout, frame: floating.frame.rect, bounds: unit)
                group.unitFrame = floating.frame.rect
                group.minimized = floating.minimized
                tab.floating.append(group)
            }
            let wanted = made.indices.contains(tabRecord.focusedPane) ? made[tabRecord.focusedPane] : first
            let focused = tab.visiblePaneIDs.contains(wanted.id) ? wanted : first
            tab.focused = focused.id
            if tabRecord.isClearPlaceholder == true, let placeholderLabel = tabRecord.label {
                let clearTemplate = SessionClearTabNamingPreference.effectiveTemplate(preferencesStore.defaults)
                tab.clearPlaceholder = TabClearPlaceholder(
                    label: placeholderLabel,
                    paneID: focused.id,
                    baselinePaneTitle: focused.title,
                    previousTabLabel: nil,
                    agent: CodingAgent.detect(programName: focused.programName)
                        ?? focused.restoredAgentKind.flatMap(CodingAgent.init(rawValue:))
                        ?? SessionClearTabNaming.extractAgent(fromPlaceholderLabel: placeholderLabel, template: clearTemplate),
                    sawResetTitle: true
                )
            }
            tabs.append(tab)
            added += 1
            if selection == nil || index == record.selectedTab { selection = (tab.id, focused) }
        }
        if let selection {
            selectedTab = selection.tab
            zoomed = nil
            requestFocus(selection.pane)
        }
        return added
    }

    private func restoredLayout(_ layout: SessionRestoreSnapshot.Layout, made: inout [TerminalPane]) -> PaneLayout? {
        switch layout {
        case .pane(let record):
            var isDirectory: ObjCBool = false
            let cwd = FileManager.default.fileExists(atPath: record.cwd, isDirectory: &isDirectory) && isDirectory.boolValue
                ? record.cwd : initialDirectory
            guard let pane = createPane(cwd: cwd) else { return nil }
            prepareRestoredPane(pane, from: record)
            made.append(pane)
            return .terminal(pane.id)
        case .split(let axis, let ratio, let first, let second):
            let a = restoredLayout(first, made: &made), b = restoredLayout(second, made: &made)
            guard let a, let b else { return a ?? b }
            // Autobalanced splits go below `PaneGeometry.preferredRatios` (seven columns: 1/7).
            let clamped = ratio.isFinite ? min(0.95, max(0.05, ratio)) : 0.5
            return .split(UUID(), axis, clamped, a, b)
        }
    }

    /// Gives a new pane in the saved pane's place what that pane had: its label and title, and the
    /// agent conversation it ran, typed at its first prompt.
    private func prepareRestoredPane(_ pane: TerminalPane, from record: SessionRestoreSnapshot.Pane) {
        pane.restoredFromPaneID = record.previousPaneID
        pane.restoredAgentSessionKey = record.agent?.sessionIdentityKey
        pane.restoredAgent = record.agent
        pane.restoredFreshAgent = (record.agent == nil) ? record.freshAgent : nil
        pane.restoredAgentCommandID = record.agentCommandID
        pane.restoredAgentKind = record.lastAgent ?? record.agent?.agent ?? record.freshAgent?.agent
        pane.markRestoredOnLaunch()
        if let label = record.label { _ = try? pane.setLabel(label) }
        if let restoredTitle = record.restoredTitle,
           let agentRaw = record.agent?.agent,
           let codingAgent = CodingAgent(rawValue: agentRaw),
           record.agent?.resumeCommand != nil {
            pane.seedRestoredAgentTitle(restoredTitle, agent: codingAgent)
        }
        // On a registered command: the server checks it and types it, or a line that says why not.
        if let client = serverClient, let blockID = pane.serverBlockID,
           let params = record.registeredCommandLaunch(blockID: blockID), client.supportsAgentCommands,
           (try? client.callRaw(method: "agent.launch", params: params, timeout: 2)) != nil {
            return
        }
        // The server that runs the pane builds the line for its own machine and shell (C3), Codex
        // and TRAE attached to its app-server in the pane's folder.
        if let command = record.agent?.resumeCommand(via: agentLaunchServer, cwd: pane.cwd) {
            pane.typeAtFirstPrompt(command)
        } else if let command = record.freshAgent?.launchCommand(via: agentLaunchServer, cwd: pane.cwd) {
            // An agent that had no session yet is started again as it was started.
            pane.typeAtFirstPrompt(command)
        }
    }
}

// MARK: - Restore onto fugue-server

extension WorkspaceModel {
    /// `restore(_:)` for a session `fugue-server` hosts, attached with its first window still holding
    /// only the block the session was made with. The server makes every block: that window becomes
    /// the first tab and the others new windows, each split to its saved layout, and every pane then
    /// gets what a local restore gives it, its agent's resume command included. The server has no
    /// floating panes, so a saved floating group comes back as a tab of its own after its tab.
    /// Returns how many tabs were restored.
    @discardableResult
    func restoreOnServer(_ record: SessionRestoreSnapshot.Session) -> Int {
        guard !isClosed, let client = serverClient, client.isConnected else { return 0 }
        restoringOnServer = true
        defer { restoringOnServer = false }
        // The server was given the default with the session (`session.create`).
        setFeishuDefaultRoute(record.feishuDefaultRoute)
        let routesRecorded = record.feishuRoutesRecorded == true
        struct Plan {
            let label: String?; let layout: SessionRestoreSnapshot.Layout; let focusedPane: Int; let selects: Bool
            let route: FeishuNewTabRouteBehavior
        }
        var plans: [Plan] = []
        for (index, tab) in record.tabs.enumerated() {
            let route: FeishuNewTabRouteBehavior
            switch tab.restoredFeishuRoute(routesRecorded: routesRecorded) {
            case .chat(let group)?: route = .group(group)
            case ServerNewTabFeishuRoute.none?: route = .none
            case nil: route = .inheritGroupDefault
            }
            plans.append(Plan(label: tab.label, layout: tab.layout, focusedPane: tab.focusedPane, selects: index == record.selectedTab, route: route))
            plans += tab.floating.map { Plan(label: tab.label, layout: $0.layout, focusedPane: 0, selects: false, route: route) }
        }
        var added = 0
        var selection: (tab: UUID, pane: TerminalPane)?
        for (index, plan) in plans.enumerated() {
            let cwd = Self.restoredDirectory(Self.firstPaneDirectory(in: plan.layout), fallback: initialDirectory)
            let root: TerminalPane
            if index == 0, let first = tabs.first, first.paneIDs.count == 1, let pane = panes[first.focused] {
                root = pane
                if let label = plan.label, !label.isEmpty {
                    client.setWindowLabel(windowID: "window:" + first.id.uuidString, label: label)
                    tabs[0].label = label
                }
            } else {
                let restoredFromBlockID = Self.firstPane(in: plan.layout).previousPaneID.map { "block:\($0.uuidString)" }
                guard let pane = newTab(cwd: cwd, label: plan.label, focus: false, feishuRouteBehavior: plan.route,
                                        restoredFromBlockID: restoredFromBlockID) else { continue }
                root = pane
            }
            guard let tabIndex = tabs.firstIndex(where: { $0.paneIDs.contains(root.id) }) else { continue }
            var made: [TerminalPane] = []
            restoreOnServer(plan.layout, into: root, tabIndex: tabIndex, client: client, made: &made)
            let focused = made.indices.contains(plan.focusedPane) ? made[plan.focusedPane] : root
            tabs[tabIndex].focused = focused.id
            if let blockID = focused.serverBlockID {
                _ = try? client.callRaw(method: "block.focus", params: ["block_id": blockID])
            }
            added += 1
            if selection == nil || plan.selects { selection = (tabs[tabIndex].id, focused) }
        }
        if let selection {
            selectedTab = selection.tab
            zoomed = nil
            requestFocus(selection.pane)
        }
        return added
    }

    /// Fills `pane`'s place with `layout`: a split splits the pane's block on the server, keeping the
    /// pane as its first side, then fills each side in turn (`made` in the saved panes' order).
    private func restoreOnServer(_ layout: SessionRestoreSnapshot.Layout, into pane: TerminalPane, tabIndex: Int,
                                 client: FugueServerClient, made: inout [TerminalPane]) {
        switch layout {
        case .pane(let record):
            prepareRestoredPane(pane, from: record)
            made.append(pane)
        case .split(let axis, let ratio, let first, let second):
            let clamped = ratio.isFinite ? min(PaneGeometry.preferredRatios.upperBound, max(PaneGeometry.preferredRatios.lowerBound, ratio)) : 0.5
            let direction: PaneDirection = axis == .columns ? .right : .down
            let cwd = Self.restoredDirectory(Self.firstPaneDirectory(in: second), fallback: initialDirectory)
            // The server gives a split's ratio to its first side (this pane); the session's copy takes the added pane's share.
            let restoredFromBlockID = Self.firstPane(in: second).previousPaneID.map { "block:\($0.uuidString)" }
            guard let blockID = pane.serverBlockID,
                  let added = try? newServerSplitPane(client: client, anchorBlockID: blockID, direction: direction, ratio: clamped,
                                                      cwd: cwd, command: nil, focus: false,
                                                      restoredFromBlockID: restoredFromBlockID) else {
                restoreOnServer(first, into: pane, tabIndex: tabIndex, client: client, made: &made)
                return
            }
            session.insertSplitPaneInAnyTab(direction: direction, anchor: pane.id, added: added, tabIndex: tabIndex,
                                            ratio: 1 - clamped, rebalance: false)
            restoreOnServer(first, into: pane, tabIndex: tabIndex, client: client, made: &made)
            restoreOnServer(second, into: added, tabIndex: tabIndex, client: client, made: &made)
        }
    }

    static func firstPane(in layout: SessionRestoreSnapshot.Layout) -> SessionRestoreSnapshot.Pane {
        switch layout {
        case .pane(let record): return record
        case .split(_, _, let first, _): return firstPane(in: first)
        }
    }

    static func firstPaneDirectory(in layout: SessionRestoreSnapshot.Layout) -> String {
        firstPane(in: layout).cwd
    }

    /// `path` when it is still a folder, else `fallback`.
    static func restoredDirectory(_ path: String, fallback: String) -> String {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue ? path : fallback
    }
}

extension SessionRestoreSnapshot.Pane {
    /// `agent.launch` with the registered command this pane's agent ran on, for terminal `blockID`;
    /// nil when it ran on none. Answered at once (`wait`): how it went is in the block's
    /// `agent_command`. Of the agent's options only the permission bypass goes along, as the
    /// command has its own among those the process was seen with.
    func registeredCommandLaunch(blockID: String) -> [String: Any]? {
        guard let agentCommandID, agent != nil || freshAgent != nil else { return nil }
        var params: [String: Any] = [
            "command_id": agentCommandID, "wait": false, "target": ["kind": "block", "block_id": blockID]
        ]
        if let agent { params["resume_id"] = agent.sessionID }
        if (agent?.skipPermissions ?? freshAgent?.skipPermissions) == true { params["permission_mode"] = "bypass" }
        return params
    }
}

extension TerminalPane {
    /// Asks the pane's server for the registered command its agent runs on (`agent.resume_by_hand`).
    /// Nil without a server that keeps such commands, on an error or after two seconds.
    func serverRegisteredCommandQuery() -> () -> String? {
        guard let client = serverClient, let blockID = serverBlockID else { return { nil } }
        return { [weak client] in
            guard let client, client.supportsAgentCommands,
                  let data = try? client.callRaw(method: "agent.resume_by_hand", params: ["block_id": blockID], timeout: 2),
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
            return object["command_id"] as? String
        }
    }

    /// Asks the pane's server whether the agent in it is left to reopen by hand
    /// (`agent.resume_by_hand`), for `SessionRestoreSnapshot.Pane.manualResume`. Nil without a
    /// server that answers it for this agent, on an error or after two seconds.
    func serverResumeByHandQuery() -> (CodingAgent) -> Bool? {
        guard let client = serverClient, let blockID = serverBlockID else { return { _ in nil } }
        return { [weak client] agent in
            let feature = agent.keepsAccountInFolder ? serverResumeByHandForCodexFeature : serverResumeByHandFeature
            guard let client, client.features?.contains(feature) == true,
                  let data = try? client.callRaw(method: "agent.resume_by_hand", params: ["block_id": blockID], timeout: 2),
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
            return object["by_hand"] as? Bool
        }
    }
}

/// `agent.resume_by_hand` (fugue-server `agent_launch/claude_setup`).
let serverResumeByHandFeature = "agent_resume_by_hand.v1"
/// It answers for Codex and TRAE, too; an earlier server says no for them, whatever their folder.
let serverResumeByHandForCodexFeature = "agent_resume_by_hand.v2"
