import AppKit
import Foundation

/// What the inspector's Preview tab shows: a file's text, an image, a video, a web page, or why
/// the clicked thing cannot be shown.
public enum DeckPreviewContent: Equatable {
    /// `path` is the file on this Mac when known (a remote file has only its workspace path in
    /// `file.rel_path`); `line` is the line the link pointed at.
    case text(file: DeckFilePreview, path: String?, line: Int?)
    case image(path: String)
    case video(path: String)
    case web(URL)
    case unavailable(title: String, reason: String, path: String?)
}

/// A conversation's preview, and whether its Preview tab was the one showing.
public struct DeckThreadPreview: Equatable {
    public var item: DeckPreviewItem
    public var showing = true
    /// Opened (by `fugue open`) while another conversation was on screen: the side panel opens
    /// when the user comes to this one.
    public var unseen = false
}

public struct DeckPreviewItem: Equatable, Identifiable {
    public let id = UUID()
    public var content: DeckPreviewContent
    /// The name `fugue open --id` gave the page: opening that name again leaves it as it is.
    public var reuseKey: String?
    /// The remote host's file shown, which 下载 saves on this Mac.
    public var remote: DeckRemoteFileRef?

    public init(_ content: DeckPreviewContent, reuseKey: String? = nil, remote: DeckRemoteFileRef? = nil) {
        self.content = content
        self.reuseKey = reuseKey
        self.remote = remote
    }
}

/// Reading what a click pointed at: `Sources/x.swift:42`, `x.swift#L10-L20`, `~/notes.md`.
public enum DeckPreviewTarget {
    /// The scheme of the links Deck puts on file paths in replies.
    public static let pathLinkScheme = "deck-path"

