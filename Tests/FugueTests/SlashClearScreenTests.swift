import FugueCodingAgents
import XCTest
@testable import Fugue

/// The `/clear` typed in a terminal, read from the input and from the agent's screen.
final class SlashClearScreenTests: XCTestCase {
    func testSubmittedSlashClearCommandParserAndAgentSupport() {
        // Bare Enter sequences (CR, LF, Kitty CSI-u unmodified/repeat, xterm modifyOtherKeys)
        let bareEnters: [Data] = [
            Data("\r".utf8),
            Data("\n".utf8),
            Data("\u{1b}[13u".utf8),
            Data("\u{1b}[13;1u".utf8),
            Data("\u{1b}[13;1:1u".utf8),
            Data("\u{1b}[13;1:2u".utf8),
            Data("\u{1b}[27;1;13~".utf8),
        ]
        for enterBytes in bareEnters {
            let snap = TerminalViewportCursorSnapshot(
                viewportLines: ["Previous output", "❯ /clear"],
                cursorRow: 1,
                cursorColumn: 8,
                cursorVisible: true,
                isScrolledToBottom: true
            )
            XCTAssertEqual(
                FeishuTerminalOutputSegmenter.submittedSlashClearCommand(
                    fromInputBytes: enterBytes,
                    viewportSnapshot: snap,
                    agent: .claude
                ),
                "/clear",
                "Expected Enter bytes \(Array(enterBytes)) to match /clear"
            )
        }

        // Composer variants and per-agent clear command support.
        let codexSnap = TerminalViewportCursorSnapshot(
            viewportLines: ["› /new fix tests"],
            cursorRow: 0,
            cursorColumn: 16,
            cursorVisible: true,
            isScrolledToBottom: true
        )
        XCTAssertEqual(
            FeishuTerminalOutputSegmenter.submittedSlashClearCommand(
                fromInputBytes: Data("\r".utf8),
                viewportSnapshot: codexSnap,
                agent: .codex
            ),
            "/new fix tests"
        )
        XCTAssertNil(
            FeishuTerminalOutputSegmenter.submittedSlashClearCommand(
                fromInputBytes: Data("\r".utf8),
                viewportSnapshot: codexSnap,
                agent: .claude
            ),
            "Claude does not treat /new as a clear command"
        )

        let agyResetSnap = TerminalViewportCursorSnapshot(
            viewportLines: ["> /reset"],
            cursorRow: 0,
            cursorColumn: 8,
            cursorVisible: true,
            isScrolledToBottom: true
        )
        XCTAssertEqual(
            FeishuTerminalOutputSegmenter.submittedSlashClearCommand(
                fromInputBytes: Data("\r".utf8),
                viewportSnapshot: agyResetSnap,
                agent: .agy
            ),
            "/reset"
        )
        XCTAssertNil(
            FeishuTerminalOutputSegmenter.submittedSlashClearCommand(
                fromInputBytes: Data("\r".utf8),
                viewportSnapshot: agyResetSnap,
                agent: .codex
            ),
            "Codex does not treat /reset as a clear command"
        )

        // Autocomplete popup with visible cursor (`❯ /cl` + highlighted `/clear`).
        let popupSnap = TerminalViewportCursorSnapshot(
            viewportLines: [
                "│ ❯ /cl                   │",
                "└─────────────────────────┘",
                "  ❯ /clear  Clear conversation history",
                "  › /compact  Compact context",
            ],
            cursorRow: 0,
            cursorColumn: 7,
            cursorVisible: true,
            isScrolledToBottom: true
        )
        XCTAssertEqual(
            FeishuTerminalOutputSegmenter.submittedSlashClearCommand(
                fromInputBytes: Data("\r".utf8),
                viewportSnapshot: popupSnap,
                agent: .claude
            ),
            "/clear"
        )

        // Hidden-cursor boxed Ink composer (`cursorVisible: false`, parked below bottom border).
        let hiddenCursorBox = TerminalViewportCursorSnapshot(
            viewportLines: [
                "Previous conversation",
                "┌─────────────────────────┐",
                "│ ❯ /clear                │",
                "└─────────────────────────┘",
                "  ? for shortcuts",
            ],
            cursorRow: 4,
            cursorColumn: 0,
            cursorVisible: false,
            isScrolledToBottom: true
        )
        XCTAssertEqual(
            FeishuTerminalOutputSegmenter.composerClearCommandTail(in: hiddenCursorBox, agent: .claude),
            "/clear"
        )

        let hiddenCursorPopup = TerminalViewportCursorSnapshot(
            viewportLines: [
                "┌─────────────────────────┐",
                "│ ❯ /cl                   │",
                "└─────────────────────────┘",
                "  ❯ /clear  Clear conversation history",
            ],
            cursorRow: 3,
            cursorColumn: 0,
            cursorVisible: false,
            isScrolledToBottom: true
        )
        XCTAssertEqual(
            FeishuTerminalOutputSegmenter.composerClearCommandTail(in: hiddenCursorPopup, agent: .claude),
            "/clear"
        )

        // Hidden-cursor guard: empty active composer must NOT match historical `❯ /clear` above it.
        let hiddenCursorEmptyActive = TerminalViewportCursorSnapshot(
            viewportLines: [
                "❯ /clear",
                "Conversation cleared.",
                "┌─────────────────────────┐",
                "│ ❯                       │",
                "└─────────────────────────┘",
                "  ? for shortcuts",
            ],
            cursorRow: 5,
            cursorColumn: 0,
            cursorVisible: false,
            isScrolledToBottom: true
        )
        XCTAssertNil(FeishuTerminalOutputSegmenter.composerClearCommandTail(in: hiddenCursorEmptyActive, agent: .claude))

        // Hidden cursor when scrolled up away from bottom must return nil.
        let hiddenCursorScrolledUp = TerminalViewportCursorSnapshot(
            viewportLines: [
                "┌─────────────────────────┐",
                "│ ❯ /clear                │",
                "└─────────────────────────┘",
            ],
            cursorRow: 2,
            cursorColumn: 0,
            cursorVisible: false,
            isScrolledToBottom: false
        )
        XCTAssertNil(FeishuTerminalOutputSegmenter.composerClearCommandTail(in: hiddenCursorScrolledUp, agent: .claude))

        // Inline command submission and bracketed paste.
        XCTAssertEqual(
            FeishuTerminalOutputSegmenter.submittedSlashClearCommand(
                fromInputBytes: Data("/clear\r".utf8),
                viewportSnapshot: nil,
                agent: .claude
            ),
            "/clear"
        )
        XCTAssertEqual(
            FeishuTerminalOutputSegmenter.submittedSlashClearCommand(
                fromInputBytes: Data("\u{1b}[200~/new\u{1b}[201~\r".utf8),
                viewportSnapshot: nil,
                agent: .codex
            ),
            "/new"
        )

        // Rejections: Shift+Enter, Alt+Enter, Kitty release, multi-line paste, numbered approval menu.
        let activeSnap = TerminalViewportCursorSnapshot(
            viewportLines: ["❯ /clear"],
            cursorRow: 0,
            cursorColumn: 8,
            cursorVisible: true,
            isScrolledToBottom: true
        )
        XCTAssertNil(FeishuTerminalOutputSegmenter.submittedSlashClearCommand(fromInputBytes: Data("\u{1b}[13;2u".utf8), viewportSnapshot: activeSnap, agent: .claude))
        XCTAssertNil(FeishuTerminalOutputSegmenter.submittedSlashClearCommand(fromInputBytes: Data("\u{1b}\r".utf8), viewportSnapshot: activeSnap, agent: .claude))
        XCTAssertNil(FeishuTerminalOutputSegmenter.submittedSlashClearCommand(fromInputBytes: Data("\u{1b}[13;1:3u".utf8), viewportSnapshot: activeSnap, agent: .claude))
        XCTAssertNil(FeishuTerminalOutputSegmenter.submittedSlashClearCommand(fromInputBytes: Data("/clear\nhello\r".utf8), viewportSnapshot: nil, agent: .claude))

        let menuSnap = TerminalViewportCursorSnapshot(
            viewportLines: ["❯ 1. Yes"],
            cursorRow: 0,
            cursorColumn: 8,
            cursorVisible: true,
            isScrolledToBottom: true
        )
        XCTAssertNil(FeishuTerminalOutputSegmenter.submittedSlashClearCommand(fromInputBytes: Data("\r".utf8), viewportSnapshot: menuSnap, agent: .claude))

        // Banner and error detection helpers.
        XCTAssertTrue(FeishuTerminalOutputSegmenter.containsSlashCommandError(in: ["❯ /new", "Unknown skill: new"]))
        XCTAssertTrue(FeishuTerminalOutputSegmenter.containsSlashCommandError(in: ["Unknown command: /reset"]))
        XCTAssertFalse(FeishuTerminalOutputSegmenter.containsSlashCommandError(in: ["All tests passed."]))

        XCTAssertTrue(FeishuTerminalOutputSegmenter.containsClearConfirmationBanner(in: ["Conversation cleared."]))
        XCTAssertTrue(FeishuTerminalOutputSegmenter.containsClearConfirmationBanner(in: ["Claude Code v2.1", "(no content)"]))
        XCTAssertFalse(FeishuTerminalOutputSegmenter.containsClearConfirmationBanner(in: ["Editing Sources/App.swift"]))
    }

