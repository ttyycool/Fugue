import Foundation

// The Files tab away from the conversation's own folder: any folder of the machine the
// conversation runs on, for looking at what an agent wrote elsewhere. It is where the tab looks and
// nothing more: the conversation keeps its folder, and what its agent may read does not change.
//
// This Mac's folders are listed by Deck itself. A remote host's are listed by its server with
// `fs.dir_info` and `fs.list_dirs`, which the folder sheets use too, so a path there is always
// that machine's, never one of the same name here.

/// The folder the Files tab shows instead of the conversation's own. Kept for each conversation,
/// as its preview is (`DeckStore.previewsByThread`), until Deck quits.
public struct DeckFilesElsewhere: Equatable {
    /// Absolute, on the conversation's machine.
    public var folder: String
    /// Folders first; `rel_path` is the whole path.
    public internal(set) var entries: [DeckWorkspaceEntry] = []
    /// How many there are, when that is known and more than `entries`.
    public internal(set) var total: Int?
    public internal(set) var isCutShort = false
    /// The file a pasted path named, or the folder just left: marked in the list.
    public internal(set) var marked: String?
    public internal(set) var problem: String?
    public internal(set) var isReading = true
    /// The filter `entries` were read with: all of a folder is not kept when it is cut short.
    var filter = ""
    /// The latest reading asked for; an earlier one that ends later is dropped.
    var reading = 0
}

/// Paths of either kind of machine, `/a/b` and `D:\a\b`.
enum DeckFolderPath {
    private static func separator(_ path: String) -> Character {
        DeckRemotePath.isWindowsDrivePath(path) && path.contains("\\") ? "\\" : "/"
    }

    /// Without a `/` at its end, unless it is the top.
    static func trimmed(_ path: String) -> String {
        var path = path
        while path.count > 1, let last = path.last, last == "/" || last == "\\" && DeckRemotePath.isWindowsDrivePath(path),
              !(DeckRemotePath.isWindowsDrivePath(path) && path.count == 3) { path.removeLast() }
        return path
    }

    /// Nil at the top (`/`, `D:\`).
    static func parent(of folder: String) -> String? {
        let path = trimmed(folder)
        guard let cut = path.lastIndex(where: { $0 == "/" || $0 == "\\" && DeckRemotePath.isWindowsDrivePath(path) }) else { return nil }
        if path.index(after: cut) == path.endIndex { return nil }
        let above = String(path[..<cut])
        if above.isEmpty { return "/" }
        return DeckRemotePath.isWindowsDrivePath(path) && above.count == 2 ? above + String(separator(path)) : above
    }

    static func join(_ folder: String, _ name: String) -> String {
        guard let last = folder.last else { return name }
        return last == "/" || last == "\\" ? folder + name : folder + String(separator(folder)) + name
    }

    /// The folders down to `path`, each with its name; the home folder is `~`, and nothing above it
    /// is listed.
    static func trail(_ path: String, home: String?) -> [(name: String, path: String)] {
        var trail: [(String, String)] = []
        var at: String? = trimmed(path)
        while let folder = at {
            if folder == home {
                trail.insert(("~", folder), at: 0)
                break
            }
            let above = parent(of: folder)
            trail.insert((above == nil ? folder : DeckRemotePath.name(of: folder), folder), at: 0)
            at = above
        }
        return trail
    }

    /// A pasted path without the quotes or the `file:` it was copied with.
    static func cleaned(_ typed: String) -> String {
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.lowercased().hasPrefix("file://"), let url = URL(string: text) { return DeckRemotePath.filePath(url) }
        for quote in ["\"", "'", "`"] where text.count > 2 && text.hasPrefix(quote) && text.hasSuffix(quote) {
            return String(text.dropFirst().dropLast())
        }
        return text
    }
}

/// Reads folders of the machine a conversation runs on.
enum DeckFolderReader {
    case thisMac
    case host(DeckServerClient)

