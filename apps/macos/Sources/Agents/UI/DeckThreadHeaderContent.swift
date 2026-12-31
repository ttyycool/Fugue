import AppKit
import SwiftUI

/// The terminal's pane header measurements (`PaneHeaderView.layout` and `PaneStyleGeometry` in
/// apps/macos/Sources/Terminal), for Deck's header over the conversation.
enum DeckThreadHeaderMetrics {
    /// The pane header's leading inset (`headerLeading`, comfortable panes).
    static let leading: CGFloat = 10
    /// Without the sidebar: where the terminal's header puts its icon then, on a pane 8 pt in
    /// from the window's edge (`ChromeTitlebarMetrics`: 130 pt of traffic lights and sidebar
    /// toggle, less the 6 pt drag lead, plus the 10 pt leading).
    static let leadingWithoutSidebar: CGFloat = 134
    /// The header's actions (`PaneGeometry.headerControl*`): 22 pt squares 2 pt apart, the last
    /// 7 pt in from the column's edge, their glyphs 11 pt.
    static let actionSide: CGFloat = 22
    static let actionSpacing: CGFloat = 2
    static let actionTrailing: CGFloat = 7
    static let actionSymbolSize: CGFloat = 11
    /// Between the icon, the title and the path.
    static let spacing: CGFloat = 7
    /// The title, 12 pt regular, and the path, 11 pt regular.
    static let titleSize: CGFloat = 12
    static let pathSize: CGFloat = 11
    /// The terminal's secondary ink is about 60 % of its foreground (#777779 for #282828 on its
    /// light surface, #A3A3A5 for #F2F2F2 on its dark one); the sidebar dims a tab's directory
    /// the same way.
    static let pathOpacity: Double = 0.6
    /// The title takes at most this share of the room, the path the rest (`PaneHeaderView`).
    static let titleShare: CGFloat = 0.6
    /// The coloured program tile, sized to the header's 22 pt title capsule.
    static let iconSide: CGFloat = 16
}

/// What Deck's header shows for the selected tab: the icon, the title and the path, as Fugue's
/// pane header does, with the rest (agent, session, host, full directory) in its tooltip.
struct DeckThreadHeaderContent: Equatable {
    enum Icon: Equatable {
        /// The tile of the agent (or program) the tab runs, by name: "Claude Code", "zsh".
        case agent(String)
        /// The tile of the agent a new conversation will start.
        case preset(DeckAgentPreset)
        /// A tab whose agent is not chosen yet.
        case pending
    }

    enum Kind: Equatable {
        case thread
        case pending(id: String)
        case draft
    }

    var kind: Kind
    var icon: Icon
    var title: String
    /// The directory, `~` for home; `host:path` for a tab on a remote host; empty when unknown
    /// or when the title already says it.
    var path: String
    var help: String
    /// The program whose terminal tile the icon draws (`DeckProgramTileView`), as the sidebar
    /// row and the terminal's tab show it: the tab's program (`claude`, `zsh`), else the
    /// agent's; empty for a tab whose agent is not chosen yet.
    var tileProgram: String = ""

