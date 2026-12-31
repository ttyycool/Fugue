import AppKit
import SwiftUI

enum WorkspaceSessionDirectory {
    static func openWorkspaces(including current: WorkspaceModel, candidates: [WorkspaceModel]? = nil) -> [WorkspaceModel] {
        let raw: [WorkspaceModel]
        if let candidates {
            raw = candidates
        } else {
            let storeSessions = current.sessionStore.sessions
            let registryModels = (current.sessionRegistry ?? current.sessionStore.registry)?.allLiveModels ?? []
            let nsWindowModels = (NSApp?.windows ?? []).compactMap { ($0 as? WorkspaceWindow)?.model }
            raw = storeSessions + registryModels + nsWindowModels
        }
        var seen = Set<UUID>()
        var result: [WorkspaceModel] = []
        for item in (candidates != nil ? raw : (current.sessionStore.sessions + [current] + raw)) {
            let owner = item
            guard !owner.isClosed else { continue }
            if seen.insert(owner.controlID).inserted {
                result.append(owner)
            }
        }
        if result.isEmpty, !current.isClosed {
            result.append(current)
        }
        return result
    }
}

struct WorkspaceSessionRow: Identifiable, Equatable {
    enum Kind: Equatable {
        case existing(ObjectIdentifier, name: String, tabCount: Int, isCurrent: Bool, activeState: Int, remoteHostName: String? = nil)
        case create(String)
    }
    let id: String
    let kind: Kind
    var title: String {
        switch kind {
        case .existing(_, let name, _, _, _, _): return name
        case .create(let name): return "Create “\(name)”"
        }
    }
}

enum WorkspaceSessionPopupLogic {
    static func sanitizedCreateName(_ query: String) -> String? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.unicodeScalars.count <= 128,
              !trimmed.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else {
            return nil
        }
        return trimmed
    }

    static func rows(
        query: String,
        current: WorkspaceModel,
        workspaces: [WorkspaceModel]
    ) -> (rows: [WorkspaceSessionRow], targets: [String: WorkspaceModel]) {
        let owner = current
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var targets: [String: WorkspaceModel] = [:]
        var rows: [WorkspaceSessionRow] = []
        for workspace in workspaces where !workspace.isClosed {
            let matchesName = workspace.workspaceName.localizedCaseInsensitiveContains(trimmed)
            let matchesHost = workspace.remoteHostName?.localizedCaseInsensitiveContains(trimmed) == true
            if !trimmed.isEmpty, !matchesName, !matchesHost {
                continue
            }
            let oid = ObjectIdentifier(workspace)
            let key = "workspace-\(UInt(bitPattern: oid))"
            targets[key] = workspace
            let shownPanes = workspace.panes.values.filter { !$0.isClosed && !workspace.paneIsMuted($0.id) }
            let shownStates = shownPanes.compactMap { $0.tabAttention?.state }
            // Server activity (D3): blocked, error, working, done; the legacy path keeps the highest state.
            let activeState = shownPanes.contains(where: \.usesServerActivity)
                ? [3, 4, 1, 2].first(where: shownStates.contains) ?? (shownStates.max() ?? 0)
                : shownStates.max() ?? 0
            rows.append(
                WorkspaceSessionRow(
                    id: key,
                    kind: .existing(
                        oid,
                        name: workspace.workspaceName,
                        tabCount: workspace.tabs.count,
                        isCurrent: workspace === owner,
                        activeState: activeState,
                        remoteHostName: workspace.remoteHostName
                    )
                )
            )
        }
        if let candidate = sanitizedCreateName(query),
           !workspaces.contains(where: { $0.workspaceName.localizedCaseInsensitiveCompare(candidate) == .orderedSame }) {
            rows.append(WorkspaceSessionRow(id: "create-\(candidate.lowercased())", kind: .create(candidate)))
        }
        return (rows, targets)
    }

    @discardableResult
    static func createOrSwitch(
        row: WorkspaceSessionRow,
        targets: [String: WorkspaceModel],
        from current: WorkspaceModel,
        spawner: ((String, String) -> WorkspaceWindow?)? = nil
    ) -> WorkspaceWindow? {
        switch row.kind {
        case .existing:
            guard let target = targets[row.id], !target.isClosed else { return nil }
            if let window = target.window as? WorkspaceWindow {
                NSApp?.activate(ignoringOtherApps: true)
                window.makeKeyAndOrderFront(nil)
                target.restoreTerminalFocus()
                return window
            }
            current.selectSession(target.controlID)
            return target.window as? WorkspaceWindow
        case .create(let name):
            let cwd = current.focusedPane?.currentDirectory() ?? current.initialDirectory
            if let spawner {
                let win = spawner(cwd, name)
                _ = try? win?.model.setWorkspaceName(name)
                return win
            }
            let created = current.createSession(name: name, cwd: cwd, select: true)
            return created.window as? WorkspaceWindow
        }
    }
}

