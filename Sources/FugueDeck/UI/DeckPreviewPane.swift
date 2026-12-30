import AppKit
import SwiftUI
import WebKit

/// The inspector's Preview tab: what was clicked last in the conversation or the file tree. A
/// toolbar names it and carries what can be done with it (copy, cite, open elsewhere, close);
/// under it the file's text with line numbers, the image, the video, or the web page.
struct DeckPreviewPane: View {
    @Bindable var store: DeckStore
    let item: DeckPreviewItem
    let palette: DeckPalette

    @State private var showMarkdownSource = false
    @State private var imageActualSize = false

    private var activeWebModel: DeckWebPreviewModel {
        DeckBrowserManager.shared.model(for: item, threadKey: store.previewOwnerKey)
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
                .padding(.horizontal, 10)
                .frame(height: 38)
            if case .web = item.content {
                DeckAgentBrowserBanner(manager: DeckBrowserManager.shared, palette: palette)
                DeckWebPageTabsBar(store: store, manager: DeckBrowserManager.shared, currentPageID: DeckBrowserManager.normalizedPageID(item.reuseKey), palette: palette)
                DeckWebAddressBar(model: activeWebModel, palette: palette)
            }
            Rectangle().fill(palette.border).frame(height: 1)
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onChange(of: item.id) { _, _ in
            showMarkdownSource = false
            imageActualSize = false
        }
    }

    // MARK: Toolbar

    private var toolbar: some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 11.5))
                .foregroundStyle(palette.fgSecondary)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.fg)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(palette.fgTertiary)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
            }
            .deckHelp(subtitle.isEmpty ? title : subtitle)
            Spacer(minLength: 6)
            // One row of buttons, evenly spaced: the page's own and Close, as the web
            // navigation buttons are among themselves (the header's wider spacing put Close
            // further off than the rest).
            HStack(spacing: 2) {
                actions
                if let remote = item.remote {
                    DeckIconButton(systemImage: "arrow.down.circle", palette: palette, size: 25, iconSize: 11, helpText: "下载到本机") {
                        store.downloadRemoteFile(remote)
                    }
                }
                DeckIconButton(systemImage: "xmark", palette: palette, size: 25, iconSize: 11, helpText: "关闭预览") {
                    store.closePreview()
                }
            }
        }
    }

    @ViewBuilder
    private var actions: some View {
        switch item.content {
        case .text(let file, let path, _):
            if isMarkdown(file.rel_path) {
                DeckIconButton(
                    systemImage: showMarkdownSource ? "doc.richtext" : "chevron.left.forwardslash.chevron.right",
                    palette: palette, size: 25, iconSize: 11,
                    helpText: showMarkdownSource ? "显示渲染效果" : "显示源码"
                ) { showMarkdownSource.toggle() }
            }
            DeckIconButton(systemImage: "at", palette: palette, size: 25, iconSize: 11, helpText: "引用此文件到输入框") {
                store.attachContextChip(path: citePath(file: file, path: path))
            }
            DeckIconButton(systemImage: "doc.on.doc", palette: palette, size: 25, iconSize: 11, helpText: "复制文件内容") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(file.content, forType: .string)
                store.showToast("已复制文件内容")
            }
            if let path {
                openWithDefaultAppButton(path)
            }
        case .image(let path):
            DeckIconButton(
                systemImage: imageActualSize ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                palette: palette, size: 25, iconSize: 11,
                helpText: imageActualSize ? "适应窗口" : "实际大小"
            ) { imageActualSize.toggle() }
            DeckIconButton(systemImage: "doc.on.doc", palette: palette, size: 25, iconSize: 11, helpText: "复制图片") {
                if let image = NSImage(contentsOfFile: path) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.writeObjects([image])
                    store.showToast("已复制图片")
                }
            }
            openWithDefaultAppButton(path)
        case .video(let path):
            openWithDefaultAppButton(path)
        case .web:
            DeckWebNavigationButtons(model: activeWebModel, palette: palette)
        case .unavailable(_, _, let path):
            if let path {
                openWithDefaultAppButton(path)
            }
        }
    }

    private func openWithDefaultAppButton(_ path: String) -> some View {
        DeckIconButton(systemImage: "arrow.up.forward.app", palette: palette, size: 25, iconSize: 11, helpText: "用默认应用打开") {
            NSWorkspace.shared.open(URL(fileURLWithPath: path))
        }
    }

    /// Workspace files are cited by their workspace path, others by their full path.
    private func citePath(file: DeckFilePreview, path: String?) -> String {
        guard let path else { return file.rel_path }
        let cwd = store.activeThreadCwd
        if !cwd.isEmpty, path.hasPrefix(cwd + "/") {
            return String(path.dropFirst(cwd.count + 1))
        }
        return path
    }

    private var icon: String {
        switch item.content {
        case .text: return "doc.text"
        case .image: return "photo"
        case .video: return "film"
        case .web: return "globe"
        case .unavailable: return "doc.questionmark"
        }
    }

    private var title: String {
        switch item.content {
        case .text(let file, _, _): return (file.rel_path as NSString).lastPathComponent
        case .image(let path), .video(let path): return (path as NSString).lastPathComponent
        case .web(let url):
            let model = activeWebModel
            return model.title.isEmpty ? (url.host ?? url.absoluteString) : model.title
        case .unavailable(let title, _, _): return title
        }
    }

    private var subtitle: String {
        if let remote = item.remote {
            // The folder on the remote host, not this Mac's copy.
            let path = remote.path
            guard let cut = path.lastIndex(where: { $0 == "/" || $0 == "\\" }) else { return "" }
            return String(path[..<cut])
        }
        switch item.content {
        case .text(let file, let path, _):
            let shown = path.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? file.rel_path
            return (shown as NSString).deletingLastPathComponent
        case .image(let path), .video(let path):
            return ((path as NSString).abbreviatingWithTildeInPath as NSString).deletingLastPathComponent
        case .web(let url):
            return activeWebModel.url?.host ?? url.host ?? ""
        case .unavailable: return ""
        }
    }

    private func isMarkdown(_ path: String) -> Bool {
        ["md", "markdown", "mdx"].contains((path as NSString).pathExtension.lowercased())
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        switch item.content {
        case .text(let file, _, let line):
            if isMarkdown(file.rel_path) && !showMarkdownSource && file.content.utf8.count < 400_000 {
                ScrollView {
                    DeckMarkdownView(markdown: file.content, palette: palette)
                        .environment(\.deckTextSelectable, true)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .background(palette.inspectorBg)
            } else {
                DeckPreviewTextView(file: file, targetLine: line, palette: palette)
                    .id(item.id)
            }
        case .image(let path):
            DeckPreviewImageView(path: path, actualSize: imageActualSize, palette: palette)
                .id(item.id)
        case .video(let path):
            DeckVideoPreviewView(store: store, item: item.id, path: path, palette: palette)
                .id(item.id)
        case .web(let url):
            let model = activeWebModel
            DeckWebView(model: model)
                .id("\(store.previewOwnerKey)::\(model.pageID)")
                .onAppear { model.show(url, for: item.id) }
                .onChange(of: item.id) { _, id in model.show(url, for: id) }
        case .unavailable(let title, let reason, let path):
            VStack(spacing: 10) {
                Image(systemName: "doc.questionmark")
                    .font(.system(size: 26))
                    .foregroundStyle(palette.fgTertiary)
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(palette.fg)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                Text(reason)
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.fgTertiary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 280)
                    .textSelection(.enabled)
                if let path {
                    Button("用默认应用打开") {
                        NSWorkspace.shared.open(URL(fileURLWithPath: path))
                    }
                    .controlSize(.small)
                    .padding(.top, 4)
                }
                if let remote = item.remote {
                    Button("下载到本机") {
                        store.downloadRemoteFile(remote)
                    }
                    .controlSize(.small)
                    .padding(.top, 4)
                }
            }
            .padding(24)
        }
    }
}

