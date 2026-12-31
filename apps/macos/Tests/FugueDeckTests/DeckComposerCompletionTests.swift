import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// The composer's `@` file list and `/` command list.
final class DeckComposerCompletionTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("deck-composer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: scratch)
    }

    private func write(_ relative: String, _ text: String = "", in root: URL? = nil) throws {
        let url = (root ?? scratch).appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    // MARK: - Matching and ranking

    func testFuzzyMatchFindsInitialsAndPrefersTheFileName() {
        XCTAssertNotNil(DeckFuzzyMatch.score("dcv", in: "Sources/FugueDeck/UI/DeckConversationView.swift"))
        XCTAssertNil(DeckFuzzyMatch.score("xyz", in: "Sources/FugueDeck/UI/DeckConversationView.swift"))
        XCTAssertNil(DeckFuzzyMatch.score("vc", in: "cv.swift"), "characters must come in order")

        let inName = DeckFuzzyMatch.score("conv", in: "Sources/FugueDeck/UI/DeckConversationView.swift")!
        let inFolder = DeckFuzzyMatch.score("conv", in: "docs/conventions/readme.md")!
        XCTAssertGreaterThan(inName, inFolder, "a match in the file name beats the same letters in a folder")

        let prefix = DeckFuzzyMatch.score("deckstore", in: "Sources/FugueDeck/Core/DeckStore.swift")!
        let scattered = DeckFuzzyMatch.score("deckstore", in: "Sources/FugueDeck/Core/DeckServerClientStore.swift")!
        XCTAssertGreaterThan(prefix, scattered)
    }

    func testRankingLiftsChangedAndRecentFilesAndListsFoldersForAnEmptyQuery() {
        let entries = [
            "Sources/", "Sources/UI/", "Tests/",
            "Sources/UI/DeckComposerView.swift", "Sources/UI/DeckComposerExtras.swift", "Tests/DeckComposerTests.swift",
        ].map(DeckMentionEntry.init)

        let ranked = DeckMentionIndex.rank(query: "composer", entries: entries, changed: ["Tests/DeckComposerTests.swift"], recent: [])
        XCTAssertEqual(ranked.first?.path, "Tests/DeckComposerTests.swift", "a changed file comes first among equal matches")

        let recent = DeckMentionIndex.rank(query: "composer", entries: entries, changed: [], recent: ["Sources/UI/DeckComposerExtras.swift"])
        XCTAssertEqual(recent.first?.path, "Sources/UI/DeckComposerExtras.swift")

        let empty = DeckMentionIndex.rank(query: "", entries: entries, changed: ["Tests/DeckComposerTests.swift"], recent: [])
        XCTAssertEqual(empty.map(\.path), ["Tests/DeckComposerTests.swift", "Sources/", "Tests/"])

        let folders = DeckMentionIndex.rank(query: "ui", entries: entries, changed: [], recent: [])
        XCTAssertTrue(folders.contains { $0.path == "Sources/UI/" && $0.isDirectory })
    }

    func testTheIndexListsWhatGitTracksPlusUntrackedFilesButNotIgnoredOnes() throws {
        try write(".gitignore", "ignored/\n*.log\n")
        try write("src/app/main.swift")
        try write("src/app/view.swift")
        try write("ignored/secret.txt")
        try write("debug.log")
        let git = Process()
        git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        git.arguments = ["-C", scratch.path, "init", "-q"]
        try git.run()
        git.waitUntilExit()
        let add = Process()
        add.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        add.arguments = ["-C", scratch.path, "add", "src/app/main.swift", ".gitignore"]
        try add.run()
        add.waitUntilExit()

        let paths = Set(DeckMentionIndex.build(root: scratch.path).map(\.path))
        XCTAssertTrue(paths.contains("src/app/main.swift"), "tracked")
        XCTAssertTrue(paths.contains("src/app/view.swift"), "untracked but not ignored")
        XCTAssertTrue(paths.contains("src/") && paths.contains("src/app/"), "folders of the files")
        XCTAssertFalse(paths.contains("ignored/secret.txt"))
        XCTAssertFalse(paths.contains("debug.log"))
    }

    @discardableResult
    private func git(_ args: [String], in dir: URL) throws -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = ["-c", "user.name=deck", "-c", "user.email=deck@example.invalid", "-c", "protocol.file.allow=always", "-C", dir.path] + args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        return p.terminationStatus
    }

    /// Sub-repositories: a submodule's files (tracked and new ones) and a repository nested
    /// without being a submodule are listed file by file, not as one opaque entry.
    func testTheIndexListsTheFilesOfSubmodulesAndNestedRepositories() throws {
        let sub = scratch.appendingPathComponent("sub-origin")
        try write("lib/core.swift", in: sub)
        try git(["init", "-q"], in: sub)
        try git(["add", "."], in: sub)
        try git(["commit", "-q", "-m", "sub"], in: sub)

        let main = scratch.appendingPathComponent("main")
        try write("app/main.swift", in: main)
        try git(["init", "-q"], in: main)
        try git(["add", "."], in: main)
        try git(["commit", "-q", "-m", "main"], in: main)
        XCTAssertEqual(try git(["submodule", "add", "-q", sub.path, "deps/sub"], in: main), 0)
        try git(["commit", "-q", "-m", "add submodule"], in: main)
        try write("deps/sub/lib/new.swift", in: main)
        try write("tools/run.sh", in: main)
        try git(["init", "-q"], in: main.appendingPathComponent("tools"))

        let paths = Set(DeckMentionIndex.build(root: main.path).map(\.path))
        XCTAssertTrue(paths.contains("app/main.swift"))
        XCTAssertTrue(paths.contains("deps/sub/lib/core.swift"), "a submodule's tracked file")
        XCTAssertTrue(paths.contains("deps/sub/lib/new.swift"), "a file just created in a submodule")
        XCTAssertTrue(paths.contains("deps/sub/"))
        XCTAssertFalse(paths.contains("deps/sub"), "the submodule itself is a folder, not a file")
        XCTAssertTrue(paths.contains("tools/run.sh"), "a repository nested without being a submodule")
    }

    func testOutsideGitTheIndexWalksTheFolderAndSkipsDependencies() throws {
        try write("notes/today.md")
        try write("node_modules/pkg/index.js")
        let paths = Set(DeckMentionIndex.build(root: scratch.path).map(\.path))
        XCTAssertTrue(paths.contains("notes/today.md"))
        XCTAssertTrue(paths.contains("notes/"))
        XCTAssertFalse(paths.contains { $0.hasPrefix("node_modules") })
    }

    func testAFolderChipReadsAsAFolder() {
        XCTAssertEqual(DeckContextChip(path: "Sources/UI/").displayLabel, "@UI/")
        XCTAssertEqual(DeckContextChip(path: "Sources/UI/").promptReference, "@Sources/UI/")
        XCTAssertEqual(DeckContextChip(path: "Sources/UI/View.swift").displayLabel, "@View.swift")
    }

    // MARK: - Commands

    func testClaudeCommandsIncludeTheUsersProjectsSkillsAndEnabledPlugins() throws {
        let home = scratch.appendingPathComponent("home")
        let project = scratch.appendingPathComponent("project")
        let plugin = scratch.appendingPathComponent("plugin-install")
        try write(".claude/commands/ship.md", "---\ndescription: Commit and push\n---\nDo it.", in: home)
        try write(".claude/commands/team/standup.md", "# Write the standup\n\nBody", in: home)
        try write(".claude/commands/ship.md", "---\ndescription: \"Ship this project\"\nargument-hint: <branch>\n---\n", in: project)
        try write(".claude/skills/grill/SKILL.md", "---\nname: grill\ndescription: |\n  Interview the user\n  about a plan\n---\n", in: home)
        try write(".claude/skills/internal/SKILL.md", "---\nname: internal\nuser-invocable: false\ndescription: hidden\n---\n", in: home)
        try write("commands/rescue.md", "---\ndescription: Hand the task to Codex\n---\n", in: plugin)
        try write("skills/setup/SKILL.md", "---\nname: setup\ndescription: Set it up\n---\n", in: plugin)
        try write(".claude/settings.json", #"{"enabledPlugins":{"codex@openai-codex":true,"off@market":false}}"#, in: home)
        try write(".claude/plugins/installed_plugins.json",
                  #"{"version":2,"plugins":{"codex@openai-codex":[{"installPath":"\#(plugin.path)"}],"off@market":[{"installPath":"/nowhere"}]}}"#,
                  in: home)

        let commands = DeckComposerCommandCatalog.commands(agent: .claude, isAppServer: false, cwd: project.path, home: home.path)
        func find(_ name: String) -> DeckComposerCommand? { commands.first { $0.name == name } }

        XCTAssertEqual(find("compact")?.source, .builtIn)
        XCTAssertNil(find("model"), "a command that opens a panel in the agent's terminal is not offered")
        XCTAssertEqual(find("ship")?.source, .project, "the project's command shadows the user's")
        XCTAssertEqual(find("ship")?.description, "Ship this project")
        XCTAssertEqual(find("ship")?.insertionText, "/ship ", "a command with arguments leaves room for them")
        XCTAssertEqual(find("standup")?.description, "Write the standup")
        XCTAssertEqual(find("grill")?.description, "Interview the user about a plan")
        XCTAssertNil(find("internal"), "a skill that is not user-invocable")
        XCTAssertEqual(find("codex:rescue")?.source, .plugin("codex"))
        XCTAssertEqual(find("codex:setup")?.source, .plugin("codex"))
        XCTAssertFalse(commands.contains { $0.name.hasPrefix("off:") }, "a disabled plugin")
        XCTAssertEqual(find("clear")?.insertionText, "/clear")
    }

    /// The composer asks for the `/` list while it draws: the store answers from what it last
    /// read and reads the files off the main thread (reading them while drawing held Deck's first
    /// frame, and the frame after each change of workspace). The list fills in once read.
    @MainActor
    func testTheStoreReadsClaudeCommandsOffTheMainThreadAndFillsTheListIn() async throws {
        let project = scratch.appendingPathComponent("project-async")
        try write(".claude/commands/deck-async-probe.md", "---\ndescription: Probe\n---\n", in: project)
        let store = DeckStore(autoStart: false)
        store.beginDraft(hostID: DeckHostConfig.localMac.id, cwd: project.path, agent: .claude)
        XCTAssertEqual(store.composerLocalRoot, project.path)

        let version = store.composerCommandsVersion
        let first = store.composerCommands
        XCTAssertTrue(first.contains { $0.name == "compact" }, "the agent's own commands at once")
        XCTAssertFalse(first.contains { $0.name == "deck-async-probe" }, "the files are not read while the composer draws")

        let deadline = Date().addingTimeInterval(10)
        while store.composerCommandsVersion == version && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertNotEqual(store.composerCommandsVersion, version, "the read landed and views were told")
        let filled = store.composerCommands
        XCTAssertEqual(filled.first { $0.name == "deck-async-probe" }?.source, .project)
        XCTAssertEqual(filled.first { $0.name == "deck-async-probe" }?.description, "Probe")
        XCTAssertTrue(store.customCommandsReading.isEmpty, "a fresh read is not redone")
    }

    func testEachAgentGetsItsOwnCommandsAndAnAppServerThreadGetsDeckActions() {
        let codex = DeckComposerCommandCatalog.commands(agent: .codex, isAppServer: false, cwd: nil, home: nil).map(\.name)
        XCTAssertEqual(codex, ["compact", "review", "init", "new", "btw"])
        let trae = DeckComposerCommandCatalog.commands(agent: .trae, isAppServer: false, cwd: nil, home: nil).map(\.name)
        XCTAssertEqual(trae, ["compact", "init", "btw"])
        let appServer = DeckComposerCommandCatalog.commands(agent: .codex, isAppServer: true, cwd: nil, home: nil)
        XCTAssertEqual(appServer.map(\.action), [.compactThread, .forkThread, .newThread])
        XCTAssertTrue(appServer.allSatisfy { $0.source == .deck })
        let agy = DeckComposerCommandCatalog.commands(agent: .agy, isAppServer: false, cwd: nil, home: nil).map(\.name)
        XCTAssertEqual(agy, ["compact", "clear", "btw"])
        let remoteClaude = DeckComposerCommandCatalog.commands(agent: .claude, isAppServer: false, cwd: nil, home: nil)
        XCTAssertEqual(remoteClaude.map(\.name), ["compact", "clear", "init", "add-dir", "btw"], "a remote host: built-ins only")
    }

    /// A Cursor tab is Cursor's, also when it goes by the name its CLI gives itself, "Grok Build",
    /// and whatever preset it was filed under. A remote host gets its built-ins only.
    func testACursorTabGetsCursorsCommandsUnderEitherName() {
        XCTAssertEqual(DeckAgentPreset.infer(fromAgentName: "Cursor"), .cursor, "how Deck files a Cursor tab")
        XCTAssertEqual(DeckAgentPreset.infer(fromAgentName: "Grok Build"), .cursor, "Cursor's CLI calls itself Grok Build")
        XCTAssertEqual(DeckAgentPreset.infer(fromAgentName: "Grok Build · Fugue"), .cursor)
        XCTAssertNil(DeckAgentPreset.infer(fromAgentName: "Grok"), "a process named grok has no preset")
        XCTAssertEqual(DeckComposerCLI(preset: .cursor), .cursor)
        XCTAssertEqual(DeckComposerCLI(preset: .claude, agentName: "Cursor"), .cursor)
        XCTAssertEqual(DeckComposerCLI(preset: .claude, agentName: "Grok Build"), .cursor)
        let grokBuild = DeckComposerCommandCatalog.commands(agent: .claude, agentName: "Grok Build", isAppServer: false, cwd: nil, home: nil)
        XCTAssertEqual(grokBuild.map(\.name), DeckComposerCommandCatalog.cursorBuiltIns.map(\.name))
        let remote = DeckComposerCommandCatalog.commands(agent: .cursor, agentName: "Cursor", isAppServer: false, cwd: nil, home: nil)
        XCTAssertEqual(remote.map(\.name), ["summarize", "clear", "plan", "ask", "debug", "goal", "commit", "add-dir", "btw"])
        XCTAssertTrue(remote.allSatisfy { $0.source == .builtIn })
        XCTAssertNil(remote.first { $0.name == "model" }, "its model picker opens in the terminal only")
        XCTAssertEqual(remote.first { $0.name == "plan" }?.insertionText, "/plan ", "room for the task")
        XCTAssertEqual(remote.first { $0.name == "summarize" }?.insertionText, "/summarize")
        XCTAssertEqual(DeckComposerCommandCatalog.filter(remote, query: "compact").first?.name, "summarize",
                       "found by what it does: Cursor takes /compact for /summarize too")
    }

    /// Cursor CLI 2026.12.04 reads `.md` commands in `.claude/commands` and `.cursor/commands` (the
    /// project's, then the user's, which win) and skills in `~/.cursor/skills-cursor` and the
    /// `.cursor`, `.claude`, `.codex`, `.grok` and `.agents` skill folders.
    func testCursorCommandsIncludeTheProjectsAndTheUsersCommandsAndSkills() throws {
        let home = scratch.appendingPathComponent("home")
        let project = scratch.appendingPathComponent("project")
        try write(".cursor/commands/hello.md", "# Say hello\n\nReply with HELLO $ARGUMENTS", in: project)
        try write(".claude/commands/ship.md", "# Ship the project", in: project)
        try write(".cursor/commands/ship.md", "---\ndescription: Ship it my way\nargument-hint: <branch>\n---\nShip.", in: home)
        try write(".cursor/commands/team/standup.md", "# In a subfolder", in: project)
        try write(".cursor/skills-cursor/create-rule/SKILL.md", "---\nname: create-rule\ndescription: Create Cursor rules\n---\n", in: home)
        try write(".agents/skills/probe/SKILL.md", "---\nname: probe\ndescription: A probe skill\n---\n", in: project)
        try write(".claude/skills/grill/SKILL.md", "---\nname: Grill me\ndescription: |\n  Interview the user\n  about a plan\n---\n", in: home)
        try write(".codex/skills/internal/SKILL.md", "---\nname: internal\nuser-invocable: false\ndescription: hidden\n---\n", in: home)
        try write(".cursor/skills/clear/SKILL.md", "---\ndescription: shadowed by the built-in\n---\n", in: home)
        try write(".cursor/skills/tool/node_modules/dep/SKILL.md", "---\ndescription: a dependency\n---\n", in: home)
        try write(".cursor/skills/a/dup/SKILL.md", "---\ndescription: first dup\n---\n", in: home)
        try write(".cursor/skills/b/dup/SKILL.md", "---\ndescription: second dup\n---\n", in: home)
        try write(".claude/skills/nameless/SKILL.md", "# A skill without front matter\n\nBody", in: home)

        let commands = DeckComposerCommandCatalog.commands(agent: .cursor, agentName: "Cursor", isAppServer: false,
                                                           cwd: project.path, home: home.path)
        func find(_ name: String) -> DeckComposerCommand? { commands.first { $0.name == name } }

        XCTAssertEqual(Array(commands.prefix(DeckComposerCommandCatalog.cursorBuiltIns.count)), DeckComposerCommandCatalog.cursorBuiltIns)
        XCTAssertEqual(find("hello")?.source, .project)
        XCTAssertEqual(find("hello")?.description, "Say hello")
        XCTAssertEqual(find("ship")?.source, .user, "the user's command replaces the project's of the same name")
        XCTAssertEqual(find("ship")?.description, "Ship it my way")
        XCTAssertEqual(find("ship")?.insertionText, "/ship ")
        XCTAssertNil(find("standup"), "Cursor does not read subfolders of a commands folder")
        XCTAssertEqual(find("create-rule")?.source, .builtIn, "Cursor's own skills")
        XCTAssertEqual(find("probe")?.source, .project)
        XCTAssertEqual(find("grill")?.description, "Interview the user about a plan", "named after its folder, not its title")
        XCTAssertNil(find("Grill me"))
        XCTAssertNil(find("internal"), "a skill that is not user-invocable")
        XCTAssertEqual(commands.filter { $0.name == "clear" }.count, 1)
        XCTAssertEqual(find("clear")?.source, .builtIn)
        XCTAssertNil(find("dep"), "node_modules is not looked into")
        XCTAssertEqual(find("a-dup")?.description, "first dup", "folders of one name are told apart by their path")
        XCTAssertEqual(find("b-dup")?.description, "second dup")
        XCTAssertEqual(find("nameless")?.description, "A skill without front matter")
        let names = commands.map(\.name)
        XCTAssertLessThan(try XCTUnwrap(names.firstIndex(of: "ship")), try XCTUnwrap(names.firstIndex(of: "create-rule")),
                          "commands before skills, as Cursor lists them")

        XCTAssertEqual(DeckComposerCommandCatalog.commands(agent: .cursor, agentName: "Grok Build", isAppServer: false,
                                                           cwd: project.path, home: home.path), commands,
                       "Grok Build is Cursor's CLI: the same commands and skills")
    }

    /// A skill folder in the user's skill folders may be a link to elsewhere (`~/.agents/skills/x`
    /// → a checkout); Cursor follows it there, but not out of a project's.
    func testCursorFollowsLinkedSkillFoldersOnlyInTheHomeFolder() throws {
        let home = scratch.appendingPathComponent("home")
        let project = scratch.appendingPathComponent("project")
        let elsewhere = scratch.appendingPathComponent("elsewhere")
        try write("linked/SKILL.md", "---\ndescription: lives elsewhere\n---\n", in: elsewhere)
        try write("outside/SKILL.md", "---\ndescription: also elsewhere\n---\n", in: elsewhere)
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".agents/skills"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: project.appendingPathComponent(".cursor/skills"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent(".agents/skills/linked"),
                                                   withDestinationURL: elsewhere.appendingPathComponent("linked"))
        try FileManager.default.createSymbolicLink(at: project.appendingPathComponent(".cursor/skills/outside"),
                                                   withDestinationURL: elsewhere.appendingPathComponent("outside"))
        let names = DeckComposerCommandCatalog.scanCursorCustomCommands(cwd: project.path, home: home.path).map(\.name)
        XCTAssertTrue(names.contains("linked"))
        XCTAssertFalse(names.contains("outside"))
    }

    func testFilteringPutsNamePrefixesFirstAndMatchesInitials() {
        let commands = DeckComposerCommandCatalog.claudeBuiltIns + [
            DeckComposerCommand(name: "codex:rescue", description: "Hand the task to Codex", source: .plugin("codex")),
        ]
        XCTAssertEqual(DeckComposerCommandCatalog.filter(commands, query: "c").first?.name, "clear", "shortest name with the prefix first")
        XCTAssertEqual(DeckComposerCommandCatalog.filter(commands, query: "cmp").first?.name, "compact")
        XCTAssertEqual(DeckComposerCommandCatalog.filter(commands, query: "rescue").first?.name, "codex:rescue")
        XCTAssertEqual(DeckComposerCommandCatalog.filter(commands, query: "").count, commands.count)
        XCTAssertTrue(DeckComposerCommandCatalog.filter(commands, query: "zzz").isEmpty)
    }
}

