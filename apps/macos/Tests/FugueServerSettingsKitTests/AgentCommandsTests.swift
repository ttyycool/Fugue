import AppKit
import SwiftUI
import XCTest
@testable import FugueServerSettingsKit

/// Integrations › Agent Commands: registering commands by hand, what a check says, and the words
/// a command that was not started is explained with.
@MainActor
final class AgentCommandsTests: XCTestCase {
    override func tearDown() {
        ServerSettingsLocalization.language = .english
        super.tearDown()
    }

    private func item(_ id: String, agent: String = "codex", dir: String? = nil) -> AgentCommandDTO {
        AgentCommandDTO(id: id, command: "codex-lab", display_name: "codex-lab", agent: agent, config_dir: dir)
    }

    /// The facts of a check are compared with what is registered, or filled in by now.
    func testACheckIsReadAgainstWhatIsRegistered() {
        let found = AgentCommandCheckDTO(agent: "codex", version: "0.180.0", config_dir: "~/.codex-lab", models: 2)
        XCTAssertEqual(found.finding(agent: "codex", configDir: nil), .usable)
        XCTAssertEqual(found.finding(agent: nil, configDir: ""), .usable, "not chosen yet")
        XCTAssertEqual(found.finding(agent: "codex", configDir: NSHomeDirectory() + "/.codex-lab/"), .usable, "the same folder")
        XCTAssertEqual(found.finding(agent: "codex", configDir: "~/.codex"), .otherFolder)
        XCTAssertEqual(found.finding(agent: "claude", configDir: "~/.codex"), .otherAgent)
        XCTAssertEqual(AgentCommandCheckDTO(version: "1.4.0", config_dir: "~/.team").finding(agent: "codex", configDir: nil), .unknownAgent)
        XCTAssertEqual(AgentCommandCheckDTO(code: "agent_command_missing").finding(agent: "codex", configDir: "~/.codex"), .missing)
        XCTAssertEqual(AgentCommandCheckDTO(code: "agent_command_did_not_start").finding(agent: nil, configDir: nil), .didNotStart)
        let unread = AgentCommandCheckDTO(code: "agent_command_config_dir_unreadable", agent: "codex")
        XCTAssertEqual(unread.finding(agent: "codex", configDir: "~/.codex-lab"), .folderUnreadable)
        XCTAssertEqual(unread.finding(agent: "codex", configDir: ""), .usable, "nothing to compare once it is emptied")
    }

