import AppKit
import XCTest
@testable import Fugue
import FugueTestDefaults

final class TypographyTests: XCTestCase {
    override func setUp() { super.setUp(); _ = NSApplication.shared; _ = NSApp.setActivationPolicy(.prohibited) }
    func testPhysicalPixelSpacingAndLineHeightDriveTheGridAtBothScales() {
        for scale: CGFloat in [1, 2] {
            let original = TerminalMetrics(fontSize: 12, backingScale: scale)
            var value = TerminalTypography.standard; value.characterSpacing = 1; value.lineHeightAdjustment = 50
            let changed = TerminalMetrics(fontSize: 12, backingScale: scale, typography: value)
            XCTAssertEqual(changed.cell.width * scale, original.cell.width * scale + 1)
            XCTAssertEqual(changed.cell.height, 21)
            let percentage = value.changingUnit(.percent, size: 12, backingScale: scale)
            XCTAssertEqual(TerminalMetrics(fontSize: 12, backingScale: scale, typography: percentage).cell, changed.cell)
        }
    }
    func testVersionedPersistenceRecoversInvalidDataAndRetainsLegacySize() throws {
        let suite = TestDefaults.name("fugue-typography-" + UUID().uuidString), defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removeTestSuite(named: suite) }
        defaults.set(18, forKey: "fontSize")
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        XCTAssertEqual(model.fontSize, 18); XCTAssertEqual(model.typography, .standard)
        var value = TerminalTypography.standard; value.postScriptName = "Menlo-Bold"; value.characterSpacing = 2; value.fontSmoothing = true
        model.typography = value
        let restored = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        XCTAssertEqual(restored.typography, value)
        value.lineHeightAdjustment = 25; model.typography = value
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        XCTAssertEqual(restored.typography, value, "Existing windows sharing preferences must receive font configuration changes")
        let encoded = try JSONEncoder().encode(value)
        XCTAssertEqual(try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? NSDictionary), value.jsonObject as NSDictionary)
        value.postScriptName = "missing-font-" + UUID().uuidString; value.characterSpacing = .infinity; value.lineHeightAdjustment = .nan
        let recovered = value.normalized()
        XCTAssertEqual(recovered.postScriptName, TerminalTypography.standard.postScriptName)
        XCTAssertEqual(recovered.characterSpacing, 0); XCTAssertEqual(recovered.lineHeightAdjustment, 0)
        defaults.set(Data("{\"format\":\"future-version\"}".utf8), forKey: "terminalTypography")
        XCTAssertEqual(TerminalTypography.load(defaults), .standard)
    }
    func testFamilyAndFaceSelectionsResolveRealInstalledFonts() throws {
        let faces = TerminalFontCatalog.faces(family: "Menlo")
        XCTAssertTrue(faces.contains { $0.id == "Menlo-Regular" })
        XCTAssertTrue(faces.contains { $0.id == "Menlo-Bold" })
        var value = TerminalTypography.standard; value.postScriptName = "Courier-Bold"
        guard NSFont(name: value.postScriptName, size: 12) != nil else { throw XCTSkip("Courier is unavailable on this Mac") }
        let selected = TerminalFontCatalog.choosing("Menlo", current: value)
        XCTAssertEqual(selected.font(size: 12).familyName, "Menlo")
        XCTAssertTrue(NSFontManager.shared.traits(of: selected.font(size: 12)).contains(.boldFontMask))
    }
    func testNonmodalSettingsKeepsMainWindowActionsAvailableAfterExplicitRefocus() throws {
        let suite = TestDefaults.name("fugue-settings-focus-" + UUID().uuidString), defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removeTestSuite(named: suite) }
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        func admitted() -> Bool { model.chromeControlsAdmitted(style: .above, revision: model.paneGeometryRevision) }
        model.showSettings = true
        XCTAssertFalse(admitted())
        model.updateWindowActivity(active: true)
        XCTAssertTrue(model.showSettings); XCTAssertTrue(admitted(), "The settings window may remain open behind the terminal")
        model.settingsDidBecomeKey()
        XCTAssertFalse(admitted(), "Settings text editing must still reject stale terminal actions")
        model.showSettings = false
        XCTAssertTrue(admitted())
    }
    func testHostedTypographyUpdatesExistingRendererAndAllMinimumGeometry() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("fugue-font-fixture-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let shell = folder.appendingPathComponent("fixture-shell")
        try "#!/bin/sh\nHISTFILE=/dev/null; export HISTFILE\nexec /bin/bash --noprofile --norc -i\n".write(to: shell, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: shell.path)
        let previous = ProcessInfo.processInfo.environment["SHELL"]; setenv("SHELL", shell.path, 1)
        let suite = TestDefaults.name("fugue-font-window-" + UUID().uuidString), defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defaults.set("off", forKey: "animationStyle")
        let window = WorkspaceWindow(directory: folder.path, defaults: defaults), model = window.model
        defer {
            window.close()
            let done = expectation(description: "Font fixture PTYs reaped"); PTYShutdown.shared.whenFinished { done.fulfill() }; wait(for: [done], timeout: 5)
            defaults.removeTestSuite(named: suite); try? FileManager.default.removeItem(at: folder)
            if let previous { setenv("SHELL", previous, 1) } else { unsetenv("SHELL") }
        }
        window.contentView?.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        let pane = try XCTUnwrap(model.focusedPane)
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !pane.starting && pane.acceptsInput && pane.view != nil }, object: nil)
        wait(for: [ready], timeout: 4)
        let view = try XCTUnwrap(pane.view), engine = pane.engine
        var value = TerminalTypography.standard; value.postScriptName = "Menlo-Bold"; value.characterSpacing = 1; value.lineHeightAdjustment = 50
        model.typography = value
        window.contentView?.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        XCTAssertTrue(pane.view === view); XCTAssertEqual(pane.engine, engine); XCTAssertTrue(pane.acceptsInput)
        XCTAssertEqual(view.cellRect(0, 0).width, 7 + 1 / window.backingScaleFactor)
        XCTAssertEqual(view.cellRect(0, 0).height, 21)
        #if DEBUG
        XCTAssertEqual(view.debugFontName, "Menlo-Bold")
        #endif
        value.characterSpacing = 20; model.typography = value; model.fontSize = 28
        let minimum = PaneGeometry.minimum(fontSize: 28, backingScale: model.backingScale, typography: value)
        XCTAssertEqual(model.minimumPaneSize, minimum)
        XCTAssertEqual(model.minimumFloatingPaneSize, minimum)
        XCTAssertGreaterThan(minimum.width, PaneGeometry.minimum(fontSize: 28, backingScale: model.backingScale).width)
        XCTAssertFalse(window.isVisible); XCTAssertFalse(NSApp.isActive)
    }
}
