import XCTest
@testable import FugueDeck

/// Reading the unsent input of Claude Code and Codex from their screens. The screens are real:
/// both agents (Claude Code 2.1.337, Codex 0.174.0) run in a fugue-server, 80×24, and its
/// `block.format` `vt` output captured (rows far above the input box blanked).
final class DeckTerminalInputBoxTests: XCTestCase {
    func testAnEmptyBoxReadsEmptyNotItsPlaceholder() throws {
        for vt in [Screens.claudeEmpty, Screens.codexEmpty] {
            let box = try XCTUnwrap(DeckTerminalInputBox.parse(vt: vt))
            XCTAssertEqual(box.text, "", "the faint placeholder is not input")
            XCTAssertTrue(box.cursorAtEnd)
            XCTAssertFalse(box.hasTokens)
        }
    }

    func testTypedText() throws {
        for vt in [Screens.claudeTyped, Screens.codexTyped] {
            let box = try XCTUnwrap(DeckTerminalInputBox.parse(vt: vt))
            XCTAssertEqual(box.text, "fix the login bug and add a test for it")
            XCTAssertTrue(box.cursorAtEnd)
        }
    }

    /// Line breaks stay line breaks; a row the agent wrapped is joined back with its space.
    func testLinesAndWrappedRows() throws {
        let expected = "fix the login bug and add a test for it\nsecond line with 中文\n"
            + Array(repeating: "word", count: 18).joined(separator: " ")
        for vt in [Screens.claudeMulti, Screens.codexMulti] {
            let box = try XCTUnwrap(DeckTerminalInputBox.parse(vt: vt))
            XCTAssertEqual(box.text, expected)
            XCTAssertTrue(box.cursorAtEnd)
        }
    }

    func testACursorMovedBackIsNotAtTheEnd() throws {
        for vt in [Screens.claudeCursormid, Screens.codexCursormid] {
            let box = try XCTUnwrap(DeckTerminalInputBox.parse(vt: vt))
            XCTAssertFalse(box.cursorAtEnd)
        }
    }

    /// No box: a shell, or a screen whose cursor is elsewhere (a dialog over the agent).
    func testNoBox() {
        XCTAssertNil(DeckTerminalInputBox.parse(vt: "$ ls\r\nREADME.md\r\n$ \u{1B}[3;3H"))
        let elsewhere = Screens.codexTyped.replacingOccurrences(of: "\u{1B}\\[\\d+;\\d+H", with: "\u{1B}[2;1H", options: .regularExpression)
        XCTAssertNil(DeckTerminalInputBox.parse(vt: elsewhere))
    }

    func testPasteTokensAndCompare() {
        let vt = "\u{1B}[0m────────────────────\r\n❯ look at [Pasted text #1 +40 lines]\r\n────────────────────\r\n\u{1B}[2;38H"
        let box = DeckTerminalInputBox.parse(vt: vt)
        XCTAssertEqual(box?.text, "look at [Pasted text #1 +40 lines]")
        XCTAssertEqual(box?.hasTokens, true)
        XCTAssertEqual(DeckTerminalInputBox.normalized("a  b\nc "), "a b c")
    }
}