/// Build 1758's session switcher. Horizontal tabs open it from the session
/// button as a 194 pt popover (check left, ⌘1… right); with a sidebar,
/// Change Session (⌘K) shows it as a palette page (330 pt, check right).
/// Both list the open sessions, select under the pointer, and end with New
/// Session ⇧⌘N.
struct WorkspaceSessionPopup: View {
    enum Style { case popover, palette }
    @ObservedObject var model: WorkspaceModel
    @ObservedObject private var sessionStore: WorkspaceSessionStore
    @Binding var isPresented: Bool
    var style: Style = .popover
    @State private var query = ""
    @State private var selectedIndex: Int?

    init(model: WorkspaceModel, isPresented: Binding<Bool>, style: Style = .popover) {
        self.model = model
        self.sessionStore = model.sessionStore
        self._isPresented = isPresented
        self.style = style
    }

    private var theme: TerminalTheme {
        TerminalTheme(dark: model.dark, theme: model.theme, interface: model.interfaceAppearance, paneStyle: model.paneStyle)
    }

    private var computed: (rows: [WorkspaceSessionRow], targets: [String: WorkspaceModel]) {
        let all = WorkspaceSessionDirectory.openWorkspaces(including: model)
        return WorkspaceSessionPopupLogic.rows(query: query, current: model, workspaces: all)
    }

    /// Start on the current session; typing moves to the first match.
    private func resolvedSelectedIndex(in rows: [WorkspaceSessionRow]) -> Int? {
        guard !rows.isEmpty else { return nil }
        if let selectedIndex { return min(max(0, selectedIndex), rows.count - 1) }
        if query.isEmpty, let current = rows.firstIndex(where: { if case .existing(_, _, _, true, _, _) = $0.kind { return true }; return false }) { return current }
        return 0
    }

    private var newSessionShortcut: String {
        model.shortcutController?.sequence(for: "newSession").map(\.label).joined(separator: " ") ?? "⇧⌘N"
    }

