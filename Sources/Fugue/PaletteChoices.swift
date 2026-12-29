import AppKit
import Darwin
import os
import FugueControlProtocol

/// Choice pages opened from Build 1758's "Change …" command palette entries.
enum PaletteChoice {
    struct Option {
        let label: String
        let selected: Bool
        let apply: () -> Void
        /// Shown at the row's trailing edge before the check (Baseline: "500 ms").
        var detail = ""
    }
    /// Build 1853 names each page with a chip in the search field.
    static func chip(_ id: String) -> String {
        [
            "terminalFont": "Terminal Font", "fontSize": "Terminal Font Size", "paddingColor": "Terminal Padding Color",
            "selectionForeground": "Selection Foreground", "selectionBackground": "Selection Background",
            "copyOnSelection": "Copy on selection", "boldItalic": "Bold and Italic", "blinkInterval": "Cursor Blink Interval",
            "cursorShader": "Cursor Shader",
            "tabIconCount": "Tab Icon Count", "tabIconColor": "Tab Icon Color", "shellIconTheme": "Shell Icon Theme",
            "sidebarSwipe": "Sidebar Swipe Gesture", "sidebarTextSize": "Sidebar Text Size", "animationStyle": "Animation Style", "appIcon": "App Icon",
            "appIconVisibility": "Show App Icon", "language": "Language", "inactiveFade": "Fade Inactive Panes", "lightTheme": "Theme",
            "darkTheme": "Theme", "fontStyle": "Terminal Font Style", "characterSpacing": "Character Spacing",
            "lineHeight": "Line Height", "horizontalPadding": "Horizontal Padding", "verticalPadding": "Vertical Padding",
            "links": "Links That Open Apps", "notificationPosition": "Notification Position",
            "updateAutomation": "Automatic Updates"
        ][id] ?? ""
    }
    /// Build 1853's placeholder: "Select <chip>…", "Set copy on selection…", or the accepted range on
    /// pages that take a typed value.
    static func placeholder(_ id: String) -> String {
        if let entry = ValueEntry(id) { return entry.placeholder }
        switch id {
        case "copyOnSelection": return "Set copy on selection…"
        case "blinkInterval": return "Preset or 0–2000 ms…"
        case "lightTheme", "darkTheme": return "Select Theme…"
        default: return "Select \(chip(id))…"
        }
    }
}