// MARK: - Text

/// A file's text with line numbers and syntax colours; the line a link pointed at is marked and
/// scrolled to.
private struct DeckPreviewTextView: View {
    let file: DeckFilePreview
    let targetLine: Int?
    let palette: DeckPalette

    /// Laid out whole, so each line can be selected; a lazy stack of selectable text is what
    /// live-locked the conversation (AppKit selection views in lazy rows). Longer files show
    /// their beginning and open whole in their app.
    private static let maxLines = 2_000

    var body: some View {
        let lines = file.content.split(separator: "\n", omittingEmptySubsequences: false)
        let shown = lines.prefix(Self.maxLines)
        let language = DeckCodeTokenizer.inferLanguage(fromFilePath: file.rel_path)
        let gutter = CGFloat(String(shown.count).count) * 7.5 + 14
        ScrollViewReader { proxy in
            ScrollView([.vertical, .horizontal]) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(shown.enumerated()), id: \.offset) { idx, line in
                        HStack(alignment: .top, spacing: 0) {
                            Text("\(idx + 1)")
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(idx + 1 == targetLine ? palette.fg : palette.fgTertiary.opacity(0.75))
                                .monospacedDigit()
                                .frame(width: gutter, alignment: .trailing)
                                .padding(.trailing, 10)
                            Text(DeckCodeHighlighter.highlightLine(String(line), language: language, palette: palette))
                                .font(.system(size: 11.5, design: .monospaced))
                                .textSelection(.enabled)
                                .fixedSize(horizontal: true, vertical: false)
                                .padding(.trailing, 14)
                        }
                        .padding(.vertical, 1.5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(idx + 1 == targetLine ? palette.accentSoft : Color.clear)
                        .id(idx + 1)
                    }
                    if file.truncated || lines.count > Self.maxLines {
                        Text("… 只显示了前 \(shown.count) 行（文件共 \(DeckByteSize.format(file.size))）")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgTertiary)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                    }
                }
                .padding(.vertical, 8)
            }
            .background(palette.codeBg)
            .onAppear {
                guard let targetLine, targetLine > 1 else { return }
                DispatchQueue.main.async {
                    // x: 0 keeps the line numbers in view; .center would scroll sideways too.
                    proxy.scrollTo(min(targetLine, shown.count), anchor: UnitPoint(x: 0, y: 0.5))
                }
            }
        }
    }
}

enum DeckByteSize {
    static func format(_ bytes: UInt64) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        if bytes < 1024 * 1024 { return String(format: "%.1f KB", Double(bytes) / 1024.0) }
        return String(format: "%.1f MB", Double(bytes) / (1024.0 * 1024.0))
    }
}

// MARK: - Image

/// An image fitted to the pane (never enlarged past its size), or at its actual size to scroll
/// around; its pixel size and file size under it.
private struct DeckPreviewImageView: View {
    let path: String
    let actualSize: Bool
    let palette: DeckPalette

    @State private var image: NSImage?
    @State private var failed = false

