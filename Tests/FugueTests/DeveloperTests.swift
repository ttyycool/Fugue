import AppKit
import CTerminal
import Metal
import simd
import XCTest
import FugueControlProtocol
@testable import Fugue
import FugueTestDefaults

final class DeveloperTests:XCTestCase {
    func testPreferencesSynchronizeAcrossModelsAndClosedModelsCannotPersist()throws {
        _ = NSApplication.shared;NSApp.setActivationPolicy(.prohibited)
        let name=TestDefaults.name("fugue-developer-"+UUID().uuidString),defaults=TestDefaults.suite(name)!
        defer{defaults.removeTestSuite(named: name)}
        let first=WorkspaceModel(cwd:"/tmp",defaults:defaults,startShell:false),second=WorkspaceModel(cwd:"/tmp",defaults:defaults,startShell:false)
        defer{first.closeAll();second.closeAll()}
        XCTAssertFalse(first.developer.enabled);first.developer.enabled=true
        first.developer.metalTerminalRenderer=true
        RunLoop.current.run(until:Date().addingTimeInterval(0.05));XCTAssertTrue(second.developer.enabled)
        XCTAssertTrue(second.developer.metalTerminalRenderer)
        XCTAssertTrue(DeveloperPreferences.load(defaults).enabled)
        XCTAssertTrue(DeveloperPreferences.load(defaults).metalTerminalRenderer)
        first.closeAll();first.developer.enabled=false;XCTAssertTrue(DeveloperPreferences.load(defaults).enabled)
    }
    func testCopiedEndpointRoundTripsEncodedSocketPathAndRejectsNetworkDestinations()throws {
        let path="/tmp/a space/terminal#1.sock",installation=DeveloperInstallation(endpoint:path)
        XCTAssertTrue(installation.endpoint.hasPrefix("unix:///"))
        XCTAssertEqual(try LocalControlSocket.filePath(installation.endpoint),path)
        XCTAssertEqual(try LocalControlCommand.parse(["whoami","--socket",installation.endpoint],environment:["FUGUE_SOCKET":path,"FUGUE_PANE":"inherited"]).request.block,"inherited")
        for value in ["unix://other-host/tmp/app.sock","unix:///tmp/app.sock?secret=x","https://example.com","relative.sock"]{XCTAssertThrowsError(try LocalControlSocket.filePath(value))}
    }

    func testCursorEffectOverlayDeduplicatesAnimationTicksAndReleasesDrawablesWhenDisabled() {
        _ = NSApplication.shared; NSApp.setActivationPolicy(.prohibited)
        let frame = NSRect(x: 0, y: 0, width: 320, height: 180)
        let root = NSView(frame: frame)
        let terminalStub = NSView(frame: frame)
        let overlay = CursorEffectOverlayView(frame: frame)
        root.addSubview(terminalStub)
        root.addSubview(overlay)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = root
        defer {
            overlay.enabled = false
            window.close()
        }

        // Disabled overlay keeps drawableSize == .zero across layout and never clears.
        overlay.layout()
        XCTAssertTrue(overlay.isHidden)
        XCTAssertEqual(overlay.currentDrawableSize, .zero)
        XCTAssertEqual(overlay.clearPassCount, 0)

        overlay.enabled = true
        XCTAssertFalse(overlay.isHidden)
        XCTAssertGreaterThan(overlay.currentDrawableSize.width, 0)
        XCTAssertGreaterThan(overlay.currentDrawableSize.height, 0)

        let paneID = UUID()
        overlay.observeCursor(paneID: paneID, terminalView: terminalStub, cursorRectInTerminal: NSRect(x: 10, y: 40, width: 10, height: 20), colorRGB: 0x4db3ff)
        XCTAssertEqual(overlay.transitionCount, 0)
        XCTAssertFalse(overlay.isAnimating)

        for step in 1...5 {
            overlay.observeCursor(
                paneID: paneID,
                terminalView: terminalStub,
                cursorRectInTerminal: NSRect(x: 10 + step * 30, y: 40, width: 10, height: 20),
                colorRGB: 0x4db3ff
            )
        }
        XCTAssertEqual(overlay.transitionCount, 5)
        XCTAssertTrue(overlay.isAnimating)
        XCTAssertEqual(overlay.scheduledImmediateTickCount, 1, "Rapid cursor moves while animating must not enqueue extra async ticks")

        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        let clearsBeforeDisable = overlay.clearPassCount

        overlay.enabled = false
        XCTAssertFalse(overlay.isAnimating)
        XCTAssertTrue(overlay.isHidden)
        XCTAssertEqual(overlay.currentDrawableSize, .zero, "Disabling overlay must release IOSurface drawables via zero drawableSize")
        XCTAssertEqual(overlay.clearPassCount, clearsBeforeDisable, "Disabling a hidden overlay must not allocate a fresh drawable just to clear")

        overlay.layout()
        XCTAssertEqual(overlay.currentDrawableSize, .zero)

        overlay.enabled = true
        XCTAssertGreaterThan(overlay.currentDrawableSize.width, 0)
        XCTAssertGreaterThan(overlay.currentDrawableSize.height, 0)
    }

