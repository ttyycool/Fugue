import AppKit
import Foundation

// The folder a new session starts in is a folder of the host it runs on: the folders Deck offers
// are that host's, `~` is that host's home, and the folder is checked on that host before
// anything starts there. A remote host answers through its fugue-server's `fs.*` requests
// (feature `fs.dirs`); an older server starts as before, and Deck says so when the session
// opened somewhere else than asked.

extension DeckServerFeatureName {
    /// `fs.dir_info`, `fs.list_dirs`, `fs.recent_dirs`, `fs.make_dir`, and `require_cwd` on
    /// `session.create`, `window.new`, `block.split` and `agent.launch`.
    public static let fsDirs = "fs.dirs"
}

/// `fs.dir_info`: a folder on the server's machine, its path absolute there.
public struct DeckDirInfo: Decodable, Equatable, Sendable {
    public var path: String
    public var exists: Bool
    public var is_dir: Bool
    public var readable: Bool
}

/// A server machine's home (`server.info`): `~` there.
public struct DeckHostHome: Equatable, Sendable {
    public var home: String
    /// The home with links resolved, when it differs (a shell reports that one).
    public var canonical: String?
}

extension DeckServerClient {
    public func dirInfo(path: String) async throws -> DeckDirInfo {
        try JSONDecoder().decode(DeckDirInfo.self, from: await rpcRaw(method: "fs.dir_info", params: ["path": path]))
    }

    /// The names of the folders in `path` starting with `prefix`, for completion.
    public func listDirs(path: String, prefix: String, limit: Int = 50) async throws -> [String] {
        let data = try await rpcRaw(method: "fs.list_dirs", params: ["path": path, "prefix": prefix, "limit": limit])
        let obj = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        return (obj["dirs"] as? [String]) ?? []
    }

    /// The server machine's recent working folders, newest first.
    public func recentDirs(limit: Int = 20) async throws -> [String] {
        let data = try await rpcRaw(method: "fs.recent_dirs", params: ["limit": limit])
        let obj = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        return ((obj["dirs"] as? [[String: Any]]) ?? []).compactMap { $0["path"] as? String }
    }

    public func makeDir(path: String) async throws -> DeckDirInfo {
        try JSONDecoder().decode(DeckDirInfo.self, from: await rpcRaw(method: "fs.make_dir", params: ["path": path]))
    }

    /// The server machine's home, when its `server.info` says.
    public func fetchHome() async -> DeckHostHome? {
        guard let data = try? await rpcRaw(method: "server.info"),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let home = obj["home_dir"] as? String, !home.isEmpty else { return nil }
        let canonical = (obj["canonical_home_dir"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return DeckHostHome(home: home, canonical: canonical)
    }
}

/// Paths typed for, and shown from, one host, against that host's home (not this Mac's).
public enum DeckHostPath {
    /// `typed` with `~` as `home`; as typed when the home is not known (the host's server
    /// expands it). Spaces around and a trailing `/` dropped.
    public static func resolve(_ typed: String, home: String?) -> String {
        let t = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return t }
        var out = t
        if let home, !home.isEmpty {
            if t == "~" {
                out = home
            } else if t.hasPrefix("~/") {
                out = trimmed(home) + "/" + t.dropFirst(2)
            }
        }
        return trimmed(out)
    }

    /// Without a trailing slash (but `/` itself).
    public static func trimmed(_ path: String) -> String {
        var p = path
        while p.count > 1, p.hasSuffix("/") { p.removeLast() }
        return p
    }

    /// `path` with the host's home shown as `~`.
    public static func abbreviate(_ path: String, home: String?) -> String {
        guard let home, !home.isEmpty else { return path }
        let h = trimmed(home)
        if path == h { return "~" }
        if path.hasPrefix(h + "/") { return "~" + path.dropFirst(h.count) }
        return path
    }

    /// What to complete in `typed`: the folder to list (up to and with its last `/`) and the
    /// start of the name after it. Nil when nothing names a folder yet.
    public static func completionQuery(_ typed: String) -> (folder: String, prefix: String)? {
        let t = typed.trimmingCharacters(in: .whitespaces)
        if t == "~" { return ("~/", "") }
        guard let slash = t.lastIndex(of: "/") else { return nil }
        return (String(t[...slash]), String(t[t.index(after: slash)...]))
    }

    /// Whether a session asked to start in `requested` reports `reported` because the folder was
    /// not there (an older server starts in its home then). With the home known, only a start in
    /// the home (or its resolved form) counts, so a folder reached through a link is not taken
    /// for a missing one.
    public static func startedElsewhere(requested: String, reported: String, home: DeckHostHome?) -> Bool {
        let req = trimmed(requested.trimmingCharacters(in: .whitespaces))
        let rep = trimmed(reported.trimmingCharacters(in: .whitespaces))
        guard !req.isEmpty, !rep.isEmpty, req != rep, req != "~" else { return false }
        if let home {
            let homes = [home.home, home.canonical].compactMap { $0 }.map(trimmed)
            return homes.contains(rep) && !homes.contains(req)
        }
        return !rep.hasPrefix(req + "/")
    }
}

/// Why a folder cannot be started in.
public enum DeckFolderProblem: String, Equatable, Sendable {
    case missing
    case notFolder
    case unreadable

