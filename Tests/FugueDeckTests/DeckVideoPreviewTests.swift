import AppKit
import SwiftUI
import WebKit
import XCTest
@testable import FugueDeck

/// A video clicked in a reply or in the Files tab plays in the side panel, without sound to begin
/// with, and stops when it is no longer shown.
@MainActor
final class DeckVideoPreviewTests: XCTestCase {
    private var folder: URL!
    private var windows: [NSWindow] = []

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("deck-video-\(UUID().uuidString)").standardizedFileURL
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        windows.forEach { $0.contentView = nil; $0.close() }
        windows = []
        DeckVideoPlayerView.left = [:]
        try? FileManager.default.removeItem(at: folder)
    }

    private func file(_ name: String, _ base64: String) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try XCTUnwrap(Data(base64Encoded: base64, options: .ignoreUnknownCharacters)).write(to: url)
        return url
    }

    /// A window that is on screen, which WebKit plays in, but that nobody sees or can click.
    private func show(_ view: NSView) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 240), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0.02
        // Under another window WebKit draws no frame.
        window.level = .floating
        window.ignoresMouseEvents = true
        window.contentView = view
        window.orderFrontRegardless()
        windows.append(window)
        return window
    }

    private func wait(_ seconds: TimeInterval = 8, until done: () async -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if await done() { return }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
    }

    private final class Events { var all: [DeckVideoPlayerView.Event] = [] }

    private func player(_ url: URL, item: UUID = UUID()) -> (view: DeckVideoPlayerView, events: Events) {
        let view = DeckVideoPlayerView(path: url.path, item: item, background: .black)
        let events = Events()
        view.onEvent = { events.all.append($0) }
        return (view, events)
    }

    private func ask(_ view: DeckVideoPlayerView, _ expression: String) async -> Any? {
        guard let web = view.webView else { return nil }
        return try? await web.evaluateJavaScript("(function () { var v = document.querySelector('video'); return \(expression); })()")
    }

    // MARK: - What opens as a video

    func testAVideoOpensAsItselfHoweverLargeItIs() throws {
        for name in ["a.mp4", "b.MOV", "c.m4v", "d.webm"] {
            let url = folder.appendingPathComponent(name)
            XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: nil))
            let handle = try FileHandle(forWritingTo: url)
            try handle.truncate(atOffset: 3 << 30)
            try handle.close()
            let began = Date()
            XCTAssertEqual(DeckPreviewTarget.readLocal(path: url.path, displayPath: name, line: nil), .video(path: url.path))
            XCTAssertLessThan(Date().timeIntervalSince(began), 0.2, "\(name) is not read")
        }
        guard case .unavailable = DeckPreviewTarget.readLocal(path: folder.path + "/gone.mp4", displayPath: "gone.mp4", line: nil) else {
            return XCTFail("a video that is not there says so")
        }
    }

    func testAVideosPathInAReplyIsALinkAlsoWithSpaces() {
        for path in ["/clips/展示-15s.mp4", "/clips/first cut (2).mp4", "~/剪辑 成片/第 1 版.mov", "out/demo.webm", "demo.m4v"] {
            XCTAssertTrue(DeckPreviewTarget.looksLikePath(path), path)
        }
        for notPath in [
            "/usr/bin/ffmpeg -i in.mov out.mp4",   // a command
            "/usr/bin/open /clips/a.mp4",
            "/clips/a.mp4 /clips/b.mp4",           // two paths
            "/clips/a.mov b.mp4",
            "play first cut.mp4",                  // words
            "/notes/to do.md",                     // other files are as before
        ] {
            XCTAssertFalse(DeckPreviewTarget.looksLikePath(notPath), notPath)
        }
    }

    func testClickingAVideosPathOpensItInTheSidePanel() throws {
        let url = try file("中文 目录 (1)/展示 [最终] #2 100%.mp4", Self.mp4)
        let store = DeckStore(autoStart: false)
        store.inspectorVisible = false
        var reply = try AttributedString(markdown: "看 `\(url.path)`", options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
        DeckMarkdownLinks.addLinks(to: &reply, accent: .blue)
        let link = try XCTUnwrap(reply.runs.compactMap(\.link).first)
        XCTAssertTrue(store.openLinkInPreview(link))
        XCTAssertEqual(store.previewItem?.content, .video(path: url.path))
        XCTAssertTrue(store.inspectorVisible)
        XCTAssertEqual(store.inspectorTab, .preview)
    }

    // MARK: - Playing

    private func checkPlays(_ url: URL) async {
        let (view, events) = player(url)
        _ = show(view)
        await wait { await self.ask(view, "v && v.currentTime > 0.2") as? Bool == true }
        XCTAssertEqual(events.all.last, .ready(DeckVideoInfo(width: 64, height: 48, duration: 3)))
        XCTAssertFalse(events.all.contains(.failed))
        await wait { await self.ask(view, "v.clientHeight") as? Int == 240 }
        let state = await ask(view, "[v.muted, v.paused, v.controls, document.fullscreenEnabled || v.webkitSupportsFullscreen]") as? [Bool]
        XCTAssertEqual(state, [true, false, true, true], "muted, playing, with controls, full screen offered")
        let size = await ask(view, "[v.clientWidth, v.clientHeight]") as? [Int]
        XCTAssertEqual(size, [320, 240], "fits the panel, however narrow")
        _ = await ask(view, "(v.pause(), v.currentTime = 2.5, 1)")
        await wait { await self.ask(view, "!v.seeking && v.currentTime") as? Double == 2.5 }
        let time = await ask(view, "v.currentTime") as? Double
        XCTAssertEqual(time, 2.5, "moved along")
        view.stop()
    }

    func testAnMP4PlaysWithoutSoundAndCanBeMovedAlong() async throws {
        await checkPlays(try file("中文 目录 (1)/展示 [最终] #2 100%.mp4", Self.mp4))
    }

    func testAWebMPlaysWithoutSoundAndCanBeMovedAlong() async throws {
        await checkPlays(try file("clip.webm", Self.webm))
    }

    /// `latest.mp4`, a link to the newest take, beside it or in another folder.
    func testALinkToAVideoPlays() async throws {
        let take = try file("成片 (1)/take 7.mp4", Self.mp4)
        let beside = take.deletingLastPathComponent().appendingPathComponent("latest.mp4"), elsewhere = folder.appendingPathComponent("latest.mp4")
        try FileManager.default.createSymbolicLink(atPath: beside.path, withDestinationPath: "take 7.mp4")
        try FileManager.default.createSymbolicLink(atPath: elsewhere.path, withDestinationPath: beside.path)
        for link in [beside, elsewhere] {
            await checkPlays(link)
            XCTAssertEqual(DeckVideoInfo(width: 64, height: 48, duration: 3).summary(path: link.path), "64 × 48 · 0:03 · 2.5 KB", "the video's size")
        }
    }

    func testTakenOffItStopsAndItsWebViewGoesThenItWaitsWhereItWasLeft() async throws {
        let url = try file("clip.mp4", Self.mp4), item = UUID()
        let (first, _) = player(url, item: item)
        let window = show(first)
        await wait { await self.ask(first, "v && v.currentTime > 0.2") as? Bool == true }
        _ = await ask(first, "(v.pause(), v.muted = false, v.volume = 0.5, v.currentTime = 1.5, 1)")
        await wait { await self.ask(first, "!v.seeking && v.currentTime") as? Double == 1.5 }
        weak var web = first.webView
        XCTAssertNotNil(web)
        window.contentView = NSView()
        XCTAssertNil(first.webView)
        await wait { web == nil }
        XCTAssertNil(web, "nothing keeps the web view, nor the video in it")
        XCTAssertEqual(DeckVideoPlayerView.left[item], .init(time: 1.5, muted: false, volume: 0.5))

        let (again, events) = player(url, item: item)
        window.contentView = again
        await wait { !events.all.isEmpty }
        await wait { await self.ask(again, "!v.seeking && v.currentTime") as? Double == 1.5 }
        try await Task.sleep(nanoseconds: 300_000_000)
        let state = await ask(again, "[v.currentTime, v.paused ? 1 : 0, v.muted ? 1 : 0, v.volume]") as? [Double]
        XCTAssertEqual(state, [1.5, 1, 0, 0.5], "paused where it was left, with its sound as it was set")
    }

    func testClosingTheWindowStopsItAndOpeningItAgainShowsItPaused() async throws {
        let (view, _) = player(try file("clip.mp4", Self.mp4))
        let window = show(view)
        await wait { await self.ask(view, "v && v.currentTime > 0.2") as? Bool == true }
        window.close()
        XCTAssertNil(view.webView)
        await wait { DeckVideoPlayerView.left[view.item] != nil }
        window.orderFrontRegardless()
        await wait { view.webView != nil }
        await wait { await self.ask(view, "v && v.readyState >= 1 && !v.seeking") as? Bool == true }
        let paused = await ask(view, "v.paused") as? Bool
        XCTAssertEqual(paused, true)
    }

    // MARK: - What cannot be played

    func testAVideoTheSystemCannotPlaySaysWhy() async throws {
        let codec = try file("old.mov", Self.ffv1)
        let (view, events) = player(codec)
        _ = show(view)
        await wait { events.all.contains(.failed) }
        XCTAssertEqual(events.all, [.failed])
        let reason = await DeckVideoProblem.reason(path: codec.path)
        XCTAssertTrue(reason.contains("FFV1"), reason)

        let noise = folder.appendingPathComponent("noise.mp4")
        try Data((0..<4096).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) }).write(to: noise)
        let (broken, brokenEvents) = player(noise)
        _ = show(broken)
        await wait { brokenEvents.all.contains(.failed) }
        XCTAssertEqual(brokenEvents.all, [.failed])
        let damaged = await DeckVideoProblem.reason(path: noise.path)
        XCTAssertTrue(damaged.contains("损坏"), damaged)
        // Playable as far as the system says: no codec is blamed.
        let fine = await DeckVideoProblem.reason(path: try file("clip.mp4", Self.mp4).path)
        XCTAssertFalse(fine.contains("编码"), fine)
        XCTAssertTrue(fine.contains("打不开"), fine)
        let unknown = await DeckVideoProblem.reason(path: try file("clip.webm", Self.webm).path)
        XCTAssertFalse(unknown.contains("编码"), unknown)
        let gone = await DeckVideoProblem.reason(path: folder.path + "/gone.mp4")
        XCTAssertTrue(gone.contains("不在"), gone)
    }

    func testTheLineUnderAVideo() throws {
        let url = try file("clip.mp4", Self.mp4)
        XCTAssertEqual(DeckVideoInfo(width: 1920, height: 1080, duration: 15.02).summary(path: url.path), "1920 × 1080 · 0:15 · 2.5 KB")
        XCTAssertEqual(DeckVideoInfo(width: 0, height: 0, duration: nil).summary(path: folder.path + "/gone.mp4"), "")
        XCTAssertEqual(DeckVideoInfo.clock(3725), "1:02:05")
    }

    // MARK: - Three seconds of a test picture, 64 × 48, without sound

    private static let mp4 = """
        AAAAIGZ0eXBpc29tAAACAGlzb21pc28yYXZjMW1wNDEAAAAIZnJlZQAABf1tZGF0AAACrQYF//+p3EXpvebZSLeWLNgg2SPu73gyNjQgLSBjb3JlIDE2NSByMzIyMiBiMzU2MDVhIC0g
        SC4yNjQvTVBFRy00IEFWQyBjb2RlYyAtIENvcHlsZWZ0IDIwMDMtMjAyNSAtIGh0dHA6Ly93d3cudmlkZW9sYW4ub3JnL3gyNjQuaHRtbCAtIG9wdGlvbnM6IGNhYmFjPTEgcmVmPTMg
        ZGVibG9jaz0xOjA6MCBhbmFseXNlPTB4MzoweDExMyBtZT1oZXggc3VibWU9NyBwc3k9MSBwc3lfcmQ9MS4wMDowLjAwIG1peGVkX3JlZj0xIG1lX3JhbmdlPTE2IGNocm9tYV9tZT0x
        IHRyZWxsaXM9MSA4eDhkY3Q9MSBjcW09MCBkZWFkem9uZT0yMSwxMSBmYXN0X3Bza2lwPTEgY2hyb21hX3FwX29mZnNldD0tMiB0aHJlYWRzPTEgbG9va2FoZWFkX3RocmVhZHM9MSBz
        bGljZWRfdGhyZWFkcz0wIG5yPTAgZGVjaW1hdGU9MSBpbnRlcmxhY2VkPTAgYmx1cmF5X2NvbXBhdD0wIGNvbnN0cmFpbmVkX2ludHJhPTAgYmZyYW1lcz0zIGJfcHlyYW1pZD0yIGJf
        YWRhcHQ9MSBiX2JpYXM9MCBkaXJlY3Q9MSB3ZWlnaHRiPTEgb3Blbl9nb3A9MCB3ZWlnaHRwPTIga2V5aW50PTI1MCBrZXlpbnRfbWluPTUgc2NlbmVjdXQ9NDAgaW50cmFfcmVmcmVz
        aD0wIHJjX2xvb2thaGVhZD00MCByYz1jcmYgbWJ0cmVlPTEgY3JmPTQwLjAgcWNvbXA9MC42MCBxcG1pbj0wIHFwbWF4PTY5IHFwc3RlcD00IGlwX3JhdGlvPTEuNDAgYXE9MToxLjAw
        AIAAAAFFZYiEAf/SKgIsTnT/7yXEC6ydcAW9h0PYXrYJ7/Fy8LwdbOrUMX/yZY616cllbnjNNzLyMQImOKWNespJLy7TgKN+AybVCyFm0GnsPbKHCojDNokWYiS/g2pSjf1DTIpfNXcf
        Y5ooadXDcoOg9gvwMDKTphlrMDLSopRyvjoVG/0nb8qMu71HrYQnfdl9vlhE00XIN6NegXKh79h3BsnLE76k891C9aLzhrxd5oAthesbSoOjZh330FyQULTWAxCoJuDBCJoNwgLerOv9
        TmCpQn09cFoNmib4enCx35OnYQd/0ylzcLdowD38L2lO3ULLKTm19gynQyYiZ6F5aA3eh1DAfOwfmZebafNJgHGRedlQ0N9FzF1/aJS1y2Jh/8frVhDOSlQ5rTyl0rzq1SbPEB+tNXPx
        V3wBeJ2YJy+tqCsg7snjsQAAAGRBmiRsX1Q9//6+ffC/wjvWJqPSsUvnqr5+8V1b64Rtk5g2yGRbllBlqujzuD7a81rCfpZoD44FOqn5ktT38v4oe+CHD2jCKGlQJrbuMLySKK27u6sE
        ejQoqTqqYmjkRV4QUP9IAAAACEGeQniI/6eBAAAACAGeYXRGf66AAAAACAGeY2pGf66BAAAAZ0GaaEmoQWiZTAr/Xzr+gX61Zt600egmY0tL0KVdRo5zAsbjhgu988NiEFfk9FUgAtqc
        FLYK2zUOlH1Lf45LZFkC8H8rkfu56AtNmAev/cT1dUD4PAJ7ZjljEbLNsbc5drXjdcbQm4EAAAAJQZ6GRREsR6eBAAAACAGepXRGf66BAAAACAGep2pGf66AAAAAY0GarEmoQWyZTAm/
        buoX97yDADmUlBXI8m8YCgwtlNTqDHVbUNT/XXmuz+haM98QQ9Yuk0kf/+Tc8o/hNTXMugqp+ztKIbLI4mSJy0AmYfw8ndGnZqvA/zbWPNHNQkYGUyNmbwAAAA9BnspFFSxHtn/uUt5k
        byEAAAAIAZ7pdEZ/roAAAAAIAZ7rakZ/roAAAAA9QZruSahBbJlMFExnhjd7/czasFQAz0BAszFmz+GIOZoG6KAtX1yv3/JU+yZvBCkMsQVSf5pYPRF7P156qQAAAAgBnw1qRn+ugQAA
        A8ltb292AAAAbG12aGQAAAAAAAAAAAAAAAAAAAPoAAALuAABAAABAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAACAAADGHRyYWsAAABcdGtoZAAAAAMAAAAAAAAAAAAAAAEAAAAAAAALuAAAAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAEAAAAAAQAAA
        ADAAAAAAACRlZHRzAAAAHGVsc3QAAAAAAAAAAQAAC7gAABAAAAEAAAAAApBtZGlhAAAAIG1kaGQAAAAAAAAAAAAAAAAAACgAAAB4AFXEAAAAAAAtaGRscgAAAAAAAAAAdmlkZQAAAAAA
        AAAAAAAAAFZpZGVvSGFuZGxlcgAAAAI7bWluZgAAABR2bWhkAAAAAQAAAAAAAAAAAAAAJGRpbmYAAAAcZHJlZgAAAAAAAAABAAAADHVybCAAAAABAAAB+3N0YmwAAAC/c3RzZAAAAAAA
        AAABAAAAr2F2YzEAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAAAQAAwAEgAAABIAAAAAAAAAAEMTGF2YyBsaWJ4MjY0AAAAAAAAAAAAAAAAAAAAAAAAAAAY//8AAAA1YXZjQwFkAAr/4QAY
        Z2QACqzZRHsBEAAAAwAQAAADAKDxIllgAQAGaOvg5LIs/fj4AAAAABBwYXNwAAAAAQAAAAEAAAAUYnRydAAAAAAAAA/iAAAAAAAAABhzdHRzAAAAAAAAAAEAAAAPAAAIAAAAABRzdHNz
        AAAAAAAAAAEAAAABAAAAiGN0dHMAAAAAAAAADwAAAAEAABAAAAAAAQAAKAAAAAABAAAQAAAAAAEAAAAAAAAAAQAACAAAAAABAAAoAAAAAAEAABAAAAAAAQAAAAAAAAABAAAIAAAAAAEA
        ACgAAAAAAQAAEAAAAAABAAAAAAAAAAEAAAgAAAAAAQAAGAAAAAABAAAIAAAAABxzdHNjAAAAAAAAAAEAAAABAAAADwAAAAEAAABQc3RzegAAAAAAAAAAAAAADwAAA/oAAABoAAAADAAA
        AAwAAAAMAAAAawAAAA0AAAAMAAAADAAAAGcAAAATAAAADAAAAAwAAABBAAAADAAAABRzdGNvAAAAAAAAAAEAAAAwAAAAPXVkdGEAAAA1bWV0YQAAAAAAAAAhaGRscgAAAAAAAAAAbWRp
        cmFwcGwAAAAAAAAAAAAAAAAIaWxzdA==
        """
    private static let webm = """
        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
        """
    /// One frame in a codec the system has no decoder for.
    private static let ffv1 = """
        AAAAFGZ0eXBxdCAgAAACAHF0ICAAAAAId2lkZQAAAHBtZGF0/BWAAASsr5//8ABTyp/sMqf4AAASALQA+zc93oAABKyvn//wAFPKn+wyp/gAABIA/zVHNpwckwAErK+f//AAU8qf7DKn
        +AAAEgBWx9UkEL89AASsr5//8ABTyp/sMqf4AAASAB7BS70AAALTbW9vdgAAAGxtdmhkAAAAAAAAAAAAAAAAAAAD6AAAA+gAAQAAAQAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAB
        AAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgAAAl90cmFrAAAAXHRraGQAAAADAAAAAAAAAAAAAAABAAAAAAAAA+gAAAAAAAAAAAAAAAAAAAAAAAEA
        AAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAABAAAAAQAAAAAAAkZWR0cwAAABxlbHN0AAAAAAAAAAEAAAPoAAAAAAABAAAAAAHXbWRpYQAAACBtZGhkAAAAAAAAAAAAAAAA
        AABAAAAAQAB//wAAAAAALWhkbHIAAAAAbWhscnZpZGUAAAAAAAAAAAAAAAAMVmlkZW9IYW5kbGVyAAABgm1pbmYAAAAUdm1oZAAAAAEAAAAAAAAAAAAAACxoZGxyAAAAAGRobHJ1cmwg
        AAAAAAAAAAAAAAAAC0RhdGFIYW5kbGVyAAAAJGRpbmYAAAAcZHJlZgAAAAAAAAABAAAADHVybCAAAAABAAABFnN0YmwAAACyc3RzZAAAAAAAAAABAAAAokZGVjEAAAAAAAAAAQAAAABG
        Rk1QAAACAAAAAgAAEAAQAEgAAABIAAAAAAAAAAEJTGF2YyBmZnYxAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAY//8AAAAyZ2xibFYrhNGcBS9BPGAm6Vw3b10bdpedOsnEIEMei59VIFEv
        TvihaDubFxN8AwAAAApmaWVsAQAAAAAQcGFzcAAAAAEAAAABAAAAGHN0dHMAAAAAAAAAAQAAAAEAAEAAAAAAHHN0c2MAAAAAAAAAAQAAAAEAAAABAAAAAQAAABRzdHN6AAAAAAAAAGgA
        AAABAAAAFHN0Y28AAAAAAAAAAQAAACQ=
        """
}
