import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// Claude Code's AskUserQuestion with multi-select questions, answered from Deck's card: the
/// screens Claude Code 2.1.340 shows, a picker that takes keys the way it does, and the card's
/// checkboxes clicked like a user clicks them.
final class DeckClaudeMultiSelectTests: XCTestCase {
    // MARK: Screens of Claude Code 2.1.340 (tmux capture-pane)

    /// One multi-select question: no "Enter to select" in the footer, and no review after "Submit".
    static let loneMultiSelectScreen = """
    ────────────────────────────────────────────────────────────────────────────────
      Ask · Sound

      Which sounds should change?
      ❯ 1. [ ] Reveal
               when the wheel stops
        2. [ ] Correct
               stamp and confetti
        3. [ ] Wrong
               card shake
        4. [ ] Type something else
           Submit

      ↑/↓ to navigate · Space to toggle · Esc to cancel
    """

    /// Two questions, the first a multi-select one.
    static let multiSelectFirstScreen = """
    ────────────────────────────────────────────────────────────────────────────────
      Ask  Features   DB   Submit

      Pick features?
      ❯ 1. [ ] Auth
               login
        2. [ ] Search
               find
        3. [ ] Audit
               trail
        4. [ ] Type something else
           Next

      ↑/↓ to navigate · ←/→ to switch · Space to toggle · Esc to cancel
    """

    /// Two questions, the first a single-choice one.
    static let singleChoiceFirstScreen = """
    ────────────────────────────────────────────────────────────────────────────────
      Ask  DB   Features   Submit

      Pick a database?
      ❯ 1. SQLite
           file based
        2. Postgres
           server
        3. MySQL
           classic
        4. Type something else

      ↑/↓ to navigate · ←/→ to switch · Enter to select · Esc to cancel
    """

    /// The review after the last question of a form.
    static let reviewScreen = """
    ────────────────────────────────────────────────────────────────────────────────
      Ask  DB ✔   Features ✔   Submit

      DB:        Postgres
      Features:  Auth, Audit, Billing

      ❯ 1. Submit answers
        2. Cancel

      ↑/↓ to navigate · ←/→ to switch · Enter to select · Esc to cancel
    """

    static let sound = DeckClaudePendingQuestion.Question(
        question: "Which sounds should change?", header: "Sound",
        options: [.init(label: "Reveal"), .init(label: "Correct"), .init(label: "Wrong")], multi_select: true
    )
    static let features = DeckClaudePendingQuestion.Question(
        question: "Pick features?", header: "Features",
        options: [.init(label: "Auth"), .init(label: "Search"), .init(label: "Audit")], multi_select: true
    )
    static let db = DeckClaudePendingQuestion.Question(
        question: "Pick a database?", header: "DB",
        options: [.init(label: "SQLite"), .init(label: "Postgres"), .init(label: "MySQL")]
    )

    /// The bug: a multi-select picker's footer has no "Enter to select", so Deck never typed
    /// into it and only an answer given in the terminal got through.
    func testTheMultiSelectPickerOf2_1_340IsReadyForKeys() {
        XCTAssertTrue(DeckClaudeQuestion.pickerIsReady(
            Self.loneMultiSelectScreen, for: DeckClaudePendingQuestion(tool_use_id: "t", questions: [Self.sound])))
        XCTAssertTrue(DeckClaudeQuestion.pickerIsReady(
            Self.multiSelectFirstScreen, for: DeckClaudePendingQuestion(tool_use_id: "t", questions: [Self.features, Self.db])))
        XCTAssertTrue(DeckClaudeQuestion.pickerIsReady(
            Self.singleChoiceFirstScreen, for: DeckClaudePendingQuestion(tool_use_id: "t", questions: [Self.db, Self.features])))
        // Not ready: another question, the cursor moved, the review, or no picker at all.
        XCTAssertFalse(DeckClaudeQuestion.pickerIsReady(
            Self.multiSelectFirstScreen, for: DeckClaudePendingQuestion(tool_use_id: "t", questions: [Self.db, Self.features])))
        let moved = Self.loneMultiSelectScreen
            .replacingOccurrences(of: "❯ 1. [ ] Reveal", with: "  1. [✔] Reveal")
            .replacingOccurrences(of: "  2. [ ] Correct", with: "❯ 2. [ ] Correct")
        XCTAssertFalse(DeckClaudeQuestion.pickerIsReady(
            moved, for: DeckClaudePendingQuestion(tool_use_id: "t", questions: [Self.sound])))
        XCTAssertFalse(DeckClaudeQuestion.pickerIsReady(
            Self.reviewScreen, for: DeckClaudePendingQuestion(tool_use_id: "t", questions: [Self.db, Self.features])))
        XCTAssertFalse(DeckClaudeQuestion.pickerIsReady(
            "⏺ Answered Claude's questions:\n  ⎿  · Which sounds should change? → Reveal\n\n❯ \n",
            for: DeckClaudePendingQuestion(tool_use_id: "t", questions: [Self.sound])))
    }

