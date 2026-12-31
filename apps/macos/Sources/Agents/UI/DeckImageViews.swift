import AppKit
import Observation
import ImageIO
import SwiftUI

// MARK: - Where the conversation's relative paths are

/// The folder relative image paths in the conversation are read from, and whether its files
/// are on this Mac. Observable and set from outside the conversation's body, so the
/// conversation does not depend on what `activeThreadCwd` reads; only rows that name an image
/// read it.
@Observable
public final class DeckImageContext {
    public var cwd: String
    public var isLocal: Bool

    public init(cwd: String = "", isLocal: Bool = true) {
        self.cwd = cwd
        self.isLocal = isLocal
    }

    public func update(cwd: String, isLocal: Bool) {
        if self.cwd != cwd { self.cwd = cwd }
        if self.isLocal != isLocal { self.isLocal = isLocal }
    }

    static let standalone = DeckImageContext()
}

private struct DeckImageContextKey: EnvironmentKey {
    static let defaultValue = DeckImageContext.standalone
}

extension EnvironmentValues {
    var deckImageContext: DeckImageContext {
        get { self[DeckImageContextKey.self] }
        set { self[DeckImageContextKey.self] = newValue }
    }
}

// MARK: - Images in the conversation

/// The images a block of text names, under it. Only SwiftUI views (the conversation's lazy
/// stack must not host AppKit views); decoding is off the main thread, and each image keeps
/// the height it is given from the file's header, so the row does not change height when the
/// pixels arrive. A click enlarges it (`DeckImageLightbox`).
struct DeckInlineImageStrip: View {
    let text: String
    let palette: DeckPalette
    var alignment: HorizontalAlignment = .leading

    @Environment(\.deckImageContext) private var context

    var body: some View {
        // Most text names no image: no context read, nothing drawn.
        if !DeckInlineImages.candidates(in: text).isEmpty {
            let sources = DeckInlineImages.sources(in: text, cwd: context.cwd, isLocal: context.isLocal)
            if !sources.isEmpty {
                VStack(alignment: alignment, spacing: 8) {
                    ForEach(sources, id: \.self) { source in
                        DeckInlineImageThumb(source: source, palette: palette)
                    }
                }
            }
        }
    }
}

private struct DeckThumbFrame: ViewModifier {
    let size: CGSize
    let exact: Bool

    func body(content: Content) -> some View {
        if exact {
            content.frame(width: size.width, height: size.height)
        } else {
            content
                .aspectRatio(size.width / max(size.height, 1), contentMode: .fit)
                .frame(maxWidth: size.width, maxHeight: size.height)
        }
    }
}

/// The images a prompt carried, inside its bubble under the text: one large, several as a grid
/// of thumbnails, three to a line. Each has its height before its pixels arrive (the size is in
/// the model), so the row never changes height; a click enlarges it.
struct DeckTurnImageGrid: View {
    let images: [DeckTurnImage]
    let palette: DeckPalette
    /// Number the thumbnails (the text names them 图1, 图2).
    var numbered = false

    static let singleMax = CGSize(width: 320, height: 240)
    static let gridMax = CGSize(width: 132, height: 112)
    static let perLine = 3

    var body: some View {
        if images.count == 1, let image = images.first {
            DeckInlineImageThumb(source: .turn(image.hash), palette: palette, maxSize: Self.singleMax,
                                 pixelSize: image.pixelSize)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(stride(from: 0, to: images.count, by: Self.perLine)), id: \.self) { start in
                    HStack(alignment: .top, spacing: 6) {
                        ForEach(start..<min(start + Self.perLine, images.count), id: \.self) { index in
                            DeckInlineImageThumb(source: .turn(images[index].hash), palette: palette, maxSize: Self.gridMax,
                                                 pixelSize: images[index].pixelSize, badge: numbered ? index + 1 : nil)
                        }
                    }
                }
            }
        }
    }
}

struct DeckInlineImageThumb: View {
    let source: DeckImageSource
    let palette: DeckPalette
    var maxSize = CGSize(width: 440, height: 260)
    /// A prompt image's size in pixels, from the conversation's model: its shape is known before
    /// any byte of it is read.
    var pixelSize: CGSize? = nil
    /// A number in the corner (a prompt's images, when its text refers to them as 图1, 图2).
    var badge: Int? = nil

    @Environment(\.openURL) private var openURL
    @State private var image: NSImage?
    @State private var failed = false
    /// A web image's size, once fetched.
    @State private var webInfo: DeckImageInfo?

