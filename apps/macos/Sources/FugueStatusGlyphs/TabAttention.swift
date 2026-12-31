import AppKit
import SwiftUI

/// Tab attention timing measured for blocked, failed, completed and working states.
///
/// - A waiting tab's caption shows its title for 4.2 s, then the report's message: for 5.1 s
///   when it fits; a longer one rests 1.4 s, scrolls once round at 34 pt/s (its next copy
///   30 pt behind) and rests 1.5 s.
/// - A waiting or failed tab's icon hops about 6.5 pt every 3.7 s, such tabs together.
/// - A failed report's dot is red; a waiting and a done one share the blue dot.
public enum TabAttention {
    /// The caption's turns. `fugue` is what was measured; tests run a faster one.
    public struct Timing: Equatable, Sendable {
        public var titleHold: TimeInterval
        public var messageHold: TimeInterval
        public var scrollLeadIn: TimeInterval
        public var scrollLeadOut: TimeInterval
        /// Points a second.
        public var scrollSpeed: CGFloat

        public init(titleHold: TimeInterval, messageHold: TimeInterval, scrollLeadIn: TimeInterval,
                    scrollLeadOut: TimeInterval, scrollSpeed: CGFloat) {
            self.titleHold = titleHold
            self.messageHold = messageHold
            self.scrollLeadIn = scrollLeadIn
            self.scrollLeadOut = scrollLeadOut
            self.scrollSpeed = scrollSpeed
        }

        public static let standard = Timing(titleHold: 4.2, messageHold: 5.1, scrollLeadIn: 1.4, scrollLeadOut: 1.5, scrollSpeed: 34)
    }

    /// Between a scrolling message's end and its next copy's start.
    public static let scrollGap: CGFloat = 30
    public static let bounceInterval: TimeInterval = 3.7
    public static let bounceHeight: CGFloat = 6.5
    /// One hop takes about 0.45 s: up, then down.
    public static let bounceRise: TimeInterval = 0.2
    public static let bounceFall: TimeInterval = 0.25

    private static func rgb(_ r: Double, _ g: Double, _ b: Double) -> Color { Color(.sRGB, red: r / 255, green: g / 255, blue: b / 255) }
    /// A failed report's dot (light), drawn as the blue one is: the red reads (204,96,106)
    /// near the top, (197,77,86) in the middle and (190,71,80) near the bottom, inside a
    /// (178,73,81) edge. The fill is the one that puts all three within a few units.
    public static let failedFill = rgb(194, 69, 78)
    public static let failedEdge = rgb(178, 73, 81)
    /// Dark appearance, top to bottom. Not measured on Baseline: the blue dot's dark steps applied to
    /// the red.
    public static let failedDarkStops: [Gradient.Stop] = [
        .init(color: rgb(255, 138, 132), location: 0),
        .init(color: rgb(252, 104, 97), location: 0.6),
        .init(color: rgb(238, 92, 86), location: 1),
    ]

    /// A report's message as a caption: its first line with text, spaces collapsed; nil when
    /// it says nothing.
    public static func caption(_ message: String?) -> String? {
        guard let message else { return nil }
        for line in message.split(whereSeparator: \.isNewline) {
            let words = line.split(whereSeparator: \.isWhitespace)
            if !words.isEmpty { return words.joined(separator: " ") }
        }
        return nil
    }

    /// How far a message `textWidth` wide scrolls in `room`: nil when it fits.
    public static func scrollDistance(textWidth: CGFloat, room: CGFloat) -> CGFloat? {
        textWidth > room + 0.5 ? textWidth + scrollGap : nil
    }

    /// How long the caption shows the message before its title comes back.
    public static func messageDuration(textWidth: CGFloat, room: CGFloat, timing: Timing = .standard) -> TimeInterval {
        guard let distance = scrollDistance(textWidth: textWidth, room: room) else { return timing.messageHold }
        return timing.scrollLeadIn + TimeInterval(distance / timing.scrollSpeed) + timing.scrollLeadOut
    }