private enum Screens {
    static let claudeEmpty = "\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\n\u{1B}[0m\u{1B}[38;2;136;136;136m────────────────────────────────────────────────────────────────────────────────\u{1B}[0m\n❯ \u{1B}[0m\u{1B}[2mTry\u{1B}[1C\"how\u{1B}[1Cdoes\u{1B}[1CLocalizable.strings\u{1B}[1Cwork?\"\u{1B}[0m\n\u{1B}[0m\u{1B}[38;2;136;136;136m────────────────────────────────────────────────────────────────────────────────\u{1B}[0m\n\u{1B}[2C\u{1B}[0m\u{1B}[38;5;14m🤖\u{1B}[0m\u{1B}[38;2;153;153;153m \u{1B}[0m\u{1B}[38;5;14mOpus\u{1B}[1C5.5\u{1B}[0m\u{1B}[38;2;153;153;153m \u{1B}[0m\u{1B}[38;5;7m|\u{1B}[0m\u{1B}[38;2;153;153;153m \u{1B}[0m\u{1B}[38;2;180;92;255m🧠\u{1B}[0m\u{1B}[38;2;153;153;153m \u{1B}[0m\u{1B}[38;2;180;92;255mhigh\u{1B}[0m\u{1B}[38;5;7m |\u{1B}[1C\u{1B}[0m\u{1B}[38;5;11m📁\u{1B}[0m\u{1B}[38;2;153;153;153m \u{1B}[0m\u{1B}[38;5;10mwt-prompt\u{1B}[0m\u{1B}[38;5;7m |\u{1B}[1C\u{1B}[0m\u{1B}[38;5;12m🌿\u{1B}[0m\u{1B}[38;2;153;153;153m \u{1B}[0m\u{1B}[38;5;12mfix/deck-prompt-ux\u{1B}[0m\u{1B}[38;2;153;153;153m \u{1B}[0m\u{1B}[38;5;12m●\u{1B}[0m\u{1B}[38;5;7m |\u{1B}[1C\u{1B}[0m\u{1B}[38;5;13m⚡️\u{1B}[0m\u{1B}[38;2;153;153;153m \u{1B}[0m\u{1B}[38;5;13m0%\u{1B}[1C·\u{1B}[1C0\u{1B}[1C…\u{1B}[0m\n\u{1B}[2C\u{1B}[0m\u{1B}[38;2;255;193;7m⏵⏵\u{1B}[1Cauto\u{1B}[1Cmode\u{1B}[1Con\u{1B}[0m\u{1B}[38;2;153;153;153m (shift+tab\u{1B}[1Cto\u{1B}[1Ccycle)\u{1B}[1C·\u{1B}[1C←\u{1B}[1C2\u{1B}[1Cagents\u{1B}[0m\n\n\n\n\n\u{1B}[>4;2m\u{1B}[16;3H\u{1B}[0m\u{1B}[=5;1u"

    static let claudeTyped = "\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\n\u{1B}[0m\u{1B}[38;2;136;136;136m────────────────────────────────────────────────────────────────────────────────\u{1B}[0m\n❯ fix the login bug and add a test for it\n\u{1B}[0m\u{1B}[38;2;136;136;136m────────────────────────────────────────────────────────────────────────────────\u{1B}[0m\n\u{1B}[2C\u{1B}[0m\u{1B}[38;5;14m🤖\u{1B}[0m\u{1B}[38;2;153;153;153m \u{1B}[0m\u{1B}[38;5;14mOpus\u{1B}[1C5.5\u{1B}[0m\u{1B}[38;2;153;153;153m \u{1B}[0m\u{1B}[38;5;7m|\u{1B}[0m\u{1B}[38;2;153;153;153m \u{1B}[0m\u{1B}[38;2;180;92;255m🧠\u{1B}[0m\u{1B}[38;2;153;153;153m \u{1B}[0m\u{1B}[38;2;180;92;255mhigh\u{1B}[0m\u{1B}[38;5;7m |\u{1B}[1C\u{1B}[0m\u{1B}[38;5;11m📁\u{1B}[0m\u{1B}[38;2;153;153;153m \u{1B}[0m\u{1B}[38;5;10mwt-prompt\u{1B}[0m\u{1B}[38;5;7m |\u{1B}[1C\u{1B}[0m\u{1B}[38;5;12m🌿\u{1B}[0m\u{1B}[38;2;153;153;153m \u{1B}[0m\u{1B}[38;5;12mfix/deck-prompt-ux\u{1B}[0m\u{1B}[38;2;153;153;153m \u{1B}[0m\u{1B}[38;5;12m●\u{1B}[0m\u{1B}[38;5;7m |\u{1B}[1C\u{1B}[0m\u{1B}[38;5;13m⚡️\u{1B}[0m\u{1B}[38;2;153;153;153m \u{1B}[0m\u{1B}[38;5;13m0%\u{1B}[1C·\u{1B}[1C0\u{1B}[1C…\u{1B}[0m\n\u{1B}[2C\u{1B}[0m\u{1B}[38;2;255;193;7m⏵⏵\u{1B}[1Cauto\u{1B}[1Cmode\u{1B}[1Con\u{1B}[0m\u{1B}[38;2;153;153;153m (shift+tab\u{1B}[1Cto\u{1B}[1Ccycle)\u{1B}[0m\n\n\n\n\n\u{1B}[>4;2m\u{1B}[16;42H\u{1B}[0m\u{1B}[=5;1u"

