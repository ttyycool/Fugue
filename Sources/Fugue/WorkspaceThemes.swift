import AppKit
import SwiftUI
import CTerminal

/// Typed representation of all 23 required sRGB theme roles, avoiding dictionary force-unwraps.
struct WorkspaceThemeRoles: Equatable, Sendable {
    var accentOnSolid: UInt32
    var accentSolid: UInt32
    var background: UInt32
    var border: UInt32
    var chrome: UInt32
    var compactInactiveHeaderSurface: UInt32
    var compactInactiveSurface: UInt32
    var cursor: UInt32
    var floatingInactiveSurface: UInt32
    var foreground: UInt32
    var horizontalTabDivider: UInt32
    var horizontalTabStrokeInner: UInt32
    var horizontalTabStrokeOuter: UInt32
    var horizontalTabTrack: UInt32
    var inactiveSurface: UInt32
    var raisedSurface: UInt32
    var secondary: UInt32
    var selectedTabSurface: UInt32
    var selection: UInt32
    var selectionForeground: UInt32
    var surface: UInt32
    var tertiary: UInt32
    var windowSurface: UInt32

    /// Default light theme (`lavender-postcard`) measured native sRGB roles.
    static let defaultLight = WorkspaceThemeRoles(
        accentOnSolid: 0xffffff,
        accentSolid: 0x7a5bbf,
        background: 0xf7f4fb,
        border: 0xe8e5ed,
        chrome: 0xf7f4fb,
        compactInactiveHeaderSurface: 0xf2eff6,
        compactInactiveSurface: 0xf3f0f7,
        cursor: 0x7a5bbf,
        floatingInactiveSurface: 0xf2eef5,
        foreground: 0x40374f,
        horizontalTabDivider: 0xc9c6cd,
        horizontalTabStrokeInner: 0xfffdff,
        horizontalTabStrokeOuter: 0xfefbff,
        horizontalTabTrack: 0xe8e5ed,
        inactiveSurface: 0xf0edf4,
        raisedSurface: 0xfaf8fd,
        secondary: 0x6f677c,
        selectedTabSurface: 0xfaf8fd,
        selection: 0xe2d6f5,
        selectionForeground: 0x40374f,
        surface: 0xf9f7fc,
        tertiary: 0x8b8597,
        windowSurface: 0xf1eef5
    )

    /// Default dark theme (`merino-dark`) measured native sRGB roles.
    static let defaultDark = WorkspaceThemeRoles(
        accentOnSolid: 0x0d1117,
        accentSolid: 0x2f81f7,
        background: 0x0d1117,
        border: 0x2e3135,
        chrome: 0x0c0e11,
        compactInactiveHeaderSurface: 0x090d13,
        compactInactiveSurface: 0x090d13,
        cursor: 0x2f81f7,
        floatingInactiveSurface: 0x090d13,
        foreground: 0xe6edf3,
        horizontalTabDivider: 0x47484b,
        horizontalTabStrokeInner: 0x3c3f44,
        horizontalTabStrokeOuter: 0x46494f,
        horizontalTabTrack: 0x1e2023,
        inactiveSurface: 0x090d13,
        raisedSurface: 0x1e2023,
        secondary: 0x82878c,
        selectedTabSurface: 0x2d3035,
        selection: 0xe6edf3,
        selectionForeground: 0x0d1117,
        surface: 0x0f1319,
        tertiary: 0x666a6f,
        windowSurface: 0x090d13
    )

    static func defaults(dark: Bool) -> WorkspaceThemeRoles {
        dark ? defaultDark : defaultLight
    }

    init(
        accentOnSolid: UInt32,
        accentSolid: UInt32,
        background: UInt32,
        border: UInt32,
        chrome: UInt32,
        compactInactiveHeaderSurface: UInt32,
        compactInactiveSurface: UInt32,
        cursor: UInt32,
        floatingInactiveSurface: UInt32,
        foreground: UInt32,
        horizontalTabDivider: UInt32,
        horizontalTabStrokeInner: UInt32,
        horizontalTabStrokeOuter: UInt32,
        horizontalTabTrack: UInt32,
        inactiveSurface: UInt32,
        raisedSurface: UInt32,
        secondary: UInt32,
        selectedTabSurface: UInt32,
        selection: UInt32,
        selectionForeground: UInt32,
        surface: UInt32,
        tertiary: UInt32,
        windowSurface: UInt32
    ) {
        self.accentOnSolid = accentOnSolid
        self.accentSolid = accentSolid
        self.background = background
        self.border = border
        self.chrome = chrome
        self.compactInactiveHeaderSurface = compactInactiveHeaderSurface
        self.compactInactiveSurface = compactInactiveSurface
        self.cursor = cursor
        self.floatingInactiveSurface = floatingInactiveSurface
        self.foreground = foreground
        self.horizontalTabDivider = horizontalTabDivider
        self.horizontalTabStrokeInner = horizontalTabStrokeInner
        self.horizontalTabStrokeOuter = horizontalTabStrokeOuter
        self.horizontalTabTrack = horizontalTabTrack
        self.inactiveSurface = inactiveSurface
        self.raisedSurface = raisedSurface
        self.secondary = secondary
        self.selectedTabSurface = selectedTabSurface
        self.selection = selection
        self.selectionForeground = selectionForeground
        self.surface = surface
        self.tertiary = tertiary
        self.windowSurface = windowSurface
    }

