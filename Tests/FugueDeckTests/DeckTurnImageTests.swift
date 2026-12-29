import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// Images a prompt carried, shown in its bubble: read from each agent's own record of the
/// conversation by reference (hash and size, never the bytes in the model), decoded once, and
/// handed over from the copy Deck sent to the agent's copy without a blank frame.
final class DeckTurnImageTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("deck-turn-images-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: scratch)
    }

    /// A PNG of `width` x `height` in `color`; `noise` makes it large (past the reader's 4 KB
    /// bound for an inline payload, so it is cut out of the line and read back from the log).
    static func png(width: Int, height: Int, color: NSColor, noise: Bool = false) -> Data {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        color.setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        NSGraphicsContext.restoreGraphicsState()
        if noise, let pixels = rep.bitmapData {
            var seed: UInt32 = 7
            for y in 0..<height {
                for x in 0..<width {
                    for channel in 0..<3 {
                        seed = seed &* 1_103_515_245 &+ 12345
                        pixels[y * rep.bytesPerRow + x * 4 + channel] = UInt8(truncatingIfNeeded: seed >> 16)
                    }
                }
            }
        }
        return rep.representation(using: .png, properties: [:])!
    }

    private func write(_ lines: [String], to name: String) throws -> URL {
        let url = scratch.appendingPathComponent(name)
        try lines.joined(separator: "\n").appending("\n").write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func append(_ line: String, to url: URL) throws {
        let fh = try FileHandle(forWritingTo: url)
        try fh.seekToEnd()
        try fh.write(contentsOf: Data((line + "\n").utf8))
        try fh.close()
    }

    // MARK: Claude Code

    /// Claude Code keeps a pasted image in the prompt's record: an `image` block with base64.
    /// Small ones stay inline in the line; large ones are cut out of it and read back from the
    /// log. A tool result's screenshot is not a prompt image. Read again after the log grew, the
    /// same images are named and none is decoded again.
    func testClaudePromptImagesAreReadByReferenceAndDecodedOnce() async throws {
        let small = Self.png(width: 3, height: 2, color: .red)
        let large = Self.png(width: 64, height: 48, color: .blue, noise: true)
        XCTAssertGreaterThan(large.base64EncodedString().utf8.count, 4096, "the large one is cut out of its line")
        let screenshot = Self.png(width: 40, height: 30, color: .green, noise: true)
        func imageBlock(_ data: Data) -> String {
            #"{"type":"image","source":{"type":"base64","media_type":"image/png","data":"\#(data.base64EncodedString())"}}"#
        }
        let log = try write([
            #"{"type":"user","uuid":"u1","parentUuid":null,"message":{"role":"user","content":[{"type":"text","text":"[Image #1] [Image #2] 这两张图有什么不同"},"# + imageBlock(small) + "," + imageBlock(large) + "]}}",
            #"{"type":"assistant","uuid":"a1","parentUuid":"u1","message":{"role":"assistant","content":[{"type":"tool_use","id":"t1","name":"Read","input":{"file_path":"/tmp/s.png"}}]}}"#,
            #"{"type":"user","uuid":"r1","parentUuid":"a1","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":["# + imageBlock(screenshot) + "]}]},\"toolUseResult\":{}}",
            #"{"type":"user","uuid":"u2","parentUuid":"r1","message":{"role":"user","content":["# + imageBlock(small) + "]}}",
        ], to: "claude.jsonl")

        let turns = try XCTUnwrap(DeckLocalTrackAReader.parseClaudeTranscript(at: log))
        let prompts = turns.filter { $0.kind == .user }
        XCTAssertEqual(prompts.count, 2, "an image sent alone is a prompt too")
        XCTAssertEqual(prompts[0].text, "[Image #1] [Image #2] 这两张图有什么不同")
        XCTAssertEqual(prompts[0].images.map(\.hash), [DeckTurnImages.hash(of: small), DeckTurnImages.hash(of: large)])
        XCTAssertEqual(prompts[0].images.map { [$0.width, $0.height] }, [[3, 2], [64, 48]])
        XCTAssertEqual(prompts[0].images.map(\.mediaType), ["image/png", "image/png"])
        XCTAssertEqual(prompts[1].images.map(\.hash), [DeckTurnImages.hash(of: small)])
        XCTAssertFalse(turns.contains { $0.kind != .user && !$0.images.isEmpty }, "a tool result's image is not a prompt image")

        // The model holds no bytes: a transcript with the two images encodes to a few hundred bytes.
        let encoded = try JSONEncoder().encode(prompts[0])
        XCTAssertLessThan(encoded.count, 600)

        let largeData = await DeckTurnImages.shared.data(for: DeckTurnImages.hash(of: large))
        XCTAssertEqual(largeData, large, "the large image is read back from the log")
        let smallData = await DeckTurnImages.shared.data(for: DeckTurnImages.hash(of: small))
        XCTAssertEqual(smallData, small)

        // The agent writes on: the log is parsed again, its images are not decoded again.
        let decodes = DeckTurnImages.shared.decodeCount
        try append(#"{"type":"assistant","uuid":"a2","parentUuid":"u2","message":{"role":"assistant","content":[{"type":"text","text":"一张红色的小图"}]}}"#, to: log)
        let again = try XCTUnwrap(DeckLocalTrackAReader.parseClaudeTranscript(at: log))
        XCTAssertEqual(again.filter { $0.kind == .user }, prompts)
        XCTAssertEqual(again.last?.text, "一张红色的小图", "the log was read again")
        XCTAssertEqual(DeckTurnImages.shared.decodeCount, decodes, "no image was decoded again")
    }

    /// The marker the reader leaves in place of a cut-out payload names where it is in the file.
    func testCutOutImagesLeaveAMarkerOnlyForImages() throws {
        let png = Self.png(width: 64, height: 48, color: .blue, noise: true).base64EncodedString()
        let text = String(repeating: "B", count: 9000)
        let line = Data(#"{"a":{"data":"\#(png)"},"b":{"data":"\#(text)"}}"#.utf8)
        let slim = DeckLocalTrackAReader.withoutInlineImages(line, lineOffset: 1000)
        let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: slim) as? [String: Any])
        let marker = try XCTUnwrap((obj["a"] as? [String: Any])?["data"] as? String)
        let parsed = try XCTUnwrap(DeckTurnImages.LogMarker.parse(marker))
        XCTAssertEqual(parsed.length, png.utf8.count)
        XCTAssertEqual(parsed.offset, 1000 + #"{"a":{"data":""#.utf8.count)
        XCTAssertEqual((obj["b"] as? [String: Any])?["data"] as? String, "", "a long string that is not an image is only emptied")
    }

    // MARK: Codex and TRAE

    /// Codex 0.174 logs the prompt for the model (`response_item`, the image as a data URL) and
    /// then its own record of it (`item_completed` UserMessage, naming only the clipboard file it
    /// saved, often gone by now). Older logs carry data URLs in `user_message.images`. TRAE logs
    /// only the key of the image it uploaded: nothing to show.
    func testCodexPromptImagesFromTheModelInput() throws {
        let image = Self.png(width: 64, height: 48, color: .orange, noise: true)
        let url = "data:image/png;base64," + image.base64EncodedString()
        let log = try write([
            #"{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"<image name=[Image #1] path=\"/var/folders/x/T/codex-clipboard-gone.png\">"},{"type":"input_image","image_url":"\#(url)","detail":"original"},{"type":"input_text","text":"</image>"},{"type":"input_text","text":"[Image #1]这是什么图片"}],"internal_chat_message_metadata_passthrough":{"turn_id":"T1"}}}"#,
            #"{"type":"event_msg","payload":{"type":"item_completed","thread_id":"th","turn_id":"T1","item":{"type":"UserMessage","id":"m1","content":[{"type":"local_image","path":"/var/folders/x/T/codex-clipboard-gone.png"},{"type":"text","text":"[Image #1]这是什么图片","text_elements":[]}]}}}"#,
            #"{"type":"event_msg","payload":{"type":"item_completed","thread_id":"th","turn_id":"T1","item":{"type":"AgentMessage","id":"a1","content":[{"type":"Text","text":"一张橙色的图"}],"phase":"final_answer"}}}"#,
            #"{"type":"event_msg","payload":{"type":"item_completed","thread_id":"th","turn_id":"T2","item":{"type":"UserMessage","id":"m2","content":[{"type":"text","text":"没有图片","text_elements":[]}]}}}"#,
        ], to: "rollout-codex.jsonl")
        let turns = try XCTUnwrap(DeckLocalTrackAReader.parseCodexTranscript(at: log))
        let prompts = turns.filter { $0.kind == .user }
        XCTAssertEqual(prompts.map(\.text), ["[Image #1]这是什么图片", "没有图片"])
        XCTAssertEqual(prompts[0].images.map(\.hash), [DeckTurnImages.hash(of: image)])
        XCTAssertEqual(prompts[0].images.first?.width, 64)
        XCTAssertEqual(prompts[1].images, [])

        let legacy = try write([
            #"{"type":"event_msg","payload":{"type":"user_message","message":"[Image #1] hi","images":["\#(url)"]}}"#,
        ], to: "rollout-legacy.jsonl")
        let legacyTurns = try XCTUnwrap(DeckLocalTrackAReader.parseCodexTranscript(at: legacy))
        XCTAssertEqual(legacyTurns.first?.images.map(\.hash), [DeckTurnImages.hash(of: image)])

        let trae = try write([
            #"{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_image","image_url":"tos-cn-i-x/cn/u/image/1_png_640x400"},{"type":"input_text","text":"[Image #1] Describe this image"}],"internal_chat_message_metadata_passthrough":{"turn_id":"T9"}}}"#,
            #"{"type":"event_msg","payload":{"type":"item_completed","thread_id":"th","turn_id":"T9","item":{"type":"UserMessage","id":"m9","content":[{"type":"image","image_url":"tos-cn-i-x/cn/u/image/1_png_640x400"},{"type":"text","text":"[Image #1] Describe this image"}]}}}"#,
        ], to: "rollout-trae.jsonl")
        let traeTurns = try XCTUnwrap(DeckLocalTrackAReader.parseCodexTranscript(at: trae))
        XCTAssertEqual(traeTurns.first?.text, "[Image #1] Describe this image", "the placeholder stays when the image cannot be shown")
        XCTAssertEqual(traeTurns.first?.images, [])
    }

    /// An App-Server thread names images by data URL, or by the file Codex saved; a temporary
    /// file Deck wrote for its own prompt is still shown after it was deleted.
    func testAppServerUserMessageImages() throws {
        let inline = Self.png(width: 5, height: 4, color: .purple)
        let onDisk = Self.png(width: 6, height: 3, color: .brown)
        let diskPath = scratch.appendingPathComponent("codex-clipboard-a.png").path
        try onDisk.write(to: URL(fileURLWithPath: diskPath))
        let sent = Self.png(width: 7, height: 2, color: .cyan)
        DeckPasteTempFiles.directoryOverride = scratch.appendingPathComponent("pasted").path
        defer { DeckPasteTempFiles.directoryOverride = nil }
        let sentPaths = try DeckPasteTempFiles.write([DeckPastedImage(id: "pasted-1.png", png: sent)])
        DeckPasteTempFiles.remove(sentPaths)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sentPaths[0]))

        let turns = DeckAppServerClient.parseTurns(from: [[
            "id": "turn-1",
            "items": [[
                "type": "userMessage", "id": "u",
                "content": [
                    ["type": "image", "url": "data:image/png;base64," + inline.base64EncodedString()],
                    ["type": "localImage", "path": diskPath],
                    ["type": "localImage", "path": sentPaths[0]],
                    ["type": "localImage", "path": "/nonexistent/x.png"],
                    ["type": "text", "text": "看看这三张"],
                ],
            ]],
        ]])
        let prompt = try XCTUnwrap(turns.first)
        XCTAssertEqual(prompt.text, "看看这三张")
        XCTAssertEqual(prompt.images.map(\.hash), [inline, onDisk, sent].map(DeckTurnImages.hash(of:)))
        XCTAssertEqual(prompt.images.map { [$0.width, $0.height] }, [[5, 4], [6, 3], [7, 2]])
    }

    /// Opt-in: `FUGUE_DECK_REAL_LOGS` names agents' real logs (Claude Code jsonl, Codex/TRAE
    /// rollouts), colon-separated; prints each prompt image found and checks it reads back.
    func testRealLogsOnThisMac() async throws {
        guard let list = ProcessInfo.processInfo.environment["FUGUE_DECK_REAL_LOGS"] else { throw XCTSkip("FUGUE_DECK_REAL_LOGS not set") }
        for path in list.split(separator: ":").map(String.init) {
            let url = URL(fileURLWithPath: path)
            let started = Date()
            let turns = (path.contains("/.claude/") ? DeckLocalTrackAReader.parseClaudeTranscript(at: url)
                         : DeckLocalTrackAReader.parseCodexTranscript(at: url)) ?? []
            let elapsed = Date().timeIntervalSince(started)
            for turn in turns where !turn.images.isEmpty {
                for image in turn.images {
                    let data = await DeckTurnImages.shared.data(for: image.hash)
                    print("REAL \(url.lastPathComponent) \(turn.id) \(image.hash) \(image.mediaType) \(image.width)x\(image.height) \(image.bytes)B read=\(data?.count ?? -1) text=\(turn.text.prefix(40))")
                    XCTAssertEqual(data?.count, image.bytes)
                }
            }
            print("REAL \(url.lastPathComponent): \(turns.count) turns, \(turns.reduce(0) { $0 + $1.images.count }) images, parsed in \(Int(elapsed * 1000)) ms")
        }
    }

    // MARK: Model and text

    /// A remote server's transcript names images by reference; a turn without images leaves
    /// the field out, as before.
    func testTranscriptWireFormat() throws {
        let json = #"""
        {"agent_name":"Claude Code","activity":"idle","source":"track_a_claude","viewport_tail":"",
         "turns":[{"id":"u1","kind":"user","text":"[Image #1] hi","images":[{"hash":"0123456789abcdef","media_type":"image/png","width":3,"height":2,"bytes":70}]},
                  {"id":"a1","kind":"assistant","text":"ok"}]}
        """#
        let transcript = try JSONDecoder().decode(DeckStructuredTranscript.self, from: Data(json.utf8))
        XCTAssertEqual(transcript.turns[0].images, [DeckTurnImage(hash: "0123456789abcdef", mediaType: "image/png", width: 3, height: 2, bytes: 70)])
        XCTAssertEqual(transcript.turns[1].images, [])
        let back = try JSONDecoder().decode(DeckStructuredTranscript.self, from: try JSONEncoder().encode(transcript))
        XCTAssertEqual(back, transcript)
        let plain = String(decoding: try JSONEncoder().encode(transcript.turns[1]), as: UTF8.self)
        XCTAssertFalse(plain.contains("images"))
    }

    /// The bubble leaves the agents' placeholders out (the images are shown); with several
    /// images, one named inside the sentence stays as 图N, numbered as the message names them.
    func testDisplayTextLeavesPlaceholdersOut() {
        XCTAssertEqual(DeckTurnImages.displayText("[Image #1] 这是什么", imageCount: 1), "这是什么")
        XCTAssertEqual(DeckTurnImages.displayText("[Image #3]这是什么", imageCount: 1), "这是什么")
        XCTAssertEqual(DeckTurnImages.displayText("看看 [Image #1]", imageCount: 1), "看看")
        XCTAssertEqual(DeckTurnImages.displayText("[Image #1]", imageCount: 1), "")
        XCTAssertEqual(DeckTurnImages.displayText("[Image #4] [Image #5] 有什么不同", imageCount: 2), "有什么不同")
        XCTAssertEqual(DeckTurnImages.displayText("比较 [Image #4] 和 [Image #5] 的间距", imageCount: 2), "比较 [图1] 和 [图2] 的间距")
        XCTAssertEqual(DeckTurnImages.displayText("[Image #1] 第一行\n  缩进的第二行", imageCount: 1), "第一行\n  缩进的第二行")
        XCTAssertEqual(DeckTurnImages.displayText("[Image #1] 没有图", imageCount: 0), "[Image #1] 没有图", "kept when no image can be shown")
    }
}

/// The bubble: images under the text, at a size known before they decode; the copy Deck sent
/// hands over to the agent's copy without a blank frame.
@MainActor
final class DeckTurnImageViewTests: XCTestCase {
    /// A borderless window off screen showing `view`; closed by the caller.
    private func host<V: View>(_ view: V, size: NSSize, dark: Bool = false) -> NSWindow {
        let hosting = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30000, y: -30000), size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = hosting
        window.orderFrontRegardless()
        hosting.layoutSubtreeIfNeeded()
        return window
    }

    /// What `window` shows now.
    private func snapshot(_ window: NSWindow) -> NSBitmapImageRep {
        let view = window.contentView!
        view.layoutSubtreeIfNeeded()
        let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep
    }

    private func close(_ window: NSWindow) {
        window.orderOut(nil)
        window.contentView = nil
    }

    private func pump(_ seconds: TimeInterval) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    }

    /// How many pixels of `rep` (every other one) are strongly red.
    private func redPixels(_ rep: NSBitmapImageRep) -> Int {
        var hits = 0
        for y in stride(from: 0, to: rep.pixelsHigh, by: 2) {
            for x in stride(from: 0, to: rep.pixelsWide, by: 2) {
                guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if c.redComponent > 0.75, c.greenComponent < 0.35, c.blueComponent < 0.35 { hits += 1 }
            }
        }
        return hits
    }

    private func row(_ turn: DeckTranscriptTurn, palette: DeckPalette = .light) -> some View {
        DeckTimelineTurnRow(turn: turn, agentName: "Claude Code", isWorkingLastTurn: false, palette: palette,
                            onQuote: { _ in })
            .padding(20)
            .background(palette.canvasBg)
    }

    /// A pending prompt shows the image Deck sent; when the agent's copy (re-encoded: another
    /// hash, same pixels) replaces the bubble, the first frame of the new bubble already shows
    /// the image, and the bubble keeps its height.
    func testOptimisticBubbleHandsOverToTheLogWithoutABlankFrame() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let sent = DeckTurnImageTests.png(width: 400, height: 300, color: NSColor(deviceRed: 1, green: 0, blue: 0, alpha: 1))
        let sentImage = try XCTUnwrap(DeckTurnImages.shared.image(data: sent))
        // What the agent logged: the same picture, re-encoded (a pixel differs, as a re-encode may).
        let logged = DeckTurnImageTests.png(width: 400, height: 300, color: NSColor(deviceRed: 0.99, green: 0, blue: 0, alpha: 1))
        let loggedImage = DeckTurnImage(hash: DeckTurnImages.hash(of: logged), mediaType: "image/png", width: 400, height: 300, bytes: logged.count)
        XCTAssertNotEqual(sentImage.hash, loggedImage.hash)
        // A log image is read from disk when shown: make its read slow, so only a stand-in can fill
        // the first frame.
        DeckTurnImages.shared.registerRemote([loggedImage]) { _ in
            try await Task.sleep(nanoseconds: 2_000_000_000)
            return logged
        }

        let store = DeckStore(autoStart: false)
        let key = "local::s::w"
        store.notePendingPrompt("这是什么", images: [sentImage], threadKey: key, transcript: nil)
        let pending = try XCTUnwrap(store.undeliveredPrompts(for: key, in: nil).first)
        XCTAssertEqual(pending.turn.images, [sentImage])
        XCTAssertEqual(pending.turn.text, "这是什么")

        let size = NSSize(width: 700, height: 420)
        // The pending bubble: placeholder first, then the decoded image.
        let pendingWindow = host(row(pending.turn), size: size)
        let blank = snapshot(pendingWindow)
        XCTAssertEqual(redPixels(blank), 0, "nothing decoded yet")
        pump(0.8)
        let pendingShot = snapshot(pendingWindow)
        close(pendingWindow)
        let shown = redPixels(pendingShot)
        XCTAssertGreaterThan(shown, 1000, "the pending bubble shows the image")

        // The agent wrote the prompt: its turn replaces the pending one.
        let transcript = DeckStructuredTranscript(
            agent_name: "Claude Code", activity: .working, source: "track_a_claude", source_path: "/tmp/x.jsonl", approval: nil,
            turns: [DeckTranscriptTurn(id: "claude-u-9", kind: .user, text: "[Image #1] 这是什么", images: [loggedImage])],
            viewport_tail: ""
        )
        store.pruneDeliveredPrompts(threadKey: key, transcript: transcript)
        XCTAssertTrue(store.undeliveredPrompts(for: key, in: transcript).isEmpty)
        XCTAssertEqual(DeckTurnImages.shared.standIn(for: loggedImage.hash), sentImage.hash)

        // Its very first frame, before the agent's copy could be read (it takes 2 s here).
        let logWindow = host(row(transcript.turns[0]), size: size)
        let firstFrame = snapshot(logWindow)
        close(logWindow)
        XCTAssertEqual(Double(redPixels(firstFrame)), Double(shown), accuracy: Double(shown) * 0.05,
                       "no blank frame at the handover, and the image keeps its size")
        if let out = ProcessInfo.processInfo.environment["FUGUE_DECK_RENDER_DIR"] {
            try pendingShot.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out).appendingPathComponent("turn-image-pending.png"))
            try firstFrame.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out).appendingPathComponent("turn-image-handover-first-frame.png"))
        }
    }

    /// TRAE logs only an upload key for a pasted image: a prompt Deck sent keeps the images its
    /// bubble showed, in the terminal (after the agent's turn replaced the bubble, and on every
    /// read after) and in an App-Server thread read again.
    func testDeckSentImagesStayWhenTheAgentLogsNoneToShow() throws {
        let image = try XCTUnwrap(DeckTurnImages.shared.image(data: DeckTurnImageTests.png(width: 8, height: 8, color: .systemGreen)))
        let store = DeckStore(autoStart: false)
        let key = "local::trae::w"
        store.notePendingPrompt("Describe this image", images: [image], threadKey: key, transcript: nil)
        let logged = DeckStructuredTranscript(
            agent_name: "TRAE", activity: .working, source: "track_a_codex", source_path: "/tmp/rollout.jsonl", approval: nil,
            turns: [DeckTranscriptTurn(id: "codex-u-115081", kind: .user, text: "[Image #1] Describe this image")],
            viewport_tail: ""
        )
        store.pruneDeliveredPrompts(threadKey: key, transcript: logged)
        XCTAssertTrue(store.undeliveredPrompts(for: key, in: logged).isEmpty)
        XCTAssertEqual(store.withSentImages(logged, threadKey: key).turns[0].images, [image])
        // The next read, with nothing pending any more.
        store.pruneDeliveredPrompts(threadKey: key, transcript: logged)
        XCTAssertEqual(store.withSentImages(logged, threadKey: key).turns[0].images, [image])
        XCTAssertEqual(store.withSentImages(logged, threadKey: "local::other::w").turns[0].images, [], "only in its own conversation")

        // App-Server: the optimistic turn's images go to the thread's own turn with the same text,
        // and stay there on the reads after.
        let optimistic = DeckStructuredTranscript(
            agent_name: "TRAE", activity: .working, source: "app_server_traex", source_path: nil, approval: nil,
            turns: [DeckTranscriptTurn(id: "user-1", kind: .user, text: "Describe this image", images: [image])],
            viewport_tail: ""
        )
        let read = DeckStructuredTranscript(
            agent_name: "TRAE", activity: .idle, source: "app_server_traex", source_path: nil, approval: nil,
            turns: [DeckTranscriptTurn(id: "t1-u-0", kind: .user, text: "Describe this image"),
                    DeckTranscriptTurn(id: "t1-end-1", kind: .assistant, text: "A green square")],
            viewport_tail: ""
        )
        let carried = DeckStore.carryingSentImages(into: read, from: optimistic)
        XCTAssertEqual(carried.turns[0].images, [image])
        XCTAssertEqual(DeckStore.carryingSentImages(into: read, from: carried).turns[0].images, [image])
        XCTAssertEqual(DeckStore.carryingSentImages(into: read, from: nil).turns[0].images, [])
    }

    /// Before its pixels arrive, an image already takes its final size (from the model), so the
    /// row does not grow when it decodes.
    func testBubbleHeightIsKnownBeforeTheImageDecodes() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let image = DeckTurnImage(hash: "feedfacefeedface", mediaType: "image/png", width: 1600, height: 1000, bytes: 1)
        DeckTurnImages.shared.registerRemote([image]) { _ in
            try await Task.sleep(nanoseconds: 3_000_000_000)
            throw CancellationError()
        }
        let turn = DeckTranscriptTurn(id: "u1", kind: .user, text: "[Image #1] 看看", images: [image])
        let hosting = NSHostingView(rootView: row(turn))
        hosting.frame = NSRect(x: 0, y: 0, width: 700, height: 10)
        let height = hosting.fittingSize.height
        // 1600 x 1000 fits into 320 x 240 as 320 x 200, under one line of text, in the bubble.
        XCTAssertGreaterThan(height, 200 + 20 + 16)
        XCTAssertLessThan(height, 200 + 20 + 16 + 90)
    }

    /// A conversation on a remote host (read by its server) names its prompts' images; their bytes
    /// are fetched from the host, by hash, only when shown.
    func testRemoteHostImagesAreFetchedFromTheHost() async throws {
        let png = DeckTurnImageTests.png(width: 9, height: 6, color: .systemIndigo)
        let hash = DeckTurnImages.hash(of: png)
        let server = try MockLocalControlServer()
        defer { server.stop() }
        server.seedSession(
            id: "session:remote-1",
            label: "wispy-willow",
            windows: [.init(id: "window:w-dev", label: "dev", blockID: "block:b-dev", programName: "claude", title: "Claude Code", cwd: "/data00/home/nobody", statusState: "idle")],
            captureText: "❯ "
        )
        server.setForwardedReply("transcript", [
            "agent_name": "Claude Code", "activity": "idle", "source": "track_a_claude",
            "source_path": "/data00/home/x/.claude/projects/p/s.jsonl",
            "turns": [
                ["id": "u1", "kind": "user", "text": "[Image #1] 看这个",
                 "images": [["hash": hash, "media_type": "image/png", "width": 9, "height": 6, "bytes": png.count]]],
                ["id": "a1", "kind": "assistant", "text": "一张靛蓝色的图"],
            ],
            "viewport_tail": "",
        ])
        server.setForwardedReply("turn_image", ["hash": hash, "media_type": "image/png", "data": png.base64EncodedString()])

        let store = DeckStore(autoStart: false, localControlDirectory: server.dir + "/no-local-server")
        defer { store.shutdownAllTransports() }
        // The host Deck reaches itself: the mock's server socket, saved as a socket path.
        let host = await store.attachTestRemoteHost(name: "DevBox", url: server.serverSocketPath, token: "", kind: "unixSocket")
        store.selectThread(hostID: host, sessionID: "session:remote-1", windowID: "window:w-dev")
        await store.refreshActiveBlockDetails()
        let prompt = try XCTUnwrap(store.activeTranscript?.turns.first)
        XCTAssertEqual(prompt.images.map(\.hash), [hash])
        XCTAssertFalse(server.serverCalls().contains { $0.method == "block.turn_image" },
                       "nothing is fetched before the image is shown")

        let data = await DeckTurnImages.shared.data(for: hash)
        XCTAssertEqual(data, png)
        let asked = server.serverCalls().filter { $0.method == "block.turn_image" }
        XCTAssertEqual(asked.count, 1)
        XCTAssertEqual(asked.first?.params["hash"] as? String, hash)
        XCTAssertEqual(asked.first?.params["block_id"] as? String, "block:b-dev")
    }

    /// With `FUGUE_DECK_RENDER_DIR` set: bubbles with one image, three numbered ones, an image
    /// alone, in light and dark, for a look.
    func testRenderProbePromptImages() throws {
        guard let out = ProcessInfo.processInfo.environment["FUGUE_DECK_RENDER_DIR"] else { throw XCTSkip("FUGUE_DECK_RENDER_DIR not set") }
        NSApplication.shared.setActivationPolicy(.accessory)
        let colors: [NSColor] = [.systemTeal, .systemOrange, .systemPink]
        let images = colors.enumerated().compactMap { index, color in
            DeckTurnImages.shared.image(data: DeckTurnImageTests.png(width: 800 + index * 300, height: 600, color: color))
        }
        let turns = [
            DeckTranscriptTurn(id: "u1", kind: .user, text: "[Image #1] 这个界面的间距对吗？左侧卡片看起来比右侧宽。", images: [images[0]]),
            DeckTranscriptTurn(id: "u2", kind: .user, text: "比较 [Image #2] 和 [Image #3]，再看 [Image #4] 的配色", images: images),
            DeckTranscriptTurn(id: "u3", kind: .user, text: "[Image #5]", images: [images[1]]),
        ]
        for dark in [false, true] {
            let palette: DeckPalette = dark ? .dark : .light
            let view = VStack(alignment: .trailing, spacing: 20) {
                ForEach(turns, id: \.id) { turn in self.row(turn, palette: palette) }
            }
            .frame(width: 760)
            .background(palette.canvasBg)
            let window = host(view, size: NSSize(width: 760, height: 1000), dark: dark)
            pump(1.0)
            let shot = snapshot(window)
            close(window)
            try shot.representation(using: .png, properties: [:])!
                .write(to: URL(fileURLWithPath: out).appendingPathComponent("turn-images-\(dark ? "dark" : "light").png"))
        }
    }
}
