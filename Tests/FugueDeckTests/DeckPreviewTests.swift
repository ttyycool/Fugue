import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// Clicking a file path, an image or a web address in a reply shows it in the inspector's
/// Preview tab.
final class DeckPreviewTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("deck-preview-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: scratch)
    }

    // MARK: - Reading what was clicked

    func testAClickedPathKeepsItsLineNumberHoweverItIsWritten() {
        XCTAssertEqual(DeckPreviewTarget.parse("Sources/a.swift").path, "Sources/a.swift")
        XCTAssertNil(DeckPreviewTarget.parse("Sources/a.swift").line)
        XCTAssertEqual(DeckPreviewTarget.parse("Sources/a.swift:42").line, 42)
        XCTAssertEqual(DeckPreviewTarget.parse("Sources/a.swift:42").path, "Sources/a.swift")
        XCTAssertEqual(DeckPreviewTarget.parse("Sources/a.swift:42:7").line, 42, "the column follows the line")
        XCTAssertEqual(DeckPreviewTarget.parse("Sources/a.swift:42:7").path, "Sources/a.swift")
        XCTAssertEqual(DeckPreviewTarget.parse("a.swift#L10").line, 10)
        XCTAssertEqual(DeckPreviewTarget.parse("a.swift#L10-L20").line, 10, "a range opens at its first line")
        let fileURL = DeckPreviewTarget.parse("file:///tmp/a%20b.swift#L3")
        XCTAssertEqual(fileURL.path, "/tmp/a b.swift")
        XCTAssertEqual(fileURL.line, 3)
    }

    func testOnlyACodeSpanThatNamesAFileBecomesALink() {
        for path in ["Sources/a.swift", "a.swift:42", "~/notes/todo.md", "/etc/hosts", "Package.swift", "Makefile", "Dockerfile"] {
            XCTAssertTrue(DeckPreviewTarget.looksLikePath(path), "\(path) is a path")
        }
        for notPath in [
            "store.activeTranscript",     // a property, not a file
            "foo.bar",                    // an unknown ending
            "let x = 1",                  // spaces
            "https://example.com/a.md",   // an address
            "--verbose",                  // a flag
            "Sources/",                   // a folder
            ".swift",                     // no name
        ] {
            XCTAssertFalse(DeckPreviewTarget.looksLikePath(notPath), "\(notPath) is not a path")
        }
    }

    func testOnlySomethingWrittenAsAWebAddressBecomesAWebLink() {
        XCTAssertEqual(DeckPreviewTarget.webURL("https://example.com/a?b=1")?.absoluteString, "https://example.com/a?b=1")
        XCTAssertEqual(DeckPreviewTarget.webURL("www.example.com")?.absoluteString, "https://www.example.com", "a bare www. address gets https")
        XCTAssertNil(DeckPreviewTarget.webURL("README.md"), "a file name is not an address")
        XCTAssertNil(DeckPreviewTarget.webURL("mailto:a@b.com"))
        XCTAssertNil(DeckPreviewTarget.webURL("https://example.com a"))
    }

    func testImagesAreRecognisedByTheirEnding() {
        XCTAssertTrue(DeckPreviewTarget.isImage("shots/01-deck.PNG"))
        XCTAssertTrue(DeckPreviewTarget.isImage("a.svg"))
        XCTAssertFalse(DeckPreviewTarget.isImage("a.swift"))
    }

    // MARK: - Reading the file

    func testTextImagesAndBinariesEachComeBackAsWhatThePreviewCanShow() throws {
        let text = scratch.appendingPathComponent("notes.md")
        try "# Title\nbody\n".write(to: text, atomically: true, encoding: .utf8)
        guard case let .text(file, path, line) = DeckPreviewTarget.readLocal(path: text.path, displayPath: "notes.md", line: 2) else {
            return XCTFail("a text file should read as text")
        }
        XCTAssertEqual(file.content, "# Title\nbody\n")
        XCTAssertEqual(file.rel_path, "notes.md")
        XCTAssertFalse(file.truncated)
        XCTAssertEqual(path, text.path)
        XCTAssertEqual(line, 2)

        let image = scratch.appendingPathComponent("shot.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: image)
        XCTAssertEqual(DeckPreviewTarget.readLocal(path: image.path, displayPath: "shot.png", line: nil), .image(path: image.path))

        let binary = scratch.appendingPathComponent("a.bin")
        try Data([0x01, 0x00, 0x02]).write(to: binary)
        guard case let .unavailable(_, reason, _) = DeckPreviewTarget.readLocal(path: binary.path, displayPath: "a.bin", line: nil) else {
            return XCTFail("a binary cannot be shown as text")
        }
        XCTAssertTrue(reason.contains("二进制"), reason)

        guard case .unavailable = DeckPreviewTarget.readLocal(path: scratch.path, displayPath: "dir", line: nil) else {
            return XCTFail("a folder cannot be previewed")
        }
        guard case let .unavailable(_, missing, _) = DeckPreviewTarget.readLocal(
            path: scratch.appendingPathComponent("gone.txt").path, displayPath: "gone.txt", line: nil
        ) else {
            return XCTFail("a missing file says so")
        }
        XCTAssertTrue(missing.contains("找不到"), missing)
    }

    // MARK: - The Preview tab

    @MainActor
    func testOpeningAPreviewTakesOverTheInspectorAndClosingGivesItBack() throws {
        let store = DeckStore(autoStart: false)
        store.inspectorVisible = false
        store.inspectorTab = .changes

        let file = scratch.appendingPathComponent("a.txt")
        try "hello\n".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertTrue(store.openLinkInPreview(URL(fileURLWithPath: file.path)))
        XCTAssertEqual(store.inspectorTab, .preview)
        XCTAssertTrue(store.inspectorVisible, "a click opens the inspector when it is closed")
        guard case let .text(preview, _, _)? = store.previewItem?.content else {
            return XCTFail("the clicked file should be in the preview")
        }
        XCTAssertEqual(preview.content, "hello\n")

        store.closePreview()
        XCTAssertNil(store.previewItem)
        XCTAssertEqual(store.inspectorTab, .changes, "closing goes back to the tab that was open")
    }

    @MainActor
    func testAWebLinkOpensInThePreviewAndMailGoesToTheSystem() {
        let store = DeckStore(autoStart: false)
        XCTAssertTrue(store.openLinkInPreview(URL(string: "https://example.com")!))
        XCTAssertEqual(store.previewItem?.content, .web(URL(string: "https://example.com")!))

        XCTAssertFalse(
            store.openLinkInPreview(URL(string: "mailto:a@b.com")!),
            "mail is the system's to open, and the preview keeps what it had"
        )
        XCTAssertEqual(store.previewItem?.content, .web(URL(string: "https://example.com")!))
    }

    @MainActor
    func testAPathLinkFromAReplyCarriesThePathThroughItsScheme() throws {
        let store = DeckStore(autoStart: false)
        let file = scratch.appendingPathComponent("a b.txt")
        try "x\n".write(to: file, atomically: true, encoding: .utf8)
        let url = try XCTUnwrap(DeckMarkdownLinks.pathURL(file.path + ":1"))
        XCTAssertEqual(url.scheme, DeckPreviewTarget.pathLinkScheme)
        XCTAssertTrue(store.openLinkInPreview(url))
        guard case let .text(_, path, line)? = store.previewItem?.content else {
            return XCTFail("the path link should open the file")
        }
        XCTAssertEqual(path, file.path)
        XCTAssertEqual(line, 1)
    }

    @MainActor
    func testAnUnknownAbsolutePathSaysWhyItCannotBeShown() {
        let store = DeckStore(autoStart: false)
        store.openPathInPreview("/definitely/not/here.swift")
        guard case let .unavailable(title, _, _)? = store.previewItem?.content else {
            return XCTFail("a missing file still opens the preview, with the reason")
        }
        XCTAssertEqual(title, "here.swift")
    }

    // MARK: - Links in a reply

    /// Renders the pane on its own into `FUGUE_DECK_SNAPSHOT_DIR`, for looking at the layout
    /// without clicking around the real window.
    @MainActor
    func testPreviewPaneSnapshots() throws {
        guard let dir = ProcessInfo.processInfo.environment["FUGUE_DECK_SNAPSHOT_DIR"], !dir.isEmpty else {
            throw XCTSkip("set FUGUE_DECK_SNAPSHOT_DIR")
        }
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        NSApplication.shared.setActivationPolicy(.accessory)
        NSApp.appearance = NSAppearance(named: .darkAqua)
        let store = DeckStore(autoStart: false)

        func shoot(_ content: DeckPreviewContent, _ name: String, wait: TimeInterval = 0.5) {
            store.showPreview(content)
            let item = store.previewItem!
            let view = DeckPreviewPane(store: store, item: item, palette: .dark)
                .frame(width: 460, height: 620)
                .background(DeckPalette.dark.inspectorBg)
                .preferredColorScheme(.dark)
            let hosting = NSHostingView(rootView: AnyView(view))
            hosting.frame = NSRect(x: 0, y: 0, width: 460, height: 620)
            let win = NSWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            win.appearance = NSAppearance(named: .darkAqua)
            win.contentView = hosting
            win.layoutIfNeeded()
            RunLoop.current.run(until: Date(timeIntervalSinceNow: wait))
            hosting.layoutSubtreeIfNeeded()
            guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { return XCTFail(name) }
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            try? rep.representation(using: NSBitmapImageRep.FileType.png, properties: [:])?
                .write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
        }

        let repo = FileManager.default.currentDirectoryPath
        shoot(DeckPreviewTarget.readLocal(path: repo + "/Sources/FugueDeck/Core/DeckPreview.swift", displayPath: "Sources/FugueDeck/Core/DeckPreview.swift", line: 137), "pane-text.png")
        shoot(DeckPreviewTarget.readLocal(path: repo + "/AGENTS.md", displayPath: "AGENTS.md", line: nil), "pane-markdown.png")
        shoot(.image(path: repo + "/Tests/Regression/baselines/activity.png"), "pane-image.png")
        shoot(.unavailable(title: "a.bin", reason: "二进制文件，无法以文本预览。", path: repo + "/a.bin"), "pane-unavailable.png")
        shoot(.web(URL(string: "https://example.com")!), "pane-web.png", wait: 6)
    }

    func testAReplyLinksItsFilePathsAndAddressesAndLeavesCodeAlone() {
        var text = AttributedString("see ")
        var code = AttributedString("Sources/a.swift:12")
        code.inlinePresentationIntent = .code
        text += code
        var prop = AttributedString(" and ")
        text += prop
        prop = AttributedString("store.activeTranscript")
        prop.inlinePresentationIntent = .code
        text += prop
        text += AttributedString(" at https://example.com/x")

        DeckMarkdownLinks.addLinks(to: &text, accent: .blue)

        var linked: [String: String] = [:]
        for run in text.runs where run.link != nil {
            linked[String(text[run.range].characters)] = run.link?.absoluteString
        }
        XCTAssertEqual(linked["Sources/a.swift:12"], "deck-path:Sources/a.swift:12")
        XCTAssertEqual(linked["https://example.com/x"], "https://example.com/x")
        XCTAssertNil(linked["store.activeTranscript"], "a property name is not a file")
    }
}

