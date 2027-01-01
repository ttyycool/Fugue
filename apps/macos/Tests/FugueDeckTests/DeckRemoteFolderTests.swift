import Foundation
import XCTest
@testable import FugueDeck

/// A new session's folder is a folder of the host it runs on (user report 2026-12-13: a session
/// made on a remote host was offered, and started in, this Mac's folders). The folders offered
/// are that host's, `~` is that host's home, the folder is checked there before anything starts
/// (a missing one held with the message kept, "创建并打开" / "修改路径"), and an older server
/// that cannot be asked starts as before, with a notice of where the session opened.
@MainActor
final class DeckRemoteFolderTests: XCTestCase {
    private typealias Server = DeckTestFugueServer

    // MARK: Paths per host

    func testTildeIsTheHostsHome() {
        XCTAssertEqual(DeckHostPath.resolve("~/proj", home: "/home/dev"), "/home/dev/proj")
        XCTAssertEqual(DeckHostPath.resolve(" ~ ", home: "/home/dev/"), "/home/dev")
        XCTAssertEqual(DeckHostPath.resolve("/srv/app/", home: "/home/dev"), "/srv/app")
        XCTAssertEqual(DeckHostPath.resolve("~/proj", home: nil), "~/proj", "the host's server expands it")
        XCTAssertEqual(DeckHostPath.abbreviate("/home/dev/proj", home: "/home/dev"), "~/proj")
        XCTAssertEqual(DeckHostPath.abbreviate("/home/devx", home: "/home/dev"), "/home/devx")
        XCTAssertEqual(DeckHostPath.abbreviate("/home/dev", home: "/home/dev"), "~")
    }

    func testWhatTheInputCompletes() {
        XCTAssertEqual(DeckHostPath.completionQuery("~/projects/f")?.folder, "~/projects/")
        XCTAssertEqual(DeckHostPath.completionQuery("~/projects/f")?.prefix, "f")
        XCTAssertEqual(DeckHostPath.completionQuery("/srv/")?.prefix, "")
        XCTAssertEqual(DeckHostPath.completionQuery("~")?.folder, "~/")
        XCTAssertNil(DeckHostPath.completionQuery("proj"))
    }

    func testAStartInTheHomeIsAMissingFolder() {
        let home = DeckHostHome(home: "/home/dev", canonical: "/data/home/dev")
        XCTAssertTrue(DeckHostPath.startedElsewhere(requested: "/home/dev/gone", reported: "/home/dev", home: home))
        XCTAssertTrue(DeckHostPath.startedElsewhere(requested: "/home/dev/gone", reported: "/data/home/dev", home: home))
        XCTAssertFalse(DeckHostPath.startedElsewhere(requested: "/home/dev/app", reported: "/home/dev/app/", home: home))
        XCTAssertFalse(DeckHostPath.startedElsewhere(requested: "/home/dev", reported: "/data/home/dev", home: home), "home itself")
        XCTAssertFalse(DeckHostPath.startedElsewhere(requested: "/link/app", reported: "/real/app", home: home), "a link, not the home")
        XCTAssertTrue(DeckHostPath.startedElsewhere(requested: "/srv/gone", reported: "/root", home: nil))
    }

    func testAServersRefusalNamesTheProblemAndPath() {
        let err = NSError(domain: "FugueDeckRPC", code: 10, userInfo: [NSLocalizedDescriptionKey: "cwd_missing: /home/dev/new"])
        XCTAssertEqual(DeckFolderProblem.refusal(err)?.0, .missing)
        XCTAssertEqual(DeckFolderProblem.refusal(err)?.1, "/home/dev/new")
        let notDir = NSError(domain: "x", code: 1, userInfo: [NSLocalizedDescriptionKey: "cwd_not_dir: /etc/hosts"])
        XCTAssertEqual(DeckFolderProblem.refusal(notDir)?.0, .notFolder)
        XCTAssertNil(DeckFolderProblem.refusal(NSError(domain: "x", code: 1)))
    }

    // MARK: Folders offered (no server)

    private func makeStore() throws -> DeckStore {
        let control = NSTemporaryDirectory() + "deck-rcwd-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: control, withIntermediateDirectories: true)
        return DeckStore(autoStart: false, localControlDirectory: control)
    }

