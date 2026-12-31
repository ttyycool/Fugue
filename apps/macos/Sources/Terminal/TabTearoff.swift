import AppKit
import SwiftUI

/// Owned installed-1696 native traces distinguish Above (38/39 points) from
/// Sidebar (66/67 points), independently of press grip.
enum TabLiftGeometry {
    static let detachDistance: CGFloat = 39
    static func detachDistance(for style: WorkspaceTabStyle) -> CGFloat { style.isSidebar ? 67 : detachDistance }
    static func detaches(at distance: CGFloat, style: WorkspaceTabStyle) -> Bool {
        abs(distance) > detachDistance(for: style) - 1
    }
    static let revealDuration: TimeInterval = 0.28
    static func easeOut(_ progress: Double) -> Double { 1 - pow(1 - min(1, max(0, progress)), 3) }
    static func crossAxisOffset(_ distance: CGFloat, sidebar: Bool = false) -> CGFloat {
        if sidebar {
            // Smooth fit to mirrored, one-point-quantized Left/Right traces.
            // Retain the direct initial grip rather than reproducing rounding
            // plateaus from individual native samples (maximum error < 1 pt).
            let magnitude = abs(distance)
            let value = min(magnitude, magnitude * 0.27 + 8.25)
            return distance < 0 ? -value : value
        }
        return distance == 0 ? 0 : (distance < 0 ? -1 : 1) * pow(abs(distance), 0.7)
    }
    static func cardSize(canvas: NSSize, paneStyle: WorkspacePaneStyle = .comfortable) -> NSSize {
        NSSize(width: max(1, floor(canvas.width / 4)) + 12,
               height: max(1, floor(canvas.height / 4)) + (paneStyle == .compact ? 34 : 42))
    }
    static func interpolate(_ from: NSRect, _ to: NSRect, _ amount: Double) -> NSRect {
        let f = CGFloat(amount)
        return NSRect(x: from.minX + (to.minX - from.minX) * f, y: from.minY + (to.minY - from.minY) * f,
            width: max(1, from.width + (to.width - from.width) * f), height: max(1, from.height + (to.height - from.height) * f))
    }
}

/// NSWindow's default alpha animator did not produce a sampled fade here.
/// Drive the measured cubic opacity explicitly, independently of its native
/// document-window geometry animation. The owning window cancels on close.
final class WindowOpacityTransition {
    private weak var window: NSWindow?
    private var timer: Timer?
    private let from: CGFloat, to: CGFloat
    private let duration: TimeInterval
    private var lastTick: Double?
    private var elapsed = 0.0
    private var completion: (() -> Void)?
    init(window: NSWindow, from: CGFloat, to: CGFloat, duration: TimeInterval, completion: (() -> Void)? = nil) {
        self.window = window; self.from = from; self.to = to; self.duration = duration; self.completion = completion
        window.alphaValue = from
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in self?.advance() }
        RunLoop.main.add(timer, forMode: .common); self.timer = timer
    }
    private func advance() {
        guard let window else { cancel(); return }
        let now = ProcessInfo.processInfo.systemUptime
        if let lastTick { elapsed += min(0.05, now - lastTick) }
        lastTick = now
        let progress = duration > 0 ? elapsed / duration : 1
        window.alphaValue = from + (to - from) * CGFloat(TabLiftGeometry.easeOut(progress))
        if progress >= 1 {
            let completion = self.completion; cancel(); completion?()
        }
    }
    func cancel() { timer?.invalidate(); timer = nil; completion = nil }
    deinit { cancel() }
}

/// Cocoa screen coordinates. The new window retains the lifted card's top edge.
struct TabPresentationPlacement: Equatable {
    let pointer: NSPoint
    let sourceSize: NSSize
    let previewHeight: CGFloat
    func frame(minimum: NSSize) -> NSRect {
        let size = NSSize(width: max(sourceSize.width, minimum.width), height: max(sourceSize.height, minimum.height))
        return NSRect(x: pointer.x - size.width / 2, y: pointer.y + previewHeight / 2 - size.height,
                      width: size.width, height: size.height)
    }
}

