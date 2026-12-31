import AppKit
import Metal
import QuartzCore
import simd

final class CursorEffectOverlayView: NSView {
    static var idleDrawableReleaseGraceInterval: TimeInterval = 3.0
    /// Sustained rapid cursor moves within `burstSuppressionWindow` (e.g. PTY floods)
    /// temporarily pause trail animation so Metal drawables aren't churned at 60-120 Hz.
    static var burstSuppressionThreshold: Int = 10
    static var burstSuppressionWindow: TimeInterval = 0.15
    static var burstSuppressionCooldown: TimeInterval = 0.25
    /// Brief settle window after tab/session/zoom switches so SwiftUI layout settlement,
    /// Focus-In (`\x1b[I`), and `SIGWINCH` TUI redraws silently re-anchor the cursor
    /// at the input box instead of shooting a trail across the window.
    static var contextResetSuppressionInterval: TimeInterval = 0.35
    static var focusInSuppressionInterval: TimeInterval = 0.35

    private var metalLayer: CAMetalLayer?
    private var activePixelRect: (x: Int, y: Int, width: Int, height: Int) = (0, 0, 0, 0)
    private var activeFullPixelSize: (width: Int, height: Int) = (0, 0)
    private var cache: CursorEffectPipelineCache?
    private let cacheProvider: () -> CursorEffectPipelineCache
    private var displayLink: CADisplayLink?
    private var idleReleaseTimer: Timer?
    private let startTime = CACurrentMediaTime()
    private var lastFrameTime: Double = 0
    private var frameCounter: Int = 0
    private var burstWindowStart: Double = -10
    private var burstMoveCount: Int = 0
    private var burstSuppressedUntil: Double = -10
    private var contextResetSuppressedUntil: Double = -10
    private var suppressedPaneID: UUID?
    private var paneSuppressedUntil: Double = -10
    private(set) var burstSuppressedCount = 0

    private struct Anchor {
        var paneID: UUID
        var cursor: SIMD4<Float>
        var color: SIMD4<Float>
        var gridColumn: Int?
        var gridRow: Int?
    }

    private var currentAnchor: Anchor?
    private var previousAnchor: Anchor?
    private var cursorChangeTime: Double = -10
    private var focusChangeTime: Double = -10
    private var needsClearPass = false

    private(set) var renderedFrameCount = 0
    private(set) var transitionCount = 0
    private(set) var scheduledImmediateTickCount = 0
    private(set) var clearPassCount = 0
    var currentDrawableSize: CGSize { metalLayer?.drawableSize ?? .zero }
    var maximumDrawableCountForTesting: Int { metalLayer?.maximumDrawableCount ?? 0 }
    var activeMetalLayerForTesting: CAMetalLayer? { metalLayer }
    var isMetalInitialized: Bool { metalLayer != nil || cache != nil }
    var isAnimating: Bool { displayLink != nil }

    var enabled = false {
        didSet {
            guard enabled != oldValue else { return }
            isHidden = !enabled
            if !enabled {
                cancelIdleReleaseTimer()
                stopAnimation(clearDrawable: false)
                currentAnchor = nil
                previousAnchor = nil
                burstMoveCount = 0
                burstSuppressedUntil = -10
                contextResetSuppressedUntil = -10
                suppressedPaneID = nil
                paneSuppressedUntil = -10
                releaseDrawables()
            } else {
                ensureMetalLayer()
                syncDrawableGeometry()
                scheduleIdleDrawableRelease()
            }
        }
    }

    var shaderChoice: CursorShaderChoice = .comet {
        didSet {
            guard shaderChoice != oldValue else { return }
            if enabled {
                let resolvedCache = resolvedPipelineCache()
                let format = metalLayer?.pixelFormat ?? .bgra8Unorm
                resolvedCache.prewarmAsync(choice: shaderChoice, pixelFormat: format)
            }
        }
    }

    var motionAllowed: () -> Bool = { true }

    private static func makeMetalLayer(device: MTLDevice?) -> CAMetalLayer {
        let layer = CAMetalLayer()
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.isOpaque = false
        layer.framebufferOnly = true
        layer.maximumDrawableCount = 2
        layer.backgroundColor = CGColor.clear
        layer.presentsWithTransaction = false
        return layer
    }