    private func session(_ id: String, cwd: String) -> DeckSessionSnapshot {
        let blk = DeckBlockSnapshot(
            block_id: "b-\(id)", window_id: "w-\(id)", session_id: id, title: "zsh", label: nil,
            program_name: "zsh", cwd: cwd, cols: 80, rows: 24, pid: 1, foreground_group: 1,
            starting: false, exited: nil, output_seq: 1, statuses: [:]
        )
        let win = DeckWindowSnapshot(window_id: "w-\(id)", session_id: id, label: "", focused_block_id: blk.block_id, blocks: [blk])
        return DeckSessionSnapshot(session_id: id, label: id, cwd: cwd, active_window_id: win.window_id, revision: 1, windows: [win])
    }

    /// A remote host with a tab in /srv/app, this Mac with a tab in a folder of this Mac.
    private func storeWithARemoteHost(home: String? = "/home/dev", remoteSessions: Bool = true) throws -> (DeckStore, String) {
        let store = try makeStore()
        let remote = "devbox"
        var runtime = DeckHostRuntime(config: DeckHostConfig(id: remote, name: "Devbox", isLocal: false, url: "http://127.0.0.1:1", token: ""))
        runtime.isConnected = true
        if remoteSessions {
            runtime.sessions = [session("s-remote", cwd: "/srv/app")]
            runtime.allSessions = runtime.sessions
        }
        store.hosts.append(runtime)
        if let i = store.hosts.firstIndex(where: { $0.config.isLocal }) {
            store.hosts[i].sessions = [session("s-mac", cwd: NSHomeDirectory() + "/mac-project")]
            store.hosts[i].allSessions = store.hosts[i].sessions
        }
        if let home { store.hostHomes[remote] = DeckHostHome(home: home, canonical: nil) }
        return (store, remote)
    }

    func testARemoteHostOffersOnlyItsOwnFolders() throws {
        let (store, remote) = try storeWithARemoteHost()
        store.rememberUsedFolder(hostID: remote, path: "/home/dev/started-by-deck")
        store.serverRecentFoldersByHost[remote] = ["/home/dev/from-server", "/srv/app"]

        let folders = store.newSessionFolders(hostID: remote)
        XCTAssertEqual(folders, ["/srv/app", "/home/dev/started-by-deck", "/home/dev/from-server"])
        XCTAssertFalse(folders.contains { $0.hasPrefix(NSHomeDirectory()) }, "never this Mac's folders: \(folders)")

        // This Mac keeps its own list (its tabs, its home), and no remote folder.
        let mac = store.newSessionFolders(hostID: DeckHostConfig.localMac.id)
        XCTAssertTrue(mac.contains(NSHomeDirectory() + "/mac-project"))
        XCTAssertTrue(mac.contains(NSHomeDirectory()))
        XCTAssertFalse(mac.contains("/srv/app"))

        // The composer's list follows the draft's host.
        store.beginDraft(hostID: remote, cwd: nil, agent: .claude)
        XCTAssertEqual(store.recentWorkspaceDirectories, folders)
        XCTAssertEqual(store.abbreviatedPath("/home/dev/from-server", hostID: remote), "~/from-server")
    }

    func testARemoteDraftStartsInTheHostsFolderNeverThisMacs() throws {
        let (store, remote) = try storeWithARemoteHost()
        // From a local draft in a folder of this Mac.
        store.beginDraft(hostID: DeckHostConfig.localMac.id, cwd: NSHomeDirectory() + "/mac-project", agent: .claude)
        store.beginDraft(hostID: remote, cwd: nil, agent: .claude)
        XCTAssertEqual(store.effectiveComposerCwd, "/srv/app", "the host's most recent folder")

        // Switching the draft's host takes the new host's folder.
        store.beginDraft(hostID: DeckHostConfig.localMac.id, cwd: NSHomeDirectory() + "/mac-project", agent: .claude)
        store.updateDraftHost(remote)
        XCTAssertEqual(store.effectiveComposerCwd, "/srv/app")
        store.updateDraftHost(DeckHostConfig.localMac.id)
        XCTAssertFalse(store.effectiveComposerCwd.hasPrefix("/srv"), store.effectiveComposerCwd)

        // No folder known there: its home, as its server reports it.
        let (bare, bareRemote) = try storeWithARemoteHost(remoteSessions: false)
        bare.beginDraft(hostID: bareRemote, cwd: nil, agent: .claude)
        XCTAssertEqual(bare.effectiveComposerCwd, "/home/dev")
        // Home not known yet: `~`, for its server to resolve.
        let (unknown, unknownRemote) = try storeWithARemoteHost(home: nil, remoteSessions: false)
        unknown.beginDraft(hostID: unknownRemote, cwd: nil, agent: .claude)
        XCTAssertEqual(unknown.effectiveComposerCwd, "~")
    }