    /// Files: from the header, read now (cached). Web images: a fixed height until fetched.
    private var displaySize: CGSize {
        switch source {
        case .file(let path):
            if let info = DeckImageInfo.read(path: path) {
                return DeckImageInfo.fitted(info.pointSize, in: maxSize)
            }
            return CGSize(width: 240, height: 64)
        case .web:
            let height: CGFloat = 200
            if let info = webInfo {
                let fitted = DeckImageInfo.fitted(info.pointSize, in: CGSize(width: maxSize.width, height: height))
                return CGSize(width: max(fitted.width, 48), height: height)
            }
            return CGSize(width: 260, height: height)
        case .pasted(let id):
            if let data = DeckPastedImages.shared.png(for: id),
               let src = CGImageSourceCreateWithData(data as CFData, nil), let info = DeckImageInfo.info(from: src) {
                return DeckImageInfo.fitted(info.pointSize, in: maxSize)
            }
            return CGSize(width: 240, height: 64)
        case .turn(let hash):
            // Pixels as points: the agent's copy of a pasted screenshot keeps no resolution, and
            // the bubble shows Deck's copy and the agent's at the same size.
            if let pixels = pixelSize ?? DeckTurnImages.shared.meta(for: hash)?.pixelSize {
                return DeckImageInfo.fitted(pixels, in: maxSize)
            }
            return CGSize(width: min(160, maxSize.width), height: min(120, maxSize.height))
        }
    }

    private var decodePixels: Int {
        let size = displaySize
        // Twice the shown size: sharp on Retina.
        return max(Int(max(size.width, size.height) * 2), 256)
    }

    var body: some View {
        let size = displaySize
        // A button, not a tap gesture: the row under the pointer has selectable text, and its
        // selection overlay takes the clicks of tap gestures around it, not of buttons.
        Button {
            if let url = source.lightboxURL { openURL(url) }
        } label: {
            ZStack {
                RoundedRectangle(cornerRadius: 8).fill(palette.codeBg)
                // A decode already made (the row built again, or the image Deck sent standing in
                // for the agent's copy of it) shows at once: no blank frame.
                if let image = image ?? DeckImageLoader.shared.cachedImage(source, maxPixel: decodePixels) {
                    Image(nsImage: image)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                } else if failed {
                    Label("无法显示图片：\(source.displayName)", systemImage: "photo.badge.exclamationmark")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgTertiary)
                        .lineLimit(1)
                        .padding(.horizontal, 8)
                } else {
                    Image(systemName: "photo")
                        .font(.system(size: 16))
                        .foregroundStyle(palette.fgTertiary)
                }
            }
            // A prompt's image has its exact size (the bubble around it sizes to it). Others:
            // their shape at most their size; a narrower column shrinks them, keeping the shape.
            .modifier(DeckThumbFrame(size: size, exact: pixelSize != nil))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(palette.border, lineWidth: 1))
            .overlay(alignment: .topLeading) {
                if let badge {
                    Text("图\(badge)")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.black.opacity(0.55)))
                        .padding(5)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .deckLinkPointer()
        .deckImageMenu(source)
        .accessibilityLabel("图片 \(source.displayName)，点击放大")
        .task(id: source) {
            if case .web(let url) = source, webInfo == nil {
                webInfo = await DeckImageLoader.shared.webInfo(url)
            }
            let loaded = await DeckImageLoader.shared.image(source, maxPixel: decodePixels)
            image = loaded
            failed = loaded == nil
        }
    }
}

// MARK: - Enlarged image

/// The image over the whole window: fitted to it, or at its actual size (scrolled, or dragged
/// with the left button). Closes
/// with Esc, a click outside the image, or the close button. ⌘C and the image's right-click menu
/// copy the original image.
struct DeckImageLightbox: View {
    let item: DeckLightboxItem
    let palette: DeckPalette
    let onClose: () -> Void
    /// Opens the image in the side panel's Preview tab.
    let onPreview: (DeckImageSource) -> Void
    /// ⌘C: copies the original image.
    var onCopy: () -> Void = {}

    @State private var image: NSImage?
    @State private var info: DeckImageInfo?
    @State private var failed = false
    @State private var actualSize = false
    /// What stays in place as the image goes to its actual size.
    @State private var focus = DeckImagePan.Focus.center
    /// The left button is down on the image at its actual size.
    @State private var pressed = false
    /// The image at its actual size is going (`letGo`), until it is shown so again.
    @State private var lettingGo = false
    @State private var keyMonitor: Any?

