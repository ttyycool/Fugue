import AppKit
import Combine
import FugueConfigurationValue
import FugueControlProtocol
import FugueFoundation

protocol ShortcutRecordingClient: AnyObject { func recordShortcutEvent(_ event: NSEvent) }

struct ShortcutStroke: Codable, Equatable, Hashable {
    let key: String
    let code: UInt16
    let modifiers: UInt8
    let unshifted: Bool?
    init(key: String, code: UInt16, modifiers: UInt8, unshifted: Bool? = nil) {
        self.key = key
        self.code = code
        self.modifiers = modifiers
        self.unshifted = unshifted
    }
    static func flags(_ flags: NSEvent.ModifierFlags) -> UInt8 {
        (flags.contains(.command) ? 1 : 0) | (flags.contains(.control) ? 2 : 0) | (flags.contains(.option) ? 4 : 0)
            | (flags.contains(.shift) ? 8 : 0)
    }
    static func normalized(_ text: String) -> String { (text == "\u{19}" ? "\t" : text).lowercased() }
    static func unshiftedCharacters(_ event: NSEvent) -> String? {
        guard let raw = event.charactersIgnoringModifiers, !raw.isEmpty else { return nil }
        let value = normalized(raw)
        let special = value.unicodeScalars.contains {
            $0.value < 32 || $0.value == 127 || (0xF700...0xF8FF).contains($0.value)
        }
        if !event.modifierFlags.contains(.shift) || special { return value }
        if let translated = event.characters(byApplyingModifiers: []), !translated.isEmpty {
            return normalized(translated)
        }
        return legacyUnshifted(value, flags(event.modifierFlags))
    }
    static func capture(_ event: NSEvent) -> Self? {
        guard event.type == .keyDown else { return nil }
        var key = Self.unshiftedCharacters(event) ?? ""
        if key.isEmpty { key = "code:\(event.keyCode)" }
        guard key.utf8.count <= 64 else { return nil }
        return Self(key: key, code: event.keyCode, modifiers: flags(event.modifierFlags), unshifted: true)
    }
    func matches(_ event: NSEvent) -> Bool {
        guard modifiers == Self.flags(event.modifierFlags) else { return false }
        if key.hasPrefix("code:") { return code == event.keyCode }
        let characters = unshifted == true ? Self.unshiftedCharacters(event) : event.charactersIgnoringModifiers
        guard let characters, !characters.isEmpty else { return code == event.keyCode }
        return Self.normalized(key) == Self.normalized(characters)
    }
    static func legacyUnshifted(_ key: String, _ flags: UInt8) -> String {
        let shifted = [
            "~": "`", "!": "1", "@": "2", "#": "3", "$": "4", "%": "5", "^": "6", "&": "7", "*": "8", "(": "9",
            ")": "0", "_": "-", "+": "=", "{": "[", "}": "]", ":": ";", "\"": "'", "<": ",", ">": ".", "?": "/",
            "|": "\\"
        ]
        return normalized(flags & 8 != 0 ? (shifted[key] ?? key) : key)
    }
    var logicalKey: String { unshifted == true ? Self.normalized(key) : Self.legacyUnshifted(key, modifiers) }
    func matches(_ other: Self) -> Bool {
        modifiers == other.modifiers
            && (key.hasPrefix("code:") || other.key.hasPrefix("code:")
                ? key.hasPrefix("code:") && other.key.hasPrefix("code:") && code == other.code
                : logicalKey == other.logicalKey)
    }
    static func same(_ lhs: [Self], _ rhs: [Self]) -> Bool {
        lhs.count == rhs.count && zip(lhs, rhs).allSatisfy { $0.0.matches($0.1) }
    }
    static func specialKey(_ code: UInt16) -> String? {
        let keys: [UInt16: String] = [
            36: "\r", 48: "\t", 34: "i", 47: ".", 123: String(UnicodeScalar(NSLeftArrowFunctionKey)!),
            124: String(UnicodeScalar(NSRightArrowFunctionKey)!), 125: String(UnicodeScalar(NSDownArrowFunctionKey)!),
            126: String(UnicodeScalar(NSUpArrowFunctionKey)!), 116: String(UnicodeScalar(NSPageUpFunctionKey)!),
            121: String(UnicodeScalar(NSPageDownFunctionKey)!)
        ]
        return keys[code]
    }
    var nativeFlags: NSEvent.ModifierFlags {
        var result: NSEvent.ModifierFlags = []
        if modifiers & 1 != 0 { result.insert(.command) }
        if modifiers & 2 != 0 { result.insert(.control) }
        if modifiers & 4 != 0 { result.insert(.option) }
        if modifiers & 8 != 0 { result.insert(.shift) }
        return result
    }
    var label: String {
        let special: [String: String] = [
            "\r": "↩", "\n": "↩", "\t": "⇥", " ": "Space", "\u{1b}": "⎋", "\u{7f}": "⌫",
            String(UnicodeScalar(NSLeftArrowFunctionKey)!): "←", String(UnicodeScalar(NSRightArrowFunctionKey)!): "→",
            String(UnicodeScalar(NSUpArrowFunctionKey)!): "↑", String(UnicodeScalar(NSDownArrowFunctionKey)!): "↓",
            String(UnicodeScalar(NSPageUpFunctionKey)!): "Page Up",
            String(UnicodeScalar(NSPageDownFunctionKey)!): "Page Down"
        ]
        let physical = key.hasPrefix("code:")
        let key =
            physical
            ? "[" + (ConfigurationKey.physical.first { $0.value == code }?.key ?? "Code \(code)") + "]" : logicalKey
        let keyLabel: String
        if key.unicodeScalars.count == 1, let scalar = key.unicodeScalars.first,
            scalar.value >= UInt32(NSF1FunctionKey), scalar.value <= UInt32(NSF35FunctionKey)
        {
            keyLabel = "F\(scalar.value-UInt32(NSF1FunctionKey)+1)"
        } else {
            keyLabel = special[key] ?? (physical ? key : key.uppercased())
        }
        return (modifiers & 2 != 0 ? "⌃" : "") + (modifiers & 4 != 0 ? "⌥" : "") + (modifiers & 8 != 0 ? "⇧" : "")
            + (modifiers & 1 != 0 ? "⌘" : "") + keyLabel
    }
    var isValid: Bool { !key.isEmpty && key.utf8.count <= 64 && !key.contains("\0") && modifiers <= 15 }
}
struct ShortcutInvocation: Codable, Equatable {
    let name: String
    let args: ConfigurationValue?
}
struct ShortcutOverride: Codable, Equatable {
    let action: String
    let sequence: [ShortcutStroke]
    let alternates: [[ShortcutStroke]]
    let removed: [[ShortcutStroke]]?
    let target: ShortcutInvocation?
    var bindings: [[ShortcutStroke]] { sequence.isEmpty ? [] : [sequence] + alternates }
    init(
        action: String, sequence: [ShortcutStroke], alternates: [[ShortcutStroke]] = [],
        removed: [[ShortcutStroke]]? = [], target: ShortcutInvocation? = nil
    ) {
        self.action = action
        self.sequence = sequence
        self.alternates = alternates
        self.removed = removed
        self.target = target
    }
    private enum CodingKeys: String, CodingKey { case action, sequence, alternates, removed, target }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        action = try values.decode(String.self, forKey: .action)
        sequence = try values.decode([ShortcutStroke].self, forKey: .sequence)
        alternates = try values.decodeIfPresent([[ShortcutStroke]].self, forKey: .alternates) ?? []
        removed = try values.decodeIfPresent([[ShortcutStroke]].self, forKey: .removed)
        target = try values.decodeIfPresent(ShortcutInvocation.self, forKey: .target)
    }
    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(action, forKey: .action)
        try values.encode(sequence, forKey: .sequence)
        if !alternates.isEmpty { try values.encode(alternates, forKey: .alternates) }
        try values.encodeIfPresent(removed, forKey: .removed)
        try values.encodeIfPresent(target, forKey: .target)
    }
}
struct ShortcutPreferences: Codable, Equatable {
    var format = "fugue-shortcuts-v2"
    var overrides: [ShortcutOverride] = []
    static let standard = Self()
    var isValid: Bool {
        guard ["fugue-shortcuts-v1", "fugue-shortcuts-v2"].contains(format), overrides.count <= 128,
            Set(overrides.map(\.action)).count == overrides.count
        else { return false }
        return overrides.allSatisfy { value in
            let removed = value.removed ?? []
            return !value.action.isEmpty && value.action.utf8.count <= 160 && value.alternates.count <= 15
                && (!value.sequence.isEmpty || value.alternates.isEmpty)
                && value.bindings.allSatisfy {
                    !$0.isEmpty && $0.count <= 4 && $0.allSatisfy(\.isValid) && $0[0].modifiers & 7 != 0
                } && removed.count <= 4096
                && removed.allSatisfy { !$0.isEmpty && $0.count <= 32 && $0.allSatisfy(\.isValid) }
                && (format == "fugue-shortcuts-v1"
                    ? value.removed == nil && value.target == nil
                        && value.bindings.flatMap { $0 }.allSatisfy { $0.unshifted == nil } : value.removed != nil)
                && (value.target.map { !$0.name.isEmpty && $0.name.utf8.count <= 512 } ?? true)
        }
    }
    var jsonObject: [String: Any] {
        guard let data = try? JSONEncoder().encode(self),
            let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        return value
    }
    static func load(_ defaults: UserDefaults) -> Self {
        guard let data = defaults.data(forKey: "shortcuts"), data.count <= 4 * 1024 * 1024,
            let value = try? JSONDecoder().decode(Self.self, from: data), value.isValid
        else { return standard }
        return value
    }
}
struct ShortcutAction: Identifiable {
    let id, title, category: String
}
struct CLIActionSummary: Codable, Equatable {
    let name: String
    let origin: String
    let title: String
    let category: String
    let description: String?
    let shortcut: String
    let hasSchema: Bool