    static let claudeMulti = "\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\n\u{1B}[0m\u{1B}[38;2;136;136;136m────────────────────────────────────────────────────────────────────────────────\u{1B}[0m\n❯ fix the login bug and add a test for it\n  second line with 中文\n\u{1B}[2Cword\u{1B}[1Cword\u{1B}[1Cword\u{1B}[1Cword\u{1B}[1Cword\u{1B}[1Cword\u{1B}[1Cword\u{1B}[1Cword\u{1B}[1Cword\u{1B}[1Cword\u{1B}[1Cword\u{1B}[1Cword\u{1B}[1Cword\u{1B}[1Cword\u{1B}[1Cword\n\u{1B}[2Cword word word\n\u{1B}[0m\u{1B}[38;2;136;136;136m────────────────────────────────────────────────────────────────────────────────\u{1B}[0m\n\u{1B}[2C\u{1B}[0m\u{1B}[38;5;14m🤖\u{1B}[0m\u{1B}[38;2;153;153;153m \u{1B}[0m\u{1B}[38;5;14mOpus\u{1B}[1C5.5\u{1B}[0m\u{1B}[38;2;153;153;153m \u{1B}[0m\u{1B}[38;5;7m|\u{1B}[0m\u{1B}[38;2;153;153;153m \u{1B}[0m\u{1B}[38;2;180;92;255m🧠\u{1B}[0m\u{1B}[38;2;153;153;153m \u{1B}[0m\u{1B}[38;2;180;92;255mhigh\u{1B}[0m\u{1B}[38;5;7m |\u{1B}[1C\u{1B}[0m\u{1B}[38;5;11m📁\u{1B}[0m\u{1B}[38;2;153;153;153m \u{1B}[0m\u{1B}[38;5;10mwt-prompt\u{1B}[0m\u{1B}[38;5;7m |\u{1B}[1C\u{1B}[0m\u{1B}[38;5;12m🌿\u{1B}[0m\u{1B}[38;2;153;153;153m \u{1B}[0m\u{1B}[38;5;12mfix/deck-prompt-ux\u{1B}[0m\u{1B}[38;2;153;153;153m \u{1B}[0m\u{1B}[38;5;12m●\u{1B}[0m\u{1B}[38;5;7m |\u{1B}[1C\u{1B}[0m\u{1B}[38;5;13m⚡️\u{1B}[0m\u{1B}[38;2;153;153;153m \u{1B}[0m\u{1B}[38;5;13m0%\u{1B}[1C·\u{1B}[1C0\u{1B}[1C…\u{1B}[0m\n\u{1B}[2C\u{1B}[0m\u{1B}[38;2;255;193;7m⏵⏵\u{1B}[1Cauto\u{1B}[1Cmode\u{1B}[1Con\u{1B}[0m\u{1B}[38;2;153;153;153m (shift+tab\u{1B}[1Cto\u{1B}[1Ccycle)\u{1B}[0m\n\u{1B}[53C\u{1B}[0m\u{1B}[38;2;153;153;153mctrl+g\u{1B}[1Cto\u{1B}[1Cedit\u{1B}[1Cin\u{1B}[1CVS\u{1B}[1CCode\u{1B}[0m\n\u{1B}[>4;2m\u{1B}[19;17H\u{1B}[0m\u{1B}[=5;1u"