/// Diagnostic: renders the composer with `/` and `@` drafts offscreen and writes PNGs to
/// The `/` and `@` lists float over the conversation: opening one must not change the composer's
/// height, or the conversation above shrinks and its lazy stack can be left blank.
@MainActor
final class DeckComposerPopoverTests: XCTestCase {
    func testOpeningTheCommandListKeepsTheComposerHeight() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let store = DeckStore(autoStart: false)
        store.beginDraft(hostID: DeckHostConfig.localMac.id, cwd: FileManager.default.currentDirectoryPath, agent: .claude)
        XCTAssertFalse(store.composerCommands.isEmpty, "the list needs commands to show")
        let hosting = NSHostingView(rootView: DeckComposerView(store: store, palette: .light).frame(width: 800))
        hosting.frame = NSRect(x: 0, y: 0, width: 800, height: 400)
        let window = NSWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        defer { window.contentView = nil }
        func height(_ draft: String) -> CGFloat {
            store.setDraftText(draft, for: store.activeComposerKey)
            let deadline = Date().addingTimeInterval(0.4)
            while Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                hosting.layoutSubtreeIfNeeded()
            }
            return hosting.fittingSize.height
        }
        let closed = height("")
        XCTAssertEqual(height("/"), closed, accuracy: 0.5)
        XCTAssertEqual(height("/co"), closed, accuracy: 0.5)
        XCTAssertEqual(height("看一下 @"), closed, accuracy: 0.5)
        XCTAssertEqual(height(""), closed, accuracy: 0.5)
    }

    /// Down then Return picks the second entry of the `/` list. The arrow keys come with the
    /// numeric-pad and function flags, which made the editor pass them on to the text view.
    func testArrowKeysAndReturnPickFromTheCommandList() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        func pick(downs: Int) throws -> String {
            let store = DeckStore(autoStart: false)
            store.beginDraft(hostID: DeckHostConfig.localMac.id, cwd: FileManager.default.currentDirectoryPath, agent: .claude)
            let size = NSSize(width: 800, height: 600)
            let hosting = NSHostingView(rootView: DeckComposerView(store: store, palette: .light).frame(width: size.width, height: size.height))
            hosting.frame = NSRect(origin: .zero, size: size)
            let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30000, y: -30000), size: size),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = hosting
            window.orderFrontRegardless()
            defer { window.orderOut(nil); window.contentView = nil }
            func pump() {
                let deadline = Date().addingTimeInterval(0.4)
                while Date() < deadline {
                    RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                    hosting.layoutSubtreeIfNeeded()
                }
            }
            pump()
            var editors: [NSTextView] = []
            func collect(_ view: NSView) {
                if let text = view as? NSTextView { editors.append(text) }
                view.subviews.forEach(collect)
            }
            collect(hosting)
            let editor = try XCTUnwrap(editors.first)
            window.makeFirstResponder(editor)
            store.setDraftText("/", for: store.activeComposerKey)
            pump()
            func key(_ code: UInt16, _ chars: String, _ flags: NSEvent.ModifierFlags) throws {
                let event = try XCTUnwrap(NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, characters: chars,
                    charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code
                ))
                editor.keyDown(with: event)
                pump()
            }
            let down = String(Character(UnicodeScalar(NSDownArrowFunctionKey)!))
            for _ in 0..<downs { try key(125, down, [.numericPad, .function]) }
            try key(36, "\r", [.capsLock])
            return store.draftText(for: store.activeComposerKey)
        }
        let first = try pick(downs: 0)
        let second = try pick(downs: 1)
        XCTAssertNotEqual(first, "/", "Return took the first entry")
        XCTAssertNotEqual(second, "/", "Return took an entry")
        XCTAssertNotEqual(first, second, "Down moved to the next entry")
    }

    /// The list sits above the composer's own frame; a click on a row there still picks it.
    func testClickingARowAboveTheComposerPicksIt() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let store = DeckStore(autoStart: false)
        store.beginDraft(hostID: DeckHostConfig.localMac.id, cwd: FileManager.default.currentDirectoryPath, agent: .claude)
        let size = NSSize(width: 800, height: 600)
        let hosting = NSHostingView(rootView: VStack(spacing: 0) {
            Color.gray
            DeckComposerView(store: store, palette: .light)
        }.frame(width: size.width, height: size.height))
        hosting.frame = NSRect(origin: .zero, size: size)
        // Off screen but ordered in, so it takes `sendEvent` clicks without showing anything.
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30000, y: -30000), size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        window.orderFrontRegardless()
        defer { window.orderOut(nil); window.contentView = nil }
        func pump() {
            let deadline = Date().addingTimeInterval(0.5)
            while Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                hosting.layoutSubtreeIfNeeded()
            }
        }
        store.setDraftText("", for: store.activeComposerKey)
        pump()
        let composerHeight = NSHostingView(rootView: DeckComposerView(store: store, palette: .light).frame(width: size.width)).fittingSize.height
        let query = "/compact"
        store.setDraftText(query, for: store.activeComposerKey)
        pump()
        // From the top: the card starts under the 12 pt fade; the list ends 8 pt above it, and
        // its last row is centred 6 + 15 pt above that.
        let cardTop = size.height - composerHeight + 12
        let rowCenterFromTop = cardTop - 8 - 6 - 15
        XCTAssertLessThan(rowCenterFromTop, cardTop, "the row is outside the composer card")
        let point = NSPoint(x: size.width / 2, y: size.height - rowCenterFromTop)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
            window.sendEvent(event)
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        pump()
        let draft = store.draftText(for: store.activeComposerKey)
        XCTAssertNotEqual(draft, query, "the click picked the row")
        XCTAssertTrue(draft.hasPrefix("/") && draft.hasSuffix(" "), "a command was inserted: \(draft)")
    }
}

