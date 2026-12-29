import AppKit
import Combine
import SwiftUI

/// The server settings in a window that looks and behaves like the Terminal's Settings window
/// (FugueSettingsUI's chrome: size, toolbar with Back/Forward and the page title, the sidebar with
/// search, the page). The menu bar helper and Deck each show this Mac's server in one; Deck puts
/// its "open in the menu bar" link in the sidebar's `header`.
@MainActor
public final class ServerSettingsWindowController {
    public let navigation: ServerSettingsNavigation
    private let controller: SettingsWindowController<ServerSettingsDestination>

    public var window: NSWindow { controller.window }

    /// Called once the window has closed.
    public var onClose: (() -> Void)? {
        get { controller.onClose }
        set { controller.onClose = newValue }
    }

    public convenience init(store: ServerSettingsStore, page: ServerSettingsPage = .server, windowTitle: String) {
        self.init(page: page, windowTitle: windowTitle, header: { EmptyView() }, detail: { navigation in
            ServerSettingsDetail(store: store, navigation: navigation)
        })
    }

    /// `header` goes under the sidebar's search field; `detail` draws the page pane for the
    /// navigation.
    public init<Header: View, Detail: View>(page: ServerSettingsPage = .server, windowTitle: String,
                                           @ViewBuilder header: () -> Header,
                                           detail: (ServerSettingsNavigation) -> Detail) {
        let navigation = ServerSettingsNavigation(page: page)
        self.navigation = navigation
        controller = SettingsWindowController(
            navigator: navigation,
            sidebar: ServerSettingsSidebar(navigation: navigation, header: header),
            detail: detail(navigation),
            title: { route in SL(route.search ? "Search" : route.current.page.title) },
            windowTitle: { page in windowTitle + " - " + page },
            localize: .serverSettings,
            toolbarIdentifier: "fugue-server-settings-toolbar")
    }

    /// Brings the window forward (at `page` when one is named), centred the first time.
    /// `target` names the section of `page` to scroll to (`ServerSettingsPage.legacyTargets`).
    public func show(page: ServerSettingsPage? = nil, target: String? = nil, center: Bool) {
        if let page { navigation.show(page, target: target) }
        controller.show(center: center)
    }
}