    var jsonObject: [String: Any] {
        var result: [String: Any] = [
            "name": name,
            "origin": origin,
            "title": title,
            "category": category,
            "shortcut": shortcut,
            "has_schema": hasSchema
        ]
        if let description, !description.isEmpty { result["description"] = description }
        return result
    }
}
struct ShortcutConflict {
    let action: ShortcutAction
    let sequence: [ShortcutStroke]
    let isRecorded: Bool
    let originTitle: String
    init(action: ShortcutAction, sequence: [ShortcutStroke], isRecorded: Bool, originTitle: String? = nil) {
        self.action = action
        self.sequence = sequence
        self.isRecorded = isRecorded
        self.originTitle = originTitle ?? (isRecorded ? "Recorded here" : "Default")
    }
}

private final class ShortcutMenuEntry {
    weak var item: NSMenuItem?
    let action: ShortcutAction
    let originalKey: String
    let originalFlags: NSEvent.ModifierFlags
    static func isFunctionRowKey(_ key: String) -> Bool {
        key.unicodeScalars.count == 1
            && key.unicodeScalars.first.map {
                $0.value >= UInt32(NSF1FunctionKey) && $0.value <= UInt32(NSF35FunctionKey)
            } == true
    }
    static func hasUnsupportedFunctionModifier(key: String, flags: NSEvent.ModifierFlags) -> Bool {
        !key.isEmpty && flags.contains(.function) && !isFunctionRowKey(key)
    }
    static func hasSupportedDefaultShortcut(key: String, flags: NSEvent.ModifierFlags) -> Bool {
        guard !key.isEmpty, !hasUnsupportedFunctionModifier(key: key, flags: flags) else { return false }
        return ShortcutStroke.flags(flags) != 0 || isFunctionRowKey(key)
    }
    init(item: NSMenuItem, action: ShortcutAction) {
        self.item = item
        self.action = action
        originalKey = item.keyEquivalent
        originalFlags = item.keyEquivalentModifierMask
    }
    func matchesDefault(_ event: NSEvent) -> Bool {
        Self.hasSupportedDefaultShortcut(key: originalKey, flags: originalFlags)
            && !event.modifierFlags.contains(.function)
            && ShortcutStroke.normalized(originalKey)
                == ShortcutStroke.normalized(
                    event.charactersIgnoringModifiers ?? ShortcutStroke.specialKey(event.keyCode) ?? "")
            && ShortcutStroke.flags(originalFlags) == ShortcutStroke.flags(event.modifierFlags)
    }
}