    private static let margin = CGSize(width: 56, height: 64)

    var body: some View {
        GeometryReader { geo in
            let room = CGSize(width: max(80, geo.size.width - Self.margin.width * 2),
                              height: max(80, geo.size.height - Self.margin.height * 2))
            let area = CGSize(width: geo.size.width, height: geo.size.height - Self.margin.height * 2)
            let natural = info?.pointSize ?? image?.size ?? .zero
            let fitted = DeckImageInfo.fitted(natural, in: room)
            let shrunk = natural.width > room.width + 0.5 || natural.height > room.height + 0.5
            ZStack {
                // Buttons, not tap gestures, throughout: the selection overlay of the
                // conversation's text underneath takes the clicks of tap gestures above it.
                Button(action: onClose) {
                    Color.black.opacity(0.78).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭")

                if let image {
                    if actualSize && shrunk {
                        ScrollView([.horizontal, .vertical]) {
                            Button { actualSize = false } label: {
                                Image(nsImage: image)
                                    .resizable()
                                    .interpolation(.high)
                                    .frame(width: natural.width, height: natural.height)
                            }
                            .buttonStyle(.plain)
                            .overlay(DeckImagePanSurface(focus: focus, onPress: { pressed = $0 }) {
                                letGo { actualSize = false }
                            })
                            .deckGrabPointer(open: !lettingGo && DeckImagePan.overflows(content: natural, viewport: area), closed: pressed)
                        }
                        .frame(width: area.width, height: area.height)
                        .deckImageMenu(item.source)
                    } else {
                        // A click on the image shows it at its actual size when it was shrunk to fit,
                        // and otherwise does nothing (only a click outside it closes).
                        Button {
                            guard shrunk else { return }
                            focus = Self.clickedPoint(area: geo.size, fitted: fitted)
                            lettingGo = false
                            actualSize = true
                        } label: {
                            Image(nsImage: image)
                                .resizable()
                                .interpolation(.high)
                                .frame(width: fitted.width, height: fitted.height)
                        }
                        .buttonStyle(.plain)
                        .deckImageMenu(item.source)
                        .shadow(color: .black.opacity(0.5), radius: 24, y: 6)
                    }
                } else if failed {
                    Label("无法显示图片：\(item.source.displayName)", systemImage: "photo.badge.exclamationmark")
                        .font(.system(size: 13))
                        .foregroundStyle(.white.opacity(0.85))
                        .deckImageMenu(item.source)
                } else {
                    Image(systemName: "photo")
                        .font(.system(size: 28))
                        .foregroundStyle(.white.opacity(0.5))
                }
            }
            .overlay(alignment: .topTrailing) {
                toolbar(shrunk: shrunk)
                    .padding(.top, 14)
                    .padding(.trailing, 16)
            }
            .overlay(alignment: .bottom) {
                caption
                    .padding(.bottom, 20)
            }
        }
        .ignoresSafeArea()
        .deckArrowPointer()
        .background(DeckCopyKey(onCopy: onCopy))
        .task(id: item.id) { await load() }
        .onAppear(perform: installKeyMonitor)
        .onDisappear(perform: removeKeyMonitor)
    }

    /// Lets go of the hand, then does `action`, which takes the image away: with the image gone
    /// first, SwiftUI goes on showing the hand it last had.
    private func letGo(_ action: @escaping () -> Void) {
        lettingGo = true
        DispatchQueue.main.async(execute: action)
    }

    /// The point of the fitted image, in the middle of `area` (the whole window), that is being
    /// clicked; its middle when no click did it.
    private static func clickedPoint(area: CGSize, fitted: CGSize) -> DeckImagePan.Focus {
        guard let event = NSApp.currentEvent, event.type == .leftMouseUp, event.window != nil,
              fitted.width > 0, fitted.height > 0 else { return .center }
        let location = event.locationInWindow
        let unit = CGPoint(x: (location.x - (area.width - fitted.width) / 2) / fitted.width,
                           y: (area.height - location.y - (area.height - fitted.height) / 2) / fitted.height)
        guard (0...1).contains(unit.x), (0...1).contains(unit.y) else { return .center }
        return DeckImagePan.Focus(unit: unit, window: location)
    }

    private func toolbar(shrunk: Bool) -> some View {
        HStack(spacing: 6) {
            if shrunk {
                lightboxButton(actualSize ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                               help: actualSize ? "适应窗口" : "实际大小") {
                    focus = .center
                    lettingGo = false
                    actualSize.toggle()
                }
            }
            if item.source.opensInPreview {
                lightboxButton("sidebar.right", help: "在侧栏预览") { onPreview(item.source) }
            }
            if case .file(let path) = item.source {
                lightboxButton("folder", help: "在 Finder 中显示") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                }
                lightboxButton("arrow.up.forward.app", help: "用默认应用打开") {
                    NSWorkspace.shared.open(URL(fileURLWithPath: path))
                }
            } else if case .web(let url) = item.source {
                lightboxButton("safari", help: "在浏览器中打开") { NSWorkspace.shared.open(url) }
            }
            lightboxButton("xmark", help: "关闭 (Esc)", action: onClose)
        }
    }

