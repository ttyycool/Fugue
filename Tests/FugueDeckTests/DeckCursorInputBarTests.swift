import XCTest
@testable import FugueDeck

/// Reading Cursor CLI's prompt bar. The screens are real: Cursor Agent 2026.12.04 in a
/// fugue-server terminal (80×24, then 141×52, dark theme) captured with `block.format` `vt`,
/// and in tmux with a white background for the light theme (`capture-pane -e`, cursor position
/// appended). Rows far above the bar are blanked.
final class DeckCursorInputBarTests: XCTestCase {
    private func box(_ vt: String, file: StaticString = #filePath, line: UInt = #line) throws -> DeckTerminalInputBox {
        try XCTUnwrap(DeckTerminalInputBox.parse(vt: vt), file: file, line: line)
    }

    /// "Plan, search, build anything", "Add a follow-up": faint after a faint "→", with or
    /// without Cursor's cursor drawn over the first letter.
    func testThePlaceholderIsNotADraft() throws {
        for vt in [CursorScreens.empty, CursorScreens.lightEmpty, CursorScreens.unfocusedEmpty, CursorScreens.busyEmpty] {
            let read = try box(vt)
            XCTAssertEqual(read.text, "")
            XCTAssertTrue(read.cursorAtEnd)
            XCTAssertFalse(read.hasTokens)
        }
        XCTAssertTrue(try box(CursorScreens.empty).cursorShown)
        XCTAssertFalse(try box(CursorScreens.unfocusedEmpty).cursorShown, "no focus, no cursor drawn")
    }

    func testTypedText() throws {
        let typed = try box(CursorScreens.typed)
        XCTAssertEqual(typed.text, "hello world")
        XCTAssertTrue(typed.cursorAtEnd)
        XCTAssertTrue(typed.cursorShown)
        let light = try box(CursorScreens.lightTyped)
        XCTAssertEqual(light.text, "hello 中文 light")
        XCTAssertTrue(light.cursorAtEnd)
    }

    /// CJK wraps anywhere, words at a space; the rows are one line again.
    func testWrappedRowsAreJoined() throws {
        let read = try box(CursorScreens.wrapped)
        XCTAssertEqual(read.text, "hello world 现在感觉计算比较慢，能不能看一下是哪里的瓶颈，然后给出一个优化方案，最好能把耗时降低一半以上"
                       + " and some english words to wrap around the edge of the box nicely")
        XCTAssertTrue(read.cursorAtEnd)
        XCTAssertFalse(read.hasTokens)
    }

    /// A blank line inside the input is a row of the bar like its padding.
    func testLineBreaksAndABlankLine() throws {
        let read = try box(CursorScreens.lines)
        XCTAssertEqual(read.text, "line one\nline two\n\nline four")
        XCTAssertTrue(read.cursorAtEnd)
    }

    /// 141 columns: a row of digits fills the 134 columns of text exactly.
    func testAFullRowAtAnotherWidth() throws {
        let read = try box(CursorScreens.wide)
        XCTAssertTrue(read.text.hasSuffix("w364 " + String(String(repeating: "0123456789", count: 30).prefix(300))), read.text)
        XCTAssertTrue(read.hasTokens, "six rows: the bar may hold more than it shows")
    }

    /// A long input scrolls inside the six rows of the bar, nothing telling so: not the input.
    func testAFullBarMayNotShowAllItHolds() throws {
        let read = try box(CursorScreens.scrolled)
        XCTAssertTrue(read.hasTokens)
        XCTAssertTrue(read.text.contains("[Pasted text #3"), read.text)
    }

    func testAPasteTokenIsNotTheInput() throws {
        let read = try box(CursorScreens.pasted)
        XCTAssertEqual(read.text, "[Pasted text #1 +30 lines]", "the faint token is kept: Backspace deletes it a character at a time")
        XCTAssertTrue(read.hasTokens)
    }

    func testTheCursorMovedBackOrNotDrawn() throws {
        let mid = try box(CursorScreens.cursorMid)
        XCTAssertEqual(mid.text, "abc 中文 def")
        XCTAssertFalse(mid.cursorAtEnd)
        XCTAssertTrue(mid.cursorShown)
        let unfocused = try box(CursorScreens.unfocused)
        XCTAssertEqual(unfocused.text, "abc 中文 def")
        XCTAssertFalse(unfocused.cursorShown)
        XCTAssertFalse(unfocused.cursorAtEnd, "not known")
    }