    static let claudeCursormid = "\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\n\u{1B}[0m\u{1B}[38;2;136;136;136m────────────────────────────────────────────────────────────────────────────────\u{1B}[0m\n❯ fix the login bug and add a test for it\n  second line with 中文\n\u{1B}[2Cword\u{1B}[1Cword\u{1B}[1Cword\u{1B}[1Cword\u{1B}[1Cword\u{1B}[1Cword\u{1B}[1Cword\u{1B}[1Cword\u{1B}[1Cword\u{1B}[1Cword\u{1B}[1Cword\u{1B}[1Cword\u{1B}[1Cword\u{1B}[1Cword\u{1B}[1Cword\n\u{1B}[2Cword word word\n\u{1B}[0m\u{1B}[38;2;136;136;136m────────────────────────────────────────────────────────────────────────────────\u{1B}[0m\n\u{1B}[2C\u{1B}[0m\u{1B}[38;5;14m🤖\u{1B}[0m\u{1B}[38;2;153;153;153m \u{1B}[0m\u{1B}[38;5;14mOpus\u{1B}[1C5.5\u{1B}[0m\u{1B}[38;2;153;153;153m \u{1B}[0m\u{1B}[38;5;7m|\u{1B}[0m\u{1B}[38;2;153;153;153m \u{1B}[0m\u{1B}[38;2;180;92;255m🧠\u{1B}[0m\u{1B}[38;2;153;153;153m \u{1B}[0m\u{1B}[38;2;180;92;255mhigh\u{1B}[0m\u{1B}[38;5;7m |\u{1B}[1C\u{1B}[0m\u{1B}[38;5;11m📁\u{1B}[0m\u{1B}[38;2;153;153;153m \u{1B}[0m\u{1B}[38;5;10mwt-prompt\u{1B}[0m\u{1B}[38;5;7m |\u{1B}[1C\u{1B}[0m\u{1B}[38;5;12m🌿\u{1B}[0m\u{1B}[38;2;153;153;153m \u{1B}[0m\u{1B}[38;5;12mfix/deck-prompt-ux\u{1B}[0m\u{1B}[38;2;153;153;153m \u{1B}[0m\u{1B}[38;5;12m●\u{1B}[0m\u{1B}[38;5;7m |\u{1B}[1C\u{1B}[0m\u{1B}[38;5;13m⚡️\u{1B}[0m\u{1B}[38;2;153;153;153m \u{1B}[0m\u{1B}[38;5;13m0%\u{1B}[1C·\u{1B}[1C0\u{1B}[1C…\u{1B}[0m\n\u{1B}[2C\u{1B}[0m\u{1B}[38;2;255;193;7m⏵⏵\u{1B}[1Cauto\u{1B}[1Cmode\u{1B}[1Con\u{1B}[0m\u{1B}[38;2;153;153;153m (shift+tab\u{1B}[1Cto\u{1B}[1Ccycle)\u{1B}[0m\n\u{1B}[53C\u{1B}[0m\u{1B}[38;2;153;153;153mctrl+g\u{1B}[1Cto\u{1B}[1Cedit\u{1B}[1Cin\u{1B}[1CVS\u{1B}[1CCode\u{1B}[0m\n\u{1B}[>4;2m\u{1B}[19;14H\u{1B}[0m\u{1B}[=5;1u"

