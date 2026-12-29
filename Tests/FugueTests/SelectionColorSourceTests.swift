import AppKit
import CTerminal
import XCTest
@testable import Fugue
import FugueTestDefaults

final class SelectionColorSourceTests: XCTestCase {
    struct Reference: Decodable {
        struct Colors: Decodable { let foreground: [UInt32], background: [UInt32] }
        struct Sample: Decodable {
            struct Style: Decodable { let style, group: String; let foreground, background: [UInt32] }
            let name: String; let styles: [Style]
        }
        let labels: [String], baseColors: [String: Colors], theme: Colors, samples: [Sample]
        let tolerance8Bit: UInt32
    }
    private func reference() throws -> Reference {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "reference-selection-colors-1696", withExtension: "json", subdirectory: "Fixtures"))
        return try JSONDecoder().decode(Reference.self, from: Data(contentsOf: url))
    }
    private func rgb(_ values: [UInt32]) -> UInt32 { values[0] << 16 | values[1] << 8 | values[2] }
    private func source(_ name: String) throws -> TerminalSelectionColorSource {
        try XCTUnwrap(TerminalSelectionColorSource.allCases.first { $0.label.replacingOccurrences(of: " ", with: "-") == name })
    }
    override func setUp() { super.setUp(); _ = NSApplication.shared; NSApp.setActivationPolicy(.prohibited) }
    func testAllSourceColorPairsResolveBeforeFaintAndContrastCorrection() throws {
        let reference = try reference(), contrast = TerminalColorContrast()
        XCTAssertEqual(TerminalSelectionColorSource.allCases.map(\.label), reference.labels)
        for sample in reference.samples {
            for expected in sample.styles {
                let base = try XCTUnwrap(reference.baseColors[expected.group])
                var foreground = rgb(base.foreground), background = rgb(base.background)
                if expected.style == "inverse" { swap(&foreground, &background) }
                if sample.name != "unselected" {
                    let names = sample.name.components(separatedBy: "__")
                    let ink = try source(names[0]).resolve(theme: rgb(reference.theme.foreground), foreground: foreground, background: background)
                    let fill = try source(names[1]).resolve(theme: rgb(reference.theme.background), foreground: foreground, background: background)
                    foreground = ink; background = fill
                }
                let actual = contrast.foreground(foreground, over: background, faint: expected.style == "faint", improveContrast: true)
                for (index, shift) in [UInt32(16), 8, 0].enumerated() {
                    XCTAssertLessThanOrEqual(abs(Int((actual >> shift) & 255) - Int(expected.foreground[index])), Int(reference.tolerance8Bit), "\(sample.name) \(expected.style) \(expected.group)")
                    XCTAssertEqual((background >> shift) & 255, expected.background[index])
                }
            }
        }
    }
    func testLegacyV1FlagsAndSharedChoicesSurviveRecoveryAndPersistence() throws {
        let name = TestDefaults.name("fugue-selection-colors-" + UUID().uuidString), defaults = try XCTUnwrap(TestDefaults.suite(name))
        defer { defaults.removeTestSuite(named: name) }
        defaults.set(Data("{\"format\":\"fugue-terminal-selection-v1\",\"copyOnSelection\":true,\"roundedCorners\":false}".utf8), forKey: "terminalSelection")
        let legacy = TerminalSelectionPreferences.load(defaults)
        XCTAssertTrue(legacy.copyOnSelection); XCTAssertFalse(legacy.roundedCorners)
        XCTAssertEqual(legacy.foreground, .theme); XCTAssertEqual(legacy.background, .theme)
        let first = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false), second = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { first.closeAll(); second.closeAll() }
        first.selectionPreferences.foreground = .cellBackground; first.selectionPreferences.background = .cellForeground
        RunLoop.main.run(until: Date().addingTimeInterval(0.04))
        XCTAssertEqual(second.selectionPreferences, first.selectionPreferences)
        XCTAssertTrue(second.selectionPreferences.copyOnSelection); XCTAssertFalse(second.selectionPreferences.roundedCorners)
        XCTAssertEqual(TerminalSelectionPreferences.load(defaults), first.selectionPreferences)
    }
    func testAllNineSelectionPairsAndFaintStylesReachTheNativeBitmapWithoutChangingText() throws {
        let reference = try reference(), pane = try TerminalPane(cwd: "/tmp", shell: "/usr/bin/true"), view = TerminalView(pane: pane)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 300), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = view; defer { pane.close(); window.close() }
        let end = Date().addingTimeInterval(3)
        while pane.exited == nil, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertNotNil(pane.exited)
        var text = "\u{1b}c\u{1b}[?25l\u{1b}[2J\u{1b}[H"
        for (row, flags) in [(1, ""), (3, "7;"), (5, "2;")] {
            text += "\u{1b}[\(row);1H\u{1b}[\(flags)38;2;0;102;34;48;2;255;238;221mMMMMMMMM\u{1b}[0m \u{1b}[\(flags)38;2;255;214;74;48;2;23;56;93mMMMMMMMM\u{1b}[0m"
        }
        // Match the source's final marker: all sampled M cells are inside the
        // selection, not at its rounded end where the old background remains.
        text += "\u{1b}[12;20HSELECT_COLOR_REFERENCE"
        let bytes = Array(text.utf8); tc_terminal_write(pane.engine, bytes, bytes.count)
        let engine = pane.engine, identity = ObjectIdentifier(view), metrics = view.cellRect(0, 0).size
        var selectedText: String?
        for sample in reference.samples {
            if sample.name != "unselected" {
                let names = sample.name.components(separatedBy: "__")
                view.selectionPreferences.foreground = try source(names[0]); view.selectionPreferences.background = try source(names[1])
                view.selectAll(nil)
                if let selectedText { XCTAssertEqual(view.selectionText(), selectedText) } else { selectedText = view.selectionText() }
            }
            let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds)); view.cacheDisplay(in: view.bounds, to: image)
            let sx = CGFloat(image.pixelsWide) / view.bounds.width, sy = CGFloat(image.pixelsHigh) / view.bounds.height
            for expected in sample.styles {
                let row = expected.style == "normal" ? 0 : expected.style == "inverse" ? 2 : 4, column = expected.group == "green" ? 0 : 9
                let cell = view.cellRect(column, row)
                var counts: [UInt32: Int] = [:]
                for y in Int(cell.minY * sy)..<Int(cell.maxY * sy) {
                    for x in Int(cell.minX * sx)..<Int((cell.minX + cell.width * 8) * sx) {
                        let color = try XCTUnwrap(image.colorAt(x: x, y: y))
                        let components = [color.redComponent, color.greenComponent, color.blueComponent].map { UInt32(min(255, max(0, ($0 * 255).rounded()))) }
                        counts[rgb(components), default: 0] += 1
                    }
                }
                let background = try XCTUnwrap(counts.max { $0.value < $1.value }?.key)
                func distance(_ value: UInt32) -> Int { [UInt32(16), 8, 0].reduce(0) { sum, shift in let delta = Int((value >> shift) & 255) - Int((background >> shift) & 255); return sum + delta * delta } }
                let foreground = try XCTUnwrap(counts.filter { $0.value >= 4 }.keys.max { distance($0) < distance($1) })
                for (actual, wanted) in [(foreground, expected.foreground), (background, expected.background)] {
                    for (index, shift) in [UInt32(16), 8, 0].enumerated() { XCTAssertLessThanOrEqual(abs(Int((actual >> shift) & 255) - Int(wanted[index])), Int(reference.tolerance8Bit), "\(sample.name) \(expected.style) \(expected.group)") }
                }
            }
            XCTAssertEqual(pane.engine, engine); XCTAssertEqual(ObjectIdentifier(view), identity); XCTAssertEqual(view.cellRect(0, 0).size, metrics)
        }
    }
}