    /// The slash menu opens below the bar, its pick marked with an arrow off the bar.
    func testTheSlashMenuOpen() throws {
        let read = try box(CursorScreens.slash)
        XCTAssertEqual(read.text, "/")
        XCTAssertTrue(read.cursorAtEnd)
    }

    /// Working: "ctrl+c to stop" beside the placeholder is not typed; a follow-up typed is.
    func testWhileWorking() throws {
        XCTAssertEqual(try box(CursorScreens.busyEmpty).text, "")
        let typed = try box(CursorScreens.busyTyped)
        XCTAssertEqual(typed.text, "追加的问题 follow up draft")
        XCTAssertTrue(typed.cursorAtEnd)
    }

    /// The bar asking for an answer is no input: a key there answers. (The placeholder is
    /// Cursor's own wording for that state, put on a captured screen.)
    func testABarWaitingForADecisionIsNoInput() {
        let waiting = CursorScreens.busyEmpty
            .replacingOccurrences(of: "dd a follow-up", with: "aiting for decision (y/n/p)...")
            .replacingOccurrences(of: "mA\u{1B}", with: "mW\u{1B}")
        let screen = DeckVTScreen(vt: waiting)
        XCTAssertTrue(screen.rows.indices.contains { screen.text(row: $0, includeFaint: true).contains("→ Waiting for decision (y/n/p)...") })
        XCTAssertNil(DeckTerminalInputBox.parse(vt: waiting))
    }

    /// The same bar drawn with the 256-colour palette (a terminal without true colour).
    func testA256ColourBar() throws {
        let vt = CursorScreens.typed.replacingOccurrences(of: "48;2;21;21;21", with: "48;5;233")
        XCTAssertEqual(try box(vt).text, "hello world")
    }

    /// Cursor CLI's tab is synced like Claude Code's and Codex's, whether Deck found its chat
    /// (`track_a_cursor`) or only its process; agents drawing their input otherwise are not.
    func testWhichAgentsAreSynced() {
        XCTAssertTrue(DeckStore.readsTerminalInput(source: "track_a_cursor", programName: "cursor-agent"))
        XCTAssertTrue(DeckStore.readsTerminalInput(source: DeckTranscriptFallback.screenSource, programName: "cursor-agent"))
        XCTAssertTrue(DeckStore.readsTerminalInput(source: "track_a_claude", programName: "2.1.339"))
        XCTAssertTrue(DeckStore.readsTerminalInput(source: "track_a_codex", programName: "traex"))
        XCTAssertFalse(DeckStore.readsTerminalInput(source: "track_a_antigravity", programName: "agy"))
        XCTAssertFalse(DeckStore.readsTerminalInput(source: DeckTranscriptFallback.screenSource, programName: "grok"))
        XCTAssertTrue(DeckStore.readsTerminalInput(source: DeckTranscriptFallback.screenSource, programName: "agent", agentName: "Cursor"),
                      "Cursor started as `agent`")
        XCTAssertFalse(DeckStore.readsTerminalInput(source: DeckTranscriptFallback.screenSource, programName: "other-agent"))
        XCTAssertFalse(DeckStore.readsTerminalInput(source: DeckTranscriptFallback.screenSource, programName: "node"))
    }

    /// Claude Code's and Codex's boxes still read as before; Cursor's bar is not one of theirs.
    func testOtherAgentsBoxesAreUnchanged() {
        XCTAssertNil(DeckTerminalInputBox.parse(vt: "$ ls\r\nREADME.md\r\n$ \u{1B}[3;3H"))
        let ruled = "\u{1B}[0m────────────────────\r\n❯ look at this\r\n────────────────────\r\n\u{1B}[2;15H"
        XCTAssertEqual(DeckTerminalInputBox.parse(vt: ruled)?.text, "look at this")
        XCTAssertEqual(DeckTerminalInputBox.parse(vt: ruled)?.cursorShown, true)
    }
}

