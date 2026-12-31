import AppKit
import XCTest
@testable import Fugue
import FugueTestDefaults

/// With `FUGUE_DECK_RENDER_DIR` set, saves Fugue's sidebar by host in Simplified Chinese
/// (`fugue-hosts-light.png`, `fugue-hosts-dark.png`): 此 Mac with sessions SHOP (two tabs) and
/// Fugue (one), then DevBox with one session, then Studio, saved but not connected, for a side-by-side look with Deck's
/// (`DeckSidebarHostSpacingRenderProbeTests`, same sessions). The remote host is a saved host
/// that never connects; the third session is marked as its. Skipped otherwise.
final class HostSectionSidebarRenderProbeTests: XCTestCase {
    private func spin(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    @MainActor
    func testRenderHostSections() throws {
        guard let dir = ProcessInfo.processInfo.environment["FUGUE_DECK_RENDER_DIR"] else { throw XCTSkip("FUGUE_DECK_RENDER_DIR not set") }
        let language = Localization.shared.language
        Localization.shared.set(.simplifiedChinese)
        defer { Localization.shared.set(language) }
        let suite = TestDefaults.name("fugue-hosts-render-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defaults.set("left", forKey: "tabStyle")
        defaults.set(AppLanguage.simplifiedChinese.rawValue, forKey: AppLanguage.defaultsKey)
        let devbox = UUID()
        RemoteHostManager.shared.applyRegistryList([
            ServerRemoteHostDTO(id: devbox.uuidString, name: "DevBox", address: "http://127.0.0.1:1", kind: "http", token: "tok"),
            ServerRemoteHostDTO(id: UUID().uuidString, name: "Studio", address: "http://127.0.0.1:2", kind: "http", token: "tok"),
        ])
        defer { RemoteHostManager.shared.applyRegistryList([]) }
        let store = WorkspaceSessionStore()
        let sessionA = WorkspaceModel(cwd: "/tmp", defaults: defaults, sessionStore: store)
        let sessionB = WorkspaceModel(cwd: "/tmp", defaults: defaults, sessionStore: store)
        let sessionC = WorkspaceModel(cwd: "/tmp", defaults: defaults, sessionStore: store)
        let window = WorkspaceWindow(model: sessionA)
        defer {
            window.close()
            sessionA.closeAll(); sessionB.closeAll(); sessionC.closeAll()
            defaults.removeTestSuite(named: suite)
        }
        window.alphaValue = 0; window.orderBack(nil)
        sessionA.tabStyle = .left
        sessionA.sidebarVisible = true
        _ = try sessionA.setWorkspaceName("SHOP")
        _ = try sessionB.setWorkspaceName("Fugue")
        _ = try sessionC.setWorkspaceName("wispy-willow")
        sessionC.remoteHostID = devbox
        sessionC.remoteHostName = "DevBox"
        let first = try XCTUnwrap(sessionA.selectedTab)
        sessionA.newTab()
        sessionA.selectTab(first)
        spin(1.0)

        let root = try XCTUnwrap(window.contentView)
        for dark in [false, true] {
            sessionA.colorScheme = dark ? .dark : .light
            sessionB.colorScheme = dark ? .dark : .light
            sessionC.colorScheme = dark ? .dark : .light
            spin(0.6)
            root.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(root.bitmapImageRepForCachingDisplay(in: root.bounds))
            root.cacheDisplay(in: root.bounds, to: bitmap)
            let scale = CGFloat(bitmap.pixelsWide) / root.bounds.width
            let crop = CGRect(x: 0, y: 0, width: sessionA.sidebarWidth * scale, height: min(420 * scale, CGFloat(bitmap.pixelsHigh)))
            let image = try XCTUnwrap(bitmap.cgImage?.cropping(to: crop))
            let png = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent(dark ? "fugue-hosts-dark.png" : "fugue-hosts-light.png"))
        }
    }
}
