import AppKit
import CTerminal
import os

struct WorkspaceMaterialPaint {
    let color: NSColor
    let opacity: CGFloat
    let blend: String?
    var compositingFilter: String? {
        switch blend {
        case "overlay": return "overlayBlendMode"
        case "color": return "colorBlendMode"
        case "plusLighter": return "plusL"
        case "plusDarker": return "plusD"
        case "multiply": return "multiplyBlendMode"
        case "screen": return "screenBlendMode"
        default: return nil
        }
    }
}
struct WorkspaceMaterialDivider {
    let paint: WorkspaceMaterialPaint
    let width, offset: CGFloat
}
struct WorkspaceMaterialStroke {
    let paint: WorkspaceMaterialPaint
    let width: CGFloat
    let alignment: String
}
struct WorkspaceMaterialShadow {
    let color: NSColor
    let opacity: CGFloat
    let blur: CGFloat
    let offset: CGSize
}
struct WorkspaceMaterialRecipe {
    var nativeMaterial: NSVisualEffectView.Material?
    var liquid = false
    var vibrant = false
    var tint: NSColor?
    var backdrop: WorkspaceMaterialPaint?
    var fill: WorkspaceMaterialPaint?
    var strokes: [WorkspaceMaterialStroke] = []
    var shadows: [WorkspaceMaterialShadow] = []
    var contentOpacity = 1.0
}

