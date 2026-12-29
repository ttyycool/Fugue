import SwiftUI

/// The folder flow's sheet (`DeckStore.folderSheet`): the missing-folder prompt or the path input.
struct DeckFolderSheetView: View {
    @Bindable var store: DeckStore
    let sheet: DeckFolderSheet
    let palette: DeckPalette

    var body: some View {
        switch sheet {
        case .problem(let prompt):
            DeckFolderProblemView(store: store, prompt: prompt, palette: palette)
        case .pathInput(let request):
            DeckPathInputView(store: store, request: request, palette: palette)
        }
    }
}

/// "‹path› 在 ‹host› 上不存在": 创建并打开 (makes it, then goes on with what was held back) and
/// 修改路径. A path that exists but is no usable folder offers only 修改路径.
private struct DeckFolderProblemView: View {
    @Bindable var store: DeckStore
    let prompt: DeckFolderPrompt
    let palette: DeckPalette
    @State private var creating = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: prompt.problem == .missing ? "folder.badge.questionmark" : "exclamationmark.triangle")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(palette.amber)
                Text(prompt.title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(palette.fg)
            }
            Text(prompt.shownPath)
                .font(.system(size: 12.5, design: .monospaced))
                .foregroundStyle(palette.fg)
                .textSelection(.enabled)
                .lineLimit(3)
                .truncationMode(.middle)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.cardBg, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(palette.border, lineWidth: 1))
            Text(prompt.message)
                .font(.system(size: 12))
                .foregroundStyle(palette.fgSecondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 10) {
                Spacer()
                DeckSheetButton(title: "取消", palette: palette, style: .plain) { store.cancelFolderSheet() }
                    .keyboardShortcut(.cancelAction)
                if prompt.problem == .missing {
                    DeckSheetButton(title: "修改路径", palette: palette, style: .plain) { store.editFolderPath() }
                    DeckSheetButton(title: creating ? "创建中…" : "创建并打开", palette: palette, style: .primary) {
                        creating = true
                        Task { await store.createFolderAndContinue() }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(creating)
                } else {
                    DeckSheetButton(title: "修改路径", palette: palette, style: .primary) { store.editFolderPath() }
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20)
        .frame(width: 440)
        .background(palette.raisedBg)
    }
}

/// "输入路径…" for a host: a path there (`~` is that host's home), with its sub-folders offered
/// as you type (Tab or ↑↓ to take one, Return to confirm, Esc to cancel) and the host's recent
/// folders while nothing matches.
private struct DeckPathInputView: View {
    @Bindable var store: DeckStore
    let request: DeckPathInputRequest
    let palette: DeckPalette
    @State private var text: String
    @State private var completions: [String] = []
    @State private var highlighted: Int?
    @FocusState private var focused: Bool

    init(store: DeckStore, request: DeckPathInputRequest, palette: DeckPalette) {
        self.store = store
        self.request = request
        self.palette = palette
        self._text = State(initialValue: request.initialText)
    }

    /// Sub-folders of what is typed, else the host's recent folders containing it.
    private var suggestions: [String] {
        if !completions.isEmpty { return completions }
        let typed = text.trimmingCharacters(in: .whitespaces)
        let recent = store.newSessionFolders(hostID: request.hostID, limit: 20)
            .map { store.abbreviatedPath($0, hostID: request.hostID) }
        let filtered = typed.isEmpty || typed == "~/" ? recent : recent.filter { $0.localizedCaseInsensitiveContains(typed) && $0 != typed }
        return Array(filtered.prefix(8))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("打开文件夹")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(palette.fg)
                Label(request.hostName, systemImage: store.hostIsLocal(request.hostID) ? "laptopcomputer" : "globe")
                    .font(.system(size: 12))
                    .foregroundStyle(palette.fgSecondary)
            }

            TextField("~/workspace/project", text: $text)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5, design: .monospaced))
                .foregroundStyle(palette.fg)
                .focused($focused)
                .padding(.horizontal, 11)
                .padding(.vertical, 8.5)
                .background(palette.cardBg, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(focused ? palette.accent : palette.borderStrong, lineWidth: focused ? 1.5 : 1))
                .onSubmit { confirm() }
                .onKeyPress(.tab) {
                    takeSuggestion(highlighted ?? 0)
                    return .handled
                }
                .onKeyPress(.downArrow) {
                    let count = suggestions.count
                    guard count > 0 else { return .ignored }
                    highlighted = min((highlighted ?? -1) + 1, count - 1)
                    return .handled
                }
                .onKeyPress(.upArrow) {
                    guard let h = highlighted else { return .ignored }
                    highlighted = h > 0 ? h - 1 : nil
                    return .handled
                }
                .onExitCommand { store.cancelFolderSheet() }
                .accessibilityLabel("\(request.hostName) 上的路径")

            if !suggestions.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(suggestions.enumerated()), id: \.element) { index, item in
                        Button {
                            takeSuggestion(index)
                        } label: {
                            HStack(spacing: 7) {
                                Image(systemName: "folder")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(palette.fgTertiary)
                                Text(item)
                                    .font(.system(size: 12, design: .monospaced))
                                    .foregroundStyle(palette.fg)
                                    .lineLimit(1)
                                    .truncationMode(.head)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(highlighted == index ? palette.selectedBg : Color.clear, in: RoundedRectangle(cornerRadius: 6))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(4)
                .background(palette.cardBg, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(palette.border, lineWidth: 1))
            }

            Text(completions.isEmpty && store.hostIsLocal(request.hostID) == false && !store.supportsFolderRPCs(hostID: request.hostID)
                 ? "这台主机的 fugue-server 较旧，不能补全文件夹；路径照原样使用。"
                 : "Tab 补全，Return 确定，Esc 取消。~ 是 \(request.hostName) 上的主目录。")
                .font(.system(size: 11))
                .foregroundStyle(palette.fgTertiary)

            HStack(spacing: 10) {
                Spacer()
                DeckSheetButton(title: "取消", palette: palette, style: .plain) { store.cancelFolderSheet() }
                    .keyboardShortcut(.cancelAction)
                DeckSheetButton(title: "确定", palette: palette, style: .primary) { confirm() }
                    .disabled(text.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 480)
        .background(palette.raisedBg)
        .onAppear { focused = true }
        // Asked again as the text changes, a moment after the last key.
        .task(id: text) {
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled else { return }
            let found = await store.folderCompletions(hostID: request.hostID, typed: text)
            guard !Task.isCancelled else { return }
            completions = found.filter { $0 != text }
            highlighted = nil
        }
    }

    private func takeSuggestion(_ index: Int) {
        let list = suggestions
        guard list.indices.contains(index) else { return }
        let picked = list[index]
        // A sub-folder keeps completing; a recent folder is a whole path.
        text = picked
        highlighted = nil
        focused = true
    }

    private func confirm() {
        if let h = highlighted, suggestions.indices.contains(h) {
            text = suggestions[h]
            highlighted = nil
        }
        store.confirmPathInput(text)
    }
}

/// A button of the folder sheets, as the New Session sheet draws its own.
private struct DeckSheetButton: View {
    enum Style { case plain, primary }
    let title: String
    let palette: DeckPalette
    let style: Style
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12.5, weight: style == .primary ? .semibold : .medium))
                .foregroundStyle(style == .primary ? palette.primaryButtonFg : palette.fgSecondary)
                .padding(.horizontal, style == .primary ? 16 : 14)
                .padding(.vertical, 8)
                .background(style == .primary ? palette.primaryButtonBg : palette.pillBg, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(style == .primary ? Color.clear : palette.border, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }
}
