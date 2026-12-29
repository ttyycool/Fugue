import AppKit
import CryptoKit
import FugueConfigurationValue
import FugueFoundation

extension ConfigurationValue {
    var fields: [String: Self]? {
        if case .object(let value) = self { return value }
        return nil
    }
    var string: String? {
        if case .string(let value) = self { return value }
        return nil
    }
    var number: Double? {
        if case .number(let value) = self { return value }
        return nil
    }
    var boolean: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }
    var jsonObjectValue: Any {
        switch self {
        case .null: return NSNull()
        case .string(let value): return value
        case .number(let value): return value
        case .bool(let value): return value
        case .array(let values): return values.map(\.jsonObjectValue)
        case .object(let values): return values.mapValues(\.jsonObjectValue)
        }
    }
}
extension ConfigurationKey {
    var shortcutStroke: ShortcutStroke {
        ShortcutStroke(
            key: physicalCode.map { "code:\($0)" } ?? Self.logicalValue(key), code: physicalCode ?? 0,
            modifiers: modifiers, unshifted: true)
    }
}
extension ShortcutInvocation {
    var fields: [String: ConfigurationValue] { args?.fields ?? [:] }
    var normalized: Self { Self(name: name, args: args == ConfigurationValue.object([:]) ? nil : args) }
}

