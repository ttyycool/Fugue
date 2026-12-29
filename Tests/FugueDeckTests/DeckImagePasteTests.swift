import AppKit
import XCTest
@testable import FugueDeck

/// Pasted images given to agents the way a person gives them: through the clipboard into a
/// terminal agent's input, or as temporary files for an agent that needs a path. The user's
/// clipboard comes back exactly as it was.
@MainActor
final class DeckImagePasteTests: XCTestCase {
    private var dir = ""

    override func setUp() async throws {
        dir = NSTemporaryDirectory() + "deck-image-paste-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        DeckPasteTempFiles.directoryOverride = dir + "/pasted"
    }

    override func tearDown() async throws {
        DeckPasteTempFiles.directoryOverride = nil
        DeckPasteTempFiles.terminalGrace = 300
        DeckPasteTempFiles.appServerGrace = 30
        try? FileManager.default.removeItem(atPath: dir)
    }

    private func pasteboard() -> NSPasteboard {
        let pb = NSPasteboard(name: NSPasteboard.Name("deck-paste-test-\(UUID().uuidString)"))
        pb.clearContents()
        return pb
    }

    /// Two items, several types each, one of them private to an app.
    private func fillLikeAUser(_ pb: NSPasteboard) {
        let first = NSPasteboardItem()
        first.setString("hello 你好", forType: .string)
        first.setData(Data("{\\rtf1 hello}".utf8), forType: .rtf)
        first.setData(Data([0, 1, 2, 3]), forType: NSPasteboard.PasteboardType("com.example.private"))
        let second = NSPasteboardItem()
        second.setData(DeckTestImages.png(width: 5, height: 5), forType: .png)
        pb.writeObjects([first, second])
    }

    private func image(_ id: String = "pasted-x-\(UUID().uuidString.prefix(4)).png", width: Int = 6) -> DeckPastedImage {
        DeckPastedImage(id: id, png: DeckTestImages.png(width: width, height: 4))
    }

    // MARK: - The clipboard

    func testASnapshotPutsBackEveryItemAndTypeInOrder() {
        let pb = pasteboard()
        fillLikeAUser(pb)
        let saved = DeckPasteboardSnapshot.take(pb)
        XCTAssertEqual(saved.items.count, 2)
        let types = saved.items[0].entries.map(\.type)
        for type in [NSPasteboard.PasteboardType.string.rawValue, NSPasteboard.PasteboardType.rtf.rawValue, "com.example.private"] {
            XCTAssertTrue(types.contains(type), type)
        }
        XCTAssertLessThan(types.firstIndex(of: NSPasteboard.PasteboardType.string.rawValue)!, types.firstIndex(of: "com.example.private")!)

        pb.clearContents()
        pb.setString("something else", forType: .string)
        XCTAssertTrue(saved.restore(to: pb))
        XCTAssertEqual(DeckPasteboardSnapshot.take(pb), saved)
        XCTAssertEqual(pb.pasteboardItems?.first?.string(forType: .string), "hello 你好")
        XCTAssertEqual(pb.pasteboardItems?.last?.data(forType: .png), DeckTestImages.png(width: 5, height: 5))

        // An empty clipboard stays empty.
        let empty = pasteboard()
        let none = DeckPasteboardSnapshot.take(empty)
        empty.setString("x", forType: .string)
        none.restore(to: empty)
        XCTAssertEqual(empty.pasteboardItems?.count ?? 0, 0)
    }

