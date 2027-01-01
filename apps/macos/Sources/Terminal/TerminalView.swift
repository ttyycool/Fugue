import AppKit
import Darwin
import Metal
import SwiftUI
import CTerminal

private enum TerminalPaneMenuAction: Int, CaseIterable {
    case splitRight, splitLeft, splitDown, splitUp, float, zoom, close, reset
    var title: String {
        switch self {
        case .splitRight: return "Split Right"
        case .splitLeft: return "Split Left"
        case .splitDown: return "Split Down"
        case .splitUp: return "Split Up"
        case .float: return "Float Pane"
        case .zoom: return "Zoom Pane"
        case .close: return "Close Pane"
        case .reset: return "Reset Terminal"
        }
    }
}

struct RenderCell {
    var column: Int, row: Int, width: Int
    var text: String
    var foreground: NSColor
    var backgroundRGB: UInt32
    var bold: Bool, italic: Bool, underline: Bool, strike: Bool, selected: Bool, searchMatch: Bool, searchActive: Bool
    var fillsMaterialBackground = false
    var selectionBackgroundRGB: UInt32 = 0
    var selectionBackgroundUsesMaterial = false
    var headerBackgroundRGB: UInt32 = 0
    var foregroundRGB: UInt32 = 0
}

protocol CustomPointerCursorView: AnyObject {
    var activePointerCursor: NSCursor? { get }
}
extension SidebarResizeView: CustomPointerCursorView {
    var activePointerCursor: NSCursor? { isAccessibilityHidden() ? nil : .resizeLeftRight }
}
extension FloatingPointerView: CustomPointerCursorView {
    var activePointerCursor: NSCursor? {
        guard presentationEligible(), !isHiddenOrHasHiddenAncestor else { return nil }
        return pointerCursor
    }
}
extension DividerView: CustomPointerCursorView {
    var activePointerCursor: NSCursor? {
        guard !isHiddenOrHasHiddenAncestor else { return nil }
        return axis == .columns ? .resizeLeftRight : .resizeUpDown
    }
}
extension PaneMoveView: CustomPointerCursorView {
    /// Build 1853 keeps the arrow over the pane title even when the pane can be dragged
    /// (after a split); the capsule and move glyph are the only hint.
    var activePointerCursor: NSCursor? {
        guard presentationEligible, !isHiddenOrHasHiddenAncestor else { return nil }
        return .arrow
    }
}

