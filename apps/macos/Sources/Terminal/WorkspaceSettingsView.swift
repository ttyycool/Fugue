import AppKit
import CTerminal
import FugueServerSettingsKit
import SwiftUI
import UniformTypeIdentifiers

struct WorkspaceSettingsSidebar: View {
    @ObservedObject var model: WorkspaceModel
    @ObservedObject var navigation: SettingsNavigation
    private var renderTheme: TerminalTheme {
        TerminalTheme(dark: model.dark, theme: model.theme, interface: model.interfaceAppearance)
    }
    private var tinted: Bool { model.interfaceAppearance.tintWithTheme }
    var body: some View {
        // FugueSettingsUI's sidebar, as Deck and the menu bar helper show it.
        SettingsSidebar(
            query: $navigation.query, searching: navigation.searching,
            searchFocusRevision: navigation.searchFocusRevision, groups: sidebarGroups,
            item: { page in
                SettingsSidebarItem(
                    id: page.id, title: page.title, symbol: page.symbol,
                    art: { dark in SettingsArt.image(page.asset, dark: dark) })
            },
            isSelected: { navigation.page == $0 && !navigation.route.search },
            searchSelected: navigation.route.search,
            select: { navigation.select($0) },
            showResults: { navigation.back() },
            allSettingsLabel: Text("All Settings"),
            tint: tinted
                ? SettingsSidebarTint(
                    foreground: renderTheme.foreground, background: renderTheme.background, secondary: renderTheme.secondary)
                : nil)
            .environment(\.settingsLocalizer, .terminal)
            .environment(\.colorScheme, model.dark ? .dark : .light)
            .environment(\.locale, model.language.locale)
    }
    static let sidebarPageGroups: [[SettingsPage]] = [
        [.interface, .themes], [.terminal, .shortcuts, .integrations, .schedules, .remoteHosts, .notifications], [.developer]
    ]
    /// nil stands for "All Settings".
    private var sidebarGroups: [[SettingsPage?]] {
        let searching = navigation.searching
        let matchingPages = searching ? navigation.resultPages : []
        var groups: [[SettingsPage?]] = searching ? [[nil]] : []
        for group in Self.sidebarPageGroups {
            let pages = searching ? group.filter { matchingPages.contains($0) } : group
            if !pages.isEmpty { groups.append(pages) }
        }
        return groups
    }
}

extension SettingsLocalizer {
    /// The Terminal's interface language (`L()`).
    static let terminal = SettingsLocalizer { L($0) }
}

