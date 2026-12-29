import AppKit
import SwiftUI

/// The headline over the centred composer of a new tab, as in t3code's draft hero: "要在
/// ⟨folder ▾⟩ 里做些什么？". The folder is a menu of recent folders on the tab's host (only that
/// host's), plus a folder chooser on this Mac or a path input for a remote host. The agent and model are chosen in the composer, and the first message starts
/// the agent there; until then nothing runs.
struct DeckDraftHeroHeadline: View {
    @Bindable var store: DeckStore
    /// The host and folder the draft starts its agent in (`DeckStore.draftHero`).
    let hostID: String
    let cwd: String
    let palette: DeckPalette

    private var isLocal: Bool {
        store.hosts.first(where: { $0.id == hostID })?.config.isLocal ?? true
    }

    private var hostName: String? {
        guard !isLocal else { return nil }
        return store.hosts.first(where: { $0.id == hostID })?.config.name
    }

    private var folderName: String {
        // `~` is the host's home: a remote host's, not this Mac's.
        let path = store.resolveTypedPath(cwd, hostID: hostID)
        let name = (path as NSString).lastPathComponent
        return name.isEmpty || path == "/" ? cwd : name
    }

    var body: some View {
        VStack(spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("要在")
                folderMenu
                Text("里做些什么？")
            }
            .font(.system(size: 26, weight: .regular))
            .tracking(-0.3)
            .foregroundStyle(palette.fg)
            .lineLimit(1)

            // The folder's path is under the composer already; a remote tab says where it runs.
            if let hostName {
                Label(hostName, systemImage: "globe")
                    .font(.system(size: 12))
                    .foregroundStyle(palette.fgTertiary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity)
        // A remote host's own recent folders, asked of its server.
        .task(id: hostID) { await store.refreshHostFolders(hostID: hostID) }
    }

    private var folderMenu: some View {
        Menu {
            // Only this host's folders: a remote host's never include this Mac's.
            let current = store.resolveTypedPath(cwd, hostID: hostID)
            let folders = store.newSessionFolders(hostID: hostID).filter { $0 != current }
            if !folders.isEmpty {
                Section("最近的文件夹") {
                    ForEach(folders, id: \.self) { folder in
                        Button(store.abbreviatedPath(folder, hostID: hostID)) {
                            store.updateDraftCwd(folder)
                        }
                    }
                }
                Divider()
            }
            Button(isLocal ? "选择文件夹…" : "输入路径…") { chooseFolder() }
        } label: {
            // One Text: a menu's label lays an Image out before its text, whatever the order.
            (Text(folderName).font(.system(size: 26, weight: .medium)).foregroundColor(palette.fg)
                + Text(" ")
                + Text(Image(systemName: "chevron.down")).font(.system(size: 14, weight: .semibold)).foregroundColor(palette.fgTertiary))
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("工作文件夹：\(folderName)")
    }

    private func chooseFolder() {
        if isLocal {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.allowsMultipleSelection = false
            panel.prompt = "选择工作目录"
            panel.directoryURL = URL(fileURLWithPath: (cwd as NSString).expandingTildeInPath)
            if panel.runModal() == .OK, let url = panel.url {
                store.updateDraftCwd(url.path)
            }
            return
        }
        // Deck's path input for the host, completing its folders as you type.
        store.openPathInput(hostID: hostID)
    }
}
