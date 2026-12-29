import AppKit
import CTerminal
import Combine
import Darwin
import FugueCodingAgents
import os
import FugueControlProtocol
import FugueStatusGlyphs

enum TerminalInputOrigin: Equatable, Sendable {
    case terminal
    case feishuBridge
    case automation
}

struct ProgramStatus: Identifiable,Equatable {
    var id: String
    var state: Int
    var kind: Int
    var progress: Int
    /// The effective app: the record's own `app`, or its nearest ancestor's
    /// (`build/test` → `build` → root), per the Program Status Protocol.
    var app: String
    var message: String
    /// The record's short label (`title=`), shown in place of the app or tab name.
    var title: String = ""
    /// The `app` the report itself carried; `app` above resolves inheritance.
    var ownApp: String = ""
    /// Report order, used to evict the least recently updated record at the cap.
    var updated: UInt64 = 0
    /// When the record entered its current state; the activity rows show its age.
    var since = Date()
    var label: String? { title.isEmpty ? (app.isEmpty ? nil : app) : title }
    var priority: Int { [3: 0, 4: 1, 2: 2, 1: 3, 0: 4][state] ?? 5 }
    var stateLabel: String {
        switch state {
        case 0: return "Idle"
        case 1: return "Running"
        case 2: return "Done"
        case 3: return "Waiting for you"
        case 4: return "Failed"
        default: return "Program status"
        }
    }
}

extension ProgramStatus {
    /// Resolves `app` for every record from its own report or its nearest ancestor's.
    static func inheritingApps(_ records: [String: ProgramStatus]) -> [String: ProgramStatus] {
        func ancestors(_ id: String) -> [String] {
            var result: [String] = []
            var current = id
            while !current.isEmpty {
                if let slash = current.lastIndex(of: "/") { current = String(current[..<slash]) } else { current = "" }
                result.append(current)
            }
            return result
        }
        var resolved = records
        for (id, record) in records where record.ownApp.isEmpty {
            resolved[id]?.app = ancestors(id).lazy.compactMap { records[$0]?.ownApp }.first { !$0.isEmpty } ?? ""
        }
        for (id, record) in records where !record.ownApp.isEmpty { resolved[id]?.app = record.ownApp }
        return resolved
    }
}

struct TerminalSearchState: Equatable {
    var total = 0
    var selected: Int?
    var busy = false
    var failed = false
}

final class TerminalPane: ObservableObject, Identifiable, TerminalWebGridHost, TerminalAgentTitleHost {
    static var controlEnvironment:[String:String]=[:]
    let id: UUID
    let engine: OpaquePointer
    private(set) weak var serverClient: FugueServerClient?
    private(set) var serverBlockID: String?
    private var serverStreamID: UInt32 = 0
    var isServerBacked: Bool { serverClient != nil && serverBlockID != nil }
    /// How `submitThroughServer` asks the server (`block.submit_prompt`); tests record it instead.
    var submitPromptCall: @Sendable (FugueServerClient, _ blockID: String, _ text: String, _ bracketed: Bool) throws -> Void = { client, blockID, text, bracketed in
        try client.submitPrompt(blockID: blockID, text: text, bracketed: bracketed)
    }
    /// How `interruptThroughServer` asks the server; tests record it instead.
    var interruptCall: @Sendable (FugueServerClient, _ blockID: String) throws -> Void = { client, blockID in
        _ = try client.callRaw(method: "block.write", params: ["block_id": blockID, "data": "\u{1b}", "interrupt": true])
    }
    /// A pane `fugue-server` hosts on this Mac: its shell and programs are local processes, so the
    /// pid and foreground group the server reports can be read here like a local PTY's. A remote
    /// host's pids name nothing on this Mac.
    var hostsProcessesOnThisMac: Bool {
        guard let serverClient, serverBlockID != nil else { return false }
        return serverClient.remoteHostID == nil && (pid > 0 || foregroundGroup > 0)
    }
    @Published var title: String = "zsh" {
        didSet {
            if !isClosed, title != oldValue {
                onTitleChanged?(oldValue, title)
            }
        }
    }
    /// A user-assigned name (Rename Pane, `set_block_label`); headers show it in place of the title.
    @Published private(set) var label: String?
    /// Latest coding-agent session identity (`<agent>:<sessionID>`) observed from a `SessionStart`
    /// hook on this pane, enabling `/new` session-rotation detection even without a Feishu binding.
    var lastObservedHookSessionKey: String?
    /// Previous pane UUID & agent conversation key carried over by `SessionRestore` so
    /// FeishuBridge can seamlessly re-attach to the prior Feishu topic instead of creating a new one.
    var restoredFromPaneID: UUID?
    var restoredAgentSessionKey: String?
    /// The agent conversation `SessionRestore` reopens in this pane. It describes the restore only while
    /// `restoredAgentSessionKey` still names it; FeishuBridge clears that key once the pane has an agent
    /// bound again, and a group message reopens this conversation when its resume never came up.
    var restoredAgent: SessionRestoreSnapshot.Agent?
    /// Fresh sessionless agent CLI `SessionRestore` reopens in this pane when the previous run had an
    /// active interactive agent without a persisted session ID (e.g. new conversation or post-`/clear`).
    var restoredFreshAgent: SessionRestoreSnapshot.FreshAgent?
    /// The registered command that agent runs on (`SessionRestoreSnapshot.Pane.agentCommandID`).
    var restoredAgentCommandID: String?
    /// Last coding agent kind (`CodingAgent.rawValue`) carried across `SessionRestore` even when the
    /// agent had no resumable session ID (e.g. a freshly opened `agy` tab before its first turn).
    var restoredAgentKind: String?
    /// True while this pane was reopened by `SessionRestore` and has not yet received genuine
    /// user/external input (auto-typed resume commands, VT query replies, and focus events do not clear it).
    private(set) var restoredOnLaunch = false
    /// True once a restored pane has actually observed a coding agent running in its foreground,
    /// distinguishing a restore that never came up (e.g. TCC/slow startup) from one that ran and exited.
    private(set) var hasObservedRestoredAgentRunning = false
    /// Continuous timestamp when a restored pane entered `working` (state == 1), allowing genuine
    /// long-running background/daemon turns to report `done` even before new user input arrives.
    private var restoredWorkingSince: Date?
    /// Minimum continuous `working` duration on a restored pane (before any user input) required
    /// for a `done` report to count as a newly completed task rather than restored/startup completion.
    var restoredDoneMinimumWorkingDuration: TimeInterval = 2.0
    /// Timestamp of the last direct local keyboard/pointer interaction on this pane (never set by
    /// `SessionRestore` first-prompt auto-typing). Used by FeishuBridge to distinguish restored
    /// historical rendering from genuine post-revive local turns.
    private(set) var lastDesktopInteractionAt: Date?
    /// Timestamp when this pane was reopened by `SessionRestore` (`nil` for panes created fresh during
    /// this launch). Retained even after user input clears `restoredOnLaunch` so idle-tab cleanup can
    /// ignore post-restore startup/resume output noise during its grace window.
    var restoredAt: Date?
    /// Timestamp of the last genuine user input delivered to this pane (keyboard, paste, pointer
    /// interaction, Feishu topic reply, web terminal, or CLI send). Never set by `SessionRestore`
    /// first-prompt auto-typing, VT query replies, focus events, or automated scheduled launches.
    var lastUserInputAt: Date?
    /// Timestamp of the most recent PTY output batch received by this pane.
    var lastOutputAt: Date?
    /// Timestamp of the most recent terminal output or input activity on this pane.
    var lastActivityAt: Date = Date()
    /// Foreground process group whose in-process `/clear` / `/new` invalidated startup `argv`
    /// `--resume` / `--conversation` fallback during `SessionRestoreSnapshot.Pane.capture`.
    private var suppressedArgvFallbackProcessGroup: Int32?
    /// Latest live session identity (`<agent>:<sessionID>`) observed for a foreground process group
    /// via `AgentRegistry.locateSession`, so a process that moved on from its startup `argv`
    /// conversation never resurrects that stale `argv` conversation if `locateSession` later returns nil.
    private var observedLiveSession: (processGroup: Int32, identityKey: String)?

    static func foregroundProcessGroupKey(pid: Int32, foregroundGroup: Int32) -> Int32? {
        if foregroundGroup > 0 { return foregroundGroup }
        if pid > 0 { return pid }
        return nil
    }

    /// Records that the coding agent running in this pane cleared its conversation (`/clear`, `/new`,
    /// `/reset`), dropping pending restore metadata and preventing `SessionRestore` from falling back
    /// to stale `--resume` / `--conversation` flags in the same foreground process's startup `argv`.
    func markAgentSessionCleared() {
        restoredAgent = nil
        restoredAgentSessionKey = nil
        clearRestoredOnLaunch()
        let pgKey: Int32?
        if !isClosed, exited == nil {
            let live = liveForegroundProcessAndDirectoryForCapture()
            pgKey = Self.foregroundProcessGroupKey(pid: live.pid, foregroundGroup: live.foregroundGroup)
                ?? Self.foregroundProcessGroupKey(pid: pid, foregroundGroup: foregroundGroup)
        } else {
            pgKey = Self.foregroundProcessGroupKey(pid: pid, foregroundGroup: foregroundGroup)
        }
        if let pgKey {
            suppressedArgvFallbackProcessGroup = pgKey
            if observedLiveSession?.processGroup == pgKey {
                observedLiveSession = nil
            }
        }
    }

    func recordObservedLiveSession(agent: CodingAgent, sessionID: String, processGroupKey: Int32?) {
        guard let processGroupKey, !sessionID.isEmpty else { return }
        observedLiveSession = (processGroupKey, "\(agent.rawValue):\(sessionID)")
    }

    func shouldSuppressArgvSessionFallback(agent: CodingAgent, sessionID: String, processGroupKey: Int32?) -> Bool {
        argvSessionFallback.suppresses(agent: agent, sessionID: sessionID, processGroupKey: processGroupKey)
    }

    /// What decides the `argv` fallback, copied for a lookup off the main thread
    /// (`SessionRestoreSnapshot.Pane.Probe`).
    struct ArgvSessionFallback {
        var suppressedProcessGroup: Int32?
        var observed: (processGroup: Int32, identityKey: String)?

        func suppresses(agent: CodingAgent, sessionID: String, processGroupKey: Int32?) -> Bool {
            guard let processGroupKey else { return false }
            if suppressedProcessGroup == processGroupKey {
                return true
            }
            if let observed,
               observed.processGroup == processGroupKey,
               observed.identityKey != "\(agent.rawValue):\(sessionID)" {
                return true
            }
            return false
        }
    }

    var argvSessionFallback: ArgvSessionFallback {
        ArgvSessionFallback(suppressedProcessGroup: suppressedArgvFallbackProcessGroup, observed: observedLiveSession)
    }

    func markRestoredOnLaunch(at date: Date = Date()) {
        restoredOnLaunch = true
        restoredAt = date
        hasObservedRestoredAgentRunning = false
        restoredWorkingSince = nil
    }

