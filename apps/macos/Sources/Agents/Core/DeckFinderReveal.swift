import AppKit
import Foundation

/// 在 Finder 中显示 for a file or folder of this Mac. Finder is handed file URLs and paths only; no
/// shell reads them.
enum DeckFinderReveal: Equatable {
    /// Selected in the folder it is in. A package (an app, an Xcode project) is a file to Finder.
    case file(URL)
    /// Opened itself.
    case folder(URL)

    /// Nil when nothing is at `path`; never a folder above it.
    init?(path: String) {
        let url = URL(fileURLWithPath: path).standardizedFileURL
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) else { return nil }
        self = isFolder.boolValue && !NSWorkspace.shared.isFilePackage(atPath: url.path) ? .folder(url) : .file(url)
    }

    func show() {
        switch self {
        case .file(let url): NSWorkspace.shared.activateFileViewerSelecting([url])
        case .folder(let url): NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: url.path)
        }
    }
}

extension DeckStore {
    /// Links in the conversation on screen name files of this Mac: its agent runs neither on a
    /// remote host nor in a session Fugue runs on one. A path from there may well exist here too,
    /// as another file.
    var linksNameFilesOfThisMac: Bool {
        if isActiveThreadAppServer { return true }
        let tab = activePendingTab
        let host = hosts.first { $0.id == tab?.hostID ?? activeDraft?.hostID ?? selectedHostID }
        guard host?.config.isLocal == true else { return false }
        guard let sessionID = tab?.sessionID ?? selectedSession?.session_id else { return true }
        return host?.sessions.first { $0.session_id == sessionID }?.host_id == nil
    }

    /// The path of this Mac link `url` names, as written, and the folder it is written in.
    private func pathOnThisMac(_ url: URL) -> (raw: String, cwd: String)? {
        guard linksNameFilesOfThisMac, let raw = DeckLinkMenuItem.path(of: url) else { return nil }
        // `file://server/x` is a file of `server`, not this Mac's `/x`.
        if url.isFileURL, let host = url.host, !host.isEmpty, host.lowercased() != "localhost" { return nil }
        return (raw, ((activePendingTab?.cwd ?? activeDraft?.cwd ?? activeThreadCwd) as NSString).expandingTildeInPath)
    }

    /// Whether 在 Finder 中显示 can be chosen for link `url`: its file is there, or may be found by
    /// its name, which is looked for once the item is chosen (a menu does not wait for that).
    func mayRevealInFinder(_ url: URL) -> Bool {
        pathOnThisMac(url).map { DeckPathPlace.of($0.raw, cwd: $0.cwd) != .nowhere } ?? false
    }

    /// 在 Finder 中显示 for link `url`: the file 在侧边栏打开 opens (`locatePath`).
    func revealInFinder(_ url: URL) {
        let show: (DeckLocatedPath?) -> Void = { [weak self] found in
            guard let self else { return }
            if let reveal = found.flatMap({ DeckFinderReveal(path: $0.path) }) {
                self.showInFinder(reveal)
            } else {
                self.showToast("找不到文件：\(DeckLinkMenuItem.path(of: url) ?? url.absoluteString)")
            }
        }
        guard let (raw, cwd) = pathOnThisMac(url) else { return show(nil) }
        locatePath(raw, cwd: cwd, then: show)
    }
}