    /// Seconds until the icons hop next. The instants are the same for every tab, so tabs that
    /// wait hop together.
    public static func secondsToNextBounce(now: Date = Date()) -> TimeInterval {
        let t = now.timeIntervalSinceReferenceDate
        let next = (floor(t / bounceInterval) + 1) * bounceInterval
        return max(0.05, next - t)
    }
}

/// The icon of a tab that waits or failed hops at `TabAttention`'s instants while `active`.
public struct TabAttentionHop: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let active: Bool
    @State private var lift: CGFloat = 0

    public init(active: Bool) { self.active = active }

    public func body(content: Content) -> some View {
        content
            .offset(y: -lift)
            .animation(lift == 0 ? .easeIn(duration: TabAttention.bounceFall) : .easeOut(duration: TabAttention.bounceRise), value: lift)
            .task(id: active && !reduceMotion) {
                guard active, !reduceMotion else { return }
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(TabAttention.secondsToNextBounce()))
                    guard !Task.isCancelled else { break }
                    lift = TabAttention.bounceHeight
                    try? await Task.sleep(for: .seconds(TabAttention.bounceRise))
                    lift = 0
                }
                lift = 0
            }
    }
}

public extension View {
    /// Hops at `TabAttention`'s instants while `active` (a tab that waits for the user, or failed).
    func tabAttentionHop(active: Bool) -> some View { modifier(TabAttentionHop(active: active)) }
}

/// A tab's caption that gives way to its program's message while that waits for the user:
/// the message, then `title` for `Timing.titleHold`, the message again, and so on. With no message it is the
/// title alone.
public struct TabAttentionCaption<Title: View>: View {
    @Environment(\.self) private var environment
    let message: String?
    let font: NSFont
    let color: Color
    let timing: TabAttention.Timing
    let title: Title

    @State private var showsMessage = false
    @State private var shownOnce = false

    public init(message: String?, font: NSFont, color: Color, timing: TabAttention.Timing = .standard,
                @ViewBuilder title: () -> Title) {
        self.message = message
        self.font = font
        self.color = color
        self.timing = timing
        self.title = title()
    }

    private struct Step: Equatable {
        var message: String?
        var showsMessage: Bool
    }

    public var body: some View {
        title
            .opacity(showsMessage && message != nil ? 0 : 1)
            .overlay {
                if showsMessage, let message {
                    TabAttentionTicker(text: message, font: font, color: color.resolve(in: environment).cgColor, timing: timing) {
                        showsMessage = false
                    }
                    .accessibilityHidden(true)
                }
            }
            // the switch takes under 0.2 s.
            .animation(.easeInOut(duration: 0.15), value: showsMessage)
            .onChange(of: message) { _, _ in
                showsMessage = false
                shownOnce = false
            }
            // The message first, then by turns: the ticker ends each showing of the message.
            .task(id: Step(message: message, showsMessage: showsMessage)) {
                guard message != nil, !showsMessage else { return }
                if shownOnce {
                    try? await Task.sleep(for: .seconds(timing.titleHold))
                    guard !Task.isCancelled else { return }
                }
                shownOnce = true
                showsMessage = true
            }
    }
}

/// The message of a waiting tab, in the caption's place: one line that scrolls once round when
/// it is longer than its room, then reports that it is done.
struct TabAttentionTicker: NSViewRepresentable {
    let text: String
    let font: NSFont
    let color: CGColor
    let timing: TabAttention.Timing
    let onFinished: () -> Void

    func makeNSView(context: Context) -> TabAttentionTickerView { TabAttentionTickerView() }

    func updateNSView(_ view: TabAttentionTickerView, context: Context) {
        view.onFinished = onFinished
        view.show(text: text, font: font, color: color, timing: timing)
    }
}

/// Core Animation scrolls the line in the render server: nothing runs on the main thread while
/// it moves (as with the working dots).
public final class TabAttentionTickerView: NSView {
    static let animationKey = "fugue.tabAttention.scroll"
    /// The line's end fades over this many points, as the title's does.
    static let fade: CGFloat = 6

