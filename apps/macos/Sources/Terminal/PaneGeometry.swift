import AppKit
import os

struct PaneHeaderChromeInsets: Equatable {
    var leading: CGFloat = 0
    var trailing: CGFloat = 0
}

enum SidebarToolbarMode: String { case expanded, overflow, overflowAll }

enum HorizontalTabGeometry {
    static let minimumWidth: CGFloat = 66
    static let documentInset: CGFloat = 3
    static let edgeFadeWidth: CGFloat = 20
    static func width(viewport: CGFloat, count: Int, fillAvailableSpace: Bool = false) -> CGFloat {
        guard count > 0 else { return 0 }
        let available = viewport.isFinite ? max(0, viewport - documentInset * 2) : 0
        let width = max(minimumWidth, (available - PaneGeometry.tabSpacing * CGFloat(count - 1)) / CGFloat(count))
        return fillAvailableSpace ? width : min(PaneGeometry.tabWidth, width)
    }
    static let selectionInset: CGFloat = 1
    static let strokeBand: CGFloat = 0.5
    static let dividerWidth: CGFloat = 1
    static let dividerHeight: CGFloat = 18
    static func trackOutset(style: WorkspacePaneStyle, dark: Bool) -> CGFloat { style == .compact && dark ? 0 : 1 }
    static func divider(after tab: UUID, order: [UUID], selected: UUID?, hovered: UUID?) -> Bool {
        guard let index = order.firstIndex(of: tab), index + 1 < order.count else { return false }
        let next = order[index + 1]
        return tab != selected && next != selected && tab != hovered && next != hovered
    }
}

enum TabSidebarGeometry {
    static let width: CGFloat = 240
    static let widthRange: ClosedRange<CGFloat> = 167...480
    static func normalizedWidth(_ value: CGFloat) -> CGFloat {
        value.isFinite ? min(widthRange.upperBound, max(widthRange.lowerBound, value.rounded())) : width
    }
    // Reference app 1696 adjacent-width AX probes, at the standard UI font.
    static func toolbarMode(width: CGFloat, side: WorkspaceTabStyle, style: WorkspacePaneStyle) -> SidebarToolbarMode {
        guard side == .left else { return .expanded }
        if width >= (style == .compact ? 215 : 227) { return .expanded }
        return width >= (style == .compact ? 185 : 197) ? .overflow : .overflowAll
    }
    static let rowHeight: CGFloat = 32
    static let rowInset: CGFloat = 9
    static func sectionTop(_ style: WorkspacePaneStyle) -> CGFloat { style == .compact ? 38 : 49 }
    static func controlsY(_ style: WorkspacePaneStyle) -> CGFloat { style == .compact ? 19 : 25 }
    static func footerHorizontalInset(_ style: WorkspacePaneStyle) -> CGFloat { style == .compact ? 5 : 9 }
    /// Build 1758: footer controls sit with their centres 25 pt above the window's bottom edge.
    static let footerBottomInset: CGFloat = 10
}

