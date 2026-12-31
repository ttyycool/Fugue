import SwiftUI
import AppKit

// Settings pages laid out as native grouped forms, in the order, wording and
// tooltips of installed reference version 0.1.0 (1758) (apps/macos/Tests/FugueTests/Fixtures/reference-1758).

// SettingsNavigationRow, SettingsSectionHeader, SettingsLabel, SettingsCapsuleButtonStyle,
// SettingsSubtitledRow and SettingsStepperField are in FugueSettingsUI (SettingsFormPrimitives.swift).

struct InterfaceSettingsForm: View {
    /// Redraws when the interface language changes (`L()` reads it outside SwiftUI).
    @Environment(\.locale) private var interfaceLocale
    @ObservedObject var model: WorkspaceModel
    @ObservedObject var navigation: SettingsNavigation
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var iconLimit: Int { model.tabStyle.isSidebar ? 3 : 5 }

    var body: some View {
        Form {
            appearance
            tabs
            window
            panes
            gestures
            animation
            appIcon
            language
            Section {
                Toggle("Show window on launch", isOn: $model.showWindowOnLaunch).accessibilityIdentifier("fugue-show-window-on-launch")
                Toggle(L("Keep running after the last window closes"), isOn: $model.keepRunningAfterLastWindowClosed)
                    .accessibilityIdentifier("fugue-keep-running-after-last-window-closed")
            }.id("startup")
            updates
        }
        .formStyle(.grouped)
    }

