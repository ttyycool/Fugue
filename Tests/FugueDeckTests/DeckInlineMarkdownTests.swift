import Foundation
import XCTest
@testable import FugueDeck

/// Bold and strikethrough next to Chinese punctuation (`DeckInlineMarkdown`).
final class DeckInlineMarkdownTests: XCTestCase {
    /// The text as shown, with bold runs in [ ], struck ones in { } and code in < >.
    private func shown(_ raw: String) throws -> String {
        let parsed = try XCTUnwrap(DeckInlineMarkdown.attributed(raw))
        return parsed.runs.map { run in
            let text = String(parsed[run.range].characters)
            let intent = run.inlinePresentationIntent ?? []
            if intent.contains(.stronglyEmphasized) { return "[\(text)]" }
            if intent.contains(.strikethrough) { return "{\(text)}" }
            return intent.contains(.code) ? "<\(text)>" : text
        }.joined()
    }

    func testBoldEndingInPunctuationBeforeChineseText() throws {
        XCTAssertEqual(try shown("**为什么没查清。**代码里能看到"), "[为什么没查清。]代码里能看到")
        XCTAssertEqual(try shown("**注意：**README 要改"), "[注意：]README 要改")
        XCTAssertEqual(try shown("说明**“引用”**之后"), "说明[“引用”]之后")
        XCTAssertEqual(try shown("见**（一）**和**（二）**两处"), "见[（一）]和[（二）]两处")
        XCTAssertEqual(try shown("~~旧的。~~新的"), "{旧的。}新的")
        XCTAssertEqual(try shown("用**100%**的力"), "用[100%]的力")
    }

    func testWhatTheParserTookBeforeStaysTheSame() throws {
        for raw in ["可 **Agy 还是单独弹了窗**。也就是说", "**粗体**文字", "a **b** c", "没有标记", "2 ** 3 ** 4", "**没有结尾。"] {
            XCTAssertNil(DeckInlineMarkdown.jointed(raw), raw)
            let plain = try AttributedString(markdown: raw, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
            XCTAssertEqual(DeckInlineMarkdown.attributed(raw), plain, raw)
        }
        // Latin text keeps CommonMark's rule.
        XCTAssertEqual(try shown("**foo.**bar"), "**foo.**bar")
    }

    func testCodeAndEscapesAreLeftAlone() throws {
        XCTAssertEqual(try shown("写成 `**甲。**乙` 就行"), "写成 <**甲。**乙> 就行")
        XCTAssertEqual(try shown("\\*\\*甲。\\*\\*乙"), "**甲。**乙")
        XCTAssertEqual(try shown("`a**`，**甲。**乙"), "<a**>，[甲。]乙")
    }
}
