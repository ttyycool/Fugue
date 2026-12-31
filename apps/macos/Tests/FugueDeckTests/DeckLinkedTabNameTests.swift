import XCTest
@testable import FugueDeck

/// A linked terminal tab takes the conversation's name only while it has the placeholder label.
final class DeckLinkedTabNameTests: XCTestCase {
    func testOnlyPlaceholderLabelsAreReplaced() {
        XCTAssertTrue(DeckStore.isPlaceholderTabLabel(""))
        XCTAssertTrue(DeckStore.isPlaceholderTabLabel("New Codex Thread"))
        XCTAssertTrue(DeckStore.isPlaceholderTabLabel("New TRAE Thread"))
        XCTAssertFalse(DeckStore.isPlaceholderTabLabel("install-typie-panstar"))
        XCTAssertFalse(DeckStore.isPlaceholderTabLabel("New idea"))
    }

    func testDeckForgetsTheTerminalItWasStartedFrom() {
        setenv("FUGUE_PANE", "block:X", 1)
        setenv("FUGUE_SESSION", "session:X", 1)
        setenv("FUGUE_SOCKET", "/tmp/fugue-test.sock", 1)
        FugueDeckApp.forgetLaunchingTerminal()
        XCTAssertNil(getenv("FUGUE_PANE"))
        XCTAssertNil(getenv("FUGUE_SESSION"))
        XCTAssertNotNil(getenv("FUGUE_SOCKET"))
        unsetenv("FUGUE_SOCKET")
    }
}