    func testALoanGivesTheClipboardBackUnlessTheUserCopiedMeanwhile() async {
        let pb = pasteboard()
        fillLikeAUser(pb)
        let before = DeckPasteboardSnapshot.take(pb)
        let png = DeckTestImages.png(width: 9, height: 3)

        let loan = await DeckClipboardLoan.lend(pb)
        loan.put(png: png)
        XCTAssertEqual(pb.data(forType: .png), png, "the image is what Ctrl+V reads")
        XCTAssertNotNil(pb.data(forType: .tiff), "also as TIFF")
        XCTAssertNotNil(pb.data(forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType")), "kept out of clipboard histories")
        XCTAssertTrue(loan.giveBack())
        XCTAssertEqual(DeckPasteboardSnapshot.take(pb), before)
        XCTAssertFalse(loan.giveBack(), "once")

        // The user copied something while the image was out: that stays.
        let second = await DeckClipboardLoan.lend(pb)
        second.put(png: png)
        pb.clearContents()
        pb.setString("copied by the user", forType: .string)
        XCTAssertFalse(second.giveBack())
        XCTAssertEqual(pb.string(forType: .string), "copied by the user")
    }

    func testOneLoanAtATime() async {
        let pb = pasteboard()
        pb.setString("mine", forType: .string)
        let first = await DeckClipboardLoan.lend(pb)
        first.put(png: DeckTestImages.png(width: 2, height: 2))
        var secondStarted = false
        let waiter = Task { @MainActor in
            let second = await DeckClipboardLoan.lend(pb)
            secondStarted = true
            // It saved what the first gave back, the user's text.
            second.giveBack()
            return pb.string(forType: .string)
        }
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(secondStarted, "waits while the first is out")
        first.giveBack()
        let seen = await waiter.value
        XCTAssertTrue(secondStarted)
        XCTAssertEqual(seen, "mine")
    }

    // MARK: - What each agent gets

    func testTheDeliveryPlanPerAgent() {
        for name in ["Claude Code", "claude", "Codex", "TRAE", "traex", "Antigravity", "agy"] {
            XCTAssertEqual(DeckImagePaste.route(agentName: name, isLocal: true), .clipboard, name)
        }
        // "Grok Build" is Cursor's CLI: Cursor's route.
        for name in ["cursor-agent", "Cursor", "Grok Build", "zsh", "aider", "Terminal"] {
            XCTAssertEqual(DeckImagePaste.route(agentName: name, isLocal: true), .tempFile, name)
        }
        // On another host the agent's paste key reads that host's clipboard, and a path here
        // means nothing there.
        XCTAssertNil(DeckImagePaste.route(agentName: "Claude Code", isLocal: false))
    }

    func testImagePlaceholdersAgentsShow() {
        let empty = DeckImagePaste.markers(in: "❯ \n────")
        let claude = DeckImagePaste.markers(in: "❯ [Image #1] \n────")
        XCTAssertTrue(claude.showsMore(than: empty))
        let claudeTwo = DeckImagePaste.markers(in: "  ⎿  [Image #1]\n❯ [Image #2] \n")
        XCTAssertTrue(claudeTwo.showsMore(than: DeckImagePaste.markers(in: "  ⎿  [Image #1]\n❯ \n")))
        XCTAssertTrue(DeckImagePaste.markers(in: "┃  [Image 1]").showsMore(than: empty), "without the #")
        let agy = DeckImagePaste.markers(in: "▸ 📎 2 media attached (clipboard, 17 KB, image/png)")
        XCTAssertTrue(agy.showsMore(than: DeckImagePaste.markers(in: "▸ 📎 1 media attached (clipboard, 9 KB, image/png)")), "Antigravity")
        XCTAssertFalse(claude.showsMore(than: claude))
    }

    // MARK: - Pasting into a terminal

    /// A terminal whose agent shows `[Image #N]` when Ctrl+V reads an image off the clipboard.
    private final class FakeAgent: @unchecked Sendable {
        let pasteboard: NSPasteboard
        let reactsToPaste: Bool
        private let lock = NSLock()
        private var input = ""
        private var images = 0
        private(set) var sent: [String] = []
        private(set) var clipboardAtPaste: [Data?] = []

        init(pasteboard: NSPasteboard, reactsToPaste: Bool = true) {
            self.pasteboard = pasteboard
            self.reactsToPaste = reactsToPaste
        }

        func raw(_ text: String) {
            lock.lock(); defer { lock.unlock() }
            sent.append(text)
            if text == DeckImagePaste.pasteKey {
                let png = pasteboard.data(forType: .png)
                clipboardAtPaste.append(png)
                if reactsToPaste, png != nil {
                    images += 1
                    input += "[Image #\(images)] "
                }
            } else {
                input += text
            }
        }

        func key(_ name: String) {
            lock.lock(); defer { lock.unlock() }
            sent.append("key:" + name)
        }

        func screen() -> String {
            lock.lock(); defer { lock.unlock() }
            return "❯ \(input)\n────"
        }

        var driver: DeckStore.ClaudeTerminalDriver {
            DeckStore.ClaudeTerminalDriver(key: { self.key($0) }, raw: { self.raw($0) }, screen: { self.screen() })
        }
    }

    func testImagesArePastedOneByOneThenTheTextIsTyped() async throws {
        let pb = pasteboard()
        fillLikeAUser(pb)
        let before = DeckPasteboardSnapshot.take(pb)
        let agent = FakeAgent(pasteboard: pb)
        let a = image(width: 6), b = image(width: 7)

        try await DeckStore.typePrompt("这两张有什么不同？", images: [a, b], route: .clipboard, driver: agent.driver, pasteboard: pb)
        XCTAssertEqual(agent.sent, [DeckImagePaste.pasteKey, DeckImagePaste.pasteKey, "这两张有什么不同？", "key:enter"])
        XCTAssertEqual(agent.clipboardAtPaste, [a.png, b.png], "each image on the clipboard for its Ctrl+V")
        XCTAssertEqual(agent.screen(), "❯ [Image #1] [Image #2] 这两张有什么不同？\n────")
        XCTAssertEqual(DeckPasteboardSnapshot.take(pb), before, "the user's clipboard is back, every item and type")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir + "/pasted"), "no file for a pasted image")
    }