    static let codexEmpty = "\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n \n \n \n \n \n\u{1B}[0m\u{1B}[38;2;128;128;128m────────────────────────────────────────────────────────────────────────────────\u{1B}[0m\n\u{1B}[0m\u{1B}[1m›\u{1B}[1C\u{1B}[0m\u{1B}[2mAsk Codex to do anything\u{1B}[0m\n\u{1B}[0m\u{1B}[38;2;128;128;128m────────────────────────────────────────────────────────────────────────────────\u{1B}[0m\n  \u{1B}[0m\u{1B}[38;2;246;226;183mGPT-6.2-Sol medium\u{1B}[0m · \u{1B}[0m\u{1B}[38;2;171;223;167m/private/tmp/claude-501/s/724685660575/scratchpad/wt-\u{1B}[0m\n  \u{1B}[0m\u{1B}[38;2;171;223;167mprompt\u{1B}[0m · \u{1B}[0m\u{1B}[38;2;143;179;239mfix/deck-prompt-ux\u{1B}[1C\u{1B}[0m·\u{1B}[1C\u{1B}[0m\u{1B}[38;2;143;179;239m+99417 -215\u{1B}[0m · \u{1B}[0m\u{1B}[38;2;242;181;144mContext 0% used\u{1B}[1C\u{1B}[0m·\u{1B}[1C\u{1B}[0m\u{1B}[38;2;233;144;169m5h 0% left\u{1B}[0m\n  \u{1B}[0m\u{1B}[1m←\u{1B}[0m for agents · \u{1B}[0m\u{1B}[1m?\u{1B}[1C\u{1B}[0mfor\u{1B}[1Cshortcuts\u{1B}[22C⚠ \u{1B}[0m\u{1B}[38;2;196;167;103m2 warnings\u{1B}[1C\u{1B}[0m·\u{1B}[1C\u{1B}[0m\u{1B}[1mf2\u{1B}[1C\u{1B}[0mto\u{1B}[1Cview\u{1B}[20;3H\u{1B}[0m\u{1B}[=7;1u"

    static let codexTyped = "\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n \n \n \n \n \n\u{1B}[0m\u{1B}[38;2;128;128;128m────────────────────────────────────────────────────────────────────────────────\u{1B}[0m\n\u{1B}[0m\u{1B}[1m›\u{1B}[1C\u{1B}[0mfix the login bug and add\u{1B}[1Ca\u{1B}[1Ctest\u{1B}[1Cfor\u{1B}[1Cit\n\u{1B}[0m\u{1B}[38;2;128;128;128m────────────────────────────────────────────────────────────────────────────────\u{1B}[0m\n  \u{1B}[0m\u{1B}[38;2;246;226;183mGPT-6.2-Sol medium\u{1B}[0m · \u{1B}[0m\u{1B}[38;2;171;223;167m/private/tmp/claude-501/s/724685660575/scratchpad/wt-\u{1B}[0m\n  \u{1B}[0m\u{1B}[38;2;171;223;167mprompt\u{1B}[0m · \u{1B}[0m\u{1B}[38;2;143;179;239mfix/deck-prompt-ux\u{1B}[1C\u{1B}[0m·\u{1B}[1C\u{1B}[0m\u{1B}[38;2;143;179;239m+99417 -215\u{1B}[0m · \u{1B}[0m\u{1B}[38;2;242;181;144mContext 0% used\u{1B}[1C\u{1B}[0m·\u{1B}[1C\u{1B}[0m\u{1B}[38;2;233;144;169m5h 0% left\u{1B}[0m\n                  \u{1B}[1C   \u{1B}[1C         \u{1B}[22C⚠ \u{1B}[0m\u{1B}[38;2;196;167;103m2 warnings\u{1B}[1C\u{1B}[0m·\u{1B}[1C\u{1B}[0m\u{1B}[1mf2\u{1B}[1C\u{1B}[0mto\u{1B}[1Cview\u{1B}[20;42H\u{1B}[0m\u{1B}[=7;1u"