/// Source descriptors remain intact in the resource. Resolving a visible role
/// does not mutate the catalog or narrow its retained sheet/shadow vocabulary.
enum WorkspaceMaterialRecipes {
    private static let catalogLoadedFlag = OSAllocatedUnfairLock(initialState: false)
    private static let catalog: [String: Any] = {
        catalogLoadedFlag.withLock { $0 = true }
        guard
            let bytes = CompressedResource.data(
                forResource: "catalog", withExtension: "json", subdirectory: "InterfaceMaterials"),
            let value = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any],
            value["format"] as? String == "fugue-interface-materials-v1"
        else { return [:] }
        return value
    }()
    private static func object(_ value: Any?) -> [String: Any] { value as? [String: Any] ?? [:] }
    static func merge(_ base: [String: Any], _ overlay: [String: Any]) -> [String: Any] {
        var result = base
        for (key, value) in overlay {
            if value is NSNull {
                result.removeValue(forKey: key)
            } else if let node = value as? [String: Any] {
                result[key] = merge(object(result[key]), node)
            } else if ["strokes", "shadows"].contains(key), let nodes = value as? [[String: Any]] {
                var old = result[key] as? [[String: Any]] ?? []
                for node in nodes {
                    if let id = node["id"] as? String, let index = old.firstIndex(where: { $0["id"] as? String == id })
                    {
                        old[index] = merge(old[index], node)
                    } else {
                        old.append(node)
                    }
                }
                result[key] = old
            } else {
                result[key] = value
            }
        }
        return result
    }
    private static func number(_ value: Any?, _ fallback: Double = 1) -> Double {
        (value as? NSNumber)?.doubleValue ?? fallback
    }
    private static func rgba(_ value: Any?) -> NSColor? {
        let v = object(value)
        guard let r = v["red"] as? Double, let g = v["green"] as? Double, let b = v["blue"] as? Double else {
            return nil
        }
        let a = number(v["alpha"])
        if v["colorSpace"] as? String == "display-p3" { return NSColor(displayP3Red: r, green: g, blue: b, alpha: a) }
        return NSColor(srgbRed: r, green: g, blue: b, alpha: a)
    }
    private static func themeColor(_ role: String, theme: WorkspaceTheme?, dark: Bool) -> NSColor? {
        let colors = theme?.resolvedRoles ?? .defaults(dark: dark)
        // Runtime terminal themes bind surface to the VT background, while the
        // canvas retains the measured native chrome role. Keep VT RGB separate.
        if role == "canvas" { return NSColor(rgb: colors.windowSurface) }
        let palettes = object(catalog["themePalettes"])
        let palette = object(palettes[theme?.id ?? (dark ? "merino-dark" : "lavender-postcard")])
        if role == "surface" { return rgba(palette["terminalBackground"]) ?? NSColor(rgb: colors.background) }
        if let color = rgba(object(palette["roles"])[role]) { return color }
        let rgb: UInt32?
        switch role {
        case "surfaceRaised": rgb = colors.raisedSurface
        case "surfaceSubtle": rgb = colors.inactiveSurface
        case "content": rgb = colors.foreground
        case "contentSecondary": rgb = colors.secondary
        case "contentTertiary": rgb = colors.tertiary
        case "stroke", "strokeSubtle": rgb = colors.border
        default: rgb = nil
        }
        return rgb.map { NSColor(rgb: $0) }
    }
    private static func systemColor(_ role: String, dark: Bool) -> NSColor? {
        switch role {
        case "canvas", "surface": return NSColor(white: dark ? 30.0 / 255 : 1, alpha: 1)
        case "surfaceRaised": return NSColor(white: dark ? 30.0 / 255 : 150.0 / 255, alpha: 1)
        case "content", "contentSecondary", "contentTertiary": return dark ? .white : .black
        case "control": return .white
        default: return nil
        }
    }
    private static func color(_ value: Any?, palette: String, theme: WorkspaceTheme?, dark: Bool) -> NSColor? {
        let node = object(value)
        let fallback = object(node["color"])
        let fixed = rgba(fallback[dark && fallback["kind"] as? String == "adaptive" ? "dark" : "light"])
        guard let role = node["role"] as? String, !role.isEmpty else { return fixed }
        let pieces = role.split(separator: ":", maxSplits: 1).map(String.init)
        let source = pieces.count == 2 ? pieces[0] : palette
        let name = pieces.last!
        let selected = source == "theme" ? themeColor(name, theme: theme, dark: dark) : systemColor(name, dark: dark)
        if let selected { return fixed.map { selected.withAlphaComponent($0.alphaComponent) } ?? selected }
        return fixed
    }
    private struct NodeKey: Hashable {
        let mode, role, density: String
        let dark, active, focused, panes: Bool
    }
    private static let nodesLock = OSAllocatedUnfairLock(initialState: [NodeKey: ([String: Any], String)]())
    private static func resolvedNode(
        appearance: WorkspaceInterfaceAppearance, role: WorkspaceMaterialRole, dark: Bool, active: Bool, focused: Bool,
        paneStyle: WorkspacePaneStyle
    ) -> ([String: Any], String) {
        let key = NodeKey(
            mode: appearance.referenceMode, role: role.rawValue, density: paneStyle.rawValue, dark: dark,
            active: active, focused: focused, panes: appearance.paneGlass)
        if let cached = nodesLock.withLock({ $0[key] }) { return cached }
        let styles = object(catalog["styles"])
        let style = object(styles[appearance.referenceMode])
        let state = object(object(style[dark ? "dark" : "light"])[active ? "active" : "inactive"])
        var density = object(state["comfortable"])
        if paneStyle == .compact { density = merge(density, object(state["compact"])) }
        var node: [String: Any]
        switch role {
        case .window:
            // Compact is a complete window node too: its inactive Dark window
            // has no Comfortable 20% black fill to inherit.
            node = object((paneStyle == .compact ? object(state["compact"]) : density)["window"])
        case .tab: node = object(density["tabSelection"])
        case .pane:
            // Native Compact panes have their own complete paint nodes. Do not
            // inherit Comfortable glass/shadows or its pane-glass variant:
            // the observed 1696 compact renderer keeps those native effects off.
            let paneDensity = paneStyle == .compact ? object(state["compact"]) : density
            var pane = object(paneDensity["pane"])
            var selected = object(paneDensity["activePane"])
            if !appearance.paneGlass {
                let plain = object(paneDensity["panesWithoutGlass"])
                if let replacement = plain["pane"] as? [String: Any] { pane = replacement }
                if let replacement = plain["activePane"] as? [String: Any] { selected = replacement }
            }
            node = focused ? merge(pane, selected) : pane
        case .compactSheet:
            // The observed Compact canvas has paint, not native pane-sheet glass.
            // Its no-glass horizontal-sheet backdrop is independently enabled.
            let plain = object(object(state["compact"])["panesWithoutGlass"])
            node =
                paneStyle == .compact && !appearance.paneGlass
                ? object(object(plain["horizontalSheet"])["surface"]) : [:]
        case .floatingBackdrop:
            node = object(object(state["comfortable"])["window"])
        case .floatingSheet:
            let comfortable = object(state["comfortable"])
            let plain = object(comfortable["panesWithoutGlass"])
            node = object((!appearance.paneGlass && plain["pane"] != nil ? plain : comfortable)["pane"])
        case .floatingPane:
            // Floating children always use Compact paint inside one shared sheet.
            let compact = object(state["compact"])
            let plain = object(compact["panesWithoutGlass"])
            let chosen = !appearance.paneGlass && plain["pane"] != nil ? plain : compact
            let pane = object(chosen["pane"])
            node = focused ? merge(pane, object(chosen["activePane"])) : pane
        }
        let result = (node, style["palette"] as? String ?? "theme")
        nodesLock.withLock { $0[key] = result }
        return result
    }
    static func compactDivider(
        appearance: WorkspaceInterfaceAppearance, dark: Bool, active: Bool, theme: WorkspaceTheme?
    ) -> WorkspaceMaterialDivider? {
        guard appearance.isGlass else { return nil }
        let styles = object(catalog["styles"])
        let style = object(styles[appearance.referenceMode])
        let state = object(object(style[dark ? "dark" : "light"])[active ? "active" : "inactive"])
        let compact = object(state["compact"])
        // The observed between-pane separators use paneDividers with content
        // ink on both axes, rather than the retained sheet boundary primary.
        let node = object(compact["paneDividers"])
        guard !node.isEmpty,
            let ink = color(
                ["role": "content"], palette: style["palette"] as? String ?? "theme", theme: theme, dark: dark)
        else { return nil }
        return WorkspaceMaterialDivider(
            paint: WorkspaceMaterialPaint(
                color: ink, opacity: number(node["opacity"]), blend: node["blendMode"] as? String),
            width: number(node["lineWidth"]), offset: number(node["offset"], 0))
    }
    /// Exact catalog-derived content opacity table for Classic themed (`useTheme`) mode,
    /// avoiding eager parsing of `InterfaceMaterials/catalog.json` during cold start.
    static func classicThemedContentOpacity(dark: Bool, active: Bool, focused: Bool, paneStyle: WorkspacePaneStyle)
        -> Double
    {
        if active {
            if focused { return 1 }
            return (dark || paneStyle == .compact) ? 0.7 : 0.6
        }
        if focused {
            if dark { return 0.8 }
            return paneStyle == .compact ? 0.6 : 0.85
        }
        return (!dark && paneStyle == .compact) ? 0.6 : 0.5
    }
    static func contentOpacity(
        appearance: WorkspaceInterfaceAppearance, dark: Bool, active: Bool, focused: Bool, paneStyle: WorkspacePaneStyle
    ) -> Double {
        if !appearance.isGlass && appearance.tintWithTheme {
            return classicThemedContentOpacity(dark: dark, active: active, focused: focused, paneStyle: paneStyle)
        }
        // Pane-glass withdraws the focused content overlay on window deactivation,
        // including Compact where that preference does not enable native glass.
        return number(
            resolvedNode(
                appearance: appearance, role: .pane, dark: dark, active: active,
                focused: focused && (active || !appearance.isGlass || !appearance.paneGlass), paneStyle: paneStyle
            ).0["contentOpacity"])
    }
    /// Direct catalog lookup used in tests to verify fast-path parity with `catalog.json`.
    static func catalogContentOpacity(
        appearance: WorkspaceInterfaceAppearance, dark: Bool, active: Bool, focused: Bool, paneStyle: WorkspacePaneStyle
    ) -> Double {
        number(
            resolvedNode(
                appearance: appearance, role: .pane, dark: dark, active: active,
                focused: focused && (active || !appearance.isGlass || !appearance.paneGlass), paneStyle: paneStyle
            ).0["contentOpacity"])
    }
    static func recipe(
        appearance: WorkspaceInterfaceAppearance, role: WorkspaceMaterialRole, dark: Bool, active: Bool, focused: Bool,
        paneStyle: WorkspacePaneStyle, theme: WorkspaceTheme?
    ) -> WorkspaceMaterialRecipe {
        let (node, palette) = resolvedNode(
            appearance: appearance, role: role, dark: dark, active: active, focused: focused, paneStyle: paneStyle)
        func paint(_ value: Any?) -> WorkspaceMaterialPaint? {
            let p = object(value)
            guard p["isEnabled"] as? Bool == true, let c = color(p["color"], palette: palette, theme: theme, dark: dark)
            else { return nil }
            let blend = p["blendMode"] as? String
            return WorkspaceMaterialPaint(color: c, opacity: number(object(p["geometry"])["opacity"]), blend: blend)
        }
        let glass = object(node["glass"])
        let enabled = glass["isEnabled"] as? Bool == true
        var result = WorkspaceMaterialRecipe()
        result.backdrop = paint(node["backdrop"])
        result.fill = paint(node["fill"])
        result.contentOpacity = number(node["contentOpacity"])
        if enabled && glass["usesTint"] as? Bool == true {
            result.tint = color(glass["tint"], palette: palette, theme: theme, dark: dark)
        }
        if role == .window || role == .floatingBackdrop {
            result.vibrant = appearance.isGlass
            if appearance.isGlass {
                switch glass["windowMaterial"] as? String {
                case "hudWindow": result.nativeMaterial = .hudWindow
                case "windowBackground": result.nativeMaterial = .windowBackground
                default: result.nativeMaterial = .underWindowBackground
                }
            } else if !appearance.tintWithTheme {
                result.nativeMaterial = .windowBackground
            }
        } else if role == .tab && !appearance.isGlass && !appearance.tintWithTheme {
            result.nativeMaterial = .windowBackground
        } else {
            result.liquid =
                enabled && role != .compactSheet && role != .floatingPane
                && (role != .pane || (appearance.paneGlass && paneStyle != .compact))
        }
        for value in node["strokes"] as? [[String: Any]] ?? [] {
            guard value["isEnabled"] as? Bool != false,
                let c = color(value["color"], palette: palette, theme: theme, dark: dark)
            else { continue }
            result.strokes.append(
                WorkspaceMaterialStroke(
                    paint: WorkspaceMaterialPaint(
                        color: c, opacity: number(object(value["geometry"])["opacity"]),
                        blend: value["blendMode"] as? String), width: number(value["width"]),
                    alignment: value["alignment"] as? String ?? "center"))
        }
        for value in node["shadows"] as? [[String: Any]] ?? [] {
            guard value["isEnabled"] as? Bool != false,
                let c = color(value["color"], palette: palette, theme: theme, dark: dark)
            else { continue }
            result.shadows.append(
                WorkspaceMaterialShadow(
                    color: c, opacity: number(object(value["geometry"])["opacity"]),
                    blur: number(value["blurRadius"], 0),
                    offset: CGSize(width: number(value["offsetX"], 0), height: number(value["offsetY"], 0))))
        }
        return result
    }
}