    func testAnImageTheInputDoesNotShowGoesAsAFileDeletedAfterDelivery() async throws {
        DeckPasteTempFiles.terminalGrace = 0.3
        let pb = pasteboard()
        pb.setString("mine", forType: .string)
        let agent = FakeAgent(pasteboard: pb, reactsToPaste: false)
        let pic = image("pasted-20261207-120000-abc123.png")

        try await DeckStore.typePrompt("看图", images: [pic], route: .clipboard, driver: agent.driver,
                                       pasteboard: pb)
        let path = dir + "/pasted/pasted-20261207-120000-abc123.png"
        XCTAssertEqual(agent.sent, [DeckImagePaste.pasteKey, "@\(path)\n看图", "key:enter"])
        XCTAssertEqual(pb.string(forType: .string), "mine")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), pic.png, "there while the agent reads it")
        try await Task.sleep(nanoseconds: 800_000_000)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path), "deleted after the prompt was delivered")
    }

    func testAnAgentThatTakesNoPastedImageGetsAFileOnly() async throws {
        DeckPasteTempFiles.terminalGrace = 0.2
        let pb = pasteboard()
        pb.setString("mine", forType: .string)
        let changes = pb.changeCount
        let agent = FakeAgent(pasteboard: pb)
        let pic = image("pasted-only-file.png")
        try await DeckStore.typePrompt("", images: [pic], route: .tempFile, driver: agent.driver, pasteboard: pb)
        let path = dir + "/pasted/pasted-only-file.png"
        XCTAssertEqual(agent.sent, ["@\(path)", "key:enter"])
        XCTAssertEqual(pb.changeCount, changes, "the clipboard is not touched")
        try await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
    }

    func testTempFilesAreWrittenNamedAndPurged() throws {
        let paths = try DeckPasteTempFiles.write([image("a b.png"), image("c.png")])
        XCTAssertEqual(paths, [dir + "/pasted/a b.png", dir + "/pasted/c.png"])
        XCTAssertEqual(DeckPasteTempFiles.prompt("x", naming: paths), "@\"\(dir)/pasted/a b.png\" @\(dir)/pasted/c.png\nx")
        DeckPasteTempFiles.purge()
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir + "/pasted"))
    }

    // MARK: - Through the store

    /// A Claude Code tab on this Mac: ⌘V in the composer, then send. The image is pasted with
    /// Ctrl+V and seen as `[Image #1]` before the text and Enter; the clipboard is the user's again.
    func testSendingToALocalClaudeTabPastesTheImageThroughTheClipboard() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        let blockID = "block:c-1"
        server.seedSession(
            id: "session:cccccccc-cccc-cccc-cccc-cccccccccccc",
            label: "Work",
            windows: [.init(id: "window:c-1", label: "Claude", blockID: blockID, programName: "claude", title: "Claude Code", cwd: "/tmp", statusState: "idle")],
            captureText: "❯ \n────\n  ⏵⏵ auto mode on"
        )
        let pb = pasteboard()
        fillLikeAUser(pb)
        let before = DeckPasteboardSnapshot.take(pb)
        var clipboardAtPaste: Data?
        server.onSend = { block, text in
            if text == DeckImagePaste.pasteKey {
                clipboardAtPaste = pb.data(forType: .png)
                server.setCaptureTextLocked(blockID: block, text: "❯ [Image #1] \n────\n  ⏵⏵ auto mode on")
            }
        }
        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        defer { store.shutdownAllTransports() }
        store.imagePasteboard = pb
        await store.connectHost(id: DeckHostConfig.localMac.id)
        store.selectThread(hostID: DeckHostConfig.localMac.id, sessionID: "session:cccccccc-cccc-cccc-cccc-cccccccccccc", windowID: "window:c-1")
        await store.refreshActiveBlockDetails()
        XCTAssertTrue(store.composerTakesAttachments)

        let source = pasteboard()
        let png = DeckTestImages.png(width: 11, height: 7)
        source.setData(png, forType: .png)
        XCTAssertTrue(store.attachFromPasteboard(source))
        store.setDraftText("描述这张图", for: store.activeComposerKey)
        store.sendComposerMessage()

        let deadline = Date().addingTimeInterval(5)
        func typed() -> [String] {
            server.recordedOps.compactMap { op -> String? in
                switch op["op"] as? String {
                case "send": return op["text"] as? String
                case "send-key": return "key:" + ((op["text"] as? String) ?? "")
                default: return nil
                }
            }
        }
        while Date() < deadline, !typed().contains("key:enter") {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let ops = typed().filter { $0 != "\u{15}" }
        XCTAssertEqual(ops.suffix(3), [DeckImagePaste.pasteKey, "描述这张图", "key:enter"], "\(ops)")
        XCTAssertEqual(clipboardAtPaste, png)
        XCTAssertEqual(DeckPasteboardSnapshot.take(pb), before)
        XCTAssertFalse(typed().contains { $0.contains("@/") }, "no path typed")
        let pending = store.undeliveredPrompts(for: try XCTUnwrap(store.activeThreadKey), in: store.activeTranscript)
        XCTAssertEqual(pending.last?.text, "描述这张图")
        XCTAssertEqual(pending.last?.images.map(\.hash), [DeckTurnImages.hash(of: png)], "the bubble shows the image itself")
    }

    /// Live probe (opt-in): FUGUE_DECK_IMAGE_PASTE_BLOCK names a Claude Code tab created for the
    /// test on the fugue-server at FUGUE_SERVER_SOCKET. Uses the real clipboard and restores it.
    func testLivePasteIntoAClaudeCodeTab() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let blockID = env["FUGUE_DECK_IMAGE_PASTE_BLOCK"], let socket = env["FUGUE_SERVER_SOCKET"] else {
            throw XCTSkip("FUGUE_DECK_IMAGE_PASTE_BLOCK / FUGUE_SERVER_SOCKET not set")
        }
        let client = DeckServerClient(host: .localMac, localSocketPath: socket)
        try await client.connect()
        defer { client.disconnect() }
        let path = try XCTUnwrap(env["FUGUE_DECK_IMAGE_PASTE_PNG"])
        let png = try Data(contentsOf: URL(fileURLWithPath: path))
        let before = DeckPasteboardSnapshot.take(.general)
        let driver = DeckStore.ClaudeTerminalDriver(
            key: { try await client.sendKey(blockID: blockID, key: $0) },
            raw: { try await client.writeBlock(blockID: blockID, text: $0) },
            screen: { DeckTranscriptFallback.stripANSI((try? await client.captureBlockPlain(blockID: blockID)) ?? "") }
        )
        let remaining = await DeckImagePaste.paste([DeckPastedImage(id: "pasted-live.png", png: png)],
                                                   raw: driver.raw, screen: driver.screen)
        XCTAssertTrue(remaining.isEmpty, "Claude Code showed the pasted image")
        XCTAssertEqual(DeckPasteboardSnapshot.take(.general), before, "the clipboard is back")
        try await DeckStore.typePrompt("Describe this image in one sentence: colours, shapes and any text.", images: [],
                                       route: .clipboard, driver: driver)
    }
}