struct PaneStyleGeometry {
    let style: WorkspacePaneStyle
    var showsPaneHeaders = true
    var floating = false
    var tabStyle: WorkspaceTabStyle = .above
    var sidebarVisible = true
    var preferredSidebarWidth: CGFloat = TabSidebarGeometry.width
    var sidebarWidth: CGFloat { tabStyle.isSidebar && sidebarVisible ? TabSidebarGeometry.normalizedWidth(preferredSidebarWidth) : 0 }
    var leadingInset: CGFloat { tabStyle == .left && sidebarVisible ? min(0, outerInset) : outerInset }
    var trailingInset: CGFloat { tabStyle == .right && sidebarVisible ? min(0, outerInset) : outerInset }
    var headerHeight: CGFloat { showsPaneHeaders || floating ? PaneGeometry.headerHeight : 0 }
    var gutter: CGFloat { floating || style == .compact ? 0 : PaneGeometry.gutter }
    var toolbarHeight: CGFloat { style == .compact ? 40 : PaneGeometry.toolbarHeight }
    var outerInset: CGFloat { style == .compact ? -1 : PaneGeometry.outerInset }
    var topInset: CGFloat { tabStyle.isSidebar ? outerInset : style == .compact ? -1 : 0 }
    var tabHeight: CGFloat { style == .compact ? 30 : PaneGeometry.tabHeight }
    var tabStripHeight: CGFloat { tabHeight + 8 }
    var cornerRadius: CGFloat { !floating && style == .compact ? 0 : 10 }
    var borderWidth: CGFloat { style == .compact ? 0.5 : 1 }
    var headerContentOffset: CGFloat {
        floating ? 0 : tabStyle.isSidebar ? (style == .compact ? 1 : -1) : style == .compact ? -1 : 0
    }
    var headerLeading: CGFloat { !floating && style == .compact ? 12 : 10 }
    var headerDragLeading: CGFloat { !floating && style == .compact ? 8 : PaneGeometry.headerDragLeading }
    var toolbarSideInset: CGFloat { style == .compact ? 9 : 12 }
    var toolbarSpacing: CGFloat { style == .compact ? 9 : 10 }
}

struct TerminalMetrics {
    // Reference app 1696 AXBoundsForRange relative to its terminal AXTextArea.
    static let horizontalInset: CGFloat = 10
    static let verticalInset: CGFloat = 2
    let font: NSFont
    let cell: NSSize

    private struct CacheKey: Hashable {
        let postScriptName: String
        let fontSizeBits: UInt64
        let backingScaleBits: UInt64
        let characterSpacingBits: UInt64
        let characterSpacingUnit: CharacterSpacingUnit
        let lineHeightBits: UInt64
    }

    private static let cacheLock = OSAllocatedUnfairLock<Void>()
    private static var cache: [CacheKey: (font: NSFont, cell: NSSize)] = [:]
    private static let maxCacheEntries = 256
    private(set) static var cacheMissCount = 0

    static func clearCache() {
        cacheLock.lock()
        cache.removeAll()
        cacheMissCount = 0
        cacheLock.unlock()
    }

    init(fontSize: CGFloat, backingScale: CGFloat = 2, typography: TerminalTypography = .standard) {
        let scale = backingScale.isFinite ? max(1, backingScale) : 2
        if fontSize.isFinite {
            let key = CacheKey(
                postScriptName: typography.postScriptName,
                fontSizeBits: Double(fontSize).bitPattern,
                backingScaleBits: Double(scale).bitPattern,
                characterSpacingBits: typography.characterSpacing.bitPattern,
                characterSpacingUnit: typography.characterSpacingUnit,
                lineHeightBits: typography.lineHeightAdjustment.bitPattern
            )
            Self.cacheLock.lock()
            if let cached = Self.cache[key] {
                Self.cacheLock.unlock()
                font = cached.font
                cell = cached.cell
                return
            }
            Self.cacheLock.unlock()

            let resolvedFont = typography.font(size: fontSize)
            // the Menlo 12/0% sample reports 14×28 backing pixels at 2x.
            // Round the advance, and fit the natural line box without extra leading.
            let advance = ("M" as NSString).size(withAttributes: [.font: resolvedFont]).width
            let resolvedCell = NSSize(
                width: max(1, ((advance + typography.spacingPoints(advance: advance, backingScale: scale)) * scale).rounded()) / scale,
                height: max(1, ceil((resolvedFont.ascender - resolvedFont.descender + resolvedFont.leading) * (1 + CGFloat(typography.lineHeightAdjustment) / 100) * scale)) / scale
            )

            Self.cacheLock.lock()
            if Self.cache.count >= Self.maxCacheEntries {
                Self.cache.removeAll(keepingCapacity: true)
            }
            Self.cache[key] = (resolvedFont, resolvedCell)
            Self.cacheMissCount += 1
            Self.cacheLock.unlock()

            font = resolvedFont
            cell = resolvedCell
            return
        }

        font = typography.font(size: fontSize)
        let advance = ("M" as NSString).size(withAttributes: [.font: font]).width
        cell = NSSize(width: max(1, ((advance + typography.spacingPoints(advance: advance, backingScale: scale)) * scale).rounded()) / scale,
                      height: max(1, ceil((font.ascender - font.descender + font.leading) * (1 + CGFloat(typography.lineHeightAdjustment) / 100) * scale)) / scale)
    }
}

