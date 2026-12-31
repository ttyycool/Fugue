import Foundation

/// What the app gives fugue-server's Web Shell page of its own look.
enum WebShellThemeCatalog {
    /// The bundled desktop themes as the page's `__THEMES__` catalog: `{id, n, a, c, x, t}` per
    /// theme. fugue-server's Web Shell page takes it (`webshell.set_appearance`).
    static func themesPayload() -> [[String: Any]] {
        func hex(_ value: UInt32) -> String {
            String(format: "#%06x", value & 0xFFFFFF)
        }
        let darkOrdered = WorkspaceThemes.all.filter { $0.appearance == "dark" }.sorted { lhs, rhs in
            if lhs.id == "merino-dark" { return true }
            if rhs.id == "merino-dark" { return false }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
        let lightOrdered = WorkspaceThemes.all.filter { $0.appearance == "light" }.sorted { lhs, rhs in
            if lhs.id == "merino-light" { return true }
            if rhs.id == "merino-light" { return false }
            if lhs.id == "lavender-postcard" { return true }
            if rhs.id == "lavender-postcard" { return false }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
        let ordered = darkOrdered + lightOrdered
        let payload: [[String: Any]] = ordered.map { theme in
            let nc = theme.resolvedRoles
            return [
                "id": theme.id,
                "n": theme.name,
                "a": theme.appearance == "light" ? "l" : "d",
                "c": [
                    hex(nc.background),
                    hex(nc.foreground),
                    hex(nc.cursor),
                    hex(nc.selection),
                    hex(nc.selectionForeground),
                    hex(nc.windowSurface),
                    hex(nc.surface),
                    hex(nc.raisedSurface),
                    hex(nc.inactiveSurface),
                    hex(nc.selectedTabSurface),
                    hex(nc.border),
                    hex(nc.secondary),
                    hex(nc.tertiary),
                    hex(nc.accentSolid),
                    hex(nc.accentOnSolid),
                ],
                "x": theme.ansi.map(hex),
                // The desktop chrome's tab strip roles, for the page's tabs-above toolbar:
                // chrome, tab track, tab divider, tab stroke outer, tab stroke inner.
                "t": [
                    hex(nc.chrome),
                    hex(nc.horizontalTabTrack),
                    hex(nc.horizontalTabDivider),
                    hex(nc.horizontalTabStrokeOuter),
                    hex(nc.horizontalTabStrokeInner),
                ],
            ]
        }
        return payload
    }
}