    var body: some View {
        VStack(spacing: 0) {
            Group {
                if let image {
                    if actualSize {
                        ScrollView([.vertical, .horizontal]) {
                            Image(nsImage: image)
                                .padding(12)
                        }
                    } else {
                        Image(nsImage: image)
                            .resizable()
                            .interpolation(.high)
                            .aspectRatio(contentMode: .fit)
                            .frame(maxWidth: image.size.width, maxHeight: image.size.height)
                            .padding(14)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                } else if failed {
                    Text("无法读取图片")
                        .font(.system(size: 12))
                        .foregroundStyle(palette.fgTertiary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    Color.clear
                }
            }
            .background(palette.codeBg)
            if let image {
                Rectangle().fill(palette.border).frame(height: 1)
                Text(info(image))
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(palette.fgTertiary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
            }
        }
        .task(id: path) {
            let loaded = await Task.detached(priority: .userInitiated) { NSImage(contentsOfFile: path) }.value
            image = loaded
            failed = loaded == nil
        }
    }

    private func info(_ image: NSImage) -> String {
        let rep = image.representations.first
        let pixels = rep.map { "\($0.pixelsWide) × \($0.pixelsHigh)" } ?? "\(Int(image.size.width)) × \(Int(image.size.height))"
        let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.uint64Value
        return [pixels, size.map(DeckByteSize.format)].compactMap { $0 }.joined(separator: " · ")
    }
}

// MARK: - Web

/// Weak message-handler bridge so `WKUserContentController` never retains `DeckWebPreviewModel`.
private final class DeckWeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: DeckWebPreviewModel?
    init(target: DeckWebPreviewModel) { self.target = target }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        MainActor.assumeIsolated {
            switch message.name {
            case "fugueConsole":
                target?.recordConsoleMessage(message.body)
            case "fugueNetwork":
                target?.recordNetworkMessage(message.body)
            default:
                break
            }
        }
    }
}

/// An isolated side-panel web view owned by `(threadKey, pageID)` inside `DeckBrowserManager`.
/// It keeps its own history, scroll position, DOM state, console logs, and network logs while
/// other threads or `--id` pages run independently.
@MainActor
@Observable
final class DeckWebPreviewModel: NSObject, WKNavigationDelegate, WKUIDelegate {
    static let shared = DeckWebPreviewModel(pageID: "default", threadKey: "__shared__")

    let pageID: String
    let threadKey: String
    let ephemeral: Bool

    var title = ""
    var url: URL?
    var canGoBack = false
    var canGoForward = false
    var isLoading = false
    var progress: Double = 0
    var failure: String?

    @ObservationIgnored private var observations: [NSKeyValueObservation] = []
    @ObservationIgnored private var shownItem: UUID?
    @ObservationIgnored private var consoleEntries: [DeckBrowserConsoleEntry] = []
    @ObservationIgnored private var networkEntries: [DeckBrowserNetworkEntry] = []
    @ObservationIgnored private var navigationWaiters: [CheckedContinuation<String?, Never>] = []

    init(pageID: String, threadKey: String, ephemeral: Bool = false) {
        self.pageID = pageID
        self.threadKey = threadKey
        self.ephemeral = ephemeral
        super.init()
    }