enum ShortcutFileReference {
    static let names: [String: String] = [
        "client.window.new": "newWindow", "client.window.close": "closeWindow",
        "client.window.fullscreen.toggle": "toggleFullScreen", "client.close": "closePane",
        "client.settings": "settings", "client.palette.toggle": "palette", "client.notice.dismiss": "dismissNotice",
        "client.update.accept": "installUpdate", "client.update.accept_when_idle": "relaunchUpdateWhenIdle",
        "session.new": "newSession", "session.switch": "changeSession", "session.next": "nextSession",
        "session.previous": "previousSession", "session.rename": "renameWorkspace", "session.close": "closeSession",
        "session.collapse": "collapseSession", "session.collapse_others": "collapseOtherSessions",
        "client.tab.rename": "renameTab", "client.theme.picker": "changeTheme",
        "client.version.copy": "copyVersionInfo", "client.debug.copy": "copyDebugInfo",
        "client.tab.new": "newTab", "client.tab.close": "closeTab", "client.tab.next": "nextTab",
        "client.tab.previous": "previousTab", "client.tab.move.backward": "moveTabLeft",
        "client.tab.move.forward": "moveTabRight", "client.tab.move_to_new_window": "moveTabToWindow",
        "pane.split.left": "splitLeft", "pane.split.right": "splitColumns", "pane.split.up": "splitUp",
        "pane.split.down": "splitRows", "pane.split.auto": "splitBestFit", "pane.zoom": "zoomPane",
        "pane.float": "floatPane", "pane.close": "closePaneOnly", "pane.balance": "balanceSplits",
        "pane.focus_next": "nextPane", "pane.focus_previous": "previousPane", "pane.go_to_directory": "goToDirectory",
        "pane.insert_path": "insertPath",
        "client.find.open": "find", "client.find.next": "findOlder", "client.find.previous": "findNewer",
        "client.font.increase": "largerFont", "client.font.decrease": "smallerFont", "client.font.reset": "resetFont",
        "client.sidebar.toggle": "toggleSidebar", "client.sidebar.activity.toggle": "activity",
        "client.tab_style.toggle": "toggleTabStyle",
        "client.config.copy_path": "copyConfigurationPath", "client.config.reload": "reloadConfiguration",
        "client.key.forward": "forwardKey",
        "client.diagnostics": "diagnostics", "session.refresh": "refreshSessions",
        "pane.minimize_floating": "minimizeFloating", "pane.minimize_all_floating": "minimizeAllFloating",
        "client.prompt.previous": "jumpToPreviousPrompt", "client.prompt.next": "jumpToNextPrompt",
        "client.sidebar.filter.focus": "focusTabFilter",
        "client.sidebar.activity.by_session": "showActivityBySession",
        "client.sidebar.activity.by_priority": "showActivityByPriority", "pane.copy_id": "copyPaneID",
        "com.superlogical.terminal.clear": "clearTerminal", "com.superlogical.terminal.reset": "resetTerminal",
        "client.theme.change": "changeTheme", "client.theme.import": "importThemeFile",
        "client.help": "showFugueHelp", "client.onboarding": "openOnboarding", "client.permissions": "grantPermissions",
        "client.shortcuts.edit": "changeShortcut",
        "client.agents.setup": "installAgents", "client.visibility.toggle": "toggleVisibility",
        "session.expand": "expandSession",
        "client.scroll.page_up": "scrollFocusedPageUp", "client.scroll.page_down": "scrollFocusedPageDown",
        "client.tab.close_others": "closeOtherTabs", "pane.close_others": "closeOtherPanes",
        "pane.new_floating": "newFloatingPane", "pane.rename": "renamePane",
        "pane.copy": "copyFromPane", "pane.paste": "pasteIntoPane", "pane.select_all": "selectAllInPane",
        "pane.move_to_new_tab": "movePaneToNewTab", "pane.move_to_tab": "movePaneToTab",
        // With Build 1758's quick switcher flag off (the default), these open the session switcher and Activity.
        "pane.go_to": "goToAnything", "session.select": "changeSession", "pane.view_activity": "activity"
    ]
    static func invocation(for id: String) -> ShortcutInvocation {
        let preferred: [String: String] = [
            "closePane": "client.close", "changeSession": "session.switch",
            "activity": "client.sidebar.activity.toggle"
        ]
        if let name = preferred[id] ?? names.keys.sorted().first(where: { names[$0] == id }) {
            return .init(name: name, args: nil)
        }
        if id.hasPrefix("focusPaneDirection."), let n = Int(id.split(separator: ".").last ?? ""),
            PaneDirection.allCases.indices.contains(n)
        {
            return .init(name: "pane.focus." + PaneDirection.allCases[n].rawValue, args: nil)
        }
        if id.hasPrefix("movePaneDirection."), let n = Int(id.split(separator: ".").last ?? ""),
            PaneDirection.allCases.indices.contains(n)
        {
            return .init(name: "pane.move." + PaneDirection.allCases[n].rawValue, args: nil)
        }
        if id.hasPrefix("chooseTab."), let n = Int(id.split(separator: ".").last ?? "") {
            return .init(name: "client.tab.goto", args: .object(["index": .number(Double(n < 0 ? -1 : n + 1))]))
        }
        return .init(name: actionNamespace + id, args: nil)
    }
    /// Native actions are named `fugue.<id>`.
    static let actionNamespace = "fugue."
    static func nativeID(_ reference: ShortcutInvocation) -> String? {
        let reference = reference.normalized
        let args = reference.fields
        guard reference.args == nil || reference.args?.fields != nil else { return nil }
        if args.isEmpty, reference.name.hasPrefix(actionNamespace) {
            return String(reference.name.dropFirst(actionNamespace.count))
        }
        if let id = names[reference.name], args.isEmpty { return id }
        for (name, prefix) in [("pane.focus.", "focusPaneDirection."), ("pane.move.", "movePaneDirection.")] {
            if reference.name.hasPrefix(name), args.isEmpty,
                let direction = PaneDirection(rawValue: String(reference.name.dropFirst(name.count))),
                let index = PaneDirection.allCases.firstIndex(of: direction)
            {
                return prefix + String(index)
            }
        }
        switch reference.name {
        case "pane.split":
            guard Set(args.keys) == ["direction"], let direction = args["direction"]?.string else { return nil }
            return [
                "left": "splitLeft", "right": "splitColumns", "up": "splitUp", "down": "splitRows",
                "auto": "splitBestFit"
            ][direction]
        case "pane.focus", "pane.move":
            guard let raw = args["direction"]?.string, let direction = PaneDirection(rawValue: raw),
                let index = PaneDirection.allCases.firstIndex(of: direction),
                Set(args.keys).isSubset(of: reference.name == "pane.focus" ? ["direction", "wrap"] : ["direction"]),
                args["wrap"] == nil || args["wrap"]?.boolean == true
            else { return nil }
            return (reference.name == "pane.focus" ? "focusPaneDirection." : "movePaneDirection.") + String(index)
        case "pane.resize":
            guard Set(args.keys).isSubset(of: ["direction", "amount"]), let direction = args["direction"]?.string,
                PaneDirection(rawValue: direction) != nil
            else { return nil }
            let amount = args["amount"]?.number ?? 5
            guard amount.isFinite, amount > 0, args["amount"] == nil || args["amount"]?.number != nil else {
                return nil
            }
            return "resizePaneFromShortcut"
        case "client.tab.goto":
            guard Set(args.keys) == ["index"], let n = args["index"]?.number, n.rounded() == n,
                n == -1 || (1...Double(Int32.max)).contains(n)
            else { return nil }
            return "chooseTab." + String(n == -1 ? -1 : Int(n) - 1)
        case "client.tab.move":
            guard Set(args.keys) == ["direction"] else { return nil }
            return args["direction"]?.string == "backward"
                ? "moveTabLeft" : args["direction"]?.string == "forward" ? "moveTabRight" : nil
        case "client.appearance.switch_mode":
            guard Set(args.keys) == ["mode"], let mode = args["mode"]?.string, ["light", "dark"].contains(mode) else {
                return nil
            }
            return "chooseColorScheme." + mode
        default: return nil
        }
    }
    static func identity(_ reference: ShortcutInvocation) -> String {
        let reference = reference.normalized
        if let id = nativeID(reference), invocation(for: id).normalized == reference { return id }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = (try? encoder.encode(reference)) ?? Data(reference.name.utf8)
        return "configured." + String(SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined().prefix(40))
    }
    static func luaKey(_ stroke: ShortcutStroke) throws -> String {
        var name: String
        if stroke.key.hasPrefix("code:") {
            guard let key = ConfigurationKey.physical.first(where: { $0.value == stroke.code })?.key else {
                throw ConfigurationKeyError("Cannot export physical key \(stroke.code)")
            }
            name = "[" + key + "]"
        } else {
            let key = stroke.logicalKey
            let specials = [
                "\r": "enter", "\n": "enter", "\t": "tab", " ": "space", "\u{1b}": "escape", "\u{7f}": "backspace",
                String(UnicodeScalar(NSDeleteFunctionKey)!): "delete",
                String(UnicodeScalar(NSLeftArrowFunctionKey)!): "left",
                String(UnicodeScalar(NSRightArrowFunctionKey)!): "right",
                String(UnicodeScalar(NSUpArrowFunctionKey)!): "up",
                String(UnicodeScalar(NSDownArrowFunctionKey)!): "down",
                String(UnicodeScalar(NSHomeFunctionKey)!): "home", String(UnicodeScalar(NSEndFunctionKey)!): "end",
                String(UnicodeScalar(NSPageUpFunctionKey)!): "pageup",
                String(UnicodeScalar(NSPageDownFunctionKey)!): "pagedown"
            ]
            if let special = specials[key] {
                name = special
            } else if let scalar = key.unicodeScalars.first, key.unicodeScalars.count == 1,
                scalar.value >= UInt32(NSF1FunctionKey), scalar.value <= UInt32(NSF25FunctionKey)
            {
                name = "f\(scalar.value-UInt32(NSF1FunctionKey)+1)"
            } else {
                name = key
            }
        }
        let parts =
            [(UInt8(2), "ctrl"), (4, "alt"), (8, "shift"), (1, "cmd")].compactMap {
                stroke.modifiers & $0.0 != 0 ? $0.1 : nil
            } + [name]
        return try ConfigurationKeyPath.parse(parts.joined(separator: "+")).canonical
    }
}

struct ResolvedShortcut {
    enum Origin: String { case native, file, recorded, blocked }
    let actionID: String?
    let invocation: ShortcutInvocation?
    let keys: [ShortcutStroke]
    let mode: String?
    let origin: Origin
    let source: String
    let callback: Int?
}

struct ShortcutInput {
    let event: NSEvent
    let flags: UInt8
    let raw: String?
    let unshifted: String?
    init(_ event: NSEvent) {
        self.event = event
        let flags = ShortcutStroke.flags(event.modifierFlags)
        let raw = event.charactersIgnoringModifiers.map(ShortcutStroke.normalized)
        self.flags = flags
        self.raw = raw
        unshifted = ShortcutStroke.unshiftedCharacters(event)
    }

    func matches(_ stroke: ShortcutStroke) -> Bool {
        guard flags == stroke.modifiers else { return false }
        if stroke.key.hasPrefix("code:") { return stroke.code == event.keyCode }
        guard let key = stroke.unshifted == true ? unshifted : raw, !key.isEmpty else {
            return stroke.code == event.keyCode
        }
        return ShortcutStroke.normalized(stroke.key) == key
    }
}
