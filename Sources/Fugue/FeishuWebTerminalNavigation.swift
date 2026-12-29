import Foundation
import FugueCodingAgents
import FugueControlProtocol

/// What the web terminal server asks of Fugue for an owner's workspace session. Both run on the
/// main actor; `tree` returns nil (and `perform` an error) when navigation is not allowed.
struct FeishuWebTerminalNavigator: Sendable {
    var tree: @MainActor @Sendable (_ currentPane: UUID) -> Data?
    /// `origin` is the pane the workspace session was opened from: closing it ends the session.
    var perform: @MainActor @Sendable (_ currentPane: UUID, _ origin: UUID?, _ request: Data) -> FeishuWebTerminalNavigationOutcome
    /// Resolves the preferred active pane for permanent `/w` workspace portal entry.
    var defaultPane: (@MainActor @Sendable () -> UUID?)? = nil
}

struct FeishuWebTerminalNavigationOutcome: Sendable, Equatable {
    /// What a close would stop, sent back instead of closing until the page confirms.
    struct Confirmation: Sendable, Equatable {
        struct Program: Sendable, Equatable {
            let name: String
            /// `blocked`, `working`, `unseen` (a reply not read yet) or `running` (any other program).
            let state: String
        }
        var programs: [Program]
        var tabCount: Int
        /// The tab or session holds the pane this web session was opened from.
        var endsWebSession: Bool
    }

    /// The pane the page should open next (navigates to a new URL).
    var openPane: UUID?
    /// An in-tab pane to focus immediately without reloading the page (e.g. after splitting a pane).
    var focusPane: UUID?
    var error: String?
    var status = 200
    var confirmation: Confirmation?

    static func failure(_ error: String, status: Int) -> Self { Self(openPane: nil, focusPane: nil, error: error, status: status) }
}

/// The owner's sessions and tabs as the web terminal's drawer shows them, and the actions it offers:
/// open a pane, and new tab or new session, optionally starting a coding agent. Nothing here changes
/// which tab or session the Mac shows.
///
/// An agent started from here always keeps its permission prompts: it is started by its plain
/// command, never with its bypass flags. (This was the Feishu setting "Skip permission prompts for
/// agents started from the web terminal", `webTerminalAgentsSkipPermissions`, which no longer
/// exists; the launch list keeps its `yolo` field, always false, for the page.)
@MainActor
struct WebTerminalWorkspace {
    var models: [WorkspaceModel]
    var homeDirectory: URL = FugueStateDirectory.effectiveHomeDirectoryURL()

    private var sessions: [WorkspaceModel] { models.filter { !$0.isClosed } }

    /// What a new tab or session can start: a shell, or an agent installed for this user.
    struct LaunchOption: Equatable {
        let id: String
        let title: String
        let command: String?
    }

    private struct InstalledAgentsCacheEntry {
        var agents: [CodingAgent]
        var cachedAt: TimeInterval
    }