/// `FUGUE_DECK_SNAPSHOT_DIR`, for looking at the lists without driving the real window.
@MainActor
final class DeckComposerSnapshotTests: XCTestCase {
    func testRenderTheComposerLists() throws {
        guard let dir = ProcessInfo.processInfo.environment["FUGUE_DECK_SNAPSHOT_DIR"], !dir.isEmpty else {
            throw XCTSkip("set FUGUE_DECK_SNAPSHOT_DIR")
        }
        NSApplication.shared.setActivationPolicy(.accessory)
        let cwd = ProcessInfo.processInfo.environment["FUGUE_DECK_SNAPSHOT_CWD"] ?? FileManager.default.currentDirectoryPath
        let store = DeckStore(autoStart: false)
        store.beginDraft(hostID: DeckHostConfig.localMac.id, cwd: cwd, agent: .claude)
        store.sidebarVisible = false
        store.inspectorVisible = false
        let size = NSSize(width: 1100, height: 760)
        let hosting = NSHostingView(
            rootView: DeckRootView(store: store, palette: .light, onNewThread: { _, _, _ in }, onAddRemoteHost: {})
                .frame(width: size.width, height: size.height)
        )
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        defer { window.contentView = nil }
        func pump(_ seconds: TimeInterval) {
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                hosting.layoutSubtreeIfNeeded()
                hosting.displayIfNeeded()
            }
        }
        func shoot(_ draft: String, _ name: String) throws {
            store.setDraftText(draft, for: store.activeComposerKey)
            _ = store.composerMentionEntries()
            pump(1.5)
            let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
        }
        pump(1.0)
        try shoot("", "composer-empty.png")
        try shoot("/", "composer-slash.png")
        try shoot("/cod", "composer-slash-cod.png")
        try shoot("看一下 @deckstore", "composer-mention.png")
        try shoot("看一下 @", "composer-mention-empty.png")
        try shoot("第一行\n第二行\n第三行", "composer-multiline.png")
        store.modelPickerOpen = true
        try shoot("", "composer-model-picker.png")
        store.modelPickerOpen = false
        // Only this Mac: neither the sidebar nor the strip under the composer names the host.
        XCTAssertFalse(store.hosts.contains { !$0.config.isLocal })
        store.sidebarVisible = true
        try shoot("", "composer-local-only-sidebar.png")
        store.sidebarVisible = false
        print("SNAPSHOT commands \(store.composerCommands.count) mentions \(store.composerMentionEntries().count)")
    }

    /// Tool calls: an edit as a diff, a failed command, a read, a search, a to-do list.
    func testRenderToolCalls() throws {
        guard let dir = ProcessInfo.processInfo.environment["FUGUE_DECK_SNAPSHOT_DIR"], !dir.isEmpty else {
            throw XCTSkip("set FUGUE_DECK_SNAPSHOT_DIR")
        }
        NSApplication.shared.setActivationPolicy(.accessory)
        let store = DeckStore(autoStart: false)
        store.loadDemoShowcase()
        let key = DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: "snap-tools")
        var edit = DeckClaudeTools.summary(name: "Edit", input: [
            "file_path": "/repo/Sources/FugueDeck/UI/DeckPromptEditor.swift",
            "old_string": "", "new_string": "",
        ], cwd: "/repo")
        edit.fileChanges = [DeckToolFileChange.unifiedDiff(path: "Sources/FugueDeck/UI/DeckPromptEditor.swift", text: """
        @@ -93,10 +93,16 @@ public func updateNSView(_ nsView: NSScrollView, context: Context) {
             context.coordinator.parent = self
             guard let textView = context.coordinator.textView else { return }
        +    // Leave the text view alone while an input method is composing.
        +    guard !textView.hasMarkedText() else { return }
         
             if textView.string != text {
                 textView.string = text
        -    textView.placeholderText = placeholder
        -    applyAppearance(to: textView)
        +    if textView.placeholderText != placeholder {
        +        textView.placeholderText = placeholder
        +    }
        """)]
        var bash = DeckClaudeTools.summary(name: "Bash", input: ["command": "swift build --product FugueDeck", "description": "Build"], cwd: nil)
        bash.isError = true
        bash.output = "error: no such module 'FugueCore'"
        var read = DeckClaudeTools.summary(name: "Read", input: ["file_path": "/repo/Sources/FugueDeck/Core/DeckStore.swift"], cwd: "/repo")
        read.resultSummary = "L5190–5260"
        var grep = DeckClaudeTools.summary(name: "Grep", input: ["pattern": "hasMarkedText", "path": "/repo/Sources"], cwd: "/repo")
        grep.resultSummary = "3 个文件"
        let todo = DeckClaudeTools.summary(name: "TodoWrite", input: ["todos": [
            ["content": "Diff 展示", "status": "completed"], ["content": "输入法不被打断", "status": "in_progress"], ["content": "安装并验证", "status": "pending"],
        ]], cwd: nil)
        let codexEdit = DeckToolSummary(name: "Edit", detail: "a, b", fileChanges: DeckToolFileChange.codexChanges([
            "scripts/deploy.sh": ["type": "add", "content": "#!/bin/sh\nset -e\nrsync -a dist/ host:/srv\n"],
            "README.md": ["type": "update", "unified_diff": "@@ -4,2 +4,3 @@\n ## Deploy\n-Run make.\n+Run scripts/deploy.sh.\n+It needs ssh access.\n"],
        ]))
        let steps = [edit, bash, read, grep, todo].enumerated().map { DeckTimelineStep(id: "s\($0.offset)", kind: .tool, tool: $0.element) }
            + [DeckTimelineStep(id: "c1", kind: .commentary, text: "再改一下部署脚本。"), DeckTimelineStep(id: "s9", kind: .tool, tool: codexEdit)]
        let tr = DeckStructuredTranscript(
            agent_name: "Claude Code", activity: .idle, source: "track_a_claude", source_path: nil, approval: nil,
            turns: [
                DeckTranscriptTurn(id: "u1", kind: .user, text: "修一下输入法被打断的问题"),
                DeckTranscriptTurn(id: "a1", kind: .assistant, text: "", steps: steps),
            ],
            viewport_tail: ""
        )
        store.appServerTranscripts[key] = tr
        store.selectAppServerThread(provider: .codex, threadID: "snap-tools")
        store.sidebarVisible = false
        store.inspectorVisible = false
        let size = NSSize(width: 1000, height: 1100)
        let hosting = NSHostingView(
            rootView: DeckRootView(store: store, palette: .dark, onNewThread: { _, _, _ in }, onAddRemoteHost: {})
                .frame(width: size.width, height: size.height)
        )
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        defer { window.contentView = nil }
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            hosting.layoutSubtreeIfNeeded()
            hosting.displayIfNeeded()
        }
        let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: dir).appendingPathComponent("tools.png"))
    }

    /// A Claude Code tab right after `/clear`, and one where slash commands were run.
    func testRenderClearedAndCommandConversations() throws {
        guard let dir = ProcessInfo.processInfo.environment["FUGUE_DECK_SNAPSHOT_DIR"], !dir.isEmpty else {
            throw XCTSkip("set FUGUE_DECK_SNAPSHOT_DIR")
        }
        NSApplication.shared.setActivationPolicy(.accessory)
        func render(_ turns: [DeckTranscriptTurn], to name: String) throws {
            let store = DeckStore(autoStart: false)
            store.loadDemoShowcase()
            store.selectedAppServerThreadKey = nil  // the demo opens on an app-server thread; this is a terminal tab
            store.activeTranscript = DeckStructuredTranscript(
                agent_name: "Claude Code", activity: .idle, source: "track_a_claude", source_path: nil, approval: nil,
                turns: turns, viewport_tail: "Claude Code v2.1.333\n> /clear"
            )
            store.sidebarVisible = false
            store.inspectorVisible = false
            let size = NSSize(width: 900, height: 560)
            let hosting = NSHostingView(rootView: DeckConversationView(store: store, palette: .light).frame(width: size.width, height: size.height))
            hosting.frame = NSRect(origin: .zero, size: size)
            let window = NSWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = hosting
            defer { window.contentView = nil }
            let deadline = Date().addingTimeInterval(1.5)
            while Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                hosting.layoutSubtreeIfNeeded()
                hosting.displayIfNeeded()
            }
            let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
        }
        try render([], to: "cleared.png")
        try render([
            DeckTranscriptTurn(id: "c1", kind: .command, text: "/model opus", output: "Set model to `Opus 4.6` and saved as your default for new sessions"),
            DeckTranscriptTurn(id: "u1", kind: .user, text: "看一下这个 MR 的改动"),
            DeckTranscriptTurn(id: "a1", kind: .assistant, text: "好的，我先读一下 diff。"),
            DeckTranscriptTurn(id: "c2", kind: .command, text: "/compact", output: "Compacted (ctrl+o to see full summary)"),
            DeckTranscriptTurn(id: "u2", kind: .user, text: "asdasd"),
            DeckTranscriptTurn(id: "e1", kind: .system, text: "failed to construct executor: unknown model key MODEL_X: model not found\nError ID: b7487846-2329"),
        ], to: "commands.png")
    }

    /// A prompt sent to a busy agent, and the header without line counts.
    func testRenderAWaitingPrompt() throws {
        guard let dir = ProcessInfo.processInfo.environment["FUGUE_DECK_SNAPSHOT_DIR"], !dir.isEmpty else {
            throw XCTSkip("set FUGUE_DECK_SNAPSHOT_DIR")
        }
        NSApplication.shared.setActivationPolicy(.accessory)
        let store = DeckStore(autoStart: false)
        store.loadDemoShowcase()
        let key = DeckAppServerThreadSummary.makeKey(provider: .codex, threadID: "snap-pending")
        let tr = DeckStructuredTranscript(
            agent_name: "Claude Code", activity: .working, source: "track_a_claude", source_path: nil, approval: nil,
            turns: [
                DeckTranscriptTurn(id: "u1", kind: .user, text: "把性能优化一下"),
                DeckTranscriptTurn(id: "a1", kind: .assistant, text: "", steps: [
                    DeckTimelineStep(id: "c1", kind: .commentary, text: "先看一下刷新路径。"),
                ]),
            ],
            viewport_tail: ""
        )
        store.appServerTranscripts[key] = tr
        store.selectAppServerThread(provider: .codex, threadID: "snap-pending")
        store.threadActivityByKey[key] = .working
        store.sidebarVisible = false
        store.inspectorVisible = false
        store.notePendingPrompt("顺便把单测也跑一下", threadKey: key, transcript: tr)
        let size = NSSize(width: 1100, height: 700)
        let hosting = NSHostingView(
            rootView: DeckRootView(store: store, palette: .light, onNewThread: { _, _, _ in }, onAddRemoteHost: {})
                .frame(width: size.width, height: size.height)
        )
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        defer { window.contentView = nil }
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            hosting.layoutSubtreeIfNeeded()
            hosting.displayIfNeeded()
        }
        let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: dir).appendingPathComponent("pending.png"))
    }
}