extension PaletteChoice {
    /// Build 1853's typed-value pages: the field takes a number in the shown range, a single
    /// "Set <chip> to <value>" row applies it, and the empty or invalid field shows a hint.
    struct ValueEntry {
        let id: String
        init?(_ id: String) {
            guard ["fontSize", "characterSpacing", "lineHeight", "horizontalPadding", "verticalPadding", "blinkInterval"].contains(id) else { return nil }
            self.id = id
        }
        static let fontSizes: ClosedRange<Double> = 8...64
        static let spacingPixels: ClosedRange<Double> = -5...20
        static let spacingPercent: ClosedRange<Double> = -50...100
        static let lineHeights: ClosedRange<Double> = -25...100
        static let paddings: ClosedRange<Double> = 0...48
        static let blinkIntervals: ClosedRange<Double> = 0...2000
        var placeholder: String {
            switch id {
            case "fontSize": return "8 pt–64 pt"
            case "characterSpacing": return "-5–20 px or -50–100%"
            case "lineHeight": return "-25%–100%"
            case "blinkInterval": return "Preset or 0–2000 ms…"
            default: return "0–48 pt"
            }
        }
        /// Shown while the field is empty (the blink page lists its presets instead).
        var hint: String {
            switch id {
            case "fontSize": return "Type a terminal font size"
            case "characterSpacing": return "Type a spacing in pixels, or a percentage such as 10%"
            case "lineHeight": return "Type a line height adjustment in percent"
            case "blinkInterval": return "No matching options"
            default: return "Type a padding in points"
            }
        }
        /// Shown when the typed text is not a value in range.
        var invalid: String {
            switch id {
            case "fontSize": return "Enter a size from 8 pt to 64 pt"
            case "characterSpacing": return "Enter a spacing from -5 px to 20 px, or -50% to 100%"
            case "lineHeight": return "Enter a line height from -25% to 100%"
            case "blinkInterval": return "Choose a preset or enter a whole number from 0 to 2000 ms"
            default: return "Enter a padding from 0 pt to 48 pt"
            }
        }
        enum Value: Equatable { case points(Double), pixels(Double), percent(Double), milliseconds(Double) }
        /// Parses "14", "14 pt", "2 px", "25%", "300 ms"; nil when out of range or not a number.
        func parse(_ text: String) -> Value? {
            var body = text.trimmingCharacters(in: .whitespaces).lowercased()
            var suffix = ""
            for unit in ["pt", "px", "ms", "%"] where body.hasSuffix(unit) {
                suffix = unit; body = String(body.dropLast(unit.count)).trimmingCharacters(in: .whitespaces); break
            }
            guard !body.isEmpty, body.allSatisfy({ $0.isNumber || $0 == "." || $0 == "-" }), let number = Double(body), number.isFinite else { return nil }
            switch id {
            case "fontSize": return ["", "pt"].contains(suffix) && Self.fontSizes.contains(number) ? .points(number) : nil
            case "characterSpacing":
                if suffix == "%" { return Self.spacingPercent.contains(number) ? .percent(number) : nil }
                return ["", "px"].contains(suffix) && Self.spacingPixels.contains(number) ? .pixels(number) : nil
            case "lineHeight": return ["", "%"].contains(suffix) && Self.lineHeights.contains(number) ? .percent(number) : nil
            case "blinkInterval":
                return ["", "ms"].contains(suffix) && number == number.rounded() && Self.blinkIntervals.contains(number) ? .milliseconds(number) : nil
            default: return ["", "pt"].contains(suffix) && Self.paddings.contains(number) ? .points(number) : nil
            }
        }
        static func format(_ value: Value) -> String {
            func number(_ n: Double) -> String { n == n.rounded() ? String(Int(n)) : String(format: "%g", n) }
            switch value {
            case .points(let n): return number(n) + " pt"
            case .pixels(let n): return number(n) + " px"
            case .percent(let n): return number(n) + "%"
            case .milliseconds(let n): return number(n) + " ms"
            }
        }
    }
}

