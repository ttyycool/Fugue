import AppKit
import CTerminal
import FugueFoundation
import Metal
import QuartzCore

/// Narrow host interface implemented by `TerminalView` for `TerminalRenderCoordinator`.
protocol TerminalRenderHost: AnyObject {
    var pane: TerminalPane { get }
    var renderBounds: NSRect { get }
    var renderWindow: NSWindow? { get }
    var isRenderHiddenOrHasHiddenAncestor: Bool { get }
    var renderBackingScale: CGFloat { get }
    var renderFont: NSFont { get }
    var renderFontSize: CGFloat { get }
    var renderTextStyles: TerminalTextStyles { get }
    var renderTypography: TerminalTypography { get }
    var renderCellWidth: CGFloat { get }
    var renderCellHeight: CGFloat { get }
    var renderHorizontalInset: CGFloat { get }
    var renderTopInset: CGFloat { get }
    var renderBottomInset: CGFloat { get }
    var renderDark: Bool { get }
    var renderThemeRevision: UInt64 { get }
    var renderSelectedTheme: WorkspaceTheme? { get }
    var renderThemeColors: WorkspaceThemeRoles { get }
    var renderTheme: TerminalRenderTheme { get }
    var renderInterfaceAppearance: WorkspaceInterfaceAppearance { get }
    var renderDelegatesDefaultBackground: Bool { get }
    var renderFadedSurface: Bool { get }
    var renderPaneStyle: WorkspacePaneStyle { get }
    var renderContentOpacity: Double { get }
    var renderImproveTextContrast: Bool { get }
    var renderSelectionPreferences: TerminalSelectionPreferences { get }
    var renderCursorPreferences: TerminalCursorPreferences { get }
    var renderColorPreferences: TerminalColorPreferences { get }
    var renderPaddingPreferences: TerminalPaddingPreferences { get }
    var renderFloating: Bool { get }
    var renderTerminalFocused: Bool { get }
    var renderPresentationEligible: Bool { get }
    var renderBlink: Bool { get }
    var renderDisplayAwaitsOutput: Bool { get }
    var renderHasMarkedText: Bool { get }
    var renderMarkedSelection: NSRange { get }
    var renderCopyShineProgress: CGFloat? { get }
    var renderIsCopyAnimating: Bool { get }
    var renderCanSmoothHistoryScroll: Bool { get }
    var renderHistoryScrollFraction: CGFloat { get }
    func renderResetSmoothScroll()
    func renderCellRect(_ column: Int, _ row: Int) -> NSRect
    func renderSetNeedsDisplayFull()
    func renderSetNeedsDisplayRect(_ rect: NSRect)
    func renderPublishProgramBackground(_ color: UInt32?)
    func renderApplyHistoryScroller(state: TCScrollbar, valid: Bool)
    func renderSyncCursorBlinkTimer(resolvedCursor: TCCursor, inViewport: Bool, resetInterval: Bool)
    func renderObserveCursorOverlay(cursorRectInTerminal: NSRect, colorRGB: UInt32, gridColumn: Int, gridRow: Int)
    func renderStopCopyShine()
    func renderCompositionLayout() -> PreeditLayout?
    func renderPostAccessibilityValueChangedIfNeeded()
    func renderClearBackingLayerContents()
}

/// Coordinates Metal vs. CoreGraphics presentation, persistent per-row cell/quad caches,
/// Mode 2026 frame extraction, and dirty-row invalidation for a `TerminalView`.
final class TerminalRenderCoordinator {
    weak var host: TerminalRenderHost?

    let metalHost = TerminalMetalHostView()
    let preeditOverlay = TerminalPreeditOverlayView()
    /// Kitty graphics placements and pixels, refreshed under the terminal lock each frame.
    let inlineImages = TerminalInlineImages()
    private let inlineImageTextures = TerminalInlineImageTextures()
    private var imageAnimationWork: DispatchWorkItem?
    private var imageAnimationDeadline: TimeInterval = .infinity
    var metalRendererEnabled = false {
        didSet {
            guard metalRendererEnabled != oldValue else { return }
            metalBackingCleared = false
            metalRenderScheduled = false
            metalRenderDirty = false
            stopMetalDisplayLink()
            if !metalRendererEnabled {
                metalHost.releaseDrawables()
                preeditOverlay.clear()
                cachedMetalRowQuads.removeAll(keepingCapacity: false)
                cachedMetalGeometryKey = nil
                inlineImageTextures.removeAll()
            }
            host?.renderSetNeedsDisplayFull()
        }
    }
    private(set) var metalBackingCleared = false
    private(set) var metalRenderScheduled = false
    private var metalRenderDirty = false
    private var metalDisplayLink: CADisplayLink?
    private var lastDirectMetalPresentUptime: TimeInterval = 0

    private final class MetalDisplayLinkTarget: NSObject {
        weak var owner: TerminalRenderCoordinator?
        init(owner: TerminalRenderCoordinator) { self.owner = owner }
        @objc func handleDisplayLink(_ sender: CADisplayLink) {
            guard let owner else {
                sender.invalidate()
                return
            }
            owner.handleMetalDisplayLinkTick()
        }
    }

    deinit {
        metalDisplayLink?.invalidate()
        metalDisplayLink = nil
        imageAnimationWork?.cancel()
    }

    #if DEBUG
    private(set) var debugShapedRuns = 0
    private(set) var debugBatchedRuns = 0
    private(set) var debugASCIIFastPathRuns = 0
    private(set) var debugBackgroundFillCalls = 0
    var debugCachedRowCount: Int { cachedRows.count }
    var debugShapingCacheCount: Int { glyphShaper.cachedCount }
    private(set) var debugDrawCount = 0
    private(set) var debugFullRowExtractCount = 0
    private(set) var debugPartialRowExtractCount = 0
    private(set) var debugCacheHitDrawCount = 0
    private(set) var debugExtractedRowTotal = 0
    private(set) var debugMetalRowQuadRebuilds = 0
    private(set) var debugMetalRowQuadHits = 0
    private(set) var debugCGBackgroundFillsInMetalMode = 0
    #endif

    private struct VisualCacheKey: Equatable {
        var dark: Bool
        var themeRevision: UInt64
        var interfaceAppearance: WorkspaceInterfaceAppearance
        var delegatesDefaultBackground: Bool
        var usesDefaultMaterial: Bool
        var frameBackground: UInt32
        var frameThemeBackground: UInt32
        var frameMaterialBackground: UInt32
        var frameSelectionForeground: UInt32
        var frameSelectionBackground: UInt32
        var improveTextContrast: Bool
        var selectionPreferences: TerminalSelectionPreferences
        var colorPreferences: TerminalColorPreferences
        var columns: Int
        var rows: Int
        var extraRows: Int
        var viewportRows: Int
        var alternateScreen: Bool
        var searchGeneration: UInt64
    }

    private struct RowBackgroundSummary {
        var cellCount = 0
        var uniformRGB: UInt32 = 0
        var isUniform = true
        var counts: [UInt32: Int] = [:]
    }

    private struct MetalFrameGeometryKey: Equatable {
        var boundsWidth: CGFloat
        var boundsHeight: CGFloat
        var backingScale: CGFloat
        var cellWidth: CGFloat
        var cellHeight: CGFloat
        var horizontalInset: CGFloat
        var topInset: CGFloat
        var historyScrollFraction: CGFloat
        var frameBackground: UInt32
        var frameSelectionBackground: UInt32
        var dark: Bool
        var themeRevision: UInt64
        var paddingEdges: TerminalPaddingEdges
        var selectionPreferences: TerminalSelectionPreferences
        var colorPreferences: TerminalColorPreferences
        var fontSmoothing: Bool
        var ligatures: Bool
        var columns: Int
        var rows: Int
        var atlasID: ObjectIdentifier
        var textStylesID: ObjectIdentifier
        var fontID: ObjectIdentifier
        var fontSize: CGFloat
    }

    private struct CachedTextGroup {
        var cells: [RenderCell]
        var runCells: [TerminalGlyphRunCell]
        var text: String
        var startColumn: Int
        var endColumn: Int
        var isBlank: Bool
    }

    private struct CachedRowGroups {
        var valid = false
        var cursorColumn = -1
        var groups: [CachedTextGroup] = []
    }

    private static let asciiSingleCharStrings: [String] = (0..<128).map { code in
        code == 32 ? "" : String(UnicodeScalar(code)!)
    }

    private let paletteMapper = TerminalThemePaletteMapper()
    private let colorContrast = TerminalColorContrast.shared
    private let glyphShaper = TerminalGlyphShaper.shared
    private let puaIconRenderer = TerminalPUAIconRenderer.shared

    private var usesDefaultMaterial = false
    private var frameThemeBackground: UInt32 = 0
    private var frameMaterialBackground: UInt32 = 0
    private var frameSelectionForeground: UInt32 = 0
    private var frameSelectionBackground: UInt32 = 0
    private var lastForeground: (ink: UInt32, background: UInt32, faint: Bool, contrast: Bool, rgb: UInt32, color: NSColor)?

    private var cachedRows: [[RenderCell]] = []
    private var cachedRowGroups: [CachedRowGroups] = []
    private var rowBackgroundSummaries: [RowBackgroundSummary] = []
    private var dominantBackgroundScratch: [UInt32: Int] = [:]
    private var cachedMetalRowQuads: [TerminalMetalRowQuads] = []
    private var cachedMetalGeometryKey: MetalFrameGeometryKey?
    private var metalSolidScratch: [TerminalMetalSolidQuad] = []
    private var metalGlyphScratch: [TerminalMetalGlyphQuad] = []
    private var metalClusterStartsScratch: [Int] = []
    private var metalClusterOwnersScratch: [Int] = []
    private var rowHasSelection: [Bool] = []
    private var rowHasSearchHighlight: [Bool] = []
    private var cachedHasSelection = false
    private var cachedHasSearchHighlights = false
    private var cachedVisualKey: VisualCacheKey?
    private var cachedDominantBackground: UInt32 = 0
    private var cachedPaddingColor: TerminalPaddingColor?
    private var cachedPaddingEdges = TerminalPaddingEdges()
    private var cachedColumns = 0
    private var cachedTotalRows = 0
    private(set) var lastSelectionBounds: NSRect?
    private(set) var lastCursorPaintRect: NSRect?
    private var frameColors = BoundedCache<UInt64, NSColor>(capacity: 2048)
    private var frameColorsSpace: TerminalRenderColorSpace?
    private var extractDirtyRowIndices: [Int] = []
    private var cursor = TCCursor()

    // MARK: - Testing & Lifecycle Hooks

    var isMetalRendererInitializedForTesting: Bool { metalHost.isMetalInitialized }
    var isMetalHostHiddenForTesting: Bool { metalHost.isHidden }
    var isMetalPreeditOverlayVisibleForTesting: Bool { !preeditOverlay.isHidden }
    var metalDrawableSizeForTesting: CGSize { metalHost.currentDrawableSize }
    var metalRenderedFrameCountForTesting: Int { metalHost.renderedFrameCount }
    var metalBackingClearedForTesting: Bool { metalBackingCleared }

    func triggerDirectMetalPresentForTesting() {
        metalRenderScheduled = true
        metalRenderDirty = true
        presentDirectMetalFrameIfReady()
    }

    func configurePaletteMapper(renderTheme: TerminalRenderTheme, colorPreferences: TerminalColorPreferences) {
        guard colorPreferences.forceThemePalette else { return }
        let space = colorPreferences.space
        paletteMapper.configure(renderTheme.ansi(space: space), space: space)
    }

    func invalidateMetalRowQuads() {
        for i in cachedMetalRowQuads.indices { cachedMetalRowQuads[i].valid = false }
        cachedMetalGeometryKey = nil
    }

    func invalidateMetalBacking() {
        metalBackingCleared = false
    }

    func purgeCaches() {
        cachedRows.removeAll(keepingCapacity: false)
        cachedRowGroups.removeAll(keepingCapacity: false)
        rowBackgroundSummaries.removeAll(keepingCapacity: false)
        dominantBackgroundScratch.removeAll(keepingCapacity: false)
        cachedMetalRowQuads.removeAll(keepingCapacity: false)
        cachedMetalGeometryKey = nil
        metalSolidScratch.removeAll(keepingCapacity: false)
        metalGlyphScratch.removeAll(keepingCapacity: false)
        metalClusterStartsScratch.removeAll(keepingCapacity: false)
        metalClusterOwnersScratch.removeAll(keepingCapacity: false)
        metalBackingCleared = false
        metalRenderScheduled = false
        metalRenderDirty = false
        stopMetalDisplayLink()
        rowHasSelection.removeAll(keepingCapacity: false)
        rowHasSearchHighlight.removeAll(keepingCapacity: false)
        cachedVisualKey = nil
        cachedHasSelection = false
        cachedHasSearchHighlights = false
        cachedTotalRows = 0
        lastForeground = nil
        frameColors.removeAll(keepingCapacity: false)
        metalHost.releaseDrawables()
        host?.renderClearBackingLayerContents()
        preeditOverlay.clear()
        inlineImages.reset()
        inlineImageTextures.removeAll()
        cancelImageAnimation()
    }

    // MARK: - Inline Images (Kitty graphics)

    #if DEBUG
    var debugInlineImageTextureCount: Int { inlineImageTextures.count }
    var debugImageAnimationScheduled: Bool { imageAnimationWork != nil }
    #endif

    /// The text grid in view points; images are clipped to it.
    private func imageGrid(host: TerminalRenderHost, columns: Int, viewportRows: Int) -> NSRect {
        NSRect(x: host.renderHorizontalInset, y: host.renderTopInset,
               width: CGFloat(columns) * host.renderCellWidth, height: CGFloat(viewportRows) * host.renderCellHeight)
    }

    private func imageDraws(host: TerminalRenderHost) -> [TerminalInlineImageDraw] {
        guard !inlineImages.isEmpty else { return [] }
        let size = host.pane.size
        return inlineImages.draws(
            cellPixels: (size.cellWidth, size.cellHeight),
            cellSize: NSSize(width: host.renderCellWidth, height: host.renderCellHeight),
            origin: NSPoint(x: host.renderHorizontalInset, y: host.renderTopInset),
            historyScrollFraction: host.renderHistoryScrollFraction)
    }