    private func clearRestoredOnLaunch() {
        restoredOnLaunch = false
        restoredWorkingSince = nil
    }
    var displayTitle: String { label ?? title }
    /// Sets or clears (empty) the pane's label with the same rules as tab labels.
    @discardableResult func setLabel(_ value: String) throws -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.unicodeScalars.count <= 128 else { throw LocalControlFailure("Label must be at most 128 characters") }
        guard PaneLabelRules.valid(trimmed) else { throw LocalControlFailure("Label contains a control character") }
        label = trimmed.isEmpty ? nil : trimmed
        if let serverClient, let serverBlockID {
            serverClient.setBlockLabel(blockID: serverBlockID, label: trimmed)
        }
        return label
    }
    @Published private(set) var reportedTitle = ""
    private let titleCoordinator = TerminalAgentTitleCoordinator()
    private(set) var foregroundGroup: Int32 = 0
    /// The title `fugue-server` last reported for this block (server-backed panes).
    private var lastServerMetaTitle = ""
    var preferGeneratedTitles = true { didSet { if !isClosed { titleCoordinator.updateDisplayedTitle() } } }
    @Published private(set) var programName: String = "zsh"
    /// The registered command the pane's agent runs on, or that did not start it.
    @Published private(set) var agentCommand: ServerAgentCommandDTO? {
        didSet { if agentCommand?.failed != true { agentCommandNoticeDismissed = false } }
    }
    /// The user closed the notice about `agentCommand`; one that fails again says so again.
    @Published var agentCommandNoticeDismissed = false
    @Published var cwd: String
    @Published var exited: Int?
    @Published var statuses: [String: ProgramStatus] = [:] {
        didSet {
            rebuildStatusCaches()
            if !isClosed { onStatusesChanged?(oldValue, statuses) }
        }
    }
    @Published var tabActivityPreferences = NotificationPreferences.standard {
        didSet { rebuildStatusCaches() }
    }
    var onStatusesChanged:(([String:ProgramStatus],[String:ProgramStatus])->Void)?
    /// fugue-server's activity for this block (`activity.v1`): what the tab, the sidebar,
    /// Activity, the unseen dot and the alerts show. Nil on a server that predates it; the pane
    /// then keeps the legacy path (its own fold of `statuses`, Cursor's screen probe, local seen
    /// keys), frozen until those servers are redeployed.
    @Published private(set) var serverActivity: ServerBlockActivityDTO? {
        didSet { rebuildStatusCaches() }
    }
    var usesServerActivity: Bool { serverActivity != nil }
    /// Each newer activity (by `rev`) with the one it replaces: alerts fire on these transitions.
    var onActivityChanged: ((ServerBlockActivityDTO?, ServerBlockActivityDTO) -> Void)?
    /// The attention (`turn|phase`) this Fugue told the server was seen, so the dot clears at once
    /// rather than on the server's echo.
    private var reportedSeenAttention: String?
    var onTitleChanged:((String,String)->Void)?
    var onNotification:((TerminalNotification)->Void)?
    /// Called for BEL; the event bus publishes `terminal.bell`.
    var onBell:(()->Void)?
    /// OSC 9;4 progress: state (0 remove, 1 set, 2 error, 3 indeterminate, 4 pause)
    /// and percentage, or -1 when omitted. The event bus publishes `terminal.progress_report`.
    var onProgressReport:((Int,Int)->Void)?
    /// Called after a program writes text to the clipboard (OSC 52); the event
    /// bus publishes `terminal.clipboard_written`.
    var onClipboardWritten:((String)->Void)?
    fileprivate var statusSequence: UInt64 = 0
    /// The pasteboard program clipboard writes go to; tests substitute a private one.
    static var clipboard: NSPasteboard = .general
    /// Sends one key through the terminal's key encoder, honoring the program's
    /// key modes, as if it had been pressed (`pane.send_key`).
    @discardableResult func sendKey(_ binding: TerminalKeyBinding, userInitiated: Bool = true, origin: TerminalInputOrigin = .terminal) -> Bool {
        guard acceptsInput else { return false }
        var sent = false
        for action: UInt8 in [1, 0] {
            var bytes = [CChar](repeating: 0, count: 1024)
            let count = binding.text.withCString { pointer in
                var input = TCKeyEvent(mac_keycode: binding.code, modifiers: binding.modifiers, action: action,
                                       unshifted_codepoint: binding.unshifted, text: binding.text.isEmpty ? nil : pointer,
                                       text_length: binding.text.utf8.count, logical_alt: binding.logicalAlt)
                return tc_terminal_key_event(engine, &input, &bytes, bytes.count)
            }
            if count > 0 && count <= bytes.count, send(Data(bytes: bytes, count: count), userInitiated: userInitiated, origin: origin) { sent = true }
        }
        return sent
    }
    /// OSC 52 / OSC 1337 / OSC 5522 clipboard writes go to the general pasteboard.
    /// Reads are not answered, so programs cannot read the clipboard.
    fileprivate func receiveClipboardWrite(_ text: String) {
        guard !isClosed else { return }
        Self.clipboard.clearContents()
        Self.clipboard.setString(text, forType: .string)
        onClipboardWritten?(text)
    }
    // Transient visible-frame color; never persisted or read from the live drawing pen.
    @Published private(set) var programBackground: UInt32?
    func setProgramBackground(_ color: UInt32?) {
        if programBackground != color { programBackground = color }
    }
    weak var view: TerminalView? {
        didSet {
            if oldValue !== view {
                handleVisibilityTransitionForCompression()
            }
        }
    }
    var onFocus: (() -> Void)?
    var onViewReady: (() -> Void)?
    var onStartupFailure: ((String) -> Void)?
    @Published private(set) var starting = false
    /// Becomes true once shell integration emits OSC 133;A (prompt start).
    @Published private(set) var hasObservedShellPrompt = false
    /// True when this pane was spawned without an explicit command override (i.e. user's login shell).
    private(set) var launchedAsShell = false
    /// True when this pane spawned an interactive shell with Fugue's OSC 133 shell integration enabled.
    private(set) var expectsShellIntegrationPrompt = false
    @Published private(set) var searchOpen = false
    @Published private(set) var searchQuery = ""
    @Published private(set) var searchState = TerminalSearchState()
    @Published private(set) var historyMatches: [TerminalHistoryMatch] = []
    @Published private(set) var totalHistoryMatches = 0
    @Published private(set) var selectedHistoryMatchIndex: Int?
    @Published private(set) var searchInAlternateScreen = false
    let altScreenHistory = AltScreenHistoryRecorder()
    private var altScreenCaptureTimer: Timer?
    private var wasInAlternateScreen = false
    private var cachedTranscriptLines: [String] = []
    private var cachedTranscriptAgentName: String?
    private var lastTranscriptRefreshAt: Date?
    private var transcriptLoadGeneration: UInt64 = 0
    private(set) var hasNavigatedSearch = false
    weak var searchBar: TerminalFindView?
    var onSearchClose: (() -> Void)?
    private var searchTimer: Timer?
    static var visibleCompressionIdleDelay: TimeInterval = 10.0
    static var hiddenCompressionIdleDelay: TimeInterval = 3.0
    static var compressionStepInterval: TimeInterval = 0.05
    static let maxPendingInputBytes: Int = 4 * 1024 * 1024
    /// Raw output held for observers while main is busy; at this much the reads pause.
    static let maxPendingRawOutputBytes: Int = 4 * 1024 * 1024
    private var lastCompressionActivity: UInt64 = 0
    private var hasCompressionActivity = false
    private var compressionPending = false
    private var compressionUnsupported = false
    private var fd: Int32 = -1
    private var pid: Int32 = 0
    private var awaitingControllingTTY = false
    private var startupTicket: PTYStartup.Ticket?
    private var lifecycle: PTYShutdown = .shared
    private var source: DispatchSourceRead?
    private static let ptyIORootQueue = DispatchQueue(
        label: "local.fugue.pty-io-root",
        qos: .userInteractive,
        attributes: .concurrent
    )
    private static let ioQueueSpecificKey = DispatchSpecificKey<ObjectIdentifier>()
    private var ptyIOQueue: DispatchQueue?

    private enum PendingVTEvent {
        case ptyReply(Data)
        case title(String)
        case pwd(String)
        case promptStart
        case renderHold(Bool)
        case clipboardWrite(String)
        case bell
        case progress(state: Int, value: Int)
        case status(state: Int, kind: Int, progress: Int, id: String, app: String, message: String, title: String)
        case notification(title: String, body: String)
    }

    /// VT callbacks produced off-main and not yet replayed on main. What it holds, and so the work of
    /// one main drain, is bounded by its shape and not by how many sequences the program wrote.
    private struct PendingVTEvents {
        /// Matches the record cap of `statuses`, so a burst that fits there is replayed exactly.
        static let maxOrdered = 256
        static let maxReplyBytes = 256 * 1024
        /// Notifications taken per `notificationWindow` and held for one drain; the rest are dropped.
        static let maxNotifications = 8
        static let notificationWindow: UInt64 = 1_000_000_000

        // Only the latest report matters: a newer one replaces an older one not yet replayed.
        var title: String?
        var pwd: String?
        var renderHold: Bool?
        var clipboard: String?
        var progress: (state: Int, value: Int)?
        /// One BEL event per drain, however many rang.
        var bell = false
        /// PTY replies, prompt starts and program statuses in arrival order. A prompt start clears
        /// statuses and types the first-prompt input, so its place among the other two is kept.
        /// Beyond `maxOrdered` the oldest is dropped.
        var ordered: [PendingVTEvent] = []
        /// A prompt start was dropped from the front of `ordered`; it is replayed before what remains.
        var promptStartDropped = false
        var notifications: [(title: String, body: String)] = []

        var isEmpty: Bool {
            ordered.isEmpty && notifications.isEmpty && title == nil && pwd == nil && renderHold == nil
                && clipboard == nil && progress == nil && !bell && !promptStartDropped
        }

        mutating func add(_ event: PendingVTEvent) {
            switch event {
            case let .title(value): title = value
            case let .pwd(value): pwd = value
            case let .renderHold(held): renderHold = held
            case let .clipboardWrite(text): clipboard = text
            case let .progress(state, value): progress = (state, value)
            case .bell: bell = true
            case let .notification(title, body):
                if notifications.count < Self.maxNotifications { notifications.append((title, body)) }
            case let .ptyReply(data):
                // Consecutive replies become one write.
                guard case .ptyReply(var replies)? = ordered.last else { appendOrdered(event); return }
                guard replies.count + data.count <= Self.maxReplyBytes else { return }
                ordered.removeLast() // Leaves `replies` uniquely referenced, so it grows in place.
                replies.append(data)
                ordered.append(.ptyReply(replies))
            case .promptStart:
                if case .promptStart? = ordered.last { return }
                appendOrdered(event)
            case let .status(state, _, _, id, _, _, _):
                if let index = refreshedStatusIndex(id: id, state: state) { ordered[index] = event } else { appendOrdered(event) }
            }
        }

        /// The pending report a new one for record `id` replaces: the record's latest, when it is in
        /// the same state (a progress or message refresh) and no prompt start or clear came after it.
        /// A change of state is always kept, because alerts and the Feishu bridge act on each one.
        private func refreshedStatusIndex(id: String, state: Int) -> Int? {
            guard state != 5 else { return nil }
            for index in ordered.indices.reversed() {
                switch ordered[index] {
                case .promptStart: return nil
                case let .status(pendingState, _, _, pendingID, _, _, _):
                    if pendingState == 5 { return nil }
                    if pendingID == id { return pendingState == state ? index : nil }
                default: continue
                }
            }
            return nil
        }

        private mutating func appendOrdered(_ event: PendingVTEvent) {
            if ordered.count >= Self.maxOrdered {
                if case .promptStart = ordered.removeFirst() { promptStartDropped = true }
            }
            ordered.append(event)
        }

        /// What main replays. The latest-only reports do not depend on the ordered events, so they
        /// go first (the directory before the title that may show it) and last.
        var replay: [PendingVTEvent] {
            var events: [PendingVTEvent] = []
            if let renderHold { events.append(.renderHold(renderHold)) }
            if let pwd { events.append(.pwd(pwd)) }
            if let title { events.append(.title(title)) }
            if promptStartDropped { events.append(.promptStart) }
            events += ordered
            if let clipboard { events.append(.clipboardWrite(clipboard)) }
            if bell { events.append(.bell) }
            if let progress { events.append(.progress(state: progress.state, value: progress.value)) }
            events += notifications.map { .notification(title: $0.title, body: $0.body) }
            return events
        }
    }

    private struct PTYIOState {
        var fd: Int32 = -1
        var closed = false
        var hasRawOutputObservers = false
        var pendingBytesCount = 0
        var pendingRawBytes = Data()
        var pendingEvents = PendingVTEvents()
        var notificationWindowStart: UInt64 = 0
        var notificationsInWindow = 0
        var sawEOF = false
        var mainDrainScheduled = false
        /// The read source is suspended until main takes the raw output backlog.
        var readPaused = false

        mutating func enqueue(_ event: PendingVTEvent) {
            guard !closed else { return }
            if case .notification = event {
                let now = DispatchTime.now().uptimeNanoseconds
                if now &- notificationWindowStart >= PendingVTEvents.notificationWindow {
                    notificationWindowStart = now
                    notificationsInWindow = 0
                }
                guard notificationsInWindow < PendingVTEvents.maxNotifications else { return }
                notificationsInWindow += 1
            }
            pendingEvents.add(event)
        }
    }

    /// Coordinates PTY master descriptor closure with `DispatchSourceRead` cancellation so
    /// `Darwin.close(fd)` never runs before libdispatch deregisters `fd` from kqueue, while
    /// immediately registering shutdown ownership with `PTYShutdown`.
    private final class PTYDescriptorHandoff {
        private struct State {
            var sourceCancelled = false
            var closeRequest: (fd: Int32, child: Int32, lifecycle: PTYShutdown)?
        }
        private let state = OSAllocatedUnfairLock(initialState: State())

        func markSourceCancelled() {
            let request: (fd: Int32, child: Int32, lifecycle: PTYShutdown)? = state.withLock { s in
                s.sourceCancelled = true
                let pending = s.closeRequest
                s.closeRequest = nil
                return pending
            }
            if let request {
                request.lifecycle.close(fd: request.fd, child: request.child)
                request.lifecycle.finishStartup()
            }
        }

        func requestClose(fd: Int32, child: Int32, lifecycle: PTYShutdown) {
            guard fd >= 0 || child > 0 else { return }
            lifecycle.beginStartup()
            let closeImmediately: Bool = state.withLock { s in
                if s.sourceCancelled { return true }
                s.closeRequest = (fd, child, lifecycle)
                return false
            }
            if closeImmediately {
                lifecycle.close(fd: fd, child: child)
                lifecycle.finishStartup()
            }
        }
    }

    private let ioState = OSAllocatedUnfairLock(initialState: PTYIOState())
    private var descriptorHandoff: PTYDescriptorHandoff?
    private static var syncNameBuffer = [CChar](repeating: 0, count: 256)
    private static var syncPathBuffer = [CChar](repeating: 0, count: 4096)
    private static var syncCommandBuffer = [CChar](repeating: 0, count: 256)
    private var writeSource: DispatchSourceWrite?
    private var processExitSource: DispatchSourceProcess?
    fileprivate var idleProcessPolls = 0
    fileprivate var processPollGeneration: UInt64 = 0
    fileprivate var lastProcessSnapshot: (process: Int32, group: Int32, name: String, directory: String, interactiveShell: Bool)?
    private var renderHoldTimer: Timer?
    private var renderHoldActive = false
    private var synthesizedStatusTimer: Timer?
    private var cursorActivity = CursorActivityStateMachine()
    private var lastSynthesizedStatusGeneration: UInt64 = .max
    private var readingOutput = false
    private var input = Data()
    private var inputOffset = 0
    typealias GridOwner = TerminalWebGridArbitrator.GridOwner
    typealias PreferredWebGridMode = TerminalWebGridArbitrator.PreferredWebGridMode

    private var outputObservers: [UUID: (Data) -> Void] = [:]
    private var outputActivityObservers: [UUID: () -> Void] = [:]
    private var inputObservers: [UUID: (Data, TerminalInputOrigin) -> Void] = [:]
    private var resizeObservers: [UUID: (UInt16, UInt16) -> Void] = [:]
    private let gridArbitrator = TerminalWebGridArbitrator()
    var gridOwner: GridOwner { gridArbitrator.gridOwner }
    private(set) var size = (columns: UInt16(80), rows: UInt16(24), cellWidth: UInt32(9), cellHeight: UInt32(20))
    private(set) var isClosed = false

    /// Injectable check for whether the Fugue desktop app is currently active (frontmost).
    /// Defaults to `NSApplication.shared.isActive`; tests may override to exercise ownership transitions.
    static var isDesktopApplicationActive: () -> Bool = { NSApplication.shared.isActive }
    /// Injectable uptime clock for desktop idle grace calculations in tests.
    static var desktopOwnershipClock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    /// Seconds of desktop inactivity after which a newly opened writable Web Terminal
    /// automatically claims ownership even if Fugue was left frontmost on an unattended Mac.
    static var desktopActiveIdleGrace: TimeInterval = 30.0

    var currentGridSize: (columns: UInt16, rows: UInt16) { (size.columns, size.rows) }

    /// True while this pane is visibly displayed in a non-miniaturized, unhidden,
    /// non-occluded desktop window (even when another app currently has macOS focus).
    var isVisiblyDisplayedOnDesktop: Bool {
        guard let view,
              let window = view.window,
              !view.isHiddenOrHasHiddenAncestor,
              window.isVisible,
              !window.isMiniaturized,
              window.occlusionState.contains(.visible) else {
            return false
        }
        return true
    }

    /// True only while Fugue is the active desktop app AND this pane is visibly displayed
    /// in a non-miniaturized, unhidden, non-occluded desktop window.
    var isActivelyDisplayedOnDesktop: Bool {
        Self.isDesktopApplicationActive() && isVisiblyDisplayedOnDesktop
    }

    /// True when the pane is actively displayed on desktop AND the user interacted with it
    /// recently (within `desktopActiveIdleGrace`), so a passive web viewer does not yank it.
    var isDesktopRecentlyActive: Bool { gridArbitrator.isDesktopRecentlyActive }

    func recordDesktopSize(columns: UInt16, rows: UInt16, cellWidth: UInt32, cellHeight: UInt32) {
        gridArbitrator.desktopGridChanged(columns: columns, rows: rows)
        gridArbitrator.recordDesktopSize(columns: columns, rows: rows, cellWidth: cellWidth, cellHeight: cellHeight)
    }

    func addGridOwnershipObserver(
        for connectionID: String,
        handler: @escaping (GridOwner, UInt16, UInt16) -> Void
    ) {
        gridArbitrator.addObserver(for: connectionID, handler: handler)
    }

    @discardableResult
    func registerWritableWebClientOnConnect(
        connectionID: String,
        preferredMode: PreferredWebGridMode = .auto
    ) -> GridOwner {
        gridArbitrator.registerWritableWebClientOnConnect(connectionID: connectionID, preferredMode: preferredMode)
    }

    func removeGridOwnershipObserver(for connectionID: String) {
        gridArbitrator.removeObserver(for: connectionID)
    }

    func claimWebGridOwnership(connectionID: String, explicit: Bool) {
        gridArbitrator.claimWebOwnership(connectionID: connectionID, explicit: explicit)
    }

    func yieldWebGridOwnership(connectionID: String, explicitFollow: Bool) {
        gridArbitrator.yieldWebOwnership(connectionID: connectionID, explicitFollow: explicitFollow)
    }

    func canWebClientResize(_ connectionID: String) -> Bool {
        gridArbitrator.canWebClientResize(connectionID)
    }

    func markDesktopInteraction(reclaimSize: Bool = true) {
        let now = Date()
        lastDesktopInteractionAt = now
        lastUserInputAt = now
        lastActivityAt = now
        gridArbitrator.markDesktopInteraction(reclaimSize: reclaimSize)
    }

    /// Another client of the server (a mirror window, the Web Shell, Fugue Mobile) set the PTY's
    /// size: this pane's view takes it back, as an interaction with it would.
    func claimServerResizedGrid() {
        guard !isClosed, isServerBacked, gridOwner == .server else { return }
        gridArbitrator.markDesktopInteraction(reclaimSize: true)
    }

    func handleDesktopVisibilityOrActivityChanged() {
        guard !isClosed else { return }
        if gridArbitrator.handleDesktopVisibilityOrActivityChanged() {
            TerminalPaneProcessMonitor.shared.noteActivity(for: self)
        } else {
            TerminalPaneProcessMonitor.shared.noteVisibilityOrAppActivityChanged(for: self)
        }
    }

    func reclaimDesktopGridSizeFromView() -> Bool {
        guard let view, view.bounds.width > 50, view.bounds.height > 40 else { return false }
        view.reclaimDesktopGridSize()
        return true
    }

    func applySavedDesktopGridSize(columns: UInt16, rows: UInt16, cellWidth: UInt32, cellHeight: UInt32) {
        resize(columns: columns, rows: rows, cellWidth: cellWidth, cellHeight: cellHeight)
    }

    @discardableResult
    func addOutputObserver(_ handler: @escaping (Data) -> Void) -> UUID {
        let observerID = UUID()
        guard !isClosed else { return observerID }
        outputObservers[observerID] = handler
        ioState.withLock { $0.hasRawOutputObservers = true }
        return observerID
    }

    func removeOutputObserver(_ observerID: UUID) {
        outputObservers.removeValue(forKey: observerID)
        let hasObservers = !outputObservers.isEmpty
        ioState.withLock { $0.hasRawOutputObservers = hasObservers }
    }

    /// Lightweight notification-only observer invoked when PTY bytes arrive, avoiding
    /// copying raw output bytes into a `Data` buffer for callers that only need wakeup signals.
    @discardableResult
    func addOutputActivityObserver(_ handler: @escaping () -> Void) -> UUID {
        let observerID = UUID()
        guard !isClosed else { return observerID }
        outputActivityObservers[observerID] = handler
        return observerID
    }

    func removeOutputActivityObserver(_ observerID: UUID) {
        outputActivityObservers.removeValue(forKey: observerID)
    }

    @discardableResult
    func addInputObserver(_ handler: @escaping (Data, TerminalInputOrigin) -> Void) -> UUID {
        let observerID = UUID()
        guard !isClosed else { return observerID }
        inputObservers[observerID] = handler
        return observerID
    }

    func removeInputObserver(_ observerID: UUID) {
        inputObservers.removeValue(forKey: observerID)
    }

    @discardableResult
    func addResizeObserver(_ handler: @escaping (UInt16, UInt16) -> Void) -> UUID {
        let observerID = UUID()
        guard !isClosed else { return observerID }
        resizeObservers[observerID] = handler
        return observerID
    }

    func removeResizeObserver(_ observerID: UUID) {
        resizeObservers.removeValue(forKey: observerID)
    }

    var pendingInputBytes: Int { max(0, input.count - inputOffset) }
    /// Grid size, cell size in pixels and child PID, for local control (`size`, `process`).
    var controlMetrics: (columns: UInt16, rows: UInt16, cellWidth: UInt32, cellHeight: UInt32, pid: Int32) { (size.columns, size.rows, size.cellWidth, size.cellHeight, pid) }

    /// Single-syscall quit-time snapshot returning foreground program, pid, process group, and live directory.
    /// `shellInForeground`: the foreground was read now and is the pane's interactive shell itself,
    /// at its prompt or running nothing; false when it could not be read (the server is gone, the
    /// pane is a remote host's) as well as when a program holds the terminal.
    func liveForegroundProcessAndDirectoryForCapture() -> (program: String, pid: Int32, foregroundGroup: Int32, directory: String,
                                                         shellInForeground: Bool) {
        if let info = processInfo(cachingCommand: true) {
            if info.group > 0 && info.group != foregroundGroup {
                foregroundGroup = info.group
            }
            if info.interactiveShell, !info.directory.isEmpty, info.directory != cwd {
                cwd = info.directory
            }
            let dir = info.directory.isEmpty ? cwd : info.directory
            let shellInForeground = info.process > 0 && info.interactiveShell
            if !info.name.isEmpty && info.name != "FuguePTYLauncher" {
                if info.name != programName { programName = info.name }
                return (info.name, pid, info.group > 0 ? info.group : foregroundGroup, dir, shellInForeground)
            }
            let fallback = programName.isEmpty ? title : programName
            return (fallback, pid, info.group > 0 ? info.group : foregroundGroup, dir, shellInForeground)
        }
        let fallback = programName.isEmpty ? title : programName
        return (fallback, pid, foregroundGroup, cwd, false)
    }

    /// Queries the kernel directly for this pane's current foreground process and refreshes cached
    /// foreground metadata when it changed, avoiding stale-cache false exits right after agent startup
    /// or `/clear` before the background process monitor finishes polling.
    func liveForegroundProcessForAgentCheck() -> (program: String, foregroundGroup: Int32, interactiveShell: Bool)? {
        guard let info = processInfo(cachingCommand: true) else { return nil }
        let resolvedGroup = info.group > 0 ? info.group : foregroundGroup
        if info.group > 0 && info.group != foregroundGroup {
            foregroundGroup = info.group
        }
        let resolvedProgram: String
        if !info.name.isEmpty && info.name != "FuguePTYLauncher" {
            if info.name != programName { programName = info.name }
            resolvedProgram = info.name
        } else {
            resolvedProgram = programName
        }
        let dir = info.directory.isEmpty ? cwd : info.directory
        lastProcessSnapshot = (info.process, resolvedGroup, resolvedProgram, dir, info.interactiveShell)
        return (resolvedProgram, resolvedGroup, info.interactiveShell)
    }

    func seedStaleForegroundForTesting(programName: String, foregroundGroup: Int32, interactiveShell: Bool) {
        self.programName = programName
        self.foregroundGroup = foregroundGroup
        self.lastProcessSnapshot = (pid, foregroundGroup, programName, cwd, interactiveShell)
    }
    var isWaitingToWrite: Bool { writeSource != nil }
    var acceptsInput: Bool { (isServerBacked || fd >= 0 || starting) && !isClosed && exited == nil }
    var isSearchScheduled: Bool { searchTimer != nil }
    var isSearchTimerParked: Bool { searchTimer == nil || (searchTimer?.fireDate.timeIntervalSinceNow ?? 0) > 86_400 }
    var isRenderHoldScheduled: Bool { renderHoldActive && renderHoldTimer?.isValid == true }
    var isCompressionScheduled: Bool { TerminalPaneCompressionScheduler.shared.isScheduled(self) }
    var isCompressionPending: Bool { compressionPending }
    static var hasActiveCompressionSchedulerTimerForTesting: Bool {
        TerminalPaneCompressionScheduler.shared.hasActiveTimer
    }

    func setScrollbackMaxBytes(_ bytes: Int) {
        guard !isClosed, bytes > 0 else { return }
        tc_terminal_set_scrollback_max_bytes(engine, bytes)
    }

    func memoryUsage() -> TCMemoryUsage? {
        guard !isClosed else { return nil }
        var usage = TCMemoryUsage()
        guard tc_terminal_memory_usage(engine, &usage) else { return nil }
        return usage
    }

    func releaseRenderState() {
        guard !isClosed else { return }
        tc_terminal_release_render_state(engine)
    }

    /// How long after its last synchronized-output frame a hidden pane keeps the render state
    /// those frames needed (`tc_terminal_render_state_lingers`).
    static var lingeringRenderStateDelay: TimeInterval = 2

    var hasAllocatedRenderStateForTesting: Bool {
        guard !isClosed else { return false }
        return tc_terminal_has_render_state(engine)
    }

    var isPaneHiddenOrBackground: Bool {
        guard let view else { return true }
        if view.isHiddenOrHasHiddenAncestor { return true }
        guard let window = view.window else { return true }
        if window.isMiniaturized { return true }
        return !window.occlusionState.contains(.visible)
    }

    private var isScrolledIntoHistory: Bool {
        var state = TCScrollbar()
        guard tc_terminal_scrollbar(engine, &state), state.total > state.visible else { return false }
        return state.offset + state.visible < state.total
    }

    private func cancelCompressionTimer(clearPending: Bool = false) {
        TerminalPaneCompressionScheduler.shared.cancel(self)
        if clearPending { compressionPending = false }
    }

    private func scheduleCompressionTimer(after delay: TimeInterval) {
        TerminalPaneCompressionScheduler.shared.schedule(self, after: delay)
    }

    func noteCompressionActivityIfNeeded(forceReschedule: Bool = false) {
        guard !isClosed, !compressionUnsupported else { return }
        var activity: UInt64 = 0
        guard tc_terminal_compression_activity(engine, &activity) else { return }
        let changed = !hasCompressionActivity || activity != lastCompressionActivity
        if changed {
            lastCompressionActivity = activity
            hasCompressionActivity = true
            compressionPending = true
        }
        guard changed || (forceReschedule && compressionPending) else { return }
        guard !searchOpen, (isPaneHiddenOrBackground || !isScrolledIntoHistory) else {
            cancelCompressionTimer()
            return
        }
        let delay = isPaneHiddenOrBackground ? Self.hiddenCompressionIdleDelay : Self.visibleCompressionIdleDelay
        scheduleCompressionTimer(after: delay)
    }

    func handleVisibilityTransitionForCompression() {
        noteCompressionActivityIfNeeded(forceReschedule: true)
    }

    fileprivate func runCompressionStepFromScheduler() {
        guard !isClosed, !compressionUnsupported else { return }
        if searchOpen { return }
        tc_terminal_lock(engine)
        defer { tc_terminal_unlock(engine) }
        var activity: UInt64 = 0
        let hasActivity = tc_terminal_compression_activity(engine, &activity)
        let activityChanged = hasActivity && hasCompressionActivity && activity != lastCompressionActivity
        if activityChanged {
            lastCompressionActivity = activity
            compressionPending = true
        }
        // Stay at 0 Hz while visible and actively scrolled up into history;
        // scrolling back to bottom or hiding the pane will reschedule compression.
        if !isPaneHiddenOrBackground && isScrolledIntoHistory {
            compressionPending = true
            return
        }
        if activityChanged {
            let delay = isPaneHiddenOrBackground ? Self.hiddenCompressionIdleDelay : Self.visibleCompressionIdleDelay
            scheduleCompressionTimer(after: delay)
            return
        }
        if tc_terminal_render_held(engine) {
            compressionPending = true
            scheduleCompressionTimer(after: Self.compressionStepInterval)
            return
        }
        let result = tc_terminal_compress_step(engine)
        if tc_terminal_compression_activity(engine, &activity) {
            lastCompressionActivity = activity
            hasCompressionActivity = true
        }
        switch result {
        case 1: // PENDING
            compressionPending = true
            scheduleCompressionTimer(after: Self.compressionStepInterval)
        case 2: // COMPLETE
            compressionPending = false
        default: // 0 = UNSUPPORTED
            compressionUnsupported = true
            compressionPending = false
        }
    }

    func openSearch() {
        guard !isClosed else { return }
        cancelCompressionTimer()
        view?.resetHistoryScroll()
        recordAltScreenHistorySnapshot(immediate: true)
        if !searchOpen { hasNavigatedSearch = false }
        searchOpen = true
        searchInAlternateScreen = tc_terminal_alternate_screen(engine)
        refreshAgentTranscriptHistoryIfNeeded(force: true)
        searchBar?.refresh()
        updateSearchQuery(searchQuery)
        focusSearch()
    }

    func focusSearch(selectAll: Bool = true) {
        guard searchOpen, let bar = searchBar, bar.presentationEligible, let window = bar.window else { return }
        bar.refresh()
        // Re-focusing an active field makes AppKit select its entire query.
        let editor = bar.field.currentEditor()
        if editor == nil || window.firstResponder !== editor { window.makeFirstResponder(bar.field) }
        if selectAll { bar.field.currentEditor()?.selectAll(nil) }
    }

    func closeSearch() {
        guard searchOpen else { return }
        searchBar?.clearQueryInput()
        searchTimer?.invalidate(); searchTimer = nil
        searchQuery = ""
        searchOpen = false
        hasNavigatedSearch = false
        historyMatches = []
        totalHistoryMatches = 0
        selectedHistoryMatchIndex = nil
        searchInAlternateScreen = false
        tc_terminal_search_end(engine)
        searchState = TerminalSearchState()
        searchBar?.refresh()
        view?.needsDisplay = true
        onSearchClose?()
        noteCompressionActivityIfNeeded(forceReschedule: true)
    }

    func updateSearchQuery(_ query: String) {
        searchTimer?.invalidate(); searchTimer = nil
        searchQuery = query
        selectedHistoryMatchIndex = nil
        guard searchOpen, !isClosed else { return }
        let bytes = Array(query.utf8)
        guard tc_terminal_search_set(engine, bytes, bytes.count) else {
            searchState = TerminalSearchState(failed: true)
            historyMatches = []
            totalHistoryMatches = 0
            view?.needsDisplay = true
            return
        }
        refreshAgentTranscriptHistoryIfNeeded(force: false)
        refreshSearch(forceUIUpdate: true)
    }

    func refreshSearch() {
        refreshSearch(forceUIUpdate: false)
    }

    private func refreshSearch(forceUIUpdate: Bool) {
        searchTimer?.invalidate(); searchTimer = nil
        guard searchOpen, !isClosed else { return }
        let altNow = tc_terminal_alternate_screen(engine)
        if altNow != searchInAlternateScreen { searchInAlternateScreen = altNow }
        var state = TCSearchState()
        var valid = tc_terminal_search_step(engine, &state)
        if valid, !state.busy, state.total > 0, !state.has_selected, selectedHistoryMatchIndex == nil {
            valid = tc_terminal_search_move(engine, true, &state) >= 0
        }
        let snapshot = TerminalSearchState(total: Int(state.total), selected: state.has_selected ? Int(state.selected) : nil,
                                           busy: state.busy, failed: !valid)
        let changed = snapshot != searchState
        if changed { searchState = snapshot }
        let historyChanged = recomputeHistoryMatchesIfNeeded(viewportTotal: snapshot.total)
        if forceUIUpdate || changed || historyChanged {
            searchBar?.refresh()
            view?.needsDisplay = true
        }
        guard valid, !searchQuery.isEmpty, state.busy else { return }
        // Advance busy search at ~60 Hz; once settled, hold zero timers until new
        // PTY output or a grid resize schedules a one-shot refresh on demand.
        let timer = Timer(timeInterval: 0.016, repeats: false) { [weak self] _ in self?.refreshSearch() }
        searchTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func scheduleSearchRefreshIfOpen(delay: TimeInterval = 0.08) {
        guard searchOpen, !isClosed, !searchQuery.isEmpty else { return }
        guard searchTimer == nil else { return }
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in self?.refreshSearch() }
        searchTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func moveSearch(older: Bool) {
        guard searchOpen, !isClosed, !searchState.busy else { return }
        let historyCount = historyMatches.count
        if historyCount > 0 {
            let viewportTotal = searchState.total
            if viewportTotal == 0 {
                let nextIndex: Int
                if let current = selectedHistoryMatchIndex {
                    nextIndex = older
                        ? (current + 1) % historyCount
                        : (current - 1 + historyCount) % historyCount
                } else {
                    nextIndex = older ? 0 : historyCount - 1
                }
                selectedHistoryMatchIndex = nextIndex
                hasNavigatedSearch = true
                searchBar?.refresh()
                return
            }
            if let current = selectedHistoryMatchIndex {
                hasNavigatedSearch = true
                if older {
                    if current + 1 < historyCount {
                        selectedHistoryMatchIndex = current + 1
                        searchBar?.refresh()
                        return
                    }
                    // Wrap from oldest history match back to newest viewport match
                    selectedHistoryMatchIndex = nil
                    var state = TCSearchState()
                    _ = tc_terminal_search_move(engine, true, &state)
                    searchState = TerminalSearchState(total: Int(state.total), selected: state.has_selected ? Int(state.selected) : nil,
                                                      busy: state.busy, failed: false)
                    searchBar?.refresh()
                    view?.needsDisplay = true
                    return
                } else {
                    if current > 0 {
                        selectedHistoryMatchIndex = current - 1
                        searchBar?.refresh()
                        return
                    }
                    // Step back from newest history match into the oldest viewport match
                    selectedHistoryMatchIndex = nil
                    searchBar?.refresh()
                    view?.needsDisplay = true
                    return
                }
            } else if let selected = searchState.selected {
                if older && selected + 1 >= viewportTotal {
                    selectedHistoryMatchIndex = 0
                    hasNavigatedSearch = true
                    searchBar?.refresh()
                    return
                }
                if !older && selected == 0 {
                    selectedHistoryMatchIndex = historyCount - 1
                    hasNavigatedSearch = true
                    searchBar?.refresh()
                    return
                }
            }
        }
        var state = TCSearchState()
        let result = tc_terminal_search_move(engine, older, &state)
        if result >= 0, state.total > 0, state.has_selected { hasNavigatedSearch = true }
        searchState = TerminalSearchState(total: Int(state.total), selected: state.has_selected ? Int(state.selected) : nil,
                                          busy: state.busy, failed: result < 0)
        searchBar?.refresh()
        view?.needsDisplay = true
    }

    func selectHistoryMatch(at index: Int) {
        guard searchOpen, !isClosed, historyMatches.indices.contains(index) else { return }
        selectedHistoryMatchIndex = index
        hasNavigatedSearch = true
        searchBar?.refresh()
    }

    /// Sends wheel-up / PageUp input to an alternate-screen TUI so the user can scroll the TUI
    /// up to inspect earlier content directly on screen.
    func scrollAltScreen(up: Bool, ticks: Int = 5) {
        guard !isClosed, acceptsInput, tc_terminal_alternate_screen(engine) else { return }
        let count = max(1, min(20, ticks))
        if tc_terminal_mouse_tracking(engine) {
            let col = max(1, Int(size.columns) / 2)
            let row = max(1, Int(size.rows) / 2)
            let button = up ? 64 : 65
            let seq = String(repeating: "\u{1B}[<\(button);\(col);\(row)M", count: count)
            send(Data(seq.utf8))
        } else {
            let seq = up ? "\u{1B}[5~" : "\u{1B}[6~"
            send(Data(seq.utf8))
        }
    }

    /// Captures rolling alternate-screen snapshots so text that scrolls out of alt-screen TUIs
    /// (Claude Code, Codex, TRAE, vim, less, tmux) remains searchable via Cmd+F.
    func recordAltScreenHistorySnapshot(immediate: Bool = false) {
        guard !isClosed else { return }
        let inAlt = tc_terminal_alternate_screen(engine)
        if !inAlt {
            if wasInAlternateScreen {
                altScreenHistory.flushCurrentViewportToHistory()
                wasInAlternateScreen = false
            }
            altScreenCaptureTimer?.invalidate()
            altScreenCaptureTimer = nil
            return
        }
        wasInAlternateScreen = true
        if immediate {
            altScreenCaptureTimer?.invalidate()
            altScreenCaptureTimer = nil
            altScreenHistory.recordSnapshot(viewportText: viewportText())
            return
        }
        // Throttle to ~300 ms during output bursts so streaming TUIs incur negligible overhead.
        guard altScreenCaptureTimer == nil else { return }
        let timer = Timer(timeInterval: 0.30, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.altScreenCaptureTimer = nil
            guard !self.isClosed, tc_terminal_alternate_screen(self.engine) else { return }
            self.altScreenHistory.recordSnapshot(viewportText: self.viewportText())
            if self.searchOpen && !self.searchQuery.isEmpty {
                let changed = self.recomputeHistoryMatchesIfNeeded(viewportTotal: self.searchState.total)
                if changed { self.searchBar?.refresh() }
            }
        }
        altScreenCaptureTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    @discardableResult
    private func recomputeHistoryMatchesIfNeeded(viewportTotal: Int) -> Bool {
        let query = searchQuery.trimmingCharacters(in: .newlines)
        guard searchOpen, !query.isEmpty else {
            let had = !historyMatches.isEmpty || totalHistoryMatches != 0 || selectedHistoryMatchIndex != nil
            historyMatches = []
            totalHistoryMatches = 0
            selectedHistoryMatchIndex = nil
            return had
        }
        let inAlt = tc_terminal_alternate_screen(engine)
        // Search history whenever:
        // 1. In Alternate Screen (VT has zero scrollback — search both captured frames & agent transcript), OR
        // 2. A coding agent transcript is available and VT search found 0 matches (e.g. resumed Claude session).
        let useAltCapture = inAlt && !altScreenHistory.lines.isEmpty
        let useTranscript = !cachedTranscriptLines.isEmpty && (inAlt || viewportTotal == 0)
        guard useAltCapture || useTranscript else {
            let had = !historyMatches.isEmpty || totalHistoryMatches != 0 || selectedHistoryMatchIndex != nil
            historyMatches = []
            totalHistoryMatches = 0
            selectedHistoryMatchIndex = nil
            return had
        }
        let result = AltScreenHistorySearcher.search(
            query: query,
            currentViewportText: viewportText(),
            capturedLines: useAltCapture ? altScreenHistory.lines : [],
            transcriptLines: useTranscript ? cachedTranscriptLines : [],
            transcriptAgentName: cachedTranscriptAgentName
        )
        let changed = result.matches != historyMatches || result.totalCount != totalHistoryMatches
        historyMatches = result.matches
        totalHistoryMatches = result.totalCount
        if historyMatches.isEmpty {
            selectedHistoryMatchIndex = nil
        } else if viewportTotal == 0, selectedHistoryMatchIndex == nil {
            selectedHistoryMatchIndex = 0
        } else if let idx = selectedHistoryMatchIndex, idx >= historyMatches.count {
            selectedHistoryMatchIndex = historyMatches.count - 1
        }
        return changed
    }

    private func refreshAgentTranscriptHistoryIfNeeded(force: Bool) {
        guard !isClosed, pid > 0 || foregroundGroup > 0 else { return }
        if !force, let last = lastTranscriptRefreshAt, Date().timeIntervalSince(last) < 2.0 {
            return
        }
        lastTranscriptRefreshAt = Date()
        transcriptLoadGeneration &+= 1
        let gen = transcriptLoadGeneration
        let prog = programName
        let procPID = pid
        let fgGroup = foregroundGroup
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let location = AgentRegistry.locateSession(
                programName: prog,
                pid: procPID,
                foregroundGroup: fgGroup
            ) else {
                return
            }
            let reading = AgentTranscriptTailReader.shared.read(
                location,
                maxTurns: 200,
                includeSummary: false
            )
            let lines = reading?.lines ?? []
            let agentName = location.agent.label
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isClosed, self.transcriptLoadGeneration == gen else { return }
                let changed = self.cachedTranscriptLines != lines || self.cachedTranscriptAgentName != agentName
                self.cachedTranscriptLines = lines
                self.cachedTranscriptAgentName = agentName
                if changed, self.searchOpen, !self.searchQuery.isEmpty {
                    let matchChanged = self.recomputeHistoryMatchesIfNeeded(viewportTotal: self.searchState.total)
                    if matchChanged { self.searchBar?.refresh() }
                }
            }
        }
    }

    /// Creates a frontend-only TerminalPane attached to a live block owned by `fugue-server`.
    /// Closing the frontend detaches without terminating the server's PTY; explicit `close()` destroys the block.
    init(serverClient: FugueServerClient, block: ServerBlockSnapshotDTO, preferGeneratedTitles: Bool = true) throws {
        self.id = block.uuid
        self.preferGeneratedTitles = preferGeneratedTitles
        self.cwd = block.cwd
        self.serverClient = serverClient
        self.serverBlockID = block.block_id
        let prog = block.program_name.isEmpty ? "zsh" : block.program_name
        self.programName = prog
        self.pid = block.pid
        self.foregroundGroup = block.foreground_group
        self.exited = block.exited
        self.lastServerMetaTitle = block.title
        self.title = ProgramIconCatalog.displayName(for: prog)
        let cols = max(UInt16(2), block.cols)
        let rows = max(UInt16(2), block.rows)
        let cw = max(UInt32(1), block.cell_width)
        let ch = max(UInt32(1), block.cell_height)
        self.size = (cols, rows, cw, ch)

        guard let engine = tc_terminal_new(cols, rows) else {
            throw NSError(domain: "Fugue", code: 1, userInfo: [NSLocalizedDescriptionKey: L("Could not create the terminal.")])
        }
        self.engine = engine
        gridArbitrator.host = self
        titleCoordinator.host = self
        // Server's headless VT is the sole authoritative DSR/DA responder.
        tc_terminal_set_reply_enabled(engine, false)
        var initialActivity: UInt64 = 0
        if tc_terminal_compression_activity(engine, &initialActivity) {
            lastCompressionActivity = initialActivity
            hasCompressionActivity = true
        }
        let context = Unmanaged.passUnretained(self).toOpaque()
        tc_terminal_callbacks(engine, context, { context, kind, bytes, count in
            guard let context else { return }
            let pane = Unmanaged<TerminalPane>.fromOpaque(context).takeUnretainedValue()
            let data = bytes.map { Data(bytes: $0, count: count) } ?? Data()
            switch kind {
            case 2: pane.receiveServerOSCTitle(String(decoding: data, as: UTF8.self))
            case 3:
                if let path = TerminalPane.parseOSC7WorkingDirectory(String(decoding: data, as: UTF8.self)),
                   !path.isEmpty, pane.cwd != path {
                    pane.cwd = path
                }
            case 4: pane.sendFirstPromptInput()
            case 5: pane.updateRenderHold(data.first == 1)
            case 6: pane.receiveClipboardWrite(String(decoding: data, as: UTF8.self))
            case 7: pane.onBell?()
            case 8 where data.count == 2: pane.onProgressReport?(Int(data[0]), Int(Int8(bitPattern: data[1])))
            default: break
            }
        }, nil)
        tc_terminal_notification_callback(engine, { context, title, titleCount, body, bodyCount in
            guard let context else { return }
            let pane = Unmanaged<TerminalPane>.fromOpaque(context).takeUnretainedValue()
            guard !pane.isClosed else { return }
            let t = title.map { String(decoding: UnsafeBufferPointer(start: $0, count: titleCount), as: UTF8.self) } ?? ""
            let b = body.map { String(decoding: UnsafeBufferPointer(start: $0, count: bodyCount), as: UTF8.self) } ?? ""
            guard !t.isEmpty || !b.isEmpty else { return }
            pane.onNotification?(TerminalNotification(pane: pane.id, title: t, body: b))
        })

        self.seenStatusKeys = Self.rememberedSeenStatusKeys(for: block.uuid)
        let resolvedProgram = serverHostedProgram(reported: prog, agent: block.agent)
        if resolvedProgram != programName {
            programName = resolvedProgram
            title = ProgramIconCatalog.displayName(for: resolvedProgram)
        }
        applyServerAgentMeta(agent: block.agent, title: block.agent_title)
        agentCommand = block.agent_command
        applyInitialServerTitle(block.title)
        applyServerActivity(block.activity)
        applyServerStatuses(block.statuses)

        self.serverStreamID = subscribe(to: block.block_id, on: serverClient)
    }

    /// Subscribes to block `blockID` on `client`: the server sends its screen as a snapshot, then
    /// its output and its meta. The stream id it is sent on.
    private func subscribe(to blockID: String, on client: FugueServerClient) -> UInt32 {
        client.subscribeBlock(
            blockID: blockID,
            handlers: .init(
                onSnapshot: { [weak self] data, _, snapCols, snapRows in
                    self?.applyServerSnapshot(data, cols: snapCols, rows: snapRows)
                },
                onOutput: { [weak self] _, chunk in
                    self?.receiveServerOutput(chunk)
                },
                onMeta: { [weak self] meta in
                    self?.applyServerMeta(meta)
                }
            )
        )
    }

    /// The server this pane's block runs in was replaced by one that took its terminals over (a
    /// restart that kept them, or the holders a crash left; PTY holders): the pane goes on with
    /// the same block on `client`. It subscribes again, so the server sends the screen as it is
    /// now (the snapshot replaces what the pane showed) and the output from there on; its program
    /// never stopped. Nothing when the pane is closed or `block` is another terminal.
    func rebindServer(to client: FugueServerClient, block: ServerBlockSnapshotDTO) {
        guard !isClosed, let blockID = serverBlockID, blockID == block.block_id else { return }
        if let old = serverClient, old !== client, serverStreamID != 0, old.isConnected {
            old.unsubscribeBlock(blockID: blockID, streamID: serverStreamID)
        }
        serverClient = client
        // Sizes asked of the old server will never be reported back by this one.
        pendingServerResizes.removeAll()
        applyServerSnapshotMeta(block)
        serverStreamID = subscribe(to: blockID, on: client)
    }

    private func applyServerSnapshot(_ data: Data, cols: UInt16, rows: UInt16) {
        guard !isClosed, !data.isEmpty else { return }
        let restored = data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return false }
            return tc_terminal_restore_snapshot(engine, base, raw.count)
        }
        if restored {
            tc_terminal_set_reply_enabled(engine, false)
            if cols > 0 && rows > 0 && (cols != size.columns || rows != size.rows) {
                size.columns = cols
                size.rows = rows
            }
            view?.terminalOutputArrived()
            recordAltScreenHistorySnapshot(immediate: true)
            if searchOpen && !searchQuery.isEmpty {
                updateSearchQuery(searchQuery)
            } else {
                scheduleSearchRefreshIfOpen()
            }
            noteCompressionActivityIfNeeded()
            if Self.isCursorProgram(programName), !usesServerActivity {
                scheduleSynthesizedStatusRefresh(delay: 0.05)
            }
        }
    }

    func receiveServerOutput(_ data: Data) {
        guard !isClosed, !data.isEmpty else { return }
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            tc_terminal_write(engine, base, raw.count)
        }
        #if DEBUG
        DebugRenderProbe.noteOutput(self)
        #endif
        if !outputObservers.isEmpty {
            for observer in outputObservers.values {
                observer(data)
            }
        }
        view?.terminalOutputArrived()
        recordAltScreenHistorySnapshot()
        scheduleSearchRefreshIfOpen()
        noteCompressionActivityIfNeeded()
        // Cursor's CLI reports no status of its own: on a server without activity, its record
        // comes from reading its screen after each redraw, as a local pane's `readOutput` does.
        // A server with activity reads the screen itself.
        if Self.isCursorProgram(programName), !usesServerActivity {
            scheduleSynthesizedStatusRefresh(delay: 0.15)
        }
    }

    static func isKnownShell(_ name: String) -> Bool {
        let normalized = ProgramIconCatalog.normalized(name)
        let trimmed = normalized.hasSuffix(".exe") ? String(normalized.dropLast(4)) : normalized
        return ["sh", "bash", "zsh", "fish", "dash", "ksh", "csh", "tcsh", "nu", "xonsh", "pwsh", "powershell", "cmd"].contains(trimmed)
    }

    static func parseOSC7WorkingDirectory(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.lowercased().hasPrefix("file://") {
            let rest = String(trimmed.dropFirst("file://".count))
            guard let slash = rest.firstIndex(of: "/") else { return nil }
            let rawPath = String(rest[slash...])
            let decoded = rawPath.removingPercentEncoding ?? rawPath
            let bytes = Array(decoded.utf8)
            if bytes.count >= 3,
               bytes[0] == UInt8(ascii: "/"),
               ((bytes[1] >= UInt8(ascii: "A") && bytes[1] <= UInt8(ascii: "Z"))
                || (bytes[1] >= UInt8(ascii: "a") && bytes[1] <= UInt8(ascii: "z"))),
               bytes[2] == UInt8(ascii: ":") {
                return String(decoded.dropFirst())
            }
            return decoded
        }
        return trimmed
    }

    private static func looksLikeShellPromptTitle(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let lower = trimmed.lowercased()
        if lower == "windows powershell" || lower == "administrator: windows powershell"
            || lower == "command prompt" || lower == "administrator: command prompt"
            || lower.hasSuffix("\\powershell.exe") || lower.hasSuffix("\\pwsh.exe") || lower.hasSuffix("\\cmd.exe") {
            return true
        }
        if let colonRange = trimmed.range(of: ":"),
           let atRange = trimmed[..<colonRange.lowerBound].range(of: "@") {
            let userHost = trimmed[..<colonRange.lowerBound]
            if !userHost.contains(" "), atRange.lowerBound > userHost.startIndex {
                let afterColon = trimmed[colonRange.upperBound...].trimmingCharacters(in: .whitespaces)
                if afterColon == "~" || afterColon.hasPrefix("~/") || afterColon.hasPrefix("/")
                    || afterColon.hasPrefix("~\\") || (afterColon.count >= 2 && afterColon.dropFirst().hasPrefix(":")) {
                    return true
                }
            }
        }
        return false
    }

    /// A server-backed pane's title as `fugue-server` reports it, through the same title rules as
    /// a local pane's OSC title. A title that only repeats the program or a shell prompt is none.
    private func applyInitialServerTitle(_ rawTitle: String) {
        if Self.isPlaceholderServerTitle(rawTitle, programName: programName) {
            clearServerOSCTitle()
        } else {
            receiveServerOSCTitle(rawTitle)
        }
    }

    private static func isPlaceholderServerTitle(_ rawTitle: String, programName: String) -> Bool {
        let trimmed = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty
            || ProgramIconCatalog.normalized(trimmed) == ProgramIconCatalog.normalized(programName)
            || (!isKnownShell(programName) && looksLikeShellPromptTitle(trimmed))
    }

    private func clearServerOSCTitle() {
        titleCoordinator.receiveOSCTitle("", programName: programName, foregroundGroup: foregroundGroup,
                                         targetProcess: pid, cwd: cwd, interactiveShell: Self.isKnownShell(programName))
    }

    private func receiveServerOSCTitle(_ value: String) {
        let isShell = Self.isKnownShell(programName) || Self.looksLikeShellPromptTitle(value)
        titleCoordinator.receiveOSCTitle(value, programName: programName, foregroundGroup: foregroundGroup,
                                         targetProcess: pid, cwd: cwd, interactiveShell: isShell)
        if reportedTitle != value { reportedTitle = value }
    }

    func applyServerSnapshotMeta(_ block: ServerBlockSnapshotDTO) {
        applyServerMeta(ServerBlockMetaDTO(
            block_id: block.block_id,
            title: block.title,
            label: block.label,
            program_name: block.program_name,
            cwd: block.cwd,
            pid: block.pid,
            foreground_group: block.foreground_group,
            exited: block.exited,
            statuses: block.statuses,
            activity: block.activity,
            agent: block.agent,
            agent_title: block.agent_title,
            agent_command: block.agent_command
        ))
    }

    func applyServerMeta(_ meta: ServerBlockMetaDTO) {
        guard !isClosed else { return }
        if let ptySize = meta.pty_size {
            applyServerPtySize(columns: ptySize.cols, rows: ptySize.rows)
        }
        let oldProgram = programName
        let oldGroup = foregroundGroup
        let oldMetaTitle = lastServerMetaTitle

        if meta.label != label { label = meta.label }
        if !meta.cwd.isEmpty && meta.cwd != cwd { cwd = meta.cwd }
        pid = meta.pid
        foregroundGroup = meta.foreground_group
        if meta.exited != exited { exited = meta.exited }
        let program = serverHostedProgram(reported: meta.program_name, agent: meta.agent)
        if !program.isEmpty && program != programName {
            programName = program
        }
        applyServerAgentMeta(agent: meta.agent, title: meta.agent_title)
        if meta.agent_command != agentCommand { agentCommand = meta.agent_command }
        lastServerMetaTitle = meta.title
        applyServerActivity(meta.activity)
        applyServerStatuses(meta.statuses)

        let programChanged = programName != oldProgram || foregroundGroup != oldGroup
        if usesServerActivity {
            // The server resolves Cursor's state from its screen; nothing to synthesize here.
        } else if exited != nil {
            clearSynthesizedCursorStatusIfNeeded()
        } else if programChanged, Self.isCursorProgram(programName) || Self.isCursorProgram(oldProgram) {
            // Cursor started (read its screen now) or left the foreground (drop its record).
            refreshSynthesizedProgramStatus(now: Date(), force: true)
        }
        if meta.title != oldMetaTitle {
            if Self.isPlaceholderServerTitle(meta.title, programName: programName) {
                clearServerOSCTitle()
                if reportedTitle != meta.title { reportedTitle = meta.title }
            } else {
                receiveServerOSCTitle(meta.title)
            }
        } else if programChanged {
            // A new foreground program: a title the last one set no longer applies.
            if foregroundGroup != oldGroup || Self.isKnownShell(programName)
                || Self.looksLikeShellPromptTitle(meta.title) {
                clearServerOSCTitle()
            } else {
                titleCoordinator.updateDisplayedTitle()
            }
        }
    }

    /// fugue-server names this block's agent and conversation title (`agent_meta.v1`): the pane
    /// shows them (tab icon and title) instead of resolving its own.
    var usesServerAgentMeta: Bool { serverClient?.supportsAgentMeta == true }

    /// The program name a server-hosted pane shows. With `agent_meta.v1` the server's `agent`
    /// decides which agent runs (its program name, so the same icon and product name); a pane the
    /// server runs no agent in keeps a non-agent program name. Without it, as before.
    private func serverHostedProgram(reported: String, agent: String?) -> String {
        let local = resolveServerHostedProgram(reported: reported)
        guard usesServerAgentMeta else { return local }
        if let agent {
            return Self.programName(forServerAgent: agent) ?? local
        }
        return CodingAgent.detect(programName: local) == nil ? local : reported
    }

    /// Hands the server's agent and conversation title to the title coordinator.
    private func applyServerAgentMeta(agent: String?, title: String?) {
        guard usesServerAgentMeta else { return }
        titleCoordinator.applyServerAgentMeta(agent: agent, title: title, foregroundGroup: foregroundGroup)
    }

    /// The program a server-hosted pane runs. `fugue-server` names it by the kernel's process name,
    /// which for Claude Code's native install is its version ("2.1.337"). A pane hosted on this Mac
    /// resolves its foreground process here as a local pane does (argv[0], then the installed file),
    /// taking the live foreground group too; a remote host's pane keeps what its server reports.
    private func resolveServerHostedProgram(reported: String) -> String {
        guard hostsProcessesOnThisMac, let live = processInfo(cachingCommand: true) else { return reported }
        if live.group > 0 { foregroundGroup = live.group }
        guard !live.name.isEmpty, live.name != "FuguePTYLauncher" else { return reported }
        if !hasObservedRestoredAgentRunning, restoredAgent != nil, CodingAgent.detect(programName: live.name) != nil {
            hasObservedRestoredAgentRunning = true
        }
        return live.name
    }

    /// Takes the server's activity for this block when it is newer (`rev`) than the one shown;
    /// an older or repeated one (a snapshot that crossed a push) is dropped. False when dropped.
    @discardableResult
    func applyServerActivity(_ next: ServerBlockActivityDTO?) -> Bool {
        guard let next, !isClosed else { return false }
        let previous = serverActivity
        if let previous, next.rev <= previous.rev { return false }
        if previous == nil {
            retireLegacyCursorSynthesis()
            // The legacy local dismissals no longer apply: the server owns acknowledge now.
            acknowledgedServerStatuses.removeAll()
        }
        // The seen this Fugue reported holds only for that attention, until the server echoes it.
        if next.seen || next.attentionKey != previous?.attentionKey { reportedSeenAttention = nil }
        serverActivity = next
        onActivityChanged?(previous, next)
        return true
    }

    /// The server took over: Fugue's own Cursor record (synthesized from the screen before the
    /// server's activity arrived) and its timers go.
    private func retireLegacyCursorSynthesis() {
        synthesizedStatusTimer?.invalidate(); synthesizedStatusTimer = nil
        lastSynthesizedStatusGeneration = .max
        guard cursorActivity.noteLeftCursorProgram() else { return }
        var next = statuses
        if next[CursorActivityStateMachine.recordID]?.ownApp == CursorActivityStateMachine.appName {
            next.removeValue(forKey: CursorActivityStateMachine.recordID)
            statuses = ProgramStatus.inheritingApps(next)
        }
    }

    /// The one record that stands for a block's activity in Fugue's activity UI. Its app, title
    /// and message come from the program's own record in the same state when there is one (so
    /// labels and notifications read as before), else from the activity. Idle stands for nothing
    /// unless the program itself reports idle, as with the raw records.
    static func activityStatus(_ activity: ServerBlockActivityDTO, records: [String: ProgramStatus]) -> ProgramStatus? {
        let state = activity.state
        if state == 0 && !records.values.contains(where: { $0.state == 0 }) { return nil }
        let source = records[""].flatMap { $0.state == state ? $0 : nil }
            ?? records.values.filter { $0.state == state }.min { $0.id < $1.id }
        let app = source.map(\.app).flatMap { $0.isEmpty ? nil : $0 } ?? activity.agent ?? ""
        let message = activity.message.isEmpty ? (source?.message ?? "") : activity.message
        return ProgramStatus(
            id: "", state: state, kind: activity.blockedKindCode, progress: -1, app: app, message: message,
            title: source?.title ?? "", ownApp: app, updated: activity.rev, since: activity.since
        )
    }

    func applyServerStatuses(_ remote: [String: ServerProgramStatusDTO]) {
        serverSeenRecords = remote.compactMapValues(\.seen)
        var next: [String: ProgramStatus] = [:]
        for (k, v) in remote {
            // Legacy (no server activity): a report the user dismissed here stays dismissed. With
            // activity the server acknowledges for every client and its records are shown as sent.
            if !usesServerActivity, let ack = acknowledgedServerStatuses[k] {
                if (v.state == 2 || v.state == 4), ack.state == v.state, ack.updatedAtMs == v.updated_at_ms {
                    // User already dismissed this finished/error report locally; do not resurrect it.
                    continue
                }
                acknowledgedServerStatuses.removeValue(forKey: k)
            }
            let existingSameState = statuses[k].flatMap { $0.state == v.state ? $0 : nil }
            let preservedSince = existingSameState?.since ?? Date(timeIntervalSince1970: Double(v.updated_at_ms) / 1000.0)
            let preservedUpdated = existingSameState?.updated ?? UInt64(max(0, v.updated_at_ms))
            next[k] = ProgramStatus(
                id: v.id,
                state: v.state,
                kind: v.kind,
                progress: v.progress,
                app: v.app,
                message: v.message,
                title: v.title,
                ownApp: v.app,
                updated: preservedUpdated,
                since: preservedSince
            )
        }
        // Fugue synthesizes Cursor's record from its screen; fugue-server has no such record, so
        // its updates (every title, foreground or status change) must not drop it. A live report
        // of the server's own for that record means the program reports natively: it takes over.
        let synthesizedID = CursorActivityStateMachine.recordID
        if let native = remote[synthesizedID], native.state == 1 || native.state == 3 {
            if Self.isCursorProgram(programName) {
                cursorActivity.noteProtocolStatusReceived(foregroundGroup: foregroundGroup)
            }
        } else if cursorActivity.hasPublishedRecord,
                  let synthesized = statuses[synthesizedID],
                  synthesized.ownApp == CursorActivityStateMachine.appName {
            next[synthesizedID] = synthesized
        }
        let resolved = ProgramStatus.inheritingApps(next)
        // Reports another client has shown are seen here too, before the statuses go out.
        let seenElsewhere = Set(resolved.filter { serverSeenRecords[$0.key] == true }.values.map(Self.seenKey))
        if !seenElsewhere.isSubset(of: seenStatusKeys) {
            seenStatusKeys.formUnion(seenElsewhere)
            Self.rememberSeenStatusKeys(seenElsewhere, for: id)
        }
        if resolved != statuses { statuses = resolved }
    }

    init(cwd: String, shell: String? = nil, deferredStartup: Bool = false, startup: PTYStartup = .shared, launchCommand: TerminalLaunchCommand? = nil, preferGeneratedTitles: Bool = true,environmentOverrides:[String:String]=[:]) throws {
        self.id = UUID()
        self.preferGeneratedTitles = preferGeneratedTitles
        self.cwd = cwd
        #if DEBUG
        let trace = DebugActionTrace.current
        trace?.mark("terminal.engine.begin")
        #endif
        guard let engine = tc_terminal_new(80, 24) else {
            throw NSError(domain: "Fugue", code: 1, userInfo: [NSLocalizedDescriptionKey: L("Could not create the terminal.")])
        }
        self.engine = engine
        gridArbitrator.host = self
        titleCoordinator.host = self
        var initialActivity: UInt64 = 0
        if tc_terminal_compression_activity(engine, &initialActivity) {
            lastCompressionActivity = initialActivity
            hasCompressionActivity = true
        }
        #if DEBUG
        trace?.mark("terminal.engine.end")
        #endif
        let context = Unmanaged.passUnretained(self).toOpaque()
        tc_terminal_callbacks(engine, context, { context, kind, bytes, count in
            guard let context else { return }
            let pane = Unmanaged<TerminalPane>.fromOpaque(context).takeUnretainedValue()
            let data = bytes.map { Data(bytes: $0, count: count) } ?? Data()
            if Thread.isMainThread {
                pane.handleVTEventOnMain(kind: Int(kind), data: data)
            } else {
                let event: PendingVTEvent?
                switch kind {
                case 1: event = .ptyReply(data)
                case 2: event = .title(String(decoding: data, as: UTF8.self))
                case 3: event = .pwd(String(decoding: data, as: UTF8.self))
                case 4: event = .promptStart
                case 5: event = .renderHold(data.first == 1)
                case 6: event = .clipboardWrite(String(decoding: data, as: UTF8.self))
                case 7: event = .bell
                case 8 where data.count == 2: event = .progress(state: Int(data[0]), value: Int(Int8(bitPattern: data[1])))
                default: event = nil
                }
                if let event {
                    pane.ioState.withLock { $0.enqueue(event) }
                }
            }
        }, { context, state, kind, progress, id, app, message, title in
            guard let context, let id, let app, let message, let title else { return }
            let pane = Unmanaged<TerminalPane>.fromOpaque(context).takeUnretainedValue()
            let record = String(cString: id)
            let ownApp = String(cString: app)
            let messageStr = String(cString: message)
            let titleStr = String(cString: title)
            if Thread.isMainThread {
                pane.applyProgramStatusOnMain(
                    state: Int(state),
                    kind: Int(kind),
                    progress: Int(progress),
                    record: record,
                    ownApp: ownApp,
                    message: messageStr,
                    title: titleStr
                )
            } else {
                let event = PendingVTEvent.status(
                    state: Int(state),
                    kind: Int(kind),
                    progress: Int(progress),
                    id: record,
                    app: ownApp,
                    message: messageStr,
                    title: titleStr
                )
                pane.ioState.withLock { $0.enqueue(event) }
            }
        })
        tc_terminal_notification_callback(engine, { context, title, titleCount, body, bodyCount in
            guard let context else { return }
            let pane = Unmanaged<TerminalPane>.fromOpaque(context).takeUnretainedValue()
            let titleStr = title.map { String(decoding: UnsafeBufferPointer(start: $0, count: titleCount), as: UTF8.self) } ?? ""
            let bodyStr = body.map { String(decoding: UnsafeBufferPointer(start: $0, count: bodyCount), as: UTF8.self) } ?? ""
            guard !titleStr.isEmpty || !bodyStr.isEmpty else { return }
            if Thread.isMainThread {
                guard !pane.isClosed else { return }
                pane.onNotification?(TerminalNotification(pane: pane.id, title: titleStr, body: bodyStr))
            } else {
                pane.ioState.withLock { $0.enqueue(.notification(title: titleStr, body: bodyStr)) }
            }
        })
        let shell = launchCommand?.executable ?? shell ?? ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        #if DEBUG
        trace?.mark("terminal.resource.begin")
        #endif
        let integration = Self.shellIntegrationPath
        #if DEBUG
        trace?.mark("terminal.resource.end")
        trace?.mark("terminal.spawn.begin")
        #endif
        let launcher = Self.ptyBootstrapExecutable
        var environment=ProcessInfo.processInfo.environment
        for key in ["FUGUE_SOCKET","FUGUE_CLI","FUGUE_SESSION","FUGUE_TAB"]{environment.removeValue(forKey:key)}
        environment.merge(Self.controlEnvironment){_,new in new};environment.merge(environmentOverrides){_,new in new}
        let environmentStrings=environment.map{"\($0.key)=\($0.value)"}
        awaitingControllingTTY = launcher != nil
        title = URL(fileURLWithPath: shell).lastPathComponent
        programName = title
        launchedAsShell = (launchCommand == nil)
        if launchCommand == nil,
           let integration, !integration.isEmpty,
           environment["FUGUE_SHELL_INTEGRATION"] != "0" {
            let shellName = URL(fileURLWithPath: shell).lastPathComponent
            let integrationSupported = (shellName == "zsh")
                || (shellName == "bash" && shell != "/bin/bash")
                || (shell == "/bin/sh")
            expectsShellIntegrationPrompt = integrationSupported
        }
        if deferredStartup {
            guard let launcher else {
                throw NSError(domain: "Fugue", code: 2, userInfo: [NSLocalizedDescriptionKey: L("The PTY launcher is missing from this build.")])
            }
            lifecycle = startup.lifecycle
            starting = true
            let request = PTYStartup.Request(launcher: launcher, shell: shell, directory: cwd, paneID: id.uuidString,
                integration: integration, environment: environmentStrings, arguments: launchCommand?.arguments)
            let lifecycle = lifecycle
            startupTicket = startup.start(request) { [weak self] result in
                guard let self, !self.isClosed else {
                    if case let .opened(fd, child) = result { lifecycle.close(fd: fd, child: child) }
                    if case let .discard(fd, child, _) = result { lifecycle.close(fd: fd, child: child) }
                    return
                }
                self.startupTicket = nil
                switch result {
                case let .opened(fd, child): self.attachPTY(fd, child: child)
                case let .failed(error):
                    self.failStartup(error, directory: cwd)
                case let .discard(fd, child, error):
                    lifecycle.close(fd: fd, child: child)
                    self.failStartup(error, directory: cwd)
                case .cancelled: self.starting = false; self.cancelPendingFirstPromptInput(); self.discardPendingInput()
                }
            }
            #if DEBUG
            trace?.mark("terminal.startup.scheduled")
            #endif
            return
        }
        if let launchCommand {
            let request = PTYStartup.Request(launcher: launcher, shell: shell, directory: cwd, paneID: id.uuidString,
                integration: integration, environment: environmentStrings, arguments: launchCommand.arguments)
            switch PTYStartup.launch(request) {
            case let .opened(descriptor, child): fd = descriptor; pid = child
            case let .discard(descriptor, child, error): lifecycle.close(fd: descriptor, child: child); errno = error
            case let .failed(error): errno = error
            case .cancelled: errno = ECANCELED
            }
        } else {
            var pointers=environmentStrings.map{strdup($0)}
            defer{pointers.forEach{free($0)}}
            if pointers.allSatisfy({$0 != nil}){pointers.append(nil);fd=pointers.withUnsafeBufferPointer{tc_spawn_integrated_with_environment(launcher,shell,cwd,id.uuidString,80,24,integration,$0.baseAddress,&pid)}}else{fd = -1;errno=ENOMEM}
        }
        #if DEBUG
        trace?.mark("terminal.spawn.end")
        #endif
        guard fd >= 0 else {
            tc_terminal_callbacks(engine, nil, nil, nil)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSLocalizedDescriptionKey: L(format: "Could not open a shell in %@.", cwd)])
        }
        attachPTY(fd, child: pid)
        #if DEBUG
        trace?.mark("terminal.ready")
        #endif
    }

    deinit { detach(); tc_terminal_free(engine) }

    private func attachPTY(_ descriptor: Int32, child: Int32) {
        fd = descriptor; pid = child; starting = false
        _ = tc_resize_pty_cells(fd, size.columns, size.rows, size.cellWidth, size.cellHeight)
        let queue = DispatchQueue(
            label: "local.fugue.pty-io.\(id.uuidString.prefix(8))",
            qos: .userInteractive,
            target: Self.ptyIORootQueue
        )
        queue.setSpecific(key: Self.ioQueueSpecificKey, value: ObjectIdentifier(self))
        ptyIOQueue = queue
        let handoff = PTYDescriptorHandoff()
        descriptorHandoff = handoff
        let hasRaw = !outputObservers.isEmpty
        ioState.withLock {
            $0.fd = descriptor
            $0.closed = false
            $0.hasRawOutputObservers = hasRaw
        }
        let readSource = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        readSource.setCancelHandler {
            handoff.markSourceCancelled()
        }
        readSource.setEventHandler { [weak self, weak readSource] in
            self?.readOutputOnIOQueue(finalDrain: false, readSource: readSource)
        }
        source = readSource; readSource.resume()
        if child > 0 {
            let exitSource = DispatchSource.makeProcessSource(identifier: child, eventMask: .exit, queue: .main)
            exitSource.setEventHandler { [weak self] in self?.checkChildExit() }
            processExitSource = exitSource
            exitSource.resume()
            TerminalPaneProcessMonitor.shared.register(self)
        }
        if firstPromptInput != nil, firstPromptTimer == nil {
            scheduleFirstPromptFallbackTimer(delay: firstPromptFallbackDelay)
        }
        drainInput(); scheduleInputDrain()
        // Fast-exiting commands (e.g. `/usr/bin/true`) can exit before the kernel exit source arms.
        checkChildExit()
    }

    private func failStartup(_ error: Int32, directory: String) {
        starting = false; exited = 127; cancelPendingFirstPromptInput(); discardPendingInput()
        onStartupFailure?(L(format: "Could not open a shell in %@: %@", directory, String(cString: strerror(error))))
    }

    static var shellIntegrationPath: String? {
        FugueResources.bundle?.path(forResource:"startup",ofType:"bash",inDirectory:"ShellIntegration")
    }

    static let ptyBootstrapExecutable: String? = {
        let executable = Bundle.main.bundleURL.pathExtension == "app" ?
            Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/FuguePTYLauncher") :
            Bundle.module.bundleURL.deletingLastPathComponent().appendingPathComponent("FuguePTYLauncher")
        guard FileManager.default.isExecutableFile(atPath: executable.path) else { return nil }
        return executable.path
    }()

    /// The home directory path, recomputed only when `$HOME` changes: building it from the process
    /// environment and the password database costs ~40 µs, and every header, tab and palette row asks.
    private static let homePathLock = OSAllocatedUnfairLock<Void>()
    private static var homePathCache: (home: String?, path: String)?
    private static func homePath() -> String {
        let raw = getenv("HOME").map { String(cString: $0) }
        homePathLock.lock(); defer { homePathLock.unlock() }
        if let cached = homePathCache, cached.home == raw { return cached.path }
        let path = FugueStateDirectory.effectiveHomeDirectoryURL().path
        homePathCache = (raw, path)
        return path
    }
    private let displayPathCache = OSAllocatedUnfairLock<(cwd: String, home: String, value: String)?>(initialState: nil)
    var displayPath: String {
        let currentCWD = cwd
        // A remote host's paths abbreviate against its home directories, not this Mac's.
        if let serverClient, serverClient.remoteHostID != nil { return abbreviatedPath(currentCWD) }
        let home = Self.homePath()
        if let cached = displayPathCache.withLock({ $0 }), cached.cwd == currentCWD, cached.home == home {
            return cached.value
        }
        let value = LocalPathCatalog.abbreviated(currentCWD, home: home)
        displayPathCache.withLock { $0 = (currentCWD, home, value) }
        return value
    }

    func abbreviatedPath(_ directory: String) -> String {
        if let serverClient, serverClient.remoteHostID != nil {
            return LocalPathCatalog.abbreviated(directory, remoteHomes: serverClient.remoteHomeDirectories())
        }
        return LocalPathCatalog.abbreviated(directory, home: Self.homePath())
    }
    /// True while the pane shows the title its program reported (Claude Code's
    /// "Claude Code") rather than the generated "program directory" title.
    @Published private(set) var titleIsReported = false
    /// The directory shown after the title: Build 1853 hides it beside reported titles of
    /// regular programs, whereas coding agents (`claude`, `codex`, `agy`, ...) always show
    /// `<Session Title> <gray path>` consistently across tabs, sidebar rows, and pane headers.
    var titlePath: String {
        if titleCoordinator.hasActiveRestoredTitleSeed { return displayPath }
        let activeOSC = titleCoordinator.activeOSCTitle(forGroup: foregroundGroup)
        return (titleIsReported && !AgentTitleNormalizer.showsDirectoryBesideReportedTitle(programName: programName, oscTitle: activeOSC)) ? "" : displayPath
    }

    var hasRestoredTitleSeed: Bool { titleCoordinator.hasActiveRestoredTitleSeed }

    func seedRestoredAgentTitle(_ restoredTitle: String, agent: CodingAgent) {
        guard !isClosed else { return }
        titleCoordinator.seedRestoredAgentTitle(restoredTitle, agent: agent)
    }

    func currentDirectory() -> String {
        guard let info = processInfo(cachingCommand: true), !info.directory.isEmpty else { return cwd }
        if info.interactiveShell, info.directory != cwd { cwd = info.directory }
        return info.directory
    }

    private var cachedAttention: ProgramStatus?
    private var cachedTabAttention: ProgramStatus?
    private var cachedTabAttentionSummary = ""
    private var cachedAttentionSummary = ""
    private var cachedUnseenStatus: ProgramStatus?
    private var cachedIsWorking = false
    private var cachedBackgroundPhase: BackgroundWorkPhase?
    private var cachedActivityStatus: ProgramStatus?

    /// The record that stands for the server's activity (nil when idle or on an older server).
    var activityStatus: ProgramStatus? { cachedActivityStatus }

    /// Server activity in an attention phase (done, blocked, error) no client has shown yet.
    var activityUnread: Bool {
        guard let serverActivity else { return false }
        return serverActivity.isUnread && reportedSeenAttention != serverActivity.attentionKey
    }

    /// The records Fugue's activity UI reads (Activity, the sidebar, the dock badge, close
    /// confirmation): with server activity, the one record that stands for the block; otherwise
    /// the program's raw records (legacy). "Show each process" still lists the raw records.
    var activityRecords: [String: ProgramStatus] {
        guard usesServerActivity else { return statuses }
        return cachedActivityStatus.map { [$0.id: $0] } ?? [:]
    }

    /// "Show each process" in Activity: the program's raw records (subagents, shells), with the
    /// block's own record standing for the server's activity, so its row has the server's state
    /// (a dialog on screen, a question in the log) and age. Legacy: the raw records.
    var activityProcessRecords: [String: ProgramStatus] {
        guard usesServerActivity else { return statuses }
        var records = statuses
        records.removeValue(forKey: "")
        if let status = cachedActivityStatus { records[status.id] = status }
        return records
    }

    /// Server activity: every cache is a view of it, filtered by the user's per-state preferences.
    private func rebuildActivityCaches(_ activity: ServerBlockActivityDTO) {
        let prefs = tabActivityPreferences
        let status = Self.activityStatus(activity, records: statuses)
        cachedActivityStatus = status
        cachedAttention = status.flatMap { prefs.enables($0.state) ? $0 : nil }
        cachedAttentionSummary = cachedAttention.map { $0.state == 0 ? "" : $0.stateLabel } ?? ""
        cachedTabAttention = status.flatMap { prefs.showsTabStatus($0.state) ? $0 : nil }
        cachedTabAttentionSummary = cachedTabAttention?.stateLabel ?? ""
        cachedUnseenStatus = activityUnread ? cachedTabAttention : nil
        cachedIsWorking = activity.state == 1 && prefs.showsTabStatus(1)
        cachedBackgroundPhase = cachedIsWorking ? activity.backgroundPhase : nil
    }

    private func rebuildStatusCaches() {
        if let serverActivity {
            rebuildActivityCaches(serverActivity)
            return
        }
        cachedActivityStatus = nil
        guard !statuses.isEmpty else {
            cachedAttention = nil
            cachedTabAttention = nil
            cachedTabAttentionSummary = ""
            cachedAttentionSummary = ""
            cachedUnseenStatus = nil
            cachedIsWorking = false
            cachedBackgroundPhase = nil
            return
        }
        var bestAttention: ProgramStatus?
        var nonIdleAttentionCount = 0
        var bestTabAttention: ProgramStatus?
        var tabAttentionCount = 0
        var bestUnseen: ProgramStatus?
        var sawWorking = false
        let prefs = tabActivityPreferences
        let showsWorking = prefs.showsTabStatus(1)

        func isHigherPriority(_ lhs: ProgramStatus, than rhs: ProgramStatus) -> Bool {
            lhs.priority == rhs.priority ? lhs.id < rhs.id : lhs.priority < rhs.priority
        }

        for status in statuses.values {
            let state = status.state
            if prefs.enables(state) {
                if let current = bestAttention {
                    if isHigherPriority(status, than: current) { bestAttention = status }
                } else {
                    bestAttention = status
                }
                if state != 0 { nonIdleAttentionCount += 1 }
            }
            if prefs.showsTabStatus(state) {
                tabAttentionCount += 1
                if let current = bestTabAttention {
                    if isHigherPriority(status, than: current) { bestTabAttention = status }
                } else {
                    bestTabAttention = status
                }
                if (state == 2 || state == 3 || state == 4),
                   !seenStatusKeys.contains(Self.seenKey(status)) {
                    if let current = bestUnseen {
                        if isHigherPriority(status, than: current) { bestUnseen = status }
                    } else {
                        bestUnseen = status
                    }
                }
            }
            if state == 1 && showsWorking {
                sawWorking = true
            }
        }

        cachedAttention = bestAttention
        cachedTabAttention = bestTabAttention
        if let tabStatus = bestTabAttention {
            let extra = tabAttentionCount - 1
            cachedTabAttentionSummary = tabStatus.stateLabel + (extra > 0 ? " +\(extra)" : "")
        } else {
            cachedTabAttentionSummary = ""
        }
        if let attStatus = bestAttention, attStatus.state != 0 {
            let extra = nonIdleAttentionCount - 1
            cachedAttentionSummary = attStatus.stateLabel + (extra > 0 ? " +\(extra)" : "")
        } else {
            cachedAttentionSummary = ""
        }
        cachedUnseenStatus = bestUnseen
        cachedIsWorking = bestTabAttention?.state == 1 || sawWorking
        cachedBackgroundPhase = cachedIsWorking ? Self.backgroundPhase(statuses) : nil
    }

    /// Whether the agent's own turn is over or on hold while work it started runs (Claude Code
    /// waiting on its subagents, shells left running after its turn), read from the records
    /// exactly as Fugue Agents reads them. The tab still shows the working dots.
    static func backgroundPhase(_ statuses: [String: ProgramStatus]) -> BackgroundWorkPhase? {
        BackgroundWorkClassifier.restingPhase(statuses.mapValues {
            BackgroundStatusRecord(id: $0.id, state: $0.state, app: $0.app, message: $0.message, title: $0.title,
                                   updatedAtMs: Int64(min(UInt64(Int64.max), $0.updated)))
        })
    }

    var attention: ProgramStatus? { cachedAttention }
    var tabAttention: ProgramStatus? { cachedTabAttention }
    var tabAttentionSummary: String { cachedTabAttentionSummary }
    var attentionSummary: String { cachedAttentionSummary }

    /// Reports the user has had on screen. Build 1853 marks a tab with a dot on its icon only
    /// for a Blocked, Done or Error report that arrived while the tab was out of view.
    private static let seenCacheLock = NSLock()
    private static var rememberedSeenStatuses: [UUID: Set<String>] = [:]
    static func rememberedSeenStatusKeys(for blockID: UUID) -> Set<String> {
        seenCacheLock.lock(); defer { seenCacheLock.unlock() }
        return rememberedSeenStatuses[blockID] ?? []
    }
    static func rememberSeenStatusKeys(_ keys: Set<String>, for blockID: UUID) {
        guard !keys.isEmpty else { return }
        seenCacheLock.lock(); defer { seenCacheLock.unlock() }
        rememberedSeenStatuses[blockID, default: []].formUnion(keys)
    }
    static func clearRememberedSeenStatusKeys(for blockID: UUID) {
        seenCacheLock.lock(); defer { seenCacheLock.unlock() }
        rememberedSeenStatuses.removeValue(forKey: blockID)
    }

    @Published private(set) var seenStatusKeys: Set<String> = [] {
        didSet { rebuildStatusCaches() }
    }
    private static func seenKey(_ status: ProgramStatus) -> String {
        "\(status.id)|\(status.state)|\(status.since.timeIntervalSinceReferenceDate)"
    }
    /// fugue-server's `seen` for each report, by record id; empty from a server that predates it.
    private(set) var serverSeenRecords: [String: Bool] = [:]
    /// Server-reported finished/error records explicitly dismissed via `acknowledge()`, keyed by
    /// record id, so subsequent `BlockMeta` updates do not resurrect them until a newer report arrives.
    private var acknowledgedServerStatuses: [String: (state: Int, updatedAtMs: Int64)] = [:]

    /// Whether report `id` has been shown on some client: fugue-server's word for its own reports.
    /// The Cursor record Fugue synthesizes on a server-hosted pane is not the server's, so for it
    /// this says whether Fugue has had it on screen; nil when nothing is known.
    func reportSeen(_ id: String) -> Bool? {
        if let seen = serverSeenRecords[id] { return seen }
        guard isServerBacked, id == CursorActivityStateMachine.recordID, cursorActivity.hasPublishedRecord,
              let status = statuses[id], status.ownApp == CursorActivityStateMachine.appName else { return nil }
        return seenStatusKeys.contains(Self.seenKey(status))
    }

    /// Marks the reports seen here. `reportingToServer` also tells fugue-server, so every client
    /// (Fugue Agents, other Macs, the mobile page) clears its dot: only when the user is looking.
    func markStatusesSeen(reportingToServer: Bool = true) {
        if let activity = serverActivity {
            // Seen is the server's, one flag per attention: it is reported only while the user
            // looks, and every client (this one too) clears its dot from the server's answer.
            guard reportingToServer, let serverClient, let serverBlockID else { return }
            let rawUnseen = statuses.contains { (2...4).contains($0.value.state) && serverSeenRecords[$0.key] == false }
            let activityUnread = activity.isUnread && reportedSeenAttention != activity.attentionKey
            guard activityUnread || rawUnseen else { return }
            if activityUnread {
                reportedSeenAttention = activity.attentionKey
                rebuildStatusCaches()
            }
            for key in statuses.keys where serverSeenRecords[key] == false { serverSeenRecords[key] = true }
            serverClient.markBlockSeen(blockID: serverBlockID)
            return
        }
        let keys = Set(statuses.values.map(Self.seenKey))
        let merged = isServerBacked ? seenStatusKeys.union(keys) : keys
        if merged != seenStatusKeys { seenStatusKeys = merged }
        if isServerBacked && !keys.isEmpty {
            Self.rememberSeenStatusKeys(keys, for: id)
        }
        guard reportingToServer, let serverClient, let serverBlockID else { return }
        let unseen = statuses.filter { (2...4).contains($0.value.state) && serverSeenRecords[$0.key] == false }
        guard !unseen.isEmpty else { return }
        for key in unseen.keys { serverSeenRecords[key] = true }
        serverClient.markBlockSeen(blockID: serverBlockID)
    }
    var unseenStatus: ProgramStatus? { cachedUnseenStatus }
    /// True when this pane holds at least one `Done` (`state == 2`) status that has not been
    /// viewed on screen (`markStatusesSeen`) or acknowledged (`acknowledge`).
    var hasUnseenDoneStatus: Bool {
        statuses.values.contains { $0.state == 2 && !seenStatusKeys.contains(Self.seenKey($0)) }
    }
    var isWorking: Bool { cachedIsWorking }
    /// While working: what the dots stand for when only background work keeps the tab working
    /// (nil: the agent itself works).
    var backgroundPhase: BackgroundWorkPhase? { cachedBackgroundPhase }

    /// The user acted in the pane (a click, a key): a done or error report is dealt with. With
    /// server activity the server drops it for every client: typed input reaches the server and
    /// acknowledges there, a click is told with `block.acknowledge`.
    func acknowledge(fromKeyboard: Bool = false) {
        if let activity = serverActivity {
            guard !fromKeyboard, activity.state == 2 || activity.state == 4,
                  let serverClient, let serverBlockID else { return }
            serverClient.acknowledgeBlock(blockID: serverBlockID)
            return
        }
        cursorActivity.noteAcknowledged()
        markStatusesSeen(reportingToServer: true)
        for (k, st) in statuses where st.state == 2 || st.state == 4 {
            acknowledgedServerStatuses[k] = (state: st.state, updatedAtMs: Int64(st.updated))
        }
        statuses = statuses.filter { $0.value.state != 2 && $0.value.state != 4 }
    }
    private func clearTransientStatus() {
        let clearedSynthesized = cursorActivity.noteLeftCursorProgram()
        synthesizedStatusTimer?.invalidate(); synthesizedStatusTimer = nil
        lastSynthesizedStatusGeneration = .max
        var next = statuses
        if clearedSynthesized { next.removeValue(forKey: CursorActivityStateMachine.recordID) }
        next = next.filter { $0.value.state == 2 || $0.value.state == 4 }
        if next != statuses { statuses = next }
    }

    private func handleVTEventOnMain(kind: Int, data: Data) {
        switch kind {
        case 1: send(data, userInitiated: false)
        case 2:
            receiveTitle(String(decoding: data, as: UTF8.self))
        case 3:
            if let url = URL(string: String(decoding: data, as: UTF8.self)), url.isFileURL { cwd = url.path }
        case 4:
            if !hasObservedShellPrompt { hasObservedShellPrompt = true }
            clearTransientStatus()
            sendFirstPromptInput()
            TerminalPaneProcessMonitor.shared.noteActivity(for: self)
        case 5: updateRenderHold(data.first == 1)
        case 6: receiveClipboardWrite(String(decoding: data, as: UTF8.self))
        case 7: onBell?()
        case 8 where data.count == 2: onProgressReport?(Int(data[0]), Int(Int8(bitPattern: data[1])))
        default: break
        }
    }

    private func applyProgramStatusOnMain(
        state: Int,
        kind: Int,
        progress: Int,
        record: String,
        ownApp: String,
        message: String,
        title: String
    ) {
        let hadSynthesized = cursorActivity.noteProtocolStatusReceived(foregroundGroup: foregroundGroup)
        synthesizedStatusTimer?.invalidate(); synthesizedStatusTimer = nil
        let now = Date()
        var effectiveState = state
        var effectiveKind = kind
        var effectiveProgress = progress
        var effectiveMessage = message
        if restoredOnLaunch && effectiveState == 2 {
            let sustainedWork = restoredWorkingSince.map {
                now.timeIntervalSince($0) >= restoredDoneMinimumWorkingDuration
            } ?? false
            if sustainedWork {
                clearRestoredOnLaunch()
            } else {
                // Historical/startup `done` emitted while restoring a prior session is not a newly
                // completed task: treat it as `idle` so it neither chimes, notifies, nor badges.
                effectiveState = 0
                effectiveKind = 0
                effectiveProgress = -1
                effectiveMessage = ""
            }
        }
        var next = statuses
        if hadSynthesized { next.removeValue(forKey: CursorActivityStateMachine.recordID) }
        if effectiveState == 5 {
            next = next.filter { !record.isEmpty && $0.key != record && !$0.key.hasPrefix(record + "/") }
        } else {
            statusSequence &+= 1
            if next.count >= 256 && next[record] == nil,
               let stale = next.values.min(by: { $0.updated < $1.updated }) { next.removeValue(forKey: stale.id) }
            let since = next[record].flatMap { $0.state == effectiveState ? $0.since : nil } ?? now
            next[record] = ProgramStatus(id: record, state: effectiveState, kind: effectiveKind, progress: effectiveProgress,
                                         app: ownApp, message: effectiveMessage, title: title,
                                         ownApp: ownApp, updated: statusSequence, since: since)
        }
        if restoredOnLaunch {
            if next.values.contains(where: { $0.state == 1 }) {
                if restoredWorkingSince == nil { restoredWorkingSince = now }
            } else {
                restoredWorkingSince = nil
            }
        }
        statuses = ProgramStatus.inheritingApps(next)
    }

    /// Background serial `ptyIOQueue`: coalesces non-blocking `Darwin.read` syscalls into 32 KB
    /// chunks outside the terminal lock, parses VT off `@MainActor`, yields cleanly between chunks
    /// whenever UI rendering/input awaits the terminal lock, and coalesces main-thread notifications.
    private func readOutputOnIOQueue(finalDrain: Bool, readSource: DispatchSourceRead?) {
        let initial: (fd: Int32, closed: Bool) = ioState.withLock { ($0.fd, $0.closed) }
        guard !initial.closed, initial.fd >= 0 else { return }
        let currentFD = initial.fd
        let chunkCapacity = 32 * 1024
        let byteBudget = finalDrain ? (4 * 1024 * 1024) : (256 * 1024)
        var total = 0
        var sawEOF = false

        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: chunkCapacity) { chunkBuf in
            guard let base = chunkBuf.baseAddress else { return }
            while total < byteBudget {
                if !finalDrain && total > 0 && tc_terminal_has_ui_waiters(engine) {
                    break
                }
                if total > 0 && ioState.withLock({ $0.closed }) {
                    return
                }
                // Raw output observers are owed every byte, so a backlog main has not taken stops the
                // reads rather than growing or being cut: the program waits in its write until main drains.
                if !finalDrain, let readSource, ioState.withLock({ s in
                    guard !s.closed, !s.readPaused, !readSource.isCancelled,
                          s.pendingRawBytes.count >= Self.maxPendingRawOutputBytes else { return false }
                    s.readPaused = true
                    readSource.suspend()
                    return true
                }) {
                    break
                }
                var chunkUsed = 0
                let chunkLimit = min(chunkCapacity, byteBudget - total)
                while chunkUsed < chunkLimit {
                    let n = Darwin.read(currentFD, base.advanced(by: chunkUsed), chunkLimit - chunkUsed)
                    if n > 0 {
                        chunkUsed += n
                    } else if n == 0 || (n < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
                        sawEOF = true
                        break
                    } else if errno != EINTR {
                        break
                    }
                }
                if chunkUsed > 0 {
                    let chunkLen = chunkUsed
                    tc_terminal_write_background(engine, base, chunkLen)
                    total += chunkLen
                    let needsRaw = ioState.withLock { $0.hasRawOutputObservers && !$0.closed }
                    let rawChunk: Data? = needsRaw ? Data(bytes: base, count: chunkLen) : nil
                    ioState.withLock { s in
                        guard !s.closed else { return }
                        s.pendingBytesCount += chunkLen
                        if let rawChunk, s.hasRawOutputObservers {
                            s.pendingRawBytes.append(rawChunk)
                        }
                    }
                }
                if sawEOF || chunkUsed == 0 {
                    break
                }
            }
        }

        if sawEOF {
            readSource?.cancel()
        }

        let eofReached = sawEOF
        let shouldScheduleMain: Bool = ioState.withLock { s in
            guard !s.closed else { return false }
            if eofReached { s.sawEOF = true }
            if !finalDrain && (s.pendingBytesCount > 0 || s.sawEOF || !s.pendingEvents.isEmpty) && !s.mainDrainScheduled {
                s.mainDrainScheduled = true
                return true
            }
            return false
        }
        if shouldScheduleMain {
            DispatchQueue.main.async { [weak self] in
                self?.drainIOBatchOnMain()
            }
        }
    }

    /// Main thread: replays coalesced VT callbacks, observers, and view wakeups produced off-main.
    private func drainIOBatchOnMain(checkExit: Bool = true) {
        // Last, so reads paused for the raw backlog restart only once this drain has delivered it.
        defer { resumePausedReads() }
        let batch: (total: Int, rawBytes: Data, events: PendingVTEvents, sawEOF: Bool, closed: Bool) = ioState.withLock { s in
            s.mainDrainScheduled = false
            if s.closed {
                s.pendingBytesCount = 0
                s.pendingRawBytes = Data()
                s.pendingEvents = PendingVTEvents()
                s.sawEOF = false
                return (0, Data(), PendingVTEvents(), false, true)
            }
            let total = s.pendingBytesCount
            s.pendingBytesCount = 0
            let rawBytes = s.pendingRawBytes
            if !rawBytes.isEmpty { s.pendingRawBytes = Data() }
            let events = s.pendingEvents
            if !events.isEmpty { s.pendingEvents = PendingVTEvents() }
            let sawEOF = s.sawEOF
            s.sawEOF = false
            return (total, rawBytes, events, sawEOF, false)
        }
        guard !batch.closed, !isClosed else { return }
        if !batch.events.isEmpty {
            readingOutput = true
            defer { readingOutput = false }
            for event in batch.events.replay {
                guard !isClosed else { return }
                switch event {
                case let .ptyReply(data):
                    send(data, userInitiated: false)
                case let .title(str):
                    receiveTitle(str)
                case let .pwd(str):
                    if let url = URL(string: str), url.isFileURL { cwd = url.path }
                case .promptStart:
                    if !hasObservedShellPrompt { hasObservedShellPrompt = true }
                    clearTransientStatus()
                    sendFirstPromptInput()
                    TerminalPaneProcessMonitor.shared.noteActivity(for: self)
                case let .renderHold(held):
                    updateRenderHold(held)
                case let .clipboardWrite(str):
                    receiveClipboardWrite(str)
                case .bell:
                    onBell?()
                case let .progress(state, value):
                    onProgressReport?(state, value)
                case let .status(state, kind, progress, id, app, message, title):
                    applyProgramStatusOnMain(
                        state: state,
                        kind: kind,
                        progress: progress,
                        record: id,
                        ownApp: app,
                        message: message,
                        title: title
                    )
                case let .notification(title, body):
                    onNotification?(TerminalNotification(pane: id, title: title, body: body))
                }
            }
        }
        if !batch.rawBytes.isEmpty && !outputObservers.isEmpty {
            for observer in outputObservers.values {
                observer(batch.rawBytes)
            }
        }
        if batch.total > 0 && !outputActivityObservers.isEmpty {
            for observer in outputActivityObservers.values {
                observer()
            }
        }
        if batch.total > 0, !isClosed {
            let now = Date()
            lastOutputAt = now
            lastActivityAt = now
            TerminalPaneProcessMonitor.shared.noteActivity(for: self)
            view?.terminalOutputArrived()
            recordAltScreenHistorySnapshot()
            scheduleSearchRefreshIfOpen()
            noteCompressionActivityIfNeeded()
            if Self.isCursorProgram(programName) {
                scheduleSynthesizedStatusRefresh(delay: 0.15)
            }
        }
        if batch.sawEOF, checkExit, !isClosed {
            checkChildExit()
        }
    }

    private func resumePausedReads() {
        guard let source else { return }
        let paused = ioState.withLock { s in
            defer { s.readPaused = false }
            return s.readPaused
        }
        if paused { source.resume() }
    }

    /// Cancels the read source. One suspended for backpressure is resumed too: its cancel handler,
    /// which lets the descriptor close, only runs on a resumed source.
    private func cancelReadSource() {
        guard let source else { return }
        let paused = ioState.withLock { s in
            defer { s.readPaused = false }
            source.cancel()
            return s.readPaused
        }
        if paused { source.resume() }
        self.source = nil
    }

    private func updateRenderHold(_ held: Bool) {
        if !held {
            renderHoldActive = false
            // A hidden pane keeps the render state its hold needed until its frames stop (the
            // same timer frees it), instead of allocating and freeing it with every frame.
            renderHoldTimer?.fireDate = tc_terminal_render_state_lingers(engine)
                ? Date(timeIntervalSinceNow: Self.lingeringRenderStateDelay) : .distantFuture
            // When released outside readOutput (e.g. 1 s watchdog timeout or explicit override),
            // wake the view via incremental dirty-row invalidation rather than forcing full redraw.
            if !readingOutput && !isClosed {
                view?.terminalOutputArrived()
            }
            if !isClosed, Self.isCursorProgram(programName) {
                scheduleSynthesizedStatusRefresh(delay: 0.05)
            }
            return
        }
        guard !isClosed else { return }
        renderHoldActive = true
        let deadline = Date(timeIntervalSinceNow: 1.0)
        if let timer = renderHoldTimer, timer.isValid {
            timer.fireDate = deadline
            return
        }
        // Reuse a single repeating timer parked at .distantFuture between holds so 60 Hz
        // BSU/ESU TUI streams allocate 0 Timers/sec.
        let timer = Timer(fire: deadline, interval: 3600, repeats: true) { [weak self] _ in
            guard let self, !self.isClosed else { return }
            self.renderHoldTimer?.fireDate = .distantFuture
            guard self.renderHoldActive else {
                // No hold: the timer was left running to free a hidden pane's lingering render state.
                tc_terminal_release_lingering_render_state(self.engine)
                return
            }
            self.renderHoldActive = false
            tc_terminal_release_render_hold(self.engine)
        }
        renderHoldTimer = timer
        // A crashed program must not freeze the screen, even during native tracking.
        RunLoop.main.add(timer, forMode: .common)
    }

    private var firstPromptInput: Data?
    private var firstPromptTimer: Timer?
    private var firstPromptFallbackDelay: TimeInterval = 5
    private var firstPromptAwaitingShellReturn = false
    /// Types `line` and Return once the shell draws its first prompt (OSC 133;A from Fugue's shell
    /// integration), so the line runs with the user's own PATH and the shell stays when it exits.
    /// Shells without the integration get it after `fallback` seconds once the PTY is attached,
    /// and only while an interactive shell is in the foreground: a startup command such as tmux
    /// or an agent never receives it, while an interactive shell still finishing slow init (or
    /// waiting on a macOS TCC dialog) keeps the command armed for its first prompt.
    func typeAtFirstPrompt(_ line: String, fallback: TimeInterval = 5) {
        guard !isClosed, !line.isEmpty else { return }
        firstPromptInput = Data((line + "\r").utf8)
        firstPromptFallbackDelay = max(0, fallback)
        firstPromptAwaitingShellReturn = false
        firstPromptTimer?.invalidate(); firstPromptTimer = nil
        // A server-hosted shell may have drawn its first prompt before this pane subscribed.
        if (fd >= 0 || hostsProcessesOnThisMac) && !starting {
            scheduleFirstPromptFallbackTimer(delay: firstPromptFallbackDelay)
        }
    }
    var hasPendingFirstPromptInput: Bool { firstPromptInput != nil }
    /// The line `typeAtFirstPrompt` holds until the shell's first prompt, without its Return.
    var pendingFirstPromptLine: String? {
        firstPromptInput.map { String(decoding: $0, as: UTF8.self).trimmingCharacters(in: CharacterSet(charactersIn: "\r")) }
    }

    private func cancelPendingFirstPromptInput() {
        firstPromptTimer?.invalidate(); firstPromptTimer = nil
        firstPromptInput = nil
        firstPromptAwaitingShellReturn = false
    }

    func isRootProcessInteractiveShell() -> Bool {
        guard !isClosed, exited == nil, pid > 0 else { return false }
        var isShell = false
        _ = tc_process_describe(pid, nil, nil, 0, &isShell)
        return isShell
    }

    private func scheduleFirstPromptFallbackTimer(delay: TimeInterval) {
        guard !isClosed, exited == nil, firstPromptInput != nil else { return }
        firstPromptTimer?.invalidate()
        let timer = Timer(timeInterval: max(0, delay), repeats: false) { [weak self] _ in
            guard let self else { return }
            self.firstPromptTimer = nil
            guard self.firstPromptInput != nil, !self.isClosed, self.exited == nil else { return }
            if self.processInfo()?.interactiveShell == true {
                self.sendFirstPromptInput()
            } else if self.isRootProcessInteractiveShell() {
                // Interactive shell is still running startup commands (e.g. compinit, nvm, or a
                // child blocked on a macOS TCC permission prompt): keep the command armed for
                // OSC 133;A (or shell return for shells without integration).
                self.firstPromptAwaitingShellReturn = true
            } else {
                self.cancelPendingFirstPromptInput()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        firstPromptTimer = timer
    }

    /// Whether the foreground process is the interactive shell itself rather than a script or `sh -c`
    /// that only runs under a shell's name: an agent wrapper such as `claude-vps`, waiting for its proxy
    /// before it starts the agent, is `bash` too. By default this reads the last process poll, which
    /// hidden tabs refresh less often; `live` asks the kernel now.
    func isForegroundInteractiveShell(live: Bool = false) -> Bool {
        if !live, let snapshot = lastProcessSnapshot { return snapshot.interactiveShell }
        return processInfo(cachingCommand: true)?.interactiveShell ?? false
    }

    /// When the first-prompt input (a restored agent's resume command, or a launch) was typed.
    private(set) var firstPromptInputSentAt: Date?
    fileprivate func sendFirstPromptInput() {
        guard let data = firstPromptInput else { return }
        cancelPendingFirstPromptInput()
        firstPromptInputSentAt = Date()
        send(data, userInitiated: false)
    }

    /// Queues `data` for the program. False when nothing was queued: the pane takes no input, or the
    /// write does not fit under `maxPendingInputBytes`. A write is queued whole or not at all, since a
    /// cut one would lose a paste's closing `ESC[201~` and could split a UTF-8 sequence.
    @discardableResult
    func send(_ data: Data, userInitiated: Bool = true, origin: TerminalInputOrigin = .terminal) -> Bool {
        guard acceptsInput, !data.isEmpty, data.count <= Self.maxPendingInputBytes - pendingInputBytes else { return false }
        noteInput(data, userInitiated: userInitiated, origin: origin)
        // A server-backed pane's program reads from `fugue-server`'s PTY.
        if let serverClient, serverStreamID != 0 {
            serverClient.sendPtyInput(streamID: serverStreamID, data: data)
            return true
        }
        input.append(data)
        TerminalPaneProcessMonitor.shared.noteActivity(for: self)
        guard fd >= 0 else { return true }
        drainInput()
        scheduleInputDrain()
        return true
    }

    /// Whether this pane's server types delivered text and presses Enter itself once its screen
    /// shows it (`block.submit_prompt`).
    var serverSubmitsPrompts: Bool {
        isServerBacked && serverClient?.features?.contains(serverSubmitPromptFeature) == true
    }

    /// Delivered text and the Enter that submits it (the Feishu bridge, Agent Relay), by the pane's
    /// server: it pastes the text as `encoded` has it (`TerminalInputController.encodedDeliveryBytes`:
    /// bracketed when the program asked for it) and presses Enter once its screen shows the text
    /// (`block.submit_prompt`). Enter a fixed pause after the paste lost the prompt to a busy agent
    /// that read both at once: Codex and TRAE took it for part of a paste, and Cursor CLI holds an
    /// Enter that follows a paste's end in the same read until the next key. The pane notes the
    /// input as `send` does, the text and then Enter. False when the server cannot (an older one,
    /// a local PTY, no input taken): the caller types it.
    @discardableResult
    func submitThroughServer(_ encoded: [UInt8], userInitiated: Bool = true, origin: TerminalInputOrigin = .terminal) -> Bool {
        guard acceptsInput, serverSubmitsPrompts, let client = serverClient, let blockID = serverBlockID,
              let (text, bracketed) = Self.serverSubmitText(encoded) else { return false }
        noteInput(Data(encoded), userInitiated: userInitiated, origin: origin)
        noteInput(Data("\r".utf8), userInitiated: userInitiated, origin: origin)
        let call = submitPromptCall
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try call(client, blockID, text, bracketed)
            } catch {
                NSLog("[Fugue] block.submit_prompt for %@ failed: %@", blockID, error.localizedDescription)
            }
        }
        return true
    }

    /// Esc that stops the Claude Code in this pane (Feishu's `/esc`), written by the pane's server,
    /// which also deletes the prompt Claude Code puts back into its input box then (`block.write`
    /// with `interrupt`; an older server writes the key alone). False for another program and
    /// without a server: the caller sends the key.
    func interruptThroughServer(origin: TerminalInputOrigin) -> Bool {
        guard acceptsInput, CodingAgent.detect(programName: programName) == .claude,
              let client = serverClient, let blockID = serverBlockID else { return false }
        noteInput(Data("\u{1b}".utf8), userInitiated: true, origin: origin)
        let call = interruptCall
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try call(client, blockID)
            } catch {
                NSLog("[Fugue] the interrupt of %@ failed: %@", blockID, error.localizedDescription)
            }
        }
        return true
    }

    /// The text `encoded` delivers and whether it is a bracketed paste (`ESC[200~` … `ESC[201~`,
    /// which the server puts back around it). Nil for nothing to type.
    nonisolated static func serverSubmitText(_ encoded: [UInt8]) -> (text: String, bracketed: Bool)? {
        let start = Array("\u{1b}[200~".utf8), end = Array("\u{1b}[201~".utf8)
        var body = encoded[...], bracketed = false
        if body.starts(with: start), body.count >= start.count + end.count, Array(body.suffix(end.count)) == end {
            body = body.dropFirst(start.count).dropLast(end.count)
            bracketed = true
        }
        guard let text = String(bytes: body, encoding: .utf8), !text.isEmpty else { return nil }
        return (text, bracketed)
    }

    /// What every input does besides reaching the program: Cursor's interrupt, the observers, the
    /// first prompt waiting to be typed, the restore marker, the last-input times.
    private func noteInput(_ data: Data, userInitiated: Bool, origin: TerminalInputOrigin) {
        let now = Date()
        if data.contains(0x03), !usesServerActivity, Self.isCursorProgram(programName) {
            cursorActivity.noteUserInterrupt(now: now)
        }
        if userInitiated {
            if !inputObservers.isEmpty {
                let observers = Array(inputObservers.values)
                for observer in observers {
                    observer(data, origin)
                }
            }
            if firstPromptInput != nil {
                cancelPendingFirstPromptInput()
            }
            if restoredOnLaunch {
                clearRestoredOnLaunch()
            }
            lastUserInputAt = now
            lastActivityAt = now
            (view?.window as? WorkspaceWindow)?.cursorEffectOverlay.noteUserInput(paneID: id)
        }
    }

    private func scheduleInputDrain() {
        if fd >= 0, pendingInputBytes > 0, writeSource == nil {
            let source = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: .main)
            source.setEventHandler { [weak self] in self?.drainInput() }
            writeSource = source
            source.resume()
        }
    }

    private func drainInput() {
        guard fd >= 0 else { return }
        while inputOffset < input.count {
            let offset = inputOffset
            let remaining = input.count - offset
            let result = input.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                return Darwin.write(fd, base.advanced(by: offset), remaining)
            }
            if result > 0 {
                inputOffset += result
                if inputOffset >= 64 * 1024 && inputOffset * 2 >= input.count {
                    input = Data(input[inputOffset...])
                    inputOffset = 0
                }
            }
            else if result < 0 && errno == EINTR { continue }
            else if result < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) { break }
            else {
                discardPendingInput()
                return
            }
        }
        if inputOffset >= input.count {
            input = Data()
            inputOffset = 0
            writeSource?.cancel(); writeSource = nil
        }
    }

    private func discardPendingInput() {
        writeSource?.cancel(); writeSource = nil
        input = Data()
        inputOffset = 0
    }

    func resize(columns: UInt16, rows: UInt16, cellWidth: UInt32 = 9, cellHeight: UInt32 = 20) {
        guard cellWidth > 0, cellHeight > 0,
              columns != size.columns || rows != size.rows || cellWidth != size.cellWidth || cellHeight != size.cellHeight else { return }
        let gridChanged = columns != size.columns || rows != size.rows
        size = (columns, rows, cellWidth, cellHeight)
        tc_terminal_resize_cells(engine, columns, rows, cellWidth, cellHeight)
        if let serverClient, let serverBlockID {
            if gridChanged {
                // The server never goes below 2x2; it reports the size it applied.
                pendingServerResizes.append((max(2, columns), max(2, rows)))
                if pendingServerResizes.count > Self.pendingServerResizeLimit { pendingServerResizes.removeFirst() }
            }
            serverClient.sendPtyResize(blockID: serverBlockID, cols: columns, rows: rows, cellWidth: cellWidth, cellHeight: cellHeight)
        } else if fd >= 0 {
            _ = tc_resize_pty_cells(fd, columns, rows, cellWidth, cellHeight)
        }
        gridDidChange(gridChanged)
    }

    /// Grid sizes this pane asked `fugue-server` for that it has not yet reported back, oldest
    /// first. Older servers never report, so the list is capped.
    private var pendingServerResizes: [(columns: UInt16, rows: UInt16)] = []
    private static let pendingServerResizeLimit = 32

    /// `fugue-server` resized the PTY (for this pane or for another client: Fugue Mobile, the
    /// Feishu web terminal), at this point in the output. The program redraws for that size, so
    /// the pane's grid must be that size from here on, or its screen stays garbled until the
    /// next resize. While a size this pane asked for is still on its way, the server will end
    /// at that one, so earlier reports change nothing.
    func applyServerPtySize(columns: UInt16, rows: UInt16) {
        guard !isClosed, isServerBacked, columns > 0, rows > 0 else { return }
        if let index = pendingServerResizes.firstIndex(where: { $0.columns == columns && $0.rows == rows }) {
            pendingServerResizes.removeFirst(index + 1)
            guard pendingServerResizes.isEmpty else { return }
            // This pane's latest size is live. A snapshot restored since may have put the grid
            // back at the size it was taken at (reattaching races the first layout).
            applyServerGrid(columns: columns, rows: rows)
            return
        }
        guard pendingServerResizes.isEmpty else { return }
        applyServerGrid(columns: columns, rows: rows)
        gridArbitrator.noteServerClientResize(columns: columns, rows: rows)
    }

    private func applyServerGrid(columns: UInt16, rows: UInt16) {
        guard columns != size.columns || rows != size.rows else { return }
        size.columns = columns
        size.rows = rows
        tc_terminal_resize_cells(engine, columns, rows, size.cellWidth, size.cellHeight)
        gridDidChange(true)
    }

    private func gridDidChange(_ gridChanged: Bool) {
        view?.needsDisplay = true
        if gridChanged, !resizeObservers.isEmpty {
            drainIOBatchOnMain(checkExit: false)
            for observer in resizeObservers.values {
                observer(size.columns, size.rows)
            }
        }
        if gridChanged {
            scheduleSearchRefreshIfOpen()
            noteCompressionActivityIfNeeded()
        }
    }

    private func checkChildExit() {
        guard !isClosed, pid > 0 else { return }
        var status: Int32 = 0
        if tc_child_status(pid, &status) == pid {
            pid = 0
            processExitSource?.cancel(); processExitSource = nil
            TerminalPaneProcessMonitor.shared.unregister(self)
            if let queue = ptyIOQueue, DispatchQueue.getSpecific(key: Self.ioQueueSpecificKey) != ObjectIdentifier(self) {
                let readSource = source
                queue.sync {
                    self.readOutputOnIOQueue(finalDrain: true, readSource: readSource)
                }
            }
            drainIOBatchOnMain(checkExit: false)
            exited = Int(status)
            discardPendingInput()
            clearTransientStatus()
        }
    }

    /// Exponential backoff for periodic foreground-process polling.
    /// Returns `nil` when hidden or backgrounded and settled so macOS App Nap can engage (0 Hz wakeups).
    static func nextProcessPollInterval(idlePolls: Int, hidden: Bool, appActive: Bool) -> TimeInterval? {
        if !appActive || hidden {
            switch idlePolls {
            case ...0: return 2.0
            case 1: return 8.0
            default: return nil
            }
        }
        switch idlePolls {
        case ...0: return 1.0
        case 1: return 2.0
        case 2: return 4.0
        case 3: return 8.0
        case 4: return 15.0
        default: return 30.0
        }
    }

    fileprivate struct ProcessPollRequest {
        weak var pane: TerminalPane?
        let paneKey: ObjectIdentifier
        let fd: Int32
        let pid: Int32
        let generation: UInt64
        let awaitingControllingTTY: Bool
        let hidden: Bool
        let commandCache: (process: Int32, group: Int32, name: String, program: String, interactiveShell: Bool)?
        let lastSnapshot: (process: Int32, group: Int32, name: String, directory: String, interactiveShell: Bool)?
        let needsSynthesizedTitleCheck: Bool
    }

    fileprivate struct ProcessPollResult {
        weak var pane: TerminalPane?
        let generation: UInt64
        let clearedAwaitingTTY: Bool
        let hidden: Bool
        let process: Int32
        let group: Int32
        let kernelName: String
        let program: String
        let directory: String
        let interactiveShell: Bool
        let didDescribe: Bool
        let changed: Bool
    }

    static func needsSynthesizedTitleCheck(
        programName: String,
        process: Int32,
        group: Int32,
        oscTitleWasShell: Bool,
        oscTitleGroup: Int32,
        oscReportedTitle: String,
        outputGeneration: UInt64,
        lastOutputGeneration: UInt64,
        lastAgentPID: Int32,
        hasResolvedTitle: Bool = true,
        unresolvedRetriesRemaining: Int = 0
    ) -> Bool {
        TerminalAgentTitleCoordinator.needsSynthesizedTitleCheck(
            programName: programName,
            process: process,
            group: group,
            oscTitleWasShell: oscTitleWasShell,
            oscTitleGroup: oscTitleGroup,
            oscReportedTitle: oscReportedTitle,
            outputGeneration: outputGeneration,
            lastOutputGeneration: lastOutputGeneration,
            lastAgentPID: lastAgentPID,
            hasResolvedTitle: hasResolvedTitle,
            unresolvedRetriesRemaining: unresolvedRetriesRemaining
        )
    }

    static func shouldQuerySynthesizedTitle(
        process: Int32,
        lastProcess: Int32,
        hasTitle: Bool,
        processPollCount: Int,
        hidden: Bool,
        outputGeneration: UInt64 = 1,
        lastOutputGeneration: UInt64 = 0,
        unresolvedRetriesRemaining: Int = 0
    ) -> Bool {
        TerminalAgentTitleCoordinator.shouldQuerySynthesizedTitle(
            process: process,
            lastProcess: lastProcess,
            hasTitle: hasTitle,
            processPollCount: processPollCount,
            hidden: hidden,
            outputGeneration: outputGeneration,
            lastOutputGeneration: lastOutputGeneration,
            unresolvedRetriesRemaining: unresolvedRetriesRemaining
        )
    }

    fileprivate func makeProcessPollRequest(hidden: Bool) -> ProcessPollRequest? {
        guard !isClosed, exited == nil, fd >= 0, pid > 0 else { return nil }
        let needsTitleCheck: Bool
        if let prev = lastProcessSnapshot {
            needsTitleCheck = titleCoordinator.needsSynthesizedTitleCheck(
                programName: prev.name,
                process: prev.process,
                group: prev.group,
                outputGeneration: terminalGeneration
            ) || (!hasPendingFirstPromptInput && titleCoordinator.hasExpiredRestoredTitleSeed)
        } else {
            needsTitleCheck = !hasPendingFirstPromptInput && titleCoordinator.hasExpiredRestoredTitleSeed
        }
        return ProcessPollRequest(
            pane: self,
            paneKey: ObjectIdentifier(self),
            fd: fd,
            pid: pid,
            generation: processPollGeneration,
            awaitingControllingTTY: awaitingControllingTTY,
            hidden: hidden,
            commandCache: commandCache,
            lastSnapshot: lastProcessSnapshot,
            needsSynthesizedTitleCheck: needsTitleCheck
        )
    }

    fileprivate func applyBackgroundProcessPollResult(_ result: ProcessPollResult) {
        guard !isClosed, exited == nil, result.generation == processPollGeneration else { return }
        if result.clearedAwaitingTTY {
            awaitingControllingTTY = false
        }
        if result.didDescribe {
            processDescribeCountForTesting += 1
        }
        if result.process > 0 && !result.kernelName.isEmpty {
            commandCache = (result.process, result.group, result.kernelName, result.program, result.interactiveShell)
        } else {
            commandCache = nil
        }
        processPollCount &+= 1
        let snapshot = (result.process, result.group, result.program, result.directory, result.interactiveShell)
        if result.changed {
            lastProcessSnapshot = snapshot
            idleProcessPolls = 0
            TerminalPaneProcessMonitor.shared.noteChangeDetected(for: self)
        }
        if !result.program.isEmpty && result.program != "FuguePTYLauncher" && result.program != programName {
            programName = result.program
        }
        if !hasObservedRestoredAgentRunning, restoredAgent != nil || restoredFreshAgent != nil,
           CodingAgent.detect(programName: result.program) != nil {
            hasObservedRestoredAgentRunning = true
        }
        if firstPromptAwaitingShellReturn, result.interactiveShell, firstPromptInput != nil, firstPromptTimer == nil {
            firstPromptAwaitingShellReturn = false
            scheduleFirstPromptFallbackTimer(delay: min(firstPromptFallbackDelay, 1.0))
        }
        foregroundGroup = result.group
        titleCoordinator.refreshSynthesizedProgramTitle(
            programName: result.program,
            group: result.group,
            process: result.process,
            cwd: cwd,
            outputGeneration: terminalGeneration,
            processPollCount: processPollCount,
            hidden: result.hidden,
            interactiveShell: result.interactiveShell,
            hasPendingFirstPromptInput: hasPendingFirstPromptInput
        )
        refreshSynthesizedProgramStatus(now: Date(), force: false)
        titleCoordinator.updateDisplayedTitle()
        // Keep the shell's directory while a command runs: `rm -r` walking a tree
        // stays "rm ~/repos". A new pane still starts where the command is (currentDirectory).
        if result.interactiveShell && !result.directory.isEmpty && result.directory != cwd { cwd = result.directory }
    }

    private func receiveTitle(_ value: String) {
        TerminalPaneProcessMonitor.shared.noteActivity(for: self)
        let info = processInfo(cachingCommand: true)
        if let info {
            foregroundGroup = info.group
            if !info.name.isEmpty && info.name != "FuguePTYLauncher" { programName = info.name }
            if !hasObservedRestoredAgentRunning, restoredAgent != nil || restoredFreshAgent != nil,
               CodingAgent.detect(programName: programName) != nil {
                hasObservedRestoredAgentRunning = true
            }
        }
        titleCoordinator.receiveOSCTitle(
            value,
            programName: programName,
            foregroundGroup: foregroundGroup,
            targetProcess: info?.process ?? pid,
            cwd: cwd,
            interactiveShell: info?.interactiveShell ?? false
        )
        if reportedTitle != value { reportedTitle = value }
        if Self.isCursorProgram(programName), !usesServerActivity {
            refreshSynthesizedProgramStatus(now: Date(), force: true)
        }
    }

    private static func isCursorProgram(_ name: String) -> Bool { CodingAgent.detect(programName: name) == .cursor }

    @discardableResult
    func receiveAgentHook(agent: String, event: String, now: Date = Date()) -> Bool {
        guard !isClosed else { return false }
        if usesServerActivity {
            // The server ends the turn (`block.agent_hook`), for every client.
            guard let serverClient, let serverBlockID else { return false }
            serverClient.forwardAgentHook(blockID: serverBlockID, agent: agent, event: event)
            return true
        }
        guard CodingAgent.parse(agent) == .cursor else { return false }
        let normalized = event.lowercased().replacingOccurrences(of: "_", with: "")
        guard normalized == "stop" else { return false }
        let action = cursorActivity.noteStopHook(now: now)
        applySynthesizedCursorAction(action, now: now)
        return action != .none
    }

    /// Synthesizes OSC 7501-equivalent `ProgramStatus` records for Cursor CLI, which does not emit
    /// OSC 7501 natively, so tabs show working dots, blocked/done indicators, Activity entries and
    /// close confirmations just like Claude Code, Codex, TRAE and Antigravity.
    func refreshSynthesizedProgramStatus(
        programName overrideProgram: String? = nil,
        foregroundGroup overrideGroup: Int32? = nil,
        now: Date = Date(),
        force: Bool = false
    ) {
        guard !isClosed, !usesServerActivity else { return }
        let effectiveProgram = overrideProgram ?? programName
        let effectiveGroup = overrideGroup ?? foregroundGroup
        guard Self.isCursorProgram(effectiveProgram) else {
            clearSynthesizedCursorStatusIfNeeded()
            return
        }
        guard !tc_terminal_render_held(engine) else { return }
        let generation = terminalGeneration
        if !force,
           !cursorActivity.hasPendingIdleSettle,
           cursorActivity.state != .none,
           generation == lastSynthesizedStatusGeneration {
            return
        }
        lastSynthesizedStatusGeneration = generation
        let activeOSC = titleCoordinator.activeOSCTitle(forGroup: effectiveGroup)
        // Cover the entire active screen height so a fresh Cursor session occupying only the top rows
        // of a tall window (e.g. 50+ rows) is never missed by reading only the blank trailing rows.
        let tail = captureTail(maxRows: max(24, Int(size.rows)))
        let observation = CursorActivityProbe.observe(tailText: tail, oscTitle: activeOSC)
        let action = cursorActivity.observe(observation, foregroundGroup: effectiveGroup, now: now)
        applySynthesizedCursorAction(action, now: now)
    }

    private func scheduleSynthesizedStatusRefresh(delay: TimeInterval) {
        guard !isClosed, !usesServerActivity else { return }
        let fireDate = Date().addingTimeInterval(max(0.02, delay))
        if let existing = synthesizedStatusTimer, existing.isValid, existing.fireDate <= fireDate {
            return
        }
        synthesizedStatusTimer?.invalidate()
        let timer = Timer(fire: fireDate, interval: 0, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.synthesizedStatusTimer = nil
            self.refreshSynthesizedProgramStatus(now: Date(), force: false)
        }
        synthesizedStatusTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func clearSynthesizedCursorStatusIfNeeded() {
        synthesizedStatusTimer?.invalidate(); synthesizedStatusTimer = nil
        lastSynthesizedStatusGeneration = .max
        guard cursorActivity.noteLeftCursorProgram() else { return }
        var next = statuses
        if next.removeValue(forKey: CursorActivityStateMachine.recordID) != nil {
            statuses = ProgramStatus.inheritingApps(next)
        }
    }

    private func applySynthesizedCursorAction(_ action: CursorActivityStateMachine.Action, now: Date = Date()) {
        switch action {
        case .none:
            break
        case .scheduleRecheck(let delay):
            scheduleSynthesizedStatusRefresh(delay: delay)
        case .clear:
            synthesizedStatusTimer?.invalidate(); synthesizedStatusTimer = nil
            var next = statuses
            if next.removeValue(forKey: CursorActivityStateMachine.recordID) != nil {
                statuses = ProgramStatus.inheritingApps(next)
            }
        case .publish(let synthesized):
            guard var state = synthesized.programStatusState else { return }
            var kind = synthesized.programStatusKind
            var message = synthesized.programStatusMessage
            if restoredOnLaunch && state == 2 {
                let sustainedWork = restoredWorkingSince.map {
                    now.timeIntervalSince($0) >= restoredDoneMinimumWorkingDuration
                } ?? false
                if sustainedWork {
                    clearRestoredOnLaunch()
                } else {
                    state = 0
                    kind = 0
                    message = ""
                }
            }
            let record = CursorActivityStateMachine.recordID
            var next = statuses
            let existing = next[record]
            if let existing,
               existing.state == state,
               existing.kind == kind,
               existing.app == CursorActivityStateMachine.appName,
               existing.message == message {
                return
            }
            statusSequence &+= 1
            let since = existing.flatMap { $0.state == state ? $0.since : nil } ?? now
            next[record] = ProgramStatus(
                id: record,
                state: state,
                kind: kind,
                progress: -1,
                app: CursorActivityStateMachine.appName,
                message: message,
                title: "",
                ownApp: CursorActivityStateMachine.appName,
                updated: statusSequence,
                since: since
            )
            if restoredOnLaunch {
                if next.values.contains(where: { $0.state == 1 }) {
                    if restoredWorkingSince == nil { restoredWorkingSince = now }
                } else {
                    restoredWorkingSince = nil
                }
            }
            statuses = ProgramStatus.inheritingApps(next)
        }
    }

    func applyResolvedTitle(display: String, isReported: Bool) {
        if titleIsReported != isReported { titleIsReported = isReported }
        if title != display { title = display }
    }

    private var processPollCount = 0
    private var commandCache: (process: Int32, group: Int32, name: String, program: String, interactiveShell: Bool)?
    private(set) var processDescribeCountForTesting = 0

    /// `cachingCommand` lets rapid OSC title updates and quit-time capture skip
    /// argv/interactive-shell sysctls while the foreground process (pid, group and kernel name) is unchanged.
    private func processInfo(cachingCommand: Bool = false) -> (name: String, directory: String, group: Int32, process: Int32, interactiveShell: Bool)? {
        guard !isClosed, exited == nil else { return nil }
        let ownsPTY = fd >= 0 && pid > 0
        guard ownsPTY || hostsProcessesOnThisMac else { return nil }
        if ownsPTY && awaitingControllingTTY {
            // The loading bootstrap can still have the parent's directory.
            // Its chdir completes before it acquires the controlling TTY.
            guard tcgetpgrp(fd) > 0 else { return nil }
            awaitingControllingTTY = false
        }
        Self.syncNameBuffer[0] = 0
        Self.syncPathBuffer[0] = 0
        var metadata = TCProcessMetadata()
        let nameCap = Self.syncNameBuffer.count
        let pathCap = Self.syncPathBuffer.count
        let fd = fd, pid = pid, reportedGroup = foregroundGroup
        _ = Self.syncNameBuffer.withUnsafeMutableBufferPointer { nameBuf in
            Self.syncPathBuffer.withUnsafeMutableBufferPointer { pathBuf in
                ownsPTY
                    ? tc_process_info_foreground(fd, pid, nameBuf.baseAddress, nameCap, pathBuf.baseAddress, pathCap, &metadata)
                    : tc_process_info_foreground_of(pid, reportedGroup, nameBuf.baseAddress, nameCap, pathBuf.baseAddress, pathCap, &metadata)
            }
        }
        let kernelName = String(cString: Self.syncNameBuffer)
        let directory = String(cString: Self.syncPathBuffer)
        let program: String
        let interactiveShell: Bool
        if cachingCommand, let cached = commandCache,
           cached.process == metadata.process, cached.group == metadata.foreground_group, cached.name == kernelName {
            program = cached.program
            interactiveShell = cached.interactiveShell
        } else {
            Self.syncCommandBuffer[0] = 0
            var isShell = false
            if metadata.process > 0 {
                let cmdCap = Self.syncCommandBuffer.count
                _ = Self.syncCommandBuffer.withUnsafeMutableBufferPointer { cmdBuf in
                    tc_process_describe(metadata.process, kernelName, cmdBuf.baseAddress, cmdCap, &isShell)
                }
                processDescribeCountForTesting += 1
            }
            program = ProgramIconCatalog.programName(process: kernelName, command: String(cString: Self.syncCommandBuffer),
                                                     executablePath: { Self.executablePath(of: metadata.process) })
            interactiveShell = isShell
            if metadata.process > 0 && !kernelName.isEmpty {
                commandCache = (metadata.process, metadata.foreground_group, kernelName, program, interactiveShell)
            } else {
                commandCache = nil
            }
        }
        return (program, directory, metadata.foreground_group, metadata.process, interactiveShell)
    }

    /// The file a process runs, links resolved; nil when it can't be read.
    static func executablePath(of pid: Int32) -> String? {
        guard pid > 0 else { return nil }
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))  // PROC_PIDPATHINFO_MAXSIZE
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return nil }
        return String(cString: path)
    }

    /// Detaches from `fugue-server` without closing the remote PTY (used when quitting or closing a frontend window).
    func detach() {
        teardownLocal(closeRemoteBlock: false)
    }

    func close() {
        teardownLocal(closeRemoteBlock: true)
    }

    private func teardownLocal(closeRemoteBlock: Bool) {
        guard !isClosed else { return }
        // Logical close precedes any SwiftUI fade. Retire native callbacks now,
        // while leaving the last rendered surface available to that transition.
        view?.retireInputDocument()
        isClosed = true
        processPollGeneration &+= 1
        outputObservers.removeAll()
        outputActivityObservers.removeAll()
        inputObservers.removeAll()
        resizeObservers.removeAll()
        gridArbitrator.clearAll()
        FugueEventBus.shared.detach(self)
        onNotification = nil; onStatusesChanged = nil
        startupTicket?.cancel(); startupTicket = nil; starting = false
        renderHoldActive = false
        renderHoldTimer?.invalidate(); renderHoldTimer = nil
        synthesizedStatusTimer?.invalidate(); synthesizedStatusTimer = nil
        searchTimer?.invalidate(); searchTimer = nil
        altScreenCaptureTimer?.invalidate(); altScreenCaptureTimer = nil
        cancelCompressionTimer(clearPending: true)
        cancelPendingFirstPromptInput()
        searchOpen = false
        searchState = TerminalSearchState()
        historyMatches = []
        totalHistoryMatches = 0
        selectedHistoryMatchIndex = nil
        altScreenHistory.reset()
        searchBar?.refresh()
        titleCoordinator.invalidate()
        processExitSource?.cancel(); processExitSource = nil
        TerminalPaneProcessMonitor.shared.unregister(self)
        discardPendingInput()

        // `fugue-server` owns a hosted pane's shell: detaching leaves it running and closing asks the
        // server to end it. Its pid is never this app's to signal (a remote host's names some other
        // process here), so it must not reach the local close/reap below.
        let hostedByServer = serverBlockID != nil
        if let client = serverClient, let blockID = serverBlockID {
            let sid = serverStreamID
            serverStreamID = 0
            serverClient = nil
            serverBlockID = nil
            if sid != 0 { client.unsubscribeBlock(blockID: blockID, streamID: sid) }
            if closeRemoteBlock {
                client.closeBlock(blockID: blockID)
                Self.clearRememberedSeenStatusKeys(for: id)
            }
        }
        let descriptor = fd, child = hostedByServer ? 0 : pid
        fd = -1
        pid = 0
        ioState.withLock {
            $0.closed = true
            $0.fd = -1
            $0.hasRawOutputObservers = false
            $0.pendingRawBytes = Data()
            $0.pendingEvents = PendingVTEvents()
            $0.pendingBytesCount = 0
            $0.sawEOF = false
        }
        let handoff = descriptorHandoff
        descriptorHandoff = nil
        if let handoff {
            handoff.requestClose(fd: descriptor, child: child, lifecycle: lifecycle)
        }
        cancelReadSource()
        if let queue = ptyIOQueue, DispatchQueue.getSpecific(key: Self.ioQueueSpecificKey) != ObjectIdentifier(self) {
            queue.sync {}
        }
        ptyIOQueue = nil
        tc_terminal_callbacks(engine, nil, nil, nil)
        tc_terminal_notification_callback(engine, nil)
        tc_terminal_search_end(engine)
        if handoff == nil, descriptor >= 0 || child > 0 {
            lifecycle.close(fd: descriptor, child: child)
        }
    }

    /// Stops background PTY reads without closing the pane, allowing synthetic `tc_terminal_write`
    /// tests that require `presentationEligible == true` to avoid kernel TTY echo races.
    ///
    /// A workspace pane opens its PTY asynchronously (`deferredStartup`), and `attachPTY` would
    /// re-arm the read source after an early detach, letting the shell's first prompt clear
    /// synthetic statuses mid-test. So this waits, bounded, for a pending startup to attach first,
    /// and applies output already read before the detach now rather than at a later run-loop turn.
    func detachPTYReadForTesting() {
        let deadline = Date().addingTimeInterval(5)
        while starting, !isClosed, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
        ioState.withLock { $0.fd = -1 }
        cancelReadSource()
        if let queue = ptyIOQueue, DispatchQueue.getSpecific(key: Self.ioQueueSpecificKey) != ObjectIdentifier(self) {
            queue.sync {}
        }
        drainIOBatchOnMain()
    }

    var pendingRawOutputBytesForTesting: Int { ioState.withLock { $0.pendingRawBytes.count } }

    var terminalGeneration: UInt64 {
        isClosed ? 0 : tc_terminal_generation(engine)
    }

    func capture() -> String {
        var count = 0
        guard let bytes = tc_terminal_capture(engine, &count) else { return "" }
        return TerminalSGRSnapshotExporter.decodeOwnedBuffer(bytes, count: count)
    }

    func viewportText() -> String {
        guard !isClosed else { return "" }
        var count = 0
        guard let bytes = tc_terminal_viewport_text(engine, &count) else { return "" }
        return TerminalSGRSnapshotExporter.decodeOwnedBuffer(bytes, count: count)
    }

    func captureTail(maxRows: Int) -> String {
        guard !isClosed else { return "" }
        var count = 0
        let clampedRows = UInt32(max(0, min(maxRows, Int(UInt32.max))))
        guard let bytes = tc_terminal_capture_tail(engine, clampedRows, &count) else { return "" }
        return TerminalSGRSnapshotExporter.decodeOwnedBuffer(bytes, count: count)
    }

    func viewportCursorSnapshot() -> TerminalViewportCursorSnapshot? {
        guard !isClosed else { return nil }
        return TerminalSGRSnapshotExporter.viewportCursorSnapshot(engine: engine)
    }

    /// Exports scrollback history (when in normal screen) plus a full-color SGR ANSI rendering
    /// of the live viewport and cursor state for seeding newly connected xterm.js web terminals.
    func exportWebTerminalInitialSnapshot() -> String {
        guard !isClosed else { return "" }
        return TerminalSGRSnapshotExporter.exportWebTerminalInitialSnapshot(
            engine: engine,
            columns: size.columns,
            rows: size.rows,
            captureTail: { self.captureTail(maxRows: $0) }
        )
    }
}