enum PaneGeometry {
    static let gutter: CGFloat = 8
    static let headerHeight: CGFloat = 36
    static let toolbarHeight: CGFloat = 46
    static let outerInset: CGFloat = 8
    static let tabHeight: CGFloat = 32
    static let tabWidth: CGFloat = 242
    static let tabSpacing: CGFloat = -1
    static let tabStripHeight: CGFloat = tabHeight + 8
    static let headerControlSize: CGFloat = 22
    static let headerActionSymbolSize: CGFloat = 11
    static let headerControlSpacing: CGFloat = 2
    static let headerControlTrailing: CGFloat = 7
    static let headerDragLeading: CGFloat = 6
    static let headerDragTrailing: CGFloat = headerControlTrailing + headerControlSize * 5 + headerControlSpacing * 4 + 8
    static let preferredRatios = 0.15...0.85

    static func minimum(fontSize: CGFloat, backingScale: CGFloat = 2, typography: TerminalTypography = .standard, showsPaneHeaders: Bool = true) -> NSSize {
        let cell = TerminalMetrics(fontSize: fontSize, backingScale: backingScale, typography: typography).cell
        return NSSize(width: max(260, cell.width * 16 + TerminalMetrics.horizontalInset * 2),
                      height: (showsPaneHeaders ? headerHeight : 0) + TerminalMetrics.verticalInset * 2 + cell.height * 3)
    }

    static func contentSize(for layout: PaneLayout, fontSize: CGFloat, backingScale: CGFloat = 2, typography: TerminalTypography = .standard,
                            paneStyle: WorkspacePaneStyle = .comfortable, showsPaneHeaders: Bool = true,
                            tabStyle: WorkspaceTabStyle = .above, sidebarVisible: Bool = true, sidebarWidth: CGFloat = TabSidebarGeometry.width) -> NSSize {
        let geometry = PaneStyleGeometry(style: paneStyle, tabStyle: tabStyle, sidebarVisible: sidebarVisible, preferredSidebarWidth: sidebarWidth)
        let minimum = layout.minimumSize(leaf: minimum(fontSize: fontSize, backingScale: backingScale, typography: typography, showsPaneHeaders: showsPaneHeaders), gutter: geometry.gutter)
        return NSSize(width: minimum.width + geometry.leadingInset + geometry.trailingInset + geometry.sidebarWidth,
                      height: minimum.height + (tabStyle.isSidebar ? 0 : geometry.toolbarHeight) + geometry.topInset + geometry.outerInset)
    }

    static func layoutBounds(contentSize: NSSize, paneStyle: WorkspacePaneStyle = .comfortable,
                             tabStyle: WorkspaceTabStyle = .above, sidebarVisible: Bool = true, sidebarWidth: CGFloat = TabSidebarGeometry.width) -> NSRect {
        let geometry = PaneStyleGeometry(style: paneStyle, tabStyle: tabStyle, sidebarVisible: sidebarVisible, preferredSidebarWidth: sidebarWidth)
        let toolbar = tabStyle.isSidebar ? 0 : geometry.toolbarHeight
        return NSRect(x: geometry.leadingInset + (tabStyle == .left ? geometry.sidebarWidth : 0), y: toolbar + geometry.topInset,
               width: max(0, contentSize.width - geometry.sidebarWidth - geometry.leadingInset - geometry.trailingInset),
               height: max(0, contentSize.height - toolbar - geometry.topInset - geometry.outerInset))
    }
}

struct PaneFrame: Equatable {
    let id: UUID
    let rect: NSRect
}

struct PaneDividerFrame: Identifiable {
    let id: UUID
    let axis: SplitAxis
    let rect: NSRect
    let available: CGFloat
    let limits: ClosedRange<Double>
}