    init(frame: NSRect = .zero, cache: CursorEffectPipelineCache? = nil) {
        if let cache {
            self.cache = cache
            self.cacheProvider = { cache }
        } else {
            self.cacheProvider = { CursorEffectPipelineCache.shared }
        }
        super.init(frame: frame)
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unsupported") }

    deinit {
        displayLink?.invalidate()
        idleReleaseTimer?.invalidate()
    }

    private func resolvedPipelineCache() -> CursorEffectPipelineCache {
        if let cache { return cache }
        let created = cacheProvider()
        self.cache = created
        return created
    }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {}

    @discardableResult
    private func ensureMetalLayer() -> CAMetalLayer {
        if let existing = metalLayer { return existing }
        let resolvedCache = resolvedPipelineCache()
        if !wantsLayer || self.layer == nil {
            wantsLayer = true
            if self.layer == nil {
                let container = CALayer()
                container.backgroundColor = nil
                container.isOpaque = false
                self.layer = container
            }
        }
        let fresh = Self.makeMetalLayer(device: resolvedCache.device)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fresh.isHidden = true
        fresh.frame = CGRect(x: 0, y: 0, width: 1, height: 1)
        fresh.drawableSize = CGSize(width: 2, height: 2)
        self.layer?.addSublayer(fresh)
        CATransaction.commit()
        metalLayer = fresh
        activePixelRect = (0, 0, 0, 0)
        activeFullPixelSize = (0, 0)
        return fresh
    }

    private func releaseDrawables() {
        cancelIdleReleaseTimer()
        // CAMetalLayer ignores assigning .zero once sized, so shrink + clear contents on the
        // sublayer and detach it so idle/disabled windows hold 0 MB of Metal swapchain VRAM.
        if let existing = metalLayer {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            existing.isHidden = true
            existing.contents = nil
            if existing.drawableSize != .zero {
                existing.drawableSize = CGSize(width: 1, height: 1)
            }
            existing.removeFromSuperlayer()
            CATransaction.commit()
            metalLayer = nil
        }
        activePixelRect = (0, 0, 0, 0)
        activeFullPixelSize = (0, 0)
        // Avoid tearing down/rebuilding the full-window container layer during brief 3s idle pauses;
        // only release the container when disabled, detached, or hidden.
        if !enabled || window == nil || isHiddenOrHasHiddenAncestor {
            layer = nil
            wantsLayer = false
        }
    }

    private func cancelIdleReleaseTimer() {
        idleReleaseTimer?.invalidate()
        idleReleaseTimer = nil
    }

    private func scheduleIdleDrawableRelease() {
        cancelIdleReleaseTimer()
        guard enabled, metalLayer != nil else { return }
        let delay = max(0.01, Self.idleDrawableReleaseGraceInterval)
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.idleReleaseTimer = nil
            guard !self.isAnimating else { return }
            self.releaseDrawables()
        }
        timer.tolerance = min(0.5, delay * 0.1)
        idleReleaseTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func isAccessibilityHidden() -> Bool { true }
    override var acceptsFirstResponder: Bool { false }

    override func layout() {
        super.layout()
        if enabled && (metalLayer != nil || isAnimating) {
            syncDrawableGeometry()
        }
    }

    private final class DisplayLinkTarget: NSObject {
        weak var owner: CursorEffectOverlayView?
        init(owner: CursorEffectOverlayView) { self.owner = owner }
        @objc func handleDisplayLink(_ sender: CADisplayLink) {
            guard let owner else {
                sender.invalidate()
                return
            }
            owner.tick()
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            stopAnimation(clearDrawable: false)
            releaseDrawables()
        } else if enabled && metalLayer != nil {
            syncDrawableGeometry()
        }
    }

    override func viewDidHide() {
        super.viewDidHide()
        stopAnimation(clearDrawable: false)
        releaseDrawables()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        if enabled && metalLayer != nil {
            syncDrawableGeometry()
        }
    }

    private func backingScaleAndFullPixelSize() -> (scale: CGFloat, fullW: Int, fullH: Int) {
        let scale = max(1, window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2)
        let fullW = max(1, Int((bounds.width * scale).rounded()))
        let fullH = max(1, Int((bounds.height * scale).rounded()))
        return (scale, fullW, fullH)
    }

    /// Sizes and positions the child `CAMetalLayer` tightly around the active cursor trail's
    /// scissor rect (typically ~256x140 px = ~0.3 MB instead of a full-window 3324x1982 = ~51 MB
    /// swapchain), reusing the current sublayer rect while consecutive keystrokes stay inside it.
    private func positionSublayer(
        for scissor: MTLScissorRect,
        fullW: Int,
        fullH: Int,
        scale: CGFloat
    ) -> (layer: CAMetalLayer, originX: Int, originY: Int, width: Int, height: Int)? {
        guard scissor.width > 0, scissor.height > 0, fullW >= 2, fullH >= 2 else { return nil }
        let targetLayer = ensureMetalLayer()
        let scissorArea = scissor.width * scissor.height
        let existingArea = activePixelRect.width * activePixelRect.height
        let canReuse = activeFullPixelSize.width == fullW
            && activeFullPixelSize.height == fullH
            && activePixelRect.width >= 2
            && activePixelRect.height >= 2
            && scissor.x >= activePixelRect.x
            && scissor.y >= activePixelRect.y
            && (scissor.x + scissor.width) <= (activePixelRect.x + activePixelRect.width)
            && (scissor.y + scissor.height) <= (activePixelRect.y + activePixelRect.height)
            && existingArea <= max(scissorArea * 4, 256 * 256)

        if canReuse {
            if targetLayer.isHidden {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                targetLayer.isHidden = false
                CATransaction.commit()
            }
            return (targetLayer, activePixelRect.x, activePixelRect.y, activePixelRect.width, activePixelRect.height)
        }

        // Pad horizontally for typing along a line and align to 16 px boundaries for GPU tiles.
        let padX = 64
        let padY = 32
        let rawX0 = max(0, scissor.x - padX)
        let rawY0 = max(0, scissor.y - padY)
        let rawX1 = min(fullW, scissor.x + scissor.width + padX)
        let rawY1 = min(fullH, scissor.y + scissor.height + padY)
        let x0 = (rawX0 / 16) * 16
        let y0 = (rawY0 / 16) * 16
        let x1 = min(fullW, max(x0 + 2, ((rawX1 + 15) / 16) * 16))
        let y1 = min(fullH, max(y0 + 2, ((rawY1 + 15) / 16) * 16))
        let subW = max(2, x1 - x0)
        let subH = max(2, y1 - y0)

        // `CALayer.isGeometryFlipped` is a relative XOR against the superlayer — inside
        // WorkspaceWindow's `FlippedContentView`, AppKit sets `isGeometryFlipped = true`
        // to cancel the superview's flip so our sublayer coordinate space stays bottom-up
        // (`contentsAreFlipped() == false`, matching `NSView.isFlipped == false`).
        let containerFlipped = self.layer?.contentsAreFlipped() ?? self.isFlipped
        let frameX = CGFloat(x0) / scale
        let frameY = containerFlipped ? (CGFloat(y0) / scale) : (CGFloat(fullH - (y0 + subH)) / scale)
        let frame = CGRect(x: frameX, y: frameY, width: CGFloat(subW) / scale, height: CGFloat(subH) / scale)
        let size = CGSize(width: subW, height: subH)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if targetLayer.contentsScale != scale {
            targetLayer.contentsScale = scale
        }
        if targetLayer.frame != frame {
            targetLayer.frame = frame
        }
        if targetLayer.drawableSize != size {
            targetLayer.drawableSize = size
        }
        targetLayer.isHidden = false
        CATransaction.commit()

        activePixelRect = (x0, y0, subW, subH)
        activeFullPixelSize = (fullW, fullH)
        return (targetLayer, x0, y0, subW, subH)
    }

    private func syncDrawableGeometry() {
        guard enabled else {
            if metalLayer != nil {
                releaseDrawables()
            }
            return
        }
        let targetLayer = ensureMetalLayer()
        let (scale, fullW, fullH) = backingScaleAndFullPixelSize()
        if targetLayer.contentsScale != scale {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            targetLayer.contentsScale = scale
            CATransaction.commit()
        }
        if let current = currentAnchor, let previous = previousAnchor {
            let scissor = CursorEffectPipelineCache.scissorRect(
                for: shaderChoice,
                currentCursor: current.cursor,
                previousCursor: previous.cursor,
                drawableWidth: fullW,
                drawableHeight: fullH
            )
            if scissor.width > 0 && scissor.height > 0 {
                _ = positionSublayer(for: scissor, fullW: fullW, fullH: fullH, scale: scale)
                return
            }
        }
        // No active trail yet: keep a minimal 2x2 hidden sublayer instead of a full-window swapchain.
        if activeFullPixelSize.width != fullW || activeFullPixelSize.height != fullH {
            activePixelRect = (0, 0, 0, 0)
            activeFullPixelSize = (fullW, fullH)
        }
    }

    func observeCursor(
        paneID: UUID,
        terminalView: NSView,
        cursorRectInTerminal: NSRect,
        colorRGB: UInt32,
        gridColumn: Int? = nil,
        gridRow: Int? = nil
    ) {
        guard enabled, motionAllowed(), window != nil, terminalView.window === window else {
            if !enabled {
                stopAnimation(clearDrawable: false)
            } else if !motionAllowed(), isAnimating || needsClearPass {
                stopAnimation(clearDrawable: true)
            }
            return
        }
        guard terminalView.bounds.width > 1, terminalView.bounds.height > 1 else { return }
        let scale = Float(window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2)
        let inOverlay = convert(cursorRectInTerminal, from: terminalView)
        guard inOverlay.width > 0, inOverlay.height > 0,
              inOverlay.width.isFinite, inOverlay.height.isFinite else { return }

        let nextCursor = SIMD4<Float>(
            Float(inOverlay.minX) * scale,
            Float(inOverlay.maxY) * scale,
            max(2, Float(inOverlay.width) * scale),
            max(2, Float(inOverlay.height) * scale)
        )
        let nextColor = SIMD4<Float>(
            Float((colorRGB >> 16) & 0xFF) / 255.0,
            Float((colorRGB >> 8) & 0xFF) / 255.0,
            Float(colorRGB & 0xFF) / 255.0,
            1.0
        )
        let nextAnchor = Anchor(
            paneID: paneID,
            cursor: nextCursor,
            color: nextColor,
            gridColumn: gridColumn,
            gridRow: gridRow
        )

        guard let existing = currentAnchor else {
            currentAnchor = nextAnchor
            previousAnchor = nextAnchor
            focusChangeTime = elapsedTime
            return
        }

        let dx = abs(existing.cursor.x - nextCursor.x)
        let dy = abs(existing.cursor.y - nextCursor.y)
        let dw = abs(existing.cursor.z - nextCursor.z)
        let dh = abs(existing.cursor.w - nextCursor.w)
        if dx < 0.5 && dy < 0.5 && dw < 0.5 && dh < 0.5 {
            currentAnchor = nextAnchor
            if existing.paneID != paneID {
                previousAnchor = nextAnchor
                focusChangeTime = elapsedTime
            }
            return
        }

        if existing.paneID == paneID,
           let prevCol = existing.gridColumn, let prevRow = existing.gridRow,
           let nextCol = gridColumn, let nextRow = gridRow,
           prevCol == nextCol && prevRow == nextRow {
            // The cursor stayed on the same terminal cell; only the terminal view's
            // layout/scale frame moved (e.g. tab transition, sidebar toggle, window resize).
            currentAnchor = nextAnchor
            previousAnchor = nextAnchor
            return
        }

        let now = elapsedTime
        if now < contextResetSuppressedUntil {
            // Post-tab/session/zoom settle window: silently follow the cursor as layout,
            // Focus-In (\x1b[I), and SIGWINCH redraws converge on the input box.
            currentAnchor = nextAnchor
            previousAnchor = nextAnchor
            if existing.paneID != paneID { focusChangeTime = now }
            return
        }
        if existing.paneID == paneID, suppressedPaneID == paneID, now < paneSuppressedUntil {
            // Within-pane Focus-In / resize reflow settle window: re-anchor silently without
            // interfering with intentional sibling split-pane focus jumps.
            currentAnchor = nextAnchor
            previousAnchor = nextAnchor
            return
        }
        if now - burstWindowStart > Self.burstSuppressionWindow {
            burstWindowStart = now
            burstMoveCount = 1
        } else {
            burstMoveCount += 1
        }
        if burstMoveCount >= Self.burstSuppressionThreshold || now < burstSuppressedUntil {
            burstSuppressedUntil = now + Self.burstSuppressionCooldown
            burstSuppressedCount += 1
            currentAnchor = nextAnchor
            previousAnchor = nextAnchor
            if existing.paneID != paneID { focusChangeTime = now }
            if isAnimating || needsClearPass {
                stopAnimation(clearDrawable: true)
            }
            return
        }

        previousAnchor = existing
        currentAnchor = nextAnchor
        cursorChangeTime = now
        if existing.paneID != paneID {
            focusChangeTime = now
        }
        transitionCount += 1
        cancelIdleReleaseTimer()
        syncDrawableGeometry()
        startAnimationLoop()
    }

    func retirePane(_ paneID: UUID) {
        if suppressedPaneID == paneID {
            suppressedPaneID = nil
            paneSuppressedUntil = -10
        }
        if currentAnchor?.paneID == paneID {
            currentAnchor = nil
            previousAnchor = nil
            stopAnimation(clearDrawable: true)
        }
    }

    /// Clears cursor anchors, starts a brief settle window, and stops active trail animation
    /// when switching tabs, sessions, or zoom state so prior canvases and post-switch TUI
    /// redraws never trail into the newly presented input box.
    func resetContext() {
        burstMoveCount = 0
        burstSuppressedUntil = -10
        suppressedPaneID = nil
        paneSuppressedUntil = -10
        contextResetSuppressedUntil = elapsedTime + max(0, Self.contextResetSuppressionInterval)
        guard currentAnchor != nil || previousAnchor != nil || isAnimating || needsClearPass else { return }
        currentAnchor = nil
        previousAnchor = nil
        stopAnimation(clearDrawable: true)
    }

    /// Suppresses within-pane cursor trails briefly (e.g. after Focus-In `\x1b[I` or `SIGWINCH`
    /// grid resize) so TUI prompt redraws re-anchor silently without affecting sibling split jumps.
    func suppressTransitions(for paneID: UUID, duration: TimeInterval) {
        guard duration > 0 else { return }
        let until = elapsedTime + duration
        if suppressedPaneID == paneID {
            paneSuppressedUntil = max(paneSuppressedUntil, until)
        } else {
            suppressedPaneID = paneID
            paneSuppressedUntil = until
        }
    }

    /// Lifts tab-switch / focus-in / resize suppression early once the user starts typing in an
    /// already-anchored pane so the very first keystroke still produces a crisp cursor trail.
    func noteUserInput(paneID: UUID) {
        guard currentAnchor?.paneID == paneID else { return }
        contextResetSuppressedUntil = -10
        if suppressedPaneID == paneID {
            suppressedPaneID = nil
            paneSuppressedUntil = -10
        }
    }

    private var elapsedTime: Double {
        CACurrentMediaTime() - startTime
    }

    private func startAnimationLoop() {
        guard displayLink == nil else { return }
        lastFrameTime = elapsedTime
        let target = DisplayLinkTarget(owner: self)
        let link = self.displayLink(target: target, selector: #selector(DisplayLinkTarget.handleDisplayLink(_:)))
        if #available(macOS 14.0, *) {
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        }
        link.add(to: .main, forMode: .common)
        displayLink = link
        scheduledImmediateTickCount += 1
        // Defer first Metal drawable acquisition out of AppKit's synchronous draw(_:) pass.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.displayLink != nil else { return }
            self.tick()
        }
    }