    @ObservationIgnored lazy var webView: WKWebView = {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = ephemeral ? .nonPersistent() : .default()
        let contentController = WKUserContentController()
        let script = WKUserScript(
            source: DeckBrowserManager.telemetryUserScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        )
        contentController.addUserScript(script)
        let proxy = DeckWeakScriptMessageHandler(target: self)
        contentController.add(proxy, name: "fugueConsole")
        contentController.add(proxy, name: "fugueNetwork")
        configuration.userContentController = contentController
        // A remote host's page, read through its server (`DeckRemoteFileSchemeHandler`).
        configuration.setURLSchemeHandler(DeckRemoteFileSchemeHandler.shared, forURLScheme: DeckRemoteFileSchemeHandler.scheme)

        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 960, height: 720), configuration: configuration)
        view.navigationDelegate = self
        view.uiDelegate = self
        view.allowsBackForwardNavigationGestures = true
        view.allowsMagnification = true
        observations = [
            view.observe(\.title, options: [.new]) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.title = view.title ?? "" }
            },
            view.observe(\.url, options: [.new]) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.url = view.url }
            },
            view.observe(\.canGoBack, options: [.new]) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.canGoBack = view.canGoBack }
            },
            view.observe(\.canGoForward, options: [.new]) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.canGoForward = view.canGoForward }
            },
            view.observe(\.isLoading, options: [.new]) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.isLoading = view.isLoading }
            },
            view.observe(\.estimatedProgress, options: [.new]) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.progress = view.estimatedProgress }
            },
        ]
        return view
    }()

    /// Loads `target` when the preview item is new; the same item shown again keeps its page.
    func show(_ target: URL, for item: UUID) {
        guard shownItem != item else { return }
        shownItem = item
        if webView.url?.absoluteString == target.absoluteString, !isLoading { return }
        load(target)
    }

    func load(_ target: URL) {
        failure = nil
        title = ""
        url = target
        if target.isFileURL {
            // A local page reads its own folder (its styles, scripts, images) and nothing else.
            webView.loadFileURL(target, allowingReadAccessTo: target.deletingLastPathComponent())
        } else {
            webView.load(URLRequest(url: target))
        }
    }

    private func awaitNextNavigation(timeoutMs: Int) async -> String? {
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        return await withCheckedContinuation { continuation in
            navigationWaiters.append(continuation)
            let waitNs = UInt64(max(100, Int(deadline.timeIntervalSinceNow * 1000))) * 1_000_000
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: waitNs)
                self?.finishNavigationWaiters(with: nil)
            }
        }
    }

    /// Loads `target` and waits for `didFinish` (or failure / timeout). Returns an error string on failure.
    func loadAndWait(_ target: URL, timeoutMs: Int) async -> String? {
        load(target)
        return await awaitNextNavigation(timeoutMs: timeoutMs)
    }

    func navigateHistoryAndWait(forward: Bool, timeoutMs: Int) async -> String? {
        if forward { webView.goForward() } else { webView.goBack() }
        return await awaitNextNavigation(timeoutMs: timeoutMs)
    }

    func reloadAndWait(timeoutMs: Int) async -> String? {
        webView.reload()
        return await awaitNextNavigation(timeoutMs: timeoutMs)
    }

    func resolveDocumentTitle() async -> String {
        if let t = webView.title, !t.isEmpty {
            title = t
            return t
        }
        if !title.isEmpty { return title }
        if let jsTitle = (try? await webView.evaluateJavaScript("document.title")) as? String, !jsTitle.isEmpty {
            title = jsTitle
            return jsTitle
        }
        return ""
    }

    func cancelPendingNavigations() {
        finishNavigationWaiters(with: "cancelled by user")
    }

    private func finishNavigationWaiters(with error: String?) {
        let waiters = navigationWaiters
        navigationWaiters.removeAll()
        for waiter in waiters {
            waiter.resume(returning: error)
        }
    }

    func recordConsoleMessage(_ body: Any) {
        guard let dict = body as? [String: Any] else { return }
        let level = (dict["level"] as? String) ?? "log"
        let message = (dict["message"] as? String) ?? ""
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        consoleEntries.append(DeckBrowserConsoleEntry(level: level, message: message, timestampMs: nowMs))
        if consoleEntries.count > 200 {
            consoleEntries.removeFirst(consoleEntries.count - 200)
        }
    }

    func recordNetworkMessage(_ body: Any) {
        guard let dict = body as? [String: Any] else { return }
        let method = (dict["method"] as? String) ?? "GET"
        let url = (dict["url"] as? String) ?? ""
        let status = (dict["status"] as? NSNumber)?.intValue ?? 0
        let ok = (dict["ok"] as? Bool) ?? (status >= 200 && status < 400)
        let durationMs = (dict["duration_ms"] as? NSNumber)?.intValue ?? 0
        let kind = (dict["kind"] as? String) ?? "fetch"
        let rawErr = (dict["error"] as? String) ?? ""
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        networkEntries.append(DeckBrowserNetworkEntry(
            method: method,
            url: url,
            status: status,
            ok: ok,
            durationMs: durationMs,
            kind: kind,
            error: rawErr.isEmpty ? nil : rawErr,
            timestampMs: nowMs
        ))
        if networkEntries.count > 300 {
            networkEntries.removeFirst(networkEntries.count - 300)
        }
    }

    func readConsoleEntries(clear: Bool) -> [DeckBrowserConsoleEntry] {
        let snapshot = consoleEntries
        if clear { consoleEntries.removeAll() }
        return snapshot
    }

    func readNetworkEntries(clear: Bool, errorsOnly: Bool) -> [DeckBrowserNetworkEntry] {
        let snapshot = errorsOnly ? networkEntries.filter { !$0.ok || $0.status >= 400 || $0.error != nil } : networkEntries
        if clear { networkEntries.removeAll() }
        return snapshot
    }

    // MARK: - Browser Use Automation Primitives

    func takeDOMSnapshot(interactiveOnly: Bool, maxElements: Int) async throws -> (text: String, elements: [[String: Any]]) {
        let js = DeckBrowserManager.snapshotJavaScript(interactiveOnly: interactiveOnly, maxElements: maxElements)
        let raw = try await webView.evaluateJavaScript(js)
        guard let jsonString = raw as? String,
              let data = jsonString.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = parsed["text"] as? String else {
            throw NSError(domain: "DeckBrowser", code: 1, userInfo: [NSLocalizedDescriptionKey: "failed to capture DOM snapshot"])
        }
        let elements = (parsed["elements"] as? [[String: Any]]) ?? []
        return (text, elements)
    }

    /// Dispatches a real AppKit mouse event (`isTrusted: true` inside WebKit) at viewport CSS `(x, y)`
    /// when the webView is attached to an on-screen NSWindow. Returns true when dispatched natively.
    private func dispatchNativeMouse(atViewportPoint pt: CGPoint, kind: String) -> Bool {
        guard let win = webView.window, webView.bounds.width > 0, webView.bounds.height > 0 else { return false }
        let localY = webView.isFlipped ? pt.y : (webView.bounds.height - pt.y)
        let localPt = NSPoint(x: pt.x, y: localY)
        guard webView.bounds.contains(localPt) else { return false }
        let winPt = webView.convert(localPt, to: nil)
        let ts = ProcessInfo.processInfo.systemUptime
        if kind == "hover" {
            if let moved = NSEvent.mouseEvent(
                with: .mouseMoved, location: winPt, modifierFlags: [],
                timestamp: ts, windowNumber: win.windowNumber, context: nil,
                eventNumber: 0, clickCount: 0, pressure: 0
            ) {
                webView.mouseMoved(with: moved)
                return true
            }
            return false
        }
        guard let down = NSEvent.mouseEvent(
            with: .leftMouseDown, location: winPt, modifierFlags: [],
            timestamp: ts, windowNumber: win.windowNumber, context: nil,
            eventNumber: 1, clickCount: 1, pressure: 1.0
        ),
        let up = NSEvent.mouseEvent(
            with: .leftMouseUp, location: winPt, modifierFlags: [],
            timestamp: ts + 0.015, windowNumber: win.windowNumber, context: nil,
            eventNumber: 2, clickCount: 1, pressure: 0.0
        ) else { return false }
        webView.mouseDown(with: down)
        webView.mouseUp(with: up)
        return true
    }

    func clickElement(target: String, forceJS: Bool = false) async throws -> String {
        let resolver = DeckBrowserManager.targetResolverEntryJS(target)
        let locateJS = """
        (function() {
          var entry = \(resolver);
          if (!entry || !entry.el) return JSON.stringify({ ok: false, error: 'element not found' });
          var el = entry.el;
          try { el.scrollIntoView({ block: 'center', inline: 'center' }); } catch (_) {}
          var rect = el.getBoundingClientRect();
          var cx = (entry.ox || 0) + rect.left + rect.width / 2;
          var cy = (entry.oy || 0) + rect.top + rect.height / 2;
          var label = (el.innerText || el.getAttribute('aria-label') || el.tagName || '').trim().slice(0, 60);
          return JSON.stringify({ ok: true, cx: cx, cy: cy, w: rect.width, h: rect.height, label: label });
        })();
        """
        let loc = try await evalJSONStatus(locateJS)
        let label = (loc["label"] as? String) ?? target

        if !forceJS,
           let cx = (loc["cx"] as? NSNumber)?.doubleValue,
           let cy = (loc["cy"] as? NSNumber)?.doubleValue,
           let w = (loc["w"] as? NSNumber)?.doubleValue, w > 0,
           dispatchNativeMouse(atViewportPoint: CGPoint(x: cx, y: cy), kind: "click") {
            try? await Task.sleep(nanoseconds: 40_000_000)
            return "Clicked \(target)\(label.isEmpty ? "" : " (\(label))") [native]"
        }

        let jsClick = """
        (function() {
          var entry = \(resolver);
          if (!entry || !entry.el) return JSON.stringify({ ok: false, error: 'element not found' });
          var el = entry.el;
          var w = entry.win || window;
          try { el.focus(); } catch (_) {}
          var rect = el.getBoundingClientRect();
          var opts = { bubbles: true, cancelable: true, composed: true, view: w, clientX: rect.left + rect.width/2, clientY: rect.top + rect.height/2 };
          if (typeof w.PointerEvent === 'function') {
            el.dispatchEvent(new w.PointerEvent('pointerdown', opts));
          }
          el.dispatchEvent(new w.MouseEvent('mousedown', opts));
          if (typeof w.PointerEvent === 'function') {
            el.dispatchEvent(new w.PointerEvent('pointerup', opts));
          }
          el.dispatchEvent(new w.MouseEvent('mouseup', opts));
          el.click();
          return JSON.stringify({ ok: true });
        })();
        """
        _ = try await evalJSONStatus(jsClick)
        return "Clicked \(target)\(label.isEmpty ? "" : " (\(label))")"
    }

    func hoverElement(target: String) async throws -> String {
        let resolver = DeckBrowserManager.targetResolverEntryJS(target)
        let js = """
        (function() {
          var entry = \(resolver);
          if (!entry || !entry.el) return JSON.stringify({ ok: false, error: 'element not found' });
          var el = entry.el;
          var w = entry.win || window;
          try { el.scrollIntoView({ block: 'center', inline: 'center' }); } catch (_) {}
          var rect = el.getBoundingClientRect();
          var cx = (entry.ox || 0) + rect.left + rect.width / 2;
          var cy = (entry.oy || 0) + rect.top + rect.height / 2;
          var opts = { bubbles: true, cancelable: true, composed: true, view: w, clientX: rect.left + rect.width/2, clientY: rect.top + rect.height/2 };
          if (typeof w.PointerEvent === 'function') {
            el.dispatchEvent(new w.PointerEvent('pointerover', opts));
            el.dispatchEvent(new w.PointerEvent('pointerenter', Object.assign({}, opts, { bubbles: false })));
          }
          el.dispatchEvent(new w.MouseEvent('mouseover', opts));
          el.dispatchEvent(new w.MouseEvent('mouseenter', Object.assign({}, opts, { bubbles: false })));
          el.dispatchEvent(new w.MouseEvent('mousemove', opts));
          return JSON.stringify({ ok: true, cx: cx, cy: cy });
        })();
        """
        let res = try await evalJSONStatus(js)
        if let cx = (res["cx"] as? NSNumber)?.doubleValue,
           let cy = (res["cy"] as? NSNumber)?.doubleValue {
            _ = dispatchNativeMouse(atViewportPoint: CGPoint(x: cx, y: cy), kind: "hover")
        }
        return "Hovered \(target)"
    }

    func fillElement(target: String, value: String) async throws -> String {
        let resolver = DeckBrowserManager.targetResolverEntryJS(target)
        let valLiteral = DeckBrowserManager.jsStringLiteral(value)
        let js = """
        (function() {
          var entry = \(resolver);
          if (!entry || !entry.el) return JSON.stringify({ ok: false, error: 'element not found' });
          var el = entry.el;
          var w = entry.win || window;
          try { el.scrollIntoView({ block: 'center', inline: 'center' }); } catch (_) {}
          try { el.focus(); } catch (_) {}
          var val = \(valLiteral);
          var tag = (el.tagName || '').toLowerCase();
          if (tag === 'input' || tag === 'textarea') {
            var ctor = tag === 'textarea' ? w.HTMLTextAreaElement : w.HTMLInputElement;
            var setter = ctor && Object.getOwnPropertyDescriptor(ctor.prototype, 'value');
            if (setter && setter.set) setter.set.call(el, val);
            else el.value = val;
            el.dispatchEvent(new w.Event('input', { bubbles: true, composed: true }));
            el.dispatchEvent(new w.Event('change', { bubbles: true, composed: true }));
          } else if (tag === 'select') {
            el.value = val;
            el.dispatchEvent(new w.Event('change', { bubbles: true, composed: true }));
          } else if (el.isContentEditable) {
            el.textContent = val;
            el.dispatchEvent(new w.Event('input', { bubbles: true, composed: true }));
          } else {
            return JSON.stringify({ ok: false, error: 'element is not editable: ' + tag });
          }
          return JSON.stringify({ ok: true, tag: tag });
        })();
        """
        _ = try await evalJSONStatus(js)
        return "Filled \(target)"
    }

    func selectOption(target: String, value: String) async throws -> String {
        let resolver = DeckBrowserManager.targetResolverEntryJS(target)
        let valLiteral = DeckBrowserManager.jsStringLiteral(value)
        let js = """
        (function() {
          var entry = \(resolver);
          if (!entry || !entry.el) return JSON.stringify({ ok: false, error: 'element not found' });
          var el = entry.el;
          var w = entry.win || window;
          if ((el.tagName || '').toLowerCase() !== 'select') {
            return JSON.stringify({ ok: false, error: 'target is not a <select> element' });
          }
          var want = \(valLiteral);
          var matched = null;
          for (var i = 0; i < el.options.length; i++) {
            var opt = el.options[i];
            if (opt.value === want || opt.text.trim() === want) { matched = opt; break; }
          }
          if (!matched) {
            return JSON.stringify({ ok: false, error: 'option not found: ' + want });
          }
          el.value = matched.value;
          el.dispatchEvent(new w.Event('input', { bubbles: true, composed: true }));
          el.dispatchEvent(new w.Event('change', { bubbles: true, composed: true }));
          return JSON.stringify({ ok: true, value: matched.value, label: matched.text.trim() });
        })();
        """
        let res = try await evalJSONStatus(js)
        let label = (res["label"] as? String) ?? value
        return "Selected \(label) on \(target)"
    }

    func pressKey(key: String, target: String?) async throws -> String {
        let parts = key.split(separator: "+").map { String($0).trimmingCharacters(in: .whitespaces) }
        let mainKey = parts.last ?? key
        let mods = Set(parts.dropLast().map { $0.lowercased() })
        let keyLiteral = DeckBrowserManager.jsStringLiteral(mainKey)
        let resolverJS = target.map { DeckBrowserManager.targetResolverEntryJS($0) }
            ?? "({ el: document.activeElement || document.body, doc: document, win: window, ox: 0, oy: 0 })"
        let js = """
        (function() {
          var entry = \(resolverJS);
          if (!entry || !entry.el) return JSON.stringify({ ok: false, error: 'target element not found' });
          var el = entry.el;
          var w = entry.win || window;
          try { el.focus(); } catch (_) {}
          var key = \(keyLiteral);
          var opts = {
            key: key,
            code: key,
            bubbles: true,
            cancelable: true,
            composed: true,
            metaKey: \(mods.contains("cmd") || mods.contains("meta") ? "true" : "false"),
            ctrlKey: \(mods.contains("ctrl") || mods.contains("control") ? "true" : "false"),
            altKey: \(mods.contains("alt") || mods.contains("opt") || mods.contains("option") ? "true" : "false"),
            shiftKey: \(mods.contains("shift") ? "true" : "false")
          };
          el.dispatchEvent(new w.KeyboardEvent('keydown', opts));
          el.dispatchEvent(new w.KeyboardEvent('keypress', opts));
          el.dispatchEvent(new w.KeyboardEvent('keyup', opts));
          if (key === 'Enter' && el.form) {
            try { el.form.requestSubmit ? el.form.requestSubmit() : el.form.submit(); } catch (_) {}
          }
          return JSON.stringify({ ok: true });
        })();
        """
        _ = try await evalJSONStatus(js)
        return "Pressed \(key)"
    }

    func scrollPage(direction: String, pixels: Int?, target: String?) async throws -> String {
        let dirLit = DeckBrowserManager.jsStringLiteral(direction)
        let amount = pixels ?? 600
        let resolverJS = target.map { DeckBrowserManager.targetResolverEntryJS($0) } ?? "null"
        let js = """
        (function() {
          var entry = \(resolverJS);
          var dir = \(dirLit);
          var px = \(amount);
          var el = entry && entry.el ? entry.el : null;
          if (el) {
            if (dir === 'top') el.scrollTop = 0;
            else if (dir === 'bottom') el.scrollTop = el.scrollHeight;
            else if (dir === 'up') el.scrollBy(0, -px);
            else if (dir === 'down') el.scrollBy(0, px);
            else if (dir === 'left') el.scrollBy(-px, 0);
            else if (dir === 'right') el.scrollBy(px, 0);
            return JSON.stringify({ ok: true, x: Math.round(el.scrollLeft), y: Math.round(el.scrollTop) });
          } else {
            if (dir === 'top') window.scrollTo(0, 0);
            else if (dir === 'bottom') window.scrollTo(0, document.documentElement.scrollHeight);
            else if (dir === 'up') window.scrollBy(0, -px);
            else if (dir === 'down') window.scrollBy(0, px);
            else if (dir === 'left') window.scrollBy(-px, 0);
            else if (dir === 'right') window.scrollBy(px, 0);
            return JSON.stringify({ ok: true, x: Math.round(window.scrollX), y: Math.round(window.scrollY) });
          }
        })();
        """
        let res = try await evalJSONStatus(js)
        let y = (res["y"] as? NSNumber)?.intValue ?? 0
        return "Scrolled \(direction) (y=\(y))"
    }

    func waitForCondition(
        text: String?,
        selector: String?,
        networkIdle: Bool = false,
        fixedMs: Int?,
        timeoutMs: Int,
        isCancelled: @escaping @MainActor () -> Bool
    ) async throws -> String {
        if let fixedMs, text == nil, selector == nil, !networkIdle {
            let capped = max(0, min(fixedMs, timeoutMs))
            let start = Date()
            while Date().timeIntervalSince(start) * 1000.0 < Double(capped) {
                if isCancelled() {
                    throw NSError(domain: "DeckBrowser", code: 4, userInfo: [NSLocalizedDescriptionKey: "cancelled by user"])
                }
                try? await Task.sleep(nanoseconds: 80_000_000)
            }
            return "Waited \(capped)ms"
        }

        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        var idleSince: Date? = nil
        while Date() < deadline {
            if isCancelled() {
                throw NSError(domain: "DeckBrowser", code: 4, userInfo: [NSLocalizedDescriptionKey: "cancelled by user"])
            }
            var matched = true
            if let text, !text.isEmpty {
                let lit = DeckBrowserManager.jsStringLiteral(text)
                let ok = (try? await webView.evaluateJavaScript("(document.body && document.body.innerText || '').includes(\(lit))")) as? Bool
                if ok != true { matched = false }
            }
            if matched, let selector, !selector.isEmpty {
                let resolver = DeckBrowserManager.targetResolverEntryJS(selector)
                let ok = (try? await webView.evaluateJavaScript("Boolean(\(resolver))")) as? Bool
                if ok != true { matched = false }
            }
            if matched && networkIdle {
                let inflight = ((try? await webView.evaluateJavaScript("window.__fugueInFlight || 0")) as? NSNumber)?.intValue ?? 0
                if inflight == 0 && !isLoading {
                    if let since = idleSince {
                        if Date().timeIntervalSince(since) >= 0.35 {
                            return "Network idle"
                        }
                    } else {
                        idleSince = Date()
                    }
                    matched = false
                } else {
                    idleSince = nil
                    matched = false
                }
            }
            if matched && !isLoading {
                return "Condition met"
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        throw NSError(domain: "DeckBrowser", code: 3, userInfo: [NSLocalizedDescriptionKey: "wait timed out after \(timeoutMs)ms"])
    }

    func captureScreenshot(toPath: String?, fullPage: Bool = false) async throws -> (path: String, width: Int, height: Int) {
        let config = WKSnapshotConfiguration()
        if fullPage {
            let dimJS = "JSON.stringify({ w: Math.min(4096, Math.max(document.documentElement.scrollWidth || 0, window.innerWidth || 0)), h: Math.min(12000, Math.max(document.documentElement.scrollHeight || 0, window.innerHeight || 0)) })"
            if let raw = (try? await webView.evaluateJavaScript(dimJS)) as? String,
               let data = raw.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let w = (obj["w"] as? NSNumber)?.doubleValue, w > 0,
               let h = (obj["h"] as? NSNumber)?.doubleValue, h > 0 {
                config.rect = CGRect(x: 0, y: 0, width: w, height: h)
            }
        }
        let image: NSImage = try await withCheckedThrowingContinuation { continuation in
            webView.takeSnapshot(with: config) { img, err in
                if let err { continuation.resume(throwing: err) }
                else if let img { continuation.resume(returning: img) }
                else {
                    continuation.resume(throwing: NSError(domain: "DeckBrowser", code: 5, userInfo: [NSLocalizedDescriptionKey: "empty screenshot"]))
                }
            }
        }
        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else {
            throw NSError(domain: "DeckBrowser", code: 6, userInfo: [NSLocalizedDescriptionKey: "could not encode PNG"])
        }
        let targetPath = (toPath?.isEmpty == false)
            ? (toPath! as NSString).expandingTildeInPath
            : NSTemporaryDirectory() + "fugue-browser-\(UUID().uuidString.prefix(8)).png"
        try png.write(to: URL(fileURLWithPath: targetPath), options: .atomic)
        return (targetPath, rep.pixelsWide, rep.pixelsHigh)
    }

    func evalJavaScript(_ script: String) async throws -> Any {
        let wrapped = """
        (function() {
          var __r = (function() { return (\(script)); })();
          if (__r === undefined) return JSON.stringify({ kind: 'undefined' });
          try { return JSON.stringify({ kind: 'json', value: __r }); }
          catch (_) { return JSON.stringify({ kind: 'string', value: String(__r) }); }
        })();
        """
        let raw: Any?
        do {
            raw = try await webView.evaluateJavaScript(wrapped)
        } catch {
            // Fall back to statement execution when expression wrapper fails (e.g. multi-statement JS).
            raw = try await webView.evaluateJavaScript(script)
        }
        if let s = raw as? String,
           let data = s.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let kind = obj["kind"] as? String {
            if kind == "undefined" { return NSNull() }
            return obj["value"] ?? NSNull()
        }
        return raw ?? NSNull()
    }

    private func evalJSONStatus(_ js: String) async throws -> [String: Any] {
        let raw = try await webView.evaluateJavaScript(js)
        guard let str = raw as? String,
              let data = str.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NSError(domain: "DeckBrowser", code: 2, userInfo: [NSLocalizedDescriptionKey: "unexpected JS reply"])
        }
        if (obj["ok"] as? Bool) != true {
            let msg = (obj["error"] as? String) ?? "browser action failed"
            throw NSError(domain: "DeckBrowser", code: 2, userInfo: [NSLocalizedDescriptionKey: msg])
        }
        return obj
    }

    /// What was typed in the address bar: an address, or words to search for.
    func go(to typed: String) {
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if let url = DeckPreviewTarget.webURL(text) {
            load(url)
        } else if !text.contains(" "), text.contains("."), let url = URL(string: "https://" + text), url.host != nil {
            load(url)
        } else {
            var components = URLComponents(string: "https://www.google.com/search")!
            components.queryItems = [URLQueryItem(name: "q", value: text)]
            if let url = components.url { load(url) }
        }
    }

    // A link that asks for a new window opens here.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if navigationAction.targetFrame == nil, let target = navigationAction.request.url {
            webView.load(URLRequest(url: target))
        }
        return nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        finishNavigationWaiters(with: nil)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        noteFailure(error)
        finishNavigationWaiters(with: error.localizedDescription)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        noteFailure(error)
        finishNavigationWaiters(with: error.localizedDescription)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        failure = nil
    }

    private func noteFailure(_ error: Error) {
        let nsError = error as NSError
        // A load replaced by the next one is not a failure.
        guard nsError.code != NSURLErrorCancelled else { return }
        failure = error.localizedDescription
    }
}