    // MARK: Answering a picker that takes keys like Claude Code's

    func deliver(_ answer: DeckClaudeQuestionAnswer, _ questions: [DeckClaudePendingQuestion.Question],
                 reviewForLoneMultiSelect: Bool = false, lowerCaseFooter: Bool = false) async throws -> ClaudePickerSimulator {
        let picker = ClaudePickerSimulator(questions: questions, reviewForLoneMultiSelect: reviewForLoneMultiSelect)
        picker.lowerCaseFooter = lowerCaseFooter
        try await DeckClaudeQuestion.deliver(
            answer, to: DeckClaudePendingQuestion(tool_use_id: "t", questions: questions),
            driver: picker.driver, stillPending: { true }, pause: { _ in }
        )
        return picker
    }

    /// Claude Code 2.1.346 writes the footer in lower case ("space to toggle · esc to cancel"):
    /// Deck refused to type into that picker, so a submitted card never reached Claude.
    func testTheLowerCaseFooterOf2_1_346IsAPickerToo() async throws {
        let lower = Self.loneMultiSelectScreen.replacingOccurrences(
            of: "Space to toggle · Esc to cancel", with: "space to toggle · esc to cancel")
        XCTAssertTrue(DeckClaudeQuestion.pickerIsReady(
            lower, for: DeckClaudePendingQuestion(tool_use_id: "t", questions: [Self.sound])))
        let picker = try await deliver(
            DeckClaudeQuestionAnswer(selected: [[0, 2]]), [Self.sound], lowerCaseFooter: true)
        XCTAssertEqual(picker.answers, ["Which sounds should change?": "Reveal, Wrong"])
        let single = try await deliver(DeckClaudeQuestionAnswer(selected: [[1]]), [Self.db], lowerCaseFooter: true)
        XCTAssertEqual(single.answers, ["Pick a database?": "Postgres"])
    }

    func testTicksAndOwnTextOfAMultiSelectQuestionAllReachClaude() async throws {
        for review in [false, true] {
            let picker = try await deliver(
                DeckClaudeQuestionAnswer(selected: [[0, 2]], custom: ["finger rests a second"]), [Self.sound],
                reviewForLoneMultiSelect: review)
            XCTAssertEqual(picker.answers, ["Which sounds should change?": "Reveal, Wrong, finger rests a second"], "review: \(review)")
            XCTAssertEqual(picker.keysAfterAnswering, [], "nothing typed into the prompt (review: \(review))")
            XCTAssertEqual(picker.sent, ["raw: ", "key:down", "key:down", "raw: ", "key:down", "raw:finger rests a second",
                                         "key:down", "key:enter"] + (review ? ["key:enter"] : []))
        }
    }

    func testOneTickOrOwnTextAloneOfAMultiSelectQuestion() async throws {
        var picker = try await deliver(DeckClaudeQuestionAnswer(selected: [[1]]), [Self.sound])
        XCTAssertEqual(picker.answers, ["Which sounds should change?": "Correct"])
        XCTAssertEqual(picker.keysAfterAnswering, [])
        picker = try await deliver(DeckClaudeQuestionAnswer(selected: [[]], custom: ["all of them"]), [Self.sound])
        XCTAssertEqual(picker.answers, ["Which sounds should change?": "all of them"])
        XCTAssertEqual(picker.keysAfterAnswering, [])
    }