    /// Metal quads for the current placements, uploading textures for new pixels.
    private func buildMetalImageQuads(
        host: TerminalRenderHost,
        renderer: TerminalMetalRenderer,
        columns: Int,
        viewportRows: Int
    ) -> (quads: [TerminalMetalImageQuad], clip: MTLScissorRect?) {
        guard !inlineImages.isEmpty, let device = renderer.pipelineCache.device else {
            inlineImageTextures.retain(only: [])
            return ([], nil)
        }
        let scale = max(1, host.renderBackingScale)
        let displayP3 = host.renderColorPreferences.useDisplayP3
        var quads: [TerminalMetalImageQuad] = []
        var live = Set<UInt32>()
        for draw in imageDraws(host: host) {
            guard let pixels = inlineImages.pixels[draw.imageID],
                  let texture = inlineImageTextures.texture(for: draw.imageID, pixels: pixels, device: device) else { continue }
            live.insert(draw.imageID)
            let width = Float(pixels.width), height = Float(pixels.height)
            quads.append(TerminalMetalImageQuad(
                texture: texture,
                layer: draw.layer,
                origin: SIMD2<Float>(Float(draw.rect.minX * scale), Float(draw.rect.minY * scale)),
                size: SIMD2<Float>(Float(draw.rect.width * scale), Float(draw.rect.height * scale)),
                uvOrigin: SIMD2<Float>(Float(draw.source.minX) / width, Float(draw.source.minY) / height),
                uvSize: SIMD2<Float>(Float(draw.source.width) / width, Float(draw.source.height) / height),
                displayP3: displayP3))
        }
        inlineImageTextures.retain(only: live)
        let grid = imageGrid(host: host, columns: columns, viewportRows: viewportRows)
        let clip = MTLScissorRect(
            x: max(0, Int((grid.minX * scale).rounded(.down))),
            y: max(0, Int((grid.minY * scale).rounded(.down))),
            width: max(0, Int((grid.width * scale).rounded(.up))),
            height: max(0, Int((grid.height * scale).rounded(.up))))
        return (quads, clip)
    }

    private func cancelImageAnimation() {
        imageAnimationWork?.cancel()
        imageAnimationWork = nil
        imageAnimationDeadline = .infinity
    }