/// A prompt typed into a terminal tab shows at once, until the agent writes it to its conversation.
@MainActor
final class DeckPendingPromptTests: XCTestCase {
    private func transcript(_ ids: [(String, DeckTurnKind)]) -> DeckStructuredTranscript {
        DeckStructuredTranscript(
            agent_name: "Claude Code", activity: .working, source: "track_a_claude", source_path: nil, approval: nil,
            turns: ids.map { DeckTranscriptTurn(id: $0.0, kind: $0.1, text: "text of \($0.0)") }, viewport_tail: ""
        )
    }

    func testAPromptShowsUntilTheAgentWritesItEvenWhenSeveralAreQueued() {
        let store = DeckStore(autoStart: false)
        // The agent logs a prompt with its text.
        func said(_ ids: [(String, DeckTurnKind)]) -> DeckStructuredTranscript {
            var tr = transcript(ids)
            for index in tr.turns.indices {
                switch tr.turns[index].id {
                case "u2": tr.turns[index].text = "first"
                case "u3": tr.turns[index].text = "second"
                default: break
                }
            }
            return tr
        }
        var tr = said([("u1", .user), ("a1", .assistant)])
        store.notePendingPrompt("first", threadKey: "t", transcript: tr)
        store.notePendingPrompt("second", threadKey: "t", transcript: tr)
        XCTAssertEqual(store.undeliveredPrompts(for: "t", in: tr).map(\.text), ["first", "second"])

        // The agent takes up the first one; the second is still queued behind it.
        tr = said([("u1", .user), ("a1", .assistant), ("u2", .user), ("a2", .assistant)])
        XCTAssertEqual(store.undeliveredPrompts(for: "t", in: tr).map(\.text), ["second"])

        // The parsed conversation is a window: its oldest turns fall out as new ones come in.
        tr = said([("a1", .assistant), ("u2", .user), ("a2", .assistant)])
        XCTAssertEqual(store.undeliveredPrompts(for: "t", in: tr).map(\.text), ["second"], "a turn leaving the window is not a delivery")

        tr = said([("u2", .user), ("a2", .assistant), ("u3", .user)])
        XCTAssertTrue(store.undeliveredPrompts(for: "t", in: tr).isEmpty)
        XCTAssertTrue(store.undeliveredPrompts(for: "other", in: tr).isEmpty, "per tab")
    }