    func testPrecomputedLinearCursorShadersAvoidPerPixelPowAndMatchReferencePixels() throws {
        guard MTLCreateSystemDefaultDevice() != nil else {
            throw XCTSkip("No Metal device available")
        }
        let cache = CursorEffectPipelineCache.shared
        // Single-pass native MSL must never compute sRGB pow(..., 2.4) per pixel or run a 2-pass overBlack/overWhite hack.
        XCTAssertFalse(CursorEffectShaderLibrary.metalSource.contains("2.4"), "Native MSL shaders must precompute linear colors on CPU")
        XCTAssertFalse(CursorEffectShaderLibrary.metalSource.contains("overWhite"), "Native MSL shaders must render in a single premultiplied pass")

        let testColors: [SIMD4<Float>] = [
            SIMD4<Float>(0.3, 0.7, 1.0, 1.0),
            SIMD4<Float>(0.02, 0.04, 0.5, 1.0)
        ]

        // Pipeline cache keys by (choice, pixelFormat) and compiles cleanly for multiple pixel formats.
        let pBGRA = try cache.pipeline(for: .blaze, pixelFormat: .bgra8Unorm)
        let pBGRA2 = try cache.pipeline(for: .blaze, pixelFormat: .bgra8Unorm)
        let pSRGB = try cache.pipeline(for: .blaze, pixelFormat: .bgra8Unorm_srgb)
        XCTAssertTrue(pBGRA === pBGRA2)
        XCTAssertFalse(pBGRA === pSRGB)

        for choice in CursorShaderChoice.allCases {
            for color in testColors {
                let uniforms = CursorEffectUniforms(
                    resolution: SIMD4<Float>(320, 160, 1, 0),
                    timing: SIMD4<Float>(0.08, 1.0 / 60.0, 60.0, 5.0),
                    currentCursor: SIMD4<Float>(220, 100, 10, 20),
                    previousCursor: SIMD4<Float>(60, 100, 10, 20),
                    currentCursorColor: color,
                    previousCursorColor: color,
                    cursorTiming: SIMD4<Float>(0.0, 0.0, 1.0, Float(choice.duration)),
                    mouse: .zero,
                    date: .zero
                )
                let scissored = try cache.renderOffscreen(choice: choice, width: 320, height: 160, uniforms: uniforms, useScissor: true)
                let fullPass = try cache.renderOffscreen(choice: choice, width: 320, height: 160, uniforms: uniforms, useScissor: false)
                XCTAssertEqual(scissored.count, fullPass.count)
                var maxDiff = 0
                for i in 0..<scissored.count {
                    maxDiff = max(maxDiff, abs(Int(scissored[i]) - Int(fullPass[i])))
                }
                XCTAssertLessThanOrEqual(maxDiff, 1, "Scissored native MSL shader \(choice.rawValue) diverged from full-frame render by \(maxDiff)")
            }
        }

        // On a Retina viewport, scissor rect around a small cursor jump covers a small fraction of full window area,
        // non-finite cursor inputs never trap, and Retina-height blaze/frozen glow halos stay within <=1/255 of full-frame renders.
        let retinaScissor = CursorEffectPipelineCache.scissorRect(
            for: .comet,
            currentCursor: SIMD4<Float>(300, 1200, 18, 36),
            previousCursor: SIMD4<Float>(240, 1200, 18, 36),
            drawableWidth: 2880,
            drawableHeight: 1800
        )
        XCTAssertLessThan(retinaScissor.width * retinaScissor.height, 2880 * 1800 / 10,
                          "Tight scissor rect must avoid full-screen fragment evaluation on Retina windows")

        let nanScissor = CursorEffectPipelineCache.scissorRect(
            for: .blaze,
            currentCursor: SIMD4<Float>(.nan, .infinity, 18, 36),
            previousCursor: SIMD4<Float>(-.infinity, 100, 18, 36),
            drawableWidth: 2880,
            drawableHeight: 1800
        )
        XCTAssertEqual(nanScissor.width, 0)
        XCTAssertEqual(nanScissor.height, 0)

        let hugeScissor = CursorEffectPipelineCache.scissorRect(
            for: .blaze,
            currentCursor: SIMD4<Float>(1e30, -1e30, 18, 36),
            previousCursor: SIMD4<Float>(-1e30, 1e30, 18, 36),
            drawableWidth: 2880,
            drawableHeight: 1800
        )
        XCTAssertLessThanOrEqual(hugeScissor.x + hugeScissor.width, 2880)
        XCTAssertLessThanOrEqual(hugeScissor.y + hugeScissor.height, 1800)

        for choice in [CursorShaderChoice.blaze, .blazeTapered, .blazeNoTrail, .frozen] {
            for travel in [Float(40), Float(100), Float(240)] {
                let retinaUniforms = CursorEffectUniforms(
                    resolution: SIMD4<Float>(1024, 1800, 1, 0),
                    timing: SIMD4<Float>(0.02, 1.0 / 60.0, 60.0, 2.0),
                    currentCursor: SIMD4<Float>(520 + travel, 900, 18, 36),
                    previousCursor: SIMD4<Float>(520, 900, 18, 36),
                    currentCursorColor: SIMD4<Float>(0.3, 0.7, 1.0, 1.0),
                    previousCursorColor: SIMD4<Float>(0.3, 0.7, 1.0, 1.0),
                    cursorTiming: SIMD4<Float>(0.0, 0.0, 1.0, Float(choice.duration)),
                    mouse: .zero,
                    date: .zero
                )
                let scissored = try cache.renderOffscreen(choice: choice, width: 1024, height: 1800, uniforms: retinaUniforms, useScissor: true)
                let fullPass = try cache.renderOffscreen(choice: choice, width: 1024, height: 1800, uniforms: retinaUniforms, useScissor: false)
                var maxDiff = 0
                for i in 0..<scissored.count {
                    maxDiff = max(maxDiff, abs(Int(scissored[i]) - Int(fullPass[i])))
                }
                XCTAssertLessThanOrEqual(maxDiff, 1, "Retina 1800px scissor for \(choice.rawValue) (travel=\(travel)) clipped glow halo by \(maxDiff)")
            }
        }
    }