    struct Listing: Equatable, Sendable {
        var entries: [DeckWorkspaceEntry] = []
        var total: Int?
        var isCutShort = false
        var problem: String?
    }

    enum Place: Equatable, Sendable {
        case folder(String)
        case file(String, in: String)
        case nowhere(String)
    }

    /// The most entries shown at once.
    static let limit = 2_000

    /// What `path` names: absolute or under `~`.
    func place(_ path: String) async -> Place {
        guard DeckRemotePath.isAbsolute(path) || path == "~" || path.hasPrefix("~/") else {
            return .nowhere("请输入完整路径，以 / 或 ~ 开头。")
        }
        switch self {
        case .thisMac:
            return await Task.detached(priority: .userInitiated) { Self.placeOnThisMac(path) }.value
        case .host(let client):
            do {
                let info = try await client.dirInfo(path: path)
                guard info.exists else { return .nowhere("那台机器上没有：\(info.path)") }
                if info.is_dir { return .folder(info.path) }
                guard let folder = DeckFolderPath.parent(of: info.path) else { return .nowhere("那台机器上没有：\(info.path)") }
                return .file(info.path, in: folder)
            } catch {
                return .nowhere("读取失败：\(error.localizedDescription)")
            }
        }
    }

    private static func placeOnThisMac(_ path: String) -> Place {
        guard case .there(let found) = DeckPathPlace.of(path, cwd: "") else {
            return .nowhere("找不到：\((path as NSString).expandingTildeInPath)")
        }
        let whole = URL(fileURLWithPath: found.path).standardizedFileURL.path
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: whole, isDirectory: &isFolder) else { return .nowhere("找不到：\(whole)") }
        return isFolder.boolValue ? .folder(whole) : .file(whole, in: (whole as NSString).deletingLastPathComponent)
    }

    /// What is in `folder` with `filter` in its name, `marked` among it however many there are.
    func list(_ folder: String, filter: String, marked: String?) async -> Listing {
        switch self {
        case .thisMac:
            return await Task.detached(priority: .userInitiated) { Self.listOnThisMac(folder, filter: filter, marked: marked) }.value
        case .host(let client):
            do {
                return try await Self.list(folder, filter: filter, marked: marked, on: client)
            } catch {
                return Listing(problem: "读取失败：\(error.localizedDescription)")
            }
        }
    }

    static func listOnThisMac(_ folder: String, filter: String, marked: String?, limit: Int = limit) -> Listing {
        let found: [URL]
        do {
            found = try FileManager.default.contentsOfDirectory(
                at: URL(fileURLWithPath: folder, isDirectory: true),
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]
            )
        } catch {
            return Listing(problem: problem(error, folder: folder))
        }
        let wanted = filter.lowercased()
        var all: [(name: String, isFolder: Bool)] = []
        for url in found {
            let name = url.lastPathComponent
            guard name != ".DS_Store", wanted.isEmpty || name.lowercased().contains(wanted) else { continue }
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            var isFolder = values?.isDirectory ?? false
            if values?.isSymbolicLink == true {
                var leadsToFolder: ObjCBool = false
                isFolder = FileManager.default.fileExists(atPath: url.path, isDirectory: &leadsToFolder) && leadsToFolder.boolValue
            }
            all.append((name, isFolder))
        }
        all.sort {
            $0.isFolder != $1.isFolder ? $0.isFolder : $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        var shown = Array(all.prefix(limit))
        if let marked, let at = all.firstIndex(where: { DeckFolderPath.join(folder, $0.name) == marked }), at >= limit {
            shown.append(all[at])
        }
        let entries = shown.map { name, isFolder in
            let path = DeckFolderPath.join(folder, name)
            var st = stat()
            let size = !isFolder && stat(path, &st) == 0 ? UInt64(max(0, st.st_size)) : 0
            return DeckWorkspaceEntry(name: name, rel_path: path, is_dir: isFolder, size: size)
        }
        return Listing(entries: entries, total: all.count, isCutShort: all.count > shown.count)
    }

    private static func problem(_ error: Error, folder: String) -> String {
        let shown = (folder as NSString).abbreviatingWithTildeInPath
        let underlying = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError
        switch (error as? CocoaError)?.code {
        case .fileReadNoSuchFile:
            return "文件夹不存在：\(shown)"
        case .fileReadNoPermission:
            // EPERM is macOS keeping a folder of the user's from the app; EACCES the folder's own mode.
            return underlying?.code == Int(EPERM)
                ? "macOS 没有允许 Fugue Agents 读取 \(shown)。可以在「系统设置 › 隐私与安全性 › 文件与文件夹」里允许。"
                : "没有读取 \(shown) 的权限。"
        default:
            return "读取 \(shown) 失败：\(error.localizedDescription)"
        }
    }

    /// The server lists names only, up to 500 of each kind that start with what it is asked for, and
    /// hidden ones only when that starts with a dot.
    private static func list(_ folder: String, filter: String, marked: String?, on client: DeckServerClient) async throws -> Listing {
        struct Reply: Decodable {
            var dirs: [String]
            var files: [String]?
            var truncated: Bool
        }
        func ask(_ prefix: String) async throws -> Reply {
            let data = try await client.rpcRaw(method: "fs.list_dirs", params: ["path": folder, "prefix": prefix, "limit": 500, "files": true])
            return try JSONDecoder().decode(Reply.self, from: data)
        }
        var reply = try await ask("")
        if !filter.isEmpty {
            // Names that start with the filter, hidden ones too, beside those that have it further on.
            let named = try await ask(filter)
            reply.dirs = named.dirs + reply.dirs.filter { !named.dirs.contains($0) }
            reply.files = (named.files ?? []) + (reply.files ?? []).filter { named.files?.contains($0) != true }
            reply.truncated = named.truncated
        }
        func entries(_ names: [String], _ isFolder: Bool) -> [DeckWorkspaceEntry] {
            names.map { DeckWorkspaceEntry(name: $0, rel_path: DeckFolderPath.join(folder, $0), is_dir: isFolder, size: 0) }
        }
        var all = entries(reply.dirs, true) + entries(reply.files ?? [], false)
        if filter.isEmpty, let marked, !all.contains(where: { $0.rel_path == marked }), let info = try? await client.dirInfo(path: marked), info.exists {
            all.insert(DeckWorkspaceEntry(name: DeckRemotePath.name(of: marked), rel_path: marked, is_dir: info.is_dir, size: 0), at: info.is_dir ? 0 : all.count)
        }
        return Listing(entries: all, total: nil, isCutShort: reply.truncated)
    }
}