enum CursorScreens {
    /// c02-empty.vt
    static let empty = "\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n \u{1B}[0m\u{1B}[48;2;21;21;21m                                                                              \u{1B}[0m\n \u{1B}[0m\u{1B}[48;2;21;21;21m \u{1B}[0m\u{1B}[2m\u{1B}[48;2;21;21;21m→ \u{1B}[0m\u{1B}[7m\u{1B}[48;2;21;21;21mP\u{1B}[0m\u{1B}[2m\u{1B}[48;2;21;21;21mlan, search, build anything\u{1B}[0m\u{1B}[48;2;21;21;21m                                               \u{1B}[0m\n \u{1B}[0m\u{1B}[48;2;21;21;21m                                                                              \u{1B}[0m\n\n  \u{1B}[0m\u{1B}[2mGemini 4 Neon 1M Extra High · MAX\u{1B}[0m                             \u{1B}[0m\u{1B}[38;5;5mRun Everything\u{1B}[0m\n  \u{1B}[0m\u{1B}[2m/private/tmp/claude-501/s/724685660575/scratchpad/cursor-scratch · main\u{1B}[0m\n\u{1B}[24;1H\u{1B}[0m\u{1B}[=1;1u"

    /// c03-hello.vt
    static let typed = "\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n \u{1B}[0m\u{1B}[48;2;21;21;21m                                                                              \u{1B}[0m\n \u{1B}[0m\u{1B}[48;2;21;21;21m → hello world\u{1B}[0m\u{1B}[7m\u{1B}[48;2;21;21;21m \u{1B}[0m\u{1B}[48;2;21;21;21m                                                               \u{1B}[0m\n \u{1B}[0m\u{1B}[48;2;21;21;21m                                                                              \u{1B}[0m\n\n  \u{1B}[0m\u{1B}[2mGemini 4 Neon 1M Extra High · MAX\u{1B}[0m                             \u{1B}[0m\u{1B}[38;5;5mRun Everything\u{1B}[0m\n  \u{1B}[0m\u{1B}[2m/private/tmp/claude-501/s/724685660575/scratchpad/cursor-scratch · main\u{1B}[0m\n\u{1B}[24;1H\u{1B}[0m\u{1B}[=1;1u"

    /// c04-cjk-wrap.vt
    static let wrapped = "\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n \u{1B}[0m\u{1B}[48;2;21;21;21m                                                                              \u{1B}[0m\n \u{1B}[0m\u{1B}[48;2;21;21;21m → hello world 现在感觉计算比较慢，能不能看一下是哪里的瓶颈，然后给出一个优   \u{1B}[0m\n \u{1B}[0m\u{1B}[48;2;21;21;21m   化方案，最好能把耗时降低一半以上 and some english words to wrap around     \u{1B}[0m\n \u{1B}[0m\u{1B}[48;2;21;21;21m   the edge of the box nicely\u{1B}[0m\u{1B}[7m\u{1B}[48;2;21;21;21m \u{1B}[0m\u{1B}[48;2;21;21;21m                                                \u{1B}[0m\n \u{1B}[0m\u{1B}[48;2;21;21;21m                                                                              \u{1B}[0m\n\n  \u{1B}[0m\u{1B}[2mGemini 4 Neon 1M Extra High · MAX\u{1B}[0m                             \u{1B}[0m\u{1B}[38;5;5mRun Everything\u{1B}[0m\n  \u{1B}[0m\u{1B}[2m/private/tmp/claude-501/s/724685660575/scratchpad/cursor-scratch · main\u{1B}[0m\n\u{1B}[24;1H\u{1B}[0m\u{1B}[=1;1u"

    /// c06-paste-multiline.vt
    static let lines = "\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n \u{1B}[0m\u{1B}[48;2;21;21;21m                                                                              \u{1B}[0m\n \u{1B}[0m\u{1B}[48;2;21;21;21m → line one                                                                   \u{1B}[0m\n \u{1B}[0m\u{1B}[48;2;21;21;21m   line two                                                                   \u{1B}[0m\n \u{1B}[0m\u{1B}[48;2;21;21;21m                                                                              \u{1B}[0m\n \u{1B}[0m\u{1B}[48;2;21;21;21m   line four\u{1B}[0m\u{1B}[7m\u{1B}[48;2;21;21;21m \u{1B}[0m\u{1B}[48;2;21;21;21m                                                                 \u{1B}[0m\n \u{1B}[0m\u{1B}[48;2;21;21;21m                                                                              \u{1B}[0m\n\n  \u{1B}[0m\u{1B}[2mGemini 4 Neon 1M Extra High · MAX\u{1B}[0m                             \u{1B}[0m\u{1B}[38;5;5mRun Everything\u{1B}[0m\n  \u{1B}[0m\u{1B}[2m/private/tmp/claude-501/s/724685660575/scratchpad/cursor-scratch · main\u{1B}[0m\n\u{1B}[24;1H\u{1B}[0m\u{1B}[=1;1u"