    func stopAnimation(clearDrawable: Bool) {
        displayLink?.invalidate()
        displayLink = nil
        guard enabled, !isHiddenOrHasHiddenAncestor else {
            needsClearPass = false
            return
        }
        if clearDrawable || needsClearPass {
            clearOverlayDrawable()
            needsClearPass = false
        }
        scheduleIdleDrawableRelease()
    }

    fileprivate func tick() {
        guard enabled, !isHiddenOrHasHiddenAncestor, motionAllowed(), window != nil,
              let current = currentAnchor, let previous = previousAnchor else {
            stopAnimation(clearDrawable: enabled && !isHiddenOrHasHiddenAncestor)
            return
        }
        let now = elapsedTime
        let age = now - cursorChangeTime
        if age >= shaderChoice.duration + 0.03 {
            stopAnimation(clearDrawable: true)
            return
        }
        let dt = max(1.0 / 240.0, min(0.1, now - lastFrameTime))
        lastFrameTime = now
        frameCounter += 1

        let (scale, fullW, fullH) = backingScaleAndFullPixelSize()
        guard fullW >= 2, fullH >= 2 else { return }
        let scissor = CursorEffectPipelineCache.scissorRect(
            for: shaderChoice,
            currentCursor: current.cursor,
            previousCursor: previous.cursor,
            drawableWidth: fullW,
            drawableHeight: fullH
        )
        guard scissor.width > 0, scissor.height > 0,
              let sub = positionSublayer(for: scissor, fullW: fullW, fullH: fullH, scale: scale) else {
            if let existing = metalLayer, !existing.isHidden {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                existing.isHidden = true
                CATransaction.commit()
            }
            return
        }
        let targetLayer = sub.layer
        let resolvedCache = resolvedPipelineCache()
        guard let commandQueue = resolvedCache.commandQueue,
              let pipeline = resolvedCache.pipelineIfReady(for: shaderChoice, pixelFormat: targetLayer.pixelFormat),
              let drawable = targetLayer.nextDrawable(),
              let commandBuffer = commandQueue.makeCommandBuffer() else {
            return
        }

        let drawableW = drawable.texture.width
        let drawableH = drawable.texture.height
        let localX0 = max(0, min(drawableW, scissor.x - sub.originX))
        let localY0 = max(0, min(drawableH, scissor.y - sub.originY))
        let localX1 = max(localX0, min(drawableW, (scissor.x + scissor.width) - sub.originX))
        let localY1 = max(localY0, min(drawableH, (scissor.y + scissor.height) - sub.originY))
        let localScissor = MTLScissorRect(x: localX0, y: localY0, width: localX1 - localX0, height: localY1 - localY0)

        let uniforms = CursorEffectUniforms(
            resolution: SIMD4<Float>(Float(fullW), Float(fullH), 1.0, 0.0),
            timing: SIMD4<Float>(Float(now), Float(dt), Float(1.0 / dt), Float(frameCounter)),
            currentCursor: current.cursor,
            previousCursor: previous.cursor,
            currentCursorColor: current.color,
            previousCursorColor: previous.color,
            cursorTiming: SIMD4<Float>(Float(cursorChangeTime), Float(focusChangeTime), 1.0, Float(shaderChoice.duration)),
            mouse: .zero,
            date: .zero
        )
        var gpuUniforms = uniforms.makeGPUUniforms(
            duration: Float(shaderChoice.duration),
            viewportOrigin: SIMD2<Float>(Float(sub.originX), Float(sub.originY))
        )

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)

