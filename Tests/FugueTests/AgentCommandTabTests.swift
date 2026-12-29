import FugueServerSettingsKit
import SwiftUI
import XCTest
@testable import Fugue

/// A tab whose agent runs on a command the user registered: the command's name comes first, its
/// agent's icon carries the mark, and one that was not reopened says so and can be tried again.
final class AgentCommandTabTests: XCTestCase {
    private func pane(program: String, command: ServerAgentCommandDTO?) throws -> TerminalPane {
        let block = ServerBlockSnapshotDTO(
            block_id: "block:\(UUID().uuidString)", window_id: "window:w", session_id: "session:s", title: "", label: nil,
            program_name: program, cwd: "/srv/web", cols: 80, rows: 24, cell_width: 9, cell_height: 20, pid: 0,
            foreground_group: 0, starting: false, exited: nil, output_seq: 0, statuses: [:], agent_command: command)
        let pane = try TerminalPane(serverClient: FugueServerClient(remoteHostID: UUID(), remoteHostName: "devbox"), block: block)
        addTeardownBlock { pane.detach() }
        return pane
    }

    private func meta(program: String, title: String = "", command: ServerAgentCommandDTO?) -> ServerBlockMetaDTO {
        ServerBlockMetaDTO(block_id: "b", title: title, label: nil, program_name: program, cwd: "/srv/web", pid: 0,
                           foreground_group: 0, exited: nil, statuses: [:], agent_command: command)
    }

    private static let running = ServerAgentCommandDTO(id: "c", name: "codex-lab", state: "running", agent: "codex")
    private static let failed = ServerAgentCommandDTO(
        id: "c", name: "codex-lab", state: "failed", agent: "codex", code: "agent_command_config_dir",
        details: AgentCommandDetails(registered: "~/.codex-lab", found: "~/.codex"), resume_id: "019b", permission_mode: "bypass")

    func testOnlyARegisteredCommandChangesWhatATabSays() throws {
        let pane = try pane(program: "codex", command: nil)
        XCTAssertEqual(pane.tabCaption(label: nil, showsPath: true), PaneCaption(title: pane.title, detail: pane.titlePath))
        XCTAssertEqual(pane.tabCaption(label: "deps", showsPath: false), PaneCaption(title: "deps", detail: ""))
        XCTAssertEqual(pane.headerCaption, PaneCaption(title: pane.displayTitle, detail: pane.titlePath))
        XCTAssertEqual(pane.activityCaption(label: "deps"), PaneCaption(title: "deps", detail: ""))
        XCTAssertEqual(pane.tileProgramName, "codex")

        pane.applyServerMeta(meta(program: "codex", command: Self.running))
        XCTAssertEqual(pane.tabCaption(label: nil, showsPath: false), PaneCaption(title: "codex-lab", detail: "/srv/web"), "no title yet")
        XCTAssertEqual(pane.headerCaption, PaneCaption(title: "codex-lab", detail: "/srv/web"))
        pane.applyServerMeta(meta(program: "codex", title: "Slow report export", command: Self.running))
        XCTAssertEqual(pane.tabCaption(label: nil, showsPath: false), PaneCaption(title: "codex-lab", detail: "Slow report export"))
        XCTAssertEqual(pane.tabCaption(label: "report", showsPath: false), PaneCaption(title: "codex-lab", detail: "report"))
        XCTAssertEqual(pane.activityCaption(label: nil), PaneCaption(title: "codex-lab", detail: "Slow report export"))
        XCTAssertNil(AgentCommandNoticeView.shown(in: pane))
    }

    func testAnAgentThatWasNotReopenedSaysSoUntilItIs() throws {
        let pane = try pane(program: "zsh", command: Self.failed)
        XCTAssertEqual(pane.tabCaption(label: "report", showsPath: false), PaneCaption(title: "codex-lab", detail: L("Not reopened")))
        XCTAssertEqual(pane.headerCaption.detail, L("Not reopened"))
        XCTAssertEqual(pane.tileProgramName, "codex", "its agent's icon, not the shell's it fell back to")
        XCTAssertEqual(AgentCommandNoticeView.shown(in: pane), Self.failed)

        pane.agentCommandNoticeDismissed = true
        XCTAssertNil(AgentCommandNoticeView.shown(in: pane))
        var starting = Self.failed
        starting.state = "starting"
        pane.applyServerMeta(meta(program: "zsh", command: starting))
        pane.applyServerMeta(meta(program: "zsh", command: Self.failed))
        XCTAssertNotNil(AgentCommandNoticeView.shown(in: pane), "another failure is told again")

        pane.applyServerMeta(meta(program: "zsh", command: nil))
        XCTAssertNil(AgentCommandNoticeView.shown(in: pane))
        XCTAssertEqual(pane.tileProgramName, "zsh")
    }

    /// Fugue quits, or the Mac restarts, before the command is put right: the tab is saved with the
    /// conversation it still says it did not reopen.
    func testWhatWasNotReopenedIsSavedForTheNextLaunch() throws {
        let pane = try pane(program: "zsh", command: Self.failed)
        let saved = SessionRestoreSnapshot.Pane.resolve(SessionRestoreSnapshot.Pane.probe(pane))
        XCTAssertEqual(saved.registeredCommandLaunch(blockID: "block:b").map { $0 as NSDictionary },
                       Self.failed.retryParams(blockID: "block:b") as NSDictionary)

        pane.applyServerMeta(meta(program: "zsh", command: nil))
        let shell = SessionRestoreSnapshot.Pane.resolve(SessionRestoreSnapshot.Pane.probe(pane))
        XCTAssertNil(shell.agent, "a command run there since: an ordinary terminal")
        XCTAssertNil(shell.agentCommandID)
    }

    func testAnotherTryAsksForTheSame() {
        let params = Self.failed.retryParams(blockID: "block:b")
        XCTAssertEqual(params["command_id"] as? String, "c")
        XCTAssertEqual(params["resume_id"] as? String, "019b")
        XCTAssertEqual(params["permission_mode"] as? String, "bypass")
        XCTAssertEqual(params["wait"] as? Bool, false)
        XCTAssertEqual(params["target"] as? [String: String], ["kind": "block", "block_id": "block:b"])
    }

    func testTheNoticeSaysWhyAndNeverACode() {
        for code in ["agent_command_missing", "agent_command_config_dir", "agent_command_other_agent", "agent_command_did_not_start",
                     "agent_command_config_dir_unreadable", "agent_command_not_registered", "one_of_a_newer_server"] {
            var command = Self.failed
            command.code = code
            let message = AgentCommandNoticeView.message(command)
            XCTAssertFalse(message.contains("agent_command") || message.contains(code), message)
            XCTAssertTrue(message.contains(L("The conversation is still there.")), message)
            command.resume_id = nil
            XCTAssertFalse(AgentCommandNoticeView.message(command).contains(L("The conversation is still there.")))
        }
        XCTAssertTrue(AgentCommandNoticeView.message(Self.failed).contains("~/.codex-lab"))
    }
}