    private var renderTheme: TerminalTheme { TerminalTheme(dark: model.dark, theme: model.theme, interface: model.interfaceAppearance) }
    /// Build 1853 draws the card headings and unselected card labels in the theme's
    /// secondary colour ((110,104,123) in Lavender Postcard), 12 pt semibold headings.
    private var cardSecondary: Color? { model.interfaceAppearance.tintWithTheme ? renderTheme.secondary : nil }
    private func cardHeading(_ title: String) -> some View {
        Text(L(title)).font(.system(size: 12, weight: .semibold))
            .foregroundStyle(cardSecondary.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.secondary))
            .accessibilityAddTraits(.isHeader)
    }

    private var appearance: some View {
        Section(header: SettingsSectionHeader("Appearance")) {
            HStack(alignment: .top, spacing: 17) {
                VStack(alignment: .leading, spacing: 10) {
                    cardHeading("Color scheme")
                    HStack(spacing: 12.5) {
                        ForEach(WorkspaceColorScheme.allCases, id: \.self) { value in
                            SettingsChoiceCard(label: value.rawValue.capitalized, selected: model.colorScheme == value, kind: .scheme(value), dark: model.dark,
                                               light: model.schemeArtPalette(dark: false), night: model.schemeArtPalette(dark: true), secondary: cardSecondary) { model.colorScheme = value }
                                .help(value.rawValue.capitalized)
                                .accessibilityIdentifier("fugue-color-scheme-" + value.rawValue)
                        }
                    }
                }.accessibilityElement(children: .contain).accessibilityLabel("Color scheme")
                Divider()
                VStack(alignment: .leading, spacing: 10) {
                    cardHeading("Interface style")
                    HStack(spacing: 12.5) {
                        ForEach(WorkspaceInterfaceAppearance.Style.allCases, id: \.self) { value in
                            SettingsChoiceCard(label: value.label, selected: model.interfaceAppearance.style == value, kind: .style(value), dark: model.dark,
                                               secondary: cardSecondary, classicFill: model.interfaceAppearance.tintWithTheme ? renderTheme.windowSurface : nil) { model.interfaceAppearance.style = value }
                                .help(value.label)
                        }
                    }
                }.accessibilityElement(children: .contain).accessibilityLabel("Interface style").accessibilityIdentifier("fugue-interface-style")
            }.padding(.leading, 5).padding(.top, 1).fixedSize(horizontal: false, vertical: true)
            Toggle("Tint with theme", isOn: $model.interfaceAppearance.tintWithTheme).accessibilityIdentifier("fugue-interface-tint")
            if model.interfaceAppearance.isGlass {
                Toggle("Use glass for panes", isOn: $model.interfaceAppearance.paneGlass)
                    .help("Pane background colors ignore the theme when Glass is active.")
                    .accessibilityIdentifier("fugue-interface-pane-glass")
            }
        }.id("appearance")
    }

    private var tabs: some View {
        Section(header: SettingsSectionHeader("Tabs")) {
            HStack {
                Text("Tab style")
                Spacer(minLength: 8)
                IconSegmentedPicker(label: "Tab style", options: WorkspaceTabStyle.allCases.map {
                    ($0, $0.label, $0 == .above ? "rectangle.topthird.inset.filled" : $0 == .left ? "sidebar.left" : "sidebar.right")
                }, selection: $model.tabStyle, widths: [79, 94, 102]).fixedSize().controlSize(.large)
            }.frame(height: 30).padding(.top, -4).padding(.bottom, 0)
            if !model.tabStyle.isSidebar {
                Toggle("Fill available space", isOn: $model.localPreferences.fillAvailableTabSpace).accessibilityIdentifier("fugue-fill-tab-space")
            }
            LabeledContent("Show tab icons") {
                HStack(spacing: 8) {
                    TickSlider(value: Binding(get: { Double(min(model.tabIcons.maximumIcons, iconLimit)) }, set: { model.tabIcons.maximumIcons = Int($0.rounded()) }),
                               range: 0...Double(iconLimit), label: "Show tab icons", identifier: "fugue-tab-icon-count")
                        .frame(width: 160, height: 18)
                    Text(String(min(model.tabIcons.maximumIcons, iconLimit))).monospacedDigit().foregroundStyle(.secondary).frame(width: 9)
                }
            }.help(model.tabStyle.isSidebar ? "Show up to three pane icons in vertical tabs." : "Show up to five pane icons in horizontal tabs.")
            Picker("Use color for tab icons", selection: $model.tabIcons.colorMode) {
                ForEach(TabIconColorMode.allCases, id: \.self) { Text(L($0.label)).tag($0) }
            }.accessibilityIdentifier("fugue-tab-icon-colors")
            Picker("Shell icon theme", selection: $model.shellIconTheme) {
                ForEach(ShellIconTheme.allCases) { Text(L($0.label)).tag($0) }
            }.accessibilityIdentifier("fugue-shell-icon-theme")
        }.id("tabs")
    }

    private var window: some View {
        Section {
            LabeledContent("Sidebar text size") {
                // Build 1853: the slider, then "System" until it is moved, then a reset button.
                HStack(spacing: 8) {
                    TickSlider(value: Binding(get: { Double(model.sidebarTextSize) }, set: { model.sidebarTextPointSize = SidebarTextSize.clamped($0) }),
                               range: SidebarTextSize.range, label: "Sidebar text size", identifier: "fugue-sidebar-text-size",
                               valueDescription: model.sidebarTextPointSize == nil ? "System" : String(Int(model.sidebarTextSize)))
                        .frame(width: 160, height: 18)
                    if model.sidebarTextPointSize == nil {
                        Text("System").foregroundStyle(.secondary)
                    } else {
                        Button { model.sidebarTextPointSize = nil } label: { Image(systemName: "arrow.counterclockwise") }
                            .buttonStyle(.borderless)
                            .help("Use the Sidebar icon size from System Settings › Appearance.")
                            .accessibilityLabel("Use the Sidebar icon size from System Settings › Appearance.")
                    }
                }
            }.help("Sets the size of session and tab titles in the sidebar. Until you move it, the sidebar follows the Sidebar icon size in System Settings › Appearance.")
            Toggle("Preserve width when resizing sidebar", isOn: $model.preservesWindowWidthOnSidebarToggle)
                .help("Keeps the window width unchanged when showing or hiding the sidebar. Full-screen and maximized windows always keep their width.")
                .accessibilityIdentifier("fugue-preserve-sidebar-width")
            Picker("Use a gesture to toggle the sidebar", selection: $model.sidebarSwipeMode) {
                Text(L(SidebarSwipeMode.swipe.label)).tag(SidebarSwipeMode.swipe)
                Text(L(SidebarSwipeMode.optionSwipe.label)).tag(SidebarSwipeMode.optionSwipe)
                Divider()
                Text(L(SidebarSwipeMode.off.label)).tag(SidebarSwipeMode.off)
            }
            .disabled(!model.localPreferences.usesTrackpadGestures)
            .help(model.localPreferences.usesTrackpadGestures ? "" : "Turned off by Use trackpad gestures under Gestures.")
            .accessibilityIdentifier("fugue-sidebar-swipe-mode")
        } header: { SettingsSectionHeader("Window") } footer: {
            Text("Hold the ⌥ key to scroll content sideways, such as long lines in a terminal.")
                .font(.system(size: 10)).foregroundStyle(.secondary)
        }.id("window")
    }

    private var panes: some View {
        Section(header: SettingsSectionHeader("Panes")) {
            HStack {
                Text("Pane style")
                Spacer(minLength: 8)
                IconSegmentedPicker(label: "Pane style", options: WorkspacePaneStyle.allCases.map {
                    ($0, $0.label, $0 == .comfortable ? "square.grid.2x2" : "squareshape.split.2x2")
                }, selection: $model.paneStyle, widths: [116, 95]).fixedSize().controlSize(.large)
            }.frame(height: 30).padding(.top, -4).padding(.bottom, 0)
            Toggle("Show pane headers", isOn: $model.showsPaneHeaders)
                .help("Pane headers are always shown when the vertical sidebar is hidden or positioned on the right.")
            Toggle("Match program backgrounds", isOn: $model.localPreferences.matchProgramBackgrounds)
                .help("Colors a pane and its header with the background a full-screen program such as an editor paints. Works when the terminal padding color extends.")
                .accessibilityIdentifier("fugue-match-program-backgrounds")
            SettingsNavigationRow(title: "Customize pane behavior", help: "Opens Pane Behavior settings", identifier: "fugue-customize-pane-behavior") {
                navigation.selectPaneBehavior()
            }
        }.id("panes")
    }

    private var gestures: some View {
        Section(header: SettingsSectionHeader("Gestures")) {
            SettingsSubtitledRow(title: "Use trackpad gestures", subtitle: "Pinch to zoom panes and swipe to toggle the sidebar", subtitleSize: 11, spacing: 2) {
                Toggle("Use trackpad gestures", isOn: $model.localPreferences.usesTrackpadGestures).labelsHidden().accessibilityIdentifier("fugue-trackpad-gestures")
            }
        }.id("gestures")
    }

    private var animation: some View {
        Section {
            HStack {
                Text("Animation style")
                Spacer(minLength: 8)
                IconSegmentedPicker(label: "Animation style", options: WorkspaceAnimationStyle.allCases.map { ($0, $0.label, nil) },
                                    selection: $model.animationStyle, widths: [62, 61, 36]).fixedSize().controlSize(.large)
            }.frame(height: 30).padding(.top, -4).padding(.bottom, 0)
                .help("Snappy settles quickly without bouncing. Natural springs with a slight overshoot. Off moves panes and the sidebar at once.")
        } header: { SettingsSectionHeader("Animation") } footer: {
            if reduceMotion {
                Text("Animations are disabled by the Reduce Motion option in System Settings.").font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }.id("animation")
    }

    /// Style the language section like the other settings sections.
    private var language: some View {
        Section {
            Picker("Language", selection: $model.language) {
                Text(L(AppLanguage.system.label)).tag(AppLanguage.system)
                Divider()
                Text(L(AppLanguage.english.label)).tag(AppLanguage.english)
                Text(L(AppLanguage.simplifiedChinese.label)).tag(AppLanguage.simplifiedChinese)
            }.accessibilityIdentifier("fugue-language")
        } header: { SettingsSectionHeader("Language") } footer: {
            Text("Menus, Settings, the command palette and search use this language. System follows the first language in System Settings › General › Language & Region.")
                .font(.system(size: 10)).foregroundStyle(.secondary)
        }.id("language")
    }

    private var appIcon: some View {
        Section(header: SettingsSectionHeader("App Icon")) {
            HStack(spacing: 11.5) {
                ForEach(AppIconChoice.allCases) { choice in
                    AppIconChoiceCard(choice: choice, selected: model.appIcon == choice, dark: model.dark, secondary: cardSecondary) { model.appIcon = choice }
                }
            }.accessibilityElement(children: .contain).accessibilityLabel("App icon").padding(.leading, 5).padding(.vertical, 4)
            Picker("Show app icon", selection: $model.appIconVisibility) {
                ForEach(AppIconVisibility.allCases) { Text(L($0.label)).tag($0) }
            }
            .help("With Menu bar only, the Dock icon is hidden only while all Fugue windows are closed.")
            .accessibilityIdentifier("fugue-app-icon-visibility")
        }.id("app-icon")
    }

    private var updates: some View {
        UpdatesSettingsSection(model: model, updater: FugueAppUpdater.shared)
            .id("updates")
    }
}