    func testCursorEffectOverlayInitIsLazyAndReleasesIdleDrawables() {
        _ = NSApplication.shared; NSApp.setActivationPolicy(.prohibited)
        let originalGrace = CursorEffectOverlayView.idleDrawableReleaseGraceInterval
        CursorEffectOverlayView.idleDrawableReleaseGraceInterval = 0.05
        defer { CursorEffectOverlayView.idleDrawableReleaseGraceInterval = originalGrace }

        let frame = NSRect(x: 0, y: 0, width: 320, height: 180)
        let root = NSView(frame: frame)
        let terminalStub = NSView(frame: frame)
        let overlay = CursorEffectOverlayView(frame: frame)
        root.addSubview(terminalStub)
        root.addSubview(overlay)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = root
        defer {
            overlay.enabled = false
            window.close()
        }

        // Disabled overlay must NEVER spin up Metal device/layer during init, layout, or cursor events.
        XCTAssertFalse(overlay.isMetalInitialized, "Disabled CursorEffectOverlayView must not touch Metal at init")
        overlay.layout()
        overlay.observeCursor(paneID: UUID(), terminalView: terminalStub, cursorRectInTerminal: NSRect(x: 10, y: 40, width: 10, height: 20), colorRGB: 0x4db3ff)
        XCTAssertFalse(overlay.isMetalInitialized, "Disabled CursorEffectOverlayView must stay lazy across layout and cursor observations")
        XCTAssertEqual(overlay.currentDrawableSize, .zero)

        // Enabling initializes Metal lazily.
        overlay.enabled = true
        XCTAssertTrue(overlay.isMetalInitialized)
        XCTAssertGreaterThan(overlay.currentDrawableSize.width, 0)

        // Hiding the view/ancestor while animating stops CADisplayLink and releases drawables immediately.
        let paneID = UUID()
        overlay.observeCursor(paneID: paneID, terminalView: terminalStub, cursorRectInTerminal: NSRect(x: 10, y: 40, width: 10, height: 20), colorRGB: 0x4db3ff)
        overlay.observeCursor(paneID: paneID, terminalView: terminalStub, cursorRectInTerminal: NSRect(x: 100, y: 40, width: 10, height: 20), colorRGB: 0x4db3ff)
        XCTAssertTrue(overlay.isAnimating)
        root.isHidden = true
        XCTAssertFalse(overlay.isAnimating, "Hiding overlay ancestor must stop CADisplayLink")
        XCTAssertEqual(overlay.currentDrawableSize, .zero, "Hiding overlay ancestor must release drawables")
        root.isHidden = false

        // Re-acquires drawables on next move, then stopping animation schedules idle drawable release.
        overlay.observeCursor(paneID: paneID, terminalView: terminalStub, cursorRectInTerminal: NSRect(x: 180, y: 40, width: 10, height: 20), colorRGB: 0x4db3ff)
        XCTAssertGreaterThan(overlay.currentDrawableSize.width, 0)
        overlay.stopAnimation(clearDrawable: false)
        RunLoop.main.run(until: Date().addingTimeInterval(0.12))
        XCTAssertTrue(overlay.enabled)
        XCTAssertEqual(overlay.currentDrawableSize, .zero, "Idle enabled overlay must release CAMetalLayer drawables after grace timeout")

        // Verify CADisplayLink uses a weak target proxy so an animating overlay deallocates cleanly with no retain cycle.
        weak var weakOverlay: CursorEffectOverlayView?
        autoreleasepool {
            let tempRoot = NSView(frame: frame)
            let tempTerminal = NSView(frame: frame)
            let tempOverlay = CursorEffectOverlayView(frame: frame)
            weakOverlay = tempOverlay
            tempRoot.addSubview(tempTerminal)
            tempRoot.addSubview(tempOverlay)
            let tempWindow = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
            tempWindow.isReleasedWhenClosed = false
            tempWindow.contentView = tempRoot
            tempOverlay.enabled = true
            let tempPane = UUID()
            tempOverlay.observeCursor(paneID: tempPane, terminalView: tempTerminal, cursorRectInTerminal: NSRect(x: 10, y: 40, width: 10, height: 20), colorRGB: 0x4db3ff)
            tempOverlay.observeCursor(paneID: tempPane, terminalView: tempTerminal, cursorRectInTerminal: NSRect(x: 120, y: 40, width: 10, height: 20), colorRGB: 0x4db3ff)
            XCTAssertTrue(tempOverlay.isAnimating)
            tempWindow.close()
            XCTAssertTrue(tempOverlay.isAnimating, "Keep CADisplayLink active through teardown to verify weak-target deallocation")
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        XCTAssertNil(weakOverlay, "Animating CursorEffectOverlayView must not be retained by CADisplayLink")
    }

    func testCursorEffectOverlayIgnoresStationaryPaneChangesLayoutShiftsAndResetsOnTabSwitch() throws {
        _ = NSApplication.shared; NSApp.setActivationPolicy(.prohibited)
        let frame = NSRect(x: 0, y: 0, width: 480, height: 240)
        let root = NSView(frame: frame)
        let terminalStub = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 240))
        let secondStub = NSView(frame: NSRect(x: 240, y: 0, width: 240, height: 240))
        let overlay = CursorEffectOverlayView(frame: frame)
        root.addSubview(terminalStub)
        root.addSubview(secondStub)
        root.addSubview(overlay)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = root
        defer {
            overlay.enabled = false
            window.close()
        }

        overlay.enabled = true
        let paneA = UUID()
        let paneB = UUID()
        let paneC = UUID()

        // Initial anchor in paneA at grid (2, 1).
        overlay.observeCursor(
            paneID: paneA,
            terminalView: terminalStub,
            cursorRectInTerminal: NSRect(x: 20, y: 40, width: 10, height: 20),
            colorRGB: 0x4db3ff,
            gridColumn: 2,
            gridRow: 1
        )
        XCTAssertEqual(overlay.transitionCount, 0)
        XCTAssertFalse(overlay.isAnimating)