/// The pointing hand shows over a link inside a reply's text and nowhere else in it.
final class DeckLinkCursorTests: XCTestCase {
    func testTheLinkUnderThePointerIsFoundAndPlainTextIsNot() throws {
        var attributed = try AttributedString(
            markdown: "open `Sources/FugueDeck/UI/DeckComposerView.swift` please",
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        )
        DeckMarkdownLinks.addLinks(to: &attributed, accent: .blue)
        let layout = try XCTUnwrap(DeckLinkLayout(attributed, fontSize: 13.8, weight: .regular))

        // "open " is about 32 pt wide; the path follows on the first line, "please" after it.
        XCTAssertNil(layout.link(at: CGPoint(x: 8, y: 8), width: 600, lineSpacing: 4.5), "over \"open\"")
        // The link itself: what a right-click there opens the menu of.
        XCTAssertEqual(layout.link(at: CGPoint(x: 120, y: 8), width: 600, lineSpacing: 4.5),
                       DeckMarkdownLinks.pathURL("Sources/FugueDeck/UI/DeckComposerView.swift"), "over the path")
        XCTAssertNil(layout.link(at: CGPoint(x: 590, y: 8), width: 600, lineSpacing: 4.5), "past the end of the line")
        XCTAssertNil(layout.link(at: CGPoint(x: 120, y: 80), width: 600, lineSpacing: 4.5), "below the text")
        // Narrow: the path wraps onto its own line, the second one.
        XCTAssertNotNil(layout.link(at: CGPoint(x: 40, y: 28), width: 200, lineSpacing: 4.5))

        XCTAssertNil(DeckLinkLayout(AttributedString("no links here"), fontSize: 13.8, weight: .regular),
                     "a text without links gets no hover tracking")
    }
}

