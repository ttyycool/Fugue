import AppKit
import CTerminal
import FugueCodingAgents
import SwiftUI
import XCTest
@testable import Fugue
import FugueTestDefaults

final class RenderingTests: XCTestCase {
    func testNativeClassicChromeUsesReferenceLayering() throws {
        _ = NSApplication.shared
        struct Colors: Decodable {
            let windowSurface, paneHeader, terminalBackground: String
            let inactivePaneSurface: String?
        }
        struct Reference: Decodable { let themes: [String: Colors] }
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let reference = try JSONDecoder().decode(Reference.self, from: Data(contentsOf:
            repo.appendingPathComponent("scripts/data/reference-native-chrome-colors.json")))
        let expected = try XCTUnwrap(reference.themes["lavender-postcard"])
        let inactiveSurface = try XCTUnwrap(expected.inactivePaneSurface)
        let suite = TestDefaults.name("fugue-native-colors-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { UserDefaults.standard.removeTestSuite(named: suite) }
        let previousShell = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
        defer { if let previousShell { setenv("SHELL", previousShell, 1) } else { unsetenv("SHELL") } }
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults)
        model.colorScheme = .light
        model.inactivePaneFade = .none
        model.fadeInactiveWindows = false
        let pane = try XCTUnwrap(model.focusedPane)
        pane.close()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: WorkspaceView(model: model))
        host.sizingOptions = []
        window.contentView = host; model.window = window
        defer { model.closeAll(); window.close() }
        // An owned, noninteractive renderer fixture; no global activation/input.
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        host.layoutSubtreeIfNeeded()
        let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: image)
        func sample(_ x: CGFloat, _ y: CGFloat, _ hex: String) throws {
            let value = try XCTUnwrap(UInt32(hex.dropFirst(), radix: 16))
            let color = try XCTUnwrap(image.colorAt(
                x: Int(x * CGFloat(image.pixelsWide) / host.bounds.width),
                y: Int(y * CGFloat(image.pixelsHigh) / host.bounds.height)))
            XCTAssertEqual(color.redComponent, CGFloat(value >> 16) / 255, accuracy: 0.006)
            XCTAssertEqual(color.greenComponent, CGFloat((value >> 8) & 255) / 255, accuracy: 0.006)
            XCTAssertEqual(color.blueComponent, CGFloat(value & 255) / 255, accuracy: 0.006)
        }
        try sample(640, 23, expected.windowSurface)
        try sample(4, 300, expected.windowSurface)
        try sample(640, 64, expected.paneHeader)
        try sample(640, 200, expected.terminalBackground)
        model.inactivePaneFade = .surface
        model.fadeInactiveWindows = true
        model.updateWindowActivity(active: false)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        host.layoutSubtreeIfNeeded()
        host.cacheDisplay(in: host.bounds, to: image)
        try sample(640, 64, inactiveSurface)
        try sample(640, 200, inactiveSurface)
        try XCTUnwrap(image.representation(using: .png, properties: [:]))
            .write(to: repo.appendingPathComponent(".build/native-classic-chrome.png"))
    }
    func testProgramCellBackgroundsExtendEdgesAndPublishOnlyTheCompletedFrame() throws {
        _ = NSApplication.shared
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        pane.close()
        let view = TerminalView(pane: pane)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }
        func flushHeader() {
            let done = expectation(description: "Deferred header publication")
            DispatchQueue.main.async { done.fulfill() }
            wait(for: [done], timeout: 1)
        }
        func sample(_ image: NSBitmapImageRep, _ point: NSPoint, _ expected: UInt32) throws {
            let color = try XCTUnwrap(image.colorAt(
                x: Int(point.x * CGFloat(image.pixelsWide) / view.bounds.width),
                y: Int(point.y * CGFloat(image.pixelsHigh) / view.bounds.height)))
            XCTAssertEqual(color.redComponent, CGFloat(expected >> 16) / 255, accuracy: 0.015)
            XCTAssertEqual(color.greenComponent, CGFloat((expected >> 8) & 255) / 255, accuracy: 0.015)
            XCTAssertEqual(color.blueComponent, CGFloat(expected & 255) / 255, accuracy: 0.015)
        }
        // Fixed geometry leaves fractional padding beyond the final row/column.
        tc_terminal_resize(pane.engine, 30, 8)
        feed(pane, "\u{1b}[?1049h\u{1b}[?25l\u{1b}[48;2;18;52;86m\u{1b}[2J" +
             "\u{1b}[1;1H\u{1b}[48;2;101;67;33m\u{1b}[2K\u{1b}[8;1H\u{1b}[2K")
        var image = try bitmap(view)
        try sample(image, NSPoint(x: 1, y: 1), 0x654321)
        try sample(image, NSPoint(x: 1, y: view.cellRect(0, 3).midY), 0x123456)
        try sample(image, NSPoint(x: view.bounds.maxX - 1, y: view.cellRect(0, 3).midY), 0x123456)
        try sample(image, NSPoint(x: 1, y: view.bounds.maxY - 1), 0x654321)
        XCTAssertNil(pane.programBackground, "Drawing cannot publish SwiftUI state synchronously")
        flushHeader()
        XCTAssertEqual(pane.programBackground, 0x123456, "Header follows the body, not a status/first row or current pen")
        XCTAssertTrue(TerminalTheme.headerDark(background: 0x123456))
        XCTAssertFalse(TerminalTheme.headerDark(background: 0xf7f4fb))
        feed(pane, "\u{1b}[?2026h\u{1b}[48;2;101;67;33m\u{1b}[2J")
        image = try bitmap(view)
        try sample(image, NSPoint(x: 1, y: view.cellRect(0, 3).midY), 0x123456)
        flushHeader()
        XCTAssertEqual(pane.programBackground, 0x123456)
        feed(pane, "\u{1b}[?2026l")
        _ = try bitmap(view)
        flushHeader()
        XCTAssertEqual(pane.programBackground, 0x654321)
        feed(pane, "\u{1b}[0m\u{1b}[?1049l")
        _ = try bitmap(view)
        flushHeader()
        XCTAssertNil(pane.programBackground, "Exiting the program restores semantic chrome")
    }

    /// A coding agent's diff in the primary screen highlights most rows (added lines in green); the
    /// header keeps the default instead of turning green. OSC 11 still recolors it.
    func testInlineHighlightedRowsDoNotRecolorTheHeader() throws {
        _ = NSApplication.shared
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        pane.close()
        let view = TerminalView(pane: pane)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }
        func flushHeader() {
            let done = expectation(description: "Deferred header publication")
            DispatchQueue.main.async { done.fulfill() }
            wait(for: [done], timeout: 1)
        }
        tc_terminal_resize(pane.engine, 30, 8)
        // Claude Code's layout: output, a diff whose added rows fill most of the screen, then its
        // default-background composer and footer at the bottom.
        var diff = "\u{1b}[H\u{1b}[2J  ==> Auto-updating\r\n"
        for row in 1...5 { diff += "\u{1b}[48;2;220;250;224m\u{1b}[2K \(row) +import json\u{1b}[0m\r\n" }
        diff += "> \r\n  ? for shortcuts"
        feed(pane, diff)
        _ = try bitmap(view)
        flushHeader()
        XCTAssertNil(pane.programBackground, "Highlighted inline rows are not the program's surface")

        // A program that clears the primary screen to its own colour still owns the surface.
        feed(pane, "\u{1b}[48;2;18;52;86m\u{1b}[2J\u{1b}[H")
        _ = try bitmap(view)
        flushHeader()
        XCTAssertEqual(pane.programBackground, 0x123456)
        feed(pane, "\u{1b}[0m\u{1b}[2J")
        _ = try bitmap(view)
        flushHeader()
        XCTAssertNil(pane.programBackground)

        feed(pane, "\u{1b}]11;rgb:12/34/56\u{1b}\\")
        _ = try bitmap(view)
        flushHeader()
        XCTAssertEqual(pane.programBackground, 0x123456, "A program-set default background still recolors the header")
    }

    /// Full-screen coding agents (Claude Code's alternate-screen TUI) and pagers (`git diff | less -R`)
    /// leave context, composer, or prompt rows on the terminal's default background. A large diff block
    /// filling most of the viewport must not hijack `programBackground`, while a true full-screen themed
    /// app whose top and bottom rows use explicit program colours still recolors the header.
    func testAlternateScreenDiffHighlightsDoNotRecolorHeader() throws {
        _ = NSApplication.shared
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        pane.close()
        let view = TerminalView(pane: pane)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }
        func flushHeader() {
            let done = expectation(description: "Deferred header publication")
            DispatchQueue.main.async { done.fulfill() }
            wait(for: [done], timeout: 1)
        }
        tc_terminal_resize(pane.engine, 30, 8)
        // Alternate screen: top context line + 5 green diff rows (>50% of screen) + default composer & footer.
        var diff = "\u{1b}[?1049h\u{1b}[?25l\u{1b}[H\u{1b}[2J  464 return result;\r\n"
        for row in 1...5 { diff += "\u{1b}[48;2;220;255;219m\u{1b}[2K \(466 + row) + const x = \(row);\u{1b}[0m\r\n" }
        diff += "> \r\n  bypass permissions on"
        feed(pane, diff)
        _ = try bitmap(view)
        flushHeader()
        XCTAssertNil(pane.programBackground, "Alternate-screen diff with default-background chrome must not hijack programBackground")

        // Even with a colored bottom status bar, default-background top context still prevents hijacking.
        var coloredFooterDiff = "\u{1b}[H\u{1b}[2J  464 return result;\r\n"
        for row in 1...6 { coloredFooterDiff += "\u{1b}[48;2;220;255;219m\u{1b}[2K \(466 + row) + const x = \(row);\u{1b}[0m\r\n" }
        coloredFooterDiff += "\u{1b}[48;2;40;44;52m\u{1b}[2K NORMAL  file.ts \u{1b}[0m"
        feed(pane, coloredFooterDiff)
        _ = try bitmap(view)
        flushHeader()
        XCTAssertNil(pane.programBackground, "Default-background top row must not get paired with a diff-green header")

        // A true full-screen themed TUI (explicit top/bottom bars + body) still owns programBackground.
        feed(pane, "\u{1b}[48;2;18;52;86m\u{1b}[2J\u{1b}[1;1H\u{1b}[48;2;101;67;33m\u{1b}[2K\u{1b}[8;1H\u{1b}[2K")
        _ = try bitmap(view)
        flushHeader()
        XCTAssertEqual(pane.programBackground, 0x123456)
    }

    /// When a window moves to the background (`fadeInactiveWindows = true`), both normal
    /// alternate-screen diffs (where `programBackground` stays `nil`) and frames that genuinely
    /// carry a non-nil `programBackground` (e.g. a diff covering top and bottom edges with a
    /// default-background context row in the middle) must keep default-background cells on the
    /// theme/inactive surface instead of letting `programBackground` flood non-diff rows.
    func testBackgroundWindowPreservesDefaultAndDiffCellColorsEvenWithProgramBackground() throws {
        _ = NSApplication.shared
        let suite = TestDefaults.name("fugue-bg-diff-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { UserDefaults.standard.removeTestSuite(named: suite) }
        let previousShell = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
        defer { if let previousShell { setenv("SHELL", previousShell, 1) } else { unsetenv("SHELL") } }

        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults)
        model.colorScheme = .light
        model.inactivePaneFade = .surfaceAndContent
        model.fadeInactiveWindows = true
        let pane = try XCTUnwrap(model.focusedPane)
        pane.close()

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: WorkspaceView(model: model))
        host.sizingOptions = []
        window.contentView = host
        model.window = window
        defer { model.closeAll(); window.close() }

        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        host.layoutSubtreeIfNeeded()
        let view = try XCTUnwrap(pane.view)
        let rows = max(8, Int((view.bounds.height - view.renderTopInset - view.renderBottomInset) / view.renderCellHeight))

        func renderAndSampleCell(col: Int, row: Int) throws -> (image: NSBitmapImageRep, color: NSColor) {
            host.layoutSubtreeIfNeeded()
            let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: image)
            let rectInView = view.cellRect(col, row)
            let pointInHost = view.convert(NSPoint(x: rectInView.midX, y: rectInView.midY), to: host)
            let x = Int(pointInHost.x * CGFloat(image.pixelsWide) / host.bounds.width)
            let y = host.isFlipped
                ? Int(pointInHost.y * CGFloat(image.pixelsHigh) / host.bounds.height)
                : image.pixelsHigh - 1 - Int(pointInHost.y * CGFloat(image.pixelsHigh) / host.bounds.height)
            return (image, try XCTUnwrap(image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)))
        }

        model.updateWindowActivity(active: false)
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))

        // Scenario A: Claude Code style alternate-screen diff (>50% green rows, default top & bottom).
        var claudeDiff = "\u{1b}[?1049h\u{1b}[?25l\u{1b}[0m\u{1b}[2J\u{1b}[H  context top\r\n"
        for row in 1..<(rows - 2) {
            claudeDiff += "\u{1b}[48;2;220;255;219m\u{1b}[2K + added diff line \(row)\u{1b}[0m\r\n"
        }
        claudeDiff += "> composer\r\n  bypass permissions on"
        feed(pane, claudeDiff)
        _ = try renderAndSampleCell(col: 25, row: 0)
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        XCTAssertNil(pane.programBackground, "Alternate-screen diff with default chrome must keep programBackground nil")
        let (_, claudeDefaultBg) = try renderAndSampleCell(col: 25, row: 0)
        let (_, claudeDiffBg) = try renderAndSampleCell(col: 25, row: 5)
        XCTAssertLessThan(claudeDefaultBg.greenComponent - claudeDefaultBg.redComponent, 0.03,
                          "Default row leaked green in background: \(claudeDefaultBg)")
        XCTAssertGreaterThan(claudeDiffBg.greenComponent - claudeDiffBg.redComponent, 0.07,
                             "Diff row lost green highlight in background: \(claudeDiffBg)")

        // Scenario B: Diff covering top & bottom edges (so programBackground genuinely becomes 0xdcffdb)
        // with a default-background context line on row 1.
        var fullDiff = "\u{1b}[?1049h\u{1b}[?25l\u{1b}[0m\u{1b}[2J\u{1b}[H"
        for row in 0..<rows {
            if row == 1 {
                fullDiff += "  context middle line"
            } else {
                fullDiff += "\u{1b}[48;2;220;255;219m\u{1b}[2K + added diff line \(row)\u{1b}[0m"
            }
            if row + 1 < rows { fullDiff += "\r\n" }
        }
        feed(pane, fullDiff)
        _ = try renderAndSampleCell(col: 25, row: 1)
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        XCTAssertEqual(pane.programBackground, 0xdcffdb)

        for appearance in [WorkspaceInterfaceAppearance.standard, WorkspaceInterfaceAppearance(style: .glass, tintWithTheme: true, paneGlass: false)] {
            model.interfaceAppearance = appearance
            RunLoop.main.run(until: Date().addingTimeInterval(0.08))
            host.layoutSubtreeIfNeeded()

            XCTAssertEqual(view.effectiveDelegatesDefaultBackground, false,
                           "TerminalView must not clear default cells over a solid programBackground (\(appearance.style))")
            let (_, defaultBg) = try renderAndSampleCell(col: 25, row: 1)
            let (_, diffBg) = try renderAndSampleCell(col: 25, row: 5)
            XCTAssertLessThan(defaultBg.greenComponent - defaultBg.redComponent, 0.03,
                              "Default-background row leaked programBackground green in background (\(appearance.style)): \(defaultBg)")
            XCTAssertGreaterThan(diffBg.greenComponent - diffBg.redComponent, 0.07,
                                 "Diff-added row lost its green tint in background (\(appearance.style)): \(diffBg)")
        }
    }

    func testRetiredViewCannotPublishProgramHeaderColor() throws {
        _ = NSApplication.shared
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        pane.close()
        let old = TerminalView(pane: pane)
        old.frame = NSRect(x: 0, y: 0, width: 320, height: 200)
        let bytes = Array("\u{1b}[48;2;18;52;86m\u{1b}[2J".utf8)
        tc_terminal_write(pane.engine, bytes, bytes.count)
        _ = try bitmap(old)
        let replacement = TerminalView(pane: pane)
        defer { withExtendedLifetime(replacement) {} }
        let done = expectation(description: "Retired callback drains")
        DispatchQueue.main.async { done.fulfill() }
        wait(for: [done], timeout: 1)
        XCTAssertNil(pane.programBackground)
    }

    func testSelectionRoundsExposedCornersWithoutGapsBetweenCells() throws {
        _ = NSApplication.shared
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        pane.close()
        let view = TerminalView(pane: pane)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }
        for dark in [false, true] {
            view.dark = dark
            let data = Array("\u{1b}[?25l\u{1b}[2J\u{1b}[HABCDEFGH".utf8)
            tc_terminal_write(pane.engine, data, data.count)
            view.selectAll(nil)
            var image = try bitmap(view)
            let scaleX = CGFloat(image.pixelsWide) / view.bounds.width
            let scaleY = CGFloat(image.pixelsHigh) / view.bounds.height
            let first = view.cellRect(0, 0)
            func sample(_ point: NSPoint, expected: UInt32) throws {
                let color = try XCTUnwrap(image.colorAt(x: Int(point.x * scaleX), y: Int(point.y * scaleY)))
                XCTAssertEqual(color.redComponent, CGFloat(expected >> 16) / 255, accuracy: 0.025)
                XCTAssertEqual(color.greenComponent, CGFloat((expected >> 8) & 255) / 255, accuracy: 0.025)
                XCTAssertEqual(color.blueComponent, CGFloat(expected & 255) / 255, accuracy: 0.025)
            }
            let theme = WorkspaceThemeRoles.defaults(dark: dark)
            try sample(NSPoint(x: 0, y: first.minY), expected: theme.background)
            try sample(NSPoint(x: 1, y: first.midY), expected: theme.selection)
            try sample(NSPoint(x: view.bounds.maxX - 1, y: first.midY), expected: theme.background)
            for column in 1..<8 {
                let cell = view.cellRect(column, 0)
                try sample(NSPoint(x: cell.minX, y: cell.minY), expected: theme.selection)
            }
            XCTAssertEqual(view.selectionText(), "ABCDEFGH")
            let multiline = "AB中🙂e\u{301}\r\nNEXT"
            let bytes = Array(("\u{1b}[2J\u{1b}[H" + multiline).utf8)
            tc_terminal_write(pane.engine, bytes, bytes.count)
            view.selectAll(nil)
            image = try bitmap(view)
            let second = view.cellRect(0, 1)
            try sample(NSPoint(x: first.minX, y: first.maxY - 0.5), expected: theme.selection)
            try sample(NSPoint(x: second.minX, y: second.minY), expected: theme.selection)
            try sample(NSPoint(x: 0, y: second.maxY - 0.5), expected: theme.background)
            try sample(NSPoint(x: 1, y: second.midY), expected: theme.selection)
            try sample(NSPoint(x: view.bounds.maxX - 1, y: first.midY), expected: theme.selection)
            try sample(NSPoint(x: view.bounds.maxX - 1, y: second.midY), expected: theme.background)
            XCTAssertEqual(view.selectionText(), "AB中🙂e\u{301}\nNEXT")
            let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent()
            try XCTUnwrap(image.representation(using: .png, properties: [:]))
                .write(to: repo.appendingPathComponent(".build/terminal-selection-\(dark ? "dark" : "light").png"))
        }
    }

    private func bitmap(_ view: TerminalView) throws -> NSBitmapImageRep {
        let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        return image
    }

    func testCompactMenloRowsKeepDescendersInsideTheirCell() throws {
        _ = NSApplication.shared
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        pane.close()
        let view = TerminalView(pane: pane)
        view.fontSize = 12
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }
        let bytes = Array("\u{1b}[?25l\u{1b}[2J\u{1b}[Hg\r\n ".utf8)
        tc_terminal_write(pane.engine, bytes, bytes.count)
        let image = try bitmap(view)
        let scaleX = CGFloat(image.pixelsWide) / view.bounds.width
        let scaleY = CGFloat(image.pixelsHigh) / view.bounds.height
        let cell = view.cellRect(0, 1)
        let background = WorkspaceThemeRoles.defaults(dark: false).background
        for y in Int(cell.minY * scaleY)..<Int(cell.maxY * scaleY) {
            for x in Int(cell.minX * scaleX)..<Int(cell.maxX * scaleX) {
                let color = try XCTUnwrap(image.colorAt(x: x, y: y))
                XCTAssertEqual(color.redComponent, CGFloat(background >> 16) / 255, accuracy: 0.025)
                XCTAssertEqual(color.greenComponent, CGFloat((background >> 8) & 255) / 255, accuracy: 0.025)
                XCTAssertEqual(color.blueComponent, CGFloat(background & 255) / 255, accuracy: 0.025)
            }
        }
    }

    private func assertColor(_ image: NSBitmapImageRep, view: TerminalView, column: Int, row: Int,
                             rgb: UInt32, file: StaticString = #filePath, line: UInt = #line) throws {
        let rect = view.cellRect(column, row)
        let x = Int(rect.midX * CGFloat(image.pixelsWide) / view.bounds.width)
        let y = Int((rect.maxY - 1) * CGFloat(image.pixelsHigh) / view.bounds.height)
        // cacheDisplay returns device samples; converting its calibrated wrapper applies a second transform.
        let color = try XCTUnwrap(image.colorAt(x: x, y: y), file: file, line: line)
        XCTAssertEqual(color.redComponent, CGFloat((rgb >> 16) & 255) / 255, accuracy: 0.015, file: file, line: line)
        XCTAssertEqual(color.greenComponent, CGFloat((rgb >> 8) & 255) / 255, accuracy: 0.015, file: file, line: line)
        XCTAssertEqual(color.blueComponent, CGFloat(rgb & 255) / 255, accuracy: 0.015, file: file, line: line)
    }

    func testThemeSelectionIsOpaqueAndRecolorsSelectedGlyphs() throws {
        _ = NSApplication.shared
        for dark in [false, true] {
            func scene(_ text: String) throws -> TerminalView {
                let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
                pane.close()
                let view = TerminalView(pane: pane)
                view.frame = NSRect(x: 0, y: 0, width: 320, height: 200)
                view.dark = dark
                let data = Array(("\u{1b}[?25l\u{1b}[2J\u{1b}[H" + text).utf8)
                tc_terminal_write(pane.engine, data, data.count)
                return view
            }
            let selected = try scene("A")
            let window = NSWindow(contentRect: selected.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = selected
            defer { window.close() }
            tc_terminal_selection_all(selected.pane.engine)
            let background: UInt32 = dark ? 0xe6edf3 : 0xe2d6f5
            let foreground: UInt32 = dark ? 0x0d1117 : 0x40374f
            let oracle = try scene("\u{1b}[48;2;\(background >> 16);\((background >> 8) & 255);\(background & 255)m" +
                                   "\u{1b}[38;2;\(foreground >> 16);\((foreground >> 8) & 255);\(foreground & 255)mA")
            let image = try bitmap(selected)
            try assertColor(image, view: selected, column: 0, row: 0, rgb: background)
            func cellImage(_ image: NSBitmapImageRep, _ view: TerminalView) throws -> Data {
                let scale = CGFloat(image.pixelsWide) / view.bounds.width
                // The glyph/body oracle excludes the intentionally rounded corner bands.
                let rect = view.cellRect(0, 0).insetBy(dx: 0, dy: 3)
                let crop = CGRect(x: rect.minX * scale, y: rect.minY * scale,
                                  width: rect.width * scale, height: rect.height * scale)
                return try XCTUnwrap(NSBitmapImageRep(cgImage: try XCTUnwrap(image.cgImage?.cropping(to: crop)))
                    .representation(using: .png, properties: [:]))
            }
            window.contentView = oracle
            XCTAssertEqual(try cellImage(image, selected), try cellImage(bitmap(oracle), oracle),
                           "Selected text must use the declared selection foreground, not the original program color")
            XCTAssertEqual(selected.selectionText(), "A")
        }
    }

    func testProgramDefaultBackgroundExtendsIntoPaddingAndStaysHeldWithItsFrame() throws {
        _ = NSApplication.shared
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        pane.close()
        let view = TerminalView(pane: pane)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }
        func padding() throws -> NSColor {
            let image = try bitmap(view)
            return try XCTUnwrap(image.colorAt(x: 1, y: 1))
        }
        func assertPadding(_ expected: UInt32) throws {
            let color = try padding()
            XCTAssertEqual(color.redComponent, CGFloat(expected >> 16) / 255, accuracy: 0.015)
            XCTAssertEqual(color.greenComponent, CGFloat((expected >> 8) & 255) / 255, accuracy: 0.015)
            XCTAssertEqual(color.blueComponent, CGFloat(expected & 255) / 255, accuracy: 0.015)
        }
        feed(pane, "\u{1b}[?25l\u{1b}]11;#123456\u{7}A")
        try assertPadding(0x123456)
        view.fadedSurface = true
        try assertPadding(0x123456)
        feed(pane, "\u{1b}[?2026h\u{1b}]11;#654321\u{7}")
        XCTAssertTrue(tc_terminal_render_held(pane.engine))
        try assertPadding(0x123456)
        feed(pane, "\u{1b}[?2026l")
        try assertPadding(0x654321)
    }

    func testNativeBackgroundsPreserveDefaultExplicitInverseAndWideCells() throws {
        _ = NSApplication.shared
        for dark in [false, true] {
            let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
            pane.close()
            let view = TerminalView(pane: pane)
            view.dark = dark
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = view
            defer { window.close() }
            let output = Array(("\u{1b}[?25lDefault\r\n\u{1b}[48;2;10;20;30mABC\u{4e2d}" +
                                "\u{1b}[7mD\u{1b}[0mE\r\n\u{1b}[1;3;4mBold italic\u{1b}[0m\r\n" +
                                "\u{1b}[2mFaint\u{1b}[0m \u{1b}[9mStrike\u{1b}[0m \u{1b}[8mHidden\u{1b}[0m").utf8)
            tc_terminal_write(pane.engine, output, output.count)
            let image = try bitmap(view)
            let background: UInt32 = dark ? 0x0d1117 : 0xf7f4fb
            try assertColor(image, view: view, column: 0, row: 0, rgb: background)
            for column in 0...4 { try assertColor(image, view: view, column: column, row: 1, rgb: 0x0a141e) }
            try assertColor(image, view: view, column: 5, row: 1, rgb: dark ? 0xe6edf3 : 0x40374f)
            try assertColor(image, view: view, column: 6, row: 1, rgb: background)
            try assertColor(image, view: view, column: 0, row: 5, rgb: background)
            // Optional differential artifacts compare the exact same native scene before/after optimization.
            if let directory = ProcessInfo.processInfo.environment["FUGUE_RENDER_ARTIFACT_DIR"] {
                let root = URL(fileURLWithPath: directory, isDirectory: true)
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                try XCTUnwrap(image.representation(using: .png, properties: [:]))
                    .write(to: root.appendingPathComponent("background-\(dark ? "dusk" : "pearl").png"))
            }
            let changed = Array("\u{1b}]11;#123456\u{7}\u{1b}[2J\u{1b}[H\u{1b}[8;48;2;90;80;70m\u{4e2d}\u{1b}[0m".utf8)
            tc_terminal_write(pane.engine, changed, changed.count)
            view.needsDisplay = true
            let updated = try bitmap(view)
            for column in 0...1 { try assertColor(updated, view: view, column: column, row: 0, rgb: 0x5a5046) }
            try assertColor(updated, view: view, column: 2, row: 0, rgb: 0x123456)
            try assertColor(updated, view: view, column: 0, row: 5, rgb: 0x123456)
        }
    }

    func testWarmStylesDoNotRetainOldFontSizeOrTheme() throws {
        _ = NSApplication.shared
        func makeView() throws -> TerminalView {
            let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
            pane.close()
            let view = TerminalView(pane: pane)
            view.frame = NSRect(x: 0, y: 0, width: 600, height: 300)
            return view
        }
        func writeScene(_ view: TerminalView) {
            let scene = Array(("\u{1b}[?25l\u{1b}[2J\u{1b}[HRegular \u{4e2d} e\u{301} \u{e0b0}\r\n" +
                               "\u{1b}[1mBold\u{1b}[3mBoth\u{1b}[22mItalic\u{1b}[0m\r\n" +
                               "\u{1b}[4;9;38;2;10;120;200mDecorated\u{1b}[2mFaint\u{1b}[0m").utf8)
            tc_terminal_write(view.pane.engine, scene, scene.count)
            view.needsDisplay = true
        }
        let warmed = try makeView()
        writeScene(warmed)
        _ = try bitmap(warmed)
        for (size, dark) in [(CGFloat(28), true), (CGFloat(11), false), (CGFloat(14), true)] {
            warmed.fontSize = size
            warmed.dark = dark
            writeScene(warmed)
            let fresh = try makeView()
            fresh.fontSize = size
            fresh.dark = dark
            writeScene(fresh)
            let actual = try XCTUnwrap(try bitmap(warmed).representation(using: .png, properties: [:]))
            let expected = try XCTUnwrap(try bitmap(fresh).representation(using: .png, properties: [:]))
            XCTAssertEqual(actual, expected, "Changing font/theme must render exactly like a fresh view")
        }
    }

    func testSurfaceFadeChangesOnlyNativeDefaultBackgroundAndPreservesTerminalState() throws {
        _ = NSApplication.shared
        for dark in [false, true] {
            let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
            pane.close()
            let view = TerminalView(pane: pane)
            view.dark = dark
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = view
            defer { window.close() }
            let scene = Array("\u{1b}[?25l\u{1b}[2J\u{1b}[HDefault\r\n\u{1b}[48;2;10;20;30mA\u{1b}[0m".utf8)
            tc_terminal_write(pane.engine, scene, scene.count)
            let capture = pane.capture()
            let ordinary = try XCTUnwrap(try bitmap(view).representation(using: .png, properties: [:]))
            view.fadedSurface = true
            let faded = try bitmap(view)
            try assertColor(faded, view: view, column: 0, row: 0, rgb: dark ? 0x090d13 : 0xf0edf4)
            try assertColor(faded, view: view, column: 0, row: 1, rgb: 0x0a141e)
            XCTAssertEqual(pane.capture(), capture)
            view.fadedSurface = false
            XCTAssertEqual(try bitmap(view).representation(using: .png, properties: [:]), ordinary)
        }
    }

    func testDirtyRowCacheHitsOnUnchangedDrawExtractsPartialRowsAndSurvivesWebSnapshot() throws {
        _ = NSApplication.shared
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        pane.close()
        let view = TerminalView(pane: pane)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 280),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }

        func freshOraclePNG(_ configure: (TerminalView) -> Void) throws -> Data {
            let oraclePane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
            oraclePane.close()
            let oracle = TerminalView(pane: oraclePane)
            let oracleWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 280),
                                        styleMask: [.titled], backing: .buffered, defer: false)
            oracleWindow.isReleasedWhenClosed = false
            oracleWindow.contentView = oracle
            defer { oracleWindow.close() }
            configure(oracle)
            return try XCTUnwrap(try bitmap(oracle).representation(using: .png, properties: [:]))
        }

        let initial = "\u{1b}[?25l\u{1b}[2J\u{1b}[H" + (0..<10).map { "row-\($0)-initial" }.joined(separator: "\r\n")
        feed(pane, initial)
        _ = try bitmap(view)
        #if DEBUG
        let fullAfterFirst = view.debugFullRowExtractCount
        let partialAfterFirst = view.debugPartialRowExtractCount
        let extractedAfterFirst = view.debugExtractedRowTotal
        let cacheHitsAfterFirst = view.debugCacheHitDrawCount
        XCTAssertEqual(fullAfterFirst, 1)
        XCTAssertEqual(partialAfterFirst, 0)
        XCTAssertGreaterThan(extractedAfterFirst, 0)
        #endif

        // Unchanged redraw must hit DIRTY_NONE cache with 0 cell extractions.
        _ = try bitmap(view)
        #if DEBUG
        XCTAssertEqual(view.debugFullRowExtractCount, fullAfterFirst)
        XCTAssertEqual(view.debugPartialRowExtractCount, partialAfterFirst)
        XCTAssertEqual(view.debugExtractedRowTotal, extractedAfterFirst, "Unchanged redraw must extract 0 rows")
        XCTAssertGreaterThan(view.debugCacheHitDrawCount, cacheHitsAfterFirst)
        #endif

        // Single-row mutation must take the DIRTY_PARTIAL path and extract strictly fewer rows than full screen.
        let singleRowEdit = "\u{1b}[3;1H\u{1b}[38;2;200;80;40mROW2-PARTIAL-EDIT\u{1b}[0m"
        feed(pane, singleRowEdit)
        let afterPartial = try XCTUnwrap(try bitmap(view).representation(using: .png, properties: [:]))
        #if DEBUG
        XCTAssertEqual(view.debugFullRowExtractCount, fullAfterFirst)
        XCTAssertEqual(view.debugPartialRowExtractCount, 1)
        let partialRowsExtracted = view.debugExtractedRowTotal - extractedAfterFirst
        XCTAssertGreaterThan(partialRowsExtracted, 0)
        XCTAssertLessThan(partialRowsExtracted, Int(pane.size.rows), "Partial update must not re-extract the entire screen")
        #endif
        let oracleAfterPartial = try freshOraclePNG { oracle in
            feed(oracle, initial + singleRowEdit)
        }
        XCTAssertEqual(afterPartial, oracleAfterPartial, "Partial dirty-row extraction must be pixel-identical to full render")

        // Calling tc_terminal_render (used by exportWebTerminalInitialSnapshot) after a mutation must
        // never steal TerminalView's dirty flags.
        let postSnapshotEdit = "\u{1b}[5;1HAFTER-SNAPSHOT-LINE"
        feed(pane, postSnapshotEdit)
        var ignoredCursor = TCCursor()
        tc_terminal_render(pane.engine, nil, { _, _ in }, &ignoredCursor)
        let afterSnapshot = try XCTUnwrap(try bitmap(view).representation(using: .png, properties: [:]))
        let oracleAfterSnapshot = try freshOraclePNG { oracle in
            feed(oracle, initial + singleRowEdit + postSnapshotEdit)
        }
        XCTAssertEqual(afterSnapshot, oracleAfterSnapshot, "tc_terminal_render must not consume dirty state before TerminalView draws")

        // Selection toggle and clear must stay pixel-accurate with persistent row cache.
        view.selectAll(nil)
        let withSelection = try XCTUnwrap(try bitmap(view).representation(using: .png, properties: [:]))
        XCTAssertNotEqual(withSelection, afterSnapshot)
        tc_terminal_selection_clear(pane.engine)
        let afterClear = try XCTUnwrap(try bitmap(view).representation(using: .png, properties: [:]))
        XCTAssertEqual(afterClear, afterSnapshot, "Clearing selection must invalidate cached selection rows cleanly")
    }

    func testPartialDirtyRectDrawPreservesClassicAndGlassPixelsAndCopyShineInvalidatesSelectionBounds() throws {
        _ = NSApplication.shared
        for glass in [false, true] {
            let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
            pane.close()
            let view = TerminalView(pane: pane)
            var appearance = WorkspaceInterfaceAppearance.standard
            appearance.style = glass ? .glass : .classic
            view.interfaceAppearance = appearance
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 280),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = view
            defer { window.close() }

            let text = "\u{1b}[?25l\u{1b}[2J\u{1b}[HLineZero\r\n\u{1b}[48;2;40;70;110mExplicitBG\u{1b}[0m\r\nThirdLine"
            let bytes = Array(text.utf8)
            tc_terminal_write(pane.engine, bytes, bytes.count)
            let full = try bitmap(view)

            // Draw a single-cell dirtyRect directly onto a fresh copy of the full bitmap and verify identical pixels.
            let targetRect = view.cellRect(2, 1).insetBy(dx: -1, dy: -1)
            let copy = try XCTUnwrap(full.copy() as? NSBitmapImageRep)
            let ctx = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: copy))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ctx
            ctx.cgContext.translateBy(x: 0, y: view.bounds.height)
            ctx.cgContext.scaleBy(x: 1, y: -1)
            ctx.cgContext.clip(to: targetRect)
            view.draw(targetRect)
            NSGraphicsContext.restoreGraphicsState()

            let scaleX = CGFloat(full.pixelsWide) / view.bounds.width
            let scaleY = CGFloat(full.pixelsHigh) / view.bounds.height
            let samplePoint = NSPoint(x: view.cellRect(2, 1).midX, y: view.cellRect(2, 1).maxY - 1)
            let px = Int(samplePoint.x * scaleX), py = Int(samplePoint.y * scaleY)
            let expectedColor = try XCTUnwrap(full.colorAt(x: px, y: py))
            let actualColor = try XCTUnwrap(copy.colorAt(x: px, y: py))
            XCTAssertEqual(actualColor.redComponent, expectedColor.redComponent, accuracy: 0.02)
            XCTAssertEqual(actualColor.greenComponent, expectedColor.greenComponent, accuracy: 0.02)
            XCTAssertEqual(actualColor.blueComponent, expectedColor.blueComponent, accuracy: 0.02)
            XCTAssertEqual(actualColor.alphaComponent, expectedColor.alphaComponent, accuracy: 0.02)
        }

        // Copy-shine must invalidate only the selection bounds (+4 pt) instead of full view bounds.
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        let view = TerminalView(pane: pane)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 420),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { pane.close(); window.close() }
        let bytes = Array("\u{1b}[?25l\u{1b}[2J\u{1b}[Halpha".utf8)
        tc_terminal_write(pane.engine, bytes, bytes.count)
        view.selectAll(nil)
        _ = try bitmap(view)
        view.startCopyShine()
        defer { view.stopCopyShine() }
        #if DEBUG
        let invalidated = try XCTUnwrap(view.debugLastInvalidatedRect)
        XCTAssertLessThan(invalidated.height, view.bounds.height * 0.5,
                          "Copy-shine should invalidate selection bounds rather than full viewport")
        #endif
    }

    func testPartialDirtyRectDrawSchedulesMarginInvalidationOnPaddingEdgeDropAndFullExtract() throws {
        _ = NSApplication.shared
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        pane.close()
        let view = TerminalView(pane: pane)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 280),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }

        func drawPartial(_ rect: NSRect) throws {
            let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            let ctx = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: image))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ctx
            ctx.cgContext.translateBy(x: 0, y: view.bounds.height)
            ctx.cgContext.scaleBy(x: 1, y: -1)
            ctx.cgContext.clip(to: rect)
            view.draw(rect)
            NSGraphicsContext.restoreGraphicsState()
        }

        // Fill row 0 with an explicit background so padding.top extends into [bounds.minY, topInset].
        feed(pane, "\u{1b}[?25l\u{1b}[2J\u{1b}[H\u{1b}[48;2;18;52;86m\u{1b}[2K\u{1b}[0m")
        _ = try bitmap(view)

        // Transition row 0 back to default background (padding.top: true -> false) and draw only a lower cell rect.
        feed(pane, "\u{1b}[1;1H\u{1b}[0m\u{1b}[2K")
        let lowerCell = view.cellRect(0, 5)
        try drawPartial(lowerCell)
        let edgeDrained = expectation(description: "Async partial invalidation drains")
        DispatchQueue.main.async { edgeDrained.fulfill() }
        wait(for: [edgeDrained], timeout: 1)
        #if DEBUG
        let edgeInvalidated = try XCTUnwrap(view.debugLastInvalidatedRect)
        XCTAssertEqual(edgeInvalidated.minY, view.bounds.minY, accuracy: 0.5,
                       "A partial draw observing a padding.top true->false transition must invalidate the top margin strip")
        #endif

        // Trigger a full extract (OSC 11 default background change) during a partial dirtyRect draw.
        feed(pane, "\u{1b}]11;#123456\u{7}")
        try drawPartial(lowerCell)
        let fullDrained = expectation(description: "Async full invalidation drains")
        DispatchQueue.main.async { fullDrained.fulfill() }
        wait(for: [fullDrained], timeout: 1)
        #if DEBUG
        let fullInvalidated = try XCTUnwrap(view.debugLastInvalidatedRect)
        XCTAssertEqual(fullInvalidated, view.bounds,
                       "A partial draw absorbing a full extract must schedule a full bounds invalidation")
        #endif
    }

    func testBackgroundSpanCoalescingWindowColorSpaceAndHiddenCachePurge() throws {
        _ = NSApplication.shared
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        pane.close()
        let view = TerminalView(pane: pane)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 240),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }

        XCTAssertEqual(window.colorSpace, .sRGB)
        view.colorPreferences.useDisplayP3 = true
        XCTAssertEqual(window.colorSpace, .displayP3, "Enabling Display P3 must switch window.colorSpace to .displayP3")
        view.colorPreferences.useDisplayP3 = false
        XCTAssertEqual(window.colorSpace, .sRGB, "Disabling Display P3 must restore window.colorSpace to .sRGB")

        // 40 contiguous cells with one explicit background should coalesce into a single horizontal span fill.
        let bytes = Array(("\u{1b}[?25l\u{1b}[2J\u{1b}[H\u{1b}[48;2;40;80;120m" + String(repeating: "A", count: 40) + "\u{1b}[0m").utf8)
        tc_terminal_write(pane.engine, bytes, bytes.count)
        _ = try bitmap(view)
        #if DEBUG
        XCTAssertEqual(view.debugBackgroundFillCalls, 1, "Contiguous same-background cells must coalesce into one fill call")
        XCTAssertGreaterThan(view.debugCachedRowCount, 0)
        view.isHidden = true
        view.viewDidHide()
        XCTAssertEqual(view.debugCachedRowCount, 0, "Hiding TerminalView must purge cached rows to reclaim multi-pane RAM")
        view.isHidden = false
        view.viewDidUnhide()
        _ = try bitmap(view)
        XCTAssertGreaterThan(view.debugCachedRowCount, 0)
        #endif
    }

    func testAgyConversationRequiresPresenceLockAndWalksPgrp() throws {
        let root = URL(fileURLWithPath: "/tmp/fugue-agy-presence-\(UUID().uuidString)", isDirectory: true)
        let agyDir = root.appendingPathComponent("antigravity-cli", isDirectory: true)
        let presenceDir = agyDir.appendingPathComponent("presence", isDirectory: true)
        let convsDir = agyDir.appendingPathComponent("conversations", isDirectory: true)
        try FileManager.default.createDirectory(at: presenceDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: convsDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let convID = "33333333-4444-5555-6666-777777777777"
        let dbPath = convsDir.appendingPathComponent("\(convID).db").path
        let lockPath = presenceDir.appendingPathComponent("\(convID).lock").path

        // An open conversations/*.db without a presence/*.lock (as opened during startup
        // ListConversations / reconciliation) must not match.
        var dbFD = Darwin.open(dbPath, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(dbFD, 0)
        defer { if dbFD >= 0 { Darwin.close(dbFD) } }
        XCTAssertNil(AgentOpenFileMatcher.locateAntigravityConversation(forProcess: getpid()))
        Darwin.close(dbFD)
        dbFD = -1

        // An open presence/<id>.lock resolves to the conversation and returns .../antigravity-cli.
        var lockFD = Darwin.open(lockPath, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(lockFD, 0)
        defer { if lockFD >= 0 { Darwin.close(lockFD) } }

        let direct = AgentOpenFileMatcher.locateAntigravityConversation(forProcess: getpid())
        XCTAssertEqual(direct?.conversationID, convID)
        let resolvedDir = try XCTUnwrap(direct?.dataDirectory?.path)
        XCTAssertTrue(resolvedDir.hasSuffix("/antigravity-cli"),
                      "Presence lock branch must return .../antigravity-cli (got: \(resolvedDir))")
        XCTAssertEqual(URL(fileURLWithPath: resolvedDir).resolvingSymlinksInPath().path,
                       agyDir.resolvingSymlinksInPath().path)
        Darwin.close(lockFD)
        lockFD = -1

        // Verify pgrp member walk: spawn a wrapper process in its own process group whose child holds the presence lock open.
        let readyPipe = Pipe()
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        helper.arguments = [
            "-c",
            """
            import os, sys, time
            os.setpgrp()
            pid = os.fork()
            if pid == 0:
                f = open(sys.argv[1], 'rb')
                os.write(1, b'R')
                time.sleep(10)
                f.close()
                os._exit(0)
            time.sleep(10)
            """,
            lockPath
        ]
        helper.standardOutput = readyPipe
        try helper.run()
        defer {
            let pgid = helper.processIdentifier
            if pgid > 0 { kill(-pgid, SIGKILL) }
            helper.terminate()
            helper.waitUntilExit()
        }
        _ = readyPipe.fileHandleForReading.readData(ofLength: 1)

        let pgrpResult = AgentOpenFileMatcher.locateAntigravityConversation(forProcess: helper.processIdentifier)
        XCTAssertNotNil(pgrpResult,
                        "AgentOpenFileMatcher.locateAntigravityConversation must walk pgrp members when the leader process does not hold the FD")
        XCTAssertEqual(pgrpResult?.conversationID, convID)
        XCTAssertTrue(pgrpResult?.dataDirectory?.path.hasSuffix("/antigravity-cli") == true)
    }

    func testTerminalAccessibilityAdapterLineRangesAndThrottling() {
        let sample: NSString = "alpha\nbeta\n\ndelta"
        XCTAssertEqual(TerminalAccessibilityAdapter.line(for: 0, in: sample), 0)
        XCTAssertEqual(TerminalAccessibilityAdapter.line(for: 5, in: sample), 0)
        XCTAssertEqual(TerminalAccessibilityAdapter.line(for: 6, in: sample), 1)
        XCTAssertEqual(TerminalAccessibilityAdapter.line(for: 11, in: sample), 2)
        XCTAssertEqual(TerminalAccessibilityAdapter.line(for: 12, in: sample), 3)

        let r0 = TerminalAccessibilityAdapter.range(forLine: 0, in: sample)
        let r2 = TerminalAccessibilityAdapter.range(forLine: 2, in: sample)
        let r3 = TerminalAccessibilityAdapter.range(forLine: 3, in: sample)
        XCTAssertEqual(TerminalAccessibilityAdapter.string(for: r0, in: sample), "alpha\n")
        XCTAssertEqual(TerminalAccessibilityAdapter.string(for: r2, in: sample), "\n")
        XCTAssertEqual(TerminalAccessibilityAdapter.string(for: r3, in: sample), "delta")
        XCTAssertEqual(TerminalAccessibilityAdapter.range(forLine: 4, in: sample).location, NSNotFound)
        XCTAssertNil(TerminalAccessibilityAdapter.string(for: NSRange(location: 99, length: 1), in: sample))

        final class MockAXHost: TerminalAccessibilityHost {
            var accessibleTitle = "Shell"
            var accessibleViewportText = "alpha\nbeta"
            var accessibleSelectedText: String? = "alpha"
            var accessibleGridColumns = 80
            var accessibleHorizontalInset: CGFloat = 4
            var accessibleTopInset: CGFloat = 2
            var accessibleCellWidth: CGFloat = 8
            var accessibleCellHeight: CGFloat = 16
            var accessibleViewBounds = NSRect(x: 0, y: 0, width: 640, height: 320)
            var accessibleFallbackFrame = NSRect(x: 10, y: 20, width: 640, height: 320)
            var notifyCount = 0
            func convertAccessibleRectToScreen(_ viewRect: NSRect) -> NSRect { viewRect }
            func postAccessibilityValueChangedNotification() { notifyCount += 1 }
        }

        var now: TimeInterval = 1.0
        var voiceOver = false
        let host = MockAXHost()
        let adapter = TerminalAccessibilityAdapter(
            notifyMinInterval: 0.4,
            clock: { now },
            isVoiceOverEnabled: { voiceOver }
        )
        adapter.host = host

        XCTAssertFalse(adapter.postValueChangedIfNeeded())
        XCTAssertEqual(host.notifyCount, 0)

        voiceOver = true
        XCTAssertTrue(adapter.postValueChangedIfNeeded())
        XCTAssertEqual(host.notifyCount, 1)
        now = 1.2
        XCTAssertFalse(adapter.postValueChangedIfNeeded())
        XCTAssertEqual(host.notifyCount, 1)
        now = 1.5
        XCTAssertTrue(adapter.postValueChangedIfNeeded())
        XCTAssertEqual(host.notifyCount, 2)
    }

    @MainActor
    func testTerminalViewNavigableStaticTextAccessibility() throws {
        _ = NSApplication.shared
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        defer { pane.close() }
        let view = TerminalView(pane: pane)
        view.frame = NSRect(x: 0, y: 0, width: 640, height: 320)
        let bytes = Array("hello world\r\nsecond line\r\nthird".utf8)
        tc_terminal_write(pane.engine, bytes, bytes.count)

        XCTAssertEqual(view.accessibilityRole(), .textArea)
        XCTAssertGreaterThan(view.accessibilityNumberOfCharacters(), 20)
        let visible = view.accessibilityVisibleCharacterRange()
        XCTAssertEqual(visible.location, 0)
        XCTAssertEqual(visible.length, view.accessibilityNumberOfCharacters())

        let line0Range = view.accessibilityRange(forLine: 0)
        let line1Range = view.accessibilityRange(forLine: 1)
        XCTAssertNotEqual(line0Range.location, NSNotFound)
        XCTAssertNotEqual(line1Range.location, NSNotFound)
        XCTAssertEqual(view.accessibilityLine(for: line0Range.location), 0)
        XCTAssertEqual(view.accessibilityLine(for: line1Range.location), 1)
        XCTAssertTrue(view.accessibilityString(for: line0Range)?.contains("hello world") == true)
        XCTAssertTrue(view.accessibilityString(for: line1Range)?.contains("second line") == true)

        let frame0 = view.accessibilityFrame(for: line0Range)
        let frame1 = view.accessibilityFrame(for: line1Range)
        XCTAssertGreaterThan(frame0.width, 0)
        XCTAssertGreaterThan(frame0.height, 0)
        XCTAssertNotEqual(frame0.origin.y, frame1.origin.y)
    }

    @MainActor
    func testTerminalOutputArrivedInvalidatesOnlyDirtyRowBand() throws {
        _ = NSApplication.shared
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        defer { pane.close() }
        let view = TerminalView(pane: pane)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }
        view.fontSize = 12
        tc_terminal_resize(pane.engine, 80, 24)
        let initial = Array(((0..<24).map { String(format: "row %02d steady content", $0) }.joined(separator: "\r\n") + "\u{1b}[11;1H").utf8)
        tc_terminal_write(pane.engine, initial, initial.count)
        // Initial full frame populates cachedRows and cleans dirty state with cursor already on row 10.
        _ = try bitmap(view)

        // Write text on the active prompt row (row 10) — only row 10 becomes dirty.
        let update = Array("UPDATED LINE 10".utf8)
        tc_terminal_write(pane.engine, update, update.count)

        var minRow: UInt16 = 0
        var maxRow: UInt16 = 0
        let dirtyKind = tc_terminal_peek_dirty_rows(pane.engine, &minRow, &maxRow)
        XCTAssertEqual(dirtyKind, UInt8(TC_RENDER_DIRTY_PARTIAL.rawValue))
        XCTAssertEqual(minRow, 10)
        XCTAssertEqual(maxRow, 10)

        view.terminalOutputArrived()
        #if DEBUG
        let dirtyRect = try XCTUnwrap(view.debugLastInvalidatedRect)
        XCTAssertLessThan(dirtyRect.height, view.bounds.height * 0.25,
                          "Single-row terminal output must invalidate a narrow row band instead of the full viewport")
        #endif
    }

    @MainActor
    func testMetalGlyphAtlasRendererOffscreenPixelsCachingAndIdleRelease() throws {
        guard let renderer = TerminalMetalRenderer() else {
            throw XCTSkip("No Metal device available")
        }
        _ = NSApplication.shared
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        defer { pane.close() }
        let view = TerminalView(pane: pane)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 220),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }

        // Lazy Metal initialization: disabled view holds 0 Metal resources.
        XCTAssertFalse(view.isMetalRendererInitializedForTesting)
        XCTAssertEqual(view.metalDrawableSizeForTesting, .zero)

        view.fontSize = 14
        tc_terminal_resize(pane.engine, 48, 8)
        let sample = Array("\u{1b}[2J\u{1b}[H\u{1b}[48;2;20;60;140m\u{1b}[38;2;255;255;255mHello Metal \u{E0B0} 中文\u{1b}[0m\r\nSecond line".utf8)
        tc_terminal_write(pane.engine, sample, sample.count)

        let first = try view.renderMetalOffscreenForTesting(renderer: renderer)
        XCTAssertGreaterThan(first.width, 0)
        XCTAssertGreaterThan(first.height, 0)
        XCTAssertGreaterThan(first.solidCount, 0, "Explicit background must emit solid quads")
        XCTAssertGreaterThan(first.glyphCount, 10, "Text + Powerline sprite + CJK must emit glyph quads")
        XCTAssertGreaterThan(renderer.atlas.cachedGlyphCount, 8)

        // Verify pixels actually contain bright foreground glyph pixels AND blue background pixels.
        var sawBlueBg = false
        var sawBrightFg = false
        for i in stride(from: 0, to: first.pixels.count, by: 4) {
            let b = first.pixels[i]
            let g = first.pixels[i + 1]
            let r = first.pixels[i + 2]
            if b > 120 && r < 40 && g < 80 { sawBlueBg = true }
            if r > 200 && g > 200 && b > 200 { sawBrightFg = true }
            if sawBlueBg && sawBrightFg { break }
        }
        XCTAssertTrue(sawBlueBg, "Metal solid pass must render explicit cell background RGB")
        XCTAssertTrue(sawBrightFg, "Metal glyph atlas pass must rasterize crisp foreground glyphs")

        // Second identical frame hits the glyph atlas with 0 new misses.
        let missesBefore = renderer.atlas.cacheMisses
        let hitsBefore = renderer.atlas.cacheHits
        _ = try view.renderMetalOffscreenForTesting(renderer: renderer)
        XCTAssertEqual(renderer.atlas.cacheMisses, missesBefore, "Repeated frame must hit warm glyph atlas with zero misses")
        XCTAssertGreaterThan(renderer.atlas.cacheHits, hitsBefore)

        // Glass material mode clears default cells to transparent alpha=0 so vibrancy shines through.
        var glass = WorkspaceInterfaceAppearance.standard
        glass.style = .glass
        view.interfaceAppearance = glass
        let glassFrame = try view.renderMetalOffscreenForTesting(renderer: renderer)
        let lastPixelIdx = glassFrame.pixels.count - 4
        XCTAssertEqual(glassFrame.pixels[lastPixelIdx + 3], 0, "Glass mode must clear default cells to transparent alpha=0")

        // Enabling then disabling/hiding releases drawables cleanly.
        view.metalRendererEnabled = true
        view.display()
        view.metalRendererEnabled = false
        XCTAssertEqual(view.metalDrawableSizeForTesting, .zero, "Disabling Metal renderer must release CAMetalLayer drawables")
    }

    @MainActor
    func testMetalSharedAtlasTripleBufferingIndependentResetAndPerRowQuadCache() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let r1 = TerminalMetalRenderer(),
              let r2 = TerminalMetalRenderer() else {
            throw XCTSkip("No Metal device available")
        }
        // 1. Multiple panes share one device-scoped glyph atlas via TerminalMetalPipelineCache.shared.
        XCTAssertTrue(r1.atlas === r2.atlas, "TerminalMetalRenderer instances must share a single device-scoped glyph atlas")
        XCTAssertTrue(r1.atlas === TerminalMetalPipelineCache.shared.glyphAtlas())

        _ = NSApplication.shared
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        defer { pane.close() }
        let view = TerminalView(pane: pane)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 260),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }

        view.fontSize = 13
        tc_terminal_resize(pane.engine, 60, 12)
        let body = (0..<12).map { String(format: "metal row %02d abcdefghijklmnop", $0) }.joined(separator: "\r\n")
        let bytes = Array(("\u{1b}[2J\u{1b}[H" + body).utf8)
        tc_terminal_write(pane.engine, bytes, bytes.count)

        // 2. Triple-buffered slots advance cleanly across 4 consecutive frames without deadlock,
        // and releaseBuffers() drops all per-pane MTLBuffers.
        _ = try view.renderMetalOffscreenForTesting(renderer: r1)
        #if DEBUG
        let rebuildsAfterFirst = view.debugMetalRowQuadRebuilds
        let hitsAfterFirst = view.debugMetalRowQuadHits
        XCTAssertGreaterThan(rebuildsAfterFirst, 0)
        #endif

        // Cursor blink toggles must reuse per-row Metal quad cache with 0 row rebuilds.
        view.updateCursorBlink()
        _ = try view.renderMetalOffscreenForTesting(renderer: r1)
        view.updateCursorBlink()
        _ = try view.renderMetalOffscreenForTesting(renderer: r1)
        _ = try view.renderMetalOffscreenForTesting(renderer: r1)
        #if DEBUG
        XCTAssertEqual(view.debugMetalRowQuadRebuilds, rebuildsAfterFirst,
                       "Repeated frames / 2 Hz cursor blink must NOT rebuild unchanged Metal row quads")
        XCTAssertGreaterThan(view.debugMetalRowQuadHits, hitsAfterFirst)
        #endif
        XCTAssertEqual(r1.currentBufferSlotForTesting, 1, "4 frames across 3 slots (0,1,2,0) should leave next slot at 1")
        XCTAssertGreaterThan(r1.allocatedBufferCountForTesting, 0)
        r1.releaseBuffers()
        XCTAssertEqual(r1.allocatedBufferCountForTesting, 0, "releaseBuffers() must drop all per-pane MTLBuffers")

        // 3. Independent mono & color atlas resets: mono overflow swaps ONLY monoTexture and never touches color atlas.
        let tinyAtlas = try XCTUnwrap(TerminalMetalGlyphAtlas(device: device, monoSize: 64, colorSize: 64))
        let initialMonoTex = tinyAtlas.monoTexture
        let initialColorTex = tinyAtlas.colorTexture
        let testFont = NSFont.monospacedSystemFont(ofSize: 18, weight: .regular) as CTFont
        for scalarValue in UInt32(0x21)...UInt32(0x7E) {
            var unichar = UniChar(scalarValue)
            var glyph: CGGlyph = 0
            if CTFontGetGlyphsForCharacters(testFont, &unichar, &glyph, 1), glyph != 0 {
                _ = tinyAtlas.entry(for: glyph, font: testFont, scale: 2.0, fakeBold: false, fakeItalic: false, fontSmoothing: false)
            }
        }
        XCTAssertGreaterThanOrEqual(tinyAtlas.monoResetCount, 1, "Filling tiny 64x64 mono atlas must trigger mono reset")
        XCTAssertGreaterThanOrEqual(tinyAtlas.monoGeneration, 1)
        XCTAssertFalse(tinyAtlas.monoTexture === initialMonoTex, "resetMono must swap in a fresh texture")
        XCTAssertEqual(tinyAtlas.colorResetCount, 0, "Mono overflow must NOT reset the color atlas")
        XCTAssertEqual(tinyAtlas.colorGeneration, 0)
        XCTAssertTrue(tinyAtlas.colorTexture === initialColorTex, "Mono overflow must leave colorTexture untouched")

        let monoResetsBeforeColor = tinyAtlas.monoResetCount
        let monoGenBeforeColor = tinyAtlas.monoGeneration
        let monoTexBeforeColor = tinyAtlas.monoTexture
        tinyAtlas.resetColor()
        XCTAssertEqual(tinyAtlas.colorResetCount, 1)
        XCTAssertEqual(tinyAtlas.colorGeneration, 1)
        XCTAssertFalse(tinyAtlas.colorTexture === initialColorTex)
        XCTAssertEqual(tinyAtlas.monoResetCount, monoResetsBeforeColor, "Color reset must NOT reset the mono atlas")
        XCTAssertEqual(tinyAtlas.monoGeneration, monoGenBeforeColor)
        XCTAssertTrue(tinyAtlas.monoTexture === monoTexBeforeColor)

        // 4. Live Metal presentation with warm pipelines performs zero CG background fills,
        // and changing typography/synthesis invalidates per-row Metal quad caches even when cell metrics stay identical.
        #if DEBUG
        let rebuildsBeforeTypography = view.debugMetalRowQuadRebuilds
        #endif
        var updatedTypography = view.typography
        updatedTypography.boldItalic = (updatedTypography.boldItalic == .always ? .neither : .always)
        view.typography = updatedTypography
        _ = try view.renderMetalOffscreenForTesting(renderer: r1)
        #if DEBUG
        XCTAssertGreaterThan(view.debugMetalRowQuadRebuilds, rebuildsBeforeTypography,
                             "Changing typography synthesis/fallback must invalidate cached Metal row quads")
        #endif

        final class OccludableTestWindow: NSWindow {
            var fakeVisible = true
            override var occlusionState: NSWindow.OcclusionState { fakeVisible ? [.visible] : [] }
        }
        let occludable = OccludableTestWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 260),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        occludable.isReleasedWhenClosed = false
        occludable.contentView = view
        defer { occludable.close() }

        _ = try TerminalMetalPipelineCache.shared.pipelines(for: .bgra8Unorm)
        // Populate initial CG backing store (as happens during IME or async shader compile fallback),
        // then switch to Metal and invoke a partial-rect draw: must present Metal yet NOT flip
        // metalBackingCleared to true (prevents stale CG pixels behind a transparent Glass Metal layer).
        view.display()
        view.metalRendererEnabled = true
        view.needsDisplay = false
        let framesBeforePartial = view.metalRenderedFrameCountForTesting
        view.draw(NSRect(x: 0, y: 0, width: 40, height: 20))
        XCTAssertGreaterThan(view.metalRenderedFrameCountForTesting, framesBeforePartial,
                             "On-screen partial dirtyRect draw must exercise the Metal presentation path")
        XCTAssertFalse(view.metalBackingClearedForTesting,
                       "Partial dirtyRect draw must not mark metalBackingCleared=true before full bounds are cleared")

        // Full-bounds live display clears backing once with zero CG background fills.
        view.display()
        #if DEBUG
        XCTAssertEqual(view.debugCGBackgroundFillsInMetalMode, 0,
                       "Active Metal presentation must not perform a full-viewport CG background fill")
        #endif
        XCTAssertTrue(view.metalBackingClearedForTesting)
        XCTAssertGreaterThan(view.metalDrawableSizeForTesting.width, 0)
        XCTAssertFalse(view.isMetalHostHiddenForTesting)
        XCTAssertFalse(view.isMetalPreeditOverlayVisibleForTesting)

        // IME marked text in Metal mode must keep Metal active (never hide CAMetalLayer or fall back
        // to full-viewport CG fills) and draw composition in the transparent preedit overlay above it.
        view.setMarkedText("zhongwen", selectedRange: NSRange(location: 8, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertFalse(view.isMetalHostHiddenForTesting, "IME composition must not hide the Metal host view")
        XCTAssertTrue(view.isMetalPreeditOverlayVisibleForTesting, "IME composition must display in the transparent preedit overlay above Metal")
        view.display()
        XCTAssertFalse(view.isMetalHostHiddenForTesting)
        XCTAssertTrue(view.isMetalPreeditOverlayVisibleForTesting)
        #if DEBUG
        XCTAssertEqual(view.debugCGBackgroundFillsInMetalMode, 0,
                       "IME composition in Metal mode must not fall back to CoreGraphics background fills")
        #endif
        view.unmarkText()
        XCTAssertFalse(view.isMetalHostHiddenForTesting, "Committing IME text must keep Metal active without hiding/unhiding")
        XCTAssertFalse(view.isMetalPreeditOverlayVisibleForTesting, "Clearing IME marked text must immediately hide the preedit overlay")
        view.display()
        #if DEBUG
        XCTAssertEqual(view.debugCGBackgroundFillsInMetalMode, 0,
                       "Committing IME text in Metal mode must not trigger CoreGraphics background fills")
        #endif

        // Occluded window refuses direct Metal presentation and never reallocates drawables after purge.
        occludable.fakeVisible = false
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: occludable)
        XCTAssertEqual(view.metalDrawableSizeForTesting, .zero, "Occlusion must purge Metal drawables")
        XCTAssertFalse(view.metalBackingClearedForTesting)
        view.triggerDirectMetalPresentForTesting()
        XCTAssertEqual(view.metalDrawableSizeForTesting, .zero,
                       "Queued direct Metal present on an occluded window must not reallocate drawables")
        view.metalRendererEnabled = false

        // 5. Direct encode() with precompiled pipelines and both solid + glyph quads must succeed
        // without clobbering swifterror (guards against Swift 6.2 -Osize arm64 tail-call miscompile).
        let directDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: 64,
            height: 64,
            mipmapped: false
        )
        directDesc.usage = [.renderTarget, .shaderRead]
        directDesc.storageMode = .shared
        let directTarget = try XCTUnwrap(device.makeTexture(descriptor: directDesc))
        let directQueue = try XCTUnwrap(r1.pipelineCache.commandQueue)
        let directCmd = try XCTUnwrap(directQueue.makeCommandBuffer())
        let directPipelines = try r1.pipelineCache.pipelines(for: .bgra8Unorm)
        let directSubmission = TerminalMetalFrameSubmission(
            clearColor: MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1),
            viewportWidthPx: 64,
            viewportHeightPx: 64,
            solidQuads: [
                TerminalMetalSolidQuad(
                    origin: SIMD2<Float>(20, 4),
                    size: SIMD2<Float>(16, 16),
                    color: SIMD4<Float>(0.2, 0.4, 0.8, 1),
                    params: .zero
                )
            ],
            glyphQuads: [
                TerminalMetalGlyphQuad(
                    origin: SIMD2<Float>(20, 4),
                    size: SIMD2<Float>(8, 12),
                    uvOrigin: SIMD2<Float>(0, 0),
                    uvSize: SIMD2<Float>(0.01, 0.01),
                    color: SIMD4<Float>(1, 1, 1, 1),
                    atlasKind: 0
                )
            ]
        )
        let encoded = try r1.encode(
            submission: directSubmission,
            targetTexture: directTarget,
            pixelFormat: .bgra8Unorm,
            commandBuffer: directCmd,
            pipelines: directPipelines,
            bufferSlot: 0
        )
        XCTAssertTrue(encoded, "Direct encode() with precompiled pipelines must succeed without throwing")
        directCmd.commit()
        directCmd.waitUntilCompleted()
    }

    func testMetalSelectionRoundedCornersMatchCoreGraphicsForThemeAndNonTheme() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal device available")
        }
        let renderer = try XCTUnwrap(TerminalMetalRenderer())
        _ = NSApplication.shared
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        defer { pane.close() }
        let view = TerminalView(pane: pane)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }
        view.dark = true
        view.fontSize = 13

        let theme = WorkspaceThemeRoles.defaults(dark: true)

        func sample(
            _ frame: (pixels: [UInt8], width: Int, height: Int, solidCount: Int, glyphCount: Int),
            point: NSPoint
        ) -> (r: Int, g: Int, b: Int) {
            let scaleX = CGFloat(frame.width) / view.bounds.width
            let scaleY = CGFloat(frame.height) / view.bounds.height
            let px = min(frame.width - 1, max(0, Int((point.x * scaleX).rounded(.down))))
            let py = min(frame.height - 1, max(0, Int((point.y * scaleY).rounded(.down))))
            let offset = (py * frame.width + px) * 4
            // BGRA8Unorm byte order
            return (Int(frame.pixels[offset + 2]), Int(frame.pixels[offset + 1]), Int(frame.pixels[offset]))
        }

        func assertPixel(
            _ frame: (pixels: [UInt8], width: Int, height: Int, solidCount: Int, glyphCount: Int),
            point: NSPoint,
            rgb: UInt32,
            _ message: String,
            file: StaticString = #filePath,
            line: UInt = #line
        ) {
            let actual = sample(frame, point: point)
            let er = Int((rgb >> 16) & 0xff), eg = Int((rgb >> 8) & 0xff), eb = Int(rgb & 0xff)
            XCTAssertEqual(actual.r, er, accuracy: 8, "\(message) (R)", file: file, line: line)
            XCTAssertEqual(actual.g, eg, accuracy: 8, "\(message) (G)", file: file, line: line)
            XCTAssertEqual(actual.b, eb, accuracy: 8, "\(message) (B)", file: file, line: line)
        }

        // 1. Test both `.theme` and non-theme (`.cellForeground`) selection backgrounds with rounded vs square corners.
        for backgroundMode in [TerminalSelectionColorSource.theme, .cellForeground] {
            var prefs = TerminalSelectionPreferences.standard
            prefs.background = backgroundMode
            prefs.foreground = .theme
            prefs.roundedCorners = true
            view.selectionPreferences = prefs

            let data = Array("\u{1b}[?25l\u{1b}[2J\u{1b}[H\u{1b}[38;2;40;180;90mABCDEFGH\u{1b}[0m".utf8)
            tc_terminal_write(pane.engine, data, data.count)
            view.selectAll(nil)

            let expectedSelRGB: UInt32 = backgroundMode == .theme ? theme.selection : 0x28b45a
            let first = view.cellRect(0, 0)
            let roundedFrame = try view.renderMetalOffscreenForTesting(renderer: renderer)
            assertPixel(roundedFrame, point: NSPoint(x: 0.25, y: first.minY + 0.25), rgb: theme.background,
                        "\(backgroundMode): top-left exposed corner must be rounded (background)")
            assertPixel(roundedFrame, point: NSPoint(x: 1.5, y: first.midY), rgb: expectedSelRGB,
                        "\(backgroundMode): left edge center must be filled with selection color")

            prefs.roundedCorners = false
            view.selectionPreferences = prefs
            let squareFrame = try view.renderMetalOffscreenForTesting(renderer: renderer)
            assertPixel(squareFrame, point: NSPoint(x: 0.25, y: first.minY + 0.25), rgb: expectedSelRGB,
                        "\(backgroundMode): square selection must fill the top-left corner")
        }

        // 2. Multi-line join corners stay square where adjacent rows are selected, and round again once adjacent row unselects.
        var multiPrefs = TerminalSelectionPreferences.standard
        multiPrefs.background = .theme
        multiPrefs.roundedCorners = true
        view.selectionPreferences = multiPrefs
        let multiBytes = Array("\u{1b}[?25l\u{1b}[2J\u{1b}[HABCDEF\r\nNEXT".utf8)
        tc_terminal_write(pane.engine, multiBytes, multiBytes.count)
        view.selectAll(nil)

        let first = view.cellRect(0, 0)
        let second = view.cellRect(0, 1)
        let multiFrame = try view.renderMetalOffscreenForTesting(renderer: renderer)
        assertPixel(multiFrame, point: NSPoint(x: 0.25, y: first.minY + 0.25), rgb: theme.background,
                    "Multiline row 0 top-left exposed corner must be rounded")
        assertPixel(multiFrame, point: NSPoint(x: 0.25, y: first.maxY - 0.5), rgb: theme.selection,
                    "Multiline row 0 bottom-left joined corner must be square")
        assertPixel(multiFrame, point: NSPoint(x: 0.25, y: second.minY + 0.25), rgb: theme.selection,
                    "Multiline row 1 top-left joined corner must be square")
        assertPixel(multiFrame, point: NSPoint(x: 0.25, y: second.maxY - 0.5), rgb: theme.background,
                    "Multiline row 1 bottom-left exposed corner must be rounded")

        // Shrink selection to row 0 only (double-click "ABCDEF"): row 0's cached Metal quad must invalidate and round its bottom-left corner.
        let clickPoint = NSPoint(x: first.midX, y: view.bounds.height - first.midY)
        let down = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: clickPoint,
            modifierFlags: [],
            timestamp: 1,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 2,
            pressure: 1
        ))
        let up = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: clickPoint,
            modifierFlags: [],
            timestamp: 2,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 2,
            clickCount: 2,
            pressure: 0
        ))
        view.mouseDown(with: down)
        view.mouseUp(with: up)
        XCTAssertEqual(view.selectionText(), "ABCDEF")
        let shrunkFrame = try view.renderMetalOffscreenForTesting(renderer: renderer)
        assertPixel(shrunkFrame, point: NSPoint(x: 0.25, y: first.maxY - 0.5), rgb: theme.background,
                    "After row 1 unselects, row 0 bottom-left corner must immediately re-round")
        _ = device
    }

    func testMetalBatchAtlasLookupStraightRGBAndBufferHysteresisShrink() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal device available")
        }
        let renderer = try XCTUnwrap(TerminalMetalRenderer())

        // 1. Direct UInt32 straightRGBA matches NSColor conversion in sRGB.
        let rgb: UInt32 = 0x3A9BD5
        let direct = TerminalMetalRenderer.straightRGBA(rgb)
        let bridged = TerminalMetalRenderer.straightRGBA(NSColor(rgb: rgb), colorSpace: .sRGB)
        XCTAssertEqual(direct.x, bridged.x, accuracy: 0.001)
        XCTAssertEqual(direct.y, bridged.y, accuracy: 0.001)
        XCTAssertEqual(direct.z, bridged.z, accuracy: 0.001)
        XCTAssertEqual(direct.w, 1.0, accuracy: 0.001)

        // 2. Scoped `withLockedLookup` returns identical glyph entries as per-glyph `entry(...)`.
        let ctFont = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular) as CTFont
        var chars: [UniChar] = [0x41, 0x42, 0x43]
        var glyphs: [CGGlyph] = [0, 0, 0]
        CTFontGetGlyphsForCharacters(ctFont, &chars, &glyphs, chars.count)
        let batchEntries = renderer.atlas.withLockedLookup { lookup in
            glyphs.map { g in
                lookup.entry(for: g, font: ctFont, scale: 2, fakeBold: false, fakeItalic: false, fontSmoothing: true)
            }
        }
        for (g, batchEntry) in zip(glyphs, batchEntries) {
            let singleEntry = renderer.atlas.entry(for: g, font: ctFont, scale: 2, fakeBold: false, fakeItalic: false, fontSmoothing: true)
            XCTAssertEqual(batchEntry.uvOrigin, singleEntry.uvOrigin)
            XCTAssertEqual(batchEntry.uvSize, singleEntry.uvSize)
            XCTAssertEqual(batchEntry.pixelWidth, singleEntry.pixelWidth)
            XCTAssertEqual(batchEntry.pixelHeight, singleEntry.pixelHeight)
        }

        // 3. Oversized Metal quad buffer (> 4096) shrinks back down after 120 low-utilization frames (< 25%).
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 32, height: 32, mipmapped: false)
        desc.usage = [.renderTarget, .shaderRead]
        desc.storageMode = .shared
        let target = try XCTUnwrap(device.makeTexture(descriptor: desc))
        let queue = try XCTUnwrap(renderer.pipelineCache.commandQueue)
        let pipelines = try renderer.pipelineCache.pipelines(for: .bgra8Unorm)
        let sampleQuad = TerminalMetalSolidQuad(
            origin: SIMD2<Float>(0, 0),
            size: SIMD2<Float>(4, 4),
            color: SIMD4<Float>(1, 1, 1, 1),
            params: .zero
        )
        let spikeSubmission = TerminalMetalFrameSubmission(
            clearColor: MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1),
            viewportWidthPx: 32,
            viewportHeightPx: 32,
            solidQuads: Array(repeating: sampleQuad, count: 6000),
            glyphQuads: []
        )
        let spikeCmd = try XCTUnwrap(queue.makeCommandBuffer())
        XCTAssertTrue(try renderer.encode(submission: spikeSubmission, targetTexture: target, pixelFormat: .bgra8Unorm, commandBuffer: spikeCmd, pipelines: pipelines, bufferSlot: 0))
        let peakCapacity = renderer.solidBufferCapacityForTesting(slot: 0)
        XCTAssertGreaterThanOrEqual(peakCapacity, 6000)

        let smallSubmission = TerminalMetalFrameSubmission(
            clearColor: MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1),
            viewportWidthPx: 32,
            viewportHeightPx: 32,
            solidQuads: Array(repeating: sampleQuad, count: 64),
            glyphQuads: []
        )
        for _ in 0..<119 {
            let cmd = try XCTUnwrap(queue.makeCommandBuffer())
            XCTAssertTrue(try renderer.encode(submission: smallSubmission, targetTexture: target, pixelFormat: .bgra8Unorm, commandBuffer: cmd, pipelines: pipelines, bufferSlot: 0))
        }
        XCTAssertEqual(renderer.solidBufferCapacityForTesting(slot: 0), peakCapacity,
                       "Hysteresis must avoid thrashing before 120 consecutive low-utilization frames")

        let shrinkCmd = try XCTUnwrap(queue.makeCommandBuffer())
        XCTAssertTrue(try renderer.encode(submission: smallSubmission, targetTexture: target, pixelFormat: .bgra8Unorm, commandBuffer: shrinkCmd, pipelines: pipelines, bufferSlot: 0))
        XCTAssertLessThan(renderer.solidBufferCapacityForTesting(slot: 0), peakCapacity,
                          "Buffer must shrink once 120 consecutive frames stay below 25% utilization")
    }

    func testMemoryFootprintOptimizationsDoubleBufferingLazyColorAtlasAndInlineClusters() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal device available")
        }

        // 1. Both Metal host views use double buffering (maximumDrawableCount == 2) instead of triple buffering.
        let metalHost = TerminalMetalHostView(frame: NSRect(x: 0, y: 0, width: 400, height: 240))
        _ = try XCTUnwrap(metalHost.ensureReady(useDisplayP3: false, opaque: true, backingScale: 2))
        XCTAssertEqual(metalHost.maximumDrawableCountForTesting, 2, "TerminalMetalHostView must double-buffer to cut Retina IOSurface footprint by 33%")
        metalHost.releaseDrawables()

        let cursorOverlay = CursorEffectOverlayView(frame: NSRect(x: 0, y: 0, width: 400, height: 240))
        cursorOverlay.enabled = true
        XCTAssertEqual(cursorOverlay.maximumDrawableCountForTesting, 2, "CursorEffectOverlayView must double-buffer to avoid triple-buffered full-window VRAM spikes")
        cursorOverlay.enabled = false

        // 2. Glyph atlas starts with a 1x1 placeholder color texture and only allocates full color atlas on first color glyph;
        //    high-glyph-ID fallback fonts allocate zero fast-table arrays.
        let atlas = try XCTUnwrap(TerminalMetalGlyphAtlas(device: device, monoSize: 256, colorSize: 256))
        XCTAssertFalse(atlas.isColorAtlasAllocatedForTesting)
        XCTAssertEqual(atlas.colorTexture.width, 1)
        XCTAssertEqual(atlas.colorTexture.height, 1)

        let monoFont = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular) as CTFont
        var asciiChar: UniChar = 0x41 // 'A'
        var asciiGlyph: CGGlyph = 0
        XCTAssertTrue(CTFontGetGlyphsForCharacters(monoFont, &asciiChar, &asciiGlyph, 1))
        _ = atlas.entry(for: asciiGlyph, font: monoFont, scale: 2.0, fakeBold: false, fakeItalic: false, fontSmoothing: false)
        XCTAssertFalse(atlas.isColorAtlasAllocatedForTesting, "Mono glyphs must not trigger color atlas allocation")
        XCTAssertEqual(atlas.fontFastTableCountForTesting, 1)

        // Lookup a high glyph ID (>= 256) in a distinct font style: must NOT allocate a 256-slot fast array.
        let boldFont = NSFont.monospacedSystemFont(ofSize: 13, weight: .bold) as CTFont
        _ = atlas.entry(for: CGGlyph(500), font: boldFont, scale: 2.0, fakeBold: false, fakeItalic: false, fontSmoothing: false)
        XCTAssertEqual(atlas.fontFastTableCountForTesting, 1, "Fallback/high-ID glyph lookups must not eagerly allocate fast arrays")

        // Color emoji lazily expands the color atlas to full colorSize x colorSize.
        if let emojiFont = CTFontCreateWithName("AppleColorEmoji" as CFString, 13, nil) as CTFont? {
            let emojiUTF16: [UniChar] = Array("🚀".utf16)
            var emojiGlyphs = [CGGlyph](repeating: 0, count: emojiUTF16.count)
            if CTFontGetGlyphsForCharacters(emojiFont, emojiUTF16, &emojiGlyphs, emojiUTF16.count), emojiGlyphs[0] != 0 {
                let entry = atlas.entry(for: emojiGlyphs[0], font: emojiFont, scale: 2.0, fakeBold: false, fakeItalic: false, fontSmoothing: false)
                XCTAssertTrue(entry.isColor)
                XCTAssertTrue(atlas.isColorAtlasAllocatedForTesting)
                XCTAssertEqual(atlas.colorTexture.width, 256)
                XCTAssertEqual(atlas.colorTexture.height, 256)
            }
        }
        atlas.reset()
        XCTAssertFalse(atlas.isColorAtlasAllocatedForTesting, "Full atlas reset must release color atlas back to 1x1 placeholder")

        // 3. TerminalGlyphShaper stores single-glyph clusters inline without per-cluster heap arrays.
        let shaper = TerminalGlyphShaper(capacity: 32)
        let shape = try XCTUnwrap(shaper.shape("hello world 12345", font: NSFont.monospacedSystemFont(ofSize: 13, weight: .regular), ligatures: true))
        XCTAssertFalse(shape.clusters.isEmpty)
        XCTAssertTrue(shape.clusters.allSatisfy(\.hasInlineSingleGlyph), "Single-glyph clusters must stay inline without heap arrays")
        var visited = 0
        for c in shape.clusters {
            c.forEachGlyph { _, _ in visited += 1 }
        }
        XCTAssertEqual(visited, shape.glyphs.count)

        // 4. Offscreen non-visible windows stay on draw(_:) (wantsUpdateLayer == false) for CG/cacheDisplay compatibility.
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        defer { pane.close() }
        let view = TerminalView(pane: pane)
        let offscreen = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 240), styleMask: [.borderless], backing: .buffered, defer: false)
        offscreen.isReleasedWhenClosed = false
        offscreen.contentView = view
        defer { offscreen.close() }
        XCTAssertFalse(view.wantsUpdateLayer, "Offscreen non-visible windows must keep wantsUpdateLayer == false for cacheDisplay tests")

        // 5. Default glyph atlas starts progressively smaller (1024 mono, 1x1 -> 256 color) and doubles on demand.
        let defaultAtlas = try XCTUnwrap(TerminalMetalGlyphAtlas(device: device))
        XCTAssertEqual(defaultAtlas.monoTexture.width, 1024)
        XCTAssertEqual(defaultAtlas.colorTexture.width, 1)
        if let emojiFont = CTFontCreateWithName("AppleColorEmoji" as CFString, 13, nil) as CTFont? {
            let emojiUTF16: [UniChar] = Array("🚀".utf16)
            var emojiGlyphs = [CGGlyph](repeating: 0, count: emojiUTF16.count)
            if CTFontGetGlyphsForCharacters(emojiFont, emojiUTF16, &emojiGlyphs, emojiUTF16.count), emojiGlyphs[0] != 0 {
                _ = defaultAtlas.entry(for: emojiGlyphs[0], font: emojiFont, scale: 2.0, fakeBold: false, fakeItalic: false, fontSmoothing: false)
                XCTAssertEqual(defaultAtlas.colorTexture.width, 256, "First emoji must expand color atlas to 256x256, not full 1024x1024")
            }
        }
        let growingMono = try XCTUnwrap(TerminalMetalGlyphAtlas(device: device, monoSize: 128, colorSize: 64, initialMonoSize: 64))
        XCTAssertEqual(growingMono.monoTexture.width, 64)
        let growFont = NSFont.monospacedSystemFont(ofSize: 18, weight: .regular) as CTFont
        for scalarValue in UInt32(0x21)...UInt32(0x7E) {
            var ch = UniChar(scalarValue)
            var g: CGGlyph = 0
            if CTFontGetGlyphsForCharacters(growFont, &ch, &g, 1), g != 0 {
                _ = growingMono.entry(for: g, font: growFont, scale: 2.0, fakeBold: false, fakeItalic: false, fontSmoothing: false)
            }
        }
        XCTAssertEqual(growingMono.monoTexture.width, 128, "Mono atlas must double from initialMonoSize to monoMaxSize on overflow")
        growingMono.reset()
        XCTAssertEqual(growingMono.monoTexture.width, 64, "Full atlas reset must shrink back to initialMonoSize")
    }

    @MainActor
    func testLazyRenderStateReleaseRebuildsCleanlyAndPreservesSyncHold() throws {
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh")
        defer { pane.close() }
        tc_terminal_resize(pane.engine, 40, 10)

        // 1. Newly created panes must not eagerly allocate libghostty render state until drawn.
        XCTAssertFalse(pane.hasAllocatedRenderStateForTesting, "Background panes must defer render state allocation until first render")

        feed(pane, "ALPHA_LINE\r\nBETA_LINE")
        XCTAssertFalse(pane.hasAllocatedRenderStateForTesting, "Plain VT writes must not allocate render state on hidden panes")

        // 2. First render allocates render state lazily and extracts expected content.
        var frame = TCRenderFrame()
        XCTAssertTrue(tc_terminal_render_begin(pane.engine, 0, &frame))
        XCTAssertTrue(pane.hasAllocatedRenderStateForTesting)
        XCTAssertEqual(frame.dirty, UInt8(TC_RENDER_DIRTY_FULL.rawValue))
        var extractedRows = 0
        _ = tc_terminal_render_extract_rows(pane.engine, false, &extractedRows) { ctx, _, _, _ in
            ctx!.assumingMemoryBound(to: Int.self).pointee += 1
        }
        XCTAssertGreaterThan(extractedRows, 0)

        // 3. Releasing render state frees libghostty render buffers cleanly, and next render rebuilds full frame.
        pane.releaseRenderState()
        XCTAssertFalse(pane.hasAllocatedRenderStateForTesting, "releaseRenderState must free libghostty render state and scratch buffers")

        XCTAssertTrue(tc_terminal_render_begin(pane.engine, 0, &frame))
        XCTAssertTrue(pane.hasAllocatedRenderStateForTesting)
        XCTAssertEqual(frame.dirty, UInt8(TC_RENDER_DIRTY_FULL.rawValue), "First frame after render-state release must request a full extract")
        extractedRows = 0
        _ = tc_terminal_render_extract_rows(pane.engine, false, &extractedRows) { ctx, _, _, _ in
            ctx!.assumingMemoryBound(to: Int.self).pointee += 1
        }
        XCTAssertGreaterThan(extractedRows, 0)

        // 4. BSU/ESU synchronized output hold on a hidden pane preserves frozen frame during hold,
        //    and releases render state right back once ESU completes.
        pane.releaseRenderState()
        XCTAssertFalse(pane.hasAllocatedRenderStateForTesting)
        feed(pane, "\u{1b}[?2026h\u{1b}[2J\u{1b}[HHIDDEN_AFTER")
        XCTAssertTrue(tc_terminal_render_held(pane.engine), "BSU on a released pane must still freeze the pre-BSU frame")
        XCTAssertTrue(pane.hasAllocatedRenderStateForTesting)
        var viewportLen = 0
        let heldRaw = tc_terminal_viewport_text(pane.engine, &viewportLen)
        let heldText = heldRaw.map { String(decoding: UnsafeBufferPointer(start: UnsafeRawPointer($0).assumingMemoryBound(to: UInt8.self), count: viewportLen), as: UTF8.self) } ?? ""
        if let heldRaw { tc_buffer_free(heldRaw, viewportLen) }
        XCTAssertTrue(heldText.contains("ALPHA_LINE"), "Frozen viewport text during BSU must preserve pre-BSU content")
        XCTAssertFalse(heldText.contains("HIDDEN_AFTER"))

        // Calling releaseRenderState during an active hold must not disrupt the frozen frame.
        pane.releaseRenderState()
        XCTAssertTrue(tc_terminal_render_held(pane.engine))
        XCTAssertTrue(pane.hasAllocatedRenderStateForTesting)

        // ESU releases the hold. The pane is hidden, but its render state stays for the next frame:
        // a TUI sends BSU/ESU with every frame, and freeing here made each one allocate, fill and
        // free the whole state on the main thread.
        feed(pane, "\u{1b}[?2026l")
        XCTAssertFalse(tc_terminal_render_held(pane.engine))
        XCTAssertTrue(tc_terminal_render_state_lingers(pane.engine), "ESU on a released pane keeps the state for the next frame")
        feed(pane, "\u{1b}[?2026h\u{1b}[HNEXT_FRAME")
        XCTAssertFalse(tc_terminal_render_state_lingers(pane.engine), "Not lingering while a hold uses it")
        feed(pane, "\u{1b}[?2026l")
        XCTAssertTrue(tc_terminal_render_state_lingers(pane.engine))

        // Once the frames stop, the pane's timer frees it.
        let delay = TerminalPane.lingeringRenderStateDelay
        TerminalPane.lingeringRenderStateDelay = 0.1
        defer { TerminalPane.lingeringRenderStateDelay = delay }
        feed(pane, "\u{1b}[?2026h\u{1b}[HLAST_FRAME\u{1b}[?2026l")
        waitUntil("the lingering render state is freed after the last frame") { !pane.hasAllocatedRenderStateForTesting }
        XCTAssertFalse(tc_terminal_render_state_lingers(pane.engine))

        // A pane that has been drawn since is no longer released: nothing of it lingers or is freed.
        feed(pane, "\u{1b}[?2026h\u{1b}[HVISIBLE_FRAME\u{1b}[?2026l")
        XCTAssertTrue(tc_terminal_render_state_lingers(pane.engine))
        XCTAssertTrue(tc_terminal_render_begin(pane.engine, 0, &frame))
        XCTAssertFalse(tc_terminal_render_state_lingers(pane.engine))
        tc_terminal_release_lingering_render_state(pane.engine)
        XCTAssertTrue(pane.hasAllocatedRenderStateForTesting, "A drawn pane's render state is not freed as lingering")

        // 5. TerminalView.relinquishPresentation also releases CTerminal render state.
        let view = TerminalView(pane: pane)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 240), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }
        XCTAssertTrue(tc_terminal_render_begin(pane.engine, 0, &frame))
        XCTAssertTrue(pane.hasAllocatedRenderStateForTesting)
        view.relinquishPresentation()
        XCTAssertFalse(pane.hasAllocatedRenderStateForTesting, "relinquishPresentation must release CTerminal render state for background tabs")
    }
}
