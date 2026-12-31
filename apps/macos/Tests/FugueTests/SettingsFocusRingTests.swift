import AppKit
import SwiftUI
import XCTest
@testable import Fugue
import FugueTestDefaults

/// The Terminal's Settings text fields take the keyboard without a focus ring (so no highlight
/// animates in on some pages and not on others): every page, in the Settings window. The shared
/// server settings pages show no fields in a test launch (it has no Fugue Server); theirs, and
/// the scheduled task editor's, are checked with a scratch server in
/// `TerminalHostedSettingsParityTests`.
@MainActor
final class SettingsFocusRingTests: XCTestCase {
    func testSettingsTextFieldsShowNoFocusRing() throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let suite = TestDefaults.name("fugue-settings-focus-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false, sessionStore: WorkspaceSessionStore())
        defer { model.closeAll() }
        var checked = 0
        for page in SettingsPage.allCases {
            let navigation = SettingsNavigation()
            navigation.open(page)
            let window = SettingsWindowChrome.makeWindow(WorkspaceSettingsWindow.self)
            let (host, fields) = show(WorkspaceSettingsView(model: model, navigation: navigation), in: window)
            defer { window.orderOut(nil); window.contentView = nil }
            for field in fields {
                XCTAssertTrue(window.makeFirstResponder(field))
                pump()
                XCTAssertEqual(field.focusRingType, .none, "\(page): \(field.placeholderString ?? field.stringValue) shows no focus ring")
                checked += 1
            }
            _ = host
        }
        XCTAssertGreaterThan(checked, 0, "the Terminal's own pages have text fields to check")
    }

    private func show<V: View>(_ view: V, in window: NSWindow) -> (NSView, [NSTextField]) {
        let size = NSSize(width: 600, height: 1600)
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        host.frame = NSRect(origin: .zero, size: size)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.setFrame(NSRect(origin: NSPoint(x: -30_000, y: -30_000), size: size), display: false)
        window.orderFrontRegardless()
        pump(0.6)
        return (host, editableFields(in: host))
    }

    private func pump(_ seconds: TimeInterval = 0.05) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    }

    private func editableFields(in view: NSView) -> [NSTextField] {
        var out: [NSTextField] = []
        if let field = view as? NSTextField, field.isEditable, !field.isHidden { out.append(field) }
        for subview in view.subviews { out += editableFields(in: subview) }
        return out
    }
}