    init(dictionary: [String: UInt32], fallback: WorkspaceThemeRoles) {
        accentOnSolid = dictionary["accent_on_solid"] ?? fallback.accentOnSolid
        accentSolid = dictionary["accent_solid"] ?? fallback.accentSolid
        background = dictionary["background"] ?? fallback.background
        border = dictionary["border"] ?? fallback.border
        chrome = dictionary["chrome"] ?? fallback.chrome
        compactInactiveHeaderSurface = dictionary["compact_inactive_header_surface"] ?? fallback.compactInactiveHeaderSurface
        compactInactiveSurface = dictionary["compact_inactive_surface"] ?? fallback.compactInactiveSurface
        cursor = dictionary["cursor"] ?? fallback.cursor
        floatingInactiveSurface = dictionary["floating_inactive_surface"] ?? fallback.floatingInactiveSurface
        foreground = dictionary["foreground"] ?? fallback.foreground
        horizontalTabDivider = dictionary["horizontal_tab_divider"] ?? fallback.horizontalTabDivider
        horizontalTabStrokeInner = dictionary["horizontal_tab_stroke_inner"] ?? fallback.horizontalTabStrokeInner
        horizontalTabStrokeOuter = dictionary["horizontal_tab_stroke_outer"] ?? fallback.horizontalTabStrokeOuter
        horizontalTabTrack = dictionary["horizontal_tab_track"] ?? fallback.horizontalTabTrack
        inactiveSurface = dictionary["inactive_surface"] ?? fallback.inactiveSurface
        raisedSurface = dictionary["raised_surface"] ?? fallback.raisedSurface
        secondary = dictionary["secondary"] ?? fallback.secondary
        selectedTabSurface = dictionary["selected_tab_surface"] ?? fallback.selectedTabSurface
        selection = dictionary["selection"] ?? fallback.selection
        selectionForeground = dictionary["selection_foreground"] ?? fallback.selectionForeground
        surface = dictionary["surface"] ?? fallback.surface
        tertiary = dictionary["tertiary"] ?? fallback.tertiary
        windowSurface = dictionary["window_surface"] ?? fallback.windowSurface
    }

    var vtColors: TCVTThemeColors {
        TCVTThemeColors(foreground: foreground, background: background, cursor: cursor)
    }
}