    public var onFinished: (() -> Void)?
    let track = CALayer()
    let lines = [CATextLayer(), CATextLayer()]
    private let fadeMask = CAGradientLayer()
    private var text = ""
    private var font = NSFont.systemFont(ofSize: 13)
    private var color: CGColor = .black
    private var timing = TabAttention.Timing.standard
    private var textSize: CGSize = .zero
    /// What the running cycle was started for: the same text in the same room is left to run.
    private var cycle: (text: String, room: CGFloat)?
    private var finish: DispatchWorkItem?
    /// How far the running cycle scrolls (nil: the message fits), and how long it lasts.
    public private(set) var scrollDistance: CGFloat?
    public private(set) var duration: TimeInterval = 0

    public override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.addSublayer(track)
        for line in lines {
            line.anchorPoint = .zero
            line.truncationMode = .none
            line.isWrapped = false
            line.actions = ["contents": NSNull(), "position": NSNull(), "bounds": NSNull(), "hidden": NSNull()]
            track.addSublayer(line)
        }
        track.anchorPoint = .zero
        track.actions = ["position": NSNull(), "bounds": NSNull()]
        fadeMask.startPoint = CGPoint(x: 0, y: 0.5)
        fadeMask.endPoint = CGPoint(x: 1, y: 0.5)
        fadeMask.colors = [CGColor.black, CGColor.black, CGColor.clear]
        fadeMask.actions = ["bounds": NSNull(), "position": NSNull(), "locations": NSNull()]
        layer?.mask = fadeMask
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    deinit { finish?.cancel() }

    public override var isFlipped: Bool { true }
    public override func hitTest(_ point: NSPoint) -> NSView? { nil }

    public func show(text: String, font: NSFont, color: CGColor, timing: TabAttention.Timing = .standard) {
        let changed = text != self.text || font != self.font || timing != self.timing
        self.text = text
        self.font = font
        self.color = color
        self.timing = timing
        for line in lines {
            line.string = text
            line.font = font
            line.fontSize = font.pointSize
            line.foregroundColor = color
        }
        if changed {
            let size = (text as NSString).size(withAttributes: [.font: font])
            textSize = CGSize(width: ceil(size.width), height: ceil(size.height))
            cycle = nil
        }
        needsLayout = true
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let scale = window?.backingScaleFactor ?? 2
        for line in lines { line.contentsScale = scale }
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            finish?.cancel()
            track.removeAnimation(forKey: Self.animationKey)
            cycle = nil
        } else {
            needsLayout = true
        }
    }

    public override func layout() {
        super.layout()
        let room = bounds.width
        guard room > 0, !text.isEmpty else { return }
        fadeMask.frame = bounds
        fadeMask.locations = [0, NSNumber(value: Double(max(0, 1 - Self.fade / room))), 1]
        track.frame = bounds
        let y = ((bounds.height - textSize.height) / 2).rounded()
        if let cycle, cycle.text == text, abs(cycle.room - room) < 0.5 { return }
        start(room: room, y: y)
    }

    /// Starts the message's showing: at rest, once round when it is longer than `room`, at rest.
    private func start(room: CGFloat, y: CGFloat) {
        cycle = (text, room)
        finish?.cancel()
        track.removeAnimation(forKey: Self.animationKey)
        scrollDistance = TabAttention.scrollDistance(textWidth: textSize.width, room: room)
        duration = TabAttention.messageDuration(textWidth: textSize.width, room: room, timing: timing)
        lines[0].frame = CGRect(x: 0, y: y, width: textSize.width, height: textSize.height)
        lines[1].isHidden = scrollDistance == nil
        if let distance = scrollDistance {
            // The copy that follows ends where the first began, so the line is at rest again.
            lines[1].frame = CGRect(x: distance, y: y, width: textSize.width, height: textSize.height)
            if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                let scroll = CABasicAnimation(keyPath: "sublayerTransform.translation.x")
                scroll.fromValue = 0
                scroll.toValue = -distance
                scroll.beginTime = track.convertTime(CACurrentMediaTime(), from: nil) + timing.scrollLeadIn
                scroll.duration = CFTimeInterval(distance / timing.scrollSpeed)
                scroll.timingFunction = CAMediaTimingFunction(name: .linear)
                track.add(scroll, forKey: Self.animationKey)
            }
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.cycle = nil
            self.onFinished?()
        }
        finish = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }
}