    private static let launchableAgents: [CodingAgent] = [
        .claude, .codex, .agy, .cursor, .traex
    ]
    static var installedAgentsCacheTTL: TimeInterval = 20.0
    static var installedAgentsFileExists: @MainActor (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    private static var installedAgentsCache: [String: InstalledAgentsCacheEntry] = [:]

    static func invalidateInstalledAgentsCache() {
        installedAgentsCache.removeAll()
    }

    private static func installedAgents(in homeDirectory: URL, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> [CodingAgent] {
        let key = homeDirectory.standardizedFileURL.path
        let ttl = installedAgentsCacheTTL
        if ttl > 0, let entry = installedAgentsCache[key], now - entry.cachedAt < ttl {
            return entry.agents
        }
        let installed = launchableAgents.compactMap { agent -> CodingAgent? in
            let found = agent.integration.detectionPaths(project: false).contains {
                installedAgentsFileExists(homeDirectory.appendingPathComponent($0).path)
            }
            return found ? agent : nil
        }
        if ttl > 0 {
            if installedAgentsCache.count >= 16 {
                installedAgentsCache = installedAgentsCache.filter { now - $0.value.cachedAt < ttl }
                if installedAgentsCache.count >= 16,
                   let oldest = installedAgentsCache.min(by: { $0.value.cachedAt < $1.value.cachedAt })?.key {
                    installedAgentsCache.removeValue(forKey: oldest)
                }
            }
            installedAgentsCache[key] = InstalledAgentsCacheEntry(agents: installed, cachedAt: now)
        }
        return installed
    }

    var launchOptions: [LaunchOption] {
        let installedSet = Set(Self.installedAgents(in: homeDirectory))
        return [LaunchOption(id: "shell", title: "Shell", command: nil)]
            + Self.launchableAgents.compactMap { agent in
                guard installedSet.contains(agent),
                      let executable = agent.integration.executables.first else { return nil }
                return LaunchOption(id: agent.rawValue, title: agent.label, command: executable)
            }
    }

    func tree(current: UUID) -> Data? {
        var currentSession: String?, currentTab: String?
        let sessionRecords: [[String: Any]] = sessions.map { model in
            let tabs: [[String: Any]] = model.tabs.map { tab in
                let panes = tab.paneIDs.compactMap { model.panes[$0] }.filter { !$0.isClosed }
                if panes.contains(where: { $0.id == current }) {
                    currentSession = Self.id(model.controlID); currentTab = Self.id(tab.id)
                }
                let focused = model.panes[tab.focused].flatMap { $0.isClosed ? nil : $0 } ?? panes.first
                let liveSet = Set(panes.map(\.id))
                let stackedIcons: [String] = {
                    let ordered = tab.iconPaneIDs(limit: 3)
                        .compactMap { model.panes[$0] }
                        .filter { !$0.isClosed }
                        .map(Self.iconID(of:))
                    if !ordered.isEmpty { return ordered }
                    return [focused.map(Self.iconID(of:)) ?? "terminal"]
                }()
                let tabWorking = panes.contains(where: \.isWorking)
                let tabUnseen = Self.highestUnseenState(in: panes)
                var record: [String: Any] = [
                    "id": Self.id(tab.id),
                    "title": tab.label ?? focused.map(Self.title(of:)) ?? "Terminal",
                    "focused": focused.map { Self.id($0.id) } ?? "",
                    "icons": stackedIcons,
                    "working": tabWorking,
                    "panes": panes.map { pane -> [String: Any] in
                        var item: [String: Any] = [
                            "id": Self.id(pane.id),
                            "title": Self.title(of: pane),
                            "path": pane.titlePath,
                            "program": Self.program(of: pane),
                            "icon": Self.iconID(of: pane),
                            "working": pane.isWorking
                        ]
                        if let status = pane.attention,
                           let act = ProgramActivityState(status: status.state) {
                            item["activity"] = act.rawValue
                        }
                        if let unseen = pane.unseenStatus,
                           let unseenAct = ProgramActivityState(status: unseen.state) {
                            item["unseen"] = unseenAct.rawValue
                        }
                        return item
                    }
                ]
                if let tabUnseen {
                    record["unseen"] = tabUnseen.rawValue
                }
                if let encodedLayout = Self.encodeLayout(tab.layout, livePanes: liveSet) {
                    record["layout"] = encodedLayout
                }
                if model.selectedTab == tab.id,
                   let zoomedID = model.zoomed,
                   liveSet.contains(zoomedID) {
                    record["zoomed"] = Self.id(zoomedID)
                }
                if let activity = model.sidebarActivityState(tab) { record["activity"] = activity.state.rawValue }
                return record
            }
            return ["id": Self.id(model.controlID), "name": model.workspaceName, "tabs": tabs]
        }
        let object: [String: Any] = [
            "current": ["pane": Self.id(current), "session": currentSession ?? "", "tab": currentTab ?? ""],
            "sessions": sessionRecords,
            "launch": launchOptions.map { ["id": $0.id, "title": $0.title, "yolo": false, "icon": Self.launchIconID(for: $0)] }
        ]
        return try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    func perform(current: UUID, origin: UUID? = nil, request: Data) -> FeishuWebTerminalNavigationOutcome {
        guard let object = (try? JSONSerialization.jsonObject(with: request)) as? [String: Any],
              let action = object["action"] as? String else { return .failure("request", status: 400) }
        let launch: LaunchOption?
        if let id = object["launch"] as? String {
            guard let option = launchOptions.first(where: { $0.id == id }) else { return .failure("launch", status: 400) }
            launch = option
        } else { launch = nil }
        switch action {
        case "open":
            guard let pane = (object["pane"] as? String).flatMap(UUID.init(uuidString:)),
                  sessions.contains(where: { $0.panes[pane].map { !$0.isClosed } == true }) else {
                return .failure("gone", status: 409)
            }
            return .init(openPane: pane)
        case "newTab":
            guard let id = (object["session"] as? String).flatMap(UUID.init(uuidString:)),
                  let model = sessions.first(where: { $0.controlID == id }) else { return .failure("gone", status: 409) }
            guard let pane = model.newTab(cwd: directory(for: model, current: current), focus: false) else {
                return .failure("create", status: 409)
            }
            if let command = launch?.command { pane.typeAtFirstPrompt(command) }
            return .init(openPane: pane.id)
        case "newSession":
            guard let base = sessions.first(where: { $0.panes[current] != nil }) ?? sessions.first else {
                return .failure("gone", status: 409)
            }
            let created = base.createSession(cwd: directory(for: base, current: current), startShell: true, select: false)
            guard let pane = created.tabs.first.flatMap({ created.panes[$0.focused] }) else { return .failure("create", status: 409) }
            if let command = launch?.command { pane.typeAtFirstPrompt(command) }
            return .init(openPane: pane.id)
        case "closeTab":
            guard let tabID = (object["tab"] as? String).flatMap(UUID.init(uuidString:)),
                  let model = sessions.first(where: { $0.tabs.contains { $0.id == tabID } }),
                  let tab = model.tabs.first(where: { $0.id == tabID }) else { return .failure("gone", status: 409) }
            // Closing every tab would close the last window, and with it Fugue.
            guard sessions.reduce(0, { $0 + $1.tabs.count }) > 1 else { return .failure("last", status: 409) }
            let paneIDs = Set(tab.paneIDs)
            if object["confirm"] as? Bool != true {
                let check = confirm(model: model, scope: .tab(tabID), panes: paneIDs, tabCount: 1, origin: origin)
                if check.confirmation != nil { return check }
            }
            model.closeTab(tabID)
            return .init(openPane: paneIDs.contains(current) ? fallbackPane(preferring: model) : nil)
        case "closeSession":
            guard let id = (object["session"] as? String).flatMap(UUID.init(uuidString:)),
                  let model = sessions.first(where: { $0.controlID == id }) else { return .failure("gone", status: 409) }
            guard sessions.count > 1 else { return .failure("last", status: 409) }
            let paneIDs = Set(model.tabs.flatMap(\.paneIDs))
            // A session holds several tabs: always confirmed, even when nothing is running.
            if object["confirm"] as? Bool != true {
                let check = confirm(model: model, scope: .session(id), panes: paneIDs, tabCount: model.tabs.count, origin: origin)
                return check.confirmation != nil ? check
                    : .init(error: "confirm", status: 409, confirmation: .init(programs: [], tabCount: model.tabs.count, endsWebSession: false))
            }
            model.closeSession(id)
            return .init(openPane: paneIDs.contains(current) ? fallbackPane(preferring: nil) : nil)
        case "splitPane":
            guard let paneID = (object["pane"] as? String).flatMap(UUID.init(uuidString:)),
                  let axisRaw = object["axis"] as? String,
                  let model = sessions.first(where: { $0.panes[paneID].map { !$0.isClosed } == true }) else {
                return .failure("gone", status: 409)
            }
            let direction: PaneDirection = (axisRaw == "rows") ? .down : .right
            guard let added = model.splitPaneInAnyTab(direction, pane: paneID) else {
                return .failure("create", status: 409)
            }
            if let command = launch?.command { added.typeAtFirstPrompt(command) }
            return .init(focusPane: added.id)
        case "resizeDivider":
            guard let dividerID = (object["divider"] as? String).flatMap(UUID.init(uuidString:)),
                  let ratio = (object["ratio"] as? Double) ?? (object["ratio"] as? Int).map(Double.init),
                  ratio.isFinite else {
                return .failure("request", status: 400)
            }
            guard sessions.contains(where: { $0.resizeDividerInAnyTab(dividerID, ratio: ratio) }) else {
                return .failure("gone", status: 409)
            }
            return .init()
        case "closePane":
            guard let paneID = (object["pane"] as? String).flatMap(UUID.init(uuidString:)),
                  let model = sessions.first(where: { $0.tabs.contains { $0.paneIDs.contains(paneID) } }),
                  let tab = model.tabs.first(where: { $0.paneIDs.contains(paneID) }) else {
                return .failure("gone", status: 409)
            }
            let livePanes = tab.paneIDs.filter { model.panes[$0].map { !$0.isClosed } == true }
            if livePanes.count <= 1 {
                guard sessions.reduce(0, { $0 + $1.tabs.count }) > 1 else { return .failure("last", status: 409) }
                if object["confirm"] as? Bool != true {
                    let check = confirm(model: model, scope: .tab(tab.id), panes: Set(tab.paneIDs), tabCount: 1, origin: origin)
                    if check.confirmation != nil { return check }
                }
                model.closeTab(tab.id)
                return .init(openPane: tab.paneIDs.contains(current) ? fallbackPane(preferring: model) : nil)
            }
            if object["confirm"] as? Bool != true {
                let check = confirm(model: model, scope: .pane(paneID), panes: [paneID], tabCount: 1, origin: origin)
                if check.confirmation != nil { return check }
            }
            model.closePaneInTab(tab.id, pane: paneID)
            let updatedTab = model.tabs.first(where: { $0.id == tab.id })
            let nextFocus = updatedTab?.focused ?? fallbackPane(preferring: model)
            if paneID == current {
                return .init(openPane: nextFocus)
            }
            return .init(focusPane: nextFocus)
        default:
            return .failure("action", status: 400)
        }
    }

    private static let shells: Set<String> = ["zsh", "bash", "fish", "sh", "dash", "ksh", "tcsh", "csh", "nu", "login"]

    /// Asks the page to confirm when the target runs anything besides an idle shell (Fugue's own busy
    /// programs, as the desktop's close popover names them, plus any other foreground program), or
    /// holds the pane the web session came from; otherwise nil and the close goes ahead.
    private func confirm(model: WorkspaceModel, scope: CloseScope, panes: Set<UUID>, tabCount: Int, origin: UUID?) -> FeishuWebTerminalNavigationOutcome {
        var programs: [FeishuWebTerminalNavigationOutcome.Confirmation.Program] = []
        var named = Set<UUID>()
        for busy in model.busyPrograms(scope) {
            named.insert(busy.id)
            let state: String
            switch busy.reason {
            case .blocked: state = "blocked"
            case .working: state = "working"
            case .unseen: state = "unseen"
            }
            programs.append(.init(name: busy.name, state: state))
        }
        for id in panes.sorted(by: { $0.uuidString < $1.uuidString }) where !named.contains(id) {
            guard let pane = model.panes[id], !pane.isClosed, pane.exited == nil,
                  !Self.shells.contains(ProgramIconCatalog.normalized(pane.programName)) else { continue }
            programs.append(.init(name: ProgramIconCatalog.displayName(for: pane.programName), state: "running"))
        }
        let endsWebSession = origin.map(panes.contains) ?? false
        guard !programs.isEmpty || endsWebSession else { return .init() }
        return .init(error: "confirm", status: 409, confirmation: .init(programs: programs, tabCount: tabCount, endsWebSession: endsWebSession))
    }

    /// Resolves the best live pane to land on when opening the permanent `/w` workspace portal.
    func defaultPaneID() -> UUID? {
        let preferred = sessions.first(where: { $0.windowActive }) ?? sessions.first
        return fallbackPane(preferring: preferred)
    }

    /// Where the page goes when the pane it shows was closed: that session's tab, or any other.
    private func fallbackPane(preferring model: WorkspaceModel?) -> UUID? {
        let live = sessions
        let candidates = (model.map { m in live.filter { $0 === m } } ?? []) + live
        for session in candidates {
            if let tab = session.tabs.first(where: { $0.id == session.selectedTab }) ?? session.tabs.first,
               let pane = session.panes[tab.focused], !pane.isClosed { return pane.id }
            for tab in session.tabs {
                if let pane = tab.paneIDs.compactMap({ session.panes[$0] }).first(where: { !$0.isClosed }) {
                    return pane.id
                }
            }
        }
        return nil
    }

    /// New tabs start where the pane being viewed is, when it belongs to that session.
    private func directory(for model: WorkspaceModel, current: UUID) -> String {
        if let pane = model.panes[current], !pane.isClosed { return pane.currentDirectory() }
        if let tab = model.tabs.first(where: { $0.id == model.selectedTab }) ?? model.tabs.first,
           let pane = model.panes[tab.focused], !pane.isClosed { return pane.currentDirectory() }
        return model.initialDirectory
    }

    private static func encodeLayout(_ layout: PaneLayout, livePanes: Set<UUID>) -> [String: Any]? {
        switch layout {
        case .terminal(let id):
            guard livePanes.contains(id) else { return nil }
            return ["type": "terminal", "pane": Self.id(id)]
        case .split(let id, let axis, let ratio, let first, let second):
            let lhs = encodeLayout(first, livePanes: livePanes)
            let rhs = encodeLayout(second, livePanes: livePanes)
            if let lhs, let rhs {
                return [
                    "type": "split",
                    "id": Self.id(id),
                    "axis": axis.rawValue,
                    "ratio": ratio,
                    "first": lhs,
                    "second": rhs
                ]
            }
            return lhs ?? rhs
        }
    }

    private static func id(_ value: UUID) -> String { value.uuidString.lowercased() }
    private static func title(of pane: TerminalPane) -> String {
        if let label = pane.label, !label.isEmpty { return label }
        return pane.title.isEmpty ? ProgramIconCatalog.displayName(for: pane.programName) : pane.title
    }
    private static func program(of pane: TerminalPane) -> String { ProgramIconCatalog.normalized(pane.programName) }
    private static func iconID(of pane: TerminalPane) -> String {
        ProgramIconCatalog.definition(for: pane.programName)?.id ?? "terminal"
    }
    private static func launchIconID(for option: LaunchOption) -> String {
        guard let firstToken = option.command?.split(whereSeparator: \.isWhitespace).first else {
            return "terminal"
        }
        return ProgramIconCatalog.definition(for: String(firstToken))?.id ?? "terminal"
    }
    private static func highestUnseenState(in panes: [TerminalPane]) -> ProgramActivityState? {
        let states = panes.compactMap { pane -> ProgramActivityState? in
            guard let unseen = pane.unseenStatus else { return nil }
            return ProgramActivityState(status: unseen.state)
        }
        for candidate in [ProgramActivityState.blocked, .error, .done] where states.contains(candidate) {
            return candidate
        }
        return nil
    }
}
