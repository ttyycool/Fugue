import XCTest
@testable import Fugue

/// The app was called Tyco. Nothing answers to that name any more, except the one-time
/// copy of settings saved under the old identifier.
final class FugueRenameTests: XCTestCase {
    func testActionsAreNamedFugueOnly() {
        XCTAssertEqual(ShortcutFileReference.invocation(for: "splitRight").name, "fugue.splitRight")
        XCTAssertEqual(ShortcutFileReference.invocation(for: "aboutFugue").name, "fugue.aboutFugue")
        XCTAssertEqual(ShortcutFileReference.invocation(for: "showFugueHelp").name, "client.help", "the reference app already names Help")
        XCTAssertEqual(ShortcutFileReference.nativeID(.init(name: "fugue.splitRight", args: nil)), "splitRight")
        XCTAssertEqual(ShortcutFileReference.nativeID(.init(name: "fugue.aboutFugue", args: nil)), "aboutFugue")
        XCTAssertNil(ShortcutFileReference.nativeID(.init(name: "tyco.splitRight", args: nil)))
    }

    func testAppPresentsItselfAsFugue() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let plist = try XCTUnwrap(NSDictionary(contentsOf: root.appendingPathComponent("Resources/Info.plist")) as? [String: Any])
        XCTAssertEqual(plist["CFBundleName"] as? String, "Fugue")
        XCTAssertEqual(plist["CFBundleDisplayName"] as? String, "Fugue")
        XCTAssertEqual(plist["CFBundleExecutable"] as? String, "Fugue")
        XCTAssertEqual(plist["CFBundleIdentifier"] as? String, "local.fugue.terminal")
        let schemes = (plist["CFBundleURLTypes"] as? [[String: Any]])?.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }
        XCTAssertEqual(schemes, ["fugue"])
        for (key, value) in plist { XCTAssertFalse("\(value)".lowercased().contains("tyco"), key) }
    }

    func testSettingsSavedUnderTheTycoIdentifierAreCopiedOnce() throws {
        let tag = UUID().uuidString.lowercased()
        let current = "local.fugue.test-\(tag)", legacy = "local.tyco.test-\(tag)"
        let defaults = UserDefaults.standard
        defer { defaults.removeTestSuite(named: current); defaults.removeTestSuite(named: legacy) }
        XCTAssertEqual(LegacyPreferences.legacyDomain(for: "local.fugue.terminal"), "local.tyco.terminal")
        XCTAssertNil(LegacyPreferences.legacyDomain(for: "com.example.app"))
        XCTAssertFalse(LegacyPreferences.migrate(domain: current), "nothing saved under the old identifier")
        let typography = Data(#"{"size":15,"format":"tyco-terminal-typography-v1"}"#.utf8)
        defaults.setPersistentDomain(["tabStyle": "left", "fontSize": 15, "terminalTypography": typography], forName: legacy)
        XCTAssertTrue(LegacyPreferences.migrate(domain: current))
        XCTAssertEqual(defaults.persistentDomain(forName: current)?["tabStyle"] as? String, "left")
        XCTAssertEqual(defaults.persistentDomain(forName: current)?["fontSize"] as? Int, 15)
        XCTAssertEqual(defaults.persistentDomain(forName: current)?["terminalTypography"] as? Data,
                       Data(#"{"size":15,"format":"fugue-terminal-typography-v1"}"#.utf8), "saved values name the Fugue format")
        defaults.setPersistentDomain(["tabStyle": "top"], forName: current)
        XCTAssertFalse(LegacyPreferences.migrate(domain: current), "settings changed since are not overwritten")
        XCTAssertEqual(defaults.persistentDomain(forName: current)?["tabStyle"] as? String, "top")
    }

    func testConfigurationLivesInTheFugueDirectory() {
        let base = URL(fileURLWithPath: "/tmp/fugue-config")
        XCTAssertEqual(ShortcutController.configurationFile(in: base).path, "/tmp/fugue-config/fugue/init.lua")
    }

    func testTerminalsGetFugueVariablesAndNoFugueOnes() throws {
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        defer { pane.close() }
        let done = expectation(description: "shell printed its environment")
        let token = pane.$reportedTitle.filter { $0 == "ENV_DONE" }.prefix(1).sink { _ in done.fulfill() }
        defer { token.cancel() }
        pane.send(Data("env | grep -c '^FUGUE_PANE='; env | grep -c '^TYCO_'; printf '\\033]2;ENV_DONE\\007'\n".utf8))
        wait(for: [done], timeout: 30)
        let lines = pane.capture().split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        XCTAssertTrue(lines.contains("1"), pane.capture())
        XCTAssertTrue(lines.contains("0"), pane.capture())
    }

    func testAgentSkillIsNamedFugue() {
        let paths = AgentIntegrationContext(root: URL(fileURLWithPath: "/tmp/home"), project: false, cli: URL(fileURLWithPath: "/tmp/fugue"))
        XCTAssertEqual(paths.skill(.claude).path, "/tmp/home/.claude/skills/fugue")
        XCTAssertTrue(AgentIntegrationInstaller.skillMarker.contains("fugue"))
    }
}
