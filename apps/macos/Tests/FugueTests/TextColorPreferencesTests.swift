import AppKit
import CTerminal
import XCTest
@testable import Fugue
import FugueTestDefaults

final class TextColorPreferencesTests: XCTestCase {
    struct Reference: Decodable {
        struct Sample: Decodable {
            struct Record: Decodable { let index: Int; let input: UInt32; let style: String; let foreground: [UInt32] }
            let name: String, records: [Record], palette: [String: [UInt32]]
        }
        let samples: [Sample], selectedBackgroundSRGB, selectedBackgroundP3: [UInt32]
        let tolerance8Bit: Int
    }
    private func rgb(_ v: [UInt32]) -> UInt32 { v[0] << 16 | v[1] << 8 | v[2] }
    override func setUp() { super.setUp(); _ = NSApplication.shared; NSApp.setActivationPolicy(.prohibited) }
    func testAllCapturedSourceForegroundRecordsMatchBothSpacesAndProcessingOrders() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "reference-text-colors-1696", withExtension: "json", subdirectory: "Fixtures"))
        let reference = try JSONDecoder().decode(Reference.self, from: Data(contentsOf: url)), theme = try XCTUnwrap(WorkspaceThemes.theme("lavender-postcard"))
        let mapper = TerminalThemePaletteMapper(), contrast = TerminalColorContrast()
        XCTAssertEqual(reference.samples.count, 32)
        for sample in reference.samples {
            let wide = sample.name.contains("p3-true"), forced = sample.name.contains("force-true"), improved = forced || sample.name.contains("contrast-true")
            let space: TerminalRenderColorSpace = wide ? .displayP3 : .sRGB, palette = TerminalRenderTheme(theme: theme, dark: false, wide: wide)
            mapper.configure(palette.ansi(space: space), space: space)
            let configured = wide ? palette.widePalette : palette.srgbPalette
            XCTAssertEqual(configured, try (0..<256).map { rgb(try XCTUnwrap(sample.palette["palette-" + String($0)])) }, "\(sample.name) raw palette replies")
            let defaultBackground = rgb(try XCTUnwrap(sample.palette["11"]))
            for record in sample.records {
                var foreground = record.input, background = defaultBackground
                if record.style == "inverse" { swap(&foreground, &background) }
                if sample.name.hasSuffix("_selected") { background = rgb(wide ? reference.selectedBackgroundP3 : reference.selectedBackgroundSRGB) }
                if forced { foreground = mapper.nearest(foreground) }
                let resolved = contrast.foreground(foreground, over: background, faint: record.style == "faint", improveContrast: improved, space: space)
                let display = space.sRGBBytes(resolved)
                for (component, shift) in [UInt32(16),8,0].enumerated() {
                    XCTAssertLessThanOrEqual(abs(Int((display >> shift) & 255) - Int(record.foreground[component])), reference.tolerance8Bit, "\(sample.name) \(record.index) \(record.style)")
                }
            }
        }
    }
    func testPaletteSourcesStayDistinctFromMatchingExplicitRgbAndLeaveRawDataIntact() throws {
        let theme = try XCTUnwrap(WorkspaceThemes.theme("lavender-postcard")), representation = TerminalRenderTheme(theme: theme, dark: false, wide: true)
        XCTAssertEqual(TerminalDisplayP3Catalog.entries.count, WorkspaceThemes.all.count)
        XCTAssertTrue(TerminalDisplayP3Catalog.entries.values.allSatisfy(\.valid))
        let pane = try TerminalPane(cwd: "/tmp", shell: "/usr/bin/true"), view = TerminalView(pane: pane); defer { pane.close() }
        view.frame = NSRect(x: 0, y: 0, width: 500, height: 200)
        let end = Date().addingTimeInterval(3)
        while pane.exited == nil, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        let text = Array("\u{1b}[?25l\u{1b}[2J\u{1b}[H\u{1b}[31mA\u{1b}[38;2;192;78;86mB\u{1b}[0mC".utf8); tc_terminal_write(pane.engine, text, text.count)
        final class Capture { var values: [(Int16, UInt32)] = [] }
        func capture() -> [(Int16, UInt32)] {
            let data = Capture(); var cursor = TCCursor()
            tc_terminal_render(pane.engine, Unmanaged.passUnretained(data).toOpaque(), { pointer, cell in
                guard let pointer, let c = cell?.pointee, c.row == 0, c.column < 3 else { return }
                Unmanaged<Capture>.fromOpaque(pointer).takeUnretainedValue().values.append((c.foreground_source,c.foreground))
            }, &cursor)
            return data.values
        }
        let before = capture(); XCTAssertEqual(before.map(\.0), [1,-2,-1])
        XCTAssertEqual(before[0].1, before[1].1)
        view.colorPreferences.forceThemePalette = true
        let forced = capture(); XCTAssertEqual(forced.map(\.1), before.map(\.1), "Text remapping must not mutate VT colors")
        view.colorPreferences.useDisplayP3 = true
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds)); view.cacheDisplay(in: view.bounds, to: bitmap)
        let after = capture(); XCTAssertEqual(after.map(\.0), before.map(\.0))
        XCTAssertEqual(after[0].1, representation.widePalette[1])
        XCTAssertEqual(after[1].1, before[1].1, "Explicit program RGB retains its value while theme defaults change space")
        XCTAssertNotEqual(after[0].1, after[1].1)
        XCTAssertEqual(after[2].1, representation.role("foreground", fallback: theme.colors["foreground"]!, space: .displayP3))
        let override = Array("\u{1b}]4;1;#123456\u{7}\u{1b}[H\u{1b}[31mA".utf8)
        tc_terminal_write(pane.engine, override, override.count)
        view.colorPreferences.useDisplayP3 = false
        XCTAssertEqual(capture()[0].1, 0x123456, "Changing defaults must preserve the program's OSC override")
        let original = theme.ansi[1]
        let same = Array(String(format: "\u{1b}]4;1;#%06X\u{7}", original).utf8)
        tc_terminal_write(pane.engine, same, same.count)
        view.colorPreferences.useDisplayP3 = true
        XCTAssertEqual(capture()[0].1, original, "A same-value OSC override is still a program value, not a theme alias")
    }
    func testManagedNativeP3BitmapsMatchRepresentativeInstalledSourceFrames() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "reference-text-colors-1696", withExtension: "json", subdirectory: "Fixtures"))
        let reference = try JSONDecoder().decode(Reference.self, from: Data(contentsOf: url))
        let pane = try TerminalPane(cwd: "/tmp", shell: "/usr/bin/true"), view = TerminalView(pane: pane)
        view.fontSize = 12
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1264, height: 710), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = view; defer { pane.close(); window.close() }
        let end = Date().addingTimeInterval(3)
        while pane.exited == nil, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        let targets = ["p3-true_force-false_contrast-false_default_plain", "p3-true_force-false_contrast-true_default_plain", "p3-true_force-true_contrast-true_default_plain", "p3-true_force-true_contrast-true_default_selected"]
        for name in targets {
            let sample = try XCTUnwrap(reference.samples.first { $0.name == name })
            let normal = sample.records.filter { $0.style == "normal" }, perLine = 25, stride = 5
            var data = "\u{1b}c\u{1b}]111\u{7}\u{1b}[?25l\u{1b}[2J\u{1b}[H"
            for (style, flags, offset) in [("normal","",0),("faint","2;",stride),("inverse","7;",stride*2)] {
                _ = style
                for record in normal {
                    let color = record.input
                    data += "\u{1b}[\(1 + offset + record.index/perLine);\(1 + record.index%perLine*7)H\u{1b}[\(flags)38;2;\(color>>16);\((color>>8)&255);\(color&255)mMMMMMM\u{1b}[0m"
                }
            }
            data += "\u{1b}[17;20HTEXT_COLOR_REFERENCE"
            let bytes = Array(data.utf8); tc_terminal_write(pane.engine, bytes, bytes.count)
            view.colorPreferences.useDisplayP3 = true; view.colorPreferences.forceThemePalette = name.contains("force-true")
            view.improveTextContrast = name.contains("contrast-true")
            view.selectionPreferences.foreground = .cellForeground
            if name.hasSuffix("_selected") { view.selectAll(nil) }
            // A named sRGB bitmap makes the comparison equivalent to the source
            // ScreenCaptureKit output, including P3 gamut conversion/clipping.
            let width = 2528, height = 1420
            let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width*4, space: try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            let image = NSBitmapImageRep(cgImage: try XCTUnwrap(context.makeImage()))
            image.size = view.bounds.size
            view.cacheDisplay(in: view.bounds, to: image)
            let sx = CGFloat(image.pixelsWide)/view.bounds.width, sy = CGFloat(image.pixelsHigh)/view.bounds.height
            for record in sample.records {
                let offset = record.style == "normal" ? 0 : record.style == "faint" ? stride : stride*2
                let cell = view.cellRect(record.index%perLine*7, offset + record.index/perLine)
                var counts:[UInt32:Int]=[:]
                for y in Int(cell.minY*sy)..<Int(cell.maxY*sy) { for x in Int(cell.minX*sx)..<Int((cell.minX+cell.width*6)*sx) {
                    let color = try XCTUnwrap(image.colorAt(x:x,y:y))
                    let c = [color.redComponent,color.greenComponent,color.blueComponent].map { UInt32((min(1,max(0,$0))*255).rounded()) }
                    counts[rgb(c),default:0]+=1
                } }
                let background=try XCTUnwrap(counts.max{$0.value<$1.value}?.key)
                func distance(_ c:UInt32)->Int{[UInt32(16),8,0].reduce(0){sum,shift in let d=Int((c>>shift)&255)-Int((background>>shift)&255);return sum+d*d}}
                let foreground=try XCTUnwrap(counts.filter{$0.value>=4}.keys.max{distance($0)<distance($1)})
                for (index,shift) in [UInt32(16),8,0].enumerated() { XCTAssertLessThanOrEqual(abs(Int((foreground>>shift)&255)-Int(record.foreground[index])),reference.tolerance8Bit,"\(name) \(record.index) \(record.style)") }
            }
        }
    }
    func testLivePreferencesAndForcedContrastPreserveTheUserChoice() throws {
        let name = TestDefaults.name("fugue-text-colors-" + UUID().uuidString), defaults = try XCTUnwrap(TestDefaults.suite(name)); defer { defaults.removeTestSuite(named: name) }
        let first = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false), second = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { first.closeAll(); second.closeAll() }
        first.improveTextContrast = false; first.terminalColors.forceThemePalette = true; first.terminalColors.useDisplayP3 = true
        RunLoop.main.run(until: Date().addingTimeInterval(0.04))
        XCTAssertTrue(first.effectiveTextContrast); XCTAssertFalse(first.improveTextContrast)
        XCTAssertEqual(second.terminalColors, first.terminalColors)
        XCTAssertEqual(TerminalColorPreferences.load(defaults), first.terminalColors)
        first.terminalColors.forceThemePalette = false; XCTAssertFalse(first.effectiveTextContrast)
        let bytes = defaults.data(forKey: "terminalColors"); first.closeAll(); first.terminalColors.useDisplayP3 = false
        XCTAssertEqual(defaults.data(forKey: "terminalColors"), bytes)
    }
}
