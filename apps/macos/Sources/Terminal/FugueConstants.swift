import AppKit

/// Process environment variable keys and wire identifiers shared across Fugue.
enum FugueEnvironment {
    static let socket = "FUGUE_SOCKET"
    static let stateDir = "FUGUE_STATE_DIR"
    static let pane = "FUGUE_PANE"
    static let session = "FUGUE_SESSION"
    static let cli = "FUGUE_CLI"

    /// Wire-protocol terminal creator identifier kept for control/event compatibility.
    static let terminalCreator = "com.superlogical.terminal"
}

/// Canonical built-in theme identifiers used as defaults and editor seeds.
enum ThemeDefaults {
    static let lightID = "lavender-postcard"
    static let darkID = "merino-dark"
    static let lightSeedID = "merino-light"
    static let darkSeedID = "merino-dark"

    static func defaultID(dark: Bool) -> String { dark ? darkID : lightID }
    static func seedID(dark: Bool) -> String { dark ? darkSeedID : lightSeedID }
}

/// Single source of truth for titlebar traffic-light and sidebar-toggle clearance
/// shared by `WorkspaceModel`, `PaneHeaderView`, and `WorkspaceView`.
enum ChromeTitlebarMetrics {
    static let titlebarBandTolerance: CGFloat = 16
    static let toggleClearance: CGFloat = 40
    static let rightToggleTrailingInset: CGFloat = 34
    static let sidebarToggleSize = NSSize(width: 30, height: 26)

    static func trafficLightsClearance(for style: WorkspacePaneStyle) -> CGFloat {
        style == .compact ? 83 : 90
    }

    static func minimumLeadingClearance(style: WorkspacePaneStyle, includeLeftToggle: Bool) -> CGFloat {
        trafficLightsClearance(for: style) + (includeLeftToggle ? toggleClearance : 0)
    }

    static func isInTitlebarBand(headerTopY: CGFloat, style: WorkspacePaneStyle, contentOffset: CGFloat) -> Bool {
        let center = headerTopY + PaneGeometry.headerHeight / 2 + contentOffset
        return abs(center - TabSidebarGeometry.controlsY(style)) < titlebarBandTolerance
    }

    static func leadingInset(
        headerMinX: CGFloat,
        style: WorkspacePaneStyle,
        dragLeading: CGFloat,
        includeLeftToggle: Bool
    ) -> CGFloat {
        let minimum = minimumLeadingClearance(style: style, includeLeftToggle: includeLeftToggle)
        return max(0, minimum - headerMinX - dragLeading)
    }

    static func liveTrailingInset(headerMaxX: CGFloat, containerWidth: CGFloat) -> CGFloat {
        let threshold = containerWidth - toggleClearance
        guard headerMaxX > threshold else { return 0 }
        return max(0, min(rightToggleTrailingInset, headerMaxX - threshold))
    }

    static func staticTrailingInset(headerMaxX: CGFloat, containerWidth: CGFloat) -> CGFloat {
        headerMaxX > containerWidth - toggleClearance ? rightToggleTrailingInset : 0
    }

    static func trafficLightsCenter(paneStyle: WorkspacePaneStyle, tabStyle: WorkspaceTabStyle) -> NSPoint {
        NSPoint(
            x: paneStyle == .compact ? 19 : (tabStyle.isSidebar ? 25 : 23),
            y: tabStyle.isSidebar ? TabSidebarGeometry.controlsY(paneStyle) : (paneStyle == .compact ? 19 : 23)
        )
    }

    static func sidebarToggleOrigin(tabStyle: WorkspaceTabStyle, paneStyle: WorkspacePaneStyle, viewportWidth: CGFloat) -> NSPoint {
        let compact = paneStyle == .compact
        let x: CGFloat = tabStyle == .left
            ? (compact ? 83.75 : 91.75)
            : viewportWidth - (compact ? 34.25 : 40.25)
        return NSPoint(x: x, y: TabSidebarGeometry.controlsY(paneStyle) - sidebarToggleSize.height / 2)
    }
}