private struct UpdatesSettingsSection: View {
    @Environment(\.locale) private var interfaceLocale
    @ObservedObject var model: WorkspaceModel
    @ObservedObject var updater: FugueAppUpdater

    var body: some View {
        Section {
            Picker("Automatic updates", selection: $model.updateAutomation) {
                ForEach(AppUpdateAutomation.allCases) { mode in
                    Text(L(mode.label)).tag(mode)
                }
            }
            .accessibilityIdentifier("fugue-update-automation")
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("Software update"))
                    Text(statusSubtitle)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer(minLength: 8)
                actionButton
            }
        } header: {
            SettingsSectionHeader("Updates")
        } footer: {
            Text(L(model.updateAutomation.detail))
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
        }
    }

    private var statusSubtitle: String {
        switch updater.phase {
        case .checking:
            return L("Checking for updates")
        case .upToDate(let v, let b):
            return L("Fugue Is Up to Date") + " — " + L(format: "Version %@ (%@)", v, b)
        case .available(let v, let b, _):
            return L("Fugue Update Available") + " — " + L(format: "Version %@ (%@)", v, b)
        case .pausedNetwork(let reason, _, _):
            return L(reason.subtitle)
        case .downloading:
            return L("Downloading update")
        case .preparing:
            return L("Preparing update")
        case .readyToInstall:
            return L("Restart to Update Fugue") + " — " + L("Your terminal tabs won't be lost")
        case .installing:
            return L("Installing update")
        case .error(let msg, _):
            return msg
        case .idle:
            return L(format: "Version %@ (%@)", updater.currentShortVersion, updater.currentBuildNumber)
        }
    }

    @ViewBuilder
    private var actionButton: some View {
        switch updater.phase {
        case .available:
            Button(L("Download Update")) { updater.downloadUpdate() }
                .accessibilityIdentifier("fugue-settings-update-action")
        case .pausedNetwork:
            Button(L("Continue Download")) { updater.continueDownload() }
                .accessibilityIdentifier("fugue-settings-update-action")
        case .readyToInstall:
            Button(L("Relaunch to Update")) { _ = updater.installUpdateNow() }
                .accessibilityIdentifier("fugue-settings-update-action")
        case .error:
            Button(L("Retry")) { updater.retry() }
                .accessibilityIdentifier("fugue-settings-update-action")
        default:
            Button(L("Check for Updates")) { updater.checkForUpdates() }
                .disabled(updater.phase.isBusy)
                .accessibilityIdentifier("fugue-settings-check-updates")
        }
    }
}

/// Build 1853's app icon cards: the icons sit on the Settings wallpaper tile (59.5 pt tall,
/// 12 pt corners); Default — Dynamic is a 216 pt tile showing the light, dark and clear
/// looks, the others 108 pt with one 40 pt icon. The label reads "Default" plus
/// " — Dynamic" in the secondary colour.
private struct AppIconChoiceCard: View {
    /// Redraws when the interface language changes (`L()` reads it outside SwiftUI).
    @Environment(\.locale) private var interfaceLocale
    let choice: AppIconChoice
    let selected: Bool
    let dark: Bool
    var secondary: Color?
    let choose: () -> Void
    private func icon(_ image: NSImage?) -> some View {
        Group {
            if let image { Image(nsImage: image).resizable().interpolation(.high) } else { Image(systemName: "app").resizable() }
        }.frame(width: 40, height: 40)
    }
    var body: some View {
        Button(action: choose) {
            VStack(spacing: 6) {
                ZStack {
                    if let wallpaper = SettingsArt.image("InterfaceChoice", dark: dark) { Image(nsImage: wallpaper).resizable().scaledToFill() }
                    else { LinearGradient(colors: [.cyan, .blue], startPoint: .topLeading, endPoint: .bottomTrailing) }
                    if choice == .dynamic {
                        HStack(spacing: 11) {
                            icon(AppIconChoice.bright.image)
                            icon(AppIconChoice.twilight.image)
                            icon(AppIconChoice.bright.image).saturation(0).brightness(0.25).opacity(0.85)
                        }
                    } else {
                        icon(choice.image)
                    }
                }
                .frame(width: choice == .dynamic ? 216 : 108, height: 59.5)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay { if selected { RoundedRectangle(cornerRadius: 15.5, style: .continuous).stroke(.tint, lineWidth: 1.75).padding(-2.875) } }
                label
            }.contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(choice.label)
        .accessibilityLabel(choice.label)
        .accessibilityValue(selected ? "Selected" : "Not selected")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
    private var secondaryStyle: AnyShapeStyle { secondary.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.secondary) }
    @ViewBuilder private var label: some View {
        if choice == .dynamic {
            (Text(L("Default")).fontWeight(selected ? .semibold : .regular) + Text(" — " + L("Dynamic")).foregroundStyle(secondaryStyle))
                .font(.system(size: 11)).foregroundStyle(selected ? AnyShapeStyle(.primary) : secondaryStyle).lineLimit(1)
        } else {
            Text(L(choice.label)).font(.system(size: 11, weight: selected ? .semibold : .regular))
                .foregroundStyle(selected ? AnyShapeStyle(.primary) : secondaryStyle).lineLimit(1)
        }
    }
}

struct PaneBehaviorSettingsForm: View {
    /// Redraws when the interface language changes (`L()` reads it outside SwiftUI).
    @Environment(\.locale) private var interfaceLocale
    @ObservedObject var model: WorkspaceModel

    private func behavior(_ update: @escaping (inout PaneBehaviorPreferences, Bool) -> Void, get: @escaping (PaneBehaviorPreferences) -> Bool) -> Binding<Bool> {
        Binding(get: { get(model.paneBehavior) }, set: { value in var next = model.paneBehavior; update(&next, value); model.setPaneBehavior(next) })
    }
    private func padding(_ keyPath: WritableKeyPath<TerminalPaddingPreferences, Double>) -> Binding<Double> {
        Binding(get: { model.terminalPadding[keyPath: keyPath] }, set: { var next = model.terminalPadding; next[keyPath: keyPath] = TerminalPaddingPreferences.range.clamp($0); model.terminalPadding = next })
    }