final class TerminalView: NSView, NSTextInputClient, NSUserInterfaceValidations,
                          TerminalAccessibilityHost, TerminalRenderHost, TerminalInputHost {
    override var mouseDownCanMoveWindow: Bool { false }
    static let materialGeometryDidChange = Notification.Name("FugueTerminalMaterialGeometryDidChange")
    private func publishMaterialGeometry() {
        if floating && interfaceAppearance.isGlass { NotificationCenter.default.post(name: Self.materialGeometryDidChange, object: self) }
    }

    #if DEBUG
    let debugIdentity = UUID()
    var debugFontName: String { font.fontName }
    var debugCellSize: NSSize { NSSize(width: cellWidth, height: cellHeight) }
    var debugFallbackNames: [String] {
        (font.fontDescriptor.object(forKey: .cascadeList) as? [NSFontDescriptor] ?? []).compactMap(\.postscriptName)
    }
    var debugShapedRuns: Int { renderCoordinator.debugShapedRuns }
    var debugBatchedRuns: Int { renderCoordinator.debugBatchedRuns }
    var debugASCIIFastPathRuns: Int { renderCoordinator.debugASCIIFastPathRuns }
    var debugBackgroundFillCalls: Int { renderCoordinator.debugBackgroundFillCalls }
    var debugCachedRowCount: Int { renderCoordinator.debugCachedRowCount }
    var debugShapingCacheCount: Int { renderCoordinator.debugShapingCacheCount }
    var debugDrawCount: Int { renderCoordinator.debugDrawCount }
    var debugFullRowExtractCount: Int { renderCoordinator.debugFullRowExtractCount }
    var debugPartialRowExtractCount: Int { renderCoordinator.debugPartialRowExtractCount }
    var debugCacheHitDrawCount: Int { renderCoordinator.debugCacheHitDrawCount }
    var debugExtractedRowTotal: Int { renderCoordinator.debugExtractedRowTotal }
    private(set) var debugLastInvalidatedRect: NSRect?
    var debugMetalRowQuadRebuilds: Int { renderCoordinator.debugMetalRowQuadRebuilds }
    var debugMetalRowQuadHits: Int { renderCoordinator.debugMetalRowQuadHits }
    var debugCGBackgroundFillsInMetalMode: Int { renderCoordinator.debugCGBackgroundFillsInMetalMode }
    var debugInlineImagePlacementCount: Int { renderCoordinator.inlineImages.placements.count }
    var debugInlineImageTextureCount: Int { renderCoordinator.debugInlineImageTextureCount }
    var debugImageAnimationScheduled: Bool { renderCoordinator.debugImageAnimationScheduled }
    var debugRedrawTimerParked: Bool { isCursorBlinkTimerParked }
    var debugCursorBlinkTimerInterval: TimeInterval? { redrawTimer?.timeInterval }
    var debugUsesWindowInputDocument: Bool { routedInputContext.map { !$0.isRetired } ?? false }
    var debugScrollReceipts: Int { inputController.debugScrollReceipts }
    var debugLastScrollReceipt: [String: Any] { inputController.debugLastScrollReceipt }
    var debugTrackpadEvents: Int { inputController.debugTrackpadEvents }
    var debugLastTrackpadEvent: [String: Any] { inputController.debugLastTrackpadEvent }
    #endif

    let pane: TerminalPane
    private let renderCoordinator = TerminalRenderCoordinator()
    private let accessibilityAdapter = TerminalAccessibilityAdapter()
    private let inputController: TerminalInputController

    var typography = TerminalTypography.standard {
        didSet {
            guard typography != oldValue else { return }
            var metrics = typography
            metrics.fontSmoothing = oldValue.fontSmoothing
            metrics.ligatures = oldValue.ligatures
            metrics.fallbackPostScriptNames = oldValue.fallbackPostScriptNames
            if metrics != oldValue { tc_terminal_release_render_hold(pane.engine); updateMetrics() }
            else if typography.ligatures != oldValue.ligatures || typography.fallbackPostScriptNames != oldValue.fallbackPostScriptNames {
                rebuildTextStyles(); inputController.refreshMarkedStyle()
            }
            needsDisplay = true
        }
    }
    var fontSize: CGFloat = 14 {
        didSet {
            if fontSize != oldValue {
                tc_terminal_release_render_hold(pane.engine)
                updateMetrics(); needsDisplay = true
            }
        }
    }
    var dark = false {
        didSet {
            if dark != oldValue { applyTheme() }
        }
    }
    var selectedTheme: WorkspaceTheme? { didSet { if selectedTheme != oldValue { applyTheme() } } }
    var themeID: String? { selectedTheme?.id }
    private(set) var renderTheme = TerminalRenderTheme(theme: nil, dark: false)
    private var cachedThemeColors: WorkspaceThemeRoles = .defaults(dark: false)
    private var themeColors: WorkspaceThemeRoles { cachedThemeColors }
    private var themeRevision: UInt64 = 0

    private func syncWindowColorSpace() {
        guard let window else { return }
        let desired: NSColorSpace = colorPreferences.useDisplayP3 ? .displayP3 : .sRGB
        if window.colorSpace != desired {
            window.colorSpace = desired
        }
    }

    private func applyTheme() {
        themeRevision &+= 1
        cachedThemeColors = selectedTheme?.resolvedRoles ?? .defaults(dark: dark)
        renderTheme = TerminalRenderTheme(theme: selectedTheme, dark: dark, wide: colorPreferences.useDisplayP3)
        renderCoordinator.configurePaletteMapper(renderTheme: renderTheme, colorPreferences: colorPreferences)
        syncWindowColorSpace()
        if colorPreferences.useDisplayP3 {
            var vtColors = TCVTThemeColors(
                foreground: renderTheme.role("foreground", fallback: cachedThemeColors.foreground, space: .displayP3),
                background: renderTheme.role("background", fallback: cachedThemeColors.background, space: .displayP3),
                cursor: renderTheme.role("cursor", fallback: cachedThemeColors.cursor, space: .displayP3)
            )
            renderTheme.widePalette.withUnsafeBufferPointer { tc_terminal_apply_vt_theme_palette(pane.engine, &vtColors, $0.baseAddress) }
        } else if let theme = selectedTheme {
            theme.apply(to: pane.engine)
        } else {
            tc_terminal_theme(pane.engine, dark)
        }
        inputController.refreshMarkedStyle()
        needsDisplay = true
    }

    var interfaceAppearance = WorkspaceInterfaceAppearance.standard {
        didSet { if interfaceAppearance != oldValue { inputController.refreshMarkedStyle(); needsDisplay = true } }
    }
    /// Explicit override for whether default-background cells clear to transparent so a backing
    /// `WorkspaceMaterialSurface` shows through. `nil` falls back to `interfaceAppearance.isGlass`
    /// for standalone views; `TerminalSurface` sets this explicitly to match whether a default
    /// material surface (not a solid `programBackground`) is mounted behind the terminal.
    var delegatesDefaultBackground: Bool? = nil {
        didSet { if delegatesDefaultBackground != oldValue { inputController.refreshMarkedStyle(); needsDisplay = true } }
    }
    var effectiveDelegatesDefaultBackground: Bool {
        delegatesDefaultBackground ?? interfaceAppearance.isGlass
    }
    var fadedSurface = false { didSet { if fadedSurface != oldValue { needsDisplay = true } } }
    var paneStyle: WorkspacePaneStyle = .comfortable { didSet { if paneStyle != oldValue { needsDisplay = true } } }
    var contentOpacity = 1.0 { didSet { if contentOpacity != oldValue { needsDisplay = true } } }
    var improveTextContrast = true { didSet { if improveTextContrast != oldValue { needsDisplay = true } } }
    var selectionPreferences = TerminalSelectionPreferences.standard {
        didSet {
            if selectionPreferences != oldValue {
                if !selectionPreferences.playAnimationOnCopy { stopCopyShine() }
                needsDisplay = true
            }
        }
    }
    var cursorPreferences = TerminalCursorPreferences.standard {
        didSet { if cursorPreferences != oldValue { configureCursorPreferences() } }
    }
    var inputPreferences = TerminalInputPreferences.standard {
        didSet { if inputPreferences.smoothScrolling != oldValue.smoothScrolling { resetHistoryScroll() } }
    }
    var colorPreferences = TerminalColorPreferences.standard {
        didSet {
            if colorPreferences != oldValue {
                if colorPreferences.useDisplayP3 != oldValue.useDisplayP3 {
                    applyTheme()
                } else {
                    renderCoordinator.configurePaletteMapper(renderTheme: renderTheme, colorPreferences: colorPreferences)
                    needsDisplay = true
                }
            }
        }
    }
    var paddingPreferences = TerminalPaddingPreferences.standard {
        didSet {
            guard paddingPreferences != oldValue else { return }
            if paddingPreferences.horizontal != oldValue.horizontal || paddingPreferences.vertical != oldValue.vertical { updateSize() }
            needsDisplay = true
        }
    }
    var floating = false { didSet { if floating != oldValue { needsDisplay = true } } }
    var metalRendererEnabled: Bool {
        get { renderCoordinator.metalRendererEnabled }
        set { renderCoordinator.metalRendererEnabled = newValue }
    }

    var isMetalRendererInitializedForTesting: Bool { renderCoordinator.isMetalRendererInitializedForTesting }
    var isMetalHostHiddenForTesting: Bool { renderCoordinator.isMetalHostHiddenForTesting }
    var isMetalPreeditOverlayVisibleForTesting: Bool { renderCoordinator.isMetalPreeditOverlayVisibleForTesting }
    var metalDrawableSizeForTesting: CGSize { renderCoordinator.metalDrawableSizeForTesting }
    var metalRenderedFrameCountForTesting: Int { renderCoordinator.metalRenderedFrameCountForTesting }
    var metalBackingClearedForTesting: Bool { renderCoordinator.metalBackingClearedForTesting }
    func triggerDirectMetalPresentForTesting() { renderCoordinator.triggerDirectMetalPresentForTesting() }

    private var font = NSFont.monospacedSystemFont(ofSize: 14, weight: .regular)
    private var textStyles: TerminalTextStyles = TerminalTextStyles.shared(
        font: NSFont.monospacedSystemFont(ofSize: 14, weight: .regular),
        fontSize: 14
    )
    private var cellWidth: CGFloat = 8.4
    private var cellHeight: CGFloat = 20
    private var horizontalInset: CGFloat { paddingPreferences.horizontalInset }
    /// The first cell's rectangle, for tests that read rendered pixels.
    var firstCellRectForTesting: NSRect { NSRect(x: horizontalInset, y: topInset, width: cellWidth, height: cellHeight) }
    private var topInset: CGFloat { headerAbove ? TerminalMetrics.verticalInset : paddingPreferences.verticalInset }
    private var bottomInset: CGFloat { paddingPreferences.verticalInset }
    /// Rows of the terminal's grid that fit this view.
    var fittingGridRows: Int { max(1, Int((bounds.height - topInset - bottomInset) / cellHeight)) }
    /// The first row of the terminal's viewport that this view shows. Another client (the Web
    /// Shell, a mirror window) can hold the grid at more rows than fit here until this view's user
    /// takes it back. A view at the end of the output then shows the grid's last rows (the prompt,
    /// an agent's input box), as the page does for a grid pinned taller than it; a view scrolled
    /// back keeps showing the line it was on.
    var firstShownGridRow: Int {
        let overflow = Int(pane.currentGridSize.rows) - fittingGridRows
        guard overflow > 0 else { return 0 }
        var state = TCScrollbar()
        guard tc_terminal_scrollbar(pane.engine, &state) else { return overflow }
        return state.offset + state.visible >= state.total ? overflow : 0
    }
    /// Where the grid's first row starts: above the view when the grid's top rows do not fit.
    private var gridTopInset: CGFloat { topInset - CGFloat(firstShownGridRow) * cellHeight }
    var headerAbove = false { didSet { if headerAbove != oldValue { updateSize(); needsDisplay = true } } }
    private var backingScale: CGFloat { window?.backingScaleFactor ?? 2 }

    private struct ScrollerCacheKey: Equatable {
        var valid: Bool
        var total: UInt64
        var offset: UInt64
        var visible: UInt64
        var boundsSize: NSSize
        var topInset: CGFloat
        var bottomInset: CGFloat
        var dark: Bool
        var searchOpen: Bool
        var pointerNear: Bool
        var trackingHistory: Bool
        var scrollFraction: CGFloat
    }

    private var lastScrollerCacheKey: ScrollerCacheKey?
    private var wasWindowVisible = false
    private var pendingProgramBackground: UInt32?
    private var backgroundPublishScheduled = false

    var hasPendingTextInput: Bool { inputController.hasPendingTextInput }
    private var routedInputContext: TerminalRoutingContext?

    private var redrawTimer: Timer?
    private var blink = true
    var historyScrollFraction: CGFloat { inputController.historyScrollFraction }
    func cancelTrackpadGestures() { inputController.cancelTrackpadGestures() }
    var linkReadCountForTesting: Int { inputController.linkReadCountForTesting }

    private var tracking: NSTrackingArea?
    private var applicationActive = NSApplication.shared.isActive
    private var hasObservedApplicationActivity = false
    private var responderFocused = false
    private(set) var terminalFocused = false
    private var focusReconcileTimer: Timer?
    private var applicationObservers: [NSObjectProtocol] = []
    private var windowObservers: [NSObjectProtocol] = []
    private let historyScroller = TerminalHistoryScroller(frame: NSRect(x: 0, y: 0, width: 12, height: 100))
    private var pointerNearHistoryScroller = false
    private var copyShineTimer: Timer?
    private var copyShineStartedAt: TimeInterval = 0
    private(set) var copyShineProgress: CGFloat?
    private(set) var copyAnimationCount = 0
    var isCopyAnimating: Bool { copyShineTimer != nil }

    init(pane: TerminalPane, pasteboard: NSPasteboard = .general,
         openURL: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) },
         revealInFinder: @escaping (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) },
         applicationForURL: @escaping (URL) -> URL? = { NSWorkspace.shared.urlForApplication(toOpen: $0) },
         keyboardLayout: @escaping () -> String? = TerminalKeyboardLayout.currentID) {
        self.pane = pane
        self.inputController = TerminalInputController(
            pasteboard: pasteboard,
            openURL: openURL,
            revealInFinder: revealInFinder,
            applicationForURL: applicationForURL,
            keyboardLayout: keyboardLayout
        )
        super.init(frame: .zero)
        renderCoordinator.host = self
        accessibilityAdapter.host = self
        inputController.host = self
        wantsLayer = true
        pane.view = self
        renderCoordinator.metalHost.frame = bounds
        renderCoordinator.metalHost.autoresizingMask = [.width, .height]
        addSubview(renderCoordinator.metalHost)
        renderCoordinator.preeditOverlay.frame = bounds
        renderCoordinator.preeditOverlay.autoresizingMask = [.width, .height]
        addSubview(renderCoordinator.preeditOverlay)
        historyScroller.terminalView = self
        historyScroller.scrollerStyle = .overlay
        historyScroller.controlSize = .small
        historyScroller.target = self
        historyScroller.action = #selector(historyScrollerChanged(_:))
        historyScroller.setAccessibilityLabel("Terminal history")
        historyScroller.isHidden = true
        addSubview(historyScroller)
        updateMetrics()
        setAccessibilityElement(true)
        setAccessibilityRole(.textArea)
        registerForDraggedTypes([.fileURL, .string, PaneDragPayload.type])
        let center = NotificationCenter.default
        for (name, active) in [(NSApplication.didBecomeActiveNotification, true),
                               (NSApplication.didResignActiveNotification, false)] {
            applicationObservers.append(center.addObserver(forName: name, object: NSApplication.shared, queue: .main) { [weak self] _ in
                guard let self else { return }
                self.hasObservedApplicationActivity = true
                self.applicationActive = active
                if !active {
                    self.focusReconcileTimer?.invalidate()
                    self.focusReconcileTimer = nil
                }
                self.updateTerminalFocus(syncApplicationActivity: false)
                self.pane.handleDesktopVisibilityOrActivityChanged()
            })
        }
        configureCursorPreferences()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is unsupported") }
    deinit {
        redrawTimer?.invalidate()
        focusReconcileTimer?.invalidate()
        copyShineTimer?.invalidate()
        for observer in applicationObservers + windowObservers { NotificationCenter.default.removeObserver(observer) }
    }

    override var isFlipped: Bool { true }
    var presentationEligible: Bool {
        guard pane.view === self, !pane.isClosed else { return false }
        guard let model = (window as? WorkspaceWindow)?.model else { return true }
        return model.presentsPane(pane)
    }
    // A hidden sibling may finish its own in-flight IME operation. It cannot
    // start another input sequence, become key, or receive pointer/AX input.
    var canReceiveTextInputCallbacks: Bool {
        pane.view === self && !pane.isClosed && (presentationEligible || hasMarkedText() || hasPendingTextInput)
    }
    override var acceptsFirstResponder: Bool { presentationEligible }
    override var canBecomeKeyView: Bool { presentationEligible && super.canBecomeKeyView }
    override func hitTest(_ point: NSPoint) -> NSView? { presentationEligible ? super.hitTest(point) : nil }
    override func isAccessibilityHidden() -> Bool { !presentationEligible || super.isAccessibilityHidden() }
    override var inputContext: NSTextInputContext? {
        guard canReceiveTextInputCallbacks else { return nil }
        if let context = routedInputContext {
            return context.isRetired ? nil : context
        }
        return super.inputContext
    }

    private static var lastMallocReliefUptime: TimeInterval = 0
    private static let mallocReliefQueue = DispatchQueue(label: "local.fugue.malloc-relief", qos: .utility)

    static func scheduleMallocPressureRelief(force: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        if !force && now - lastMallocReliefUptime < 5.0 { return }
        lastMallocReliefUptime = now
        mallocReliefQueue.async {
            malloc_zone_pressure_relief(nil, 0)
        }
    }

    private func purgeRenderCaches() {
        renderCoordinator.purgeCaches()
        pane.releaseRenderState()
        Self.scheduleMallocPressureRelief()
    }

    func relinquishPresentation() {
        stopCopyShine()
        redrawTimer?.fireDate = .distantFuture
        (window as? WorkspaceWindow)?.cursorEffectOverlay.retirePane(pane.id)
        (window as? WorkspaceWindow)?.model.applicationLinks.dismiss(paneID: pane.id)
        retireInputDocument()
        purgeRenderCaches()
        if pane.view === self { pane.view = nil }
        pane.handleDesktopVisibilityOrActivityChanged()
        if window?.firstResponder === self { window?.makeFirstResponder(nil) }
        publishMaterialGeometry()
    }

    @discardableResult func restoreOwnedPresentation() -> Bool {
        guard pane.view == nil, !pane.isClosed, let model = (window as? WorkspaceWindow)?.model,
              model.presentsPane(pane) else { return false }
        pane.view = self
        pane.handleDesktopVisibilityOrActivityChanged()
        updateSize()
        return true
    }

    func retireInputDocument() {
        inputController.cancelTrackpadGestures()
        inputController.cancelMouseGestures()
        let pending = hasPendingTextInput
        let composing = inputController.clearComposition()
        routedInputContext?.release(self, hadPendingInput: composing || pending)
        routedInputContext = nil
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow !== window {
            inputController.cancelTrackpadGestures()
            (window as? WorkspaceWindow)?.model.applicationLinks.dismiss(paneID: pane.id)
            inputController.cancelMouseGestures()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewWillMove(toSuperview newSuperview: NSView?) {
        if superview != nil, newSuperview !== superview {
            inputController.cancelTrackpadGestures()
            inputController.cancelMouseGestures()
        }
        super.viewWillMove(toSuperview: newSuperview)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncWindowColorSpace()
        restoreOwnedPresentation()
        let center = NotificationCenter.default
        for observer in windowObservers { center.removeObserver(observer) }
        windowObservers.removeAll()
        if !hasObservedApplicationActivity {
            applicationActive = Self.appIsActive()
        }
        responderFocused = window?.firstResponder === self
        wasWindowVisible = window?.occlusionState.contains(.visible) ?? false
        if window == nil {
            purgeRenderCaches()
        }
        if let window {
            for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
                windowObservers.append(center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    guard let self else { return }
                    let becameKey = (name == NSWindow.didBecomeKeyNotification)
                    if !becameKey {
                        self.focusReconcileTimer?.invalidate()
                        self.focusReconcileTimer = nil
                    }
                    self.updateTerminalFocus(syncApplicationActivity: becameKey)
                    if becameKey, !self.terminalFocused {
                        self.schedulePostActivationFocusReconciliation()
                    }
                })
            }
            windowObservers.append(center.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main) { [weak self] _ in
                guard let self, let window = self.window else { return }
                let visible = window.occlusionState.contains(.visible)
                let becameVisible = !self.wasWindowVisible && visible
                if self.wasWindowVisible && !visible {
                    self.purgeRenderCaches()
                }
                self.wasWindowVisible = visible
                self.pane.handleVisibilityTransitionForCompression()
                self.pane.handleDesktopVisibilityOrActivityChanged()
                if becameVisible {
                    self.updateSize()
                }
            })
            for name in [NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification] {
                windowObservers.append(center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    guard let self else { return }
                    if name == NSWindow.didMiniaturizeNotification {
                        self.purgeRenderCaches()
                    }
                    self.pane.handleDesktopVisibilityOrActivityChanged()
                    if name == NSWindow.didDeminiaturizeNotification {
                        self.updateSize()
                    }
                })
            }
        }
        updateTerminalFocus(syncApplicationActivity: true)
        updateMetrics()
        pane.handleVisibilityTransitionForCompression()
        pane.handleDesktopVisibilityOrActivityChanged()
        if window != nil { pane.onViewReady?() }
        publishMaterialGeometry()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateMetrics()
    }

    override func viewDidHide() {
        super.viewDidHide()
        purgeRenderCaches()
        updateTerminalFocus()
        pane.handleVisibilityTransitionForCompression()
        pane.handleDesktopVisibilityOrActivityChanged()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        pane.handleDesktopVisibilityOrActivityChanged()
        updateSize()
        updateTerminalFocus(syncApplicationActivity: true)
        pane.handleVisibilityTransitionForCompression()
    }

    // MARK: - Accessibility Forwarding

    override func accessibilityRole() -> NSAccessibility.Role? { accessibilityAdapter.role() }
    override func accessibilityLabel() -> String? { accessibilityAdapter.label() }
    override func accessibilityValue() -> Any? { accessibilityAdapter.value() }
    override func accessibilitySelectedText() -> String? { accessibilityAdapter.selectedText() }
    override func accessibilityNumberOfCharacters() -> Int { accessibilityAdapter.numberOfCharacters() }
    override func accessibilityVisibleCharacterRange() -> NSRange { accessibilityAdapter.visibleCharacterRange() }
    override func accessibilityLine(for index: Int) -> Int { accessibilityAdapter.line(for: index) }
    override func accessibilityRange(forLine line: Int) -> NSRange { accessibilityAdapter.range(forLine: line) }
    override func accessibilityString(for range: NSRange) -> String? { accessibilityAdapter.string(for: range) }
    override func accessibilityFrame(for range: NSRange) -> NSRect { accessibilityAdapter.frame(for: range) }

    // MARK: - Focus & Cursor Blink

    override func becomeFirstResponder() -> Bool {
        guard presentationEligible else { return false }
        responderFocused = true
        pane.onFocus?()
        if !hasMarkedText(), !hasPendingTextInput {
            routedInputContext = (window as? WorkspaceWindow)?.terminalInput.acquire(for: self)
        }
        if let context = routedInputContext {
            inputController.withInputContextActivity { context.invalidateCharacterCoordinates() }
        }
        updateTerminalFocus(syncApplicationActivity: true)
        restartCursorBlink()
        return true
    }

    static var appIsActive: () -> Bool = { NSApplication.shared.isActive }
    private var resigningFirstResponder = false
    override func resignFirstResponder() -> Bool {
        resigningFirstResponder = true
        defer { resigningFirstResponder = false }
        focusReconcileTimer?.invalidate()
        focusReconcileTimer = nil
        inputController.cancelTrackpadGestures()
        responderFocused = false
        inputController.clearHeldKeys()
        updateTerminalFocus()
        needsDisplay = true
        return true
    }

    func syncLiveApplicationActivityIfNeeded() {
        guard Self.appIsActive() else { return }
        if !applicationActive { applicationActive = true }
        updateTerminalFocus(syncApplicationActivity: true)
        ensureInputContextActiveIfNeeded()
    }

    func ensureInputContextActiveIfNeeded() {
        guard terminalFocused, Self.appIsActive(), window?.isKeyWindow == true else { return }
        if !hasMarkedText(), !hasPendingTextInput,
           routedInputContext == nil || routedInputContext?.isRetired == true || routedInputContext?.target !== self {
            routedInputContext = (window as? WorkspaceWindow)?.terminalInput.acquire(for: self)
        }
        guard let context = inputContext else { return }
        inputController.withInputContextActivity {
            if NSTextInputContext.current !== context {
                context.activate()
            }
            context.invalidateCharacterCoordinates()
        }
    }

    func updateTerminalFocus(syncApplicationActivity: Bool = false) {
        if syncApplicationActivity, !applicationActive, Self.appIsActive() {
            applicationActive = true
        }
        if syncApplicationActivity, !resigningFirstResponder, let window, window.firstResponder === self, !responderFocused {
            responderFocused = true
        }
        if !applicationActive || window?.isKeyWindow != true || !presentationEligible { inputController.cancelTrackpadGestures() }
        let focused = presentationEligible && applicationActive && window?.isKeyWindow == true && responderFocused && !isHiddenOrHasHiddenAncestor
        if !focused { inputController.cancelMouseGestures() }
        guard terminalFocused != focused else {
            if focused, Self.appIsActive(), window?.isKeyWindow == true,
               let context = inputContext, NSTextInputContext.current !== context {
                ensureInputContextActiveIfNeeded()
            }
            return
        }
        terminalFocused = focused
        if !focused { inputController.clearHeldKeys() }
        else { ensureInputContextActiveIfNeeded() }
        restartCursorBlink()
        guard pane.view === self else { return }
        var bytes = [CChar](repeating: 0, count: 3)
        let count = tc_terminal_focus(pane.engine, focused, &bytes, bytes.count)
        if focused && count > 0 {
            (window as? WorkspaceWindow)?.cursorEffectOverlay.suppressTransitions(
                for: pane.id,
                duration: CursorEffectOverlayView.focusInSuppressionInterval
            )
        }
        pane.send(Data(bytes: bytes, count: count), userInitiated: false)
    }

    private var isCursorBlinkTimerParked: Bool {
        guard let timer = redrawTimer else { return true }
        return timer.fireDate.timeIntervalSinceNow > 86_400
    }

    private func shouldBlinkCursor(_ resolvedCursor: TCCursor, inViewport: Bool) -> Bool {
        terminalFocused && inViewport && resolvedCursor.visible && resolvedCursor.blinking && !hasMarkedText()
    }

    /// Hardware-paced floor (~120 Hz) so custom fast blink intervals (10–49 ms) run at the
    /// requested cadence without spinning a 1000 Hz timer at 1 ms.
    static let minimumCursorBlinkInterval: TimeInterval = 1.0 / 120.0

    static func effectiveCursorBlinkInterval(_ rawInterval: TimeInterval) -> TimeInterval {
        max(minimumCursorBlinkInterval, rawInterval)
    }

    private func syncCursorBlinkTimer(resolvedCursor: TCCursor, inViewport: Bool, resetInterval: Bool = false) {
        guard let rawInterval = cursorPreferences.interval, let timer = redrawTimer else { return }
        let interval = Self.effectiveCursorBlinkInterval(rawInterval)
        if shouldBlinkCursor(resolvedCursor, inViewport: inViewport) {
            if resetInterval || isCursorBlinkTimerParked {
                timer.fireDate = Date().addingTimeInterval(interval)
            }
        } else if !isCursorBlinkTimerParked {
            timer.fireDate = .distantFuture
        }
    }

    private func reconcileCursorBlinkTimer(resetInterval: Bool = false) {
        guard cursorPreferences.interval != nil, let timer = redrawTimer else { return }
        guard terminalFocused, !hasMarkedText() else {
            if !isCursorBlinkTimerParked { timer.fireDate = .distantFuture }
            return
        }
        var raw = TCCursor()
        let inViewport = tc_terminal_cursor(pane.engine, &raw)
        let resolved = cursorPreferences.resolve(raw)
        syncCursorBlinkTimer(resolvedCursor: resolved, inViewport: inViewport, resetInterval: resetInterval)
    }

    func configureCursorPreferences() {
        guard pane.view === self else { return }
        tc_terminal_cursor_defaults(pane.engine, cursorPreferences.style.vtStyle, cursorPreferences.interval != nil)
        redrawTimer?.invalidate(); redrawTimer = nil
        if let rawInterval = cursorPreferences.interval {
            let interval = Self.effectiveCursorBlinkInterval(rawInterval)
            redrawTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in self?.updateCursorBlink() }
            redrawTimer?.tolerance = interval * 0.1
        }
        restartCursorBlink()
    }

    private func restartCursorBlink() {
        blink = true
        reconcileCursorBlinkTimer(resetInterval: true)
        if !renderCoordinator.handlePreeditOrCursorRedraw() {
            needsDisplay = true
        }
    }

    func updateCursorBlink() {
        guard terminalFocused else {
            redrawTimer?.fireDate = .distantFuture
            return
        }
        var raw = TCCursor()
        let inViewport = tc_terminal_cursor(pane.engine, &raw)
        let current = cursorPreferences.resolve(raw)
        guard shouldBlinkCursor(current, inViewport: inViewport) else {
            let wasHidden = !blink
            blink = true
            redrawTimer?.fireDate = .distantFuture
            if wasHidden { renderCoordinator.invalidateCursorRegion(for: current, inViewport: inViewport) }
            return
        }
        blink.toggle()
        renderCoordinator.invalidateCursorRegion(for: current, inViewport: inViewport)
    }

    // MARK: - Metrics, Grid Resize & Output Arrival

    private func updateMetrics() {
        let metrics = TerminalMetrics(fontSize: fontSize, backingScale: backingScale, typography: typography)
        rebuildTextStyles()
        cellWidth = metrics.cell.width
        cellHeight = metrics.cell.height
        updateSize()
        inputController.refreshMarkedStyle()
    }

    private func rebuildTextStyles() {
        font = typography.renderingFont(size: fontSize)
        textStyles = TerminalTextStyles.shared(
            font: typography.font(size: fontSize),
            fontSize: fontSize,
            fallbackNames: typography.fallbackPostScriptNames,
            ligatures: typography.ligatures,
            synthesis: typography.boldItalic
        )
        renderCoordinator.invalidateMetalRowQuads()
    }

    var gridHold: TerminalGridHold?
    private(set) var displayAwaitsOutput = false
    private var awaitedOutputDeadline: DispatchWorkItem?
    private var awaitedOutputQuiet: DispatchWorkItem?
    static let resizeOutputQuietGap: TimeInterval = 0.05
    static let resizeOutputTimeout: TimeInterval = 0.3

    func gridHoldDidEnd() {
        let before = (pane.size.columns, pane.size.rows)
        let wasAwaiting = displayAwaitsOutput
        displayAwaitsOutput = true
        updateSize()
        guard before != (pane.size.columns, pane.size.rows) else {
            displayAwaitsOutput = wasAwaiting
            needsDisplay = true
            return
        }
        awaitedOutputQuiet?.cancel(); awaitedOutputQuiet = nil
        awaitedOutputDeadline?.cancel()
        let deadline = DispatchWorkItem { [weak self] in self?.endResizeWait() }
        awaitedOutputDeadline = deadline
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.resizeOutputTimeout, execute: deadline)
    }

    func terminalOutputArrived() {
        guard displayAwaitsOutput else {
            if terminalFocused && isCursorBlinkTimerParked && cursorPreferences.interval != nil && !hasMarkedText() {
                reconcileCursorBlinkTimer()
            }
            renderCoordinator.invalidateDirtyOutputRegion()
            accessibilityAdapter.postValueChangedIfNeeded()
            return
        }
        awaitedOutputQuiet?.cancel()
        let quiet = DispatchWorkItem { [weak self] in self?.endResizeWait() }
        awaitedOutputQuiet = quiet
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.resizeOutputQuietGap, execute: quiet)
    }

    private func endResizeWait() {
        guard displayAwaitsOutput else { return }
        displayAwaitsOutput = false
        awaitedOutputQuiet?.cancel(); awaitedOutputQuiet = nil
        awaitedOutputDeadline?.cancel(); awaitedOutputDeadline = nil
        if terminalFocused && isCursorBlinkTimerParked && cursorPreferences.interval != nil && !hasMarkedText() {
            reconcileCursorBlinkTimer()
        }
        needsDisplay = true
    }

    override func setNeedsDisplay(_ invalidRect: NSRect) {
        guard !displayAwaitsOutput else { return }
        #if DEBUG
        debugLastInvalidatedRect = invalidRect
        #endif
        super.setNeedsDisplay(invalidRect)
    }

    var smoothTerminalResizing = true {
        didSet {
            guard smoothTerminalResizing != oldValue else { return }
            if smoothTerminalResizing, deferredWindowLiveResize {
                deferredWindowLiveResize = false
                updateSize()
            }
        }
    }
    private var deferredWindowLiveResize = false

    var layoutTarget: NSSize? {
        didSet {
            if layoutTarget != oldValue, gridHold?.active == true,
               smoothTerminalResizing, gridHold?.isLiveResizeActive != true {
                updateSize()
            }
        }
    }
    private var followsMotionTarget = false
    private var motionTargetSettle: DispatchWorkItem?
    static let motionTargetSettleTimeout: TimeInterval = 0.15

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        guard deferredWindowLiveResize else { return }
        deferredWindowLiveResize = false
        gridHoldDidEnd()
    }

    private func updateSize() {
        guard pane.view === self, bounds.width > 50, bounds.height > 40 else { return }
        if let gridHold, gridHold.active {
            gridHold.deferResize(of: self); needsDisplay = true
            if smoothTerminalResizing, !gridHold.isLiveResizeActive,
               let target = layoutTarget, target.width > 50, target.height > 40 {
                resizeGrid(to: target); followsMotionTarget = true
            }
            return
        }
        if !smoothTerminalResizing, window?.inLiveResize == true {
            deferredWindowLiveResize = true
            needsDisplay = true
            return
        }
        deferredWindowLiveResize = false
        if followsMotionTarget, layoutTarget != nil {
            motionTargetSettle?.cancel()
            let settle = DispatchWorkItem { [weak self] in
                self?.followsMotionTarget = false; self?.motionTargetSettle = nil; self?.updateSize()
            }
            motionTargetSettle = settle
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.motionTargetSettleTimeout, execute: settle)
            needsDisplay = true
            accessibilityAdapter.postValueChangedIfNeeded()
            return
        }
        followsMotionTarget = false
        motionTargetSettle?.cancel(); motionTargetSettle = nil
        resizeGrid(to: bounds.size)
    }

    func reclaimDesktopGridSize() { updateSize() }

    private func resizeGrid(to size: NSSize) {
        let columns = UInt16(clamping: max(2, Int((size.width - horizontalInset * 2) / cellWidth)))
        let rows = UInt16(clamping: max(1, Int((size.height - topInset - bottomInset) / cellHeight)))
        let cw = UInt32(max(1, (cellWidth * backingScale).rounded()))
        let ch = UInt32(max(1, (cellHeight * backingScale).rounded()))
        let previousSize = pane.size
        tc_terminal_set_image_scale(pane.engine, Double(backingScale))
        pane.recordDesktopSize(columns: columns, rows: rows, cellWidth: cw, cellHeight: ch)
        if pane.gridOwner != .desktop {
            return
        }
        if previousSize.columns != columns || previousSize.rows != rows {
            (window as? WorkspaceWindow)?.cursorEffectOverlay.suppressTransitions(
                for: pane.id,
                duration: Self.resizeOutputTimeout
            )
        }
        pane.resize(columns: columns, rows: rows, cellWidth: cw, cellHeight: ch)
    }

    override func setFrameSize(_ newSize: NSSize) {
        #if DEBUG
        let started = ProcessInfo.processInfo.systemUptime
        defer { WorkspaceMaterialDiagnostics.record("terminal.frame", since: started) }
        #endif
        renderCoordinator.invalidateMetalBacking()
        super.setFrameSize(newSize)
        updateSize()
        refreshHistoryScroller()
        if hasMarkedText() { inputContext?.invalidateCharacterCoordinates() }
        publishMaterialGeometry()
    }

    override func setFrameOrigin(_ newOrigin: NSPoint) {
        super.setFrameOrigin(newOrigin)
        if hasMarkedText() { inputContext?.invalidateCharacterCoordinates() }
        publishMaterialGeometry()
    }

    // MARK: - Rendering Forwarding

    override var wantsUpdateLayer: Bool {
        renderCoordinator.shouldUseUpdateLayerForDirectMetal
    }

    override func updateLayer() {
        layer?.contents = nil
        layer?.backgroundColor = nil
        renderCoordinator.presentDirectMetalFromUpdateLayer()
    }

    override func draw(_ dirtyRect: NSRect) {
        renderCoordinator.draw(dirtyRect)
    }

    func buildMetalFrameSubmission(
        using renderer: TerminalMetalRenderer,
        fillRGB: UInt32,
        frameBackground: UInt32,
        viewportRows: Int,
        columns: Int,
        cursorInViewport: Bool
    ) -> TerminalMetalFrameSubmission {
        renderCoordinator.buildMetalFrameSubmission(
            using: renderer,
            fillRGB: fillRGB,
            frameBackground: frameBackground,
            viewportRows: viewportRows,
            columns: columns,
            cursorInViewport: cursorInViewport
        )
    }

    func renderMetalOffscreenForTesting(
        renderer: TerminalMetalRenderer,
        readbackPixels: Bool = true
    ) throws -> (pixels: [UInt8], width: Int, height: Int, solidCount: Int, glyphCount: Int) {
        try renderCoordinator.renderMetalOffscreenForTesting(renderer: renderer, readbackPixels: readbackPixels)
    }

    private func publishProgramBackground(_ color: UInt32?) {
        pendingProgramBackground = color
        guard !backgroundPublishScheduled, pane.view === self, pane.programBackground != color else { return }
        backgroundPublishScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.backgroundPublishScheduled = false
            guard self.pane.view === self else { return }
            self.pane.setProgramBackground(self.pendingProgramBackground)
        }
    }

    func cellRect(_ column: Int, _ row: Int) -> NSRect {
        NSRect(
            x: horizontalInset + CGFloat(column) * cellWidth,
            y: gridTopInset + (CGFloat(row) - historyScrollFraction) * cellHeight,
            width: cellWidth,
            height: cellHeight
        )
    }

    private func coordinate(_ point: NSPoint) -> (Int, Int) {
        let col = max(0, min(Int((bounds.width - 2 * horizontalInset) / cellWidth) - 1, Int((point.x - horizontalInset) / cellWidth)))
        let top = gridTopInset
        let row = max(0, min(Int((bounds.height - top - bottomInset) / cellHeight) - 1 + (historyScrollFraction > 0 ? 1 : 0), Int((point.y - top) / cellHeight + historyScrollFraction)))
        return (col, row)
    }

    // MARK: - Tracking Areas, Hover, Pointer & Chrome Cursor

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area); tracking = area
    }

    override func cursorUpdate(with event: NSEvent) { inputController.cursorUpdate(with: event) }

    enum PrecomputedHit {
        case none
        case resolved(NSView?)
    }

    private static let managedChromeCursors: [NSCursor] = [.iBeam, .pointingHand, .resizeLeftRight, .resizeUpDown, .openHand, .crosshair] + FloatingResizeEdge.managedCursors

    func receivesPointerHover(at windowPoint: NSPoint, precomputedHit: PrecomputedHit = .none) -> Bool {
        guard presentationEligible, !isHiddenOrHasHiddenAncestor else { return false }
        let local = convert(windowPoint, from: nil)
        guard bounds.contains(local) else { return false }
        guard let window else { return true }
        if window.attachedSheet != nil || NSApp.modalWindow != nil { return false }
        if let model = (window as? WorkspaceWindow)?.model,
           model.isClosed || model.showPalette || model.showActivity || model.settingsBlocksInput || model.pathBrowser != nil || model.error != nil {
            return false
        }
        if let bar = pane.searchBar, bar.window === window, !bar.isHidden,
           bar.bounds.contains(bar.convert(local, from: self)) {
            return false
        }
        let hit: NSView?
        switch precomputedHit {
        case .resolved(let resolved):
            hit = resolved
        case .none:
            if let root = window.contentView {
                let superPoint = root.superview?.convert(windowPoint, from: nil) ?? windowPoint
                hit = root.hitTest(superPoint)
            } else {
                hit = nil
            }
        }
        if let hit, hit !== self && !hit.isDescendant(of: self) {
            return false
        }
        return true
    }

    static func resetChromeCursorIfNeeded(in window: NSWindow?, at windowPoint: NSPoint, modifiers: NSEvent.ModifierFlags = NSEvent.modifierFlags, excluding: TerminalView? = nil, precomputedHit: PrecomputedHit = .none) {
        let managedCursors = Self.managedChromeCursors
        guard let window, let root = window.contentView else {
            if managedCursors.contains(where: { NSCursor.current === $0 || NSCursor.current == $0 }) {
                NSCursor.arrow.set()
            }
            return
        }
        let resolvedHit: NSView?
        switch precomputedHit {
        case .resolved(let hit):
            resolvedHit = hit
        case .none:
            let superPoint = root.superview?.convert(windowPoint, from: nil) ?? windowPoint
            resolvedHit = root.hitTest(superPoint)
        }
        var view = resolvedHit
        while let current = view {
            if let terminal = current as? TerminalView {
                if terminal === excluding { break }
                if terminal.receivesPointerHover(at: windowPoint, precomputedHit: .resolved(resolvedHit)) {
                    let local = terminal.convert(windowPoint, from: nil)
                    terminal.updateHistoryHover(at: local)
                    terminal.inputController.updateLinkHover(at: local, modifiers: modifiers)
                    return
                }
            }
            if let custom = (current as? CustomPointerCursorView)?.activePointerCursor {
                if NSCursor.current !== custom { custom.set() }
                return
            }
            if current is NSTextView {
                return
            }
            if let field = current as? NSTextField, field.isEditable || field.isSelectable {
                return
            }
            view = current.superview
        }
        if managedCursors.contains(where: { NSCursor.current === $0 || NSCursor.current == $0 }) {
            NSCursor.arrow.set()
        }
    }

    func pointerCursor(at point: NSPoint, modifiers: NSEvent.ModifierFlags) -> NSCursor {
        inputController.pointerCursor(at: point, modifiers: modifiers)
    }

    override func flagsChanged(with event: NSEvent) {
        super.flagsChanged(with: event)
        inputController.flagsChanged(with: event)
    }

    private func schedulePostActivationFocusReconciliation() {
        focusReconcileTimer?.invalidate()
        focusReconcileTimer = nil
        var remaining = 10
        let timer = Timer(timeInterval: 0.02, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            remaining -= 1
            guard self.window != nil, self.presentationEligible, !self.isHiddenOrHasHiddenAncestor,
                  self.window?.firstResponder === self else {
                timer.invalidate()
                if self.focusReconcileTimer === timer { self.focusReconcileTimer = nil }
                return
            }
            if Self.appIsActive() {
                self.syncLiveApplicationActivityIfNeeded()
                (self.window as? WorkspaceWindow)?.model.updateWindowActivity(active: self.window?.isKeyWindow == true)
            }
            if self.terminalFocused || remaining <= 0 {
                timer.invalidate()
                if self.focusReconcileTimer === timer { self.focusReconcileTimer = nil }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        focusReconcileTimer = timer
    }

    private func focusOnPointerDown() {
        if let workspaceWindow = window as? WorkspaceWindow, NSApp.activationPolicy() == .regular {
            if !Self.appIsActive() {
                NSApp.activate(ignoringOtherApps: true)
            }
            if !workspaceWindow.isKeyWindow {
                workspaceWindow.makeKeyAndOrderFront(nil)
            }
        }
        syncLiveApplicationActivityIfNeeded()
        window?.makeFirstResponder(self)
        ensureInputContextActiveIfNeeded()
        if !terminalFocused {
            DispatchQueue.main.async { [weak self] in
                self?.syncLiveApplicationActivityIfNeeded()
            }
            schedulePostActivationFocusReconciliation()
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { presentationEligible }
    override func mouseDown(with event: NSEvent) { inputController.mouseDown(with: event) }
    override func mouseDragged(with event: NSEvent) { inputController.mouseDragged(with: event) }
    override func mouseUp(with event: NSEvent) { inputController.mouseUp(with: event) }
    override func rightMouseDown(with event: NSEvent) { inputController.rightMouseDown(with: event) }
    override func rightMouseDragged(with event: NSEvent) { inputController.rightMouseDragged(with: event) }
    override func rightMouseUp(with event: NSEvent) { inputController.rightMouseUp(with: event) }
    override func otherMouseDown(with event: NSEvent) { inputController.otherMouseDown(with: event) }
    override func otherMouseDragged(with event: NSEvent) { inputController.otherMouseDragged(with: event) }
    override func otherMouseUp(with event: NSEvent) { inputController.otherMouseUp(with: event) }
    override func quickLook(with event: NSEvent) { inputController.quickLook(with: event) }
    override func mouseMoved(with event: NSEvent) { inputController.mouseMoved(with: event) }
    override func mouseEntered(with event: NSEvent) { inputController.mouseEntered(with: event) }

    func lookupWord(at localPoint: NSPoint) -> String? { inputController.lookupWord(at: localPoint) }

    @discardableResult
    func handlePointerHoverForFocus(at localPoint: NSPoint, requireActiveKeyWindow: Bool = true) -> Bool {
        inputController.handlePointerHoverForFocus(at: localPoint, requireActiveKeyWindow: requireActiveKeyWindow)
    }

    override func mouseExited(with event: NSEvent) {
        toolTip = nil
        pointerNearHistoryScroller = false
        refreshHistoryScroller()
        if !inputController.isLeftMouseActive, NSEvent.pressedMouseButtons == 0 {
            Self.resetChromeCursorIfNeeded(in: window, at: event.locationInWindow, modifiers: event.modifierFlags, excluding: self)
        }
    }

    // MARK: - History Scroller

    private func updateHistoryHover(with event: NSEvent) {
        updateHistoryHover(at: convert(event.locationInWindow, from: nil))
    }

    private func updateHistoryHover(at point: NSPoint) {
        let near = point.x >= bounds.maxX - 18 && bounds.contains(point)
        if near != pointerNearHistoryScroller {
            pointerNearHistoryScroller = near
            refreshHistoryScroller()
        }
    }

    func refreshHistoryScroller() {
        var state = TCScrollbar()
        let valid = tc_terminal_scrollbar(pane.engine, &state)
        applyHistoryScroller(state: state, valid: valid)
    }

    private func applyHistoryScroller(state: TCScrollbar, valid: Bool) {
        let key = ScrollerCacheKey(
            valid: valid,
            total: valid ? state.total : 0,
            offset: valid ? state.offset : 0,
            visible: valid ? state.visible : 0,
            boundsSize: bounds.size,
            topInset: topInset,
            bottomInset: bottomInset,
            dark: dark,
            searchOpen: pane.searchOpen,
            pointerNear: pointerNearHistoryScroller,
            trackingHistory: historyScroller.isTrackingHistory,
            scrollFraction: historyScrollFraction
        )
        guard key != lastScrollerCacheKey else { return }
        lastScrollerCacheKey = key
        guard valid else { historyScroller.isHidden = true; return }
        let range = state.total > state.visible ? state.total - state.visible : 0
        let top = pane.searchOpen ? max(topInset, TerminalFindGeometry.bottomClearance) : topInset
        let frame = NSRect(x: max(0, bounds.width - 12), y: top,
                           width: 12, height: max(0, bounds.height - top - bottomInset))
        if historyScroller.frame != frame { historyScroller.frame = frame }
        let knobStyle: NSScroller.KnobStyle = dark ? .light : .dark
        if historyScroller.knobStyle != knobStyle { historyScroller.knobStyle = knobStyle }
        let appearance: NSAppearance.Name = dark ? .darkAqua : .aqua
        if historyScroller.appearance?.name != appearance { historyScroller.appearance = NSAppearance(named: appearance) }
        let proportion = state.total > 0 ? CGFloat(state.visible) / CGFloat(state.total) : 1
        let position = range > 0 ? (Double(state.offset) + Double(historyScrollFraction)) / Double(range) : 1
        if historyScroller.knobProportion != proportion { historyScroller.knobProportion = proportion }
        if historyScroller.doubleValue != position { historyScroller.doubleValue = position }
        if historyScroller.isEnabled != (range > 0) { historyScroller.isEnabled = range > 0 }
        let hidden = range == 0 || (!pointerNearHistoryScroller && !historyScroller.isTrackingHistory && state.offset >= range)
        if historyScroller.isHidden != hidden { historyScroller.isHidden = hidden }
    }

    private func browseHistory(_ action: () -> Void) {
        inputController.cancelMouseGestures()
        resetHistoryScroll()
        action()
        pane.noteCompressionActivityIfNeeded(forceReschedule: true)
        reconcileCursorBlinkTimer()
        needsDisplay = true
        if hasMarkedText() { inputContext?.invalidateCharacterCoordinates() }
        refreshHistoryScroller()
    }

    @objc override func scrollToBeginningOfDocument(_ sender: Any?) { browseHistory { tc_terminal_top(pane.engine) } }
    @objc override func scrollToEndOfDocument(_ sender: Any?) { browseHistory { tc_terminal_bottom(pane.engine) } }
    func jumpToPrompt(_ delta: Int) { browseHistory { tc_terminal_scroll_prompt(pane.engine, Int32(clamping: delta)) } }
    @objc override func scrollPageUp(_ sender: Any?) { browseHistoryPage(-1) }
    @objc override func scrollPageDown(_ sender: Any?) { browseHistoryPage(1) }

    private func browseHistoryPage(_ direction: Int) {
        var state = TCScrollbar()
        guard tc_terminal_scrollbar(pane.engine, &state) else { return }
        browseHistory { tc_terminal_scroll(pane.engine, Int32(clamping: direction * max(1, Int(state.visible) - 1))) }
    }

    @objc func historyScrollerChanged(_ sender: NSScroller) {
        switch sender.hitPart {
        case .decrementPage: browseHistoryPage(-1)
        case .incrementPage: browseHistoryPage(1)
        case .knob, .knobSlot:
            var state = TCScrollbar()
            guard sender.doubleValue.isFinite, tc_terminal_scrollbar(pane.engine, &state), state.total > state.visible else { return }
            let value = min(1, max(0, sender.doubleValue))
            let row = UInt64((Double(state.total - state.visible) * value).rounded())
            browseHistory { tc_terminal_scroll_to_row(pane.engine, row) }
        default: break
        }
    }

    func resetHistoryScroll() { inputController.resetHistoryScroll() }

    override func beginGesture(with event: NSEvent) {
        inputController.cancelTrackpadGestures()
        super.beginGesture(with: event)
    }

    override func endGesture(with event: NSEvent) {
        inputController.cancelTrackpadGestures()
        super.endGesture(with: event)
    }

    override func magnify(with event: NSEvent) { inputController.magnify(with: event) }
    override func scrollWheel(with event: NSEvent) { inputController.scrollWheel(with: event) }

    // MARK: - Copy Shine, Clipboard, Drag & Context Menu

    @objc func copy(_ sender: Any?) { inputController.copySelection() }

    private func invalidateCopyShineRegion() {
        if let rect = renderCoordinator.lastSelectionBounds, !rect.isNull, !rect.isEmpty {
            let dirty = rect.insetBy(dx: -4, dy: -4).intersection(bounds)
            if !dirty.isNull, !dirty.isEmpty {
                setNeedsDisplay(dirty)
                return
            }
        }
        needsDisplay = true
    }

    func startCopyShine() {
        guard selectionPreferences.playAnimationOnCopy, presentationEligible else {
            stopCopyShine()
            return
        }
        let motionAllowed = (window as? WorkspaceWindow)?.model.motionEnabled ?? !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        guard motionAllowed else {
            stopCopyShine()
            return
        }
        copyAnimationCount += 1
        copyShineStartedAt = CACurrentMediaTime()
        copyShineProgress = 0
        if copyShineTimer == nil {
            let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
                self?.tickCopyShine()
            }
            RunLoop.main.add(timer, forMode: .common)
            copyShineTimer = timer
        }
        invalidateCopyShineRegion()
    }

    private func tickCopyShine() {
        guard selectionPreferences.playAnimationOnCopy, presentationEligible else {
            stopCopyShine()
            return
        }
        let progress = (CACurrentMediaTime() - copyShineStartedAt) / 0.36
        if progress >= 1.0 {
            stopCopyShine()
        } else {
            copyShineProgress = CGFloat(max(0, progress))
            invalidateCopyShineRegion()
        }
    }

    func stopCopyShine() {
        copyShineTimer?.invalidate()
        copyShineTimer = nil
        if copyShineProgress != nil {
            copyShineProgress = nil
            invalidateCopyShineRegion()
        }
    }

    func selectionText() -> String? { inputController.selectionText() }

    static func encodedPasteBytes(for text: String, engine: OpaquePointer?) -> [UInt8] {
        TerminalInputController.encodedPasteBytes(for: text, engine: engine)
    }

    static func isUnsafePaste(text: String, encodedBytes: [UInt8]) -> Bool {
        TerminalInputController.isUnsafePaste(text: text, encodedBytes: encodedBytes)
    }

    static func makeUnsafePasteAlert(for text: String) -> NSAlert {
        TerminalInputController.makeUnsafePasteAlert(for: text)
    }

    @objc func paste(_ sender: Any?) { inputController.pasteFromPasteboard() }

    @discardableResult
    func sendPastedText(_ text: String, preencoded: [UInt8]? = nil) -> Bool {
        inputController.sendPastedText(text, preencoded: preencoded)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { inputController.draggingEntered(sender) }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { inputController.draggingUpdated(sender) }
    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool { inputController.prepareForDragOperation(sender) }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool { inputController.performDragOperation(sender) }
    override func draggingExited(_ sender: NSDraggingInfo?) { inputController.draggingExited(sender) }
    override func draggingEnded(_ sender: NSDraggingInfo) { inputController.draggingEnded(sender) }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard presentationEligible else { return nil }
        guard !tc_terminal_mouse_tracking(pane.engine) || event.modifierFlags.contains(.shift) else { return nil }
        if inputController.hasActiveSelectionOrLinkPress { inputController.endLeftMouseGesture() }
        window?.makeFirstResponder(self)
        let menu = NSMenu(title: "Terminal")
        menu.allowsContextMenuPlugIns = false
        menu.disableWritingToolsItemsIfAvailable()
        let point = convert(event.locationInWindow, from: nil)
        let target = inputController.link(at: point)
        func addLinkItem(_ title: String, _ action: Selector, target: TerminalLink) {
            let item = NSMenuItem(title: L(title), action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = TerminalInputController.MenuLink(point: point, target: target)
            item.toolTip = target.address
            item.isEnabled = validateUserInterfaceItem(item)
            menu.addItem(item)
        }
        for (title, action, key) in [("Copy", #selector(copy(_:)), "c"), ("Paste", #selector(paste(_:)), "v")] {
            let item = NSMenuItem(title: L(title), action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = .command
            item.target = self
            item.isEnabled = validateUserInterfaceItem(item)
            menu.addItem(item)
            if let target {
                if title == "Copy" { addLinkItem("Copy Link", #selector(copyLinkAddress(_:)), target: target) }
                if title == "Paste", target.url.isFileURL {
                    addLinkItem("Show in Finder", #selector(revealLinkInFinder(_:)), target: target)
                }
            }
        }
        for action in TerminalPaneMenuAction.allCases {
            if action == .splitRight || action == .close { menu.addItem(.separator()) }
            let dynamicTitle: String
            switch action {
            case .float:
                dynamicTitle = contextWorkspace?.floatingGroup(for: pane.id) != nil ? "Dock Pane" : "Float Pane"
            case .zoom:
                dynamicTitle = contextWorkspace?.zoomed == pane.id ? "Restore Pane" : "Zoom Pane"
            default:
                dynamicTitle = action.title
            }
            let item = NSMenuItem(title: L(dynamicTitle), action: #selector(performPaneMenuAction(_:)), keyEquivalent: "")
            item.tag = action.rawValue
            item.target = self
            item.isEnabled = validateUserInterfaceItem(item)
            menu.addItem(item)
        }
        return menu
    }

    func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        guard presentationEligible else { return false }
        switch item.action {
        case #selector(performPaneMenuAction(_:)):
            guard let item = item as? NSMenuItem, let action = TerminalPaneMenuAction(rawValue: item.tag),
                  canUseTerminalContext else { return false }
            return action == .reset ? canResetTerminal : contextWorkspace != nil
        case #selector(copy(_:)): return selectionText().map { !$0.isEmpty } ?? false
        case #selector(paste(_:)): return pane.acceptsInput && (inputController.pasteboard.string(forType: .string).map { !$0.isEmpty } ?? false)
            || inputController.canPasteRemotePicture
        case #selector(revealLinkInFinder(_:)), #selector(copyLinkAddress(_:)):
            guard let item = item as? NSMenuItem, inputController.canUseLink,
                  let context = item.representedObject as? TerminalInputController.MenuLink,
                  inputController.link(at: context.point) == context.target else { return false }
            return item.action != #selector(revealLinkInFinder(_:)) || (context.target.url.isFileURL && !hasMarkedText())
        default: return true
        }
    }

    private var canUseTerminalContext: Bool {
        presentationEligible && window != nil && !isHiddenOrHasHiddenAncestor && window?.attachedSheet == nil && NSApp.modalWindow == nil
    }
    private var canResetTerminal: Bool {
        canUseTerminalContext && (!(window is WorkspaceWindow) || contextWorkspace != nil)
    }
    private var contextWorkspace: WorkspaceModel? {
        guard canUseTerminalContext, let model = (window as? WorkspaceWindow)?.model,
              !model.isClosed, !model.showSettings, !model.showPalette,
              model.currentTab?.paneIDs.contains(pane.id) == true else { return nil }
        return model
    }

    @objc private func performPaneMenuAction(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender), let action = TerminalPaneMenuAction(rawValue: sender.tag) else { return }
        if action == .reset { resetTerminal(); return }
        guard let model = contextWorkspace else { return }
        switch action {
        case .splitRight: model.split(.right, pane: pane.id)
        case .splitLeft: model.split(.left, pane: pane.id)
        case .splitDown: model.split(.down, pane: pane.id)
        case .splitUp: model.split(.up, pane: pane.id)
        case .float: model.toggleFloating(pane.id)
        case .zoom: model.zoom(pane.id)
        case .close:
            let id = pane.id
            model.requestClose(.pane(id)) { [weak model] in model?.closePane(id) }
        case .reset: break
        }
    }

    /// Clears the screen and scrollback; at a shell prompt, the shell redraws it.
    func clearTerminal() {
        guard canResetTerminal else { return }
        inputController.cancelMouseGestures()
        inputController.clearComposition()
        pane.closeSearch()
        pane.altScreenHistory.reset()
        let alternate = tc_terminal_alternate_screen(pane.engine)
        let bytes = Array((alternate ? "\u{1b}[3J" : "\u{1b}[H\u{1b}[2J\u{1b}[3J").utf8)
        bytes.withUnsafeBufferPointer { tc_terminal_write(pane.engine, $0.baseAddress, $0.count) }
        if !alternate { pane.send(Data([0x0c])) }
        resetHistoryScroll()
        refreshHistoryScroller()
        needsDisplay = true
    }

    func resetTerminal() {
        guard canResetTerminal else { return }
        inputController.cancelMouseGestures()
        inputController.clearComposition()
        pane.closeSearch()
        pane.altScreenHistory.reset()
        tc_terminal_reset(pane.engine)
        (window as? WorkspaceWindow)?.model.applicationLinks.dismissInvalid()
        resetHistoryScroll()
        toolTip = nil
        publishProgramBackground(nil)
        refreshHistoryScroller()
        restartCursorBlink()
        needsDisplay = true
    }

    @objc private func revealLinkInFinder(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender), let context = sender.representedObject as? TerminalInputController.MenuLink else { return }
        inputController.revealInFinder(context.target.url)
    }

    @objc private func copyLinkAddress(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender), let context = sender.representedObject as? TerminalInputController.MenuLink else { return }
        inputController.pasteboard.clearContents()
        inputController.pasteboard.setString(context.target.address, forType: .string)
    }

    @objc override func selectAll(_ sender: Any?) { inputController.selectAll() }

    // MARK: - Keyboard & NSTextInputClient Forwarding

    override func keyDown(with event: NSEvent) { inputController.keyDown(with: event) }
    override func keyUp(with event: NSEvent) { inputController.keyUp(with: event) }
    func withTextInputEvent(_ event: NSEvent, perform body: () -> Void) { inputController.withTextInputEvent(event, perform: body) }
    func insertText(_ string: Any, replacementRange: NSRange) { inputController.insertText(string, replacementRange: replacementRange) }
    override func doCommand(by selector: Selector) { inputController.doCommand(by: selector) }
    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        inputController.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
    }
    func unmarkText() { inputController.unmarkText() }
    func hasMarkedText() -> Bool { inputController.hasMarkedText() }
    func markedRange() -> NSRange { inputController.markedRange() }
    func selectedRange() -> NSRange { inputController.selectedRange() }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { inputController.validAttributesForMarkedText() }
    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        inputController.attributedSubstring(forProposedRange: range, actualRange: actualRange)
    }
    func characterIndex(for point: NSPoint) -> Int { inputController.characterIndex(for: point) }
    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        inputController.firstRect(forCharacterRange: range, actualRange: actualRange)
    }

    // MARK: - TerminalAccessibilityHost

    var accessibleTitle: String { pane.title }
    var accessibleViewportText: String { pane.viewportText() }
    var accessibleSelectedText: String? { selectionText() }
    var accessibleGridColumns: Int { Int(pane.size.columns) }
    var accessibleHorizontalInset: CGFloat { horizontalInset }
    var accessibleTopInset: CGFloat { gridTopInset }
    var accessibleCellWidth: CGFloat { cellWidth }
    var accessibleCellHeight: CGFloat { cellHeight }
    var accessibleViewBounds: NSRect { bounds }
    var accessibleFallbackFrame: NSRect { accessibilityFrame() }
    func convertAccessibleRectToScreen(_ viewRect: NSRect) -> NSRect {
        let windowRect = convert(viewRect, to: nil)
        return window?.convertToScreen(windowRect) ?? windowRect
    }
    func postAccessibilityValueChangedNotification() {
        NSAccessibility.post(element: self, notification: .valueChanged)
    }

    // MARK: - TerminalRenderHost

    var renderBounds: NSRect { bounds }
    var renderWindow: NSWindow? { window }
    var isRenderHiddenOrHasHiddenAncestor: Bool { isHiddenOrHasHiddenAncestor }
    var renderBackingScale: CGFloat { backingScale }
    var renderFont: NSFont { font }
    var renderFontSize: CGFloat { fontSize }
    var renderTextStyles: TerminalTextStyles { textStyles }
    var renderTypography: TerminalTypography { typography }
    var renderCellWidth: CGFloat { cellWidth }
    var renderCellHeight: CGFloat { cellHeight }
    var renderHorizontalInset: CGFloat { horizontalInset }
    var renderTopInset: CGFloat { gridTopInset }
    var renderBottomInset: CGFloat { bottomInset }
    var renderDark: Bool { dark }
    var renderThemeRevision: UInt64 { themeRevision }
    var renderSelectedTheme: WorkspaceTheme? { selectedTheme }
    var renderThemeColors: WorkspaceThemeRoles { themeColors }
    var renderInterfaceAppearance: WorkspaceInterfaceAppearance { interfaceAppearance }
    var renderDelegatesDefaultBackground: Bool { effectiveDelegatesDefaultBackground }
    var renderFadedSurface: Bool { fadedSurface }
    var renderPaneStyle: WorkspacePaneStyle { paneStyle }
    var renderContentOpacity: Double { contentOpacity }
    var renderImproveTextContrast: Bool { improveTextContrast }
    var renderSelectionPreferences: TerminalSelectionPreferences { selectionPreferences }
    var renderCursorPreferences: TerminalCursorPreferences { cursorPreferences }
    var renderColorPreferences: TerminalColorPreferences { colorPreferences }
    var renderPaddingPreferences: TerminalPaddingPreferences { paddingPreferences }
    var renderFloating: Bool { floating }
    var renderTerminalFocused: Bool { terminalFocused }
    var renderPresentationEligible: Bool { presentationEligible }
    var renderBlink: Bool { blink }
    var renderDisplayAwaitsOutput: Bool { displayAwaitsOutput }
    var renderHasMarkedText: Bool { inputController.hasMarkedText() }
    var renderMarkedSelection: NSRange { inputController.markedSelection }
    var renderCopyShineProgress: CGFloat? { copyShineProgress }
    var renderIsCopyAnimating: Bool { isCopyAnimating }
    var renderCanSmoothHistoryScroll: Bool { inputController.canSmoothHistoryScroll }
    var renderHistoryScrollFraction: CGFloat { inputController.historyScrollFraction }
    func renderResetSmoothScroll() { inputController.resetSmoothScrollOnly() }
    func renderCellRect(_ column: Int, _ row: Int) -> NSRect { cellRect(column, row) }
    func renderSetNeedsDisplayFull() { needsDisplay = true }
    func renderSetNeedsDisplayRect(_ rect: NSRect) { setNeedsDisplay(rect) }
    func renderPublishProgramBackground(_ color: UInt32?) { publishProgramBackground(color) }
    func renderApplyHistoryScroller(state: TCScrollbar, valid: Bool) { applyHistoryScroller(state: state, valid: valid) }
    func renderSyncCursorBlinkTimer(resolvedCursor: TCCursor, inViewport: Bool, resetInterval: Bool) {
        syncCursorBlinkTimer(resolvedCursor: resolvedCursor, inViewport: inViewport, resetInterval: resetInterval)
    }
    func renderObserveCursorOverlay(cursorRectInTerminal: NSRect, colorRGB: UInt32, gridColumn: Int, gridRow: Int) {
        (window as? WorkspaceWindow)?.cursorEffectOverlay.observeCursor(
            paneID: pane.id,
            terminalView: self,
            cursorRectInTerminal: cursorRectInTerminal,
            colorRGB: colorRGB,
            gridColumn: gridColumn,
            gridRow: gridRow
        )
    }
    func renderStopCopyShine() { stopCopyShine() }
    func renderCompositionLayout() -> PreeditLayout? { inputController.compositionLayout() }
    func renderPostAccessibilityValueChangedIfNeeded() { _ = accessibilityAdapter.postValueChangedIfNeeded() }
    func renderClearBackingLayerContents() {
        layer?.contents = nil
        layer?.backgroundColor = nil
    }

    // MARK: - TerminalInputHost

    var inputSelfView: TerminalView { self }
    var inputBounds: NSRect { bounds }
    var inputWindow: NSWindow? { window }
    var inputPresentationEligible: Bool { presentationEligible }
    var inputCanReceiveTextInputCallbacks: Bool { canReceiveTextInputCallbacks }
    var inputIsHiddenOrHasHiddenAncestor: Bool { isHiddenOrHasHiddenAncestor }
    var inputApplicationActive: Bool { applicationActive }
    var inputSelectionPreferences: TerminalSelectionPreferences { selectionPreferences }
    var inputTypography: TerminalTypography { typography }
    var inputColorPreferences: TerminalColorPreferences { colorPreferences }
    var inputDelegatesDefaultBackground: Bool { effectiveDelegatesDefaultBackground }
    var inputFont: NSFont { font }
    var inputThemeColors: WorkspaceThemeRoles { themeColors }
    var inputRenderTheme: TerminalRenderTheme { renderTheme }
    var inputBackingScale: CGFloat { backingScale }
    var inputCellWidth: CGFloat { cellWidth }
    var inputCellHeight: CGFloat { cellHeight }
    var inputHorizontalInset: CGFloat { horizontalInset }
    var inputTopInset: CGFloat { gridTopInset }
    var inputBottomInset: CGFloat { bottomInset }
    var inputHistoryScrollerHidden: Bool { historyScroller.isHidden }
    var inputHistoryScrollerFrame: NSRect { historyScroller.frame }
    func inputConvertFromWindow(_ point: NSPoint) -> NSPoint { convert(point, from: nil) }
    func inputConvertToWindow(_ rect: NSRect) -> NSRect { convert(rect, to: nil) }
    func inputCellRect(_ column: Int, _ row: Int) -> NSRect { cellRect(column, row) }
    func inputCoordinate(_ point: NSPoint) -> (Int, Int) { coordinate(point) }
    func inputSetToolTip(_ text: String?) { toolTip = text }
    func inputSetNeedsDisplayFull() { needsDisplay = true }
    func inputHandlePreeditChanged() {
        if !renderCoordinator.handlePreeditOrCursorRedraw() {
            needsDisplay = true
        }
    }
    func inputInvalidateCharacterCoordinates() { inputContext?.invalidateCharacterCoordinates() }
    func inputDiscardMarkedText() { inputContext?.discardMarkedText() }
    func inputInterpretKeyEvents(_ events: [NSEvent]) { interpretKeyEvents(events) }
    func inputFocusOnPointerDown() { focusOnPointerDown() }
    func inputUpdateHistoryHover(with event: NSEvent) { updateHistoryHover(with: event) }
    func inputUpdateHistoryHover(at point: NSPoint) { updateHistoryHover(at: point) }
    func inputRefreshHistoryScroller() { refreshHistoryScroller() }
    func inputRestartCursorBlink() { restartCursorBlink() }
    func inputReconcileCursorBlinkTimer() { reconcileCursorBlinkTimer() }
    func inputStartCopyShine() { startCopyShine() }
    func inputReceivesPointerHover(at windowPoint: NSPoint) -> Bool { receivesPointerHover(at: windowPoint) }
    func inputScrollToBeginningOfDocument() { scrollToBeginningOfDocument(nil) }
    func inputScrollToEndOfDocument() { scrollToEndOfDocument(nil) }
    func inputScrollPageUp() { scrollPageUp(nil) }
    func inputScrollPageDown() { scrollPageDown(nil) }
    func inputCopy() { copy(nil) }
    func inputPaste() { paste(nil) }
    func inputSuperRightMouseDown(with event: NSEvent) { super.rightMouseDown(with: event) }
    func inputSuperQuickLook(with event: NSEvent) { super.quickLook(with: event) }
}

extension NSColor {
    convenience init(rgb: UInt32) {
        self.init(srgbRed: CGFloat((rgb >> 16) & 255) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                  blue: CGFloat(rgb & 255) / 255, alpha: 1)
    }
}

struct TerminalSurface: NSViewRepresentable {
    @ObservedObject var pane: TerminalPane
    var fontSize: CGFloat
    var typography = TerminalTypography.standard
    var dark: Bool
    @Environment(\.workspaceTheme) private var selectedTheme
    @Environment(\.workspaceInterface) private var interfaceAppearance
    var fadedSurface = false
    var paneStyle: WorkspacePaneStyle = .comfortable
    var contentOpacity = 1.0
    var improveTextContrast = true
    var selectionPreferences = TerminalSelectionPreferences.standard
    var cursorPreferences = TerminalCursorPreferences.standard
    var inputPreferences = TerminalInputPreferences.standard
    var paddingPreferences = TerminalPaddingPreferences.standard
    var colorPreferences = TerminalColorPreferences.standard
    var floating = false
    var delegatesDefaultBackground = false
    var headerAbove = false
    var metalRendererEnabled = false
    var smoothTerminalResizing = true
    var gridHold: TerminalGridHold?
    var layoutTarget: NSSize?
    func makeNSView(context: Context) -> TerminalView {
        TerminalView(pane: pane, openURL: { [weak pane] in RemoteHostLinks.open($0, hostID: pane?.serverClient?.remoteHostID) })
    }
    static func dismantleNSView(_ view: TerminalView, coordinator: ()) {
        view.relinquishPresentation()
    }
    func updateNSView(_ view: TerminalView, context: Context) {
        let restored = view.restoreOwnedPresentation()
        if view.typography != typography { view.typography = typography }
        if view.fontSize != fontSize { view.fontSize = fontSize }
        if view.dark != dark { view.dark = dark }
        if view.selectedTheme != selectedTheme { view.selectedTheme = selectedTheme }
        if view.interfaceAppearance != interfaceAppearance { view.interfaceAppearance = interfaceAppearance }
        if view.fadedSurface != fadedSurface { view.fadedSurface = fadedSurface }
        if view.paneStyle != paneStyle { view.paneStyle = paneStyle }
        if view.contentOpacity != contentOpacity { view.contentOpacity = contentOpacity }
        if view.delegatesDefaultBackground != delegatesDefaultBackground { view.delegatesDefaultBackground = delegatesDefaultBackground }
        let alpha = delegatesDefaultBackground ? contentOpacity : 1
        if view.alphaValue != alpha { view.alphaValue = alpha }
        if view.improveTextContrast != improveTextContrast { view.improveTextContrast = improveTextContrast }
        if view.selectionPreferences != selectionPreferences { view.selectionPreferences = selectionPreferences }
        if view.cursorPreferences != cursorPreferences { view.cursorPreferences = cursorPreferences }
        if view.inputPreferences != inputPreferences { view.inputPreferences = inputPreferences }
        if view.paddingPreferences != paddingPreferences { view.paddingPreferences = paddingPreferences }
        if view.headerAbove != headerAbove { view.headerAbove = headerAbove }
        if view.colorPreferences != colorPreferences { view.colorPreferences = colorPreferences }
        if view.floating != floating { view.floating = floating }
        if view.metalRendererEnabled != metalRendererEnabled { view.metalRendererEnabled = metalRendererEnabled }
        if view.smoothTerminalResizing != smoothTerminalResizing { view.smoothTerminalResizing = smoothTerminalResizing }
        if view.gridHold !== gridHold { view.gridHold = gridHold }
        if view.layoutTarget != layoutTarget { view.layoutTarget = layoutTarget }
        view.updateTerminalFocus(syncApplicationActivity: true)
        if restored { view.configureCursorPreferences(); pane.onViewReady?() }
    }
}

extension NSMenu {
    /// Disables macOS 15.2+ Writing Tools context menu items while remaining source-compatible
    /// with older SDKs (such as Xcode 16.1 / macOS 15.1 SDK on CI runners).
    func disableWritingToolsItemsIfAvailable() {
        guard #available(macOS 15.2, *) else { return }
        #if compiler(>=6.1)
        automaticallyInsertsWritingToolsItems = false
        #else
        disableWritingToolsItemsDynamically()
        #endif
    }

    func disableWritingToolsItemsDynamically() {
        let selector = NSSelectorFromString("setAutomaticallyInsertsWritingToolsItems:")
        guard responds(to: selector) else { return }
        setValue(false, forKey: "automaticallyInsertsWritingToolsItems")
    }

    var writingToolsItemsAutomaticallyInserted: Bool? {
        let selector = NSSelectorFromString("automaticallyInsertsWritingToolsItems")
        guard responds(to: selector) else { return nil }
        return value(forKey: "automaticallyInsertsWritingToolsItems") as? Bool
    }
}