    var body: some View {
        let snapshot = computed
        let rows = snapshot.rows
        let targets = snapshot.targets
        let activeIndex = resolvedSelectedIndex(in: rows)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(theme.foreground)
                AppKitQueryField(
                    query: $query,
                    dark: model.dark,
                    font: .systemFont(ofSize: 13),
                    placeholder: "Filter or create...",
                    placeholderStyle: .tertiary,
                    accessibilityLabel: "Filter or create workspace",
                    accessibilityIdentifier: "fugue-session-popup-search",
                    initialFocus: .asyncOnWindowAttach,
                    onMove: { delta in
                        guard !rows.isEmpty else { selectedIndex = nil; return }
                        let current = resolvedSelectedIndex(in: rows) ?? 0
                        selectedIndex = (current + delta + rows.count) % rows.count
                    },
                    onSubmit: {
                        guard let idx = resolvedSelectedIndex(in: rows), rows.indices.contains(idx) else { return }
                        activate(rows[idx], targets: targets)
                    },
                    onCancel: {
                        if !query.isEmpty { query = "" } else { isPresented = false }
                    }
                )
                .frame(maxWidth: .infinity, minHeight: 20, maxHeight: 20)
            }
            .padding(.horizontal, 10).frame(height: 30)
            .background(RoundedRectangle(cornerRadius: 9).fill(Color.primary.opacity(0.06)))
            .padding(.horizontal, 6).padding(.top, 6).padding(.bottom, 4)

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                        let selected = activeIndex == index
                        Button { activate(row, targets: targets) } label: {
                            sessionRowLabel(row, index: index, selected: selected)
                        }
                        .buttonStyle(.plain)
                        .onHover { if $0 { selectedIndex = index } }
                        .accessibilityIdentifier("fugue-session-row-\(row.id)")
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
            }
            .frame(maxHeight: 340)
            .fixedSize(horizontal: false, vertical: true)

            Divider().opacity(0.6).padding(.horizontal, style == .popover ? 12 : 0)

            VStack(alignment: .leading, spacing: 0) {
                SessionPopupActionRow(title: L("New Session"), symbol: style == .popover ? "rectangle.stack.badge.plus" : nil,
                                      shortcut: newSessionShortcut, theme: theme) {
                    isPresented = false; model.createSessionOnCurrentHost()
                }
                .accessibilityIdentifier("fugue-session-popup-new-session")
                if !RemoteHostManager.shared.hosts.isEmpty {
                    SessionPopupActionRow(title: L("New Session on Host…"), symbol: "globe",
                                          shortcut: "⌥⇧⌘N", theme: theme) {
                        isPresented = false
                        model.presentNewSessionHostPage()
                    }
                    .accessibilityIdentifier("fugue-session-popup-new-session-on-host")
                }
                // Add Remote Host lives in the File menu, the palette and the New Session on Host page;
                // the switcher ends with New Session.
            }
            .padding(.horizontal, 6).padding(.vertical, 4)
        }
        .frame(width: style == .popover ? 194 : 330)
        .onChange(of: query) { _, _ in selectedIndex = nil }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("fugue-session-popup")
    }

    @ViewBuilder
    private func sessionRowLabel(_ row: WorkspaceSessionRow, index: Int, selected: Bool) -> some View {
        let text = selected ? theme.accentOnSolid : theme.foreground
        HStack(spacing: 8) {
            switch row.kind {
            case .existing(_, let name, _, let isCurrent, _, let remoteHostName):
                if style == .popover {
                    Image(systemName: "checkmark").font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(text).opacity(isCurrent ? 1 : 0).frame(width: 14)
                }
                Text(name).foregroundStyle(text).lineLimit(1).truncationMode(.middle)
                if let remoteHostName, !remoteHostName.isEmpty {
                    Text(remoteHostName)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(selected ? theme.accentOnSolid.opacity(0.85) : theme.tertiary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background((selected ? theme.accentOnSolid : theme.foreground).opacity(0.1), in: Capsule())
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 4)
                if style == .popover, index < 9 {
                    Text("⌘\(index + 1)").font(.system(size: 12))
                        .foregroundStyle(selected ? theme.accentOnSolid.opacity(0.85) : theme.tertiary)
                } else if style == .palette, isCurrent {
                    Image(systemName: "checkmark").font(.system(size: 12, weight: .semibold)).foregroundStyle(text)
                }
            case .create(let name):
                if style == .popover { Color.clear.frame(width: 14, height: 1) }
                Text("Create “\(name)”").foregroundStyle(text).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                Text("↩").font(.system(size: 12)).foregroundStyle(selected ? theme.accentOnSolid.opacity(0.85) : theme.tertiary)
            }
        }
        .font(.system(size: 13))
        .padding(.horizontal, 10).frame(minHeight: 28)
        .contentShape(Rectangle())
        .background(RoundedRectangle(cornerRadius: 8).fill(selected ? theme.accentSolid : .clear))
    }

    private func activate(_ row: WorkspaceSessionRow, targets: [String: WorkspaceModel]) {
        isPresented = false
        _ = WorkspaceSessionPopupLogic.createOrSwitch(row: row, targets: targets, from: model)
    }
}

private struct SessionPopupActionRow: View {
    let title: String
    let symbol: String?
    let shortcut: String
    let theme: TerminalTheme
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if let symbol {
                    FugueSymbolImage(name: symbol, size: 12, weight: .regular)
                        .foregroundStyle(theme.foreground)
                        .frame(width: 14)
                }
                Text(title).foregroundStyle(theme.foreground)
                Spacer(minLength: 4)
                if !shortcut.isEmpty { Text(shortcut).font(.system(size: 12)).foregroundStyle(theme.tertiary) }
            }
            .font(.system(size: 13))
            .padding(.horizontal, 10).frame(minHeight: 28)
            .contentShape(Rectangle())
        }
        // Build 1758: New Session gives no hover feedback; the selection stays on the sessions.
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }
}