    /// A prompt that could not be written to the terminal is no longer shown as sent.
    @MainActor
    func testAPromptThatFailedToSendIsNoLongerShown() {
        let store = DeckStore(autoStart: false)
        let tr = transcript([("u1", .user), ("a1", .assistant)])
        store.notePendingPrompt("first", threadKey: "t", transcript: tr)
        store.notePendingPrompt("second", threadKey: "t", transcript: tr)
        store.dropPendingPrompt(sequence: "second\r", threadKey: "t")
        XCTAssertEqual(store.undeliveredPrompts(for: "t", in: tr).map(\.text), ["first"])
        store.dropPendingPrompt(sequence: "first\r", threadKey: "other")
        XCTAssertEqual(store.undeliveredPrompts(for: "t", in: tr).map(\.text), ["first"], "per tab")
    }

    /// A slash command the agent logs is not the delivery of a prompt waiting before it.
    func testASlashCommandTurnDoesNotDeliverAWaitingPrompt() {
        let store = DeckStore(autoStart: false)
        var tr = transcript([("u1", .user)])
        store.notePendingPrompt("do the thing", threadKey: "t", transcript: tr)
        tr = transcript([("u1", .user), ("c1", .command)])
        tr.turns[1].text = "/model opus"
        XCTAssertEqual(store.undeliveredPrompts(for: "t", in: tr).map(\.text), ["do the thing"])
    }