    func testASingleChoiceQuestionAlone() async throws {
        var picker = try await deliver(DeckClaudeQuestionAnswer(selected: [[2]]), [Self.db])
        XCTAssertEqual(picker.answers, ["Pick a database?": "MySQL"])
        XCTAssertEqual(picker.sent, ["key:down", "key:down", "key:enter"])
        picker = try await deliver(DeckClaudeQuestionAnswer(selected: [[]], custom: ["DuckDB"]), [Self.db])
        XCTAssertEqual(picker.answers, ["Pick a database?": "DuckDB"])
        XCTAssertEqual(picker.keysAfterAnswering, [])
    }

    func testSeveralQuestionsWithTicksAndOwnTextThenTheReview() async throws {
        var picker = try await deliver(
            DeckClaudeQuestionAnswer(selected: [[0, 2], [1]], custom: ["Billing", nil]), [Self.features, Self.db])
        XCTAssertEqual(picker.answers, ["Pick features?": "Auth, Audit, Billing", "Pick a database?": "Postgres"])
        XCTAssertEqual(picker.keysAfterAnswering, [])
        picker = try await deliver(
            DeckClaudeQuestionAnswer(selected: [[1], [0, 1]], custom: [nil, nil]), [Self.db, Self.features])
        XCTAssertEqual(picker.answers, ["Pick a database?": "Postgres", "Pick features?": "Auth, Search"])
        XCTAssertEqual(picker.keysAfterAnswering, [])
    }

    // MARK: The card, clicked

    /// The question of the report: one multi-select question with three options.
    static let reported = DeckClaudePendingQuestion(tool_use_id: "toolu_01EPDen7NiBoq2Nc2x1tkYAr", questions: [.init(
        question: "\"操作结束那个提示\"指的是哪一个？",
        header: "哪个提示",
        options: [
            .init(label: "① 保存完成时", description: "文件写完、显示路径和总大小的那一下"),
            .init(label: "② 上传成功时", description: "SUCCESS! 图标 + 动画"),
            .init(label: "③ 出错时", description: "点\"重试吧\"后按钮抖动的那一下"),
        ],
        multi_select: true
    )])

    @MainActor
    func testClickingTheCardsCheckboxesTicksThemAndSubmitTypesThemIntoTheTerminal() async throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        var submitted: [DeckClaudeQuestionAnswer] = []
        let card = DeckClaudeQuestionCard(question: Self.reported, palette: .light) { submitted.append($0) }
        let window = OffscreenClicker(card.frame(width: 700).padding(20), size: NSSize(width: 740, height: 420))
        defer { window.close() }
        let field = try XCTUnwrap(window.ownAnswerField(placeholder: "另外写一个（会一起选上）…"))
        let rows = window.optionRows(above: field, count: 3)
        guard rows.count == 3 else { return XCTFail("rows: \(rows)") }
        let submit = try XCTUnwrap(window.submitButton(below: field))

        window.click(submit)
        XCTAssertTrue(submitted.isEmpty, "nothing picked: the button is disabled")

        for row in [0, 1, 2, 1] { window.click(rows[row]) }
        window.save("clicked-card.png")
        window.click(submit)
        let answer = try XCTUnwrap(submitted.last)
        XCTAssertEqual(answer.selected, [[0, 2]], "① and ③ ticked, ② ticked then unticked")