        if let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) {
            if localScissor.width > 0 && localScissor.height > 0 {
                encoder.setScissorRect(localScissor)
                encoder.setRenderPipelineState(pipeline)
                encoder.setFragmentBytes(&gpuUniforms, length: MemoryLayout<CursorEffectGPUUniforms>.stride, index: 0)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            }
            encoder.endEncoding()
        }
        commandBuffer.present(drawable)
        commandBuffer.commit()
        renderedFrameCount += 1
        needsClearPass = true
    }

    private func clearOverlayDrawable() {
        guard enabled, !isHidden, window != nil,
              let targetLayer = metalLayer,
              targetLayer.drawableSize.width >= 1, targetLayer.drawableSize.height >= 1,
              let commandQueue = cache?.commandQueue,
              let drawable = targetLayer.nextDrawable(),
              let commandBuffer = commandQueue.makeCommandBuffer() else { return }
        clearPassCount += 1
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        if let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) {
            encoder.endEncoding()
        }
        commandBuffer.present(drawable)
        commandBuffer.commit()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        targetLayer.isHidden = true
        CATransaction.commit()
    }

    var debugSnapshot: [String: Any] {
        [
            "enabled": enabled,
            "shader": shaderChoice.rawValue,
            "animating": isAnimating,
            "renderedFrames": renderedFrameCount,
            "transitions": transitionCount
        ]
    }
}