    /// Claude Code takes a prompt sent while it works at its next tool call and logs it only as a
    /// `queued_command` attachment: that is its delivery, shown where it was taken up.
    func testAPromptTakenUpAtTheNextToolCallIsNoLongerQueued() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("deck-injected-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("s.jsonl")
        func lines(_ records: [[String: Any]]) throws -> String {
            try records.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }.joined(separator: "\n")
        }
        let before: [[String: Any]] = [
            ["type": "user", "uuid": "1", "message": ["role": "user", "content": "fix the build"]],
            ["type": "assistant", "uuid": "2", "message": ["role": "assistant", "content": [
                ["type": "tool_use", "id": "t1", "name": "Bash", "input": ["command": "make"]]]]],
            ["type": "user", "uuid": "3", "message": ["role": "user", "content": [
                ["type": "tool_result", "tool_use_id": "t1", "content": "ok"]]]],
        ]
        try lines(before).write(to: path, atomically: true, encoding: .utf8)
        let first = try XCTUnwrap(DeckLocalTrackAReader.parseClaudeTranscript(at: path))
        let store = DeckStore(autoStart: false)
        let sent = DeckStructuredTranscript(agent_name: "Claude Code", activity: .working, source: "track_a_claude",
                                            source_path: path.path, approval: nil, turns: first, viewport_tail: "")
        store.notePendingPrompt("also run the tests", threadKey: "t", transcript: sent)
        XCTAssertEqual(store.undeliveredPrompts(for: "t", in: sent).first?.id.hasPrefix(DeckPendingPrompt.queuedIDPrefix), true)