private final class TabTearoffPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

final class TabLiftRenderState: ObservableObject {
    let capsuleHeight: CGFloat
    let cardHeaderHeight: CGFloat
    @Published var size: NSSize
    @Published var expansion: Double = 0
    @Published var image: NSImage?
    init(size: NSSize, paneStyle: WorkspacePaneStyle) {
        self.size = size; capsuleHeight = size.height
        cardHeaderHeight = paneStyle == .compact ? 22 : 30
    }
}

/// One passive native surface for the whole drag. The renderer never owns a
/// terminal or PTY. Pointer movement is immediate; only the shape springs.
final class TabTearoffPreview {
    private let panel: NSPanel
    private weak var source: NSWindow?
    private let capture: NSRect
    let cardSize: NSSize
    private let render: TabLiftRenderState
    private let spring: Spring?
    private var capsuleFrame = NSRect.zero
    private var cardCenter = NSPoint.zero
    private var expansion = 0.0, velocity = 0.0, target = 0.0
    private var timer: Timer?
    private var lastTick = 0.0
    private var closing = false, closed = false
    private var settling: (from: NSRect, to: NSRect, began: Double, duration: Double)?
    private var fadeElapsed: Double?
    private var retirementKeepAlive: TabTearoffPreview?
    private var retirementObservers: [NSObjectProtocol] = []
    var frame: NSRect { panel.frame }
    var windowNumber: Int { panel.windowNumber }
    var expansionProgress: Double { expansion }
    var targetCardFrame: NSRect { NSRect(x: cardCenter.x - cardSize.width / 2, y: cardCenter.y - cardSize.height / 2,
                                        width: cardSize.width, height: cardSize.height) }

