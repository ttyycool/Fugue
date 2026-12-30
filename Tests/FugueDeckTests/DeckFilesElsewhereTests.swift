import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// The Files tab taken to a folder other than the conversation's: by its path, a file's path, the
/// folder above; on this Mac and on a remote host, whose paths are that machine's.
@MainActor
final class DeckFilesElsewhereTests: XCTestCase {
    private var root: URL!
    private var project: String { root.path + "/project" }

    override func setUp() async throws {
        // `/tmp`, as people write it: a link to `/private/tmp`.
        root = URL(fileURLWithPath: "/tmp/deck-files-\(UUID().uuidString.prefix(8))")
        for file in ["project/README.md", "project/src/main.swift", "成片 (终版)/展示 1.mp4", "成片 (终版)/notes.txt", "成片 (终版)/.hidden", "成片 (终版)/.DS_Store"] {
            let url = root.appendingPathComponent(file)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x\n".utf8).write(to: url)
        }
        try FileManager.default.createDirectory(atPath: root.path + "/成片 (终版)/old", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: root.path + "/成片 (终版)/project link", withDestinationPath: project)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func store(host: DeckHostConfig = .localMac, sessionHostID: String? = nil, cwd: String? = nil) -> DeckStore {
        let project = cwd ?? project
        let store = DeckStore(autoStart: false)
        var sessions: [DeckSessionSnapshot] = []
        for id in ["a", "b"] {
            let block = DeckBlockSnapshot(
                block_id: "block:\(id)", window_id: "window:\(id)", session_id: "session:\(id)", title: "Claude Code", label: nil,
                program_name: "claude", cwd: project, cols: 80, rows: 24, pid: 1, foreground_group: 1,
                starting: false, exited: nil, output_seq: 1, statuses: [:]
            )
            let window = DeckWindowSnapshot(window_id: "window:\(id)", session_id: "session:\(id)", label: id, focused_block_id: block.block_id, blocks: [block])
            var session = DeckSessionSnapshot(session_id: "session:\(id)", label: "", cwd: project, active_window_id: window.window_id, revision: 0, windows: [window])
            session.host_id = sessionHostID
            sessions.append(session)
        }
        store.hosts = [DeckHostRuntime(config: host, isConnected: true, sessions: sessions, allSessions: sessions)]
        store.selectThread(hostID: host.id, sessionID: "session:a", windowID: "window:a")
        return store
    }

    private func names(_ store: DeckStore) -> [String]? { store.filesElsewhere?.entries.map(\.name) }

    // MARK: - Going there

    func testAFoldersPathShowsThatFolderAndNothingElseChanges() async throws {
        let store = store()
        XCTAssertTrue(store.filesCanGoElsewhere)
        XCTAssertNil(store.filesElsewhere)
        store.inspectorFilterText = "main"
        let problem = await store.openFiles(at: "  \(root.path)/成片 (终版)/ \n")
        XCTAssertNil(problem)
        XCTAssertEqual(store.filesFolder, root.path + "/成片 (终版)")
        // In the user's own order, so by kind only.
        let listed = try XCTUnwrap(store.filesElsewhere?.entries)
        XCTAssertEqual(listed.map(\.is_dir), [true, true, false, false, false], "folders first")
        XCTAssertEqual(Set(listed.prefix(2).map(\.name)), ["old", "project link"], "a link to one among them")
        XCTAssertEqual(Set(listed.suffix(3).map(\.name)), [".hidden", "notes.txt", "展示 1.mp4"])
        XCTAssertEqual(listed.last?.size, 2)
        XCTAssertNil(store.filesElsewhere?.problem)
        XCTAssertEqual(store.inspectorFilterText, "")
        XCTAssertEqual(store.activeThreadCwd, project, "the conversation stays in its folder")
        XCTAssertEqual(store.effectiveComposerCwd, project)

        await store.showProjectFiles()
        XCTAssertNil(store.filesElsewhere)
        XCTAssertEqual(store.filesFolder, project)
    }

    func testAFilesPathMarksItInItsFolderAndItOpens() async throws {
        let store = store()
        let clip = root.path + "/成片 (终版)/展示 1.mp4"
        for typed in [clip, "'\(clip)'", "\"\(clip)\"", URL(fileURLWithPath: clip).absoluteString] {
            await store.showProjectFiles()
            let problem = await store.openFiles(at: typed)
            XCTAssertNil(problem, typed)
            XCTAssertEqual(store.filesFolder, root.path + "/成片 (终版)", typed)
            XCTAssertEqual(store.filesElsewhere?.marked, clip, typed)
            XCTAssertTrue(store.filesElsewhere?.entries.contains { $0.rel_path == clip } == true, typed)
        }
        XCTAssertNil(store.previewItem, "marked, not opened")
        await store.openWorkspaceFile(relPath: clip)
        XCTAssertEqual(store.previewItem?.content, .video(path: clip))
        await store.openWorkspaceFile(relPath: root.path + "/成片 (终版)/notes.txt")
        guard case .text(let file, let path, _) = store.previewItem?.content else { return XCTFail("the text file") }
        XCTAssertEqual(file.content, "x\n")
        XCTAssertEqual(path, root.path + "/成片 (终版)/notes.txt")

        // A file of the conversation's own folder is marked too.
        _ = await store.openFiles(at: project + "/README.md")
        XCTAssertEqual(store.filesElsewhere?.marked, project + "/README.md")
    }

    func testAPathThatIsNotThereSaysSoAndTheTabStays() async throws {
        let store = store()
        _ = await store.openFiles(at: root.path)
        for typed in [root.path + "/gone", "project", "", "D:/repos"] {
            let problem = await store.openFiles(at: typed)
            XCTAssertNotNil(problem, typed)
            XCTAssertEqual(store.filesFolder, root.path, typed)
        }
    }

    func testUpGoesAboveTheProjectAndBackIntoIt() async throws {
        let store = store()
        XCTAssertTrue(store.filesHaveParent)
        await store.openFilesParent()
        XCTAssertEqual(store.filesFolder, root.path)
        XCTAssertEqual(store.filesElsewhere?.marked, project, "the folder just left")
        XCTAssertEqual(Set(names(store) ?? []), ["project", "成片 (终版)"])
        await store.showFiles(in: project)
        XCTAssertNil(store.filesElsewhere, "the project's folder is the project again")
        await store.showFiles(in: "/")
        XCTAssertFalse(store.filesHaveParent)
        XCTAssertTrue(names(store)?.contains("tmp") == true)
        XCTAssertTrue(store.filesElsewhere?.entries.first { $0.name == "tmp" }?.is_dir == true, "a link to a folder is a folder")
    }

    /// A project under `/tmp`, a link: what its list names is what opens.
    func testTheProjectsOwnFilesOpen() async throws {
        let store = store()
        await store.loadWorkspaceDirectory(relPath: "")
        XCTAssertEqual(store.workspaceListing.entries.map(\.rel_path), ["src", "README.md"])
        XCTAssertEqual(store.workspaceListing.total, 2)
        await store.loadWorkspaceDirectory(relPath: "src")
        XCTAssertEqual(store.workspaceListing.entries.map(\.rel_path), ["src/main.swift"])
        XCTAssertEqual(store.filesFolder, project + "/src")
        await store.openWorkspaceFile(relPath: "src/main.swift")
        guard case .text(_, let path, _) = store.previewItem?.content else { return XCTFail("the file") }
        XCTAssertEqual(path, project + "/src/main.swift")
        await store.openFilesParent()
        XCTAssertNil(store.filesElsewhere, "up within the project stays in it")
        XCTAssertEqual(store.filesFolder, project)
    }

    /// Kept for each conversation, as its preview is.
    func testEachConversationKeepsItsOwn() async throws {
        let store = store()
        _ = await store.openFiles(at: root.path)
        store.selectThread(hostID: DeckHostConfig.localMac.id, sessionID: "session:b", windowID: "window:b")
        XCTAssertNil(store.filesElsewhere)
        XCTAssertEqual(store.filesFolder, project)
        store.selectThread(hostID: DeckHostConfig.localMac.id, sessionID: "session:a", windowID: "window:a")
        XCTAssertEqual(store.filesElsewhere?.folder, root.path)
    }

    /// An agent may give its folder with a `/` at the end.
    func testAProjectFolderWrittenWithASlashAtItsEnd() async throws {
        let store = store(cwd: project + "/")
        XCTAssertTrue(store.filesHaveParent)
        XCTAssertEqual(store.filesFolder, project)
        await store.openFilesParent()
        XCTAssertEqual(store.filesFolder, root.path)
        XCTAssertEqual(store.filesElsewhere?.marked, project)
        await store.showFiles(in: project)
        XCTAssertNil(store.filesElsewhere)
    }

    // MARK: - Folders that cannot be shown, or not whole

    func testAFolderWithoutPermissionSaysSo() async throws {
        let closed = root.path + "/closed"
        try FileManager.default.createDirectory(atPath: closed, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o000])
        let store = store()
        let problem = await store.openFiles(at: closed)
        XCTAssertNil(problem)
        XCTAssertEqual(store.filesElsewhere?.problem, "没有读取 \(closed) 的权限。")
        XCTAssertEqual(store.filesElsewhere?.isReading, false)
        XCTAssertTrue(store.filesHaveParent, "there is a way back")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: closed)
        try FileManager.default.removeItem(atPath: closed)
        await store.reloadFiles()
        XCTAssertEqual(store.filesElsewhere?.problem, "文件夹不存在：\(closed)")
    }

    func testAHugeFolderShowsItsBeginningTheMarkedFileAndWhatIsFiltered() async throws {
        let many = root.path + "/many"
        try FileManager.default.createDirectory(atPath: many, withIntermediateDirectories: true)
        for i in 0..<3_000 { XCTAssertEqual(close(open(many + String(format: "/f%05d.txt", i), O_CREAT | O_WRONLY, 0o644)), 0) }
        let store = store()
        _ = await store.openFiles(at: many + "/f02999.txt")
        XCTAssertEqual(store.filesElsewhere?.entries.count, DeckFolderReader.limit + 1)
        XCTAssertEqual(store.filesElsewhere?.entries.last?.name, "f02999.txt", "the marked one, past the end")
        XCTAssertEqual(store.filesElsewhere?.total, 3_000)
        XCTAssertEqual(store.filesElsewhere?.isCutShort, true)

        store.inspectorFilterText = "F0275"
        await store.filterFilesElsewhere()
        XCTAssertEqual(names(store), (2_750..<2_760).map { String(format: "f%05d.txt", $0) }, "found past what was listed")
        XCTAssertEqual(store.filesElsewhere?.isCutShort, false)
        store.inspectorFilterText = ""
        await store.filterFilesElsewhere()
        XCTAssertEqual(store.filesElsewhere?.total, 3_000, "all of it again")
    }

    /// Two folders asked for one after the other: the later one shows, whichever is read first.
    func testTheFolderAskedForLastShows() async throws {
        let store = store()
        async let first: Void = store.showFiles(in: root.path)
        async let second: Void = store.showFiles(in: root.path + "/成片 (终版)/old")
        _ = await (first, second)
        let shown = try XCTUnwrap(store.filesElsewhere)
        XCTAssertFalse(shown.isReading)
        XCTAssertEqual(shown.entries.allSatisfy { $0.rel_path.hasPrefix(shown.folder + "/") }, true)
    }

    // MARK: - Paths

    func testPathsOfBothKindsOfMachine() {
        XCTAssertEqual(DeckFolderPath.parent(of: "/a/b"), "/a")
        XCTAssertEqual(DeckFolderPath.parent(of: "/a"), "/")
        XCTAssertNil(DeckFolderPath.parent(of: "/"))
        XCTAssertEqual(DeckFolderPath.parent(of: #"D:\repos\x"#), #"D:\repos"#)
        XCTAssertEqual(DeckFolderPath.parent(of: #"D:\repos"#), #"D:\"#)
        XCTAssertNil(DeckFolderPath.parent(of: #"D:\"#))
        XCTAssertEqual(DeckFolderPath.parent(of: "/a/b/"), "/a")
        XCTAssertEqual(DeckFolderPath.parent(of: #"D:\repos\"#), #"D:\"#)
        XCTAssertNil(DeckFolderPath.parent(of: "//"))
        XCTAssertEqual(DeckFolderPath.trail("/home/me/a/", home: "/home/me").map(\.path), ["/home/me", "/home/me/a"])
        XCTAssertEqual(DeckFolderPath.join("/", "a"), "/a")
        XCTAssertEqual(DeckFolderPath.join("/a", "b"), "/a/b")
        XCTAssertEqual(DeckFolderPath.join(#"D:\repos"#, "x"), #"D:\repos\x"#)
        XCTAssertEqual(DeckFolderPath.join(#"D:\"#, "x"), #"D:\x"#)
        XCTAssertEqual(DeckFolderPath.trail("/home/me/a/b", home: "/home/me").map(\.name), ["~", "a", "b"])
        XCTAssertEqual(DeckFolderPath.trail("/home/me/a/b", home: "/home/me").map(\.path), ["/home/me", "/home/me/a", "/home/me/a/b"])
        XCTAssertEqual(DeckFolderPath.trail("/var/log", home: "/home/me").map(\.name), ["/", "var", "log"])
        XCTAssertEqual(DeckFolderPath.trail(#"D:\repos\x"#, home: nil).map(\.name), [#"D:\"#, "repos", "x"])
    }

    // MARK: - Remote hosts

    /// Not connected, or a session that this Mac's server runs elsewhere: the tab stays as it was,
    /// and never shows this Mac's folder of the same name.
    func testAMachineThatCannotBeAskedKeepsTheTabInTheProject() async throws {
        for store in [store(host: DeckHostConfig(id: "devbox", name: "devbox", isLocal: false, url: "", token: "")), store(sessionHostID: "devbox")] {
            XCTAssertFalse(store.filesCanGoElsewhere)
            XCTAssertFalse(store.filesHaveParent)
            let problem = await store.openFiles(at: root.path)
            XCTAssertNotNil(problem)
            XCTAssertNil(store.filesElsewhere)
        }
    }

    /// A session that this Mac's server runs elsewhere, or a tab being started on a remote host: this
    /// Mac has files at the same paths, and they are other files.
    func testAnotherMachinesFilesAreNotOpenedFromThisMac() async throws {
        let devbox = DeckHostConfig(id: "devbox", name: "devbox", isLocal: false, url: "", token: "")
        let clip = root.path + "/成片 (终版)/展示 1.mp4"
        let starting = store(host: devbox), startingHere = store()
        for (store, hostID) in [(starting, "devbox"), (startingHere, DeckHostConfig.localMac.id)] {
            let tab = DeckPendingTab(hostID: hostID, sessionID: "session:a", cwd: project)
            store.pendingTabs = [tab]
            store.selectedPendingTabID = tab.id
        }
        for (store, what) in [(store(sessionHostID: "devbox"), "a session run elsewhere"), (starting, "a tab being started there")] {
            for path in [clip, project + "/README.md", "README.md", "README.md:1", "main.swift"] {
                store.closePreview()
                XCTAssertTrue(store.openLinkInPreview(try XCTUnwrap(DeckMarkdownLinks.pathURL(path))))
                try expectOutOfReach(store, "\(what): \(path)")
            }
            for path in [clip, "README.md"] {
                store.closePreview()
                await store.openWorkspaceFile(relPath: path)
                try expectOutOfReach(store, "\(what), in Files: \(path)")
            }
        }
        // This Mac's own conversations open them as before, one being started too.
        for store in [store(), startingHere] {
            XCTAssertTrue(store.openLinkInPreview(try XCTUnwrap(DeckMarkdownLinks.pathURL(clip))))
            XCTAssertEqual(store.previewItem?.content, .video(path: clip))
        }
    }

    private func expectOutOfReach(_ store: DeckStore, _ what: String) throws {
        guard case .unavailable(_, let reason, let path) = store.previewItem?.content else {
            return XCTFail("\(what): \(String(describing: store.previewItem?.content))")
        }
        XCTAssertTrue(reason.contains("不在这台 Mac 上"), what)
        XCTAssertNil(path, "nothing of this Mac's to open in its app")
        XCTAssertNil(store.previewItem?.remote, "nothing to download")
    }

    func testARemoteHostsFoldersAreListedByItsServer() async throws {
        typealias Server = DeckTestFugueServer
        let server = try Server.startServer()
        defer { server.stop() }
        let store = DeckStore(autoStart: false, localControlDirectory: root.path)
        store.deckIsInFront = { false }
        defer { store.shutdownAllTransports() }
        let client = try await Server.connectedClient(server)
        defer { client.disconnect() }
        let created = try await client.rpcRaw(method: "session.create", params: [
            "cwd": project, "command": Server.rawInput(["/usr/bin/perl", "-e", "$| = 1; print \"\\e]7501;state=working:app=claude-code\\a\"; sleep 600;"]),
        ])
        let session = try XCTUnwrap(JSONSerialization.jsonObject(with: created) as? [String: Any])
        let sessionID = try XCTUnwrap(session["session_id"] as? String)
        let windowID = try XCTUnwrap((session["windows"] as? [[String: Any]])?.first?["window_id"] as? String)
        let hostID = await store.attachTestRemoteHost(name: "devbox", url: "http://127.0.0.1:\(server.port)", token: "tok")
        try await Server.waitUntil("listed") {
            await store.refreshHostState(id: hostID)
            return store.hosts.first { $0.id == hostID }?.sessions.contains { $0.session_id == sessionID } == true
        }
        store.selectThread(hostID: hostID, sessionID: sessionID, windowID: windowID)
        XCTAssertFalse(store.linksNameFilesOfThisMac)
        try await Server.waitUntil("folders can be asked for") { store.filesCanGoElsewhere }

        let folder = root.path + "/成片 (终版)"
        let problem = await store.openFiles(at: folder + "/notes.txt")
        XCTAssertNil(problem)
        XCTAssertEqual(store.filesFolder, folder)
        XCTAssertEqual(store.filesElsewhere?.marked, folder + "/notes.txt")
        XCTAssertEqual(names(store), ["old", "project link", "notes.txt", "展示 1.mp4"])
        XCTAssertEqual(store.filesElsewhere?.entries.first?.is_dir, true)
        // Hidden files show for a name with a dot, beside the names that have it further on.
        store.inspectorFilterText = "."
        await store.filterFilesElsewhere()
        XCTAssertEqual(Set(names(store) ?? []), ["old", "project link", ".hidden", ".DS_Store", "notes.txt", "展示 1.mp4"])
        store.inspectorFilterText = ".txt"
        await store.filterFilesElsewhere()
        XCTAssertTrue(names(store)?.contains("notes.txt") == true)
        store.inspectorFilterText = ""
        await store.filterFilesElsewhere()
        XCTAssertFalse(names(store)?.contains(".hidden") == true)

        // Up from a hidden folder: it is a folder in the list.
        try FileManager.default.createDirectory(atPath: folder + "/.config", withIntermediateDirectories: true)
        _ = await store.openFiles(at: folder + "/.config")
        await store.openFilesParent()
        XCTAssertEqual(store.filesElsewhere?.marked, folder + "/.config")
        XCTAssertEqual(store.filesElsewhere?.entries.first { $0.name == ".config" }?.is_dir, true)
        let gone = await store.openFiles(at: root.path + "/gone")
        XCTAssertEqual(gone, "那台机器上没有：\(root.path)/gone")

        await store.openWorkspaceFile(relPath: folder + "/notes.txt")
        guard case .text(let file, let path, _) = store.previewItem?.content else { return XCTFail("the text file") }
        XCTAssertEqual(file.content, "x\n")
        XCTAssertNil(path, "not a file of this Mac")
        XCTAssertEqual(store.previewItem?.remote?.hostID, hostID)
        // A remote video is offered for download, as before.
        await store.openWorkspaceFile(relPath: folder + "/展示 1.mp4")
        guard case .unavailable = store.previewItem?.content else { return XCTFail("the video") }
        XCTAssertNotNil(store.previewItem?.remote)

        await store.openFilesParent()
        XCTAssertEqual(store.filesFolder, root.path)
        await store.showProjectFiles()
        XCTAssertNil(store.filesElsewhere)
    }
}
