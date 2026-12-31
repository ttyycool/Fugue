import AppKit
import XCTest
@testable import FugueDeck

/// Files of a remote host that a reply links to: Windows paths are paths, an image or page shows
/// in the side panel through the host's server (`block.read_bytes`), and 下载 saves the file.
@MainActor
final class DeckRemoteFileTests: XCTestCase {
    private typealias Server = DeckTestFugueServer

    func testAWindowsPathIsAPathNotAScheme() throws {
        let link = try XCTUnwrap(URL(string: "D:/repos/MyFirstBoardGame/game/docs/probe/close.png"))
        XCTAssertEqual(link.scheme, "D", "what Foundation makes of it")
        XCTAssertTrue(DeckRemotePath.isDriveLetterLink(link))
        XCTAssertEqual(DeckLinkMenuItem.path(of: link), "D:/repos/MyFirstBoardGame/game/docs/probe/close.png")
        XCTAssertFalse(DeckRemotePath.isDriveLetterLink(try XCTUnwrap(URL(string: "mailto:a@b.c"))))

        let fileLink = try XCTUnwrap(URL(string: "file:///D:/repos/x/review.html"))
        XCTAssertEqual(DeckLinkMenuItem.path(of: fileLink), "D:/repos/x/review.html")

        XCTAssertTrue(DeckRemotePath.isWindowsDrivePath(#"D:\repos\x\a.png"#))
        XCTAssertEqual(DeckRemotePath.name(of: #"D:\repos\x\a.png"#), "a.png")
        XCTAssertEqual(DeckRemotePath.name(of: "game/docs/review.html"), "review.html")
        XCTAssertTrue(DeckRemotePath.rendersAsPage("game/docs/review.HTML"))
        XCTAssertFalse(DeckRemotePath.rendersAsPage("build/game.zip"))

        // 下载 only for a remote host's file.
        XCTAssertEqual(DeckLinkMenuItem.items(for: link, remote: true), [.sidePanel, .download, .copyPath])
        XCTAssertEqual(DeckLinkMenuItem.items(for: link), [.sidePanel, .copyPath])
        XCTAssertEqual(DeckLinkMenuItem.items(for: try XCTUnwrap(URL(string: "https://example.com")), remote: true), [.sidePanel, .browser, .copy])

        // The address of a remote page keeps the drive, so its relative links resolve under it.
        let store = DeckStore(autoStart: false)
        let page = try XCTUnwrap(DeckRemoteFileSchemeHandler.shared.url(store: store, hostID: "h", hostName: "PC", blockID: "block:b",
                                                                        path: #"D:\repos\x\review.html"#))
        XCTAssertEqual(page.absoluteString, "fugue-remote://pc/D:/repos/x/review.html")
        let image = try XCTUnwrap(URL(string: "samples/shot.png", relativeTo: page)).absoluteURL
        XCTAssertEqual(DeckRemoteFileSchemeHandler.path(of: image), "D:/repos/x/samples/shot.png")
    }

    /// On this Mac a Windows path is not opened by the system (which knows no `d:` scheme).
    func testALocalConversationSaysAWindowsPathIsNotHere() {
        let store = DeckStore(autoStart: false)
        XCTAssertTrue(store.openLinkInPreview(URL(string: "D:/repos/x/close.png")!), "Deck takes it")
        guard case .unavailable(let title, let reason, _) = store.previewItem?.content else {
            return XCTFail("expected a note, got \(String(describing: store.previewItem?.content))")
        }
        XCTAssertEqual(title, "close.png")
        XCTAssertTrue(reason.contains("Windows"), reason)
    }

    /// `http://127.0.0.1:…` in a remote host's conversation is the host's own page: it opens through
    /// this Mac's server, in the side panel and in the browser. A public address stays as it is.
    func testARemoteHostsLocalPageOpensThroughIt() async throws {
        let root = "/tmp/fg-rlink-\(UUID().uuidString.prefix(6))"
        try FileManager.default.createDirectory(atPath: root + "/ws", withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: root) }
        try Data("<title>far page</title>".utf8).write(to: URL(fileURLWithPath: root + "/ws/index.html"))
        let far = try Server.startServer(environment: ["FUGUE_REMOTES_FILE": root + "/far.json"])
        defer { far.stop() }
        let near = try Server.startServer(environment: ["FUGUE_REMOTES_FILE": root + "/near.json"])
        defer { near.stop() }

        let pagePort = 40_000 + Int.random(in: 0..<20_000)
        let site = Process()
        site.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        site.arguments = ["-I", "-m", "http.server", "\(pagePort)", "--bind", "127.0.0.1", "--directory", root + "/ws"]
        site.standardOutput = FileHandle.nullDevice
        site.standardError = FileHandle.nullDevice
        try site.run()
        defer { site.terminate() }
        // Listening before the address is asked for: this Mac's server takes the same port when it is free.
        let page = try XCTUnwrap(URL(string: "http://127.0.0.1:\(pagePort)/index.html"))
        try await Server.waitUntil("the site") { (try? await URLSession.shared.data(from: page)) != nil }

        let farClient = try await Server.connectedClient(far)
        defer { farClient.disconnect() }
        let created = try await farClient.rpcRaw(method: "session.create", params: [
            "cwd": root + "/ws", "command": Server.rawInput(["/usr/bin/perl", "-e", "$| = 1; print \"\\e]7501;state=working:app=claude-code\\a\"; sleep 600;"]),
        ])
        let session = try XCTUnwrap(JSONSerialization.jsonObject(with: created) as? [String: Any])
        let sessionID = try XCTUnwrap(session["session_id"] as? String)
        let windowID = try XCTUnwrap((session["windows"] as? [[String: Any]])?.first?["window_id"] as? String)

        let store = DeckStore(autoStart: false, localControlDirectory: near.dir)
        store.deckIsInFront = { false }
        var opened: [URL] = []
        store.openExternalURL = { opened.append($0) }
        defer { store.shutdownAllTransports() }
        try await Server.waitUntil("this Mac's server") {
            await store.connectHost(id: DeckHostConfig.localMac.id)
            return store.connectedClient(hostID: DeckHostConfig.localMac.id) != nil
        }
        let nearClient = try XCTUnwrap(store.connectedClient(hostID: DeckHostConfig.localMac.id))
        let hostID = try await nearClient.addRemoteHost(name: "box", address: "http://127.0.0.1:\(far.port)", token: "tok").id
        try await Server.waitUntil("the host's tab", timeout: 20) {
            if store.connectedClient(hostID: hostID) == nil {
                if !store.hosts.contains(where: { $0.id == hostID }) {
                    store.hosts.append(DeckHostRuntime(config: DeckHostConfig(id: hostID, name: "box", isLocal: false, url: "http://127.0.0.1:\(far.port)", token: "tok")))
                }
                await store.connectHost(id: hostID)
            }
            await store.refreshHostState(id: hostID)
            return store.hosts.first { $0.id == hostID }?.sessions.contains { $0.session_id == sessionID } == true
        }
        store.selectThread(hostID: hostID, sessionID: sessionID, windowID: windowID)
        XCTAssertFalse(store.activeThreadIsLocal)

        let link = try XCTUnwrap(URL(string: "http://127.0.0.1:\(pagePort)/index.html?a=1#top"))
        XCTAssertTrue(store.openClickedLink(link, modifiers: .command))
        try await Server.waitUntil("the browser") { !opened.isEmpty }
        let reachable = try XCTUnwrap(opened.first)
        XCTAssertNotEqual(reachable.port, pagePort, "this Mac's own port \(pagePort) is taken here, by the page itself")
        XCTAssertTrue(reachable.absoluteString.hasSuffix("/index.html?a=1#top"), reachable.absoluteString)
        try await Server.waitUntil("the page", timeout: 15) {
            String(decoding: try await URLSession.shared.data(from: reachable).0, as: UTF8.self).contains("far page")
        }

        XCTAssertTrue(store.openClickedLink(link, modifiers: []))
        try await Server.waitUntil("the side panel") { store.previewItem?.content == .web(reachable) }

        let open = try XCTUnwrap(URL(string: "https://example.com/docs"))
        store.performLinkMenuItem(.browser, url: open)
        try await Server.waitUntil("the public page") { opened.count == 2 }
        XCTAssertEqual(opened.last, open)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        store.linkPasteboard = { board }
        store.performLinkMenuItem(.copy, url: link)
        XCTAssertEqual(board.string(forType: .string), link.absoluteString, "复制链接 keeps the conversation's address")
    }

    func testARemoteHostsImagePageAndBuildOpenAndDownload() async throws {
        let server = try Server.startServer()
        defer { server.stop() }
        let root = "/tmp/fg-rfile-\(UUID().uuidString.prefix(6))"
        let ws = root + "/ws"
        try FileManager.default.createDirectory(atPath: ws + "/docs/samples", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: root + "/build", withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: root) }
        let png = try Self.png(width: 4, height: 3)
        try png.write(to: URL(fileURLWithPath: ws + "/docs/samples/shot.png"))
        try Data("""
            <!doctype html><html><head><title>岚舟三视图</title></head>
            <body><img src="samples/shot.png"></body></html>
            """.utf8).write(to: URL(fileURLWithPath: ws + "/docs/review.html"))
        // Over two pieces of `block.read_bytes`, outside the terminal's folder.
        let build = Data((0..<(1_300_000)).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        try build.write(to: URL(fileURLWithPath: root + "/build/game.zip"))
        let downloads = root + "/downloads"
        try FileManager.default.createDirectory(atPath: downloads, withIntermediateDirectories: true)

        let store = DeckStore(autoStart: false, localControlDirectory: root)
        store.deckIsInFront = { false }
        store.downloadsFolderOverride = URL(fileURLWithPath: downloads)
        defer { store.shutdownAllTransports() }
        let client = try await Server.connectedClient(server)
        defer { client.disconnect() }
        let created = try await client.rpcRaw(method: "session.create", params: [
            // An agent's tab (Deck lists no plain program): it reports itself, then waits.
            "cwd": ws, "command": Server.rawInput(["/usr/bin/perl", "-e", "$| = 1; print \"\\e]7501;state=working:app=claude-code\\a\"; sleep 600;"]),
        ])
        let session = try XCTUnwrap(JSONSerialization.jsonObject(with: created) as? [String: Any])
        let sessionID = try XCTUnwrap(session["session_id"] as? String)
        let windowID = try XCTUnwrap((session["windows"] as? [[String: Any]])?.first?["window_id"] as? String)
        let hostID = await store.attachTestRemoteHost(name: "PC", url: "http://127.0.0.1:\(server.port)", token: "tok")
        try await Server.waitUntil("listed") {
            await store.refreshHostState(id: hostID)
            return store.hosts.first { $0.id == hostID }?.sessions.contains { $0.session_id == sessionID } == true
        }
        store.selectThread(hostID: hostID, sessionID: sessionID, windowID: windowID)
        XCTAssertFalse(store.activeThreadIsLocal)
        let blockID = try XCTUnwrap(store.selectedBlock?.block_id)
        XCTAssertTrue(store.serverSupports(DeckServerFeatureName.fileBytes, blockID: blockID))

        // The menu of a remote file's link has 下载.
        let shotLink = try XCTUnwrap(URL(string: "docs/samples/shot.png"))
        XCTAssertTrue(DeckLinkMenu.makeItems(shotLink, store: store).contains { $0.identifier?.rawValue == "Download" })

        // An image, by its path relative to the terminal's folder: shown from a copy on this Mac.
        XCTAssertTrue(store.openLinkInPreview(shotLink))
        try await Server.waitUntil("the image") {
            if case .image = store.previewItem?.content { return true }
            return false
        }
        guard case .image(let copy) = store.previewItem?.content else { return XCTFail() }
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: copy)), png)
        XCTAssertEqual(store.previewItem?.remote?.path, "docs/samples/shot.png")

        // A page, by its absolute path: rendered, its image loaded by its relative link.
        XCTAssertTrue(store.openLinkInPreview(URL(fileURLWithPath: ws + "/docs/review.html")))
        try await Server.waitUntil("the page") {
            if case .web = store.previewItem?.content { return true }
            return false
        }
        guard case .web(let pageURL) = store.previewItem?.content else { return XCTFail() }
        XCTAssertEqual(pageURL.scheme, DeckRemoteFileSchemeHandler.scheme)
        let model = DeckWebPreviewModel(pageID: "remote-file-test", threadKey: "t", ephemeral: true)
        let failure = await model.loadAndWait(pageURL, timeoutMs: 8000)
        XCTAssertNil(failure)
        let title = try await model.webView.evaluateJavaScript("document.title") as? String
        XCTAssertEqual(title, "岚舟三视图", "read as UTF-8")
        var width = 0
        try await Server.waitUntil("the page's image") {
            width = (try? await model.webView.evaluateJavaScript("document.images[0].complete ? document.images[0].naturalWidth : 0") as? Int) ?? 0
            return width == 4
        }

        // A build: not previewable, offered for download; 下载 saves it whole, twice under two names.
        let buildLink = try XCTUnwrap(URL(string: "../build/game.zip"))
        XCTAssertTrue(store.openLinkInPreview(buildLink))
        try await Server.waitUntil("the note") {
            if case .unavailable = store.previewItem?.content { return store.previewItem?.remote != nil }
            return false
        }
        store.performLinkMenuItem(.download, url: buildLink)
        try await Server.waitUntil("downloaded", timeout: 20) { store.toastMessage?.hasPrefix("已下载") == true }
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: downloads + "/game.zip")), build)
        store.performLinkMenuItem(.download, url: buildLink)
        try await Server.waitUntil("downloaded again", timeout: 20) {
            FileManager.default.fileExists(atPath: downloads + "/game 2.zip") && store.toastMessage?.hasPrefix("已下载") == true
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: downloads).sorted(), ["game 2.zip", "game.zip"], "no .download left")

        // A file that is not there says so.
        XCTAssertTrue(store.openLinkInPreview(URL(string: "D:/nowhere/x.png")!))
        try await Server.waitUntil("the failure") {
            if case .unavailable(_, let reason, _) = store.previewItem?.content { return reason.contains("读取文件失败") }
            return false
        }
    }

    private static func png(width: Int, height: Int) throws -> Data {
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
                                                 samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                                 bytesPerRow: 0, bitsPerPixel: 0))
        rep.setColor(.systemOrange, atX: 1, y: 1)
        return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
    }
}
