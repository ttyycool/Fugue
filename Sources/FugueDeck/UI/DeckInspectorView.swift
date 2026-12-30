import AppKit
import SwiftUI

/// T3 Code-inspired Right Inspector Panel:
/// - Top tab bar (`Changes +N -M` | `Files`) on the conversation header's row
/// - Collapsible per-file Diff accordions with dual old/new line-number gutters & click-to-cite lines
/// - Flat borderless Workspace File Browser & line-numbered syntax-colored preview
public struct DeckInspectorView: View {
    @Bindable var store: DeckStore
    let palette: DeckPalette

    /// The path typed to go to another folder; nil while its field is not open.
    @State private var typedPath: String?
    @State private var typedPathProblem: String?
    @FocusState private var typingPath: Bool

    public init(store: DeckStore, palette: DeckPalette) {
        self.store = store
        self.palette = palette
    }

    public var body: some View {
        let changedFiles = store.inspectorTab == .changes ? filteredDiffFiles : []

        VStack(spacing: 0) {
            // The tab row, on the conversation header's row (`deckHeaderRow`).
            ZStack {
                DeckWindowDragArea()

                HStack(spacing: 6) {
                    // Segmented Switcher (Changes | Files)
                    HStack(spacing: 2) {
                        ForEach(DeckInspectorTab.allCases.filter { $0 != .preview || store.previewItem != nil }, id: \.self) { tab in
                            let active = store.inspectorTab == tab
                            Button {
                                store.inspectorTab = tab
                                if tab == .files && store.workspaceListing.entries.isEmpty {
                                    Task { await store.loadWorkspaceDirectory(relPath: "") }
                                }
                            } label: {
                                HStack(spacing: 5) {
                                    Text(tab.rawValue)
                                        .font(.system(size: 12, weight: active ? .semibold : .medium))
                                        .foregroundStyle(active ? palette.fg : palette.fgSecondary)
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)

                                    if tab == .changes {
                                        if !store.totalDiffStat.isEmpty {
                                            DeckDiffStatPill(stat: store.totalDiffStat, palette: palette, compact: true)
                                        } else if !store.activeGitStatus.files.isEmpty {
                                            Text("\(store.activeGitStatus.files.count)")
                                                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                                .foregroundStyle(palette.fgTertiary)
                                                .lineLimit(1)
                                                .fixedSize(horizontal: true, vertical: false)
                                        }
                                    }
                                }
                                .fixedSize(horizontal: true, vertical: false)
                                .padding(.horizontal, 10)
                                // 27 pt with the track: inside the 36 pt row with room above and below.
                                .padding(.vertical, 4)
                                .background(
                                    RoundedRectangle(cornerRadius: 6)
                                        .fill(active ? palette.raisedBg : Color.clear)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6)
                                        .stroke(active ? palette.border : Color.clear, lineWidth: 1)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(2)
                    .background(palette.pillBg, in: RoundedRectangle(cornerRadius: 8))

                    Spacer(minLength: 4)

                    if store.inspectorTab == .changes && !store.parsedDiffFiles.isEmpty {
                        let allCollapsed = store.collapsedDiffFileIDs.count >= store.parsedDiffFiles.count
                        DeckIconButton(
                            systemImage: allCollapsed ? "rectangle.expand.vertical" : "rectangle.compress.vertical",
                            palette: palette,
                            size: 26,
                            iconSize: 11.5,
                            helpText: allCollapsed ? "展开全部 Diff" : "折叠全部 Diff"
                        ) {
                            withAnimation(.easeInOut(duration: 0.14)) {
                                store.setAllDiffFilesCollapsed(!allCollapsed)
                            }
                        }

                        let canWrap = DeckDiffCards.canWrap(changedFiles)
                        DeckIconButton(
                            systemImage: "text.alignleft",
                            palette: palette,
                            isActive: store.diffWrapLines && canWrap,
                            size: 26,
                            iconSize: 11.5,
                            helpText: !canWrap ? "改动太多，无法自动换行（可先过滤文件）" : store.diffWrapLines ? "切换为水平滚动" : "切换为自动换行"
                        ) {
                            store.diffWrapLines.toggle()
                        }
                        .disabled(!canWrap)
                        .opacity(canWrap ? 1 : 0.4)
                    }

                    if store.inspectorTab != .preview {
                        DeckIconButton(
                            systemImage: DeckSymbols.reload,
                            palette: palette,
                            size: 26,
                            iconSize: 11.5,
                            helpText: "刷新检查器"
                        ) {
                            Task {
                                if store.inspectorTab == .changes {
                                    await store.refreshActiveBlockDetails()
                                } else {
                                    await store.reloadFiles()
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 10)
                .deckHeaderRow()
            }
            .frame(height: DeckPalette.topChromeHeight)
            .overlay(alignment: .bottom) {
                Rectangle().fill(palette.border).frame(height: 1)
            }

            switch store.inspectorTab {
            case .changes:
                changesView(changedFiles)
            case .files:
                filesView
            case .preview:
                if let item = store.previewItem {
                    DeckPreviewPane(store: store, item: item, palette: palette)
                } else {
                    filesView
                }
            }
        }
        .background(palette.inspectorBg)
    }

    // MARK: - Changes Tab (Per-File Collapsible Diffs)

    @ViewBuilder
    private func changesView(_ files: [DeckParsedDiffFile]) -> some View {
        let git = store.activeGitStatus

        if !git.is_repo {
            emptyState(
                icon: "doc.text.magnifyingglass",
                title: "当前目录不是 Git 仓库",
                subtitle: "切换到代码仓库目录后，这里会实时展示变更文件和行级 Diff。"
            )
        } else if store.parsedDiffFiles.isEmpty, store.isReadingDiff, !git.diff.isEmpty {
            // Not clean: its files show in a moment.
            Color.clear
        } else if store.parsedDiffFiles.isEmpty {
            emptyState(
                icon: "checkmark.circle",
                iconColor: palette.green,
                title: "工作区干净 · \(git.branch)",
                subtitle: "Agent 修改文件后，这里会自动展示新增、删除行统计与 Patch。"
            )
        } else {
            VStack(spacing: 0) {
                // Sub-toolbar: Filter + Summary
                HStack(spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 10.5))
                            .foregroundStyle(palette.fgTertiary)
                        TextField("过滤变更文件…", text: $store.inspectorFilterText)
                            .textFieldStyle(.plain)
                            .font(.system(size: 11.5))
                            .foregroundStyle(palette.fg)
                        if !store.inspectorFilterText.isEmpty {
                            Button {
                                store.inspectorFilterText = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(palette.fgTertiary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(palette.cardBg, in: RoundedRectangle(cornerRadius: 7))
                    .overlay(RoundedRectangle(cornerRadius: 7).stroke(palette.border, lineWidth: 1))

                    Text("\(files.count) 文件")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(palette.fgTertiary)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(palette.border).frame(height: 1)
                }

                DeckDiffFileList(store: store, files: files, palette: palette)
            }
        }
    }

    private var filteredDiffFiles: [DeckParsedDiffFile] {
        let q = store.inspectorFilterText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return store.parsedDiffFiles }
        return store.parsedDiffFiles.filter { $0.path.lowercased().contains(q) }
    }

    // MARK: - Files Tab

    @ViewBuilder
    private var filesView: some View {
        let elsewhere = store.filesElsewhere
        if elsewhere == nil, let err = store.workspaceError {
            emptyState(
                icon: "folder.badge.questionmark",
                title: "暂无法读取远端目录",
                subtitle: err
            )
        } else {
            VStack(spacing: 0) {
                // Interactive Breadcrumb Bar
                HStack(spacing: 6) {
                    if store.filesHaveParent {
                        DeckIconButton(
                            systemImage: "chevron.left",
                            palette: palette,
                            size: 24,
                            iconSize: 10.5,
                            helpText: "返回上一级"
                        ) {
                            Task { await store.openFilesParent() }
                        }
                    }

                    let trail = filesTrail
                    let canGo = store.filesCanGoElsewhere
                    ScrollViewReader { proxy in
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 4) {
                                ForEach(Array(trail.enumerated()), id: \.offset) { index, step in
                                    // Nothing between `/` and the first folder.
                                    if index > 0, index > 1 || trail[0].name != "/" {
                                        Text("/")
                                            .font(.system(size: 11))
                                            .foregroundStyle(palette.fgTertiary)
                                    }
                                    let last = index == trail.count - 1
                                    Button(action: last && canGo ? { togglePathField() } : step.open) {
                                        Text(step.name)
                                            .font(.system(size: 11.5, weight: last || index == 0 ? .semibold : .medium))
                                            .foregroundStyle(last ? palette.fg : palette.fgSecondary)
                                    }
                                    .buttonStyle(.plain)
                                    .deckHelp(last && canGo ? "打开别的文件夹" : "")
                                }
                            }
                        }
                        // A long path shows its end.
                        .onChange(of: elsewhere?.folder, initial: true) {
                            if elsewhere != nil { proxy.scrollTo(trail.count - 1, anchor: .trailing) }
                        }
                    }

                    Spacer(minLength: 0)

                    if elsewhere != nil {
                        Button("回到项目目录") {
                            typedPath = nil
                            Task { await store.showProjectFiles() }
                        }
                        .controlSize(.small)
                        .fixedSize()
                    }
                    if canGo {
                        DeckIconButton(
                            systemImage: "folder",
                            palette: palette,
                            isActive: typedPath != nil,
                            size: 24,
                            iconSize: 11,
                            helpText: "打开别的文件夹"
                        ) { togglePathField() }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(palette.border).frame(height: 1)
                }

                if typedPath != nil, store.filesCanGoElsewhere {
                    pathField
                }

                // Filter bar
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 10.5))
                        .foregroundStyle(palette.fgTertiary)
                    TextField("过滤当前目录…", text: $store.inspectorFilterText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.fg)
                    if !store.inspectorFilterText.isEmpty {
                        Button {
                            store.inspectorFilterText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 10.5))
                                .foregroundStyle(palette.fgTertiary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(palette.cardBg, in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).stroke(palette.border, lineWidth: 1))
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(palette.border).frame(height: 1)
                }

                let entries = filteredWorkspaceEntries
                if let problem = elsewhere?.problem {
                    emptyState(icon: "folder.badge.questionmark", title: "无法读取这个文件夹", subtitle: problem)
                } else if entries.isEmpty, elsewhere?.isReading == true {
                    ProgressView()
                        .controlSize(.small)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if entries.isEmpty {
                    emptyState(
                        icon: "folder",
                        title: store.inspectorFilterText.isEmpty ? "目录为空" : "没有匹配的文件",
                        subtitle: store.inspectorFilterText.isEmpty ? "当前路径下没有可显示的文件。" : "尝试更换搜索关键词。"
                    )
                } else {
                    if let note = cutShortNote(shown: entries.count) {
                        Text(note)
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 17)
                            .padding(.top, 8)
                    }
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(spacing: 2) {
                                ForEach(entries) { entry in
                                    DeckWorkspaceFileRow(
                                        entry: entry,
                                        marked: entry.rel_path == elsewhere?.marked,
                                        // A remote host's server lists names only.
                                        showsSize: elsewhere == nil || store.linksNameFilesOfThisMac,
                                        palette: palette,
                                        onOpen: { open(entry) },
                                        onCite: {
                                            store.attachContextChip(path: entry.rel_path)
                                        }
                                    )
                                }
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                        }
                        .onChange(of: elsewhere?.isReading, initial: true) { _, isReading in
                            guard isReading == false, let marked = elsewhere?.marked else { return }
                            proxy.scrollTo(marked, anchor: .center)
                        }
                    }
                }
            }
            .onChange(of: store.inspectorFilterText) {
                Task { await store.filterFilesElsewhere() }
            }
            // Another conversation: its folder may have changed since it was last on screen.
            .onChange(of: store.previewOwnerKey, initial: true) {
                typedPath = nil
                if store.filesElsewhere?.isReading == false { Task { await store.readFilesElsewhere() } }
            }
        }
    }

    private func open(_ entry: DeckWorkspaceEntry) {
        if !entry.is_dir {
            Task { await store.openWorkspaceFile(relPath: entry.rel_path) }
        } else if store.filesElsewhere != nil {
            Task { await store.showFiles(in: entry.rel_path) }
        } else {
            store.inspectorFilterText = ""
            Task { await store.loadWorkspaceDirectory(relPath: entry.rel_path) }
        }
    }

    /// Said over the list when the folder has more than it shows.
    private func cutShortNote(shown: Int) -> String? {
        if let elsewhere = store.filesElsewhere {
            guard elsewhere.isCutShort else { return nil }
            let count = elsewhere.total.map { "这里有 \($0.formatted()) 项，" } ?? "这里的文件太多，"
            return count + "只列出前 \(shown.formatted()) 项。可以在上面过滤，或粘贴文件的完整路径。"
        }
        guard let total = store.workspaceListing.total, total > store.workspaceListing.entries.count else { return nil }
        return "这里有 \(total.formatted()) 项，只列出前 \(store.workspaceListing.entries.count.formatted()) 项。"
    }

    // MARK: Another folder

    private func togglePathField() {
        typedPathProblem = nil
        typedPath = typedPath == nil ? store.filesFolder : nil
        typingPath = typedPath != nil
    }

    /// A folder's or file's whole path, typed or pasted, or the system's folder window.
    private var pathField: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                TextField("粘贴文件夹或文件的完整路径", text: Binding(get: { typedPath ?? "" }, set: { typedPath = $0; typedPathProblem = nil }))
                    .textFieldStyle(.plain)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(palette.fg)
                    .focused($typingPath)
                    .onSubmit { goToTypedPath() }
                    .onExitCommand { typedPath = nil }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(palette.cardBg, in: RoundedRectangle(cornerRadius: 7))
                    .overlay(RoundedRectangle(cornerRadius: 7).stroke(typingPath ? palette.accent.opacity(0.6) : palette.border, lineWidth: 1))
                if store.linksNameFilesOfThisMac {
                    Button("选择…") { chooseFolder() }
                        .controlSize(.small)
                }
            }
            if let typedPathProblem {
                Text(typedPathProblem)
                    .font(.system(size: 11))
                    .foregroundStyle(palette.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .overlay(alignment: .bottom) {
            Rectangle().fill(palette.border).frame(height: 1)
        }
        // The field takes the keys once it is there; its text is selected, to paste over.
        .onAppear { typingPath = true }
    }

    private func goToTypedPath() {
        guard let typed = typedPath else { return }
        Task {
            if let problem = await store.openFiles(at: typed) {
                typedPathProblem = problem
            } else {
                typedPath = nil
            }
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "打开"
        panel.directoryURL = URL(fileURLWithPath: store.filesFolder)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        typedPath = nil
        Task { await store.showFiles(in: url.standardizedFileURL.path) }
    }

    /// The folders down to the one shown: from the conversation's own, or the whole path elsewhere.
    private var filesTrail: [(name: String, open: () -> Void)] {
        func step(_ name: String, _ open: @escaping () async -> Void) -> (name: String, open: () -> Void) {
            (name, { Task { @MainActor in await open() } })
        }
        if let elsewhere = store.filesElsewhere {
            return DeckFolderPath.trail(elsewhere.folder, home: store.filesHome).map { folder in
                step(folder.name) { await store.showFiles(in: folder.path) }
            }
        }
        return [step(workspaceRootName) { await store.loadWorkspaceDirectory(relPath: "") }]
            + breadcrumbSegments(store.workspaceListing.rel_path).map { folder in
                step(folder.name) { await store.loadWorkspaceDirectory(relPath: folder.relPath) }
            }
    }

    private var workspaceRootName: String {
        let root = store.workspaceListing.root
        if root.isEmpty {
            return store.selectedSession?.displayName ?? "工作区"
        }
        return URL(fileURLWithPath: root).lastPathComponent
    }

    private func breadcrumbSegments(_ relPath: String) -> [(name: String, relPath: String)] {
        let parts = relPath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        var acc: [String] = []
        return parts.map { part in
            acc.append(part)
            return (part, acc.joined(separator: "/"))
        }
    }

    private var filteredWorkspaceEntries: [DeckWorkspaceEntry] {
        let q = store.inspectorFilterText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let entries = store.filesElsewhere?.entries ?? store.workspaceListing.entries
        guard !q.isEmpty else { return entries }
        return entries.filter { $0.name.lowercased().contains(q) }
    }

    @ViewBuilder
    private func emptyState(
        icon: String,
        iconColor: Color? = nil,
        title: String,
        subtitle: String
    ) -> some View {
        VStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 24))
                .foregroundStyle(iconColor ?? palette.fgTertiary)
            Text(title)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(palette.fg)
            Text(subtitle)
                .font(.system(size: 11.5))
                .foregroundStyle(palette.fgTertiary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 260)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Flat Hover File Row

private struct DeckWorkspaceFileRow: View {
    let entry: DeckWorkspaceEntry
    let marked: Bool
    let showsSize: Bool
    let palette: DeckPalette
    let onOpen: () -> Void
    let onCite: () -> Void

    @State private var hovered = false

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onOpen) {
                HStack(spacing: 8) {
                    Image(systemName: entry.is_dir ? "folder.fill" : fileIconName(for: entry.name))
                        .font(.system(size: 12))
                        .foregroundStyle(entry.is_dir ? palette.accent : fileIconColor(for: entry.name))
                        .frame(width: 16)

                    Text(entry.name)
                        .font(.system(size: 12, weight: entry.is_dir ? .medium : .regular))
                        .foregroundStyle(palette.fg)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Spacer(minLength: 4)

                    if entry.is_dir {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9.5))
                            .foregroundStyle(palette.fgTertiary)
                    } else if showsSize {
                        Text(formatBytes(entry.size))
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(palette.fgTertiary)
                            .opacity(hovered ? 0 : 1)
                    }
                }
                // The whole row, not only its words.
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        // Over the size while hovered, not in its place: the button is taller than the row's text.
        .overlay(alignment: .trailing) {
            if hovered && !entry.is_dir {
                Button(action: onCite) {
                    Image(systemName: "at")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(palette.fgSecondary)
                        .frame(width: 22, height: 22)
                        .background(palette.pillBg, in: RoundedRectangle(cornerRadius: 5))
                }
                .buttonStyle(.plain)
                .deckHelp("引用此文件到输入框")
                .padding(.trailing, 9)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5.5)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(marked ? palette.accentSoft : hovered ? palette.hoverBg : Color.clear)
        )
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
    }

    private func fileIconName(for name: String) -> String {
        let ext = (name as NSString).pathExtension.lowercased()
        switch ext {
        case "swift", "rs", "ts", "tsx", "js", "jsx", "py": return "doc.text"
        case "json", "toml", "yaml", "yml": return "curlybraces"
        case "md", "txt": return "text.alignleft"
        default: return "doc"
        }
    }

    private func fileIconColor(for name: String) -> Color {
        let ext = (name as NSString).pathExtension.lowercased()
        switch ext {
        case "swift": return palette.amber
        case "rs": return palette.red
        case "ts", "tsx": return palette.accent
        case "py", "sh", "zsh": return palette.green
        default: return palette.fgSecondary
        }
    }

    private func formatBytes(_ bytes: UInt64) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        if bytes < 1024 * 1024 { return String(format: "%.1f KB", Double(bytes) / 1024.0) }
        return String(format: "%.1f MB", Double(bytes) / (1024.0 * 1024.0))
    }
}