    /// File kinds a `code` span in a reply is taken to name. A dotted name with any other ending
    /// is usually code (`store.activeTranscript`), not a file.
    static let fileExtensions: Set<String> = [
        "swift", "m", "mm", "h", "hpp", "c", "cc", "cpp", "rs", "go", "py", "rb", "php", "java", "kt", "kts",
        "js", "jsx", "mjs", "cjs", "ts", "tsx", "vue", "svelte", "css", "scss", "less", "html", "htm",
        "md", "mdx", "markdown", "txt", "log", "json", "jsonl", "yml", "yaml", "toml", "ini", "cfg", "conf",
        "xml", "plist", "csv", "tsv", "sql", "sh", "bash", "zsh", "fish", "lock", "gradle", "env",
        "xcconfig", "pbxproj", "entitlements", "strings", "storyboard", "xib", "ipynb", "proto", "graphql",
        "dockerfile", "makefile", "cmake", "lua", "dart", "scala", "cs", "fs", "ex", "exs", "erl", "zig",
        "png", "jpg", "jpeg", "gif", "webp", "heic", "tiff", "tif", "bmp", "ico", "svg", "pdf",
    ]

    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "heic", "tiff", "tif", "bmp", "ico", "svg"]

    public static func isImage(_ path: String) -> Bool {
        imageExtensions.contains((path as NSString).pathExtension.lowercased())
    }

    /// The videos the side panel plays (`DeckVideoPreviewView`).
    static let videoExtensions: Set<String> = ["mp4", "mov", "m4v", "webm"]

    public static func isVideo(_ path: String) -> Bool {
        videoExtensions.contains((path as NSString).pathExtension.lowercased())
    }

    /// The path and the line in `path:42`, `path:42:7`, `path#L42`, `path#L42-L50`.
    public static func parse(_ raw: String) -> (path: String, line: Int?) {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("file://"), let url = URL(string: text) {
            text = url.path + (url.fragment.map { "#\($0)" } ?? "")
        }
        if let hash = text.range(of: "#L", options: .backwards) {
            let tail = text[hash.upperBound...]
            let digits = tail.prefix { $0.isNumber }
            if let line = Int(digits) {
                return (String(text[..<hash.lowerBound]), line)
            }
        }
        // Up to two trailing ":number" parts: the line, then the column.
        var parts = text.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        var numbers: [Int] = []
        while parts.count > 1, numbers.count < 2, let n = Int(parts.last ?? "") {
            numbers.insert(n, at: 0)
            parts.removeLast()
        }
        return (parts.joined(separator: ":"), numbers.first)
    }

    /// A `code` span that names a file: no spaces (but in a video's whole path), and a known file
    /// ending or an absolute or home-relative path.
    public static func looksLikePath(_ raw: String) -> Bool {
        let text = raw.trimmingCharacters(in: .whitespaces)
        guard text.count >= 3, text.count <= 400, !text.contains("://"), !text.hasPrefix("-") else { return false }
        let path = parse(text).path
        if text.contains(where: { $0.isWhitespace }) { return namesAVideoWithSpaces(path) }
        guard !path.isEmpty, !path.hasSuffix("/") else { return false }
        let name = (path as NSString).lastPathComponent
        let ext = (name as NSString).pathExtension.lowercased()
        let stem = (name as NSString).deletingPathExtension
        if !ext.isEmpty, fileExtensions.contains(ext) || videoExtensions.contains(ext), stem.contains(where: { $0.isLetter || $0.isNumber || $0 == "_" }) {
            return true
        }
        if ["Makefile", "Dockerfile", "Package.swift", "Podfile", "Gemfile", "README"].contains(name) { return true }
        return (path.hasPrefix("/") || path.hasPrefix("~/")) && path.dropFirst().contains("/")
    }

    /// `/clips/first cut (2).mp4`: a video's whole path, which often has spaces, and not a command
    /// about one (`/usr/bin/ffmpeg -i a.mov b.mp4`).
    private static func namesAVideoWithSpaces(_ path: String) -> Bool {
        guard path.hasPrefix("/") || path.hasPrefix("~/"), isVideo(path), !path.contains(where: \.isNewline) else { return false }
        let words = path.split(separator: " ")
        return !words.dropFirst().contains { $0.hasPrefix("-") && $0.count > 1 || $0.hasPrefix("/") || $0.hasPrefix("~/") }
            && !words.dropLast().contains { isVideo(String($0)) }
    }

    /// A web address: http(s), or `www.` without a scheme.
    public static func webURL(_ raw: String) -> URL? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(where: { $0.isWhitespace }) else { return nil }
        if let url = URL(string: text), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https", url.host != nil {
            return url
        }
        if text.hasPrefix("www."), let url = URL(string: "https://" + text), url.host != nil {
            return url
        }
        return nil
    }

    /// Reads a file on this Mac for the preview: an image or a video as itself, text up to 1 MB,
    /// anything else (a binary, a folder, a bundle) as a note that it cannot be shown.
    static func readLocal(path: String, displayPath: String, line: Int?) -> DeckPreviewContent {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else {
            return .unavailable(title: (displayPath as NSString).lastPathComponent, reason: "找不到文件：\(displayPath)", path: nil)
        }
        if isDir.boolValue {
            return .unavailable(title: (displayPath as NSString).lastPathComponent, reason: "这是一个文件夹，无法在此预览。", path: path)
        }
        if isImage(path) {
            return .image(path: path)
        }
        if isVideo(path) {
            return .video(path: path)
        }
        guard let handle = FileHandle(forReadingAtPath: path) else {
            return .unavailable(title: (displayPath as NSString).lastPathComponent, reason: "无法读取文件。", path: path)
        }
        defer { try? handle.close() }
        let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.uint64Value ?? 0
        let maxBytes = 1024 * 1024
        let data = (try? handle.read(upToCount: maxBytes)) ?? Data()
        if data.prefix(8192).contains(0) {
            return .unavailable(title: (displayPath as NSString).lastPathComponent, reason: "二进制文件，无法以文本预览。", path: path)
        }
        var text = String(decoding: data, as: UTF8.self)
        if size > UInt64(data.count), let lastBreak = text.lastIndex(of: "\n") {
            text = String(text[..<lastBreak])
        }
        let file = DeckFilePreview(rel_path: displayPath, content: text, truncated: size > UInt64(data.count), size: size)
        return .text(file: file, path: path, line: line)
    }
}

// MARK: - Finding the file a path names

/// A file or folder of this Mac that a conversation names.
struct DeckLocatedPath: Equatable {
    /// Absolute.
    var path: String
    /// As the side panel names it: in the conversation's folder, or from the root or `~`.
    var shown: String
    var line: Int?
}

