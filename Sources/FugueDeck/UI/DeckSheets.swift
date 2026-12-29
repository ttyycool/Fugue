import AppKit
import SwiftUI

public struct NewThreadSheet: View {
    @Bindable var store: DeckStore
    let palette: DeckPalette
    let targetHostID: String
    let existingSessionID: String?
    let initialPreset: DeckAgentPreset
    @Environment(\.dismiss) private var dismiss

    @State private var selectedHostID: String
    @State private var preset: DeckAgentPreset
    @State private var useAppServerMode: Bool = true
    @State private var selectedModel: String = ""
    @State private var selectedEffort: String = ""
    @State private var accessMode: DeckAccessMode = .workspaceWrite
    @State private var label: String = ""
    @State private var cwd: String = ""
    @State private var creating = false
    /// The folder typed is not usable on the host (checked before anything starts).
    @State private var folderProblem: (problem: DeckFolderProblem, path: String)?

    public init(
        store: DeckStore,
        palette: DeckPalette,
        targetHostID: String,
        existingSessionID: String?,
        initialPreset: DeckAgentPreset = .codex
    ) {
        self.store = store
        self.palette = palette
        self.targetHostID = targetHostID
        self.existingSessionID = existingSessionID
        self.initialPreset = initialPreset
        self._selectedHostID = State(initialValue: targetHostID)
        self._preset = State(initialValue: initialPreset)
    }

    private var selectedHostRuntime: DeckHostRuntime? {
        store.hosts.first(where: { $0.id == selectedHostID }) ?? store.selectedHost
    }

    private var matchingAppServerProvider: DeckAppServerProvider? {
        guard existingSessionID == nil, selectedHostRuntime?.config.isLocal == true else { return nil }
        switch preset {
        case .codex: return .codex
        case .trae: return .traex
        default: return nil
        }
    }

    private var matchingAppServerRuntime: DeckAppServerRuntime? {
        guard let provider = matchingAppServerProvider else { return nil }
        return store.appServerRuntimes.first(where: { $0.provider == provider && $0.isConnected })
    }

