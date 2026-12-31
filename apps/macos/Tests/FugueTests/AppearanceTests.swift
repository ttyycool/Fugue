import AppKit
import CTerminal
import CryptoKit
import SwiftUI
import XCTest
@testable import Fugue
import FugueTestDefaults

final class AppearanceTests: XCTestCase {
    private var suites: [String] = []
    override func tearDown() {
        for suite in suites { UserDefaults.standard.removeTestSuite(named: suite) }
        suites.removeAll()
        super.tearDown()
    }
    private func preferences() throws -> UserDefaults {
        let suite = TestDefaults.name("fugue-appearance-test-" + UUID().uuidString)
        suites.append(suite)
        return try XCTUnwrap(TestDefaults.suite(suite))
    }

    func testAnimationPreferencePersistsAndRespectsSystemReduceMotion() throws {
        let defaults = try preferences()
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        XCTAssertEqual(model.animationStyle, .snappy, "Build 1853 defaults to Snappy")
        XCTAssertTrue(model.animationStyle.allowsMotion(reduceMotion: false))
        XCTAssertFalse(model.animationStyle.allowsMotion(reduceMotion: true))
        model.animationStyle = .natural
        let natural = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { natural.closeAll() }
        XCTAssertEqual(natural.animationStyle, .natural)
        model.animationStyle = .snappy
        let snappy = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { snappy.closeAll() }
        XCTAssertEqual(snappy.animationStyle, .snappy)
        XCTAssertTrue(snappy.animationStyle.allowsMotion(reduceMotion: false))
        XCTAssertFalse(snappy.animationStyle.allowsMotion(reduceMotion: true))
        XCTAssertNil(snappy.animationStyle.spring(reduceMotion: true))
        model.animationStyle = .off
        let reopened = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { reopened.closeAll() }
        XCTAssertEqual(reopened.animationStyle, .off)
        XCTAssertFalse(reopened.animationStyle.allowsMotion(reduceMotion: false))
        XCTAssertNil(reopened.animationStyle.spring())
        defaults.set("unknown-future-style", forKey: "animationStyle")
        let fallback = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { fallback.closeAll() }
        XCTAssertEqual(fallback.animationStyle, .snappy)
    }