/// `fugue open URL`: Deck shows the page in its side panel and says so over its socket, or says
/// no so the command opens the browser.
final class DeckOpenURLTests: XCTestCase {
    private static func outcome(_ result: Result<Bool, DeckOpenURLError>) -> String {
        switch result {
        case .success(let shown): return shown ? "shown" : "waiting"
        case .failure(let error): return error.message
        }
    }

    @MainActor
    func testThePageBelongsToItsConversationAndIsReusedByName() throws {
        let store = DeckStore(autoStart: false)
        let local = DeckHostConfig.localMac.id
        let hostIndex = try XCTUnwrap(store.hosts.firstIndex { $0.config.isLocal })
        func window(_ name: String) -> DeckWindowSnapshot {
            let block = DeckBlockSnapshot(
                block_id: "block:\(name)", window_id: "window:\(name)", session_id: "session:s", title: "Claude Code", label: nil,
                program_name: "claude", cwd: "/tmp", cols: 80, rows: 24, pid: 1, foreground_group: 1,
                starting: false, exited: nil, output_seq: 1, statuses: [:]
            )
            return DeckWindowSnapshot(window_id: "window:\(name)", session_id: "session:s", label: name, focused_block_id: block.block_id, blocks: [block])
        }
        let first = window("a"), second = window("b")
        let session = DeckSessionSnapshot(session_id: "session:s", label: "s", cwd: "/tmp", active_window_id: first.window_id, revision: 1, windows: [first, second])
        store.hosts[hostIndex].sessions = [session]
        store.hosts[hostIndex].allSessions = [session]
        store.hosts[hostIndex].isConnected = true
        let firstBlock = "block:a", secondBlock = "block:b"
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:5173/preview?x=1"))

        XCTAssertEqual(Self.outcome(store.openURLFromTerminal(url, reuseKey: nil, blockID: firstBlock, windowShown: false)),
                       "no Fugue Agents window is open")
        XCTAssertEqual(Self.outcome(store.openURLFromTerminal(url, reuseKey: nil, blockID: "block:unknown", windowShown: true)),
                       "no conversation in Fugue Agents goes with this terminal")

        // Opened from the conversation on screen: shows at once, the side panel opens.
        store.selectThread(hostID: local, sessionID: first.session_id, windowID: first.window_id)
        store.inspectorVisible = false
        store.inspectorTab = .files
        XCTAssertEqual(Self.outcome(store.openURLFromTerminal(url, reuseKey: "studio-1", blockID: firstBlock, windowShown: true)), "shown")
        XCTAssertEqual(store.previewItem?.content, .web(url))
        XCTAssertTrue(store.inspectorVisible)
        XCTAssertEqual(store.inspectorTab, .preview)
        let shownID = try XCTUnwrap(store.previewItem?.id)

        // Another conversation: no preview there, its tab is the shared choice.
        store.selectThread(hostID: local, sessionID: second.session_id, windowID: second.window_id)
        XCTAssertNil(store.previewItem)
        XCTAssertEqual(store.inspectorTab, .files)
        // A page for the first conversation arrives meanwhile: it waits there.
        let editor = try XCTUnwrap(URL(string: "http://127.0.0.1:5173/studio"))
        XCTAssertEqual(Self.outcome(store.openURLFromTerminal(editor, reuseKey: "studio-1", blockID: firstBlock, windowShown: true)), "waiting")
        XCTAssertNil(store.previewItem)

        // Back: the first conversation's page, the same one (same name, not reloaded).
        store.inspectorVisible = false
        store.selectThread(hostID: local, sessionID: first.session_id, windowID: first.window_id)
        store.revealPreviewOpenedMeanwhile()
        XCTAssertEqual(store.previewItem?.id, shownID)
        XCTAssertEqual(store.previewItem?.content, .web(url))
        XCTAssertEqual(store.inspectorTab, .preview)
        XCTAssertTrue(store.inspectorVisible, "the side panel opens for the page that arrived")

        // Leaving the preview for Changes there is remembered per conversation.
        store.inspectorTab = .changes
        store.selectThread(hostID: local, sessionID: second.session_id, windowID: second.window_id)
        XCTAssertEqual(Self.outcome(store.openURLFromTerminal(editor, reuseKey: nil, blockID: secondBlock, windowShown: true)), "shown")
        store.selectThread(hostID: local, sessionID: first.session_id, windowID: first.window_id)
        XCTAssertEqual(store.inspectorTab, .changes)
        XCTAssertNotNil(store.previewItem, "still there, one click away")
        store.selectThread(hostID: local, sessionID: second.session_id, windowID: second.window_id)
        XCTAssertEqual(store.inspectorTab, .preview)
        XCTAssertEqual(store.previewItem?.content, .web(editor))
    }