/// Bundled normalized sRGB records. Separately typed native P3 data lives in
/// TerminalDisplayP3Catalog; these values are never relabeled as P3.
struct WorkspaceTheme: Codable, Identifiable, Equatable {
    var id: String
    let name: String
    let appearance: String
    let colors: [String: UInt32]
    let ansi: [UInt32]
    let paletteGenerate: Bool
    let paletteHarmonious: Bool
    let nativeRolesMeasured: Bool
    var paletteOverrides: [String: UInt32]?
    var cursorText: UInt32?
    var sourceFileName: String?
    var paletteBase: [String: UInt32]?
    var paletteEnabled: Bool?
    var isCustom: Bool { id.hasPrefix("custom-") && UUID(uuidString: String(id.dropFirst(7))) != nil }
    var isImported: Bool { sourceFileName != nil }
    var valid: Bool {
        ["light", "dark"].contains(appearance) && !name.isEmpty && name.count <= 255 &&
        !name.unicodeScalars.contains { $0.value < 32 || (127...159).contains($0.value) } &&
        Set(colors.keys) == WorkspaceThemes.requiredRoles && colors.values.allSatisfy { $0 <= 0xffffff } &&
        ansi.count == 16 && ansi.allSatisfy { $0 <= 0xffffff } && (cursorText ?? 0) <= 0xffffff &&
        (paletteBase == nil || paletteBase?.count == 240) &&
        (paletteBase ?? [:]).allSatisfy { key, value in Int(key).map { (16...255).contains($0) && String($0) == key } == true && value <= 0xffffff } &&
        (paletteOverrides ?? [:]).allSatisfy { key, value in Int(key).map { (16...255).contains($0) && String($0) == key } == true && value <= 0xffffff }
    }
    var resolvedRoles: WorkspaceThemeRoles {
        WorkspaceThemeRoles(dictionary: colors, fallback: .defaults(dark: appearance == "dark"))
    }
    var vtColors: TCVTThemeColors {
        resolvedRoles.vtColors
    }
    func usingExtendedPalette(_ enabled: Bool) -> Self {
        guard !enabled else { return self }
        return Self(id: id, name: name, appearance: appearance, colors: colors, ansi: ansi,
                    paletteGenerate: false, paletteHarmonious: paletteHarmonious,
                    nativeRolesMeasured: nativeRolesMeasured, paletteOverrides: [:],
                    cursorText: cursorText, sourceFileName: sourceFileName, paletteEnabled: false)
    }
    var palette: [UInt32] {
        var vt = vtColors
        var output = [UInt32](repeating: 0, count: 256)
        ansi.withUnsafeBufferPointer { tc_vt_theme_palette(&vt, $0.baseAddress, paletteEnabled == false ? false : paletteGenerate, paletteHarmonious, &output) }
        if paletteEnabled == false { return output }
        for (key, value) in paletteBase ?? [:] { if let index = Int(key), output.indices.contains(index) { output[index] = value } }
        for (key, value) in paletteOverrides ?? [:] { if let index = Int(key), output.indices.contains(index) { output[index] = value } }
        return output
    }
    func apply(to terminal: OpaquePointer) {
        var vt = vtColors
        palette.withUnsafeBufferPointer { tc_terminal_apply_vt_theme_palette(terminal, &vt, $0.baseAddress) }
    }
}

enum WorkspaceThemes {
    private struct Catalog: Decodable {
        let format: String
        let colorSpace: String
        let themes: [WorkspaceTheme]
    }
    static let all: [WorkspaceTheme] = {
        guard let bytes = CompressedResource.data(forResource: "catalog", withExtension: "json", subdirectory: "Themes"),
              let catalog = try? JSONDecoder().decode(Catalog.self, from: bytes),
              catalog.format == "fugue-theme-catalog-v1", catalog.colorSpace == "srgb",
              !catalog.themes.isEmpty, Set(catalog.themes.map(\.id)).count == catalog.themes.count,
              catalog.themes.allSatisfy({ theme in
                  ["light", "dark"].contains(theme.appearance) && !theme.name.isEmpty &&
                  Set(theme.colors.keys) == requiredRoles && theme.colors.values.allSatisfy { $0 <= 0xffffff } &&
                  theme.ansi.count == 16 && theme.ansi.allSatisfy { $0 <= 0xffffff }
              }), catalog.themes.contains(where: { $0.id == "lavender-postcard" && $0.appearance == "light" }),
              catalog.themes.contains(where: { $0.id == "merino-dark" && $0.appearance == "dark" }) else {
            preconditionFailure("Missing or invalid bundled theme catalog")
        }
        return catalog.themes.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }()
    static let requiredRoles: Set<String> = ["accent_on_solid", "accent_solid", "background", "border", "chrome", "compact_inactive_header_surface", "compact_inactive_surface", "cursor", "floating_inactive_surface", "foreground", "horizontal_tab_divider", "horizontal_tab_stroke_inner", "horizontal_tab_stroke_outer", "horizontal_tab_track", "inactive_surface", "raised_surface", "secondary", "selected_tab_surface", "selection", "selection_foreground", "surface", "tertiary", "window_surface"]
    static func theme(_ id: String?) -> WorkspaceTheme? { all.first { $0.id == id } }
    private static let rolesByID = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0.resolvedRoles) })
    static func roles(id: String?, dark: Bool) -> WorkspaceThemeRoles { id.flatMap { rolesByID[$0] } ?? .defaults(dark: dark) }
}