    private func lightboxButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(Circle().fill(Color.white.opacity(0.14)))
        }
        .buttonStyle(.plain)
        .deckHelp(help)
        .accessibilityLabel(help)
    }

    private var caption: some View {
        var parts = [item.source.displayName]
        if let info { parts.append("\(info.pixelWidth) × \(info.pixelHeight)") }
        if case .file(let path) = item.source,
           let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value {
            parts.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
        }
        return Text(parts.joined(separator: "  ·  "))
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(.white.opacity(0.82))
            .lineLimit(1)
            .truncationMode(.middle)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Capsule().fill(Color.black.opacity(0.45)))
            .allowsHitTesting(false)
    }

    private func load() async {
        switch item.source {
        case .file(let path):
            info = DeckImageInfo.read(path: path)
        case .web(let url):
            info = await DeckImageLoader.shared.webInfo(url)
        case .pasted(let id):
            if let data = DeckPastedImages.shared.png(for: id), let src = CGImageSourceCreateWithData(data as CFData, nil) {
                info = DeckImageInfo.info(from: src)
            }
        case .turn(let hash):
            if let meta = DeckTurnImages.shared.meta(for: hash), meta.width > 0, meta.height > 0 {
                info = DeckImageInfo(pixelWidth: meta.width, pixelHeight: meta.height,
                                     pointSize: CGSize(width: meta.width, height: meta.height))
            }
        }
        let longest = max(info?.pixelWidth ?? 0, info?.pixelHeight ?? 0)
        let loaded = await DeckImageLoader.shared.image(item.source, maxPixel: min(max(longest, 512), 6144))
        image = loaded
        failed = loaded == nil
    }

    /// Esc closes it wherever the keyboard focus is (the composer keeps it).
    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 53 {
                letGo(onClose)
                return nil
            }
            return event
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }
}

/// An image's right-click menu: 复制图片, greyed when the original is gone.
private struct DeckImageMenuModifier: ViewModifier {
    let source: DeckImageSource

    @Environment(\.openURL) private var openURL

    func body(content: Content) -> some View {
        content.contextMenu {
            Button {
                if let url = source.copyURL { openURL(url) }
            } label: {
                Label("复制图片", systemImage: "doc.on.doc")
            }
            .disabled(!DeckImageCopy.isAvailable(source))
        }
    }
}

extension View {
    /// The view shows `source`: a right-click on it opens the image's menu.
    func deckImageMenu(_ source: DeckImageSource) -> some View {
        modifier(DeckImageMenuModifier(source: source))
    }
}

/// ⌘C in the window this is in, before the views under the enlarged image get it. Text selected
/// in the input that has the focus keeps its ⌘C.
struct DeckCopyKey: NSViewRepresentable {
    let onCopy: () -> Void

    func makeNSView(context: Context) -> DeckCopyKeyView {
        let view = DeckCopyKeyView()
        view.onCopy = onCopy
        return view
    }

    func updateNSView(_ nsView: DeckCopyKeyView, context: Context) {
        nsView.onCopy = onCopy
    }

    static func dismantleNSView(_ nsView: DeckCopyKeyView, coordinator: ()) {
        nsView.stopMonitoring()
    }
}

final class DeckCopyKeyView: NSView {
    var onCopy: () -> Void = {}
    private var monitor: Any?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            stopMonitoring()
        } else if monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, self.takes(event) else { return event }
                if !event.isARepeat { self.onCopy() }
                return nil
            }
        }
    }

    func stopMonitoring() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    func takes(_ event: NSEvent) -> Bool {
        guard let window, event.window === window,
              event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command,
              event.charactersIgnoringModifiers?.lowercased() == "c" else { return false }
        if let text = window.firstResponder as? NSText, text.selectedRange.length > 0 { return false }
        return true
    }
}