        let picker = ClaudePickerSimulator(questions: Self.reported.questions, reviewForLoneMultiSelect: false)
        try await DeckClaudeQuestion.deliver(answer, to: Self.reported, driver: picker.driver, stillPending: { true }, pause: { _ in })
        XCTAssertEqual(picker.sent, ["raw: ", "key:down", "key:down", "raw: ", "key:down", "key:down", "key:enter"])
        XCTAssertEqual(picker.answers, [Self.reported.questions[0].question: "① 保存完成时, ③ 出错时"])
        XCTAssertEqual(picker.keysAfterAnswering, [])
    }

    /// The card docked above the composer: the clicks reach it there too, and what was picked
    /// comes back if the keys could not go in.
    @MainActor
    func testTheDockedCardTakesClicksAndKeepsThePicksWhenTheKeysCannotGoIn() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let control = NSTemporaryDirectory() + "deck-ask-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: control, withIntermediateDirectories: true)
        let store = DeckStore(autoStart: false, localControlDirectory: control)
        store.activeTranscript = DeckStructuredTranscript(
            agent_name: "Claude Code", activity: .waiting_for_user, source: "track_a_claude", source_path: nil,
            approval: nil, turns: [], viewport_tail: "", pending_question: Self.reported
        )
        let composer = VStack(spacing: 0) {
            Spacer(minLength: 0)
            DeckComposerView(store: store, palette: .light, focusRequestCount: 0).frame(maxWidth: 820)
        }
        let window = OffscreenClicker(composer, size: NSSize(width: 900, height: 700))
        defer { window.close() }
        let field = try XCTUnwrap(window.ownAnswerField(placeholder: "另外写一个（会一起选上）…"))
        let rows = window.optionRows(above: field, count: 3)
        guard rows.count == 3 else { return XCTFail("rows: \(rows)") }
        window.click(rows[0])
        window.click(rows[2])
        window.click(try XCTUnwrap(window.submitButton(below: field)))
        // No terminal behind this store: nothing is typed, the card stays with both ticks.
        XCTAssertEqual(store.claudeQuestionDrafts[Self.reported.tool_use_id]?.selected, [[0, 2]])
        XCTAssertNotNil(store.activeClaudeQuestion)
        let draft = try XCTUnwrap(store.claudeQuestionDrafts[Self.reported.tool_use_id])
        XCTAssertEqual(draft.selectionByQuestion, [0: [0, 2]])
    }
}

/// A picker that takes keys the way Claude Code 2.1.340's AskUserQuestion picker does (checked
/// in a real Claude Code in tmux): Up/Down move, Space and Enter toggle an option of a
/// multi-select question, typing on "Type something else" writes there (and checks it), Enter
/// on a single-choice row or on "Next"/"Submit" answers the question; after the last of several
/// questions a review takes Enter. `reviewForLoneMultiSelect` is 2.1.337, which also reviews one
/// multi-select question. Keys that arrive once it has answered (into Claude's prompt) are kept.
final class ClaudePickerSimulator: @unchecked Sendable {
    let questions: [DeckClaudePendingQuestion.Question]
    let reviewForLoneMultiSelect: Bool
    private let lock = NSLock()
    private var current = 0
    private var row = 0
    private var checked: Set<Int> = []
    private var typed = ""
    private var inReview = false
    private var done = false
    private(set) var answers: [String: String] = [:]
    private(set) var sent: [String] = []
    private(set) var keysAfterAnswering: [String] = []

    /// Write the footer in lower case, as Claude Code 2.1.346 does.
    var lowerCaseFooter = false

    init(questions: [DeckClaudePendingQuestion.Question], reviewForLoneMultiSelect: Bool) {
        self.questions = questions
        self.reviewForLoneMultiSelect = reviewForLoneMultiSelect
    }

    var driver: DeckStore.ClaudeTerminalDriver {
        DeckStore.ClaudeTerminalDriver(
            key: { [self] in input("key:" + $0) },
            raw: { [self] in input("raw:" + $0) },
            screen: { [self] in screen }
        )
    }

    private var q: DeckClaudePendingQuestion.Question { questions[current] }
    private var lastRow: Int { q.options.count + (q.multi_select ? 1 : 0) }