extension DeckStore {
    /// The folder the Files tab shows for the conversation on screen, when not its own.
    public var filesElsewhere: DeckFilesElsewhere? { filesElsewhereByThread[previewOwnerKey] }

    /// Reads the folders of the machine the conversation on screen runs on. Nil where the Files tab
    /// stays in the conversation's folder: a host that is not connected, or whose server cannot
    /// list folders, and a session of this Mac's server that itself runs on another machine.
    private var folderReader: DeckFolderReader? {
        guard !isDemoShowcase, hasActiveThread else { return nil }
        if linksNameFilesOfThisMac { return .thisMac }
        guard !activeThreadIsLocal, supportsFolderRPCs(hostID: selectedHostID), let client = connectedClient(hostID: selectedHostID) else { return nil }
        return .host(client)
    }

    public var filesCanGoElsewhere: Bool { folderReader != nil }

    /// The Files tab's folder: the one elsewhere, or where it is in the conversation's own.
    public var filesFolder: String {
        if let elsewhere = filesElsewhere { return elsewhere.folder }
        let relative = workspaceListing.rel_path
        return relative.isEmpty ? projectFolder : DeckFolderPath.join(projectFolder, relative)
    }

    private var projectFolder: String { DeckFolderPath.trimmed(activeThreadCwd) }