/// Where the file is that a path written in a conversation names, as far as looking at that one
/// place tells: quick enough for a menu about to open. `DeckStore.locatePath` finds the rest.
enum DeckPathPlace: Equatable {
    case there(DeckLocatedPath)
    /// Not in the conversation's folder. The agent may have left out the folders the file is in
    /// (`DeckStore.swift`, `UI/DeckStore.swift`): the workspace is to be looked through for it.
    case shortened(String, line: Int?)
    /// Not there, and no name to look for.
    case nowhere

    static func of(_ raw: String, cwd: String) -> DeckPathPlace {
        let (named, line) = DeckPreviewTarget.parse(raw)
        // Then as written: a file's own name may end in what reads as a line number (`run-10:30`).
        for (written, line) in [(named, line), (raw, nil)] {
            guard !written.isEmpty, !written.contains("\0"), !DeckRemotePath.isWindowsDrivePath(written) else { continue }
            let path = (written as NSString).expandingTildeInPath
            if path.hasPrefix("/") {
                guard FileManager.default.fileExists(atPath: path) else { continue }
                return .there(DeckLocatedPath(path: path, shown: (path as NSString).abbreviatingWithTildeInPath, line: line))
            }
            let relative = withoutDotSlash(path), inFolder = (cwd as NSString).appendingPathComponent(relative)
            guard !cwd.isEmpty, FileManager.default.fileExists(atPath: inFolder) else { continue }
            return .there(DeckLocatedPath(path: inFolder, shown: relative, line: line))
        }
        // The workspace's files are looked through by their path in it, which has no `..`.
        let path = (named as NSString).expandingTildeInPath
        guard !named.isEmpty, !cwd.isEmpty, !path.hasPrefix("/"), !DeckRemotePath.isWindowsDrivePath(path),
              !path.split(separator: "/").contains("..") else { return .nowhere }
        return .shortened(withoutDotSlash(path), line: line)
    }

    static func withoutDotSlash(_ path: String) -> String {
        path.hasPrefix("./") ? String(path.dropFirst(2)) : path
    }
}

// MARK: - Opening things in the Preview tab

extension DeckStore {
    /// Shows `content` in the inspector's Preview tab, opening the inspector if it is closed.
    public func showPreview(_ content: DeckPreviewContent, reuseKey: String? = nil, remote: DeckRemoteFileRef? = nil) {
        previewsByThread[previewOwnerKey] = DeckThreadPreview(item: DeckPreviewItem(content, reuseKey: reuseKey, remote: remote))
        if !inspectorVisible {
            inspectorVisible = true
        }
    }

    /// A page an agent opened with `fugue open URL`. It belongs to the conversation of the
    /// terminal that ran the command (the one on screen when the command came from elsewhere)
    /// and shows in the side panel there: now when that conversation is on screen, otherwise when
    /// the user comes to it. Deck is not brought to the front and the conversation on screen does
    /// not change. Fails, so the command opens the browser instead, when no window is open or no
    /// conversation in Deck goes with the terminal. Succeeds with whether the page shows now.
    public func openURLFromTerminal(
        _ url: URL,
        reuseKey: String?,
        blockID: String?,
        windowShown: Bool
    ) -> Result<Bool, DeckOpenURLError> {
        guard windowShown else { return .failure(DeckOpenURLError("no Fugue Agents window is open")) }
        let owner: String
        if let blockID, let key = threadKey(forBlockID: blockID) {
            owner = key
        } else if blockID == nil, hasActiveThread, let key = activeThreadKey {
            owner = key
        } else {
            return .failure(DeckOpenURLError("no conversation in Fugue Agents goes with this terminal"))
        }
        let onScreen = owner == activeThreadKey && hasActiveThread
        var preview: DeckThreadPreview
        if let reuseKey, var existing = previewsByThread[owner], existing.item.reuseKey == reuseKey {
            // The same page again: kept as it is (it may have moved on, to the full editor say).
            existing.showing = true
            preview = existing
        } else {
            // A local page renders; any other file shows as text, as a clicked path does.
            let rendersAsPage = ["html", "htm", "svg", "pdf"].contains(url.pathExtension.lowercased())
            let content: DeckPreviewContent = url.isFileURL && !rendersAsPage
                ? DeckPreviewTarget.readLocal(path: url.path, displayPath: abbreviatedPath(url.path), line: nil)
                : .web(url)
            preview = DeckThreadPreview(item: DeckPreviewItem(content, reuseKey: reuseKey))
        }
        preview.unseen = !onScreen
        previewsByThread[owner] = preview
        if onScreen && !inspectorVisible {
            inspectorVisible = true
        }
        return .success(onScreen)
    }

