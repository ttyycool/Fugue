import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// A click on a link in Deck opens it in the side panel; ⌘-click opens a web address in the
/// browser; a right-click (or control-click) opens the link's menu: 在侧边栏打开, 在浏览器中打开,
/// 复制链接 for a web address, 在侧边栏打开 and 复制路径 for a file path.
@MainActor
final class DeckLinkMenuTests: XCTestCase {
    private let page = URL(string: "https://example.com/docs?q=1#top")!

    /// A store whose menu, browser and pasteboard are fakes.
    private func store() -> (DeckStore, menus: () -> [URL], opened: () -> [URL], NSPasteboard) {
        let store = DeckStore(autoStart: false)
        var menus: [URL] = []
        var opened: [URL] = []
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("deck-link-test-\(UUID().uuidString)"))
        store.presentLinkMenu = { menus.append($0) }
        store.openExternalURL = { opened.append($0) }
        store.linkPasteboard = { pasteboard }
        addTeardownBlock { pasteboard.releaseGlobally() }
        return (store, { menus }, { opened }, pasteboard)
    }

    func testWhereAClickGoes() {
        XCTAssertEqual(DeckLinkClick.route(page, modifiers: []), .deck(page), "a click opens the side panel")
        let http = URL(string: "http://localhost:8080/")!
        XCTAssertEqual(DeckLinkClick.route(http, modifiers: []), .deck(http))
        XCTAssertEqual(DeckLinkClick.route(page, modifiers: .option), .deck(page))
        XCTAssertEqual(DeckLinkClick.route(page, modifiers: .command), .browser(page), "⌘-click opens the browser at once")
        XCTAssertEqual(DeckLinkClick.route(page, modifiers: [.command, .shift]), .browser(page))
        XCTAssertEqual(DeckLinkClick.route(page, modifiers: .control), .menu(page), "control-click is a right-click")
        for path in ["file:///tmp/a.swift", "deck-path:Sources/a.swift", "Sources/a.swift#L3"] {
            let url = URL(string: path)!
            XCTAssertEqual(DeckLinkClick.route(url, modifiers: []), .deck(url), path)
            XCTAssertEqual(DeckLinkClick.route(url, modifiers: .command), .deck(url), "⌘ changes nothing for \(path)")
            XCTAssertEqual(DeckLinkClick.route(url, modifiers: .control), .menu(url), "a file path has a menu too: \(path)")
        }
        for other in ["mailto:a@b.com", "fugue://open", "\(DeckInlineImages.lightboxScheme):x"] {
            let url = URL(string: other)!
            for modifiers: NSEvent.ModifierFlags in [[], .command, .control] {
                XCTAssertEqual(DeckLinkClick.route(url, modifiers: modifiers), .deck(url), "\(other) keeps what it did")
            }
        }
    }

    func testWhichPressesAskForAContextMenu() {
        XCTAssertTrue(DeckLinkClick.isContextClick(.rightMouseDown, modifiers: []))
        XCTAssertTrue(DeckLinkClick.isContextClick(.rightMouseDown, modifiers: .command))
        XCTAssertTrue(DeckLinkClick.isContextClick(.leftMouseDown, modifiers: .control))
        XCTAssertTrue(DeckLinkClick.isContextClick(.leftMouseDown, modifiers: [.control, .shift]))
        XCTAssertFalse(DeckLinkClick.isContextClick(.leftMouseDown, modifiers: []))
        XCTAssertFalse(DeckLinkClick.isContextClick(.leftMouseDown, modifiers: .command))
        XCTAssertFalse(DeckLinkClick.isContextClick(.leftMouseDown, modifiers: [.control, .command]))
        XCTAssertFalse(DeckLinkClick.isContextClick(.leftMouseUp, modifiers: .control))
        XCTAssertFalse(DeckLinkClick.isContextClick(.rightMouseUp, modifiers: []))
    }

    /// A right-click on a link: Deck's menu over a plain text (the conversation), the link's
    /// items put into a selectable text's own menu, nothing off a link.
    func testWhatARightClickDoes() {
        XCTAssertEqual(DeckLinkContextClick.decide(.rightMouseDown, modifiers: [], link: page, inTextView: false), .ownMenu(page))
        XCTAssertEqual(DeckLinkContextClick.decide(.leftMouseDown, modifiers: .control, link: page, inTextView: false), .ownMenu(page))
        XCTAssertEqual(DeckLinkContextClick.decide(.rightMouseDown, modifiers: [], link: page, inTextView: true), .nativeMenu(page))
        XCTAssertEqual(DeckLinkContextClick.decide(.rightMouseDown, modifiers: [], link: nil, inTextView: false), DeckLinkContextClick.none)
        XCTAssertEqual(DeckLinkContextClick.decide(.leftMouseDown, modifiers: [], link: page, inTextView: false), DeckLinkContextClick.none,
                       "a plain click is the link's own")
        XCTAssertEqual(DeckLinkContextClick.decide(.rightMouseDown, modifiers: [], link: URL(string: "mailto:a@b.com")!, inTextView: false),
                       DeckLinkContextClick.none, "no menu of Deck's for mailto:")
        let path = URL(string: "deck-path:Sources/a.swift")!
        XCTAssertEqual(DeckLinkContextClick.decide(.rightMouseDown, modifiers: [], link: path, inTextView: false), .ownMenu(path))
    }

    /// The link a right-click lands on is the one the hover last saw, while the pointer stays.
    func testTheLinkUnderAPress() {
        DeckLinkHover.enter(page, at: NSPoint(x: 100, y: 200))
        defer { DeckLinkHover.leave(page) }
        XCTAssertEqual(DeckLinkHover.link(at: NSPoint(x: 100, y: 200)), page)
        XCTAssertEqual(DeckLinkHover.link(at: NSPoint(x: 102, y: 199)), page)
        XCTAssertNil(DeckLinkHover.link(at: NSPoint(x: 140, y: 200)), "the pointer moved off since")
        let other = URL(string: "https://example.org/")!
        DeckLinkHover.leave(other)
        XCTAssertEqual(DeckLinkHover.link(at: NSPoint(x: 100, y: 200)), page, "leaving another link changes nothing")
        DeckLinkHover.leave(page)
        XCTAssertNil(DeckLinkHover.link(at: NSPoint(x: 100, y: 200)))
    }

    func testAClickOnAWebAddressOpensTheSidePanel() {
        let (store, menus, opened, _) = store()
        store.inspectorVisible = false
        XCTAssertTrue(store.openClickedLink(page, modifiers: []))
        XCTAssertEqual(store.previewItem?.content, .web(page))
        XCTAssertTrue(store.inspectorVisible, "the side panel opens")
        XCTAssertEqual(menus(), [], "no menu on a click")
        XCTAssertEqual(opened(), [])
    }

    func testCommandClickOpensTheBrowserAtOnce() {
        let (store, menus, opened, _) = store()
        XCTAssertTrue(store.openClickedLink(page, modifiers: .command))
        XCTAssertEqual(opened(), [page])
        XCTAssertEqual(menus(), [])
        XCTAssertNil(store.previewItem)
    }

    func testControlClickOpensTheMenu() {
        let (store, menus, opened, _) = store()
        XCTAssertTrue(store.openClickedLink(page, modifiers: .control))
        XCTAssertEqual(menus(), [page])
        XCTAssertEqual(opened(), [])
        XCTAssertNil(store.previewItem)
    }

    func testOtherLinksKeepWhatTheyDid() throws {
        let (store, menus, opened, _) = store()
        XCTAssertFalse(store.openClickedLink(URL(string: "mailto:a@b.com")!, modifiers: []), "the system's to open")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("deck-link-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("a.txt")
        try "hello\n".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertTrue(store.openClickedLink(URL(fileURLWithPath: file.path), modifiers: []))
        guard case .text(let preview, _, _)? = store.previewItem?.content else {
            return XCTFail("a file still opens in the Preview tab")
        }
        XCTAssertEqual(preview.content, "hello\n")
        XCTAssertEqual(menus(), [])
        XCTAssertEqual(opened(), [])
    }

    func testTheMenuItems() {
        XCTAssertEqual(DeckLinkMenuItem.items(for: page).map(\.title), ["在侧边栏打开", "在浏览器中打开", "复制链接"])
        XCTAssertEqual(DeckLinkMenuItem.items(for: page).map(\.englishTitle), ["Open in Side Panel", "Open in Browser", "Copy Link"])
        XCTAssertEqual(DeckLinkMenuItem.items(for: URL(string: "deck-path:Sources/a.swift")!).map(\.title), ["在侧边栏打开", "复制路径"])
        XCTAssertEqual(DeckLinkMenuItem.items(for: URL(string: "mailto:a@b.com")!), [])
        for item in DeckLinkMenuItem.allCases {
            XCTAssertNotNil(NSImage(systemSymbolName: item.systemImage, accessibilityDescription: nil), item.systemImage)
        }
    }

    func testOpenInSidePanel() {
        let (store, _, opened, _) = store()
        store.inspectorVisible = false
        store.performLinkMenuItem(.sidePanel, url: page)
        XCTAssertEqual(store.previewItem?.content, .web(page))
        XCTAssertTrue(store.inspectorVisible, "the side panel opens")
        XCTAssertEqual(opened(), [])
    }

    func testOpenInBrowser() {
        let (store, _, opened, _) = store()
        store.performLinkMenuItem(.browser, url: page)
        XCTAssertEqual(opened(), [page])
        XCTAssertNil(store.previewItem)
    }

    func testCopyLink() {
        let (store, _, opened, pasteboard) = store()
        pasteboard.clearContents()
        pasteboard.setString("before", forType: .string)
        store.performLinkMenuItem(.copy, url: page)
        XCTAssertEqual(pasteboard.string(forType: .string), "https://example.com/docs?q=1#top")
        XCTAssertEqual(store.toastMessage, "已复制链接")
        XCTAssertEqual(opened(), [])
        XCTAssertNil(store.previewItem)
    }

    /// The AppKit menu the click pops up: its items, in order, each doing its action.
    func testTheMenuThatPopsUp() throws {
        let (store, _, opened, pasteboard) = store()
        let menu = DeckLinkMenu.makeMenu(page, store: store)
        XCTAssertEqual(menu.items.map(\.title), ["在侧边栏打开", "在浏览器中打开", "复制链接"])
        XCTAssertEqual(menu.items.map { $0.identifier?.rawValue }, ["Open in Side Panel", "Open in Browser", "Copy Link"])
        XCTAssertTrue(menu.items.allSatisfy { $0.isEnabled && $0.image != nil })

        // What choosing an item does: its action sent to its target (with no app running in the
        // test, `performActionForItem` has no one to send it).
        func choose(_ index: Int) throws {
            let item = menu.items[index]
            let target = try XCTUnwrap(item.target as? NSObject)
            _ = target.perform(try XCTUnwrap(item.action), with: item)
        }
        try choose(1)
        XCTAssertEqual(opened(), [page])
        try choose(2)
        XCTAssertEqual(pasteboard.string(forType: .string), page.absoluteString)
        try choose(0)
        XCTAssertEqual(store.previewItem?.content, .web(page))
    }

    func testCopyPath() {
        let (store, _, _, pasteboard) = store()
        store.performLinkMenuItem(.copyPath, url: DeckMarkdownLinks.pathURL("Sources/My File.swift:42")!)
        XCTAssertEqual(pasteboard.string(forType: .string), "Sources/My File.swift:42")
        XCTAssertEqual(store.toastMessage, "已复制路径")
        store.performLinkMenuItem(.copyPath, url: URL(fileURLWithPath: "/tmp/a b.txt"))
        XCTAssertEqual(pasteboard.string(forType: .string), "/tmp/a b.txt")
        XCTAssertNil(store.previewItem)
    }

    /// A selectable text's own context menu: the link's items at the top, AppKit's link items
    /// gone, the text's other items kept.
    func testTheLinkItemsGoIntoATextsOwnMenu() throws {
        let (store, _, opened, _) = store()
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "Open Link", action: Selector(("openLink:")), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Copy Link", action: Selector(("copyLink:")), keyEquivalent: ""))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Look Up", action: Selector(("_rvMenuItemAction")), keyEquivalent: ""))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: ""))
        DeckLinkMenu.merge(page, into: menu, store: store)
        XCTAssertEqual(menu.items.map { $0.isSeparatorItem ? "-" : $0.title },
                       ["在侧边栏打开", "在浏览器中打开", "复制链接", "-", "Look Up", "-", "Copy"])
        DeckLinkMenu.merge(page, into: menu, store: store)
        XCTAssertEqual(menu.numberOfItems, 7, "put in once")
        let browser = menu.items[1]
        _ = (try XCTUnwrap(browser.target as? NSObject)).perform(try XCTUnwrap(browser.action), with: browser)
        XCTAssertEqual(opened(), [page])

        let plain = NSMenu()
        plain.addItem(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: ""))
        DeckLinkMenu.merge(URL(string: "mailto:a@b.com")!, into: plain, store: store)
        XCTAssertEqual(plain.items.map(\.title), ["Copy"], "no items of Deck's for mailto:")
    }

    /// The `openURL` action the window's views (and the subagent sheet) get.
    func testTheWindowsOpenURLActionOpensTheSidePanel() {
        let (store, menus, _, _) = store()
        let action = store.linkOpenURLAction
        action(page)
        XCTAssertEqual(menus(), [])
        XCTAssertEqual(store.previewItem?.content, .web(page))
    }
}
