import AppKit
import XCTest
@testable import Fugue
import FugueTestDefaults

/// The visible menu bar follows the read-only AX capture of installed
/// reference version 0.1.0 (1853) in `Fixtures/reference-1853/menu.txt` (1758's is kept beside it). Remote/update items and
/// items macOS inserts on its own (Services contents, AutoFill, dictation,
/// window tiling, the window list) are outside this comparison.
final class Baseline1758MenuTests: XCTestCase {
    private struct Entry: Equatable, CustomStringConvertible {
        let depth: Int, title: String, modifiers: Int?
        var description: String { String(repeating: "  ", count: depth) + title + (modifiers.map { " [\($0)]" } ?? "") }
    }
    private static let excluded: Set<String> = [
        "AutoFill", "Contact…", "Passwords…", "Credit Card…", "Start Dictation…", "Fugue Agents", "Fugue Server Settings…", "Pair Mobile Device…",
        "Emoji & Symbols", "Enter Full Screen", "Minimize All", "Zoom All", "Fill", "Center", "Move & Resize", "Full Screen Tile",
        "Remove Window from Set", "Arrange in Front"
    ]

    private func reference() throws -> [Entry] {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "menu", withExtension: "txt", subdirectory: "Fixtures/reference-1853"))
        var result: [Entry] = []
        var skipDepth: Int?
        var inWindowList = false
        for line in try String(contentsOf: url, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false) {
            guard !line.isEmpty else { continue }
            if line.hasPrefix("== ") {
                let title = String(line.dropFirst(3))
                result.append(Entry(depth: 0, title: title, modifiers: nil)); skipDepth = nil; inWindowList = false; continue
            }
            let indent = line.prefix { $0 == " " }.count
            let depth = (indent - 2) / 4 + 1
            if let skip = skipDepth, depth > skip { continue }
            skipDepth = nil
            var text = line.trimmingCharacters(in: .whitespaces)
            var modifiers: Int?
            if let open = text.range(of: " [", options: .backwards), text.hasSuffix("]") {
                let inside = text[open.upperBound..<text.index(before: text.endIndex)]
                modifiers = Int(inside.split(separator: ":", maxSplits: 1).first ?? "")
                text = String(text[..<open.lowerBound])
            }
            if result.last(where: { $0.depth == 0 })?.title == "Window", text == "Bring All to Front" { inWindowList = true }
            if inWindowList, text != "Bring All to Front", text != "---" { continue }
            if Self.excluded.contains(text) || (result.last(where: { $0.depth == 0 })?.title == "Fugue" && depth > 1) {
                skipDepth = depth; continue
            }
            result.append(Entry(depth: depth, title: text, modifiers: modifiers))
        }
        return Self.normalized(result)
    }

    private static func normalized(_ entries: [Entry]) -> [Entry] {
        // Removing items can leave separators at a menu's ends or doubled; compare structure only.
        var output: [Entry] = []
        for entry in entries {
            if entry.title == "---" {
                if let last = output.last, last.title != "---", last.depth == entry.depth { output.append(entry) }
                continue
            }
            if let last = output.last, last.title == "---", last.depth > entry.depth { output.removeLast() }
            output.append(entry)
        }
        if output.last?.title == "---" { output.removeLast() }
        return output
    }

    private func fugue(_ menu: NSMenu, depth: Int = 1) -> [Entry] {
        var result: [Entry] = []
        // Option alternates (New Session on Host…) are not in the reference app's AX capture either.
        for item in menu.items where !item.isHidden && !item.isAlternate {
            if item.isSeparatorItem { result.append(Entry(depth: depth, title: "---", modifiers: nil)); continue }
            if Self.excluded.contains(item.title) { continue }
            var modifiers: Int?
            if !item.keyEquivalent.isEmpty {
                let flags = item.keyEquivalentModifierMask
                modifiers = (flags.contains(.shift) ? 1 : 0) | (flags.contains(.option) ? 2 : 0) |
                    (flags.contains(.control) ? 4 : 0) | (flags.contains(.command) ? 0 : 8)
            }
            result.append(Entry(depth: depth, title: item.title, modifiers: modifiers))
            if let submenu = item.submenu, item.title != "Services" { result += fugue(submenu, depth: depth + 1) }
        }
        return result
    }

    func testVisibleMenuBarMatchesBaseline1758() throws {
        let suite = TestDefaults.name("fugue-reference-1758-menu-\(UUID().uuidString)")
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        _ = NSApplication.shared
        let previousMenu = NSApp.mainMenu, previousWindowsMenu = NSApp.windowsMenu
        defer { defaults.removeTestSuite(named: suite); NSApp.mainMenu = previousMenu; NSApp.windowsMenu = previousWindowsMenu }
        let delegate = AppDelegate()
        delegate.preferencesOverride = defaults
        delegate.buildMenu()
        let menu = try XCTUnwrap(NSApp.mainMenu)
        var actual: [Entry] = []
        for (index, item) in menu.items.enumerated() {
            actual.append(Entry(depth: 0, title: index == 0 ? "Fugue" : item.title, modifiers: nil))
            if let submenu = item.submenu { actual += fugue(submenu) }
        }
        let expected = try reference()
        let lhs = Self.normalized(actual).map(\.description), rhs = expected.map(\.description)
        XCTAssertEqual(lhs, rhs, "\n--- Fugue\n" + lhs.joined(separator: "\n") + "\n--- Build 1758\n" + rhs.joined(separator: "\n"))
    }

    func testDefaultBindingsCoverBaseline1758Keymap() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "default-bindings", withExtension: "json", subdirectory: "Fixtures/reference-1853"))
        let bindings = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]])
        let remote: Set<String> = []
        var unmapped: [String] = []
        for binding in bindings {
            guard let action = binding["action"] as? String, !remote.contains(action) else { continue }
            let mapped = ShortcutFileReference.names[action] != nil || action.hasPrefix("pane.focus.") || action.hasPrefix("pane.move.") ||
                action == "client.tab.goto" || action == "pane.send_key" || action == "client.window.fullscreen.toggle"
            if !mapped { unmapped.append(action) }
        }
        XCTAssertEqual(unmapped, [])
    }
}

