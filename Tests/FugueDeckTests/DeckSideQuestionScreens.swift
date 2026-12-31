import Foundation
import FugueTestDefaults

/// Screens of Claude Code 2.1.339's input box and its /btw panel, captured from fugue-server's
/// `block.format` `vt` (rows above the box or panel blanked, OSC palette removed). The Windows
/// client's tests replay the same ones (`shared/fixtures/side-question-screens.json`).
enum DeckSideQuestionScreens {
    private struct Screen: Decodable { let vt: String }
    private static let screens: [String: Screen] = {
        (try? JSONDecoder().decode([String: Screen].self, from: SharedFiles.fixture("side-question-screens.json"))) ?? [:]
    }()
    private static func screen(_ name: String) -> String { screens[name]?.vt ?? "" }

    /// Claude Code 2.1.339 working, 141 columns: `/btw ` typed, its argument hint `[question]` drawn grey (not faint) after the cursor. The user's own tab when Deck refused to send.
    static let busyBtwHint = screen("busyBtwHint")
    /// Idle, 141 columns: the same hint.
    static let idleBtwHint = screen("idleBtwHint")
    /// 80 columns: the user's /btw question pasted, wrapped where a wide character did not fit.
    static let wrappedCJK = screen("wrappedCJK")
    /// 80 columns, main turn still writing: the panel with the answer and more below.
    static let panelAnsweringBusy = screen("panelAnsweringBusy")
    /// 80 columns: an answer longer than the panel, at its top, footer wrapped onto two rows.
    static let panelNumbersTop = screen("panelNumbersTop")
    /// 141 columns: the same answer scrolled to its end.
    static let panelNumbersScrolled = screen("panelNumbersScrolled")
    /// 141 columns: a third side question, truncated, still answering.
    static let panelLongQuestionAnswering = screen("panelLongQuestionAnswering")
    /// 141 columns: its answer, CJK wrapped.
    static let panelLongQuestion = screen("panelLongQuestion")
}