struct WorkspaceThemeSelection: Codable, Equatable {
    var format = "fugue-theme-selection-v1"
    var light = "lavender-postcard"
    var dark = "merino-dark"
    var lightExtendedPalette = true
    var darkExtendedPalette = true
    init() {}
    private enum CodingKeys: String, CodingKey { case format, light, dark, lightExtendedPalette, darkExtendedPalette }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        format = try values.decode(String.self, forKey: .format)
        light = try values.decode(String.self, forKey: .light)
        dark = try values.decode(String.self, forKey: .dark)
        lightExtendedPalette = try values.decodeIfPresent(Bool.self, forKey: .lightExtendedPalette) ?? true
        darkExtendedPalette = try values.decodeIfPresent(Bool.self, forKey: .darkExtendedPalette) ?? true
    }
    static let standard = Self()
    static let didChange = Notification.Name("FugueWorkspaceThemeSelectionDidChange")
    func normalized(themes: [WorkspaceTheme] = WorkspaceThemes.all) -> Self {
        var value = self; value.format = Self.standard.format
        if themes.first(where: { $0.id == light })?.appearance != "light" { value.light = Self.standard.light }
        if themes.first(where: { $0.id == dark })?.appearance != "dark" { value.dark = Self.standard.dark }
        return value
    }
    static func load(_ defaults: UserDefaults) -> Self {
        guard let bytes = defaults.data(forKey: "workspaceThemes"), let value = try? JSONDecoder().decode(Self.self, from: bytes),
              value.format == standard.format else { return standard }
        return value.normalized()
    }
    var jsonObject: [String: Any] { ["format": format, "light": light, "dark": dark, "lightExtendedPalette": lightExtendedPalette, "darkExtendedPalette": darkExtendedPalette] }
}

private struct WorkspaceThemeKey: EnvironmentKey { static let defaultValue: WorkspaceTheme? = nil }
extension EnvironmentValues {
    var workspaceTheme: WorkspaceTheme? {
        get { self[WorkspaceThemeKey.self] }
        set { self[WorkspaceThemeKey.self] = newValue }
    }
}

struct WorkspaceThemePicker: View {
    /// Redraws when the interface language changes (`L()` reads it outside SwiftUI).
    @Environment(\.locale) private var interfaceLocale
    let label: String
    let appearance: String
    @Binding var selection: String
    @Binding var extendedPalette: Bool
    var themes = WorkspaceThemes.all
    var active = false
    var create: (() -> Void)?
    var edit: ((WorkspaceTheme) -> Void)?
    /// Onboarding's themes row: a small header, no card, no palette switch.
    var compact = false
    @State private var groupOffsets: [String: CGFloat] = [:]
    @Environment(\.settingsInk) private var ink
    /// Build 1853: group headings ("Default", "Built-in") are 12 pt semibold in the theme's
    /// secondary colour.
    private func groupHeading(_ text: Text) -> some View {
        text.font(.system(size: compact ? 11 : 12, weight: .semibold))
            .foregroundStyle(ink.secondary.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.secondary))
    }
    private var ordered: [WorkspaceTheme] {
        let all = themes.filter { $0.appearance == appearance }
        let factory = appearance == "dark" ? "merino-dark" : "merino-light"
        return all.filter { $0.id == factory } + all.filter { $0.id != factory && !$0.isCustom } + all.filter(\.isCustom)
    }
    var body: some View {
        let options = ordered
        VStack(alignment: .leading, spacing: 10) {
            if compact { EmptyView() } else {
            HStack(spacing: 4) {
                // Expose the title and its "— Active" note as one heading.
                HStack(spacing: 4) {
                    Text(L(label)).font(.system(size: 13, weight: .semibold))
                    if active { Text("— Active").foregroundStyle(.secondary).font(.system(size: 13)) }
                }.accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
                Spacer()
                if let create {
                    let title = appearance == "dark" ? "New Dark Theme" : "New Light Theme"
                    Button(action: create) { Label("New", systemImage: "plus.circle") }.buttonStyle(.plain)
                        .help(title).accessibilityLabel(title).accessibilityIdentifier("fugue-theme-new-" + appearance)
                }
            }.padding(.horizontal, 10)
            }
            VStack(alignment: .leading, spacing: compact ? 10 : 0) {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal) {
                        HStack(alignment: .top, spacing: compact ? 10 : 8) {
                            ForEach(Array(options.enumerated()), id: \.element.id) { index, theme in
                                if index == 1 { Divider().frame(height: 70).padding(.top, 24).padding(.horizontal, compact ? 0 : 4.5) }
                                // Onboarding uses the longer headings ("Default theme", "Built-in themes").
                                let base = index == 0 ? "Default" : index == 1 ? "Built-in" : theme.isCustom && (index == 0 || !options[index - 1].isCustom) ? "Custom" : " "
                                let group = !compact || base == " " ? base : base + (index == 0 ? " theme" : " themes")
                                VStack(alignment: .leading, spacing: compact ? 7 : 10) {
                                    groupHeading(Text(L(group)))
                                        .accessibilityHidden(group == " ").accessibilityAddTraits(.isHeader)
                                        .background(GeometryReader { geometry in
                                            Color.clear.preference(key: ThemeGroupOffsets.self, value: group == " " ? [:] : [group: geometry.frame(in: .named("theme-row-" + appearance)).minX])
                                        })
                                    ThemeCard(theme: theme, selected: selection == theme.id) { selection = theme.id }.id(theme.id)
                                        .contextMenu {
                                            if let edit { Button(L(theme.isCustom ? "Edit…" : "Customize…")) { edit(theme) } }
                                        }
                                }
                            }
                        }.padding(.horizontal, compact ? 4 : 15).padding(.vertical, compact ? 4 : 5)
                    }
                    // Build 1853 shows theme-row scrollers only while hovering or scrolling.
                    .scrollIndicators(.automatic)
                    .coordinateSpace(name: "theme-row-" + appearance)
                    .onPreferenceChange(ThemeGroupOffsets.self) { groupOffsets = $0 }
                    // Keep the group of the leftmost visible card pinned while scrolling.
                    .overlay(alignment: .topLeading) {
                        if let pinned = groupOffsets.filter({ $0.value < 4 }).max(by: { $0.value < $1.value })?.key {
                            groupHeading(Text(L(pinned))).padding(.leading, compact ? 4 : 15).padding(.top, compact ? 0 : 5)
                                .allowsHitTesting(false).accessibilityHidden(true)
                        }
                    }
                    .accessibilityLabel(appearance == "dark" ? "Dark theme" : "Light theme").accessibilityIdentifier("fugue-theme-" + appearance)
                        .onAppear { proxy.scrollTo(selection, anchor: .center) }
                        .onChange(of: selection) { _, value in withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(value, anchor: .center) } }
                }
                if !compact {
                    SettingsCardRule()
                    HStack {
                        Text("Use extended theme palette")
                        Spacer()
                        Toggle("Use extended theme palette", isOn: $extendedPalette).labelsHidden().toggleStyle(SettingsSwitchToggleStyle()).controlSize(.mini)
                            .accessibilityIdentifier("fugue-theme-extended-" + appearance)
                            .help("Disable this option to use a standard set of extended colors.")
                    }.padding(.horizontal, 10).padding(.vertical, 11.5)
                }
            }
            // Build 1853: the card row runs the full width of the group (485 pt), 6 pt below its top.
            .padding(.top, compact ? 0 : 6)
            .background(compact ? Color.clear : Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12))
        }
    }
}