extension WorkspaceModel {
    /// The current value Build 1853 shows before a command-list row's chevron ("Default", "0%", "On").
    /// Leave it off font, theme, cursor and color pages.
    func paletteMainListValue(_ pinKey: String) -> String? {
        if pinKey.hasPrefix("status."), let state = ProgramActivityState(rawValue: String(pinKey.dropFirst(7))) {
            return notifications[state].enabled ? "On" : "Off"
        }
        guard pinKey.hasPrefix("choice.") else { return nil }
        let id = String(pinKey.dropFirst(7))
        func signed(_ n: Double) -> String { n == n.rounded() ? String(Int(n)) : String(format: "%g", n) }
        switch id {
        case "lineHeight": return signed(typography.lineHeightAdjustment) + "%"
        case "characterSpacing": return signed(typography.characterSpacing) + (typography.characterSpacingUnit == .pixels ? " px" : "%")
        case "horizontalPadding": return signed(terminalPadding.horizontal) + " pt"
        case "verticalPadding": return signed(terminalPadding.vertical) + " pt"
        case "appIcon", "appIconVisibility", "language", "inactiveFade", "tabIconCount", "tabIconColor", "shellIconTheme",
             "sidebarTextSize", "sidebarSwipe", "animationStyle", "links", "updateAutomation":
            return paletteChoices(id).first(where: \.selected)?.label
        default: return nil
        }
    }
    /// The "Set <chip> to <value>" row for a typed value, or nil when the text is not valid.
    func paletteValueOption(_ id: String, query: String) -> PaletteChoice.Option? {
        guard let entry = PaletteChoice.ValueEntry(id), let value = entry.parse(query) else { return nil }
        let title = L(format: "Set %@ to %@", L(PaletteChoice.chip(id)), PaletteChoice.ValueEntry.format(value))
        return PaletteChoice.Option(label: title, selected: false) { [weak self] in
            guard let self else { return }
            switch (id, value) {
            case ("fontSize", .points(let n)): self.fontSize = CGFloat(n)
            case ("characterSpacing", .pixels(let n)), ("characterSpacing", .percent(let n)):
                var next = self.typography
                next.characterSpacingUnit = { if case .percent = value { return .percent } else { return .pixels } }()
                next.characterSpacing = n
                self.typography = next
            case ("lineHeight", .percent(let n)): self.typography.lineHeightAdjustment = n
            case ("horizontalPadding", .points(let n)): var next = self.terminalPadding; next.horizontal = n; self.terminalPadding = next
            case ("verticalPadding", .points(let n)): var next = self.terminalPadding; next.vertical = n; self.terminalPadding = next
            case ("blinkInterval", .milliseconds(let n)):
                var next = self.terminalBehavior
                let preset = [TerminalBlinkSpeed.fast, .normal, .slow].first { $0.presetMilliseconds == n }
                next.cursor.blinkSpeed = n == 0 ? .off : preset ?? .custom
                if n > 0 { next.cursor.blinkIntervalMilliseconds = n }
                self.terminalBehavior = next
            default: break
            }
        }
    }
    func paletteChoices(_ id: String) -> [PaletteChoice.Option] {
        typealias O = PaletteChoice.Option
        func values<T: Equatable>(_ items: [T], label: (T) -> String, current: T, set: @escaping (T) -> Void) -> [O] {
            items.map { item in O(label: label(item), selected: item == current, apply: { set(item) }) }
        }
        switch id {
        case "terminalFont":
            let family = typography.font(size: 12).familyName
            var families = TerminalFontCatalog.monospacedFamilies
            if let family, !families.contains(family), TerminalFontCatalog.families.contains(family) {
                families.append(family)
                families.sort { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
            }
            return families.map { name in
                O(label: name, selected: name == family) { [weak self] in guard let self else { return }; self.typography = TerminalFontCatalog.choosing(name, current: self.typography) }
            }
        case "fontStyle":
            let font = typography.font(size: 12)
            return TerminalFontCatalog.faces(family: font.familyName ?? "Menlo").map { face in
                O(label: face.label, selected: face.id == typography.postScriptName) { [weak self] in self?.typography.postScriptName = face.id }
            }
        case "paddingColor":
            return values(TerminalPaddingColor.allCases, label: \.label, current: terminalPadding.color) { [weak self] value in
                guard let self else { return }; var next = self.terminalPadding; next.color = value; self.terminalPadding = next }
        case "selectionForeground":
            return values(TerminalSelectionColorSource.allCases, label: \.label, current: selectionPreferences.foreground) { [weak self] in self?.selectionPreferences.foreground = $0 }
        case "selectionBackground":
            return values(TerminalSelectionColorSource.allCases, label: \.label, current: selectionPreferences.background) { [weak self] in self?.selectionPreferences.background = $0 }
        case "copyOnSelection":
            return values([false, true], label: { $0 ? "On" : "Off" }, current: selectionPreferences.copyOnSelection) { [weak self] in self?.selectionPreferences.copyOnSelection = $0 }
        case "boldItalic":
            return values(FontStyleSynthesis.allCases, label: \.label, current: typography.boldItalic) { [weak self] in self?.typography.boldItalic = $0 }
        case "blinkInterval":
            // Build 1853: Off 0 ms, Fast 250 ms, Normal 500 ms, Slow 750 ms (a typed value adds a Set row).
            return [TerminalBlinkSpeed.off, .fast, .normal, .slow].map { speed in
                O(label: speed.label, selected: speed == terminalBehavior.cursor.blinkSpeed, apply: { [weak self] in self?.terminalBehavior.cursor.blinkSpeed = speed },
                  detail: "\(Int(speed.presetMilliseconds ?? 0)) ms")
            }
        case "cursorShader":
            return values(CursorShaderChoice.allCases, label: \.label, current: cursorShader) { [weak self] in self?.cursorShader = $0 }
        case "tabIconCount":
            return values(Array(0...(tabStyle.isSidebar ? 3 : 5)), label: { "\($0)" }, current: tabIcons.maximumIcons) { [weak self] in self?.tabIcons.maximumIcons = $0 }
        case "tabIconColor":
            return values(TabIconColorMode.allCases, label: \.label, current: tabIcons.colorMode) { [weak self] in self?.tabIcons.colorMode = $0 }
        case "shellIconTheme":
            return values(ShellIconTheme.allCases, label: \.label, current: shellIconTheme) { [weak self] in self?.shellIconTheme = $0 }
        case "sidebarTextSize":
            // Build 1853's Settings slider: System (follows the Sidebar icon size), then 13–15 pt.
            let sizes: [Int] = [0, 13, 14, 15]
            let current: Int = sidebarTextPointSize.map { Int($0) } ?? 0
            return values(sizes, label: { (size: Int) -> String in size == 0 ? "System" : "\(size) pt" }, current: current) { [weak self] (size: Int) in
                self?.sidebarTextPointSize = size == 0 ? nil : Double(size)
            }
        case "sidebarSwipe":
            return values(SidebarSwipeMode.allCases, label: \.label, current: sidebarSwipeMode) { [weak self] in self?.sidebarSwipeMode = $0 }
        case "animationStyle":
            return values(WorkspaceAnimationStyle.allCases, label: \.label, current: animationStyle) { [weak self] in self?.animationStyle = $0 }
        case "appIcon":
            return values(AppIconChoice.allCases, label: { $0 == .dynamic ? "Default" : $0.label }, current: appIcon) { [weak self] in self?.appIcon = $0 }
        case "language":
            return values(AppLanguage.allCases, label: \.label, current: language) { [weak self] in self?.language = $0 }
        case "appIconVisibility":
            return values(AppIconVisibility.allCases, label: \.label, current: appIconVisibility) { [weak self] in self?.appIconVisibility = $0 }
        case "inactiveFade":
            return values(InactivePaneFade.allCases, label: \.label, current: inactivePaneFade) { [weak self] in self?.setInactivePaneFade($0) }
        case "lightTheme", "darkTheme":
            let dark = id == "darkTheme"
            return paletteThemes(dark: dark).map { theme in
                O(label: theme.name, selected: theme.id == (dark ? themeSelection.dark : themeSelection.light)) { [weak self] in
                    guard let self else { return }; var next = self.themeSelection
                    if dark { next.dark = theme.id } else { next.light = theme.id }; self.themeSelection = next }
            }
        case "links":
            return values(ApplicationLinkPolicy.allCases, label: \.label, current: terminalBehavior.applicationLinks) { [weak self] in self?.terminalBehavior.applicationLinks = $0 }
        case "notificationPosition":
            return values(NotificationPosition.allCases, label: { $0.label.prefix(1).uppercased() + $0.label.dropFirst() }, current: notifications.position) { [weak self] value in
                guard let self else { return }; var next = self.notifications; next.position = value; self.notifications = next }
        case "updateAutomation":
            return values(AppUpdateAutomation.allCases, label: \.label, current: updateAutomation) { [weak self] in self?.updateAutomation = $0 }
        default: return []
        }
    }
}

enum GhosttyThemeSourceCache {
    private struct FileStamp: Equatable {
        let exists: Bool
        let mtimeSec: Int
        let mtimeNsec: Int
        let ctimeSec: Int
        let ctimeNsec: Int
        let size: Int64
        let inode: UInt64

