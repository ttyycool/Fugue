import AppKit
import CTerminal
import XCTest
@testable import Fugue
import FugueTestDefaults

final class PaneStyleTests: XCTestCase {
    func testHiddenDockedAndAlwaysVisibleFloatingHeadersMatchInstalledReference() throws {
        struct Rect: Decodable { let x, y, width, height: CGFloat; var rect: NSRect { NSRect(x: x, y: y, width: width, height: height) } }
        struct Reference: Decodable {
            struct Docked: Decodable { let bodies: [Rect]; let hoverRevealsHeader: Bool }
            struct Floating: Decodable {
                let headersVisible: Bool; let headerHeight, headerContentOffset, gutter, outerCornerRadius: CGFloat
                let compactGroupFrame: Rect; let compactSplitBodies: [Rect]
            }
            let docked: [String: Docked]; let floating: Floating
        }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "reference-hidden-pane-headers", withExtension: "json", subdirectory: "Fixtures"))
        let reference = try JSONDecoder().decode(Reference.self, from: Data(contentsOf: url))
        let layout = PaneLayout.split(UUID(), .columns, 0.5, .terminal(UUID()), .terminal(UUID()))
        for style in WorkspacePaneStyle.allCases {
            let geometry = PaneStyleGeometry(style: style, showsPaneHeaders: false)
            let measured = try XCTUnwrap(reference.docked[style.rawValue])
            let frames = layout.frames(in: PaneGeometry.layoutBounds(contentSize: NSSize(width: 1280, height: 800), paneStyle: style),
                                       leafMinimum: PaneGeometry.minimum(fontSize: 12, showsPaneHeaders: false), gutter: geometry.gutter)
            XCTAssertEqual(frames.map(\.rect), measured.bodies.map(\.rect))
            XCTAssertFalse(measured.hoverRevealsHeader)
            let floating = PaneStyleGeometry(style: style, showsPaneHeaders: false, floating: true)
            XCTAssertTrue(reference.floating.headersVisible)
            XCTAssertEqual(floating.headerHeight, reference.floating.headerHeight)
            XCTAssertEqual(floating.headerContentOffset, reference.floating.headerContentOffset)
            XCTAssertEqual(floating.gutter, reference.floating.gutter)
            XCTAssertEqual(floating.cornerRadius, reference.floating.outerCornerRadius)
        }
        let rows = PaneLayout.split(UUID(), .rows, 0.5, .terminal(UUID()), .terminal(UUID()))
        let group = reference.floating.compactGroupFrame.rect
        let frames = rows.frames(in: group, leafMinimum: PaneGeometry.minimum(fontSize: 12), gutter: 0)
        for (frame, expected) in zip(frames, reference.floating.compactSplitBodies) {
            XCTAssertEqual(frame.rect.minY + 36, expected.y)
            XCTAssertEqual(frame.rect.height - 36, expected.height)
            XCTAssertEqual(frame.rect.minX, expected.x); XCTAssertEqual(frame.rect.width, expected.width)
        }
        let top = FloatingGeometry.corners(for: frames[0].rect, in: group)
        let bottom = FloatingGeometry.corners(for: frames[1].rect, in: group)
        XCTAssertEqual(top.topLeading, 10); XCTAssertEqual(top.bottomLeading, 0)
        XCTAssertEqual(bottom.topLeading, 0); XCTAssertEqual(bottom.bottomLeading, 10)
    }
    func testHiddenHeaderMinimumAppliesToEveryRowAndPersistsWithoutStartingShells() throws {
        let suite = TestDefaults.name("fugue-header-visibility-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removeTestSuite(named: suite) }
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        XCTAssertTrue(model.showsPaneHeaders)
        let layout = PaneLayout.split(UUID(), .rows, 0.5, .terminal(UUID()), .split(UUID(), .rows, 0.5, .terminal(UUID()), .terminal(UUID())))
        for style in WorkspacePaneStyle.allCases {
            model.paneStyle = style
            let shown = PaneGeometry.contentSize(for: layout, fontSize: 28, paneStyle: style)
            model.showsPaneHeaders = false
            let hidden = PaneGeometry.contentSize(for: layout, fontSize: 28, paneStyle: style, showsPaneHeaders: false)
            XCTAssertEqual(shown.height - hidden.height, 108)
            XCTAssertEqual(shown.width, hidden.width)
            XCTAssertEqual(model.paneGeometry.headerHeight, 0)
            XCTAssertEqual(model.minimumPaneSize.height, PaneGeometry.minimum(fontSize: model.fontSize).height - 36)
            XCTAssertFalse(WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false).showsPaneHeaders)
            model.showsPaneHeaders = true
        }
        XCTAssertTrue(model.panes.isEmpty)
    }

    func testHeaderGeometryRevisionCancelsHeldPointerGrips() throws {
        _ = NSApplication.shared
        var calls = 0
        let divider = DividerView(axis: .rows) { _ in calls += 1; return 0 }
        let floating = FloatingPointerView(resizing: true, focus: {}, drag: { _ in calls += 1; return .zero })
        let down = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 1, windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        let drag = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDragged, location: NSPoint(x: 40, y: 40), modifierFlags: [], timestamp: 2, windowNumber: 0, context: nil, eventNumber: 2, clickCount: 1, pressure: 1))
        divider.mouseDown(with: down); floating.mouseDown(with: down)
        divider.geometryRevision += 1; floating.geometryRevision += 1
        divider.mouseDragged(with: drag); floating.mouseDragged(with: drag)
        XCTAssertEqual(calls, 0)
    }
    func testStyleGeometryMatchesInstalledNativeSinglePaneAndCellBounds() throws {
        struct Rect: Decodable { let x, y, width, height: CGFloat }
        struct Style: Decodable { let toolbarHeight, tabHeight, headerControlCenterY, gutter: CGFloat; let terminal, terminalCell: Rect }
        struct Reference: Decodable { let styles: [String: Style] }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "reference-classic-pane-styles", withExtension: "json", subdirectory: "Fixtures"))
        let reference = try JSONDecoder().decode(Reference.self, from: Data(contentsOf: url))
        for style in WorkspacePaneStyle.allCases {
            let expected = try XCTUnwrap(reference.styles[style.rawValue]), geometry = style.geometry
            let bounds = PaneGeometry.layoutBounds(contentSize: NSSize(width: 1280, height: 800), paneStyle: style)
            XCTAssertEqual(geometry.toolbarHeight, expected.toolbarHeight)
            XCTAssertEqual(geometry.tabHeight, expected.tabHeight)
            XCTAssertEqual(geometry.gutter, expected.gutter)
            XCTAssertEqual(bounds.minX, expected.terminal.x)
            XCTAssertEqual(bounds.minY + PaneGeometry.headerHeight, expected.terminal.y)
            XCTAssertEqual(bounds.width, expected.terminal.width)
            XCTAssertEqual(bounds.height - PaneGeometry.headerHeight, expected.terminal.height)
            XCTAssertEqual(bounds.minY + PaneGeometry.headerHeight / 2 + geometry.headerContentOffset, expected.headerControlCenterY)
            let metrics = TerminalMetrics(fontSize: 12)
            XCTAssertEqual(metrics.cell.width, expected.terminalCell.width)
            XCTAssertEqual(metrics.cell.height, expected.terminalCell.height)
        }
        XCTAssertEqual(WorkspaceThemeRoles.defaults(dark: false).compactInactiveSurface, 0xf3f0f7)
        XCTAssertEqual(WorkspaceThemeRoles.defaults(dark: false).inactiveSurface, 0xf0edf4)
    }

    func testMixedLayoutUsesStyleGuttersForFramesMinimaAndDragAvailableLength() throws {
        struct Reference: Decodable {
            struct Rect: Decodable { let x, y, width, height: CGFloat }
            struct Mixed: Decodable { let comfortable, compact: [Rect] }
            let mixedLayout: Mixed
        }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "reference-classic-pane-styles", withExtension: "json", subdirectory: "Fixtures"))
        let reference = try JSONDecoder().decode(Reference.self, from: Data(contentsOf: url))
        let a = UUID(), b = UUID(), c = UUID(), divider = UUID()
        let layout = PaneLayout.split(divider, .columns, 0.5, .terminal(a), .split(UUID(), .rows, 0.5, .terminal(b), .terminal(c)))
        let minimum = PaneGeometry.minimum(fontSize: 12)
        for style in WorkspacePaneStyle.allCases {
            let geometry = style.geometry
            let bounds = PaneGeometry.layoutBounds(contentSize: NSSize(width: 1280, height: 800), paneStyle: style)
            let frames = layout.frames(in: bounds, leafMinimum: minimum, gutter: geometry.gutter)
            let observed = style == .compact ? reference.mixedLayout.compact : reference.mixedLayout.comfortable
            for (frame, actual) in zip(frames, observed) {
                XCTAssertEqual(frame.rect.minX, actual.x)
                XCTAssertEqual(frame.rect.minY + PaneGeometry.headerHeight, actual.y)
                XCTAssertEqual(frame.rect.width, actual.width)
                XCTAssertEqual(frame.rect.height - PaneGeometry.headerHeight, actual.height)
            }
            XCTAssertEqual(frames[1].rect.minX - frames[0].rect.maxX, geometry.gutter)
            XCTAssertEqual(frames[2].rect.minY - frames[1].rect.maxY, geometry.gutter)
            XCTAssertEqual(frames[2].rect.maxY, bounds.maxY)
            let seam = layout.dividerFrames(in: bounds, leafMinimum: minimum, gutter: geometry.gutter)[0]
            XCTAssertEqual(seam.available, bounds.width - geometry.gutter)
            XCTAssertEqual(seam.rect.width, geometry.gutter)
            XCTAssertEqual(layout.minimumSize(leaf: minimum, gutter: geometry.gutter).height, minimum.height * 2 + geometry.gutter)
        }
    }

    func testPaneStylePersistsAndUnknownPreferenceFallsBackWithoutStartingShell() throws {
        let suite = TestDefaults.name("fugue-pane-style-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removeTestSuite(named: suite) }
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        XCTAssertEqual(model.paneStyle, .comfortable)
        model.paneStyle = .compact
        XCTAssertEqual(defaults.string(forKey: "paneStyle"), "compact")
        let reopened = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { reopened.closeAll() }
        XCTAssertEqual(reopened.paneStyle, .compact)
        defaults.set("future-style", forKey: "paneStyle")
        let fallback = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { fallback.closeAll() }
        XCTAssertEqual(fallback.paneStyle, .comfortable)
        XCTAssertTrue(model.panes.isEmpty && reopened.panes.isEmpty && fallback.panes.isEmpty)
    }

    func testStyleChangeCancelsOutstandingDividerAndFloatingGrips() throws {
        _ = NSApplication.shared
        var dividerMovements = 0, floatingMovements = 0
        let divider = DividerView(axis: .columns) { _ in dividerMovements += 1; return 0 }
        let floating = FloatingPointerView(resizing: false, focus: {}, drag: { _ in floatingMovements += 1; return .zero })
        let down = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 1, windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        let drag = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDragged, location: NSPoint(x: 40, y: 40), modifierFlags: [], timestamp: 2, windowNumber: 0, context: nil, eventNumber: 2, clickCount: 1, pressure: 1))
        divider.mouseDown(with: down); floating.mouseDown(with: down)
        divider.paneStyle = .compact; floating.paneStyle = .compact
        divider.mouseDragged(with: drag); floating.mouseDragged(with: drag)
        XCTAssertEqual(dividerMovements, 0); XCTAssertEqual(floatingMovements, 0)
    }
}