    /// A server's refusal of `require_cwd` (`cwd_missing: /path`), with the path.
    public static func refusal(_ error: Error) -> (DeckFolderProblem, String)? {
        let message = (error as NSError).localizedDescription
        let kinds: [(String, DeckFolderProblem)] = [("cwd_missing: ", .missing), ("cwd_not_dir: ", .notFolder), ("cwd_unreadable: ", .unreadable)]
        for (prefix, kind) in kinds {
            if let range = message.range(of: prefix) {
                return (kind, String(message[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
        return nil
    }
}

/// What a folder check found: the folder as the host resolved it.
public enum DeckFolderCheck: Equatable, Sendable {
    case ready(String)
    case problem(DeckFolderProblem, String)
    /// Not asked (an older server, no connection): go on as before.
    case unchecked(String)
}

/// The action a folder check held back, taken up once the folder is there.
public enum DeckFolderAction: Equatable, Sendable {
    /// The first message of the draft or the new tab in the composer.
    case composerSend(composerKey: String)
    /// An agent started in a new tab without a message.
    case pendingTabLaunch(tabID: String, agent: DeckAgentPreset)
}

/// "‹path› 在 ‹host› 上不存在": the folder of an action that was held back.
public struct DeckFolderPrompt: Equatable, Sendable {
    public var hostID: String
    public var hostName: String
    /// The folder as the host resolved it.
    public var path: String
    /// The same with the host's home as `~`.
    public var shownPath: String
    public var problem: DeckFolderProblem
    public var action: DeckFolderAction

    public var title: String {
        switch problem {
        case .missing: return "文件夹在 \(hostName) 上不存在"
        case .notFolder: return "这不是 \(hostName) 上的文件夹"
        case .unreadable: return "无法读取 \(hostName) 上的这个文件夹"
        }
    }

    public var message: String {
        switch problem {
        case .missing: return "\(shownPath) 在 \(hostName) 上不存在。可以创建它再打开，或者换一个路径；输入框里的消息会保留。"
        case .notFolder: return "\(shownPath) 在 \(hostName) 上存在，但不是文件夹。请换一个路径；输入框里的消息会保留。"
        case .unreadable: return "\(shownPath) 在 \(hostName) 上没有读取权限。请换一个路径；输入框里的消息会保留。"
        }
    }
}

/// The path input for a host ("输入路径…"), and what it is for.
public struct DeckPathInputRequest: Equatable, Sendable {
    public var hostID: String
    public var hostName: String
    public var initialText: String
    /// The action to take up with the path; nil: it only sets the draft's folder.
    public var retry: DeckFolderAction?
}

/// The one sheet the folder flow shows at a time.
public enum DeckFolderSheet: Identifiable, Equatable, Sendable {
    case problem(DeckFolderPrompt)
    case pathInput(DeckPathInputRequest)

    public var id: String {
        switch self {
        case .problem(let p): return "problem:\(p.hostID):\(p.path)"
        case .pathInput(let r): return "input:\(r.hostID):\(r.initialText)"
        }
    }
}

extension DeckStore {
    static let usedFoldersKey = "fugue.deck.usedFoldersByHost.v1"
    static let maxUsedFoldersPerHost = 20

    // MARK: Hosts

    public func hostIsLocal(_ hostID: String) -> Bool {
        hosts.first(where: { $0.id == hostID })?.config.isLocal ?? true
    }

    public func hostDisplayName(_ hostID: String) -> String {
        hosts.first(where: { $0.id == hostID })?.config.name ?? "Local Mac"
    }

    func supportsFolderRPCs(hostID: String) -> Bool {
        directServerFeatures[hostID]?.contains(DeckServerFeatureName.fsDirs) == true
    }

    /// The host's home: this Mac's, or the remote server's as it reported it.
    public func homeDirectory(forHost hostID: String) -> String? {
        hostIsLocal(hostID) ? NSHomeDirectory() : hostHomes[hostID]?.home
    }

    /// A path typed for `hostID`, with `~` as that host's home.
    public func resolveTypedPath(_ typed: String, hostID: String) -> String {
        let t = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        if hostIsLocal(hostID) {
            return t.isEmpty ? t : DeckHostPath.trimmed((t as NSString).expandingTildeInPath)
        }
        return DeckHostPath.resolve(t, home: hostHomes[hostID]?.home)
    }

    /// A path of `hostID` with that host's home shown as `~`.
    public func abbreviatedPath(_ path: String, hostID: String) -> String {
        if hostIsLocal(hostID) { return DeckHostPath.abbreviate(path, home: NSHomeDirectory()) }
        if let home = hostHomes[hostID] {
            let shown = DeckHostPath.abbreviate(path, home: home.home)
            return shown == path ? DeckHostPath.abbreviate(path, home: home.canonical) : shown
        }
        return DeckSidebarView.abbreviatedPath(path, home: nil)
    }

    // MARK: Folders offered

    /// This Mac's folders for a new conversation: Deck's own conversations' folders, this Mac's
    /// tabs' folders, and the home folder.
    var thisMacRecentFolders: [String] {
        var seen = Set<String>()
        var dirs: [String] = []
        for th in linkedAppServerThreadsForDeckSession where !th.cwd.isEmpty {
            if seen.insert(th.cwd).inserted { dirs.append(th.cwd) }
        }
        for host in hosts where host.config.isLocal {
            for sess in host.sessions {
                let cwd = sess.windows.first?.focusedBlock?.cwd ?? sess.cwd
                if !cwd.isEmpty, seen.insert(cwd).inserted { dirs.append(cwd) }
            }
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if seen.insert(home).inserted { dirs.append(home) }
        return Array(dirs.prefix(10))
    }

    /// The folders offered for a new session on `hostID`, only ever that host's. This Mac: as
    /// before. A remote host: its tabs' folders, the folders Deck started sessions in there, and
    /// the recent folders its server reports (`fs.recent_dirs`).
    public func newSessionFolders(hostID: String, limit: Int = 12) -> [String] {
        guard let host = hosts.first(where: { $0.id == hostID }) else { return [] }
        if host.config.isLocal { return thisMacRecentFolders }
        var seen = Set<String>()
        var dirs: [String] = []
        func add(_ raw: String) {
            let p = DeckHostPath.trimmed(raw)
            guard !p.isEmpty, seen.insert(p).inserted else { return }
            dirs.append(p)
        }
        for sess in host.allSessions {
            for win in sess.windows {
                add(win.focusedBlock?.cwd ?? sess.cwd)
            }
        }
        (deckUsedFoldersByHost[hostID] ?? []).forEach(add)
        (serverRecentFoldersByHost[hostID] ?? []).forEach(add)
        return Array(dirs.prefix(limit))
    }

    /// Where a new draft on `hostID` starts: the host's most recent folder, else its home.
    public func defaultCwd(forHost hostID: String) -> String {
        if hostIsLocal(hostID) {
            return thisMacRecentFolders.first.flatMap { $0.isEmpty ? nil : $0 }
                ?? FileManager.default.homeDirectoryForCurrentUser.path
        }
        return newSessionFolders(hostID: hostID, limit: 1).first ?? hostHomes[hostID]?.home ?? "~"
    }

    /// A folder Deck started a session in on a remote host: offered first next time.
    public func rememberUsedFolder(hostID: String, path: String) {
        let p = DeckHostPath.trimmed(path.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !p.isEmpty, p != "~", !hostIsLocal(hostID) else { return }
        var list = deckUsedFoldersByHost[hostID] ?? []
        list.removeAll { $0 == p }
        list.insert(p, at: 0)
        if list.count > Self.maxUsedFoldersPerHost { list.removeLast(list.count - Self.maxUsedFoldersPerHost) }
        deckUsedFoldersByHost[hostID] = list
        if let defaults = usedFoldersDefaults, let data = try? JSONEncoder().encode(deckUsedFoldersByHost) {
            defaults.set(data, forKey: Self.usedFoldersKey)
        }
    }

    func loadUsedFolders(from defaults: UserDefaults) {
        usedFoldersDefaults = defaults
        if let data = defaults.data(forKey: Self.usedFoldersKey),
           let saved = try? JSONDecoder().decode([String: [String]].self, from: data) {
            deckUsedFoldersByHost = saved
        }
    }

    /// Asks a remote host's server for its home and recent folders (at most every 15 s unless
    /// `force`).
    public func refreshHostFolders(hostID: String, force: Bool = false) async {
        guard !isDemoShowcase, !hostIsLocal(hostID), let client = connectedClient(hostID: hostID) else { return }
        if !force, let last = hostFoldersFetchedAt[hostID], Date().timeIntervalSince(last) < 15 { return }
        hostFoldersFetchedAt[hostID] = Date()
        if hostHomes[hostID] == nil, let home = await client.fetchHome() {
            hostHomes[hostID] = home
        }
        guard supportsFolderRPCs(hostID: hostID), let recent = try? await client.recentDirs(limit: 20) else { return }
        setIfChanged(\.serverRecentFoldersByHost, serverRecentFoldersByHost.merging([hostID: recent]) { $1 })
    }

    func refreshHostFoldersSoon(hostID: String) {
        guard !hostIsLocal(hostID) else { return }
        Task { [weak self] in await self?.refreshHostFolders(hostID: hostID) }
    }

    // MARK: Checking a folder

    nonisolated static func localFolderCheck(_ path: String) -> DeckFolderCheck {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else { return .problem(.missing, path) }
        guard isDir.boolValue else { return .problem(.notFolder, path) }
        guard FileManager.default.isReadableFile(atPath: path) else { return .problem(.unreadable, path) }
        return .ready(path)
    }

    /// Whether `typed` is a folder on `hostID` that a session can start in.
    public func checkFolder(hostID: String, path typed: String) async -> DeckFolderCheck {
        let path = resolveTypedPath(typed, hostID: hostID)
        if hostIsLocal(hostID) { return Self.localFolderCheck(path) }
        guard supportsFolderRPCs(hostID: hostID), let client = connectedClient(hostID: hostID),
              let info = try? await client.dirInfo(path: path) else { return .unchecked(path) }
        if !info.exists { return .problem(.missing, info.path) }
        if !info.is_dir { return .problem(.notFolder, info.path) }
        if !info.readable { return .problem(.unreadable, info.path) }
        return .ready(info.path)
    }

    /// Creates `path` (with its parents) on `hostID`: the folder as made, or why not.
    public func makeFolder(hostID: String, path typed: String) async -> Result<String, DeckTerminalError> {
        let path = resolveTypedPath(typed, hostID: hostID)
        if hostIsLocal(hostID) {
            do {
                try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
                return .success(path)
            } catch {
                return .failure(.remoteError(error.localizedDescription))
            }
        }
        guard supportsFolderRPCs(hostID: hostID), let client = connectedClient(hostID: hostID) else {
            return .failure(.remoteError("\(hostDisplayName(hostID)) 的 fugue-server 不支持创建文件夹"))
        }
        do {
            let info = try await client.makeDir(path: path)
            return info.is_dir ? .success(info.path) : .failure(.remoteError("\(info.path) 不是文件夹"))
        } catch {
            return .failure(.remoteError(error.localizedDescription))
        }
    }

    /// The sub-folders completing `typed` on `hostID`, as full paths ending in `/` written the
    /// way `typed` is (with `~` kept). Empty for a remote server without `fs.dirs`.
    public func folderCompletions(hostID: String, typed: String, limit: Int = 50) async -> [String] {
        guard let query = DeckHostPath.completionQuery(typed) else { return [] }
        let folder = resolveTypedPath(query.folder, hostID: hostID)
        let names: [String]
        if hostIsLocal(hostID) {
            names = Self.localSubfolders(of: folder.isEmpty ? "/" : folder, prefix: query.prefix, limit: limit)
        } else {
            guard supportsFolderRPCs(hostID: hostID), let client = connectedClient(hostID: hostID),
                  let listed = try? await client.listDirs(path: folder.isEmpty ? query.folder : folder, prefix: query.prefix, limit: limit)
            else { return [] }
            names = listed
        }
        return names.map { query.folder + $0 + "/" }
    }

    nonisolated static func localSubfolders(of folder: String, prefix: String, limit: Int) -> [String] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder) else { return [] }
        let lower = prefix.lowercased()
        let matches = names.filter { name in
            if name.hasPrefix("."), !prefix.hasPrefix(".") { return false }
            if !prefix.isEmpty, !name.lowercased().hasPrefix(lower) { return false }
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: (folder as NSString).appendingPathComponent(name), isDirectory: &isDir) && isDir.boolValue
        }
        return Array(matches.sorted {
            let (a, b) = ($0.hasPrefix(prefix), $1.hasPrefix(prefix))
            return a != b ? a : $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
        }.prefix(limit))
    }

    // MARK: The folder flow

    /// Whether the action may go on now in `cwd` on `hostID`. This Mac's folders are checked at
    /// once; a remote host's are asked of its server, and the action is taken up again from here
    /// when the folder is there (false is returned meanwhile). A missing folder shows the prompt
    /// and holds the action; nothing typed is touched. A server without `fs.dirs` is not asked.
    func passFolderGate(hostID: String, cwd: String, action: DeckFolderAction) -> Bool {
        let typed = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isDemoShowcase, !typed.isEmpty else { return true }
        if hostIsLocal(hostID) {
            if case .problem(let problem, let path) = Self.localFolderCheck(resolveTypedPath(typed, hostID: hostID)) {
                showFolderProblem(hostID: hostID, path: path, problem: problem, action: action)
                return false
            }
            return true
        }
        guard supportsFolderRPCs(hostID: hostID), connectedClient(hostID: hostID) != nil else { return true }
        guard !folderCheckInFlight else { return false }
        folderCheckInFlight = true
        Task { [weak self] in
            guard let self else { return }
            let result = await self.checkFolder(hostID: hostID, path: typed)
            self.folderCheckInFlight = false
            switch result {
            case .ready(let path):
                self.takeUp(action, hostID: hostID, cwd: path)
            case .problem(let problem, let path):
                self.showFolderProblem(hostID: hostID, path: path, problem: problem, action: action)
            case .unchecked:
                self.takeUp(action, hostID: hostID, cwd: nil)
            }
        }
        return false
    }

    func showFolderProblem(hostID: String, path: String, problem: DeckFolderProblem, action: DeckFolderAction) {
        folderSheet = .problem(DeckFolderPrompt(
            hostID: hostID, hostName: hostDisplayName(hostID), path: path,
            shownPath: abbreviatedPath(path, hostID: hostID), problem: problem, action: action
        ))
    }

    /// Takes a held action up again, in `cwd` (checked) when given.
    func takeUp(_ action: DeckFolderAction, hostID: String, cwd: String?) {
        switch action {
        case .composerSend(let key):
            // Only for the same draft or new tab: the user may have gone elsewhere meanwhile.
            guard activeComposerKey == key, !hasActiveThread else { return }
            if let cwd { setComposerFolder(cwd) }
            sendComposerMessage(folderChecked: true)
        case .pendingTabLaunch(let tabID, let agent):
            guard pendingTabs.contains(where: { $0.id == tabID }) else { return }
            if let cwd, let idx = pendingTabs.firstIndex(where: { $0.id == tabID }) {
                pendingTabs[idx].cwd = cwd
                if selectedPendingTabID == tabID { activeDraft?.cwd = cwd }
            }
            Task { await self.launchAgentInPendingTab(tabID: tabID, agent: agent, folderChecked: true) }
        }
    }

    /// The folder of the draft or new tab in the composer, as resolved on its host.
    func setComposerFolder(_ cwd: String) {
        guard activeDraft != nil else { return }
        activeDraft?.cwd = cwd
        if let selectedPendingTabID, let idx = pendingTabs.firstIndex(where: { $0.id == selectedPendingTabID }) {
            pendingTabs[idx].cwd = cwd
        }
    }

    /// "创建并打开": makes the folder, then goes on with what was held back.
    public func createFolderAndContinue() async {
        guard case .problem(let prompt) = folderSheet, prompt.problem == .missing else { return }
        folderSheet = nil
        switch await makeFolder(hostID: prompt.hostID, path: prompt.path) {
        case .success(let made):
            takeUp(prompt.action, hostID: prompt.hostID, cwd: made)
        case .failure(let error):
            showToast("无法在 \(prompt.hostName) 上创建 \(prompt.shownPath)：\(error.localizedDescription)")
        }
    }

    /// "修改路径": the path input, with the path, to take the action up with another one.
    public func editFolderPath() {
        guard case .problem(let prompt) = folderSheet else { return }
        folderSheet = .pathInput(DeckPathInputRequest(
            hostID: prompt.hostID, hostName: prompt.hostName, initialText: prompt.shownPath, retry: prompt.action
        ))
    }

    /// "输入路径…": the draft's folder typed for `hostID`.
    public func openPathInput(hostID: String) {
        let current = effectiveComposerCwd
        folderSheet = .pathInput(DeckPathInputRequest(
            hostID: hostID, hostName: hostDisplayName(hostID),
            initialText: current.isEmpty ? "~/" : abbreviatedPath(current, hostID: hostID), retry: nil
        ))
        refreshHostFoldersSoon(hostID: hostID)
    }

    /// The path input's Return: the draft (or the held action's tab) gets the folder, and a held
    /// action is tried again with it (checked again).
    public func confirmPathInput(_ text: String) {
        guard case .pathInput(let request) = folderSheet else { return }
        let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !typed.isEmpty else { return }
        folderSheet = nil
        switch request.retry {
        case nil:
            updateDraftCwd(typed)
        case .composerSend(let key)?:
            guard activeComposerKey == key, !hasActiveThread else { return }
            updateDraftCwd(typed)
            sendComposerMessage()
        case .pendingTabLaunch(let tabID, let agent)?:
            guard let idx = pendingTabs.firstIndex(where: { $0.id == tabID }) else { return }
            pendingTabs[idx].cwd = resolveTypedPath(typed, hostID: pendingTabs[idx].hostID)
            Task { await self.launchAgentInPendingTab(tabID: tabID, agent: agent) }
        }
    }

    public func cancelFolderSheet() {
        folderSheet = nil
    }

    /// A prompt that did not go back in its composer, before what is there.
    func restoreUnsentPrompt(_ text: String, composerKey: String) {
        guard !text.isEmpty else { return }
        let current = draftsByThread[composerKey] ?? ""
        draftsByThread[composerKey] = current.isEmpty ? text : text + "\n\n" + current
    }

    /// A new tab's start the server refused (`require_cwd`): its message back in its composer,
    /// and the prompt for the folder.
    func heldBackByFolderRefusal(tabID: String, agent: DeckAgentPreset, initialPrompt: String?,
                                 hostID: String, problem: DeckFolderProblem, path: String) {
        let key = "pending-tab::\(tabID)"
        if let initialPrompt { restoreUnsentPrompt(initialPrompt, composerKey: key) }
        showFolderProblem(hostID: hostID, path: path, problem: problem,
                          action: initialPrompt == nil ? .pendingTabLaunch(tabID: tabID, agent: agent) : .composerSend(composerKey: key))
    }

    // MARK: Older servers

    /// A server without `fs.dirs` starts in its home when the folder is missing: once the new
    /// terminal is listed, Deck compares its folder with the one asked for and says where it
    /// opened. A folder it did open in is remembered for the host.
    func noticeIfStartedElsewhere(hostID: String, requested: String, created: DeckCreatedTab) async {
        for attempt in 0..<20 {
            if let reported = listedCwd(hostID: hostID, created: created) {
                if DeckHostPath.startedElsewhere(requested: requested, reported: reported, home: hostHomes[hostID]) {
                    let notice = "\(abbreviatedPath(requested, hostID: hostID)) 在 \(hostDisplayName(hostID)) 上不存在，已在 \(abbreviatedPath(reported, hostID: hostID)) 打开"
                    lastFolderFallbackNotice = notice
                    showToast(notice, seconds: 6)
                } else {
                    rememberUsedFolder(hostID: hostID, path: requested)
                }
                return
            }
            if attempt > 0 { try? await Task.sleep(nanoseconds: 250_000_000) }
            await refreshHostState(id: hostID)
        }
    }

    private func listedCwd(hostID: String, created: DeckCreatedTab) -> String? {
        for sess in hosts.first(where: { $0.id == hostID })?.allSessions ?? [] {
            for win in sess.windows {
                if let blk = win.blocks.first(where: { $0.block_id == created.blockID }) ?? (win.window_id == created.windowID ? win.blocks.first : nil),
                   !blk.cwd.isEmpty {
                    return blk.cwd
                }
            }
        }
        return nil
    }
}
