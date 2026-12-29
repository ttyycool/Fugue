import AppKit
import XCTest
@testable import FugueDeck

/// 在 Finder 中显示 in the menu of a file path: which file or folder each way of writing a path
/// names, greyed when there is none, and not there at all for a conversation on a remote host.
@MainActor
final class DeckFinderRevealTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("deck-finder-\(UUID().uuidString)").standardizedFileURL
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    @discardableResult
    private func file(_ name: String) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x\n".utf8).write(to: url)
        return url
    }

    /// What is at the place `raw` names, without looking for it by name. Compared by path: a
    /// folder's URL may or may not end in `/`.
    private func found(_ raw: String, cwd: String? = nil) -> String? {
        guard case .there(let found) = DeckPathPlace.of(raw, cwd: cwd ?? folder.path) else { return nil }
        return Self.describe(DeckFinderReveal(path: found.path))
    }

    private static func describe(_ reveal: DeckFinderReveal?) -> String? {
        switch reveal {
        case .file(let url): return "file \(url.path)"
        case .folder(let url): return "folder \(url.path)"
        case nil: return nil
        }
    }

    // MARK: - Ways of writing a path

    func testAnAbsolutePath() throws {
        let url = try file("a.swift")
        XCTAssertEqual(found(url.path, cwd: ""), "file \(url.path)")
    }

    func testAHomeRelativePath() throws {
        XCTAssertEqual(found("~", cwd: ""), "folder \(NSHomeDirectory())")
        // From the home folder to the test's own, so nothing is written in the home folder.
        let url = try file("a.swift")
        let up = String(repeating: "../", count: (NSHomeDirectory() as NSString).pathComponents.count - 1)
        XCTAssertEqual(found("~/" + up + url.path.dropFirst(), cwd: ""), "file \(url.path)")
    }

    func testARelativePathIsInTheConversationsFolder() throws {
        let url = try file("Sources/a.swift")
        XCTAssertEqual(found("Sources/a.swift"), "file \(url.path)")
        XCTAssertEqual(found("./Sources/a.swift"), "file \(url.path)")
        try file("Sources/UI/b.swift")
        XCTAssertEqual(found("../a.swift", cwd: folder.path + "/Sources/UI"), "file \(url.path)")
        XCTAssertNil(found("Sources/a.swift", cwd: ""), "no folder to look in")
        XCTAssertEqual(DeckPathPlace.of("a.swift:3", cwd: folder.path), .shortened("a.swift", line: 3), "to be looked for by name")
    }

    func testALineNumberIsNotPartOfThePath() throws {
        let url = try file("a.swift")
        XCTAssertEqual(found("a.swift:12"), "file \(url.path)")
        XCTAssertEqual(found("a.swift:12:5"), "file \(url.path)")
        XCTAssertEqual(found("a.swift#L10-L20"), "file \(url.path)")
        XCTAssertEqual(found(url.path + ":12:5", cwd: ""), "file \(url.path)")
        let numbered = try file("run-10:30")
        XCTAssertEqual(found("run-10:30"), "file \(numbered.path)", "a file that has the number in its name")
    }

    func testSpacesAndChinese() throws {
        let url = try file("设计 文档/第 1 版.md")
        XCTAssertEqual(found("设计 文档/第 1 版.md"), "file \(url.path)")
        XCTAssertEqual(found("设计 文档/第 1 版.md:3"), "file \(url.path)")
        XCTAssertEqual(found("设计 文档"), "folder \(url.deletingLastPathComponent().path)")
    }

    /// Quotes, `$()`, `;`, a line break: characters of the name, wherever the path came from.
    func testSpecialCharactersAreOnlyCharacters() throws {
        let (store, shown) = store()
        for name in ["it's \"here\".txt", "$(touch pwned).txt", "`touch pwned`.txt", "a; touch pwned; b.txt", "a & b | c.txt",
                     "two\nlines.txt", "100% #1?.txt", "-rf", "back\\slash.txt"] {
            let url = try file(name)
            XCTAssertEqual(found(name), "file \(url.path)", name)
            let link = try XCTUnwrap(DeckMarkdownLinks.pathURL(url.path), name)
            store.performLinkMenuItem(.revealInFinder, url: link)
            XCTAssertEqual(shown().last, "file \(url.path)", name)
            store.performLinkMenuItem(.revealInFinder, url: url)
            XCTAssertEqual(shown().last, "file \(url.path)", "file:// \(name)")
        }
        XCTAssertEqual(shown().count, 18)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path + "/pwned"))
        XCTAssertNil(found("a\0.txt"))
    }

    func testAFileLink() throws {
        let (store, shown) = store()
        let url = try file("a b.swift")
        for link in [url.absoluteString, url.absoluteString + "#L3", url.absoluteString.replacingOccurrences(of: "file://", with: "file://localhost")] {
            let before = shown().count
            store.performLinkMenuItem(.revealInFinder, url: try XCTUnwrap(URL(string: link)))
            XCTAssertEqual(shown().dropFirst(before), ["file \(url.path)"], link)
        }
        let elsewhere = url.absoluteString.replacingOccurrences(of: "file://", with: "file://devbox")
        XCTAssertFalse(store.mayRevealInFinder(try XCTUnwrap(URL(string: elsewhere))), "another machine's file")
        XCTAssertEqual(found(url.absoluteString), "file \(url.path)", "written out")
    }

    // MARK: - Files, folders, nothing

    func testAFolderOpensAndAPackageIsSelected() throws {
        try file("Sources/a.swift")
        XCTAssertEqual(found("Sources"), "folder \(folder.path)/Sources")
        XCTAssertEqual(found("Sources/"), "folder \(folder.path)/Sources")
        try file("Some.app/Contents/Info.plist")
        XCTAssertEqual(found("Some.app"), "file \(folder.path)/Some.app", "an app is a file to Finder")
    }

    /// The folder it would be in is there: that one is not opened instead.
    func testAMissingFileIsGreyedAndOpensNothing() throws {
        let (store, shown) = store()
        let there = try file("Sources/a.swift")
        XCTAssertNil(found("Sources/b.swift"))
        XCTAssertNil(found("D:/repos/a.swift"), "a Windows path")
        XCTAssertNil(found(""))

        let missing = there.deletingLastPathComponent().path + "/b.swift:4"
        let link = try XCTUnwrap(DeckMarkdownLinks.pathURL(missing))
        let menu = DeckLinkMenu.makeMenu(link, store: store)
        XCTAssertEqual(menu.items.map(\.title), ["在侧边栏打开", "复制路径", "在 Finder 中显示"])
        XCTAssertEqual(menu.items.map(\.isEnabled), [true, true, false])
        // Gone while the menu was open.
        store.performLinkMenuItem(.revealInFinder, url: link)
        XCTAssertEqual(shown(), [])
        XCTAssertEqual(store.toastMessage, "找不到文件：\(missing)")
    }

    // MARK: - The file the side panel opens

    /// What the side panel shows for `link`, once it has looked.
    private func opened(_ link: URL, in store: DeckStore) async throws -> String? {
        store.closePreview()
        XCTAssertTrue(store.openLinkInPreview(link))
        try await waitUntil { store.previewItem != nil }
        guard case .text(_, let path, _) = store.previewItem?.content else { return nil }
        return path.map { "file \(URL(fileURLWithPath: $0).standardizedFileURL.path)" }
    }

    private func waitUntil(_ done: () -> Bool) async throws {
        for _ in 0..<500 where !done() { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(done(), "timed out")
    }

    /// An agent often leaves out the folders a file is in. Of several with the name: one changed
    /// in the workspace, else the one with the shortest path.
    func testAFileNamedWithoutItsFoldersIsTheOneTheSidePanelOpens() async throws {
        let far = try file("Packages/Kit/Sources/Panel.swift")
        let near = try file("Sources/Panel.swift")
        let (store, shown) = store()
        for (name, expected) in [("Panel.swift", near), ("Panel.swift:12:5", near), ("./Panel.swift", near), ("Kit/Sources/Panel.swift", far)] {
            let link = try XCTUnwrap(DeckMarkdownLinks.pathURL(name))
            let item = try XCTUnwrap(DeckLinkMenu.makeItems(link, store: store).last)
            XCTAssertTrue(item.isEnabled, name)
            let before = shown().count
            store.performLinkMenuItem(.revealInFinder, url: link)
            try await waitUntil { shown().count > before }
            XCTAssertEqual(shown().last, "file \(expected.path)", name)
            let inSidePanel = try await opened(link, in: store)
            XCTAssertEqual(inSidePanel, shown().last, name)
        }

        // The workspace's index is there already (`@` was typed), and one of them was changed.
        store.mentionIndexByRoot[folder.path] = (Date(), DeckMentionIndex.build(root: folder.path))
        store.activeGitStatus.files = [DeckGitFileChange(status: "M", path: "Packages/Kit/Sources/Panel.swift")]
        let link = try XCTUnwrap(DeckMarkdownLinks.pathURL("Panel.swift"))
        store.performLinkMenuItem(.revealInFinder, url: link)
        XCTAssertEqual(shown().last, "file \(far.path)")
        let inSidePanel = try await opened(link, in: store)
        XCTAssertEqual(inSidePanel, shown().last)
    }

    /// The menu does not look through the workspace for a name: the item can be chosen, and says
    /// so when there is no such file.
    func testANameIsLookedForOnlyOnceChosen() async throws {
        try file("Sources/a.swift")
        let (store, shown) = store()
        for name in ["Gone.swift", "Sources/Gone.swift:4"] {
            let link = try XCTUnwrap(DeckMarkdownLinks.pathURL(name))
            XCTAssertEqual(DeckLinkMenu.makeItems(link, store: store).map(\.isEnabled), [true, true, true], name)
            store.toastMessage = nil
            store.performLinkMenuItem(.revealInFinder, url: link)
            try await waitUntil { store.toastMessage != nil }
            XCTAssertEqual(store.toastMessage, "找不到文件：\(name)")
        }
        XCTAssertEqual(shown(), [])
        // Nowhere to look by name: greyed.
        for path in [folder.path + "/Gone.swift", "../a.swift", "Sources/../b.swift", "~/no such file.swift", "D:/repos/a.swift"] {
            let link = try XCTUnwrap(DeckMarkdownLinks.pathURL(path))
            XCTAssertEqual(DeckLinkMenu.makeItems(link, store: store).map(\.isEnabled), [true, true, false], path)
        }
    }

    // MARK: - The menu

    func testTheItemComesAfterCopyPathAndShowsTheFile() throws {
        let (store, shown) = store()
        let url = try file("Sources/a.swift")
        let menu = DeckLinkMenu.makeMenu(try XCTUnwrap(DeckMarkdownLinks.pathURL("Sources/a.swift:12")), store: store)
        XCTAssertEqual(menu.items.map(\.title), ["在侧边栏打开", "复制路径", "在 Finder 中显示"])
        XCTAssertEqual(menu.items.last?.identifier?.rawValue, "Show in Finder", "the Terminal's name for it")
        XCTAssertTrue(menu.items.allSatisfy { $0.isEnabled && $0.image != nil && $0.keyEquivalent.isEmpty })
        let item = try XCTUnwrap(menu.items.last)
        _ = (try XCTUnwrap(item.target as? NSObject)).perform(try XCTUnwrap(item.action), with: item)
        XCTAssertEqual(shown(), ["file \(url.path)"])

        let page = DeckLinkMenu.makeMenu(try XCTUnwrap(URL(string: "https://example.com")), store: store)
        XCTAssertEqual(page.items.map(\.title), ["在侧边栏打开", "在浏览器中打开", "复制链接"])
    }

    /// A selectable text's own menu enables its items itself: the greyed one stays greyed.
    func testTheItemStaysGreyedInATextsOwnMenu() throws {
        _ = NSApplication.shared // A menu asks its items' targets through the app.
        let (store, _) = store()
        try file("a.swift")
        for (name, enabled) in [("a.swift", true), ("../b.swift", false)] {
            let menu = NSMenu()
            XCTAssertTrue(menu.autoenablesItems)
            DeckLinkMenu.merge(try XCTUnwrap(URL(string: name)), into: menu, store: store)
            menu.update()
            XCTAssertEqual(menu.items.map(\.isEnabled), [true, true, enabled], name)
        }
    }

    // MARK: - Remote hosts

    /// The same path is there on this Mac too: it is another file.
    func testNoItemForAConversationOnARemoteHost() throws {
        let url = try file("a.swift")
        let link = try XCTUnwrap(DeckMarkdownLinks.pathURL(url.path))
        func expectNone(_ store: DeckStore, _ shown: () -> [String], _ titles: [String], _ what: String) {
            XCTAssertEqual(DeckLinkMenu.makeItems(link, store: store).map(\.title), titles, what)
            store.performLinkMenuItem(.revealInFinder, url: link)
            XCTAssertEqual(shown(), [], what)
        }

        let (remote, remoteShown) = store(host: DeckHostConfig(id: "devbox", name: "devbox", isLocal: false, url: "", token: ""))
        XCTAssertFalse(remote.activeThreadIsLocal)
        expectNone(remote, remoteShown, ["在侧边栏打开", "下载", "复制路径"], "a remote host")

        let (viaFugue, viaFugueShown) = store(sessionHostID: "devbox")
        expectNone(viaFugue, viaFugueShown, ["在侧边栏打开", "复制路径"], "a session Fugue runs on a remote host")

        let (starting, startingShown) = store(host: DeckHostConfig(id: "devbox", name: "devbox", isLocal: false, url: "", token: ""))
        let tab = DeckPendingTab(hostID: "devbox", sessionID: "session:f", cwd: folder.path)
        starting.pendingTabs = [tab]
        starting.selectedPendingTabID = tab.id
        expectNone(starting, startingShown, ["在侧边栏打开", "复制路径"], "a tab being started on a remote host")

        let (local, _) = store()
        XCTAssertEqual(DeckLinkMenu.makeItems(link, store: local).map(\.title), ["在侧边栏打开", "复制路径", "在 Finder 中显示"])
    }

    /// A store showing an agent's tab in `folder`, whose Finder is a fake: what it was asked to show.
    private func store(host: DeckHostConfig = .localMac, sessionHostID: String? = nil) -> (DeckStore, shown: () -> [String]) {
        let store = DeckStore(autoStart: false)
        let block = DeckBlockSnapshot(
            block_id: "block:f", window_id: "window:f", session_id: "session:f", title: "Claude Code", label: nil,
            program_name: "claude", cwd: folder.path, cols: 80, rows: 24, pid: 1, foreground_group: 1,
            starting: false, exited: nil, output_seq: 1, statuses: [:]
        )
        let window = DeckWindowSnapshot(window_id: "window:f", session_id: "session:f", label: "f", focused_block_id: block.block_id, blocks: [block])
        var session = DeckSessionSnapshot(session_id: "session:f", label: "", cwd: folder.path, active_window_id: window.window_id, revision: 0, windows: [window])
        session.host_id = sessionHostID
        store.hosts = [DeckHostRuntime(config: host, isConnected: true, sessions: [session], allSessions: [session])]
        store.selectThread(hostID: host.id, sessionID: session.session_id, windowID: window.window_id)
        XCTAssertEqual(store.activeThreadCwd, folder.path)
        var shown: [String] = []
        store.showInFinder = { shown.append(Self.describe($0) ?? "") }
        return (store, { shown })
    }
}
