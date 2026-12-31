import AppKit
import Foundation
import UniformTypeIdentifiers
import WebKit

// Files of a remote host that a conversation links to (`D:/repos/x/shot.png`, `docs/review.html`):
// read through the host's Fugue server (`block.read_bytes`) to show in the side panel or to save
// on this Mac.

public extension DeckServerFeatureName {
    /// `block.read_bytes {block_id, path, offset, length}`: any file of the server's machine, in
    /// base64 pieces of at most 512 KiB.
    static let fileBytes = "file_bytes.v1"
}

/// A file on the machine of a remote host's server: `path` as the conversation wrote it (absolute,
/// or relative to the terminal's folder), read through terminal `blockID`.
public struct DeckRemoteFileRef: Equatable, Sendable {
    public var hostID: String
    public var blockID: String
    public var path: String

    public init(hostID: String, blockID: String, path: String) {
        self.hostID = hostID
        self.blockID = blockID
        self.path = path
    }

    /// The file's name, after the last `/` or `\`.
    public var name: String { DeckRemotePath.name(of: path) }
}

/// Paths of other machines, Windows' among them, which `NSString`'s path methods do not know.
public enum DeckRemotePath {
    /// `D:\x`, `D:/x`: a Windows drive path.
    public static func isWindowsDrivePath(_ raw: String) -> Bool {
        let chars = Array(raw.prefix(3))
        return chars.count == 3 && chars[0].isASCII && chars[0].isLetter && chars[1] == ":" && (chars[2] == "/" || chars[2] == "\\")
    }

    /// A link whose "scheme" is a drive letter: `[shot](D:/repos/x/shot.png)` parses as scheme `d`.
    public static func isDriveLetterLink(_ url: URL) -> Bool {
        guard let scheme = url.scheme, scheme.count == 1 else { return false }
        return isWindowsDrivePath(url.absoluteString.removingPercentEncoding ?? url.absoluteString)
    }

    /// The path of a `file:` link: `file:///D:/x` gives `D:/x`, not `/D:/x`.
    public static func filePath(_ url: URL) -> String {
        let path = url.path
        if path.hasPrefix("/"), isWindowsDrivePath(String(path.dropFirst())) { return String(path.dropFirst()) }
        return path
    }

    public static func isAbsolute(_ raw: String) -> Bool {
        raw.hasPrefix("/") || raw.hasPrefix("\\\\") || isWindowsDrivePath(raw)
    }

    public static func name(of path: String) -> String {
        let trimmed = path.trimmingCharacters(in: CharacterSet(charactersIn: "/\\"))
        return trimmed.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? path
    }

    public static func pathExtension(_ path: String) -> String {
        (name(of: path) as NSString).pathExtension.lowercased()
    }

    /// A page the side panel renders rather than shows as text.
    public static func rendersAsPage(_ path: String) -> Bool {
        ["html", "htm", "xhtml", "pdf", "svg"].contains(pathExtension(path))
    }
}

/// One piece of `block.read_bytes`.
struct DeckFileChunk: Decodable {
    var path: String
    var size: UInt64
    var offset: UInt64
    var data: String
    var eof: Bool
}

public enum DeckRemoteFileError: LocalizedError {
    case tooLarge(UInt64)
    case badReply

    public var errorDescription: String? {
        switch self {
        case .tooLarge(let size): return "文件太大（\(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))），请下载后查看。"
        case .badReply: return "服务器的回复无法解读。"
        }
    }
}

public extension DeckServerClient {
    /// One piece of a file of the server's machine (`block.read_bytes`).
    internal func readFileChunk(blockID: String, path: String, offset: UInt64, length: UInt64? = nil) async throws -> (chunk: DeckFileChunk, bytes: Data) {
        var params: [String: Any] = ["block_id": blockID, "path": path, "offset": offset]
        if let length { params["length"] = length }
        let data = try await rpcRaw(method: "block.read_bytes", params: params, timeout: 60)
        let chunk = try JSONDecoder().decode(DeckFileChunk.self, from: data)
        guard let bytes = Data(base64Encoded: chunk.data) else { throw DeckRemoteFileError.badReply }
        return (chunk, bytes)
    }

