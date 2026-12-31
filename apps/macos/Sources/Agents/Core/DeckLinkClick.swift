import AppKit
import Foundation

/// What a click on a link in Deck does. Every link Deck shows goes through the window's
/// `openURL` action (`FugueDeckApp`): the conversation's Markdown links and the bare web
/// addresses it makes links of, tool rows (a fetched page, a file read or written), the
/// inspector, the subagent sheet.
///
/// - A click opens the link in the side panel: a web address in the Preview's browser, a file
///   path or `file:` link in the Preview tab, an image in the lightbox. Other schemes (mailto:,
///   another app's) go to the system.
/// - ⌘-click on a web address opens it in the default browser, as ⌘-click opens a link in
///   Fugue's terminal.
/// - A right-click (or control-click) opens the link's menu at the pointer
///   (`DeckLinkMenuItem.items(for:)`, `DeckLinkContextMenu`). A control-click that still reaches
///   the `openURL` action opens the same menu.
public enum DeckLinkClick: Equatable {
    /// The link's menu (`DeckLinkMenu`).
    case menu(URL)
    case browser(URL)
    /// Opened by Deck (`DeckStore.openLinkInPreview`), or by the system for other schemes.
    case deck(URL)

    public static func route(_ url: URL, modifiers: NSEvent.ModifierFlags) -> DeckLinkClick {
        if modifiers.contains(.control), !DeckLinkMenuItem.items(for: url).isEmpty {
            return .menu(url)
        }
        if modifiers.contains(.command), DeckLinkMenuItem.isWeb(url) {
            return .browser(url)
        }
        return .deck(url)
    }

    /// A press that asks for a context menu: a right-click, or a control-click without ⌘.
    public static func isContextClick(_ type: NSEvent.EventType, modifiers: NSEvent.ModifierFlags) -> Bool {
        switch type {
        case .rightMouseDown:
            return true
        case .leftMouseDown:
            let flags = modifiers.intersection(.deviceIndependentFlagsMask)
            return flags.contains(.control) && !flags.contains(.command)
        default:
            return false
        }
    }
}

/// The items of a link's menu, in their order. Deck's UI is Chinese and has no localization
/// table of its own (every Deck string is written in Chinese where it is used), so each item
/// carries its English name beside its title; the menu uses it as the item's identifier, which
/// UI automation reads.
public enum DeckLinkMenuItem: CaseIterable, Equatable, Sendable {
    /// The side panel: the Preview's browser for a web address, the Preview tab for a file.
    case sidePanel
    /// The default browser.
    case browser
    case copy
    /// A file of a remote host: saved in this Mac's Downloads folder.
    case download
    /// A file path's menu: the path as the link names it.
    case copyPath
    /// A file of this Mac: selected in Finder; a folder opened there (`DeckFinderReveal`).
    case revealInFinder

    /// A web address: 在侧边栏打开, 在浏览器中打开, 复制链接. A file path (`deck-path:`,
    /// `file:`, a Windows path, a relative Markdown link): 在侧边栏打开, 复制路径, with 下载
    /// between them when the file is on a remote host (`remote`), and 在 Finder 中显示 after them
    /// when the conversation's files are on this Mac (`onThisMac`). Nothing for an image
    /// (lightbox), mailto: or another app's scheme: no menu of Deck's.
    public static func items(for url: URL, remote: Bool = false, onThisMac: Bool = false) -> [DeckLinkMenuItem] {
        if isWeb(url) { return [.sidePanel, .browser, .copy] }
        guard path(of: url) != nil else { return [] }
        if remote { return [.sidePanel, .download, .copyPath] }
        return onThisMac ? [.sidePanel, .copyPath, .revealInFinder] : [.sidePanel, .copyPath]
    }

    static func isWeb(_ url: URL) -> Bool {
        let scheme = url.scheme?.lowercased()
        return scheme == "http" || scheme == "https"
    }

    /// The file path a link names, as written; nil when it names none.
    static func path(of url: URL) -> String? {
        if DeckRemotePath.isDriveLetterLink(url) {
            return url.absoluteString.removingPercentEncoding ?? url.absoluteString
        }
        switch url.scheme?.lowercased() {
        case nil:
            let raw = url.relativeString
            return raw.isEmpty ? nil : (raw.removingPercentEncoding ?? raw)
        case "file":
            return DeckRemotePath.filePath(url) + (url.fragment.map { "#\($0)" } ?? "")
        case DeckPreviewTarget.pathLinkScheme:
            let raw = String(url.absoluteString.dropFirst(DeckPreviewTarget.pathLinkScheme.count + 1))
            return raw.removingPercentEncoding ?? raw
        default:
            return nil
        }
    }

    /// 在侧边栏打开 / 在浏览器中打开 / 复制链接 / 复制路径 / 在 Finder 中显示.
    public var title: String {
        switch self {
        case .sidePanel: return "在侧边栏打开"
        case .browser: return "在浏览器中打开"
        case .copy: return "复制链接"
        case .download: return "下载"
        case .copyPath: return "复制路径"
        case .revealInFinder: return "在 Finder 中显示"
        }
    }

    /// Open in Side Panel / Open in Browser / Copy Link / Copy Path / Show in Finder.
    public var englishTitle: String {
        switch self {
        case .sidePanel: return "Open in Side Panel"
        case .browser: return "Open in Browser"
        case .copy: return "Copy Link"
        case .download: return "Download"
        case .copyPath: return "Copy Path"
        case .revealInFinder: return "Show in Finder"
        }
    }

    /// The SF Symbol beside the title.
    public var systemImage: String {
        switch self {
        case .sidePanel: return "sidebar.right"
        case .browser: return "safari"
        case .download: return "arrow.down.circle"
        case .copy, .copyPath: return "doc.on.doc"
        case .revealInFinder: return "folder"
        }
    }
}

extension DeckStore {
    /// A link clicked anywhere in Deck, with the modifier keys held (`DeckLinkClick`). False when
    /// the system is to open it.
    @discardableResult
    public func openClickedLink(_ url: URL, modifiers: NSEvent.ModifierFlags) -> Bool {
        switch DeckLinkClick.route(url, modifiers: modifiers) {
        case .menu(let url):
            if let presentLinkMenu {
                presentLinkMenu(url)
            } else {
                DeckLinkMenu.popUp(url, store: self)
            }
            return true
        case .browser(let url):
            withReachableURL(url, openExternalURL)
            return true
        case .deck(let url):
            return openLinkInPreview(url)
        }
    }

    /// An item of the menu of link `url`.
    public func performLinkMenuItem(_ item: DeckLinkMenuItem, url: URL) {
        switch item {
        case .sidePanel:
            _ = openLinkInPreview(url)
        case .browser:
            withReachableURL(url, openExternalURL)
        case .download:
            if let ref = remoteFileRef(forLink: url) {
                downloadRemoteFile(ref)
            } else {
                showToast("这个文件不在远端主机上")
            }
        case .revealInFinder:
            revealInFinder(url)
        case .copy, .copyPath:
            let text = item == .copy ? url.absoluteString : (DeckLinkMenuItem.path(of: url) ?? url.absoluteString)
            let pasteboard = linkPasteboard()
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
            showToast(item == .copy ? "已复制链接" : "已复制路径")
        }
    }
}