struct WorkspaceSettingsView: View {
    @ObservedObject var model: WorkspaceModel
    @ObservedObject var navigation: SettingsNavigation
    /// The shared page (FugueServerSettingsKit) the route shows, when it shows one.
    private var hostedPage: ServerSettingsPage? {
        guard !navigation.route.search else { return nil }
        if navigation.route.agentCommands { return .agentCommands }
        return TerminalHostedServerSettingsPage.page(for: navigation.page)
    }
    private func createTheme(dark: Bool) {
        guard let seed = WorkspaceThemes.theme(ThemeDefaults.seedID(dark: dark)) else { return }
        model.themeEditorDraft = ThemeEditorDraft(
            theme: seed, name: dark ? "Untitled Dark Theme" : "Untitled Light Theme")
    }
    private func editTheme(_ theme: WorkspaceTheme) {
        model.themeEditorDraft = ThemeEditorDraft(
            theme: theme, editing: theme.isCustom, name: theme.isCustom ? nil : theme.name + " Copy")
    }
    private var renderTheme: TerminalTheme {
        TerminalTheme(dark: model.dark, theme: model.theme, interface: model.interfaceAppearance)
    }
    private var usesForm: Bool {
        !navigation.route.search
            && (navigation.page == .interface || navigation.page == .terminal)
    }
    var body: some View {
        ScrollViewReader { proxy in
            Group {
                if usesForm {
                    Group {
                        switch navigation.page {
                        case .interface:
                            if navigation.route.paneBehavior {
                                PaneBehaviorSettingsForm(model: model)
                            } else {
                                InterfaceSettingsForm(model: model, navigation: navigation)
                            }
                        case .terminal:
                            if navigation.route.advancedFont {
                                AdvancedFontSettingsForm(model: model)
                            } else {
                                TerminalSettingsForm(model: model, navigation: navigation)
                            }
                        default:
                            EmptyView()
                        }
                    }
                    // the grouped forms start 8 pt higher, under the toolbar's bottom edge
                    // (first heading at y 64, scroll area from y 44).
                    .padding(.top, -8)
                } else if let hostedPage {
                    // The shared pages scroll, pad and follow the route's setting themselves.
                    TerminalHostedServerSettingsPage(model: model, navigation: navigation, page: hostedPage)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 28) {
                            if !navigation.route.search {
                                switch navigation.page {
                                case .themes: themesPage
                                case .shortcuts:
                                    if let controller = model.shortcutController {
                                        ShortcutSettingsView(
                                            controller: controller, isValid: { !model.isClosed && model.showSettings })
                                    } else {
                                        EmptyView()
                                    }
                                case .notifications: NotificationSettingsView(model: model, navigation: navigation)
                                case .developer: DeveloperSettingsView(model: model)
                                default: EmptyView()
                                }
                            } else {
                                searchResults
                            }
                        }.padding(.leading, 20).padding(.trailing, 20).padding(.top, 12).padding(.bottom, 24).frame(
                            maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            // AppKit pop-up menus keep their item titles; rebuilding the page on a language
            // change redraws them in the new language, and the page returns to Language.
            .id(navigation.route.identity + "/" + model.language.rawValue)
            .buttonStyle(SettingsCapsuleButtonStyle())
            .onChange(of: model.language) { _, _ in navigation.refocus("language") }
            .onChange(of: navigation.route) { _, route in
                if let target = route.focusTarget { DispatchQueue.main.async { proxy.scrollTo(target, anchor: .top) } }
            }
            .onAppear {
                if let target = navigation.route.focusTarget {
                    DispatchQueue.main.async { proxy.scrollTo(target, anchor: .top) }
                }
            }
        }.font(.system(size: 13))
            // With Tint with theme, Build 1853 draws Settings text in the theme foreground and
            // secondary text at half of it ((63,55,77) and (147,143,157) in Lavender Postcard).
            .foregroundStyle(
                model.interfaceAppearance.tintWithTheme
                    ? AnyShapeStyle(renderTheme.foreground) : AnyShapeStyle(.primary)
            )
            .scrollContentBackground(.hidden)
            .environment(
                \.settingsInk,
                model.interfaceAppearance.tintWithTheme
                    ? SettingsInk(
                        background: renderTheme.background, secondary: renderTheme.secondary,
                        field: renderTheme.raisedSurface) : SettingsInk()
            )
            .background(
                model.interfaceAppearance.tintWithTheme
                    ? renderTheme.windowSurface : Color(nsColor: .windowBackgroundColor)
            )
            .tint(renderTheme.accentSolid)
            .toggleStyle(SettingsSwitchToggleStyle())
            .settingsInputsWithoutFocusRing()
            .environment(\.settingsLocalizer, .terminal)
            .environment(\.colorScheme, model.dark ? .dark : .light)
            .environment(\.locale, model.language.locale)
            .sheet(item: $model.themeEditorDraft) { draft in
                ThemeEditorView(model: model, draft: draft) { model.themeEditorDraft = nil }
                    .settingsInputsWithoutFocusRing()
            }
            .fileImporter(isPresented: $model.importThemeFile, allowedContentTypes: [.data]) { result in
                guard !model.isClosed else { return }
                do { model.importThemeInBackground(at: try result.get()) } catch let error as CocoaError
                    where error.code == .userCancelled
                {} catch { model.themeImportError = error.localizedDescription }
            }
            .alert(
                "Unable to import theme",
                isPresented: Binding(
                    get: { model.themeImportError != nil }, set: { if !$0 { model.themeImportError = nil } })
            ) {
                Button("OK") { model.themeImportError = nil }
            } message: {
                Text(model.themeImportError ?? "")
            }
    }
    /// Build 1853's results page (FugueSettingsUI's `SettingsSearchResults`): "All Settings" with
    /// the count, then one card listing each setting's breadcrumb, title and description.
    private var searchResults: some View {
        let results = navigation.results
        return SettingsSearchResults(
            results: results.map { entry in
                SettingsSearchResultRow(
                    id: entry.id, breadcrumb: L(entry.page.title) + (entry.section.map { " › " + L($0) } ?? ""),
                    title: L(entry.title), detail: L(entry.detail))
            },
            heading: Text("All Settings"),
            countText: results.count == 1 ? L("1 result") : L(format: "%d results", results.count),
            emptyText: L(format: "No settings found for “%@”", navigation.query),
            open: { id in
                guard let entry = results.first(where: { $0.id == id }) else { return }
                if entry.paneBehavior {
                    navigation.selectPaneBehavior(target: entry.target)
                } else if entry.advancedFont {
                    navigation.selectAdvancedFont(target: entry.target == "advanced-font" ? nil : entry.target)
                } else if entry.agentCommands {
                    navigation.selectAgentCommands()
                } else {
                    navigation.select(entry.page, target: entry.target)
                }
            })
    }
    private var themesPage: some View {
        Group {
            WorkspaceThemePicker(
                label: "Light Mode", appearance: "light", selection: $model.themeSelection.light,
                extendedPalette: $model.themeSelection.lightExtendedPalette, themes: model.availableThemes,
                active: !model.dark, create: { createTheme(dark: false) }, edit: editTheme
            ).id("light-themes")
            WorkspaceThemePicker(
                label: "Dark Mode", appearance: "dark", selection: $model.themeSelection.dark,
                extendedPalette: $model.themeSelection.darkExtendedPalette, themes: model.availableThemes,
                active: model.dark, create: { createTheme(dark: true) }, edit: editTheme
            ).id("dark-themes")
            SettingsCardSection(title: "Import Theme") {
                SettingsCard {
                    SettingsCardRow {
                        HStack(alignment: .center) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Import a Ghostty or iTerm theme file")
                                Text("Themes are matched to an appearance based on their background color.").font(
                                    .caption
                                ).foregroundStyle(.secondary)
                            }.accessibilityElement(children: .combine)
                            Spacer()
                            if model.themeImportLoading { ProgressView().controlSize(.small) }
                            Button("Import") { model.importThemeFile = true }.accessibilityIdentifier(
                                "fugue-theme-import"
                            ).disabled(model.themeImportLoading)
                        }
                    }
                    if !model.customThemes.isEmpty {
                        SettingsCardRule()
                        ForEach(model.customThemes) { theme in
                            SettingsCardRow {
                                HStack {
                                    Text(theme.name).lineLimit(1)
                                    Spacer()
                                    Button("Edit…") { editTheme(theme) }.accessibilityIdentifier(
                                        "fugue-theme-edit-" + theme.id)
                                    Button {
                                        model.removeCustomTheme(theme.id)
                                    } label: {
                                        Image(systemName: "minus")
                                    }.accessibilityLabel("Remove custom theme " + theme.name)
                                }
                            }
                        }
                    }
                }
            }.id("import-theme")
        }
    }
}

