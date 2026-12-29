import AppKit
import SwiftUI

/// Build 1853 asks before closing a session, tab or pane (or the other tabs or panes)
/// while one of its programs reports Working ("is still working") or Blocked
/// ("is waiting on a response"), or holds a Done report the user has not seen yet
/// ("has a response you haven't seen"). A popover under the target names each such
/// program, with an arrow that goes to it; Cancel keeps everything, the red
/// button closes. Closes from the CLI, Lua and the debug channel do not ask.
/// A window (its red button, Close Window) asks the same way for every session that
/// ends with it; quitting asks with an alert (`QuitConfirmation`). Neither asks about
/// a session in a fugue-server: its programs go on running there.
enum CloseScope: Equatable {
    case window
    case session(UUID)
    case tab(UUID)
    case pane(UUID)
    case otherTabs
    case otherPanes

    /// In the interface language, like the confirm title and a busy program's description.
    var question: String {
        switch self {
        case .window: return L("Did you mean to close this window?")
        case .session: return L("Did you mean to close this session?")
        case .tab: return L("Did you mean to close this tab?")
        case .pane: return L("Did you mean to close this pane?")
        case .otherTabs: return L("Did you mean to close the other tabs?")
        case .otherPanes: return L("Did you mean to close the other panes?")
        }
    }
    var confirmTitle: String {
        switch self {
        case .window: return L("Close Window")
        case .session: return L("Close Session")
        case .tab: return L("Close Tab")
        case .pane: return L("Close Pane")
        case .otherTabs: return L("Close Other Tabs")
        case .otherPanes: return L("Close Other Panes")
        }
    }
}

struct BusyProgram: Identifiable, Equatable {
    enum Reason: Equatable { case blocked, working, unseen }
    let id: UUID
    let tab: UUID
    let name: String
    let reason: Reason
    var description: String {
        switch reason {
        case .blocked: return L("is waiting on a response")
        case .working: return L("is still working")
        case .unseen: return L("has a response you haven\u{2019}t seen")
        }
    }
}

extension WorkspaceModel {
    /// The pane with this id in this session or another session of its window.
    func owningPane(_ id: UUID) -> TerminalPane? {
        panes[id] ?? sessionStore.sessions.lazy.compactMap { $0.panes[id] }.first
    }

    /// The model holding the tabs a scope names: another session for its header,
    /// or the session that owns a sidebar tab.
    func closeOwner(_ scope: CloseScope) -> WorkspaceModel {
        switch scope {
        case .session(let id): return sessionStore.session(for: id) ?? self
        case .tab(let id):
            if tabs.contains(where: { $0.id == id }) { return self }
            return sessionStore.sessions.first { $0.tabs.contains { $0.id == id } } ?? self
        case .pane(let id):
            if panes[id] != nil { return self }
            return sessionStore.sessions.first { $0.panes[id] != nil } ?? self
        default: return self
        }
    }

    /// A session in a fugue-server (this Mac's or a remote host's) is only let go of when its
    /// window closes (`WorkspaceWindow.windowWillClose` detaches it): its terminals and their
    /// programs go on in the server, and the session opens again from there. A session on local
    /// PTYs ends with its window.
    var outlivesItsWindow: Bool { serverClient != nil }

    /// `outlivesItsWindow`: which sessions go on after their window closes (tests name them).
    func busyPrograms(_ scope: CloseScope, outlivesItsWindow: (WorkspaceModel) -> Bool = { $0.outlivesItsWindow }) -> [BusyProgram] {
        let owner = closeOwner(scope)
        let tabs: [WorkspaceTab]
        var exclude: UUID?
        switch scope {
        case .window:
            // The window owns its sessions. Those that end with it are asked about; one in a
            // fugue-server keeps its programs running, as when Fugue quits (`QuitConfirmation`).
            // Closing a session, tab or pane ends its terminals in the server too, and asks.
            let sessions = sessionStore.sessions.contains { $0 === self } ? sessionStore.sessions : [self]
            return sessions.filter { !outlivesItsWindow($0) }.flatMap { $0.busyPrograms(in: $0.tabs) }
        case .session: tabs = owner.tabs
        case .tab(let id): tabs = owner.tabs.filter { $0.id == id }
        case .pane(let id):
            guard let tab = owner.tabs.first(where: { $0.paneIDs.contains(id) }) else { return [] }
            // Closing a tab's last pane closes the tab; the prompt still names just the pane.
            return owner.busyPrograms(in: [tab]).filter { $0.id == id }
        case .otherTabs: tabs = owner.tabs.filter { $0.id != owner.selectedTab }
        case .otherPanes:
            tabs = owner.currentTab.map { [$0] } ?? []
            exclude = owner.focusedPane?.id
        }
        return owner.busyPrograms(in: tabs).filter { $0.id != exclude }
    }

