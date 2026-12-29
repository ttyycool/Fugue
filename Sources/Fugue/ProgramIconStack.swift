import FugueSettingsUI
import SwiftUI
import AppKit

enum ProgramIconStackGeometry {
    struct Layer: Equatable {
        let index: Int
        let offset, scale, rotation: CGFloat
    }
    static func slotWidth(count: Int, prominent: Bool) -> CGFloat {
        guard count > 0 else { return 0 }
        let index = min(5, count) - 1
        return prominent ? [24, 28, 35, 41, 47][index] : [20, 24, 29, 35, 41][index]
    }
    static func captionSpacing(count: Int, prominent: Bool) -> CGFloat { count > 0 ? (prominent ? (count > 2 ? 4 : 8) : 7) : 0 }
    static func layers(count: Int, prominent: Bool) -> [Layer] {
        let count = min(5, max(0, count))
        return (0..<count).map { index in
            let offset: CGFloat = index == 0 ? 0 : count == 2 ? (prominent ? 6 : 5.5) :
                index == 1 ? (prominent ? 6.5 : 6) : (prominent ? 12.5 : 11) + CGFloat(index - 2) * 6
            let scale: CGFloat = index == 0 ? 1 : count == 2 ? 0.85 : index == 1 ? 0.9 : 0.85
            return Layer(index: index, offset: offset, scale: scale, rotation: index == 0 && count > 1 ? -5 : 0)
        }
    }
}

private struct ObservedProgramTile: View {
    @Environment(\.shellIconTheme) private var environmentShellIconTheme
    @Environment(\.workspaceTheme) private var selectedTheme
    @Environment(\.workspaceInterface) private var interfaceAppearance
    @ObservedObject var pane: TerminalPane
    let side: CGFloat
    let dark: Bool
    let colored: Bool
    var motion = false
    /// Build 1853 cross-fades a tab's tile when its program changes (~90 ms, recorded at 60 fps).
    static let crossFade: Animation = .easeInOut(duration: 0.09)
    var body: some View {
        let program = ProgramIconCatalog.definition(for: pane.tileProgramName)?.id ?? "terminal"
        let theme = TerminalTheme(dark: dark, theme: selectedTheme, interface: interfaceAppearance)
        let resolvedShellTheme = environmentShellIconTheme ?? ShellIconTheme.current
        let shellPalette: ShellIconTheme.Palette? = {
            guard resolvedShellTheme != .standard else { return nil }
            if selectedTheme != nil || environmentShellIconTheme != nil {
                let colors = TerminalTheme(dark: dark, theme: selectedTheme, interface: interfaceAppearance).colors
                return .init(
                    background: colors.background,
                    foreground: colors.foreground,
                    accent: colors.accentSolid,
                    accentForeground: colors.accentOnSolid
                )
            }
            return ShellIconTheme.palettes[dark]
        }()
        ZStack {
            Group {
                // Native artwork includes a one-point rim outside the nominal glyph
                // frame. Keep that bleed separate from layout and hit geometry.
                if let image = ProgramIconCatalog.tile(
                    for: pane.tileProgramName,
                    side: side + 2,
                    dark: dark,
                    colored: colored,
                    shellIconTheme: resolvedShellTheme,
                    shellIconPalette: shellPalette
                ) {
                    Image(nsImage: image).frame(width: side, height: side)
                } else {
                    Image(systemName: "terminal").frame(width: side, height: side)
                }
            }.id(program).transition(.opacity)
        }.commandMark(pane.agentCommand?.name, tile: side, ink: theme.foreground, paper: Color(hex: theme.colors.background))
        .animation(motion ? Self.crossFade : nil, value: program)
    }
}

struct ProgramIconStack: View {
    let panes: [TerminalPane]
    let count: Int
    let dark: Bool
    var prominent = false
    var animation: Animation?
    var preferences = TabIconPreferences.standard
    var selectedTab = true
    var body: some View {
        let side: CGFloat = prominent ? 22 : 18
        let visibleCount = min(count, panes.count, preferences.maximumIcons)
        let layers = ProgramIconStackGeometry.layers(count: visibleCount, prominent: prominent)
        ZStack(alignment: .leading) {
            ForEach(Array(panes.prefix(5).enumerated()), id: \.element.id) { index, pane in
                if index < layers.count {
                    let layer = layers[index]
                    ObservedProgramTile(pane: pane, side: side, dark: dark, colored: preferences.colorMode.usesColor(selectedTab: selectedTab, frontPane: index == 0), motion: animation != nil)
                        .scaleEffect(layer.scale).rotationEffect(.degrees(Double(layer.rotation)))
                        .offset(x: layer.offset).zIndex(-Double(index))
                        .transition(.opacity.combined(with: .scale(scale: 0.85)))
                }
            }
        }.frame(width: ProgramIconStackGeometry.slotWidth(count: visibleCount, prominent: prominent),
                height: prominent ? 24 : 20, alignment: .leading)
            .animation(animation, value: panes.map(\.id))
            .allowsHitTesting(false).accessibilityHidden(true)
    }
}