/// Top status bar shown whenever an Agent is driving the side-panel browser, waiting for external
/// domain approval, or stopped by the user.
private struct DeckAgentBrowserBanner: View {
    let manager: DeckBrowserManager
    let palette: DeckPalette

    var body: some View {
        VStack(spacing: 0) {
            if let approval = manager.pendingDomainApproval {
                HStack(spacing: 8) {
                    Image(systemName: "shield.lefthalf.filled")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.amber)
                    Text("Agent 请求访问外部域名 \(approval.host)")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.fg)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 4)
                    Button("允许并记住") {
                        manager.resolvePendingDomainApproval(allow: true, remember: true)
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(palette.accent)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(palette.accentSoft, in: Capsule())
                    Button("拒绝") {
                        manager.resolvePendingDomainApproval(allow: false, remember: false)
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(palette.red)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(palette.red.opacity(0.14), in: Capsule())
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(palette.amber.opacity(0.12))
            }

            if manager.activeAgentStep != nil || manager.stoppedByUser {
                HStack(spacing: 8) {
                    Circle()
                        .fill(manager.stoppedByUser ? palette.fgTertiary : palette.accent)
                        .frame(width: 7, height: 7)
                    Text(manager.stoppedByUser
                         ? "已停止 Agent 浏览器操作"
                         : "Agent 正在操作浏览器 · \(manager.activeAgentStep ?? "")")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.fg)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    if manager.stoppedByUser {
                        Button("允许继续") {
                            manager.resumeAgentControl()
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(palette.accent)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(palette.accentSoft, in: Capsule())
                    } else {
                        Button("停止") {
                            manager.stopAgentControl()
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(palette.red)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(palette.red.opacity(0.14), in: Capsule())
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(manager.stoppedByUser ? palette.cardBg : palette.accentSoft.opacity(0.65))
            }
        }
    }
}

/// Compact pill bar shown when the current conversation owns multiple named `--id` browser pages.
private struct DeckWebPageTabsBar: View {
    @Bindable var store: DeckStore
    let manager: DeckBrowserManager
    let currentPageID: String
    let palette: DeckPalette

    var body: some View {
        let owner = store.previewOwnerKey
        let pageIDs = manager.pageIDsByThread[owner] ?? []
        if pageIDs.count > 1 || manager.model(threadKey: owner, pageID: currentPageID).ephemeral {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    ForEach(pageIDs, id: \.self) { pid in
                        let selected = pid == currentPageID
                        let isEphemeral = manager.model(threadKey: owner, pageID: pid).ephemeral
                        Button {
                            let targetModel = manager.model(threadKey: owner, pageID: pid)
                            if let u = targetModel.url {
                                store.showPreview(.web(u), reuseKey: pid)
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text(pid)
                                if isEphemeral {
                                    Text("无痕")
                                        .font(.system(size: 9, weight: .medium))
                                        .foregroundStyle(palette.fgTertiary)
                                }
                            }
                            .font(.system(size: 10.5, weight: selected ? .semibold : .regular, design: .monospaced))
                            .foregroundStyle(selected ? palette.accent : palette.fgSecondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(selected ? palette.accentSoft : palette.cardBg, in: Capsule())
                            .overlay(Capsule().stroke(selected ? palette.accent.opacity(0.45) : palette.border, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 5)
            }
        }
    }
}

private struct DeckWebView: NSViewRepresentable {
    let model: DeckWebPreviewModel

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        attach(to: container)
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        if model.webView.superview !== container {
            attach(to: container)
        }
    }

    /// The web view is shared and may still sit in a container the tab showed earlier.
    private func attach(to container: NSView) {
        let webView = model.webView
        webView.removeFromSuperview()
        webView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(webView)
        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            webView.topAnchor.constraint(equalTo: container.topAnchor),
            webView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
    }
}

private struct DeckWebNavigationButtons: View {
    let model: DeckWebPreviewModel
    let palette: DeckPalette

    var body: some View {
        HStack(spacing: 2) {
            DeckIconButton(systemImage: "chevron.left", palette: palette, size: 25, iconSize: 11, helpText: "后退") {
                model.webView.goBack()
            }
            .disabled(!model.canGoBack)
            .opacity(model.canGoBack ? 1 : 0.4)
            DeckIconButton(systemImage: "chevron.right", palette: palette, size: 25, iconSize: 11, helpText: "前进") {
                model.webView.goForward()
            }
            .disabled(!model.canGoForward)
            .opacity(model.canGoForward ? 1 : 0.4)
            DeckIconButton(systemImage: model.isLoading ? "xmark.circle" : DeckSymbols.reload, palette: palette, size: 25, iconSize: 11,
                           helpText: model.isLoading ? "停止加载" : "重新加载") {
                if model.isLoading { model.webView.stopLoading() } else { model.webView.reload() }
            }
            DeckIconButton(systemImage: "safari", palette: palette, size: 25, iconSize: 11, helpText: "在浏览器中打开") {
                if let url = model.url { NSWorkspace.shared.open(url) }
            }
        }
    }
}

/// The page's address, editable: Return goes there (or searches for the words), Escape puts
/// the current address back. A thin bar under it shows the load progress.
private struct DeckWebAddressBar: View {
    let model: DeckWebPreviewModel
    let palette: DeckPalette

    @State private var draft = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: model.url?.scheme == "https" ? "lock.fill" : "globe")
                    .font(.system(size: 9.5))
                    .foregroundStyle(palette.fgTertiary)
                TextField("输入网址或搜索", text: $draft)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.fg)
                    .focused($focused)
                    .onSubmit {
                        model.go(to: draft)
                        focused = false
                    }
                    .onExitCommand {
                        draft = model.url?.absoluteString ?? ""
                        focused = false
                    }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(palette.cardBg, in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).stroke(focused ? palette.accent.opacity(0.6) : palette.border, lineWidth: 1))
            .padding(.horizontal, 10)
            .padding(.bottom, 7)

            if let failure = model.failure {
                Text("无法打开页面：\(failure)")
                    .font(.system(size: 11))
                    .foregroundStyle(palette.red)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 6)
            }

            GeometryReader { geo in
                Rectangle()
                    .fill(palette.accent)
                    .frame(width: geo.size.width * (model.isLoading ? max(0.06, model.progress) : 0), height: 2)
                    .opacity(model.isLoading ? 1 : 0)
            }
            .frame(height: 2)
        }
        .onAppear { draft = model.url?.absoluteString ?? "" }
        .onChange(of: model.url) { _, url in
            if !focused { draft = url?.absoluteString ?? "" }
        }
    }
}

enum DeckSymbols {
    /// A browser's reload: a nearly closed circle with a solid head. `arrow.clockwise`, with its
    /// open hook of a head, read as undo at the side panel's size.
    static var reload: String {
        if #available(macOS 15, *) { return "arrow.trianglehead.clockwise" }
        return "goforward"
    }
}