    /// c07-longpaste.vt
    static let pasted = "\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n \u{1B}[0m\u{1B}[48;2;21;21;21m                                                                              \u{1B}[0m\n \u{1B}[0m\u{1B}[48;2;21;21;21m → \u{1B}[0m\u{1B}[2m\u{1B}[38;5;6m\u{1B}[48;2;21;21;21m[Pasted text #1 +30 lines]\u{1B}[0m\u{1B}[7m\u{1B}[48;2;21;21;21m \u{1B}[0m\u{1B}[48;2;21;21;21m                                                \u{1B}[0m\n \u{1B}[0m\u{1B}[48;2;21;21;21m                                                                              \u{1B}[0m\n\n  \u{1B}[0m\u{1B}[2mGemini 4 Neon 1M Extra High · MAX\u{1B}[0m                             \u{1B}[0m\u{1B}[38;5;5mRun Everything\u{1B}[0m\n  \u{1B}[0m\u{1B}[2m/private/tmp/claude-501/s/724685660575/scratchpad/cursor-scratch · main\u{1B}[0m\n\n\n\n\u{1B}[21;1H\u{1B}[0m\u{1B}[=1;1u"

    /// c08-slash.vt
    static let slash = "\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n \u{1B}[0m\u{1B}[48;2;21;21;21m                                                                              \u{1B}[0m\n \u{1B}[0m\u{1B}[48;2;21;21;21m → /\u{1B}[0m\u{1B}[7m\u{1B}[48;2;21;21;21m \u{1B}[0m\u{1B}[48;2;21;21;21m                                                                         \u{1B}[0m\n \u{1B}[0m\u{1B}[48;2;21;21;21m                                                                              \u{1B}[0m\n\n   → \u{1B}[0m\u{1B}[1m/model [filter]\u{1B}[0m           \u{1B}[0m\u{1B}[1mSelect model (Tab to edit)\u{1B}[0m\n   \u{1B}[0m\u{1B}[2m  /goal [objective]\u{1B}[0m         \u{1B}[0m\u{1B}[2mStart a durable goal that continues while idle\u{1B}[0m\n   \u{1B}[0m\u{1B}[2m  /add-dir [path]\u{1B}[0m           \u{1B}[0m\u{1B}[2mAdd a directory to the current workspace\u{1B}[0m\n   \u{1B}[0m\u{1B}[2m  /save-workspace <name>\u{1B}[0m    \u{1B}[0m\u{1B}[2mPersist the current workspace directories\u{1B}[0m\n   \u{1B}[0m\u{1B}[2m  /load-workspace <name>\u{1B}[0m    \u{1B}[0m\u{1B}[2mLoad a saved workspace by name\u{1B}[0m\n   \u{1B}[0m\u{1B}[2m  /run-everything\u{1B}[0m           \u{1B}[0m\u{1B}[2mToggle Run Everything (currently enabled)\u{1B}[0m\n   \u{1B}[0m\u{1B}[2m  /auto-review\u{1B}[0m              \u{1B}[0m\u{1B}[2mToggle Auto-review (currently disabled)\u{1B}[0m\n   \u{1B}[0m\u{1B}[2m  /plan [prompt]\u{1B}[0m            \u{1B}[0m\u{1B}[2mCreate a plan or show existing plan with…\u{1B}[0m\n   \u{1B}[0m\u{1B}[2m  /ask\u{1B}[0m                      \u{1B}[0m\u{1B}[2mToggle ask mode (Q&A, read-only; no edits or…\u{1B}[0m\n     \u{1B}[0m\u{1B}[2m↓ more below\u{1B}[0m\n\u{1B}[24;1H\u{1B}[0m\u{1B}[=1;1u"