    private func busyPrograms(in tabs: [WorkspaceTab]) -> [BusyProgram] {
        tabs.flatMap { tab in
            tab.paneIDs.compactMap { id -> BusyProgram? in
                guard let pane = panes[id], !pane.isClosed else { return nil }
                // With server activity, the record that stands for the block's activity.
                let states = Set(pane.activityRecords.values.map(\.state))
                let reason: BusyProgram.Reason
                if states.contains(3) { reason = .blocked }
                else if states.contains(1) { reason = .working }
                // A Done report stays until the pane is typed in; it is unseen only until the tab
                // was on screen (or a client such as Fugue Agents showed it: `mark_seen`). Counting
                // every Done report asked about replies the user had already read.
                else if states.contains(2), pane.unseenStatus?.state == 2 { reason = .unseen }
                else { return nil }
                return BusyProgram(id: id, tab: tab.id, name: ProgramIconCatalog.displayName(for: pane.programName), reason: reason)
            }
        }
    }

    /// Closes at once when nothing in the scope is busy; otherwise asks first.
    /// Call it on the window's model; `perform` closes in whichever session owns the target.
    func requestClose(_ scope: CloseScope, perform: @escaping () -> Void) {
        let busy = busyPrograms(scope)
        guard !busy.isEmpty, let window, window.isVisible else { perform(); return }
        CloseConfirmationPresenter.shared.present(scope: scope, programs: busy, model: self, window: window, confirm: perform)
    }

    func requestCloseSession(_ id: UUID) { requestClose(.session(id)) { [weak self] in self?.closeSession(id) } }
    func requestCloseTab(_ id: UUID) {
        let owner = closeOwner(.tab(id))
        requestClose(.tab(id)) { [weak owner] in owner?.closeTab(id) }
    }
    func requestClosePane(_ id: UUID, inTab tab: UUID) {
        let owner = closeOwner(.pane(id))
        requestClose(.pane(id)) { [weak owner] in owner?.closePaneInTab(tab, pane: id) }
    }
    func requestClosePane(_ id: UUID? = nil) {
        guard let target = id ?? focusedPane?.id else { closePane(id); return }
        requestClose(.pane(target)) { [weak self] in self?.closePane(target) }
    }
    func requestCloseOtherTabs() { requestClose(.otherTabs) { [weak self] in self?.closeOtherTabs() } }
    func requestCloseOtherPanes() { requestClose(.otherPanes) { [weak self] in self?.closeOtherPanes() } }

    /// The arrow beside a busy program: show it instead of closing.
    func goToBusyProgram(_ program: BusyProgram) {
        let owner = sessionStore.sessions.first { $0.tabs.contains { $0.id == program.tab } } ?? self
        if owner === self { selectTab(program.tab) } else { selectTabInSession(sessionID: owner.controlID, tabID: program.tab) }
        owner.focus(program.id)
    }
}

/// Quitting ends every program in every window. Several windows can be involved, or none on
/// screen while Fugue is hidden, so the question is an alert instead of a popover on one window.
enum QuitConfirmation {
    /// Programs named in the alert; the rest are counted.
    static let listed = 6

    /// Every busy program across the app's sessions, by the close popover's definition.
    /// The programs quitting would end. A terminal that runs in a fugue-server (this Mac's or a
    /// remote host's) keeps running when Fugue quits, so it is not one of them; stopping the
    /// server is what ends it, and that asks instead (`AppDelegate.confirmServerStop`).
    static func busyPrograms(
        in models: [WorkspaceModel],
        keepsRunning: (TerminalPane) -> Bool = { $0.isServerBacked }
    ) -> [BusyProgram] {
        models.filter { !$0.isClosed }.flatMap { model in
            model.busyPrograms(.session(model.controlID)).filter { program in
                guard let pane = model.owningPane(program.id) else { return true }
                return !keepsRunning(pane)
            }
        }
    }

    /// One line per terminal stopping the server would interrupt, worded as the quit alert's.
    static func detail(_ terminals: [ServerBusyTerminalDTO]) -> String {
        let programs = terminals.map { terminal -> BusyProgram in
            let reason: BusyProgram.Reason = terminal.reason == "blocked" ? .blocked : terminal.reason == "unseen" ? .unseen : .working
            return BusyProgram(id: UUID(), tab: UUID(), name: terminal.name, reason: reason)
        }
        return detail(programs)
    }

    /// One line per busy program, worded as the close popover words them.
    static func detail(_ programs: [BusyProgram]) -> String {
        var lines = programs.prefix(listed).map { $0.name + " " + $0.description }
        if programs.count > listed { lines.append(L(format: "and %d more", programs.count - listed)) }
        return lines.joined(separator: "\n")
    }