    private func input(_ event: String) {
        lock.lock(); defer { lock.unlock() }
        sent.append(event)
        if done { keysAfterAnswering.append(event); return }
        if inReview {
            if event == "key:enter" { done = true }
            return
        }
        let n = q.options.count
        switch event {
        case "key:down": row = min(row + 1, lastRow)
        case "key:up": row = max(row - 1, 0)
        case "raw: " where q.multi_select && row < n: toggle(row)
        case "key:enter":
            if q.multi_select {
                if row <= n { toggle(row) } else { answer() }
            } else {
                answer()
            }
        default:
            if event.hasPrefix("raw:"), row == n {
                typed += event.dropFirst(4)
                if q.multi_select { checked.insert(n) }
            }
        }
    }

    private func toggle(_ index: Int) {
        if checked.contains(index) { checked.remove(index) } else { checked.insert(index) }
    }

    private func answer() {
        let n = q.options.count
        let text: String
        if q.multi_select {
            var parts = checked.filter { $0 < n }.sorted().map { q.options[$0].label }
            if checked.contains(n), !typed.isEmpty { parts.append(typed) }
            text = parts.joined(separator: ", ")
        } else {
            text = row == n ? typed : q.options[row].label
        }
        answers[q.question] = text
        if current + 1 < questions.count {
            current += 1
            row = 0
            checked = []
            typed = ""
        } else if questions.count > 1 || reviewForLoneMultiSelect {
            inReview = true
        } else {
            done = true
        }
    }

    var screen: String {
        lock.lock(); defer { lock.unlock() }
        if done {
            return "⏺ Answered Claude's questions:\n" + questions.map { "  ⎿  · \($0.question) → \(answers[$0.question] ?? "")" }
                .joined(separator: "\n") + "\n\n❯ \n"
        }
        var lines = ["────────────────────────────────────────"]
        if inReview {
            lines += ["  Ask  " + questions.map { "\($0.header) ✔" }.joined(separator: "   ") + "   Submit", ""]
            lines += questions.map { "  \($0.header):  \(answers[$0.question] ?? "")" }
            lines += ["", "  ❯ 1. Submit answers", "    2. Cancel", "", "  ↑/↓ to navigate · Enter to select · Esc to cancel"]
            return lines.joined(separator: "\n")
        }
        lines.append(questions.count > 1 ? "  Ask  " + questions.map(\.header).joined(separator: "   ") + "   Submit" : "  Ask · \(q.header)")
        lines += ["", "  \(q.question)"]
        let n = q.options.count
        func mark(_ i: Int) -> String { row == i ? "  ❯ " : "    " }
        for (i, option) in q.options.enumerated() {
            let box = q.multi_select ? "[\(checked.contains(i) ? "✔" : " ")] " : ""
            lines.append("\(mark(i))\(i + 1). \(box)\(option.label)")
        }
        let box = q.multi_select ? "[\(checked.contains(n) ? "✔" : " ")] " : ""
        lines.append("\(mark(n))\(n + 1). \(box)\(typed.isEmpty ? "Type something else" : typed)")
        if q.multi_select {
            lines.append("\(mark(n + 1))   \(current + 1 < questions.count ? "Next" : "Submit")")
        }
        let nav = questions.count > 1 ? "↑/↓ to navigate · ←/→ to switch · " : "↑/↓ to navigate · "
        let footer = nav + (q.multi_select ? "Space to toggle" : "Enter to select") + " · Esc to cancel"
        lines += ["", "  " + (lowerCaseFooter ? footer.lowercased() : footer)]
        return lines.joined(separator: "\n")
    }
}

/// A SwiftUI view in a window off screen, clicked with real mouse events: the hit testing a
/// user's click goes through. SwiftUI builds no accessibility elements here, so the card's
/// rows are found on its picture: the bands between its own-answer field and the question.
@MainActor
final class OffscreenClicker {
    let window: NSWindow
    let hosting: NSView

