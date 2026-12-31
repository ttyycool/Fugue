import XCTest
@testable import FugueServerSettingsKit

/// The texts macOS gives an app (why a request failed, open panels) in the language chosen in
/// Fugue: they followed the Mac's, so a Chinese Fugue on an English Mac mixed the two.
final class SystemTextLanguageTests: XCTestCase {
    private var arguments: [String: Any] = [:]
    private var chosen: UserDefaults!
    private let suite = "fugue.tests.system-text-language"

    override func setUp() {
        super.setUp()
        arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        chosen = UserDefaults(suiteName: suite)
        chosen.removePersistentDomain(forName: suite)
    }

    override func tearDown() {
        UserDefaults.standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
        chosen.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private var asked: [String]? {
        UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)["AppleLanguages"] as? [String]
    }

    func testTheChosenLanguageIsAskedOfTheSystemForThisProcessOnly() throws {
        try XCTSkipIf(asked != nil, "the test run was given a language")
        let mac = Locale.preferredLanguages
        let saved = UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?["AppleLanguages"] as? [String]

        SystemTextLanguage.adopt(from: chosen)
        XCTAssertNil(asked, "no language chosen: the Mac's stays")
        chosen.set("system", forKey: "language")
        SystemTextLanguage.adopt(from: chosen)
        XCTAssertNil(asked, "System: the Mac's stays")

        chosen.set("zh-Hans", forKey: "language")
        SystemTextLanguage.adopt(from: chosen)
        XCTAssertEqual(asked, ["zh-Hans"])
        XCTAssertEqual(SystemTextLanguage.preferred, mac, "“System” still means the Mac's language")
        XCTAssertEqual(UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?["AppleLanguages"] as? [String], saved,
                       "nothing is saved")
    }
}
