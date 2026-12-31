import AppKit
import Combine
import SwiftUI

/// The window of every Fugue Settings: 740 × 572 pt, a unified toolbar with Back/Forward and the
/// page's title, no visible window title, a 215 pt sidebar that runs under the toolbar and the page
/// beside it. The Terminal app builds its Settings window from these pieces; Deck and the menu bar
/// helper use `SettingsWindowController`, which is made of the same pieces.
public enum SettingsWindowChrome {
    public static let contentRect = NSRect(x: 0, y: 0, width: 740, height: 520)
    public static let frameSize = NSSize(width: 740, height: 572)
    public static let minSize = NSSize(width: 740, height: 480)
    public static let sidebarWidth: CGFloat = 215
    public static let navigationItem = NSToolbarItem.Identifier("fugue-settings-navigation")
    public static let pageTitleItem = NSToolbarItem.Identifier("fugue-settings-page-title")

    /// A Settings window of `type`, not yet filled.
    public static func makeWindow<W: NSWindow>(_ type: W.Type) -> W {
        let window = W(
            contentRect: contentRect,
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.setAccessibilityIdentifier("fugue-settings-window")
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = false
        window.toolbarStyle = .unified
        window.titlebarSeparatorStyle = .none
        return window
    }

    /// The sidebar and the page side by side.
    public static func makeSplit(sidebar: NSViewController, detail: NSViewController) -> NSSplitViewController {
        let split = NSSplitViewController()
        split.splitView.isVertical = true
        split.splitView.dividerStyle = .thin
        let side = NSSplitViewItem(sidebarWithViewController: sidebar)
        side.minimumThickness = 200
        side.maximumThickness = 300
        side.canCollapse = false
        side.allowsFullHeightLayout = true
        let body = NSSplitViewItem(viewController: detail)
        body.minimumThickness = 420
        split.addSplitViewItem(side)
        split.addSplitViewItem(body)
        return split
    }

    /// A hosting controller that leaves the window's size to the split view.
    public static func hosting<V: View>(_ view: V) -> NSHostingController<V> {
        let controller = NSHostingController(rootView: view)
        controller.sizingOptions = []
        return controller
    }

    public static func makeToolbar(identifier: String, delegate: NSToolbarDelegate) -> NSToolbar {
        let toolbar = NSToolbar(identifier: identifier)
        toolbar.delegate = delegate
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        toolbar.showsBaselineSeparator = false
        return toolbar
    }

    /// Gives `window` its size and the sidebar its width, once the split is its content.
    public static func place(_ window: NSWindow, split: NSSplitViewController) {
        window.setFrame(NSRect(origin: .zero, size: frameSize), display: false)
        window.minSize = minSize
        split.view.layoutSubtreeIfNeeded()
        split.splitView.setPosition(sidebarWidth, ofDividerAt: 0)
    }

    /// Centres `window` on `screen` (else the main screen).
    public static func center(_ window: NSWindow, on screen: NSScreen?) {
        if let hostScreen = screen ?? NSScreen.main {
            let visible = hostScreen.visibleFrame
            let size = window.frame.size
            window.setFrameOrigin(NSPoint(
                x: (visible.midX - size.width / 2).rounded(),
                y: (visible.midY - size.height / 2).rounded()
            ))
        } else {
            window.center()
        }
    }

    /// The Back/Forward pair of the toolbar.
    public static func configureNavigationButtons(_ control: NSSegmentedControl, target: AnyObject, action: Selector) {
        control.segmentCount = 2
        control.trackingMode = .momentary
        control.segmentStyle = .separated
        for index in 0..<2 {
            control.setImage(
                NSImage(
                    systemSymbolName: index == 0 ? "chevron.left" : "chevron.right",
                    accessibilityDescription: index == 0 ? "Back" : "Forward"), forSegment: index)
            control.setWidth(34, forSegment: index)
            control.setToolTip(
                index == 0 ? "Go to the previous Settings page" : "Go to the next Settings page",
                forSegment: index)
            control.setLabel("", forSegment: index)
        }
        control.target = target
        control.action = action
        control.frame = NSRect(x: 0, y: 0, width: 74, height: 36)
    }

    /// The page title of the toolbar.
    public static func configurePageTitle(_ field: NSTextField, title: String) {
        field.font = .systemFont(ofSize: 15, weight: .semibold)
        field.setAccessibilityLabel("Settings page")
        field.setAccessibilityIdentifier("fugue-settings-page-title")
        field.stringValue = title
        field.sizeToFit()
    }

    /// Shows `title` and enables Back/Forward as the history allows.
    public static func refresh(navigationButtons: NSSegmentedControl, pageTitle: NSTextField, title: String,
                               canGoBack: Bool, canGoForward: Bool, localize: SettingsLocalizer) {
        pageTitle.stringValue = title
        pageTitle.sizeToFit()
        navigationButtons.setToolTip(localize("Go to the previous Settings page"), forSegment: 0)
        navigationButtons.setToolTip(localize("Go to the next Settings page"), forSegment: 1)
        navigationButtons.setEnabled(canGoBack, forSegment: 0)
        navigationButtons.setEnabled(canGoForward, forSegment: 1)
    }
}

/// A Settings window: ⌘W closes it, ⌘F puts the keyboard in the sidebar's search field.
open class SettingsWindow: NSWindow {
    /// Asks the sidebar to focus its search field (the navigator's `requestSearchFocus`).
    public var requestSearchFocus: (() -> Void)?