/// The colours of the mini window drawn on a Color scheme card, taken from the theme
/// that appearance uses (Build 1853: chrome = window surface, the focused pane = terminal
/// background, the others = inactive surface, 0.5 pt rules = foreground at 17 %).
struct SchemeArtPalette {
    var chrome, active, inactive, rule: Color
    init(colors: WorkspaceThemeRoles, dark: Bool) {
        let fg = NSColor(rgb: colors.foreground)
        let bg = NSColor(rgb: colors.background)
        func mix(_ amount: CGFloat) -> Color { Color(nsColor: bg.blended(withFraction: amount, of: fg) ?? bg) }
        chrome = Color(nsColor: TerminalTheme.chromeInk(colors.windowSurface))
        active = dark ? mix(0.04) : Color(hex: colors.background)
        inactive = dark ? mix(0.02) : Color(hex: colors.inactiveSurface)
        rule = mix(0.17)
    }
}

extension WorkspaceModel {
    func schemeArtPalette(dark appearance: Bool) -> SchemeArtPalette {
        let id = appearance ? themeSelection.dark : themeSelection.light
        let theme = TerminalTheme(
            dark: appearance, theme: WorkspaceThemes.theme(id) ?? availableThemes.first { $0.id == id })
        return SchemeArtPalette(colors: theme.colors, dark: appearance)
    }
}

