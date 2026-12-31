import AppKit
import SwiftUI

/// Controls in the title-bar band that drag something other than the window (tab
/// rows, pane titles) keep the window still while the pointer rests on them;
/// otherwise macOS starts a window drag before the control sees the press.
/// Several owners may hold one window; it regains its own movability when the
/// last one lets go.
enum WindowMovementReservation {
    private final class Hold {
        weak var window: NSWindow?
        let movable: Bool
        var owners: Set<ObjectIdentifier> = []
        init(_ window: NSWindow) { self.window = window; movable = window.isMovable }
    }
    private static var holds: [ObjectIdentifier: Hold] = [:]
    private static var heldBy: [ObjectIdentifier: ObjectIdentifier] = [:]

    static func reserve(_ window: NSWindow, by owner: AnyObject) {
        observeFocusChanges()
        let key = ObjectIdentifier(window), id = ObjectIdentifier(owner)
        if heldBy[id] != key { release(by: owner) }
        let hold = holds[key] ?? Hold(window)
        holds[key] = hold; hold.owners.insert(id); heldBy[id] = key
        if window.isMovable { window.isMovable = false }
    }
    static func release(by owner: AnyObject) {
        let id = ObjectIdentifier(owner)
        guard let key = heldBy.removeValue(forKey: id), let hold = holds[key] else { return }
        hold.owners.remove(id)
        guard hold.owners.isEmpty else { return }
        holds[key] = nil
        hold.window?.isMovable = hold.movable
    }
    /// Hover owners miss their exit events once the window stops being key, so
    /// holds end there; an owner re-reserves when the pointer next reaches it.
    static func clear(_ window: NSWindow? = nil) {
        for (key, hold) in holds where window == nil || hold.window === window {
            holds[key] = nil
            for owner in hold.owners { heldBy[owner] = nil }
            hold.window?.isMovable = hold.movable
        }
    }
    private static var observers: [NSObjectProtocol] = []
    private static func observeFocusChanges() {
        guard observers.isEmpty else { return }
        observers = [
            NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: nil, queue: .main) { note in
                if let window = note.object as? NSWindow { clear(window) }
            },
            NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { _ in clear() },
        ]
    }
}

/// Keeps the window still while the pointer rests on a control. Never drag the
/// window from a pressed button, even in the title-bar band; macOS decides that
/// before the button sees the press, so the reservation is made on hover.
struct WindowMovementGuard: NSViewRepresentable {
    let active: Bool
    func makeNSView(context: Context) -> WindowMovementGuardView { WindowMovementGuardView() }
    func updateNSView(_ view: WindowMovementGuardView, context: Context) { view.active = active }
    static func dismantleNSView(_ view: WindowMovementGuardView, coordinator: ()) { view.active = false }
}

final class WindowMovementGuardView: NSView {
    var active = false { didSet { if active != oldValue { apply() } } }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func isAccessibilityElement() -> Bool { false }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); apply() }
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow !== window { WindowMovementReservation.release(by: self) }
        super.viewWillMove(toWindow: newWindow)
    }
    private func apply() {
        if active, let window { WindowMovementReservation.reserve(window, by: self) }
        else { WindowMovementReservation.release(by: self) }
    }
}