/// One app menu and one scoped preference store. Menu labels, recording and
/// runtime use the same action identity; the original aliases remain available
/// when no override exists. The override array is newest first, defining ties.
final class ShortcutController: ObservableObject {
    static let didChange = Notification.Name("FugueShortcutsChanged")
    @Published private(set) var preferences: ShortcutPreferences
    @Published private(set) var actions: [ShortcutAction] = []
    @Published private(set) var revision: UInt64 = 0
    @Published private(set) var configurationLoading = false
    @Published private(set) var configurationError: String?
    @Published private(set) var configurationDiagnostics: [ConfigurationDiagnostic] = []
    @Published private(set) var activeModeNames: [String] = []
    @Published private(set) var pendingSequence: ShortcutPendingKeys?
    static let sequenceTimeout: Double = 3.0
    let configurationURL: URL?
    private let defaults: UserDefaults
    private var entries: [ShortcutMenuEntry] = []
    private var nativeActions: [ShortcutAction] = []
    private var menuItems: [String: NSMenuItem] = [:]
    private var references: [String: ShortcutInvocation] = [:]
    private var lower: [ResolvedShortcut] = []
    private var roots: [ResolvedShortcut] = []
    private var fileBindings: [ResolvedShortcut] = []
    private var managed: Set<String> = []
    private var file: LuaConfiguration?
    private let argumentDiagnostics = ActionArgumentDiagnostics()
    private var loadGeneration: UInt64 = 0
    private var defaultMenuDepth = 0
    private var prefix: [ShortcutInput] = []
    private var prefixWindow = 0
    private var prefixTime = 0.0
    private var prefixResponder: ObjectIdentifier?
    private var prefixMode: UUID?
    private struct Mode {
        let id = UUID()
        let name: String
        let once: Bool
    }
    private var modes: [Mode] = []
    private var observation: AnyCancellable?
    private var activityObservation: AnyCancellable?
    private var windowObservation: AnyCancellable?
    private var prefixExpiration: DispatchWorkItem?
    #if DEBUG
        private var lastPrefixCancellation: [String: Any] = [:]
    #endif
    var dispatch: ((NSMenuItem) -> Bool)?
    var isAvailable: (NSMenuItem) -> Bool = { $0.isEnabled }
    var forwardUnbound: ((NSEvent) -> Void)?
    /// Sends a `pane.send_key` key to the focused terminal.
    var sendKey: ((TerminalKeyBinding) -> Bool)?
    var isEditingText: () -> Bool = { false }
    var context: () -> [String: ConfigurationValue] = { ["origin": .string("key")] }
    init(menu: NSMenu, defaults: UserDefaults, configurationURL: URL? = nil) {
        self.defaults = defaults
        self.configurationURL = configurationURL
        preferences = ShortcutPreferences.load(defaults)
        func walk(_ menu: NSMenu, _ category: String) {
            for item in menu.items {
                if let child = item.submenu {
                    walk(child, child.title.isEmpty ? "App" : child.title)
                    continue
                }
                guard !item.isSeparatorItem, let selector = item.action,
                    !ShortcutMenuEntry.hasUnsupportedFunctionModifier(
                        key: item.keyEquivalent, flags: item.keyEquivalentModifierMask)
                else { continue }
                var name = NSStringFromSelector(selector).replacingOccurrences(of: ":", with: "")
                // Stable identities for actions whose selector differs from the persisted ID.
                if name == "toggleWorkspaceFullScreen" { name = "toggleFullScreen" }
                if name == "quitFugue" { name = "terminate" }
                var id = name
                if ["focusPaneDirection", "movePaneDirection", "chooseTab"].contains(name) { id += ".\(item.tag)" }
                if let value = item.representedObject as? String { id += "." + value }
                let group: String
                if [
                    "newWindow", "closeWindow", "openFolder", "toggleFullScreen", "performMiniaturize", "performZoom",
                    "arrangeInFront"
                ].contains(name) {
                    group = "Window"
                } else if ["settings", "palette", "activity", "hide", "terminate", "dismissNotice", "installUpdate", "relaunchUpdateWhenIdle", "closePane"]
                    .contains(name)
                {
                    group = "App"
                } else if category == "File"
                    || ["chooseTab", "nextTab", "previousTab", "moveTabLeft", "moveTabRight"].contains(name)
                {
                    group = "Tab"
                } else if category == "Pane" {
                    group = "Pane"
                } else if category == "Edit" {
                    group = "Terminal"
                } else {
                    group = "View"
                }
                let titles = [
                    "closePane": "Close", "palette": "Command Palette…", "splitColumns": "Split Pane Right",
                    "splitRight": "Split Pane Right", "splitRows": "Split Pane Down", "splitLeft": "Split Pane Left",
                    "splitUp": "Split Pane Up", "splitBestFit": "Split Pane Best Fit", "nextPane": "Focus Next Pane",
                    "previousPane": "Focus Previous Pane"
                ]
                var title = titles[name] ?? item.title
                if ["focusPaneDirection", "movePaneDirection"].contains(name),
                    PaneDirection.allCases.indices.contains(item.tag)
                {
                    title =
                        (name == "focusPaneDirection" ? "Focus Pane " : "Move Pane ")
                        + PaneDirection.allCases[item.tag].label
                }
                if let catalogTitle = ShortcutCatalog.title(for: id) { title = catalogTitle }
                let catalogGroup = ShortcutCatalog.sections.first { section in
                    section.items.contains { entry in
                        switch entry {
                        case .action(let candidate, _, _): return candidate == id
                        case .group(_, let variants): return variants.contains { $0.id == id }
                        default: return false
                        }
                    }
                }?.title
                let action = ShortcutAction(id: id, title: title, category: catalogGroup ?? group)
                entries.append(ShortcutMenuEntry(item: item, action: action))
                if name != "resizePaneFromShortcut", !actions.contains(where: { $0.id == id }) {
                    actions.append(action)
                }
            }
        }
        walk(menu, "App")
        nativeActions = actions
        if preferences.format == "fugue-shortcuts-v1" {
            preferences = ShortcutPreferences(
                overrides: preferences.overrides.map { old in
                    let native = defaultBindings(for: old.action)
                    let removed = native.filter { original in
                        !old.bindings.contains { ShortcutStroke.same(original, $0) }
                    }
                    let added = old.bindings.filter { binding in !native.contains { ShortcutStroke.same(binding, $0) } }
                    return ShortcutOverride(
                        action: old.action, sequence: added.first ?? [], alternates: Array(added.dropFirst()),
                        removed: removed, target: ShortcutFileReference.invocation(for: old.action))
                })
            if let data = try? JSONEncoder().encode(preferences) { defaults.set(data, forKey: "shortcuts") }
        }
        rebuild()
        activityObservation = NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification).sink
        { [weak self] _ in self?.cancelPrefix(reason: "app-resign-active") }
        windowObservation = NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification).sink {
            [weak self] notification in
            guard let self, let window = notification.object as? NSWindow, self.prefixWindow == window.windowNumber
            else { return }
            self.cancelPrefix(reason: "window-resign-key")
        }
        observation = NotificationCenter.default.publisher(for: Self.didChange, object: defaults).receive(
            on: RunLoop.main
        ).sink { [weak self] _ in
            guard let self else { return }
            let value = ShortcutPreferences.load(self.defaults)
            if value != self.preferences, value.format == ShortcutPreferences.standard.format {
                self.preferences = value
                self.rebuild()
            }
        }
    }
    static func defaultConfigurationURL(
        environment: [String: String] = ProcessInfo.processInfo.environment, home: URL? = nil
    ) -> URL {
        let resolvedHome = home ?? FugueStateDirectory.effectiveHomeDirectoryURL(environment: environment)
        if let path = environment["FUGUE_CONFIG"], !path.isEmpty {
            let expanded =
                path == "~"
                ? resolvedHome.path
                : path.hasPrefix("~/") ? resolvedHome.path + path.dropFirst() : (path as NSString).expandingTildeInPath
            return URL(fileURLWithPath: expanded).standardizedFileURL
        }
        let base =
            environment["XDG_CONFIG_HOME"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
            ?? resolvedHome.appendingPathComponent(".config")
        return configurationFile(in: base)
    }
    static func configurationFile(in base: URL) -> URL { base.appendingPathComponent("fugue/init.lua") }
    func reloadConfiguration(asynchronously: Bool = true) {
        guard let url = configurationURL else { return }
        loadGeneration &+= 1
        let generation = loadGeneration
        configurationLoading = true
        let load: () -> Result<LuaConfiguration?, Error> = {
            do {
                _ = try FileManager.default.attributesOfItem(atPath: url.path)
                return .success(try LuaConfiguration.load(at: url))
            } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
                return .success(nil)
            } catch { return .failure(error) }
        }
        let apply: (Result<LuaConfiguration?, Error>) -> Void = { [weak self] result in
            guard let self, self.loadGeneration == generation else { return }
            self.configurationLoading = false
            switch result {
            case .success(let value):
                self.file = value
                self.configurationError = nil
                self.rebuild()
            case .failure(let error): self.configurationError = String(describing: error)
            }
        }
        if asynchronously {
            DispatchQueue.global(qos: .userInitiated).async {
                let value = load()
                DispatchQueue.main.async { apply(value) }
            }
        } else {
            apply(load())
        }
    }
    private func nativeRoots() -> [ResolvedShortcut] {
        entries.filter { ShortcutMenuEntry.hasSupportedDefaultShortcut(key: $0.originalKey, flags: $0.originalFlags) }
            .map { entry in
                ResolvedShortcut(
                    actionID: entry.action.id, invocation: ShortcutFileReference.invocation(for: entry.action.id),
                    keys: [
                        ShortcutStroke(
                            key: ShortcutStroke.normalized(entry.originalKey), code: 0,
                            modifiers: ShortcutStroke.flags(entry.originalFlags))
                    ], mode: nil, origin: .native, source: "Default", callback: nil)
            }
    }
    var nativeActionIDs: [String] { nativeActions.map(\.id) }
    func defaultBindings(for id: String) -> [[ShortcutStroke]] {
        nativeRoots().filter { $0.actionID == id }.map(\.keys)
    }
    private func reference(for value: ShortcutOverride) -> ShortcutInvocation {
        value.target ?? ShortcutFileReference.invocation(for: value.action)
    }
    private func makeItem(_ reference: ShortcutInvocation) -> NSMenuItem? {
        guard let nativeID = ShortcutFileReference.nativeID(reference) else { return nil }
        if let item = entries.first(where: { $0.action.id == nativeID })?.item?.copy() as? NSMenuItem {
            if reference.name == "pane.resize" {
                item.representedObject = [
                    "direction": reference.fields["direction"]?.string ?? "right",
                    "amount": reference.fields["amount"]?.number ?? 5
                ]
            }
            return item
        }
        if nativeID.hasPrefix("chooseTab."), let tag = Int(nativeID.dropFirst(10)),
            let item = entries.first(where: { $0.action.id == "chooseTab.0" })?.item?.copy() as? NSMenuItem
        {
            item.tag = tag
            item.title = L(format: "Go to Tab %d", tag < 0 ? -1 : tag + 1)
            return item
        }
        return nil
    }
    @discardableResult private func register(_ raw: ShortcutInvocation, id explicit: String? = nil) -> String {
        let reference = raw.normalized
        let id = explicit ?? ShortcutFileReference.identity(reference)
        references[id] = reference
        if menuItems[id] == nil { menuItems[id] = makeItem(reference) }
        if !actions.contains(where: { $0.id == id }) {
            let nativeID = ShortcutFileReference.nativeID(reference)
            let definition = file?.document.actions.first { $0.name == reference.name }
            var title =
                definition?.title ?? nativeActions.first { $0.id == nativeID }?.title ?? menuItems[id]?.title
                ?? reference.name
            if reference.name == "client.key.forward" { title = "Send Key to Server" }
            if reference.name == "client.mode.enter" { title = "Enter Mode" }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            if let args = reference.args, let data = try? encoder.encode(args),
                let text = String(data: data, encoding: .utf8)
            {
                title += " (" + text + ")"
            }
            actions.append(
                ShortcutAction(
                    id: id, title: title,
                    category: definition?.category
                        ?? (reference.name == "client.key.forward"
                            ? "Pane" : reference.name.hasPrefix("client.mode.") ? "Keys" : "Actions")))
        }
        return id
    }
    private func rebuild() {
        cancelPrefix(reason: "rebuild")
        revision &+= 1
        actions = nativeActions
        references = [:]
        menuItems = [:]
        managed = []
        fileBindings = []
        for entry in entries {
            if menuItems[entry.action.id] == nil { menuItems[entry.action.id] = entry.item }
            references[entry.action.id] = ShortcutFileReference.invocation(for: entry.action.id)
        }
        var diagnostics = file?.document.diagnostics ?? []
        if let file {
            for definition in file.document.actions { register(ShortcutInvocation(name: definition.name, args: nil)) }
            for binding in file.document.bindings {
                guard let path = try? binding.path else { continue }
                let reference =
                    binding.callback != nil
                    ? ShortcutInvocation(name: "client.key.forward", args: nil)
                    : binding.action.map { ShortcutInvocation(name: $0, args: binding.args).normalized }
                let id = reference.map { register($0) }
                fileBindings.append(
                    ResolvedShortcut(
                        actionID: id, invocation: reference, keys: path.keys.map(\.shortcutStroke), mode: path.mode,
                        origin: .file, source: binding.source, callback: binding.callback))
                if path.mode == nil, let reference, let nativeID = ShortcutFileReference.nativeID(reference) {
                    managed.insert(nativeID)
                }
                if let reference, menuItems[id ?? ""] == nil, reference.name != "client.key.forward",
                    !reference.name.hasPrefix("client.mode."),
                    !file.document.actions.contains(where: { $0.name == reference.name })
                {
                    diagnostics.append(
                        ConfigurationDiagnostic(
                            severity: "warning", message: "Unknown action or unsupported arguments: " + reference.name,
                            source: binding.source))
                }
            }
        }
        for removal in file?.document.removals ?? [] {
            if let mode = removal.mode, removal.action == nil, !removal.key.isEmpty,
                let path = try? ConfigurationKeyPath.parse(removal.key)
            {
                fileBindings.append(
                    ResolvedShortcut(
                        actionID: nil, invocation: nil, keys: path.keys.map(\.shortcutStroke), mode: mode,
                        origin: .blocked, source: removal.source, callback: nil))
            }
        }
        let originals = nativeRoots()
        let defaults = originals.filter { candidate in
            !(file?.document.removals.contains { removal in
                guard removal.mode == nil, !removal.key.isEmpty,
                    removal.action == nil || removal.action == candidate.invocation?.name,
                    let path = try? ConfigurationKeyPath.parse(removal.key)
                else { return false }
                return ShortcutStroke.same(candidate.keys, path.keys.map(\.shortcutStroke))
            } ?? false)
        }
        for original in originals
        where !defaults.contains(where: {
            $0.actionID == original.actionID && ShortcutStroke.same($0.keys, original.keys)
        }) { if let id = original.actionID { managed.insert(id) } }
        lower = defaults + fileBindings.filter { $0.mode == nil }
        let retained = lower.filter { candidate in
            !preferences.overrides.contains { value in
                reference(for: value).name == candidate.invocation?.name
                    && (value.removed ?? []).contains { ShortcutStroke.same($0, candidate.keys) }
            }
        }
        var additions: [ResolvedShortcut] = []
        for value in preferences.overrides {
            let target = reference(for: value)
            register(target, id: value.action)
            if let nativeID = ShortcutFileReference.nativeID(target) { managed.insert(nativeID) }
            for keys in value.bindings {
                additions.append(
                    ResolvedShortcut(
                        actionID: value.action, invocation: target, keys: keys, mode: nil, origin: .recorded,
                        source: "Recorded here", callback: nil))
            }
        }
        roots = additions + retained.filter { $0.origin == .file }.reversed() + retained.filter { $0.origin == .native }
        diagnostics += argumentDiagnostics.warnings(
            actions: file?.document.actions ?? [], bindings: fileBindings + additions)
        configurationDiagnostics = diagnostics
        let names = Set(file?.document.modes.map(\.name) ?? [])
        modes.removeAll { !names.contains($0.name) }
        publishModes()
        applyMenu()
    }
    func bindings(for id: String) -> [[ShortcutStroke]] {
        var result: [[ShortcutStroke]] = []
        let visible = roots.filter { $0.actionID == id }
        for binding in visible.filter({ $0.origin == .native }) + visible.filter({ $0.origin == .file }).reversed()
            + visible.filter({ $0.origin == .recorded })
        {
            if !result.contains(where: { ShortcutStroke.same($0, binding.keys) }) { result.append(binding.keys) }
        }
        return result
    }
    func sequence(for id: String) -> [ShortcutStroke] { bindings(for: id).first ?? [] }
    func bindingWarnings(for id: String, keys: [ShortcutStroke], mode: String? = nil) -> [ConfigurationDiagnostic] {
        guard let action = references[id]?.name,
            let key = try? keys.map(ShortcutFileReference.luaKey).joined(separator: " ")
        else { return [] }
        return configurationDiagnostics.filter { $0.action == action && $0.key == key && $0.mode == mode }
    }
    func actionWarnings(for id: String) -> [ConfigurationDiagnostic] {
        guard let action = references[id]?.name else { return [] }
        return configurationDiagnostics.filter { $0.action == action && $0.key == nil }
    }
    func isCustomized(_ id: String) -> Bool { preferences.overrides.contains { $0.action == id } }
    func canRecord(_ id: String) -> Bool {
        guard actions.contains(where: { $0.id == id }), let reference = references[id], !reference.name.isEmpty,
            reference.name.utf8.count <= 512
        else { return false }
        // An action declaring arguments has no argument editor in Settings.
        // A configured invocation already carries the user's arguments.
        return reference.args != nil || file?.document.actions.first(where: { $0.name == reference.name })?.args == nil
    }
    private func delta(_ id: String, in value: ShortcutPreferences) -> ShortcutOverride {
        value.overrides.first { $0.action == id }
            ?? ShortcutOverride(
                action: id, sequence: [], removed: [],
                target: references[id] ?? ShortcutFileReference.invocation(for: id))
    }
    private func replacing(
        _ id: String, added: [[ShortcutStroke]], removed: [[ShortcutStroke]], in value: inout ShortcutPreferences,
        newest: Bool = true
    ) {
        let index = value.overrides.firstIndex { $0.action == id } ?? value.overrides.count
        value.overrides.removeAll { $0.action == id }
        let next = ShortcutOverride(
            action: id, sequence: added.first ?? [], alternates: Array(added.dropFirst()), removed: removed,
            target: references[id] ?? ShortcutFileReference.invocation(for: id))
        if !added.isEmpty || !removed.isEmpty {
            value.overrides.insert(next, at: newest ? 0 : min(index, value.overrides.count))
        }
    }
    private func appendUnique(_ sequence: [ShortcutStroke], to values: inout [[ShortcutStroke]]) {
        if !values.contains(where: { ShortcutStroke.same($0, sequence) }) { values.append(sequence) }
    }
    func set(_ sequence: [ShortcutStroke]?, for id: String) {
        setBindings(sequence.map { $0.isEmpty ? [] : [$0] }, for: id)
    }
    func setBindings(_ bindings: [[ShortcutStroke]]?, for id: String) {
        guard canRecord(id) else { return }
        var value = preferences
        guard let bindings else {
            value.overrides.removeAll { $0.action == id }
            store(value)
            return
        }
        var removed = delta(id, in: value).removed ?? []
        for binding in lower
        where binding.actionID == id && !bindings.contains(where: { ShortcutStroke.same($0, binding.keys) }) {
            appendUnique(binding.keys, to: &removed)
        }
        replacing(id, added: bindings, removed: removed, in: &value)
        store(value)
    }
    func recordBinding(
        for id: String, replacing old: [ShortcutStroke]?, with stroke: ShortcutStroke,
        taking sources: [ShortcutConflict] = []
    ) {
        guard canRecord(id) else { return }
        var value = preferences
        for source in sources {
            let previous = delta(source.action.id, in: value)
            var removed = previous.removed ?? []
            appendUnique(source.sequence, to: &removed)
            replacing(
                source.action.id, added: previous.bindings.filter { !ShortcutStroke.same($0, source.sequence) },
                removed: removed, in: &value, newest: false)
        }
        let previous = delta(id, in: value)
        var added = previous.bindings
        var removed = previous.removed ?? []
        if let old {
            added.removeAll { ShortcutStroke.same($0, old) }
            if lower.contains(where: { $0.actionID == id && ShortcutStroke.same($0.keys, old) }) {
                appendUnique(old, to: &removed)
            }
        }
        appendUnique([stroke], to: &added)
        replacing(id, added: added, removed: removed, in: &value)
        store(value)
    }
    func removeBinding(_ sequence: [ShortcutStroke], for id: String) {
        var value = preferences
        let previous = delta(id, in: value)
        var removed = previous.removed ?? []
        if lower.contains(where: { $0.actionID == id && ShortcutStroke.same($0.keys, sequence) }) {
            appendUnique(sequence, to: &removed)
        }
        replacing(
            id, added: previous.bindings.filter { !ShortcutStroke.same($0, sequence) }, removed: removed, in: &value)
        store(value)
    }
    func resetAll() { store(.standard) }
    private func store(_ value: ShortcutPreferences) {
        guard value.isValid, let data = try? JSONEncoder().encode(value), data.count <= 4 * 1024 * 1024 else {
            configurationError = "Could not save recorded shortcuts: the local configuration limits were exceeded."
            return
        }
        preferences = value
        defaults.set(data, forKey: "shortcuts")
        rebuild()
        NotificationCenter.default.post(name: Self.didChange, object: defaults)
    }
    func search(_ query: String) -> [ShortcutAction] {
        let search = ShortcutSearch(query)
        guard search.matchesScope(nil) else { return [] }
        if search.isEmpty { return actions }
        let result = actions.filter { action in
            search.matchesText(searchableText(action)) || bindings(for: action.id).contains { search.matchesKeys($0) }
        }
        guard search.isKeyQuery else { return result }
        // The same ordered resolver determines both the search winner and the
        // action that an actual key performs (including later file declarations).
        let priority = roots.filter { search.matchesKeys($0.keys) }.compactMap(\.actionID)
        return result.enumerated().sorted { left, right in
            let l = priority.firstIndex(of: left.element.id) ?? Int.max
            let r = priority.firstIndex(of: right.element.id) ?? Int.max
            return l == r ? left.offset < right.offset : l < r
        }.map(\.element)
    }
    private func searchableText(_ action: ShortcutAction) -> String {
        let reference = references[action.id]
        let definition = file?.document.actions.first { $0.name == reference?.name }
        let keywords =
            reference?.name == "client.key.forward" ? "send key forward server script lua binding function" : ""
        return [
            action.title, action.category, reference?.name ?? "", definition?.description ?? "",
            definition?.keywords ?? "", keywords
        ].joined(separator: " ")
    }
    func modeSections(matching query: String) -> [ShortcutModeSection] {
        let search = ShortcutSearch(query)
        return (file?.document.modes ?? []).compactMap { mode in
            guard search.matchesScope(mode.name) else { return nil }
            let bindings = modeBindings(mode.name)
            let matchAll = search.isEmpty || (search.scope == nil && search.matchesText(mode.name))
            let rows = bindings.enumerated().compactMap { index, binding -> ShortcutModeRow? in
                guard binding.origin != .blocked else { return nil }
                let action = actions.first { $0.id == binding.actionID }
                guard
                    matchAll || search.matchesKeys(binding.keys)
                        || action.map({ search.matchesText(searchableText($0)) }) == true
                else { return nil }
                let warnings =
                    binding.actionID.map { bindingWarnings(for: $0, keys: binding.keys, mode: mode.name) } ?? []
                return ShortcutModeRow(
                    id: mode.name + ".\(index)", title: action?.title ?? binding.invocation?.name ?? "Lua Function",
                    keys: binding.keys, source: binding.source, warnings: warnings)
            }
            let blocked = bindings.filter { $0.origin == .blocked && (matchAll || search.matchesKeys($0.keys)) }.map(
                \.keys)
            guard matchAll || !rows.isEmpty || !blocked.isEmpty else { return nil }
            return ShortcutModeSection(name: mode.name, exclusive: mode.exclusive, rows: rows, blocked: blocked)
        }
    }
    func paletteActions(matching query: String) -> [ShortcutPaletteAction] {
        let search = ShortcutSearch(query)
        guard search.matchesScope(nil) else { return [] }
        return (file?.document.actions ?? []).compactMap { definition in
            // The palette has no argument form. Actions with a schema remain
            // bindable through their configured argument-bearing invocations.
            guard definition.args == nil else { return nil }
            let id = ShortcutFileReference.identity(.init(name: definition.name, args: nil))
            guard let action = actions.first(where: { $0.id == id }),
                search.isEmpty || search.matchesText(searchableText(action))
                    || bindings(for: id).contains(where: { search.matchesKeys($0) })
            else { return nil }
            return ShortcutPaletteAction(
                id: id, title: definition.title, description: definition.description,
                shortcut: sequence(for: id).map(\.label).joined(separator: " "), revision: revision)
        }
    }
    @discardableResult func performPaletteAction(_ id: String, revision expected: UInt64) -> Bool {
        guard expected == revision, let reference = references[id], reference.args == nil,
            file?.document.actions.contains(where: { $0.name == reference.name && $0.args == nil }) == true
        else { return false }
        let binding = ResolvedShortcut(
            actionID: id, invocation: reference, keys: [], mode: nil, origin: .file, source: "Command Palette",
            callback: nil)
        guard available(binding) else { return false }
        cancelPrefix()
        return perform(binding, path: [], origin: "palette")
    }
    func cliActions() -> [CLIActionSummary] {
        var byName: [String: CLIActionSummary] = [:]
        for action in nativeActions {
            let invocation = ShortcutFileReference.invocation(for: action.id)
            guard invocation.args == nil,
                !invocation.name.hasPrefix(ShortcutFileReference.actionNamespace + "chooseTab.")
            else { continue }
            if byName[invocation.name] == nil {
                byName[invocation.name] = CLIActionSummary(
                    name: invocation.name,
                    origin: "builtin",
                    title: action.title,
                    category: action.category,
                    description: nil,
                    shortcut: sequence(for: action.id).map(\.label).joined(separator: " "),
                    hasSchema: false
                )
            }
        }
        let parameterized: [(String, String, String)] = [
            ("pane.split", "Split Pane", "Pane"),
            ("pane.focus", "Focus Pane", "Pane"),
            ("pane.move", "Move Pane", "Pane"),
            ("pane.resize", "Resize Pane", "Pane"),
            ("client.tab.goto", "Go to Tab", "Tab"),
            ("client.tab.move", "Move Tab", "Tab"),
            ("client.appearance.switch_mode", "Switch Color Scheme", "View")
        ]
        for (name, title, category) in parameterized where byName[name] == nil {
            byName[name] = CLIActionSummary(
                name: name, origin: "builtin", title: title, category: category, description: nil, shortcut: "",
                hasSchema: true)
        }
        for definition in file?.document.actions ?? [] {
            let id = ShortcutFileReference.identity(.init(name: definition.name, args: nil))
            byName[definition.name] = CLIActionSummary(
                name: definition.name,
                origin: "lua",
                title: definition.title,
                category: definition.category,
                description: definition.description,
                shortcut: sequence(for: id).map(\.label).joined(separator: " "),
                hasSchema: definition.args != nil
            )
        }
        return byName.values.sorted { $0.name < $1.name }
    }
    func invokeCLIAction(
        name: String, arguments: [String: ConfigurationValue], blockID: String?, sessionID: String? = nil
    ) throws -> [String: Any] {
        if let file, let definition = file.document.actions.first(where: { $0.name == name }) {
            try argumentDiagnostics.validateCLIArguments(action: definition, arguments: .object(arguments))
            var invocationContext = context()
            invocationContext["origin"] = .string("cli")
            if let blockID {
                invocationContext["block_id"] = .string(blockID.hasPrefix("block:") ? blockID : "block:" + blockID)
            }
            if let sessionID {
                invocationContext["session_id"] = .string(
                    sessionID.hasPrefix("session:") ? sessionID : "session:" + sessionID)
            }
            let callResult: ConfigurationCallResult
            do {
                callResult = try file.call(
                    callback: definition.callback, context: invocationContext, arguments: arguments, event: [:],
                    isAction: true)
            } catch {
                let message = String(describing: error)
                configurationError = message
                throw LocalControlFailure(message)
            }
            if callResult.updated != nil { rebuild() }
            if let error = callResult.error {
                configurationError = error
                throw LocalControlFailure(error)
            }
            for queued in callResult.queued {
                let reference = ShortcutInvocation(name: queued.action, args: queued.args)
                let id = register(reference)
                let candidate = ResolvedShortcut(
                    actionID: id, invocation: reference, keys: [], mode: nil, origin: .file, source: definition.source,
                    callback: nil)
                if available(candidate) {
                    _ = perform(candidate, path: [], origin: "cli")
                } else {
                    let message = "Action unavailable: " + queued.action
                    configurationError = message
                    throw LocalControlFailure(message)
                }
            }
            return [
                "action": name,
                "origin": "lua",
                "handled": callResult.handled,
                "result": (callResult.result ?? .null).jsonObjectValue
            ]
        }
        let invocation = ShortcutInvocation(name: name, args: arguments.isEmpty ? nil : .object(arguments)).normalized
        let isKnownMode = ["client.mode.enter", "client.mode.exit", "client.mode.exit_all", "pane.send_key"].contains(
            invocation.name)
        guard isKnownMode || ShortcutFileReference.nativeID(invocation) != nil else {
            throw LocalControlFailure("Unknown action or unsupported arguments: " + name)
        }
        let id = ShortcutFileReference.identity(invocation)
        let candidate = ResolvedShortcut(
            actionID: id, invocation: invocation, keys: [], mode: nil, origin: .file, source: "CLI", callback: nil)
        guard available(candidate) else {
            throw LocalControlFailure("Action is currently unavailable: " + name)
        }
        cancelPrefix()
        guard perform(candidate, path: [], origin: "cli") else {
            throw LocalControlFailure("Action did not complete: " + name)
        }
        return [
            "action": name,
            "origin": "builtin",
            "handled": true,
            "result": NSNull()
        ]
    }
    func conflicts(for keys: [ShortcutStroke], excluding id: String) -> [ShortcutConflict] {
        actions.filter { $0.id != id }.flatMap { action in
            bindings(for: action.id).compactMap { other in
                zip(keys, other).allSatisfy { $0.0.matches($0.1) }
                    ? roots.first(where: { $0.actionID == action.id && ShortcutStroke.same($0.keys, other) }).map {
                        binding in
                        ShortcutConflict(
                            action: action, sequence: other, isRecorded: binding.origin == .recorded,
                            originTitle: binding.origin == .file
                                ? "Configuration file" : binding.origin == .recorded ? "Recorded here" : "Default")
                    } : nil
            }
        }
    }
    func resetExplanation(for id: String) -> String {
        guard let action = actions.first(where: { $0.id == id }) else { return "" }
        let current = bindings(for: id)
        let baseline = lower.filter { $0.actionID == id }.map(\.keys)
        func label(_ value: [ShortcutStroke]) -> String { value.map(\.label).joined(separator: "  ") }
        let restored = baseline.filter { original in !current.contains { ShortcutStroke.same(original, $0) } }
        var text = "Remove the shortcuts recorded here for \(action.title)."
        if !restored.isEmpty {
            text +=
                " Bring back \(restored.map(label).joined(separator:", ")), which \(restored.count==1 ? "was":"were") taken away from \(action.title)."
        }
        for other in actions where other.id != id && isCustomized(other.id) {
            let remaining = bindings(for: other.id)
            let removed = lower.filter { $0.actionID == other.id }.map(\.keys).filter { original in
                current.contains { ShortcutStroke.same(original, $0) }
                    && !remaining.contains { ShortcutStroke.same(original, $0) }
            }
            if !removed.isEmpty {
                text +=
                    " \(removed.map(label).joined(separator:", ")) \(removed.count==1 ? "stays":"stay") taken from \(other.title) until you reset that too."
            }
        }
        return text
    }
    var guiChangeCount: Int {
        var removed: Set<String> = []
        var added = 0
        for value in preferences.overrides {
            added += value.bindings.count
            for keys in value.removed ?? [] {
                let identity =
                    reference(for: value).name + "/"
                    + keys.map { "\($0.modifiers):\($0.logicalKey):\($0.key.hasPrefix("code:") ? String($0.code):"")" }
                    .joined(separator: ">")
                removed.insert(identity)
            }
        }
        return added + removed.count
    }
    var configurationObservation: [String: Any] {
        let pending: [String: Any] =
            pendingSequence.map {
                [
                    "id": $0.id.uuidString, "window": $0.window, "prefix": $0.prefix.map(\.label),
                    "mode": $0.mode ?? "",
                    "choices": $0.choices.map {
                        ["key": $0.key.label, "title": $0.title, "continues": $0.continues] as [String: Any]
                    }
                ]
            } ?? [:]
        var result: [String: Any] = [
            "path": configurationURL?.path ?? "", "loading": configurationLoading, "loaded": file != nil,
            "error": configurationError ?? "", "revision": revision, "modes": activeModeNames, "pending": pending,
            "diagnostics": configurationDiagnostics.map(\.jsonObject)
        ]
        #if DEBUG
            result["lastPrefixCancellation"] = lastPrefixCancellation
            let observedID =
                pendingSequence?.id ?? (lastPrefixCancellation["id"] as? String).flatMap(UUID.init(uuidString:))
            result["hintPresentation"] = ShortcutHintPresentationObservation.snapshot(observedID)
        #endif
        return result
    }
    func copyConfigurationPath() {
        guard let path = configurationURL?.path else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
    }
    func exportLua() throws -> String {
        var lines = [
            "-- Shortcuts recorded in Fugue, written as Lua configuration.",
            "-- Paste into your init.lua, reload it, then reset the recorded shortcuts here.", ""
        ]
        var seen: Set<String> = []
        for value in preferences.overrides.reversed() {
            let target = reference(for: value)
            for sequence in value.removed ?? [] {
                let key = try sequence.map(ShortcutFileReference.luaKey).joined(separator: ">")
                let quoted = ConfigurationValue.quoted(key)
                let line = "fugue.unbind(" + quoted + ", " + ConfigurationValue.quoted(target.name) + ")"
                if seen.insert(line).inserted {
                    // In an init.lua, callbacks are declarations in this same
                    // layer. Remove their inspected identities without clearing
                    // unrelated named bindings or native defaults on the key.
                    if target.name == "client.key.forward" {
                        lines.append(
                            "for _, binding in ipairs(fugue.bindings{key=" + quoted
                                + "}) do if binding.fn then fugue.unbind(binding) end end")
                    }
                    lines.append(line)
                }
            }
        }
        lines.append("")
        for value in preferences.overrides.reversed() {
            let target = reference(for: value)
            for sequence in value.bindings {
                let key = try sequence.map(ShortcutFileReference.luaKey).joined(separator: ">")
                lines.append(
                    "fugue.bind(" + ConfigurationValue.quoted(key) + ", " + ConfigurationValue.quoted(target.name)
                        + (target.args.map { ", " + $0.luaExpression } ?? "") + ")")
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }
    func copyLua() {
        do {
            let text = try exportLua()
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        } catch { configurationError = String(describing: error) }
    }
    private func applyMenu() {
        for entry in entries {
            guard let item = entry.item else { continue }
            if managed.contains(entry.action.id) {
                let first = entries.first { $0.action.id == entry.action.id }
                let binding = roots.first { candidate in
                    candidate.keys.count == 1
                        && candidate.invocation.flatMap(ShortcutFileReference.nativeID) == entry.action.id
                        && !candidate.keys[0].key.hasPrefix("code:")
                }
                if defaultMenuDepth == 0, first === entry, let key = binding?.keys.first {
                    item.keyEquivalent = key.logicalKey
                    item.keyEquivalentModifierMask = key.nativeFlags
                } else {
                    item.keyEquivalent = ""
                    item.keyEquivalentModifierMask = []
                }
            } else {
                item.keyEquivalent = entry.originalKey
                item.keyEquivalentModifierMask = entry.originalFlags
            }
        }
    }
    func beginDefaultMenuFallback() {
        defaultMenuDepth += 1
        for entry in entries where managed.contains(entry.action.id) { entry.item?.keyEquivalent = "" }
    }
    func endDefaultMenuFallback() {
        defaultMenuDepth = max(0, defaultMenuDepth - 1)
        if defaultMenuDepth == 0 { applyMenu() }
    }
    func bypassesDefaultNavigation(_ event: NSEvent) -> Bool {
        entries.contains { $0.matchesDefault(event) && managed.contains($0.action.id) }
    }
    func cancelPrefix(reason: String = "explicit") {
        #if DEBUG
            if let pendingSequence {
                lastPrefixCancellation = [
                    "id": pendingSequence.id.uuidString, "reason": reason,
                    "uptime": ProcessInfo.processInfo.systemUptime
                ]
            }
        #endif
        prefixExpiration?.cancel()
        prefixExpiration = nil
        prefix = []
        prefixWindow = 0
        prefixTime = 0
        prefixResponder = nil
        prefixMode = nil
        if pendingSequence != nil { pendingSequence = nil }
    }
    func responderWillChange(in window: Int, to responder: AnyObject?) {
        guard prefixWindow == window, prefixResponder != responder.map({ ObjectIdentifier($0) }) else { return }
        cancelPrefix(reason: "responder-change-to-" + (responder.map { String(describing: type(of: $0)) } ?? "nil"))
    }
    private func hintChoices(_ candidates: [ResolvedShortcut], path: [ShortcutInput]) -> [ShortcutHintChoice] {
        var seen: [ShortcutStroke] = []
        var result: [ShortcutHintChoice] = []
        for candidate in candidates
        where candidate.origin != .blocked && candidate.keys.count > path.count && matches(candidate.keys, path)
            && available(candidate)
        {
            let key = candidate.keys[path.count]
            guard !seen.contains(where: { $0.matches(key) }) else { continue }
            seen.append(key)
            let action = actions.first { $0.id == candidate.actionID }
            result.append(
                ShortcutHintChoice(
                    id: String(result.count), key: key,
                    title: action?.title ?? (candidate.origin == .blocked ? "Blocked" : "Lua Function"),
                    category: action?.category ?? "Actions", continues: candidate.keys.count > path.count + 1))
        }
        return result.sorted { $0.key.label.localizedStandardCompare($1.key.label) == .orderedAscending }
    }
    func pendingKeys(in window: Int, showHints: Bool) -> ShortcutPendingKeys? {
        guard showHints else { return nil }
        if let pendingSequence { return pendingSequence.window == window ? pendingSequence : nil }
        guard let mode = modes.last, !isEditingText() else { return nil }
        return ShortcutPendingKeys(
            id: mode.id, window: window, prefix: [], mode: mode.name,
            choices: hintChoices(modeBindings(mode.name), path: []))
    }
    private func waitForNextKey(
        _ candidates: [ResolvedShortcut], path: [ShortcutInput], mode: UUID?, window: Int, responder: ObjectIdentifier?,
        now: Double
    ) {
        prefixExpiration?.cancel()
        prefix = path
        prefixMode = mode
        prefixWindow = window
        prefixResponder = responder
        prefixTime = now
        let id = UUID()
        let name = mode.flatMap { id in modes.first { $0.id == id }?.name }
        let spelling =
            candidates.first { matches($0.keys, path) && available($0) }.map { Array($0.keys.prefix(path.count)) }
            ?? path.compactMap { ShortcutStroke.capture($0.event) }
        pendingSequence = ShortcutPendingKeys(
            id: id, window: window, prefix: spelling, mode: name, choices: hintChoices(candidates, path: path))
        let expiration = DispatchWorkItem { [weak self] in
            guard self?.pendingSequence?.id == id else { return }
            self?.cancelPrefix(reason: "timeout")
        }
        prefixExpiration = expiration
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.sequenceTimeout, execute: expiration)
    }
    private func publishModes() { activeModeNames = modes.map(\.name) }
    private func available(_ binding: ResolvedShortcut) -> Bool {
        if binding.origin == .blocked { return true }
        if binding.callback != nil { return file != nil }
        guard let target = binding.invocation, target.args == nil || target.args?.fields != nil else { return false }
        if target.name == "client.key.forward" {
            return target.fields.isEmpty && !binding.keys.isEmpty && forwardUnbound != nil
        }
        if target.name == "client.mode.enter" {
            guard Set(target.fields.keys).isSubset(of: ["name", "once"]),
                target.fields["once"] == nil || target.fields["once"]?.boolean != nil
            else { return false }
            return target.fields["name"]?.string.map { name in file?.document.modes.contains { $0.name == name } == true
            } ?? false
        }
        if target.name == "client.mode.exit" || target.name == "client.mode.exit_all" {
            return target.fields.isEmpty && !modes.isEmpty
        }
        if target.name == "pane.send_key" {
            guard Set(target.fields.keys) == ["key"], let key = target.fields["key"]?.string,
                TerminalKeyBinding.parse(key) != nil
            else { return false }
            return sendKey != nil
        }
        if file?.document.actions.contains(where: { $0.name == target.name }) == true {
            return target.args == nil || target.args?.fields != nil
        }
        guard dispatch != nil, let item = binding.actionID.flatMap({ menuItems[$0] }) ?? makeItem(target) else {
            return false
        }
        return isAvailable(item)
    }
    private func perform(_ binding: ResolvedShortcut, path: [ShortcutInput], origin: String = "key") -> Bool {
        if binding.origin == .blocked { return true }
        if binding.callback != nil { return call(binding, path: path, isAction: false, origin: origin) }
        guard let target = binding.invocation else {
            return call(binding, path: path, isAction: false, origin: origin)
        }
        switch target.name {
        case "client.key.forward":
            guard let last = path.last else { return false }
            for function in fileBindings.reversed()
            where function.callback != nil && function.mode == nil && function.keys.count == path.count
                && matches(function.keys, path)
            {
                if call(function, path: path, isAction: false, origin: origin) { return true }
            }
            forwardUnbound?(last.event)
            return true
        case "client.mode.enter":
            guard let name = target.fields["name"]?.string else { return false }
            modes.append(Mode(name: name, once: target.fields["once"]?.boolean ?? false))
            publishModes()
            return true
        case "client.mode.exit":
            if !modes.isEmpty {
                modes.removeLast()
                publishModes()
            }
            return true
        case "client.mode.exit_all":
            modes = []
            publishModes()
            return true
        case "pane.send_key":
            guard let key = target.fields["key"]?.string, let binding = TerminalKeyBinding.parse(key) else {
                return false
            }
            return sendKey?(binding) ?? false
        default: break
        }
        if file?.document.actions.contains(where: { $0.name == target.name }) == true {
            return call(binding, path: path, isAction: true, origin: origin)
        }
        guard let item = binding.actionID.flatMap({ menuItems[$0] }) ?? makeItem(target), isAvailable(item) else {
            return false
        }
        return dispatch?(item) == true
    }
    private func call(_ binding: ResolvedShortcut, path: [ShortcutInput], isAction: Bool, origin: String) -> Bool {
        guard let file else { return false }
        let definition = binding.invocation.flatMap { reference in
            file.document.actions.first { $0.name == reference.name }
        }
        guard let callback = binding.callback ?? definition?.callback else { return false }
        do {
            let keys = try binding.keys.map(ShortcutFileReference.luaKey)
            let event: [String: ConfigurationValue] = [
                "keybinding": .string(keys.last ?? ""), "prefix": .array(keys.dropLast().map { .string($0) })
            ]
            var invocationContext = context()
            invocationContext["origin"] = .string(origin)
            let result = try file.call(
                callback: callback, context: invocationContext, arguments: binding.invocation?.fields ?? [:],
                event: event, isAction: isAction)
            if result.updated != nil { rebuild() }
            if let error = result.error { configurationError = error }
            for queued in result.queued {
                let reference = ShortcutInvocation(name: queued.action, args: queued.args)
                let id = register(reference)
                let candidate = ResolvedShortcut(
                    actionID: id, invocation: reference, keys: [], mode: nil, origin: .file, source: binding.source,
                    callback: nil)
                if available(candidate) {
                    _ = perform(candidate, path: [], origin: origin)
                } else {
                    configurationError = "Action unavailable: " + queued.action
                }
            }
            return result.handled
        } catch {
            configurationError = String(describing: error)
            return true
        }
    }
    private func matches(_ keys: [ShortcutStroke], _ path: [ShortcutInput]) -> Bool {
        keys.count >= path.count && zip(keys, path).allSatisfy { $0.1.matches($0.0) }
    }
    private func repeats(_ binding: ResolvedShortcut) -> Bool {
        if binding.callback != nil { return true }
        guard let name = binding.invocation?.name else { return false }
        if let action = file?.document.actions.first(where: { $0.name == name }) { return action.repeats }
        return Set([
            "client.key.forward", "client.tab.next", "client.tab.previous", "client.tab.move",
            "client.tab.move.backward", "client.tab.move.forward", "pane.focus", "pane.focus.left", "pane.focus.right",
            "pane.focus.up", "pane.focus.down", "pane.focus_next", "pane.focus_previous", "pane.move", "pane.move.left",
            "pane.move.right", "pane.move.up", "pane.move.down", "pane.resize", "pane.send_key", "client.find.next",
            "client.find.previous", "client.font.increase", "client.font.decrease"
        ]).contains(name)
    }
    private func tier(
        _ candidates: [ResolvedShortcut], path: [ShortcutInput], mode: UUID?, window: Int, responder: ObjectIdentifier?,
        now: Double
    ) -> Bool? {
        var functionsOnly = false
        for binding in candidates where matches(binding.keys, path) {
            if functionsOnly && binding.callback == nil { continue }
            guard available(binding) else { continue }
            if path.last?.event.isARepeat == true && (binding.keys.count > path.count || !repeats(binding)) {
                return true
            }
            if binding.keys.count > path.count {
                waitForNextKey(candidates, path: path, mode: mode, window: window, responder: responder, now: now)
                return true
            }
            cancelPrefix(reason: "resolved")
            if binding.origin == .native, let id = binding.actionID, !managed.contains(id) { return false }
            if binding.callback != nil { functionsOnly = true }
            if perform(binding, path: path) {
                if binding.origin != .blocked, let mode, let current = modes.first(where: { $0.id == mode }),
                    current.once
                {
                    modes.removeAll { $0.id == mode }
                    publishModes()
                }
                return true
            }
        }
        if functionsOnly {
            if let event = path.last { forwardUnbound?(event.event) }
            return true
        }
        return nil
    }
    private func modeBindings(_ name: String) -> [ResolvedShortcut] {
        let group = fileBindings.filter { $0.mode == name }
        return Array(group.filter { $0.origin == .file }.reversed()) + group.filter { $0.origin == .blocked }
    }
    func handle(_ event: NSEvent, window: Int, responder: AnyObject? = nil) -> Bool {
        guard event.type == .keyDown else { return false }
        if modes.isEmpty, managed.isEmpty, !roots.contains(where: { $0.origin != .native }) { return false }
        let input = ShortcutInput(event)
        let now = ProcessInfo.processInfo.systemUptime
        let responderID = responder.map { ObjectIdentifier($0) }
        if prefixWindow != window || prefixResponder != responderID || now - prefixTime > Self.sequenceTimeout {
            cancelPrefix(reason: "event-context-or-timeout")
        }
        let bareEscape = event.keyCode == 53 && ShortcutStroke.flags(event.modifierFlags) == 0
        let editing = isEditingText()
        let root = roots.filter { !editing || $0.origin != .file || ($0.keys.first?.modifiers ?? 0) & 7 != 0 }
        if !prefix.isEmpty {
            if event.isARepeat { return true }
            if bareEscape {
                cancelPrefix()
                return true
            }
            let candidates =
                prefixMode.flatMap { id in modes.first { $0.id == id }.map { current in modeBindings(current.name) } }
                ?? root
            if let result = tier(
                candidates, path: prefix + [input], mode: prefixMode, window: window, responder: responderID, now: now)
            {
                return result
            }
            cancelPrefix()
        }
        if !editing {
            for mode in modes.reversed() {
                let bindings = modeBindings(mode.name)
                if let result = tier(
                    bindings, path: [input], mode: mode.id, window: window, responder: responderID, now: now)
                {
                    return result
                }
                if bareEscape {
                    modes.removeAll { $0.id == mode.id }
                    publishModes()
                    return true
                }
                if file?.document.modes.first(where: { $0.name == mode.name })?.exclusive == true { return true }
            }
        }
        if let result = tier(root, path: [input], mode: nil, window: window, responder: responderID, now: now) {
            return result
        }
        if entries.contains(where: { $0.matchesDefault(event) && managed.contains($0.action.id) }) {
            forwardUnbound?(event)
            return true
        }
        return false
    }
}

