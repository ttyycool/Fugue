import AppKit
import SwiftUI

/// A link's menu (`DeckLinkMenuItem.items(for:)`): 在侧边栏打开, 在浏览器中打开, 复制链接 for a
/// web address; 在侧边栏打开, (下载 for a remote host's file,) 复制路径, (在 Finder 中显示 for this
/// Mac's, greyed when it cannot be there) for a file path. It opens on a right-click or a
/// control-click on the link (`DeckLinkContextMenu`). An AppKit menu: SwiftUI draws the links
/// inside a `Text`, with no view of their own to hang a menu on.
@MainActor
enum DeckLinkMenu {
    static func makeItems(_ url: URL, store: DeckStore) -> [NSMenuItem] {
        DeckLinkMenuItem.items(for: url, remote: store.linksNameRemoteFiles, onThisMac: store.linksNameFilesOfThisMac).map { item in
            let available = item != .revealInFinder || store.mayRevealInFinder(url)
            let menuItem = DeckClosureMenuItem(title: item.title, isEnabled: available) { [weak store] in
                store?.performLinkMenuItem(item, url: url)
            }
            menuItem.identifier = NSUserInterfaceItemIdentifier(item.englishTitle)
            menuItem.image = NSImage(systemSymbolName: item.systemImage, accessibilityDescription: nil)
            return menuItem
        }
    }

    static func makeMenu(_ url: URL, store: DeckStore) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for item in makeItems(url, store: store) {
            menu.addItem(item)
        }
        return menu
    }

    /// Pops the menu up where the pointer is (a control-click that reached the `openURL`
    /// action). After the click's own handling has returned: the menu tracks the mouse until it
    /// closes.
    static func popUp(_ url: URL, store: DeckStore) {
        let menu = makeMenu(url, store: store)
        let location = NSEvent.mouseLocation
        DispatchQueue.main.async {
            menu.popUp(positioning: nil, at: location, in: nil)
        }
    }

    /// Puts the link's items at the top of a text view's own context menu, in place of AppKit's
    /// items for the link (Open Link, Copy Link), so a selectable text shows one menu: the
    /// link's items, then what the text offers (Copy, Look Up, Share…).
    static func merge(_ url: URL, into menu: NSMenu, store: DeckStore) {
        let ours = makeItems(url, store: store)
        guard !ours.isEmpty, !menu.items.contains(where: isDeckItem) else { return }
        for item in menu.items.reversed() where isAppKitLinkItem(item) {
            menu.removeItem(item)
        }
        for (index, item) in ours.enumerated() {
            menu.insertItem(item, at: index)
        }
        if menu.numberOfItems > ours.count, !menu.items[ours.count].isSeparatorItem {
            menu.insertItem(.separator(), at: ours.count)
        }
        // No separator twice in a row, nor at the end, once AppKit's link items are gone.
        var previousWasSeparator = false
        for item in menu.items {
            if item.isSeparatorItem, previousWasSeparator { menu.removeItem(item) } else { previousWasSeparator = item.isSeparatorItem }
        }
        while let last = menu.items.last, last.isSeparatorItem { menu.removeItem(last) }
    }

    private static func isDeckItem(_ item: NSMenuItem) -> Bool {
        guard let id = item.identifier?.rawValue else { return false }
        return DeckLinkMenuItem.allCases.contains { $0.englishTitle == id }
    }

    /// AppKit's own items for a link under the pointer: `openLink:`/`copyLink:` and their
    /// private variants, by action or by title.
    static func isAppKitLinkItem(_ item: NSMenuItem) -> Bool {
        if isDeckItem(item) { return false }
        if let action = item.action, NSStringFromSelector(action).lowercased().contains("link") { return true }
        return ["Open Link", "Copy Link", "打开链接", "拷贝链接", "复制链接"].contains(item.title)
    }
}

/// The link under the pointer, as the views that draw links see it on hover: a `Text`'s links
/// (`DeckLinkCursorModifier`) and views that are a link as a whole (`deckLinkTarget`). A
/// right-click only reaches AppKit, which does not know where SwiftUI drew a `Text`'s links.
@MainActor
enum DeckLinkHover {
    /// The link and where the pointer was over it, in screen coordinates.
    private(set) static var current: (url: URL, at: NSPoint)?

    static func enter(_ url: URL, at point: NSPoint = NSEvent.mouseLocation) {
        current = (url, point)
    }

    /// Off `url` (another link may have taken over since).
    static func leave(_ url: URL) {
        if current?.url == url { current = nil }
    }

    /// The link a press at `point` (screen coordinates) is on: the pointer has not left it since
    /// the hover saw it there.
    static func link(at point: NSPoint) -> URL? {
        guard let current, hypot(current.at.x - point.x, current.at.y - point.y) <= 4 else { return nil }
        return current.url
    }

    /// The link under `event` (a press in a window).
    static func link(for event: NSEvent) -> URL? {
        guard let window = event.window else { return nil }
        return link(at: window.convertPoint(toScreen: event.locationInWindow))
    }
}

/// What a right-click (or control-click) on a link does (`DeckLinkContextMenu`).
enum DeckLinkContextClick: Equatable {
    /// Not on a link with a menu: the click goes on as before.
    case none
    /// Deck's menu at the pointer, the click taken.
    case ownMenu(URL)
    /// A selectable text's own context menu, with the link's items put in (`DeckLinkMenu.merge`).
    case nativeMenu(URL)