    /// c09-busy-empty.vt
    static let busyEmpty = "\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n  \u{1B}[0m\u{1B}[38;5;245m  Tip: Use /plan to iterate on an implementation plan before code changes.\u{1B}[0m\n\n \u{1B}[0m\u{1B}[48;2;21;21;21m                                                                              \u{1B}[0m\n \u{1B}[0m\u{1B}[48;2;21;21;21m \u{1B}[0m\u{1B}[2m\u{1B}[48;2;21;21;21m→ \u{1B}[0m\u{1B}[7m\u{1B}[48;2;21;21;21mA\u{1B}[0m\u{1B}[2m\u{1B}[48;2;21;21;21mdd a follow-up\u{1B}[0m\u{1B}[48;2;21;21;21m                                             \u{1B}[0m\u{1B}[2m\u{1B}[48;2;21;21;21mctrl+c to stop\u{1B}[0m\u{1B}[48;2;21;21;21m \u{1B}[0m\n \u{1B}[0m\u{1B}[48;2;21;21;21m                                                                              \u{1B}[0m\n\n  \u{1B}[0m\u{1B}[2mGemini 4 Neon 1M Extra High · MAX\u{1B}[0m                             \u{1B}[0m\u{1B}[38;5;5mRun Everything\u{1B}[0m\n  \u{1B}[0m\u{1B}[2m/private/tmp/claude-501/s/724685660575/scratchpad/cursor-scratch · main\u{1B}[0m\n\n\n\n\u{1B}[21;1H\u{1B}[0m\u{1B}[=1;1u"

    /// c10-busy-draft.vt
    static let busyTyped = "\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n  \u{1B}[0m\u{1B}[38;5;245m  Tip: Use /plan to iterate on an implementation plan before code changes.\u{1B}[0m\n\n \u{1B}[0m\u{1B}[48;2;21;21;21m                                                                              \u{1B}[0m\n \u{1B}[0m\u{1B}[48;2;21;21;21m → 追加的问题 follow up draft\u{1B}[0m\u{1B}[7m\u{1B}[48;2;21;21;21m \u{1B}[0m\u{1B}[48;2;21;21;21m                                                \u{1B}[0m\n \u{1B}[0m\u{1B}[48;2;21;21;21m                                                                              \u{1B}[0m\n\n  \u{1B}[0m\u{1B}[2mGemini 4 Neon 1M Extra High · MAX\u{1B}[0m                             \u{1B}[0m\u{1B}[38;5;5mRun Everything\u{1B}[0m\n  \u{1B}[0m\u{1B}[2m/private/tmp/claude-501/s/724685660575/scratchpad/cursor-scratch · main\u{1B}[0m\n\n\n\n\u{1B}[21;1H\u{1B}[0m\u{1B}[=1;1u"

    /// c13-cursor-mid.vt
    static let cursorMid = "\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n \u{1B}[0m\u{1B}[48;2;21;21;21m                                                                              \u{1B}[0m\n \u{1B}[0m\u{1B}[48;2;21;21;21m → abc 中文 d\u{1B}[0m\u{1B}[7m\u{1B}[48;2;21;21;21me\u{1B}[0m\u{1B}[48;2;21;21;21mf                                                               \u{1B}[0m\n \u{1B}[0m\u{1B}[48;2;21;21;21m                                                                              \u{1B}[0m\n\n  \u{1B}[0m\u{1B}[2mGemini 4 Neon 1M Extra High · MAX\u{1B}[0m \u{1B}[0m\u{1B}[2m·\u{1B}[0m \u{1B}[0m\u{1B}[2m2.3%\u{1B}[0m                      \u{1B}[0m\u{1B}[38;5;5mRun Everything\u{1B}[0m\n  \u{1B}[0m\u{1B}[2m/private/tmp/claude-501/s/724685660575/scratchpad/cursor-scratch · main\u{1B}[0m\n\n\u{1B}[23;1H\u{1B}[0m\u{1B}[=1;1u"

    /// c14-focusout.vt
    static let unfocused = "\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n \u{1B}[0m\u{1B}[48;2;21;21;21m                                                                              \u{1B}[0m\n \u{1B}[0m\u{1B}[48;2;21;21;21m → abc 中文 def                                                               \u{1B}[0m\n \u{1B}[0m\u{1B}[48;2;21;21;21m                                                                              \u{1B}[0m\n\n  \u{1B}[0m\u{1B}[2mGemini 4 Neon 1M Extra High · MAX\u{1B}[0m \u{1B}[0m\u{1B}[2m·\u{1B}[0m \u{1B}[0m\u{1B}[2m2.3%\u{1B}[0m                      \u{1B}[0m\u{1B}[38;5;5mRun Everything\u{1B}[0m\n  \u{1B}[0m\u{1B}[2m/private/tmp/claude-501/s/724685660575/scratchpad/cursor-scratch · main\u{1B}[0m\n\n\u{1B}[23;1H\u{1B}[0m\u{1B}[=1;1u"