    var body: some View {
        Form {
            Section {
                LabeledContent("Padding") {
                    HStack(spacing: 8) {
                        PaddingField(symbol: "arrow.left.and.right", label: "Horizontal padding in points", value: padding(\.horizontal))
                        PaddingField(symbol: "arrow.up.and.down", label: "Vertical padding in points", value: padding(\.vertical))
                    }
                }
                Picker("Color", selection: Binding(get: { model.terminalPadding.color }, set: { var next = model.terminalPadding; next.color = $0; model.terminalPadding = next })) {
                    ForEach(TerminalPaddingColor.allCases, id: \.self) { Text(L($0.label)).tag($0) }
                }.accessibilityIdentifier("fugue-padding-color")
            } footer: {
                Text("Y also sets the space above the text when pane headers are hidden. Background uses the pane background. Extend carries edge-cell backgrounds into the padding when appropriate. Extend Always extends them without those checks.")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            }.id("padding")
            Section(header: SettingsSectionHeader("Active Pane")) {
                Toggle("Highlight active pane edges", isOn: behavior({ $0.highlightActivePane = $1 }, get: \.highlightActivePane))
                    .help("Highlights the edges of the focused pane. The highlight follows focus between panes.")
                    .accessibilityIdentifier("fugue-highlight-active-pane")
                if model.paneBehavior.highlightActivePane { highlightOptions }
            }.id("active-pane")
            Section {
                Picker("Fade inactive panes", selection: Binding(get: { model.inactivePaneFade }, set: { model.setInactivePaneFade($0) })) {
                    ForEach(InactivePaneFade.allCases, id: \.self) { Text(L($0.label)).tag($0) }
                }.accessibilityIdentifier("fugue-inactive-pane-fade")
                Toggle("Fade panes for inactive windows", isOn: Binding(get: { model.fadeInactiveWindows }, set: { model.setFadeInactiveWindows($0) }))
                    .help("Uses inactive-window styles while respecting the Fade inactive panes choice. When off, panes look the same whether or not their window is active.")
                    .accessibilityIdentifier("fugue-fade-inactive-windows")
            }
            Section(header: SettingsSectionHeader("Splits & Focus")) {
                Toggle("Autobalance splits", isOn: Binding(get: { model.autobalanceSplits }, set: { model.setAutobalanceSplits($0) }))
                    .help("Evens out a tab's panes when one opens or closes. Dragged dividers stay put.")
                    .accessibilityIdentifier("fugue-autobalance-splits")
                Toggle("Focus follows mouse", isOn: behavior({ $0.focusFollowsMouse = $1 }, get: \.focusFollowsMouse))
                    .help("Focuses a pane when you move the pointer over it, without clicking.")
                    .accessibilityIdentifier("fugue-focus-follows-mouse")
            }.id("splits-focus")
        }
        .formStyle(.grouped)
        .accessibilityIdentifier("fugue-pane-behavior-settings")
    }

    @ViewBuilder private var highlightOptions: some View {
        Picker("Color", selection: Binding(get: { model.paneBehavior.highlightColor }, set: { var next = model.paneBehavior; next.highlightColor = $0; model.setPaneBehavior(next) })) {
            ForEach(ActivePaneHighlightColor.allCases, id: \.self) { Text(L($0.label)).tag($0) }
        }.accessibilityIdentifier("fugue-active-pane-highlight-color")
        if model.paneBehavior.highlightColor == .custom {
            ColorPicker("Custom color", selection: Binding(
                get: { Color(hex: model.paneBehavior.customRGB) },
                set: { newColor in
                    guard let srgb = NSColor(newColor).usingColorSpace(.sRGB) else { return }
                    var next = model.paneBehavior
                    next.customHighlightHex = String(format: "#%02X%02X%02X", Int((min(1, max(0, srgb.redComponent)) * 255).rounded()),
                                                     Int((min(1, max(0, srgb.greenComponent)) * 255).rounded()), Int((min(1, max(0, srgb.blueComponent)) * 255).rounded()))
                    model.setPaneBehavior(next)
                }), supportsOpacity: false).accessibilityIdentifier("fugue-active-pane-highlight-custom-color")
        }
        Picker("Transition", selection: Binding(get: { model.paneBehavior.highlightAnimation }, set: { var next = model.paneBehavior; next.highlightAnimation = $0; model.setPaneBehavior(next) })) {
            ForEach(ActivePaneHighlightAnimation.allCases, id: \.self) { Text(L($0.label)).tag($0) }
        }.accessibilityIdentifier("fugue-active-pane-highlight-animation")
    }
}

/// Build 1853's padding field: one bordered 76 × 23 pt field, the axis glyph at its
/// leading edge and the value left-aligned after it.
private struct PaddingField: View {
    let symbol: String
    let label: String
    @Binding var value: Double
    @Environment(\.settingsInk) private var ink
    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: symbol).font(.system(size: 11)).foregroundStyle(.secondary)
            TextField(label, value: $value, format: .number.precision(.fractionLength(0)))
                .textFieldStyle(.plain).multilineTextAlignment(.leading).labelsHidden()
        }
        .padding(.horizontal, 8).frame(width: 76, height: 23)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(ink.field ?? Color(nsColor: .textBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(.primary.opacity(0.21), lineWidth: 1))
        .accessibilityElement(children: .combine).accessibilityLabel(label)
    }
}

/// Regular, bold and italic sample lines as in the typography preview.
struct TypographyPreview: View {
    let typography: TerminalTypography
    let size: CGFloat
    let backingScale: CGFloat
    let colors: SettingsPreviewColors
    var body: some View {
        let base = typography.renderingFont(size: size)
        let advance = ("M" as NSString).size(withAttributes: [.font: base]).width
        let kerning = typography.spacingPoints(advance: advance, backingScale: backingScale)
        let metrics = TerminalMetrics(fontSize: size, backingScale: backingScale, typography: typography)
        let bold = NSFontManager.shared.convert(base, toHaveTrait: .boldFontMask)
        let italic = NSFontManager.shared.convert(base, toHaveTrait: .italicFontMask)
        VStack(alignment: .leading, spacing: 0) {
            (Text("~/fugue ") + Text(Image(systemName: "arrow.triangle.branch")) + Text(" main $ swift build && swift test")).font(Font(base)).kerning(kerning).frame(height: metrics.cell.height)
            Text("main.swift:4: warning: 'run() -> Bool' is deprecated").font(Font(base)).kerning(kerning).frame(height: metrics.cell.height)
            (Text("Build complete! ").font(Font(typography.boldItalic.drawsBold ? bold : base)).bold(typography.boldItalic.drawsBold && typography.boldItalic.fakesMissingStyles)
             + Text("(1.24 sec)").font(Font(typography.boldItalic.drawsItalic ? italic : base)).italic(typography.boldItalic.drawsItalic && typography.boldItalic.fakesMissingStyles))
                .kerning(kerning).frame(height: metrics.cell.height)
        }
        .lineLimit(1).truncationMode(.tail)
        .settingsPreviewBox(colors)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Typography preview: regular, bold, and italic terminal text.")
    }
}

