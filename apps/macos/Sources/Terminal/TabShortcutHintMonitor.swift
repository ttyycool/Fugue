import AppKit
import Combine

// MARK: - Command-Hold Tab Shortcut Badges (⌘1..⌘9)

final class TabShortcutHintMonitor: ObservableObject {
    @Published private(set) var showsHints = false
    private weak var window: NSWindow?
    private var monitor: Any?
    private var observers: [NSObjectProtocol] = []
    private var timer: Timer?
    static let holdDelay: TimeInterval = 0.16
    /// Each window's monitor, for the debug channel (`holdCommand`, the state's hints).
    private static let byWindow = NSMapTable<NSWindow, TabShortcutHintMonitor>.weakToWeakObjects()

    static func monitor(for window: NSWindow) -> TabShortcutHintMonitor? { byWindow.object(forKey: window) }

    deinit { detach() }

    static func shortcutNumber(for index: Int, total: Int) -> Int? {
        guard index >= 0, index < total, total > 0 else { return nil }
        if index < 8 { return index + 1 }
        if index == total - 1 { return 9 }
        return nil
    }

    func attach(to window: NSWindow?) {
        guard self.window !== window else { return }
        detach()
        guard let window else { return }
        self.window = window
        Self.byWindow.setObject(self, forKey: window)
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown, .leftMouseDown, .rightMouseDown]) { [weak self] event in
            self?.process(event)
            return event
        }
        for (name, object) in [
            (NSApplication.didResignActiveNotification, NSApp as AnyObject?),
            (NSWindow.didResignKeyNotification, window as AnyObject?),
            (NSWindow.willCloseNotification, window as AnyObject?)
        ] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
                self?.reset()
            })
        }
    }

    func detach() {
        if let window, Self.byWindow.object(forKey: window) === self { Self.byWindow.removeObject(forKey: window) }
        if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        timer?.invalidate(); timer = nil
        window = nil
        if showsHints { showsHints = false }
    }

    func process(_ event: NSEvent, immediate: Bool = false) {
        if let window, event.window != nil, event.window !== window {
            reset()
            return
        }
        switch event.type {
        case .flagsChanged:
            let relevant = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if relevant == .command {
                if showsHints { return }
                if immediate {
                    timer?.invalidate(); timer = nil
                    showsHints = true
                } else if timer == nil {
                    timer = Timer.scheduledTimer(withTimeInterval: Self.holdDelay, repeats: false) { [weak self] _ in
                        guard let self else { return }
                        self.timer = nil
                        if NSEvent.modifierFlags.intersection([.command, .option, .control, .shift]) == .command {
                            self.showsHints = true
                        }
                    }
                }
            } else {
                reset()
            }
        case .keyDown, .leftMouseDown, .rightMouseDown:
            if event.type == .keyDown {
                let chars = event.charactersIgnoringModifiers ?? ""
                if ("1"..."9").contains(chars), event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command {
                    return
                }
            }
            reset()
        default:
            break
        }
    }

    func setShowsHintsForTesting(_ visible: Bool) {
        timer?.invalidate(); timer = nil
        showsHints = visible
    }

    func reset() {
        timer?.invalidate(); timer = nil
        if showsHints { showsHints = false }
    }
}
