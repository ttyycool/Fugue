import AppKit
import SwiftUI
import XCTest
@testable import Fugue
import FugueTestDefaults

final class TabIconPreferencesTests: XCTestCase {
    override func setUp() { super.setUp(); _ = NSApplication.shared; NSApp.setActivationPolicy(.prohibited) }
    override func tearDown() {
        let done = expectation(description: "Owned icon PTYs reaped")
        PTYShutdown.shared.whenFinished { done.fulfill() }; wait(for: [done], timeout: 5)
        super.tearDown()
    }
    func testInstalledBoundsLabelsAndMeasuredCaptionAdvance() throws {
        struct Reference: Decodable { let defaults: TabIconPreferences; let minimumIcons, maximumIcons: Int; let colorLabels: [String]; let comfortableCaptionAdvancePoints: [String: CGFloat] }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "reference-tab-icon-options-1696", withExtension: "json", subdirectory: "Fixtures"))
        let ref = try JSONDecoder().decode(Reference.self, from: Data(contentsOf: url))
        XCTAssertEqual(ref.defaults, .standard); XCTAssertEqual(ref.minimumIcons, 0); XCTAssertEqual(ref.maximumIcons, 5)
        XCTAssertEqual(TabIconColorMode.allCases.map(\.label), ref.colorLabels)
        for (key, advance) in ref.comfortableCaptionAdvancePoints {
            let count = try XCTUnwrap(Int(key))
            XCTAssertEqual(ProgramIconStackGeometry.slotWidth(count: count, prominent: true) + ProgramIconStackGeometry.captionSpacing(count: count, prominent: true), advance)
        }
        let ids = (0..<5).map { _ in UUID() }
        var tab = WorkspaceTab(layout: .terminal(ids[0]), focused: ids[0])
        for id in ids.dropFirst() { tab.layout = .split(UUID(), .columns, 0.5, tab.layout, .terminal(id)); tab.focused = id }
        for count in 0...5 { XCTAssertEqual(tab.iconPaneIDs(limit: count), Array(ids.reversed().prefix(count))) }
        XCTAssertEqual(tab.iconPaneIDs, Array(ids.reversed().prefix(3)), "Default source history remains capped at three")
        XCTAssertEqual(tab.iconPaneIDs(limit: 5).count, 5, "Hiding icons must retain focus history")
    }
    /// A server-hosted tab stacks its icons by the server's focus order (every client's focus,
    /// `recent_focus`), as the Web Shell does: a pane another client focused leads although this
    /// app's focus is elsewhere, and a focus here leads at once, as the server will put it.
    func testServerHostedTabsStackByTheServersFocusOrder() {
        let ids = (0..<4).map { _ in UUID() }
        var tab = WorkspaceTab(layout: .terminal(ids[0]), focused: ids[0])
        for id in ids.dropFirst() { tab.layout = .split(UUID(), .columns, 0.5, tab.layout, .terminal(id)); tab.focused = id }
        XCTAssertEqual(tab.iconPaneIDs, [ids[3], ids[2], ids[1]], "a local tab keeps the app's own order")
        // The server's order: ids[1] focused last (in a page), then ids[3], then ids[0]; the app's
        // own focus (ids[3]) does not jump ahead of it.
        tab.serverFocusOrder = [ids[1], ids[3], ids[0]]
        XCTAssertEqual(tab.iconPaneIDs, [ids[1], ids[3], ids[0]])
        XCTAssertEqual(tab.iconPaneIDs(limit: 5), [ids[1], ids[3], ids[0], ids[2]], "panes never focused follow in place")
        // A page focuses ids[2] (`window.focus_noted`).
        tab.noteServerFocus(ids[2])
        XCTAssertEqual(tab.iconPaneIDs, [ids[2], ids[1], ids[3]])
        // The app focuses ids[0]: first at once, as the server puts the pane it is told about.
        tab.focused = ids[0]
        XCTAssertEqual(tab.iconPaneIDs, [ids[0], ids[2], ids[1]])
        XCTAssertEqual(tab.serverFocusOrder, [ids[0], ids[2], ids[1], ids[3]])
        // A pane the order does not name yet (just split) comes after the app's focused pane.
        tab.serverFocusOrder = [ids[1]]
        XCTAssertEqual(tab.iconPaneIDs, [ids[1], ids[0], ids[2]])
    }
    func testPersistenceSharedModelsAndInvalidBoundsWithoutCreatingTerminals() throws {
        let name = TestDefaults.name("fugue-icons-" + UUID().uuidString), defaults = try XCTUnwrap(TestDefaults.suite(name))
        defer { defaults.removeTestSuite(named: name) }
        let a = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        let b = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { a.closeAll(); b.closeAll() }
        a.tabIcons.maximumIcons = 0; a.tabIcons.colorMode = .never
        RunLoop.main.run(until: Date().addingTimeInterval(0.04))
        XCTAssertEqual(b.tabIcons, a.tabIcons); XCTAssertEqual(TabIconPreferences.load(defaults), a.tabIcons)
        let saved = defaults.data(forKey: "tabIcons")
        a.tabIcons.maximumIcons = 6; XCTAssertEqual(defaults.data(forKey: "tabIcons"), saved)
        a.closeAll(); a.tabIcons.maximumIcons = 5; XCTAssertEqual(defaults.data(forKey: "tabIcons"), saved)
        XCTAssertTrue(a.panes.isEmpty); XCTAssertTrue(b.panes.isEmpty)
        for invalid in [#"{"format":"fugue-tab-icons-v1","maximumIcons":-1,"colorMode":"always"}"#, #"{"format":"fugue-tab-icons-v1","maximumIcons":5,"colorMode":"unknown"}"#] {
            defaults.set(Data(invalid.utf8), forKey: "tabIcons"); XCTAssertEqual(TabIconPreferences.load(defaults), .standard)
        }
    }
    func testNativeStackPaintHonorsHiddenFiveAndConditionalColorsWithoutReplacingPanes() throws {
        let command = TerminalLaunchCommand(arguments: ["/usr/bin/python3", "-c", "import time;time.sleep(20)"])
        var panes: [TerminalPane] = []
        defer { for pane in panes { pane.close() } }
        for _ in 0..<5 { panes.append(try TerminalPane(cwd: "/tmp", launchCommand: command)) }
        let engines = panes.map(\.engine)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 60), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: AnyView(Color.white.frame(width: 100, height: 60))); window.contentView = host
        defer { window.contentView = nil; window.close() }
        func coloredPixels(_ maximum: Int, _ mode: TabIconColorMode, selected: Bool = true) throws -> Int {
            var prefs = TabIconPreferences.standard; prefs.maximumIcons = maximum; prefs.colorMode = mode
            host.rootView = AnyView(ProgramIconStack(panes: panes, count: 5, dark: false, prominent: true, preferences: prefs, selectedTab: selected).frame(width: 100, height: 60).background(Color.white))
            host.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.06))
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds)); host.cacheDisplay(in: host.bounds, to: bitmap)
            var colored = 0, covered = 0
            for y in 0..<bitmap.pixelsHigh { for x in 0..<bitmap.pixelsWide {
                if let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), max(c.redComponent, c.greenComponent, c.blueComponent)-min(c.redComponent, c.greenComponent, c.blueComponent)>0.08 { colored += 1 }
                if let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), min(c.redComponent,c.greenComponent,c.blueComponent)<0.8 { covered += 1 }
            } }
            if maximum > 0 { XCTAssertGreaterThan(covered, 100, "Monochrome tiles must remain visible, including their alpha and shading") }
            return colored
        }
        let three = try coloredPixels(3, .always), five = try coloredPixels(5, .always)
        XCTAssertGreaterThan(five, three + 20)
        XCTAssertEqual(try coloredPixels(0, .always), 0)
        XCTAssertEqual(try coloredPixels(5, .never), 0)
        XCTAssertEqual(try coloredPixels(5, .activeTabs, selected: false), 0)
        XCTAssertEqual(try coloredPixels(5, .activePanes, selected: false), 0)
        let front = try coloredPixels(5, .activePanes)
        XCTAssertGreaterThan(front, 20); XCTAssertLessThan(front, five - 20)
        XCTAssertEqual(try coloredPixels(5, .activeTabs), five)
        let image = try XCTUnwrap(ProgramIconCatalog.tile(for: "python", side: 24, dark: false, colored: false))
        let alpha = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 96, pixelsHigh: 96, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: alpha)
        image.draw(in: NSRect(x: 0, y: 0, width: 96, height: 96), from: .zero, operation: .copy, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        XCTAssertLessThan(try XCTUnwrap(alpha.colorAt(x: 0, y: 0)).alphaComponent, 0.01)
        XCTAssertGreaterThan(try XCTUnwrap(alpha.colorAt(x: 48, y: 48)).alphaComponent, 0.99)
        XCTAssertEqual(panes.map(\.engine), engines); XCTAssertFalse(window.isVisible); XCTAssertFalse(NSApp.isActive)
    }
}