    static func decide(_ type: NSEvent.EventType, modifiers: NSEvent.ModifierFlags, link: URL?, inTextView: Bool) -> DeckLinkContextClick {
        guard DeckLinkClick.isContextClick(type, modifiers: modifiers), let link,
              !DeckLinkMenuItem.items(for: link).isEmpty else { return .none }
        return inTextView ? .nativeMenu(link) : .ownMenu(link)
    }
}

/// Watches a Deck window (and the sheets over it) for right-clicks and control-clicks on links.
/// The conversation's links are in plain `Text`s with no menu of their own: Deck's menu opens at
/// the pointer. A selectable text (the Preview of a Markdown file) opens its own context menu;
/// the link's items are put in it as it opens.
struct DeckLinkContextMenu: NSViewRepresentable {
    let store: DeckStore

    func makeNSView(context: Context) -> DeckLinkContextMenuView {
        let view = DeckLinkContextMenuView()
        view.store = store
        return view
    }

    func updateNSView(_ nsView: DeckLinkContextMenuView, context: Context) {
        nsView.store = store
    }

    static func dismantleNSView(_ nsView: DeckLinkContextMenuView, coordinator: ()) {
        nsView.stopMonitoring()
    }
}

final class DeckLinkContextMenuView: NSView {
    weak var store: DeckStore?
    private var monitor: Any?
    /// A right-click on a link in a selectable text: the context menu that text opens next gets
    /// the link's items.
    private var pendingNativeMenu: (url: URL, until: Date)?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            stopMonitoring()
        } else if monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDown, .leftMouseDown]) { [weak self] event in
                guard let self else { return event }
                return self.handle(event)
            }
            NotificationCenter.default.addObserver(self, selector: #selector(menuDidBeginTracking(_:)),
                                                   name: NSMenu.didBeginTrackingNotification, object: nil)
        }
    }

    func stopMonitoring() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        NotificationCenter.default.removeObserver(self, name: NSMenu.didBeginTrackingNotification, object: nil)
    }

    private func handle(_ event: NSEvent) -> NSEvent? {
        guard let window, let eventWindow = event.window,
              eventWindow === window || eventWindow.sheetParent === window,
              DeckLinkClick.isContextClick(event.type, modifiers: event.modifierFlags) else { return event }
        // The links under an enlarged image still see the pointer: the press is on the image.
        if eventWindow === window, store?.lightboxImage != nil { return event }
        let decision = DeckLinkContextClick.decide(event.type, modifiers: event.modifierFlags,
                                                   link: DeckLinkHover.link(for: event),
                                                   inTextView: Self.hitsTextView(event, in: eventWindow))
        switch decision {
        case .none:
            return event
        case .nativeMenu(let url):
            pendingNativeMenu = (url, Date().addingTimeInterval(1))
            return event
        case .ownMenu(let url):
            guard let store, let content = eventWindow.contentView else { return event }
            NSMenu.popUpContextMenu(DeckLinkMenu.makeMenu(url, store: store), with: event, for: content)
            return nil
        }
    }

    /// The press lands on a selectable text, which opens a context menu of its own.
    private static func hitsTextView(_ event: NSEvent, in window: NSWindow) -> Bool {
        guard let content = window.contentView else { return false }
        let point = content.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow
        var view = content.hitTest(point)
        while let current = view {
            if current is NSTextView { return true }
            if let field = current as? NSTextField, field.isSelectable || field.isEditable { return true }
            view = current.superview
        }
        return false
    }

    @objc private func menuDidBeginTracking(_ note: Notification) {
        guard let pending = pendingNativeMenu else { return }
        pendingNativeMenu = nil
        guard pending.until > Date(), let menu = note.object as? NSMenu, menu.supermenu == nil, let store else { return }
        DeckLinkMenu.merge(pending.url, into: menu, store: store)
    }
}

extension View {
    /// The whole view is a link to `url` (a tool row's subject): a right-click on it opens the
    /// link's menu (`DeckLinkContextMenu`).
    func deckLinkTarget(_ url: URL) -> some View {
        onContinuousHover { phase in
            switch phase {
            case .active: DeckLinkHover.enter(url)
            case .ended: DeckLinkHover.leave(url)
            }
        }
        .onDisappear { DeckLinkHover.leave(url) }
    }
}

extension DeckStore {
    /// The `openURL` action of every view in Deck's window, and of the sheets over it (which do
    /// not inherit the window's).
    var linkOpenURLAction: OpenURLAction {
        OpenURLAction { [weak self] url in
            guard let self else { return .systemAction }
            return self.openClickedLink(url, modifiers: NSEvent.modifierFlags) ? .handled : .systemAction
        }
    }
}

/// A menu item that runs a closure.
final class DeckClosureMenuItem: NSMenuItem, NSMenuItemValidation {
    private let handler: () -> Void
    private let available: Bool

    init(title: String, isEnabled: Bool = true, handler: @escaping () -> Void) {
        self.handler = handler
        available = isEnabled
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
        self.isEnabled = isEnabled
    }

    /// A text's own menu, which the items are put into (`DeckLinkMenu.merge`), enables its items
    /// itself: it asks here.
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool { available }

    required init(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    @objc private func run() {
        handler()
    }
}
