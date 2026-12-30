import AppKit
import AVFoundation
import SwiftUI
import WebKit

/// A video of this Mac in the side panel, played by WebKit's own player: play, pause, a time line,
/// volume and full screen. WebKit reads the file piece by piece as it plays or is moved along, in
/// its own process, and plays `.webm`, which AVFoundation does not open.
struct DeckVideoPreviewView: View {
    let store: DeckStore
    let item: UUID
    let path: String
    let palette: DeckPalette

    @State private var info: DeckVideoInfo?
    @State private var problem: String?

    var body: some View {
        if let problem {
            VStack(spacing: 10) {
                Image(systemName: "film")
                    .font(.system(size: 26))
                    .foregroundStyle(palette.fgTertiary)
                Text("无法播放这个视频")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(palette.fg)
                Text(problem)
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.fgTertiary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 280)
                    .textSelection(.enabled)
                Button(DeckLinkMenuItem.revealInFinder.title) {
                    if let reveal = DeckFinderReveal(path: path) {
                        store.showInFinder(reveal)
                    } else {
                        store.showToast("找不到文件：\(path)")
                    }
                }
                .controlSize(.small)
                .padding(.top, 4)
            }
            .padding(24)
        } else {
            VStack(spacing: 0) {
                DeckVideoPlayer(path: path, item: item, background: palette.codeBg, isDark: palette.isDark) { event in
                    switch event {
                    case .ready(let info):
                        self.info = info
                    case .failed:
                        Task { problem = await DeckVideoProblem.reason(path: path) }
                    }
                }
                if let info {
                    Rectangle().fill(palette.border).frame(height: 1)
                    Text(info.summary(path: path))
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(palette.fgTertiary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
            }
        }
    }
}

/// What the player says of a video once it has read its beginning.
struct DeckVideoInfo: Equatable {
    var width: Int
    var height: Int
    /// Seconds; nil when the file does not say.
    var duration: Double?

    /// `1920 × 1080 · 0:15 · 16.8 MB`.
    func summary(path: String) -> String {
        // Of the video, not of a link to it.
        let file = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        let size = (try? FileManager.default.attributesOfItem(atPath: file)[.size] as? NSNumber)?.uint64Value
        return [width > 0 ? "\(width) × \(height)" : nil, duration.map(Self.clock), size.map(DeckByteSize.format)]
            .compactMap { $0 }.joined(separator: " · ")
    }

    static func clock(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        let (h, m, s) = (total / 3600, total / 60 % 60, total % 60)
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }
}

/// Why the player gave a video up, in words. WebKit only says that it cannot play it: a reason is
/// given only when the system says the same of the file.
enum DeckVideoProblem {
    static func reason(path: String) async -> String {
        guard FileManager.default.fileExists(atPath: path) else { return "文件已不在原来的位置。" }
        guard FileManager.default.isReadableFile(atPath: path) else { return "没有读取这个文件的权限。" }
        do {
            let tracks = try await AVURLAsset(url: URL(fileURLWithPath: path)).loadTracks(withMediaType: .video)
            var codecs: [String] = []
            for track in tracks where try await !track.load(.isDecodable) {
                codecs += try await track.load(.formatDescriptions).map { name(ofCodec: CMFormatDescriptionGetMediaSubType($0)) }
            }
            if !codecs.isEmpty { return "这台 Mac 的系统不支持它的编码（\(codecs.joined(separator: "、"))）。" }
        } catch let error as AVError where error.code == .fileFailedToParse {
            return "文件已损坏，或不是完整的视频。"
        } catch {}
        return "这个视频打不开。可以换别的播放器试试。"
    }

    /// A codec's four letters (`FFV1`).
    static func name(ofCodec code: FourCharCode) -> String {
        let letters = [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: code >> UInt32($0)) }
        guard letters.allSatisfy({ (0x20...0x7E).contains($0) }) else { return "\(code)" }
        return String(decoding: letters, as: UTF8.self).trimmingCharacters(in: .whitespaces)
    }
}

// MARK: - The player

private struct DeckVideoPlayer: NSViewRepresentable {
    let path: String
    let item: UUID
    let background: Color
    /// The background's colour is read again when this changes.
    let isDark: Bool
    let onEvent: (DeckVideoPlayerView.Event) -> Void

    func makeNSView(context: Context) -> DeckVideoPlayerView {
        DeckVideoPlayerView(path: path, item: item, background: NSColor(background))
    }

    func updateNSView(_ view: DeckVideoPlayerView, context: Context) {
        view.onEvent = onEvent
        view.background = NSColor(background)
    }

    static func dismantleNSView(_ view: DeckVideoPlayerView, coordinator: ()) {
        view.stop()
    }
}

/// Plays one video while it is in a window that is open. It starts without sound the first time;
/// taken off (another tab or conversation, the side panel or the window closed) the video stops
/// and its web view goes, and shown again it waits, paused, where it was left.
final class DeckVideoPlayerView: NSView, WKNavigationDelegate, WKScriptMessageHandler {
    enum Event: Equatable {
        case ready(DeckVideoInfo)
        case failed
    }

    /// Where a video was left, by its preview item.
    struct Left: Equatable {
        var time: Double
        var muted: Bool
        var volume: Double
    }

    static var left: [UUID: Left] = [:]