private struct ThemeGroupOffsets: PreferenceKey {
    static var defaultValue: [String: CGFloat] = [:]
    static func reduce(value: inout [String: CGFloat], nextValue: () -> [String: CGFloat]) { value.merge(nextValue()) { $1 } }
}

private struct ThemeCard: View {
    let theme: WorkspaceTheme
    let selected: Bool
    let choose: () -> Void
    private var colors: WorkspaceThemeRoles { theme.resolvedRoles }
    var body: some View {
        Button(action: choose) {
            VStack(spacing: 5) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 6) {
                        Text("Aa").font(.system(size: 20, weight: .medium))
                        Text("~/").font(.system(size: 15, weight: .regular, design: .monospaced))
                            .foregroundStyle(Color(hex: colors.selectionForeground)).padding(.horizontal, 5).padding(.vertical, 2)
                            .background(Color(hex: colors.selection), in: RoundedRectangle(cornerRadius: 5))
                        RoundedRectangle(cornerRadius: 4).fill(Color(hex: colors.cursor)).frame(width: 12, height: 24)
                            .overlay(alignment: .bottom) { Text("_").font(.system(size: 11)).foregroundStyle(Color(hex: colors.background)).padding(.bottom, 1) }
                    }
                    HStack(spacing: -4) { ForEach(0..<8, id: \.self) { index in Circle().fill(Color(hex: theme.ansi[index])).frame(width: 14, height: 14) } }
                }.foregroundStyle(Color(hex: colors.foreground)).padding(12).frame(width: 112, height: 70)
                    .background(Color(hex: colors.background), in: RoundedRectangle(cornerRadius: 17))
                    .overlay { RoundedRectangle(cornerRadius: 17).strokeBorder(selected ? AnyShapeStyle(Color(hex: colors.accentSolid)) : AnyShapeStyle(Color(hex: colors.border)), lineWidth: selected ? 2.5 : 1) }
                Text(theme.name).font(.system(size: 11, weight: selected ? .semibold : .regular))
                    .lineLimit(1).truncationMode(.middle).frame(width: 112)
            }.contentShape(Rectangle())
        }.buttonStyle(.plain).help(theme.name).accessibilityElement(children: .ignore)
            .accessibilityLabel(theme.name + " theme").accessibilityValue(selected ? "Selected" : "Not selected")
            .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
            .accessibilityIdentifier("fugue-theme-" + theme.appearance + "-" + theme.id)
    }
}