    static let codexMulti = "\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n \n \n\u{1B}[0m\u{1B}[38;2;128;128;128m────────────────────────────────────────────────────────────────────────────────\u{1B}[0m\n\u{1B}[0m\u{1B}[1m›\u{1B}[1C\u{1B}[0mfix\u{1B}[1Cthe\u{1B}[1Clogin\u{1B}[1Cbug\u{1B}[1Cand\u{1B}[1Cadd\u{1B}[1Ca\u{1B}[1Ctest\u{1B}[1Cfor\u{1B}[1Cit\n \u{1B}[1Csecond\u{1B}[1Cline\u{1B}[1Cwith\u{1B}[1C中文\n  word word word word word word word word word word word word word word word\n \u{1B}[1Cword word word\n\u{1B}[0m\u{1B}[38;2;128;128;128m────────────────────────────────────────────────────────────────────────────────\u{1B}[0m\n  \u{1B}[0m\u{1B}[38;2;246;226;183mGPT-6.2-Sol medium\u{1B}[0m · \u{1B}[0m\u{1B}[38;2;171;223;167m/private/tmp/claude-501/s/724685660575/scratchpad/wt-\u{1B}[0m\n  \u{1B}[0m\u{1B}[38;2;171;223;167mprompt\u{1B}[0m · \u{1B}[0m\u{1B}[38;2;143;179;239mfix/deck-prompt-ux\u{1B}[1C\u{1B}[0m·\u{1B}[1C\u{1B}[0m\u{1B}[38;2;143;179;239m+99417 -215\u{1B}[0m · \u{1B}[0m\u{1B}[38;2;242;181;144mContext 0% used\u{1B}[1C\u{1B}[0m·\u{1B}[1C\u{1B}[0m\u{1B}[38;2;233;144;169m5h 0% left\u{1B}[0m\n                  \u{1B}[1C   \u{1B}[1C         \u{1B}[22C⚠ \u{1B}[0m\u{1B}[38;2;196;167;103m2 warnings\u{1B}[1C\u{1B}[0m·\u{1B}[1C\u{1B}[0m\u{1B}[1mf2\u{1B}[1C\u{1B}[0mto\u{1B}[1Cview\u{1B}[20;17H\u{1B}[0m\u{1B}[=7;1u"

    static let codexCursormid = "\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n \n \n\u{1B}[0m\u{1B}[38;2;128;128;128m────────────────────────────────────────────────────────────────────────────────\u{1B}[0m\n\u{1B}[0m\u{1B}[1m›\u{1B}[1C\u{1B}[0mfix\u{1B}[1Cthe\u{1B}[1Clogin\u{1B}[1Cbug\u{1B}[1Cand\u{1B}[1Cadd\u{1B}[1Ca\u{1B}[1Ctest\u{1B}[1Cfor\u{1B}[1Cit\n \u{1B}[1Csecond\u{1B}[1Cline\u{1B}[1Cwith\u{1B}[1C中文\n  word word word word word word word word word word word word word word word\n \u{1B}[1Cword word word\n\u{1B}[0m\u{1B}[38;2;128;128;128m────────────────────────────────────────────────────────────────────────────────\u{1B}[0m\n  \u{1B}[0m\u{1B}[38;2;246;226;183mGPT-6.2-Sol medium\u{1B}[0m · \u{1B}[0m\u{1B}[38;2;171;223;167m/private/tmp/claude-501/s/724685660575/scratchpad/wt-\u{1B}[0m\n  \u{1B}[0m\u{1B}[38;2;171;223;167mprompt\u{1B}[0m · \u{1B}[0m\u{1B}[38;2;143;179;239mfix/deck-prompt-ux\u{1B}[1C\u{1B}[0m·\u{1B}[1C\u{1B}[0m\u{1B}[38;2;143;179;239m+99417 -215\u{1B}[0m · \u{1B}[0m\u{1B}[38;2;242;181;144mContext 0% used\u{1B}[1C\u{1B}[0m·\u{1B}[1C\u{1B}[0m\u{1B}[38;2;233;144;169m5h 0% left\u{1B}[0m\n                  \u{1B}[1C   \u{1B}[1C         \u{1B}[22C⚠ \u{1B}[0m\u{1B}[38;2;196;167;103m2 warnings\u{1B}[1C\u{1B}[0m·\u{1B}[1C\u{1B}[0m\u{1B}[1mf2\u{1B}[1C\u{1B}[0mto\u{1B}[1Cview\u{1B}[20;14H\u{1B}[0m\u{1B}[=7;1u"
}