    /// Every reason has words of its own in both languages, with its parts and never its code.
    func testAReasonIsWordedInTheSettingsLanguage() throws {
        let kinds: [AgentCommandProblem.Kind] = [.invalid, .secret, .duplicate, .configDirPath, .notRegistered, .missing, .didNotStart,
                                                 .otherAgent, .configDir, .configDirUnreadable, .noModels]
        let details = AgentCommandDetails(word: "codex-lab", registered: "~/.codex-lab", found: "~/.codex")
        for language in ServerSettingsLanguage.allCases {
            ServerSettingsLocalization.language = language
            for kind in kinds {
                let problem = AgentCommandProblem(kind: kind, details: details)
                let text = problem.reason + problem.advice
                XCTAssertFalse(problem.reason.isEmpty || text.contains("agent_command") || text.contains("%@"), text)
                let chinese = text.range(of: #"\p{Han}"#, options: .regularExpression) != nil
                XCTAssertEqual(chinese, language == .simplifiedChinese, text)
            }
        }
        ServerSettingsLocalization.language = .simplifiedChinese
        XCTAssertEqual(AgentCommandProblem(kind: .configDir, details: details).reason,
                       "配置目录和登记的不一致：登记的是 ~/.codex-lab，这次启动用的是 ~/.codex。")
        let refused = try XCTUnwrap(AgentCommandProblem(errorMessage: "agent_command_missing: whatever the server says", details: details))
        XCTAssertEqual(refused.reason, "找不到命令 codex-lab。")
        XCTAssertNil(AgentCommandProblem(errorMessage: "cwd_missing: /tmp/x"))
    }

    func testTheFormSavesWhatWasFilledInAndSaysWhyNot() async throws {
        let (store, transport) = SettingsFixtures.store()
        await store.start()
        defer { store.stop() }
        XCTAssertEqual(store.agentCommands.map(\.display_name).first, "codex-lab")

        let form = AgentCommandEditorModel()
        form.command = " codex-lab "
        XCTAssertTrue(form.isDuplicate(in: store.agentCommands))
        form.command = "codex-team --profile x"
        XCTAssertFalse(form.canSave(in: store.agentCommands), "the agent is the user's to choose")
        form.agent = "codex"
        XCTAssertTrue(form.canSave(in: store.agentCommands), "a check is not needed")

        // A check fills in the empty folder; another command takes that away again.
        transport.replies["agent.commands.check"] = ["code": NSNull(), "agent": "codex", "version": "0.180.0", "config_dir": "~/.codex-team", "models": 3]
        await form.runCheck(store)
        XCTAssertEqual((form.configDir), "~/.codex-team")
        XCTAssertTrue(form.configDirRead)
        form.command = "codex-other"
        XCTAssertEqual(form.configDir, "")
        XCTAssertNil(form.check)
        // One the user typed stays, and is compared.
        form.configDir = "~/.codex-mine"
        await form.runCheck(store)
        XCTAssertEqual(form.configDir, "~/.codex-mine")
        XCTAssertEqual(form.finding, .otherFolder)

        transport.replies["agent.commands.add"] = ["command": ["id": "c9"]]
        let taken = await form.save(store)
        XCTAssertTrue(taken)
        let sent = try XCTUnwrap(transport.lastParams("agent.commands.add"))
        XCTAssertEqual(sent as NSDictionary, ["command": "codex-other", "name": "", "agent": "codex", "config_dir": "~/.codex-mine", "config_dir_read": false])

        // An edit names its entry; a refusal is said in the form alone.
        let edit = AgentCommandEditorModel(store.agentCommands[1])
        XCTAssertEqual(edit.command, "claude-work --profile team")
        edit.configDir = "work"
        transport.replies["agent.commands.update"] = nil
        let refused = await edit.save(store)
        XCTAssertFalse(refused)
        XCTAssertNotNil(edit.problem)
        XCTAssertNil(store.errors[.agentCommands])
        XCTAssertEqual(transport.lastParams("agent.commands.update")?["id"] as? String, "c2")
    }

    /// Asked for by hand; it fills in an empty folder and touches nothing else.
    func testACheckOfARegisteredCommandFillsInItsEmptyFolder() async throws {
        let (store, transport) = SettingsFixtures.store()
        await store.start()
        defer { store.stop() }
        XCTAssertEqual(transport.count("agent.commands.check"), 0, "nothing is checked by itself")
        transport.replies["agent.commands.check"] = ["code": NSNull(), "agent": "claude", "version": "2.1.348", "config_dir": "~/.claude-work", "models": 2]
        transport.replies["agent.commands.update"] = ["command": ["id": "c2"]]
        await store.checkAgentCommand(store.agentCommands[1])
        XCTAssertEqual(try XCTUnwrap(transport.lastParams("agent.commands.update")) as NSDictionary,
                       ["id": "c2", "config_dir": "~/.claude-work", "config_dir_read": true])
        await store.checkAgentCommand(store.agentCommands[2])
        XCTAssertEqual(transport.count("agent.commands.update"), 1, "a folder that is filled in stays")
        XCTAssertEqual(store.agentCommandChecks["c3"]?.agent, "claude")
        XCTAssertEqual(AgentCommandEditorModel.word(of: "CLAUDE_CONFIG_DIR=~/.x claude-work --profile team"), "claude-work")
    }

    /// Whose folder is not compared is told so in the form: by the server's word (an earlier one
    /// did not compare Antigravity's).
    func testTheFormSaysWhoseFolderIsNotCompared() async throws {
        func heights(compared: [String]) async -> [String: CGFloat] {
            let (store, transport) = SettingsFixtures.store()
            transport.replies["agent.commands.list"] = ["commands": [Any](), "config_dir_checked": compared]
            await store.start()
            defer { store.stop() }
            return Dictionary(uniqueKeysWithValues: ["codex", "agy", "cursor"].map { agent in
                let model = AgentCommandEditorModel()
                (model.command, model.agent) = ("team-agent", agent)
                return (agent, NSHostingView(rootView: AgentCommandEditorSheet(model: model, store: store, done: {}).frame(width: 500)).fittingSize.height)
            })
        }
        let now = await heights(compared: ["claude", "codex", "traex", "agy"])
        XCTAssertEqual(now["agy"], now["codex"])
        XCTAssertNotEqual(now["cursor"], now["codex"])
        let earlier = await heights(compared: ["claude", "codex", "traex"])
        XCTAssertEqual(earlier["agy"], earlier["cursor"])
    }

    /// The page and the form in their states, for a person to look at (`SS_RENDER_DIR`).
    func testThePageAndItsFormRender() async throws {
        let path = ProcessInfo.processInfo.environment["SS_RENDER_DIR"]
            ?? (NSTemporaryDirectory() as NSString).appendingPathComponent("fugue-server-settings-renders")
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (language, dark) in [(ServerSettingsLanguage.english, false), (.simplifiedChinese, false), (.simplifiedChinese, true)] {
            ServerSettingsLocalization.language = language
            let suffix = "\(language.rawValue)-\(dark ? "dark" : "light")"
            func write(_ name: String, _ view: some View, width: CGFloat, height: CGFloat? = nil) throws {
                let view = view.background(Color(nsColor: .windowBackgroundColor))
                let height = height ?? ceil(NSHostingView(rootView: view.frame(width: width)).fittingSize.height)
                let png = try ServerSettingsRenderTests.png(view, size: NSSize(width: width, height: height), dark: dark)
                XCTAssertGreaterThan(png.count, 4_000, name)
                try png.write(to: folder.appendingPathComponent("agent-commands-\(name)-\(suffix).png"))
            }
            let (empty, transport) = SettingsFixtures.store()
            transport.replies["agent.commands.list"] = ["commands": [Any](), "config_dir_checked": ["claude", "codex", "traex", "agy"]]
            await empty.start()
            try write("empty", ServerSettingsDetail(store: empty, navigation: ServerSettingsNavigation(page: .agentCommands)), width: 525, height: 140)
            empty.stop()

            let (store, _) = SettingsFixtures.store()
            await store.start()
            store.agentCommandChecks = [
                "c1": AgentCommandCheckDTO(agent: "codex", version: "0.180.0", config_dir: "~/.codex-lab", models: 4),
                "c3": AgentCommandCheckDTO(code: "agent_command_config_dir", agent: "codex", version: "0.181.0", config_dir: "~/.codex-lab", models: 4),
            ]
            try write("list", ServerSettingsDetail(store: store, navigation: ServerSettingsNavigation(page: .agentCommands)), width: 525, height: 260)

            func form(_ name: String, _ fill: (AgentCommandEditorModel) -> Void) throws {
                let model = AgentCommandEditorModel()
                fill(model)
                try write(name, AgentCommandEditorSheet(model: model, store: store, done: {}), width: 500)
            }
            try form("form-unknown") {
                $0.command = "team-agent"
                $0.configDir = "~/.team-agent"
                $0.configDirRead = true
                $0.check = AgentCommandCheckDTO(version: "1.4.0", config_dir: "~/.team-agent")
            }
            try form("form-missing") {
                $0.command = "no-such"
                $0.agent = "codex"
                $0.check = AgentCommandCheckDTO(code: "agent_command_missing", details: AgentCommandDetails(word: "no-such"))
            }
            try form("form-folder") {
                $0.command = "codex-team"
                $0.agent = "codex"
                $0.configDir = "~/.codex"
                $0.check = AgentCommandCheckDTO(agent: "codex", version: "0.180.0", config_dir: "~/.codex-team", models: 2)
            }
            try write("form-edit", AgentCommandEditorSheet(model: AgentCommandEditorModel(store.agentCommands[0]), store: store, done: {}), width: 500)
            store.stop()
        }
    }
}