/// The selected cursor shape at a sample prompt.
private struct CursorPreview: View {
    let style: TerminalCursorStyle
    let typography: TerminalTypography
    let size: CGFloat
    let colors: SettingsPreviewColors
    var body: some View {
        let font = typography.renderingFont(size: size)
        let width = ("M" as NSString).size(withAttributes: [.font: font]).width
        HStack(spacing: 0) {
            Text("~/fugue $ ").font(Font(font))
            ZStack(alignment: .bottomLeading) {
                switch style {
                case .bar: Rectangle().fill(.tint).frame(width: 2, height: size * 1.25)
                case .underline: Rectangle().fill(.tint).frame(width: width, height: 2)
                default: Rectangle().fill(.tint).frame(width: width, height: size * 1.25)
                }
            }.frame(width: width, height: size * 1.25, alignment: .bottomLeading)
            Spacer()
        }
        .settingsPreviewBox(colors)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Cursor preview: the selected cursor at a terminal prompt.")
    }
}

struct TerminalSettingsForm: View {
    /// Redraws when the interface language changes (`L()` reads it outside SwiftUI).
    @Environment(\.locale) private var interfaceLocale
    @ObservedObject var model: WorkspaceModel
    @ObservedObject var navigation: SettingsNavigation

    var body: some View {
        Form {
            typography
            colors
            cursor
            keyboard
            scrolling
            resizing
            selection
            links
            pathBrowser
            titles
            shell
            restore
        }
        .formStyle(.grouped)
    }

    private var currentFont: NSFont { model.typography.font(size: model.fontSize) }
    private var previewColors: SettingsPreviewColors {
        SettingsPreviewColors(dark: model.dark, theme: model.theme, selection: model.selectionPreferences, colors: model.terminalColors)
    }
    private var typography: some View {
        let font = currentFont
        return Section(header: SettingsSectionHeader("Typography")) {
            // Build 1853 puts each preview in the same row as the control under it (12 pt
            // apart, no separator).
            VStack(alignment: .leading, spacing: 12) {
                TypographyPreview(typography: model.typography, size: model.fontSize, backingScale: model.backingScale, colors: previewColors)
                HStack(spacing: 12) {
                    Text("Terminal font")
                    Spacer(minLength: 8)
                    Text(font.familyName ?? font.fontName).font(Font(NSFont(name: font.fontName, size: 13) ?? font))
                    InstalledFontFamilyPicker(label: "Choose...", identifier: "fugue-font-choose", prefix: "fugue-font", selected: font.familyName) { family in
                        model.typography = TerminalFontCatalog.choosing(family, current: model.typography)
                    }
                }
            }.padding(.bottom, -6)
            HStack(spacing: 6) {
                Text("Font size")
                Spacer(minLength: 8)
                SettingsStepperField(label: "Font size", value: Binding(get: { Double(model.fontSize) }, set: { model.fontSize = CGFloat($0.rounded()) }),
                                     range: WorkspaceModel.fontSizeRange, identifier: "fugue-font-size")
                Text("pt").foregroundStyle(.secondary)
            }.frame(minHeight: 24).padding(.vertical, -1)
            Picker("Style", selection: $model.typography.postScriptName) {
                ForEach(TerminalFontCatalog.faces(family: font.familyName ?? "Menlo")) { face in Text(L(face.label)).tag(face.id) }
            }.accessibilityIdentifier("fugue-font-style")
            SettingsNavigationRow(title: "Advanced", help: "Opens Advanced Font Settings", identifier: "fugue-font-advanced") { navigation.selectAdvancedFont() }
        }.id("typography")
    }

    private var colors: some View {
        Section(header: SettingsSectionHeader("Colors")) {
            SettingsSubtitledRow(title: "Improve text contrast", subtitle: "Adjust unreadable text against its background.", subtitleSize: 10, spacing: 4) {
                Toggle("Improve text contrast", isOn: Binding(get: { model.effectiveTextContrast }, set: { model.improveTextContrast = $0 })).labelsHidden().disabled(model.terminalColors.forceThemePalette) .help("Included automatically when Force theme palette for text is enabled.") .accessibilityIdentifier("fugue-improve-contrast")
            }
            SettingsSubtitledRow(title: "Force theme palette for text", subtitle: "Map text colors to the nearest theme color.", subtitleSize: 10, spacing: 4) {
                Toggle("Force theme palette for text", isOn: $model.terminalColors.forceThemePalette).labelsHidden().help("Map text colors to the nearest theme color.") .accessibilityIdentifier("fugue-force-theme-palette")
            }
            SettingsSubtitledRow(title: "Use Display P3 color space", subtitle: "Read theme and program colors as wide-gamut Display P3.", subtitleSize: 10, spacing: 4) {
                Toggle("Use Display P3 color space", isOn: $model.terminalColors.useDisplayP3).labelsHidden().help("Read theme and program colors as wide-gamut Display P3.") .accessibilityIdentifier("fugue-display-p3")
            }
        }.id("colors")
    }

