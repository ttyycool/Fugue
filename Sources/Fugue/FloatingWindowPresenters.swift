import AppKit
import SwiftUI

/// Lifecycle manager for singleton utility windows (About, Diagnostics, System Permissions)
/// that host a SwiftUI view and clean up their window reference & observer on close.
final class SingletonUtilityWindowController<Window: NSWindow, Content: View> {
    private(set) var window: Window?
    private var closeObserver: NSObjectProtocol?

    deinit {
        removeCloseObserver()
    }

    private func removeCloseObserver() {
        if let closeObserver {
            NotificationCenter.default.removeObserver(closeObserver)
            self.closeObserver = nil
        }
    }

    /// Presents the singleton window, reusing it when already open or creating and configuring it once.
    @discardableResult
    func present(
        makeVisible: Bool = true,
        activate: Bool = true,
        updateExisting: ((Window, NSHostingController<Content>?) -> Void)? = nil,
        makeWindow: () -> Window,
        configure: (Window) -> Void,
        content: (Window) -> Content
    ) -> Window {
        if let existing = window {
            updateExisting?(existing, existing.contentViewController as? NSHostingController<Content>)
            if makeVisible && NSApp.activationPolicy() != .prohibited {
                existing.makeKeyAndOrderFront(nil)
                if activate {
                    NSApp.activate(ignoringOtherApps: true)
                }
            }
            return existing
        }

        let created = makeWindow()
        created.isReleasedWhenClosed = false
        created.contentViewController = NSHostingController(rootView: content(created))
        configure(created)
        window = created
        removeCloseObserver()
        closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: created,
            queue: .main
        ) { [weak self, weak created] _ in
            guard let self, self.window === created else { return }
            self.removeCloseObserver()
            self.window = nil
        }

        if makeVisible && NSApp.activationPolicy() != .prohibited {
            created.makeKeyAndOrderFront(nil)
            if activate {
                NSApp.activate(ignoringOtherApps: true)
            }
        }
        return created
    }
}