    func testTildeTypedForARemoteDraftIsThatHostsHome() throws {
        let (store, remote) = try storeWithARemoteHost()
        store.beginDraft(hostID: remote, cwd: nil, agent: .claude)
        store.updateDraftCwd("~/proj")
        XCTAssertEqual(store.effectiveComposerCwd, "/home/dev/proj", "not this Mac's home")
        XCTAssertEqual(store.abbreviatedPath(store.effectiveComposerCwd, hostID: remote), "~/proj")

        store.beginDraft(hostID: DeckHostConfig.localMac.id, cwd: nil, agent: .claude)
        store.updateDraftCwd("~/proj")
        XCTAssertEqual(store.effectiveComposerCwd, NSHomeDirectory() + "/proj")
    }

    // MARK: A missing folder on this Mac

    func testAMissingFolderOnThisMacHoldsTheMessage() throws {
        let store = try makeStore()
        let missing = NSTemporaryDirectory() + "deck-rcwd-missing-\(UUID().uuidString)/proj"
        store.beginDraft(hostID: DeckHostConfig.localMac.id, cwd: missing, agent: .claude)
        store.setDraftText("fix the build", for: store.activeComposerKey)
        store.sendComposerMessage()

        guard case .problem(let prompt)? = store.folderSheet else { return XCTFail("no prompt: \(String(describing: store.folderSheet))") }
        XCTAssertEqual(prompt.problem, .missing)
        XCTAssertEqual(prompt.path, missing)
        XCTAssertEqual(prompt.hostName, "Local Mac")
        XCTAssertEqual(store.draftText(for: DeckStore.draftComposerKey), "fix the build", "kept")
        XCTAssertNil(store.shownOutgoingTurn, "nothing sent")
        XCTAssertNotNil(store.activeDraft)

        // Not a folder: only "修改路径", which opens the input with the path.
        let file = NSTemporaryDirectory() + "deck-rcwd-file-\(UUID().uuidString)"
        FileManager.default.createFile(atPath: file, contents: Data("x".utf8))
        defer { try? FileManager.default.removeItem(atPath: file) }
        store.folderSheet = nil
        store.updateDraftCwd(file)
        store.sendComposerMessage()
        guard case .problem(let notDir)? = store.folderSheet else { return XCTFail("no prompt") }
        XCTAssertEqual(notDir.problem, .notFolder)
        store.editFolderPath()
        guard case .pathInput(let input)? = store.folderSheet else { return XCTFail("no input") }
        XCTAssertEqual(input.initialText, DeckHostPath.abbreviate(file, home: NSHomeDirectory()))
        XCTAssertEqual(input.retry, .composerSend(composerKey: DeckStore.draftComposerKey))
        XCTAssertEqual(store.draftText(for: DeckStore.draftComposerKey), "fix the build")
    }

    // MARK: A real remote server