        let after = before + [
            ["type": "attachment", "uuid": "4", "attachment": ["type": "queued_command", "commandMode": "task-notification",
                                                              "prompt": "<task-notification>done</task-notification>"]],
            ["type": "attachment", "uuid": "5", "attachment": ["type": "queued_command", "commandMode": "prompt",
                                                              "prompt": "also run the tests", "origin": ["kind": "human"]]],
            ["type": "assistant", "uuid": "6", "message": ["role": "assistant", "content": [["type": "text", "text": "Running them too."]]]],
        ]
        try lines(after).write(to: path, atomically: true, encoding: .utf8)
        let turns = try XCTUnwrap(DeckLocalTrackAReader.parseClaudeTranscript(at: path))
        XCTAssertEqual(turns.map(\.kind), [.user, .assistant, .user, .assistant])
        XCTAssertEqual(turns[2].text, "also run the tests", "a background task notification is not the user's")
        XCTAssertEqual(turns[1].steps.first?.tool?.output, "ok", "the tool result stays with its call")
        let taken = DeckStructuredTranscript(agent_name: "Claude Code", activity: .working, source: "track_a_claude",
                                             source_path: path.path, approval: nil, turns: turns, viewport_tail: "")
        XCTAssertTrue(store.undeliveredPrompts(for: "t", in: taken).isEmpty)
    }

    func testACommandIsNotEchoedAsAMessage() {
        let store = DeckStore(autoStart: false)
        let tr = transcript([("u1", .user)])
        store.notePendingPrompt("/compact", threadKey: "t", transcript: tr)
        XCTAssertTrue(store.undeliveredPrompts(for: "t", in: tr).isEmpty)
    }
}

/// Typing with an input method (pinyin and the like): the uncommitted text is "marked", and a
/// refresh of the page must not throw it away.
@MainActor
final class DeckPromptEditorIMETests: XCTestCase {
    @Observable
    final class Model {
        var text = ""
        var height: CGFloat = 34
        var tick = 0
    }

    struct Host: View {
        @Bindable var model: Model
        var body: some View {
            DeckPromptEditor(
                text: $model.text,
                measuredHeight: $model.height,
                placeholder: "输入 \(model.tick)",
                palette: model.tick % 2 == 0 ? .dark : .light,
                onSubmit: {}
            )
            .frame(width: 400, height: 80)
        }
    }

    func testARefreshDoesNotEndAComposition() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let model = Model()
        let hosting = NSHostingView(rootView: Host(model: model))
        hosting.frame = NSRect(x: 0, y: 0, width: 400, height: 80)
        let window = NSWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        defer { window.contentView = nil }
        func pump() {
            for _ in 0..<10 {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                hosting.layoutSubtreeIfNeeded()
            }
        }
        pump()
        func find(_ view: NSView) -> NSTextView? {
            if let tv = view as? NSTextView { return tv }
            for sub in view.subviews { if let tv = find(sub) { return tv } }
            return nil
        }
        let textView = try XCTUnwrap(find(hosting))