    /// The working directory as the header shows it: Fugue's `~` abbreviation (a remote host's
    /// home by its usual layouts), nothing when the title already is the directory, and the
    /// host's name in front for a tab on a remote host — Fugue says that only through the
    /// sidebar's host section, Deck's header keeps saying it quietly.
    static func displayPath(cwd: String, title: String, remoteHost: String?) -> String {
        let host = remoteHost?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let clean = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return host ?? "" }
        let path = DeckSidebarView.abbreviatedPath(clean, home: host == nil ? NSHomeDirectory() : nil)
        let shown = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let repeatsTitle = shown == path || shown == clean || (path.count > 1 && shown.hasSuffix(path))
        if repeatsTitle { return host ?? "" }
        return host.map { "\($0):\(path)" } ?? path
    }

    /// The registered command the agent runs on, in front of the path.
    static func path(_ path: String, command: String?) -> String {
        [command ?? "", path].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// The tooltip: the title, then the agent, session and host, then the full directory.
    static func helpText(title: String, agent: String?, session: String?, host: String?, cwd: String, hint: String?) -> String {
        let identity = [agent, session, host].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty }
        var lines = [title.trimmingCharacters(in: .whitespacesAndNewlines)]
        if !identity.isEmpty { lines.append(identity.joined(separator: " · ")) }
        let dir = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
        if !dir.isEmpty { lines.append(host.map { "\($0):\(dir)" } ?? dir) }
        if let hint { lines.append(hint) }
        return lines.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    @MainActor
    init(store: DeckStore) {
        if store.hasActiveThread {
            let appThread = store.selectedAppServerThread
            let session = store.selectedSession
            let host: String? = {
                if appThread != nil { return nil }
                if let runtime = store.selectedHost, !runtime.config.isLocal { return runtime.config.name }
                return nil
            }()
            var cwd = store.activeThreadCwd
            if cwd.isEmpty { cwd = session?.cwd ?? "" }
            let title = store.activeThreadTitle
            let agent = store.activeThreadAgentName
            self.kind = .thread
            self.icon = .agent(agent)
            // As the sidebar row: the tab's program, unless Deck launched the agent and the tab
            // does not show it yet (its program is still the shell).
            let block = appThread == nil ? store.selectedBlock : nil
            let launching = block?.detectedAgentName == nil ? store.selectedLaunchingAgentName : nil
            self.tileProgram = launching.map { DeckProgramTile.program(forAgentName: $0) }
                ?? DeckProgramTile.tileProgram(programName: block?.program_name ?? "", agentName: agent)
            self.title = title
            self.path = Self.path(Self.displayPath(cwd: cwd, title: title, remoteHost: host), command: store.composerAgentCommand?.name)
            self.help = Self.helpText(title: title, agent: agent, session: appThread?.projectName ?? session?.displayName,
                                      host: host, cwd: cwd, hint: "双击可重命名当前对话")
        } else if let session = store.selectedSession, let window = store.selectedWindow {
            // A tab with no agent in it (a shell, or an agent that has exited): as the terminal
            // shows it, under the terminal's tile.
            let block = window.focusedBlock
            let host: String? = {
                if let runtime = store.selectedHost, !runtime.config.isLocal { return runtime.config.name }
                return nil
            }()
            let cwd = block.map(\.cwd).flatMap { $0.isEmpty ? nil : $0 } ?? session.cwd
            let program = block.map(\.program_name).flatMap { $0.isEmpty ? nil : $0 } ?? "Shell"
            let title = window.displayLabel
            self.kind = .thread
            self.icon = .agent(program)
            self.tileProgram = program
            self.title = title
            self.path = Self.displayPath(cwd: cwd, title: title, remoteHost: host)
            self.help = Self.helpText(title: title, agent: program, session: session.displayName,
                                      host: host, cwd: cwd, hint: "双击可重命名当前对话")
        } else if let tab = store.activePendingTab {
            let runtime = store.hosts.first(where: { $0.id == tab.hostID })
            let host = runtime.flatMap { $0.config.isLocal ? nil : $0.config.name }
            self.kind = .pending(id: tab.id)
            let failed = store.activeCommandFailure != nil
            self.icon = failed ? .preset(tab.selectedAgent) : .pending
            self.title = store.shownTitle(of: tab)
            self.path = Self.path(Self.displayPath(cwd: tab.cwd, title: tab.title, remoteHost: host),
                                  command: store.composerAgentCommand?.name)
            self.help = Self.helpText(title: tab.title, agent: nil, session: store.sessionDisplayName(hostID: tab.hostID, sessionID: tab.sessionID),
                                      host: host, cwd: tab.cwd, hint: "双击可自定义新标签名称")
        } else {
            let runtime = store.hosts.first(where: { $0.id == store.effectiveComposerHostID })
            let host = runtime.flatMap { $0.config.isLocal ? nil : $0.config.name }
            let agent = store.effectiveComposerAgent
            let cwd = store.effectiveComposerCwd
            self.kind = .draft
            self.icon = .preset(agent)
            self.tileProgram = agent.command?.first ?? DeckProgramTile.program(forAgentName: agent.rawValue)
            self.title = "新建对话"
            self.path = Self.path(Self.displayPath(cwd: cwd, title: "", remoteHost: host), command: store.composerAgentCommand?.name)
            self.help = Self.helpText(title: "新建对话", agent: agent.shortName, session: nil, host: host, cwd: cwd, hint: nil)
        }
    }
}