enum PaneLabelRules {
    /// A pane label is one line of at most 128 characters without control characters.
    static func valid(_ label: String) -> Bool {
        label.unicodeScalars.count <= 128 && !label.unicodeScalars.contains { $0.properties.generalCategory == .control }
    }
}

/// Coalesces incremental scrollback compression across all panes onto ONE shared timer,
/// stepping at most 1 ready pane per tick round-robin (0 Hz when no panes are scheduled).
private final class TerminalPaneCompressionScheduler {
    static let shared = TerminalPaneCompressionScheduler()

    private struct Entry {
        weak var pane: TerminalPane?
        var dueDate: Date
    }

    private var entries: [ObjectIdentifier: Entry] = [:]
    private var order: [ObjectIdentifier] = []
    private var roundRobinCursor = 0
    private var timer: Timer?

    var hasActiveTimer: Bool { timer?.isValid == true }

    func isScheduled(_ pane: TerminalPane) -> Bool {
        entries[ObjectIdentifier(pane)] != nil
    }

    func schedule(_ pane: TerminalPane, after delay: TimeInterval) {
        let key = ObjectIdentifier(pane)
        let due = Date(timeIntervalSinceNow: max(0.001, delay))
        if entries[key] == nil {
            order.append(key)
        }
        entries[key] = Entry(pane: pane, dueDate: due)
        armTimer()
    }