/// A Color scheme / Interface style card, measured from Build 1853: a 76 × 59.5 pt tile
/// with 12 pt corners, the label 11 pt below it (semibold in the text colour when
/// selected, the theme's secondary colour otherwise), and a 1.75 pt accent ring 2 pt
/// outside the selected tile.
struct SettingsChoiceCard: View {
    /// Redraws when the interface language changes (`L()` reads it outside SwiftUI).
    @Environment(\.locale) private var interfaceLocale
    enum Kind {
        case scheme(WorkspaceColorScheme)
        case style(WorkspaceInterfaceAppearance.Style)
    }
    let label: String, selected: Bool, kind: Kind, dark: Bool
    var light: SchemeArtPalette? = nil
    var night: SchemeArtPalette? = nil
    var secondary: Color? = nil
    var classicFill: Color? = nil
    let choose: () -> Void
    var body: some View {
        Button(action: choose) {
            VStack(spacing: 6) {
                ZStack {
                    if let image = SettingsArt.image("InterfaceChoice", dark: dark) {
                        Image(nsImage: image).resizable().scaledToFill()
                    } else {
                        LinearGradient(colors: [.cyan, .blue], startPoint: .topLeading, endPoint: .bottomTrailing)
                    }
                    switch kind {
                    case .style(let style):
                        if style == .glass {
                            Circle().fill(Color.white.opacity(0.82)).frame(width: 40, height: 40)
                        } else {
                            Circle().fill(classicFill ?? (dark ? .black : .white)).frame(width: 40, height: 40)
                        }
                    case .scheme(let scheme):
                        switch scheme {
                        case .light: MiniWindow(palette: light ?? .fallback(dark: false))
                        case .dark: MiniWindow(palette: night ?? .fallback(dark: true))
                        case .auto:
                            ZStack {
                                MiniWindow(palette: light ?? .fallback(dark: false))
                                MiniWindow(palette: night ?? .fallback(dark: true)).mask(AutoSplit())
                            }
                        }
                    }
                }.frame(width: 76, height: 59.5).clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay {
                        if selected {
                            RoundedRectangle(cornerRadius: 15.5, style: .continuous).stroke(.tint, lineWidth: 1.75)
                                .padding(-2.875)
                        }
                    }
                Text(L(label)).font(.system(size: 11, weight: selected ? .semibold : .regular))
                    .foregroundStyle(
                        selected
                            ? AnyShapeStyle(.primary)
                            : (secondary.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.secondary))
                    ).lineLimit(1)
            }.frame(width: 76).fixedSize(horizontal: true, vertical: true).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel(label).accessibilityValue(selected ? "Selected" : "Not selected")
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

extension SchemeArtPalette {
    static func fallback(dark: Bool) -> SchemeArtPalette {
        SchemeArtPalette(
            colors: TerminalTheme(dark: dark, theme: WorkspaceThemes.theme(ThemeDefaults.seedID(dark: dark))).colors,
            dark: dark)
    }
}

/// The Auto card shows the dark window on the right of a slanted cut, from 25 pt along
/// the top edge to 15.5 pt along the bottom of the 44 × 40 pt window.
private struct AutoSplit: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX + rect.width * 25.2 / 44, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX + rect.width * 15.5 / 44, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

/// the 44 × 40 pt mini window: a 9.5 pt title bar with three lights, a 15 pt focused
/// pane, then two 12 pt panes, 2.5 pt from the window's edges.
private struct MiniWindow: View {
    let palette: SchemeArtPalette
    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 1.5) {
                ForEach(
                    [
                        Color(red: 0.93, green: 0.39, blue: 0.34), Color(red: 0.96, green: 0.75, blue: 0.27),
                        Color(red: 0.38, green: 0.78, blue: 0.35)
                    ], id: \.self
                ) { Circle().fill($0).frame(width: 3, height: 3) }
            }.frame(height: 9.5, alignment: .center).padding(.leading, 1.5)
            pane(palette.active).frame(height: 15)
            HStack(spacing: 1.5) {
                pane(palette.inactive)
                pane(palette.inactive)
            }.frame(height: 12)
        }
        .padding(.horizontal, 2.5).padding(.bottom, 2.5)
        .frame(width: 44, height: 40, alignment: .top)
        .background(palette.chrome, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
    }
    private func pane(_ fill: Color) -> some View {
        RoundedRectangle(cornerRadius: 1.5, style: .continuous).fill(fill)
            .overlay(RoundedRectangle(cornerRadius: 1.5, style: .continuous).strokeBorder(palette.rule, lineWidth: 0.5))
    }
}

