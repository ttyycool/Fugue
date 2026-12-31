import XCTest
import FugueServerSettingsKit
@testable import Fugue

/// Who sees the one-time note about terminals moving into Fugue Server, and what it offers.
/// Pure decisions: nothing is shown and no permission is read here.
final class ServerModeIntroductionTests: XCTestCase {
    private func facts(_ domain: [String: Any]) -> ServerModeIntroduction.LaunchFacts {
        ServerModeIntroduction.launchFacts(domain: domain)
    }

    func testANewInstallHasNothingToBeToldAbout() {
        // What macOS itself writes into a new app's defaults is not an earlier Fugue.
        let fresh = facts(["NSWindow Frame main": "0 0 800 600", "AppleLanguages": ["zh-Hans"], "com.apple.sound.beep": 1])
        XCTAssertFalse(fresh.hasEarlierSettings)
        XCTAssertFalse(fresh.isFirstServerBackedLaunchAfterAnOlderFugue)
        XCTAssertNil(ServerModeIntroduction.plan(facts: fresh, terminalHasAccessibility: true,
                                                 serverAccessibility: .denied, hasDeck: true))
    }

    func testSomeoneComingFromAnOlderFugueIsToldOnce() {
        let upgraded = facts(["updateAutomation": "download", "sessionRestoreEnabled": true])
        XCTAssertTrue(upgraded.isFirstServerBackedLaunchAfterAnOlderFugue)
        XCTAssertEqual(
            ServerModeIntroduction.plan(facts: upgraded, terminalHasAccessibility: false, serverAccessibility: .denied, hasDeck: true),
            .init(offersAccessibility: false, offersDeck: true))
        // Shown: not again.
        let shown = facts(["updateAutomation": "download", ServerModeIntroduction.shownDefaultsKey: true])
        XCTAssertFalse(shown.isFirstServerBackedLaunchAfterAnOlderFugue)
        // The mark alone is not an earlier Fugue.
        XCTAssertFalse(facts([ServerModeIntroduction.shownDefaultsKey: false]).hasEarlierSettings)
    }

    func testSomeoneWhoAlreadyRanAServerBackedBuildIsNotToldAgain() {
        let already = facts(["updateAutomation": "install", ServerModeIntroduction.deckLauncherSeenKey: ["/Applications"]])
        XCTAssertTrue(already.ranServerBackedBuildBefore)
        XCTAssertNil(ServerModeIntroduction.plan(facts: already, terminalHasAccessibility: true,
                                                 serverAccessibility: .denied, hasDeck: true))
    }

    func testAnyMarkOfAnEarlierServerBackedBuildCounts() {
        for mark in [ServerModeIntroduction.launchedDefaultsKey, "feishuBridgeTopicsHandedToServer", "feishuBridgeRelayHandedToServer"] {
            let seen = facts(["updateAutomation": "download", mark: true])
            XCTAssertTrue(seen.ranServerBackedBuildBefore, mark)
            XCTAssertFalse(seen.isFirstServerBackedLaunchAfterAnOlderFugue, mark)
        }
        // An older Fugue's own Feishu keys are not such a mark.
        XCTAssertTrue(facts(["updateAutomation": "download", "feishuBridgeEnabled": true]).isFirstServerBackedLaunchAfterAnOlderFugue)
    }

    func testAccessibilityIsOfferedOnlyWhenFugueHadItAndTheServerSaysItLacksIt() {
        let upgraded = facts(["updateAutomation": "download"])
        func offers(_ terminal: Bool, _ server: ServerPermissionStatus?) -> Bool? {
            ServerModeIntroduction.plan(facts: upgraded, terminalHasAccessibility: terminal,
                                        serverAccessibility: server, hasDeck: false)?.offersAccessibility
        }
        XCTAssertEqual(offers(true, .denied), true)
        XCTAssertEqual(offers(true, .granted), false)
        XCTAssertEqual(offers(false, .denied), false, "nothing was lost: Fugue never had it")
        XCTAssertEqual(offers(true, nil), false, "a server that cannot say gets no button")
        XCTAssertEqual(offers(true, .unknown), false)
    }

    func testTheMessageNamesOnlyWhatApplies() {
        let plain = ServerModeIntroduction.message(.init(offersAccessibility: false, offersDeck: false))
        XCTAssertEqual(plain.detail.components(separatedBy: "\n\n").count, 2)
        let full = ServerModeIntroduction.message(.init(offersAccessibility: true, offersDeck: true))
        XCTAssertEqual(full.detail.components(separatedBy: "\n\n").count, 4)
        XCTAssertTrue(full.detail.contains("Fugue Agents"))
        XCTAssertTrue(full.detail.contains("Accessibility") || full.detail.contains("辅助功能"))
    }
}