    /// A whole file, up to `limit` bytes, and its path as the server resolved it (absolute).
    func readRemoteFile(blockID: String, path: String, limit: UInt64 = 64 * 1024 * 1024) async throws -> (path: String, bytes: Data) {
        var (chunk, bytes) = try await readFileChunk(blockID: blockID, path: path, offset: 0)
        guard chunk.size <= limit else { throw DeckRemoteFileError.tooLarge(chunk.size) }
        var all = bytes
        while !chunk.eof, !bytes.isEmpty {
            try Task.checkCancellation()
            (chunk, bytes) = try await readFileChunk(blockID: blockID, path: chunk.path, offset: chunk.offset + UInt64(bytes.count))
            all.append(bytes)
        }
        return (chunk.path, all)
    }

    /// Saves a file to `destination` piece by piece (a build can be hundreds of MB), reporting
    /// the bytes done and the total.
    func downloadRemoteFile(blockID: String, path: String, to destination: URL,
                            progress: @escaping @MainActor (UInt64, UInt64) -> Void) async throws {
        let partial = destination.appendingPathExtension("download")
        FileManager.default.createFile(atPath: partial.path, contents: nil)
        let handle = try FileHandle(forWritingTo: partial)
        var finished = false
        defer {
            try? handle.close()
            if !finished { try? FileManager.default.removeItem(at: partial) }
        }
        var (chunk, bytes) = try await readFileChunk(blockID: blockID, path: path, offset: 0)
        var done: UInt64 = 0
        while true {
            try handle.write(contentsOf: bytes)
            done = chunk.offset + UInt64(bytes.count)
            await progress(done, chunk.size)
            if chunk.eof || bytes.isEmpty { break }
            try Task.checkCancellation()
            (chunk, bytes) = try await readFileChunk(blockID: blockID, path: chunk.path, offset: done)
        }
        try handle.close()
        try FileManager.default.moveItem(at: partial, to: destination)
        finished = true
    }
}

// MARK: - Pages

/// Serves `fugue-remote://<host>/<absolute path>` to the side panel's web view from the host's
/// server, so a remote page loads its own images, styles and scripts by their relative links.
/// `D:/repos/x/review.html` is `fugue-remote://pc/D:/repos/x/review.html`.
@MainActor
final class DeckRemoteFileSchemeHandler: NSObject, WKURLSchemeHandler {
    static let shared = DeckRemoteFileSchemeHandler()
    static let scheme = "fugue-remote"

    private struct Route {
        weak var store: DeckStore?
        var hostID: String
        var blockID: String
    }

    /// By the URL's host: the remote host's name, made URL-safe. Any terminal of the host reads
    /// its files; the latest registered is used.
    private var routes: [String: Route] = [:]
    private var running: [ObjectIdentifier: Task<Void, Never>] = [:]

    /// The address of `path` (absolute) on host `hostID`, read through terminal `blockID`.
    func url(store: DeckStore, hostID: String, hostName: String, blockID: String, path: String) -> URL? {
        let key = Self.routeKey(hostName: hostName, hostID: hostID)
        routes[key] = Route(store: store, hostID: hostID, blockID: blockID)
        var components = URLComponents()
        components.scheme = Self.scheme
        components.host = key
        let slashed = path.replacingOccurrences(of: "\\", with: "/")
        components.path = slashed.hasPrefix("/") ? slashed : "/" + slashed
        return components.url
    }

    static func routeKey(hostName: String, hostID: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789-")
        let key = String(hostName.lowercased().map { allowed.contains($0) ? $0 : "-" }).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        if !key.isEmpty { return key }
        return String(hostID.lowercased().map { allowed.contains($0) ? $0 : "-" })
    }

    /// The server path an address names: `/D:/x` is `D:/x`.
    static func path(of url: URL) -> String {
        let path = url.path
        if path.hasPrefix("/"), DeckRemotePath.isWindowsDrivePath(String(path.dropFirst())) { return String(path.dropFirst()) }
        return path
    }

