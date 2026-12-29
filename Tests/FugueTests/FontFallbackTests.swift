import AppKit
import CoreText
import XCTest
@testable import Fugue
import FugueTestDefaults

final class FontFallbackTests: XCTestCase {
    override func setUp() { super.setUp(); _ = NSApplication.shared; _ = NSApp.setActivationPolicy(.prohibited) }
    private func runFonts(_ text: String, attributes: [NSAttributedString.Key: Any]) -> [String] {
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
        return (CTLineGetGlyphRuns(line) as! [CTRun]).map { run in
            let values = CTRunGetAttributes(run) as NSDictionary
            return CTFontCopyPostScriptName(values[kCTFontAttributeName] as! CTFont) as String
        }
    }
    func testActualShapingHonorsFallbackOrderAndKeepsSystemEmoji() throws {
        guard NSFont(name: "HiraginoSans-W3", size: 12) != nil, NSFont(name: "PingFangSC-Regular", size: 12) != nil else { throw XCTSkip("Reference CJK fonts unavailable") }
        for order in [["HiraginoSans-W3", "PingFangSC-Regular"], ["PingFangSC-Regular", "HiraginoSans-W3"]] {
            let cache = TerminalTextStyles(font: TerminalTypography.standard.font(size: 12), fontSize: 12, fallbackNames: order)
            let attrs = cache.attributes(text: "A中🙂", bold: false, italic: false, foreground: .black, underline: false, strike: false)
            XCTAssertEqual(runFonts("A中🙂", attributes: attrs), ["Menlo-Regular", order[0], "AppleColorEmoji"])
            let styled = cache.attributes(text: "中", bold: true, italic: false, foreground: .red, underline: true, strike: false)
            let selected = try XCTUnwrap(NSFont(name: order[0], size: 12))
            let expected = NSFontManager.shared.convert(selected, toHaveTrait: .boldFontMask).fontName
            XCTAssertEqual(runFonts("中", attributes: styled), [expected])
            XCTAssertEqual(styled[.underlineStyle] as? Int, 1)
        }
    }
    func testSelectedNerdFaceIsNotReplacedByTheDefaultSymbolFace() throws {
        guard let regular = NSFont(name: "AdwaitaMonoNF", size: 12) else { throw XCTSkip("Nerd font unavailable") }
        let selected = NSFontManager.shared.convert(regular, toHaveTrait: .boldFontMask)
        guard selected.fontName != regular.fontName else { throw XCTSkip("Bold Nerd face unavailable") }
        let cache = TerminalTextStyles(font: selected, fontSize: 12)
        let attrs = cache.attributes(text: "\u{e0b0}", bold: false, italic: false, foreground: .black, underline: false, strike: false)
        XCTAssertEqual(try XCTUnwrap(attrs[.font] as? NSFont).fontName, selected.fontName)
        XCTAssertEqual(runFonts("\u{e0b0}", attributes: attrs), [selected.fontName])
    }
    func testFallbacksDoNotChangeThePrimaryGridAndMarkedFontContainsTheSameCascade() throws {
        var value = TerminalTypography.standard
        let original = TerminalMetrics(fontSize: 12)
        value.fallbackPostScriptNames = ["HiraginoSans-W3", "PingFangSC-Regular"]
        XCTAssertEqual(TerminalMetrics(fontSize: 12, typography: value).cell, original.cell)
        XCTAssertEqual(value.renderingFont(size: 12).fontName, original.font.fontName)
        XCTAssertEqual(runFonts("中", attributes: [.font: value.renderingFont(size: 12)]), ["HiraginoSans-W3"])
    }
    func testOldV1MigrationNormalizationAndClosedModelCannotChangeSharedFonts() throws {
        var old = TerminalTypography.standard.jsonObject; old.removeValue(forKey: "fallbackPostScriptNames")
        let restored = try JSONDecoder().decode(TerminalTypography.self, from: JSONSerialization.data(withJSONObject: old))
        XCTAssertEqual(restored.fallbackPostScriptNames, [])
        var value = restored
        value.fallbackPostScriptNames = ["Menlo-Regular", "missing-font", "HiraginoSans-W3", "HiraginoSans-W3", "PingFangSC-Regular"]
        XCTAssertEqual(value.normalized().fallbackPostScriptNames, ["HiraginoSans-W3", "PingFangSC-Regular"])
        let suite = TestDefaults.name("fugue-font-fallback-" + UUID().uuidString), defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removeTestSuite(named: suite) }
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        model.typography = value.normalized()
        XCTAssertEqual(TerminalTypography.load(defaults), value.normalized())
        model.closeAll(); model.typography = .standard
        XCTAssertEqual(TerminalTypography.load(defaults), value.normalized())
        XCTAssertEqual(model.typography, value.normalized())
    }
}
