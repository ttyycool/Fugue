import AppKit
import SwiftUI
import XCTest
@testable import Fugue
import FugueTestDefaults

private struct PillGlobalFrameKey: PreferenceKey {
    static let defaultValue = CGRect.zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) { value = nextValue() }
}

final class NativeTabStripTests: XCTestCase {
    override func setUp() {
        super.setUp(); _ = NSApplication.shared
        if ProcessInfo.processInfo.environment["FUGUE_BACKGROUND_FIXTURE"] == "1" { _ = NSApp.setActivationPolicy(.prohibited) }
    }
    override func tearDown() {
        let drained = expectation(description: "Tab-strip fixture PTYs reaped")
        PTYShutdown.shared.whenFinished { drained.fulfill() }; wait(for: [drained], timeout: 5)
        super.tearDown()
    }
    private func present(_ window: NSWindow) {
        if ProcessInfo.processInfo.environment["FUGUE_BACKGROUND_FIXTURE"] == "1" { window.contentView?.layoutSubtreeIfNeeded() }
        else { window.makeKeyAndOrderFront(nil) }
    }
    func testVerticalSelectionManualBrowseResizeAndCollapseUseLogicalDocumentOffsets() {
        let view = NativeTabStripView(), id = UUID()
        view.setVertical(true); view.frame = NSRect(x: 0, y: 0, width: 240, height: 200); view.select(id)
        view.updateGeometry(TabStripContentGeometry(width: 240, height: 800, selectedID: id, selectedFrame: NSRect(x: 9, y: 500, width: 222, height: 32)))
        func offset() -> CGFloat { view.host.isFlipped ? view.contentView.bounds.minY : view.host.frame.height - view.contentView.bounds.maxY }
        XCTAssertEqual(offset() + view.contentView.bounds.height, 532, accuracy: 0.01)
        view.setFrameSize(NSSize(width: 240, height: 150))
        XCTAssertEqual(offset() + view.contentView.bounds.height, 532, accuracy: 0.01)
        let y = view.host.isFlipped ? CGFloat(100) : view.host.frame.height - view.contentView.bounds.height - 100
        view.contentView.scroll(to: NSPoint(x: 0, y: y)); view.reflectScrolledClipView(view.contentView)
        view.updateGeometry(TabStripContentGeometry(width: 240, height: 1000, selectedID: id, selectedFrame: NSRect(x: 9, y: 700, width: 222, height: 32)))
        XCTAssertEqual(offset(), 100, accuracy: 0.01)
        view.select(nil); view.updateGeometry(TabStripContentGeometry(width: 240, height: 26))
        XCTAssertEqual(offset(), 0, accuracy: 0.01)
        XCTAssertEqual(view.host.frame.height, view.contentView.bounds.height, accuracy: 0.01)
    }
    func testHostedVerticalDocumentMeasuresAndRevealsItsActualSelectedRow() throws {
        let ids = (0..<20).map { _ in UUID() }, selected = UUID()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 240, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: NativeTabStrip(selectedID: selected, dark: false, tabOrder: ids + [selected], vertical: true) {
            VStack(spacing: 0) {
                ForEach(ids + [selected], id: \.self) { id in
                    Text("Row").frame(width: 222, height: 32).background {
                        if id == selected { GeometryReader { geometry in
                            Color.clear.preference(key: TabStripContentGeometryKey.self,
                                value: TabStripContentGeometry(selectedID: id, selectedFrame: geometry.frame(in: .named("workspace-tab-document"))))
                        } }
                    }
                }
            }.frame(width: 240).background { GeometryReader { geometry in
                Color.clear.preference(key: TabStripContentGeometryKey.self,
                    value: TabStripContentGeometry(width: geometry.size.width, height: geometry.size.height))
            } }
        })
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        present(window)
        func find(_ view: NSView) -> NativeTabStripView? {
            if let strip = view as? NativeTabStripView { return strip }
            return view.subviews.lazy.compactMap(find).first
        }
        let end = Date().addingTimeInterval(3)
        while Date() < end {
            host.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            if let strip = find(host), strip.host.frame.height > 600 { break }
        }
        let strip = try XCTUnwrap(find(host))
        XCTAssertEqual(strip.host.frame.height, 672, accuracy: 0.5)
        let top = strip.host.isFlipped ? strip.contentView.bounds.minY : strip.host.frame.height - strip.contentView.bounds.maxY
        XCTAssertEqual(top + strip.contentView.bounds.height, 672, accuracy: 0.5)
    }
    private func strip() -> (NativeTabStripView, UUID) {
        _ = NSApplication.shared
        let strip = NativeTabStripView()
        strip.frame = NSRect(x: 0, y: 0, width: 600, height: 50)
        let id = UUID()
        strip.select(id)
        strip.updateGeometry(TabStripContentGeometry(width: 1100, selectedID: id,
            selectedFrame: NSRect(x: 900, y: 6, width: 100, height: 38)))
        return (strip, id)
    }

    func testFrameResizeImmediatelyPreservesVisibleSelection() {
        let (view, _) = strip()
        XCTAssertEqual(view.contentView.bounds.maxX, 1000, accuracy: 0.01)
        view.setFrameSize(NSSize(width: 400, height: 50))
        XCTAssertEqual(view.contentView.bounds.maxX, 1000, accuracy: 0.01,
                       "Native frame resizing must reveal the clipped selection without another layout tick")
    }

    func testFittingContentDoesNotRetainBlankScrollRangeAfterWindowShrink() {
        let (view, id) = strip()
        view.updateGeometry(TabStripContentGeometry(width: 187, selectedID: id,
            selectedFrame: NSRect(x: 3, y: 6, width: 181, height: 38)))
        for width in [CGFloat(400), 800, 400] {
            view.setFrameSize(NSSize(width: width, height: 50))
            XCTAssertEqual(view.host.frame.width, view.contentView.bounds.width, accuracy: 0.01,
                           "Fitting tabs must not leave a blank scroll range from an earlier viewport")
        }
    }

    func testManualClipMovementSurvivesResizeMetadataAndSameSelection() {
        let (view, id) = strip()
        view.contentView.scroll(to: NSPoint(x: 100, y: 0))
        view.reflectScrolledClipView(view.contentView)
        view.setFrameSize(NSSize(width: 400, height: 50))
        view.select(id)
        view.updateGeometry(TabStripContentGeometry(width: 1500, selectedID: id,
            selectedFrame: NSRect(x: 1300, y: 6, width: 100, height: 38)))
        XCTAssertEqual(view.contentView.bounds.minX, 100, accuracy: 0.01,
                       "Resizing and metadata must not replace a deliberate intermediate browse position")
    }

    func testNewSelectionOverridesManualBrowseAndRejectsStaleGeometry() {
        let (view, oldID) = strip()
        view.contentView.scroll(to: .zero)
        view.reflectScrolledClipView(view.contentView)
        let newID = UUID()
        view.select(newID)
        view.updateGeometry(TabStripContentGeometry(width: 1500, selectedID: oldID,
            selectedFrame: NSRect(x: 1300, y: 6, width: 100, height: 38)))
        XCTAssertEqual(view.contentView.bounds.minX, 0)
        view.updateGeometry(TabStripContentGeometry(width: 1500, selectedID: newID,
            selectedFrame: NSRect(x: 1100, y: 6, width: 100, height: 38)))
        XCTAssertEqual(view.contentView.bounds.maxX, 1200, accuracy: 0.01)
    }

    func testHorizontalAndOrdinaryWheelsScrollLocallyWithoutDeferredReveals() throws {
        for horizontal in [false, true] {
            let (view, id) = strip()
            // Deliver only to this fixture; no events are posted to the desktop.
            let input = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
                wheelCount: 2, wheel1: horizontal ? 0 : 70, wheel2: horizontal ? 70 : 0, wheel3: 0))
            let event = try XCTUnwrap(NSEvent(cgEvent: input))
            let delta = horizontal ? event.scrollingDeltaX : event.scrollingDeltaY
            XCTAssertNotEqual(delta, 0)
            let before = view.contentView.bounds.minX
            view.scrollWheel(with: event)
            XCTAssertEqual(view.contentView.bounds.minX, before - delta, accuracy: 0.01)
            view.updateGeometry(TabStripContentGeometry(width: 1500, selectedID: id,
                selectedFrame: NSRect(x: 1300, y: 6, width: 100, height: 38)))
            XCTAssertEqual(view.contentView.bounds.minX, before - delta, accuracy: 0.01)
        }
    }

    func testHostedStripAndClipObserverReleaseAfterDetachment() {
        _ = NSApplication.shared
        weak var removed: NativeTabStripView?
        autoreleasepool {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 50),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: NativeTabStrip(selectedID: UUID(), dark: false) { Text("Tab") })
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            func strip(in view: NSView) -> NativeTabStripView? {
                if let strip = view as? NativeTabStripView { return strip }
                return view.subviews.lazy.compactMap { strip(in: $0) }.first
            }
            removed = strip(in: host)
            XCTAssertNotNil(removed, "The lifetime fixture must mount the actual native strip")
            window.contentView = nil
            window.close()
        }
        let released = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in removed == nil }, object: nil)
        wait(for: [released], timeout: 2)
    }

    func testCustomTitlebarDoesNotInsetOrClipTheTabDocument() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 200),
                              styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        let host = NSHostingView(rootView: VStack(spacing: 0) {
            NativeTabStrip(selectedID: UUID(), dark: false) { Text("Tab").frame(height: 50) }.frame(height: 50)
            Color.clear
        }.ignoresSafeArea())
        window.contentView = host
        defer { window.close() }
        present(window)
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        host.layoutSubtreeIfNeeded()
        func strip(in view: NSView) -> NativeTabStripView? {
            if let strip = view as? NativeTabStripView { return strip }
            return view.subviews.lazy.compactMap { strip(in: $0) }.first
        }
        let native = try XCTUnwrap(strip(in: host))
        XCTAssertEqual(native.bounds.height, 50, accuracy: 0.01)
        XCTAssertEqual(native.contentInsets.top, 0, accuracy: 0.01)
        XCTAssertEqual(native.host.visibleRect.height, 50, accuracy: 0.01,
                       "Custom titlebar padding must not be applied a second time to the tab document")
    }

    func testCustomTitlebarKeepsActualPillInsideTheClip() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 200),
                              styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        let id = UUID()
        var pillFrame: CGRect?
        var globalPillFrame: CGRect?
        let host = NSHostingView(rootView: VStack(spacing: 0) {
            NativeTabStrip(selectedID: id, dark: false) {
                Capsule().frame(width: 160, height: 28)
                    .background {
                        GeometryReader { geometry in
                            Color.clear.preference(key: TabStripContentGeometryKey.self,
                                value: TabStripContentGeometry(selectedID: id,
                                    selectedFrame: geometry.frame(in: .named("workspace-tab-document"))))
                                .preference(key: PillGlobalFrameKey.self, value: geometry.frame(in: .global))
                        }
                    }
                    .padding(.vertical, 4).padding(.horizontal, 3)
                    .background {
                        GeometryReader { geometry in
                            Color.clear.preference(key: TabStripContentGeometryKey.self,
                                value: TabStripContentGeometry(width: geometry.size.width))
                        }
                    }
                    .onPreferenceChange(TabStripContentGeometryKey.self) { pillFrame = $0.selectedFrame }
                    .onPreferenceChange(PillGlobalFrameKey.self) { globalPillFrame = $0 }
            }.frame(height: 36).frame(height: PaneGeometry.toolbarHeight)
            Color.clear
        }.ignoresSafeArea())
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        present(window)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        host.layoutSubtreeIfNeeded()
        let frame = try XCTUnwrap(pillFrame)
        XCTAssertEqual(frame.minX, 3, accuracy: 0.01,
                       "Short tab documents must stay leading-aligned, not centered in the viewport")
        XCTAssertEqual(try XCTUnwrap(globalPillFrame).minX, 3, accuracy: 0.01,
                       "Leading alignment must hold in the native hosting viewport, not only a child coordinate space")
        XCTAssertEqual(frame.minY, 4, accuracy: 0.01,
                       "The hosting view must not shift a pill into the titlebar safe area")
        XCTAssertEqual(frame.maxY, 32, accuracy: 0.01,
                       "The complete pill and its shadow clearance must fit the 36-point strip")
    }

    func testVerticalOnlyViewportResizeUpdatesNativeDocumentHeight() {
        let (view, _) = strip()
        view.setFrameSize(NSSize(width: 600, height: 36))
        XCTAssertEqual(view.host.frame.height, view.contentView.bounds.height, accuracy: 0.01)
        XCTAssertEqual(view.host.frame.height, 36, accuracy: 0.01)
        view.setFrameSize(NSSize(width: 600, height: 50))
        XCTAssertEqual(view.host.frame.height, 50, accuracy: 0.01)
    }

    func testWorkspaceNameLabelIsSingleLineAndBoundedForLongNames() {
        _ = NSApplication.shared
        for name in ["tmp", String(repeating: "very-long-workspace-", count: 10)] {
            let host = NSHostingView(rootView: WorkspaceIdentityLabel(name: name).fixedSize())
            let size = host.fittingSize
            XCTAssertGreaterThan(size.width, 16, "The visible workspace name must accompany its folder icon")
            XCTAssertLessThanOrEqual(size.width, 131.5, "Long names must truncate instead of consuming the tab strip")
            if name == "tmp" { XCTAssertLessThan(size.width, 80, "Short workspace names must not reserve a full-width placeholder") }
            XCTAssertEqual(size.height, 28, accuracy: 0.5, "The name must remain one line in the titlebar")
        }
    }

    func testLongWorkspaceNameKeepsNativeTabsUsableAtMinimumWindowWidth() throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(String(repeating: "workspace-", count: 12) + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suite = TestDefaults.name("fugue-workspace-label-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        let window = WorkspaceWindow(directory: directory.path, defaults: defaults)
        defer {
            window.close()
            defaults.removeTestSuite(named: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        XCTAssertTrue(WorkspaceSlug.isValidDefault(window.model.workspaceName))
        let longName = String(repeating: "workspace-", count: 10)
        _ = try window.model.setWorkspaceName(longName)
        func strip(in view: NSView) -> NativeTabStripView? {
            if let strip = view as? NativeTabStripView { return strip }
            return view.subviews.lazy.compactMap { strip(in: $0) }.first
        }
        for width: CGFloat in [760, 1280, 760] {
            window.setContentSize(NSSize(width: width, height: 440))
            window.contentView?.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            let root = try XCTUnwrap(window.contentView)
            XCTAssertEqual(root.bounds.width, width, accuracy: 0.5)
            let native = try XCTUnwrap(strip(in: root))
            // Build 1758's horizontal chrome (34 pt session capsule ending 8 pt before the
            // tabs; 32 pt toolbar buttons 34 pt apart) leaves about 400 pt at 760 pt.
            XCTAssertGreaterThanOrEqual(native.bounds.width, 390)
            XCTAssertEqual(native.contentView.bounds.minX, 0, accuracy: 0.5)
            XCTAssertEqual(window.model.workspaceName, longName,
                           "Only the presentation is truncated, never the workspace identity")
            if width == 760 {
                let image = try XCTUnwrap(root.bitmapImageRepForCachingDisplay(in: root.bounds))
                root.cacheDisplay(in: root.bounds, to: image)
                let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                    .deletingLastPathComponent().deletingLastPathComponent()
                try XCTUnwrap(image.representation(using: .png, properties: [:]))
                    .write(to: repo.appendingPathComponent(".build/workspace-name-minimum.png"))
            }
        }
    }
}
