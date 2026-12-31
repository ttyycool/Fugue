import AppKit
import Foundation

/// How the user sends a message from Fugue Agents' message composers.
public enum DeckSendShortcut: String, CaseIterable, Identifiable, Sendable {
    case enter = "enter"
    case commandEnter = "command_enter"

    public var id: String { rawValue }

    /// Key in `UserDefaults`, read and written through `DeckStore.adoptPreferences(_:)`.
    public static let defaultsKey = "fugue.deck.sendShortcut.v1"

    /// Existing behavior: Return sends, Shift+Return inserts a newline.
    public static let defaultValue: DeckSendShortcut = .enter

    public static func load(from defaults: UserDefaults) -> DeckSendShortcut {
        guard let raw = defaults.string(forKey: defaultsKey),
              let value = DeckSendShortcut(rawValue: raw) else {
            return defaultValue
        }
        return value
    }

    public func save(to defaults: UserDefaults) {
        defaults.set(rawValue, forKey: Self.defaultsKey)
    }

    /// Option label shown in Settings.
    public var label: String {
        switch self {
        case .enter: return "回车 (Enter)"
        case .commandEnter: return "Command+Enter (⌘Enter)"
        }
    }

    /// Short key text for tooltips.
    public var sendKeyDisplay: String {
        switch self {
        case .enter: return "Enter"
        case .commandEnter: return "⌘Enter"
        }
    }

    public var newlineKeyDisplay: String {
        switch self {
        case .enter: return "Shift+Enter"
        case .commandEnter: return "Enter"
        }
    }

    public var sendButtonHelp: String {
        "发送 (\(sendKeyDisplay)) · 换行 (\(newlineKeyDisplay))"
    }

    public func handoffSendHelp(agentName: String) -> String {
        "在当前 Tab 切换至 \(agentName) 并发送消息 (\(sendKeyDisplay))"
    }

    public var steerHelp: String {
        "Steer：向当前执行中的轮次追加引导 (\(sendKeyDisplay))"
    }

    public func questionSubmitHelp(title: String) -> String {
        "\(title) (\(sendKeyDisplay))"
    }

    public var settingsDetail: String {
        switch self {
        case .enter:
            return "按 Enter 发送消息，按 Shift+Enter 换行。输入法组字期间按回车仅用于确认候选词，不会发送。"
        case .commandEnter:
            return "按 Command+Enter 发送消息，单按 Enter 或 Shift+Enter 换行。输入法组字期间按回车仅用于确认候选词，不会发送。"
        }
    }

    /// Return (36) and Keypad Enter (76) key codes on macOS.
    public static func isReturnKeyCode(_ keyCode: UInt16) -> Bool {
        keyCode == 36 || keyCode == 76
    }

    /// Decides what Return / Keypad Enter does in the multi-line prompt editor (`DeckPromptEditor`).
    public func composerReturnAction(
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags,
        hasMarkedText: Bool
    ) -> DeckComposerReturnAction {
        guard Self.isReturnKeyCode(keyCode) else { return .passThrough }
        // Never treat a Return press as send or forced newline while an IME is composing.
        guard !hasMarkedText else { return .passThrough }

        let mods = modifiers.intersection([.shift, .control, .option, .command])
        if mods.contains(.shift) || mods.contains(.option) {
            return .insertNewline
        }
        if mods == .command {
            return .submit
        }
        if mods.isEmpty {
            switch self {
            case .enter: return .submit
            case .commandEnter: return .insertNewline
            }
        }
        return .passThrough
    }

    /// Decides what Return / Keypad Enter does in a single-line agent reply field
    /// (`DeckClaudeQuestionCard`, `DeckUserInputCard`).
    public func singleLineReplyReturnAction(
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags,
        hasMarkedText: Bool
    ) -> DeckSingleLineReplyReturnAction {
        guard Self.isReturnKeyCode(keyCode) else { return .passThrough }
        guard !hasMarkedText else { return .passThrough }

        let mods = modifiers.intersection([.shift, .control, .option, .command])
        if mods == .command {
            return .submit
        }
        if mods.isEmpty {
            switch self {
            case .enter: return .submit
            case .commandEnter: return .ignore
            }
        }
        if mods.contains(.shift) || mods.contains(.option) {
            return .ignore
        }
        return .passThrough
    }
}

public enum DeckComposerReturnAction: Equatable, Sendable {
    case submit
    case insertNewline
    case passThrough
}

public enum DeckSingleLineReplyReturnAction: Equatable, Sendable {
    case submit
    case ignore
    case passThrough
}