    func testTheSocketAnswersWithWhatTheHandlerDid() throws {
        // As Fugue Agents does at launch (`FugueDeckApp.init`): a client that hangs up before its reply
        // is an error on that write, not the end of the process.
        signal(SIGPIPE, SIG_IGN)
        // In a folder of this user's, as `/tmp/fugue-<uid>` is (`/tmp` itself is root's).
        let dir = "/tmp/fdk-test-\(getpid())"
        mkdir(dir, 0o700)
        let path = dir + "/deck.sock"
        defer { unlink(path); rmdir(dir) }
        let seen = LockedBox<[DeckOpenURLListener.Request]>([])
        let listener = DeckOpenURLListener(path: path) { request in
            seen.mutate { $0.append(request) }
            return request.url.host == "refuse" ? .failure(DeckOpenURLError("nope")) : .success(true)
        }
        XCTAssertTrue(listener.start())
        defer { listener.stop() }
        XCTAssertFalse(DeckOpenURLListener(path: path) { _ in .success(true) }.start(), "a second Deck leaves the live socket alone")

        func ask(_ line: String) throws -> [String: Any] {
            let reply = try XCTUnwrap(Self.exchange(line + "\n", path: path))
            return try XCTUnwrap(JSONSerialization.jsonObject(with: reply) as? [String: Any])
        }
        XCTAssertEqual(try ask(#"{"op":"open_url","url":"https://example.com/a","id":"k","block_id":"block:B"}"#)["ok"] as? Bool, true)
        let refused = try ask(#"{"op":"open_url","url":"https://refuse/x"}"#)
        XCTAssertEqual(refused["ok"] as? Bool, false)
        XCTAssertEqual(refused["error"] as? String, "nope")
        XCTAssertEqual(try ask(#"{"op":"open_url","url":"javascript:alert(1)"}"#)["ok"] as? Bool, false)
        XCTAssertEqual(seen.value.map(\.url.absoluteString), ["https://example.com/a", "https://refuse/x"])
        XCTAssertEqual(seen.value.first?.id, "k")
        XCTAssertEqual(seen.value.first?.blockID, "block:B")

        listener.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: path), "the socket goes when Deck quits")
    }

    private static func exchange(_ line: String, path: String) -> Data? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard connected == 0 else { return nil }
        let out = Array(line.utf8)
        guard write(fd, out, out.count) == out.count else { return nil }
        var reply = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while true {
            let n = read(fd, &buffer, buffer.count)
            guard n > 0 else { break }
            reply.append(contentsOf: buffer[0..<n])
            if let newline = reply.firstIndex(of: 0x0A) { return reply.prefix(upTo: newline) }
        }
        return reply.isEmpty ? nil : reply
    }
}

final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.lock(); defer { lock.unlock() }; return stored }
    func mutate(_ body: (inout Value) -> Void) { lock.lock(); body(&stored); lock.unlock() }
}