/// The header's leading icon: the agent's coloured tile, the one the sidebar row shows.
struct DeckThreadHeaderIcon: View {
    let icon: DeckThreadHeaderContent.Icon
    /// The program whose terminal tile is drawn (`DeckThreadHeaderContent.tileProgram`).
    var program: String = ""
    let palette: DeckPalette

    var body: some View {
        let side = DeckThreadHeaderMetrics.iconSide
        Group {
            switch icon {
            // The terminal's tab tile for the program, as the sidebar row draws it.
            case .agent(let name):
                DeckProgramTileView(program: program.isEmpty ? DeckProgramTile.program(forAgentName: name) : program,
                                    side: side, palette: palette)
            case .preset(let preset):
                DeckProgramTileView(program: program.isEmpty ? (preset.command?.first ?? preset.rawValue) : program,
                                    side: side, palette: palette)
            case .pending:
                // The sidebar's tile for a tab whose agent is not chosen yet.
                ZStack {
                    RoundedRectangle(cornerRadius: side * 0.25)
                        .fill(palette.pillBg)
                        .overlay(RoundedRectangle(cornerRadius: side * 0.25).stroke(palette.border, lineWidth: 0.65))
                    Image(systemName: "sparkles")
                        .font(.system(size: side * 0.55, weight: .semibold))
                        .foregroundStyle(palette.fgTertiary)
                }
            }
        }
        .frame(width: side, height: side)
        .accessibilityHidden(true)
    }
}

/// The title and path on one line, sized as the terminal's pane header sizes them: the title
/// takes its own width up to 60 % of the room and truncates at its end, the path takes what is
/// left and truncates in its middle. Both are centred on the row.
struct DeckThreadHeaderTitleLayout: Layout {
    var spacing: CGFloat = DeckThreadHeaderMetrics.spacing

    /// The widths the title and the path get in `available` points: their own when both fit.
    static func widths(available: CGFloat, title: CGFloat, path: CGFloat?, spacing: CGFloat) -> (title: CGFloat, path: CGFloat) {
        guard let path else { return (min(title, max(0, available)), 0) }
        if title + spacing + path <= available { return (title, path) }
        let titleWidth = min(title, max(0, available * DeckThreadHeaderMetrics.titleShare))
        let pathWidth = min(path, max(0, available - titleWidth - spacing))
        return (titleWidth, pathWidth)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let first = subviews.first else { return .zero }
        let title = first.sizeThatFits(.unspecified)
        let path = subviews.count > 1 ? subviews[1].sizeThatFits(.unspecified) : nil
        let ideal = title.width + (path.map { spacing + $0.width } ?? 0)
        let width = min(proposal.width ?? ideal, ideal)
        return CGSize(width: max(0, width), height: max(title.height, path?.height ?? 0))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let first = subviews.first else { return }
        let title = first.sizeThatFits(.unspecified).width
        let path = subviews.count > 1 ? subviews[1].sizeThatFits(.unspecified).width : nil
        let widths = Self.widths(available: bounds.width, title: title, path: path, spacing: spacing)
        first.place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading,
                    proposal: ProposedViewSize(width: widths.title, height: bounds.height))
        if subviews.count > 1 {
            subviews[1].place(at: CGPoint(x: bounds.minX + widths.title + spacing, y: bounds.midY), anchor: .leading,
                              proposal: ProposedViewSize(width: widths.path, height: bounds.height))
        }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