    private var cursor: some View {
        Section(header: SettingsSectionHeader("Cursor")) {
            VStack(alignment: .leading, spacing: 12) {
                CursorPreview(style: model.terminalBehavior.cursor.style, typography: model.typography, size: model.fontSize, colors: previewColors)
                HStack {
                    Text("Cursor style")
                    Spacer(minLength: 8)
                    Picker("Cursor style", selection: $model.terminalBehavior.cursor.style) {
                        ForEach(TerminalCursorStyle.allCases, id: \.self) { Text(L($0.label)).tag($0) }
                    }.labelsHidden().fixedSize().accessibilityIdentifier("fugue-cursor-style")
                }
            }.padding(.bottom, -2)
            Picker("Blink speed", selection: $model.terminalBehavior.cursor.blinkSpeed) {
                Text("Off").tag(TerminalBlinkSpeed.off)
                Divider()
                ForEach([TerminalBlinkSpeed.slow, .normal, .fast], id: \.self) { Text(L($0.label)).tag($0) }
                Divider()
                Text("Custom").tag(TerminalBlinkSpeed.custom)
            }.accessibilityIdentifier("fugue-cursor-blink-speed")
            // Build 1853 shows the interval only while Blink speed is Custom.
            if model.terminalBehavior.cursor.blinkSpeed == .custom {
                HStack(spacing: 6) {
                    Text("Blink interval")
                    Spacer(minLength: 8)
                    SettingsStepperField(label: "Blink interval in milliseconds",
                                         value: Binding(get: { Double(model.terminalBehavior.cursor.blinkIntervalMilliseconds) },
                                                        set: { model.terminalBehavior.cursor.blinkIntervalMilliseconds = .init($0.rounded()) }),
                                         range: 1...60_000, step: 50, width: 76, identifier: "fugue-cursor-blink-interval")
                    Text("ms").foregroundStyle(.secondary)
                }.frame(minHeight: 24)
            }
            SettingsSubtitledRow(title: "Force style", subtitle: "Ignore application requests to change cursor shape.", subtitleSize: 10, spacing: 4) {
                Toggle("Force style", isOn: $model.terminalBehavior.cursor.forceStyle).labelsHidden().help("Ignore application requests to change cursor shape.") .accessibilityIdentifier("fugue-cursor-force-style")
            }
            SettingsSubtitledRow(title: "Cursor shaders", subtitle: "Draw a trail shader behind terminal cursors.", subtitleSize: 10, spacing: 4) {
                Toggle("Cursor shaders", isOn: $model.cursorShadersEnabled).labelsHidden().help("Draw a trail shader behind terminal cursors.").accessibilityIdentifier("fugue-cursor-shaders")
            }
            if model.cursorShadersEnabled {
                Picker("Cursor shader", selection: $model.cursorShader) {
                    ForEach(CursorShaderChoice.allCases, id: \.self) { choice in
                        Text(L(choice.label)).tag(choice)
                    }
                }.accessibilityIdentifier("fugue-cursor-shader")
            }
        }.id("cursor")
    }

    private var keyboard: some View {
        Section {
            Toggle("Show key sequence hints", isOn: $model.terminalInput.showKeySequenceHints).accessibilityIdentifier("fugue-key-sequence-hints")
            Picker("Option key", selection: $model.terminalInput.optionKey) {
                ForEach(TerminalOptionKey.allCases, id: \.self) { Text(L($0.label)).tag($0) }
            }.accessibilityIdentifier("fugue-option-key")
        } header: { SettingsSectionHeader("Keyboard") } footer: {
            Text("Automatic sends Alt on U.S. layouts and types special keys elsewhere. Applies to all terminals on this Mac.")
                .font(.system(size: 10)).foregroundStyle(.secondary)
        }.id("keyboard")
    }

    private var scrolling: some View {
        Section {
            Toggle("Smooth scrolling", isOn: $model.terminalInput.smoothScrolling).accessibilityIdentifier("fugue-smooth-scrolling")
            Picker("Scrollback buffer", selection: $model.terminalSession.scrollbackMiB) {
                ForEach(TerminalSessionPreferences.scrollbackPresetsMiB, id: \.self) { size in
                    Text("\(size) MiB").tag(size)
                }
            }.accessibilityIdentifier("fugue-scrollback-mib")
        } header: { SettingsSectionHeader("Scrolling") } footer: {
            Text("Move through terminal history smoothly with a trackpad or Magic Mouse. Programs that handle scrolling themselves, and scrolling while Find is open, still move by whole lines.")
                .font(.system(size: 10)).foregroundStyle(.secondary)
        }.id("scrolling")
    }

    private var resizing: some View {
        Section(header: SettingsSectionHeader("Resizing")) {
            SettingsSubtitledRow(title: "Smooth terminal resizing", subtitle: "Reflow text on the frame a pane changes size.", subtitleSize: 10, spacing: 4) {
                Toggle("Smooth terminal resizing", isOn: $model.smoothTerminalResizing).labelsHidden().help("Reflow text on the frame a pane changes size.") .accessibilityIdentifier("fugue-smooth-resizing")
            }
        }.id("resizing")
    }

    private var selection: some View {
        Section(header: SettingsSectionHeader("Selection")) {
            VStack(alignment: .leading, spacing: 12) {
                TerminalSelectionPreview(colors: previewColors, preferences: model.selectionPreferences, typography: model.typography, size: model.fontSize, backingScale: model.backingScale)
                HStack {
                    Text("Copy on selection")
                    Spacer(minLength: 8)
                    Toggle("Copy on selection", isOn: $model.selectionPreferences.copyOnSelection).labelsHidden().accessibilityIdentifier("fugue-copy-on-selection")
                }.frame(minHeight: 24)
            }.padding(.bottom, -2)
            Toggle("Play animation on copy", isOn: $model.selectionPreferences.playAnimationOnCopy).accessibilityIdentifier("fugue-play-animation-on-copy")
            Picker("Foreground", selection: $model.selectionPreferences.foreground) {
                ForEach(TerminalSelectionColorSource.allCases, id: \.self) { Text(L($0.label)).tag($0) }
            }.accessibilityIdentifier("fugue-selection-foreground")
            Picker("Background", selection: $model.selectionPreferences.background) {
                ForEach(TerminalSelectionColorSource.allCases, id: \.self) { Text(L($0.label)).tag($0) }
            }.accessibilityIdentifier("fugue-selection-background")
            Toggle("Rounded corners", isOn: $model.selectionPreferences.roundedCorners).accessibilityIdentifier("fugue-selection-rounded-corners")
        }.id("selection")
    }

    private var links: some View {
        Section {
            Picker("Links that open apps", selection: $model.terminalBehavior.applicationLinks) {
                ForEach(ApplicationLinkPolicy.allCases, id: \.self) { Text(L($0.label)).tag($0) }
            }.accessibilityIdentifier("fugue-application-link-policy")
        } header: { SettingsSectionHeader("Links") } footer: {
            Text("Web, mail, and file links open directly. Other links, such as ssh://, launch the app registered for them, and any program in a terminal can print one.")
                .font(.system(size: 10)).foregroundStyle(.secondary)
        }.id("links")
    }