enum PaneNavigation {
    static func target(from sourceID: UUID, direction: PaneDirection, frames: [PaneFrame]) -> UUID? {
        guard let source = frames.first(where: { $0.id == sourceID }) else { return nil }
        let horizontal = direction.axis == .columns
        let forward = !direction.insertsBefore
        let nearEdges: [CGFloat] = frames.map { horizontal ? $0.rect.minX : $0.rect.minY }
        let farEdges: [CGFloat] = frames.map { horizontal ? $0.rect.maxX : $0.rect.maxY }
        let span: CGFloat = (farEdges.max() ?? 0) - (nearEdges.min() ?? 0)
        var best: (id: UUID, wraps: Bool, distance: CGFloat, offset: CGFloat)?
        for candidate in frames where candidate.id != sourceID {
            let a = source.rect, b = candidate.rect
            let overlap = horizontal ? min(a.maxY, b.maxY) - max(a.minY, b.minY) :
                min(a.maxX, b.maxX) - max(a.minX, b.minX)
            guard overlap > 0 else { continue }
            let gap: CGFloat
            if horizontal { gap = forward ? b.minX - a.maxX : a.minX - b.maxX }
            else { gap = forward ? b.minY - a.maxY : a.minY - b.maxY }
            let wraps = gap < -0.5
            let distance = wraps ? gap + span : max(0, gap)
            let offset = horizontal ? abs(b.midY - a.midY) : abs(b.midX - a.midX)
            // Prefer an adjacent pane; wrap only at the edge. Equal geometry keeps tree order.
            if let best, (best.wraps == false && wraps) ||
                (best.wraps == wraps && (best.distance < distance - 0.5 ||
                    (abs(best.distance - distance) <= 0.5 && best.offset <= offset + 0.5))) { continue }
            best = (candidate.id, wraps, distance, offset)
        }
        return best?.id
    }
}

struct SplitGeometry {
    let available: CGFloat
    let limits: ClosedRange<Double>
    let ratio: Double
    var firstLength: CGFloat { available * ratio }
    var secondLength: CGFloat { available - firstLength }

    init(axis: SplitAxis, size: NSSize, ratio: Double, firstMinimum: NSSize, secondMinimum: NSSize,
         gutter: CGFloat = PaneGeometry.gutter) {
        let length = axis == .columns ? size.width : size.height
        available = max(0, length - gutter)
        let first = axis == .columns ? firstMinimum.width : firstMinimum.height
        let second = axis == .columns ? secondMinimum.width : secondMinimum.height
        if available > 0, first + second <= available {
            let lower = Double(first / available)
            // At exact fit, independently rounded fractions can cross by one ULP.
            let upper = max(lower, Double(1 - second / available))
            // Autobalanced groups may lie outside 15...85%; stable physical bounds avoid
            // changing the drag boundary when a pointer crosses that arbitrary range.
            limits = lower...upper
        } else {
            // A temporarily undersized host shares the shortage, never assigns negative frames.
            let fraction = Double(first / max(1, first + second))
            limits = fraction...fraction
        }
        self.ratio = min(limits.upperBound, max(limits.lowerBound, ratio))
    }
}

extension PaneLayout {
    func dividerFrames(in bounds: NSRect, leafMinimum: NSSize, gutter: CGFloat = PaneGeometry.gutter) -> [PaneDividerFrame] {
        guard case .split(let id, let axis, let ratio, let first, let second) = self else { return [] }
        let split = SplitGeometry(axis: axis, size: bounds.size, ratio: ratio,
                                  firstMinimum: first.minimumSize(leaf: leafMinimum, gutter: gutter),
                                  secondMinimum: second.minimumSize(leaf: leafMinimum, gutter: gutter), gutter: gutter)
        var a = bounds, b = bounds, divider = bounds
        if axis == .columns {
            a.size.width = split.firstLength
            b.origin.x += split.firstLength + gutter
            b.size.width = split.secondLength
            divider.origin.x += split.firstLength
            divider.size.width = gutter
        } else {
            a.size.height = split.firstLength
            b.origin.y += split.firstLength + gutter
            b.size.height = split.secondLength
            divider.origin.y += split.firstLength
            divider.size.height = gutter
        }
        return [PaneDividerFrame(id: id, axis: axis, rect: divider, available: split.available, limits: split.limits)] +
            first.dividerFrames(in: a, leafMinimum: leafMinimum, gutter: gutter) + second.dividerFrames(in: b, leafMinimum: leafMinimum, gutter: gutter)
    }

