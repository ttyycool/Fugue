import AppKit
import SwiftUI

/// Where an enlarged image larger than its area is scrolled to. Sizes and origins are in points,
/// y down; an axis on which the image fits does not move.
enum DeckImagePan {
    /// A point of the image (0...1 on each axis) and where in the window it was clicked; nil for
    /// the middle of the area.
    struct Focus: Equatable {
        var unit: CGPoint
        var window: NSPoint?

        static let center = Focus(unit: CGPoint(x: 0.5, y: 0.5), window: nil)
    }

    static func overflows(content: CGSize, viewport: CGSize) -> Bool {
        content.width > viewport.width + 0.5 || content.height > viewport.height + 0.5
    }

    /// Scrolled from `start` by dragging the image by `drag`, stopping at its edges.
    static func origin(from start: CGPoint, drag: CGSize, content: CGSize, viewport: CGSize) -> CGPoint {
        CGPoint(x: axis(start.x - drag.width, start: start.x, content: content.width, viewport: viewport.width),
                y: axis(start.y - drag.height, start: start.y, content: content.height, viewport: viewport.height))
    }

    /// Scrolled so that `unit` of the image is at `point` of the area, as far as its edges allow.
    static func origin(showing unit: CGPoint, at point: CGPoint, content: CGSize, viewport: CGSize, from start: CGPoint) -> CGPoint {
        CGPoint(x: axis(unit.x * content.width - point.x, start: start.x, content: content.width, viewport: viewport.width),
                y: axis(unit.y * content.height - point.y, start: start.y, content: content.height, viewport: viewport.height))
    }

    private static func axis(_ value: CGFloat, start: CGFloat, content: CGFloat, viewport: CGFloat) -> CGFloat {
        content > viewport ? min(max(0, value), content - viewport) : start
    }
}

/// Over an enlarged image in its scroll view: a drag with the left button moves the image, a
/// click without one is `onClick`. The right-click menu is the image's under it, and so is the
/// click when the whole image is in view.
struct DeckImagePanSurface: NSViewRepresentable {
    /// What stays in place as the image is enlarged.
    let focus: DeckImagePan.Focus
    /// The left button went down on the image, or up again.
    let onPress: (Bool) -> Void
    let onClick: () -> Void

    func makeNSView(context: Context) -> DeckImagePanView {
        let view = DeckImagePanView()
        view.focus = focus
        view.onPress = onPress
        view.onClick = onClick
        return view
    }

    func updateNSView(_ nsView: DeckImagePanView, context: Context) {
        nsView.onPress = onPress
        nsView.onClick = onClick
    }
}

final class DeckImagePanView: NSView {
    /// How far the mouse moves from a press before it drags the image.
    static let dragThreshold: CGFloat = 3

    /// Taken once, when the image is first laid out.
    var focus: DeckImagePan.Focus?
    var onPress: (Bool) -> Void = { _ in }
    var onClick: () -> Void = {}
    private var press: (location: NSPoint, origin: CGPoint)?
    private var dragging = false
    private var showsHand = false

    override var isFlipped: Bool { true }

