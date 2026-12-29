import AppKit
import SwiftUI
import XCTest
@testable import Fugue

final class ProgramIconStackTests: XCTestCase {
    override func setUp() {
        super.setUp(); _ = NSApplication.shared; _ = NSApp.setActivationPolicy(.prohibited)
    }
    override func tearDown() {
        let done = expectation(description: "Owned glyph fixture PTYs reaped")
        PTYShutdown.shared.whenFinished { done.fulfill() }; wait(for: [done], timeout: 5)
        super.tearDown()
    }
    func testFocusHistoryAndVisibleLimitMatchSettledInstalledStates() throws {
        struct Reference: Decodable {
            struct Sample: Decodable { let name: String; let programs: [String]; let focused: String; let visibleFrontToBack: [String] }
            let format: String
            let maximumVisible: Int
            let comfortableSlots, compactSlots: [CGFloat]
            let cases: [Sample]
        }
        let file = try XCTUnwrap(Bundle.module.url(forResource: "reference-program-icon-stack", withExtension: "json", subdirectory: "Fixtures"))
        let reference = try JSONDecoder().decode(Reference.self, from: Data(contentsOf: file))
        XCTAssertEqual(reference.format, "fugue-reference-program-icon-stack-v1"); XCTAssertEqual(reference.maximumVisible, 3)
        XCTAssertEqual(reference.cases.count, 39)
        for count in 1...3 {
            XCTAssertEqual(ProgramIconStackGeometry.slotWidth(count: count, prominent: true), reference.comfortableSlots[min(3, count)-1])
            XCTAssertEqual(ProgramIconStackGeometry.slotWidth(count: count, prominent: false), reference.compactSlots[min(3, count)-1])
            XCTAssertEqual(ProgramIconStackGeometry.layers(count: count, prominent: true).count, min(3, count))
        }
        let names = ["python3", "node", "claude", "codex", "zsh"], ids = Dictionary(uniqueKeysWithValues: names.map { ($0, UUID()) })
        var tab: WorkspaceTab?, previousSource = ""
        for sample in reference.cases {
            let source = String(sample.name.prefix(1))
            if source != previousSource { tab = nil; previousSource = source }
            if tab == nil { tab = WorkspaceTab(layout: .terminal(ids[names[0]]!), focused: ids[names[0]]!) }
            for name in sample.programs where !tab!.paneIDs.contains(ids[name]!) {
                tab!.layout = .split(UUID(), .columns, 0.5, tab!.layout, .terminal(ids[name]!))
            }
            tab!.focused = ids[sample.focused]!
            XCTAssertEqual(tab!.iconPaneIDs, sample.visibleFrontToBack.map { ids[$0]! }, sample.name)
        }
    }
    func testClosingAndCopyingTabsExcludeRemovedPanesWithoutSharingHistory() throws {
        let ids = (0..<5).map { _ in UUID() }
        var tab = WorkspaceTab(layout: .terminal(ids[0]), focused: ids[0])
        for id in ids.dropFirst() { tab.layout = .split(UUID(), .columns, 0.5, tab.layout, .terminal(id)); tab.focused = id }
        XCTAssertEqual(tab.iconPaneIDs, [ids[4], ids[3], ids[2]])
        var copy = tab; copy.focused = ids[0]
        XCTAssertEqual(tab.iconPaneIDs, [ids[4], ids[3], ids[2]])
        XCTAssertEqual(copy.iconPaneIDs, [ids[0], ids[4], ids[3]])
        copy = try XCTUnwrap(copy.removingPane(ids[4], autobalance: false))
        XCTAssertEqual(copy.iconPaneIDs, [ids[0], ids[3], ids[2]])
        XCTAssertFalse(copy.iconPaneIDs.contains(ids[4]))
        XCTAssertEqual(Set(copy.iconPaneIDs).count, copy.iconPaneIDs.count)
    }
    func testRearProgramChangeRepaintsWithoutParentReplacementOrFocusChange() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("fugue-icon-observation-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let shell = directory.appendingPathComponent("fixture-shell")
        try "#!/bin/sh\nHISTFILE=/dev/null; HISTSIZE=0; export HISTFILE HISTSIZE\nexec /bin/bash --noprofile --norc -i\n".write(to: shell, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: shell.path)
        var panes: [TerminalPane] = []
        defer { for pane in panes { pane.close() } }
        for _ in 0..<3 { panes.append(try TerminalPane(cwd: directory.path, shell: shell.path)) }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 60), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: ProgramIconStack(panes: panes, count: 3, dark: false, prominent: true)
            .frame(width: 100, height: 60).background(Color.white))
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        func bluePixels() throws -> Int {
            host.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.08))
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds)); host.cacheDisplay(in: host.bounds, to: rep)
            var count = 0
            for y in 0..<rep.pixelsHigh { for x in 0..<rep.pixelsWide {
                if let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB), c.blueComponent > c.redComponent + 0.12, c.blueComponent > c.greenComponent + 0.06 { count += 1 }
            } }
            return count
        }
        let before = try bluePixels()
        panes[1].send(Data("exec /usr/bin/python3 -c 'import time; time.sleep(10)'\r".utf8))
        let updated = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in ProgramIconCatalog.definition(for: panes[1].programName)?.id == "python" }, object: nil)
        wait(for: [updated], timeout: 4)
        XCTAssertGreaterThan(try bluePixels(), before + 10, "The rear tile's own observation must repaint its blue Python face")
        XCTAssertFalse(window.isVisible); XCTAssertFalse(NSApp.isActive)
    }

    func testShellIconThemeEnvironmentChangeRepaintsShellTileLive() throws {
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        defer { pane.close() }

        final class WrapperState: ObservableObject {
            @Published var shellIconTheme: ShellIconTheme = .standard
            @Published var theme: WorkspaceTheme
            init(theme: WorkspaceTheme) { self.theme = theme }
        }
        struct HostView: View {
            let pane: TerminalPane
            @ObservedObject var state: WrapperState
            var body: some View {
                ProgramIconStack(panes: [pane], count: 1, dark: true, prominent: true)
                    .frame(width: 48, height: 48)
                    .background(Color.black)
                    .environment(\.shellIconTheme, state.shellIconTheme)
                    .environment(\.workspaceTheme, state.theme)
            }
        }

        let redTheme = WorkspaceTheme(
            id: "custom-crimson",
            name: "Crimson Test",
            appearance: "dark",
            colors: [
                "accent_solid": 0xff2222,
                "accent_on_solid": 0xffffff,
                "background": 0x0d1117,
                "foreground": 0xe6edf3
            ],
            ansi: Array(repeating: 0, count: 16),
            paletteGenerate: false,
            paletteHarmonious: false,
            nativeRolesMeasured: false
        )
        let state = WrapperState(theme: redTheme)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 48, height: 48), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: HostView(pane: pane, state: state))
        window.contentView = host
        defer { window.contentView = nil; window.close() }

        func redPixels() throws -> Int {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            var count = 0
            for y in 0..<rep.pixelsHigh {
                for x in 0..<rep.pixelsWide {
                    if let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB),
                       c.redComponent > 0.7, c.greenComponent < 0.35, c.blueComponent < 0.35 {
                        count += 1
                    }
                }
            }
            return count
        }

        let standardRed = try redPixels()
        XCTAssertEqual(standardRed, 0, "Default shell tile should not be painted with theme accent")

        state.shellIconTheme = .themeAccent
        let accentRed = try redPixels()
        XCTAssertGreaterThan(accentRed, 40, "Switching shellIconTheme to .themeAccent must repaint the existing shell tile immediately")

        state.shellIconTheme = .standard
        XCTAssertEqual(try redPixels(), 0, "Switching back to .standard must immediately restore the default shell tile")
    }
}