/// Settings › Shortcuts lists the sections and titles of reference app 1758
/// (`Fixtures/reference-1758/settings-Shortcuts-list.txt`), less remote/update actions.
final class Baseline1758ShortcutCatalogTests: XCTestCase {
    private static let remote: Set<String> = ["Pair Device with QR Code…", "Restart Server…", "Open Session on Web…"]
    func testCatalogMatchesBaselineShortcutList() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "settings-Shortcuts-list", withExtension: "txt", subdirectory: "Fixtures/reference-1758"))
        var expected: [(String, [String])] = []
        var skipping = false
        for line in try String(contentsOf: url, encoding: .utf8).split(separator: "\n") {
            if line.hasPrefix("[AXHeading] ") {
                let title = String(line.dropFirst(12)); skipping = title == "Host"
                if !skipping { expected.append((title, [])) }
            } else if !skipping, line.hasPrefix("[AXStaticText] "), !expected.isEmpty {
                let text = String(line.dropFirst(15))
                guard !text.hasPrefix("index:"), !text.hasPrefix("key:"), !text.hasPrefix("Works from any app"), !Self.remote.contains(text) else { continue }
                expected[expected.count - 1].1.append(text)
            }
        }
        _ = NSApplication.shared
        let suite = TestDefaults.name("fugue-reference-1758-catalog-\(UUID().uuidString)")
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        let previousMenu = NSApp.mainMenu, previousWindowsMenu = NSApp.windowsMenu
        defer { defaults.removeTestSuite(named: suite); NSApp.mainMenu = previousMenu; NSApp.windowsMenu = previousWindowsMenu }
        let delegate = AppDelegate(); delegate.preferencesOverride = defaults; delegate.buildMenu()
        let controller = try XCTUnwrap(delegate.shortcutController)
        let titles = Dictionary(controller.actions.map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })
        let actual: [(String, [String])] = ShortcutCatalog.sections.map { section in
            (section.title, section.items.flatMap { item -> [String] in
                switch item {
                case .action(let id, let title, _): return [title ?? titles[id] ?? "<missing \(id)>"]
                case .argumentsOnly(let title): return [title]
                case .group(let title, let variants): return [title] + variants.filter { !$0.readOnly }.map(\.argument)
                }
            })
        }
        XCTAssertEqual(actual.map(\.0), expected.map(\.0))
        for (lhs, rhs) in zip(actual, expected) { XCTAssertEqual(lhs.1, rhs.1, lhs.0) }
        for item in ShortcutCatalog.sections.flatMap(\.items) {
            if case .action(let id, _, _) = item { XCTAssertNotNil(titles[id], "Catalog action \(id) has no native action") }
        }
    }
}