        textView.insertText("我想", replacementRange: NSRange(location: NSNotFound, length: 0))
        textView.setMarkedText("ni hao", selectedRange: NSRange(location: 6, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(textView.hasMarkedText())

        // The page refreshes: the theme and placeholder change, and the draft the store holds
        // lags behind what is on screen.
        model.tick += 1
        model.text = "我想"
        pump()
        XCTAssertTrue(textView.hasMarkedText(), "the composition survives a refresh")
        XCTAssertEqual(textView.string, "我想ni hao")

        // The user picks a candidate: the composition is committed, and the draft follows it.
        textView.insertText("你好", replacementRange: textView.markedRange())
        pump()
        XCTAssertFalse(textView.hasMarkedText())
        XCTAssertEqual(textView.string, "我想你好")
        XCTAssertEqual(model.text, "我想你好")
        XCTAssertEqual(textView.textColor, NSColor(DeckPalette.light.fg), "the theme change held back by the composition is applied now")

        // Outside a composition the store's text still wins.
        model.text = "重写"
        model.tick += 1
        pump()
        XCTAssertEqual(textView.string, "重写")
        XCTAssertEqual(textView.textColor, NSColor(DeckPalette.dark.fg))
    }
}

/// 引用: a card above the input, sent as a Markdown quote ahead of the prompt.
@MainActor
final class DeckQuoteTests: XCTestCase {
    func testAQuoteIsSentAheadOfThePromptAndThenCleared() {
        let store = DeckStore(autoStart: false)
        store.loadDemoShowcase()
        store.selectAppServerThread(provider: .codex, threadID: "codex-demo-1")
        let key = store.activeComposerKey
        store.setDraftText("", for: key)
        store.contextChipsByThread[key] = []

        store.addQuote("第一行\n\n第二行", author: "Codex", isExcerpt: true)
        store.addQuote("第一行\n\n第二行", author: "Codex", isExcerpt: true)
        XCTAssertEqual(store.activeQuotes.count, 1, "the same passage is quoted once")
        XCTAssertEqual(store.activeQuotes.first?.previewLines, ["第一行", "第二行"])
        XCTAssertEqual(store.draftText(for: key), "", "the input keeps only what the user writes")

        // A quote alone is not a prompt.
        store.sendComposerMessage()
        XCTAssertEqual(store.activeQuotes.count, 1)

        XCTAssertEqual(
            formatDeckPromptWithQuotes(text: "为什么？", quotes: store.activeQuotes),
            "> Quoting part of Codex's reply:\n> 第一行\n>\n> 第二行\n\n为什么？"
        )
        store.setDraftText("为什么？", for: key)
        store.sendComposerMessage()
        XCTAssertTrue(store.activeQuotes.isEmpty, "sent with the prompt")

        store.addQuote("x", author: "你", isExcerpt: false)
        store.removeQuote(id: store.activeQuotes[0].id)
        XCTAssertTrue(store.activeQuotes.isEmpty)
    }

    func testALongPassageIsCut() {
        let quote = DeckQuote(text: String(repeating: "a", count: DeckQuote.maxCharacters + 50), author: "Codex", isExcerpt: false)
        XCTAssertEqual(quote.text.count, DeckQuote.maxCharacters + 2)
        XCTAssertTrue(quote.text.hasSuffix("\n…"))
    }

    /// The copied selection counts only when it comes from the message being quoted.
    func testASelectionMustBelongToTheMessage() {
        let message = "先看 **`server.rs`** 的改动：\n\n- 端口改为 17777\n- 加了令牌"
        XCTAssertTrue(DeckTextSelection.isPart("server.rs 的改动", of: message), "Markdown markup is not copied")
        XCTAssertTrue(DeckTextSelection.isPart("端口改为 17777\n加了令牌", of: message), "line breaks differ")
        XCTAssertFalse(DeckTextSelection.isPart("别的消息里的话", of: message))
        XCTAssertFalse(DeckTextSelection.isPart(" ", of: message))
    }

    /// A prompt sent while the agent works waits for its current step, and says so.
    func testAPromptSentWhileTheAgentWorksIsQueued() {
        let store = DeckStore(autoStart: false)
        let transcript = DeckStructuredTranscript(
            agent_name: "Claude Code", activity: .idle, source: "track_a_claude", source_path: nil, approval: nil,
            turns: [DeckTranscriptTurn(id: "u1", kind: .user, text: "hi")], viewport_tail: ""
        )
        store.notePendingPrompt("now", threadKey: "t", transcript: transcript)
        XCTAssertFalse(store.undeliveredPrompts(for: "t", in: transcript)[0].id.hasPrefix(DeckPendingPrompt.queuedIDPrefix))

        store.notePendingPrompt("behind it", threadKey: "t", transcript: transcript)
        XCTAssertTrue(store.undeliveredPrompts(for: "t", in: transcript)[1].id.hasPrefix(DeckPendingPrompt.queuedIDPrefix), "behind a waiting prompt")

        store.threadActivityByKey["w"] = .working
        store.notePendingPrompt("while working", threadKey: "w", transcript: transcript)
        XCTAssertTrue(store.undeliveredPrompts(for: "w", in: transcript)[0].id.hasPrefix(DeckPendingPrompt.queuedIDPrefix))
    }
}

/// Tooltips read as in the terminal: the command, and its shortcut in a keycap.
final class DeckTipTests: XCTestCase {
    func testATrailingKeyCombinationBecomesTheKeycap() {
        XCTAssertEqual(DeckTip(parsing: "关闭当前标签页 (⌘W)"), DeckTip("关闭当前标签页", shortcut: "⌘W"))
        XCTAssertEqual(DeckTip(parsing: "切换模型与 Agent (⌘⇧M)"), DeckTip("切换模型与 Agent", shortcut: "⌘⇧M"))
        XCTAssertEqual(DeckTip(parsing: "中断当前任务 (Esc)"), DeckTip("中断当前任务", shortcut: "Esc"))
        XCTAssertEqual(DeckTip(parsing: "切换右侧变更与文件面板（⌘D）"), DeckTip("切换右侧变更与文件面板", shortcut: "⌘D"))
        // Other brackets stay in the title.
        XCTAssertEqual(DeckTip(parsing: "压缩上下文 (Compact)"), DeckTip("压缩上下文 (Compact)"))
        XCTAssertEqual(DeckTip(parsing: "对话操作"), DeckTip("对话操作"))
    }
}