    /// c17-long-scrolled.vt
    static let scrolled = "\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n \u{1B}[0m\u{1B}[48;2;21;21;21m                                                                                                                                           \u{1B}[0m\n \u{1B}[0m\u{1B}[48;2;21;21;21m →  w292 w293 w294 w295 w296 w297 w298 w299 w300 w301 w302 w303 w304 w305 w306 w307 w308 w309 w310 w311 w312 w313 w314 w315 w316 w317      \u{1B}[0m\n \u{1B}[0m\u{1B}[48;2;21;21;21m   w318 w319 w320 w321 w322 w323 w324 w325 w326 w327 w328 w329 w330 w331 w332 w333 w334 w335 w336 w337 w338 w339 w340 w341 w342 w343 w344  \u{1B}[0m\n \u{1B}[0m\u{1B}[48;2;21;21;21m    w345 w346 w347 w348 w349 w350 w351 w352 w353 w354 w355 w356 w357 w358 w359 w360 w361 w362 w363 w364 w365 w366 w367 w368 w369 w370      \u{1B}[0m\n \u{1B}[0m\u{1B}[48;2;21;21;21m   w371 w372 w373 w374 w375 w376 w377 w378 w379 w380 w381 w382 w383 w384 w385 w386 w387 w388 w389 w390 w391 w392 w393 w394 w395 w396 w397  \u{1B}[0m\n \u{1B}[0m\u{1B}[48;2;21;21;21m    w398 w399 w400 w401 w402 w403 w404 w405 w406 w407 w408 w409 w410 w411 w412 w413 w414 w415 w416 w417 w418 w419 [Pasted text #3 +1       \u{1B}[0m\n \u{1B}[0m\u{1B}[48;2;21;21;21m   lines]w680 w681 w682 w683 w684 w685 w686 w687 w688 w689 w690 w691 w692 w693 w694 w695 w696 w697 w698 w699 \u{1B}[0m\u{1B}[7m\u{1B}[48;2;21;21;21m \u{1B}[0m\u{1B}[48;2;21;21;21m                             \u{1B}[0m\n \u{1B}[0m\u{1B}[48;2;21;21;21m                                                                                                                                           \u{1B}[0m\n\n  \u{1B}[0m\u{1B}[2mGemini 4 Neon 1M Extra High · MAX\u{1B}[0m \u{1B}[0m\u{1B}[2m·\u{1B}[0m \u{1B}[0m\u{1B}[2m2.3%\u{1B}[0m                                                                                   \u{1B}[0m\u{1B}[38;5;5mRun Everything\u{1B}[0m\n  \u{1B}[0m\u{1B}[2m/private/tmp/claude-501/s/724685660575/scratchpad/cursor-scratch · main\u{1B}[0m\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\u{1B}[37;1H\u{1B}[0m\u{1B}[=1;1u"