        static func capture(_ path: String) -> FileStamp {
            var info = stat()
            guard stat(path, &info) == 0 else {
                return FileStamp(exists: false, mtimeSec: 0, mtimeNsec: 0, ctimeSec: 0, ctimeNsec: 0, size: 0, inode: 0)
            }
            return FileStamp(
                exists: true,
                mtimeSec: info.st_mtimespec.tv_sec,
                mtimeNsec: info.st_mtimespec.tv_nsec,
                ctimeSec: info.st_ctimespec.tv_sec,
                ctimeNsec: info.st_ctimespec.tv_nsec,
                size: info.st_size,
                inode: info.st_ino
            )
        }
    }

    private struct Entry {
        let homePath: String
        let configStamps: [FileStamp]
        let themePaths: [String]
        let themeStamps: [FileStamp]
        let resolved: URL?
    }

    private static let lock = OSAllocatedUnfairLock<Void>()
    private static var entry: Entry?
    private(set) static var diskReadCount = 0

    static func invalidate() {
        lock.lock()
        entry = nil
        lock.unlock()
    }

    static func source(for home: URL) -> URL? {
        let configs = [
            home.appendingPathComponent(".config/ghostty/config"),
            home.appendingPathComponent("Library/Application Support/com.mitchellh.ghostty/config")
        ]
        let configStamps = configs.map { FileStamp.capture($0.path) }

        lock.lock()
        if let cached = entry, cached.homePath == home.path, cached.configStamps == configStamps {
            let themePaths = cached.themePaths
            let themeStamps = cached.themeStamps
            let resolved = cached.resolved
            lock.unlock()
            if themePaths.map(FileStamp.capture) == themeStamps {
                return resolved
            }
        } else {
            lock.unlock()
        }

        var resolved: URL?
        var themePaths: [String] = []
        var themeStamps: [FileStamp] = []

        if let index = configStamps.firstIndex(where: \.exists) {
            let config = configs[index]
            lock.lock()
            diskReadCount += 1
            lock.unlock()
            if let text = try? String(contentsOf: config, encoding: .utf8) {
                let themeLine = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.last { $0.hasPrefix("theme") && $0.contains("=") }
                if let value = themeLine?.split(separator: "=", maxSplits: 1).last?.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\"")), !value.isEmpty {
                    let name = value.components(separatedBy: ",").first.map { $0.replacingOccurrences(of: "light:", with: "").replacingOccurrences(of: "dark:", with: "") } ?? value
                    let candidates = [
                        home.appendingPathComponent(".config/ghostty/themes/" + name),
                        URL(fileURLWithPath: "/Applications/Ghostty.app/Contents/Resources/ghostty/themes/" + name)
                    ]
                    themePaths = candidates.map(\.path)
                    themeStamps = themePaths.map(FileStamp.capture)
                    if let foundIndex = themeStamps.firstIndex(where: \.exists) {
                        resolved = candidates[foundIndex]
                    }
                }
                if resolved == nil, text.contains("palette") || text.contains("background") {
                    resolved = config
                }
            }
        }

        lock.lock()
        entry = Entry(
            homePath: home.path,
            configStamps: configStamps,
            themePaths: themePaths,
            themeStamps: themeStamps,
            resolved: resolved
        )
        lock.unlock()
        return resolved
    }
}

extension WorkspaceModel {
    /// Ghostty's own configuration: the theme it names, else the file itself (its palette keys).
    var ghosttyThemeSource: URL? {
        GhosttyThemeSourceCache.source(for: FugueStateDirectory.effectiveHomeDirectoryURL())
    }
    var canMigrateGhosttyTheme: Bool { ghosttyThemeSource != nil }
    func migrateGhosttyTheme() {
        guard let source = ghosttyThemeSource else { return }
        importThemeInBackground(at: source)
    }
}
