import AppKit
import CTerminal
import XCTest
@testable import Fugue
import FugueTestDefaults

final class ApplicationLinkTests: XCTestCase {
    func testGlobalPoliciesOverrideScopedApprovalsAndRecheckAQueuedDecision() throws {
        let (defaults, suite) = try defaults(); defer { defaults.removeTestSuite(named: suite) }
        let controller = ApplicationLinkController(defaults: defaults)
        var opened = 0, preferences = TerminalBehaviorPreferences.standard
        func policy(_ value: ApplicationLinkPolicy) throws {
            preferences.applicationLinks = value
            defaults.set(try JSONEncoder().encode(preferences), forKey: "terminalBehavior")
        }
        let target = try request { opened += 1 }
        try policy(.alwaysOpen); controller.request(target)
        XCTAssertEqual(opened, 1); XCTAssertNil(controller.notice)
        XCTAssertNil(defaults.object(forKey: ApplicationLinkController.approvalKey), "Global Always Open does not create a per-app grant")
        try policy(.askFirst); controller.request(target); controller.open(always: true)
        XCTAssertEqual(opened, 2)
        try policy(.neverOpen); controller.request(target); controller.open(always: true)
        XCTAssertEqual(opened, 2); XCTAssertNil(controller.notice)
        controller.forgetApprovals(); try policy(.askFirst); controller.request(target)
        XCTAssertNotNil(controller.notice)
        try policy(.neverOpen); controller.open(always: true)
        XCTAssertEqual(opened, 2); XCTAssertTrue(controller.approvals.isEmpty)
        try policy(.alwaysOpen)
        controller.request(try request(validate: { false }) { opened += 100 })
        XCTAssertEqual(opened, 2, "Always Open still rejects a stale output/receiver/pane")
    }
    private func defaults() throws -> (UserDefaults, String) {
        let suite = TestDefaults.name("fugue-application-links-" + UUID().uuidString)
        return (try XCTUnwrap(TestDefaults.suite(suite)), suite)
    }
    private func request(_ address: String = "vscode://file/private/tmp", application: String = "/Applications/Editor.app",
                         validate: @escaping () -> Bool = { true }, open: @escaping () -> Void) throws -> ApplicationLinkRequest {
        ApplicationLinkRequest(paneID: UUID(), target: try XCTUnwrap(TerminalLink.validated(address)),
                               application: URL(fileURLWithPath: application), validate: validate, open: open)
    }
    func testNoticeWaitsForDecisionAndOneShotOpenDoesNotPersist() throws {
        let (defaults, suite) = try defaults()
        defer { defaults.removeTestSuite(named: suite) }
        let controller = ApplicationLinkController(defaults: defaults)
        var opened = 0
        let action = try request { opened += 1 }
        controller.request(action)
        XCTAssertEqual(controller.notice?.title, "Open link in Editor.app?")
        XCTAssertEqual(opened, 0)
        controller.open()
        controller.open()
        XCTAssertEqual(opened, 1, "A repeated button action cannot open the request twice")
        XCTAssertNil(defaults.object(forKey: ApplicationLinkController.approvalKey))
        controller.request(action)
        XCTAssertNotNil(controller.notice)
        controller.dismiss()
        controller.open()
        XCTAssertEqual(opened, 1)
        let replacement = try request("vscode://file/private/other") { opened += 10 }
        controller.request(action)
        controller.request(replacement)
        controller.open(requestID: action.id, always: true)
        controller.dismiss(requestID: action.id)
        XCTAssertEqual(controller.notice?.id, replacement.id, "A fading old notice cannot act on its replacement")
        XCTAssertEqual(opened, 1)
        controller.open(requestID: replacement.id)
        XCTAssertEqual(opened, 11)
    }
    func testAlwaysOpenIsScopedToSchemeAndReceiverSharedAcrossWindowsAndRevocable() throws {
        let (defaults, suite) = try defaults()
        defer { defaults.removeTestSuite(named: suite) }
        let first = ApplicationLinkController(defaults: defaults)
        let second = ApplicationLinkController(defaults: defaults)
        var opened = 0
        let action = try request { opened += 1 }
        first.request(action); first.open(always: true)
        XCTAssertEqual(opened, 1)
        second.request(action)
        XCTAssertNil(second.notice)
        XCTAssertEqual(opened, 2)
        second.request(try request(application: "/Applications/Other.app") { opened += 1 })
        XCTAssertNotNil(second.notice, "Changing the receiving app must not reuse the old approval")
        second.dismiss()
        second.request(try request("other-editor://file/private/tmp") { opened += 1 })
        XCTAssertNotNil(second.notice, "Approval does not extend to another scheme")
        second.dismiss()
        first.forgetApprovals()
        second.request(action)
        XCTAssertNotNil(second.notice, "A different live window must reload revoked preferences")
        XCTAssertEqual(opened, 2)
    }
    func testInvalidatedNoticeCannotOpenOrSaveAnApproval() throws {
        let (defaults, suite) = try defaults()
        defer { defaults.removeTestSuite(named: suite) }
        let controller = ApplicationLinkController(defaults: defaults)
        var valid = true, opened = 0
        controller.request(try request(validate: { valid }) { opened += 1 })
        valid = false
        controller.open(always: true)
        XCTAssertEqual(opened, 0)
        XCTAssertTrue(controller.approvals.isEmpty)
        XCTAssertNil(controller.notice)
    }
    func testNativeClickKeepsFocusAndRechecksOutputReceiverAndTabAtAcceptance() throws {
        _ = NSApplication.shared
        let previousShell = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
        defer { if let previousShell { setenv("SHELL", previousShell, 1) } else { unsetenv("SHELL") } }
        let (defaults, suite) = try defaults()
        defer { defaults.removeTestSuite(named: suite) }
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults)
        let window = WorkspaceWindow(model: model)
        defer { window.close() }
        let pane = try XCTUnwrap(model.focusedPane)
        var opened: [URL] = []
        var application: URL? = URL(fileURLWithPath: "/Applications/Editor.app")
        let view = TerminalView(pane: pane, openURL: { opened.append($0); return true },
                                applicationForURL: { _ in application })
        window.contentView = view
        window.makeKeyAndOrderFront(nil)
        func feed(_ address: String) {
            let bytes = Array("\u{1b}[2J\u{1b}[H\u{1b}]8;;\(address)\u{7}editor\u{1b}]8;;\u{7}".utf8)
            tc_terminal_write(pane.engine, bytes, bytes.count)
        }
        func click() throws {
            let rect = view.cellRect(1, 0)
            for type: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: type,
                    location: view.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil),
                    modifierFlags: .command, timestamp: 1, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                if type == .leftMouseDown { view.mouseDown(with: event) } else { view.mouseUp(with: event) }
            }
        }
        feed("vscode://file/private/tmp")
        try click()
        XCTAssertNotNil(model.applicationLinks.notice)
        XCTAssertNil(window.attachedSheet)
        XCTAssertTrue(window.firstResponder === view)
        XCTAssertTrue(opened.isEmpty)
        feed("vscode://file/private/changed")
        model.applicationLinks.open(always: true)
        XCTAssertTrue(opened.isEmpty)
        XCTAssertTrue(model.applicationLinks.approvals.isEmpty)
        feed("vscode://file/private/tmp")
        try click()
        application = URL(fileURLWithPath: "/Applications/Other.app")
        model.applicationLinks.open(always: true)
        XCTAssertTrue(opened.isEmpty)
        XCTAssertTrue(model.applicationLinks.approvals.isEmpty)
        application = nil
        try click()
        XCTAssertNil(model.applicationLinks.notice, "An unregistered protocol has no receiving app to approve")
        application = URL(fileURLWithPath: "/Applications/Editor.app")
        try click()
        model.applicationLinks.open()
        XCTAssertEqual(opened.map(\.absoluteString), ["vscode://file/private/tmp"])
        try click()
        model.newTab(cwd: "/tmp")
        XCTAssertNil(model.applicationLinks.notice)
        model.applicationLinks.open(always: true)
        XCTAssertEqual(opened.count, 1)
        let dismiss = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: [.command, .shift], timestamp: 1, windowNumber: window.windowNumber,
            context: nil, characters: ">", charactersIgnoringModifiers: ">", isARepeat: false, keyCode: 47))
        XCTAssertTrue(window.performKeyEquivalent(with: dismiss), "Dismiss is consumed even with no notice")
    }
}