    init?(model: WorkspaceModel, source: NSWindow, capsule: NSRect) {
        guard let tab = model.currentTab, let pane = model.panes[tab.focused], let root = source.contentView else { return nil }
        root.layoutSubtreeIfNeeded()
        let logical = model.layoutBounds(root.bounds.size).intersection(root.bounds)
        guard logical.width > 0, logical.height > 0 else { return nil }
        capture = root.isFlipped ? logical : NSRect(x: logical.minX, y: root.bounds.maxY - logical.maxY, width: logical.width, height: logical.height)
        cardSize = TabLiftGeometry.cardSize(canvas: logical.size, paneStyle: model.paneStyle)
        spring = model.animationStyle.spring(reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        self.source = source; capsuleFrame = capsule
        render = TabLiftRenderState(size: capsule.size, paneStyle: model.paneStyle)
        panel = TabTearoffPanel(contentRect: capsule, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false; panel.isOpaque = false; panel.backgroundColor = .clear
        panel.hasShadow = true; panel.ignoresMouseEvents = true; panel.hidesOnDeactivate = true
        panel.animationBehavior = .none
        panel.collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
        let host = NSHostingView(rootView: TabTearoffCard(pane: pane, label: tab.label, count: tab.paneIDs.count,
            iconPanes: model.iconPaneIDs(for: tab).compactMap { model.panes[$0] }, iconPreferences: model.tabIcons,
            dark: model.dark, paneStyle: model.paneStyle, sidebar: model.tabStyle.isSidebar, render: render)
            .environment(\.workspaceTheme, model.theme)
            .environment(\.workspaceInterface, model.interfaceAppearance)
            .environment(\.workspaceWindowActive, model.windowActive)
            .environment(\.shellIconTheme, model.shellIconTheme))
        host.sizingOptions = []; panel.contentView = host
        // A child window stays above its parent. Ordered once, the preview dropped behind the
        // window when the mouse button came up (AppKit re-fronts the clicked window), so the
        // released tab vanished until the strip revealed it after settling.
        if source.isVisible, NSApp.isActive { source.addChildWindow(panel, ordered: .above) }
    }
    func follow(capsule: NSRect, cardCenter: NSPoint, detaching: Bool) {
        guard !closing, !closed else { return }
        advance()
        capsuleFrame = capsule; self.cardCenter = cardCenter
        if detaching, render.image == nil, let root = source?.contentView,
           let bitmap = root.bitmapImageRepForCachingDisplay(in: capture) {
            root.cacheDisplay(in: capture, to: bitmap)
            let image = NSImage(size: capture.size); image.addRepresentation(bitmap); render.image = image
        }
        target = detaching ? 1 : 0
        if spring == nil { expansion = target; velocity = 0 }
        paint(); if expansion != target || velocity != 0 { startTimer() }
    }
    /// Slot settling keeps the lifted surface visible until the model reveals
    /// its final tab. A rapid new press may still close this preview immediately.
    func settle(to rect: NSRect, duration: TimeInterval) {
        guard !closed else { return }
        closing = true; target = 0
        observeRetirement(of: source)
        guard !closed else { return }
        retirementKeepAlive = self
        guard spring != nil, duration > 0 else { close(); return }
        settling = (frame, rect, ProcessInfo.processInfo.systemUptime, duration)
        startTimer()
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self] in self?.close() }
    }
    /// Keep the snapshot under the native document-window reveal, then fade it.
    func retireAfterPresentation(in destination: NSWindow) {
        guard !closed else { return }
        closing = true
        observeRetirement(of: destination)
        guard !closed else { return }
        guard spring != nil else { close(); return }
        retirementKeepAlive = self
        fadeElapsed = 0; lastTick = 0
        startTimer()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.close() }
    }
    private func startTimer() {
        guard !closed, timer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in self?.advance(); self?.paint() }
        RunLoop.main.add(timer, forMode: .common); self.timer = timer
    }
    private func observeRetirement(of window: NSWindow?) {
        guard let window else { close(); return }
        for (name, object) in [(NSApplication.didResignActiveNotification, NSApp as AnyObject),
                               (NSWindow.willCloseNotification, window as AnyObject)] {
            retirementObservers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in self?.close() })
        }
    }
    private func advance() {
        let now = ProcessInfo.processInfo.systemUptime
        let delta = lastTick > 0 ? min(0.05, now - lastTick) : 0
        if let fadeElapsed {
            self.fadeElapsed = fadeElapsed + delta
            if fadeElapsed + delta >= 0.2 { close(); return }
        }
        if let spring, lastTick > 0 {
            spring.update(value: &expansion, velocity: &velocity, target: target, deltaTime: delta)
            if abs(expansion - target) < 0.0001, abs(velocity) < 0.001 { expansion = target; velocity = 0 }
        }
        lastTick = now
        if settling == nil, fadeElapsed == nil, expansion == target, velocity == 0 { timer?.invalidate(); timer = nil }
    }
    private func paint() {
        guard !closed else { return }
        if let fadeElapsed { panel.alphaValue = 1 - CGFloat(TabLiftGeometry.easeOut(fadeElapsed / 0.2)); return }
        var rect = TabLiftGeometry.interpolate(capsuleFrame, targetCardFrame, expansion)
        if let settling, let spring {
            let elapsed = ProcessInfo.processInfo.systemUptime - settling.began
            let progress: Double = spring.value(target: 1.0, time: elapsed)
            rect = TabLiftGeometry.interpolate(settling.from, settling.to, progress)
        }
        render.size = rect.size; render.expansion = expansion
        panel.setFrame(rect, display: false)
        panel.contentView?.layoutSubtreeIfNeeded()
    }
    func close() {
        guard !closed else { return }; closed = true
        retirementObservers.forEach(NotificationCenter.default.removeObserver); retirementObservers.removeAll()
        timer?.invalidate(); timer = nil; panel.parent?.removeChildWindow(panel); panel.orderOut(nil); panel.close()
        retirementKeepAlive = nil
    }
    deinit { close() }
}
