import AppKit
import XCTest
@testable import Fugue

final class WindowMetadataTests: XCTestCase {
    private var shell: String?
    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        shell = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/sh", 1)
    }
    override func tearDown() {
        if let shell { setenv("SHELL", shell, 1) } else { unsetenv("SHELL") }
        super.tearDown()
    }
    func testTitleRebindsToActivePaneAndCustomLabelSurvivesMetadataUpdates() throws {
        let window = WorkspaceWindow(directory: "/tmp")
        defer { window.close() }
        let model = window.model
        let defaultName = model.workspaceName
        XCTAssertTrue(WorkspaceSlug.isValidDefault(defaultName))
        let firstTab = try XCTUnwrap(model.selectedTab)
        let first = try XCTUnwrap(model.focusedPane)
        first.title = "editor"; first.cwd = "/tmp/alpha"
        XCTAssertEqual(window.title, "editor /tmp/alpha - \(defaultName)")
        model.newTab(cwd: "/tmp")
        let second = try XCTUnwrap(model.focusedPane)
        second.title = "build"; second.cwd = "/tmp/beta"
        let activeTitle = window.title
        first.title = "inactive"; first.cwd = "/tmp/gamma"
        XCTAssertEqual(window.title, activeTitle, "Inactive publishers must not overwrite the active window title")
        model.selectTab(firstTab)
        XCTAssertEqual(window.title, "inactive /tmp/gamma - \(defaultName)")
        let index = try XCTUnwrap(model.tabs.firstIndex(where: { $0.id == firstTab }))
        model.tabs[index].label = "Pinned label"
        first.title = "updated"; first.cwd = "/tmp/delta"
        XCTAssertEqual(window.title, "Pinned label - \(defaultName)")
        model.renameTab()
        model.submitTabRename()
        XCTAssertEqual(window.title, "updated /tmp/delta - \(defaultName)", "Restoring the default uses current emitted metadata")
    }
    func testAPulledOutWindowTitlesItselfAndStopsObservingItsPaneWhenClosed() throws {
        let delegate = AppDelegate()
        delegate.newWindow(nil)
        defer { for window in Array(delegate.windows) { window.close() } }
        let source = try XCTUnwrap(delegate.windows.first)
        let resident = try XCTUnwrap(source.model.focusedPane)
        resident.title = "resident"; resident.cwd = "/tmp/resident"
        let pane = try XCTUnwrap(source.model.newTab(cwd: "/tmp"))
        source.model.presentTab()
        let destination = try XCTUnwrap(delegate.windows.last)
        XCTAssertFalse(source === destination)
        pane.title = "moved"; pane.cwd = "/tmp/moved"
        XCTAssertTrue(destination.title.hasPrefix("moved /tmp/moved - "), "The new window follows the terminal it received")
        XCTAssertTrue(source.title.hasPrefix("resident /tmp/resident - "), "The old window shows what it still holds")
        destination.model.tabs[0].label = "Separated label"
        XCTAssertTrue(destination.title.hasPrefix("Separated label - "))
        XCTAssertTrue(source.title.hasPrefix("resident /tmp/resident - "))
        destination.close()
        let closedTitle = destination.title
        pane.title = "after close"
        XCTAssertEqual(destination.title, closedTitle, "Closing a window must cancel its metadata observation")
    }
}
