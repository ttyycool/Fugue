import FugueConfigurationValue
@testable import FugueControlProtocol
import XCTest

final class ControlCLIParserTests: XCTestCase {
    func testTerminalQRCodeOrientation() throws {
        let output = try XCTUnwrap(ControlCLIRunner.terminalQR("example"))
        let lines = output.replacingOccurrences(of: "\u{1b}[30;47m", with: "")
            .replacingOccurrences(of: "\u{1b}[0m", with: "").components(separatedBy: "\n")
        var pixels: [[Bool]] = []
        for row in lines {
            pixels.append(row.map { $0 == "█" || $0 == "▀" })
            pixels.append(row.map { $0 == "█" || $0 == "▄" })
        }
        let top = try XCTUnwrap(pixels.firstIndex { $0.contains(true) })
        let left = try XCTUnwrap(pixels[top].firstIndex(of: true))
        let right = try XCTUnwrap(pixels[top].lastIndex(of: true)) - 6
        let bottom = try XCTUnwrap(pixels.lastIndex { $0.contains(true) }) - 6
        // The three finder patterns establish orientation independently of the quiet zone.
        for (x, y) in [(left, top), (right, top), (left, bottom)] {
            for i in 0...6 {
                for j in 0...6 {
                    XCTAssertEqual(pixels[y + i][x + j], max(abs(i - 3), abs(j - 3)) != 2)
                }
            }
        }
    }

    func testPersonalProviderLoginAndTargets() throws {
        for option in ["--chat", "--open-id", "--reply-to"] {
            for id in ["100000", "1234567890123456789012345"] {
                _ = try ControlCLIParser.parse(["feishu", "send", "--as-user", option, id, "Body"], environment: [:])
            }
            for id in ["012345", "12345", "12345678901234567890123456", "Example", "123/456", " 123456"] {
                XCTAssertThrowsError(try ControlCLIParser.parse(["feishu", "send", "--as-user", option, id, "Body"], environment: [:]))
            }
        }
        let login = ["feishu", "user-send", "auth", "login"]
        let dm = try ControlCLIParser.parse(login + ["--force", "--dm", "-b", "other"], environment: ["FUGUE_PANE": "block:sample"])
        XCTAssertEqual(dm.request.args?["deliver_dm"], .bool(true))
        XCTAssertEqual(dm.request.args?["origin_block"], .string("block:sample"))
        let imported = try ControlCLIParser.parse(login + ["--import-stdin"], environment: [:], stdinData: { Data("sample\n".utf8) })
        XCTAssertEqual(imported.request.args?["action"], .string("auth_import"))
        XCTAssertEqual(imported.request.args?["credential"], .string("sample"))
        XCTAssertThrowsError(try ControlCLIParser.parse(login + ["--import-stdin", "sample"], environment: [:]))
        let targets = ["feishu", "user-send", "targets"]
        let list = try ControlCLIParser.parse(targets + ["--query", "Team", "--limit=3", "--json"], environment: [:])
        XCTAssertEqual(list.request.args?["limit"], .number(3))
        XCTAssertEqual(list.request.args?["query"], .string("Team"))
        XCTAssertThrowsError(try ControlCLIParser.parse(targets + ["--limit=0"], environment: [:]))
        XCTAssertThrowsError(try ControlCLIParser.parse(targets + ["--dm"], environment: [:]))
    }

    func testPersonalFeishuSendAndStatus() throws {
        let send = try ControlCLIParser.parse(
            ["feishu", "send", "--as-user", "--reply-to", "om_sample", "--reply-in-thread", "--post", "Body", "--wait", "--json"],
            environment: ["FUGUE_PANE": "block:sample"])
        XCTAssertEqual(send.request.block, "block:sample")
        XCTAssertEqual(send.request.action, "user_send")
        XCTAssertEqual(send.request.args?["as_user"], .bool(true))
        XCTAssertEqual(send.request.args?["mode"], .string("post"))
        XCTAssertEqual(send.request.args?["reply_in_thread"], .bool(true))
        XCTAssertEqual(send.request.args?["timeout"], .number(300))
        XCTAssertTrue(send.json)
        let dry = try ControlCLIParser.parse(["feishu", "send", "--as-user", "--chat", "oc_test", "--dry-run", "Body"], environment: [:])
        XCTAssertEqual(dry.request.args?["dry_run"], .bool(true))
        let override = try ControlCLIParser.parse(["feishu", "send", "--as-user", "-b", "other", "--chat", "oc_test", "Body"],
                                                  environment: ["FUGUE_PANE": "block:source"])
        XCTAssertEqual(override.request.args?["origin_block"], .string("block:source"))
        let login = try ControlCLIParser.parse(["feishu", "user-send", "auth", "login", "--force"], environment: [:])
        XCTAssertEqual(login.request.args, ["action": .string("auth_login"), "force": .bool(true)])
        let poll = try ControlCLIParser.parse(["feishu", "user-send", "status", "id", "--wait", "--timeout", "4"], environment: [:])
        XCTAssertEqual(poll.request.args?["timeout"], .number(4))
        XCTAssertEqual(poll.request.args?["ticket_id"], .string("id"))
    }

    func testPersonalFeishuSendRejectsAmbiguityAndTokenExport() {
        for tail in [
            ["send", "--as-user", "Body"], ["send", "--as-user", "--chat", "ou_bad", "Body"],
            ["send", "--as-user", "--open-id", "ou_user", "--chat", "oc_group", "Body"],
            ["send", "--as-user", "--chat", "oc_group", "--card", "Body"],
            ["send", "--as-user", "--chat", "oc_group", "--reply-in-thread", "Body"],
            ["send", "--title", "--as-user", "Body"], ["send", "--dry-run", "Body"], ["user-send", "auth", "token"],
            ["user-send", "status", "id", "--wait", "--timeout", "601"]
        ] {
            XCTAssertThrowsError(try ControlCLIParser.parse(["feishu"] + tail, environment: [:]))
        }
    }
}