    /// The video itself: WebKit does not open a link to it.
    private let file: URL
    let item: UUID
    var onEvent: (Event) -> Void = { _ in }
    var background: NSColor {
        didSet {
            guard background != oldValue else { return }
            webView?.evaluateJavaScript("document.documentElement.style.background = '\(Self.css(background))'")
        }
    }
    private(set) var webView: WKWebView?
    private var windowVisible: NSKeyValueObservation?

    init(path: String, item: UUID, background: NSColor) {
        file = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        self.item = item
        self.background = background
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        windowVisible = nil
        guard let window else { return stop() }
        // A closed window keeps its views, and WebKit would go on playing in it.
        windowVisible = window.observe(\.isVisible, options: [.initial, .new]) { [weak self] window, _ in
            MainActor.assumeIsolated {
                if window.isVisible { self?.start() } else { self?.stop() }
            }
        }
    }

    private func start() {
        guard webView == nil else { return }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.isElementFullscreenEnabled = true
        configuration.userContentController.add(DeckVideoMessages(target: self), name: "video")
        configuration.userContentController.addUserScript(
            WKUserScript(source: Self.script(left: Self.left[item], background: Self.css(background)), injectionTime: .atDocumentEnd, forMainFrameOnly: true)
        )
        let view = WKWebView(frame: bounds, configuration: configuration)
        view.autoresizingMask = [.width, .height]
        view.navigationDelegate = self
        addSubview(view)
        webView = view
        // The file itself, which WebKit shows in its player; nothing beside it can be read.
        view.loadFileURL(file, allowingReadAccessTo: file)
    }

    func stop() {
        guard let view = webView else { return }
        webView = nil
        view.navigationDelegate = nil
        view.configuration.userContentController.removeScriptMessageHandler(forName: "video")
        view.removeFromSuperview()
        // The web view lives until its page has answered, then goes with the player in it.
        view.evaluateJavaScript("""
        (function () {
          var v = document.querySelector('video');
          if (!v) return null;
          v.pause();
          return [v.currentTime, v.muted ? 1 : 0, v.volume];
        })()
        """) { [item, view] answer, _ in
            if let numbers = answer as? [Double], numbers.count == 3 {
                Self.left[item] = Left(time: numbers[0], muted: numbers[1] == 1, volume: numbers[2])
            }
            view.stopLoading()
        }
    }

    /// Runs in the page WebKit makes for a video file, as soon as its player is there and before
    /// that has read anything: it would start by itself, with sound.
    static func script(left: Left?, background: String) -> String {
        """
        (function () {
          var say = function (what) { window.webkit.messageHandlers.video.postMessage(what); };
          var v = document.querySelector('video');
          if (!v) { say({ failed: true }); return; }
          v.muted = \(left?.muted ?? true);
          v.volume = \(left?.volume ?? 1);
          \(left == nil ? "" : "v.autoplay = false; v.pause();")
          // WebKit's page shows a bar for sound until it draws, then keeps a player with a picture at
          // least 700 points wide (`mac`): the player fills the panel instead.
          var fit = function () {
            var c = v.classList;
            if (!v.videoWidth || !(c.contains('audio') || c.contains('mac'))) return;
            c.remove('audio', 'mac');
            c.add('video');
          };
          v.addEventListener('loadedmetadata', fit);
          new MutationObserver(fit).observe(v, { attributes: true, attributeFilter: ['class'] });
          var style = document.createElement('style');
          style.textContent = 'html, body { margin: 0; height: 100%; } body { background: transparent !important; }'
            + ' video { position: absolute; inset: 0; margin: 0; width: 100%; height: 100%; max-width: none; max-height: none; object-fit: contain; }';
          (document.head || document.documentElement).appendChild(style);
          document.documentElement.style.background = '\(background)';
          var tell = function () {
            if (v.readyState) say({ width: v.videoWidth, height: v.videoHeight, duration: isFinite(v.duration) ? v.duration : 0 });
          };
          v.addEventListener('loadedmetadata', tell);
          // A WebM's length may be known only later.
          v.addEventListener('durationchange', tell);
          \(left.map { "v.addEventListener('loadedmetadata', function () { v.currentTime = \($0.time); }, { once: true });" } ?? "")
          v.addEventListener('error', function () { say({ failed: true }); });
          if (v.error) say({ failed: true });
        })();
        """
    }

    private static func css(_ color: NSColor) -> String {
        guard let c = color.usingColorSpace(.sRGB) else { return "transparent" }
        return String(format: "rgb(%.0f, %.0f, %.0f)", c.redComponent * 255, c.greenComponent * 255, c.blueComponent * 255)
    }

    // MARK: What the page says

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard webView != nil, let said = message.body as? [String: Any] else { return }
        if let width = said["width"] as? Int, let height = said["height"] as? Int {
            let duration = (said["duration"] as? Double).flatMap { $0 > 0 ? $0 : nil }
            onEvent(.ready(DeckVideoInfo(width: width, height: height, duration: duration)))
        } else {
            onEvent(.failed)
        }
    }

    /// The video and nothing else: a file dropped on the player does not take its place.
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        decisionHandler(navigationAction.request.url?.path == file.path ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        onEvent(.failed)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        onEvent(.failed)
    }
}

/// The page's messages, without the page's content controller keeping the player.
private final class DeckVideoMessages: NSObject, WKScriptMessageHandler {
    weak var target: DeckVideoPlayerView?
    init(target: DeckVideoPlayerView) { self.target = target }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}
