import AppKit
import Observation
import Foundation
import FugueRPCWire
import FugueServerSettingsKit

public enum DeckCenterMode: String, CaseIterable {
    case conversation = "对话流"
    case terminal = "实时终端"
}

public enum DeckInspectorTab: String, CaseIterable {
    case changes = "Changes"
    case files = "Files"
    /// What was clicked last: a file, an image, a web page. Listed only while something is open.
    case preview = "Preview"
}

public struct DeckHostRuntime: Identifiable, Equatable {
    public var config: DeckHostConfig
    public var isConnected: Bool = false
    public var isConnecting: Bool = false
    public var errorMessage: String?
    public var sessions: [DeckSessionSnapshot] = []
    public var allSessions: [DeckSessionSnapshot] = []

    public var id: String { config.id }
}

public struct DeckAppServerRuntime: Identifiable {
    public let provider: DeckAppServerProvider
    public var executablePath: String?
    public var isAvailable: Bool
    public var isConnected: Bool = false
    public var isConnecting: Bool = false
    public var errorMessage: String?
    public var models: [DeckAppServerModel] = []
    public var threads: [DeckAppServerThreadSummary] = []

    public var id: String { provider.rawValue }
}

public struct DeckThreadItem: Identifiable {
    public let host: DeckHostRuntime
    public let session: DeckSessionSnapshot
    public let window: DeckWindowSnapshot

    public var id: String {
        DeckStore.threadKey(hostID: host.id, sessionID: session.session_id, windowID: window.window_id)
    }

    public var block: DeckBlockSnapshot? {
        window.activeAgentBlock ?? window.focusedBlock
    }
}

public struct DeckUnifiedThread: Identifiable {
    public enum Backing {
        case fugue(host: DeckHostRuntime, session: DeckSessionSnapshot, window: DeckWindowSnapshot)
        case appServer(DeckAppServerThreadSummary)
    }

    public let id: String
    public let title: String
    public let subtitle: String
    public let agentName: String
    public let backing: Backing
}

/// A model or reasoning level picked in Deck for an agent running in a terminal tab (Claude Code,
/// Codex, TRAE), not typed into it yet: it is typed as soon as the agent is idle with an empty
/// input box, or just before the tab's next prompt from Deck when that comes first.
public struct DeckPendingTerminalSettings: Equatable, Sendable {
    public var model: String?
    public var effort: String?

    public init(model: String? = nil, effort: String? = nil) {
        self.model = model
        self.effort = effort
    }

    public var isEmpty: Bool { model == nil && effort == nil }

    /// What to type into `agent`, each with its Enter, in order. Claude Code and agy: `/model`,
    /// then `/effort` (agy: each only when one word). Codex and TRAE: one
    /// `/model <model> --reasoning=<effort>`, which switches both for the session; it names the
    /// model the agent runs now (`runningModel`) when only the effort changed. None when that
    /// model is not known or is not one word.
    public func commands(for agent: DeckAgentPreset, runningModel: String? = nil) -> [String] {
        steps(for: agent, runningModel: runningModel).map(\.command)
    }

    /// The commands with the part of the switch each one makes.
    func steps(for agent: DeckAgentPreset, runningModel: String? = nil) -> [(command: String, part: DeckPendingTerminalSettings)] {
        switch agent {
        case .codex, .trae:
            guard let model = (model ?? runningModel)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !model.isEmpty, !model.contains(where: \.isWhitespace) else { return [] }
            return [("/model \(model)" + (effort.map { " --reasoning=\($0)" } ?? "") + "\r", self)]
        case .agy:
            // agy's `/model <name> <prompt>` runs the words after the name as a prompt: a model or
            // level of more than one word is not typed.
            let oneWord = { (value: String?) -> String? in
                guard let v = value?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty,
                      !v.contains(where: \.isWhitespace) else { return nil }
                return v
            }
            return [
                oneWord(model).flatMap { $0 == "default" ? nil : $0 }.map { ("/model \($0)\r", DeckPendingTerminalSettings(model: $0)) },
                oneWord(effort).map { ("/effort \($0)\r", DeckPendingTerminalSettings(effort: $0)) },
            ].compactMap { $0 }
        default:
            return [
                model.map { ("/model \($0)\r", DeckPendingTerminalSettings(model: $0)) },
                effort.map { ("/effort \($0)\r", DeckPendingTerminalSettings(effort: $0)) },
            ].compactMap { $0 }
        }
    }
}

@MainActor
@Observable
public final class DeckStore {
    // Fugue Server state
    public var hosts: [DeckHostRuntime] = []
    public var selectedHostID: String = DeckHostConfig.localMac.id
    public var selectedSessionID: String?
    public var selectedWindowID: String?

    // Codex & TRAE Native App-Server state
    public var appServerRuntimes: [DeckAppServerRuntime] = []
    public var selectedAppServerThreadKey: String?
    public var selectedModelByThread: [String: String] = [:]
    public var selectedEffortByThread: [String: String] = [:]
    /// The mode picked in Deck for a Codex / TRAE thread: sent with its next turn.
    public var accessModeByThread: [String: DeckAccessMode] = [:]
    /// The approval policy and sandbox a Codex / TRAE thread runs with, as its server reports them.
    public var appServerPermissionsByThread: [String: DeckAppServerPermissions] = [:]
    /// The mode a Claude Code started from Deck starts in. Bypass unless changed: what the user's
    /// Claude sessions run with.
    public internal(set) var claudeLaunchPermissionMode: DeckClaudePermissionMode = .bypassPermissions
    /// The thread whose Claude Code mode Deck is switching (Shift+Tab, one press at a time).
    public internal(set) var switchingPermissionModeThreadKey: String?
    public var planModeByThread: [String: Bool] = [:]
    /// The speed picked for a conversation (a Codex service tier id, or "default" for the
    /// standard speed): sent with each of its turns (`DeckStore+ServiceTier`).
    public var serviceTierByThread: [String: String] = [:]
    /// The speed a Codex thread runs with, as its app-server reports it ("default" for none).
    public var appServerServiceTierByThread: [String: String] = [:]
    public var activeTurnIDByThread: [String: String] = [:]
    @ObservationIgnored private var interruptsInFlight: Set<String> = []
    public var planStepsByThread: [String: [DeckPlanStep]] = [:]
    public var tokenUsageByThread: [String: DeckTokenUsageSnapshot] = [:]
    public var pendingApprovalByThread: [String: DeckAppServerApprovalRequest] = [:]
    public var pendingUserInputByThread: [String: DeckAppServerUserInputRequest] = [:]
    /// Claude Code questions (tool call ids) answered from Deck: their card stays away while the
    /// keys go in and until the log has the answer.
    public var answeringClaudeQuestionIDs: Set<String> = []
    private var choosingToolPermission: Set<String> = []
    /// The terminals whose new agent's "trust this folder?" the server answers
    /// (`agent.launch`'s `trust_folder`): no card asks the user meanwhile.
    var trustingFolder: Set<String> = []
    /// What was picked on a question's card when it was sent: the card comes back with it when
    /// the keys could not go in, instead of empty.
    public var claudeQuestionDrafts: [String: DeckClaudeQuestionAnswer] = [:]
    public var appServerTranscripts: [String: DeckStructuredTranscript] = [:]

    // Shared Workspace & Layout state
    public var centerMode: DeckCenterMode = .conversation
    public var sidebarVisible: Bool = true
    public var inspectorVisible: Bool = true
    /// Changes or Files: the side panel's tab for every conversation. A conversation's preview,
    /// when it shows, takes its place (`inspectorTab`).
    public var inspectorTabChoice: DeckInspectorTab = .changes
    /// The side panel's tab for the conversation on screen: Preview while its own preview shows,
    /// otherwise the shared choice.
    public var inspectorTab: DeckInspectorTab {
        get {
            let showingPreview = previewsByThread[previewOwnerKey]?.showing == true
            return showingPreview ? .preview : inspectorTabChoice
        }
        set {
            let key = previewOwnerKey
            if newValue == .preview {
                if var preview = previewsByThread[key], !preview.showing {
                    preview.showing = true
                    previewsByThread[key] = preview
                }
                return
            }
            if var preview = previewsByThread[key], preview.showing {
                preview.showing = false
                previewsByThread[key] = preview
            }
            if inspectorTabChoice != newValue { inspectorTabChoice = newValue }
        }
    }
    public var bottomTerminalVisible: Bool = false
    public var commandPaletteOpen: Bool = false
    public var isDarkMode: Bool = true
    /// Fugue's Show Activity (the sidebar's eye, ⌘.): the sidebar lists the agents by what they
    /// report (Blocked, Failed, Working, Done) instead of by session. Remembered across launches.
    public private(set) var sidebarShowsActivity: Bool = false
    /// Shortcut that sends a message from Deck's message composers (Enter or Command+Enter).
    /// Remembered across launches via `adoptPreferences(_:)`.
    public private(set) var sendShortcut: DeckSendShortcut = .defaultValue
    /// The Activity groups folded away, as Fugue's sidebar folds them: for as long as Deck runs.
    public var collapsedActivityGroups: Set<DeckActivityGroup> = []
    /// Since when each Activity row has been in its group (`activitySince`).
    @ObservationIgnored var activitySinceByKey: [String: (group: DeckActivityGroup, since: Date)] = [:]
    public var searchText: String = ""

    public var sidebarWidth: CGFloat = 264
    /// The side panel's width as last dragged to; a narrow window shows it narrower
    /// (`DeckInspectorWidth`).
    public var inspectorWidth: CGFloat = 436
    public var terminalHeight: CGFloat = 236

    public var activeTranscript: DeckStructuredTranscript?
    /// "加载更早的记录" is reading the agent's log (`loadEarlierTurns`).
    public internal(set) var isLoadingEarlierTurns = false
    /// Reads a page of earlier records (`DeckLocalTrackAReader.earlierTurns`); tests replace it.
    @ObservationIgnored var earlierTurnsLoader: @Sendable (_ source: String, _ path: String, _ before: Int) -> DeckParsedLog? =
        DeckLocalTrackAReader.earlierTurns
    public var activeGitStatus: DeckGitStatus = .empty {
        didSet {
            readActiveDiff()
        }
    }
    public private(set) var parsedDiffFiles: [DeckParsedDiffFile] = []
    public private(set) var totalDiffStat: DeckDiffStat = .zero
    /// Set while `show(_:)` sets `activeGitStatus`: its diff has been read.
    @ObservationIgnored private var readingShown: DeckGitReading?
    /// The long diff being read in the background, or to be read next (`readActiveDiff`).
    @ObservationIgnored private var statusToRead: DeckGitStatus?
    public private(set) var isReadingDiff = false

    public var activeRawTerminal: String = ""
    public var activeRawTerminalANSI: String = ""
    public var selectedDiffFile: String?
    public var inspectorFilterText: String = ""
    public var diffWrapLines: Bool = false
    public var collapsedDiffFileIDs: Set<String> = []
    public var workspaceListing: DeckWorkspaceListing = .empty
    public var workspaceError: String?
    /// Each conversation's preview: it belongs to the conversation it was opened in, and shows
    /// only while that conversation is on screen.
    public var previewsByThread: [String: DeckThreadPreview] = [:]
    /// What the inspector's Preview tab shows for the conversation on screen.
    public var previewItem: DeckPreviewItem? {
        get { previewsByThread[previewOwnerKey]?.item }
        set {
            let key = previewOwnerKey
            guard let newValue else {
                if previewsByThread[key] != nil { previewsByThread.removeValue(forKey: key) }
                return
            }
            var preview = previewsByThread[key] ?? DeckThreadPreview(item: newValue)
            preview.item = newValue
            previewsByThread[key] = preview
        }
    }
    /// The conversation a preview opened now belongs to; outside any (a new draft), its own slot.
    var previewOwnerKey: String { activeThreadKey ?? "__deck_no_thread__" }
    public var toastMessage: String?
    public private(set) var toastIsWarning = false
    /// A subagent's conversation shown read-only over the window (from the background strip or
    /// an Agent call's row).
    public var openedSubagent: DeckSubagentRef?
    /// Which subagent started which, from their meta files, for nesting the background strip.
    @ObservationIgnored let subagentParents = DeckSubagentParents()

    // Draft & Cross-Agent Handoff Composer state
    public static let draftComposerKey = "__deck_draft__"
    public var activeDraft: DeckDraftThread?
    public var pendingSessions: [DeckPendingSession] = []
    public var pendingTabs: [DeckPendingTab] = []
    public var selectedPendingTabID: String?
    public var launchingPendingTabID: String?
    public var launchingAgentInPendingTab: DeckAgentPreset?
    public var pendingAgentSwitch: DeckPendingAgentSwitch?
    public var modelPickerOpen: Bool = false {
        didSet { if modelPickerOpen, !oldValue { modelPickerOpened() } }
    }
    public var favoriteModelKeys: Set<String> = []
    /// Where the composer's model picker trigger is, in the window's content (`deck.root`).
    public var modelPickerTriggerFrame: CGRect = .zero
    /// The rows the open model picker gives ⌘1…⌘9 to, in order (`pickModelByShortcut`).
    @ObservationIgnored public var modelPickerShortcutItems: [DeckPickerModelItem] = []
    /// When each hosted Codex tab's thread was last read for its speed (`refreshHostedServiceTier`).
    @ObservationIgnored var hostedServiceTierReadAt: [String: Date] = [:]
    /// The same for a Codex tab of its own (`refreshTerminalServiceTier`).
    @ObservationIgnored var terminalServiceTierReadAt: [String: Date] = [:]
    /// Whether this Mac's `fugue-server` hosts each provider's app-server (`app_server.status`).
    public var hostedAppServerProviderEnabled: [DeckAppServerProvider: Bool] = [:]
    /// Whether a local terminal block's CLI is currently attached to this Mac's hosted app-server.
    public var hostedAppServerAttachedByBlockID: [String: Bool] = [:]
    /// A model or reasoning level picked for a Claude Code, Codex or TRAE terminal tab and not
    /// typed into it yet, keyed by thread (DeckStore+ModelSwitch): picking again only changes
    /// what will be typed.
    public var pendingTerminalSettingsByThread: [String: DeckPendingTerminalSettings] = [:]
    /// A switch typed into a Codex / TRAE tab, shown on the chip until the agent's footer shows it.
    public var terminalSettingsAwaitingByThread: [String: DeckPendingTerminalSettings] = [:]
    /// The switch being typed into each tab now: a prompt sent meanwhile waits for it.
    @ObservationIgnored var terminalSettingsApplyTasks: [String: Task<Void, Never>] = [:]
    public var discoveredModelsByAgent: [DeckAgentPreset: [DeckAppServerModel]] = [:]
    public var discoveringAgents: Set<DeckAgentPreset> = []
    public var antigravityOrchestratorConfig: DeckAntigravityOrchestratorConfig = DeckAntigravityOrchestratorConfig()
    public var antigravityOrchestratorByThread: [String: DeckAntigravityOrchestratorConfig] = [:]
    var hasCustomAntigravityOrchestratorEdit: Bool = false

    public var isDiscoveringModels: Bool {
        !discoveringAgents.isEmpty
    }

    // Per-thread stateful studio maps
    public var draftsByThread: [String: String] = [:]
    public var contextChipsByThread: [String: [DeckContextChip]] = [:]
    /// The image shown enlarged over the window (a click on an image in the conversation or the
    /// composer); nil when none is.
    public var lightboxImage: DeckLightboxItem?
    /// Files and folders of each local workspace for the composer's `@` list, built off the main
    /// thread. `mentionIndexVersion` is what views observe: it moves when an index is ready.
    @ObservationIgnored var mentionIndexByRoot: [String: (built: Date, entries: [DeckMentionEntry])] = [:]
    @ObservationIgnored var mentionIndexBuilding: Set<String> = []
    public internal(set) var mentionIndexVersion = 0
    /// Claude Code's and Cursor's own commands and skills per agent and local workspace
    /// (`<cli>|<root>`) for the composer's `/` list, read off the main thread: the composer asks for
    /// them while it draws, and reading the SKILL.md files of the user, the project and every
    /// plugin held the first frame (and every later one past the cache's 30 seconds).
    /// `composerCommandsVersion` moves when a read lands.
    @ObservationIgnored var customCommandsByKey: [String: (built: Date, commands: [DeckComposerCommand])] = [:]
    @ObservationIgnored var customCommandsReading: Set<String> = []
    public internal(set) var composerCommandsVersion = 0
    /// Most recent first; ranks them up in the `@` list.
    @ObservationIgnored public private(set) var recentMentionPaths: [String] = []
    /// The last `@` ranking: the composer redraws for many reasons while the query stays put.
    @ObservationIgnored var mentionRankMemo: (key: String, result: [DeckMentionEntry])?
    /// The conversation each terminal tab showed when it was left, most recent last. Shown again
    /// the moment the tab is re-entered: reading it afresh (a capture of the terminal plus the
    /// agent's log) took 150–300 ms, which the reader spent looking at nothing. A saved position
    /// goes with it: the end of the log alone is another conversation to it.
    @ObservationIgnored var leftTranscripts: [DeckLeftTranscript] = []
    /// Kept whatever they take; more while all of them take no more than `leftTranscriptBytes`
    /// (0.5 to 3 MB each, most of it shared with the reader's own copy of the log).
    static let leftTranscriptsAlwaysKept = 12
    static let leftTranscriptBytes = 48 * 1024 * 1024
    /// The ends of this Mac's agent tabs' logs, read before the tabs are opened (DeckStore+ReadAhead).
    @ObservationIgnored var readAheadTranscripts: [String: (transcript: DeckStructuredTranscript, at: Date)] = [:]
    /// What each listed tab's row derives from it, kept while the tab is unchanged (`DeckRowMemo`).
    @ObservationIgnored let rowMemo = DeckRowMemo()
    /// This Mac's tabs as its server listed them and as given the server's features, by window.
    @ObservationIgnored private var featuredLocalTabs: (features: [String], tabs: [String: (input: DeckWindowSnapshot, output: DeckWindowSnapshot)]) = ([], [:])
    /// Every terminal the hosts list, with the listings it was built from (`purgeUnlistedTerminals`).
    @ObservationIgnored var listedTerminals: (listings: [[DeckSessionSnapshot]], ids: Set<String>) = ([], [])
    /// This Mac's listing and the transports written from it, to tell a refresh that would write
    /// the same ones.
    @ObservationIgnored private var lastLocalTransports: (listing: [DeckSessionSnapshot], session: [String: DeckTerminalTransport],
                                                          window: [String: DeckTerminalTransport], block: [String: DeckTerminalTransport])?
    /// Empty or unavailable logs should not be reopened on every sidebar refresh.
    @ObservationIgnored var readAheadMisses: [String: (blockID: String, group: Int32, output: UInt64, at: Date)] = [:]
    @ObservationIgnored var readAheadTask: Task<Void, Never>?
    /// Bumped to put the cursor in the composer (a quote started elsewhere).
    public internal(set) var composerFocusRequest = 0
    /// Deck is driving the selected tab's terminal itself until then (DeckStore+TerminalInput).
    @ObservationIgnored var terminalInputPause: DeckTerminalInputPause?
    /// Why `clearTerminalInputBeforeSending` said no, for the user.
    @ObservationIgnored var terminalInputFailure = ""
    @ObservationIgnored var terminalInputLoop: Task<Void, Never>?
    /// Tests put a terminal of their own behind the selected tab.
    @ObservationIgnored var terminalInputPortOverride: ((String) -> DeckTerminalInputPort?)?
    /// Shows the menu of a control-clicked link that reached the `openURL` action
    /// (`DeckLinkClick`); nil pops up `DeckLinkMenu` at the pointer. Tests take the URL instead.
    @ObservationIgnored var presentLinkMenu: ((URL) -> Void)?
    /// Opens a web address in the default browser.
    @ObservationIgnored var openExternalURL: (URL) -> Void = { NSWorkspace.shared.open($0) }
    /// Where 复制链接 puts a link.
    @ObservationIgnored var linkPasteboard: () -> NSPasteboard = { .general }
    /// Shows a link's file in Finder (在 Finder 中显示).
    @ObservationIgnored var showInFinder: (DeckFinderReveal) -> Void = { $0.show() }
    /// The image being read for 复制图片; a newer copy takes its place (`copyImage`).
    @ObservationIgnored var imageCopy: Task<Void, Never>?
    /// Side questions (`/btw`) asked from each composer, latest last (DeckStore+SideQuestions,
    /// DeckStore+ServerSideQuestions).
    public internal(set) var sideQuestionsByThread: [String: [DeckSideQuestion]] = [:]
    @ObservationIgnored var dismissedSideQuestions: [String: DeckDismissedSideQuestion] = [:]
    /// Tests stand in for the server that tells a tab's side question (DeckStore+ServerSideQuestions).
    @ObservationIgnored var sideQuestionRouteOverride: ((String) -> DeckSideQuestionRoute)?
    /// Tests stand in for the server that works a tab's agent queue (DeckStore+AgentQueue).
    @ObservationIgnored var agentQueueOverride: ((String) -> DeckAgentQueueCall?)?
    @ObservationIgnored var lastServerSideQuestionRead: (threadKey: String, at: Date)?
    @ObservationIgnored var readingServerSideQuestion = false
    /// Counts what was asked on or closed from here: a read from before that is out of date.
    @ObservationIgnored var sideQuestionChanges = 0
    /// Typed under a side chat's card, by tab.
    var sideQuestionDrafts: [String: String] = [:]
    @ObservationIgnored var askingOnInSideQuestion: Task<Void, Never>?
    /// Passages quoted for the next prompt of each composer.
    public internal(set) var quotesByThread: [String: [DeckQuote]] = [:]
    /// Prompts typed into a terminal tab, shown until its agent writes them to its conversation.
    public internal(set) var pendingPromptsByThread: [String: [DeckPendingPrompt]] = [:]
    /// The prompt sent while its conversation is still being made (`DeckOutgoingPrompt`).
    public internal(set) var outgoingPrompt: DeckOutgoingPrompt?
    public var promptHistoryByThread: [String: [String]] = [:]
    public var workingSinceByThread: [String: Date] = [:]
    public var threadActivityByKey: [String: DeckActivityState] = [:] {
        didSet { noteLinkedAppServerActivityChanges(from: oldValue) }
    }
    /// The server's activity of each terminal row whose fugue-server publishes it (`activity.v1`),
    /// by thread key: the row's state, since, unread mark, background work and composer come
    /// from it alone (DeckStore+ServerActivity). Rows of older servers are not in it.
    public internal(set) var serverActivityByKey: [String: DeckServerActivity] = [:]
    /// Each terminal row's agent's to-do list (`activity.todos`), by thread key, from whichever
    /// terminal of the tab carries one (DeckStore+Todos). Rows without a list are not in it.
    public internal(set) var serverTodosByKey: [String: DeckRowTodos] = [:]
    /// The to-do card above the composer, unfolded (true) or folded (false) by the user, per
    /// thread; nil follows the card's own rule (`AgentTodoCardRule.folded`).
    public internal(set) var todoCardExpandedByKey: [String: Bool] = [:]
    /// The last server activity taken for each block and when, to drop older readings by `rev`.
    @ObservationIgnored var heldServerActivity: [String: (activity: DeckServerActivity, at: Date)] = [:]
    /// Each listed terminal's row (DeckStore+ServerActivity), for the events that name a block.
    @ObservationIgnored var serverActivityRows: [String: DeckServerActivityRow] = [:]
    /// The listed terminals whose server publishes their activity.
    @ObservationIgnored var activityBlockIDs: Set<String> = []
    /// The listed terminals' servers' `features`, by block id (nil: not said).
    @ObservationIgnored var serverFeaturesByBlockID: [String: [String]?] = [:]
    /// The `features` of the servers Deck reaches itself, by host id.
    @ObservationIgnored var directServerFeatures: [String: [String]] = [:]
    /// Attachments on their way to a remote host, or there (`DeckStore+RemoteAttachments.swift`).
    @ObservationIgnored var attachmentUploads: [AttachmentUploadKey: AttachmentUpload] = [:]
    /// Composers whose prompt goes once its attachments are on their host.
    @ObservationIgnored var attachmentSendsWaiting: Set<String> = []
    /// Each remote host's home (`server.info`), for `~` typed for that host (`DeckHostFolders`).
    public internal(set) var hostHomes: [String: DeckHostHome] = [:]
    /// Each remote host's recent folders as its server reports them (`fs.recent_dirs`).
    public internal(set) var serverRecentFoldersByHost: [String: [String]] = [:]
    /// The folders Deck started sessions in on each remote host, newest first.
    public internal(set) var deckUsedFoldersByHost: [String: [String]] = [:]
    /// Where those are kept (nil: not kept, as in tests).
    @ObservationIgnored var usedFoldersDefaults: UserDefaults?
    @ObservationIgnored var hostFoldersFetchedAt: [String: Date] = [:]
    /// The missing-folder prompt or the path input (`DeckHostFolders`).
    public var folderSheet: DeckFolderSheet?
    /// A remote folder is being checked before a send or launch.
    public internal(set) var folderCheckInFlight = false
    /// The last "folder not found, opened in …" notice for an older server (tests read it).
    public internal(set) var lastFolderFallbackNotice: String?
    /// A server refused to start in a missing folder (`require_cwd`) during the last start.
    @ObservationIgnored var lastFolderRefusal: (hostID: String, problem: DeckFolderProblem, path: String)?
    /// The attention (turn and phase) of each block already marked seen from Deck.
    @ObservationIgnored var markedSeenAttention: [String: String] = [:]
    /// Whether the user is looking at Deck (it is in front): only then is a shown reply seen.
    @ObservationIgnored var deckIsInFront: () -> Bool = {
        NSApplication.shared.isActive && NSApplication.shared.keyWindow?.isVisible == true
    }
    /// What Deck last reported to the server for each linked App-Server thread, and when.
    @ObservationIgnored var reportedAppServerActivity: [String: (signature: String, at: Date)] = [:]
    /// App-Server threads whose linked tab's server took no report (an older one).
    @ObservationIgnored var appServerReportRefused: Set<String> = []
    @ObservationIgnored var appServerReportTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored var appServerLeaseTask: Task<Void, Never>?
    /// How often a linked thread's report is renewed (tests shorten it).
    @ObservationIgnored var appServerReportRenewal: TimeInterval = 10
    /// Tests say which linked threads' App-Server is connected.
    @ObservationIgnored var appServerReportLiveOverride: ((String) -> Bool)?
    public var unreadCompletedThreads: Set<String> = []
    public var pinnedThreadKeys: Set<String> = []
    public var diffStatByThread: [String: DeckDiffStat] = [:]
    public var collapsedHostIDs: Set<String> = []
    public var collapsedProviderIDs: Set<String> = []
    public var collapsedSessionKeys: Set<String> = []
    public var isRefreshingActiveThread: Bool = false
    public var scrollToBottomTrigger: Int = 0
    /// Per-thread conversation scroll bookmarks (non-published to avoid triggering SwiftUI diffs during live scrolling).
    @ObservationIgnored public private(set) var scrollBookmarkByThread: [String: DeckThreadScrollBookmark] = [:]

    // Optional showcase fixtures (`--demo-showcase` only)
    private var demoTranscripts: [String: DeckStructuredTranscript] = [:]
    private var demoGitStatuses: [String: DeckGitStatus] = [:]
    private var demoListings: [String: [String: DeckWorkspaceListing]] = [:]
    private var demoFiles: [String: DeckFilePreview] = [:]
    private var demoRawTerminals: [String: String] = [:]
    public private(set) var isDemoShowcase: Bool = false

    /// Tests: where 下载 saves a remote file, in place of the Downloads folder.
    @ObservationIgnored var downloadsFolderOverride: URL?

    // Live transport clients
    private var clients: [String: DeckServerClient] = [:]

    /// A host's live server connection, for this type's code in other files.
    func connectedClient(hostID: String) -> DeckServerClient? {
        guard let client = clients[hostID], client.isConnected else { return nil }
        return client
    }

    /// The host whose live connection `server` is (a route to a terminal names the client).
    func hostID(of server: DeckServerClient) -> String? {
        clients.first { $0.value === server }?.key
    }
    var appServerClients: [DeckAppServerProvider: DeckAppServerClient] = [:]
    private var resumedAppServerThreadKeys: Set<String> = []
    /// Threads a linked tab's terminal UI started (`/clear`, `/new`) that have no turn yet: the
    /// app-server cannot resume or read them until the first prompt, so loading them fails
    /// quietly and is tried again.
    @ObservationIgnored var appServerThreadsAwaitingFirstTurn: Set<String> = []
    @ObservationIgnored private var streamingAgentTextByItem: [String: String] = [:]
    @ObservationIgnored private var streamingReasoningByItem: [String: String] = [:]
    @ObservationIgnored private var streamingCommandOutputByItem: [String: String] = [:]
    var preferredModelByAgent: [DeckAgentPreset: String] = [:]
    /// The commands registered on each host, their models, and the ones that did not start, by the
    /// composer that holds their message (`DeckStore+AgentCommands`).
    public internal(set) var agentCommandsByHost: [String: [AgentCommandDTO]] = [:]
    var agentCommandModels: [String: DeckCommandModels] = [:]
    var agentCommandNames: [String: String] = [:]
    public internal(set) var commandFailures: [String: DeckCommandFailure] = [:]
    /// Why `createThread` last started nothing, when a registered command was to be started.
    @ObservationIgnored var lastCommandFailure: DeckCommandFailure?

    /// The Terminal session the conversations Fugue Agents starts go to.
    public nonisolated static let deckTerminalSessionLabel = "Fugue Agents"
    /// That session's label before the rename (Fugue Deck); a session so named is still the one.
    public nonisolated static let legacyDeckTerminalSessionLabel = "Deck"
    /// Tests: the directory holding the scratch fugue-server's socket (`server.sock`) Deck uses as
    /// this Mac's server (never started by Deck). Nil: this Mac's real server.
    public var localControlDirectory: String?
    /// Each connected server's `agent.catalog`, by host id (`DeckStore+AgentCatalog`).
    public internal(set) var agentCatalogByHost: [String: DeckServerAgentCatalog] = [:]
    /// The selected Codex tabs' own `agent.catalog` entry, by block id (`refreshCodexThreadCatalog`).
    public internal(set) var codexCatalogByBlock: [String: DeckServerAgentCatalog] = [:]
    /// The model the server started Codex on in a new tab instead of the one asked for
    /// (`model_replaced`), by thread key until the tab's own settings are kept (`rememberStart`).
    @ObservationIgnored var replacedModelByThread: [String: String] = [:]
    /// Each host's local account-level quota snapshots for supported agents (`DeckStore+Quota`).
    public internal(set) var agentQuotaByHost: [String: [DeckAgentPreset: DeckAgentQuotaSnapshot]] = [:]
    /// Whether Deck reads its hosts' `agent.catalog` on connecting (not in tests, which ask).
    @ObservationIgnored var autoFetchAgentCatalog = false
    @ObservationIgnored var agentCatalogFetches: Set<String> = []
    @ObservationIgnored var agentQuotaFetches: Set<String> = []
    @ObservationIgnored var didStartOwnAgentDiscovery = false
    /// Whether Deck's remote hosts are the list this Mac's server keeps (`remote_hosts.v1`); false
    /// while they come from Deck's own old list, read only (an older or unreachable server).
    public internal(set) var remoteHostsFromRegistry = false
    /// The host the Edit Host sheet is open for.
    public var editingRemoteHost: DeckHostConfig?
    /// Where Deck's old host list is read from (nil: none, as in tests against a scratch server).
    @ObservationIgnored var legacyHostsDefaults: UserDefaults?
    @ObservationIgnored var didLoadLegacyHosts = false
    /// A terminal "Show in Terminal" was asked for while no Fugue Terminal app runs: Deck offers
    /// to open the app (`openTerminalAppAndReveal`).
    public var terminalAppMissingForReveal: String?
    /// Tests: whether a Terminal app runs, and what opening it does.
    @ObservationIgnored var terminalAppRunningOverride: (() -> Bool)?
    @ObservationIgnored var openTerminalAppOverride: (() -> Void)?
    /// Whether this Mac's server has the web shell on (`webshell.status`), refreshed with its listing.
    @ObservationIgnored var webShellOnByHost: [String: Bool] = [:]
    @ObservationIgnored private var lastLocalServerReconnect: Date = .distantPast
    /// This Mac's server is restarting and keeps its terminals (`server.stopping` with
    /// `keep_terminals`, or Fugue Agents' own update of a server with PTY holders): until then the
    /// tabs stay listed as they are while no server answers, and Fugue Agents connects again as
    /// soon as the next server does (`DeckStore+ServerRestart.swift`).
    @ObservationIgnored var localServerRestartKeepsTabsUntil: Date?
    /// Connected to this Mac's server, also to the next one after a restart (`DeckInstallWatch`).
    @ObservationIgnored var onLocalServerConnected: (() -> Void)?
    @ObservationIgnored var localServerRestartReconnecting = false
    public var linkedTerminalByAppServerKey: [String: DeckTerminalLink] = [:]
    /// Conversations kept on screen after an in-place agent switch, per thread key, oldest first.
    public private(set) var carriedHistoryByThread: [String: [DeckCarriedSegment]] = [:]
    /// Where carried conversations are saved. Nil keeps them in memory only.
    var carriedHistoryStoreURL: URL?
    private var attachingLinkedTabKeys: Set<String> = []
    /// Pasted images riding with prompts on their way, by prompt text (`ridePromptImages`).
    @ObservationIgnored var promptImagesByText: [String: (images: [DeckPastedImage], at: Date)] = [:]
    /// Images Deck sent with a prompt whose agent logs none it can show (TRAE keeps only an
    /// upload key), by `threadKey|turnID` of the agent's turn: they stay in its bubble.
    @ObservationIgnored var sentImagesByTurn: [String: [DeckTurnImage]] = [:]
    /// Pending prompts Deck holds back while a model / effort switch goes in first: not typed
    /// yet, so the agent is not taking them up (`ownTurnRestsOnBackgroundWork`).
    @ObservationIgnored var heldPromptIDs: Set<String> = []
    /// Held prompts taken back into the composer (编辑) before Deck typed them: the send waiting
    /// for its model switch drops them (`takeWithdrawal`).
    @ObservationIgnored var withdrawnPromptIDs: Set<String> = []
    /// Tabs whose queued prompts Deck is pulling back from the agent just now (编辑): their
    /// bubbles offer no edit until it is over.
    public internal(set) var promptEditsInFlight: Set<String> = []
    /// Prompts Deck typed whose agent has not been seen working on them yet, by thread: until it
    /// is, a reading of the tab from before it took the prompt does not end its "思考中"
    /// (`activityAfterSentPrompt`).
    @ObservationIgnored var sentPromptsAwaitingStart: [String: DeckSentPromptAwaitingStart] = [:]
    /// Prompts Deck handed to Codex's / TRAE's own queue, by thread, as `queueKey` texts: an
    /// interrupted turn leaves them there (`DeckStore+QueueAfterInterrupt`).
    @ObservationIgnored var agentQueueDeliveries: [String: Set<String>] = [:]
    /// Prompts sent for an interrupt, as "promptID|turn": once per interrupt.
    @ObservationIgnored var interruptSendTried: Set<String> = []
    /// When the selected tab's agent was first seen resting after an interrupt, in which turn.
    @ObservationIgnored var interruptRestingSince: [String: (turn: UInt64, at: Date)] = [:]
    /// The clipboard pasted images are lent through (tests give their own).
    @ObservationIgnored var imagePasteboard: NSPasteboard = .general
    private static let maxCarriedSegments = 8
    private static let maxCarriedTurnsPerSegment = 120
    public var deckOwnedAppServerKeys: Set<String> = []
    /// App-Server threads whose terminal tab Fugue has listed (or that Deck had linked before it
    /// started): when such a tab is gone, so is the thread's row.
    @ObservationIgnored var linkedTabsSeenLive: Set<String> = []
    /// Reads which App-Server thread a Codex / TRAE tab runs, to find a linked thread's tab again
    /// after a restart (`DeckStaleTerminalLinks`). Tests give their own.
    @ObservationIgnored var terminalThreadResolver: @Sendable (DeckBlockSnapshot, DeckAppServerProvider) -> String? = { block, provider in
        DeckStore.runningAppServerThreadID(block: block, provider: provider)
    }
    /// For a terminal tab whose model or effort was picked in Deck: the agent's latest logged turn
    /// when it was picked. The pick shows until the agent logs a turn after it, which then tells
    /// what runs (the pick, or what `/model` typed in the terminal made of it).
    var explicitSettingsAnchorByThread: [String: String] = [:]
    /// Codex's and TRAE's `config.toml` defaults on this Mac, read at most every 30 s.
    @ObservationIgnored var agentConfigDefaults: [DeckAgentPreset: (read: Date, model: String?, effort: String?)] = [:]
    /// The model last read from each Cursor tab's footer, by thread (`activeTerminalCursorModelName`).
    @ObservationIgnored var cursorFooterModelByThread: [String: String] = [:]
    /// The model and effort each agy tab reports through its status line payload (`agent.status`
    /// with source "statusline"), by thread (`activeTerminalAntigravityStatus`).
    @ObservationIgnored var antigravityStatusByThread: [String: DeckPendingTerminalSettings] = [:]
    /// Where the selected thread is remembered for the next launch (nil: not remembered, as in
    /// tests against a mock Fugue, which set their own).
    @ObservationIgnored var selectionDefaults: UserDefaults?
    static let lastSelectedThreadKey = "fugue.deck.lastSelectedThread.v1"
    /// Where Deck's preferences (the eye, composer send shortcut) are kept (nil: not kept, as in
    /// tests against a mock Fugue, which pass their own to `adoptPreferences`).
    @ObservationIgnored var preferenceDefaults: UserDefaults?
    static let sidebarShowsActivityKey = "fugue.deck.sidebarShowsActivity.v1"
    static let sendShortcutKey = DeckSendShortcut.defaultsKey
    /// Bumped by every selection the user (or an action of theirs) makes; the fallback that
    /// picks a tab when none is selected does not count.
    @ObservationIgnored var explicitSelections = 0
    public private(set) var appServerThreadIDByTerminalBlockID: [String: String] = [:]
    var blockTransportByID: [String: DeckTerminalTransport] = [:]
    /// Windows Deck started an agent in, by window id: listed as that agent from the update in
    /// which Fugue first lists them, before Fugue sees the agent run (its shell starts first).
    /// Dropped once Fugue reports the agent, or the window is gone.
    public internal(set) var launchedAgentWindows: [String: DeckLaunchedAgentWindow] = [:]
    /// The agent an empty conversation's tab is being restarted with (by thread key), until the
    /// tab runs it: the page and the composer show that agent from the moment it is picked.
    public internal(set) var agentRestartingInTab: [String: DeckAgentPreset] = [:]
    /// Shell windows Deck is about to close (the one Fugue opens a new session with): never
    /// listed, so the eye toggle's full list does not flash them. Dropped once they are gone.
    @ObservationIgnored var windowsClosingForLaunch: [String: Date] = [:]
    /// Conversations Deck started in a new tab's window, by window id, until the agent's own log
    /// has them (`DeckFreshConversation`).
    @ObservationIgnored var freshConversationsByWindowID: [String: DeckFreshConversation] = [:]
    private var windowTransportByID: [String: DeckTerminalTransport] = [:]
    private var sessionTransportByID: [String: DeckTerminalTransport] = [:]

    func terminalTransport(block blockID: String) -> DeckTerminalTransport? { blockTransportByID[blockID] }
    func terminalTransport(window windowID: String) -> DeckTerminalTransport? { windowTransportByID[windowID] }
    func terminalTransport(session sessionID: String) -> DeckTerminalTransport? { sessionTransportByID[sessionID] }
    @ObservationIgnored private var hostEventDebounceTasks: [String: Task<Void, Never>] = [:]
    /// Remote hosts' runs of failed tries and their next try (`DeckStore+HostReconnect.swift`).
    @ObservationIgnored var hostRetries: [String: DeckHostRetry] = [:]
    /// Bumped by each connect of a host: a connect that a later one overtook lets its client go.
    @ObservationIgnored var hostConnectGenerations: [String: Int] = [:]
    @ObservationIgnored var hostPinging: Set<String> = []
    @ObservationIgnored var hostHeartbeat: Task<Void, Never>?
    @ObservationIgnored var hostReconnectTriggers: FugueReconnectTriggers?
    @ObservationIgnored var lastHostNudgePing: Date = .distantPast
    @ObservationIgnored private var hostRefreshInFlight: Set<String> = []
    @ObservationIgnored private var hostRefreshNeedsFollowUp: Set<String> = []
    @ObservationIgnored private var hostRefreshNeedsWholeState: Set<String> = []
    @ObservationIgnored private var backgroundActiveRefreshInFlight: Bool = false
    @ObservationIgnored private var dirListingStampByCwd: [String: String] = [:]
    public var dismissedCompletedGoalsByThread: [String: String] = [:]

    /// The `/goal` state to show above the composer (hiding a completed goal the user dismissed).
    public var visibleGoalState: DeckGoalState? {
        guard let key = activeThreadKey, let goal = activeTranscript?.goal_state else { return nil }
        if goal.status == .complete, dismissedCompletedGoalsByThread[key] == goal.objective {
            return nil
        }
        return goal
    }

    public func dismissCompletedGoal(_ goal: DeckGoalState) {
        guard let key = activeThreadKey else { return }
        dismissedCompletedGoalsByThread[key] = goal.objective
    }

    @ObservationIgnored private var activeSubscribedHostID: String?
    @ObservationIgnored private var activeSubscribedBlockID: String?
    @ObservationIgnored private var activeSubscribedStreamID: UInt32?
    @ObservationIgnored private var pollTimer: Timer?
    @ObservationIgnored private var pollTickCount: Int = 0
    @ObservationIgnored private var toastTask: Task<Void, Never>?

    private let linkedTerminalTabsKey = "fugue.deck.linkedTerminalTabs.v1"
    private let themeKey = "fugue.deck.darkMode.v1"
    private let sidebarWidthKey = "fugue.deck.sidebarWidth.v1"
    private let inspectorWidthKey = "fugue.deck.inspectorWidth.v1"
    private let terminalHeightKey = "fugue.deck.terminalHeight.v1"
    private let pinnedThreadsKey = "fugue.deck.pinnedThreads.v1"
    private let favoriteModelsKey = "fugue.deck.favoriteModels.v1"
    let claudeLaunchPermissionModeKey = "fugue.deck.claudeLaunchPermissionMode.v1"

    public init(autoStart: Bool = true, localControlDirectory: String? = nil) {
        self.localControlDirectory = localControlDirectory
        let ud = UserDefaults.standard
        if ud.object(forKey: themeKey) != nil {
            isDarkMode = ud.bool(forKey: themeKey)
        }
        if ud.object(forKey: sidebarWidthKey) != nil {
            sidebarWidth = Self.clampedSidebarWidth(CGFloat(ud.double(forKey: sidebarWidthKey)))
        }
        if ud.object(forKey: inspectorWidthKey) != nil {
            inspectorWidth = Self.clampedInspectorWidth(CGFloat(ud.double(forKey: inspectorWidthKey)))
        }
        if ud.object(forKey: terminalHeightKey) != nil {
            terminalHeight = Self.clampedTerminalHeight(CGFloat(ud.double(forKey: terminalHeightKey)))
        }
        if let savedPins = ud.array(forKey: pinnedThreadsKey) as? [String] {
            pinnedThreadKeys = Set(savedPins)
        }
        if let savedFavModels = ud.array(forKey: favoriteModelsKey) as? [String] {
            let migrated = Self.migratedFavoriteModelKeys(savedFavModels)
            favoriteModelKeys = migrated
            if migrated != Set(savedFavModels) {
                ud.set(Array(migrated).sorted(), forKey: favoriteModelsKey)
            }
        }
        if let saved = ud.string(forKey: claudeLaunchPermissionModeKey),
           let mode = DeckClaudePermissionMode(rawValue: saved) {
            claudeLaunchPermissionMode = mode
        }
        antigravityOrchestratorConfig = DeckModelCatalog.loadAntigravityOrchestratorSettings(catalog: [])

        appServerRuntimes = DeckAppServerProvider.allCases.map { provider in
            let bin = provider.resolveExecutablePath()
            return DeckAppServerRuntime(
                provider: provider,
                executablePath: bin,
                isAvailable: bin != nil
            )
        }

        if CommandLine.arguments.contains("--appearance-light") {
            isDarkMode = false
        }

        if CommandLine.arguments.contains("--demo-showcase")
            || ProcessInfo.processInfo.environment["FUGUE_DECK_DEMO_SHOWCASE"] == "1" {
            loadDemoShowcase()
            return
        }

        linkedTerminalByAppServerKey = loadLinkedTerminalTabs()
        deckOwnedAppServerKeys = Set(linkedTerminalByAppServerKey.keys)
        linkedTabsSeenLive = deckOwnedAppServerKeys
        if localControlDirectory == nil {
            if autoStart {
                selectionDefaults = .standard
                adoptPreferences(.standard)
                loadUsedFolders(from: .standard)
            }
            carriedHistoryStoreURL = Self.defaultCarriedHistoryStoreURL
            loadCarriedHistory()
        }

        // The remote hosts come from this Mac's server once Deck reaches it (`adoptRemoteHosts`).
        hosts = [DeckHostRuntime(config: .localMac)]
        if localControlDirectory == nil { legacyHostsDefaults = .standard }

        if autoStart {
            Task { await connectAllAppServers() }
            Task { await connectAllInitialHosts() }
            if localControlDirectory == nil && !isDemoShowcase {
                // Agents and their models come from this Mac's server's `agent.catalog` once Deck
                // reaches it (`startAgentDiscovery`); Deck asks the CLIs itself only without it.
                autoFetchAgentCatalog = true
                // Whichever of Fugue and Fugue Agents opens first starts this Mac's fugue-server.
                Task.detached(priority: .utility) { DeckLocalServer.ensureRunning() }
            }
            startRefreshLoop()
        }
    }

    /// Writes only when the value differs. Every write to a tracked property invalidates the views
    /// that read it, so a background refresh that brings the same data must not write at all.
    func setIfChanged<T: Equatable>(_ keyPath: ReferenceWritableKeyPath<DeckStore, T>, _ value: T) {
        if self[keyPath: keyPath] != value {
            self[keyPath: keyPath] = value
        }
    }

    deinit {
        pollTimer?.invalidate()
        for task in hostEventDebounceTasks.values {
            task.cancel()
        }
        // The observation macro turns tracked properties into actor-isolated accessors; a deinit
        // reads the storage behind them.
        for client in _appServerClients.values {
            client.stop()
        }
    }

    public func shutdownAllTransports() {
        pollTimer?.invalidate()
        for task in hostEventDebounceTasks.values {
            task.cancel()
        }
        hostEventDebounceTasks.removeAll()
        appServerLeaseTask?.cancel()
        appServerLeaseTask = nil
        for client in appServerClients.values {
            client.stop()
        }
        for client in clients.values {
            client.disconnect()
        }
    }

    /// Whether two listings name the same sessions, tabs and terminals in the same order.
    nonisolated static func sameIDs(_ a: [DeckSessionSnapshot], _ b: [DeckSessionSnapshot]) -> Bool {
        guard a.count == b.count else { return false }
        for (x, y) in zip(a, b) {
            guard x.session_id == y.session_id, x.windows.count == y.windows.count else { return false }
            for (v, w) in zip(x.windows, y.windows) {
                guard v.window_id == w.window_id, v.blocks.count == w.blocks.count else { return false }
                for (p, q) in zip(v.blocks, w.blocks) where p.block_id != q.block_id { return false }
            }
        }
        return true
    }

    nonisolated public static func threadKey(hostID: String, sessionID: String, windowID: String) -> String {
        "\(hostID)::\(sessionID)::\(windowID)"
    }

    public static func clampedSidebarWidth(_ width: CGFloat) -> CGFloat {
        min(max(width, 220), 360)
    }

    public static func clampedInspectorWidth(_ width: CGFloat) -> CGFloat {
        max(width, DeckInspectorWidth.minimum)
    }

    public static func clampedTerminalHeight(_ height: CGFloat) -> CGFloat {
        min(max(height, 140), 480)
    }

    public func persistLayoutDimensions() {
        let ud = UserDefaults.standard
        ud.set(Double(sidebarWidth), forKey: sidebarWidthKey)
        ud.set(Double(inspectorWidth), forKey: inspectorWidthKey)
        ud.set(Double(terminalHeight), forKey: terminalHeightKey)
    }

    // MARK: - Unified Selection Helpers

    public var selectedHost: DeckHostRuntime? {
        hosts.first(where: { $0.id == selectedHostID }) ?? hosts.first
    }

    public var activePendingTab: DeckPendingTab? {
        guard let selectedPendingTabID else { return nil }
        return pendingTabs.first(where: { $0.id == selectedPendingTabID })
    }

    public var selectedSession: DeckSessionSnapshot? {
        guard activeDraft == nil, selectedPendingTabID == nil, let sid = selectedSessionID, let host = selectedHost else { return nil }
        return host.sessions.first(where: { $0.session_id == sid })
    }

    public var selectedWindow: DeckWindowSnapshot? {
        guard let session = selectedSession else { return nil }
        if let wid = selectedWindowID, let win = session.windows.first(where: { $0.window_id == wid }) {
            return win
        }
        if let active = session.active_window_id, let win = session.windows.first(where: { $0.window_id == active }) {
            return win
        }
        return session.windows.first
    }

    public var selectedBlock: DeckBlockSnapshot? {
        guard activeDraft == nil, selectedPendingTabID == nil, selectedAppServerThreadKey == nil else { return nil }
        return selectedWindow?.activeAgentBlock
    }

    /// What the selected terminal's agent left running in the background (a shell, a Monitor).
    public var activeBackgroundTasks: [DeckProgramStatus] {
        selectedBlock?.backgroundTasks ?? []
    }

    /// What the selected terminal's agent has running apart from its own turn (subagents,
    /// shells), with its own turn as the log and screen tell it.
    public var activeBackgroundWork: DeckBackgroundWork? {
        // The server classifies it, the agent's own turn read from its log for every tab.
        if let key = activeThreadKey, let server = serverActivityByKey[key] { return server.backgroundWork }
        guard let work = selectedBlock?.backgroundWork else { return nil }
        return work.refined(ownTurnOver: activeTranscript?.own_turn_over)
    }

    /// The background state a sidebar row shows for a terminal tab; the selected one's as the
    /// conversation shows it.
    public func backgroundWork(forThreadKey key: String, block: DeckBlockSnapshot?) -> DeckBackgroundWork? {
        if let server = serverActivityByKey[key] { return server.backgroundWork }
        if key == activeThreadKey, block?.block_id == selectedBlock?.block_id {
            return activeBackgroundWork
        }
        return block?.backgroundWork
    }

    /// Where the logs of the selected tab's subagents are read.
    public var activeSubagentLogs: DeckSubagentLogs {
        guard !activeThreadIsLocal, let client = clients[selectedHostID], let block = selectedBlock else { return .thisMac }
        return DeckSubagentLogs(client: client, blockID: block.block_id)
    }

    /// The log of one of the selected Claude Code tab's subagents, when it can be read.
    public func subagentLogPath(agentID: String) -> String? {
        guard let transcript = activeTranscript, transcript.source == "track_a_claude" else { return nil }
        guard activeThreadIsLocal else {
            return transcript.background?.tasks.first { $0.id == agentID && !agentID.isEmpty }?.log
        }
        guard let sessionLog = transcript.source_path,
              let path = DeckSubagentRef.logPath(sessionLogPath: sessionLog, agentID: agentID),
              FileManager.default.fileExists(atPath: path) else { return nil }
        return path
    }

    /// The selected tab's background work with each subagent's own subagents listed under it
    /// (their meta files say who started whom; a remote host's server read them). One whose metas
    /// name no parent keeps the flat list.
    public func nestedBackgroundWork(_ work: DeckBackgroundWork) -> DeckBackgroundWork {
        if let served = activeTranscript?.background { return work.laidOut(as: served) }
        guard work.agentCount > 1, let transcript = activeTranscript, transcript.source == "track_a_claude",
              let sessionLog = transcript.source_path else { return work }
        let parents = subagentParents
        return work.nested { task in
            task.isOpenableAgent ? parents.parent(ofAgent: task.id, sessionLogPath: sessionLog) : nil
        }
    }

    /// Shows a running subagent of the selected tab (by its task id) read-only.
    public func openSubagent(_ task: DeckBackgroundTask) {
        guard task.isOpenableAgent, let path = subagentLogPath(agentID: task.id) else { return }
        openedSubagent = DeckSubagentRef(agentID: task.id, title: task.title, logPath: path, logs: activeSubagentLogs)
    }

    /// Shows a subagent's log read-only (an Agent call's row knows the log, not the task).
    public func openSubagent(logPath: String, title: String) {
        let logs = activeSubagentLogs
        guard logs.has(logPath) else { return }
        openedSubagent = DeckSubagentRef(agentID: DeckSubagentRef.agentID(fromLogPath: logPath), title: title, logPath: logPath, logs: logs)
    }

    /// The selected tab's agent reports this subagent as running.
    public func isSubagentRunning(agentID: String) -> Bool {
        guard !agentID.isEmpty else { return false }
        if let key = activeThreadKey, let server = serverActivityByKey[key] {
            return server.background?.tasks.contains { $0.id == agentID } ?? false
        }
        return selectedBlock?.statuses[agentID]?.state == 1
    }

    public var selectedAppServerThread: DeckAppServerThreadSummary? {
        guard activeDraft == nil, selectedPendingTabID == nil, let key = selectedAppServerThreadKey else { return nil }
        for rt in appServerRuntimes {
            if let found = rt.threads.first(where: { $0.id == key }) {
                return found
            }
        }
        return nil
    }

    /// Claude Code is compacting its context in the active tab right now.
    public var isActiveThreadCompacting: Bool {
        guard hasActiveThread, !isActiveThreadAppServer else { return false }
        if let key = activeThreadKey, let server = serverActivityByKey[key] { return server.isCompacting }
        guard currentThreadAgentPreset == .claude else { return false }
        return DeckLocalTrackAReader.terminalShowsCompaction(activeRawTerminal)
    }

    /// Claude Code waiting to retry a request in the active tab, as its spinner line says. Not
    /// while one of its dialogs is up: the dialog is what it waits on then.
    public var activeThreadAPIRetry: DeckLocalTrackAReader.APIRetry? {
        guard hasActiveThread, !isActiveThreadAppServer else { return nil }
        if let key = activeThreadKey, let server = serverActivityByKey[key] { return server.apiRetry }
        guard currentThreadAgentPreset == .claude, activeTranscript?.interstitial == nil else { return nil }
        return DeckLocalTrackAReader.terminalAPIRetry(activeRawTerminal)
    }

    public var isActiveThreadAppServer: Bool {
        selectedAppServerThread != nil
    }

    public var hasActiveThread: Bool {
        activeDraft == nil && selectedPendingTabID == nil
            && (selectedAppServerThread != nil || selectedBlock != nil || selectedLaunchingAgentName != nil)
    }

    /// The agent Deck just started in the selected window, while Fugue still sees its shell run
    /// there (the shell starts first). The window is the agent's tab from the moment the new tab
    /// gives way to it: before, nothing counted as selected in between and the centre showed
    /// the draft page ("新建对话", in another folder) until the agent ran (QA 2026-12-07).
    public var selectedLaunchingAgentName: String? {
        guard activeDraft == nil, selectedPendingTabID == nil, selectedAppServerThreadKey == nil,
              let window = selectedWindow, !window.hasActiveAgent else { return nil }
        return launchedAgentWindows[window.fugueWindowID]?.agentName
    }

    /// Where the centre shows t3code's draft ("要在 ⟨folder⟩ 里做些什么？" over the composer), and for
    /// which host and folder: a new tab, a draft, and nothing selected (Deck just opened) alike.
    /// Nil while a conversation or terminal is open.
    public var draftHero: (hostID: String, cwd: String)? {
        if let tab = activePendingTab { return (tab.hostID, tab.cwd) }
        guard !hasActiveThread else { return nil }
        // Sent: the prompt shows as the conversation it starts, while its agent is being started.
        guard shownOutgoingTurn == nil else { return nil }
        return (effectiveComposerHostID, effectiveComposerCwd)
    }

    /// The composer under an open conversation or terminal. The draft page has its own in the
    /// middle, so it never shows two.
    public var showsBottomComposer: Bool { draftHero == nil }

    public var activeThreadKey: String? {
        if let key = selectedAppServerThreadKey {
            return key
        }
        guard let sess = selectedSession, let win = selectedWindow else { return nil }
        return Self.threadKey(hostID: selectedHostID, sessionID: sess.session_id, windowID: win.window_id)
    }

    public var activeThreadCwd: String {
        if let appThread = selectedAppServerThread {
            return appThread.cwd
        }
        return selectedBlock?.cwd ?? ""
    }

    public var activeThreadTitle: String {
        if let appThread = selectedAppServerThread {
            return appThread.displayTitle
        }
        if let win = selectedWindow {
            return win.displayLabel
        }
        return selectedBlock?.displayName ?? ""
    }

    public var activeThreadProjectName: String {
        if let appThread = selectedAppServerThread {
            return appThread.projectName
        }
        return selectedSession?.displayName ?? ""
    }

    public var activeThreadHostPrefix: String? {
        if selectedAppServerThread != nil {
            return nil
        }
        if let host = selectedHost, !host.config.isLocal {
            return host.config.name
        }
        return nil
    }

    public var activeThreadAgentName: String {
        if let appThread = selectedAppServerThread {
            return appThread.provider.displayName
        }
        if let key = activeThreadKey, let restarting = agentRestartingInTab[key] {
            return restarting.shortName
        }
        if let t = activeTranscript?.agent_name, !t.isEmpty {
            return t
        }
        if let blk = selectedBlock {
            return blk.agentName
        }
        if let launching = selectedLaunchingAgentName {
            return launching
        }
        return "Agent"
    }

    public var activeThreadIsLocal: Bool {
        if isActiveThreadAppServer { return true }
        return selectedHost?.config.isLocal == true
    }

    /// Whether Deck can open and drive terminal tabs on this Mac: its fugue-server is connected.
    public var isLinkedToFugueTerminal: Bool {
        hosts.first(where: { $0.id == DeckHostConfig.localMac.id })?.isConnected == true && localServer != nil
    }


    public var activeLinkedTerminalLink: DeckTerminalLink? {
        guard let key = selectedAppServerThreadKey else { return nil }
        return linkedTerminalByAppServerKey[key]
    }

    public var activeThreadHasBottomTerminal: Bool {
        (!isActiveThreadAppServer && selectedBlock != nil) || activeLinkedTerminalLink != nil
    }

    public var deckTerminalSessionIDOnLocal: String? {
        hosts.first(where: { $0.id == DeckHostConfig.localMac.id })?
            .allSessions
            .first(where: \.isDeckManagedSession)?
            .session_id
    }

    public var linkedAppServerThreadsForDeckSession: [DeckAppServerThreadSummary] {
        var result: [DeckAppServerThreadSummary] = []
        // A thread a new tab is turning into is listed once the tab gives way to it.
        var seen = appThreadKeysBeingMaterialized
        for rt in appServerRuntimes {
            for th in rt.threads {
                let isOwnedOrLinked = linkedTerminalByAppServerKey[th.id] != nil || deckOwnedAppServerKeys.contains(th.id)
                if isOwnedOrLinked && seen.insert(th.id).inserted {
                    result.append(th)
                }
            }
        }
        return result.sorted { $0.updatedAt > $1.updatedAt }
    }

    public func linkedAppServerThreads(forSessionID sessionID: String, isDeckSession: Bool) -> [DeckAppServerThreadSummary] {
        let localSessionIDs = Set((hosts.first(where: \.config.isLocal)?.allSessions ?? []).map(\.session_id))
        return linkedAppServerThreadsForDeckSession.filter { th in
            if let link = linkedTerminalByAppServerKey[th.id], localSessionIDs.contains(link.sessionID) {
                return link.sessionID == sessionID
            }
            return isDeckSession
        }
    }

    public var unassignedLinkedAppServerThreads: [DeckAppServerThreadSummary] {
        let visibleLocalSessionIDs = Set((hosts.first(where: \.config.isLocal)?.sessions ?? []).map(\.session_id))
        return linkedAppServerThreadsForDeckSession.filter { th in
            if let link = linkedTerminalByAppServerKey[th.id], visibleLocalSessionIDs.contains(link.sessionID) {
                return false
            }
            return true
        }
    }

    /// Threads a terminal tab of the user's own is running. Deck's linked tabs do not count: they
    /// are the terminal face of a thread row, not a second conversation.
    public var appServerThreadIDsActiveInTerminal: Set<String> {
        let linkedBlocks = Set(linkedTerminalByAppServerKey.values.map(\.blockID))
        return Set(appServerThreadIDByTerminalBlockID.filter { !linkedBlocks.contains($0.key) }.values)
    }

    public var activeAppServerModels: [DeckAppServerModel] {
        guard let appThread = selectedAppServerThread,
              let rt = appServerRuntimes.first(where: { $0.provider == appThread.provider }) else {
            return []
        }
        return rt.models
    }

    public var activeSelectedModelID: String? {
        guard let key = activeThreadKey, let appThread = selectedAppServerThread else { return nil }
        if let explicit = selectedModelByThread[key], !explicit.isEmpty {
            return explicit
        }
        if let threadModel = appThread.model, !threadModel.isEmpty {
            return threadModel
        }
        return Self.defaultModel(in: activeAppServerModels)?.model
    }

    public var activeSelectedModel: DeckAppServerModel? {
        let models = activeAppServerModels
        guard let mid = activeSelectedModelID else { return Self.defaultModel(in: models) }
        return models.first(where: { $0.model == mid || $0.id == mid }) ?? Self.defaultModel(in: models)
    }

    public var activeSelectedEffort: String? {
        guard let key = activeThreadKey, let appThread = selectedAppServerThread else { return nil }
        let candidate = selectedEffortByThread[key] ?? appThread.reasoningEffort
        return Self.reconciledEffort(current: candidate, for: activeSelectedModel)
    }

    // MARK: - Unified Composer Mode (Active / Draft / Cross-Agent Handoff)

    public var activeComposerKey: String {
        if let pendingTab = activePendingTab {
            return "pending-tab::\(pendingTab.id)"
        }
        return activeThreadKey ?? Self.draftComposerKey
    }

    public var currentThreadAgentPreset: DeckAgentPreset {
        if let appThread = selectedAppServerThread {
            return appThread.provider.agentPreset
        }
        return DeckAgentPreset.infer(fromAgentName: activeThreadAgentName) ?? .claude
    }

    public var isActiveThreadEmptyForDirectSwitch: Bool {
        guard hasActiveThread else { return false }
        let activity = activeThreadKey.flatMap { threadActivityByKey[$0] }
            ?? activeTranscript?.activity
            ?? .idle
        guard activity != .working else { return false }
        return activeTranscript?.turns.isEmpty ?? true
    }

    private var defaultDraftAgent: DeckAgentPreset {
        if thisMacHostsAppServer {
            for candidate in [DeckAgentPreset.codex, .trae, .claude] where isAgentInstalled(candidate) {
                return candidate
            }
            return listedAgents.first ?? .claude
        }
        if let connected = appServerRuntimes.first(where: { $0.isConnected }) {
            return connected.provider.agentPreset
        }
        if let available = appServerRuntimes.first(where: { $0.isAvailable }) {
            return available.provider.agentPreset
        }
        return .claude
    }

    public func appServerRuntime(for provider: DeckAppServerProvider) -> DeckAppServerRuntime? {
        appServerRuntimes.first(where: { $0.provider == provider })
    }

    public var effectiveComposerHostID: String {
        if let pending = pendingAgentSwitch {
            return pending.targetHostID
        }
        if hasActiveThread {
            return isActiveThreadAppServer ? DeckHostConfig.localMac.id : selectedHostID
        }
        return activeDraft?.hostID ?? DeckHostConfig.localMac.id
    }

    public var effectiveComposerIsLocal: Bool {
        if pendingAgentSwitch == nil, let tab = activePendingTab {
            return agentRunsOnThisMac(hostID: tab.hostID, sessionID: tab.sessionID)
        }
        return hosts.first(where: { $0.id == effectiveComposerHostID })?.config.isLocal ?? true
    }

    public var effectiveComposerAgent: DeckAgentPreset {
        if let pending = pendingAgentSwitch {
            return pending.targetAgent
        }
        if hasActiveThread {
            return currentThreadAgentPreset
        }
        return activeDraft?.agent ?? defaultDraftAgent
    }

    public var effectiveComposerAppServerProvider: DeckAppServerProvider? {
        // A registered command runs in a terminal: the app-server is the usual account's.
        guard effectiveComposerIsLocal, composerAgentCommand == nil else { return nil }
        let agent = effectiveComposerAgent
        let provider: DeckAppServerProvider? = {
            switch agent {
            case .codex: return .codex
            case .trae: return .traex
            default: return nil
            }
        }()
        guard let provider else { return nil }
        if !hasActiveThread || pendingAgentSwitch != nil {
            let runsOwn = isDemoShowcase
                ? appServerRuntime(for: provider)?.isAvailable == true
                : deckRunsOwnAppServer(provider)
            return runsOwn ? provider : nil
        }
        return selectedAppServerThread?.provider
    }

    public var effectiveComposerIsAppServer: Bool {
        effectiveComposerAppServerProvider != nil
    }

    public var effectiveComposerModels: [DeckAppServerModel] {
        guard let provider = effectiveComposerAppServerProvider,
              let rt = appServerRuntime(for: provider) else {
            return []
        }
        return rt.models
    }

    public var effectiveComposerCatalogModels: [DeckAppServerModel] {
        composerCommandModels ?? catalogModels(for: effectiveComposerAgent, isLocal: effectiveComposerIsLocal)
    }

    public func catalogModels(for agent: DeckAgentPreset, isLocal: Bool) -> [DeckAppServerModel] {
        // The models the host's server lists (`agent.catalog`), else what Deck found itself.
        let catalogHost = isLocal ? DeckHostConfig.localMac.id : effectiveComposerHostID
        let catalog = agent == .codex ? codexCatalog(hostID: catalogHost) : agentCatalogByHost[catalogHost]
        let served = catalog?.models(for: agent)
        // Codex on a provider of its own: one provider's models alone, none of another's that an
        // app-server started before or since may list. A thread on Deck's app-server has that server's.
        if agent == .codex, catalog?.codexHasOwnProvider == true || agentCatalogByHost[catalogHost]?.codexHasOwnProvider == true {
            let appModels = isLocal && isActiveThreadAppServer ? appServerRuntime(for: .codex)?.models ?? [] : []
            return appModels.isEmpty ? served ?? [] : appModels
        }
        if isLocal, (agent == .codex || agent == .trae),
           let provider: DeckAppServerProvider = (agent == .codex ? .codex : .traex) {
            let appModels = appServerRuntime(for: provider)?.models ?? []
            let cliModels = served ?? discoveredModelsByAgent[agent] ?? []
            if appModels.isEmpty {
                return cliModels
            }
            if cliModels.isEmpty {
                return appModels
            }
            var merged = appModels
            var seenKeys = Set(appModels.map { ($0.model.isEmpty ? $0.id : $0.model).lowercased() })
            var seenNames = Set(appModels.map { $0.displayName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
            for item in cliModels {
                let key = (item.model.isEmpty ? item.id : item.model).lowercased()
                let nameKey = item.displayName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !seenKeys.contains(key) && (nameKey.isEmpty || !seenNames.contains(nameKey)) {
                    seenKeys.insert(key)
                    if !nameKey.isEmpty { seenNames.insert(nameKey) }
                    merged.append(item)
                }
            }
            return merged
        }
        if let served { return served }
        if let discovered = discoveredModelsByAgent[agent], !discovered.isEmpty {
            return discovered
        }
        switch agent {
        case .claude:
            return DeckModelCatalog.claudeStaticCatalog()
        case .codex:
            return []
        case .trae:
            return []
        case .agy:
            return []
        case .cursor:
            return DeckModelCatalog.cursorFallback()
        }
    }

    /// The model of a Claude conversation's latest answer, as the catalog names it ("opus"
    /// for claude-opus-5-5), or the logged id when the catalog does not carry it.
    nonisolated static func claudeModelID(answering turns: [DeckTranscriptTurn], catalog: [DeckAppServerModel]) -> String? {
        guard let logged = turns.last(where: { $0.model != nil })?.model else { return nil }
        guard let entry = DeckModelCatalog.claudeCatalogEntry(forLoggedModel: logged, in: catalog) else { return logged }
        return entry.model.isEmpty ? entry.id : entry.model
    }

    nonisolated static func modelEntry(
        _ entry: DeckAppServerModel,
        matches candidate: String,
        agent: DeckAgentPreset
    ) -> Bool {
        if entry.model == candidate || entry.id == candidate {
            return true
        }
        if agent == .claude {
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty && (entry.isDefault || entry.id == "default" || entry.model.isEmpty) {
                return true
            }
        }
        if agent == .agy,
           DeckModelCatalog.isAntigravityOrchestratorModel(entry.model),
           DeckModelCatalog.isAntigravityOrchestratorModel(candidate) {
            return true
        }
        return false
    }

    public var effectiveComposerSelectedModelID: String? {
        let agent = effectiveComposerAgent
        let models = effectiveComposerCatalogModels
        if let pending = pendingAgentSwitch {
            if let explicit = pending.targetModelID, !explicit.isEmpty {
                if agent == .claude || models.isEmpty
                    || models.contains(where: { Self.modelEntry($0, matches: explicit, agent: agent) }) {
                    return explicit
                }
            }
            if let pref = preferredModelByAgent[pending.targetAgent],
               agent == .claude || models.isEmpty
                || models.contains(where: { Self.modelEntry($0, matches: pref, agent: agent) }) {
                return pref
            }
            if pending.targetAgent == .claude && models.isEmpty {
                return DeckClaudeModelOption.default.slug
            }
            return Self.defaultModel(in: models)?.model
        }

        if !hasActiveThread {
            // A registered command's model is the one picked, else its own default.
            if composerAgentCommand != nil { return activeDraft?.modelID.flatMap { $0.isEmpty ? nil : $0 } }
            if let explicit = activeDraft?.modelID, !explicit.isEmpty {
                if agent == .claude || models.isEmpty
                    || models.contains(where: { Self.modelEntry($0, matches: explicit, agent: agent) }) {
                    return explicit
                }
            }
            if let pref = preferredModelByAgent[agent],
               agent == .claude || models.isEmpty
                || models.contains(where: { Self.modelEntry($0, matches: pref, agent: agent) }) {
                return pref
            }
            if agent == .claude && models.isEmpty {
                return DeckClaudeModelOption.default.slug
            }
            return Self.defaultModel(in: models)?.model
        }

        if isActiveThreadAppServer {
            return activeSelectedModelID
        }
        if let running = activeTerminalCodexRunning {
            return running.model
        }
        if currentThreadAgentPreset == .claude {
            // The model the conversation's latest answer came from, which is what Default (or a
            // `/model` typed in the terminal) resolved to; a model picked here until an answer
            // comes after the pick.
            let logged = Self.claudeModelID(answering: activeTranscript?.turns ?? [], catalog: models)
            if let key = activeThreadKey, let explicit = selectedModelByThread[key], logged == nil || !loggedTurnSupersedesPick(key) {
                return explicit
            }
            return logged ?? DeckClaudeModelOption.default.slug
        }
        if let key = activeThreadKey, let explicit = selectedModelByThread[key] {
            return explicit
        }
        // The usual command's settings say nothing of a registered one.
        if composerAgentCommand != nil { return nil }
        if effectiveComposerIsLocal, let configured = configuredDefaults(for: agent).model {
            return configured
        }
        return Self.defaultModel(in: models)?.model
    }

    /// What the selected Codex, TRAE or agy terminal tab runs, for the chip: a switch picked in
    /// Deck until the agent shows it (typed, or waiting for the agent to be idle), else what the
    /// agent shows. Nil for other tabs.
    var activeTerminalCodexRunning: (model: String, effort: String?)? {
        let shown = activeTerminalCodexRunningOnScreen
        guard pendingAgentSwitch == nil, hasActiveThread, !isActiveThreadAppServer, let key = activeThreadKey,
              [.codex, .trae, .agy].contains(currentThreadAgentPreset),
              let pick = pendingTerminalSettingsByThread[key] ?? terminalSettingsAwaitingByThread[key], !pick.isEmpty,
              let model = pick.model ?? shown?.model ?? selectedModelByThread[key] else { return shown }
        return (model, pick.effort ?? (pick.model == nil ? shown?.effort : nil))
    }

    /// The model the selected Cursor terminal tab runs, as Cursor names it in the footer under its
    /// prompt bar ("Gemini 4 Neon 1M Extra High"): what the tab was started with, or switched to
    /// with `/model` typed there. The last name read stays while a menu or a question covers the
    /// footer. Nil for other tabs, and until the footer has been read once.
    var activeTerminalCursorModelName: String? {
        guard pendingAgentSwitch == nil, hasActiveThread, !isActiveThreadAppServer,
              currentThreadAgentPreset == .cursor, let key = activeThreadKey else { return nil }
        if let named = DeckRunningModel.cursorFooter(activeRawTerminal) {
            if cursorFooterModelByThread[key] != named { cursorFooterModelByThread[key] = named }
            return named
        }
        return cursorFooterModelByThread[key]
    }

    /// What the selected Codex or TRAE terminal tab runs now: its footer under the input box
    /// ("GPT-6.2-Sol medium"), else the turn context of its log's latest turn. For a Cursor tab
    /// the model of its footer (Cursor names no effort apart from the model). For an agy tab its
    /// status line ("Gemini Neon (XHigh)", the model found in the list by its title), else the
    /// model its log's latest answer names (`gemini-4-neon-xhigh`). Nil for other tabs.
    var activeTerminalCodexRunningOnScreen: (model: String, effort: String?)? {
        guard pendingAgentSwitch == nil, hasActiveThread, !isActiveThreadAppServer else { return nil }
        let agent = currentThreadAgentPreset
        if agent == .cursor {
            guard let named = activeTerminalCursorModelName else { return nil }
            let entry = DeckRunningModel.cursorCatalogEntry(named: named, in: effectiveComposerCatalogModels)
            return (entry.map { $0.model.isEmpty ? $0.id : $0.model } ?? named, nil)
        }
        if agent == .agy {
            if let shown = activeTerminalAntigravityStatus, let named = shown.model {
                let entry = DeckRunningModel.antigravityCatalogEntry(named: named, in: effectiveComposerCatalogModels)
                return (entry.map { $0.model.isEmpty ? $0.id : $0.model } ?? named, shown.effort)
            }
            if let turn = activeTranscript?.turns.last(where: { $0.model != nil }), let model = turn.model {
                return (model, turn.effort)
            }
            return nil
        }
        guard agent == .codex || agent == .trae else { return nil }
        if let footer = DeckRunningModel.codexFooter(activeRawTerminal) {
            let named = footer.model
            let entry = effectiveComposerCatalogModels.first {
                $0.displayName.caseInsensitiveCompare(named) == .orderedSame
                    || $0.model.caseInsensitiveCompare(named) == .orderedSame || $0.id == named
            }
            return (entry.map { $0.model.isEmpty ? $0.id : $0.model } ?? named, footer.effort)
        }
        if let turn = activeTranscript?.turns.last(where: { $0.model != nil }), let model = turn.model {
            return (model, turn.effort)
        }
        return nil
    }

    /// The model and effort the selected agy terminal tab reports through the payload it hands
    /// its status line command (the model by its title, "Gemini Neon"), as its server reads it
    /// (`agent.status`). Never the status line's text: that is whatever the user's command prints.
    /// Nil for other tabs, and while agy's report is not there (its transcript then names the model).
    var activeTerminalAntigravityStatus: DeckPendingTerminalSettings? {
        guard pendingAgentSwitch == nil, hasActiveThread, !isActiveThreadAppServer,
              currentThreadAgentPreset == .agy, let key = activeThreadKey else { return nil }
        return antigravityStatusByThread[key]
    }

    /// An agy tab's `agent.status`: its model and level when agy reported them itself, and its
    /// context (agy's own percentage when it reported one, else its transcript's tokens).
    func applyAntigravityStatus(_ status: DeckAgentStatus, threadKey key: String) {
        if status.isLive, let model = status.model {
            let read = DeckPendingTerminalSettings(model: model, effort: status.effort)
            if antigravityStatusByThread[key] != read { antigravityStatusByThread[key] = read }
        } else if antigravityStatusByThread[key] != nil {
            antigravityStatusByThread.removeValue(forKey: key)
        }
        if let usage = status.tokenUsage, tokenUsageByThread[key] != usage { tokenUsageByThread[key] = usage }
    }

    nonisolated static func isAntigravity(_ block: DeckBlockSnapshot) -> Bool {
        block.agent == "agy" || block.program_name.lowercased() == "agy"
    }

    /// The agent logged a turn after the model or effort was picked in Deck for the tab (or it
    /// was set when Deck started the agent): the log tells what runs.
    func loggedTurnSupersedesPick(_ key: String) -> Bool {
        if let pending = pendingTerminalSettingsByThread[key], !pending.isEmpty { return false }
        guard let anchor = explicitSettingsAnchorByThread[key] else { return true }
        guard let latest = activeTranscript?.turns.last(where: { $0.model != nil })?.id else { return false }
        return latest != anchor
    }

    /// The tab's latest logged turn, which a pick made now comes after.
    func notePickAnchor(_ key: String) {
        explicitSettingsAnchorByThread[key] = activeTranscript?.turns.last(where: { $0.model != nil })?.id ?? ""
    }

    /// Codex's and TRAE's own defaults for a new conversation on this Mac (`config.toml`).
    func configuredDefaults(for agent: DeckAgentPreset) -> (model: String?, effort: String?) {
        guard agent == .codex || agent == .trae, !isDemoShowcase else { return (nil, nil) }
        if let cached = agentConfigDefaults[agent], Date().timeIntervalSince(cached.read) < 30 {
            return (cached.model, cached.effort)
        }
        let read = DeckRunningModel.codexConfigDefaults(agent: agent)
        agentConfigDefaults[agent] = (Date(), read.model, read.effort)
        return read
    }

    public var effectiveComposerSelectedModel: DeckAppServerModel? {
        let models = effectiveComposerModels
        guard !models.isEmpty else { return nil }
        if let mid = effectiveComposerSelectedModelID,
           let matched = models.first(where: { $0.model == mid || $0.id == mid }) {
            return matched
        }
        return Self.defaultModel(in: models)
    }

    public var effectiveComposerCatalogModel: DeckAppServerModel? {
        let agent = effectiveComposerAgent
        let models = effectiveComposerCatalogModels
        guard !models.isEmpty else { return nil }
        if composerAgentCommand != nil {
            // Its default, or a name typed in, may be none of the list.
            let id = effectiveComposerSelectedModelID ?? ""
            if !hasActiveThread || id.isEmpty { return models.first { $0.model == id } }
        }
        if let running = activeTerminalCodexRunning {
            // A model the list does not carry is shown by its own name, not as the default.
            return models.first { Self.modelEntry($0, matches: running.model, agent: agent) }
        }
        if let mid = effectiveComposerSelectedModelID {
            if let matched = models.first(where: { Self.modelEntry($0, matches: mid, agent: agent) }) {
                return matched
            }
            if agent == .claude {
                // A full model id the list does not carry ("claude-opus-4-1"): not the alias
                // that happens to share its family.
                if DeckModelCatalog.claudeDisplayName(forModelID: mid) != nil {
                    return DeckModelCatalog.claudeCatalogEntry(forLoggedModel: mid, in: models)
                }
                let slug = DeckClaudeModelOption.resolve(mid).slug
                if slug.isEmpty, let def = models.first(where: { $0.isDefault || $0.id == "default" }) {
                    return def
                }
                if !slug.isEmpty,
                   let fuzzy = models.first(where: {
                       $0.model.lowercased().contains(slug.lowercased())
                           || $0.displayName.lowercased().contains(slug.lowercased())
                   }) {
                    return fuzzy
                }
            }
        }
        return Self.defaultModel(in: models)
    }

    public var effectiveComposerSupportedEfforts: [DeckReasoningEffortOption] {
        effectiveComposerCatalogModel?.supportedEfforts ?? []
    }

    public var isEffectiveComposerAntigravityOrchestrator: Bool {
        effectiveComposerAgent == .agy
            && DeckModelCatalog.isAntigravityOrchestratorModel(effectiveComposerSelectedModelID)
    }

    public var antigravityOrchestratorPlannerModels: [DeckAppServerModel] {
        DeckModelCatalog.antigravityOrchestratorPlannerModels(
            from: catalogModels(for: .agy, isLocal: effectiveComposerIsLocal)
        )
    }

    public var antigravityOrchestratorExecutorModels: [DeckAppServerModel] {
        DeckModelCatalog.antigravityOrchestratorExecutorModels(
            from: catalogModels(for: .agy, isLocal: effectiveComposerIsLocal)
        )
    }

    public var effectiveAntigravityOrchestratorConfig: DeckAntigravityOrchestratorConfig {
        let catalog = catalogModels(for: .agy, isLocal: effectiveComposerIsLocal)
        let raw: DeckAntigravityOrchestratorConfig? = {
            if let pending = pendingAgentSwitch {
                return pending.targetAntigravityOrchestrator ?? antigravityOrchestratorConfig
            }
            if !hasActiveThread {
                return activeDraft?.antigravityOrchestrator ?? antigravityOrchestratorConfig
            }
            if let key = activeThreadKey, let perThread = antigravityOrchestratorByThread[key] {
                return perThread
            }
            return antigravityOrchestratorConfig
        }()
        return DeckModelCatalog.reconcileAntigravityOrchestratorConfig(raw, catalog: catalog)
    }

    public var effectiveAntigravityOrchestratorPlannerModel: DeckAppServerModel? {
        let cfg = effectiveAntigravityOrchestratorConfig
        return antigravityOrchestratorPlannerModels.first(where: {
            $0.model.caseInsensitiveCompare(cfg.plannerModelID) == .orderedSame
        }) ?? antigravityOrchestratorPlannerModels.first
    }

    public var effectiveAntigravityOrchestratorExecutorModel: DeckAppServerModel? {
        let cfg = effectiveAntigravityOrchestratorConfig
        return antigravityOrchestratorExecutorModels.first(where: {
            $0.model.caseInsensitiveCompare(cfg.executorModelID) == .orderedSame
        }) ?? antigravityOrchestratorExecutorModels.first
    }

    public var effectiveComposerEffort: String? {
        if let running = activeTerminalCodexRunning, let effort = running.effort {
            return effort
        }
        let model = effectiveComposerCatalogModel
        guard let model, !model.supportedEfforts.isEmpty else {
            return nil
        }
        if let pending = pendingAgentSwitch {
            return Self.reconciledEffort(current: pending.targetEffort, for: model)
        }
        if !hasActiveThread {
            return Self.reconciledEffort(current: activeDraft?.effort, for: model)
        }
        if isActiveThreadAppServer {
            return activeSelectedEffort
        }
        if let key = activeThreadKey {
            // What the conversation's latest answer used (an `/effort` typed in the terminal
            // included), or the one picked here until an answer comes after the pick.
            let agent = currentThreadAgentPreset
            let logged = agent == .claude
                ? activeTranscript?.turns.last(where: { $0.effort != nil })?.effort : nil
            let picked = selectedEffortByThread[key]
            let current = (picked != nil && (logged == nil || !loggedTurnSupersedesPick(key))) ? picked : (logged ?? picked)
            let configured = effectiveComposerIsLocal && composerAgentCommand == nil ? configuredDefaults(for: agent).effort : nil
            return Self.reconciledEffort(current: current ?? configured, for: model)
        }
        return nil
    }

    public var effectiveComposerAccessMode: DeckAccessMode {
        if let pending = pendingAgentSwitch {
            return pending.targetAccessMode
        }
        if !hasActiveThread {
            return activeDraft?.accessMode ?? .workspaceWrite
        }
        return activeAccessMode
    }

    public var effectiveComposerPlanMode: Bool {
        if let pending = pendingAgentSwitch {
            return pending.targetPlanMode
        }
        if !hasActiveThread {
            return activeDraft?.planMode ?? false
        }
        return activePlanMode
    }

    public var effectiveComposerCwd: String {
        if hasActiveThread {
            return activeThreadCwd
        }
        return activeDraft?.cwd ?? defaultCwd(forHost: effectiveComposerHostID)
    }

    /// This Mac's default folder for a new conversation (`defaultCwd(forHost:)` for any host).
    private var defaultDraftCwd: String {
        defaultCwd(forHost: DeckHostConfig.localMac.id)
    }

    /// The folders the composer offers for a new conversation: only its host's.
    public var recentWorkspaceDirectories: [String] {
        newSessionFolders(hostID: effectiveComposerHostID)
    }

    /// Folders recently used on one host, newest first (`newSessionFolders`).
    public func recentFolders(hostID: String, limit: Int = 8) -> [String] {
        newSessionFolders(hostID: hostID, limit: limit)
    }

    public nonisolated static func defaultModel(in models: [DeckAppServerModel]) -> DeckAppServerModel? {
        models.first(where: { !$0.hidden && $0.isDefault })
            ?? models.first(where: { !$0.hidden })
            ?? models.first
    }

    public nonisolated static func reconciledEffort(current: String?, for model: DeckAppServerModel?) -> String? {
        guard let model, !model.supportedEfforts.isEmpty else { return nil }
        if let current, !current.isEmpty,
           let matched = model.supportedEfforts.first(where: { $0.effort.caseInsensitiveCompare(current) == .orderedSame }) {
            return matched.effort
        }
        if let def = model.defaultEffort, !def.isEmpty,
           let matchedDef = model.supportedEfforts.first(where: { $0.effort.caseInsensitiveCompare(def) == .orderedSame }) {
            return matchedDef.effort
        }
        return model.supportedEfforts.first?.effort
    }

    /// The prompt a conversation is handed to another agent with: where it comes from (the
    /// agent, its conversation's id and log, when known, so the new agent can read all of it),
    /// the last turns as a summary, and the user's request (`DeckHandoffPrompt`). Without the id
    /// the new agent had four clipped turns and no way to the rest (user report 2026-12-13).
    public nonisolated static func buildHandoffPrompt(
        userText: String,
        sourceAgent: String,
        sourceTitle: String,
        sourceConversationID: String? = nil,
        sourceLogPath: String? = nil,
        turns: [DeckTranscriptTurn]
    ) -> String {
        let relevant = turns.filter {
            ($0.kind == .user || $0.kind == .assistant)
                && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }.suffix(4)

        guard !relevant.isEmpty else { return userText }

        // English whatever the UI language; the format is `DeckHandoffPrompt`'s.
        var lines = [DeckHandoffPrompt.header(sourceAgent: sourceAgent, sourceTitle: sourceTitle)]
        if let origin = DeckHandoffPrompt.originLine(sourceAgent: sourceAgent, conversationID: sourceConversationID, logPath: sourceLogPath) {
            lines.append(origin)
            lines.append(DeckHandoffPrompt.summaryNote)
        }
        for turn in relevant {
            let role = turn.kind == .user ? "User" : "Assistant"
            // A turn that was itself a handoff is summarised by its request.
            let raw = ((turn.kind == .user ? DeckHandoffPrompt.request(in: turn.text) : nil) ?? turn.text)
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "\n\n+", with: "\n", options: .regularExpression)
            let clipped = raw.count > 420 ? String(raw.prefix(420)) + "…" : raw
            lines.append("\(role): \(clipped)")
        }
        lines.append("")
        lines.append(DeckHandoffPrompt.requestMark)
        lines.append(userText)
        return lines.joined(separator: "\n")
    }

    // MARK: - T3 Code Unified Model Picker & Favorites

    public struct DeckPickerModelItem: Identifiable, Equatable, Sendable {
        public let agent: DeckAgentPreset
        public let modelID: String
        public let displayName: String
        public let subtitle: String
        public let isDefault: Bool
        /// Listed by the CLI only on request (Codex `hidden`): under the picker's "Show more".
        public var isHidden: Bool = false
        /// The registered command it is a model of, and that command's name.
        public var commandID: String? = nil
        public var commandName: String? = nil

        public var id: String {
            if let commandID { return "\(commandID)::\(modelID)" }
            return DeckStore.favoriteModelKey(agent: agent, modelID: modelID)
        }
    }

    public nonisolated static func favoriteModelKey(agent: DeckAgentPreset, modelID: String) -> String {
        "\(agent.rawValue)::\(modelID)"
    }

    /// Saved favourites, with those of presets Deck no longer has filed under the agent that took
    /// them over: "Grok Build" was a preset of its own until it was found to be Cursor's CLI
    /// (`cursor-agent`), so its starred models are Cursor's.
    nonisolated static func migratedFavoriteModelKeys(_ keys: [String]) -> Set<String> {
        let renamed: [String: DeckAgentPreset] = ["Grok Build": .cursor]
        return Set(keys.map { key in
            guard let range = key.range(of: "::"),
                  let preset = renamed[String(key[..<range.lowerBound])] else { return key }
            return favoriteModelKey(agent: preset, modelID: String(key[range.upperBound...]))
        })
    }

    public func isFavoriteModel(agent: DeckAgentPreset, modelID: String) -> Bool {
        favoriteModelKeys.contains(Self.favoriteModelKey(agent: agent, modelID: modelID))
    }

    public func toggleFavoriteModel(agent: DeckAgentPreset, modelID: String) {
        let key = Self.favoriteModelKey(agent: agent, modelID: modelID)
        if favoriteModelKeys.contains(key) {
            favoriteModelKeys.remove(key)
        } else {
            favoriteModelKeys.insert(key)
        }
        UserDefaults.standard.set(Array(favoriteModelKeys).sorted(), forKey: favoriteModelsKey)
    }

    public var currentThreadSourceModelLabel: String {
        if isActiveThreadAppServer {
            return activeSelectedModel?.displayName ?? activeSelectedModelID ?? currentThreadAgentPreset.shortName
        }
        if currentThreadAgentPreset == .claude,
           let key = activeThreadKey,
           let mid = selectedModelByThread[key],
           !mid.isEmpty {
            return "Claude · \(DeckClaudeModelOption.resolve(mid).displayName)"
        }
        return currentThreadAgentPreset.shortName
    }

    public func isAgentAvailableForComposer(_ preset: DeckAgentPreset) -> Bool {
        if effectiveComposerIsLocal {
            guard isAgentInstalled(preset) else { return false }
            let localReady = isDemoShowcase || hosts.first(where: \.config.isLocal)?.isConnected == true
            switch preset {
            case .codex:
                return thisMacHostsAppServer ? localReady : appServerRuntime(for: .codex)?.isAvailable == true
            case .trae:
                return thisMacHostsAppServer ? localReady : appServerRuntime(for: .traex)?.isAvailable == true
            case .claude, .agy, .cursor:
                return localReady
            }
        }
        // Remote host currently runs CLI agents through Fugue Server
        return true
    }

    /// Agents whose command this Mac has, found once in the login shell's PATH; nil until known.
    public var installedLocalAgents: Set<DeckAgentPreset>?

    /// Whether to list `preset` at all: only when the composer's host has it installed, as its
    /// server's `agent.catalog` says; without one, on this Mac as Deck found, and on a remote
    /// host always (what it has is not known here).
    public func isAgentInstalled(_ preset: DeckAgentPreset) -> Bool {
        if let catalog = agentCatalogByHost[agentCatalogHostID], !isDemoShowcase { return catalog.installedAgents.contains(preset) }
        guard !isDemoShowcase, effectiveComposerIsLocal else { return true }
        return installedLocalAgents?.contains(preset) ?? true
    }

    /// The agents to offer for the composer's host, in their usual order.
    public var listedAgents: [DeckAgentPreset] {
        DeckAgentPreset.allCases.filter(isAgentInstalled)
    }

    public func refreshInstalledAgents() async {
        let found = await Task.detached(priority: .utility) { Self.findInstalledAgents() }.value
        if let found, installedLocalAgents != found { installedLocalAgents = found }
    }

    /// `command -v` for every agent in one login, interactive shell (where nvm, Homebrew and
    /// `~/.local/bin` are on PATH); nil when the shell gives no answer in time.
    nonisolated static func findInstalledAgents() -> Set<DeckAgentPreset>? {
        // Every name an agent is installed under (Cursor's `cursor-agent`, else `agent`).
        let commands = DeckAgentPreset.allCases.flatMap { preset in preset.executables.map { (preset, $0) } }
        let script = commands.map { "command -v \($0.1) >/dev/null 2>&1 && echo FUGUE_HAS:\($0.1)" }.joined(separator: "; ")
        let shell = ProcessInfo.processInfo.environment["SHELL"].flatMap { $0.isEmpty ? nil : $0 } ?? "/bin/zsh"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = ["-lic", script]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let deadline = Date().addingTimeInterval(10)
        while process.isRunning && Date() < deadline { usleep(50_000) }
        if process.isRunning { process.terminate(); return nil }
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let names = Set(text.split(whereSeparator: \.isNewline).compactMap { line -> String? in
            line.hasPrefix("FUGUE_HAS:") ? String(line.dropFirst("FUGUE_HAS:".count)) : nil
        })
        return Set(commands.filter { names.contains($0.1) }.map(\.0))
    }

    public func refreshAllDiscoveredModels() async {
        await withTaskGroup(of: Void.self) { group in
            // Deck's own look serves only the agents it lists without a server catalog.
            for agent in DeckAgentPreset.allCases {
                group.addTask { @MainActor [weak self] in
                    await self?.refreshDiscoveredModels(for: agent)
                }
            }
        }
    }

    public func refreshDiscoveredModels(for agent: DeckAgentPreset) async {
        guard !discoveringAgents.contains(agent) else { return }
        discoveringAgents.insert(agent)
        defer { discoveringAgents.remove(agent) }
        let catalogHost = agentCatalogHostID
        let servedByCatalog = directServerFeatures[catalogHost]?.contains(DeckServerFeatureName.agentLaunch) == true

        if effectiveComposerIsLocal,
           let provider: DeckAppServerProvider = (agent == .codex ? .codex : (agent == .trae ? .traex : nil)),
           let client = appServerClients[provider], client.isRunning {
            if let liveModels = try? await client.listModels(), !liveModels.isEmpty,
               let idx = appServerRuntimes.firstIndex(where: { $0.provider == provider }) {
                appServerRuntimes[idx].models = liveModels
            }
        }

        // The host's server asks its agents (`agent.catalog`); Deck asks them itself only
        // without one.
        if servedByCatalog {
            await refreshAgentCatalog(hostID: catalogHost, refresh: true)
            if agent == .codex { await refreshCodexThreadCatalog(refresh: true) }
            return
        }
        let discovered = await Task.detached(priority: .userInitiated) {
            await DeckModelCatalog.discover(agent: agent)
        }.value

        if !discovered.isEmpty {
            discoveredModelsByAgent[agent] = discovered
            if agent == .agy {
                if hasCustomAntigravityOrchestratorEdit {
                    antigravityOrchestratorConfig = DeckModelCatalog.reconcileAntigravityOrchestratorConfig(
                        antigravityOrchestratorConfig,
                        catalog: discovered
                    )
                } else {
                    antigravityOrchestratorConfig = DeckModelCatalog.loadAntigravityOrchestratorSettings(
                        catalog: discovered
                    )
                }
            }
        }
    }

    /// A registered command's models, as far as they are known.
    public func modelsForPicker(command: AgentCommandDTO) -> [DeckPickerModelItem] {
        guard let agent = command.preset, case .listed(let models) = models(ofCommand: command.id) else { return [] }
        return models.map {
            DeckPickerModelItem(agent: agent, modelID: $0.model, displayName: $0.displayName, subtitle: $0.description, isDefault: false,
                                isHidden: $0.hidden, commandID: command.id, commandName: command.display_name)
        }
    }

    public func modelsForPicker(agent: DeckAgentPreset) -> [DeckPickerModelItem] {
        let models = catalogModels(for: agent, isLocal: effectiveComposerIsLocal)
        if !models.isEmpty {
            return models.map { m in
                DeckPickerModelItem(
                    agent: agent,
                    modelID: m.model,
                    displayName: m.displayName,
                    subtitle: m.description,
                    isDefault: m.isDefault,
                    isHidden: m.hidden
                )
            }
        }
        return [
            DeckPickerModelItem(
                agent: agent,
                modelID: "",
                displayName: "\(agent.shortName) (CLI 默认)",
                subtitle: "由 \(agent.defaultLabel) CLI 本地配置决定模型",
                isDefault: true
            )
        ]
    }

    public func selectProviderModel(agent: DeckAgentPreset, modelID: String) {
        // A speed the model picked does not offer goes back to the standard one.
        defer { fallBackToStandardSpeedIfUnoffered() }
        let normalizedID = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !normalizedID.isEmpty || agent == .claude {
            preferredModelByAgent[agent] = normalizedID
        }
        let isLocal = effectiveComposerIsLocal
        let catalog = catalogModels(for: agent, isLocal: isLocal)
        let modelObj = catalog.first(where: { Self.modelEntry($0, matches: normalizedID, agent: agent) })

        if !hasActiveThread {
            ensureActiveDraftExists()
            // Another agent starts from that agent's own default effort, not the one picked for
            // the agent before (Codex's Low stayed Low for Claude, whose default is High).
            let sameAgent = activeDraft?.agent == agent && activeDraft?.commandID == nil
            let carriedEffort = sameAgent ? activeDraft?.effort : defaultModelAndEffort(for: agent, isLocal: isLocal).effort
            activeDraft?.agent = agent
            activeDraft?.commandID = nil
            commandFailures[activeComposerKey] = nil
            activeDraft?.modelID = normalizedID
            // Read first: a tracked property must not be read while it is being modified in place.
            let reconciledDraftEffort = Self.reconciledEffort(current: carriedEffort ?? modelObj?.defaultEffort, for: modelObj)
            activeDraft?.effort = reconciledDraftEffort
            syncActiveDraftToPendingTab()
            maybeEnsureLocalAppServerConnected(for: agent, isLocal: isLocal)
            return
        }

        if agent == currentThreadAgentPreset {
            pendingAgentSwitch = nil
            selectComposerModel(normalizedID)
            return
        }

        if isActiveThreadEmptyForDirectSwitch, activeThreadKey != nil {
            let effort = Self.reconciledEffort(current: defaultModelAndEffort(for: agent, isLocal: isLocal).effort, for: modelObj)
            switchEmptyConversation(to: agent, modelID: normalizedID, effort: effort, isLocal: isLocal)
            maybeEnsureLocalAppServerConnected(for: agent, isLocal: isLocal)
            return
        }

        guard let key = activeThreadKey else { return }
        let targetHost = isActiveThreadAppServer ? DeckHostConfig.localMac.id : selectedHostID
        let carryExisting = pendingAgentSwitch?.carryContextSummary ?? true
        let carriedTargetSpeed = pendingAgentSwitch?.targetAgent == agent ? pendingAgentSwitch?.targetServiceTier : nil
        pendingAgentSwitch = DeckPendingAgentSwitch(
            sourceThreadKey: key,
            targetHostID: targetHost,
            targetAgent: agent,
            targetModelID: normalizedID,
            targetEffort: Self.reconciledEffort(
                current: pendingAgentSwitch?.targetAgent == agent
                    ? pendingAgentSwitch?.targetEffort : defaultModelAndEffort(for: agent, isLocal: isLocal).effort,
                for: modelObj
            ),
            targetAccessMode: pendingAgentSwitch?.targetAccessMode ?? activeAccessMode,
            targetPlanMode: pendingAgentSwitch?.targetPlanMode ?? activePlanMode,
            carryContextSummary: carryExisting
        )
        if let carried = carriedTargetSpeed, pendingAgentSwitch?.targetAgent == agent {
            pendingAgentSwitch?.targetServiceTier = carried
        }
        maybeEnsureLocalAppServerConnected(for: agent, isLocal: isLocal)
    }

    /// The mode the next turn runs in: the one picked in Deck, else the one the thread has.
    public var activeAccessMode: DeckAccessMode {
        guard let key = activeThreadKey else { return .workspaceWrite }
        return accessModeByThread[key] ?? appServerPermissionsByThread[key]?.accessMode ?? .workspaceWrite
    }

    public var activePlanMode: Bool {
        guard let key = activeThreadKey else { return false }
        return planModeByThread[key] ?? false
    }

    public var activePlanSteps: [DeckPlanStep] {
        guard let key = activeThreadKey else { return [] }
        return planStepsByThread[key] ?? []
    }

    public var activeTokenUsage: DeckTokenUsageSnapshot? {
        guard let key = activeThreadKey else { return nil }
        return tokenUsageByThread[key]
    }

    public var activePendingApproval: DeckAppServerApprovalRequest? {
        guard let key = activeThreadKey else { return nil }
        return pendingApprovalByThread[key]
    }

    public var activePendingUserInput: DeckAppServerUserInputRequest? {
        guard let key = activeThreadKey else { return nil }
        return pendingUserInputByThread[key]
    }

    /// The question Claude Code asks in the selected terminal tab (AskUserQuestion), unanswered.
    public var activeClaudeQuestion: DeckClaudePendingQuestion? {
        guard !isActiveThreadAppServer, let question = activeTranscript?.pending_question,
              !answeringClaudeQuestionIDs.contains(question.tool_use_id) else { return nil }
        return question
    }

    public var allVisibleThreads: [DeckThreadItem] {
        var items: [DeckThreadItem] = []
        for host in hosts where host.isConnected {
            for sess in host.sessions {
                for win in sess.windows {
                    items.append(DeckThreadItem(host: host, session: sess, window: win))
                }
            }
        }
        return items
    }

    /// Some open tab has a report nobody has seen: the Activity eye carries a dot then. Marks
    /// left behind by a tab that has since closed do not count.
    public var hasUnseenReports: Bool {
        let unread = unreadCompletedThreads
        guard !unread.isEmpty else { return false }
        return allUnifiedThreads.contains { unread.contains($0.id) }
    }

    public var allUnifiedThreads: [DeckUnifiedThread] {
        var items: [DeckUnifiedThread] = []
        for item in allVisibleThreads {
            let blk = item.block
            let agent = blk?.detectedAgentName ?? blk?.program_name ?? "Shell"
            let hostLabel = item.host.config.isLocal ? "Local" : item.host.config.name
            items.append(
                DeckUnifiedThread(
                    id: item.id,
                    title: item.window.displayLabel,
                    subtitle: "\(hostLabel) / \(item.session.displayName) · \(agent)",
                    agentName: agent,
                    backing: .fugue(host: item.host, session: item.session, window: item.window)
                )
            )
        }
        let activeInTerminal = appServerThreadIDsActiveInTerminal
        for th in linkedAppServerThreadsForDeckSession where !activeInTerminal.contains(th.threadID) {
            items.append(
                DeckUnifiedThread(
                    id: th.id,
                    title: th.displayTitle,
                    subtitle: "Local / \(Self.deckTerminalSessionLabel) · \(th.provider.displayName)",
                    agentName: th.provider.displayName,
                    backing: .appServer(th)
                )
            )
        }
        return items
    }

    public var activeContextChips: [DeckContextChip] {
        contextChipsByThread[activeComposerKey] ?? []
    }

    public func draftText(for threadKey: String?) -> String {
        guard let threadKey else { return "" }
        return draftsByThread[threadKey] ?? ""
    }

    public func setDraftText(_ text: String, for threadKey: String?) {
        guard let threadKey else { return }
        if text.isEmpty {
            draftsByThread.removeValue(forKey: threadKey)
        } else {
            draftsByThread[threadKey] = text
        }
    }

    public func promptHistory(for threadKey: String?) -> [String] {
        guard let threadKey else { return [] }
        return promptHistoryByThread[threadKey] ?? []
    }

    public func attachContextChip(path: String, lineRange: ClosedRange<Int>? = nil) {
        let key = activeComposerKey
        let chip = DeckContextChip(path: path, lineRange: lineRange)
        var list = contextChipsByThread[key] ?? []
        if !list.contains(chip) {
            list.append(chip)
            contextChipsByThread[key] = list
            showToast("已引用 \(chip.displayLabel)")
        }
        recentMentionPaths.removeAll { $0 == path }
        recentMentionPaths.insert(path, at: 0)
        if recentMentionPaths.count > 30 { recentMentionPaths.removeLast(recentMentionPaths.count - 30) }
    }

    public func removeContextChip(id: String) {
        let key = activeComposerKey
        var list = contextChipsByThread[key] ?? []
        if list.contains(where: { $0.id == id && $0.kind == .pastedImage }) {
            DeckPastedImages.shared.remove([id])
        }
        list.removeAll { $0.id == id }
        contextChipsByThread[key] = list
    }

    public func clearContextChips() {
        DeckPastedImages.shared.remove((contextChipsByThread[activeComposerKey] ?? []).filter { $0.kind == .pastedImage }.map(\.id))
        contextChipsByThread[activeComposerKey] = []
    }

    public var activeQuotes: [DeckQuote] {
        quotesByThread[activeComposerKey] ?? []
    }

    /// Quotes a passage for the next prompt: a card above the input, not text in it. The quote
    /// remembers the conversation it comes from: `conversationAgent` held it (the active thread's
    /// agent when nil), `fromEarlierAgent` when it is the record an earlier agent left in the
    /// thread before an agent switch.
    public func addQuote(
        _ text: String,
        author: String,
        isExcerpt: Bool,
        conversationAgent: String? = nil,
        fromEarlierAgent: Bool = false
    ) {
        let source = DeckQuoteSource(
            threadKey: activeThreadKey,
            threadTitle: activeThreadTitle,
            agentName: conversationAgent ?? activeThreadAgentName,
            isEarlierAgent: fromEarlierAgent
        )
        let quote = DeckQuote(text: text, author: author, isExcerpt: isExcerpt, source: source)
        guard !quote.text.isEmpty else { return }
        let key = activeComposerKey
        var list = quotesByThread[key] ?? []
        guard !list.contains(where: { $0.text == quote.text }) else { return }
        list.append(quote)
        quotesByThread[key] = list
    }

    public func removeQuote(id: String) {
        let key = activeComposerKey
        var list = quotesByThread[key] ?? []
        list.removeAll { $0.id == id }
        quotesByThread[key] = list.isEmpty ? nil : list
    }

    /// Quotes waiting in other threads' inputs: quoted there, not sent. Quoting in one thread and
    /// writing in another is how a passage goes from one conversation to another.
    public var quotesWaitingElsewhere: [DeckQuote] {
        let here = activeComposerKey
        return quotesByThread
            .filter { $0.key != here }
            .sorted { $0.key < $1.key }
            .flatMap(\.value)
    }

    /// Moves the quotes waiting in other threads' inputs to this one (引用到这里).
    public func bringQuotesHere() {
        let here = activeComposerKey
        var list = quotesByThread[here] ?? []
        for key in quotesByThread.keys.sorted() where key != here {
            for quote in quotesByThread[key] ?? [] where !list.contains(where: { $0.text == quote.text }) {
                list.append(quote)
            }
            quotesByThread.removeValue(forKey: key)
        }
        quotesByThread[here] = list.isEmpty ? nil : list
    }

    /// Drops the quotes waiting in other threads' inputs.
    public func discardQuotesElsewhere() {
        let here = activeComposerKey
        for key in quotesByThread.keys where key != here {
            quotesByThread.removeValue(forKey: key)
        }
    }

    /// Where the composer's next prompt goes, for the quotes ahead of it.
    var composerQuoteDestination: DeckQuoteDestination {
        if let pending = pendingAgentSwitch {
            return DeckQuoteDestination(threadKey: nil, agentName: pending.targetAgent.shortName, switchedFromThreadKey: activeThreadKey)
        }
        if activePendingTab != nil || !hasActiveThread {
            return DeckQuoteDestination(threadKey: nil, agentName: effectiveComposerAgent.shortName)
        }
        return DeckQuoteDestination(threadKey: activeThreadKey, agentName: activeThreadAgentName)
    }

    public func togglePinThread(_ key: String) {
        if pinnedThreadKeys.contains(key) {
            pinnedThreadKeys.remove(key)
        } else {
            pinnedThreadKeys.insert(key)
        }
        UserDefaults.standard.set(Array(pinnedThreadKeys), forKey: pinnedThreadsKey)
    }

    public func toggleHostCollapsed(_ hostID: String) {
        if collapsedHostIDs.contains(hostID) {
            collapsedHostIDs.remove(hostID)
        } else {
            collapsedHostIDs.insert(hostID)
        }
    }

    public func toggleProviderCollapsed(_ providerID: String) {
        if collapsedProviderIDs.contains(providerID) {
            collapsedProviderIDs.remove(providerID)
        } else {
            collapsedProviderIDs.insert(providerID)
        }
    }

    public func toggleSessionCollapsed(hostID: String, sessionID: String) {
        let key = "\(hostID)::\(sessionID)"
        if collapsedSessionKeys.contains(key) {
            collapsedSessionKeys.remove(key)
        } else {
            collapsedSessionKeys.insert(key)
        }
    }

    public func isSessionCollapsed(hostID: String, sessionID: String) -> Bool {
        collapsedSessionKeys.contains("\(hostID)::\(sessionID)")
    }

    /// The eye (⌘.): Fugue's Show Activity on or off, remembered for the next launch.
    public func toggleSidebarActivity() {
        // As Fugue's: a hidden sidebar is shown first.
        if !sidebarVisible { sidebarVisible = true }
        sidebarShowsActivity.toggle()
        preferenceDefaults?.set(sidebarShowsActivity, forKey: Self.sidebarShowsActivityKey)
    }

    /// Since when the row has been in its Activity group: as Fugue keeps a record's `since`, the
    /// first report of the state (`reported`, else now), kept while the row stays in the group.
    func activitySince(forKey key: String, group: DeckActivityGroup, reported: Date?) -> Date {
        if let kept = activitySinceByKey[key], kept.group == group { return kept.since }
        let since = reported ?? Date()
        activitySinceByKey[key] = (group, since)
        return since
    }

    public func toggleActivityGroupCollapsed(_ group: DeckActivityGroup) {
        if collapsedActivityGroups.contains(group) {
            collapsedActivityGroups.remove(group)
        } else {
            collapsedActivityGroups.insert(group)
        }
    }

    /// Reads the preferences kept in `defaults` (the eye's state, send shortcut) and keeps them there from now on.
    func adoptPreferences(_ defaults: UserDefaults) {
        preferenceDefaults = defaults
        sidebarShowsActivity = defaults.bool(forKey: Self.sidebarShowsActivityKey)
        sendShortcut = DeckSendShortcut.load(from: defaults)
    }

    public func setSendShortcut(_ shortcut: DeckSendShortcut) {
        if sendShortcut != shortcut {
            sendShortcut = shortcut
        }
        if let defaults = preferenceDefaults {
            shortcut.save(to: defaults)
        }
    }

    public func toggleDiffFileExpanded(_ fileID: String) {
        if collapsedDiffFileIDs.contains(fileID) {
            collapsedDiffFileIDs.remove(fileID)
        } else {
            collapsedDiffFileIDs.insert(fileID)
        }
    }

    public func setAllDiffFilesCollapsed(_ collapsed: Bool) {
        if collapsed {
            collapsedDiffFileIDs = Set(parsedDiffFiles.map(\.id))
        } else {
            collapsedDiffFileIDs.removeAll()
        }
    }

    public func toggleTheme() {
        isDarkMode.toggle()
        UserDefaults.standard.set(isDarkMode, forKey: themeKey)
    }

    /// `warning`: something did not go through (an amber mark instead of the green tick).
    public func showToast(_ msg: String, seconds: Double = 2.4, warning: Bool = false) {
        toastMessage = msg
        toastIsWarning = warning
        toastTask?.cancel()
        toastTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            if !Task.isCancelled {
                toastMessage = nil
            }
        }
    }

    /// Shows a git status whose diff has been read.
    private func show(_ reading: DeckGitReading) {
        readingShown = reading
        activeGitStatus = reading.status
        readingShown = nil
    }

    /// Brings `parsedDiffFiles` up to `activeGitStatus`: at once when its diff has been read or is
    /// short; a long one (a Codex turn's, say) is read in the background, and until then the files
    /// before it stay.
    private func readActiveDiff() {
        statusToRead = nil
        if let readingShown { return showDiff(of: readingShown) }
        guard activeGitStatus.diff.utf8.count > 256 * 1024 else { return showDiff(of: DeckGitReading(activeGitStatus)) }
        statusToRead = activeGitStatus
        guard !isReadingDiff else { return }
        isReadingDiff = true
        Task {
            while let status = statusToRead {
                let reading = await Task.detached(priority: .userInitiated) { DeckGitReading(status) }.value
                // Another status has come in otherwise: this one is not shown.
                if statusToRead == status {
                    statusToRead = nil
                    showDiff(of: reading)
                }
            }
            isReadingDiff = false
        }
    }

    private func showDiff(of reading: DeckGitReading) {
        setIfChanged(\.parsedDiffFiles, reading.files)
        setIfChanged(\.totalDiffStat, reading.stat)
        if let key = activeThreadKey, diffStatByThread[key] != reading.stat {
            diffStatByThread[key] = reading.stat
        }
    }

    /// The sessions Deck lists, a tab split into several agent panes as one entry per pane.
    private func visibleSessions(from allSessions: [DeckSessionSnapshot], hostID: String) -> [DeckSessionSnapshot] {
        let memo = rowMemo
        return visibleTabs(from: allSessions, hostID: hostID).map { session in
            // A tab split into two or more agent panes lists one entry per pane.
            guard session.windows.contains(where: { memo.row($0, host: hostID).panes.count >= 2 }) else { return session }
            var split = session
            split.windows = session.windows.flatMap { memo.row($0, host: hostID).panes }
            return split
        }
    }

    private func visibleTabs(from listed: [DeckSessionSnapshot], hostID: String) -> [DeckSessionSnapshot] {
        let localID = DeckHostConfig.localMac.id
        let isLocalHost = (hostID == localID)
        let pendingSessionIDsWithTabs = Set(pendingTabs.filter { $0.hostID == hostID }.map(\.sessionID))
        // A shell window Deck is closing is never listed; a window Deck started an agent in is
        // listed as that agent before Fugue sees it run.
        let closing = windowsClosingForLaunch
        let allSessions = closing.isEmpty ? listed : listed.map { session in
            var copy = session
            copy.windows.removeAll { closing[$0.window_id] != nil }
            if let active = copy.active_window_id, !copy.windows.contains(where: { $0.window_id == active }) {
                copy.active_window_id = copy.windows.first?.window_id
            }
            return copy
        }
        let launched = launchedAgentWindows
        let linkedAppThreads = isLocalHost ? linkedAppServerThreadsForDeckSession : []
        let linkedSessionIDs: Set<String> = {
            var set = Set<String>()
            guard !linkedAppThreads.isEmpty else { return set }
            let allSessionIDSet = Set(allSessions.map(\.session_id))
            for th in linkedAppThreads {
                if let link = linkedTerminalByAppServerKey[th.id], allSessionIDSet.contains(link.sessionID) {
                    set.insert(link.sessionID)
                } else if let deckSess = allSessions.first(where: \.isDeckManagedSession) {
                    set.insert(deckSess.session_id)
                }
            }
            return set
        }()

        // A linked tab runs the thread's terminal UI and so looks like an agent tab; its row is the thread.
        let linkedWindowIDs = isLocalHost && !linkedTerminalByAppServerKey.isEmpty
            ? Set(linkedTerminalByAppServerKey.values.map(\.windowID)) : []
        let memo = rowMemo
        return allSessions.compactMap { sess in
            if var filtered = sess.filteredForAgents(alsoShowing: launched, isAgent: { memo.row($0, host: hostID).hasActiveAgent }) {
                filtered.windows.removeAll { linkedWindowIDs.contains($0.window_id) }
                if !filtered.windows.isEmpty {
                    if let active = filtered.active_window_id,
                       !filtered.windows.contains(where: { $0.window_id == active }) {
                        filtered.active_window_id = filtered.windows.first?.window_id
                    }
                    return filtered
                }
            }
            if pendingSessionIDsWithTabs.contains(sess.session_id) || linkedSessionIDs.contains(sess.session_id) {
                var emptyAgentShell = sess
                emptyAgentShell.windows = []
                emptyAgentShell.active_window_id = nil
                return emptyAgentShell
            }
            return nil
        }
    }

    func reapplyVisibleSessions(hostID: String) {
        guard let idx = hosts.firstIndex(where: { $0.id == hostID }) else { return }
        hosts[idx].sessions = visibleSessions(from: hosts[idx].allSessions, hostID: hostID)
    }

    // MARK: - Codex & TRAE Native App-Server Lifecycle

    public func connectAllAppServers() async {
        let providers = appServerRuntimes.filter(\.isAvailable).map(\.provider)
        await withTaskGroup(of: Void.self) { group in
            for provider in providers {
                group.addTask { @MainActor [weak self] in
                    await self?.connectAppServer(provider: provider)
                }
            }
        }
    }

    public func connectAppServer(provider: DeckAppServerProvider) async {
        guard !isDemoShowcase else { return }
        // This Mac's server hosts the app-server: Deck acts on threads through it
        // (`DeckStore+HostedAppServer`); its own runs only for an older server.
        if await thisMacHostsAppServerAfterFeatures() { return }
        guard let idx = appServerRuntimes.firstIndex(where: { $0.provider == provider }),
              let exe = appServerRuntimes[idx].executablePath else {
            return
        }

        appServerRuntimes[idx].isConnecting = true
        appServerRuntimes[idx].errorMessage = nil
        appServerClients[provider]?.stop()

        let client = DeckAppServerClient(provider: provider, executablePath: exe)
        client.onNotification = { [weak self] method, params in
            let safeParams = params
            Task { @MainActor [weak self] in
                self?.handleAppServerNotification(provider: provider, method: method, params: safeParams)
            }
        }
        client.onThreadPermissions = { [weak self] threadID, permissions in
            Task { @MainActor [weak self] in
                let key = DeckAppServerThreadSummary.makeKey(provider: provider, threadID: threadID)
                if self?.appServerPermissionsByThread[key] != permissions {
                    self?.appServerPermissionsByThread[key] = permissions
                }
            }
        }
        client.onThreadServiceTier = { [weak self] threadID, tier in
            Task { @MainActor [weak self] in
                self?.noteReportedServiceTier(tier, threadKey: DeckAppServerThreadSummary.makeKey(provider: provider, threadID: threadID))
            }
        }
        client.onServerRequest = { [weak self] reqID, method, params in
            let safeParams = params
            Task { @MainActor [weak self] in
                self?.handleAppServerRequest(provider: provider, id: reqID, method: method, params: safeParams)
            }
        }
        client.onTermination = { [weak self] status in
            Task { @MainActor [weak self] in
                guard let self, let i = self.appServerRuntimes.firstIndex(where: { $0.provider == provider }) else { return }
                self.appServerRuntimes[i].isConnected = false
                self.appServerRuntimes[i].isConnecting = false
                self.appServerRuntimes[i].errorMessage = "进程已退出 (\(status))"
            }
        }

        do {
            try await client.startAndInitialize()
            appServerClients[provider] = client

            async let modelsTask = client.listModels()
            async let threadsTask = client.listThreads(limit: 40)
            let (models, threads) = try await (modelsTask, threadsTask)

            if let i = appServerRuntimes.firstIndex(where: { $0.provider == provider }) {
                appServerRuntimes[i].isConnected = true
                appServerRuntimes[i].isConnecting = false
                appServerRuntimes[i].models = models
                appServerRuntimes[i].threads = threads.sorted { $0.updatedAt > $1.updatedAt }
                appServerRuntimes[i].errorMessage = nil
            }
            // Terminal tabs of earlier threads lost their server when Deck last quit; give the
            // local host a moment to report its tabs, then re-attach them.
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                await self?.attachTerminalUIToLinkedTabs(of: provider)
            }
        } catch {
            client.stop()
            if let i = appServerRuntimes.firstIndex(where: { $0.provider == provider }) {
                appServerRuntimes[i].isConnected = false
                appServerRuntimes[i].isConnecting = false
                appServerRuntimes[i].errorMessage = error.localizedDescription
            }
        }
    }

    public func refreshAppServerThreads(provider: DeckAppServerProvider) async {
        guard !isDemoShowcase, let client = appServerClients[provider], client.isRunning else { return }
        if let threads = try? await client.listThreads(limit: 40),
           let idx = appServerRuntimes.firstIndex(where: { $0.provider == provider }) {
            appServerRuntimes[idx].threads = threads.sorted { $0.updatedAt > $1.updatedAt }
        }
    }

    public func selectAppServerThread(provider: DeckAppServerProvider, threadID: String) {
        rememberLeftTranscript()
        activeDraft = nil
        selectedPendingTabID = nil
        pendingAgentSwitch = nil
        modelPickerOpen = false
        let key = DeckAppServerThreadSummary.makeKey(provider: provider, threadID: threadID)
        selectedAppServerThreadKey = key
        rememberSelectedThread(key)
        explicitSelections &+= 1
        centerMode = .conversation
        bottomTerminalVisible = false
        unsubscribeCurrentBlock()

        unreadCompletedThreads.remove(key)
        selectedDiffFile = nil
        inspectorFilterText = ""
        activeRawTerminal = ""
        activeRawTerminalANSI = ""

        if isDemoShowcase {
            activeTranscript = demoTranscripts[key] ?? appServerTranscripts[key]
            activeGitStatus = demoGitStatuses[key] ?? .empty
            workspaceListing = demoListings[key]?[""] ?? .empty
            workspaceError = nil
            return
        }

        activeTranscript = appServerTranscripts[key]
        activeGitStatus = .empty
        workspaceListing = .empty
        workspaceError = nil

        let summary = selectedAppServerThread
        if let cwd = summary?.cwd, !cwd.isEmpty {
            Task {
                await refreshLocalGitAndFiles(forCwd: cwd)
            }
        }

        Task {
            await loadOrResumeAppServerThread(provider: provider, threadID: threadID)
        }
    }

    /// - Parameter background: the periodic refresh, which may reuse the folder's last git status.
    private func loadOrResumeAppServerThread(provider: DeckAppServerProvider, threadID: String, background: Bool = false) async {
        guard let client = appServerClients[provider], client.isRunning else { return }
        let key = DeckAppServerThreadSummary.makeKey(provider: provider, threadID: threadID)
        isRefreshingActiveThread = true
        defer { isRefreshingActiveThread = false }

        do {
            let snapshot: DeckAppServerThreadSnapshot
            if resumedAppServerThreadKeys.contains(key) {
                snapshot = try await client.readThread(threadID: threadID)
            } else {
                do {
                    snapshot = try await client.resumeThread(
                        threadID: threadID,
                        cwd: selectedAppServerThread?.cwd,
                        model: selectedModelByThread[key],
                        accessMode: accessModeByThread[key]
                    )
                    resumedAppServerThreadKeys.insert(key)
                } catch {
                    snapshot = try await client.readThread(threadID: threadID)
                }
            }

            // Update summary in runtime list
            if let rIdx = appServerRuntimes.firstIndex(where: { $0.provider == provider }),
               let tIdx = appServerRuntimes[rIdx].threads.firstIndex(where: { $0.threadID == threadID }) {
                appServerRuntimes[rIdx].threads[tIdx].model = snapshot.summary.model ?? appServerRuntimes[rIdx].threads[tIdx].model
                appServerRuntimes[rIdx].threads[tIdx].reasoningEffort = snapshot.summary.reasoningEffort ?? appServerRuntimes[rIdx].threads[tIdx].reasoningEffort
                if !snapshot.summary.cwd.isEmpty {
                    appServerRuntimes[rIdx].threads[tIdx].cwd = snapshot.summary.cwd
                }
            }

            if selectedModelByThread[key] == nil, let m = snapshot.summary.model {
                selectedModelByThread[key] = m
            }
            if selectedEffortByThread[key] == nil, let e = snapshot.summary.reasoningEffort {
                selectedEffortByThread[key] = e
            }

            // A conversation whose last turn failed (usage limit, …) is in error, not idle.
            let activity = threadActivityByKey[key]
                ?? (snapshot.summary.isWorking ? .working : (snapshot.turns.last?.kind == .system ? .error : .idle))
            var transcript = DeckStructuredTranscript(
                agent_name: provider.displayName,
                activity: activity,
                source: "app_server_\(provider.rawValue)",
                source_path: nil,
                approval: nil,
                turns: snapshot.turns,
                viewport_tail: ""
            )
            let shown = Self.carryingSentImages(into: transcript, from: appServerTranscripts[key])
            appServerTranscripts[key] = shown
            appServerThreadsAwaitingFirstTurn.remove(key)
            if selectedAppServerThreadKey == key {
                activeTranscript = shown
                if !snapshot.summary.cwd.isEmpty {
                    await refreshLocalGitAndFiles(forCwd: snapshot.summary.cwd, background: background)
                }
            }
        } catch {
            // A thread just started in a linked tab is empty until its first prompt, not broken.
            if appServerThreadsAwaitingFirstTurn.contains(key) { return }
            showToast("加载 \(provider.displayName) 会话失败：\(error.localizedDescription)")
        }
    }

    public func createAppServerThread(
        provider: DeckAppServerProvider,
        cwd: String,
        model: String? = nil,
        effort: String? = nil,
        accessMode: DeckAccessMode = .workspaceWrite,
        title: String = ""
    ) async {
        if isDemoShowcase {
            showToast("演示模式已模拟创建 \(provider.displayName) App-Server 会话")
            return
        }
        guard let client = appServerClients[provider], client.isRunning else {
            showToast("\(provider.displayName) App-Server 未运行")
            return
        }

        let resolvedCwd = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
        let expandedCwd = resolvedCwd.isEmpty
            ? FileManager.default.homeDirectoryForCurrentUser.path
            : (resolvedCwd as NSString).expandingTildeInPath

        do {
            var created = try await client.startThread(cwd: expandedCwd, model: model, accessMode: accessMode)
            let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanTitle.isEmpty {
                try? await client.setThreadName(threadID: created.threadID, name: cleanTitle)
                created.name = cleanTitle
            }
            let key = created.id
            resumedAppServerThreadKeys.insert(key)
            deckOwnedAppServerKeys.insert(key)
            if let model, !model.isEmpty { selectedModelByThread[key] = model }
            if let effort, !effort.isEmpty { selectedEffortByThread[key] = effort }
            accessModeByThread[key] = accessMode

            if let idx = appServerRuntimes.firstIndex(where: { $0.provider == provider }) {
                appServerRuntimes[idx].threads.removeAll(where: { $0.threadID == created.threadID })
                appServerRuntimes[idx].threads.insert(created, at: 0)
            }
            selectAppServerThread(provider: provider, threadID: created.threadID)
            _ = await ensureLinkedTerminalTabForAppServerThread(
                provider: provider,
                threadID: created.threadID,
                cwd: expandedCwd,
                title: cleanTitle.isEmpty ? created.displayTitle : cleanTitle
            )
            showToast("已新建 \(provider.displayName) 会话")
        } catch {
            showToast("创建失败：\(error.localizedDescription)")
        }
    }

    public func renameAppServerThread(provider: DeckAppServerProvider, threadID: String, newName: String) async {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if isDemoShowcase {
            if let rIdx = appServerRuntimes.firstIndex(where: { $0.provider == provider }),
               let tIdx = appServerRuntimes[rIdx].threads.firstIndex(where: { $0.threadID == threadID }) {
                appServerRuntimes[rIdx].threads[tIdx].name = trimmed
                showToast("已重命名为「\(trimmed)」")
            }
            return
        }
        guard let client = appServerClients[provider], client.isRunning else { return }
        do {
            try await client.setThreadName(threadID: threadID, name: trimmed)
            if let rIdx = appServerRuntimes.firstIndex(where: { $0.provider == provider }),
               let tIdx = appServerRuntimes[rIdx].threads.firstIndex(where: { $0.threadID == threadID }) {
                appServerRuntimes[rIdx].threads[tIdx].name = trimmed
            }
            let key = DeckAppServerThreadSummary.makeKey(provider: provider, threadID: threadID)
            if let link = linkedTerminalByAppServerKey[key], let route = terminalRoute(link: link) {
                let winTitle = "\(provider.displayName) · \(trimmed)"
                Task { [weak self] in try? await self?.renameTerminalWindow(route, windowID: link.windowID, label: winTitle) }
            }
            showToast("已重命名为「\(trimmed)」")
        } catch {
            showToast("重命名失败：\(error.localizedDescription)")
        }
    }

    public func forkAppServerThread(provider: DeckAppServerProvider, threadID: String) async {
        if isDemoShowcase {
            showToast("演示模式已模拟分支会话 (Fork)")
            return
        }
        guard let client = appServerClients[provider], client.isRunning else { return }
        do {
            let forked = try await client.forkThread(threadID: threadID)
            deckOwnedAppServerKeys.insert(forked.id)
            await refreshAppServerThreads(provider: provider)
            selectAppServerThread(provider: provider, threadID: forked.threadID)
            _ = await ensureLinkedTerminalTabForAppServerThread(
                provider: provider,
                threadID: forked.threadID,
                cwd: forked.cwd,
                title: forked.displayTitle
            )
            showToast("已从当前线程分支出新对话")
        } catch {
            showToast("Fork 失败：\(error.localizedDescription)")
        }
    }

    public func compactAppServerThread(provider: DeckAppServerProvider, threadID: String) async {
        if isDemoShowcase {
            showToast("演示模式已模拟压缩上下文")
            return
        }
        guard let client = appServerClients[provider], client.isRunning else { return }
        do {
            try await client.compactThread(threadID: threadID)
            showToast("已触发上下文压缩")
        } catch {
            showToast("压缩失败：\(error.localizedDescription)")
        }
    }

    public func archiveAppServerThread(provider: DeckAppServerProvider, threadID: String) async {
        if isDemoShowcase {
            showToast("演示模式不可归档示例线程")
            return
        }
        guard let client = appServerClients[provider], client.isRunning else { return }
        let key = DeckAppServerThreadSummary.makeKey(provider: provider, threadID: threadID)
        do {
            try await client.archiveThread(threadID: threadID)
            if let rIdx = appServerRuntimes.firstIndex(where: { $0.provider == provider }) {
                appServerRuntimes[rIdx].threads.removeAll(where: { $0.threadID == threadID })
            }
            deckOwnedAppServerKeys.remove(key)
            if let link = linkedTerminalByAppServerKey.removeValue(forKey: key) {
                let route = terminalRoute(link: link)
                persistLinkedTerminalTabs()
                if let route {
                    Task { [weak self] in try? await self?.closeTerminalWindow(route, windowID: link.windowID) }
                }
            }
            if selectedAppServerThreadKey == key {
                selectedAppServerThreadKey = nil
                activeTranscript = nil
                activeGitStatus = .empty
            }
            showToast("已归档线程")
        } catch {
            showToast("归档失败：\(error.localizedDescription)")
        }
    }

    public func setActiveModel(_ modelID: String) {
        selectComposerModel(modelID)
    }

    public func setActiveEffort(_ effort: String) {
        selectComposerEffort(effort)
    }

    public func setActiveAccessMode(_ mode: DeckAccessMode) {
        selectComposerAccessMode(mode)
    }

    public func toggleActivePlanMode() {
        toggleComposerPlanMode()
    }

    public func beginDraft(
        hostID: String? = nil,
        cwd: String? = nil,
        agent: DeckAgentPreset? = nil,
        existingSessionID: String? = nil
    ) {
        // The folder of what is open, when it is on the same host: never another host's folder.
        let fallbackHostID = effectiveComposerHostID
        let fallbackCwd = effectiveComposerCwd
        explicitSelections &+= 1
        selectedPendingTabID = nil
        selectedAppServerThreadKey = nil
        selectedSessionID = nil
        selectedWindowID = nil
        pendingAgentSwitch = nil
        modelPickerOpen = false
        activeTranscript = nil
        activeRawTerminal = ""
        activeRawTerminalANSI = ""
        activeGitStatus = .empty
        workspaceListing = .empty
        workspaceError = nil
        selectedDiffFile = nil
        unsubscribeCurrentBlock()

        let resolvedHostID = hostID ?? hosts.first(where: \.isConnected)?.id ?? DeckHostConfig.localMac.id
        let isLocal = hosts.first(where: { $0.id == resolvedHostID })?.config.isLocal ?? true
        let resolvedCwd: String = {
            if let cwd, !cwd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return cwd
            }
            if !fallbackCwd.isEmpty, fallbackHostID == resolvedHostID {
                return fallbackCwd
            }
            return defaultCwd(forHost: resolvedHostID)
        }()
        let resolvedAgent = agent ?? defaultDraftAgent
        let (resolvedModel, resolvedEffort) = defaultModelAndEffort(for: resolvedAgent, isLocal: isLocal)

        selectedHostID = resolvedHostID
        activeDraft = DeckDraftThread(
            hostID: resolvedHostID,
            cwd: resolvedCwd,
            agent: resolvedAgent,
            modelID: resolvedModel,
            effort: resolvedEffort,
            accessMode: .workspaceWrite,
            planMode: false,
            existingSessionID: existingSessionID
        )

        if isLocal && !isDemoShowcase {
            Task { await refreshLocalGitAndFiles(forCwd: resolvedCwd) }
        }
        refreshHostFoldersSoon(hostID: resolvedHostID)
        rereadCatalogForNewConversation()
    }

    public func updateDraftHost(_ hostID: String) {
        ensureActiveDraftExists()
        let isLocal = hosts.first(where: { $0.id == hostID })?.config.isLocal ?? true
        let previousHostID = activeDraft?.hostID
        selectedHostID = hostID
        activeDraft?.hostID = hostID
        // Another host's folder means nothing here: the new host's own folder.
        if previousHostID != hostID {
            activeDraft?.cwd = defaultCwd(forHost: hostID)
            // A command is registered on one host.
            activeDraft?.commandID = nil
            refreshHostFoldersSoon(hostID: hostID)
        }
        if let agent = activeDraft?.agent {
            let (m, e) = defaultModelAndEffort(for: agent, isLocal: isLocal)
            activeDraft?.modelID = m
            activeDraft?.effort = e
        }
        if isLocal && !isDemoShowcase, let cwd = activeDraft?.cwd {
            Task { await refreshLocalGitAndFiles(forCwd: cwd) }
        }
    }

    public func updateDraftCwd(_ cwd: String) {
        let trimmed = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        ensureActiveDraftExists()
        // `~` is the draft's host's home, not this Mac's.
        let expanded = resolveTypedPath(trimmed, hostID: activeDraft?.hostID ?? effectiveComposerHostID)
        activeDraft?.cwd = expanded
        syncActiveDraftToPendingTab()
        if effectiveComposerIsLocal && !isDemoShowcase {
            Task { await refreshLocalGitAndFiles(forCwd: expanded) }
        }
    }

    public func switchComposerAgent(to preset: DeckAgentPreset) {
        let isLocal = effectiveComposerIsLocal
        if !hasActiveThread {
            ensureActiveDraftExists()
            activeDraft?.agent = preset
            let (m, e) = defaultModelAndEffort(for: preset, isLocal: isLocal)
            activeDraft?.modelID = m
            activeDraft?.effort = e
            syncActiveDraftToPendingTab()
            rereadCatalogForNewConversation()
            maybeEnsureLocalAppServerConnected(for: preset, isLocal: isLocal)
            return
        }

        if preset == currentThreadAgentPreset {
            pendingAgentSwitch = nil
            return
        }

        if isActiveThreadEmptyForDirectSwitch, activeThreadKey != nil {
            let (modelID, effort) = defaultModelAndEffort(for: preset, isLocal: isLocal)
            switchEmptyConversation(to: preset, modelID: modelID, effort: effort, isLocal: isLocal)
            maybeEnsureLocalAppServerConnected(for: preset, isLocal: isLocal)
            return
        }

        guard let key = activeThreadKey else { return }
        let targetHost = isActiveThreadAppServer ? DeckHostConfig.localMac.id : selectedHostID
        let (modelID, effort) = defaultModelAndEffort(for: preset, isLocal: isLocal)
        pendingAgentSwitch = DeckPendingAgentSwitch(
            sourceThreadKey: key,
            targetHostID: targetHost,
            targetAgent: preset,
            targetModelID: modelID,
            targetEffort: effort,
            targetAccessMode: activeAccessMode,
            targetPlanMode: activePlanMode,
            carryContextSummary: true
        )
        maybeEnsureLocalAppServerConnected(for: preset, isLocal: isLocal)
    }

    /// Another agent picked for a conversation with nothing in it yet (an agent just started in a
    /// terminal tab, nothing sent to it): the tab keeps being used (user report 2026-12-09: it
    /// opened a new tab each time, and the old ones piled up in the session). An agent Deck starts
    /// in a terminal replaces the idle one in its tab right away (`restartAgentInTab`), with what
    /// was typed and attached left in the composer. Otherwise (Codex or TRAE on Deck's
    /// App-Server, an App-Server thread's tab, a tab that cannot be restarted) the switch waits
    /// for the first prompt, as for a conversation with turns, and happens in the same tab then.
    private func switchEmptyConversation(
        to agent: DeckAgentPreset,
        modelID: String?,
        effort: String?,
        isLocal: Bool
    ) {
        // Only a conversation read and found empty is restarted: one not read yet may have turns.
        if activeTranscript != nil, let source = currentSwitchSource(), !source.isAppServerThread,
           !startsOnAppServer(agent, hostID: source.hostID) {
            // One restart at a time: the tab's blocks are being replaced.
            guard agentRestartingInTab[source.threadKey] == nil else { return }
            pendingAgentSwitch = nil
            agentRestartingInTab[source.threadKey] = agent
            let cwd = activeThreadCwd.isEmpty ? defaultDraftCwd : activeThreadCwd
            if isDemoShowcase {
                restartDemoAgentInTab(source, agent: agent)
                agentRestartingInTab.removeValue(forKey: source.threadKey)
                applyModelChoice(modelID: modelID, effort: effort, agyOrchestrator: nil, to: source.threadKey)
                return
            }
            let (launch, agyOrchestrator) = cliLaunch(
                agent: agent, modelID: modelID, effort: effort,
                antigravityOrchestrator: antigravityOrchestratorConfig, isLocal: isLocal
            )
            // The composer shows the new agent's model from the moment it is picked.
            applyModelChoice(modelID: modelID, effort: effort, agyOrchestrator: agyOrchestrator, to: source.threadKey)
            Task {
                let tab = await restartAgentInTab(of: source, agent: agent, launch: launch, cwd: cwd, firstPrompt: nil)
                agentRestartingInTab.removeValue(forKey: source.threadKey)
                if tab != nil {
                    threadActivityByKey[source.threadKey] = .idle
                    showToast("已在当前 Tab 切换至 \(agent.shortName)")
                } else if activeThreadKey == source.threadKey {
                    // The tab could not be restarted now: the switch happens with the first prompt.
                    stageAgentSwitch(to: agent, modelID: modelID, effort: effort, carryContextSummary: false)
                }
            }
            return
        }
        stageAgentSwitch(to: agent, modelID: modelID, effort: effort, carryContextSummary: activeTranscript == nil)
    }

    /// The agent Deck runs on its own App-Server for `hostID` (Codex, TRAE on this Mac), not in a
    /// terminal: as `materializeThreadAndSend` decides it. With this Mac's server hosting the
    /// app-server the CLI starts in a tab like any other agent, so an empty conversation's tab is
    /// restarted on the spot; taken for Deck's own, the switch was staged for the first prompt
    /// and the composer offered a handoff from a conversation with nothing in it (user report
    /// 2026-12-13, Claude to Codex right after `/clear`).
    private func startsOnAppServer(_ agent: DeckAgentPreset, hostID: String) -> Bool {
        let isLocal = hosts.first(where: { $0.id == hostID })?.config.isLocal ?? true
        guard isLocal else { return false }
        guard let provider: DeckAppServerProvider = agent == .codex ? .codex : (agent == .trae ? .traex : nil) else { return false }
        return isDemoShowcase ? appServerRuntime(for: provider)?.isAvailable == true : deckRunsOwnAppServer(provider)
    }

    /// A switch that happens with the next prompt sent (`sendComposerMessage`), in the same tab.
    private func stageAgentSwitch(to agent: DeckAgentPreset, modelID: String?, effort: String?, carryContextSummary: Bool) {
        guard let key = activeThreadKey else { return }
        pendingAgentSwitch = DeckPendingAgentSwitch(
            sourceThreadKey: key,
            targetHostID: isActiveThreadAppServer ? DeckHostConfig.localMac.id : selectedHostID,
            targetAgent: agent,
            targetModelID: modelID,
            targetEffort: effort,
            targetAccessMode: activeAccessMode,
            targetPlanMode: activePlanMode,
            carryContextSummary: carryContextSummary
        )
    }

    /// The model and effort picked for the agent that now runs in the tab of `key`; the previous
    /// agent's no longer apply.
    private func applyModelChoice(modelID: String?, effort: String?,
                                  agyOrchestrator: DeckAntigravityOrchestratorConfig?, to key: String) {
        selectedModelByThread.removeValue(forKey: key)
        selectedEffortByThread.removeValue(forKey: key)
        antigravityOrchestratorByThread.removeValue(forKey: key)
        if let modelID, !modelID.isEmpty { selectedModelByThread[key] = modelID }
        if let effort, !effort.isEmpty { selectedEffortByThread[key] = effort }
        if let agyOrchestrator { antigravityOrchestratorByThread[key] = agyOrchestrator }
    }

    /// The showcase's tab runs `agent` now, in place of the agent before.
    private func restartDemoAgentInTab(_ source: DeckSwitchSource, agent: DeckAgentPreset) {
        guard let windowID = source.windowID else { return }
        let program = agent.command?.first ?? agent.defaultLabel
        func restarted(_ sessions: [DeckSessionSnapshot]) -> [DeckSessionSnapshot] {
            sessions.map { session in
                var session = session
                for wIdx in session.windows.indices where session.windows[wIdx].fugueWindowID == windowID {
                    for bIdx in session.windows[wIdx].blocks.indices {
                        session.windows[wIdx].blocks[bIdx].program_name = program
                        session.windows[wIdx].blocks[bIdx].title = agent.shortName
                        session.windows[wIdx].blocks[bIdx].statuses = [:]
                    }
                }
                return session
            }
        }
        for hIdx in hosts.indices where hosts[hIdx].id == source.hostID {
            hosts[hIdx].sessions = restarted(hosts[hIdx].sessions)
            hosts[hIdx].allSessions = restarted(hosts[hIdx].allSessions)
        }
        completeSwitch(source, newKey: source.threadKey, nextAgentName: agent.shortName)
        demoTranscripts[source.threadKey] = Self.newConversation(of: agent)
        if activeThreadKey == source.threadKey { activeTranscript = demoTranscripts[source.threadKey] }
    }

    public func cancelPendingAgentSwitch() {
        pendingAgentSwitch = nil
    }

    /// Whether the staged agent switch has a conversation to hand over. One read and found
    /// empty has none (a new conversation, or one just cleared with `/clear`): the next prompt
    /// simply starts the other agent in the tab, so the composer shows no handoff and the page
    /// reads as the other agent's new conversation (user report 2026-12-13).
    public var pendingAgentSwitchHandsOver: Bool {
        guard pendingAgentSwitch != nil else { return false }
        guard let transcript = activeTranscript else { return true }
        return !transcript.turns.isEmpty || !activeCarriedSegments.isEmpty
    }

    public func togglePendingHandoffSummary() {
        guard var pending = pendingAgentSwitch else { return }
        pending.carryContextSummary.toggle()
        pendingAgentSwitch = pending
    }

    public func selectComposerModel(_ modelID: String) {
        defer { fallBackToStandardSpeedIfUnoffered() }
        let agent = effectiveComposerAgent
        let catalog = effectiveComposerCatalogModels
        let modelObj = catalog.first(where: { Self.modelEntry($0, matches: modelID, agent: agent) })
        // A registered command's models are not the usual one's to remember.
        if composerAgentCommand == nil { preferredModelByAgent[agent] = modelID }

        if var pending = pendingAgentSwitch {
            pending.targetModelID = modelID
            pending.targetEffort = Self.reconciledEffort(current: pending.targetEffort, for: modelObj)
            pendingAgentSwitch = pending
            return
        }

        if !hasActiveThread {
            ensureActiveDraftExists()
            activeDraft?.modelID = modelID
            // Read first: a tracked property must not be read while it is being modified in place.
            let reconciledDraftEffort = Self.reconciledEffort(current: activeDraft?.effort, for: modelObj)
            activeDraft?.effort = reconciledDraftEffort
            syncActiveDraftToPendingTab()
            return
        }

        guard let key = activeThreadKey else { return }
        if isActiveThreadAppServer {
            selectedModelByThread[key] = modelID
            if let eff = Self.reconciledEffort(current: selectedEffortByThread[key], for: modelObj) {
                selectedEffortByThread[key] = eff
            } else {
                selectedEffortByThread.removeValue(forKey: key)
            }
            // The thread's next turn carries it; the chip shows it at once.
            return
        }

        // A terminal tab: the agent's running effort is what a new model keeps, when it can.
        let runningEffort = agent == .claude ? effectiveComposerEffort : activeTerminalCodexRunningOnScreen?.effort
        selectedModelByThread[key] = modelID
        let reconciled = Self.reconciledEffort(current: runningEffort ?? selectedEffortByThread[key], for: modelObj)
        if let reconciled {
            selectedEffortByThread[key] = reconciled
        } else {
            selectedEffortByThread.removeValue(forKey: key)
        }
        notePickAnchor(key)
        guard !isDemoShowcase, composerModelSwitch == .typedIntoTerminal else { return }
        let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        if agent == .claude {
            pendingTerminalSettingsByThread[key, default: DeckPendingTerminalSettings()].model =
                (trimmed.isEmpty || trimmed == "default") ? "default" : trimmed
        } else if agent == .agy {
            // `/model`, then `/effort` with the level the model keeps: agy would otherwise give
            // the model its family's own default level.
            guard !trimmed.isEmpty, trimmed != "default" else { return }
            pendingTerminalSettingsByThread[key] = DeckPendingTerminalSettings(model: trimmed, effort: reconciled?.lowercased())
        } else {
            // Codex / TRAE take the model and its effort in one `/model`.
            guard !trimmed.isEmpty else { return }
            pendingTerminalSettingsByThread[key] = DeckPendingTerminalSettings(model: trimmed, effort: reconciled?.lowercased())
        }
        requestTerminalSettingsApply()
    }

    public func selectComposerEffort(_ effort: String) {
        if var pending = pendingAgentSwitch {
            pending.targetEffort = effort
            pendingAgentSwitch = pending
            return
        }
        if !hasActiveThread {
            ensureActiveDraftExists()
            activeDraft?.effort = effort
            syncActiveDraftToPendingTab()
            return
        }
        guard let key = activeThreadKey else { return }
        selectedEffortByThread[key] = effort
        // A terminal tab's agent takes it now (DeckStore+ModelSwitch); a Codex / TRAE thread with
        // its next turn.
        guard !isActiveThreadAppServer, !isDemoShowcase, composerModelSwitch == .typedIntoTerminal else { return }
        let level = effort.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !level.isEmpty else { return }
        notePickAnchor(key)
        pendingTerminalSettingsByThread[key, default: DeckPendingTerminalSettings()].effort = level
        requestTerminalSettingsApply()
    }

    public func selectAntigravityOrchestratorPlanner(modelID: String) {
        let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        updateEffectiveAntigravityOrchestrator { cfg in
            cfg.plannerModelID = trimmed
        }
    }

    public func selectAntigravityOrchestratorPlannerEffort(_ effort: String) {
        let trimmed = effort.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        updateEffectiveAntigravityOrchestrator { cfg in
            cfg.plannerEffort = trimmed
        }
    }

    public func selectAntigravityOrchestratorExecutor(modelID: String) {
        let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        updateEffectiveAntigravityOrchestrator { cfg in
            cfg.executorModelID = trimmed
        }
    }

    public func selectAntigravityOrchestratorExecutorEffort(_ effort: String) {
        let trimmed = effort.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        updateEffectiveAntigravityOrchestrator { cfg in
            cfg.executorEffort = trimmed
        }
    }

    private func updateEffectiveAntigravityOrchestrator(
        _ mutate: (inout DeckAntigravityOrchestratorConfig) -> Void
    ) {
        let catalog = catalogModels(for: .agy, isLocal: effectiveComposerIsLocal)
        var next = effectiveAntigravityOrchestratorConfig
        mutate(&next)
        next = DeckModelCatalog.reconcileAntigravityOrchestratorConfig(next, catalog: catalog)
        hasCustomAntigravityOrchestratorEdit = true
        antigravityOrchestratorConfig = next

        if var pending = pendingAgentSwitch {
            pending.targetAntigravityOrchestrator = next
            pendingAgentSwitch = pending
            return
        }
        if !hasActiveThread {
            ensureActiveDraftExists()
            activeDraft?.antigravityOrchestrator = next
            syncActiveDraftToPendingTab()
            return
        }
        if let key = activeThreadKey {
            antigravityOrchestratorByThread[key] = next
        }
    }

    public func selectComposerAccessMode(_ mode: DeckAccessMode) {
        if var pending = pendingAgentSwitch {
            pending.targetAccessMode = mode
            pendingAgentSwitch = pending
            return
        }
        if !hasActiveThread {
            ensureActiveDraftExists()
            activeDraft?.accessMode = mode
            syncActiveDraftToPendingTab()
            return
        }
        guard let key = activeThreadKey else { return }
        accessModeByThread[key] = mode
    }

    public func toggleComposerPlanMode() {
        if var pending = pendingAgentSwitch {
            pending.targetPlanMode.toggle()
            pendingAgentSwitch = pending
            return
        }
        if !hasActiveThread {
            ensureActiveDraftExists()
            let cur = activeDraft?.planMode ?? false
            activeDraft?.planMode = !cur
            syncActiveDraftToPendingTab()
            return
        }
        guard let key = activeThreadKey else { return }
        planModeByThread[key] = !(planModeByThread[key] ?? false)
    }

    func syncActiveDraftToPendingTab() {
        guard let selectedPendingTabID,
              let draft = activeDraft,
              let idx = pendingTabs.firstIndex(where: { $0.id == selectedPendingTabID }) else {
            return
        }
        pendingTabs[idx].selectedAgent = draft.agent
        pendingTabs[idx].selectedModelID = draft.modelID
        pendingTabs[idx].selectedEffort = draft.effort
        pendingTabs[idx].antigravityOrchestrator = draft.antigravityOrchestrator
        pendingTabs[idx].accessMode = draft.accessMode
        pendingTabs[idx].planMode = draft.planMode
        pendingTabs[idx].serviceTier = draft.serviceTier
        pendingTabs[idx].commandID = draft.commandID
        pendingTabs[idx].cwd = draft.cwd
    }

    func ensureActiveDraftExists() {
        if activeDraft == nil {
            let hostID = hosts.first(where: \.isConnected)?.id ?? DeckHostConfig.localMac.id
            let isLocal = hosts.first(where: { $0.id == hostID })?.config.isLocal ?? true
            let agent = defaultDraftAgent
            let (m, e) = defaultModelAndEffort(for: agent, isLocal: isLocal)
            activeDraft = DeckDraftThread(
                hostID: hostID,
                cwd: defaultCwd(forHost: hostID),
                agent: agent,
                modelID: m,
                effort: e
            )
        }
    }

    func defaultModelAndEffort(for agent: DeckAgentPreset, isLocal: Bool) -> (modelID: String?, effort: String?) {
        let catalog = catalogModels(for: agent, isLocal: isLocal)
        // Codex and TRAE start a conversation with their config's model and effort, not the
        // catalog's (which said Low for a config of medium).
        let configured: (model: String?, effort: String?) = isLocal ? configuredDefaults(for: agent) : (nil, nil)
        if !catalog.isEmpty {
            let preferredID = preferredModelByAgent[agent] ?? configured.model
            let model = preferredID.flatMap { id in catalog.first(where: { Self.modelEntry($0, matches: id, agent: agent) }) }
                ?? Self.defaultModel(in: catalog)
            let effort = Self.reconciledEffort(current: configured.effort ?? model?.defaultEffort, for: model)
            return (model?.model ?? preferredID, effort)
        }
        if agent == .claude {
            let pref = preferredModelByAgent[.claude] ?? DeckClaudeModelOption.default.slug
            return (pref, nil)
        }
        return (preferredModelByAgent[agent], nil)
    }

    private func maybeEnsureLocalAppServerConnected(for preset: DeckAgentPreset, isLocal: Bool) {
        guard isLocal, !isDemoShowcase else { return }
        let provider: DeckAppServerProvider? = (preset == .codex ? .codex : (preset == .trae ? .traex : nil))
        guard let provider,
              let rt = appServerRuntime(for: provider),
              rt.isAvailable, !rt.isConnected, !rt.isConnecting else { return }
        Task {
            await connectAppServer(provider: provider)
        }
    }

    public func respondToAppServerApproval(decision: String) {
        guard let key = activeThreadKey,
              let req = pendingApprovalByThread.removeValue(forKey: key) else { return }

        if isDemoShowcase {
            threadActivityByKey[key] = .working
            workingSinceByThread[key] = Date()
            if var tr = demoTranscripts[key] {
                tr.activity = .working
                demoTranscripts[key] = tr
                activeTranscript = tr
            }
            showToast("已回应审批：\(decision)")
            return
        }

        appServerClients[req.provider]?.respondToServerRequest(
            id: req.rawRequestID,
            result: req.responseResult(decision: decision)
        )
        threadActivityByKey[key] = .working
        if var tr = appServerTranscripts[key] {
            tr.activity = .working
            appServerTranscripts[key] = tr
            if selectedAppServerThreadKey == key { activeTranscript = tr }
        }
    }

    public func respondToAppServerUserInput(answersByQuestionID: [String: [String]]) {
        guard let key = activeThreadKey,
              let req = pendingUserInputByThread.removeValue(forKey: key) else { return }

        if isDemoShowcase {
            showToast("已提交问题回复")
            return
        }

        var answersPayload: [String: [String: Any]] = [:]
        for (qid, vals) in answersByQuestionID {
            answersPayload[qid] = ["answers": vals]
        }
        appServerClients[req.provider]?.respondToServerRequest(
            id: req.rawRequestID,
            result: ["answers": answersPayload]
        )
        threadActivityByKey[key] = .working
        if var tr = appServerTranscripts[key] {
            tr.activity = .working
            appServerTranscripts[key] = tr
            if selectedAppServerThreadKey == key { activeTranscript = tr }
        }
    }

    // MARK: - App-Server Notification & Server Request Handlers

    func handleAppServerRequest(
        provider: DeckAppServerProvider,
        id: DeckJSONRPCID,
        method: String,
        params: [String: Any]
    ) {
        if let approval = DeckAppServerClient.parseApprovalRequest(id: id, method: method, params: params, provider: provider) {
            let key = DeckAppServerThreadSummary.makeKey(provider: provider, threadID: approval.threadID)
            pendingApprovalByThread[key] = approval
            threadActivityByKey[key] = .waiting_for_user
            // A question asked off screen is a Blocked report nobody has seen yet (the tile dot).
            if selectedAppServerThreadKey != key { unreadCompletedThreads.insert(key) }
            if var tr = appServerTranscripts[key] {
                tr.activity = .waiting_for_user
                appServerTranscripts[key] = tr
                if selectedAppServerThreadKey == key { activeTranscript = tr }
            }
            return
        }

        if method == "item/tool/requestUserInput",
           let req = DeckAppServerClient.parseUserInputRequest(id: id, params: params, provider: provider) {
            let key = DeckAppServerThreadSummary.makeKey(provider: provider, threadID: req.threadID)
            pendingUserInputByThread[key] = req
            threadActivityByKey[key] = .waiting_for_user
            // A question asked off screen is a Blocked report nobody has seen yet (the tile dot).
            if selectedAppServerThreadKey != key { unreadCompletedThreads.insert(key) }
            if var tr = appServerTranscripts[key] {
                tr.activity = .waiting_for_user
                appServerTranscripts[key] = tr
                if selectedAppServerThreadKey == key { activeTranscript = tr }
            }
            return
        }
    }

    /// A conversation started without a prompt opens its terminal tab as "New Codex Thread";
    /// when Codex names the conversation, the tab takes the name too, so the terminal shows the
    /// same title as Deck. A tab the user (or an agent) already named keeps its name.
    private func renameLinkedTerminalTab(key: String, to name: String) {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, let link = linkedTerminalByAppServerKey[key] else { return }
        let current = hosts.flatMap(\.allSessions).flatMap(\.windows)
            .first { $0.window_id == link.windowID }?.label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let current, Self.isPlaceholderTabLabel(current), current != title,
              let route = terminalRoute(link: link) else { return }
        Task { [weak self] in try? await self?.renameTerminalWindow(route, windowID: link.windowID, label: title) }
    }

    nonisolated static func isPlaceholderTabLabel(_ label: String) -> Bool {
        label.isEmpty || (label.hasPrefix("New ") && label.hasSuffix(" Thread"))
    }

    func handleAppServerNotification(
        provider: DeckAppServerProvider,
        method: String,
        params: [String: Any]
    ) {
        // Account-level push from Codex app-server carries no threadId; observed passively only.
        if provider == .codex, method == "account/rateLimits/updated" {
            recordLocalCodexRateLimitsNotification(params: params)
            return
        }
        let threadID = (params["threadId"] as? String)
            ?? ((params["thread"] as? [String: Any])?["id"] as? String)
            ?? ""
        guard !threadID.isEmpty else { return }
        let key = DeckAppServerThreadSummary.makeKey(provider: provider, threadID: threadID)

        switch method {
        case "thread/name/updated":
            if let newName = params["name"] as? String,
               let rIdx = appServerRuntimes.firstIndex(where: { $0.provider == provider }),
               let tIdx = appServerRuntimes[rIdx].threads.firstIndex(where: { $0.threadID == threadID }) {
                appServerRuntimes[rIdx].threads[tIdx].name = newName
                renameLinkedTerminalTab(key: key, to: newName)
            }

        case "thread/settings/updated":
            if let permissions = DeckAppServerPermissions(from: params),
               appServerPermissionsByThread[key] != permissions {
                appServerPermissionsByThread[key] = permissions
            }
            if let tier = DeckAppServerClient.reportedServiceTier(from: params) {
                noteReportedServiceTier(tier, threadKey: key)
            }

        case "thread/tokenUsage/updated":
            if let snap = DeckAppServerClient.parseTokenUsage(from: params) {
                tokenUsageByThread[key] = snap
            }

        case "turn/plan/updated":
            planStepsByThread[key] = DeckAppServerClient.parsePlanSteps(from: params)

        case "turn/diff/updated":
            if let diff = params["diff"] as? String, selectedAppServerThreadKey == key {
                var git = activeGitStatus
                git.is_repo = true
                git.diff = diff
                git.diffIsCut = false
                activeGitStatus = git
            }

        case "turn/started":
            let turnObj = params["turn"] as? [String: Any]
            let turnID = (turnObj?["id"] as? String) ?? (params["turnId"] as? String) ?? ""
            if !turnID.isEmpty { activeTurnIDByThread[key] = turnID }
            workingSinceByThread[key] = workingSinceByThread[key] ?? Date()
            threadActivityByKey[key] = .working
            mutateAppServerTranscript(key: key, provider: provider) { tr in
                tr.activity = .working
            }

        case "turn/completed":
            activeTurnIDByThread.removeValue(forKey: key)
            workingSinceByThread.removeValue(forKey: key)
            pendingApprovalByThread.removeValue(forKey: key)
            pendingUserInputByThread.removeValue(forKey: key)

            let turnObj = params["turn"] as? [String: Any]
            let statusStr = (turnObj?["status"] as? String) ?? ""
            let finalState: DeckActivityState = (statusStr == "failed" || statusStr == "error") ? .error : .done
            threadActivityByKey[key] = finalState
            if selectedAppServerThreadKey != key {
                unreadCompletedThreads.insert(key)
            }
            let failedTurnID = (turnObj?["id"] as? String) ?? (params["turnId"] as? String) ?? ""
            let failure = finalState == .error ? DeckAppServerClient.turnErrorText(turnObj?["error"]) : nil
            mutateAppServerTranscript(key: key, provider: provider) { tr in
                tr.activity = finalState
                if let failure {
                    Self.appendTurnError(failure, turnID: failedTurnID, to: &tr)
                }
            }
            if selectedAppServerThreadKey == key, !activeThreadCwd.isEmpty {
                let cwd = activeThreadCwd
                Task { await refreshLocalGitAndFiles(forCwd: cwd) }
            }
            Task { await refreshAppServerThreads(provider: provider) }

        case "item/started":
            guard let item = params["item"] as? [String: Any],
                  let itemID = item["id"] as? String,
                  let type = item["type"] as? String else { return }
            handleAppServerItemStarted(key: key, provider: provider, itemID: itemID, type: type, item: item)

        case "item/completed":
            guard let item = params["item"] as? [String: Any],
                  let itemID = item["id"] as? String,
                  let type = item["type"] as? String else { return }
            handleAppServerItemCompleted(key: key, provider: provider, itemID: itemID, type: type, item: item)

        case "item/agentMessage/delta":
            guard let itemID = params["itemId"] as? String,
                  let delta = params["delta"] as? String else { return }
            let bufKey = "\(key)::\(itemID)"
            let nextText = (streamingAgentTextByItem[bufKey] ?? "") + delta
            streamingAgentTextByItem[bufKey] = nextText
            mutateActiveAssistantTurn(key: key, provider: provider) { turn in
                Self.upsertAssistantStep(
                    in: &turn,
                    itemID: itemID,
                    kind: .text,
                    text: nextText
                )
            }

        case "item/reasoning/summaryTextDelta", "item/reasoning/textDelta":
            guard let itemID = params["itemId"] as? String,
                  let delta = params["delta"] as? String else { return }
            let bufKey = "\(key)::\(itemID)"
            let nextThinking = (streamingReasoningByItem[bufKey] ?? "") + delta
            streamingReasoningByItem[bufKey] = nextThinking
            mutateActiveAssistantTurn(key: key, provider: provider) { turn in
                Self.upsertAssistantStep(
                    in: &turn,
                    itemID: itemID,
                    kind: .thinking,
                    text: nextThinking
                )
            }

        case "item/commandExecution/outputDelta":
            guard let itemID = params["itemId"] as? String,
                  let delta = params["delta"] as? String else { return }
            let bufKey = "\(key)::\(itemID)"
            let nextOut = (streamingCommandOutputByItem[bufKey] ?? "") + delta
            streamingCommandOutputByItem[bufKey] = nextOut
            mutateActiveAssistantTurn(key: key, provider: provider) { turn in
                if let idx = turn.steps.lastIndex(where: { $0.itemID == itemID && $0.kind == .tool }) {
                    turn.steps[idx].tool?.output = nextOut
                }
                if !turn.tools.isEmpty {
                    let last = turn.tools.count - 1
                    turn.tools[last].output = nextOut
                }
            }

        case "error":
            // `{error: {message, codexErrorInfo, additionalDetails}, willRetry, threadId, turnId}`.
            // A retried error (a dropped stream) is passing news; any other ends the turn and
            // stays in the conversation, with the thread marked as failed.
            guard let message = DeckAppServerClient.turnErrorText(params["error"] ?? params["message"]) else { break }
            if (params["willRetry"] as? Bool) == true {
                showToast("\(provider.displayName) 重试中：\(message)")
                break
            }
            let turnID = (params["turnId"] as? String) ?? activeTurnIDByThread[key] ?? ""
            threadActivityByKey[key] = .error
            workingSinceByThread.removeValue(forKey: key)
            mutateAppServerTranscript(key: key, provider: provider) { tr in
                tr.activity = .error
                Self.appendTurnError(message, turnID: turnID, to: &tr)
            }
            scrollToBottomTrigger &+= 1

        default:
            break
        }
    }

    private func handleAppServerItemStarted(
        key: String,
        provider: DeckAppServerProvider,
        itemID: String,
        type: String,
        item: [String: Any]
    ) {
        if type == "agentMessage" {
            streamingAgentTextByItem["\(key)::\(itemID)"] = ""
            return
        }
        guard let tool = DeckAppServerItems.tool(type: type, item: item) else { return }
        mutateActiveAssistantTurn(key: key, provider: provider) { turn in
            Self.upsertAssistantStep(in: &turn, itemID: itemID, kind: .tool, tool: tool)
        }
    }

    private func handleAppServerItemCompleted(
        key: String,
        provider: DeckAppServerProvider,
        itemID: String,
        type: String,
        item: [String: Any]
    ) {
        let bufKey = "\(key)::\(itemID)"
        switch type {
        case "agentMessage":
            if let finalText = item["text"] as? String, !finalText.isEmpty {
                streamingAgentTextByItem[bufKey] = finalText
                mutateActiveAssistantTurn(key: key, provider: provider) { turn in
                    Self.upsertAssistantStep(
                        in: &turn,
                        itemID: itemID,
                        kind: .text,
                        text: finalText
                    )
                }
            }
        default:
            // Every other item ends with what it did (the diff, the output, the result): its row
            // takes that in place of what it showed while it ran.
            guard let tool = DeckAppServerItems.tool(type: type, item: item, streamedOutput: streamingCommandOutputByItem[bufKey])
            else { return }
            mutateActiveAssistantTurn(key: key, provider: provider) { turn in
                Self.upsertAssistantStep(in: &turn, itemID: itemID, kind: .tool, tool: tool)
            }
        }
    }

    private nonisolated static func upsertAssistantStep(
        in turn: inout DeckTranscriptTurn,
        itemID: String,
        kind: DeckTimelineStepKind,
        text: String? = nil,
        tool: DeckToolSummary? = nil
    ) {
        if kind == .thinking || kind == .tool {
            for idx in turn.steps.indices where turn.steps[idx].kind == .text {
                turn.steps[idx].kind = .commentary
            }
        }
        if let existingIdx = turn.steps.lastIndex(where: { $0.itemID == itemID }) {
            if let text { turn.steps[existingIdx].text = text }
            if let tool { turn.steps[existingIdx].tool = tool }
        } else {
            turn.steps.append(DeckTimelineStep(
                id: "live-step-\(itemID)",
                kind: kind,
                text: text,
                tool: tool,
                itemID: itemID
            ))
        }

        let thoughts = turn.steps.filter { $0.kind == .thinking }.compactMap(\.text).filter { !$0.isEmpty }
        turn.thinking = thoughts.isEmpty ? nil : thoughts.joined(separator: "\n\n")
        turn.tools = turn.steps.filter { $0.kind == .tool }.compactMap(\.tool)
        turn.text = turn.steps.filter { $0.kind == .text }.compactMap(\.text).joined(separator: "\n\n")
    }

    /// A failed turn's error as the conversation's last row, once per turn.
    static func appendTurnError(_ message: String, turnID: String, to transcript: inout DeckStructuredTranscript) {
        let id = turnID.isEmpty ? "error-\(message.hashValue)" : DeckAppServerClient.turnErrorRowID(turnID: turnID)
        guard !transcript.turns.contains(where: { $0.id == id || ($0.kind == .system && $0.text == message && $0 == transcript.turns.last) }) else { return }
        transcript.turns.append(DeckTranscriptTurn(id: id, kind: .system, text: message))
    }

    private func mutateAppServerTranscript(
        key: String,
        provider: DeckAppServerProvider,
        _ block: (inout DeckStructuredTranscript) -> Void
    ) {
        var tr = appServerTranscripts[key] ?? DeckStructuredTranscript(
            agent_name: provider.displayName,
            activity: .working,
            source: "app_server_\(provider.rawValue)",
            source_path: nil,
            approval: nil,
            turns: [],
            viewport_tail: ""
        )
        block(&tr)
        appServerTranscripts[key] = tr
        if selectedAppServerThreadKey == key {
            activeTranscript = tr
        }
    }

    private func mutateActiveAssistantTurn(
        key: String,
        provider: DeckAppServerProvider,
        _ block: (inout DeckTranscriptTurn) -> Void
    ) {
        mutateAppServerTranscript(key: key, provider: provider) { tr in
            if let lastIdx = tr.turns.indices.last, tr.turns[lastIdx].kind == .assistant {
                block(&tr.turns[lastIdx])
            } else {
                var newTurn = DeckTranscriptTurn(
                    id: "live-asst-\(UUID().uuidString)",
                    kind: .assistant,
                    text: ""
                )
                block(&newTurn)
                tr.turns.append(newTurn)
            }
        }
    }

    // MARK: - Local Git & File Helpers (Used for App-Server threads & Local fallback)

    /// The last `git status` taken per directory and what it cost.
    @ObservationIgnored private var gitSnapshotByCwd: [String: (reading: DeckGitReading, finishedAt: Date, cost: TimeInterval)] = [:]
    @ObservationIgnored private var gitRefreshInFlight: Set<String> = []
    /// The shown directory's repository watched for changes (its work tree and git folders),
    /// with the watcher's count when its last `git status` started.
    @ObservationIgnored private var gitWatch: (cwd: String, watcher: DeckFolderWatcher?, changesAtLastRun: UInt64?)?
    @ObservationIgnored private var gitWatchStarting: String?
    /// `git status` runs of the periodic and asked-for refreshes, for tests.
    @ObservationIgnored private(set) var localGitStatusRuns = 0
    /// With a watcher, a repository nothing changed in is still asked this often.
    static let quietGitRefreshInterval: TimeInterval = 30

    /// Refreshes the file list and git status of a working directory.
    ///
    /// `background` marks the periodic refresh. It reuses the last git result while that is
    /// fresh: at most one run per 2.5 s, and for a repository where git itself is slow, no more
    /// than about a twelfth of the time spent inside git. It also reuses it while nothing changed
    /// in the repository since that run (FSEvents, `DeckFolderWatcher`), up to
    /// `quietGitRefreshInterval`. A refresh the user caused always runs.
    private func refreshLocalGitAndFiles(forCwd cwd: String, background: Bool = false) async {
        guard !cwd.isEmpty else { return }
        let dirStamp: String? = {
            var st = stat()
            guard stat(cwd, &st) == 0 else { return nil }
            return "\(st.st_ino):\(st.st_mtimespec.tv_sec).\(st.st_mtimespec.tv_nsec)"
        }()
        let needsDirScan = !background
            || workspaceListing.entries.isEmpty
            || workspaceListing.root != URL(fileURLWithPath: cwd).standardizedFileURL.path
            || dirStamp == nil
            || dirListingStampByCwd[cwd] != dirStamp
        if needsDirScan {
            let listing = await Task.detached(priority: .utility) {
                Self.localListDirectory(cwd: cwd, relPath: "")
            }.value
            if let listing, effectiveComposerCwd == cwd {
                if let dirStamp {
                    dirListingStampByCwd[cwd] = dirStamp
                }
                if workspaceListing != listing {
                    workspaceListing = listing
                }
                if workspaceError != nil {
                    workspaceError = nil
                }
            }
        }

        if background, gitWatch?.cwd != cwd {
            await watchRepository(of: cwd)
        }
        let watch = gitWatch?.cwd == cwd ? gitWatch : nil
        if background, let last = gitSnapshotByCwd[cwd] {
            let minInterval = max(2.5, last.cost * 12)
            let sinceLast = Date().timeIntervalSince(last.finishedAt)
            let quiet = watch.map { $0.watcher != nil && $0.changesAtLastRun == $0.watcher?.changes } == true
                && sinceLast < Self.quietGitRefreshInterval
            if gitRefreshInFlight.contains(cwd) || sinceLast < minInterval || quiet {
                if effectiveComposerCwd == cwd, activeGitStatus != last.reading.status {
                    show(last.reading)
                }
                return
            }
        }

        gitRefreshInFlight.insert(cwd)
        localGitStatusRuns += 1
        let started = Date()
        // Taken before git runs: a change made while it runs is seen at the next refresh.
        let changesAtStart = watch?.watcher?.changes
        let last = gitSnapshotByCwd[cwd]?.reading
        let reading = await Task.detached(priority: .utility) {
            let status = Self.localGitStatus(cwd: cwd)
            // The same reading when nothing changed: comparing it below takes no time.
            return last.flatMap { $0.status == status ? $0 : nil } ?? DeckGitReading(status, after: last)
        }.value
        gitRefreshInFlight.remove(cwd)
        if let changesAtStart, gitWatch?.cwd == cwd, gitWatch?.watcher === watch?.watcher {
            gitWatch?.changesAtLastRun = changesAtStart
        }
        gitSnapshotByCwd[cwd] = (reading, Date(), Date().timeIntervalSince(started))
        // Those of the folders last read stay: 32 of them, or as many as hold one longest diff.
        while gitSnapshotByCwd.count > 32
            || gitSnapshotByCwd.count > 1
            && gitSnapshotByCwd.values.reduce(0, { $0 + $1.reading.status.diff.utf8.count }) > DeckDiffIntake.limit,
            let oldest = gitSnapshotByCwd.min(by: { $0.value.finishedAt < $1.value.finishedAt })?.key {
            gitSnapshotByCwd.removeValue(forKey: oldest)
        }
        if effectiveComposerCwd == cwd, activeGitStatus != reading.status {
            show(reading)
        }
    }

    /// Watches the repository `cwd` is in (its work tree, its git folder and the common one of a
    /// linked worktree), or `cwd` itself outside a repository; the watcher of the directory
    /// shown before is dropped.
    private func watchRepository(of cwd: String) async {
        guard gitWatchStarting != cwd else { return }
        gitWatchStarting = cwd
        defer { if gitWatchStarting == cwd { gitWatchStarting = nil } }
        let watcher = await Task.detached(priority: .utility) { () -> DeckFolderWatcher? in
            DeckFolderWatcher(paths: Self.localRepositoryFolders(cwd: cwd))
        }.value
        // A directory FSEvents cannot watch keeps the timed refresh alone.
        guard effectiveComposerCwd == cwd || gitWatch == nil else { return }
        gitWatch = (cwd, watcher, nil)
    }

    nonisolated static func localRepositoryFolders(cwd: String) -> [String] {
        let run = runGit(cwd: cwd, ["rev-parse", "--show-toplevel", "--absolute-git-dir", "--git-common-dir"])
        guard run.status == 0 else { return [cwd] }
        var folders: [String] = []
        for line in run.stdout.split(separator: "\n").map(String.init) where !line.isEmpty {
            let path = line.hasPrefix("/") ? line : URL(fileURLWithPath: cwd).appendingPathComponent(line).standardizedFileURL.path
            // The git folder inside the work tree is watched with it.
            if !folders.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) { folders.append(path) }
        }
        return folders.isEmpty ? [cwd] : folders
    }

    /// `git -C cwd …`, its output handed over as it comes. `GIT_OPTIONAL_LOCKS=0`: a status taken in
    /// the background does not write the index (as editors do), so it neither races the user's git
    /// nor shows as a change in the repository it watches.
    @discardableResult
    nonisolated private static func runGit(cwd: String, _ args: [String], output: (Data) -> Void) -> Int32 {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        proc.arguments = ["-C", cwd] + args
        var env = ProcessInfo.processInfo.environment
        env["GIT_OPTIONAL_LOCKS"] = "0"
        proc.environment = env
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            var isOpen = true
            while isOpen {
                autoreleasepool {
                    let piece = (try? pipe.fileHandleForReading.read(upToCount: 64 * 1024)) ?? Data()
                    if piece.isEmpty { isOpen = false } else { output(piece) }
                }
            }
            proc.waitUntilExit()
            return proc.terminationStatus
        } catch {
            return -1
        }
    }

    nonisolated private static func runGit(cwd: String, _ args: [String]) -> (status: Int32, stdout: String) {
        var data = Data()
        let status = runGit(cwd: cwd, args) { data.append($0) }
        return (status, String(decoding: data, as: UTF8.self))
    }

    nonisolated static func localGitStatus(cwd: String, diffLimit: Int = DeckDiffIntake.limit) -> DeckGitStatus {
        // One single `git status --porcelain=v1 -b` replaces separate `rev-parse`, `branch`, and `status` forks.
        let statusRun = runGit(cwd: cwd, ["status", "--porcelain=v1", "-b"])
        guard statusRun.status == 0 else {
            return .empty
        }
        var branch = ""
        var files: [DeckGitFileChange] = []
        var hasTrackedChanges = false
        for (idx, subline) in statusRun.stdout.split(separator: "\n", omittingEmptySubsequences: true).enumerated() {
            if idx == 0 && subline.hasPrefix("## ") {
                let header = subline.dropFirst(3)
                if header.hasPrefix("No commits yet on ") {
                    branch = String(header.dropFirst("No commits yet on ".count)).trimmingCharacters(in: .whitespaces)
                } else if header.hasPrefix("HEAD (no branch)") {
                    branch = ""
                } else if let dots = header.range(of: "...") {
                    branch = String(header[..<dots.lowerBound]).trimmingCharacters(in: .whitespaces)
                } else {
                    branch = String(header).trimmingCharacters(in: .whitespaces)
                }
                continue
            }
            let raw = String(subline)
            guard raw.count >= 4 else { continue }
            let st = String(raw.prefix(2)).trimmingCharacters(in: .whitespaces)
            if st != "??" && !st.isEmpty {
                hasTrackedChanges = true
            }
            var path = String(raw.dropFirst(3)).trimmingCharacters(in: .whitespaces)
            if let arrow = path.range(of: " -> ") {
                path = String(path[arrow.upperBound...])
            }
            files.append(DeckGitFileChange(status: st.isEmpty ? "M" : st, path: DeckDiffParser.unquotedPath(path)))
        }
        // Only fork `git diff` when tracked modifications exist.
        var diff = DeckDiffIntake(limit: diffLimit)
        if hasTrackedChanges {
            runGit(cwd: cwd, ["diff", "HEAD"]) { diff.take($0) }
            if diff.isEmpty { runGit(cwd: cwd, ["diff"]) { diff.take($0) } }
        }
        return DeckGitStatus(is_repo: true, branch: branch, files: files, diff: diff.finish(), diffIsCut: diff.isCut)
    }

    // MARK: - Host Persistence & Fugue Server Connection

    /// The selected tab's state as its conversation read tells it (its log, its screen): Deck's
    /// own reading, for a terminal whose server does not publish activity. A server that does
    /// decides the row alone: Deck's reading never overrides it (server-state design 4.2).
    private func applySelectedReadActivity(_ transcript: DeckStructuredTranscript, threadKey: String) {
        guard serverActivityByKey[threadKey] == nil else { return }
        let activity = activityAfterSentPrompt(transcript.activity, threadKey: threadKey, transcript: transcript)
        let prev = threadActivityByKey[threadKey]
        if prev != activity {
            threadActivityByKey[threadKey] = activity
        }
        if activity == .working {
            if workingSinceByThread[threadKey] == nil {
                workingSinceByThread[threadKey] = Date()
            }
        } else {
            if workingSinceByThread[threadKey] != nil {
                workingSinceByThread.removeValue(forKey: threadKey)
            }
            if prev == .working && threadKey != activeThreadKey {
                unreadCompletedThreads.insert(threadKey)
            }
        }
    }

    /// Reports already marked seen in Fugue, by block: one call per new report.
    private var markedSeenReports: [String: String] = [:]

    /// The conversation on screen in Deck is a reply read: Fugue stops counting it as unseen (its
    /// tab dot, and closing the window no longer asks about it). Only while Deck is in front.
    private func markShownRepliesSeen(_ block: DeckBlockSnapshot) {
        if let key = activeThreadKey, serverActivityByKey[key] != nil {
            markServerActivitySeenIfShown(key: key)
            return
        }
        guard NSApplication.shared.isActive, NSApplication.shared.keyWindow?.isVisible == true else { return }
        guard let key = Self.shownRepliesKey(block), markedSeenReports[block.block_id] != key else { return }
        markedSeenReports[block.block_id] = key
        let blockID = block.block_id
        // The server that runs the terminal keeps "seen" for every client.
        if let server = terminalRoute(block: blockID) {
            Task.detached(priority: .utility) { try? await server.markBlockSeen(blockID: blockID) }
        }
    }

    /// The done, blocked and error reports a block shows (the ones a tab's dot is for), nil if none.
    static func shownRepliesKey(_ block: DeckBlockSnapshot) -> String? {
        let reports = block.statuses.values.filter { (2...4).contains($0.state) }
        guard !reports.isEmpty else { return nil }
        return reports.map { "\($0.id)|\($0.state)|\($0.updated_at_ms)" }.sorted().joined(separator: ",")
    }

    /// Answers a remote host's `peer.request` from this Mac's fugue-server.
    private func answerPeerRequest(hostID: String, id: String, request: [String: Any]) {
        guard let client = clients[hostID] else { return }
        let allowed = hosts.first(where: { $0.id == hostID })?.config.allowPeerControl == true
        let server = localServer
        nonisolated(unsafe) let request = request
        Task.detached {
            let result: Result<[String: Any], DeckPeerBridge.Refusal> = allowed
                ? await DeckPeerBridge.answer(request, server: server)
                : .failure(.init(message: "this Mac no longer allows this host to control its terminals"))
            try? await client.replyToPeerRequest(id: id, result: result)
        }
    }

    private func loadLinkedTerminalTabs() -> [String: DeckTerminalLink] {
        guard localControlDirectory == nil,
              let data = UserDefaults.standard.data(forKey: linkedTerminalTabsKey),
              let decoded = try? JSONDecoder().decode([String: DeckTerminalLink].self, from: data) else {
            return [:]
        }
        return decoded
    }

    private func persistLinkedTerminalTabs() {
        guard !isDemoShowcase, localControlDirectory == nil else { return }
        if let data = try? JSONEncoder().encode(linkedTerminalByAppServerKey) {
            UserDefaults.standard.set(data, forKey: linkedTerminalTabsKey)
        }
    }

    // MARK: - In-Place Agent Switch

    static var defaultCarriedHistoryStoreURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("FugueDeck", isDirectory: true)
            .appendingPathComponent("carried-history.json")
    }

    func loadCarriedHistory() {
        guard let url = carriedHistoryStoreURL,
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String: [DeckCarriedSegment]].self, from: data) else {
            return
        }
        carriedHistoryByThread = decoded
    }

    private func persistCarriedHistory() {
        guard !isDemoShowcase, let url = carriedHistoryStoreURL else { return }
        let snapshot = carriedHistoryByThread
        Task.detached(priority: .utility) {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    public func carriedSegments(for threadKey: String?) -> [DeckCarriedSegment] {
        guard let threadKey else { return [] }
        return carriedHistoryByThread[threadKey] ?? []
    }

    public var activeCarriedSegments: [DeckCarriedSegment] {
        guard activeDraft == nil, selectedPendingTabID == nil else { return [] }
        return carriedSegments(for: activeThreadKey)
    }

    /// The active thread as the source of an agent switch, with the terminal tab it lives in.
    func currentSwitchSource() -> DeckSwitchSource? {
        guard let key = activeThreadKey else { return nil }
        let turns = activeTranscript?.turns ?? []
        if let appThread = selectedAppServerThread {
            let link = linkedTerminalByAppServerKey[appThread.id]
            return DeckSwitchSource(
                threadKey: key,
                agentName: activeThreadAgentName,
                turns: turns,
                isAppServerThread: true,
                hostID: DeckHostConfig.localMac.id,
                sessionID: link?.sessionID,
                windowID: link?.windowID,
                blockIDs: link.map { [$0.blockID] } ?? [],
                title: appThread.displayTitle
            )
        }
        guard let session = selectedSession, let window = selectedWindow else { return nil }
        let blockIDs = window.blocks.map(\.block_id)
        return DeckSwitchSource(
            threadKey: key,
            agentName: activeThreadAgentName,
            turns: turns,
            isAppServerThread: false,
            hostID: selectedHostID,
            sessionID: session.session_id,
            windowID: window.fugueWindowID,
            blockIDs: blockIDs,
            title: window.displayLabel
        )
    }

    /// Hands the source thread's record to the thread that replaces it: the earlier conversation
    /// stays visible above the new agent's turns, and the replaced thread leaves the sidebar.
    func completeSwitch(
        _ source: DeckSwitchSource,
        newKey: String,
        nextAgentName: String,
        retireSource: Bool = true
    ) {
        var segments = carriedHistoryByThread[source.threadKey] ?? []
        let turns = source.turns.filter { turn in
            !turn.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !turn.steps.isEmpty || !turn.tools.isEmpty
        }
        if !turns.isEmpty {
            segments.append(
                DeckCarriedSegment(
                    agentName: source.agentName,
                    nextAgentName: nextAgentName,
                    turns: Array(turns.suffix(Self.maxCarriedTurnsPerSegment))
                )
            )
        }
        let keyChanged = source.threadKey != newKey
        if keyChanged, retireSource {
            carriedHistoryByThread.removeValue(forKey: source.threadKey)
        }
        if !segments.isEmpty {
            carriedHistoryByThread[newKey] = Array(segments.suffix(Self.maxCarriedSegments))
        }

        if keyChanged {
            if let history = promptHistoryByThread[source.threadKey] {
                promptHistoryByThread[newKey] = history + (promptHistoryByThread[newKey] ?? [])
            }
            if retireSource {
                promptHistoryByThread.removeValue(forKey: source.threadKey)
                threadActivityByKey.removeValue(forKey: source.threadKey)
                workingSinceByThread.removeValue(forKey: source.threadKey)
                unreadCompletedThreads.remove(source.threadKey)
                if source.isAppServerThread {
                    deckOwnedAppServerKeys.remove(source.threadKey)
                    if linkedTerminalByAppServerKey.removeValue(forKey: source.threadKey) != nil {
                        persistLinkedTerminalTabs()
                    }
                } else if isDemoShowcase, let windowID = source.windowID {
                    for hIdx in hosts.indices {
                        for sIdx in hosts[hIdx].sessions.indices {
                            hosts[hIdx].sessions[sIdx].windows.removeAll { $0.window_id == windowID }
                        }
                        for sIdx in hosts[hIdx].allSessions.indices {
                            hosts[hIdx].allSessions[sIdx].windows.removeAll { $0.window_id == windowID }
                        }
                    }
                }
            }
        } else if activeThreadKey == newKey {
            // The tab keeps its key; what it showed so far now lives in the carried record.
            activeTranscript = nil
        }
        persistCarriedHistory()
    }

    /// What runs in the terminal tab of an App-Server thread: the CLI's own terminal UI attached to
    /// the server Deck talks to, so the tab shows the same conversation, live, like any other agent
    /// tab. A thread cannot be resumed before its first turn exists, so the launch is retried for a
    /// few seconds; if it still fails (or the CLI cannot attach at all) the tab is a shell with a hint.
    func linkedTabCommand(provider: DeckAppServerProvider, threadID: String) -> [String] {
        let cli = provider == .codex ? "codex" : "traex"
        let banner = "[Fugue Agents · \(provider.displayName)] Thread \(threadID)\\n输入 \(cli) resume \(threadID) 可在终端直接接管对话"
        let hint = "printf '\\033[2m%b\\033[0m\\n\\n' \(Self.shellSingleQuoted(banner))"
        guard let client = appServerClients[provider], let remote = client.remoteURL else {
            return ["/bin/zsh", "-lc", "\(hint); exec \"${SHELL:-/bin/zsh}\" -l"]
        }
        let ui = [client.executablePath, "-c", "check_for_update_on_startup=false", "--remote", remote, "resume", threadID]
            .map { Self.shellSingleQuoted($0) }
            .joined(separator: " ")
        let script = "export PATH=\"$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH\"; "
            + "n=0; while :; do s=$SECONDS; \(ui) && break; n=$((n+1)); "
            + "if [ $((SECONDS-s)) -gt 5 ] || [ $n -ge 6 ]; then \(hint); break; fi; sleep 1; done; exec /bin/zsh -l"
        return ["/bin/zsh", "-lic", script]
    }

    private static let shellProgramNames: Set<String> = ["zsh", "bash", "sh", "fish", "login", "-zsh", "-bash"]

    /// Makes the terminal tab of an App-Server thread show the CLI's terminal UI when it sits at a
    /// plain shell: after Deck restarts (the old UI lost its server), or once a new thread has its
    /// first turn and can be resumed.
    func attachTerminalUI(toLinkedTabOf key: String) async {
        guard !isDemoShowcase,
              !attachingLinkedTabKeys.contains(key),
              let link = linkedTerminalByAppServerKey[key],
              let thread = appServerRuntimes.flatMap(\.threads).first(where: { $0.id == key }),
              appServerClients[thread.provider]?.remoteURL != nil else {
            return
        }
        let localBlocks = (hosts.first(where: \.config.isLocal)?.allSessions ?? [])
            .flatMap(\.windows).flatMap(\.blocks)
        guard let block = localBlocks.first(where: { $0.block_id == link.blockID }),
              block.exited == nil,
              Self.shellProgramNames.contains(block.program_name.lowercased()) else {
            return
        }
        attachingLinkedTabKeys.insert(key)
        defer { attachingLinkedTabKeys.remove(key) }
        let command = linkedTabCommand(provider: thread.provider, threadID: thread.threadID)
        let cwd = block.cwd.isEmpty ? thread.cwd : block.cwd
        guard let server = localServer else { return }
        let newBlockID = try? await server.splitBlock(
            anchorBlockID: link.blockID,
            cwd: DeckLocalServer.validatedLocalDirectory(cwd),
            command: Self.wrapLocalLaunchCommand(command)
        )
        if let newBlockID, newBlockID != link.blockID {
            try? await server.closeBlock(blockID: link.blockID)
        }
        if let newBlockID, linkedTerminalByAppServerKey[key]?.blockID == link.blockID {
            linkedTerminalByAppServerKey[key]?.blockID = newBlockID
            persistLinkedTerminalTabs()
            await refreshHostState(id: DeckHostConfig.localMac.id)
        }
    }

    func attachTerminalUIToLinkedTabs(of provider: DeckAppServerProvider) async {
        let keys = appServerRuntimes.first(where: { $0.provider == provider })?.threads
            .map(\.id)
            .filter { linkedTerminalByAppServerKey[$0] != nil } ?? []
        for key in keys {
            await attachTerminalUI(toLinkedTabOf: key)
        }
    }

    /// Starts an agent (`launch`, or a command line of Deck's own) in the source's terminal tab in
    /// place of what runs there: a new block beside the old ones, which are then closed, so the
    /// window keeps its id, label and place. On the fugue-server running the tab
    /// (`openAgentTerminal`). Nil when the tab cannot be re-purposed (unknown tab, or a host that
    /// is not connected).
    private func replaceProgramInTab(
        of source: DeckSwitchSource,
        launch: DeckAgentLaunch? = nil,
        command: [String]? = nil,
        cwd: String
    ) async -> (sessionID: String, windowID: String, blockID: String)? {
        guard !isDemoShowcase,
              let sessionID = source.sessionID,
              let windowID = source.windowID,
              let anchor = source.blockIDs.first else {
            return nil
        }
        let closing = source.blockIDs
        if case .fugueServer(let serverHostID)? = blockTransportByID[anchor] ?? sessionTransportByID[sessionID],
           let client = clients[serverHostID], client.isConnected {
            guard let created = try? await openAgentTerminal(
                hostID: serverHostID, client: client, target: .split(blockID: anchor, direction: "right"),
                launch: launch, command: command, cwd: launchDirectory(cwd, hostID: serverHostID), label: nil
            ), !created.blockID.isEmpty else {
                return nil
            }
            let newBlockID = created.blockID
            for oldID in closing where oldID != newBlockID {
                _ = try? await client.rpcRaw(method: "block.close", params: ["block_id": oldID])
            }
            return (sessionID, windowID, newBlockID)
        }
        return nil
    }

    /// The arguments an agent is started with from Deck (model, effort, Antigravity's
    /// orchestrator, launch permissions), and the orchestrator setting they use.
    private func cliLaunch(
        agent: DeckAgentPreset,
        modelID: String?,
        effort: String?,
        antigravityOrchestrator: DeckAntigravityOrchestratorConfig?,
        isLocal: Bool,
        serviceTier: String? = nil,
        registered: DeckAgentCommandRef? = nil
    ) -> (launch: DeckAgentLaunch, agyOrchestrator: DeckAntigravityOrchestratorConfig?) {
        let agyCatalog = agent == .agy ? catalogModels(for: .agy, isLocal: isLocal) : []
        let agyOrchestrator: DeckAntigravityOrchestratorConfig? = (
            agent == .agy && registered == nil && DeckModelCatalog.isAntigravityOrchestratorModel(modelID)
        )
            ? DeckModelCatalog.reconcileAntigravityOrchestratorConfig(
                antigravityOrchestrator ?? antigravityOrchestratorConfig,
                catalog: agyCatalog
            )
            : nil
        var launch = DeckAgentLaunch.make(
            agent: agent,
            modelID: modelID,
            effort: effort,
            antigravityOrchestrator: agyOrchestrator,
            antigravityCatalog: agyCatalog,
            claudeMode: claudeLaunchPermissionMode,
            serviceTier: serviceTier
        )
        launch.registered = registered
        return (launch, agyOrchestrator)
    }

    /// Starts `agent` in the source's terminal tab in place of the agent that ran there
    /// (`replaceProgramInTab`), and makes the tab the new agent's: its earlier conversation goes to
    /// the carried record (`completeSwitch`), the row shows the new agent while its shell starts
    /// it, a log read for the tab before the new agent wrote its own is not taken for its
    /// conversation, and a tab name Deck gave it after the previous agent names the new one. Nil
    /// when the tab cannot be re-purposed.
    private func restartAgentInTab(
        of source: DeckSwitchSource,
        agent: DeckAgentPreset,
        launch: DeckAgentLaunch,
        cwd: String,
        firstPrompt: String?,
        alwaysSelect: Bool = false
    ) async -> (sessionID: String, windowID: String, blockID: String)? {
        let previousAgent = DeckAgentPreset.infer(fromAgentName: source.agentName)
        guard let tab = await replaceProgramInTab(of: source, launch: launch, cwd: cwd) else { return nil }
        launchedAgentWindows[tab.windowID] = DeckLaunchedAgentWindow(agentName: agent.shortName)
        freshConversationsByWindowID[tab.windowID] = DeckFreshConversation(firstPrompt: firstPrompt)
        let newKey = Self.threadKey(hostID: source.hostID, sessionID: tab.sessionID, windowID: tab.windowID)
        completeSwitch(source, newKey: newKey, nextAgentName: agent.shortName)
        // What was read for the tab is the previous agent's: until the new agent's is read, the
        // tab shows its empty conversation, not a copy kept from before (`leftTranscripts`).
        leftTranscripts.removeAll { $0.key == newKey }
        readAheadTranscripts.removeValue(forKey: newKey)
        if activeThreadKey == newKey {
            activeTranscript = Self.newConversation(of: agent)
        }
        if let previousAgent {
            await renameDefaultTabLabel(of: source, from: previousAgent, to: agent, cwd: cwd)
        }
        await refreshHostState(id: source.hostID)
        // A prompt just sent shows in the tab it went to (`alwaysSelect`); otherwise the user may
        // have moved on while the tab restarted, and only a tab still open stays selected.
        if alwaysSelect || activeThreadKey == source.threadKey || activeThreadKey == nil {
            selectThread(hostID: source.hostID, sessionID: tab.sessionID, windowID: tab.windowID)
        }
        return tab
    }

    /// The conversation of an agent just started in a tab, before anything was read for it: a
    /// log the agent has not written yet ("新的 ⟨agent⟩ 对话"), not the terminal screen.
    static func newConversation(of agent: DeckAgentPreset) -> DeckStructuredTranscript {
        DeckStructuredTranscript(agent_name: agent.shortName, activity: .idle, source: "track_a_new",
                                 source_path: "", approval: nil, turns: [], viewport_tail: "")
    }

    /// The name Deck gives a tab it starts `agent` in, in `cwd`.
    static func defaultTabLabel(agent: DeckAgentPreset, cwd: String) -> String {
        let dirName = URL(fileURLWithPath: cwd).lastPathComponent
        if dirName.isEmpty || dirName == "/" { return agent.shortName }
        return "\(agent.shortName) · \(dirName)"
    }

    /// A tab still called what Deck named it after the agent that ran there ("Claude · Effects")
    /// is named after the agent that runs there now; a name the user gave it stays.
    private func renameDefaultTabLabel(of source: DeckSwitchSource, from previous: DeckAgentPreset,
                                       to agent: DeckAgentPreset, cwd: String) async {
        guard previous != agent, let windowID = source.windowID,
              let window = hosts.first(where: { $0.id == source.hostID })?.allSessions
                  .flatMap(\.windows).first(where: { $0.fugueWindowID == windowID }) else { return }
        let label = window.label.trimmingCharacters(in: .whitespacesAndNewlines)
        let blockCwd = window.blocks.first?.cwd ?? ""
        let folders = Set([cwd, blockCwd].filter { !$0.isEmpty })
        let named = label == previous.shortName
            || folders.contains(where: { label == Self.defaultTabLabel(agent: previous, cwd: $0) })
        guard named else { return }
        let renamed = Self.defaultTabLabel(agent: agent, cwd: cwd.isEmpty ? blockCwd : cwd)
        if let sessionID = source.sessionID,
                  case .fugueServer(let serverHostID)? = sessionTransportByID[sessionID],
                  let client = clients[serverHostID], client.isConnected {
            _ = try? await client.rpcRaw(method: "window.rename", params: ["window_id": windowID, "label": renamed])
        }
    }

    public func connectAllInitialHosts() async {
        let selectionsAtLaunch = explicitSelections
        let hostIDs = hosts.map(\.id)
        await withTaskGroup(of: Void.self) { group in
            for hostID in hostIDs {
                group.addTask { @MainActor [weak self] in
                    await self?.connectHost(id: hostID)
                }
            }
        }
        if explicitSelections == selectionsAtLaunch, await restoreLastSelectedThread(unlessSelectedAfter: selectionsAtLaunch) {
            return
        }
        if !hasActiveThread && activeDraft == nil && selectedPendingTabID == nil {
            outer: for preferWorking in [true, false] {
                for host in hosts where host.isConnected {
                    for sess in host.sessions {
                        for win in sess.windows where win.hasActiveAgent {
                            let key = Self.threadKey(hostID: host.id, sessionID: sess.session_id, windowID: win.window_id)
                            if !preferWorking || threadActivityByKey[key] == .working {
                                selectThread(hostID: host.id, sessionID: sess.session_id, windowID: win.window_id)
                                break outer
                            }
                        }
                    }
                }
            }
        }
    }

    /// The thread selected when Deck last ran, selected again on launch if it is still there
    /// (its tab moved to another session included). Before, Deck reopened on the first working
    /// tab, or the first tab (QA 2026-12-07: another tab, not the tab last looked at).
    /// A Deck thread on its App-Server is waited for a moment: its server connects alongside.
    func restoreLastSelectedThread(unlessSelectedAfter selections: Int) async -> Bool {
        guard let key = rememberedThreadKey else { return false }
        if activeThreadKey == key { return true }
        func untouched() -> Bool { explicitSelections == selections }
        if key.hasPrefix("appserver::") {
            for attempt in 0..<20 {
                guard untouched() else { return false }
                if let thread = linkedAppServerThreadsForDeckSession.first(where: { $0.id == key }) {
                    selectAppServerThread(provider: thread.provider, threadID: thread.threadID)
                    return true
                }
                if attempt < 19 { try? await Task.sleep(nanoseconds: 150_000_000) }
            }
            return false
        }
        guard untouched(), let host = hosts.first(where: \.isConnected),
              let found = rememberedWindow(in: host) ?? hosts.lazy.filter(\.isConnected).compactMap({ self.rememberedWindow(in: $0) }).first
        else { return false }
        selectThread(hostID: found.hostID, sessionID: found.sessionID, windowID: found.windowID)
        return true
    }

    var rememberedThreadKey: String? {
        guard let key = selectionDefaults?.string(forKey: Self.lastSelectedThreadKey), !key.isEmpty else { return nil }
        return key
    }

    /// The remembered terminal tab, if `host` lists it (in its session, or another one it moved to).
    func rememberedWindow(in host: DeckHostRuntime) -> (hostID: String, sessionID: String, windowID: String)? {
        guard let key = rememberedThreadKey, !key.hasPrefix("appserver::") else { return nil }
        let parts = key.components(separatedBy: "::")
        guard parts.count == 3, parts[0] == host.id else { return nil }
        let session = host.sessions.first { $0.session_id == parts[1] && $0.windows.contains { $0.window_id == parts[2] } }
            ?? host.sessions.first { $0.windows.contains { $0.window_id == parts[2] } }
        return session.map { (host.id, $0.session_id, parts[2]) }
    }

    func rememberSelectedThread(_ key: String) {
        guard selectionDefaults?.string(forKey: Self.lastSelectedThreadKey) != key else { return }
        selectionDefaults?.set(key, forKey: Self.lastSelectedThreadKey)
    }

    /// Drops `hostID`'s server connection.
    func dropClient(hostID: String) {
        clients.removeValue(forKey: hostID)?.disconnect()
    }

    /// Forgets which sessions, tabs and terminals `hostID` ran (a host that was removed).
    func purgeTransports(hostID: String) {
        let gone = DeckTerminalTransport.fugueServer(hostID: hostID)
        sessionTransportByID = sessionTransportByID.filter { $0.value != gone }
        windowTransportByID = windowTransportByID.filter { $0.value != gone }
        blockTransportByID = blockTransportByID.filter { $0.value != gone }
        directServerFeatures.removeValue(forKey: hostID)
        hostFoldersFetchedAt.removeValue(forKey: hostID)
    }

    func replacePinnedThreadKeys(_ keys: Set<String>) {
        pinnedThreadKeys = keys
        if !isDemoShowcase, localControlDirectory == nil {
            UserDefaults.standard.set(Array(keys), forKey: pinnedThreadsKey)
        }
    }

    /// This Mac's fugue-server socket when a test gives its own directory (`localControlDirectory`).
    var localServerSocketOverride: String? {
        localControlDirectory.map { ($0 as NSString).appendingPathComponent("server.sock") }
    }

    /// - Parameter retrying: a retry of a remote host that failed or dropped, which keeps showing
    ///   why (no "正在连接…" every minute while it waits for the host).
    public func connectHost(id: String, retrying: Bool = false) async {
        guard !isDemoShowcase else { return }
        guard let idx = hosts.firstIndex(where: { $0.id == id }) else { return }
        let isThisMac = id == DeckHostConfig.localMac.id
        cancelHostRetryTimer(id: id)
        hostRetries[id]?.lastAttempt = Date()
        let generation = (hostConnectGenerations[id] ?? 0) + 1
        hostConnectGenerations[id] = generation
        if !retrying {
            if !hosts[idx].isConnecting { hosts[idx].isConnecting = true }
            if hosts[idx].errorMessage != nil { hosts[idx].errorMessage = nil }
        }

        clients.removeValue(forKey: id)?.disconnect()
        let client = DeckServerClient(host: hosts[idx].config, localSocketPath: isThisMac ? localServerSocketOverride : nil)
        client.onActivityChange = { [weak self] change in
            Task { @MainActor [weak self] in
                self?.applyActivityChanges([change])
            }
        }
        client.onQuotaChange = { [weak self] change in
            Task { @MainActor [weak self] in
                self?.applyAgentQuotaChange(hostID: id, change: change)
            }
        }
        client.onAppServerChange = { [weak self] blockID, attached in
            guard isThisMac else { return }
            Task { @MainActor [weak self] in
                if self?.hostedAppServerAttachedByBlockID[blockID] != attached {
                    self?.hostedAppServerAttachedByBlockID[blockID] = attached
                }
            }
        }
        client.onSettingsChange = { [weak self] area in
            guard area == "agent_commands" else { return }
            Task { @MainActor [weak self] in await self?.refreshAgentCommands(hostID: id) }
        }
        client.onEvent = { [weak self] name in
            guard isThisMac else { return }
            if name == "remote_hosts.changed" {
                Task { @MainActor [weak self] in
                    await self?.reloadRemoteHostRegistry()
                }
            } else if name == "app_server.status_changed" {
                Task { @MainActor [weak self] in
                    await self?.refreshHostedAppServerStatus()
                }
            }
        }
        // The client keeps the host's state from its events: a refresh follows only an event that
        // changed what it lists (`DeckServerStateMirror`).
        client.onStateChange = { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.scheduleHostEventRefresh(id: id)
            }
        }
        client.onPeerRequest = { [weak self] requestID, request in
            nonisolated(unsafe) let request = request
            Task { @MainActor [weak self] in
                self?.answerPeerRequest(hostID: id, id: requestID, request: request)
            }
        }
        client.onServerStopping = { [weak self] keepsTerminals in
            guard isThisMac, keepsTerminals else { return }
            Task { @MainActor [weak self] in self?.localServerIsRestartingKeepingTerminals() }
        }
        client.onHolderRestarted = { [weak self] blockID, respawned in
            Task { @MainActor [weak self] in await self?.holderRestarted(hostID: id, blockID: blockID, respawned: respawned) }
        }
        client.onDisconnect = { [weak self, weak client] in
            Task { @MainActor [weak self] in
                // A client this host no longer uses (replaced by a newer connect) says nothing.
                guard let self, let client, self.clients[id] === client,
                      let i = self.hosts.firstIndex(where: { $0.id == id }) else { return }
                self.hosts[i].isConnected = false
                if isThisMac, self.localServerRestartKeepsTabs {
                    // The terminals go on in the next server: connecting again, not an error.
                    self.hosts[i].isConnecting = true
                    self.hosts[i].errorMessage = nil
                    self.reconnectLocalServerAfterRestart()
                    return
                }
                self.hosts[i].errorMessage = "连接已断开"
                self.hostDropped(id: id)
            }
        }

        do {
            try await client.connect()
            guard hostConnectGenerations[id] == generation, hosts.contains(where: { $0.id == id }) else {
                // Overtaken by a later connect (or the host was removed): that one decides.
                client.disconnect()
                return
            }
            clients[id] = client
            hostConnected(id: id)
            await noteDirectServerFeatures(hostID: id, client: client)
            if isThisMac && thisMacHostsAppServer {
                await refreshHostedAppServerStatus(client: client)
            }
            startAgentDiscovery(hostID: id)
            startAgentQuotaSync(hostID: id)
            if client.host.allowPeerControl, !client.host.isLocal {
                do {
                    try await client.registerPeer(name: DeckPeerBridge.peerName)
                } catch {
                    // An older fugue-server without peers: the host still works, only not this.
                    showToast("\(client.host.name) 的 fugue-server 版本较旧，暂不能控制本 Mac：\(error.localizedDescription)")
                }
            }
            if let i = hosts.firstIndex(where: { $0.id == id }) {
                hosts[i].isConnected = true
                hosts[i].isConnecting = false
                hosts[i].errorMessage = nil
            }
            // The next server answers: what it lists is the truth again.
            if isThisMac {
                localServerRestartKeepsTabsUntil = nil
                onLocalServerConnected?()
            }
            await refreshHostState(id: id)
            if isThisMac { await adoptRemoteHosts(localServer: client) }
        } catch {
            client.disconnect()
            guard hostConnectGenerations[id] == generation else { return }
            if let i = hosts.firstIndex(where: { $0.id == id }) {
                hosts[i].isConnected = false
                // While this Mac's server restarts keeping its terminals, Fugue Agents is still
                // connecting (`reconnectLocalServerAfterRestart` tries again), not failing.
                let restarting = isThisMac && localServerRestartKeepsTabs
                hosts[i].isConnecting = restarting
                let message = restarting ? nil : error.localizedDescription
                if hosts[i].errorMessage != message {
                    hosts[i].errorMessage = message
                }
            }
            if !isThisMac { retryHostLater(id: id) }
            // Deck's own entries for this Mac (drafts, App-Server threads) are still listed.
            if isThisMac {
                await refreshHostState(id: id)
                startAgentDiscovery(hostID: id)
                await adoptRemoteHosts(localServer: nil)
            }
        }
    }

    /// Coalesces bursts of server events (`block.meta_changed`, `window.created`, …)
    /// into at most one host refresh per 120ms window instead of triggering an overlapping stampede.
    private func scheduleHostEventRefresh(id: String) {
        hostEventDebounceTasks[id]?.cancel()
        hostEventDebounceTasks[id] = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard let self, !Task.isCancelled else { return }
            self.hostEventDebounceTasks.removeValue(forKey: id)
            // A refresh asked for whole while another ran is taken whole.
            let whole = self.hostRefreshNeedsWholeState.remove(id) != nil
            await self.refreshHostState(id: id, wholeState: whole)
        }
    }

    /// - Parameter wholeState: take the host's whole `server.state` (after Deck changed something
    ///   itself, on connect, when a caller asks); false for the periodic refresh and the one that
    ///   follows the server's events, which use the state the client keeps from those events.
    public func refreshHostState(id: String, wholeState: Bool = true) async {
        guard !isDemoShowcase else { return }
        if hostRefreshInFlight.contains(id) {
            hostRefreshNeedsFollowUp.insert(id)
            if wholeState { hostRefreshNeedsWholeState.insert(id) }
            return
        }
        hostRefreshInFlight.insert(id)
        // Rows of tabs this refresh does not list again are forgotten after it.
        let memoPass = rowMemo.beginPass()
        defer {
            rowMemo.sweep(host: id, since: memoPass)
            hostRefreshInFlight.remove(id)
            if hostRefreshNeedsFollowUp.remove(id) != nil {
                scheduleHostEventRefresh(id: id)
            }
        }

        if id == DeckHostConfig.localMac.id {
            await refreshLocalHostMergedState(wholeState: wholeState)
            return
        }

        guard let client = clients[id], client.isConnected else { return }
        do {
            // Sessions keep the order the server keeps (the Terminal app's order too).
            let sortedSessions = try await client.currentSessions(whole: wholeState)
            // Written only when one of them names another transport (a copy of each dictionary
            // per refresh was most of what an unchanged listing cost).
            let transport = DeckTerminalTransport.fugueServer(hostID: id)
            let transportsDiffer = !rowMemo.isOn || sortedSessions.contains { sess in
                sessionTransportByID[sess.session_id] != transport || sess.windows.contains { win in
                    windowTransportByID[win.window_id] != transport || win.blocks.contains { blockTransportByID[$0.block_id] != transport }
                }
            }
            if transportsDiffer {
                var nextSessionTransports = sessionTransportByID
                var nextWindowTransports = windowTransportByID
                var nextBlockTransports = blockTransportByID
                for sess in sortedSessions {
                    nextSessionTransports[sess.session_id] = transport
                    for win in sess.windows {
                        nextWindowTransports[win.window_id] = transport
                        for blk in win.blocks {
                            nextBlockTransports[blk.block_id] = transport
                        }
                    }
                }
                setIfChanged(\.sessionTransportByID, nextSessionTransports)
                setIfChanged(\.windowTransportByID, nextWindowTransports)
                setIfChanged(\.blockTransportByID, nextBlockTransports)
            }
            let filtered = visibleSessions(from: sortedSessions, hostID: id)
            if let idx = hosts.firstIndex(where: { $0.id == id }) {
                var next = hosts[idx]
                next.allSessions = sortedSessions
                next.sessions = filtered
                if hosts[idx] != next {
                    hosts[idx] = next
                }
            }
            // In this same update, a new tab whose window is now listed gives way to it.
            completePendingHandovers()
            updateActivityMetadata(forHostID: id, sessions: hosts.first(where: { $0.id == id })?.sessions ?? filtered)
            if !isActiveThreadAppServer && (id == selectedHostID || selectedBlock == nil) {
                syncSelectionFallback()
                await refreshActiveBlockDetails(background: true)
            }
        } catch is DeckRPCTimeout {
            // No reply in time: the host's tabs stay as they are until the next refresh.
        } catch {
            if let idx = hosts.firstIndex(where: { $0.id == id }),
               hosts[idx].errorMessage != error.localizedDescription {
                hosts[idx].errorMessage = error.localizedDescription
            }
        }
    }

    /// This Mac's host: its terminals as its fugue-server lists them (order, labels, statuses,
    /// seen state, activity, program names, and the agent metadata of contract C1 when the server
    /// has it), the same whether the Fugue Terminal app runs or not.
    private func refreshLocalHostMergedState(wholeState: Bool) async {
        let localID = DeckHostConfig.localMac.id
        let server = localServer
        if server == nil { reconnectLocalServerSoon() }
        // The server restarts keeping its terminals: the tabs stay as listed until the next one
        // answers with the same ids.
        if server == nil, localServerRestartKeepsTabs { return }

        var serverSessions: [DeckSessionSnapshot]?
        if let server {
            do {
                serverSessions = try await server.currentSessions(whole: wholeState)
            } catch {
                // The server is there but its state did not come (no reply in time): the tabs stay
                // listed as they are, and the next refresh asks again. Listing none would empty
                // the sidebar until then.
                if server.isConnected || localServerRestartKeepsTabs { return }
                serverSessions = nil
            }
            if let on = await server.webShellEnabled() { webShellOnByHost[localID] = on }
        }
        if let features = directServerFeatures[localID], var listed = serverSessions {
            // Each tab with the server's features on its terminals: the copy made last time when
            // the tab is the same (so an unchanged tab keeps its storage, and its row in
            // `DeckRowMemo` is found without comparing every terminal).
            let last = featuredLocalTabs
            var next: [String: (input: DeckWindowSnapshot, output: DeckWindowSnapshot)] = [:]
            next.reserveCapacity(last.tabs.count)
            for s in listed.indices {
                if listed[s].server_features != features { listed[s].server_features = features }
                for w in listed[s].windows.indices {
                    let input = listed[s].windows[w]
                    if rowMemo.isOn, last.features == features, let kept = last.tabs[input.window_id], DeckRowMemo.same(kept.input, input) {
                        listed[s].windows[w] = kept.output
                    } else {
                        for b in listed[s].windows[w].blocks.indices where listed[s].windows[w].blocks[b].server_features != features {
                            listed[s].windows[w].blocks[b].server_features = features
                        }
                    }
                    next[input.window_id] = (input, listed[s].windows[w])
                }
            }
            featuredLocalTabs = (features, next)
            serverSessions = listed
        }
        let thisMacSessions = serverSessions ?? []

        // Links saved while the Terminal app listed this Mac's tabs name the app's socket; the
        // tabs keep their ids on this Mac's server.
        if serverSessions != nil {
            adoptAppLinksToThisMacServer(listed: thisMacSessions)
        }

        let links = linkedTerminalByAppServerKey.compactMap { key, link -> (key: String, provider: DeckAppServerProvider, blockID: String)? in
            appServerRuntimes.flatMap(\.threads).first(where: { $0.id == key }).map { (key, $0.provider, link.blockID) }
        }
        let savedLinks = linkedTerminalByAppServerKey
        let seenLive = linkedTabsSeenLive
        let resolveThread = terminalThreadResolver
        let serverAnswered = serverSessions != nil

        // The terminals running Codex or TRAE, from each tab's row (`DeckRowMemo`).
        let memo = rowMemo
        let codexBlocks = thisMacSessions.flatMap { sess in sess.windows.flatMap { memo.row($0, host: localID).codexBlocks } }
        let localFetch: (
            codexHints: [String: String],
            linkedThreads: [String: DeckLinkedTerminalThread],
            staleLinks: Set<String>,
            runningThreads: [String: String]
        ) = await Task.detached(priority: .utility) {
            var hints: [String: String] = [:]
            for blk in codexBlocks {
                if let h = DeckLocalTrackAReader.locateAgentSessionHint(block: blk) {
                    hints[blk.block_id] = h.sessionID
                }
            }
            var linkedThreads: [String: DeckLinkedTerminalThread] = [:]
            if !links.isEmpty {
                let blocks = Dictionary(
                    thisMacSessions.flatMap(\.windows).flatMap(\.blocks).map { ($0.block_id, $0) },
                    uniquingKeysWith: { first, _ in first }
                )
                linkedThreads = Self.linkedTerminalThreads(links.compactMap { link in
                    blocks[link.blockID].map { (link.key, link.provider, $0) }
                })
            }
            // Links left from before a restart: which thread each Codex / TRAE tab runs, read
            // only while some link has lost its tab.
            let listing = serverAnswered
                ? [DeckLinkListing(socketPath: deckThisMacServerLinkSocket, appPID: 0, sessions: thisMacSessions)]
                : []
            let stale = Self.linksToRelink(
                savedLinks, liveSockets: serverAnswered ? [deckThisMacServerLinkSocket] : [], listing: listing, seenLive: seenLive
            )
            let running = stale.isEmpty ? [:] : Self.runningAppServerThreads(
                in: listing, providers: Set(stale.compactMap { Self.appServerThread(fromKey: $0)?.provider }),
                hints: hints, resolve: resolveThread
            )
            return (hints, linkedThreads, stale, running)
        }.value

        var mergedSessions: [DeckSessionSnapshot] = []
        var seenSessionIDs = Set<String>()
        for sess in thisMacSessions where seenSessionIDs.insert(sess.session_id).inserted {
            mergedSessions.append(sess)
        }

        // The transports this Mac's listing gives, rebuilt only when the listing's ids or the
        // transports changed since they were last written: the same ones would come out.
        let nextBlockTransports: [String: DeckTerminalTransport]
        if rowMemo.isOn, let last = lastLocalTransports, Self.sameIDs(last.listing, mergedSessions),
           last.session == sessionTransportByID, last.window == windowTransportByID, last.block == blockTransportByID {
            nextBlockTransports = blockTransportByID
        } else {
            var nextSessionTransports: [String: DeckTerminalTransport] = [:]
            var nextWindowTransports: [String: DeckTerminalTransport] = [:]
            var nextBlocks: [String: DeckTerminalTransport] = [:]

            let serverTransport = DeckTerminalTransport.fugueServer(hostID: localID)
            for sess in mergedSessions {
                nextSessionTransports[sess.session_id] = serverTransport
                for win in sess.windows {
                    nextWindowTransports[win.window_id] = serverTransport
                    for blk in win.blocks { nextBlocks[blk.block_id] = serverTransport }
                }
            }

            // Preserve non-local transports while refreshing local ones cleanly
            for (sid, t) in sessionTransportByID where nextSessionTransports[sid] == nil {
                if case .fugueServer(let hid) = t, hid != localID {
                    nextSessionTransports[sid] = t
                }
            }
            for (wid, t) in windowTransportByID where nextWindowTransports[wid] == nil {
                if case .fugueServer(let hid) = t, hid != localID {
                    nextWindowTransports[wid] = t
                }
            }
            for (bid, t) in blockTransportByID where nextBlocks[bid] == nil {
                if case .fugueServer(let hid) = t, hid != localID {
                    nextBlocks[bid] = t
                }
            }

            setIfChanged(\.sessionTransportByID, nextSessionTransports)
            setIfChanged(\.windowTransportByID, nextWindowTransports)
            setIfChanged(\.blockTransportByID, nextBlocks)
            lastLocalTransports = (mergedSessions, sessionTransportByID, windowTransportByID, blockTransportByID)
            nextBlockTransports = nextBlocks
        }

        // The thread each Codex / TRAE terminal runs: a new dictionary only when a hint is new or
        // a terminal went away.
        let current = appServerThreadIDByTerminalBlockID
        let threadIDsChange = !rowMemo.isOn || localFetch.codexHints.contains { current[$0.key] != $0.value }
            || current.keys.contains { nextBlockTransports[$0] == nil }
        if threadIDsChange {
            var nextThreadIDByBlock = current
            for (bid, tid) in localFetch.codexHints {
                nextThreadIDByBlock[bid] = tid
            }
            nextThreadIDByBlock = nextThreadIDByBlock.filter { nextBlockTransports[$0.key] != nil }
            setIfChanged(\.appServerThreadIDByTerminalBlockID, nextThreadIDByBlock)
        }

        // A link left from before a restart moves to the tab now running its thread; with none
        // once this Mac's server has answered, a link to a tab that is gone ends.
        let listing = serverAnswered
            ? [DeckLinkListing(socketPath: deckThisMacServerLinkSocket, appPID: 0, sessions: thisMacSessions)]
            : []
        let relink = Self.relinkedTerminalLinks(
            linkedTerminalByAppServerKey,
            stale: localFetch.staleLinks.filter { linkedTerminalByAppServerKey[$0] == savedLinks[$0] },
            listing: listing,
            runningThreadByBlock: localFetch.runningThreads,
            listingComplete: serverAnswered
        )
        // Prune linked companion tabs only when this Mac's server reported its full state.
        var blockIDsBySocket: [String: Set<String>] = [:]
        var windowsBySocket: [String: [String: DeckWindowSnapshot]] = [:]
        if serverAnswered && !relink.links.isEmpty {
            let windows = thisMacSessions.flatMap(\.windows)
            blockIDsBySocket[deckThisMacServerLinkSocket] = Set(windows.flatMap(\.blocks).map(\.block_id))
            windowsBySocket[deckThisMacServerLinkSocket] = Dictionary(windows.map { ($0.window_id, $0) }, uniquingKeysWith: { first, _ in first })
        }
        let (nextLinks, endedKeys) = Self.prunedTerminalLinks(
            relink.links, blocksBySocket: blockIDsBySocket, windowsBySocket: windowsBySocket
        )
        for (appKey, link) in nextLinks where blockIDsBySocket[link.socketPath]?.contains(link.blockID) == true {
            linkedTabsSeenLive.insert(appKey)
        }
        if nextLinks != linkedTerminalByAppServerKey {
            linkedTerminalByAppServerKey = nextLinks
            persistLinkedTerminalTabs()
        }
        // A Deck thread whose terminal tab was closed (its session killed) goes with it. Before, it
        // stayed listed on its own under "Deck", a session with no terminal behind it (QA
        // 2026-12-07: the Codex thread of an agent switch outlived its killed session). A tab
        // never listed yet (being opened) is not ended: its link is only dropped, as before.
        let ended = endedKeys.intersection(linkedTabsSeenLive).union(relink.dropped)
        if !ended.isEmpty {
            linkedTabsSeenLive.subtract(ended)
            deckOwnedAppServerKeys.subtract(ended)
            if let selected = selectedAppServerThreadKey, ended.contains(selected) {
                selectedAppServerThreadKey = nil
                activeTranscript = nil
            }
        }
        for (key, shown) in localFetch.linkedThreads.sorted(by: { $0.key < $1.key }) {
            followLinkedTerminal(from: key, to: shown)
        }
        if let key = selectedAppServerThreadKey, appServerThreadsAwaitingFirstTurn.contains(key),
           let thread = selectedAppServerThread {
            Task { await loadOrResumeAppServerThread(provider: thread.provider, threadID: thread.threadID) }
        }

        // Sessions keep the order this Mac's server keeps (the Terminal app's order too).
        let filtered = visibleSessions(from: mergedSessions, hostID: localID)
        if let idx = hosts.firstIndex(where: { $0.id == localID }) {
            var next = hosts[idx]
            next.isConnected = server != nil && server?.isConnected == true
            next.isConnecting = false
            next.allSessions = mergedSessions
            next.sessions = filtered
            if next.isConnected {
                next.errorMessage = nil
            } else if next.errorMessage == nil {
                next.errorMessage = "未连接到本机 fugue-server"
            }
            if hosts[idx] != next {
                hosts[idx] = next
            }
        }
        // In this same update, a new session or tab whose replacement is now listed gives way to it.
        completePendingHandovers()

        updateActivityMetadata(forHostID: localID, sessions: hosts.first(where: { $0.id == localID })?.sessions ?? filtered)
        readAheadSidebarConversations()
        if !isActiveThreadAppServer && (localID == selectedHostID || selectedBlock == nil) {
            syncSelectionFallback()
            await refreshActiveBlockDetails(background: true)
        }
    }

    /// Links that name a Terminal app's socket (saved before this Mac's terminals came from its
    /// server) whose tab this Mac's server lists: they name the server from now on.
    private func adoptAppLinksToThisMacServer(listed sessions: [DeckSessionSnapshot]) {
        guard !linkedTerminalByAppServerKey.isEmpty else { return }
        let windows = Set(sessions.flatMap(\.windows).map(\.window_id))
        let blocks = Set(sessions.flatMap(\.windows).flatMap(\.blocks).map(\.block_id))
        var next = linkedTerminalByAppServerKey
        for (key, link) in next where link.socketPath != deckThisMacServerLinkSocket
            && (blocks.contains(link.blockID) || windows.contains(link.windowID)) {
            next[key]?.socketPath = deckThisMacServerLinkSocket
            next[key]?.appPID = 0
        }
        if next != linkedTerminalByAppServerKey {
            linkedTerminalByAppServerKey = next
            persistLinkedTerminalTabs()
        }
    }

    /// This Mac's server went away (restarted, or not started yet): connect again, at most every
    /// few seconds.
    private func reconnectLocalServerSoon() {
        let localID = DeckHostConfig.localMac.id
        // A test's store (own directory) connects when the test says so.
        guard !isDemoShowcase, localControlDirectory == nil, hosts.first(where: { $0.id == localID })?.isConnecting != true,
              Date().timeIntervalSince(lastLocalServerReconnect) > 5 else { return }
        lastLocalServerReconnect = Date()
        Task { [weak self] in await self?.connectHost(id: localID) }
    }

    /// This Mac's server was restarted (to update it): connect to the new one at once instead of
    /// at the next refresh that finds the connection gone.
    func reconnectLocalServerNow() async {
        guard !isDemoShowcase else { return }
        lastLocalServerReconnect = Date()
        await connectHost(id: DeckHostConfig.localMac.id)
    }

    private func updateActivityMetadata(forHostID hostID: String, sessions: [DeckSessionSnapshot]) {
        var nextActivity = threadActivityByKey
        var nextWorkingSince = workingSinceByThread
        var nextUnread = unreadCompletedThreads
        var nextServer = serverActivityByKey
        let activeKey = activeThreadKey
        indexServerActivityRows(hostID: hostID, sessions: sessions)
        var seenToMark: [String] = []
        let memo = rowMemo
        for sess in sessions {
            for win in sess.windows {
                let (tab, key) = memo.keyed(win, host: hostID, sessionID: sess.session_id)
                // A server that publishes activity decides the row (server-state design 4.2).
                if let row = serverActivityRows[key], let activity = takeServerActivity(row: row, listed: win) {
                    let shown = activityAfterSentPrompt(activity.deckState, threadKey: key,
                                                        transcript: key == activeKey ? activeTranscript : nil)
                    nextActivity[key] = shown
                    nextServer[key] = activity
                    if shown == .working {
                        nextWorkingSince[key] = activity.phase == .working ? activity.since : (nextWorkingSince[key] ?? Date())
                    } else {
                        nextWorkingSince.removeValue(forKey: key)
                    }
                    if row.isUnread(activity) { nextUnread.insert(key) } else { nextUnread.remove(key) }
                    if key == activeKey { seenToMark.append(key) }
                    continue
                }
                nextServer.removeValue(forKey: key)
                let blk = tab.agentOrFocusedBlock
                let newActivity = activityAfterSentPrompt(inferredActivity(from: blk), threadKey: key,
                                                          transcript: key == activeKey ? activeTranscript : nil)
                let oldActivity = nextActivity[key]

                if newActivity == .working {
                    if nextWorkingSince[key] == nil {
                        nextWorkingSince[key] = Date()
                    }
                } else {
                    nextWorkingSince.removeValue(forKey: key)
                    if oldActivity == .working && key != activeKey {
                        nextUnread.insert(key)
                    }
                }
                nextActivity[key] = newActivity
                // fugue-server keeps whether a reply was shown on any client (a Fugue tab on
                // screen, the mobile page): the mark follows it. A reply read here a moment ago
                // stays read while the server catches up.
                if let blk, let marked = markedSeenReports[blk.block_id], marked != Self.shownRepliesKey(blk) {
                    markedSeenReports.removeValue(forKey: blk.block_id) // a new turn since
                }
                if let blk, let seen = blk.attentionReportsSeen {
                    if seen || markedSeenReports[blk.block_id] != nil {
                        nextUnread.remove(key)
                    } else if key != activeKey {
                        nextUnread.insert(key)
                    }
                }
            }
        }
        setIfChanged(\.serverActivityByKey, nextServer)
        refreshServerTodos(hostID: hostID, sessions: sessions)
        setIfChanged(\.threadActivityByKey, nextActivity)
        setIfChanged(\.workingSinceByThread, nextWorkingSince)
        setIfChanged(\.unreadCompletedThreads, nextUnread)
        for key in seenToMark { markServerActivitySeenIfShown(key: key) }
    }

    private func inferredActivity(from block: DeckBlockSnapshot?) -> DeckActivityState {
        guard let block else { return .idle }
        return block.statusActivity ?? .idle
    }

    func syncSelectionFallback() {
        guard activeDraft == nil, selectedPendingTabID == nil, selectedAppServerThreadKey == nil else { return }
        // A window Deck just started an agent in, which Fugue has not listed yet: it is coming.
        if let windowID = selectedWindowID, launchedAgentWindows[windowID] != nil,
           selectedHost?.allSessions.contains(where: { $0.windows.contains { $0.fugueWindowID == windowID } }) != true {
            return
        }
        if let host = selectedHost, host.sessions.allSatisfy({ $0.windows.isEmpty }),
           let fallbackHost = hosts.first(where: { $0.isConnected && $0.sessions.contains(where: { !$0.windows.isEmpty }) }) {
            selectedHostID = fallbackHost.id
            selectedSessionID = nil
            selectedWindowID = nil
        }
        guard let host = selectedHost else { return }
        if selectedSessionID == nil, let remembered = rememberedWindow(in: host) {
            // Nothing selected yet (Deck just opened): the tab selected when Deck last ran.
            setIfChanged(\.selectedSessionID, remembered.sessionID)
            setIfChanged(\.selectedWindowID, remembered.windowID)
        } else if selectedSessionID == nil
            || !host.sessions.contains(where: { $0.session_id == selectedSessionID && !$0.windows.isEmpty }) {
            setIfChanged(\.selectedSessionID, host.sessions.first(where: { !$0.windows.isEmpty })?.session_id)
        }
        if let sess = selectedSession {
            if selectedWindowID == nil || !sess.windows.contains(where: { $0.window_id == selectedWindowID }) {
                setIfChanged(\.selectedWindowID, sess.active_window_id ?? sess.windows.first?.window_id)
            }
        } else {
            // Runs on every refresh while nothing is selected; write only what actually changes.
            setIfChanged(\.selectedWindowID, nil)
            setIfChanged(\.activeTranscript, nil)
            setIfChanged(\.activeRawTerminal, "")
            setIfChanged(\.activeRawTerminalANSI, "")
            setIfChanged(\.activeGitStatus, .empty)
            setIfChanged(\.selectedDiffFile, nil)
            setIfChanged(\.workspaceListing, .empty)
        }
        subscribeToSelectedBlock()
    }

    // MARK: - Fugue Thread Selection & Streaming

    public func selectThread(hostID: String, sessionID: String, windowID: String) {
        rememberLeftTranscript()
        activeDraft = nil
        selectedPendingTabID = nil
        pendingAgentSwitch = nil
        modelPickerOpen = false
        selectedAppServerThreadKey = nil
        selectedHostID = hostID
        selectedSessionID = sessionID
        selectedWindowID = windowID
        let key = Self.threadKey(hostID: hostID, sessionID: sessionID, windowID: windowID)
        unreadCompletedThreads.remove(key)
        // Shown: the server counts the reply seen for every client.
        markServerActivitySeenIfShown(key: key)
        selectedDiffFile = nil
        inspectorFilterText = ""
        rememberSelectedThread(key)
        explicitSelections &+= 1

        if isDemoShowcase {
            activeTranscript = demoTranscripts[key]
            if let transcript = activeTranscript {
                threadActivityByKey[key] = transcript.activity
                if transcript.activity == .working && workingSinceByThread[key] == nil {
                    workingSinceByThread[key] = Date().addingTimeInterval(-38)
                }
            }
            activeGitStatus = demoGitStatuses[key] ?? .empty
            activeRawTerminalANSI = demoRawTerminals[key] ?? ""
            activeRawTerminal = DeckTranscriptFallback.stripANSI(activeRawTerminalANSI)
            workspaceListing = demoListings[key]?[""] ?? .empty
            workspaceError = nil
            return
        }

        activeRawTerminal = ""
        activeRawTerminalANSI = ""
        // Until the refresh below reads it afresh, the conversation and recent git diff as last
        // seen, or the end of its log read ahead.
        activeTranscript = transcriptOnOpening(key)
        let targetCwd = selectedBlock?.cwd ?? ""
        if !targetCwd.isEmpty, let reading = gitSnapshotByCwd[targetCwd]?.reading {
            show(reading)
        } else {
            activeGitStatus = .empty
        }
        if workspaceListing.root != targetCwd {
            workspaceListing = .empty
        }
        workspaceError = nil
        subscribeToSelectedBlock()
        if autoFetchAgentCatalog { Task { await refreshCodexThreadCatalog() } }
        Task {
            await refreshActiveBlockDetails()
        }
    }

    /// A conversation read for the selected window, without another conversation's turns while
    /// the window's agent is new (`DeckFreshConversation`).
    func screenedFreshConversation(_ read: DeckStructuredTranscript) -> DeckStructuredTranscript {
        var read = read
        if read.interstitial?.kind == .folderTrust, let blockID = selectedBlock?.block_id, trustingFolder.contains(blockID) {
            read.interstitial = nil
            read.activity = .working
        }
        guard let windowID = selectedWindow?.fugueWindowID, freshConversationsByWindowID[windowID] != nil else { return read }
        var fresh = freshConversationsByWindowID[windowID]
        let screened = DeckFreshConversation.screened(read, fresh: &fresh)
        freshConversationsByWindowID[windowID] = fresh
        return screened
    }

    /// The conversation as read again, with the turns shown before that have since left the
    /// reader's window (it reads the end of the agent's log, a few MB). Losing turns from the
    /// top of an open conversation left the lazy stack's viewport over rows it never built: a
    /// blank conversation until the tab was switched (a session with large tool output read only
    /// its last 7 turns, and each new one dropped the oldest).
    static let maxKeptTurns = 400

    ///
    /// A window that starts inside a turn reads only its end (`isTruncatedHeadTurn`): when the
    /// conversation shows that turn already, read whole or as it was, the shown one stays, and
    /// the turns are matched from the next one. Not when the read goes back further than what is
    /// shown (the end of the log, read ahead, inside the same long turn): it has all of that.
    ///
    /// Turns the reader asked for (加载更早的记录, `earlier_loaded`) are all kept; otherwise at
    /// most `maxKeptTurns`. `earlier_offset` follows the first turn kept.
    static func keepingEarlierTurns(_ read: DeckStructuredTranscript, shown: DeckStructuredTranscript?) -> DeckStructuredTranscript {
        var fresh = read.turns[...]
        if fresh.count > 1, let head = fresh.first, DeckLocalTrackAReader.isTruncatedHeadTurn(head.id) {
            fresh = fresh.dropFirst()
        }
        guard let shown, let firstShown = shown.turns.first, let first = fresh.first,
              shown.source == read.source, shown.source_path == read.source_path,
              (read.turns.first?.logOffset).flatMap({ r in firstShown.logOffset.map { r < $0 } }) != true,
              let overlap = shown.turns.firstIndex(where: { $0.id == first.id }), overlap > 0 else {
            return read
        }
        var merged = read
        let loaded = shown.earlier_loaded == true
        let kept = shown.turns[..<overlap].suffix(loaded ? overlap : max(0, maxKeptTurns - fresh.count))
        // A prompt shown in the agent's own live queue (Cursor's follow-ups) is the screen's,
        // re-read each time; an older reading of it is never kept.
        let earlier = kept.filter { !$0.id.hasPrefix(DeckPendingPrompt.terminalQueuedIDPrefix) }
        merged.turns = Array(earlier) + Array(fresh)
        merged.earlier_loaded = shown.earlier_loaded
        merged.earlier_offset = kept.count == overlap
            ? shown.earlier_offset
            : (merged.turns.first?.logOffset ?? read.earlier_offset)
        return merged
    }

    /// Whether the conversation shown has earlier turns in the agent's log that are not shown:
    /// "加载更早的记录" at its top. A summary from an older remote server says nothing of them.
    public var activeConversationHasEarlierTurns: Bool {
        guard activePendingTab == nil, let transcript = activeTranscript, transcript.earlier_offset != nil,
              transcript.source.hasPrefix("track_a"), !(transcript.source_path ?? "").isEmpty else { return false }
        return activeThreadIsLocal || clients[selectedHostID]?.isConnected == true
    }

    /// How a page of the shown conversation's earlier records is read: from the log on this Mac,
    /// or by the server of its host.
    private func earlierTurnsPage(source: String, path: String) -> (@Sendable (_ before: Int) async -> DeckParsedLog?)? {
        if activeThreadIsLocal {
            let loader = earlierTurnsLoader
            return { before in
                await Task.detached(priority: .userInitiated) { loader(source, path, before) }.value
            }
        }
        guard let client = clients[selectedHostID], let blockID = selectedBlock?.block_id else { return nil }
        return { before in try? await client.fetchEarlierTurns(blockID: blockID, before: before) }
    }

    /// Reads the part of the agent's log before the turns shown, about as much as the reader
    /// reads at its end, and puts its turns above them. Again and again reaches the
    /// conversation's start, where `earlier_offset` is nil. The turns loaded stay through
    /// refreshes (`keepingEarlierTurns`); the refresh still reads only the log's end.
    public func loadEarlierTurns() async {
        guard !isLoadingEarlierTurns, activeConversationHasEarlierTurns,
              let shown = activeTranscript, let before = shown.earlier_offset, let path = shown.source_path else { return }
        let threadKey = activeThreadKey
        let source = shown.source
        guard let read = earlierTurnsPage(source: source, path: path) else { return }
        isLoadingEarlierTurns = true
        defer { isLoadingEarlierTurns = false }
        let page = await { () -> DeckParsedLog? in
            var from = before
            // A part with no turns in it (a subagent's records, a log's bookkeeping): the one
            // before it, a few times, so one click shows something.
            for _ in 0..<8 {
                guard var page = await read(from) else { return nil }
                // A read that does not go back (a single record longer than the reader reads) ends it.
                if let next = page.earlierOffset, next >= from { page.earlierOffset = nil }
                guard page.turns.isEmpty, let next = page.earlierOffset else { return page }
                from = next
            }
            return DeckParsedLog(turns: [], earlierOffset: from)
        }()
        guard let page, activeThreadKey == threadKey, let current = activeTranscript,
              current.source == source, current.source_path == path, current.earlier_offset == before else { return }
        if !activeThreadIsLocal, let client = clients[selectedHostID], let blockID = selectedBlock?.block_id {
            registerRemoteImages(of: page.turns, client: client, blockID: blockID)
        }
        activeTranscript = Self.prependingEarlierTurns(page, to: current)
        // Turns of the past are no prompt's delivery: a prompt waiting is matched to new turns,
        // those it did not know when it was sent.
        guard let threadKey, !page.turns.isEmpty else { return }
        let loaded = Set(page.turns.map(\.id))
        if var pending = pendingPromptsByThread[threadKey] {
            for index in pending.indices { pending[index].knownTurnIDs.formUnion(loaded) }
            pendingPromptsByThread[threadKey] = pending
        }
    }

    /// `shown` with a page of earlier turns above it (`loadEarlierTurns`).
    static func prependingEarlierTurns(_ page: DeckParsedLog, to shown: DeckStructuredTranscript) -> DeckStructuredTranscript {
        var merged = shown
        let ids = Set(shown.turns.map(\.id))
        merged.turns = page.turns.filter { !ids.contains($0.id) } + shown.turns
        merged.earlier_offset = page.earlierOffset
        merged.earlier_loaded = true
        return merged
    }

    /// The links of App-Server threads to their terminal tabs after a listing of Fugue's
    /// sockets, and the threads whose tab is gone. A socket that did not answer leaves its links
    /// as they are; a tab whose program Deck replaced (an agent switch) keeps its link, to the
    /// block the tab runs now.
    nonisolated static func prunedTerminalLinks(
        _ links: [String: DeckTerminalLink],
        blocksBySocket: [String: Set<String>],
        windowsBySocket: [String: [String: DeckWindowSnapshot]]
    ) -> (links: [String: DeckTerminalLink], ended: Set<String>) {
        var next = links
        var ended = Set<String>()
        for (key, link) in links {
            guard let live = blocksBySocket[link.socketPath], !live.contains(link.blockID) else { continue }
            if let window = windowsBySocket[link.socketPath]?[link.windowID],
               let block = (window.focusedBlock ?? window.blocks.first)?.block_id {
                next[key]?.blockID = block
            } else {
                next.removeValue(forKey: key)
                ended.insert(key)
            }
        }
        return (next, ended)
    }

    /// Keeps the terminal tab being left's conversation for `selectThread` to show on return.
    func rememberLeftTranscript() {
        guard selectedAppServerThreadKey == nil, activeDraft == nil, selectedPendingTabID == nil,
              let key = activeThreadKey, let transcript = activeTranscript else { return }
        leftTranscripts.removeAll { $0.key == key }
        leftTranscripts.append(DeckLeftTranscript(key: key, transcript: transcript, at: Date(), outputSeq: selectedBlock?.output_seq,
                                                  bytes: DeckTranscriptTurn.memory(of: transcript.turns)))
        var bytes = leftTranscripts.reduce(0) { $0 + $1.bytes }
        while bytes > Self.leftTranscriptBytes, leftTranscripts.count > Self.leftTranscriptsAlwaysKept {
            bytes -= leftTranscripts.removeFirst().bytes
        }
    }

    public func selectUnifiedThread(_ item: DeckUnifiedThread) {
        switch item.backing {
        case .appServer(let th):
            selectAppServerThread(provider: th.provider, threadID: th.threadID)
        case .fugue(let host, let session, let window):
            selectThread(hostID: host.id, sessionID: session.session_id, windowID: window.window_id)
        }
    }

    public func selectThreadByIndex(_ oneBasedIndex: Int) {
        let threads = allUnifiedThreads
        let idx = oneBasedIndex - 1
        guard idx >= 0, idx < threads.count else { return }
        selectUnifiedThread(threads[idx])
    }

    public func selectAdjacentThread(delta: Int) {
        let threads = allUnifiedThreads
        guard !threads.isEmpty else { return }
        guard let curKey = activeThreadKey,
              let curIdx = threads.firstIndex(where: { $0.id == curKey }) else {
            selectUnifiedThread(threads[0])
            return
        }
        let nextIdx = (curIdx + delta + threads.count) % threads.count
        selectUnifiedThread(threads[nextIdx])
    }

    // MARK: - Smart Conversation Scroll Memory

    public func scrollBookmark(for threadKey: String) -> DeckThreadScrollBookmark? {
        scrollBookmarkByThread[threadKey]
    }

    public func saveScrollBookmark(_ bookmark: DeckThreadScrollBookmark, for threadKey: String) {
        scrollBookmarkByThread[threadKey] = bookmark
    }

    public func clearScrollBookmark(for threadKey: String) {
        scrollBookmarkByThread.removeValue(forKey: threadKey)
    }

    /// Decides where the conversation viewport should land when entering a tab:
    /// - Default: jump to the bottom so the user sees the latest messages.
    /// - Exception: only restore a previously scrolled position if the user had scrolled
    ///   away from the bottom AND the conversation's content has not changed since.
    public nonisolated static func resolveTabSwitchScrollAction(
        bookmark: DeckThreadScrollBookmark?,
        currentSignature: DeckTranscriptContentSignature
    ) -> DeckTabScrollAction {
        guard let bookmark else {
            return .scrollToBottom
        }
        if !bookmark.isPinnedToBottom && bookmark.contentSignature == currentSignature {
            if let turnID = bookmark.anchorTurnID {
                return .restoreAnchor(
                    turnID: turnID,
                    offset: bookmark.anchorOffset,
                    fallbackOffsetY: bookmark.offsetY
                )
            }
            return .restoreOffset(bookmark.offsetY)
        }
        return .scrollToBottom
    }

    private func subscribeToSelectedBlock() {
        guard !isDemoShowcase, selectedAppServerThreadKey == nil else { return }
        guard let blk = selectedBlock else {
            unsubscribeCurrentBlock()
            return
        }
        // This Mac's terminals are read by capture,
        // with the conversation from the agent's logs (`refreshActiveBlockDetails`).
        if isThisMacTerminal(blk.block_id) {
            unsubscribeCurrentBlock()
            return
        }
        guard let client = clients[selectedHostID], client.isConnected else {
            unsubscribeCurrentBlock()
            return
        }
        if activeSubscribedHostID == selectedHostID && activeSubscribedBlockID == blk.block_id {
            return
        }
        unsubscribeCurrentBlock()

        let hostID = selectedHostID
        let blockID = blk.block_id
        activeSubscribedHostID = hostID
        activeSubscribedBlockID = blockID
        activeSubscribedStreamID = client.subscribeBlock(
            blockID: blockID,
            onSnapshot: { [weak self] vt in
                Task { @MainActor [weak self] in
                    guard let self, self.activeSubscribedBlockID == blockID else { return }
                    self.activeRawTerminalANSI = Self.boundTerminalTail(vt)
                    self.activeRawTerminal = DeckTranscriptFallback.stripANSI(vt)
                    if self.activeTranscript == nil, let b = self.selectedBlock {
                        self.activeTranscript = DeckTranscriptFallback.buildTranscript(
                            block: b,
                            rawTerminalOutput: self.activeRawTerminal
                        )
                    }
                }
            },
            onOutput: { [weak self] chunk in
                Task { @MainActor [weak self] in
                    guard let self, self.activeSubscribedBlockID == blockID else { return }
                    if !chunk.isEmpty {
                        self.activeRawTerminalANSI = Self.boundTerminalTail(self.activeRawTerminalANSI + chunk)
                    }
                    let cleanChunk = DeckTranscriptFallback.stripANSI(chunk)
                    if !cleanChunk.isEmpty {
                        self.activeRawTerminal += cleanChunk
                        if self.activeRawTerminal.count > 120_000 {
                            self.activeRawTerminal = String(self.activeRawTerminal.suffix(90_000))
                        }
                    }
                }
            }
        )
    }

    nonisolated private static func boundTerminalTail(_ s: String) -> String {
        if s.count > 100_000 {
            return String(s.suffix(70_000))
        }
        return s
    }

    private func unsubscribeCurrentBlock() {
        if let hid = activeSubscribedHostID,
           let bid = activeSubscribedBlockID,
           let sid = activeSubscribedStreamID,
           let client = clients[hid] {
            client.unsubscribeBlock(blockID: bid, streamID: sid)
        }
        activeSubscribedHostID = nil
        activeSubscribedBlockID = nil
        activeSubscribedStreamID = nil
    }

    func startRefreshLoop() {
        startTerminalInputLoop()
        startHostReconnectWatch()
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.6, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.isDemoShowcase else { return }
                self.pollTickCount &+= 1
                if self.pollTickCount % 2 == 0 {
                    var refreshIDs = Set(self.hosts.filter(\.isConnected).map(\.id))
                    if self.pollTickCount % 4 == 0 {
                        refreshIDs.insert(DeckHostConfig.localMac.id)
                    }
                    for host in self.hosts where refreshIDs.contains(host.id) {
                        await self.refreshHostState(id: host.id, wholeState: false)
                    }
                } else if !self.isActiveThreadAppServer {
                    await self.refreshActiveBlockDetails(silent: true, background: true)
                }
            }
        }
    }

    /// - Parameter background: true for the periodic refresh, which may reuse a recent git status;
    ///   a refresh the user asked for always takes a new one.
    public func refreshActiveBlockDetails(silent: Bool = false, background: Bool = false) async {
        if isDemoShowcase {
            showToast("已刷新当前线程")
            return
        }
        if background {
            if backgroundActiveRefreshInFlight { return }
            backgroundActiveRefreshInFlight = true
        }
        defer {
            if background { backgroundActiveRefreshInFlight = false }
        }
        if let appThread = selectedAppServerThread {
            await loadOrResumeAppServerThread(provider: appThread.provider, threadID: appThread.threadID, background: background)
            if bottomTerminalVisible, let link = linkedTerminalByAppServerKey[appThread.id],
               let route = terminalRoute(link: link) {
                if let plain = try? await captureTerminal(route, blockID: link.blockID) {
                    let bounded = Self.boundTerminalTail(plain)
                    let stripped = DeckTranscriptFallback.stripANSI(plain)
                    if activeRawTerminalANSI != bounded { activeRawTerminalANSI = bounded }
                    if activeRawTerminal != stripped { activeRawTerminal = stripped }
                }
            }
            return
        }
        guard let blk = selectedBlock else { return }

        // A terminal of this Mac: its screen from this Mac's server, its conversation from the
        // agent's own logs on this Mac.
        if isThisMacTerminal(blk.block_id), let route = terminalRoute(block: blk.block_id) {
            if !silent && !isRefreshingActiveThread {
                isRefreshingActiveThread = true
            }
            defer {
                if !silent && isRefreshingActiveThread {
                    isRefreshingActiveThread = false
                }
            }

            let threadKey = activeThreadKey
            // A Codex tab on this Mac's server's app-server: the speed its thread runs on.
            refreshHostedServiceTier(block: blk)
            // Nothing to show yet (a tab never opened, not read ahead): the end of the agent's log
            // first, before the terminal's capture and the whole read.
            await showQuickReadIfNothingShown(block: blk)
            let captured = try? await captureTerminal(route, blockID: blk.block_id)
            // The terminal text is cleaned up off the main thread.
            let capturedResult = await Task.detached(priority: .utility) { () -> (String, String, String, DeckStructuredTranscript, String?, DeckTokenUsageSnapshot?)? in
                guard let plain = captured else {
                    return nil
                }
                let bounded = plain.isEmpty ? "" : Self.boundTerminalTail(plain)
                let stripped = plain.isEmpty ? "" : DeckTranscriptFallback.stripANSI(plain)
                let extracted = DeckLocalTrackAReader.extractTranscript(block: blk, capturedPlain: plain)
                // Agents in terminal tabs do not report their context the way the Codex app-server
                // does: read it from each agent's own records.
                let usage = DeckLocalTrackAReader.contextUsage(transcript: extracted.transcript)
                return (plain, bounded, stripped, DeckAgentInterstitial.applied(to: extracted.transcript, screen: stripped),
                        extracted.discoveredAppServerThreadID, usage)
            }.value

            markShownRepliesSeen(blk)
            if selectedBlock?.block_id == blk.block_id, let (plain, bounded, stripped, logged, discoveredTID, usage) = capturedResult {
                let read = screenedFreshConversation(logged)
                // agy's context comes from its server (`agent.status`) where it reads it.
                if let threadKey, read == logged, DeckLocalTrackAReader.readsContextUsage(read), tokenUsageByThread[threadKey] != usage,
                   !(Self.isAntigravity(blk) && serverSupports(DeckServerFeatureName.agentStatus, blockID: blk.block_id)) {
                    tokenUsageByThread[threadKey] = usage
                }
                if !plain.isEmpty {
                    if activeRawTerminalANSI != bounded { activeRawTerminalANSI = bounded }
                    if activeRawTerminal != stripped { activeRawTerminal = stripped }
                }
                var transcript = Self.keepingEarlierTurns(read, shown: activeTranscript)
                if let threadKey {
                    pruneDeliveredPrompts(threadKey: threadKey, transcript: transcript)
                    transcript = withSentImages(transcript, threadKey: threadKey)
                }
                if activeTranscript != transcript { activeTranscript = transcript }
                if let threadKey { noteLoggedSideChat(transcript, threadKey: threadKey) }
                if let discoveredTID, !discoveredTID.isEmpty,
                   appServerThreadIDByTerminalBlockID[blk.block_id] != discoveredTID {
                    appServerThreadIDByTerminalBlockID[blk.block_id] = discoveredTID
                }
                if let threadKey {
                    applySelectedReadActivity(transcript, threadKey: threadKey)
                }
            }

            if let threadKey, Self.isAntigravity(blk), serverSupports(DeckServerFeatureName.agentStatus, blockID: blk.block_id),
               let status = try? await route.fetchAgentStatus(blockID: blk.block_id), selectedBlock?.block_id == blk.block_id {
                applyAntigravityStatus(status, threadKey: threadKey)
            }
            await refreshTerminalServiceTier(block: blk, threadKey: threadKey, client: route)

            if !blk.cwd.isEmpty {
                await refreshLocalGitAndFiles(forCwd: blk.cwd, background: background)
            }
            if workspaceListing.entries.isEmpty && workspaceError == nil {
                await loadWorkspaceDirectory(relPath: "")
            }
            return
        }

        guard let client = clients[selectedHostID], client.isConnected else { return }
        if !silent && !isRefreshingActiveThread {
            isRefreshingActiveThread = true
        }
        defer {
            if !silent && isRefreshingActiveThread {
                isRefreshingActiveThread = false
            }
        }

        let threadKey = activeThreadKey
        markShownRepliesSeen(blk)
        do {
            let fetched = try await remoteTranscript(blockID: blk.block_id, client: client)
            registerRemoteImages(of: fetched.turns, client: client, blockID: blk.block_id)
            if selectedBlock?.block_id == blk.block_id {
                var transcript = Self.keepingEarlierTurns(
                    screenedFreshConversation(DeckAgentInterstitial.applied(to: fetched, screen: DeckTranscriptFallback.stripANSI(fetched.viewport_tail))),
                    shown: activeTranscript
                )
                if let threadKey {
                    pruneDeliveredPrompts(threadKey: threadKey, transcript: transcript)
                    transcript = withSentImages(transcript, threadKey: threadKey)
                }
                if activeTranscript != transcript { activeTranscript = transcript }
                if let threadKey { noteLoggedSideChat(transcript, threadKey: threadKey) }
                if let threadKey {
                    applySelectedReadActivity(transcript, threadKey: threadKey)
                }
                if activeRawTerminal.isEmpty && !transcript.viewport_tail.isEmpty {
                    activeRawTerminal = transcript.viewport_tail
                }
                if activeRawTerminalANSI.isEmpty && !transcript.viewport_tail.isEmpty {
                    activeRawTerminalANSI = transcript.viewport_tail
                }
            }
        } catch {
            if let plain = try? await client.captureBlockPlain(blockID: blk.block_id),
               selectedBlock?.block_id == blk.block_id {
                let cleaned = DeckTranscriptFallback.stripANSI(plain)
                if !cleaned.isEmpty {
                    if activeRawTerminal != cleaned { activeRawTerminal = cleaned }
                    if activeRawTerminalANSI.isEmpty {
                        activeRawTerminalANSI = plain
                    }
                }
                let built = DeckAgentInterstitial.applied(
                    to: DeckTranscriptFallback.buildTranscript(block: blk, rawTerminalOutput: activeRawTerminal),
                    screen: activeRawTerminal
                )
                if activeTranscript != built {
                    activeTranscript = built
                }
            }
        }

        await refreshTerminalServiceTier(block: blk, threadKey: threadKey, client: client)
        if let git = try? await client.fetchGitStatus(blockID: blk.block_id),
           selectedBlock?.block_id == blk.block_id,
           activeGitStatus != git {
            activeGitStatus = git
        }

        if workspaceListing.entries.isEmpty && workspaceError == nil {
            await loadWorkspaceDirectory(relPath: "")
        }
    }

    /// A remote tab's conversation: all its server reads from the agent's log, or the summary of a
    /// server that can only send that.
    private func remoteTranscript(blockID: String, client: DeckServerClient) async throws -> DeckStructuredTranscript {
        let features = (serverFeaturesByBlockID[blockID] ?? nil) ?? directServerFeatures[selectedHostID]
        guard features?.contains(DeckServerFeatureName.deckTranscriptChanges) == true else {
            return try await client.fetchTranscript(blockID: blockID)
        }
        do {
            return try await client.fetchDeckTranscript(blockID: blockID)
        } catch {
            // One read that failed: the last one stays, rather than a summary without its details.
            if let last = client.servedTranscripts.reading(of: blockID)?.transcript { return last }
            return try await client.fetchTranscript(blockID: blockID)
        }
    }

    /// The images of a remote tab's prompts are read from its host when they are shown.
    private func registerRemoteImages(of turns: [DeckTranscriptTurn], client: DeckServerClient, blockID: String) {
        DeckTurnImages.shared.registerRemote(turns.flatMap(\.images)) { [weak client] hash in
            guard let client else { throw DeckTerminalError.invalidResponse("主机已断开") }
            return try await client.fetchTurnImage(blockID: blockID, hash: hash)
        }
    }

    // MARK: - Workspace File Browser

    public func loadWorkspaceDirectory(relPath: String) async {
        if isDemoShowcase, let key = activeThreadKey {
            workspaceError = nil
            workspaceListing = demoListings[key]?[relPath] ?? DeckWorkspaceListing(root: activeThreadCwd, rel_path: relPath, entries: [])
            return
        }
        if let appThread = selectedAppServerThread {
            workspaceError = nil
            let threadCwd = appThread.cwd
            let threadID = appThread.id
            let local = await Task.detached(priority: .userInitiated) {
                Self.localListDirectory(cwd: threadCwd, relPath: relPath)
            }.value
            if selectedAppServerThread?.id == threadID {
                workspaceListing = local ?? .empty
            }
            return
        }
        guard let blk = selectedBlock else { return }
        if isThisMacTerminal(blk.block_id) {
            workspaceError = nil
            let blockID = blk.block_id
            let cwd = blk.cwd
            let local = await Task.detached(priority: .userInitiated) {
                Self.localListDirectory(cwd: cwd, relPath: relPath)
            }.value
            if selectedBlock?.block_id == blockID {
                workspaceListing = local ?? .empty
            }
            return
        }
        guard let client = clients[selectedHostID], client.isConnected else {
            if selectedHost?.config.isLocal == true,
               let fallback = Self.localListDirectory(cwd: blk.cwd, relPath: relPath) {
                workspaceError = nil
                workspaceListing = fallback
            }
            return
        }
        workspaceError = nil
        do {
            let listing = try await client.listWorkspaceFiles(blockID: blk.block_id, relPath: relPath)
            if selectedBlock?.block_id == blk.block_id {
                workspaceListing = listing
            }
        } catch {
            if selectedHost?.config.isLocal == true,
               let fallback = Self.localListDirectory(cwd: blk.cwd, relPath: relPath) {
                workspaceListing = fallback
            } else {
                workspaceListing = .empty
                workspaceError = "当前服务端暂未启用文件浏览 RPC（重启新版 fugue-server 后即可浏览远端目录）"
            }
        }
    }

    /// A file clicked in the Files tab opens in the Preview tab.
    public func openWorkspaceFile(relPath: String) async {
        if isDemoShowcase {
            let file = demoFiles[relPath] ?? DeckFilePreview(
                rel_path: relPath,
                content: "// Showcase preview for \(relPath)",
                truncated: false,
                size: 64
            )
            showPreview(.text(file: file, path: nil, line: nil))
            return
        }
        let cwd = activeThreadCwd
        if activeThreadIsLocal, !cwd.isEmpty {
            showPreview(Self.localPreview(path: (cwd as NSString).appendingPathComponent(relPath), displayPath: relPath, line: nil))
            return
        }
        await openRemoteFileInPreview(path: relPath, line: nil)
    }

    public func navigateWorkspaceUp() async {
        let cur = workspaceListing.rel_path
        guard !cur.isEmpty else { return }
        let parent = (cur as NSString).deletingLastPathComponent
        await loadWorkspaceDirectory(relPath: parent == "." ? "" : parent)
    }

    public func inspectFileFromDiff(_ relPath: String) {
        inspectorVisible = true
        inspectorTab = .files
        Task {
            await openWorkspaceFile(relPath: relPath)
        }
    }

    nonisolated private static func localListDirectory(cwd: String, relPath: String) -> DeckWorkspaceListing? {
        guard !cwd.isEmpty else { return nil }
        let rootURL = URL(fileURLWithPath: cwd).standardizedFileURL
        let targetURL = relPath.isEmpty ? rootURL : rootURL.appendingPathComponent(relPath).standardizedFileURL
        guard targetURL.path.hasPrefix(rootURL.path),
              let items = try? FileManager.default.contentsOfDirectory(
                  at: targetURL,
                  includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
                  options: []
              ) else { return nil }

        let ignored: Set<String> = [".git", "node_modules", "target", ".build", ".DS_Store"]
        var entries: [DeckWorkspaceEntry] = []
        for url in items {
            let name = url.lastPathComponent
            if ignored.contains(name) { continue }
            let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
            let isDir = vals?.isDirectory ?? false
            let size = UInt64(vals?.fileSize ?? 0)
            let rel = url.path.replacingOccurrences(of: rootURL.path, with: "").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            entries.append(DeckWorkspaceEntry(name: name, rel_path: rel, is_dir: isDir, size: size))
        }
        entries.sort { a, b in
            if a.is_dir != b.is_dir { return a.is_dir }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
        let curRel = targetURL.path.replacingOccurrences(of: rootURL.path, with: "").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return DeckWorkspaceListing(root: rootURL.path, rel_path: curRel, entries: Array(entries.prefix(200)))
    }

    // MARK: - Unified "Deck" Terminal Session & Shared Actions

    private static func shellSingleQuoted(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Wraps CLI binaries (`claude`, `agy`, etc.) so Fugue GUI (which inherits launchd minimal PATH)
    /// always finds `~/.local/bin`, `/opt/homebrew/bin`, and `/usr/local/bin`.
    ///
    /// The agent runs as a job of an interactive shell and a login shell takes over when it exits,
    /// so quitting the agent leaves a usable tab instead of closing it. The shell must be interactive:
    /// only then does the agent get its own foreground process group, which is what the Terminal
    /// reports as the tab's program and what marks the tab as an agent tab.
    public static func wrapLocalLaunchCommand(_ command: [String]?) -> [String]? {
        guard let command, !command.isEmpty else { return command }
        let exe = command[0]
        if exe == "/bin/zsh" || exe == "/bin/bash" || exe == "zsh" || exe == "bash" {
            return command
        }
        let quotedArgs = command.map { shellSingleQuoted($0) }.joined(separator: " ")
        let script = "export PATH=\"$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH\"; \(quotedArgs); exec /bin/zsh -l"
        return ["/bin/zsh", "-lic", script]
    }

    /// Resolves or creates the single unified `"Deck"` Terminal session for `hostID`: on this Mac
    /// made on its fugue-server (with a shell window, closed once the agent's window is open);
    /// elsewhere nil when there is none yet (the caller makes it with its first window).
    private func ensureDeckTerminalSession(
        hostID: String
    ) async throws -> (sessionID: String, transport: DeckTerminalTransport, initialEmptyWindowID: String?)? {
        let host = hosts.first(where: { $0.id == hostID })
        if let existingDeck = host?.allSessions.first(where: \.isDeckManagedSession) {
            return (existingDeck.session_id, sessionTransportByID[existingDeck.session_id] ?? .fugueServer(hostID: hostID), nil)
        }
        if hostID == DeckHostConfig.localMac.id, let server = localServer {
            let created = try await server.createSession(label: Self.deckTerminalSessionLabel, cwd: nil)
            let transport = DeckTerminalTransport.fugueServer(hostID: hostID)
            sessionTransportByID[created.sessionID] = transport
            return (created.sessionID, transport, created.initialWindowID)
        }
        return nil
    }

    private func resolvedTabLabel(explicit: String, agentName: String, cwd: String) -> String {
        let trimmed = explicit.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return String(trimmed.prefix(120))
        }
        let dirName = URL(fileURLWithPath: cwd).lastPathComponent
        if dirName.isEmpty || dirName == "/" {
            return agentName
        }
        return "\(agentName) · \(dirName)"
    }

    // MARK: - A linked tab's terminal UI moving to another thread

    /// The thread the terminal UI of each linked tab (by thread key) shows now, from the
    /// app-server's log: `/clear`, `/new` or `/resume` typed in the tab start or resume another
    /// thread on Deck's server. Off the main thread.
    nonisolated static func linkedTerminalThreads(
        _ links: [(key: String, provider: DeckAppServerProvider, block: DeckBlockSnapshot)],
        homeDir: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> [String: DeckLinkedTerminalThread] {
        var out: [String: DeckLinkedTerminalThread] = [:]
        for link in links {
            let dataDir = DeckLocalTrackAReader.codexDataDir(agent: link.provider == .codex ? "codex" : "traex", homeDir: homeDir)
            // Only the provider's own UI: right after an agent switch the other one may still run.
            let marker = link.provider == .codex ? "codex" : "trae"
            let pids = DeckLocalTrackAReader.codexProcessIDs(block: link.block).filter { pid in
                let exe = DeckLocalTrackAReader.processArguments(pid: pid).first ?? ""
                return (exe as NSString).lastPathComponent.lowercased().contains(marker)
            }
            for pid in pids {
                guard let threadID = DeckLocalTrackAReader.codexServerLogThread(dataDir: dataDir, pid: pid) else { continue }
                let written = DeckLocalTrackAReader.codexThreadRollout(dataDir: dataDir, where: "id = ?1", [threadID]) != nil
                out[link.key] = DeckLinkedTerminalThread(threadID: threadID, written: written)
                break
            }
        }
        return out
    }

    /// The linked tab of thread `oldKey` shows another thread now: the row follows the tab, as a
    /// terminal tab's conversation follows `/clear` and `/resume`. The cleared thread is no longer
    /// Deck's row (it stays in the agent's history); one not written yet shows empty until the
    /// first prompt.
    func followLinkedTerminal(from oldKey: String, to shown: DeckLinkedTerminalThread) {
        guard let link = linkedTerminalByAppServerKey[oldKey],
              let old = appServerRuntimes.flatMap(\.threads).first(where: { $0.id == oldKey }) else { return }
        let provider = old.provider
        let newKey = DeckAppServerThreadSummary.makeKey(provider: provider, threadID: shown.threadID)
        // Another tab's thread (resumed in this one too) keeps its own tab.
        guard newKey != oldKey, linkedTerminalByAppServerKey[newKey] == nil else { return }

        linkedTerminalByAppServerKey.removeValue(forKey: oldKey)
        linkedTerminalByAppServerKey[newKey] = link
        persistLinkedTerminalTabs()
        deckOwnedAppServerKeys.remove(oldKey)
        deckOwnedAppServerKeys.insert(newKey)
        if selectedModelByThread[newKey] == nil { selectedModelByThread[newKey] = selectedModelByThread[oldKey] }
        if selectedEffortByThread[newKey] == nil { selectedEffortByThread[newKey] = selectedEffortByThread[oldKey] }
        if accessModeByThread[newKey] == nil { accessModeByThread[newKey] = accessModeByThread[oldKey] }
        if planModeByThread[newKey] == nil { planModeByThread[newKey] = planModeByThread[oldKey] }
        if serviceTierByThread[newKey] == nil { serviceTierByThread[newKey] = serviceTierByThread[oldKey] }

        if let rIdx = appServerRuntimes.firstIndex(where: { $0.provider == provider }),
           !appServerRuntimes[rIdx].threads.contains(where: { $0.threadID == shown.threadID }) {
            appServerRuntimes[rIdx].threads.insert(
                DeckAppServerThreadSummary(
                    provider: provider,
                    threadID: shown.threadID,
                    name: "",
                    preview: "",
                    cwd: old.cwd,
                    model: old.model,
                    reasoningEffort: old.reasoningEffort,
                    gitBranch: old.gitBranch,
                    updatedAt: Date().timeIntervalSince1970,
                    statusType: "idle"
                ),
                at: 0
            )
        }
        if !shown.written {
            appServerThreadsAwaitingFirstTurn.insert(newKey)
            if appServerTranscripts[newKey] == nil {
                appServerTranscripts[newKey] = DeckStructuredTranscript(
                    agent_name: provider.displayName,
                    activity: .idle,
                    source: "app_server_\(provider.rawValue)",
                    source_path: nil,
                    approval: nil,
                    turns: [],
                    viewport_tail: ""
                )
            }
        }
        if selectedAppServerThreadKey == oldKey {
            // Where the user was looking (the conversation, the terminal under it) stays.
            let (mode, terminal) = (centerMode, bottomTerminalVisible)
            selectAppServerThread(provider: provider, threadID: shown.threadID)
            centerMode = mode
            bottomTerminalVisible = terminal
        }
    }

    @discardableResult
    public func ensureLinkedTerminalTabForAppServerThread(
        provider: DeckAppServerProvider,
        threadID: String,
        cwd: String,
        title: String,
        targetSessionID: String? = nil,
        initialEmptyWindowToClose: String? = nil
    ) async -> DeckTerminalLink? {
        guard !isDemoShowcase else { return nil }
        let key = DeckAppServerThreadSummary.makeKey(provider: provider, threadID: threadID)
        if let existing = linkedTerminalByAppServerKey[key], blockTransportByID[existing.blockID] != nil {
            return existing
        }
        // The tab runs on this Mac's fugue-server, which the Terminal app shows too.
        guard let server = localServer else { return nil }

        do {
            let resolvedSessionID: String
            var emptyWinToClose = initialEmptyWindowToClose

            if let explicitSID = targetSessionID, !explicitSID.isEmpty {
                resolvedSessionID = explicitSID
            } else {
                guard let ensured = try await ensureDeckTerminalSession(hostID: DeckHostConfig.localMac.id) else {
                    return nil
                }
                resolvedSessionID = ensured.sessionID
                if emptyWinToClose == nil {
                    emptyWinToClose = ensured.initialEmptyWindowID
                }
            }

            let tabLabel = resolvedTabLabel(explicit: title, agentName: provider.displayName, cwd: cwd)
            let cmd = linkedTabCommand(provider: provider, threadID: threadID)
            let createdTab = try await server.newWindow(
                sessionID: resolvedSessionID,
                cwd: DeckLocalServer.validatedLocalDirectory(cwd),
                label: tabLabel,
                command: cmd,
                focus: false
            )

            if let emptyWinID = emptyWinToClose, emptyWinID != createdTab.windowID {
                try? await server.closeWindow(windowID: emptyWinID)
            }

            let link = DeckTerminalLink(
                socketPath: deckThisMacServerLinkSocket,
                appPID: 0,
                sessionID: createdTab.sessionID.isEmpty ? resolvedSessionID : createdTab.sessionID,
                windowID: createdTab.windowID,
                blockID: createdTab.blockID
            )
            linkedTerminalByAppServerKey[key] = link
            persistLinkedTerminalTabs()
            await refreshHostState(id: DeckHostConfig.localMac.id)
            return link
        } catch {
            return nil
        }
    }


    // MARK: - Terminal-Parity New Session & New Tab (Agent Picker Workflows)

    public func pendingSessions(forHostID hostID: String) -> [DeckPendingSession] {
        pendingSessions.filter { $0.hostID == hostID }
    }

    public func pendingTabs(forHostID hostID: String, sessionID: String) -> [DeckPendingTab] {
        pendingTabs.filter { $0.hostID == hostID && $0.sessionID == sessionID }
    }

    public func sessionDisplayName(hostID: String, sessionID: String) -> String {
        if let pending = pendingSessions.first(where: { $0.hostID == hostID && $0.id == sessionID }) {
            return pending.label
        }
        if let host = hosts.first(where: { $0.id == hostID }),
           let real = host.allSessions.first(where: { $0.session_id == sessionID }) {
            return real.displayName
        }
        return Self.deckTerminalSessionLabel
    }

    private func defaultSessionCwd(hostID: String, sessionID: String? = nil) -> String {
        let host = hosts.first(where: { $0.id == hostID })
        if let sessionID {
            if let pending = pendingSessions.first(where: { $0.hostID == hostID && $0.id == sessionID }),
               !pending.cwd.isEmpty {
                return pending.cwd
            }
            if let real = host?.allSessions.first(where: { $0.session_id == sessionID }) {
                let winCwd = real.windows.first?.focusedBlock?.cwd ?? real.cwd
                if !winCwd.isEmpty { return winCwd }
            }
        }
        if hostID == activePendingTab?.hostID, let cwd = activePendingTab?.cwd, !cwd.isEmpty {
            return cwd
        }
        // The open conversation's folder, when it is on this host (an App-Server thread is this
        // Mac's whatever host is selected).
        if hasActiveThread, hostID == (isActiveThreadAppServer ? DeckHostConfig.localMac.id : selectedHostID),
           !activeThreadCwd.isEmpty {
            return activeThreadCwd
        }
        if let firstSess = host?.sessions.first {
            let winCwd = firstSess.windows.first?.focusedBlock?.cwd ?? firstSess.cwd
            if !winCwd.isEmpty { return winCwd }
        }
        return defaultCwd(forHost: hostID)
    }

    @discardableResult
    public func createNewSession(
        hostID: String? = nil,
        label: String? = nil,
        cwd: String? = nil,
        agent: DeckAgentPreset? = nil
    ) -> (session: DeckPendingSession, tab: DeckPendingTab) {
        let resolvedHostID = hostID ?? effectiveComposerHostID
        let host = hosts.first(where: { $0.id == resolvedHostID })
        var existingNames = Set((host?.allSessions ?? []).map(\.displayName))
        for p in pendingSessions(forHostID: resolvedHostID) {
            existingNames.insert(p.label)
        }
        let trimmedLabel = label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedLabel = trimmedLabel.isEmpty ? DeckWorkspaceSlug.nextDefault(avoiding: existingNames) : trimmedLabel
        let trimmedCwd = cwd?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedCwd = trimmedCwd.isEmpty ? defaultSessionCwd(hostID: resolvedHostID) : trimmedCwd

        let session = DeckPendingSession(
            hostID: resolvedHostID,
            label: resolvedLabel,
            cwd: resolvedCwd
        )
        pendingSessions.append(session)
        collapsedHostIDs.remove(resolvedHostID)
        collapsedSessionKeys.remove("\(resolvedHostID)::\(session.id)")

        let tab = createNewTab(
            hostID: resolvedHostID,
            sessionID: session.id,
            cwd: resolvedCwd,
            agent: agent
        )
        return (session, tab)
    }

    @discardableResult
    public func createNewTab(
        hostID: String,
        sessionID: String,
        cwd: String? = nil,
        agent: DeckAgentPreset? = nil
    ) -> DeckPendingTab {
        let isLocal = agentRunsOnThisMac(hostID: hostID, sessionID: sessionID)
        let trimmedCwd = cwd?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedCwd = trimmedCwd.isEmpty ? defaultSessionCwd(hostID: hostID, sessionID: sessionID) : trimmedCwd
        let resolvedAgent = agent ?? effectiveComposerAgent
        let (modelID, effort) = defaultModelAndEffort(for: resolvedAgent, isLocal: isLocal)

        let tab = DeckPendingTab(
            hostID: hostID,
            sessionID: sessionID,
            title: "新建 Agent",
            cwd: resolvedCwd,
            selectedAgent: resolvedAgent,
            selectedModelID: modelID,
            selectedEffort: effort,
            accessMode: .workspaceWrite,
            planMode: false
        )
        pendingTabs.append(tab)
        collapsedHostIDs.remove(hostID)
        collapsedSessionKeys.remove("\(hostID)::\(sessionID)")
        reapplyVisibleSessions(hostID: hostID)
        selectPendingTab(id: tab.id)
        return tab
    }

    /// A new tab in the session of what is open, in `cwd` (else that session's folder) with `agent`
    /// (else the composer's).
    @discardableResult
    public func createNewTabInCurrentSession(cwd: String? = nil, agent: DeckAgentPreset? = nil) -> DeckPendingTab {
        let cwd = cwd.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        if let pendingTab = activePendingTab {
            return createNewTab(hostID: pendingTab.hostID, sessionID: pendingTab.sessionID, cwd: cwd ?? pendingTab.cwd, agent: agent)
        }
        if let appThread = selectedAppServerThread {
            let threadCwd = cwd ?? appThread.cwd
            if let link = linkedTerminalByAppServerKey[appThread.id] {
                return createNewTab(hostID: DeckHostConfig.localMac.id, sessionID: link.sessionID, cwd: threadCwd, agent: agent)
            }
            if let deckSessID = deckTerminalSessionIDOnLocal {
                return createNewTab(hostID: DeckHostConfig.localMac.id, sessionID: deckSessID, cwd: threadCwd, agent: agent)
            }
            if let pendingDeck = pendingSessions.first(where: { $0.hostID == DeckHostConfig.localMac.id }) {
                return createNewTab(hostID: pendingDeck.hostID, sessionID: pendingDeck.id, cwd: threadCwd, agent: agent)
            }
            return createNewSession(hostID: DeckHostConfig.localMac.id, cwd: threadCwd, agent: agent).tab
        }
        if let sess = selectedSession {
            return createNewTab(hostID: selectedHostID, sessionID: sess.session_id, cwd: cwd, agent: agent)
        }
        let targetHost = hosts.first(where: { $0.id == selectedHostID }) ?? hosts.first(where: \.isConnected) ?? hosts.first
        if let host = targetHost {
            if let pendingSess = pendingSessions(forHostID: host.id).first {
                return createNewTab(hostID: host.id, sessionID: pendingSess.id, cwd: cwd ?? pendingSess.cwd, agent: agent)
            }
            if let firstSess = host.sessions.first {
                return createNewTab(hostID: host.id, sessionID: firstSess.session_id, cwd: cwd, agent: agent)
            }
            return createNewSession(hostID: host.id, cwd: cwd, agent: agent).tab
        }
        return createNewSession(hostID: DeckHostConfig.localMac.id, cwd: cwd, agent: agent).tab
    }

    public func selectPendingTab(id: String) {
        guard let tab = pendingTabs.first(where: { $0.id == id }) else { return }
        explicitSelections &+= 1
        rememberLeftTranscript()
        selectedAppServerThreadKey = nil
        selectedSessionID = nil
        selectedWindowID = nil
        pendingAgentSwitch = nil
        modelPickerOpen = false
        selectedPendingTabID = tab.id
        selectedHostID = tab.hostID
        activeTranscript = nil
        activeRawTerminal = ""
        activeRawTerminalANSI = ""
        activeGitStatus = .empty
        workspaceListing = .empty
        workspaceError = nil
        selectedDiffFile = nil
        unsubscribeCurrentBlock()

        let isLocal = agentRunsOnThisMac(hostID: tab.hostID, sessionID: tab.sessionID)
        let (fallbackModel, fallbackEffort) = defaultModelAndEffort(for: tab.selectedAgent, isLocal: isLocal)
        activeDraft = DeckDraftThread(
            hostID: tab.hostID,
            cwd: tab.cwd,
            agent: tab.selectedAgent,
            modelID: tab.selectedModelID ?? fallbackModel,
            effort: tab.selectedEffort ?? fallbackEffort,
            antigravityOrchestrator: tab.antigravityOrchestrator,
            accessMode: tab.accessMode,
            planMode: tab.planMode,
            existingSessionID: tab.sessionID
        )
        activeDraft?.serviceTier = tab.serviceTier
        activeDraft?.commandID = tab.commandID
        if let commandID = tab.commandID {
            // The command's own model and level, never the usual command's.
            activeDraft?.modelID = tab.selectedModelID
            activeDraft?.effort = tab.selectedEffort
            loadCommandModels(id: commandID)
        }
        rereadCatalogForNewConversation()
        if isLocal && !isDemoShowcase {
            Task { await refreshLocalGitAndFiles(forCwd: tab.cwd) }
        }
    }

    public func renamePendingTab(id: String, title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let idx = pendingTabs.firstIndex(where: { $0.id == id }) else {
            return
        }
        pendingTabs[idx].title = String(trimmed.prefix(120))
    }

    public func closePendingTab(id: String) {
        guard let idx = pendingTabs.firstIndex(where: { $0.id == id }) else { return }
        let removed = pendingTabs.remove(at: idx)
        let composerKey = "pending-tab::\(id)"
        commandFailures.removeValue(forKey: composerKey)
        draftsByThread.removeValue(forKey: composerKey)
        contextChipsByThread.removeValue(forKey: composerKey)

        if let pIdx = pendingSessions.firstIndex(where: { $0.id == removed.sessionID && $0.hostID == removed.hostID }),
           pendingTabs(forHostID: removed.hostID, sessionID: removed.sessionID).isEmpty {
            pendingSessions.remove(at: pIdx)
        }
        reapplyVisibleSessions(hostID: removed.hostID)

        if selectedPendingTabID == id {
            selectedPendingTabID = nil
            activeDraft = nil
            if let sibling = pendingTabs(forHostID: removed.hostID, sessionID: removed.sessionID).first {
                selectPendingTab(id: sibling.id)
            } else if let anyPending = pendingTabs.first {
                selectPendingTab(id: anyPending.id)
            } else if let host = hosts.first(where: { $0.id == removed.hostID }),
                      let sess = host.sessions.first(where: { $0.session_id == removed.sessionID }),
                      let win = sess.windows.first {
                selectThread(hostID: host.id, sessionID: sess.session_id, windowID: win.window_id)
            } else {
                syncSelectionFallback()
                Task { await refreshActiveBlockDetails() }
            }
        }
    }

    public func renameSession(hostID: String, sessionID: String, newLabel: String) async {
        let trimmed = newLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let cleanLabel = String(trimmed.prefix(128))

        if let pIdx = pendingSessions.firstIndex(where: { $0.id == sessionID && $0.hostID == hostID }) {
            pendingSessions[pIdx].label = cleanLabel
            showToast("已将 Session 重命名为「\(cleanLabel)」")
            return
        }

        if isDemoShowcase {
            if let hIdx = hosts.firstIndex(where: { $0.id == hostID }),
               let sIdx = hosts[hIdx].allSessions.firstIndex(where: { $0.session_id == sessionID }) {
                hosts[hIdx].allSessions[sIdx].label = cleanLabel
                reapplyVisibleSessions(hostID: hostID)
                showToast("已将 Session 重命名为「\(cleanLabel)」")
            }
            return
        }

        guard let client = clients[hostID], client.isConnected else { return }
        do {
            _ = try await client.rpcRaw(method: "session.set_label", params: [
                "session_id": sessionID,
                "label": cleanLabel
            ])
            await refreshHostState(id: hostID)
            showToast("已将 Session 重命名为「\(cleanLabel)」")
        } catch {
            showToast("重命名失败：\(error.localizedDescription)")
        }
    }

    public func closeSession(hostID: String, sessionID: String) async {
        if let pIdx = pendingSessions.firstIndex(where: { $0.id == sessionID && $0.hostID == hostID }) {
            let childTabIDs = pendingTabs.filter { $0.hostID == hostID && $0.sessionID == sessionID }.map(\.id)
            for tid in childTabIDs {
                let ck = "pending-tab::\(tid)"
                draftsByThread.removeValue(forKey: ck)
                contextChipsByThread.removeValue(forKey: ck)
            }
            pendingTabs.removeAll { $0.hostID == hostID && $0.sessionID == sessionID }
            if pendingSessions.indices.contains(pIdx) {
                pendingSessions.remove(at: pIdx)
            }
            if let selID = selectedPendingTabID, childTabIDs.contains(selID) {
                selectedPendingTabID = nil
                activeDraft = nil
                if let nextTab = pendingTabs.first {
                    selectPendingTab(id: nextTab.id)
                } else {
                    syncSelectionFallback()
                    await refreshActiveBlockDetails()
                }
            }
            showToast("已关闭 Session")
            return
        }

        if isDemoShowcase {
            showToast("演示模式不可关闭示例 Session")
            return
        }

        // Remove any pending child tabs inside the closed real session
        let childTabIDs = pendingTabs.filter { $0.hostID == hostID && $0.sessionID == sessionID }.map(\.id)
        for tid in childTabIDs {
            let ck = "pending-tab::\(tid)"
            draftsByThread.removeValue(forKey: ck)
            contextChipsByThread.removeValue(forKey: ck)
        }
        pendingTabs.removeAll { $0.hostID == hostID && $0.sessionID == sessionID }
        if let selID = selectedPendingTabID, childTabIDs.contains(selID) {
            selectedPendingTabID = nil
            activeDraft = nil
        }

        guard let client = clients[hostID], client.isConnected else { return }
        do {
            _ = try await client.rpcRaw(method: "session.destroy", params: ["session_id": sessionID])
            if selectedSessionID == sessionID {
                selectedSessionID = nil
                selectedWindowID = nil
            }
            await refreshHostState(id: hostID)
            showToast("已关闭 Session")
        } catch {
            showToast("关闭 Session 失败：\(error.localizedDescription)")
        }
    }

    public func launchAgentInPendingTab(
        tabID: String,
        agent: DeckAgentPreset,
        initialPrompt: String? = nil,
        folderChecked: Bool = false
    ) async {
        guard launchingPendingTabID == nil,
              let tab = pendingTabs.first(where: { $0.id == tabID }) else {
            return
        }
        // The tab's folder is checked on its host first (the composer's send checked it already).
        if !folderChecked, !passFolderGate(hostID: tab.hostID, cwd: tab.cwd, action: .pendingTabLaunch(tabID: tabID, agent: agent)) {
            return
        }
        launchingPendingTabID = tabID
        launchingAgentInPendingTab = agent
        if let idx = pendingTabs.firstIndex(where: { $0.id == tabID }) {
            pendingTabs[idx].firstPrompt = initialPrompt
        }
        defer {
            launchingPendingTabID = nil
            launchingAgentInPendingTab = nil
        }

        let hostID = tab.hostID
        let isLocal = agentRunsOnThisMac(hostID: hostID, sessionID: tab.sessionID)
        let cleanCwd = tab.cwd.trimmingCharacters(in: .whitespacesAndNewlines)
        // `~` is the host's home (a remote host's, not this Mac's).
        let expandedCwd = cleanCwd.isEmpty
            ? (isLocal ? defaultDraftCwd : "~")
            : resolveTypedPath(cleanCwd, hostID: hostID)
        let rawCustomTitle = tab.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let customTitle = (rawCustomTitle.isEmpty || rawCustomTitle == "新建 Agent") ? "" : rawCustomTitle

        // The registered command picked in the tab, for the agent it was picked for.
        let registered = agentCommandRef(hostID: hostID, id: agent == tab.selectedAgent ? tab.commandID : nil)
        commandFailures.removeValue(forKey: "pending-tab::\(tabID)")
        let (modelID, effort): (String?, String?) = {
            if registered != nil { return (tab.selectedModelID, tab.selectedEffort) }
            if agent == tab.selectedAgent {
                let def = defaultModelAndEffort(for: agent, isLocal: isLocal)
                return offeredModel(tab.selectedModelID ?? def.modelID, effort: tab.selectedEffort ?? def.effort, agent: agent, isLocal: isLocal)
            }
            return defaultModelAndEffort(for: agent, isLocal: isLocal)
        }()
        // The speed picked in the tab, for the agent it was picked for (Codex only).
        let launchTier = launchServiceTier(
            agent == tab.selectedAgent ? tab.serviceTier : nil, agent: agent, modelID: modelID, isLocal: isLocal,
            registered: registered, hostID: hostID
        )

        let composerKey = "pending-tab::\(tab.id)"
        let unsentDraft = initialPrompt == nil ? draftText(for: composerKey) : ""
        let unsentChips = initialPrompt == nil ? (contextChipsByThread[composerKey] ?? []) : []

        let parentPendingSession = pendingSessions.first(where: { $0.id == tab.sessionID && $0.hostID == hostID })

        if isDemoShowcase {
            let appProvider: DeckAppServerProvider? = isLocal ? (agent == .codex ? .codex : (agent == .trae ? .traex : nil)) : nil
            var targetSID = tab.sessionID
            if let pendingSess = parentPendingSession {
                let realSID = "s-\(UUID().uuidString.prefix(5))"
                let sess = DeckSessionSnapshot(
                    session_id: realSID,
                    label: pendingSess.label,
                    cwd: expandedCwd,
                    active_window_id: nil,
                    revision: 1,
                    windows: []
                )
                if let hIdx = hosts.firstIndex(where: { $0.id == hostID }) {
                    hosts[hIdx].allSessions.insert(sess, at: 0)
                    reapplyVisibleSessions(hostID: hostID)
                }
                for idx in pendingTabs.indices where pendingTabs[idx].sessionID == pendingSess.id && pendingTabs[idx].hostID == hostID {
                    pendingTabs[idx].sessionID = realSID
                }
                pendingSessions.removeAll { $0.id == pendingSess.id }
                targetSID = realSID
            }

            if let appProvider {
                let tid = "demo-\(appProvider.rawValue)-\(UUID().uuidString.prefix(6))"
                let summary = DeckAppServerThreadSummary(
                    provider: appProvider,
                    threadID: tid,
                    name: customTitle,
                    preview: initialPrompt ?? customTitle,
                    cwd: expandedCwd,
                    model: modelID,
                    reasoningEffort: effort,
                    gitBranch: "main",
                    updatedAt: Date().timeIntervalSince1970,
                    statusType: initialPrompt != nil ? "active" : "idle"
                )
                if let rIdx = appServerRuntimes.firstIndex(where: { $0.provider == appProvider }) {
                    appServerRuntimes[rIdx].threads.insert(summary, at: 0)
                }
                let key = summary.id
                deckOwnedAppServerKeys.insert(key)
                if let modelID, !modelID.isEmpty { selectedModelByThread[key] = modelID }
                if let effort, !effort.isEmpty { selectedEffortByThread[key] = effort }
                accessModeByThread[key] = tab.accessMode
                planModeByThread[key] = tab.planMode
                linkedTerminalByAppServerKey[key] = DeckTerminalLink(
                    socketPath: "demo",
                    appPID: 0,
                    sessionID: targetSID,
                    windowID: "w-\(tid.suffix(4))",
                    blockID: "b-\(tid.suffix(4))"
                )
                let turns: [DeckTranscriptTurn] = initialPrompt.map { [DeckTranscriptTurn(id: "u-0", kind: .user, text: $0)] } ?? []
                demoTranscripts[key] = DeckStructuredTranscript(
                    agent_name: appProvider.displayName,
                    activity: initialPrompt != nil ? .working : .idle,
                    source: "app_server_\(appProvider.rawValue)",
                    source_path: nil,
                    approval: nil,
                    turns: turns,
                    viewport_tail: ""
                )
                pendingTabs.removeAll { $0.id == tab.id }
                selectedPendingTabID = nil
                activeDraft = nil
                draftsByThread.removeValue(forKey: composerKey)
                contextChipsByThread.removeValue(forKey: composerKey)
                if !unsentDraft.isEmpty { draftsByThread[key] = unsentDraft }
                if !unsentChips.isEmpty { contextChipsByThread[key] = unsentChips }
                reapplyVisibleSessions(hostID: hostID)
                selectAppServerThread(provider: appProvider, threadID: tid)
                return
            }

            let wid = "w-\(UUID().uuidString.prefix(5))"
            let bid = "b-\(UUID().uuidString.prefix(5))"
            let prog = agent.defaultLabel
            let blk = DeckBlockSnapshot(
                block_id: bid, window_id: wid, session_id: targetSID, title: agent.shortName, label: nil,
                program_name: prog, cwd: expandedCwd, cols: 120, rows: 36, pid: 42999, foreground_group: 42999,
                starting: false, exited: nil, output_seq: 1,
                statuses: [prog: DeckProgramStatus(id: prog, state: initialPrompt != nil ? 1 : 2, kind: 1, progress: 0, app: prog, message: "", title: agent.shortName, updated_at_ms: 0)]
            )
            let winLabel = resolvedTabLabel(explicit: customTitle, agentName: agent.shortName, cwd: expandedCwd)
            let win = DeckWindowSnapshot(window_id: wid, session_id: targetSID, label: winLabel, focused_block_id: bid, blocks: [blk])
            if let hIdx = hosts.firstIndex(where: { $0.id == hostID }),
               let sIdx = hosts[hIdx].allSessions.firstIndex(where: { $0.session_id == targetSID }) {
                hosts[hIdx].allSessions[sIdx].windows.append(win)
                reapplyVisibleSessions(hostID: hostID)
            }
            let key = Self.threadKey(hostID: hostID, sessionID: targetSID, windowID: wid)
            if agent == .claude, let modelID { selectedModelByThread[key] = modelID }
            let turns: [DeckTranscriptTurn] = initialPrompt.map { [DeckTranscriptTurn(id: "u-0", kind: .user, text: $0)] } ?? []
            demoTranscripts[key] = DeckStructuredTranscript(
                agent_name: agent.shortName,
                activity: initialPrompt != nil ? .working : .idle,
                source: "track_a_\(prog)",
                source_path: nil,
                approval: nil,
                turns: turns,
                viewport_tail: ""
            )
            pendingTabs.removeAll { $0.id == tab.id }
            selectedPendingTabID = nil
            activeDraft = nil
            draftsByThread.removeValue(forKey: composerKey)
            contextChipsByThread.removeValue(forKey: composerKey)
            if !unsentDraft.isEmpty { draftsByThread[key] = unsentDraft }
            if !unsentChips.isEmpty { contextChipsByThread[key] = unsentChips }
            selectThread(hostID: hostID, sessionID: targetSID, windowID: wid)
            return
        }

        // Live path 1: Local Codex / TRAE via native App-Server + companion tab inside target Session
        // A registered command always runs in the tab: the app-server is the usual account's.
        let appProvider: DeckAppServerProvider? = isLocal && registered == nil
            ? (agent == .codex ? .codex : (agent == .trae ? .traex : nil)) : nil
        // With the server's app-server the CLI starts in the tab like the other agents (below).
        if let appProvider, deckRunsOwnAppServer(appProvider) {
            if appServerClients[appProvider]?.isRunning != true {
                await connectAppServer(provider: appProvider)
            }
            guard let client = appServerClients[appProvider], client.isRunning else {
                showToast("\(appProvider.displayName) App-Server 未启动")
                return
            }

            do {
                var targetRealSessionID: String? = parentPendingSession == nil ? tab.sessionID : nil
                var initialEmptyWindowID: String?

                if let pendingSess = parentPendingSession, let server = localServer {
                    let createdSess = try await server.createSession(
                        label: pendingSess.label,
                        cwd: DeckLocalServer.validatedLocalDirectory(expandedCwd)
                    )
                    sessionTransportByID[createdSess.sessionID] = .fugueServer(hostID: DeckHostConfig.localMac.id)
                    targetRealSessionID = createdSess.sessionID
                    initialEmptyWindowID = createdSess.initialWindowID
                    // The pending session gives way to the server's once it is listed.
                    pendingSession(pendingSess.id, becomes: createdSess.sessionID, closingShellWindow: createdSess.initialWindowID)
                }

                var created = try await client.startThread(
                    cwd: expandedCwd, model: modelID, accessMode: tab.accessMode, serviceTier: launchTier
                )
                if !customTitle.isEmpty {
                    try? await client.setThreadName(threadID: created.threadID, name: customTitle)
                    created.name = customTitle
                }
                let key = created.id
                resumedAppServerThreadKeys.insert(key)
                deckOwnedAppServerKeys.insert(key)
                if let modelID, !modelID.isEmpty { selectedModelByThread[key] = modelID }
                if let effort, !effort.isEmpty { selectedEffortByThread[key] = effort }
                accessModeByThread[key] = tab.accessMode
                planModeByThread[key] = tab.planMode
                if let launchTier { serviceTierByThread[key] = launchTier }

                // The new tab stays, launching, until the thread's terminal tab is listed: the
                // thread's row then takes its place where it stays (not first among Deck's own
                // threads, then in the session).
                pendingTab(tab.id, becomesAppThread: key)
                if let rIdx = appServerRuntimes.firstIndex(where: { $0.provider == appProvider }) {
                    appServerRuntimes[rIdx].threads.removeAll(where: { $0.threadID == created.threadID })
                    appServerRuntimes[rIdx].threads.insert(created, at: 0)
                }
                if !unsentDraft.isEmpty { draftsByThread[key] = unsentDraft }
                if !unsentChips.isEmpty { contextChipsByThread[key] = unsentChips }

                let tabTitleForTerminal = customTitle.isEmpty
                    ? (initialPrompt.map { String($0.prefix(48)) } ?? created.displayTitle)
                    : customTitle

                let linked = await ensureLinkedTerminalTabForAppServerThread(
                    provider: appProvider,
                    threadID: created.threadID,
                    cwd: expandedCwd,
                    title: tabTitleForTerminal,
                    targetSessionID: targetRealSessionID,
                    initialEmptyWindowToClose: initialEmptyWindowID
                )
                if linked != nil {
                    reapplyVisibleSessions(hostID: DeckHostConfig.localMac.id)
                }
                // Linked and listed by now; without a terminal tab the thread shows on its own.
                forceHandover(ofPendingTab: tab.id)

                if let prompt = initialPrompt?.trimmingCharacters(in: .whitespacesAndNewlines), !prompt.isEmpty || hasPromptImages(for: prompt) {
                    let shownImages = promptTurnImages(for: prompt)
                    let imagePaths = appServerImagePaths(for: prompt)
                    defer { releaseAppServerImages(imagePaths) }
                    mutateAppServerTranscript(key: key, provider: appProvider) { tr in
                        tr.turns.append(DeckTranscriptTurn(id: "user-\(UUID().uuidString)", kind: .user, text: prompt, images: shownImages))
                        tr.activity = .working
                    }
                    threadActivityByKey[key] = .working
                    workingSinceByThread[key] = Date()
                    scrollToBottomTrigger &+= 1
                    if let turnID = try await client.startTurn(
                        threadID: created.threadID,
                        text: prompt,
                        images: imagePaths,
                        model: modelID,
                        effort: effort,
                        accessMode: tab.accessMode,
                        planMode: tab.planMode,
                        serviceTier: launchTier
                    ) {
                        activeTurnIDByThread[key] = turnID
                    }
                } else {
                    showToast("已在会话「\(sessionDisplayName(hostID: hostID, sessionID: targetRealSessionID ?? Self.deckTerminalSessionLabel))」启动 \(appProvider.displayName)")
                }
            } catch {
                showToast("启动 \(appProvider.displayName) 失败：\(error.localizedDescription)")
            }
            return
        }

        // Live path 2: CLI Agent (Claude Code / Antigravity / Cursor / Remote Host)
        let agyCatalog = agent == .agy ? catalogModels(for: .agy, isLocal: isLocal) : []
        let agyOrchestrator: DeckAntigravityOrchestratorConfig? = (
            agent == .agy && registered == nil && DeckModelCatalog.isAntigravityOrchestratorModel(modelID)
        )
            ? DeckModelCatalog.reconcileAntigravityOrchestratorConfig(
                tab.antigravityOrchestrator ?? antigravityOrchestratorConfig,
                catalog: agyCatalog
            )
            : nil
        var launch = DeckAgentLaunch.make(
            agent: agent,
            modelID: modelID,
            effort: effort,
            antigravityOrchestrator: agyOrchestrator,
            antigravityCatalog: agyCatalog,
            claudeMode: claudeLaunchPermissionMode,
            serviceTier: launchTier
        )
        launch.registered = registered
        // The first prompt goes on the agent's command line, where the host's server passes it.
        let promptOnCommandLine = isDemoShowcase || !startsWithPromptOnCommandLine(hostID: hostID, agent: agent) ? nil
            : DeckAgentLaunch.commandLinePrompt(
                agent: agent, prompt: initialPrompt, hasImages: initialPrompt.map { hasPromptImages(for: $0) } ?? false
            )
        if let promptOnCommandLine { launch = launch.withFirstPrompt(promptOnCommandLine) }

        if let pendingSess = parentPendingSession {
            let winLabel = registered != nil && customTitle.isEmpty
                ? nil : resolvedTabLabel(explicit: customTitle, agentName: agent.shortName, cwd: expandedCwd)
            do {
                // A new session on the host's fugue-server (this Mac's too), its first window the agent's.
                guard let client = clients[hostID], client.isConnected else {
                    showToast("目标主机尚未连接")
                    return
                }
                let dir = !cleanCwd.isEmpty || isLocal ? launchDirectory(expandedCwd, hostID: hostID) : nil
                let created = try await openAgentTerminal(
                    hostID: hostID, client: client, target: .newSession, launch: launch, command: nil,
                    cwd: dir, label: winLabel, sessionLabel: pendingSess.label
                )
                let newSID = created.sessionID
                let firstWID: String? = created.windowID.isEmpty ? nil : created.windowID

                // The session runs the agent from its start: its first window is the agent's.
                pendingSession(pendingSess.id, becomes: newSID, closingShellWindow: nil)
                if let firstWID {
                    pendingTab(tab.id, becomesWindow: firstWID, agentName: agent.shortName)
                    await awaitHandover(ofPendingTab: tab.id, refreshing: hostID)
                } else {
                    await refreshHostState(id: hostID)
                    forceHandover(ofPendingTab: tab.id)
                }
                var launched = firstWID.map { LaunchedTerminal(hostID: hostID, sessionID: newSID, windowID: $0) }
                if let host = hosts.first(where: { $0.id == hostID }),
                   let realSess = host.allSessions.first(where: { $0.session_id == newSID }) ?? host.sessions.first(where: { $0.displayName == pendingSess.label }),
                   let win = firstWID.flatMap({ id in realSess.windows.first { $0.window_id == id } }) ?? realSess.windows.last {
                    launched = LaunchedTerminal(hostID: hostID, sessionID: realSess.session_id, windowID: win.fugueWindowID)
                    if firstWID == nil { selectThread(hostID: hostID, sessionID: realSess.session_id, windowID: win.window_id) }
                    let newKey = Self.threadKey(hostID: hostID, sessionID: realSess.session_id, windowID: win.window_id)
                    if let launchTier { serviceTierByThread[newKey] = launchTier }
                    rememberStart(of: newKey, modelID: modelID, effort: effort)
                    if let agyOrchestrator {
                        antigravityOrchestratorByThread[newKey] = agyOrchestrator
                    }
                    if !unsentDraft.isEmpty { draftsByThread[newKey] = unsentDraft }
                    if !unsentChips.isEmpty { contextChipsByThread[newKey] = unsentChips }
                }

                if let prompt = initialPrompt?.trimmingCharacters(in: .whitespacesAndNewlines), !prompt.isEmpty || hasPromptImages(for: prompt) {
                    await sendFirstPromptWhenReady(prompt, agentName: agent.shortName, in: launched, onCommandLine: promptOnCommandLine != nil)
                } else {
                    showToast("已在会话「\(pendingSess.label)」启动 \(agent.shortName)")
                }
            } catch {
                if let refusal = DeckFolderProblem.refusal(error) {
                    heldBackByFolderRefusal(tabID: tab.id, agent: agent, initialPrompt: initialPrompt,
                                            hostID: hostID, problem: refusal.0, path: refusal.1)
                } else if let failure = error as? DeckCommandFailure {
                    heldBackByCommandFailure(failure, composerKey: composerKey, prompt: initialPrompt)
                } else {
                    showToast("创建会话失败：\(error.localizedDescription)")
                }
            }
            return
        }

        // Materializing a new Tab inside an ALREADY-existing real session: the tab stays,
        // launching, until Fugue lists the agent's window, then gives way to it.
        let launched = await createThread(
            hostID: hostID,
            agent: agent,
            sessionLabel: customTitle,
            cwd: expandedCwd,
            inExistingSessionID: tab.sessionID,
            launch: launch,
            replacingPendingTab: tab.id
        )
        if launched == nil, let refusal = lastFolderRefusal, refusal.hostID == hostID {
            lastFolderRefusal = nil
            heldBackByFolderRefusal(tabID: tab.id, agent: agent, initialPrompt: initialPrompt,
                                    hostID: hostID, problem: refusal.problem, path: refusal.path)
            return
        }
        if launched == nil, let failure = lastCommandFailure {
            lastCommandFailure = nil
            heldBackByCommandFailure(failure, composerKey: composerKey, prompt: initialPrompt)
            return
        }
        // A window started but not handed over gives way now; a start that failed leaves the
        // tab, for another try.
        if let left = pendingTabs.first(where: { $0.id == tab.id }), left.materializingWindowID != nil {
            forceHandover(ofPendingTab: tab.id)
        }
        if let newKey = activeThreadKey {
            if let launchTier { serviceTierByThread[newKey] = launchTier }
            rememberStart(of: newKey, modelID: modelID, effort: effort)
            if let agyOrchestrator {
                antigravityOrchestratorByThread[newKey] = agyOrchestrator
            }
            if !unsentDraft.isEmpty { draftsByThread[newKey] = unsentDraft }
            if !unsentChips.isEmpty { contextChipsByThread[newKey] = unsentChips }
        }
        if let prompt = initialPrompt?.trimmingCharacters(in: .whitespacesAndNewlines), !prompt.isEmpty || hasPromptImages(for: prompt) {
            await sendFirstPromptWhenReady(prompt, agentName: agent.shortName, in: launched, onCommandLine: promptOnCommandLine != nil)
        }
    }

    /// Whether `agent` started on `hostID` gets its first prompt on its command line: Deck's own
    /// command line carries it (a server without `agent_launch.v1`), and so does `agent.launch` on
    /// a server that passes it safely for that agent (`commandLinePromptFeature`: after `--`,
    /// `-i`, `--prompt`). An `agent_launch.v1` server without that would pass a prompt starting
    /// with `-` as an option, or a lone word as one of the agent's commands (`codex exec`): the
    /// prompt is typed there, as before.
    func startsWithPromptOnCommandLine(hostID: String, agent: DeckAgentPreset) -> Bool {
        guard let feature = DeckAgentLaunch.commandLinePromptFeature(for: agent) else { return false }
        guard let features = directServerFeatures[hostID], features.contains(DeckServerFeatureName.agentLaunch) else { return true }
        return features.contains(feature)
    }

    /// Whether an agent started on `hostID` runs on this Mac.
    public func agentRunsOnThisMac(hostID: String, sessionID: String?) -> Bool {
        hosts.first(where: { $0.id == hostID })?.config.isLocal ?? true
    }

    /// Starts `agent` in a new terminal tab; returns the tab, nil when none was opened. `launch`
    /// carries the model, effort and modes picked (none: the agent's defaults).
    @discardableResult
    public func createThread(
        hostID: String,
        agent: DeckAgentPreset,
        sessionLabel: String,
        cwd: String,
        inExistingSessionID: String? = nil,
        launch givenLaunch: DeckAgentLaunch? = nil,
        replacingPendingTab pendingTabID: String? = nil
    ) async -> LaunchedTerminal? {
        if isDemoShowcase {
            showToast("演示模式已模拟启动 \(agent.shortName)")
            return nil
        }
        /// Shows the new window: the new tab it replaces gives way to it once Fugue lists it, in
        /// that update; with no such tab, after a refresh, as before.
        func show(hostID: String, sessionID: String, windowID: String) async {
            if let pendingTabID, pendingTabs.contains(where: { $0.id == pendingTabID }) {
                pendingTab(pendingTabID, becomesWindow: windowID, agentName: agent.shortName)
                await awaitHandover(ofPendingTab: pendingTabID, refreshing: hostID)
            } else {
                await refreshHostState(id: hostID)
                selectThread(hostID: hostID, sessionID: sessionID, windowID: windowID)
            }
        }

        let cleanCwd = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
        // `~` is the host's home (a remote host's, not this Mac's).
        let expandedCwd = cleanCwd.isEmpty
            ? (homeDirectory(forHost: hostID) ?? "~")
            : resolveTypedPath(cleanCwd, hostID: hostID)
        lastFolderRefusal = nil
        lastCommandFailure = nil
        // On a registered command the tab says so itself: it is named by its conversation then, not
        // after the agent.
        let tabLabel = givenLaunch?.registered != nil && sessionLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? nil : resolvedTabLabel(explicit: sessionLabel, agentName: agent.shortName, cwd: expandedCwd)
        let launch = givenLaunch ?? DeckAgentLaunch.make(
            agent: agent, modelID: nil, effort: nil, claudeMode: claudeLaunchPermissionMode
        )

        do {
            // Consolidate all Deck-created sessions into ONE `"Deck"` Terminal session unless an explicit session was given.
            let targetSessionID: String
            let transport: DeckTerminalTransport
            let initialEmptyWindowID: String?

            if let explicitSID = inExistingSessionID, !explicitSID.isEmpty {
                targetSessionID = explicitSID
                initialEmptyWindowID = nil
                transport = sessionTransportByID[explicitSID] ?? .fugueServer(hostID: hostID)
            } else if let ensured = try await ensureDeckTerminalSession(hostID: hostID) {
                targetSessionID = ensured.sessionID
                transport = ensured.transport
                initialEmptyWindowID = ensured.initialEmptyWindowID
            } else {
                // First time creating `"Deck"` on a standalone fugue-server
                guard let client = clients[hostID], client.isConnected else {
                    showToast("目标主机尚未连接")
                    return nil
                }
                let dir = cleanCwd.isEmpty ? nil : launchDirectory(expandedCwd, hostID: hostID)
                let created = try await openAgentTerminal(
                    hostID: hostID, client: client, target: .newSession, launch: launch, command: nil,
                    cwd: dir, label: tabLabel, sessionLabel: Self.deckTerminalSessionLabel
                )
                let newSID = created.sessionID
                await refreshHostState(id: hostID)
                if let host = hosts.first(where: { $0.id == hostID }),
                   let deckSess = host.sessions.first(where: { $0.session_id == newSID }) ?? host.sessions.first(where: \.isDeckManagedSession),
                   let win = deckSess.windows.last {
                    selectThread(hostID: hostID, sessionID: deckSess.session_id, windowID: win.window_id)
                }
                return created.windowID.isEmpty ? nil : LaunchedTerminal(hostID: hostID, sessionID: newSID, windowID: created.windowID)
            }

            guard case .fugueServer(let targetHostID) = transport,
                  let client = clients[targetHostID], client.isConnected else {
                showToast("目标主机尚未连接")
                return nil
            }
            let isThisMac = targetHostID == DeckHostConfig.localMac.id
            let dir = !cleanCwd.isEmpty || isThisMac ? launchDirectory(expandedCwd, hostID: targetHostID) : nil
            let created: DeckCreatedTab
            do {
                created = try await openAgentTerminal(
                    hostID: targetHostID, client: client, target: .newWindow(sessionID: targetSessionID), launch: launch,
                    command: nil, cwd: dir, label: tabLabel
                )
            } catch let failure as DeckCommandFailure {
                // The session just made for it has nothing in it but its first shell.
                if let initialEmptyWindowID { try? await client.closeWindow(windowID: initialEmptyWindowID) }
                throw failure
            }
            let createdWID: String? = created.windowID.isEmpty ? nil : created.windowID
            if let emptyWinID = initialEmptyWindowID, emptyWinID != createdWID {
                try? await client.closeWindow(windowID: emptyWinID)
            }
            if let createdWID, let pendingTabID, pendingTabs.contains(where: { $0.id == pendingTabID }) {
                await show(hostID: targetHostID, sessionID: targetSessionID, windowID: createdWID)
            } else {
                await refreshHostState(id: targetHostID)
                if let host = hosts.first(where: { $0.id == targetHostID }),
                   let targetSess = host.sessions.first(where: { $0.session_id == targetSessionID }) {
                    let chosenWin = createdWID.flatMap { id in targetSess.windows.first(where: { $0.window_id == id }) }
                        ?? targetSess.windows.last
                    if let chosenWin {
                        selectThread(hostID: targetHostID, sessionID: targetSess.session_id, windowID: chosenWin.window_id)
                    }
                }
            }
            return createdWID.map { LaunchedTerminal(hostID: targetHostID, sessionID: targetSessionID, windowID: $0) }
        } catch {
            if let refusal = DeckFolderProblem.refusal(error) {
                // `require_cwd`: the server would not start in a folder that is not there.
                lastFolderRefusal = (hostID, refusal.0, refusal.1)
                showToast("\(abbreviatedPath(refusal.1, hostID: hostID)) 在 \(hostDisplayName(hostID)) 上不可用，没有启动")
            } else if let failure = error as? DeckCommandFailure {
                lastCommandFailure = failure
            } else {
                showToast("创建线程失败：\(error.localizedDescription)")
            }
            return nil
        }
    }

    public func resumeAppServerThreadInTerminal(provider: DeckAppServerProvider, threadID: String) async {
        guard !isDemoShowcase else { return }
        let key = DeckAppServerThreadSummary.makeKey(provider: provider, threadID: threadID)
        let summary = appServerRuntimes
            .first(where: { $0.provider == provider })?
            .threads
            .first(where: { $0.threadID == threadID })

        let cwd = summary?.cwd ?? activeThreadCwd
        let title = summary?.displayTitle ?? activeThreadTitle
        guard let link = await ensureLinkedTerminalTabForAppServerThread(
            provider: provider,
            threadID: threadID,
            cwd: cwd,
            title: title
        ), let route = terminalRoute(link: link) else {
            showToast("未连接到本机 fugue-server")
            return
        }

        let cli = provider == .codex ? "codex" : "traex"
        let cmdText = "\(cli) resume \(Self.shellSingleQuoted(threadID))"
        do {
            try await writeTerminal(route, blockID: link.blockID, text: cmdText)
            try? await Task.sleep(nanoseconds: 40_000_000)
            try await pressTerminalKey(route, blockID: link.blockID, key: "enter")
            await focusInTerminal(blockID: link.blockID)
            showToast("已在 Fugue Terminal 中接管 \(provider.displayName) 对话")
        } catch {
            linkedTerminalByAppServerKey.removeValue(forKey: key)
            persistLinkedTerminalTabs()
            showToast("Terminal 接管失败：\(error.localizedDescription)")
        }
    }

    public func renameWindow(hostID: String, sessionID: String, windowID: String, newLabel: String) async {
        let trimmed = newLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if isDemoShowcase {
            if let hIdx = hosts.firstIndex(where: { $0.id == hostID }),
               let sIdx = hosts[hIdx].sessions.firstIndex(where: { $0.session_id == sessionID }),
               let wIdx = hosts[hIdx].sessions[sIdx].windows.firstIndex(where: { $0.window_id == windowID }) {
                hosts[hIdx].sessions[sIdx].windows[wIdx].label = trimmed
                showToast("已重命名为「\(trimmed)」")
            }
            return
        }

        // A split pane's entry renames its tab, which all its panes are listed under.
        let windowID = DeckWindowSnapshot.fugueWindowID(fromDeckID: windowID)
        guard let client = clients[hostID], client.isConnected else { return }
        do {
            _ = try await client.rpcRaw(method: "window.rename", params: [
                "window_id": windowID,
                "label": trimmed
            ])
            await refreshHostState(id: hostID)
            showToast("已重命名为「\(trimmed)」")
        } catch {
            showToast("重命名失败：\(error.localizedDescription)")
        }
    }

    public func closeWindow(hostID: String, windowID: String) async {
        if isDemoShowcase {
            showToast("演示模式不可关闭示例线程")
            return
        }

        // A pane of a split tab closes alone: the tab's other agents go on.
        let pane = hosts.first(where: { $0.id == hostID })?.sessions
            .flatMap(\.windows)
            .first(where: { $0.window_id == windowID && $0.isSplitPane })
        if let blockID = pane?.blocks.first?.block_id {
            await closePane(hostID: hostID, blockID: blockID)
            return
        }
        await closeWholeTab(hostID: hostID, windowID: windowID)
    }

    /// The tab menu's Close Tab: the whole tab, every pane of it, also from a split pane's entry.
    public func closeTab(hostID: String, windowID: String) async {
        if isDemoShowcase {
            showToast("演示模式不可关闭示例线程")
            return
        }
        await closeWholeTab(hostID: hostID, windowID: DeckWindowSnapshot.fugueWindowID(fromDeckID: windowID))
    }

    private func closeWholeTab(hostID: String, windowID: String) async {
        guard let client = clients[hostID], client.isConnected else { return }
        do {
            _ = try await client.rpcRaw(method: "window.close", params: ["window_id": windowID])
            await refreshHostState(id: hostID)
            showToast("已关闭线程")
        } catch {
            showToast("关闭失败：\(error.localizedDescription)")
        }
    }

    /// Closes one pane of a tab (`block.close`), leaving the tab's other panes open: the tab
    /// menu's Close Pane.
    public func closePane(hostID: String, blockID: String) async {
        do {
            if let client = clients[hostID], client.isConnected {
                _ = try await client.rpcRaw(method: "block.close", params: ["block_id": blockID])
            } else {
                return
            }
            await refreshHostState(id: hostID)
            showToast("已关闭这个分屏")
        } catch {
            showToast("关闭失败：\(error.localizedDescription)")
        }
    }

    // MARK: - Fugue's sidebar menus: tab and session actions

    /// What the tab menu of a terminal tab needs, from Fugue's full list of the session's tabs
    /// (the sidebar may show only the agent ones).
    public func tabMenuState(hostID: String, sessionID: String, windowID: String) -> DeckTabMenuState {
        var state = DeckTabMenuState()
        let fugueID = DeckWindowSnapshot.fugueWindowID(fromDeckID: windowID)
        guard let host = hosts.first(where: { $0.id == hostID }),
              let session = host.allSessions.first(where: { $0.session_id == sessionID }) else { return state }
        let index = session.windows.firstIndex { $0.window_id == fugueID }
        if let index { state.paneCount = max(1, session.windows[index].blocks.count) }
        guard let index else { return state }
        guard let serverID = serverHostID(ofSession: sessionID) else { return state }
        // The session's server (this Mac's or a remote host's) keeps the order, the moves and
        // (with `agent_meta.v1`) the mute.
        state.viaFugue = true
        state.canMute = directServerFeatures[serverID]?.contains(DeckServerFeatureName.agentMeta) == true
        state.isMuted = session.windows[index].muted ?? false
        state.offersWebShellLink = webShellOnByHost[serverID] == true
        state.canMoveUp = index > 0
        state.canMoveDown = index < session.windows.count - 1
        let others = host.allSessions.filter { $0.session_id != sessionID && self.serverHostID(ofSession: $0.session_id) == serverID }
        state.destinations = others.map { .init(sessionID: $0.session_id, name: $0.displayName) }
        state.canMoveToNewSession = session.windows.count > 1
        return state
    }

    /// What the session header's menu needs: whether it can be moved, in the visible sessions' order.
    public func sessionMenuState(hostID: String, sessionID: String) -> DeckSessionMenuState {
        var state = DeckSessionMenuState()
        guard let host = hosts.first(where: { $0.id == hostID }),
              host.allSessions.contains(where: { $0.session_id == sessionID }) else { return state }
        guard let serverID = serverHostID(ofSession: sessionID) else { return state }
        let visible = host.sessions.filter { self.serverHostID(ofSession: $0.session_id) == serverID }
        let order = visible.contains(where: { $0.session_id == sessionID })
            ? visible
            : host.allSessions.filter { self.serverHostID(ofSession: $0.session_id) == serverID }
        state.viaFugue = true
        if let index = order.firstIndex(where: { $0.session_id == sessionID }) {
            state.canMoveUp = index > 0
            state.canMoveDown = index < order.count - 1
        }
        return state
    }

    /// The session the sidebar's background menu acts on (Rename Session…, Close Session): the
    /// selected tab's.
    public var currentSidebarSession: (hostID: String, sessionID: String, name: String)? {
        if let tab = activePendingTab {
            return (tab.hostID, tab.sessionID, sessionDisplayName(hostID: tab.hostID, sessionID: tab.sessionID))
        }
        if selectedAppServerThreadKey == nil, let session = selectedSession {
            return (selectedHostID, session.session_id, session.displayName)
        }
        return nil
    }

    /// A session of this Mac's fugue-server.
    func isThisMacServerSession(_ sessionID: String) -> Bool {
        if case .fugueServer(let hostID)? = sessionTransportByID[sessionID] { return hostID == DeckHostConfig.localMac.id }
        return false
    }

    /// The fugue-server a listed session runs on (its host id), when Deck is connected to it.
    func serverHostID(ofSession sessionID: String) -> String? {
        guard case .fugueServer(let hostID)? = sessionTransportByID[sessionID], connectedClient(hostID: hostID) != nil else { return nil }
        return hostID
    }

    /// The tab menu's Mute Tab / Unmute Tab.
    public func setTabMuted(hostID: String, sessionID: String, windowID: String, muted: Bool) async {
        let fugueID = DeckWindowSnapshot.fugueWindowID(fromDeckID: windowID)
        do {
            guard let server = terminalRoute(session: sessionID) else { return }
            try await server.setWindowMuted(windowID: fugueID, muted: muted)
            await refreshHostState(id: hostID)
        } catch {
            showToast(Self.fugueTooOld(error) ? "这个版本的 Fugue 不支持从 Fugue Agents 静音标签页" : "静音失败：\(error.localizedDescription)")
        }
    }

    /// The tab menu's Copy Web Shell Link: the server's Web Shell link to the block (the row's
    /// agent pane, or the tab's focused one), copied as Fugue's menu copies it.
    public func copyWebShellLink(hostID: String, sessionID: String, windowID: String, blockID: String?,
                                 pasteboard: NSPasteboard = .general) async {
        let fugueID = DeckWindowSnapshot.fugueWindowID(fromDeckID: windowID)
        let target = blockID ?? hosts.first(where: { $0.id == hostID })?.allSessions
            .first(where: { $0.session_id == sessionID })?.windows
            .first(where: { $0.window_id == fugueID })?.focused_block_id
        guard let target, !target.isEmpty else { return }
        do {
            guard let server = terminalRoute(session: sessionID) else { return }
            let url = try await server.webShellLink(blockID: target)
            pasteboard.clearContents()
            pasteboard.setString(url, forType: .string)
            showToast("已复制 Web Shell 链接")
        } catch {
            showToast(Self.fugueTooOld(error) ? "这个版本的 Fugue 不支持从 Fugue Agents 复制 Web Shell 链接" : "复制 Web Shell 链接失败：\(error.localizedDescription)")
        }
    }

    /// The tab menu's Move Tab Up (-1) / Down (1), in the session's tab order.
    public func moveTab(hostID: String, sessionID: String, windowID: String, step: Int) async {
        let fugueID = DeckWindowSnapshot.fugueWindowID(fromDeckID: windowID)
        do {
            guard let server = terminalRoute(session: sessionID),
                  var order = hosts.first(where: { $0.id == hostID })?.allSessions
                      .first(where: { $0.session_id == sessionID })?.windows.map(\.window_id),
                  let index = order.firstIndex(of: fugueID), order.indices.contains(index + step) else { return }
            order.swapAt(index, index + step)
            try await server.reorderWindows(sessionID: sessionID, windowIDs: order)
            await refreshHostState(id: hostID)
        } catch {
            showToast(Self.fugueTooOld(error) ? "这个版本的 Fugue 不支持从 Fugue Agents 移动标签页" : "移动失败：\(error.localizedDescription)")
        }
    }

    /// A tab dragged along its session in the sidebar: the session's listed tabs (Fugue window
    /// ids) in `windowIDs` order. The windows Deck does not list (shell tabs) keep their places.
    public func reorderTabs(hostID: String, sessionID: String, windowIDs: [String]) async {
        do {
            guard let server = terminalRoute(session: sessionID),
                  let all = hosts.first(where: { $0.id == hostID })?.allSessions
                      .first(where: { $0.session_id == sessionID })?.windows.map(\.window_id) else { return }
            let order = DeckTabDragGeometry.completedWindowOrder(listed: windowIDs, all: all)
            guard order != all else { return }
            try await server.reorderWindows(sessionID: sessionID, windowIDs: order)
            await refreshHostState(id: hostID)
        } catch {
            showToast(Self.fugueTooOld(error) ? "这个版本的 Fugue 不支持从 Fugue Agents 移动标签页" : "移动失败：\(error.localizedDescription)")
        }
    }

    /// The tab menu's Move Tab to: another session or a new session. The tab keeps its selection and pin in the session it
    /// lands in. A tab `dropped` into another session goes before `before` (one of its windows),
    /// else after `after`, else at its end; the menu's move puts it at the end.
    public func moveTab(hostID: String, sessionID: String, windowID: String, to destination: DeckTabDestination,
                        before: String? = nil, after: String? = nil, dropped: Bool = false) async {
        let fugueID = DeckWindowSnapshot.fugueWindowID(fromDeckID: windowID)
        let entries = hosts.first(where: { $0.id == hostID })?.sessions
            .first(where: { $0.session_id == sessionID })?.windows
            .filter { $0.fugueWindowID == fugueID }.map(\.window_id) ?? [windowID]
        let wasSelected = selectedHostID == hostID && selectedSessionID == sessionID
            && selectedWindowID.map { entries.contains($0) } == true
        let selectedEntry = selectedWindowID
        let landed: String?
        do {
            guard let server = terminalRoute(session: sessionID) else { return }
            switch destination {
            case .session(let other):
                var index: Int?
                if dropped {
                    let all = hosts.first(where: { $0.id == hostID })?.allSessions
                        .first(where: { $0.session_id == other })?.windows.map(\.window_id) ?? []
                    index = DeckTabDragGeometry.serverIndex(before: before, after: after, all: all)
                }
                landed = try await server.moveWindow(windowID: fugueID, toSessionID: other, index: index)
            case .newSession:
                let label = hosts.first(where: { $0.id == hostID })?.allSessions
                    .first(where: { $0.session_id == sessionID })?.windows
                    .first(where: { $0.window_id == fugueID })?.displayLabel
                landed = try await server.moveWindow(windowID: fugueID, toSessionID: "session:" + UUID().uuidString.lowercased(),
                                                     create: true, label: label)
            }
        } catch {
            showToast(Self.fugueTooOld(error) ? "这个版本的 Fugue 不支持从 Fugue Agents 移动标签页" : "移动失败：\(error.localizedDescription)")
            return
        }
        if let landed, landed != sessionID {
            for entry in entries {
                let old = Self.threadKey(hostID: hostID, sessionID: sessionID, windowID: entry)
                if pinnedThreadKeys.contains(old) {
                    pinnedThreadKeys.remove(old)
                    pinnedThreadKeys.insert(Self.threadKey(hostID: hostID, sessionID: landed, windowID: entry))
                    UserDefaults.standard.set(Array(pinnedThreadKeys), forKey: pinnedThreadsKey)
                }
            }
        }
        await refreshHostState(id: hostID)
        if wasSelected, let landed, let entry = selectedEntry,
           hosts.first(where: { $0.id == hostID })?.sessions.first(where: { $0.session_id == landed })?
               .windows.contains(where: { $0.window_id == entry }) == true {
            selectThread(hostID: hostID, sessionID: landed, windowID: entry)
        }
    }

    /// Places the visible sessions in `listed` order into the slots they occupy in `all`,
    /// leaving sessions Deck does not list (e.g. shell-only sessions) in their places.
    nonisolated static func completedSessionOrder(listed order: [String], all: [String]) -> [String] {
        let listed = Set(order)
        let positions = all.indices.filter { listed.contains(all[$0]) }
        guard positions.count == order.count else { return all }
        var result = all
        for (slot, id) in zip(positions, order) { result[slot] = id }
        return result
    }

    /// The session header's Move Session Up (-1) / Down (1), in the visible sessions' order.
    public func moveSession(hostID: String, sessionID: String, step: Int) async {
        guard let serverID = serverHostID(ofSession: sessionID),
              let host = hosts.first(where: { $0.id == hostID }) else { return }
        let visible = host.sessions.map(\.session_id).filter { self.serverHostID(ofSession: $0) == serverID }
        var order = visible.contains(sessionID)
            ? visible
            : host.allSessions.map(\.session_id).filter { self.serverHostID(ofSession: $0) == serverID }
        guard let index = order.firstIndex(of: sessionID), order.indices.contains(index + step) else { return }
        order.swapAt(index, index + step)
        await reorderSessions(hostID: hostID, sessionIDs: order)
    }

    /// Sessions dragged in the sidebar: puts the listed sessions of `hostID` in `sessionIDs` order
    /// on their fugue-server. Sessions Deck does not list (shell-only sessions) keep their places.
    public func reorderSessions(hostID: String, sessionIDs: [String]) async {
        do {
            guard let first = sessionIDs.first,
                  let serverID = serverHostID(ofSession: first),
                  let server = connectedClient(hostID: serverID),
                  let all = hosts.first(where: { $0.id == hostID })?.allSessions
                      .map(\.session_id).filter({ self.serverHostID(ofSession: $0) == serverID }) else { return }
            let listedForServer = sessionIDs.filter { self.serverHostID(ofSession: $0) == serverID }
            let order = Self.completedSessionOrder(listed: listedForServer, all: all)
            guard order != all else { return }
            try await server.reorderSessions(sessionIDs: order)
            await refreshHostState(id: hostID)
        } catch {
            showToast("移动会话失败：\(error.localizedDescription)")
        }
    }

    /// Whether Fugue answered that it does not have the method (an older Fugue).
    nonisolated static func fugueTooOld(_ error: Error) -> Bool {
        DeckTerminalError.isMethodNotFound(error)
    }

    public func sendComposerMessage() {
        sendComposerMessage(folderChecked: false)
    }

    /// The host and folder the composer's first message starts a session in (a draft or a new
    /// tab); nil for an open conversation.
    var composerFolderTarget: (hostID: String, cwd: String)? {
        if let tab = activePendingTab { return (tab.hostID, tab.cwd) }
        guard !hasActiveThread else { return nil }
        return (activeDraft?.hostID ?? effectiveComposerHostID, effectiveComposerCwd)
    }

    /// `folderChecked`: the folder of a new session was checked (`passFolderGate`) for this send.
    func sendComposerMessage(folderChecked: Bool) {
        let key = activeComposerKey
        let rawText = draftText(for: key)
        let chips = contextChipsByThread[key] ?? []
        // An agent on a remote host reads attachments there, pasted images among them.
        let attachmentHost = chips.contains(where: \.isAttachment) ? composerAttachmentHostID : nil
        var promptChips = chips
        if let attachmentHost {
            if let there = self.chips(chips, on: attachmentHost) {
                promptChips = there
            } else if let refusal = attachmentRefusal(hostID: attachmentHost) {
                showToast(refusal.localizedDescription)
                return
            } else {
                sendOnceAttached(chips, hostID: attachmentHost, composerKey: key, folderChecked: folderChecked)
                return
            }
        }
        let quotes = quotesByThread[key] ?? []
        let prompt = formatDeckPromptWithChips(text: rawText, chips: promptChips)
        // Pasted images are not in the text: they go to the agent on their own way (`DeckImagePaste`).
        let composerImages = DeckPastedImages.shared.images(for: chips)
        let pastedImages = attachmentHost == nil ? composerImages : []
        // A quote is what the prompt is about; it is not sent on its own.
        guard !prompt.isEmpty || !pastedImages.isEmpty else { return }
        // The folder of a new session is checked on its host before anything starts: a missing
        // one holds the send (all of it still in the composer) until it is made or changed.
        if !folderChecked, pendingAgentSwitch == nil, let target = composerFolderTarget,
           !passFolderGate(hostID: target.hostID, cwd: target.cwd, action: .composerSend(composerKey: key)) {
            return
        }
        let formatted = formatDeckPromptWithQuotes(text: prompt, quotes: quotes, destination: composerQuoteDestination)

        // The agent in this terminal is on a screen only the user can answer (trust this folder,
        // hooks, an update): typed text would be lost there and its Enter would pick an option.
        if pendingAgentSwitch == nil, activePendingTab == nil, hasActiveThread, !isActiveThreadAppServer,
           !isDemoShowcase, let gate = activeTranscript?.interstitial {
            showToast("\(activeThreadAgentName) 正在等待你处理「\(gate.subject)」，先在上方选择，消息还在输入框里")
            return
        }

        var hist = promptHistoryByThread[key] ?? []
        if hist.last != rawText && !rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            hist.append(rawText)
            if hist.count > 40 { hist.removeFirst(hist.count - 40) }
            promptHistoryByThread[key] = hist
        }
        draftsByThread.removeValue(forKey: key)
        contextChipsByThread[key] = []
        // The images go with the prompt from here; the composer no longer holds them.
        DeckPastedImages.shared.remove(composerImages.map(\.id))
        if let attachmentHost { forgetAttachmentUploads(chips, hostID: attachmentHost) }
        quotesByThread.removeValue(forKey: key)

        // 1. Staged Cross-Agent Handoff from an existing thread
        if let pending = pendingAgentSwitch {
            let sourceAgent = activeThreadAgentName
            let sourceTitle = activeThreadTitle
            let sourceTurns = activeTranscript?.turns ?? []
            let sourceCwd = activeThreadCwd.isEmpty ? defaultDraftCwd : activeThreadCwd
            // What the new agent can look the conversation up by: its thread on the app-server,
            // or the log its agent writes.
            let sourceLog = Self.conversationLog(of: activeTranscript).flatMap { $0.isEmpty ? nil : $0 }
            let sourceID = selectedAppServerThread?.threadID ?? activeTranscript?.conversation_id
                ?? sourceLog.flatMap(DeckHandoffPrompt.conversationID(logPath:))
            let finalPrompt = pending.carryContextSummary
                ? Self.buildHandoffPrompt(userText: formatted, sourceAgent: sourceAgent, sourceTitle: sourceTitle,
                                          sourceConversationID: sourceID, sourceLogPath: sourceLog, turns: sourceTurns)
                : formatted
            let targetIsLocal = hosts.first(where: { $0.id == pending.targetHostID })?.config.isLocal ?? true
            let offered = offeredModel(pending.targetModelID, effort: pending.targetEffort, agent: pending.targetAgent, isLocal: targetIsLocal)
            pendingAgentSwitch = nil
            ridePromptImages(pastedImages, with: finalPrompt)
            materializeThreadAndSend(
                hostID: pending.targetHostID,
                cwd: sourceCwd,
                agent: pending.targetAgent,
                modelID: offered.modelID,
                effort: offered.effort,
                antigravityOrchestrator: pending.targetAntigravityOrchestrator ?? antigravityOrchestratorConfig,
                accessMode: pending.targetAccessMode,
                planMode: pending.targetPlanMode,
                serviceTier: pending.targetServiceTier,
                existingSessionID: nil,
                text: finalPrompt,
                replacing: currentSwitchSource()
            )
            return
        }

        // 1.5. Active ADE Pending Tab: materialize tab & send prompt immediately
        if let pendingTab = activePendingTab {
            let chosenAgent = effectiveComposerAgent
            ridePromptImages(pastedImages, with: formatted)
            Task {
                await self.launchAgentInPendingTab(
                    tabID: pendingTab.id,
                    agent: chosenAgent,
                    initialPrompt: formatted,
                    folderChecked: true
                )
            }
            return
        }

        // 2. Inline Draft / Hero Mode
        if !hasActiveThread {
            let draft = activeDraft ?? DeckDraftThread(
                hostID: effectiveComposerHostID,
                cwd: effectiveComposerCwd,
                agent: effectiveComposerAgent,
                modelID: effectiveComposerSelectedModelID,
                effort: effectiveComposerEffort,
                antigravityOrchestrator: effectiveAntigravityOrchestratorConfig,
                accessMode: effectiveComposerAccessMode,
                planMode: effectiveComposerPlanMode
            )
            // A registered command's model is its own; the lists are the usual agent's.
            let offered = draft.commandID != nil ? (modelID: draft.modelID, effort: draft.effort)
                : offeredModel(draft.modelID, effort: draft.effort, agent: draft.agent, isLocal: effectiveComposerIsLocal)
            activeDraft = nil
            ridePromptImages(pastedImages, with: formatted)
            materializeThreadAndSend(
                hostID: draft.hostID,
                cwd: draft.cwd,
                agent: draft.agent,
                // With the draft gone these are the usual agent's: not for a registered command.
                modelID: offered.modelID ?? (draft.commandID == nil ? effectiveComposerSelectedModelID : nil),
                effort: offered.effort ?? (draft.commandID == nil ? effectiveComposerEffort : nil),
                antigravityOrchestrator: draft.antigravityOrchestrator ?? antigravityOrchestratorConfig,
                accessMode: draft.accessMode,
                planMode: draft.planMode,
                serviceTier: draft.serviceTier,
                registered: agentCommandRef(hostID: draft.hostID, id: draft.commandID),
                existingSessionID: draft.existingSessionID,
                text: formatted
            )
            return
        }

        // 3. Normal Active Thread
        if let appThread = selectedAppServerThread {
            ridePromptImages(pastedImages, with: formatted)
            sendAppServerTurnOrSteer(thread: appThread, text: formatted)
            return
        }

        if isDemoShowcase {
            if let activeThreadKey, var tr = demoTranscripts[activeThreadKey] {
                tr.turns.append(DeckTranscriptTurn(id: "demo-user-\(tr.turns.count)", kind: .user, text: formatted))
                tr.activity = .working
                tr.approval = nil
                demoTranscripts[activeThreadKey] = tr
                activeTranscript = tr
                threadActivityByKey[activeThreadKey] = .working
                workingSinceByThread[activeThreadKey] = Date()
            }
            scrollToBottomTrigger &+= 1
            return
        }

        let threadKey = activeThreadKey
        let agent = currentThreadAgentPreset
        // A lone `/command` for Cursor (and Antigravity) goes with a space after it:
        // Enter in their `/` list would take its highlighted entry, not always the one typed.
        let commandSequence = DeckPromptDelivery.commandSequence(formatted, cli: composerCLI)
        let shownText = Self.pendingPromptText(formatted, imageCount: pastedImages.count)
        let shownImages = Self.turnImages(pastedImages)
        // What the composer held, for 编辑 on the prompt's bubble while it has not gone yet.
        let draft = DeckPromptDraft(text: rawText, chips: chips, quotes: quotes, images: composerImages)
        // The agents answer `/btw` at once, beside the running turn: it is not held for a model
        // switch, does not take the switch's commands, and does not start or restart "working".
        let sideQuestion = DeckPromptDelivery.sideQuestion(formatted, cli: composerCLI)
        let switchFirst = sideQuestion == nil
            && (threadKey.map { !(pendingTerminalSettingsByThread[$0]?.isEmpty ?? true) || terminalSettingsApplyTasks[$0] != nil } ?? false)
        // Shown as waiting, with its images, while a model / effort switch goes in first. The
        // same bubble stays when the prompt goes (`notePendingPrompt(replacing:)`).
        var held: String?
        if switchFirst, let threadKey {
            notePendingPrompt(shownText, images: shownImages, threadKey: threadKey, transcript: activeTranscript, draft: draft)
            held = pendingPromptsByThread[threadKey]?.last?.id
            if let held { heldPromptIDs.insert(held) }
            scrollToBottomTrigger &+= 1
        }
        let heldID = held
        // Deck reads this terminal's input box (a local tab): a pending model / effort switch is
        // typed before the prompt, each command taken by the agent first. Elsewhere it goes with
        // the prompt, once the agent is idle, with time for each command.
        let readable = selectedTerminalInputIsReadable
        // A terminal whose server publishes activity is told of the prompt first (it holds the
        // tab working until the agent takes it up); Deck holds it itself otherwise.
        let promptBlockID = selectedBlock?.block_id
        let serverHolds = sideQuestion == nil && commandSequence == nil
            && serverHoldsSentPrompts(threadKey: threadKey, blockID: promptBlockID)
        let deliverNow = { [weak self] (heldByServer: Bool, agentBusy: Bool) in
            guard let self else { return }
            // Taken back into the composer (编辑) while Deck held it: it does not go.
            if self.takeWithdrawal(of: heldID) { return }
            let commands = readable || sideQuestion != nil ? [] : (threadKey.map { self.takePendingTerminalSettings(threadKey: $0, agent: agent).map(\.command) } ?? [])
            if !pastedImages.isEmpty {
                // Typed, not queued: the images are pasted into the agent's input first.
                self.sendTerminalPrompt(formatted, images: pastedImages, after: commands, threadKey: threadKey)
            } else if !commands.isEmpty {
                self.sendInOrder(commands + [commandSequence ?? Self.promptSequence(formatted)], gap: Self.unreadTerminalCommandGapNanoseconds)
            } else if let commandSequence {
                self.sendRawInput(commandSequence, prompt: true)
            } else {
                self.sendTerminalPrompt(formatted)
            }
            if let threadKey, let sideQuestion, let target = self.serverSideQuestionTarget() {
                self.noteServerSideQuestion(sideQuestion, agent: target.agent, threadKey: threadKey,
                                            readable: target.threadKey == threadKey && target.route.call != nil)
            } else if let threadKey, let sideQuestion {
                self.noteSideQuestion(sideQuestion, threadKey: threadKey, readable: self.terminalInputTarget()?.threadKey == threadKey)
            } else if let threadKey {
                let promptID = self.notePendingPrompt(shownText, images: shownImages,
                                                      threadKey: threadKey, transcript: self.activeTranscript, replacing: heldID,
                                                      agentBusy: agentBusy, draft: draft)
                if !heldByServer {
                    self.noteSentPromptAwaitingStart(promptID: promptID, threadKey: threadKey)
                    self.workingSinceByThread[threadKey] = Date()
                    self.threadActivityByKey[threadKey] = .working
                }
            }
            self.scrollToBottomTrigger &+= 1
        }
        let deliver = { [weak self] in
            guard let self else { return }
            if self.takeWithdrawal(of: heldID) { return }
            // Before the server is told: it holds the tab working for this prompt from then on.
            let agentBusy = threadKey.map { self.agentIsBusy(threadKey: $0, transcript: self.activeTranscript) } ?? false
            guard serverHolds, let promptBlockID else {
                deliverNow(false, agentBusy)
                return
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                let held = await self.notifyPromptSent(blockID: promptBlockID, text: formatted)
                deliverNow(held, agentBusy)
            }
        }
        // A prompt that could not go is never lost: back in the composer, with why.
        let putBack = { [weak self] (message: String) in
            guard let self, let threadKey else { return }
            // Already back in the composer (编辑): nothing to put back.
            if self.takeWithdrawal(of: heldID) { return }
            if let heldID {
                self.heldPromptIDs.remove(heldID)
                self.dropPendingPrompt(id: heldID, threadKey: threadKey)
            }
            let current = self.draftsByThread[threadKey] ?? ""
            self.draftsByThread[threadKey] = current.isEmpty ? rawText : rawText + "\n\n" + current
            if !quotes.isEmpty { self.quotesByThread[threadKey] = quotes }
            self.keepUnsentImages(pastedImages, threadKey: threadKey)
            self.showToast(message, warning: true)
        }
        // Codex 0.179 can leave a fresh "queue" item waiting indefinitely
        // after a manual Esc. Start the next prompt through its live TUI.
        // Do not clear a draft or a previous queued message restored by Esc.
        if !switchFirst, pastedImages.isEmpty, DeckPromptDelivery.canQueue(formatted),
           agent == .codex || agent == .trae, let threadKey, let blockID = promptBlockID,
           isThisMacTerminal(blockID), Self.turnEndedByInterrupt(activeTranscript),
           let route = terminalRoute(block: blockID), let (_, port) = terminalInputTarget() {
            let submits = serverSubmitsPrompts(hostID: selectedHostID)
            let conversation = Self.conversationLog(of: activeTranscript)
            Task { [weak self] in
                guard let self else { return }
                guard self.promptEditsInFlight.insert(threadKey).inserted else {
                    putBack("终端正在处理上一条消息，请稍后再发")
                    return
                }
                defer { self.promptEditsInFlight.remove(threadKey) }
                guard await route.stillRunsAgent(blockID: blockID, agent: agent),
                      let box = await port.readBox(), !box.hasTokens, box.text.isEmpty,
                      self.activeThreadKey == threadKey, self.selectedBlock?.block_id == blockID,
                      Self.conversationLog(of: self.activeTranscript) == conversation,
                      self.activeTranscript?.interstitial == nil, self.activeTranscript?.approval == nil,
                      self.activeTranscript?.pending_question?.isAsyncQuestion != false else {
                    putBack("终端尚未就绪或有未发送内容，消息已放回输入框")
                    return
                }
                let promptID = self.notePendingPrompt(shownText, images: shownImages, threadKey: threadKey,
                                                      transcript: self.activeTranscript, agentBusy: false, draft: draft)
                self.scrollToBottomTrigger &+= 1
                do {
                    if submits {
                        try await route.submitPrompt(blockID: blockID, text: formatted, bracketed: true)
                    } else {
                        let paste = formatted.replacingOccurrences(of: "\u{1b}", with: "")
                        try await port.typeAndSubmit("\u{1b}[200~" + paste + "\u{1b}[201~")
                    }
                } catch {
                    if let promptID {
                        self.dropPendingPrompt(id: promptID, threadKey: threadKey)
                    }
                    putBack("未确认消息送达，请检查终端后再试")
                    return
                }
                guard self.activeThreadKey == threadKey else { return }
                await self.refreshActiveBlockDetails(silent: true, background: true)
            }
            return
        }
        // The terminal's input box may hold text typed there: emptied first,
        // so the prompt does not land after it.
        let served = threadKey.map { agentQueueCall(threadKey: $0) != nil } ?? false
        guard terminalInputTarget() != nil || served || switchFirst else {
            deliver()
            return
        }
        Task { [weak self] in
            guard let self else { return }
            if switchFirst, let threadKey {
                let switched = readable
                    ? await self.applyTerminalSettingsBeforePrompt(threadKey: threadKey)
                    : await self.waitUntilTerminalAgentIdle(threadKey: threadKey)
                // Kept while it goes: `deliver` turns the held bubble into the sent prompt.
                guard switched else {
                    putBack("\(agent.shortName) 没能先切换模型，这条消息没有发出，已放回输入框")
                    return
                }
            }
            if await self.clearTerminalInputBeforeSending() {
                deliver()
            } else {
                putBack("\(self.terminalInputFailure)，没有发送")
            }
        }
    }

    private func materializeThreadAndSend(
        hostID: String,
        cwd: String,
        agent: DeckAgentPreset,
        modelID: String?,
        effort: String?,
        antigravityOrchestrator: DeckAntigravityOrchestratorConfig? = nil,
        accessMode: DeckAccessMode,
        planMode: Bool,
        serviceTier: String? = nil,
        registered: DeckAgentCommandRef? = nil,
        existingSessionID: String?,
        text: String,
        replacing: DeckSwitchSource? = nil,
        featuresChecked: Bool = false,
        outgoingID shownOutgoingID: String? = nil
    ) {
        let resolvedCwd = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
        // `~` is the host's home (a remote host's, not this Mac's).
        let expandedCwd = resolvedCwd.isEmpty
            ? defaultCwd(forHost: hostID)
            : resolveTypedPath(resolvedCwd, hostID: hostID)
        let isLocal = hosts.first(where: { $0.id == hostID })?.config.isLocal ?? true
        // A registered command always runs in a tab: the app-server is the usual account's.
        let appProvider: DeckAppServerProvider? = isLocal && registered == nil
            ? (agent == .codex ? .codex : (agent == .trae ? .traex : nil)) : nil
        // Shown as sent from now, before the agent or the thread it goes to exists.
        let outgoingID = featuresChecked ? shownOutgoingID : (isDemoShowcase ? nil : showOutgoingPrompt(text))
        // The same send again, once Deck knows whether this Mac's server hosts the app-server.
        let sendAgain = { [weak self] in
            self?.materializeThreadAndSend(
                hostID: hostID, cwd: cwd, agent: agent, modelID: modelID, effort: effort,
                antigravityOrchestrator: antigravityOrchestrator, accessMode: accessMode, planMode: planMode,
                serviceTier: serviceTier, registered: registered, existingSessionID: existingSessionID, text: text, replacing: replacing,
                featuresChecked: true, outgoingID: outgoingID
            )
        }
        // The speed picked for the new conversation, if its model offers it (Codex only).
        let launchTier = launchServiceTier(serviceTier, agent: agent, modelID: modelID, isLocal: isLocal,
                                           registered: registered, hostID: hostID)
        // Deck has not read this Mac's server's features yet (it has just launched or
        // reconnected), and they decide where Codex/TRAE start: in a tab on the server's hosted
        // app-server, or on Deck's own app-server for an older server. The send waits for them;
        // it took Deck's own path, which then declined to start once the features came in, and
        // the prompt was dropped ("App-Server 未启动", the composer already emptied).
        if let appProvider, existingSessionID == nil, !isDemoShowcase, !featuresChecked,
           directServerFeatures[DeckHostConfig.localMac.id] == nil, deckRunsOwnAppServer(appProvider) {
            Task {
                _ = await thisMacHostsAppServerAfterFeatures()
                sendAgain()
            }
            return
        }

        // With the server's app-server the CLI starts in a tab like the other agents (the server
        // attaches it), and Deck shows that tab's conversation.
        if let appProvider,
           existingSessionID == nil,
           (isDemoShowcase ? appServerRuntime(for: appProvider)?.isAvailable == true : deckRunsOwnAppServer(appProvider)) {
            if isDemoShowcase {
                let tid = "demo-\(appProvider.rawValue)-\(UUID().uuidString.prefix(6))"
                let summary = DeckAppServerThreadSummary(
                    provider: appProvider,
                    threadID: tid,
                    name: "",
                    preview: text,
                    cwd: expandedCwd,
                    model: modelID,
                    reasoningEffort: effort,
                    gitBranch: "main",
                    updatedAt: Date().timeIntervalSince1970,
                    statusType: "active"
                )
                if let rIdx = appServerRuntimes.firstIndex(where: { $0.provider == appProvider }) {
                    appServerRuntimes[rIdx].threads.insert(summary, at: 0)
                }
                let key = summary.id
                deckOwnedAppServerKeys.insert(key)
                if let modelID, !modelID.isEmpty { selectedModelByThread[key] = modelID }
                if let effort, !effort.isEmpty { selectedEffortByThread[key] = effort }
                accessModeByThread[key] = accessMode
                planModeByThread[key] = planMode
                if let launchTier { serviceTierByThread[key] = launchTier }
                demoTranscripts[key] = DeckStructuredTranscript(
                    agent_name: appProvider.displayName,
                    activity: .working,
                    source: "app_server_\(appProvider.rawValue)",
                    source_path: nil,
                    approval: nil,
                    turns: [DeckTranscriptTurn(id: "u-0", kind: .user, text: text)],
                    viewport_tail: ""
                )
                threadActivityByKey[key] = .working
                workingSinceByThread[key] = Date()
                if let replacing {
                    if !replacing.title.isEmpty,
                       let rIdx = appServerRuntimes.firstIndex(where: { $0.provider == appProvider }),
                       let tIdx = appServerRuntimes[rIdx].threads.firstIndex(where: { $0.threadID == tid }) {
                        appServerRuntimes[rIdx].threads[tIdx].name = replacing.title
                    }
                    completeSwitch(replacing, newKey: key, nextAgentName: appProvider.displayName)
                }
                selectAppServerThread(provider: appProvider, threadID: tid)
                showToast("已切换至 \(appProvider.displayName) 并发送")
                return
            }

            Task {
                if appServerClients[appProvider]?.isRunning != true {
                    await connectAppServer(provider: appProvider)
                }
                guard let client = appServerClients[appProvider], client.isRunning else {
                    // This Mac's server turned out to host the app-server: a tab, as for the rest.
                    if thisMacHostsAppServer {
                        sendAgain()
                        return
                    }
                    // Nothing started: the message goes back where it was written.
                    endOutgoingPrompt(outgoingID)
                    if replacing == nil {
                        if !hasActiveThread {
                            activeDraft = DeckDraftThread(
                                hostID: hostID, cwd: cwd, agent: agent, modelID: modelID, effort: effort,
                                antigravityOrchestrator: antigravityOrchestrator, accessMode: accessMode, planMode: planMode
                            )
                            activeDraft?.serviceTier = serviceTier
                        }
                        keepUnsentImages(takePromptImages(for: text), threadKey: Self.draftComposerKey)
                        restoreUnsentPrompt(text, composerKey: Self.draftComposerKey)
                    }
                    showToast("\(appProvider.displayName) App-Server 未启动，消息没有发送，放回了输入框")
                    return
                }
                // A failure before the thread shows the prompt takes the bubble away with it.
                defer { endOutgoingPrompt(outgoingID) }
                do {
                    let created = try await client.startThread(
                        cwd: expandedCwd, model: modelID, accessMode: accessMode, serviceTier: launchTier
                    )
                    let key = created.id
                    resumedAppServerThreadKeys.insert(key)
                    deckOwnedAppServerKeys.insert(key)
                    if let modelID, !modelID.isEmpty { selectedModelByThread[key] = modelID }
                    if let effort, !effort.isEmpty { selectedEffortByThread[key] = effort }
                    accessModeByThread[key] = accessMode
                    planModeByThread[key] = planMode
                    if let launchTier { serviceTierByThread[key] = launchTier }

                    var insertedThread = created
                    var adoptedTab = false
                    if let replacing {
                        // Claim the tab the previous agent used, so no second tab appears. What runs
                        // in it is replaced below, once the new thread has a turn to show.
                        // A tab of this Mac's server is linked by the server.
                        let thisMacTab = replacing.sessionID.map { isThisMacServerSession($0) } == true
                        if thisMacTab,
                           let sessionID = replacing.sessionID,
                           let windowID = replacing.windowID,
                           let blockID = replacing.blockIDs.first {
                            linkedTerminalByAppServerKey[key] = DeckTerminalLink(
                                socketPath: deckThisMacServerLinkSocket,
                                appPID: 0,
                                sessionID: sessionID,
                                windowID: windowID,
                                blockID: blockID
                            )
                            persistLinkedTerminalTabs()
                            reapplyVisibleSessions(hostID: DeckHostConfig.localMac.id)
                            adoptedTab = true
                        }
                        if !replacing.title.isEmpty {
                            insertedThread.name = replacing.title
                            try? await client.setThreadName(threadID: created.threadID, name: replacing.title)
                        }
                        completeSwitch(
                            replacing,
                            newKey: key,
                            nextAgentName: appProvider.displayName,
                            retireSource: adoptedTab || replacing.isAppServerThread
                        )
                    }

                    if let rIdx = appServerRuntimes.firstIndex(where: { $0.provider == appProvider }) {
                        appServerRuntimes[rIdx].threads.removeAll(where: { $0.threadID == created.threadID })
                        appServerRuntimes[rIdx].threads.insert(insertedThread, at: 0)
                    }
                    selectAppServerThread(provider: appProvider, threadID: created.threadID)
                    let shownImages = promptTurnImages(for: text)
                    mutateAppServerTranscript(key: key, provider: appProvider) { tr in
                        tr.turns.append(DeckTranscriptTurn(id: "user-\(UUID().uuidString)", kind: .user, text: text, images: shownImages))
                        tr.activity = .working
                    }
                    // The thread shows the prompt as its own turn from here.
                    endOutgoingPrompt(outgoingID)
                    threadActivityByKey[key] = .working
                    workingSinceByThread[key] = Date()
                    scrollToBottomTrigger &+= 1

                    if !adoptedTab {
                        Task { [weak self] in
                            _ = await self?.ensureLinkedTerminalTabForAppServerThread(
                                provider: appProvider,
                                threadID: created.threadID,
                                cwd: expandedCwd,
                                title: replacing?.title.isEmpty == false ? replacing!.title : String(text.prefix(48))
                            )
                        }
                    }

                    let imagePaths = appServerImagePaths(for: text)
                    defer { releaseAppServerImages(imagePaths) }
                    if let turnID = try await client.startTurn(
                        threadID: created.threadID,
                        text: text,
                        images: imagePaths,
                        model: modelID,
                        effort: effort,
                        accessMode: accessMode,
                        planMode: planMode,
                        serviceTier: launchTier
                    ) {
                        activeTurnIDByThread[key] = turnID
                    }

                    if adoptedTab, let replacing {
                        // The thread has its first turn now, so the terminal UI can resume it.
                        if let tab = await replaceProgramInTab(
                            of: replacing,
                            command: linkedTabCommand(provider: appProvider, threadID: created.threadID),
                            cwd: expandedCwd
                        ) {
                            linkedTerminalByAppServerKey[key]?.blockID = tab.blockID
                            persistLinkedTerminalTabs()
                        }
                        await refreshHostState(id: DeckHostConfig.localMac.id)
                    } else {
                        await attachTerminalUI(toLinkedTabOf: key)
                    }
                } catch {
                    showToast("新建并发送失败：\(error.localizedDescription)")
                }
            }
            return
        }

        // Fugue Server path (Claude Code / Antigravity / Remote Host)
        if isDemoShowcase {
            let wid = "w-\(UUID().uuidString.prefix(5))"
            let sid = existingSessionID ?? "s-\(UUID().uuidString.prefix(5))"
            let bid = "b-\(UUID().uuidString.prefix(5))"
            let prog = agent.defaultLabel
            let blk = DeckBlockSnapshot(
                block_id: bid, window_id: wid, session_id: sid, title: agent.shortName, label: nil,
                program_name: prog, cwd: expandedCwd, cols: 120, rows: 36, pid: 42999, foreground_group: 42999,
                starting: false, exited: nil, output_seq: 1,
                statuses: [prog: DeckProgramStatus(id: prog, state: 2, kind: 1, progress: 0, app: prog, message: "", title: agent.shortName, updated_at_ms: 0)]
            )
            let win = DeckWindowSnapshot(window_id: wid, session_id: sid, label: "\(agent.shortName) Session", focused_block_id: bid, blocks: [blk])
            if let hIdx = hosts.firstIndex(where: { $0.id == hostID }) {
                if let sIdx = hosts[hIdx].sessions.firstIndex(where: { $0.session_id == sid }) {
                    hosts[hIdx].sessions[sIdx].windows.append(win)
                } else {
                    let projectName = URL(fileURLWithPath: expandedCwd).lastPathComponent
                    let sess = DeckSessionSnapshot(
                        session_id: sid,
                        label: projectName.isEmpty ? agent.shortName : projectName,
                        cwd: expandedCwd,
                        active_window_id: wid,
                        revision: 1,
                        windows: [win]
                    )
                    hosts[hIdx].sessions.append(sess)
                    hosts[hIdx].allSessions.append(sess)
                }
            }
            let key = Self.threadKey(hostID: hostID, sessionID: sid, windowID: wid)
            if agent == .claude, let modelID { selectedModelByThread[key] = modelID }
            demoTranscripts[key] = DeckStructuredTranscript(
                agent_name: agent.shortName,
                activity: .working,
                source: "track_a_\(prog)",
                source_path: nil,
                approval: nil,
                turns: [DeckTranscriptTurn(id: "u-0", kind: .user, text: text)],
                viewport_tail: ""
            )
            if let replacing {
                completeSwitch(replacing, newKey: key, nextAgentName: agent.shortName)
            }
            selectThread(hostID: hostID, sessionID: sid, windowID: wid)
            showToast(replacing == nil ? "已启动 \(agent.shortName) 并发送" : "已切换至 \(agent.shortName) 并发送")
            return
        }

        Task {
            var (launch, agyOrchestrator) = cliLaunch(
                agent: agent, modelID: modelID, effort: effort,
                antigravityOrchestrator: antigravityOrchestrator, isLocal: isLocal, serviceTier: launchTier,
                registered: registered
            )
            // The first prompt goes on the agent's command line, where the servers pass it.
            let serversPass = startsWithPromptOnCommandLine(hostID: hostID, agent: agent)
                && (replacing.map { startsWithPromptOnCommandLine(hostID: $0.hostID, agent: agent) } ?? true)
            let promptOnCommandLine = isDemoShowcase || !serversPass ? nil
                : DeckAgentLaunch.commandLinePrompt(agent: agent, prompt: text, hasImages: hasPromptImages(for: text))
            if let promptOnCommandLine { launch = launch.withFirstPrompt(promptOnCommandLine) }
            var switchedInPlace = false
            var launched: LaunchedTerminal?
            if let replacing,
               let tab = await restartAgentInTab(
                   of: replacing, agent: agent, launch: launch, cwd: expandedCwd, firstPrompt: text, alwaysSelect: true
               ) {
                // Same terminal tab, new agent: the row stays where it is.
                showToast("已在当前 Tab 切换至 \(agent.shortName)")
                switchedInPlace = true
                launched = LaunchedTerminal(hostID: replacing.hostID, sessionID: tab.sessionID, windowID: tab.windowID)
            }
            if !switchedInPlace {
                launched = await createThread(
                    hostID: hostID,
                    agent: agent,
                    sessionLabel: replacing?.title ?? "",
                    cwd: expandedCwd,
                    inExistingSessionID: existingSessionID ?? (replacing?.isAppServerThread == false ? replacing?.sessionID : nil),
                    launch: launch
                )
                // The folder went missing after it was checked: nothing started, and the draft
                // comes back with the message, for the folder to be made or changed.
                if launched == nil, replacing == nil, let refusal = lastFolderRefusal, refusal.hostID == hostID {
                    lastFolderRefusal = nil
                    endOutgoingPrompt(outgoingID)
                    activeDraft = DeckDraftThread(
                        hostID: hostID, cwd: refusal.path, agent: agent, modelID: modelID, effort: effort,
                        antigravityOrchestrator: antigravityOrchestrator, accessMode: accessMode, planMode: planMode,
                        existingSessionID: existingSessionID
                    )
                    activeDraft?.serviceTier = serviceTier
                    restoreUnsentPrompt(text, composerKey: Self.draftComposerKey)
                    showFolderProblem(hostID: hostID, path: refusal.path, problem: refusal.problem,
                                      action: .composerSend(composerKey: Self.draftComposerKey))
                    return
                }
                // Its command did not start: the draft comes back the same way.
                if launched == nil, replacing == nil, let failure = lastCommandFailure {
                    lastCommandFailure = nil
                    endOutgoingPrompt(outgoingID)
                    var draft = DeckDraftThread(
                        hostID: hostID, cwd: cwd, agent: agent, modelID: modelID, effort: effort,
                        antigravityOrchestrator: antigravityOrchestrator, accessMode: accessMode, planMode: planMode,
                        existingSessionID: existingSessionID
                    )
                    draft.commandID = registered?.id
                    draft.serviceTier = serviceTier
                    heldBackByCommandFailure(failure, draft: draft, prompt: text)
                    return
                }
                // The tab could not be re-purposed (for example a remote host): the new tab still
                // carries the earlier conversation, and the old tab is left untouched.
                if let replacing, let newKey = activeThreadKey, newKey != replacing.threadKey {
                    completeSwitch(replacing, newKey: newKey, nextAgentName: agent.shortName, retireSource: false)
                }
            }
            if let newKey = activeThreadKey {
                if switchedInPlace {
                    // The tab kept its key; the previous agent's model choices do not apply any more.
                    selectedModelByThread.removeValue(forKey: newKey)
                    selectedEffortByThread.removeValue(forKey: newKey)
                    antigravityOrchestratorByThread.removeValue(forKey: newKey)
                    serviceTierByThread.removeValue(forKey: newKey)
                }
                if let launchTier { serviceTierByThread[newKey] = launchTier }
                rememberStart(of: newKey, modelID: modelID, effort: effort)
                if let agyOrchestrator { antigravityOrchestratorByThread[newKey] = agyOrchestrator }
            }
            // Working from now: the prompt goes in once the agent takes input (or comes back
            // into the input box, and the tab is idle again).
            if let newKey = activeThreadKey {
                workingSinceByThread[newKey] = Date()
                threadActivityByKey[newKey] = .working
            }
            // The tab the agent starts in is selected now: the bubble goes with it.
            followOutgoingPrompt(outgoingID)
            scrollToBottomTrigger &+= 1
            await self.sendFirstPromptWhenReady(text, agentName: agent.shortName, in: launched, onCommandLine: promptOnCommandLine != nil)
            // Whatever became of the prompt, the tab has taken the bubble over or the send failed.
            endOutgoingPrompt(outgoingID)
        }
    }

    private func sendAppServerTurnOrSteer(thread: DeckAppServerThreadSummary, text: String) {
        let key = thread.id
        if isDemoShowcase {
            var tr = demoTranscripts[key] ?? appServerTranscripts[key] ?? DeckStructuredTranscript(
                agent_name: thread.provider.displayName,
                activity: .working,
                source: "app_server",
                source_path: nil,
                approval: nil,
                turns: [],
                viewport_tail: ""
            )
            tr.turns.append(DeckTranscriptTurn(id: "demo-u-\(tr.turns.count)", kind: .user, text: text))
            tr.activity = .working
            demoTranscripts[key] = tr
            activeTranscript = tr
            threadActivityByKey[key] = .working
            workingSinceByThread[key] = Date()
            pendingApprovalByThread.removeValue(forKey: key)
            scrollToBottomTrigger &+= 1
            return
        }

        guard let client = appServerClients[thread.provider], client.isRunning else {
            keepUnsentImages(takePromptImages(for: text), threadKey: key)
            showToast("\(thread.provider.displayName) App-Server 未连接")
            return
        }

        let isWorking = threadActivityByKey[key] == .working
        let activeTurnID = activeTurnIDByThread[key]
        let shownImages = promptTurnImages(for: text)
        let imagePaths = appServerImagePaths(for: text)

        // Optimistically show user message & working state
        mutateAppServerTranscript(key: key, provider: thread.provider) { tr in
            tr.turns.append(DeckTranscriptTurn(id: "user-\(UUID().uuidString)", kind: .user, text: text, images: shownImages))
            tr.activity = .working
        }
        threadActivityByKey[key] = .working
        workingSinceByThread[key] = workingSinceByThread[key] ?? Date()
        scrollToBottomTrigger &+= 1

        let model = activeSelectedModelID
        let effort = activeSelectedEffort
        // Only a mode picked in Deck goes with the turn; otherwise the thread keeps its own.
        let accessMode = accessModeByThread[key]
        let planMode = activePlanMode
        // The speed picked for the conversation, checked against the turn's model (not steering).
        let serviceTier = serviceTierForTurn(
            threadKey: key,
            model: model.flatMap { mid in activeAppServerModels.first { $0.model == mid || $0.id == mid } }
        )

        Task {
            do {
                if !resumedAppServerThreadKeys.contains(key) {
                    _ = try? await client.resumeThread(
                        threadID: thread.threadID,
                        cwd: thread.cwd,
                        model: model,
                        accessMode: accessMode
                    )
                    resumedAppServerThreadKeys.insert(key)
                }

                defer { releaseAppServerImages(imagePaths) }
                if isWorking, let activeTurnID, !activeTurnID.isEmpty {
                    try await client.steerTurn(
                        threadID: thread.threadID,
                        expectedTurnID: activeTurnID,
                        text: text,
                        images: imagePaths
                    )
                    showToast("已向进行中的轮次追加引导 (Steer)")
                } else {
                    if let newTurnID = try await client.startTurn(
                        threadID: thread.threadID,
                        text: text,
                        images: imagePaths,
                        model: model,
                        effort: effort,
                        accessMode: accessMode,
                        planMode: planMode,
                        serviceTier: serviceTier
                    ) {
                        activeTurnIDByThread[key] = newTurnID
                    }
                    await attachTerminalUI(toLinkedTabOf: key)
                }
            } catch {
                threadActivityByKey[key] = .error
                workingSinceByThread.removeValue(forKey: key)
                mutateAppServerTranscript(key: key, provider: thread.provider) { tr in
                    tr.activity = .error
                }
                showToast("发送失败：\(error.localizedDescription)")
            }
        }
    }

    public func sendPrompt(_ text: String) {
        sendRawInput(Self.promptSequence(text), prompt: true)
    }

    /// A prompt for the selected terminal tab. A local Codex / TRAE tab whose thread is known gets
    /// it through the agent's own queue (its app-server starts the turn, as Deck does for its own
    /// threads); anything else, or when that fails, has it typed: text, a pause, Enter.
    func sendTerminalPrompt(_ text: String) {
        guard !isDemoShowcase, DeckPromptDelivery.canQueue(text),
              let blk = selectedBlock,
              isThisMacTerminal(blk.block_id) else {
            sendPrompt(text)
            return
        }
        let threadKey = activeThreadKey
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let call = hostedAppServerProvider(for: blk) == nil ? nil : threadKey.flatMap { agentQueueCall(threadKey: $0) }
        Task { [weak self] in
            // A CLI on this Mac's server's app-server: a turn on its thread, nothing typed.
            if await self?.sendHostedAppServerPrompt(block: blk, text: trimmed) == true {
                try? await Task.sleep(nanoseconds: 300_000_000)
                await self?.refreshActiveBlockDetails(silent: true, background: true)
                return
            }
            let queued: Bool = if let call {
                // Codex's queue only while it works: at rest, or after an interrupt, a prompt
                // left there would wait for the next typed one.
                (try? await call("add", trimmed))?.queued == true
            } else { await Task.detached(priority: .userInitiated) {
                guard let target = DeckPromptDelivery.queueTarget(block: blk) else { return false }
                do {
                    try DeckPromptDelivery.runQueue(target: target, text: trimmed)
                    return true
                } catch {
                    NSLog("[FugueDeck] queue for %@ failed, typing instead: %@", target.threadID, error.localizedDescription)
                    return false
                }
            }.value }
            guard let self else { return }
            if queued {
                self.noteAgentQueueDelivery(trimmed, threadKey: threadKey)
                try? await Task.sleep(nanoseconds: 600_000_000)
                await self.refreshActiveBlockDetails(silent: true, background: true)
                return
            }
            // Typed into the tab the prompt was written for, even if another is selected now.
            if self.selectedBlock?.block_id == blk.block_id {
                self.sendPrompt(trimmed)
            } else if let route = self.terminalRoute(block: blk.block_id) {
                self.sendToTerminal(route, blockID: blk.block_id, sequence: Self.promptSequence(trimmed), prompt: true)
            } else {
                self.dropPendingPrompt(sequence: trimmed, threadKey: threadKey)
                self.showToast("发送失败：找不到这个终端")
            }
        }
    }

    /// What the terminal gets for a prompt: its text, then Enter.
    static func promptSequence(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "\r" : trimmed + "\r"
    }

    /// Commands and prompts for the selected terminal, one after another: each send runs in a task
    /// of its own, so two sent at once could arrive swapped. The pause lets the agent take a command
    /// (`/model`) before the next input reaches it.
    func sendInOrder(_ sequences: [String], gap: UInt64 = 400_000_000) {
        Task { @MainActor [weak self] in
            for (index, sequence) in sequences.enumerated() {
                if index > 0 { try? await Task.sleep(nanoseconds: gap) }
                self?.sendRawInput(sequence, prompt: true)
            }
        }
    }

    public func interruptAgent() {
        if let appThread = selectedAppServerThread {
            let key = appThread.id
            if isDemoShowcase {
                threadActivityByKey[key] = .idle
                workingSinceByThread.removeValue(forKey: key)
                if var tr = demoTranscripts[key] {
                    tr.activity = .idle
                    demoTranscripts[key] = tr
                    activeTranscript = tr
                }
                showToast("已中断 \(appThread.provider.displayName) 生成")
                return
            }
            guard let client = appServerClients[appThread.provider], client.isRunning else {
                showToast("未连接到 Agent，无法中断")
                return
            }
            guard interruptsInFlight.insert(key).inserted else { return }
            let knownTurn = activeTurnIDByThread[key]
            Task {
                defer { interruptsInFlight.remove(key) }
                do {
                    // Reopening an active thread can miss its turn/started event.
                    var turn = knownTurn
                    if turn?.isEmpty != false {
                        turn = try await client.runningTurnID(threadID: appThread.threadID)
                    }
                    guard let turn, !turn.isEmpty,
                          activeTurnIDByThread[key].map({ $0 == turn }) ?? true else {
                        if activeThreadKey == key { showToast("未找到原来的运行轮次，请刷新后重试") }
                        return
                    }
                    try await client.interruptTurn(threadID: appThread.threadID, turnID: turn)
                    // The response acknowledges the request. Only turn/completed
                    // ends the working state and clears its timer.
                    if let live = activeTurnIDByThread[key], live != turn { return }
                    notifyLinkedThreadInterrupted(key: key)
                    if activeThreadKey == key { showToast("已请求中断当前轮次") }
                } catch {
                    if activeThreadKey == key { showToast("中断失败：\(error.localizedDescription)") }
                }
            }
            return
        }

        if isDemoShowcase {
            if let key = activeThreadKey, var tr = demoTranscripts[key] {
                tr.activity = .idle
                demoTranscripts[key] = tr
                activeTranscript = tr
                threadActivityByKey[key] = .idle
                workingSinceByThread.removeValue(forKey: key)
            }
            showToast("已发送中断信号 (Ctrl+C)")
            return
        }
        // Capture both the route and the block before suspending. Resolving
        // sendRawInput later could stop the tab the user just switched to.
        guard let key = activeThreadKey, let block = selectedBlock, block.exited == nil,
              let route = connectedClient(hostID: selectedHostID) else {
            showToast("终端未连接，无法中断")
            return
        }
        guard interruptsInFlight.insert(key).inserted else { return }
        let hosted = directServerFeatures[selectedHostID]?.contains(DeckServerFeatureName.codexAppServer) == true
        let hint = serverSupports(DeckServerFeature.interrupt, blockID: block.block_id)
        sentPromptsAwaitingStart.removeValue(forKey: key)
        Task {
            defer { interruptsInFlight.remove(key) }
            do {
                let message = try await route.interruptTerminal(block, checkHosted: hosted, sendHint: hint)
                guard activeThreadKey == key, selectedBlock?.block_id == block.block_id else { return }
                showToast(message)
                try await Task.sleep(nanoseconds: 350_000_000)
                guard activeThreadKey == key, selectedBlock?.block_id == block.block_id else { return }
                await refreshActiveBlockDetails(silent: true, background: true)
            } catch {
                if activeThreadKey == key { showToast("中断失败：\(error.localizedDescription)") }
            }
        }
    }

    /// Input for the selected terminal. `prompt`: a prompt or a command the agent must submit (its
    /// Enter waits for the text on a server that does that, `typeIntoTerminal`); keys otherwise.
    public func sendRawInput(_ sequence: String, prompt: Bool = false) {
        // An approval choice of a thread on the server's app-server: answered there.
        if !isDemoShowcase, respondHostedAppServerIfChoice(sequence) { return }
        if isDemoShowcase {
            if let key = activeThreadKey, var tr = demoTranscripts[key], tr.approval != nil {
                tr.approval = nil
                tr.activity = .working
                demoTranscripts[key] = tr
                activeTranscript = tr
                threadActivityByKey[key] = .working
                workingSinceByThread[key] = Date()
                showToast("已确认授权")
            }
            return
        }

        if let link = activeLinkedTerminalLink {
            guard let route = terminalRoute(link: link) else {
                showToast("未连接到本机 fugue-server")
                return
            }
            sendToTerminal(route, blockID: link.blockID, sequence: sequence, prompt: prompt)
            return
        }

        guard let blk = selectedBlock else {
            showToast("请先选择一个已连接的线程")
            return
        }

        // This Mac's terminals: typed key by key.
        if isThisMacTerminal(blk.block_id),
           let route = terminalRoute(block: blk.block_id) {
            sendToTerminal(route, blockID: blk.block_id, sequence: sequence, prompt: prompt)
            return
        }

        guard let client = clients[selectedHostID], client.isConnected else {
            showToast("请先选择一个已连接的线程")
            return
        }
        // The text, then Enter on its own: Codex / TRAE read an Enter that comes with the text as
        // part of a paste (a newline), so the prompt would not be sent. A server with
        // `block.submit_prompt` types a prompt and presses Enter once its screen shows it; else
        // Enter follows after a pause.
        let (body, submit) = DeckPromptDelivery.split(sequence)
        let parts = (submit && !body.isEmpty) ? [body, "\r"] : [sequence]
        if prompt, submit, !body.isEmpty, let serverSubmit = serverSubmit(client, blockID: blk.block_id) {
            let threadKey = activeThreadKey
            Task { [weak self] in
                do {
                    try await serverSubmit(body)
                } catch {
                    self?.dropPendingPrompt(sequence: sequence, threadKey: threadKey)
                    self?.showToast("发送到终端失败：\(error.localizedDescription)")
                }
            }
        } else if let sid = activeSubscribedStreamID, activeSubscribedBlockID == blk.block_id {
            Task { @MainActor in
                for (index, part) in parts.enumerated() {
                    if index > 0 { try? await Task.sleep(nanoseconds: DeckPromptDelivery.submitDelayNanoseconds) }
                    client.sendPtyInput(streamID: sid, text: part)
                }
            }
        } else {
            let threadKey = activeThreadKey
            Task { [weak self] in
                do {
                    for (index, part) in parts.enumerated() {
                        if index > 0 { try? await Task.sleep(nanoseconds: DeckPromptDelivery.submitDelayNanoseconds) }
                        try await client.writeBlock(blockID: blk.block_id, text: part)
                    }
                } catch {
                    self?.dropPendingPrompt(sequence: sequence, threadKey: threadKey)
                    self?.showToast("发送到终端失败：\(error.localizedDescription)")
                }
            }
        }
        Task {
            try? await Task.sleep(nanoseconds: 350_000_000)
            await refreshActiveBlockDetails()
        }
    }

    private func sendToTerminal(_ route: DeckServerClient, blockID: String, sequence: String, prompt: Bool = false) {
        let threadKey = activeThreadKey
        Task { [weak self] in
            do {
                try await self?.typeIntoTerminal(route, blockID: blockID, sequence: sequence, prompt: prompt)
                try? await Task.sleep(nanoseconds: 300_000_000)
                await self?.refreshActiveBlockDetails()
            } catch {
                self?.dropPendingPrompt(sequence: sequence, threadKey: threadKey)
                self?.showToast("发送到终端失败：\(error.localizedDescription)")
            }
        }
    }

    /// Keys and the screen of the selected terminal, local or on a remote host.
    struct ClaudeTerminalDriver: Sendable {
        let key: @Sendable (String) async throws -> Void
        let raw: @Sendable (String) async throws -> Void
        let screen: @Sendable () async -> String
        /// The server types a prompt and presses Enter once it shows (`block.submit_prompt`); nil
        /// on an older server (`DeckPromptDelivery.typeAndSubmit`).
        var submit: (@Sendable (String) async throws -> Void)? = nil

        /// `text` typed and submitted with one Enter (`DeckPromptDelivery.typeAndSubmit`).
        func typeAndSubmit(_ text: String) async throws {
            let key = self.key
            try await DeckPromptDelivery.typeAndSubmit(text, serverSubmit: submit, write: raw, enter: { try await key("enter") })
        }
    }

    func claudeTerminalDriver() -> ClaudeTerminalDriver? {
        guard let blk = selectedBlock else { return nil }
        return terminalDriver(blockID: blk.block_id, hostID: selectedHostID)
    }

    /// Keys and the screen of terminal `blockID` (on this Mac's server or a remote host's).
    func terminalDriver(blockID: String, hostID: String) -> ClaudeTerminalDriver? {
        guard let client = clients[hostID], client.isConnected else { return nil }
        return ClaudeTerminalDriver(
            key: { name in try await client.sendKey(blockID: blockID, key: name) },
            raw: { text in try await client.writeBlock(blockID: blockID, text: text) },
            screen: { DeckTranscriptFallback.stripANSI((try? await client.captureBlockPlain(blockID: blockID)) ?? "") },
            submit: serverSubmit(client, blockID: blockID)
        )
    }

    // MARK: - Screens an agent shows before it takes prompts (trust, hooks, an update)

    /// Picks option `index` of the interstitial the selected terminal shows, with the keys its
    /// agent expects. The screen is read again first, and the keys go only to the same screen.
    public func chooseInterstitialOption(_ gate: DeckAgentInterstitial, index: Int) {
        guard gate.options.indices.contains(index) else { return }
        if isDemoShowcase {
            showToast("已选择「\(gate.options[index].label)」")
            return
        }
        guard let blk = selectedBlock, let driver = terminalDriver(blockID: blk.block_id, hostID: selectedHostID) else {
            showToast("这个终端不能远程操作，请在终端里选择")
            return
        }
        if gate.isAnsweredInSteps, !choosingToolPermission.insert(blk.block_id).inserted { return }
        Task { [weak self] in
            defer { if gate.isAnsweredInSteps { self?.choosingToolPermission.remove(blk.block_id) } }
            let current = DeckAgentInterstitial.detect(await driver.screen())
            guard let current, current.sameChoices(as: gate), let keys = current.keys(toChoose: index) else {
                self?.showToast("终端里的提示已经变了，请在终端里选择")
                await self?.refreshActiveBlockDetails(silent: true, background: true)
                return
            }
            do {
                for (step, key) in keys.enumerated() {
                    if step > 0 { try? await Task.sleep(nanoseconds: 80_000_000) }
                    if gate.isAnsweredInSteps && key == "enter" {
                        // Never confirm a different scope or command if the agent
                        // missed an arrow or someone moved the cursor in the
                        // terminal. The highlight can be drawn a moment later.
                        var reached = false
                        for attempt in 0..<6 where !reached {
                            if attempt > 0 { try? await Task.sleep(nanoseconds: 100_000_000) }
                            let live = DeckAgentInterstitial.detect(await driver.screen())
                            reached = live?.sameChoices(as: gate) == true && live?.highlighted == index
                        }
                        guard reached else {
                            self?.showToast("终端里的请求或选项已变化，未确认")
                            await self?.refreshActiveBlockDetails(silent: true, background: true)
                            return
                        }
                    }
                    try await driver.key(key)
                }
            } catch {
                self?.showToast("发送按键失败：\(error.localizedDescription)")
            }
            try? await Task.sleep(nanoseconds: 400_000_000)
            await self?.refreshActiveBlockDetails(silent: true, background: true)
        }
    }

    /// A terminal tab Deck has just opened for an agent: where its first prompt goes.
    public struct LaunchedTerminal: Equatable, Sendable {
        public var hostID: String
        public var sessionID: String
        public var windowID: String
    }

    /// The first prompt of an agent Deck has just started in terminal tab `launched`, sent once
    /// the agent takes input. It used to be typed 0.9 s after the launch, into whatever was on
    /// screen: Codex's update screen ran the update on its Enter, Claude Code's trust dialog
    /// exited, TRAE's trusted the folder. An update screen is skipped for now; trust and hooks
    /// screens wait for the user (the card in Deck, or the terminal). If the agent never takes
    /// input, the prompt goes back into the tab's input box instead of into a shell.
    ///
    /// The tab is the one the launch opened, found by its window, never "whatever is selected":
    /// right after the launch Fugue still lists the tab's shell (the agent has not started), so
    /// no agent terminal is selected yet, and the prompt was typed blind 0.9 s later into the
    /// selected tab, which by then was Claude Code's trust dialog: its Enter picked "No, exit"
    /// (live QA 2026-12-07, item 4).
    ///
    /// `onCommandLine`: the prompt went on the agent's command line (every agent but for pasted
    /// images and lone `/command`s, `DeckAgentLaunch.commandLinePrompt`). It is shown as sent and nothing is typed; it comes
    /// back to the input box only if the agent quits before taking input (a declined trust screen).
    func sendFirstPromptWhenReady(_ prompt: String, agentName: String, in launched: LaunchedTerminal?, onCommandLine: Bool = false) async {
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let images = takePromptImages(for: text)
        guard !text.isEmpty || !images.isEmpty else { return }
        if isDemoShowcase {
            try? await Task.sleep(nanoseconds: 900_000_000)
            sendPrompt(text)
            return
        }
        guard let launched, let (blk, threadKey) = await launchedTerminalBlock(launched),
              let driver = terminalDriver(blockID: blk.block_id, hostID: launched.hostID) else {
            // No terminal to type into: the prompt stays in Deck rather than going anywhere else.
            _ = takeOutgoingPrompt(text: text)
            keepUnsentImages(images, threadKey: activeComposerKey)
            keepUnsentPrompt(text, threadKey: activeComposerKey, message: "没找到 \(agentName) 的终端，消息没有发送，放回了输入框")
            return
        }
        let blockID = blk.block_id
        // Shown in the tab as sent from now, not only once the agent has started, taken it and
        // written it to its log. A prompt that does not get there goes back to the composer.
        noteFirstPrompt(text, images: Self.turnImages(images), threadKey: threadKey, id: takeOutgoingPrompt(text: text), onCommandLine: onCommandLine)
        let taken = onCommandLine && activeThreadKey == threadKey && undeliveredPrompts(for: threadKey, in: activeTranscript).isEmpty
        // Until the agent has logged the prompt, a log read for the tab is another conversation
        // of the folder: its turns are not shown, and are not taken for the prompt's delivery.
        let listed = hosts.first(where: { $0.id == launched.hostID })?.allSessions.flatMap(\.windows) ?? []
        if let window = listed.first(where: { $0.window_id == launched.windowID }) ?? listed.first(where: { $0.fugueWindowID == launched.windowID }),
           freshConversationsByWindowID[window.fugueWindowID] == nil {
            freshConversationsByWindowID[window.fugueWindowID] = DeckFreshConversation(firstPrompt: text)
        }
        if onCommandLine, !taken, serverHoldsSentPrompts(threadKey: threadKey, blockID: blockID) {
            // On its way already: the tab's server holds it working until the agent takes it.
            _ = await notifyPromptSent(blockID: blockID, text: text)
        }
        let route = terminalRoute(block: blockID)
        let shells = Self.shellProgramNames
        let probe = DeckAgentInterstitial.LaunchProbe(
            screen: driver.screen,
            shellInFront: {
                let name = await route?.programName(blockID: blockID)
                return name.map { shells.contains($0.lowercased()) }
            },
            keys: { keys in
                for key in keys {
                    try await driver.key(key)
                    try? await Task.sleep(nanoseconds: 80_000_000)
                }
            }
        )
        // Claude Code's, Codex's and TRAE's start can take long (hooks, plugins, MCP servers, the
        // hosted app-server starting): their own input is waited for, and a prompt is not typed
        // into them blind.
        let ownInput: DeckAgentInterstitial.OwnInput? = switch agentName {
        case DeckAgentPreset.claude.shortName: .claudeCode
        case DeckAgentPreset.codex.shortName, DeckAgentPreset.trae.shortName: .codex
        default: nil
        }
        let trusts = directServerFeatures[launched.hostID]?.contains(DeckServerFeatureName.agentLaunchTrustFolder) == true
        if trusts { trustingFolder.insert(blockID) }
        defer { trustingFolder.remove(blockID) }
        let outcome = await DeckAgentInterstitial.waitForInput(
            probe: probe,
            timeout: ownInput != nil ? Self.agentStartTimeout : 20,
            ownInput: ownInput,
            trustAnswerTime: trusts ? Self.trustAnswerTime : 0,
            skippedUpdate: { [weak self] in
                await self?.showToast("已跳过 \(agentName) 的更新提示（下次启动还会提醒，可在终端里更新）")
            },
            waitingForUser: { [weak self] gate in
                await self?.leaveTrustToUser(blockID: blockID)
                await self?.showToast("\(agentName) 在等你处理「\(gate.subject)」，处理好后会自动发送你的消息")
            }
        )
        if onCommandLine {
            // A trust screen answered later still lets the agent take it: only an agent that quit
            // gives it back.
            if outcome == .exited {
                dropPendingPrompt(sequence: text, threadKey: threadKey)
                keepUnsentPrompt(text, threadKey: threadKey, message: "\(agentName) 已退出，消息没有发送，放回了输入框")
            }
            return
        }
        if outcome == .timedOut, ownInput != nil {
            dropPendingPrompt(sequence: text, threadKey: threadKey)
            keepUnsentImages(images, threadKey: threadKey)
            keepUnsentPrompt(text, threadKey: threadKey,
                             message: "\(agentName) 启动 \(Int(Self.agentStartTimeout)) 秒后仍未显示输入框，消息没有发送，放回了输入框")
            return
        }
        switch outcome {
        case .ready, .timedOut:
            // The prompt was just typed and the agent is not seen working yet: a model switch
            // waiting for this tab is not typed on top of it.
            if selectedBlock?.block_id == blockID { pauseTerminalInput(seconds: 2) }
            // The tab's server holds it working until the agent takes the prompt (the working
            // Deck showed from the launch, which the next listing used to take back).
            if serverHoldsSentPrompts(threadKey: threadKey, blockID: blockID) {
                _ = await notifyPromptSent(blockID: blockID, text: text)
            }
            do {
                try await Self.typePrompt(text, images: images, route: imageRoute(blockID: blockID, agentName: agentName), driver: driver, pasteboard: imagePasteboard)
            } catch {
                dropPendingPrompt(sequence: text, threadKey: threadKey)
                keepUnsentImages(images, threadKey: threadKey)
                keepUnsentPrompt(text, threadKey: threadKey, message: "发送到终端失败：\(error.localizedDescription)")
            }
            if selectedBlock?.block_id == blockID {
                try? await Task.sleep(nanoseconds: 300_000_000)
                await refreshActiveBlockDetails(silent: true, background: true)
            }
        case .needsUser:
            dropPendingPrompt(sequence: text, threadKey: threadKey)
            keepUnsentImages(images, threadKey: threadKey)
            keepUnsentPrompt(text, threadKey: threadKey, message: "\(agentName) 还在等你处理终端里的提示，消息放回了输入框")
        case .exited:
            dropPendingPrompt(sequence: text, threadKey: threadKey)
            keepUnsentImages(images, threadKey: threadKey)
            keepUnsentPrompt(text, threadKey: threadKey, message: "\(agentName) 已退出，消息没有发送，放回了输入框")
        }
    }

    /// How long a just-started Claude Code, Codex or TRAE may take to show its input before a
    /// first prompt Deck types (one with pasted images, a lone `/command`, or for a server that
    /// cannot pass it) goes back to the composer.
    static let agentStartTimeout: TimeInterval = 90

    /// The terminal of tab `launched` and its thread key, once Fugue lists the tab: its agent's
    /// block, or the block its shell starts the agent in. Refreshes the host while it waits.
    private func launchedTerminalBlock(_ launched: LaunchedTerminal, timeout: TimeInterval = 10) async -> (DeckBlockSnapshot, String)? {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let windows = hosts.first(where: { $0.id == launched.hostID })?.allSessions.flatMap(\.windows) ?? []
            let window = windows.first { $0.window_id == launched.windowID }
                ?? windows.first { $0.fugueWindowID == launched.windowID }
            if let window, let block = window.activeAgentBlock ?? window.focusedBlock,
               blockTransportByID[block.block_id] != nil || clients[launched.hostID]?.isConnected == true {
                return (block, Self.threadKey(hostID: launched.hostID, sessionID: window.session_id, windowID: window.window_id))
            }
            if Date() >= deadline || Task.isCancelled { return nil }
            try? await Task.sleep(nanoseconds: 300_000_000)
            await refreshHostState(id: launched.hostID)
        }
    }

    /// How long the server may take to answer an agent's trust screen (its two tries).
    static let trustAnswerTime: TimeInterval = 15

    private func leaveTrustToUser(blockID: String) { trustingFolder.remove(blockID) }

    private func keepUnsentPrompt(_ text: String, threadKey: String?, message: String) {
        if let threadKey {
            let draft = draftsByThread[threadKey] ?? ""
            draftsByThread[threadKey] = draft.isEmpty ? text : draft + "\n" + text
            // A server that publishes the tab's activity says what it is; Deck does not.
            if serverActivityByKey[threadKey] == nil {
                threadActivityByKey[threadKey] = .idle
                workingSinceByThread.removeValue(forKey: threadKey)
            }
        }
        showToast(message)
    }

    // MARK: - Answering Claude Code / Cursor CLI questions from Deck

    /// Types the answer into Claude Code's or Cursor CLI's own picker in the selected terminal
    /// tab, on this Mac or on a remote host. The card goes
    /// away at once; it comes back if the keys could not be sent.
    public func answerClaudeQuestion(_ question: DeckClaudePendingQuestion, answer: DeckClaudeQuestionAnswer) {
        guard answer.isComplete(for: question) else {
            showToast("每个问题都要选一个选项或写下回答")
            return
        }
        let id = question.tool_use_id
        claudeQuestionDrafts[id] = answer
        if isDemoShowcase {
            answeringClaudeQuestionIDs.insert(id)
            showToast("已回答 \(question.agentDisplayName) 的问题")
            return
        }
        if question.isAsyncQuestion {
            submitAsyncQuestion(question, answer: answer)
            return
        }
        guard let driver = claudeTerminalDriver(), let stillPending = claudeQuestionStillPending(question: question) else {
            showToast("这个终端不能远程操作，请在终端里回答")
            return
        }
        answeringClaudeQuestionIDs.insert(id)
        Task { [weak self] in
            do {
                switch question.picker_kind {
                case "cursor":
                    try await DeckCursorQuestion.deliver(answer, to: question, driver: driver, stillPending: stillPending)
                case "codex", "traex":
                    try await DeckCodexTerminalQuestion.deliver(answer, to: question, driver: driver, stillPending: stillPending)
                case "agy":
                    try await DeckAntigravityQuestion.deliver(answer, to: question, driver: driver, stillPending: stillPending)
                default:
                    try await DeckClaudeQuestion.deliver(answer, to: question, driver: driver, stillPending: stillPending)
                }
            } catch {
                // Answered in the terminal meanwhile: the card stays away. Otherwise it is back.
                if (error as? DeckClaudeQuestion.DeliveryFailure) != .alreadyAnswered {
                    self?.answeringClaudeQuestionIDs.remove(id)
                }
                self?.showToast(error.localizedDescription)
            }
            await self?.refreshActiveBlockDetails(silent: true, background: true)
        }
    }

    /// An async answer must reach the CLI that displayed the question. A hosted
    /// turn or a queued prompt bypasses its input box. Bind the destination before
    /// suspending and submit the complete multi-line reply as one paste.
    private func submitAsyncQuestion(_ question: DeckClaudePendingQuestion, answer: DeckClaudeQuestionAnswer) {
        let id = question.tool_use_id
        guard !answeringClaudeQuestionIDs.contains(id) else { return }
        guard !id.isEmpty, activeTranscript?.pending_question?.tool_use_id == id,
              activeTranscript?.interstitial == nil, let block = selectedBlock, block.exited == nil,
              let server = connectedClient(hostID: selectedHostID) else {
            showToast("问题已变化或终端未连接，请刷新后重试")
            return
        }
        let blockID = block.block_id
        let thread = activeThreadKey
        let submits = serverSubmitsPrompts(hostID: selectedHostID)
        let text = DeckCodexAsyncQuestion.replyText(callID: id, answers: answer.asyncReplyEntries(for: question))
        answeringClaudeQuestionIDs.insert(id)
        Task { [weak self] in
            guard let self else { return }
            defer { answeringClaudeQuestionIDs.remove(id) }
            let port = Self.terminalInputPort(server: server, blockID: blockID)
            if let typed = await port.readBox(), !typed.text.isEmpty {
                showToast("终端里有未发送的文字，请先处理后再回答")
                return
            }
            guard question.picker_kind == "codex_async" || question.picker_kind == "traex_async",
                  await server.stillRunsAgent(blockID: blockID, agent: question.picker_kind == "codex_async" ? .codex : .trae),
                  activeThreadKey == thread, selectedBlock?.block_id == blockID,
                  activeTranscript?.pending_question?.tool_use_id == id else {
                showToast("终端或问题已变化，回答未发送")
                return
            }
            do {
                if submits {
                    try await server.submitPrompt(blockID: blockID, text: text, bracketed: true)
                } else {
                    try await port.typeAndSubmit("\u{1b}[200~" + text + "\u{1b}[201~")
                }
            } catch {
                showToast("发送回答失败，请检查终端后重试：\(error.localizedDescription)")
                return
            }
            // Only clear the draft after the question disappears. A successful
            // write alone does not prove a busy CLI accepted the answer.
            for delay: UInt64 in [350_000_000, 800_000_000, 1_500_000_000] {
                try? await Task.sleep(nanoseconds: delay)
                guard activeThreadKey == thread, selectedBlock?.block_id == blockID else { return }
                await refreshActiveBlockDetails(silent: true, background: true)
                guard activeThreadKey == thread, selectedBlock?.block_id == blockID else { return }
                if activeTranscript?.pending_question?.tool_use_id != id {
                    claudeQuestionDrafts.removeValue(forKey: id)
                    return
                }
            }
            showToast("尚未确认回答送达，请检查终端")
        }
    }

    /// Skips a pending interactive question form by sending `Esc` to its picker.
    public func skipClaudeQuestion(_ question: DeckClaudePendingQuestion) {
        guard question.supportsSkip else { return }
        let id = question.tool_use_id
        if isDemoShowcase {
            answeringClaudeQuestionIDs.insert(id)
            showToast("已跳过 \(question.agentDisplayName) 的问题")
            return
        }
        guard let driver = claudeTerminalDriver(), let stillPending = claudeQuestionStillPending(question: question) else {
            showToast("这个终端不能远程操作，请在终端里操作")
            return
        }
        answeringClaudeQuestionIDs.insert(id)
        Task { [weak self] in
            do {
                let empty = DeckClaudeQuestionAnswer(selected: [])
                switch question.picker_kind {
                case "codex", "traex":
                    try await DeckCodexTerminalQuestion.deliver(empty, to: question, driver: driver, stillPending: stillPending, skip: true)
                case "agy":
                    try await DeckAntigravityQuestion.deliver(empty, to: question, driver: driver, stillPending: stillPending, skip: true)
                default:
                    try await DeckCursorQuestion.deliver(empty, to: question, driver: driver, stillPending: stillPending, skip: true)
                }
            } catch {
                if (error as? DeckClaudeQuestion.DeliveryFailure) != .alreadyAnswered {
                    self?.answeringClaudeQuestionIDs.remove(id)
                }
                self?.showToast(error.localizedDescription)
            }
            await self?.refreshActiveBlockDetails(silent: true, background: true)
        }
    }

    /// Reads again, where the tab's conversation is read, whether the agent still waits on `question`.
    private func claudeQuestionStillPending(question: DeckClaudePendingQuestion) -> (@Sendable () async -> Bool)? {
        guard let blk = selectedBlock else { return nil }
        let blockID = blk.block_id
        let toolUseID = question.tool_use_id
        if isThisMacTerminal(blockID), let server = localServer {
            let sourceURL = activeTranscript?.source_path.flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
            switch question.picker_kind {
            case "cursor":
                return {
                    let screen = (try? await server.captureBlockPlain(blockID: blockID)) ?? ""
                    return DeckCursorQuestion.pendingQuestion(inStore: sourceURL, screen: screen)?.tool_use_id == toolUseID
                }
            case "codex", "traex":
                let kind = question.picker_kind ?? "codex"
                return {
                    let screen = (try? await server.captureBlockPlain(blockID: blockID)) ?? ""
                    return DeckCodexTerminalQuestion.pendingQuestion(inRollout: sourceURL, screen: screen, pickerKind: kind)?.tool_use_id == toolUseID
                }
            case "agy":
                return {
                    let screen = (try? await server.captureBlockPlain(blockID: blockID)) ?? ""
                    return DeckAntigravityQuestion.pendingQuestion(inLog: sourceURL, screen: screen)?.tool_use_id == toolUseID
                }
            default:
                guard let transcript = activeTranscript, transcript.source == "track_a_claude",
                      let path = transcript.source_path, !path.isEmpty else { return nil }
                let log = URL(fileURLWithPath: path)
                return { DeckLocalTrackAReader.claudePendingQuestion(at: log)?.tool_use_id == toolUseID }
            }
        }
        guard let client = clients[selectedHostID], client.isConnected else { return nil }
        return {
            let read = try? await client.fetchTranscript(blockID: blockID)
            return read?.pending_question?.tool_use_id == toolUseID
        }
    }

    // MARK: - Demo Showcase Fixture (`--demo-showcase` only)

    public func loadDemoShowcase() {
        isDemoShowcase = true
        favoriteModelKeys = [
            Self.favoriteModelKey(agent: .codex, modelID: "gpt-6.2-sol"),
            Self.favoriteModelKey(agent: .trae, modelID: "Seed-Evolving")
        ]

        let codexModels = [
            DeckAppServerModel(
                id: "gpt-6.2-sol",
                model: "gpt-6.2-sol",
                displayName: "GPT-6.2-Sol",
                description: "Fast, go-to model for coding and everyday work.",
                supportedEfforts: [
                    DeckReasoningEffortOption(effort: "low"),
                    DeckReasoningEffortOption(effort: "medium"),
                    DeckReasoningEffortOption(effort: "high"),
                    DeckReasoningEffortOption(effort: "xhigh")
                ],
                defaultEffort: "medium",
                contextWindow: 256_000,
                isDefault: true,
                serviceTiers: [DeckServiceTier(id: "priority", name: "Fast", description: "1.5x speed")]
            ),
            DeckAppServerModel(
                id: "gpt-6.2-max",
                model: "gpt-6.2-max",
                displayName: "GPT-6.2-Max",
                description: "Deep architecture & complex debugging.",
                supportedEfforts: [
                    DeckReasoningEffortOption(effort: "medium"),
                    DeckReasoningEffortOption(effort: "high"),
                    DeckReasoningEffortOption(effort: "xhigh")
                ],
                defaultEffort: "high",
                contextWindow: 400_000
            )
        ]
        let traexModels = [
            DeckAppServerModel(
                id: "Doubao-Seed-Evolving",
                model: "Seed-Evolving",
                displayName: "Seed-Evolving",
                description: "1000K context window, support reasoning.",
                supportedEfforts: [
                    DeckReasoningEffortOption(effort: "medium"),
                    DeckReasoningEffortOption(effort: "high")
                ],
                defaultEffort: "high",
                contextWindow: 1_000_000,
                isDefault: true
            )
        ]

        let codexThread1 = DeckAppServerThreadSummary(
            provider: .codex,
            threadID: "codex-demo-1",
            name: "Align Fugue Agents with Codex Desktop",
            preview: "把 codex 和 traex 接入 app-server 协议，对齐 Codex Desktop 交互",
            cwd: "/Users/developer/repos/Fugue-server",
            model: "gpt-6.2-sol",
            reasoningEffort: "high",
            gitBranch: "feat/rust-server-separation",
            updatedAt: Date().timeIntervalSince1970,
            statusType: "waitingForApproval"
        )
        let codexThread2 = DeckAppServerThreadSummary(
            provider: .codex,
            threadID: "codex-demo-2",
            name: "RPC backpressure & JSONL delta",
            preview: "排查 JSONL 增量 tail 分片截断",
            cwd: "/Users/developer/repos/Fugue-server",
            model: "gpt-6.2-max",
            reasoningEffort: "high",
            gitBranch: "feat/rust-server-separation",
            updatedAt: Date().timeIntervalSince1970 - 300,
            statusType: "active"
        )
        let traexThread1 = DeckAppServerThreadSummary(
            provider: .traex,
            threadID: "traex-demo-1",
            name: "Relay keepalive benchmark",
            preview: "分析 relay 重连策略",
            cwd: "/Users/developer/repos/t3code",
            model: "Seed-Evolving",
            reasoningEffort: "high",
            gitBranch: "main",
            updatedAt: Date().timeIntervalSince1970 - 900,
            statusType: "notLoaded"
        )

        appServerRuntimes = [
            DeckAppServerRuntime(
                provider: .codex,
                executablePath: "/Users/developer/.local/bin/codex",
                isAvailable: true,
                isConnected: true,
                isConnecting: false,
                errorMessage: nil,
                models: codexModels,
                threads: [codexThread1, codexThread2]
            ),
            DeckAppServerRuntime(
                provider: .traex,
                executablePath: "/Users/developer/.local/bin/traex",
                isAvailable: true,
                isConnected: true,
                isConnecting: false,
                errorMessage: nil,
                models: traexModels,
                threads: [traexThread1]
            )
        ]

        // Fugue Server host (Claude Code + Remote Devbox)
        let localId = DeckHostConfig.localMac.id
        let remoteId = "demo-devbox"
        func makeBlock(id: String, wid: String, sid: String, prog: String, title: String, cwd: String, state: Int) -> DeckBlockSnapshot {
            DeckBlockSnapshot(
                block_id: id, window_id: wid, session_id: sid, title: title, label: nil,
                program_name: prog, cwd: cwd, cols: 120, rows: 36, pid: 42100, foreground_group: 42100,
                starting: false, exited: nil, output_seq: 180,
                statuses: [prog: DeckProgramStatus(id: prog, state: state, kind: 1, progress: 0, app: prog, message: "", title: title, updated_at_ms: 0)]
            )
        }
        let b1 = makeBlock(id: "b1", wid: "w1", sid: "s-fugue", prog: "claude", title: "Markdown & Diff Polish", cwd: "/Users/developer/repos/Fugue-server", state: 2)
        let b4 = makeBlock(id: "b4", wid: "w4", sid: "s-srv", prog: "agy", title: "Linux relay keepalive", cwd: "/home/ubuntu/workspace/fugue-relay", state: 0)
        let deckSess = DeckSessionSnapshot(
            session_id: "s-deck", label: Self.deckTerminalSessionLabel, cwd: "/Users/developer/repos/Fugue-server",
            active_window_id: nil, revision: 1,
            windows: []
        )
        let localSess = DeckSessionSnapshot(
            session_id: "s-fugue", label: "Fugue-server", cwd: "/Users/developer/repos/Fugue-server",
            active_window_id: "w1", revision: 12,
            windows: [DeckWindowSnapshot(window_id: "w1", session_id: "s-fugue", label: "Fugue Agents Claude Code Session", focused_block_id: "b1", blocks: [b1])]
        )
        let remoteSess = DeckSessionSnapshot(
            session_id: "s-srv", label: "fugue-relay", cwd: "/home/ubuntu/workspace/fugue-relay",
            active_window_id: "w4", revision: 9,
            windows: [DeckWindowSnapshot(window_id: "w4", session_id: "s-srv", label: "Linux relay diagnostics", focused_block_id: "b4", blocks: [b4])]
        )
        hosts = [
            DeckHostRuntime(config: .localMac, isConnected: true, isConnecting: false, errorMessage: nil, sessions: [deckSess, localSess], allSessions: [deckSess, localSess]),
            DeckHostRuntime(config: DeckHostConfig(id: remoteId, name: "Devbox Linux", isLocal: false, url: "http://192.0.2.22:17777", token: ""), isConnected: true, isConnecting: false, errorMessage: nil, sessions: [remoteSess], allSessions: [remoteSess])
        ]

        let cKey1 = codexThread1.id
        let cKey2 = codexThread2.id
        let tKey1 = traexThread1.id
        deckOwnedAppServerKeys = [cKey1, cKey2, tKey1]
        let fKey1 = Self.threadKey(hostID: localId, sessionID: "s-fugue", windowID: "w1")

        demoTranscripts[cKey1] = DeckStructuredTranscript(
            agent_name: "Codex",
            activity: .waiting_for_user,
            source: "app_server_codex",
            source_path: nil,
            approval: nil,
            turns: [
                DeckTranscriptTurn(
                    id: "ct1-u",
                    kind: .user,
                    text: "把 codex 和 traex 接入 app-server 协议，同时把界面和交互打磨到和 Codex Desktop & T3 Code 一致。"
                ),
                DeckTranscriptTurn(
                    id: "ct1-a",
                    kind: .assistant,
                    text: """
                    ## 已接入原生 App-Server 与 Codex Desktop 交互

                    现在 `codex app-server` 与 `traex app-server` 已通过双向 JSON-RPC 2.0 协议直连，交互与排版完整对齐：

                    - **底部操控栏**：支持实时切换模型（`GPT-6.2-Sol`）、推理深度（`High`）、沙盒权限（`Agent / Read Only / Full Access`）、`Plan` 模式开关，以及上下文 Token 用量环。
                    - **结构化工作流**：支持进行中 `turn/steer` 追加引导、`turn/plan/updated` 实时任务清单，以及带命令输出展开的紧凑 WorkLog。
                    - **双向请求卡片**：命令/补丁授权与多选问询直接在输入卡上方锚定展示。

                    ```swift
                    let decision = try await client.startTurn(
                        threadID: thread.threadID,
                        text: formatted,
                        model: activeSelectedModelID,
                        effort: activeSelectedEffort,
                        accessMode: activeAccessMode,
                        planMode: activePlanMode
                    )
                    ```

                    | 运行方式 | 对接协议 | 交互能力 |
                    | :--- | :--- | :--- |
                    | Codex / TRAE | `app-server` JSON-RPC 2.0 | 模型、推理、Plan、Steer、结构化审批 |
                    | Claude / agy | Fugue Server 二进制帧 + Track A | 多主机接管、实时终端抽屉、Workspace Diff |

                    > 请确认是否执行下方的构建与单测命令，完成后我将继续做全量视觉验收。
                    """,
                    thinking: "1. 探测 `~/.local/bin/codex` (0.169.0) 与 `traex` (0.216.0) 的 `initialize`、`model/list`、`thread/list`、`thread/read`。\n2. 构建 `DeckAppServerClient` 处理流式 delta 与双向 server requests。\n3. 统一三栏 46pt 顶栏并移除底部弹窗边框拉伸。",
                    tools: [
                        DeckToolSummary(name: "Read", detail: "t3code/packages/effect-codex-app-server/src/protocol.ts"),
                        DeckToolSummary(name: "Edit", detail: "Sources/FugueDeck/Core/DeckAppServerClient.swift"),
                        DeckToolSummary(
                            name: "Bash",
                            detail: "swift test --filter FugueDeckTests",
                            output: "\u{1B}[32m✓\u{1B}[0m Executed 14 tests, with 0 failures (0 unexpected) in 0.62s",
                            exitCode: 0,
                            durationMs: 620
                        )
                    ],
                    steps: [
                        DeckTimelineStep(
                            id: "ct1-s1",
                            kind: .thinking,
                            text: "1. 探测 `~/.local/bin/codex` 与 `traex` 的 `initialize`、`model/list`、`thread/list`、`thread/read`。\n2. 梳理客户端如何处理流式 reasoning / commandExecution / agentMessage 时序。"
                        ),
                        DeckTimelineStep(
                            id: "ct1-s2",
                            kind: .tool,
                            tool: DeckToolSummary(name: "Read", detail: "t3code/packages/effect-codex-app-server/src/protocol.ts")
                        ),
                        DeckTimelineStep(
                            id: "ct1-s3",
                            kind: .commentary,
                            text: "已确认 App-Server JSON-RPC 2.0 握手机制，接下来在 `DeckAppServerClient` 实现双向请求与时序事件流。"
                        ),
                        DeckTimelineStep(
                            id: "ct1-s4",
                            kind: .thinking,
                            text: "需要保证增量 reasoning 与后续 tool_use 按真实发生先后串联展示，而不是覆盖历史步骤。"
                        ),
                        DeckTimelineStep(
                            id: "ct1-s5",
                            kind: .tool,
                            tool: DeckToolSummary(name: "Edit", detail: "Sources/FugueDeck/Core/DeckAppServerClient.swift")
                        ),
                        DeckTimelineStep(
                            id: "ct1-s6",
                            kind: .tool,
                            tool: DeckToolSummary(
                                name: "Bash",
                                detail: "swift test --filter FugueDeckTests",
                                output: "\u{1B}[32m✓\u{1B}[0m Executed 14 tests, with 0 failures (0 unexpected) in 0.62s",
                                exitCode: 0,
                                durationMs: 620
                            )
                        ),
                        DeckTimelineStep(
                            id: "ct1-s7",
                            kind: .text,
                            text: """
                            ## 已接入原生 App-Server 与 Codex Desktop 交互

                            现在 `codex app-server` 与 `traex app-server` 已通过双向 JSON-RPC 2.0 协议直连，交互与排版完整对齐：

                            - **底部操控栏**：支持实时切换模型（`GPT-6.2-Sol`）、推理深度（`High`）、沙盒权限（`Agent / Read Only / Full Access`）、`Plan` 模式开关，以及上下文 Token 用量环。
                            - **结构化工作流**：支持进行中 `turn/steer` 追加引导、`turn/plan/updated` 实时任务清单，以及带命令输出展开的紧凑 WorkLog。
                            - **双向请求卡片**：命令/补丁授权与多选问询直接在输入卡上方锚定展示。

                            ```swift
                            let decision = try await client.startTurn(
                                threadID: thread.threadID,
                                text: formatted,
                                model: activeSelectedModelID,
                                effort: activeSelectedEffort,
                                accessMode: activeAccessMode,
                                planMode: activePlanMode
                            )
                            ```

                            | 运行方式 | 对接协议 | 交互能力 |
                            | :--- | :--- | :--- |
                            | Codex / TRAE | `app-server` JSON-RPC 2.0 | 模型、推理、Plan、Steer、结构化审批 |
                            | Claude / agy | Fugue Server 二进制帧 + Track A | 多主机接管、实时终端抽屉、Workspace Diff |

                            > 请确认是否执行下方的构建与单测命令，完成后我将继续做全量视觉验收。
                            """
                        )
                    ]
                )
            ],
            viewport_tail: ""
        )

        planStepsByThread[cKey1] = [
            DeckPlanStep(id: "p1", step: "实现 Codex / TRAE JSON-RPC 客户端", status: .completed),
            DeckPlanStep(id: "p2", step: "集成 Model / Effort / Sandbox / Plan 控制栏", status: .completed),
            DeckPlanStep(id: "p3", step: "运行单测并执行 Release 打包", status: .inProgress),
            DeckPlanStep(id: "p4", step: "逐屏截图验收深浅色外观与交互细节", status: .pending)
        ]
        tokenUsageByThread[cKey1] = DeckTokenUsageSnapshot(
            usedTokens: 64_200,
            maxTokens: 256_000,
            inputTokens: 48_900,
            cachedInputTokens: 31_000,
            outputTokens: 11_800,
            reasoningOutputTokens: 3_500
        )
        pendingApprovalByThread[cKey1] = DeckAppServerApprovalRequest(
            rawRequestID: .int(42),
            provider: .codex,
            threadID: codexThread1.threadID,
            turnID: "turn-9",
            itemID: "cmd-7",
            kind: .commandExecution(
                command: "swift test --filter FugueDeckTests && swift build -c release --product FugueDeck",
                cwd: "/Users/developer/repos/Fugue-server",
                reason: "验证所有新增的 App-Server 解析与界面状态测试通过并生成发布版包体"
            )
        )
        selectedModelByThread[cKey1] = "gpt-6.2-sol"
        selectedEffortByThread[cKey1] = "high"
        accessModeByThread[cKey1] = .workspaceWrite
        planModeByThread[cKey1] = true
        contextChipsByThread[cKey1] = [DeckContextChip(path: "Sources/FugueDeck/Core/DeckAppServerClient.swift", lineRange: 44...82)]

        // Second thread showcasing Working state + Steer
        demoTranscripts[cKey2] = DeckStructuredTranscript(
            agent_name: "Codex",
            activity: .working,
            source: "app_server_codex",
            source_path: nil,
            approval: nil,
            turns: [
                DeckTranscriptTurn(id: "c2-u", kind: .user, text: "分析 `rpc.rs` 大块输出时的分帧上限。"),
                DeckTranscriptTurn(
                    id: "c2-a",
                    kind: .assistant,
                    text: "正在对比服务端分片与客户端环形缓冲边界，发现可以复用现有 8KB snapshot chunk…",
                    tools: [
                        DeckToolSummary(name: "Read", detail: "server/crates/fugue-server/src/rpc.rs")
                    ]
                )
            ],
            viewport_tail: ""
        )

        // Third thread showcasing TRAE ask-user-input card
        demoTranscripts[tKey1] = DeckStructuredTranscript(
            agent_name: "TRAE",
            activity: .waiting_for_user,
            source: "app_server_traex",
            source_path: nil,
            approval: nil,
            turns: [
                DeckTranscriptTurn(id: "t1-u", kind: .user, text: "为远端 relay 选择合适的心跳重连策略。")
            ],
            viewport_tail: ""
        )
        pendingUserInputByThread[tKey1] = DeckAppServerUserInputRequest(
            rawRequestID: .int(7),
            provider: .traex,
            threadID: traexThread1.threadID,
            turnID: "turn-2",
            itemID: "ask-1",
            questions: [
                DeckAppServerUserInputQuestion(
                    id: "strategy",
                    header: "退避策略",
                    question: "希望远端断线后采用哪种自动重连节奏？",
                    options: [
                        DeckAppServerUserInputQuestion.Option(label: "指数退避（1s → 16s）", description: "兼顾弱网省电与快速恢复（推荐）"),
                        DeckAppServerUserInputQuestion.Option(label: "固定 2s 重试", description: "内网稳定环境最快重连")
                    ],
                    isOther: true
                )
            ]
        )

        demoTranscripts[fKey1] = DeckStructuredTranscript(
            agent_name: "Claude Code",
            activity: .done,
            source: "track_a_claude",
            source_path: nil,
            approval: nil,
            turns: [
                DeckTranscriptTurn(id: "f1-u", kind: .user, text: "检查终端抽屉 ANSI 256 色输出是否完整。"),
                DeckTranscriptTurn(id: "f1-a", kind: .assistant, text: "已完成 16 色、256 色与 RGB 真彩色解析，并且保留底部快捷按键。")
            ],
            viewport_tail: ""
        )

        let sampleDiff = """
        diff --git a/Sources/FugueDeck/Core/DeckAppServerClient.swift b/Sources/FugueDeck/Core/DeckAppServerClient.swift
        new file mode 100644
        --- /dev/null
        +++ b/Sources/FugueDeck/Core/DeckAppServerClient.swift
        @@ -0,0 +1,6 @@
        +import Foundation
        +
        +public final class DeckAppServerClient: @unchecked Sendable {
        +    public let provider: DeckAppServerProvider
        +    public let executablePath: String
        +}
        diff --git a/Sources/FugueDeck/UI/DeckTheme.swift b/Sources/FugueDeck/UI/DeckTheme.swift
        index 1122334..5566778 100644
        --- a/Sources/FugueDeck/UI/DeckTheme.swift
        +++ b/Sources/FugueDeck/UI/DeckTheme.swift
        @@ -24,9 +24,11 @@ public struct DeckPalette {
             public static let dark = DeckPalette(
                 isDark: true,
        -        canvasBg: Color(red: 0.063, green: 0.071, blue: 0.086),
        -        sidebarBg: Color(red: 0.082, green: 0.094, blue: 0.118),
        +        canvasBg: Color(red: 0.039, green: 0.041, blue: 0.047),
        +        sidebarBg: Color(red: 0.063, green: 0.067, blue: 0.075),
        +        composerBg: Color(red: 0.086, green: 0.090, blue: 0.102),
                 border: Color.white.opacity(0.075),
                 borderStrong: Color.white.opacity(0.145)
             )
        """
        let sampleGit = DeckGitStatus(
            is_repo: true,
            branch: "feat/rust-server-separation",
            files: [
                DeckGitFileChange(status: "A", path: "Sources/FugueDeck/Core/DeckAppServerClient.swift"),
                DeckGitFileChange(status: "M", path: "Sources/FugueDeck/UI/DeckTheme.swift")
            ],
            diff: sampleDiff
        )
        demoGitStatuses[cKey1] = sampleGit
        demoGitStatuses[tKey1] = sampleGit
        demoGitStatuses[fKey1] = sampleGit

        let rootEntries = [
            DeckWorkspaceEntry(name: "Sources", rel_path: "Sources", is_dir: true, size: 0),
            DeckWorkspaceEntry(name: "Tests", rel_path: "Tests", is_dir: true, size: 0),
            DeckWorkspaceEntry(name: "server", rel_path: "server", is_dir: true, size: 0),
            DeckWorkspaceEntry(name: "Package.swift", rel_path: "Package.swift", is_dir: false, size: 1842),
            DeckWorkspaceEntry(name: "AGENTS.md", rel_path: "AGENTS.md", is_dir: false, size: 960)
        ]
        demoListings[cKey1] = ["": DeckWorkspaceListing(root: "/Users/developer/repos/Fugue-server", rel_path: "", entries: rootEntries)]
        demoListings[tKey1] = demoListings[cKey1]
        demoListings[fKey1] = demoListings[cKey1]
        demoFiles["Package.swift"] = DeckFilePreview(
            rel_path: "Package.swift",
            content: """
            // swift-tools-version: 6.0
            import PackageDescription

            let package = Package(
                name: "Fugue",
                platforms: [.macOS(.v14)],
                products: [
                    .executable(name: "Fugue", targets: ["Fugue"]),
                    .executable(name: "FugueDeck", targets: ["FugueDeck"])
                ]
            )
            """,
            truncated: false,
            size: 1842
        )

        demoRawTerminals[fKey1] = "\u{1B}[32m✓\u{1B}[0m \u{1B}[1mFugueDeckTests\u{1B}[0m passed (14 tests in 0.62s)\n\u{1B}[36m→\u{1B}[0m \u{1B}[2mBuilding release binary .build/release/FugueDeck…\u{1B}[0m\n\u{1B}[33m!\u{1B}[0m Waiting for confirmation on \u{1B}[1;34mswift build -c release\u{1B}[0m"

        threadActivityByKey[cKey1] = .waiting_for_user
        threadActivityByKey[cKey2] = .working
        workingSinceByThread[cKey2] = Date().addingTimeInterval(-84)
        threadActivityByKey[tKey1] = .waiting_for_user
        threadActivityByKey[fKey1] = .done
        unreadCompletedThreads.insert(fKey1)
        diffStatByThread[cKey1] = DeckDiffStat(additions: 9, deletions: 2)
        diffStatByThread[fKey1] = DeckDiffStat(additions: 9, deletions: 2)

        selectAppServerThread(provider: .codex, threadID: codexThread1.threadID)
    }
}
