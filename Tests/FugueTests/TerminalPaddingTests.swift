import AppKit
import CTerminal
import XCTest
@testable import Fugue
import FugueTestDefaults

final class TerminalPaddingTests: XCTestCase {
    struct Reference: Decodable {
        struct Sample: Decodable { let name: String; let expected: [String: String] }
        let labels: [String], defaultColor: String, cases: [Sample]
        let tolerance8Bit: Double
    }
    override func setUp() { super.setUp(); _ = NSApplication.shared; NSApp.setActivationPolicy(.prohibited) }
    func testSourceModeMatrixReachesNativePixelsWithoutChangingTheTerminal() throws {
        let file = try XCTUnwrap(Bundle.module.url(forResource: "reference-padding-1696", withExtension: "json", subdirectory: "Fixtures"))
        let reference = try JSONDecoder().decode(Reference.self, from: Data(contentsOf: file))
        XCTAssertEqual(TerminalPaddingColor.allCases.map(\.label), reference.labels)
        XCTAssertEqual(TerminalPaddingPreferences.standard.color.rawValue, reference.defaultColor)
        XCTAssertEqual(reference.cases.count, 15)
        let pane = try TerminalPane(cwd: "/tmp", shell: "/usr/bin/true"), view = TerminalView(pane: pane)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 300), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = view
        defer { pane.close(); window.close() }
        let end = Date().addingTimeInterval(3)
        while pane.exited == nil, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertNotNil(pane.exited)
        var state = TCScrollbar(); XCTAssertTrue(tc_terminal_scrollbar(pane.engine, &state))
        let rows = Int(state.visible), cell = view.cellRect(0, 0)
        let columns = Int((view.bounds.width - cell.minX * 2) / cell.width)
        let engine = pane.engine, identity = ObjectIdentifier(view), metrics = view.cellRect(0, 0).size
        for sample in reference.cases {
            let mode = try XCTUnwrap(TerminalPaddingColor.allCases.first { $0.label.replacingOccurrences(of: " ", with: "-") == sample.name.split(separator: "-").dropLast().joined(separator: "-") })
            let scene = try XCTUnwrap(sample.name.split(separator: "-").last).description
            view.paddingPreferences.color = mode
            var text = "\u{1b}c" + (scene == "alternate" ? "\u{1b}[?1049h" : "") + "\u{1b}[?25l\u{1b}[2J\u{1b}[H"
            for (row, label) in [(1, "TOP"), (rows, "BOT")] {
                text += "\u{1b}[\(row);1H"
                if scene == "prompt" { text += "\u{1b}]133;A\u{7}" }
                text += "\u{1b}[48;2;101;67;33m"
                if ["full", "powerline", "prompt"].contains(scene) { text += "\u{1b}[2K" }
                text += label + "     "
                if scene == "powerline" { text += "\u{1b}[\(row);20H\u{e0b0}" }
                if scene == "prompt" { text += "\u{1b}]133;B\u{7}\u{1b}]133;C\u{7}" }
                text += "\u{1b}[0m"
            }
            text += "\u{1b}[7;1H\u{1b}[48;2;18;52;86m  \u{1b}[0m\u{1b}[7;\(columns - 1)H\u{1b}[48;2;24;128;64m  \u{1b}[0m"
            let bytes = Array(text.utf8); tc_terminal_write(pane.engine, bytes, bytes.count)
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            func pixel(_ point: NSPoint) throws -> [CGFloat] {
                let color = try XCTUnwrap(bitmap.colorAt(x: Int(point.x * CGFloat(bitmap.pixelsWide) / view.bounds.width), y: Int(point.y * CGFloat(bitmap.pixelsHigh) / view.bounds.height)))
                return [color.redComponent, color.greenComponent, color.blueComponent]
            }
            let x = cell.minX + 3.5 * cell.width, y = cell.minY + 6.5 * cell.height
            let points: [String: NSPoint] = [
                "top": .init(x: x, y: cell.minY / 2),
                "bottom": .init(x: x, y: (cell.minY + CGFloat(rows) * cell.height + view.bounds.height) / 2),
                "left": .init(x: cell.minX / 2, y: y),
                "right": .init(x: (cell.minX + CGFloat(columns) * cell.width + view.bounds.width) / 2, y: y),
                "brown": .init(x: x, y: cell.midY), "default": .init(x: x, y: cell.minY + 10.5 * cell.height),
                "blue": .init(x: cell.midX, y: y), "green": .init(x: cell.minX + (CGFloat(columns) - 0.5) * cell.width, y: y)]
            for (edge, target) in sample.expected {
                let actual = try pixel(try XCTUnwrap(points[edge])), expected = try pixel(try XCTUnwrap(points[target]))
                for component in 0..<3 { XCTAssertEqual(actual[component], expected[component], accuracy: reference.tolerance8Bit / 255, "\(sample.name) \(edge)") }
            }
            XCTAssertEqual(pane.engine, engine); XCTAssertEqual(ObjectIdentifier(view), identity); XCTAssertEqual(view.cellRect(0, 0).size, metrics)
        }
    }
    func testSharedPreferencesPersistAndClosedModelsRejectChanges() throws {
        let name = TestDefaults.name("fugue-padding-" + UUID().uuidString), defaults = try XCTUnwrap(TestDefaults.suite(name))
        defer { defaults.removeTestSuite(named: name) }
        let first = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false), second = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { first.closeAll(); second.closeAll() }
        first.terminalPadding.color = .background
        RunLoop.main.run(until: Date().addingTimeInterval(0.04))
        XCTAssertEqual(second.terminalPadding, first.terminalPadding)
        XCTAssertEqual(TerminalPaddingPreferences.load(defaults), first.terminalPadding)
        let saved = defaults.data(forKey: "terminalPadding")
        first.closeAll(); first.terminalPadding.color = .extendAlways
        XCTAssertEqual(defaults.data(forKey: "terminalPadding"), saved)
    }
}