    init<V: View>(_ view: V, size: NSSize) {
        let hosting = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30000, y: -30000), size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        window.orderFrontRegardless()
        self.window = window
        self.hosting = hosting
        settle(0.8)
    }

    func settle(_ seconds: TimeInterval = 0.4) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            hosting.layoutSubtreeIfNeeded()
        }
    }

    func close() {
        window.orderOut(nil)
        window.contentView = nil
    }

    /// The question's own-answer field, in window coordinates.
    func ownAnswerField(placeholder: String) -> NSRect? {
        var found: NSTextField?
        func walk(_ v: NSView) {
            if found == nil, let field = v as? NSTextField, field.placeholderString == placeholder { found = field }
            v.subviews.forEach(walk)
        }
        walk(hosting)
        return found.map { $0.convert($0.bounds, to: nil) }
    }

    private func snapshot() -> (NSBitmapImageRep, CGFloat)? {
        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { return nil }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        return (rep, CGFloat(rep.pixelsWide) / hosting.bounds.width)
    }

    /// Runs of pixels along a vertical line at `x` from `y`, going `up` or down (window
    /// coordinates), as (low, high) pairs in points: runs of the colour at `reference` (where
    /// the line starts when nil), or with `sameAsStart` false runs unlike it.
    private func runs(x: CGFloat, from y: CGFloat, up: Bool, sameAsStart: Bool, reference: NSPoint? = nil, tolerance: CGFloat = 0.006) -> [(CGFloat, CGFloat)] {
        guard let (rep, scale) = snapshot() else { return [] }
        let height = hosting.bounds.height
        func color(_ yy: CGFloat, _ xx: CGFloat? = nil) -> NSColor? {
            rep.colorAt(x: Int((xx ?? x) * scale), y: Int((height - yy) * scale))?.usingColorSpace(.deviceRGB)
        }
        func same(_ a: NSColor?, _ b: NSColor?) -> Bool {
            guard let a, let b else { return false }
            return abs(a.redComponent - b.redComponent) + abs(a.greenComponent - b.greenComponent) + abs(a.blueComponent - b.blueComponent) < tolerance
        }
        let reference = reference.map { color($0.y, $0.x) } ?? color(y)
        var yy = y
        var found: [(CGFloat, CGFloat)] = []
        var start: CGFloat?
        while yy > 0, yy < height {
            let inside = same(color(yy), reference) == sameAsStart
            if inside, start == nil { start = yy }
            if !inside, let s = start { found.append((min(s, yy), max(s, yy))); start = nil }
            yy += up ? 0.5 : -0.5
        }
        if let s = start { found.append((min(s, yy), max(s, yy))) }
        return found
    }

    /// The centres of the `count` option rows above the own-answer field, first option first.
    /// The rows are filled like the field's box: along a line inside the box, left of its text
    /// (and so in the rows' padding), the runs of that fill above the box.
    func optionRows(above field: NSRect, count: Int) -> [NSPoint] {
        let y = field.maxY + 2
        return runs(x: field.minX - 5, from: field.midY, up: true, sameAsStart: true)
            .filter { $0.1 - $0.0 >= 16 && $0.0 > y }
            .prefix(count)
            .map { NSPoint(x: field.minX + 40, y: ($0.0 + $0.1) / 2) }
            .reversed()
    }

    /// The centre of the card's submit button: the first run at least 16 pt tall below the
    /// field's box, at its right edge, unlike the card's background.
    func submitButton(below field: NSRect) -> NSPoint? {
        // The card's own background: under the field, between the footer's note and the button.
        runs(x: field.maxX - 2, from: field.midY, up: false, sameAsStart: false,
             reference: NSPoint(x: field.midX, y: field.minY - 14), tolerance: 0.1)
            .first { $0.1 - $0.0 >= 16 && $0.1 < field.minY - 2 }
            .map { NSPoint(x: field.maxX - 30, y: ($0.0 + $0.1) / 2) }
    }

    /// The window's picture, saved when `FUGUE_DECK_RENDER_DIR` is set.
    func save(_ name: String) {
        guard let dir = ProcessInfo.processInfo.environment["FUGUE_DECK_RENDER_DIR"], let (rep, _) = snapshot() else { return }
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
    }

    /// A left click, through the window like a user's.
    func click(_ point: NSPoint) {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            if let event = NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ) { window.sendEvent(event) }
        }
        settle(0.15)
    }
}
