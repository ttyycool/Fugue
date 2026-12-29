import AppKit
import SwiftUI
import XCTest
@testable import Fugue
import FugueTestDefaults

/// The sidebar's row for a saved remote host without a connection (`DisconnectedHostRowView`): it is
/// there while the host is being tried, says why in the interface's language, and its dot and name
/// stand under the glyphs and names of the connected hosts' headers.
@MainActor
final class UnconnectedHostRowTests: XCTestCase {
    func testAHostBeingTriedStaysListed() throws {
        let suite = TestDefaults.name("fugue-unconnected-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removeTestSuite(named: suite) }
        let manager = RemoteHostManager(defaults: defaults)
        defer { manager.disconnectAllForShutdown() }
        let id = UUID()
        manager.applyRegistryList([
            ServerRemoteHostDTO(id: id.uuidString, name: "Far", address: "http://127.0.0.1:1", kind: "http", token: "tok"),
        ])
        XCTAssertEqual(manager.unconnectedHosts.map(\.id), [id])

        // A click on Reconnect: "Connecting…" until it answers or fails.
        manager.reconnect(hostID: id)
        XCTAssertEqual(manager.state(for: id), .connecting)
        XCTAssertEqual(manager.unconnectedHosts.map(\.id), [id], "the row is there while the host is tried")

        let end = Date().addingTimeInterval(15)
        while manager.state(for: id) == .connecting, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        guard case .disconnected(let reason) = manager.state(for: id) else { return XCTFail("\(manager.state(for: id))") }
        XCTAssertNotNil(reason)
        XCTAssertEqual(manager.unconnectedHosts.map(\.id), [id])
    }

    func testReasonsAreInChineseOnAChineseInterface() {
        let language = Localization.shared.language
        defer { Localization.shared.set(language) }

        Localization.shared.set(.english)
        XCTAssertEqual(FugueServerError.notConnected.localizedDescription, "Not connected to fugue-server")
        XCTAssertEqual(FugueServerError.rpcTimeout("server.info").localizedDescription, "fugue-server RPC timed out: server.info")
        XCTAssertEqual(FugueServerError.launchFailed("no route").localizedDescription, "Failed to launch fugue-server: no route")

        Localization.shared.set(.simplifiedChinese)
        func status(_ error: FugueServerError) -> String {
            RemoteHostConnectionState.disconnected(error.localizedDescription).statusText
        }
        XCTAssertEqual(status(.notConnected), "未连接到 Fugue Server")
        XCTAssertEqual(status(.rpcTimeout("server.info")), "Fugue Server 响应超时：server.info")
        XCTAssertEqual(status(.invalidResponse), "Fugue Server 返回了无效的响应")
        XCTAssertEqual(status(.launchFailed(L(format: "Timed out reaching %@ over SSH", "me@box"))), "启动 fugue-server 失败：通过 SSH 连接 me@box 超时")
        XCTAssertEqual(status(.launchFailed("SSH tunnel exited before connecting")), "启动 fugue-server 失败：SSH 隧道在连接前已退出")
        // What ssh itself says stays as it says it.
        XCTAssertEqual(status(.launchFailed("me@box: Permission denied (publickey).")), "启动 fugue-server 失败：me@box: Permission denied (publickey).")
        for english in ["Connection lost", "Invalid host address"] { XCTAssertNotEqual(L(english), english) }
    }

    func testTheDotAndNameLineUpWithAConnectedHostsHeader() throws {
        let theme = TerminalTheme(dark: false)
        let host = RemoteHostRecord(id: UUID(), label: "HHHH", address: "http://127.0.0.1:1", kind: .http, token: nil)
        for compact in [false, true] {
            for isLocal in [true, false] {
                let header = try inkRuns(SidebarHostHeaderView(
                    hostKey: "k", hostID: nil, title: "HHHH", isLocal: isLocal, hasSessions: false, collapsed: false,
                    compact: compact, theme: theme, motion: nil, onToggleCollapse: {}, onCreateSession: {}), rows: 0..<24)
                for state in [RemoteHostConnectionState.disconnected("HHHH"), .connecting] {
                    let row = try inkRuns(DisconnectedHostRowView(host: host, state: state, compact: compact, theme: theme), rows: 0..<40)
                    let place = "compact \(compact), local \(isLocal), \(state)"
                    XCTAssertEqual(row.glyph.mid, header.glyph.mid, accuracy: 0.75, place)
                    XCTAssertEqual(row.name, header.name, accuracy: 0.75, place)
                }
            }
        }
    }

    /// The first thing drawn in the view (its glyph: where its middle is) and where the next one, its
    /// name, begins, in points from the sidebar's edge.
    private func inkRuns(_ view: some View, rows: Range<Int>) throws -> (glyph: (mid: CGFloat, width: CGFloat), name: CGFloat) {
        let size = NSSize(width: 240, height: 48)
        let hosting = NSHostingView(rootView: view.frame(width: size.width, height: size.height, alignment: .top).background(Color.white))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        defer { window.close() }
        hosting.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
        let scale = CGFloat(bitmap.pixelsWide) / size.width
        // The card's wash is a few percent; a glyph is far darker.
        let inked = (0..<bitmap.pixelsWide).map { x in
            (0..<Int(CGFloat(rows.upperBound) * scale)).contains { y in
                guard let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return false }
                return min(c.redComponent, c.greenComponent, c.blueComponent) < 0.8
            }
        }
        let start = try XCTUnwrap(inked.firstIndex(of: true))
        // The glyph ends at the first gap of 3 pt (a globe's meridians are closer than that).
        let gap = Int(3 * scale)
        var end = start, x = start
        while x < inked.count, x - end <= gap { if inked[x] { end = x }; x += 1 }
        let name = try XCTUnwrap(inked[(end + 1)...].firstIndex(of: true))
        return ((CGFloat(start + end + 1) / 2 / scale, CGFloat(end + 1 - start) / scale), CGFloat(name) / scale)
    }
}
