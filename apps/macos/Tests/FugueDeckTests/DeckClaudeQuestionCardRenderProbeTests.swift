import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// With `FUGUE_DECK_RENDER_DIR` set, saves how Claude Code's terminal question (AskUserQuestion)
/// looks as a Deck card: alone with answers picked, and docked above the composer. A visual
/// check, skipped otherwise.
@MainActor
final class DeckClaudeQuestionCardRenderProbeTests: XCTestCase {
    static let question = DeckClaudePendingQuestion(tool_use_id: "toolu_probe", questions: [
        .init(
            question: "photo-viewer-models 是 Photo Studio 5.17.0 保存的，而 DEMO 插件引擎是 5.16.1，直接打开会被拒绝。你希望怎么处理？",
            header: "打开方式",
            options: [
                .init(label: "复制一份来优化 (推荐)", description: "把工程复制到临时目录，副本标为 5.16.1 后用插件打开、测帧率、做优化并验证。原工程不动。"),
                .init(label: "直接改原工程", description: "你先在桌面版关闭这个工程，我把原工程临时标为 5.16.1 后直接在原地优化（先备份）。"),
                .init(label: "先更新插件", description: "先尝试更新 DEMO 插件，看新版引擎能否直接打开 5.17 工程。"),
            ]
        ),
        .init(
            question: "优化时要顺带做哪些检查？",
            header: "检查",
            options: [
                .init(label: "帧率", description: "上传安装包做帧率预测"),
                .init(label: "包体", description: "对比优化前后的包大小"),
                .init(label: "截图对比", description: ""),
            ],
            multi_select: true
        ),
    ])

    func testRenderClaudeQuestionCard() throws {
        guard let dir = ProcessInfo.processInfo.environment["FUGUE_DECK_RENDER_DIR"] else { throw XCTSkip("FUGUE_DECK_RENDER_DIR not set") }
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        NSApplication.shared.setActivationPolicy(.accessory)
        let control = NSTemporaryDirectory() + "deck-ask-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: control, withIntermediateDirectories: true)
        let store = DeckStore(autoStart: false, localControlDirectory: control)
        store.activeTranscript = DeckStructuredTranscript(
            agent_name: "Claude Code", activity: .waiting_for_user, source: "track_a_claude", source_path: nil,
            approval: nil, turns: [], viewport_tail: "", pending_question: Self.question
        )
        XCTAssertNotNil(store.activeClaudeQuestion)

        for dark in [false, true] {
            let palette: DeckPalette = dark ? .dark : .light
            let card = DeckClaudeQuestionCard(
                question: Self.question, palette: palette,
                initialSelection: [0: [1], 1: [0, 2]], initialCustom: [1: "检查内存峰值"]
            ) { _ in }
            try render(card.frame(width: 760).padding(24), size: NSSize(width: 808, height: 700), dark: dark,
                       palette: palette, to: URL(fileURLWithPath: dir).appendingPathComponent(dark ? "card-dark.png" : "card-light.png"))

            // The reported question: one multi-select question, two options ticked and text of
            // the user's own.
            let reported = DeckClaudeQuestionCard(
                question: DeckClaudeMultiSelectTests.reported, palette: palette,
                initialSelection: [0: [0, 2]], initialCustom: [0: "鼠标停留1秒后弹出的那一下"]
            ) { _ in }
            try render(reported.frame(width: 700).padding(24), size: NSSize(width: 748, height: 380), dark: dark,
                       palette: palette, to: URL(fileURLWithPath: dir).appendingPathComponent(dark ? "multiselect-dark.png" : "multiselect-light.png"))

            let docked = VStack(spacing: 0) {
                Spacer(minLength: 0)
                DeckComposerView(store: store, palette: palette, focusRequestCount: 0)
                    .frame(maxWidth: 820)
            }
            try render(docked, size: NSSize(width: 1000, height: 860), dark: dark,
                       palette: palette, to: URL(fileURLWithPath: dir).appendingPathComponent(dark ? "docked-dark.png" : "docked-light.png"))
        }
    }

    private func render<V: View>(_ view: V, size: NSSize, dark: Bool, palette: DeckPalette, to url: URL) throws {
        let root = view.frame(width: size.width, height: size.height).background(palette.canvasBg)
        let hosting = NSHostingView(rootView: root)
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30000, y: -30000), size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = hosting
        window.orderFrontRegardless()
        defer { window.orderOut(nil); window.contentView = nil }
        let d = Date().addingTimeInterval(0.8)
        while Date() < d { RunLoop.main.run(until: Date().addingTimeInterval(0.02)); hosting.layoutSubtreeIfNeeded() }
        let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: url)
    }
}