    /// True when the user chose to quit. Tests never wait on a modal alert: they set `AppDelegate.confirmQuit`.
    static func ask(_ programs: [BusyProgram]) -> Bool {
        guard NSClassFromString("XCTestCase") == nil else { return true }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L("Did you mean to quit Fugue?")
        alert.informativeText = detail(programs)
        alert.addButton(withTitle: L("Quit Fugue"))
        alert.addButton(withTitle: L("Cancel"))
        // Quit can come from the Dock or the status item while another app is in front.
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }
}

final class CloseConfirmationPresenter: NSObject, NSPopoverDelegate {
    static let shared = CloseConfirmationPresenter()
    private(set) var popover: NSPopover?
    private(set) var scope: CloseScope?
    private var confirmed: (() -> Void)?

    func present(scope: CloseScope, programs: [BusyProgram], model: WorkspaceModel, window: NSWindow, confirm: @escaping () -> Void) {
        dismiss()
        guard let content = window.contentView else { confirm(); return }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = model.animationStyle.allowsMotion(reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        popover.appearance = NSAppearance(named: model.dark ? .darkAqua : .aqua)
        let controller = NSHostingController(rootView: CloseConfirmationView(
            question: scope.question, confirmTitle: scope.confirmTitle, programs: programs,
            cancel: { [weak self] in self?.dismiss() },
            confirm: { [weak self] in self?.confirm() },
            go: { [weak self, weak model] program in self?.dismiss(); model?.goToBusyProgram(program) }))
        // A hosted SwiftUI view gives the popover no size unless asked.
        controller.sizingOptions = .preferredContentSize
        popover.contentViewController = controller
        popover.contentSize = controller.view.fittingSize
        popover.delegate = self
        let anchor = Self.anchor(for: scope, model: model, window: window) ?? NSRect(x: content.bounds.midX - 1, y: 0, width: 2, height: 44)
        var rect = content.convert(anchor, from: nil)
        if rect.isEmpty { rect = rect.insetBy(dx: -1, dy: -1) }
        self.popover = popover; self.scope = scope; confirmed = confirm
        popover.show(relativeTo: rect, of: content, preferredEdge: content.isFlipped ? .maxY : .minY)
    }
    func dismiss() {
        popover?.close(); popover = nil; scope = nil; confirmed = nil
    }
    /// The red button: closes what the question was about.
    func confirm() {
        let action = confirmed
        dismiss(); action?()
    }
    func popoverDidClose(_ notification: Notification) {
        if (notification.object as? NSPopover) === popover { popover = nil; scope = nil; confirmed = nil }
    }

    /// Window rect the popover points at: the session's name, the tab row, or the pane header's close button.
    static func anchor(for scope: CloseScope, model: WorkspaceModel, window: NSWindow) -> NSRect? {
        func strips(_ view: NSView) -> [NativeTabStripView] {
            (view as? NativeTabStripView).map { [$0] } ?? view.subviews.flatMap(strips)
        }
        let all = window.contentView.map(strips) ?? []
        func windowRect(_ rect: NSRect, in strip: NativeTabStripView) -> NSRect? {
            guard !strip.isHiddenOrHasHiddenAncestor else { return nil }
            var local = rect
            if !strip.host.isFlipped { local.origin.y = strip.host.bounds.height - rect.maxY }
            let result = strip.host.convert(local, to: nil)
            let visible = strip.contentView.convert(strip.contentView.bounds, to: nil)
            return result.intersects(visible) ? result : nil
        }
        func header(_ pane: UUID?) -> NSRect? {
            guard let pane, let header = PaneHeaderView.header(for: pane, in: window) else { return nil }
            let frame = header.convert(header.bounds, to: nil)
            return NSRect(x: frame.maxX - 30, y: frame.minY, width: 22, height: frame.height)
        }
        // Anchor the tab's question at its Close button.
        func tabClose(_ id: UUID) -> NSRect? {
            for strip in all { if let frame = strip.tabCloseFrames[id], let rect = windowRect(frame, in: strip) { return rect } }
            return nil
        }
        func tabRow(_ id: UUID?) -> NSRect? {
            guard let id else { return nil }
            for strip in all { if let frame = strip.tabFrames[id], let rect = windowRect(frame, in: strip) { return rect } }
            return nil
        }
        switch scope {
        case .window:
            // Under the red button; in full screen the title bar is another window's.
            guard let button = window.standardWindowButton(.closeButton), button.window === window,
                  !button.isHiddenOrHasHiddenAncestor else { return nil }
            return button.convert(button.bounds, to: nil)
        case .session(let id):
            for strip in all where strip.vertical {
                guard let frame = strip.sessionHeaderFrames[id] else { continue }
                // Anchor the question to the session name.
                let name = closeOwnerName(model: model, id: id)
                let width = min(frame.width - 72, ceil((name as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 11, weight: .medium)]).width))
                let nameRect = NSRect(x: frame.minX + 22, y: frame.minY, width: max(20, width), height: frame.height - 4)
                if let rect = windowRect(nameRect, in: strip) { return rect }
            }
            return tabRow(model.closeOwner(scope).selectedTab)
        case .tab(let id): return tabClose(id) ?? tabRow(id) ?? header(model.focusedPane?.id)
        case .pane(let id): return header(id) ?? tabRow(model.selectedTab)
        case .otherTabs: return tabRow(model.selectedTab)
        case .otherPanes: return header(model.focusedPane?.id) ?? tabRow(model.selectedTab)
        }
    }
    private static func closeOwnerName(model: WorkspaceModel, id: UUID) -> String {
        (model.sessionStore.session(for: id) ?? model).workspaceName
    }
}