    /// Kitty animations get no PTY output to redraw them, so ask for one redraw when the
    /// next frame is due. Nothing is scheduled while no animation plays, no image is on
    /// screen (the tick covers the whole storage, so a looping GIF in the scrollback would
    /// otherwise keep the pane redrawing) or the pane is hidden; the next ordinary frame
    /// resumes playback.
    private func scheduleImageAnimation(_ delay: TimeInterval?) {
        guard let delay, host != nil, !inlineImages.isEmpty else { return }
        let wait = max(delay, 1.0 / 120)
        let deadline = ProcessInfo.processInfo.systemUptime + wait
        if imageAnimationWork != nil, imageAnimationDeadline <= deadline { return }
        imageAnimationWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.imageAnimationWork = nil
            self.imageAnimationDeadline = .infinity
            guard let host = self.host, let window = host.renderWindow,
                  window.occlusionState.contains(.visible), !window.isMiniaturized,
                  !host.isRenderHiddenOrHasHiddenAncestor else { return }
            if !self.scheduleDirectMetalRenderIfPossible() {
                host.renderSetNeedsDisplayFull()
            }
        }
        imageAnimationWork = work
        imageAnimationDeadline = deadline
        DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
    }

    // MARK: - Cell & Cursor Geometry

    private func renderColor(_ rgb: UInt32, space: TerminalRenderColorSpace) -> NSColor {
        space.color(rgb)
    }

    private func frameColor(_ rgb: UInt32, space: TerminalRenderColorSpace) -> NSColor {
        let key = UInt64(rgb)
        if let color = frameColors[key] { return color }
        let color = renderColor(rgb, space: space)
        frameColors.set(color, for: key)
        return color
    }

    private func cellAt(column: Int, row: Int) -> RenderCell? {
        guard row >= 0, row < cachedRows.count else { return nil }
        let rowCells = cachedRows[row]
        if column >= 0, column < rowCells.count, rowCells[column].column == column {
            return rowCells[column]
        }
        return rowCells.first(where: { $0.column == column })
    }

    private func cursorPaintRect(for resolvedCursor: TCCursor, host: TerminalRenderHost) -> NSRect {
        let column = max(0, Int(resolvedCursor.column) - (resolvedCursor.wide_tail ? 1 : 0))
        let row = Int(resolvedCursor.row)
        var rect = host.renderCellRect(column, row)
        if resolvedCursor.wide_tail || cellAt(column: column, row: row)?.width == 2 {
            rect.size.width *= 2
        }
        // Expand by 1 pt for hollow block stroke anti-aliasing and fractional cell geometry.
        return rect.insetBy(dx: -1, dy: -1)
    }

    // MARK: - Direct Metal Presentation & Dirty-Row Invalidation

    private func canPresentLiveMetalDirectly(host: TerminalRenderHost) -> Bool {
        guard metalRendererEnabled,
              let window = host.renderWindow,
              window.occlusionState.contains(.visible),
              !window.isMiniaturized,
              !host.isRenderHiddenOrHasHiddenAncestor,
              host.renderCopyShineProgress == nil,
              !host.renderBounds.isEmpty,
              !host.renderDisplayAwaitsOutput else {
            return false
        }
        return true
    }

    /// True when `TerminalView` can bypass AppKit's full-viewport `CABackingStore` allocation
    /// (saving ~45 MB at 5K Retina) because live on-screen Metal renders directly into `metalHost`.
    /// Remains `false` for offscreen/non-visible windows (unit tests & `cacheDisplay`), CG fallback,
    /// copy-shine animations, and until Metal pipelines finish compiling.
    var shouldUseUpdateLayerForDirectMetal: Bool {
        guard let host,
              canPresentLiveMetalDirectly(host: host),
              host.renderWindow?.isVisible == true,
              metalHost.isPipelineReady() else {
            return false
        }
        return true
    }

    func presentDirectMetalFromUpdateLayer() {
        guard let host, canPresentLiveMetalDirectly(host: host) else {
            metalBackingCleared = false
            return
        }
        metalBackingCleared = true
        metalRenderScheduled = true
        presentDirectMetalFrameIfReady()
    }

    private func syncPreeditOverlay(host: TerminalRenderHost) {
        guard host.renderHasMarkedText, let layout = host.renderCompositionLayout() else {
            preeditOverlay.clear()
            return
        }
        preeditOverlay.frame = host.renderBounds
        let theme = host.renderThemeColors
        let renderTheme = host.renderTheme
        let space = host.renderColorPreferences.space
        let selBg = renderTheme.role("selection", fallback: theme.selection, space: space)
        let selFg = renderTheme.role("selectionForeground", fallback: theme.selectionForeground, space: space)
        let caretRGB = renderTheme.role("cursor", fallback: theme.cursor, space: space)
        preeditOverlay.update(TerminalPreeditOverlayView.PaintState(
            layout: layout,
            selection: host.renderMarkedSelection,
            selectionColor: renderColor(selBg, space: space),
            selectionForeground: renderColor(selFg, space: space),
            caretColor: renderColor(caretRGB, space: space),
            fontSmoothing: host.renderTypography.fontSmoothing
        ))
    }

    /// Synchronously updates the transparent IME overlay above Metal and schedules a direct Metal
    /// frame (for cursor visibility) without invalidating `TerminalView`'s CG backing layer.
    /// Returns false when Metal is not active so the caller falls back to full CG display.
    @discardableResult
    func handlePreeditOrCursorRedraw() -> Bool {
        guard let host else { return false }
        if scheduleDirectMetalRenderIfPossible() {
            syncPreeditOverlay(host: host)
            return true
        }
        preeditOverlay.clear()
        return false
    }

    private func startMetalDisplayLink() {
        guard metalDisplayLink == nil else { return }
        let target = MetalDisplayLinkTarget(owner: self)
        let link = metalHost.displayLink(target: target, selector: #selector(MetalDisplayLinkTarget.handleDisplayLink(_:)))
        link.add(to: .main, forMode: .common)
        metalDisplayLink = link
    }

    private func stopMetalDisplayLink() {
        metalDisplayLink?.invalidate()
        metalDisplayLink = nil
    }

    private func handleMetalDisplayLinkTick() {
        guard metalRenderDirty else {
            stopMetalDisplayLink()
            return
        }
        guard let host, canPresentLiveMetalDirectly(host: host), metalBackingCleared else {
            metalRenderDirty = false
            metalRenderScheduled = false
            stopMetalDisplayLink()
            return
        }
        metalRenderScheduled = true
        presentDirectMetalFrameIfReady()
    }

    @discardableResult
    func scheduleDirectMetalRenderIfPossible() -> Bool {
        guard let host, canPresentLiveMetalDirectly(host: host), metalBackingCleared,
              metalHost.isPipelineReady(onReady: { [weak self] in
                  MainActor.assumeIsolated { self?.host?.renderSetNeedsDisplayFull() }
              }) else {
            return false
        }
        metalRenderDirty = true
        if metalDisplayLink != nil {
            return true
        }
        let now = ProcessInfo.processInfo.systemUptime
        let refreshHz = Double(max(60, host.renderWindow?.screen?.maximumFramesPerSecond ?? 60))
        let minFrameInterval = 1.0 / refreshHz
        if now - lastDirectMetalPresentUptime < minFrameInterval {
            // Sustained PTY output burst: pace presentation to the display's VSync via an on-demand
            // CADisplayLink (automatically stops on the first idle tick -> 0 Hz at rest).
            startMetalDisplayLink()
            return true
        }
        guard !metalRenderScheduled else { return true }
        metalRenderScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.presentDirectMetalFrameIfReady()
        }
        return true
    }

    private func presentDirectMetalFrameIfReady() {
        guard metalRenderScheduled else { return }
        metalRenderScheduled = false
        metalRenderDirty = false
        guard let host, canPresentLiveMetalDirectly(host: host), metalBackingCleared else {
            stopMetalDisplayLink()
            return
        }
        let theme = host.renderThemeColors
        let space = host.renderColorPreferences.space
        if frameColorsSpace != space {
            frameColors.removeAll(keepingCapacity: true)
            frameColorsSpace = space
        }
        let renderTheme = host.renderTheme
        frameThemeBackground = renderTheme.role("background", fallback: theme.background, space: space)
        frameMaterialBackground = host.renderInterfaceAppearance.neutralPaneRGB(dark: host.renderDark)
        frameSelectionForeground = renderTheme.role("selectionForeground", fallback: theme.selectionForeground, space: space)
        frameSelectionBackground = renderTheme.role("selection", fallback: theme.selection, space: space)
        if !host.renderCanSmoothHistoryScroll { host.renderResetSmoothScroll() }
        var frame = TCRenderFrame()
        let wantBelow: UInt16 = host.renderHistoryScrollFraction > 0 ? 1 : 0
        let bounds = host.renderBounds
        let viewportRows = max(1, Int((bounds.height - host.renderTopInset - host.renderBottomInset) / host.renderCellHeight))
        let frameBackground: UInt32
        let fill: UInt32
        let cursorInViewport: Bool
        let columns: Int
        let animationDelay: TimeInterval?
        do {
            tc_terminal_lock(host.pane.engine)
            defer { tc_terminal_unlock(host.pane.engine) }
            animationDelay = TerminalInlineImages.tickAnimations(host.pane.engine)
            let frameReady = tc_terminal_render_begin(host.pane.engine, wantBelow, &frame)
            if !frameReady || frame.extra_rows == 0 { host.renderResetSmoothScroll() }
            guard frameReady else { return }
            frameBackground = frame.background
            let inactive = host.renderFloating ? theme.floatingInactiveSurface : host.renderPaneStyle == .compact ? theme.compactInactiveSurface : theme.inactiveSurface
            let tint = host.renderFloating || host.renderPaneStyle == .compact ? theme.windowSurface : theme.inactiveSurface
            fill = host.renderFadedSurface && frameBackground == frameThemeBackground
                ? PaneFadePaint.sourceSurface(inactive, over: tint, opacity: host.renderContentOpacity) : frameBackground
            usesDefaultMaterial = host.renderDelegatesDefaultBackground && frameBackground == frameThemeBackground
            cursorInViewport = frame.cursor_in_viewport
            cursor = host.renderCursorPreferences.resolve(frame.cursor)
            columns = Int(frame.columns)
            let frameRows = Int(frame.rows)
            let extraRows = Int(frame.extra_rows)
            let totalRows = frameRows + extraRows
            _ = extractRowsIntoCacheIfNeeded(
                host: host,
                frame: frame,
                frameBackground: frameBackground,
                headerFrameBackground: frameBackground,
                columns: columns,
                frameRows: frameRows,
                extraRows: extraRows,
                totalRows: totalRows,
                viewportRows: viewportRows
            )
            inlineImages.refresh(host.pane.engine)
        }
        host.renderPublishProgramBackground(cachedDominantBackground == frameThemeBackground ? nil : cachedDominantBackground)
        host.renderApplyHistoryScroller(state: frame.scrollbar, valid: frame.scrollbar_valid)
        metalHost.frame = bounds
        if let renderer = metalHost.ensureReady(
            useDisplayP3: host.renderColorPreferences.useDisplayP3,
            opaque: !usesDefaultMaterial,
            backingScale: host.renderBackingScale
        ) {
            let chunked = buildMetalChunkedSubmission(
                using: renderer,
                fillRGB: fill,
                frameBackground: frameBackground,
                viewportRows: viewportRows,
                columns: columns,
                cursorInViewport: cursorInViewport
            )
            let outcome = metalHost.presentChunked(
                submission: chunked,
                allowWait: false,
                onPipelinesReady: { [weak self] in
                    MainActor.assumeIsolated { self?.host?.renderSetNeedsDisplayFull() }
                }
            )
            switch outcome {
            case .presented:
                lastDirectMetalPresentUptime = ProcessInfo.processInfo.systemUptime
                scheduleImageAnimation(animationDelay)
                #if DEBUG
                DebugRenderProbe.framePresented(host.pane)
                #endif
                if shouldUseUpdateLayerForDirectMetal {
                    host.renderClearBackingLayerContents()
                }
                syncPreeditOverlay(host: host)
                observeCursorOverlayIfNeeded(host: host, cursorInViewport: cursorInViewport, theme: theme, space: space)
                host.renderSyncCursorBlinkTimer(resolvedCursor: cursor, inViewport: cursorInViewport, resetInterval: false)
                return
            case .busy:
                // GPU has 3 frames in flight: yield MainActor without stalling and present on next VSync.
                metalRenderDirty = true
                startMetalDisplayLink()
                return
            case .unavailable:
                break
            }
        }
        stopMetalDisplayLink()
        metalBackingCleared = false
        host.renderSetNeedsDisplayFull()
    }

    func invalidateCursorRegion(for resolvedCursor: TCCursor, inViewport: Bool) {
        guard let host else { return }
        if scheduleDirectMetalRenderIfPossible() {
            return
        }
        guard cachedVisualKey != nil else {
            host.renderSetNeedsDisplayFull()
            host.renderPostAccessibilityValueChangedIfNeeded()
            return
        }
        let currentRect = inViewport ? cursorPaintRect(for: resolvedCursor, host: host) : nil
        let combined: NSRect?
        switch (lastCursorPaintRect, currentRect) {
        case let (prev?, curr?): combined = prev.union(curr)
        case let (prev?, nil): combined = prev
        case let (nil, curr?): combined = curr
        case (nil, nil): combined = nil
        }
        guard let dirty = combined else { return }
        let clipped = dirty.intersection(host.renderBounds)
        guard !clipped.isNull, !clipped.isEmpty else { return }
        host.renderSetNeedsDisplayRect(clipped)
    }

    func invalidateDirtyOutputRegion() {
        guard let host else { return }
        if scheduleDirectMetalRenderIfPossible() {
            return
        }
        let bounds = host.renderBounds
        guard !metalRendererEnabled,
              cachedVisualKey != nil,
              cachedTotalRows > 0,
              host.renderHistoryScrollFraction == 0,
              !host.renderHasMarkedText,
              !cachedHasSelection,
              !bounds.isEmpty else {
            host.renderSetNeedsDisplayFull()
            return
        }
        var minRow: UInt16 = 0
        var maxRow: UInt16 = 0
        let dirty: TCRenderDirty
        var rawCur = TCCursor()
        var cursorInViewport = false
        let imagesChanged: Bool
        do {
            tc_terminal_lock(host.pane.engine)
            defer { tc_terminal_unlock(host.pane.engine) }
            dirty = TCRenderDirty(rawValue: UInt32(tc_terminal_peek_dirty_rows(host.pane.engine, &minRow, &maxRow)))
            if dirty == TC_RENDER_DIRTY_NONE || dirty == TC_RENDER_DIRTY_PARTIAL {
                cursorInViewport = tc_terminal_cursor(host.pane.engine, &rawCur)
            }
            // Images can appear, move or change frames without dirtying any row.
            imagesChanged = inlineImages.hasChanges(host.pane.engine)
        }
        if imagesChanged {
            host.renderSetNeedsDisplayFull()
            return
        }
        switch dirty {
        case TC_RENDER_DIRTY_NONE:
            let resolved = host.renderCursorPreferences.resolve(rawCur)
            invalidateCursorRegion(for: resolved, inViewport: cursorInViewport)
        case TC_RENDER_DIRTY_PARTIAL:
            let lo = Int(minRow)
            let hi = Int(maxRow)
            guard lo <= hi else {
                host.renderSetNeedsDisplayFull()
                return
            }
            let topRect = host.renderCellRect(0, lo)
            let bottomRect = host.renderCellRect(0, hi)
            let paddingColor = host.renderPaddingPreferences.color
            let minY = (lo == 0 && paddingColor != .background) ? bounds.minY : topRect.minY
            let maxY = (hi >= cachedTotalRows - 1 && paddingColor != .background) ? bounds.maxY : bottomRect.maxY
            var dirtyRect = NSRect(x: bounds.minX, y: minY, width: bounds.width, height: max(0, maxY - minY))
            if let prevCursor = lastCursorPaintRect {
                dirtyRect = dirtyRect.union(prevCursor)
            }
            if cursorInViewport {
                let resolved = host.renderCursorPreferences.resolve(rawCur)
                dirtyRect = dirtyRect.union(cursorPaintRect(for: resolved, host: host))
            }
            let clipped = dirtyRect.intersection(bounds)
            if clipped.isNull || clipped.isEmpty {
                host.renderSetNeedsDisplayFull()
            } else {
                host.renderSetNeedsDisplayRect(clipped)
            }
        default:
            host.renderSetNeedsDisplayFull()
        }
    }

    // MARK: - Row Extraction & Caching

    private func extractRowsIntoCacheIfNeeded(
        host: TerminalRenderHost,
        frame: TCRenderFrame,
        frameBackground: UInt32,
        headerFrameBackground: UInt32,
        columns: Int,
        frameRows: Int,
        extraRows: Int,
        totalRows: Int,
        viewportRows: Int
    ) -> (didExtract: Bool, needsFullExtract: Bool, previousPaddingEdges: TerminalPaddingEdges) {
        let visualKey = VisualCacheKey(
            dark: host.renderDark,
            themeRevision: host.renderThemeRevision,
            interfaceAppearance: host.renderInterfaceAppearance,
            delegatesDefaultBackground: host.renderDelegatesDefaultBackground,
            usesDefaultMaterial: usesDefaultMaterial,
            frameBackground: frameBackground,
            frameThemeBackground: frameThemeBackground,
            frameMaterialBackground: frameMaterialBackground,
            frameSelectionForeground: frameSelectionForeground,
            frameSelectionBackground: frameSelectionBackground,
            improveTextContrast: host.renderImproveTextContrast,
            selectionPreferences: host.renderSelectionPreferences,
            colorPreferences: host.renderColorPreferences,
            columns: columns,
            rows: frameRows,
            extraRows: extraRows,
            viewportRows: viewportRows,
            alternateScreen: frame.alternate_screen,
            searchGeneration: frame.search_generation
        )
        let dirtyMode = TCRenderDirty(rawValue: UInt32(frame.dirty))
        let needsFullExtract = cachedVisualKey != visualKey || dirtyMode == TC_RENDER_DIRTY_FULL || cachedRows.count != totalRows
        let needsPartialExtract = !needsFullExtract && dirtyMode == TC_RENDER_DIRTY_PARTIAL
        let previousPaddingEdges = cachedPaddingEdges
        if needsFullExtract || needsPartialExtract {
            lastForeground = nil
            extractDirtyRowIndices.removeAll(keepingCapacity: true)
            if needsFullExtract {
                if cachedRows.count < totalRows {
                    cachedRows.reserveCapacity(totalRows)
                    while cachedRows.count < totalRows { cachedRows.append([]) }
                } else if cachedRows.count > totalRows {
                    cachedRows.removeLast(cachedRows.count - totalRows)
                }
                if cachedRowGroups.count < totalRows {
                    cachedRowGroups.reserveCapacity(totalRows)
                    while cachedRowGroups.count < totalRows { cachedRowGroups.append(CachedRowGroups()) }
                } else if cachedRowGroups.count > totalRows {
                    cachedRowGroups.removeLast(cachedRowGroups.count - totalRows)
                }
                if rowBackgroundSummaries.count < totalRows {
                    rowBackgroundSummaries.reserveCapacity(totalRows)
                    while rowBackgroundSummaries.count < totalRows { rowBackgroundSummaries.append(RowBackgroundSummary()) }
                } else if rowBackgroundSummaries.count > totalRows {
                    rowBackgroundSummaries.removeLast(rowBackgroundSummaries.count - totalRows)
                }
                if cachedMetalRowQuads.count < totalRows {
                    cachedMetalRowQuads.reserveCapacity(totalRows)
                    while cachedMetalRowQuads.count < totalRows { cachedMetalRowQuads.append(TerminalMetalRowQuads()) }
                } else if cachedMetalRowQuads.count > totalRows {
                    cachedMetalRowQuads.removeLast(cachedMetalRowQuads.count - totalRows)
                }
                for r in 0..<totalRows {
                    cachedRows[r].removeAll(keepingCapacity: true)
                    if cachedRows[r].capacity < columns { cachedRows[r].reserveCapacity(columns) }
                    cachedRowGroups[r].valid = false
                    cachedRowGroups[r].groups.removeAll(keepingCapacity: true)
                    cachedMetalRowQuads[r].valid = false
                    rowBackgroundSummaries[r].cellCount = 0
                    rowBackgroundSummaries[r].isUniform = true
                    rowBackgroundSummaries[r].uniformRGB = headerFrameBackground
                    rowBackgroundSummaries[r].counts.removeAll(keepingCapacity: true)
                }
                rowHasSelection = Array(repeating: false, count: totalRows)
                rowHasSearchHighlight = Array(repeating: false, count: totalRows)
            }
            let extracted = tc_terminal_render_extract_rows(
                host.pane.engine,
                needsFullExtract,
                Unmanaged.passUnretained(self).toOpaque(),
                { context, row, cellsPtr, count in
                    guard let context else { return }
                    let coordinator = Unmanaged<TerminalRenderCoordinator>.fromOpaque(context).takeUnretainedValue()
                    coordinator.collectRow(Int(row), cells: UnsafeBufferPointer(start: cellsPtr, count: count))
                }
            )
            #if DEBUG
            if needsFullExtract { debugFullRowExtractCount += 1 }
            else { debugPartialRowExtractCount += 1 }
            debugExtractedRowTotal += Int(extracted)
            #else
            _ = extracted
            #endif
            cachedVisualKey = visualKey
            cachedColumns = columns
            cachedTotalRows = totalRows
            cachedHasSelection = rowHasSelection.contains(true)
            cachedHasSearchHighlights = rowHasSearchHighlight.contains(true)
            cachedDominantBackground = computeDominantBackground(
                viewportRows: viewportRows,
                alternateScreen: frame.alternate_screen,
                headerFrameBackground: headerFrameBackground
            )
            let edgeDirty = needsFullExtract || cachedPaddingColor != host.renderPaddingPreferences.color ||
                extractDirtyRowIndices.contains(0) ||
                (totalRows > 0 && extractDirtyRowIndices.contains(totalRows - 1))
            if edgeDirty {
                updateCachedPaddingEdges(host: host, totalRows: totalRows, frameBackground: frameBackground)
            }
            return (true, needsFullExtract, previousPaddingEdges)
        } else {
            #if DEBUG
            debugCacheHitDrawCount += 1
            #endif
            if cachedPaddingColor != host.renderPaddingPreferences.color {
                updateCachedPaddingEdges(host: host, totalRows: totalRows, frameBackground: frameBackground)
            }
            return (false, false, previousPaddingEdges)
        }
    }

    // MARK: - Main Draw (Metal / CoreGraphics)

    func draw(_ dirtyRect: NSRect) {
        guard let host else { return }
        metalRenderScheduled = false
        #if DEBUG
        let started = ProcessInfo.processInfo.systemUptime
        defer { WorkspaceMaterialDiagnostics.record("terminal.draw", since: started) }
        debugShapedRuns = 0
        debugBatchedRuns = 0
        debugASCIIFastPathRuns = 0
        debugBackgroundFillCalls = 0
        debugDrawCount += 1
        defer { DebugRenderProbe.framePresented(host.pane) }
        #endif
        let typography = host.renderTypography
        NSGraphicsContext.current?.cgContext.setShouldSmoothFonts(typography.fontSmoothing)
        let theme = host.renderThemeColors
        let colorPreferences = host.renderColorPreferences
        let space = colorPreferences.space
        if frameColorsSpace != space {
            frameColors.removeAll(keepingCapacity: true)
            frameColorsSpace = space
        }
        let renderTheme = host.renderTheme
        let dark = host.renderDark
        frameThemeBackground = renderTheme.role("background", fallback: theme.background, space: space)
        frameMaterialBackground = host.renderInterfaceAppearance.neutralPaneRGB(dark: dark)
        frameSelectionForeground = renderTheme.role("selectionForeground", fallback: theme.selectionForeground, space: space)
        frameSelectionBackground = renderTheme.role("selection", fallback: theme.selection, space: space)
        if !host.renderCanSmoothHistoryScroll { host.renderResetSmoothScroll() }
        var frame = TCRenderFrame()
        let wantBelow: UInt16 = host.renderHistoryScrollFraction > 0 ? 1 : 0
        let bounds = host.renderBounds
        let paintRect = dirtyRect.intersection(bounds)
        let isDrawingToScreen = NSGraphicsContext.current?.isDrawingToScreen ?? true
        let cellWidth = host.renderCellWidth
        let cellHeight = host.renderCellHeight
        let horizontalInset = host.renderHorizontalInset
        let topInset = host.renderTopInset
        let bottomInset = host.renderBottomInset
        let backingScale = host.renderBackingScale
        let viewportRows = max(1, Int((bounds.height - topInset - bottomInset) / cellHeight))

        let frameBackground: UInt32
        let fill: UInt32
        let attemptMetal: Bool
        let cursorInViewport: Bool
        let columns: Int
        let totalRows: Int
        let extractOutcome: (didExtract: Bool, needsFullExtract: Bool, previousPaddingEdges: TerminalPaddingEdges)
        var animationDelay: TimeInterval?
        defer { scheduleImageAnimation(animationDelay) }
        do {
            tc_terminal_lock(host.pane.engine)
            defer { tc_terminal_unlock(host.pane.engine) }
            animationDelay = TerminalInlineImages.tickAnimations(host.pane.engine)
            let frameReady = tc_terminal_render_begin(host.pane.engine, wantBelow, &frame)
            if !frameReady || frame.extra_rows == 0 { host.renderResetSmoothScroll() }
            frameBackground = frameReady ? frame.background : theme.background
            let headerFrameBackground = frameBackground
            let inactive = host.renderFloating ? theme.floatingInactiveSurface : host.renderPaneStyle == .compact ? theme.compactInactiveSurface : theme.inactiveSurface
            let tint = host.renderFloating || host.renderPaneStyle == .compact ? theme.windowSurface : theme.inactiveSurface
            fill = host.renderFadedSurface && frameBackground == frameThemeBackground
                ? PaneFadePaint.sourceSurface(inactive, over: tint, opacity: host.renderContentOpacity) : frameBackground
            usesDefaultMaterial = host.renderDelegatesDefaultBackground && frameBackground == frameThemeBackground
            attemptMetal = frameReady && metalRendererEnabled && host.renderWindow != nil && isDrawingToScreen && host.renderCopyShineProgress == nil
            if !frameReady {
                if !paintRect.isNull && !paintRect.isEmpty {
                    if usesDefaultMaterial { NSColor.clear.setFill(); paintRect.fill(using: .copy) }
                    else { frameColor(fill, space: space).setFill(); paintRect.fill() }
                }
                return
            }
            cursorInViewport = frame.cursor_in_viewport
            cursor = host.renderCursorPreferences.resolve(frame.cursor)
            columns = Int(frame.columns)
            let frameRows = Int(frame.rows)
            let extraRows = Int(frame.extra_rows)
            totalRows = frameRows + extraRows
            extractOutcome = extractRowsIntoCacheIfNeeded(
                host: host,
                frame: frame,
                frameBackground: frameBackground,
                headerFrameBackground: headerFrameBackground,
                columns: columns,
                frameRows: frameRows,
                extraRows: extraRows,
                totalRows: totalRows,
                viewportRows: viewportRows
            )
            inlineImages.refresh(host.pane.engine)
        }
        host.renderPublishProgramBackground(cachedDominantBackground == frameThemeBackground ? nil : cachedDominantBackground)
        host.renderApplyHistoryScroller(state: frame.scrollbar, valid: frame.scrollbar_valid)
        guard !paintRect.isNull && !paintRect.isEmpty else {
            host.renderSyncCursorBlinkTimer(resolvedCursor: cursor, inViewport: cursorInViewport, resetInterval: false)
            return
        }
        if attemptMetal {
            let onReady: @Sendable () -> Void = { [weak self] in
                MainActor.assumeIsolated {
                    self?.host?.renderSetNeedsDisplayFull()
                }
            }
            if metalHost.isPipelineReady(onReady: onReady) {
                metalHost.frame = bounds
                if let renderer = metalHost.ensureReady(
                    useDisplayP3: colorPreferences.useDisplayP3,
                    opaque: !usesDefaultMaterial,
                    backingScale: backingScale
                ) {
                    let chunked = buildMetalChunkedSubmission(
                        using: renderer,
                        fillRGB: fill,
                        frameBackground: frameBackground,
                        viewportRows: viewportRows,
                        columns: columns,
                        cursorInViewport: cursorInViewport
                    )
                    if metalHost.presentChunked(submission: chunked, allowWait: true, onPipelinesReady: onReady) == .presented {
                        lastDirectMetalPresentUptime = ProcessInfo.processInfo.systemUptime
                        metalRenderDirty = false
                        if shouldUseUpdateLayerForDirectMetal {
                            host.renderClearBackingLayerContents()
                            metalBackingCleared = true
                        } else if !metalBackingCleared {
                            if NSGraphicsContext.current != nil {
                                NSColor.clear.setFill()
                                paintRect.fill(using: .copy)
                            }
                            if paintRect.contains(bounds) {
                                metalBackingCleared = true
                            } else {
                                DispatchQueue.main.async { [weak self] in
                                    guard let self, self.metalRendererEnabled, !self.metalBackingCleared, let host = self.host else { return }
                                    host.renderSetNeedsDisplayRect(host.renderBounds)
                                }
                            }
                        }
                        syncPreeditOverlay(host: host)
                        observeCursorOverlayIfNeeded(host: host, cursorInViewport: cursorInViewport, theme: theme, space: space)
                        host.renderSyncCursorBlinkTimer(resolvedCursor: cursor, inViewport: cursorInViewport, resetInterval: false)
                        return
                    }
                }
            }
            if !metalHost.isHidden { metalHost.isHidden = true }
            preeditOverlay.clear()
            metalBackingCleared = false
        } else if !metalHost.isHidden {
            metalHost.isHidden = true
            preeditOverlay.clear()
            metalBackingCleared = false
        } else {
            preeditOverlay.clear()
        }

        // CoreGraphics render path: single background fill (never executed when Metal presents).
        #if DEBUG
        if metalRendererEnabled { debugCGBackgroundFillsInMetalMode += 1 }
        #endif
        if usesDefaultMaterial { NSColor.clear.setFill(); paintRect.fill(using: .copy) }
        else { frameColor(fill, space: space).setFill(); paintRect.fill() }
        if extractOutcome.didExtract && !paintRect.contains(bounds) {
            if extractOutcome.needsFullExtract {
                DispatchQueue.main.async { [weak self] in
                    guard let host = self?.host else { return }
                    host.renderSetNeedsDisplayRect(host.renderBounds)
                }
            } else if !extractDirtyRowIndices.isEmpty {
                let extendTop = extractOutcome.previousPaddingEdges.top || cachedPaddingEdges.top
                let extendBottom = extractOutcome.previousPaddingEdges.bottom || cachedPaddingEdges.bottom
                var missingRect = NSRect.null
                for r in extractDirtyRowIndices {
                    let base = host.renderCellRect(0, r)
                    let minY = (extendTop && r == 0) ? bounds.minY : base.minY
                    let maxY = (extendBottom && r == totalRows - 1) ? bounds.maxY : base.maxY
                    let rowRect = NSRect(x: bounds.minX, y: minY, width: bounds.width, height: max(0, maxY - minY)).intersection(bounds)
                    if !rowRect.isNull && !rowRect.isEmpty && !paintRect.contains(rowRect) {
                        missingRect = missingRect.isNull ? rowRect : missingRect.union(rowRect)
                    }
                }
                if !missingRect.isNull {
                    let target = missingRect.intersection(bounds)
                    if !target.isNull && !target.isEmpty {
                        DispatchQueue.main.async { [weak self] in self?.host?.renderSetNeedsDisplayRect(target) }
                    }
                }
            }
        }
        let rows = cachedTotalRows
        let grid = NSRect(x: horizontalInset, y: topInset, width: CGFloat(columns) * cellWidth, height: CGFloat(viewportRows) * cellHeight)
        let padding = cachedPaddingEdges
        let historyScrollFraction = host.renderHistoryScrollFraction
        let imageDrawList = imageDraws(host: host)
        func drawImages(_ layer: UInt8) {
            guard !imageDrawList.isEmpty, let context = NSGraphicsContext.current?.cgContext else { return }
            inlineImages.drawCG(imageDrawList, layer: layer, clip: grid, dirty: paintRect, context: context)
        }
        drawImages(TerminalInlineImages.Layer.belowBackground)
        let safeCellHeight = max(1, cellHeight)
        let safeCellWidth = max(1, cellWidth)
        let rowYStart = (paintRect.minY - topInset) / safeCellHeight + historyScrollFraction
        let rowYEnd = (paintRect.maxY - topInset) / safeCellHeight + historyScrollFraction
        func floorIndex(_ value: CGFloat, limit: Int) -> Int {
            guard value.isFinite else { return value < 0 ? 0 : limit }
            return Int(max(0, min(CGFloat(limit), floor(value))))
        }
        func ceilIndex(_ value: CGFloat, limit: Int) -> Int {
            guard value.isFinite else { return value < 0 ? -1 : limit }
            return Int(max(-1, min(CGFloat(limit), ceil(value))))
        }
        if rows > 0 && columns > 0 {
            var bgFirstRow = floorIndex(rowYStart, limit: rows)
            var bgLastRow = ceilIndex(rowYEnd, limit: rows - 1)
            if padding.top, paintRect.minY < grid.minY {
                bgFirstRow = 0
                bgLastRow = max(bgLastRow, 0)
            }
            if padding.bottom, paintRect.maxY > grid.maxY {
                bgLastRow = rows - 1
                bgFirstRow = min(bgFirstRow, rows - 1)
            }
            var bgMinCol = floorIndex((paintRect.minX - horizontalInset) / safeCellWidth, limit: columns)
            var bgMaxCol = ceilIndex((paintRect.maxX - horizontalInset) / safeCellWidth, limit: columns - 1)
            if padding.horizontal {
                if paintRect.minX < grid.minX {
                    bgMinCol = 0
                    bgMaxCol = max(bgMaxCol, 0)
                }
                if paintRect.maxX > grid.maxX {
                    bgMaxCol = columns - 1
                    bgMinCol = min(bgMinCol, columns - 1)
                }
            }
            if bgFirstRow <= bgLastRow && bgMinCol <= bgMaxCol {
                for r in bgFirstRow...bgLastRow {
                    let rowCells = cachedRows[r]
                    let colLimit = min(bgMaxCol, rowCells.count - 1)
                    guard bgMinCol <= colLimit else { continue }
                    let cellY = topInset + (CGFloat(r) - historyScrollFraction) * cellHeight
                    let upper = (padding.top && r == 0) ? bounds.minY : max(grid.minY, cellY)
                    let lower = (padding.bottom && r == rows - 1) ? bounds.maxY : min(grid.maxY, cellY + cellHeight)
                    let spanHeight = max(0, lower - upper)
                    guard spanHeight > 0, upper < paintRect.maxY, lower > paintRect.minY else { continue }
                    var c = bgMinCol
                    while c <= colLimit {
                        let cell = rowCells[c]
                        guard cell.backgroundRGB != frameBackground || cell.fillsMaterialBackground else {
                            c += 1
                            continue
                        }
                        let spanRGB = cell.backgroundRGB
                        let firstCol = cell.column
                        var lastCol = firstCol
                        c += 1
                        while c <= colLimit {
                            let next = rowCells[c]
                            guard (next.backgroundRGB != frameBackground || next.fillsMaterialBackground),
                                  next.backgroundRGB == spanRGB,
                                  next.column == lastCol + 1 else { break }
                            lastCol = next.column
                            c += 1
                        }
                        let left = (padding.horizontal && firstCol == 0) ? bounds.minX : horizontalInset + CGFloat(firstCol) * cellWidth
                        let right = (padding.horizontal && lastCol == columns - 1) ? bounds.maxX : horizontalInset + CGFloat(lastCol + 1) * cellWidth
                        let rect = NSRect(x: left, y: upper, width: max(0, right - left), height: spanHeight)
                        if rect.intersects(paintRect) {
                            frameColor(spanRGB, space: space).setFill()
                            rect.fill()
                            #if DEBUG
                            debugBackgroundFillCalls += 1
                            #endif
                        }
                    }
                }
            }
        }
        let selectionClipPath = drawSelection(host: host, color: renderColor(frameSelectionBackground, space: space), space: space, dirtyRect: paintRect)
        if !cachedHasSelection, host.renderIsCopyAnimating {
            host.renderStopCopyShine()
        }
        let visibleFirstRow = floorIndex(rowYStart, limit: rows)
        let visibleLastRow = ceilIndex(rowYEnd, limit: rows - 1)
        if cachedHasSearchHighlights, visibleFirstRow <= visibleLastRow, columns > 0 {
            let searchMinCol = floorIndex((paintRect.minX - horizontalInset) / safeCellWidth, limit: columns)
            let searchMaxCol = ceilIndex((paintRect.maxX - horizontalInset) / safeCellWidth, limit: columns - 1)
            if searchMinCol <= searchMaxCol {
                let activeColor = NSColor(rgb: dark ? 0x805d39 : 0xe7b471)
                let matchColor = NSColor(rgb: dark ? 0x635635 : 0xf5e4ab)
                for r in visibleFirstRow...visibleLastRow where r < rowHasSearchHighlight.count && rowHasSearchHighlight[r] {
                    let rowCells = cachedRows[r]
                    let colLimit = min(searchMaxCol, rowCells.count - 1)
                    guard searchMinCol <= colLimit else { continue }
                    let rowY = topInset + (CGFloat(r) - historyScrollFraction) * cellHeight
                    guard rowY < paintRect.maxY, rowY + cellHeight > paintRect.minY else { continue }
                    var c = searchMinCol
                    while c <= colLimit {
                        let cell = rowCells[c]
                        guard cell.searchMatch || cell.searchActive else {
                            c += 1
                            continue
                        }
                        let isActive = cell.searchActive
                        let firstCol = cell.column
                        var lastCol = firstCol
                        c += 1
                        while c <= colLimit {
                            let next = rowCells[c]
                            guard (next.searchMatch || next.searchActive),
                                  next.searchActive == isActive,
                                  next.column == lastCol + 1 else { break }
                            lastCol = next.column
                            c += 1
                        }
                        let rect = NSRect(
                            x: horizontalInset + CGFloat(firstCol) * cellWidth,
                            y: rowY,
                            width: CGFloat(lastCol - firstCol + 1) * cellWidth,
                            height: cellHeight
                        )
                        if rect.intersects(paintRect) {
                            (isActive ? activeColor : matchColor).setFill()
                            rect.fill()
                        }
                    }
                }
            }
        }
        drawImages(TerminalInlineImages.Layer.belowText)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        if historyScrollFraction > 0 { NSBezierPath(rect: NSRect(x: horizontalInset, y: topInset, width: CGFloat(columns) * cellWidth, height: CGFloat(viewportRows) * cellHeight)).addClip() }
        let font = host.renderFont
        let textStyles = host.renderTextStyles
        let gap = max(0, cellHeight - (font.ascender - font.descender + font.leading))
        let baselineOffset = (cellHeight * backingScale - ((-font.descender + gap / 2) * backingScale).rounded()) / backingScale
        let strokeThickness = max(1 / backingScale, font.underlineThickness)
        func hasTrailingSpace(after item: RenderCell) -> Bool {
            let nextCol = item.column + item.width
            guard nextCol < columns, let next = cellAt(column: nextCol, row: item.row) else { return false }
            return (next.text.isEmpty || next.text == " " || next.text == "\u{2002}") &&
                next.backgroundRGB == item.backgroundRGB && next.selected == item.selected
        }
        func drawCellItem(_ item: RenderCell, foreground: NSColor, attributes: [NSAttributedString.Key: Any]) {
            var itemRect = host.renderCellRect(item.column, item.row)
            if item.width > 1 { itemRect.size.width *= CGFloat(item.width) }
            var customDrawn = TerminalCustomGlyphs.drawSprite(
                item.text,
                in: itemRect,
                color: foreground,
                strokeThickness: strokeThickness
            )
            if !customDrawn, TerminalCustomGlyphs.containsPUA(item.text),
               let context = NSGraphicsContext.current?.cgContext {
                customDrawn = puaIconRenderer.draw(
                    item.text,
                    in: itemRect,
                    cellWidthCount: item.width,
                    trailingSpaceAvailable: hasTrailingSpace(after: item),
                    primaryFont: font,
                    fallbackPostScriptNames: typography.fallbackPostScriptNames,
                    color: foreground,
                    context: context
                )
            }
            if customDrawn {
                if item.underline || item.strike {
                    let baseline = itemRect.minY + baselineOffset
                    foreground.setFill()
                    if item.underline {
                        NSRect(x: itemRect.minX, y: baseline - font.underlinePosition, width: itemRect.width, height: strokeThickness).fill()
                    }
                    if item.strike {
                        NSRect(x: itemRect.minX, y: baseline - font.xHeight / 2, width: itemRect.width, height: strokeThickness).fill()
                    }
                }
            } else if let selectedFont = attributes[.font] as? NSFont,
                      let context = NSGraphicsContext.current?.cgContext {
                let baseline = itemRect.minY + baselineOffset
                let singleCell = [TerminalGlyphRunCell(column: item.column, width: item.width, text: item.text)]
                let fakeBold = attributes[.strokeWidth] != nil
                let fakeItalic = attributes[.obliqueness] != nil
                if glyphShaper.drawASCII(item.text, cells: singleCell, font: selectedFont, ligatures: false,
                                         origin: NSPoint(x: itemRect.minX, y: baseline), cellWidth: cellWidth,
                                         color: foreground, context: context, fakeBold: fakeBold, fakeItalic: fakeItalic) {
                    #if DEBUG
                    debugASCIIFastPathRuns += 1
                    #endif
                    foreground.setFill()
                    if item.underline { NSRect(x: itemRect.minX, y: baseline - font.underlinePosition, width: itemRect.width, height: strokeThickness).fill() }
                    if item.strike { NSRect(x: itemRect.minX, y: baseline - font.xHeight / 2, width: itemRect.width, height: strokeThickness).fill() }
                } else if let shape = glyphShaper.shape(item.text, font: selectedFont, ligatures: false) {
                    glyphShaper.draw(shape, cells: singleCell,
                        origin: NSPoint(x: itemRect.minX, y: baseline), cellWidth: cellWidth, color: foreground, context: context,
                        fakeBold: fakeBold, fakeItalic: fakeItalic)
                    foreground.setFill()
                    if item.underline { NSRect(x: itemRect.minX, y: baseline - font.underlinePosition, width: itemRect.width, height: strokeThickness).fill() }
                    if item.strike { NSRect(x: itemRect.minX, y: baseline - font.xHeight / 2, width: itemRect.width, height: strokeThickness).fill() }
                } else {
                    (item.text as NSString).draw(at: NSPoint(x: itemRect.minX, y: itemRect.minY + baselineOffset - font.ascender.rounded()), withAttributes: attributes)
                }
            } else {
                (item.text as NSString).draw(at: NSPoint(x: itemRect.minX, y: itemRect.minY + baselineOffset - font.ascender.rounded()), withAttributes: attributes)
            }
        }
        if visibleFirstRow <= visibleLastRow {
            let searchTextForeground = renderColor(renderTheme.role("foreground", fallback: theme.foreground, space: space), space: space)
            let padLeft = cellWidth * 0.5
            let padRight = cellWidth * 1.25
            let activeCursorRow = cursor.visible ? Int(cursor.row) : -1
            let activeCursorCol = cursor.visible ? max(0, Int(cursor.column) - (cursor.wide_tail ? 1 : 0)) : -1
            let cgContext = NSGraphicsContext.current?.cgContext
            for r in visibleFirstRow...visibleLastRow {
                let rowCells = cachedRows[r]
                guard !rowCells.isEmpty else { continue }
                let rowRect = host.renderCellRect(0, r)
                if rowRect.maxY < paintRect.minY || rowRect.minY > paintRect.maxY { continue }
                let rowCursorCol = (r == activeCursorRow) ? activeCursorCol : -1
                if !cachedRowGroups[r].valid || cachedRowGroups[r].cursorColumn != rowCursorCol {
                    let rawGroups = TerminalTextRuns.groups(rowCells, cursor: cursor)
                    var built: [CachedTextGroup] = []
                    built.reserveCapacity(rawGroups.count)
                    for group in rawGroups {
                        guard let first = group.first else { continue }
                        let end = group.last.map { $0.column + $0.width } ?? first.column + first.width
                        var combined = ""
                        var runCells: [TerminalGlyphRunCell] = []
                        runCells.reserveCapacity(group.count)
                        var allSpaces = true
                        for item in group {
                            combined.append(item.text)
                            runCells.append(TerminalGlyphRunCell(column: item.column, width: item.width, text: item.text))
                            if item.text != " " { allSpaces = false }
                        }
                        let isBlank = !first.underline && !first.strike && allSpaces
                        built.append(CachedTextGroup(
                            cells: group,
                            runCells: runCells,
                            text: combined,
                            startColumn: first.column,
                            endColumn: end,
                            isBlank: isBlank
                        ))
                    }
                    cachedRowGroups[r] = CachedRowGroups(valid: true, cursorColumn: rowCursorCol, groups: built)
                }
                let groups = cachedRowGroups[r].groups
                for group in groups {
                    guard !group.isBlank, let cell = group.cells.first else { continue }
                    let groupMinX = horizontalInset + CGFloat(group.startColumn) * cellWidth
                    let groupMaxX = horizontalInset + CGFloat(group.endColumn) * cellWidth
                    if groupMaxX + padRight < paintRect.minX || groupMinX - padLeft > paintRect.maxX { continue }
                    let rect = host.renderCellRect(cell.column, cell.row)
                    let foreground = cell.searchMatch || cell.searchActive ? searchTextForeground : cell.foreground
                    let attributes = textStyles.attributes(text: group.text, bold: cell.bold, italic: cell.italic,
                        foreground: foreground, underline: cell.underline, strike: cell.strike)
                    if group.cells.count > 1, let selectedFont = attributes[.font] as? NSFont, let context = cgContext {
                        let baseline = rect.minY + baselineOffset
                        let fakeBold = attributes[.strokeWidth] != nil
                        let fakeItalic = attributes[.obliqueness] != nil
                        var drewBatch = false
                        if glyphShaper.drawASCII(group.text, cells: group.runCells, font: selectedFont, ligatures: typography.ligatures,
                                                 origin: NSPoint(x: rect.minX, y: baseline), cellWidth: cellWidth,
                                                 color: foreground, context: context, fakeBold: fakeBold, fakeItalic: fakeItalic) {
                            drewBatch = true
                            #if DEBUG
                            debugBatchedRuns += 1
                            debugASCIIFastPathRuns += 1
                            #endif
                        } else if let shape = glyphShaper.shape(group.text, font: selectedFont, ligatures: typography.ligatures) {
                            drewBatch = true
                            #if DEBUG
                            debugBatchedRuns += 1
                            if typography.ligatures { debugShapedRuns += 1 }
                            #endif
                            glyphShaper.draw(shape, cells: group.runCells,
                                origin: NSPoint(x: rect.minX, y: baseline), cellWidth: cellWidth, color: foreground, context: context,
                                fakeBold: fakeBold, fakeItalic: fakeItalic)
                        }
                        if drewBatch {
                            if cell.underline || cell.strike {
                                let width = CGFloat(group.endColumn - group.startColumn) * cellWidth
                                foreground.setFill()
                                if cell.underline { NSRect(x: rect.minX, y: baseline - font.underlinePosition, width: width, height: strokeThickness).fill() }
                                if cell.strike { NSRect(x: rect.minX, y: baseline - font.xHeight / 2, width: width, height: strokeThickness).fill() }
                            }
                            continue
                        }
                    }
                    for item in group.cells where item.text != " " || item.underline || item.strike {
                        drawCellItem(item, foreground: foreground, attributes: attributes)
                    }
                }
            }
        }
        if let selectionClipPath, let shineProgress = host.renderCopyShineProgress {
            drawCopyShine(over: selectionClipPath, progress: shineProgress, dark: dark)
        }
        if cursorInViewport, cursor.visible, !host.renderHasMarkedText {
            let column = max(0, Int(cursor.column) - (cursor.wide_tail ? 1 : 0))
            let row = Int(cursor.row)
            var rect = host.renderCellRect(column, row)
            if cursor.wide_tail || cellAt(column: column, row: row)?.width == 2 {
                rect.size.width *= 2
            }
            let paintCursorRect = rect.insetBy(dx: -1, dy: -1)
            lastCursorPaintRect = paintCursorRect
            let active = host.renderTerminalFocused
            let rawCursor = cursor.has_color ? cursor.color : theme.cursor
            let cursorColor = rawCursor == theme.cursor ? renderTheme.role("cursor", fallback: rawCursor, space: space) : rawCursor
            let cursorVisualRect: NSRect
            if cursor.style == 0 { cursorVisualRect = NSRect(x: rect.minX, y: rect.minY, width: 2, height: rect.height) }
            else if cursor.style == 2 { cursorVisualRect = NSRect(x: rect.minX, y: rect.maxY - 2, width: rect.width, height: 2) }
            else { cursorVisualRect = rect }
            if active && host.renderPresentationEligible {
                host.renderObserveCursorOverlay(
                    cursorRectInTerminal: cursorVisualRect,
                    colorRGB: cursorColor,
                    gridColumn: column,
                    gridRow: row
                )
            }
            if paintCursorRect.intersects(paintRect) {
                renderColor(cursorColor, space: space).withAlphaComponent(active ? 0.6 : 0.35).set()
                if !active { NSBezierPath(rect: rect.insetBy(dx: 0.5, dy: 0.5)).stroke() }
                else if !cursor.blinking || host.renderBlink {
                    if cursor.style == 0 { cursorVisualRect.fill() }
                    else if cursor.style == 2 { cursorVisualRect.fill() }
                    else if cursor.style == 3 { NSBezierPath(rect: rect.insetBy(dx: 0.5, dy: 0.5)).stroke() }
                    else if let cursorText = host.renderSelectedTheme?.cursorText {
                        renderColor(cursorColor, space: space).setFill(); rect.fill()
                        if let cell = cellAt(column: column, row: row), !cell.text.isEmpty {
                            let cursorFg = renderColor(renderTheme.role("cursorText", fallback: cursorText, space: space), space: space)
                            let attributes = textStyles.attributes(text: cell.text, bold: cell.bold, italic: cell.italic,
                                foreground: cursorFg, underline: cell.underline, strike: cell.strike)
                            drawCellItem(cell, foreground: cursorFg, attributes: attributes)
                        }
                    } else { rect.fill(using: .sourceOver) }
                }
            }
        } else {
            lastCursorPaintRect = nil
        }
        drawImages(TerminalInlineImages.Layer.aboveText)
        if host.renderHasMarkedText {
            host.renderCompositionLayout()?.draw(
                selection: host.renderMarkedSelection,
                selectionColor: renderColor(frameSelectionBackground, space: space),
                selectionForeground: renderColor(frameSelectionForeground, space: space),
                caretColor: renderColor(renderTheme.role("cursor", fallback: theme.cursor, space: space), space: space)
            )
        }
        host.renderSyncCursorBlinkTimer(resolvedCursor: cursor, inViewport: cursorInViewport, resetInterval: false)
    }

    private func observeCursorOverlayIfNeeded(
        host: TerminalRenderHost,
        cursorInViewport: Bool,
        theme: WorkspaceThemeRoles,
        space: TerminalRenderColorSpace
    ) {
        guard cursorInViewport, cursor.visible, !host.renderHasMarkedText else {
            lastCursorPaintRect = nil
            return
        }
        let column = max(0, Int(cursor.column) - (cursor.wide_tail ? 1 : 0))
        let row = Int(cursor.row)
        var rect = host.renderCellRect(column, row)
        if cursor.wide_tail || cellAt(column: column, row: row)?.width == 2 {
            rect.size.width *= 2
        }
        lastCursorPaintRect = rect.insetBy(dx: -1, dy: -1)
        let rawCursor = cursor.has_color ? cursor.color : theme.cursor
        let cursorColor = rawCursor == theme.cursor ? host.renderTheme.role("cursor", fallback: rawCursor, space: space) : rawCursor
        let cursorVisualRect: NSRect
        if cursor.style == 0 { cursorVisualRect = NSRect(x: rect.minX, y: rect.minY, width: 2, height: rect.height) }
        else if cursor.style == 2 { cursorVisualRect = NSRect(x: rect.minX, y: rect.maxY - 2, width: rect.width, height: 2) }
        else { cursorVisualRect = rect }
        if host.renderTerminalFocused && host.renderPresentationEligible {
            host.renderObserveCursorOverlay(
                cursorRectInTerminal: cursorVisualRect,
                colorRGB: cursorColor,
                gridColumn: column,
                gridRow: row
            )
        }
    }

    // MARK: - Metal Frame Submission

    /// Prepares per-row Metal quads in-place and returns a zero-copy chunked submission
    /// referencing `cachedMetalRowQuads` directly (eliminating per-frame flat array flattening).
    private func buildMetalChunkedSubmission(
        using renderer: TerminalMetalRenderer,
        fillRGB: UInt32,
        frameBackground: UInt32,
        viewportRows: Int,
        columns: Int,
        cursorInViewport: Bool
    ) -> TerminalMetalChunkedSubmission {
        guard let host else {
            return TerminalMetalChunkedSubmission(
                clearColor: MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0),
                viewportWidthPx: 1,
                viewportHeightPx: 1,
                rows: [],
                activeRowCount: 0,
                cursorQuad: nil,
                totalSolidCount: 0,
                totalGlyphCount: 0
            )
        }
        let bounds = host.renderBounds
        let scale = max(1, host.renderBackingScale)
        let scaleF = Float(scale)
        let vpW = max(1, Int((bounds.width * scale).rounded()))
        let vpH = max(1, Int((bounds.height * scale).rounded()))
        let clearColor: MTLClearColor
        if usesDefaultMaterial {
            clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        } else {
            clearColor = MTLClearColor(
                red: Double((fillRGB >> 16) & 255) / 255.0,
                green: Double((fillRGB >> 8) & 255) / 255.0,
                blue: Double(fillRGB & 255) / 255.0,
                alpha: 1.0
            )
        }
        let rows = cachedTotalRows
        let atlas = renderer.atlas
        let cellWidth = host.renderCellWidth
        let cellHeight = host.renderCellHeight
        let horizontalInset = host.renderHorizontalInset
        let topInset = host.renderTopInset
        let historyScrollFraction = host.renderHistoryScrollFraction
        let dark = host.renderDark
        let typography = host.renderTypography
        let selectionPreferences = host.renderSelectionPreferences
        let colorPreferences = host.renderColorPreferences
        let font = host.renderFont
        let textStyles = host.renderTextStyles
        let geoKey = MetalFrameGeometryKey(
            boundsWidth: bounds.width,
            boundsHeight: bounds.height,
            backingScale: scale,
            cellWidth: cellWidth,
            cellHeight: cellHeight,
            horizontalInset: horizontalInset,
            topInset: topInset,
            historyScrollFraction: historyScrollFraction,
            frameBackground: frameBackground,
            frameSelectionBackground: frameSelectionBackground,
            dark: dark,
            themeRevision: host.renderThemeRevision,
            paddingEdges: cachedPaddingEdges,
            selectionPreferences: selectionPreferences,
            colorPreferences: colorPreferences,
            fontSmoothing: typography.fontSmoothing,
            ligatures: typography.ligatures,
            columns: columns,
            rows: rows,
            atlasID: ObjectIdentifier(atlas),
            textStylesID: ObjectIdentifier(textStyles),
            fontID: ObjectIdentifier(font),
            fontSize: host.renderFontSize
        )
        if cachedMetalRowQuads.count < rows {
            cachedMetalRowQuads.reserveCapacity(rows)
            while cachedMetalRowQuads.count < rows { cachedMetalRowQuads.append(TerminalMetalRowQuads()) }
        } else if cachedMetalRowQuads.count > rows {
            cachedMetalRowQuads.removeLast(cachedMetalRowQuads.count - rows)
        }
        if cachedMetalGeometryKey != geoKey {
            for r in 0..<rows { cachedMetalRowQuads[r].valid = false }
            cachedMetalGeometryKey = geoKey
        }

        let grid = NSRect(x: horizontalInset, y: topInset, width: CGFloat(columns) * cellWidth, height: CGFloat(viewportRows) * cellHeight)
        let padding = cachedPaddingEdges
        let theme = host.renderThemeColors
        let renderTheme = host.renderTheme
        let space = colorPreferences.space
        let radiusPx = selectionPreferences.roundedCorners ? Float(min(3, cellWidth / 2, cellHeight / 2)) * scaleF : 0
        let themeSelRGBA = TerminalMetalRenderer.premultipliedRGBA(frameSelectionBackground)
        let searchActiveRGBA = TerminalMetalRenderer.premultipliedRGBA(dark ? 0x805d39 : 0xe7b471)
        let searchMatchRGBA = TerminalMetalRenderer.premultipliedRGBA(dark ? 0x635635 : 0xf5e4ab)
        let gap = max(0, cellHeight - (font.ascender - font.descender + font.leading))
        let baselineOffset = (cellHeight * scale - ((-font.descender + gap / 2) * scale).rounded()) / scale
        let strokeThickness = max(1 / scale, font.underlineThickness)
        let searchTextFgRGB = renderTheme.role("foreground", fallback: theme.foreground, space: space)
        let activeCursorRow = cursor.visible ? Int(cursor.row) : -1
        let activeCursorCol = cursor.visible ? max(0, Int(cursor.column) - (cursor.wide_tail ? 1 : 0)) : -1
        let smoothing = typography.fontSmoothing
        let cellWPx = Float(cellWidth * scale)

        func appendGlyph(
            into rowGlyphs: inout [TerminalMetalGlyphQuad],
            lookup: TerminalMetalGlyphAtlas.LockedLookup,
            _ glyph: CGGlyph,
            ctFont: CTFont,
            penXPx: Float,
            baselineYPx: Float,
            fgRGBA: SIMD4<Float>,
            fakeBold: Bool,
            fakeItalic: Bool
        ) {
            let entry = lookup.entry(
                for: glyph,
                font: ctFont,
                scale: scale,
                fakeBold: fakeBold,
                fakeItalic: fakeItalic,
                fontSmoothing: smoothing
            )
            guard !entry.isEmpty else { return }
            rowGlyphs.append(TerminalMetalGlyphQuad(
                origin: SIMD2<Float>((penXPx + entry.bearingX).rounded(), (baselineYPx + entry.bearingY).rounded()),
                size: SIMD2<Float>(entry.pixelWidth, entry.pixelHeight),
                uvOrigin: entry.uvOrigin,
                uvSize: entry.uvSize,
                color: fgRGBA,
                atlasKind: entry.isColor ? 1 : 0
            ))
        }

        var totalSolidCount = 0
        var totalGlyphCount = 0

        // Rebuild missing/dirty rows with at most 1 retry if either atlas overflows & swaps mid-frame.
        for attempt in 0..<2 {
            let startMonoGen = atlas.monoGeneration
            let startColorGen = atlas.colorGeneration
            totalSolidCount = 0
            totalGlyphCount = 0
            var overflowedMidFrame = false

            for r in 0..<rows {
                let rowCursorCol = (r == activeCursorRow) ? activeCursorCol : -1
                if cachedMetalRowQuads[r].valid,
                   cachedMetalRowQuads[r].cursorColumn == rowCursorCol,
                   cachedMetalRowQuads[r].monoAtlasGeneration == startMonoGen,
                   cachedMetalRowQuads[r].colorAtlasGeneration == startColorGen {
                    totalSolidCount += cachedMetalRowQuads[r].solids.count
                    totalGlyphCount += cachedMetalRowQuads[r].glyphs.count
                    atlas.recordCacheHits(cachedMetalRowQuads[r].glyphs.count)
                    #if DEBUG
                    debugMetalRowQuadHits += 1
                    #endif
                    continue
                }

                var rowSolids = cachedMetalRowQuads[r].solids
                var rowGlyphs = cachedMetalRowQuads[r].glyphs
                cachedMetalRowQuads[r].solids = []
                cachedMetalRowQuads[r].glyphs = []
                rowSolids.removeAll(keepingCapacity: true)
                rowGlyphs.removeAll(keepingCapacity: true)

                let rowCells = cachedRows[r]
                if !rowCells.isEmpty && columns > 0 {
                    // 1. Coalesced cell backgrounds for row `r`
                    let cellY = topInset + (CGFloat(r) - historyScrollFraction) * cellHeight
                    let upper = (padding.top && r == 0) ? bounds.minY : max(grid.minY, cellY)
                    let lower = (padding.bottom && r == rows - 1) ? bounds.maxY : min(grid.maxY, cellY + cellHeight)
                    let spanHeight = max(0, lower - upper)
                    if spanHeight > 0 {
                        var c = 0
                        let count = rowCells.count
                        while c < count {
                            let cell = rowCells[c]
                            guard cell.backgroundRGB != frameBackground || cell.fillsMaterialBackground else {
                                c += 1
                                continue
                            }
                            let spanRGB = cell.backgroundRGB
                            let firstCol = cell.column
                            var lastCol = firstCol
                            c += 1
                            while c < count {
                                let next = rowCells[c]
                                guard (next.backgroundRGB != frameBackground || next.fillsMaterialBackground),
                                      next.backgroundRGB == spanRGB,
                                      next.column == lastCol + 1 else { break }
                                lastCol = next.column
                                c += 1
                            }
                            let left = (padding.horizontal && firstCol == 0) ? bounds.minX : horizontalInset + CGFloat(firstCol) * cellWidth
                            let right = (padding.horizontal && lastCol == columns - 1) ? bounds.maxX : horizontalInset + CGFloat(lastCol + 1) * cellWidth
                            let w = max(0, right - left)
                            if w > 0 {
                                rowSolids.append(TerminalMetalSolidQuad(
                                    origin: SIMD2<Float>(Float(left) * scaleF, Float(upper) * scaleF),
                                    size: SIMD2<Float>(Float(w) * scaleF, Float(spanHeight) * scaleF),
                                    color: TerminalMetalRenderer.premultipliedRGBA(spanRGB),
                                    params: .zero
                                ))
                            }
                        }
                    }

                    // 2. Selection spans for row `r`
                    if cachedHasSelection && r < rowHasSelection.count && rowHasSelection[r] {
                        var start = 0
                        while start < rowCells.count {
                            guard rowCells[start].selected else { start += 1; continue }
                            var end = start
                            while end + 1 < rowCells.count, rowCells[end + 1].selected,
                                  rowCells[end + 1].column == rowCells[end].column + 1 {
                                end += 1
                            }
                            let firstCol = rowCells[start].column
                            let lastCol = rowCells[end].column
                            var rect = host.renderCellRect(firstCol, r).union(host.renderCellRect(lastCol, r))
                            if firstCol == 0 { rect.size.width += rect.minX; rect.origin.x = 0 }
                            if lastCol == columns - 1 { rect.size.width = max(0, bounds.maxX - rect.minX) }
                            // Match CoreGraphics `drawSelection`: round exposed span corners and
                            // keep corners square where the row above or below is also selected.
                            // Bitmask: 1 = TL, 2 = TR, 4 = BL, 8 = BR.
                            var cornerMask: UInt32 = 0
                            if radiusPx > 0 {
                                if !isCellSelected(row: r - 1, column: firstCol) { cornerMask |= 1 }
                                if !isCellSelected(row: r - 1, column: lastCol) { cornerMask |= 2 }
                                if !isCellSelected(row: r + 1, column: firstCol) { cornerMask |= 4 }
                                if !isCellSelected(row: r + 1, column: lastCol) { cornerMask |= 8 }
                            }
                            if selectionPreferences.background == .theme {
                                let quadParams = cornerMask != 0 ? SIMD4<Float>(radiusPx, 0, Float(cornerMask), 0) : .zero
                                rowSolids.append(TerminalMetalSolidQuad(
                                    origin: SIMD2<Float>(Float(rect.minX) * scaleF, Float(rect.minY) * scaleF),
                                    size: SIMD2<Float>(Float(rect.width) * scaleF, Float(rect.height) * scaleF),
                                    color: themeSelRGBA,
                                    params: quadParams
                                ))
                            } else {
                                for cell in rowCells[start...end] where !cell.selectionBackgroundUsesMaterial {
                                    var part = host.renderCellRect(cell.column, r)
                                    if cell.column == firstCol { let right = part.maxX; part.origin.x = rect.minX; part.size.width = right - rect.minX }
                                    if cell.column == lastCol { part.size.width = rect.maxX - part.minX }
                                    var cellMask: UInt32 = 0
                                    if cornerMask != 0 {
                                        if cell.column == firstCol { cellMask |= (cornerMask & (1 | 4)) }
                                        if cell.column == lastCol { cellMask |= (cornerMask & (2 | 8)) }
                                    }
                                    let cellParams = cellMask != 0 ? SIMD4<Float>(radiusPx, 0, Float(cellMask), 0) : .zero
                                    rowSolids.append(TerminalMetalSolidQuad(
                                        origin: SIMD2<Float>(Float(part.minX) * scaleF, Float(part.minY) * scaleF),
                                        size: SIMD2<Float>(Float(part.width) * scaleF, Float(part.height) * scaleF),
                                        color: TerminalMetalRenderer.premultipliedRGBA(cell.selectionBackgroundRGB),
                                        params: cellParams
                                    ))
                                }
                            }
                            start = end + 1
                        }
                    }

                    // 3. Search highlights for row `r`
                    if cachedHasSearchHighlights && r < rowHasSearchHighlight.count && rowHasSearchHighlight[r] {
                        let rowY = topInset + (CGFloat(r) - historyScrollFraction) * cellHeight
                        var c = 0
                        while c < rowCells.count {
                            let cell = rowCells[c]
                            guard cell.searchMatch || cell.searchActive else { c += 1; continue }
                            let isActive = cell.searchActive
                            let firstCol = cell.column
                            var lastCol = firstCol
                            c += 1
                            while c < rowCells.count {
                                let next = rowCells[c]
                                guard (next.searchMatch || next.searchActive), next.searchActive == isActive,
                                      next.column == lastCol + 1 else { break }
                                lastCol = next.column
                                c += 1
                            }
                            rowSolids.append(TerminalMetalSolidQuad(
                                origin: SIMD2<Float>(Float(horizontalInset + CGFloat(firstCol) * cellWidth) * scaleF, Float(rowY) * scaleF),
                                size: SIMD2<Float>(Float(CGFloat(lastCol - firstCol + 1) * cellWidth) * scaleF, Float(cellHeight) * scaleF),
                                color: isActive ? searchActiveRGBA : searchMatchRGBA,
                                params: .zero
                            ))
                        }
                    }

                    // 4. Glyphs + underlines + strikethroughs for row `r`.
                    // Build text groups on the fly without persisting `cachedRowGroups` when Metal
                    // already caches the compiled quads in `cachedMetalRowQuads[r]`, avoiding ~1.5 MB
                    // of duplicate `[RenderCell]` slices on the heap.
                    if r < cachedRowGroups.count && !cachedRowGroups[r].groups.isEmpty {
                        cachedRowGroups[r].valid = false
                        cachedRowGroups[r].groups.removeAll(keepingCapacity: false)
                    }
                    let rawGroups = TerminalTextRuns.groups(rowCells, cursor: cursor)
                    var groupRunCells: [TerminalGlyphRunCell] = []
                    var groupCombined = ""

                    for groupCells in rawGroups {
                        guard let firstCell = groupCells.first else { continue }
                        let endColumn = groupCells.last.map { $0.column + $0.width } ?? firstCell.column + firstCell.width
                        groupCombined.removeAll(keepingCapacity: true)
                        groupRunCells.removeAll(keepingCapacity: true)
                        if groupRunCells.capacity < groupCells.count {
                            groupRunCells.reserveCapacity(groupCells.count)
                        }
                        var allSpaces = true
                        for item in groupCells {
                            groupCombined.append(item.text)
                            groupRunCells.append(TerminalGlyphRunCell(column: item.column, width: item.width, text: item.text))
                            if item.text != " " { allSpaces = false }
                        }
                        guard firstCell.underline || firstCell.strike || !allSpaces else { continue }
                        let rect = host.renderCellRect(firstCell.column, firstCell.row)
                        let fgRGB = firstCell.searchMatch || firstCell.searchActive ? searchTextFgRGB : firstCell.foregroundRGB
                        let fgRGBA = TerminalMetalRenderer.straightRGBA(fgRGB)
                        let resolvedStyle = textStyles.resolveFontAndStyle(
                            text: groupCombined,
                            bold: firstCell.bold,
                            italic: firstCell.italic
                        )
                        let selectedFont = resolvedStyle.font
                        let fakeBold = resolvedStyle.fakeBold
                        let fakeItalic = resolvedStyle.fakeItalic
                        let baseline = rect.minY + baselineOffset
                        let baselinePx = Float(baseline * scale)
                        let originXPx = Float(rect.minX * scale)

                        if firstCell.underline || firstCell.strike {
                            let lineW = Float(CGFloat(endColumn - firstCell.column) * cellWidth) * scaleF
                            let lineH = Float(strokeThickness) * scaleF
                            if firstCell.underline {
                                rowSolids.append(TerminalMetalSolidQuad(
                                    origin: SIMD2<Float>(originXPx, Float((baseline - font.underlinePosition) * scale)),
                                    size: SIMD2<Float>(lineW, lineH),
                                    color: fgRGBA,
                                    params: .zero
                                ))
                            }
                            if firstCell.strike {
                                rowSolids.append(TerminalMetalSolidQuad(
                                    origin: SIMD2<Float>(originXPx, Float((baseline - font.xHeight / 2) * scale)),
                                    size: SIMD2<Float>(lineW, lineH),
                                    color: fgRGBA,
                                    params: .zero
                                ))
                            }
                        }

                        // Zero-allocation ASCII LUT fast path (single atlas lock for the whole text group).
                        let emittedASCII = atlas.withLockedLookup { lookup in
                            glyphShaper.forEachASCIIGlyph(
                                groupCombined,
                                cells: groupRunCells,
                                font: selectedFont,
                                ligatures: groupCells.count > 1 ? typography.ligatures : false
                            ) { ctFont, glyph, colOffset in
                                appendGlyph(
                                    into: &rowGlyphs,
                                    lookup: lookup,
                                    glyph,
                                    ctFont: ctFont,
                                    penXPx: originXPx + Float(colOffset) * cellWPx,
                                    baselineYPx: baselinePx,
                                    fgRGBA: fgRGBA,
                                    fakeBold: fakeBold,
                                    fakeItalic: fakeItalic
                                )
                            }
                        }
                        if emittedASCII { continue }

                        // Single-cell procedural sprites (Powerline / Block elements)
                        if groupCells.count == 1,
                           let sprite = atlas.spriteEntry(
                               text: firstCell.text,
                               cellWidthPx: max(1, Int((cellWidth * CGFloat(max(1, firstCell.width)) * scale).rounded())),
                               cellHeightPx: max(1, Int((cellHeight * scale).rounded())),
                               strokeThickness: strokeThickness,
                               scale: scale
                           ) {
                            rowGlyphs.append(TerminalMetalGlyphQuad(
                                origin: SIMD2<Float>(originXPx, Float(rect.minY * scale)),
                                size: SIMD2<Float>(sprite.pixelWidth, sprite.pixelHeight),
                                uvOrigin: sprite.uvOrigin,
                                uvSize: sprite.uvSize,
                                color: fgRGBA,
                                atlasKind: 0
                            ))
                            continue
                        }

                        // General CoreText shaped path (CJK, ligatures, emoji, Nerd Fonts, combining marks)
                        if let shape = glyphShaper.shape(
                            groupCombined,
                            font: selectedFont,
                            ligatures: groupCells.count > 1 ? typography.ligatures : false
                        ) {
                            metalClusterStartsScratch.removeAll(keepingCapacity: true)
                            metalClusterOwnersScratch.removeAll(keepingCapacity: true)
                            var offset = 0
                            for (idx, cell) in groupRunCells.enumerated() {
                                metalClusterStartsScratch.append(offset)
                                let utf16Len = cell.text.utf16.count
                                metalClusterOwnersScratch.append(contentsOf: repeatElement(idx, count: utf16Len))
                                offset += utf16Len
                            }
                            atlas.withLockedLookup { lookup in
                                for cluster in shape.clusters {
                                    guard cluster.start >= 0, cluster.end <= metalClusterOwnersScratch.count, cluster.start < cluster.end else { continue }
                                    let idx = metalClusterOwnersScratch[cluster.start]
                                    let colOffset = CGFloat(groupRunCells[idx].column - firstCell.column) * cellWidth
                                    let baseOffset = shape.offset(at: metalClusterStartsScratch[idx])
                                    cluster.forEachGlyph { g, pt in
                                        let gx = Float((rect.minX + colOffset + pt.x - baseOffset) * scale)
                                        let gy = Float((baseline - pt.y) * scale)
                                        appendGlyph(
                                            into: &rowGlyphs,
                                            lookup: lookup,
                                            g,
                                            ctFont: cluster.font,
                                            penXPx: gx,
                                            baselineYPx: gy,
                                            fgRGBA: fgRGBA,
                                            fakeBold: fakeBold,
                                            fakeItalic: fakeItalic
                                        )
                                    }
                                }
                            }
                        }
                    }
                }

                let genChanged = atlas.monoGeneration != startMonoGen || atlas.colorGeneration != startColorGen
                if genChanged && attempt == 0 {
                    // Atlas swapped texture mid-frame; retry once so every emitted quad references the new texture.
                    cachedMetalRowQuads[r].solids = rowSolids
                    cachedMetalRowQuads[r].glyphs = rowGlyphs
                    cachedMetalRowQuads[r].valid = false
                    overflowedMidFrame = true
                    break
                }

                cachedMetalRowQuads[r] = TerminalMetalRowQuads(
                    valid: true,
                    cursorColumn: rowCursorCol,
                    monoAtlasGeneration: atlas.monoGeneration,
                    colorAtlasGeneration: atlas.colorGeneration,
                    solids: rowSolids,
                    glyphs: rowGlyphs
                )
                totalSolidCount += rowSolids.count
                totalGlyphCount += rowGlyphs.count
                #if DEBUG
                debugMetalRowQuadRebuilds += 1
                #endif
            }

            if !overflowedMidFrame {
                break
            }
        }

        // 5. Cursor quad (never invalidates cached row quads on 2 Hz blink!)
        var cursorQuad: TerminalMetalSolidQuad?
        if cursorInViewport, cursor.visible, !host.renderHasMarkedText {
            let column = max(0, Int(cursor.column) - (cursor.wide_tail ? 1 : 0))
            let row = Int(cursor.row)
            var rect = host.renderCellRect(column, row)
            if cursor.wide_tail || cellAt(column: column, row: row)?.width == 2 {
                rect.size.width *= 2
            }
            let active = host.renderTerminalFocused
            let rawCursor = cursor.has_color ? cursor.color : theme.cursor
            let cursorColor = rawCursor == theme.cursor ? renderTheme.role("cursor", fallback: rawCursor, space: space) : rawCursor
            if !active {
                cursorQuad = TerminalMetalSolidQuad(
                    origin: SIMD2<Float>(Float(rect.minX) * scaleF, Float(rect.minY) * scaleF),
                    size: SIMD2<Float>(Float(rect.width) * scaleF, Float(rect.height) * scaleF),
                    color: TerminalMetalRenderer.premultipliedRGBA(cursorColor, alpha: 0.35),
                    params: SIMD4<Float>(0, max(1, scaleF), 0, 0)
                )
            } else if !cursor.blinking || host.renderBlink {
                if cursor.style == 0 {
                    cursorQuad = TerminalMetalSolidQuad(
                        origin: SIMD2<Float>(Float(rect.minX) * scaleF, Float(rect.minY) * scaleF),
                        size: SIMD2<Float>(2.0 * scaleF, Float(rect.height) * scaleF),
                        color: TerminalMetalRenderer.premultipliedRGBA(cursorColor, alpha: 0.6),
                        params: .zero
                    )
                } else if cursor.style == 2 {
                    cursorQuad = TerminalMetalSolidQuad(
                        origin: SIMD2<Float>(Float(rect.minX) * scaleF, Float(rect.maxY - 2) * scaleF),
                        size: SIMD2<Float>(Float(rect.width) * scaleF, 2.0 * scaleF),
                        color: TerminalMetalRenderer.premultipliedRGBA(cursorColor, alpha: 0.6),
                        params: .zero
                    )
                } else if cursor.style == 3 {
                    cursorQuad = TerminalMetalSolidQuad(
                        origin: SIMD2<Float>(Float(rect.minX) * scaleF, Float(rect.minY) * scaleF),
                        size: SIMD2<Float>(Float(rect.width) * scaleF, Float(rect.height) * scaleF),
                        color: TerminalMetalRenderer.premultipliedRGBA(cursorColor, alpha: 0.6),
                        params: SIMD4<Float>(0, max(1, scaleF), 0, 0)
                    )
                } else {
                    cursorQuad = TerminalMetalSolidQuad(
                        origin: SIMD2<Float>(Float(rect.minX) * scaleF, Float(rect.minY) * scaleF),
                        size: SIMD2<Float>(Float(rect.width) * scaleF, Float(rect.height) * scaleF),
                        color: TerminalMetalRenderer.premultipliedRGBA(cursorColor, alpha: host.renderSelectedTheme?.cursorText != nil ? 1.0 : 0.6),
                        params: .zero
                    )
                }
            }
        }
        if cursorQuad != nil {
            totalSolidCount += 1
        }

        let images = buildMetalImageQuads(host: host, renderer: renderer, columns: columns, viewportRows: viewportRows)
        return TerminalMetalChunkedSubmission(
            clearColor: clearColor,
            viewportWidthPx: vpW,
            viewportHeightPx: vpH,
            rows: cachedMetalRowQuads,
            activeRowCount: rows,
            cursorQuad: cursorQuad,
            totalSolidCount: totalSolidCount,
            totalGlyphCount: totalGlyphCount,
            images: images.quads,
            imageClip: images.clip
        )
    }

    /// Encodes the current cached terminal frame into instanced solid + glyph atlas quads for Metal rendering.
    /// Uses per-row quad caching (so 2 Hz cursor blink rebuilds 0 rows), reusable scratch arrays, zero-alloc
    /// ASCII glyph emission, lightweight font style lookup, and a single safe retry on mid-frame atlas swap.
    func buildMetalFrameSubmission(
        using renderer: TerminalMetalRenderer,
        fillRGB: UInt32,
        frameBackground: UInt32,
        viewportRows: Int,
        columns: Int,
        cursorInViewport: Bool
    ) -> TerminalMetalFrameSubmission {
        let chunked = buildMetalChunkedSubmission(
            using: renderer,
            fillRGB: fillRGB,
            frameBackground: frameBackground,
            viewportRows: viewportRows,
            columns: columns,
            cursorInViewport: cursorInViewport
        )
        metalSolidScratch.removeAll(keepingCapacity: true)
        metalGlyphScratch.removeAll(keepingCapacity: true)
        if metalSolidScratch.capacity < chunked.totalSolidCount {
            metalSolidScratch.reserveCapacity(chunked.totalSolidCount)
        }
        if metalGlyphScratch.capacity < chunked.totalGlyphCount {
            metalGlyphScratch.reserveCapacity(chunked.totalGlyphCount)
        }
        let limit = min(chunked.activeRowCount, chunked.rows.count)
        for r in 0..<limit {
            metalSolidScratch.append(contentsOf: chunked.rows[r].solids)
            metalGlyphScratch.append(contentsOf: chunked.rows[r].glyphs)
        }
        if let cursorQuad = chunked.cursorQuad {
            metalSolidScratch.append(cursorQuad)
        }
        return TerminalMetalFrameSubmission(
            clearColor: chunked.clearColor,
            viewportWidthPx: chunked.viewportWidthPx,
            viewportHeightPx: chunked.viewportHeightPx,
            solidQuads: metalSolidScratch,
            glyphQuads: metalGlyphScratch,
            images: chunked.images,
            imageClip: chunked.imageClip
        )
    }

    /// Extracts the current VT frame into the persistent cache and renders it offscreen on Metal for tests & benchmarks.
    func renderMetalOffscreenForTesting(
        renderer: TerminalMetalRenderer,
        readbackPixels: Bool = true
    ) throws -> (pixels: [UInt8], width: Int, height: Int, solidCount: Int, glyphCount: Int) {
        guard let host else {
            return ([], 0, 0, 0, 0)
        }
        let theme = host.renderThemeColors
        let renderTheme = host.renderTheme
        let space = host.renderColorPreferences.space
        frameThemeBackground = renderTheme.role("background", fallback: theme.background, space: space)
        frameMaterialBackground = host.renderInterfaceAppearance.neutralPaneRGB(dark: host.renderDark)
        frameSelectionForeground = renderTheme.role("selectionForeground", fallback: theme.selectionForeground, space: space)
        frameSelectionBackground = renderTheme.role("selection", fallback: theme.selection, space: space)
        var frame = TCRenderFrame()
        let viewportRows = max(1, Int((host.renderBounds.height - host.renderTopInset - host.renderBottomInset) / host.renderCellHeight))
        let frameBackground: UInt32
        let columns: Int
        do {
            tc_terminal_lock(host.pane.engine)
            defer { tc_terminal_unlock(host.pane.engine) }
            let frameReady = tc_terminal_render_begin(host.pane.engine, 0, &frame)
            frameBackground = frameReady ? frame.background : theme.background
            usesDefaultMaterial = host.renderDelegatesDefaultBackground && frameBackground == frameThemeBackground
            columns = Int(frame.columns)
            let frameRows = Int(frame.rows)
            let extraRows = Int(frame.extra_rows)
            let totalRows = frameRows + extraRows
            cursor = host.renderCursorPreferences.resolve(frame.cursor)
            if frameReady {
                _ = extractRowsIntoCacheIfNeeded(
                    host: host,
                    frame: frame,
                    frameBackground: frameBackground,
                    headerFrameBackground: frameBackground,
                    columns: columns,
                    frameRows: frameRows,
                    extraRows: extraRows,
                    totalRows: totalRows,
                    viewportRows: viewportRows
                )
                inlineImages.refresh(host.pane.engine)
            }
        }
        let submission = buildMetalFrameSubmission(
            using: renderer,
            fillRGB: frameBackground,
            frameBackground: frameBackground,
            viewportRows: viewportRows,
            columns: columns,
            cursorInViewport: frame.cursor_in_viewport
        )
        let pixels = try renderer.renderOffscreen(submission: submission, readbackPixels: readbackPixels)
        return (pixels, submission.viewportWidthPx, submission.viewportHeightPx, submission.solidQuads.count, submission.glyphQuads.count)
    }

    // MARK: - Background Summary, Padding Edges, Cell Collection, Selection & Copy Shine

    private func computeDominantBackground(viewportRows: Int, alternateScreen: Bool, headerFrameBackground: UInt32) -> UInt32 {
        dominantBackgroundScratch.removeAll(keepingCapacity: true)
        var coverageCount = 0
        let visibleRows = min(cachedTotalRows, min(viewportRows, rowBackgroundSummaries.count))
        for r in 0..<visibleRows {
            let summary = rowBackgroundSummaries[r]
            guard summary.cellCount > 0 else { continue }
            coverageCount += summary.cellCount
            if summary.isUniform {
                dominantBackgroundScratch[summary.uniformRGB, default: 0] += summary.cellCount
            } else {
                for (rgb, count) in summary.counts {
                    dominantBackgroundScratch[rgb, default: 0] += count
                }
            }
        }
        var dominant = dominantBackgroundScratch.first(where: { $0.value > coverageCount / 2 })?.key ?? headerFrameBackground
        if dominant != headerFrameBackground {
            let bottomRow = visibleRows - 1
            if bottomRow >= 0, bottomRow < rowBackgroundSummaries.count {
                if alternateScreen {
                    // Full-screen apps with their own canvas (vim, lazygit, …) paint edge rows
                    // with their own body or status-bar colour rather than leaving them on the
                    // terminal's default background. Full-screen coding agents (Claude Code) and
                    // pagers (`git diff | less -R`) leave the top context or bottom composer/prompt
                    // on the default background, so a large diff block must not hijack the header.
                    func isPredominantlyDefault(_ rowIndex: Int) -> Bool {
                        let summary = rowBackgroundSummaries[rowIndex]
                        let defaultCount = summary.isUniform
                            ? (summary.uniformRGB == headerFrameBackground ? summary.cellCount : 0)
                            : (summary.counts[headerFrameBackground] ?? 0)
                        return defaultCount * 2 > summary.cellCount
                    }
                    if isPredominantlyDefault(bottomRow) || isPredominantlyDefault(0) {
                        dominant = headerFrameBackground
                    }
                } else {
                    let bottom = rowBackgroundSummaries[bottomRow]
                    let dominantCount = bottom.isUniform
                        ? (bottom.uniformRGB == dominant ? bottom.cellCount : 0)
                        : (bottom.counts[dominant] ?? 0)
                    if dominantCount * 2 <= bottom.cellCount {
                        dominant = headerFrameBackground
                    }
                }
            }
        }
        return dominant
    }

    private static func isPaddingEdgeRowEligible(_ rowCells: [RenderCell], expectedRow: Int, background: UInt32) -> Bool {
        var present = false
        for cell in rowCells where cell.row == expectedRow {
            present = true
            if cell.backgroundRGB == background { return false }
            if cell.text.unicodeScalars.contains(where: { scalar in
                switch scalar.value {
                case 0xe0b0...0xe0c8, 0xe0ca, 0xe0cc...0xe0d2, 0xe0d4: return true
                default: return false
                }
            }) { return false }
        }
        return present
    }

    private func updateCachedPaddingEdges(host: TerminalRenderHost, totalRows: Int, frameBackground: UInt32) {
        let color = host.renderPaddingPreferences.color
        cachedPaddingColor = color
        switch color {
        case .background:
            cachedPaddingEdges = TerminalPaddingEdges()
        case .extendAlways:
            cachedPaddingEdges = TerminalPaddingEdges(horizontal: true, top: true, bottom: true)
        case .extend:
            guard totalRows > 0, !cachedRows.isEmpty else {
                cachedPaddingEdges = TerminalPaddingEdges(horizontal: true, top: false, bottom: false)
                return
            }
            let topEligible = Self.isPaddingEdgeRowEligible(cachedRows[0], expectedRow: 0, background: frameBackground)
            let bottomIndex = min(totalRows - 1, cachedRows.count - 1)
            let bottomEligible = bottomIndex == 0
                ? topEligible
                : Self.isPaddingEdgeRowEligible(cachedRows[bottomIndex], expectedRow: totalRows - 1, background: frameBackground)
            cachedPaddingEdges = TerminalPaddingEdges(horizontal: true, top: topEligible, bottom: bottomEligible)
        }
    }

    private func collectRow(_ row: Int, cells: UnsafeBufferPointer<TCCell>) {
        guard let host, row >= 0, row < cachedRows.count else { return }
        cachedRows[row].removeAll(keepingCapacity: true)
        if row < cachedRowGroups.count {
            cachedRowGroups[row].valid = false
            cachedRowGroups[row].groups.removeAll(keepingCapacity: true)
        }
        if row < cachedMetalRowQuads.count {
            cachedMetalRowQuads[row].valid = false
        }
        extractDirtyRowIndices.append(row)

        var sawSelection = false
        var sawSearchHighlight = false
        var summary = row < rowBackgroundSummaries.count ? rowBackgroundSummaries[row] : RowBackgroundSummary()
        summary.cellCount = 0
        summary.isUniform = true
        summary.uniformRGB = 0
        summary.counts.removeAll(keepingCapacity: true)

        let colorPreferences = host.renderColorPreferences
        let selectionPreferences = host.renderSelectionPreferences
        let space = colorPreferences.space
        let forcePalette = colorPreferences.forceThemePalette
        let minContrastEnabled = host.renderImproveTextContrast || forcePalette
        let selBgPref = selectionPreferences.background
        let selFgPref = selectionPreferences.foreground

        var runRGB: UInt32 = 0
        var runCount = 0
        var lastBlank: (fg: UInt32, bg: UInt32, faint: Bool, rgb: UInt32, color: NSColor)?

        for cell in cells {
            // Fast path for unstyled default blank cells (common across trailing columns of most rows):
            // skips selection color resolution, palette mapping, and custom-glyph checks.
            if (cell.length == 0 || cell.invisible),
               !cell.selected, !cell.inverse, !cell.background_explicit,
               !cell.search_match, !cell.search_active {
                let fg = cell.foreground
                let bg = cell.background
                let resolvedRGB: UInt32
                let foreground: NSColor
                if let cachedBlank = lastBlank, cachedBlank.fg == fg, cachedBlank.bg == bg, cachedBlank.faint == cell.faint {
                    resolvedRGB = cachedBlank.rgb
                    foreground = cachedBlank.color
                } else {
                    let defaultMaterial = usesDefaultMaterial && bg == frameThemeBackground
                    let displayBg = defaultMaterial ? frameMaterialBackground : bg
                    let paletteInk = forcePalette ? paletteMapper.nearest(fg) : fg
                    if let last = lastForeground, last.ink == paletteInk, last.background == displayBg,
                       last.faint == cell.faint, last.contrast == minContrastEnabled {
                        resolvedRGB = last.rgb
                        foreground = last.color
                    } else {
                        resolvedRGB = colorContrast.foreground(paletteInk, over: displayBg, faint: cell.faint, improveContrast: minContrastEnabled, space: space)
                        foreground = frameColor(resolvedRGB, space: space)
                        lastForeground = (paletteInk, displayBg, cell.faint, minContrastEnabled, resolvedRGB, foreground)
                    }
                    lastBlank = (fg, bg, cell.faint, resolvedRGB, foreground)
                }
                if summary.cellCount == 0 {
                    summary.uniformRGB = bg
                    runRGB = bg
                    runCount = 1
                } else if summary.isUniform {
                    if bg == summary.uniformRGB {
                        runCount += 1
                    } else {
                        summary.isUniform = false
                        summary.counts[summary.uniformRGB] = runCount
                        runRGB = bg
                        runCount = 1
                    }
                } else if bg == runRGB {
                    runCount += 1
                } else {
                    summary.counts[runRGB, default: 0] += runCount
                    runRGB = bg
                    runCount = 1
                }
                summary.cellCount += 1
                cachedRows[row].append(RenderCell(
                    column: Int(cell.column),
                    row: row,
                    width: Int(cell.width),
                    text: "",
                    foreground: foreground,
                    backgroundRGB: bg,
                    bold: cell.bold,
                    italic: cell.italic,
                    underline: cell.underline,
                    strike: cell.strike,
                    selected: false,
                    searchMatch: false,
                    searchActive: false,
                    fillsMaterialBackground: false,
                    selectionBackgroundRGB: 0,
                    selectionBackgroundUsesMaterial: false,
                    headerBackgroundRGB: bg,
                    foregroundRGB: resolvedRGB
                ))
                continue
            }

            let text: String
            if !cell.invisible, cell.width > 0, let points = cell.codepoints, cell.length > 0 {
                let first = points[0]
                if cell.length == 1 {
                    if first < 128 {
                        text = Self.asciiSingleCharStrings[Int(first)]
                    } else if let scalar = Unicode.Scalar(first) {
                        text = String(scalar)
                    } else {
                        text = ""
                    }
                } else {
                    var built = ""
                    for codepoint in UnsafeBufferPointer(start: points, count: cell.length) {
                        if let scalar = Unicode.Scalar(codepoint) { built.unicodeScalars.append(scalar) }
                    }
                    text = built
                }
            } else {
                text = ""
            }
            let fg = cell.foreground
            let bg = cell.background
            let rawForeground = cell.inverse ? bg : fg
            let backgroundRGB = cell.inverse ? fg : bg
            let opaqueBackground = cell.background_explicit || cell.inverse
            let defaultMaterial = usesDefaultMaterial && !opaqueBackground && backgroundRGB == frameThemeBackground
            let selectionBackground = selBgPref.resolve(theme: frameSelectionBackground, foreground: rawForeground, background: backgroundRGB)
            let selectionMaterial = defaultMaterial && selBgPref == .cellBackground
            let displayBackground = cell.selected ? (selectionMaterial ? frameMaterialBackground : selectionBackground) : (defaultMaterial ? frameMaterialBackground : backgroundRGB)
            let rawInk = cell.selected ? selFgPref.resolve(theme: frameSelectionForeground, foreground: rawForeground, background: backgroundRGB) : rawForeground
            let paletteInk = forcePalette ? paletteMapper.nearest(rawInk) : rawInk
            let applyMinContrast = minContrastEnabled && (text.isEmpty || !TerminalCustomGlyphs.disablesMinimumContrast(text))
            let resolvedFgRGB: UInt32
            let foreground: NSColor
            if let last = lastForeground, last.ink == paletteInk, last.background == displayBackground,
               last.faint == cell.faint, last.contrast == applyMinContrast {
                resolvedFgRGB = last.rgb
                foreground = last.color
            } else {
                resolvedFgRGB = colorContrast.foreground(paletteInk, over: displayBackground, faint: cell.faint, improveContrast: applyMinContrast, space: space)
                foreground = frameColor(resolvedFgRGB, space: space)
                lastForeground = (paletteInk, displayBackground, cell.faint, applyMinContrast, resolvedFgRGB, foreground)
            }
            if cell.selected { sawSelection = true }
            if cell.search_match || cell.search_active { sawSearchHighlight = true }
            let headerBg = cell.inverse ? fg : bg
            if summary.cellCount == 0 {
                summary.uniformRGB = headerBg
                runRGB = headerBg
                runCount = 1
            } else if summary.isUniform {
                if headerBg == summary.uniformRGB {
                    runCount += 1
                } else {
                    summary.isUniform = false
                    summary.counts[summary.uniformRGB] = runCount
                    runRGB = headerBg
                    runCount = 1
                }
            } else if headerBg == runRGB {
                runCount += 1
            } else {
                summary.counts[runRGB, default: 0] += runCount
                runRGB = headerBg
                runCount = 1
            }
            summary.cellCount += 1
            cachedRows[row].append(RenderCell(
                column: Int(cell.column),
                row: row,
                width: Int(cell.width),
                text: text,
                foreground: foreground,
                backgroundRGB: backgroundRGB,
                bold: cell.bold,
                italic: cell.italic,
                underline: cell.underline,
                strike: cell.strike,
                selected: cell.selected,
                searchMatch: cell.search_match,
                searchActive: cell.search_active,
                fillsMaterialBackground: usesDefaultMaterial && opaqueBackground,
                selectionBackgroundRGB: cell.selected ? selectionBackground : 0,
                selectionBackgroundUsesMaterial: cell.selected && selectionMaterial,
                headerBackgroundRGB: headerBg,
                foregroundRGB: resolvedFgRGB
            ))
        }
        if !summary.isUniform && runCount > 0 {
            summary.counts[runRGB, default: 0] += runCount
        }
        let hadSelection = row < rowHasSelection.count ? rowHasSelection[row] : false
        if row < rowHasSelection.count { rowHasSelection[row] = sawSelection }
        if sawSelection || hadSelection {
            if row > 0, row - 1 < cachedMetalRowQuads.count {
                cachedMetalRowQuads[row - 1].valid = false
            }
            if row + 1 < cachedMetalRowQuads.count {
                cachedMetalRowQuads[row + 1].valid = false
            }
        }
        if row < rowHasSearchHighlight.count { rowHasSearchHighlight[row] = sawSearchHighlight }
        if row < rowBackgroundSummaries.count { rowBackgroundSummaries[row] = summary }
    }

    private func isCellSelected(row: Int, column: Int) -> Bool {
        guard row >= 0, row < cachedRows.count, row < rowHasSelection.count, rowHasSelection[row] else {
            return false
        }
        let rowCells = cachedRows[row]
        if column >= 0, column < rowCells.count, rowCells[column].column == column {
            return rowCells[column].selected
        }
        var lo = 0
        var hi = rowCells.count - 1
        while lo <= hi {
            let mid = (lo + hi) >> 1
            let col = rowCells[mid].column
            if col == column { return rowCells[mid].selected }
            if col < column { lo = mid + 1 } else { hi = mid - 1 }
        }
        return false
    }

    private func drawSelection(
        host: TerminalRenderHost,
        color: NSColor,
        space: TerminalRenderColorSpace,
        dirtyRect: NSRect
    ) -> NSBezierPath? {
        guard cachedHasSelection else {
            lastSelectionBounds = nil
            return nil
        }
        let needClip = host.renderCopyShineProgress != nil
        let combinedClip = needClip ? NSBezierPath() : nil
        let gridColumns = cachedColumns
        let selectionPreferences = host.renderSelectionPreferences
        let radius = selectionPreferences.roundedCorners ? min(3, host.renderCellWidth / 2, host.renderCellHeight / 2) : 0
        let bounds = host.renderBounds
        var selectionUnion = NSRect.null
        for row in 0..<cachedRows.count where row < rowHasSelection.count && rowHasSelection[row] {
            let rowCells = cachedRows[row]
            var start = 0
            while start < rowCells.count {
                guard rowCells[start].selected else { start += 1; continue }
                var end = start
                while end + 1 < rowCells.count,
                      rowCells[end + 1].selected,
                      rowCells[end + 1].column == rowCells[end].column + 1 {
                    end += 1
                }
                let first = rowCells[start].column, last = rowCells[end].column
                var rect = host.renderCellRect(first, row).union(host.renderCellRect(last, row))
                if first == 0 { rect.size.width += rect.minX; rect.origin.x = 0 }
                if last == gridColumns - 1 { rect.size.width = max(0, bounds.maxX - rect.minX) }
                selectionUnion = selectionUnion.isNull ? rect : selectionUnion.union(rect)
                let intersectsDirty = rect.intersects(dirtyRect)
                if intersectsDirty || needClip {
                    let shape = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
                    let topLeftJoin = radius > 0 && isCellSelected(row: row - 1, column: first)
                    let bottomLeftJoin = radius > 0 && isCellSelected(row: row + 1, column: first)
                    let topRightJoin = radius > 0 && isCellSelected(row: row - 1, column: last)
                    let bottomRightJoin = radius > 0 && isCellSelected(row: row + 1, column: last)
                    let tlRect = NSRect(x: rect.minX, y: rect.minY, width: radius, height: radius)
                    let blRect = NSRect(x: rect.minX, y: rect.maxY - radius, width: radius, height: radius)
                    let trRect = NSRect(x: rect.maxX - radius, y: rect.minY, width: radius, height: radius)
                    let brRect = NSRect(x: rect.maxX - radius, y: rect.maxY - radius, width: radius, height: radius)
                    if intersectsDirty {
                        if selectionPreferences.background == .theme {
                            color.setFill(); shape.fill()
                            if topLeftJoin { tlRect.fill() }
                            if bottomLeftJoin { blRect.fill() }
                            if topRightJoin { trRect.fill() }
                            if bottomRightJoin { brRect.fill() }
                        } else {
                            if topLeftJoin { shape.appendRect(tlRect) }
                            if bottomLeftJoin { shape.appendRect(blRect) }
                            if topRightJoin { shape.appendRect(trRect) }
                            if bottomRightJoin { shape.appendRect(brRect) }
                            NSGraphicsContext.saveGraphicsState(); shape.addClip()
                            for cell in rowCells[start...end] where !cell.selectionBackgroundUsesMaterial {
                                var part = host.renderCellRect(cell.column, row)
                                if cell.column == first { let right = part.maxX; part.origin.x = rect.minX; part.size.width = right - rect.minX }
                                if cell.column == last { part.size.width = rect.maxX - part.minX }
                                frameColor(cell.selectionBackgroundRGB, space: space).setFill(); part.fill()
                            }
                            NSGraphicsContext.restoreGraphicsState()
                        }
                    }
                    if let combinedClip {
                        combinedClip.append(shape)
                        if topLeftJoin { combinedClip.appendRect(tlRect) }
                        if bottomLeftJoin { combinedClip.appendRect(blRect) }
                        if topRightJoin { combinedClip.appendRect(trRect) }
                        if bottomRightJoin { combinedClip.appendRect(brRect) }
                    }
                }
                start = end + 1
            }
        }
        lastSelectionBounds = selectionUnion.isNull ? nil : selectionUnion
        guard let combinedClip, !combinedClip.isEmpty else { return nil }
        return combinedClip
    }

    private func drawCopyShine(over selectionClip: NSBezierPath, progress: CGFloat, dark: Bool) {
        let box = selectionClip.bounds
        guard box.width > 0, box.height > 0 else { return }
        let clamped = min(1, max(0, progress))
        let eased = 1 - pow(1 - clamped, 2.2)
        let bandWidth = max(36, box.width * 0.42)
        let travel = box.width + bandWidth * 2
        let centerX = box.minX - bandWidth + travel * eased
        let fade = (1 - clamped * 0.35)
        let peakAlpha = (dark ? 0.44 : 0.56) * fade
        guard peakAlpha > 0.01,
              let gradient = NSGradient(colorsAndLocations:
                  (NSColor.white.withAlphaComponent(0), 0.0),
                  (NSColor.white.withAlphaComponent(peakAlpha * 0.45), 0.32),
                  (NSColor.white.withAlphaComponent(peakAlpha), 0.5),
                  (NSColor.white.withAlphaComponent(peakAlpha * 0.45), 0.68),
                  (NSColor.white.withAlphaComponent(0), 1.0)
              ) else { return }
        NSGraphicsContext.saveGraphicsState()
        selectionClip.addClip()
        let bandRect = NSRect(x: centerX - bandWidth / 2, y: box.minY - 8, width: bandWidth, height: box.height + 16)
        gradient.draw(in: bandRect, angle: -18)
        NSGraphicsContext.restoreGraphicsState()
    }
}