    /// A server with its own HOME (unlike this Mac's) and a stub `claude` first on its PATH, so
    /// nothing real runs.
    private func startRemote() throws -> (Server.RunningServer, home: String) {
        let home = "/tmp/fg-rcwd-home-\(UUID().uuidString.prefix(6))"
        let bin = home + "/.local/bin"
        try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: home + "/projects/fugue", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: home + "/projects/web", withIntermediateDirectories: true)
        let stub = bin + "/claude"
        try "#!/bin/sh\nprintf 'STUB-CLAUDE %s\\n' \"$*\"\nexec sleep 600\n".write(toFile: stub, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub)
        let server = try Server.startServer(environment: ["HOME": home, "PATH": "\(bin):/usr/bin:/bin", "SHELL": "/bin/sh"])
        return (server, home)
    }

    private func attachedStore(_ server: Server.RunningServer) async throws -> (DeckStore, String) {
        let control = "/tmp/fg-rcwd-ctl-\(UUID().uuidString.prefix(6))"
        try FileManager.default.createDirectory(atPath: control, withIntermediateDirectories: true)
        let store = DeckStore(autoStart: false, localControlDirectory: control)
        store.deckIsInFront = { false }
        // Up and answering first.
        let probe = try await Server.connectedClient(server)
        probe.disconnect()
        let hostID = await store.attachTestRemoteHost(name: "devbox", url: "http://127.0.0.1:\(server.port)", token: "tok")
        await store.refreshHostFolders(hostID: hostID, force: true)
        return (store, hostID)
    }

    /// A folder as a terminal reports it (/tmp is /private/tmp on macOS).
    private func real(_ path: String) -> String { URL(fileURLWithPath: path).resolvingSymlinksInPath().path }

    private func serverBlocks(_ server: Server.RunningServer) async throws -> [DeckBlockSnapshot] {
        let raw = try await Server.connectedClient(server)
        defer { raw.disconnect() }
        return try await raw.fetchState().sessions.flatMap(\.windows).flatMap(\.blocks)
    }

    func testTheRemoteHostsHomeFoldersAndCompletionComeFromItsServer() async throws {
        let (server, home) = try startRemote()
        defer { server.stop(); try? FileManager.default.removeItem(atPath: home) }
        let (store, remote) = try await attachedStore(server)
        defer { store.shutdownAllTransports() }

        XCTAssertTrue(store.supportsFolderRPCs(hostID: remote))
        XCTAssertEqual(store.hostHomes[remote]?.home, home, "the server's home, not this Mac's")
        XCTAssertEqual(store.resolveTypedPath("~/projects", hostID: remote), home + "/projects")

        // The input's completion asks the host's server.
        let found = await store.folderCompletions(hostID: remote, typed: "~/projects/f")
        XCTAssertEqual(found, ["~/projects/fugue/"])
        let all = await store.folderCompletions(hostID: remote, typed: "~/projects/")
        XCTAssertEqual(all, ["~/projects/fugue/", "~/projects/web/"])

        // Its recent folders: where its terminals are.
        let raw = try await Server.connectedClient(server)
        defer { raw.disconnect() }
        _ = try await raw.rpcRaw(method: "session.create", params: ["cwd": home + "/projects/web", "command": ["/bin/sh"]])
        await store.refreshHostFolders(hostID: remote, force: true)
        XCTAssertTrue(store.serverRecentFoldersByHost[remote]?.contains(home + "/projects/web") == true,
                      "\(String(describing: store.serverRecentFoldersByHost[remote]))")
        XCTAssertFalse(store.newSessionFolders(hostID: remote).contains(NSHomeDirectory()))
    }

    /// The first message of a draft on a remote host, in a folder that is not there: nothing
    /// starts and the message stays; "创建并打开" makes the folder there and sends it on as if
    /// nothing had happened, in that folder.
    func testCreateAndOpenMakesTheRemoteFolderAndSendsTheFirstMessage() async throws {
        let (server, home) = try startRemote()
        defer { server.stop(); try? FileManager.default.removeItem(atPath: home) }
        let (store, remote) = try await attachedStore(server)
        defer { store.shutdownAllTransports() }
        let before = try await serverBlocks(server).count

        store.beginDraft(hostID: remote, cwd: nil, agent: .claude)
        store.updateDraftCwd("~/projects/new-app")
        XCTAssertEqual(store.effectiveComposerCwd, home + "/projects/new-app")
        store.setDraftText("add a README", for: store.activeComposerKey)
        store.sendComposerMessage()

        try await Server.waitUntil("the prompt") { store.folderSheet != nil }
        guard case .problem(let prompt)? = store.folderSheet else { return XCTFail("\(String(describing: store.folderSheet))") }
        XCTAssertEqual(prompt.problem, .missing)
        XCTAssertEqual(prompt.path, home + "/projects/new-app")
        XCTAssertEqual(prompt.shownPath, "~/projects/new-app")
        XCTAssertEqual(prompt.hostName, "devbox")
        XCTAssertTrue(prompt.message.contains("~/projects/new-app 在 devbox 上不存在"), prompt.message)
        XCTAssertEqual(store.draftText(for: DeckStore.draftComposerKey), "add a README", "the message is kept")
        XCTAssertNil(store.shownOutgoingTurn)
        let blocksNow = try await serverBlocks(server).count
        XCTAssertEqual(blocksNow, before, "nothing started on the host")

        await store.createFolderAndContinue()
        var isDir: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: home + "/projects/new-app", isDirectory: &isDir) && isDir.boolValue, "made on the host")
        XCTAssertNil(store.folderSheet)
        // Sent on: shown as the outgoing prompt, out of the composer, and the agent's terminal
        // starts in the folder.
        XCTAssertEqual(store.shownOutgoingTurn?.text, "add a README")
        XCTAssertEqual(store.draftText(for: DeckStore.draftComposerKey), "")
        try await Server.waitUntil("a terminal in the folder", timeout: 15) {
            try await self.serverBlocks(server).contains { self.real($0.cwd) == self.real(home + "/projects/new-app") }
        }
        try await Server.waitUntil("remembered for the host") {
            store.deckUsedFoldersByHost[remote]?.first == home + "/projects/new-app"
        }
        // And the message reaches the agent's terminal there (the stub echoes what is typed).
        let raw = try await Server.connectedClient(server)
        defer { raw.disconnect() }
        let blocks = try await serverBlocks(server)
        let block = try XCTUnwrap(blocks.first { self.real($0.cwd) == self.real(home + "/projects/new-app") })
        try await Server.waitUntil("the message typed into the agent", timeout: 40) {
            (try? await raw.captureBlockPlain(blockID: block.block_id))?.contains("add a README") == true
        }
    }

    /// "修改路径" from the prompt: the input with the path; a folder that is there sends on.
    func testEditPathThenSendsInTheNewFolder() async throws {
        let (server, home) = try startRemote()
        defer { server.stop(); try? FileManager.default.removeItem(atPath: home) }
        let (store, remote) = try await attachedStore(server)
        defer { store.shutdownAllTransports() }

        store.beginDraft(hostID: remote, cwd: home + "/nope", agent: .claude)
        store.setDraftText("hello", for: store.activeComposerKey)
        store.sendComposerMessage()
        try await Server.waitUntil("the prompt") { store.folderSheet != nil }
        store.editFolderPath()
        guard case .pathInput(let input)? = store.folderSheet else { return XCTFail("no input") }
        XCTAssertEqual(input.initialText, "~/nope")
        XCTAssertEqual(input.hostName, "devbox")

        store.confirmPathInput("~/projects/fugue")
        // Sent on: out of the composer, no prompt, the agent's terminal in the new folder.
        try await Server.waitUntil("sent on") { store.draftText(for: DeckStore.draftComposerKey).isEmpty }
        XCTAssertNil(store.folderSheet)
        try await Server.waitUntil("a terminal in the folder", timeout: 15) {
            try await self.serverBlocks(server).contains { self.real($0.cwd) == self.real(home + "/projects/fugue") }
        }
    }

    /// What the prompt carries goes to the host first: its agent is given the paths there.
    func testAttachmentsForARemoteAgentGoToItsHost() async throws {
        let (server, home) = try startRemote()
        defer { server.stop(); try? FileManager.default.removeItem(atPath: home) }
        let (store, remote) = try await attachedStore(server)
        defer { store.shutdownAllTransports() }
        let notes = home + "/my notes.md"
        // More than one request's worth.
        let text = Data(String(repeating: "0123456789abcde\n", count: 40_000).utf8)
        try text.write(to: URL(fileURLWithPath: notes))
        let png = DeckTestImages.png(width: 12, height: 9)
        let pb = NSPasteboard(name: NSPasteboard.Name("deck-remote-attach-\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }

        store.beginDraft(hostID: remote, cwd: home + "/projects/web", agent: .claude)
        XCTAssertTrue(store.composerTakesAttachments)
        XCTAssertTrue(store.attachFiles([DeckAttachments.chip(forFile: notes)]))
        pb.clearContents()
        pb.setData(png, forType: .png)
        XCTAssertTrue(store.attachFromPasteboard(pb))
        XCTAssertEqual(store.activeContextChips.map(\.kind), [.file, .pastedImage])
        // A folder cannot go: it leaves the composer, and the user is told.
        XCTAssertTrue(store.attachFiles([DeckAttachments.chip(forFile: home + "/projects")]))
        try await Server.waitUntil("the folder refused") { store.activeContextChips.count == 2 }
        XCTAssertEqual(store.toastMessage, "文件夹无法传到远端主机，请添加文件")

        // Sent at once: it waits for the files, and goes by itself.
        store.setDraftText("look at these", for: store.activeComposerKey)
        store.sendComposerMessage()
        try await Server.waitUntil("sent on") { store.draftText(for: DeckStore.draftComposerKey).isEmpty }
        XCTAssertTrue(store.contextChipsByThread[DeckStore.draftComposerKey]?.isEmpty ?? true)
        XCTAssertTrue(store.attachmentUploads.isEmpty)
        let sent = try XCTUnwrap(store.shownOutgoingTurn?.text)
        XCTAssertTrue(sent.hasSuffix("look at these"), sent)
        XCTAssertFalse(sent.contains(home), "no path of this Mac: \(sent)")
        let paths = DeckAttachments.mentionedImagePaths(in: sent)
        XCTAssertEqual(paths.count, 1, sent)
        XCTAssertEqual(paths.first.flatMap { FileManager.default.contents(atPath: $0) }, png)
        let kept = try XCTUnwrap(sent.split(separator: " ").compactMap { word -> String? in
            let path = word.trimmingCharacters(in: CharacterSet(charactersIn: "@\"\n"))
            return path.hasSuffix("notes.md") ? path : nil
        }.first, sent)
        XCTAssertEqual(FileManager.default.contents(atPath: kept), text, "whole, sent in pieces")
        for path in paths + [kept] { try? FileManager.default.removeItem(at: URL(fileURLWithPath: path).deletingLastPathComponent()) }
    }

    /// A host whose server is older than that says so, and the prompt stays.
    func testAnOlderServerTakesNoAttachments() async throws {
        let (server, home) = try startRemote()
        defer { server.stop(); try? FileManager.default.removeItem(atPath: home) }
        let (store, remote) = try await attachedStore(server)
        defer { store.shutdownAllTransports() }
        store.directServerFeatures[remote]?.removeAll { $0 == "attachments.v1" }
        let image = home + "/shot.png"
        try DeckTestImages.png(width: 4, height: 4).write(to: URL(fileURLWithPath: image))
        // Added for an agent on this Mac, then the draft moves to the host.
        store.beginDraft(hostID: DeckHostConfig.localMac.id, cwd: home, agent: .claude)
        XCTAssertTrue(store.attachFiles([DeckContextChip(path: image, kind: .image)]))
        store.updateDraftHost(remote)
        store.setDraftText("this one", for: store.activeComposerKey)
        XCTAssertFalse(store.composerTakesAttachments)
        store.sendComposerMessage()
        XCTAssertEqual(store.toastMessage, "更新 devbox 上的 Fugue Server 后，那里的对话才能添加附件")
        XCTAssertEqual(store.draftText(for: DeckStore.draftComposerKey), "this one")
        XCTAssertEqual(store.activeContextChips.count, 1)
    }

    /// The server refuses a folder that went missing after it was checked (`require_cwd`): no
    /// terminal in its home, and Deck knows why.
    func testTheServerRefusesAMissingFolderDeckAsksFor() async throws {
        let (server, home) = try startRemote()
        defer { server.stop(); try? FileManager.default.removeItem(atPath: home) }
        let (store, remote) = try await attachedStore(server)
        defer { store.shutdownAllTransports() }

        let launched = await store.createThread(hostID: remote, agent: .claude, sessionLabel: "", cwd: home + "/gone")
        XCTAssertNil(launched)
        XCTAssertEqual(store.lastFolderRefusal?.problem, .missing)
        XCTAssertEqual(store.lastFolderRefusal?.path, home + "/gone")
        let inHome = try await serverBlocks(server).filter { $0.cwd == home && $0.program_name != "sh" }
        XCTAssertTrue(inHome.isEmpty, "no agent started in the home instead: \(inHome.map(\.program_name))")
    }

    /// A server without `fs.*` (older than Deck): it starts as before, in its home, and Deck says
    /// the folder was not found there and where the session opened.
    func testAnOlderServerStartsAsBeforeAndSaysWhereItOpened() async throws {
        let (server, home) = try startRemote()
        defer { server.stop(); try? FileManager.default.removeItem(atPath: home) }
        let (store, remote) = try await attachedStore(server)
        defer { store.shutdownAllTransports() }
        store.directServerFeatures[remote]?.removeAll { $0 == DeckServerFeatureName.fsDirs }
        XCTAssertFalse(store.supportsFolderRPCs(hostID: remote))

        store.beginDraft(hostID: remote, cwd: home + "/projects/missing", agent: .claude)
        store.setDraftText("hello", for: store.activeComposerKey)
        store.sendComposerMessage()
        XCTAssertNil(store.folderSheet, "not asked: an older server cannot say")
        XCTAssertEqual(store.shownOutgoingTurn?.text, "hello", "sent as before")
        try await Server.waitUntil("the notice", timeout: 15) { store.lastFolderFallbackNotice != nil }
        let notice = try XCTUnwrap(store.lastFolderFallbackNotice)
        XCTAssertTrue(notice.contains("~/projects/missing 在 devbox 上不存在"), notice)
        XCTAssertTrue(notice.hasSuffix("已在 ~ 打开"), notice)
        XCTAssertNil(store.deckUsedFoldersByHost[remote], "a folder it did not open in is not remembered")
    }
}