/// Measured on Build 1853 (session, tab and pane): as wide as the 12 pt semibold question
/// plus 15 pt each side (236 / 212 / 222 pt); one secondary row per busy program, 17 pt
/// in (11 pt), with its terminal glyph and a go-to arrow; Cancel and a red action as 24 pt
/// capsules (12 pt) sharing the width, 7 pt apart, 11 pt from the edges.
struct CloseConfirmationView: View {
    let question: String
    let confirmTitle: String
    let programs: [BusyProgram]
    let cancel: () -> Void
    let confirm: () -> Void
    let go: (BusyProgram) -> Void
    @Environment(\.colorScheme) private var colorScheme
    static func width(_ question: String) -> CGFloat {
        ceil((question as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12, weight: .semibold)]).width) + 30
    }
    /// The popover is as wide as its question 1853. A language with a short question
    /// (Chinese) would leave no room for the rows and wrap the buttons, so the width also covers the
    /// two buttons and the program rows, the rows only up to `rowFloor`: past it a long row is cut
    /// short as before.
    static let rowFloor: CGFloat = 200
    static func width(question: String, confirmTitle: String, programs: [BusyProgram]) -> CGFloat {
        func measure(_ text: String, size: CGFloat) -> CGFloat {
            ceil((text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: size)]).width)
        }
        // Outer padding 11 + 11; each button's title sits in a capsule with room to breathe.
        let buttons = 2 * (max(measure(L("Cancel"), size: 12), measure(confirmTitle, size: 12)) + 24) + 7 + 22
        // Glyph 12, gaps 6 + 6, arrow 14, row padding 6 + 6, outer padding 11 + 11.
        let rows = (programs.map { measure("\($0.name) \($0.description)", size: 11) }.max() ?? 0) + 72
        return max(width(question), buttons, min(rows, rowFloor))
    }
    /// Build 1853 light: (198,36,44) text on the same red at 14 %.
    private var destructive: Color {
        colorScheme == .dark ? Color(nsColor: .systemRed) : Color(red: 198 / 255, green: 36 / 255, blue: 44 / 255)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(question).font(.system(size: 12, weight: .semibold)).foregroundStyle(.primary)
                .lineLimit(1).fixedSize()
                .padding(.horizontal, 4)
            VStack(alignment: .leading, spacing: 4) {
                ForEach(programs) { program in
                    HStack(spacing: 6) {
                        // The pane header's program glyph.
                        if let glyph = ProgramIconCatalog.headerImage(for: program.name) {
                            Image(nsImage: glyph).resizable().scaledToFit().frame(width: 12, height: 12)
                        } else {
                            Image(systemName: processSymbol(program.name)).font(.system(size: 11))
                        }
                        Text("\(program.name) \(program.description)").font(.system(size: 11)).lineLimit(1)
                        Button { go(program) } label: {
                            Image(systemName: "arrow.right.circle.fill").font(.system(size: 12))
                        }.buttonStyle(.plain).accessibilityLabel(L(format: "Go to %@", program.name))
                    }.foregroundStyle(.secondary)
                }
            }.padding(.horizontal, 6).padding(.top, 8)
            HStack(spacing: 7) {
                Button(action: cancel) {
                    Text(L("Cancel")).font(.system(size: 12)).foregroundStyle(.primary)
                        .frame(maxWidth: .infinity, minHeight: 24).background(Capsule().fill(Color.primary.opacity(0.07)))
                        .contentShape(Capsule())
                }.buttonStyle(.plain).keyboardShortcut(.cancelAction)
                Button(action: confirm) {
                    Text(confirmTitle).font(.system(size: 12)).foregroundStyle(destructive)
                        .frame(maxWidth: .infinity, minHeight: 24).background(Capsule().fill(destructive.opacity(0.14)))
                        .contentShape(Capsule())
                }.buttonStyle(.plain)
            }.padding(.top, 13)
        }
        .padding(.horizontal, 11).padding(.top, 12).padding(.bottom, 10)
        .frame(width: Self.width(question: question, confirmTitle: confirmTitle, programs: programs), alignment: .leading)
    }
}