    private var pathBrowser: some View {
        Section {
            Toggle("Show recently used paths", isOn: $model.localPreferences.showRecentPaths).accessibilityIdentifier("fugue-show-recent-paths")
        } header: {
            HStack(spacing: 8) {
                SettingsSectionHeader("Integrated Path Browser")
                Text("⌃⌘I").font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                    .padding(.horizontal, 4).padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.06)))
                    .accessibilityLabel("⌃⌘I")
            }
        } footer: {
            Text("Insert Path types the path of a file or folder at the cursor. Recently used paths are shared by every window on this Mac.")
                .font(.system(size: 10)).foregroundStyle(.secondary)
        }.id("path-browser")
    }

    private var titles: some View {
        Section {
            Toggle("Prefer generated titles", isOn: $model.terminalSession.preferGeneratedTitles).accessibilityIdentifier("fugue-prefer-generated-titles")
        } header: { SettingsSectionHeader("Titles") } footer: {
            Text("Show the running program and its directory instead of titles that shells set. Titles that programs set for themselves, and names you give tabs, still appear.")
                .font(.system(size: 10)).foregroundStyle(.secondary)
        }.id("titles")
    }

    private var shell: some View {
        Section {
            TextField("Startup command", text: $model.terminalSession.startupCommand, prompt: Text("Default login shell"))
                .accessibilityIdentifier("fugue-startup-command")
            if let error = model.terminalSession.commandError {
                Text(error).font(.system(size: 11)).foregroundStyle(.red).accessibilityIdentifier("fugue-startup-command-error")
            }
        } header: { SettingsSectionHeader("Shell") } footer: {
            Text("Executable and arguments. Use quotes to group arguments. Applies to new terminals on this Mac. New tabs and splits use the source terminal's working directory when available. Otherwise, they use your home folder.")
                .font(.system(size: 10)).foregroundStyle(.secondary)
        }.id("shell")
    }

    private var restore: some View {
        Section {
            Toggle("Restore sessions on launch", isOn: Binding(get: { model.restoresSessionsOnLaunch },
                                                               set: { model.restoresSessionsOnLaunch = $0 }))
                .accessibilityIdentifier("fugue-restore-sessions")
        } header: { SettingsSectionHeader("Restore on Launch") } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text("When Fugue quits, it saves its windows, sessions, tabs and splits with each terminal's folder, and reopens them at the next launch. Claude Code, Codex, TRAE, Antigravity and Cursor conversations resume in their terminals.")
                Text("Limits: programs end when Fugue quits, so other commands, servers and scrollback do not come back, and each terminal starts a new shell. A reply in progress is interrupted. Agents restart with the options they were started with, skipping permission prompts included, but without environment variables set for them. Fugue also saves about once a minute while it runs, so after a crash or Force Quit it reopens what was last saved. Web terminal links on Feishu cards stop working after a restart.")
            }
            .font(.system(size: 10)).foregroundStyle(.secondary)
        }.id("restore")
    }
}

struct AdvancedFontSettingsForm: View {
    /// Redraws when the interface language changes (`L()` reads it outside SwiftUI).
    @Environment(\.locale) private var interfaceLocale
    @ObservedObject var model: WorkspaceModel
    var body: some View {
        Form {
            Section {
                // As on the Terminal page, the preview shares a row with the control under it.
                VStack(alignment: .leading, spacing: 12) {
                    TypographyPreview(typography: model.typography, size: model.fontSize, backingScale: model.backingScale,
                                      colors: SettingsPreviewColors(dark: model.dark, theme: model.theme, selection: model.selectionPreferences, colors: model.terminalColors))
                    HStack(spacing: 12) {
                        Text("Character spacing")
                        Spacer(minLength: 0)
                        Button { model.typography.characterSpacing = 0 } label: { Image(systemName: "arrow.counterclockwise") }
                            .buttonStyle(.borderless).disabled(model.typography.characterSpacing == 0)
                            .help("Reset character spacing").accessibilityLabel("Reset character spacing")
                        SettingsStepperField(label: "Character spacing adjustment in pixels", value: $model.typography.characterSpacing,
                                             range: model.typography.spacingRange, width: 62, fractionDigits: 0...2, identifier: "fugue-character-spacing")
                        Picker("Character spacing unit", selection: Binding(get: { model.typography.characterSpacingUnit },
                                                                             set: { model.typography = model.typography.changingUnit($0, size: model.fontSize, backingScale: model.backingScale) })) {
                            ForEach(CharacterSpacingUnit.allCases, id: \.self) { Text(L($0.label)).tag($0) }
                        }.labelsHidden().frame(width: 54)
                    }.frame(minHeight: 24)
                }.padding(.bottom, -6)
                HStack(spacing: 6) {
                    Text("Line height")
                    Spacer(minLength: 8)
                    SettingsStepperField(label: "Line height adjustment in percent", value: $model.typography.lineHeightAdjustment,
                                         range: -50...200, width: 62, fractionDigits: 0...2, identifier: "fugue-line-height")
                    Text("%").foregroundStyle(.secondary)
                }.frame(minHeight: 24).padding(.vertical, -1)
                Toggle("Ligatures", isOn: $model.typography.ligatures).accessibilityIdentifier("fugue-font-ligatures")
                Picker("Bold and italic", selection: $model.typography.boldItalic) {
                    Text(L(FontStyleSynthesis.always.label)).tag(FontStyleSynthesis.always)
                    Text(L(FontStyleSynthesis.ifFontHasThem.label)).tag(FontStyleSynthesis.ifFontHasThem)
                    Divider()
                    ForEach([FontStyleSynthesis.boldOnly, .italicOnly, .neither], id: \.self) { Text(L($0.label)).tag($0) }
                }.accessibilityIdentifier("fugue-font-bold-italic")
            } footer: {
                Text(L(model.typography.boldItalic.detail)).font(.system(size: 10)).foregroundStyle(.secondary)
            }
            Section {
                Toggle("Font smoothing", isOn: $model.typography.fontSmoothing).accessibilityIdentifier("fugue-font-smoothing")
                SettingsSubtitledRow(title: "Fallback fonts", subtitle: "Used in order for characters the terminal font doesn't have.", subtitleSize: 10, spacing: 4) {
                    InstalledFontFamilyPicker(label: "Add…", identifier: "fugue-fallback-add", prefix: "fugue-fallback", selected: nil) { family in
                        let face = TerminalFontCatalog.choosing(family, current: .standard).postScriptName
                        model.typography.fallbackPostScriptNames.append(face)
                    }.disabled(model.typography.fallbackPostScriptNames.count >= 16)
                }
                ForEach(Array(model.typography.fallbackPostScriptNames.enumerated()), id: \.element) { index, name in
                    HStack {
                        Text(NSFont(name: name, size: 12)?.displayName ?? name).lineLimit(1)
                        Spacer()
                        Button { move(name, by: -1) } label: { Image(systemName: "chevron.up") }
                            .buttonStyle(.borderless).disabled(index == 0).accessibilityLabel("Move fallback \(name) up")
                        Button { move(name, by: 1) } label: { Image(systemName: "chevron.down") }
                            .buttonStyle(.borderless).disabled(index + 1 == model.typography.fallbackPostScriptNames.count).accessibilityLabel("Move fallback \(name) down")
                        Button { model.typography.fallbackPostScriptNames.removeAll { $0 == name } } label: { Image(systemName: "minus") }
                            .buttonStyle(.borderless).accessibilityLabel("Remove fallback \(name)")
                    }
                }
            }
        }
        .formStyle(.grouped)
        .accessibilityIdentifier("fugue-advanced-font-settings")
    }
    private func move(_ name: String, by offset: Int) {
        guard let current = model.typography.fallbackPostScriptNames.firstIndex(of: name),
              model.typography.fallbackPostScriptNames.indices.contains(current + offset) else { return }
        model.typography.fallbackPostScriptNames.swapAt(current, current + offset)
    }
}