        // Same overlay screen coordinate reported by a different pane must NOT trigger a trail/flash.
        overlay.observeCursor(
            paneID: paneB,
            terminalView: terminalStub,
            cursorRectInTerminal: NSRect(x: 20, y: 40, width: 10, height: 20),
            colorRGB: 0x4db3ff,
            gridColumn: 2,
            gridRow: 1
        )
        XCTAssertEqual(overlay.transitionCount, 0, "Zero-displacement pane change must not trigger cursor trail")
        XCTAssertFalse(overlay.isAnimating)

        // View frame shift (e.g. tab transition / sidebar toggle / window resize) while terminal grid (col, row) is unchanged must NOT trigger a trail.
        terminalStub.frame = NSRect(x: 40, y: 24, width: 240, height: 216)
        overlay.observeCursor(
            paneID: paneB,
            terminalView: terminalStub,
            cursorRectInTerminal: NSRect(x: 20, y: 40, width: 10, height: 20),
            colorRGB: 0x4db3ff,
            gridColumn: 2,
            gridRow: 1
        )
        XCTAssertEqual(overlay.transitionCount, 0, "Frame shift without terminal grid movement must not trigger cursor trail")
        XCTAssertFalse(overlay.isAnimating)

        // Actual cursor movement within the same pane DOES trigger a trail.
        overlay.observeCursor(
            paneID: paneB,
            terminalView: terminalStub,
            cursorRectInTerminal: NSRect(x: 120, y: 40, width: 10, height: 20),
            colorRGB: 0x4db3ff,
            gridColumn: 12,
            gridRow: 1
        )
        XCTAssertEqual(overlay.transitionCount, 1, "Real cursor cell movement must trigger trail")
        XCTAssertTrue(overlay.isAnimating)

        // Switching focus to a sibling split pane at a different position DOES trigger a trail.
        overlay.observeCursor(
            paneID: paneC,
            terminalView: secondStub,
            cursorRectInTerminal: NSRect(x: 30, y: 80, width: 10, height: 20),
            colorRGB: 0x4db3ff,
            gridColumn: 3,
            gridRow: 4
        )
        XCTAssertEqual(overlay.transitionCount, 2, "Sibling split jump at different screen position must trigger trail")

