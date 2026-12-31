import FugueCodingAgents
import FugueServerSettingsKit
import FugueSettingsUI
import FugueTestDefaults
import XCTest
@testable import Fugue

/// The lists every client keeps in its own code (`shared/contracts`): the Windows client's tests
/// compare its lists with the same files. A change here is made on every platform, or listed in
/// that platform's test as its difference.
final class SharedContractsTests: XCTestCase {
    private struct ShortcutSection: Decodable, Equatable { let section: String, actions: [String] }
    private struct PaletteCommand: Decodable, Equatable { let pin: String, section: String? }
    private struct Agents: Decodable {
        struct Launcher: Decodable, Equatable { let id: String, name: String }
        let launcher: [Launcher], logos: [String]
    }

    func testTheShortcutsPageListsTheSharedActionsInTheirOrder() throws {
        let ours = ShortcutCatalog.sections.map { section in
            ShortcutSection(section: section.title, actions: section.items.flatMap { item -> [String] in
                switch item {
                case .action(let id, _, _): return [id]
                case .group(_, let variants): return variants.compactMap(\.id)
                case .argumentsOnly: return []
                }
            })
        }
        let shared: [ShortcutSection] = try SharedFiles.contract("shortcuts")
        XCTAssertEqual(ours.map(\.section), shared.map(\.section))
        for (mine, theirs) in zip(ours, shared) { XCTAssertEqual(mine.actions, theirs.actions, mine.section) }
    }

    /// The palette builds its list for the state it opens in and leaves out what cannot run then:
    /// the whole list is in its source.
    func testThePalettesRootListIsTheSharedOne() throws {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Fugue/CommandPaletteView.swift")
        let text = try String(contentsOf: source, encoding: .utf8)
        let start = try XCTUnwrap(text.range(of: "let specs: [BuiltInSpec] = ["))
        let end = try XCTUnwrap(text.range(of: "].filter { spec in", range: start.upperBound..<text.endIndex))
        func quoted(after mark: String, in line: String) -> String? {
            line.range(of: mark).map { String(line[$0.upperBound...].prefix { $0 != "\"" }) }
        }
        let ours = text[start.upperBound..<end.lowerBound].split(separator: "\n").compactMap { raw -> PaletteCommand? in
            let line = raw.trimmingCharacters(in: .whitespaces)
            let literals = line.split(separator: "\"", omittingEmptySubsequences: false).enumerated().filter { $0.offset % 2 == 1 }.map { String($0.element) }
            let pin: String?
            if line.hasPrefix("BuiltInSpec(") { pin = quoted(after: "pinKey: \"", in: line) }
            else if line.hasPrefix("choice(") { pin = "choice." + literals[1] }
            else if line.hasPrefix("toggle(") { pin = literals[2] }
            else { return nil }
            return PaletteCommand(pin: pin ?? "<no pin: \(line.prefix(60))>", section: quoted(after: "section: \"", in: line))
        }
        XCTAssertEqual(ours, try SharedFiles.contract("palette-commands", as: [PaletteCommand].self))
    }

    func testTheAgentsAreTheSharedOnes() throws {
        let shared: Agents = try SharedFiles.contract("agents")
        XCTAssertEqual(FeishuLauncherAgent.allCases.map { Agents.Launcher(id: $0.rawValue, name: $0.displayName) }, shared.launcher)
        XCTAssertEqual(SettingsAgentLogos.ids, shared.logos)
    }

    func testTheBotsScopesAreTheSharedOnes() throws {
        XCTAssertEqual(FeishuScopes.required, try SharedFiles.contract("feishu-scopes", as: [String].self))
    }

    // MARK: Tables the app reads at run time

    func testTheSettingsSearchTableNamesPagesThisAppHas() {
        XCTAssertEqual(SettingsSearchRecord.all.count, 110)
        XCTAssertEqual(Set(SettingsSearchRecord.all.map(\.id)).count, SettingsSearchRecord.all.count, "ids are unique")
        XCTAssertEqual(SettingsSearchEntry.all.count, 102)
        for record in SettingsSearchRecord.all {
            XCTAssertTrue(SettingsPage(rawValue: record.page) != nil || ServerSettingsPage(rawValue: record.page) != nil,
                          "\(record.id) is on “\(record.page)”, a page no Settings window has")
        }
    }

    func testThePaletteKeywordsAreRead() throws {
        XCTAssertEqual(PaletteKeywords.forPin("nope"), [])
        let pins = Set(try SharedFiles.contract("palette-commands", as: [PaletteCommand].self).map(\.pin))
        let table: [String: [String: String]] = try XCTUnwrap(SharedResources.table("palette-keywords"))
        XCTAssertEqual(table.values.map(\.count).reduce(0, +), 157)
        for pin in pins { XCTAssertEqual(PaletteKeywords.forPin(pin).first, table.values.lazy.compactMap { $0[pin] }.first, pin) }
        XCTAssertTrue(pins.contains { !PaletteKeywords.forPin($0).isEmpty })
    }
}