    static func mimeType(for path: String) -> (mime: String, encoding: String?) {
        let ext = DeckRemotePath.pathExtension(path)
        let mime = UTType(filenameExtension: ext)?.preferredMIMEType ?? "application/octet-stream"
        let textual = mime.hasPrefix("text/") || ["application/javascript", "application/json", "image/svg+xml", "application/xhtml+xml"].contains(mime)
        return (mime, textual ? "utf-8" : nil)
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        let id = ObjectIdentifier(urlSchemeTask)
        guard let url = urlSchemeTask.request.url, let host = url.host, let route = routes[host],
              let store = route.store, let client = store.connectedClient(hostID: route.hostID) else {
            urlSchemeTask.didFailWithError(URLError(.cannotConnectToHost))
            return
        }
        let path = Self.path(of: url)
        running[id] = Task { [weak self] in
            do {
                let (_, bytes) = try await client.readRemoteFile(blockID: route.blockID, path: path)
                guard let self, self.running[id] != nil else { return }
                let type = Self.mimeType(for: path)
                let response = URLResponse(url: url, mimeType: type.mime, expectedContentLength: bytes.count, textEncodingName: type.encoding)
                urlSchemeTask.didReceive(response)
                urlSchemeTask.didReceive(bytes)
                urlSchemeTask.didFinish()
            } catch {
                guard let self, self.running[id] != nil else { return }
                urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist, userInfo: [NSLocalizedDescriptionKey: error.localizedDescription]))
            }
            self?.running[id] = nil
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
        // A stopped task must not be answered any more.
        running.removeValue(forKey: ObjectIdentifier(urlSchemeTask))?.cancel()
    }
}

// MARK: - Showing and saving

extension DeckStore {
    /// Links in the conversation on screen name files of a remote host.
    var linksNameRemoteFiles: Bool {
        activePendingTab == nil && !activeThreadIsLocal
    }

    /// The remote file a link of the conversation on screen names, when it names one.
    func remoteFileRef(forLink url: URL) -> DeckRemoteFileRef? {
        guard linksNameRemoteFiles, let raw = DeckLinkMenuItem.path(of: url), let blk = selectedBlock else { return nil }
        let path = DeckPreviewTarget.parse(raw).path
        guard !path.isEmpty else { return nil }
        return DeckRemoteFileRef(hostID: selectedHostID, blockID: blk.block_id, path: path)
    }

    private var remoteHostName: String {
        hosts.first { $0.id == selectedHostID }?.config.name ?? "远端主机"
    }

    /// Why a remote file could not be read, said for the side panel.
    private func remoteReadFailure(_ error: Error, blockID: String) -> String {
        if !serverSupports(DeckServerFeatureName.fileBytes, blockID: blockID) {
            return "\(remoteHostName) 上的 Fugue Server 版本较旧，更新后才能预览远端文件。"
        }
        return "读取文件失败：\(error.localizedDescription)"
    }

    /// A file of the remote host on screen: an image as itself, a page rendered, text as text,
    /// anything else as a note with 下载.
    func openRemoteFileInPreview(path: String, line: Int?) async {
        let name = DeckRemotePath.name(of: path)
        guard let blk = selectedBlock, let client = connectedClient(hostID: selectedHostID) else {
            showPreview(.unavailable(title: name, reason: "未连接到远端主机。", path: nil))
            return
        }
        let ref = DeckRemoteFileRef(hostID: selectedHostID, blockID: blk.block_id, path: path)
        let ext = DeckRemotePath.pathExtension(path)
        do {
            if DeckRemotePath.rendersAsPage(path) {
                // Its absolute path first: the page's relative links resolve against it.
                let (chunk, _) = try await client.readFileChunk(blockID: blk.block_id, path: path, offset: 0, length: 1)
                guard let url = DeckRemoteFileSchemeHandler.shared.url(store: self, hostID: selectedHostID, hostName: remoteHostName,
                                                                         blockID: blk.block_id, path: chunk.path) else {
                    throw DeckRemoteFileError.badReply
                }
                showPreview(.web(url), remote: ref)
            } else if DeckPreviewTarget.isImage(path) {
                let (resolved, bytes) = try await client.readRemoteFile(blockID: blk.block_id, path: path)
                let local = try Self.cacheRemoteFile(bytes, hostID: selectedHostID, path: resolved)
                showPreview(.image(path: local.path), remote: ref)
            } else if DeckPreviewTarget.fileExtensions.contains(ext) || ext.isEmpty {
                let maxBytes: UInt64 = 1024 * 1024
                let (chunk, bytes) = try await client.readFileChunk(blockID: blk.block_id, path: path, offset: 0, length: 512 * 1024)
                var data = bytes
                if !chunk.eof, chunk.size <= maxBytes {
                    data = try await client.readRemoteFile(blockID: blk.block_id, path: chunk.path).bytes
                }
                if data.prefix(8192).contains(0) {
                    showPreview(.unavailable(title: name, reason: "二进制文件，无法以文本预览，可以下载到本机。", path: nil), remote: ref)
                    return
                }
                var text = String(decoding: data, as: UTF8.self)
                let truncated = chunk.size > UInt64(data.count)
                if truncated, let lastBreak = text.lastIndex(of: "\n") { text = String(text[..<lastBreak]) }
                let file = DeckFilePreview(rel_path: path, content: text, truncated: truncated, size: chunk.size)
                showPreview(.text(file: file, path: nil, line: line), remote: ref)
            } else {
                showPreview(.unavailable(title: name, reason: "这类文件无法在此预览，可以下载到本机。", path: nil), remote: ref)
            }
        } catch {
            if !serverSupports(DeckServerFeatureName.fileBytes, blockID: blk.block_id),
               !DeckPreviewTarget.isImage(path), !DeckRemotePath.rendersAsPage(path) {
                // An older server reads text files of the terminal's folder only (on Windows, by
                // absolute path too).
                await openWorkspaceTextInPreview(client: client, blockID: blk.block_id, relPath: path, line: line)
                return
            }
            showPreview(.unavailable(title: name, reason: remoteReadFailure(error, blockID: blk.block_id), path: nil))
        }
    }