/// A native segmented control whose segments show an SF Symbol and a title,
/// as the Tab style control does (SwiftUI's segmented style drops images).
/// Build 1853's stepped Settings slider: a 4 pt track, tick dots below it, and a narrow
/// 9.5 × 18 pt white knob (AppKit and SwiftUI draw a wide oval knob instead). Inactive
/// windows fill the track in grey, the key window in the accent colour.
struct TickSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    let label: String
    let identifier: String
    var valueDescription: String? = nil
    @Environment(\.controlActiveState) private var activeState
    @Environment(\.isEnabled) private var enabled
    private let inset: CGFloat = 4.75
    var body: some View {
        GeometryReader { geometry in
            let width = max(1, geometry.size.width - inset * 2)
            let steps = max(1, Int((range.upperBound - range.lowerBound).rounded()))
            let fraction = CGFloat((min(max(value, range.lowerBound), range.upperBound) - range.lowerBound) / (range.upperBound - range.lowerBound))
            let knobX = inset + width * fraction
            ZStack(alignment: .topLeading) {
                Capsule().fill(Color.black.opacity(0.10)).frame(width: geometry.size.width, height: 4).offset(y: 7)
                Capsule().fill(activeState == .key && enabled ? AnyShapeStyle(.tint) : AnyShapeStyle(Color.black.opacity(0.23)))
                    .frame(width: knobX + 2, height: 4).offset(y: 7)
                ForEach(0...steps, id: \.self) { index in
                    Circle().fill(Color.black.opacity(0.26)).frame(width: 2, height: 2)
                        .offset(x: inset + width * CGFloat(index) / CGFloat(steps) - 1, y: 14)
                }
                Capsule().fill(Color.white)
                    .overlay(Capsule().strokeBorder(Color.black.opacity(0.06), lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.22), radius: 1.5, y: 0.5)
                    .frame(width: 9.5, height: 18).offset(x: knobX - 4.75)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                let position = min(max((drag.location.x - inset) / width, 0), 1)
                let snapped = range.lowerBound + (Double(position) * Double(steps)).rounded()
                if snapped != value { value = snapped }
            })
        }
        .frame(height: 18)
        .opacity(enabled ? 1 : 0.5)
        .accessibilityRepresentation {
            Slider(value: $value, in: range, step: 1) { Text(label) }
        }
        .accessibilityValue(valueDescription.map { Text($0) } ?? Text(String(Int(value))))
        .accessibilityIdentifier(identifier)
    }
}

struct IconSegmentedPicker<Value: Hashable>: NSViewRepresentable {
    let label: String
    let options: [(value: Value, title: String, symbol: String?)]
    @Binding var selection: Value
    /// Segment widths measured from Build 1853, whose large segments are tighter than AppKit's.
    var widths: [CGFloat] = []
    /// the widths fit the English titles; translated titles size themselves (0 = automatic).
    private func segmentWidth(_ index: Int) -> CGFloat {
        Localization.shared.usesChinese || !widths.indices.contains(index) ? 0 : widths[index]
    }
    func makeNSView(context: Context) -> NSSegmentedControl {
        let control = NSSegmentedControl()
        control.segmentCount = options.count
        control.trackingMode = .selectOne
        control.target = context.coordinator
        control.action = #selector(Coordinator.changed(_:))
        control.setAccessibilityLabel(label)
        // the segmented controls are the large size (28 pt segments, 30 pt track).
        control.controlSize = .large
        for (index, option) in options.enumerated() {
            control.setLabel(L(option.title), forSegment: index)
            if let symbol = option.symbol {
                control.setImage(NSImage(systemSymbolName: symbol, accessibilityDescription: nil), forSegment: index)
                control.setImageScaling(.scaleProportionallyDown, forSegment: index)
            }
            control.setToolTip(L(option.title), forSegment: index)
            control.setWidth(segmentWidth(index), forSegment: index)
        }
        return control
    }
    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        context.coordinator.parent = self
        for (index, option) in options.enumerated() where control.label(forSegment: index) != L(option.title) {
            control.setLabel(L(option.title), forSegment: index); control.setToolTip(L(option.title), forSegment: index)
            control.setWidth(segmentWidth(index), forSegment: index)
        }
        if let index = options.firstIndex(where: { $0.value == selection }), control.selectedSegment != index { control.selectedSegment = index }
    }
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    final class Coordinator: NSObject {
        var parent: IconSegmentedPicker
        init(_ parent: IconSegmentedPicker) { self.parent = parent }
        @objc func changed(_ sender: NSSegmentedControl) {
            guard parent.options.indices.contains(sender.selectedSegment) else { return }
            parent.selection = parent.options[sender.selectedSegment].value
        }
    }
}
