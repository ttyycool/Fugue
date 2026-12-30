import FugueConfigurationValue
import FugueControlProtocol
import XCTest

final class ControlCLIParserTests: XCTestCase {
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
