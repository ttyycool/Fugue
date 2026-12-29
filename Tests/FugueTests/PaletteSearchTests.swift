import XCTest
@testable import Fugue

/// Build 1853's palette ranking and highlighting, checked against its observed result orders.
final class PaletteSearchTests: XCTestCase {
    private func order(_ titles: [String], _ query: String, keywords: [String: [String]] = [:]) -> [String] {
        let matched = titles.filter { PaletteSearch.score(title: $0, keywords: keywords[$0] ?? [], query: query) != nil }
        return PaletteSearch.ranked(matched, title: { $0 }, keywords: { keywords[$0] ?? [] }, query: query)
    }

    func testChangeOrdersByLengthThenCatalog() {
        // Catalog order (Fugue's list) differs from the reference app's result order, which is by title length.
        let catalog = ["Change Session…", "Change Theme", "Change Interface Style", "Change Terminal Font", "Change Cursor Style",
                       "Change Tab Icon Count", "Change Tab Icon Color", "Change App Icon", "Change Light Theme", "Change Dark Theme",
                       "Change Line Height", "Change Error Status", "Change Done Status", "Change Shortcut…"]
        XCTAssertEqual(Array(order(catalog, "Change").prefix(8)),
                       ["Change Theme", "Change Session…", "Change App Icon", "Change Shortcut…", "Change Dark Theme",
                        "Change Light Theme", "Change Line Height", "Change Done Status"])
    }

    func testEachQueryWordMatchesOnItsOwnAndWordStartsRankFirst() {
        let catalog = ["Change Theme", "Change Shortcut…", "Change Line Height", "Change Dark Theme", "Change Terminal Font", "Change App Icon"]
        XCTAssertEqual(order(catalog, "Change T"),
                       ["Change Theme", "Change Dark Theme", "Change Terminal Font", "Change Shortcut…", "Change Line Height"])
        XCTAssertEqual(order(catalog, "Change A").first, "Change App Icon", "A word starting with A beats the a in Change")
    }

    func testTitleStartRanksAboveWordStartAndKeywordsLast() {
        let catalog = ["New Tab", "Close Tab", "Rename Tab", "Go to Directory…", "Tabs Above", "Tabs on Left Side", "Hide Activity in Tabs"]
        XCTAssertEqual(order(catalog, "Tab", keywords: ["Go to Directory…": ["new tab"]]),
                       ["Tabs Above", "Tabs on Left Side", "New Tab", "Close Tab", "Rename Tab", "Hide Activity in Tabs", "Go to Directory…"])
        XCTAssertNil(PaletteSearch.score(title: "Change Theme", query: "Change S"))
    }

    func testReferenceSplitAndFocusOrders() {
        // Build 1853, "split pane" and "focus pane" (the reference app catalog order: Left, Right, Up, Down; Previous, Next).
        XCTAssertEqual(order(["Split Pane Left", "Split Pane Right", "Split Pane Up", "Split Pane Down", "Split Pane Best Fit"], "split pane"),
                       ["Split Pane Up", "Split Pane Left", "Split Pane Down", "Split Pane Right", "Split Pane Best Fit"])
        XCTAssertEqual(order(["Focus Pane Left", "Focus Pane Right", "Focus Pane Up", "Focus Pane Down", "Focus Previous Pane", "Focus Next Pane"], "focus pane"),
                       ["Focus Pane Up", "Focus Pane Left", "Focus Pane Down", "Focus Next Pane", "Focus Pane Right", "Focus Previous Pane"])
    }

    func testReferenceKeywordsAndLooseMatchesRankLast() {
        // Build 1853 "split pane": Hide Pane Headers and Disable Autobalance Splits come through keywords.
        XCTAssertNotNil(PaletteSearch.score(title: "Hide Pane Headers", keywords: PaletteKeywords.forPin("toggleSplitHeaders"), query: "split pane"))
        XCTAssertNil(PaletteSearch.score(title: "Hide Pane Headers", query: "split pane"))
        // "focus pane": a keyword word start ranks above a match inside a keyword word ("unfocused").
        let follows = PaletteSearch.score(title: "Enable Focus Follows Mouse", keywords: PaletteKeywords.forPin("toggleFocusFollowsMouse"), query: "focus pane")
        let fade = PaletteSearch.score(title: "Change Inactive Pane Fade", keywords: PaletteKeywords.forPin("choice.inactiveFade"), query: "focus pane")
        XCTAssertLessThan(try XCTUnwrap(follows), try XCTUnwrap(fade))
        // "new": letters in order in the title, after every keyword match.
        XCTAssertEqual(PaletteSearch.score(title: "Change Working Status", query: "new"), 5)
        XCTAssertEqual(PaletteSearch.score(title: "Go to Directory…", keywords: PaletteKeywords.forPin("goToDirectory"), query: "new"), 3)
        XCTAssertNil(PaletteSearch.score(title: "Change Theme", query: "new"))
    }

    func testHighlightsMatchedWordsOfTwoOrMoreLetters() {
        func marked(_ title: String, _ query: String) -> [String] { PaletteSearch.highlights(title: title, query: query).map { String(title[$0]) } }
        XCTAssertEqual(marked("Change Theme", "Change T"), ["Change"])
        XCTAssertEqual(marked("Tabs on Left Side", "Tab"), ["Tab"])
        XCTAssertEqual(marked("Hide Activity in Tabs", "tab"), ["Tab"])
        XCTAssertEqual(marked("Change Error Status", "status"), ["Status"])
        XCTAssertEqual(marked("Change Terminal Font", "change terminal"), ["Change", "Terminal"])
        XCTAssertEqual(marked("Disable Autobalance Splits", "split pane"), ["Split"], "Only matched words are marked")
    }
}