    /// As the buttons around it: the press that brings the window forward counts.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private var overflows: Bool {
        guard let clip = enclosingScrollView?.contentView else { return false }
        return DeckImagePan.overflows(content: bounds.size, viewport: clip.bounds.size)
    }

    /// The image's menu is the SwiftUI view's under it. Everything else is this view's, so AppKit
    /// asks it for the cursor each time the image moves; the scroll wheel goes up to the scroll view.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard overflows else { return nil }
        if let event = NSApp.currentEvent, DeckLinkClick.isContextClick(event.type, modifiers: event.modifierFlags) { return nil }
        return super.hitTest(point)
    }

    // MARK: Where it starts

    override func layout() {
        super.layout()
        guard let focus, window != nil, let clip = enclosingScrollView?.contentView,
              clip.bounds.width > 0, clip.bounds.height > 0, bounds.width > 0, bounds.height > 0 else { return }
        self.focus = nil
        let viewport = clip.bounds.size
        var point = CGPoint(x: viewport.width / 2, y: viewport.height / 2)
        if let location = focus.window {
            let inClip = clip.convert(location, from: nil)
            point = CGPoint(x: inClip.x - clip.bounds.minX,
                            y: clip.isFlipped ? inClip.y - clip.bounds.minY : clip.bounds.maxY - inClip.y)
        }
        scroll(to: DeckImagePan.origin(showing: focus.unit, at: point, content: bounds.size, viewport: viewport, from: origin))
    }

    // MARK: Dragging

    override func mouseDown(with event: NSEvent) {
        press = (event.locationInWindow, origin)
        dragging = false
        onPress(true)
        updateCursor()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let press, let clip = enclosingScrollView?.contentView else { return }
        // The window's y goes up.
        let drag = CGSize(width: event.locationInWindow.x - press.location.x, height: press.location.y - event.locationInWindow.y)
        if !dragging {
            guard hypot(drag.width, drag.height) >= Self.dragThreshold else { return }
            dragging = true
        }
        scroll(to: DeckImagePan.origin(from: press.origin, drag: drag, content: bounds.size, viewport: clip.bounds.size))
        updateCursor()
    }

    override func mouseUp(with event: NSEvent) {
        let clicked = press != nil && !dragging
        press = nil
        dragging = false
        onPress(false)
        updateCursor()
        if clicked { onClick() }
    }

    /// The part of the image at the area's top left.
    private var origin: CGPoint {
        guard let clip = enclosingScrollView?.contentView else { return .zero }
        let shown = convert(clip.bounds, from: clip)
        return CGPoint(x: shown.minX, y: shown.minY)
    }

    private func scroll(to target: CGPoint) {
        guard let scrollView = enclosingScrollView else { return }
        let clip = scrollView.contentView
        let now = origin
        var bounds = clip.bounds.origin
        bounds.x += target.x - now.x
        bounds.y += (clip.isFlipped ? 1 : -1) * (target.y - now.y)
        guard bounds != clip.bounds.origin else { return }
        clip.scroll(to: bounds)
        scrollView.reflectScrolledClipView(clip)
    }

    // MARK: The hand

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .inVisibleRect, .mouseMoved, .mouseEnteredAndExited, .cursorUpdate],
                                       owner: self))
    }

    override func cursorUpdate(with event: NSEvent) { updateCursor() }
    override func mouseEntered(with event: NSEvent) { updateCursor() }
    override func mouseMoved(with event: NSEvent) { updateCursor() }

    override func mouseExited(with event: NSEvent) {
        if press == nil { hideHand() }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil { hideHand() }
    }

    private func hideHand() {
        guard showsHand else { return }
        showsHand = false
        NSCursor.arrow.set()
    }

    /// The open hand over an image that can be dragged, the closed one while it is. Set again
    /// after the event: the text under the enlarged image sets its own cursor on the same move.
    private func updateCursor() {
        guard press != nil || overflows else { return hideHand() }
        showsHand = true
        cursor.set()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.showsHand else { return }
            self.cursor.set()
        }
    }

    private var cursor: NSCursor { press == nil ? .openHand : .closedHand }
}

extension View {
    /// The hand of an image that can be dragged (`open`), closed while it is. `DeckImagePanView`
    /// sets it on the mouse's moves; SwiftUI, which sets its own each time the image moves under a
    /// still pointer, is told of it here.
    @ViewBuilder
    func deckGrabPointer(open: Bool, closed: Bool) -> some View {
        if #available(macOS 15.0, *) {
            pointerStyle(open ? (closed ? .grabActive : .grabIdle) : nil)
        } else {
            self
        }
    }

    /// The arrow over the enlarged image's layer, wherever nothing in it asks for another.
    @ViewBuilder
    func deckArrowPointer() -> some View {
        if #available(macOS 15.0, *) {
            pointerStyle(.default)
        } else {
            self
        }
    }
}