/// Terminal colours for the Settings previews. Build 1853 fills each preview with the
/// theme's terminal background and outlines it with the foreground at 10 % ((247,244,251)
/// and (229,225,234) in Lavender Postcard).
struct SettingsPreviewColors {
    let background, foreground, selection, selectionForeground: Color
    init(
        dark: Bool, theme: WorkspaceTheme?, selection preferences: TerminalSelectionPreferences,
        colors colorPreferences: TerminalColorPreferences
    ) {
        let native = theme?.resolvedRoles ?? .defaults(dark: dark)
        let renderTheme = TerminalRenderTheme(theme: theme, dark: dark, wide: colorPreferences.useDisplayP3)
        let space = colorPreferences.space
        let bgRGB = renderTheme.role("background", fallback: native.background, space: space)
        let fgRGB = renderTheme.role("foreground", fallback: native.foreground, space: space)
        let selBgTheme = renderTheme.role("selection", fallback: native.selection, space: space)
        let selFgTheme = renderTheme.role("selectionForeground", fallback: native.selectionForeground, space: space)
        background = Color(nsColor: space.color(bgRGB))
        foreground = Color(nsColor: space.color(fgRGB))
        selection = Color(
            nsColor: space.color(
                preferences.background.resolve(theme: selBgTheme, foreground: fgRGB, background: bgRGB)))
        selectionForeground = Color(
            nsColor: space.color(
                preferences.foreground.resolve(theme: selFgTheme, foreground: fgRGB, background: bgRGB)))
    }
}

extension View {
    /// The box around a Settings preview: 12 × 8 pt insets, 9 pt continuous corners.
    func settingsPreviewBox(_ colors: SettingsPreviewColors) -> some View {
        self.frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .foregroundStyle(colors.foreground)
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(colors.background))
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(
                    colors.foreground.opacity(0.10), lineWidth: 1))
    }
}

/// Build 1853's selection preview: one terminal line, "On branch feature/tabs", with the
/// branch name selected.
struct TerminalSelectionPreview: View {
    let colors: SettingsPreviewColors
    let preferences: TerminalSelectionPreferences
    let typography: TerminalTypography
    let size: CGFloat
    let backingScale: CGFloat

    var body: some View {
        let font = typography.renderingFont(size: size)
        let metrics = TerminalMetrics(fontSize: size, backingScale: backingScale, typography: typography)
        HStack(spacing: 0) {
            Text("On branch ")
            Text("feature/tabs")
                .foregroundStyle(colors.selectionForeground)
                .background(
                    RoundedRectangle(cornerRadius: preferences.roundedCorners ? 3.5 : 0, style: .continuous).fill(
                        colors.selection))
        }
        .font(Font(font)).lineLimit(1).frame(height: metrics.cell.height)
        .settingsPreviewBox(colors)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Selection preview: highlighted terminal text.")
        .accessibilityIdentifier("fugue-selection-preview")
    }
}