    /// c18-hardwrap-141.vt
    static let wide = "\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n \u{1B}[0m\u{1B}[48;2;21;21;21m                                                                                                                                           \u{1B}[0m\n \u{1B}[0m\u{1B}[48;2;21;21;21m →  w292 w293 w294 w295 w296 w297 w298 w299 w300 w301 w302 w303 w304 w305 w306 w307 w308 w309 w310 w311 w312 w313 w314 w315 w316 w317      \u{1B}[0m\n \u{1B}[0m\u{1B}[48;2;21;21;21m   w318 w319 w320 w321 w322 w323 w324 w325 w326 w327 w328 w329 w330 w331 w332 w333 w334 w335 w336 w337 w338 w339 w340 w341 w342 w343 w344  \u{1B}[0m\n \u{1B}[0m\u{1B}[48;2;21;21;21m    w345 w346 w347 w348 w349 w350 w351 w352 w353 w354 w355 w356 w357 w358 w359 w360 w361 w362 w363 w364                                    \u{1B}[0m\n \u{1B}[0m\u{1B}[48;2;21;21;21m   01234567890123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123  \u{1B}[0m\n \u{1B}[0m\u{1B}[48;2;21;21;21m   45678901234567890123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789012345678901234567  \u{1B}[0m\n \u{1B}[0m\u{1B}[48;2;21;21;21m   89012345678901234567890123456789\u{1B}[0m\u{1B}[7m\u{1B}[48;2;21;21;21m \u{1B}[0m\u{1B}[48;2;21;21;21m                                                                                                       \u{1B}[0m\n \u{1B}[0m\u{1B}[48;2;21;21;21m                                                                                                                                           \u{1B}[0m\n\n  \u{1B}[0m\u{1B}[2mGemini 4 Neon 1M Extra High · MAX\u{1B}[0m \u{1B}[0m\u{1B}[2m·\u{1B}[0m \u{1B}[0m\u{1B}[2m2.3%\u{1B}[0m                                                                                   \u{1B}[0m\u{1B}[38;5;5mRun Everything\u{1B}[0m\n  \u{1B}[0m\u{1B}[2m/private/tmp/claude-501/s/724685660575/scratchpad/cursor-scratch · main\u{1B}[0m\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\u{1B}[37;1H\u{1B}[0m\u{1B}[=1;1u"

    /// c19-empty-unfocused-141.vt
    static let unfocusedEmpty = "\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n \u{1B}[0m\u{1B}[48;2;21;21;21m                                                                                                                                           \u{1B}[0m\n \u{1B}[0m\u{1B}[48;2;21;21;21m \u{1B}[0m\u{1B}[2m\u{1B}[48;2;21;21;21m→ Add a follow-up\u{1B}[0m\u{1B}[48;2;21;21;21m                                                                                                                         \u{1B}[0m\n \u{1B}[0m\u{1B}[48;2;21;21;21m                                                                                                                                           \u{1B}[0m\n\n  \u{1B}[0m\u{1B}[2mGemini 4 Neon 1M Extra High · MAX\u{1B}[0m \u{1B}[0m\u{1B}[2m·\u{1B}[0m \u{1B}[0m\u{1B}[2m2.3%\u{1B}[0m                                                                                   \u{1B}[0m\u{1B}[38;5;5mRun Everything\u{1B}[0m\n  \u{1B}[0m\u{1B}[2m/private/tmp/claude-501/s/724685660575/scratchpad/cursor-scratch · main\u{1B}[0m\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\u{1B}[32;1H\u{1B}[0m\u{1B}[=1;1u"

    /// t01-light-typed.vt
    static let lightTyped = "\n\n\n\n\n\n\n\n \u{1B}[48;2;242;242;242m                                                                              \u{1B}[49m\n \u{1B}[48;2;242;242;242m → hello 中文 light\u{1B}[7m \u{1B}[0m\u{1B}[48;2;242;242;242m                                                          \u{1B}[49m\n \u{1B}[48;2;242;242;242m                                                                              \u{1B}[49m\n\n  \u{1B}[2mGemini 4 Neon 1M Extra High · MAX\u{1B}[0m                             \u{1B}[35mRun Everything\u{1B}[39m\n  \u{1B}[2m/private/tmp/claude-501/s/724685660575/scratchpad/cursor-scratch · main\u{1B}[0m\n\n\n\n\n\n\n\n\n\n\n\u{1B}[24;1H"

    /// t02-light-empty.vt
    static let lightEmpty = "\n\n\n\n\n\n\n\n \u{1B}[48;2;242;242;242m                                                                              \u{1B}[49m\n \u{1B}[48;2;242;242;242m \u{1B}[2m→ \u{1B}[0;7m\u{1B}[48;2;242;242;242mP\u{1B}[0;2m\u{1B}[48;2;242;242;242mlan, search, build anything\u{1B}[0m\u{1B}[48;2;242;242;242m                                               \u{1B}[49m\n \u{1B}[48;2;242;242;242m                                                                              \u{1B}[49m\n\n  \u{1B}[2mGemini 4 Neon 1M Extra High · MAX\u{1B}[0m                             \u{1B}[35mRun Everything\u{1B}[39m\n  \u{1B}[2m/private/tmp/claude-501/s/724685660575/scratchpad/cursor-scratch · main\u{1B}[0m\n\n\n\n\n\n\n\n\n\n\n\u{1B}[24;1H"

}
