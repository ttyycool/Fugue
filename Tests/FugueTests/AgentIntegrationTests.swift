import FugueCodingAgents
import FugueControlProtocol
import XCTest
@testable import Fugue

final class AgentIntegrationTests:XCTestCase {
    private func fixture(project:Bool=false)throws->(URL,AgentIntegrationInstaller) {
        let root=URL(fileURLWithPath:"/tmp/fugue-agents-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
        addTeardownBlock{try?FileManager.default.removeItem(at:root)}
        return(root,AgentIntegrationInstaller(.init(root:root,project:project,cli:URL(fileURLWithPath:"/Applications/Fugue App's.app/Contents/Resources/bin/fugue"),environment:[:])))
    }
    func testAccountSetupIdempotenceSharedSkillAndSelectiveRemovalPreserveForeignSettings()throws {
        let(root,installer)=try fixture(),file=root.appendingPathComponent(".claude/settings.json")
        try FileManager.default.createDirectory(at:file.deletingLastPathComponent(),withIntermediateDirectories:true)
        let original:[String:Any]=["custom":true,"hooks":["SessionStart":[["hooks":[["type":"command","command":"printf existing"]]]],"Stop":[["hooks":[["type":"command","command":"printf stop"]]]]]]
        try JSONSerialization.data(withJSONObject:original).write(to:file);try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:file.path)
        let first=try installer.change(install:true,agents:CodingAgent.allCases)
        XCTAssertEqual(first.steps.filter{$0.kind=="skill"}.count,3)
        XCTAssertTrue(installer.status().harnesses.allSatisfy{$0.items.allSatisfy{["current","unsupported"].contains($0.state)}})
        let before=try Data(contentsOf:file);let second=try installer.change(install:true,agents:CodingAgent.allCases)
        XCTAssertTrue(second.steps.allSatisfy{["unchanged","skipped"].contains($0.change)});XCTAssertEqual(try Data(contentsOf:file),before)
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath:file.path)[.posixPermissions]as?NSNumber)?.intValue,0o600)
        _ = try installer.change(install:false)
        XCTAssertEqual(try JSONSerialization.jsonObject(with:Data(contentsOf:file))as?NSDictionary,original as NSDictionary)
        XCTAssertFalse(FileManager.default.fileExists(atPath:root.appendingPathComponent(".agents/skills/fugue/SKILL.md").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath:root.appendingPathComponent(".gemini/config/skills/fugue/SKILL.md").path))
    }
    func testDryRunForeignSkillAndMalformedHookAreNeverSilentlyOverwritten()throws {
        let(root,installer)=try fixture(project:true),skill=installer.context.skill(.claude).appendingPathComponent("SKILL.md"),settings=installer.context.hook(.claude)!
        try FileManager.default.createDirectory(at:skill.deletingLastPathComponent(),withIntermediateDirectories:true)
        let foreign=Data("my existing skill".utf8);try foreign.write(to:skill);try Data("{broken".utf8).write(to:settings)
        let report=try installer.change(install:true,agents:[.claude],dryRun:true)
        XCTAssertTrue(report.hasConflicts);XCTAssertEqual(try Data(contentsOf:skill),foreign)
        _ = try installer.change(install:true,agents:[.claude]);XCTAssertEqual(try Data(contentsOf:skill),foreign);XCTAssertEqual(try String(contentsOf:settings),"{broken")
        let empty=root.appendingPathComponent(".agents/skills/fugue/SKILL.md")
        _ = try installer.change(install:true,agents:[.codex],dryRun:true);XCTAssertFalse(FileManager.default.fileExists(atPath:empty.path))
    }
    func testProjectCodexHookIsUnsupportedAndQuotedAppPathStaysOneArgument()throws {
        let(_,installer)=try fixture(project:true)
        let report=try installer.change(install:true,agents:[.codex])
        XCTAssertEqual(report.steps.filter{$0.kind=="skill"}.count,1)
        XCTAssertTrue(report.steps.filter{$0.kind=="hook"}.allSatisfy{$0.change=="skipped"})
        XCTAssertEqual(installer.status().harnesses.first{$0.id == .codex}?.items.last?.state,"unsupported")
        let text=String(decoding:try installer.stub(),as:UTF8.self)
        XCTAssertTrue(text.contains("'\\''"),"An app path containing an apostrophe must remain one shell argument")
    }
    func testSymlinkConfigurationCannotEscapeSelectedRoot()throws {
        let(root,installer)=try fixture(),outside=URL(fileURLWithPath:"/tmp/fugue-agent-outside-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:outside,withIntermediateDirectories:false);defer{try?FileManager.default.removeItem(at:outside)}
        let secret=outside.appendingPathComponent("settings.json");try Data("{\"keep\":true}".utf8).write(to:secret)
        try FileManager.default.createSymbolicLink(at:root.appendingPathComponent(".claude"),withDestinationURL:outside)
        let report=try installer.change(install:true,agents:[.claude])
        XCTAssertTrue(report.hasConflicts);XCTAssertEqual(try String(contentsOf:secret),"{\"keep\":true}")
        XCTAssertFalse(FileManager.default.fileExists(atPath:outside.appendingPathComponent("skills/fugue/SKILL.md").path))
    }
    func testASkillLinkedToAnotherAgentsIsThatOneAndOneLinkedElsewhereIsTheUsers() throws {
        let (root, installer) = try fixture(), files = FileManager.default
        let at = { (path: String) in root.appendingPathComponent(path).path }
        for folder in [".claude/skills", ".codex", ".gemini/config/skills", "dotfiles/fugue"] {
            try files.createDirectory(atPath: at(folder), withIntermediateDirectories: true)
        }
        try files.createSymbolicLink(atPath: at(".claude/skills/fugue"), withDestinationPath: "../../.agents/skills/fugue")
        try files.createSymbolicLink(atPath: at(".gemini/config/skills/fugue"), withDestinationPath: at("dotfiles/fugue"))
        func skill(_ agent: CodingAgent) -> String? { installer.status().harnesses.first { $0.id == agent }?.items.first?.state }
        XCTAssertEqual([skill(.claude), skill(.codex), skill(.agy)], ["missing", "missing", "linked"])
        for round in 1...2 {
            let on = try installer.change(install: true)
            XCTAssertFalse(on.hasConflicts, "\(on.steps)")
            XCTAssertEqual(on.steps.first { $0.kind == "skill" && $0.change == "created" }?.harnesses, [.claude, .codex])
            XCTAssertEqual([skill(.claude), skill(.codex), skill(.agy)], ["current", "current", "linked"])
            XCTAssertTrue(try installer.change(install: true).steps.allSatisfy { ["unchanged", "skipped"].contains($0.change) })
            // One of the two that share it keeps it.
            let one = try installer.change(install: false, agents: [round == 1 ? .claude : .codex])
            XCTAssertEqual(one.steps.first?.change, "skipped")
            XCTAssertEqual(skill(.codex), "current")
            XCTAssertFalse(try installer.change(install: false).hasConflicts)
            XCTAssertEqual([skill(.claude), skill(.codex), skill(.agy)], ["missing", "missing", "linked"])
            XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: at(".claude/skills/fugue")), "../../.agents/skills/fugue")
            XCTAssertEqual(try files.contentsOfDirectory(atPath: at("dotfiles/fugue")), [])
        }
    }
    func testAFileThatCannotBeWrittenStopsNoOther() throws {
        let (root, installer) = try fixture(), files = FileManager.default
        for folder in [".claude", ".codex", ".cursor"] {
            try files.createDirectory(atPath: root.appendingPathComponent(folder).path, withIntermediateDirectories: true)
        }
        let locked = root.appendingPathComponent(".codex").path
        try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: locked)
        let report = try installer.change(install: true)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked)
        XCTAssertEqual(report.steps.filter { $0.change == "failed" }.map(\.harnesses), [[.codex]])
        XCTAssertTrue(report.hasConflicts && report.steps.allSatisfy { $0.change != "failed" || $0.reason != nil })
        let states = installer.status().harnesses.filter(\.detected).map { $0.items.map(\.state) }
        XCTAssertEqual(states, [["current", "current"], ["current", "missing"], ["current", "current"]])
    }
    func testPrivateTmpAliasInstallsMissingSkillDirectoriesWithoutScopeErrors()throws {
        let(root,_)=try fixture(project:true)
        let alias=URL(fileURLWithPath:root.path.replacingOccurrences(of:"/tmp/",with:"/private/tmp/"))
        let installer=AgentIntegrationInstaller(.init(root:alias,project:true,cli:URL(fileURLWithPath:"/tmp/fugue"),environment:[:]))
        let result=try installer.change(install:true,agents:CodingAgent.allCases)
        XCTAssertFalse(result.hasConflicts)
        XCTAssertTrue(installer.status().harnesses.allSatisfy{$0.items.allSatisfy{["current","unsupported"].contains($0.state)}})
        XCTAssertTrue(FileManager.default.fileExists(atPath:root.appendingPathComponent(".agents/skills/fugue/SKILL.md").path))
    }
    func testAntigravityNamedHookPreservesForeignHooksAndEmitsJSONSessionStart()throws {
        let (root,installer)=try fixture()
        let hooksURL=root.appendingPathComponent(".gemini/config/hooks.json")
        try FileManager.default.createDirectory(at:hooksURL.deletingLastPathComponent(),withIntermediateDirectories:true)
        let original:[String:Any]=[
            "othermonitor-session-monitor":["enabled":true,"SessionStart":[["type":"command","command":"python3 monitor.py","timeout":5]]],
            "orca-status":["PreToolUse":[["type":"command","command":"orca-status hook","timeout":5]]]
        ]
        try JSONSerialization.data(withJSONObject:original).write(to:hooksURL)
        try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:hooksURL.path)

        let first=try installer.change(install:true,agents:[.agy],sessionNaming:true)
        XCTAssertFalse(first.hasConflicts)
        let agyStatus=try XCTUnwrap(installer.status().harnesses.first{$0.id == .agy})
        XCTAssertTrue(agyStatus.session_naming)
        XCTAssertTrue(agyStatus.items.allSatisfy{$0.state=="current"})
        XCTAssertTrue(FileManager.default.fileExists(atPath:root.appendingPathComponent(".gemini/config/skills/fugue/SKILL.md").path))

        let installedDoc=try XCTUnwrap(JSONSerialization.jsonObject(with:try Data(contentsOf:hooksURL))as?[String:Any])
        XCTAssertEqual(installedDoc["othermonitor-session-monitor"]as?NSDictionary,original["othermonitor-session-monitor"]as?NSDictionary)
        XCTAssertEqual(installedDoc["orca-status"]as?NSDictionary,original["orca-status"]as?NSDictionary)
        let fugueGroup=try XCTUnwrap(installedDoc["fugue-session-start"]as?[String:Any])
        XCTAssertEqual(fugueGroup["enabled"]as?Bool,true)
        let handlers=try XCTUnwrap(fugueGroup["SessionStart"]as?[[String:Any]])
        XCTAssertEqual(handlers.count,1)
        XCTAssertEqual(handlers[0]["timeout"]as?Int,5)
        let agyHookCmd = try XCTUnwrap(handlers[0]["command"] as? String)
        XCTAssertTrue(agyHookCmd.contains("--agent agy --feature-session-naming=true"))
        XCTAssertFalse(agyHookCmd.contains("cat >/dev/null"), "SessionStart hook must preserve stdin JSON for session clear detection")
        XCTAssertTrue(agyHookCmd.contains("{}"))
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath:hooksURL.path)[.posixPermissions]as?NSNumber)?.intValue,0o600)

        let second=try installer.change(install:true,agents:[.agy])
        XCTAssertTrue(second.steps.allSatisfy{$0.change=="unchanged"})

        _ = try installer.change(install:false,agents:[.agy])
        XCTAssertEqual(try JSONSerialization.jsonObject(with:Data(contentsOf:hooksURL))as?NSDictionary,original as NSDictionary)
        XCTAssertFalse(FileManager.default.fileExists(atPath:root.appendingPathComponent(".gemini/config/skills/fugue/SKILL.md").path))

        XCTAssertEqual(LocalControlCommand.sessionStartOutput(whoami:nil,agent:.agy,naming:true),"{}")
        XCTAssertNil(LocalControlCommand.sessionStartOutput(whoami:nil,agent:.claude,naming:true))
        let jsonText=try XCTUnwrap(LocalControlCommand.sessionStartOutput(
            whoami:["session_id":"session:s1","window_id":"window:w1","block_id":"block:b1"],
            agent:.agy,
            naming:true
        ))
        let decoded=try XCTUnwrap(JSONSerialization.jsonObject(with:Data(jsonText.utf8))as?[String:Any])
        let injectSteps=try XCTUnwrap(decoded["injectSteps"]as?[[String:Any]])
        let messageDict=try XCTUnwrap(injectSteps.first?["systemMessage"]as?[String:Any])
        let systemMessage=try XCTUnwrap(messageDict["systemMessage"]as?String)
        XCTAssertTrue(systemMessage.contains("session_id: session:s1"))
        XCTAssertTrue(systemMessage.contains("window_id: window:w1"))
        XCTAssertTrue(systemMessage.contains("block_id: block:b1"))
        XCTAssertTrue(systemMessage.contains("--session-naming=true"))
    }
    func testTraexSkillAndHookInstallPreserveForeignEntriesForAccountAndProject()throws {
        XCTAssertEqual(CodingAgent.parse("traex"), .traex)
        XCTAssertEqual(CodingAgent.parse("trae-cli"), .traex)
        XCTAssertEqual(CodingAgent.parse("trae"), .traex)

        for isProject in [false, true] {
            let (root, installer) = try fixture(project: isProject)
            let hooksURL = root.appendingPathComponent(".trae/cli/hooks.json")
            try FileManager.default.createDirectory(at: hooksURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let original: [String: Any] = [
                "version": 1,
                "hooks": [
                    "SessionStart": [
                        ["hooks": [["type": "command", "command": "printf foreign-traex"]]]
                    ],
                    "Stop": [
                        ["hooks": [["type": "command", "command": "printf foreign-stop"]]]
                    ]
                ]
            ]
            try JSONSerialization.data(withJSONObject: original).write(to: hooksURL)

            let first = try installer.change(install: true, agents: [.traex], sessionNaming: true)
            XCTAssertFalse(first.hasConflicts)
            let traexStatus = try XCTUnwrap(installer.status().harnesses.first { $0.id == .traex })
            XCTAssertTrue(traexStatus.session_naming)
            XCTAssertTrue(traexStatus.items.allSatisfy { $0.state == "current" })
            XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(".agents/skills/fugue/SKILL.md").path))

            let installedDoc = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: hooksURL)) as? [String: Any])
            XCTAssertEqual(installedDoc["version"] as? Int, 1)
            let hooks = try XCTUnwrap(installedDoc["hooks"] as? [String: Any])
            let sessionStart = try XCTUnwrap(hooks["SessionStart"] as? [[String: Any]])
            XCTAssertEqual(sessionStart.count, 2)
            XCTAssertEqual(hooks["Stop"] as? NSArray, (original["hooks"] as? [String: Any])?["Stop"] as? NSArray)

            let second = try installer.change(install: true, agents: [.traex])
            XCTAssertTrue(second.steps.allSatisfy { $0.change == "unchanged" })

            _ = try installer.change(install: false, agents: [.traex])
            XCTAssertEqual(try JSONSerialization.jsonObject(with: Data(contentsOf: hooksURL)) as? NSDictionary, original as NSDictionary)
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(".agents/skills/fugue/SKILL.md").path))
        }
    }

    /// Fugue's Stop hook is added once per agent, coexists with foreign hooks (e.g. OtherMonitor),
    /// stays idempotent, and removal deletes only Fugue-owned entries.
    func testTurnHookSetupIsIdempotentAndRemovalPreservesForeignHooks()throws {
        let root=URL(fileURLWithPath:"/tmp/fugue-turn-hooks-"+UUID().uuidString)
        addTeardownBlock{try?FileManager.default.removeItem(at:root)}
        let foreignCommand="/Users/x/.othermonitor/bin/OtherMonitorHooks claude Stop  # othermonitor"
        func write(_ path:String,_ object:[String:Any])throws {
            let url=root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at:url.deletingLastPathComponent(),withIntermediateDirectories:true)
            try JSONSerialization.data(withJSONObject:object).write(to:url)
        }
        try write(".claude/settings.json",["model":"opus","hooks":["Stop":[["matcher":"*","hooks":[["type":"command","command":foreignCommand]]]]]])
        try write(".codex/hooks.json",["hooks":["PreToolUse":[["hooks":[["type":"command","command":"foreign-pre"]]]]]])
        try write(".gemini/config/hooks.json",["othermonitor-session-monitor":["enabled":true,"Stop":[["type":"command","command":"foreign-agy","timeout":5]]]])

        let installer=AgentTurnHookInstaller(.init(root:root,project:false,cli:URL(fileURLWithPath:"/Applications/Fugue App's.app/Contents/Resources/bin/fugue"),environment:[:]))
        _=try installer.change(install:true)
        _=try installer.change(install:true)
        // No Cursor configuration exists here, so its hook is skipped.
        XCTAssertEqual(installer.status().map(\.state),["current","current","current","absent"])

        func json(_ path:String)throws->[String:Any]{try XCTUnwrap(JSONSerialization.jsonObject(with:Data(contentsOf:root.appendingPathComponent(path)))as?[String:Any])}
        let claude=try json(".claude/settings.json")
        XCTAssertEqual(claude["model"]as?String,"opus")
        let claudeStop=try XCTUnwrap((claude["hooks"]as?[String:Any])?["Stop"]as?[[String:Any]])
        let commands=claudeStop.flatMap{($0["hooks"]as?[[String:Any]] ?? []).compactMap{$0["command"]as?String}}
        XCTAssertEqual(commands.count,2,"Foreign hook kept, exactly one Fugue hook after two setups")
        XCTAssertTrue(commands.contains(foreignCommand))
        let fugueCommand=try XCTUnwrap(commands.first{$0.hasSuffix(AgentTurnHookInstaller.hookMarker)})
        XCTAssertTrue(fugueCommand.contains("block call agent_hook"))
        XCTAssertTrue(fugueCommand.contains("FUGUE_PANE"),"The hook is a no-op outside Fugue panes")
        // The command is valid shell, a silent no-op outside a Fugue pane, and agy's variant answers `stop`.
        func run(_ command:String)throws->(Int32,String) {
            let process=Process(),output=Pipe()
            process.executableURL=URL(fileURLWithPath:"/bin/sh")
            process.arguments=["-c",command]
            process.environment=["PATH":"/usr/bin:/bin"]
            process.standardOutput=output
            process.standardInput=FileHandle.nullDevice
            try process.run();process.waitUntilExit()
            return(process.terminationStatus,String(decoding:output.fileHandleForReading.readDataToEndOfFile(),as:UTF8.self))
        }
        let(claudeStatus,claudeOutput)=try run(fugueCommand)
        XCTAssertEqual(claudeStatus,0)
        XCTAssertEqual(claudeOutput,"")

        let agy=try json(".gemini/config/hooks.json")
        XCTAssertNotNil(agy["othermonitor-session-monitor"])
        let agyStop=try XCTUnwrap((agy[AgentTurnHookInstaller.agyGroupName]as?[String:Any])?["Stop"]as?[[String:Any]])
        let(agyStatus,agyOutput)=try run(try XCTUnwrap(agyStop.first?["command"]as?String))
        XCTAssertEqual(agyStatus,0)
        XCTAssertEqual(agyOutput,"{\"decision\":\"stop\"}\n","agy Stop handler returns a decision")

        _=try installer.change(install:false)
        XCTAssertEqual(installer.status().map(\.state),["absent","absent","absent","absent"])
        let claudeAfter=try json(".claude/settings.json")
        let afterCommands=((claudeAfter["hooks"]as?[String:Any])?["Stop"]as?[[String:Any]] ?? []).flatMap{($0["hooks"]as?[[String:Any]] ?? []).compactMap{$0["command"]as?String}}
        XCTAssertEqual(afterCommands,[foreignCommand])
        let codexAfter=try json(".codex/hooks.json")
        XCTAssertNotNil((codexAfter["hooks"]as?[String:Any])?["PreToolUse"])
        XCTAssertNil((codexAfter["hooks"]as?[String:Any])?["Stop"])
        XCTAssertNotNil(try json(".gemini/config/hooks.json")["othermonitor-session-monitor"])
    }

    func testParseSessionStartHookInputHandlesAgentPayloadsAndInvalidInput() {
        let claude = ControlCLIParser.parseSessionStartHookInput(
            Data(#"{"session_id":"abc-123","source":"clear","hook_event_name":"SessionStart"}"#.utf8)
        )
        XCTAssertEqual(claude, ControlCLIParser.SessionStartHookPayload(source: "clear", sessionID: "abc-123", hookEventName: "SessionStart"))

        let codex = ControlCLIParser.parseSessionStartHookInput(
            Data(#"{"session_id":"codex-1","source":"startup"}"#.utf8)
        )
        XCTAssertEqual(codex, ControlCLIParser.SessionStartHookPayload(source: "startup", sessionID: "codex-1", hookEventName: nil))

        let agy = ControlCLIParser.parseSessionStartHookInput(
            Data(#"{"conversationId":"agy-conv-1","hook_event_name":"SessionStart"}"#.utf8)
        )
        XCTAssertEqual(agy, ControlCLIParser.SessionStartHookPayload(source: nil, sessionID: "agy-conv-1", hookEventName: "SessionStart"))

        XCTAssertEqual(ControlCLIParser.parseSessionStartHookInput(Data()), ControlCLIParser.SessionStartHookPayload())
        XCTAssertEqual(ControlCLIParser.parseSessionStartHookInput(Data("not json".utf8)), ControlCLIParser.SessionStartHookPayload())
    }

    func testStatuslineInstallerChainsIdempotentlyUnwrapsLosslesslyAndRespectsOptOut() throws {
        let root = URL(fileURLWithPath: "/tmp/fugue-statusline-install-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let claudeSettingsURL = root.appendingPathComponent(".claude/settings.json")
        let agySettingsURL = root.appendingPathComponent(".gemini/antigravity-cli/settings.json")
        try FileManager.default.createDirectory(at: claudeSettingsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: agySettingsURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        let originalUserCommand = "printf 'my-bar:%s' \"$(cat | wc -c | tr -d ' ')\""
        let originalClaudeDoc: [String: Any] = [
            "model": "opus",
            "statusLine": [
                "type": "command",
                "command": originalUserCommand,
                "padding": 0
            ]
        ]
        try JSONSerialization.data(withJSONObject: originalClaudeDoc).write(to: claudeSettingsURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: claudeSettingsURL.path)

        let originalAgyDoc: [String: Any] = ["theme": "dark"]
        try JSONSerialization.data(withJSONObject: originalAgyDoc).write(to: agySettingsURL)

        let missingCLI = URL(fileURLWithPath: "/Applications/Fugue App's.app/Contents/Resources/bin/fugue")
        let installer = AgentStatuslineInstaller(.init(root: root, project: false, cli: missingCLI, environment: [:]))

        _ = try installer.change(install: true)
        let afterFirstClaudeData = try Data(contentsOf: claudeSettingsURL)
        XCTAssertEqual(installer.status().map(\.state), ["current", "current"])

        // Idempotent second install does not rewrite settings.
        _ = try installer.change(install: true)
        XCTAssertEqual(try Data(contentsOf: claudeSettingsURL), afterFirstClaudeData)
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: claudeSettingsURL.path)[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        let claudeInstalled = try XCTUnwrap(JSONSerialization.jsonObject(with: afterFirstClaudeData) as? [String: Any])
        XCTAssertEqual(claudeInstalled["model"] as? String, "opus")
        let claudeSL = try XCTUnwrap(claudeInstalled["statusLine"] as? [String: Any])
        XCTAssertEqual(claudeSL["padding"] as? Int, 0)
        let wrappedClaudeCmd = try XCTUnwrap(claudeSL["command"] as? String)
        XCTAssertTrue(AgentStatuslineInstaller.isManagedCommand(wrappedClaudeCmd))
        XCTAssertEqual(AgentStatuslineInstaller.extractChainedCommand(from: wrappedClaudeCmd), originalUserCommand)

        // When Fugue CLI binary does not exist at the recorded path, shell fallback runs original command intact.
        let proc = Process()
        let outPipe = Pipe()
        let inPipe = Pipe()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = ["-c", wrappedClaudeCmd]
        proc.environment = ["PATH": "/usr/bin:/bin"]
        proc.standardOutput = outPipe
        proc.standardInput = inPipe
        try proc.run()
        inPipe.fileHandleForWriting.write(Data("hello".utf8))
        try inPipe.fileHandleForWriting.close()
        proc.waitUntilExit()
        XCTAssertEqual(proc.terminationStatus, 0)
        XCTAssertEqual(String(decoding: outPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self), "my-bar:5")

        // Agy fresh install populates stack_with_default: true and enabled: true.
        let agyInstalled = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: agySettingsURL)) as? [String: Any])
        XCTAssertEqual(agyInstalled["theme"] as? String, "dark")
        let agySL = try XCTUnwrap(agyInstalled["statusLine"] as? [String: Any])
        XCTAssertEqual(agySL["type"] as? String, "command")
        XCTAssertEqual(agySL["enabled"] as? Bool, true)
        XCTAssertEqual(agySL["stack_with_default"] as? Bool, true)

        // Moving Fugue to a new path marks outdated and updates without double-wrapping.
        let movedInstaller = AgentStatuslineInstaller(.init(
            root: root, project: false,
            cli: URL(fileURLWithPath: "/Applications/FugueNew.app/Contents/Resources/bin/fugue"),
            environment: [:]
        ))
        XCTAssertEqual(movedInstaller.status().map(\.state), ["outdated", "outdated"])
        _ = try movedInstaller.change(install: true)
        XCTAssertEqual(movedInstaller.status().map(\.state), ["current", "current"])
        let updatedClaudeSL = try XCTUnwrap((try JSONSerialization.jsonObject(with: Data(contentsOf: claudeSettingsURL)) as? [String: Any])?["statusLine"] as? [String: Any])
        XCTAssertEqual(
            AgentStatuslineInstaller.extractChainedCommand(from: try XCTUnwrap(updatedClaudeSL["command"] as? String)),
            originalUserCommand
        )

        // Uninstall restores Claude's original statusLine bit-for-bit and removes Agy's added statusLine key.
        _ = try movedInstaller.change(install: false)
        XCTAssertEqual(movedInstaller.status().map(\.state), ["absent", "absent"])
        XCTAssertEqual(try JSONSerialization.jsonObject(with: Data(contentsOf: claudeSettingsURL)) as? NSDictionary, originalClaudeDoc as NSDictionary)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: Data(contentsOf: agySettingsURL)) as? NSDictionary, originalAgyDoc as NSDictionary)

        // Opt-out respect: enabled: false and non-command type are never overwritten.
        let disabledDoc: [String: Any] = ["statusLine": ["type": "command", "enabled": false, "command": "keep-me"]]
        let promptDoc: [String: Any] = ["statusLine": ["type": "prompt", "command": "keep-prompt"]]
        try JSONSerialization.data(withJSONObject: disabledDoc).write(to: agySettingsURL)
        try JSONSerialization.data(withJSONObject: promptDoc).write(to: claudeSettingsURL)
        _ = try movedInstaller.change(install: true)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: Data(contentsOf: agySettingsURL)) as? NSDictionary, disabledDoc as NSDictionary)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: Data(contentsOf: claudeSettingsURL)) as? NSDictionary, promptDoc as NSDictionary)
    }

    /// Byte for byte fugue-server's (`the_command_is_the_terminals` in `status_line.rs`): either
    /// one reads the other's install as current.
    func testStatuslineCommandIsTheServers() {
        let installer = AgentStatuslineInstaller(.init(
            root: URL(fileURLWithPath: "/tmp"), project: false,
            cli: URL(fileURLWithPath: "/Applications/Fugue App's.app/Contents/Resources/bin/fugue"), environment: [:]
        ))
        XCTAssertEqual(
            installer.command(for: .claude, chainedCommand: " echo 'hi' "),
            #"_fugue_cli=${FUGUE_CLI-}; [ -n "$_fugue_cli" ] || _fugue_cli='/Applications/Fugue App'\''s.app/Contents/Resources/bin/fugue'; if [ -n "${FUGUE_PANE-}" ] && [ -x "$_fugue_cli" ]; then _fugue_sl_in=$(cat; printf .); _fugue_sl_in=${_fugue_sl_in%.}; printf '%s' "$_fugue_sl_in" | "$_fugue_cli" __internal statusline --agent claude >/dev/null 2>&1 || :; printf '%s' "$_fugue_sl_in" | eval 'echo '\''hi'\'''; else eval 'echo '\''hi'\'''; fi # fugue-managed-statusline-v2:ZWNobyAnaGkn"#
        )
        XCTAssertEqual(
            installer.command(for: .agy),
            #"_fugue_cli=${FUGUE_CLI-}; [ -n "$_fugue_cli" ] || _fugue_cli='/Applications/Fugue App'\''s.app/Contents/Resources/bin/fugue'; if [ -n "${FUGUE_PANE-}" ] && [ -x "$_fugue_cli" ]; then "$_fugue_cli" __internal statusline --agent agy >/dev/null 2>&1 || :; fi # fugue-managed-statusline-v2"#
        )
    }

    func testStatuslineWrapperSideTapsOnlyInsideFugueAndIsolatesFailures() throws {
        let root = URL(fileURLWithPath: "/tmp/fugue-statusline-sidetap-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        func makeExecutable(_ name: String, body: String) throws -> URL {
            let url = root.appendingPathComponent(name)
            try Data(body.utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            return url
        }

        func runShell(
            _ command: String,
            stdin: Data,
            env: [String: String]
        ) throws -> (status: Int32, stdout: Data, stderr: Data) {
            let proc = Process()
            let inPipe = Pipe()
            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.executableURL = URL(fileURLWithPath: "/bin/sh")
            proc.arguments = ["-c", command]
            proc.environment = env
            proc.standardInput = inPipe
            proc.standardOutput = outPipe
            proc.standardError = errPipe
            try proc.run()

            let writeGroup = DispatchGroup()
            writeGroup.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer {
                    try? inPipe.fileHandleForWriting.close()
                    writeGroup.leave()
                }
                if !stdin.isEmpty {
                    inPipe.fileHandleForWriting.write(stdin)
                }
            }

            var outData = Data()
            var errData = Data()
            let readGroup = DispatchGroup()
            readGroup.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                readGroup.leave()
            }
            readGroup.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                readGroup.leave()
            }

            writeGroup.wait()
            readGroup.wait()
            proc.waitUntilExit()
            return (proc.terminationStatus, outData, errData)
        }

        let sentinelPath = root.appendingPathComponent("fugue-ran.txt").path
        let failingCLI = try makeExecutable(
            "fake-fugue-fail",
            body: """
                #!/bin/sh
                printf '%s\\n' "$*" > '\(sentinelPath)'
                printf 'bad-stdout\\n'
                printf 'fugue: Unknown option: --agent\\n' >&2
                exit 1
                """
        )

        let captureArgsPath = root.appendingPathComponent("captured-args.txt").path
        let captureStdinPath = root.appendingPathComponent("captured-stdin.bin").path
        let recordingCLI = try makeExecutable(
            "fake-fugue-ok",
            body: """
                #!/bin/sh
                printf '%s' "$*" > '\(captureArgsPath)'
                cat > '\(captureStdinPath)'
                printf 'should-never-reach-stdout\\n'
                printf 'should-never-reach-stderr\\n' >&2
                exit 0
                """
        )

        let userEchoPath = root.appendingPathComponent("user-stdin.bin").path
        let userScript = try makeExecutable(
            "user-statusline.sh",
            body: """
                #!/bin/sh
                cat > '\(userEchoPath)'
                printf 'BAR:%s\\n' "$(wc -c < '\(userEchoPath)' | tr -d ' ')"
                exit "${TEST_USER_EXIT:-0}"
                """
        )

        let installer = AgentStatuslineInstaller(.init(root: root, project: false, cli: failingCLI, environment: [:]))
        let chainedCmd = installer.command(for: .claude, chainedCommand: userScript.path)
        let standaloneCmd = installer.command(for: .agy, chainedCommand: nil)

        // 1. Outside Fugue (no FUGUE_PANE): fugue is never invoked; user output & exit code pass verbatim.
        let outsidePayload = Data("{\"hello\":\"world\"}\n".utf8)
        let outsideResult = try runShell(
            chainedCmd,
            stdin: outsidePayload,
            env: ["PATH": "/usr/bin:/bin", "TEST_USER_EXIT": "7"]
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: sentinelPath), "Must not invoke fugue outside a Fugue pane")
        XCTAssertEqual(outsideResult.status, 7)
        XCTAssertEqual(String(decoding: outsideResult.stdout, as: UTF8.self), "BAR:\(outsidePayload.count)\n")
        XCTAssertEqual(outsideResult.stderr, Data())
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: userEchoPath)), outsidePayload)

        // 2. Inside Fugue, with failing/incompatible fugue binary (exits 1 without reading stdin):
        //    user status bar still receives exact bytes (including trailing newlines and >100KB payload)
        //    and sees zero leaked stdout/stderr from fugue.
        let largePayload = Data((String(repeating: "x", count: 110_000) + "\n\n").utf8)
        let failingCases: [Data] = [
            Data(),
            Data("{\"a\":1}".utf8),
            Data("{\"a\":1}\n".utf8),
            largePayload,
        ]
        for payload in failingCases {
            try? FileManager.default.removeItem(atPath: sentinelPath)
            let res = try runShell(
                chainedCmd,
                stdin: payload,
                env: ["PATH": "/usr/bin:/bin", "FUGUE_PANE": UUID().uuidString, "TEST_USER_EXIT": "3"]
            )
            XCTAssertTrue(FileManager.default.fileExists(atPath: sentinelPath))
            XCTAssertEqual(res.status, 3)
            XCTAssertEqual(String(decoding: res.stdout, as: UTF8.self), "BAR:\(payload.count)\n")
            XCTAssertEqual(res.stderr, Data(), "Fugue errors must never leak to statusLine stderr")
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: userEchoPath)), payload)
        }

        // 3. Inside Fugue, FUGUE_CLI overrides the installed fallback path and both fugue and user script
        //    receive identical stdin bytes while fugue's stdout/stderr remain silenced.
        let okPayload = Data("{\"context_window\":{\"used_percentage\":42}}\n".utf8)
        let okResult = try runShell(
            chainedCmd,
            stdin: okPayload,
            env: [
                "PATH": "/usr/bin:/bin",
                "FUGUE_PANE": UUID().uuidString,
                "FUGUE_CLI": recordingCLI.path,
            ]
        )
        XCTAssertEqual(okResult.status, 0)
        XCTAssertEqual(String(decoding: okResult.stdout, as: UTF8.self), "BAR:\(okPayload.count)\n")
        XCTAssertEqual(okResult.stderr, Data())
        XCTAssertEqual(try String(contentsOfFile: captureArgsPath, encoding: .utf8), "__internal statusline --agent claude")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: captureStdinPath)), okPayload)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: userEchoPath)), okPayload)

        // 4. Standalone (no chained user command, e.g. fresh Agy install):
        //    - Outside Fugue: does not invoke fugue, exits 0 with empty output.
        try? FileManager.default.removeItem(atPath: sentinelPath)
        let standaloneOutside = try runShell(standaloneCmd, stdin: okPayload, env: ["PATH": "/usr/bin:/bin"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: sentinelPath))
        XCTAssertEqual(standaloneOutside.status, 0)
        XCTAssertEqual(standaloneOutside.stdout, Data())
        XCTAssertEqual(standaloneOutside.stderr, Data())

        //    - Inside Fugue with failing binary: silenced, exits 0 with empty output.
        let standaloneFail = try runShell(
            standaloneCmd,
            stdin: okPayload,
            env: ["PATH": "/usr/bin:/bin", "FUGUE_PANE": UUID().uuidString]
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: sentinelPath))
        XCTAssertEqual(standaloneFail.status, 0)
        XCTAssertEqual(standaloneFail.stdout, Data())
        XCTAssertEqual(standaloneFail.stderr, Data())

        //    - Inside Fugue with healthy binary via FUGUE_CLI: receives full stdin and exits 0 silently.
        try? FileManager.default.removeItem(atPath: captureStdinPath)
        let standaloneOK = try runShell(
            standaloneCmd,
            stdin: okPayload,
            env: ["PATH": "/usr/bin:/bin", "FUGUE_PANE": UUID().uuidString, "FUGUE_CLI": recordingCLI.path]
        )
        XCTAssertEqual(standaloneOK.status, 0)
        XCTAssertEqual(standaloneOK.stdout, Data())
        XCTAssertEqual(standaloneOK.stderr, Data())
        XCTAssertEqual(try String(contentsOfFile: captureArgsPath, encoding: .utf8), "__internal statusline --agent agy")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: captureStdinPath)), okPayload)
    }

    func testStatuslineInstallerUpgradesAndRemovesLegacyV1Wrappers() throws {
        let root = URL(fileURLWithPath: "/tmp/fugue-statusline-v1-upgrade-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let claudeSettingsURL = root.appendingPathComponent(".claude/settings.json")
        let agySettingsURL = root.appendingPathComponent(".gemini/antigravity-cli/settings.json")
        try FileManager.default.createDirectory(at: claudeSettingsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: agySettingsURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        let originalUserCommand = "~/.claude/statusline.sh --label 'it'\''s #1' && printf \"%s\" \"$USER\""
        let b64 = AgentStatuslineCommand.encodeBase64UTF8(originalUserCommand)
        let legacyClaudeV1 = "if [ -x '/old/fugue' ]; then exec '/old/fugue' __internal statusline --agent claude --chain-b64 \(b64); else exec /bin/sh -c 'ignored'; fi # fugue-managed-statusline-v1"
        let legacyAgyV1 = "if [ -x '/old/fugue' ]; then exec '/old/fugue' __internal statusline --agent agy; fi # fugue-managed-statusline-v1"

        XCTAssertTrue(AgentStatuslineInstaller.isManagedCommand(legacyClaudeV1))
        XCTAssertTrue(AgentStatuslineInstaller.isManagedCommand(legacyAgyV1))
        XCTAssertEqual(AgentStatuslineInstaller.extractChainedCommand(from: legacyClaudeV1), originalUserCommand)
        XCTAssertNil(AgentStatuslineInstaller.extractChainedCommand(from: legacyAgyV1))

        let writeLegacyFixtures = {
            try JSONSerialization.data(withJSONObject: [
                "statusLine": ["type": "command", "command": legacyClaudeV1, "padding": 0]
            ]).write(to: claudeSettingsURL)
            try JSONSerialization.data(withJSONObject: [
                "theme": "dark",
                "statusLine": ["type": "command", "command": legacyAgyV1, "enabled": true, "stack_with_default": true]
            ]).write(to: agySettingsURL)
        }

        let cliURL = URL(fileURLWithPath: "/Applications/Fugue.app/Contents/Resources/bin/fugue")
        let installer = AgentStatuslineInstaller(.init(root: root, project: false, cli: cliURL, environment: [:]))

        // Upgrade path: legacy v1 reports outdated and upgrades cleanly to v2 without double-wrapping.
        try writeLegacyFixtures()
        XCTAssertEqual(installer.status().map(\.state), ["outdated", "outdated"])
        _ = try installer.change(install: true)
        XCTAssertEqual(installer.status().map(\.state), ["current", "current"])

        let upgradedClaude = try XCTUnwrap((try JSONSerialization.jsonObject(with: Data(contentsOf: claudeSettingsURL)) as? [String: Any])?["statusLine"] as? [String: Any])
        let upgradedClaudeCmd = try XCTUnwrap(upgradedClaude["command"] as? String)
        XCTAssertTrue(upgradedClaudeCmd.contains(AgentStatuslineInstaller.chainedMarkerPrefix))
        XCTAssertFalse(upgradedClaudeCmd.contains("--chain-b64"))
        XCTAssertEqual(AgentStatuslineInstaller.extractChainedCommand(from: upgradedClaudeCmd), originalUserCommand)

        let upgradedAgy = try XCTUnwrap((try JSONSerialization.jsonObject(with: Data(contentsOf: agySettingsURL)) as? [String: Any])?["statusLine"] as? [String: Any])
        let upgradedAgyCmd = try XCTUnwrap(upgradedAgy["command"] as? String)
        XCTAssertTrue(upgradedAgyCmd.hasSuffix(AgentStatuslineInstaller.marker))
        XCTAssertNil(AgentStatuslineInstaller.extractChainedCommand(from: upgradedAgyCmd))

        // Direct removal of legacy v1 also restores Claude's original command and removes Agy's statusLine.
        try writeLegacyFixtures()
        _ = try installer.change(install: false)
        XCTAssertEqual(installer.status().map(\.state), ["absent", "absent"])
        let restoredClaude = try XCTUnwrap((try JSONSerialization.jsonObject(with: Data(contentsOf: claudeSettingsURL)) as? [String: Any])?["statusLine"] as? [String: Any])
        XCTAssertEqual(restoredClaude["command"] as? String, originalUserCommand)
        let restoredAgy = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: agySettingsURL)) as? [String: Any])
        XCTAssertNil(restoredAgy["statusLine"])
        XCTAssertEqual(restoredAgy["theme"] as? String, "dark")
    }

    func testAskHookInstallerInstallsClaudeAndAgyPreToolUseWithExecGuardAndCleanRemoval() throws {
        let root = URL(fileURLWithPath: "/tmp/fugue-ask-hooks-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        func write(_ path: String, _ object: [String: Any]) throws {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: object).write(to: url)
        }
        func json(_ path: String) throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent(path))) as? [String: Any])
        }

        let foreignClaudePre = "echo foreign-pre"
        let originalClaude: [String: Any] = [
            "model": "opus",
            "hooks": [
                "PreToolUse": [["matcher": "Bash", "hooks": [["type": "command", "command": foreignClaudePre]]]]
            ],
        ]
        let originalAgy: [String: Any] = [
            "othermonitor-session-monitor": ["enabled": true, "Stop": [["type": "command", "command": "foreign-agy", "timeout": 5]]]
        ]
        try write(".claude/settings.json", originalClaude)
        try write(".gemini/config/hooks.json", originalAgy)

        let cli = URL(fileURLWithPath: "/Applications/Fugue App's.app/Contents/Resources/bin/fugue")
        let installer = AgentAskHookInstaller(.init(root: root, project: false, cli: cli, environment: [:]))
        _ = try installer.change(install: true)
        let firstClaudeData = try Data(contentsOf: root.appendingPathComponent(".claude/settings.json"))
        // Idempotent second install does not rewrite settings.
        _ = try installer.change(install: true)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(".claude/settings.json")), firstClaudeData)
        XCTAssertEqual(installer.status().map(\.state), ["current", "current"])

        let claudeDoc = try json(".claude/settings.json")
        let claudeHooks = try XCTUnwrap(claudeDoc["hooks"] as? [String: Any])
        let claudePre = try XCTUnwrap(claudeHooks["PreToolUse"] as? [[String: Any]])
        let claudePost = try XCTUnwrap(claudeHooks["PostToolUse"] as? [[String: Any]])
        let claudePostFail = try XCTUnwrap(claudeHooks["PostToolUseFailure"] as? [[String: Any]])
        let askGroup = try XCTUnwrap(claudePre.first { ($0["matcher"] as? String) == "AskUserQuestion" })
        let askCmd = try XCTUnwrap(((askGroup["hooks"] as? [[String: Any]])?.first)?["command"] as? String)
        let askTimeout = try XCTUnwrap(((askGroup["hooks"] as? [[String: Any]])?.first)?["timeout"] as? Int)
        XCTAssertTrue(askCmd.contains("exec "))
        XCTAssertTrue(askCmd.contains("__internal ask-hook --agent claude --phase pre"))
        XCTAssertTrue(askCmd.hasSuffix(AgentAskHookInstaller.hookMarker))
        XCTAssertEqual(askTimeout, AgentAskHookInstaller.hookTimeoutSeconds)
        XCTAssertTrue(claudePost.contains { ($0["matcher"] as? String) == "AskUserQuestion" })
        XCTAssertTrue(claudePostFail.contains { ($0["matcher"] as? String) == "AskUserQuestion" })

        let agyDoc = try json(".gemini/config/hooks.json")
        let agyGroup = try XCTUnwrap(agyDoc[AgentAskHookInstaller.agyGroupName] as? [String: Any])
        XCTAssertEqual(agyGroup["enabled"] as? Bool, true)
        let agyPre = try XCTUnwrap(agyGroup["PreToolUse"] as? [[String: Any]])
        let agyPost = try XCTUnwrap(agyGroup["PostToolUse"] as? [[String: Any]])
        XCTAssertEqual(agyPre.first?["matcher"] as? String, "ask_question")
        XCTAssertEqual(agyPost.first?["matcher"] as? String, "ask_question")
        let agyCmd = try XCTUnwrap(((agyPre.first?["hooks"] as? [[String: Any]])?.first)?["command"] as? String)
        let agyPostCmd = try XCTUnwrap(((agyPost.first?["hooks"] as? [[String: Any]])?.first)?["command"] as? String)
        XCTAssertTrue(agyCmd.contains("--phase pre"))
        XCTAssertTrue(agyPostCmd.contains("--phase post"))

        // Running any installed hook command outside Fugue (or when CLI binary is missing) drains stdin, exits 0, prints nothing.
        for cmd in [askCmd, agyCmd, agyPostCmd] {
            let process = Process()
            let out = Pipe()
            let inp = Pipe()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", cmd]
            process.environment = ["PATH": "/usr/bin:/bin"]
            process.standardOutput = out
            process.standardInput = inp
            try process.run()
            inp.fileHandleForWriting.write(Data(#"{"tool_name":"AskUserQuestion"}"#.utf8))
            try inp.fileHandleForWriting.close()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
            XCTAssertEqual(String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self), "")
        }

        // Removal restores both files cleanly while preserving foreign hooks.
        _ = try installer.change(install: false)
        XCTAssertEqual(installer.status().map(\.state), ["absent", "absent"])
        XCTAssertEqual(try json(".claude/settings.json") as NSDictionary, originalClaude as NSDictionary)
        XCTAssertEqual(try json(".gemini/config/hooks.json") as NSDictionary, originalAgy as NSDictionary)
    }
}