    private func openWorkspaceTextInPreview(client: DeckServerClient, blockID: String, relPath: String, line: Int?) async {
        do {
            let file = try await client.readWorkspaceFile(blockID: blockID, relPath: relPath)
            showPreview(.text(file: file, path: nil, line: line))
        } catch {
            showPreview(.unavailable(title: DeckRemotePath.name(of: relPath), reason: "读取文件失败：\(error.localizedDescription)", path: nil))
        }
    }

    /// A remote image kept on this Mac while it shows, one folder per host and path.
    static func cacheRemoteFile(_ bytes: Data, hostID: String, path: String) throws -> URL {
        var hasher = Hasher()
        hasher.combine(hostID)
        hasher.combine(path)
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("FugueAgents-remote-files", isDirectory: true)
            .appendingPathComponent(String(UInt(bitPattern: hasher.finalize()), radix: 36), isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(DeckRemotePath.name(of: path))
        try bytes.write(to: file, options: .atomic)
        return file
    }

    /// Where a download named `name` goes: the Downloads folder, under a free name (`shot 2.png`).
    static func downloadDestination(named name: String, in folder: URL) -> URL {
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var candidate = folder.appendingPathComponent(name)
        var n = 2
        while FileManager.default.fileExists(atPath: candidate.path)
                || FileManager.default.fileExists(atPath: candidate.appendingPathExtension("download").path) {
            candidate = folder.appendingPathComponent(ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
            n += 1
        }
        return candidate
    }

    /// Saves a remote file in the Downloads folder, saying how it goes in a toast.
    public func downloadRemoteFile(_ ref: DeckRemoteFileRef) {
        guard let client = connectedClient(hostID: ref.hostID) else {
            showToast("未连接到远端主机，无法下载")
            return
        }
        let downloads = downloadsFolderOverride
            ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
        let destination = Self.downloadDestination(named: ref.name, in: downloads)
        showToast("正在下载 \(ref.name)…", seconds: 60)
        Task {
            var lastShown = Date()
            do {
                try await client.downloadRemoteFile(blockID: ref.blockID, path: ref.path, to: destination) { [weak self] done, total in
                    guard let self, total > 0, Date().timeIntervalSince(lastShown) > 0.5 else { return }
                    lastShown = Date()
                    let percent = Int(Double(done) * 100 / Double(total))
                    self.showToast("正在下载 \(ref.name)… \(percent)%", seconds: 60)
                }
                showToast("已下载到「下载」：\(destination.lastPathComponent)", seconds: 4)
                if downloadsFolderOverride == nil {
                    // The Dock's Downloads stack bounces, as it does for a browser's download.
                    DistributedNotificationCenter.default().post(name: Notification.Name("com.apple.DownloadFileFinished"), object: destination.path)
                }
            } catch {
                let reason = serverSupports(DeckServerFeatureName.fileBytes, blockID: ref.blockID)
                    ? error.localizedDescription
                    : "远端的 Fugue Server 版本较旧，需要更新"
                showToast("下载失败：\(reason)", seconds: 5)
            }
        }
    }
}