    func testHiddenCursorComposerClearCommandIgnoresHistoricalClearAboveBoxAndOutput() {
        // 1. Wrapped multi-line composer inside borders with historical `❯ /clear` above the top border.
        let wrappedComposerWithHistoricalClear = TerminalViewportCursorSnapshot(
            viewportLines: [
                "❯ /clear",
                "─────────────────────────────",
                "❯ /personal-copilot",
                "继续分析今天的讨论会",
                "─────────────────────────────",
                "  ⏵⏵ bypass permissions on",
            ],
            cursorRow: 5,
            cursorColumn: 0,
            cursorVisible: false,
            isScrolledToBottom: true
        )
        XCTAssertNil(
            FeishuTerminalOutputSegmenter.composerClearCommandTail(
                in: wrappedComposerWithHistoricalClear,
                agent: .claude
            ),
            "Wrapped multi-line composer must not jump above the top border to match historical `❯ /clear`"
        )

        // 2. Interactive permission menu inside borders with historical `❯ /clear` above the top border.
        let permissionMenuWithHistoricalClear = TerminalViewportCursorSnapshot(
            viewportLines: [
                "❯ /clear",
                "─────────────────────────────",
                "Do you want to proceed?",
                "❯ 1. Yes",
                "  2. No",
                "─────────────────────────────",
            ],
            cursorRow: 5,
            cursorColumn: 0,
            cursorVisible: false,
            isScrolledToBottom: true
        )
        XCTAssertNil(
            FeishuTerminalOutputSegmenter.composerClearCommandTail(
                in: permissionMenuWithHistoricalClear,
                agent: .claude
            ),
            "Interactive approval menu must not jump above the top border to match historical `❯ /clear`"
        )

        // 3. Borderless / redraw viewport where `❯ /clear` already has submitted output (`⎿  (no content)`) below it.
        let historicalClearWithOutputBelow = TerminalViewportCursorSnapshot(
            viewportLines: [
                "❯ /clear",
                "  ⎿  (no content)",
                "● Bash(fugue whoami --json)",
                "  Running…",
            ],
            cursorRow: 3,
            cursorColumn: 0,
            cursorVisible: false,
            isScrolledToBottom: true
        )
        XCTAssertNil(
            FeishuTerminalOutputSegmenter.composerClearCommandTail(
                in: historicalClearWithOutputBelow,
                agent: .claude
            ),
            "Historical `❯ /clear` followed by command/tool output must never match as active composer"
        )
    }
}