    private var shouldCreateViaAppServer: Bool {
        useAppServerMode && matchingAppServerRuntime != nil
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(existingSessionID == nil ? "新建 Agent 对话" : "在当前项目下新建线程")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(palette.fg)
                    Text("Fugue Agents 新建的所有对话将统一收纳在 Terminal「\(DeckStore.deckTerminalSessionLabel)」会话标签中")
                        .font(.system(size: 12))
                        .foregroundStyle(palette.fgSecondary)
                }
                Spacer()
                DeckIconButton(systemImage: "xmark", palette: palette, size: 28, iconSize: 11) {
                    dismiss()
                }
            }

            if existingSessionID == nil && store.hosts.count > 1 {
                VStack(alignment: .leading, spacing: 7) {
                    Text("目标主机")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(palette.fgSecondary)
                    HStack(spacing: 6) {
                        ForEach(store.hosts.filter(\.isConnected)) { host in
                            let active = selectedHostID == host.id
                            Button {
                                selectedHostID = host.id
                            } label: {
                                HStack(spacing: 6) {
                                    Circle()
                                        .fill(palette.green)
                                        .frame(width: 6, height: 6)
                                    Text(host.config.name)
                                        .font(.system(size: 12, weight: active ? .semibold : .medium))
                                        .foregroundStyle(active ? palette.fg : palette.fgSecondary)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(
                                    RoundedRectangle(cornerRadius: 8)
                                        .fill(active ? palette.selectedBg : palette.cardBg)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8)
                                        .stroke(active ? palette.borderStrong : palette.border, lineWidth: 1)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            // Agent Preset Grid
            VStack(alignment: .leading, spacing: 7) {
                Text("Coding Agent")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(palette.fgSecondary)

                LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                    ForEach(store.listedAgents) { item in
                        let active = preset == item
                        Button {
                            preset = item
                            syncDefaultModelSelection()
                        } label: {
                            HStack(spacing: 10) {
                                DeckAgentIconView(preset: item, style: .tile, size: 30, palette: palette)

                                VStack(alignment: .leading, spacing: 1) {
                                    Text(item.shortName)
                                        .font(.system(size: 12.5, weight: .semibold))
                                        .foregroundStyle(palette.fg)
                                    Text(item.defaultLabel)
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(palette.fgTertiary)
                                }
                                Spacer(minLength: 0)
                                if active {
                                    Image(systemName: "checkmark.circle.fill")
                                        .font(.system(size: 13))
                                        .foregroundStyle(palette.accent)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 9)
                            .background(
                                RoundedRectangle(cornerRadius: 10)
                                    .fill(active ? palette.selectedBg : palette.cardBg)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 10)
                                    .stroke(active ? palette.accent.opacity(0.7) : palette.border, lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            // Protocol Mode + Model / Access pickers when Codex / TRAE App-Server is available
            if let rt = matchingAppServerRuntime {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 4) {
                        modeChip(title: "结构化对话", active: useAppServerMode) {
                            useAppServerMode = true
                        }
                        modeChip(title: "原始终端", active: !useAppServerMode) {
                            useAppServerMode = false
                        }
                    }
                    .padding(3)
                    .background(palette.pillBg, in: RoundedRectangle(cornerRadius: 9))

                    if useAppServerMode {
                        HStack(spacing: 10) {
                            if !rt.models.isEmpty {
                                VStack(alignment: .leading, spacing: 5) {
                                    Text("模型")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(palette.fgSecondary)
                                    Menu {
                                        ForEach(rt.models.filter { !$0.hidden }) { m in
                                            Button(m.displayName) {
                                                selectedModel = m.model
                                                selectedEffort = m.defaultEffort ?? m.supportedEfforts.first?.effort ?? ""
                                            }
                                        }
                                    } label: {
                                        Label(resolvedModelObj(in: rt)?.displayName ?? "默认", systemImage: "cpu")
                                            .font(.system(size: 12, weight: .medium))
                                            .foregroundStyle(palette.fg)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                    .menuStyle(.borderlessButton)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 7.5)
                                    .frame(maxWidth: .infinity)
                                    .background(palette.cardBg, in: RoundedRectangle(cornerRadius: 8))
                                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(palette.borderStrong, lineWidth: 1))
                                }
                                .frame(maxWidth: .infinity)
                            }

                            VStack(alignment: .leading, spacing: 5) {
                                Text("权限模式")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(palette.fgSecondary)
                                Menu {
                                    ForEach(DeckAccessMode.allCases) { mode in
                                        Button("\(mode.label) (\(mode.shortLabel))") {
                                            accessMode = mode
                                        }
                                    }
                                } label: {
                                    Label(accessMode.shortLabel, systemImage: accessMode.sfSymbol)
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(palette.fg)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .menuStyle(.borderlessButton)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7.5)
                                .frame(maxWidth: .infinity)
                                .background(palette.cardBg, in: RoundedRectangle(cornerRadius: 8))
                                .overlay(RoundedRectangle(cornerRadius: 8).stroke(palette.borderStrong, lineWidth: 1))
                            }
                            .frame(maxWidth: .infinity)
                        }
                    }
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("对话标题（可选）")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(palette.fgSecondary)
                DeckTextField("例如：重构认证中间件与 Diff 面板", text: $label, palette: palette)
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("工作目录（可选）")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(palette.fgSecondary)
                    Spacer()
                    // The open conversation's folder only for a session on its host.
                    if !store.activeThreadCwd.isEmpty && cwd != store.activeThreadCwd && store.effectiveComposerHostID == selectedHostID {
                        Button("使用当前目录") {
                            cwd = store.activeThreadCwd
                        }
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.accent)
                        .buttonStyle(.plain)
                    }
                }

                HStack(spacing: 8) {
                    DeckTextField("~/repos/Fugue-server", text: $cwd, palette: palette, isMonospace: true)

                    // The host's own recent folders (a remote host's, never this Mac's).
                    let folders = store.newSessionFolders(hostID: selectedHostID)
                    if !folders.isEmpty {
                        Menu {
                            ForEach(folders, id: \.self) { folder in
                                Button(store.abbreviatedPath(folder, hostID: selectedHostID)) {
                                    cwd = store.abbreviatedPath(folder, hostID: selectedHostID)
                                }
                            }
                        } label: {
                            Image(systemName: "clock.arrow.circlepath")
                                .font(.system(size: 11.5))
                                .foregroundStyle(palette.fg)
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .deckHelp("\(store.hostDisplayName(selectedHostID)) 上最近的文件夹")
                    }

                    if selectedHostRuntime?.config.isLocal == true {
                        Button {
                            pickLocalDirectory()
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "folder")
                                    .font(.system(size: 11.5))
                                Text("浏览…")
                                    .font(.system(size: 12, weight: .medium))
                            }
                            .foregroundStyle(palette.fg)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 8.5)
                            .background(palette.cardBg, in: RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).stroke(palette.borderStrong, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if let folderProblem {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle")
                        .foregroundStyle(palette.amber)
                    Text(folderProblemText(folderProblem))
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.fgSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    if folderProblem.problem == .missing {
                        Button("创建并打开") {
                            creating = true
                            Task {
                                if case .failure(let error) = await store.makeFolder(hostID: selectedHostID, path: folderProblem.path) {
                                    store.showToast("无法创建：\(error.localizedDescription)")
                                    creating = false
                                    return
                                }
                                self.folderProblem = nil
                                await start(folderChecked: true)
                            }
                        }
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(palette.accent)
                        .buttonStyle(.plain)
                    }
                }
            }

            HStack(spacing: 10) {
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Text("取消")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(palette.fgSecondary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(palette.pillBg, in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(palette.border, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)

                Button {
                    creating = true
                    Task { await start(folderChecked: false) }
                } label: {
                    Text(creating ? "创建中…" : "开始对话")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(palette.primaryButtonFg)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .background(palette.primaryButtonBg, in: RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.defaultAction)
                .disabled(creating)
            }
            .padding(.top, 4)
        }
        .padding(22)
        .frame(width: 484)
        .background(palette.raisedBg)
        .onAppear {
            if cwd.isEmpty && !store.activeThreadCwd.isEmpty && store.effectiveComposerHostID == selectedHostID {
                cwd = store.activeThreadCwd
            }
            syncDefaultModelSelection()
        }
        .onChange(of: cwd) { _, _ in folderProblem = nil }
        .onChange(of: selectedHostID) { _, _ in folderProblem = nil }
    }

    private func folderProblemText(_ p: (problem: DeckFolderProblem, path: String)) -> String {
        let host = store.hostDisplayName(selectedHostID)
        let shown = store.abbreviatedPath(p.path, hostID: selectedHostID)
        switch p.problem {
        case .missing: return "\(shown) 在 \(host) 上不存在。可以创建它，或修改上面的路径。"
        case .notFolder: return "\(shown) 在 \(host) 上不是文件夹，请修改上面的路径。"
        case .unreadable: return "\(shown) 在 \(host) 上无法读取，请修改上面的路径。"
        }
    }

    /// Checks the folder on the host first (unless just made), then starts the conversation.
    private func start(folderChecked: Bool) async {
        if !folderChecked, !cwd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           case .problem(let problem, let path) = await store.checkFolder(hostID: selectedHostID, path: cwd) {
            folderProblem = (problem, path)
            creating = false
            return
        }
        if shouldCreateViaAppServer, let provider = matchingAppServerProvider {
            await store.createAppServerThread(
                provider: provider,
                cwd: cwd,
                model: selectedModel.isEmpty ? nil : selectedModel,
                effort: selectedEffort.isEmpty ? nil : selectedEffort,
                accessMode: accessMode,
                title: label
            )
        } else {
            await store.createThread(
                hostID: selectedHostID,
                agent: preset,
                sessionLabel: label,
                cwd: cwd,
                inExistingSessionID: existingSessionID
            )
        }
        dismiss()
    }

    @ViewBuilder
    private func modeChip(title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11.5, weight: active ? .semibold : .medium))
                .foregroundStyle(active ? palette.fg : palette.fgSecondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 7)
                        .fill(active ? palette.cardBg : Color.clear)
                )
        }
        .buttonStyle(.plain)
    }

    private func resolvedModelObj(in rt: DeckAppServerRuntime) -> DeckAppServerModel? {
        if !selectedModel.isEmpty {
            return rt.models.first(where: { $0.model == selectedModel || $0.id == selectedModel }) ?? rt.models.first(where: { !$0.hidden })
        }
        return rt.models.first(where: { !$0.hidden })
    }

    private func syncDefaultModelSelection() {
        if let rt = matchingAppServerRuntime, let first = rt.models.first(where: { !$0.hidden }) {
            selectedModel = first.model
            selectedEffort = first.defaultEffort ?? first.supportedEfforts.first?.effort ?? ""
        } else {
            selectedModel = ""
            selectedEffort = ""
        }
    }

    private func pickLocalDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "选择项目目录"
        if !cwd.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: (cwd as NSString).expandingTildeInPath)
        }
        if panel.runModal() == .OK, let url = panel.url {
            cwd = url.path
        }
    }
}

/// Add Remote Host, or Edit Host… for a host this Mac's fugue-server keeps (`editing`): saved
/// there, so the Terminal app and the `fugue` CLI see the same host.
public struct AddRemoteHostSheet: View {
    @Bindable var store: DeckStore
    let palette: DeckPalette
    let editing: DeckHostConfig?
    @Environment(\.dismiss) private var dismiss

    @State private var name: String
    @State private var url: String
    @State private var token: String
    @State private var error: String?
    @State private var connecting = false

    public init(store: DeckStore, palette: DeckPalette, editing: DeckHostConfig? = nil) {
        self.store = store
        self.palette = palette
        self.editing = editing
        _name = State(initialValue: editing?.name ?? "")
        _url = State(initialValue: editing?.url ?? "")
        _token = State(initialValue: editing?.token ?? "")
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(editing == nil ? "连接远端 Fugue Server" : "编辑主机")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(palette.fg)
                    Text("支持 HTTP/WebSocket 直连、Relay 配对链接、ssh://user@host 与 Socket 路径")
                        .font(.system(size: 12))
                        .foregroundStyle(palette.fgSecondary)
                }
                Spacer()
                DeckIconButton(systemImage: "xmark", palette: palette, size: 28, iconSize: 11) {
                    dismiss()
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("服务器地址或配对链接")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(palette.fgSecondary)
                DeckTextField("http://192.0.2.22:17777、Relay 链接或 ssh://me@host", text: $url, palette: palette, isMonospace: true)
                    .onChange(of: url) { _, newVal in
                        if newVal.contains("token="), let norm = normalizeDeckServerURL(newVal, manualToken: "") {
                            url = norm.baseURL
                            token = norm.token
                        }
                    }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("访问令牌 (Token)")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(palette.fgSecondary)
                DeckTextField("可留空或由配对链接自动提取", text: $token, palette: palette, isMonospace: true)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("主机备注名（可选）")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(palette.fgSecondary)
                DeckTextField("例如：Devbox Linux", text: $name, palette: palette)
            }

            if let error {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                    Text(error)
                        .font(.system(size: 12))
                }
                .foregroundStyle(palette.red)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.red.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
            }

            HStack(spacing: 10) {
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Text("取消")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(palette.fgSecondary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(palette.pillBg, in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(palette.border, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)

                Button {
                    connecting = true
                    error = nil
                    Task {
                        let failure = if let editing {
                            await store.updateRemoteHost(id: editing.id, name: name, rawURL: url, token: token)
                        } else {
                            await store.addRemoteHost(name: name, rawURL: url, token: token)
                        }
                        if let err = failure {
                            error = err
                            connecting = false
                        } else {
                            dismiss()
                        }
                    }
                } label: {
                    Text(connecting ? (editing == nil ? "连接中…" : "保存中…") : (editing == nil ? "连接" : "保存"))
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(palette.primaryButtonFg)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .background(palette.primaryButtonBg, in: RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.defaultAction)
                .disabled(connecting || url.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(.top, 4)
        }
        .padding(22)
        .frame(width: 472)
        .background(palette.raisedBg)
    }
}