    func cancel(_ pane: TerminalPane) {
        let key = ObjectIdentifier(pane)
        guard entries.removeValue(forKey: key) != nil else { return }
        order.removeAll { $0 == key }
        if roundRobinCursor >= order.count { roundRobinCursor = 0 }
        if entries.isEmpty {
            stopTimer()
        } else {
            armTimer()
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func armTimer(minimumDelay: TimeInterval = 0) {
        pruneDead()
        guard !entries.isEmpty else {
            stopTimer()
            return
        }
        let now = Date()
        var earliest = Date.distantFuture
        for entry in entries.values where entry.dueDate < earliest {
            earliest = entry.dueDate
        }
        let rawDelay = max(minimumDelay, earliest.timeIntervalSince(now))
        let delay = max(0.001, rawDelay)
        let nextFire = now.addingTimeInterval(delay)
        if let existing = timer, existing.isValid {
            existing.fireDate = nextFire
            existing.tolerance = min(0.5, max(0.005, delay * 0.1))
            return
        }
        stopTimer()
        let created = Timer(fire: nextFire, interval: 3600, repeats: true) { [weak self] _ in
            self?.tick()
        }
        created.tolerance = min(0.5, max(0.005, delay * 0.1))
        timer = created
        RunLoop.main.add(created, forMode: .common)
    }

    private func pruneDead() {
        var removed = false
        for (key, entry) in entries {
            if entry.pane == nil || entry.pane?.isClosed == true {
                entries.removeValue(forKey: key)
                removed = true
            }
        }
        if removed {
            order.removeAll { entries[$0] == nil }
            if roundRobinCursor >= order.count { roundRobinCursor = 0 }
        }
    }

    private func tick() {
        pruneDead()
        guard !order.isEmpty else {
            stopTimer()
            return
        }
        let now = Date()
        var chosenKey: ObjectIdentifier?
        var chosenPane: TerminalPane?
        let count = order.count
        for offset in 0..<count {
            let idx = (roundRobinCursor + offset) % count
            let key = order[idx]
            if let entry = entries[key], let pane = entry.pane, !pane.isClosed, entry.dueDate <= now {
                chosenKey = key
                chosenPane = pane
                roundRobinCursor = (idx + 1) % max(1, count)
                break
            }
        }
        if let key = chosenKey, let pane = chosenPane {
            entries.removeValue(forKey: key)
            order.removeAll { $0 == key }
            if roundRobinCursor >= order.count { roundRobinCursor = 0 }
            pane.runCompressionStepFromScheduler()
            // Space multi-pane steps by at least `compressionStepInterval` so hidden windows
            // with many panes never burst multiple compression steps on one runloop turn.
            armTimer(minimumDelay: max(0.001, TerminalPane.compressionStepInterval))
        } else {
            armTimer()
        }
    }
}

/// Coalesces periodic foreground-process metadata refreshes across all live panes onto an
/// adaptive scheduler + `.utility` serial queue with reusable C scratch buffers.
/// Backs off sharply and pauses (0 Hz) when panes are idle/hidden/backgrounded so macOS App Nap engages.
private final class TerminalPaneProcessMonitor {
    static let shared = TerminalPaneProcessMonitor()

    private struct Entry {
        weak var pane: TerminalPane?
        var nextPollUptime: TimeInterval? // nil => paused until event wakeup
    }

    private var entries: [ObjectIdentifier: Entry] = [:]
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []
    private let workerQueue = DispatchQueue(label: "local.fugue.process-monitor", qos: .utility)
    private let inFlightLock = OSAllocatedUnfairLock(initialState: Set<ObjectIdentifier>())
    // Accessed strictly on `workerQueue` (serial) to avoid per-poll heap allocations.
    private var workerNameBuf = [CChar](repeating: 0, count: 256)
    private var workerPathBuf = [CChar](repeating: 0, count: 4096)
    private var workerCommandBuf = [CChar](repeating: 0, count: 256)

    var hasActiveTimer: Bool { timer?.isValid == true }

    private init() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: NSApplication.shared, queue: .main) { [weak self] _ in
            self?.handleApplicationActivationChanged(active: true)
        })
        observers.append(center.addObserver(forName: NSApplication.didResignActiveNotification, object: NSApplication.shared, queue: .main) { [weak self] _ in
            self?.handleApplicationActivationChanged(active: false)
        })
    }

    func register(_ pane: TerminalPane) {
        let key = ObjectIdentifier(pane)
        pane.idleProcessPolls = 0
        let now = ProcessInfo.processInfo.systemUptime
        entries[key] = Entry(pane: pane, nextPollUptime: now + 0.5)
        armTimer()
    }

    func unregister(_ pane: TerminalPane) {
        let key = ObjectIdentifier(pane)
        entries.removeValue(forKey: key)
        inFlightLock.withLock { _ = $0.remove(key) }
        if entries.isEmpty {
            stopTimer()
        } else {
            armTimer()
        }
    }

    func noteActivity(for pane: TerminalPane) {
        let key = ObjectIdentifier(pane)
        guard var entry = entries[key] else { return }
        pane.idleProcessPolls = 0
        let now = ProcessInfo.processInfo.systemUptime
        let desired = now + (pane.isPaneHiddenOrBackground ? 2.0 : 1.0)
        if entry.nextPollUptime == nil || desired < entry.nextPollUptime! {
            entry.nextPollUptime = desired
            entries[key] = entry
            armTimer()
        }
    }

    func noteChangeDetected(for pane: TerminalPane) {
        let key = ObjectIdentifier(pane)
        guard var entry = entries[key] else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let hidden = pane.isPaneHiddenOrBackground
        let appActive = TerminalPane.isDesktopApplicationActive()
        if let interval = TerminalPane.nextProcessPollInterval(idlePolls: 0, hidden: hidden, appActive: appActive) {
            entry.nextPollUptime = now + interval
            entries[key] = entry
            armTimer()
        }
    }

    func noteVisibilityOrAppActivityChanged(for pane: TerminalPane) {
        let key = ObjectIdentifier(pane)
        guard var entry = entries[key] else { return }
        let hidden = pane.isPaneHiddenOrBackground
        let appActive = TerminalPane.isDesktopApplicationActive()
        let now = ProcessInfo.processInfo.systemUptime
        if let interval = TerminalPane.nextProcessPollInterval(idlePolls: pane.idleProcessPolls, hidden: hidden, appActive: appActive) {
            let target = now + interval
            if entry.nextPollUptime == nil || target < entry.nextPollUptime! {
                entry.nextPollUptime = target
                entries[key] = entry
            }
        } else {
            entry.nextPollUptime = nil
            entries[key] = entry
        }
        armTimer()
    }

    private func handleApplicationActivationChanged(active: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        for (key, var entry) in entries {
            guard let pane = entry.pane, !pane.isClosed else {
                entries.removeValue(forKey: key)
                continue
            }
            let hidden = pane.isPaneHiddenOrBackground
            if active && !hidden {
                pane.idleProcessPolls = 0
                entry.nextPollUptime = now + 0.25
            } else if let interval = TerminalPane.nextProcessPollInterval(idlePolls: pane.idleProcessPolls, hidden: hidden, appActive: active) {
                entry.nextPollUptime = now + interval
            } else {
                entry.nextPollUptime = nil
            }
            entries[key] = entry
        }
        armTimer()
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func armTimer() {
        var earliest: TimeInterval?
        var staleKeys: [ObjectIdentifier] = []
        for (key, entry) in entries {
            guard let pane = entry.pane, !pane.isClosed else {
                staleKeys.append(key)
                continue
            }
            if let due = entry.nextPollUptime {
                earliest = earliest.map { min($0, due) } ?? due
            }
        }
        for key in staleKeys { entries.removeValue(forKey: key) }
        guard let nextUptime = earliest else {
            stopTimer()
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let delay = max(0.05, nextUptime - now)
        let fireDate = Date(timeIntervalSinceNow: delay)
        let tolerance = min(5.0, max(0.1, delay * 0.2))
        if let existing = timer, existing.isValid {
            existing.fireDate = fireDate
            existing.tolerance = tolerance
            return
        }
        stopTimer()
        let sharedTimer = Timer(fire: fireDate, interval: 3600, repeats: true) { [weak self] _ in
            self?.tick()
        }
        sharedTimer.tolerance = tolerance
        timer = sharedTimer
        RunLoop.main.add(sharedTimer, forMode: .common)
    }

    private func tick() {
        let now = ProcessInfo.processInfo.systemUptime
        let appActive = TerminalPane.isDesktopApplicationActive()
        var requests: [TerminalPane.ProcessPollRequest] = []
        var staleKeys: [ObjectIdentifier] = []

        for (key, var entry) in entries {
            guard let pane = entry.pane, !pane.isClosed else {
                staleKeys.append(key)
                continue
            }
            guard let due = entry.nextPollUptime, due <= now + 0.05 else { continue }
            let hidden = pane.isPaneHiddenOrBackground
            let alreadyInFlight = inFlightLock.withLock { !$0.insert(key).inserted }
            if !alreadyInFlight {
                if let req = pane.makeProcessPollRequest(hidden: hidden) {
                    requests.append(req)
                } else {
                    inFlightLock.withLock { _ = $0.remove(key) }
                }
            }
            pane.idleProcessPolls = min(pane.idleProcessPolls + 1, 10)
            if let nextInterval = TerminalPane.nextProcessPollInterval(
                idlePolls: pane.idleProcessPolls,
                hidden: hidden,
                appActive: appActive
            ) {
                entry.nextPollUptime = now + nextInterval
            } else {
                entry.nextPollUptime = nil
            }
            entries[key] = entry
        }
        for key in staleKeys { entries.removeValue(forKey: key) }
        armTimer()

        guard !requests.isEmpty else { return }
        workerQueue.async { [weak self] in
            self?.runWorkerBatch(requests)
        }
    }

    private func runWorkerBatch(_ requests: [TerminalPane.ProcessPollRequest]) {
        var resultsToDeliver: [TerminalPane.ProcessPollResult] = []
        for req in requests {
            defer { inFlightLock.withLock { _ = $0.remove(req.paneKey) } }
            var clearedAwaiting = false
            if req.awaitingControllingTTY {
                guard tcgetpgrp(req.fd) > 0 else { continue }
                clearedAwaiting = true
            }
            workerNameBuf[0] = 0
            workerPathBuf[0] = 0
            var metadata = TCProcessMetadata()
            let nameCap = workerNameBuf.count
            let pathCap = workerPathBuf.count
            _ = workerNameBuf.withUnsafeMutableBufferPointer { nameBuf in
                workerPathBuf.withUnsafeMutableBufferPointer { pathBuf in
                    tc_process_info_foreground(req.fd, req.pid, nameBuf.baseAddress, nameCap, pathBuf.baseAddress, pathCap, &metadata)
                }
            }
            let kernelName = String(cString: workerNameBuf)
            let directory = String(cString: workerPathBuf)
            let program: String
            let interactiveShell: Bool
            var didDescribe = false
            if let cached = req.commandCache,
               cached.process == metadata.process,
               cached.group == metadata.foreground_group,
               cached.name == kernelName {
                program = cached.program
                interactiveShell = cached.interactiveShell
            } else {
                workerCommandBuf[0] = 0
                var isShell = false
                if metadata.process > 0 {
                    let cmdCap = workerCommandBuf.count
                    _ = workerCommandBuf.withUnsafeMutableBufferPointer { cmdBuf in
                        tc_process_describe(metadata.process, kernelName, cmdBuf.baseAddress, cmdCap, &isShell)
                    }
                    didDescribe = true
                }
                program = ProgramIconCatalog.programName(process: kernelName, command: String(cString: workerCommandBuf),
                                                         executablePath: { TerminalPane.executablePath(of: metadata.process) })
                interactiveShell = isShell
            }
            let changed: Bool
            if let prev = req.lastSnapshot {
                changed = prev.process != metadata.process ||
                    prev.group != metadata.foreground_group ||
                    prev.name != program ||
                    prev.directory != directory ||
                    prev.interactiveShell != interactiveShell
            } else {
                changed = true
            }
            if changed || clearedAwaiting || didDescribe || req.needsSynthesizedTitleCheck {
                resultsToDeliver.append(TerminalPane.ProcessPollResult(
                    pane: req.pane,
                    generation: req.generation,
                    clearedAwaitingTTY: clearedAwaiting,
                    hidden: req.hidden,
                    process: metadata.process,
                    group: metadata.foreground_group,
                    kernelName: kernelName,
                    program: program,
                    directory: directory,
                    interactiveShell: interactiveShell,
                    didDescribe: didDescribe,
                    changed: changed
                ))
            }
        }
        guard !resultsToDeliver.isEmpty else { return }
        DispatchQueue.main.async {
            for result in resultsToDeliver {
                result.pane?.applyBackgroundProcessPollResult(result)
            }
        }
    }
}