    /// The conversation on screen changed: a page opened for it meanwhile opens the side panel.
    public func revealPreviewOpenedMeanwhile() {
        let key = previewOwnerKey
        guard var preview = previewsByThread[key], preview.unseen else { return }
        preview.unseen = false
        previewsByThread[key] = preview
        if !inspectorVisible {
            inspectorVisible = true
        }
    }

    /// The Deck conversation of a Fugue terminal on this Mac.
    func threadKey(forBlockID blockID: String) -> String? {
        for host in hosts where host.config.isLocal {
            for session in host.sessions {
                for window in session.windows where window.blocks.contains(where: { $0.block_id == blockID }) {
                    return Self.threadKey(hostID: host.id, sessionID: session.session_id, windowID: window.window_id)
                }
            }
        }
        return nil
    }

    /// Shows an image enlarged over the window.
    public func showLightbox(_ source: DeckImageSource) {
        lightboxImage = DeckLightboxItem(source: source)
    }

    public func closeLightbox() {
        if lightboxImage != nil { lightboxImage = nil }
    }

    /// Closes the preview and goes back to the tab that was open before it.
    public func closePreview() {
        previewItem = nil
    }

    /// A link clicked anywhere in Deck. Web pages and files open in the Preview tab; anything
    /// else (mail, another app's scheme) goes to the system. Returns false for the system.
    @discardableResult
    public func openLinkInPreview(_ url: URL) -> Bool {
        if DeckRemotePath.isDriveLetterLink(url) {
            // `[shot](D:/repos/x/shot.png)`: a Windows path, which parses as scheme `d`.
            openPathInPreview(url.absoluteString.removingPercentEncoding ?? url.absoluteString)
            return true
        }
        if let scheme = url.scheme?.lowercased() {
            switch scheme {
            case "http", "https":
                showPreview(.web(url))
                return true
            case "file":
                openPathInPreview(DeckRemotePath.filePath(url) + (url.fragment.map { "#\($0)" } ?? ""))
                return true
            case DeckInlineImages.copyScheme:
                if let source = DeckImageSource(copyURL: url) { copyImage(source) }
                return true
            case DeckInlineImages.lightboxScheme:
                // An image shown in the conversation: enlarged over the window.
                if let source = DeckImageSource(lightboxURL: url) { showLightbox(source) }
                return true
            case DeckPreviewTarget.pathLinkScheme:
                let raw = url.absoluteString.dropFirst(DeckPreviewTarget.pathLinkScheme.count + 1)
                openPathInPreview(String(raw).removingPercentEncoding ?? String(raw))
                return true
            default:
                return false
            }
        }
        // A relative Markdown link, `[x](Sources/x.swift#L4)`.
        openPathInPreview(url.relativeString.removingPercentEncoding ?? url.relativeString)
        return true
    }

    /// A path from the conversation: absolute, `~/…`, relative to the workspace, or a bare file
    /// name found in the workspace index.
    public func openPathInPreview(_ raw: String) {
        let (rawPath, line) = DeckPreviewTarget.parse(raw)
        guard !rawPath.isEmpty else { return }
        guard linksNameFilesOfThisMac || linksNameRemoteFiles else { return showPreview(Self.outOfReach(rawPath)) }
        let isLocal = activePendingTab != nil || activeThreadIsLocal
        guard isLocal else {
            // The remote host's server finds it: absolute, or relative to the terminal's folder.
            let relative = rawPath.hasPrefix("./") ? String(rawPath.dropFirst(2)) : rawPath
            Task { await openRemoteFileInPreview(path: relative, line: line) }
            return
        }
        let cwd = activeThreadCwd
        locatePath(raw, cwd: cwd) { [weak self] found in
            guard let self else { return }
            if let found {
                self.showPreview(Self.localPreview(path: found.path, displayPath: found.shown, line: found.line))
            } else {
                self.showPreview(self.notLocated(rawPath, cwd: cwd))
            }
        }
    }