    func frames(in bounds: NSRect, leafMinimum: NSSize, gutter: CGFloat = PaneGeometry.gutter) -> [PaneFrame] {
        switch self {
        case .terminal(let id): return [PaneFrame(id: id, rect: bounds)]
        case .split(_, let axis, let ratio, let first, let second):
            let split = SplitGeometry(axis: axis, size: bounds.size, ratio: ratio,
                                      firstMinimum: first.minimumSize(leaf: leafMinimum, gutter: gutter),
                                      secondMinimum: second.minimumSize(leaf: leafMinimum, gutter: gutter), gutter: gutter)
            var a = bounds, b = bounds
            if axis == .columns {
                a.size.width = split.firstLength
                b.origin.x += split.firstLength + gutter
                b.size.width = split.secondLength
            } else {
                a.size.height = split.firstLength
                b.origin.y += split.firstLength + gutter
                b.size.height = split.secondLength
            }
            return first.frames(in: a, leafMinimum: leafMinimum, gutter: gutter) + second.frames(in: b, leafMinimum: leafMinimum, gutter: gutter)
        }
    }
    func minimumSize(leaf: NSSize, gutter: CGFloat = PaneGeometry.gutter) -> NSSize {
        switch self {
        case .terminal: return leaf
        case .split(_, let axis, _, let first, let second):
            let a = first.minimumSize(leaf: leaf, gutter: gutter), b = second.minimumSize(leaf: leaf, gutter: gutter)
            return axis == .columns ?
                NSSize(width: a.width + b.width + gutter, height: max(a.height, b.height)) :
                NSSize(width: max(a.width, b.width), height: a.height + b.height + gutter)
        }
    }
}

/// Build 1853 sizes sidebar tab titles and paths from 13 to 15 pt. Until the user
/// moves the slider it follows System Settings › Appearance › Sidebar icon size
/// (Medium, the default, measured at 13 pt; Small clamps to 13, Large to 15).
enum SidebarTextSize {
    static let range: ClosedRange<Double> = 13...15
    static func clamped(_ value: Double) -> Double { min(range.upperBound, max(range.lowerBound, value.rounded())) }

    private static let cacheLock = OSAllocatedUnfairLock<Void>()
    private static var cachedSystemSize: Double?
    private static var cacheGeneration: UInt64 = 0
    private static let invalidationObservers: [NSObjectProtocol] = {
        let center = NotificationCenter.default
        let invalidate: @Sendable (Notification) -> Void = { _ in
            SidebarTextSize.invalidateSystemCache()
        }
        return [
            center.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: nil, using: invalidate),
            center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: nil, using: invalidate)
        ]
    }()
    static var systemDomainProvider: () -> [String: Any]? = {
        UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)
    }

    static func invalidateSystemCache() {
        cacheLock.lock()
        cachedSystemSize = nil
        cacheGeneration &+= 1
        cacheLock.unlock()
    }

    static func system() -> Double {
        _ = invalidationObservers
        cacheLock.lock()
        if let cached = cachedSystemSize {
            cacheLock.unlock()
            return cached
        }
        let generation = cacheGeneration
        let provider = systemDomainProvider
        cacheLock.unlock()

        let computed = system(provider())
        cacheLock.lock()
        if cacheGeneration == generation {
            cachedSystemSize = computed
        }
        cacheLock.unlock()
        return computed
    }

    static func system(_ globals: [String: Any]?) -> Double {
        (globals?["NSTableViewDefaultSizeMode"] as? Int) == 3 ? 15 : 13
    }
}