/// A recording is scoped to the row and the preference snapshot it started with.
/// Capturing one chord commits synchronously, before another queued key can arrive.
final class ShortcutRecordingSession: ObservableObject {
    struct Target: Identifiable {
        let id = UUID()
        let action: String
        let index: Int?
        let bindings: [[ShortcutStroke]]
        let preferences: ShortcutPreferences
        let revision: UInt64
    }
    struct Conflict: Identifiable {
        let id = UUID()
        let target: Target
        let proposed: [[ShortcutStroke]]
        let sources: [ShortcutConflict]
        let stroke: ShortcutStroke
    }
    @Published private(set) var target: Target?
    @Published private(set) var conflict: Conflict?
    @Published private(set) var message: String?
    func begin(action: String, index: Int?, controller: ShortcutController) {
        cancel()
        target = Target(
            action: action, index: index, bindings: controller.bindings(for: action),
            preferences: controller.preferences, revision: controller.revision)
    }
    func cancelCapture() {
        target = nil
        message = nil
    }
    func cancel() {
        cancelCapture()
        conflict = nil
    }
    func dismissConflict(_ id: UUID) { if conflict?.id == id { cancel() } }
    func receive(_ event: NSEvent, controller: ShortcutController, isValid: Bool) {
        guard let target else { return }
        guard isValid, target.preferences == controller.preferences, target.revision == controller.revision else {
            cancel()
            return
        }
        guard !event.isARepeat else { return }
        if event.keyCode == 53, ShortcutStroke.flags(event.modifierFlags) == 0 {
            cancel()
            return
        }
        guard let stroke = ShortcutStroke.capture(event) else { return }
        do { _ = try ShortcutFileReference.luaKey(stroke) } catch {
            message = "That key can't be written as a shortcut."
            return
        }
        guard stroke.modifiers & 7 != 0 else {
            message = "Use Command, Control or Option with a key."
            return
        }
        var bindings = target.bindings
        if let index = target.index {
            guard bindings.indices.contains(index) else {
                cancel()
                return
            }
            bindings[index] = [stroke]
        } else {
            bindings.append([stroke])
        }
        let sources = controller.conflicts(for: [stroke], excluding: target.action)
        cancelCapture()
        if !sources.isEmpty {
            conflict = Conflict(target: target, proposed: bindings, sources: sources, stroke: stroke)
        } else {
            controller.recordBinding(
                for: target.action, replacing: target.index.map { target.bindings[$0] }, with: stroke)
        }
    }
    func confirm(_ proposal: Conflict, controller: ShortcutController, isValid: Bool) {
        guard conflict?.id == proposal.id else { return }
        cancel()
        guard isValid, proposal.target.preferences == controller.preferences,
            proposal.target.revision == controller.revision
        else { return }
        controller.recordBinding(
            for: proposal.target.action, replacing: proposal.target.index.map { proposal.target.bindings[$0] },
            with: proposal.stroke, taking: proposal.sources)
    }
    func remove(controller: ShortcutController, isValid: Bool) {
        guard let target else { return }
        defer { cancel() }
        guard isValid, target.preferences == controller.preferences, target.revision == controller.revision,
            let index = target.index, target.bindings.indices.contains(index)
        else { return }
        controller.removeBinding(target.bindings[index], for: target.action)
    }
}