        // Tab/session context reset clears anchor and stops animation; the newly focused tab anchors silently.
        overlay.resetContext()
        XCTAssertFalse(overlay.isAnimating)
        overlay.observeCursor(
            paneID: paneA,
            terminalView: terminalStub,
            cursorRectInTerminal: NSRect(x: 20, y: 40, width: 10, height: 20),
            colorRGB: 0x4db3ff,
            gridColumn: 2,
            gridRow: 1
        )
        XCTAssertEqual(overlay.transitionCount, 2, "First cursor observation after tab/session resetContext must not trail from prior tab")
        XCTAssertFalse(overlay.isAnimating)
    }

    private final class KeyWorkspaceWindow: WorkspaceWindow {
        override var isKeyWindow: Bool { true }
    }

    func testSwitchingTabsInWorkspaceWindowDoesNotTriggerSpuriousCursorTrail() throws {
        _ = NSApplication.shared; NSApp.setActivationPolicy(.prohibited)
        let suite = TestDefaults.name("fugue-cursor-tab-switch-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removeTestSuite(named: suite) }

        let window = KeyWorkspaceWindow(directory: "/tmp", defaults: defaults, startShell: false)
        defer { window.close() }
        window.makeKeyAndOrderFront(nil)
        window.model.cursorShadersEnabled = true
        window.model.cursorShader = .blaze
        let nop = try TerminalLaunchCommand.parse("/usr/bin/true")
        window.model.newTab(command: nop)
        window.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertTrue(window.cursorEffectOverlay.enabled)

        let tab1 = try XCTUnwrap(window.model.selectedTab)
        let pane1 = try XCTUnwrap(window.model.focusedPane)
        let view1 = try XCTUnwrap(pane1.view)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        XCTAssertTrue(window.makeFirstResponder(view1))
        XCTAssertTrue(view1.terminalFocused)
        view1.display()

        // Move cursor in tab 1 away from origin so tab 1 and tab 2 have distinct cursor positions
        // and verify real user-driven in-pane cursor movement DOES trigger the overlay.
        window.cursorEffectOverlay.noteUserInput(paneID: pane1.id)
        let moveTab1 = Array("\u{1b}[8;20H".utf8)
        tc_terminal_write(pane1.engine, moveTab1, moveTab1.count)
        view1.display()
        XCTAssertEqual(window.cursorEffectOverlay.transitionCount, 1, "In-pane cursor movement must trigger trail")

        // Create tab 2 at origin (1,1) and verify opening/switching to it triggers no cross-tab trail.
        window.model.newTab(command: nop)
        let tab2 = try XCTUnwrap(window.model.selectedTab)
        XCTAssertNotEqual(tab1, tab2)
        window.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        let pane2 = try XCTUnwrap(window.model.focusedPane)
        let view2 = try XCTUnwrap(pane2.view)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        XCTAssertTrue(window.makeFirstResponder(view2))
        XCTAssertTrue(view2.terminalFocused)
        view2.display()

        let transitionsBeforeSwitch = window.cursorEffectOverlay.transitionCount
        XCTAssertEqual(transitionsBeforeSwitch, 1, "Opening a new tab must not trail from tab 1")

        // Switch back to tab 1 and then to tab 2; neither switch should trigger a cross-tab trail,
        // even if the outgoing tab's view attempts to repaint during transition.
        window.model.selectTab(tab1)
        view2.display()
        window.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        let activeView1 = try XCTUnwrap(pane1.view)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        XCTAssertTrue(window.makeFirstResponder(activeView1))
        XCTAssertTrue(activeView1.terminalFocused)
        activeView1.display()

        window.model.selectTab(tab2)
        activeView1.display()
        window.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        let activeView2 = try XCTUnwrap(pane2.view)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        XCTAssertTrue(window.makeFirstResponder(activeView2))
        XCTAssertTrue(activeView2.terminalFocused)
        activeView2.display()

        XCTAssertEqual(
            window.cursorEffectOverlay.transitionCount,
            transitionsBeforeSwitch,
            "Switching tabs without moving a pane's cursor must not trigger cursor trail transitions"
        )
        XCTAssertFalse(window.cursorEffectOverlay.isAnimating)

        // Unsolicited Focus-In / TUI redraw cursor jump right after switching tabs must re-anchor silently.
        let focusInJump = Array("\u{1b}[12;24H".utf8)
        tc_terminal_write(pane2.engine, focusInJump, focusInJump.count)
        activeView2.display()
        XCTAssertEqual(
            window.cursorEffectOverlay.transitionCount,
            transitionsBeforeSwitch,
            "Immediate post-tab-switch TUI redraw jumping into the input box must not shoot a trail"
        )
        XCTAssertFalse(window.cursorEffectOverlay.isAnimating)

        // Once the user starts typing in tab 2, real cursor movement immediately produces trails again.
        window.cursorEffectOverlay.noteUserInput(paneID: pane2.id)
        let moveTab2 = Array("\u{1b}[4;15H".utf8)
        tc_terminal_write(pane2.engine, moveTab2, moveTab2.count)
        activeView2.display()
        XCTAssertEqual(
            window.cursorEffectOverlay.transitionCount,
            transitionsBeforeSwitch + 1,
            "Real cursor movement after switching tabs must still trigger trail"
        )
    }

    func testCursorEffectOverlayThrottlesRapidPTYBurstsAndCompilesAsync() throws {
        _ = NSApplication.shared; NSApp.setActivationPolicy(.prohibited)
        let frame = NSRect(x: 0, y: 0, width: 320, height: 180)
        let root = NSView(frame: frame)
        let terminalStub = NSView(frame: frame)
        let overlay = CursorEffectOverlayView(frame: frame)
        root.addSubview(terminalStub)
        root.addSubview(overlay)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = root
        defer {
            overlay.enabled = false
            window.close()
        }

        overlay.enabled = true
        let paneID = UUID()
        overlay.observeCursor(
            paneID: paneID,
            terminalView: terminalStub,
            cursorRectInTerminal: NSRect(x: 10, y: 40, width: 10, height: 20),
            colorRGB: 0x4db3ff,
            gridColumn: 0,
            gridRow: 0
        )

        // Rapid burst exceeding burstSuppressionThreshold must suppress animation instead of burning GPU.
        for step in 1...15 {
            overlay.observeCursor(
                paneID: paneID,
                terminalView: terminalStub,
                cursorRectInTerminal: NSRect(x: 10 + (step % 8) * 20, y: 40, width: 10, height: 20),
                colorRGB: 0x4db3ff,
                gridColumn: step % 8,
                gridRow: step / 8
            )
        }
        XCTAssertGreaterThan(overlay.burstSuppressedCount, 0, "Rapid PTY cursor floods must trigger burst suppression")
        XCTAssertFalse(overlay.isAnimating, "Suppressed PTY burst must stop display-link animation")

        // Non-blocking async pipeline lookup compiles cleanly off MainActor and invokes onReady.
        if MTLCreateSystemDefaultDevice() != nil {
            let ready = expectation(description: "Async cursor shader pipeline ready")
            if CursorEffectPipelineCache.shared.pipelineIfReady(for: .comet, pixelFormat: .bgra8Unorm, onReady: {
                ready.fulfill()
            }) != nil {
                ready.fulfill()
            }
            wait(for: [ready], timeout: 5)
            XCTAssertNotNil(CursorEffectPipelineCache.shared.pipelineIfReady(for: .comet, pixelFormat: .bgra8Unorm))
        }
    }

    func testCursorEffectOverlayUsesTightSublayerBoundsAndMatchesFullFramePixels() throws {
        guard MTLCreateSystemDefaultDevice() != nil else {
            throw XCTSkip("No Metal device available")
        }
        _ = NSApplication.shared; NSApp.setActivationPolicy(.prohibited)

        // 1. Sub-viewport rendering with viewportOrigin must match the exact crop of a full-frame render for all 9 shaders.
        let cache = CursorEffectPipelineCache.shared
        XCTAssertTrue(cache.commandQueue === TerminalMetalPipelineCache.shared.commandQueue,
                      "CursorEffectPipelineCache.shared must share TerminalMetalPipelineCache's MTLCommandQueue")
        let fullW = 640, fullH = 360
        for choice in CursorShaderChoice.allCases {
            let uniforms = CursorEffectUniforms(
                resolution: SIMD4<Float>(Float(fullW), Float(fullH), 1, 0),
                timing: SIMD4<Float>(0.08, 1.0 / 60.0, 60.0, 5.0),
                currentCursor: SIMD4<Float>(380, 200, 14, 28),
                previousCursor: SIMD4<Float>(280, 200, 14, 28),
                currentCursorColor: SIMD4<Float>(0.3, 0.7, 1.0, 1.0),
                previousCursorColor: SIMD4<Float>(0.3, 0.7, 1.0, 1.0),
                cursorTiming: SIMD4<Float>(0.0, 0.0, 1.0, Float(choice.duration)),
                mouse: .zero,
                date: .zero
            )
            let scissor = CursorEffectPipelineCache.scissorRect(
                for: choice,
                currentCursor: uniforms.currentCursor,
                previousCursor: uniforms.previousCursor,
                drawableWidth: fullW,
                drawableHeight: fullH
            )
            let fullBytes = try cache.renderOffscreen(choice: choice, width: fullW, height: fullH, uniforms: uniforms, useScissor: true)
            let subBytes = try cache.renderOffscreen(choice: choice, width: fullW, height: fullH, uniforms: uniforms, useScissor: true, viewportRect: scissor)
            var maxDiff = 0
            for y in 0..<scissor.height {
                for x in 0..<scissor.width {
                    let subOffset = (y * scissor.width + x) * 4
                    let fullOffset = ((scissor.y + y) * fullW + (scissor.x + x)) * 4
                    for c in 0..<4 {
                        maxDiff = max(maxDiff, abs(Int(subBytes[subOffset + c]) - Int(fullBytes[fullOffset + c])))
                    }
                }
            }
            XCTAssertLessThanOrEqual(maxDiff, 1, "Tight sub-viewport render for \(choice.rawValue) diverged from full-frame crop by \(maxDiff)")
        }

        // 2. Live CursorEffectOverlayView on a large Retina window must size its CAMetalLayer tightly around the trail,
        //    never allocating a full-window swapchain.
        let frame = NSRect(x: 0, y: 0, width: 1600, height: 1000)
        let root = NSView(frame: frame)
        let terminalStub = NSView(frame: frame)
        let overlay = CursorEffectOverlayView(frame: frame)
        root.addSubview(terminalStub)
        root.addSubview(overlay)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = root
        defer {
            overlay.enabled = false
            window.close()
        }

        overlay.shaderChoice = .comet
        overlay.enabled = true
        // Idle enabled overlay keeps a minimal 2x2 sublayer rather than a full-window swapchain.
        XCTAssertLessThanOrEqual(overlay.currentDrawableSize.width, 4)
        XCTAssertLessThanOrEqual(overlay.currentDrawableSize.height, 4)

        let paneID = UUID()
        overlay.observeCursor(paneID: paneID, terminalView: terminalStub, cursorRectInTerminal: NSRect(x: 200, y: 300, width: 10, height: 20), colorRGB: 0x4db3ff, gridColumn: 20, gridRow: 10)
        overlay.observeCursor(paneID: paneID, terminalView: terminalStub, cursorRectInTerminal: NSRect(x: 240, y: 300, width: 10, height: 20), colorRGB: 0x4db3ff, gridColumn: 24, gridRow: 10)
        let scale = max(1, window.backingScaleFactor)
        let fullPixels = Int((frame.width * scale).rounded()) * Int((frame.height * scale).rounded())
        let drawablePixels = Int(overlay.currentDrawableSize.width * overlay.currentDrawableSize.height)
        XCTAssertGreaterThan(drawablePixels, 100)
        XCTAssertLessThan(drawablePixels, fullPixels / 10,
                          "CursorEffectOverlayView must use a tight sublayer drawable (\(Int(overlay.currentDrawableSize.width))x\(Int(overlay.currentDrawableSize.height))), not full window")
    }

    func testCursorEffectOverlaySublayerAlignsWithCursorInsideFlippedWorkspaceWindow() throws {
        guard MTLCreateSystemDefaultDevice() != nil else {
            throw XCTSkip("No Metal device available")
        }
        _ = NSApplication.shared; NSApp.setActivationPolicy(.prohibited)

        final class FlippedStubView: NSView {
            override var isFlipped: Bool { true }
        }

        // Mirror WorkspaceWindow's exact view hierarchy: FlippedContentView (isFlipped == true)
        // containing a flipped TerminalView and a non-flipped CursorEffectOverlayView.
        let winFrame = NSRect(x: 0, y: 0, width: 1280, height: 800)
        let root = FlippedStubView(frame: winFrame)
        root.wantsLayer = true
        let terminal = FlippedStubView(frame: NSRect(x: 220, y: 44, width: 1060, height: 756))
        let overlay = CursorEffectOverlayView(frame: root.bounds)
        root.addSubview(terminal)
        root.addSubview(overlay)

        let window = NSWindow(contentRect: winFrame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = root
        defer {
            overlay.enabled = false
            window.close()
        }

        overlay.shaderChoice = .comet
        overlay.enabled = true
        window.layoutIfNeeded()

        let rootLayer = try XCTUnwrap(root.layer)
        let overlayLayer = try XCTUnwrap(overlay.layer)
        XCTAssertTrue(rootLayer.isGeometryFlipped)
        XCTAssertFalse(overlay.isFlipped)
        XCTAssertFalse(overlayLayer.contentsAreFlipped(),
                       "Non-flipped overlay inside FlippedContentView must have bottom-up effective layer geometry")

        // 1. Cursor near the BOTTOM of the terminal (e.g. prompt / CJK IME commit jump):
        //    must position the Metal sublayer around the bottom cursor, NOT mirrored to the top of the window.
        let paneID = UUID()
        let bottomPrev = NSRect(x: 80, y: 680, width: 10, height: 20)
        let bottomCur = NSRect(x: 160, y: 680, width: 10, height: 20)
        overlay.observeCursor(paneID: paneID, terminalView: terminal, cursorRectInTerminal: bottomPrev, colorRGB: 0x4db3ff, gridColumn: 8, gridRow: 34)
        overlay.observeCursor(paneID: paneID, terminalView: terminal, cursorRectInTerminal: bottomCur, colorRGB: 0x4db3ff, gridColumn: 16, gridRow: 34)

        let metalLayer = try XCTUnwrap(overlay.activeMetalLayerForTesting)
        XCTAssertFalse(metalLayer.contentsAreFlipped(), "CAMetalLayer texture orientation must stay unflipped")
        let subInRoot = rootLayer.convert(metalLayer.bounds, from: metalLayer)
        let bottomPrevInRoot = root.convert(bottomPrev, from: terminal)
        let bottomCurInRoot = root.convert(bottomCur, from: terminal)
        XCTAssertTrue(subInRoot.contains(bottomPrevInRoot),
                      "Metal sublayer \(subInRoot) must contain previous bottom cursor \(bottomPrevInRoot) in flipped root")
        XCTAssertTrue(subInRoot.contains(bottomCurInRoot),
                      "Metal sublayer \(subInRoot) must contain current bottom cursor \(bottomCurInRoot) in flipped root")
        XCTAssertGreaterThan(subInRoot.midY, 650, "Bottom cursor trail must stay at bottom of window, not mirrored to top")

        // 2. Cursor near the TOP of the terminal must likewise stay near the top.
        let topPrev = NSRect(x: 80, y: 20, width: 10, height: 20)
        let topCur = NSRect(x: 140, y: 20, width: 10, height: 20)
        overlay.observeCursor(paneID: paneID, terminalView: terminal, cursorRectInTerminal: topPrev, colorRGB: 0x4db3ff, gridColumn: 8, gridRow: 1)
        overlay.observeCursor(paneID: paneID, terminalView: terminal, cursorRectInTerminal: topCur, colorRGB: 0x4db3ff, gridColumn: 14, gridRow: 1)

        let topSubInRoot = rootLayer.convert(metalLayer.bounds, from: metalLayer)
        let topCurInRoot = root.convert(topCur, from: terminal)
        XCTAssertTrue(topSubInRoot.contains(topCurInRoot),
                      "Metal sublayer \(topSubInRoot) must contain current top cursor \(topCurInRoot) in flipped root")
        XCTAssertLessThan(topSubInRoot.midY, 200)
    }

    func testCursorEffectOverlaySuppressesTabSwitchFocusInAndResizeJumpsWhilePreservingSplitTrails() throws {
        _ = NSApplication.shared; NSApp.setActivationPolicy(.prohibited)
        let savedResetWindow = CursorEffectOverlayView.contextResetSuppressionInterval
        CursorEffectOverlayView.contextResetSuppressionInterval = 0.25
        defer { CursorEffectOverlayView.contextResetSuppressionInterval = savedResetWindow }

        let frame = NSRect(x: 0, y: 0, width: 640, height: 400)
        let root = NSView(frame: frame)
        let leftPane = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 400))
        let rightPane = NSView(frame: NSRect(x: 320, y: 0, width: 320, height: 400))
        let zeroPane = NSView(frame: .zero)
        let overlay = CursorEffectOverlayView(frame: frame)
        root.addSubview(leftPane)
        root.addSubview(rightPane)
        root.addSubview(zeroPane)
        root.addSubview(overlay)

        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = root
        defer {
            overlay.enabled = false
            window.close()
        }

        overlay.enabled = true
        let paneA = UUID()
        let paneB = UUID()

        // 1. Unlaid-out zero-frame terminal view must never seed a bogus corner anchor.
        overlay.observeCursor(paneID: paneA, terminalView: zeroPane, cursorRectInTerminal: NSRect(x: 0, y: 0, width: 10, height: 20), colorRGB: 0x4db3ff, gridColumn: 0, gridRow: 0)
        overlay.observeCursor(paneID: paneA, terminalView: leftPane, cursorRectInTerminal: NSRect(x: 80, y: 40, width: 10, height: 20), colorRGB: 0x4db3ff, gridColumn: 8, gridRow: 18)
        XCTAssertEqual(overlay.transitionCount, 0, "Zero-frame stub must not seed an anchor that trails to the real layout")

        // 2. resetContext() even from a freshly anchored state suppresses unsolicited TUI jumps
        //    (e.g. parked status bar -> input box) during the settle window.
        overlay.resetContext()
        overlay.observeCursor(paneID: paneB, terminalView: rightPane, cursorRectInTerminal: NSRect(x: 10, y: 360, width: 10, height: 20), colorRGB: 0x4db3ff, gridColumn: 1, gridRow: 1)
        overlay.observeCursor(paneID: paneB, terminalView: rightPane, cursorRectInTerminal: NSRect(x: 90, y: 30, width: 10, height: 20), colorRGB: 0x4db3ff, gridColumn: 9, gridRow: 19)
        XCTAssertEqual(overlay.transitionCount, 0, "Post-tab-switch unsolicited TUI jump into input box must be suppressed")
        XCTAssertFalse(overlay.isAnimating)

        // 3. Real user input lifts suppression immediately once anchored at the input box.
        overlay.noteUserInput(paneID: paneB)
        overlay.observeCursor(paneID: paneB, terminalView: rightPane, cursorRectInTerminal: NSRect(x: 100, y: 30, width: 10, height: 20), colorRGB: 0x4db3ff, gridColumn: 10, gridRow: 19)
        XCTAssertEqual(overlay.transitionCount, 1, "First keystroke after tab switch must immediately produce a trail")

        // 4. Within-pane Focus-In / resize suppression silences same-pane jumps (paneA -> paneA)
        //    while preserving intentional cross-pane sibling split trails (paneB -> paneA).
        overlay.suppressTransitions(for: paneA, duration: 0.35)
        overlay.observeCursor(paneID: paneA, terminalView: leftPane, cursorRectInTerminal: NSRect(x: 20, y: 340, width: 10, height: 20), colorRGB: 0x4db3ff, gridColumn: 2, gridRow: 2)
        XCTAssertEqual(overlay.transitionCount, 2, "Cross-pane sibling split jump must still trail even if target sent Focus-In")

        // Subsequent same-pane Focus-In redraw inside paneA (parked -> input box) is suppressed.
        overlay.observeCursor(paneID: paneA, terminalView: leftPane, cursorRectInTerminal: NSRect(x: 80, y: 40, width: 10, height: 20), colorRGB: 0x4db3ff, gridColumn: 8, gridRow: 18)
        XCTAssertEqual(overlay.transitionCount, 2, "Same-pane Focus-In / SIGWINCH redraw jump must re-anchor silently")

        // 5. After contextResetSuppressionInterval elapses naturally, trails resume without needing input.
        CursorEffectOverlayView.contextResetSuppressionInterval = 0.02
        overlay.resetContext()
        overlay.observeCursor(paneID: paneB, terminalView: rightPane, cursorRectInTerminal: NSRect(x: 90, y: 30, width: 10, height: 20), colorRGB: 0x4db3ff, gridColumn: 9, gridRow: 19)
        RunLoop.main.run(until: Date().addingTimeInterval(0.04))
        overlay.observeCursor(paneID: paneB, terminalView: rightPane, cursorRectInTerminal: NSRect(x: 140, y: 30, width: 10, height: 20), colorRGB: 0x4db3ff, gridColumn: 14, gridRow: 19)
        XCTAssertEqual(overlay.transitionCount, 3, "Trails must resume automatically once the post-switch settle window expires")
    }

    func testCursorShadersWorkWithoutDeveloperModeSyncAcrossModelsAndMigrateLegacyDeveloperPrefs() throws {
        _ = NSApplication.shared; NSApp.setActivationPolicy(.prohibited)

        // 1. Standalone cursor shader preferences work without Developer Mode, synchronize across models,
        //    and reject writes from closed models.
        let suite = TestDefaults.name("fugue-cursor-shader-prefs-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removeTestSuite(named: suite) }

        let window = KeyWorkspaceWindow(directory: "/tmp", defaults: defaults, startShell: false)
        let peer = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { window.close(); peer.closeAll() }

        XCTAssertFalse(window.model.developer.enabled)
        XCTAssertFalse(window.model.cursorShadersEnabled)
        XCTAssertFalse(window.cursorEffectOverlay.enabled)

        window.model.cursorShadersEnabled = true
        window.model.cursorShader = .blaze
        XCTAssertTrue(window.cursorEffectOverlay.enabled, "Cursor shaders must activate without Developer Mode")
        XCTAssertEqual(window.cursorEffectOverlay.shaderChoice, .blaze)

        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertTrue(peer.cursorShadersEnabled)
        XCTAssertEqual(peer.cursorShader, .blaze)

        peer.closeAll()
        peer.cursorShadersEnabled = false
        peer.cursorShader = .warp
        XCTAssertTrue(defaults.bool(forKey: "cursorShadersEnabled"), "Closed model must not overwrite persisted cursorShadersEnabled")
        XCTAssertEqual(defaults.string(forKey: "cursorShader"), CursorShaderChoice.blaze.rawValue)

        // 2. Legacy migration: active Developer › Experimental cursor shaders migrate once and survive disabling Developer Mode.
        let legacySuite = TestDefaults.name("fugue-cursor-shader-legacy-" + UUID().uuidString)
        let legacyDefaults = try XCTUnwrap(TestDefaults.suite(legacySuite))
        defer { legacyDefaults.removeTestSuite(named: legacySuite) }
        let legacyBlob = try JSONEncoder().encode(DeveloperPreferences(enabled: true, cursorShadersEnabled: true, cursorShader: .rainbow))
        legacyDefaults.set(legacyBlob, forKey: "developer")

        let migratedWindow = KeyWorkspaceWindow(directory: "/tmp", defaults: legacyDefaults, startShell: false)
        defer { migratedWindow.close() }
        XCTAssertTrue(migratedWindow.model.cursorShadersEnabled)
        XCTAssertEqual(migratedWindow.model.cursorShader, .rainbow)
        XCTAssertTrue(migratedWindow.cursorEffectOverlay.enabled)

        migratedWindow.model.developer.enabled = false
        XCTAssertTrue(migratedWindow.model.cursorShadersEnabled)
        XCTAssertTrue(migratedWindow.cursorEffectOverlay.enabled, "Disabling Developer Mode must not turn off migrated cursor shaders")

        // Relaunch after turning off Developer Mode still preserves migrated cursor shaders.
        let relaunched = WorkspaceModel(cwd: "/tmp", defaults: legacyDefaults, startShell: false)
        defer { relaunched.closeAll() }
        XCTAssertFalse(relaunched.developer.enabled)
        XCTAssertTrue(relaunched.cursorShadersEnabled)
        XCTAssertEqual(relaunched.cursorShader, .rainbow)

        // 3. Inactive legacy Developer › Experimental cursor shaders (developer.enabled == false) must not activate on upgrade.
        let inactiveSuite = TestDefaults.name("fugue-cursor-shader-legacy-off-" + UUID().uuidString)
        let inactiveDefaults = try XCTUnwrap(TestDefaults.suite(inactiveSuite))
        defer { inactiveDefaults.removeTestSuite(named: inactiveSuite) }
        let inactiveBlob = try JSONEncoder().encode(DeveloperPreferences(enabled: false, cursorShadersEnabled: true, cursorShader: .blaze))
        inactiveDefaults.set(inactiveBlob, forKey: "developer")
        let inactiveModel = WorkspaceModel(cwd: "/tmp", defaults: inactiveDefaults, startShell: false)
        defer { inactiveModel.closeAll() }
        XCTAssertFalse(inactiveModel.cursorShadersEnabled)
    }
}
