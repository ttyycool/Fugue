import AppKit
import CTerminal
import XCTest
@testable import Fugue
import FugueTestDefaults

final class ThemeImportTests: XCTestCase {
    struct Reference: Decodable {
        struct Case: Decodable {
            struct Expected: Decodable {
                let name, appearance: String
                let foreground, background, cursor, cursorText, selection, selectionForeground: UInt32
                let ansi: [UInt32]
                let paletteGenerate, paletteHarmonious: Bool
                let extendedPalette: [String: UInt32]
            }
            let `case`, fileName, dataBase64: String
            let accepted: Bool
            let expected: Expected?
            let error: String?
            var data: Data { Data(base64Encoded: dataBase64)! }
        }
        let cases: [Case]
    }
    func reference() throws -> Reference {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "reference-theme-import-1696", withExtension: "json", subdirectory: "Fixtures"))
        return try JSONDecoder().decode(Reference.self, from: Data(contentsOf: url))
    }
    func testGhosttyAndITermImportsMatchInstalled1696ParserRecordsAndVTColors() throws {
        let terminal = try XCTUnwrap(tc_terminal_new(256, 1))
        defer { tc_terminal_free(terminal) }
        let bytes = Array((0..<256).map { "\u{1b}[38;5;\($0)mX" }.joined().utf8)
        tc_terminal_write(terminal, bytes, bytes.count)
        for sample in try reference().cases {
            guard sample.accepted else {
                XCTAssertThrowsError(try ThemeImporter.parse(data: sample.data, fileName: sample.fileName)) { error in
                    XCTAssertEqual(error.localizedDescription, sample.error, sample.case)
                }
                continue
            }
            let expected = try XCTUnwrap(sample.expected), theme = try ThemeImporter.parse(data: sample.data, fileName: sample.fileName)
            XCTAssertTrue(theme.valid, sample.case); XCTAssertEqual(theme.name, expected.name); XCTAssertEqual(theme.appearance, expected.appearance)
            XCTAssertEqual(theme.resolvedRoles.background, expected.background); XCTAssertEqual(theme.resolvedRoles.foreground, expected.foreground)
            XCTAssertEqual(theme.resolvedRoles.cursor, expected.cursor); XCTAssertEqual(theme.cursorText, expected.cursorText)
            XCTAssertEqual(theme.resolvedRoles.selection, expected.selection); XCTAssertEqual(theme.resolvedRoles.selectionForeground, expected.selectionForeground)
            XCTAssertEqual(theme.ansi, expected.ansi); XCTAssertEqual(theme.paletteGenerate, expected.paletteGenerate); XCTAssertEqual(theme.paletteHarmonious, expected.paletteHarmonious)
            theme.apply(to: terminal)
            let values = NSMutableArray(); var cursor = TCCursor()
            tc_terminal_render(terminal, Unmanaged.passUnretained(values).toOpaque(), { context, cell in
                guard let context, let cell else { return }
                Unmanaged<NSMutableArray>.fromOpaque(context).takeUnretainedValue().add(NSNumber(value: cell.pointee.foreground))
            }, &cursor)
            let rendered = values.compactMap { ($0 as? NSNumber)?.uint32Value }
            XCTAssertEqual(rendered.count, 256)
            XCTAssertEqual(Array(rendered.prefix(16)), expected.ansi, sample.case)
            for (key, color) in expected.extendedPalette { XCTAssertEqual(rendered[Int(key)!], color, "\(sample.case) palette \(key)") }
        }
    }
    func testAtomicImportReimportRemovalAndPreferencesScopeIsolation() throws {
        _ = NSApplication.shared; _ = NSApp.setActivationPolicy(.prohibited)
        let sample = try XCTUnwrap(reference().cases.first { $0.case == "minimal" })
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("fugue-theme-import-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent(sample.fileName); try sample.data.write(to: url)
        let suite = TestDefaults.name("fugue-import-pref-" + UUID().uuidString), otherSuite = TestDefaults.name("fugue-import-other-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite)), otherDefaults = try XCTUnwrap(TestDefaults.suite(otherSuite))
        defer { defaults.removeTestSuite(named: suite); otherDefaults.removeTestSuite(named: otherSuite) }
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        let shared = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        let isolated = WorkspaceModel(cwd: "/tmp", defaults: otherDefaults, startShell: false)
        defer { model.closeAll(); shared.closeAll(); isolated.closeAll() }
        model.colorScheme = .light
        let selected = try model.importTheme(at: url)
        XCTAssertEqual(model.colorScheme, .light, "Import chooses its appearance's theme without forcing the current scheme")
        XCTAssertEqual(model.themeSelection.dark, selected.id)
        RunLoop.main.run(until: Date().addingTimeInterval(0.04))
        XCTAssertEqual(shared.importedThemes, model.importedThemes); XCTAssertEqual(shared.themeSelection.dark, selected.id)
        XCTAssertTrue(isolated.importedThemes.isEmpty); XCTAssertNil(isolated.availableThemes.first { $0.id == selected.id })
        XCTAssertEqual(try model.importTheme(at: url).id, selected.id); XCTAssertEqual(model.importedThemes.count, 1)
        let changed = String(decoding: sample.data, as: UTF8.self).replacingOccurrences(of: "#102030", with: "#203040")
        try Data(changed.utf8).write(to: url)
        XCTAssertEqual(try model.importTheme(at: url).id, selected.id)
        XCTAssertEqual(model.importedThemes[0].resolvedRoles.background, 0x203040)
        model.dark = true; XCTAssertEqual(model.theme?.resolvedRoles.background, 0x203040)
        let restored = WorkspaceThemePreferences.load(defaults)
        XCTAssertEqual(restored.customThemes, model.importedThemes); XCTAssertEqual(restored.selection.dark, selected.id)
        try Data("background=invalid".utf8).write(to: url)
        let previous = defaults.data(forKey: "workspaceThemePreferences")
        XCTAssertThrowsError(try model.importTheme(at: url)); XCTAssertEqual(defaults.data(forKey: "workspaceThemePreferences"), previous)
        model.removeImportedTheme(selected.id)
        XCTAssertTrue(model.importedThemes.isEmpty); XCTAssertEqual(model.themeSelection.dark, "merino-dark")
        RunLoop.main.run(until: Date().addingTimeInterval(0.04)); XCTAssertTrue(shared.importedThemes.isEmpty)
        model.closeAll(); XCTAssertThrowsError(try model.importTheme(at: url))
    }
    func testVersionedMigrationInvalidRecordsAndWrongAppearanceRecovery() throws {
        let suite = TestDefaults.name("fugue-theme-migration-" + UUID().uuidString), defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removeTestSuite(named: suite) }
        var old = WorkspaceThemeSelection.standard; old.light = "alpine-milk"
        defaults.set(try JSONEncoder().encode(old), forKey: "workspaceThemes")
        XCTAssertEqual(WorkspaceThemePreferences.load(defaults).selection, old)
        let sample = try XCTUnwrap(reference().cases.first { $0.case == "minimal" })
        let imported = try ThemeImporter.parse(data: sample.data, fileName: sample.fileName)
        var preferences = WorkspaceThemePreferences.standard; try preferences.insert(imported)
        preferences.selection.light = imported.id
        XCTAssertEqual(preferences.normalized().selection.light, "lavender-postcard")
        var missing = imported; missing.cursorText = nil
        var incomplete = preferences; incomplete.customThemes = [missing]
        XCTAssertTrue(incomplete.normalized().customThemes.isEmpty, "Custom preference records require the fields declared in their schema")
        preferences.customThemes.append(imported)
        XCTAssertEqual(preferences.normalized().customThemes.count, 1)
        var corrupt = imported; corrupt.paletteOverrides = ["256": 0x123456]; preferences.customThemes = [corrupt]
        XCTAssertTrue(preferences.normalized().customThemes.isEmpty); XCTAssertEqual(preferences.normalized().selection.dark, "merino-dark")
        defaults.set(Data("{\"format\":\"future\"}".utf8), forKey: "workspaceThemePreferences")
        XCTAssertEqual(WorkspaceThemePreferences.load(defaults), .standard)
    }
    func testAsyncReaderCannotCommitAfterWorkspaceCloses() throws {
        _ = NSApplication.shared
        let suite = TestDefaults.name("fugue-theme-stale-" + UUID().uuidString), defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removeTestSuite(named: suite) }
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        let sample = try XCTUnwrap(reference().cases.first { $0.case == "minimal" })
        let theme = try ThemeImporter.parse(data: sample.data, fileName: sample.fileName)
        let started = expectation(description: "Reader started off main thread"), finished = expectation(description: "Reader finished")
        let release = DispatchSemaphore(value: 0)
        model.importThemeInBackground(at: URL(fileURLWithPath: "/tmp/owned-theme")) { _ in
            XCTAssertFalse(Thread.isMainThread); started.fulfill(); _ = release.wait(timeout: .now() + 3)
            finished.fulfill(); return theme
        }
        wait(for: [started], timeout: 2); XCTAssertTrue(model.themeImportLoading)
        model.closeAll(); release.signal(); wait(for: [finished], timeout: 2)
        RunLoop.main.run(until: Date().addingTimeInterval(0.04))
        XCTAssertFalse(model.themeImportLoading); XCTAssertTrue(model.importedThemes.isEmpty)
        XCTAssertNil(defaults.data(forKey: "workspaceThemePreferences"))
    }
    func testRealITermFileCommitsThroughTheAsynchronousReader() throws {
        _ = NSApplication.shared
        let sample = try XCTUnwrap(reference().cases.first { $0.case == "iterm" })
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Native iTerm-" + UUID().uuidString + ".itermcolors")
        try sample.data.write(to: url); defer { try? FileManager.default.removeItem(at: url) }
        let suite = TestDefaults.name("fugue-iterm-async-" + UUID().uuidString), defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removeTestSuite(named: suite) }
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        model.importThemeInBackground(at: url)
        let imported = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !model.themeImportLoading && model.importedThemes.count == 1 }, object: nil)
        wait(for: [imported], timeout: 4)
        let theme = try XCTUnwrap(model.importedThemes.first)
        XCTAssertEqual(theme.resolvedRoles.background, sample.expected?.background)
        XCTAssertEqual(model.themeSelection.light, theme.id); XCTAssertNil(model.themeImportError)
        XCTAssertEqual(WorkspaceThemePreferences.load(defaults).customThemes, [theme])
    }
    func testIncludesLimitsBinaryPlistAndInvalidInputsDoNotExecuteConfig() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("fugue-theme-includes-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let sample = try XCTUnwrap(reference().cases.first { $0.case == "minimal" })
        try sample.data.write(to: directory.appendingPathComponent("base"))
        let included = try ThemeImporter.parse(data: Data("config-file=base\nconfig-file=?missing\nbackground=#334455\ncommand=touch SHOULD_NOT_EXIST\n".utf8), fileName: "included", baseURL: directory)
        XCTAssertEqual(included.resolvedRoles.background, 0x334455); XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("SHOULD_NOT_EXIST").path))
        try Data("config-file=cycle".utf8).write(to: directory.appendingPathComponent("cycle"))
        XCTAssertThrowsError(try ThemeImporter.read(directory.appendingPathComponent("cycle")))
        XCTAssertThrowsError(try ThemeImporter.parse(data: Data(repeating: 65, count: ThemeImporter.maximumFileBytes + 1), fileName: "large"))
        XCTAssertThrowsError(try ThemeImporter.parse(data: Data([0xff, 0xfe, 0xff]), fileName: "bad"))
        let iterm = try XCTUnwrap(reference().cases.first { $0.case == "iterm" })
        let object = try PropertyListSerialization.propertyList(from: iterm.data, format: nil)
        let binary = try PropertyListSerialization.data(fromPropertyList: object, format: .binary, options: 0)
        XCTAssertEqual(try ThemeImporter.parse(data: binary, fileName: "binary.itermcolors").resolvedRoles.background, iterm.expected?.background)
        XCTAssertNil(ThemeImporter.color("#wrong")); XCTAssertEqual(ThemeImporter.color("ForestGreen"), 0x228b22)
    }
}