    /// The home folder of the machine whose files show.
    var filesHome: String? { linksNameFilesOfThisMac ? NSHomeDirectory() : homeDirectory(forHost: selectedHostID) }

    /// Goes to `typed`, a whole path: a folder, or a file, which is marked in the folder it is in.
    /// Returns why it cannot, and then the tab stays where it is.
    public func openFiles(at typed: String) async -> String? {
        guard let reader = folderReader else { return "这个对话不能查看别的文件夹。" }
        let owner = previewOwnerKey
        let place = await reader.place(DeckFolderPath.cleaned(typed))
        guard previewOwnerKey == owner else { return nil }
        switch place {
        case .nowhere(let problem): return problem
        case .folder(let folder): await showFiles(in: folder)
        case .file(let file, let folder): await showFiles(in: folder, marking: file)
        }
        return nil
    }

    /// Shows `folder` (absolute). The conversation's own folder is shown as that, unless something
    /// in it is to be marked.
    public func showFiles(in folder: String, marking marked: String? = nil) async {
        inspectorFilterText = ""
        if marked == nil, folder == projectFolder { return await showProjectFiles() }
        let last = filesElsewhere?.reading ?? 0
        filesElsewhereByThread[previewOwnerKey] = DeckFilesElsewhere(folder: folder, marked: marked, reading: last)
        await readFilesElsewhere()
    }

    /// 回到项目目录.
    public func showProjectFiles() async {
        filesElsewhereByThread.removeValue(forKey: previewOwnerKey)
        inspectorFilterText = ""
        await loadWorkspaceDirectory(relPath: "")
    }

    /// The folder above, with the one left marked; above the conversation's folder too.
    public func openFilesParent() async {
        if filesElsewhere == nil, !workspaceListing.rel_path.isEmpty { return await navigateWorkspaceUp() }
        let folder = filesFolder
        guard let parent = DeckFolderPath.parent(of: folder) else { return }
        await showFiles(in: parent, marking: folder)
    }

    public var filesHaveParent: Bool {
        if filesElsewhere == nil, !workspaceListing.rel_path.isEmpty { return true }
        return filesCanGoElsewhere && DeckFolderPath.parent(of: filesFolder) != nil
    }

    /// The filter was typed in: where what is listed is not all there is, the folder is read for it.
    public func filterFilesElsewhere() async {
        // A remote host's server leaves hidden files out until asked for a name with a dot.
        let asksForHidden = !linksNameFilesOfThisMac && inspectorFilterText.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(".")
        guard let shown = filesElsewhere, shown.isCutShort || !shown.filter.isEmpty || shown.isReading || asksForHidden else { return }
        await readFilesElsewhere()
    }

    /// 刷新.
    public func reloadFiles() async {
        if filesElsewhere != nil { await readFilesElsewhere() } else { await loadWorkspaceDirectory(relPath: workspaceListing.rel_path) }
    }

    /// Reads the folder elsewhere again.
    public func readFilesElsewhere() async {
        let owner = previewOwnerKey
        guard var shown = filesElsewhereByThread[owner] else { return }
        guard let reader = folderReader else {
            shown.isReading = false
            shown.problem = "未连接到这个对话所在的机器。"
            filesElsewhereByThread[owner] = shown
            return
        }
        shown.reading += 1
        shown.isReading = true
        shown.filter = inspectorFilterText.trimmingCharacters(in: .whitespacesAndNewlines)
        filesElsewhereByThread[owner] = shown
        let listing = await reader.list(shown.folder, filter: shown.filter, marked: shown.marked)
        guard var now = filesElsewhereByThread[owner], now.reading == shown.reading, now.folder == shown.folder else { return }
        now.entries = listing.entries
        now.total = listing.total
        now.isCutShort = listing.isCutShort
        now.problem = listing.problem
        now.isReading = false
        filesElsewhereByThread[owner] = now
    }
}