    func testInstalledSpringStepResponsesMatchIndependentBinaryFixture() throws {
        struct Sample: Decodable { let time, progress: Double }
        struct Profile: Decodable {
            let mass, stiffness, damping: Double
            let analyticSamples: [Sample]
        }
        struct Fixture: Decodable { let profiles: [String: Profile] }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "reference-animation-profiles", withExtension: "json", subdirectory: "Fixtures"))
        let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
        XCTAssertEqual(WorkspaceAnimationStyle.allCases.map(\.label), ["Snappy", "Natural", "Off"])
        for (style, chrome, key) in [(WorkspaceAnimationStyle.snappy, false, "snappy"),
                                     (.snappy, true, "snappy"), (.natural, false, "naturalLayout"), (.natural, true, "naturalChrome")] {
            let profile = try XCTUnwrap(fixture.profiles[key]), spring = try XCTUnwrap(style.spring(chrome: chrome))
            XCTAssertEqual(spring.mass, profile.mass, accuracy: 1e-10)
            XCTAssertEqual(spring.stiffness, profile.stiffness, accuracy: 1e-10)
            XCTAssertEqual(spring.damping, profile.damping, accuracy: 1e-10)
            if !chrome {
                let layer=try XCTUnwrap(style.layerAnimation(keyPath:"opacity",from:1,to:0,reduceMotion:false))
                XCTAssertEqual(layer.mass,profile.mass,accuracy:1e-10)
                XCTAssertEqual(layer.stiffness,profile.stiffness,accuracy:1e-10)
                XCTAssertEqual(layer.damping,profile.damping,accuracy:1e-10)
            }
            for sample in profile.analyticSamples {
                XCTAssertEqual(spring.value(target: 1.0, time: sample.time), sample.progress, accuracy: 1e-7, "\(key) t=\(sample.time)")
            }
        }
        let snappy = try XCTUnwrap(WorkspaceAnimationStyle.snappy.spring())
        let natural = try XCTUnwrap(WorkspaceAnimationStyle.natural.spring())
        XCTAssertGreaterThan(snappy.value(target: 1.0, time: 0.1), natural.value(target: 1.0, time: 0.1))
        XCTAssertGreaterThan(natural.value(target: 1.0, time: 0.3), 1, "Natural has a small overshoot")
        XCTAssertLessThan(snappy.value(target: 1.0, time: 0.3), 1, "Snappy approaches without bouncing")
    }

    func testSelectedBaselineThemeBaseColorsReplaceCalibration() {
        let light = WorkspaceThemeRoles.defaults(dark: false)
        XCTAssertEqual(light.foreground, 0x40374f)
        XCTAssertEqual(light.background, 0xf7f4fb)
        XCTAssertEqual(light.cursor, 0x7a5bbf)
        XCTAssertEqual(light.selection, 0xe2d6f5)
        XCTAssertEqual(light.chrome, 0xf7f4fb)
        XCTAssertEqual(light.inactiveSurface, 0xf0edf4, "Measured native inactive pane surface differs from the CSS sidebar")
        XCTAssertEqual(light.border, 0xe8e5ed)
        XCTAssertEqual(light.selectionForeground, 0x40374f)
        XCTAssertEqual(light.surface, 0xf9f7fc)
        XCTAssertEqual(light.raisedSurface, 0xfaf8fd)
        XCTAssertEqual(light.selectedTabSurface, 0xfaf8fd)
        XCTAssertEqual(light.secondary, 0x6f677c)
        XCTAssertEqual(light.tertiary, 0x8b8597)
        XCTAssertEqual(light.accentSolid, 0x7a5bbf)
        XCTAssertEqual(light.accentOnSolid, 0xffffff)
        let dark = WorkspaceThemeRoles.defaults(dark: true)
        XCTAssertEqual(dark.foreground, 0xe6edf3)
        XCTAssertEqual(dark.background, 0x0d1117)
        XCTAssertEqual(dark.cursor, 0x2f81f7)
        XCTAssertEqual(dark.selection, 0xe6edf3)
        XCTAssertEqual(dark.chrome, 0x0c0e11)
        XCTAssertEqual(dark.windowSurface, 0x090d13, "Measured native Classic window differs from its CSS chrome role")
        XCTAssertEqual(dark.inactiveSurface, 0x090d13)
        XCTAssertEqual(dark.border, 0x2e3135)
        XCTAssertEqual(dark.selectionForeground, 0x0d1117)
        XCTAssertEqual(dark.surface, 0x0f1319)
        XCTAssertEqual(dark.raisedSurface, 0x1e2023)
        XCTAssertEqual(dark.selectedTabSurface, 0x2d3035, "Native tab measurement must not recolor generic raised surfaces")
        XCTAssertEqual(dark.secondary, 0x82878c)
        XCTAssertEqual(dark.tertiary, 0x666a6f)
        XCTAssertEqual(dark.accentSolid, 0x2f81f7)
        XCTAssertEqual(dark.accentOnSolid, 0x0d1117)
    }

    func testLavenderPostcardPaletteMatchesBaselineOSCReplies() throws {
        struct Sample: Decodable {
            let format: String
            let palette: [String]
            let foreground, background, cursor: String
        }
        let fixture = try XCTUnwrap(Bundle.module.url(forResource: "reference-lavender-postcard-colors", withExtension: "json", subdirectory: "Fixtures"))
        let sample = try JSONDecoder().decode(Sample.self, from: Data(contentsOf: fixture))
        XCTAssertEqual(sample.format, "fugue-terminal-color-probe-v1")
        XCTAssertEqual(sample.palette.count, 256)
        func rgb(_ color: String) throws -> UInt32 {
            XCTAssertTrue(color.hasPrefix("#") && color.count == 7)
            return try XCTUnwrap(UInt32(color.dropFirst(), radix: 16))
        }
        let expected = try sample.palette.map(rgb)
        let terminal = try XCTUnwrap(tc_terminal_new(256, 2))
        defer { tc_terminal_free(terminal) }
        let scene = (0..<256).map { "\u{1b}[38;5;\($0)mX" }.joined() + "\u{1b}[0m\r\nD"
        let bytes = Array(scene.utf8)
        tc_terminal_write(terminal, bytes, bytes.count)
        let values = NSMutableArray()
        var cursor = TCCursor()
        tc_terminal_render(terminal, Unmanaged.passUnretained(values).toOpaque(), { context, cell in
            guard let context, let cell else { return }
            let values = Unmanaged<NSMutableArray>.fromOpaque(context).takeUnretainedValue()
            if cell.pointee.row == 0 { values.add(NSNumber(value: cell.pointee.foreground)) }
            else if cell.pointee.row == 1 && cell.pointee.column == 0 {
                values.add(NSNumber(value: cell.pointee.foreground))
                values.add(NSNumber(value: cell.pointee.background))
            }
        }, &cursor)
        let actual = values.compactMap { ($0 as? NSNumber)?.uint32Value }
        XCTAssertEqual(actual.count, 258)
        guard actual.count == 258, expected.count == 256 else { return }
        for index in 0..<256 {
            XCTAssertEqual(actual[index], expected[index], "Reference app palette index \(index)")
        }
        XCTAssertEqual(actual[256], try rgb(sample.foreground))
        XCTAssertEqual(actual[257], try rgb(sample.background))
        XCTAssertTrue(cursor.has_color)
        XCTAssertEqual(cursor.color, try rgb(sample.cursor))
    }

    func testThemeChangesPreserveProgramOSCColorsAndResetToNewDefaults() throws {
        let terminal = try XCTUnwrap(tc_terminal_new(5, 2))
        defer { tc_terminal_free(terminal) }
        func colors() -> ([UInt32], TCCursor) {
            let values = NSMutableArray()
            var cursor = TCCursor()
            tc_terminal_render(terminal, Unmanaged.passUnretained(values).toOpaque(), { context, cell in
                guard let context, let cell, cell.pointee.row == 0, cell.pointee.column < 2 else { return }
                let values = Unmanaged<NSMutableArray>.fromOpaque(context).takeUnretainedValue()
                values.add(NSNumber(value: cell.pointee.foreground))
                values.add(NSNumber(value: cell.pointee.background))
            }, &cursor)
            return (values.compactMap { ($0 as? NSNumber)?.uint32Value }, cursor)
        }
        feed(terminal, "\u{1b}]10;#010203\u{7}\u{1b}]11;#040506\u{7}\u{1b}]12;#070809\u{7}\u{1b}]4;3;#112233\u{7}" +
             "\u{1b}[38;5;3mA\u{1b}[0mB")
        for dark in [true, false, true] {
            tc_terminal_theme(terminal, dark)
            let (cells, cursor) = colors()
            XCTAssertEqual(cells, [0x112233, 0x040506, 0x010203, 0x040506])
            XCTAssertEqual(cursor.color, 0x070809)
        }
        feed(terminal, "\u{1b}]110\u{7}\u{1b}]111\u{7}\u{1b}]112\u{7}\u{1b}]104;3\u{7}")
        let (cells, cursor) = colors()
        XCTAssertEqual(cells, [0xd29922, 0x0d1117, 0xe6edf3, 0x0d1117])
        XCTAssertEqual(cursor.color, 0x2f81f7)
    }

    func testSourceANSIAndGeneratedPaletteSurviveThemeOverrideReset() throws {
        let terminal = try XCTUnwrap(tc_terminal_new(256, 1))
        defer { tc_terminal_free(terminal) }
        func palette() -> [UInt32] {
            let values = NSMutableArray()
            var cursor = TCCursor()
            tc_terminal_render(terminal, Unmanaged.passUnretained(values).toOpaque(), { context, cell in
                guard let context, let cell, cell.pointee.row == 0 else { return }
                Unmanaged<NSMutableArray>.fromOpaque(context).takeUnretainedValue()
                    .add(NSNumber(value: cell.pointee.foreground))
            }, &cursor)
            return values.compactMap { ($0 as? NSNumber)?.uint32Value }
        }
        feed(terminal, (0..<256).map { "\u{1b}[38;5;\($0)mX" }.joined())
        var generated: [[UInt32]] = []
        for dark in [false, true] {
            tc_terminal_theme(terminal, dark)
            let colors = palette()
            XCTAssertEqual(colors.count, 256)
            let ansi = Data(colors.prefix(16).flatMap { [UInt8(($0 >> 16) & 255), UInt8(($0 >> 8) & 255), UInt8($0 & 255)] })
            XCTAssertEqual(SHA256.hash(data: ansi).map { String(format: "%02x", $0) }.joined(), dark ?
                "518462b72cae96cbedc60193d80c6a3e4ce992f76fae469db1615494b0a7123e" :
                "e02212ffba9b9ba1227a355d1542340766481bba9d26c810494bab352b210b82")
            guard colors.count == 256 else { return }
            // Harmonious generation keeps light background-to-foreground orientation.
            for (index, expected) in [(16, tc_vt_theme_colors(dark).background), (231, tc_vt_theme_colors(dark).foreground)] {
                for shift in [0, 8, 16] {
                    XCTAssertEqual(Double((colors[index] >> shift) & 255), Double((expected >> shift) & 255), accuracy: 1)
                }
            }
            XCTAssertGreaterThan(Set(colors[16...]).count, 200)
            generated.append(colors)
        }
        feed(terminal, "\u{1b}]4;100;#123456\u{7}")
        tc_terminal_theme(terminal, false)
        XCTAssertEqual(palette()[100], 0x123456)
        feed(terminal, "\u{1b}]104;100\u{7}")
        XCTAssertEqual(palette(), generated[0])
        tc_terminal_theme(terminal, true)
        XCTAssertEqual(palette(), generated[1])
    }

    func testAutoAndManualSchemesResolveWithoutFeedback() throws {
        _ = NSApplication.shared
        let previous = NSApp.appearance
        NSApp.appearance = NSAppearance(named: .aqua)
        defer { NSApp.appearance = previous }
        let model = WorkspaceModel(cwd: "/tmp", defaults: try preferences())
        defer { model.closeAll() }
        XCTAssertEqual(model.colorScheme, .auto)
        model.updateSystemAppearance(dark: true)
        XCTAssertTrue(model.dark)
        model.colorScheme = .light
        XCTAssertFalse(model.dark)
        model.updateSystemAppearance(dark: false)
        model.colorScheme = .dark
        XCTAssertTrue(model.dark)
        model.colorScheme = .auto
        XCTAssertFalse(model.dark, "Auto must read the OS scheme, not the previous manual value")
        model.updateSystemAppearance(dark: true)
        XCTAssertTrue(model.dark)
    }

    func testReturningToAutoImmediatelyReadsSystemChangedDuringManualMode() throws {
        _ = NSApplication.shared
        let previous = NSApp.appearance
        NSApp.appearance = NSAppearance(named: .aqua)
        defer { NSApp.appearance = previous }
        let model = WorkspaceModel(cwd: "/tmp", defaults: try preferences())
        defer { model.closeAll() }
        model.colorScheme = .light
        XCTAssertFalse(model.systemDark)
        // A forced window appearance need not deliver a view appearance change here.
        NSApp.appearance = NSAppearance(named: .darkAqua)
        model.colorScheme = .auto
        XCTAssertTrue(model.dark)
        XCTAssertTrue(model.systemDark)
        model.colorScheme = .dark
        NSApp.appearance = NSAppearance(named: .aqua)
        model.colorScheme = .auto
        XCTAssertFalse(model.dark)
        XCTAssertFalse(model.systemDark)
    }

    func testPreferencesPersistAndMigrateLegacyManualScheme() throws {
        let defaults = try preferences()
        defaults.set(true, forKey: "dark")
        let first = WorkspaceModel(cwd: "/tmp", defaults: defaults)
        defer { first.closeAll() }
        XCTAssertEqual(first.colorScheme, .dark)
        XCTAssertEqual(first.fontSize, 12)
        XCTAssertEqual(TerminalMetrics(fontSize: 12).font.fontName, "Menlo-Regular")
        first.colorScheme = .auto
        first.fontSize = 16
        first.inactivePaneFade = .surface
        first.fadeInactiveWindows = false
        let second = WorkspaceModel(cwd: "/tmp", defaults: defaults)
        defer { second.closeAll() }
        XCTAssertEqual(second.colorScheme, .auto)
        XCTAssertEqual(second.fontSize, 16)
        XCTAssertEqual(second.inactivePaneFade, .surface)
        XCTAssertFalse(second.fadeInactiveWindows)
    }

    func testMalformedPreferencesUseValidDefaults() throws {
        let defaults = try preferences()
        defaults.set("unrecognized", forKey: "colorScheme")
        defaults.set("unrecognized", forKey: "inactivePaneFade")
        for size in [-1.0, 7.0, 65.0, 99.0, Double.infinity, Double.nan] { // Build 1853 accepts 8–64 pt
            defaults.set(size, forKey: "fontSize")
            let model = WorkspaceModel(cwd: "/tmp", defaults: defaults)
            XCTAssertEqual(model.fontSize, 12)
            XCTAssertEqual(model.colorScheme, .auto)
            XCTAssertEqual(model.inactivePaneFade, .surfaceAndContent)
            XCTAssertTrue(model.fadeInactiveWindows)
            model.closeAll()
        }
    }

    func testPaneFadePolicyAndActionAdmission() {
        for fade in InactivePaneFade.allCases {
            let active = PanePresentation(focused: true, windowActive: true, fade: fade, fadeInactiveWindows: true)
            XCTAssertFalse(active.faded)
            XCTAssertEqual(active.contentOpacity, 1)
            XCTAssertTrue(active.showsActions)
            let inactive = PanePresentation(focused: false, windowActive: true, fade: fade, fadeInactiveWindows: true)
            XCTAssertEqual(inactive.faded, fade.fadesSurface)
            XCTAssertEqual(inactive.contentOpacity, fade.fadesContent ? 0.6 : 1)
            XCTAssertFalse(inactive.showsActions)
            let backgroundWindow = PanePresentation(focused: true, windowActive: false, fade: fade, fadeInactiveWindows: true)
            XCTAssertEqual(backgroundWindow.faded, fade.fadesSurface)
            let noWindowFade = PanePresentation(focused: true, windowActive: false, fade: fade, fadeInactiveWindows: false)
            XCTAssertFalse(noWindowFade.faded)
            XCTAssertEqual(noWindowFade.contentOpacity, 1)
        }
    }

    func testSharedThemeDefaultsReachVTWithoutChangingTranscript() throws {
        let terminal = try XCTUnwrap(tc_terminal_new(10, 5))
        defer { tc_terminal_free(terminal) }
        let scene = Array("A".utf8)
        tc_terminal_write(terminal, scene, scene.count)
        func capture() -> String {
            var length = 0
            guard let bytes = tc_terminal_capture(terminal, &length) else { return "" }
            defer { tc_buffer_free(bytes, length) }
            return String(decoding: UnsafeBufferPointer(start: UnsafeRawPointer(bytes).assumingMemoryBound(to: UInt8.self),
                                                        count: length), as: UTF8.self)
        }
        let transcript = capture()
        XCTAssertTrue(transcript.contains("A"))
        for dark in [false, true, false] {
            tc_terminal_theme(terminal, dark)
            let colors = tc_vt_theme_colors(dark)
            let values = NSMutableArray()
            var cursor = TCCursor()
            tc_terminal_render(terminal, Unmanaged.passUnretained(values).toOpaque(), { context, cell in
                guard let context, let cell, cell.pointee.row == 0, cell.pointee.column == 0 else { return }
                let values = Unmanaged<NSMutableArray>.fromOpaque(context).takeUnretainedValue()
                values.add(NSNumber(value: cell.pointee.foreground))
                values.add(NSNumber(value: cell.pointee.background))
            }, &cursor)
            XCTAssertEqual(values, [NSNumber(value: colors.foreground), NSNumber(value: colors.background)])
            XCTAssertEqual(cursor.color, colors.cursor)
            XCTAssertTrue(cursor.has_color)
            XCTAssertEqual(capture(), transcript)
        }
    }

    func testNativeProbeUsesApplicationAppearanceInsteadOfManualViewOverride() throws {
        _ = NSApplication.shared
        let previous = NSApp.appearance
        defer { NSApp.appearance = previous }
        let model = WorkspaceModel(cwd: "/tmp", defaults: try preferences())
        defer { model.closeAll() }
        let probe = WorkspaceAppearanceView(model: model)
        probe.appearance = NSAppearance(named: .aqua)
        NSApp.appearance = NSAppearance(named: .darkAqua)
        probe.refresh()
        XCTAssertTrue(model.systemDark)
        XCTAssertTrue(model.dark)
        model.colorScheme = .light
        probe.refresh()
        XCTAssertFalse(model.dark)
        XCTAssertTrue(model.systemDark)
        NSApp.appearance = NSAppearance(named: .aqua)
        probe.refresh()
        model.colorScheme = .auto
        XCTAssertFalse(model.dark)
    }

    func testNativeAppearanceProbeReleasesObserversWhenDetached() throws {
        let model = WorkspaceModel(cwd: "/tmp", defaults: try preferences())
        defer { model.closeAll() }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        weak var released: WorkspaceAppearanceView?
        autoreleasepool {
            let probe = WorkspaceAppearanceView(model: model)
            released = probe
            window.contentView = probe
            probe.refresh()
            XCTAssertEqual(model.windowActive, window.isKeyWindow && NSApplication.shared.isActive)
            window.contentView = nil
        }
        let lifetime = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in released == nil }, object: nil)
        wait(for: [lifetime], timeout: 2)
    }

    func testAppearanceProbeRebindsToActiveSessionAfterSessionSwitch() throws {
        _ = NSApplication.shared
        let previousAppearance = NSApp.appearance
        NSApp.appearance = NSAppearance(named: .aqua)
        defer { NSApp.appearance = previousAppearance }

        let defaults = try preferences()
        let store = WorkspaceSessionStore()
        let sessionA = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false, sessionStore: store)
        let sessionB = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false, sessionStore: store)
        let window = WorkspaceWindow(model: sessionA)
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.close(); sessionA.closeAll(); sessionB.closeAll() }

        func findProbe(in view: NSView?) -> WorkspaceAppearanceView? {
            guard let view else { return nil }
            if let probe = view as? WorkspaceAppearanceView { return probe }
            for child in view.subviews {
                if let found = findProbe(in: child) { return found }
            }
            return nil
        }

        window.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        let probe = try XCTUnwrap(findProbe(in: window.contentView))
        XCTAssertTrue(probe.model === sessionA)

        sessionA.updateWindowActivity(active: true)
        window.setActiveSession(sessionB)
        window.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertTrue(probe.model === sessionB, "updateNSView must rebind WorkspaceAppearanceView to the newly active session")

        // Simulate window losing focus and OS appearance flipping while sessionB is active.
        sessionB.updateWindowActivity(active: true)
        NSApp.appearance = NSAppearance(named: .darkAqua)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertFalse(sessionB.windowActive, "resign-key must deactivate the switched-to session so WorkingDots animations pause")
        XCTAssertTrue(sessionB.systemDark, "system appearance changes must reach the switched-to session")
        XCTAssertFalse(sessionA.systemDark, "the detached previous session must no longer be updated by the probe")
    }

    func testScalarWorkspacePreferencesSynchronizeLiveAcrossWindows() throws {
        let defaults = try preferences()
        let first = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        let second = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { first.closeAll(); second.closeAll() }

        first.fontSize = 16
        first.colorScheme = .dark
        first.inactivePaneFade = .none
        first.fadeInactiveWindows = false
        first.animationStyle = .natural
        first.paneStyle = .compact
        first.showsPaneHeaders = false
        first.tabStyle = .left
        first.improveTextContrast = false
        first.autobalanceSplits = false

        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertEqual(second.fontSize, 16)
        XCTAssertEqual(second.colorScheme, .dark)
        XCTAssertEqual(second.inactivePaneFade, .none)
        XCTAssertFalse(second.fadeInactiveWindows)
        XCTAssertEqual(second.animationStyle, .natural)
        XCTAssertEqual(second.paneStyle, .compact)
        XCTAssertFalse(second.showsPaneHeaders)
        XCTAssertEqual(second.tabStyle, .left)
        XCTAssertFalse(second.improveTextContrast)
        XCTAssertFalse(second.autobalanceSplits)

        // Per-window sidebar visibility stays independent across windows.
        let initialSecondSidebar = second.sidebarVisible
        first.sidebarVisible = !initialSecondSidebar
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(second.sidebarVisible, initialSecondSidebar)
    }
}
