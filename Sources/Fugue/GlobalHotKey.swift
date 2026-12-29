import AppKit
import Carbon.HIToolbox
import Combine

/// Settings › Shortcuts › Global › Toggle Visibility (Build 1758
/// `client.visibility.toggle`): a system-wide hot key that shows Fugue from any
/// app, or hides it when it is in front. Only a single-stroke binding registers.
final class GlobalVisibilityHotKey {
    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private var observation: AnyCancellable?
    private var registered: (UInt32, UInt32)?
    private let action: () -> Void
    private static weak var current: GlobalVisibilityHotKey?

    init(controller: ShortcutController, action: @escaping () -> Void) {
        self.action = action
        Self.current = self
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            DispatchQueue.main.async { GlobalVisibilityHotKey.current?.action() }
            return noErr
        }, 1, &spec, nil, &handler)
        observation = controller.$revision.receive(on: RunLoop.main).sink { [weak self, weak controller] _ in
            guard let self, let controller else { return }
            self.update(controller.bindings(for: "toggleVisibility").first(where: { $0.count == 1 })?.first)
        }
    }
    deinit {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        if let handler { RemoveEventHandler(handler) }
    }
    private func update(_ stroke: ShortcutStroke?) {
        let next = stroke.flatMap { stroke -> (UInt32, UInt32)? in
            guard let code = Self.keyCode(stroke) else { return nil }
            var modifiers: UInt32 = 0
            if stroke.modifiers & 1 != 0 { modifiers |= UInt32(cmdKey) }
            if stroke.modifiers & 2 != 0 { modifiers |= UInt32(controlKey) }
            if stroke.modifiers & 4 != 0 { modifiers |= UInt32(optionKey) }
            if stroke.modifiers & 8 != 0 { modifiers |= UInt32(shiftKey) }
            return (UInt32(code), modifiers)
        }
        guard next?.0 != registered?.0 || next?.1 != registered?.1 else { return }
        if let hotKey { UnregisterEventHotKey(hotKey); self.hotKey = nil }
        registered = nil
        guard let next else { return }
        var reference: EventHotKeyRef?
        let status = RegisterEventHotKey(next.0, next.1, EventHotKeyID(signature: OSType(0x5459_434F), id: 1), GetApplicationEventTarget(), 0, &reference)
        if status == noErr { hotKey = reference; registered = next }
        else { NSLog("Could not register the Toggle Visibility shortcut: %d", status) }
    }
    /// Recorded strokes carry their key code; file bindings name a US key cap.
    static func keyCode(_ stroke: ShortcutStroke) -> UInt16? {
        if stroke.key.hasPrefix("code:") { return UInt16(stroke.key.dropFirst(5)) }
        if stroke.code != 0 { return stroke.code }
        let table: [String: Int] = [
            "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E, "f": kVK_ANSI_F, "g": kVK_ANSI_G, "h": kVK_ANSI_H,
            "i": kVK_ANSI_I, "j": kVK_ANSI_J, "k": kVK_ANSI_K, "l": kVK_ANSI_L, "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O, "p": kVK_ANSI_P,
            "q": kVK_ANSI_Q, "r": kVK_ANSI_R, "s": kVK_ANSI_S, "t": kVK_ANSI_T, "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X,
            "y": kVK_ANSI_Y, "z": kVK_ANSI_Z, "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3, "4": kVK_ANSI_4, "5": kVK_ANSI_5,
            "6": kVK_ANSI_6, "7": kVK_ANSI_7, "8": kVK_ANSI_8, "9": kVK_ANSI_9, " ": kVK_Space, "space": kVK_Space, "`": kVK_ANSI_Grave,
            "-": kVK_ANSI_Minus, "=": kVK_ANSI_Equal, "[": kVK_ANSI_LeftBracket, "]": kVK_ANSI_RightBracket, "\\": kVK_ANSI_Backslash,
            ";": kVK_ANSI_Semicolon, "'": kVK_ANSI_Quote, ",": kVK_ANSI_Comma, ".": kVK_ANSI_Period, "/": kVK_ANSI_Slash,
            "\r": kVK_Return, "\t": kVK_Tab, "\u{1b}": kVK_Escape
        ]
        return table[stroke.key].map(UInt16.init)
    }
}