    /// The sidebar's search field under `view`.
    public static func searchField(in view: NSView, placeholder: String = "Search Settings") -> NSTextField? {
        if let field = view as? NSTextField, field.isEditable,
            field.accessibilityIdentifier() == "fugue-settings-search"
                || field.placeholderString == placeholder
                || field.placeholderAttributedString?.string == placeholder
        {
            return field
        }
        for subview in view.subviews {
            if let match = searchField(in: subview, placeholder: placeholder) { return match }
        }
        return nil
    }

    /// A text field taking the keyboard here shows no focus ring (see
    /// `settingsInputsWithoutFocusRing`): its ring is removed before it becomes first responder.
    open override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        SettingsFocusRing.strip(responder)
        let result = super.makeFirstResponder(responder)
        SettingsFocusRing.strip(firstResponder)
        return result
    }

    @discardableResult
    open func focusSearchField() -> Bool {
        contentView?.layoutSubtreeIfNeeded()
        requestSearchFocus?()
        if let root = contentView, let field = Self.searchField(in: root) {
            _ = makeFirstResponder(field)
            field.selectText(nil)
            return true
        }
        return requestSearchFocus != nil
    }

    /// Whether this class handles ⌘W and ⌘F; a subclass that decides about them itself (the
    /// Terminal's, which lets recorded shortcuts win) returns false.
    open var handlesWindowKeyEquivalents: Bool { true }

    open override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if handlesWindowKeyEquivalents, event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command {
            if event.charactersIgnoringModifiers?.lowercased() == "w" {
                performClose(nil)
                return true
            }
            if event.charactersIgnoringModifiers?.lowercased() == "f", focusSearchField() { return true }
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// A complete Settings window for a `SettingsNavigator`: the chrome above, `sidebar` and `detail`
/// as its two panes, the toolbar following the navigator's history. Deck's Settings and the menu
/// bar helper's Server Settings are shown in one.
@MainActor
public final class SettingsWindowController<Destination: SettingsRouteDestination>: NSObject, NSToolbarDelegate, NSWindowDelegate {
    public let window: SettingsWindow
    public let navigator: SettingsNavigator<Destination>
    private let split: NSSplitViewController
    private let navigationButtons = NSSegmentedControl()
    private let pageTitle = NSTextField(labelWithString: "")
    private let title: (SettingsHistory<Destination>) -> String
    private let windowTitle: (String) -> String
    private let localize: SettingsLocalizer
    private var observation: AnyCancellable?
    /// Called once the window has closed.
    public var onClose: (() -> Void)?

    /// `title` names the page the history is at (localized); `windowTitle` turns it into the
    /// window's title (shown in the Window menu and Mission Control, not in the titlebar).
    public init<Sidebar: View, Detail: View>(
        navigator: SettingsNavigator<Destination>, sidebar: Sidebar, detail: Detail,
        title: @escaping (SettingsHistory<Destination>) -> String, windowTitle: @escaping (String) -> String,
        localize: SettingsLocalizer, toolbarIdentifier: String, refresh: AnyPublisher<Void, Never> = Empty().eraseToAnyPublisher()
    ) {
        self.navigator = navigator
        self.title = title
        self.windowTitle = windowTitle
        self.localize = localize
        window = SettingsWindowChrome.makeWindow(SettingsWindow.self)
        split = SettingsWindowChrome.makeSplit(
            sidebar: SettingsWindowChrome.hosting(sidebar), detail: SettingsWindowChrome.hosting(detail))
        super.init()
        window.title = windowTitle(title(navigator.route))
        window.requestSearchFocus = { [weak navigator] in navigator?.requestSearchFocus() }
        window.contentViewController = split
        window.delegate = self
        window.toolbar = SettingsWindowChrome.makeToolbar(identifier: toolbarIdentifier, delegate: self)
        SettingsWindowChrome.place(window, split: split)
        observation = Publishers.CombineLatest3(navigator.$route, navigator.$query, refresh.prepend(()))
            .sink { [weak self] route, _, _ in
                // `$route` publishes before the navigator stores the new value: read the one sent.
                self?.refreshToolbar(route)
            }
    }

    /// Brings the window forward, centred on the main screen the first time.
    public func show(center: Bool) {
        if center { SettingsWindowChrome.center(window, on: nil) }
        window.makeKeyAndOrderFront(nil)
    }

    private func refreshToolbar(_ route: SettingsHistory<Destination>) {
        let name = title(route)
        window.title = windowTitle(name)
        SettingsWindowChrome.refresh(
            navigationButtons: navigationButtons, pageTitle: pageTitle, title: name,
            canGoBack: route.canGoBack, canGoForward: route.canGoForward, localize: localize)
    }

    public func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.sidebarTrackingSeparator, SettingsWindowChrome.navigationItem, SettingsWindowChrome.pageTitleItem, .flexibleSpace]
    }

    public func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    public func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                        willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: identifier)
        switch identifier {
        case SettingsWindowChrome.navigationItem:
            SettingsWindowChrome.configureNavigationButtons(navigationButtons, target: self, action: #selector(navigate(_:)))
            item.view = navigationButtons
        case SettingsWindowChrome.pageTitleItem:
            SettingsWindowChrome.configurePageTitle(pageTitle, title: title(navigator.route))
            item.view = pageTitle
        default:
            return nil
        }
        return item
    }

    @objc private func navigate(_ sender: NSSegmentedControl) {
        if sender.selectedSegment == 0 {
            navigator.back()
        } else if sender.selectedSegment == 1 {
            navigator.forward()
        }
    }

    public func windowWillClose(_ notification: Notification) {
        observation = nil
        onClose?()
    }
}
