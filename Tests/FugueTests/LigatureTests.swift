import AppKit
import CoreText
import CTerminal
import XCTest
@testable import Fugue

final class LigatureTests: XCTestCase {
    override func setUp() { super.setUp(); _ = NSApplication.shared; _ = NSApp.setActivationPolicy(.prohibited) }
    private func codeFont() throws -> NSFont {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let file = root.appendingPathComponent(".cache/ghostty/pkg/freetype/res/FiraCode-Regular.ttf")
        guard FileManager.default.fileExists(atPath: file.path) else { throw XCTSkip("Pinned Ghostty Fira Code test font absent") }
        var error: Unmanaged<CFError>?
        _ = CTFontManagerRegisterFontsForURL(file as CFURL, .process, &error)
        return try XCTUnwrap(NSFont(name: "FiraCode-Regular", size: 18))
    }
    private func cell(_ text: String, _ column: Int, row: Int = 0) -> RenderCell {
        RenderCell(column: column, row: row, width: 1, text: text, foreground: .black, backgroundRGB: 0xffffff,
            bold: false, italic: false, underline: false, strike: false, selected: false, searchMatch: false, searchActive: false)
    }
    func testSelectionBackgroundSourcesKeepContextualGlyphsInsideTheirPaintRegion() {
        var first = cell("f", 0), second = cell("i", 1)
        first.selected = true; second.selected = true
        first.selectionBackgroundRGB = 0xffcaca; second.selectionBackgroundRGB = 0xcacaff
        XCTAssertEqual(TerminalTextRuns.groups([first, second], cursor: TCCursor()).map(\.count), [1, 1])
        second.selectionBackgroundRGB = first.selectionBackgroundRGB
        XCTAssertEqual(TerminalTextRuns.groups([first, second], cursor: TCCursor()).map(\.count), [2])
        second.selectionBackgroundUsesMaterial = true
        XCTAssertEqual(TerminalTextRuns.groups([first, second], cursor: TCCursor()).map(\.count), [1, 1])
    }
    func testCodeFontProducesDifferentActualContextualGlyphsWhenDisabled() throws {
        let font = try codeFont(), shaper = TerminalGlyphShaper(), text = "fi != -> ==="
        let on = try XCTUnwrap(shaper.shape(text, font: font, ligatures: true))
        let disabled = TerminalFontFallbacks.features(on: font, ligatures: false)
        let off = try XCTUnwrap(shaper.shape(text, font: disabled, ligatures: false))
        XCTAssertNotEqual(on.glyphs, off.glyphs, "A ligature toggle must change actual shaped glyphs, not just preferences")
        XCTAssertTrue(on.clusters.allSatisfy { $0.start >= 0 && $0.end <= text.utf16.count && $0.start < $0.end })
    }
    func testRunBoundariesKeepCursorSelectionSearchStyleAndRowsIndependent() {
        var cursor = TCCursor(); cursor.visible = false
        let plain = [cell("-", 0), cell(">", 1), cell("=", 2)]
        XCTAssertEqual(TerminalTextRuns.groups(plain, cursor: cursor).map(\.count), [3])
        for kind in 0..<7 {
            var cells = plain
            switch kind {
            case 0: cells[1].selected = true
            case 1: cells[1].searchActive = true
            case 2: cells[1].bold = true
            case 3: cells[1].foreground = .red
            case 4: cells[1].backgroundRGB = 0
            case 5: cells[1].row = 1
            default: cells[1].fillsMaterialBackground = true
            }
            XCTAssertEqual(TerminalTextRuns.groups(cells, cursor: cursor).count, 3)
        }
        cursor.visible = true; cursor.column = 1; cursor.row = 0
        XCTAssertEqual(TerminalTextRuns.groups(plain, cursor: cursor).map(\.count), [1, 1, 1])
        cursor.visible = false
        XCTAssertEqual(TerminalTextRuns.groups([cell("A", 0), cell("\u{e0b0}", 1), cell("B", 2)], cursor: cursor).map(\.count), [1, 1, 1])
        var wide = cell("中", 0); wide.width = 2
        XCTAssertEqual(TerminalTextRuns.groups([wide, cell("A", 2)], cursor: cursor).map(\.count), [2])
    }
    func testClassicMatchingBackgroundSourceDoesNotBreakVisibleLigatures() throws {
        let font=try codeFont(),pane=try TerminalPane(cwd:"/tmp",shell:"/bin/sh");pane.close()
        let view=TerminalView(pane:pane)
        let window=NSWindow(contentRect:NSRect(x:0,y:0,width:400,height:100),styleMask:[.borderless],backing:.buffered,defer:false)
        window.isReleasedWhenClosed=false;window.contentView=view
        defer{window.close()}
        var typography=TerminalTypography.standard;typography.postScriptName=font.fontName;view.typography=typography;view.fontSize=18
        view.selectedTheme=try XCTUnwrap(WorkspaceThemes.theme("lavender-postcard"))
        func draw(_ text:String)throws->Data{
            let bytes=Array(("\u{1b}[0m\u{1b}[?25l\u{1b}[2J\u{1b}[H"+text+"\u{1b}[0m").utf8);tc_terminal_write(pane.engine,bytes,bytes.count)
            view.needsDisplay=true;let image=try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in:view.bounds));view.cacheDisplay(in:view.bounds,to:image)
            return Data(bytes:try XCTUnwrap(image.bitmapData),count:image.bytesPerRow*image.pixelsHigh)
        }
        let baseline=try draw("->")
        let sameColor=try draw("-\u{1b}[48;2;247;244;251m>")
        XCTAssertTrue(baseline==sameColor,"Classic has an opaque default background, so matching explicit RGB must preserve contextual glyphs")
    }
    func testPlainMonospaceRenderingRetainsCellPositionsWhenShapingIsEnabled() throws {
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh"); pane.close()
        let view = TerminalView(pane: pane)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 110), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = view
        defer { window.close() }
        view.fontSize = 18; view.dark = false
        let bytes = Array("\u{1b}[?25l\u{1b}[2J\u{1b}[HABCDEFG 012345\r\nxyz !@#$%".utf8); tc_terminal_write(pane.engine, bytes, bytes.count)
        func capture(_ enabled: Bool) throws -> NSBitmapImageRep {
            var value = TerminalTypography.standard; value.ligatures = enabled; view.typography = value
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds)); view.cacheDisplay(in: view.bounds, to: bitmap); return bitmap
        }
        let off = try capture(false), on = try capture(true)
        var sum: CGFloat = 0
        for y in 0..<off.pixelsHigh { for x in 0..<off.pixelsWide {
            let a = off.colorAt(x: x, y: y)!, b = on.colorAt(x: x, y: y)!
            sum += abs(a.redComponent-b.redComponent) + abs(a.greenComponent-b.greenComponent) + abs(a.blueComponent-b.blueComponent)
        } }
        XCTAssertLessThan(sum / CGFloat(off.pixelsWide * off.pixelsHigh * 3), 0.005, "Shaping must not move ordinary glyphs away from their original cells")
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".cache/ligature-rendering-check")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try XCTUnwrap(off.representation(using: .png, properties: [:])).write(to: root.appendingPathComponent("menlo-off.png"))
        try XCTUnwrap(on.representation(using: .png, properties: [:])).write(to: root.appendingPathComponent("menlo-on.png"))
    }
    func testShapingCacheAndOldV1DefaultRemainBoundedAndCompatible() throws {
        let font = try codeFont(), shaper = TerminalGlyphShaper()
        for index in 0..<300 {
            XCTAssertNotNil(shaper.shape("value\(index) -> ===", font: font, ligatures: true))
            XCTAssertLessThanOrEqual(shaper.cachedCount, TerminalGlyphShaper.capacity)
        }
        var old = TerminalTypography.standard.jsonObject; old.removeValue(forKey: "ligatures"); old.removeValue(forKey: "fallbackPostScriptNames")
        let decoded = try JSONDecoder().decode(TerminalTypography.self, from: JSONSerialization.data(withJSONObject: old))
        XCTAssertTrue(decoded.ligatures); XCTAssertEqual(decoded.fallbackPostScriptNames, [])
    }
    func testShapingCacheUsesLRUAndAvoidsThrashingOnDenseScreens() throws {
        let font = try codeFont()
        XCTAssertGreaterThanOrEqual(TerminalGlyphShaper.capacity, 1024)
        XCTAssertLessThanOrEqual(
            MemoryLayout<TerminalGlyphShaper.Cluster>.stride,
            48,
            "Packed Cluster struct must stay compact (<= 48 B) to keep shaper LRU memory low"
        )

        let denseShaper = TerminalGlyphShaper()
        let tokenCount = 700
        for index in 0..<tokenCount {
            XCTAssertNotNil(denseShaper.shape("token_\(index) -> !=", font: font, ligatures: true))
        }
        XCTAssertEqual(denseShaper.cachedCount, tokenCount)
        XCTAssertEqual(denseShaper.cacheMisses, tokenCount)
        XCTAssertEqual(denseShaper.cacheHits, 0)

        for index in 0..<tokenCount {
            XCTAssertNotNil(denseShaper.shape("token_\(index) -> !=", font: font, ligatures: true))
        }
        XCTAssertEqual(denseShaper.cacheMisses, tokenCount, "Dense screens (>512 tokens) must hit cache on subsequent frames")
        XCTAssertEqual(denseShaper.cacheHits, tokenCount)

        // Verify LRU promotion preserves hot tokens when capacity is exceeded.
        let small = TerminalGlyphShaper(capacity: 3)
        let shapeA = try XCTUnwrap(small.shape("alpha ->", font: font, ligatures: true))
        _ = try XCTUnwrap(small.shape("beta !=", font: font, ligatures: true))
        _ = try XCTUnwrap(small.shape("gamma ===", font: font, ligatures: true))
        XCTAssertEqual(small.cacheMisses, 3)

        // Access "alpha ->" so "beta !=" becomes the least-recently-used entry.
        let hitA = try XCTUnwrap(small.shape("alpha ->", font: font, ligatures: true))
        XCTAssertEqual(hitA.glyphs, shapeA.glyphs)
        XCTAssertEqual(small.cacheHits, 1)

        _ = try XCTUnwrap(small.shape("delta >=", font: font, ligatures: true))
        XCTAssertEqual(small.cachedCount, 3)
        XCTAssertEqual(small.cacheMisses, 4)

        // "alpha ->" must still be cached (LRU kept it), while "beta !=" was evicted.
        _ = try XCTUnwrap(small.shape("alpha ->", font: font, ligatures: true))
        XCTAssertEqual(small.cacheHits, 2)
        XCTAssertEqual(small.cacheMisses, 4)

        _ = try XCTUnwrap(small.shape("beta !=", font: font, ligatures: true))
        XCTAssertEqual(small.cacheMisses, 5)
    }
    func testActualTerminalPaintChangesForCodeLigaturesWithoutMovingTheGrid() throws {
        let font = try codeFont()
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh"); pane.close()
        let view = TerminalView(pane: pane)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 140), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = view
        defer { window.close() }
        view.fontSize = 18; view.dark = false
        let bytes = Array("\u{1b}[?25l\u{1b}[2J\u{1b}[H!= -> === <= >=\r\nX   X   X   X".utf8)
        tc_terminal_write(pane.engine, bytes, bytes.count)
        let original = pane.capture()
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".cache/ligature-rendering-check")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var images: [NSBitmapImageRep] = [], cells: [NSRect] = []
        for enabled in [false, true] {
            var value = TerminalTypography.standard; value.postScriptName = font.fontName; value.ligatures = enabled
            view.typography = value
            let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds)); view.cacheDisplay(in: view.bounds, to: image)
            images.append(image); cells.append(view.cellRect(12, 1))
            #if DEBUG
            XCTAssertEqual(view.debugShapedRuns > 0, enabled)
            #endif
            try XCTUnwrap(image.representation(using: .png, properties: [:])).write(to: root.appendingPathComponent(enabled ? "fira-on.png" : "fira-off.png"))
        }
        XCTAssertEqual(cells[0], cells[1]); XCTAssertEqual(pane.capture(), original)
        var changed = 0
        for y in 0..<images[0].pixelsHigh { for x in 0..<images[0].pixelsWide {
            let a = images[0].colorAt(x: x, y: y)!, b = images[1].colorAt(x: x, y: y)!
            if abs(a.redComponent-b.redComponent) > 0.1 { changed += 1 }
        } }
        XCTAssertGreaterThan(changed, 50, "The actual renderer must draw connected forms")
        XCTAssertFalse(window.isVisible); XCTAssertFalse(NSApp.isActive)
    }

    func testLigaturesOffRetainsRunBatchingAndUsesASCIIFastPath() throws {
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh"); pane.close()
        let view = TerminalView(pane: pane)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 180), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = view
        defer { window.close() }
        var typography = TerminalTypography.standard
        typography.ligatures = false
        view.typography = typography
        view.fontSize = 14

        let line = "const value = alpha != beta && foo -> bar === baz;"
        let bytes = Array(("\u{1b}[?25l\u{1b}[2J\u{1b}[H" + line + "\r\n你好世界测试").utf8)
        tc_terminal_write(pane.engine, bytes, bytes.count)
        let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)

        #if DEBUG
        XCTAssertGreaterThan(view.debugBatchedRuns, 0, "Ligatures-OFF must batch multi-cell runs instead of splitting every character")
        XCTAssertGreaterThan(view.debugASCIIFastPathRuns, 0, "Ligatures-OFF printable ASCII runs must hit the ASCII LUT fast path")
        XCTAssertEqual(view.debugShapedRuns, 0, "Ligatures-OFF must not trigger ligature shaping")
        #endif
    }
}