    /// A file of a conversation whose machine cannot be asked for it: a session Fugue runs on
    /// another one, or a tab being started on a remote host. This Mac's file of that name, if there
    /// is one, is another file.
    static func outOfReach(_ path: String) -> DeckPreviewContent {
        .unavailable(title: DeckRemotePath.name(of: path), reason: "这个会话不在这台 Mac 上运行，无法预览它的文件。", path: nil)
    }

    /// Finds the file or folder a conversation on this Mac, working in `cwd`, names as `raw`. The
    /// side panel and Finder both ask here, so they show the same file. `then` gets nil when
    /// there is none. A name to look for in a workspace that has no `@` index yet is looked for
    /// off the main thread; everything else is answered at once.
    func locatePath(_ raw: String, cwd: String, then: @escaping (DeckLocatedPath?) -> Void) {
        switch DeckPathPlace.of(raw, cwd: cwd) {
        case .there(let found):
            then(found)
        case .nowhere:
            then(nil)
        case .shortened(let relative, let line):
            let pick: ([DeckMentionEntry]) -> Void = { [weak self] entries in
                let match = self?.workspaceMatch(for: relative, in: entries)
                then(match.map { DeckLocatedPath(path: (cwd as NSString).appendingPathComponent($0), shown: $0, line: line) })
            }
            if let entries = mentionIndexByRoot[cwd]?.entries {
                pick(entries)
            } else {
                Task {
                    pick(await Task.detached(priority: .userInitiated) { DeckMentionIndex.build(root: cwd) }.value)
                }
            }
        }
    }

    /// Why the side panel cannot show the path `rawPath`, which `locatePath` did not find.
    private func notLocated(_ rawPath: String, cwd: String) -> DeckPreviewContent {
        let path = (rawPath as NSString).expandingTildeInPath
        if DeckRemotePath.isWindowsDrivePath(path) {
            return .unavailable(title: DeckRemotePath.name(of: path), reason: "这是 Windows 上的路径，这台 Mac 上没有：\(path)", path: nil)
        }
        if path.hasPrefix("/") {
            return DeckPreviewTarget.readLocal(path: path, displayPath: abbreviatedPath(path), line: nil)
        }
        let relative = DeckPathPlace.withoutDotSlash(path)
        let reason = cwd.isEmpty ? "当前对话没有工作目录，无法定位 \(relative)" : "在 \(abbreviatedPath(cwd)) 中找不到 \(relative)"
        return .unavailable(title: (relative as NSString).lastPathComponent, reason: reason, path: nil)
    }

    /// A file on this Mac clicked in the conversation: a page (HTML, PDF, SVG) rendered, anything
    /// else as `DeckPreviewTarget.readLocal` shows it.
    static func localPreview(path: String, displayPath: String, line: Int?) -> DeckPreviewContent {
        if DeckRemotePath.rendersAsPage(path), FileManager.default.fileExists(atPath: path) {
            return .web(URL(fileURLWithPath: path))
        }
        return DeckPreviewTarget.readLocal(path: path, displayPath: displayPath, line: line)
    }

    /// A path the agent shortened (`DeckStore.swift`, `UI/DeckStore.swift`): the workspace file
    /// ending with it, changed files first, then the shortest.
    private func workspaceMatch(for relative: String, in entries: [DeckMentionEntry]) -> String? {
        let suffix = "/" + relative
        let matches = entries.lazy.map(\.path).filter { !$0.hasSuffix("/") && ($0 == relative || $0.hasSuffix(suffix)) }
        let all = Array(matches.prefix(50))
        guard !all.isEmpty else { return nil }
        let changed = Set(composerChangedPaths)
        return all.first(where: { changed.contains($0) }) ?? all.min { $0.count < $1.count }
    }

    private func abbreviatedPath(_ path: String) -> String {
        (path as NSString).abbreviatingWithTildeInPath
    }
}

